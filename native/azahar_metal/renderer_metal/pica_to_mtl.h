// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#pragma once

#include "common/assert.h"
#include "common/logging/log.h"
#include "common/vector_math.h"
#include "video_core/pica/regs_framebuffer.h"
#include "video_core/pica/regs_pipeline.h"
#include "video_core/pica/regs_rasterizer.h"
#include "video_core/pica/regs_texturing.h"
#include "video_core/rasterizer_cache/pixel_format.h"

#ifdef __OBJC__
#import <Metal/Metal.h>

namespace Metal::PicaToMTL {

inline MTLBlendOperation BlendEquation(Pica::FramebufferRegs::BlendEquation eq) {
    switch (eq) {
    case Pica::FramebufferRegs::BlendEquation::Add:
        return MTLBlendOperationAdd;
    case Pica::FramebufferRegs::BlendEquation::Subtract:
        return MTLBlendOperationSubtract;
    case Pica::FramebufferRegs::BlendEquation::ReverseSubtract:
        return MTLBlendOperationReverseSubtract;
    case Pica::FramebufferRegs::BlendEquation::Min:
        return MTLBlendOperationMin;
    case Pica::FramebufferRegs::BlendEquation::Max:
        return MTLBlendOperationMax;
    default:
        return MTLBlendOperationAdd;
    }
}

inline MTLBlendFactor BlendFunc(Pica::FramebufferRegs::BlendFactor factor) {
    switch (factor) {
    case Pica::FramebufferRegs::BlendFactor::Zero:
        return MTLBlendFactorZero;
    case Pica::FramebufferRegs::BlendFactor::One:
        return MTLBlendFactorOne;
    case Pica::FramebufferRegs::BlendFactor::SourceColor:
        return MTLBlendFactorSourceColor;
    case Pica::FramebufferRegs::BlendFactor::OneMinusSourceColor:
        return MTLBlendFactorOneMinusSourceColor;
    case Pica::FramebufferRegs::BlendFactor::DestColor:
        return MTLBlendFactorDestinationColor;
    case Pica::FramebufferRegs::BlendFactor::OneMinusDestColor:
        return MTLBlendFactorOneMinusDestinationColor;
    case Pica::FramebufferRegs::BlendFactor::SourceAlpha:
        return MTLBlendFactorSourceAlpha;
    case Pica::FramebufferRegs::BlendFactor::OneMinusSourceAlpha:
        return MTLBlendFactorOneMinusSourceAlpha;
    case Pica::FramebufferRegs::BlendFactor::DestAlpha:
        return MTLBlendFactorDestinationAlpha;
    case Pica::FramebufferRegs::BlendFactor::OneMinusDestAlpha:
        return MTLBlendFactorOneMinusDestinationAlpha;
    case Pica::FramebufferRegs::BlendFactor::ConstantColor:
        return MTLBlendFactorBlendColor;
    case Pica::FramebufferRegs::BlendFactor::OneMinusConstantColor:
        return MTLBlendFactorOneMinusBlendColor;
    case Pica::FramebufferRegs::BlendFactor::ConstantAlpha:
        return MTLBlendFactorBlendAlpha;
    case Pica::FramebufferRegs::BlendFactor::OneMinusConstantAlpha:
        return MTLBlendFactorOneMinusBlendAlpha;
    case Pica::FramebufferRegs::BlendFactor::SourceAlphaSaturate:
        return MTLBlendFactorSourceAlphaSaturated;
    default:
        return MTLBlendFactorOne;
    }
}

inline MTLCompareFunction CompareFunc(Pica::FramebufferRegs::CompareFunc func) {
    switch (func) {
    case Pica::FramebufferRegs::CompareFunc::Never:
        return MTLCompareFunctionNever;
    case Pica::FramebufferRegs::CompareFunc::Always:
        return MTLCompareFunctionAlways;
    case Pica::FramebufferRegs::CompareFunc::Equal:
        return MTLCompareFunctionEqual;
    case Pica::FramebufferRegs::CompareFunc::NotEqual:
        return MTLCompareFunctionNotEqual;
    case Pica::FramebufferRegs::CompareFunc::LessThan:
        return MTLCompareFunctionLess;
    case Pica::FramebufferRegs::CompareFunc::LessThanOrEqual:
        return MTLCompareFunctionLessEqual;
    case Pica::FramebufferRegs::CompareFunc::GreaterThan:
        return MTLCompareFunctionGreater;
    case Pica::FramebufferRegs::CompareFunc::GreaterThanOrEqual:
        return MTLCompareFunctionGreaterEqual;
    default:
        return MTLCompareFunctionAlways;
    }
}

inline MTLStencilOperation StencilOp(Pica::FramebufferRegs::StencilAction action) {
    switch (action) {
    case Pica::FramebufferRegs::StencilAction::Keep:
        return MTLStencilOperationKeep;
    case Pica::FramebufferRegs::StencilAction::Zero:
        return MTLStencilOperationZero;
    case Pica::FramebufferRegs::StencilAction::Replace:
        return MTLStencilOperationReplace;
    case Pica::FramebufferRegs::StencilAction::Increment:
        return MTLStencilOperationIncrementClamp;
    case Pica::FramebufferRegs::StencilAction::Decrement:
        return MTLStencilOperationDecrementClamp;
    case Pica::FramebufferRegs::StencilAction::Invert:
        return MTLStencilOperationInvert;
    case Pica::FramebufferRegs::StencilAction::IncrementWrap:
        return MTLStencilOperationIncrementWrap;
    case Pica::FramebufferRegs::StencilAction::DecrementWrap:
        return MTLStencilOperationDecrementWrap;
    default:
        return MTLStencilOperationKeep;
    }
}

inline MTLSamplerMinMagFilter TextureFilterMode(
    Pica::TexturingRegs::TextureConfig::TextureFilter mode) {
    switch (mode) {
    case Pica::TexturingRegs::TextureConfig::TextureFilter::Linear:
        return MTLSamplerMinMagFilterLinear;
    case Pica::TexturingRegs::TextureConfig::TextureFilter::Nearest:
    default:
        return MTLSamplerMinMagFilterNearest;
    }
}

inline MTLSamplerMipFilter TextureMipFilterMode(
    Pica::TexturingRegs::TextureConfig::TextureFilter mode) {
    switch (mode) {
    case Pica::TexturingRegs::TextureConfig::TextureFilter::Linear:
        return MTLSamplerMipFilterLinear;
    case Pica::TexturingRegs::TextureConfig::TextureFilter::Nearest:
    default:
        return MTLSamplerMipFilterNearest;
    }
}

inline MTLSamplerAddressMode WrapMode(Pica::TexturingRegs::TextureConfig::WrapMode mode) {
    switch (mode) {
    case Pica::TexturingRegs::TextureConfig::WrapMode::ClampToEdge:
    case Pica::TexturingRegs::TextureConfig::WrapMode::ClampToEdge2:
    case Pica::TexturingRegs::TextureConfig::WrapMode::ClampToBorder:
    case Pica::TexturingRegs::TextureConfig::WrapMode::ClampToBorder2:
        // Custom border colors are emulated in MSL (has_custom_border_color = false),
        // so ClampToEdge avoids hardware ClampToBorderColor restrictions on Apple GPUs.
        return MTLSamplerAddressModeClampToEdge;
    case Pica::TexturingRegs::TextureConfig::WrapMode::Repeat:
    case Pica::TexturingRegs::TextureConfig::WrapMode::Repeat2:
        return MTLSamplerAddressModeRepeat;
    case Pica::TexturingRegs::TextureConfig::WrapMode::MirroredRepeat:
        return MTLSamplerAddressModeMirrorRepeat;
    default:
        return MTLSamplerAddressModeRepeat;
    }
}

inline MTLPrimitiveType PrimitiveTopology(Pica::PipelineRegs::TriangleTopology topology) {
    switch (topology) {
    case Pica::PipelineRegs::TriangleTopology::List:
    case Pica::PipelineRegs::TriangleTopology::Shader:
    case Pica::PipelineRegs::TriangleTopology::Fan: // Converted to triangle list on index upload
        return MTLPrimitiveTypeTriangle;
    case Pica::PipelineRegs::TriangleTopology::Strip:
        return MTLPrimitiveTypeTriangleStrip;
    default:
        return MTLPrimitiveTypeTriangle;
    }
}

// Because Metal vertex shaders negate Y when !flip_viewport to match Azahar's row-0-bottom
// texture/framebuffer layout (identical to Vulkan's clip space), CullMode and FrontFace match
// Azahar's Vulkan mapping 1:1.
inline MTLCullMode CullMode(Pica::RasterizerRegs::CullMode mode, bool flip_viewport) {
    switch (mode) {
    case Pica::RasterizerRegs::CullMode::KeepAll:
    case Pica::RasterizerRegs::CullMode::KeepAll2:
        return MTLCullModeNone;
    case Pica::RasterizerRegs::CullMode::KeepClockWise:
    case Pica::RasterizerRegs::CullMode::KeepCounterClockWise:
        return flip_viewport ? MTLCullModeFront : MTLCullModeBack;
    default:
        return MTLCullModeNone;
    }
}

inline MTLWinding FrontFace(Pica::RasterizerRegs::CullMode mode) {
    switch (mode) {
    case Pica::RasterizerRegs::CullMode::KeepAll:
    case Pica::RasterizerRegs::CullMode::KeepAll2:
    case Pica::RasterizerRegs::CullMode::KeepClockWise:
        return MTLWindingCounterClockwise;
    case Pica::RasterizerRegs::CullMode::KeepCounterClockWise:
    default:
        return MTLWindingClockwise;
    }
}

inline MTLVertexFormat VertexFormat(Pica::PipelineRegs::VertexAttributeFormat format, u32 size) {
    using Fmt = Pica::PipelineRegs::VertexAttributeFormat;
    switch (format) {
    case Fmt::BYTE:
        switch (size) {
        case 1: return MTLVertexFormatChar;
        case 2: return MTLVertexFormatChar2;
        case 3: return MTLVertexFormatChar3;
        default: return MTLVertexFormatChar4;
        }
    case Fmt::UBYTE:
        switch (size) {
        case 1: return MTLVertexFormatUChar;
        case 2: return MTLVertexFormatUChar2;
        case 3: return MTLVertexFormatUChar3;
        default: return MTLVertexFormatUChar4;
        }
    case Fmt::SHORT:
        switch (size) {
        case 1: return MTLVertexFormatShort;
        case 2: return MTLVertexFormatShort2;
        case 3: return MTLVertexFormatShort3;
        default: return MTLVertexFormatShort4;
        }
    case Fmt::FLOAT:
    default:
        switch (size) {
        case 1: return MTLVertexFormatFloat;
        case 2: return MTLVertexFormatFloat2;
        case 3: return MTLVertexFormatFloat3;
        default: return MTLVertexFormatFloat4;
        }
    }
}

inline MTLColorWriteMask ColorWriteMask(u32 pica_mask) {
    MTLColorWriteMask mask = MTLColorWriteMaskNone;
    if (pica_mask & 0x1u) mask |= MTLColorWriteMaskRed;
    if (pica_mask & 0x2u) mask |= MTLColorWriteMaskGreen;
    if (pica_mask & 0x4u) mask |= MTLColorWriteMaskBlue;
    if (pica_mask & 0x8u) mask |= MTLColorWriteMaskAlpha;
    return mask;
}

inline Common::Vec4f ColorRGBA8(u32 color) {
    return Common::Vec4f{
        static_cast<f32>(color & 0xFFu) / 255.0f,
        static_cast<f32>((color >> 8u) & 0xFFu) / 255.0f,
        static_cast<f32>((color >> 16u) & 0xFFu) / 255.0f,
        static_cast<f32>((color >> 24u) & 0xFFu) / 255.0f,
    };
}

} // namespace Metal::PicaToMTL

#endif // __OBJC__
