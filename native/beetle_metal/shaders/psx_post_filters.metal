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
// 9. Full-Resolution t-Space Optical-Flow Frame Interpolation
//    - Wide [-24,+24]x[-12,+12] 1/16 coarse YCoCg search + global pan mode
//    - Symmetric forward & backward 8x8 + 4x4 parabolic sub-pixel refinement
//    - Midpoint (t=0.5) forward-backward splatting + background hole-fill
//    - Single-pass full-res synthesis (zero half-res downscale, zero double-warp)
// ============================================================================

struct PSXFiMatchParams {
    uint2 cur_size;
    uint2 block_grid;
    uint2 pred_grid;
    uint  pred_stride;
    uint  flags; // bit 0: backward flow (prev->cur), bit 1: skip cut_blocks atomic
};

struct PSXFiUpsampleParams {
    uint2 mv_size;
    uint2 fine4_grid;
    uint2 fine8_grid;
    uint  flags; // bit 0: skip meta_out write (backward pass)
    uint  pad1;
};

struct PSXFiFrameMeta {
    uint   scene_cut;
    uint   pad0;
    float2 global_mv;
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

static inline half fi_rgb_err(half3 a, half3 b) {
    half3 d = abs(a - b);
    half luma_d = dot(d, half3(0.299h, 0.587h, 0.114h));
    half max_d  = max(d.r, max(d.g, d.b));
    return 0.5h * (luma_d + max_d);
}

static inline float2 fi_vec_median(thread const float2* nb, uint cnt, float2 fallback) {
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
// Outputs out_edge_c = max channel range across the 5 taps for edge-locked synthesis.
static inline half3 sample_fi_bicubic_5tap(
    texture2d<half> tex,
    sampler s_lin,
    float2 uv,
    half3 center_rgb,
    float2 tex_size,
    float2 tex_inv,
    thread half& out_edge_c)
{
    const float2 pos = uv * tex_size - 0.5f;
    const float2 f = fract(pos);
    const bool fx_sub = (min(f.x, 1.0f - f.x) >= 0.06f);
    const bool fy_sub = (min(f.y, 1.0f - f.y) >= 0.06f);
    // Nearly pixel-centered: already 100% sharp; flag high edge contrast to stay on crisp anchor.
    if (!fx_sub && !fy_sub) {
        out_edge_c = 1.0h;
        return center_rgb;
    }

    const float2 p0 = (floor(pos) + 0.5f) * tex_inv;
    const float2 f2 = f * f;
    const float2 f3 = f2 * f;
    // Catmull-Rom 1D weights
    const float2 w0 = f2 - 0.5f * (f3 + f);
    const float2 w1 = 1.5f * f3 - 2.5f * f2 + 1.0f;
    const float2 w3 = 0.5f * (f3 - f2);
    const float2 w2 = 1.0f - w0 - w1 - w3;

    const float2 w12 = w1 + w2;
    const float2 o12 = w2 / max(w12, float2(1e-4f));
    const float2 uv_c = p0 + o12 * tex_inv;

    if (fx_sub && !fy_sub) {
        // Pure horizontal pan fast-path: 3-tap 1D Catmull-Rom (-40% texture taps)
        const float2 uv_l = float2(p0.x - tex_inv.x, uv_c.y);
        const float2 uv_r = float2(p0.x + 2.0f * tex_inv.x, uv_c.y);
        const half3 s_c = tex.sample(s_lin, clamp(uv_c, 0.0f, 1.0f)).rgb;
        const half3 s_l = tex.sample(s_lin, clamp(uv_l, 0.0f, 1.0f)).rgb;
        const half3 s_r = tex.sample(s_lin, clamp(uv_r, 0.0f, 1.0f)).rgb;
        const half wc = half(w12.x);
        const half wl = half(w0.x);
        const half wr = half(w3.x);
        const half3 bic = (s_c * wc + s_l * wl + s_r * wr) / max(wc + wl + wr, half(1e-4h));
        const half3 mn = min(s_c, min(s_l, s_r));
        const half3 mx = max(s_c, max(s_l, s_r));
        const half3 rng = mx - mn;
        out_edge_c = max(rng.r, max(rng.g, rng.b));
        return clamp(bic, mn, mx);
    }
    if (!fx_sub && fy_sub) {
        // Pure vertical pan fast-path: 3-tap 1D Catmull-Rom (-40% texture taps)
        const float2 uv_t = float2(uv_c.x, p0.y - tex_inv.y);
        const float2 uv_b = float2(uv_c.x, p0.y + 2.0f * tex_inv.y);
        const half3 s_c = tex.sample(s_lin, clamp(uv_c, 0.0f, 1.0f)).rgb;
        const half3 s_t = tex.sample(s_lin, clamp(uv_t, 0.0f, 1.0f)).rgb;
        const half3 s_b = tex.sample(s_lin, clamp(uv_b, 0.0f, 1.0f)).rgb;
        const half wc = half(w12.y);
        const half wt = half(w0.y);
        const half wb = half(w3.y);
        const half3 bic = (s_c * wc + s_t * wt + s_b * wb) / max(wc + wt + wb, half(1e-4h));
        const half3 mn = min(s_c, min(s_t, s_b));
        const half3 mx = max(s_c, max(s_t, s_b));
        const half3 rng = mx - mn;
        out_edge_c = max(rng.r, max(rng.g, rng.b));
        return clamp(bic, mn, mx);
    }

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

static inline float2 fi_sample_mid_mv(
    texture2d<half> mvMidTex,
    texture2d<half> confMidTex,
    sampler s_lin,
    sampler s_near,
    float2 uv_m,
    thread half4& out_conf)
{
    out_conf = confMidTex.sample(s_near, uv_m, level(0.0f));
    return (out_conf.a > 0.75h)
        ? float2(mvMidTex.sample(s_lin, uv_m, level(0.0f)).rg)
        : float2(mvMidTex.sample(s_near, uv_m, level(0.0f)).rg);
}

// Single-pass continuous-phase (t in (0,1)) full-resolution synthesizer operating in t-space:
// u.adaptive_params = { t, 1.0 - t, t - 0.5, 0.0 }
// u.smaa_params     = { 1/mv_w, 1/mv_h, 1/work_w, 1/work_h }
template <bool kWantSharp>
static inline half3 eval_fi_fullres_rgb(
    float2 uv,
    texture2d<half> texPrev,
    texture2d<half> texCurr,
    texture2d<half> mvMidTex,
    texture2d<half> confMidTex,
    constant PSXPostUniforms& u,
    constant PSXFiFrameMeta* meta,
    thread half3& out_sharp_ref,
    thread float2& out_sharp_uv,
    thread bool& out_sharp_use_prev)
{
    constexpr sampler s_lin(coord::normalized, filter::linear, address::clamp_to_edge);
    constexpr sampler s_near(coord::normalized, filter::nearest, address::clamp_to_edge);

    const float  t         = u.adaptive_params.x;
    const float  one_m_t   = u.adaptive_params.y;
    const float  t_m_half  = u.adaptive_params.z;
    const float2 mv_inv    = u.smaa_params.xy;
    const float2 work_inv  = u.smaa_params.zw;
    const float2 tex_size  = float2(float(max(texCurr.get_width(), 1u)),
                                    float(max(texCurr.get_height(), 1u)));
    const bool   anchor_curr = (t >= 0.5f);
    out_sharp_use_prev = !anchor_curr;

    if (meta[0].scene_cut != 0u) {
        const half3 rgb = anchor_curr ? texCurr.sample(s_lin, uv).rgb : texPrev.sample(s_lin, uv).rgb;
        if (kWantSharp) {
            out_sharp_ref = rgb;
            out_sharp_uv = uv;
        }
        return rgb;
    }

    const float2 gmv = meta[0].global_mv;
    const bool   has_pan = (abs(gmv.x) + abs(gmv.y)) >= 0.5f;
    const float2 gv_uv = clamp(gmv * mv_inv, float2(-0.26f), float2(0.26f));

    // Unified local t-space projection: sample unprojected uv first, then project along local
    // velocity v_u (not gmv) when t != 0.5 so distant towers, hedges, and foreground sprites
    // stay locked to their own depth plane instead of drifting with background grass speed.
    half4 conf_u;
    const float2 v_u = fi_sample_mid_mv(mvMidTex, confMidTex, s_lin, s_near, uv, conf_u);

    // Pure static early-out (SIMD-uniform so quad_shuffle_xor below remains legal)
    if (!has_pan && simd_all(v_u.x == 0.0f && v_u.y == 0.0f)) {
        const half3 rgb = anchor_curr ? texCurr.sample(s_lin, uv).rgb : texPrev.sample(s_lin, uv).rgb;
        if (kWantSharp) {
            out_sharp_ref = rgb;
            out_sharp_uv = uv;
        }
        return rgb;
    }

    half4 conf0;
    float2 v0;
    bool v0_coherent = true;
    bool primary_is_fg = false;
    if (abs(t_m_half) > 0.02f && (abs(v_u.x) + abs(v_u.y)) >= 0.5f) {
        const float2 vu_uv_p = clamp(v_u * mv_inv, float2(-0.26f), float2(0.26f));
        const float2 uv_mid0 = clamp(uv + t_m_half * vu_uv_p, 0.0f, 1.0f);
        v0 = fi_sample_mid_mv(mvMidTex, confMidTex, s_lin, s_near, uv_mid0, conf0);
        v0_coherent = (length(v0 - v_u) <= max(3.5f, 0.25f * length(v_u)));
        if (!v0_coherent && has_pan && length(v_u - gmv) > 2.5f && length(v_u) < 2.5f) {
            v0 = v_u;
            conf0 = conf_u;
            v0_coherent = true;
            primary_is_fg = true;
        } else if (has_pan && length(v0 - gmv) > 2.5f && v0_coherent) {
            primary_is_fg = true;
        }
    } else {
        v0 = v_u;
        conf0 = conf_u;
        v0_coherent = true;
        primary_is_fg = has_pan && (length(v_u - gmv) > 2.5f);
    }

    const float2 v0_uv = clamp(v0 * mv_inv, float2(-0.26f), float2(0.26f));
    const float2 uv_p0 = uv + t * v0_uv;
    const float2 uv_c0 = uv - one_m_t * v0_uv;
    const bool in_p0 = (uv_p0.x >= 0.0f && uv_p0.x <= 1.0f && uv_p0.y >= 0.0f && uv_p0.y <= 1.0f);
    const bool in_c0 = (uv_c0.x >= 0.0f && uv_c0.x <= 1.0f && uv_c0.y >= 0.0f && uv_c0.y <= 1.0f);
    const half3 p0 = texPrev.sample(s_lin, clamp(uv_p0, 0.0f, 1.0f)).rgb;
    const half3 c0 = texCurr.sample(s_lin, clamp(uv_c0, 0.0f, 1.0f)).rgb;
    const half err0 = fi_rgb_err(p0, c0);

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
    const bool v0_is_disocc = v0_coherent &&
                              ((conf0.x > 0.5h && conf0.y < 0.25h) ||
                               (conf0.y > 0.5h && conf0.x < 0.25h));

    // Secondary probes strictly gated and suppressed on confirmed disocclusions
    if (!v0_is_disocc && (err0 > 0.030h || conf0.b < 0.45h) && (has_pan || (abs(v0.x) + abs(v0.y)) > 0.01f)) {
        // Candidate 1: reuse unprojected v_u already in registers (0 extra mvMidTex fetch)
        if ((abs(v_u.x - bestV.x) + abs(v_u.y - bestV.y)) > 0.5f) {
            const float2 vu_uv = clamp(v_u * mv_inv, float2(-0.26f), float2(0.26f));
            const float2 uv_pu = uv + t * vu_uv;
            const float2 uv_cu = uv - one_m_t * vu_uv;
            const bool in_pu = (uv_pu.x >= 0.0f && uv_pu.x <= 1.0f && uv_pu.y >= 0.0f && uv_pu.y <= 1.0f);
            const bool in_cu = (uv_cu.x >= 0.0f && uv_cu.x <= 1.0f && uv_cu.y >= 0.0f && uv_cu.y <= 1.0f);
            const half3 pu = texPrev.sample(s_lin, clamp(uv_pu, 0.0f, 1.0f)).rgb;
            const half3 cu = texCurr.sample(s_lin, clamp(uv_cu, 0.0f, 1.0f)).rgb;
            const half erru = fi_rgb_err(pu, cu);
            if (erru <= 0.055h && erru < bestErr * 0.80h && (conf_u.b >= 0.35h || erru < 0.025h)) {
                bestV = v_u; bestVuv = vu_uv;
                bestP = pu; bestC = cu; bestErr = erru; bestConf = conf_u;
                bestInP = in_pu; bestInC = in_cu;
                bestUvP = uv_pu; bestUvC = uv_cu;
            }
        }

        // Candidate 2: global-projected mid lookup when local v_u differed from gmv
        if (bestErr > 0.035h && abs(t_m_half) > 0.02f && has_pan && !primary_is_fg &&
            (abs(v_u.x - gmv.x) + abs(v_u.y - gmv.y)) > 0.5f) {
            const float2 uv_mid_g = clamp(uv + t_m_half * gv_uv, 0.0f, 1.0f);
            half4 conf1;
            const float2 v1 = fi_sample_mid_mv(mvMidTex, confMidTex, s_lin, s_near, uv_mid_g, conf1);
            if ((abs(v1.x - bestV.x) + abs(v1.y - bestV.y)) > 0.5f) {
                const float2 v1_uv = clamp(v1 * mv_inv, float2(-0.26f), float2(0.26f));
                const float2 uv_p1 = uv + t * v1_uv;
                const float2 uv_c1 = uv - one_m_t * v1_uv;
                const bool in_p1 = (uv_p1.x >= 0.0f && uv_p1.x <= 1.0f && uv_p1.y >= 0.0f && uv_p1.y <= 1.0f);
                const bool in_c1 = (uv_c1.x >= 0.0f && uv_c1.x <= 1.0f && uv_c1.y >= 0.0f && uv_c1.y <= 1.0f);
                const half3 p1 = texPrev.sample(s_lin, clamp(uv_p1, 0.0f, 1.0f)).rgb;
                const half3 c1 = texCurr.sample(s_lin, clamp(uv_c1, 0.0f, 1.0f)).rgb;
                const half err1 = fi_rgb_err(p1, c1);
                if (err1 <= 0.055h && err1 < bestErr * 0.80h && (conf1.b >= 0.35h || err1 < 0.025h)) {
                    bestV = v1; bestVuv = v1_uv;
                    bestP = p1; bestC = c1; bestErr = err1; bestConf = conf1;
                    bestInP = in_p1; bestInC = in_c1;
                    bestUvP = uv_p1; bestUvC = uv_c1;
                }
            }
        }

        // Candidate 3: pure global pan fallback
        if (bestErr > 0.050h && has_pan && !is_fg_pixel && (abs(gmv.x - bestV.x) + abs(gmv.y - bestV.y)) > 0.5f) {
            const float2 uv_pg = uv + t * gv_uv;
            const float2 uv_cg = uv - one_m_t * gv_uv;
            const bool in_pg = (uv_pg.x >= 0.0f && uv_pg.x <= 1.0f && uv_pg.y >= 0.0f && uv_pg.y <= 1.0f);
            const bool in_cg = (uv_cg.x >= 0.0f && uv_cg.x <= 1.0f && uv_cg.y >= 0.0f && uv_cg.y <= 1.0f);
            if (in_pg && in_cg) {
                const half3 pg = texPrev.sample(s_lin, uv_pg).rgb;
                const half3 cg = texCurr.sample(s_lin, uv_cg).rgb;
                const half errg = fi_rgb_err(pg, cg);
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

    // Unified single-exit anchor selection (no early returns so quad_shuffle_xor stays SIMD-uniform)
    const float2 uv_cam_p = uv + t * gv_uv;
    const float2 uv_cam_c = uv - one_m_t * gv_uv;
    const bool cam_in_p = (uv_cam_p.x >= 0.0f && uv_cam_p.x <= 1.0f && uv_cam_p.y >= 0.0f && uv_cam_p.y <= 1.0f);
    const bool cam_in_c = (uv_cam_c.x >= 0.0f && uv_cam_c.x <= 1.0f && uv_cam_c.y >= 0.0f && uv_cam_c.y <= 1.0f);
    const bool v0_is_gmv = ((abs(v0.x - gmv.x) + abs(v0.y - gmv.y)) < 0.01f);

    const bool has_valid_match = (bestConf.b >= 0.35h && bestErr <= 0.062h) ||
                                 (bestConf.b >= 0.18h && bestErr <= 0.038h) ||
                                 (bestErr <= 0.020h && bestInP && bestInC);
    const half4 eff_conf = has_valid_match ? bestConf : conf0;
    const bool is_bg_vec = (length(bestV - gmv) <= 3.5f);
    const bool disocc_cur = (is_bg_vec || bestErr > 0.035h || !has_valid_match) &&
                            (eff_conf.x > 0.5h && eff_conf.y < 0.25h) &&
                            (has_valid_match ? bestInC : cam_in_c);
    const bool disocc_prev = (is_bg_vec || bestErr > 0.035h || !has_valid_match) &&
                             (eff_conf.y > 0.5h && eff_conf.x < 0.25h) &&
                             (has_valid_match ? bestInP : cam_in_p);

    const half s_nr  = half(smoothstep(0.32f, 0.68f, t));
    const half s_far = anchor_curr ? (1.0h - s_nr) : s_nr;

    bool   sel_curr = anchor_curr;
    float2 sel_uv = uv;
    half3  sel_rgb = half3(0.0h);
    half3  sel_far_rgb = half3(0.0h);
    half   sel_far_w = 0.0h;
    bool   sel_skip_bic = false;

    if (!bestInP && bestInC) {
        // Screen-border OOB: sole in-bounds anchor
        sel_curr = true;
        sel_uv = clamp(bestUvC, 0.0f, 1.0f);
        sel_rgb = bestC;
    } else if (!bestInC && bestInP) {
        sel_curr = false;
        sel_uv = clamp(bestUvP, 0.0f, 1.0f);
        sel_rgb = bestP;
    } else if (disocc_cur) {
        // Clean disocclusion: preserve conf0 flags even when secondary probes failed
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
            // Pure static pixel in mixed tile: preserve smooth 120 Hz fades
            sel_curr = anchor_curr;
            sel_uv = clamp(anchor_curr ? bestUvC : bestUvP, 0.0f, 1.0f);
            sel_rgb = mix(bestP, bestC, half(t));
            sel_skip_bic = true;
        } else {
            // Moving matched pixel: C0 continuous temporal interpolation (Dec 23 fluidity),
            // fading cleanly to single crisp anchor on slight misalignment (0.025..0.060h)
            sel_curr = anchor_curr;
            sel_uv = clamp(anchor_curr ? bestUvC : bestUvP, 0.0f, 1.0f);
            sel_rgb = anchor_curr ? bestC : bestP;
            sel_far_rgb = anchor_curr ? bestP : bestC;
            const half align_w = (1.0h - smoothstep(0.025h, 0.060h, bestErr))
                               * smoothstep(0.15h, 0.40h, bestConf.b);
            sel_far_w = (anchor_curr ? half(one_m_t) : half(t)) * align_w;
        }
    } else if (is_fg_pixel) {
        // Foreground/parallax pixel with lower confidence: keep coherent trajectory bestV instead
        // of freezing to uv, and cross-fade gently over t in (0.32, 0.68) only when color agrees.
        const bool keep_v = v0_coherent || (length(bestV) <= 2.5f);
        if (keep_v) {
            const bool pick_curr = (anchor_curr && bestInC) || (!bestInP && bestInC);
            sel_curr = pick_curr;
            sel_uv = clamp(pick_curr ? bestUvC : bestUvP, 0.0f, 1.0f);
            sel_rgb = pick_curr ? bestC : bestP;
            if (bestInP && bestInC && s_far > 0.01h) {
                sel_far_rgb = pick_curr ? bestP : bestC;
                sel_far_w = s_far * (1.0h - smoothstep(0.06h, 0.16h, bestErr));
            }
        } else {
            sel_curr = anchor_curr;
            sel_uv = uv;
            sel_rgb = anchor_curr ? texCurr.sample(s_lin, uv).rgb : texPrev.sample(s_lin, uv).rgb;
            if (s_far > 0.01h) {
                const half3 opp_rgb = anchor_curr ? texPrev.sample(s_lin, uv).rgb : texCurr.sample(s_lin, uv).rgb;
                const half err_nr = fi_rgb_err(sel_rgb, opp_rgb);
                sel_far_rgb = opp_rgb;
                sel_far_w = s_far * (1.0h - smoothstep(0.06h, 0.16h, err_nr));
            }
        }
    } else {
        // Unreliable flow / non-rigid animation / incoming text: camera-compensated anchor
        // with color-gated S-curve blend across t=0.50 to remove 25 Hz pose pop.
        const bool pick_curr = (anchor_curr && cam_in_c) || (!cam_in_p && cam_in_c);
        if (pick_curr) {
            sel_curr = true;
            sel_uv = clamp(uv_cam_c, 0.0f, 1.0f);
            sel_rgb = v0_is_gmv ? c0 : texCurr.sample(s_lin, sel_uv).rgb;
            if (cam_in_p && s_far > 0.01h) {
                const half3 opp_rgb = v0_is_gmv ? p0 : texPrev.sample(s_lin, clamp(uv_cam_p, 0.0f, 1.0f)).rgb;
                sel_far_rgb = opp_rgb;
                sel_far_w = s_far * (1.0h - smoothstep(0.06h, 0.16h, fi_rgb_err(sel_rgb, opp_rgb)));
            }
        } else {
            sel_curr = false;
            sel_uv = clamp(uv_cam_p, 0.0f, 1.0f);
            sel_rgb = v0_is_gmv ? p0 : texPrev.sample(s_lin, sel_uv).rgb;
            if (cam_in_c && s_far > 0.01h) {
                const half3 opp_rgb = v0_is_gmv ? c0 : texCurr.sample(s_lin, clamp(uv_cam_c, 0.0f, 1.0f)).rgb;
                sel_far_rgb = opp_rgb;
                sel_far_w = s_far * (1.0h - smoothstep(0.06h, 0.16h, fi_rgb_err(sel_rgb, opp_rgb)));
            }
        }
    }

    // Unified tail: edge-adaptive 3/5-tap Catmull-Rom bicubic (zero bilinear blur on textured surfaces,
    // zero extra taps on truly flat sky/black bars)
    const half4 a4 = half4(sel_rgb, 0.0h);
    const half3 ax = quad_shuffle_xor(a4, ushort(1)).rgb;
    const half3 ay = quad_shuffle_xor(a4, ushort(2)).rgb;
    const half3 ad = quad_shuffle_xor(a4, ushort(3)).rgb;
    const half3 qmn = min(min(sel_rgb, ax), min(ay, ad));
    const half3 qmx = max(max(sel_rgb, ax), max(ay, ad));
    const half  q_edge = max(qmx.r - qmn.r, max(qmx.g - qmn.g, qmx.b - qmn.b));

    half3 out_rgb = sel_rgb;
    const bool want_bic = !sel_skip_bic && (q_edge >= 0.008h);
    if (!simd_all(!want_bic)) {
        if (want_bic) {
            half bic_edge = 0.0h;
            out_rgb = sel_curr
                ? sample_fi_bicubic_5tap(texCurr, s_lin, sel_uv, sel_rgb, tex_size, work_inv, bic_edge)
                : sample_fi_bicubic_5tap(texPrev, s_lin, sel_uv, sel_rgb, tex_size, work_inv, bic_edge);
            (void)bic_edge;
        }
    }

    if (sel_far_w > 0.005h) {
        // Detail-preserving C0 temporal blend: transfers full Catmull-Rom micro-contrast
        // (out_rgb - sel_rgb) onto continuous mix(sel_rgb, sel_far_rgb, sel_far_w) with 0 extra taps!
        out_rgb = saturate(fma(sel_far_w, sel_far_rgb - sel_rgb, out_rgb));
    }

    if (kWantSharp) {
        out_sharp_ref = out_rgb;
        out_sharp_uv = sel_uv;
        out_sharp_use_prev = !sel_curr;
    }
    return out_rgb;
}

// Ultra-lean neutral full-res t-space optical-flow present (no unsharp/bloom/grading)
fragment half4 psx_fi_present_fullres_fast_frag(
    QuadOut in                     [[stage_in]],
    texture2d<half> texPrev        [[texture(0)]],
    texture2d<half> texCurr        [[texture(1)]],
    texture2d<half> mvMidTex       [[texture(2)]],
    texture2d<half> confMidTex     [[texture(3)]],
    constant PSXPostUniforms& u    [[buffer(0)]],
    constant PSXFiFrameMeta* meta  [[buffer(1)]])
{
    half3 unused_ref;
    float2 unused_uv;
    bool unused_use_prev = false;
    half3 rgb = eval_fi_fullres_rgb<false>(in.uv_unit, texPrev, texCurr, mvMidTex, confMidTex,
                                           u, meta, unused_ref, unused_uv, unused_use_prev);
    return half4(saturate(rgb), 1.0h);
}

// Full-res t-space optical-flow present with optional unsharp, bloom & color grading
fragment half4 psx_fi_present_fullres_frag(
    QuadOut in                     [[stage_in]],
    texture2d<half> texPrev        [[texture(0)]],
    texture2d<half> texCurr        [[texture(1)]],
    texture2d<half> mvMidTex       [[texture(2)]],
    texture2d<half> confMidTex     [[texture(3)]],
    texture2d<half> bloom_tex      [[texture(4)]],
    constant PSXPostUniforms& u    [[buffer(0)]],
    constant PSXFiFrameMeta* meta  [[buffer(1)]])
{
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    const float2 uv = in.uv_unit;
    half3 sharp_ref = half3(0.0h);
    float2 sharp_uv = uv;
    bool sharp_use_prev = false;
    half3 rgb = eval_fi_fullres_rgb<true>(uv, texPrev, texCurr, mvMidTex, confMidTex,
                                          u, meta, sharp_ref, sharp_uv, sharp_use_prev);

    half sharp = half(u.grade_b.w);
    if (sharp > 0.01h && u.flags.x == 0u) {
        const float2 step = u.smaa_params.zw;
        const half3 blur = sharp_use_prev
                               ? 0.25h * (texPrev.sample(s, sharp_uv + float2(-step.x, 0.0f)).rgb +
                                          texPrev.sample(s, sharp_uv + float2( step.x, 0.0f)).rgb +
                                          texPrev.sample(s, sharp_uv + float2(0.0f, -step.y)).rgb +
                                          texPrev.sample(s, sharp_uv + float2(0.0f,  step.y)).rgb)
                               : 0.25h * (texCurr.sample(s, sharp_uv + float2(-step.x, 0.0f)).rgb +
                                          texCurr.sample(s, sharp_uv + float2( step.x, 0.0f)).rgb +
                                          texCurr.sample(s, sharp_uv + float2(0.0f, -step.y)).rgb +
                                          texCurr.sample(s, sharp_uv + float2(0.0f,  step.y)).rgb);
        rgb = max(rgb + (sharp_ref - blur) * (sharp * 0.85h), half3(0.0h));
    }
    half bloom_int = half(u.grade_d.x);
    if (bloom_int > 0.001h) {
        rgb += bloom_tex.sample(s, uv).rgb * bloom_int;
    }
    rgb = apply_psx_color_grade(rgb, uv, u);
    return half4(saturate(rgb), 1.0h);
}

// Single-pass 1/4 & 1/16 YCoCg chroma-luma feature pyramid using hardware bilinear 2x2 taps
kernel void psx_fi_luma_pyramid_comp(
    texture2d<half, access::sample> src   [[texture(0)]],
    texture2d<half, access::write>  dst4  [[texture(1)]],
    texture2d<half, access::write>  dst16 [[texture(2)]],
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

    // Coarse 8x8 YCoCg block matcher at 1/16 res spanning [-32,+32] x [-12,+12]
    // ([-128,+128] x [-48,+48] mv4 px = +/-512 full-res px/frame).
    // Writes float4(dx, dy, best_sad, blk_var).
kernel void psx_fi_block_match_coarse_comp(
    texture2d<half, access::read> cur  [[texture(0)]],
    texture2d<half, access::read> prev [[texture(1)]],
    constant PSXFiMatchParams& p       [[buffer(0)]],
    device float4* out_mv              [[buffer(1)]],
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
    threadgroup half4 win[72 * 32];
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
        int2 cpos = clamp(orig + int2(int(li & 7u), int(li >> 3u)), int2(0), int2(W - 1, H - 1));
        cval = cur.read(uint2(cpos));
        blk[li] = cval;
        csum = float3(cval.xyz);
        zdiff = float(fi_ycocg_dist(cval, prev.read(uint2(cpos))));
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
        float3 d = abs(float3(cval.xyz) - mean);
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

    // Zero-motion early-out ONLY on textured static blocks; flat blocks flow through
    // coarse_smooth so pans never punch (0,0) holes into smooth grass, walls, or signs.
    if (zsad <= 0.02f && blk_var >= 0.025f) {
        if (li == 0u) {
            out_mv[b.y * p.block_grid.x + b.x] = float4(0.0f, 0.0f, zsad, blk_var);
        }
        return;
    }

    for (uint k = li; k < 2304u; k += 128u) {
        int wy = int(k / 72u);
        int wx = int(k - uint(wy) * 72u);
        int2 qpos = clamp(orig + int2(wx - 32, wy - 12), int2(0), int2(W - 1, H - 1));
        win[k] = prev.read(uint2(qpos));
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Stage 1: Exact step-2 33x13 grid (429 positions) covering [-32,+32] x [-12,+12]
    // Bit-packing: ox in [0..64] (7 bits, 0x7F), oy in [0..24] (5 bits, 0x1F << 7) -> mask ~0xFFFu.
    uint key1 = 0xFFFFFFFFu;
    for (uint idx = li; idx < 429u; idx += 128u) {
        uint gy = idx / 33u;
        uint gx = idx - gy * 33u;
        uint ox = gx * 2u;
        uint oy = gy * 2u;
        half acc = 0.0h;
        int base = int(oy) * 72 + int(ox);
        for (int y = 0; y < 8; y += 2) {
            int bi0 = y * 8;
            int wi0 = base + y * 72;
            acc += fi_ycocg_dist(blk[bi0],     win[wi0])
                 + fi_ycocg_dist(blk[bi0 + 2], win[wi0 + 2])
                 + fi_ycocg_dist(blk[bi0 + 4], win[wi0 + 4])
                 + fi_ycocg_dist(blk[bi0 + 6], win[wi0 + 6]);
            int bi1 = bi0 + 8;
            int wi1 = wi0 + 72;
            acc += fi_ycocg_dist(blk[bi1 + 1], win[wi1 + 1])
                 + fi_ycocg_dist(blk[bi1 + 3], win[wi1 + 3])
                 + fi_ycocg_dist(blk[bi1 + 5], win[wi1 + 5])
                 + fi_ycocg_dist(blk[bi1 + 7], win[wi1 + 7]);
        }
        float sad1 = float(acc) + 0.0005f * float(abs(int(ox) - 32) + abs(int(oy) - 12));
        uint k1 = (as_type<uint>(sad1) & ~0xFFFu) | (oy << 7u) | ox;
        key1 = min(key1, k1);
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
        int best1_x = int(best1 & 0x7Fu);
        int best1_y = int((best1 >> 7u) & 0x1Fu);
        int ry = int(li / 3u) - 1;
        int rx = int(li % 3u) - 1;
        uint cx = uint(clamp(best1_x + rx, 0, 64));
        uint cy = uint(clamp(best1_y + ry, 0, 24));
        half acc = 0.0h;
        int base = int(cy) * 72 + int(cx);
        for (int y = 0; y < 8; ++y) {
            int bi = y * 8;
            int wi = base + y * 72;
            acc += fi_ycocg_dist(blk[bi],     win[wi])
                 + fi_ycocg_dist(blk[bi + 1], win[wi + 1])
                 + fi_ycocg_dist(blk[bi + 2], win[wi + 2])
                 + fi_ycocg_dist(blk[bi + 3], win[wi + 3])
                 + fi_ycocg_dist(blk[bi + 4], win[wi + 4])
                 + fi_ycocg_dist(blk[bi + 5], win[wi + 5])
                 + fi_ycocg_dist(blk[bi + 6], win[wi + 6])
                 + fi_ycocg_dist(blk[bi + 7], win[wi + 7]);
        }
        float sad2 = float(acc) + 0.0005f * float(abs(int(cx) - 32) + abs(int(cy) - 12));
        key2 = (as_type<uint>(sad2) & ~0xFFFu) | (cy << 7u) | cx;
    }
    key2 = simd_min(key2);
    if (sl == 0u) sg_best[sg] = key2;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (sg == 0u) {
        uint k2 = simd_min(sl < sg_count ? sg_best[sl] : 0xFFFFFFFFu);
        if (sl == 0u) {
            int dx = int(k2 & 0x7Fu) - 32;
            int dy = int((k2 >> 7u) & 0x1Fu) - 12;
            float best = as_type<float>(k2 & ~0xFFFu);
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
// coarse VMF (fills flat/poorly-matched blocks from confident neighbors or global pan vector).
kernel void psx_fi_coarse_smooth_comp(
    constant PSXFiMatchParams& p   [[buffer(0)]],
    device const float4* raw_mv    [[buffer(1)]],
    device float2* smooth_mv       [[buffer(2)]],
    device float2* global_mv_out   [[buffer(3)]],
    uint li       [[thread_index_in_threadgroup]],
    uint sl       [[thread_index_in_simdgroup]],
    uint sg       [[simdgroup_index_in_threadgroup]],
    uint sg_count [[simdgroups_per_threadgroup]])
{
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
        float4 entry = raw_mv[i];
        sh[i] = entry;
        bool valid = (entry.w >= 0.018f && entry.z < 14.0f);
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

    // Step A: RANSAC-style mode for dominant camera motion (in coarse 1/16 units)
    if (tg_n_tex > 0u && tg_n_mov * 4u >= tg_n_tex) {
        uint best_cnt = 0u;
        float2 best_sum = float2(0.0f);
        for (uint i = li; i < N; i += 256u) {
            float4 e = sh[i];
            if (e.w < 0.018f || e.z >= 14.0f || (abs(e.x) + abs(e.y)) < 1.0f) continue;
            uint cnt = 0u;
            float2 svec = float2(0.0f);
            for (uint j = 0u; j < N; ++j) {
                float4 o = sh[j];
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
            uint wi = wk & 0xFFu;
            uint wc = th_cnt[wi];
            tg_global_c = (wc * 4u >= tg_n_tex) ? (th_sum[wi] / float(wc)) : float2(0.0f);
            global_mv_out[0] = tg_global_c * 4.0f; // mv4 units
        }
    } else if (li == 0u) {
        global_mv_out[0] = float2(0.0f);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Step B: 3x3 confidence-aware coarse VMF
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
            int ny = cy + dy;
            if (ny < 0 || ny >= int(by)) continue;
            for (int dx = -1; dx <= 1; ++dx) {
                int nx = cx + dx;
                if (nx < 0 || nx >= int(bx)) continue;
                uint ni = uint(ny) * bx + uint(nx);
                if (ni >= N) continue;
                float4 e = sh[ni];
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
            smooth_mv[i] = fi_vec_median(nb, nb_cnt, g_c);
        }
    }
}

// Fine 8x8 YCoCg block matcher at 1/4 res: global pan prior + multi-candidate coarse predictor +
// 2-stage search across [-4,+3]. Supports forward (cur->prev) and backward (prev->cur) flow.
kernel void psx_fi_block_match_fine_comp(
    texture2d<half, access::read> cur  [[texture(0)]],
    texture2d<half, access::read> prev [[texture(1)]],
    constant PSXFiMatchParams& p       [[buffer(0)]],
    device const float2* pred          [[buffer(1)]],
    device float2* out_mv              [[buffer(2)]],
    device atomic_uint* cut_blocks     [[buffer(3)]],
    device const float2* global_mv_buf [[buffer(4)]],
    device const float4* raw_pred      [[buffer(5)]],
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
    threadgroup float3 sg_mean[4];
    threadgroup float sg_var[4];
    threadgroup float sg_cand[8][4];
    threadgroup float tg_best;
    threadgroup int2  tg_vec;

    const int W = int(p.cur_size.x);
    const int H = int(p.cur_size.y);
    const int2 orig = int2(b) * 8;

    const int2 cpos = clamp(orig + int2(int(li & 7u), int(li >> 3u)), int2(0), int2(W - 1, H - 1));
    const half4 cval = cur.read(uint2(cpos));
    blk[li] = cval;
    const float z_sg = simd_sum(float(fi_ycocg_dist(cval, prev.read(uint2(cpos)))));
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

    float3 vd = abs(float3(cval.xyz) - mean);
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

    int2 cands[8];
    uint n_cand = 0u;
    if (gmv_i.x != 0 || gmv_i.y != 0) {
        cands[n_cand++] = gmv_i;
    }
    if ((abs(gmv.x) + abs(gmv.y)) >= 4.0f) {
        int2 half_gmv = int2(round(gmv * 0.5f));
        if ((half_gmv.x != 0 || half_gmv.y != 0) &&
            (half_gmv.x != gmv_i.x || half_gmv.y != gmv_i.y)) {
            cands[n_cand++] = half_gmv;
        }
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
        int2 raw_c[5];
        raw_c[0] = int2(round(pred[pb.y * p.pred_grid.x + pb.x] * pred_scale));
        raw_c[1] = int2(round(pred[pb.y * p.pred_grid.x + uint(hx)] * pred_scale));
        raw_c[2] = int2(round(pred[uint(hy) * p.pred_grid.x + pb.x] * pred_scale));
        raw_c[3] = int2(round(pred[uint(hy) * p.pred_grid.x + uint(hx)] * pred_scale));
        const float4 raw_e = raw_pred[pb.y * p.pred_grid.x + pb.x];
        raw_c[4] = (raw_e.w >= 0.018f && raw_e.z < 14.0f)
                       ? int2(round(raw_e.xy * pred_scale))
                       : int2(0);
        for (uint i = 0u; i < 5u; ++i) {
            int2 c = raw_c[i];
            if (c.x == 0 && c.y == 0) continue;
            bool dup = false;
            for (uint j = 0u; j < n_cand; ++j) {
                if (cands[j].x == c.x && cands[j].y == c.y) { dup = true; break; }
            }
            if (!dup && n_cand < 8u) {
                cands[n_cand++] = c;
            }
        }
    }

    // Safe static early-out only when global motion is zero and no non-zero candidate exists
    if (zsad <= 0.025f && !has_gmv && n_cand == 0u) {
        if (li == 0u) {
            out_mv[b.y * p.block_grid.x + b.x] = float2(0.0f);
        }
        return;
    }

    int2 pred_off = int2(0);
    if (n_cand > 0u) {
        for (uint ci = 0u; ci < n_cand; ++ci) {
            int2 qpos = clamp(cpos + cands[ci], int2(0), int2(W - 1, H - 1));
            float d_sg = simd_sum(float(fi_ycocg_dist(cval, prev.read(uint2(qpos)))));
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
        float sad1 = float(acc) + 0.015f * float(abs(int(ox) - 4) + abs(int(oy) - 4));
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
        float sad2 = float(acc) + 0.015f * float(abs(int(cx) - 4) + abs(int(cy) - 4));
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
            if (!has_gmv) {
                if (zsad <= best * 1.03f + 0.06f) {
                    vec = int2(0);
                    best = zsad;
                }
            } else if (blk_var >= 0.015f && zsad < best * 0.90f) {
                vec = int2(0);
                best = zsad;
            }
            tg_vec = vec;
            tg_best = best;
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Zero-centered local rescue for disagreeing foreground blocks during pan (saves limbs/wings/tail/HUD)
    const bool need_zero_rescue = has_gmv && (pred_off.x != 0 || pred_off.y != 0) && (tg_best > 2.2f);
    if (need_zero_rescue) {
        for (uint k = li; k < 256u; k += 64u) {
            int wx = int(k & 15u);
            int wy = int(k >> 4u);
            int2 qpos = clamp(orig + int2(wx - 4, wy - 4), int2(0), int2(W - 1, H - 1));
            win[k] = prev.read(uint2(qpos));
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        uint key1_0 = 0xFFFFFFFFu;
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
            float sad1 = float(acc) + 0.015f * float(abs(int(ox) - 4) + abs(int(oy) - 4));
            key1_0 = (as_type<uint>(sad1) & ~0x3FFu) | (oy << 5u) | ox;
        }
        key1_0 = simd_min(key1_0);
        if (sl == 0u) sg_best[sg] = key1_0;
        threadgroup_barrier(mem_flags::mem_threadgroup);

        uint key2_0 = 0xFFFFFFFFu;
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
            float sad2 = float(acc) + 0.015f * float(abs(int(cx) - 4) + abs(int(cy) - 4));
            key2_0 = (as_type<uint>(sad2) & ~0x3FFu) | (cy << 5u) | cx;
        }
        key2_0 = simd_min(key2_0);
        if (sl == 0u) sg_best[sg] = key2_0;
        threadgroup_barrier(mem_flags::mem_threadgroup);

        if (sg == 0u) {
            uint k2_0 = simd_min(sl < sg_count ? sg_best[sl] : 0xFFFFFFFFu);
            if (sl == 0u) {
                int dx0 = int(k2_0 & 31u) - 4;
                int dy0 = int((k2_0 >> 5u) & 31u) - 4;
                float best0 = as_type<float>(k2_0 & ~0x3FFu);
                if (best0 < tg_best * 0.96f) {
                    tg_vec = int2(dx0, dy0);
                    tg_best = best0;
                }
                if (blk_var >= 0.015f && zsad < tg_best * 0.90f) {
                    tg_vec = int2(0);
                    tg_best = zsad;
                }
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    if (sg == 0u && sl == 0u) {
        out_mv[b.y * p.block_grid.x + b.x] = float2(tg_vec);
        if (((p.flags & 2u) == 0u) && (tg_best * (1.0f / 64.0f)) > 0.19f) {
            atomic_fetch_add_explicit(cut_blocks, 1u, memory_order_relaxed);
        }
    }
}

// Fine 4x4 YCoCg sub-block refinement + exact 2D parabolic sub-pixel precision (fwd & bwd).
// 1 threadgroup (32 threads = 1 Apple Silicon SIMD group) per 4x4 block.
kernel void psx_fi_refine_4x4_comp(
    texture2d<half, access::read> cur  [[texture(0)]],
    texture2d<half, access::read> prev [[texture(1)]],
    constant PSXFiMatchParams& p       [[buffer(0)]],
    device const float2* fine8_mv      [[buffer(1)]],
    device float2* out_mv4             [[buffer(2)]],
    device const float2* global_mv_buf [[buffer(3)]],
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
    threadgroup float3 sg_mean[4];
    threadgroup float sg_var[4];
    threadgroup float sg_cand[5][4];
    threadgroup uint  sg_best[4];
    threadgroup float tg_bestSad;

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
            int2 c = int2(round(raw_f[i]));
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
        zdiff = float(fi_ycocg_dist(cval, prev.read(uint2(cpos))));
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
        float3 d = abs(float3(cval.xyz) - mean);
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
                if (psad0 < best_psad) { best_psad = psad0; pred_off = cands[ci]; pred_f = cands_f[ci]; }
                if (has_second) {
                    float psad1 = simd_shuffle(d, ushort(16));
                    if (psad1 < best_psad) { best_psad = psad1; pred_off = cands[ci + 1u]; pred_f = cands_f[ci + 1u]; }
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
                for (uint i = 0u; i < sg_count; ++i) psad += sg_cand[ci][i];
                if (psad < best_psad) { best_psad = psad; pred_off = cands[ci]; pred_f = cands_f[ci]; }
            }
        }
        if (blk_var < 0.014f && has_gmv && zsad < best_psad * 0.85f) {
            pred_off = int2(0);
            pred_f = float2(0.0f);
        }
    }

    // Flat 4x4 patch during motion: preserve exact sub-pixel predictor (zero 4px quantization)
    if (blk_var < 0.014f && has_gmv && (pred_off.x != 0 || pred_off.y != 0)) {
        if (li == 0u) {
            out_mv4[b.y * p.block_grid.x + b.x] = pred_f;
        }
        return;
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
        float sad_biased = sad + 0.006f * float(abs(int(ox) - 2) + abs(int(oy) - 2));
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
        tg_bestSad = bestSad;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Zero-centered local rescue for disagreeing 4x4 foreground blocks during pan
    const bool need_zero_rescue = has_gmv && (pred_off.x != 0 || pred_off.y != 0) && (tg_bestSad > 0.65f);
    if (need_zero_rescue) {
        for (uint k = li; k < 64u; k += 32u) {
            int wx = int(k & 7u);
            int wy = int(k >> 3u);
            int2 qpos = clamp(orig + int2(wx - 2, wy - 2), int2(0), maxP);
            win[k] = prev.read(uint2(qpos));
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        uint key0 = 0xFFFFFFFFu;
        float sad0 = 0.0f;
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
            sad0 = float(acc);
            if (!single_sg) {
                sh_sad[li] = sad0;
            }
            float sad_biased = sad0 + 0.006f * float(abs(int(ox) - 2) + abs(int(oy) - 2));
            key0 = (as_type<uint>(sad_biased) & ~0x3FFu) | (oy << 5u) | ox;
        }
        uint k_best0 = simd_min(key0);

        uint bestOx0 = 0u, bestOy0 = 0u;
        float bestSad0 = 0.0f, cL0 = 0.0f, cR0 = 0.0f, cU0 = 0.0f, cD0 = 0.0f;
        if (single_sg) {
            bestOx0 = min(k_best0 & 31u, 4u);
            bestOy0 = min((k_best0 >> 5u) & 31u, 4u);
            bestSad0 = simd_shuffle(sad0, ushort(bestOy0 * 5u + bestOx0));
            cL0 = simd_shuffle(sad0, ushort(bestOy0 * 5u + (bestOx0 > 0u ? bestOx0 - 1u : 0u)));
            cR0 = simd_shuffle(sad0, ushort(bestOy0 * 5u + (bestOx0 < 4u ? bestOx0 + 1u : 4u)));
            cU0 = simd_shuffle(sad0, ushort((bestOy0 > 0u ? bestOy0 - 1u : 0u) * 5u + bestOx0));
            cD0 = simd_shuffle(sad0, ushort((bestOy0 < 4u ? bestOy0 + 1u : 4u) * 5u + bestOx0));
        } else {
            if (sl == 0u) sg_best[sg] = k_best0;
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (li == 0u) {
                k_best0 = 0xFFFFFFFFu;
                for (uint i = 0u; i < sg_count; ++i) k_best0 = min(k_best0, sg_best[i]);
                bestOx0 = min(k_best0 & 31u, 4u);
                bestOy0 = min((k_best0 >> 5u) & 31u, 4u);
                bestSad0 = sh_sad[bestOy0 * 5u + bestOx0];
                cL0 = sh_sad[bestOy0 * 5u + (bestOx0 > 0u ? bestOx0 - 1u : 0u)];
                cR0 = sh_sad[bestOy0 * 5u + (bestOx0 < 4u ? bestOx0 + 1u : 4u)];
                cU0 = sh_sad[(bestOy0 > 0u ? bestOy0 - 1u : 0u) * 5u + bestOx0];
                cD0 = sh_sad[(bestOy0 < 4u ? bestOy0 + 1u : 4u) * 5u + bestOx0];
            }
        }
        if (li == 0u && bestSad0 < bestSad * 0.96f) {
            pred_off = int2(0);
            bestOx = bestOx0;
            bestOy = bestOy0;
            bestSad = bestSad0;
            cL = cL0; cR = cR0; cU = cU0; cD = cD0;
        }
    }

    if (li == 0u) {
        int2 vec = pred_off + int2(int(bestOx) - 2, int(bestOy) - 2);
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

        // Exact 2D parabolic sub-pixel fit over unbiased raw 5x5 SAD neighborhood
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

// Spatial 3x3 Vector Median Filter (VMF) on 4x4 sub-pixel blocks + coherent-neighbor smoothing +
// sub-pixel YCoCg edge-stopping bilateral upsampling into RG16Float flow texture (fwd or bwd).
kernel void psx_fi_upsample_mv_comp(
    device const float2* fine4_mv          [[buffer(0)]],
    device const uint*   cut_blocks        [[buffer(1)]],
    device PSXFiFrameMeta* meta_out        [[buffer(2)]],
    device const float2* global_mv_buf     [[buffer(3)]],
    constant PSXFiUpsampleParams& up       [[buffer(4)]],
    texture2d<half, access::write>  mv_tex [[texture(0)]],
    texture2d<half, access::read>   cur_l4 [[texture(1)]],
    texture2d<half, access::sample> prev_l4 [[texture(2)]],
    uint2 gid [[thread_position_in_grid]],
    uint2 tid [[thread_position_in_threadgroup]],
    uint2 tg  [[threadgroup_position_in_grid]],
    uint  li  [[thread_index_in_threadgroup]])
{
    const uint mw = up.mv_size.x, mh = up.mv_size.y;
    const uint bx4 = up.fine4_grid.x, by4 = up.fine4_grid.y;
    if (gid.x == 0u && gid.y == 0u && (up.flags & 1u) == 0u) {
        const uint total8 = max(up.fine8_grid.x * up.fine8_grid.y, 1u);
        meta_out[0].scene_cut = (cut_blocks[0] * 100u >= total8 * 45u) ? 1u : 0u;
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
        uint ry = li >> 3u;
        uint rx = li & 7u;
        int2 cb = clamp(lo4 + int2(int(rx), int(ry)), int2(0), maxB4);
        raw_mv[ry][rx] = fine4_mv[cb.y * int(bx4) + cb.x];
    }
    constexpr sampler s_near(coord::pixel, address::clamp_to_edge, filter::nearest);
    const int2 baseP = int2(tg) * 16 - int2(1, 1);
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
            if (cost < med_cost) { med_cost = cost; med_idx = i; }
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
            half cv = tg_cur[tid.y + oy][tid.x + ox].x;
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

    const bool all_zero = (abs(v00.x) + abs(v00.y) + abs(v10.x) + abs(v10.y)
                         + abs(v01.x) + abs(v01.y) + abs(v11.x) + abs(v11.y)) == 0.0f;
    if (d_max3x3 < 0.008h && (all_zero || (c_max - c_min) > 0.045h)) {
        mv_tex.write(half4(0.0h), gid);
        return;
    }

    const float spread = max(max(abs(v10.x - v00.x) + abs(v10.y - v00.y),
                                 abs(v01.x - v00.x) + abs(v01.y - v00.y)),
                             abs(v11.x - v00.x) + abs(v11.y - v00.y));
    const float max_vlen = max(max(length(v00), length(v10)), max(length(v01), length(v11)));
    const float smooth_tol = max(1.5f, 0.12f * max_vlen);
    const float2 gid_c = float2(gid) + 0.5f;
    const half4 c0 = tg_cur[tid.y + 1u][tid.x + 1u];
    const half4 cx = tg_cur[tid.y + 1u][tid.x + 2u];
    const half4 cy = tg_cur[tid.y + 2u][tid.x + 1u];
    float2 mv;
    if (spread <= smooth_tol) {
        mv = mix(mix(v00, v10, frac.x), mix(v01, v11, frac.x), frac.y);
    } else {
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
        // Winner-take-all across motion discontinuities: zero phantom intermediate vectors
        float best_cost = e00 + (1.0f - s00) * 0.015f;
        mv = v00;
        float c10 = e10 + (1.0f - s10) * 0.015f;
        if (c10 < best_cost) { best_cost = c10; mv = v10; }
        float c01 = e01 + (1.0f - s01) * 0.015f;
        if (c01 < best_cost) { best_cost = c01; mv = v01; }
        float c11 = e11 + (1.0f - s11) * 0.015f;
        if (c11 < best_cost) { mv = v11; }
    }
    mv_tex.write(half4(half(mv.x), half(mv.y), 0.0h, 0.0h), gid);
}

static inline uint fi_pack_mid_mv(uint prio, float2 v) {
    uint qx = uint(clamp(int(round(v.x * 8.0f)) + 2048, 0, 4095));
    uint qy = uint(clamp(int(round(v.y * 8.0f)) + 2048, 0, 4095));
    return (clamp(prio, 1u, 255u) << 24u) | (qx << 12u) | qy;
}

static inline float2 fi_unpack_mid_mv(uint packed) {
    float vx = (float((packed >> 12u) & 0xFFFu) - 2048.0f) * 0.125f;
    float vy = (float(packed & 0xFFFu) - 2048.0f) * 0.125f;
    return float2(vx, vy);
}

static inline float fi_patch5_err(
    texture2d<half, access::sample> texA,
    texture2d<half, access::sample> texB,
    float2 posA,
    float2 posB)
{
    constexpr sampler s_lin(coord::pixel, address::clamp_to_edge, filter::linear);
    half e = 0.40h * fi_ycocg_dist(texA.sample(s_lin, posA), texB.sample(s_lin, posB))
           + 0.15h * fi_ycocg_dist(texA.sample(s_lin, posA + float2( 1.0f, 0.0f)), texB.sample(s_lin, posB + float2( 1.0f, 0.0f)))
           + 0.15h * fi_ycocg_dist(texA.sample(s_lin, posA + float2(-1.0f, 0.0f)), texB.sample(s_lin, posB + float2(-1.0f, 0.0f)))
           + 0.15h * fi_ycocg_dist(texA.sample(s_lin, posA + float2(0.0f,  1.0f)), texB.sample(s_lin, posB + float2(0.0f,  1.0f)))
           + 0.15h * fi_ycocg_dist(texA.sample(s_lin, posA + float2(0.0f, -1.0f)), texB.sample(s_lin, posB + float2(0.0f, -1.0f)));
    return float(e);
}

static inline half fi_l4_grad(
    texture2d<half, access::sample> tex,
    float2 pos)
{
    constexpr sampler s_near(coord::pixel, address::clamp_to_edge, filter::nearest);
    const half4 c = tex.sample(s_near, pos);
    half g = fi_ycocg_dist(c, tex.sample(s_near, pos + float2( 1.0f, 0.0f)));
    g = max(g, fi_ycocg_dist(c, tex.sample(s_near, pos + float2(-1.0f, 0.0f))));
    g = max(g, fi_ycocg_dist(c, tex.sample(s_near, pos + float2(0.0f,  1.0f))));
    g = max(g, fi_ycocg_dist(c, tex.sample(s_near, pos + float2(0.0f, -1.0f))));
    return g;
}

// Forward-backward midpoint (t=0.5) motion-vector splatting: projects both reliable
// cur->prev (at gid + 0.5*v_f) and prev->cur (at gid + 0.5*v_b) vectors into t=0.5 space,
// keeping textured foreground objects & stationary HUD on top of background via priority max-atomic.
kernel void psx_fi_splat_mid_comp(
    device atomic_uint* mid_packed          [[buffer(0)]],
    device const float2* global_mv_buf      [[buffer(1)]],
    constant PSXFiUpsampleParams& up        [[buffer(2)]],
    texture2d<half, access::sample> fwd_mv  [[texture(0)]],
    texture2d<half, access::sample> bwd_mv  [[texture(1)]],
    texture2d<half, access::sample> cur_l4  [[texture(2)]],
    texture2d<half, access::sample> prev_l4 [[texture(3)]],
    uint2 gid [[thread_position_in_grid]])
{
    const uint mw = up.mv_size.x, mh = up.mv_size.y;
    if (gid.x >= mw || gid.y >= mh) return;

    constexpr sampler s_lin(coord::pixel, address::clamp_to_edge, filter::linear);
    constexpr sampler s_near(coord::pixel, address::clamp_to_edge, filter::nearest);
    const float2 gid_c = float2(gid) + 0.5f;
    const float2 gmv = global_mv_buf[0];
    const float gmv_len = length(gmv);

    // Forward splat (cur -> t=0.5)
    const float2 v_f = float2(fwd_mv.sample(s_near, gid_c).rg);
    const float vf_len = length(v_f);
    const float2 v_b_at_prev = float2(bwd_mv.sample(s_lin, gid_c + v_f).rg);
    const float fb_err_f = length(v_f + v_b_at_prev);
    const float fb_tol_f = max(1.25f, 0.14f * (vf_len + length(v_b_at_prev)));
    if (fb_err_f <= fb_tol_f || vf_len < 0.01f) {
        const float p_err_f = fi_patch5_err(cur_l4, prev_l4, gid_c, gid_c + v_f);
        if ((fb_err_f <= fb_tol_f && p_err_f < 0.14f) || (vf_len < 0.01f && p_err_f < 0.02f)) {
            const float rel = saturate(1.0f - p_err_f * 2.5f - saturate((fb_err_f - fb_tol_f * 0.5f) * 0.4f) * 0.6f);
            const float fg_diff_f = length(v_f - gmv);
            bool fg_ok_f = false;
            if (rel > 0.72f && fb_err_f <= max(1.0f, 0.10f * vf_len) && p_err_f < 0.08f && fg_diff_f > 0.5f) {
                fg_ok_f = (fi_l4_grad(cur_l4, gid_c) >= 0.025h);
            }
            uint prio = 1u + uint(rel * 160.0f) + (fg_ok_f ? min(85u, uint(fg_diff_f * 4.0f)) : 0u);
            if (vf_len < 0.25f && gmv_len > 2.0f && p_err_f < 0.015f) {
                prio = min(255u, prio + 85u);
            }
            const int2 qf = int2(round(float2(gid) + 0.5f * v_f));
            if (qf.x >= 0 && qf.x < int(mw) && qf.y >= 0 && qf.y < int(mh)) {
                atomic_fetch_max_explicit(&mid_packed[uint(qf.y) * mw + uint(qf.x)],
                                          fi_pack_mid_mv(prio, v_f), memory_order_relaxed);
            }
        }
    }

    // Backward splat (prev -> t=0.5), symmetric equivalent vector v_eq = -v_b
    const float2 v_b = float2(bwd_mv.sample(s_near, gid_c).rg);
    const float vb_len = length(v_b);
    const float2 v_f_at_cur = float2(fwd_mv.sample(s_lin, gid_c + v_b).rg);
    const float fb_err_b = length(v_b + v_f_at_cur);
    const float fb_tol_b = max(1.25f, 0.14f * (vb_len + length(v_f_at_cur)));
    if (fb_err_b <= fb_tol_b || vb_len < 0.01f) {
        const float p_err_b = fi_patch5_err(prev_l4, cur_l4, gid_c, gid_c + v_b);
        if ((fb_err_b <= fb_tol_b && p_err_b < 0.14f) || (vb_len < 0.01f && p_err_b < 0.02f)) {
            const float2 v_eq = -v_b;
            const float rel = saturate(1.0f - p_err_b * 2.5f - saturate((fb_err_b - fb_tol_b * 0.5f) * 0.4f) * 0.6f);
            const float fg_diff_b = length(v_eq - gmv);
            bool fg_ok_b = false;
            if (rel > 0.72f && fb_err_b <= max(1.0f, 0.10f * vb_len) && p_err_b < 0.08f && fg_diff_b > 0.5f) {
                fg_ok_b = (fi_l4_grad(prev_l4, gid_c) >= 0.025h);
            }
            uint prio = 1u + uint(rel * 160.0f) + (fg_ok_b ? min(85u, uint(fg_diff_b * 4.0f)) : 0u);
            if (vb_len < 0.25f && gmv_len > 2.0f && p_err_b < 0.015f) {
                prio = min(255u, prio + 85u);
            }
            prio = max(1u, prio - 1u);
            const int2 qb = int2(round(float2(gid) + 0.5f * v_b));
            if (qb.x >= 0 && qb.x < int(mw) && qb.y >= 0 && qb.y < int(mh)) {
                atomic_fetch_max_explicit(&mid_packed[uint(qb.y) * mw + uint(qb.x)],
                                          fi_pack_mid_mv(prio, v_eq), memory_order_relaxed);
            }
        }
    }
}

// Resolve midpoint (t=0.5) motion field + coherent-interior / background-preferring disocclusion
// hole-fill + 4-channel t=0.5 confidence map (disocc_cur, occ_prev, flow_quality, smooth_mv).
kernel void psx_fi_resolve_mid_comp(
    device const uint*   mid_packed             [[buffer(0)]],
    device const float2* global_mv_buf          [[buffer(1)]],
    constant PSXFiUpsampleParams& up            [[buffer(2)]],
    texture2d<half, access::write>  out_mv_tex  [[texture(0)]],
    texture2d<half, access::write>  out_conf    [[texture(1)]],
    texture2d<half, access::sample> fwd_mv      [[texture(2)]],
    texture2d<half, access::sample> bwd_mv      [[texture(3)]],
    texture2d<half, access::sample> cur_l4      [[texture(4)]],
    texture2d<half, access::sample> prev_l4     [[texture(5)]],
    uint2 gid [[thread_position_in_grid]],
    uint2 tid [[thread_position_in_threadgroup]],
    uint2 tg  [[threadgroup_position_in_grid]],
    uint  li  [[thread_index_in_threadgroup]])
{
    const uint mw = up.mv_size.x, mh = up.mv_size.y;
    threadgroup uint   sh_p[18][18];
    threadgroup float2 sh_mv[16][16];
    const int2 maxP = int2(max(int(mw), 1) - 1, max(int(mh), 1) - 1);
    const int2 baseP = int2(tg) * 16 - int2(1, 1);

    for (uint k = li; k < 324u; k += 256u) {
        uint dy = k / 18u;
        uint dx = k - dy * 18u;
        int2 pp = clamp(baseP + int2(int(dx), int(dy)), int2(0), maxP);
        sh_p[dy][dx] = mid_packed[uint(pp.y) * mw + uint(pp.x)];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    constexpr sampler s_near(coord::pixel, address::clamp_to_edge, filter::nearest);
    const bool in_bounds = (gid.x < mw && gid.y < mh);
    const float2 gid_c = float2(gid) + 0.5f;
    const float2 gmv = global_mv_buf[0];
    uint center_p = 0u;
    float2 mv = gmv;
    bool has_ref = false;
    float2 ref_pos = gid_c;

    if (in_bounds) {
        center_p = sh_p[tid.y + 1u][tid.x + 1u];
        if (center_p != 0u) {
            mv = fi_unpack_mid_mv(center_p);
        } else {
            float2 nb_v[8];
            int2 nb_off[8];
            uint nb_cnt = 0u;
            for (uint oy = 0u; oy < 3u; ++oy) {
                for (uint ox = 0u; ox < 3u; ++ox) {
                    if (ox == 1u && oy == 1u) continue;
                    uint np = sh_p[tid.y + oy][tid.x + ox];
                    if (np == 0u) continue;
                    nb_v[nb_cnt] = fi_unpack_mid_mv(np);
                    nb_off[nb_cnt] = int2(int(ox) - 1, int(oy) - 1);
                    nb_cnt++;
                }
            }
            bool filled_interior = false;
            if (nb_cnt >= 5u) {
                float2 v_med = fi_vec_median(nb_v, nb_cnt, gmv);
                uint coh_cnt = 0u;
                float best_ref_d = 1e30f;
                int2 best_off = int2(0);
                for (uint i = 0u; i < nb_cnt; ++i) {
                    float d = length(nb_v[i] - v_med);
                    if (d <= 2.0f) {
                        coh_cnt++;
                        if (d < best_ref_d) { best_ref_d = d; best_off = nb_off[i]; }
                    }
                }
                if (coh_cnt >= 4u) {
                    mv = v_med;
                    ref_pos = float2(clamp(int2(gid) + best_off, int2(0), maxP)) + 0.5f;
                    has_ref = true;
                    filled_interior = true;
                }
            }
            if (!filled_interior && length(gmv) > 1.5f && nb_cnt >= 2u) {
                // Preserve thin animating foreground limbs (wings/tail/Sparx) against background gmv
                // bleed when local fwd/bwd flow shows no background evidence at gid.
                const float2 fwd_c = float2(fwd_mv.sample(s_near, gid_c).rg);
                const float2 bwd_c = -float2(bwd_mv.sample(s_near, gid_c).rg);
                const bool bg_ev = (length(fwd_c - gmv) <= 3.5f) || (length(bwd_c - gmv) <= 3.5f);
                if (!bg_ev) {
                    float2 fg_nb[8];
                    int2 fg_off[8];
                    uint fg_cnt = 0u;
                    for (uint i = 0u; i < nb_cnt; ++i) {
                        if (length(nb_v[i] - gmv) > 3.5f) {
                            fg_nb[fg_cnt] = nb_v[i];
                            fg_off[fg_cnt] = nb_off[i];
                            fg_cnt++;
                        }
                    }
                    if (fg_cnt >= 2u) {
                        mv = fi_vec_median(fg_nb, fg_cnt, float2(0.0f));
                        float best_ref_d = 1e30f;
                        int2 best_off = fg_off[0];
                        for (uint i = 0u; i < fg_cnt; ++i) {
                            float d = length(fg_nb[i] - mv);
                            if (d < best_ref_d) { best_ref_d = d; best_off = fg_off[i]; }
                        }
                        ref_pos = float2(clamp(int2(gid) + best_off, int2(0), maxP)) + 0.5f;
                        has_ref = true;
                        filled_interior = true;
                    }
                }
            }
            if (!filled_interior) {
                // Hole-fill with closest-to-global (background) neighbor, never foreground bleed
                bool found = false;
                float best_d = 1e30f;
                for (uint i = 0u; i < nb_cnt; ++i) {
                    float d = length(nb_v[i] - gmv);
                    if (!found || d < best_d) {
                        found = true; best_d = d; mv = nb_v[i];
                        ref_pos = float2(clamp(int2(gid) + nb_off[i], int2(0), maxP)) + 0.5f;
                        has_ref = true;
                    }
                }
                if (!found) {
                    const int2 offs[8] = {
                        int2(3, 0), int2(-3, 0), int2(0, 3), int2(0, -3),
                        int2(6, 0), int2(-6, 0), int2(0, 6), int2(0, -6)
                    };
                    for (uint i = 0u; i < 8u; ++i) {
                        int2 qp = clamp(int2(gid) + offs[i], int2(0), maxP);
                        uint np = mid_packed[uint(qp.y) * mw + uint(qp.x)];
                        if (np == 0u) continue;
                        float2 nv = fi_unpack_mid_mv(np);
                        float d = length(nv - gmv);
                        if (!found || d < best_d) {
                            found = true; best_d = d; mv = nv;
                            ref_pos = float2(qp) + 0.5f;
                            has_ref = true;
                        }
                    }
                }
            }
        }
    }
    sh_mv[tid.y][tid.x] = mv;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (!in_bounds) return;

    const float2 q_cur  = gid_c - 0.5f * mv;
    const float2 q_prev = gid_c + 0.5f * mv;
    const bool in_cur  = (q_cur.x >= 0.0f && q_cur.x < float(mw) && q_cur.y >= 0.0f && q_cur.y < float(mh));
    const bool in_prev = (q_prev.x >= 0.0f && q_prev.x < float(mw) && q_prev.y >= 0.0f && q_prev.y < float(mh));
    const float tol = max(1.5f, 0.16f * length(mv));
    const float2 vf_at_cur  = in_cur  ? float2(fwd_mv.sample(s_near, q_cur).rg)  : float2(0.0f);
    const float2 vb_at_prev = in_prev ? float2(bwd_mv.sample(s_near, q_prev).rg) : float2(0.0f);
    const bool cur_ok  = in_cur  && (length(vf_at_cur - mv) <= tol);
    const bool prev_ok = in_prev && (length(-vb_at_prev - mv) <= tol);
    const float perr = (in_cur && in_prev) ? fi_patch5_err(cur_l4, prev_l4, q_cur, q_prev) : 1.0f;
    half disocc_cur = (cur_ok && !prev_ok) ? 1.0h : 0.0h;
    half occ_prev   = (prev_ok && !cur_ok) ? 1.0h : 0.0h;
    half flow_quality = (cur_ok && prev_ok)
                            ? saturate(1.0h - (half(perr) - 0.045h) * 10.0h)
                            : 0.0h;

    if (in_cur && in_prev && disocc_cur < 0.5h && occ_prev < 0.5h && (!cur_ok || !prev_ok || perr >= 0.12f)) {
        // (a) Geometric foreground-occlusion round-trip test
        const float2 vf_rt = float2(fwd_mv.sample(s_near, q_prev + vb_at_prev).rg);
        const bool prev_self_ok = (length(vb_at_prev + vf_rt) <= max(1.5f, 0.15f * length(vb_at_prev)));
        const bool prev_occ = prev_self_ok && (length(-vb_at_prev - mv) > tol);
        const float2 vb_rt = float2(bwd_mv.sample(s_near, q_cur + vf_at_cur).rg);
        const bool cur_self_ok = (length(vf_at_cur + vb_rt) <= max(1.5f, 0.15f * length(vf_at_cur)));
        const bool cur_occ = cur_self_ok && (length(vf_at_cur - mv) > tol);
        if (prev_occ && !cur_occ) {
            disocc_cur = 1.0h;
            flow_quality = 0.0h;
        } else if (cur_occ && !prev_occ) {
            occ_prev = 1.0h;
            flow_quality = 0.0h;
        }
        // (b) Photometric tie-breaker against coherent neighbor (catches non-rigid occluders)
        if (disocc_cur < 0.5h && occ_prev < 0.5h && center_p == 0u && has_ref) {
            constexpr sampler s_lin(coord::pixel, address::clamp_to_edge, filter::linear);
            const half4 ref_ycc = 0.5h * (cur_l4.sample(s_lin, ref_pos - 0.5f * mv) +
                                          prev_l4.sample(s_lin, ref_pos + 0.5f * mv));
            const half d_cur  = fi_ycocg_dist(cur_l4.sample(s_lin, q_cur), ref_ycc);
            const half d_prev = fi_ycocg_dist(prev_l4.sample(s_lin, q_prev), ref_ycc);
            if (d_cur + 0.04h < d_prev) {
                disocc_cur = 1.0h;
                flow_quality = 0.0h;
            } else if (d_prev + 0.04h < d_cur) {
                occ_prev = 1.0h;
                flow_quality = 0.0h;
            }
        }
    }

    const float sm_tol = max(1.5f, 0.12f * length(mv));
    half smooth_mv = 0.0h;
    if (tid.x > 0u && tid.x < 15u && tid.y > 0u && tid.y < 15u) {
        const bool okL = (length(sh_mv[tid.y][tid.x - 1u] - mv) <= sm_tol);
        const bool okR = (length(sh_mv[tid.y][tid.x + 1u] - mv) <= sm_tol);
        const bool okU = (length(sh_mv[tid.y - 1u][tid.x] - mv) <= sm_tol);
        const bool okD = (length(sh_mv[tid.y + 1u][tid.x] - mv) <= sm_tol);
        if (okL && okR && okU && okD) {
            smooth_mv = 1.0h;
        }
    } else {
        const uint pL = sh_p[tid.y + 1u][tid.x];
        const uint pR = sh_p[tid.y + 1u][tid.x + 2u];
        const uint pU = sh_p[tid.y][tid.x + 1u];
        const uint pD = sh_p[tid.y + 2u][tid.x + 1u];
        const uint nz_cnt = uint(pL != 0u) + uint(pR != 0u) + uint(pU != 0u) + uint(pD != 0u);
        const bool okL = (pL != 0u) ? (length(fi_unpack_mid_mv(pL) - mv) <= sm_tol) : (center_p != 0u);
        const bool okR = (pR != 0u) ? (length(fi_unpack_mid_mv(pR) - mv) <= sm_tol) : (center_p != 0u);
        const bool okU = (pU != 0u) ? (length(fi_unpack_mid_mv(pU) - mv) <= sm_tol) : (center_p != 0u);
        const bool okD = (pD != 0u) ? (length(fi_unpack_mid_mv(pD) - mv) <= sm_tol) : (center_p != 0u);
        if (nz_cnt >= 3u && okL && okR && okU && okD) {
            smooth_mv = 1.0h;
        }
    }
    out_conf.write(half4(disocc_cur, occ_prev, flow_quality, smooth_mv), gid);

    if (abs(mv.x) < 0.002f && abs(mv.y) < 0.002f) {
        half d = fi_ycocg_dist(cur_l4.sample(s_near, gid_c), prev_l4.sample(s_near, gid_c));
        out_mv_tex.write((d < 0.008h) ? half4(0.0h) : half4(0.001h, 0.0h, 0.0h, 0.0h), gid);
    } else {
        out_mv_tex.write(half4(half(mv.x), half(mv.y), 0.0h, 0.0h), gid);
    }
}
