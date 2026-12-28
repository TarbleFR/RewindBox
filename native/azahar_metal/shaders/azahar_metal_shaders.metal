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
    half4 primary_color [[user(locn0)]];
    float2 texcoord0 [[user(locn1)]];
    float2 texcoord1 [[user(locn2)]];
    float2 texcoord2 [[user(locn3)]];
    float texcoord0_w [[user(locn4)]];
    float4 normquat [[user(locn5)]];
    float3 view [[user(locn6)]];
};

struct GuestFallbackStageIn {
    float4 position [[position]];
    half4 primary_color [[user(locn0)]];
    float2 texcoord0 [[user(locn1)]];
};

struct GuestLitFallbackStageIn {
    float4 position [[position]];
    half4 primary_color [[user(locn0)]];
    float2 texcoord0 [[user(locn1)]];
    float2 texcoord1 [[user(locn2)]];
    float4 normquat [[user(locn5)]];
    float3 view [[user(locn6)]];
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
    out.primary_color = half4(in.color);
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
    float tev_combiner_buffer_color_a_f;
    float _pad0;
    int4 lighting_lut_offset[6];
    float2 proctex_noise_f;
    float2 proctex_noise_a;
    float2 proctex_noise_p;
    half4 fog_color;
    half4 lighting_global_ambient;
    half4 tev_combiner_buffer_color;
    half4 blend_color;
    half4 const_color[6];
    half4 tex_border_color[3];
    float4 tex_lod_bias;
    struct LightSrc {
        half4 specular_0;
        half4 specular_1;
        half4 diffuse;
        half4 ambient;
        half4 spot_direction;
        float dist_atten_bias;
        float dist_atten_scale;
        float4 position;
    } light_src[8];
};

static inline half3 ComputeFallbackLighting(
    float4 normquat,
    float3 view_pos,
    constant MetalFSUniformData& fs) {
    float q_len_sq = dot(normquat, normquat);
    half3 n = half3(0.0h, 0.0h, 1.0h);
    if (q_len_sq > 1e-8f) {
        half4 q = half4(normquat * rsqrt(q_len_sq));
        half3 t = 2.0h * cross(q.xyz, half3(0.0h, 0.0h, 1.0h));
        n = half3(0.0h, 0.0h, 1.0h) + q.w * t + cross(q.xyz, t);
    }
    half3 lit = fs.lighting_global_ambient.rgb + fs.light_src[0].ambient.rgb;
    float3 l0 = fs.light_src[0].position.xyz;
    float l0_len_sq = dot(l0, l0);
    if (l0_len_sq > 1e-6f) {
        float3 lv = (l0_len_sq > 1.5f) ? (l0 + view_pos) : l0;
        half3 ld = half3(lv * rsqrt(max(dot(lv, lv), 1e-8f)));
        half ndl = max(dot(n, ld), 0.0h);
        lit += fs.light_src[0].diffuse.rgb * (0.25h + 0.75h * ndl);
    } else {
        lit += half3(0.20h);
    }
    // Bloom-safe clamp: prevents dark indoor rooms from blowing out HDR bloom while keeping
    // characters, doors, and scenery immediately visible instead of a pitch-black screen.
    return clamp(lit, half3(0.10h), half3(0.95h));
}

// Lightweight precompiled fallback shaders used only during the brief window
// while a specialized MSL fragment shader compiles asynchronously on a worker thread.
// Textured variant (when tex0 is actually referenced by the target FS):
fragment half4 guest_fs_fallback_main(
    GuestFallbackStageIn in [[stage_in]],
    constant MetalFSUniformData& fs [[buffer(2)]],
    texture2d<half> tex0 [[texture(0)]],
    sampler smp0 [[sampler(0)]]) {
    half4 t0 = tex0.sample(smp0, in.texcoord0);
    half4 col = saturate(in.primary_color * t0);
    if (col.a <= (half(fs.alphatest_ref) / 255.0h) - 0.002h && fs.alphatest_ref > 0) {
        discard_fragment();
    }
    return col;
}

// Untextured variant (when tex0 is NOT used): avoids multiplying by unbound zero-texture!
fragment half4 guest_fs_fallback_notex_main(
    GuestFallbackStageIn in [[stage_in]],
    constant MetalFSUniformData& fs [[buffer(2)]]) {
    half4 col = saturate(in.primary_color);
    if (col.a <= (half(fs.alphatest_ref) / 255.0h) - 0.002h && fs.alphatest_ref > 0) {
        discard_fragment();
    }
    return col;
}

// Opaque textured variant (no alpha test active): never runs discard_fragment() on stale alphatest_ref.
fragment half4 guest_fs_fallback_opaque_main(
    GuestFallbackStageIn in [[stage_in]],
    texture2d<half> tex0 [[texture(0)]],
    sampler smp0 [[sampler(0)]]) {
    half4 t0 = tex0.sample(smp0, in.texcoord0);
    return saturate(in.primary_color * t0);
}

// Opaque untextured variant (no alpha test active, tex0 unused).
fragment half4 guest_fs_fallback_notex_opaque_main(
    GuestFallbackStageIn in [[stage_in]]) {
    return saturate(in.primary_color);
}

// AOT lit 3D fallbacks: keep lit characters, rooms, and doors visible with real PICA ambient +
// diffuse shading during cold compilation or area transitions (never black, never bloom-blown).
fragment half4 guest_fs_fallback_lit_main(
    GuestLitFallbackStageIn in [[stage_in]],
    constant MetalFSUniformData& fs [[buffer(2)]],
    texture2d<half> tex0 [[texture(0)]],
    sampler smp0 [[sampler(0)]]) {
    half4 t0 = tex0.sample(smp0, in.texcoord0);
    half4 albedo = saturate(in.primary_color * t0);
    if (albedo.a <= (half(fs.alphatest_ref) / 255.0h) - 0.002h && fs.alphatest_ref > 0) {
        discard_fragment();
    }
    half3 lit = ComputeFallbackLighting(in.normquat, in.view, fs);
    return half4(saturate(albedo.rgb * lit), albedo.a);
}

fragment half4 guest_fs_fallback_lit_opaque_main(
    GuestLitFallbackStageIn in [[stage_in]],
    constant MetalFSUniformData& fs [[buffer(2)]],
    texture2d<half> tex0 [[texture(0)]],
    sampler smp0 [[sampler(0)]]) {
    half4 t0 = tex0.sample(smp0, in.texcoord0);
    half4 albedo = saturate(in.primary_color * t0);
    half3 lit = ComputeFallbackLighting(in.normquat, in.view, fs);
    return half4(saturate(albedo.rgb * lit), albedo.a);
}

// Lit fallback when tex0 is Shadow2D/ShadowCube/CubeMap and tex1 carries the 2D albedo texture
// (e.g. Resident Evil: Revelations characters, deck, doors, and corridor walls).
fragment half4 guest_fs_fallback_lit_tex1_main(
    GuestLitFallbackStageIn in [[stage_in]],
    constant MetalFSUniformData& fs [[buffer(2)]],
    texture2d<half> tex1 [[texture(1)]],
    sampler smp1 [[sampler(1)]]) {
    half4 t1 = tex1.sample(smp1, in.texcoord1);
    half4 albedo = saturate(in.primary_color * t1);
    if (albedo.a <= (half(fs.alphatest_ref) / 255.0h) - 0.002h && fs.alphatest_ref > 0) {
        discard_fragment();
    }
    half3 lit = ComputeFallbackLighting(in.normquat, in.view, fs);
    return half4(saturate(albedo.rgb * lit), albedo.a);
}

fragment half4 guest_fs_fallback_lit_tex1_opaque_main(
    GuestLitFallbackStageIn in [[stage_in]],
    constant MetalFSUniformData& fs [[buffer(2)]],
    texture2d<half> tex1 [[texture(1)]],
    sampler smp1 [[sampler(1)]]) {
    half4 t1 = tex1.sample(smp1, in.texcoord1);
    half4 albedo = saturate(in.primary_color * t1);
    half3 lit = ComputeFallbackLighting(in.normquat, in.view, fs);
    return half4(saturate(albedo.rgb * lit), albedo.a);
}

fragment half4 guest_fs_fallback_lit_notex_main(
    GuestLitFallbackStageIn in [[stage_in]],
    constant MetalFSUniformData& fs [[buffer(2)]]) {
    half4 albedo = saturate(in.primary_color);
    if (albedo.a <= (half(fs.alphatest_ref) / 255.0h) - 0.002h && fs.alphatest_ref > 0) {
        discard_fragment();
    }
    half3 lit = ComputeFallbackLighting(in.normquat, in.view, fs);
    return half4(saturate(albedo.rgb * lit), albedo.a);
}

fragment half4 guest_fs_fallback_lit_notex_opaque_main(
    GuestLitFallbackStageIn in [[stage_in]],
    constant MetalFSUniformData& fs [[buffer(2)]]) {
    half4 albedo = saturate(in.primary_color);
    half3 lit = ComputeFallbackLighting(in.normquat, in.view, fs);
    return half4(saturate(albedo.rgb * lit), albedo.a);
}

// ============================================================================
// MetalFX Frame Interpolation — Optical Flow + Copy / Scene-Cut Fallback
// (1/4-res hierarchical block matcher feeding MTL4FXFrameInterpolator /
//  MTLFXFrameInterpolator on iOS 26+)
// ============================================================================

struct AzaharFGMatchParams {
    uint2 cur_size;
    uint2 block_grid;
    uint2 pred_grid;
    uint  pred_stride;
    uint  pad0;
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

fragment half4 azahar_fg_copy_cut_frag(
    AzaharFGCopyOut in [[stage_in]],
    texture2d<half, access::sample> mid_tex [[texture(0)]],
    texture2d<half, access::sample> native_tex [[texture(1)]],
    constant uint* scene_cut [[buffer(0)]]) {
    constexpr sampler pt(coord::normalized, address::clamp_to_edge, filter::nearest);
    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);
    if (scene_cut[0] != 0u) {
        return native_tex.sample(pt, in.uv);
    }
    return mid_tex.sample(lin, in.uv);
}

// Single-pass 1/2 color + 1/4 and 1/16 luminance pyramid using hardware bilinear 2x2 taps.
kernel void azahar_fg_luma_pyramid(
    texture2d<half, access::sample> src [[texture(0)]],
    texture2d<half, access::write> dst4 [[texture(1)]],
    texture2d<half, access::write> dst16 [[texture(2)]],
    texture2d<half, access::write> dst_half [[texture(3)]],
    uint2 gid [[thread_position_in_grid]],
    uint2 tid [[thread_position_in_threadgroup]]) {
    threadgroup half sh[16][16];
    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);
    const uint qw = dst4.get_width();
    const uint qh = dst4.get_height();
    const uint hw = dst_half.get_width();
    const uint hh = dst_half.get_height();
    const uint2 max_h = uint2(max(hw, 1u) - 1u, max(hh, 1u) - 1u);
    const float2 inv_h = 1.0f / float2(max(hw, 1u), max(hh, 1u));
    const uint2 hbase = gid * 2u;
    const half4 s00 = src.sample(lin, (float2(min(hbase, max_h)) + 0.5f) * inv_h);
    const half4 s10 = src.sample(lin, (float2(min(hbase + uint2(1u, 0u), max_h)) + 0.5f) * inv_h);
    const half4 s01 = src.sample(lin, (float2(min(hbase + uint2(0u, 1u), max_h)) + 0.5f) * inv_h);
    const half4 s11 = src.sample(lin, (float2(min(hbase + uint2(1u, 1u), max_h)) + 0.5f) * inv_h);
    if (hbase.x < hw && hbase.y < hh) {
        dst_half.write(half4(s00.rgb, 1.0h), hbase);
        if (hbase.x + 1u < hw) dst_half.write(half4(s10.rgb, 1.0h), hbase + uint2(1u, 0u));
        if (hbase.y + 1u < hh) dst_half.write(half4(s01.rgb, 1.0h), hbase + uint2(0u, 1u));
        if (hbase.x + 1u < hw && hbase.y + 1u < hh) dst_half.write(half4(s11.rgb, 1.0h), hbase + uint2(1u, 1u));
    }
    const half3 sum = s00.rgb + s10.rgb + s01.rgb + s11.rgb;
    const half y = dot(sum, half3(0.07475h, 0.14675h, 0.0285h));
    if (gid.x < qw && gid.y < qh) {
        dst4.write(half4(y, 0.0h, 0.0h, 0.0h), gid);
    }
    sh[tid.y][tid.x] = y;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if ((tid.x & 3u) == 0u && (tid.y & 3u) == 0u) {
        const uint2 g16 = gid >> 2u;
        if (g16.x < dst16.get_width() && g16.y < dst16.get_height()) {
            const half4 acc =
                half4(sh[tid.y][tid.x], sh[tid.y][tid.x + 1], sh[tid.y][tid.x + 2], sh[tid.y][tid.x + 3]) +
                half4(sh[tid.y + 1][tid.x], sh[tid.y + 1][tid.x + 1], sh[tid.y + 1][tid.x + 2], sh[tid.y + 1][tid.x + 3]) +
                half4(sh[tid.y + 2][tid.x], sh[tid.y + 2][tid.x + 1], sh[tid.y + 2][tid.x + 2], sh[tid.y + 2][tid.x + 3]) +
                half4(sh[tid.y + 3][tid.x], sh[tid.y + 3][tid.x + 1], sh[tid.y + 3][tid.x + 2], sh[tid.y + 3][tid.x + 3]);
            const half y16 = (acc.x + acc.y + acc.z + acc.w) * 0.0625h;
            dst16.write(half4(y16, 0.0h, 0.0h, 0.0h), g16);
        }
    }
}

// Coarse 8x8 block matcher at 1/16 res: 16x16 threads search [-8, +7].
kernel void azahar_fg_block_match_coarse(
    texture2d<half, access::read> cur [[texture(0)]],
    texture2d<half, access::read> prev [[texture(1)]],
    constant AzaharFGMatchParams& p [[buffer(0)]],
    device float2* out_mv [[buffer(1)]],
    uint2 b [[threadgroup_position_in_grid]],
    uint2 t [[thread_position_in_threadgroup]],
    uint li [[thread_index_in_threadgroup]],
    uint sl [[thread_index_in_simdgroup]],
    uint sg [[simdgroup_index_in_threadgroup]],
    uint sg_count [[simdgroups_per_threadgroup]]) {
    if (b.x >= p.block_grid.x || b.y >= p.block_grid.y) return;

    threadgroup half blk[64];
    threadgroup half win[24 * 24];
    threadgroup uint sg_best[16];
    threadgroup float sg_zsad[16];

    const int W = int(p.cur_size.x);
    const int H = int(p.cur_size.y);
    const int2 orig = int2(b) * 8;

    float zdiff = 0.0f;
    if (li < 64u) {
        const int2 cpos = clamp(orig + int2(int(li & 7u), int(li >> 3u)), int2(0), int2(W - 1, H - 1));
        const half cval = cur.read(uint2(cpos)).r;
        blk[li] = cval;
        zdiff = float(abs(cval - prev.read(uint2(cpos)).r));
    }
    const float z_sg = simd_sum(zdiff);
    if (sl == 0u) sg_zsad[sg] = z_sg;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Exact uniform zero-motion early-out: since best >= 0, zsad <= 0.08f mathematically
    // guarantees zsad <= best * 1.04f + 0.08f (vec == (0,0)), skipping 576 reads & 16k SAD ops.
    float zsad = 0.0f;
    for (uint i = 0u; i < sg_count; ++i) {
        zsad += sg_zsad[i];
    }
    if (zsad <= 0.08f) {
        if (li == 0u) {
            out_mv[b.y * p.block_grid.x + b.x] = float2(0.0f);
        }
        return;
    }

    for (uint k = li; k < 576u; k += 256u) {
        const int wy = int(k / 24u);
        const int wx = int(k - uint(wy) * 24u);
        const int2 qpos = clamp(orig + int2(wx - 8, wy - 8), int2(0), int2(W - 1, H - 1));
        win[k] = prev.read(uint2(qpos)).r;
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);

    half4 acc = half4(0.0h);
    const int base = int(t.y) * 24 + int(t.x);
    for (int y = 0; y < 8; ++y) {
        const int bi = y * 8;
        const int wi = base + y * 24;
        acc += abs(half4(blk[bi], blk[bi + 1], blk[bi + 2], blk[bi + 3]) -
                   half4(win[wi], win[wi + 1], win[wi + 2], win[wi + 3])) +
               abs(half4(blk[bi + 4], blk[bi + 5], blk[bi + 6], blk[bi + 7]) -
                   half4(win[wi + 4], win[wi + 5], win[wi + 6], win[wi + 7]));
    }
    const float sad = float(acc.x + acc.y + acc.z + acc.w);
    uint key = (as_type<uint>(sad) & ~0x3FFu) | (t.y << 5u) | t.x;
    key = simd_min(key);
    if (sl == 0u) sg_best[sg] = key;

    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (sg == 0u) {
        const uint k2 = simd_min(sl < sg_count ? sg_best[sl] : 0xFFFFFFFFu);
        if (sl == 0u) {
            const int dx = int(k2 & 31u) - 8;
            const int dy = int((k2 >> 5u) & 31u) - 8;
            const float best = as_type<float>(k2 & ~0x3FFu);
            int2 vec = int2(dx, dy);
            if (zsad <= best * 1.04f + 0.08f) {
                vec = int2(0);
            }
            out_mv[b.y * p.block_grid.x + b.x] = float2(vec);
        }
    }
}

// Fine 8x8 block matcher at 1/4 res: 8x8 threads refine [-4, +3] around coarse prediction.
kernel void azahar_fg_block_match_fine(
    texture2d<half, access::read> cur [[texture(0)]],
    texture2d<half, access::read> prev [[texture(1)]],
    constant AzaharFGMatchParams& p [[buffer(0)]],
    device const float2* pred [[buffer(1)]],
    device float2* out_mv [[buffer(2)]],
    device atomic_uint* cut_blocks [[buffer(3)]],
    uint2 b [[threadgroup_position_in_grid]],
    uint2 t [[thread_position_in_threadgroup]],
    uint li [[thread_index_in_threadgroup]],
    uint sl [[thread_index_in_simdgroup]],
    uint sg [[simdgroup_index_in_threadgroup]],
    uint sg_count [[simdgroups_per_threadgroup]]) {
    if (b.x >= p.block_grid.x || b.y >= p.block_grid.y) return;

    threadgroup half blk[64];
    threadgroup half win[16 * 16];
    threadgroup float tg_sad[64];
    threadgroup uint sg_best[4];
    threadgroup float sg_zsad[4];

    const int W = int(p.cur_size.x);
    const int H = int(p.cur_size.y);
    const int2 orig = int2(b) * 8;

    const int2 cpos = clamp(orig + int2(int(li & 7u), int(li >> 3u)), int2(0), int2(W - 1, H - 1));
    const half cval = cur.read(uint2(cpos)).r;
    blk[li] = cval;
    const float z_sg = simd_sum(float(abs(cval - prev.read(uint2(cpos)).r)));
    if (sl == 0u) sg_zsad[sg] = z_sg;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Exact uniform zero-motion early-out: zsad <= 0.08f guarantees vec == (0,0) and
    // (best / 64) <= 0.00125f <= 0.16f (never increments cut_blocks), skipping pred[] load,
    // 256 prev.read() calls, and 4,096 SAD ops on every static 8x8 block.
    float zsad = 0.0f;
    for (uint i = 0u; i < sg_count; ++i) {
        zsad += sg_zsad[i];
    }
    if (zsad <= 0.08f) {
        if (li == 0u) {
            out_mv[b.y * p.block_grid.x + b.x] = float2(0.0f);
        }
        return;
    }

    int2 pred_off = int2(0);
    if (p.pred_grid.x > 0u && p.pred_grid.y > 0u) {
        const uint2 pb = min(b / max(p.pred_stride, 1u), p.pred_grid - 1u);
        pred_off = int2(round(pred[pb.y * p.pred_grid.x + pb.x] * 4.0f));
    }

    for (uint k = li; k < 256u; k += 64u) {
        const int wx = int(k & 15u);
        const int wy = int(k >> 4u);
        const int2 qpos = clamp(orig + pred_off + int2(wx - 4, wy - 4), int2(0), int2(W - 1, H - 1));
        win[k] = prev.read(uint2(qpos)).r;
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);

    half4 acc = half4(0.0h);
    const int base = int(t.y) * 16 + int(t.x);
    for (int y = 0; y < 8; ++y) {
        const int bi = y * 8;
        const int wi = base + y * 16;
        acc += abs(half4(blk[bi], blk[bi + 1], blk[bi + 2], blk[bi + 3]) -
                   half4(win[wi], win[wi + 1], win[wi + 2], win[wi + 3])) +
               abs(half4(blk[bi + 4], blk[bi + 5], blk[bi + 6], blk[bi + 7]) -
                   half4(win[wi + 4], win[wi + 5], win[wi + 6], win[wi + 7]));
    }
    const float sad = float(acc.x + acc.y + acc.z + acc.w);
    tg_sad[t.y * 8u + t.x] = sad;
    uint key = (as_type<uint>(sad) & ~0x3FFu) | (t.y << 5u) | t.x;
    key = simd_min(key);
    if (sl == 0u) sg_best[sg] = key;

    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (sg == 0u) {
        const uint k2 = simd_min(sl < sg_count ? sg_best[sl] : 0xFFFFFFFFu);
        if (sl == 0u) {
            const uint best_tx = k2 & 31u;
            const uint best_ty = (k2 >> 5u) & 31u;
            const int dx = int(best_tx) - 4;
            const int dy = int(best_ty) - 4;
            float best = as_type<float>(k2 & ~0x3FFu);
            float2 fvec = float2(pred_off + int2(dx, dy));
            if (zsad <= best * 1.04f + 0.08f) {
                fvec = float2(0.0f);
                best = zsad;
            } else {
                // Zero-extra-read 1D parabolic sub-pixel refinement from threadgroup SAD grid.
                const float sC = tg_sad[best_ty * 8u + best_tx];
                if (best_tx > 0u && best_tx < 7u) {
                    const float sL = tg_sad[best_ty * 8u + (best_tx - 1u)];
                    const float sR = tg_sad[best_ty * 8u + (best_tx + 1u)];
                    const float denom = sL + sR - 2.0f * sC;
                    if (denom > 1e-4f) {
                        fvec.x += clamp(0.5f * (sL - sR) / denom, -0.5f, 0.5f);
                    }
                }
                if (best_ty > 0u && best_ty < 7u) {
                    const float sU = tg_sad[(best_ty - 1u) * 8u + best_tx];
                    const float sD = tg_sad[(best_ty + 1u) * 8u + best_tx];
                    const float denom = sU + sD - 2.0f * sC;
                    if (denom > 1e-4f) {
                        fvec.y += clamp(0.5f * (sU - sD) / denom, -0.5f, 0.5f);
                    }
                }
            }
            out_mv[b.y * p.block_grid.x + b.x] = fvec;
            if ((best * (1.0f / 64.0f)) > 0.16f) {
                atomic_fetch_add_explicit(cut_blocks, 1u, memory_order_relaxed);
            }
        }
    }
}

// Bilinearly writes block motion vectors to 1/4-res RG16Float motionTexture and sets scene_cut flag.
kernel void azahar_fg_upsample_mv(
    device const float2* fine_mv [[buffer(0)]],
    device const uint* cut_blocks [[buffer(1)]],
    device uint* scene_cut [[buffer(2)]],
    constant uint4& dims [[buffer(3)]],
    texture2d<half, access::write> mv_tex [[texture(0)]],
    texture2d<half, access::read> cur_luma4 [[texture(1)]],
    texture2d<half, access::read> prev_luma4 [[texture(2)]],
    uint2 gid [[thread_position_in_grid]]) {
    const uint mw = dims.x, mh = dims.y, bx = dims.z, by = dims.w;
    if (gid.x == 0u && gid.y == 0u) {
        const uint total = max(bx * by, 1u);
        scene_cut[0] = (cut_blocks[0] * 100u >= total * 45u) ? 1u : 0u;
    }
    if (gid.x >= mw || gid.y >= mh) return;
    // Zero motion on static texels (HUD/menus/text) before fetching 4 fine_mv entries.
    if (abs(cur_luma4.read(gid).r - prev_luma4.read(gid).r) < 0.006h) {
        mv_tex.write(half4(0.0h), gid);
        return;
    }
    const float2 fpos = (float2(gid) + 0.5f) * 0.125f - 0.5f;
    const int2 p0 = clamp(int2(floor(fpos)), int2(0), int2(int(bx) - 1, int(by) - 1));
    const int2 p1 = min(p0 + 1, int2(int(bx) - 1, int(by) - 1));
    const float2 frac = clamp(fpos - float2(p0), 0.0f, 1.0f);
    const float2 v00 = fine_mv[p0.y * int(bx) + p0.x];
    const float2 v10 = fine_mv[p0.y * int(bx) + p1.x];
    const float2 v01 = fine_mv[p1.y * int(bx) + p0.x];
    const float2 v11 = fine_mv[p1.y * int(bx) + p1.x];
    const float2 mv = mix(mix(v00, v10, frac.x), mix(v01, v11, frac.x), frac.y);
    mv_tex.write(half4(half(mv.x), half(mv.y), 0.0h, 0.0h), gid);
}

