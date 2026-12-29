// Copyright 2026 RewindBox
// Licensed under GPL-2.0-or-later.
//
// Direct GLideN64 Combiner AST -> Native Apple Metal 3.0 Fragment Shader Compiler.
// Generates clean MSL 3.0 with two entry points per combiner:
//   - n64_fs_color: pure float4 color output (preserves Apple Silicon TBDR Early-Z / HSR)
//   - n64_fs_depth: float4 color + [[depth(any)]] output (for G_ZS_PRIM / depth-render / RE2 ZLUT)

#import "metal_CombinerProgram.h"
#import "metal_ContextImpl.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>
#include <sstream>

#include <Config.h>
#include <Debugger.h>
#include <DisplayWindow.h>
#include <FrameBuffer.h>
#include <GBI.h>
#include <GraphicsDrawer.h>
#include <Graphics/Context.h>
#include <RSP.h>
#include <Textures.h>
#include <VI.h>
#include <gDP.h>
#include <gSP.h>

namespace MupenMetal {

namespace {

static const char* kMslColorInput[] = {
    "combined_color.rgb",
    "readtex0.rgb",
    "readtex1.rgb",
    "u.primColor.rgb",
    "vec_color.rgb",
    "u.envColor.rgb",
    "u.centerColor.rgb",
    "u.scaleColor.rgb",
    "float3(combined_color.a)",
    "float3(readtex0.a)",
    "float3(readtex1.a)",
    "float3(u.primColor.a)",
    "float3(vec_color.a)",
    "float3(u.envColor.a)",
    "float3(lod_frac)",
    "float3(u.scalars0.x)",
    "float3(0.5f + 0.5f * snoise(in.position.xy, u))",
    "float3(u.scalars0.y)",
    "float3(u.scalars0.z)",
    "float3(1.0f)",
    "float3(0.0f)",
    "float3(0.5f)"
};

static const char* kMslAlphaInput[] = {
    "combined_color.a",
    "readtex0.a",
    "readtex1.a",
    "u.primColor.a",
    "vec_color.a",
    "u.envColor.a",
    "u.centerColor.a",
    "u.scaleColor.a",
    "combined_color.a",
    "readtex0.a",
    "readtex1.a",
    "u.primColor.a",
    "vec_color.a",
    "u.envColor.a",
    "lod_frac",
    "u.scalars0.x",
    "(0.5f + 0.5f * snoise(in.position.xy, u))",
    "u.scalars0.y",
    "u.scalars0.z",
    "1.0f",
    "0.0f",
    "0.5f"
};

static inline u32 correctFirstStageParam(u32 p) {
    if (p == G_GCI_TEXEL1) return G_GCI_TEXEL0;
    if (p == G_GCI_TEXEL1_ALPHA) return G_GCI_TEXEL0_ALPHA;
    return p;
}

static inline void correctFirstStageParams(CombinerStage& stage) {
    for (u32 i = 0; i < stage.numOps; ++i) {
        stage.op[i].param1 = correctFirstStageParam(stage.op[i].param1);
        stage.op[i].param2 = correctFirstStageParam(stage.op[i].param2);
        stage.op[i].param3 = correctFirstStageParam(stage.op[i].param3);
    }
}

static inline void correctFirstStageParams2Cyc(CombinerStage& stage) {
    for (u32 i = 0; i < stage.numOps; ++i) {
        if (stage.op[i].param1 == G_GCI_COMBINED) stage.op[i].param1 = G_GCI_HALF;
        if (stage.op[i].param2 == G_GCI_COMBINED) stage.op[i].param2 = G_GCI_HALF;
        if (stage.op[i].param3 == G_GCI_COMBINED) stage.op[i].param3 = G_GCI_HALF;
    }
}

static inline u32 correctSecondStageParam(u32 p) {
    switch (p) {
        case G_GCI_TEXEL0: return G_GCI_TEXEL1;
        case G_GCI_TEXEL1: return G_GCI_TEXEL0;
        case G_GCI_TEXEL0_ALPHA: return G_GCI_TEXEL1_ALPHA;
        case G_GCI_TEXEL1_ALPHA: return G_GCI_TEXEL0_ALPHA;
        default: return p;
    }
}

static inline void correctSecondStageParams(CombinerStage& stage) {
    for (u32 i = 0; i < stage.numOps; ++i) {
        stage.op[i].param1 = correctSecondStageParam(stage.op[i].param1);
        stage.op[i].param2 = correctSecondStageParam(stage.op[i].param2);
        stage.op[i].param3 = correctSecondStageParam(stage.op[i].param3);
    }
}

static uint32_t compileStageMSL(const CombinerStage& stage, const char** inputs, std::stringstream& ss) {
    bool bracketOpen = false;
    uint32_t mask = 0;
    auto safeIn = [&](u32 idx) -> const char* {
        if (idx < 22u) {
            mask |= (1u << idx);
            return inputs[idx];
        }
        return inputs[G_GCI_ZERO];
    };
    for (u32 i = 0; i < stage.numOps; ++i) {
        switch (stage.op[i].op) {
            case LOAD:
                ss << "(" << safeIn(stage.op[i].param1) << " ";
                bracketOpen = true;
                break;
            case SUB:
                if (bracketOpen) {
                    ss << "- " << safeIn(stage.op[i].param1) << ")";
                    bracketOpen = false;
                } else {
                    ss << "- " << safeIn(stage.op[i].param1);
                }
                break;
            case ADD:
                if (bracketOpen) {
                    ss << "+ " << safeIn(stage.op[i].param1) << ")";
                    bracketOpen = false;
                } else {
                    ss << "+ " << safeIn(stage.op[i].param1);
                }
                break;
            case MUL:
                if (bracketOpen) {
                    ss << ") * " << safeIn(stage.op[i].param1);
                    bracketOpen = false;
                } else {
                    ss << " * " << safeIn(stage.op[i].param1);
                }
                break;
            case INTER:
                ss << "mix(" << safeIn(stage.op[0].param2) << ", "
                   << safeIn(stage.op[0].param1) << ", "
                   << safeIn(stage.op[0].param3) << ")";
                break;
        }
    }
    if (bracketOpen) ss << ")";
    ss << ";\n";
    return mask;
}

static bool combinedColorC(const gDPCombine& c, u32 cycleType) {
    return cycleType == G_CYC_2CYCLE && c.mRGB1 == G_CCMUX_COMBINED;
}

static bool combinedAlphaC(const gDPCombine& c, u32 cycleType) {
    return cycleType == G_CYC_2CYCLE && c.mA1 == G_ACMUX_COMBINED;
}

static bool combinedColorABD(const gDPCombine& c, u32 cycleType) {
    if (cycleType != G_CYC_2CYCLE) return false;
    if (c.aRGB1 == G_CCMUX_COMBINED) return true;
    if (c.saRGB1 == G_CCMUX_COMBINED || c.sbRGB1 == G_CCMUX_COMBINED)
        return c.mRGB1 != G_CCMUX_0;
    return false;
}

static bool combinedAlphaABD(const gDPCombine& c, u32 cycleType) {
    if (cycleType != G_CYC_2CYCLE) return false;
    if (c.aA1 == G_ACMUX_COMBINED) return true;
    if (c.saA1 == G_ACMUX_COMBINED || c.sbA1 == G_ACMUX_COMBINED)
        return c.mA1 != G_ACMUX_0;
    return false;
}

// Inline MSL header defining N64CombinerFSIn + N64FragmentUniforms (exact match to metal_Uniforms.h)
static const char* kMslFragmentHeader = R"MSL(
#include <metal_stdlib>
using namespace metal;

struct N64CombinerFSIn {
    float4 position          [[position]];
    float4 shadeColor        [[user(loc0)]];
    float4 shadeColorNoPersp [[user(loc1), center_no_perspective]];
    float2 texCoord          [[user(loc2)]];
    float2 lodTexCoord       [[user(loc3)]];
    float  numLights         [[user(loc4)]];
    float  zCoord            [[user(loc5), center_no_perspective]];
};

struct alignas(16) N64FragmentUniforms {
    float4 fogColor;
    float4 centerColor;
    float4 scaleColor;
    float4 blendColor;
    float4 envColor;
    float4 primColor;
    float4 scalars0;
    float4 scalars1;
    float4 scales0;
    float4 raster0;
    float4 texCoordBounds;
    float4 texInvSize;
    float4 texInvBaseSize;
    float4 shiftScale;
    float4 texOffset;
    float4 hdRatio;
    float4 fastClampMinUV;
    float4 fastClampMaxUV;
    float4 texWrap;
    float4 texInvWrap;
    float4 texClamp;
    float4 texWrapEn;
    float4 texClampEn;
    float4 texMirrorEn;
    float4 texSize;
    float4 cacheOffset;
    int4   blendMux1;
    int4   blendMux2;
    int4   convertParams;
    int4   ctrl0;
    int4   ctrl1;
    int4   ctrl2;
    int4   ctrl3;
    int4   ctrl4;
    int4   ctrl5;
    int4   ctrl6;
    int4   ctrl7;
    float4 extraFrag;
    float4 lightDirection[8];
    float4 lightColor[8];
};

struct N64DepthFragOut {
    float4 color [[color(0)]];
    float  depth [[depth(any)]];
};

static inline float4 wrap4(float4 x, float lo, float hi) {
    float span = hi - lo;
    return x - span * floor((x - lo) * (1.0f / span));
}
static inline float3 wrap3(float3 x, float lo, float hi) {
    float span = hi - lo;
    return x - span * floor((x - lo) * (1.0f / span));
}
static inline float wrap1(float x, float lo, float hi) {
    float span = hi - lo;
    return x - span * floor((x - lo) * (1.0f / span));
}

static inline float4 stvec(int pos) {
    float fp = float(pos);
    return step(fp, float4(0.5f, 1.5f, 2.5f, 3.5f)) - step(fp, float4(-0.5f, 0.5f, 1.5f, 2.5f));
}

static inline float snoise(float2 fragXY, constant N64FragmentUniforms& u) {
    float2 coord = floor(fragXY / max(u.scales0.xy, float2(0.0001f)));
    float3 p3 = float3(u.scalars1.y, coord);
    p3 = fract(p3 * 0.1031f);
    p3 += dot(p3, p3.zyx + 31.32f);
    return fract((p3.x + p3.y) * p3.z);
}

static inline float3 snoiseRGB(float2 fragXY, constant N64FragmentUniforms& u, float mult) {
    float2 coord = floor(mult * (fragXY / max(u.scales0.xy, float2(0.0001f))));
    float3 p3 = float3(u.scalars1.y, coord);
    p3 = fract(p3 * float3(0.1031f, 0.1030f, 0.0973f));
    p3 += dot(p3, p3.yxz + 33.33f);
    return fract((p3.xxy + p3.yxx) * p3.zyx);
}

static inline float snoiseA(float2 fragXY, constant N64FragmentUniforms& u, float mult) {
    float2 coord = floor(mult * (fragXY / max(u.scales0.xy, float2(0.0001f))));
    float3 p3 = float3(u.scalars1.y, coord);
    p3 = fract(p3 * 0.1031f);
    p3 += dot(p3, p3.zyx + 31.32f);
    return fract((p3.x + p3.y) * p3.z);
}

static inline float2 clampWrapMirror(float2 vTexCoord, float2 vWrap, float2 vInvWrap,
                                     float2 vClamp, float2 vWrapEn, float2 vClampEn, float2 vMirrorEn) {
    float2 texCoord = vTexCoord;
    if (vClampEn.x + vClampEn.y > 0.0f) {
        texCoord = mix(texCoord, clamp(texCoord, float2(0.0f), vClamp), vClampEn);
    }
    if (vMirrorEn.x + vMirrorEn.y > 0.0f) {
        float2 halfInv = vInvWrap * 0.5f;
        float2 mod2 = texCoord - (2.0f * vWrap) * floor((texCoord + float2(0.002f)) * halfInv);
        float2 needMirror = step(vWrap, mod2);
        float2 invBase = -texCoord - float2(1.0f);
        float2 invCoord = invBase - vWrap * floor((invBase + float2(0.002f)) * vInvWrap);
        texCoord = mix(texCoord, invCoord, vMirrorEn * needMirror);
    }
    if (vWrapEn.x + vWrapEn.y > 0.0f) {
        float2 wrapped = texCoord - vWrap * floor((texCoord + float2(0.002f)) * vInvWrap);
        texCoord = mix(texCoord, wrapped, vWrapEn);
    }
    return texCoord;
}

static inline float2 wrap2D(float2 tc, float2 size, float2 invSize) {
    float divs = floor((tc.x + 0.002f) * invSize.x);
    float divt = floor((tc.y + divs + 0.002f) * invSize.y);
    return float2(tc.x - divs * size.x, tc.y + divs - divt * size.y);
}

static inline float4 safeReadTex(texture2d<float> tex, float2 coord) {
    int2 sz = int2(tex.get_width(), tex.get_height());
    int2 c = clamp(int2(coord), int2(0), max(sz - int2(1), int2(0)));
    return tex.read(uint2(c), 0);
}

static inline float4 safeReadTexMS(texture2d_ms<float> tex, float2 coord, int samples) {
    int2 sz = int2(tex.get_width(), tex.get_height());
    int2 c = clamp(int2(coord), int2(0), max(sz - int2(1), int2(0)));
    uint n = min(uint(max(samples, 1)), tex.get_num_samples());
    float4 acc = float4(0.0f);
    for (uint i = 0; i < n; ++i) acc += tex.read(uint2(c), i);
    return acc / float(n);
}

static inline void computeTileCoords(float2 mTexCoord,
                                     float2 shiftScale, float2 texOffset, float2 hdRatio,
                                     float2 bilOff, float2 texWrap, float2 texInvWrap,
                                     float2 texClamp, float2 wrapEn, float2 clampEn,
                                     float2 mirrorEn, float2 texSize, float2 texInvSize,
                                     float2 cacheOff, bool needNeighbors,
                                     thread float2 tcData[5]) {
    float2 tileCoord = mTexCoord * shiftScale - texOffset;
    tileCoord -= 2048.0f * floor((tileCoord + 1024.0f) * 0.00048828125f);
    tileCoord = (tileCoord + bilOff) * hdRatio - bilOff;
    float2 intPart = floor(tileCoord);
    float2 tc00 = clampWrapMirror(intPart, texWrap, texInvWrap, texClamp, wrapEn, clampEn, mirrorEn);
    tcData[0] = wrap2D(tc00, texSize, texInvSize) + cacheOff;
    if (needNeighbors) {
        float2 tc11 = clampWrapMirror(intPart + float2(1.0f), texWrap, texInvWrap, texClamp, wrapEn, clampEn, mirrorEn);
        tcData[3] = wrap2D(tc11, texSize, texInvSize) + cacheOff;
        tcData[1] = float2(tcData[0].x, tcData[3].y);
        tcData[2] = float2(tcData[3].x, tcData[0].y);
        tcData[4] = tileCoord - intPart;
    } else {
        tcData[1] = tcData[0];
        tcData[2] = tcData[0];
        tcData[3] = tcData[0];
        tcData[4] = float2(0.0f);
    }
}

static inline float4 filterTile(texture2d<float> tex, thread float2 tcData[5],
                                int filterMode, bool is3Point, bool halosRemoval,
                                int enableAlphaTest, int fbMono, int fbFixedAlpha,
                                float2 fragXY) {
    float4 c;
    if (fbMono == 3) {
        c = safeReadTex(tex, fragXY);
    } else if (filterMode == 0) {
        c = safeReadTex(tex, tcData[0]);
    } else {
        float4 c00 = safeReadTex(tex, tcData[0]);
        float4 c01 = safeReadTex(tex, tcData[1]);
        float4 c10 = safeReadTex(tex, tcData[2]);
        float4 c11 = safeReadTex(tex, tcData[3]);
        if (halosRemoval && enableAlphaTest == 1) {
            c00.rgb *= c00.a; c01.rgb *= c01.a;
            c10.rgb *= c10.a; c11.rgb *= c11.a;
        }
        if (is3Point) {
            float br = step(1.0f, tcData[4].x + tcData[4].y);
            float4 c0 = c00 + tcData[4].x * (c10 - c00) + tcData[4].y * (c01 - c00);
            float4 c1 = c11 + (1.0f - tcData[4].x) * (c01 - c11) + (1.0f - tcData[4].y) * (c10 - c11);
            c = c0 + br * (c1 - c0);
        } else {
            float4 c0 = c00 + tcData[4].x * (c10 - c00);
            float4 c1 = c01 + tcData[4].x * (c11 - c01);
            c = c0 + tcData[4].y * (c1 - c0);
        }
        if (halosRemoval && enableAlphaTest == 1 && c.a > 0.0001f) {
            c.rgb /= c.a;
        }
    }
    if (fbMono == 1) {
        c = float4(c.r);
    } else if (fbMono == 2) {
        c.rgb = float3(dot(float3(0.2126f, 0.7152f, 0.0722f), c.rgb));
    } else if (fbMono == 3) {
        c.rgb = float3(dot(float3(0.2126f, 0.7152f, 0.0722f), c.rgb));
        c.a = 0.0f;
    }
    if (fbFixedAlpha == 1) c.a = 0.825f;
    return c;
}

static inline float4 yuvConvert(float4 name, int fmt, int4 k) {
    int4 ic = int4(name * 255.0f);
    if (fmt == 1) ic.rg -= 128;
    int4 out;
    out.r = ic.b + (k.x * ic.g + 128) / 256;
    out.g = ic.b + (k.y * ic.r + k.z * ic.g + 128) / 256;
    out.b = ic.b + (k.w * ic.r + 128) / 256;
    out.a = ic.b;
    return float4(out) / 255.0f;
}

static inline float4 readMipAtlas(texture2d<float> tex, thread float2 tcData[5], int tile, bool is3Point) {
    float4 w0 = 255.0f * safeReadTex(tex, float2(0.0f, 0.0f));
    float4 wt = 255.0f * safeReadTex(tex, float2(float(tile), 0.0f));
    float h0 = floor(w0.a / 16.0f), l0 = w0.a - 16.0f * h0;
    float ht = floor(wt.a / 16.0f), lt = wt.a - 16.0f * ht;
    float2 lodScale = float2(pow(2.0f, h0 - ht), pow(2.0f, l0 - lt));
    int offset = int(wt.r) + int(wt.g) * 256;
    int width = int(wt.b);
    auto fetchOne = [&](float2 tc) -> float4 {
        int2 ic = int2(tc * lodScale);
        int off = offset + width * ic.y + ic.x;
        int Y = off / 256;
        return safeReadTex(tex, float2(float(off - 256 * Y), float(Y)));
    };
    float4 c00 = fetchOne(tcData[0]);
    float4 c01 = fetchOne(tcData[1]);
    float4 c10 = fetchOne(tcData[2]);
    float4 c11 = fetchOne(tcData[3]);
    if (is3Point) {
        float br = step(1.0f, tcData[4].x + tcData[4].y);
        float4 c0 = c00 + tcData[4].x * (c10 - c00) + tcData[4].y * (c01 - c00);
        float4 c1 = c11 + (1.0f - tcData[4].x) * (c01 - c11) + (1.0f - tcData[4].y) * (c10 - c11);
        return c0 + br * (c1 - c0);
    }
    float4 c0 = c00 + tcData[4].x * (c10 - c00);
    float4 c1 = c01 + tcData[4].x * (c11 - c01);
    return c0 + tcData[4].y * (c1 - c0);
}

static inline float3 calcLight(float fLights, float3 inCol, constant N64FragmentUniforms& u) {
    int nLights = clamp(int(floor(fLights + 0.5f)), 0, 7);
    if (nLights == 0) return inCol;
    float3 outCol = u.lightColor[nLights].rgb;
    for (int i = 0; i < nLights; ++i) {
        float intensity = max(dot(inCol, u.lightDirection[i].xyz), 0.0f);
        outCol += intensity * u.lightColor[i].rgb;
    }
    return clamp(outCol, 0.0f, 1.0f);
}
)MSL";

} // namespace

MetalCombinerProgram::MetalCombinerProgram(MetalContextImpl* ctx,
                                           const CombinerKey& key,
                                           uint32_t shaderId,
                                           id<MTLFunction> fragFunc,
                                           MetalVertexKind vertexKind,
                                           uint32_t inputMask,
                                           bool fastTex,
                                           bool writesDepth)
    : m_ctx(ctx)
    , m_key(key)
    , m_inputMask(inputMask)
    , m_fastTex(fastTex) {
    m_shaderId = shaderId;
    m_fragFunc = fragFunc;
    m_vertexKind = vertexKind;
    m_isSpecial = false;
    m_writesDepth = writesDepth;
    std::memset(&m_vUniforms, 0, sizeof(m_vUniforms));
    std::memset(&m_fUniforms, 0, sizeof(m_fUniforms));
}

MetalCombinerProgram::~MetalCombinerProgram() {
    if (m_ctx) {
        m_ctx->unregisterShaderEntry(m_shaderId);
    }
    m_fragFunc = nil;
}

bool MetalCombinerProgram::usesTexture() const {
    return usesTile(0) || usesTile(1);
}

bool MetalCombinerProgram::usesTile(u32 _t) const {
    if (_t == 0) {
        return (m_inputMask & ((1u << G_GCI_TEXEL0) | (1u << G_GCI_TEXEL0_ALPHA))) != 0;
    }
    return (m_inputMask & ((1u << G_GCI_TEXEL1) | (1u << G_GCI_TEXEL1_ALPHA))) != 0;
}

bool MetalCombinerProgram::usesShade() const {
    return (m_inputMask & ((1u << G_GCI_SHADE) | (1u << G_GCI_SHADE_ALPHA))) != 0;
}

bool MetalCombinerProgram::usesLOD() const {
    return (m_inputMask & (1u << G_GCI_LOD_FRACTION)) != 0;
}

bool MetalCombinerProgram::usesHwLighting() const {
    return (m_inputMask & (1u << G_GCI_HW_LIGHT)) != 0;
}

void MetalCombinerProgram::activate() {
    if (m_ctx) {
        m_ctx->setActiveCombiner(this);
    }
}

void MetalCombinerProgram::update(bool _force) {
    (void)_force;
    DisplayWindow& wnd = dwnd();
    GraphicsDrawer& drawer = wnd.getDrawer();
    TextureCache& cache = textureCache();

    // --- Vertex Uniforms ---
    const bool isOrtho = (gSP.matrix.projection[3][2] == -1.0f);
    float adjTransX = 0.0f, adjTransY = 0.0f;
    float adjScaleX = 1.0f, adjScaleY = 1.0f;
    if (wnd.isAdjustScreen() && (gDP.colorImage.width > VI.width * 98 / 100)) {
        if (isOrtho) {
            adjScaleY = 1.0f / wnd.getAdjustScale();
            adjTransY = static_cast<float>(gDP.colorImage.width) * 3.0f / 4.0f * (1.0f - adjScaleY) * 0.5f;
        } else {
            adjScaleX = wnd.getAdjustScale();
            adjTransX = static_cast<float>(gDP.colorImage.width) * (1.0f - adjScaleX) * 0.5f;
        }
    }
    m_vUniforms.vTransScale = simd_make_float4(gSP.viewport.vtrans[0], gSP.viewport.vtrans[1],
                                               gSP.viewport.vscale[0], -gSP.viewport.vscale[1]);
    m_vUniforms.adjustTransScale = simd_make_float4(adjTransX, adjTransY, adjScaleX, adjScaleY);

    int fogUsage = 0;
    if (!RSP.LLE) {
        fogUsage = ((gSP.geometryMode & G_FOG) != 0) ? 1 : 0;
        if (GBI.getMicrocodeType() == F3DAM) {
            const s16 fm = ((gSP.geometryMode >> 13) & 9) + 0xFFF8;
            if (fm == 0) fogUsage = 1;
            else if (fm > 0) fogUsage = 2;
        }
    }
    m_vUniforms.fogAndTexScale = simd_make_float4(gSP.fog.multiplierf, gSP.fog.offsetf,
                                                  gSP.texture.scales, gSP.texture.scalet);

    float scX = 1.0f, scY = 1.0f;
    calcCoordsScales(frameBufferList().getCurrent(), scX, scY);
    const bool isNativeRes = (config.frameBufferEmulation.nativeResFactor == 1 && config.video.multisampling == 0);
    const float vtxOff = isNativeRes ? 0.5f : 0.0f;
    m_vUniforms.screenAndOffset = simd_make_float4(2.0f * scX, -2.0f * scY, vtxOff, vtxOff);
    m_vUniforms.rectColor = simd_make_float4(gDP.rectColor.r, gDP.rectColor.g, gDP.rectColor.b, gDP.rectColor.a);

    const int texPersp = (RSP.LLE || GBI.isTexturePersp()) ? int(gDP.otherMode.texturePersp) : 1;
    int clampMode = 0;
    switch (gfxContext.getClampMode()) {
        case graphics::ClampMode::ClippingEnabled:     clampMode = 0; break;
        case graphics::ClampMode::NoNearPlaneClipping: clampMode = 1; break;
        case graphics::ClampMode::NoClipping:          clampMode = 2; break;
    }
    const int isScreenSpaceTri = (drawer.getDrawingState() == DrawingState::ScreenSpaceTriangle) ? 1 : 0;
    m_vUniforms.flags0 = simd_make_int4(fogUsage, texPersp, clampMode, isScreenSpaceTri);

    int fbTex0 = (usesTile(0) && cache.current[0]) ? int(cache.current[0]->frameBufferTexture) : 0;
    int fbTex1 = (usesTile(1) && cache.current[1]) ? int(cache.current[1]->frameBufferTexture) : 0;
    m_vUniforms.flags1 = simd_make_int4(fbTex0, fbTex1, int(config.generalEmulation.enableClipping), 0);

    const float polyOff = gfxContext.isEnabled(graphics::enable::POLYGON_OFFSET_FILL) ? 0.003f : 0.0f;
    m_vUniforms.extra0 = simd_make_float4(0.0f, polyOff, 0.0f, 0.0f);

    // --- Fragment Uniforms ---
    m_fUniforms.fogColor    = simd_make_float4(gDP.fogColor.r, gDP.fogColor.g, gDP.fogColor.b, gDP.fogColor.a);
    m_fUniforms.centerColor = simd_make_float4(gDP.key.center.r, gDP.key.center.g, gDP.key.center.b, gDP.key.center.a);
    m_fUniforms.scaleColor  = simd_make_float4(gDP.key.scale.r, gDP.key.scale.g, gDP.key.scale.b, gDP.key.scale.a);
    m_fUniforms.blendColor  = simd_make_float4(gDP.blendColor.r, gDP.blendColor.g, gDP.blendColor.b, gDP.blendColor.a);
    m_fUniforms.envColor    = simd_make_float4(gDP.envColor.r, gDP.envColor.g, gDP.envColor.b, gDP.envColor.a);
    m_fUniforms.primColor   = simd_make_float4(gDP.primColor.r, gDP.primColor.g, gDP.primColor.b, gDP.primColor.a);

    int enableAlphaTest = 0;
    int alphaCvgSel = 0;
    float alphaTestVal = 0.0f;
    if (gDP.otherMode.cycleType == G_CYC_FILL) {
        enableAlphaTest = 0;
        alphaCvgSel = 0;
    } else if (gDP.otherMode.cycleType == G_CYC_COPY) {
        alphaCvgSel = 0;
        if (gDP.otherMode.alphaCompare & G_AC_THRESHOLD) {
            enableAlphaTest = 1;
            alphaTestVal = 0.5f;
        }
    } else if ((gDP.otherMode.alphaCompare & G_AC_THRESHOLD) != 0) {
        enableAlphaTest = 1;
        alphaTestVal = gDP.blendColor.a;
        alphaCvgSel = int(gDP.otherMode.alphaCvgSel);
    } else {
        alphaCvgSel = int(gDP.otherMode.alphaCvgSel);
    }

    m_fUniforms.scalars0 = simd_make_float4(
        gDP.primColor.l,
        _FIXED2FLOATCOLOR(gDP.convert.k4, 8),
        _FIXED2FLOATCOLOR(gDP.convert.k5, 8),
        alphaTestVal);

    const float noiseSeed = static_cast<float>(wnd.getBuffersSwapCount() & 0xffu);
    const float primDepth = (gDP.otherMode.depthSource == G_ZS_PRIM) ? gDP.primDepth.z : 0.0f;
    const float deltaZ = (gDP.otherMode.depthSource == G_ZS_PRIM) ? gDP.primDepth.deltaZ : 0.0f;
    m_fUniforms.scalars1 = simd_make_float4(primDepth, noiseSeed, gDP.primColor.m, deltaZ);

    float scrScaleX = 1.0f, scrScaleY = 1.0f;
    if (!drawer.isTexrectDrawerMode()) {
        FrameBuffer* pBuf = frameBufferList().getCurrent();
        if (pBuf) {
            scrScaleX = scrScaleY = pBuf->m_scale;
        } else {
            scrScaleX = wnd.getScaleX();
            scrScaleY = wnd.getScaleY();
        }
    }
    const float depthScaleS = RSP.LLE ? 0.5f : gSP.viewport.vscale[2];
    const float depthScaleT = RSP.LLE ? 0.5f : gSP.viewport.vtrans[2];
    m_fUniforms.scales0 = simd_make_float4(scrScaleX, scrScaleY, depthScaleS, depthScaleT);

    // Raster texcoord offset & bounds
    const bool isTexRect = (drawer.getDrawingState() == DrawingState::TexRect);
    const bool useTexBounds = gDP.m_texCoordBounds.valid && !isNativeRes;
    float tcOffX = 0.0f, tcOffY = 0.0f;
    if (isTexRect && !isNativeRes) {
        float sc = (config.graphics2D.enableNativeResTexrects != 0 && gDP.otherMode.textureFilter != G_TF_POINT)
                       ? 1.0f
                       : static_cast<float>(config.frameBufferEmulation.nativeResFactor);
        if (config.frameBufferEmulation.nativeResFactor != 0 && sc > 0.0f) {
            if (gDP.otherMode.textureFilter != G_TF_POINT && gDP.otherMode.cycleType != G_CYC_COPY) {
                tcOffX = -0.5f * gDP.lastTexRectInfo.dsdx;
                tcOffY = -0.5f * gDP.lastTexRectInfo.dtdy;
            } else {
                tcOffX = (gDP.lastTexRectInfo.dsdx >= 0.0f ? -0.5f / sc : -1.0f + 0.5f / sc) * gDP.lastTexRectInfo.dsdx;
                tcOffY = (gDP.lastTexRectInfo.dtdy >= 0.0f ? -0.5f / sc : -1.0f + 0.5f / sc) * gDP.lastTexRectInfo.dtdy;
            }
        } else {
            tcOffX = (gDP.lastTexRectInfo.dsdx >= 0.0f ? 0.0f : -1.0f) * gDP.lastTexRectInfo.dsdx;
            tcOffY = (gDP.lastTexRectInfo.dtdy >= 0.0f ? 0.0f : -1.0f) * gDP.lastTexRectInfo.dtdy;
            if (gDP.otherMode.textureFilter != G_TF_POINT && gDP.otherMode.cycleType != G_CYC_COPY) {
                tcOffX -= 0.5f;
                tcOffY -= 0.5f;
            }
        }
    }
    if ((config.generalEmulation.hacks & hack_fbTextureOffset) != 0 && cache.current[0] != nullptr) {
        if (gDP.otherMode.textureFilter != G_TF_POINT && cache.current[0]->frameBufferTexture != CachedTexture::fbNone) {
            tcOffX -= 1.0f;
            tcOffY -= 1.0f;
        }
    }
    const bool bLinear = (gDP.otherMode.textureFilter != G_TF_POINT && gDP.otherMode.cycleType != G_CYC_COPY);
    const float bilOff = bLinear ? 0.5f : 0.0f;
    m_fUniforms.raster0 = simd_make_float4(tcOffX, tcOffY, bilOff, bilOff);
    m_fUniforms.texCoordBounds = useTexBounds
        ? simd_make_float4(gDP.m_texCoordBounds.uls, gDP.m_texCoordBounds.ult,
                           gDP.m_texCoordBounds.lrs, gDP.m_texCoordBounds.lrt)
        : simd_make_float4(0.0f, 0.0f, 0.0f, 0.0f);
    gDP.m_texCoordBounds.valid = false;

    // Blend muxes & render target
    m_fUniforms.blendMux1 = simd_make_int4(gDP.otherMode.c1_m1a, gDP.otherMode.c1_m1b,
                                           gDP.otherMode.c1_m2a, gDP.otherMode.c1_m2b);
    m_fUniforms.blendMux2 = simd_make_int4(gDP.otherMode.c2_m1a, gDP.otherMode.c2_m1b,
                                           gDP.otherMode.c2_m2a, gDP.otherMode.c2_m2b);
    int forceBlend1 = (gDP.otherMode.cycleType == G_CYC_2CYCLE) ? 1 : int(gDP.otherMode.forceBlender);
    int forceBlend2 = int(gDP.otherMode.forceBlender);
    if (gDP.otherMode.cycleType == G_CYC_2CYCLE && config.generalEmulation.enableLegacyBlending == 0) {
        const u32 mode = _SHIFTR(gDP.otherMode.l, 16, 16);
        if (mode == 0x0040 || mode == 0x0050 ||
            (mode == 0x0150 && (config.generalEmulation.hacks & hack_TonyHawk) != 0)) {
            forceBlend1 = 0;
            forceBlend2 = 0;
        }
    }

    int alphaCmpMode = (gDP.otherMode.cycleType < G_CYC_COPY) ? int(gDP.otherMode.alphaCompare) : 0;
    int alphaDither = (gDP.otherMode.cycleType < G_CYC_COPY) ? int(gDP.otherMode.alphaDither) : 0;
    int colorDither = (gDP.otherMode.cycleType < G_CYC_COPY) ? int(gDP.otherMode.colorDither) : 0;

    int renderTarget = 0;
    auto bgCopyMode = drawer.getBgDepthCopyMode();
    if (bgCopyMode == GraphicsDrawer::BgDepthCopyMode::eBg1cyc) renderTarget = 3;
    else if (bgCopyMode == GraphicsDrawer::BgDepthCopyMode::eBgCopy) renderTarget = 4;
    else if (bgCopyMode == GraphicsDrawer::BgDepthCopyMode::eCopyDone) renderTarget = 0;
    else if (isCurrentColorImageDepthImage()) renderTarget = isDepthCompareEnabled() ? 2 : 1;

    m_fUniforms.ctrl0 = simd_make_int4(forceBlend1, forceBlend2, alphaCmpMode, enableAlphaTest);
    m_fUniforms.ctrl1 = simd_make_int4(int(gDP.otherMode.cvgXAlpha), alphaCvgSel,
                                       int(gDP.otherMode.depthSource), isScreenSpaceTri);
    m_fUniforms.ctrl2 = simd_make_int4(int(gDP.otherMode.cvgDest),
                                       drawer.isTexrectDrawerMode() ? 2 : int(gDP.otherMode.forceBlender),
                                       fogUsage, renderTarget);
    m_fUniforms.ctrl3 = simd_make_int4(alphaDither, colorDither,
                                       int(gDP.otherMode.textureFilter), useTexBounds ? 1 : 0);
    m_fUniforms.convertParams = simd_make_int4(gDP.convert.k0, gDP.convert.k1, gDP.convert.k2, gDP.convert.k3);
    m_fUniforms.extraFrag = simd_make_float4(polyOff, 1.0f, 0.0f, 0.0f);

    // Textures & Tile engine uniforms
    if (usesTexture()) {
        int fbMono[2] = {0, 0};
        int fbFixedA[2] = {0, 0};
        int msEn[2] = {0, 0};
        float texInvS[4] = {0, 0, 0, 0};
        float texInvBase[4] = {0, 0, 0, 0};
        float shiftS[4] = {1, 1, 1, 1};
        float texOff[4] = {0, 0, 0, 0};
        float hdRat[4] = {1, 1, 1, 1};
        float fMinUV[4] = {-2048, -2048, -2048, -2048};
        float fMaxUV[4] = {2048, 2048, 2048, 2048};
        float tWrap[4] = {1024, 1024, 1024, 1024};
        float tInvWrap[4] = {1.0f / 1024.0f, 1.0f / 1024.0f, 1.0f / 1024.0f, 1.0f / 1024.0f};
        float tClamp[4] = {1024, 1024, 1024, 1024};
        float tWrapEn[4] = {0, 0, 0, 0};
        float tClampEn[4] = {0, 0, 0, 0};
        float tMirrorEn[4] = {0, 0, 0, 0};
        float tSize[4] = {1024, 1024, 1024, 1024};
        float cOff[4] = {0, 0, 0, 0};

        const bool isCopy = (gDP.otherMode.cycleType == G_CYC_COPY);
        for (u32 t = 0; t < 2; ++t) {
            if (!usesTile(t)) continue;
            gDPTile* pTile = gSP.textureTile[t];
            CachedTexture* pTex = cache.current[t];
            if (!pTile || !pTex) continue;

            const u32 o = t * 2;
            const float sW = pTex->width * pTex->hdRatioS;
            const float sH = pTex->height * pTex->hdRatioT;
            const float invW = sW > 0.0f ? (1.0f / sW) : 0.0f;
            const float invH = sH > 0.0f ? (1.0f / sH) : 0.0f;
            tSize[o + 0] = sW;
            tSize[o + 1] = sH;
            texInvS[o + 0] = invW;
            texInvS[o + 1] = invH;
            texInvBase[o + 0] = pTex->width > 0 ? (1.0f / float(pTex->width)) : 0.0f;
            texInvBase[o + 1] = pTex->height > 0 ? (1.0f / float(pTex->height)) : 0.0f;
            hdRat[o + 0] = pTex->hdRatioS;
            hdRat[o + 1] = pTex->hdRatioT;
            cOff[o + 0] = pTex->offsetS * pTex->hdRatioS;
            cOff[o + 1] = pTex->offsetT * pTex->hdRatioT;

            if (pTex->frameBufferTexture != CachedTexture::fbNone) {
                if (pTex->size == G_IM_SIZ_8b) {
                    fbMono[t] = 1;
                    if (gDP.otherMode.imageRead == 0) fbFixedA[t] = 1;
                } else if (pTile->size == G_IM_SIZ_16b && pTile->format == G_IM_FMT_IA) {
                    fbMono[t] = 2;
                } else if (t == 0 && (config.generalEmulation.hacks & hack_ZeldaMonochrome) != 0 &&
                           pTex->size == G_IM_SIZ_16b && pTile->size == G_IM_SIZ_8b && pTile->format == G_IM_FMT_CI) {
                    fbMono[0] = 3;
                    fbMono[1] = 3;
                }
                msEn[t] = (pTex->frameBufferTexture == CachedTexture::fbMultiSample) ? 1 : 0;
            }

            if (m_fastTex) {
                u8 wrapSCode, wrapTCode;
                if (pTile->textureMode == TEXTUREMODE_BGIMAGE) {
                    shiftS[o + 0] = 1.0f; shiftS[o + 1] = 1.0f;
                    texOff[o + 0] = 0.0f; texOff[o + 1] = 0.0f;
                    wrapSCode = 1u; wrapTCode = 2u;
                } else {
                    shiftS[o + 0] = calcShiftScaleS(*pTile);
                    shiftS[o + 1] = calcShiftScaleT(*pTile);
                    texOff[o + 0] = pTile->fuls;
                    texOff[o + 1] = pTile->fult;
                    if (isCopy) {
                        wrapSCode = (pTile->masks == 0) ? 1u : (pTile->mirrors ? 3u : 2u);
                        wrapTCode = (pTile->maskt == 0) ? 2u : (pTile->mirrort ? 3u : 2u);
                    } else {
                        const float twS = float(1 << pTile->masks) * pTex->hdRatioS;
                        const float twT = float(1 << pTile->maskt) * pTex->hdRatioT;
                        const float tcS = (pTile->lrs >= pTile->uls) ? (float(pTile->lrs - pTile->uls + 1u) * pTex->hdRatioS - 1.0f) : -1.0f;
                        const float tcT = (pTile->lrt >= pTile->ult) ? (float(pTile->lrt - pTile->ult + 1u) * pTex->hdRatioT - 1.0f) : -1.0f;
                        const bool pureClampS = (pTile->masks == 0) || (pTile->clamps != 0 && tcS >= 0.0f && tcS < twS);
                        const bool pureClampT = (pTile->maskt == 0) || (pTile->clampt != 0 && tcT >= 0.0f && tcT < twT);
                        const bool doClampS = pureClampS || (pTile->clamps != 0 && tcS >= 0.0f);
                        const bool doClampT = pureClampT || (pTile->clampt != 0 && tcT >= 0.0f);
                        fMinUV[o + 0] = doClampS ? (0.5f * invW) : -2048.0f;
                        fMaxUV[o + 0] = doClampS ? ((tcS + 0.5f) * invW) : 2048.0f;
                        fMinUV[o + 1] = doClampT ? (0.5f * invH) : -2048.0f;
                        fMaxUV[o + 1] = doClampT ? ((tcT + 0.5f) * invH) : 2048.0f;
                        wrapSCode = pureClampS ? 1u : (pTile->mirrors ? 3u : 2u);
                        wrapTCode = pureClampT ? 1u : (pTile->mirrort ? 3u : 2u);
                    }
                }
                cache.syncHardwareTexParams(t, bLinear, wrapSCode, wrapTCode);
            } else {
                if (pTile->textureMode != TEXTUREMODE_BGIMAGE && pTile->textureMode != TEXTUREMODE_FRAMEBUFFER_BG) {
                    float fuls = pTile->fuls;
                    float fult = pTile->fult;
                    if (pTile->frameBufferAddress > 0u) {
                        FrameBuffer* pFb = frameBufferList().getBuffer(pTile->frameBufferAddress);
                        if (pFb != nullptr) {
                            if (pTile->masks > 0 && pTile->clamps == 0u) fuls = float(pTile->uls % (1 << pTile->masks));
                            if (pTile->maskt > 0 && pTile->clampt == 0u) fult = float(pTile->ult % (1 << pTile->maskt));
                        } else {
                            pTile->frameBufferAddress = 0u;
                        }
                    }
                    texOff[o + 0] = fuls;
                    texOff[o + 1] = fult;
                    shiftS[o + 0] = calcShiftScaleS(*pTile);
                    shiftS[o + 1] = calcShiftScaleT(*pTile);
                }

                if (pTex->frameBufferTexture != CachedTexture::fbNone) {
                    tClamp[o + 0] = sW - 1.0f;
                    tClamp[o + 1] = sH - 1.0f;
                    tClampEn[o + 0] = 1.0f;
                    tClampEn[o + 1] = 1.0f;
                } else if (pTile->textureMode == TEXTUREMODE_NORMAL && !g_debugger.isDebugMode()) {
                    tWrap[o + 0] = float(1 << pTile->masks) * pTex->hdRatioS;
                    tWrap[o + 1] = float(1 << pTile->maskt) * pTex->hdRatioT;
                    tClamp[o + 0] = float(pTile->lrs - pTile->uls + 1) * pTex->hdRatioS - 1.0f;
                    tClamp[o + 1] = float(pTile->lrt - pTile->ult + 1) * pTex->hdRatioT - 1.0f;
                    tWrapEn[o + 0] = pTile->masks == 0 ? 0.0f : 1.0f;
                    tWrapEn[o + 1] = pTile->maskt == 0 ? 0.0f : 1.0f;
                    tClampEn[o + 0] = isCopy ? 0.0f : float(pTile->masks == 0 ? 1 : pTile->clamps);
                    tClampEn[o + 1] = isCopy ? 0.0f : float(pTile->maskt == 0 ? 1 : pTile->clampt);
                    tMirrorEn[o + 0] = pTile->masks == 0 ? 0.0f : float(pTile->mirrors);
                    tMirrorEn[o + 1] = pTile->maskt == 0 ? 0.0f : float(pTile->mirrort);
                }
                tInvWrap[o + 0] = tWrap[o + 0] > 0.0f ? (1.0f / tWrap[o + 0]) : 0.0f;
                tInvWrap[o + 1] = tWrap[o + 1] > 0.0f ? (1.0f / tWrap[o + 1]) : 0.0f;
            }
        }

        m_fUniforms.texInvSize = simd_make_float4(texInvS[0], texInvS[1], texInvS[2], texInvS[3]);
        m_fUniforms.texInvBaseSize = simd_make_float4(texInvBase[0], texInvBase[1], texInvBase[2], texInvBase[3]);
        m_fUniforms.shiftScale = simd_make_float4(shiftS[0], shiftS[1], shiftS[2], shiftS[3]);
        m_fUniforms.texOffset = simd_make_float4(texOff[0], texOff[1], texOff[2], texOff[3]);
        m_fUniforms.hdRatio = simd_make_float4(hdRat[0], hdRat[1], hdRat[2], hdRat[3]);
        m_fUniforms.fastClampMinUV = simd_make_float4(fMinUV[0], fMinUV[1], fMinUV[2], fMinUV[3]);
        m_fUniforms.fastClampMaxUV = simd_make_float4(fMaxUV[0], fMaxUV[1], fMaxUV[2], fMaxUV[3]);
        m_fUniforms.texWrap = simd_make_float4(tWrap[0], tWrap[1], tWrap[2], tWrap[3]);
        m_fUniforms.texInvWrap = simd_make_float4(tInvWrap[0], tInvWrap[1], tInvWrap[2], tInvWrap[3]);
        m_fUniforms.texClamp = simd_make_float4(tClamp[0], tClamp[1], tClamp[2], tClamp[3]);
        m_fUniforms.texWrapEn = simd_make_float4(tWrapEn[0], tWrapEn[1], tWrapEn[2], tWrapEn[3]);
        m_fUniforms.texClampEn = simd_make_float4(tClampEn[0], tClampEn[1], tClampEn[2], tClampEn[3]);
        m_fUniforms.texMirrorEn = simd_make_float4(tMirrorEn[0], tMirrorEn[1], tMirrorEn[2], tMirrorEn[3]);
        m_fUniforms.texSize = simd_make_float4(tSize[0], tSize[1], tSize[2], tSize[3]);
        m_fUniforms.cacheOffset = simd_make_float4(cOff[0], cOff[1], cOff[2], cOff[3]);
        m_fUniforms.ctrl4 = simd_make_int4(fbMono[0], fbMono[1], fbFixedA[0], fbFixedA[1]);
        m_fUniforms.ctrl5 = simd_make_int4(msEn[0], msEn[1], int(config.video.multisampling), int(gDP.otherMode.convert_one));

        int fmt0 = gSP.textureTile[0] ? int(gSP.textureTile[0]->format) : 0;
        int fmt1 = gSP.textureTile[1] ? int(gSP.textureTile[1]->format) : 0;
        u32 maxTile = gSP.texture.level;
        const CachedTexture* pTex1 = cache.current[1];
        if (pTex1 && pTex1->max_level == 0) maxTile = std::min(gSP.texture.level, 1u);
        const bool noAtlas = (pTex1 && pTex1->bHDTexture) || maxTile == 0 ||
                             gDP.otherMode.textureLOD != G_TL_LOD ||
                             (gDP.otherMode.textureDetail != G_TD_DETAIL && maxTile == 1);
        m_fUniforms.ctrl6 = simd_make_int4(fmt0, fmt1, gDP.otherMode.textureLOD == G_TL_LOD ? 1 : 0, int(maxTile));
        m_fUniforms.ctrl7 = simd_make_int4(noAtlas ? 1 : 0, int(gDP.otherMode.textureDetail), clampMode, 0);
        gDP.changed &= ~CHANGED_FB_TEXTURE;
    } else {
        m_fUniforms.ctrl7 = simd_make_int4(1, 0, clampMode, 0);
    }

    if (usesHwLighting()) {
        const u32 n = std::min<u32>(gSP.numLights, 7u);
        for (u32 i = 0; i <= n; ++i) {
            m_fUniforms.lightDirection[i] = simd_make_float4(
                gSP.lights.xyz[i][0], gSP.lights.xyz[i][1], gSP.lights.xyz[i][2], 0.0f);
            m_fUniforms.lightColor[i] = simd_make_float4(
                gSP.lights.rgb[i][0], gSP.lights.rgb[i][1], gSP.lights.rgb[i][2], 0.0f);
        }
    }
}

MetalCombinerProgram* MetalCombinerProgram::build(MetalContextImpl* ctx,
                                                  Combiner& color,
                                                  Combiner& alpha,
                                                  const CombinerKey& key,
                                                  uint32_t nextShaderId) {
    const u32 cycleType = key.getCycleType();
    const u32 bilerpMode = key.getBilerp();
    const bool bilerp0 = (bilerpMode & 2u) != 0;
    const bool bilerp1 = (bilerpMode & 1u) != 0;
    const bool useAlphaDiscard = key.usesAlphaDiscard();
    const bool useNoiseDither = (cycleType <= G_CYC_2CYCLE) && key.usesNoiseDither();
    const bool isRect = key.isRectKey();
    const bool legacyBlend = (config.generalEmulation.enableLegacyBlending != 0);
    const bool is3Point = (config.texture.bilinearMode == BILINEAR_3POINT);
    const bool halosRemoval = (config.texture.enableHalosRemoval != 0);
    const bool isRE2 = (config.generalEmulation.hacks & hack_RE2) != 0;
    const bool isZeldaMM = (config.generalEmulation.hacks & hack_ZeldaMM) != 0;

    gDPCombine combine;
    combine.mux = key.getMux();

    if (cycleType != G_CYC_2CYCLE) {
        correctFirstStageParams(alpha.stage[0]);
        correctFirstStageParams(color.stage[0]);
    } else {
        correctFirstStageParams2Cyc(alpha.stage[0]);
        correctFirstStageParams2Cyc(color.stage[0]);
    }

    std::stringstream ssCmb;
    uint32_t inputMask = 0;

    ssCmb << "  float alpha1 = ";
    inputMask |= compileStageMSL(alpha.stage[0], kMslAlphaInput, ssCmb);
    if (combinedAlphaC(combine, cycleType))
        ssCmb << "  alpha1 = wrap1(alpha1, -1.01f, 1.01f);\n";
    else if (combinedAlphaABD(combine, cycleType))
        ssCmb << "  alpha1 = wrap1(alpha1, -0.51f, 1.51f);\n";

    if (cycleType < G_CYC_FILL && useAlphaDiscard) {
        ssCmb << "  if (u.ctrl0.w != 0) {\n"
              << "    float alphaTestVal = (u.ctrl0.z == 3) ? snoise(in.position.xy, u) : u.scalars0.w;\n"
              << "    float alphaVal = ((u.ctrl1.y != 0) && (u.ctrl1.x == 0)) ? 0.125f : clamp(alpha1, 0.0f, 1.0f);\n"
              << "    if (alphaVal < alphaTestVal) discard_fragment();\n"
              << "  }\n";
    }

    ssCmb << "  float3 color1 = ";
    inputMask |= compileStageMSL(color.stage[0], kMslColorInput, ssCmb);
    if (combinedColorC(combine, cycleType))
        ssCmb << "  color1 = wrap3(color1, -1.01f, 1.01f);\n";
    else if (combinedColorABD(combine, cycleType))
        ssCmb << "  color1 = wrap3(color1, -0.51f, 1.51f);\n";

    if (cycleType == G_CYC_2CYCLE) {
        ssCmb << "  float4 combined_color = float4(color1, alpha1);\n";
        if (alpha.numStages == 2) {
            correctSecondStageParams(alpha.stage[1]);
            ssCmb << "  float alpha2 = ";
            inputMask |= compileStageMSL(alpha.stage[1], kMslAlphaInput, ssCmb);
        } else {
            ssCmb << "  float alpha2 = alpha1;\n";
        }
        if (useAlphaDiscard) {
            ssCmb << "  if (u.ctrl1.x != 0 && alpha2 < 0.125f) discard_fragment();\n";
        }
        if (color.numStages == 2) {
            correctSecondStageParams(color.stage[1]);
            ssCmb << "  float3 color2 = ";
            inputMask |= compileStageMSL(color.stage[1], kMslColorInput, ssCmb);
        } else {
            ssCmb << "  float3 color2 = color1;\n";
        }
        ssCmb << "  float4 cmbRes = float4(color2, alpha2);\n";
    } else {
        if (cycleType < G_CYC_FILL && useAlphaDiscard) {
            ssCmb << "  if (u.ctrl1.x != 0 && alpha1 < 0.125f) discard_fragment();\n";
        }
        ssCmb << "  float4 cmbRes = float4(color1, alpha1);\n";
    }

    if (cycleType <= G_CYC_2CYCLE) {
        ssCmb << "  float4 clampedColor = clamp(wrap4(cmbRes, -0.51f, 1.51f), 0.0f, 1.0f);\n";
    } else {
        ssCmb << "  float4 clampedColor = clamp(cmbRes, 0.0f, 1.0f);\n";
    }

    if (cycleType <= G_CYC_2CYCLE) {
        if (useNoiseDither) {
            const float noiseMult = (config.generalEmulation.enableHiresNoiseDithering != 0) ? 2.0f : 1.0f;
            const bool quantize = (config.generalEmulation.enableDitheringQuantization != 0);
            ssCmb << "  if (u.ctrl3.y == 2) {\n"
                  << "    float3 th = (7.0f / 255.0f) * (snoiseRGB(in.position.xy, u, " << noiseMult << "f) - 0.5f);\n"
                  << "    clampedColor.rgb = clamp(clampedColor.rgb + th, 0.0f, 1.0f);\n";
            if (quantize) ssCmb << "    clampedColor.rgb = round(clampedColor.rgb * 32.0f) / 32.0f;\n";
            ssCmb << "  }\n"
                  << "  if (u.ctrl3.x == 2) {\n"
                  << "    float tha = (7.0f / 255.0f) * (snoiseA(in.position.xy, u, " << noiseMult << "f) - 0.5f);\n"
                  << "    clampedColor.a = clamp(clampedColor.a + tha, 0.0f, 1.0f);\n";
            if (quantize) ssCmb << "    clampedColor.a = round(clampedColor.a * 32.0f) / 32.0f;\n";
            ssCmb << "  }\n";
        }
        ssCmb << "  float cvg = 1.0f;\n";
        if (useAlphaDiscard) {
            ssCmb << "  if (u.ctrl1.x != 0) cvg *= clampedColor.a;\n";
        }
        ssCmb << "  if (u.ctrl1.y != 0) clampedColor.a = cvg;\n";
    }

    if (!legacyBlend && cycleType <= G_CYC_2CYCLE) {
        ssCmb << "  float4x4 muxPM = float4x4(clampedColor, float4(0.0f), u.blendColor, u.fogColor);\n"
              << "  float4 muxA = float4(clampedColor.a, u.fogColor.a, shadeColor.a, 0.0f);\n"
              << "  float muxa = dot(muxA, stvec(u.blendMux1.y));\n"
              << "  float4 muxB = float4(1.0f - muxa, 1.0f, 1.0f, 0.0f);\n"
              << "  float muxb = dot(muxB, stvec(u.blendMux1.w));\n"
              << "  float4 muxp = muxPM * stvec(u.blendMux1.x);\n"
              << "  float4 muxm = muxPM * stvec(u.blendMux1.z);\n"
              << "  float4 srcColor1 = (u.ctrl0.x != 0) ? clamp(muxp * muxa + muxm * muxb, 0.0f, 1.0f) : muxp;\n";
        if (cycleType == G_CYC_2CYCLE) {
            ssCmb << "  muxPM[0] = srcColor1;\n"
                  << "  muxa = dot(muxA, stvec(u.blendMux2.y));\n"
                  << "  muxB[0] = 1.0f - muxa;\n"
                  << "  muxb = dot(muxB, stvec(u.blendMux2.w));\n"
                  << "  muxp = muxPM * stvec(u.blendMux2.x);\n"
                  << "  muxm = muxPM * stvec(u.blendMux2.z);\n"
                  << "  float4 fragColor = (u.ctrl0.y != 0) ? clamp(muxp * muxa + muxm * muxb, 0.0f, 1.0f) : muxp;\n";
        } else {
            ssCmb << "  float4 fragColor = srcColor1;\n";
        }
        ssCmb << "  fragColor.a = clampedColor.a;\n";
    } else {
        ssCmb << "  float4 fragColor = clampedColor;\n";
        if (legacyBlend) {
            ssCmb << "  if (u.ctrl2.z == 1) fragColor.rgb = mix(fragColor.rgb, u.fogColor.rgb, in.shadeColor.a);\n";
        }
    }

    const bool usesT0 = (inputMask & ((1u << G_GCI_TEXEL0) | (1u << G_GCI_TEXEL0_ALPHA))) != 0;
    const bool usesT1 = (inputMask & ((1u << G_GCI_TEXEL1) | (1u << G_GCI_TEXEL1_ALPHA))) != 0;
    const bool usesTex = usesT0 || usesT1;
    const bool usesLod = (inputMask & (1u << G_GCI_LOD_FRACTION)) != 0;
    const bool usesShadeColor = (inputMask & (1u << G_GCI_SHADE)) != 0;
    const bool useHwLight = !isRect && isHWLightingAllowed() && usesShadeColor;
    if (useHwLight) inputMask |= (1u << G_GCI_HW_LIGHT);

    const bool isCopy = (cycleType == G_CYC_COPY);
    const bool fastTex = key.usesFastTex() &&
                         config.generalEmulation.enableInaccurateTextureCoordinates == 0 &&
                         config.video.multisampling == 0 &&
                         !is3Point &&
                         !halosRemoval &&
                         cycleType <= G_CYC_COPY &&
                         usesTex &&
                         !usesLod &&
                         (isCopy || ((!usesT0 || bilerp0) && (!usesT1 || bilerp1)));

    // Build shared body function called by both n64_fs_color and n64_fs_depth
    std::stringstream ss;
    ss << kMslFragmentHeader << "\n";
    ss << "static inline float4 evalN64Fragment(\n"
       << "    N64CombinerFSIn in,\n"
       << "    constant N64FragmentUniforms& u,\n"
       << "    texture2d<float> uTex0,\n"
       << "    texture2d<float> uTex1,\n"
       << "    texture2d<float> uDepthTex,\n"
       << "    texture2d<uint>  uZlutTex,\n"
       << "    texture2d_ms<float> uMSTex0,\n"
       << "    texture2d_ms<float> uMSTex1,\n"
       << "    sampler uSamp0,\n"
       << "    sampler uSamp1,\n"
       << "    thread float& outDepth)\n{\n";

    // Depth computation
    ss << "  float fragDepth = (u.ctrl1.z != 0) ? u.scalars1.x : clamp((in.position.z * 2.0f - 1.0f) * u.scales0.z + u.scales0.w, 0.0f, 1.0f);\n";
    if (isRE2) {
        ss << "  { int iZ = fragDepth > 0.999f ? 262143 : int(floor(fragDepth * 262143.0f));\n"
           << "    int y0 = clamp(iZ / 512, 0, 511); int x0 = clamp(iZ - 512 * y0, 0, 511);\n"
           << "    uint iN64z = uZlutTex.read(uint2(x0, y0), 0).r;\n"
           << "    fragDepth = clamp(float(iN64z) / 65532.0f, 0.0f, 1.0f); }\n";
    }

    // Perspective vs non-perspective shade color
    ss << "  float4 shadeColor = (u.ctrl1.w == 0) ? in.shadeColor : in.shadeColorNoPersp;\n";
    ss << "  float4 readtex0 = float4(0.0f);\n";
    ss << "  float4 readtex1 = float4(0.0f);\n";
    ss << "  float lod_frac = 0.0f;\n";

    if (usesTex) {
        ss << "  float2 mTexCoord = in.texCoord + float2(0.0001f) + u.raster0.xy;\n";
        if (config.graphics2D.enableTexCoordBounds != 0) {
            ss << "  if (u.ctrl3.w != 0) mTexCoord = clamp(mTexCoord, u.texCoordBounds.xy, u.texCoordBounds.zw);\n";
        }

        if (fastTex) {
            auto emitFastRead = [&](int t) {
                const char* xy = (t == 0) ? "xy" : "zw";
                ss << "  {\n"
                   << "    float2 tc = mTexCoord * u.shiftScale." << xy << " - u.texOffset." << xy << ";\n"
                   << "    tc -= 2048.0f * floor((tc + 1024.0f) * 0.00048828125f);\n";
                if (isCopy) {
                    ss << "    float2 uv = (floor(tc * u.hdRatio." << xy << ") + float2(0.5f)) * u.texInvSize." << xy << ";\n";
                } else {
                    ss << "    float2 uv = (u.ctrl3.z == 0)\n"
                       << "      ? (floor(tc * u.hdRatio." << xy << ") + float2(0.5f)) * u.texInvSize." << xy << "\n"
                       << "      : (tc + float2(0.5f)) * u.texInvBaseSize." << xy << ";\n"
                       << "    uv = clamp(uv, u.fastClampMinUV." << xy << ", u.fastClampMaxUV." << xy << ");\n";
                }
                ss << "    readtex" << t << " = uTex" << t << ".sample(uSamp" << t << ", uv, level(0.0f));\n"
                   << "  }\n";
            };
            if (usesT0) emitFastRead(0);
            if (usesT1 && !isCopy) emitFastRead(1);
        } else {
            if (usesT0 || usesLod) {
                ss << "  float2 tcData0[5];\n"
                   << "  computeTileCoords(mTexCoord, u.shiftScale.xy, u.texOffset.xy, u.hdRatio.xy,\n"
                   << (isCopy ? "    float2(0.0f)," : "    u.raster0.zw,") << "\n"
                   << "    u.texWrap.xy, u.texInvWrap.xy, u.texClamp.xy, u.texWrapEn.xy, u.texClampEn.xy,\n"
                   << "    u.texMirrorEn.xy, u.texSize.xy, u.texInvSize.xy, u.cacheOffset.xy,\n"
                   << (isCopy ? "    false," : (usesLod ? "    true," : "    (u.ctrl3.z != 0),")) << " tcData0);\n";
            }
            if ((usesT1 && !isCopy) || usesLod) {
                ss << "  float2 tcData1[5];\n"
                   << "  computeTileCoords(mTexCoord, u.shiftScale.zw, u.texOffset.zw, u.hdRatio.zw,\n"
                   << "    u.raster0.zw, u.texWrap.zw, u.texInvWrap.zw, u.texClamp.zw, u.texWrapEn.zw,\n"
                   << "    u.texClampEn.zw, u.texMirrorEn.zw, u.texSize.zw, u.texInvSize.zw, u.cacheOffset.zw,\n"
                   << (usesLod ? "    true," : "    (u.ctrl3.z != 0),") << " tcData1);\n";
            }

            if (usesLod) {
                ss << "  {\n";
                if (config.generalEmulation.enableLOD != 0) {
                    ss << "    float2 dx = abs(dfdx(in.lodTexCoord)) * u.scales0.xy;\n"
                       << "    float2 dy = abs(dfdy(in.lodTexCoord)) * u.scales0.xy;\n"
                       << "    float lod = max(max(dx.x, dx.y), max(dy.x, dy.y));\n";
                } else {
                    ss << "    float lod = 1.0f;\n";
                }
                ss << "    int max_tile = min(u.ctrl7.y != 2 ? 7 : 6, u.ctrl6.w);\n"
                   << "    float min_lod = u.ctrl7.y != 0 ? u.scalars1.z : 1.0f;\n"
                   << "    float max_lod = pow(2.0f, float(max_tile)) - 1.0f / 32.0f;\n"
                   << "    float lod_clamp = clamp(lod, min_lod, max(min_lod, max_lod));\n"
                   << "    int lod_tile = clamp(int(log2(max(lod_clamp, 1e-5f))), 0, max_tile);\n"
                   << "    int tile0 = 0; int tile1 = 1;\n"
                   << "    if (u.ctrl6.z != 0) {\n"
                   << "      if (lod_clamp < 1.0f && u.ctrl7.y == 0) { tile0 = 0; tile1 = 0; }\n"
                   << "      else if (lod_clamp >= 1.0f && u.ctrl7.y == 2) { tile0 = lod_tile + 1; tile1 = lod_tile + 2; }\n"
                   << "      else { tile0 = lod_tile; tile1 = lod_tile + 1; }\n"
                   << "    }\n"
                   << "    lod_frac = lod_clamp / pow(2.0f, float(lod_tile));\n"
                   << "    if (u.ctrl7.y == 1 || lod_clamp >= 1.0f) lod_frac = clamp(lod_frac - 1.0f, -1.0f, 1.0f);\n"
                   << "    if (tile0 == 0) readtex0 = filterTile(uTex0, tcData0, 1, " << (is3Point ? "true" : "false") << ", false, 0, 0, 0, in.position.xy);\n"
                   << "    else if (u.ctrl7.x != 0) readtex0 = filterTile(uTex1, tcData1, 1, " << (is3Point ? "true" : "false") << ", false, 0, 0, 0, in.position.xy);\n"
                   << "    else readtex0 = readMipAtlas(uTex1, tcData1, tile0 - 1, " << (is3Point ? "true" : "false") << ");\n"
                   << "    if (tile1 == 0) readtex1 = filterTile(uTex0, tcData0, 1, " << (is3Point ? "true" : "false") << ", false, 0, 0, 0, in.position.xy);\n"
                   << "    else if (u.ctrl7.x != 0) readtex1 = filterTile(uTex1, tcData1, 1, " << (is3Point ? "true" : "false") << ", false, 0, 0, 0, in.position.xy);\n"
                   << "    else readtex1 = readMipAtlas(uTex1, tcData1, tile1 - 1, " << (is3Point ? "true" : "false") << ");\n"
                   << "  }\n";
            } else if (isCopy) {
                if (config.video.multisampling > 0) {
                    ss << "  readtex0 = (u.ctrl5.x != 0) ? safeReadTexMS(uMSTex0, u.ctrl4.x == 3 ? in.position.xy : tcData0[0], u.ctrl5.z)\n"
                       << "    : filterTile(uTex0, tcData0, 0, false, false, 0, u.ctrl4.x, u.ctrl4.z, in.position.xy);\n";
                } else {
                    ss << "  readtex0 = filterTile(uTex0, tcData0, 0, false, false, 0, u.ctrl4.x, u.ctrl4.z, in.position.xy);\n";
                }
            } else {
                if (usesT0) {
                    if (!bilerp0) {
                        ss << "  readtex0 = yuvConvert(safeReadTex(uTex0, tcData0[0]), u.ctrl6.x, u.convertParams);\n";
                    } else if (config.video.multisampling > 0) {
                        ss << "  readtex0 = (u.ctrl5.x != 0) ? safeReadTexMS(uMSTex0, u.ctrl4.x == 3 ? in.position.xy : tcData0[0], u.ctrl5.z)\n"
                           << "    : filterTile(uTex0, tcData0, u.ctrl3.z, " << (is3Point ? "true" : "false") << ", "
                           << (halosRemoval ? "true" : "false") << ", u.ctrl0.w, u.ctrl4.x, u.ctrl4.z, in.position.xy);\n";
                    } else {
                        ss << "  readtex0 = filterTile(uTex0, tcData0, u.ctrl3.z, " << (is3Point ? "true" : "false") << ", "
                           << (halosRemoval ? "true" : "false") << ", u.ctrl0.w, u.ctrl4.x, u.ctrl4.z, in.position.xy);\n";
                    }
                }
                if (usesT1) {
                    if (!bilerp1) {
                        ss << "  readtex1 = yuvConvert((u.ctrl5.w != 0) ? readtex0 : safeReadTex(uTex1, tcData1[0]), u.ctrl6.y, u.convertParams);\n";
                    } else if (config.video.multisampling > 0) {
                        ss << "  readtex1 = (u.ctrl5.y != 0) ? safeReadTexMS(uMSTex1, u.ctrl4.y == 3 ? in.position.xy : tcData1[0], u.ctrl5.z)\n"
                           << "    : filterTile(uTex1, tcData1, u.ctrl3.z, " << (is3Point ? "true" : "false") << ", "
                           << (halosRemoval ? "true" : "false") << ", u.ctrl0.w, u.ctrl4.y, u.ctrl4.w, in.position.xy);\n";
                    } else {
                        ss << "  readtex1 = filterTile(uTex1, tcData1, u.ctrl3.z, " << (is3Point ? "true" : "false") << ", "
                           << (halosRemoval ? "true" : "false") << ", u.ctrl0.w, u.ctrl4.y, u.ctrl4.w, in.position.xy);\n";
                    }
                }
            }
        }
    }

    if (useHwLight) {
        ss << "  float3 input_color = calcLight(in.numLights, shadeColor.rgb, u);\n";
    } else {
        ss << "  float3 input_color = shadeColor.rgb;\n";
    }
    ss << "  float4 vec_color = float4(input_color, shadeColor.a);\n";
    ss << ssCmb.str();

    // RenderTarget depth copy handling (e.g. Zelda MM lens / shadow depth)
    if (isZeldaMM) {
        ss << "  if (u.ctrl2.w == 1 || u.ctrl2.w == 3) {\n"
           << "    fragDepth = fragColor.r;\n"
           << "  } else if (u.ctrl2.w == 2) {\n"
           << "    if (fragDepth >= safeReadTex(uDepthTex, in.position.xy).r) discard_fragment();\n"
           << "    fragDepth = fragColor.r;\n"
           << "  } else if (u.ctrl2.w == 4) {\n"
           << "    if (safeReadTex(uDepthTex, in.position.xy).r > 0.0f) discard_fragment();\n"
           << "    fragDepth = fragColor.r;\n"
           << "  }\n";
    } else {
        ss << "  if (u.ctrl2.w == 1) {\n"
           << "    fragDepth = fragColor.r;\n"
           << "  } else if (u.ctrl2.w == 2) {\n"
           << "    if (fragDepth >= safeReadTex(uDepthTex, in.position.xy).r) discard_fragment();\n"
           << "    fragDepth = fragColor.r;\n"
           << "  }\n";
    }
    ss << "  outDepth = fragDepth;\n"
       << "  return fragColor;\n"
       << "}\n\n";

    // Entry point 1: pure color output (Apple Silicon Early-Z / HSR fast path)
    ss << "fragment float4 n64_fs_color(\n"
       << "    N64CombinerFSIn in [[stage_in]],\n"
       << "    constant N64FragmentUniforms& u [[buffer(1)]],\n"
       << "    texture2d<float> uTex0 [[texture(0)]],\n"
       << "    texture2d<float> uTex1 [[texture(1)]],\n"
       << "    texture2d<float> uDepthTex [[texture(2)]],\n"
       << "    texture2d<uint>  uZlutTex [[texture(3)]],\n"
       << "    texture2d_ms<float> uMSTex0 [[texture(5)]],\n"
       << "    texture2d_ms<float> uMSTex1 [[texture(6)]],\n"
       << "    sampler uSamp0 [[sampler(0)]],\n"
       << "    sampler uSamp1 [[sampler(1)]])\n"
       << "{\n"
       << "  float d = 0.0f;\n"
       << "  return evalN64Fragment(in, u, uTex0, uTex1, uDepthTex, uZlutTex, uMSTex0, uMSTex1, uSamp0, uSamp1, d);\n"
       << "}\n\n";

    // Entry point 2: color + explicit depth write (G_ZS_PRIM / depth render / RE2 ZLUT)
    ss << "fragment N64DepthFragOut n64_fs_depth(\n"
       << "    N64CombinerFSIn in [[stage_in]],\n"
       << "    constant N64FragmentUniforms& u [[buffer(1)]],\n"
       << "    texture2d<float> uTex0 [[texture(0)]],\n"
       << "    texture2d<float> uTex1 [[texture(1)]],\n"
       << "    texture2d<float> uDepthTex [[texture(2)]],\n"
       << "    texture2d<uint>  uZlutTex [[texture(3)]],\n"
       << "    texture2d_ms<float> uMSTex0 [[texture(5)]],\n"
       << "    texture2d_ms<float> uMSTex1 [[texture(6)]],\n"
       << "    sampler uSamp0 [[sampler(0)]],\n"
       << "    sampler uSamp1 [[sampler(1)]])\n"
       << "{\n"
       << "  N64DepthFragOut o;\n"
       << "  o.color = evalN64Fragment(in, u, uTex0, uTex1, uDepthTex, uZlutTex, uMSTex0, uMSTex1, uSamp0, uSamp1, o.depth);\n"
       << "  return o;\n"
       << "}\n";

    id<MTLDevice> dev = ctx ? ctx->device() : nil;
    id<MTLFunction> colorFn = nil;
    id<MTLFunction> depthFn = nil;

    if (dev) {
        @autoreleasepool {
            std::string srcStr = ss.str();
            NSString* msl = [NSString stringWithUTF8String:srcStr.c_str()];
            MTLCompileOptions* opts = [[MTLCompileOptions alloc] init];
            opts.languageVersion = MTLLanguageVersion3_0;
            if (@available(iOS 18.0, *)) {
                opts.mathMode = MTLMathModeFast;
            }
            NSError* err = nil;
            id<MTLLibrary> lib = [dev newLibraryWithSource:msl options:opts error:&err];
            if (lib) {
                colorFn = [lib newFunctionWithName:@"n64_fs_color"];
                depthFn = [lib newFunctionWithName:@"n64_fs_depth"];
            } else {
                NSLog(@"[MupenMetal] Combiner MSL compile error (key=0x%llx): %@",
                      (unsigned long long)key.getMux(), err.localizedDescription);
            }
        }
    }

    MetalVertexKind vKind = isRect
        ? (usesTex ? MetalVertexKind::TexturedRect : MetalVertexKind::Rect)
        : (usesTex ? MetalVertexKind::TexturedTriangle : MetalVertexKind::Triangle);

    if (ctx && colorFn) {
        ctx->registerShaderEntry(nextShaderId, colorFn, depthFn, vKind);
    }

    return new MetalCombinerProgram(ctx, key, nextShaderId, colorFn, vKind, inputMask,
                                    fastTex, config.generalEmulation.enableFragmentDepthWrite != 0);
}

} // namespace MupenMetal
