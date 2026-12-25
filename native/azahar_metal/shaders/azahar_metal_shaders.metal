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
    float4 position [[position, invariant]];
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
    // PICA fixed clipping plane z <= 0 (-z >= 0), optional clip plane 1 (unflipped PICA clip
    // space), and z >= -w when depth_map
    out.clip_distance[0] = -vtx_pos.z;
    out.clip_distance[1] = vs_data.enable_clip1 ? dot(vs_data.clip_coef, vtx_pos) : 0.0f;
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
// Full-Resolution t-space Bidirectional YCoCg Optical Flow Frame Interpolation
// (Zero half-res blur, shadow-lifted YCoCg matching, wide horizontal pan range,
//  RANSAC global pan estimator, 4x4 parabolic sub-pixel refinement, VMF + edge-
//  preserving upsample, midpoint splat + disocclusion confidence map, and
//  anti-ringing 5-tap Catmull-Rom synthesis at native Retina resolution)
// ============================================================================

struct AzaharFGMatchParams {
    uint2 cur_size;
    uint2 block_grid;
    uint2 pred_grid;
    uint  pred_stride;
    uint  flags;
};

struct AzaharFGUpsampleParams {
    uint2 mv_size;
    uint2 fine4_grid;
    uint2 fine8_grid;
    uint  flags;
    uint  pad1;
};

struct AzaharFGFrameMeta {
    uint   scene_cut;
    uint   pad0;
    float2 global_mv;
};

struct AzaharFGInterpUniforms {
    float4 phase;     // { t, 1.0 - t, t - 0.5, 0.0 }
    float4 inv_sizes; // { 1/mv_w, 1/mv_h, 1/surf_w, 1/surf_h }
};

struct AzaharFGCopyOut {
    float4 pos [[position]];
    float2 uv;
};

vertex AzaharFGCopyOut azahar_fg_copy_vert(
    uint vid [[vertex_id]],
    constant float4& rect_ndc [[buffer(0)]]) {
    constexpr float2 kCorners[6] = {
        float2(0.0f, 0.0f), float2(1.0f, 0.0f), float2(0.0f, 1.0f),
        float2(1.0f, 0.0f), float2(1.0f, 1.0f), float2(0.0f, 1.0f),
    };
    const float2 c = kCorners[vid % 6u];
    AzaharFGCopyOut o;
    o.pos = float4(rect_ndc.x + c.x * rect_ndc.z,
                   rect_ndc.y + (1.0f - c.y) * rect_ndc.w,
                   0.0f, 1.0f);
    o.uv = c;
    return o;
}

fragment half4 azahar_fg_copy_frag(
    AzaharFGCopyOut in [[stage_in]],
    texture2d<half, access::sample> primary_tex [[texture(0)]]) {
    constexpr sampler pt(coord::normalized, address::clamp_to_edge, filter::nearest);
    return primary_tex.sample(pt, in.uv);
}

static inline half4 azahar_fi_rgb_to_ycocg(half3 rgb) {
    half co = 0.5h * (rgb.r - rgb.b);
    half t  = rgb.b + co;
    half cg = 0.5h * (rgb.g - t);
    half y  = saturate(t + cg);
    // Smooth shadow-lift strictly on optical-flow feature luma (finite 3x slope at 0,
    // maps [0,1] -> [0,1], boosts dark interior contrast ~2.3-2.7x without changing colors).
    half y_lift = (1.5h * y) / (y + 0.5h);
    return half4(saturate(y_lift), saturate(co + 0.5h), saturate(cg + 0.5h), 1.0h);
}

static inline half azahar_fi_ycocg_dist(half4 a, half4 b) {
    half3 d = abs(a.xyz - b.xyz);
    return d.x + 0.5h * (d.y + d.z);
}

static inline half azahar_fi_rgb_err(half3 a, half3 b) {
    half3 d = abs(a - b);
    half luma_d = dot(d, half3(0.299h, 0.587h, 0.114h));
    half max_d  = max(d.r, max(d.g, d.b));
    return 0.5h * (luma_d + max_d);
}

static inline float2 azahar_fi_vec_median(thread const float2* nb, uint cnt, float2 fallback) {
    if (cnt == 0u) return fallback;
    if (cnt <= 2u) return nb[0];
    uint med_idx = 0u;
    float med_cost = 1e30f;
    for (uint i = 0u; i < cnt; ++i) {
        float cost = 0.0f;
        for (uint j = 0u; j < cnt; ++j) {
            cost += abs(nb[i].x - nb[j].x) + abs(nb[i].y - nb[j].y);
        }
        if (cost < med_cost) {
            med_cost = cost;
            med_idx = i;
        }
    }
    return nb[med_idx];
}

// Phase-adaptive anti-ringing 5-tap Catmull-Rom bicubic sampler strictly clamped
// to the 5-tap cross range [mn, mx]. Zero bilinear softening and zero ringing.
static inline half3 azahar_fi_bicubic_5tap(
    texture2d<half> tex,
    sampler s_lin,
    float2 uv,
    half3 center_rgb,
    float2 tex_size,
    float2 tex_inv,
    thread half& out_edge_c) {
    const float2 pos = uv * tex_size - 0.5f;
    const float2 f = fract(pos);
    if (min(f.x, 1.0f - f.x) < 0.06f && min(f.y, 1.0f - f.y) < 0.06f) {
        out_edge_c = 1.0h;
        return center_rgb;
    }

    const float2 p0 = (floor(pos) + 0.5f) * tex_inv;
    const float2 f2 = f * f;
    const float2 f3 = f2 * f;
    const float2 w0 = f2 - 0.5f * (f3 + f);
    const float2 w1 = 1.5f * f3 - 2.5f * f2 + 1.0f;
    const float2 w3 = 0.5f * (f3 - f2);
    const float2 w2 = 1.0f - w0 - w1 - w3;

    const float2 w12 = w1 + w2;
    const float2 o12 = w2 / max(w12, float2(1e-4f));
    const float2 uv_c = p0 + o12 * tex_inv;
    const float2 uv_l = float2(p0.x - tex_inv.x, uv_c.y);
    const float2 uv_r = float2(p0.x + 2.0f * tex_inv.x, uv_c.y);
    const float2 uv_t = float2(uv_c.x, p0.y - tex_inv.y);
    const float2 uv_b = float2(uv_c.x, p0.y + 2.0f * tex_inv.y);

    const half3 s_c = tex.sample(s_lin, clamp(uv_c, 0.0f, 1.0f)).rgb;
    const half3 s_l = tex.sample(s_lin, clamp(uv_l, 0.0f, 1.0f)).rgb;
    const half3 s_r = tex.sample(s_lin, clamp(uv_r, 0.0f, 1.0f)).rgb;
    const half3 s_t = tex.sample(s_lin, clamp(uv_t, 0.0f, 1.0f)).rgb;
    const half3 s_b = tex.sample(s_lin, clamp(uv_b, 0.0f, 1.0f)).rgb;

    const half wc = half(w12.x * w12.y);
    const half wl = half(w0.x  * w12.y);
    const half wr = half(w3.x  * w12.y);
    const half wt = half(w12.x * w0.y);
    const half wb = half(w12.x * w3.y);
    const half norm = wc + wl + wr + wt + wb;
    const half3 bic = (s_c * wc + s_l * wl + s_r * wr + s_t * wt + s_b * wb) / max(norm, half(1e-4h));

    const half3 mn = min(s_c, min(min(s_l, s_r), min(s_t, s_b)));
    const half3 mx = max(s_c, max(max(s_l, s_r), max(s_t, s_b)));
    const half3 rng = mx - mn;
    out_edge_c = max(rng.r, max(rng.g, rng.b));
    return clamp(bic, mn, mx);
}

static inline float2 azahar_fi_sample_mid_mv(
    texture2d<half> mvMidTex,
    texture2d<half> confMidTex,
    sampler s_lin,
    sampler s_near,
    float2 uv_m,
    thread half4& out_conf) {
    out_conf = confMidTex.sample(s_near, uv_m, level(0.0f));
    return (out_conf.a > 0.75h)
        ? float2(mvMidTex.sample(s_lin, uv_m, level(0.0f)).rg)
        : float2(mvMidTex.sample(s_near, uv_m, level(0.0f)).rg);
}

// Single-pass continuous-phase (t in (0,1)) full-resolution synthesizer operating in t-space.
fragment half4 azahar_fg_interp_frag(
    AzaharFGCopyOut in                   [[stage_in]],
    texture2d<half> texPrev              [[texture(0)]],
    texture2d<half> texCurr              [[texture(1)]],
    texture2d<half> mvMidTex             [[texture(2)]],
    texture2d<half> confMidTex           [[texture(3)]],
    constant AzaharFGInterpUniforms& u   [[buffer(0)]],
    constant AzaharFGFrameMeta* meta     [[buffer(1)]]) {
    constexpr sampler s_lin(coord::normalized, filter::linear, address::clamp_to_edge);
    constexpr sampler s_near(coord::normalized, filter::nearest, address::clamp_to_edge);

    const float2 uv          = in.uv;
    const float  t           = u.phase.x;
    const float  one_m_t     = u.phase.y;
    const float  t_m_half    = u.phase.z;
    const float2 mv_inv      = u.inv_sizes.xy;
    const float2 work_inv    = u.inv_sizes.zw;
    const float2 tex_size    = float2(float(max(texCurr.get_width(), 1u)),
                                      float(max(texCurr.get_height(), 1u)));
    const bool   anchor_curr = (t >= 0.5f);

    if (meta[0].scene_cut != 0u) {
        const half3 rgb = anchor_curr ? texCurr.sample(s_lin, uv).rgb : texPrev.sample(s_lin, uv).rgb;
        return half4(saturate(rgb), 1.0h);
    }

    const float2 gmv = meta[0].global_mv;
    const bool   has_pan = (abs(gmv.x) + abs(gmv.y)) >= 0.5f;
    const float2 gv_uv = clamp(gmv * mv_inv, float2(-0.22f), float2(0.22f));

    // Adaptive t=0.5 lookup with foreground / static-HUD priority during pan.
    half4 conf0;
    float2 v0;
    bool primary_is_fg = false;
    if (has_pan && abs(t_m_half) > 0.02f) {
        half4 conf_u;
        const float2 v_u = azahar_fi_sample_mid_mv(mvMidTex, confMidTex, s_lin, s_near, uv, conf_u);
        if (length(v_u - gmv) > 2.5f) {
            if (length(v_u) > 1.5f) {
                const float2 uv_fg_mid = clamp(uv + t_m_half * clamp(v_u * mv_inv, float2(-0.22f), float2(0.22f)), 0.0f, 1.0f);
                half4 conf_fg;
                const float2 v_fg = azahar_fi_sample_mid_mv(mvMidTex, confMidTex, s_lin, s_near, uv_fg_mid, conf_fg);
                if (length(v_fg - gmv) > 2.5f) {
                    v0 = v_fg;
                    conf0 = conf_fg;
                    primary_is_fg = true;
                }
            } else {
                v0 = v_u;
                conf0 = conf_u;
                primary_is_fg = true;
            }
        }
    }
    if (!primary_is_fg) {
        const float2 uv_mid0 = has_pan ? clamp(uv + t_m_half * gv_uv, 0.0f, 1.0f) : uv;
        v0 = azahar_fi_sample_mid_mv(mvMidTex, confMidTex, s_lin, s_near, uv_mid0, conf0);
    }

    // Pure static early-out (SIMD-uniform so quad_shuffle_xor below remains legal).
    if (!has_pan && simd_all(v0.x == 0.0f && v0.y == 0.0f)) {
        const half3 rgb = anchor_curr ? texCurr.sample(s_lin, uv).rgb : texPrev.sample(s_lin, uv).rgb;
        return half4(saturate(rgb), 1.0h);
    }

    const float2 v0_uv = clamp(v0 * mv_inv, float2(-0.22f), float2(0.22f));
    const float2 uv_p0 = uv + t * v0_uv;
    const float2 uv_c0 = uv - one_m_t * v0_uv;
    const bool in_p0 = (uv_p0.x >= 0.0f && uv_p0.x <= 1.0f && uv_p0.y >= 0.0f && uv_p0.y <= 1.0f);
    const bool in_c0 = (uv_c0.x >= 0.0f && uv_c0.x <= 1.0f && uv_c0.y >= 0.0f && uv_c0.y <= 1.0f);
    const half3 p0 = texPrev.sample(s_lin, clamp(uv_p0, 0.0f, 1.0f)).rgb;
    const half3 c0 = texCurr.sample(s_lin, clamp(uv_c0, 0.0f, 1.0f)).rgb;
    const half err0 = azahar_fi_rgb_err(p0, c0);

    float2 bestV    = v0;
    float2 bestVuv  = v0_uv;
    half3  bestP    = p0;
    half3  bestC    = c0;
    half   bestErr  = err0;
    half4  bestConf = conf0;
    bool   bestInP  = in_p0;
    bool   bestInC  = in_c0;
    float2 bestUvP  = uv_p0;
    float2 bestUvC  = uv_c0;

    const bool is_fg_pixel = primary_is_fg || (has_pan && abs(t_m_half) <= 0.02f && length(v0 - gmv) > 2.5f);

    // Secondary probes strictly gated: zero extra taps on coherent panning pixels.
    if ((err0 > 0.025h || conf0.b < 0.50h) && (has_pan || (abs(v0.x) + abs(v0.y)) > 0.01f)) {
        if (has_pan && !primary_is_fg) {
            half4 conf_u;
            const float2 v_u = azahar_fi_sample_mid_mv(mvMidTex, confMidTex, s_lin, s_near, uv, conf_u);
            if ((abs(v_u.x - bestV.x) + abs(v_u.y - bestV.y)) > 0.5f) {
                const float2 vu_uv = clamp(v_u * mv_inv, float2(-0.22f), float2(0.22f));
                const float2 uv_pu = uv + t * vu_uv;
                const float2 uv_cu = uv - one_m_t * vu_uv;
                const bool in_pu = (uv_pu.x >= 0.0f && uv_pu.x <= 1.0f && uv_pu.y >= 0.0f && uv_pu.y <= 1.0f);
                const bool in_cu = (uv_cu.x >= 0.0f && uv_cu.x <= 1.0f && uv_cu.y >= 0.0f && uv_cu.y <= 1.0f);
                const half3 pu = texPrev.sample(s_lin, clamp(uv_pu, 0.0f, 1.0f)).rgb;
                const half3 cu = texCurr.sample(s_lin, clamp(uv_cu, 0.0f, 1.0f)).rgb;
                const half erru = azahar_fi_rgb_err(pu, cu);
                if (erru <= 0.055h && erru < bestErr * 0.80h && (conf_u.b >= 0.35h || erru < 0.025h)) {
                    bestV = v_u; bestVuv = vu_uv;
                    bestP = pu; bestC = cu; bestErr = erru; bestConf = conf_u;
                    bestInP = in_pu; bestInC = in_cu;
                    bestUvP = uv_pu; bestUvC = uv_cu;
                }
            }
        }

        if (bestErr > 0.035h && abs(t_m_half) > 0.02f && bestInP && bestInC) {
            const float2 uv_mid1 = clamp(uv + t_m_half * bestVuv, 0.0f, 1.0f);
            half4 conf1;
            const float2 v1 = azahar_fi_sample_mid_mv(mvMidTex, confMidTex, s_lin, s_near, uv_mid1, conf1);
            if ((abs(v1.x - bestV.x) + abs(v1.y - bestV.y)) > 0.5f) {
                const float2 v1_uv = clamp(v1 * mv_inv, float2(-0.22f), float2(0.22f));
                const float2 uv_p1 = uv + t * v1_uv;
                const float2 uv_c1 = uv - one_m_t * v1_uv;
                const bool in_p1 = (uv_p1.x >= 0.0f && uv_p1.x <= 1.0f && uv_p1.y >= 0.0f && uv_p1.y <= 1.0f);
                const bool in_c1 = (uv_c1.x >= 0.0f && uv_c1.x <= 1.0f && uv_c1.y >= 0.0f && uv_c1.y <= 1.0f);
                const half3 p1 = texPrev.sample(s_lin, clamp(uv_p1, 0.0f, 1.0f)).rgb;
                const half3 c1 = texCurr.sample(s_lin, clamp(uv_c1, 0.0f, 1.0f)).rgb;
                const half err1 = azahar_fi_rgb_err(p1, c1);
                if (err1 <= 0.055h && err1 < bestErr * 0.80h && (conf1.b >= 0.35h || err1 < 0.025h)) {
                    bestV = v1; bestVuv = v1_uv;
                    bestP = p1; bestC = c1; bestErr = err1; bestConf = conf1;
                    bestInP = in_p1; bestInC = in_c1;
                    bestUvP = uv_p1; bestUvC = uv_c1;
                }
            }
        }

        if (bestErr > 0.050h && has_pan && !is_fg_pixel && (abs(gmv.x - bestV.x) + abs(gmv.y - bestV.y)) > 0.5f) {
            const float2 uv_pg = uv + t * gv_uv;
            const float2 uv_cg = uv - one_m_t * gv_uv;
            const bool in_pg = (uv_pg.x >= 0.0f && uv_pg.x <= 1.0f && uv_pg.y >= 0.0f && uv_pg.y <= 1.0f);
            const bool in_cg = (uv_cg.x >= 0.0f && uv_cg.x <= 1.0f && uv_cg.y >= 0.0f && uv_cg.y <= 1.0f);
            if (in_pg && in_cg) {
                const half3 pg = texPrev.sample(s_lin, uv_pg).rgb;
                const half3 cg = texCurr.sample(s_lin, uv_cg).rgb;
                const half errg = azahar_fi_rgb_err(pg, cg);
                if (errg <= 0.055h && errg < bestErr * 0.80h) {
                    bestV = gmv; bestVuv = gv_uv;
                    bestP = pg; bestC = cg; bestErr = errg;
                    bestConf = conf0;
                    bestInP = true; bestInC = true;
                    bestUvP = uv_pg; bestUvC = uv_cg;
                }
            }
        }
    }

    // Unified single-exit anchor selection (no early returns so quad_shuffle_xor stays SIMD-uniform).
    const float2 uv_cam_p = uv + t * gv_uv;
    const float2 uv_cam_c = uv - one_m_t * gv_uv;
    const bool cam_in_p = (uv_cam_p.x >= 0.0f && uv_cam_p.x <= 1.0f && uv_cam_p.y >= 0.0f && uv_cam_p.y <= 1.0f);
    const bool cam_in_c = (uv_cam_c.x >= 0.0f && uv_cam_c.x <= 1.0f && uv_cam_c.y >= 0.0f && uv_cam_c.y <= 1.0f);
    const bool v0_is_gmv = ((abs(v0.x - gmv.x) + abs(v0.y - gmv.y)) < 0.01f);

    const bool has_valid_match = (bestConf.b >= 0.35h && bestErr <= 0.060h);
    const half4 eff_conf = has_valid_match ? bestConf : conf0;
    const bool is_bg_vec = (length(bestV - gmv) <= 3.5f);
    const bool disocc_cur = (is_bg_vec || bestErr > 0.035h || !has_valid_match) &&
                            (eff_conf.x > 0.5h && eff_conf.y < 0.25h) &&
                            (has_valid_match ? bestInC : cam_in_c);
    const bool disocc_prev = (is_bg_vec || bestErr > 0.035h || !has_valid_match) &&
                             (eff_conf.y > 0.5h && eff_conf.x < 0.25h) &&
                             (has_valid_match ? bestInP : cam_in_p);

    bool   sel_curr = anchor_curr;
    float2 sel_uv = uv;
    half3  sel_rgb = half3(0.0h);
    half3  sel_far_rgb = half3(0.0h);
    bool   sel_blend_ok = false;
    bool   sel_skip_bic = false;
    half   sel_err = bestErr;

    if (!bestInP && bestInC) {
        sel_curr = true;
        sel_uv = clamp(bestUvC, 0.0f, 1.0f);
        sel_rgb = bestC;
    } else if (!bestInC && bestInP) {
        sel_curr = false;
        sel_uv = clamp(bestUvP, 0.0f, 1.0f);
        sel_rgb = bestP;
    } else if (disocc_cur) {
        sel_curr = true;
        if (has_valid_match || is_fg_pixel) {
            sel_uv = clamp(bestUvC, 0.0f, 1.0f);
            sel_rgb = bestC;
        } else {
            sel_uv = clamp(uv_cam_c, 0.0f, 1.0f);
            sel_rgb = v0_is_gmv ? c0 : texCurr.sample(s_lin, sel_uv).rgb;
        }
    } else if (disocc_prev) {
        sel_curr = false;
        if (has_valid_match || is_fg_pixel) {
            sel_uv = clamp(bestUvP, 0.0f, 1.0f);
            sel_rgb = bestP;
        } else {
            sel_uv = clamp(uv_cam_p, 0.0f, 1.0f);
            sel_rgb = v0_is_gmv ? p0 : texPrev.sample(s_lin, sel_uv).rgb;
        }
    } else if (has_valid_match) {
        if ((abs(bestV.x) + abs(bestV.y)) < 0.01f) {
            sel_curr = anchor_curr;
            sel_uv = clamp(anchor_curr ? bestUvC : bestUvP, 0.0f, 1.0f);
            sel_rgb = mix(bestP, bestC, half(t));
            sel_skip_bic = true;
        } else {
            sel_curr = anchor_curr;
            sel_uv = clamp(anchor_curr ? bestUvC : bestUvP, 0.0f, 1.0f);
            sel_rgb = anchor_curr ? bestC : bestP;
            sel_far_rgb = anchor_curr ? bestP : bestC;
            sel_blend_ok = true;
            sel_err = bestErr;
        }
    } else if (is_fg_pixel) {
        const bool pick_curr = (anchor_curr && bestInC) || (!bestInP && bestInC);
        if (pick_curr) {
            sel_curr = true;
            sel_uv = clamp(bestUvC, 0.0f, 1.0f);
            sel_rgb = bestC;
        } else {
            sel_curr = false;
            sel_uv = clamp(bestUvP, 0.0f, 1.0f);
            sel_rgb = bestP;
        }
    } else {
        const bool pick_curr = (anchor_curr && cam_in_c) || (!cam_in_p && cam_in_c);
        if (pick_curr) {
            sel_curr = true;
            sel_uv = clamp(uv_cam_c, 0.0f, 1.0f);
            sel_rgb = v0_is_gmv ? c0 : texCurr.sample(s_lin, sel_uv).rgb;
        } else {
            sel_curr = false;
            sel_uv = clamp(uv_cam_p, 0.0f, 1.0f);
            sel_rgb = v0_is_gmv ? p0 : texPrev.sample(s_lin, sel_uv).rgb;
        }
    }

    // Unified tail: edge-adaptive 5-tap Catmull-Rom bicubic (zero extra taps on flat tiles).
    const half4 a4 = half4(sel_rgb, 0.0h);
    const half3 ax = quad_shuffle_xor(a4, ushort(1)).rgb;
    const half3 ay = quad_shuffle_xor(a4, ushort(2)).rgb;
    const half3 ad = quad_shuffle_xor(a4, ushort(3)).rgb;
    const half3 qmn = min(min(sel_rgb, ax), min(ay, ad));
    const half3 qmx = max(max(sel_rgb, ax), max(ay, ad));
    const half  q_edge = max(qmx.r - qmn.r, max(qmx.g - qmn.g, qmx.b - qmn.b));

    half3 out_rgb = sel_rgb;
    half  edge_c = q_edge;
    const bool want_bic = !sel_skip_bic && (q_edge >= 0.020h);
    if (!simd_all(!want_bic)) {
        if (want_bic) {
            half bic_edge = 0.0h;
            out_rgb = sel_curr
                ? azahar_fi_bicubic_5tap(texCurr, s_lin, sel_uv, sel_rgb, tex_size, work_inv, bic_edge)
                : azahar_fi_bicubic_5tap(texPrev, s_lin, sel_uv, sel_rgb, tex_size, work_inv, bic_edge);
            edge_c = max(q_edge, bic_edge);
        }
    }

    if (sel_blend_ok) {
        const half far_w = (sel_curr ? half(one_m_t) : half(t))
                         * (1.0h - smoothstep(0.015h, 0.035h, edge_c))
                         * (1.0h - smoothstep(0.006h, 0.012h, sel_err));
        if (far_w > 0.01h) {
            out_rgb = mix(out_rgb, sel_far_rgb, far_w);
        }
    }

    return half4(saturate(out_rgb), 1.0h);
}

// Single-pass 1/4 & 1/16 shadow-lifted YCoCg feature pyramid using hardware bilinear 2x2 taps.
kernel void azahar_fg_luma_pyramid(
    texture2d<half, access::sample> src   [[texture(0)]],
    texture2d<half, access::write>  dst4  [[texture(1)]],
    texture2d<half, access::write>  dst16 [[texture(2)]],
    uint2 gid [[thread_position_in_grid]],
    uint2 tid [[thread_position_in_threadgroup]]) {
    threadgroup half4 sh[16][16];
    constexpr sampler lin(coord::pixel, address::clamp_to_edge, filter::linear);
    const uint qw = dst4.get_width();
    const uint qh = dst4.get_height();
    const uint2 cg = min(gid, uint2(max(qw, 1u) - 1u, max(qh, 1u) - 1u));
    const float2 cell = float2(float(src.get_width()) / max(float(qw) * 4.0f, 1.0f),
                               float(src.get_height()) / max(float(qh) * 4.0f, 1.0f));
    const float2 base = float2(cg * 4u) * cell;
    const half4 s00 = src.sample(lin, base + float2(1.0f, 1.0f) * cell);
    const half4 s10 = src.sample(lin, base + float2(3.0f, 1.0f) * cell);
    const half4 s01 = src.sample(lin, base + float2(1.0f, 3.0f) * cell);
    const half4 s11 = src.sample(lin, base + float2(3.0f, 3.0f) * cell);

    const half3 avg_rgb = 0.25h * (s00.rgb + s10.rgb + s01.rgb + s11.rgb);
    const half4 ycc = azahar_fi_rgb_to_ycocg(avg_rgb);
    if (gid.x < qw && gid.y < qh) {
        dst4.write(ycc, gid);
    }

    sh[tid.y][tid.x] = ycc;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if ((tid.x & 3u) == 0u && (tid.y & 3u) == 0u) {
        const uint2 g16 = gid >> 2u;
        if (g16.x < dst16.get_width() && g16.y < dst16.get_height()) {
            const half4 acc = sh[tid.y][tid.x]     + sh[tid.y][tid.x + 1]     + sh[tid.y][tid.x + 2]     + sh[tid.y][tid.x + 3]
                            + sh[tid.y + 1][tid.x] + sh[tid.y + 1][tid.x + 1] + sh[tid.y + 1][tid.x + 2] + sh[tid.y + 1][tid.x + 3]
                            + sh[tid.y + 2][tid.x] + sh[tid.y + 2][tid.x + 1] + sh[tid.y + 2][tid.x + 2] + sh[tid.y + 2][tid.x + 3]
                            + sh[tid.y + 3][tid.x] + sh[tid.y + 3][tid.x + 1] + sh[tid.y + 3][tid.x + 2] + sh[tid.y + 3][tid.x + 3];
            dst16.write(half4(acc.xyz * 0.0625h, 1.0h), g16);
        }
    }
}

// Coarse 8x8 YCoCg block matcher at 1/16 res spanning [-24,+24] x [-12,+12]
// (+/-384 full-res px/frame). Threadgroup: 16x8 (128 threads).
kernel void azahar_fg_block_match_coarse(
    texture2d<half, access::read> cur  [[texture(0)]],
    texture2d<half, access::read> prev [[texture(1)]],
    constant AzaharFGMatchParams& p    [[buffer(0)]],
    device float4* out_mv              [[buffer(1)]],
    uint2 b        [[threadgroup_position_in_grid]],
    uint2 t        [[thread_position_in_threadgroup]],
    uint li        [[thread_index_in_threadgroup]],
    uint sl        [[thread_index_in_simdgroup]],
    uint sg        [[simdgroup_index_in_threadgroup]],
    uint sg_count  [[simdgroups_per_threadgroup]]) {
    (void)t;
    if (b.x >= p.block_grid.x || b.y >= p.block_grid.y) return;

    threadgroup half4 blk[64];
    threadgroup half4 win[56 * 32];
    threadgroup uint  sg_best[8];
    threadgroup float sg_zsad[8];
    threadgroup float3 sg_mean[8];
    threadgroup float sg_var[8];

    const int W = int(p.cur_size.x);
    const int H = int(p.cur_size.y);
    const int2 orig = int2(b) * 8;

    half4 cval = half4(0.0h);
    float zdiff = 0.0f;
    float3 csum = float3(0.0f);
    if (li < 64u) {
        const int2 cpos = clamp(orig + int2(int(li & 7u), int(li >> 3u)), int2(0), int2(W - 1, H - 1));
        cval = cur.read(uint2(cpos));
        blk[li] = cval;
        csum = float3(cval.xyz);
        zdiff = float(azahar_fi_ycocg_dist(cval, prev.read(uint2(cpos))));
    }
    const float z_sg = simd_sum(zdiff);
    const float3 m_sg = simd_sum(csum);
    if (sl == 0u) {
        sg_zsad[sg] = z_sg;
        sg_mean[sg] = m_sg;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float zsad = 0.0f;
    float3 mean = float3(0.0f);
    for (uint i = 0u; i < sg_count; ++i) {
        zsad += sg_zsad[i];
        mean += sg_mean[i];
    }
    mean *= (1.0f / 64.0f);

    float vdiff = 0.0f;
    if (li < 64u) {
        const float3 d = abs(float3(cval.xyz) - mean);
        vdiff = d.x + 0.5f * (d.y + d.z);
    }
    const float v_sg = simd_sum(vdiff);
    if (sl == 0u) sg_var[sg] = v_sg;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float blk_var = 0.0f;
    for (uint i = 0u; i < sg_count; ++i) {
        blk_var += sg_var[i];
    }
    blk_var *= (1.0f / 64.0f);

    // Zero-motion early-out ONLY on textured static blocks; flat dark walls/doors flow through
    // coarse_smooth so pans never punch (0,0) holes into smooth surfaces.
    if (zsad <= 0.02f && blk_var >= 0.025f) {
        if (li == 0u) {
            out_mv[b.y * p.block_grid.x + b.x] = float4(0.0f, 0.0f, zsad, blk_var);
        }
        return;
    }

    for (uint k = li; k < 1792u; k += 128u) {
        const int wy = int(k / 56u);
        const int wx = int(k - uint(wy) * 56u);
        const int2 qpos = clamp(orig + int2(wx - 24, wy - 12), int2(0), int2(W - 1, H - 1));
        win[k] = prev.read(uint2(qpos));
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Stage 1: step-2 25x13 grid (325 positions) covering [-24,+24] x [-12,+12].
    uint key1 = 0xFFFFFFFFu;
    for (uint idx = li; idx < 325u; idx += 128u) {
        const uint gy = idx / 25u;
        const uint gx = idx - gy * 25u;
        const uint ox = gx * 2u;
        const uint oy = gy * 2u;
        half acc = 0.0h;
        const int base = int(oy) * 56 + int(ox);
        for (int y = 0; y < 8; y += 2) {
            const int bi0 = y * 8;
            const int wi0 = base + y * 56;
            acc += azahar_fi_ycocg_dist(blk[bi0],     win[wi0])
                 + azahar_fi_ycocg_dist(blk[bi0 + 2], win[wi0 + 2])
                 + azahar_fi_ycocg_dist(blk[bi0 + 4], win[wi0 + 4])
                 + azahar_fi_ycocg_dist(blk[bi0 + 6], win[wi0 + 6]);
            const int bi1 = bi0 + 8;
            const int wi1 = wi0 + 56;
            acc += azahar_fi_ycocg_dist(blk[bi1 + 1], win[wi1 + 1])
                 + azahar_fi_ycocg_dist(blk[bi1 + 3], win[wi1 + 3])
                 + azahar_fi_ycocg_dist(blk[bi1 + 5], win[wi1 + 5])
                 + azahar_fi_ycocg_dist(blk[bi1 + 7], win[wi1 + 7]);
        }
        const float sad1 = float(acc) + 0.0005f * float(abs(int(ox) - 24) + abs(int(oy) - 12));
        const uint k1 = (as_type<uint>(sad1) & ~0x7FFu) | (oy << 6u) | ox;
        key1 = min(key1, k1);
    }
    key1 = simd_min(key1);
    if (sl == 0u) sg_best[sg] = key1;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Stage 2: Exact 3x3 1-px local refinement with full 64-px YCoCg SAD.
    uint key2 = 0xFFFFFFFFu;
    if (li < 9u) {
        uint best1 = 0xFFFFFFFFu;
        for (uint i = 0u; i < sg_count; ++i) {
            best1 = min(best1, sg_best[i]);
        }
        const int best1_x = int(best1 & 0x3Fu);
        const int best1_y = int((best1 >> 6u) & 0x1Fu);
        const int ry = int(li / 3u) - 1;
        const int rx = int(li % 3u) - 1;
        const uint cx = uint(clamp(best1_x + rx, 0, 48));
        const uint cy = uint(clamp(best1_y + ry, 0, 24));
        half acc = 0.0h;
        const int base = int(cy) * 56 + int(cx);
        for (int y = 0; y < 8; ++y) {
            const int bi = y * 8;
            const int wi = base + y * 56;
            acc += azahar_fi_ycocg_dist(blk[bi],     win[wi])
                 + azahar_fi_ycocg_dist(blk[bi + 1], win[wi + 1])
                 + azahar_fi_ycocg_dist(blk[bi + 2], win[wi + 2])
                 + azahar_fi_ycocg_dist(blk[bi + 3], win[wi + 3])
                 + azahar_fi_ycocg_dist(blk[bi + 4], win[wi + 4])
                 + azahar_fi_ycocg_dist(blk[bi + 5], win[wi + 5])
                 + azahar_fi_ycocg_dist(blk[bi + 6], win[wi + 6])
                 + azahar_fi_ycocg_dist(blk[bi + 7], win[wi + 7]);
        }
        const float sad2 = float(acc) + 0.0005f * float(abs(int(cx) - 24) + abs(int(cy) - 12));
        key2 = (as_type<uint>(sad2) & ~0x7FFu) | (cy << 6u) | cx;
    }
    key2 = simd_min(key2);
    if (sl == 0u) sg_best[sg] = key2;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (sg == 0u) {
        const uint k2 = simd_min(sl < sg_count ? sg_best[sl] : 0xFFFFFFFFu);
        if (sl == 0u) {
            const int dx = int(k2 & 0x3Fu) - 24;
            const int dy = int((k2 >> 6u) & 0x1Fu) - 12;
            float best = as_type<float>(k2 & ~0x7FFu);
            int2 vec = int2(dx, dy);
            if (zsad <= best * 1.01f + 0.04f) {
                vec = int2(0);
                best = zsad;
            }
            out_mv[b.y * p.block_grid.x + b.x] = float4(float(vec.x), float(vec.y), best, blk_var);
        }
    }
}

// Single-threadgroup RANSAC-style dominant global pan estimator + 3x3 confidence-aware
// coarse VMF. Uses a 3DS dual-screen-safe consensus threshold (1/6 of textured blocks) so
// a static textured Bottom Screen never suppresses Top Screen horizontal pan estimation.
kernel void azahar_fg_coarse_smooth(
    constant AzaharFGMatchParams& p [[buffer(0)]],
    device const float4* raw_mv     [[buffer(1)]],
    device float2* smooth_mv        [[buffer(2)]],
    device float2* global_mv_out    [[buffer(3)]],
    uint li       [[thread_index_in_threadgroup]],
    uint sl       [[thread_index_in_simdgroup]],
    uint sg       [[simdgroup_index_in_threadgroup]],
    uint sg_count [[simdgroups_per_threadgroup]]) {
    threadgroup float4 sh[512];
    threadgroup uint   sg_tex[8];
    threadgroup uint   sg_mov[8];
    threadgroup uint   sg_win[8];
    threadgroup uint   th_cnt[256];
    threadgroup float2 th_sum[256];
    threadgroup uint   tg_n_tex;
    threadgroup uint   tg_n_mov;
    threadgroup float2 tg_global_c;

    const uint bx = p.block_grid.x;
    const uint by = p.block_grid.y;
    const uint total = bx * by;
    const uint N = min(total, 512u);

    uint c_tex = 0u;
    uint c_mov = 0u;
    for (uint i = li; i < N; i += 256u) {
        const float4 entry = raw_mv[i];
        sh[i] = entry;
        const bool valid = (entry.w >= 0.018f && entry.z < 14.0f);
        if (valid) {
            c_tex++;
            if ((abs(entry.x) + abs(entry.y)) >= 1.0f) {
                c_mov++;
            }
        }
    }
    const uint stex = simd_sum(c_tex);
    const uint smov = simd_sum(c_mov);
    if (sl == 0u) {
        sg_tex[sg] = stex;
        sg_mov[sg] = smov;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (li == 0u) {
        uint nt = 0u, nm = 0u;
        for (uint i = 0u; i < sg_count; ++i) {
            nt += sg_tex[i];
            nm += sg_mov[i];
        }
        tg_n_tex = nt;
        tg_n_mov = nm;
        tg_global_c = float2(0.0f);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (tg_n_tex > 0u && tg_n_mov * 6u >= tg_n_tex) {
        uint best_cnt = 0u;
        float2 best_sum = float2(0.0f);
        for (uint i = li; i < N; i += 256u) {
            const float4 e = sh[i];
            if (e.w < 0.018f || e.z >= 14.0f || (abs(e.x) + abs(e.y)) < 1.0f) continue;
            uint cnt = 0u;
            float2 svec = float2(0.0f);
            for (uint j = 0u; j < N; ++j) {
                const float4 o = sh[j];
                if (o.w < 0.018f || o.z >= 14.0f || (abs(o.x) + abs(o.y)) < 1.0f) continue;
                if ((abs(o.x - e.x) + abs(o.y - e.y)) <= 2.0f) {
                    cnt++;
                    svec += o.xy;
                }
            }
            if (cnt > best_cnt) {
                best_cnt = cnt;
                best_sum = svec;
            }
        }
        th_cnt[li] = best_cnt;
        th_sum[li] = best_sum;
        const uint k = (best_cnt << 8u) | li;
        const uint km = simd_max(k);
        if (sl == 0u) sg_win[sg] = km;
        threadgroup_barrier(mem_flags::mem_threadgroup);

        if (li == 0u) {
            uint wk = 0u;
            for (uint i = 0u; i < sg_count; ++i) {
                wk = max(wk, sg_win[i]);
            }
            const uint wi = wk & 0xFFu;
            const uint wc = th_cnt[wi];
            tg_global_c = (wc * 6u >= tg_n_tex && wc >= 4u) ? (th_sum[wi] / float(wc)) : float2(0.0f);
            global_mv_out[0] = tg_global_c * 4.0f; // mv4 units
        }
    } else if (li == 0u) {
        global_mv_out[0] = float2(0.0f);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // 3x3 confidence-aware coarse VMF.
    const float2 g_c = tg_global_c;
    for (uint i = li; i < total; i += 256u) {
        if (i >= 512u) {
            smooth_mv[i] = raw_mv[i].xy;
            continue;
        }
        const int cy = int(i / bx);
        const int cx = int(i - uint(cy) * bx);
        const float4 center = sh[i];
        const bool c_valid = (center.w >= 0.018f && center.z < 14.0f);

        float2 nb[9];
        uint nb_cnt = 0u;
        uint agree_cnt = 0u;
        const float tol_c = max(2.0f, 0.25f * (abs(center.x) + abs(center.y)));
        for (int dy = -1; dy <= 1; ++dy) {
            const int ny = cy + dy;
            if (ny < 0 || ny >= int(by)) continue;
            for (int dx = -1; dx <= 1; ++dx) {
                const int nx = cx + dx;
                if (nx < 0 || nx >= int(bx)) continue;
                const uint ni = uint(ny) * bx + uint(nx);
                if (ni >= N) continue;
                const float4 e = sh[ni];
                if (e.w >= 0.018f && e.z < 14.0f) {
                    nb[nb_cnt++] = e.xy;
                    if (c_valid && ni != i && (abs(e.x - center.x) + abs(e.y - center.y)) <= tol_c) {
                        agree_cnt++;
                    }
                }
            }
        }
        if (c_valid && agree_cnt >= 2u) {
            smooth_mv[i] = center.xy;
        } else {
            smooth_mv[i] = azahar_fi_vec_median(nb, nb_cnt, g_c);
        }
    }
}

// Fine 8x8 YCoCg block matcher at 1/4 res: global pan prior + multi-candidate coarse predictor +
// 2-stage search across [-4,+3]. Supports forward (cur->prev) and backward (prev->cur) flow.
// Threadgroup: 8x8 (64 threads).
kernel void azahar_fg_block_match_fine(
    texture2d<half, access::read> cur  [[texture(0)]],
    texture2d<half, access::read> prev [[texture(1)]],
    constant AzaharFGMatchParams& p    [[buffer(0)]],
    device const float2* pred          [[buffer(1)]],
    device float2* out_mv              [[buffer(2)]],
    device atomic_uint* cut_blocks     [[buffer(3)]],
    device const float2* global_mv_buf [[buffer(4)]],
    uint2 b        [[threadgroup_position_in_grid]],
    uint2 t        [[thread_position_in_threadgroup]],
    uint li        [[thread_index_in_threadgroup]],
    uint sl        [[thread_index_in_simdgroup]],
    uint sg        [[simdgroup_index_in_threadgroup]],
    uint sg_count  [[simdgroups_per_threadgroup]]) {
    (void)t;
    if (b.x >= p.block_grid.x || b.y >= p.block_grid.y) return;

    threadgroup half4 blk[64];
    threadgroup half4 win[16 * 16];
    threadgroup uint  sg_best[4];
    threadgroup float sg_zsad[4];
    threadgroup float3 sg_mean[4];
    threadgroup float sg_var[4];
    threadgroup float sg_cand[6][4];

    const int W = int(p.cur_size.x);
    const int H = int(p.cur_size.y);
    const int2 orig = int2(b) * 8;

    const int2 cpos = clamp(orig + int2(int(li & 7u), int(li >> 3u)), int2(0), int2(W - 1, H - 1));
    const half4 cval = cur.read(uint2(cpos));
    blk[li] = cval;
    const float z_sg = simd_sum(float(azahar_fi_ycocg_dist(cval, prev.read(uint2(cpos)))));
    const float3 m_sg = simd_sum(float3(cval.xyz));
    if (sl == 0u) {
        sg_zsad[sg] = z_sg;
        sg_mean[sg] = m_sg;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float zsad = 0.0f;
    float3 mean = float3(0.0f);
    for (uint i = 0u; i < sg_count; ++i) {
        zsad += sg_zsad[i];
        mean += sg_mean[i];
    }
    mean *= (1.0f / 64.0f);

    const float3 vd = abs(float3(cval.xyz) - mean);
    const float v_sg = simd_sum(vd.x + 0.5f * (vd.y + vd.z));
    if (sl == 0u) sg_var[sg] = v_sg;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float blk_var = 0.0f;
    for (uint i = 0u; i < sg_count; ++i) {
        blk_var += sg_var[i];
    }
    blk_var *= (1.0f / 64.0f);

    const bool is_bwd = ((p.flags & 1u) != 0u);
    const float pred_sign = is_bwd ? -1.0f : 1.0f;
    const float2 gmv = global_mv_buf[0] * pred_sign;
    const int2 gmv_i = int2(round(gmv));
    const bool has_gmv = ((abs(gmv.x) + abs(gmv.y)) >= 0.5f);

    int2 cands[6];
    uint n_cand = 0u;
    if (gmv_i.x != 0 || gmv_i.y != 0) {
        cands[n_cand++] = gmv_i;
    }
    if (p.pred_grid.x > 0u && p.pred_grid.y > 0u) {
        const float pred_scale = 4.0f * pred_sign;
        const uint stride = max(p.pred_stride, 1u);
        int2 b_src = int2(b);
        if (is_bwd) {
            b_src = clamp(b_src - int2(round(global_mv_buf[0] * 0.125f)),
                          int2(0), int2(p.block_grid) - 1);
        }
        const uint2 pb = min(uint2(b_src) / stride, p.pred_grid - 1u);
        const uint2 rem = uint2(b_src) - pb * stride;
        const int hx = clamp(int(pb.x) + ((rem.x * 2u < stride) ? -1 : 1), 0, int(p.pred_grid.x) - 1);
        const int hy = clamp(int(pb.y) + ((rem.y * 2u < stride) ? -1 : 1), 0, int(p.pred_grid.y) - 1);
        int2 raw_c[4];
        raw_c[0] = int2(round(pred[pb.y * p.pred_grid.x + pb.x] * pred_scale));
        raw_c[1] = int2(round(pred[pb.y * p.pred_grid.x + uint(hx)] * pred_scale));
        raw_c[2] = int2(round(pred[uint(hy) * p.pred_grid.x + pb.x] * pred_scale));
        raw_c[3] = int2(round(pred[uint(hy) * p.pred_grid.x + uint(hx)] * pred_scale));
        for (uint i = 0u; i < 4u; ++i) {
            const int2 c = raw_c[i];
            if (c.x == 0 && c.y == 0) continue;
            bool dup = false;
            for (uint j = 0u; j < n_cand; ++j) {
                if (cands[j].x == c.x && cands[j].y == c.y) { dup = true; break; }
            }
            if (!dup && n_cand < 6u) {
                cands[n_cand++] = c;
            }
        }
    }

    if (zsad <= 0.025f && !has_gmv && n_cand == 0u) {
        if (li == 0u) {
            out_mv[b.y * p.block_grid.x + b.x] = float2(0.0f);
        }
        return;
    }

    int2 pred_off = int2(0);
    if (n_cand > 0u) {
        for (uint ci = 0u; ci < n_cand; ++ci) {
            const int2 qpos = clamp(cpos + cands[ci], int2(0), int2(W - 1, H - 1));
            const float d_sg = simd_sum(float(azahar_fi_ycocg_dist(cval, prev.read(uint2(qpos)))));
            if (sl == 0u) sg_cand[ci][sg] = d_sg;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        float best_psad = (blk_var >= 0.014f || !has_gmv) ? zsad : 1e9f;
        for (uint ci = 0u; ci < n_cand; ++ci) {
            float psad = 0.0f;
            for (uint i = 0u; i < sg_count; ++i) {
                psad += sg_cand[ci][i];
            }
            if (psad < best_psad) {
                best_psad = psad;
                pred_off = cands[ci];
            }
        }
        if (blk_var < 0.014f && has_gmv && zsad < best_psad * 0.85f) {
            pred_off = int2(0);
        }
    }

    for (uint k = li; k < 256u; k += 64u) {
        const int wx = int(k & 15u);
        const int wy = int(k >> 4u);
        const int2 qpos = clamp(orig + pred_off + int2(wx - 4, wy - 4), int2(0), int2(W - 1, H - 1));
        win[k] = prev.read(uint2(qpos));
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Stage 1: 5x5 grid at 2-px stride ({0,2,4,6,7}) using 32-px checkerboard YCoCg SAD.
    uint key1 = 0xFFFFFFFFu;
    if (li < 25u) {
        const uint gy = li / 5u;
        const uint gx = li - gy * 5u;
        const uint ox = min(gx * 2u, 7u);
        const uint oy = min(gy * 2u, 7u);
        half acc = 0.0h;
        const int base = int(oy) * 16 + int(ox);
        for (int y = 0; y < 8; y += 2) {
            const int bi0 = y * 8;
            const int wi0 = base + y * 16;
            acc += azahar_fi_ycocg_dist(blk[bi0],     win[wi0])
                 + azahar_fi_ycocg_dist(blk[bi0 + 2], win[wi0 + 2])
                 + azahar_fi_ycocg_dist(blk[bi0 + 4], win[wi0 + 4])
                 + azahar_fi_ycocg_dist(blk[bi0 + 6], win[wi0 + 6]);
            const int bi1 = bi0 + 8;
            const int wi1 = wi0 + 16;
            acc += azahar_fi_ycocg_dist(blk[bi1 + 1], win[wi1 + 1])
                 + azahar_fi_ycocg_dist(blk[bi1 + 3], win[wi1 + 3])
                 + azahar_fi_ycocg_dist(blk[bi1 + 5], win[wi1 + 5])
                 + azahar_fi_ycocg_dist(blk[bi1 + 7], win[wi1 + 7]);
        }
        const float sad1 = float(acc) + 0.015f * float(abs(int(ox) - 4) + abs(int(oy) - 4));
        key1 = (as_type<uint>(sad1) & ~0x3FFu) | (oy << 5u) | ox;
    }
    key1 = simd_min(key1);
    if (sl == 0u) sg_best[sg] = key1;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Stage 2: Exact 3x3 1-px local refinement with full 64-px YCoCg SAD.
    uint key2 = 0xFFFFFFFFu;
    if (li < 9u) {
        uint best1 = 0xFFFFFFFFu;
        for (uint i = 0u; i < sg_count; ++i) {
            best1 = min(best1, sg_best[i]);
        }
        const int best1_x = int(best1 & 31u);
        const int best1_y = int((best1 >> 5u) & 31u);
        const int ry = int(li / 3u) - 1;
        const int rx = int(li % 3u) - 1;
        const uint cx = uint(clamp(best1_x + rx, 0, 7));
        const uint cy = uint(clamp(best1_y + ry, 0, 7));
        half acc = 0.0h;
        const int base = int(cy) * 16 + int(cx);
        for (int y = 0; y < 8; ++y) {
            const int bi = y * 8;
            const int wi = base + y * 16;
            acc += azahar_fi_ycocg_dist(blk[bi],     win[wi])
                 + azahar_fi_ycocg_dist(blk[bi + 1], win[wi + 1])
                 + azahar_fi_ycocg_dist(blk[bi + 2], win[wi + 2])
                 + azahar_fi_ycocg_dist(blk[bi + 3], win[wi + 3])
                 + azahar_fi_ycocg_dist(blk[bi + 4], win[wi + 4])
                 + azahar_fi_ycocg_dist(blk[bi + 5], win[wi + 5])
                 + azahar_fi_ycocg_dist(blk[bi + 6], win[wi + 6])
                 + azahar_fi_ycocg_dist(blk[bi + 7], win[wi + 7]);
        }
        const float sad2 = float(acc) + 0.015f * float(abs(int(cx) - 4) + abs(int(cy) - 4));
        key2 = (as_type<uint>(sad2) & ~0x3FFu) | (cy << 5u) | cx;
    }
    key2 = simd_min(key2);
    if (sl == 0u) sg_best[sg] = key2;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (sg == 0u) {
        const uint k2 = simd_min(sl < sg_count ? sg_best[sl] : 0xFFFFFFFFu);
        if (sl == 0u) {
            const int dx = int(k2 & 31u) - 4;
            const int dy = int((k2 >> 5u) & 31u) - 4;
            float best = as_type<float>(k2 & ~0x3FFu);
            int2 vec = pred_off + int2(dx, dy);
            if (!has_gmv) {
                if (zsad <= best * 1.03f + 0.06f) {
                    vec = int2(0);
                    best = zsad;
                }
            } else if (blk_var >= 0.015f && zsad < best * 0.90f) {
                vec = int2(0);
                best = zsad;
            }
            out_mv[b.y * p.block_grid.x + b.x] = float2(vec);
            if (((p.flags & 2u) == 0u) && (best * (1.0f / 64.0f)) > 0.19f) {
                atomic_fetch_add_explicit(cut_blocks, 1u, memory_order_relaxed);
            }
        }
    }
}

// Fine 4x4 YCoCg sub-block refinement + exact 2D parabolic sub-pixel precision (fwd & bwd).
// Threadgroup: 32x1 (1 Apple Silicon SIMD group) per 4x4 block.
kernel void azahar_fg_refine_4x4(
    texture2d<half, access::read> cur  [[texture(0)]],
    texture2d<half, access::read> prev [[texture(1)]],
    constant AzaharFGMatchParams& p    [[buffer(0)]],
    device const float2* fine8_mv      [[buffer(1)]],
    device float2* out_mv4             [[buffer(2)]],
    device const float2* global_mv_buf [[buffer(3)]],
    uint2 b        [[threadgroup_position_in_grid]],
    uint  li       [[thread_index_in_threadgroup]],
    uint  sl       [[thread_index_in_simdgroup]],
    uint  sg       [[simdgroup_index_in_threadgroup]],
    uint  sg_count [[simdgroups_per_threadgroup]],
    uint  sg_size  [[threads_per_simdgroup]]) {
    if (b.x >= p.block_grid.x || b.y >= p.block_grid.y) return;

    threadgroup half4 blk[16];
    threadgroup half4 win[64];
    threadgroup float sh_sad[25];
    threadgroup float sg_zsad[4];
    threadgroup float3 sg_mean[4];
    threadgroup float sg_var[4];
    threadgroup float sg_cand[5][4];
    threadgroup uint  sg_best[4];

    const bool single_sg = (sg_count == 1u && sg_size == 32u);
    const int2 maxP = int2(max(int(p.cur_size.x), 1) - 1, max(int(p.cur_size.y), 1) - 1);
    const int2 orig = int2(b) * 4;

    const bool is_bwd = ((p.flags & 1u) != 0u);
    const float2 gmv = global_mv_buf[0] * (is_bwd ? -1.0f : 1.0f);
    const int2 gmv_i = int2(round(gmv));
    const bool has_gmv = ((abs(gmv.x) + abs(gmv.y)) >= 0.5f);

    int2 cands[5];
    float2 cands_f[5];
    uint n_cand = 0u;
    if (has_gmv && (gmv_i.x != 0 || gmv_i.y != 0)) {
        cands[n_cand] = gmv_i;
        cands_f[n_cand] = gmv;
        n_cand++;
    }
    if (p.pred_grid.x > 0u && p.pred_grid.y > 0u) {
        const uint2 pb = min(b >> 1u, p.pred_grid - 1u);
        const int hx = clamp(int(pb.x) + (((b.x & 1u) == 0u) ? -1 : 1), 0, int(p.pred_grid.x) - 1);
        const int hy = clamp(int(pb.y) + (((b.y & 1u) == 0u) ? -1 : 1), 0, int(p.pred_grid.y) - 1);
        float2 raw_f[4];
        raw_f[0] = fine8_mv[pb.y * p.pred_grid.x + pb.x];
        raw_f[1] = fine8_mv[pb.y * p.pred_grid.x + uint(hx)];
        raw_f[2] = fine8_mv[uint(hy) * p.pred_grid.x + pb.x];
        raw_f[3] = fine8_mv[uint(hy) * p.pred_grid.x + uint(hx)];
        for (uint i = 0u; i < 4u; ++i) {
            const int2 c = int2(round(raw_f[i]));
            if (c.x == 0 && c.y == 0) continue;
            bool dup = false;
            for (uint j = 0u; j < n_cand; ++j) {
                if (cands[j].x == c.x && cands[j].y == c.y) { dup = true; break; }
            }
            if (!dup && n_cand < 5u) {
                cands[n_cand] = c;
                cands_f[n_cand] = raw_f[i];
                n_cand++;
            }
        }
    }

    const int2 cpos = clamp(orig + int2(int(li & 3u), int((li >> 2u) & 3u)), int2(0), maxP);
    half4 cval = half4(0.0h);
    float zdiff = 0.0f;
    float3 csum = float3(0.0f);
    if (li < 16u) {
        cval = cur.read(uint2(cpos));
        blk[li] = cval;
        csum = float3(cval.xyz);
        zdiff = float(azahar_fi_ycocg_dist(cval, prev.read(uint2(cpos))));
    }
    const float z_sg = simd_sum(zdiff);
    const float3 m_sg = simd_sum(csum);
    float zsad = z_sg;
    float3 mean = m_sg;
    if (!single_sg) {
        if (sl == 0u) {
            sg_zsad[sg] = z_sg;
            sg_mean[sg] = m_sg;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        zsad = 0.0f;
        mean = float3(0.0f);
        for (uint i = 0u; i < sg_count; ++i) {
            zsad += sg_zsad[i];
            mean += sg_mean[i];
        }
    }
    mean *= (1.0f / 16.0f);

    if (zsad <= 0.015f && !has_gmv && n_cand == 0u) {
        if (li == 0u) {
            out_mv4[b.y * p.block_grid.x + b.x] = float2(0.0f);
        }
        return;
    }

    float vdiff = 0.0f;
    if (li < 16u) {
        const float3 d = abs(float3(cval.xyz) - mean);
        vdiff = d.x + 0.5f * (d.y + d.z);
    }
    const float v_sg = simd_sum(vdiff);
    float blk_var = v_sg;
    if (!single_sg) {
        if (sl == 0u) sg_var[sg] = v_sg;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        blk_var = 0.0f;
        for (uint i = 0u; i < sg_count; ++i) {
            blk_var += sg_var[i];
        }
    }
    blk_var *= (1.0f / 16.0f);

    int2 pred_off = int2(0);
    float2 pred_f = float2(0.0f);
    if (n_cand > 0u) {
        float best_psad = (blk_var >= 0.014f || !has_gmv) ? zsad : 1e9f;
        if (single_sg) {
            const uint pix = li & 15u;
            const int2 ppos = clamp(orig + int2(int(pix & 3u), int((pix >> 2u) & 3u)), int2(0), maxP);
            const half4 pval = simd_shuffle(cval, ushort(pix));
            const bool is_hi = (li >= 16u);
            for (uint ci = 0u; ci < n_cand; ci += 2u) {
                const bool has_second = (ci + 1u < n_cand);
                float d = 0.0f;
                if (!is_hi || has_second) {
                    const int2 cand = is_hi ? cands[ci + 1u] : cands[ci];
                    const int2 qpos = clamp(ppos + cand, int2(0), maxP);
                    d = float(azahar_fi_ycocg_dist(pval, prev.read(uint2(qpos))));
                }
                d += simd_shuffle_xor(d, ushort(1));
                d += simd_shuffle_xor(d, ushort(2));
                d += simd_shuffle_xor(d, ushort(4));
                d += simd_shuffle_xor(d, ushort(8));
                const float psad0 = simd_shuffle(d, ushort(0));
                if (psad0 < best_psad) { best_psad = psad0; pred_off = cands[ci]; pred_f = cands_f[ci]; }
                if (has_second) {
                    const float psad1 = simd_shuffle(d, ushort(16));
                    if (psad1 < best_psad) { best_psad = psad1; pred_off = cands[ci + 1u]; pred_f = cands_f[ci + 1u]; }
                }
            }
        } else {
            for (uint ci = 0u; ci < n_cand; ++ci) {
                float d = 0.0f;
                if (li < 16u) {
                    const int2 qpos = clamp(cpos + cands[ci], int2(0), maxP);
                    d = float(azahar_fi_ycocg_dist(cval, prev.read(uint2(qpos))));
                }
                const float d_sg = simd_sum(d);
                if (sl == 0u) sg_cand[ci][sg] = d_sg;
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            for (uint ci = 0u; ci < n_cand; ++ci) {
                float psad = 0.0f;
                for (uint i = 0u; i < sg_count; ++i) psad += sg_cand[ci][i];
                if (psad < best_psad) { best_psad = psad; pred_off = cands[ci]; pred_f = cands_f[ci]; }
            }
        }
        if (blk_var < 0.014f && has_gmv && zsad < best_psad * 0.85f) {
            pred_off = int2(0);
            pred_f = float2(0.0f);
        }
    }

    // Flat 4x4 patch during motion: preserve exact sub-pixel predictor (zero 4px quantization).
    if (blk_var < 0.014f && has_gmv && (pred_off.x != 0 || pred_off.y != 0)) {
        if (li == 0u) {
            out_mv4[b.y * p.block_grid.x + b.x] = pred_f;
        }
        return;
    }

    for (uint k = li; k < 64u; k += 32u) {
        const int wx = int(k & 7u);
        const int wy = int(k >> 3u);
        const int2 qpos = clamp(orig + pred_off + int2(wx - 2, wy - 2), int2(0), maxP);
        win[k] = prev.read(uint2(qpos));
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint key = 0xFFFFFFFFu;
    float sad = 0.0f;
    if (li < 25u) {
        const uint oy = li / 5u;
        const uint ox = li - oy * 5u;
        half acc = 0.0h;
        const int base = int(oy) * 8 + int(ox);
        for (int y = 0; y < 4; ++y) {
            const int bi = y * 4;
            const int wi = base + y * 8;
            acc += azahar_fi_ycocg_dist(blk[bi],     win[wi])
                 + azahar_fi_ycocg_dist(blk[bi + 1], win[wi + 1])
                 + azahar_fi_ycocg_dist(blk[bi + 2], win[wi + 2])
                 + azahar_fi_ycocg_dist(blk[bi + 3], win[wi + 3]);
        }
        sad = float(acc);
        if (!single_sg) {
            sh_sad[li] = sad;
        }
        const float sad_biased = sad + 0.006f * float(abs(int(ox) - 2) + abs(int(oy) - 2));
        key = (as_type<uint>(sad_biased) & ~0x3FFu) | (oy << 5u) | ox;
    }
    uint k_best = simd_min(key);

    uint bestOx = 0u, bestOy = 0u;
    float bestSad = 0.0f, cL = 0.0f, cR = 0.0f, cU = 0.0f, cD = 0.0f;
    if (single_sg) {
        bestOx = min(k_best & 31u, 4u);
        bestOy = min((k_best >> 5u) & 31u, 4u);
        bestSad = simd_shuffle(sad, ushort(bestOy * 5u + bestOx));
        cL = simd_shuffle(sad, ushort(bestOy * 5u + (bestOx > 0u ? bestOx - 1u : 0u)));
        cR = simd_shuffle(sad, ushort(bestOy * 5u + (bestOx < 4u ? bestOx + 1u : 4u)));
        cU = simd_shuffle(sad, ushort((bestOy > 0u ? bestOy - 1u : 0u) * 5u + bestOx));
        cD = simd_shuffle(sad, ushort((bestOy < 4u ? bestOy + 1u : 4u) * 5u + bestOx));
    } else {
        if (sl == 0u) sg_best[sg] = k_best;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (li == 0u) {
            k_best = 0xFFFFFFFFu;
            for (uint i = 0u; i < sg_count; ++i) k_best = min(k_best, sg_best[i]);
            bestOx = min(k_best & 31u, 4u);
            bestOy = min((k_best >> 5u) & 31u, 4u);
            bestSad = sh_sad[bestOy * 5u + bestOx];
            cL = sh_sad[bestOy * 5u + (bestOx > 0u ? bestOx - 1u : 0u)];
            cR = sh_sad[bestOy * 5u + (bestOx < 4u ? bestOx + 1u : 4u)];
            cU = sh_sad[(bestOy > 0u ? bestOy - 1u : 0u) * 5u + bestOx];
            cD = sh_sad[(bestOy < 4u ? bestOy + 1u : 4u) * 5u + bestOx];
        }
    }

    if (li == 0u) {
        const int2 vec = pred_off + int2(int(bestOx) - 2, int(bestOy) - 2);
        if (!has_gmv) {
            if ((vec.x != 0 || vec.y != 0) && zsad <= bestSad * 1.03f + 0.02f) {
                out_mv4[b.y * p.block_grid.x + b.x] = float2(0.0f);
                return;
            }
            if (vec.x == 0 && vec.y == 0 && zsad <= 0.06f) {
                out_mv4[b.y * p.block_grid.x + b.x] = float2(0.0f);
                return;
            }
        } else if ((vec.x != 0 || vec.y != 0) && blk_var >= 0.015f && zsad < bestSad * 0.90f) {
            out_mv4[b.y * p.block_grid.x + b.x] = float2(0.0f);
            return;
        }

        float subX = 0.0f;
        if (bestOx > 0u && bestOx < 4u) {
            const float dX = cL - 2.0f * bestSad + cR;
            if (dX > 1e-4f && cL >= bestSad && cR >= bestSad) {
                subX = clamp(0.5f * (cL - cR) / dX, -0.5f, 0.5f);
            }
        }
        float subY = 0.0f;
        if (bestOy > 0u && bestOy < 4u) {
            const float dY = cU - 2.0f * bestSad + cD;
            if (dY > 1e-4f && cU >= bestSad && cD >= bestSad) {
                subY = clamp(0.5f * (cU - cD) / dY, -0.5f, 0.5f);
            }
        }
        if (vec.x == 0 && vec.y == 0) {
            if (abs(subX) < 0.06f) subX = 0.0f;
            if (abs(subY) < 0.06f) subY = 0.0f;
        }
        out_mv4[b.y * p.block_grid.x + b.x] = float2(vec) + float2(subX, subY);
    }
}

static inline float azahar_fi_corner_photo_err(
    texture2d<half, access::sample> prev_l4,
    float2 gid_c,
    half4 c0,
    half4 cx,
    half4 cy,
    float2 v) {
    constexpr sampler s_lin(coord::pixel, address::clamp_to_edge, filter::linear);
    const float2 q0 = gid_c + v;
    const half e = azahar_fi_ycocg_dist(c0, prev_l4.sample(s_lin, q0))
                 + 0.5h * azahar_fi_ycocg_dist(cx, prev_l4.sample(s_lin, q0 + float2(1.0f, 0.0f)))
                 + 0.5h * azahar_fi_ycocg_dist(cy, prev_l4.sample(s_lin, q0 + float2(0.0f, 1.0f)));
    return float(e);
}

// Spatial 3x3 Vector Median Filter (VMF) on 4x4 sub-pixel blocks + winner-take-all
// edge-preserving upsample into RG16Float flow texture (fwd or bwd) + scene-cut metadata.
// Threadgroup: 16x16.
kernel void azahar_fg_upsample_mv(
    device const float2* fine4_mv           [[buffer(0)]],
    device const uint*   cut_blocks         [[buffer(1)]],
    device AzaharFGFrameMeta* meta_out      [[buffer(2)]],
    device const float2* global_mv_buf      [[buffer(3)]],
    constant AzaharFGUpsampleParams& up     [[buffer(4)]],
    texture2d<half, access::write>  mv_tex  [[texture(0)]],
    texture2d<half, access::read>   cur_l4  [[texture(1)]],
    texture2d<half, access::sample> prev_l4 [[texture(2)]],
    uint2 gid [[thread_position_in_grid]],
    uint2 tid [[thread_position_in_threadgroup]],
    uint2 tg  [[threadgroup_position_in_grid]],
    uint  li  [[thread_index_in_threadgroup]]) {
    const uint mw = up.mv_size.x, mh = up.mv_size.y;
    const uint bx4 = up.fine4_grid.x, by4 = up.fine4_grid.y;
    if (gid.x == 0u && gid.y == 0u && (up.flags & 1u) == 0u) {
        const uint total8 = max(up.fine8_grid.x * up.fine8_grid.y, 1u);
        meta_out[0].scene_cut = (cut_blocks[0] * 100u >= total8 * 38u) ? 1u : 0u;
        meta_out[0].pad0 = 0u;
        meta_out[0].global_mv = global_mv_buf[0];
    }

    threadgroup float2 raw_mv[8][8];
    threadgroup float2 filt_mv[6][6];
    threadgroup half4  tg_cur[18][18];
    threadgroup half   tg_diff[18][18];

    const int2 maxB4 = int2(max(int(bx4), 1) - 1, max(int(by4), 1) - 1);
    const int2 maxP  = int2(max(int(mw), 1) - 1,  max(int(mh), 1) - 1);
    const int2 baseB = int2(tg) * 4;
    const int2 lo4   = baseB - int2(2, 2);

    if (li < 64u) {
        const uint ry = li >> 3u;
        const uint rx = li & 7u;
        const int2 cb = clamp(lo4 + int2(int(rx), int(ry)), int2(0), maxB4);
        raw_mv[ry][rx] = fine4_mv[cb.y * int(bx4) + cb.x];
    }
    constexpr sampler s_near(coord::pixel, address::clamp_to_edge, filter::nearest);
    const int2 baseP = int2(tg) * 16 - int2(1, 1);
    for (uint k = li; k < 324u; k += 256u) {
        const uint dy = k / 18u;
        const uint dx = k - dy * 18u;
        const int2 pp = clamp(baseP + int2(int(dx), int(dy)), int2(0), maxP);
        const half4 cv = cur_l4.read(uint2(pp));
        const half4 pv = prev_l4.sample(s_near, float2(pp) + 0.5f);
        tg_cur[dy][dx] = cv;
        tg_diff[dy][dx] = azahar_fi_ycocg_dist(cv, pv);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (li < 36u) {
        const uint fy = li / 6u;
        const uint fx = li - fy * 6u;
        float2 v[9];
        v[0] = raw_mv[fy][fx];          v[1] = raw_mv[fy][fx + 1u];      v[2] = raw_mv[fy][fx + 2u];
        v[3] = raw_mv[fy + 1u][fx];     v[4] = raw_mv[fy + 1u][fx + 1u]; v[5] = raw_mv[fy + 1u][fx + 2u];
        v[6] = raw_mv[fy + 2u][fx];     v[7] = raw_mv[fy + 2u][fx + 1u]; v[8] = raw_mv[fy + 2u][fx + 2u];

        uint med_idx = 4u;
        float med_cost = 0.0f;
        for (uint j = 0u; j < 9u; ++j) {
            med_cost += abs(v[4].x - v[j].x) + abs(v[4].y - v[j].y);
        }
        for (uint i = 0u; i < 9u; ++i) {
            if (i == 4u) continue;
            float cost = 0.0f;
            for (uint j = 0u; j < 9u; ++j) {
                cost += abs(v[i].x - v[j].x) + abs(v[i].y - v[j].y);
            }
            if (cost < med_cost) { med_cost = cost; med_idx = i; }
        }

        const float2 vc = v[4];
        const float tol_c = max(1.5f, 0.25f * (abs(vc.x) + abs(vc.y)));
        uint agree_cnt = 0u;
        float2 sum_agree = float2(0.0f);
        for (uint i = 0u; i < 9u; ++i) {
            if (i == 4u) continue;
            if ((abs(v[i].x - vc.x) + abs(v[i].y - vc.y)) <= tol_c) {
                sum_agree += v[i];
                agree_cnt++;
            }
        }

        float2 anchor = vc;
        float2 sum_coh = sum_agree;
        uint cnt_coh = agree_cnt;
        if (agree_cnt < 2u) {
            anchor = v[med_idx];
            const float tol_m = max(1.5f, 0.25f * (abs(anchor.x) + abs(anchor.y)));
            sum_coh = float2(0.0f);
            cnt_coh = 0u;
            for (uint i = 0u; i < 9u; ++i) {
                if (i == med_idx) continue;
                if ((abs(v[i].x - anchor.x) + abs(v[i].y - anchor.y)) <= tol_m) {
                    sum_coh += v[i];
                    cnt_coh++;
                }
            }
        }

        float2 out_v;
        if (anchor.x == 0.0f && anchor.y == 0.0f && cnt_coh >= 4u) {
            out_v = float2(0.0f);
        } else {
            out_v = (6.0f * anchor + sum_coh) / (6.0f + float(cnt_coh));
            if ((abs(out_v.x) + abs(out_v.y)) < 0.06f) {
                out_v = float2(0.0f);
            }
        }
        filt_mv[fy][fx] = out_v;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (gid.x >= mw || gid.y >= mh) return;

    half d_max3x3 = 0.0h;
    half c_min = 1.0h;
    half c_max = 0.0h;
    for (uint oy = 0u; oy < 3u; ++oy) {
        for (uint ox = 0u; ox < 3u; ++ox) {
            d_max3x3 = max(d_max3x3, tg_diff[tid.y + oy][tid.x + ox]);
            const half cv = tg_cur[tid.y + oy][tid.x + ox].x;
            c_min = min(c_min, cv);
            c_max = max(c_max, cv);
        }
    }

    const float2 fpos = (float2(gid) + 0.5f) * 0.25f - 0.5f;
    const int2 p0 = clamp(int2(floor(fpos)), int2(0), maxB4);
    const int2 p1 = min(p0 + 1, maxB4);
    const float2 frac = clamp(fpos - float2(p0), 0.0f, 1.0f);
    const int2 f0 = clamp(p0 - (baseB - 1), int2(0), int2(5));
    const int2 f1 = clamp(p1 - (baseB - 1), int2(0), int2(5));

    const float2 v00 = filt_mv[f0.y][f0.x];
    const float2 v10 = filt_mv[f0.y][f1.x];
    const float2 v01 = filt_mv[f1.y][f0.x];
    const float2 v11 = filt_mv[f1.y][f1.x];

    // Contrast-gated static zeroing: only zeroes textured static HUD/UI/Bottom Screen,
    // never punches (0,0) holes inside smooth dark moving garage doors or walls.
    const bool all_zero = (abs(v00.x) + abs(v00.y) + abs(v10.x) + abs(v10.y)
                         + abs(v01.x) + abs(v01.y) + abs(v11.x) + abs(v11.y)) == 0.0f;
    if (d_max3x3 < 0.008h && (all_zero || (c_max - c_min) > 0.045h)) {
        mv_tex.write(half4(0.0h), gid);
        return;
    }

    const float spread = max(max(abs(v10.x - v00.x) + abs(v10.y - v00.y),
                                 abs(v01.x - v00.x) + abs(v01.y - v00.y)),
                             abs(v11.x - v00.x) + abs(v11.y - v00.y));
    const float2 gid_c = float2(gid) + 0.5f;
    const half4 c0 = tg_cur[tid.y + 1u][tid.x + 1u];
    const half4 cx = tg_cur[tid.y + 1u][tid.x + 2u];
    const half4 cy = tg_cur[tid.y + 2u][tid.x + 1u];
    float2 mv;
    if (spread <= 1.0f) {
        mv = mix(mix(v00, v10, frac.x), mix(v01, v11, frac.x), frac.y);
    } else {
        const float e00 = azahar_fi_corner_photo_err(prev_l4, gid_c, c0, cx, cy, v00);
        const float e10 = (v10.x == v00.x && v10.y == v00.y)
                        ? e00
                        : azahar_fi_corner_photo_err(prev_l4, gid_c, c0, cx, cy, v10);
        const float e01 = (v01.x == v00.x && v01.y == v00.y)
                        ? e00
                        : ((v01.x == v10.x && v01.y == v10.y)
                               ? e10
                               : azahar_fi_corner_photo_err(prev_l4, gid_c, c0, cx, cy, v01));
        const float e11 = (v11.x == v00.x && v11.y == v00.y)
                        ? e00
                        : ((v11.x == v10.x && v11.y == v10.y)
                               ? e10
                               : ((v11.x == v01.x && v11.y == v01.y)
                                      ? e01
                                      : azahar_fi_corner_photo_err(prev_l4, gid_c, c0, cx, cy, v11)));
        const float s00 = max((1.0f - frac.x) * (1.0f - frac.y), 0.02f);
        const float s10 = max(frac.x * (1.0f - frac.y), 0.02f);
        const float s01 = max((1.0f - frac.x) * frac.y, 0.02f);
        const float s11 = max(frac.x * frac.y, 0.02f);
        float best_cost = e00 + (1.0f - s00) * 0.015f;
        mv = v00;
        const float c10 = e10 + (1.0f - s10) * 0.015f;
        if (c10 < best_cost) { best_cost = c10; mv = v10; }
        const float c01 = e01 + (1.0f - s01) * 0.015f;
        if (c01 < best_cost) { best_cost = c01; mv = v01; }
        const float c11 = e11 + (1.0f - s11) * 0.015f;
        if (c11 < best_cost) { mv = v11; }
    }
    mv_tex.write(half4(half(mv.x), half(mv.y), 0.0h, 0.0h), gid);
}

static inline uint azahar_fi_pack_mid_mv(uint prio, float2 v) {
    const uint qx = uint(clamp(int(round(v.x * 8.0f)) + 2048, 0, 4095));
    const uint qy = uint(clamp(int(round(v.y * 8.0f)) + 2048, 0, 4095));
    return (clamp(prio, 1u, 255u) << 24u) | (qx << 12u) | qy;
}

static inline float2 azahar_fi_unpack_mid_mv(uint packed) {
    const float vx = (float((packed >> 12u) & 0xFFFu) - 2048.0f) * 0.125f;
    const float vy = (float(packed & 0xFFFu) - 2048.0f) * 0.125f;
    return float2(vx, vy);
}

static inline float azahar_fi_patch5_err(
    texture2d<half, access::sample> texA,
    texture2d<half, access::sample> texB,
    float2 posA,
    float2 posB) {
    constexpr sampler s_lin(coord::pixel, address::clamp_to_edge, filter::linear);
    const half e = 0.40h * azahar_fi_ycocg_dist(texA.sample(s_lin, posA), texB.sample(s_lin, posB))
                 + 0.15h * azahar_fi_ycocg_dist(texA.sample(s_lin, posA + float2( 1.0f, 0.0f)), texB.sample(s_lin, posB + float2( 1.0f, 0.0f)))
                 + 0.15h * azahar_fi_ycocg_dist(texA.sample(s_lin, posA + float2(-1.0f, 0.0f)), texB.sample(s_lin, posB + float2(-1.0f, 0.0f)))
                 + 0.15h * azahar_fi_ycocg_dist(texA.sample(s_lin, posA + float2(0.0f,  1.0f)), texB.sample(s_lin, posB + float2(0.0f,  1.0f)))
                 + 0.15h * azahar_fi_ycocg_dist(texA.sample(s_lin, posA + float2(0.0f, -1.0f)), texB.sample(s_lin, posB + float2(0.0f, -1.0f)));
    return float(e);
}

static inline half azahar_fi_l4_grad(
    texture2d<half, access::sample> tex,
    float2 pos) {
    constexpr sampler s_near(coord::pixel, address::clamp_to_edge, filter::nearest);
    const half4 c = tex.sample(s_near, pos);
    half g = azahar_fi_ycocg_dist(c, tex.sample(s_near, pos + float2( 1.0f, 0.0f)));
    g = max(g, azahar_fi_ycocg_dist(c, tex.sample(s_near, pos + float2(-1.0f, 0.0f))));
    g = max(g, azahar_fi_ycocg_dist(c, tex.sample(s_near, pos + float2(0.0f,  1.0f))));
    g = max(g, azahar_fi_ycocg_dist(c, tex.sample(s_near, pos + float2(0.0f, -1.0f))));
    return g;
}

// Forward-backward midpoint (t=0.5) motion-vector splatting. Threadgroup: 16x16.
kernel void azahar_fg_splat_mid(
    device atomic_uint* mid_packed          [[buffer(0)]],
    device const float2* global_mv_buf      [[buffer(1)]],
    constant AzaharFGUpsampleParams& up     [[buffer(2)]],
    texture2d<half, access::sample> fwd_mv  [[texture(0)]],
    texture2d<half, access::sample> bwd_mv  [[texture(1)]],
    texture2d<half, access::sample> cur_l4  [[texture(2)]],
    texture2d<half, access::sample> prev_l4 [[texture(3)]],
    uint2 gid [[thread_position_in_grid]]) {
    const uint mw = up.mv_size.x, mh = up.mv_size.y;
    if (gid.x >= mw || gid.y >= mh) return;

    constexpr sampler s_lin(coord::pixel, address::clamp_to_edge, filter::linear);
    constexpr sampler s_near(coord::pixel, address::clamp_to_edge, filter::nearest);
    const float2 gid_c = float2(gid) + 0.5f;
    const float2 gmv = global_mv_buf[0];
    const float gmv_len = length(gmv);

    const float2 v_f = float2(fwd_mv.sample(s_near, gid_c).rg);
    const float vf_len = length(v_f);
    const float2 v_b_at_prev = float2(bwd_mv.sample(s_lin, gid_c + v_f).rg);
    const float fb_err_f = length(v_f + v_b_at_prev);
    const float fb_tol_f = max(1.25f, 0.14f * (vf_len + length(v_b_at_prev)));
    if (fb_err_f <= fb_tol_f || vf_len < 0.01f) {
        const float p_err_f = azahar_fi_patch5_err(cur_l4, prev_l4, gid_c, gid_c + v_f);
        if ((fb_err_f <= fb_tol_f && p_err_f < 0.14f) || (vf_len < 0.01f && p_err_f < 0.02f)) {
            const float rel = saturate(1.0f - p_err_f * 2.5f - saturate((fb_err_f - fb_tol_f * 0.5f) * 0.4f) * 0.6f);
            const float fg_diff_f = length(v_f - gmv);
            bool fg_ok_f = false;
            if (rel > 0.72f && fb_err_f <= max(1.0f, 0.10f * vf_len) && p_err_f < 0.08f && fg_diff_f > 0.5f) {
                fg_ok_f = (azahar_fi_l4_grad(cur_l4, gid_c) >= 0.025h);
            }
            uint prio = 1u + uint(rel * 160.0f) + (fg_ok_f ? min(85u, uint(fg_diff_f * 4.0f)) : 0u);
            if (vf_len < 0.25f && gmv_len > 2.0f && p_err_f < 0.015f) {
                prio = min(255u, prio + 85u);
            }
            const int2 qf = int2(round(float2(gid) + 0.5f * v_f));
            if (qf.x >= 0 && qf.x < int(mw) && qf.y >= 0 && qf.y < int(mh)) {
                atomic_fetch_max_explicit(&mid_packed[uint(qf.y) * mw + uint(qf.x)],
                                          azahar_fi_pack_mid_mv(prio, v_f), memory_order_relaxed);
            }
        }
    }

    const float2 v_b = float2(bwd_mv.sample(s_near, gid_c).rg);
    const float vb_len = length(v_b);
    const float2 v_f_at_cur = float2(fwd_mv.sample(s_lin, gid_c + v_b).rg);
    const float fb_err_b = length(v_b + v_f_at_cur);
    const float fb_tol_b = max(1.25f, 0.14f * (vb_len + length(v_f_at_cur)));
    if (fb_err_b <= fb_tol_b || vb_len < 0.01f) {
        const float p_err_b = azahar_fi_patch5_err(prev_l4, cur_l4, gid_c, gid_c + v_b);
        if ((fb_err_b <= fb_tol_b && p_err_b < 0.14f) || (vb_len < 0.01f && p_err_b < 0.02f)) {
            const float2 v_eq = -v_b;
            const float rel = saturate(1.0f - p_err_b * 2.5f - saturate((fb_err_b - fb_tol_b * 0.5f) * 0.4f) * 0.6f);
            const float fg_diff_b = length(v_eq - gmv);
            bool fg_ok_b = false;
            if (rel > 0.72f && fb_err_b <= max(1.0f, 0.10f * vb_len) && p_err_b < 0.08f && fg_diff_b > 0.5f) {
                fg_ok_b = (azahar_fi_l4_grad(prev_l4, gid_c) >= 0.025h);
            }
            uint prio = 1u + uint(rel * 160.0f) + (fg_ok_b ? min(85u, uint(fg_diff_b * 4.0f)) : 0u);
            if (vb_len < 0.25f && gmv_len > 2.0f && p_err_b < 0.015f) {
                prio = min(255u, prio + 85u);
            }
            prio = max(1u, prio - 1u);
            const int2 qb = int2(round(float2(gid) + 0.5f * v_b));
            if (qb.x >= 0 && qb.x < int(mw) && qb.y >= 0 && qb.y < int(mh)) {
                atomic_fetch_max_explicit(&mid_packed[uint(qb.y) * mw + uint(qb.x)],
                                          azahar_fi_pack_mid_mv(prio, v_eq), memory_order_relaxed);
            }
        }
    }
}

// Resolve midpoint (t=0.5) motion field + coherent-interior / foreground / background-preferring
// disocclusion hole-fill + 4-channel confidence map (disocc_cur, occ_prev, flow_quality, smooth_mv).
// Threadgroup: 16x16.
kernel void azahar_fg_resolve_mid(
    device const uint*   mid_packed             [[buffer(0)]],
    device const float2* global_mv_buf          [[buffer(1)]],
    constant AzaharFGUpsampleParams& up         [[buffer(2)]],
    texture2d<half, access::write>  out_mv_tex  [[texture(0)]],
    texture2d<half, access::write>  out_conf    [[texture(1)]],
    texture2d<half, access::sample> fwd_mv      [[texture(2)]],
    texture2d<half, access::sample> bwd_mv      [[texture(3)]],
    texture2d<half, access::sample> cur_l4      [[texture(4)]],
    texture2d<half, access::sample> prev_l4     [[texture(5)]],
    uint2 gid [[thread_position_in_grid]],
    uint2 tid [[thread_position_in_threadgroup]],
    uint2 tg  [[threadgroup_position_in_grid]],
    uint  li  [[thread_index_in_threadgroup]]) {
    const uint mw = up.mv_size.x, mh = up.mv_size.y;
    threadgroup uint sh_p[18][18];
    const int2 maxP = int2(max(int(mw), 1) - 1, max(int(mh), 1) - 1);
    const int2 baseP = int2(tg) * 16 - int2(1, 1);

    for (uint k = li; k < 324u; k += 256u) {
        const uint dy = k / 18u;
        const uint dx = k - dy * 18u;
        const int2 pp = clamp(baseP + int2(int(dx), int(dy)), int2(0), maxP);
        sh_p[dy][dx] = mid_packed[uint(pp.y) * mw + uint(pp.x)];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (gid.x >= mw || gid.y >= mh) return;

    constexpr sampler s_near(coord::pixel, address::clamp_to_edge, filter::nearest);
    const float2 gid_c = float2(gid) + 0.5f;
    const float2 gmv = global_mv_buf[0];
    const uint center_p = sh_p[tid.y + 1u][tid.x + 1u];
    float2 mv = gmv;
    if (center_p != 0u) {
        mv = azahar_fi_unpack_mid_mv(center_p);
    } else {
        float2 nb_v[8];
        uint nb_cnt = 0u;
        for (uint oy = 0u; oy < 3u; ++oy) {
            for (uint ox = 0u; ox < 3u; ++ox) {
                if (ox == 1u && oy == 1u) continue;
                const uint np = sh_p[tid.y + oy][tid.x + ox];
                if (np == 0u) continue;
                nb_v[nb_cnt++] = azahar_fi_unpack_mid_mv(np);
            }
        }
        bool filled_interior = false;
        if (nb_cnt >= 5u) {
            const float2 v_med = azahar_fi_vec_median(nb_v, nb_cnt, gmv);
            uint coh_cnt = 0u;
            for (uint i = 0u; i < nb_cnt; ++i) {
                if (length(nb_v[i] - v_med) <= 2.0f) coh_cnt++;
            }
            if (coh_cnt >= 4u) {
                mv = v_med;
                filled_interior = true;
            }
        }
        if (!filled_interior && length(gmv) > 1.5f && nb_cnt >= 2u) {
            const float2 fwd_c = float2(fwd_mv.sample(s_near, gid_c).rg);
            const float2 bwd_c = -float2(bwd_mv.sample(s_near, gid_c).rg);
            const bool bg_ev = (length(fwd_c - gmv) <= 3.5f) || (length(bwd_c - gmv) <= 3.5f);
            if (!bg_ev) {
                float2 fg_nb[8];
                uint fg_cnt = 0u;
                for (uint i = 0u; i < nb_cnt; ++i) {
                    if (length(nb_v[i] - gmv) > 3.5f) {
                        fg_nb[fg_cnt++] = nb_v[i];
                    }
                }
                if (fg_cnt >= 2u) {
                    mv = azahar_fi_vec_median(fg_nb, fg_cnt, float2(0.0f));
                    filled_interior = true;
                }
            }
        }
        if (!filled_interior) {
            bool found = false;
            float best_d = 1e30f;
            for (uint i = 0u; i < nb_cnt; ++i) {
                const float d = length(nb_v[i] - gmv);
                if (!found || d < best_d) { found = true; best_d = d; mv = nb_v[i]; }
            }
            if (!found) {
                const int2 offs[8] = {
                    int2(3, 0), int2(-3, 0), int2(0, 3), int2(0, -3),
                    int2(6, 0), int2(-6, 0), int2(0, 6), int2(0, -6)
                };
                for (uint i = 0u; i < 8u; ++i) {
                    const int2 qp = clamp(int2(gid) + offs[i], int2(0), maxP);
                    const uint np = mid_packed[uint(qp.y) * mw + uint(qp.x)];
                    if (np == 0u) continue;
                    const float2 nv = azahar_fi_unpack_mid_mv(np);
                    const float d = length(nv - gmv);
                    if (!found || d < best_d) { found = true; best_d = d; mv = nv; }
                }
            }
        }
    }

    const float2 q_cur  = gid_c - 0.5f * mv;
    const float2 q_prev = gid_c + 0.5f * mv;
    const bool in_cur  = (q_cur.x >= 0.0f && q_cur.x < float(mw) && q_cur.y >= 0.0f && q_cur.y < float(mh));
    const bool in_prev = (q_prev.x >= 0.0f && q_prev.x < float(mw) && q_prev.y >= 0.0f && q_prev.y < float(mh));
    const float tol = max(1.25f, 0.14f * length(mv));
    const bool cur_ok  = in_cur  && (length(float2(fwd_mv.sample(s_near, q_cur).rg) - mv) <= tol);
    const bool prev_ok = in_prev && (length(-float2(bwd_mv.sample(s_near, q_prev).rg) - mv) <= tol);
    const half disocc_cur = (cur_ok && !prev_ok) ? 1.0h : 0.0h;
    const half occ_prev   = (prev_ok && !cur_ok) ? 1.0h : 0.0h;
    half flow_quality = 0.0h;
    if (cur_ok && prev_ok) {
        const float perr = azahar_fi_patch5_err(cur_l4, prev_l4, q_cur, q_prev);
        flow_quality = saturate(1.0h - (half(perr) - 0.045h) * 10.0h);
    }
    const uint pL = sh_p[tid.y + 1u][tid.x];
    const uint pR = sh_p[tid.y + 1u][tid.x + 2u];
    const uint pU = sh_p[tid.y][tid.x + 1u];
    const uint pD = sh_p[tid.y + 2u][tid.x + 1u];
    half smooth_mv = 0.0h;
    if (pL != 0u && pR != 0u && pU != 0u && pD != 0u) {
        const bool okL = (length(azahar_fi_unpack_mid_mv(pL) - mv) <= 1.25f);
        const bool okR = (length(azahar_fi_unpack_mid_mv(pR) - mv) <= 1.25f);
        const bool okU = (length(azahar_fi_unpack_mid_mv(pU) - mv) <= 1.25f);
        const bool okD = (length(azahar_fi_unpack_mid_mv(pD) - mv) <= 1.25f);
        if (okL && okR && okU && okD) {
            smooth_mv = 1.0h;
        }
    }
    out_conf.write(half4(disocc_cur, occ_prev, flow_quality, smooth_mv), gid);

    if (abs(mv.x) < 0.002f && abs(mv.y) < 0.002f) {
        const half d = azahar_fi_ycocg_dist(cur_l4.sample(s_near, gid_c), prev_l4.sample(s_near, gid_c));
        out_mv_tex.write((d < 0.008h) ? half4(0.0h) : half4(0.001h, 0.0h, 0.0h, 0.0h), gid);
    } else {
        out_mv_tex.write(half4(half(mv.x), half(mv.y), 0.0h, 0.0h), gid);
    }
}

