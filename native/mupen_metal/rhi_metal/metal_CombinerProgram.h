// Copyright 2026 RewindBox
// Licensed under GPL-2.0-or-later.
//
// Direct GLideN64 Combiner AST -> Apple Metal Shading Language (MSL 3.0)
// compiler and program wrapper (zero GLSL / zero OpenGL).

#ifndef MUPEN_METAL_COMBINER_PROGRAM_H
#define MUPEN_METAL_COMBINER_PROGRAM_H

#import <Metal/Metal.h>

#include <cstdint>
#include <string>
#include <vector>

#include <Combiner.h>
#include <CombinerKey.h>
#include <Graphics/CombinerProgram.h>

#include "metal_Uniforms.h"

namespace MupenMetal {

class MetalContextImpl;

enum class MetalVertexKind : uint8_t {
    Triangle         = 0,
    TexturedTriangle = 1,
    Rect             = 2,
    TexturedRect     = 3,
    SpecialNdcRect   = 4,
    SpecialScreenRect= 5,
    SpecialBlit      = 6,
};

// Base class shared by both dynamic Combiner programs and precompiled Special shaders
class MetalShaderBase {
public:
    virtual ~MetalShaderBase() = default;
    uint32_t shaderId() const { return m_shaderId; }
    MetalVertexKind vertexKind() const { return m_vertexKind; }
    id<MTLFunction> fragmentFunction() const { return m_fragFunc; }
    bool isSpecial() const { return m_isSpecial; }
    bool writesDepth() const { return m_writesDepth; }

protected:
    uint32_t m_shaderId = 0;
    MetalVertexKind m_vertexKind = MetalVertexKind::Triangle;
    id<MTLFunction> m_fragFunc = nil;
    bool m_isSpecial = false;
    bool m_writesDepth = false;
};

class MetalCombinerProgram final : public graphics::CombinerProgram, public MetalShaderBase {
public:
    MetalCombinerProgram(MetalContextImpl* ctx,
                         const CombinerKey& key,
                         uint32_t shaderId,
                         id<MTLFunction> fragFunc,
                         MetalVertexKind vertexKind,
                         uint32_t inputMask,
                         bool fastTex,
                         bool writesDepth);
    ~MetalCombinerProgram() override;

    void activate() override;
    void update(bool _force) override;

    const CombinerKey& getKey() const override { return m_key; }

    bool usesTexture() const override;
    bool usesTile(u32 _t) const override;
    bool usesShade() const override;
    bool usesLOD() const override;
    bool usesHwLighting() const override;

    bool getBinaryForm(std::vector<char>& _buffer) override { return false; }

    bool usesFastTex() const { return m_fastTex; }
    const N64VertexUniforms& vertexUniforms() const { return m_vUniforms; }
    const N64FragmentUniforms& fragmentUniforms() const { return m_fUniforms; }

    // Builds a native Metal 3.0 combiner program directly from GLideN64's Combiner AST.
    static MetalCombinerProgram* build(MetalContextImpl* ctx,
                                       Combiner& color,
                                       Combiner& alpha,
                                       const CombinerKey& key,
                                       uint32_t nextShaderId);

private:
    MetalContextImpl* m_ctx = nullptr;
    CombinerKey m_key;
    uint32_t m_inputMask = 0;
    bool m_fastTex = false;
    N64VertexUniforms m_vUniforms{};
    N64FragmentUniforms m_fUniforms{};
};

} // namespace MupenMetal

#endif // MUPEN_METAL_COMBINER_PROGRAM_H
