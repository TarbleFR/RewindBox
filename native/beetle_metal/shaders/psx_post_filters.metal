// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Precompiled Metal 3.0 Post-Processing, Anti-Aliasing (SMAA MIT / FXAA),
// Upscaling (AMD FidelityFX FSR 1 MIT / CAS / Anime4K / CRT), Bloom,
// Full Color Grading, and HDR/EDR Presentation Shaders for BeetleMetalCore.

#include <metal_stdlib>
#include "psx_shader_common.h"

using namespace metal;

constant uchar fc_pre_ss_mode  [[function_constant(PSX_PRE_FC_SS_MODE)]];
constant bool  fc_pre_adaptive [[function_constant(PSX_PRE_FC_ADAPTIVE)]];
constant bool  fc_pre_hdr      [[function_constant(PSX_PRE_FC_HDR)]];

struct QuadOut {
    float4 position [[position]];
    float2 uv;
    float2 uv_unit;
};

// Fullscreen triangle (zero vertex buffer needed!)
vertex QuadOut psx_quad_vert(uint vid [[vertex_id]]) {
    float2 pos[3] = { float2(-1.0f, -1.0f), float2(3.0f, -1.0f), float2(-1.0f, 3.0f) };
    float2 uv[3]  = { float2( 0.0f,  1.0f), float2(2.0f,  1.0f), float2( 0.0f, -1.0f) };
    QuadOut out;
    out.position = float4(pos[vid], 0.0f, 1.0f);
    out.uv = uv[vid];
    out.uv_unit = uv[vid];
    return out;
}

// Aspect-correct presentation quad (viewport_rect = normalized x, y, w, h;
// src_uv_rect = normalized active display sub-rect in source texture)
vertex QuadOut psx_present_vert(
    uint vid [[vertex_id]],
    constant PSXPostUniforms& u [[buffer(0)]])
{
    float2 corners[4] = {
        float2(0.0f, 0.0f), float2(1.0f, 0.0f),
        float2(0.0f, 1.0f), float2(1.0f, 1.0f)
    };
    float2 c = corners[vid & 3u];
    float2 p = u.viewport_rect.xy + c * u.viewport_rect.zw;
    QuadOut out;
    out.position = float4(p.x * 2.0f - 1.0f, 1.0f - p.y * 2.0f, 0.0f, 1.0f);
    out.uv = u.src_uv_rect.xy + c * u.src_uv_rect.zw;
    out.uv_unit = c;
    return out;
}

static inline half luma_bt709(half3 c) {
    return dot(c, half3(0.2126h, 0.7152h, 0.0722h));
}

static inline half3 srgb_to_linear(half3 c) {
    return pow(max(c, half3(0.0h)), half3(2.2h));
}

// Fast 3-FMA cubic sRGB->linear approximation (matches IEC 61966-2-1 to < 0.001 on [0..1])
// for SMAA edge detection, eliminating 6x inlined pow() calls in psx_smaa_edge_frag while
// preserving exact pow() in srgb_to_linear() for HDR/EDR presentation output.
static inline half3 srgb_to_linear_01(half3 c) {
    half3 x = max(c, half3(0.0h));
    return x * (x * (x * 0.305306h + 0.682171h) + 0.012523h);
}

// ============================================================================
// 1. AMD FidelityFX FSR 1 (MIT Algorithm) — EASU + RCAS
// ============================================================================

static inline void fsr1_tap(
    thread half3& aC,
    thread half& aW,
    float2 off,
    float2 dir,
    float2 len,
    float lob,
    float clp,
    half3 c)
{
    float2 v;
    v.x = (off.x * dir.x) + (off.y * dir.y);
    v.y = (off.x * (-dir.y)) + (off.y * dir.x);
    v *= len;
    float d2 = min(dot(v, v), clp);
    // AMD FSR 1 fast Lanczos2 approximation
    float wB = 0.4f * d2 - 1.0f;
    float wA = lob * d2 - 1.0f;
    wB *= wB;
    wA *= wA;
    wB = 1.5625f * wB - 0.5625f;
    float w = wB * wA;
    aC += c * half(w);
    aW += half(w);
}

static inline void fsr1_dir_accum(
    thread float2& dir,
    thread float& len,
    float2 f,
    float w,
    half lA, half lB, half lC, half lD, half lE)
{
    float dc = abs(float(lD) - float(lC));
    float cb = abs(float(lC) - float(lB));
    float lenX = max(dc, cb);
    float dirX = float(lD) - float(lB);
    dir.x += dirX * w;
    lenX = clamp(abs(dirX) / max(lenX, 1e-5f), 0.0f, 1.0f);
    lenX *= lenX;
    len += lenX * w;

    float ec = abs(float(lE) - float(lC));
    float ca = abs(float(lC) - float(lA));
    float lenY = max(ec, ca);
    float dirY = float(lE) - float(lA);
    dir.y += dirY * w;
    lenY = clamp(abs(dirY) / max(lenY, 1e-5f), 0.0f, 1.0f);
    lenY *= lenY;
    len += lenY * w;
    (void)f;
}

fragment half4 psx_fsr1_easu_frag(
    QuadOut in                  [[stage_in]],
    texture2d<half> src         [[texture(0)]],
    constant PSXPostUniforms& u [[buffer(0)]])
{
    constexpr sampler nearest_s(coord::normalized, filter::nearest, address::clamp_to_edge);
    float2 pp = in.uv * u.src_size.xy - 0.5f;
    float2 fp = floor(pp);
    float2 f  = pp - fp;
    float2 inv = u.src_size.zw;
    float2 p0 = (fp + 0.5f) * inv;

    // 12-tap EASU neighborhood:
    //     b c
    //   e f g h
    //   i j k l
    //     n o
    half3 b = src.sample(nearest_s, p0 + float2( 0.0f, -1.0f) * inv).rgb;
    half3 c = src.sample(nearest_s, p0 + float2( 1.0f, -1.0f) * inv).rgb;
    half3 e = src.sample(nearest_s, p0 + float2(-1.0f,  0.0f) * inv).rgb;
    half3 F = src.sample(nearest_s, p0 + float2( 0.0f,  0.0f) * inv).rgb;
    half3 g = src.sample(nearest_s, p0 + float2( 1.0f,  0.0f) * inv).rgb;
    half3 h = src.sample(nearest_s, p0 + float2( 2.0f,  0.0f) * inv).rgb;
    half3 i = src.sample(nearest_s, p0 + float2(-1.0f,  1.0f) * inv).rgb;
    half3 j = src.sample(nearest_s, p0 + float2( 0.0f,  1.0f) * inv).rgb;
    half3 k = src.sample(nearest_s, p0 + float2( 1.0f,  1.0f) * inv).rgb;
    half3 l = src.sample(nearest_s, p0 + float2( 2.0f,  1.0f) * inv).rgb;
    half3 n = src.sample(nearest_s, p0 + float2( 0.0f,  2.0f) * inv).rgb;
    half3 o = src.sample(nearest_s, p0 + float2( 1.0f,  2.0f) * inv).rgb;

    half lb = luma_bt709(b), lc = luma_bt709(c), le = luma_bt709(e), lf = luma_bt709(F);
    half lg = luma_bt709(g), lh = luma_bt709(h), li = luma_bt709(i), lj = luma_bt709(j);
    half lk = luma_bt709(k), ll = luma_bt709(l), ln = luma_bt709(n), lo = luma_bt709(o);

    float2 dir = float2(0.0f);
    float len = 0.0f;
    fsr1_dir_accum(dir, len, f, (1.0f - f.x) * (1.0f - f.y), lb, le, lf, lg, lj);
    fsr1_dir_accum(dir, len, f, f.x * (1.0f - f.y),          lc, lf, lg, lh, lk);
    fsr1_dir_accum(dir, len, f, (1.0f - f.x) * f.y,          lf, li, lj, lk, ln);
    fsr1_dir_accum(dir, len, f, f.x * f.y,                   lg, lj, lk, ll, lo);

    float dirR = dot(dir, dir);
    if (dirR < (1.0f / 32768.0f)) {
        dir = float2(1.0f, 0.0f);
    } else {
        dir *= rsqrt(dirR);
    }

    len = len * 0.5f;
    len *= len;
    float stretch = (dir.x * dir.x + dir.y * dir.y) / max(abs(dir.x), abs(dir.y));
    float2 len2 = float2(1.0f + (stretch - 1.0f) * len, 1.0f - 0.5f * len);
    float lob = 0.5f + ((1.0f / 4.0f - 0.04f) - 0.5f) * len;
    float clp = 1.0f / lob;

    half3 min4 = min(min(F, g), min(j, k));
    half3 max4 = max(max(F, g), max(j, k));

    half3 aC = half3(0.0h);
    half  aW = 0.0h;
    fsr1_tap(aC, aW, float2( 0.0f, -1.0f) - f, dir, len2, lob, clp, b);
    fsr1_tap(aC, aW, float2( 1.0f, -1.0f) - f, dir, len2, lob, clp, c);
    fsr1_tap(aC, aW, float2(-1.0f,  0.0f) - f, dir, len2, lob, clp, e);
    fsr1_tap(aC, aW, float2( 0.0f,  0.0f) - f, dir, len2, lob, clp, F);
    fsr1_tap(aC, aW, float2( 1.0f,  0.0f) - f, dir, len2, lob, clp, g);
    fsr1_tap(aC, aW, float2( 2.0f,  0.0f) - f, dir, len2, lob, clp, h);
    fsr1_tap(aC, aW, float2(-1.0f,  1.0f) - f, dir, len2, lob, clp, i);
    fsr1_tap(aC, aW, float2( 0.0f,  1.0f) - f, dir, len2, lob, clp, j);
    fsr1_tap(aC, aW, float2( 1.0f,  1.0f) - f, dir, len2, lob, clp, k);
    fsr1_tap(aC, aW, float2( 2.0f,  1.0f) - f, dir, len2, lob, clp, l);
    fsr1_tap(aC, aW, float2( 0.0f,  2.0f) - f, dir, len2, lob, clp, n);
    fsr1_tap(aC, aW, float2( 1.0f,  2.0f) - f, dir, len2, lob, clp, o);

    half3 pix = clamp(aC / max(aW, 1e-4h), min4, max4);
    return half4(pix, 1.0h);
}

// AMD FSR 1 RCAS & Standalone CAS Sharpening
fragment half4 psx_rcas_cas_frag(
    QuadOut in                  [[stage_in]],
    texture2d<half> src         [[texture(0)]],
    constant PSXPostUniforms& u [[buffer(0)]])
{
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    float2 inv = u.src_size.zw;
    half3 e = src.sample(s, in.uv).rgb;
    half3 b = src.sample(s, in.uv + float2( 0.0f, -inv.y)).rgb;
    half3 d = src.sample(s, in.uv + float2(-inv.x,  0.0f)).rgb;
    half3 f = src.sample(s, in.uv + float2( inv.x,  0.0f)).rgb;
    half3 h = src.sample(s, in.uv + float2( 0.0f,  inv.y)).rgb;

    half bL = luma_bt709(b), dL = luma_bt709(d), eL = luma_bt709(e), fL = luma_bt709(f), hL = luma_bt709(h);
    half nz = 0.25h * (bL + dL + fL + hL) - eL;
    half range = max(max(max(bL, dL), max(fL, hL)), eL) - min(min(min(bL, dL), min(fL, hL)), eL);
    nz = saturate(abs(nz) / max(range, 1e-4h));
    nz = -0.5h * nz + 1.0h;

    half3 mn4 = min(min(b, d), min(f, h));
    half3 mx4 = max(max(b, d), max(f, h));
    half3 hitMin = min(mn4, e) / max(4.0h * mx4, half3(1e-4h));
    half3 hitMax = (1.0h - max(mx4, e)) / max(4.0h * mn4 - 4.0h, half3(-1e-4h));
    half3 lobeRGB = max(-hitMin, hitMax);
    half sharp = clamp(half(u.grade_b.w), 0.0h, 1.0h);
    half lobe = max(-0.1875h, min(max(lobeRGB.r, max(lobeRGB.g, lobeRGB.b)), 0.0h)) * (sharp * nz);
    half3 out_rgb = (lobe * (b + d + f + h) + e) / (4.0h * lobe + 1.0h);
    return half4(max(out_rgb, half3(0.0h)), 1.0h);
}

// ============================================================================
// 2. FXAA 3.11 (Quality Luma Anti-Aliasing)
// ============================================================================

fragment half4 psx_fxaa_frag(
    QuadOut in                  [[stage_in]],
    texture2d<half> src         [[texture(0)]],
    constant PSXPostUniforms& u [[buffer(0)]])
{
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    float2 inv = u.src_size.zw;

    half3 rgbM  = src.sample(s, in.uv).rgb;
    half3 rgbNW = src.sample(s, in.uv + float2(-inv.x, -inv.y)).rgb;
    half3 rgbNE = src.sample(s, in.uv + float2( inv.x, -inv.y)).rgb;
    half3 rgbSW = src.sample(s, in.uv + float2(-inv.x,  inv.y)).rgb;
    half3 rgbSE = src.sample(s, in.uv + float2( inv.x,  inv.y)).rgb;

    half lM  = luma_bt709(rgbM);
    half lNW = luma_bt709(rgbNW);
    half lNE = luma_bt709(rgbNE);
    half lSW = luma_bt709(rgbSW);
    half lSE = luma_bt709(rgbSE);

    half lMin = min(lM, min(min(lNW, lNE), min(lSW, lSE)));
    half lMax = max(lM, max(max(lNW, lNE), max(lSW, lSE)));
    half range = lMax - lMin;
    if (range < max(0.0312h, lMax * 0.125h)) {
        return half4(rgbM, 1.0h);
    }

    float2 dir;
    dir.x = -((float(lNW) + float(lNE)) - (float(lSW) + float(lSE)));
    dir.y =  ((float(lNW) + float(lSW)) - (float(lNE) + float(lSE)));

    float dirReduce = max((float(lNW + lNE + lSW + lSE)) * 0.03125f, 1.0f / 128.0f);
    float rcpDirMin = 1.0f / (min(abs(dir.x), abs(dir.y)) + dirReduce);
    dir = clamp(dir * rcpDirMin, float2(-8.0f), float2(8.0f)) * inv;

    half3 rgbA = 0.5h * (
        src.sample(s, in.uv + dir * (1.0f / 3.0f - 0.5f)).rgb +
        src.sample(s, in.uv + dir * (2.0f / 3.0f - 0.5f)).rgb);
    half3 rgbB = rgbA * 0.5h + 0.25h * (
        src.sample(s, in.uv + dir * -0.5f).rgb +
        src.sample(s, in.uv + dir *  0.5f).rgb);

    half lB = luma_bt709(rgbB);
    half3 final_rgb = (lB < lMin || lB > lMax) ? rgbA : rgbB;
    return half4(final_rgb, 1.0h);
}

// ============================================================================
// 3. Anime4K (Fast Line Restoration & Edge-Preserving Upscale)
// ============================================================================

fragment half4 psx_anime4k_frag(
    QuadOut in                  [[stage_in]],
    texture2d<half> src         [[texture(0)]],
    constant PSXPostUniforms& u [[buffer(0)]])
{
    // Pass B runs 1:1 on viewport-sized pingTex_: integer read() + 2x2 quad_shuffle_xor shares
    // BOTH the 5-tap cross AND 3 of 4 Sobel diagonal corners across the 2x2 quad (1 outer corner
    // read vs 4, 4 luma dot products vs 8), with instant whole-SIMD exit on flat/dark tiles.
    int2 max_p = int2(int(src.get_width()) - 1, int(src.get_height()) - 1);
    int2 p = clamp(int2(in.position.xy), int2(0), max_p);

    bool odd_x = ((uint(in.position.x) & 1u) != 0u);
    bool odd_y = ((uint(in.position.y) & 1u) != 0u);
    uint xm = uint(max(p.x - 1, 0));
    uint xp = uint(min(p.x + 1, max_p.x));
    uint ym = uint(max(p.y - 1, 0));
    uint yp = uint(min(p.y + 1, max_p.y));

    // Issue all 3 texture reads back-to-back before quad_shuffle_xor to maximize memory-level parallelism
    half4 c4    = src.read(uint2(p));
    half3 ext_h = src.read(uint2(odd_x ? xp : xm, uint(p.y))).rgb;
    half3 ext_v = src.read(uint2(uint(p.x), odd_y ? yp : ym)).rgb;

    half3 qx = quad_shuffle_xor(c4, ushort(1)).rgb;
    half3 qy = quad_shuffle_xor(c4, ushort(2)).rgb;
    half3 c  = c4.rgb;
    half3 l = odd_x ? qx    : ext_h;
    half3 r = odd_x ? ext_h : qx;
    half3 t = odd_y ? qy    : ext_v;
    half3 b = odd_y ? ext_v : qy;

    // Exact 5-tap cross bounds: when min_n == max_n, clamp(sharpened, min_n, max_n) == min_n == c
    // and mix(c, c, line_w) == c for EVERY gradient, skipping all Sobel work.
    half3 min_n = min(min(min(t, b), min(l, r)), c);
    half3 max_n = max(max(max(t, b), max(l, r)), c);
    bool flat_cross = all((max_n - min_n) <= 1e-4h);

    half3 avg_n = 0.25h * (t + b + l + r);
    half strength = clamp(half(u.grade_b.w), 0.15h, 1.0h);
    half3 sharpened = flat_cross ? c : clamp(c + (c - avg_n) * (strength * 1.15h), min_n, max_n);

    // If sharpened already equals min_n, mix(sharpened, min_n, line_w) == sharpened identically.
    bool need_sobel = !flat_cross && !all((sharpened - min_n) <= 1e-4h);
    if (simd_all(!need_sobel)) {
        return half4(sharpened, 1.0h);
    }

    // Uniform across all 4 lanes of every 2x2 quad: share center + external lumas via quad_shuffle_xor
    // so each active Sobel lane already has 3 of 4 diagonal corners + all 4 cardinal lumas!
    half l_c    = luma_bt709(c);
    half l_eh   = luma_bt709(ext_h);
    half l_ev   = luma_bt709(ext_v);
    half l_qx   = quad_shuffle_xor(l_c,  ushort(1));
    half l_qy   = quad_shuffle_xor(l_c,  ushort(2));
    half l_qxy  = quad_shuffle_xor(l_c,  ushort(3));
    half l_eh_y = quad_shuffle_xor(l_eh, ushort(2));
    half l_ev_x = quad_shuffle_xor(l_ev, ushort(1));

    if (!need_sobel) {
        return half4(sharpened, 1.0h);
    }

    // Active bright-side edge pixels only: 1 outer diagonal read (vs 4) + 1 luma dot product (vs 8)
    half l_outer = luma_bt709(src.read(uint2(odd_x ? xp : xm, odd_y ? yp : ym)).rgb);
    half l_l = odd_x ? l_qx : l_eh;
    half l_r = odd_x ? l_eh : l_qx;
    half l_t = odd_y ? l_qy : l_ev;
    half l_b = odd_y ? l_ev : l_qy;

    half l_tl = odd_x ? (odd_y ? l_qxy   : l_ev_x) : (odd_y ? l_eh_y  : l_outer);
    half l_tr = odd_x ? (odd_y ? l_eh_y  : l_outer) : (odd_y ? l_qxy   : l_ev_x);
    half l_bl = odd_x ? (odd_y ? l_ev_x  : l_qxy)  : (odd_y ? l_outer : l_eh_y);
    half l_br = odd_x ? (odd_y ? l_outer : l_eh_y) : (odd_y ? l_ev_x  : l_qxy);

    half gx = (l_tr - l_tl) + 2.0h * (l_r - l_l) + (l_br - l_bl);
    half gy = (l_bl - l_tl) + 2.0h * (l_b - l_t) + (l_br - l_tr);
    half grad2 = gx * gx + gy * gy;
    // smoothstep(0.18h, 0.55h, grad) is exact 0.0h whenever grad <= 0.18h (grad^2 <= 0.0324h)
    if (grad2 <= 0.0324h) {
        return half4(sharpened, 1.0h);
    }

    half line_w = smoothstep(0.18h, 0.55h, sqrt(grad2)) * (0.28h * strength);
    half3 out_rgb = mix(sharpened, min_n, line_w);
    return half4(out_rgb, 1.0h);
}

// ============================================================================
// 4. CRT Retro Filter (Scanlines + Aperture Grille + Subtle Curvature)
// ============================================================================

fragment half4 psx_crt_frag(
    QuadOut in                  [[stage_in]],
    texture2d<half> src         [[texture(0)]],
    constant PSXPostUniforms& u [[buffer(0)]])
{
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    float2 centered = in.uv * 2.0f - 1.0f;
    float2 offset = centered.yx * 0.22f;
    float2 curved = centered + centered * (offset * offset) * 0.35f;
    float2 uv = curved * 0.5f + 0.5f;

    if (uv.x < 0.0f || uv.x > 1.0f || uv.y < 0.0f || uv.y > 1.0f) {
        return half4(0.0h, 0.0h, 0.0h, 1.0h);
    }

    half3 rgb = src.sample(s, uv).rgb;

    // 240p-style scanline modulation
    float scan_lines = min(u.src_size.y, 480.0f);
    float scan_phase = sin(uv.y * scan_lines * 3.14159265f);
    half scan_mask = half(0.84f + 0.16f * (scan_phase * scan_phase));

    // Subtle RGB phosphor aperture grille
    uint px = uint(in.position.x) % 3u;
    half3 grille = (px == 0u) ? half3(1.06h, 0.96h, 0.96h) :
                   (px == 1u) ? half3(0.96h, 1.06h, 0.96h) :
                                half3(0.96h, 0.96h, 1.06h);

    rgb = saturate(rgb * scan_mask * grille * 1.08h);
    return half4(rgb, 1.0h);
}

// ============================================================================
// 5. 3-Pass SMAA (MIT AreaTex 160x560 RG8Unorm + SearchTex 64x16 R8Unorm)
// Supports Low/Medium/High/Ultra, Pixel-Art preserve, Adaptive threshold,
// Linear space, and adjustable edge threshold.
// ============================================================================

// Quad-packed lockstep SMAA edge detection:
// Each 2x2 quad needs 4 external L/T pixels (L00, L01, T10, T00), 4 external R/B pixels
// (B11, B01, R10, R11), and only 4 external LL/TT pixels (LL00, LL01, TT10, TT00 — the other 4
// are ALREADY in registers from ext4 L00/L01/T00/T10!). Packing each 4-pixel boundary into ONE
// 100%-utilized 32-lane read() eliminates all 4 half-masked (16/32) divergent texture ops and
// cuts total texture issue ops from 3->2 on flat tiles and 7->4 on dense edge tiles, while
// specializing kLinearSpace=false strips all 6 runtime sRGB->linear branches in the default path.
static inline half4 smaa_edge_impl(
    QuadOut in,
    texture2d<half> src,
    constant PSXPostUniforms& u,
    bool kLinearSpace)
{
    int2 max_p = int2(int(src.get_width()) - 1, int(src.get_height()) - 1);
    int2 p = clamp(int2(in.position.xy), int2(0), max_p);
    bool odd_x = ((uint(in.position.x) & 1u) != 0u);
    bool odd_y = ((uint(in.position.y) & 1u) != 0u);
    int x0 = p.x & ~1;
    int y0 = p.y & ~1;
    int x1 = min(x0 + 1, max_p.x);
    int y1 = min(y0 + 1, max_p.y);

    // Wave 1 (2 lockstep 32-lane reads): center cC + quad-packed L00/L01/T10/T00
    uint2 ext_lt_pos = odd_x
        ? uint2(uint(odd_y ? x0 : x1), uint(max(y0 - 1, 0)))
        : uint2(uint(max(x0 - 1, 0)),  uint(odd_y ? y1 : y0));
    half3 cC   = src.read(uint2(p)).rgb;
    half3 ext4 = src.read(ext_lt_pos).rgb;
    if (kLinearSpace) {
        cC   = srgb_to_linear_01(cC);
        ext4 = srgb_to_linear_01(ext4);
    }

    half4 cC4   = half4(cC, 0.0h);
    half4 ext4_4 = half4(ext4, 0.0h);
    half3 qx = quad_shuffle_xor(cC4, ushort(1)).rgb;
    half3 qy = quad_shuffle_xor(cC4, ushort(2)).rgb;
    half3 ext4_qxy = quad_shuffle_xor(ext4_4, ushort(3)).rgb;

    half3 cL = odd_x ? qx : ext4;
    half3 cT = odd_y ? qy : (odd_x ? ext4 : ext4_qxy);

    half dL = max(max(abs(cC.r - cL.r), abs(cC.g - cL.g)), abs(cC.b - cL.b));
    half dT = max(max(abs(cC.r - cT.r), abs(cC.g - cT.g)), abs(cC.b - cT.b));

    bool pixel_art = ((u.flags.y & 1u) != 0u);
    bool adaptive  = ((u.flags.y & 2u) != 0u);
    half thresh = half(u.smaa_params.x);
    half min_thresh = adaptive ? (thresh * 0.75h) : thresh;

    // Exact whole-SIMD 2-op early-out on flat/non-edge tiles (all modes, including adaptive & pixel-art)
    bool cand = (dL >= min_thresh || dT >= min_thresh);
    if (simd_all(!cand)) {
        return half4(0.0h);
    }

    // Wave 2 (1 lockstep 32-lane read): quad-packed B11/B01/R10/R11
    uint2 ext_rb_pos = odd_x
        ? uint2(uint(min(x0 + 2, max_p.x)), uint(odd_y ? y1 : y0))
        : uint2(uint(odd_y ? x0 : x1),      uint(min(y0 + 2, max_p.y)));
    half3 ext4_rb = src.read(ext_rb_pos).rgb;
    if (kLinearSpace) {
        ext4_rb = srgb_to_linear_01(ext4_rb);
    }
    half3 ext4_rb_qxy = quad_shuffle_xor(half4(ext4_rb, 0.0h), ushort(3)).rgb;
    half3 cR = odd_x ? ext4_rb : qx;
    half3 cB = odd_y ? (odd_x ? ext4_rb_qxy : ext4_rb) : qy;

    half dR = max(max(abs(cC.r - cR.r), abs(cC.g - cR.g)), abs(cC.b - cR.b));
    half dB = max(max(abs(cC.r - cB.r), abs(cC.g - cB.g)), abs(cC.b - cB.b));

    if (adaptive) {
        half local_avg = 0.25h * (dL + dT + dR + dB);
        thresh = max(thresh * 0.75h, min(thresh * 1.5h, local_avg * 0.55h + thresh * 0.5h));
    }

    half2 edges = cand ? step(half2(thresh), half2(dL, dT)) : half2(0.0h);
    if (pixel_art && dL > 0.35h && dR > 0.35h && dT > 0.35h && dB > 0.35h) {
        edges = half2(0.0h);
    }
    bool has_edge = (edges.x != 0.0h || edges.y != 0.0h);
    if (simd_all(!has_edge)) {
        return half4(0.0h);
    }

    // Wave 3 (1 lockstep 32-lane read): quad-packed LL00/LL01/TT10/TT00 + quad_shuffle reuse of ext4
    uint2 ext_lltt_pos = odd_x
        ? uint2(uint(odd_y ? x0 : x1), uint(max(y0 - 2, 0)))
        : uint2(uint(max(x0 - 2, 0)),  uint(odd_y ? y1 : y0));
    half3 ext4_lltt = src.read(ext_lltt_pos).rgb;
    if (kLinearSpace) {
        ext4_lltt = srgb_to_linear_01(ext4_lltt);
    }
    half3 ext4_qx       = quad_shuffle_xor(ext4_4, ushort(1)).rgb;
    half3 ext4_qy       = quad_shuffle_xor(ext4_4, ushort(2)).rgb;
    half3 ext4_lltt_qxy = quad_shuffle_xor(half4(ext4_lltt, 0.0h), ushort(3)).rgb;

    if (!has_edge) {
        return half4(0.0h);
    }

    half3 cLL = odd_x ? ext4_qx : ext4_lltt;
    half3 cTT = odd_y ? (odd_x ? ext4_qy : ext4_qx) : (odd_x ? ext4_lltt : ext4_lltt_qxy);
    half dLL = max(max(abs(cL.r - cLL.r), abs(cL.g - cLL.g)), abs(cL.b - cLL.b));
    half dTT = max(max(abs(cT.r - cTT.r), abs(cT.g - cTT.g)), abs(cT.b - cTT.b));
    half maxDelta = max(max(dL, dT), max(max(dR, dB), max(dLL, dTT)));
    edges *= step(maxDelta, 2.0h * half2(dL, dT));

    return half4(edges, 0.0h, 1.0h);
}

fragment half4 psx_smaa_edge_srgb_frag(
    QuadOut in                  [[stage_in]],
    texture2d<half> src         [[texture(0)]],
    constant PSXPostUniforms& u [[buffer(0)]])
{
    return smaa_edge_impl(in, src, u, false);
}

fragment half4 psx_smaa_edge_frag(
    QuadOut in                  [[stage_in]],
    texture2d<half> src         [[texture(0)]],
    constant PSXPostUniforms& u [[buffer(0)]])
{
    return smaa_edge_impl(in, src, u, ((u.flags.y & 4u) != 0u));
}

// Canonical MIT SMAA SearchTex lookup (Jorge Jimenez et al., 2013; 66x33 packed into 64x16 R8Unorm).
// Rows 12..15 are identically zero (e.y <= 0.64), so e.y <= 0.60h skips search_tex reads cleanly.
static inline float smaa_search_length(
    texture2d<half> search_tex,
    sampler s_near,
    half2 e,
    float offset)
{
    if (e.y <= 0.60h) {
        return 0.0f;
    }
    float2 coord = float2(
        (32.0f * float(e.x) + 66.0f * offset + 0.5f) * (1.0f / 64.0f),
        (-32.0f * float(e.y) + 32.5f) * (1.0f / 16.0f));
    return (255.0f / 127.0f) * float(search_tex.sample(s_near, coord).r);
}

// Canonical 2-pixel hardware bilinear SMAA search: inspects both even and odd pixels per tap,
// eliminates speculative 4-tap over-fetch on short edges, stops immediately at screen borders,
// and applies exact 0/1/2-pixel SearchTex remainder (fixing the broken +63.5px LUT decode).
static inline float smaa_search_x_left(
    texture2d<half> edges_tex,
    texture2d<half> search_tex,
    sampler s_lin,
    sampler s_near,
    float2 uv,
    float2 inv,
    float src_w,
    int max_steps)
{
    if (uv.x <= inv.x) {
        return 0.0f;
    }
    float2 coord = uv + float2(-0.25f, -0.125f) * inv;
    float end_x = max(0.0f, uv.x - 2.0f * float(max_steps) * inv.x);
    half2 e = half2(0.0h, 1.0h);
    while (coord.x > end_x && e.g > 0.8281h && e.r == 0.0h) {
        e = edges_tex.sample(s_lin, coord).rg;
        coord.x -= 2.0f * inv.x;
    }
    float off = smaa_search_length(search_tex, s_near, e, 0.0f);
    float end_pos = max(0.5f * inv.x, coord.x + (3.25f - off) * inv.x);
    return max(0.0f, round((uv.x - end_pos) * src_w));
}

static inline float smaa_search_x_right(
    texture2d<half> edges_tex,
    texture2d<half> search_tex,
    sampler s_lin,
    sampler s_near,
    float2 uv,
    float2 inv,
    float src_w,
    int max_steps)
{
    if (uv.x >= 1.0f - inv.x) {
        return 0.0f;
    }
    float2 coord = uv + float2(1.25f, -0.125f) * inv;
    float end_x = min(1.0f, uv.x + 2.0f * float(max_steps) * inv.x);
    half2 e = half2(0.0h, 1.0h);
    while (coord.x < end_x && e.g > 0.8281h && e.r == 0.0h) {
        e = edges_tex.sample(s_lin, coord).rg;
        coord.x += 2.0f * inv.x;
    }
    float off = smaa_search_length(search_tex, s_near, e, 0.5f);
    float end_pos = min(1.0f - 0.5f * inv.x, coord.x + (-3.25f + off) * inv.x);
    return max(0.0f, round((end_pos - uv.x) * src_w));
}

static inline float smaa_search_y_up(
    texture2d<half> edges_tex,
    texture2d<half> search_tex,
    sampler s_lin,
    sampler s_near,
    float2 uv,
    float2 inv,
    float src_h,
    int max_steps)
{
    if (uv.y <= inv.y) {
        return 0.0f;
    }
    float2 coord = uv + float2(-0.125f, -0.25f) * inv;
    float end_y = max(0.0f, uv.y - 2.0f * float(max_steps) * inv.y);
    half2 e = half2(1.0h, 0.0h);
    while (coord.y > end_y && e.r > 0.8281h && e.g == 0.0h) {
        e = edges_tex.sample(s_lin, coord).rg;
        coord.y -= 2.0f * inv.y;
    }
    float off = smaa_search_length(search_tex, s_near, e.yx, 0.0f);
    float end_pos = max(0.5f * inv.y, coord.y + (3.25f - off) * inv.y);
    return max(0.0f, round((uv.y - end_pos) * src_h));
}

static inline float smaa_search_y_down(
    texture2d<half> edges_tex,
    texture2d<half> search_tex,
    sampler s_lin,
    sampler s_near,
    float2 uv,
    float2 inv,
    float src_h,
    int max_steps)
{
    if (uv.y >= 1.0f - inv.y) {
        return 0.0f;
    }
    float2 coord = uv + float2(-0.125f, 1.25f) * inv;
    float end_y = min(1.0f, uv.y + 2.0f * float(max_steps) * inv.y);
    half2 e = half2(1.0h, 0.0h);
    while (coord.y < end_y && e.r > 0.8281h && e.g == 0.0h) {
        e = edges_tex.sample(s_lin, coord).rg;
        coord.y += 2.0f * inv.y;
    }
    float off = smaa_search_length(search_tex, s_near, e.yx, 0.5f);
    float end_pos = min(1.0f - 0.5f * inv.y, coord.y + (-3.25f + off) * inv.y);
    return max(0.0f, round((end_pos - uv.y) * src_h));
}

static inline half2 smaa_area(
    texture2d<half> area_tex,
    sampler s,
    float2 dist,
    float e1,
    float e2)
{
    float2 texcoord = float2(16.0f, 16.0f) * round(4.0f * float2(e1, e2)) + sqrt(max(dist, float2(0.0f)));
    float2 pixel = float2(1.0f / 160.0f, 1.0f / 560.0f);
    texcoord = pixel * texcoord + 0.5f * pixel;
    return area_tex.sample(s, texcoord).rg;
}

fragment half4 psx_smaa_weight_frag(
    QuadOut in                  [[stage_in]],
    texture2d<half> edges_tex   [[texture(0)]],
    texture2d<half> area_tex    [[texture(1)]],
    texture2d<half> search_tex  [[texture(2)]],
    constant PSXPostUniforms& u [[buffer(0)]])
{
    int2 max_p = int2(int(edges_tex.get_width()) - 1, int(edges_tex.get_height()) - 1);
    int2 p = clamp(int2(in.position.xy), int2(0), max_p);
    half2 e = edges_tex.read(uint2(p)).rg;
    if (e.r == 0.0h && e.g == 0.0h) {
        return half4(0.0h);
    }

    constexpr sampler s_near(coord::normalized, filter::nearest, address::clamp_to_edge);
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    half4 weights = half4(0.0h);
    int max_steps = max(4, int(u.smaa_params.y));
    float2 inv = u.src_size.zw;

    if (e.g > 0.0h) {
        float dL = smaa_search_x_left(edges_tex, search_tex, s, s_near, in.uv, inv, u.src_size.x, max_steps);
        float dR = smaa_search_x_right(edges_tex, search_tex, s, s_near, in.uv, inv, u.src_size.x, max_steps);
        float e1 = float(edges_tex.sample(s, in.uv + float2(-dL * inv.x, -0.25f * inv.y)).r);
        float e2 = float(edges_tex.sample(s, in.uv + float2((dR + 1.0f) * inv.x, -0.25f * inv.y)).r);
        // AreaTex tile (0,0) is identically zero: skip sqrt + AreaTex fetch on straight edges
        if (e1 >= 0.125f || e2 >= 0.125f) {
            weights.rg = smaa_area(area_tex, s, float2(dL, dR), e1, e2);
        }
    }
    if (e.r > 0.0h) {
        float dU = smaa_search_y_up(edges_tex, search_tex, s, s_near, in.uv, inv, u.src_size.y, max_steps);
        float dD = smaa_search_y_down(edges_tex, search_tex, s, s_near, in.uv, inv, u.src_size.y, max_steps);
        float e1 = float(edges_tex.sample(s, in.uv + float2(-0.25f * inv.x, -dU * inv.y)).g);
        float e2 = float(edges_tex.sample(s, in.uv + float2(-0.25f * inv.x, (dD + 1.0f) * inv.y)).g);
        if (e1 >= 0.125f || e2 >= 0.125f) {
            weights.ba = smaa_area(area_tex, s, float2(dU, dD), e1, e2);
        }
    }
    return weights;
}

fragment half4 psx_smaa_blend_frag(
    QuadOut in                   [[stage_in]],
    texture2d<half> src          [[texture(0)]],
    texture2d<half> weights_tex  [[texture(1)]],
    constant PSXPostUniforms& u  [[buffer(0)]])
{
    int2 max_p = int2(int(weights_tex.get_width()) - 1, int(weights_tex.get_height()) - 1);
    int2 p = clamp(int2(in.position.xy), int2(0), max_p);
    bool odd_x = ((uint(in.position.x) & 1u) != 0u);
    bool odd_y = ((uint(in.position.y) & 1u) != 0u);
    int x0 = p.x & ~1;
    int y0 = p.y & ~1;
    int x1 = min(x0 + 1, max_p.x);
    int y1 = min(y0 + 1, max_p.y);

    // Quad-packed lockstep read: 2 full-SIMD reads (wC + B11/B01/R10/R11) replace 3 divergent ops
    uint2 ext_pos = odd_x
        ? uint2(uint(min(x0 + 2, max_p.x)), uint(odd_y ? y1 : y0))
        : uint2(uint(odd_y ? x0 : x1),      uint(min(y0 + 2, max_p.y)));
    half4 wC   = weights_tex.read(uint2(p));
    half4 wExt = weights_tex.read(ext_pos);
    half4 wQx  = quad_shuffle_xor(wC, ushort(1));
    half4 wQy  = quad_shuffle_xor(wC, ushort(2));
    half  wExt_g_qxy = quad_shuffle_xor(wExt.g, ushort(3));

    half4 a;
    a.x  = odd_x ? wExt.a : wQx.a;
    a.y  = odd_y ? (odd_x ? wExt_g_qxy : wExt.g) : wQy.g;
    a.zw = wC.rb;

    if (dot(a, half4(1.0h)) < 1e-4h) {
        return src.read(uint2(p));
    }

    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    float2 inv = u.src_size.zw;
    bool horiz = max(a.x, a.z) > max(a.y, a.w);
    half2 blendingWeight = horiz ? half2(a.x, a.z) : half2(a.y, a.w);
    blendingWeight /= max(blendingWeight.x + blendingWeight.y, 1e-4h);
    float2 off = horiz ? float2(inv.x, 0.0f) : float2(0.0f, inv.y);
    half4 c1 = src.sample(s, in.uv + off * float(blendingWeight.x));
    half4 c2 = src.sample(s, in.uv - off * float(blendingWeight.y));
    return c1 * blendingWeight.x + c2 * blendingWeight.y;
}

// ============================================================================
// 6. Separable Bloom (Extract + Gaussian Blur)
// ============================================================================

fragment half4 psx_bloom_extract_frag(
    QuadOut in                  [[stage_in]],
    texture2d<half> src         [[texture(0)]])
{
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    half3 c = src.sample(s, in.uv).rgb;
    half l = luma_bt709(c);
    half knee = smoothstep(0.65h, 1.05h, l);
    return half4(c * knee, 1.0h);
}

fragment half4 psx_bloom_blur_frag(
    QuadOut in                  [[stage_in]],
    texture2d<half> src         [[texture(0)]],
    constant PSXPostUniforms& u [[buffer(0)]])
{
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    float2 dir = (u.flags.x == 0u) ? float2(u.src_size.z, 0.0f) : float2(0.0f, u.src_size.w);
    dir *= max(u.grade_d.y, 0.5f);
    half3 acc = src.sample(s, in.uv).rgb * 0.227027h;
    acc += (src.sample(s, in.uv + dir * 1.384615f).rgb + src.sample(s, in.uv - dir * 1.384615f).rgb) * 0.316216h;
    acc += (src.sample(s, in.uv + dir * 3.230769f).rgb + src.sample(s, in.uv - dir * 3.230769f).rgb) * 0.070270h;
    return half4(acc, 1.0h);
}

// ============================================================================
// 7. Step-0 Lean Pre-Resolve (4-tap Rotated-Grid Supersample + Adaptive Smooth)
//    Dedicated minimal-register shader for resolving 16x surfaces into viewport
//    pingTex_ before SMAA/post-filters (zero dead grading/bloom/vignette code).
// ============================================================================

static inline half4 preresolve_eval_impl(
    QuadOut in,
    texture2d<half> src,
    constant PSXPostUniforms& u,
    uchar ss_mode,
    bool direct_adaptive,
    bool is_hdr)
{
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    constexpr sampler s_near(coord::normalized, filter::nearest, address::clamp_to_edge);
    float2 inv = u.src_size.zw;
    float2 uv_lo = u.src_uv_rect.xy + 0.5f * inv;
    float2 uv_hi = max(uv_lo, u.src_uv_rect.xy + u.src_uv_rect.zw - 0.5f * inv);
    float2 uv_c  = clamp(in.uv, uv_lo, uv_hi);

    half3 rgb;
    half ss_detail = 0.0h;
    if (ss_mode == 3u) {
        float2 step = u.src_uv_rect.zw * u.dst_size.zw;
        float2 o1 = float2( 0.1875f * step.x,  0.3750f * step.y);
        float2 o2 = float2( 0.3750f * step.x, -0.1875f * step.y);
        half3 s0 = src.sample(s, clamp(uv_c + o1, uv_lo, uv_hi)).rgb;
        half3 s1 = src.sample(s, clamp(uv_c - o1, uv_lo, uv_hi)).rgb;
        half3 s2 = src.sample(s, clamp(uv_c + o2, uv_lo, uv_hi)).rgb;
        half3 s3 = src.sample(s, clamp(uv_c - o2, uv_lo, uv_hi)).rgb;
        rgb = 0.25h * (s0 + s1 + s2 + s3);
        if (direct_adaptive) {
            half l0 = luma_bt709(s0), l1 = luma_bt709(s1), l2 = luma_bt709(s2), l3 = luma_bt709(s3);
            ss_detail = max(max(l0, l1), max(l2, l3)) - min(min(l0, l1), min(l2, l3));
        }
    } else if (ss_mode == 1u || ss_mode == 2u) {
        // Directional 2-tap bilinear supersampling when only one axis exceeds 1.75x
        // (e.g. stretched 4096x3584 -> 2868x1320: full Nyquist coverage at 2x lower bandwidth!)
        float2 step = u.src_uv_rect.zw * u.dst_size.zw;
        float2 o = (ss_mode == 2u) ? float2(0.0f, 0.25f * step.y) : float2(0.25f * step.x, 0.0f);
        half3 s0 = src.sample(s, clamp(uv_c + o, uv_lo, uv_hi)).rgb;
        half3 s1 = src.sample(s, clamp(uv_c - o, uv_lo, uv_hi)).rgb;
        rgb = 0.5h * (s0 + s1);
        if (direct_adaptive) {
            ss_detail = abs(luma_bt709(s0) - luma_bt709(s1));
        }
    } else {
        rgb = src.sample(s, uv_c).rgb;
    }

    if (direct_adaptive) {
        float2 psx_half = max(u.adaptive_params.xy, inv);
        half lC = luma_bt709(rgb);
        half inner_detail = ss_detail;
        if (ss_mode == 1u || ss_mode == 2u) {
            // Reuse already-sampled 2-tap detail along the supersampled axis and probe only the orthogonal axis
            if (inner_detail < 0.03h) {
                float2 orth = (ss_mode == 2u) ? float2(inv.x, 0.0f) : float2(0.0f, inv.y);
                half3 hi_orth = src.sample(s, clamp(uv_c + orth, uv_lo, uv_hi)).rgb;
                inner_detail = max(inner_detail, abs(luma_bt709(hi_orth) - lC));
            }
        } else if (ss_mode == 0u) {
            half3 hi_a = src.sample(s, clamp(uv_c + float2(inv.x, 0.0f), uv_lo, uv_hi)).rgb;
            half3 hi_b = src.sample(s, clamp(uv_c + float2(0.0f, inv.y), uv_lo, uv_hi)).rgb;
            inner_detail = max(abs(luma_bt709(hi_a) - lC), abs(luma_bt709(hi_b) - lC));
        }
        if (inner_detail < 0.03h) {
            // When both axes are > 1.75x supersampled (1 src texel <= 0.57 OLED px), nearest point
            // fetches on the wide +/-psx_half tent cut 64 MiB L1/L2 cache line traffic by 2-4x with
            // strictly sub-pixel (< 0.57 px * 0.11 weight) difference; upscaled paths keep linear.
            float2 uv0 = clamp(uv_c + float2(-psx_half.x, -psx_half.y), uv_lo, uv_hi);
            float2 uv1 = clamp(uv_c + float2( psx_half.x, -psx_half.y), uv_lo, uv_hi);
            float2 uv2 = clamp(uv_c + float2(-psx_half.x,  psx_half.y), uv_lo, uv_hi);
            float2 uv3 = clamp(uv_c + float2( psx_half.x,  psx_half.y), uv_lo, uv_hi);
            half3 t0, t1, t2, t3;
            if (ss_mode == 3u) {
                t0 = src.sample(s_near, uv0).rgb;
                t1 = src.sample(s_near, uv1).rgb;
                t2 = src.sample(s_near, uv2).rgb;
                t3 = src.sample(s_near, uv3).rgb;
            } else {
                t0 = src.sample(s, uv0).rgb;
                t1 = src.sample(s, uv1).rgb;
                t2 = src.sample(s, uv2).rgb;
                t3 = src.sample(s, uv3).rgb;
            }
            half contrast = max(max(abs(luma_bt709(t0) - lC), abs(luma_bt709(t1) - lC)),
                                max(abs(luma_bt709(t2) - lC), abs(luma_bt709(t3) - lC)));
            half w = smoothstep(0.04h, 0.18h, contrast) * (1.0h - smoothstep(0.40h, 0.70h, contrast)) * 0.45h;
            rgb = mix(rgb, 0.25h * (t0 + t1 + t2 + t3), w);
        }
    }

    return half4(is_hdr ? rgb : saturate(rgb), 1.0h);
}

// Compile-time specialized Step-0 Pre-Resolve (zero dead branches / minimum GPRs on Apple AGX)
fragment half4 psx_preresolve_spec_frag(
    QuadOut in                  [[stage_in]],
    texture2d<half> src         [[texture(0)]],
    constant PSXPostUniforms& u [[buffer(0)]])
{
    return preresolve_eval_impl(in, src, u, fc_pre_ss_mode, fc_pre_adaptive, fc_pre_hdr);
}

// Runtime-flag fallback Pre-Resolve (also used by CaptureLastRGBA & unspecialized callers)
fragment half4 psx_preresolve_frag(
    QuadOut in                  [[stage_in]],
    texture2d<half> src         [[texture(0)]],
    constant PSXPostUniforms& u [[buffer(0)]])
{
    bool direct_adaptive  = ((u.flags.y & (1u << 3)) != 0u);
    bool supersample_4tap = ((u.flags.y & (1u << 4)) != 0u);
    bool supersample_2x   = ((u.flags.y & (1u << 6)) != 0u);
    bool supersample_2y   = ((u.flags.y & (1u << 7)) != 0u);
    uchar ss_mode = supersample_4tap ? 3u : (supersample_2y ? 2u : (supersample_2x ? 1u : 0u));
    return preresolve_eval_impl(in, src, u, ss_mode, direct_adaptive, (u.flags.w != 0u));
}

// ============================================================================
// 8. Final Presentation, Lean Fused SMAA Fast Path, Color Grading, Bloom & HDR/EDR
// ============================================================================

// Ultra-lean dedicated neutral Present copy shader (used when grading/bloom/unsharp/HDR,
// fused SMAA, supersampling, and direct adaptive smoothing are all inactive): minimal GPR count
// for maximum Apple Silicon SIMD occupancy on 120 Hz async & sync presentation.
fragment half4 psx_present_copy_fast_frag(
    QuadOut in                   [[stage_in]],
    texture2d<half> src          [[texture(0)]],
    constant PSXPostUniforms& u  [[buffer(0)]])
{
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    constexpr sampler s_near(coord::normalized, filter::nearest, address::clamp_to_edge);
    float2 inv = u.src_size.zw;
    float2 uv_lo = u.src_uv_rect.xy + 0.5f * inv;
    float2 uv_hi = max(uv_lo, u.src_uv_rect.xy + u.src_uv_rect.zw - 0.5f * inv);
    float2 uv_c  = clamp(in.uv, uv_lo, uv_hi);

    bool one_to_one = (abs(u.src_size.x - u.dst_size.x) < 0.5f &&
                       abs(u.src_size.y - u.dst_size.y) < 0.5f);
    bool exact_1to1 = one_to_one &&
                      abs(u.src_uv_rect.x) < 1e-5f && abs(u.src_uv_rect.y) < 1e-5f &&
                      abs(u.src_uv_rect.z - 1.0f) < 1e-5f && abs(u.src_uv_rect.w - 1.0f) < 1e-5f;
    if (exact_1to1) {
        int2 max_p = int2(int(src.get_width()) - 1, int(src.get_height()) - 1);
        int2 p = clamp(int2(floor(uv_c * u.src_size.xy)), int2(0), max_p);
        return half4(saturate(src.read(uint2(p)).rgb), 1.0h);
    }
    half3 rgb = one_to_one ? src.sample(s_near, uv_c).rgb : src.sample(s, uv_c).rgb;
    return half4(saturate(rgb), 1.0h);
}

// Ultra-lean dedicated Fused SMAA Pass C3 + Present shader (used when grading/bloom/unsharp/HDR
// are neutral): zero uber-shader register pressure for maximum Apple Silicon SIMD occupancy,
// plus 2x2 quad_shuffle_xor cutting smaaWeightTex reads by 33% on exact 1:1 presentation!
fragment half4 psx_present_smaa_fast_frag(
    QuadOut in                   [[stage_in]],
    texture2d<half> src          [[texture(0)]],
    texture2d<half> weights_tex  [[texture(1)]],
    constant PSXPostUniforms& u  [[buffer(0)]])
{
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    constexpr sampler s_near(coord::normalized, filter::nearest, address::clamp_to_edge);
    float2 inv = u.src_size.zw;
    float2 uv_lo = u.src_uv_rect.xy + 0.5f * inv;
    float2 uv_hi = max(uv_lo, u.src_uv_rect.xy + u.src_uv_rect.zw - 0.5f * inv);
    float2 uv_c  = clamp(in.uv, uv_lo, uv_hi);

    bool one_to_one = (abs(u.src_size.x - u.dst_size.x) < 0.5f &&
                       abs(u.src_size.y - u.dst_size.y) < 0.5f);
    bool exact_1to1 = one_to_one &&
                      abs(u.src_uv_rect.x) < 1e-5f && abs(u.src_uv_rect.y) < 1e-5f &&
                      abs(u.src_uv_rect.z - 1.0f) < 1e-5f && abs(u.src_uv_rect.w - 1.0f) < 1e-5f;

    half4 a;
    if (exact_1to1) {
        int2 max_p = int2(int(weights_tex.get_width()) - 1, int(weights_tex.get_height()) - 1);
        int2 p = clamp(int2(floor(uv_c * u.src_size.xy)), int2(0), max_p);
        bool odd_x = ((uint(in.position.x) & 1u) != 0u);
        bool odd_y = ((uint(in.position.y) & 1u) != 0u);
        int2 p_qxy = quad_shuffle_xor(p, ushort(3));
        // Quad-packed lockstep read: 2 full-SIMD reads replace 3 divergent ops, exact even on odd viewport offsets
        uint2 ext_pos = odd_x
            ? uint2(uint(min(p.x + 1, max_p.x)), uint(p.y))
            : (odd_y ? uint2(uint(p.x), uint(min(p.y + 1, max_p.y)))
                     : uint2(uint(p_qxy.x), uint(min(p_qxy.y + 1, max_p.y))));
        half4 wC   = weights_tex.read(uint2(p));
        half4 wExt = weights_tex.read(ext_pos);
        half4 wQx  = quad_shuffle_xor(wC, ushort(1));
        half4 wQy  = quad_shuffle_xor(wC, ushort(2));
        half  wExt_g_qxy = quad_shuffle_xor(wExt.g, ushort(3));
        a.x  = odd_x ? wExt.a : wQx.a;
        a.y  = odd_y ? (odd_x ? wExt_g_qxy : wExt.g) : wQy.g;
        a.zw = wC.rb;
        if (dot(a, half4(1.0h)) < 1e-4h) {
            return half4(saturate(src.read(uint2(p)).rgb), 1.0h);
        }
    } else {
        a.x  = weights_tex.sample(s_near, clamp(uv_c + float2(inv.x, 0.0f), uv_lo, uv_hi)).a;
        a.y  = weights_tex.sample(s_near, clamp(uv_c + float2(0.0f, inv.y), uv_lo, uv_hi)).g;
        a.zw = weights_tex.sample(s_near, uv_c).rb;
        if (dot(a, half4(1.0h)) < 1e-4h) {
            half3 rgb = one_to_one ? src.sample(s_near, uv_c).rgb : src.sample(s, uv_c).rgb;
            return half4(saturate(rgb), 1.0h);
        }
    }

    bool horiz = max(a.x, a.z) > max(a.y, a.w);
    half2 bw = horiz ? half2(a.x, a.z) : half2(a.y, a.w);
    bw /= max(bw.x + bw.y, 1e-4h);
    float2 off = horiz ? float2(inv.x, 0.0f) : float2(0.0f, inv.y);
    half3 c1 = src.sample(s, clamp(uv_c + off * float(bw.x), uv_lo, uv_hi)).rgb;
    half3 c2 = src.sample(s, clamp(uv_c - off * float(bw.y), uv_lo, uv_hi)).rgb;
    return half4(saturate(c1 * bw.x + c2 * bw.y), 1.0h);
}

static inline half3 apply_psx_color_grade(
    half3 rgb,
    float2 uv_unit,
    constant PSXPostUniforms& u)
{
    // Exposure (EV) & Brightness (skip exp2 when neutral)
    if (abs(u.grade_a.x) > 0.001f || abs(u.grade_a.y) > 0.001f) {
        half exposure_mul = half(exp2(u.grade_a.x));
        rgb = rgb * exposure_mul + half(u.grade_a.y);
    }

    // Shadow lift
    half lift = half(u.grade_c.x);
    if (abs(lift) > 0.001h) {
        rgb += lift * (1.0h - saturate(rgb));
    }

    // Contrast around mid-gray 0.5
    if (abs(u.grade_a.z - 1.0f) > 0.001f) {
        rgb = (rgb - 0.5h) * half(u.grade_a.z) + 0.5h;
    }

    // Color temperature (warm/cool white balance)
    half temp = half(u.grade_b.z);
    if (abs(temp) > 0.001h) {
        rgb *= half3(1.0h + temp * 0.14h, 1.0h + temp * 0.02h, 1.0h - temp * 0.16h);
    }

    // Saturation & Vibrance (skip when neutral)
    half sat = half(u.grade_b.x);
    half vib = half(u.grade_b.y);
    if (abs(sat - 1.0h) > 0.001h || abs(vib) > 0.001h) {
        half l = luma_bt709(rgb);
        if (abs(vib) > 0.001h) {
            half max_c = max(rgb.r, max(rgb.g, rgb.b));
            half min_c = min(rgb.r, min(rgb.g, rgb.b));
            sat += vib * (1.0h - (max_c - min_c));
        }
        rgb = mix(half3(l), rgb, max(sat, 0.0h));
    }

    // Highlight roll-off (soft filmic shoulder)
    half rolloff = half(u.grade_c.y);
    if (rolloff > 0.001h) {
        half3 soft = rgb / (1.0h + max(rgb - 0.5h, half3(0.0h)) * (rolloff * 1.5h));
        rgb = mix(rgb, soft, rolloff);
    }

    // Gamma (skip pow when neutral 1.0)
    half g = max(half(u.grade_a.w), 0.1h);
    if (abs(g - 1.0h) > 0.002h) {
        rgb = pow(max(rgb, half3(0.0h)), half3(1.0h / g));
    }

    // Vignette
    half vig_int = half(u.grade_c.z);
    if (vig_int > 0.001h) {
        float2 d = uv_unit - 0.5f;
        float dist = length(d) * 1.4142135f;
        float rad = max(u.grade_c.w, 0.1f);
        half vig = half(1.0f - smoothstep(rad * 0.5f, rad * 1.35f, dist) * float(vig_int));
        rgb *= vig;
    }

    return rgb;
}

fragment half4 psx_present_grade_frag(
    QuadOut in                  [[stage_in]],
    texture2d<half> src         [[texture(0)]],
    texture2d<half> bloom_tex   [[texture(1)]],
    constant PSXPostUniforms& u [[buffer(0)]])
{
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    constexpr sampler s_near(coord::normalized, filter::nearest, address::clamp_to_edge);
    float2 inv = u.src_size.zw;
    float2 uv_lo = u.src_uv_rect.xy + 0.5f * inv;
    float2 uv_hi = max(uv_lo, u.src_uv_rect.xy + u.src_uv_rect.zw - 0.5f * inv);
    float2 uv_c  = clamp(in.uv, uv_lo, uv_hi);

    bool direct_adaptive  = ((u.flags.y & (1u << 3)) != 0u);
    bool supersample_4tap = ((u.flags.y & (1u << 4)) != 0u);
    bool smaa_blend       = ((u.flags.y & (1u << 5)) != 0u);
    bool supersample_2x   = ((u.flags.y & (1u << 6)) != 0u);
    bool supersample_2y   = ((u.flags.y & (1u << 7)) != 0u);
    bool one_to_one       = (abs(u.src_size.x - u.dst_size.x) < 0.5f &&
                             abs(u.src_size.y - u.dst_size.y) < 0.5f);

    half3 rgb;
    half ss_detail = 0.0h;
    if (smaa_blend) {
        // Fused SMAA Pass C3 + Present: bloom_tex carries smaaWeightTex_ (mutually exclusive with bloom),
        // eliminating pongTex_ (-15.1 MiB RAM) and one full 2868x1320 render pass (-30.2 MiB/frame DRAM).
        bool exact_1to1 = one_to_one &&
                          abs(u.src_uv_rect.x) < 1e-5f && abs(u.src_uv_rect.y) < 1e-5f &&
                          abs(u.src_uv_rect.z - 1.0f) < 1e-5f && abs(u.src_uv_rect.w - 1.0f) < 1e-5f;
        half4 a;
        int2 p1 = int2(0);
        if (exact_1to1) {
            int2 max_p = int2(int(bloom_tex.get_width()) - 1, int(bloom_tex.get_height()) - 1);
            p1 = clamp(int2(floor(uv_c * u.src_size.xy)), int2(0), max_p);
            half4 wC = bloom_tex.read(uint2(p1));
            half4 wQx = quad_shuffle_xor(wC, ushort(1));
            half4 wQy = quad_shuffle_xor(wC, ushort(2));
            bool even_x = ((uint(in.position.x) & 1u) == 0u);
            bool even_y = ((uint(in.position.y) & 1u) == 0u);
            a.x  = even_x ? wQx.a : bloom_tex.read(uint2(uint(min(p1.x + 1, max_p.x)), uint(p1.y))).a;
            a.y  = even_y ? wQy.g : bloom_tex.read(uint2(uint(p1.x), uint(min(p1.y + 1, max_p.y)))).g;
            a.zw = wC.rb;
        } else {
            a.x  = bloom_tex.sample(s_near, clamp(uv_c + float2(inv.x, 0.0f), uv_lo, uv_hi)).a;
            a.y  = bloom_tex.sample(s_near, clamp(uv_c + float2(0.0f, inv.y), uv_lo, uv_hi)).g;
            a.zw = bloom_tex.sample(s_near, uv_c).rb;
        }
        if (dot(a, half4(1.0h)) < 1e-4h) {
            rgb = exact_1to1 ? src.read(uint2(p1)).rgb
                             : (one_to_one ? src.sample(s_near, uv_c).rgb : src.sample(s, uv_c).rgb);
        } else {
            bool horiz = max(a.x, a.z) > max(a.y, a.w);
            half2 bw = horiz ? half2(a.x, a.z) : half2(a.y, a.w);
            bw /= max(bw.x + bw.y, 1e-4h);
            float2 off = horiz ? float2(inv.x, 0.0f) : float2(0.0f, inv.y);
            half3 c1 = src.sample(s, clamp(uv_c + off * float(bw.x), uv_lo, uv_hi)).rgb;
            half3 c2 = src.sample(s, clamp(uv_c - off * float(bw.y), uv_lo, uv_hi)).rgb;
            rgb = c1 * bw.x + c2 * bw.y;
        }
    } else if (supersample_4tap) {
        // High-quality 4-tap rotated-grid bilinear supersampling directly from true 16x surface
        // (effective 16-texel anti-aliased footprint with zero intermediate scanout copy!)
        float2 step = u.src_uv_rect.zw * u.dst_size.zw;
        float2 o1 = float2( 0.1875f * step.x,  0.3750f * step.y);
        float2 o2 = float2( 0.3750f * step.x, -0.1875f * step.y);
        half3 s0 = src.sample(s, clamp(uv_c + o1, uv_lo, uv_hi)).rgb;
        half3 s1 = src.sample(s, clamp(uv_c - o1, uv_lo, uv_hi)).rgb;
        half3 s2 = src.sample(s, clamp(uv_c + o2, uv_lo, uv_hi)).rgb;
        half3 s3 = src.sample(s, clamp(uv_c - o2, uv_lo, uv_hi)).rgb;
        rgb = 0.25h * (s0 + s1 + s2 + s3);
        if (direct_adaptive) {
            half l0 = luma_bt709(s0), l1 = luma_bt709(s1), l2 = luma_bt709(s2), l3 = luma_bt709(s3);
            ss_detail = max(max(l0, l1), max(l2, l3)) - min(min(l0, l1), min(l2, l3));
        }
    } else if (supersample_2x || supersample_2y) {
        float2 step = u.src_uv_rect.zw * u.dst_size.zw;
        float2 o = supersample_2y ? float2(0.0f, 0.25f * step.y) : float2(0.25f * step.x, 0.0f);
        half3 s0 = src.sample(s, clamp(uv_c + o, uv_lo, uv_hi)).rgb;
        half3 s1 = src.sample(s, clamp(uv_c - o, uv_lo, uv_hi)).rgb;
        rgb = 0.5h * (s0 + s1);
    } else {
        rgb = one_to_one ? src.sample(s_near, uv_c).rgb : src.sample(s, uv_c).rgb;
    }

    // Optional PS1-texel-scale edge-preserving adaptive smoothing directly on hi-res surface
    // (Lot 10 4-tap bilinear tent kernel: smooths blocky 1x PS1 2D/UI texels while preserving
    //  crisp 16x 3D polygon edges, with ZERO mipmap chain and ZERO extra render passes!)
    if (direct_adaptive) {
        float2 psx_half = max(u.adaptive_params.xy, inv);
        half lC = luma_bt709(rgb);
        half inner_detail = ss_detail;
        if (!supersample_4tap) {
            half3 hi_a = src.sample(s, clamp(uv_c + float2(inv.x, 0.0f), uv_lo, uv_hi)).rgb;
            half3 hi_b = src.sample(s, clamp(uv_c + float2(0.0f, inv.y), uv_lo, uv_hi)).rgb;
            inner_detail = max(abs(luma_bt709(hi_a) - lC), abs(luma_bt709(hi_b) - lC));
        }
        if (inner_detail < 0.03h) {
            half3 t0 = src.sample(s, clamp(uv_c + float2(-psx_half.x, -psx_half.y), uv_lo, uv_hi)).rgb;
            half3 t1 = src.sample(s, clamp(uv_c + float2( psx_half.x, -psx_half.y), uv_lo, uv_hi)).rgb;
            half3 t2 = src.sample(s, clamp(uv_c + float2(-psx_half.x,  psx_half.y), uv_lo, uv_hi)).rgb;
            half3 t3 = src.sample(s, clamp(uv_c + float2( psx_half.x,  psx_half.y), uv_lo, uv_hi)).rgb;
            half contrast = max(max(abs(luma_bt709(t0) - lC), abs(luma_bt709(t1) - lC)),
                                max(abs(luma_bt709(t2) - lC), abs(luma_bt709(t3) - lC)));
            half w = smoothstep(0.04h, 0.18h, contrast) * (1.0h - smoothstep(0.40h, 0.70h, contrast)) * 0.45h;
            rgb = mix(rgb, 0.25h * (t0 + t1 + t2 + t3), w);
        }
    }

    // Optional unsharp mask sharpness when post_filter isn't already sharpening
    half sharp = half(u.grade_b.w);
    if (sharp > 0.01h && u.flags.x == 0u) {
        float2 sharp_step = (supersample_4tap || supersample_2x || supersample_2y)
                                ? (u.src_uv_rect.zw * u.dst_size.zw)
                                : inv;
        half3 blur;
        if (!supersample_4tap && one_to_one) {
            blur = 0.25h * (
                src.sample(s_near, clamp(uv_c + float2(-sharp_step.x, 0.0f), uv_lo, uv_hi)).rgb +
                src.sample(s_near, clamp(uv_c + float2( sharp_step.x, 0.0f), uv_lo, uv_hi)).rgb +
                src.sample(s_near, clamp(uv_c + float2(0.0f, -sharp_step.y), uv_lo, uv_hi)).rgb +
                src.sample(s_near, clamp(uv_c + float2(0.0f,  sharp_step.y), uv_lo, uv_hi)).rgb);
        } else {
            blur = 0.25h * (
                src.sample(s, clamp(uv_c + float2(-sharp_step.x, 0.0f), uv_lo, uv_hi)).rgb +
                src.sample(s, clamp(uv_c + float2( sharp_step.x, 0.0f), uv_lo, uv_hi)).rgb +
                src.sample(s, clamp(uv_c + float2(0.0f, -sharp_step.y), uv_lo, uv_hi)).rgb +
                src.sample(s, clamp(uv_c + float2(0.0f,  sharp_step.y), uv_lo, uv_hi)).rgb);
        }
        rgb = max(rgb + (rgb - blur) * (sharp * 0.85h), half3(0.0h));
    }

    // Add bloom if active (mutually exclusive with fused SMAA weights on texture(1))
    half bloom_int = half(u.grade_d.x);
    if (!smaa_blend && bloom_int > 0.001h) {
        rgb += bloom_tex.sample(s, in.uv_unit).rgb * bloom_int;
    }

    rgb = apply_psx_color_grade(rgb, in.uv_unit, u);

    // HDR / EDR linear scaling vs SDR clamp
    if (u.flags.w != 0u) {
        half3 lin = srgb_to_linear(rgb) * half(u.grade_d.z);
        half peak = half(u.grade_d.w);
        lin = min(lin, half3(peak));
        return half4(lin, 1.0h);
    }

    return half4(saturate(rgb), 1.0h);
}

// ============================================================================
// 9. iOS 26 MetalFX Frame Interpolation — Optical Flow + Scene-Cut Mid Present
// ============================================================================

struct PSXFiMatchParams {
    uint2 cur_size;
    uint2 block_grid;
    uint2 pred_grid;
    uint  pred_stride;
    uint  flags; // bit 0: negate predictor (backward flow), bit 1: skip cut_blocks atomic
};

struct PSXFiUpsampleParams {
    uint2 mv_size;
    uint2 fine4_grid;
    uint2 fine8_grid;
    uint2 pad0;
};

static inline half4 fi_rgb_to_ycocg(half3 rgb) {
    half co = 0.5h * (rgb.r - rgb.b);
    half t  = rgb.b + co;
    half cg = 0.5h * (rgb.g - t);
    half y  = t + cg;
    return half4(saturate(y), saturate(co + 0.5h), saturate(cg + 0.5h), 1.0h);
}

static inline half fi_ycocg_dist(half4 a, half4 b) {
    half3 d = abs(a.xyz - b.xyz);
    return d.x + 0.5h * (d.y + d.z);
}

// Anti-ringing 5-tap Contrast Adaptive Sharpening (CAS) applied strictly to half-res MetalFX midTex samples.
static inline half3 sample_fi_mid_cas(
    texture2d<half> mid_tex,
    sampler s,
    float2 uv,
    half3 c,
    half strength)
{
    const float2 step = float2(1.0f / float(max(mid_tex.get_width(), 1u)),
                               1.0f / float(max(mid_tex.get_height(), 1u)));
    const half3 n = mid_tex.sample(s, uv + float2(0.0f, -step.y)).rgb;
    const half3 d = mid_tex.sample(s, uv + float2(0.0f,  step.y)).rgb;
    const half3 l = mid_tex.sample(s, uv + float2(-step.x, 0.0f)).rgb;
    const half3 r = mid_tex.sample(s, uv + float2( step.x, 0.0f)).rgb;
    const half3 mn = min(c, min(min(n, d), min(l, r)));
    const half3 mx = max(c, max(max(n, d), max(l, r)));
    const half3 avg = 0.25h * (n + d + l + r);
    const half3 amp = saturate(min(mn, 1.0h - mx) / max(mx, half3(1e-4h)));
    return clamp(c + (c - avg) * (sqrt(amp) * strength), mn, mx);
}

// Ultra-lean neutral midpoint present: static zones & scene cuts read full-res native_tex directly;
// moving pixels apply anti-ringing CAS to the half-res MetalFX mid_tex.
fragment half4 psx_fi_present_cut_fast_frag(
    QuadOut in                  [[stage_in]],
    texture2d<half> mid_tex     [[texture(0)]],
    texture2d<half> native_tex  [[texture(1)]],
    texture2d<half> mv_tex      [[texture(3)]],
    constant uint* scene_cut    [[buffer(1)]],
    uint ql                     [[thread_index_in_quadgroup]])
{
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    const float2 uv = in.uv_unit;
    const bool is_cut = (scene_cut[0] != 0u);
    const half2 mv0_lane = (ql == 0u) ? mv_tex.sample(s, uv, level(0.0f)).rg : half2(0.0h);
    const half2 mv0_h = quad_broadcast(mv0_lane, 0);
    const bool use_native = is_cut || (mv0_h.x == 0.0h && mv0_h.y == 0.0h);
    if (use_native) {
        return half4(saturate(native_tex.sample(s, uv).rgb), 1.0h);
    }
    const half3 mid_rgb = mid_tex.sample(s, uv).rgb;
    return half4(saturate(sample_fi_mid_cas(mid_tex, s, uv, mid_rgb, 0.75h)), 1.0h);
}

static inline half fi_rgb_err(half3 a, half3 b) {
    half3 d = abs(a - b);
    half luma_d = dot(d, half3(0.299h, 0.587h, 0.114h));
    half max_d  = max(d.r, max(d.g, d.b));
    return 0.5h * (luma_d + max_d);
}

// Shared continuous-phase optical-flow evaluator:
// - CPU-precomputed phase & 1/mv_size constants (zero per-fragment divisions/branches)
// - 2x2 quad-shared FP16 MV fetch + 1-tap true-static fast-path (skips texA/err0/mix on static zones)
// - Forward-backward consistent trailing-edge limb recovery when mv0 ~= 0 at high disocclusion error
// - Bidirectional occlusion/disocclusion confidence map (conf_tex.rg) eliminating both leading-edge
//   and trailing-edge halos around fast moving silhouettes.
// u.adaptive_params = { step_a, step_b, cur_lead, blend_w }
// u.smaa_params     = { 1/mv_w, 1/mv_h, cut_use_b, 0 }
template <bool kWantSharp>
static inline half3 eval_fi_quarter_rgb(
    float2 uv,
    texture2d<half> texA,
    texture2d<half> texB,
    texture2d<half> mv_tex,
    texture2d<half> conf_tex,
    constant PSXPostUniforms& u,
    bool is_cut,
    bool cut_use_b,
    uint ql,
    thread half3& out_sharp_ref,
    thread float2& out_sharp_uv,
    thread bool& out_sharp_use_a)
{
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    out_sharp_use_a = false;
    if (is_cut) {
        half3 rgb = cut_use_b ? texB.sample(s, uv).rgb : texA.sample(s, uv).rgb;
        if (kWantSharp) {
            out_sharp_ref = rgb;
            out_sharp_uv = uv;
            out_sharp_use_a = !cut_use_b;
        }
        return rgb;
    }

    const half2 mv0_lane = (ql == 0u)
                               ? mv_tex.sample(s, uv, level(0.0f)).rg
                               : half2(0.0h);
    const half2 mv0_h = quad_broadcast(mv0_lane, 0);

    // Quad-uniform 1-tap true-static fast-path: psx_fi_upsample_mv_comp writes exact (0,0)
    // ONLY when the full 3x3 quarter-res patch is static; changed zero-MV pixels carry (0.001h, 0).
    // Always fetch the full-res native anchor (texA when t < 0.5, texB when t > 0.5).
    if (mv0_h.x == 0.0h && mv0_h.y == 0.0h) {
        half3 rgb = cut_use_b ? texB.sample(s, uv).rgb : texA.sample(s, uv).rgb;
        if (kWantSharp) {
            out_sharp_ref = rgb;
            out_sharp_uv = uv;
            out_sharp_use_a = !cut_use_b;
        }
        return rgb;
    }

    const float  step_a   = u.adaptive_params.x;
    const float  step_b   = u.adaptive_params.y;
    const float  cur_lead = u.adaptive_params.z;
    const half   blend_w  = half(u.adaptive_params.w);
    const float2 mv_inv   = u.smaa_params.xy;

    const float2 mv0_f = float2(mv0_h);
    const float2 mv0   = mv0_f * mv_inv;
    const float2 d0a   = clamp(mv0 * step_a, float2(-0.10f), float2(0.10f));
    const float2 d0b   = clamp(mv0 * step_b, float2(-0.10f), float2(0.10f));
    const half3  a0    = texA.sample(s, uv + d0a).rgb;
    const half3  b0    = texB.sample(s, uv - d0b).rgb;
    const half   err0  = fi_rgb_err(a0, b0);

    if (quad_all(err0 <= 0.032h)) {
        if (kWantSharp) {
            out_sharp_ref = b0;
            out_sharp_uv = uv - d0b;
        }
        half3 outA = a0;
        half3 outB = b0;
        if (!cut_use_b && blend_w > 0.25h) {
            outB = sample_fi_mid_cas(texB, s, uv - d0b, b0, 0.75h);
        } else if (cut_use_b && (1.0h - blend_w) > 0.25h) {
            outA = sample_fi_mid_cas(texA, s, uv + d0a, a0, 0.75h);
        }
        return mix(outA, outB, blend_w);
    }

    half3  bestA   = a0;
    half3  bestB   = b0;
    half   bestErr = err0;
    float2 bestDA  = d0a;
    float2 bestDB  = d0b;

    const float mv0_len2 = dot(mv0_f, mv0_f);
    if (mv0_len2 > 0.04f) {
        const float2 uv_cur = uv - cur_lead * mv0;
        const half2 mv1_lane = (ql == 0u)
                                   ? mv_tex.sample(s, uv_cur, level(0.0f)).rg
                                   : half2(0.0h);
        const half2 mv1_h = quad_broadcast(mv1_lane, 0);
        const float2 mv1_diff = float2(mv1_h - mv0_h);
        if (err0 > 0.032h && dot(mv1_diff, mv1_diff) > 0.09f) {
            const float2 mv1 = float2(mv1_h) * mv_inv;
            const float2 d1a = clamp(mv1 * step_a, float2(-0.10f), float2(0.10f));
            const float2 d1b = clamp(mv1 * step_b, float2(-0.10f), float2(0.10f));
            const half3  a1  = texA.sample(s, uv + d1a).rgb;
            const half3  b1  = texB.sample(s, uv - d1b).rgb;
            const half   err1 = fi_rgb_err(a1, b1);
            if (err1 < err0) {
                bestA = a1;
                bestB = b1;
                bestErr = err1;
                bestDA = d1a;
                bestDB = d1b;
            }
        }
    } else {
        // Trailing-edge small-limb recovery (2 rings for 25 FPS PAL motion jumps):
        // when mv0 ~= 0 in cur but err0 > 0.032h, probe cardinal neighbors at +/-3 (+/-12 px)
        // and +/-7 (+/-28 px) quarter-res texels, adopting the strongest neighbor MV ONLY when
        // cur-space forward-backward consistency proves the limb occupies (uv, t).
        half2 cand_lane = half2(0.0h);
        if (ql == 0u) {
            const float2 step3 = 3.0f * mv_inv;
            const float2 step7 = 7.0f * mv_inv;
            const half2 n0 = mv_tex.sample(s, uv + float2( step3.x, 0.0f), level(0.0f)).rg;
            const half2 n1 = mv_tex.sample(s, uv + float2(-step3.x, 0.0f), level(0.0f)).rg;
            const half2 n2 = mv_tex.sample(s, uv + float2(0.0f,  step3.y), level(0.0f)).rg;
            const half2 n3 = mv_tex.sample(s, uv + float2(0.0f, -step3.y), level(0.0f)).rg;
            const half2 n4 = mv_tex.sample(s, uv + float2( step7.x, 0.0f), level(0.0f)).rg;
            const half2 n5 = mv_tex.sample(s, uv + float2(-step7.x, 0.0f), level(0.0f)).rg;
            const half2 n6 = mv_tex.sample(s, uv + float2(0.0f,  step7.y), level(0.0f)).rg;
            const half2 n7 = mv_tex.sample(s, uv + float2(0.0f, -step7.y), level(0.0f)).rg;
            half lmax = abs(n0.x) + abs(n0.y);
            cand_lane = n0;
            half l;
            l = abs(n1.x) + abs(n1.y); if (l > lmax) { lmax = l; cand_lane = n1; }
            l = abs(n2.x) + abs(n2.y); if (l > lmax) { lmax = l; cand_lane = n2; }
            l = abs(n3.x) + abs(n3.y); if (l > lmax) { lmax = l; cand_lane = n3; }
            l = abs(n4.x) + abs(n4.y); if (l > lmax) { lmax = l; cand_lane = n4; }
            l = abs(n5.x) + abs(n5.y); if (l > lmax) { lmax = l; cand_lane = n5; }
            l = abs(n6.x) + abs(n6.y); if (l > lmax) { lmax = l; cand_lane = n6; }
            l = abs(n7.x) + abs(n7.y); if (l > lmax) { cand_lane = n7; }
        }
        const half2 mv_cand_h = quad_broadcast(cand_lane, 0);
        const float cand_l1 = float(abs(mv_cand_h.x) + abs(mv_cand_h.y));
        if (cand_l1 > 1.0f) {
            const float2 mv_cand = float2(mv_cand_h) * mv_inv;
            const half2 at_cur_lane = (ql == 0u)
                                          ? mv_tex.sample(s, uv - cur_lead * mv_cand, level(0.0f)).rg
                                          : half2(0.0h);
            const half2 mv_at_cur = quad_broadcast(at_cur_lane, 0);
            const float diff_l1 = float(abs(mv_at_cur.x - mv_cand_h.x) + abs(mv_at_cur.y - mv_cand_h.y));
            if (err0 > 0.032h && diff_l1 <= max(2.0f, 0.35f * cand_l1)) {
                const float2 d2a = clamp(mv_cand * step_a, float2(-0.10f), float2(0.10f));
                const float2 d2b = clamp(mv_cand * step_b, float2(-0.10f), float2(0.10f));
                const half3  a2  = texA.sample(s, uv + d2a).rgb;
                const half3  b2  = texB.sample(s, uv - d2b).rgb;
                const half   err2 = fi_rgb_err(a2, b2);
                if (err2 < bestErr * 0.85h) {
                    bestA = a2;
                    bestB = b2;
                    bestErr = err2;
                    bestDA = d2a;
                    bestDB = d2b;
                }
            }
        }
    }

    // Tighter symmetric bidirectional occlusion/disocclusion resolution:
    // prefer the full-res native anchor on mismatch to eliminate double-exposure ghosting.
    // conf.x = disocc_cur (revealed in cur), conf.y = occ_prev (visible in prev).
    const half2 conf = conf_tex.sample(s, uv, level(0.0f)).rg;
    const half  err_w = saturate((bestErr - 0.035h) * 11.0h);
    const half  conf_gate = saturate((bestErr - 0.025h) * 16.0h);

    if (!cut_use_b) {
        if (conf.x > conf.y + 0.15h) {
            const half wB = max(err_w, conf.x * conf_gate);
            const half mid_w = (1.0h - wB) * blend_w + wB;
            const half3 mid_rgb = (mid_w > 0.25h) ? sample_fi_mid_cas(texB, s, uv - bestDB, bestB, 0.75h) : bestB;
            if (kWantSharp) {
                out_sharp_ref = bestB;
                out_sharp_uv = uv - bestDB;
            }
            return mix(mix(bestA, mid_rgb, blend_w), mid_rgb, wB);
        }
        const half wA = max(err_w, conf.y * conf_gate);
        const half mid_w = (1.0h - wA) * blend_w;
        const half3 mid_rgb = (mid_w > 0.25h) ? sample_fi_mid_cas(texB, s, uv - bestDB, bestB, 0.75h) : bestB;
        if (kWantSharp) {
            out_sharp_ref = bestA;
            out_sharp_uv = uv + bestDA;
            out_sharp_use_a = true;
        }
        return mix(mix(bestA, mid_rgb, blend_w), bestA, wA);
    }

    if (conf.y > conf.x + 0.20h && blend_w < 0.65h) {
        const half wA = conf.y * conf_gate * (1.0h - blend_w);
        const half mid_w = (1.0h - wA) * (1.0h - blend_w) + wA;
        const half3 mid_rgb = (mid_w > 0.25h) ? sample_fi_mid_cas(texA, s, uv + bestDA, bestA, 0.75h) : bestA;
        if (kWantSharp) {
            out_sharp_ref = bestB;
            out_sharp_uv = uv - bestDB;
        }
        return mix(mix(mid_rgb, bestB, blend_w), mid_rgb, wA);
    }
    const half wB = max(err_w, conf.x * conf_gate);
    const half mid_w = (1.0h - wB) * (1.0h - blend_w);
    const half3 mid_rgb = (mid_w > 0.25h) ? sample_fi_mid_cas(texA, s, uv + bestDA, bestA, 0.75h) : bestA;
    if (kWantSharp) {
        out_sharp_ref = bestB;
        out_sharp_uv = uv - bestDB;
    }
    return mix(mix(mid_rgb, bestB, blend_w), bestB, wB);
}

// Ultra-lean neutral quarter-step optical-flow present (no unsharp/bloom/grading)
fragment half4 psx_fi_present_quarter_fast_frag(
    QuadOut in                  [[stage_in]],
    texture2d<half> texA        [[texture(0)]],
    texture2d<half> texB        [[texture(1)]],
    texture2d<half> mv_tex      [[texture(2)]],
    texture2d<half> conf_tex    [[texture(3)]],
    constant PSXPostUniforms& u [[buffer(0)]],
    constant uint* scene_cut    [[buffer(1)]],
    uint ql                     [[thread_index_in_quadgroup]])
{
    const bool is_cut = (scene_cut[0] != 0u);
    const bool cut_use_b = (u.smaa_params.z > 0.5f);
    half3 unused_ref;
    float2 unused_uv;
    bool unused_use_a = false;
    half3 rgb = eval_fi_quarter_rgb<false>(in.uv_unit, texA, texB, mv_tex, conf_tex, u,
                                           is_cut, cut_use_b, ql, unused_ref, unused_uv, unused_use_a);
    return half4(saturate(rgb), 1.0h);
}

// Present synthesized midpoint frame (static zones & scene cuts read full-res native_tex;
// moving pixels apply anti-ringing CAS to the half-res MetalFX mid_tex)
fragment half4 psx_fi_present_cut_frag(
    QuadOut in                  [[stage_in]],
    texture2d<half> mid_tex     [[texture(0)]],
    texture2d<half> native_tex  [[texture(1)]],
    texture2d<half> bloom_tex   [[texture(2)]],
    texture2d<half> mv_tex      [[texture(3)]],
    constant PSXPostUniforms& u [[buffer(0)]],
    constant uint* scene_cut    [[buffer(1)]],
    uint ql                     [[thread_index_in_quadgroup]])
{
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    const float2 uv = in.uv_unit;
    const bool is_cut = (scene_cut[0] != 0u);
    const half2 mv0_lane = (ql == 0u) ? mv_tex.sample(s, uv, level(0.0f)).rg : half2(0.0h);
    const half2 mv0_h = quad_broadcast(mv0_lane, 0);
    const bool use_native = is_cut || (mv0_h.x == 0.0h && mv0_h.y == 0.0h);
    half3 rgb = use_native
                    ? native_tex.sample(s, uv).rgb
                    : sample_fi_mid_cas(mid_tex, s, uv, mid_tex.sample(s, uv).rgb, 0.75h);
    // Match psx_present_grade_frag unsharp mask when post_filter == NONE so mid & native
    // frames never alternate sharpness at 120 Hz.
    half sharp = half(u.grade_b.w);
    if (sharp > 0.01h && u.flags.x == 0u) {
        float2 step = use_native
                          ? float2(1.0f / max(float(native_tex.get_width()), 1.0f),
                                   1.0f / max(float(native_tex.get_height()), 1.0f))
                          : float2(1.0f / max(float(mid_tex.get_width()), 1.0f),
                                   1.0f / max(float(mid_tex.get_height()), 1.0f));
        half3 blur = use_native
                         ? 0.25h * (native_tex.sample(s, uv + float2(-step.x, 0.0f)).rgb +
                                    native_tex.sample(s, uv + float2( step.x, 0.0f)).rgb +
                                    native_tex.sample(s, uv + float2(0.0f, -step.y)).rgb +
                                    native_tex.sample(s, uv + float2(0.0f,  step.y)).rgb)
                         : 0.25h * (mid_tex.sample(s, uv + float2(-step.x, 0.0f)).rgb +
                                    mid_tex.sample(s, uv + float2( step.x, 0.0f)).rgb +
                                    mid_tex.sample(s, uv + float2(0.0f, -step.y)).rgb +
                                    mid_tex.sample(s, uv + float2(0.0f,  step.y)).rgb);
        rgb = max(rgb + (rgb - blur) * (sharp * 0.85h), half3(0.0h));
    }
    half bloom_int = half(u.grade_d.x);
    if (bloom_int > 0.001h) {
        rgb += bloom_tex.sample(s, uv).rgb * bloom_int;
    }
    rgb = apply_psx_color_grade(rgb, uv, u);
    return half4(saturate(rgb), 1.0h);
}

// Continuous-phase optical-flow synthesis (any phase t in (0, 0.5) between prev & mid,
// or t in (0.5, 1.0) between mid & cur) for stutter-free 120 Hz ProMotion on 25/30/50/60 FPS games.
// u.adaptive_params = { step_a, step_b, cur_lead, blend_w }
// u.smaa_params     = { 1/mv_w, 1/mv_h, cut_use_b, 0 }
fragment half4 psx_fi_present_quarter_frag(
    QuadOut in                  [[stage_in]],
    texture2d<half> texA        [[texture(0)]],
    texture2d<half> texB        [[texture(1)]],
    texture2d<half> mv_tex      [[texture(2)]],
    texture2d<half> conf_tex    [[texture(3)]],
    texture2d<half> bloom_tex   [[texture(4)]],
    constant PSXPostUniforms& u [[buffer(0)]],
    constant uint* scene_cut    [[buffer(1)]],
    uint ql                     [[thread_index_in_quadgroup]])
{
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    const float2 uv = in.uv_unit;
    const bool is_cut = (scene_cut[0] != 0u);
    const bool cut_use_b = (u.smaa_params.z > 0.5f);
    half3 sharp_ref = half3(0.0h);
    float2 sharp_uv = uv;
    bool sharp_use_a = false;
    half3 rgb = eval_fi_quarter_rgb<true>(uv, texA, texB, mv_tex, conf_tex, u,
                                          is_cut, cut_use_b, ql, sharp_ref, sharp_uv, sharp_use_a);

    half sharp = half(u.grade_b.w);
    if (sharp > 0.01h && u.flags.x == 0u) {
        const bool sample_a = sharp_use_a;
        const float2 step = sample_a
                                ? float2(1.0f / max(float(texA.get_width()), 1.0f),
                                         1.0f / max(float(texA.get_height()), 1.0f))
                                : float2(1.0f / max(float(texB.get_width()), 1.0f),
                                         1.0f / max(float(texB.get_height()), 1.0f));
        const half3 blur = sample_a
                               ? 0.25h * (texA.sample(s, sharp_uv + float2(-step.x, 0.0f)).rgb +
                                          texA.sample(s, sharp_uv + float2( step.x, 0.0f)).rgb +
                                          texA.sample(s, sharp_uv + float2(0.0f, -step.y)).rgb +
                                          texA.sample(s, sharp_uv + float2(0.0f,  step.y)).rgb)
                               : 0.25h * (texB.sample(s, sharp_uv + float2(-step.x, 0.0f)).rgb +
                                          texB.sample(s, sharp_uv + float2( step.x, 0.0f)).rgb +
                                          texB.sample(s, sharp_uv + float2(0.0f, -step.y)).rgb +
                                          texB.sample(s, sharp_uv + float2(0.0f,  step.y)).rgb);
        rgb = max(rgb + (sharp_ref - blur) * (sharp * 0.85h), half3(0.0h));
    }
    half bloom_int = half(u.grade_d.x);
    if (bloom_int > 0.001h) {
        rgb += bloom_tex.sample(s, uv).rgb * bloom_int;
    }
    rgb = apply_psx_color_grade(rgb, uv, u);
    return half4(saturate(rgb), 1.0h);
}

// Single-pass 1/2 color + 1/4 & 1/16 YCoCg chroma-luma feature pyramid using hardware bilinear 2x2 taps
kernel void psx_fi_luma_pyramid_comp(
    texture2d<half, access::sample> src      [[texture(0)]],
    texture2d<half, access::write>  dst4     [[texture(1)]],
    texture2d<half, access::write>  dst16    [[texture(2)]],
    texture2d<half, access::write>  dst_half [[texture(3)]],
    uint2 gid [[thread_position_in_grid]],
    uint2 tid [[thread_position_in_threadgroup]])
{
    threadgroup half4 sh[16][16];
    constexpr sampler lin(coord::pixel, address::clamp_to_edge, filter::linear);
    uint qw = dst4.get_width();
    uint qh = dst4.get_height();
    uint2 cg = min(gid, uint2(max(qw, 1u) - 1u, max(qh, 1u) - 1u));
    float2 cell = float2(float(src.get_width()) / max(float(qw) * 4.0f, 1.0f),
                         float(src.get_height()) / max(float(qh) * 4.0f, 1.0f));
    float2 base = float2(cg * 4u) * cell;
    half4 s00 = src.sample(lin, base + float2(1.0f, 1.0f) * cell);
    half4 s10 = src.sample(lin, base + float2(3.0f, 1.0f) * cell);
    half4 s01 = src.sample(lin, base + float2(1.0f, 3.0f) * cell);
    half4 s11 = src.sample(lin, base + float2(3.0f, 3.0f) * cell);

    uint hw = dst_half.get_width();
    uint hh = dst_half.get_height();
    uint2 hbase = gid * 2u;
    if (hbase.x < hw && hbase.y < hh) {
        dst_half.write(half4(s00.rgb, 1.0h), hbase);
        if (hbase.x + 1u < hw) dst_half.write(half4(s10.rgb, 1.0h), hbase + uint2(1u, 0u));
        if (hbase.y + 1u < hh) dst_half.write(half4(s01.rgb, 1.0h), hbase + uint2(0u, 1u));
        if (hbase.x + 1u < hw && hbase.y + 1u < hh) dst_half.write(half4(s11.rgb, 1.0h), hbase + uint2(1u, 1u));
    }

    half3 avg_rgb = 0.25h * (s00.rgb + s10.rgb + s01.rgb + s11.rgb);
    half4 ycc = fi_rgb_to_ycocg(avg_rgb);
    if (gid.x < qw && gid.y < qh) {
        dst4.write(ycc, gid);
    }

    sh[tid.y][tid.x] = ycc;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if ((tid.x & 3u) == 0u && (tid.y & 3u) == 0u) {
        uint2 g16 = gid >> 2u;
        if (g16.x < dst16.get_width() && g16.y < dst16.get_height()) {
            half4 acc = sh[tid.y][tid.x]     + sh[tid.y][tid.x + 1]     + sh[tid.y][tid.x + 2]     + sh[tid.y][tid.x + 3]
                      + sh[tid.y + 1][tid.x] + sh[tid.y + 1][tid.x + 1] + sh[tid.y + 1][tid.x + 2] + sh[tid.y + 1][tid.x + 3]
                      + sh[tid.y + 2][tid.x] + sh[tid.y + 2][tid.x + 1] + sh[tid.y + 2][tid.x + 2] + sh[tid.y + 2][tid.x + 3]
                      + sh[tid.y + 3][tid.x] + sh[tid.y + 3][tid.x + 1] + sh[tid.y + 3][tid.x + 2] + sh[tid.y + 3][tid.x + 3];
            dst16.write(half4(acc.xyz * 0.0625h, 1.0h), g16);
        }
    }
}

struct PSXFiDepthParams {
    float4 src_uv_rect;      // (u0, v0, uw, vh) inside src_depth
    float4 active_sub_rect;  // (ax0, ay0, aw, ah) inside display viewport [0,1]^2
    float2 dst_inv_size;     // (1/mv_w, 1/mv_h)
    float2 pad;
};

// Conservative 2x2 min-depth downsample from PGXP Depth32Float surface into MetalFX R32Float
// depth input (0.0001 = nearest HUD/foreground, 1.0 = cleared background/letterbox).
kernel void psx_fi_depth_downsample_comp(
    depth2d<float, access::read>    src_depth [[texture(0)]],
    texture2d<float, access::write> dst_depth [[texture(1)]],
    constant PSXFiDepthParams& p              [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    const uint dw = dst_depth.get_width();
    const uint dh = dst_depth.get_height();
    if (gid.x >= dw || gid.y >= dh) return;

    const float2 uv = (float2(gid) + 0.5f) * p.dst_inv_size;
    const float2 a0 = p.active_sub_rect.xy;
    const float2 as = p.active_sub_rect.zw;
    if (uv.x < a0.x || uv.x > a0.x + as.x || uv.y < a0.y || uv.y > a0.y + as.y) {
        dst_depth.write(float4(1.0f, 0.0f, 0.0f, 1.0f), gid);
        return;
    }

    const float2 src_sz = float2(float(src_depth.get_width()), float(src_depth.get_height()));
    const int2 max_valid = int2(max(int(src_depth.get_width()) - 1, 0),
                                max(int(src_depth.get_height()) - 1, 0));
    const float2 min_px = p.src_uv_rect.xy * src_sz;
    const float2 max_px = max(min_px, (p.src_uv_rect.xy + p.src_uv_rect.zw) * src_sz - 1.0f);
    const int2 imin = clamp(int2(floor(min_px)), int2(0), max_valid);
    const int2 imax = max(imin, clamp(int2(floor(max_px)), int2(0), max_valid));

    const float2 rel = (uv - a0) / max(as, float2(1e-5f));
    const float2 c_px = (p.src_uv_rect.xy + rel * p.src_uv_rect.zw) * src_sz - 0.5f;
    const float2 step = 0.25f * p.src_uv_rect.zw * src_sz * p.dst_inv_size / max(as, float2(1e-5f));

    const uint2 p00 = uint2(clamp(int2(round(c_px + float2(-step.x, -step.y))), imin, imax));
    const uint2 p10 = uint2(clamp(int2(round(c_px + float2( step.x, -step.y))), imin, imax));
    const uint2 p01 = uint2(clamp(int2(round(c_px + float2(-step.x,  step.y))), imin, imax));
    const uint2 p11 = uint2(clamp(int2(round(c_px + float2( step.x,  step.y))), imin, imax));
    const float d = clamp(min(min(src_depth.read(p00), src_depth.read(p10)),
                              min(src_depth.read(p01), src_depth.read(p11))), 0.0001f, 1.0f);
    dst_depth.write(float4(d, 0.0f, 0.0f, 1.0f), gid);
}

// Coarse 8x8 YCoCg block matcher at 1/16 res: 2-stage coarse grid (121 pos, 32-px checkerboard SAD) +
// exact 5x3 1-px refinement (15 pos, full 64-px SAD) across [-14, +14] x [-10, +10].
constant uchar kFiCoarseX[11] = { 0u, 3u, 6u, 9u, 12u, 14u, 16u, 19u, 22u, 25u, 28u };

kernel void psx_fi_block_match_coarse_comp(
    texture2d<half, access::read> cur  [[texture(0)]],
    texture2d<half, access::read> prev [[texture(1)]],
    constant PSXFiMatchParams& p       [[buffer(0)]],
    device float2* out_mv              [[buffer(1)]],
    uint2 b        [[threadgroup_position_in_grid]],
    uint2 t        [[thread_position_in_threadgroup]],
    uint li        [[thread_index_in_threadgroup]],
    uint sl        [[thread_index_in_simdgroup]],
    uint sg        [[simdgroup_index_in_threadgroup]],
    uint sg_count  [[simdgroups_per_threadgroup]])
{
    (void)t;
    if (b.x >= p.block_grid.x || b.y >= p.block_grid.y) return;

    threadgroup half4 blk[64];
    threadgroup half4 win[36 * 28];
    threadgroup uint  sg_best[8];
    threadgroup float sg_zsad[8];

    int W = int(p.cur_size.x);
    int H = int(p.cur_size.y);
    int2 orig = int2(b) * 8;

    float zdiff = 0.0f;
    if (li < 64u) {
        int2 cpos = clamp(orig + int2(int(li & 7u), int(li >> 3u)), int2(0), int2(W - 1, H - 1));
        half4 cval = cur.read(uint2(cpos));
        blk[li] = cval;
        zdiff = float(fi_ycocg_dist(cval, prev.read(uint2(cpos))));
    }
    float z_sg = simd_sum(zdiff);
    if (sl == 0u) sg_zsad[sg] = z_sg;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Exact uniform zero-motion early-out: zsad <= 0.10f skips 1008 prev reads & all SAD ops.
    float zsad = 0.0f;
    for (uint i = 0u; i < sg_count; ++i) {
        zsad += sg_zsad[i];
    }
    if (zsad <= 0.10f) {
        if (li == 0u) {
            out_mv[b.y * p.block_grid.x + b.x] = float2(0.0f);
        }
        return;
    }

    for (uint k = li; k < 1008u; k += 128u) {
        int wy = int(k / 36u);
        int wx = int(k - uint(wy) * 36u);
        int2 qpos = clamp(orig + int2(wx - 14, wy - 10), int2(0), int2(W - 1, H - 1));
        win[k] = prev.read(uint2(qpos));
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Stage 1: 11x11 grid spanning [-14, +14] x [-10, +10] using 32-px checkerboard YCoCg SAD
    uint key1 = 0xFFFFFFFFu;
    if (li < 121u) {
        uint gy = li / 11u;
        uint gx = li - gy * 11u;
        uint ox = uint(kFiCoarseX[gx]);
        uint oy = gy * 2u;
        half acc = 0.0h;
        int base = int(oy) * 36 + int(ox);
        for (int y = 0; y < 8; y += 2) {
            int bi0 = y * 8;
            int wi0 = base + y * 36;
            acc += fi_ycocg_dist(blk[bi0],     win[wi0])
                 + fi_ycocg_dist(blk[bi0 + 2], win[wi0 + 2])
                 + fi_ycocg_dist(blk[bi0 + 4], win[wi0 + 4])
                 + fi_ycocg_dist(blk[bi0 + 6], win[wi0 + 6]);
            int bi1 = bi0 + 8;
            int wi1 = wi0 + 36;
            acc += fi_ycocg_dist(blk[bi1 + 1], win[wi1 + 1])
                 + fi_ycocg_dist(blk[bi1 + 3], win[wi1 + 3])
                 + fi_ycocg_dist(blk[bi1 + 5], win[wi1 + 5])
                 + fi_ycocg_dist(blk[bi1 + 7], win[wi1 + 7]);
        }
        float sad1 = float(acc) + 0.003f * float(abs(int(ox) - 14) + abs(int(oy) - 10));
        key1 = (as_type<uint>(sad1) & ~0x3FFu) | (oy << 5u) | ox;
    }
    key1 = simd_min(key1);
    if (sl == 0u) sg_best[sg] = key1;

    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Stage 2: Exact 5x3 1-px local refinement around Stage-1 winner with full 64-px YCoCg SAD
    uint key2 = 0xFFFFFFFFu;
    if (li < 15u) {
        uint best1 = 0xFFFFFFFFu;
        for (uint i = 0u; i < sg_count; ++i) {
            best1 = min(best1, sg_best[i]);
        }
        int best1_x = int(best1 & 31u);
        int best1_y = int((best1 >> 5u) & 31u);
        int ry = int(li / 5u) - 1;
        int rx = int(li % 5u) - 2;
        uint cx = uint(clamp(best1_x + rx, 0, 28));
        uint cy = uint(clamp(best1_y + ry, 0, 20));
        half acc = 0.0h;
        int base = int(cy) * 36 + int(cx);
        for (int y = 0; y < 8; ++y) {
            int bi = y * 8;
            int wi = base + y * 36;
            acc += fi_ycocg_dist(blk[bi],     win[wi])
                 + fi_ycocg_dist(blk[bi + 1], win[wi + 1])
                 + fi_ycocg_dist(blk[bi + 2], win[wi + 2])
                 + fi_ycocg_dist(blk[bi + 3], win[wi + 3])
                 + fi_ycocg_dist(blk[bi + 4], win[wi + 4])
                 + fi_ycocg_dist(blk[bi + 5], win[wi + 5])
                 + fi_ycocg_dist(blk[bi + 6], win[wi + 6])
                 + fi_ycocg_dist(blk[bi + 7], win[wi + 7]);
        }
        float sad2 = float(acc) + 0.003f * float(abs(int(cx) - 14) + abs(int(cy) - 10));
        key2 = (as_type<uint>(sad2) & ~0x3FFu) | (cy << 5u) | cx;
    }
    key2 = simd_min(key2);
    if (sl == 0u) sg_best[sg] = key2;

    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (sg == 0u) {
        uint k2 = simd_min(sl < sg_count ? sg_best[sl] : 0xFFFFFFFFu);
        if (sl == 0u) {
            int dx = int(k2 & 31u) - 14;
            int dy = int((k2 >> 5u) & 31u) - 10;
            float best = as_type<float>(k2 & ~0x3FFu);
            int2 vec = int2(dx, dy);
            if (zsad <= best * 1.04f + 0.10f) {
                vec = int2(0);
            }
            out_mv[b.y * p.block_grid.x + b.x] = float2(vec);
        }
    }
}

// Fine 8x8 YCoCg block matcher at 1/4 res: multi-candidate coarse predictor + 2-stage search
// across [-4, +3] around coarse prediction. Supports both forward (cur->prev) and backward
// (prev->cur via flags bit 0) flow plus calibrated scene-cut detection.
kernel void psx_fi_block_match_fine_comp(
    texture2d<half, access::read> cur  [[texture(0)]],
    texture2d<half, access::read> prev [[texture(1)]],
    constant PSXFiMatchParams& p       [[buffer(0)]],
    device const float2* pred          [[buffer(1)]],
    device float2* out_mv              [[buffer(2)]],
    device atomic_uint* cut_blocks     [[buffer(3)]],
    uint2 b        [[threadgroup_position_in_grid]],
    uint2 t        [[thread_position_in_threadgroup]],
    uint li        [[thread_index_in_threadgroup]],
    uint sl        [[thread_index_in_simdgroup]],
    uint sg        [[simdgroup_index_in_threadgroup]],
    uint sg_count  [[simdgroups_per_threadgroup]])
{
    (void)t;
    if (b.x >= p.block_grid.x || b.y >= p.block_grid.y) return;

    threadgroup half4 blk[64];
    threadgroup half4 win[16 * 16];
    threadgroup uint  sg_best[4];
    threadgroup float sg_zsad[4];
    threadgroup float sg_cand[4][4];

    int W = int(p.cur_size.x);
    int H = int(p.cur_size.y);
    int2 orig = int2(b) * 8;

    int2 cpos = clamp(orig + int2(int(li & 7u), int(li >> 3u)), int2(0), int2(W - 1, H - 1));
    half4 cval = cur.read(uint2(cpos));
    blk[li] = cval;
    float z_sg = simd_sum(float(fi_ycocg_dist(cval, prev.read(uint2(cpos)))));
    if (sl == 0u) sg_zsad[sg] = z_sg;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float zsad = 0.0f;
    for (uint i = 0u; i < sg_count; ++i) {
        zsad += sg_zsad[i];
    }
    if (zsad <= 0.10f) {
        if (li == 0u) {
            out_mv[b.y * p.block_grid.x + b.x] = float2(0.0f);
        }
        return;
    }

    int2 pred_off = int2(0);
    if (p.pred_grid.x > 0u && p.pred_grid.y > 0u) {
        const float pred_scale = ((p.flags & 1u) != 0u) ? -4.0f : 4.0f;
        uint stride = max(p.pred_stride, 1u);
        uint2 pb = min(b / stride, p.pred_grid - 1u);
        uint2 rem = b - pb * stride;
        int hx = clamp(int(pb.x) + ((rem.x * 2u < stride) ? -1 : 1), 0, int(p.pred_grid.x) - 1);
        int hy = clamp(int(pb.y) + ((rem.y * 2u < stride) ? -1 : 1), 0, int(p.pred_grid.y) - 1);
        int2 raw_c[4];
        raw_c[0] = int2(round(pred[pb.y * p.pred_grid.x + pb.x] * pred_scale));
        raw_c[1] = int2(round(pred[pb.y * p.pred_grid.x + uint(hx)] * pred_scale));
        raw_c[2] = int2(round(pred[uint(hy) * p.pred_grid.x + pb.x] * pred_scale));
        raw_c[3] = int2(round(pred[uint(hy) * p.pred_grid.x + uint(hx)] * pred_scale));

        int2 cands[4];
        uint n_cand = 0u;
        for (uint i = 0u; i < 4u; ++i) {
            int2 c = raw_c[i];
            if (c.x == 0 && c.y == 0) continue;
            bool dup = false;
            for (uint j = 0u; j < n_cand; ++j) {
                if (cands[j].x == c.x && cands[j].y == c.y) {
                    dup = true;
                    break;
                }
            }
            if (!dup) {
                cands[n_cand++] = c;
            }
        }

        if (n_cand > 0u) {
            for (uint ci = 0u; ci < n_cand; ++ci) {
                int2 qpos = clamp(cpos + cands[ci], int2(0), int2(W - 1, H - 1));
                float d_sg = simd_sum(float(fi_ycocg_dist(cval, prev.read(uint2(qpos)))));
                if (sl == 0u) sg_cand[ci][sg] = d_sg;
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);

            float best_psad = zsad;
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
        }
    }

    for (uint k = li; k < 256u; k += 64u) {
        int wx = int(k & 15u);
        int wy = int(k >> 4u);
        int2 qpos = clamp(orig + pred_off + int2(wx - 4, wy - 4), int2(0), int2(W - 1, H - 1));
        win[k] = prev.read(uint2(qpos));
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Stage 1: 5x5 grid at 2-px stride ({0,2,4,6,7}) using 32-px checkerboard YCoCg SAD
    uint key1 = 0xFFFFFFFFu;
    if (li < 25u) {
        uint gy = li / 5u;
        uint gx = li - gy * 5u;
        uint ox = min(gx * 2u, 7u);
        uint oy = min(gy * 2u, 7u);
        half acc = 0.0h;
        int base = int(oy) * 16 + int(ox);
        for (int y = 0; y < 8; y += 2) {
            int bi0 = y * 8;
            int wi0 = base + y * 16;
            acc += fi_ycocg_dist(blk[bi0],     win[wi0])
                 + fi_ycocg_dist(blk[bi0 + 2], win[wi0 + 2])
                 + fi_ycocg_dist(blk[bi0 + 4], win[wi0 + 4])
                 + fi_ycocg_dist(blk[bi0 + 6], win[wi0 + 6]);
            int bi1 = bi0 + 8;
            int wi1 = wi0 + 16;
            acc += fi_ycocg_dist(blk[bi1 + 1], win[wi1 + 1])
                 + fi_ycocg_dist(blk[bi1 + 3], win[wi1 + 3])
                 + fi_ycocg_dist(blk[bi1 + 5], win[wi1 + 5])
                 + fi_ycocg_dist(blk[bi1 + 7], win[wi1 + 7]);
        }
        float sad1 = float(acc);
        key1 = (as_type<uint>(sad1) & ~0x3FFu) | (oy << 5u) | ox;
    }
    key1 = simd_min(key1);
    if (sl == 0u) sg_best[sg] = key1;

    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Stage 2: Exact 3x3 1-px local refinement around Stage-1 winner with full 64-px YCoCg SAD
    uint key2 = 0xFFFFFFFFu;
    if (li < 9u) {
        uint best1 = 0xFFFFFFFFu;
        for (uint i = 0u; i < sg_count; ++i) {
            best1 = min(best1, sg_best[i]);
        }
        int best1_x = int(best1 & 31u);
        int best1_y = int((best1 >> 5u) & 31u);
        int ry = int(li / 3u) - 1;
        int rx = int(li % 3u) - 1;
        uint cx = uint(clamp(best1_x + rx, 0, 7));
        uint cy = uint(clamp(best1_y + ry, 0, 7));
        half acc = 0.0h;
        int base = int(cy) * 16 + int(cx);
        for (int y = 0; y < 8; ++y) {
            int bi = y * 8;
            int wi = base + y * 16;
            acc += fi_ycocg_dist(blk[bi],     win[wi])
                 + fi_ycocg_dist(blk[bi + 1], win[wi + 1])
                 + fi_ycocg_dist(blk[bi + 2], win[wi + 2])
                 + fi_ycocg_dist(blk[bi + 3], win[wi + 3])
                 + fi_ycocg_dist(blk[bi + 4], win[wi + 4])
                 + fi_ycocg_dist(blk[bi + 5], win[wi + 5])
                 + fi_ycocg_dist(blk[bi + 6], win[wi + 6])
                 + fi_ycocg_dist(blk[bi + 7], win[wi + 7]);
        }
        float sad2 = float(acc);
        key2 = (as_type<uint>(sad2) & ~0x3FFu) | (cy << 5u) | cx;
    }
    key2 = simd_min(key2);
    if (sl == 0u) sg_best[sg] = key2;

    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (sg == 0u) {
        uint k2 = simd_min(sl < sg_count ? sg_best[sl] : 0xFFFFFFFFu);
        if (sl == 0u) {
            int dx = int(k2 & 31u) - 4;
            int dy = int((k2 >> 5u) & 31u) - 4;
            float best = as_type<float>(k2 & ~0x3FFu);
            int2 vec = pred_off + int2(dx, dy);
            if (zsad <= best * 1.04f + 0.10f) {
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

// Fine 4x4 YCoCg sub-block refinement + exact 2D parabolic sub-pixel precision.
// 1 threadgroup (32 threads = 1 Apple Silicon SIMD group) per 4x4 block: barrier-free single-SIMD
// reductions, paired 32-lane candidate evaluation (100% SIMD occupancy vs 50%), exhaustive 5x5
// ([-2,+2]) 16-px YCoCg SAD, and register-only simd_shuffle parabolic fit (1 barrier total vs 4).
kernel void psx_fi_refine_4x4_comp(
    texture2d<half, access::read> cur  [[texture(0)]],
    texture2d<half, access::read> prev [[texture(1)]],
    constant PSXFiMatchParams& p       [[buffer(0)]],
    device const float2* fine8_mv      [[buffer(1)]],
    device float2* out_mv4             [[buffer(2)]],
    uint2 b        [[threadgroup_position_in_grid]],
    uint  li       [[thread_index_in_threadgroup]],
    uint  sl       [[thread_index_in_simdgroup]],
    uint  sg       [[simdgroup_index_in_threadgroup]],
    uint  sg_count [[simdgroups_per_threadgroup]],
    uint  sg_size  [[threads_per_simdgroup]])
{
    if (b.x >= p.block_grid.x || b.y >= p.block_grid.y) return;

    threadgroup half4 blk[16];
    threadgroup half4 win[64];
    threadgroup float sh_sad[25];
    threadgroup float sg_zsad[4];
    threadgroup float sg_cand[4][4];
    threadgroup uint  sg_best[4];

    const bool single_sg = (sg_count == 1u && sg_size == 32u);
    int2 maxP = int2(max(int(p.cur_size.x), 1) - 1, max(int(p.cur_size.y), 1) - 1);
    int2 orig = int2(b) * 4;

    int2 cpos = clamp(orig + int2(int(li & 3u), int((li >> 2u) & 3u)), int2(0), maxP);
    half4 cval = half4(0.0h);
    float zdiff = 0.0f;
    if (li < 16u) {
        cval = cur.read(uint2(cpos));
        blk[li] = cval;
        zdiff = float(fi_ycocg_dist(cval, prev.read(uint2(cpos))));
    }
    float z_sg = simd_sum(zdiff);
    float zsad = z_sg;
    if (!single_sg) {
        if (sl == 0u) sg_zsad[sg] = z_sg;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        zsad = 0.0f;
        for (uint i = 0u; i < sg_count; ++i) {
            zsad += sg_zsad[i];
        }
    }
    if (zsad <= 0.025f) {
        if (li == 0u) {
            out_mv4[b.y * p.block_grid.x + b.x] = float2(0.0f);
        }
        return;
    }

    int2 pred_off = int2(0);
    if (p.pred_grid.x > 0u && p.pred_grid.y > 0u) {
        uint2 pb = min(b >> 1u, p.pred_grid - 1u);
        int hx = clamp(int(pb.x) + (((b.x & 1u) == 0u) ? -1 : 1), 0, int(p.pred_grid.x) - 1);
        int hy = clamp(int(pb.y) + (((b.y & 1u) == 0u) ? -1 : 1), 0, int(p.pred_grid.y) - 1);
        int2 raw_c[4];
        raw_c[0] = int2(round(fine8_mv[pb.y * p.pred_grid.x + pb.x]));
        raw_c[1] = int2(round(fine8_mv[pb.y * p.pred_grid.x + uint(hx)]));
        raw_c[2] = int2(round(fine8_mv[uint(hy) * p.pred_grid.x + pb.x]));
        raw_c[3] = int2(round(fine8_mv[uint(hy) * p.pred_grid.x + uint(hx)]));

        int2 cands[4];
        uint n_cand = 0u;
        for (uint i = 0u; i < 4u; ++i) {
            int2 c = raw_c[i];
            if (c.x == 0 && c.y == 0) continue;
            bool dup = false;
            for (uint j = 0u; j < n_cand; ++j) {
                if (cands[j].x == c.x && cands[j].y == c.y) {
                    dup = true;
                    break;
                }
            }
            if (!dup) {
                cands[n_cand++] = c;
            }
        }

        if (n_cand > 0u) {
            float best_psad = zsad;
            if (single_sg) {
                // Evaluate 2 candidates concurrently across lanes 0..15 and 16..31 (100% SIMD, 0 barriers)
                uint pix = li & 15u;
                int2 ppos = clamp(orig + int2(int(pix & 3u), int((pix >> 2u) & 3u)), int2(0), maxP);
                half4 pval = simd_shuffle(cval, ushort(pix));
                bool is_hi = (li >= 16u);
                for (uint ci = 0u; ci < n_cand; ci += 2u) {
                    bool has_second = (ci + 1u < n_cand);
                    float d = 0.0f;
                    if (!is_hi || has_second) {
                        int2 cand = is_hi ? cands[ci + 1u] : cands[ci];
                        int2 qpos = clamp(ppos + cand, int2(0), maxP);
                        d = float(fi_ycocg_dist(pval, prev.read(uint2(qpos))));
                    }
                    d += simd_shuffle_xor(d, ushort(1));
                    d += simd_shuffle_xor(d, ushort(2));
                    d += simd_shuffle_xor(d, ushort(4));
                    d += simd_shuffle_xor(d, ushort(8));
                    float psad0 = simd_shuffle(d, ushort(0));
                    if (psad0 < best_psad) {
                        best_psad = psad0;
                        pred_off = cands[ci];
                    }
                    if (has_second) {
                        float psad1 = simd_shuffle(d, ushort(16));
                        if (psad1 < best_psad) {
                            best_psad = psad1;
                            pred_off = cands[ci + 1u];
                        }
                    }
                }
            } else {
                for (uint ci = 0u; ci < n_cand; ++ci) {
                    float d = 0.0f;
                    if (li < 16u) {
                        int2 qpos = clamp(cpos + cands[ci], int2(0), maxP);
                        d = float(fi_ycocg_dist(cval, prev.read(uint2(qpos))));
                    }
                    float d_sg = simd_sum(d);
                    if (sl == 0u) sg_cand[ci][sg] = d_sg;
                }
                threadgroup_barrier(mem_flags::mem_threadgroup);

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
            }
        }
    }

    for (uint k = li; k < 64u; k += 32u) {
        int wx = int(k & 7u);
        int wy = int(k >> 3u);
        int2 qpos = clamp(orig + pred_off + int2(wx - 2, wy - 2), int2(0), maxP);
        win[k] = prev.read(uint2(qpos));
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint key = 0xFFFFFFFFu;
    float sad = 0.0f;
    if (li < 25u) {
        uint oy = li / 5u;
        uint ox = li - oy * 5u;
        half acc = 0.0h;
        int base = int(oy) * 8 + int(ox);
        for (int y = 0; y < 4; ++y) {
            int bi = y * 4;
            int wi = base + y * 8;
            acc += fi_ycocg_dist(blk[bi],     win[wi])
                 + fi_ycocg_dist(blk[bi + 1], win[wi + 1])
                 + fi_ycocg_dist(blk[bi + 2], win[wi + 2])
                 + fi_ycocg_dist(blk[bi + 3], win[wi + 3]);
        }
        sad = float(acc);
        if (!single_sg) {
            sh_sad[li] = sad;
        }
        key = (as_type<uint>(sad) & ~0x3FFu) | (oy << 5u) | ox;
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
            for (uint i = 0u; i < sg_count; ++i) {
                k_best = min(k_best, sg_best[i]);
            }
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
        int2 vec = pred_off + int2(int(bestOx) - 2, int(bestOy) - 2);

        if ((vec.x != 0 || vec.y != 0) && zsad <= bestSad * 1.04f + 0.025f) {
            out_mv4[b.y * p.block_grid.x + b.x] = float2(0.0f);
            return;
        }
        if (vec.x == 0 && vec.y == 0 && zsad <= 0.06f) {
            out_mv4[b.y * p.block_grid.x + b.x] = float2(0.0f);
            return;
        }

        // Exact 2D parabolic sub-pixel fit over the 5x5 SAD neighborhood (zero extra texture reads)
        float subX = 0.0f;
        if (bestOx > 0u && bestOx < 4u) {
            float dX = cL - 2.0f * bestSad + cR;
            if (dX > 1e-4f && cL >= bestSad && cR >= bestSad) {
                subX = clamp(0.5f * (cL - cR) / dX, -0.5f, 0.5f);
            }
        }
        float subY = 0.0f;
        if (bestOy > 0u && bestOy < 4u) {
            float dY = cU - 2.0f * bestSad + cD;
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

static inline float fi_corner_photo_err(
    texture2d<half, access::sample> prev_l4,
    float2 gid_c,
    half4 c0,
    half4 cx,
    half4 cy,
    float2 v)
{
    constexpr sampler s_lin(coord::pixel, address::clamp_to_edge, filter::linear);
    float2 q0 = gid_c + v;
    half e = fi_ycocg_dist(c0, prev_l4.sample(s_lin, q0))
           + 0.5h * fi_ycocg_dist(cx, prev_l4.sample(s_lin, q0 + float2(1.0f, 0.0f)))
           + 0.5h * fi_ycocg_dist(cy, prev_l4.sample(s_lin, q0 + float2(0.0f, 1.0f)));
    return float(e);
}

static inline float2 fi_sample_grid_bilinear_cached(
    device const float2* grid,
    int gx, int gy,
    const threadgroup float2* tg_grid,
    int tg_dim,
    int2 tg_lo,
    float2 q_px,
    float inv_block_size)
{
    float2 fp = q_px * inv_block_size - 0.5f;
    int2 maxG = int2(max(gx, 1) - 1, max(gy, 1) - 1);
    int2 p0 = clamp(int2(floor(fp)), int2(0), maxG);
    int2 p1 = min(p0 + 1, maxG);
    float2 fr = clamp(fp - float2(p0), 0.0f, 1.0f);
    int2 tg_hi = tg_lo + int2(tg_dim - 1);
    float2 a, b, c, d;
    if (p0.x >= tg_lo.x && p1.x <= tg_hi.x && p0.y >= tg_lo.y && p1.y <= tg_hi.y) {
        int2 q0 = p0 - tg_lo;
        int2 q1 = p1 - tg_lo;
        int r0 = q0.y * tg_dim;
        int r1 = q1.y * tg_dim;
        a = tg_grid[r0 + q0.x];
        b = tg_grid[r0 + q1.x];
        c = tg_grid[r1 + q0.x];
        d = tg_grid[r1 + q1.x];
    } else {
        a = grid[p0.y * gx + p0.x];
        b = grid[p0.y * gx + p1.x];
        c = grid[p1.y * gx + p0.x];
        d = grid[p1.y * gx + p1.x];
    }
    return mix(mix(a, b, fr.x), mix(c, d, fr.x), fr.y);
}

// Spatial 3x3 Vector Median Filter (VMF) on 4x4 sub-pixel blocks + coherent-neighbor smoothing +
// sub-pixel YCoCg edge-stopping bilateral upsampling into RG16Float motionTexture +
// bidirectional forward-backward occlusion/disocclusion confidence map (RG8Unorm conf_tex).
kernel void psx_fi_upsample_mv_comp(
    device const float2* fine4_mv          [[buffer(0)]],
    device const float2* bwd_mv            [[buffer(1)]],
    device const uint*   cut_blocks        [[buffer(2)]],
    device uint*         scene_cut         [[buffer(3)]],
    constant PSXFiUpsampleParams& up       [[buffer(4)]],
    texture2d<half, access::write>  mv_tex [[texture(0)]],
    texture2d<half, access::read>   cur_l4 [[texture(1)]],
    texture2d<half, access::sample> prev_l4 [[texture(2)]],
    texture2d<half, access::write>  conf_tex [[texture(3)]],
    uint2 gid [[thread_position_in_grid]],
    uint2 tid [[thread_position_in_threadgroup]],
    uint2 tg  [[threadgroup_position_in_grid]],
    uint  li  [[thread_index_in_threadgroup]])
{
    uint mw = up.mv_size.x, mh = up.mv_size.y;
    uint bx4 = up.fine4_grid.x, by4 = up.fine4_grid.y;
    if (gid.x == 0u && gid.y == 0u) {
        uint total8 = max(up.fine8_grid.x * up.fine8_grid.y, 1u);
        scene_cut[0] = (cut_blocks[0] * 100u >= total8 * 45u) ? 1u : 0u;
    }

    threadgroup float2 raw_mv[8][8];
    threadgroup float2 filt_mv[6][6];
    threadgroup float2 tg_bwd[36];
    threadgroup half4  tg_cur[18][18];
    threadgroup half   tg_diff[18][18];

    int bx8i = int(up.fine8_grid.x);
    int by8i = int(up.fine8_grid.y);
    int2 maxB4 = int2(max(int(bx4), 1) - 1, max(int(by4), 1) - 1);
    int2 maxB8 = int2(max(bx8i, 1) - 1, max(by8i, 1) - 1);
    int2 maxP  = int2(max(int(mw), 1) - 1,  max(int(mh), 1) - 1);
    int2 baseB = int2(tg) * 4;
    int2 lo4   = baseB - int2(2, 2);
    int2 lo8   = int2(tg) * 2 - int2(2, 2);

    // Stage 1: Cooperatively load 8x8 raw 4x4-block MVs, 6x6 backward 8x8-block MVs, and 18x18 YCoCg/diff halo
    // (all 256 threads participate before any gid bounds return to keep barriers uniform).
    if (li < 64u) {
        uint ry = li >> 3u;
        uint rx = li & 7u;
        int2 cb = clamp(lo4 + int2(int(rx), int(ry)), int2(0), maxB4);
        raw_mv[ry][rx] = fine4_mv[cb.y * int(bx4) + cb.x];
    }
    if (li >= 64u && li < 100u) {
        uint bi = li - 64u;
        uint by = bi / 6u;
        uint bx = bi - by * 6u;
        int2 cb8 = clamp(lo8 + int2(int(bx), int(by)), int2(0), maxB8);
        tg_bwd[bi] = bwd_mv[cb8.y * bx8i + cb8.x];
    }
    constexpr sampler s_near(coord::pixel, address::clamp_to_edge, filter::nearest);
    int2 baseP = int2(tg) * 16 - int2(1, 1);
    for (uint k = li; k < 324u; k += 256u) {
        uint dy = k / 18u;
        uint dx = k - dy * 18u;
        int2 pp = clamp(baseP + int2(int(dx), int(dy)), int2(0), maxP);
        half4 cv = cur_l4.read(uint2(pp));
        half4 pv = prev_l4.sample(s_near, float2(pp) + 0.5f);
        tg_cur[dy][dx] = cv;
        tg_diff[dy][dx] = fi_ycocg_dist(cv, pv);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Stage 2: 3x3 L1 Vector Median Filter + coherent-neighbor smoothing on the 6x6 block grid.
    if (li < 36u) {
        uint fy = li / 6u;
        uint fx = li - fy * 6u;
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
            if (cost < med_cost) {
                med_cost = cost;
                med_idx = i;
            }
        }

        float2 vc = v[4];
        float tol_c = max(1.5f, 0.25f * (abs(vc.x) + abs(vc.y)));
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
            float tol_m = max(1.5f, 0.25f * (abs(anchor.x) + abs(anchor.y)));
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
            out_v = (3.0f * anchor + sum_coh) / (3.0f + float(cnt_coh));
            if ((abs(out_v.x) + abs(out_v.y)) < 0.06f) {
                out_v = float2(0.0f);
            }
        }
        filt_mv[fy][fx] = out_v;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (gid.x >= mw || gid.y >= mh) return;

    // Stage 3: 3x3 temporal YCoCg diff & spatial contrast check
    half d_max3x3 = 0.0h;
    half c_min = 1.0h;
    half c_max = 0.0h;
    for (uint oy = 0u; oy < 3u; ++oy) {
        for (uint ox = 0u; ox < 3u; ++ox) {
            d_max3x3 = max(d_max3x3, tg_diff[tid.y + oy][tid.x + ox]);
            half cv = tg_cur[tid.y + oy][tid.x + ox].x;
            c_min = min(c_min, cv);
            c_max = max(c_max, cv);
        }
    }

    float2 fpos = (float2(gid) + 0.5f) * 0.25f - 0.5f;
    int2 p0 = clamp(int2(floor(fpos)), int2(0), maxB4);
    int2 p1 = min(p0 + 1, maxB4);
    float2 frac = clamp(fpos - float2(p0), 0.0f, 1.0f);
    int2 f0 = clamp(p0 - (baseB - 1), int2(0), int2(5));
    int2 f1 = clamp(p1 - (baseB - 1), int2(0), int2(5));

    float2 v00 = filt_mv[f0.y][f0.x];
    float2 v10 = filt_mv[f0.y][f1.x];
    float2 v01 = filt_mv[f1.y][f0.x];
    float2 v11 = filt_mv[f1.y][f1.x];

    bool all_zero = (abs(v00.x) + abs(v00.y) + abs(v10.x) + abs(v10.y)
                   + abs(v01.x) + abs(v01.y) + abs(v11.x) + abs(v11.y)) == 0.0f;
    if (d_max3x3 < 0.010h && (all_zero || (c_max - c_min) > 0.035h)) {
        mv_tex.write(half4(0.0h), gid);
        conf_tex.write(half4(0.0h, 0.0h, 0.0h, 1.0h), gid);
        return;
    }

    float spread = max(max(abs(v10.x - v00.x) + abs(v10.y - v00.y),
                           abs(v01.x - v00.x) + abs(v01.y - v00.y)),
                       abs(v11.x - v00.x) + abs(v11.y - v00.y));
    float2 gid_c = float2(gid) + 0.5f;
    half4 c0 = tg_cur[tid.y + 1u][tid.x + 1u];
    half4 cx = tg_cur[tid.y + 1u][tid.x + 2u];
    half4 cy = tg_cur[tid.y + 2u][tid.x + 1u];
    float2 mv;
    if (spread <= 1.0f) {
        mv = mix(mix(v00, v10, frac.x), mix(v01, v11, frac.x), frac.y);
    } else {
        // Sub-pixel YCoCg edge-stopping bilateral upsample on silhouettes
        float e00 = fi_corner_photo_err(prev_l4, gid_c, c0, cx, cy, v00);
        float e10 = (v10.x == v00.x && v10.y == v00.y)
                        ? e00
                        : fi_corner_photo_err(prev_l4, gid_c, c0, cx, cy, v10);
        float e01 = (v01.x == v00.x && v01.y == v00.y)
                        ? e00
                        : ((v01.x == v10.x && v01.y == v10.y)
                               ? e10
                               : fi_corner_photo_err(prev_l4, gid_c, c0, cx, cy, v01));
        float e11 = (v11.x == v00.x && v11.y == v00.y)
                        ? e00
                        : ((v11.x == v10.x && v11.y == v10.y)
                               ? e10
                               : ((v11.x == v01.x && v11.y == v01.y)
                                      ? e01
                                      : fi_corner_photo_err(prev_l4, gid_c, c0, cx, cy, v11)));

        float s00 = max((1.0f - frac.x) * (1.0f - frac.y), 0.02f);
        float s10 = max(frac.x * (1.0f - frac.y), 0.02f);
        float s01 = max((1.0f - frac.x) * frac.y, 0.02f);
        float s11 = max(frac.x * frac.y, 0.02f);

        float w00 = s00 / (e00 * e00 + 0.0005f);
        float w10 = s10 / (e10 * e10 + 0.0005f);
        float w01 = s01 / (e01 * e01 + 0.0005f);
        float w11 = s11 / (e11 * e11 + 0.0005f);
        mv = (w00 * v00 + w10 * v10 + w01 * v01 + w11 * v11) / (w00 + w10 + w01 + w11);
    }

    // Bidirectional forward-backward consistency check (cur->prev vs prev->cur) using threadgroup-cached tiles
    float2 mv_b_here = fi_sample_grid_bilinear_cached(bwd_mv, bx8i, by8i, tg_bwd, 6, lo8, gid_c, 0.125f);
    float2 mv_b_at_prev = fi_sample_grid_bilinear_cached(bwd_mv, bx8i, by8i, tg_bwd, 6, lo8, gid_c + mv, 0.125f);
    float fb_err_cur = length(mv + mv_b_at_prev);
    float fb_tol_cur = max(1.75f, 0.28f * (length(mv) + length(mv_b_at_prev)));
    half disocc_cur = saturate(half((fb_err_cur - fb_tol_cur) * 0.35f));

    // Prevent moving foreground MV bleed onto disoccluded static background in MetalFX input
    if (spread > 1.0f && disocc_cur > 0.5h && (abs(mv.x) + abs(mv.y)) > 0.5f) {
        float e_mv = fi_corner_photo_err(prev_l4, gid_c, c0, cx, cy, mv);
        float e_z  = fi_corner_photo_err(prev_l4, gid_c, c0, cx, cy, float2(0.0f));
        if (e_z < e_mv * 0.5f) {
            mv = float2(0.0f);
            fb_err_cur = length(mv_b_here);
            fb_tol_cur = max(1.75f, 0.28f * fb_err_cur);
            disocc_cur = saturate(half((fb_err_cur - fb_tol_cur) * 0.35f));
        }
    }

    float2 mv_f_at_cur = fi_sample_grid_bilinear_cached(fine4_mv, int(bx4), int(by4), &raw_mv[0][0], 8, lo4, gid_c + mv_b_here, 0.25f);
    float fb_err_prev = length(mv_b_here + mv_f_at_cur);
    float fb_tol_prev = max(1.75f, 0.28f * (length(mv_b_here) + length(mv_f_at_cur)));
    half occ_prev = saturate(half((fb_err_prev - fb_tol_prev) * 0.35f));

    conf_tex.write(half4(disocc_cur, occ_prev, 0.0h, 1.0h), gid);
    if (abs(mv.x) < 0.002f && abs(mv.y) < 0.002f) {
        mv_tex.write(half4(0.001h, 0.0h, 0.0h, 0.0h), gid);
    } else {
        mv_tex.write(half4(half(mv.x), half(mv.y), 0.0h, 0.0h), gid);
    }
}
