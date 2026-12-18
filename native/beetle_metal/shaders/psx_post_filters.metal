// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Precompiled Metal 3.0 Post-Processing, Anti-Aliasing (SMAA MIT / FXAA),
// Upscaling (AMD FidelityFX FSR 1 MIT / CAS / Anime4K / CRT), Bloom,
// Full Color Grading, and HDR/EDR Presentation Shaders for BeetleMetalCore.

#include <metal_stdlib>
#include "psx_shader_common.h"

using namespace metal;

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
    // Pass B runs 1:1 on viewport-sized pingTex_: integer read() + 2x2 quad_shuffle_xor cuts
    // the 5-tap cross from 20 bilinear texels (5 linear taps) down to 3 integer reads/pixel,
    // and skips all 4 diagonal corners + Sobel + sqrt + smoothstep on flat/dark interiors!
    int2 max_p = int2(int(src.get_width()) - 1, int(src.get_height()) - 1);
    int2 p = clamp(int2(in.position.xy), int2(0), max_p);

    half4 c4 = src.read(uint2(p));
    half3 qx = quad_shuffle_xor(c4, ushort(1)).rgb;
    half3 qy = quad_shuffle_xor(c4, ushort(2)).rgb;
    half3 c  = c4.rgb;

    bool odd_x = ((uint(p.x) & 1u) != 0u);
    bool odd_y = ((uint(p.y) & 1u) != 0u);
    half3 l = odd_x ? qx : src.read(uint2(uint(max(p.x - 1, 0)),       uint(p.y))).rgb;
    half3 r = odd_x ? src.read(uint2(uint(min(p.x + 1, max_p.x)),      uint(p.y))).rgb : qx;
    half3 t = odd_y ? qy : src.read(uint2(uint(p.x), uint(max(p.y - 1, 0)))).rgb;
    half3 b = odd_y ? src.read(uint2(uint(p.x), uint(min(p.y + 1, max_p.y)))).rgb : qy;

    // Exact 5-tap cross bounds: when min_n == max_n, clamp(sharpened, min_n, max_n) == min_n == c
    // and mix(c, c, line_w) == c for EVERY gradient, skipping all 4 corners + Sobel + sqrt!
    half3 min_n = min(min(min(t, b), min(l, r)), c);
    half3 max_n = max(max(max(t, b), max(l, r)), c);
    if (all((max_n - min_n) <= 1e-4h)) {
        return half4(c, 1.0h);
    }

    half3 avg_n = 0.25h * (t + b + l + r);
    half strength = clamp(half(u.grade_b.w), 0.15h, 1.0h);
    half3 sharpened = clamp(c + (c - avg_n) * (strength * 1.15h), min_n, max_n);

    // If sharpened already equals min_n, mix(sharpened, min_n, line_w) == sharpened identically!
    if (all((sharpened - min_n) <= 1e-4h)) {
        return half4(sharpened, 1.0h);
    }

    // Active bright-side edge pixels only: read 4 diagonal corners once and compute 8 lumas (vs 12)
    uint xm = uint(max(p.x - 1, 0));
    uint xp = uint(min(p.x + 1, max_p.x));
    uint ym = uint(max(p.y - 1, 0));
    uint yp = uint(min(p.y + 1, max_p.y));
    half l_tl = luma_bt709(src.read(uint2(xm, ym)).rgb);
    half l_tr = luma_bt709(src.read(uint2(xp, ym)).rgb);
    half l_bl = luma_bt709(src.read(uint2(xm, yp)).rgb);
    half l_br = luma_bt709(src.read(uint2(xp, yp)).rgb);
    half l_l  = luma_bt709(l);
    half l_r  = luma_bt709(r);
    half l_t  = luma_bt709(t);
    half l_b  = luma_bt709(b);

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

fragment half4 psx_smaa_edge_frag(
    QuadOut in                  [[stage_in]],
    texture2d<half> src         [[texture(0)]],
    constant PSXPostUniforms& u [[buffer(0)]])
{
    // Exact 1:1 integer read() + 2x2 quad_shuffle_xor shares C across neighbors (2.0 reads/px
    // instead of 3.0 on the 90%+ non-edge fast path, and -50% R/B reads + sRGB->linear pows).
    int2 max_p = int2(int(src.get_width()) - 1, int(src.get_height()) - 1);
    int2 p = clamp(int2(in.position.xy), int2(0), max_p);
    bool pixel_art = ((u.flags.y & 1u) != 0u);
    bool adaptive  = ((u.flags.y & 2u) != 0u);
    bool linear_sp = ((u.flags.y & 4u) != 0u);

    half3 cC = src.read(uint2(p)).rgb;
    if (linear_sp) {
        cC = srgb_to_linear(cC);
    }
    half4 cC4 = half4(cC, 0.0h);
    half3 qx = quad_shuffle_xor(cC4, ushort(1)).rgb;
    half3 qy = quad_shuffle_xor(cC4, ushort(2)).rgb;

    bool odd_x = ((uint(p.x) & 1u) != 0u);
    bool odd_y = ((uint(p.y) & 1u) != 0u);
    half3 cL;
    if (odd_x) {
        cL = qx;
    } else {
        cL = src.read(uint2(uint(max(p.x - 1, 0)), uint(p.y))).rgb;
        if (linear_sp) cL = srgb_to_linear(cL);
    }
    half3 cT;
    if (odd_y) {
        cT = qy;
    } else {
        cT = src.read(uint2(uint(p.x), uint(max(p.y - 1, 0)))).rgb;
        if (linear_sp) cT = srgb_to_linear(cT);
    }

    half dL = max(max(abs(cC.r - cL.r), abs(cC.g - cL.g)), abs(cC.b - cL.b));
    half dT = max(max(abs(cC.r - cT.r), abs(cC.g - cT.g)), abs(cC.b - cT.b));
    half thresh = half(u.smaa_params.x);

    // Exact 3-tap early-out for ALL modes (including adaptive threshold & pixel-art preserve):
    // adaptive clamps thresh >= base * 0.75h and pixel-art only suppresses edges, so when both
    // dL and dT are below min_thresh it is mathematically impossible for an edge to exist.
    half min_thresh = adaptive ? (thresh * 0.75h) : thresh;
    if (dL < min_thresh && dT < min_thresh) {
        return half4(0.0h);
    }

    half3 cR;
    if (!odd_x) {
        cR = qx;
    } else {
        cR = src.read(uint2(uint(min(p.x + 1, max_p.x)), uint(p.y))).rgb;
        if (linear_sp) cR = srgb_to_linear(cR);
    }
    half3 cB;
    if (!odd_y) {
        cB = qy;
    } else {
        cB = src.read(uint2(uint(p.x), uint(min(p.y + 1, max_p.y)))).rgb;
        if (linear_sp) cB = srgb_to_linear(cB);
    }

    half dR = max(max(abs(cC.r - cR.r), abs(cC.g - cR.g)), abs(cC.b - cR.b));
    half dB = max(max(abs(cC.r - cB.r), abs(cC.g - cB.g)), abs(cC.b - cB.b));

    if (adaptive) {
        half local_avg = 0.25h * (dL + dT + dR + dB);
        thresh = max(thresh * 0.75h, min(thresh * 1.5h, local_avg * 0.55h + thresh * 0.5h));
    }

    // Pixel-art preserve: skip 1-pixel isolated high-contrast glyphs/UI text
    if (pixel_art && dL > 0.35h && dR > 0.35h && dT > 0.35h && dB > 0.35h) {
        return half4(0.0h);
    }

    half2 edges = step(half2(thresh), half2(dL, dT));
    if (dot(edges, half2(1.0h)) == 0.0h) {
        return half4(0.0h);
    }

    // Local contrast adaptation (SMAA §3.2)
    half3 cLL = src.read(uint2(uint(max(p.x - 2, 0)), uint(p.y))).rgb;
    half3 cTT = src.read(uint2(uint(p.x), uint(max(p.y - 2, 0)))).rgb;
    if (linear_sp) { cLL = srgb_to_linear(cLL); cTT = srgb_to_linear(cTT); }
    half dLL = max(max(abs(cL.r - cLL.r), abs(cL.g - cLL.g)), abs(cL.b - cLL.b));
    half dTT = max(max(abs(cT.r - cTT.r), abs(cT.g - cTT.g)), abs(cT.b - cTT.b));
    half maxDelta = max(max(dL, dT), max(max(dR, dB), max(dLL, dTT)));
    edges *= step(maxDelta, 2.0h * half2(dL, dT));

    return half4(edges, 0.0h, 1.0h);
}

static inline float smaa_search_length(
    texture2d<half> search_tex,
    sampler s,
    half2 e,
    float offset)
{
    float2 scale = float2(64.0f, 16.0f);
    float2 coord = float2(offset * 0.5f + float(e.x) * 0.25f, float(e.y) * 0.5f);
    coord = (coord * float2(64.0f, 16.0f) + 0.5f) / scale;
    return 255.0f * float(search_tex.sample(s, coord).r);
}

// 4-step parallel batched integer reads hide L1/L2 memory latency 4x across SMAA Ultra's 32 steps
// while keeping bit-identical stopping positions and search lengths.
static inline float smaa_search_x_left(
    texture2d<half> edges_tex,
    texture2d<half> search_tex,
    sampler s_near,
    int2 p,
    int max_steps)
{
    half2 e = half2(0.0h, 1.0h);
    float dist = 0.0f;
    int x = p.x;
    uint uy = uint(p.y);
    int i = 0;
    bool done = false;
    for (; i + 3 < max_steps; i += 4) {
        half2 e0 = edges_tex.read(uint2(uint(max(x - 2, 0)), uy)).rg;
        half2 e1 = edges_tex.read(uint2(uint(max(x - 4, 0)), uy)).rg;
        half2 e2 = edges_tex.read(uint2(uint(max(x - 6, 0)), uy)).rg;
        half2 e3 = edges_tex.read(uint2(uint(max(x - 8, 0)), uy)).rg;
        if (e0.g < 0.8281h || e0.r > 0.0h) { e = e0; done = true; break; }
        if (e1.g < 0.8281h || e1.r > 0.0h) { e = e1; dist += 2.0f; done = true; break; }
        if (e2.g < 0.8281h || e2.r > 0.0h) { e = e2; dist += 4.0f; done = true; break; }
        if (e3.g < 0.8281h || e3.r > 0.0h) { e = e3; dist += 6.0f; done = true; break; }
        x -= 8;
        dist += 8.0f;
        e = e3;
    }
    if (!done) {
        for (; i < max_steps; ++i) {
            x -= 2;
            e = edges_tex.read(uint2(uint(max(x, 0)), uy)).rg;
            if (e.g < 0.8281h || e.r > 0.0h) break;
            dist += 2.0f;
        }
    }
    dist += smaa_search_length(search_tex, s_near, e, 0.0f) * 0.25f;
    return dist;
}

static inline float smaa_search_x_right(
    texture2d<half> edges_tex,
    texture2d<half> search_tex,
    sampler s_near,
    int2 p,
    int max_x,
    int max_steps)
{
    half2 e = half2(0.0h, 1.0h);
    float dist = 0.0f;
    int x = p.x;
    uint uy = uint(p.y);
    int i = 0;
    bool done = false;
    for (; i + 3 < max_steps; i += 4) {
        half2 e0 = edges_tex.read(uint2(uint(min(x + 2, max_x)), uy)).rg;
        half2 e1 = edges_tex.read(uint2(uint(min(x + 4, max_x)), uy)).rg;
        half2 e2 = edges_tex.read(uint2(uint(min(x + 6, max_x)), uy)).rg;
        half2 e3 = edges_tex.read(uint2(uint(min(x + 8, max_x)), uy)).rg;
        if (e0.g < 0.8281h || e0.r > 0.0h) { e = e0; done = true; break; }
        if (e1.g < 0.8281h || e1.r > 0.0h) { e = e1; dist += 2.0f; done = true; break; }
        if (e2.g < 0.8281h || e2.r > 0.0h) { e = e2; dist += 4.0f; done = true; break; }
        if (e3.g < 0.8281h || e3.r > 0.0h) { e = e3; dist += 6.0f; done = true; break; }
        x += 8;
        dist += 8.0f;
        e = e3;
    }
    if (!done) {
        for (; i < max_steps; ++i) {
            x += 2;
            e = edges_tex.read(uint2(uint(min(x, max_x)), uy)).rg;
            if (e.g < 0.8281h || e.r > 0.0h) break;
            dist += 2.0f;
        }
    }
    dist += smaa_search_length(search_tex, s_near, e, 0.5f) * 0.25f;
    return dist;
}

static inline float smaa_search_y_up(
    texture2d<half> edges_tex,
    texture2d<half> search_tex,
    sampler s_near,
    int2 p,
    int max_steps)
{
    half2 e = half2(1.0h, 0.0h);
    float dist = 0.0f;
    int y = p.y;
    uint ux = uint(p.x);
    int i = 0;
    bool done = false;
    for (; i + 3 < max_steps; i += 4) {
        half2 e0 = edges_tex.read(uint2(ux, uint(max(y - 2, 0)))).rg;
        half2 e1 = edges_tex.read(uint2(ux, uint(max(y - 4, 0)))).rg;
        half2 e2 = edges_tex.read(uint2(ux, uint(max(y - 6, 0)))).rg;
        half2 e3 = edges_tex.read(uint2(ux, uint(max(y - 8, 0)))).rg;
        if (e0.r < 0.8281h || e0.g > 0.0h) { e = e0; done = true; break; }
        if (e1.r < 0.8281h || e1.g > 0.0h) { e = e1; dist += 2.0f; done = true; break; }
        if (e2.r < 0.8281h || e2.g > 0.0h) { e = e2; dist += 4.0f; done = true; break; }
        if (e3.r < 0.8281h || e3.g > 0.0h) { e = e3; dist += 6.0f; done = true; break; }
        y -= 8;
        dist += 8.0f;
        e = e3;
    }
    if (!done) {
        for (; i < max_steps; ++i) {
            y -= 2;
            e = edges_tex.read(uint2(ux, uint(max(y, 0)))).rg;
            if (e.r < 0.8281h || e.g > 0.0h) break;
            dist += 2.0f;
        }
    }
    dist += smaa_search_length(search_tex, s_near, e.yx, 0.0f) * 0.25f;
    return dist;
}

static inline float smaa_search_y_down(
    texture2d<half> edges_tex,
    texture2d<half> search_tex,
    sampler s_near,
    int2 p,
    int max_y,
    int max_steps)
{
    half2 e = half2(1.0h, 0.0h);
    float dist = 0.0f;
    int y = p.y;
    uint ux = uint(p.x);
    int i = 0;
    bool done = false;
    for (; i + 3 < max_steps; i += 4) {
        half2 e0 = edges_tex.read(uint2(ux, uint(min(y + 2, max_y)))).rg;
        half2 e1 = edges_tex.read(uint2(ux, uint(min(y + 4, max_y)))).rg;
        half2 e2 = edges_tex.read(uint2(ux, uint(min(y + 6, max_y)))).rg;
        half2 e3 = edges_tex.read(uint2(ux, uint(min(y + 8, max_y)))).rg;
        if (e0.r < 0.8281h || e0.g > 0.0h) { e = e0; done = true; break; }
        if (e1.r < 0.8281h || e1.g > 0.0h) { e = e1; dist += 2.0f; done = true; break; }
        if (e2.r < 0.8281h || e2.g > 0.0h) { e = e2; dist += 4.0f; done = true; break; }
        if (e3.r < 0.8281h || e3.g > 0.0h) { e = e3; dist += 6.0f; done = true; break; }
        y += 8;
        dist += 8.0f;
        e = e3;
    }
    if (!done) {
        for (; i < max_steps; ++i) {
            y += 2;
            e = edges_tex.read(uint2(ux, uint(min(y, max_y)))).rg;
            if (e.r < 0.8281h || e.g > 0.0h) break;
            dist += 2.0f;
        }
    }
    dist += smaa_search_length(search_tex, s_near, e.yx, 0.5f) * 0.25f;
    return dist;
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
        float dL = smaa_search_x_left(edges_tex, search_tex, s_near, p, max_steps);
        float dR = smaa_search_x_right(edges_tex, search_tex, s_near, p, max_p.x, max_steps);
        float e1 = float(edges_tex.sample(s, in.uv + float2(-dL * inv.x, -0.25f * inv.y)).r);
        float e2 = float(edges_tex.sample(s, in.uv + float2( dR * inv.x, -0.25f * inv.y)).r);
        // AreaTex tile (0,0) is identically zero: skip sqrt + AreaTex fetch on straight edges
        if (e1 >= 0.125f || e2 >= 0.125f) {
            weights.rg = smaa_area(area_tex, s, float2(dL, dR), e1, e2);
        }
    }
    if (e.r > 0.0h) {
        float dU = smaa_search_y_up(edges_tex, search_tex, s_near, p, max_steps);
        float dD = smaa_search_y_down(edges_tex, search_tex, s_near, p, max_p.y, max_steps);
        float e1 = float(edges_tex.sample(s, in.uv + float2(-0.25f * inv.x, -dU * inv.y)).g);
        float e2 = float(edges_tex.sample(s, in.uv + float2(-0.25f * inv.x,  dD * inv.y)).g);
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
    half4 wC = weights_tex.read(uint2(p));
    half4 wQx = quad_shuffle_xor(wC, ushort(1));
    half4 wQy = quad_shuffle_xor(wC, ushort(2));

    half4 a;
    a.x  = ((uint(p.x) & 1u) == 0u) ? wQx.a : weights_tex.read(uint2(uint(min(p.x + 1, max_p.x)), uint(p.y))).a;
    a.y  = ((uint(p.y) & 1u) == 0u) ? wQy.g : weights_tex.read(uint2(uint(p.x), uint(min(p.y + 1, max_p.y)))).g;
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

fragment half4 psx_preresolve_frag(
    QuadOut in                  [[stage_in]],
    texture2d<half> src         [[texture(0)]],
    constant PSXPostUniforms& u [[buffer(0)]])
{
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    float2 inv = u.src_size.zw;
    float2 uv_lo = u.src_uv_rect.xy + 0.5f * inv;
    float2 uv_hi = max(uv_lo, u.src_uv_rect.xy + u.src_uv_rect.zw - 0.5f * inv);
    float2 uv_c  = clamp(in.uv, uv_lo, uv_hi);

    bool direct_adaptive = ((u.flags.y & (1u << 3)) != 0u);
    bool supersample_4tap = ((u.flags.y & (1u << 4)) != 0u);
    bool supersample_2x   = ((u.flags.y & (1u << 6)) != 0u);
    bool supersample_2y   = ((u.flags.y & (1u << 7)) != 0u);

    half3 rgb;
    half ss_detail = 0.0h;
    if (supersample_4tap) {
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
        // Directional 2-tap bilinear supersampling when only one axis exceeds 1.75x
        // (e.g. stretched 4096x3584 -> 2868x1320: full Nyquist coverage at 2x lower bandwidth!)
        float2 step = u.src_uv_rect.zw * u.dst_size.zw;
        float2 o = supersample_2y ? float2(0.0f, 0.25f * step.y) : float2(0.25f * step.x, 0.0f);
        half3 s0 = src.sample(s, clamp(uv_c + o, uv_lo, uv_hi)).rgb;
        half3 s1 = src.sample(s, clamp(uv_c - o, uv_lo, uv_hi)).rgb;
        rgb = 0.5h * (s0 + s1);
    } else {
        rgb = src.sample(s, uv_c).rgb;
    }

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

    return half4((u.flags.w != 0u) ? rgb : saturate(rgb), 1.0h);
}

// ============================================================================
// 8. Final Presentation, Lean Fused SMAA Fast Path, Color Grading, Bloom & HDR/EDR
// ============================================================================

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
        half4 wC = weights_tex.read(uint2(p));
        half4 wQx = quad_shuffle_xor(wC, ushort(1));
        half4 wQy = quad_shuffle_xor(wC, ushort(2));
        bool even_x = ((uint(in.position.x) & 1u) == 0u);
        bool even_y = ((uint(in.position.y) & 1u) == 0u);
        a.x  = even_x ? wQx.a : weights_tex.read(uint2(uint(min(p.x + 1, max_p.x)), uint(p.y))).a;
        a.y  = even_y ? wQy.g : weights_tex.read(uint2(uint(p.x), uint(min(p.y + 1, max_p.y)))).g;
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
        float2 d = in.uv_unit - 0.5f;
        float dist = length(d) * 1.4142135f;
        float rad = max(u.grade_c.w, 0.1f);
        half vig = half(1.0f - smoothstep(rad * 0.5f, rad * 1.35f, dist) * float(vig_int));
        rgb *= vig;
    }

    // HDR / EDR linear scaling vs SDR clamp
    if (u.flags.w != 0u) {
        half3 lin = srgb_to_linear(rgb) * half(u.grade_d.z);
        half peak = half(u.grade_d.w);
        lin = min(lin, half3(peak));
        return half4(lin, 1.0h);
    }

    return half4(saturate(rgb), 1.0h);
}
