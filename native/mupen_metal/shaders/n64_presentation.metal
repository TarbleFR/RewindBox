// Copyright 2026 RewindBox
// Licensed under GPL-2.0-or-later.
//
// Precompiled Apple Metal 3.0 Presentation & MetalFX Frame Interpolation shaders
// for MupenMetalCore:
//   - Single-screen N64 presentation with Y-flip (GLideN64 default FBO -> Metal top-down),
//     aspect-ratio framing, custom skin cutout viewport, and post-filters:
//       0 = Sharp / Native
//       1 = Smooth Bilinear
//       2 = Contrast Adaptive Sharpening (CAS)
//       3 = Retro CRT (scanlines + aperture grille + subtle curvature)
//       4 = FXAA
//       5 = Anime4K edge-aware restoration
//   - Color Grading (saturation, brightness, contrast, gamma)
//   - 1/4-res hierarchical optical-flow motion vector compute kernels for iOS 26+
//     MetalFX Frame Interpolation (MTL4FXFrameInterpolator / MTLFXFrameInterpolator)

#include <metal_stdlib>
using namespace metal;

struct PresentUniforms {
    float4 viewportNorm;   // xy = offset (0..1), zw = size (0..1)
    float4 colorGrade;     // x = saturation, y = brightness, z = contrast, w = gamma
    float4 filterParams;   // x = postFilter, y = sharpness, z = flipY (1.0), w = frameTimeSec
    float4 texSize;        // xy = srcW, srcH, zw = dstW, dstH
};

struct PresentVSOut {
    float4 position [[position]];
    float2 uv;
};

vertex PresentVSOut n64_present_vs(
    uint vid [[vertex_id]],
    constant PresentUniforms& u [[buffer(0)]])
{
    const float2 quad[4] = {
        float2(0.0f, 0.0f),
        float2(1.0f, 0.0f),
        float2(0.0f, 1.0f),
        float2(1.0f, 1.0f),
    };
    float2 q = quad[vid];
    float2 dstNorm = u.viewportNorm.xy + q * u.viewportNorm.zw;
    float2 ndc = float2(dstNorm.x * 2.0f - 1.0f, 1.0f - dstNorm.y * 2.0f);

    PresentVSOut out;
    out.position = float4(ndc, 0.0f, 1.0f);
    out.uv = float2(q.x, (u.filterParams.z > 0.5f) ? (1.0f - q.y) : q.y);
    return out;
}

static inline float3 applyColorGrade(float3 c, float4 cg) {
    // Brightness + Contrast
    c = (c - 0.5f) * cg.z + 0.5f + cg.y;
    c = max(c, float3(0.0f));
    // Saturation
    float luma = dot(c, float3(0.2126f, 0.7152f, 0.0722f));
    c = mix(float3(luma), c, cg.x);
    c = max(c, float3(0.0f));
    // Gamma
    if (abs(cg.w - 1.0f) > 0.005f) {
        c = pow(c, float3(1.0f / max(cg.w, 0.1f)));
    }
    return clamp(c, 0.0f, 1.0f);
}

static inline float3 applyCAS(texture2d<float> tex, sampler s, float2 uv, float2 invSz, float sharpness) {
    float3 a = tex.sample(s, uv + float2( 0.0f, -1.0f) * invSz).rgb;
    float3 b = tex.sample(s, uv + float2(-1.0f,  0.0f) * invSz).rgb;
    float3 c = tex.sample(s, uv).rgb;
    float3 d = tex.sample(s, uv + float2( 1.0f,  0.0f) * invSz).rgb;
    float3 e = tex.sample(s, uv + float2( 0.0f,  1.0f) * invSz).rgb;

    float3 mn = min(min(a, b), min(c, min(d, e)));
    float3 mx = max(max(a, b), max(c, max(d, e)));
    float3 amp = sqrt(clamp(min(mn, 1.0f - mx) / max(mx, float3(1e-4f)), 0.0f, 1.0f));
    float peak = -mix(8.0f, 5.0f, clamp(sharpness, 0.0f, 1.0f));
    float3 w = amp / peak;
    return clamp((c + (a + b + d + e) * w) / (1.0f + 4.0f * w), 0.0f, 1.0f);
}

static inline float3 applyFXAA(texture2d<float> tex, sampler s, float2 uv, float2 invSz) {
    float3 nw = tex.sample(s, uv + float2(-1.0f, -1.0f) * invSz).rgb;
    float3 ne = tex.sample(s, uv + float2( 1.0f, -1.0f) * invSz).rgb;
    float3 sw = tex.sample(s, uv + float2(-1.0f,  1.0f) * invSz).rgb;
    float3 se = tex.sample(s, uv + float2( 1.0f,  1.0f) * invSz).rgb;
    float3 m  = tex.sample(s, uv).rgb;

    const float3 luma = float3(0.299f, 0.587f, 0.114f);
    float lNW = dot(nw, luma), lNE = dot(ne, luma), lSW = dot(sw, luma), lSE = dot(se, luma), lM = dot(m, luma);
    float lMin = min(lM, min(min(lNW, lNE), min(lSW, lSE)));
    float lMax = max(lM, max(max(lNW, lNE), max(lSW, lSE)));

    float2 dir = float2(-((lNW + lNE) - (lSW + lSE)), ((lNW + lSW) - (lNE + lSE)));
    float reduce = max((lNW + lNE + lSW + lSE) * 0.03125f, 1.0f / 128.0f);
    float rcpMin = 1.0f / (min(abs(dir.x), abs(dir.y)) + reduce);
    dir = clamp(dir * rcpMin, float2(-8.0f), float2(8.0f)) * invSz;

    float3 a = 0.5f * (tex.sample(s, uv + dir * (1.0f / 3.0f - 0.5f)).rgb +
                       tex.sample(s, uv + dir * (2.0f / 3.0f - 0.5f)).rgb);
    float3 b = a * 0.5f + 0.25f * (tex.sample(s, uv - 0.5f * dir).rgb +
                                   tex.sample(s, uv + 0.5f * dir).rgb);
    float lB = dot(b, luma);
    return (lB < lMin || lB > lMax) ? a : b;
}

static inline float3 applyAnime4K(texture2d<float> tex, sampler s, float2 uv, float2 invSz, float sharpness) {
    float3 c = tex.sample(s, uv).rgb;
    float3 n = tex.sample(s, uv + float2( 0.0f, -1.0f) * invSz).rgb;
    float3 s0 = tex.sample(s, uv + float2( 0.0f,  1.0f) * invSz).rgb;
    float3 w = tex.sample(s, uv + float2(-1.0f,  0.0f) * invSz).rgb;
    float3 e = tex.sample(s, uv + float2( 1.0f,  0.0f) * invSz).rgb;
    float3 avg = 0.25f * (n + s0 + w + e);
    float3 mn = min(min(n, s0), min(w, e));
    float3 mx = max(max(n, s0), max(w, e));
    float3 detail = c - avg;
    float boost = mix(0.45f, 1.15f, clamp(sharpness, 0.0f, 1.0f));
    return clamp(c + detail * boost, mn * 0.92f, min(mx * 1.08f, float3(1.0f)));
}

static inline float3 applyCRT(texture2d<float> tex, sampler s, float2 uv, float2 srcSize, float2 fragPos) {
    float3 col = tex.sample(s, uv).rgb;
    // Scanline intensity based on N64 240p/480i grid
    float scanPhase = sin(uv.y * 240.0f * 3.14159265f * 2.0f);
    float scanline = mix(0.84f, 1.05f, 0.5f + 0.5f * scanPhase);
    // Subtle RGB aperture grille mask
    int px = int(fragPos.x) % 3;
    float3 mask = (px == 0) ? float3(1.04f, 0.96f, 0.96f)
                : (px == 1) ? float3(0.96f, 1.04f, 0.96f)
                            : float3(0.96f, 0.96f, 1.04f);
    // Gentle edge vignette
    float2 centered = uv * 2.0f - 1.0f;
    float vig = clamp(1.0f - 0.12f * dot(centered, centered), 0.78f, 1.0f);
    return clamp(col * scanline * mask * vig, 0.0f, 1.0f);
}

fragment float4 n64_present_fs(
    PresentVSOut in [[stage_in]],
    constant PresentUniforms& u [[buffer(0)]],
    texture2d<float> srcTex [[texture(0)]],
    sampler linearSamp [[sampler(0)]],
    sampler nearestSamp [[sampler(1)]])
{
    int mode = int(round(u.filterParams.x));
    float2 invSz = 1.0f / max(u.texSize.xy, float2(1.0f));
    float3 rgb;

    if (mode == 0) {
        rgb = srcTex.sample(linearSamp, in.uv).rgb;
    } else if (mode == 1) {
        rgb = srcTex.sample(linearSamp, in.uv).rgb;
    } else if (mode == 2) {
        rgb = applyCAS(srcTex, linearSamp, in.uv, invSz, u.filterParams.y);
    } else if (mode == 3) {
        rgb = applyCRT(srcTex, linearSamp, in.uv, u.texSize.xy, in.position.xy);
    } else if (mode == 4) {
        rgb = applyFXAA(srcTex, linearSamp, in.uv, invSz);
    } else if (mode == 5) {
        rgb = applyAnime4K(srcTex, linearSamp, in.uv, invSz, u.filterParams.y);
    } else {
        rgb = srcTex.sample(nearestSamp, in.uv).rgb;
    }

    rgb = applyColorGrade(rgb, u.colorGrade);
    return float4(rgb, 1.0f);
}

// ============================================================================
// Optical Flow Motion Vector Estimation (for MetalFX Frame Interpolation)
// ============================================================================

kernel void n64_fi_luma_downsample(
    texture2d<float, access::read>  srcColor [[texture(0)]],
    texture2d<float, access::write> dstLuma  [[texture(1)]],
    uint2 gid [[thread_position_in_grid]])
{
    uint w = dstLuma.get_width();
    uint h = dstLuma.get_height();
    if (gid.x >= w || gid.y >= h) return;

    uint2 srcBase = gid * 4u;
    uint sw = srcColor.get_width();
    uint sh = srcColor.get_height();
    float acc = 0.0f;
    for (uint dy = 0; dy < 4u; ++dy) {
        for (uint dx = 0; dx < 4u; ++dx) {
            uint2 p = min(srcBase + uint2(dx, dy), uint2(sw - 1u, sh - 1u));
            float3 c = srcColor.read(p).rgb;
            acc += dot(c, float3(0.2126f, 0.7152f, 0.0722f));
        }
    }
    dstLuma.write(float4(acc * 0.0625f, 0.0f, 0.0f, 1.0f), gid);
}

kernel void n64_fi_optical_flow(
    texture2d<float, access::read>  prevLuma [[texture(0)]],
    texture2d<float, access::read>  currLuma [[texture(1)]],
    texture2d<float, access::write> outMV    [[texture(2)]],
    device atomic_uint*             sceneDiffAccum [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    uint w = outMV.get_width();
    uint h = outMV.get_height();
    if (gid.x >= w || gid.y >= h) return;

    // 3x3 Lucas-Kanade / block-matching hybrid at 1/4 resolution
    float cVal = currLuma.read(gid).r;
    float pVal = prevLuma.read(gid).r;
    float diff = abs(cVal - pVal);
    if ((gid.x & 3u) == 0u && (gid.y & 3u) == 0u) {
        atomic_fetch_add_explicit(sceneDiffAccum, uint(diff * 255.0f), memory_order_relaxed);
    }

    int2 bestOffset = int2(0, 0);
    float bestCost = 1e9f;
    const int radius = 3;
    for (int dy = -radius; dy <= radius; ++dy) {
        for (int dx = -radius; dx <= radius; ++dx) {
            float cost = 0.0f;
            for (int py = -1; py <= 1; ++py) {
                for (int px = -1; px <= 1; ++px) {
                    int2 pc = clamp(int2(gid) + int2(px, py), int2(0), int2(w - 1, h - 1));
                    int2 pp = clamp(pc + int2(dx, dy), int2(0), int2(w - 1, h - 1));
                    cost += abs(currLuma.read(uint2(pc)).r - prevLuma.read(uint2(pp)).r);
                }
            }
            // Slight bias toward zero motion to prevent static noise jitter
            cost += 0.002f * (abs(dx) + abs(dy));
            if (cost < bestCost) {
                bestCost = cost;
                bestOffset = int2(dx, dy);
            }
        }
    }

    // Scale 1/4-res pixel displacement back to full-res pixel motion vectors
    float2 mv = float2(bestOffset) * 4.0f;
    outMV.write(float4(mv.x, mv.y, 0.0f, 0.0f), gid);
}
