// Copyright 2026 RewindBox
// Licensed under GPL-2.0-or-later.
//
// Precompiled Apple Metal 3.0 special shader programs for GLideN64.

#import "metal_SpecialShaders.h"
#import "metal_ContextImpl.h"

#include <cstring>
#include <Config.h>
#include <FrameBuffer.h>
#include <PaletteTexture.h>
#include <RSP.h>
#include <VI.h>
#include <gDP.h>
#include <Graphics/Context.h>
#include <Graphics/Parameters.h>

namespace MupenMetal {

MetalSpecialShaderProgram::MetalSpecialShaderProgram(MetalContextImpl* ctx,
                                                     SpecialShaderKind kind,
                                                     uint32_t shaderId,
                                                     id<MTLFunction> fragFunc,
                                                     MetalVertexKind vertexKind,
                                                     bool writesDepth)
    : m_ctx(ctx)
    , m_kind(kind) {
    m_shaderId = shaderId;
    m_fragFunc = fragFunc;
    m_vertexKind = vertexKind;
    m_isSpecial = true;
    m_writesDepth = writesDepth;
    std::memset(&m_uniforms, 0, sizeof(m_uniforms));
    m_uniforms.params0 = simd_make_float4(1.0f, 0.0f, 0.0f, 0.0f);
    if (m_ctx && fragFunc) {
        m_ctx->registerShaderEntry(shaderId, fragFunc, writesDepth ? fragFunc : nil, vertexKind);
    }
}

void MetalSpecialShaderProgram::activate() {
    gDP.changed |= CHANGED_COMBINE;
    switch (m_kind) {
        case SpecialShaderKind::DepthFog: {
            m_uniforms.color = simd_make_float4(gDP.fogColor.r, gDP.fogColor.g, gDP.fogColor.b, gDP.fogColor.a);
            const bool isNativeRes = (config.frameBufferEmulation.nativeResFactor == 1 && config.video.multisampling == 0);
            const float vtxOff = isNativeRes ? 0.5f : 0.0f;
            m_uniforms.params1 = simd_make_float4(vtxOff, vtxOff, 0.0f, 0.0f);
            gfxContext.setBlending(graphics::blend::SRC_ALPHA, graphics::blend::ONE_MINUS_SRC_ALPHA);
            g_paletteTexture.update();
            break;
        }
        case SpecialShaderKind::GammaCorrection: {
            const float gamma = config.gammaCorrection.force != 0
                ? config.gammaCorrection.level
                : 2.0f;
            m_uniforms.params0 = simd_make_float4(gamma, 0.0f, 0.0f, 0.0f);
            break;
        }
        case SpecialShaderKind::FXAA: {
            FrameBuffer* pBuf = frameBufferList().findBuffer(*REG.VI_ORIGIN & 0xffffffu);
            float w = 640.0f, h = 480.0f;
            if (pBuf && pBuf->m_pTexture) {
                w = float(pBuf->m_pTexture->width);
                h = float(pBuf->m_pTexture->height);
            }
            m_uniforms.params1 = simd_make_float4(0.0f, 0.0f, w, h);
            break;
        }
        default:
            break;
    }
    if (m_ctx) {
        m_ctx->setActiveSpecial(this, m_uniforms);
    }
}

MetalTexrectDrawerShaderProgram::MetalTexrectDrawerShaderProgram(MetalContextImpl* ctx,
                                                                 uint32_t shaderId,
                                                                 id<MTLFunction> fragFunc,
                                                                 bool writesDepth)
    : m_ctx(ctx) {
    m_shaderId = shaderId;
    m_fragFunc = fragFunc;
    m_vertexKind = MetalVertexKind::SpecialNdcRect;
    m_isSpecial = true;
    m_writesDepth = writesDepth;
    std::memset(&m_uniforms, 0, sizeof(m_uniforms));
    if (m_ctx && fragFunc) {
        m_ctx->registerShaderEntry(shaderId, fragFunc, writesDepth ? fragFunc : nil, m_vertexKind);
    }
}

void MetalTexrectDrawerShaderProgram::setTextureSize(u32 _width, u32 _height) {
    m_texWidth = _width;
    m_texHeight = _height;
    m_uniforms.params1 = simd_make_float4(0.0f, 0.0f, float(_width), float(_height));
}

void MetalTexrectDrawerShaderProgram::setEnableAlphaTest(int _enable) {
    m_enableAlphaTest = _enable;
}

void MetalTexrectDrawerShaderProgram::activate() {
    gDP.changed |= CHANGED_COMBINE;
    const float primZ = (gDP.otherMode.depthSource == G_ZS_PRIM) ? gDP.primDepth.z : 0.0f;
    const float is3Pt = (config.texture.bilinearMode == BILINEAR_3POINT) ? 1.0f : 0.0f;
    m_uniforms.params0 = simd_make_float4(1.0f, primZ, m_enableAlphaTest ? 1.0f : 0.0f, is3Pt);
    m_uniforms.params1 = simd_make_float4(0.0f, 0.0f, float(m_texWidth), float(m_texHeight));
    if (m_ctx) {
        m_ctx->setActiveSpecial(this, m_uniforms);
    }
}

MetalTextDrawerShaderProgram::MetalTextDrawerShaderProgram(MetalContextImpl* ctx,
                                                           uint32_t shaderId,
                                                           id<MTLFunction> fragFunc)
    : m_ctx(ctx) {
    m_shaderId = shaderId;
    m_fragFunc = fragFunc;
    m_vertexKind = MetalVertexKind::SpecialNdcRect;
    m_isSpecial = true;
    m_writesDepth = false;
    std::memset(&m_uniforms, 0, sizeof(m_uniforms));
    m_uniforms.color = simd_make_float4(1.0f, 1.0f, 1.0f, 1.0f);
    if (m_ctx && fragFunc) {
        m_ctx->registerShaderEntry(shaderId, fragFunc, nil, m_vertexKind);
    }
}

void MetalTextDrawerShaderProgram::setTextColor(float* _color) {
    if (_color) {
        m_uniforms.color = simd_make_float4(_color[0], _color[1], _color[2], _color[3]);
    }
}

void MetalTextDrawerShaderProgram::activate() {
    gDP.changed |= CHANGED_COMBINE;
    if (m_ctx) {
        m_ctx->setActiveSpecial(this, m_uniforms);
    }
}

} // namespace MupenMetal
