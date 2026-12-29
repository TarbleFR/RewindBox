// Copyright 2026 RewindBox
// Licensed under GPL-2.0-or-later.
//
// Precompiled Apple Metal 3.0 shaders for GLideN64 native rendering:
//   - All 4 GLideN64 Combiner vertex shaders (Triangle, TexturedTriangle, Rect, TexturedRect)
//   - GLideN64 Special shaders:
//       * TexrectUpscaleCopy (Standard + Hybrid anti-aliased pixel filter)
//       * TexrectDownscaleCopy
//       * TexrectColorAndDepthUpscaleCopy & DownscaleCopy
//       * TexrectDrawerDraw (3-Point & Bilinear with sentinel alpha discard) & Clear
//       * GammaCorrection
//       * FXAA
//       * DepthFog (ShadowMap with ZLUT + Palette TLUT)
//       * TextDrawer
//       * Blit (color & depth), Clear quad

#include <metal_stdlib>
using namespace metal;

#include "../rhi_metal/metal_Uniforms.h"

constant float kScreenSizeDims = 640.0;

struct N64CombinerVSOut {
    float4 position          [[position]];
    float4 shadeColor        [[user(loc0)]];
    float4 shadeColorNoPersp [[user(loc1), center_no_perspective]];
    float2 texCoord          [[user(loc2)]];
    float2 lodTexCoord       [[user(loc3)]];
    float  numLights         [[user(loc4)]];
    float  zCoord            [[user(loc5), center_no_perspective]];
    float  clipDist          [[clip_distance]][1];
};

// Converts OpenGL NDC position (x,y in [-w,w], z in [-w,w]) to Metal clip space:
//   - Negates Y so N64 scanline 0 lands at texture row 0 (matching GL FBO row 0)
//   - Maps Z from [-w, +w] to [0, +w] so in.position.z == (gl_z/gl_w)*0.5 + 0.5
static inline float4 glNdcToMetalClip(float4 pos, int clampMode, thread float& outClipDist, thread float& outZCoord) {
    outZCoord = (pos.w != 0.0f) ? (pos.z / pos.w) : 0.0f;
    // Near/far clip distance when NoNearPlaneClipping (clampMode == 1)
    outClipDist = (clampMode == 1) ? (pos.w - pos.z) : 1.0f;
    float4 m = pos;
    m.y = -m.y;
    m.z = 0.5f * (pos.z + pos.w);
    return m;
}

vertex N64CombinerVSOut n64_vs_triangle(
    uint vid [[vertex_id]],
    const device N64MetalTriangleVertex* verts [[buffer(0)]],
    constant N64VertexUniforms& u [[buffer(1)]])
{
    N64MetalTriangleVertex v = verts[vid];
    N64CombinerVSOut out;

    float4 pos = v.position;
    float4 col = v.color;
    float  nLights = u.extra0.x;

    if (v.modify.x != 0.0f) {
        pos.xy *= pos.w;
    } else {
        pos.xy = pos.xy * u.vTransScale.zw + u.vTransScale.xy * pos.ww;
        pos.xy = floor(pos.xy * 4.0f) * 0.25f;
        pos.xy = pos.xy * u.adjustTransScale.zw + pos.ww * u.adjustTransScale.xy;
    }
    if (v.modify.y != 0.0f) {
        pos.z *= pos.w;
    }
    if (v.modify.w != 0.0f) {
        nLights = 0.0f;
    }

    int fogUsage = u.flags0.x;
    if (fogUsage > 0) {
        float fp;
        if (v.position.z < -v.position.w && v.modify.y == 0.0f) {
            fp = -u.fogAndTexScale.x + u.fogAndTexScale.y;
        } else {
            fp = (v.position.z / v.position.w) * u.fogAndTexScale.x + u.fogAndTexScale.y;
        }
        fp = clamp(fp, 0.0f, 1.0f);
        if (fogUsage == 1) {
            col.a = fp;
        } else {
            col.rgb = float3(fp);
        }
    }

    pos.xy += u.screenAndOffset.zw * pos.ww;
    pos.xy -= float2(0.5f * kScreenSizeDims) * pos.ww;
    pos.xy /= float2(0.5f * kScreenSizeDims);

    float clipD = 1.0f;
    float zC = 0.0f;
    out.position = glNdcToMetalClip(pos, u.flags0.z, clipD, zC);
    out.clipDist[0] = clipD;
    out.zCoord = zC;
    out.shadeColor = col;
    out.shadeColorNoPersp = col;
    out.texCoord = float2(0.0f);
    out.lodTexCoord = float2(0.0f);
    out.numLights = nLights;
    return out;
}

vertex N64CombinerVSOut n64_vs_textured_triangle(
    uint vid [[vertex_id]],
    const device N64MetalTriangleVertex* verts [[buffer(0)]],
    constant N64VertexUniforms& u [[buffer(1)]])
{
    N64MetalTriangleVertex v = verts[vid];
    N64CombinerVSOut out;

    float4 pos = v.position;
    float4 col = v.color;
    float2 tc = v.uvBary.xy * u.fogAndTexScale.zw;
    if (u.flags0.y == 0 && v.modify.z == 0.0f) {
        tc *= 0.5f;
    }
    float nLights = u.extra0.x;

    if (v.modify.x != 0.0f) {
        pos.xy *= pos.w;
    } else {
        pos.xy = pos.xy * u.vTransScale.zw + u.vTransScale.xy * pos.ww;
        pos.xy = floor(pos.xy * 4.0f) * 0.25f;
        pos.xy = pos.xy * u.adjustTransScale.zw + pos.ww * u.adjustTransScale.xy;
    }
    if (v.modify.y != 0.0f) {
        pos.z *= pos.w;
    }
    if (v.modify.w != 0.0f) {
        nLights = 0.0f;
    }

    int fogUsage = u.flags0.x;
    if (fogUsage > 0) {
        float fp;
        if (v.position.z < -v.position.w && v.modify.y == 0.0f) {
            fp = -u.fogAndTexScale.x + u.fogAndTexScale.y;
        } else {
            fp = (v.position.z / v.position.w) * u.fogAndTexScale.x + u.fogAndTexScale.y;
        }
        fp = clamp(fp, 0.0f, 1.0f);
        if (fogUsage == 1) {
            col.a = fp;
        } else {
            col.rgb = float3(fp);
        }
    }

    pos.xy += u.screenAndOffset.zw * pos.ww;
    pos.xy -= float2(0.5f * kScreenSizeDims) * pos.ww;
    pos.xy /= float2(0.5f * kScreenSizeDims);

    float clipD = 1.0f;
    float zC = 0.0f;
    out.position = glNdcToMetalClip(pos, u.flags0.z, clipD, zC);
    out.clipDist[0] = clipD;
    out.zCoord = zC;
    out.shadeColor = col;
    out.shadeColorNoPersp = col;
    out.texCoord = tc;
    out.lodTexCoord = tc;
    out.numLights = nLights;
    return out;
}

vertex N64CombinerVSOut n64_vs_rect(
    uint vid [[vertex_id]],
    const device N64MetalRectVertex* verts [[buffer(0)]],
    constant N64VertexUniforms& u [[buffer(1)]])
{
    N64MetalRectVertex v = verts[vid];
    N64CombinerVSOut out;

    float4 pos = v.position;
    pos.xy += u.screenAndOffset.zw * pos.ww;
    pos.xy -= float2(0.5f * kScreenSizeDims) * pos.ww;
    pos.xy /= float2(0.5f * kScreenSizeDims);

    float clipD = 1.0f;
    float zC = 0.0f;
    out.position = glNdcToMetalClip(pos, u.flags0.z, clipD, zC);
    out.clipDist[0] = clipD;
    out.zCoord = zC;
    out.shadeColor = u.rectColor;
    out.shadeColorNoPersp = u.rectColor;
    out.texCoord = float2(0.0f);
    out.lodTexCoord = float2(0.0f);
    out.numLights = 0.0f;
    return out;
}

vertex N64CombinerVSOut n64_vs_textured_rect(
    uint vid [[vertex_id]],
    const device N64MetalRectVertex* verts [[buffer(0)]],
    constant N64VertexUniforms& u [[buffer(1)]])
{
    N64MetalRectVertex v = verts[vid];
    N64CombinerVSOut out;

    float4 pos = v.position;
    pos.xy += u.screenAndOffset.zw * pos.ww;
    pos.xy -= float2(0.5f * kScreenSizeDims) * pos.ww;
    pos.xy /= float2(0.5f * kScreenSizeDims);

    float clipD = 1.0f;
    float zC = 0.0f;
    out.position = glNdcToMetalClip(pos, u.flags0.z, clipD, zC);
    out.clipDist[0] = clipD;
    out.zCoord = zC;
    out.shadeColor = u.rectColor;
    out.shadeColorNoPersp = u.rectColor;
    out.texCoord = v.uv01.xy;
    out.lodTexCoord = v.uv01.xy;
    out.numLights = 0.0f;
    return out;
}

// ============================================================================
// GLideN64 Special Shaders (Precompiled in default.metallib)
// ============================================================================

struct SpecialRectVSOut {
    float4 position [[position]];
    float2 uv;
};

// Direct NDC rect vertex shader (used by CopyRect, Gamma, FXAA, TexrectDrawerDraw, TextDrawer)
vertex SpecialRectVSOut n64_special_vs_ndc_rect(
    uint vid [[vertex_id]],
    const device N64MetalRectVertex* verts [[buffer(0)]])
{
    N64MetalRectVertex v = verts[vid];
    SpecialRectVSOut out;
    out.position = float4(v.position.x, -v.position.y, 0.5f * (v.position.z + v.position.w), v.position.w);
    out.uv = v.uv01.xy;
    return out;
}

// Screen-space 640-unit rect vertex shader (used by DepthFog / ShadowMap)
vertex SpecialRectVSOut n64_special_vs_screen_rect(
    uint vid [[vertex_id]],
    const device N64MetalRectVertex* verts [[buffer(0)]],
    constant N64SpecialUniforms& u [[buffer(1)]])
{
    N64MetalRectVertex v = verts[vid];
    float4 pos = v.position;
    pos.xy += u.params1.xy * pos.ww;
    pos.xy -= float2(0.5f * kScreenSizeDims) * pos.ww;
    pos.xy /= float2(0.5f * kScreenSizeDims);
    SpecialRectVSOut out;
    out.position = float4(pos.x, -pos.y, 0.5f * (pos.z + pos.w), pos.w);
    out.uv = v.uv01.xy;
    return out;
}

// Fullscreen triangle for internal Metal blits & clears
vertex SpecialRectVSOut n64_special_vs_blit(
    uint vid [[vertex_id]],
    constant N64SpecialUniforms& u [[buffer(1)]])
{
    // 4-vertex triangle strip covering [-1, 1] with custom UV rect
    const float2 pos[4] = {
        float2(-1.0f,  1.0f),
        float2( 1.0f,  1.0f),
        float2(-1.0f, -1.0f),
        float2( 1.0f, -1.0f),
    };
    const float2 uvs[4] = {
        float2(u.srcDstRect.x, u.srcDstRect.y),
        float2(u.srcDstRect.z, u.srcDstRect.y),
        float2(u.srcDstRect.x, u.srcDstRect.w),
        float2(u.srcDstRect.z, u.srcDstRect.w),
    };
    SpecialRectVSOut out;
    out.position = float4(pos[vid], 0.0f, 1.0f);
    out.uv = uvs[vid];
    return out;
}

// Solid color fill for scissored / mid-pass clears
fragment float4 n64_special_fs_clear(
    SpecialRectVSOut in [[stage_in]],
    constant N64SpecialUniforms& u [[buffer(1)]])
{
    return u.color;
}

// Direct texture copy (DownscaleCopy / standard UpscaleCopy / Blit)
fragment float4 n64_special_fs_copy(
    SpecialRectVSOut in [[stage_in]],
    texture2d<float> tex0 [[texture(0)]],
    sampler samp0 [[sampler(0)]])
{
    return tex0.sample(samp0, in.uv);
}

// Hybrid sharp-pixel upscale filter (GLideN64 enableHybridFilter)
static inline float4 sampleHybrid(texture2d<float> tex0, sampler samp0, float2 uv) {
    float2 texSize = float2(tex0.get_width(), tex0.get_height());
    float2 denormUV = uv * texSize - 0.5f;
    float2 lowCorner = floor(denormUV);
    float2 ratio = denormUV - lowCorner;
    float2 fragSize = fwidth(denormUV) * 0.5f;

    float gt1s = step(1.0f, fragSize.x);
    float rs = min(fragSize.x, 0.5f);
    ratio.x = ratio.x * gt1s + smoothstep(0.5f - rs, 0.5f + rs, ratio.x) * (1.0f - gt1s);

    float gt1t = step(1.0f, fragSize.y);
    float rt = min(fragSize.y, 0.5f);
    ratio.y = ratio.y * gt1t + smoothstep(0.5f - rt, 0.5f + rt, ratio.y) * (1.0f - gt1t);

    float2 newUV = (lowCorner + ratio + 0.5f) / texSize;
    return tex0.sample(samp0, newUV);
}

fragment float4 n64_special_fs_upscale_hybrid(
    SpecialRectVSOut in [[stage_in]],
    texture2d<float> tex0 [[texture(0)]],
    sampler samp0 [[sampler(0)]])
{
    return sampleHybrid(tex0, samp0, in.uv);
}

struct ColorDepthOut {
    float4 color [[color(0)]];
    float  depth [[depth(any)]];
};

fragment ColorDepthOut n64_special_fs_copy_color_depth(
    SpecialRectVSOut in [[stage_in]],
    texture2d<float> tex0 [[texture(0)]],
    texture2d<float> tex1 [[texture(1)]],
    sampler samp0 [[sampler(0)]],
    sampler samp1 [[sampler(1)]])
{
    ColorDepthOut o;
    o.color = tex0.sample(samp0, in.uv);
    o.depth = tex1.sample(samp1, in.uv).r;
    return o;
}

fragment ColorDepthOut n64_special_fs_upscale_hybrid_color_depth(
    SpecialRectVSOut in [[stage_in]],
    texture2d<float> tex0 [[texture(0)]],
    texture2d<float> tex1 [[texture(1)]],
    sampler samp0 [[sampler(0)]],
    sampler samp1 [[sampler(1)]])
{
    ColorDepthOut o;
    o.color = sampleHybrid(tex0, samp0, in.uv);
    o.depth = tex1.sample(samp1, in.uv).r;
    return o;
}

// MSAA resolve blit (for blitFramebuffers when src is multisampled)
fragment float4 n64_special_fs_resolve_msaa(
    SpecialRectVSOut in [[stage_in]],
    texture2d_ms<float> texMS [[texture(0)]])
{
    uint2 coord = uint2(clamp(in.uv * float2(texMS.get_width(), texMS.get_height()),
                              float2(0.0f),
                              float2(texMS.get_width() - 1, texMS.get_height() - 1)));
    uint samples = texMS.get_num_samples();
    float4 acc = float4(0.0f);
    for (uint i = 0; i < samples; ++i) {
        acc += texMS.read(coord, i);
    }
    return acc / float(max(samples, 1u));
}

// TexrectDrawer Clear (sentinel color 4/255, 2/255, 1/255, 0)
fragment float4 n64_special_fs_texrect_clear(SpecialRectVSOut in [[stage_in]]) {
    return float4(4.0f / 255.0f, 2.0f / 255.0f, 1.0f / 255.0f, 0.0f);
}

static inline bool isSentinelColor(float4 c) {
    float4 ref = float4(4.0f / 255.0f, 2.0f / 255.0f, 1.0f / 255.0f, 0.0f);
    return all(abs(c - ref) < float4(0.001f));
}

static inline float4 evalTexrectDraw(
    SpecialRectVSOut in,
    constant N64SpecialUniforms& u,
    texture2d<float> tex0,
    sampler samp0)
{
    float4 c = tex0.sample(samp0, in.uv);
    if (isSentinelColor(c)) discard_fragment();
    if (u.params0.z > 0.5f && !(c.a > 0.0f)) discard_fragment();

    float2 texSize = float2(tex0.get_width(), tex0.get_height());
    float2 offset = fract(in.uv * texSize - float2(0.5f));
    offset -= step(1.0f, offset.x + offset.y);

    if (u.params0.w > 0.5f) {
        float4 c0 = tex0.sample(samp0, in.uv - offset / texSize);
        if (isSentinelColor(c0)) c0 = c;
        float4 c1 = tex0.sample(samp0, in.uv - float2(offset.x - sign(offset.x), offset.y) / texSize);
        if (isSentinelColor(c1)) c1 = c;
        float4 c2 = tex0.sample(samp0, in.uv - float2(offset.x, offset.y - sign(offset.y)) / texSize);
        if (isSentinelColor(c2)) c2 = c;
        return c0 + abs(offset.x) * (c1 - c0) + abs(offset.y) * (c2 - c0);
    }
    float4 p0q0 = tex0.sample(samp0, in.uv - offset / texSize);
    if (isSentinelColor(p0q0)) p0q0 = c;
    float4 p1q0 = tex0.sample(samp0, in.uv - float2(offset.x - sign(offset.x), offset.y) / texSize);
    if (isSentinelColor(p1q0)) p1q0 = c;
    float4 p0q1 = tex0.sample(samp0, in.uv - float2(offset.x, offset.y - sign(offset.y)) / texSize);
    if (isSentinelColor(p0q1)) p0q1 = c;
    float4 p1q1 = tex0.sample(samp0, in.uv - float2(offset.x - sign(offset.x), offset.y - sign(offset.y)) / texSize);
    if (isSentinelColor(p1q1)) p1q1 = c;
    float2 f = abs(offset);
    return mix(mix(p0q0, p1q0, f.x), mix(p0q1, p1q1, f.x), f.y);
}

// TexrectDrawer Draw — color-only variant (no depth attachment)
fragment float4 n64_special_fs_texrect_draw_color(
    SpecialRectVSOut in [[stage_in]],
    constant N64SpecialUniforms& u [[buffer(1)]],
    texture2d<float> tex0 [[texture(0)]],
    sampler samp0 [[sampler(0)]])
{
    return evalTexrectDraw(in, u, tex0, samp0);
}

// TexrectDrawer Draw — color + primDepth variant
fragment ColorDepthOut n64_special_fs_texrect_draw(
    SpecialRectVSOut in [[stage_in]],
    constant N64SpecialUniforms& u [[buffer(1)]],
    texture2d<float> tex0 [[texture(0)]],
    sampler samp0 [[sampler(0)]])
{
    ColorDepthOut o;
    o.color = evalTexrectDraw(in, u, tex0, samp0);
    o.depth = u.params0.y;
    return o;
}

// GammaCorrection
fragment float4 n64_special_fs_gamma(
    SpecialRectVSOut in [[stage_in]],
    constant N64SpecialUniforms& u [[buffer(1)]],
    texture2d<float> tex0 [[texture(0)]],
    sampler samp0 [[sampler(0)]])
{
    float4 col = tex0.sample(samp0, in.uv);
    float invGamma = 1.0f / max(u.params0.x, 0.1f);
    col.rgb = pow(max(col.rgb, float3(0.0f)), float3(invGamma));
    return col;
}

// FXAA
fragment float4 n64_special_fs_fxaa(
    SpecialRectVSOut in [[stage_in]],
    constant N64SpecialUniforms& u [[buffer(1)]],
    texture2d<float> tex0 [[texture(0)]],
    sampler samp0 [[sampler(0)]])
{
    float2 invSz = 1.0f / max(u.params1.zw, float2(1.0f));
    float3 rgbNW = tex0.sample(samp0, in.uv + float2(-1.0f, -1.0f) * invSz).rgb;
    float3 rgbNE = tex0.sample(samp0, in.uv + float2( 1.0f, -1.0f) * invSz).rgb;
    float3 rgbSW = tex0.sample(samp0, in.uv + float2(-1.0f,  1.0f) * invSz).rgb;
    float3 rgbSE = tex0.sample(samp0, in.uv + float2( 1.0f,  1.0f) * invSz).rgb;
    float4 rgbaM = tex0.sample(samp0, in.uv);
    float3 rgbM  = rgbaM.rgb;

    const float3 luma = float3(0.299f, 0.587f, 0.114f);
    float lumaNW = dot(rgbNW, luma);
    float lumaNE = dot(rgbNE, luma);
    float lumaSW = dot(rgbSW, luma);
    float lumaSE = dot(rgbSE, luma);
    float lumaM  = dot(rgbM,  luma);

    float lumaMin = min(lumaM, min(min(lumaNW, lumaNE), min(lumaSW, lumaSE)));
    float lumaMax = max(lumaM, max(max(lumaNW, lumaNE), max(lumaSW, lumaSE)));

    float2 dir;
    dir.x = -((lumaNW + lumaNE) - (lumaSW + lumaSE));
    dir.y =  ((lumaNW + lumaSW) - (lumaNE + lumaSE));

    float dirReduce = max((lumaNW + lumaNE + lumaSW + lumaSE) * (0.25f * (1.0f / 8.0f)), 1.0f / 128.0f);
    float rcpDirMin = 1.0f / (min(abs(dir.x), abs(dir.y)) + dirReduce);
    dir = clamp(dir * rcpDirMin, float2(-8.0f), float2(8.0f)) * invSz;

    float3 rgbA = 0.5f * (
        tex0.sample(samp0, in.uv + dir * (1.0f / 3.0f - 0.5f)).rgb +
        tex0.sample(samp0, in.uv + dir * (2.0f / 3.0f - 0.5f)).rgb);
    float3 rgbB = rgbA * 0.5f + 0.25f * (
        tex0.sample(samp0, in.uv + dir * -0.5f).rgb +
        tex0.sample(samp0, in.uv + dir *  0.5f).rgb);

    float lumaB = dot(rgbB, luma);
    float3 outRgb = (lumaB < lumaMin || lumaB > lumaMax) ? rgbA : rgbB;
    return float4(outRgb, rgbaM.a);
}

// DepthFog / ShadowMap (Beetle Adventure Racing / Duck Dodgers)
fragment float4 n64_special_fs_depth_fog(
    SpecialRectVSOut in [[stage_in]],
    constant N64SpecialUniforms& u [[buffer(1)]],
    texture2d<float> depthImage [[texture(0)]],
    texture2d<uint>  zlutImage  [[texture(3)]],
    texture2d<uint>  tlutImage  [[texture(4)]])
{
    uint2 coord = uint2(in.position.xy);
    coord = min(coord, uint2(depthImage.get_width() - 1, depthImage.get_height() - 1));
    float bufZ = depthImage.read(coord).r;
    int iZ = bufZ > 0.999f ? 262143 : int(floor(bufZ * 262143.0f));
    int y0 = clamp(iZ / 512, 0, 511);
    int x0 = clamp(iZ - 512 * y0, 0, 511);
    uint iN64z = zlutImage.read(uint2(x0, y0)).r;
    float n64z = clamp(float(iN64z) / 65532.0f, 0.0f, 1.0f);
    int idx = clamp(int(n64z * 255.0f), 0, 255);
    uint iAlpha = tlutImage.read(uint2(idx, 0)).r;
    float a = float(iAlpha >> 8) / 255.0f;
    return float4(u.color.rgb, a);
}

// TextDrawer
fragment float4 n64_special_fs_text(
    SpecialRectVSOut in [[stage_in]],
    constant N64SpecialUniforms& u [[buffer(1)]],
    texture2d<float> tex0 [[texture(0)]],
    sampler samp0 [[sampler(0)]])
{
    float r = tex0.sample(samp0, in.uv).r;
    return pow(max(r, 0.0f), 1.0f / 1.8f) * u.color;
}
