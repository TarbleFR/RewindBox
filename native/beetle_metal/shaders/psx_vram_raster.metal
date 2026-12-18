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
constant bool  fc_target_5551 [[function_constant(PSX_FC_TARGET_5551)]];
constant bool  fc_alpha_test  [[function_constant(PSX_FC_ALPHA_TEST)]];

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
static inline half4 decode_abgr1555_8(uint raw16) {
    half r = half((raw16 & 0x1Fu) << 3);
    half g = half(((raw16 >> 5) & 0x1Fu) << 3);
    half b = half(((raw16 >> 10) & 0x1Fu) << 3);
    half a = (raw16 == 0u) ? 0.0h : (((raw16 & 0x8000u) != 0u) ? 1.0h : 0.5h);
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

static inline uint read_vram_texel_raw16(
    texture2d<uint, access::read> vram16,
    int2 uv_i,
    uint4 tex_meta)
{
    uint depth_shift = resolve_depth_shift(tex_meta);
    uint page_x = tex_meta.x & 0xFFFFu;
    uint page_y = tex_meta.x >> 16;
    uint u = apply_tw_x(uv_i.x, tex_meta);
    uint v = apply_tw_y(uv_i.y, tex_meta);
    uint vy = (page_y + v) & 511u;

    if (depth_shift == 2u) {
        uint clut_x = tex_meta.y & 0xFFFFu;
        uint clut_y = (tex_meta.y >> 16) & 511u;
        uint vx = (page_x + (u >> 2)) & 1023u;
        uint word = vram16.read(uint2(vx, vy)).r;
        uint idx = (word >> ((u & 3u) * 4u)) & 0xFu;
        return vram16.read(uint2((clut_x + idx) & 1023u, clut_y)).r;
    } else if (depth_shift == 1u) {
        uint clut_x = tex_meta.y & 0xFFFFu;
        uint clut_y = (tex_meta.y >> 16) & 511u;
        uint vx = (page_x + (u >> 1)) & 1023u;
        uint word = vram16.read(uint2(vx, vy)).r;
        uint idx = (word >> ((u & 1u) * 8u)) & 0xFFu;
        return vram16.read(uint2((clut_x + idx) & 1023u, clut_y)).r;
    } else {
        uint vx = (page_x + u) & 1023u;
        return vram16.read(uint2(vx, vy)).r;
    }
}

static inline half4 sample_vram_point(
    texture2d<uint, access::read> vram16,
    int2 uv_i,
    int2 uv_min,
    int2 uv_max,
    uint4 tex_meta)
{
    int2 clamped = clamp(uv_i, uv_min, uv_max);
    return decode_abgr1555_8(read_vram_texel_raw16(vram16, clamped, tex_meta));
}

// Lot 30 horizontal VRAM word & CLUT reuse for 2 texels on the same scanline (4bpp/8bpp/15bpp)
static inline void sample_vram_pair_h(
    texture2d<uint, access::read> vram16,
    int x0, int x1, int y,
    int2 uv_min, int2 uv_max,
    uint4 tex_meta,
    thread half4& out0,
    thread half4& out1)
{
    int cx0 = clamp(x0, uv_min.x, uv_max.x);
    int cx1 = clamp(x1, uv_min.x, uv_max.x);
    int cy  = clamp(y,  uv_min.y, uv_max.y);

    uint depth_shift = resolve_depth_shift(tex_meta);
    uint page_x = tex_meta.x & 0xFFFFu;
    uint page_y = tex_meta.x >> 16;
    uint u0 = apply_tw_x(cx0, tex_meta);
    uint u1 = apply_tw_x(cx1, tex_meta);
    uint vy = (page_y + apply_tw_y(cy, tex_meta)) & 511u;

    if (depth_shift == 2u) {
        uint clut_x = tex_meta.y & 0xFFFFu;
        uint clut_y = (tex_meta.y >> 16) & 511u;
        uint vx0 = (page_x + (u0 >> 2)) & 1023u;
        uint vx1 = (page_x + (u1 >> 2)) & 1023u;
        uint w0 = vram16.read(uint2(vx0, vy)).r;
        uint w1 = (vx1 == vx0) ? w0 : vram16.read(uint2(vx1, vy)).r;
        uint idx0 = (w0 >> ((u0 & 3u) * 4u)) & 0xFu;
        uint idx1 = (w1 >> ((u1 & 3u) * 4u)) & 0xFu;
        uint r0 = vram16.read(uint2((clut_x + idx0) & 1023u, clut_y)).r;
        out0 = decode_abgr1555_8(r0);
        if (idx1 == idx0) {
            out1 = out0;
        } else {
            uint r1 = vram16.read(uint2((clut_x + idx1) & 1023u, clut_y)).r;
            out1 = (r1 == r0) ? out0 : decode_abgr1555_8(r1);
        }
    } else if (depth_shift == 1u) {
        uint clut_x = tex_meta.y & 0xFFFFu;
        uint clut_y = (tex_meta.y >> 16) & 511u;
        uint vx0 = (page_x + (u0 >> 1)) & 1023u;
        uint vx1 = (page_x + (u1 >> 1)) & 1023u;
        uint w0 = vram16.read(uint2(vx0, vy)).r;
        uint w1 = (vx1 == vx0) ? w0 : vram16.read(uint2(vx1, vy)).r;
        uint idx0 = (w0 >> ((u0 & 1u) * 8u)) & 0xFFu;
        uint idx1 = (w1 >> ((u1 & 1u) * 8u)) & 0xFFu;
        uint r0 = vram16.read(uint2((clut_x + idx0) & 1023u, clut_y)).r;
        out0 = decode_abgr1555_8(r0);
        if (idx1 == idx0) {
            out1 = out0;
        } else {
            uint r1 = vram16.read(uint2((clut_x + idx1) & 1023u, clut_y)).r;
            out1 = (r1 == r0) ? out0 : decode_abgr1555_8(r1);
        }
    } else {
        uint vx0 = (page_x + u0) & 1023u;
        uint vx1 = (page_x + u1) & 1023u;
        uint r0 = vram16.read(uint2(vx0, vy)).r;
        out0 = decode_abgr1555_8(r0);
        if (vx1 == vx0) {
            out1 = out0;
        } else {
            uint r1 = vram16.read(uint2(vx1, vy)).r;
            out1 = (r1 == r0) ? out0 : decode_abgr1555_8(r1);
        }
    }
}

// Lot 30 horizontal VRAM word + CLUT reuse for 3 texels on the same scanline (xBR / xBRZ)
static inline void sample_vram_triple_h(
    texture2d<uint, access::read> vram16,
    int x0, int x1, int x2, int y,
    int2 uv_min, int2 uv_max,
    uint4 tex_meta,
    thread half4& out0,
    thread half4& out1,
    thread half4& out2)
{
    int cx0 = clamp(x0, uv_min.x, uv_max.x);
    int cx1 = clamp(x1, uv_min.x, uv_max.x);
    int cx2 = clamp(x2, uv_min.x, uv_max.x);
    int cy  = clamp(y,  uv_min.y, uv_max.y);

    uint depth_shift = resolve_depth_shift(tex_meta);
    uint page_x = tex_meta.x & 0xFFFFu;
    uint page_y = tex_meta.x >> 16;
    uint u0 = apply_tw_x(cx0, tex_meta);
    uint u1 = apply_tw_x(cx1, tex_meta);
    uint u2 = apply_tw_x(cx2, tex_meta);
    uint vy = (page_y + apply_tw_y(cy, tex_meta)) & 511u;

    if (depth_shift == 2u) {
        uint clut_x = tex_meta.y & 0xFFFFu;
        uint clut_y = (tex_meta.y >> 16) & 511u;
        uint vx0 = (page_x + (u0 >> 2)) & 1023u;
        uint vx1 = (page_x + (u1 >> 2)) & 1023u;
        uint vx2 = (page_x + (u2 >> 2)) & 1023u;
        uint w1 = vram16.read(uint2(vx1, vy)).r;
        uint w0 = (vx0 == vx1) ? w1 : vram16.read(uint2(vx0, vy)).r;
        uint w2 = (vx2 == vx1) ? w1 : ((vx2 == vx0) ? w0 : vram16.read(uint2(vx2, vy)).r);
        uint i0 = (w0 >> ((u0 & 3u) * 4u)) & 0xFu;
        uint i1 = (w1 >> ((u1 & 3u) * 4u)) & 0xFu;
        uint i2 = (w2 >> ((u2 & 3u) * 4u)) & 0xFu;
        uint r1 = vram16.read(uint2((clut_x + i1) & 1023u, clut_y)).r;
        out1 = decode_abgr1555_8(r1);
        uint r0 = (i0 == i1) ? r1 : vram16.read(uint2((clut_x + i0) & 1023u, clut_y)).r;
        uint r2 = (i2 == i1) ? r1 : ((i2 == i0) ? r0 : vram16.read(uint2((clut_x + i2) & 1023u, clut_y)).r);
        out0 = (r0 == r1) ? out1 : decode_abgr1555_8(r0);
        out2 = (r2 == r1) ? out1 : ((r2 == r0) ? out0 : decode_abgr1555_8(r2));
    } else if (depth_shift == 1u) {
        uint clut_x = tex_meta.y & 0xFFFFu;
        uint clut_y = (tex_meta.y >> 16) & 511u;
        uint vx0 = (page_x + (u0 >> 1)) & 1023u;
        uint vx1 = (page_x + (u1 >> 1)) & 1023u;
        uint vx2 = (page_x + (u2 >> 1)) & 1023u;
        uint w1 = vram16.read(uint2(vx1, vy)).r;
        uint w0 = (vx0 == vx1) ? w1 : vram16.read(uint2(vx0, vy)).r;
        uint w2 = (vx2 == vx1) ? w1 : ((vx2 == vx0) ? w0 : vram16.read(uint2(vx2, vy)).r);
        uint i0 = (w0 >> ((u0 & 1u) * 8u)) & 0xFFu;
        uint i1 = (w1 >> ((u1 & 1u) * 8u)) & 0xFFu;
        uint i2 = (w2 >> ((u2 & 1u) * 8u)) & 0xFFu;
        uint r1 = vram16.read(uint2((clut_x + i1) & 1023u, clut_y)).r;
        out1 = decode_abgr1555_8(r1);
        uint r0 = (i0 == i1) ? r1 : vram16.read(uint2((clut_x + i0) & 1023u, clut_y)).r;
        uint r2 = (i2 == i1) ? r1 : ((i2 == i0) ? r0 : vram16.read(uint2((clut_x + i2) & 1023u, clut_y)).r);
        out0 = (r0 == r1) ? out1 : decode_abgr1555_8(r0);
        out2 = (r2 == r1) ? out1 : ((r2 == r0) ? out0 : decode_abgr1555_8(r2));
    } else {
        uint vx0 = (page_x + u0) & 1023u;
        uint vx1 = (page_x + u1) & 1023u;
        uint vx2 = (page_x + u2) & 1023u;
        uint r1 = vram16.read(uint2(vx1, vy)).r;
        out1 = decode_abgr1555_8(r1);
        uint r0 = (vx0 == vx1) ? r1 : vram16.read(uint2(vx0, vy)).r;
        uint r2 = (vx2 == vx1) ? r1 : ((vx2 == vx0) ? r0 : vram16.read(uint2(vx2, vy)).r);
        out0 = (r0 == r1) ? out1 : decode_abgr1555_8(r0);
        out2 = (r2 == r1) ? out1 : ((r2 == r0) ? out0 : decode_abgr1555_8(r2));
    }
}

// 4-wide horizontal VRAM word + CLUT + decode reuse for JINC2 scanlines (1-2 VRAM words per 4bpp row)
static inline void sample_vram_quad_h(
    texture2d<uint, access::read> vram16,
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
    uint vy = (page_y + apply_tw_y(cy, tex_meta)) & 511u;

    if (depth_shift == 2u) {
        uint clut_x = tex_meta.y & 0xFFFFu;
        uint clut_y = (tex_meta.y >> 16) & 511u;
        uint vx0 = (page_x + (u0 >> 2)) & 1023u;
        uint vx1 = (page_x + (u1 >> 2)) & 1023u;
        uint vx2 = (page_x + (u2 >> 2)) & 1023u;
        uint vx3 = (page_x + (u3 >> 2)) & 1023u;
        uint w1 = vram16.read(uint2(vx1, vy)).r;
        uint w0 = (vx0 == vx1) ? w1 : vram16.read(uint2(vx0, vy)).r;
        uint w2 = (vx2 == vx1) ? w1 : ((vx2 == vx0) ? w0 : vram16.read(uint2(vx2, vy)).r);
        uint w3 = (vx3 == vx2) ? w2 : ((vx3 == vx1) ? w1 : ((vx3 == vx0) ? w0 : vram16.read(uint2(vx3, vy)).r));
        uint i0 = (w0 >> ((u0 & 3u) * 4u)) & 0xFu;
        uint i1 = (w1 >> ((u1 & 3u) * 4u)) & 0xFu;
        uint i2 = (w2 >> ((u2 & 3u) * 4u)) & 0xFu;
        uint i3 = (w3 >> ((u3 & 3u) * 4u)) & 0xFu;
        if (i0 == i1 && i1 == i2 && i2 == i3) {
            half4 c = decode_abgr1555_8(vram16.read(uint2((clut_x + i1) & 1023u, clut_y)).r);
            out0 = c; out1 = c; out2 = c; out3 = c;
            out_uniform = true;
            return;
        }
        uint r1 = vram16.read(uint2((clut_x + i1) & 1023u, clut_y)).r;
        uint r0 = (i0 == i1) ? r1 : vram16.read(uint2((clut_x + i0) & 1023u, clut_y)).r;
        uint r2 = (i2 == i1) ? r1 : ((i2 == i0) ? r0 : vram16.read(uint2((clut_x + i2) & 1023u, clut_y)).r);
        uint r3 = (i3 == i2) ? r2 : ((i3 == i1) ? r1 : ((i3 == i0) ? r0 : vram16.read(uint2((clut_x + i3) & 1023u, clut_y)).r));
        out1 = decode_abgr1555_8(r1);
        out0 = (r0 == r1) ? out1 : decode_abgr1555_8(r0);
        out2 = (r2 == r1) ? out1 : ((r2 == r0) ? out0 : decode_abgr1555_8(r2));
        out3 = (r3 == r2) ? out2 : ((r3 == r1) ? out1 : ((r3 == r0) ? out0 : decode_abgr1555_8(r3)));
        out_uniform = (r0 == r1 && r1 == r2 && r2 == r3);
    } else if (depth_shift == 1u) {
        uint clut_x = tex_meta.y & 0xFFFFu;
        uint clut_y = (tex_meta.y >> 16) & 511u;
        uint vx0 = (page_x + (u0 >> 1)) & 1023u;
        uint vx1 = (page_x + (u1 >> 1)) & 1023u;
        uint vx2 = (page_x + (u2 >> 1)) & 1023u;
        uint vx3 = (page_x + (u3 >> 1)) & 1023u;
        uint w1 = vram16.read(uint2(vx1, vy)).r;
        uint w0 = (vx0 == vx1) ? w1 : vram16.read(uint2(vx0, vy)).r;
        uint w2 = (vx2 == vx1) ? w1 : ((vx2 == vx0) ? w0 : vram16.read(uint2(vx2, vy)).r);
        uint w3 = (vx3 == vx2) ? w2 : ((vx3 == vx1) ? w1 : ((vx3 == vx0) ? w0 : vram16.read(uint2(vx3, vy)).r));
        uint i0 = (w0 >> ((u0 & 1u) * 8u)) & 0xFFu;
        uint i1 = (w1 >> ((u1 & 1u) * 8u)) & 0xFFu;
        uint i2 = (w2 >> ((u2 & 1u) * 8u)) & 0xFFu;
        uint i3 = (w3 >> ((u3 & 1u) * 8u)) & 0xFFu;
        if (i0 == i1 && i1 == i2 && i2 == i3) {
            half4 c = decode_abgr1555_8(vram16.read(uint2((clut_x + i1) & 1023u, clut_y)).r);
            out0 = c; out1 = c; out2 = c; out3 = c;
            out_uniform = true;
            return;
        }
        uint r1 = vram16.read(uint2((clut_x + i1) & 1023u, clut_y)).r;
        uint r0 = (i0 == i1) ? r1 : vram16.read(uint2((clut_x + i0) & 1023u, clut_y)).r;
        uint r2 = (i2 == i1) ? r1 : ((i2 == i0) ? r0 : vram16.read(uint2((clut_x + i2) & 1023u, clut_y)).r);
        uint r3 = (i3 == i2) ? r2 : ((i3 == i1) ? r1 : ((i3 == i0) ? r0 : vram16.read(uint2((clut_x + i3) & 1023u, clut_y)).r));
        out1 = decode_abgr1555_8(r1);
        out0 = (r0 == r1) ? out1 : decode_abgr1555_8(r0);
        out2 = (r2 == r1) ? out1 : ((r2 == r0) ? out0 : decode_abgr1555_8(r2));
        out3 = (r3 == r2) ? out2 : ((r3 == r1) ? out1 : ((r3 == r0) ? out0 : decode_abgr1555_8(r3)));
        out_uniform = (r0 == r1 && r1 == r2 && r2 == r3);
    } else {
        uint vx0 = (page_x + u0) & 1023u;
        uint vx1 = (page_x + u1) & 1023u;
        uint vx2 = (page_x + u2) & 1023u;
        uint vx3 = (page_x + u3) & 1023u;
        uint r1 = vram16.read(uint2(vx1, vy)).r;
        uint r0 = (vx0 == vx1) ? r1 : vram16.read(uint2(vx0, vy)).r;
        uint r2 = (vx2 == vx1) ? r1 : ((vx2 == vx0) ? r0 : vram16.read(uint2(vx2, vy)).r);
        uint r3 = (vx3 == vx2) ? r2 : ((vx3 == vx1) ? r1 : ((vx3 == vx0) ? r0 : vram16.read(uint2(vx3, vy)).r));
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
    texture2d<uint, access::read> vram16,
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

static inline half color_dist8(half4 a, half4 b) {
    if ((a.a < 0.1h) != (b.a < 0.1h)) return 10.0h;
    half3 d = abs(a.rgb - b.rgb) * (1.0h / 255.0h);
    return d.r * 3.0h + d.g * 4.0h + d.b * 2.0h;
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

// Compile-time specialized 7-mode CLUT-aware PS1 Texture Filter Engine
// (fc_tex_filter 0..6 dead-code-eliminates the 6 unused filters; 7 = runtime fallback)
static inline half4 sample_psx_texture_filtered(
    texture2d<uint, access::read> vram16,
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

    uint b_uvx = simd_broadcast_first(uv_limits.x);
    uint b_uvy = simd_broadcast_first(uv_limits.y);
    uint b_tmx = simd_broadcast_first(tex_meta.x);
    uint b_tmy = simd_broadcast_first(tex_meta.y);
    uint b_tmz = fc_tex_window ? simd_broadcast_first(tex_meta.z) : 0u;
    uint b_tmw = simd_broadcast_first(tex_meta.w);
    bool same_meta = simd_all(
        uv_limits.x == b_uvx && uv_limits.y == b_uvy &&
        tex_meta.x  == b_tmx && tex_meta.y  == b_tmy &&
        (!fc_tex_window || tex_meta.z == b_tmz) &&
        tex_meta.w  == b_tmw);

    if (filter_mode == 0u) {
        // 0: Nearest — 32x single-lane SIMD broadcast when all lanes hit the same PS1 texel
        int2 c_uv = clamp(int2(uv), uv_min, uv_max);
        int b_cx = simd_broadcast_first(c_uv.x);
        int b_cy = simd_broadcast_first(c_uv.y);
        if (same_meta && simd_all(c_uv.x == b_cx && c_uv.y == b_cy)) {
            uint raw = 0u;
            if (simd_is_first()) {
                raw = read_vram_texel_raw16(vram16, c_uv, tex_meta);
            }
            raw = simd_broadcast_first(raw);
            return decode_abgr1555_8(raw);
        }
        return decode_abgr1555_8(read_vram_texel_raw16(vram16, c_uv, tex_meta));
    }

    float2 tc = uv - 0.5f;
    int2 p0 = int2(floor(tc));
    half2 f = half2(fract(tc));

    if (filter_mode == 1u || filter_mode == 2u) {
        // 1: CLUT-aware Bilinear / 2: 3-Point — 4-lane cooperative 2x2 fetch + uniform early-out
        int b_p0x = simd_broadcast_first(p0.x);
        int b_p0y = simd_broadcast_first(p0.y);
        if (same_meta && (sg_size == 32u) && (simd_sum(1u) == 32u) &&
            simd_all(p0.x == b_p0x && p0.y == b_p0y)) {
            uint my_raw = 0u;
            if (sg_lane < 4u) {
                int2 q_uv = clamp(int2(p0.x + int(sg_lane & 1u),
                                       p0.y + int(sg_lane >> 1)),
                                  uv_min, uv_max);
                my_raw = read_vram_texel_raw16(vram16, q_uv, tex_meta);
            }
            uint raw0 = simd_broadcast_first(my_raw);
            if (simd_all(sg_lane >= 4u || my_raw == raw0)) {
                return (raw0 == 0u) ? half4(0.0h) : decode_abgr1555_8(raw0);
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

    int2 pc = int2(floor(uv));
    int2 center_i = clamp(pc, uv_min, uv_max);
    int b_cx = simd_broadcast_first(center_i.x);
    int b_cy = simd_broadcast_first(center_i.y);
    bool same_center = same_meta && simd_all(center_i.x == b_cx && center_i.y == b_cy);

    if (filter_mode == 3u) {
        // 3: Fast SABR — 32x transparent bailout + 5-lane cooperative cross fetch + uniform skip
        uint c_raw = 0u;
        bool has_center_raw = false;
        if (fc_alpha_test && same_center) {
            if (simd_is_first()) {
                c_raw = read_vram_texel_raw16(vram16, center_i, tex_meta);
            }
            c_raw = simd_broadcast_first(c_raw);
            if (c_raw == 0u) return half4(0.0h);
            has_center_raw = true;
        }
        int b_pcx = simd_broadcast_first(pc.x);
        int b_pcy = simd_broadcast_first(pc.y);
        if (same_meta && (sg_size == 32u) && (simd_sum(1u) == 32u) &&
            simd_all(pc.x == b_pcx && pc.y == b_pcy)) {
            // Lanes 0..4 fetch the 5-tap cross: 0=(0,0), 1=(-1,0), 2=(+1,0), 3=(0,-1), 4=(0,+1)
            uint my_raw = 0u;
            if (sg_lane == 0u) {
                my_raw = has_center_raw ? c_raw : read_vram_texel_raw16(vram16, center_i, tex_meta);
            } else if (sg_lane < 5u) {
                int dx = (sg_lane == 1u) ? -1 : ((sg_lane == 2u) ? 1 : 0);
                int dy = (sg_lane == 3u) ? -1 : ((sg_lane == 4u) ? 1 : 0);
                int2 q_uv = clamp(int2(pc.x + dx, pc.y + dy), uv_min, uv_max);
                my_raw = read_vram_texel_raw16(vram16, q_uv, tex_meta);
            }
            uint raw0 = simd_broadcast_first(my_raw);
            if (raw0 == 0u) return half4(0.0h);
            if (simd_all(sg_lane >= 5u || my_raw == raw0)) {
                return decode_abgr1555_8(raw0);
            }
            half4 my_c = (sg_lane < 5u) ? decode_abgr1555_8(my_raw) : half4(0.0h);
            half2 fc = half2(fract(uv)) - 0.5h;
            half4 C = simd_shuffle(my_c, ushort(0));
            half4 H = simd_shuffle(my_c, (fc.x < 0.0h) ? ushort(1) : ushort(2));
            half4 V = simd_shuffle(my_c, (fc.y < 0.0h) ? ushort(3) : ushort(4));
            if (H.a < 0.1h || V.a < 0.1h) return C;
            half dHV = color_dist8(H, V);
            half dCH = color_dist8(C, H);
            half dCV = color_dist8(C, V);
            if (dHV < 0.35h && dHV < min(dCH, dCV)) {
                half edge = saturate((abs(fc.x) + abs(fc.y) - 0.5h) * 4.0h);
                return half4(mix(C.rgb, 0.5h * (H.rgb + V.rgb), edge), C.a);
            }
            return C;
        }
        half2 fc = half2(fract(uv)) - 0.5h;
        int hx = (fc.x < 0.0h) ? (pc.x - 1) : (pc.x + 1);
        int vy = (fc.y < 0.0h) ? (pc.y - 1) : (pc.y + 1);
        half4 C, H;
        sample_vram_pair_h(vram16, pc.x, hx, pc.y, uv_min, uv_max, tex_meta, C, H);
        if (C.a < 0.1h || H.a < 0.1h) return C;
        half4 V = sample_vram_point(vram16, int2(pc.x, vy), uv_min, uv_max, tex_meta);
        if (V.a < 0.1h) return C;

        half dHV = color_dist8(H, V);
        half dCH = color_dist8(C, H);
        half dCV = color_dist8(C, V);
        if (dHV < 0.35h && dHV < min(dCH, dCV)) {
            half edge = saturate((abs(fc.x) + abs(fc.y) - 0.5h) * 4.0h);
            return half4(mix(C.rgb, 0.5h * (H.rgb + V.rgb), edge), C.a);
        }
        return C;
    }

    if (filter_mode == 4u || filter_mode == 5u) {
        // 4: xBR / 5: xBRZ — 32x transparent bailout + 2-stage 5+4 cooperative 3x3 SIMD fetch
        // + instant uniform 5-tap cross / 3x3 early-out (0.156 reads/frag on uniform areas!)
        uint c_raw = 0u;
        bool has_center_raw = false;
        if (fc_alpha_test && same_center) {
            if (simd_is_first()) {
                c_raw = read_vram_texel_raw16(vram16, center_i, tex_meta);
            }
            c_raw = simd_broadcast_first(c_raw);
            if (c_raw == 0u) return half4(0.0h);
            has_center_raw = true;
        }
        int b_pcx = simd_broadcast_first(pc.x);
        int b_pcy = simd_broadcast_first(pc.y);
        if (same_meta && (sg_size == 32u) && (simd_sum(1u) == 32u) &&
            simd_all(pc.x == b_pcx && pc.y == b_pcy)) {
            // Stage 1: lanes 0..4 fetch the 5-tap cross: 0=E(0,0), 1=D(-1,0), 2=F(+1,0), 3=B(0,-1), 4=H(0,+1)
            uint my_raw = 0u;
            if (sg_lane == 0u) {
                my_raw = has_center_raw ? c_raw : read_vram_texel_raw16(vram16, center_i, tex_meta);
            } else if (sg_lane < 5u) {
                int dx = (sg_lane == 1u) ? -1 : ((sg_lane == 2u) ? 1 : 0);
                int dy = (sg_lane == 3u) ? -1 : ((sg_lane == 4u) ? 1 : 0);
                int2 q_uv = clamp(int2(pc.x + dx, pc.y + dy), uv_min, uv_max);
                my_raw = read_vram_texel_raw16(vram16, q_uv, tex_meta);
            }
            uint rawE = simd_broadcast_first(my_raw);
            if (rawE == 0u) return half4(0.0h);
            // If all 5 cross texels match E, dEH == dEV == 0 <= 0.15h for every quadrant -> exact E!
            if (simd_all(sg_lane >= 5u || my_raw == rawE)) {
                return decode_abgr1555_8(rawE);
            }
            // Stage 2: lanes 5..8 fetch the 4 diagonal corners: 5=(-1,-1), 6=(+1,-1), 7=(-1,+1), 8=(+1,+1)
            if (sg_lane >= 5u && sg_lane < 9u) {
                int dx = ((sg_lane & 1u) != 0u) ? -1 : 1;
                int dy = (sg_lane >= 7u) ? 1 : -1;
                int2 q_uv = clamp(int2(pc.x + dx, pc.y + dy), uv_min, uv_max);
                my_raw = read_vram_texel_raw16(vram16, q_uv, tex_meta);
            }
            half4 my_c = (sg_lane < 9u) ? decode_abgr1555_8(my_raw) : half4(0.0h);
            half2 fc = half2(fract(uv));
            bool right = (fc.x >= 0.5h);
            bool down  = (fc.y >= 0.5h);
            half4 E  = simd_shuffle(my_c, ushort(0));
            half4 nH = simd_shuffle(my_c, right ? ushort(2) : ushort(1));
            half4 oH = simd_shuffle(my_c, right ? ushort(1) : ushort(2));
            half4 nV = simd_shuffle(my_c, down  ? ushort(4) : ushort(3));
            half4 oV = simd_shuffle(my_c, down  ? ushort(3) : ushort(4));
            half4 nD = simd_shuffle(my_c, ushort(5u + (down ? 2u : 0u) + (right ? 1u : 0u)));
            if (nH.a < 0.1h || nV.a < 0.1h) return E;

            half dHV = color_dist8(nH, nV);
            half dEH = color_dist8(E, nH);
            half dEV = color_dist8(E, nV);
            if (dHV >= 0.45h || (dEH <= 0.15h && dEV <= 0.15h)) {
                return E;
            }

            half sharp = (filter_mode == 5u) ? 6.0h : 3.5h;
            if (color_dist8(E, oH) + color_dist8(E, oV) < color_dist8(nH, nD) + color_dist8(nV, nD) + 0.6h) {
                half2 q = half2(right ? (fc.x - 0.5h) : (0.5h - fc.x),
                                down  ? (fc.y - 0.5h) : (0.5h - fc.y));
                half w = saturate((q.x + q.y - 0.5h) * sharp + 0.5h);
                half3 target = (dEH < dEV) ? nH.rgb : nV.rgb;
                return half4(mix(E.rgb, target, w), E.a);
            }
            return E;
        }
        half2 fc = half2(fract(uv));
        bool right = (fc.x >= 0.5h);
        bool down  = (fc.y >= 0.5h);
        half4 D, E, F;
        sample_vram_triple_h(vram16, pc.x - 1, pc.x, pc.x + 1, pc.y, uv_min, uv_max, tex_meta, D, E, F);
        if (E.a < 0.1h) return E;

        half4 nH = right ? F : D;
        if (nH.a < 0.1h) return E;
        int ny = down ? (pc.y + 1) : (pc.y - 1);
        half4 nV = sample_vram_point(vram16, int2(pc.x, ny), uv_min, uv_max, tex_meta);
        if (nV.a < 0.1h) return E;

        half dHV = color_dist8(nH, nV);
        half dEH = color_dist8(E, nH);
        half dEV = color_dist8(E, nV);
        if (dHV >= 0.45h || (dEH <= 0.15h && dEV <= 0.15h)) {
            return E;
        }

        int nx = right ? (pc.x + 1) : (pc.x - 1);
        int oy = down  ? (pc.y - 1) : (pc.y + 1);
        half4 oH = right ? D : F;
        half4 oV = sample_vram_point(vram16, int2(pc.x, oy), uv_min, uv_max, tex_meta);
        half4 nD = sample_vram_point(vram16, int2(nx, ny), uv_min, uv_max, tex_meta);
        half sharp = (filter_mode == 5u) ? 6.0h : 3.5h;

        if (color_dist8(E, oH) + color_dist8(E, oV) < color_dist8(nH, nD) + color_dist8(nV, nD) + 0.6h) {
            half2 q = half2(right ? (fc.x - 0.5h) : (0.5h - fc.x),
                            down  ? (fc.y - 0.5h) : (0.5h - fc.y));
            half w = saturate((q.x + q.y - 0.5h) * sharp + 0.5h);
            half3 target = (dEH < dEV) ? nH.rgb : nV.rgb;
            return half4(mix(E.rgb, target, w), E.a);
        }
        return E;
    }

    // 6: JINC2 — 32x transparent center bailout + 16-lane cooperative 4x4 SIMD fetch +
    // uniform 4x4 zero-weight early-out + vectorized double-root minimax float4 kernel!
    half4 center_tex = half4(0.0h);
    bool has_center_tex = false;
    if (fc_alpha_test && same_center) {
        uint c_raw = 0u;
        if (simd_is_first()) {
            c_raw = read_vram_texel_raw16(vram16, center_i, tex_meta);
        }
        c_raw = simd_broadcast_first(c_raw);
        if (c_raw == 0u) {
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
        uint my_raw = 0u;
        if (sg_lane < 16u) {
            int2 q_uv = clamp(int2(p0.x - 1 + int(sg_lane & 3u),
                                   p0.y - 1 + int(sg_lane >> 2)),
                              uv_min, uv_max);
            my_raw = read_vram_texel_raw16(vram16, q_uv, tex_meta);
        }
        uint raw0 = simd_broadcast_first(my_raw);
        if (simd_all(sg_lane >= 16u || my_raw == raw0)) {
            if (has_center_tex) return center_tex;
            return (raw0 == 0u) ? half4(0.0h) : decode_abgr1555_8(raw0);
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
            uint2 dp = uint2(floor(pos)) & 3u;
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
    texture2d<uint, access::read> vram16,
    texture2d<half> hd_tex,
    texture2d<half> fb_tex,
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

    half3 vcol8 = vcol.rgb * 255.0h;
    half3 rgb8 = vcol8;
    half mask_out = set_mask ? 1.0h : 0.0h;

    if (fc_textured && tex_blend_mode != 0u) {
        float2 uv = (u.extra_params.z > 0.5f) ? in.uv : in.uv_nopersp;
        half4 texel;
        bool used_hd = false;

        if (fc_hd_texture && ((in.tex_meta.w & (1u << 10)) != 0u)) {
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
            // Exact PS1 modulation: (tex8 * vcol8) / 128 (0x80 = exact 1.0 identity!)
            rgb8 = texel.rgb * (vcol8 * (1.0h / 128.0h));
            if (u.extra_params.w < 0.5f) {
                rgb8 = min(rgb8, half3(255.0h));
            }
        } else {
            rgb8 = texel.rgb;
        }
    }

    return half4(rgb8, mask_out);
}

// ============================================================================
// Fragment Shader 1: Early-Z / HSR Fast Path (Opaque, NO discard, NO fb-fetch)
// ============================================================================

[[early_fragment_tests]]
fragment half4 psx_frag_opaque_earlyz(
    PSXVertexOut in                       [[stage_in]],
    constant PSXDrawUniforms& u           [[buffer(1)]],
    texture2d<uint, access::read> vram16  [[texture(0)]],
    texture2d<half> hd_tex                [[texture(1)]],
    texture2d<half> fb_tex                [[texture(2)]],
    sampler linear_samp                   [[sampler(0)]],
    uint sg_lane                          [[thread_index_in_simdgroup]],
    uint sg_size                          [[threads_per_simdgroup]])
{
    bool is_stp = false;
    half4 src = evaluate_psx_source_8(in, u, vram16, hd_tex, fb_tex, linear_samp, false, sg_lane, sg_size, is_stp);
    return finalize_psx_output(src.rgb, src.a, in.position.xy, in.tex_meta, u);
}

// ============================================================================
// Fragment Shader 2: Opaque Punch-Through / HD Fast Path (NO [[color(0)]]!)
// ============================================================================

fragment half4 psx_frag_punchthrough(
    PSXVertexOut in                       [[stage_in]],
    constant PSXDrawUniforms& u           [[buffer(1)]],
    texture2d<uint, access::read> vram16  [[texture(0)]],
    texture2d<half> hd_tex                [[texture(1)]],
    texture2d<half> fb_tex                [[texture(2)]],
    sampler linear_samp                   [[sampler(0)]],
    uint sg_lane                          [[thread_index_in_simdgroup]],
    uint sg_size                          [[threads_per_simdgroup]])
{
    bool is_stp = false;
    half4 src = evaluate_psx_source_8(in, u, vram16, hd_tex, fb_tex, linear_samp, true, sg_lane, sg_size, is_stp);
    return finalize_psx_output(src.rgb, src.a, in.position.xy, in.tex_meta, u);
}

// ============================================================================
// Fragment Shader 3: Full PS1 Hardware Programmable Blending on Apple Silicon
// Single-pass exact Mask Bit + Per-Texel STP 4-mode Semi-Transparency +
// Post-Blend ALU Bayer Dithering (exact PS1 hardware stage order!)
// ============================================================================

fragment half4 psx_frag_programmable(
    PSXVertexOut in                       [[stage_in]],
    half4 dst                             [[color(0)]],
    constant PSXDrawUniforms& u           [[buffer(1)]],
    texture2d<uint, access::read> vram16  [[texture(0)]],
    texture2d<half> hd_tex                [[texture(1)]],
    texture2d<half> fb_tex                [[texture(2)]],
    sampler linear_samp                   [[sampler(0)]],
    uint sg_lane                          [[thread_index_in_simdgroup]],
    uint sg_size                          [[threads_per_simdgroup]])
{
    // 1. PS1 Mask Bit Evaluation (GP0 E6h bit 1)
    if (fc_mask_test && ((in.tex_meta.w & (1u << 8)) != 0u)) {
        if (dst.a >= 0.5h) {
            discard_fragment();
        }
    }

    // 2. Evaluate source color in exact [0..255] space (pre-dither)
    bool texel_stp = false;
    half4 src = evaluate_psx_source_8(in, u, vram16, hd_tex, fb_tex, linear_samp, true, sg_lane, sg_size, texel_stp);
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
    float vram_x = float(p.src_rect.x) + norm.x * float(p.src_rect.z);
    float vram_y = float(p.src_rect.y) + norm.y * float(p.src_rect.w);

    if (bob_deint) {
        // Bob deinterlacing: linearly interpolate active field parity lines
        float field_y = floor(vram_y * 0.5f) * 2.0f + (field_odd ? 1.0f : 0.0f) + 0.5f;
        vram_y = clamp(field_y, float(p.src_rect.y) + 0.5f, float(p.src_rect.y + p.src_rect.w) - 0.5f);
    }

    half3 rgb;
    if (is_24bpp) {
        uint px = uint(clamp(norm.x * float(p.src_rect.z), 0.0f, float(p.src_rect.z - 1u)));
        uint py = uint(vram_y) & 511u;
        rgb = read_vram_24bpp(vram16, p.src_rect.x, py, px);
        if (mdec_yuv && px > 0u && px + 1u < p.src_rect.z) {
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
        if (hi_span.x > float(out_w) * 1.75f || hi_span.y > float(out_h) * 1.75f) {
            float2 surf_step = span_ratio / float2(float(out_w), float(out_h));
            float2 o1 = float2( 0.1875f * surf_step.x,  0.3750f * surf_step.y);
            float2 o2 = float2( 0.3750f * surf_step.x, -0.1875f * surf_step.y);
            rgb = 0.25h * (hi_res.sample(s, uv + o1).rgb + hi_res.sample(s, uv - o1).rgb +
                           hi_res.sample(s, uv + o2).rgb + hi_res.sample(s, uv - o2).rgb);
        } else {
            rgb = hi_res.sample(s, uv).rgb;
        }

        if (adaptive_sm && out_w >= 640u) {
            // PS1-texel-scale 4-tap bilinear tent adaptive smoothing (preserves 16x 3D edges, smooths 1x 2D blocks)
            float2 psx_half = 0.5f / max(p.surface_rect.zw, float2(1.0f));
            float2 sub_step = 1.0f / float2(hi_res.get_width(), hi_res.get_height());
            half3 hi_a = hi_res.sample(s, uv + float2(sub_step.x, 0.0f)).rgb;
            half3 hi_b = hi_res.sample(s, uv + float2(0.0f, sub_step.y)).rgb;
            half lC = rgb_luma(rgb);
            half inner_detail = max(abs(rgb_luma(hi_a) - lC), abs(rgb_luma(hi_b) - lC));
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
