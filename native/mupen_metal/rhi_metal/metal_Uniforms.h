// Copyright 2026 RewindBox
// Licensed under GPL-2.0-or-later.
//
// Shared CPU/GPU uniform block layout for GLideN64 native Apple Metal 4 shaders.
// Every field is explicitly 16-byte aligned and identical in C++ and MSL 3.0.

#ifndef MUPEN_METAL_UNIFORMS_H
#define MUPEN_METAL_UNIFORMS_H

#ifdef __METAL_VERSION__
#include <metal_stdlib>
using namespace metal;
#define MUPEN_FLOAT2 float2
#define MUPEN_FLOAT4 float4
#define MUPEN_INT2   int2
#define MUPEN_INT4   int4
#else
#include <simd/simd.h>
#include <stdint.h>
#define MUPEN_FLOAT2 simd_float2
#define MUPEN_FLOAT4 simd_float4
#define MUPEN_INT2   simd_int2
#define MUPEN_INT4   simd_int4
#endif

// Vertex uniform buffer (buffer index 1 in vertex shaders)
struct alignas(16) N64VertexUniforms {
    MUPEN_FLOAT4 vTransScale;      // xy = uVTrans, zw = uVScale
    MUPEN_FLOAT4 adjustTransScale; // xy = uAdjustTrans, zw = uAdjustScale
    MUPEN_FLOAT4 fogAndTexScale;   // xy = uFogScale, zw = uTexScale
    MUPEN_FLOAT4 screenAndOffset;  // xy = uScreenCoordsScale, zw = uVertexOffset
    MUPEN_FLOAT4 rectColor;        // uRectColor
    MUPEN_INT4   flags0;           // x = uFogUsage, y = uTexturePersp, z = uClampMode, w = uScreenSpaceTriangle
    MUPEN_INT4   flags1;           // x = uCacheFrameBuffer[0], y = uCacheFrameBuffer[1], z = uEnableClipping, w = uUseFlatColors
    MUPEN_FLOAT4 extra0;           // x = numLights (for triangle draws), y = polygonOffset, z = 0, w = 0
};

// Fragment uniform buffer (buffer index 1 in fragment shaders)
struct alignas(16) N64FragmentUniforms {
    MUPEN_FLOAT4 fogColor;
    MUPEN_FLOAT4 centerColor;
    MUPEN_FLOAT4 scaleColor;
    MUPEN_FLOAT4 blendColor;
    MUPEN_FLOAT4 envColor;
    MUPEN_FLOAT4 primColor;

    // Scalar floats packed into float4s
    MUPEN_FLOAT4 scalars0;         // x = uPrimLod, y = uK4, z = uK5, w = uAlphaTestValue
    MUPEN_FLOAT4 scalars1;         // x = uPrimDepth, y = uNoiseSeed, z = uMinLod, w = uDeltaZ
    MUPEN_FLOAT4 scales0;          // xy = uScreenScale, zw = uDepthScale
    MUPEN_FLOAT4 raster0;          // xy = uTexCoordOffset, zw = uBilinearOffset
    MUPEN_FLOAT4 texCoordBounds;   // uTexCoordBounds (uls, ult, lrs, lrt)

    // Per-tile (2 tiles) texture parameters
    MUPEN_FLOAT4 texInvSize;       // xy = tile0, zw = tile1
    MUPEN_FLOAT4 texInvBaseSize;   // xy = tile0, zw = tile1
    MUPEN_FLOAT4 shiftScale;       // xy = tile0, zw = tile1
    MUPEN_FLOAT4 texOffset;        // xy = tile0, zw = tile1
    MUPEN_FLOAT4 hdRatio;          // xy = tile0, zw = tile1
    MUPEN_FLOAT4 fastClampMinUV;   // xy = tile0, zw = tile1
    MUPEN_FLOAT4 fastClampMaxUV;   // xy = tile0, zw = tile1
    MUPEN_FLOAT4 texWrap;          // xy = tile0, zw = tile1
    MUPEN_FLOAT4 texInvWrap;       // xy = tile0, zw = tile1
    MUPEN_FLOAT4 texClamp;         // xy = tile0, zw = tile1
    MUPEN_FLOAT4 texWrapEn;        // xy = tile0, zw = tile1
    MUPEN_FLOAT4 texClampEn;       // xy = tile0, zw = tile1
    MUPEN_FLOAT4 texMirrorEn;      // xy = tile0, zw = tile1
    MUPEN_FLOAT4 texSize;          // xy = tile0, zw = tile1
    MUPEN_FLOAT4 cacheOffset;      // xy = tile0, zw = tile1

    // Integer control registers packed into int4s
    MUPEN_INT4   blendMux1;        // uBlendMux1
    MUPEN_INT4   blendMux2;        // uBlendMux2
    MUPEN_INT4   convertParams;    // uConvertParams (k0, k1, k2, k3)
    MUPEN_INT4   ctrl0;            // x = uForceBlendCycle1, y = uForceBlendCycle2, z = uAlphaCompareMode, w = uEnableAlphaTest
    MUPEN_INT4   ctrl1;            // x = uCvgXAlpha, y = uAlphaCvgSel, z = uDepthSource, w = uScreenSpaceTriangle
    MUPEN_INT4   ctrl2;            // x = uCvgDest, y = uBlendAlphaMode, z = uFogUsage, w = uRenderTarget
    MUPEN_INT4   ctrl3;            // x = uAlphaDitherMode, y = uColorDitherMode, z = uTextureFilterMode, w = uUseTexCoordBounds
    MUPEN_INT4   ctrl4;            // x = uFbMonochrome[0], y = uFbMonochrome[1], z = uFbFixedAlpha[0], w = uFbFixedAlpha[1]
    MUPEN_INT4   ctrl5;            // x = uMSTexEnabled[0], y = uMSTexEnabled[1], z = uMSAASamples, w = uTextureConvert
    MUPEN_INT4   ctrl6;            // x = uTextureFormat[0], y = uTextureFormat[1], z = uEnableLod, w = uMaxTile
    MUPEN_INT4   ctrl7;            // x = uNoAtlasTex, y = uTextureDetail, z = uClampMode, w = uEnableDepthCompare
    MUPEN_FLOAT4 extraFrag;        // x = uPolygonOffset, y = uGammaCorrectionLevel, z = uTexWidth, w = uTexHeight

    // Hardware lighting (8 lights, xyz + pad)
    MUPEN_FLOAT4 lightDirection[8];
    MUPEN_FLOAT4 lightColor[8];
};

// Metal vertex layout for GLideN64 SPVertex draws (packed tightly by CPU before draw)
struct alignas(16) N64MetalTriangleVertex {
    MUPEN_FLOAT4 position;   // x, y, z, w
    MUPEN_FLOAT4 color;      // r, g, b, a (or flat_r..a when flatColors)
    MUPEN_FLOAT4 modify;     // unpacked modify bytes (xy, z, st, rgba) as float4
    MUPEN_FLOAT4 uvBary;     // xy = (s, t), zw = (bc0, bc1)
};

// Metal vertex layout for GLideN64 RectVertex draws
struct alignas(16) N64MetalRectVertex {
    MUPEN_FLOAT4 position;   // x, y, z, w
    MUPEN_FLOAT4 uv01;       // xy = (s0, t0), zw = (s1, t1)
    MUPEN_FLOAT4 baryPad;    // xy = (bc0, bc1), zw = (0, 0)
};

// Special shader small uniform block (buffer index 1 for n64_core.metal special shaders)
struct alignas(16) N64SpecialUniforms {
    MUPEN_FLOAT4 color;          // uFogColor / uColor / clear color
    MUPEN_FLOAT4 params0;        // x = uGammaCorrectionLevel, y = uPrimDepth, z = uEnableAlphaTest, w = is3Point
    MUPEN_FLOAT4 params1;        // xy = uVertexOffset, zw = uTextureSize
    MUPEN_FLOAT4 srcDstRect;     // unused / blit uv rect (u0, v0, u1, v1)
};

#undef MUPEN_FLOAT2
#undef MUPEN_FLOAT4
#undef MUPEN_INT2
#undef MUPEN_INT4

#endif // MUPEN_METAL_UNIFORMS_H
