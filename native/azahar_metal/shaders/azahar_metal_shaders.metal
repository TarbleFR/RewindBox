// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// Precompiled Metal 3.0 shader library (default.metallib) for RewindBox's native
// Apple Silicon Nintendo 3DS Metal backend (AzaharMetalCore).
// Contains:
//  - Blit, display-transfer box downscale, depth/stencil blit, D24S8<->RGBA8,
//    depth-to-buffer compute, packed16 format reinterpretation
//  - Dual-screen 3DS presentation shaders (normal, bicubic, anaglyph, interlaced)
//  - Precompiled trivial vertex shader (software-shaded / fallback path)
//  - Precompiled zero-stutter uber fragment shader (Frame-1 instant draw while
//    specialized per-state MSL compiles asynchronously into MTLBinaryArchive)

#include <metal_stdlib>
#include <metal_raytracing>
using namespace metal;

// ============================================================================
// Common Fullscreen Triangle Vertex Shader
// ============================================================================

struct BlitPushConstants {
    float2 tex_scale;
    float2 tex_offset;
    uint32_t bit_mask;
    uint32_t flags;
    float2 texel_size;
};

struct FullScreenOut {
    float4 position [[position]];
    float2 texcoord;
};

vertex FullScreenOut metal_full_screen_triangle_vert(
    uint vid [[vertex_id]],
    constant BlitPushConstants& pc [[buffer(0)]]) {
    float x = float((vid & 1u) << 2);
    float y = float((vid & 2u) << 1);
    FullScreenOut out;
    // Metal NDC Y is +1 at top, -1 at bottom; pixel (0,0) is top-left.
    out.position = float4(x - 1.0f, 1.0f - y, 0.0f, 1.0f);
    out.texcoord = fma(float2(x, y) * 0.5f, pc.tex_scale, pc.tex_offset);
    return out;
}

// ============================================================================
// Blit & Display Transfer Shaders
// ============================================================================

fragment half4 metal_blit_color_frag(
    FullScreenOut in [[stage_in]],
    texture2d<half> src_tex [[texture(0)]],
    sampler src_smp [[sampler(0)]]) {
    return src_tex.sample(src_smp, in.texcoord);
}

// 3DS Display Transfer hardware 2x2 / 4x2 box filter downscale
fragment half4 metal_display_transfer_box_frag(
    FullScreenOut in [[stage_in]],
    constant BlitPushConstants& pc [[buffer(0)]],
    texture2d<half> src_tex [[texture(0)]],
    sampler src_smp [[sampler(0)]]) {
    float2 d = pc.texel_size * 0.5f;
    // flags: bit 0 = 2x horizontal, bit 1 = 2x vertical
    half4 c = half4(0.0h);
    if ((pc.flags & 3u) == 3u) {
        c += src_tex.sample(src_smp, in.texcoord + float2(-d.x, -d.y));
        c += src_tex.sample(src_smp, in.texcoord + float2( d.x, -d.y));
        c += src_tex.sample(src_smp, in.texcoord + float2(-d.x,  d.y));
        c += src_tex.sample(src_smp, in.texcoord + float2( d.x,  d.y));
        return c * 0.25h;
    } else if ((pc.flags & 1u) != 0u) {
        c += src_tex.sample(src_smp, in.texcoord + float2(-d.x, 0.0f));
        c += src_tex.sample(src_smp, in.texcoord + float2( d.x, 0.0f));
        return c * 0.5h;
    } else if ((pc.flags & 2u) != 0u) {
        c += src_tex.sample(src_smp, in.texcoord + float2(0.0f, -d.y));
        c += src_tex.sample(src_smp, in.texcoord + float2(0.0f,  d.y));
        return c * 0.5h;
    }
    return src_tex.sample(src_smp, in.texcoord);
}

struct DepthOnlyOut {
    float depth [[depth(any)]];
};

fragment DepthOnlyOut metal_blit_depth_frag(
    FullScreenOut in [[stage_in]],
    depth2d<float> src_depth [[texture(0)]],
    sampler src_smp [[sampler(0)]]) {
    DepthOnlyOut out;
    out.depth = src_depth.sample(src_smp, in.texcoord);
    return out;
}

// Scissored partial-rect clear shaders (preserves pixels outside clear.texture_rect)
struct ClearPushConstants {
    float4 color;
    float depth;
    float pad0;
    float pad1;
    float pad2;
};

fragment float4 metal_clear_color_frag(
    constant ClearPushConstants& pc [[buffer(0)]]) {
    return pc.color;
}

fragment DepthOnlyOut metal_clear_depth_frag(
    constant ClearPushConstants& pc [[buffer(0)]]) {
    DepthOnlyOut out;
    out.depth = pc.depth;
    return out;
}

// Per-bit stencil copy: renders a single bit plane (pc.bit_mask = 1<<bit),
// discarding fragments whose source stencil lacks that bit.
fragment void metal_blit_stencil_bit_frag(
    FullScreenOut in [[stage_in]],
    constant BlitPushConstants& pc [[buffer(0)]],
    texture2d<uint> src_stencil [[texture(0)]]) {
    uint2 dims = uint2(src_stencil.get_width(), src_stencil.get_height());
    uint2 coord = uint2(clamp(in.texcoord, 0.0f, 0.999999f) * float2(dims));
    uint s = src_stencil.read(coord).x;
    if ((s & pc.bit_mask) == 0u) {
        discard_fragment();
    }
}

// ============================================================================
// Format Reinterpretation & Depth/Stencil Conversion Kernels
// ============================================================================

struct ComputeCopyInfo {
    int2 src_offset;
    int2 dst_offset;
    int2 extent;
    uint32_t stride_pixels;
    uint32_t format_kind; // 0 = D24S8, 1 = D24, 2 = D16
};

// D24S8 (Depth32Float + Stencil8) -> RGBA8 texture reinterpretation
// Matches Azahar d24s8_to_rgba8: R=stencil, G=depth[31:24], B=depth[23:16], A=depth[15:8]
kernel void metal_d24s8_to_rgba8_comp(
    depth2d<float, access::read> depth_tex [[texture(0)]],
    texture2d<uint, access::read> stencil_tex [[texture(1)]],
    texture2d<float, access::write> dst_color [[texture(2)]],
    constant ComputeCopyInfo& info [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (int(gid.x) >= info.extent.x || int(gid.y) >= info.extent.y) {
        return;
    }
    uint2 sc = uint2(info.src_offset + int2(gid));
    uint2 dc = uint2(info.dst_offset + int2(gid));
    float d = clamp(depth_tex.read(sc), 0.0f, 1.0f);
    uint d24 = uint(round(d * 16777215.0f));
    uint stencil_val = stencil_tex.read(sc).x & 0xFFu;
    uint4 comps = uint4(
        stencil_val,
        (d24 >> 16u) & 0xFFu,
        (d24 >> 8u) & 0xFFu,
        d24 & 0xFFu);
    dst_color.write(float4(comps) / 255.0f, dc);
}

// RGBA8 -> D32F depth reinterpretation
fragment DepthOnlyOut metal_rgba8_to_d24s8_depth_frag(
    FullScreenOut in [[stage_in]],
    texture2d<float> src_rgba [[texture(0)]]) {
    uint2 dims = uint2(src_rgba.get_width(), src_rgba.get_height());
    uint2 coord = uint2(clamp(in.texcoord, 0.0f, 0.999999f) * float2(dims));
    float4 c = src_rgba.read(coord);
    uint4 u = uint4(round(c * 255.0f));
    uint d24 = (u.g << 16u) | (u.b << 8u) | u.a;
    DepthOnlyOut out;
    out.depth = float(d24) / 16777215.0f;
    return out;
}

// RGBA8 -> S8 per-bit stencil reinterpretation (R channel holds stencil byte)
fragment void metal_rgba8_to_d24s8_stencil_bit_frag(
    FullScreenOut in [[stage_in]],
    constant BlitPushConstants& pc [[buffer(0)]],
    texture2d<float> src_rgba [[texture(0)]]) {
    uint2 dims = uint2(src_rgba.get_width(), src_rgba.get_height());
    uint2 coord = uint2(clamp(in.texcoord, 0.0f, 0.999999f) * float2(dims));
    uint s = uint(round(src_rgba.read(coord).r * 255.0f)) & 0xFFu;
    if ((s & pc.bit_mask) == 0u) {
        discard_fragment();
    }
}

// Fast GPU depth/stencil download directly into shared Metal staging buffer
// Matches Azahar vulkan_depth_to_buffer.comp: value = stencil | (d24 << 8)
kernel void metal_depth_to_buffer_comp(
    depth2d<float, access::sample> depth_tex [[texture(0)]],
    texture2d<uint, access::sample> stencil_tex [[texture(1)]],
    device uint32_t* staging [[buffer(0)]],
    constant ComputeCopyInfo& info [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (int(gid.x) >= info.extent.x || int(gid.y) >= info.extent.y) {
        return;
    }
    constexpr sampler nearest_smp(filter::nearest, address::clamp_to_edge);
    float2 uv = (float2(info.src_offset + int2(gid)) + 0.5f) / float2(info.dst_offset);
    float d = clamp(depth_tex.sample(nearest_smp, uv), 0.0f, 1.0f);
    uint idx = gid.y * info.stride_pixels + gid.x;
    if (info.format_kind == 2u) {
        // D16: 2 bytes per pixel matching MTLPixelFormatDepth16Unorm native_bpp=2.
        device uint16_t* staging16 = reinterpret_cast<device uint16_t*>(staging);
        uint16_t d16 = uint16_t(clamp(uint(round(d * 65535.0f)), 0u, 65535u));
        staging16[idx] = d16;
    } else if (info.format_kind == 1u) {
        uint d24 = uint(round(d * 16777215.0f)) & 0xFFFFFFu;
        staging[idx] = d24 << 8u;
    } else {
        uint d24 = uint(round(d * 16777215.0f)) & 0xFFFFFFu;
        uint s = stencil_tex.sample(nearest_smp, uv).x & 0xFFu;
        staging[idx] = s | (d24 << 8u);
    }
}

// Packed 16-bit reinterpretation (RGBA4 <-> RGB5A1 <-> RGB565)
// pc.flags: low 4 bits = src fmt (0=RGBA4, 1=RGB5A1, 2=RGB565), next 4 bits = dst fmt
fragment float4 metal_reinterpret_packed16_frag(
    FullScreenOut in [[stage_in]],
    constant BlitPushConstants& pc [[buffer(0)]],
    texture2d<float> src_tex [[texture(0)]]) {
    uint2 dims = uint2(src_tex.get_width(), src_tex.get_height());
    uint2 coord = uint2(clamp(in.texcoord, 0.0f, 0.999999f) * float2(dims));
    float4 c = src_tex.read(coord);
    uint src_fmt = pc.flags & 0xFu;
    uint dst_fmt = (pc.flags >> 4u) & 0xFu;
    uint packed = 0u;
    if (src_fmt == 0u) {
        uint4 u = uint4(round(c * 15.0f));
        packed = (u.r << 12u) | (u.g << 8u) | (u.b << 4u) | u.a;
    } else if (src_fmt == 1u) {
        uint r = uint(round(c.r * 31.0f));
        uint g = uint(round(c.g * 31.0f));
        uint b = uint(round(c.b * 31.0f));
        uint a = (c.a >= 0.5f) ? 1u : 0u;
        packed = (r << 11u) | (g << 6u) | (b << 1u) | a;
    } else {
        uint r = uint(round(c.r * 31.0f));
        uint g = uint(round(c.g * 63.0f));
        uint b = uint(round(c.b * 31.0f));
        packed = (r << 11u) | (g << 5u) | b;
    }

    if (dst_fmt == 0u) {
        return float4(
            float((packed >> 12u) & 0xFu) / 15.0f,
            float((packed >> 8u) & 0xFu) / 15.0f,
            float((packed >> 4u) & 0xFu) / 15.0f,
            float(packed & 0xFu) / 15.0f);
    } else if (dst_fmt == 1u) {
        return float4(
            float((packed >> 11u) & 0x1Fu) / 31.0f,
            float((packed >> 6u) & 0x1Fu) / 31.0f,
            float((packed >> 1u) & 0x1Fu) / 31.0f,
            float(packed & 1u));
    } else {
        return float4(
            float((packed >> 11u) & 0x1Fu) / 31.0f,
            float((packed >> 5u) & 0x3Fu) / 63.0f,
            float(packed & 0x1Fu) / 31.0f,
            1.0f);
    }
}

// ============================================================================
// Dual-Screen 3DS Presentation Shaders (Direct CAMetalLayer Composition)
// ============================================================================

struct ScreenRectVertex {
    float2 position [[attribute(0)]];
    float2 tex_coord [[attribute(1)]];
};

struct PresentUniformData {
    float4x4 modelview_matrix;
    float4 i_resolution;
    float4 o_resolution;
    int screen_id_l;
    int screen_id_r;
    int layer;
    int reverse_interlaced;
    float4 uv_bounds;
};

struct PresentVertOut {
    float4 position [[position]];
    float2 tex_coord;
};

vertex PresentVertOut metal_present_vert(
    ScreenRectVertex in [[stage_in]],
    constant PresentUniformData& u [[buffer(1)]]) {
    PresentVertOut out;
    // Matches Azahar vulkan_present.vert row-vector * orthographic matrix,
    // flipping Y so top-left (0,0) in layout coords maps to Metal NDC (-1, +1).
    float4 pos = float4(in.position, 0.0f, 1.0f) * u.modelview_matrix;
    out.position = float4(pos.x, -pos.y, 0.0f, 1.0f);
    out.tex_coord = in.tex_coord;
    return out;
}

static inline half4 SamplePresentScreen(
    int id,
    float2 uv,
    texture2d<half> s0,
    texture2d<half> s1,
    texture2d<half> s2,
    sampler smp) {
    if (id == 0) return s0.sample(smp, uv);
    if (id == 1) return s1.sample(smp, uv);
    return s2.sample(smp, uv);
}

fragment half4 metal_present_frag(
    PresentVertOut in [[stage_in]],
    constant PresentUniformData& u [[buffer(1)]],
    texture2d<half> screen0 [[texture(0)]],
    texture2d<half> screen1 [[texture(1)]],
    texture2d<half> screen2 [[texture(2)]],
    sampler smp [[sampler(0)]]) {
    float2 uv = clamp(in.tex_coord, u.uv_bounds.xy, u.uv_bounds.zw);
    half4 c = SamplePresentScreen(u.screen_id_l, uv, screen0, screen1, screen2, smp);
    return half4(c.rgb, 1.0h);
}

// Catmull-Rom bicubic crisp presentation filter
static inline float4 CubicWeights(float v) {
    float4 n = float4(1.0f, 2.0f, 3.0f, 4.0f) - v;
    float4 s = n * n * n;
    float x = s.x;
    float y = s.y - 4.0f * s.x;
    float z = s.z - 4.0f * s.y + 6.0f * s.x;
    float w = 6.0f - x - y - z;
    return float4(x, y, z, w) * (1.0f / 6.0f);
}

static inline half4 SampleBicubic(texture2d<half> tex, sampler smp, float2 uv, float4 uv_bounds) {
    float2 clamped_uv = clamp(uv, uv_bounds.xy, uv_bounds.zw);
    float2 texSize = float2(tex.get_width(), tex.get_height());
    float2 invTexSize = 1.0f / texSize;
    float2 coords = clamped_uv * texSize - 0.5f;
    float2 fxy = fract(coords);
    coords -= fxy;
    float4 xcubic = CubicWeights(fxy.x);
    float4 ycubic = CubicWeights(fxy.y);
    float4 c = coords.xxyy + float2(-0.5f, 1.5f).xyxy;
    float4 s = float4(xcubic.xz + xcubic.yw, ycubic.xz + ycubic.yw);
    float4 offset = c + float4(xcubic.yw, ycubic.yw) / s;
    offset *= invTexSize.xxyy;
    half4 s0 = tex.sample(smp, clamp(offset.xz, uv_bounds.xy, uv_bounds.zw));
    half4 s1 = tex.sample(smp, clamp(offset.yz, uv_bounds.xy, uv_bounds.zw));
    half4 s2 = tex.sample(smp, clamp(offset.xw, uv_bounds.xy, uv_bounds.zw));
    half4 s3 = tex.sample(smp, clamp(offset.yw, uv_bounds.xy, uv_bounds.zw));
    half sx = half(s.x / (s.x + s.y));
    half sy = half(s.z / (s.z + s.w));
    return mix(mix(s3, s2, sx), mix(s1, s0, sx), sy);
}

fragment half4 metal_present_bicubic_frag(
    PresentVertOut in [[stage_in]],
    constant PresentUniformData& u [[buffer(1)]],
    texture2d<half> screen0 [[texture(0)]],
    texture2d<half> screen1 [[texture(1)]],
    texture2d<half> screen2 [[texture(2)]],
    sampler smp [[sampler(0)]]) {
    half4 c;
    if (u.screen_id_l == 0) c = SampleBicubic(screen0, smp, in.tex_coord, u.uv_bounds);
    else if (u.screen_id_l == 1) c = SampleBicubic(screen1, smp, in.tex_coord, u.uv_bounds);
    else c = SampleBicubic(screen2, smp, in.tex_coord, u.uv_bounds);
    return half4(c.rgb, 1.0h);
}

fragment half4 metal_present_anaglyph_frag(
    PresentVertOut in [[stage_in]],
    constant PresentUniformData& u [[buffer(1)]],
    texture2d<half> screen0 [[texture(0)]],
    texture2d<half> screen1 [[texture(1)]],
    texture2d<half> screen2 [[texture(2)]],
    sampler smp [[sampler(0)]]) {
    const half3x3 l = half3x3(
        half3( 0.437h, -0.062h, -0.048h),
        half3( 0.449h, -0.062h, -0.050h),
        half3( 0.164h, -0.024h, -0.017h));
    const half3x3 r = half3x3(
        half3(-0.011h,  0.377h, -0.026h),
        half3(-0.032h,  0.761h, -0.093h),
        half3(-0.007h,  0.009h,  1.234h));
    float2 uv = clamp(in.tex_coord, u.uv_bounds.xy, u.uv_bounds.zw);
    half4 cl = SamplePresentScreen(u.screen_id_l, uv, screen0, screen1, screen2, smp);
    half4 cr = SamplePresentScreen(u.screen_id_r, uv, screen0, screen1, screen2, smp);
    return half4(l * cl.rgb + r * cr.rgb, 1.0h);
}

fragment half4 metal_present_interlaced_frag(
    PresentVertOut in [[stage_in]],
    constant PresentUniformData& u [[buffer(1)]],
    texture2d<half> screen0 [[texture(0)]],
    texture2d<half> screen1 [[texture(1)]],
    texture2d<half> screen2 [[texture(2)]],
    sampler smp [[sampler(0)]]) {
    // Use framebuffer fragment Y directly for pixel-exact scanline interleaving even when
    // screen texcoords cover a sub-rectangle or scaled render target.
    int screen_row = int(floor(in.position.y));
    bool use_left = ((screen_row & 1) == u.reverse_interlaced);
    float2 uv = clamp(in.tex_coord, u.uv_bounds.xy, u.uv_bounds.zw);
    half4 c = SamplePresentScreen(use_left ? u.screen_id_l : u.screen_id_r,
                                  uv, screen0, screen1, screen2, smp);
    return half4(c.rgb, 1.0h);
}

// ============================================================================
// Guest Trivial Vertex Shader (Software-Shaded / Fallback Vertex Path)
// ============================================================================

struct MetalVSUniformData {
    uint32_t enable_clip1;
    uint32_t flip_viewport;
    float depth_scale;
    float depth_offset;
    float4 clip_coef;
    uint32_t depth_map;
    uint32_t pad0;
    uint32_t pad1;
    uint32_t pad2;
};

struct GuestTrivialVertexIn {
    float4 position [[attribute(0)]];
    float4 color [[attribute(1)]];
    float2 texcoord0 [[attribute(2)]];
    float2 texcoord1 [[attribute(3)]];
    float2 texcoord2 [[attribute(4)]];
    float texcoord0_w [[attribute(5)]];
    float4 normquat [[attribute(6)]];
    float3 view [[attribute(7)]];
};

struct GuestStageOut {
    float4 position [[position]];
    float clip_distance [[clip_distance]][3];
    float4 primary_color [[user(locn0)]];
    float2 texcoord0 [[user(locn1)]];
    float2 texcoord1 [[user(locn2)]];
    float2 texcoord2 [[user(locn3)]];
    float texcoord0_w [[user(locn4)]];
    float4 normquat [[user(locn5)]];
    float3 view [[user(locn6)]];
};

struct GuestFallbackStageIn {
    float4 position [[position]];
    float4 primary_color [[user(locn0)]];
    float2 texcoord0 [[user(locn1)]];
};

static inline float4 SanitizePicaVertex(float4 vtx_pos) {
    float ndc_z = vtx_pos.z / vtx_pos.w;
    if (ndc_z > 0.0f && ndc_z < 0.000001f) {
        vtx_pos.z = 0.0f;
    }
    if (ndc_z < -1.0f && ndc_z > -1.00001f) {
        vtx_pos.z = -vtx_pos.w;
    }
    return vtx_pos;
}

static inline GuestStageOut ComputeTrivialVS(
    GuestTrivialVertexIn in,
    constant MetalVSUniformData& vs_data) {
    GuestStageOut out;
    out.primary_color = in.color;
    out.texcoord0 = in.texcoord0;
    out.texcoord1 = in.texcoord1;
    out.texcoord2 = in.texcoord2;
    out.texcoord0_w = in.texcoord0_w;
    out.normquat = in.normquat;
    out.view = in.view;

    float4 vtx_pos = SanitizePicaVertex(in.position);
    // Metal NDC Y is +1 at row 0 (top), -1 at row H (bottom), opposite of Vulkan NDC Y.
    // Negating Y when !flip_viewport puts PICA y=-1 at texture row 0, matching Azahar's
    // framebuffer layout, scissor/viewport coordinates, and texture cache orientation 1:1.
    float out_y = vs_data.flip_viewport ? vtx_pos.y : -vtx_pos.y;
    // PICA depth is [-1, 0]. Negated Z gives [0, 1] in Metal NDC (identity map: scale=-1, offset=0).
    // Only when depth_map != 0 (non-identity Z-buffer map) do we remap Z in VS while clamping depth
    // in the encoder and enforcing PICA's z >= -w plane via clip_distance[2].
    float out_z = vs_data.depth_map
                      ? (vtx_pos.z * vs_data.depth_scale + vtx_pos.w * vs_data.depth_offset)
                      : -vtx_pos.z;
    out.position = float4(vtx_pos.x, out_y, out_z, vtx_pos.w);
    // PICA fixed clipping plane z <= 0 (-z >= 0), optional clip plane 1, and z >= -w when depth_map
    float4 clip_pos = vs_data.flip_viewport ? float4(vtx_pos.x, -vtx_pos.y, vtx_pos.z, vtx_pos.w)
                                            : vtx_pos;
    out.clip_distance[0] = -vtx_pos.z;
    out.clip_distance[1] = vs_data.enable_clip1 ? dot(vs_data.clip_coef, clip_pos) : 0.0f;
    out.clip_distance[2] = vs_data.depth_map ? (vtx_pos.z + vtx_pos.w) : 1.0f;
    return out;
}

vertex GuestStageOut guest_trivial_vs_main(
    GuestTrivialVertexIn in [[stage_in]],
    constant MetalVSUniformData& vs_data [[buffer(1)]]) {
    return ComputeTrivialVS(in, vs_data);
}

// ============================================================================
// Precompiled Zero-Stutter Fallback Fragment Shader (Frame-1 Instant Draw)
// ============================================================================

struct MetalFSUniformData {
    int framebuffer_scale;
    int alphatest_ref;
    float depth_scale;
    float depth_offset;
    float shadow_bias_constant;
    float shadow_bias_linear;
    int scissor_x1;
    int scissor_y1;
    int scissor_x2;
    int scissor_y2;
    int fog_lut_offset;
    int proctex_noise_lut_offset;
    int proctex_color_map_offset;
    int proctex_alpha_map_offset;
    int proctex_lut_offset;
    int proctex_diff_lut_offset;
    float proctex_bias;
    int shadow_texture_bias;
    int4 lighting_lut_offset[6];
    float3 fog_color;
    float2 proctex_noise_f;
    float2 proctex_noise_a;
    float2 proctex_noise_p;
    float3 lighting_global_ambient;
    struct LightSrc {
        float3 specular_0;
        float3 specular_1;
        float3 diffuse;
        float3 ambient;
        float3 position;
        packed_float3 spot_direction;
        float dist_atten_bias;
        float dist_atten_scale;
        float _pad0;
        float _pad1;
        float _pad2;
    } light_src[8];
    float4 const_color[6];
    float4 tev_combiner_buffer_color;
    float3 tex_lod_bias;
    float4 tex_border_color[3];
    float4 blend_color;
    float2 tex_lod_scale0;
    float2 tex_lod_scale1;
    float2 tex_lod_scale2;
    float2 tex_lod_scale_pad;
};

// Lightweight precompiled fallback shaders used only during the few milliseconds
// while a specialized MSL fragment shader compiles asynchronously on a worker thread.
// Textured variant (when tex0 is actually referenced by the target FS):
fragment float4 guest_fs_fallback_main(
    GuestFallbackStageIn in [[stage_in]],
    constant MetalFSUniformData& fs [[buffer(2)]],
    texture2d<float> tex0 [[texture(0)]],
    sampler smp0 [[sampler(0)]]) {
    float4 t0 = tex0.sample(smp0, in.texcoord0);
    float4 col = saturate(in.primary_color * t0);
    if (col.a <= (float(fs.alphatest_ref) / 255.0f) - 0.002f && fs.alphatest_ref > 0) {
        discard_fragment();
    }
    return col;
}

// Untextured variant (when tex0 is NOT used): avoids multiplying by unbound zero-texture!
fragment float4 guest_fs_fallback_notex_main(
    GuestFallbackStageIn in [[stage_in]],
    constant MetalFSUniformData& fs [[buffer(2)]]) {
    float4 col = saturate(in.primary_color);
    if (col.a <= (float(fs.alphatest_ref) / 255.0f) - 0.002f && fs.alphatest_ref > 0) {
        discard_fragment();
    }
    return col;
}

// Opaque textured variant (no alpha test active): never runs discard_fragment() on stale alphatest_ref.
fragment float4 guest_fs_fallback_opaque_main(
    GuestFallbackStageIn in [[stage_in]],
    texture2d<float> tex0 [[texture(0)]],
    sampler smp0 [[sampler(0)]]) {
    float4 t0 = tex0.sample(smp0, in.texcoord0);
    return saturate(in.primary_color * t0);
}

// Opaque untextured variant (no alpha test active, tex0 unused).
fragment float4 guest_fs_fallback_notex_opaque_main(
    GuestFallbackStageIn in [[stage_in]]) {
    return saturate(in.primary_color);
}

// ============================================================================
// Experimental Metal 4 Hardware Ray Tracing (Opt-In, Zero Cost When Off)
// ============================================================================

struct MetalRtVertexCapture {
    uint32_t capture_enable;
    uint32_t vtx_base;
    uint32_t vtx_limit;
    uint32_t pad0;
};

struct GuestFragRtOut {
    half4 color [[color(0)]];
    half4 gbuf_pos [[color(1)]];
    half4 gbuf_norm [[color(2)]];
};

vertex GuestStageOut guest_trivial_vs_rt_main(
    GuestTrivialVertexIn in [[stage_in]],
    constant MetalVSUniformData& vs_data [[buffer(1)]],
    uint vid [[vertex_id]],
    device float4* rt_vtx_out [[buffer(17)]],
    constant MetalRtVertexCapture& rt_cap [[buffer(18)]]) {
    GuestStageOut out = ComputeTrivialVS(in, vs_data);
    float3 rt_vp = -out.view;
    float rt_len2 = dot(rt_vp, rt_vp);
    float rt_valid = (isfinite(rt_len2) && rt_len2 > 1e-6f && rt_len2 < 1e10f) ? 1.0f : 0.0f;
    if (rt_cap.capture_enable != 0u && vid < rt_cap.vtx_limit) {
        rt_vtx_out[rt_cap.vtx_base + vid] = float4(rt_vp, rt_valid);
    }
    return out;
}

fragment GuestFragRtOut guest_fs_fallback_rt_main(
    GuestFallbackStageIn in [[stage_in]],
    constant MetalFSUniformData& fs [[buffer(2)]],
    texture2d<float> tex0 [[texture(0)]],
    sampler smp0 [[sampler(0)]]) {
    float4 t0 = tex0.sample(smp0, in.texcoord0);
    float4 col = saturate(in.primary_color * t0);
    if (col.a <= (float(fs.alphatest_ref) / 255.0f) - 0.002f && fs.alphatest_ref > 0) {
        discard_fragment();
    }
    GuestFragRtOut out;
    out.color = half4(col);
    out.gbuf_pos = half4(0.0h);
    out.gbuf_norm = half4(0.5h, 0.5h, 1.0h, 0.0h);
    return out;
}

fragment GuestFragRtOut guest_fs_fallback_notex_rt_main(
    GuestFallbackStageIn in [[stage_in]],
    constant MetalFSUniformData& fs [[buffer(2)]]) {
    float4 col = saturate(in.primary_color);
    if (col.a <= (float(fs.alphatest_ref) / 255.0f) - 0.002f && fs.alphatest_ref > 0) {
        discard_fragment();
    }
    GuestFragRtOut out;
    out.color = half4(col);
    out.gbuf_pos = half4(0.0h);
    out.gbuf_norm = half4(0.5h, 0.5h, 1.0h, 0.0h);
    return out;
}

struct RtDrawBatch {
    uint32_t vtx_base;
    uint32_t idx_base;
    uint32_t tri_base;
    uint32_t tri_count;
    uint32_t topology;   // 0=List, 1=Strip
    uint32_t is_indexed; // 0=non-indexed, 1=indexed u16
    uint32_t vtx_count;
    uint32_t pad0;
};

struct RtAssembleParams {
    uint32_t batch_count;
    uint32_t total_tris;
    uint32_t pad0;
    uint32_t pad1;
};

struct RtTraceParams {
    uint32_t rt_mode;       // 1=RTAO+Shadows, 2=Full, 3=Debug
    uint32_t full_w;
    uint32_t full_h;
    uint32_t half_w;
    uint32_t half_h;
    uint32_t frame_index;
    uint32_t ao_rays;
    uint32_t shadow_rays;
    uint32_t light_count;
    float ambient_ratio;
    float ao_radius_scale;
    float shadow_cone;
    float4 light0_dir;      // xyz = view-space dir toward light, w = active(1/0)
    float4 light1_dir;      // xyz = view-space dir toward light, w = active(1/0)
    float4 light0_color;    // rgb = diffuse weight, a = intensity
    float4 light1_color;    // rgb = diffuse weight, a = intensity
    float scene_radius;
    uint32_t trace_div;
    float pad1;
    float pad2;
};

struct RtDenoiseParams {
    uint32_t width;
    uint32_t height;
    uint32_t step;
    uint32_t trace_div;
};

struct RtCompositeParams {
    uint32_t full_w;
    uint32_t full_h;
    uint32_t rt_mode;
    uint32_t trace_div;
    float strength;
    float ambient_floor;
    float refl_strength;
    float scene_radius;
};

static inline float RtIgn(float2 p, uint32_t frame) {
    float2 pf = p + float(frame & 63u) * float2(5.588238f, 3.1415926f);
    return fract(52.9829189f * fract(dot(pf, float2(0.06711056f, 0.00583715f))));
}

static inline float3 RtCosineHemisphere(float3 n, float u1, float u2) {
    float r = sqrt(max(u1, 0.0f));
    float phi = 6.28318530718f * u2;
    float x = r * cos(phi);
    float y = r * sin(phi);
    float z = sqrt(max(1.0f - u1, 0.0f));
    float3 up = (abs(n.z) < 0.999f) ? float3(0.0f, 0.0f, 1.0f) : float3(1.0f, 0.0f, 0.0f);
    float3 t = normalize(cross(up, n));
    float3 b = cross(n, t);
    return normalize(t * x + b * y + n * z);
}

static inline float3 RtConeSample(float3 dir, float angle, float u1, float u2) {
    float phi = 6.28318530718f * u2;
    float r = angle * sqrt(max(u1, 0.0f));
    float3 up = (abs(dir.z) < 0.999f) ? float3(0.0f, 0.0f, 1.0f) : float3(1.0f, 0.0f, 0.0f);
    float3 t = normalize(cross(up, dir));
    float3 b = cross(dir, t);
    return normalize(dir + (t * cos(phi) + b * sin(phi)) * r);
}

static inline uint32_t RtHash(uint32_t x) {
    x ^= x >> 16u;
    x *= 0x7feb352du;
    x ^= x >> 15u;
    x *= 0x846ca68bu;
    x ^= x >> 16u;
    return x;
}

kernel void rt_assemble_triangles_comp(
    device const float4* rt_vtx_pool [[buffer(0)]],
    device const uint16_t* rt_indices [[buffer(1)]],
    device const RtDrawBatch* rt_batches [[buffer(2)]],
    device packed_float3* rt_tris_out [[buffer(3)]],
    constant RtAssembleParams& params [[buffer(4)]],
    uint gid [[thread_position_in_grid]]) {
    if (gid >= params.total_tris) {
        return;
    }
    // Binary search for owning batch
    uint32_t lo = 0u;
    uint32_t hi = params.batch_count;
    while (lo + 1u < hi) {
        uint32_t mid = (lo + hi) >> 1u;
        if (rt_batches[mid].tri_base <= gid) {
            lo = mid;
        } else {
            hi = mid;
        }
    }
    RtDrawBatch b = rt_batches[lo];
    uint32_t local_tri = gid - b.tri_base;
    if (local_tri >= b.tri_count) {
        uint32_t base = gid * 3u;
        rt_tris_out[base + 0u] = packed_float3(0.0f, 0.0f, 0.0f);
        rt_tris_out[base + 1u] = packed_float3(0.0f, 0.0f, 0.0f);
        rt_tris_out[base + 2u] = packed_float3(0.0f, 0.0f, 0.0f);
        return;
    }
    uint32_t i0, i1, i2;
    if (b.topology == 1u) {
        if ((local_tri & 1u) == 0u) {
            i0 = local_tri;
            i1 = local_tri + 1u;
            i2 = local_tri + 2u;
        } else {
            i0 = local_tri + 1u;
            i1 = local_tri;
            i2 = local_tri + 2u;
        }
    } else {
        i0 = local_tri * 3u + 0u;
        i1 = local_tri * 3u + 1u;
        i2 = local_tri * 3u + 2u;
    }
    if (b.is_indexed != 0u) {
        i0 = uint32_t(rt_indices[b.idx_base + i0]);
        i1 = uint32_t(rt_indices[b.idx_base + i1]);
        i2 = uint32_t(rt_indices[b.idx_base + i2]);
    }
    uint32_t out_base = gid * 3u;
    if (i0 >= b.vtx_count || i1 >= b.vtx_count || i2 >= b.vtx_count) {
        rt_tris_out[out_base + 0u] = packed_float3(0.0f, 0.0f, 0.0f);
        rt_tris_out[out_base + 1u] = packed_float3(0.0f, 0.0f, 0.0f);
        rt_tris_out[out_base + 2u] = packed_float3(0.0f, 0.0f, 0.0f);
        return;
    }
    float4 v0 = rt_vtx_pool[b.vtx_base + i0];
    float4 v1 = rt_vtx_pool[b.vtx_base + i1];
    float4 v2 = rt_vtx_pool[b.vtx_base + i2];
    bool valid = (v0.w > 0.25f && v1.w > 0.25f && v2.w > 0.25f) &&
                 all(isfinite(v0.xyz)) && all(isfinite(v1.xyz)) && all(isfinite(v2.xyz));
    float3 cr = cross(v1.xyz - v0.xyz, v2.xyz - v0.xyz);
    if (!valid || dot(cr, cr) <= 1e-12f) {
        rt_tris_out[out_base + 0u] = packed_float3(0.0f, 0.0f, 0.0f);
        rt_tris_out[out_base + 1u] = packed_float3(0.0f, 0.0f, 0.0f);
        rt_tris_out[out_base + 2u] = packed_float3(0.0f, 0.0f, 0.0f);
        return;
    }
    rt_tris_out[out_base + 0u] = packed_float3(v0.xyz);
    rt_tris_out[out_base + 1u] = packed_float3(v1.xyz);
    rt_tris_out[out_base + 2u] = packed_float3(v2.xyz);
}

kernel void rt_trace_halfres_comp(
    constant RtTraceParams& params [[buffer(0)]],
    metal::raytracing::primitive_acceleration_structure accel_struct [[buffer(1)]],
    texture2d<half, access::read> gbuf_pos [[texture(0)]],
    texture2d<half, access::read> gbuf_norm [[texture(1)]],
    texture2d<half, access::read> color_tex [[texture(2)]],
    texture2d<half, access::write> rt_out [[texture(3)]],
    texture2d<half, access::write> rt_refl_out [[texture(4)]],
    uint2 gid [[thread_position_in_grid]]) {
    using namespace metal::raytracing;
    if (gid.x >= params.half_w || gid.y >= params.half_h) {
        return;
    }
    uint32_t tdiv = max(params.trace_div, 1u);
    uint2 full_coord = min(gid * tdiv + (tdiv >> 1u), uint2(params.full_w - 1u, params.full_h - 1u));
    half4 pos_h = gbuf_pos.read(full_coord);
    if (pos_h.w < 0.25h) {
        rt_out.write(half4(1.0h, 1.0h, 0.0h, 0.0h), gid);
        if (params.rt_mode == 2u) {
            rt_refl_out.write(half4(0.0h), gid);
        }
        return;
    }
    half4 norm_h = gbuf_norm.read(full_coord);
    float3 pos = float3(pos_h.xyz);
    float3 n = float3(norm_h.xyz) * 2.0f - 1.0f;
    float n_len2 = dot(n, n);
    n = (n_len2 > 1e-8f) ? (n * rsqrt(n_len2)) : float3(0.0f, 0.0f, 1.0f);
    if (dot(n, -pos) < 0.0f) {
        n = -n;
    }
    float dist = max(length(pos), 0.1f);
    float bias = clamp(dist * 0.008f, 0.002f, 0.35f);
    float ao_radius = clamp(dist * params.ao_radius_scale, 0.08f, max(params.scene_radius * 0.25f, 1.5f));
    float shadow_max_t = clamp(max(params.scene_radius * 2.0f, dist * 4.0f), 10.0f, 5000.0f);
    float3 origin = pos + n * bias;

    intersector<triangle_data> isect;
    isect.assume_geometry_type(geometry_type::triangle);
    isect.force_opacity(forced_opacity::opaque);

    intersector<triangle_data> any_isect;
    any_isect.assume_geometry_type(geometry_type::triangle);
    any_isect.force_opacity(forced_opacity::opaque);
    any_isect.accept_any_intersection(true);

    // Mode 3: Debug RT (bvh_hit, shadow_occ, ao, valid)
    if (params.rt_mode == 3u) {
        ray r_bvh;
        r_bvh.origin = origin;
        r_bvh.direction = normalize(-pos + n * 0.05f);
        r_bvh.min_distance = 0.0f;
        r_bvh.max_distance = ao_radius * 3.0f;
        auto hit = isect.intersect(r_bvh, accel_struct);
        float bvh_hit = (hit.type == intersection_type::triangle) ? 1.0f : 0.0f;

        float shadow_occ = 0.0f;
        if (params.light0_dir.w > 0.5f) {
            ray rs;
            rs.origin = origin;
            rs.direction = normalize(params.light0_dir.xyz);
            rs.min_distance = bias * 0.5f;
            rs.max_distance = shadow_max_t;
            auto sh = any_isect.intersect(rs, accel_struct);
            shadow_occ = (sh.type == intersection_type::triangle) ? 1.0f : 0.0f;
        }
        float ao_acc = 0.0f;
        float h0 = RtIgn(float2(gid), params.frame_index);
        for (uint32_t i = 0u; i < 2u; ++i) {
            uint32_t seed = RtHash(gid.x * 1973u + gid.y * 9277u + i * 26699u + params.frame_index * 7919u);
            float u1 = fract(h0 + float(i) * 0.5f);
            float u2 = float(seed & 0xFFFFu) / 65536.0f;
            ray ra;
            ra.origin = origin;
            ra.direction = RtCosineHemisphere(n, u1, u2);
            ra.min_distance = 0.0f;
            ra.max_distance = ao_radius;
            auto ah = isect.intersect(ra, accel_struct);
            if (ah.type == intersection_type::triangle) {
                ao_acc += saturate(1.0f - (ah.distance / ao_radius));
            }
        }
        float ao = saturate(1.0f - ao_acc * 0.5f);
        rt_out.write(half4(half(bvh_hit), half(shadow_occ), half(ao), 1.0h), gid);
        return;
    }

    // RTAO (cosine-weighted hemisphere, short contact rays)
    float ao_occ = 0.0f;
    uint32_t ao_n = max(params.ao_rays, 1u);
    float base_u = RtIgn(float2(gid), params.frame_index);
    for (uint32_t i = 0u; i < ao_n; ++i) {
        uint32_t seed = RtHash(gid.x * 1973u + gid.y * 9277u + i * 26699u + params.frame_index * 7919u);
        float u1 = fract(base_u + float(i) / float(ao_n));
        float u2 = float(seed & 0xFFFFu) / 65536.0f;
        ray ra;
        ra.origin = origin;
        ra.direction = RtCosineHemisphere(n, u1, u2);
        ra.min_distance = 0.0f;
        ra.max_distance = ao_radius;
        auto ah = isect.intersect(ra, accel_struct);
        if (ah.type == intersection_type::triangle) {
            float falloff = 1.0f - saturate(ah.distance / ao_radius);
            ao_occ += falloff * falloff;
        }
    }
    float ao = saturate(1.0f - (ao_occ / float(ao_n)) * 0.72f);

    // RT Soft Shadows toward dominant active PICA lights
    float shadow_vis = 1.0f;
    uint32_t sh_n = params.shadow_rays;
    if (params.light_count > 0u && sh_n > 0u) {
        float w_sum = 0.0f;
        float occ_sum = 0.0f;
        for (uint32_t li = 0u; li < min(params.light_count, 2u); ++li) {
            float4 ld = (li == 0u) ? params.light0_dir : params.light1_dir;
            float4 lc = (li == 0u) ? params.light0_color : params.light1_color;
            if (ld.w < 0.5f) continue;
            float3 ldir = normalize(ld.xyz);
            float ndl = dot(n, ldir);
            if (ndl <= 0.02f) continue;
            float lw = max(lc.a, 0.1f);
            uint32_t rays_for_light = (li == 0u) ? sh_n : 1u;
            float l_occ = 0.0f;
            for (uint32_t s = 0u; s < rays_for_light; ++s) {
                uint32_t seed = RtHash(gid.x * 4099u + gid.y * 8191u + (li * 16u + s) * 12289u + params.frame_index * 3571u);
                float u1 = fract(base_u + float(s) * 0.381966f);
                float u2 = float(seed & 0xFFFFu) / 65536.0f;
                ray rs;
                rs.origin = origin;
                rs.direction = RtConeSample(ldir, params.shadow_cone, u1, u2);
                rs.min_distance = bias * 0.5f;
                rs.max_distance = shadow_max_t;
                auto sh = any_isect.intersect(rs, accel_struct);
                if (sh.type == intersection_type::triangle) {
                    l_occ += 1.0f;
                }
            }
            occ_sum += (l_occ / float(rays_for_light)) * lw;
            w_sum += lw;
        }
        if (w_sum > 0.0f) {
            float occ = saturate(occ_sum / w_sum);
            float floor_v = max(params.ambient_ratio, 0.42f);
            shadow_vis = mix(1.0f, floor_v, occ);
        }
    }

    rt_out.write(half4(half(ao), half(shadow_vis), norm_h.w, 1.0h), gid);

    // Lightweight RT reflections (mode 2 only, strictly on high SpecHint surfaces)
    if (params.rt_mode == 2u) {
        half4 refl_c = half4(0.0h);
        if (norm_h.w > 0.25h) {
            float3 view_dir = normalize(pos);
            float3 refl_dir = normalize(reflect(view_dir, n));
            ray rr;
            rr.origin = origin;
            rr.direction = refl_dir;
            rr.min_distance = bias * 0.5f;
            rr.max_distance = ao_radius * 6.0f;
            auto rh = isect.intersect(rr, accel_struct);
            if (rh.type == intersection_type::triangle) {
                float3 hit_p = rr.origin + rr.direction * rh.distance;
                float hit_z = max(-hit_p.z, 0.1f);
                // Reproject view-space hit back into 3DS top-screen rotated coordinates
                float ndc_x = clamp(hit_p.y / (hit_z * 0.42f), -1.0f, 1.0f);
                float ndc_y = clamp(-hit_p.x / (hit_z * 0.70f), -1.0f, 1.0f);
                float2 uv = float2(ndc_x * 0.5f + 0.5f, 0.5f - ndc_y * 0.5f);
                uint2 scoord = uint2(clamp(uv * float2(params.full_w, params.full_h),
                                           float2(0.0f),
                                           float2(float(params.full_w - 1u), float(params.full_h - 1u))));
                half4 sample_c = color_tex.read(scoord);
                float fade = saturate(1.0f - (rh.distance / rr.max_distance));
                refl_c = half4(sample_c.rgb, half(fade * float(norm_h.w)));
            }
        }
        rt_refl_out.write(refl_c, gid);
    }
}

kernel void rt_atrous_denoise_comp(
    constant RtDenoiseParams& params [[buffer(0)]],
    texture2d<half, access::read> rt_in [[texture(0)]],
    texture2d<half, access::read> gbuf_pos [[texture(1)]],
    texture2d<half, access::read> gbuf_norm [[texture(2)]],
    texture2d<half, access::write> rt_out [[texture(3)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= params.width || gid.y >= params.height) {
        return;
    }
    half4 center_rt = rt_in.read(gid);
    if (center_rt.w < 0.25h) {
        rt_out.write(center_rt, gid);
        return;
    }
    uint2 fdims = uint2(gbuf_pos.get_width(), gbuf_pos.get_height());
    uint32_t tdiv = max(params.trace_div, 1u);
    uint2 c_full = min(gid * tdiv + (tdiv >> 1u), fdims - 1u);
    float3 c_pos = float3(gbuf_pos.read(c_full).xyz);
    float3 c_norm = float3(gbuf_norm.read(c_full).xyz) * 2.0f - 1.0f;
    float c_dist = max(length(c_pos), 0.1f);
    float inv_sigma_p = 1.0f / max(c_dist * 0.08f, 0.05f);

    const float k_w[3] = {1.0f, 0.6f, 0.36f};
    float2 sum_val = float2(center_rt.xy);
    float sum_w = 1.0f;
    int step = int(params.step);
    for (int dy = -1; dy <= 1; ++dy) {
        for (int dx = -1; dx <= 1; ++dx) {
            if (dx == 0 && dy == 0) continue;
            int nx = clamp(int(gid.x) + dx * step, 0, int(params.width) - 1);
            int ny = clamp(int(gid.y) + dy * step, 0, int(params.height) - 1);
            uint2 ncoord = uint2(uint32_t(nx), uint32_t(ny));
            half4 n_rt = rt_in.read(ncoord);
            if (n_rt.w < 0.25h) continue;
            uint2 n_full = min(ncoord * tdiv + (tdiv >> 1u), fdims - 1u);
            float3 n_pos = float3(gbuf_pos.read(n_full).xyz);
            float3 n_norm = float3(gbuf_norm.read(n_full).xyz) * 2.0f - 1.0f;
            float nw = pow(max(dot(c_norm, n_norm), 0.0f), 16.0f);
            float pw = exp(-length(n_pos - c_pos) * inv_sigma_p);
            float kw = k_w[abs(dx)] * k_w[abs(dy)];
            float w = kw * nw * pw;
            sum_val += float2(n_rt.xy) * w;
            sum_w += w;
        }
    }
    float2 filtered = sum_val / max(sum_w, 1e-4f);
    rt_out.write(half4(half2(filtered), center_rt.z, center_rt.w), gid);
}

struct RtFullscreenOut {
    float4 position [[position]];
};

vertex RtFullscreenOut rt_composite_vs_main(uint vid [[vertex_id]]) {
    RtFullscreenOut out;
    float2 p = float2((vid == 1u) ? 3.0f : -1.0f, (vid == 2u) ? 3.0f : -1.0f);
    out.position = float4(p, 0.0f, 1.0f);
    return out;
}

// TBDR fullscreen composite via framebuffer fetch ([[color(0)]]):
// zero MTLTextureUsageShaderWrite required, preserves Apple Silicon lossless compression!
fragment half4 rt_composite_fs_main(
    RtFullscreenOut in [[stage_in]],
    half4 dst_col [[color(0)]],
    constant RtCompositeParams& params [[buffer(0)]],
    texture2d<half, access::read> gbuf_pos [[texture(0)]],
    texture2d<half, access::read> gbuf_norm [[texture(1)]],
    texture2d<half, access::read> rt_denoised [[texture(2)]],
    texture2d<half, access::read> rt_refl [[texture(3)]]) {
    uint2 gid = uint2(in.position.xy);
    if (gid.x >= params.full_w || gid.y >= params.full_h) {
        return dst_col;
    }
    half4 pos_h = gbuf_pos.read(gid);
    if (pos_h.w < 0.25h) {
        return dst_col;
    }
    uint32_t tdiv = max(params.trace_div, 1u);
    uint2 hdims = uint2(rt_denoised.get_width(), rt_denoised.get_height());
    uint2 hcoord_near = min(gid / tdiv, hdims - 1u);
    half4 norm_h = gbuf_norm.read(gid);

    if (params.rt_mode == 3u) {
        bool right = (gid.x * 2u >= params.full_w);
        bool bottom = (gid.y * 2u >= params.full_h);
        if (!right && !bottom) {
            return dst_col; // Top-left: original raster
        } else if (right && !bottom) {
            return half4(norm_h.xyz, dst_col.a); // Already encoded in [0, 1]
        } else if (!right && bottom) {
            float d = saturate(length(float3(pos_h.xyz)) / max(params.scene_radius, 1.0f));
            return half4(half(d), half(pos_h.w), half(1.0f - d), dst_col.a);
        } else {
            half4 rt_v = rt_denoised.read(hcoord_near);
            return half4(rt_v.y, rt_v.x, rt_v.z, dst_col.a);
        }
    }

    // 4-tap joint bilateral upsample guided by view-space pos + normal
    float3 c_pos = float3(pos_h.xyz);
    float3 c_norm = float3(norm_h.xyz) * 2.0f - 1.0f;
    float c_dist = max(length(c_pos), 0.1f);
    float inv_sigma_p = 1.0f / max(c_dist * 0.08f, 0.05f);
    uint2 fdims = uint2(params.full_w, params.full_h);

    float2 fcoord = (float2(gid) + 0.5f) / float(tdiv) - 0.5f;
    int2 base = int2(floor(fcoord));
    float2 frac = clamp(fcoord - float2(base), 0.0f, 1.0f);

    float2 acc = float2(0.0f);
    float w_sum = 0.0f;
    for (int dy = 0; dy <= 1; ++dy) {
        for (int dx = 0; dx <= 1; ++dx) {
            int2 tc = clamp(base + int2(dx, dy), int2(0), int2(hdims) - 1);
            uint2 uc = uint2(tc);
            half4 s_rt = rt_denoised.read(uc);
            if (s_rt.w < 0.25h) continue;
            uint2 s_full = min(uc * tdiv + (tdiv >> 1u), fdims - 1u);
            float3 s_pos = float3(gbuf_pos.read(s_full).xyz);
            float3 s_norm = float3(gbuf_norm.read(s_full).xyz) * 2.0f - 1.0f;
            float bw = ((dx == 0) ? (1.0f - frac.x) : frac.x) *
                       ((dy == 0) ? (1.0f - frac.y) : frac.y);
            float nw = pow(max(dot(c_norm, s_norm), 0.0f), 12.0f);
            float pw = exp(-length(s_pos - c_pos) * inv_sigma_p);
            float w = max(bw * nw * pw, 1e-4f);
            acc += float2(s_rt.xy) * w;
            w_sum += w;
        }
    }
    float2 rt_xy = (w_sum > 1e-4f) ? (acc / w_sum) : float2(rt_denoised.read(hcoord_near).xy);
    float ao = rt_xy.x;
    float sh = rt_xy.y;
    float mod_v = max(ao * sh, params.ambient_floor);
    float final_mul = mix(1.0f, mod_v, params.strength);
    half3 rgb = dst_col.rgb * half(final_mul);
    if (params.rt_mode == 2u) {
        half4 refl = rt_refl.read(hcoord_near);
        if (refl.a > 0.01h) {
            rgb = mix(rgb, refl.rgb, clamp(refl.a * half(params.refl_strength), 0.0h, 0.35h));
        }
    }
    return half4(saturate(rgb), dst_col.a);
}
