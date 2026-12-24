// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Native Apple Metal 3.0 PlayStation 1 GPU Rasterizer, Texture Filters & VRAM Compute Shaders.
// Transposes Beetle PSX HW Lots 1-30 into native Apple Silicon TBDR Metal 3.0:
//   - Direct 16-bit MTLPixelFormatA1BGR5Unorm (RGB555 + 1-bit STP/Mask) with exact 8/255 raw
//     texture fidelity, post-blend 4-op ALU Bayer 4x4 dithering, and zero conversion pass.
//   - Compile-time function constant specialization for filter mode (0..6), texture depth
//     (4/8/15bpp), texture-window no-op DCE, alpha-test DCE, and 5551 vs RGBA8/FP16 target.
//   - 4bpp/8bpp horizontal VRAM word + CLUT index reuse across Bilinear, 3-Point, 5-tap SABR,
//     xBR/xBRZ, and JINC2 (zero dead center fetch).
//   - Early-Z / HSR nodiscard PSO (`psx_frag_opaque_earlyz`), zero-fb-fetch punch-through PSO
//     (`psx_frag_punchthrough`), and single-pass tile-memory `[[color(0)]]` programmable blending
//     (`psx_frag_programmable`) for exact PS1 Mask Bit + 4-mode Per-Texel STP Semi-Transparency.

#include <metal_stdlib>
#include "psx_shader_common.h"

using namespace metal;

constant bool  fc_textured    [[function_constant(PSX_FC_TEXTURED)]];
constant bool  fc_mask_test   [[function_constant(PSX_FC_MASK_TEST)]];
constant bool  fc_semi_trans  [[function_constant(PSX_FC_SEMI_TRANS)]];
constant bool  fc_dither      [[function_constant(PSX_FC_DITHER)]];
constant bool  fc_hd_texture  [[function_constant(PSX_FC_HD_TEXTURE)]];
constant bool  fc_fb_feedback [[function_constant(PSX_FC_FB_FEEDBACK)]];
constant uchar fc_tex_filter  [[function_constant(PSX_FC_TEX_FILTER)]];  // 0..6, or 7 = runtime fallback
constant uchar fc_tex_depth   [[function_constant(PSX_FC_TEX_DEPTH)]];   // 0..2, or 3 = runtime fallback
constant bool  fc_tex_window  [[function_constant(PSX_FC_TEX_WINDOW)]];
constant bool  fc_target_5551    [[function_constant(PSX_FC_TARGET_5551)]];
constant bool  fc_alpha_test     [[function_constant(PSX_FC_ALPHA_TEST)]];
constant bool  fc_prefilter_atlas [[function_constant(PSX_FC_PREFILTER_ATLAS)]];

struct PSXVertexOut {
    float4 position     [[position]];
    half4  color;
    float2 uv;
    float2 uv_nopersp   [[center_no_perspective]];
    uint2  uv_limits    [[flat]];
    uint4  tex_meta     [[flat]];
};

// ============================================================================
// Vertex Shader (PS1 coordinates + PGXP perspective + Widescreen)
// ============================================================================

vertex PSXVertexOut psx_vert_main(
    uint vid [[vertex_id]],
    const device PSXMetalVertex* vertices [[buffer(0)]],
    constant PSXDrawUniforms& u           [[buffer(1)]])
{
    PSXMetalVertex v = vertices[vid];
    PSXVertexOut out;

    float x = v.pos.x;
    float y = v.pos.y;

    bool is_sprite = ((v.tex_meta.w & (1u << 11)) != 0u);
    if (!is_sprite && u.extra_params.x > 1.001f) {
        float cx = u.extra_params.y;
        x = cx + (x - cx) / u.extra_params.x;
    }

    float nx = ((x - u.surface_rect.x) / max(u.surface_rect.z, 1.0f)) * 2.0f - 1.0f;
    float ny = 1.0f - ((y - u.surface_rect.y) / max(u.surface_rect.w, 1.0f)) * 2.0f;

    float w = (u.extra_params.z > 0.5f && isfinite(v.pos.w) && v.pos.w > 0.0001f && v.pos.w < 1e7f) ? v.pos.w : 1.0f;

    out.position   = float4(nx * w, ny * w, v.pos.z * w, w);
    out.color      = half4(v.color);
    out.uv         = v.uv;
    out.uv_nopersp = v.uv;
    out.uv_limits  = v.uv_limits;
    out.tex_meta   = v.tex_meta;
    return out;
}

// ============================================================================
// PS1 16-bit VRAM Decoding Helpers (Exact 8/255 Raw Scale + Horizontal Reuse)
// ============================================================================

// Returns RGB in exact PS1 8-bit integer space [0, 8, 16, ..., 248] (c5 * 8 = 8/255 convention).
// Alpha encodes: 0.0 = transparent (raw16 == 0), 0.5 = opaque (STP=0), 1.0 = STP=1.
static inline half4 decode_abgr1555_8(ushort raw16) {
    half r = half(ushort((raw16 & ushort(0x1Fu)) << 3));
    half g = half(ushort(((raw16 >> 5) & ushort(0x1Fu)) << 3));
    half b = half(ushort(((raw16 >> 10) & ushort(0x1Fu)) << 3));
    half a = (raw16 == ushort(0u)) ? 0.0h : (((raw16 & ushort(0x8000u)) != ushort(0u)) ? 1.0h : 0.5h);
    return half4(r, g, b, a);
}

static inline uint resolve_depth_shift(uint4 tex_meta) {
    return (fc_tex_depth < 3u) ? uint(fc_tex_depth) : (tex_meta.w & 3u);
}

static inline uint apply_tw_x(int x, uint4 tex_meta) {
    uint u = uint(x);
    if (fc_tex_window) {
        u = (u & (tex_meta.z & 0xFFu)) | ((tex_meta.z >> 16) & 0xFFu);
    } else {
        u &= 0xFFu;
    }
    return u;
}

static inline uint apply_tw_y(int y, uint4 tex_meta) {
    uint v = uint(y);
    if (fc_tex_window) {
        v = (v & ((tex_meta.z >> 8) & 0xFFu)) | ((tex_meta.z >> 24) & 0xFFu);
    } else {
        v &= 0xFFu;
    }
    return v;
}

static inline ushort vram_packed_vx(uint page_x, uint u, uint depth_shift) {
    return ushort((page_x + (u >> depth_shift)) & 1023u);
}

static inline ushort vram_extract_idx(ushort word, uint u, uint depth_shift) {
    if (depth_shift == 2u) {
        return ushort((word >> ((u & 3u) << 2)) & ushort(0xFu));
    }
    return ushort((word >> ((u & 1u) << 3)) & ushort(0xFFu));
}

static inline ushort read_vram_texel_raw16(
    texture2d<ushort, access::read> vram16,
    int2 uv_i,
    uint4 tex_meta)
{
    uint depth_shift = resolve_depth_shift(tex_meta);
    uint page_x = tex_meta.x & 0xFFFFu;
    uint page_y = tex_meta.x >> 16;
    uint u = apply_tw_x(uv_i.x, tex_meta);
    uint v = apply_tw_y(uv_i.y, tex_meta);
    ushort vy = ushort((page_y + v) & 511u);

    if (depth_shift != 0u) {
        uint clut_x = tex_meta.y & 0xFFFFu;
        ushort clut_y = ushort((tex_meta.y >> 16) & 511u);
        ushort vx = vram_packed_vx(page_x, u, depth_shift);
        ushort word = vram16.read(ushort2(vx, vy)).r;
        ushort idx = vram_extract_idx(word, u, depth_shift);
        return vram16.read(ushort2(ushort((clut_x + uint(idx)) & 1023u), clut_y)).r;
    } else {
        ushort vx = ushort((page_x + u) & 1023u);
        return vram16.read(ushort2(vx, vy)).r;
    }
}

static inline half4 sample_vram_point(
    texture2d<ushort, access::read> vram16,
    int2 uv_i,
    int2 uv_min,
    int2 uv_max,
    uint4 tex_meta)
{
    int2 clamped = clamp(uv_i, uv_min, uv_max);
    return decode_abgr1555_8(read_vram_texel_raw16(vram16, clamped, tex_meta));
}

// Horizontal VRAM word & CLUT reuse returning raw 16-bit ABGR1555 texels (zero float decode)
static inline void read_vram_pair_h_raw16(
    texture2d<ushort, access::read> vram16,
    int x0, int x1, int y,
    int2 uv_min, int2 uv_max,
    uint4 tex_meta,
    thread ushort& raw0,
    thread ushort& raw1)
{
    int cx0 = clamp(x0, uv_min.x, uv_max.x);
    int cx1 = clamp(x1, uv_min.x, uv_max.x);
    int cy  = clamp(y,  uv_min.y, uv_max.y);

    uint depth_shift = resolve_depth_shift(tex_meta);
    uint page_x = tex_meta.x & 0xFFFFu;
    uint page_y = tex_meta.x >> 16;
    uint u0 = apply_tw_x(cx0, tex_meta);
    uint u1 = apply_tw_x(cx1, tex_meta);
    ushort vy = ushort((page_y + apply_tw_y(cy, tex_meta)) & 511u);

    if (depth_shift != 0u) {
        uint clut_x = tex_meta.y & 0xFFFFu;
        ushort clut_y = ushort((tex_meta.y >> 16) & 511u);
        ushort vx0 = vram_packed_vx(page_x, u0, depth_shift);
        ushort vx1 = vram_packed_vx(page_x, u1, depth_shift);
        ushort w0 = vram16.read(ushort2(vx0, vy)).r;
        ushort w1 = (vx1 == vx0) ? w0 : vram16.read(ushort2(vx1, vy)).r;
        ushort idx0 = vram_extract_idx(w0, u0, depth_shift);
        ushort idx1 = vram_extract_idx(w1, u1, depth_shift);
        raw0 = vram16.read(ushort2(ushort((clut_x + uint(idx0)) & 1023u), clut_y)).r;
        raw1 = (idx1 == idx0) ? raw0 : vram16.read(ushort2(ushort((clut_x + uint(idx1)) & 1023u), clut_y)).r;
    } else {
        ushort vx0 = ushort((page_x + u0) & 1023u);
        ushort vx1 = ushort((page_x + u1) & 1023u);
        raw0 = vram16.read(ushort2(vx0, vy)).r;
        raw1 = (vx1 == vx0) ? raw0 : vram16.read(ushort2(vx1, vy)).r;
    }
}

// Lot 30 horizontal VRAM word & CLUT reuse for 2 texels on the same scanline (4bpp/8bpp/15bpp)
static inline void sample_vram_pair_h(
    texture2d<ushort, access::read> vram16,
    int x0, int x1, int y,
    int2 uv_min, int2 uv_max,
    uint4 tex_meta,
    thread half4& out0,
    thread half4& out1)
{
    ushort r0 = 0u, r1 = 0u;
    read_vram_pair_h_raw16(vram16, x0, x1, y, uv_min, uv_max, tex_meta, r0, r1);
    out0 = decode_abgr1555_8(r0);
    out1 = (r1 == r0) ? out0 : decode_abgr1555_8(r1);
}

// 4-wide horizontal VRAM word + CLUT + decode reuse for JINC2 scanlines (1-2 VRAM words per 4bpp row)
static inline void sample_vram_quad_h(
    texture2d<ushort, access::read> vram16,
    int x0, int x1, int x2, int x3, int y,
    int2 uv_min, int2 uv_max,
    uint4 tex_meta,
    thread half4& out0,
    thread half4& out1,
    thread half4& out2,
    thread half4& out3,
    thread bool& out_uniform)
{
    int cx0 = clamp(x0, uv_min.x, uv_max.x);
    int cx1 = clamp(x1, uv_min.x, uv_max.x);
    int cx2 = clamp(x2, uv_min.x, uv_max.x);
    int cx3 = clamp(x3, uv_min.x, uv_max.x);
    int cy  = clamp(y,  uv_min.y, uv_max.y);

    uint depth_shift = resolve_depth_shift(tex_meta);
    uint page_x = tex_meta.x & 0xFFFFu;
    uint page_y = tex_meta.x >> 16;
    uint u0 = apply_tw_x(cx0, tex_meta);
    uint u1 = apply_tw_x(cx1, tex_meta);
    uint u2 = apply_tw_x(cx2, tex_meta);
    uint u3 = apply_tw_x(cx3, tex_meta);
    ushort vy = ushort((page_y + apply_tw_y(cy, tex_meta)) & 511u);

    if (depth_shift != 0u) {
        uint clut_x = tex_meta.y & 0xFFFFu;
        ushort clut_y = ushort((tex_meta.y >> 16) & 511u);
        ushort vx0 = vram_packed_vx(page_x, u0, depth_shift);
        ushort vx1 = vram_packed_vx(page_x, u1, depth_shift);
        ushort vx2 = vram_packed_vx(page_x, u2, depth_shift);
        ushort vx3 = vram_packed_vx(page_x, u3, depth_shift);
        ushort w1 = vram16.read(ushort2(vx1, vy)).r;
        ushort w0 = (vx0 == vx1) ? w1 : vram16.read(ushort2(vx0, vy)).r;
        ushort w2 = (vx2 == vx1) ? w1 : ((vx2 == vx0) ? w0 : vram16.read(ushort2(vx2, vy)).r);
        ushort w3 = (vx3 == vx2) ? w2 : ((vx3 == vx1) ? w1 : ((vx3 == vx0) ? w0 : vram16.read(ushort2(vx3, vy)).r));
        ushort i0 = vram_extract_idx(w0, u0, depth_shift);
        ushort i1 = vram_extract_idx(w1, u1, depth_shift);
        ushort i2 = vram_extract_idx(w2, u2, depth_shift);
        ushort i3 = vram_extract_idx(w3, u3, depth_shift);
        if (i0 == i1 && i1 == i2 && i2 == i3) {
            half4 c = decode_abgr1555_8(vram16.read(ushort2(ushort((clut_x + uint(i1)) & 1023u), clut_y)).r);
            out0 = c; out1 = c; out2 = c; out3 = c;
            out_uniform = true;
            return;
        }
        ushort r1 = vram16.read(ushort2(ushort((clut_x + uint(i1)) & 1023u), clut_y)).r;
        ushort r0 = (i0 == i1) ? r1 : vram16.read(ushort2(ushort((clut_x + uint(i0)) & 1023u), clut_y)).r;
        ushort r2 = (i2 == i1) ? r1 : ((i2 == i0) ? r0 : vram16.read(ushort2(ushort((clut_x + uint(i2)) & 1023u), clut_y)).r);
        ushort r3 = (i3 == i2) ? r2 : ((i3 == i1) ? r1 : ((i3 == i0) ? r0 : vram16.read(ushort2(ushort((clut_x + uint(i3)) & 1023u), clut_y)).r));
        out1 = decode_abgr1555_8(r1);
        out0 = (r0 == r1) ? out1 : decode_abgr1555_8(r0);
        out2 = (r2 == r1) ? out1 : ((r2 == r0) ? out0 : decode_abgr1555_8(r2));
        out3 = (r3 == r2) ? out2 : ((r3 == r1) ? out1 : ((r3 == r0) ? out0 : decode_abgr1555_8(r3)));
        out_uniform = (r0 == r1 && r1 == r2 && r2 == r3);
    } else {
        ushort vx0 = ushort((page_x + u0) & 1023u);
        ushort vx1 = ushort((page_x + u1) & 1023u);
        ushort vx2 = ushort((page_x + u2) & 1023u);
        ushort vx3 = ushort((page_x + u3) & 1023u);
        ushort r1 = vram16.read(ushort2(vx1, vy)).r;
        ushort r0 = (vx0 == vx1) ? r1 : vram16.read(ushort2(vx0, vy)).r;
        ushort r2 = (vx2 == vx1) ? r1 : ((vx2 == vx0) ? r0 : vram16.read(ushort2(vx2, vy)).r);
        ushort r3 = (vx3 == vx2) ? r2 : ((vx3 == vx1) ? r1 : ((vx3 == vx0) ? r0 : vram16.read(ushort2(vx3, vy)).r));
        out1 = decode_abgr1555_8(r1);
        out0 = (r0 == r1) ? out1 : decode_abgr1555_8(r0);
        out2 = (r2 == r1) ? out1 : ((r2 == r0) ? out0 : decode_abgr1555_8(r2));
        out3 = (r3 == r2) ? out2 : ((r3 == r1) ? out1 : ((r3 == r0) ? out0 : decode_abgr1555_8(r3)));
        out_uniform = (r0 == r1 && r1 == r2 && r2 == r3);
    }
}

// Exact degree-4 double-root minimax polynomial for sinc(r) * sinc(r/2) in t = min(r^2 / 4, 1):
// exact roots at r=1 (t=0.25) and double C1 root at r>=2 (t=1.0), max weight error 2.14e-4
// (worst-case RGB error 0.042 / 255 = 1/190th of a PS1 5-bit step), branchless float4 SIMD!
static inline half4 jinc2_weight_u4(float4 u) {
    float4 t = min(u * 0.25f, float4(1.0f));
    float4 p = fma(t,  0.27909016f, -1.16743020f);
    p        = fma(t, p,             2.18593768f);
    p        = fma(t, p,            -2.21388562f);
    p        = fma(t, p,             0.99978554f);
    float4 om = 1.0f - t;
    return half4(fma(-4.0f, t, 1.0f) * (om * om) * p);
}

static inline void jinc2_accum_row_preloaded(
    half4 s0, half4 s1, half4 s2, half4 s3,
    float4 dx2, float dy2,
    thread half3& sum_rgb,
    thread half& sum_w)
{
    half4 w4 = jinc2_weight_u4(dx2 + dy2);
    if (fc_alpha_test) {
        w4 = select(half4(0.0h), w4, half4(s0.a, s1.a, s2.a, s3.a) >= 0.1h);
    }
    sum_rgb += s0.rgb * w4.x + s1.rgb * w4.y + s2.rgb * w4.z + s3.rgb * w4.w;
    sum_w   += (w4.x + w4.y) + (w4.z + w4.w);
}

static inline void jinc2_accum_row(
    texture2d<ushort, access::read> vram16,
    int p0x, int row_y,
    float4 dx2, float dy2,
    int2 uv_min, int2 uv_max,
    uint4 tex_meta,
    thread half3& sum_rgb,
    thread half& sum_w)
{
    float4 u = dx2 + dy2;
    bool need0 = (u.x < 4.0f);
    bool need1 = (u.y < 4.0f);
    bool need2 = (u.z < 4.0f);
    bool need3 = (u.w < 4.0f);
    if (!(need0 || need1 || need2 || need3)) return;

    // Alias out-of-radius outer corners (r >= 2 -> exact zero weight) to active inner taps
    int qx0 = need0 ? (p0x - 1) : p0x;
    int qx3 = need3 ? (p0x + 2) : (p0x + 1);
    half4 s0, s1, s2, s3;
    bool uniform_row = false;
    sample_vram_quad_h(vram16, qx0, p0x, p0x + 1, qx3, row_y,
                       uv_min, uv_max, tex_meta, s0, s1, s2, s3, uniform_row);

    if (uniform_row) {
        if (fc_alpha_test && s0.a < 0.1h) return;
        half4 w4 = jinc2_weight_u4(u);
        half w = (w4.x + w4.y) + (w4.z + w4.w);
        sum_rgb += s0.rgb * w;
        sum_w += w;
        return;
    }

    jinc2_accum_row_preloaded(s0, s1, s2, s3, dx2, dy2, sum_rgb, sum_w);
}

static inline half rgb_luma(half3 c) {
    return dot(c, half3(0.299h, 0.587h, 0.114h));
}

// Exact native 16-bit RGB555 weighted color distance (units of 8/255: bit-identical to FP16
// color_dist8 across all 32,768 RGB555 deltas at 2x Apple AGX 16-bit ALU rate / half regs).
static inline ushort color_dist_raw5_opaque(ushort a, ushort b) {
    ushort dr = ushort(abs(short(short(a & ushort(0x1Fu)) - short(b & ushort(0x1Fu)))));
    ushort dg = ushort(abs(short(short((a >> 5) & ushort(0x1Fu)) - short((b >> 5) & ushort(0x1Fu)))));
    ushort db = ushort(abs(short(short((a >> 10) & ushort(0x1Fu)) - short((b >> 10) & ushort(0x1Fu)))));
    return ushort(dr * ushort(3u) + dg * ushort(4u) + db * ushort(2u));
}

// Scaled x4 (units of 2/255) so transparent penalty 10.0 = 1275 and bias 0.6 = 76.5 are exact.
static inline ushort color_dist_raw5_x4(ushort a, ushort b) {
    if ((a == ushort(0u)) != (b == ushort(0u))) return ushort(1275u);
    return ushort(color_dist_raw5_opaque(a, b) << 2);
}

static inline half4 blend_texels_safe(half4 a, half4 b, half t) {
    bool a_tr = (a.a < 0.1h);
    bool b_tr = (b.a < 0.1h);
    if (a_tr && b_tr) return half4(0.0h);
    if (a_tr) return (t >= 0.5h) ? b : half4(0.0h);
    if (b_tr) return (t < 0.5h) ? a : half4(0.0h);
    half3 rgb = mix(a.rgb, b.rgb, t);
    half stp = (t < 0.5h) ? a.a : b.a;
    return half4(rgb, stp);
}

static inline bool simd_same_tex_meta(uint2 uv_limits, uint4 tex_meta) {
    uint b_uvx = simd_broadcast_first(uv_limits.x);
    uint b_uvy = simd_broadcast_first(uv_limits.y);
    uint b_tmx = simd_broadcast_first(tex_meta.x);
    uint b_tmy = simd_broadcast_first(tex_meta.y);
    uint b_tmz = fc_tex_window ? simd_broadcast_first(tex_meta.z) : 0u;
    uint b_tmw = simd_broadcast_first(tex_meta.w);
    return simd_all(
        uv_limits.x == b_uvx && uv_limits.y == b_uvy &&
        tex_meta.x  == b_tmx && tex_meta.y  == b_tmy &&
        (!fc_tex_window || tex_meta.z == b_tmz) &&
        tex_meta.w  == b_tmw);
}

// Compile-time specialized 7-mode CLUT-aware PS1 Texture Filter Engine
// (fc_tex_filter 0..6 dead-code-eliminates the 6 unused filters; 7 = runtime fallback)
static inline half4 sample_psx_texture_filtered(
    texture2d<ushort, access::read> vram16,
    float2 uv,
    uint2 uv_limits,
    uint4 tex_meta,
    uint runtime_filter,
    uint sg_lane,
    uint sg_size)
{
    int2 uv_min = int2(int(uv_limits.x & 0xFFFFu), int(uv_limits.y & 0xFFFFu));
    int2 uv_max = int2(int(uv_limits.x >> 16),     int(uv_limits.y >> 16));
    uint filter_mode = (fc_tex_filter < 7u) ? uint(fc_tex_filter) : runtime_filter;

    if (filter_mode == 0u) {
        // 0: Nearest — 32x single-lane SIMD broadcast when all lanes hit the same PS1 texel
        bool same_meta = simd_same_tex_meta(uv_limits, tex_meta);
        int2 c_uv = clamp(int2(uv), uv_min, uv_max);
        int b_cx = simd_broadcast_first(c_uv.x);
        int b_cy = simd_broadcast_first(c_uv.y);
        if (same_meta && simd_all(c_uv.x == b_cx && c_uv.y == b_cy)) {
            ushort raw = 0u;
            if (simd_is_first()) {
                raw = read_vram_texel_raw16(vram16, c_uv, tex_meta);
            }
            raw = simd_broadcast_first(raw);
            return decode_abgr1555_8(raw);
        }
        return decode_abgr1555_8(read_vram_texel_raw16(vram16, c_uv, tex_meta));
    }

    if (filter_mode == 3u) {
        // 3: Fast SABR — SIMD-32 uniform center-diamond broadcast + 5-lane cooperative cross fetch
        //    (0.156 VRAM+CLUT reads/frag) + uniform-block early-out, with lean native-16bit scalar fallback.
        int2 pc = int2(floor(uv));
        half2 fc = half2(fract(uv)) - 0.5h;
        half edge = saturate((abs(fc.x) + abs(fc.y) - 0.5h) * 4.0h);

        int cx = clamp(pc.x, uv_min.x, uv_max.x);
        int cy = clamp(pc.y, uv_min.y, uv_max.y);

        bool same_meta = simd_same_tex_meta(uv_limits, tex_meta);
        int b_pcx = simd_broadcast_first(pc.x);
        int b_pcy = simd_broadcast_first(pc.y);
        bool same_pc = same_meta && simd_all(pc.x == b_pcx && pc.y == b_pcy);

        if (same_pc && simd_all(edge <= 0.0h)) {
            ushort raw = 0u;
            if (simd_is_first()) {
                raw = read_vram_texel_raw16(vram16, int2(cx, cy), tex_meta);
            }
            raw = simd_broadcast_first(raw);
            return decode_abgr1555_8(raw);
        }

        if (same_pc && (sg_size == 32u) && (simd_sum(1u) == 32u)) {
            ushort my_raw = 0u;
            if (sg_lane < 5u) {
                int2 off = (sg_lane == 1u) ? int2(-1, 0) :
                           (sg_lane == 2u) ? int2( 1, 0) :
                           (sg_lane == 3u) ? int2( 0, -1) :
                           (sg_lane == 4u) ? int2( 0,  1) : int2(0, 0);
                int2 q_uv = clamp(pc + off, uv_min, uv_max);
                my_raw = read_vram_texel_raw16(vram16, q_uv, tex_meta);
            }
            ushort rawC = simd_shuffle(my_raw, ushort(0));
            ushort rawL = simd_shuffle(my_raw, ushort(1));
            ushort rawR = simd_shuffle(my_raw, ushort(2));
            ushort rawU = simd_shuffle(my_raw, ushort(3));
            ushort rawD = simd_shuffle(my_raw, ushort(4));

            if (rawC == ushort(0u) ||
                ((((rawC ^ rawL) | (rawC ^ rawR) | (rawC ^ rawU) | (rawC ^ rawD)) & ushort(0x7FFFu)) == ushort(0u))) {
                return decode_abgr1555_8(rawC);
            }
            if (edge <= 0.0h) {
                return decode_abgr1555_8(rawC);
            }
            ushort rawH = (fc.x < 0.0h) ? rawL : rawR;
            ushort rawV = (fc.y < 0.0h) ? rawU : rawD;
            if (rawH == ushort(0u) || rawV == ushort(0u) ||
                ((((rawC ^ rawH) | (rawC ^ rawV)) & ushort(0x7FFFu)) == ushort(0u))) {
                return decode_abgr1555_8(rawC);
            }
            ushort dHV = color_dist_raw5_opaque(rawH, rawV);
            if (dHV <= ushort(11u)) {
                ushort dCH = color_dist_raw5_opaque(rawC, rawH);
                ushort dCV = color_dist_raw5_opaque(rawC, rawV);
                if (dHV < min(dCH, dCV)) {
                    half4 C = decode_abgr1555_8(rawC);
                    half3 Hrgb = decode_abgr1555_8(rawH).rgb;
                    half3 Vrgb = decode_abgr1555_8(rawV).rgb;
                    return half4(mix(C.rgb, 0.5h * (Hrgb + Vrgb), edge), C.a);
                }
            }
            return decode_abgr1555_8(rawC);
        }

        if (edge <= 0.0h) {
            return decode_abgr1555_8(read_vram_texel_raw16(vram16, int2(cx, cy), tex_meta));
        }

        int hx = clamp((fc.x < 0.0h) ? (pc.x - 1) : (pc.x + 1), uv_min.x, uv_max.x);
        int vy = clamp((fc.y < 0.0h) ? (pc.y - 1) : (pc.y + 1), uv_min.y, uv_max.y);
        uint depth_shift = resolve_depth_shift(tex_meta);
        uint page_x = tex_meta.x & 0xFFFFu;
        uint page_y = tex_meta.x >> 16;
        uint uC = apply_tw_x(cx, tex_meta);
        uint uH = apply_tw_x(hx, tex_meta);
        ushort vyC = ushort((page_y + apply_tw_y(cy, tex_meta)) & 511u);
        ushort vyV = ushort((page_y + apply_tw_y(vy, tex_meta)) & 511u);

        ushort rawC, rawH, rawV;
        if (depth_shift != 0u) {
            uint clut_x = tex_meta.y & 0xFFFFu;
            ushort clut_y = ushort((tex_meta.y >> 16) & 511u);
            ushort vxC = vram_packed_vx(page_x, uC, depth_shift);
            ushort vxH = vram_packed_vx(page_x, uH, depth_shift);
            ushort wC = vram16.read(ushort2(vxC, vyC)).r;
            ushort wH = (vxH == vxC) ? wC : vram16.read(ushort2(vxH, vyC)).r;
            ushort wV = (vyV == vyC) ? wC : vram16.read(ushort2(vxC, vyV)).r;
            ushort idxC = vram_extract_idx(wC, uC, depth_shift);
            ushort idxH = vram_extract_idx(wH, uH, depth_shift);
            ushort idxV = vram_extract_idx(wV, uC, depth_shift);
            if (idxH == idxC && idxV == idxC) {
                return decode_abgr1555_8(vram16.read(ushort2(ushort((clut_x + uint(idxC)) & 1023u), clut_y)).r);
            }
            rawC = vram16.read(ushort2(ushort((clut_x + uint(idxC)) & 1023u), clut_y)).r;
            rawH = (idxH == idxC) ? rawC : vram16.read(ushort2(ushort((clut_x + uint(idxH)) & 1023u), clut_y)).r;
            rawV = (idxV == idxC) ? rawC : ((idxV == idxH) ? rawH : vram16.read(ushort2(ushort((clut_x + uint(idxV)) & 1023u), clut_y)).r);
        } else {
            ushort vxC = ushort((page_x + uC) & 1023u);
            ushort vxH = ushort((page_x + uH) & 1023u);
            rawC = vram16.read(ushort2(vxC, vyC)).r;
            rawH = (vxH == vxC) ? rawC : vram16.read(ushort2(vxH, vyC)).r;
            rawV = (vyV == vyC) ? rawC : vram16.read(ushort2(vxC, vyV)).r;
        }

        if (rawC == ushort(0u) || rawH == ushort(0u) || rawV == ushort(0u) ||
            ((((rawC ^ rawH) | (rawC ^ rawV)) & ushort(0x7FFFu)) == ushort(0u))) {
            return decode_abgr1555_8(rawC);
        }

        ushort dHV = color_dist_raw5_opaque(rawH, rawV);
        if (dHV <= ushort(11u)) {
            ushort dCH = color_dist_raw5_opaque(rawC, rawH);
            ushort dCV = color_dist_raw5_opaque(rawC, rawV);
            if (dHV < min(dCH, dCV)) {
                half4 C = decode_abgr1555_8(rawC);
                half3 Hrgb = decode_abgr1555_8(rawH).rgb;
                half3 Vrgb = decode_abgr1555_8(rawV).rgb;
                return half4(mix(C.rgb, 0.5h * (Hrgb + Vrgb), edge), C.a);
            }
        }
        return decode_abgr1555_8(rawC);
    }

    if (filter_mode == 4u || filter_mode == 5u) {
        // 4: xBR / 5: xBRZ — SIMD-32 uniform center-diamond broadcast + 9-lane cooperative 3x3 fetch
        //    (0.28 VRAM+CLUT reads/frag) + uniform-block early-out, with lean native-16bit scalar fallback.
        int2 pc = int2(floor(uv));
        half2 fc = half2(fract(uv));
        bool right = (fc.x >= 0.5h);
        bool down  = (fc.y >= 0.5h);
        half2 q = half2(right ? (fc.x - 0.5h) : (0.5h - fc.x),
                        down  ? (fc.y - 0.5h) : (0.5h - fc.y));
        half sharp = (filter_mode == 5u) ? 6.0h : 3.5h;
        half w = saturate((q.x + q.y - 0.5h) * sharp + 0.5h);

        int cx = clamp(pc.x, uv_min.x, uv_max.x);
        int cy = clamp(pc.y, uv_min.y, uv_max.y);

        bool same_meta = simd_same_tex_meta(uv_limits, tex_meta);
        int b_pcx = simd_broadcast_first(pc.x);
        int b_pcy = simd_broadcast_first(pc.y);
        bool same_pc = same_meta && simd_all(pc.x == b_pcx && pc.y == b_pcy);

        if (same_pc && simd_all(w <= 0.0h)) {
            ushort raw = 0u;
            if (simd_is_first()) {
                raw = read_vram_texel_raw16(vram16, int2(cx, cy), tex_meta);
            }
            raw = simd_broadcast_first(raw);
            return decode_abgr1555_8(raw);
        }

        if (same_pc && (sg_size == 32u) && (simd_sum(1u) == 32u)) {
            ushort my_raw = 0u;
            if (sg_lane < 9u) {
                uint gy = sg_lane / 3u;
                uint gx = sg_lane - gy * 3u;
                int2 q_uv = clamp(pc + int2(int(gx) - 1, int(gy) - 1), uv_min, uv_max);
                my_raw = read_vram_texel_raw16(vram16, q_uv, tex_meta);
            }
            // Perform all simd_shuffles while all 32 lanes are uniformly active
            ushort rawE = simd_shuffle(my_raw, ushort(4));
            ushort rawL = simd_shuffle(my_raw, ushort(3));
            ushort rawR = simd_shuffle(my_raw, ushort(5));
            ushort rawU = simd_shuffle(my_raw, ushort(1));
            ushort rawD = simd_shuffle(my_raw, ushort(7));
            if (rawE == ushort(0u) ||
                ((((rawE ^ rawL) | (rawE ^ rawR) | (rawE ^ rawU) | (rawE ^ rawD)) & ushort(0x7FFFu)) == ushort(0u))) {
                return decode_abgr1555_8(rawE);
            }
            ushort diag_idx = ushort((down ? 6u : 0u) + (right ? 2u : 0u));
            ushort rawND = simd_shuffle(my_raw, diag_idx);

            if (w <= 0.0h) {
                return decode_abgr1555_8(rawE);
            }
            ushort rawH = right ? rawR : rawL;
            ushort rawV = down  ? rawD : rawU;
            if (rawH == ushort(0u) || rawV == ushort(0u) ||
                ((((rawE ^ rawH) | (rawE ^ rawV)) & ushort(0x7FFFu)) == ushort(0u))) {
                return decode_abgr1555_8(rawE);
            }
            ushort dHV = color_dist_raw5_opaque(rawH, rawV);
            if (dHV > ushort(14u)) {
                return decode_abgr1555_8(rawE);
            }
            ushort dEH = color_dist_raw5_opaque(rawE, rawH);
            ushort dEV = color_dist_raw5_opaque(rawE, rawV);
            if (dEH <= ushort(4u) && dEV <= ushort(4u)) {
                return decode_abgr1555_8(rawE);
            }
            ushort rawOH = right ? rawL : rawR;
            ushort rawOV = down  ? rawU : rawD;
            ushort lhs = color_dist_raw5_x4(rawE, rawOH) + color_dist_raw5_x4(rawE, rawOV);
            ushort rhs = color_dist_raw5_x4(rawH, rawND) + color_dist_raw5_x4(rawV, rawND);
            if (lhs <= ushort(rhs + ushort(76u))) {
                half4 E = decode_abgr1555_8(rawE);
                ushort rawT = (dEH < dEV) ? rawH : rawV;
                half3 target = decode_abgr1555_8(rawT).rgb;
                return half4(mix(E.rgb, target, w), E.a);
            }
            return decode_abgr1555_8(rawE);
        }

        if (w <= 0.0h) {
            return decode_abgr1555_8(read_vram_texel_raw16(vram16, int2(cx, cy), tex_meta));
        }

        int nx = clamp(right ? (pc.x + 1) : (pc.x - 1), uv_min.x, uv_max.x);
        int ny = clamp(down  ? (pc.y + 1) : (pc.y - 1), uv_min.y, uv_max.y);
        uint depth_shift = resolve_depth_shift(tex_meta);
        uint page_x = tex_meta.x & 0xFFFFu;
        uint page_y = tex_meta.x >> 16;
        uint uE = apply_tw_x(cx, tex_meta);
        uint uH = apply_tw_x(nx, tex_meta);
        ushort vyE = ushort((page_y + apply_tw_y(cy, tex_meta)) & 511u);
        ushort vyV = ushort((page_y + apply_tw_y(ny, tex_meta)) & 511u);

        ushort rawE, rawH, rawV;
        ushort vxE, vxH;
        ushort wE = 0u, wH = 0u, wV = 0u;
        ushort idxE = 0u, idxH = 0u, idxV = 0u;
        uint clut_x = 0u;
        ushort clut_y = 0u;

        if (depth_shift != 0u) {
            clut_x = tex_meta.y & 0xFFFFu;
            clut_y = ushort((tex_meta.y >> 16) & 511u);
            vxE = vram_packed_vx(page_x, uE, depth_shift);
            vxH = vram_packed_vx(page_x, uH, depth_shift);
            wE = vram16.read(ushort2(vxE, vyE)).r;
            wH = (vxH == vxE) ? wE : vram16.read(ushort2(vxH, vyE)).r;
            wV = (vyV == vyE) ? wE : vram16.read(ushort2(vxE, vyV)).r;
            idxE = vram_extract_idx(wE, uE, depth_shift);
            idxH = vram_extract_idx(wH, uH, depth_shift);
            idxV = vram_extract_idx(wV, uE, depth_shift);
            if (idxH == idxE && idxV == idxE) {
                return decode_abgr1555_8(vram16.read(ushort2(ushort((clut_x + uint(idxE)) & 1023u), clut_y)).r);
            }
            rawE = vram16.read(ushort2(ushort((clut_x + uint(idxE)) & 1023u), clut_y)).r;
            rawH = (idxH == idxE) ? rawE : vram16.read(ushort2(ushort((clut_x + uint(idxH)) & 1023u), clut_y)).r;
            rawV = (idxV == idxE) ? rawE : ((idxV == idxH) ? rawH : vram16.read(ushort2(ushort((clut_x + uint(idxV)) & 1023u), clut_y)).r);
        } else {
            vxE = ushort((page_x + uE) & 1023u);
            vxH = ushort((page_x + uH) & 1023u);
            rawE = vram16.read(ushort2(vxE, vyE)).r;
            rawH = (vxH == vxE) ? rawE : vram16.read(ushort2(vxH, vyE)).r;
            rawV = (vyV == vyE) ? rawE : vram16.read(ushort2(vxE, vyV)).r;
        }

        if (rawE == ushort(0u) || rawH == ushort(0u) || rawV == ushort(0u) ||
            ((((rawE ^ rawH) | (rawE ^ rawV)) & ushort(0x7FFFu)) == ushort(0u))) {
            return decode_abgr1555_8(rawE);
        }

        ushort dHV = color_dist_raw5_opaque(rawH, rawV);
        if (dHV > ushort(14u)) {
            return decode_abgr1555_8(rawE);
        }
        ushort dEH = color_dist_raw5_opaque(rawE, rawH);
        ushort dEV = color_dist_raw5_opaque(rawE, rawV);
        if (dEH <= ushort(4u) && dEV <= ushort(4u)) {
            return decode_abgr1555_8(rawE);
        }

        int ox = clamp(right ? (pc.x - 1) : (pc.x + 1), uv_min.x, uv_max.x);
        int oy = clamp(down  ? (pc.y - 1) : (pc.y + 1), uv_min.y, uv_max.y);
        uint uOH = apply_tw_x(ox, tex_meta);
        ushort vyOV = ushort((page_y + apply_tw_y(oy, tex_meta)) & 511u);
        ushort rawOH, rawND, rawOV;

        if (depth_shift != 0u) {
            ushort vxOH = vram_packed_vx(page_x, uOH, depth_shift);
            ushort wOH = (vxOH == vxE) ? wE : ((vxOH == vxH) ? wH : vram16.read(ushort2(vxOH, vyE)).r);
            ushort wND = (vxH  == vxE) ? wV : ((vyV  == vyE) ? wH : vram16.read(ushort2(vxH,  vyV)).r);
            ushort wOV = (vyOV == vyE) ? wE : ((vyOV == vyV) ? wV : vram16.read(ushort2(vxE,  vyOV)).r);
            ushort idxOH = vram_extract_idx(wOH, uOH, depth_shift);
            ushort idxND = vram_extract_idx(wND, uH,  depth_shift);
            ushort idxOV = vram_extract_idx(wOV, uE,  depth_shift);
            rawOH = (idxOH == idxE) ? rawE : ((idxOH == idxH) ? rawH : ((idxOH == idxV) ? rawV : vram16.read(ushort2(ushort((clut_x + uint(idxOH)) & 1023u), clut_y)).r));
            rawND = (idxND == idxE) ? rawE : ((idxND == idxH) ? rawH : ((idxND == idxV) ? rawV : vram16.read(ushort2(ushort((clut_x + uint(idxND)) & 1023u), clut_y)).r));
            rawOV = (idxOV == idxE) ? rawE : ((idxOV == idxH) ? rawH : ((idxOV == idxV) ? rawV : vram16.read(ushort2(ushort((clut_x + uint(idxOV)) & 1023u), clut_y)).r));
        } else {
            ushort vxOH = ushort((page_x + uOH) & 1023u);
            rawOH = (vxOH == vxE) ? rawE : ((vxOH == vxH) ? rawH : vram16.read(ushort2(vxOH, vyE)).r);
            rawND = (vxH  == vxE) ? rawV : ((vyV  == vyE) ? rawH : vram16.read(ushort2(vxH,  vyV)).r);
            rawOV = (vyOV == vyE) ? rawE : ((vyOV == vyV) ? rawV : vram16.read(ushort2(vxE,  vyOV)).r);
        }

        ushort lhs = color_dist_raw5_x4(rawE, rawOH) + color_dist_raw5_x4(rawE, rawOV);
        ushort rhs = color_dist_raw5_x4(rawH, rawND) + color_dist_raw5_x4(rawV, rawND);
        if (lhs <= ushort(rhs + ushort(76u))) {
            half4 E = decode_abgr1555_8(rawE);
            ushort rawT = (dEH < dEV) ? rawH : rawV;
            half3 target = decode_abgr1555_8(rawT).rgb;
            return half4(mix(E.rgb, target, w), E.a);
        }
        return decode_abgr1555_8(rawE);
    }

    float2 tc = uv - 0.5f;
    int2 p0 = int2(floor(tc));
    half2 f = half2(fract(tc));
    bool same_meta = simd_same_tex_meta(uv_limits, tex_meta);

    if (filter_mode == 1u || filter_mode == 2u) {
        // 1: CLUT-aware Bilinear / 2: 3-Point — 4-lane cooperative 2x2 fetch + uniform early-out
        int b_p0x = simd_broadcast_first(p0.x);
        int b_p0y = simd_broadcast_first(p0.y);
        if (same_meta && (sg_size == 32u) && (simd_sum(1u) == 32u) &&
            simd_all(p0.x == b_p0x && p0.y == b_p0y)) {
            ushort my_raw = 0u;
            if (sg_lane < 4u) {
                int2 q_uv = clamp(int2(p0.x + int(sg_lane & 1u),
                                       p0.y + int(sg_lane >> 1)),
                                  uv_min, uv_max);
                my_raw = read_vram_texel_raw16(vram16, q_uv, tex_meta);
            }
            ushort raw0 = simd_broadcast_first(my_raw);
            if (simd_all(sg_lane >= 4u || my_raw == raw0)) {
                return (raw0 == ushort(0u)) ? half4(0.0h) : decode_abgr1555_8(raw0);
            }
            half4 my_c = (sg_lane < 4u) ? decode_abgr1555_8(my_raw) : half4(0.0h);
            half4 c00 = simd_shuffle(my_c, ushort(0));
            half4 c10 = simd_shuffle(my_c, ushort(1));
            half4 c01 = simd_shuffle(my_c, ushort(2));
            half4 c11 = simd_shuffle(my_c, ushort(3));
            if (filter_mode == 1u) {
                half4 top = blend_texels_safe(c00, c10, f.x);
                half4 bot = blend_texels_safe(c01, c11, f.x);
                return blend_texels_safe(top, bot, f.y);
            }
            if (f.x + f.y <= 1.0h) {
                if (c00.a < 0.1h || c10.a < 0.1h || c01.a < 0.1h) {
                    return (f.x < 0.5h) ? ((f.y < 0.5h) ? c00 : c01) : c10;
                }
                half3 rgb = c00.rgb + f.x * (c10.rgb - c00.rgb) + f.y * (c01.rgb - c00.rgb);
                return half4(rgb, c00.a);
            }
            if (c11.a < 0.1h || c10.a < 0.1h || c01.a < 0.1h) {
                return (f.x >= 0.5h) ? ((f.y >= 0.5h) ? c11 : c10) : c01;
            }
            half3 rgb = c11.rgb + (1.0h - f.x) * (c01.rgb - c11.rgb) + (1.0h - f.y) * (c10.rgb - c11.rgb);
            return half4(rgb, c11.a);
        }

        if (filter_mode == 1u) {
            half4 c00, c10, c01, c11;
            sample_vram_pair_h(vram16, p0.x, p0.x + 1, p0.y,     uv_min, uv_max, tex_meta, c00, c10);
            sample_vram_pair_h(vram16, p0.x, p0.x + 1, p0.y + 1, uv_min, uv_max, tex_meta, c01, c11);
            half4 top = blend_texels_safe(c00, c10, f.x);
            half4 bot = blend_texels_safe(c01, c11, f.x);
            return blend_texels_safe(top, bot, f.y);
        }

        // 2: 3-Point retro bilinear scalar fallback — fetch only the 3 active triangle corners
        if (f.x + f.y <= 1.0h) {
            half4 c00, c10;
            sample_vram_pair_h(vram16, p0.x, p0.x + 1, p0.y, uv_min, uv_max, tex_meta, c00, c10);
            half4 c01 = sample_vram_point(vram16, int2(p0.x, p0.y + 1), uv_min, uv_max, tex_meta);
            if (c00.a < 0.1h || c10.a < 0.1h || c01.a < 0.1h) {
                return (f.x < 0.5h) ? ((f.y < 0.5h) ? c00 : c01) : c10;
            }
            half3 rgb = c00.rgb + f.x * (c10.rgb - c00.rgb) + f.y * (c01.rgb - c00.rgb);
            return half4(rgb, c00.a);
        } else {
            half4 c01, c11;
            sample_vram_pair_h(vram16, p0.x, p0.x + 1, p0.y + 1, uv_min, uv_max, tex_meta, c01, c11);
            half4 c10 = sample_vram_point(vram16, int2(p0.x + 1, p0.y), uv_min, uv_max, tex_meta);
            if (c11.a < 0.1h || c10.a < 0.1h || c01.a < 0.1h) {
                return (f.x >= 0.5h) ? ((f.y >= 0.5h) ? c11 : c10) : c01;
            }
            half3 rgb = c11.rgb + (1.0h - f.x) * (c01.rgb - c11.rgb) + (1.0h - f.y) * (c10.rgb - c11.rgb);
            return half4(rgb, c11.a);
        }
    }

    int2 center_i = clamp(int2(floor(uv)), uv_min, uv_max);
    int b_cx = simd_broadcast_first(center_i.x);
    int b_cy = simd_broadcast_first(center_i.y);
    bool same_center = same_meta && simd_all(center_i.x == b_cx && center_i.y == b_cy);

    // 6: JINC2 — 32x transparent center bailout + 16-lane cooperative 4x4 SIMD fetch +
    // uniform 4x4 zero-weight early-out + vectorized double-root minimax float4 kernel!
    half4 center_tex = half4(0.0h);
    bool has_center_tex = false;
    if (fc_alpha_test && same_center) {
        ushort c_raw = 0u;
        if (simd_is_first()) {
            c_raw = read_vram_texel_raw16(vram16, center_i, tex_meta);
        }
        c_raw = simd_broadcast_first(c_raw);
        if (c_raw == ushort(0u)) {
            return half4(0.0h);
        }
        center_tex = decode_abgr1555_8(c_raw);
        has_center_tex = true;
    }

    float2 ff = float2(f);
    float dx0 = -1.0f - ff.x;
    float dx1 = -ff.x;
    float dx2_s = 1.0f - ff.x;
    float dx3 = 2.0f - ff.x;
    float4 dx2 = float4(dx0 * dx0, dx1 * dx1, dx2_s * dx2_s, dx3 * dx3);

    float dy0 = -1.0f - ff.y;
    float dy1 = -ff.y;
    float dy2_s = 1.0f - ff.y;
    float dy3 = 2.0f - ff.y;

    int b_p0x = simd_broadcast_first(p0.x);
    int b_p0y = simd_broadcast_first(p0.y);
    if (same_meta && (sg_size == 32u) && (simd_sum(1u) == 32u) &&
        simd_all(p0.x == b_p0x && p0.y == b_p0y)) {
        // Lanes 0..15 each fetch 1 texel of the shared 4x4 footprint (0.5 VRAM+CLUT reads/frag!)
        ushort my_raw = 0u;
        if (sg_lane < 16u) {
            int2 q_uv = clamp(int2(p0.x - 1 + int(sg_lane & 3u),
                                   p0.y - 1 + int(sg_lane >> 2)),
                              uv_min, uv_max);
            my_raw = read_vram_texel_raw16(vram16, q_uv, tex_meta);
        }
        ushort raw0 = simd_broadcast_first(my_raw);
        if (simd_all(sg_lane >= 16u || my_raw == raw0)) {
            if (has_center_tex) return center_tex;
            return (raw0 == ushort(0u)) ? half4(0.0h) : decode_abgr1555_8(raw0);
        }

        half4 my_c = (sg_lane < 16u) ? decode_abgr1555_8(my_raw) : half4(0.0h);
        if (!has_center_tex) {
            ushort c_idx = ushort(clamp(center_i.y - p0.y + 1, 0, 3) * 4 +
                                  clamp(center_i.x - p0.x + 1, 0, 3));
            center_tex = simd_shuffle(my_c, c_idx);
            if (fc_alpha_test && simd_all(center_tex.a < 0.1h)) {
                return half4(0.0h);
            }
        }

        half3 sum_rgb = half3(0.0h);
        half sum_w = 0.0h;

        half4 s0 = simd_shuffle(my_c, ushort(0));
        half4 s1 = simd_shuffle(my_c, ushort(1));
        half4 s2 = simd_shuffle(my_c, ushort(2));
        half4 s3 = simd_shuffle(my_c, ushort(3));
        jinc2_accum_row_preloaded(s0, s1, s2, s3, dx2, dy0 * dy0, sum_rgb, sum_w);

        s0 = simd_shuffle(my_c, ushort(4));
        s1 = simd_shuffle(my_c, ushort(5));
        s2 = simd_shuffle(my_c, ushort(6));
        s3 = simd_shuffle(my_c, ushort(7));
        jinc2_accum_row_preloaded(s0, s1, s2, s3, dx2, dy1 * dy1, sum_rgb, sum_w);

        s0 = simd_shuffle(my_c, ushort(8));
        s1 = simd_shuffle(my_c, ushort(9));
        s2 = simd_shuffle(my_c, ushort(10));
        s3 = simd_shuffle(my_c, ushort(11));
        jinc2_accum_row_preloaded(s0, s1, s2, s3, dx2, dy2_s * dy2_s, sum_rgb, sum_w);

        s0 = simd_shuffle(my_c, ushort(12));
        s1 = simd_shuffle(my_c, ushort(13));
        s2 = simd_shuffle(my_c, ushort(14));
        s3 = simd_shuffle(my_c, ushort(15));
        jinc2_accum_row_preloaded(s0, s1, s2, s3, dx2, dy3 * dy3, sum_rgb, sum_w);

        if (fc_alpha_test && center_tex.a < 0.1h) {
            return half4(0.0h);
        }
        half3 final_rgb = (sum_w > 0.001h) ? clamp(sum_rgb / sum_w, half3(0.0h), half3(255.0h)) : half3(0.0h);
        return half4(final_rgb, center_tex.a);
    }

    // Scalar fallback for polygon edges, tile seams, and partially masked SIMD-groups
    if (!has_center_tex) {
        center_tex = decode_abgr1555_8(read_vram_texel_raw16(vram16, center_i, tex_meta));
        if (fc_alpha_test && center_tex.a < 0.1h) {
            return half4(0.0h);
        }
    }

    half3 sum_rgb = half3(0.0h);
    half sum_w = 0.0h;
    jinc2_accum_row(vram16, p0.x, p0.y - 1, dx2, dy0 * dy0,     uv_min, uv_max, tex_meta, sum_rgb, sum_w);
    jinc2_accum_row(vram16, p0.x, p0.y,     dx2, dy1 * dy1,     uv_min, uv_max, tex_meta, sum_rgb, sum_w);
    jinc2_accum_row(vram16, p0.x, p0.y + 1, dx2, dy2_s * dy2_s, uv_min, uv_max, tex_meta, sum_rgb, sum_w);
    jinc2_accum_row(vram16, p0.x, p0.y + 2, dx2, dy3 * dy3,     uv_min, uv_max, tex_meta, sum_rgb, sum_w);

    half3 final_rgb = (sum_w > 0.001h) ? clamp(sum_rgb / sum_w, half3(0.0h), half3(255.0h)) : half3(0.0h);
    return half4(final_rgb, center_tex.a);
}

// ============================================================================
// Exact PS1 4-op ALU Bayer 4x4 Dither & Target Quantization (Lots 13/20/29/30)
// ============================================================================

static inline half4 finalize_psx_output(
    half3 rgb8,
    half mask_out,
    float2 frag_pos,
    uint4 tex_meta,
    constant PSXDrawUniforms& u)
{
    if (u.extra_params.w > 0.5f) {
        // HDR / RGBA16Float: preserve full linear/extended precision
        return half4(rgb8 * (1.0h / 255.0h), mask_out);
    }

    if (fc_dither && ((tex_meta.w & (1u << 7)) != 0u)) {
        uint dmode = uint(u.scale_params.z);
        if (dmode < 2u) {
            float2 pos = frag_pos;
            if (dmode == 0u) {
                // Precomputed reciprocal (1/scale) eliminates per-fragment 2D FDIV (~40M/frame at 16x!)
                pos *= u.scale_params.xy;
            }
            // frag_pos >= 0.5 and scale_params.xy > 0 -> uint2(pos) is exact integer floor
            uint2 dp = uint2(pos) & 3u;
            uint t = dp.x ^ dp.y;
            uint b = ((t & 1u) << 2) | ((dp.y & 1u) << 1) | ((t >> 1) & 1u); // Exact PS1 Bayer [0..7]
            half3 q5 = clamp(floor((rgb8 + half(b)) * 0.125h), half3(0.0h), half3(31.0h));
            return half4(q5 * (1.0h / 31.0h), mask_out);
        }
    }

    if (fc_target_5551) {
        // Direct 16-bit MTLPixelFormatA1BGR5Unorm target: exact PS1 8->5 truncation (c5*8 -> c5)
        half3 q5 = clamp(floor((rgb8 + 0.004h) * 0.125h), half3(0.0h), half3(31.0h));
        return half4(q5 * (1.0h / 31.0h), mask_out);
    }

    // Smooth 24-bit RGBA8Unorm target (dither OFF or HD textures active): exact truncate_color8
    half3 c8 = clamp(floor(max(rgb8, half3(0.0h)) + 0.004h), half3(0.0h), half3(255.0h));
    return half4(c8 * (1.0h / 255.0h), mask_out);
}

// Evaluate pre-blend PS1 color in exact [0..255] space (returns rgb8 + mask_out)
static inline half4 evaluate_psx_source_8(
    PSXVertexOut in,
    constant PSXDrawUniforms& u,
    texture2d<ushort, access::read> vram16,
    texture2d<half> hd_tex,
    texture2d<half> fb_tex,
    texture2d<half, access::read> prefilter_atlas,
    sampler linear_samp,
    bool allow_discard,
    uint sg_lane,
    uint sg_size,
    thread bool& out_is_stp)
{
    half4 vcol = in.color;
    uint tex_blend_mode = (in.tex_meta.w >> 2) & 3u; // 0=untextured, 1=raw, 2=modulate
    bool set_mask = ((in.tex_meta.w & (1u << 9)) != 0u);
    out_is_stp = false;

    half3 rgb8;
    half mask_out = set_mask ? 1.0h : 0.0h;

    if (fc_textured && tex_blend_mode != 0u) {
        float2 uv = (u.extra_params.z > 0.5f) ? in.uv : in.uv_nopersp;
        half4 texel;
        bool used_hd = false;

        if (fc_prefilter_atlas) {
            int2 uv_min = int2(int(in.uv_limits.x & 0xFFFFu), int(in.uv_limits.y & 0xFFFFu));
            int2 uv_max = int2(int(in.uv_limits.x >> 16),     int(in.uv_limits.y >> 16));
            float2 clamped_uv = clamp(uv, float2(uv_min), float2(uv_max) + float2(0.999f));
            uint atlas_x = in.tex_meta.x & 0xFFFFu;
            uint atlas_y = in.tex_meta.x >> 16;
            uint blk_u0  = in.tex_meta.y & 0xFFFFu;
            uint blk_v0  = in.tex_meta.y >> 16;
            int max_sub  = int(in.tex_meta.z) - 1;
            int2 sub = clamp(int2(floor((clamped_uv - float2(float(blk_u0), float(blk_v0))) * 4.0f)),
                             int2(0), int2(max_sub));
            uint ax = atlas_x + uint(sub.x);
            uint ay = atlas_y + uint(sub.y);
            uint packed_coord = ax | (ay << 16);
            uint b_coord = simd_broadcast_first(packed_coord);
            half4 c = half4(0.0h);
            if (simd_all(packed_coord == b_coord)) {
                if (simd_is_first()) {
                    c = prefilter_atlas.read(ushort2(ushort(b_coord & 0xFFFFu), ushort(b_coord >> 16)));
                }
                c = simd_broadcast_first(c);
            } else {
                c = prefilter_atlas.read(ushort2(ushort(ax), ushort(ay)));
            }
            texel = half4(c.rgb * 255.0h, c.a);
            if (allow_discard && fc_alpha_test && texel.a < 0.1h) {
                discard_fragment();
            }
            used_hd = true;
        }

        if (!used_hd && fc_hd_texture && ((in.tex_meta.w & (1u << 10)) != 0u)) {
            float2 rel = (uv - u.hd_vram_rect.xy) / max(u.hd_vram_rect.zw, float2(1.0f));
            if (rel.x >= 0.0f && rel.x <= 1.0f && rel.y >= 0.0f && rel.y <= 1.0f) {
                float2 hd_uv = u.hd_texel_rect.xy + rel * u.hd_texel_rect.zw;
                half4 hd = hd_tex.sample(linear_samp, hd_uv);
                if (allow_discard && hd.a < 0.05h) {
                    discard_fragment();
                }
                texel = half4(hd.rgb * 255.0h, (hd.a < 0.95h) ? 1.0h : 0.5h);
                used_hd = true;
            }
        }

        if (!used_hd && fc_fb_feedback && ((in.tex_meta.w & (1u << 12)) != 0u)) {
            uint page_x = in.tex_meta.x & 0xFFFFu;
            uint page_y = in.tex_meta.x >> 16;
            float2 vram_pos = float2(float(page_x) + uv.x, float(page_y) + uv.y);
            float2 fb_uv = (vram_pos - u.fb_src_rect.xy) / max(u.fb_src_rect.zw, float2(1.0f));
            if (fb_uv.x >= 0.0f && fb_uv.x <= 1.0f && fb_uv.y >= 0.0f && fb_uv.y <= 1.0f) {
                half4 fb = fb_tex.sample(linear_samp, fb_uv);
                bool fb_is_5551 = ((in.tex_meta.w & (1u << 14)) != 0u);
                texel = half4(fb.rgb * (fb_is_5551 ? 248.0h : 255.0h), (fb.a >= 0.5h) ? 1.0h : 0.5h);
                used_hd = true;
            }
        }

        if (!used_hd) {
            bool is_vram_upload = ((in.tex_meta.w & (1u << 13)) != 0u);
            uint runtime_filter = is_vram_upload ? 0u : uint(u.scale_params.w);
            texel = sample_psx_texture_filtered(vram16, uv, in.uv_limits, in.tex_meta, runtime_filter, sg_lane, sg_size);
            if (allow_discard && fc_alpha_test && !is_vram_upload && texel.a < 0.1h) {
                discard_fragment();
            }
        }

        out_is_stp = (texel.a > 0.75h);
        mask_out = (set_mask || out_is_stp) ? 1.0h : 0.0h;

        if (tex_blend_mode == 2u) {
            // Exact PS1 modulation: (tex8 * vcol8) / 128 = tex8 * (vcol * 255/128) (0x80 = exact 1.0 identity!)
            rgb8 = texel.rgb * (vcol.rgb * (255.0h / 128.0h));
            if (u.extra_params.w < 0.5f) {
                rgb8 = min(rgb8, half3(255.0h));
            }
        } else {
            rgb8 = texel.rgb;
        }
    } else {
        rgb8 = vcol.rgb * 255.0h;
    }

    return half4(rgb8, mask_out);
}

// ============================================================================
// Fragment Shader 1: Early-Z / HSR Fast Path (Opaque, NO discard, NO fb-fetch)
// ============================================================================

[[early_fragment_tests]]
fragment half4 psx_frag_opaque_earlyz(
    PSXVertexOut in                                [[stage_in]],
    constant PSXDrawUniforms& u                    [[buffer(1)]],
    texture2d<ushort, access::read> vram16         [[texture(0)]],
    texture2d<half> hd_tex                         [[texture(1)]],
    texture2d<half> fb_tex                         [[texture(2)]],
    texture2d<half, access::read> prefilter_atlas  [[texture(3)]],
    sampler linear_samp                            [[sampler(0)]],
    uint sg_lane                                   [[thread_index_in_simdgroup]],
    uint sg_size                                   [[threads_per_simdgroup]])
{
    bool is_stp = false;
    half4 src = evaluate_psx_source_8(in, u, vram16, hd_tex, fb_tex, prefilter_atlas, linear_samp, false, sg_lane, sg_size, is_stp);
    return finalize_psx_output(src.rgb, src.a, in.position.xy, in.tex_meta, u);
}

// ============================================================================
// Fragment Shader 2: Opaque Punch-Through / HD Fast Path (NO [[color(0)]]!)
// ============================================================================

fragment half4 psx_frag_punchthrough(
    PSXVertexOut in                                [[stage_in]],
    constant PSXDrawUniforms& u                    [[buffer(1)]],
    texture2d<ushort, access::read> vram16         [[texture(0)]],
    texture2d<half> hd_tex                         [[texture(1)]],
    texture2d<half> fb_tex                         [[texture(2)]],
    texture2d<half, access::read> prefilter_atlas  [[texture(3)]],
    sampler linear_samp                            [[sampler(0)]],
    uint sg_lane                                   [[thread_index_in_simdgroup]],
    uint sg_size                                   [[threads_per_simdgroup]])
{
    bool is_stp = false;
    half4 src = evaluate_psx_source_8(in, u, vram16, hd_tex, fb_tex, prefilter_atlas, linear_samp, true, sg_lane, sg_size, is_stp);
    return finalize_psx_output(src.rgb, src.a, in.position.xy, in.tex_meta, u);
}

// ============================================================================
// Fragment Shader 3: Full PS1 Hardware Programmable Blending on Apple Silicon
// Single-pass exact Mask Bit + Per-Texel STP 4-mode Semi-Transparency +
// Post-Blend ALU Bayer Dithering (exact PS1 hardware stage order!)
// ============================================================================

fragment half4 psx_frag_programmable(
    PSXVertexOut in                                [[stage_in]],
    half4 dst                                      [[color(0)]],
    constant PSXDrawUniforms& u                    [[buffer(1)]],
    texture2d<ushort, access::read> vram16         [[texture(0)]],
    texture2d<half> hd_tex                         [[texture(1)]],
    texture2d<half> fb_tex                         [[texture(2)]],
    texture2d<half, access::read> prefilter_atlas  [[texture(3)]],
    sampler linear_samp                            [[sampler(0)]],
    uint sg_lane                                   [[thread_index_in_simdgroup]],
    uint sg_size                                   [[threads_per_simdgroup]])
{
    // 1. PS1 Mask Bit Evaluation (GP0 E6h bit 1)
    if (fc_mask_test && ((in.tex_meta.w & (1u << 8)) != 0u)) {
        if (dst.a >= 0.5h) {
            discard_fragment();
        }
    }

    // 2. Evaluate source color in exact [0..255] space (pre-dither)
    bool texel_stp = false;
    half4 src = evaluate_psx_source_8(in, u, vram16, hd_tex, fb_tex, prefilter_atlas, linear_samp, true, sg_lane, sg_size, texel_stp);
    half3 rgb8 = src.rgb;

    // 3. PS1 4-mode Semi-Transparency (before dithering & 5-bit truncation, matching hardware!)
    if (fc_semi_trans) {
        uint st_mode = (in.tex_meta.w >> 4) & 7u; // 0=opaque, 1=avg, 2=add, 3=sub, 4=add/4
        uint tex_blend_mode = (in.tex_meta.w >> 2) & 3u;
        bool apply_blend = (st_mode != 0u) && ((tex_blend_mode == 0u) || texel_stp);
        if (apply_blend) {
            half3 B = dst.rgb * (fc_target_5551 ? 248.0h : 255.0h);
            half3 F = rgb8;
            if (st_mode == 1u) {
                rgb8 = 0.5h * B + 0.5h * F;
            } else if (st_mode == 2u) {
                rgb8 = (u.extra_params.w > 0.5f) ? (B + F) : min(B + F, half3(255.0h));
            } else if (st_mode == 3u) {
                rgb8 = max(B - F, half3(0.0h));
            } else if (st_mode == 4u) {
                rgb8 = (u.extra_params.w > 0.5f) ? (B + 0.25h * F) : min(B + 0.25h * F, half3(255.0h));
            }
        }
    }

    // 4. Exact post-blend Bayer 4x4 dithering & target format quantization
    return finalize_psx_output(rgb8, src.a, in.position.xy, in.tex_meta, u);
}

// ============================================================================
// Compute Kernel 1: Resolve High-Res MetalVramSurface rect -> 1024x512 R16Uint
// Supports both 16-bit A1BGR5Unorm (round*31) and RGBA8/FP16 (floor(c*255+0.5)>>3)
// ============================================================================

kernel void psx_resolve_to_vram16_comp(
    texture2d<half, access::sample> hi_res    [[texture(0)]],
    texture2d<uint, access::write>  vram16    [[texture(1)]],
    constant PSXVramOpParams& p               [[buffer(0)]],
    uint2 gid                                 [[thread_position_in_grid]])
{
    if (gid.x >= p.src_rect.z || gid.y >= p.src_rect.w) return;

    uint vx = (p.src_rect.x + gid.x) & 1023u;
    uint vy = (p.src_rect.y + gid.y) & 511u;

    float2 uv = (float2(float(vx) + 0.5f, float(vy) + 0.5f) - p.surface_rect.xy) /
                max(p.surface_rect.zw, float2(1.0f));
    if (uv.x < 0.0f || uv.x > 1.0f || uv.y < 0.0f || uv.y > 1.0f) return;

    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    half4 c = hi_res.sample(s, uv);

    bool src_is_5551 = ((p.flags.x & (1u << 8)) != 0u);
    uint r, g, b;
    if (src_is_5551) {
        r = uint(clamp(round(c.r * 31.0h), 0.0h, 31.0h));
        g = uint(clamp(round(c.g * 31.0h), 0.0h, 31.0h));
        b = uint(clamp(round(c.b * 31.0h), 0.0h, 31.0h));
    } else {
        r = uint(clamp(floor(c.r * 255.0h + 0.5h), 0.0h, 255.0h)) >> 3;
        g = uint(clamp(floor(c.g * 255.0h + 0.5h), 0.0h, 255.0h)) >> 3;
        b = uint(clamp(floor(c.b * 255.0h + 0.5h), 0.0h, 255.0h)) >> 3;
    }
    uint m = (c.a >= 0.5h) ? 0x8000u : 0u;
    vram16.write(uint4(r | (g << 5) | (b << 10) | m, 0u, 0u, 0u), uint2(vx, vy));
}

// ============================================================================
// Compute Kernel 2: Safe VRAM Copy (GP0 80h — overlapping or masked)
// ============================================================================

kernel void psx_vram_copy_comp(
    texture2d<uint, access::read>  src_vram   [[texture(0)]],
    texture2d<uint, access::read_write> dst_vram [[texture(1)]],
    constant PSXVramOpParams& p               [[buffer(0)]],
    uint2 gid                                 [[thread_position_in_grid]])
{
    if (gid.x >= p.src_rect.z || gid.y >= p.src_rect.w) return;
    uint sx = (p.src_rect.x + gid.x) & 1023u;
    uint sy = (p.src_rect.y + gid.y) & 511u;
    uint dx = (p.dst_rect.x + gid.x) & 1023u;
    uint dy = (p.dst_rect.y + gid.y) & 511u;

    bool mask_test = ((p.flags.x & (1u << 6)) != 0u);
    bool set_mask  = ((p.flags.x & (1u << 7)) != 0u);

    if (mask_test) {
        uint cur = dst_vram.read(uint2(dx, dy)).r;
        if ((cur & 0x8000u) != 0u) return;
    }
    uint px = src_vram.read(uint2(sx, sy)).r;
    if (set_mask) px |= 0x8000u;
    dst_vram.write(uint4(px, 0u, 0u, 0u), uint2(dx, dy));
}

// ============================================================================
// Compute Kernel 3: PS1 Display Scanout Composer (15bpp High-Res OR 24bpp MDEC)
// Safely falls back to vram16 outside surface_rect (fixes PAL border stretching!)
// ============================================================================

static inline half3 read_vram_24bpp(texture2d<uint, access::read> vram16, uint disp_x, uint y, uint x_px) {
    uint byte_off = x_px * 3u;
    uint w0 = (disp_x + (byte_off >> 1)) & 1023u;
    uint w1 = (w0 + 1u) & 1023u;
    uint v0 = vram16.read(uint2(w0, y & 511u)).r;
    uint v1 = vram16.read(uint2(w1, y & 511u)).r;
    uint r, g, b;
    if ((byte_off & 1u) == 0u) {
        r = v0 & 0xFFu;
        g = (v0 >> 8) & 0xFFu;
        b = v1 & 0xFFu;
    } else {
        r = (v0 >> 8) & 0xFFu;
        g = v1 & 0xFFu;
        b = (v1 >> 8) & 0xFFu;
    }
    return half3(half(r), half(g), half(b)) * (1.0h / 255.0h);
}

static inline half3 decode_abgr1555_display(uint raw16) {
    half r = half(raw16 & 0x1Fu) * (1.0h / 31.0h);
    half g = half((raw16 >> 5) & 0x1Fu) * (1.0h / 31.0h);
    half b = half((raw16 >> 10) & 0x1Fu) * (1.0h / 31.0h);
    return half3(r, g, b);
}

kernel void psx_scanout_compose_comp(
    texture2d<half, access::sample> hi_res    [[texture(0)]],
    texture2d<uint, access::read>   vram16    [[texture(1)]],
    texture2d<half, access::write>  out_img   [[texture(2)]],
    constant PSXVramOpParams& p               [[buffer(0)]],
    uint2 gid                                 [[thread_position_in_grid]])
{
    uint out_w = p.flags.y;
    uint out_h = p.flags.z;
    if (gid.x >= out_w || gid.y >= out_h) return;

    bool is_24bpp       = ((p.flags.x & (1u << 0)) != 0u);
    bool mdec_yuv       = ((p.flags.x & (1u << 1)) != 0u);
    bool bob_deint      = ((p.flags.x & (1u << 2)) != 0u);
    bool field_odd      = ((p.flags.x & (1u << 3)) != 0u);
    bool adaptive_sm    = ((p.flags.x & (1u << 4)) != 0u);
    bool has_hi_res     = ((p.flags.x & (1u << 5)) != 0u);

    float2 norm = (float2(gid) + 0.5f) / float2(float(out_w), float(out_h));
    float disp_x = norm.x * float(p.src_rect.z);
    float disp_y = norm.y * float(p.src_rect.w);

    uint act_x = p.dst_rect.x;
    uint act_y = p.dst_rect.y;
    uint act_w = (p.dst_rect.z > 0u) ? p.dst_rect.z : p.src_rect.z;
    uint act_h = (p.dst_rect.w > 0u) ? p.dst_rect.w : p.src_rect.w;
    if (disp_x < float(act_x) || disp_x >= float(act_x + act_w) ||
        disp_y < float(act_y) || disp_y >= float(act_y + act_h)) {
        out_img.write(half4(0.0h, 0.0h, 0.0h, 1.0h), gid);
        return;
    }

    float local_x = disp_x - float(act_x);
    float local_y = disp_y - float(act_y);
    float vram_x = float(p.src_rect.x) + local_x;
    float vram_y = float(p.src_rect.y) + local_y;

    if (bob_deint) {
        // Bob deinterlacing: linearly interpolate active field parity lines
        float field_y = floor(vram_y * 0.5f) * 2.0f + (field_odd ? 1.0f : 0.0f) + 0.5f;
        vram_y = clamp(field_y, float(p.src_rect.y) + 0.5f, float(p.src_rect.y + act_h) - 0.5f);
    }

    half3 rgb;
    if (is_24bpp) {
        uint px = uint(clamp(local_x, 0.0f, float(act_w - 1u)));
        uint py = uint(vram_y) & 511u;
        rgb = read_vram_24bpp(vram16, p.src_rect.x, py, px);
        if (mdec_yuv && px > 0u && px + 1u < act_w) {
            half3 l = read_vram_24bpp(vram16, p.src_rect.x, py, px - 1u);
            half3 r = read_vram_24bpp(vram16, p.src_rect.x, py, px + 1u);
            half y_c = dot(rgb, half3(0.299h, 0.587h, 0.114h));
            half3 avg = 0.25h * l + 0.5h * rgb + 0.25h * r;
            half y_avg = dot(avg, half3(0.299h, 0.587h, 0.114h));
            rgb = saturate(avg + (y_c - y_avg));
        }
    } else if (has_hi_res &&
               vram_x >= p.surface_rect.x && vram_x < (p.surface_rect.x + p.surface_rect.z) &&
               vram_y >= p.surface_rect.y && vram_y < (p.surface_rect.y + p.surface_rect.w)) {
        float2 uv = (float2(vram_x, vram_y) - p.surface_rect.xy) / max(p.surface_rect.zw, float2(1.0f));
        constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
        float2 span_ratio = float2(p.src_rect.zw) / max(p.surface_rect.zw, float2(1.0f));
        float2 hi_span = float2(hi_res.get_width(), hi_res.get_height()) * span_ratio;
        bool ss_x = (hi_span.x > float(out_w) * 1.75f);
        bool ss_y = (hi_span.y > float(out_h) * 1.75f);
        bool ss_4tap = (ss_x && ss_y);
        half ss_detail = 0.0h;
        if (ss_4tap) {
            float2 surf_step = span_ratio / float2(float(out_w), float(out_h));
            float2 o1 = float2( 0.1875f * surf_step.x,  0.3750f * surf_step.y);
            float2 o2 = float2( 0.3750f * surf_step.x, -0.1875f * surf_step.y);
            half3 s0 = hi_res.sample(s, uv + o1).rgb;
            half3 s1 = hi_res.sample(s, uv - o1).rgb;
            half3 s2 = hi_res.sample(s, uv + o2).rgb;
            half3 s3 = hi_res.sample(s, uv - o2).rgb;
            rgb = 0.25h * (s0 + s1 + s2 + s3);
            if (adaptive_sm && out_w >= 640u) {
                half l0 = rgb_luma(s0), l1 = rgb_luma(s1), l2 = rgb_luma(s2), l3 = rgb_luma(s3);
                ss_detail = max(max(l0, l1), max(l2, l3)) - min(min(l0, l1), min(l2, l3));
            }
        } else if (ss_x || ss_y) {
            float2 surf_step = span_ratio / float2(float(out_w), float(out_h));
            float2 o = ss_y ? float2(0.0f, 0.25f * surf_step.y) : float2(0.25f * surf_step.x, 0.0f);
            rgb = 0.5h * (hi_res.sample(s, uv + o).rgb + hi_res.sample(s, uv - o).rgb);
        } else {
            rgb = hi_res.sample(s, uv).rgb;
        }

        if (adaptive_sm && out_w >= 640u) {
            // PS1-texel-scale 4-tap bilinear tent adaptive smoothing (preserves 16x 3D edges, smooths 1x 2D blocks).
            // Reuses ss_detail when 4-tap supersampling already sampled the sub-pixel footprint (saves 2 texture taps).
            float2 psx_half = 0.5f / max(p.surface_rect.zw, float2(1.0f));
            half lC = rgb_luma(rgb);
            half inner_detail = ss_detail;
            if (!ss_4tap) {
                float2 sub_step = 1.0f / float2(hi_res.get_width(), hi_res.get_height());
                half3 hi_a = hi_res.sample(s, uv + float2(sub_step.x, 0.0f)).rgb;
                half3 hi_b = hi_res.sample(s, uv + float2(0.0f, sub_step.y)).rgb;
                inner_detail = max(abs(rgb_luma(hi_a) - lC), abs(rgb_luma(hi_b) - lC));
            }
            if (inner_detail < 0.03h) {
                half3 t0 = hi_res.sample(s, uv + float2(-psx_half.x, -psx_half.y)).rgb;
                half3 t1 = hi_res.sample(s, uv + float2( psx_half.x, -psx_half.y)).rgb;
                half3 t2 = hi_res.sample(s, uv + float2(-psx_half.x,  psx_half.y)).rgb;
                half3 t3 = hi_res.sample(s, uv + float2( psx_half.x,  psx_half.y)).rgb;
                half contrast = max(max(abs(rgb_luma(t0) - lC), abs(rgb_luma(t1) - lC)),
                                    max(abs(rgb_luma(t2) - lC), abs(rgb_luma(t3) - lC)));
                half w = smoothstep(0.04h, 0.18h, contrast) * (1.0h - smoothstep(0.40h, 0.70h, contrast)) * 0.45h;
                rgb = mix(rgb, 0.25h * (t0 + t1 + t2 + t3), w);
            }
        }
    } else {
        uint raw16 = vram16.read(uint2(uint(vram_x) & 1023u, uint(vram_y) & 511u)).r;
        rgb = decode_abgr1555_display(raw16);
    }

    out_img.write(half4(rgb, 1.0h), gid);
}

// ============================================================================
// Compute Kernel 4: Lightweight 16x16 Luma SAD (Scene-Cut & Duplicate Guard)
// ============================================================================

kernel void psx_frame_diff_comp(
    texture2d<half, access::sample> cur_tex   [[texture(0)]],
    texture2d<half, access::sample> prev_tex  [[texture(1)]],
    device atomic_uint* out_sad_sum           [[buffer(0)]],
    uint2 gid                                 [[thread_position_in_grid]])
{
    if (gid.x >= 16u || gid.y >= 16u) return;
    float2 uv = (float2(gid) + 0.5f) / 16.0f;
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    half l0 = rgb_luma(cur_tex.sample(s, uv).rgb);
    half l1 = rgb_luma(prev_tex.sample(s, uv).rgb);
    uint diff = uint(round(abs(l0 - l1) * 1024.0h));
    atomic_fetch_add_explicit(out_sad_sum, diff, memory_order_relaxed);
}

// ============================================================================
// Compute Kernel 5: 4x Pre-Filtered SABR / xBR / xBRZ Texture Atlas Baker
// 1 threadgroup (8x8) loads a 10x10 raw16 halo ONCE into threadgroup memory,
// evaluates exact 4x4 sub-texel output for all 64 PS1 texels (~1.56 reads/texel),
// and stores exact RGB555*8/255 + alpha/STP encoding {0.0, 0.5, 1.0} into RGBA8Unorm.
// ============================================================================

static inline ushort read_vram_texel_raw16_dyn(
    texture2d<ushort, access::read> vram16,
    int2 uv_i,
    uint page_x, uint page_y,
    uint clut_x, uint clut_y,
    uint depth_shift)
{
    uint u = uint(uv_i.x) & 0xFFu;
    uint v = uint(uv_i.y) & 0xFFu;
    ushort vy = ushort((page_y + v) & 511u);
    if (depth_shift != 0u) {
        ushort vx = vram_packed_vx(page_x, u, depth_shift);
        ushort word = vram16.read(ushort2(vx, vy)).r;
        ushort idx = vram_extract_idx(word, u, depth_shift);
        return vram16.read(ushort2(ushort((clut_x + uint(idx)) & 1023u), ushort(clut_y & 511u))).r;
    }
    ushort vx = ushort((page_x + u) & 1023u);
    return vram16.read(ushort2(vx, vy)).r;
}

kernel void psx_prefilter_bake_comp(
    texture2d<ushort, access::read> vram16   [[texture(0)]],
    texture2d<half, access::write>  atlas    [[texture(1)]],
    constant PSXPreFilterBakeParams& p       [[buffer(0)]],
    uint2 gid                                [[thread_position_in_grid]],
    uint2 tid                                [[thread_position_in_threadgroup]],
    uint2 tgp                                [[threadgroup_position_in_grid]],
    uint  li                                 [[thread_index_in_threadgroup]])
{
    threadgroup ushort sh_raw[10][10];
    threadgroup ushort sh_clut[16];

    const uint page_x      = p.src_info.x & 0xFFFFu;
    const uint page_y      = p.src_info.x >> 16;
    const uint clut_x      = p.src_info.y & 0xFFFFu;
    const uint clut_y      = p.src_info.y >> 16;
    const uint blk_u0      = p.src_info.z & 0xFFFFu;
    const uint blk_v0      = p.src_info.z >> 16;
    const uint blk_size    = p.src_info.w & 0xFFFFu;
    const uint depth_shift = (p.src_info.w >> 16) & 0xFFu;
    const uint filter_mode = (p.src_info.w >> 24) & 0xFFu; // 3=SABR, 4=xBR, 5=xBRZ

    const int2 uv_min  = int2(int(blk_u0), int(blk_v0));
    const int2 uv_max  = int2(int(blk_u0 + blk_size - 1u), int(blk_v0 + blk_size - 1u));
    const int2 base_uv = uv_min + int2(tgp * 8u);

    if (depth_shift == 2u) {
        if (li < 16u) {
            sh_clut[li] = vram16.read(ushort2(ushort((clut_x + li) & 1023u), ushort(clut_y & 511u))).r;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint k = li; k < 100u; k += 64u) {
            uint hy = k / 10u;
            uint hx = k - hy * 10u;
            int2 uv_i = clamp(base_uv + int2(int(hx) - 1, int(hy) - 1), uv_min, uv_max);
            uint u = uint(uv_i.x) & 0xFFu;
            uint v = uint(uv_i.y) & 0xFFu;
            ushort vx = vram_packed_vx(page_x, u, 2u);
            ushort vy = ushort((page_y + v) & 511u);
            ushort word = vram16.read(ushort2(vx, vy)).r;
            ushort idx = ushort((word >> ((u & 3u) << 2)) & ushort(0xFu));
            sh_raw[hy][hx] = sh_clut[idx];
        }
    } else {
        for (uint k = li; k < 100u; k += 64u) {
            uint hy = k / 10u;
            uint hx = k - hy * 10u;
            int2 uv_i = clamp(base_uv + int2(int(hx) - 1, int(hy) - 1), uv_min, uv_max);
            sh_raw[hy][hx] = read_vram_texel_raw16_dyn(vram16, uv_i, page_x, page_y, clut_x, clut_y, depth_shift);
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (gid.x >= blk_size || gid.y >= blk_size) return;

    const uint cx = tid.x + 1u;
    const uint cy = tid.y + 1u;
    const ushort rawE = sh_raw[cy][cx];
    const half4 decE  = decode_abgr1555_8(rawE);
    const half4 outE  = half4(decE.rgb * (1.0h / 255.0h), decE.a);
    const uint2 out_base = uint2(p.dst_info.x + gid.x * 4u, p.dst_info.y + gid.y * 4u);

    // Fast path: transparent center or all 4 orthogonal neighbors match E's RGB555 -> uniform 4x4 block!
    const ushort rawL = sh_raw[cy][cx - 1u];
    const ushort rawR = sh_raw[cy][cx + 1u];
    const ushort rawU = sh_raw[cy - 1u][cx];
    const ushort rawD = sh_raw[cy + 1u][cx];
    if (rawE == ushort(0u) ||
        ((((rawE ^ rawL) | (rawE ^ rawR) | (rawE ^ rawU) | (rawE ^ rawD)) & ushort(0x7FFFu)) == ushort(0u))) {
        for (uint sy = 0u; sy < 4u; ++sy) {
            for (uint sx = 0u; sx < 4u; ++sx) {
                atlas.write(outE, out_base + uint2(sx, sy));
            }
        }
        return;
    }

    // Evaluate all 4 quadrants (r in {0,1}, d in {0,1}) using exact SABR / xBR / xBRZ predicates
    for (uint d = 0u; d < 2u; ++d) {
        const int dy = (d != 0u) ? 1 : -1;
        const uint sy_corner = (d != 0u) ? 3u : 0u;
        const uint sy_inner  = (d != 0u) ? 2u : 1u;
        const ushort rawV  = sh_raw[uint(int(cy) + dy)][cx];
        const ushort rawOV = sh_raw[uint(int(cy) - dy)][cx];

        for (uint r = 0u; r < 2u; ++r) {
            const int dx = (r != 0u) ? 1 : -1;
            const uint sx_corner = (r != 0u) ? 3u : 0u;
            const uint sx_inner  = (r != 0u) ? 2u : 1u;
            const ushort rawH = sh_raw[cy][uint(int(cx) + dx)];

            half4 out_side   = outE;
            half4 out_corner = outE;

            if (rawH != ushort(0u) && rawV != ushort(0u) &&
                ((((rawE ^ rawH) | (rawE ^ rawV)) & ushort(0x7FFFu)) != ushort(0u))) {
                const ushort dHV = color_dist_raw5_opaque(rawH, rawV);
                if (filter_mode == 3u) {
                    // Exact 4x SABR (edge=0.0 at inner & side sub-texels, edge=1.0 at outer corner)
                    if (dHV <= ushort(11u)) {
                        const ushort dCH = color_dist_raw5_opaque(rawE, rawH);
                        const ushort dCV = color_dist_raw5_opaque(rawE, rawV);
                        if (dHV < min(dCH, dCV)) {
                            half3 blend_rgb = 0.5h * (decode_abgr1555_8(rawH).rgb + decode_abgr1555_8(rawV).rgb);
                            out_corner = half4(blend_rgb * (1.0h / 255.0h), decE.a);
                        }
                    }
                } else {
                    // Exact 4x xBR / xBRZ (w=0.0 at inner, w=0.5 at side sub-texels, w=1.0 at outer corner)
                    if (dHV <= ushort(14u)) {
                        const ushort dEH = color_dist_raw5_opaque(rawE, rawH);
                        const ushort dEV = color_dist_raw5_opaque(rawE, rawV);
                        if (dEH > ushort(4u) || dEV > ushort(4u)) {
                            const ushort rawOH = sh_raw[cy][uint(int(cx) - dx)];
                            const ushort rawND = sh_raw[uint(int(cy) + dy)][uint(int(cx) + dx)];
                            const ushort lhs = color_dist_raw5_x4(rawE, rawOH) + color_dist_raw5_x4(rawE, rawOV);
                            const ushort rhs = color_dist_raw5_x4(rawH, rawND) + color_dist_raw5_x4(rawV, rawND);
                            if (lhs <= ushort(rhs + ushort(76u))) {
                                const ushort rawT = (dEH < dEV) ? rawH : rawV;
                                const half3 target_rgb = decode_abgr1555_8(rawT).rgb;
                                out_side   = half4(mix(decE.rgb, target_rgb, 0.5h) * (1.0h / 255.0h), decE.a);
                                out_corner = half4(target_rgb * (1.0h / 255.0h), decE.a);
                            }
                        }
                    }
                }
            }

            atlas.write(outE,       out_base + uint2(sx_inner,  sy_inner));
            atlas.write(out_side,   out_base + uint2(sx_corner, sy_inner));
            atlas.write(out_side,   out_base + uint2(sx_inner,  sy_corner));
            atlas.write(out_corner, out_base + uint2(sx_corner, sy_corner));
        }
    }
}
