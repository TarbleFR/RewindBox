// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Native Apple Metal 3.0 PlayStation 1 GPU Rasterizer, Texture Filters & VRAM Compute Shaders.
// Exploits Apple Silicon TBDR:
//   - Early-Z / HSR nodiscard PSO for provably opaque draws (Lot 30 classification).
//   - On-chip Tile Memory Programmable Blending (`[[color(0)]]`) for exact single-pass
//     PS1 Mask Bit evaluation and Per-Texel STP Semi-Transparency (zero render-pass splits!).
//   - Zero-copy UMA shared 1024x512 R16Uint VRAM texture + compact high-res render surfaces.

#include <metal_stdlib>
#include "psx_shader_common.h"

using namespace metal;

constant bool fc_textured    [[function_constant(PSX_FC_TEXTURED)]];
constant bool fc_mask_test   [[function_constant(PSX_FC_MASK_TEST)]];
constant bool fc_semi_trans  [[function_constant(PSX_FC_SEMI_TRANS)]];
constant bool fc_dither      [[function_constant(PSX_FC_DITHER)]];
constant bool fc_hd_texture  [[function_constant(PSX_FC_HD_TEXTURE)]];
constant bool fc_fb_feedback [[function_constant(PSX_FC_FB_FEEDBACK)]];

// PS1 hardware 4x4 Bayer ordered dither matrix (values in [-4, +3] / 255)
constant half kPSXDitherMatrix[16] = {
    -4.0h/255.0h,  0.0h/255.0h, -3.0h/255.0h,  1.0h/255.0h,
     2.0h/255.0h, -2.0h/255.0h,  3.0h/255.0h, -1.0h/255.0h,
    -3.0h/255.0h,  1.0h/255.0h, -4.0h/255.0h,  0.0h/255.0h,
     3.0h/255.0h, -1.0h/255.0h,  2.0h/255.0h, -2.0h/255.0h
};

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

    // Map PS1 VRAM coordinates into active MetalVramSurface NDC [-1, +1]
    float x = v.pos.x;
    float y = v.pos.y;

    // Optional widescreen hack (expands 3D geometry horizontally around surface center;
    // sprites & 2D overlays keep 1:1 pixel ratio when flagged).
    bool is_sprite = ((v.tex_meta.w & (1u << 11)) != 0u);
    if (!is_sprite && u.extra_params.x > 1.001f) {
        float cx = u.extra_params.y;
        x = cx + (x - cx) / u.extra_params.x;
    }

    float nx = ((x - u.surface_rect.x) / max(u.surface_rect.z, 1.0f)) * 2.0f - 1.0f;
    float ny = 1.0f - ((y - u.surface_rect.y) / max(u.surface_rect.w, 1.0f)) * 2.0f;

    // PGXP perspective-correct clip W (>0 when PGXP provides valid eye-space W)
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
// PS1 16-bit VRAM Decoding Helpers (4bpp CLUT, 8bpp CLUT, 15bpp ABGR1555)
// ============================================================================

static inline half4 decode_abgr1555(uint raw16) {
    half r = half(raw16 & 0x1Fu) * (1.0h / 31.0h);
    half g = half((raw16 >> 5) & 0x1Fu) * (1.0h / 31.0h);
    half b = half((raw16 >> 10) & 0x1Fu) * (1.0h / 31.0h);
    // alpha encodes: 0.0 = transparent (raw16 == 0), 0.5 = opaque (STP=0), 1.0 = STP=1
    half a = (raw16 == 0u) ? 0.0h : (((raw16 & 0x8000u) != 0u) ? 1.0h : 0.5h);
    return half4(r, g, b, a);
}

static inline uint read_vram_texel_raw16(
    texture2d<uint, access::read> vram16,
    int2 uv_i,
    uint4 tex_meta)
{
    uint depth_shift = tex_meta.w & 3u; // 0=15bpp, 1=8bpp, 2=4bpp
    uint page_x = tex_meta.x & 0xFFFFu;
    uint page_y = tex_meta.x >> 16;
    uint clut_x = tex_meta.y & 0xFFFFu;
    uint clut_y = tex_meta.y >> 16;

    // Apply exact PS1 Texture Window: (coord & ~mask) | (or & mask)
    uint tw_mask_x =  tex_meta.z        & 0xFFu;
    uint tw_mask_y = (tex_meta.z >> 8)  & 0xFFu;
    uint tw_or_x   = (tex_meta.z >> 16) & 0xFFu;
    uint tw_or_y   = (tex_meta.z >> 24) & 0xFFu;

    uint u = (uint(uv_i.x) & tw_mask_x) | tw_or_x;
    uint v = (uint(uv_i.y) & tw_mask_y) | tw_or_y;

    uint vy = (page_y + v) & 511u;

    if (depth_shift == 2u) {
        // 4bpp: 4 nibbles packed in one 16-bit VRAM word
        uint vx = (page_x + (u >> 2)) & 1023u;
        uint word = vram16.read(uint2(vx, vy)).r;
        uint idx = (word >> ((u & 3u) * 4u)) & 0xFu;
        return vram16.read(uint2((clut_x + idx) & 1023u, clut_y & 511u)).r;
    } else if (depth_shift == 1u) {
        // 8bpp: 2 bytes packed in one 16-bit VRAM word
        uint vx = (page_x + (u >> 1)) & 1023u;
        uint word = vram16.read(uint2(vx, vy)).r;
        uint idx = (word >> ((u & 1u) * 8u)) & 0xFFu;
        return vram16.read(uint2((clut_x + idx) & 1023u, clut_y & 511u)).r;
    } else {
        // 15bpp direct ABGR1555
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
    return decode_abgr1555(read_vram_texel_raw16(vram16, clamped, tex_meta));
}

static inline half rgb_luma(half3 c) {
    return dot(c, half3(0.299h, 0.587h, 0.114h));
}

static inline half color_dist(half4 a, half4 b) {
    // Transparent vs opaque always treated as maximal edge discontinuity
    if ((a.a < 0.1h) != (b.a < 0.1h)) return 10.0h;
    half3 d = abs(a.rgb - b.rgb);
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

// CLUT-aware 7-mode PS1 Texture Filter Engine
static inline half4 sample_psx_texture_filtered(
    texture2d<uint, access::read> vram16,
    float2 uv,
    uint2 uv_limits,
    uint4 tex_meta,
    uint filter_mode)
{
    int2 uv_min = int2(int(uv_limits.x & 0xFFFFu), int(uv_limits.y & 0xFFFFu));
    int2 uv_max = int2(int(uv_limits.x >> 16),     int(uv_limits.y >> 16));

    if (filter_mode == 0u) {
        // 0: Nearest (exact PS1 hardware)
        return sample_vram_point(vram16, int2(floor(uv)), uv_min, uv_max, tex_meta);
    }

    float2 tc = uv - 0.5f;
    int2 p0 = int2(floor(tc));
    half2 f = half2(fract(tc));

    if (filter_mode == 1u) {
        // 1: CLUT-aware Bilinear (transparency-safe)
        half4 c00 = sample_vram_point(vram16, p0 + int2(0, 0), uv_min, uv_max, tex_meta);
        half4 c10 = sample_vram_point(vram16, p0 + int2(1, 0), uv_min, uv_max, tex_meta);
        half4 c01 = sample_vram_point(vram16, p0 + int2(0, 1), uv_min, uv_max, tex_meta);
        half4 c11 = sample_vram_point(vram16, p0 + int2(1, 1), uv_min, uv_max, tex_meta);
        half4 top = blend_texels_safe(c00, c10, f.x);
        half4 bot = blend_texels_safe(c01, c11, f.x);
        return blend_texels_safe(top, bot, f.y);
    }

    if (filter_mode == 2u) {
        // 2: 3-Point retro bilinear
        half4 c00 = sample_vram_point(vram16, p0 + int2(0, 0), uv_min, uv_max, tex_meta);
        half4 c10 = sample_vram_point(vram16, p0 + int2(1, 0), uv_min, uv_max, tex_meta);
        half4 c01 = sample_vram_point(vram16, p0 + int2(0, 1), uv_min, uv_max, tex_meta);
        half4 c11 = sample_vram_point(vram16, p0 + int2(1, 1), uv_min, uv_max, tex_meta);
        if (f.x + f.y <= 1.0h) {
            if (c00.a < 0.1h || c10.a < 0.1h || c01.a < 0.1h) {
                return sample_vram_point(vram16, int2(floor(uv)), uv_min, uv_max, tex_meta);
            }
            half3 rgb = c00.rgb + f.x * (c10.rgb - c00.rgb) + f.y * (c01.rgb - c00.rgb);
            return half4(rgb, c00.a);
        } else {
            if (c11.a < 0.1h || c10.a < 0.1h || c01.a < 0.1h) {
                return sample_vram_point(vram16, int2(floor(uv)), uv_min, uv_max, tex_meta);
            }
            half3 rgb = c11.rgb + (1.0h - f.x) * (c01.rgb - c11.rgb) + (1.0h - f.y) * (c10.rgb - c11.rgb);
            return half4(rgb, c11.a);
        }
    }

    if (filter_mode == 3u) {
        // 3: Fast 5-tap SABR edge-directed filter (Lot 12-30 inspired Apple GPU friendly kernel)
        int2 pc = int2(floor(uv));
        half2 fc = half2(fract(uv)) - 0.5h;
        half4 C = sample_vram_point(vram16, pc,                uv_min, uv_max, tex_meta);
        if (C.a < 0.1h) return C;
        half4 L = sample_vram_point(vram16, pc + int2(-1,  0), uv_min, uv_max, tex_meta);
        half4 R = sample_vram_point(vram16, pc + int2( 1,  0), uv_min, uv_max, tex_meta);
        half4 T = sample_vram_point(vram16, pc + int2( 0, -1), uv_min, uv_max, tex_meta);
        half4 B = sample_vram_point(vram16, pc + int2( 0,  1), uv_min, uv_max, tex_meta);

        half4 H = (fc.x < 0.0h) ? L : R;
        half4 V = (fc.y < 0.0h) ? T : B;
        half dHV = color_dist(H, V);
        half dCH = color_dist(C, H);
        half dCV = color_dist(C, V);
        if (dHV < 0.35h && dHV < min(dCH, dCV) && H.a >= 0.1h && V.a >= 0.1h) {
            half edge = saturate((abs(fc.x) + abs(fc.y) - 0.5h) * 4.0h);
            return half4(mix(C.rgb, 0.5h * (H.rgb + V.rgb), edge), C.a);
        }
        return C;
    }

    if (filter_mode == 4u || filter_mode == 5u) {
        // 4: xBR / 5: xBRZ edge-interpolating 3x3 pixel-art scaler
        int2 pc = int2(floor(uv));
        half2 fc = half2(fract(uv));
        half4 E = sample_vram_point(vram16, pc,                uv_min, uv_max, tex_meta);
        if (E.a < 0.1h) return E;

        half4 A = sample_vram_point(vram16, pc + int2(-1, -1), uv_min, uv_max, tex_meta);
        half4 B = sample_vram_point(vram16, pc + int2( 0, -1), uv_min, uv_max, tex_meta);
        half4 C = sample_vram_point(vram16, pc + int2( 1, -1), uv_min, uv_max, tex_meta);
        half4 D = sample_vram_point(vram16, pc + int2(-1,  0), uv_min, uv_max, tex_meta);
        half4 F = sample_vram_point(vram16, pc + int2( 1,  0), uv_min, uv_max, tex_meta);
        half4 G = sample_vram_point(vram16, pc + int2(-1,  1), uv_min, uv_max, tex_meta);
        half4 H = sample_vram_point(vram16, pc + int2( 0,  1), uv_min, uv_max, tex_meta);
        half4 I = sample_vram_point(vram16, pc + int2( 1,  1), uv_min, uv_max, tex_meta);

        // Identify quadrant (TL, TR, BL, BR)
        bool right = (fc.x >= 0.5h);
        bool down  = (fc.y >= 0.5h);
        half4 nH = right ? F : D;
        half4 nV = down  ? H : B;
        half4 nD = right ? (down ? I : C) : (down ? G : A);
        half4 oH = right ? D : F;
        half4 oV = down  ? B : H;

        half dHV = color_dist(nH, nV);
        half dEH = color_dist(E, nH);
        half dEV = color_dist(E, nV);
        half sharp = (filter_mode == 5u) ? 6.0h : 3.5h; // xBRZ keeps sharper corners

        if (nH.a >= 0.1h && nV.a >= 0.1h && dHV < 0.45h &&
            color_dist(E, oH) + color_dist(E, oV) < color_dist(nH, nD) + color_dist(nV, nD) + 0.6h &&
            (dEH > 0.15h || dEV > 0.15h)) {
            half2 q = half2(right ? (fc.x - 0.5h) : (0.5h - fc.x),
                            down  ? (fc.y - 0.5h) : (0.5h - fc.y));
            half w = saturate((q.x + q.y - 0.5h) * sharp + 0.5h);
            half3 target = (dEH < dEV) ? nH.rgb : nV.rgb;
            return half4(mix(E.rgb, target, w), E.a);
        }
        return E;
    }

    // 6: JINC2 (windowed radial 4x4 Lanczos-like filter, transparency-safe)
    half3 sum_rgb = half3(0.0h);
    half sum_w = 0.0h;
    half center_a = sample_vram_point(vram16, int2(floor(uv)), uv_min, uv_max, tex_meta).a;
    if (center_a < 0.1h) return half4(0.0h);
    for (int j = -1; j <= 2; ++j) {
        for (int i = -1; i <= 2; ++i) {
            half4 s = sample_vram_point(vram16, p0 + int2(i, j), uv_min, uv_max, tex_meta);
            if (s.a < 0.1h) continue;
            float2 d = float2(float(i), float(j)) - float2(f);
            float r = length(d);
            float w = (r < 1e-4f) ? 1.0f : (r >= 2.0f ? 0.0f :
                (sin(3.14159265f * r) / (3.14159265f * r)) *
                (sin(1.57079632f * r) / (1.57079632f * r)));
            sum_rgb += s.rgb * half(w);
            sum_w += half(w);
        }
    }
    half3 final_rgb = (sum_w > 0.001h) ? saturate(sum_rgb / sum_w) : half3(0.0h);
    return half4(final_rgb, center_a);
}

// Common PS1 shading + optional dithering helper
static inline half4 evaluate_psx_source(
    PSXVertexOut in,
    constant PSXDrawUniforms& u,
    texture2d<uint, access::read> vram16,
    texture2d<half> hd_tex,
    texture2d<half> fb_tex,
    sampler linear_samp,
    thread bool& out_is_stp)
{
    half4 vcol = half4(in.color);
    uint tex_blend_mode = (in.tex_meta.w >> 2) & 3u; // 0=untextured, 1=raw, 2=modulate
    bool set_mask = ((in.tex_meta.w & (1u << 9)) != 0u);
    out_is_stp = false;

    half3 rgb = vcol.rgb;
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
                // Beetle rhi_tt sentinel: alpha < 0.05 = transparent punch-through
                if (hd.a < 0.05h) {
                    discard_fragment();
                }
                texel = half4(hd.rgb, (hd.a < 0.95h) ? 1.0h : 0.5h);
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
                texel = half4(fb.rgb, (fb.a >= 0.5h) ? 1.0h : 0.5h);
                used_hd = true;
            }
        }

        if (!used_hd) {
            bool is_vram_upload = ((in.tex_meta.w & (1u << 13)) != 0u);
            uint filter_mode = is_vram_upload ? 0u : uint(u.scale_params.w);
            texel = sample_psx_texture_filtered(vram16, uv, in.uv_limits, in.tex_meta, filter_mode);
            if (!is_vram_upload && texel.a < 0.1h) {
                discard_fragment();
            }
        }

        out_is_stp = (texel.a > 0.75h);
        mask_out = (set_mask || out_is_stp) ? 1.0h : 0.0h;

        if (tex_blend_mode == 2u) {
            // PS1 texture modulation: texel * vertex_color * 2.0 (0x80 = 1.0 identity)
            rgb = texel.rgb * vcol.rgb * 2.0h;
            if (u.extra_params.w < 0.5f) {
                rgb = saturate(rgb);
            }
        } else {
            // Raw texture
            rgb = texel.rgb;
        }
    }

    // Optional PS1 4x4 Bayer dithering (Native 1x or Internal Resolution)
    if (fc_dither && ((in.tex_meta.w & (1u << 7)) != 0u)) {
        uint dmode = uint(u.scale_params.z);
        if (dmode < 2u) {
            float2 pos = in.position.xy;
            if (dmode == 0u) {
                pos /= max(u.scale_params.xy, float2(1.0f));
            }
            uint2 dp = uint2(floor(pos)) & 3u;
            half d = kPSXDitherMatrix[dp.y * 4u + dp.x];
            rgb = saturate(rgb + d);
            // Quantize to 5-bit per channel like PS1 GPU when dithering is active
            rgb = floor(rgb * 31.0h + 0.5h) * (1.0h / 31.0h);
        }
    }

    return half4(rgb, mask_out);
}

// ============================================================================
// Fragment Shader 1: Early-Z / HSR Fast Path (Opaque, NO discard, NO fb-fetch)
// Used for all Lot-30 provably opaque untextured or opaque-classified draws!
// ============================================================================

[[early_fragment_tests]]
fragment half4 psx_frag_opaque_earlyz(
    PSXVertexOut in                       [[stage_in]],
    constant PSXDrawUniforms& u           [[buffer(1)]],
    texture2d<uint, access::read> vram16  [[texture(0)]],
    texture2d<half> hd_tex                [[texture(1)]],
    texture2d<half> fb_tex                [[texture(2)]],
    sampler linear_samp                   [[sampler(0)]])
{
    bool is_stp = false;
    // Guaranteed no discard_fragment() when fc_textured == false or opaque-verified
    half4 vcol = half4(in.color);
    uint tex_blend_mode = (in.tex_meta.w >> 2) & 3u;
    bool set_mask = ((in.tex_meta.w & (1u << 9)) != 0u);
    half3 rgb = vcol.rgb;
    half mask_out = set_mask ? 1.0h : 0.0h;

    if (fc_textured && tex_blend_mode != 0u) {
        float2 uv = (u.extra_params.z > 0.5f) ? in.uv : in.uv_nopersp;
        bool is_vram_upload = ((in.tex_meta.w & (1u << 13)) != 0u);
        uint filter_mode = is_vram_upload ? 0u : uint(u.scale_params.w);
        half4 texel = sample_psx_texture_filtered(vram16, uv, in.uv_limits, in.tex_meta, filter_mode);
        is_stp = (texel.a > 0.75h);
        mask_out = (set_mask || is_stp) ? 1.0h : 0.0h;
        if (tex_blend_mode == 2u) {
            rgb = texel.rgb * vcol.rgb * 2.0h;
            if (u.extra_params.w < 0.5f) {
                rgb = saturate(rgb);
            }
        } else {
            rgb = texel.rgb;
        }
    }

    if (fc_dither && ((in.tex_meta.w & (1u << 7)) != 0u)) {
        uint dmode = uint(u.scale_params.z);
        if (dmode < 2u) {
            float2 pos = in.position.xy;
            if (dmode == 0u) pos /= max(u.scale_params.xy, float2(1.0f));
            uint2 dp = uint2(floor(pos)) & 3u;
            rgb = floor(saturate(rgb + kPSXDitherMatrix[dp.y * 4u + dp.x]) * 31.0h + 0.5h) * (1.0h / 31.0h);
        }
    }
    return half4(rgb, mask_out);
}

// ============================================================================
// Fragment Shader 2: Opaque Punch-Through / HD Fast Path (NO [[color(0)]]!)
// Avoids Apple Silicon TBDR framebuffer-fetch serialization when neither
// Mask Bit evaluation nor Semi-Transparency blending is active!
// ============================================================================

fragment half4 psx_frag_punchthrough(
    PSXVertexOut in                       [[stage_in]],
    constant PSXDrawUniforms& u           [[buffer(1)]],
    texture2d<uint, access::read> vram16  [[texture(0)]],
    texture2d<half> hd_tex                [[texture(1)]],
    texture2d<half> fb_tex                [[texture(2)]],
    sampler linear_samp                   [[sampler(0)]])
{
    bool texel_stp = false;
    return evaluate_psx_source(in, u, vram16, hd_tex, fb_tex, linear_samp, texel_stp);
}

// ============================================================================
// Fragment Shader 3: Full PS1 Hardware Programmable Blending on Apple Silicon
// Single-pass exact Mask Bit test + Per-Texel STP 4-mode Semi-Transparency +
// Punch-through transparency + HD Texture replacement + Framebuffer Feedback!
// ============================================================================

fragment half4 psx_frag_programmable(
    PSXVertexOut in                       [[stage_in]],
    half4 dst                             [[color(0)]],
    constant PSXDrawUniforms& u           [[buffer(1)]],
    texture2d<uint, access::read> vram16  [[texture(0)]],
    texture2d<half> hd_tex                [[texture(1)]],
    texture2d<half> fb_tex                [[texture(2)]],
    sampler linear_samp                   [[sampler(0)]])
{
    // 1. PS1 Mask Bit Evaluation (GP0 E6h bit 1): reject write if destination mask bit == 1
    if (fc_mask_test && ((in.tex_meta.w & (1u << 8)) != 0u)) {
        if (dst.a >= 0.5h) {
            discard_fragment();
        }
    }

    // 2. Evaluate source color, punch-through discard, HD texture, dithering, and texel STP bit
    bool texel_stp = false;
    half4 src = evaluate_psx_source(in, u, vram16, hd_tex, fb_tex, linear_samp, texel_stp);

    // 3. PS1 Semi-Transparency (untextured semi-trans always blends; textured blends ONLY if texel STP == 1!)
    if (fc_semi_trans) {
        uint st_mode = (in.tex_meta.w >> 4) & 7u; // 0=opaque, 1=avg, 2=add, 3=sub, 4=add/4
        uint tex_blend_mode = (in.tex_meta.w >> 2) & 3u;
        bool apply_blend = (st_mode != 0u) && ((tex_blend_mode == 0u) || texel_stp);
        if (apply_blend) {
            half3 B = dst.rgb;
            half3 F = src.rgb;
            if (st_mode == 1u) {
                src.rgb = 0.5h * B + 0.5h * F;
            } else if (st_mode == 2u) {
                src.rgb = (u.extra_params.w > 0.5f) ? (B + F) : saturate(B + F);
            } else if (st_mode == 3u) {
                src.rgb = max(B - F, half3(0.0h));
            } else if (st_mode == 4u) {
                src.rgb = (u.extra_params.w > 0.5f) ? (B + 0.25h * F) : saturate(B + 0.25h * F);
            }
        }
    }

    return src;
}

// ============================================================================
// Compute Kernel 1: Resolve High-Res MetalVramSurface rect -> 1024x512 R16Uint
// Used ONLY on GPU->CPU readbacks or 1x palette feedback (dirty rect only!)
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
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    half4 c = hi_res.sample(s, uv);

    uint r = uint(clamp(round(c.r * 31.0h), 0.0h, 31.0h));
    uint g = uint(clamp(round(c.g * 31.0h), 0.0h, 31.0h));
    uint b = uint(clamp(round(c.b * 31.0h), 0.0h, 31.0h));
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
// Handles Bob/Weave deinterlacing, MDEC 24bpp YUV chroma smoothing,
// and lightweight local adaptive smoothing (zero full-VRAM mipmap rebuild!)
// ============================================================================

static inline half3 read_vram_24bpp(texture2d<uint, access::read> vram16, uint disp_x, uint y, uint x_px) {
    // PS1 24bpp packs 2 RGB pixels into 3 consecutive 16-bit VRAM words (6 bytes)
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
        // Bob deinterlacing: sample matching parity field scanline and vertically blend
        float field_y = floor(vram_y * 0.5f) * 2.0f + (field_odd ? 1.0f : 0.0f);
        vram_y = clamp(field_y, float(p.src_rect.y), float(p.src_rect.y + p.src_rect.w - 1u));
    }

    half3 rgb;
    if (is_24bpp) {
        uint px = uint(clamp(norm.x * float(p.src_rect.z), 0.0f, float(p.src_rect.z - 1u)));
        uint py = uint(vram_y) & 511u;
        rgb = read_vram_24bpp(vram16, p.src_rect.x, py, px);
        if (mdec_yuv && px > 0u && px + 1u < p.src_rect.z) {
            // MDEC 4:2:0 chroma deblocking filter (smooths Cb/Cr horizontally without blurring luma)
            half3 l = read_vram_24bpp(vram16, p.src_rect.x, py, px - 1u);
            half3 r = read_vram_24bpp(vram16, p.src_rect.x, py, px + 1u);
            half y_c = dot(rgb, half3(0.299h, 0.587h, 0.114h));
            half3 avg = 0.25h * l + 0.5h * rgb + 0.25h * r;
            half y_avg = dot(avg, half3(0.299h, 0.587h, 0.114h));
            rgb = saturate(avg + (y_c - y_avg));
        }
    } else if (has_hi_res) {
        float2 uv = (float2(vram_x, vram_y) - p.surface_rect.xy) / max(p.surface_rect.zw, float2(1.0f));
        constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
        rgb = hi_res.sample(s, uv).rgb;

        if (adaptive_sm && out_w >= 640u) {
            // Local edge-preserving adaptive smoothing (replaces full-VRAM mipmap rebuild!)
            float2 step = 1.0f / float2(hi_res.get_width(), hi_res.get_height());
            half3 cL = hi_res.sample(s, uv + float2(-step.x, 0.0f)).rgb;
            half3 cR = hi_res.sample(s, uv + float2( step.x, 0.0f)).rgb;
            half3 cT = hi_res.sample(s, uv + float2(0.0f, -step.y)).rgb;
            half3 cB = hi_res.sample(s, uv + float2(0.0f,  step.y)).rgb;
            half lC = rgb_luma(rgb);
            half contrast = max(max(abs(rgb_luma(cL) - lC), abs(rgb_luma(cR) - lC)),
                                max(abs(rgb_luma(cT) - lC), abs(rgb_luma(cB) - lC)));
            // Smooth mild stair-stepping while preserving sharp UI/text edges
            half w = smoothstep(0.04h, 0.18h, contrast) * (1.0h - smoothstep(0.35h, 0.65h, contrast)) * 0.35h;
            rgb = mix(rgb, 0.25h * (cL + cR + cT + cB), w);
        }
    } else {
        uint raw16 = vram16.read(uint2(uint(vram_x) & 1023u, uint(vram_y) & 511u)).r;
        rgb = decode_abgr1555(raw16).rgb;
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
