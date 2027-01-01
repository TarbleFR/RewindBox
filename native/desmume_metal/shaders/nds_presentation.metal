// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Precompiled Metal 3.0 presentation, post-processing (Nearest, Bilinear, DS LCD Grid,
// Contrast Adaptive Sharpening, Color Grading), and Optical-Flow Motion Estimation
// shaders for Apple MetalFX Frame Interpolation (MTL4FXFrameInterpolator / MTLFXFrameInterpolator).

#include <metal_stdlib>
using namespace metal;

// ============================================================================
// Dual-Screen Composition & Post-Processing
// ============================================================================

struct NdsPresentVertexIn {
    float2 pos;
    float2 uv;
};

struct NdsPresentUniforms {
    float4 screenRect;      // (x, y, w, h) in NDC [-1..1]
    float2 srcTexSize;      // (width, height) in texels
    float2 dstPixelSize;    // (width, height) in destination pixels
    uint   postFilter;      // 0=Nearest, 1=Bilinear, 2=LCD Grid, 3=CAS, 4=2D Sharp, 5=2D xBRZ, 6=HD Smooth, 7=Smooth Text
    float  sharpness;       // 0.0 .. 1.0
    float  saturation;      // 0.0 .. 2.0
    float  brightness;      // -0.5 .. 0.5
    float  contrast;        // 0.5 .. 2.0
    float  gamma;           // 0.5 .. 2.2
    uint   isRgb555Input;   // 0=RGBA8/BGRA8, 1=convert from BGR555, 2=skip MasterBrightness (DISPCAPCNT)
    uint   rotMode;         // 0=0 deg, 1=90 deg CCW (Book Left), 2=90 deg CW (Book Right)
    uint   texFilterMode;   // 2=Anime4K HD, 3=Native
    uint   visualTheme;     // 1..5 resolved theme
    uint   padU0;
    uint   padU1;
};

struct NdsPresentOut {
    float4 pos [[position]];
    float2 uv;
};

vertex NdsPresentOut nds_present_vertex(uint vid [[vertex_id]],
                                        constant NdsPresentUniforms& u [[buffer(0)]]) {
    // Fullscreen quad strip (6 vertices -> 2 triangles) mapped into u.screenRect (x,y,w,h in NDC)
    constexpr float2 kCorners[6] = {
        float2(0.0f, 0.0f), float2(1.0f, 0.0f), float2(0.0f, 1.0f),
        float2(1.0f, 0.0f), float2(1.0f, 1.0f), float2(0.0f, 1.0f),
    };
    const float2 c = kCorners[vid % 6u];
    NdsPresentOut o;
    o.pos = float4(u.screenRect.x + c.x * u.screenRect.z,
                   u.screenRect.y + (1.0f - c.y) * u.screenRect.w,
                   0.0f, 1.0f);
    if (u.rotMode == 1u) {
        // 90 deg CCW (Book Left): screen top-left -> DS top-right, screen bottom-left -> DS top-left
        o.uv = float2(1.0f - c.y, c.x);
    } else if (u.rotMode == 2u) {
        // 90 deg CW (Book Right): screen top-left -> DS bottom-left, screen top-right -> DS top-left
        o.uv = float2(c.y, 1.0f - c.x);
    } else {
        o.uv = c;
    }
    return o;
}

static inline half3 apply_color_grade(half3 col, constant NdsPresentUniforms& u) {
    // Brightness & Contrast
    col = (col - half3(0.5h)) * half(u.contrast) + half3(0.5h + u.brightness);
    col = clamp(col, half3(0.0h), half3(1.0h));
    // Saturation
    if (abs(u.saturation - 1.0f) > 0.002f) {
        const half luma = dot(col, half3(0.2126h, 0.7152h, 0.0722h));
        col = clamp(mix(half3(luma), col, half(u.saturation)), half3(0.0h), half3(1.0h));
    }
    // Gamma
    if (abs(u.gamma - 1.0f) > 0.002f) {
        col = half3(pow(max(float3(col), float3(1e-5f)), float3(u.gamma)));
    }
    return clamp(col, half3(0.0h), half3(1.0h));
}

static inline float2 nds_sharp_bilinear_uv(float2 uv, float2 texSize, float2 dstSize) {
    const float2 texel = uv * texSize;
    const float2 scale = max(dstSize / max(texSize, float2(1.0f)), float2(1.0f));
    const float2 base = floor(texel - 0.5f);
    const float2 f = texel - 0.5f - base;
    const float2 region = clamp((f - 0.5f) * scale + 0.5f, 0.0f, 1.0f);
    return (base + 0.5f + region) / texSize;
}

static inline half3 sample_2d_sharp_rgb(texture2d<half, access::sample> tex,
                                        float2 uv,
                                        float2 texSize,
                                        float2 dstSize,
                                        bool checkOpaqueAlpha,
                                        half3 fallbackRgb) {
    constexpr sampler sLinear(coord::normalized, address::clamp_to_edge, filter::linear);
    const float2 suv = nds_sharp_bilinear_uv(uv, texSize, dstSize);
    if (!checkOpaqueAlpha) {
        return tex.sample(sLinear, suv).rgb;
    }
    // For 2D overlay layers (overTex), avoid bleeding transparent black neighbors into opaque HUD edges.
    const half4 c = tex.sample(sLinear, suv);
    return (c.a >= 0.98h) ? c.rgb : fallbackRgb;
}

static inline half nds2d_ycbcr_dist_sq(half3 a, half3 b) {
    const half3 d = a - b;
    const half y  = dot(d, half3(0.2627h, 0.6780h, 0.0593h));
    const half cb = (d.b - y) * 0.5315h;
    const half cr = (d.r - y) * 0.6781h;
    return y * y + cb * cb + cr * cr;
}

static inline half nds2d_rgba_dist_sq(half4 a, half4 b) {
    const bool aOp = (a.a > 0.5h);
    const bool bOp = (b.a > 0.5h);
    if (aOp != bOp) {
        return 4.0h;
    }
    if (!aOp) {
        return 0.0h;
    }
    return nds2d_ycbcr_dist_sq(a.rgb, b.rgb);
}

static inline half nds2d_rgba_dist(half4 a, half4 b) {
    const bool aOp = (a.a > 0.5h);
    const bool bOp = (b.a > 0.5h);
    if (aOp != bOp) {
        return 2.0h;
    }
    if (!aOp) {
        return 0.0h;
    }
    return sqrt(nds2d_ycbcr_dist_sq(a.rgb, b.rgb));
}

static inline half4 nds2d_fetch_rgba_clamped(texture2d<half, access::sample> tex,
                                             int2 p,
                                             int2 sz,
                                             bool alphaOverlay) {
    constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);
    const int2 cp = clamp(p, int2(0), sz - int2(1));
    const half4 s = tex.sample(sNear, (float2(cp) + 0.5f) / float2(sz));
    if (alphaOverlay) {
        return (s.a >= 0.98h) ? half4(s.rgb, 1.0h) : half4(0.0h);
    }
    return half4(s.rgb, 1.0h);
}

static inline half4 nds2d_fetch_raw_clamped(texture2d<half, access::sample> tex,
                                            int2 p,
                                            int2 sz) {
    constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);
    const int2 cp = clamp(p, int2(0), sz - int2(1));
    return tex.sample(sNear, (float2(cp) + 0.5f) / float2(sz));
}

// Premultiplied-safe blend between two (rgb, opaqueMask) samples: never leaks transparent (0,0,0)
// into glyph/icon colors, producing crisp anti-aliased text silhouettes over 10x 3D with zero black halos.
static inline half4 nds2d_mix_rgba_no_halo(half4 a, half4 b, half w) {
    if (w <= 0.002h) return a;
    if (w >= 0.998h) return b;
    const bool aOp = (a.a > 0.5h);
    const bool bOp = (b.a > 0.5h);
    if (aOp && bOp) {
        return half4(mix(a.rgb, b.rgb, w), 1.0h);
    }
    if (aOp && !bOp) {
        return half4(a.rgb, 1.0h - w);
    }
    if (!aOp && bOp) {
        return half4(b.rgb, w);
    }
    return half4(0.0h);
}

// Anti-pixel contour-smooth bilinear sample for 2D text & sprites (Smooth Text / HD Smooth):
// tightens the bilinear transition to ~2 physical Retina pixels (crisp vector-like stems,
// zero blocky DS pixel steps, zero blur, and zero dark halos on floating alpha overlays).
static inline half4 sample_2d_smooth_contour_rgba(texture2d<half, access::sample> tex,
                                                  float2 uv,
                                                  float2 texSize,
                                                  float2 pxScale,
                                                  bool alphaOverlay) {
    const int2 sz = max(int2(texSize + 0.5f), int2(1));
    const float2 tc = uv * float2(sz) - 0.5f;
    const int2 p0 = int2(floor(tc));
    const float2 bf = tc - float2(p0);

    const float halfW = clamp(0.58f / max(min(pxScale.x, pxScale.y), 1.0f), 0.08f, 0.22f);
    const float2 sf = smoothstep(0.5f - halfW, 0.5f + halfW, bf);

    const half4 q00 = nds2d_fetch_rgba_clamped(tex, p0 + int2(0, 0), sz, alphaOverlay);
    const half4 q10 = nds2d_fetch_rgba_clamped(tex, p0 + int2(1, 0), sz, alphaOverlay);
    const half4 q01 = nds2d_fetch_rgba_clamped(tex, p0 + int2(0, 1), sz, alphaOverlay);
    const half4 q11 = nds2d_fetch_rgba_clamped(tex, p0 + int2(1, 1), sz, alphaOverlay);

    const half w00 = half((1.0f - sf.x) * (1.0f - sf.y));
    const half w10 = half(sf.x * (1.0f - sf.y));
    const half w01 = half((1.0f - sf.x) * sf.y);
    const half w11 = half(sf.x * sf.y);

    if (!alphaOverlay) {
        const half3 rgb = q00.rgb * w00 + q10.rgb * w10 + q01.rgb * w01 + q11.rgb * w11;
        return half4(clamp(rgb, half3(0.0h), half3(1.0h)), 1.0h);
    }

    const half a00 = w00 * q00.a;
    const half a10 = w10 * q10.a;
    const half a01 = w01 * q01.a;
    const half a11 = w11 * q11.a;
    const half cov = clamp(a00 + a10 + a01 + a11, 0.0h, 1.0h);
    if (cov <= 0.002h) {
        return half4(0.0h);
    }
    const half3 rgb = (q00.rgb * a00 + q10.rgb * a10 + q01.rgb * a01 + q11.rgb * a11) / cov;
    return half4(clamp(rgb, half3(0.0h), half3(1.0h)), cov);
}

// Alpha-aware 5x5 vector-edge 2D reconstruction for native 256x192 DS text, HUD, and pixel art.
// Reconstructs BOTH RGB and smooth sub-pixel anti-aliased contours along 45-deg, 2:1 slopes,
// rounded 1-pixel glyph corners, and smooth non-pixelated orthogonal stems with zero dark halos.
struct Nds2DReconResult {
    half4 rgba;          // Reconstructed color & coverage alpha [0..1]
    half4 semiOverlay;   // Optional neighbor BLDCNT semi-transparent texel (when rounding into a translucent box)
    bool  hasSemiUnder;
};

static inline Nds2DReconResult sample_2d_xbrz_rgba(texture2d<half, access::sample> tex,
                                                   float2 uv,
                                                   float2 texSize,
                                                   float2 dstSize,
                                                   uint rotMode,
                                                   bool alphaOverlay,
                                                   bool softPixels) {
    Nds2DReconResult res;
    res.rgba = half4(0.0h);
    res.semiOverlay = half4(0.0h);
    res.hasSemiUnder = false;

    const int2 sz = max(int2(texSize + 0.5f), int2(1));
    const float2 tc = uv * float2(sz);
    const int2 ip = clamp(int2(floor(tc)), int2(0), sz - int2(1));
    const float2 f = fract(tc);

    const float2 effDst = (rotMode != 0u) ? dstSize.yx : dstSize;
    const float2 pxScale = max(effDst / max(texSize, float2(1.0f)), float2(1.0f));
    const float aa = softPixels
                         ? clamp(0.66f / min(pxScale.x, pxScale.y), 0.08f, 0.22f)
                         : clamp(0.85f / min(pxScale.x, pxScale.y), 0.06f, 0.30f);

    const int sx = (f.x >= 0.5f) ? 1 : -1;
    const int sy = (f.y >= 0.5f) ? 1 : -1;

    // Ultra-fast early-out via single hardware gather4 on alpha: ~90% of transparent overlay pixels
    // have no opaque neighbor in the active 2x2 quadrant.
    if (alphaOverlay) {
        constexpr sampler sGather(coord::normalized, address::clamp_to_edge, filter::nearest);
        const int2 pMin = int2((sx > 0) ? ip.x : (ip.x - 1), (sy > 0) ? ip.y : (ip.y - 1));
        const half4 gA = tex.gather(sGather, (float2(pMin) + 1.0f) / float2(sz), int2(0), component::w);
        if (max(max(gA.x, gA.y), max(gA.z, gA.w)) < 0.98h) {
            return res;
        }
    }

    const half4 E = nds2d_fetch_rgba_clamped(tex, ip, sz, alphaOverlay);
    const half4 pxH = nds2d_fetch_rgba_clamped(tex, ip + int2(sx, 0), sz, alphaOverlay);
    const half4 pxV = nds2d_fetch_rgba_clamped(tex, ip + int2(0, sy), sz, alphaOverlay);
    const half4 pxDiag = nds2d_fetch_rgba_clamped(tex, ip + int2(sx, sy), sz, alphaOverlay);

    constexpr half eqTolSq = half((30.0f / 255.0f) * (30.0f / 255.0f));
    const bool eEqH = nds2d_rgba_dist_sq(E, pxH) < eqTolSq;
    const bool eEqV = nds2d_rgba_dist_sq(E, pxV) < eqTolSq;
    const bool vEqD = nds2d_rgba_dist_sq(pxV, pxDiag) < eqTolSq;
    const bool hEqD = nds2d_rgba_dist_sq(pxH, pxDiag) < eqTolSq;

    if ((eEqH && vEqD) || (eEqV && hEqD)) {
        if (softPixels) {
            if (eEqH && eEqV && vEqD) {
                // Uniform interior: skip extra contour math
                res.rgba = E;
            } else {
                res.rgba = sample_2d_smooth_contour_rgba(tex, uv, texSize, pxScale, alphaOverlay);
                if (alphaOverlay && E.a > 0.5h && res.rgba.a < 0.996h) {
                    const int2 nbOff = (pxH.a < 0.5h) ? int2(sx, 0) : ((pxV.a < 0.5h) ? int2(0, sy) : int2(sx, sy));
                    const half4 rawNb = nds2d_fetch_raw_clamped(tex, ip + nbOff, sz);
                    const uint rawNbA = uint(rawNb.a * 255.0h + 0.5h);
                    if (rawNbA >= 1u && rawNbA <= 16u) {
                        res.semiOverlay = rawNb;
                        res.hasSemiUnder = true;
                    }
                }
            }
        } else {
            res.rgba = E;
        }
        return res;
    }

    const half4 pxO  = nds2d_fetch_rgba_clamped(tex, ip + int2(-sx, 0), sz, alphaOverlay);
    const half4 pxT  = nds2d_fetch_rgba_clamped(tex, ip + int2(0, -sy), sz, alphaOverlay);
    const half4 pxC  = nds2d_fetch_rgba_clamped(tex, ip + int2( sx, -sy), sz, alphaOverlay);
    const half4 pxG  = nds2d_fetch_rgba_clamped(tex, ip + int2(-sx,  sy), sz, alphaOverlay);
    const half4 pxF4 = nds2d_fetch_rgba_clamped(tex, ip + int2(2 * sx, 0), sz, alphaOverlay);
    const half4 pxI4 = nds2d_fetch_rgba_clamped(tex, ip + int2(2 * sx, sy), sz, alphaOverlay);
    const half4 pxH5 = nds2d_fetch_rgba_clamped(tex, ip + int2(0, 2 * sy), sz, alphaOverlay);
    const half4 pxI5 = nds2d_fetch_rgba_clamped(tex, ip + int2(sx, 2 * sy), sz, alphaOverlay);

    // Flex Font (Kopf-Lischinski sparse-stroke diagonal resolution):
    // Prevents thin 1-px diagonal strokes ('o','e','a','s','W','V','A','2','5') from
    // breaking apart or getting cut by uniform speech-bubble backgrounds.
    if (softPixels && !eEqH && !eEqV) {
        const bool eEqDiag = nds2d_rgba_dist_sq(E, pxDiag) < eqTolSq;
        const bool hEqV = nds2d_rgba_dist_sq(pxH, pxV) < eqTolSq;
        if (eEqDiag && hEqV) {
            const uint cntE = uint(nds2d_rgba_dist_sq(pxO,  E) < eqTolSq) + uint(nds2d_rgba_dist_sq(pxT,  E) < eqTolSq) +
                              uint(nds2d_rgba_dist_sq(pxC,  E) < eqTolSq) + uint(nds2d_rgba_dist_sq(pxG,  E) < eqTolSq) +
                              uint(nds2d_rgba_dist_sq(pxF4, E) < eqTolSq) + uint(nds2d_rgba_dist_sq(pxI4, E) < eqTolSq) +
                              uint(nds2d_rgba_dist_sq(pxH5, E) < eqTolSq) + uint(nds2d_rgba_dist_sq(pxI5, E) < eqTolSq);
            const uint cntH = uint(nds2d_rgba_dist_sq(pxO,  pxH) < eqTolSq) + uint(nds2d_rgba_dist_sq(pxT,  pxH) < eqTolSq) +
                              uint(nds2d_rgba_dist_sq(pxC,  pxH) < eqTolSq) + uint(nds2d_rgba_dist_sq(pxG,  pxH) < eqTolSq) +
                              uint(nds2d_rgba_dist_sq(pxF4, pxH) < eqTolSq) + uint(nds2d_rgba_dist_sq(pxI4, pxH) < eqTolSq) +
                              uint(nds2d_rgba_dist_sq(pxH5, pxH) < eqTolSq) + uint(nds2d_rgba_dist_sq(pxI5, pxH) < eqTolSq);
            if (cntH < cntE) {
                const float qx = (sx > 0) ? f.x : (1.0f - f.x);
                const float qy = (sy > 0) ? f.y : (1.0f - f.y);
                const float diffQ = qx - qy;
                const float diagBridge = smoothstep(1.42f - aa * 0.85f, 1.42f + aa * 0.85f,
                                                    qx + qy + 0.08f * diffQ * diffQ);
                half4 bCol;
                int2 bOff;
                if (alphaOverlay && (E.a > 0.5h) && (pxH.a < 0.5h) && (pxV.a < 0.5h)) {
                    bCol = half4(0.0h);
                    bOff = int2(sx, 0);
                } else if (alphaOverlay && (E.a < 0.5h) && (pxH.a > 0.5h) && (pxV.a > 0.5h)) {
                    bCol = (nds2d_ycbcr_dist_sq(pxH.rgb, pxDiag.rgb) <= nds2d_ycbcr_dist_sq(pxV.rgb, pxDiag.rgb)) ? pxH : pxV;
                    bOff = int2(sx, 0);
                } else {
                    bCol = pxH;
                    bOff = int2(sx, 0);
                }
                res.rgba = nds2d_mix_rgba_no_halo(E, bCol, half(diagBridge));
                if (alphaOverlay && E.a > 0.5h && bCol.a < 0.5h && diagBridge > 0.004f) {
                    const half4 rawNb = nds2d_fetch_raw_clamped(tex, ip + bOff, sz);
                    const uint rawNbA = uint(rawNb.a * 255.0h + 0.5h);
                    if (rawNbA >= 1u && rawNbA <= 16u) {
                        res.semiOverlay = rawNb;
                        res.hasSemiUnder = true;
                    }
                }
                return res;
            }
            if (cntE < cntH) {
                // E / pxDiag is the sparser thin ink stroke — keep it intact across the diagonal!
                res.rgba = E;
                return res;
            }
        } else if (eEqDiag && !hEqV) {
            // 3-color outlined 45-degree diagonal ribbon: keep E as a uniform-width smooth diagonal
            // and anti-alias each opposite corner toward pxH and pxV independently.
            const float qx = (sx > 0) ? f.x : (1.0f - f.x);
            const float qy = (sy > 0) ? f.y : (1.0f - f.y);
            const float ribAa = clamp(0.58f / min(pxScale.x, pxScale.y), 0.07f, 0.20f);
            const float dHV = qx - qy;
            if (dHV > 0.5f - ribAa) {
                const float wH = smoothstep(0.5f - ribAa, 0.5f + ribAa, dHV);
                res.rgba = nds2d_mix_rgba_no_halo(E, pxH, half(wH));
                if (alphaOverlay && E.a > 0.5h && pxH.a < 0.5h && wH > 0.004f) {
                    const half4 rawNb = nds2d_fetch_raw_clamped(tex, ip + int2(sx, 0), sz);
                    const uint rawNbA = uint(rawNb.a * 255.0h + 0.5h);
                    if (rawNbA >= 1u && rawNbA <= 16u) {
                        res.semiOverlay = rawNb;
                        res.hasSemiUnder = true;
                    }
                }
            } else if (-dHV > 0.5f - ribAa) {
                const float wV = smoothstep(0.5f - ribAa, 0.5f + ribAa, -dHV);
                res.rgba = nds2d_mix_rgba_no_halo(E, pxV, half(wV));
                if (alphaOverlay && E.a > 0.5h && pxV.a < 0.5h && wV > 0.004f) {
                    const half4 rawNb = nds2d_fetch_raw_clamped(tex, ip + int2(0, sy), sz);
                    const uint rawNbA = uint(rawNb.a * 255.0h + 0.5h);
                    if (rawNbA >= 1u && rawNbA <= 16u) {
                        res.semiOverlay = rawNb;
                        res.hasSemiUnder = true;
                    }
                }
            } else {
                res.rgba = E;
            }
            return res;
        }
    }

    const half jg = nds2d_rgba_dist(pxH, pxT) + nds2d_rgba_dist(pxH, pxI4) +
                    nds2d_rgba_dist(pxV, pxO) + nds2d_rgba_dist(pxV, pxI5) +
                    4.0h * nds2d_rgba_dist(E, pxDiag);
    const half k  = nds2d_rgba_dist(E, pxC) + nds2d_rgba_dist(E, pxG) +
                    nds2d_rgba_dist(pxDiag, pxF4) + nds2d_rgba_dist(pxDiag, pxH5) +
                    4.0h * nds2d_rgba_dist(pxH, pxV);

    if (k >= jg) {
        if (softPixels) {
            res.rgba = sample_2d_smooth_contour_rgba(tex, uv, texSize, pxScale, alphaOverlay);
            if (alphaOverlay && E.a > 0.5h && res.rgba.a < 0.996h) {
                const int2 nbOff = (pxH.a < 0.5h) ? int2(sx, 0) : ((pxV.a < 0.5h) ? int2(0, sy) : int2(sx, sy));
                const half4 rawNb = nds2d_fetch_raw_clamped(tex, ip + nbOff, sz);
                const uint rawNbA = uint(rawNb.a * 255.0h + 0.5h);
                if (rawNbA >= 1u && rawNbA <= 16u) {
                    res.semiOverlay = rawNb;
                    res.hasSemiUnder = true;
                }
            }
        } else {
            res.rgba = E;
        }
        return res;
    }

    // Local coordinates (qx, qy) in [0..1]^2 measured toward the active corner (1, 1)
    const float qx = (sx > 0) ? f.x : (1.0f - f.x);
    const float qy = (sy > 0) ? f.y : (1.0f - f.y);

    const bool dominant = (jg > 3.6h * k);
    const bool normalDoLine = dominant || (!eEqH && !eEqV &&
                                           !(nds2d_rgba_dist_sq(pxH, pxT) < eqTolSq && nds2d_rgba_dist_sq(pxH, pxC) < eqTolSq) &&
                                           !(nds2d_rgba_dist_sq(pxV, pxO) < eqTolSq && nds2d_rgba_dist_sq(pxV, pxG) < eqTolSq));
    // Smooth convex 1-pixel isolated glyph dots ('.','!','i') without notching upright 1-px stems ('I','L','T')
    // or breaking checkerboard dithering (requires hEqD && vEqD).
    const bool convexGlyphCorner = softPixels && !normalDoLine && !eEqH && !eEqV && hEqD && vEqD &&
                                   (nds2d_rgba_dist_sq(E, pxO) >= eqTolSq) &&
                                   (nds2d_rgba_dist_sq(E, pxT) >= eqTolSq);

    const float halfAa = aa;
    float edge = 0.0f;
    if (!normalDoLine && !convexGlyphCorner) {
        edge = smoothstep(1.66f - halfAa, 1.66f + halfAa, qx + qy) * (softPixels ? 0.58f : 0.45f);
    } else if (convexGlyphCorner) {
        // Exact C1 tangent quarter-circle SDF (Flex Font): rounds outer corners of glyphs
        // and speech bubbles into smooth curves, and turns 1x1 dots ('.','!','i') into circles.
        const float2 dc = max(float2(qx, qy) - float2(0.5f), float2(0.0f));
        const float rad = length(dc);
        edge = smoothstep(0.50f - halfAa * 0.72f, 0.50f + halfAa * 0.72f, rad);
    } else {
        const half distFG = nds2d_rgba_dist(pxH, pxG);
        const half distHC = nds2d_rgba_dist(pxV, pxC);
        const bool shallow = (2.2h * distFG <= distHC) && (nds2d_rgba_dist_sq(E, pxG) >= eqTolSq) && (nds2d_rgba_dist_sq(pxO, pxG) >= eqTolSq);
        const bool steep   = (2.2h * distHC <= distFG) && (nds2d_rgba_dist_sq(E, pxC) >= eqTolSq) && (nds2d_rgba_dist_sq(pxT, pxC) >= eqTolSq);
        const float slopeAa = softPixels ? (halfAa * 0.85f) : halfAa;
        if (shallow && !steep) {
            edge = smoothstep(1.30f - slopeAa, 1.30f + slopeAa, 0.5f * qx + qy);
        } else if (steep && !shallow) {
            edge = smoothstep(1.30f - slopeAa, 1.30f + slopeAa, qx + 0.5f * qy);
        } else if (shallow && steep) {
            edge = max(smoothstep(1.30f - slopeAa, 1.30f + slopeAa, 0.5f * qx + qy),
                       smoothstep(1.30f - slopeAa, 1.30f + slopeAa, qx + 0.5f * qy));
        } else if (softPixels) {
            if ((nds2d_rgba_dist_sq(E, pxC) < eqTolSq) || (nds2d_rgba_dist_sq(E, pxG) < eqTolSq)) {
                edge = smoothstep(1.50f - halfAa, 1.50f + halfAa, qx + qy);
            } else {
                // Smooth circular-arc curve along 45-deg transitions for hand-drawn Flex Font feel
                const float2 dc = max(float2(qx, qy) - float2(0.5f), float2(0.0f));
                const float rad = length(dc);
                edge = smoothstep(0.50f - halfAa * 0.78f, 0.50f + halfAa * 0.78f, rad);
            }
        } else {
            edge = smoothstep(1.50f - halfAa, 1.50f + halfAa, qx + qy);
        }
    }

    // Pick the better-matching neighbor; when rounding an opaque/transparent cutout edge,
    // pick whichever of (pxH, pxV) has the matching side of the diagonal (same opacity as pxH/pxV).
    half4 blendCol;
    int2 blendOffset;
    if (alphaOverlay && (E.a > 0.5h) && (pxH.a < 0.5h) && (pxV.a < 0.5h)) {
        blendCol = half4(0.0h);
        blendOffset = int2(sx, 0);
    } else if (alphaOverlay && (E.a < 0.5h) && (pxH.a > 0.5h) && (pxV.a > 0.5h)) {
        blendCol = (nds2d_ycbcr_dist_sq(pxH.rgb, pxDiag.rgb) <= nds2d_ycbcr_dist_sq(pxV.rgb, pxDiag.rgb)) ? pxH : pxV;
        blendOffset = int2(sx, 0);
    } else if (nds2d_rgba_dist_sq(E, pxH) <= nds2d_rgba_dist_sq(E, pxV)) {
        blendCol = pxH;
        blendOffset = int2(sx, 0);
    } else {
        blendCol = pxV;
        blendOffset = int2(0, sy);
    }

    res.rgba = nds2d_mix_rgba_no_halo(E, blendCol, half(edge));

    // Preserve translucent 2D dialogue box (overA in 1..16) underneath a rounded opaque glyph corner.
    if (alphaOverlay && E.a > 0.5h && blendCol.a < 0.5h && edge > 0.004f) {
        const half4 rawNb = nds2d_fetch_raw_clamped(tex, ip + blendOffset, sz);
        const uint rawNbA = uint(rawNb.a * 255.0h + 0.5h);
        if (rawNbA >= 1u && rawNbA <= 16u) {
            res.semiOverlay = rawNb;
            res.hasSemiUnder = true;
        }
    }
    return res;
}

fragment half4 nds_present_fragment(NdsPresentOut in [[stage_in]],
                                    texture2d<half, access::sample> tex [[texture(0)]],
                                    constant NdsPresentUniforms& u [[buffer(0)]]) {
    constexpr sampler sNearest(coord::normalized, address::clamp_to_edge, filter::nearest);
    constexpr sampler sLinear(coord::normalized, address::clamp_to_edge, filter::linear);

    half3 rgb;
    if (u.postFilter == 0u) {
        // Sharp pixel-accurate nearest
        rgb = tex.sample(sNearest, in.uv).rgb;
    } else if (u.postFilter == 1u) {
        // Smooth bilinear
        rgb = tex.sample(sLinear, in.uv).rgb;
    } else if (u.postFilter == 2u) {
        // Subtle Nintendo DS LCD pixel grid (scale-aware so high-res 3D stays clean)
        rgb = tex.sample(sLinear, in.uv).rgb;
        const float2 dsPx = in.uv * float2(256.0f, 192.0f);
        const float2 f = fract(dsPx);
        const float gridX = smoothstep(0.0f, 0.08f, f.x) * smoothstep(1.0f, 0.92f, f.x);
        const float gridY = smoothstep(0.0f, 0.08f, f.y) * smoothstep(1.0f, 0.92f, f.y);
        const float strength = clamp(u.sharpness, 0.0f, 1.0f) * 0.28f;
        const float mask = mix(1.0f, 0.65f + 0.35f * (gridX * gridY), strength);
        rgb *= half(mask);
    } else if (u.postFilter == 3u) {
        // Contrast Adaptive Sharpening (CAS)
        const float2 inv = 1.0f / max(u.srcTexSize, float2(1.0f));
        const half3 c = tex.sample(sLinear, in.uv).rgb;
        const half3 n = tex.sample(sLinear, in.uv + float2(0.0f, -inv.y)).rgb;
        const half3 s = tex.sample(sLinear, in.uv + float2(0.0f,  inv.y)).rgb;
        const half3 w = tex.sample(sLinear, in.uv + float2(-inv.x, 0.0f)).rgb;
        const half3 e = tex.sample(sLinear, in.uv + float2( inv.x, 0.0f)).rgb;
        const half3 mn = min(c, min(min(n, s), min(w, e)));
        const half3 mx = max(c, max(max(n, s), max(w, e)));
        const half3 amp = sqrt(clamp(min(mn, half3(1.0h) - mx) / max(mx, half3(1e-4h)), half3(0.0h), half3(1.0h)));
        const half peak = mix(-0.125h, -0.22h, half(clamp(u.sharpness, 0.0f, 1.0f)));
        const half3 wgt = amp * peak;
        rgb = clamp((c + (n + s + w + e) * wgt) / (half3(1.0h) + 4.0h * wgt), half3(0.0h), half3(1.0h));
    } else if (u.postFilter == 4u) {
        // Dedicated 2D Sharp Bilinear (native/low-res 2D screens; keeps high-res 3D smooth bilinear)
        if (u.srcTexSize.x <= 512.0f) {
            rgb = sample_2d_sharp_rgb(tex, in.uv, u.srcTexSize, u.dstPixelSize, false, half3(0.0h));
        } else {
            rgb = tex.sample(sLinear, in.uv).rgb;
        }
    } else if (u.postFilter == 5u) {
        // Dedicated 2D xBRZ pixel-art filter (native 256x192 2D screens; keeps high-res 3D clean)
        if (u.srcTexSize.x <= 512.0f) {
            rgb = sample_2d_xbrz_rgba(tex, in.uv, u.srcTexSize, u.dstPixelSize, u.rotMode, false, false).rgba.rgb;
        } else {
            rgb = tex.sample(sLinear, in.uv).rgb;
        }
    } else if (u.postFilter == 6u) {
        // HD Smooth (postFilter == 6): anti-pixel smooth 2D text/sprites; high-res 3D already AA/xBRZ-smoothed
        if (u.srcTexSize.x <= 512.0f) {
            rgb = sample_2d_xbrz_rgba(tex, in.uv, u.srcTexSize, u.dstPixelSize, u.rotMode, false, true).rgba.rgb;
        } else {
            rgb = tex.sample(sLinear, in.uv).rgb;
        }
    } else {
        // Smooth Text (postFilter == 7): anti-pixel smooth 2D text/sprites only; keeps high-res 3D crisp bilinear
        if (u.srcTexSize.x <= 512.0f) {
            rgb = sample_2d_xbrz_rgba(tex, in.uv, u.srcTexSize, u.dstPixelSize, u.rotMode, false, true).rgba.rgb;
        } else {
            rgb = tex.sample(sLinear, in.uv).rgb;
        }
    }

    rgb = apply_color_grade(rgb, u);
    return half4(rgb, 1.0h);
}

// Fast neutral presentation path (Nearest/Bilinear with default color grade):
// avoids color-grade branches/pow() and CAS/LCD grid overhead across all output pixels.
fragment half4 nds_present_copy_fast_fragment(NdsPresentOut in [[stage_in]],
                                              texture2d<half, access::sample> tex [[texture(0)]],
                                              constant NdsPresentUniforms& u [[buffer(0)]]) {
    constexpr sampler sNearest(coord::normalized, address::clamp_to_edge, filter::nearest);
    constexpr sampler sLinear(coord::normalized, address::clamp_to_edge, filter::linear);
    const half3 rgb = (u.postFilter == 0u) ? tex.sample(sNearest, in.uv).rgb
                                           : tex.sample(sLinear, in.uv).rgb;
    return half4(rgb, 1.0h);
}

// ============================================================================
// GPU-Direct 2D+3D Composition Fragment Shader
// Fuses compressed private 3D render target (2x..10x) + native 256x192 under/over
// 2D layers + per-scanline hofs, BG0 brightness, BLDCNT 3D/over-2D blending,
// window masks, MasterBrightness, post-filter, and color grading in 1 single pass.
// ============================================================================

struct NdsDirectLine3D {
    short  hofs;          // DS native horizontal 3D scroll (0..511)
    uchar  evy;           // BG0 brightness effect EVY (0..16)
    uchar  flags;         // bit0: has3D, bit1: brightUp, bit2: brightDown,
                          // bit3: masterBrightUp, bit4: masterBrightDown
    uchar  masterFactor;  // Clamped MasterBrightness intensity (0..16)
    uchar  pad0;
    uchar  pad1;
    uchar  pad2;
};

static inline half4 sample_direct_3d(texture2d<half, access::sample> tex3d,
                                     float2 uv3d,
                                     uint postFilter,
                                     float2 srcTexSize,
                                     float sharpness) {
    constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);
    constexpr sampler sLin(coord::normalized, address::clamp_to_edge, filter::linear);
    if (postFilter == 0u) {
        return tex3d.sample(sNear, uv3d);
    }
    half4 c3d = tex3d.sample(sLin, uv3d);
    // Avoid dark fringes at opaque-3D / transparent-sky silhouettes and preserve exact alpha on translucent 3D.
    if (c3d.a > 0.002h && c3d.a < 0.996h) {
        return tex3d.sample(sNear, uv3d);
    }
    if (postFilter == 3u && c3d.a >= 0.996h) {
        const float2 inv = 1.0f / max(srcTexSize, float2(1.0f));
        const half4 n = tex3d.sample(sLin, uv3d + float2(0.0f, -inv.y));
        const half4 s = tex3d.sample(sLin, uv3d + float2(0.0f,  inv.y));
        const half4 w = tex3d.sample(sLin, uv3d + float2(-inv.x, 0.0f));
        const half4 e = tex3d.sample(sLin, uv3d + float2( inv.x, 0.0f));
        if (min(min(n.a, s.a), min(w.a, e.a)) >= 0.996h) {
            const half3 mn = min(c3d.rgb, min(min(n.rgb, s.rgb), min(w.rgb, e.rgb)));
            const half3 mx = max(c3d.rgb, max(max(n.rgb, s.rgb), max(w.rgb, e.rgb)));
            const half3 amp = sqrt(clamp(min(mn, half3(1.0h) - mx) / max(mx, half3(1e-4h)), half3(0.0h), half3(1.0h)));
            const half peak = mix(-0.125h, -0.22h, half(clamp(sharpness, 0.0f, 1.0f)));
            const half3 wgt = amp * peak;
            c3d.rgb = clamp((c3d.rgb + (n.rgb + s.rgb + w.rgb + e.rgb) * wgt) / (half3(1.0h) + 4.0h * wgt),
                            half3(0.0h), half3(1.0h));
        }
    }
    return c3d;
}

static inline half3 sample_direct_under_rgb(texture2d<half, access::sample> underTex,
                                            float2 uv,
                                            half4 underNear,
                                            constant NdsPresentUniforms& u,
                                            bool allowCas,
                                            bool useVector2D,
                                            bool soft2D) {
    if (allowCas && u.postFilter == 4u) {
        return sample_2d_sharp_rgb(underTex, uv, float2(256.0f, 192.0f), u.dstPixelSize, false, underNear.rgb);
    }
    if (useVector2D) {
        return sample_2d_xbrz_rgba(
            underTex, uv, float2(256.0f, 192.0f), u.dstPixelSize, u.rotMode, false, soft2D).rgba.rgb;
    }
    return underNear.rgb;
}

static inline half3 compose_direct_3d_rgb(
    float2 uv,
    texture2d<half, access::sample> tex3d,
    texture2d<half, access::sample> underTex,
    texture2d<half, access::sample> overTex,
    constant NdsPresentUniforms& u,
    constant NdsDirectLine3D* lines,
    bool allowCas) {
    constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);

    const uint dsY = min(uint(uv.y * 192.0f), 191u);
    const NdsDirectLine3D ln = lines[dsY];

    const half4 over = overTex.sample(sNear, uv);
    const uint overA = uint(over.a * 255.0h + 0.5h);

    const bool useVector2D = allowCas && (u.postFilter == 5u || u.postFilter == 6u || u.postFilter == 7u);
    const bool soft2D = (u.postFilter == 6u || u.postFilter == 7u);

    Nds2DReconResult overRec;
    overRec.rgba = (overA >= 250u) ? half4(over.rgb, 1.0h) : half4(0.0h);
    overRec.semiOverlay = half4(0.0h);
    overRec.hasSemiUnder = false;
    if (useVector2D) {
        overRec = sample_2d_xbrz_rgba(
            overTex, uv, float2(256.0f, 192.0f), u.dstPixelSize, u.rotMode, true, soft2D);
    }

    half3 rgb;
    if (useVector2D ? (overRec.rgba.a >= 0.996h) : (overA >= 250u)) {
        // Opaque 2D layer strictly over 3D: skip 10x 3D texture fetch completely,
        // applying optional dedicated 2D pixel-art / text smoothing without touching 3D.
        if (useVector2D) {
            rgb = overRec.rgba.rgb;
        } else if (allowCas && u.postFilter == 4u) {
            rgb = sample_2d_sharp_rgb(overTex, uv, float2(256.0f, 192.0f), u.dstPixelSize, true, over.rgb);
        } else {
            rgb = over.rgb;
        }
    } else {
        const half4 under = underTex.sample(sNear, uv);
        bool needUnder = true;
        bool blendUnder = false;
        half3 r3Saved = half3(0.0h);
        uint a3Saved = 0u;
        rgb = half3(0.0h);

        if ((ln.flags & 1u) != 0u) {
            const uint uFlags = uint(under.a * 255.0h + 0.5h);
            const bool dstBlend3D = ((uFlags & 1u) != 0u) && ((ln.flags & 32u) == 0u);
            const bool winPassBG0 = (uFlags & 2u) != 0u;
            const bool winEffBG0  = (uFlags & 4u) != 0u;

            const float hofsShift = (ln.hofs < 256)
                                        ? (float(ln.hofs) * (1.0f / 256.0f))
                                        : (float(int(ln.hofs) - 512) * (1.0f / 256.0f));
            const float u3d = uv.x + hofsShift;
            if (winPassBG0 && u3d >= 0.0f && u3d < 1.0f) {
                const uint effFilter = allowCas ? ((u.postFilter <= 3u) ? u.postFilter : 1u)
                                                : min(u.postFilter, 1u);
                const half4 c3d = sample_direct_3d(
                    tex3d, float2(u3d, uv.y), effFilter, u.srcTexSize, u.sharpness);
                const uint a3 = uint(c3d.a * 255.0h + 0.5h);
                if (a3 != 0u || ((ln.flags & 64u) != 0u)) {
                    half3 r3 = c3d.rgb;
                    if (dstBlend3D && a3 < 255u) {
                        blendUnder = true;
                        r3Saved = r3;
                        a3Saved = a3;
                    } else {
                        if (!dstBlend3D && winEffBG0 && ln.evy != 0u) {
                            const half evy = half(min(uint(ln.evy), 16u)) * (1.0h / 16.0h);
                            if ((ln.flags & 2u) != 0u) {
                                r3 = r3 + (half3(1.0h) - r3) * evy;
                            } else if ((ln.flags & 4u) != 0u) {
                                r3 = r3 - r3 * evy;
                            }
                        }
                        rgb = r3;
                        needUnder = false;
                    }
                }
            }
        }

        if (needUnder) {
            const half3 underRgb = sample_direct_under_rgb(underTex, uv, under, u, allowCas, useVector2D, soft2D);
            if (blendUnder) {
                const half wSrc = half(a3Saved + 1u) * (1.0h / 256.0h);
                const half wDst = half(255u - a3Saved) * (1.0h / 256.0h);
                rgb = clamp(r3Saved * wSrc + underRgb * wDst, half3(0.0h), half3(1.0h));
            } else {
                rgb = underRgb;
            }
        }

        if (overA >= 1u && overA <= 16u) {
            const half evb = half(overA) * (1.0h / 16.0h);
            rgb = clamp(over.rgb + rgb * evb, half3(0.0h), half3(1.0h));
        } else if (overRec.hasSemiUnder) {
            const uint nbA = uint(overRec.semiOverlay.a * 255.0h + 0.5h);
            const half evb = half(nbA) * (1.0h / 16.0h);
            rgb = clamp(overRec.semiOverlay.rgb + rgb * evb, half3(0.0h), half3(1.0h));
        }

        if (useVector2D && overRec.rgba.a > 0.004h) {
            rgb = mix(rgb, overRec.rgba.rgb, overRec.rgba.a);
        }
    }

    // Per-scanline DS MasterBrightness (exact fade-to-white / fade-to-black).
    // Skipped when u.isRgb555Input == 2u (GPU-Direct DISPCAPCNT captures pre-MasterBrightness).
    if (u.isRgb555Input != 2u && ln.masterFactor != 0u) {
        const half mf = half(min(uint(ln.masterFactor), 16u)) * (1.0h / 16.0h);
        if ((ln.flags & 8u) != 0u) {
            rgb = rgb + (half3(1.0h) - rgb) * mf;
        } else if ((ln.flags & 16u) != 0u) {
            rgb = rgb - rgb * mf;
        }
    }
    return rgb;
}

fragment half4 nds_present_direct3d_fragment(
    NdsPresentOut in [[stage_in]],
    texture2d<half, access::sample> tex3d    [[texture(0)]],
    texture2d<half, access::sample> underTex [[texture(1)]],
    texture2d<half, access::sample> overTex  [[texture(2)]],
    constant NdsPresentUniforms& u           [[buffer(0)]],
    constant NdsDirectLine3D* lines          [[buffer(1)]]) {
    half3 rgb = compose_direct_3d_rgb(in.uv, tex3d, underTex, overTex, u, lines, true);

    if (u.postFilter == 2u) {
        const float2 dsPx = in.uv * float2(256.0f, 192.0f);
        const float2 f = fract(dsPx);
        const float gridX = smoothstep(0.0f, 0.08f, f.x) * smoothstep(1.0f, 0.92f, f.x);
        const float gridY = smoothstep(0.0f, 0.08f, f.y) * smoothstep(1.0f, 0.92f, f.y);
        const float strength = clamp(u.sharpness, 0.0f, 1.0f) * 0.28f;
        const float mask = mix(1.0f, 0.65f + 0.35f * (gridX * gridY), strength);
        rgb *= half(mask);
    }

    rgb = apply_color_grade(rgb, u);
    return half4(rgb, 1.0h);
}

// Fast neutral GPU-Direct 2D+3D path (Nearest/Bilinear with neutral color grade):
// omits CAS, LCD Grid, and color-grade pow() for lower fragment register pressure.
fragment half4 nds_present_direct3d_fast_fragment(
    NdsPresentOut in [[stage_in]],
    texture2d<half, access::sample> tex3d    [[texture(0)]],
    texture2d<half, access::sample> underTex [[texture(1)]],
    texture2d<half, access::sample> overTex  [[texture(2)]],
    constant NdsPresentUniforms& u           [[buffer(0)]],
    constant NdsDirectLine3D* lines          [[buffer(1)]]) {
    const half3 rgb = compose_direct_3d_rgb(in.uv, tex3d, underTex, overTex, u, lines, false);
    return half4(rgb, 1.0h);
}

// Remake-grade 2D HD enhancer for portraits, sprites, painted RPG layers, & HUD/text:
//   - Anime4K-style directional lineart thinning (Push-Grad) + ink core darkening
//   - Fitted Colour Boundaries (anti-aliased cel-shaded transitions, zero watercolor Kuwahara)
//   - Explicit 1-px micro-detail protection (pupils, eye catchlights, eyelashes, thin mouths)
//   - Flex Font crisp glyph & HUD digit edge tightening with zero-halo highlight clamping
//   - Strict opaque-neighbor safety when isOverlay == true (zero black/white sprite fringes)
static inline half3 nds2d_bilerp_3x3(half3 p00, half3 p10, half3 p01, half3 p11, float2 t) {
    const half tx = half(saturate(t.x));
    const half ty = half(saturate(t.y));
    return mix(mix(p00, p10, tx), mix(p01, p11, tx), ty);
}

static inline half3 nds2d_sample_3x3_offset(
    half3 nw, half3 n, half3 ne,
    half3 w,  half3 c, half3 e,
    half3 sw, half3 s, half3 se,
    float2 off) {
    const float2 o = clamp(off, float2(-1.0f), float2(1.0f));
    const bool right = (o.x >= 0.0f);
    const bool down = (o.y >= 0.0f);
    const float ax = abs(o.x);
    const float ay = abs(o.y);
    const half3 p00 = c;
    const half3 p10 = right ? e : w;
    const half3 p01 = down ? s : n;
    const half3 p11 = right ? (down ? se : ne) : (down ? sw : nw);
    return nds2d_bilerp_3x3(p00, p10, p01, p11, float2(ax, ay));
}

static inline half3 nds2d_fetch_safe_nb(texture2d<half, access::sample> tex,
                                        float2 uv,
                                        half3 fallbackRgb,
                                        bool isOverlay) {
    constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);
    const half4 raw = tex.sample(sNear, uv);
    return (!isOverlay || raw.a >= 0.98h) ? raw.rgb : fallbackRgb;
}

static inline half3 nds2d_remake_enhance_core(texture2d<half, access::sample> tex,
                                              int2 ip,
                                              float2 f,
                                              int2 sz,
                                              half3 baseRgb,
                                              half strength,
                                              uint texFilterMode,
                                              bool isOverlay) {
    if (texFilterMode == 3u || strength <= 0.004h) {
        return baseRgb;
    }

    const float2 invSz = 1.0f / float2(sz);
    const float2 uvC = (float2(ip) + 0.5f) * invSz;
    const half3 nw = nds2d_fetch_safe_nb(tex, uvC + float2(-invSz.x, -invSz.y), baseRgb, isOverlay);
    const half3 n  = nds2d_fetch_safe_nb(tex, uvC + float2( 0.0f,    -invSz.y), baseRgb, isOverlay);
    const half3 ne = nds2d_fetch_safe_nb(tex, uvC + float2( invSz.x, -invSz.y), baseRgb, isOverlay);
    const half3 w  = nds2d_fetch_safe_nb(tex, uvC + float2(-invSz.x,  0.0f),    baseRgb, isOverlay);
    const half3 e  = nds2d_fetch_safe_nb(tex, uvC + float2( invSz.x,  0.0f),    baseRgb, isOverlay);
    const half3 sw = nds2d_fetch_safe_nb(tex, uvC + float2(-invSz.x,  invSz.y), baseRgb, isOverlay);
    const half3 s  = nds2d_fetch_safe_nb(tex, uvC + float2( 0.0f,     invSz.y), baseRgb, isOverlay);
    const half3 se = nds2d_fetch_safe_nb(tex, uvC + float2( invSz.x,  invSz.y), baseRgb, isOverlay);

    const half3 lumaW = half3(0.2126h, 0.7152h, 0.0722h);
    const half lC  = dot(baseRgb, lumaW);
    const half lNW = dot(nw, lumaW);
    const half lN  = dot(n, lumaW);
    const half lNE = dot(ne, lumaW);
    const half lW  = dot(w, lumaW);
    const half lE  = dot(e, lumaW);
    const half lSW = dot(sw, lumaW);
    const half lS  = dot(s, lumaW);
    const half lSE = dot(se, lumaW);

    const half minCardL = min(min(lN, lS), min(lW, lE));
    const half maxCardL = max(max(lN, lS), max(lW, lE));
    const half lMin = min(lC, min(min(minCardL, lNW), min(lNE, min(lSW, lSE))));
    const half lMax = max(lC, max(max(maxCardL, lNW), max(lNE, max(lSW, lSE))));
    const half lRange = lMax - lMin;
    if (lRange <= 0.015h) {
        return baseRgb;
    }

    const half3 minRgb = min(baseRgb, min(min(min(n, s), min(w, e)), min(min(nw, ne), min(sw, se))));
    const half3 maxRgb3x3 = max(baseRgb, max(max(max(n, s), max(w, e)), max(max(nw, ne), max(sw, se))));

    // 1. Subtle 5-bit DS RGB555 debanding on smooth skin/sky gradients
    if (lRange < 0.055h) {
        const half3 cardAvg = (n + s + w + e) * 0.25h;
        return clamp(mix(baseRgb, cardAvg, 0.18h * strength), minRgb, maxRgb3x3);
    }

    // 2. Micro-detail protection: 1-px white eye catchlights & 1-px dark pupils
    const half catchlightMask = smoothstep(0.12h, 0.22h, lC - maxCardL) * smoothstep(0.58h, 0.72h, lC);
    const half pupilMask = smoothstep(0.18h, 0.34h, minCardL - lC) *
                           (1.0h - smoothstep(0.16h, 0.30h, lC)) *
                           smoothstep(0.50h, 0.68h, maxCardL);
    const half detailProtect = clamp(max(catchlightMask, pupilMask), 0.0h, 1.0h);

    // 3. Flex Font / HUD glyph & digit detection (white digits + dark outlines)
    const half chromaC = max(baseRgb.r, max(baseRgb.g, baseRgb.b)) - min(baseRgb.r, min(baseRgb.g, baseRgb.b));
    const half isBrightGlyph = smoothstep(0.55h, 0.72h, lC) *
                               (1.0h - smoothstep(0.12h, 0.28h, chromaC)) *
                               smoothstep(0.38h, 0.58h, lRange) *
                               (1.0h - smoothstep(0.22h, 0.36h, lMin));
    const half isDarkOutlineOnBright = (1.0h - smoothstep(0.20h, 0.36h, lC)) *
                                       (1.0h - smoothstep(0.14h, 0.28h, chromaC)) *
                                       smoothstep(0.38h, 0.58h, lRange) *
                                       smoothstep(0.58h, 0.76h, lMax);
    const half glyphMask = clamp(max(isBrightGlyph, isDarkOutlineOnBright), 0.0h, 1.0h);

    half3 rgb = baseRgb;

    // 4. Anime4K directional lineart thinning (Push-Grad) & ink ridge darkening
    {
        const float gx = (float(lNE) + 2.0f * float(lE) + float(lSE)) -
                         (float(lNW) + 2.0f * float(lW) + float(lSW));
        const float gy = (float(lSW) + 2.0f * float(lS) + float(lSE)) -
                         (float(lNW) + 2.0f * float(lN) + float(lNE));
        const float gLenSq = gx * gx + gy * gy;
        if (gLenSq > 1e-5f) {
            const float2 edgeN = float2(gx, gy) * rsqrt(gLenSq);
            const float2 subOff = f - 0.5f;
            const half3 rgbPos = nds2d_sample_3x3_offset(nw, n, ne, w, baseRgb, e, sw, s, se, subOff + edgeN * 0.45f);
            const half3 rgbNeg = nds2d_sample_3x3_offset(nw, n, ne, w, baseRgb, e, sw, s, se, subOff - edgeN * 0.45f);
            const half lPos = dot(rgbPos, lumaW);
            const half lNeg = dot(rgbNeg, lumaW);
            const half lBright = max(lPos, lNeg);
            const half lDark = min(lPos, lNeg);
            const half3 fillRgb = (lPos >= lNeg) ? rgbPos : rgbNeg;

            // Line thinning on shoulders of dark ink strokes (eyes, hair strands, jawlines)
            const half shoulderGate = smoothstep(0.16h, 0.34h, lRange) *
                                      (1.0h - smoothstep(0.28h, 0.44h, lDark)) *
                                      smoothstep(0.06h, 0.16h, lBright - lC);
            const half thinAmt = shoulderGate * 0.32h * strength * (1.0h - detailProtect) * (1.0h - glyphMask);
            rgb = mix(rgb, fillRgb, thinAmt);

            // Ink core ridge darkening (keeps thin anime strokes continuous and crisp)
            const half avgSides = 0.5h * (lPos + lNeg);
            const half inkCore = smoothstep(0.05h, 0.16h, min(lPos, lNeg) - lC + 0.04h) *
                                 smoothstep(0.05h, 0.16h, avgSides - lC) *
                                 (1.0h - smoothstep(0.22h, 0.40h, lC));
            rgb = mix(rgb, rgb * 0.72h, inkCore * 0.75h * strength * (1.0h - catchlightMask));
        }
    }

    // 5. Crisp zero-halo Flex Font / HUD digit S-curve tightening
    if (glyphMask > 0.01h) {
        const half invR = 1.0h / max(lRange, 1e-4h);
        const half tL = saturate((dot(rgb, lumaW) - lMin) * invR);
        const half sL = tL * tL * (3.0h - 2.0h * tL);
        const half tightL = mix(tL, sL * sL * (3.0h - 2.0h * sL), 0.75h);
        const half3 glyphFit = mix(minRgb, maxRgb3x3, tightL);
        rgb = mix(rgb, glyphFit, glyphMask * 0.62h * strength);
    }

    // 6. Fitted Colour Boundaries (FCB): crisp cel-shaded borders without watercolor Kuwahara blur
    if (lRange > 0.06h && lRange < 0.75h && detailProtect < 0.99h) {
        const half invR = 1.0h / max(lRange, 1e-4h);
        const half t = saturate((dot(rgb, lumaW) - lMin) * invR);
        const half s = t * t * (3.0h - 2.0h * t);
        const half3 fitted = mix(minRgb, maxRgb3x3, s);
        const half fcbAmt = 0.38h *
                            smoothstep(0.06h, 0.18h, lRange) *
                            (1.0h - detailProtect) *
                            (1.0h - glyphMask) *
                            strength;
        rgb = mix(rgb, fitted, fcbAmt);
    }

    // Strict highlight clamping: never exceed local maxRgb3x3 (zero white ringing/halo)
    return clamp(rgb, max(minRgb * 0.80h, half3(0.0h)), maxRgb3x3);
}

static inline half3 nds2d_remake_enhance(texture2d<half, access::sample> tex,
                                         int2 ip,
                                         float2 f,
                                         int2 sz,
                                         half3 baseRgb,
                                         half strength,
                                         uint texFilterMode) {
    return nds2d_remake_enhance_core(tex, ip, f, sz, baseRgb, strength, texFilterMode, false);
}

static inline half4 nds2d_remake_enhance_overlay(texture2d<half, access::sample> overTex,
                                                 int2 ip,
                                                 float2 f,
                                                 int2 sz,
                                                 half4 baseRgba,
                                                 uint texFilterMode) {
    if (texFilterMode == 3u || baseRgba.a <= 0.05h) {
        return baseRgba;
    }
    const half3 enh = nds2d_remake_enhance_core(overTex, ip, f, sz, baseRgba.rgb, 0.96h, texFilterMode, true);
    return half4(enh, baseRgba.a);
}

// Lean neutral-grade Vector 2D presentation shader (postFilter >= 5):
// single compile-time sample_2d_xbrz_rgba(alphaOverlay=false) call site, zero color-grade pow().
fragment half4 nds_present_vector2d_fast_fragment(
    NdsPresentOut in [[stage_in]],
    texture2d<half, access::sample> tex [[texture(0)]],
    constant NdsPresentUniforms& u      [[buffer(0)]]) {
    if (u.srcTexSize.x <= 512.0f) {
        const bool softPixels = (u.postFilter >= 6u);
        half3 rgb = sample_2d_xbrz_rgba(
            tex, in.uv, u.srcTexSize, u.dstPixelSize, u.rotMode, false, softPixels).rgba.rgb;
        if (softPixels) {
            const int2 sz = max(int2(u.srcTexSize + 0.5f), int2(1));
            const float2 tc = in.uv * float2(sz);
            const int2 ip = clamp(int2(floor(tc)), int2(0), sz - int2(1));
            rgb = nds2d_remake_enhance(tex, ip, fract(tc), sz, rgb, 0.95h, u.texFilterMode);
        }
        return half4(rgb, 1.0h);
    }
    constexpr sampler sLinear(coord::normalized, address::clamp_to_edge, filter::linear);
    return half4(tex.sample(sLinear, in.uv).rgb, 1.0h);
}

// In-tile 2-draw split for neutral-grade Direct3D Vector 2D (postFilter >= 5):
// Draw 1 resolves 3D + underTex (single compile-time alphaOverlay=false call site) into TBDR tile color(0).
fragment half4 nds_present_direct3d_base_vec2d_fragment(
    NdsPresentOut in [[stage_in]],
    texture2d<half, access::sample> tex3d    [[texture(0)]],
    texture2d<half, access::sample> underTex [[texture(1)]],
    constant NdsPresentUniforms& u           [[buffer(0)]],
    constant NdsDirectLine3D* lines          [[buffer(1)]]) {
    constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);

    const uint dsY = min(uint(in.uv.y * 192.0f), 191u);
    const NdsDirectLine3D ln = lines[dsY];
    const half4 under = underTex.sample(sNear, in.uv);

    bool needUnder = true;
    bool blendUnder = false;
    half3 r3Saved = half3(0.0h);
    uint a3Saved = 0u;
    half3 rgb = half3(0.0h);

    if ((ln.flags & 1u) != 0u) {
        const uint uFlags = uint(under.a * 255.0h + 0.5h);
        const bool dstBlend3D = ((uFlags & 1u) != 0u) && ((ln.flags & 32u) == 0u);
        const bool winPassBG0 = (uFlags & 2u) != 0u;
        const bool winEffBG0  = (uFlags & 4u) != 0u;

        const float hofsShift = (ln.hofs < 256)
                                    ? (float(ln.hofs) * (1.0f / 256.0f))
                                    : (float(int(ln.hofs) - 512) * (1.0f / 256.0f));
        const float u3d = in.uv.x + hofsShift;
        if (winPassBG0 && u3d >= 0.0f && u3d < 1.0f) {
            const half4 c3d = sample_direct_3d(
                tex3d, float2(u3d, in.uv.y), 1u, u.srcTexSize, u.sharpness);
            const uint a3 = uint(c3d.a * 255.0h + 0.5h);
            if (a3 != 0u || ((ln.flags & 64u) != 0u)) {
                half3 r3 = c3d.rgb;
                if (dstBlend3D && a3 < 255u) {
                    blendUnder = true;
                    r3Saved = r3;
                    a3Saved = a3;
                } else {
                    if (!dstBlend3D && winEffBG0 && ln.evy != 0u) {
                        const half evy = half(min(uint(ln.evy), 16u)) * (1.0h / 16.0h);
                        if ((ln.flags & 2u) != 0u) {
                            r3 = r3 + (half3(1.0h) - r3) * evy;
                        } else if ((ln.flags & 4u) != 0u) {
                            r3 = r3 - r3 * evy;
                        }
                    }
                    rgb = r3;
                    needUnder = false;
                }
            }
        }
    }

    if (needUnder) {
        const half3 underRgb = sample_2d_xbrz_rgba(
            underTex, in.uv, float2(256.0f, 192.0f), u.dstPixelSize, u.rotMode, false, u.postFilter >= 6u).rgba.rgb;
        if (blendUnder) {
            const half wSrc = half(a3Saved + 1u) * (1.0h / 256.0h);
            const half wDst = half(255u - a3Saved) * (1.0h / 256.0h);
            rgb = clamp(r3Saved * wSrc + underRgb * wDst, half3(0.0h), half3(1.0h));
        } else {
            rgb = underRgb;
        }
    }
    return half4(rgb, 1.0h);
}

// Draw 2 composites overTex directly from TBDR tile color(0) using 1 gather4 reject + single alphaOverlay=true
// call site, then applies per-scanline DS MasterBrightness.
fragment half4 nds_present_direct3d_over_vec2d_fragment(
    NdsPresentOut in [[stage_in]],
    half4 dstCol [[color(0)]],
    texture2d<half, access::sample> overTex [[texture(0)]],
    constant NdsPresentUniforms& u          [[buffer(0)]],
    constant NdsDirectLine3D* lines         [[buffer(1)]]) {
    constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);

    const uint dsY = min(uint(in.uv.y * 192.0f), 191u);
    const NdsDirectLine3D ln = lines[dsY];
    half3 rgb = dstCol.rgb;

    const int2 sz = int2(256, 192);
    const float2 tc = in.uv * float2(sz);
    const int2 ip = clamp(int2(floor(tc)), int2(0), sz - int2(1));
    const float2 f = fract(tc);
    const int sx = (f.x >= 0.5f) ? 1 : -1;
    const int sy = (f.y >= 0.5f) ? 1 : -1;
    const int2 pMin = int2((sx > 0) ? ip.x : (ip.x - 1), (sy > 0) ? ip.y : (ip.y - 1));
    const half4 gA = overTex.gather(sNear, (float2(pMin) + 1.0f) / float2(sz), int2(0), component::w);
    const half maxGa = max(max(gA.x, gA.y), max(gA.z, gA.w));

    if (maxGa >= 0.002h) {
        const half4 over = overTex.sample(sNear, in.uv);
        const uint overA = uint(over.a * 255.0h + 0.5h);

        Nds2DReconResult overRec;
        overRec.rgba = half4(0.0h);
        overRec.semiOverlay = half4(0.0h);
        overRec.hasSemiUnder = false;
        if (maxGa >= 0.98h) {
            overRec = sample_2d_xbrz_rgba(
                overTex, in.uv, float2(256.0f, 192.0f), u.dstPixelSize, u.rotMode, true, u.postFilter >= 6u);
            if (u.postFilter >= 6u && u.texFilterMode != 3u && overRec.rgba.a > 0.05h) {
                overRec.rgba = nds2d_remake_enhance_overlay(overTex, ip, f, sz, overRec.rgba, u.texFilterMode);
            }
        }

        if (overRec.rgba.a >= 0.996h) {
            rgb = overRec.rgba.rgb;
        } else {
            if (overA >= 1u && overA <= 16u) {
                const half evb = half(overA) * (1.0h / 16.0h);
                rgb = clamp(over.rgb + rgb * evb, half3(0.0h), half3(1.0h));
            } else if (overRec.hasSemiUnder) {
                const uint nbA = uint(overRec.semiOverlay.a * 255.0h + 0.5h);
                const half evb = half(nbA) * (1.0h / 16.0h);
                rgb = clamp(overRec.semiOverlay.rgb + rgb * evb, half3(0.0h), half3(1.0h));
            }
            if (overRec.rgba.a > 0.004h) {
                rgb = mix(rgb, overRec.rgba.rgb, overRec.rgba.a);
            }
        }
    }

    if (u.isRgb555Input != 2u && ln.masterFactor != 0u) {
        const half mf = half(min(uint(ln.masterFactor), 16u)) * (1.0h / 16.0h);
        if ((ln.flags & 8u) != 0u) {
            rgb = rgb + (half3(1.0h) - rgb) * mf;
        } else if ((ln.flags & 16u) != 0u) {
            rgb = rgb - rgb * mf;
        }
    }
    return half4(rgb, 1.0h);
}

// ============================================================================
// Pre-classified 512x384 R16Uint Quadrant Plan for 256x192 Vector-2D / Flex Font
// Runs YCbCr distances, sqrt(), multi-slope span tracing, and Kopf-Lischinski
// topology ONCE per DS quadrant (196 K threads in L2 SRAM) instead of repeating
// on ~3.5 M Retina pixels.
// ============================================================================

struct NdsVec2DPlanParams {
    uint alphaOverlay;
    uint softPixels;
    uint texFilterMode;
    uint visualTheme;
};

struct NdsSpanEval {
    bool  valid;
    bool  isSStep;
    bool  hasVisible;
    float s0;
    float s1;
};

static inline bool nds2d_is_semi_under_raw(half4 rawNb) {
    const uint rawNbA = uint(rawNb.a * 255.0h + 0.5h);
    return (rawNbA >= 1u && rawNbA <= 16u);
}

static inline half4 nds2d_classify_raw(half4 raw, bool alphaOverlay) {
    if (alphaOverlay) {
        return (raw.a >= 0.98h) ? half4(raw.rgb, 1.0h) : half4(0.0h);
    }
    return half4(raw.rgb, 1.0h);
}

static inline NdsSpanEval nds2d_eval_axis_span(const threadgroup half4* tile,
                                               int cx,
                                               int cy,
                                               int2 perpDir,
                                               int2 tangDir,
                                               half4 E,
                                               half4 nb,
                                               bool alphaOverlay) {
    NdsSpanEval out;
    out.valid = false;
    out.isSStep = false;
    out.hasVisible = false;
    out.s0 = 0.0f;
    out.s1 = 0.0f;

    constexpr half eqTolSq = half((30.0f / 255.0f) * (30.0f / 255.0f));
    constexpr half minEdgeSq = half((32.0f / 255.0f) * (32.0f / 255.0f));
    const half edgeDistSq = nds2d_rgba_dist_sq(E, nb);
    if (edgeDistSq < minEdgeSq) {
        return out;
    }

    int dPos = 0, stepPos = 0;
    bool hitPos = false;
    {
        half4 prevE = E;
        half4 prevN = nb;
        for (int k = 1; k <= 6; ++k) {
            const int2 pE = int2(cx, cy) + tangDir * k;
            const int2 pN = pE + perpDir;
            const half4 curE = nds2d_classify_raw(tile[pE.y * 20 + pE.x], alphaOverlay);
            const half4 curN = nds2d_classify_raw(tile[pN.y * 20 + pN.x], alphaOverlay);
            const half curEdgeSq = nds2d_rgba_dist_sq(curE, curN);
            const half dEE = nds2d_rgba_dist_sq(prevE, curE);
            const half dNN = nds2d_rgba_dist_sq(prevN, curN);
            const half dEN = nds2d_rgba_dist_sq(prevE, curN);
            const half dNE = nds2d_rgba_dist_sq(prevN, curE);
            const half maxTangSq = max(eqTolSq, min(edgeDistSq, curEdgeSq) * 0.22h);
            const bool cont = (curEdgeSq >= eqTolSq) &&
                              (curEdgeSq >= edgeDistSq * 0.25h) &&
                              (dEE < maxTangSq) &&
                              (dNN < maxTangSq) &&
                              (dEE < dNE * 0.45h) &&
                              (dNN < dEN * 0.45h);
            if (cont) {
                if (k == 6) {
                    hitPos = true;
                    break;
                }
                dPos = k;
                prevE = curE;
                prevN = curN;
            } else {
                const half endTolSq = max(eqTolSq, edgeDistSq * 0.28h);
                const bool eEndIsN = (dNE < endTolSq) && (dEE > endTolSq * 1.2h);
                const bool nEndIsE = (dEN < endTolSq) && (dNN > endTolSq * 1.2h);
                if (eEndIsN && !nEndIsE) stepPos = 1;
                else if (nEndIsE && !eEndIsN) stepPos = -1;
                break;
            }
        }
    }

    int dNeg = 0, stepNeg = 0;
    bool hitNeg = false;
    {
        half4 prevE = E;
        half4 prevN = nb;
        for (int k = 1; k <= 6; ++k) {
            const int2 pE = int2(cx, cy) - tangDir * k;
            const int2 pN = pE + perpDir;
            const half4 curE = nds2d_classify_raw(tile[pE.y * 20 + pE.x], alphaOverlay);
            const half4 curN = nds2d_classify_raw(tile[pN.y * 20 + pN.x], alphaOverlay);
            const half curEdgeSq = nds2d_rgba_dist_sq(curE, curN);
            const half dEE = nds2d_rgba_dist_sq(prevE, curE);
            const half dNN = nds2d_rgba_dist_sq(prevN, curN);
            const half dEN = nds2d_rgba_dist_sq(prevE, curN);
            const half dNE = nds2d_rgba_dist_sq(prevN, curE);
            const half maxTangSq = max(eqTolSq, min(edgeDistSq, curEdgeSq) * 0.22h);
            const bool cont = (curEdgeSq >= eqTolSq) &&
                              (curEdgeSq >= edgeDistSq * 0.25h) &&
                              (dEE < maxTangSq) &&
                              (dNN < maxTangSq) &&
                              (dEE < dNE * 0.45h) &&
                              (dNN < dEN * 0.45h);
            if (cont) {
                if (k == 6) {
                    hitNeg = true;
                    break;
                }
                dNeg = k;
                prevE = curE;
                prevN = curN;
            } else {
                const half endTolSq = max(eqTolSq, edgeDistSq * 0.28h);
                const bool eEndIsN = (dNE < endTolSq) && (dEE > endTolSq * 1.2h);
                const bool nEndIsE = (dEN < endTolSq) && (dNN > endTolSq * 1.2h);
                if (eEndIsN && !nEndIsE) stepNeg = 1;
                else if (nEndIsE && !eEndIsN) stepNeg = -1;
                break;
            }
        }
    }

    const int L = dNeg + dPos + 1;
    if (hitNeg || hitPos || L < 2 || L > 6) {
        return out;
    }

    const float u0 = float(dNeg) + 0.5f;
    const float u1 = float(dNeg) + 1.0f;
    if (stepNeg == -stepPos && stepPos != 0) {
        // S-step: analytical linear ramp across the full run (supports 2:1 .. 6:1 italic/curved slopes).
        out.s0 = mix(0.5f * float(stepNeg), 0.5f * float(stepPos), u0 / float(L));
        out.s1 = mix(0.5f * float(stepNeg), 0.5f * float(stepPos), u1 / float(L));
        out.valid = true;
        out.isSStep = true;
    } else if (stepNeg == stepPos && stepPos != 0 && L == 2) {
        // U-cap: round 2-px tops/sides of O/0/8/C/S/e/o while leaving >=3 px flat stems untouched.
        const float t0 = abs((u0 / 2.0f) * 2.0f - 1.0f);
        const float t1 = abs((u1 / 2.0f) * 2.0f - 1.0f);
        out.s0 = 0.5f * float(stepPos) * t0 * t0;
        out.s1 = 0.5f * float(stepPos) * t1 * t1;
        out.valid = true;
        out.isSStep = false;
    } else if ((stepNeg != 0) != (stepPos != 0) && L <= 3) {
        // L-curve: short 2..3 px curved arcs only (long >=4 px UI boxes remain razor-sharp 90 deg).
        const float invHalfL = 2.0f / float(L);
        float t0, t1;
        int st;
        if (stepPos != 0) {
            t0 = clamp((u0 - 0.5f * float(L)) * invHalfL, 0.0f, 1.0f);
            t1 = clamp((u1 - 0.5f * float(L)) * invHalfL, 0.0f, 1.0f);
            st = stepPos;
        } else {
            t0 = clamp((0.5f * float(L) - u0) * invHalfL, 0.0f, 1.0f);
            t1 = clamp((0.5f * float(L) - u1) * invHalfL, 0.0f, 1.0f);
            st = stepNeg;
        }
        out.s0 = 0.5f * float(st) * t0;
        out.s1 = 0.5f * float(st) * t1;
        out.valid = (max(abs(out.s0), abs(out.s1)) > 0.01f);
        out.isSStep = false;
    }

    out.hasVisible = (max(out.s0, out.s1) > -0.22f);
    return out;
}

static inline half nds2d_tile_3x3_luma_range(threadgroup const half4* tile,
                                             int cx,
                                             int cy,
                                             half3 baseRgb,
                                             bool alphaOverlay) {
    const half3 lumaW = half3(0.2126h, 0.7152h, 0.0722h);
    const half lC = dot(baseRgb, lumaW);
    half lMin = lC;
    half lMax = lC;
    for (int dy = -1; dy <= 1; ++dy) {
        for (int dx = -1; dx <= 1; ++dx) {
            if (dx == 0 && dy == 0) continue;
            const half4 r = tile[(cy + dy) * 20 + (cx + dx)];
            const half3 c = (!alphaOverlay || r.a >= 0.98h) ? r.rgb : baseRgb;
            const half l = dot(c, lumaW);
            lMin = min(lMin, l);
            lMax = max(lMax, l);
        }
    }
    return lMax - lMin;
}

kernel void nds_vec2d_plan_kernel(
    texture2d<half, access::read>  inTex   [[texture(0)]],
    texture2d<uint, access::write> outPlan [[texture(1)]],
    constant NdsVec2DPlanParams&   p       [[buffer(0)]],
    uint2 gid  [[thread_position_in_grid]],
    uint2 lid  [[thread_position_in_threadgroup]],
    uint2 tgid [[threadgroup_position_in_grid]]) {
    // Each 16x16 threadgroup covers 8x8 DS texels -> flat 20x20 tile with +/-6 halo (max trace 5 + end cap 1).
    threadgroup half4 tile[400];
    const uint tid = lid.y * 16u + lid.x;
    const int2 baseDs = int2(tgid) * 8;
    const int2 dsMax = int2(255, 191);
    {
        const uint ty0 = tid / 20u;
        const uint tx0 = tid - ty0 * 20u;
        const int2 cp0 = clamp(baseDs + int2(int(tx0) - 6, int(ty0) - 6), int2(0), dsMax);
        tile[tid] = inTex.read(uint2(cp0));
    }
    if (tid < 144u) {
        const uint idx = tid + 256u;
        const uint ty1 = idx / 20u;
        const uint tx1 = idx - ty1 * 20u;
        const int2 cp1 = clamp(baseDs + int2(int(tx1) - 6, int(ty1) - 6), int2(0), dsMax);
        tile[idx] = inTex.read(uint2(cp1));
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (gid.x >= 512u || gid.y >= 384u) return;

    const bool alphaOverlay = (p.alphaOverlay != 0u);
    const bool softPixels = (p.softPixels != 0u);

    const int lx = int(lid.x >> 1u);
    const int ly = int(lid.y >> 1u);
    const int sx = ((lid.x & 1u) != 0u) ? 1 : -1;
    const int sy = ((lid.y & 1u) != 0u) ? 1 : -1;

    const int cx = lx + 6;
    const int cy = ly + 6;

    const half4 rawE = tile[cy * 20 + cx];
    const half4 rawH = tile[cy * 20 + (cx + sx)];
    const half4 rawV = tile[(cy + sy) * 20 + cx];
    const half4 rawD = tile[(cy + sy) * 20 + (cx + sx)];

    if (alphaOverlay && max(max(rawE.a, rawH.a), max(rawV.a, rawD.a)) < 0.98h) {
        outPlan.write(uint4(nds2d_is_semi_under_raw(rawE) ? 0xFFFEu : 0xFFFFu, 0u, 0u, 0u), gid);
        return;
    }

    const half4 E      = nds2d_classify_raw(rawE, alphaOverlay);
    const half4 pxH    = nds2d_classify_raw(rawH, alphaOverlay);
    const half4 pxV    = nds2d_classify_raw(rawV, alphaOverlay);
    const half4 pxDiag = nds2d_classify_raw(rawD, alphaOverlay);

    constexpr half eqTolSq = half((30.0f / 255.0f) * (30.0f / 255.0f));
    const bool eEqH = nds2d_rgba_dist_sq(E, pxH) < eqTolSq;
    const bool eEqV = nds2d_rgba_dist_sq(E, pxV) < eqTolSq;
    const bool vEqD = nds2d_rgba_dist_sq(pxV, pxDiag) < eqTolSq;
    const bool hEqD = nds2d_rgba_dist_sq(pxH, pxDiag) < eqTolSq;

    if (eEqH && eEqV && vEqD) {
        if (!alphaOverlay && softPixels) {
            const half3 lumaW = half3(0.2126h, 0.7152h, 0.0722h);
            const half3 rawO = tile[cy * 20 + (cx - sx)].rgb;
            const half3 rawT = tile[(cy - sy) * 20 + cx].rgb;
            const half lE = dot(E.rgb, lumaW);
            const half lH = dot(pxH.rgb, lumaW);
            const half lV = dot(pxV.rgb, lumaW);
            const half lO = dot(rawO, lumaW);
            const half lT = dot(rawT, lumaW);
            const half lMin = min(lE, min(min(lH, lV), min(lO, lT)));
            const half lMax = max(lE, max(max(lH, lV), max(lO, lT)));
            outPlan.write(uint4(((lMax - lMin) > 0.020h) ? 0x80u : 0u, 0u, 0u, 0u), gid);
            return;
        }
        if (alphaOverlay && softPixels) {
            outPlan.write(uint4((nds2d_tile_3x3_luma_range(tile, cx, cy, E.rgb, alphaOverlay) > 0.015h) ? 0x80u : 0u, 0u, 0u, 0u), gid);
            return;
        }
        outPlan.write(uint4(0u, 0u, 0u, 0u), gid);
        return;
    }

    if (softPixels && p.texFilterMode != 3u) {
        // Protect 1-pixel eye catchlights & dark pupils from diagonal/U-cap/L-curve rounding.
        const half3 lumaW = half3(0.2126h, 0.7152h, 0.0722h);
        const half lE0 = dot(E.rgb, lumaW);
        const half lH0 = dot(pxH.rgb, lumaW);
        const half lV0 = dot(pxV.rgb, lumaW);
        const half lO0 = dot(nds2d_classify_raw(tile[cy * 20 + (cx - sx)], alphaOverlay).rgb, lumaW);
        const half lT0 = dot(nds2d_classify_raw(tile[(cy - sy) * 20 + cx], alphaOverlay).rgb, lumaW);
        const half maxCard = max(max(lH0, lV0), max(lO0, lT0));
        const half minCard = min(min(lH0, lV0), min(lO0, lT0));
        const bool isCatchlight = (lE0 > maxCard + 0.14h) && (lE0 > 0.62h);
        const bool isPupil = (lE0 < minCard - 0.18h) && (lE0 < 0.25h) && (maxCard > 0.58h);
        if (isCatchlight || isPupil) {
            outPlan.write(uint4(0u, 0u, 0u, 0u), gid);
            return;
        }
        const NdsSpanEval vSpan = nds2d_eval_axis_span(tile, cx, cy, int2(sx, 0), int2(0, sy), E, pxH, alphaOverlay);
        const NdsSpanEval hSpan = nds2d_eval_axis_span(tile, cx, cy, int2(0, sy), int2(sx, 0), E, pxV, alphaOverlay);
        const bool vVis = vSpan.valid && vSpan.hasVisible;
        const bool hVis = hSpan.valid && hSpan.hasVisible;
        if (vVis || hVis) {
            bool pickVert = false;
            if (vVis && hVis) {
                if (vSpan.isSStep != hSpan.isSStep) {
                    pickVert = vSpan.isSStep;
                } else {
                    pickVert = (max(vSpan.s0, vSpan.s1) >= max(hSpan.s0, hSpan.s1));
                }
            } else {
                pickVert = vVis;
            }
            const NdsSpanEval win = pickVert ? vSpan : hSpan;
            const uint mode = pickVert ? 11u : 12u;
            const uint q0 = uint(clamp(int(rint((win.s0 + 0.25f) * 40.0f)), 0, 31));
            const uint q1 = uint(clamp(int(rint((win.s1 + 0.25f) * 40.0f)), 0, 31));
            const half4 nbCol = pickVert ? pxH : pxV;
            const half4 rawNb = pickVert ? rawH : rawV;
            const bool hasSemi = alphaOverlay && (E.a > 0.5h) && (nbCol.a < 0.5h) && nds2d_is_semi_under_raw(rawNb);
            outPlan.write(uint4(mode | (hasSemi ? 0x10u : 0u) | (q0 << 5u) | (q1 << 10u), 0u, 0u, 0u), gid);
            return;
        }
        if ((vSpan.valid && vSpan.isSStep && !vSpan.hasVisible) ||
            (hSpan.valid && hSpan.isSStep && !hSpan.hasVisible)) {
            if (eEqV || eEqH || (nds2d_rgba_dist_sq(E, pxDiag) < eqTolSq)) {
                outPlan.write(uint4(0u, 0u, 0u, 0u), gid);
                return;
            }
        }
    }

    if ((eEqH && vEqD) || (eEqV && hEqD)) {
        if (softPixels) {
            const uint nbSrc = (pxH.a < 0.5h) ? 0u : ((pxV.a < 0.5h) ? 1u : 2u);
            const half4 rawNb = (nbSrc == 0u) ? rawH : ((nbSrc == 1u) ? rawV : rawD);
            const bool hasSemi = alphaOverlay && (E.a > 0.5h) && nds2d_is_semi_under_raw(rawNb);
            const bool flatSkip = (nds2d_tile_3x3_luma_range(tile, cx, cy, E.rgb, alphaOverlay) <= 0.015h);
            outPlan.write(uint4(1u | (nbSrc << 4u) | (hasSemi ? 0x40u : 0u) | (flatSkip ? 0x80u : 0u), 0u, 0u, 0u), gid);
        } else {
            outPlan.write(uint4(0u, 0u, 0u, 0u), gid);
        }
        return;
    }

    const half4 pxO  = nds2d_classify_raw(tile[cy * 20 + (cx - sx)], alphaOverlay);
    const half4 pxT  = nds2d_classify_raw(tile[(cy - sy) * 20 + cx], alphaOverlay);
    const half4 pxC  = nds2d_classify_raw(tile[(cy - sy) * 20 + (cx + sx)], alphaOverlay);
    const half4 pxG  = nds2d_classify_raw(tile[(cy + sy) * 20 + (cx - sx)], alphaOverlay);
    const half4 pxF4 = nds2d_classify_raw(tile[cy * 20 + (cx + 2 * sx)], alphaOverlay);
    const half4 pxI4 = nds2d_classify_raw(tile[(cy + sy) * 20 + (cx + 2 * sx)], alphaOverlay);
    const half4 pxH5 = nds2d_classify_raw(tile[(cy + 2 * sy) * 20 + cx], alphaOverlay);
    const half4 pxI5 = nds2d_classify_raw(tile[(cy + 2 * sy) * 20 + (cx + sx)], alphaOverlay);

    if (softPixels && !eEqH && !eEqV) {
        const bool eEqDiag = nds2d_rgba_dist_sq(E, pxDiag) < eqTolSq;
        const bool hEqV = nds2d_rgba_dist_sq(pxH, pxV) < eqTolSq;
        if (eEqDiag && hEqV) {
            const uint cntE = uint(nds2d_rgba_dist_sq(pxO,  E) < eqTolSq) + uint(nds2d_rgba_dist_sq(pxT,  E) < eqTolSq) +
                              uint(nds2d_rgba_dist_sq(pxC,  E) < eqTolSq) + uint(nds2d_rgba_dist_sq(pxG,  E) < eqTolSq) +
                              uint(nds2d_rgba_dist_sq(pxF4, E) < eqTolSq) + uint(nds2d_rgba_dist_sq(pxI4, E) < eqTolSq) +
                              uint(nds2d_rgba_dist_sq(pxH5, E) < eqTolSq) + uint(nds2d_rgba_dist_sq(pxI5, E) < eqTolSq);
            const uint cntH = uint(nds2d_rgba_dist_sq(pxO,  pxH) < eqTolSq) + uint(nds2d_rgba_dist_sq(pxT,  pxH) < eqTolSq) +
                              uint(nds2d_rgba_dist_sq(pxC,  pxH) < eqTolSq) + uint(nds2d_rgba_dist_sq(pxG,  pxH) < eqTolSq) +
                              uint(nds2d_rgba_dist_sq(pxF4, pxH) < eqTolSq) + uint(nds2d_rgba_dist_sq(pxI4, pxH) < eqTolSq) +
                              uint(nds2d_rgba_dist_sq(pxH5, pxH) < eqTolSq) + uint(nds2d_rgba_dist_sq(pxI5, pxH) < eqTolSq);
            if (cntH < cntE) {
                uint blendSrc = 0u;
                half bColA = pxH.a;
                if (alphaOverlay && (E.a > 0.5h) && (pxH.a < 0.5h) && (pxV.a < 0.5h)) {
                    blendSrc = 2u;
                    bColA = 0.0h;
                } else if (alphaOverlay && (E.a < 0.5h) && (pxH.a > 0.5h) && (pxV.a > 0.5h)) {
                    blendSrc = (nds2d_ycbcr_dist_sq(pxH.rgb, pxDiag.rgb) <= nds2d_ycbcr_dist_sq(pxV.rgb, pxDiag.rgb)) ? 0u : 1u;
                    bColA = 1.0h;
                }
                const bool hasSemi = alphaOverlay && (E.a > 0.5h) && (bColA < 0.5h) && nds2d_is_semi_under_raw(rawH);
                outPlan.write(uint4(2u | (blendSrc << 4u) | (hasSemi ? 0x40u : 0u), 0u, 0u, 0u), gid);
                return;
            }
            if (cntE < cntH) {
                outPlan.write(uint4(0u, 0u, 0u, 0u), gid);
                return;
            }
        } else if (eEqDiag && !hEqV) {
            // 3-color outlined 45-degree diagonal ribbon (outline separating glyph interior from background).
            const bool hasSemiH = alphaOverlay && (E.a > 0.5h) && (pxH.a < 0.5h) && nds2d_is_semi_under_raw(rawH);
            const bool hasSemiV = alphaOverlay && (E.a > 0.5h) && (pxV.a < 0.5h) && nds2d_is_semi_under_raw(rawV);
            outPlan.write(uint4(10u | (hasSemiH ? 0x10u : 0u) | (hasSemiV ? 0x20u : 0u), 0u, 0u, 0u), gid);
            return;
        }
    }

    const half jg = nds2d_rgba_dist(pxH, pxT) + nds2d_rgba_dist(pxH, pxI4) +
                    nds2d_rgba_dist(pxV, pxO) + nds2d_rgba_dist(pxV, pxI5) +
                    4.0h * nds2d_rgba_dist(E, pxDiag);
    const half k  = nds2d_rgba_dist(E, pxC) + nds2d_rgba_dist(E, pxG) +
                    nds2d_rgba_dist(pxDiag, pxF4) + nds2d_rgba_dist(pxDiag, pxH5) +
                    4.0h * nds2d_rgba_dist(pxH, pxV);

    if (k >= jg) {
        if (softPixels) {
            const uint nbSrc = (pxH.a < 0.5h) ? 0u : ((pxV.a < 0.5h) ? 1u : 2u);
            const half4 rawNb = (nbSrc == 0u) ? rawH : ((nbSrc == 1u) ? rawV : rawD);
            const bool hasSemi = alphaOverlay && (E.a > 0.5h) && nds2d_is_semi_under_raw(rawNb);
            const bool flatSkip = (nds2d_tile_3x3_luma_range(tile, cx, cy, E.rgb, alphaOverlay) <= 0.015h);
            outPlan.write(uint4(1u | (nbSrc << 4u) | (hasSemi ? 0x40u : 0u) | (flatSkip ? 0x80u : 0u), 0u, 0u, 0u), gid);
        } else {
            outPlan.write(uint4(0u, 0u, 0u, 0u), gid);
        }
        return;
    }

    const bool dominant = (jg > 3.6h * k);
    const bool normalDoLine = dominant || (!eEqH && !eEqV &&
                                           !(nds2d_rgba_dist_sq(pxH, pxT) < eqTolSq && nds2d_rgba_dist_sq(pxH, pxC) < eqTolSq) &&
                                           !(nds2d_rgba_dist_sq(pxV, pxO) < eqTolSq && nds2d_rgba_dist_sq(pxV, pxG) < eqTolSq));
    const bool convexGlyphCorner = softPixels && !normalDoLine && !eEqH && !eEqV && hEqD && vEqD &&
                                   (nds2d_rgba_dist_sq(E, pxO) >= eqTolSq) &&
                                   (nds2d_rgba_dist_sq(E, pxT) >= eqTolSq);

    uint mode = 9u;
    if (!normalDoLine && !convexGlyphCorner) {
        mode = 3u;
    } else if (convexGlyphCorner) {
        mode = 4u;
    } else {
        const half distFG = nds2d_rgba_dist(pxH, pxG);
        const half distHC = nds2d_rgba_dist(pxV, pxC);
        const bool shallow = (2.2h * distFG <= distHC) && (nds2d_rgba_dist_sq(E, pxG) >= eqTolSq) && (nds2d_rgba_dist_sq(pxO, pxG) >= eqTolSq);
        const bool steep   = (2.2h * distHC <= distFG) && (nds2d_rgba_dist_sq(E, pxC) >= eqTolSq) && (nds2d_rgba_dist_sq(pxT, pxC) >= eqTolSq);
        if (shallow && !steep) mode = 5u;
        else if (steep && !shallow) mode = 6u;
        else if (shallow && steep) mode = 7u;
        else if (softPixels) {
            if ((nds2d_rgba_dist_sq(E, pxC) < eqTolSq) || (nds2d_rgba_dist_sq(E, pxG) < eqTolSq)) {
                mode = 9u;
            } else {
                mode = 8u;
            }
        }
        else mode = 9u;
    }

    uint blendSrc = 0u;
    half bColA = pxH.a;
    half4 rawNb = rawH;
    if (alphaOverlay && (E.a > 0.5h) && (pxH.a < 0.5h) && (pxV.a < 0.5h)) {
        blendSrc = 2u;
        bColA = 0.0h;
        rawNb = rawH;
    } else if (alphaOverlay && (E.a < 0.5h) && (pxH.a > 0.5h) && (pxV.a > 0.5h)) {
        blendSrc = (nds2d_ycbcr_dist_sq(pxH.rgb, pxDiag.rgb) <= nds2d_ycbcr_dist_sq(pxV.rgb, pxDiag.rgb)) ? 0u : 1u;
        bColA = 1.0h;
        rawNb = rawH;
    } else if (nds2d_rgba_dist_sq(E, pxH) <= nds2d_rgba_dist_sq(E, pxV)) {
        blendSrc = 0u;
        bColA = pxH.a;
        rawNb = rawH;
    } else {
        blendSrc = 1u;
        bColA = pxV.a;
        rawNb = rawV;
    }
    const bool hasSemi = alphaOverlay && (E.a > 0.5h) && (bColA < 0.5h) && nds2d_is_semi_under_raw(rawNb);
    outPlan.write(uint4(mode | (blendSrc << 4u) | (hasSemi ? 0x40u : 0u), 0u, 0u, 0u), gid);
}

static inline Nds2DReconResult sample_2d_xbrz_from_plan(
    texture2d<half, access::sample> tex,
    uint plan,
    int2 ip,
    float2 f,
    int sx,
    int sy,
    float2 dstSize,
    uint rotMode,
    bool alphaOverlay,
    bool softPixels) {
    constexpr int2 sz = int2(256, 192);
    Nds2DReconResult res;
    res.rgba = half4(0.0h);
    res.semiOverlay = half4(0.0h);
    res.hasSemiUnder = false;

    const uint mode = plan & 0x0Fu;
    const half4 E = nds2d_fetch_rgba_clamped(tex, ip, sz, alphaOverlay);
    if (mode == 0u) {
        res.rgba = E;
        return res;
    }

    const float2 effDst = (rotMode != 0u) ? dstSize.yx : dstSize;
    const float2 pxScale = max(effDst / float2(256.0f, 192.0f), float2(1.0f));
    const float qx = (sx > 0) ? f.x : (1.0f - f.x);
    const float qy = (sy > 0) ? f.y : (1.0f - f.y);
    const uint blendSrc = (plan >> 4u) & 0x03u;
    const bool hasSemiBit = (plan & 0x40u) != 0u;

    if (mode == 1u) {
        const float halfW = clamp(0.58f / max(min(pxScale.x, pxScale.y), 1.0f), 0.08f, 0.22f);
        const float wH = smoothstep(0.5f - halfW, 0.5f + halfW, qx - 0.5f);
        const float wV = smoothstep(0.5f - halfW, 0.5f + halfW, qy - 0.5f);
        if (wH <= 0.0f && wV <= 0.0f) {
            res.rgba = E;
            return res;
        }
        const half4 pxH = nds2d_fetch_rgba_clamped(tex, ip + int2(sx, 0), sz, alphaOverlay);
        const half4 pxV = nds2d_fetch_rgba_clamped(tex, ip + int2(0, sy), sz, alphaOverlay);
        const half4 pxD = nds2d_fetch_rgba_clamped(tex, ip + int2(sx, sy), sz, alphaOverlay);
        const half wwE = half((1.0f - wH) * (1.0f - wV));
        const half wwH = half(wH * (1.0f - wV));
        const half wwV = half((1.0f - wH) * wV);
        const half wwD = half(wH * wV);
        if (!alphaOverlay) {
            res.rgba = half4(clamp(E.rgb * wwE + pxH.rgb * wwH + pxV.rgb * wwV + pxD.rgb * wwD,
                                   half3(0.0h), half3(1.0h)), 1.0h);
            return res;
        }
        const half aE = wwE * E.a;
        const half aH = wwH * pxH.a;
        const half aV = wwV * pxV.a;
        const half aD = wwD * pxD.a;
        const half cov = clamp(aE + aH + aV + aD, 0.0h, 1.0h);
        if (cov <= 0.002h) {
            res.rgba = half4(0.0h);
            return res;
        }
        res.rgba = half4(clamp((E.rgb * aE + pxH.rgb * aH + pxV.rgb * aV + pxD.rgb * aD) / cov,
                               half3(0.0h), half3(1.0h)), cov);
        if (hasSemiBit && E.a > 0.5h && cov < 0.996h) {
            const int2 nbOff = (blendSrc == 0u) ? int2(sx, 0) : ((blendSrc == 1u) ? int2(0, sy) : int2(sx, sy));
            res.semiOverlay = nds2d_fetch_raw_clamped(tex, ip + nbOff, sz);
            res.hasSemiUnder = true;
        }
        return res;
    }

    if (mode == 10u) {
        const float ribAa = clamp(0.58f / min(pxScale.x, pxScale.y), 0.07f, 0.20f);
        const float dHV = qx - qy;
        if (dHV > 0.5f - ribAa) {
            const half4 pxH = nds2d_fetch_rgba_clamped(tex, ip + int2(sx, 0), sz, alphaOverlay);
            const float wH = smoothstep(0.5f - ribAa, 0.5f + ribAa, dHV);
            res.rgba = nds2d_mix_rgba_no_halo(E, pxH, half(wH));
            if (alphaOverlay && ((plan & 0x10u) != 0u) && E.a > 0.5h && pxH.a < 0.5h && wH > 0.004f) {
                res.semiOverlay = nds2d_fetch_raw_clamped(tex, ip + int2(sx, 0), sz);
                res.hasSemiUnder = true;
            }
            return res;
        }
        if (-dHV > 0.5f - ribAa) {
            const half4 pxV = nds2d_fetch_rgba_clamped(tex, ip + int2(0, sy), sz, alphaOverlay);
            const float wV = smoothstep(0.5f - ribAa, 0.5f + ribAa, -dHV);
            res.rgba = nds2d_mix_rgba_no_halo(E, pxV, half(wV));
            if (alphaOverlay && ((plan & 0x20u) != 0u) && E.a > 0.5h && pxV.a < 0.5h && wV > 0.004f) {
                res.semiOverlay = nds2d_fetch_raw_clamped(tex, ip + int2(0, sy), sz);
                res.hasSemiUnder = true;
            }
            return res;
        }
        res.rgba = E;
        return res;
    }

    if (mode == 11u || mode == 12u) {
        const bool isVert = (mode == 11u);
        const float s0 = float((plan >> 5u) & 0x1Fu) * 0.025f - 0.25f;
        const float s1 = float((plan >> 10u) & 0x1Fu) * 0.025f - 0.25f;
        const float t = ((isVert ? qy : qx) - 0.5f) * 2.0f;
        const float cut = mix(s0, s1, t);
        const float slope = 2.0f * (s1 - s0);
        const float edgeAa = clamp(0.56f / min(pxScale.x, pxScale.y), 0.07f, 0.20f) * sqrt(1.0f + slope * slope);
        const float coord = isVert ? qx : qy;
        const float thresh = 1.0f - cut;
        if (coord <= thresh - edgeAa) {
            res.rgba = E;
            return res;
        }
        const float edge = smoothstep(thresh - edgeAa, thresh + edgeAa, coord);
        const int2 nbOff = isVert ? int2(sx, 0) : int2(0, sy);
        const half4 nbCol = nds2d_fetch_rgba_clamped(tex, ip + nbOff, sz, alphaOverlay);
        res.rgba = nds2d_mix_rgba_no_halo(E, nbCol, half(edge));
        if (alphaOverlay && ((plan & 0x10u) != 0u) && E.a > 0.5h && nbCol.a < 0.5h && edge > 0.004f) {
            res.semiOverlay = nds2d_fetch_raw_clamped(tex, ip + nbOff, sz);
            res.hasSemiUnder = true;
        }
        return res;
    }

    const float aa = softPixels
                         ? clamp(0.66f / min(pxScale.x, pxScale.y), 0.08f, 0.22f)
                         : clamp(0.85f / min(pxScale.x, pxScale.y), 0.06f, 0.30f);
    float edge = 0.0f;
    if (mode == 2u) {
        const float diffQ = qx - qy;
        edge = smoothstep(1.42f - aa * 0.85f, 1.42f + aa * 0.85f,
                          qx + qy + 0.08f * diffQ * diffQ);
    } else if (mode == 3u) {
        edge = smoothstep(1.66f - aa, 1.66f + aa, qx + qy) * (softPixels ? 0.58f : 0.45f);
    } else if (mode == 4u) {
        const float2 dc = max(float2(qx, qy) - float2(0.5f), float2(0.0f));
        edge = smoothstep(0.50f - aa * 0.72f, 0.50f + aa * 0.72f, length(dc));
    } else if (mode == 5u) {
        const float slopeAa = softPixels ? (aa * 0.85f) : aa;
        edge = smoothstep(1.30f - slopeAa, 1.30f + slopeAa, 0.5f * qx + qy);
    } else if (mode == 6u) {
        const float slopeAa = softPixels ? (aa * 0.85f) : aa;
        edge = smoothstep(1.30f - slopeAa, 1.30f + slopeAa, qx + 0.5f * qy);
    } else if (mode == 7u) {
        const float slopeAa = softPixels ? (aa * 0.85f) : aa;
        edge = max(smoothstep(1.30f - slopeAa, 1.30f + slopeAa, 0.5f * qx + qy),
                   smoothstep(1.30f - slopeAa, 1.30f + slopeAa, qx + 0.5f * qy));
    } else if (mode == 8u) {
        const float2 dc = max(float2(qx, qy) - float2(0.5f), float2(0.0f));
        edge = smoothstep(0.50f - aa * 0.78f, 0.50f + aa * 0.78f, length(dc));
    } else {
        edge = smoothstep(1.50f - aa, 1.50f + aa, qx + qy);
    }

    const half4 blendCol =
        (blendSrc == 2u) ? half4(0.0h)
                         : nds2d_fetch_rgba_clamped(tex, ip + ((blendSrc == 0u) ? int2(sx, 0) : int2(0, sy)), sz, alphaOverlay);
    res.rgba = nds2d_mix_rgba_no_halo(E, blendCol, half(edge));
    if (alphaOverlay && hasSemiBit && E.a > 0.5h && blendCol.a < 0.5h && edge > 0.004f) {
        const int2 nbOff = (blendSrc == 1u) ? int2(0, sy) : int2(sx, 0);
        res.semiOverlay = nds2d_fetch_raw_clamped(tex, ip + nbOff, sz);
        res.hasSemiUnder = true;
    }
    return res;
}

fragment half4 nds_present_vector2d_plan_fragment(
    NdsPresentOut in [[stage_in]],
    texture2d<half, access::sample> tex     [[texture(0)]],
    texture2d<uint, access::read>   planTex [[texture(1)]],
    constant NdsPresentUniforms& u          [[buffer(0)]]) {
    const float2 tc = in.uv * float2(256.0f, 192.0f);
    const int2 ip = clamp(int2(floor(tc)), int2(0), int2(255, 191));
    const float2 f = fract(tc);
    const int sx = (f.x >= 0.5f) ? 1 : -1;
    const int sy = (f.y >= 0.5f) ? 1 : -1;
    const uint2 qid = uint2(uint(ip.x * 2 + (sx > 0 ? 1 : 0)), uint(ip.y * 2 + (sy > 0 ? 1 : 0)));
    const uint plan = planTex.read(qid).r;
    const bool softPixels = (u.postFilter >= 6u);
    half3 rgb = sample_2d_xbrz_from_plan(
        tex, plan, ip, f, sx, sy, u.dstPixelSize, u.rotMode, false, softPixels).rgba.rgb;
    const bool skipRemake = (plan == 0u) || (((plan & 0x0Fu) == 1u) && ((plan & 0x80u) != 0u));
    if (softPixels && !skipRemake) {
        const half hdStrength = ((plan & 0x0Fu) <= 1u) ? 1.0h : 0.88h;
        rgb = nds2d_remake_enhance(tex, ip, f, int2(256, 192), rgb, hdStrength, u.texFilterMode);
    }
    return half4(rgb, 1.0h);
}

fragment half4 nds_present_direct3d_base_vec2d_plan_fragment(
    NdsPresentOut in [[stage_in]],
    texture2d<half, access::sample> tex3d        [[texture(0)]],
    texture2d<half, access::sample> underTex     [[texture(1)]],
    texture2d<uint, access::read>   underPlanTex [[texture(2)]],
    constant NdsPresentUniforms& u               [[buffer(0)]],
    constant NdsDirectLine3D* lines              [[buffer(1)]]) {
    constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);

    const uint dsY = min(uint(in.uv.y * 192.0f), 191u);
    const NdsDirectLine3D ln = lines[dsY];
    const half4 under = underTex.sample(sNear, in.uv);

    bool needUnder = true;
    bool blendUnder = false;
    half3 r3Saved = half3(0.0h);
    uint a3Saved = 0u;
    half3 rgb = half3(0.0h);

    if ((ln.flags & 1u) != 0u) {
        const uint uFlags = uint(under.a * 255.0h + 0.5h);
        const bool dstBlend3D = ((uFlags & 1u) != 0u) && ((ln.flags & 32u) == 0u);
        const bool winPassBG0 = (uFlags & 2u) != 0u;
        const bool winEffBG0  = (uFlags & 4u) != 0u;

        const float hofsShift = (ln.hofs < 256)
                                    ? (float(ln.hofs) * (1.0f / 256.0f))
                                    : (float(int(ln.hofs) - 512) * (1.0f / 256.0f));
        const float u3d = in.uv.x + hofsShift;
        if (winPassBG0 && u3d >= 0.0f && u3d < 1.0f) {
            const half4 c3d = sample_direct_3d(
                tex3d, float2(u3d, in.uv.y), 1u, u.srcTexSize, u.sharpness);
            const uint a3 = uint(c3d.a * 255.0h + 0.5h);
            if (a3 != 0u || ((ln.flags & 64u) != 0u)) {
                half3 r3 = c3d.rgb;
                if (dstBlend3D && a3 < 255u) {
                    blendUnder = true;
                    r3Saved = r3;
                    a3Saved = a3;
                } else {
                    if (!dstBlend3D && winEffBG0 && ln.evy != 0u) {
                        const half evy = half(min(uint(ln.evy), 16u)) * (1.0h / 16.0h);
                        if ((ln.flags & 2u) != 0u) {
                            r3 = r3 + (half3(1.0h) - r3) * evy;
                        } else if ((ln.flags & 4u) != 0u) {
                            r3 = r3 - r3 * evy;
                        }
                    }
                    rgb = r3;
                    needUnder = false;
                }
            }
        }
    }

    if (needUnder) {
        const float2 tc = in.uv * float2(256.0f, 192.0f);
        const int2 ip = clamp(int2(floor(tc)), int2(0), int2(255, 191));
        const float2 f = fract(tc);
        const int sx = (f.x >= 0.5f) ? 1 : -1;
        const int sy = (f.y >= 0.5f) ? 1 : -1;
        const uint2 qid = uint2(uint(ip.x * 2 + (sx > 0 ? 1 : 0)), uint(ip.y * 2 + (sy > 0 ? 1 : 0)));
        const uint plan = underPlanTex.read(qid).r;
        half3 underRgb = sample_2d_xbrz_from_plan(
            underTex, plan, ip, f, sx, sy, u.dstPixelSize, u.rotMode, false, u.postFilter >= 6u).rgba.rgb;
        const bool skipRemake = (plan == 0u) || (((plan & 0x0Fu) == 1u) && ((plan & 0x80u) != 0u));
        if (u.postFilter >= 6u && (!blendUnder || a3Saved < 192u) && !skipRemake) {
            const half bgStrength = ((plan & 0x0Fu) <= 1u) ? 0.82h : 0.66h;
            underRgb = nds2d_remake_enhance(underTex, ip, f, int2(256, 192), underRgb, bgStrength, u.texFilterMode);
        }
        if (blendUnder) {
            const half wSrc = half(a3Saved + 1u) * (1.0h / 256.0h);
            const half wDst = half(255u - a3Saved) * (1.0h / 256.0h);
            rgb = clamp(r3Saved * wSrc + underRgb * wDst, half3(0.0h), half3(1.0h));
        } else {
            rgb = underRgb;
        }
    }
    return half4(rgb, 1.0h);
}

// Fused PostEnhance (Subpixel Edge-Directed AA + Quarter-Res Bilateral Shadow/MXAO)
// executed directly inside Direct3D Compose4 at display pixel resolution (zero postColorTex_!).
struct NdsFusedPostEnhanceParams {
    uint  fbWidth;
    uint  fbHeight;
    uint  shWidth;
    uint  shHeight;
    uint  useWBuffer;
    uint  shadowMode;
    uint  aaPreset;
    float clearDepth;
};

static inline half fused_sh_luma(half3 rgb) {
    return dot(rgb, half3(0.2126h, 0.7152h, 0.0722h));
}

static inline half fused_aa_safe_luma(half4 c, half fallbackLuma) {
    return (c.a >= 0.5h) ? fused_sh_luma(c.rgb) : fallbackLuma;
}

static inline half fused_aa_safe_metric(half4 c, half3 w, half fallbackVal) {
    return (c.a >= 0.5h) ? dot(c.rgb, w) : fallbackVal;
}

static inline half fused_aa_chroma_diff(half4 a, half4 b) {
    if (a.a < 0.5h || b.a < 0.5h) return 0.0h;
    const half3 d = abs(a.rgb - b.rgb);
    const half lumaD = abs(fused_sh_luma(a.rgb) - fused_sh_luma(b.rgb));
    const half maxC = max(d.r, max(d.g, d.b));
    return max(lumaD, maxC * 0.72h);
}

static inline float fused_sh_linear_depth(float d, uint useWBuffer) {
    if (useWBuffer != 0u) {
        return max(d * 512.0f, 0.001f);
    }
    return 1.0f / max(1.0005f - d, 0.0005f);
}

static inline bool fused_sh_is_sky_depth(float d, float clearDepth) {
    return (d >= clearDepth - 1e-4f) || (d >= 0.9992f);
}

static inline half3 apply_fused_post_enhance(
    half4 cM,
    float2 uv3d,
    float2 effDstSize,
    texture2d<half,  access::sample> inColor,
    texture2d<float, access::read>   inDepth,
    texture2d<half,  access::sample> inShadowDepth,
    constant NdsFusedPostEnhanceParams& p) {
    constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);
    constexpr sampler sLin(coord::normalized, address::clamp_to_edge, filter::linear);
    const float2 invStep = 1.0f / max(effDstSize, float2(1.0f));
    half3 rgb = cM.rgb;

    if (p.aaPreset > 0u && cM.a >= 0.5h) {
        const bool isUltra = (p.aaPreset >= 3u);
        const half lM = fused_sh_luma(rgb);
        const half4 cN = inColor.sample(sLin, uv3d + float2(0.0f, -invStep.y));
        const half4 cS = inColor.sample(sLin, uv3d + float2(0.0f,  invStep.y));
        const half4 cW = inColor.sample(sLin, uv3d + float2(-invStep.x, 0.0f));
        const half4 cE = inColor.sample(sLin, uv3d + float2( invStep.x, 0.0f));

        const half lN = fused_aa_safe_luma(cN, lM);
        const half lS = fused_aa_safe_luma(cS, lM);
        const half lW = fused_aa_safe_luma(cW, lM);
        const half lE = fused_aa_safe_luma(cE, lM);

        const half lMin = min(lM, min(min(lN, lS), min(lW, lE)));
        const half lMax = max(lM, max(max(lN, lS), max(lW, lE)));
        const half lRange = lMax - lMin;

        half cRange = lRange;
        if (isUltra) {
            const half cdN = fused_aa_chroma_diff(cN, cM);
            const half cdS = fused_aa_chroma_diff(cS, cM);
            const half cdW = fused_aa_chroma_diff(cW, cM);
            const half cdE = fused_aa_chroma_diff(cE, cM);
            cRange = max(lRange, max(max(cdN, cdS), max(cdW, cdE)));
        }

        const half edgeMin = isUltra ? 0.022h : ((p.aaPreset >= 2u) ? 0.050h : 0.068h);
        const half edgeRel = isUltra ? 0.060h : ((p.aaPreset >= 2u) ? 0.125h : 0.16h);

        if (cRange >= max(edgeMin, lMax * edgeRel)) {
            half3 metricW = half3(0.2126h, 0.7152h, 0.0722h);
            half mM = lM, mN = lN, mS = lS, mW = lW, mE = lE, mRange = lRange;
            if (isUltra && lRange < cRange * 0.80h) {
                const half3 dN = (cN.a >= 0.5h) ? abs(cN.rgb - rgb) : half3(0.0h);
                const half3 dS = (cS.a >= 0.5h) ? abs(cS.rgb - rgb) : half3(0.0h);
                const half3 dW = (cW.a >= 0.5h) ? abs(cW.rgb - rgb) : half3(0.0h);
                const half3 dE = (cE.a >= 0.5h) ? abs(cE.rgb - rgb) : half3(0.0h);
                const half3 dMax = max(max(dN, dS), max(dW, dE));
                metricW = (dMax.r >= dMax.g && dMax.r >= dMax.b)
                              ? half3(1.0h, 0.0h, 0.0h)
                              : ((dMax.g >= dMax.b) ? half3(0.0h, 1.0h, 0.0h) : half3(0.0h, 0.0h, 1.0h));
                mM = dot(rgb, metricW);
                mN = fused_aa_safe_metric(cN, metricW, mM);
                mS = fused_aa_safe_metric(cS, metricW, mM);
                mW = fused_aa_safe_metric(cW, metricW, mM);
                mE = fused_aa_safe_metric(cE, metricW, mM);
                mRange = max(mM, max(max(mN, mS), max(mW, mE))) - min(mM, min(min(mN, mS), min(mW, mE)));
            }

            const half mNW = fused_aa_safe_metric(inColor.sample(sLin, uv3d + float2(-invStep.x, -invStep.y)), metricW, mM);
            const half mNE = fused_aa_safe_metric(inColor.sample(sLin, uv3d + float2( invStep.x, -invStep.y)), metricW, mM);
            const half mSW = fused_aa_safe_metric(inColor.sample(sLin, uv3d + float2(-invStep.x,  invStep.y)), metricW, mM);
            const half mSE = fused_aa_safe_metric(inColor.sample(sLin, uv3d + float2( invStep.x,  invStep.y)), metricW, mM);

            const half mNS = mN + mS;
            const half mWE = mW + mE;
            const half edgeH = abs(-2.0h * mW + (mNW + mSW)) + 2.0h * abs(-2.0h * mM + mNS) + abs(-2.0h * mE + (mNE + mSE));
            const half edgeV = abs(-2.0h * mN + (mNW + mNE)) + 2.0h * abs(-2.0h * mM + mWE) + abs(-2.0h * mS + (mSW + mSE));
            const bool isHoriz = (edgeH >= edgeV);

            const half m1 = isHoriz ? mN : mW;
            const half m2 = isHoriz ? mS : mE;
            const half g1 = abs(m1 - mM);
            const half g2 = abs(m2 - mM);
            const bool is1Steeper = (g1 >= g2);
            const half gradScaled = 0.25h * max(g1, g2);

            float stepLen = isHoriz ? invStep.y : invStep.x;
            half mLocalAvg;
            if (is1Steeper) {
                stepLen = -stepLen;
                mLocalAvg = 0.5h * (m1 + mM);
            } else {
                mLocalAvg = 0.5h * (m2 + mM);
            }

            float2 curUv = uv3d;
            if (isHoriz) curUv.y += stepLen * 0.5f;
            else         curUv.x += stepLen * 0.5f;

            const float2 tang = isHoriz ? float2(invStep.x, 0.0f) : float2(0.0f, invStep.y);
            float2 uv1 = curUv - tang;
            float2 uv2 = curUv + tang;

            half mEnd1 = fused_aa_safe_metric(inColor.sample(sLin, uv1), metricW, mLocalAvg) - mLocalAvg;
            half mEnd2 = fused_aa_safe_metric(inColor.sample(sLin, uv2), metricW, mLocalAvg) - mLocalAvg;
            bool done1 = abs(mEnd1) >= gradScaled;
            bool done2 = abs(mEnd2) >= gradScaled;

            constexpr float kUltraStrides[8] = { 1.0f, 1.5f, 2.0f, 2.5f, 3.5f, 4.5f, 6.0f, 8.0f };
            const uint maxIter = isUltra ? 8u : ((p.aaPreset >= 2u) ? 3u : 2u);
            for (uint it = 0u; it < maxIter && (!done1 || !done2); ++it) {
                const float stride = isUltra ? kUltraStrides[it] : ((it == 0u) ? 1.5f : ((it == 1u) ? 2.5f : 4.0f));
                if (!done1) {
                    uv1 -= tang * stride;
                    mEnd1 = fused_aa_safe_metric(inColor.sample(sLin, uv1), metricW, mLocalAvg) - mLocalAvg;
                    done1 = abs(mEnd1) >= gradScaled;
                }
                if (!done2) {
                    uv2 += tang * stride;
                    mEnd2 = fused_aa_safe_metric(inColor.sample(sLin, uv2), metricW, mLocalAvg) - mLocalAvg;
                    done2 = abs(mEnd2) >= gradScaled;
                }
            }

            const float dist1 = isHoriz ? (uv3d.x - uv1.x) : (uv3d.y - uv1.y);
            const float dist2 = isHoriz ? (uv2.x - uv3d.x) : (uv2.y - uv3d.y);
            const bool isDir1 = (dist1 < dist2);
            const float distFinal = min(dist1, dist2);
            const float edgeSpan = max(dist1 + dist2, 1e-6f);
            const bool isCenterSmaller = (mM < mLocalAvg);
            const bool correctVar = ((isDir1 ? mEnd1 : mEnd2) < 0.0h) != isCenterSmaller;
            float edgeOff = correctVar ? max(0.0f, 0.5f - distFinal / edgeSpan) : 0.0f;

            const half mAvg = (2.0h * (mNS + mWE) + (mNW + mNE + mSW + mSE)) * (1.0h / 12.0h);
            const half subTmp = clamp(abs(mAvg - mM) / max(mRange, 1e-4h), 0.0h, 1.0h);
            const half subSmooth = (-2.0h * subTmp + 3.0h) * subTmp * subTmp;
            const float subCap = isUltra ? 0.72f : ((p.aaPreset >= 2u) ? 0.55f : 0.38f);
            const float subOff = float(subSmooth * subSmooth) * subCap;
            const float finalOff = max(edgeOff, subOff);

            if (finalOff > 0.01f) {
                float2 sampleUv = uv3d;
                if (isHoriz) sampleUv.y += finalOff * stepLen;
                else         sampleUv.x += finalOff * stepLen;
                const half4 blended = inColor.sample(sLin, sampleUv);
                if (blended.a >= 0.95h) {
                    rgb = blended.rgb;
                }
                if (isUltra && min(edgeH, edgeV) > max(edgeH, edgeV) * 0.45h && finalOff > 0.05f) {
                    const half o1 = isHoriz ? mW : mN;
                    const half o2 = isHoriz ? mE : mS;
                    const float oStep = (abs(o1 - mM) >= abs(o2 - mM))
                                            ? -(isHoriz ? invStep.x : invStep.y)
                                            :  (isHoriz ? invStep.x : invStep.y);
                    float2 orthoUv = uv3d;
                    if (isHoriz) orthoUv.x += finalOff * 0.35f * oStep;
                    else         orthoUv.y += finalOff * 0.35f * oStep;
                    const half4 orthoBlended = inColor.sample(sLin, orthoUv);
                    if (orthoBlended.a >= 0.95h) {
                        rgb = mix(rgb, orthoBlended.rgb, 0.28h);
                    }
                }
            }
        }
    }

    if ((p.shadowMode & 3u) > 0u) {
        const float2 shSize = float2(float(max(p.shWidth, 1u)), float(max(p.shHeight, 1u)));
        const int2 shMax = int2(int(max(p.shWidth, 1u)) - 1, int(max(p.shHeight, 1u)) - 1);
        const float2 shCoord = uv3d * shSize - 0.5f;
        const int2 s0 = clamp(int2(floor(shCoord)), int2(0), shMax);
        const float2 shGatherUv = (float2(s0) + 1.0f) / shSize;
        const half4 gV = inShadowDepth.gather(sNear, shGatherUv, int2(0), component::x);
        const half vMin = min(min(gV.w, gV.z), min(gV.x, gV.y));
        if (vMin < 0.996h) {
            const half4 gZ = inShadowDepth.gather(sNear, shGatherUv, int2(0), component::y);
            const half vMax = max(max(gV.w, gV.z), max(gV.x, gV.y));
            const half zMin = min(min(gZ.w, gZ.z), min(gZ.x, gZ.y));
            const half zMax = max(max(gZ.w, gZ.z), max(gZ.x, gZ.y));
            const float2 fr = saturate(shCoord - float2(s0));
            const uint themeId = (p.shadowMode >> 3u) & 7u;
            half3 deepShadow;
            if ((p.shadowMode & 4u) != 0u) {
                switch (themeId) {
                    case 1u: deepShadow = rgb * half3(0.46h, 0.50h, 0.62h); break; // Racing & Arcade
                    case 2u: deepShadow = rgb * half3(0.52h, 0.56h, 0.66h); break; // Cozy & Pastel
                    case 4u: deepShadow = rgb * half3(0.42h, 0.45h, 0.58h); break; // RPG & Dark Worlds
                    default: deepShadow = rgb * half3(0.54h, 0.58h, 0.68h); break; // 3D Adventure & Action
                }
            } else {
                half3 base;
                switch (themeId) {
                    case 1u: base = half3(0.20h, 0.23h, 0.33h); break;
                    case 2u: base = half3(0.14h, 0.17h, 0.28h); break;
                    case 4u: base = half3(0.18h, 0.20h, 0.30h); break;
                    default: base = half3(0.18h, 0.21h, 0.32h); break;
                }
                deepShadow = rgb * (rgb * 0.22h + base);
            }
            const bool flatAo = (zMin > 0.0h) && ((vMax - vMin) <= 0.06h || float(zMax) <= float(zMin) * 1.18f);
            const bool tinySkyAo = (zMin <= 0.0h) && ((vMax - vMin) <= 0.04h);
            if (flatAo || tinySkyAo) {
                const half vis = half(saturate(mix(
                    mix(float(gV.w), float(gV.z), fr.x),
                    mix(float(gV.x), float(gV.y), fr.x),
                    fr.y)));
                rgb = clamp(mix(deepShadow, rgb, vis), half3(0.0h), half3(1.0h));
            } else {
                const uint2 fbMax = uint2(max(p.fbWidth, 1u) - 1u, max(p.fbHeight, 1u) - 1u);
                const uint2 dp = min(uint2(max(uv3d, float2(0.0f)) * float2(float(p.fbWidth), float(p.fbHeight))), fbMax);
                const float dC = inDepth.read(dp).r;
                if (!fused_sh_is_sky_depth(dC, p.clearDepth)) {
                    const float zC = fused_sh_linear_depth(dC, p.useWBuffer);
                    const half vis4[4] = { gV.w, gV.z, gV.x, gV.y };
                    const half z4[4]   = { gZ.w, gZ.z, gZ.x, gZ.y };
                    const float bw[4] = {
                        (1.0f - fr.x) * (1.0f - fr.y), fr.x * (1.0f - fr.y),
                        (1.0f - fr.x) * fr.y,          fr.x * fr.y
                    };

                    float shAcc = 0.0f;
                    float wAcc = 0.0f;
                    const float invTol = 1.0f / (0.050f * zC + 1e-4f);
                    for (int i = 0; i < 4; ++i) {
                        const float zs = float(z4[i]);
                        const float dx = abs(zs - zC) * invTol;
                        const float dw = (zs > 0.0f) ? (1.0f / (1.0f + dx + 0.5f * dx * dx)) : 0.01f;
                        const float w = bw[i] * dw + 1e-4f;
                        shAcc += float(vis4[i]) * w;
                        wAcc += w;
                    }
                    const half vis = half(saturate(shAcc / max(wAcc, 1e-5f)));
                    rgb = clamp(mix(deepShadow, rgb, vis), half3(0.0h), half3(1.0h));
                }
            }
        }
    }

    return clamp(rgb, half3(0.0h), half3(1.0h));
}

fragment half4 nds_present_direct3d_base_vec2d_plan_enh_fragment(
    NdsPresentOut in [[stage_in]],
    texture2d<half,  access::sample> tex3d        [[texture(0)]],
    texture2d<half,  access::sample> underTex     [[texture(1)]],
    texture2d<uint,  access::read>   underPlanTex [[texture(2)]],
    texture2d<float, access::read>   inDepth      [[texture(3)]],
    texture2d<half,  access::sample> inShadow     [[texture(4)]],
    constant NdsPresentUniforms& u                [[buffer(0)]],
    constant NdsDirectLine3D* lines               [[buffer(1)]],
    constant NdsFusedPostEnhanceParams& enh       [[buffer(2)]]) {
    constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);

    const uint dsY = min(uint(in.uv.y * 192.0f), 191u);
    const NdsDirectLine3D ln = lines[dsY];
    const half4 under = underTex.sample(sNear, in.uv);

    bool needUnder = true;
    bool blendUnder = false;
    half3 r3Saved = half3(0.0h);
    uint a3Saved = 0u;
    half3 rgb = half3(0.0h);

    if ((ln.flags & 1u) != 0u) {
        const uint uFlags = uint(under.a * 255.0h + 0.5h);
        const bool dstBlend3D = ((uFlags & 1u) != 0u) && ((ln.flags & 32u) == 0u);
        const bool winPassBG0 = (uFlags & 2u) != 0u;
        const bool winEffBG0  = (uFlags & 4u) != 0u;

        const float hofsShift = (ln.hofs < 256)
                                    ? (float(ln.hofs) * (1.0f / 256.0f))
                                    : (float(int(ln.hofs) - 512) * (1.0f / 256.0f));
        const float u3d = in.uv.x + hofsShift;
        if (winPassBG0 && u3d >= 0.0f && u3d < 1.0f) {
            const float2 uv3d = float2(u3d, in.uv.y);
            const half4 c3d = sample_direct_3d(tex3d, uv3d, 1u, u.srcTexSize, u.sharpness);
            const uint a3 = uint(c3d.a * 255.0h + 0.5h);
            if (a3 != 0u || ((ln.flags & 64u) != 0u)) {
                half3 r3 = (c3d.a >= 0.05h)
                               ? apply_fused_post_enhance(
                                     c3d, uv3d,
                                     (u.rotMode != 0u) ? u.dstPixelSize.yx : u.dstPixelSize,
                                     tex3d, inDepth, inShadow, enh)
                               : c3d.rgb;
                if (dstBlend3D && a3 < 255u) {
                    blendUnder = true;
                    r3Saved = r3;
                    a3Saved = a3;
                } else {
                    if (!dstBlend3D && winEffBG0 && ln.evy != 0u) {
                        const half evy = half(min(uint(ln.evy), 16u)) * (1.0h / 16.0h);
                        if ((ln.flags & 2u) != 0u) {
                            r3 = r3 + (half3(1.0h) - r3) * evy;
                        } else if ((ln.flags & 4u) != 0u) {
                            r3 = r3 - r3 * evy;
                        }
                    }
                    rgb = r3;
                    needUnder = false;
                }
            }
        }
    }

    if (needUnder) {
        const float2 tc = in.uv * float2(256.0f, 192.0f);
        const int2 ip = clamp(int2(floor(tc)), int2(0), int2(255, 191));
        const float2 f = fract(tc);
        const int sx = (f.x >= 0.5f) ? 1 : -1;
        const int sy = (f.y >= 0.5f) ? 1 : -1;
        const uint2 qid = uint2(uint(ip.x * 2 + (sx > 0 ? 1 : 0)), uint(ip.y * 2 + (sy > 0 ? 1 : 0)));
        const uint plan = underPlanTex.read(qid).r;
        half3 underRgb = sample_2d_xbrz_from_plan(
            underTex, plan, ip, f, sx, sy, u.dstPixelSize, u.rotMode, false, u.postFilter >= 6u).rgba.rgb;
        const bool skipRemake = (plan == 0u) || (((plan & 0x0Fu) == 1u) && ((plan & 0x80u) != 0u));
        if (u.postFilter >= 6u && (!blendUnder || a3Saved < 192u) && !skipRemake) {
            const half bgStrength = ((plan & 0x0Fu) <= 1u) ? 0.82h : 0.66h;
            underRgb = nds2d_remake_enhance(underTex, ip, f, int2(256, 192), underRgb, bgStrength, u.texFilterMode);
        }
        if (blendUnder) {
            const half wSrc = half(a3Saved + 1u) * (1.0h / 256.0h);
            const half wDst = half(255u - a3Saved) * (1.0h / 256.0h);
            rgb = clamp(r3Saved * wSrc + underRgb * wDst, half3(0.0h), half3(1.0h));
        } else {
            rgb = underRgb;
        }
    }
    return half4(rgb, 1.0h);
}

fragment half4 nds_present_direct3d_over_vec2d_plan_fragment(
    NdsPresentOut in [[stage_in]],
    half4 dstCol [[color(0)]],
    texture2d<half, access::sample> overTex     [[texture(0)]],
    texture2d<uint, access::read>   overPlanTex [[texture(1)]],
    constant NdsPresentUniforms& u              [[buffer(0)]],
    constant NdsDirectLine3D* lines             [[buffer(1)]]) {
    constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);

    const uint dsY = min(uint(in.uv.y * 192.0f), 191u);
    const NdsDirectLine3D ln = lines[dsY];
    half3 rgb = dstCol.rgb;

    const float2 tc = in.uv * float2(256.0f, 192.0f);
    const int2 ip = clamp(int2(floor(tc)), int2(0), int2(255, 191));
    const float2 f = fract(tc);
    const int sx = (f.x >= 0.5f) ? 1 : -1;
    const int sy = (f.y >= 0.5f) ? 1 : -1;
    const uint2 qid = uint2(uint(ip.x * 2 + (sx > 0 ? 1 : 0)), uint(ip.y * 2 + (sy > 0 ? 1 : 0)));
    const uint plan = overPlanTex.read(qid).r;

    if (plan == 0xFFFEu) {
        const half4 over = overTex.sample(sNear, in.uv);
        const uint overA = uint(over.a * 255.0h + 0.5h);
        if (overA >= 1u && overA <= 16u) {
            const half evb = half(overA) * (1.0h / 16.0h);
            rgb = clamp(over.rgb + rgb * evb, half3(0.0h), half3(1.0h));
        }
    } else if (plan != 0xFFFFu) {
        Nds2DReconResult overRec = sample_2d_xbrz_from_plan(
            overTex, plan, ip, f, sx, sy, u.dstPixelSize, u.rotMode, true, u.postFilter >= 6u);
        const bool skipRemake = (plan == 0u) || (((plan & 0x0Fu) == 1u) && ((plan & 0x80u) != 0u));
        if (u.postFilter >= 6u && u.texFilterMode != 3u && overRec.rgba.a > 0.05h && !skipRemake) {
            overRec.rgba = nds2d_remake_enhance_overlay(overTex, ip, f, int2(256, 192), overRec.rgba, u.texFilterMode);
        }
        if (overRec.rgba.a >= 0.996h) {
            rgb = overRec.rgba.rgb;
        } else {
            const half4 over = overTex.sample(sNear, in.uv);
            const uint overA = uint(over.a * 255.0h + 0.5h);
            if (overA >= 1u && overA <= 16u) {
                const half evb = half(overA) * (1.0h / 16.0h);
                rgb = clamp(over.rgb + rgb * evb, half3(0.0h), half3(1.0h));
            } else if (overRec.hasSemiUnder) {
                const uint nbA = uint(overRec.semiOverlay.a * 255.0h + 0.5h);
                const half evb = half(nbA) * (1.0h / 16.0h);
                rgb = clamp(overRec.semiOverlay.rgb + rgb * evb, half3(0.0h), half3(1.0h));
            }
            if (overRec.rgba.a > 0.004h) {
                rgb = mix(rgb, overRec.rgba.rgb, overRec.rgba.a);
            }
        }
    }

    if (u.isRgb555Input != 2u && ln.masterFactor != 0u) {
        const half mf = half(min(uint(ln.masterFactor), 16u)) * (1.0h / 16.0h);
        if ((ln.flags & 8u) != 0u) {
            rgb = rgb + (half3(1.0h) - rgb) * mf;
        } else if ((ln.flags & 16u) != 0u) {
            rgb = rgb - rgb * mf;
        }
    }
    return half4(rgb, 1.0h);
}

// GPU-Direct DISPCAPCNT SrcA==1 (3D-only) copy: preserves exact 3D alpha so a subsequent
// VRAM BG (BGType_AffineExt_Direct) tests alpha != 0 identically to CPU _RenderLine_DispCapture.
fragment half4 nds_capture_3d_copy_fragment(
    NdsPresentOut in [[stage_in]],
    texture2d<half, access::sample> tex3d [[texture(0)]]) {
    constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);
    return tex3d.sample(sNear, in.uv);
}

// GPU-Direct DISPCAPCNT SrcB-only (CaptureSrc==1) and SrcA+SrcB blend (CaptureSrc==2/3)
// Exact match with DeSmuME GPUEngineA::_RenderLine_DispCapture_BlendFunc (EVA/EVB 0..16).
struct NdsCaptureBlendUniforms {
    uint mode;           // 1 = SrcB (VRAM) only, 2 = SrcA + SrcB blend
    uint srcAIs3DOnly;   // 0 = Display (engine[0] 2D+3D pre-MasterBright), 1 = raw tex3d
    uint srcBIsNative16; // 0 = GPU high-res RGBA8 vramTex, 1 = 256x192 R16Uint native VRAM, 2 = blank
    uint eva;            // 0..16
    uint evb;            // 0..16
    uint pad0;
    uint pad1;
    uint pad2;
};

static inline half4 unpack_nds_vram5551(ushort p) {
    const half r = half(float((p >> 0u) & 0x1Fu) * (1.0f / 31.0f));
    const half g = half(float((p >> 5u) & 0x1Fu) * (1.0f / 31.0f));
    const half b = half(float((p >> 10u) & 0x1Fu) * (1.0f / 31.0f));
    const half a = ((p & 0x8000u) != 0u) ? 1.0h : 0.0h;
    return half4(r, g, b, a);
}

fragment half4 nds_capture_blend_fragment(
    NdsPresentOut in [[stage_in]],
    texture2d<half,   access::sample> tex3d        [[texture(0)]],
    texture2d<half,   access::sample> underTex     [[texture(1)]],
    texture2d<half,   access::sample> overTex      [[texture(2)]],
    texture2d<half,   access::sample> srcBGpuTex   [[texture(3)]],
    texture2d<ushort, access::read>   srcBNatTex   [[texture(4)]],
    constant NdsPresentUniforms&      u            [[buffer(0)]],
    constant NdsDirectLine3D*         lines        [[buffer(1)]],
    constant NdsCaptureBlendUniforms& cb           [[buffer(2)]]) {
    constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);

    half4 colB = half4(0.0h);
    if (cb.srcBIsNative16 == 0u) {
        colB = srcBGpuTex.sample(sNear, in.uv);
    } else if (cb.srcBIsNative16 == 1u) {
        const uint nx = min(uint(in.uv.x * 256.0f), 255u);
        const uint ny = min(uint(in.uv.y * 192.0f), 191u);
        colB = unpack_nds_vram5551(srcBNatTex.read(uint2(nx, ny)).r);
    }

    if (cb.mode == 1u) {
        return colB;
    }

    half4 colA;
    if (cb.srcAIs3DOnly != 0u) {
        colA = tex3d.sample(sNear, in.uv);
    } else {
        colA = half4(compose_direct_3d_rgb(in.uv, tex3d, underTex, overTex, u, lines, false), 1.0h);
    }

    half3 acc = half3(0.0h);
    half outA = 0.0h;
    if (colA.a > 0.002h) {
        acc += colA.rgb * half(min(cb.eva, 16u)) * (1.0h / 16.0h);
        outA = 1.0h;
    }
    if (colB.a > 0.002h) {
        acc += colB.rgb * half(min(cb.evb, 16u)) * (1.0h / 16.0h);
        outA = 1.0h;
    }
    return half4(clamp(acc, half3(0.0h), half3(1.0h)), outA);
}

// Ultra-light 256x192 (49,152 px = 96 KiB) reduction from private GPU VRAM capture texture
// to native DS RGBA5551 so MMU.ARM9_LCD stays exact for capture-to-texture, CPU reads, and savestates.
kernel void nds_vram_reduce_5551(
    texture2d<half, access::read> src       [[texture(0)]],
    device ushort*                outNative [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= 256u || gid.y >= 192u) return;
    const uint sw = max(src.get_width(), 1u);
    const uint sh = max(src.get_height(), 1u);
    const uint sx = min((gid.x * sw) / 256u, sw - 1u);
    const uint sy = min((gid.y * sh) / 192u, sh - 1u);
    const half4 c = src.read(uint2(sx, sy));
    const uint4 q = uint4(clamp(c, half4(0.0h), half4(1.0h)) * 255.0h + 0.5h);
    const ushort r5 = ushort(q.r >> 3u);
    const ushort g5 = ushort(q.g >> 3u);
    const ushort b5 = ushort(q.b >> 3u);
    const ushort a1 = (q.a > 0u) ? 0x8000u : 0x0000u;
    outNative[gid.y * 256u + gid.x] = a1 | (b5 << 10u) | (g5 << 5u) | r5;
}

// ============================================================================
// MetalFX Frame Interpolation — Optical Flow + Copy / Scene-Cut Fallback
// (Proven Apple Silicon 1/4-res hierarchical block matcher feeding
//  MTL4FXFrameInterpolator / MTLFXFrameInterpolator on iOS 26+)
// ============================================================================

struct NdsFGMatchParams {
    uint2 cur_size;
    uint2 block_grid;
    uint2 pred_grid;
    uint  pred_stride;
    uint  pad0;
};

struct NdsFGCopyOut {
    float4 pos [[position]];
    float2 uv;
};

vertex NdsFGCopyOut nds_fg_copy_vertex(uint vid [[vertex_id]],
                                       constant float4& rectNdc [[buffer(0)]]) {
    constexpr float2 kCorners[6] = {
        float2(0.0f, 0.0f), float2(1.0f, 0.0f), float2(0.0f, 1.0f),
        float2(1.0f, 0.0f), float2(1.0f, 1.0f), float2(0.0f, 1.0f),
    };
    const float2 c = kCorners[vid % 6u];
    NdsFGCopyOut o;
    o.pos = float4(rectNdc.x + c.x * rectNdc.z,
                   rectNdc.y + (1.0f - c.y) * rectNdc.w,
                   0.0f, 1.0f);
    o.uv = c;
    return o;
}

fragment half4 nds_fg_copy_fragment(
    NdsFGCopyOut in [[stage_in]],
    texture2d<half, access::sample> primary_tex [[texture(0)]]) {
    constexpr sampler pt(coord::normalized, address::clamp_to_edge, filter::nearest);
    return primary_tex.sample(pt, in.uv);
}

fragment half4 nds_fg_copy_cut_fragment(
    NdsFGCopyOut in [[stage_in]],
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
kernel void nds_fg_luma_pyramid(
    texture2d<half, access::sample> src [[texture(0)]],
    texture2d<half, access::write> dst4 [[texture(1)]],
    texture2d<half, access::write> dst16 [[texture(2)]],
    texture2d<half, access::write> dst_half [[texture(3)]],
    uint2 gid [[thread_position_in_grid]],
    uint2 tid [[thread_position_in_threadgroup]]) {
    threadgroup half sh[16][16];
    constexpr sampler lin(coord::pixel, address::clamp_to_edge, filter::linear);
    const uint qw = dst4.get_width();
    const uint qh = dst4.get_height();
    const uint2 cg = min(gid, uint2(max(qw, 1u) - 1u, max(qh, 1u) - 1u));
    const float2 base = float2(cg * 4u);
    const half4 s00 = src.sample(lin, base + float2(1.0f, 1.0f));
    const half4 s10 = src.sample(lin, base + float2(3.0f, 1.0f));
    const half4 s01 = src.sample(lin, base + float2(1.0f, 3.0f));
    const half4 s11 = src.sample(lin, base + float2(3.0f, 3.0f));
    const uint hw = dst_half.get_width();
    const uint hh = dst_half.get_height();
    const uint2 hbase = gid * 2u;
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
kernel void nds_fg_block_match_coarse(
    texture2d<half, access::read> cur [[texture(0)]],
    texture2d<half, access::read> prev [[texture(1)]],
    constant NdsFGMatchParams& p [[buffer(0)]],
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
kernel void nds_fg_block_match_fine(
    texture2d<half, access::read> cur [[texture(0)]],
    texture2d<half, access::read> prev [[texture(1)]],
    constant NdsFGMatchParams& p [[buffer(0)]],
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
    // 256 prev.read() calls, and 4,096 SAD ops on every static 8x8 block (menus/HUD/bottom DS screen).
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
    uint key = (as_type<uint>(sad) & ~0x3FFu) | (t.y << 5u) | t.x;
    key = simd_min(key);
    if (sl == 0u) sg_best[sg] = key;

    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (sg == 0u) {
        const uint k2 = simd_min(sl < sg_count ? sg_best[sl] : 0xFFFFFFFFu);
        if (sl == 0u) {
            const int dx = int(k2 & 31u) - 4;
            const int dy = int((k2 >> 5u) & 31u) - 4;
            float best = as_type<float>(k2 & ~0x3FFu);
            int2 vec = pred_off + int2(dx, dy);
            if (zsad <= best * 1.04f + 0.08f) {
                vec = int2(0);
                best = zsad;
            }
            out_mv[b.y * p.block_grid.x + b.x] = float2(vec);
            if ((best * (1.0f / 64.0f)) > 0.16f) {
                atomic_fetch_add_explicit(cut_blocks, 1u, memory_order_relaxed);
            }
        }
    }
}

// Bilinearly writes block motion vectors to 1/4-res RG16Float motionTexture and sets scene_cut flag.
kernel void nds_fg_upsample_mv(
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
    // Zero motion on static texels (HUD/menus/static bottom DS screen) before fetching 4 fine_mv entries.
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
