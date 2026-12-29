// Copyright 2026 RewindBox
// Licensed under GPL-2.0-or-later.
//
// Precompiled Apple Metal 3.0 implementations of GLideN64 special shader programs
// (TexrectDrawer, Upscale/Downscale Copy, Color+Depth Copy, GammaCorrection,
//  FXAA, DepthFog/ShadowMap, TextDrawer).

#ifndef MUPEN_METAL_SPECIAL_SHADERS_H
#define MUPEN_METAL_SPECIAL_SHADERS_H

#import <Metal/Metal.h>

#include <Graphics/ShaderProgram.h>
#include "metal_CombinerProgram.h"
#include "metal_Uniforms.h"

namespace MupenMetal {

class MetalContextImpl;

enum class SpecialShaderKind : uint8_t {
    DepthFog = 0,
    TexrectDrawerDraw,
    TexrectDrawerClear,
    TexrectUpscaleCopy,
    TexrectColorAndDepthUpscaleCopy,
    TexrectDownscaleCopy,
    TexrectColorAndDepthDownscaleCopy,
    GammaCorrection,
    FXAA,
    TextDrawer,
};

class MetalSpecialShaderProgram : public graphics::ShaderProgram, public MetalShaderBase {
public:
    MetalSpecialShaderProgram(MetalContextImpl* ctx,
                              SpecialShaderKind kind,
                              uint32_t shaderId,
                              id<MTLFunction> fragFunc,
                              MetalVertexKind vertexKind,
                              bool writesDepth);
    ~MetalSpecialShaderProgram() override = default;

    void activate() override;
    SpecialShaderKind kind() const { return m_kind; }
    const N64SpecialUniforms& specialUniforms() const { return m_uniforms; }

protected:
    MetalContextImpl* m_ctx = nullptr;
    SpecialShaderKind m_kind;
    N64SpecialUniforms m_uniforms{};
};

class MetalTexrectDrawerShaderProgram final : public graphics::TexrectDrawerShaderProgram, public MetalShaderBase {
public:
    MetalTexrectDrawerShaderProgram(MetalContextImpl* ctx,
                                    uint32_t shaderId,
                                    id<MTLFunction> fragFunc,
                                    bool writesDepth);
    ~MetalTexrectDrawerShaderProgram() override = default;

    void activate() override;
    void setTextureSize(u32 _width, u32 _height) override;
    void setEnableAlphaTest(int _enable) override;
    const N64SpecialUniforms& specialUniforms() const { return m_uniforms; }

private:
    MetalContextImpl* m_ctx = nullptr;
    N64SpecialUniforms m_uniforms{};
    u32 m_texWidth = 1;
    u32 m_texHeight = 1;
    int m_enableAlphaTest = 0;
};

class MetalTextDrawerShaderProgram final : public graphics::TextDrawerShaderProgram, public MetalShaderBase {
public:
    MetalTextDrawerShaderProgram(MetalContextImpl* ctx,
                                 uint32_t shaderId,
                                 id<MTLFunction> fragFunc);
    ~MetalTextDrawerShaderProgram() override = default;

    void activate() override;
    void setTextColor(float* _color) override;
    const N64SpecialUniforms& specialUniforms() const { return m_uniforms; }

private:
    MetalContextImpl* m_ctx = nullptr;
    N64SpecialUniforms m_uniforms{};
};

} // namespace MupenMetal

#endif // MUPEN_METAL_SPECIAL_SHADERS_H
