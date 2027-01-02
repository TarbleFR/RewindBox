// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

#include "rbx_metal_internal.h"

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstring>
#include <fcntl.h>
#include <limits.h>
#include <sys/stat.h>

namespace rbx_metal {

void ReleaseReadbackStagingLocked(DeviceContext *ctx, uint64_t *outReclaimedBytes) {
    if (!ctx || ctx->readbackStagingBusy || !ctx->readbackStagingBuf) {
        return;
    }
    id<MTLBuffer> oldBuf = ctx->readbackStagingBuf;
    uint64_t oldCap = ctx->readbackStagingCap;
    ctx->readbackStagingBuf = nil;
    ctx->readbackStagingCap = 0ull;
    // The persistent readback buffer is only ever used by synchronous waits that completed
    // before readbackStagingBusy was cleared, so immediate residency removal is safe.
    RemoveResidencyResourceImmediateLocked(ctx, oldBuf, oldCap);
    if (oldBuf.heap == nil && oldBuf.storageMode != MTLStorageModeMemoryless) {
        [oldBuf setPurgeableState:MTLPurgeableStateEmpty];
    }
    if (outReclaimedBytes) {
        *outReclaimedBytes += oldCap;
    }
}

MTLPixelFormat ToMetalPixelFormat(uint32_t fmt) {
    switch (fmt) {
        case RBX_METAL_FMT_R8_UNORM:        return MTLPixelFormatR8Unorm;
        case RBX_METAL_FMT_R8_SNORM:        return MTLPixelFormatR8Snorm;
        case RBX_METAL_FMT_R8_UINT:         return MTLPixelFormatR8Uint;
        case RBX_METAL_FMT_R8_SINT:         return MTLPixelFormatR8Sint;
        case RBX_METAL_FMT_RG8_UNORM:       return MTLPixelFormatRG8Unorm;
        case RBX_METAL_FMT_RG8_SNORM:       return MTLPixelFormatRG8Snorm;
        case RBX_METAL_FMT_RG8_UINT:        return MTLPixelFormatRG8Uint;
        case RBX_METAL_FMT_RG8_SINT:        return MTLPixelFormatRG8Sint;
        case RBX_METAL_FMT_RGBA8_UNORM:     return MTLPixelFormatRGBA8Unorm;
        case RBX_METAL_FMT_RGBA8_SNORM:     return MTLPixelFormatRGBA8Snorm;
        case RBX_METAL_FMT_RGBA8_UINT:      return MTLPixelFormatRGBA8Uint;
        case RBX_METAL_FMT_RGBA8_SINT:      return MTLPixelFormatRGBA8Sint;
        case RBX_METAL_FMT_RGBA8_SRGB:      return MTLPixelFormatRGBA8Unorm_sRGB;
        case RBX_METAL_FMT_BGRA8_UNORM:     return MTLPixelFormatBGRA8Unorm;
        case RBX_METAL_FMT_BGRA8_SRGB:      return MTLPixelFormatBGRA8Unorm_sRGB;
        case RBX_METAL_FMT_R16_UNORM:       return MTLPixelFormatR16Unorm;
        case RBX_METAL_FMT_R16_SNORM:       return MTLPixelFormatR16Snorm;
        case RBX_METAL_FMT_R16_UINT:        return MTLPixelFormatR16Uint;
        case RBX_METAL_FMT_R16_SINT:        return MTLPixelFormatR16Sint;
        case RBX_METAL_FMT_R16_FLOAT:       return MTLPixelFormatR16Float;
        case RBX_METAL_FMT_RG16_UNORM:      return MTLPixelFormatRG16Unorm;
        case RBX_METAL_FMT_RG16_SNORM:      return MTLPixelFormatRG16Snorm;
        case RBX_METAL_FMT_RG16_UINT:       return MTLPixelFormatRG16Uint;
        case RBX_METAL_FMT_RG16_SINT:       return MTLPixelFormatRG16Sint;
        case RBX_METAL_FMT_RG16_FLOAT:      return MTLPixelFormatRG16Float;
        case RBX_METAL_FMT_RGBA16_UNORM:    return MTLPixelFormatRGBA16Unorm;
        case RBX_METAL_FMT_RGBA16_SNORM:    return MTLPixelFormatRGBA16Snorm;
        case RBX_METAL_FMT_RGBA16_UINT:     return MTLPixelFormatRGBA16Uint;
        case RBX_METAL_FMT_RGBA16_SINT:     return MTLPixelFormatRGBA16Sint;
        case RBX_METAL_FMT_RGBA16_FLOAT:    return MTLPixelFormatRGBA16Float;
        case RBX_METAL_FMT_R32_FLOAT:       return MTLPixelFormatR32Float;
        case RBX_METAL_FMT_R32_UINT:        return MTLPixelFormatR32Uint;
        case RBX_METAL_FMT_R32_SINT:        return MTLPixelFormatR32Sint;
        case RBX_METAL_FMT_RG32_FLOAT:      return MTLPixelFormatRG32Float;
        case RBX_METAL_FMT_RG32_UINT:       return MTLPixelFormatRG32Uint;
        case RBX_METAL_FMT_RG32_SINT:       return MTLPixelFormatRG32Sint;
        case RBX_METAL_FMT_RGBA32_FLOAT:    return MTLPixelFormatRGBA32Float;
        case RBX_METAL_FMT_RGBA32_UINT:     return MTLPixelFormatRGBA32Uint;
        case RBX_METAL_FMT_RGBA32_SINT:     return MTLPixelFormatRGBA32Sint;
        case RBX_METAL_FMT_R11G11B10_FLOAT: return MTLPixelFormatRG11B10Float;
        case RBX_METAL_FMT_RGB9E5_FLOAT:    return MTLPixelFormatRGB9E5Float;
        case RBX_METAL_FMT_RGB10A2_UNORM:   return MTLPixelFormatRGB10A2Unorm;
        case RBX_METAL_FMT_RGB10A2_UINT:    return MTLPixelFormatRGB10A2Uint;
        case RBX_METAL_FMT_BGR10A2_UNORM:   return MTLPixelFormatBGR10A2Unorm;
        case RBX_METAL_FMT_B5G6R5_UNORM:    return MTLPixelFormatB5G6R5Unorm;
        case RBX_METAL_FMT_BGR5A1_UNORM:    return MTLPixelFormatBGR5A1Unorm;
        case RBX_METAL_FMT_A1BGR5_UNORM:    return MTLPixelFormatA1BGR5Unorm;
        case RBX_METAL_FMT_ABGR4_UNORM:     return MTLPixelFormatABGR4Unorm;
        case RBX_METAL_FMT_S8_UINT:         return MTLPixelFormatStencil8;
        case RBX_METAL_FMT_D16_UNORM:       return MTLPixelFormatDepth16Unorm;
        case RBX_METAL_FMT_D24_UNORM_S8:    return MTLPixelFormatDepth32Float_Stencil8;
        case RBX_METAL_FMT_D32_FLOAT:       return MTLPixelFormatDepth32Float;
        case RBX_METAL_FMT_D32_FLOAT_S8:    return MTLPixelFormatDepth32Float_Stencil8;
        case RBX_METAL_FMT_X32_S8:          return MTLPixelFormatX32_Stencil8;
        case RBX_METAL_FMT_ASTC_4X4_LDR:    return MTLPixelFormatASTC_4x4_LDR;
        case RBX_METAL_FMT_ASTC_4X4_SRGB:   return MTLPixelFormatASTC_4x4_sRGB;
        case RBX_METAL_FMT_ASTC_5X4_LDR:    return MTLPixelFormatASTC_5x4_LDR;
        case RBX_METAL_FMT_ASTC_5X4_SRGB:   return MTLPixelFormatASTC_5x4_sRGB;
        case RBX_METAL_FMT_ASTC_5X5_LDR:    return MTLPixelFormatASTC_5x5_LDR;
        case RBX_METAL_FMT_ASTC_5X5_SRGB:   return MTLPixelFormatASTC_5x5_sRGB;
        case RBX_METAL_FMT_ASTC_6X5_LDR:    return MTLPixelFormatASTC_6x5_LDR;
        case RBX_METAL_FMT_ASTC_6X5_SRGB:   return MTLPixelFormatASTC_6x5_sRGB;
        case RBX_METAL_FMT_ASTC_6X6_LDR:    return MTLPixelFormatASTC_6x6_LDR;
        case RBX_METAL_FMT_ASTC_6X6_SRGB:   return MTLPixelFormatASTC_6x6_sRGB;
        case RBX_METAL_FMT_ASTC_8X5_LDR:    return MTLPixelFormatASTC_8x5_LDR;
        case RBX_METAL_FMT_ASTC_8X5_SRGB:   return MTLPixelFormatASTC_8x5_sRGB;
        case RBX_METAL_FMT_ASTC_8X6_LDR:    return MTLPixelFormatASTC_8x6_LDR;
        case RBX_METAL_FMT_ASTC_8X6_SRGB:   return MTLPixelFormatASTC_8x6_sRGB;
        case RBX_METAL_FMT_ASTC_8X8_LDR:    return MTLPixelFormatASTC_8x8_LDR;
        case RBX_METAL_FMT_ASTC_8X8_SRGB:   return MTLPixelFormatASTC_8x8_sRGB;
        case RBX_METAL_FMT_ASTC_10X5_LDR:   return MTLPixelFormatASTC_10x5_LDR;
        case RBX_METAL_FMT_ASTC_10X5_SRGB:  return MTLPixelFormatASTC_10x5_sRGB;
        case RBX_METAL_FMT_ASTC_10X6_LDR:   return MTLPixelFormatASTC_10x6_LDR;
        case RBX_METAL_FMT_ASTC_10X6_SRGB:  return MTLPixelFormatASTC_10x6_sRGB;
        case RBX_METAL_FMT_ASTC_10X8_LDR:   return MTLPixelFormatASTC_10x8_LDR;
        case RBX_METAL_FMT_ASTC_10X8_SRGB:  return MTLPixelFormatASTC_10x8_sRGB;
        case RBX_METAL_FMT_ASTC_10X10_LDR:  return MTLPixelFormatASTC_10x10_LDR;
        case RBX_METAL_FMT_ASTC_10X10_SRGB: return MTLPixelFormatASTC_10x10_sRGB;
        case RBX_METAL_FMT_ASTC_12X10_LDR:  return MTLPixelFormatASTC_12x10_LDR;
        case RBX_METAL_FMT_ASTC_12X10_SRGB: return MTLPixelFormatASTC_12x10_sRGB;
        case RBX_METAL_FMT_ASTC_12X12_LDR:  return MTLPixelFormatASTC_12x12_LDR;
        case RBX_METAL_FMT_ASTC_12X12_SRGB: return MTLPixelFormatASTC_12x12_sRGB;
        case RBX_METAL_FMT_ETC2_RGB8:        return MTLPixelFormatETC2_RGB8;
        case RBX_METAL_FMT_ETC2_RGB8_SRGB:   return MTLPixelFormatETC2_RGB8_sRGB;
        case RBX_METAL_FMT_ETC2_RGB8A1:      return MTLPixelFormatETC2_RGB8A1;
        case RBX_METAL_FMT_ETC2_RGB8A1_SRGB: return MTLPixelFormatETC2_RGB8A1_sRGB;
        case RBX_METAL_FMT_EAC_RGBA8:        return MTLPixelFormatEAC_RGBA8;
        case RBX_METAL_FMT_EAC_RGBA8_SRGB:   return MTLPixelFormatEAC_RGBA8_sRGB;
        case RBX_METAL_FMT_EAC_R11_UNORM:    return MTLPixelFormatEAC_R11Unorm;
        case RBX_METAL_FMT_EAC_R11_SNORM:    return MTLPixelFormatEAC_R11Snorm;
        case RBX_METAL_FMT_EAC_RG11_UNORM:   return MTLPixelFormatEAC_RG11Unorm;
        case RBX_METAL_FMT_EAC_RG11_SNORM:   return MTLPixelFormatEAC_RG11Snorm;
#if TARGET_OS_OSX
        case RBX_METAL_FMT_BC1_RGBA_UNORM:  return MTLPixelFormatBC1_RGBA;
        case RBX_METAL_FMT_BC1_RGBA_SRGB:   return MTLPixelFormatBC1_RGBA_sRGB;
        case RBX_METAL_FMT_BC2_UNORM:       return MTLPixelFormatBC2_RGBA;
        case RBX_METAL_FMT_BC2_SRGB:        return MTLPixelFormatBC2_RGBA_sRGB;
        case RBX_METAL_FMT_BC3_UNORM:       return MTLPixelFormatBC3_RGBA;
        case RBX_METAL_FMT_BC3_SRGB:        return MTLPixelFormatBC3_RGBA_sRGB;
        case RBX_METAL_FMT_BC4_UNORM:       return MTLPixelFormatBC4_RUnorm;
        case RBX_METAL_FMT_BC4_SNORM:       return MTLPixelFormatBC4_RSnorm;
        case RBX_METAL_FMT_BC5_UNORM:       return MTLPixelFormatBC5_RGUnorm;
        case RBX_METAL_FMT_BC5_SNORM:       return MTLPixelFormatBC5_RGSnorm;
        case RBX_METAL_FMT_BC6H_UF16:       return MTLPixelFormatBC6H_RGBUfloat;
        case RBX_METAL_FMT_BC6H_SF16:       return MTLPixelFormatBC6H_RGBFloat;
        case RBX_METAL_FMT_BC7_UNORM:       return MTLPixelFormatBC7_RGBAUnorm;
        case RBX_METAL_FMT_BC7_SRGB:        return MTLPixelFormatBC7_RGBAUnorm_sRGB;
#endif
        default:                            return MTLPixelFormatInvalid;
    }
}

bool IsAstcPixelFormat(uint32_t fmt) {
    return fmt >= RBX_METAL_FMT_ASTC_4X4_LDR && fmt <= RBX_METAL_FMT_ASTC_12X12_SRGB;
}

bool IsBcPixelFormat(uint32_t fmt) {
    return (fmt >= RBX_METAL_FMT_BC1_RGBA_UNORM && fmt <= RBX_METAL_FMT_BC7_SRGB) ||
           (fmt >= RBX_METAL_FMT_BC4_SNORM && fmt <= RBX_METAL_FMT_BC6H_SF16);
}

bool IsEmulatedBcFormat(const DeviceContext *ctx, uint32_t fmt) {
    return IsBcPixelFormat(fmt) && (!ctx || ctx->caps.supports_bc_formats == 0u);
}

MTLPixelFormat ResolveBackingMetalPixelFormat(const DeviceContext *ctx, uint32_t fmt) {
    if (IsEmulatedBcFormat(ctx, fmt)) {
        switch (fmt) {
            case RBX_METAL_FMT_BC1_RGBA_UNORM: return MTLPixelFormatETC2_RGB8A1;
            case RBX_METAL_FMT_BC1_RGBA_SRGB:  return MTLPixelFormatETC2_RGB8A1_sRGB;
            case RBX_METAL_FMT_BC2_UNORM:
            case RBX_METAL_FMT_BC3_UNORM:
            case RBX_METAL_FMT_BC7_UNORM:      return MTLPixelFormatEAC_RGBA8;
            case RBX_METAL_FMT_BC2_SRGB:
            case RBX_METAL_FMT_BC3_SRGB:
            case RBX_METAL_FMT_BC7_SRGB:       return MTLPixelFormatEAC_RGBA8_sRGB;
            case RBX_METAL_FMT_BC4_UNORM:      return MTLPixelFormatEAC_R11Unorm;
            case RBX_METAL_FMT_BC4_SNORM:      return MTLPixelFormatEAC_R11Snorm;
            case RBX_METAL_FMT_BC5_UNORM:      return MTLPixelFormatEAC_RG11Unorm;
            case RBX_METAL_FMT_BC5_SNORM:      return MTLPixelFormatEAC_RG11Snorm;
            case RBX_METAL_FMT_BC6H_UF16:      return MTLPixelFormatRG11B10Float;
            case RBX_METAL_FMT_BC6H_SF16:      return MTLPixelFormatRGBA16Float;
            default:                           return MTLPixelFormatInvalid;
        }
    }
    return ToMetalPixelFormat(fmt);
}

bool GetBackingPixelFormatBlockLayout(
    const DeviceContext *ctx,
    uint32_t fmt,
    uint32_t &blockW,
    uint32_t &blockH,
    uint32_t &blockBytes) {
    if (IsEmulatedBcFormat(ctx, fmt)) {
        if (fmt == RBX_METAL_FMT_BC6H_UF16) {
            blockW = 1u;
            blockH = 1u;
            blockBytes = 4u;
            return true;
        }
        if (fmt == RBX_METAL_FMT_BC6H_SF16) {
            blockW = 1u;
            blockH = 1u;
            blockBytes = 8u;
            return true;
        }
    }
    return GetPixelFormatBlockLayout(fmt, blockW, blockH, blockBytes);
}

bool IsDepthOrStencilPixelFormat(uint32_t fmt) {
    return (fmt >= RBX_METAL_FMT_D16_UNORM && fmt <= RBX_METAL_FMT_D32_FLOAT_S8) ||
           fmt == RBX_METAL_FMT_S8_UINT ||
           fmt == RBX_METAL_FMT_X32_S8;
}

bool IsCompressedPixelFormat(uint32_t fmt) {
    return IsAstcPixelFormat(fmt) ||
           (fmt >= RBX_METAL_FMT_BC1_RGBA_UNORM && fmt <= RBX_METAL_FMT_BC7_SRGB) ||
           (fmt >= RBX_METAL_FMT_ETC2_RGB8 && fmt <= RBX_METAL_FMT_EAC_RG11_SNORM) ||
           (fmt >= RBX_METAL_FMT_BC4_SNORM && fmt <= RBX_METAL_FMT_BC6H_SF16);
}

uint32_t PixelFormatBytesPerTexel(uint32_t fmt) {
    switch (fmt) {
        case RBX_METAL_FMT_R8_UNORM:
        case RBX_METAL_FMT_R8_SNORM:
        case RBX_METAL_FMT_R8_UINT:
        case RBX_METAL_FMT_R8_SINT:
            return 1u;
        case RBX_METAL_FMT_RG8_UNORM:
        case RBX_METAL_FMT_RG8_SNORM:
        case RBX_METAL_FMT_RG8_UINT:
        case RBX_METAL_FMT_RG8_SINT:
        case RBX_METAL_FMT_R16_UNORM:
        case RBX_METAL_FMT_R16_SNORM:
        case RBX_METAL_FMT_R16_UINT:
        case RBX_METAL_FMT_R16_SINT:
        case RBX_METAL_FMT_R16_FLOAT:
        case RBX_METAL_FMT_B5G6R5_UNORM:
        case RBX_METAL_FMT_BGR5A1_UNORM:
        case RBX_METAL_FMT_A1BGR5_UNORM:
        case RBX_METAL_FMT_ABGR4_UNORM:
            return 2u;
        case RBX_METAL_FMT_RGBA8_UNORM:
        case RBX_METAL_FMT_RGBA8_SNORM:
        case RBX_METAL_FMT_RGBA8_UINT:
        case RBX_METAL_FMT_RGBA8_SINT:
        case RBX_METAL_FMT_RGBA8_SRGB:
        case RBX_METAL_FMT_BGRA8_UNORM:
        case RBX_METAL_FMT_BGRA8_SRGB:
        case RBX_METAL_FMT_RG16_UNORM:
        case RBX_METAL_FMT_RG16_SNORM:
        case RBX_METAL_FMT_RG16_UINT:
        case RBX_METAL_FMT_RG16_SINT:
        case RBX_METAL_FMT_RG16_FLOAT:
        case RBX_METAL_FMT_R32_FLOAT:
        case RBX_METAL_FMT_R32_UINT:
        case RBX_METAL_FMT_R32_SINT:
        case RBX_METAL_FMT_R11G11B10_FLOAT:
        case RBX_METAL_FMT_RGB9E5_FLOAT:
        case RBX_METAL_FMT_RGB10A2_UNORM:
        case RBX_METAL_FMT_RGB10A2_UINT:
        case RBX_METAL_FMT_BGR10A2_UNORM:
            return 4u;
        case RBX_METAL_FMT_RGBA16_UNORM:
        case RBX_METAL_FMT_RGBA16_SNORM:
        case RBX_METAL_FMT_RGBA16_UINT:
        case RBX_METAL_FMT_RGBA16_SINT:
        case RBX_METAL_FMT_RGBA16_FLOAT:
        case RBX_METAL_FMT_RG32_FLOAT:
        case RBX_METAL_FMT_RG32_UINT:
        case RBX_METAL_FMT_RG32_SINT:
            return 8u;
        case RBX_METAL_FMT_RGBA32_FLOAT:
        case RBX_METAL_FMT_RGBA32_UINT:
        case RBX_METAL_FMT_RGBA32_SINT:
            return 16u;
        default:
            return 0u;
    }
}

bool IsSignedIntegerPixelFormat(uint32_t fmt) {
    switch (fmt) {
        case RBX_METAL_FMT_R8_SINT:
        case RBX_METAL_FMT_RG8_SINT:
        case RBX_METAL_FMT_RGBA8_SINT:
        case RBX_METAL_FMT_R16_SINT:
        case RBX_METAL_FMT_RG16_SINT:
        case RBX_METAL_FMT_RGBA16_SINT:
        case RBX_METAL_FMT_R32_SINT:
        case RBX_METAL_FMT_RG32_SINT:
        case RBX_METAL_FMT_RGBA32_SINT:
            return true;
        default:
            return false;
    }
}

bool IsIntegerPixelFormat(uint32_t fmt) {
    switch (fmt) {
        case RBX_METAL_FMT_R8_UINT:
        case RBX_METAL_FMT_R8_SINT:
        case RBX_METAL_FMT_RG8_UINT:
        case RBX_METAL_FMT_RG8_SINT:
        case RBX_METAL_FMT_RGBA8_UINT:
        case RBX_METAL_FMT_RGBA8_SINT:
        case RBX_METAL_FMT_R16_UINT:
        case RBX_METAL_FMT_R16_SINT:
        case RBX_METAL_FMT_RG16_UINT:
        case RBX_METAL_FMT_RG16_SINT:
        case RBX_METAL_FMT_RGBA16_UINT:
        case RBX_METAL_FMT_RGBA16_SINT:
        case RBX_METAL_FMT_R32_UINT:
        case RBX_METAL_FMT_R32_SINT:
        case RBX_METAL_FMT_RG32_UINT:
        case RBX_METAL_FMT_RG32_SINT:
        case RBX_METAL_FMT_RGBA32_UINT:
        case RBX_METAL_FMT_RGBA32_SINT:
        case RBX_METAL_FMT_RGB10A2_UINT:
            return true;
        default:
            return false;
    }
}

bool Is32BitPerChannelFormat(uint32_t fmt) {
    switch (fmt) {
        case RBX_METAL_FMT_R32_FLOAT:
        case RBX_METAL_FMT_R32_UINT:
        case RBX_METAL_FMT_R32_SINT:
        case RBX_METAL_FMT_RG32_FLOAT:
        case RBX_METAL_FMT_RG32_UINT:
        case RBX_METAL_FMT_RG32_SINT:
        case RBX_METAL_FMT_RGBA32_FLOAT:
        case RBX_METAL_FMT_RGBA32_UINT:
        case RBX_METAL_FMT_RGBA32_SINT:
            return true;
        default:
            return false;
    }
}

bool GetPixelFormatBlockLayout(uint32_t fmt, uint32_t &blockW, uint32_t &blockH, uint32_t &blockBytes) {
    blockW = 1u;
    blockH = 1u;
    blockBytes = 0u;
    switch (fmt) {
        case RBX_METAL_FMT_ASTC_4X4_LDR:
        case RBX_METAL_FMT_ASTC_4X4_SRGB:   blockW = 4u;  blockH = 4u;  blockBytes = 16u; return true;
        case RBX_METAL_FMT_ASTC_5X4_LDR:
        case RBX_METAL_FMT_ASTC_5X4_SRGB:   blockW = 5u;  blockH = 4u;  blockBytes = 16u; return true;
        case RBX_METAL_FMT_ASTC_5X5_LDR:
        case RBX_METAL_FMT_ASTC_5X5_SRGB:   blockW = 5u;  blockH = 5u;  blockBytes = 16u; return true;
        case RBX_METAL_FMT_ASTC_6X5_LDR:
        case RBX_METAL_FMT_ASTC_6X5_SRGB:   blockW = 6u;  blockH = 5u;  blockBytes = 16u; return true;
        case RBX_METAL_FMT_ASTC_6X6_LDR:
        case RBX_METAL_FMT_ASTC_6X6_SRGB:   blockW = 6u;  blockH = 6u;  blockBytes = 16u; return true;
        case RBX_METAL_FMT_ASTC_8X5_LDR:
        case RBX_METAL_FMT_ASTC_8X5_SRGB:   blockW = 8u;  blockH = 5u;  blockBytes = 16u; return true;
        case RBX_METAL_FMT_ASTC_8X6_LDR:
        case RBX_METAL_FMT_ASTC_8X6_SRGB:   blockW = 8u;  blockH = 6u;  blockBytes = 16u; return true;
        case RBX_METAL_FMT_ASTC_8X8_LDR:
        case RBX_METAL_FMT_ASTC_8X8_SRGB:   blockW = 8u;  blockH = 8u;  blockBytes = 16u; return true;
        case RBX_METAL_FMT_ASTC_10X5_LDR:
        case RBX_METAL_FMT_ASTC_10X5_SRGB:  blockW = 10u; blockH = 5u;  blockBytes = 16u; return true;
        case RBX_METAL_FMT_ASTC_10X6_LDR:
        case RBX_METAL_FMT_ASTC_10X6_SRGB:  blockW = 10u; blockH = 6u;  blockBytes = 16u; return true;
        case RBX_METAL_FMT_ASTC_10X8_LDR:
        case RBX_METAL_FMT_ASTC_10X8_SRGB:  blockW = 10u; blockH = 8u;  blockBytes = 16u; return true;
        case RBX_METAL_FMT_ASTC_10X10_LDR:
        case RBX_METAL_FMT_ASTC_10X10_SRGB: blockW = 10u; blockH = 10u; blockBytes = 16u; return true;
        case RBX_METAL_FMT_ASTC_12X10_LDR:
        case RBX_METAL_FMT_ASTC_12X10_SRGB: blockW = 12u; blockH = 10u; blockBytes = 16u; return true;
        case RBX_METAL_FMT_ASTC_12X12_LDR:
        case RBX_METAL_FMT_ASTC_12X12_SRGB: blockW = 12u; blockH = 12u; blockBytes = 16u; return true;
        case RBX_METAL_FMT_ETC2_RGB8:
        case RBX_METAL_FMT_ETC2_RGB8_SRGB:
        case RBX_METAL_FMT_ETC2_RGB8A1:
        case RBX_METAL_FMT_ETC2_RGB8A1_SRGB:
        case RBX_METAL_FMT_EAC_R11_UNORM:
        case RBX_METAL_FMT_EAC_R11_SNORM:
        case RBX_METAL_FMT_BC1_RGBA_UNORM:
        case RBX_METAL_FMT_BC1_RGBA_SRGB:
        case RBX_METAL_FMT_BC4_UNORM:
        case RBX_METAL_FMT_BC4_SNORM:       blockW = 4u;  blockH = 4u;  blockBytes = 8u;  return true;
        case RBX_METAL_FMT_EAC_RGBA8:
        case RBX_METAL_FMT_EAC_RGBA8_SRGB:
        case RBX_METAL_FMT_EAC_RG11_UNORM:
        case RBX_METAL_FMT_EAC_RG11_SNORM:
        case RBX_METAL_FMT_BC2_UNORM:
        case RBX_METAL_FMT_BC2_SRGB:
        case RBX_METAL_FMT_BC3_UNORM:
        case RBX_METAL_FMT_BC3_SRGB:
        case RBX_METAL_FMT_BC5_UNORM:
        case RBX_METAL_FMT_BC5_SNORM:
        case RBX_METAL_FMT_BC6H_UF16:
        case RBX_METAL_FMT_BC6H_SF16:
        case RBX_METAL_FMT_BC7_UNORM:
        case RBX_METAL_FMT_BC7_SRGB:        blockW = 4u;  blockH = 4u;  blockBytes = 16u; return true;
        case RBX_METAL_FMT_S8_UINT:
        case RBX_METAL_FMT_X32_S8:          blockBytes = 1u; return true;
        case RBX_METAL_FMT_D16_UNORM:       blockBytes = 2u; return true;
        case RBX_METAL_FMT_D24_UNORM_S8:
        case RBX_METAL_FMT_D32_FLOAT:       blockBytes = 4u; return true;
        case RBX_METAL_FMT_D32_FLOAT_S8:    blockBytes = 8u; return true;
        default:
            blockBytes = PixelFormatBytesPerTexel(fmt);
            return blockBytes > 0u;
    }
}

bool HasDepthAspect(uint32_t fmt) {
    return fmt == RBX_METAL_FMT_D16_UNORM ||
           fmt == RBX_METAL_FMT_D24_UNORM_S8 ||
           fmt == RBX_METAL_FMT_D32_FLOAT ||
           fmt == RBX_METAL_FMT_D32_FLOAT_S8;
}

bool HasStencilAspect(uint32_t fmt) {
    return fmt == RBX_METAL_FMT_S8_UINT ||
           fmt == RBX_METAL_FMT_D24_UNORM_S8 ||
           fmt == RBX_METAL_FMT_D32_FLOAT_S8 ||
           fmt == RBX_METAL_FMT_X32_S8;
}

MTLTextureType ToMetalTextureType(uint32_t type) {
    switch (type) {
        case RBX_METAL_TEX_1D:          return MTLTextureType1D;
        case RBX_METAL_TEX_1D_ARRAY:    return MTLTextureType1DArray;
        case RBX_METAL_TEX_2D:          return MTLTextureType2D;
        case RBX_METAL_TEX_2D_ARRAY:    return MTLTextureType2DArray;
        case RBX_METAL_TEX_3D:          return MTLTextureType3D;
        case RBX_METAL_TEX_CUBE:        return MTLTextureTypeCube;
        case RBX_METAL_TEX_CUBE_ARRAY:  return MTLTextureTypeCubeArray;
        case RBX_METAL_TEX_2D_MS:       return MTLTextureType2DMultisample;
        case RBX_METAL_TEX_2D_MS_ARRAY: return MTLTextureType2DMultisampleArray;
        case RBX_METAL_TEX_BUFFER:      return MTLTextureTypeTextureBuffer;
        default:                        return MTLTextureType2D;
    }
}

id<MTLTexture> GetDummyTextureForType(DeviceContext *ctx, uint32_t texType) {
    if (!ctx) return nil;
    switch (texType) {
        case RBX_METAL_TEX_1D:          return ctx->dummyTex1D ? ctx->dummyTex1D : ctx->dummyTexture;
        case RBX_METAL_TEX_1D_ARRAY:    return ctx->dummyTex1DArray ? ctx->dummyTex1DArray : ctx->dummyTexture;
        case RBX_METAL_TEX_2D_ARRAY:    return ctx->dummyTex2DArray ? ctx->dummyTex2DArray : ctx->dummyTexture;
        case RBX_METAL_TEX_3D:          return ctx->dummyTex3D ? ctx->dummyTex3D : ctx->dummyTexture;
        case RBX_METAL_TEX_CUBE:        return ctx->dummyTexCube ? ctx->dummyTexCube : ctx->dummyTexture;
        case RBX_METAL_TEX_CUBE_ARRAY:  return ctx->dummyTexCubeArray ? ctx->dummyTexCubeArray : (ctx->dummyTexCube ? ctx->dummyTexCube : ctx->dummyTexture);
        case RBX_METAL_TEX_2D_MS:       return ctx->dummyTex2DMs ? ctx->dummyTex2DMs : ctx->dummyTexture;
        case RBX_METAL_TEX_2D_MS_ARRAY: return ctx->dummyTex2DMsArray ? ctx->dummyTex2DMsArray : (ctx->dummyTex2DMs ? ctx->dummyTex2DMs : ctx->dummyTexture);
        case RBX_METAL_TEX_BUFFER:      return ctx->dummyTexBuffer ? ctx->dummyTexBuffer : ctx->dummyTexture;
        case RBX_METAL_TEX_2D:
        default:                        return ctx->dummyTexture;
    }
}

id<MTLTexture> GetAltDummyTextureForType(DeviceContext *ctx, uint32_t texType) {
    if (!ctx) return nil;
    switch (texType) {
        case RBX_METAL_TEX_1D:          return ctx->altDummyTex1D ? ctx->altDummyTex1D : ctx->altDummyTexture;
        case RBX_METAL_TEX_1D_ARRAY:    return ctx->altDummyTex1DArray ? ctx->altDummyTex1DArray : ctx->altDummyTexture;
        case RBX_METAL_TEX_2D_ARRAY:    return ctx->altDummyTex2DArray ? ctx->altDummyTex2DArray : ctx->altDummyTexture;
        case RBX_METAL_TEX_3D:          return ctx->altDummyTex3D ? ctx->altDummyTex3D : ctx->altDummyTexture;
        case RBX_METAL_TEX_CUBE:        return ctx->altDummyTexCube ? ctx->altDummyTexCube : ctx->altDummyTexture;
        case RBX_METAL_TEX_CUBE_ARRAY:  return ctx->altDummyTexCubeArray ? ctx->altDummyTexCubeArray : (ctx->altDummyTexCube ? ctx->altDummyTexCube : ctx->altDummyTexture);
        case RBX_METAL_TEX_2D_MS:       return ctx->altDummyTex2DMs ? ctx->altDummyTex2DMs : ctx->altDummyTexture;
        case RBX_METAL_TEX_2D_MS_ARRAY: return ctx->altDummyTex2DMsArray ? ctx->altDummyTex2DMsArray : (ctx->altDummyTex2DMs ? ctx->altDummyTex2DMs : ctx->altDummyTexture);
        case RBX_METAL_TEX_BUFFER:      return ctx->altDummyTexBuffer ? ctx->altDummyTexBuffer : ctx->altDummyTexture;
        case RBX_METAL_TEX_2D:
        default:                        return ctx->altDummyTexture;
    }
}

uint64_t EstimateTextureBytes(const rbx_metal_texture_desc_t &desc) {
    uint32_t blockW = 1u;
    uint32_t blockH = 1u;
    uint32_t blockBytes = 0u;
    if (!GetPixelFormatBlockLayout(desc.pixel_format, blockW, blockH, blockBytes) || blockBytes == 0u) {
        blockW = 1u;
        blockH = 1u;
        blockBytes = 4u;
    }
    uint64_t w = std::max<uint64_t>(1ull, desc.width);
    uint64_t h = std::max<uint64_t>(1ull, desc.height);
    uint64_t d = std::max<uint64_t>(1ull, desc.depth_or_layers);
    if (desc.texture_type == RBX_METAL_TEX_CUBE && d < 6ull) {
        d = 6ull;
    }
    uint64_t samples = std::max<uint64_t>(1ull, desc.sample_count);
    uint32_t mips = std::max<uint32_t>(1u, std::min<uint32_t>(desc.mip_levels, 16u));
    bool is3D = (desc.texture_type == RBX_METAL_TEX_3D);
    uint64_t total = 0ull;
    for (uint32_t m = 0u; m < mips; ++m) {
        uint64_t mw = std::max<uint64_t>(1ull, w >> m);
        uint64_t mh = std::max<uint64_t>(1ull, h >> m);
        uint64_t md = is3D ? std::max<uint64_t>(1ull, d >> m) : d;
        uint64_t bx = (mw + blockW - 1ull) / blockW;
        uint64_t by = (mh + blockH - 1ull) / blockH;
        total += bx * by * static_cast<uint64_t>(blockBytes) * md * samples;
        if (mw == 1ull && mh == 1ull && (!is3D || md == 1ull)) {
            uint32_t rem = mips - 1u - m;
            if (rem > 0u) {
                total += static_cast<uint64_t>(rem) * static_cast<uint64_t>(blockBytes) * md * samples;
            }
            break;
        }
    }
    return total;
}

uint64_t EstimateTextureBytesForDevice(const DeviceContext *ctx, const rbx_metal_texture_desc_t &desc) {
    if (IsEmulatedBcFormat(ctx, desc.pixel_format)) {
        if (desc.pixel_format == RBX_METAL_FMT_BC6H_UF16) {
            rbx_metal_texture_desc_t copy = desc;
            copy.pixel_format = RBX_METAL_FMT_R11G11B10_FLOAT;
            return EstimateTextureBytes(copy);
        }
        if (desc.pixel_format == RBX_METAL_FMT_BC6H_SF16) {
            rbx_metal_texture_desc_t copy = desc;
            copy.pixel_format = RBX_METAL_FMT_RGBA16_FLOAT;
            return EstimateTextureBytes(copy);
        }
    }
    if (desc.pixel_format == RBX_METAL_FMT_D24_UNORM_S8 &&
        ResolveBackingMetalPixelFormat(ctx, desc.pixel_format) == MTLPixelFormatDepth32Float_Stencil8) {
        rbx_metal_texture_desc_t copy = desc;
        copy.pixel_format = RBX_METAL_FMT_D32_FLOAT_S8;
        return EstimateTextureBytes(copy);
    }
    return EstimateTextureBytes(desc);
}

void ReleaseAllHeapsLocked(DeviceContext *ctx) {
    for (const auto &kv : ctx->heaps) {
        if (kv.second.heap) {
            UntrackResidencyResourceLocked(ctx, kv.second.heap);
            [kv.second.heap setPurgeableState:MTLPurgeableStateEmpty];
        }
    }
    ctx->heaps.clear();
}

} // namespace rbx_metal

namespace {

MTLResourceOptions StorageToResourceOptions(uint32_t storage) {
    switch (storage) {
        case RBX_METAL_STORAGE_SHARED:
        case RBX_METAL_STORAGE_UNIFIED_NOCOPY:
            return MTLResourceStorageModeShared;
        case RBX_METAL_STORAGE_MEMORYLESS:
            return MTLResourceStorageModeMemoryless;
        case RBX_METAL_STORAGE_PRIVATE:
        default:
            return MTLResourceStorageModePrivate;
    }
}

MTLStorageMode StorageToMetalMode(uint32_t storage) {
    switch (storage) {
        case RBX_METAL_STORAGE_SHARED:
        case RBX_METAL_STORAGE_UNIFIED_NOCOPY:
            return MTLStorageModeShared;
        case RBX_METAL_STORAGE_MEMORYLESS:
            return MTLStorageModeMemoryless;
        case RBX_METAL_STORAGE_PRIVATE:
        default:
            return MTLStorageModePrivate;
    }
}

bool IsSrgbPixelFormat(uint32_t fmt) {
    switch (fmt) {
        case RBX_METAL_FMT_RGBA8_SRGB:
        case RBX_METAL_FMT_BGRA8_SRGB:
        case RBX_METAL_FMT_ETC2_RGB8_SRGB:
        case RBX_METAL_FMT_ETC2_RGB8A1_SRGB:
        case RBX_METAL_FMT_EAC_RGBA8_SRGB:
        case RBX_METAL_FMT_BC1_RGBA_SRGB:
        case RBX_METAL_FMT_BC2_SRGB:
        case RBX_METAL_FMT_BC3_SRGB:
        case RBX_METAL_FMT_BC7_SRGB:
            return true;
        default:
            return fmt >= RBX_METAL_FMT_ASTC_4X4_LDR && fmt <= RBX_METAL_FMT_ASTC_12X12_SRGB && ((fmt - RBX_METAL_FMT_ASTC_4X4_LDR) % 2u == 1u);
    }
}

bool IsPacked16PixelFormat(uint32_t fmt) {
    return fmt == RBX_METAL_FMT_B5G6R5_UNORM ||
           fmt == RBX_METAL_FMT_BGR5A1_UNORM ||
           fmt == RBX_METAL_FMT_A1BGR5_UNORM ||
           fmt == RBX_METAL_FMT_ABGR4_UNORM;
}

bool IsValidTextureBufferFormat(uint32_t fmt) {
    return rbx_metal::PixelFormatBytesPerTexel(fmt) > 0u &&
           !rbx_metal::IsCompressedPixelFormat(fmt) &&
           !rbx_metal::IsDepthOrStencilPixelFormat(fmt) &&
           !IsSrgbPixelFormat(fmt) &&
           !IsPacked16PixelFormat(fmt) &&
           fmt != RBX_METAL_FMT_RGB9E5_FLOAT;
}

uint64_t AlignUpU64(uint64_t val, uint64_t align) {
    if (align <= 1ull) return val;
    uint64_t rem = val % align;
    return rem == 0ull ? val : (val + (align - rem));
}

NSUInteger MaxSlicesForTexture(id<MTLTexture> tex) {
    if (!tex) return 1u;
    NSUInteger slices = [tex arrayLength];
    MTLTextureType tt = [tex textureType];
    if (tt == MTLTextureTypeCube || tt == MTLTextureTypeCubeArray) {
        slices *= 6u;
    }
    return std::max<NSUInteger>(1u, slices);
}

bool IsCompatibleViewType(MTLTextureType baseType, MTLTextureType viewType, NSUInteger sliceCount) {
    if (baseType == MTLTextureTypeTextureBuffer || viewType == MTLTextureTypeTextureBuffer) {
        return false;
    }
    if (baseType == MTLTextureType3D) {
        return viewType == MTLTextureType3D && sliceCount == 1u;
    }
    if (viewType == MTLTextureType3D) {
        return false;
    }
    if (baseType == MTLTextureType1D || baseType == MTLTextureType1DArray) {
        if (viewType == MTLTextureType1D) return sliceCount == 1u;
        if (viewType == MTLTextureType1DArray) return sliceCount >= 1u;
        return false;
    }
    if (baseType == MTLTextureType2DMultisample || baseType == MTLTextureType2DMultisampleArray) {
        if (viewType == MTLTextureType2DMultisample) return sliceCount == 1u;
        if (viewType == MTLTextureType2DMultisampleArray) return sliceCount >= 1u;
        return false;
    }
    switch (viewType) {
        case MTLTextureType2D:        return sliceCount == 1u;
        case MTLTextureType2DArray:   return sliceCount >= 1u;
        case MTLTextureTypeCube:      return sliceCount == 6u;
        case MTLTextureTypeCubeArray: return sliceCount >= 6u && (sliceCount % 6u) == 0u;
        default:                      return false;
    }
}

bool IsCompatibleViewPixelFormat(uint32_t srcFmt, MTLPixelFormat baseMtlFmt, uint32_t viewFmt, MTLPixelFormat viewMtlFmt) {
    if (baseMtlFmt == viewMtlFmt) {
        return true;
    }
    if (baseMtlFmt == MTLPixelFormatDepth32Float_Stencil8 && viewMtlFmt == MTLPixelFormatX32_Stencil8) {
        return true;
    }
    if (rbx_metal::IsDepthOrStencilPixelFormat(srcFmt) || rbx_metal::IsDepthOrStencilPixelFormat(viewFmt)) {
        return false;
    }
    if (IsPacked16PixelFormat(srcFmt) || IsPacked16PixelFormat(viewFmt) ||
        srcFmt == RBX_METAL_FMT_RGB9E5_FLOAT || viewFmt == RBX_METAL_FMT_RGB9E5_FLOAT ||
        srcFmt == RBX_METAL_FMT_BGR10A2_UNORM || viewFmt == RBX_METAL_FMT_BGR10A2_UNORM) {
        return false;
    }
    bool srcBgra = (srcFmt == RBX_METAL_FMT_BGRA8_UNORM || srcFmt == RBX_METAL_FMT_BGRA8_SRGB);
    bool srcRgba = (srcFmt == RBX_METAL_FMT_RGBA8_UNORM || srcFmt == RBX_METAL_FMT_RGBA8_SRGB);
    bool viewBgra = (viewFmt == RBX_METAL_FMT_BGRA8_UNORM || viewFmt == RBX_METAL_FMT_BGRA8_SRGB);
    bool viewRgba = (viewFmt == RBX_METAL_FMT_RGBA8_UNORM || viewFmt == RBX_METAL_FMT_RGBA8_SRGB);
    if (srcBgra || viewBgra) {
        return (srcBgra || srcRgba) && (viewBgra || viewRgba);
    }
    if (rbx_metal::IsAstcPixelFormat(srcFmt) || rbx_metal::IsAstcPixelFormat(viewFmt)) {
        return rbx_metal::IsAstcPixelFormat(srcFmt) && rbx_metal::IsAstcPixelFormat(viewFmt) &&
               ((srcFmt - RBX_METAL_FMT_ASTC_4X4_LDR) / 2u) == ((viewFmt - RBX_METAL_FMT_ASTC_4X4_LDR) / 2u);
    }
    if (rbx_metal::IsCompressedPixelFormat(srcFmt) || rbx_metal::IsCompressedPixelFormat(viewFmt)) {
        if ((srcFmt == RBX_METAL_FMT_ETC2_RGB8 || srcFmt == RBX_METAL_FMT_ETC2_RGB8_SRGB) &&
            (viewFmt == RBX_METAL_FMT_ETC2_RGB8 || viewFmt == RBX_METAL_FMT_ETC2_RGB8_SRGB)) return true;
        if ((srcFmt == RBX_METAL_FMT_ETC2_RGB8A1 || srcFmt == RBX_METAL_FMT_ETC2_RGB8A1_SRGB) &&
            (viewFmt == RBX_METAL_FMT_ETC2_RGB8A1 || viewFmt == RBX_METAL_FMT_ETC2_RGB8A1_SRGB)) return true;
        if ((srcFmt == RBX_METAL_FMT_EAC_RGBA8 || srcFmt == RBX_METAL_FMT_EAC_RGBA8_SRGB) &&
            (viewFmt == RBX_METAL_FMT_EAC_RGBA8 || viewFmt == RBX_METAL_FMT_EAC_RGBA8_SRGB)) return true;
        if ((srcFmt == RBX_METAL_FMT_BC1_RGBA_UNORM || srcFmt == RBX_METAL_FMT_BC1_RGBA_SRGB) &&
            (viewFmt == RBX_METAL_FMT_BC1_RGBA_UNORM || viewFmt == RBX_METAL_FMT_BC1_RGBA_SRGB)) return true;
        if ((srcFmt == RBX_METAL_FMT_BC2_UNORM || srcFmt == RBX_METAL_FMT_BC2_SRGB) &&
            (viewFmt == RBX_METAL_FMT_BC2_UNORM || viewFmt == RBX_METAL_FMT_BC2_SRGB)) return true;
        if ((srcFmt == RBX_METAL_FMT_BC3_UNORM || srcFmt == RBX_METAL_FMT_BC3_SRGB) &&
            (viewFmt == RBX_METAL_FMT_BC3_UNORM || viewFmt == RBX_METAL_FMT_BC3_SRGB)) return true;
        if ((srcFmt == RBX_METAL_FMT_BC4_UNORM || srcFmt == RBX_METAL_FMT_BC4_SNORM) &&
            (viewFmt == RBX_METAL_FMT_BC4_UNORM || viewFmt == RBX_METAL_FMT_BC4_SNORM)) return true;
        if ((srcFmt == RBX_METAL_FMT_BC5_UNORM || srcFmt == RBX_METAL_FMT_BC5_SNORM) &&
            (viewFmt == RBX_METAL_FMT_BC5_UNORM || viewFmt == RBX_METAL_FMT_BC5_SNORM)) return true;
        if ((srcFmt == RBX_METAL_FMT_BC7_UNORM || srcFmt == RBX_METAL_FMT_BC7_SRGB) &&
            (viewFmt == RBX_METAL_FMT_BC7_UNORM || viewFmt == RBX_METAL_FMT_BC7_SRGB)) return true;
        return false;
    }
    uint32_t sb = rbx_metal::PixelFormatBytesPerTexel(srcFmt);
    uint32_t vb = rbx_metal::PixelFormatBytesPerTexel(viewFmt);
    return sb != 0u && sb == vb;
}

MTLTextureUsage SanitizeMetalTextureUsage(
    uint32_t fmt,
    uint32_t texType,
    uint32_t sampleCount,
    uint32_t usage,
    bool isMemoryless) {
    if (isMemoryless) {
        return MTLTextureUsageRenderTarget;
    }
    MTLTextureUsage out = MTLTextureUsageShaderRead;
    if (usage & RBX_METAL_TEX_USAGE_SHADER_READ) {
        out |= MTLTextureUsageShaderRead;
    }
    if ((usage & RBX_METAL_TEX_USAGE_RENDER_TARGET) || (usage & RBX_METAL_TEX_USAGE_TRANSIENT_RT)) {
        if (!rbx_metal::IsCompressedPixelFormat(fmt) &&
            fmt != RBX_METAL_FMT_RGB9E5_FLOAT &&
            texType != RBX_METAL_TEX_1D &&
            texType != RBX_METAL_TEX_1D_ARRAY &&
            texType != RBX_METAL_TEX_BUFFER) {
            out |= MTLTextureUsageRenderTarget;
        }
    }
    if (usage & RBX_METAL_TEX_USAGE_SHADER_WRITE) {
        if (!rbx_metal::IsCompressedPixelFormat(fmt) &&
            !rbx_metal::IsDepthOrStencilPixelFormat(fmt) &&
            !IsSrgbPixelFormat(fmt) &&
            !IsPacked16PixelFormat(fmt) &&
            fmt != RBX_METAL_FMT_RGB9E5_FLOAT &&
            sampleCount <= 1u) {
            out |= MTLTextureUsageShaderWrite;
        }
    }
    if (texType != RBX_METAL_TEX_BUFFER &&
        !IsPacked16PixelFormat(fmt) &&
        fmt != RBX_METAL_FMT_RGB9E5_FLOAT &&
        fmt != RBX_METAL_FMT_BGR10A2_UNORM &&
        fmt != RBX_METAL_FMT_D16_UNORM &&
        fmt != RBX_METAL_FMT_D32_FLOAT &&
        fmt != RBX_METAL_FMT_S8_UINT &&
        fmt != RBX_METAL_FMT_X32_S8) {
        out |= MTLTextureUsagePixelFormatView;
    }
    return out != 0 ? out : MTLTextureUsageShaderRead;
}

uint64_t ResourceIdToU64(MTLResourceID rid) {
    uint64_t val = 0;
    std::memcpy(&val, &rid, sizeof(val));
    return val;
}

void PopulateTextureRecordMetaLocked(rbx_metal::TextureRecord &rec) {
    if (rec.texture) {
        rec.textureType = [rec.texture textureType];
        rec.textureUsage = [rec.texture usage];
        rec.texKey = (__bridge const void *)rec.texture;
        id<MTLTexture> directParent = [rec.texture parentTexture];
        rec.parentTexKey = directParent ? (__bridge const void *)directParent : nullptr;
        NSUInteger absLevel = 0u;
        NSUInteger absSlice = 0u;
        id<MTLTexture> root = rec.texture;
        while (id<MTLTexture> p = [root parentTexture]) {
            absLevel += [root parentRelativeLevel];
            absSlice += [root parentRelativeSlice];
            root = p;
        }
        rec.absBaseLevel = static_cast<uint32_t>(absLevel);
        rec.levelCount = static_cast<uint32_t>([rec.texture mipmapLevelCount]);
        rec.absBaseSlice = static_cast<uint32_t>(absSlice);
        rec.sliceCount = static_cast<uint32_t>(MaxSlicesForTexture(rec.texture));
        id<MTLBuffer> backing = [root buffer];
        rec.rootKey = backing ? (__bridge const void *)backing : (__bridge const void *)root;
    } else {
        rec.texKey = nullptr;
        rec.parentTexKey = nullptr;
        rec.rootKey = nullptr;
        rec.absBaseLevel = 0u;
        rec.levelCount = 0u;
        rec.absBaseSlice = 0u;
        rec.sliceCount = 0u;
    }
    id<MTLTexture> st = rec.sampledTexture ? rec.sampledTexture : rec.texture;
    if (st) {
        rec.sampledTextureType = (st == rec.texture) ? rec.textureType : [st textureType];
        rec.sampledTextureUsage = (st == rec.texture) ? rec.textureUsage : [st usage];
    }
    id<MTLTexture> sw = rec.texture;
    uint64_t swRid = rec.gpuResourceId;
    MTLTextureType swType = rec.textureType;
    MTLTextureUsage swUsage = rec.textureUsage;
    if (sw && rec.effectiveStorage != RBX_METAL_STORAGE_MEMORYLESS) {
        MTLPixelFormat pf = [sw pixelFormat];
        if (pf == MTLPixelFormatRGBA8Unorm_sRGB || pf == MTLPixelFormatBGRA8Unorm_sRGB) {
            MTLPixelFormat expectedLin = (pf == MTLPixelFormatRGBA8Unorm_sRGB)
                ? MTLPixelFormatRGBA8Unorm
                : MTLPixelFormatBGRA8Unorm;
            id<MTLTexture> parent = [sw parentTexture];
            if (parent &&
                [parent pixelFormat] == expectedLin &&
                ([parent usage] & MTLTextureUsageShaderWrite) != 0) {
                bool exactWholeParent =
                    [parent textureType] == swType &&
                    [parent width] == [sw width] &&
                    [parent height] == [sw height] &&
                    [parent mipmapLevelCount] == [sw mipmapLevelCount] &&
                    [parent arrayLength] == [sw arrayLength];
                if (exactWholeParent) {
                    sw = parent;
                    swRid = ResourceIdToU64([parent gpuResourceID]);
                    swType = [parent textureType];
                    swUsage = [parent usage];
                } else if (([parent usage] & MTLTextureUsagePixelFormatView) != 0) {
                    NSUInteger relLvl = [sw parentRelativeLevel];
                    NSUInteger lvlCnt = [sw mipmapLevelCount];
                    NSUInteger relSlc = [sw parentRelativeSlice];
                    NSUInteger slcCnt = MaxSlicesForTexture(sw);
                    if (relLvl + lvlCnt <= [parent mipmapLevelCount] &&
                        relSlc + slcCnt <= MaxSlicesForTexture(parent)) {
                        @try {
                            id<MTLTexture> linSubView = [parent newTextureViewWithPixelFormat:expectedLin
                                                                                  textureType:swType
                                                                                       levels:NSMakeRange(relLvl, lvlCnt)
                                                                                       slices:NSMakeRange(relSlc, slcCnt)];
                            if (linSubView) {
                                sw = linSubView;
                                swRid = ResourceIdToU64([linSubView gpuResourceID]);
                                swType = [linSubView textureType];
                                swUsage = [linSubView usage];
                            }
                        } @catch (NSException *) {
                        }
                    }
                }
            }
        }
    }
    rec.storageWriteTexture = sw;
    rec.storageWriteGpuResourceId = swRid;
    rec.storageWriteTexType = swType;
    rec.storageWriteTexUsage = swUsage;
}

MTLTextureSwizzle ToMetalSwizzle(uint8_t s, MTLTextureSwizzle fallback) {
    switch (s) {
        case 0: return MTLTextureSwizzleZero;
        case 1: return MTLTextureSwizzleOne;
        case 2: return MTLTextureSwizzleRed;
        case 3: return MTLTextureSwizzleGreen;
        case 4: return MTLTextureSwizzleBlue;
        case 5: return MTLTextureSwizzleAlpha;
        default: return fallback;
    }
}

id<MTLHeap> EnsureHeapLocked(
    rbx_metal::DeviceContext *ctx,
    rbx_metal::HeapClass heapClass,
    uint64_t requiredBytes,
    uint64_t requiredAlign,
    uint64_t heapCapacityBytes,
    MTLStorageMode storageMode,
    uint64_t *outHeapId) {
    uint64_t align = std::max<uint64_t>(requiredAlign, 256ull);
    uint64_t bestId = 0ull;
    id<MTLHeap> bestHeap = nil;
    uint64_t bestAvail = UINT64_MAX;
    uint64_t emptyFallbackId = 0ull;
    id<MTLHeap> emptyFallbackHeap = nil;

    // Best-fit over active (non-empty) heaps first so partially filled heaps pack tightly and
    // draining heaps reach activeAllocations == 0 and get reclaimed instead of being re-seeded.
    for (auto hit = ctx->heaps.begin(); hit != ctx->heaps.end();) {
        auto &id = hit->first;
        auto &entry = hit->second;
        if (entry.heapClass != heapClass || !entry.heap || entry.sizeBytes < requiredBytes) {
            ++hit;
            continue;
        }
        if (entry.activeAllocations == 0u) {
            if (entry.isVolatile) {
                ++hit;
                continue;
            }
            if (!emptyFallbackHeap) {
                emptyFallbackId = id;
                emptyFallbackHeap = entry.heap;
            }
            ++hit;
            continue;
        }
        uint64_t usedSize = static_cast<uint64_t>([entry.heap usedSize]);
        if (usedSize + requiredBytes > entry.sizeBytes) {
            ++hit;
            continue;
        }
        uint64_t maxAvail = static_cast<uint64_t>([entry.heap maxAvailableSizeWithAlignment:align]);
        if (maxAvail >= requiredBytes && maxAvail < bestAvail) {
            bestAvail = maxAvail;
            bestId = id;
            bestHeap = entry.heap;
            if (bestAvail - requiredBytes < 16384ull) {
                break;
            }
        }
        ++hit;
    }
    if (bestHeap) {
        *outHeapId = bestId;
        return bestHeap;
    }
    if (emptyFallbackHeap) {
        uint64_t maxAvail = static_cast<uint64_t>([emptyFallbackHeap maxAvailableSizeWithAlignment:align]);
        if (maxAvail >= requiredBytes) {
            *outHeapId = emptyFallbackId;
            return emptyFallbackHeap;
        }
    }
    for (auto hit = ctx->heaps.begin(); hit != ctx->heaps.end();) {
        auto &entry = hit->second;
        if (entry.heapClass == heapClass && entry.activeAllocations == 0u && entry.isVolatile && entry.heap &&
            entry.sizeBytes >= requiredBytes) {
            if ([entry.heap setPurgeableState:MTLPurgeableStateNonVolatile] != MTLPurgeableStateEmpty) {
                entry.isVolatile = false;
                uint64_t maxAvail = static_cast<uint64_t>([entry.heap maxAvailableSizeWithAlignment:align]);
                if (maxAvail >= requiredBytes) {
                    *outHeapId = hit->first;
                    return entry.heap;
                }
            } else {
                rbx_metal::RemoveResidencyResourceImmediateLocked(ctx, entry.heap, entry.sizeBytes);
                hit = ctx->heaps.erase(hit);
                continue;
            }
        }
        ++hit;
    }

    MTLHeapDescriptor *hdesc = [[MTLHeapDescriptor alloc] init];
    hdesc.type = MTLHeapTypeAutomatic;
    hdesc.storageMode = storageMode;
    hdesc.hazardTrackingMode = MTLHazardTrackingModeTracked;
    uint64_t devCurBytes = ctx->device ? static_cast<uint64_t>([ctx->device currentAllocatedSize]) : 0ull;
    bool memWarn = ctx->asyncState &&
                   (ctx->asyncState->memoryWarningActive.load(std::memory_order_acquire) ||
                    ctx->asyncState->pendingMemoryTrim.load(std::memory_order_acquire));
    uint64_t effectiveCapacity = heapCapacityBytes;
    if ((memWarn || devCurBytes >= (900ull * 1024ull * 1024ull)) &&
        effectiveCapacity > (1024ull * 1024ull)) {
        effectiveCapacity = std::max<uint64_t>(1024ull * 1024ull, effectiveCapacity / 2ull);
    }
    hdesc.size = static_cast<NSUInteger>(std::max(effectiveCapacity, requiredBytes + 65536ull));
    id<MTLHeap> heap = [ctx->device newHeapWithDescriptor:hdesc];
    if (!heap) {
        *outHeapId = 0;
        return nil;
    }
    rbx_metal::TrackResidencyResourceLocked(ctx, heap);

    rbx_metal::HeapBucketEntry entry;
    entry.heap = heap;
    entry.sizeBytes = static_cast<uint64_t>([heap size]);
    entry.activeAllocations = 0;
    entry.heapClass = heapClass;
    uint64_t heapId = ctx->heaps.insert(std::move(entry));
    *outHeapId = heapId;
    return heap;
}

void ReclaimExcessEmptyHeapsLocked(rbx_metal::DeviceContext *ctx, rbx_metal::HeapClass heapClass) {
    if (!ctx) return;
    uint64_t completedSeq = rbx_metal::RefreshCompletedCmdSeqLocked(ctx);
    uint64_t doneM4 = rbx_metal::Metal4CompletedTickLocked(ctx);
    bool m4Idle = rbx_metal::IsMetal4QueueIdleLocked(ctx);
    uint32_t emptyCount = 0u;
    for (const auto &kv : ctx->heaps) {
        if (kv.second.heapClass == heapClass && kv.second.activeAllocations == 0u) {
            emptyCount++;
        }
    }
    if (emptyCount <= 1u) {
        return;
    }
    for (auto hit = ctx->heaps.begin(); hit != ctx->heaps.end() && emptyCount > 1u;) {
        if (hit->second.heapClass == heapClass && hit->second.activeAllocations == 0u) {
            if (hit->second.heap) {
                bool heapInFlight = (hit->second.lastUsedCmdSeq > completedSeq) ||
                    (!m4Idle && hit->second.lastUsedM4Tick > doneM4);
                rbx_metal::UntrackResidencyResourceLocked(ctx, hit->second.heap, hit->second.sizeBytes);
                if (heapInFlight) {
                    rbx_metal::DeferObjectRetirementLocked(ctx, hit->second.heap);
                }
            }
            hit = ctx->heaps.erase(hit);
            emptyCount--;
        } else {
            ++hit;
        }
    }
}

struct BcTranscodeUniforms {
    uint32_t blocksX;
    uint32_t blocksY;
    uint32_t depth;
    uint32_t srcRowBytes;
    uint32_t srcSliceBytes;
    uint32_t dstRowBytes;
    uint32_t dstSliceBytes;
    uint32_t regionWidth;
    uint32_t regionHeight;
    uint32_t flags;
    uint32_t pad0;
    uint32_t pad1;
};

static id<MTLBuffer> AcquireReadbackStagingLocked(
    rbx_metal::DeviceContext *ctx,
    uint64_t neededBytes,
    bool *outOwnedPersistent) {
    *outOwnedPersistent = false;
    if (!ctx || neededBytes == 0ull) return nil;
    if (!ctx->readbackStagingBusy && neededBytes <= rbx_metal::kMaxReadbackStagingBytes) {
        if (!ctx->readbackStagingBuf || ctx->readbackStagingCap < neededBytes) {
            uint64_t newCap = 256ull * 1024ull;
            while (newCap < neededBytes && newCap < rbx_metal::kMaxReadbackStagingBytes) {
                newCap *= 2ull;
            }
            newCap = std::min(newCap, rbx_metal::kMaxReadbackStagingBytes);
            if (ctx->readbackStagingBuf) {
                rbx_metal::ReleaseReadbackStagingLocked(ctx);
            }
            id<MTLBuffer> newBuf = [ctx->device newBufferWithLength:static_cast<NSUInteger>(newCap)
                                                            options:MTLResourceStorageModeShared];
            if (newBuf) {
                rbx_metal::TrackResidencyResourceLocked(ctx, newBuf);
                ctx->readbackStagingBuf = newBuf;
                ctx->readbackStagingCap = newCap;
            }
        }
        if (ctx->readbackStagingBuf && ctx->readbackStagingCap >= neededBytes) {
            ctx->readbackStagingBusy = true;
            *outOwnedPersistent = true;
            return ctx->readbackStagingBuf;
        }
    }
    id<MTLBuffer> tmp = [ctx->device newBufferWithLength:static_cast<NSUInteger>(neededBytes)
                                                 options:MTLResourceStorageModeShared];
    if (!tmp) return nil;
    rbx_metal::TrackTransientResidencyLocked(ctx, tmp, neededBytes);
    return tmp;
}

struct ReadbackStagingGuard {
    std::unique_lock<std::mutex> &lk;
    rbx_metal::DeviceContext *ctx;
    bool ownedPersistent;
    bool retireOnError = false;

    ~ReadbackStagingGuard() {
        if (!ownedPersistent || !ctx) return;
        if (!lk.owns_lock()) {
            lk.lock();
        }
        if (retireOnError && ctx->readbackStagingBuf) {
            id<MTLBuffer> stale = ctx->readbackStagingBuf;
            uint64_t staleCap = ctx->readbackStagingCap;
            ctx->readbackStagingBuf = nil;
            ctx->readbackStagingCap = 0ull;
            rbx_metal::UntrackResidencyResourceLocked(ctx, stale, staleCap);
            rbx_metal::DeferObjectRetirementLocked(ctx, stale);
        }
        ctx->readbackStagingBusy = false;
    }
};

static bool AllocateTempPrivateScratchLocked(
    rbx_metal::DeviceContext *ctx,
    uint64_t sizeBytes,
    uint64_t alignBytes,
    id<MTLBuffer> *outBuf,
    uint64_t *outOffset) {
    if (!ctx || !outBuf || !outOffset || sizeBytes == 0ull) return false;
    if (sizeBytes <= rbx_metal::kPrivateScratchRingChunkBytes) {
        __unsafe_unretained id<MTLBuffer> tmpRing = nil;
        if (rbx_metal::AllocatePrivateScratchSpaceLocked(ctx, sizeBytes, alignBytes, &tmpRing, outOffset) &&
            tmpRing) {
            *outBuf = tmpRing;
            return true;
        }
    }
    id<MTLBuffer> tmp = [ctx->device newBufferWithLength:static_cast<NSUInteger>(sizeBytes)
                                                 options:MTLResourceStorageModePrivate];
    if (!tmp) return false;
    rbx_metal::TrackTransientResidencyLocked(ctx, tmp, sizeBytes);
    *outBuf = tmp;
    *outOffset = 0ull;
    return true;
}

bool EncodeTranscodeBcBufferToTextureLocked(
    rbx_metal::DeviceContext *ctx,
    id<MTLBuffer> srcBuf,
    uint64_t srcOffset,
    uint64_t srcRowBytes,
    uint64_t srcSliceBytes,
    uint32_t pixelFormat,
    id<MTLTexture> dstTex,
    NSUInteger dstSlice,
    NSUInteger dstLevel,
    uint32_t dstX,
    uint32_t dstY,
    uint32_t dstZ,
    uint32_t regionWidth,
    uint32_t regionHeight,
    uint32_t depth,
    bool srcIsImmutableStaging = false,
    bool preload = false,
    bool dstInBindless = true) {
    if (!ctx || !srcBuf || !dstTex || regionWidth == 0u || regionHeight == 0u || depth == 0u) {
        return false;
    }
    if (preload && !ctx->useMetal4Commands) {
        return false;
    }
    if ((srcOffset & 3ull) != 0ull || (srcRowBytes & 3ull) != 0ull || (srcSliceBytes & 3ull) != 0ull) {
        return false;
    }
    if (!rbx_metal::EnsureBcTranscodePipelinesLocked(ctx) || !ctx->bcTranscode) {
        return false;
    }

    const auto &bc = *ctx->bcTranscode;
    id<MTLComputePipelineState> pso = nil;
    uint32_t flags = 0u;
    bool isHdr = false;
    uint32_t dstBlockBytes = 0u;
    switch (pixelFormat) {
        case RBX_METAL_FMT_BC1_RGBA_UNORM:
        case RBX_METAL_FMT_BC1_RGBA_SRGB:
            pso = bc.bc1;
            dstBlockBytes = 8u;
            break;
        case RBX_METAL_FMT_BC2_UNORM:
        case RBX_METAL_FMT_BC2_SRGB:
            pso = bc.bc2;
            dstBlockBytes = 16u;
            break;
        case RBX_METAL_FMT_BC3_UNORM:
        case RBX_METAL_FMT_BC3_SRGB:
            pso = bc.bc3;
            dstBlockBytes = 16u;
            break;
        case RBX_METAL_FMT_BC4_UNORM:
        case RBX_METAL_FMT_BC4_SNORM:
            pso = bc.bc4;
            flags = (pixelFormat == RBX_METAL_FMT_BC4_SNORM) ? 1u : 0u;
            dstBlockBytes = 8u;
            break;
        case RBX_METAL_FMT_BC5_UNORM:
        case RBX_METAL_FMT_BC5_SNORM:
            pso = bc.bc5;
            flags = (pixelFormat == RBX_METAL_FMT_BC5_SNORM) ? 1u : 0u;
            dstBlockBytes = 16u;
            break;
        case RBX_METAL_FMT_BC6H_UF16:
            pso = bc.bc6h;
            flags = 0u;
            isHdr = true;
            dstBlockBytes = 4u;
            break;
        case RBX_METAL_FMT_BC6H_SF16:
            pso = bc.bc6h;
            flags = 1u;
            isHdr = true;
            dstBlockBytes = 8u;
            break;
        case RBX_METAL_FMT_BC7_UNORM:
        case RBX_METAL_FMT_BC7_SRGB:
            pso = bc.bc7;
            dstBlockBytes = 16u;
            break;
        default:
            return false;
    }
    if (!pso || dstBlockBytes == 0u) {
        return false;
    }

    uint32_t blocksX = (regionWidth + 3u) / 4u;
    uint32_t blocksY = (regionHeight + 3u) / 4u;
    uint64_t dstBpr = isHdr
        ? AlignUpU64(static_cast<uint64_t>(regionWidth) * dstBlockBytes, dstBlockBytes)
        : (static_cast<uint64_t>(blocksX) * dstBlockBytes);
    uint64_t dstBpi = isHdr ? (dstBpr * regionHeight) : (dstBpr * blocksY);
    uint64_t dstTotal = dstBpi * depth;
    uint64_t maxBufLen = rbx_metal::DeviceMaxBufferLengthLocked(ctx);
    if (dstTotal == 0ull || dstTotal > maxBufLen ||
        dstBpr > 32767ull * dstBlockBytes ||
        srcRowBytes > UINT32_MAX || srcSliceBytes > UINT32_MAX ||
        dstBpr > UINT32_MAX || dstBpi > UINT32_MAX) {
        return false;
    }

    id<MTLBuffer> tmpOut = nil;
    uint64_t tmpOutOff = 0ull;
    if (!AllocateTempPrivateScratchLocked(ctx, dstTotal, 256ull, &tmpOut, &tmpOutOff) || !tmpOut) {
        return false;
    }

    if (ctx->useMetal4Commands) {
        auto &q = preload ? ctx->m4PendingPreloadBcCopies : ctx->m4PendingBcCopies;
        bool needFlush = (q.size() >= 32u);
        if (!needFlush) {
            uint64_t outEnd = tmpOutOff + dstTotal;
            for (const auto &pending : q) {
                if ((pending.dstTex == dstTex && pending.dstSlice == dstSlice && pending.dstLevel == dstLevel) ||
                    (pending.srcBuf == tmpOut && pending.srcOff < outEnd && tmpOutOff < pending.srcOff + pending.srcBytes)) {
                    needFlush = true;
                    break;
                }
            }
        }
        if (needFlush) {
            rbx_metal::FlushPendingBcCopiesLocked(ctx, preload);
        }
    }

    BcTranscodeUniforms u{};
    u.blocksX = blocksX;
    u.blocksY = blocksY;
    u.depth = depth;
    u.srcRowBytes = static_cast<uint32_t>(srcRowBytes);
    u.srcSliceBytes = static_cast<uint32_t>(srcSliceBytes);
    u.dstRowBytes = static_cast<uint32_t>(dstBpr);
    u.dstSliceBytes = static_cast<uint32_t>(dstBpi);
    u.regionWidth = regionWidth;
    u.regionHeight = regionHeight;
    u.flags = flags;

    NSUInteger maxThreads = std::max<NSUInteger>(1u, [pso maxTotalThreadsPerThreadgroup]);
    NSUInteger tgX = std::min<NSUInteger>(8u, std::max<NSUInteger>(1u, blocksX));
    NSUInteger tgY = std::min<NSUInteger>(8u, std::max<NSUInteger>(1u, blocksY));
    while (tgX * tgY > maxThreads && tgY > 1u) tgY >>= 1u;
    while (tgX * tgY > maxThreads && tgX > 1u) tgX >>= 1u;

    uint64_t srcTotal = (srcSliceBytes > 0ull)
        ? (srcSliceBytes * depth)
        : (srcRowBytes * blocksY * depth);
    if (!rbx_metal::EncodeInternalComputeDispatchLocked(
            ctx,
            pso,
            srcBuf, srcOffset,
            tmpOut, tmpOutOff,
            &u, sizeof(u), 2u,
            nil, nil,
            MTLSizeMake(blocksX, blocksY, depth),
            MTLSizeMake(tgX, tgY, 1u),
            srcTotal,
            dstTotal,
            srcIsImmutableStaging,
            preload)) {
        return false;
    }

    MTLTextureType dstType = [dstTex textureType];
    NSUInteger imgStride = (dstType == MTLTextureType3D || depth > 1u) ? static_cast<NSUInteger>(dstBpi) : 0u;
    if (ctx->useMetal4Commands) {
        auto &q = preload ? ctx->m4PendingPreloadBcCopies : ctx->m4PendingBcCopies;
        q.push_back(rbx_metal::PendingBcTexCopy{
            tmpOut,
            tmpOutOff,
            dstTotal,
            static_cast<NSUInteger>(dstBpr),
            imgStride,
            MTLSizeMake(regionWidth, regionHeight, depth),
            dstTex,
            dstSlice,
            dstLevel,
            MTLOriginMake(dstX, dstY, dstZ),
            dstInBindless,
        });
        return true;
    }
    return rbx_metal::EncodeCopyBufferToTextureLocked(
        ctx,
        /*preload=*/false,
        tmpOut,
        tmpOutOff,
        static_cast<NSUInteger>(dstBpr),
        imgStride,
        MTLSizeMake(regionWidth, regionHeight, depth),
        dstTex,
        dstSlice,
        dstLevel,
        MTLOriginMake(dstX, dstY, dstZ),
        MTLBlitOptionNone,
        /*srcIsImmutableStaging=*/false,
        /*srcByteSizeOverride=*/dstTotal);
}

} // namespace

namespace rbx_metal {

id<MTLBuffer> AllocateSmallSharedHeapBufferLocked(
    DeviceContext *ctx,
    uint64_t sizeBytes,
    uint64_t *outHeapId) {
    if (outHeapId) *outHeapId = 0ull;
    if (!ctx || sizeBytes == 0ull || sizeBytes > DeviceMaxBufferLengthLocked(ctx)) {
        return nil;
    }
    const MTLResourceOptions opts = MTLResourceStorageModeShared;
    if (sizeBytes <= kSmallSharedBufferMaxBytes) {
        MTLSizeAndAlign sa = [ctx->device heapBufferSizeAndAlignWithLength:static_cast<NSUInteger>(sizeBytes)
                                                                  options:opts];
        uint64_t heapId = 0ull;
        id<MTLHeap> heap = EnsureHeapLocked(
            ctx,
            HeapClass::SmallSharedBuffer,
            static_cast<uint64_t>(sa.size),
            static_cast<uint64_t>(sa.align),
            kSmallSharedBufferHeapBytes,
            MTLStorageModeShared,
            &heapId);
        if (heap) {
            id<MTLBuffer> buf = [heap newBufferWithLength:static_cast<NSUInteger>(sizeBytes) options:opts];
            if (buf) {
                auto hit = ctx->heaps.find(heapId);
                if (hit != ctx->heaps.end()) {
                    hit->second.activeAllocations++;
                }
                if (outHeapId) *outHeapId = heapId;
                return buf;
            }
        }
    }
    id<MTLBuffer> buf = [ctx->device newBufferWithLength:static_cast<NSUInteger>(sizeBytes) options:opts];
    if (buf) {
        TrackResidencyResourceLocked(ctx, buf);
    }
    return buf;
}

void ReleaseHeapOrResidencyBufferLocked(
    DeviceContext *ctx,
    id<MTLBuffer> buf,
    uint64_t heapId,
    uint64_t sizeBytes,
    bool inUse) {
    if (!ctx || !buf) return;
    if (heapId != 0ull) {
        auto hit = ctx->heaps.find(heapId);
        if (hit != ctx->heaps.end() && hit->second.activeAllocations > 0u) {
            if (inUse) {
                uint64_t holdSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
                hit->second.lastUsedCmdSeq = std::max(hit->second.lastUsedCmdSeq, holdSeq);
                uint64_t holdM4 = NextRetireM4TickLocked(ctx);
                hit->second.lastUsedM4Tick = std::max(hit->second.lastUsedM4Tick, holdM4);
            }
            hit->second.activeAllocations--;
            if (hit->second.activeAllocations == 0u && !inUse) {
                ReclaimExcessEmptyHeapsLocked(ctx, hit->second.heapClass);
            }
        }
        if (inUse) {
            DeferObjectRetirementLocked(ctx, buf);
        }
        return;
    }
    if (inUse) {
        UntrackResidencyResourceLocked(ctx, buf, sizeBytes);
        DeferObjectRetirementLocked(ctx, buf);
    } else {
        RemoveResidencyResourceImmediateLocked(ctx, buf, sizeBytes);
    }
}

void ReclaimRetiredEmptyHeapsLocked(DeviceContext *ctx) {
    if (!ctx || ctx->heaps.size() <= 3u) return;
    uint64_t completedSeq = ctx->asyncState
        ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
        : 0ull;
    uint64_t doneM4 = Metal4CompletedTickLocked(ctx);
    bool m4Idle = IsMetal4QueueIdleLocked(ctx);
    uint32_t emptyByClass[3]{0u, 0u, 0u};
    for (const auto &kv : ctx->heaps) {
        if (kv.second.activeAllocations == 0u) {
            uint8_t cls = static_cast<uint8_t>(kv.second.heapClass);
            if (cls < 3u) emptyByClass[cls]++;
        }
    }
    if (emptyByClass[0] <= 1u && emptyByClass[1] <= 1u && emptyByClass[2] <= 1u) {
        return;
    }
    for (auto hit = ctx->heaps.begin(); hit != ctx->heaps.end();) {
        uint8_t cls = static_cast<uint8_t>(hit->second.heapClass);
        if (cls < 3u &&
            hit->second.activeAllocations == 0u &&
            emptyByClass[cls] > 1u &&
            hit->second.lastUsedCmdSeq <= completedSeq &&
            (m4Idle || hit->second.lastUsedM4Tick <= doneM4)) {
            if (hit->second.heap) {
                UntrackResidencyResourceLocked(ctx, hit->second.heap, hit->second.sizeBytes);
            }
            hit = ctx->heaps.erase(hit);
            emptyByClass[cls]--;
        } else {
            ++hit;
        }
    }
}

void SyncTextureBufferIfStaleLocked(DeviceContext *ctx, TextureRecord &rec) {
    auto clearStale = [&]() {
        if (rec.markedStale != 0u) {
            rec.markedStale = 0u;
            if (rec.selfHandle != 0ull && ctx) {
                ctx->staleSourceBufTextures.erase(rec.selfHandle);
            }
        }
    };
    if (!ctx || rec.sourceBufferHandle == 0u || rec.isAlias != 0u) {
        clearStale();
        return;
    }
    auto bit = ctx->buffers.find(rec.sourceBufferHandle);
    if (bit == ctx->buffers.end() || !bit->second.buffer) {
        rec.sourceBufferHandle = 0u;
        clearStale();
        return;
    }
    bool hasOverlappingShadow =
        !bit->second.inPassShadows.empty() &&
        (rec.sourceBufferSize == 0ull ||
         HasOverlappingInPassShadowLocked(bit->second, rec.sourceBufferOffset, rec.sourceBufferSize));
    if (hasOverlappingShadow) {
        if (HasActiveComputeEncLocked(ctx)) {
            FlushInPassShadowsForBufferIntoActiveComputeLocked(ctx, rec.sourceBufferHandle);
        } else {
            EndActiveEncodersLocked(ctx);
        }
        bit = ctx->buffers.find(rec.sourceBufferHandle);
        if (bit == ctx->buffers.end() || !bit->second.buffer) {
            rec.sourceBufferHandle = 0u;
            clearStale();
            return;
        }
    }
    if (bit->second.writeGeneration == rec.sourceWriteGeneration) {
        clearStale();
        return;
    }
    uint64_t avail = (bit->second.sizeBytes > rec.sourceBufferOffset)
        ? (bit->second.sizeBytes - rec.sourceBufferOffset)
        : 0ull;
    uint64_t span = std::min(rec.sourceBufferSize, avail);
    if (span == 0ull) {
        rec.sourceWriteGeneration = bit->second.writeGeneration;
        clearStale();
        return;
    }
    bool backgrounded = ctx->asyncState && ctx->asyncState->backgrounded.load(std::memory_order_acquire);
    bool inActivePass = ShouldUsePreloadForActiveEncLocked(ctx);
    if (inActivePass &&
        bit->second.lastActiveCmdTag != ctx->activeCmdTag &&
        !backgrounded &&
        HasAnyQueueLocked(ctx)) {
        bool encoded = false;
        if (rec.backingBuffer) {
            uint64_t dstLen = static_cast<uint64_t>([rec.backingBuffer length]);
            uint64_t copyLen = std::min(span, dstLen);
            if (copyLen > 0ull) {
                encoded = EncodeCopyBufferLocked(
                    ctx, /*preload=*/true, bit->second.buffer, rec.sourceBufferOffset, rec.backingBuffer, 0ull, copyLen, /*dstMayAliasTexture=*/true);
            }
        } else if (rec.texture && rec.height > 0u) {
            uint32_t bpr = static_cast<uint32_t>(rec.sourceBufferSize / std::max(1u, rec.height));
            if (bpr > 0u && span >= rec.sourceBufferSize) {
                encoded = EncodeCopyBufferToTextureLocked(
                    ctx, /*preload=*/true, bit->second.buffer, rec.sourceBufferOffset,
                    bpr, 0, MTLSizeMake(std::max(1u, rec.width), std::max(1u, rec.height), 1u),
                    rec.texture, 0, 0, MTLOriginMake(0, 0, 0), MTLBlitOptionNone);
            }
        }
        if (encoded) {
            uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
            rec.sourceWriteGeneration = bit->second.writeGeneration;
            clearStale();
            bit->second.lastPreloadTag = ctx->pendingPreloadTag;
            rec.lastPreloadTag = ctx->pendingPreloadTag;
            bit->second.lastUsedCmdSeq = std::max(bit->second.lastUsedCmdSeq, nextSeq);
            rec.lastUsedCmdSeq = std::max(rec.lastUsedCmdSeq, nextSeq);
            return;
        }
    }

    // Preserve active Metal 3 compute encoder & pipeline if activeCmd modified the source buffer mid-pass.
    // On Metal 4, compute and blit share one unified MTL4ComputeCommandEncoder, so no close/reopen is needed!
    id<MTLComputePipelineState> restoreComputePso = nil;
    uint32_t restoreTgX = 1u, restoreTgY = 1u, restoreTgZ = 1u;
    uint32_t restoreReqComputeMask = 0u;
    if (!ctx->useMetal4Commands && ctx->computeEnc != nil) {
        restoreComputePso = ctx->boundComputePso;
        restoreTgX = ctx->boundTgX;
        restoreTgY = ctx->boundTgY;
        restoreTgZ = ctx->boundTgZ;
        restoreReqComputeMask = ctx->boundComputeReqBufMask;
    }

    bool encoded = false;
    if (rec.backingBuffer) {
        uint64_t dstLen = static_cast<uint64_t>([rec.backingBuffer length]);
        uint64_t copyLen = std::min(span, dstLen);
        if (copyLen > 0ull) {
            encoded = EncodeCopyBufferLocked(
                ctx, /*preload=*/false, bit->second.buffer, rec.sourceBufferOffset, rec.backingBuffer, 0ull, copyLen, /*dstMayAliasTexture=*/true);
        }
    } else if (rec.texture && rec.height > 0u) {
        uint32_t bpr = static_cast<uint32_t>(rec.sourceBufferSize / std::max(1u, rec.height));
        if (bpr > 0u && span >= rec.sourceBufferSize) {
            encoded = EncodeCopyBufferToTextureLocked(
                ctx, /*preload=*/false, bit->second.buffer, rec.sourceBufferOffset,
                bpr, 0, MTLSizeMake(std::max(1u, rec.width), std::max(1u, rec.height), 1u),
                rec.texture, 0, 0, MTLOriginMake(0, 0, 0), MTLBlitOptionNone);
        }
    }
    if (!encoded) {
        return;
    }
    rec.sourceWriteGeneration = bit->second.writeGeneration;
    clearStale();
    uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
    TouchBufferInActiveCmdLocked(
        ctx, bit->second, nextSeq, rec.sourceBufferOffset, rec.sourceBufferSize, /*isWrite=*/false);
    rec.lastActiveCmdTag = ctx->activeCmdTag;
    rec.lastUsedCmdSeq = nextSeq;

    if (restoreComputePso) {
        id<MTLComputeCommandEncoder> comp = EnsureComputeEncoderLocked(ctx);
        if (comp) {
            [comp setComputePipelineState:restoreComputePso];
            ctx->boundComputePso = restoreComputePso;
            ctx->boundTgX = restoreTgX;
            ctx->boundTgY = restoreTgY;
            ctx->boundTgZ = restoreTgZ;
            ctx->boundComputeReqBufMask = restoreReqComputeMask;
        }
    }
}

static void FlushSingleFallbackTextureLocked(
    DeviceContext *ctx,
    uint64_t texHandle,
    uint64_t nextSeq) {
    auto tit = ctx->textures.find(texHandle);
    if (tit == ctx->textures.end() || tit->second.fallbackDirtyWrite == 0u) {
        return;
    }
    tit->second.fallbackDirtyWrite = 0u;
    if (!tit->second.backingBuffer || tit->second.sourceBufferHandle == 0u) {
        return;
    }
    auto bit = ctx->buffers.find(tit->second.sourceBufferHandle);
    if (bit == ctx->buffers.end() || !bit->second.buffer) {
        return;
    }
    if (!bit->second.inPassShadows.empty()) {
        uint64_t srcBufH = tit->second.sourceBufferHandle;
        if (HasActiveComputeEncLocked(ctx)) {
            FlushInPassShadowsForBufferIntoActiveComputeLocked(ctx, srcBufH);
        } else {
            EndActiveEncodersLocked(ctx);
        }
        tit = ctx->textures.find(texHandle);
        if (tit == ctx->textures.end() || !tit->second.backingBuffer || tit->second.sourceBufferHandle != srcBufH) {
            return;
        }
        bit = ctx->buffers.find(srcBufH);
        if (bit == ctx->buffers.end() || !bit->second.buffer) {
            return;
        }
    }
    uint64_t avail = (bit->second.sizeBytes > tit->second.sourceBufferOffset)
        ? (bit->second.sizeBytes - tit->second.sourceBufferOffset)
        : 0ull;
    uint64_t dstLen = static_cast<uint64_t>([tit->second.backingBuffer length]);
    uint64_t copyLen = std::min({tit->second.sourceBufferSize, avail, dstLen});
    if (copyLen == 0ull) {
        return;
    }
    if (!EncodeCopyBufferLocked(
            ctx, /*preload=*/false, tit->second.backingBuffer, 0ull,
            bit->second.buffer, tit->second.sourceBufferOffset, copyLen,
            /*dstMayAliasTexture=*/rbx_metal::DoesRangeOverlapTextureAliasLocked(
                bit->second, tit->second.sourceBufferOffset, copyLen))) {
        return;
    }
    rbx_metal::BumpBufferWriteGenerationLocked(
        ctx, bit->second, tit->second.sourceBufferOffset, copyLen, texHandle);
    TouchBufferInActiveCmdLocked(
        ctx, bit->second, nextSeq, tit->second.sourceBufferOffset, copyLen, /*isWrite=*/true, /*forceAllDirty=*/false);
    tit->second.sourceWriteGeneration = bit->second.writeGeneration;
    if (tit->second.markedStale != 0u) {
        tit->second.markedStale = 0u;
        ctx->staleSourceBufTextures.erase(texHandle);
    }
    tit->second.lastActiveCmdTag = ctx->activeCmdTag;
    tit->second.lastUsedCmdSeq = nextSeq;
}

void FlushDirtyFallbackTextureBuffersLocked(DeviceContext *ctx) {
    if (!ctx || ctx->dirtyFallbackTextures.empty()) return;
    std::vector<uint64_t> handles;
    handles.swap(ctx->dirtyFallbackTextures);
    uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
    for (uint64_t texHandle : handles) {
        FlushSingleFallbackTextureLocked(ctx, texHandle, nextSeq);
    }
}

void FlushDirtyFallbackForBufferLocked(DeviceContext *ctx, uint64_t bufHandle) {
    if (!ctx || ctx->dirtyFallbackTextures.empty()) return;
    if (bufHandle == 0u) {
        FlushDirtyFallbackTextureBuffersLocked(ctx);
        return;
    }
    uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
    std::vector<uint64_t> remaining;
    remaining.reserve(ctx->dirtyFallbackTextures.size());
    for (uint64_t texHandle : ctx->dirtyFallbackTextures) {
        auto tit = ctx->textures.find(texHandle);
        if (tit != ctx->textures.end() &&
            tit->second.fallbackDirtyWrite != 0u &&
            tit->second.sourceBufferHandle == bufHandle) {
            FlushSingleFallbackTextureLocked(ctx, texHandle, nextSeq);
        } else if (tit != ctx->textures.end() && tit->second.fallbackDirtyWrite != 0u) {
            remaining.push_back(texHandle);
        }
    }
    ctx->dirtyFallbackTextures.swap(remaining);
}

uint32_t ApplyDirectSsdStreamingToOpenGameFds(bool force) {
#if !defined(F_GETPATH) || !defined(F_NOCACHE)
    (void)force;
    return 0u;
#else
    static std::atomic<int64_t> sLastSweepMs{0};
    int64_t nowMs = std::chrono::duration_cast<std::chrono::milliseconds>(
                        std::chrono::steady_clock::now().time_since_epoch())
                        .count();
    int64_t prevMs = sLastSweepMs.load(std::memory_order_relaxed);
    if (!force && prevMs != 0 && (nowMs - prevMs) < 4000) {
        return 0u;
    }
    sLastSweepMs.store(nowMs, std::memory_order_relaxed);

    auto endsWith = [](const std::string &str, const char *suffix) -> bool {
        size_t slen = std::strlen(suffix);
        return str.size() >= slen && str.compare(str.size() - slen, slen, suffix) == 0;
    };
    auto isArchiveShard = [](const std::string &str) -> bool {
        size_t pos = str.rfind(".mtlarchive.s");
        if (pos == std::string::npos) return false;
        size_t d = pos + 13u;
        if (d >= str.size()) return false;
        for (; d < str.size(); ++d) {
            if (!std::isdigit(static_cast<unsigned char>(str[d]))) return false;
        }
        return true;
    };

    uint32_t tagged = 0u;
    char pathBuf[PATH_MAX];
    for (int fd = 3; fd < 512; ++fd) {
        int fl = fcntl(fd, F_GETFL);
        if (fl < 0) {
            continue;
        }
        int accMode = fl & O_ACCMODE;
        if (accMode != O_RDONLY && accMode != O_RDWR) {
            continue;
        }
        if (fcntl(fd, F_GETPATH, pathBuf) != 0) {
            continue;
        }
        struct stat st{};
        if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
            continue;
        }
        std::string lowerPath(pathBuf);
        for (char &ch : lowerPath) {
            ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
        }
        bool isStagesSpill = st.st_size >= (1ll * 1024ll * 1024ll) && endsWith(lowerPath, "stages_v1.bin");
        if (accMode == O_RDWR && !isStagesSpill) {
            continue;
        }
        bool isGameContainer =
            st.st_size >= (4ll * 1024ll * 1024ll) &&
            (endsWith(lowerPath, ".nsp") || endsWith(lowerPath, ".xci") ||
             endsWith(lowerPath, ".nca") || endsWith(lowerPath, ".nsz"));
        // Do NOT tag hot shader/archive caches (stages_v*.bin, .mtlarchive, .sN) with F_NOCACHE:
        // repeated random reads during prewarm/compile/rehydration benefit directly from the iOS page cache.
        bool isCacheFile =
            st.st_size >= (1ll * 1024ll * 1024ll) &&
            (endsWith(lowerPath, "guest.data") || endsWith(lowerPath, "shared.data"));
        (void)isStagesSpill;
        (void)isArchiveShard;
        if ((isGameContainer || isCacheFile) && fcntl(fd, F_NOCACHE, 1) == 0) {
            tagged++;
        }
    }
    return tagged;
#endif
}

} // namespace rbx_metal

extern "C" {

rbx_metal_status_t rbx_metal_buffer_create(
    rbx_metal_device_t device,
    uint64_t size,
    uint32_t storage,
    uint32_t usage,
    uint8_t allow_heap_suballoc,
    rbx_metal_buffer_t *out_buffer) {
    if (!out_buffer || size == 0) {
        return RBX_METAL_ERR_INVALID_ARG;
    }
    *out_buffer = 0;
    if (storage == RBX_METAL_STORAGE_MEMORYLESS || storage == RBX_METAL_STORAGE_UNIFIED_NOCOPY) {
        return RBX_METAL_ERR_INVALID_ARG;
    }

    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) {
        return RBX_METAL_ERR_NO_DEVICE;
    }

    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        uint64_t maxLen = rbx_metal::DeviceMaxBufferLengthLocked(ctx);
        if (size > maxLen) {
            return RBX_METAL_ERR_OOM;
        }

        MTLResourceOptions opts = StorageToResourceOptions(storage);
        id<MTLBuffer> buffer = nil;
        uint64_t heapId = 0;

        if (allow_heap_suballoc &&
            storage == RBX_METAL_STORAGE_SHARED &&
            size <= rbx_metal::kSmallSharedBufferMaxBytes) {
            MTLSizeAndAlign sa = [ctx->device heapBufferSizeAndAlignWithLength:static_cast<NSUInteger>(size) options:opts];
            id<MTLHeap> heap = EnsureHeapLocked(
                ctx,
                rbx_metal::HeapClass::SmallSharedBuffer,
                static_cast<uint64_t>(sa.size),
                static_cast<uint64_t>(sa.align),
                rbx_metal::kSmallSharedBufferHeapBytes,
                MTLStorageModeShared,
                &heapId);
            if (heap) {
                buffer = [heap newBufferWithLength:static_cast<NSUInteger>(size) options:opts];
                if (!buffer) {
                    heapId = 0;
                }
            }
        }

        if (!buffer) {
            buffer = [ctx->device newBufferWithLength:static_cast<NSUInteger>(size) options:opts];
        }
        if (!buffer) {
            return RBX_METAL_ERR_OOM;
        }

        if (heapId != 0) {
            auto hit = ctx->heaps.find(heapId);
            if (hit != ctx->heaps.end()) {
                hit->second.activeAllocations++;
            }
        } else {
            rbx_metal::TrackResidencyResourceLocked(ctx, buffer);
        }

        rbx_metal::BufferRecord rec;
        rec.buffer = buffer;
        rec.sizeBytes = size;
        rec.gpuAddress = [buffer gpuAddress];
        rec.storage = storage;
        rec.usage = usage;
        rec.heapId = heapId;
        rec.hostPtr = (storage == RBX_METAL_STORAGE_SHARED) ? [buffer contents] : nullptr;
        uint64_t handle = ctx->buffers.insert(std::move(rec));

        if (storage == RBX_METAL_STORAGE_SHARED) {
            ctx->sharedBuffersBytes += size;
            ctx->sharedBuffersCount++;
        } else {
            ctx->privateBuffersBytes += size;
            ctx->privateBuffersCount++;
        }
        rbx_metal::UpdatePeakAllocated(ctx);
        *out_buffer = handle;
    }
    return RBX_METAL_OK;
}

rbx_metal_status_t rbx_metal_buffer_create_unified_nocopy(
    rbx_metal_device_t device,
    void *host_ptr,
    uint64_t size,
    uint32_t usage,
    rbx_metal_release_cb_t release_cb,
    void *user_ctx,
    rbx_metal_buffer_t *out_buffer) {
    if (!out_buffer || !host_ptr || size == 0) {
        return RBX_METAL_ERR_INVALID_ARG;
    }
    *out_buffer = 0;

    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) {
        return RBX_METAL_ERR_NO_DEVICE;
    }
    if (!ctx->caps.supports_nocopy_16k) {
        return RBX_METAL_ERR_UNSUPPORTED;
    }

    uint64_t page = ctx->caps.page_size_bytes ? ctx->caps.page_size_bytes : 16384ull;
    if ((reinterpret_cast<uintptr_t>(host_ptr) % page) != 0 || (size % page) != 0) {
        return RBX_METAL_ERR_ALIGNMENT;
    }

    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        uint64_t maxLen = rbx_metal::DeviceMaxBufferLengthLocked(ctx);
        if (size > maxLen) {
            return RBX_METAL_ERR_OOM;
        }

        id<MTLBuffer> buffer = nil;
        @try {
            buffer = [ctx->device
                newBufferWithBytesNoCopy:host_ptr
                                  length:static_cast<NSUInteger>(size)
                                 options:MTLResourceStorageModeShared
                             deallocator:^(void *pointer, NSUInteger length) {
                                 if (release_cb) {
                                     release_cb(user_ctx, pointer, static_cast<uint64_t>(length));
                                 }
                             }];
        } @catch (NSException *) {
            buffer = nil;
        }
        if (!buffer) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }

        rbx_metal::TrackResidencyResourceLocked(ctx, buffer);

        rbx_metal::BufferRecord rec;
        rec.buffer = buffer;
        rec.sizeBytes = size;
        rec.gpuAddress = [buffer gpuAddress];
        rec.storage = RBX_METAL_STORAGE_UNIFIED_NOCOPY;
        rec.usage = usage;
        rec.heapId = 0;
        rec.hostPtr = [buffer contents];
        uint64_t handle = ctx->buffers.insert(std::move(rec));
        ctx->unifiedNoCopyBytes += size;
        ctx->unifiedNoCopyCount++;
        rbx_metal::UpdatePeakAllocated(ctx);
        *out_buffer = handle;
    }
    return RBX_METAL_OK;
}

void rbx_metal_buffer_destroy(rbx_metal_device_t device, rbx_metal_buffer_t buffer) {
    if (buffer == 0) return;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return;

    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto it = ctx->buffers.find(buffer);
        if (it == ctx->buffers.end()) {
            return;
        }
        const auto &rec = it->second;
        uint64_t completedSeq = rbx_metal::RefreshCompletedCmdSeqLocked(ctx);
        bool m4Busy = ctx->useMetal4Commands && !rbx_metal::IsMetal4QueueIdleLocked(ctx);
        bool aliasedInFlight = (rec.textureAliasCount > 0u || !rec.nonAliasSourceBufTexHandles.empty()) && m4Busy;
        bool inUse = (rbx_metal::HasActiveCmdLocked(ctx) && rec.lastActiveCmdTag == ctx->activeCmdTag) ||
                     (rec.lastUsedCmdSeq > 0ull && completedSeq < rec.lastUsedCmdSeq) ||
                     rbx_metal::IsResourcePreloadActiveLocked(ctx, rec.lastPreloadTag) ||
                     aliasedInFlight;
        if (rec.heapId == 0 && rec.buffer) {
            if (inUse) {
                rbx_metal::UntrackResidencyResourceLocked(ctx, rec.buffer, rec.sizeBytes);
            } else {
                rbx_metal::RemoveResidencyResourceImmediateLocked(ctx, rec.buffer, rec.sizeBytes);
            }
        }
        if (inUse && rec.buffer) {
            rbx_metal::DeferObjectRetirementLocked(ctx, rec.buffer);
        }
        if (rec.storage == RBX_METAL_STORAGE_UNIFIED_NOCOPY) {
            ctx->unifiedNoCopyBytes -= std::min(ctx->unifiedNoCopyBytes, rec.sizeBytes);
            if (ctx->unifiedNoCopyCount > 0) ctx->unifiedNoCopyCount--;
        } else if (rec.storage == RBX_METAL_STORAGE_SHARED) {
            ctx->sharedBuffersBytes -= std::min(ctx->sharedBuffersBytes, rec.sizeBytes);
            if (ctx->sharedBuffersCount > 0) ctx->sharedBuffersCount--;
        } else {
            ctx->privateBuffersBytes -= std::min(ctx->privateBuffersBytes, rec.sizeBytes);
            if (ctx->privateBuffersCount > 0) ctx->privateBuffersCount--;
        }
        if (rec.heapId != 0) {
            auto hit = ctx->heaps.find(rec.heapId);
            if (hit != ctx->heaps.end() && hit->second.activeAllocations > 0) {
                uint64_t holdSeq = inUse
                    ? (ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u)
                    : rec.lastUsedCmdSeq;
                hit->second.lastUsedCmdSeq = std::max(hit->second.lastUsedCmdSeq, holdSeq);
                uint64_t holdM4 = inUse ? rbx_metal::NextRetireM4TickLocked(ctx) : 0ull;
                hit->second.lastUsedM4Tick = std::max(hit->second.lastUsedM4Tick, holdM4);
                hit->second.activeAllocations--;
                if (hit->second.activeAllocations == 0 && !inUse) {
                    ReclaimExcessEmptyHeapsLocked(ctx, hit->second.heapClass);
                }
            }
        }
        if (!rec.nonAliasSourceBufTexHandles.empty()) {
            for (uint64_t th : rec.nonAliasSourceBufTexHandles) {
                ctx->staleSourceBufTextures.erase(th);
                auto tit = ctx->textures.find(th);
                if (tit != ctx->textures.end()) {
                    tit->second.markedStale = 0u;
                    tit->second.sourceBufferHandle = 0u;
                }
            }
        }
        if (!rec.textureAliasRanges.empty()) {
            for (const auto &ar : rec.textureAliasRanges) {
                auto tit = ctx->textures.find(ar.texHandle);
                if (tit != ctx->textures.end()) {
                    tit->second.sourceBufferHandle = 0u;
                    tit->second.ownsBufferAliasRef = 0u;
                }
            }
        }
        if (!rec.inPassShadows.empty()) {
            uint64_t removedBytes = 0ull;
            for (const auto &sh : rec.inPassShadows) {
                if (sh.end > sh.start) {
                    removedBytes += (sh.end - sh.start);
                }
            }
            ctx->inPassShadowTotalBytes -= std::min(ctx->inPassShadowTotalBytes, removedBytes);
            auto &handles = ctx->inPassShadowBufHandles;
            handles.erase(std::remove(handles.begin(), handles.end(), buffer), handles.end());
            ctx->inPassShadowGen++;
        }
        ctx->buffers.erase(it);
    }
}

void *rbx_metal_buffer_contents(
    rbx_metal_device_t device,
    rbx_metal_buffer_t buffer,
    uint64_t *out_size) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return nullptr;
    std::lock_guard<std::mutex> lock(ctx->mutex);
    auto it = ctx->buffers.find(buffer);
    if (it == ctx->buffers.end()) return nullptr;
    if (out_size) *out_size = it->second.sizeBytes;
    return it->second.hostPtr;
}

static bool TryRecordInPassShadowLocked(
    rbx_metal::DeviceContext *ctx,
    rbx_metal_buffer_t buffer,
    rbx_metal::BufferRecord &rec,
    uint64_t offset,
    const void *src,
    uint64_t size,
    bool fastRingOnly) {
    auto allocShadowSlice = [&](uint64_t targetOffset,
                                uint64_t sliceSize,
                                id<MTLBuffer> __unsafe_unretained *outBuf,
                                uint64_t *outOff,
                                uint64_t *outGpuAddr,
                                uint8_t **outPtr) -> bool {
#if TARGET_OS_OSX
        uint64_t baseAlign = ((targetOffset & 255ull) == 0ull) ? 256ull : 16ull;
#else
        uint64_t baseAlign = 16ull;
#endif
        uint64_t subAlign = targetOffset & 15ull;
        uint64_t allocSize = sliceSize + subAlign;
        if (allocSize > rbx_metal::kUploadRingMaxSuballocBytes) {
            return false;
        }
        if (fastRingOnly) {
            if (!ctx->uploadRingActive) {
                return false;
            }
            uint64_t alignedOff = (ctx->uploadRingOffset + baseAlign - 1ull) & ~(baseAlign - 1ull);
            if (alignedOff + allocSize > ctx->uploadRingActiveLen) {
                return false;
            }
        }
        __unsafe_unretained id<MTLBuffer> ringBuf = nil;
        uint64_t allocOff = 0ull;
        if (!rbx_metal::AllocateUploadSpaceLocked(ctx, allocSize, baseAlign, &ringBuf, &allocOff) ||
            !ringBuf) {
            return false;
        }
        uint64_t effOff = allocOff + subAlign;
        uint8_t *basePtr = (ringBuf == ctx->uploadRingActive && ctx->uploadRingActivePtr)
            ? ctx->uploadRingActivePtr
            : static_cast<uint8_t *>([ringBuf contents]);
        if (!basePtr) {
            return false;
        }
        uint64_t baseGpu = (ringBuf == ctx->uploadRingActive && ctx->uploadRingActiveGpuAddr != 0ull)
            ? ctx->uploadRingActiveGpuAddr
            : static_cast<uint64_t>([ringBuf gpuAddress]);
        *outBuf = ringBuf;
        *outOff = effOff;
        *outGpuAddr = baseGpu;
        *outPtr = basePtr + effOff;
        return true;
    };

    uint64_t end = offset + size;
    auto &shadows = rec.inPassShadows;
    auto adjBegin = std::lower_bound(
        shadows.begin(), shadows.end(), offset,
        [](const rbx_metal::BufferInPassShadow &s, uint64_t off) { return s.end < off; });
    auto adjEnd = adjBegin;
    while (adjEnd != shadows.end() && adjEnd->start <= end) {
        ++adjEnd;
    }
    auto ovBegin = adjBegin;
    while (ovBegin != adjEnd && ovBegin->end <= offset) {
        ++ovBegin;
    }
    auto ovEnd = ovBegin;
    while (ovEnd != adjEnd && ovEnd->start < end) {
        ++ovEnd;
    }
    size_t ovCount = static_cast<size_t>(std::distance(ovBegin, ovEnd));
    bool allCovered = true;
    uint64_t erasedBytes = 0ull;
    for (auto sit = ovBegin; sit != ovEnd; ++sit) {
        if (sit->start < offset || sit->end > end) {
            allCovered = false;
            break;
        }
        erasedBytes += (sit->end - sit->start);
    }

    // Coalesce adjacent and partially-overlapping slices into one contiguous shadow slice
    // so sequential small writes never fragment a buffer read into Partial.
    if (adjBegin != adjEnd && (!allCovered || adjBegin != ovBegin || adjEnd != ovEnd)) {
        bool canMerge = true;
        uint64_t adjErasedBytes = 0ull;
        uint64_t mergedStart = std::min(offset, adjBegin->start);
        uint64_t mergedEnd = std::max(end, std::prev(adjEnd)->end);
        uint64_t cursor = mergedStart;
        bool newUsed = false;
        for (auto sit = adjBegin; sit != adjEnd; ++sit) {
            if (!sit->shadowHostPtr) {
                canMerge = false;
                break;
            }
            if (!newUsed && offset <= sit->start) {
                if (offset > cursor) {
                    canMerge = false;
                    break;
                }
                cursor = std::max(cursor, end);
                newUsed = true;
            }
            if (sit->start > cursor) {
                canMerge = false;
                break;
            }
            cursor = std::max(cursor, sit->end);
            adjErasedBytes += (sit->end - sit->start);
        }
        if (canMerge && !newUsed) {
            if (offset > cursor) {
                canMerge = false;
            } else {
                cursor = std::max(cursor, end);
            }
        }
        if (canMerge && cursor == mergedEnd) {
            uint64_t mergedLen = mergedEnd - mergedStart;
            uint64_t netBase = ctx->inPassShadowTotalBytes - std::min(ctx->inPassShadowTotalBytes, adjErasedBytes);
            if (mergedLen <= rbx_metal::kInPassShadowMaxWriteBytes &&
                netBase <= rbx_metal::kInPassShadowMaxTotalBytes &&
                mergedLen <= rbx_metal::kInPassShadowMaxTotalBytes - netBase) {
                __unsafe_unretained id<MTLBuffer> shadowBuf = nil;
                uint64_t shadowOff = 0ull;
                uint64_t shadowGpuAddr = 0ull;
                uint8_t *dstPtr = nullptr;
                if (allocShadowSlice(mergedStart, mergedLen, &shadowBuf, &shadowOff, &shadowGpuAddr, &dstPtr)) {
                    for (auto sit = adjBegin; sit != adjEnd; ++sit) {
                        uint64_t sLen = sit->end - sit->start;
                        std::memcpy(dstPtr + (sit->start - mergedStart), sit->shadowHostPtr, static_cast<size_t>(sLen));
                    }
                    std::memcpy(dstPtr + (offset - mergedStart), src, static_cast<size_t>(size));
                    bool wasEmpty = shadows.empty();
                    ctx->inPassShadowTotalBytes = netBase + mergedLen;
                    auto insertPos = shadows.erase(adjBegin, adjEnd);
                    shadows.insert(
                        insertPos,
                        rbx_metal::BufferInPassShadow{mergedStart, mergedEnd, shadowBuf, shadowOff, shadowGpuAddr, dstPtr});
                    if (wasEmpty) {
                        ctx->inPassShadowBufHandles.push_back(buffer);
                    }
                    ctx->inPassShadowGen++;
                    uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
                    rbx_metal::TouchBufferInActiveCmdLocked(
                        ctx, rec, nextSeq, offset, size, /*isWrite=*/false, /*forceAllDirty=*/false);
                    return true;
                }
            }
        }
    }

    if (allCovered && (shadows.size() - ovCount) < rbx_metal::kInPassShadowMaxPerBuffer) {
        __unsafe_unretained id<MTLBuffer> shadowBuf = nil;
        uint64_t shadowOff = 0ull;
        uint64_t shadowGpuAddr = 0ull;
        uint8_t *dstPtr = nullptr;
        if (allocShadowSlice(offset, size, &shadowBuf, &shadowOff, &shadowGpuAddr, &dstPtr)) {
            std::memcpy(dstPtr, src, static_cast<size_t>(size));
            bool wasEmpty = shadows.empty();
            ctx->inPassShadowTotalBytes -= std::min(ctx->inPassShadowTotalBytes, erasedBytes);
            auto insertPos = shadows.erase(ovBegin, ovEnd);
            shadows.insert(
                insertPos,
                rbx_metal::BufferInPassShadow{offset, end, shadowBuf, shadowOff, shadowGpuAddr, dstPtr});
            ctx->inPassShadowTotalBytes += size;
            if (wasEmpty) {
                ctx->inPassShadowBufHandles.push_back(buffer);
            }
            ctx->inPassShadowGen++;
            uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
            rbx_metal::TouchBufferInActiveCmdLocked(
                ctx, rec, nextSeq, offset, size, /*isWrite=*/false, /*forceAllDirty=*/false);
            return true;
        }
    } else if (ovCount == 1u &&
               ovBegin->start <= offset &&
               end <= ovBegin->end &&
               ovBegin->shadowHostPtr != nullptr) {
        uint64_t existingLen = ovBegin->end - ovBegin->start;
        if (existingLen <= rbx_metal::kInPassShadowMaxWriteBytes &&
            ctx->inPassShadowTotalBytes + existingLen <= rbx_metal::kInPassShadowMaxTotalBytes) {
            __unsafe_unretained id<MTLBuffer> shadowBuf = nil;
            uint64_t shadowOff = 0ull;
            uint64_t shadowGpuAddr = 0ull;
            uint8_t *dstPtr = nullptr;
            if (allocShadowSlice(ovBegin->start, existingLen, &shadowBuf, &shadowOff, &shadowGpuAddr, &dstPtr)) {
                std::memcpy(dstPtr, ovBegin->shadowHostPtr, static_cast<size_t>(existingLen));
                std::memcpy(dstPtr + (offset - ovBegin->start), src, static_cast<size_t>(size));
                ovBegin->shadowBuf = shadowBuf;
                ovBegin->shadowOff = shadowOff;
                ovBegin->shadowBufGpuAddr = shadowGpuAddr;
                ovBegin->shadowHostPtr = dstPtr;
                ctx->inPassShadowGen++;
                return true;
            }
        }
    }
    return false;
}

rbx_metal_status_t rbx_metal_buffer_write_ex(
    rbx_metal_device_t device,
    rbx_metal_buffer_t buffer,
    uint64_t offset,
    const void *src,
    uint64_t size,
    uint8_t *out_ended_render_pass) {
    if (out_ended_render_pass) *out_ended_render_pass = 0u;
    if (!src || size == 0) return RBX_METAL_ERR_INVALID_ARG;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        rbx_metal::MaybePaceRingRetiredMemoryLocked(ctx);
        auto it = ctx->buffers.find(buffer);
        if (it == ctx->buffers.end() || offset > it->second.sizeBytes || size > it->second.sizeBytes - offset) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        bool hadRenderEnc = rbx_metal::HasActiveRenderEncLocked(ctx);
        bool hadComputeEnc = rbx_metal::HasActiveComputeEncLocked(ctx);
        rbx_metal::BumpBufferWriteGenerationLocked(ctx, it->second, offset, size);
        const bool dstMayAliasTex = rbx_metal::DoesRangeOverlapTextureAliasLocked(it->second, offset, size);
        const bool dstOverlapsNonAliasTex = rbx_metal::DoesRangeOverlapNonAliasSourceBufTexLocked(ctx, it->second, offset, size);
        bool conflictsActiveCmd = rbx_metal::DoesBufferRangeConflictActiveCmdLocked(ctx, it->second, offset, size);
        uint64_t completedSeq = ctx->asyncState
            ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
            : 0ull;
        uint64_t inFlightSeq = dstMayAliasTex
            ? rbx_metal::GetBufferInFlightCmdSeqLocked(ctx, it->second)
            : rbx_metal::GetBufferRangeInFlightCmdSeqLocked(ctx, it->second, offset, size, completedSeq);
        if (completedSeq < inFlightSeq) {
            completedSeq = rbx_metal::RefreshCompletedCmdSeqLocked(ctx);
        }
        bool preloadBusy = dstMayAliasTex
            ? rbx_metal::IsResourcePreloadActiveLocked(ctx, it->second.lastPreloadTag)
            : rbx_metal::IsBufferRangePreloadActiveLocked(ctx, it->second, offset, size);
        bool gpuIdleForBuf = (completedSeq >= inFlightSeq) && !preloadBusy;
        bool hasShadowOverlap = rbx_metal::HasOverlappingInPassShadowLocked(it->second, offset, size);
        if (it->second.hostPtr && !conflictsActiveCmd && gpuIdleForBuf && !hasShadowOverlap) {
            std::memcpy(static_cast<uint8_t *>(it->second.hostPtr) + offset, src, static_cast<size_t>(size));
            return RBX_METAL_OK;
        }
        bool dstNoQueueHazard = !conflictsActiveCmd && gpuIdleForBuf && !hasShadowOverlap;
        bool backgrounded = ctx->asyncState && ctx->asyncState->backgrounded.load(std::memory_order_acquire);
        bool canComputeShadow = ctx->useMetal4Commands &&
                                hadComputeEnc &&
                                !rbx_metal::ShouldUsePreloadForActiveEncLocked(ctx) &&
                                !ctx->inPassComputeHasUntrackedBinds &&
                                !dstMayAliasTex &&
                                !dstOverlapsNonAliasTex &&
                                (!rbx_metal::IsBufferActiveComputeWriteLocked(ctx, buffer) ||
                                 !rbx_metal::DoesBufferRangeHaveActiveWriteLocked(ctx, it->second, offset, size)) &&
                                size <= rbx_metal::kInPassShadowMaxWriteBytes &&
                                ctx->inPassShadowTotalBytes + size <= rbx_metal::kInPassShadowMaxTotalBytes &&
                                !backgrounded;
        // Fast path: in-pass shadow renaming for active Metal 4 compute encoder directly out of
        // uploadRingActive (zero Blit->Dispatch barrier and zero @autoreleasepool).
        if (canComputeShadow &&
            ctx->uploadRingActive &&
            TryRecordInPassShadowLocked(ctx, buffer, it->second, offset, src, size, /*fastRingOnly=*/true)) {
            return RBX_METAL_OK;
        }
        // Fast path: when Metal 4 computeEnc4 is already open and the upload fits in uploadRingActive,
        // copy and record without entering an @autoreleasepool (zero Obj-C objects created).
        if (!canComputeShadow &&
            ctx->useMetal4Commands &&
            hadComputeEnc &&
            !rbx_metal::ShouldUsePreloadForActiveEncLocked(ctx) &&
            size <= rbx_metal::kUploadRingMaxSuballocBytes &&
            ctx->uploadRingActive) {
            __unsafe_unretained id<MTLBuffer> staging = nil;
            uint64_t stagingOff = 0ull;
            uint64_t alignedOff = (ctx->uploadRingOffset + 15ull) & ~15ull;
            if (alignedOff + size <= ctx->uploadRingActiveLen) {
                if (rbx_metal::AllocateUploadSpaceLocked(ctx, size, 16ull, &staging, &stagingOff) && staging) {
                    uint64_t completedM4Tick = ctx->useMetal4Commands
                        ? rbx_metal::Metal4CompletedTickLocked(ctx)
                        : 0ull;
                    bool dstHasPendingGpuWrite =
                        rbx_metal::DoesBufferRangeHavePendingGpuWriteLocked(
                            ctx, it->second, offset, size, completedSeq, completedM4Tick) ||
                        dstMayAliasTex ||
                        dstOverlapsNonAliasTex;
                    if (!ctx->inPassShadowBufHandles.empty() &&
                        ctx->inPassShadowTotalBytes + size > rbx_metal::kInPassShadowMaxTotalBytes) {
                        rbx_metal::FlushAllInPassShadowsIntoActiveComputeLocked(ctx);
                        it = ctx->buffers.find(buffer);
                        if (it == ctx->buffers.end()) {
                            return RBX_METAL_ERR_INVALID_ARG;
                        }
                    } else if (!it->second.inPassShadows.empty()) {
                        rbx_metal::FlushInPassShadowsForBufferIntoActiveComputeLocked(ctx, buffer);
                        it = ctx->buffers.find(buffer);
                        if (it == ctx->buffers.end()) {
                            return RBX_METAL_ERR_INVALID_ARG;
                        }
                    }
                    uint8_t *dstBase = ctx->uploadRingActivePtr
                        ? ctx->uploadRingActivePtr
                        : static_cast<uint8_t *>([staging contents]);
                    std::memcpy(dstBase + stagingOff, src, static_cast<size_t>(size));
                    if (rbx_metal::EncodeCopyBufferLocked(
                            ctx, /*preload=*/false, staging, stagingOff, it->second.buffer, offset, size,
                            /*dstMayAliasTexture=*/dstMayAliasTex,
                            /*srcIsImmutableStaging=*/true,
                            /*dstNoQueueHazard=*/dstNoQueueHazard,
                            /*dstPureWarQueueHazard=*/!dstHasPendingGpuWrite)) {
                        uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
                        rbx_metal::TouchBufferInActiveCmdLocked(
                            ctx, it->second, nextSeq, offset, size, /*isWrite=*/true, /*forceAllDirty=*/false);
                        return RBX_METAL_OK;
                    }
                }
            }
        }
        // Fast path: when Metal 4 pendingPreloadEnc4 is already open during a render pass
        // and the upload fits in uploadRingActive, record without entering an @autoreleasepool.
        if (ctx->useMetal4Commands &&
            ctx->pendingPreloadEnc4 != nil &&
            rbx_metal::ShouldUsePreloadForActiveEncLocked(ctx) &&
            !conflictsActiveCmd &&
            !hasShadowOverlap &&
            !backgrounded &&
            size <= rbx_metal::kUploadRingMaxSuballocBytes &&
            ctx->uploadRingActive) {
            uint64_t alignedOff = (ctx->uploadRingOffset + 15ull) & ~15ull;
            if (alignedOff + size <= ctx->uploadRingActiveLen) {
                __unsafe_unretained id<MTLBuffer> preloadStaging = nil;
                uint64_t preloadOff = 0ull;
                if (rbx_metal::AllocateUploadSpaceLocked(ctx, size, 16ull, &preloadStaging, &preloadOff) && preloadStaging) {
                    uint8_t *dstBase = (preloadStaging == ctx->uploadRingActive && ctx->uploadRingActivePtr)
                        ? ctx->uploadRingActivePtr
                        : static_cast<uint8_t *>([preloadStaging contents]);
                    std::memcpy(dstBase + preloadOff, src, static_cast<size_t>(size));
                    if (rbx_metal::EncodeCopyBufferLocked(
                            ctx, /*preload=*/true, preloadStaging, preloadOff, it->second.buffer, offset, size,
                            /*dstMayAliasTexture=*/dstMayAliasTex,
                            /*srcIsImmutableStaging=*/true,
                            /*dstNoQueueHazard=*/dstNoQueueHazard)) {
                        uint64_t boundSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
                        it->second.lastUsedCmdSeq = std::max(it->second.lastUsedCmdSeq, boundSeq);
                        rbx_metal::RecordBufferPreloadRangeLocked(
                            ctx, it->second, offset, size, ctx->pendingPreloadTag);
                        return RBX_METAL_OK;
                    }
                }
            }
        }
        bool canShadow = hadRenderEnc &&
                         (conflictsActiveCmd || hasShadowOverlap) &&
                         !ctx->inPassHasUntrackedStageBinds &&
                         !dstMayAliasTex &&
                         !dstOverlapsNonAliasTex &&
                         (!rbx_metal::IsBufferActiveRenderWriteLocked(ctx, buffer) ||
                          !rbx_metal::DoesBufferRangeHaveActiveWriteLocked(ctx, it->second, offset, size)) &&
                         size <= rbx_metal::kInPassShadowMaxWriteBytes &&
                         ctx->inPassShadowTotalBytes + size <= rbx_metal::kInPassShadowMaxTotalBytes &&
                         !backgrounded;
        // Fast path: in-pass shadow renaming directly out of uploadRingActive (zero @autoreleasepool).
        if (canShadow &&
            ctx->uploadRingActive &&
            TryRecordInPassShadowLocked(ctx, buffer, it->second, offset, src, size, /*fastRingOnly=*/true)) {
            return RBX_METAL_OK;
        }
        @autoreleasepool {
            if (size > rbx_metal::DeviceMaxBufferLengthLocked(ctx)) {
                return RBX_METAL_ERR_OOM;
            }

            // Non-disruptive batched preload command buffer upload when mid-pass and target byte range is untouched in activeCmd
            if (rbx_metal::ShouldUsePreloadForActiveEncLocked(ctx) &&
                !conflictsActiveCmd &&
                !hasShadowOverlap &&
                !backgrounded &&
                rbx_metal::HasAnyQueueLocked(ctx)) {
                id<MTLBuffer> preloadStaging = nil;
                __unsafe_unretained id<MTLBuffer> preloadRingTmp = nil;
                uint64_t preloadOff = 0ull;
                if (size <= rbx_metal::kUploadRingMaxSuballocBytes &&
                    rbx_metal::AllocateUploadSpaceLocked(ctx, size, 16ull, &preloadRingTmp, &preloadOff) &&
                    preloadRingTmp) {
                    preloadStaging = preloadRingTmp;
                    uint8_t *dstBase = (preloadStaging == ctx->uploadRingActive && ctx->uploadRingActivePtr)
                        ? ctx->uploadRingActivePtr
                        : static_cast<uint8_t *>([preloadStaging contents]);
                    std::memcpy(dstBase + preloadOff, src, static_cast<size_t>(size));
                } else {
                    preloadStaging = [ctx->device newBufferWithBytes:src
                                                             length:static_cast<NSUInteger>(size)
                                                            options:MTLResourceStorageModeShared];
                    preloadOff = 0ull;
                    if (!preloadStaging) return RBX_METAL_ERR_OOM;
                    rbx_metal::TrackTransientResidencyLocked(ctx, preloadStaging, size);
                }
                if (rbx_metal::EncodeCopyBufferLocked(
                        ctx, /*preload=*/true, preloadStaging, preloadOff, it->second.buffer, offset, size,
                        /*dstMayAliasTexture=*/dstMayAliasTex,
                        /*srcIsImmutableStaging=*/true,
                        /*dstNoQueueHazard=*/dstNoQueueHazard)) {
                    uint64_t boundSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
                    it->second.lastUsedCmdSeq = std::max(it->second.lastUsedCmdSeq, boundSeq);
                    rbx_metal::RecordBufferPreloadRangeLocked(
                        ctx, it->second, offset, size, ctx->pendingPreloadTag);
                    return RBX_METAL_OK;
                }
            }

            // In-pass shadow renaming: keep the TBDR render pass or Metal 4 compute encoder open
            // when a read-only range is overwritten mid-pass. Subsequent draws/dispatches resolve
            // the shadow slice transparently; EndActiveEncodersLocked replays final slices once.
            if ((canShadow || canComputeShadow) &&
                TryRecordInPassShadowLocked(ctx, buffer, it->second, offset, src, size, /*fastRingOnly=*/false)) {
                return RBX_METAL_OK;
            }
            uint64_t completedM4Tick = ctx->useMetal4Commands
                ? rbx_metal::Metal4CompletedTickLocked(ctx)
                : 0ull;
            bool dstHasPendingGpuWrite =
                rbx_metal::DoesBufferRangeHavePendingGpuWriteLocked(
                    ctx, it->second, offset, size, completedSeq, completedM4Tick) ||
                dstMayAliasTex ||
                dstOverlapsNonAliasTex;
            if (hadRenderEnc) {
                ctx->m4SplitBufWrite.fetch_add(1u, std::memory_order_relaxed);
            }
            if (!ctx->inPassShadowBufHandles.empty()) {
                if (hadComputeEnc) {
                    if (ctx->inPassShadowTotalBytes + size > rbx_metal::kInPassShadowMaxTotalBytes) {
                        rbx_metal::FlushAllInPassShadowsIntoActiveComputeLocked(ctx);
                    } else if (!it->second.inPassShadows.empty()) {
                        rbx_metal::FlushInPassShadowsForBufferIntoActiveComputeLocked(ctx, buffer);
                    }
                } else {
                    // We are already falling back to an immediate GPU copy (closing renderEnc4
                    // if open and opening computeEnc4/blitEnc); replay all deferred in-pass
                    // shadows into that same encoder so full per-buffer or total shadow budgets
                    // reset immediately instead of cascading mid-pass render-pass splits.
                    rbx_metal::EndActiveEncodersLocked(
                        ctx,
                        /*replayInPassShadows=*/true,
                        /*keepReplayComputeEnc4=*/ctx->useMetal4Commands,
                        /*deferInPassShadows=*/false);
                }
                it = ctx->buffers.find(buffer);
                if (it == ctx->buffers.end()) {
                    if (out_ended_render_pass && hadRenderEnc && !rbx_metal::HasActiveRenderEncLocked(ctx)) {
                        *out_ended_render_pass = 1u;
                    }
                    return RBX_METAL_ERR_INVALID_ARG;
                }
            }

            // Deferred ordered upload via persistent write-combined ring or fallback staging buffer
            id<MTLBuffer> staging = nil;
            __unsafe_unretained id<MTLBuffer> stagingRingTmp = nil;
            uint64_t stagingOff = 0ull;
            if (size <= rbx_metal::kUploadRingMaxSuballocBytes &&
                rbx_metal::AllocateUploadSpaceLocked(ctx, size, 16ull, &stagingRingTmp, &stagingOff) &&
                stagingRingTmp) {
                staging = stagingRingTmp;
                uint8_t *dstBase = (staging == ctx->uploadRingActive && ctx->uploadRingActivePtr)
                    ? ctx->uploadRingActivePtr
                    : static_cast<uint8_t *>([staging contents]);
                std::memcpy(dstBase + stagingOff, src, static_cast<size_t>(size));
            } else {
                staging = [ctx->device newBufferWithBytes:src
                                                  length:static_cast<NSUInteger>(size)
                                                 options:MTLResourceStorageModeShared];
                stagingOff = 0ull;
                if (!staging) {
                    if (out_ended_render_pass && hadRenderEnc && !rbx_metal::HasActiveRenderEncLocked(ctx)) {
                        *out_ended_render_pass = 1u;
                    }
                    return RBX_METAL_ERR_OOM;
                }
                rbx_metal::TrackTransientResidencyLocked(ctx, staging, size);
            }
            if (!rbx_metal::EncodeCopyBufferLocked(
                    ctx, /*preload=*/false, staging, stagingOff, it->second.buffer, offset, size,
                    /*dstMayAliasTexture=*/dstMayAliasTex,
                    /*srcIsImmutableStaging=*/true,
                    /*dstNoQueueHazard=*/dstNoQueueHazard,
                    /*dstPureWarQueueHazard=*/!dstHasPendingGpuWrite)) {
                if (out_ended_render_pass && hadRenderEnc && !rbx_metal::HasActiveRenderEncLocked(ctx)) {
                    *out_ended_render_pass = 1u;
                }
                return RBX_METAL_ERR_INTERNAL;
            }
            uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
            rbx_metal::TouchBufferInActiveCmdLocked(
                ctx, it->second, nextSeq, offset, size, /*isWrite=*/true, /*forceAllDirty=*/false);
            if (out_ended_render_pass && hadRenderEnc && !rbx_metal::HasActiveRenderEncLocked(ctx)) {
                *out_ended_render_pass = 1u;
            }
            return RBX_METAL_OK;
        }
    }
}

rbx_metal_status_t rbx_metal_buffer_write(
    rbx_metal_device_t device,
    rbx_metal_buffer_t buffer,
    uint64_t offset,
    const void *src,
    uint64_t size) {
    return rbx_metal_buffer_write_ex(device, buffer, offset, src, size, nullptr);
}

rbx_metal_status_t rbx_metal_buffer_read(
    rbx_metal_device_t device,
    rbx_metal_buffer_t buffer,
    uint64_t offset,
    void *dst,
    uint64_t size) {
    if (!dst || size == 0) return RBX_METAL_ERR_INVALID_ARG;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    @autoreleasepool {
        std::unique_lock<std::mutex> lock(ctx->mutex);
        auto it = ctx->buffers.find(buffer);
        if (it == ctx->buffers.end() || offset > it->second.sizeBytes || size > it->second.sizeBytes - offset) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        rbx_metal::FlushDirtyFallbackForBufferLocked(ctx, buffer);
        it = ctx->buffers.find(buffer);
        if (it == ctx->buffers.end() || offset > it->second.sizeBytes || size > it->second.sizeBytes - offset) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        if (!it->second.inPassShadows.empty()) {
            rbx_metal::EndActiveEncodersLocked(ctx);
            it = ctx->buffers.find(buffer);
            if (it == ctx->buffers.end() || offset > it->second.sizeBytes || size > it->second.sizeBytes - offset) {
                return RBX_METAL_ERR_INVALID_ARG;
            }
        }
        if (rbx_metal::HasPendingPreloadLocked(ctx) && it->second.lastPreloadTag == ctx->pendingPreloadTag) {
            rbx_metal::FlushPendingPreloadLocked(ctx, false);
        }
        bool preloadStillInFlight = rbx_metal::HasLastPreloadInFlightLocked(ctx);
        if (!preloadStillInFlight && ctx->lastPreloadCmdTag > ctx->completedPreloadTag) {
            ctx->completedPreloadTag = ctx->lastPreloadCmdTag;
            ctx->lastPreloadCmdTag = 0ull;
        }
        if (it->second.hostPtr) {
            if (rbx_metal::HasActiveCmdLocked(ctx) && it->second.lastActiveCmdTag == ctx->activeCmdTag) {
                rbx_metal_status_t fst = rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
                if (fst != RBX_METAL_OK) return fst;
                rbx_metal_status_t wst = rbx_metal::WaitLastSubmittedWorkUnlocked(lock, ctx, "bufferReadSync");
                if (wst != RBX_METAL_OK) return wst;
                it = ctx->buffers.find(buffer);
                if (it == ctx->buffers.end() || !it->second.hostPtr ||
                    offset > it->second.sizeBytes || size > it->second.sizeBytes - offset) {
                    return RBX_METAL_ERR_INVALID_ARG;
                }
            } else {
                if (rbx_metal::HasLastPreloadInFlightLocked(ctx) &&
                    it->second.lastPreloadTag != 0ull &&
                    it->second.lastPreloadTag > ctx->completedPreloadTag) {
                    rbx_metal_status_t pst = rbx_metal::WaitLastPreloadWorkUnlocked(lock, ctx, "bufferReadPreload");
                    if (pst != RBX_METAL_OK) return pst;
                    it = ctx->buffers.find(buffer);
                    if (it == ctx->buffers.end() || !it->second.hostPtr ||
                        offset > it->second.sizeBytes || size > it->second.sizeBytes - offset) {
                        return RBX_METAL_ERR_INVALID_ARG;
                    }
                }
                uint64_t completedSeq = ctx->asyncState
                    ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
                    : 0ull;
                if (completedSeq < it->second.lastUsedCmdSeq && rbx_metal::HasLastSubmittedInFlightLocked(ctx)) {
                    rbx_metal_status_t wst = rbx_metal::WaitLastSubmittedWorkUnlocked(lock, ctx, "bufferReadWait");
                    if (wst != RBX_METAL_OK) return wst;
                    it = ctx->buffers.find(buffer);
                    if (it == ctx->buffers.end() || !it->second.hostPtr ||
                        offset > it->second.sizeBytes || size > it->second.sizeBytes - offset) {
                        return RBX_METAL_ERR_INVALID_ARG;
                    }
                }
            }
            std::memcpy(dst, static_cast<const uint8_t *>(it->second.hostPtr) + offset, static_cast<size_t>(size));
            return RBX_METAL_OK;
        }
        bool backgrounded = ctx->asyncState && ctx->asyncState->backgrounded.load(std::memory_order_acquire);
        if (backgrounded) {
            return RBX_METAL_ERR_LAYER;
        }
        if (size > rbx_metal::DeviceMaxBufferLengthLocked(ctx)) {
            return RBX_METAL_ERR_OOM;
        }
        // Only commit activeCmd if this Private buffer was touched in the open command buffer;
        // otherwise keep activeCmd / renderEnc intact and stage via a dedicated command buffer
        // ordered serially after any previously committed queue work.
        bool usedInActive = (rbx_metal::HasActiveCmdLocked(ctx) && it->second.lastActiveCmdTag == ctx->activeCmdTag);
        if (usedInActive) {
            rbx_metal_status_t fst = rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
            if (fst != RBX_METAL_OK) return fst;
            it = ctx->buffers.find(buffer);
            if (it == ctx->buffers.end() || !it->second.buffer ||
                offset > it->second.sizeBytes || size > it->second.sizeBytes - offset) {
                return RBX_METAL_ERR_INVALID_ARG;
            }
        }
        id<MTLBuffer> srcBuf = it->second.buffer;
        if (!srcBuf || !rbx_metal::HasAnyQueueLocked(ctx)) {
            return RBX_METAL_ERR_INTERNAL;
        }
        bool ownedPersistent = false;
        id<MTLBuffer> staging = AcquireReadbackStagingLocked(ctx, size, &ownedPersistent);
        if (!staging) return RBX_METAL_ERR_OOM;
        ReadbackStagingGuard stagingGuard{lock, ctx, ownedPersistent};

        rbx_metal_status_t wst = rbx_metal::EncodeDedicatedReadbackCopyBufferUnlocked(
            lock, ctx, srcBuf, offset, staging, size);
        if (wst != RBX_METAL_OK) {
            stagingGuard.retireOnError = true;
            return wst;
        }
        std::memcpy(dst, [staging contents], static_cast<size_t>(size));
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_buffer_ensure_idle(
    rbx_metal_device_t device,
    rbx_metal_buffer_t buffer,
    uint8_t *out_waited) {
    if (out_waited) *out_waited = 0u;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    @autoreleasepool {
        std::unique_lock<std::mutex> lock(ctx->mutex);
        auto it = ctx->buffers.find(buffer);
        if (it == ctx->buffers.end()) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        rbx_metal::FlushDirtyFallbackForBufferLocked(ctx, buffer);
        it = ctx->buffers.find(buffer);
        if (it == ctx->buffers.end()) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        if (!it->second.inPassShadows.empty()) {
            rbx_metal::EndActiveEncodersLocked(ctx);
            it = ctx->buffers.find(buffer);
            if (it == ctx->buffers.end()) {
                return RBX_METAL_ERR_INVALID_ARG;
            }
        }
        if (rbx_metal::HasPendingPreloadLocked(ctx) && it->second.lastPreloadTag == ctx->pendingPreloadTag) {
            rbx_metal::FlushPendingPreloadLocked(ctx, false);
        }
        bool preloadStillInFlight = rbx_metal::HasLastPreloadInFlightLocked(ctx);
        if (!preloadStillInFlight && ctx->lastPreloadCmdTag > ctx->completedPreloadTag) {
            ctx->completedPreloadTag = ctx->lastPreloadCmdTag;
            ctx->lastPreloadCmdTag = 0ull;
        }

        bool inActiveCmd = (rbx_metal::HasActiveCmdLocked(ctx) && it->second.lastActiveCmdTag == ctx->activeCmdTag);
        bool inPreload = (preloadStillInFlight &&
                          it->second.lastPreloadTag != 0ull &&
                          it->second.lastPreloadTag > ctx->completedPreloadTag);
        uint64_t completedSeq = ctx->asyncState
            ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
            : 0ull;
        bool inFlightSubmitted = (completedSeq < it->second.lastUsedCmdSeq &&
                                  rbx_metal::HasLastSubmittedInFlightLocked(ctx));

        if (!inActiveCmd && !inPreload && !inFlightSubmitted) {
            if (out_waited) *out_waited = 0u;
            return RBX_METAL_OK;
        }

        if (inActiveCmd) {
            rbx_metal_status_t fst = rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
            if (fst != RBX_METAL_OK) return fst;
            rbx_metal_status_t wst = rbx_metal::WaitLastSubmittedWorkUnlocked(lock, ctx, "bufferEnsureIdleActive");
            if (wst != RBX_METAL_OK) return wst;
        } else {
            if (inPreload && rbx_metal::HasLastPreloadInFlightLocked(ctx)) {
                rbx_metal_status_t pst = rbx_metal::WaitLastPreloadWorkUnlocked(lock, ctx, "bufferEnsureIdlePreload");
                if (pst != RBX_METAL_OK) return pst;
                it = ctx->buffers.find(buffer);
                if (it == ctx->buffers.end()) {
                    if (out_waited) *out_waited = 1u;
                    return RBX_METAL_OK;
                }
            }
            completedSeq = ctx->asyncState
                ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
                : 0ull;
            if (completedSeq < it->second.lastUsedCmdSeq && rbx_metal::HasLastSubmittedInFlightLocked(ctx)) {
                rbx_metal_status_t wst = rbx_metal::WaitLastSubmittedWorkUnlocked(lock, ctx, "bufferEnsureIdleWait");
                if (wst != RBX_METAL_OK) return wst;
            }
        }

        if (out_waited) *out_waited = 1u;
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_buffer_copy_ex(
    rbx_metal_device_t device,
    rbx_metal_buffer_t src,
    uint64_t src_offset,
    rbx_metal_buffer_t dst,
    uint64_t dst_offset,
    uint64_t size,
    uint8_t *out_ended_render_pass) {
    if (out_ended_render_pass) *out_ended_render_pass = 0u;
    if (size == 0) return RBX_METAL_ERR_INVALID_ARG;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto sit = ctx->buffers.find(src);
        auto dit = ctx->buffers.find(dst);
        if (sit == ctx->buffers.end() || dit == ctx->buffers.end() ||
            src_offset > sit->second.sizeBytes || size > sit->second.sizeBytes - src_offset ||
            dst_offset > dit->second.sizeBytes || size > dit->second.sizeBytes - dst_offset) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        if (sit->second.buffer == dit->second.buffer && src_offset == dst_offset) {
            return RBX_METAL_OK;
        }
        bool hadRenderEnc = rbx_metal::HasActiveRenderEncLocked(ctx);
        if (rbx_metal::HasOverlappingInPassShadowLocked(sit->second, src_offset, size) ||
            rbx_metal::HasOverlappingInPassShadowLocked(dit->second, dst_offset, size)) {
            rbx_metal::EndActiveEncodersLocked(ctx);
            sit = ctx->buffers.find(src);
            dit = ctx->buffers.find(dst);
            if (sit == ctx->buffers.end() || dit == ctx->buffers.end() ||
                src_offset > sit->second.sizeBytes || size > sit->second.sizeBytes - src_offset ||
                dst_offset > dit->second.sizeBytes || size > dit->second.sizeBytes - dst_offset) {
                if (out_ended_render_pass && hadRenderEnc && !rbx_metal::HasActiveRenderEncLocked(ctx)) {
                    *out_ended_render_pass = 1u;
                }
                return RBX_METAL_ERR_INVALID_ARG;
            }
        }
        const bool srcMayAliasTex = rbx_metal::DoesRangeOverlapTextureAliasLocked(sit->second, src_offset, size);
        const bool dstMayAliasTex = rbx_metal::DoesRangeOverlapTextureAliasLocked(dit->second, dst_offset, size);
        bool srcActiveWritten = rbx_metal::DoesBufferRangeHaveActiveWriteLocked(ctx, sit->second, src_offset, size);
        bool dstConflictsActive = rbx_metal::DoesBufferRangeConflictActiveCmdLocked(ctx, dit->second, dst_offset, size);
        if (ctx->dirtyFallbackTextures.empty() &&
            sit->second.hostPtr && dit->second.hostPtr &&
            !srcActiveWritten && !dstConflictsActive) {
            uint64_t completedSeq = ctx->asyncState
                ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
                : 0ull;
            uint64_t srcReqSeq = srcMayAliasTex
                ? rbx_metal::GetBufferInFlightCmdSeqLocked(ctx, sit->second)
                : rbx_metal::GetBufferRangeInFlightCmdSeqLocked(ctx, sit->second, src_offset, size, completedSeq);
            uint64_t dstReqSeq = dstMayAliasTex
                ? rbx_metal::GetBufferInFlightCmdSeqLocked(ctx, dit->second)
                : rbx_metal::GetBufferRangeInFlightCmdSeqLocked(ctx, dit->second, dst_offset, size, completedSeq);
            uint64_t reqSeq = std::max(srcReqSeq, dstReqSeq);
            if (completedSeq < reqSeq) {
                completedSeq = rbx_metal::RefreshCompletedCmdSeqLocked(ctx);
            }
            bool srcPreloadBusy = srcMayAliasTex
                ? rbx_metal::IsResourcePreloadActiveLocked(ctx, sit->second.lastPreloadTag)
                : rbx_metal::IsBufferRangePreloadActiveLocked(ctx, sit->second, src_offset, size);
            bool dstPreloadBusy = dstMayAliasTex
                ? rbx_metal::IsResourcePreloadActiveLocked(ctx, dit->second.lastPreloadTag)
                : rbx_metal::IsBufferRangePreloadActiveLocked(ctx, dit->second, dst_offset, size);
            if (completedSeq >= reqSeq && !srcPreloadBusy && !dstPreloadBusy) {
                std::memmove(
                    static_cast<uint8_t *>(dit->second.hostPtr) + dst_offset,
                    static_cast<const uint8_t *>(sit->second.hostPtr) + src_offset,
                    static_cast<size_t>(size));
                rbx_metal::BumpBufferWriteGenerationLocked(ctx, dit->second, dst_offset, size);
                if (out_ended_render_pass) *out_ended_render_pass = 2u;
                return RBX_METAL_OK;
            }
        }
        @autoreleasepool {
            bool sameBufOverlap = (sit->second.buffer == dit->second.buffer &&
                                   src_offset < dst_offset + size &&
                                   dst_offset < src_offset + size);
            bool backgrounded = ctx->asyncState && ctx->asyncState->backgrounded.load(std::memory_order_acquire);
            if (ctx->dirtyFallbackTextures.empty() &&
                !sameBufOverlap &&
                rbx_metal::ShouldUsePreloadForActiveEncLocked(ctx) &&
                !srcActiveWritten &&
                !dstConflictsActive &&
                !backgrounded &&
                rbx_metal::HasAnyQueueLocked(ctx)) {
                if (rbx_metal::EncodeCopyBufferLocked(
                        ctx, /*preload=*/true, sit->second.buffer, src_offset, dit->second.buffer, dst_offset, size,
                        /*dstMayAliasTexture=*/dstMayAliasTex)) {
                    uint64_t boundSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
                    sit->second.lastUsedCmdSeq = std::max(sit->second.lastUsedCmdSeq, boundSeq);
                    rbx_metal::RecordBufferPreloadRangeLocked(
                        ctx, sit->second, src_offset, size, ctx->pendingPreloadTag);
                    dit->second.lastUsedCmdSeq = std::max(dit->second.lastUsedCmdSeq, boundSeq);
                    rbx_metal::RecordBufferPreloadRangeLocked(
                        ctx, dit->second, dst_offset, size, ctx->pendingPreloadTag);
                    rbx_metal::BumpBufferWriteGenerationLocked(ctx, dit->second, dst_offset, size);
                    return RBX_METAL_OK;
                }
            }

            rbx_metal::FlushDirtyFallbackForBufferLocked(ctx, src);
            if (dst != src) {
                rbx_metal::FlushDirtyFallbackForBufferLocked(ctx, dst);
            }
            sit = ctx->buffers.find(src);
            dit = ctx->buffers.find(dst);
            if (sit == ctx->buffers.end() || dit == ctx->buffers.end()) {
                if (out_ended_render_pass && hadRenderEnc && !rbx_metal::HasActiveRenderEncLocked(ctx)) {
                    *out_ended_render_pass = 1u;
                }
                return RBX_METAL_ERR_INVALID_ARG;
            }
            if (sameBufOverlap) {
                if (size > rbx_metal::DeviceMaxBufferLengthLocked(ctx)) {
                    if (out_ended_render_pass && hadRenderEnc && !rbx_metal::HasActiveRenderEncLocked(ctx)) {
                        *out_ended_render_pass = 1u;
                    }
                    return RBX_METAL_ERR_OOM;
                }
                id<MTLBuffer> staging = nil;
                uint64_t stagingOff = 0ull;
                if (!AllocateTempPrivateScratchLocked(ctx, size, 256ull, &staging, &stagingOff) || !staging) {
                    if (out_ended_render_pass && hadRenderEnc && !rbx_metal::HasActiveRenderEncLocked(ctx)) {
                        *out_ended_render_pass = 1u;
                    }
                    return RBX_METAL_ERR_OOM;
                }
                if (!rbx_metal::EncodeCopyBufferLocked(ctx, /*preload=*/false, sit->second.buffer, src_offset, staging, stagingOff, size) ||
                    !rbx_metal::EncodeCopyBufferLocked(ctx, /*preload=*/false, staging, stagingOff, dit->second.buffer, dst_offset, size,
                                                       /*dstMayAliasTexture=*/rbx_metal::DoesRangeOverlapTextureAliasLocked(dit->second, dst_offset, size))) {
                    if (out_ended_render_pass && hadRenderEnc && !rbx_metal::HasActiveRenderEncLocked(ctx)) {
                        *out_ended_render_pass = 1u;
                    }
                    return RBX_METAL_ERR_INTERNAL;
                }
                uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
                rbx_metal::TouchBufferInActiveCmdLocked(ctx, sit->second, nextSeq, src_offset, size, /*isWrite=*/false);
                rbx_metal::TouchBufferInActiveCmdLocked(ctx, dit->second, nextSeq, dst_offset, size, /*isWrite=*/true);
                rbx_metal::BumpBufferWriteGenerationLocked(ctx, dit->second, dst_offset, size);
                if (out_ended_render_pass && hadRenderEnc && !rbx_metal::HasActiveRenderEncLocked(ctx)) {
                    *out_ended_render_pass = 1u;
                }
                return RBX_METAL_OK;
            }
            if (!rbx_metal::EncodeCopyBufferLocked(ctx, /*preload=*/false, sit->second.buffer, src_offset, dit->second.buffer, dst_offset, size,
                                                   /*dstMayAliasTexture=*/rbx_metal::DoesRangeOverlapTextureAliasLocked(dit->second, dst_offset, size))) {
                if (out_ended_render_pass && hadRenderEnc && !rbx_metal::HasActiveRenderEncLocked(ctx)) {
                    *out_ended_render_pass = 1u;
                }
                return RBX_METAL_ERR_INTERNAL;
            }
            uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
            rbx_metal::TouchBufferInActiveCmdLocked(ctx, sit->second, nextSeq, src_offset, size, /*isWrite=*/false);
            rbx_metal::TouchBufferInActiveCmdLocked(ctx, dit->second, nextSeq, dst_offset, size, /*isWrite=*/true);
            rbx_metal::BumpBufferWriteGenerationLocked(ctx, dit->second, dst_offset, size);
            if (out_ended_render_pass && hadRenderEnc && !rbx_metal::HasActiveRenderEncLocked(ctx)) {
                *out_ended_render_pass = 1u;
            }
            return RBX_METAL_OK;
        }
    }
}

rbx_metal_status_t rbx_metal_buffer_copy(
    rbx_metal_device_t device,
    rbx_metal_buffer_t src,
    uint64_t src_offset,
    rbx_metal_buffer_t dst,
    uint64_t dst_offset,
    uint64_t size) {
    return rbx_metal_buffer_copy_ex(device, src, src_offset, dst, dst_offset, size, nullptr);
}

rbx_metal_status_t rbx_metal_buffer_fill(
    rbx_metal_device_t device,
    rbx_metal_buffer_t buffer,
    uint64_t offset,
    uint64_t size,
    uint32_t value) {
    if (size == 0) return RBX_METAL_ERR_INVALID_ARG;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto it = ctx->buffers.find(buffer);
        if (it == ctx->buffers.end() || offset > it->second.sizeBytes || size > it->second.sizeBytes - offset) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        if (!it->second.inPassShadows.empty()) {
            if (rbx_metal::HasActiveComputeEncLocked(ctx)) {
                rbx_metal::FlushInPassShadowsForBufferIntoActiveComputeLocked(ctx, buffer);
            } else {
                rbx_metal::EndActiveEncodersLocked(
                    ctx,
                    /*replayInPassShadows=*/true,
                    /*keepReplayComputeEnc4=*/ctx->useMetal4Commands,
                    /*deferInPassShadows=*/false);
            }
            it = ctx->buffers.find(buffer);
            if (it == ctx->buffers.end() || offset > it->second.sizeBytes || size > it->second.sizeBytes - offset) {
                return RBX_METAL_ERR_INVALID_ARG;
            }
        }
        uint8_t byteVal = static_cast<uint8_t>(value & 0xFFu);
        bool allSameByte = ((value >> 8) & 0xFFu) == byteVal &&
                           ((value >> 16) & 0xFFu) == byteVal &&
                           ((value >> 24) & 0xFFu) == byteVal;
        if (allSameByte) {
            if (!rbx_metal::EncodeFillBufferLocked(ctx, it->second.buffer, offset, size, byteVal,
                                                   /*dstMayAliasTexture=*/rbx_metal::DoesRangeOverlapTextureAliasLocked(it->second, offset, size))) {
                return RBX_METAL_ERR_INTERNAL;
            }
            rbx_metal::BumpBufferWriteGenerationLocked(ctx, it->second, offset, size);
            uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
            rbx_metal::TouchBufferInActiveCmdLocked(ctx, it->second, nextSeq, offset, size, /*isWrite=*/true);
            return RBX_METAL_OK;
        }

        // General 32-bit pattern fill staged cleanly onto upload ring / activeCmd.
        if (size > rbx_metal::DeviceMaxBufferLengthLocked(ctx)) {
            return RBX_METAL_ERR_OOM;
        }
        id<MTLBuffer> staging = nil;
        __unsafe_unretained id<MTLBuffer> stagingRingTmp = nil;
        uint64_t stagingOff = 0ull;
        if (size <= rbx_metal::kUploadRingMaxSuballocBytes &&
            rbx_metal::AllocateUploadSpaceLocked(ctx, size, 16ull, &stagingRingTmp, &stagingOff) &&
            stagingRingTmp) {
            staging = stagingRingTmp;
            uint8_t *dstBytes = static_cast<uint8_t *>([staging contents]) + stagingOff;
            uint64_t fullWords = size / 4ull;
            uint32_t *dstWords = reinterpret_cast<uint32_t *>(dstBytes);
            for (uint64_t w = 0ull; w < fullWords; ++w) {
                dstWords[w] = value;
            }
            uint64_t rem = size & 3ull;
            if (rem > 0ull) {
                std::memcpy(dstBytes + fullWords * 4ull, &value, static_cast<size_t>(rem));
            }
        } else {
            std::vector<uint32_t> pattern(static_cast<size_t>((size + 3ull) / 4ull), value);
            staging = [ctx->device newBufferWithBytes:pattern.data()
                                              length:static_cast<NSUInteger>(size)
                                             options:MTLResourceStorageModeShared];
            stagingOff = 0ull;
            if (!staging) return RBX_METAL_ERR_OOM;
            rbx_metal::TrackTransientResidencyLocked(ctx, staging, size);
        }
        if (!rbx_metal::EncodeCopyBufferLocked(
                ctx, /*preload=*/false, staging, stagingOff, it->second.buffer, offset, size,
                /*dstMayAliasTexture=*/rbx_metal::DoesRangeOverlapTextureAliasLocked(it->second, offset, size),
                /*srcIsImmutableStaging=*/true)) {
            return RBX_METAL_ERR_INTERNAL;
        }
        rbx_metal::BumpBufferWriteGenerationLocked(ctx, it->second, offset, size);
        uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
        rbx_metal::TouchBufferInActiveCmdLocked(ctx, it->second, nextSeq, offset, size, /*isWrite=*/true);
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_buffer_convert_indices(
    rbx_metal_device_t device,
    rbx_metal_buffer_t src,
    uint64_t src_offset,
    rbx_metal_buffer_t dst,
    uint64_t dst_offset,
    uint32_t index_count,
    uint32_t conversion_mode) {
    if (src == 0 || dst == 0 || index_count == 0u) return RBX_METAL_ERR_INVALID_ARG;
    uint32_t srcType = conversion_mode & 0x3u;
    uint32_t topoMode = (conversion_mode >> 2) & 0x7u;
    if (srcType > 2u || topoMode > 4u) return RBX_METAL_ERR_INVALID_ARG;

    uint64_t dispatchCount = 0ull;
    uint64_t outIndexCount = 0ull;
    switch (topoMode) {
        case 0u:
            dispatchCount = index_count;
            outIndexCount = index_count;
            break;
        case 1u:
            dispatchCount = index_count / 4u;
            outIndexCount = dispatchCount * 6ull;
            break;
        case 2u:
            dispatchCount = (index_count >= 4u) ? ((index_count - 2u) / 2u) : 0ull;
            outIndexCount = dispatchCount * 6ull;
            break;
        case 3u:
            dispatchCount = (index_count >= 3u) ? (index_count - 2u) : 0ull;
            outIndexCount = dispatchCount * 3ull;
            break;
        case 4u:
            dispatchCount = (index_count >= 2u) ? index_count : 0ull;
            outIndexCount = dispatchCount * 2ull;
            break;
        default:
            return RBX_METAL_ERR_INVALID_ARG;
    }
    uint64_t srcElemSize = (srcType == 0u) ? 1ull : (srcType == 1u ? 2ull : 4ull);
    uint64_t outElemSize = (topoMode == 0u) ? 2ull : 4ull;
    uint64_t srcSpan = static_cast<uint64_t>(index_count) * srcElemSize;
    uint64_t dstSpan = outIndexCount * outElemSize;

    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto sit = ctx->buffers.find(src);
        auto dit = ctx->buffers.find(dst);
        if (sit == ctx->buffers.end() || dit == ctx->buffers.end() ||
            !sit->second.buffer || !dit->second.buffer ||
            src_offset > sit->second.sizeBytes || srcSpan > sit->second.sizeBytes - src_offset ||
            dst_offset > dit->second.sizeBytes || dstSpan > dit->second.sizeBytes - dst_offset) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        rbx_metal::FlushDirtyFallbackForBufferLocked(ctx, src);
        if (dst != src) {
            rbx_metal::FlushDirtyFallbackForBufferLocked(ctx, dst);
        }
        sit = ctx->buffers.find(src);
        dit = ctx->buffers.find(dst);
        if (sit == ctx->buffers.end() || dit == ctx->buffers.end()) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        if (!sit->second.inPassShadows.empty() || !dit->second.inPassShadows.empty()) {
            if (rbx_metal::HasActiveComputeEncLocked(ctx)) {
                rbx_metal::FlushInPassShadowsForBufferIntoActiveComputeLocked(ctx, src);
                if (dst != src) {
                    rbx_metal::FlushInPassShadowsForBufferIntoActiveComputeLocked(ctx, dst);
                }
            } else {
                rbx_metal::EndActiveEncodersLocked(
                    ctx,
                    /*replayInPassShadows=*/true,
                    /*keepReplayComputeEnc4=*/ctx->useMetal4Commands,
                    /*deferInPassShadows=*/false);
            }
            sit = ctx->buffers.find(src);
            dit = ctx->buffers.find(dst);
            if (sit == ctx->buffers.end() || dit == ctx->buffers.end() ||
                !sit->second.buffer || !dit->second.buffer) {
                return RBX_METAL_ERR_INVALID_ARG;
            }
        }
        if (dispatchCount == 0ull) {
            return RBX_METAL_OK;
        }
        if (!ctx->convertIndicesPso) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }
        struct ConvertIndicesUniforms {
            uint32_t srcOffset;
            uint32_t dstOffset;
            uint32_t count;
            uint32_t mode;
        } u{};
        uint64_t srcAligned = src_offset & ~3ull;
        uint64_t dstAligned = dst_offset & ~3ull;
        u.srcOffset = static_cast<uint32_t>(src_offset - srcAligned);
        u.dstOffset = static_cast<uint32_t>(dst_offset - dstAligned);
        u.count = index_count;
        u.mode = conversion_mode;

        NSUInteger tgW = std::min<NSUInteger>(std::max<NSUInteger>(1u, [ctx->convertIndicesPso maxTotalThreadsPerThreadgroup]), 64u);
        if (!rbx_metal::EncodeInternalComputeDispatchLocked(
                ctx,
                ctx->convertIndicesPso,
                sit->second.buffer, srcAligned,
                dit->second.buffer, dstAligned,
                &u, sizeof(u), 2u,
                nil, nil,
                MTLSizeMake(static_cast<NSUInteger>(dispatchCount), 1u, 1u),
                MTLSizeMake(tgW, 1u, 1u))) {
            return RBX_METAL_ERR_INTERNAL;
        }

        uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
        rbx_metal::TouchBufferInActiveCmdLocked(ctx, sit->second, nextSeq, src_offset, srcSpan, /*isWrite=*/false);
        rbx_metal::TouchBufferInActiveCmdLocked(
            ctx, dit->second, nextSeq, dst_offset, dstSpan, /*isWrite=*/true, /*forceAllDirty=*/(dstSpan == 0ull));
        rbx_metal::BumpBufferWriteGenerationLocked(ctx, dit->second, dst_offset, dstSpan);
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_texture_create(
    rbx_metal_device_t device,
    const rbx_metal_texture_desc_t *desc,
    rbx_metal_texture_t *out_texture,
    uint32_t *out_effective_storage) {
    if (!desc || !out_texture || desc->width == 0 || desc->height == 0) {
        return RBX_METAL_ERR_INVALID_ARG;
    }
    *out_texture = 0;
    if (desc->texture_type == RBX_METAL_TEX_BUFFER ||
        desc->pixel_format == RBX_METAL_FMT_X32_S8) {
        return RBX_METAL_ERR_UNSUPPORTED;
    }
    if ((desc->texture_type == RBX_METAL_TEX_CUBE || desc->texture_type == RBX_METAL_TEX_CUBE_ARRAY) &&
        desc->width != desc->height) {
        return RBX_METAL_ERR_INVALID_ARG;
    }

    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    MTLPixelFormat mtlFmt = rbx_metal::ResolveBackingMetalPixelFormat(ctx, desc->pixel_format);
    if (mtlFmt == MTLPixelFormatInvalid) {
        return RBX_METAL_ERR_UNSUPPORTED;
    }

    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);

        uint32_t effTexType = desc->texture_type;
        if ((effTexType == RBX_METAL_TEX_1D || effTexType == RBX_METAL_TEX_1D_ARRAY) &&
            (rbx_metal::IsCompressedPixelFormat(desc->pixel_format) ||
             rbx_metal::IsDepthOrStencilPixelFormat(desc->pixel_format))) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }
        if (effTexType == RBX_METAL_TEX_3D) {
            if (rbx_metal::IsDepthOrStencilPixelFormat(desc->pixel_format)) {
                return RBX_METAL_ERR_UNSUPPORTED;
            }
            if (rbx_metal::IsCompressedPixelFormat(desc->pixel_format) &&
                (!rbx_metal::IsAstcPixelFormat(desc->pixel_format) ||
                 ![ctx->device supportsFamily:MTLGPUFamilyApple3])) {
                return RBX_METAL_ERR_UNSUPPORTED;
            }
        }
        uint32_t effW = desc->width;
        uint32_t effH = (effTexType == RBX_METAL_TEX_1D || effTexType == RBX_METAL_TEX_1D_ARRAY)
                            ? 1u
                            : desc->height;
        uint32_t layersOrDepth = std::max(1u, desc->depth_or_layers);
        uint32_t max2D = std::max(1u, ctx->caps.max_texture_2d_size);
        uint32_t max3D = std::max(1u, ctx->caps.max_texture_3d_size);
        uint32_t maxLayers = std::max(1u, ctx->caps.max_texture_layers);
        if (effTexType == RBX_METAL_TEX_3D) {
            if (effW > max3D || effH > max3D || layersOrDepth > max3D) {
                return RBX_METAL_ERR_UNSUPPORTED;
            }
        } else if (effTexType == RBX_METAL_TEX_CUBE_ARRAY) {
            if (effW > max2D || effH > max2D || std::max(1u, layersOrDepth / 6u) > maxLayers) {
                return RBX_METAL_ERR_UNSUPPORTED;
            }
        } else if (effW > max2D || effH > max2D || layersOrDepth > maxLayers) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }

        uint32_t effSamples = (effTexType == RBX_METAL_TEX_2D_MS || effTexType == RBX_METAL_TEX_2D_MS_ARRAY)
                                  ? std::max(1u, desc->sample_count)
                                  : 1u;
        if (effTexType == RBX_METAL_TEX_2D_MS || effTexType == RBX_METAL_TEX_2D_MS_ARRAY) {
            bool unsupportedMsaaFmt =
                rbx_metal::IsCompressedPixelFormat(desc->pixel_format) ||
                desc->pixel_format == RBX_METAL_FMT_RGB9E5_FLOAT;
#if !TARGET_OS_OSX
            if (rbx_metal::Is32BitPerChannelFormat(desc->pixel_format)) {
                unsupportedMsaaFmt = true;
            }
            if (effTexType == RBX_METAL_TEX_2D_MS_ARRAY && ![ctx->device supportsFamily:MTLGPUFamilyApple4]) {
                unsupportedMsaaFmt = true;
            }
#endif
            if (unsupportedMsaaFmt) {
                effSamples = 1u;
            } else if (effSamples > 1u && ![ctx->device supportsTextureSampleCount:effSamples]) {
                if (effSamples > 4u && [ctx->device supportsTextureSampleCount:4u]) {
                    effSamples = 4u;
                } else if (effSamples > 2u && [ctx->device supportsTextureSampleCount:2u]) {
                    effSamples = 2u;
                } else {
                    effSamples = 1u;
                }
            }
            if (effSamples <= 1u) {
                effSamples = 1u;
                effTexType = (effTexType == RBX_METAL_TEX_2D_MS_ARRAY)
                                 ? RBX_METAL_TEX_2D_ARRAY
                                 : RBX_METAL_TEX_2D;
            }
        }

        bool memorylessEligible =
            ctx->caps.supports_memoryless_rt &&
            !rbx_metal::IsCompressedPixelFormat(desc->pixel_format) &&
            desc->pixel_format != RBX_METAL_FMT_RGB9E5_FLOAT &&
            effTexType != RBX_METAL_TEX_1D &&
            effTexType != RBX_METAL_TEX_1D_ARRAY &&
            effTexType != RBX_METAL_TEX_BUFFER;

        bool wantsMemoryless =
            (desc->storage_hint == RBX_METAL_STORAGE_MEMORYLESS) ||
            ((desc->usage & RBX_METAL_TEX_USAGE_TRANSIENT_RT) != 0 &&
             (desc->usage & (RBX_METAL_TEX_USAGE_SHADER_READ | RBX_METAL_TEX_USAGE_SHADER_WRITE)) == 0);

        uint32_t effectiveStorage = desc->storage_hint;
        if (effectiveStorage == RBX_METAL_STORAGE_UNIFIED_NOCOPY) {
            effectiveStorage = RBX_METAL_STORAGE_PRIVATE;
        }
        if (wantsMemoryless && memorylessEligible) {
            effectiveStorage = RBX_METAL_STORAGE_MEMORYLESS;
        } else if (effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS) {
            effectiveStorage = RBX_METAL_STORAGE_PRIVATE;
        }
        if (effectiveStorage == RBX_METAL_STORAGE_SHARED &&
            (rbx_metal::IsDepthOrStencilPixelFormat(desc->pixel_format) ||
             rbx_metal::IsCompressedPixelFormat(desc->pixel_format) ||
             effSamples > 1u)) {
            effectiveStorage = RBX_METAL_STORAGE_PRIVATE;
        }

        uint32_t maxMipLevels = 1u;
        if (effTexType != RBX_METAL_TEX_1D &&
            effTexType != RBX_METAL_TEX_1D_ARRAY &&
            effTexType != RBX_METAL_TEX_2D_MS &&
            effTexType != RBX_METAL_TEX_2D_MS_ARRAY) {
            uint32_t maxDim = std::max(effW, effH);
            if (effTexType == RBX_METAL_TEX_3D) {
                maxDim = std::max(maxDim, layersOrDepth);
            }
            while (maxDim > 1u) {
                maxDim >>= 1u;
                maxMipLevels++;
            }
        }

        bool needsLinearBaseForSrgbWrite =
            (desc->pixel_format == RBX_METAL_FMT_RGBA8_SRGB || desc->pixel_format == RBX_METAL_FMT_BGRA8_SRGB) &&
            ((desc->usage & RBX_METAL_TEX_USAGE_SHADER_WRITE) != 0u) &&
            effectiveStorage != RBX_METAL_STORAGE_MEMORYLESS &&
            effSamples <= 1u &&
            effTexType != RBX_METAL_TEX_BUFFER;
        MTLPixelFormat allocFmt = mtlFmt;
        if (needsLinearBaseForSrgbWrite) {
            allocFmt = (desc->pixel_format == RBX_METAL_FMT_RGBA8_SRGB)
                ? MTLPixelFormatRGBA8Unorm
                : MTLPixelFormatBGRA8Unorm;
        }

        MTLTextureDescriptor *tdesc = [[MTLTextureDescriptor alloc] init];
        tdesc.textureType = rbx_metal::ToMetalTextureType(effTexType);
        tdesc.pixelFormat = allocFmt;
        tdesc.width = effW;
        tdesc.height = effH;
        if (effTexType == RBX_METAL_TEX_3D) {
            tdesc.depth = layersOrDepth;
            tdesc.arrayLength = 1;
        } else if (effTexType == RBX_METAL_TEX_CUBE_ARRAY) {
            tdesc.depth = 1;
            tdesc.arrayLength = std::max(1u, layersOrDepth / 6u);
        } else if (effTexType == RBX_METAL_TEX_1D_ARRAY ||
                   effTexType == RBX_METAL_TEX_2D_ARRAY ||
                   effTexType == RBX_METAL_TEX_2D_MS_ARRAY) {
            tdesc.depth = 1;
            tdesc.arrayLength = layersOrDepth;
        } else {
            tdesc.depth = 1;
            tdesc.arrayLength = 1;
        }
        tdesc.mipmapLevelCount = std::clamp(std::max(1u, desc->mip_levels), 1u, maxMipLevels);
        tdesc.sampleCount = effSamples;
        tdesc.storageMode = StorageToMetalMode(effectiveStorage);
        tdesc.usage = SanitizeMetalTextureUsage(
            needsLinearBaseForSrgbWrite
                ? ((desc->pixel_format == RBX_METAL_FMT_RGBA8_SRGB) ? RBX_METAL_FMT_RGBA8_UNORM : RBX_METAL_FMT_BGRA8_UNORM)
                : desc->pixel_format,
            effTexType,
            effSamples,
            desc->usage,
            effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS);
        if (needsLinearBaseForSrgbWrite) {
            tdesc.usage |= (MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView);
        }

        uint64_t estimatedBytes = rbx_metal::EstimateTextureBytesForDevice(ctx, *desc);
        id<MTLTexture> texture = nil;
        uint64_t heapId = 0;
        uint64_t heapAllocBytes = 0ull;

        bool canHeap = desc->allow_heap_suballoc &&
                       effectiveStorage == RBX_METAL_STORAGE_PRIVATE &&
                       effSamples == 1u &&
                       !(effTexType == RBX_METAL_TEX_3D && rbx_metal::IsCompressedPixelFormat(desc->pixel_format)) &&
                       !rbx_metal::IsDepthOrStencilPixelFormat(desc->pixel_format);
        if (canHeap) {
            bool isCompressedHeap = rbx_metal::IsCompressedPixelFormat(desc->pixel_format) &&
                                    desc->pixel_format != RBX_METAL_FMT_BC6H_UF16 &&
                                    desc->pixel_format != RBX_METAL_FMT_BC6H_SF16;
            uint64_t limit = isCompressedHeap ? rbx_metal::kAstcPrivateTextureMaxBytes : rbx_metal::kSmallPrivateTextureMaxBytes;
            if (estimatedBytes <= limit * 2ull) {
                MTLSizeAndAlign sa{0, 0};
                @try {
                    sa = [ctx->device heapTextureSizeAndAlignWithDescriptor:tdesc];
                } @catch (NSException *) {
                    sa = {0, 0};
                }
                if (sa.size > 0u && static_cast<uint64_t>(sa.size) <= limit) {
                    id<MTLHeap> heap = EnsureHeapLocked(
                        ctx,
                        isCompressedHeap ? rbx_metal::HeapClass::AstcPrivateTexture : rbx_metal::HeapClass::SmallPrivateTexture,
                        static_cast<uint64_t>(sa.size),
                        static_cast<uint64_t>(sa.align),
                        isCompressedHeap ? rbx_metal::kAstcPrivateTextureHeapBytes : rbx_metal::kSmallPrivateTextureHeapBytes,
                        MTLStorageModePrivate,
                        &heapId);
                    if (heap) {
                        @try {
                            texture = [heap newTextureWithDescriptor:tdesc];
                        } @catch (NSException *) {
                            texture = nil;
                        }
                        if (texture) {
                            heapAllocBytes = static_cast<uint64_t>(sa.size);
                        } else {
                            heapId = 0;
                        }
                    }
                }
            }
        }

        if (!texture) {
            @try {
                texture = [ctx->device newTextureWithDescriptor:tdesc];
            } @catch (NSException *) {
                texture = nil;
            }
        }
        if (!texture && (tdesc.usage & MTLTextureUsageShaderWrite) != 0 &&
            desc->pixel_format == RBX_METAL_FMT_BGR10A2_UNORM) {
            tdesc.usage &= ~MTLTextureUsageShaderWrite;
            @try {
                texture = [ctx->device newTextureWithDescriptor:tdesc];
            } @catch (NSException *) {
                texture = nil;
            }
        }
        if (!texture && !needsLinearBaseForSrgbWrite && (tdesc.usage & MTLTextureUsagePixelFormatView) != 0) {
            tdesc.usage &= ~MTLTextureUsagePixelFormatView;
            @try {
                texture = [ctx->device newTextureWithDescriptor:tdesc];
            } @catch (NSException *) {
                texture = nil;
            }
        }
        if (!texture && effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS) {
            effectiveStorage = RBX_METAL_STORAGE_PRIVATE;
            tdesc.storageMode = MTLStorageModePrivate;
            tdesc.usage = SanitizeMetalTextureUsage(desc->pixel_format, effTexType, effSamples, desc->usage, false);
            @try {
                texture = [ctx->device newTextureWithDescriptor:tdesc];
            } @catch (NSException *) {
                texture = nil;
            }
        }
        if (!texture) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }

        id<MTLTexture> residencyBase = texture;
        if (needsLinearBaseForSrgbWrite) {
            id<MTLTexture> srgbView = nil;
            @try {
                srgbView = [texture newTextureViewWithPixelFormat:mtlFmt];
            } @catch (NSException *) {
                srgbView = nil;
            }
            if (srgbView) {
                texture = srgbView;
            }
        }

        bool trackedResidency = false;
        if (heapId != 0) {
            auto hit = ctx->heaps.find(heapId);
            if (hit != ctx->heaps.end()) {
                hit->second.activeAllocations++;
            }
        } else if (effectiveStorage != RBX_METAL_STORAGE_MEMORYLESS) {
            rbx_metal::TrackResidencyResourceLocked(ctx, residencyBase);
            trackedResidency = true;
        }

        uint64_t trackedBytes = estimatedBytes;
        if (effectiveStorage != RBX_METAL_STORAGE_MEMORYLESS) {
            if (heapId != 0 && heapAllocBytes > 0ull) {
                trackedBytes = heapAllocBytes;
            } else {
                uint64_t hwBytes = static_cast<uint64_t>([residencyBase allocatedSize]);
                if (hwBytes > 0ull) {
                    trackedBytes = hwBytes;
                }
            }
        }

        rbx_metal::TextureRecord rec;
        rec.texture = texture;
        rec.sampledTexture = texture;
        rec.estimatedBytes = trackedBytes;
        rec.gpuResourceId = (effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS) ? 0ull : ResourceIdToU64([texture gpuResourceID]);
        rec.sampledGpuResourceId = rec.gpuResourceId;
        rec.effectiveStorage = effectiveStorage;
        rec.width = effW;
        rec.height = effH;
        rec.pixelFormat = desc->pixel_format;
        rec.heapId = heapId;
        rec.residencyTracked = trackedResidency;
        rec.isAlias = 0;
        PopulateTextureRecordMetaLocked(rec);
        uint64_t handle = ctx->textures.insert(std::move(rec));

        if (effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS) {
            ctx->texturesMemorylessVirtualBytes += trackedBytes;
            ctx->texturesMemorylessCount++;
        } else {
            ctx->texturesPrivateBytes += trackedBytes;
            ctx->texturesPrivateCount++;
        }
        rbx_metal::UpdatePeakAllocated(ctx);
        *out_texture = handle;
        if (out_effective_storage) {
            *out_effective_storage = effectiveStorage;
        }
    }
    return RBX_METAL_OK;
}

rbx_metal_status_t rbx_metal_texture_create_view(
    rbx_metal_device_t device,
    const rbx_metal_texture_view_desc_t *desc,
    rbx_metal_texture_t *out_texture) {
    if (!desc || !out_texture || desc->source_texture == 0 || desc->level_count == 0 || desc->layer_count == 0) {
        return RBX_METAL_ERR_INVALID_ARG;
    }
    *out_texture = 0;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    MTLPixelFormat viewFmt = rbx_metal::ResolveBackingMetalPixelFormat(ctx, desc->pixel_format);
    if (viewFmt == MTLPixelFormatInvalid) {
        return RBX_METAL_ERR_UNSUPPORTED;
    }

    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto it = ctx->textures.find(desc->source_texture);
        if (it == ctx->textures.end() || !it->second.texture) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        id<MTLTexture> baseTex = it->second.texture;
        MTLTextureType viewType = rbx_metal::ToMetalTextureType(desc->texture_type);
        if ([baseTex storageMode] == MTLStorageModeMemoryless ||
            [baseTex textureType] == MTLTextureTypeTextureBuffer ||
            viewType == MTLTextureTypeTextureBuffer) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }
        if (!IsCompatibleViewPixelFormat(it->second.pixelFormat, [baseTex pixelFormat], desc->pixel_format, viewFmt)) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }

        bool srcIsBgra = (it->second.pixelFormat == RBX_METAL_FMT_BGRA8_UNORM || it->second.pixelFormat == RBX_METAL_FMT_BGRA8_SRGB);
        bool srcIsRgba = (it->second.pixelFormat == RBX_METAL_FMT_RGBA8_UNORM || it->second.pixelFormat == RBX_METAL_FMT_RGBA8_SRGB);
        bool viewIsBgra = (desc->pixel_format == RBX_METAL_FMT_BGRA8_UNORM || desc->pixel_format == RBX_METAL_FMT_BGRA8_SRGB);
        bool viewIsRgba = (desc->pixel_format == RBX_METAL_FMT_RGBA8_UNORM || desc->pixel_format == RBX_METAL_FMT_RGBA8_SRGB);
        bool needsRbSwap = (srcIsBgra && viewIsRgba) || (srcIsRgba && viewIsBgra);
        uint32_t effectiveRbxFmt = desc->pixel_format;
        MTLPixelFormat effectiveViewFmt = viewFmt;
        if (srcIsBgra && viewIsRgba) {
            bool wantSrgb = (desc->pixel_format == RBX_METAL_FMT_RGBA8_SRGB);
            effectiveRbxFmt = wantSrgb ? RBX_METAL_FMT_BGRA8_SRGB : RBX_METAL_FMT_BGRA8_UNORM;
            effectiveViewFmt = wantSrgb ? MTLPixelFormatBGRA8Unorm_sRGB : MTLPixelFormatBGRA8Unorm;
        } else if (srcIsRgba && viewIsBgra) {
            bool wantSrgb = (desc->pixel_format == RBX_METAL_FMT_BGRA8_SRGB);
            effectiveRbxFmt = wantSrgb ? RBX_METAL_FMT_RGBA8_SRGB : RBX_METAL_FMT_RGBA8_UNORM;
            effectiveViewFmt = wantSrgb ? MTLPixelFormatRGBA8Unorm_sRGB : MTLPixelFormatRGBA8Unorm;
        }

        if (effectiveViewFmt != [baseTex pixelFormat] &&
            ([baseTex usage] & MTLTextureUsagePixelFormatView) == 0) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }

        auto swapRb = [needsRbSwap](MTLTextureSwizzle sw) -> MTLTextureSwizzle {
            if (!needsRbSwap) return sw;
            if (sw == MTLTextureSwizzleRed) return MTLTextureSwizzleBlue;
            if (sw == MTLTextureSwizzleBlue) return MTLTextureSwizzleRed;
            return sw;
        };

        MTLTextureSwizzleChannels swizzle = MTLTextureSwizzleChannelsMake(
            swapRb(ToMetalSwizzle(desc->swizzle.r, MTLTextureSwizzleRed)),
            swapRb(ToMetalSwizzle(desc->swizzle.g, MTLTextureSwizzleGreen)),
            swapRb(ToMetalSwizzle(desc->swizzle.b, MTLTextureSwizzleBlue)),
            swapRb(ToMetalSwizzle(desc->swizzle.a, MTLTextureSwizzleAlpha)));
        NSUInteger maxLevels = [baseTex mipmapLevelCount];
        NSUInteger maxSlices = MaxSlicesForTexture(baseTex);
        if (desc->first_level >= maxLevels || desc->first_layer >= maxSlices) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        NSUInteger firstLevel = desc->first_level;
        NSUInteger levelCount = std::min<NSUInteger>(desc->level_count, maxLevels - firstLevel);
        NSUInteger firstSlice = desc->first_layer;
        NSUInteger sliceCount = std::min<NSUInteger>(desc->layer_count, maxSlices - firstSlice);
        if (levelCount == 0 || sliceCount == 0 ||
            !IsCompatibleViewType([baseTex textureType], viewType, sliceCount)) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }

        bool sameSubresource =
            (effectiveViewFmt == [baseTex pixelFormat]) &&
            (viewType == [baseTex textureType]) &&
            (firstLevel == 0u) &&
            (levelCount == maxLevels) &&
            (firstSlice == 0u) &&
            (sliceCount == maxSlices);

        id<MTLTexture> identityView = nil;
        if (sameSubresource) {
            identityView = baseTex;
        } else {
            @try {
                identityView = [baseTex newTextureViewWithPixelFormat:effectiveViewFmt
                                                          textureType:viewType
                                                               levels:NSMakeRange(firstLevel, levelCount)
                                                               slices:NSMakeRange(firstSlice, sliceCount)];
            } @catch (NSException *) {
                identityView = nil;
            }
        }
        if (!identityView) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }

        bool nonIdentitySwizzle =
            (swizzle.red != MTLTextureSwizzleRed) ||
            (swizzle.green != MTLTextureSwizzleGreen) ||
            (swizzle.blue != MTLTextureSwizzleBlue) ||
            (swizzle.alpha != MTLTextureSwizzleAlpha);

        id<MTLTexture> swizzledView = nil;
        if (nonIdentitySwizzle && ([identityView usage] & MTLTextureUsageShaderRead) != 0) {
            @try {
                swizzledView = [identityView newTextureViewWithPixelFormat:effectiveViewFmt
                                                               textureType:viewType
                                                                    levels:NSMakeRange(0, [identityView mipmapLevelCount])
                                                                    slices:NSMakeRange(0, MaxSlicesForTexture(identityView))
                                                                   swizzle:swizzle];
            } @catch (NSException *) {
                swizzledView = nil;
            }
        }

        bool trackedViewRes = false;
        uint64_t viewHeapId = 0ull;
        uint32_t srcEffectiveStorage = it->second.effectiveStorage;
        if (srcEffectiveStorage != RBX_METAL_STORAGE_MEMORYLESS) {
            if (it->second.heapId != 0) {
                auto hit = ctx->heaps.find(it->second.heapId);
                if (hit != ctx->heaps.end()) {
                    hit->second.activeAllocations++;
                    viewHeapId = it->second.heapId;
                }
            } else if (it->second.residencyTracked) {
                id<MTLTexture> resTex = [identityView parentTexture] ? [identityView parentTexture] : identityView;
                while (id<MTLTexture> parent = [resTex parentTexture]) {
                    resTex = parent;
                }
                id resRoot = [resTex buffer] ? static_cast<id>([resTex buffer]) : static_cast<id>(resTex);
                rbx_metal::TrackResidencyResourceLocked(ctx, resRoot);
                trackedViewRes = true;
            }
        }
        rbx_metal::TextureRecord rec;
        rec.texture = identityView;
        rec.sampledTexture = swizzledView ? swizzledView : identityView;
        rec.estimatedBytes = 0;
        rec.gpuResourceId = ResourceIdToU64([identityView gpuResourceID]);
        rec.sampledGpuResourceId = ResourceIdToU64([rec.sampledTexture gpuResourceID]);
        rec.effectiveStorage = srcEffectiveStorage;
        rec.width = static_cast<uint32_t>(std::max<NSUInteger>(1, [baseTex width] >> firstLevel));
        rec.height = static_cast<uint32_t>(std::max<NSUInteger>(1, [baseTex height] >> firstLevel));
        rec.pixelFormat = effectiveRbxFmt;
        rec.heapId = viewHeapId;
        rec.parentTexHandle = desc->source_texture;
        it->second.activeViewCount++;
        rec.residencyTracked = trackedViewRes;
        rec.isAlias = 1;
        if (it->second.sourceBufferHandle != 0u) {
            rec.sourceBufferHandle = it->second.sourceBufferHandle;
            rec.sourceBufferOffset = it->second.sourceBufferOffset;
            rec.sourceBufferSize = it->second.sourceBufferSize;
        }
        uint64_t viewAliasBufHandle = 0ull;
        uint64_t viewAliasOff = rec.sourceBufferOffset;
        uint64_t viewAliasSize = rec.sourceBufferSize;
        if (it->second.isAlias != 0u && rec.sourceBufferHandle != 0u) {
            auto sbit = ctx->buffers.find(rec.sourceBufferHandle);
            if (sbit != ctx->buffers.end()) {
                sbit->second.textureAliasCount++;
                rec.ownsBufferAliasRef = 1u;
                viewAliasBufHandle = rec.sourceBufferHandle;
                if (viewAliasSize == 0ull) {
                    viewAliasOff = 0ull;
                    viewAliasSize = sbit->second.sizeBytes;
                }
            }
        }
        PopulateTextureRecordMetaLocked(rec);
        uint64_t handle = ctx->textures.insert(std::move(rec));
        if (viewAliasBufHandle != 0ull && viewAliasSize > 0ull) {
            auto sbit = ctx->buffers.find(viewAliasBufHandle);
            if (sbit != ctx->buffers.end()) {
                sbit->second.textureAliasRanges.push_back(
                    rbx_metal::BufferAliasRange{handle, viewAliasOff, viewAliasOff + viewAliasSize});
            }
        }
        *out_texture = handle;
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_texture_create_from_buffer(
    rbx_metal_device_t device,
    rbx_metal_buffer_t buffer,
    uint64_t offset,
    uint32_t width,
    uint32_t height,
    uint32_t bytes_per_row,
    uint32_t pixel_format,
    rbx_metal_texture_t *out_texture) {
    if (!out_texture || buffer == 0 || width == 0 || height == 0 || bytes_per_row == 0) {
        return RBX_METAL_ERR_INVALID_ARG;
    }
    *out_texture = 0;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    MTLPixelFormat mtlFmt = rbx_metal::ResolveBackingMetalPixelFormat(ctx, pixel_format);
    if (mtlFmt == MTLPixelFormatInvalid) {
        return RBX_METAL_ERR_UNSUPPORTED;
    }

    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto it = ctx->buffers.find(buffer);
        if (it == ctx->buffers.end() || !it->second.buffer || offset >= it->second.sizeBytes) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        if (!it->second.inPassShadows.empty()) {
            rbx_metal::EndActiveEncodersLocked(ctx);
            it = ctx->buffers.find(buffer);
            if (it == ctx->buffers.end() || !it->second.buffer || offset >= it->second.sizeBytes) {
                return RBX_METAL_ERR_INVALID_ARG;
            }
        }
        id<MTLBuffer> mtlBuf = it->second.buffer;
        id<MTLTexture> tex = nil;
        id<MTLBuffer> ownedBackingBuf = nil;
        uint8_t isAlias = 0;
        uint64_t aliasSpan = 0ull;
        uint64_t trackedSourceSize = 0ull;
        uint8_t isTbFallback = 0u;
        bool usedFallbackPreload = false;
        MTLTextureUsage tbUsage = SanitizeMetalTextureUsage(
            pixel_format,
            height <= 1u ? RBX_METAL_TEX_BUFFER : RBX_METAL_TEX_2D,
            1u,
            RBX_METAL_TEX_USAGE_SHADER_READ | RBX_METAL_TEX_USAGE_SHADER_WRITE,
            false);

        if (height <= 1u) {
            if (!IsValidTextureBufferFormat(pixel_format)) {
                return RBX_METAL_ERR_UNSUPPORTED;
            }
            uint64_t texelBytes = rbx_metal::PixelFormatBytesPerTexel(pixel_format);
            NSUInteger tbMinAlign = 16u;
            @try {
                tbMinAlign = [ctx->device minimumTextureBufferAlignmentForPixelFormat:mtlFmt];
            } @catch (NSException *) {
                return RBX_METAL_ERR_UNSUPPORTED;
            }
            NSUInteger tbAlign = std::max<NSUInteger>(16u, tbMinAlign);
            uint32_t texelCount = std::max<uint32_t>(1u, width);
            uint64_t maxBufLen = rbx_metal::DeviceMaxBufferLengthLocked(ctx);
            uint64_t minRowBytes = static_cast<uint64_t>(texelCount) * texelBytes;
            if (minRowBytes == 0ull || minRowBytes > maxBufLen) {
                return RBX_METAL_ERR_UNSUPPORTED;
            }
            uint64_t rawBpr = std::max<uint64_t>(bytes_per_row, minRowBytes);
            uint64_t alignedBpr = AlignUpU64(rawBpr, static_cast<uint64_t>(tbAlign));
            if (alignedBpr == 0ull || alignedBpr > maxBufLen) {
                return RBX_METAL_ERR_UNSUPPORTED;
            }
            uint64_t availSpan = it->second.sizeBytes - offset;
            uint64_t copySpan = std::min<uint64_t>(
                std::max<uint64_t>(minRowBytes, static_cast<uint64_t>(bytes_per_row)),
                availSpan);

            if ([mtlBuf storageMode] != MTLStorageModeMemoryless &&
                (offset % tbAlign) == 0 &&
                alignedBpr <= availSpan) {
                @try {
                    MTLTextureDescriptor *tbd =
                        [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:mtlFmt
                                                                               width:texelCount
                                                                     resourceOptions:[mtlBuf resourceOptions]
                                                                               usage:tbUsage];
                    tex = [mtlBuf newTextureWithDescriptor:tbd
                                                    offset:static_cast<NSUInteger>(offset)
                                               bytesPerRow:static_cast<NSUInteger>(alignedBpr)];
                    if (tex) {
                        isAlias = 1;
                        aliasSpan = alignedBpr;
                    }
                } @catch (NSException *) {
                    tex = nil;
                }
            }
            if (!tex) {
                uint64_t alignedSize = std::max<uint64_t>(alignedBpr, 256ull);
                if (alignedSize > maxBufLen) {
                    return RBX_METAL_ERR_OOM;
                }
                id<MTLBuffer> alignedBuf = nil;
                bool reusedFromPool = false;
                uint64_t completedSeq = ctx->asyncState ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire) : 0ull;
                uint64_t doneM4 = rbx_metal::Metal4CompletedTickLocked(ctx);
                bool m4Idle = rbx_metal::IsMetal4QueueIdleLocked(ctx);
                for (size_t pi = 0; pi < ctx->tboFallbackPool.size();) {
                    const auto &cand = ctx->tboFallbackPool[pi];
                    if (cand.buffer && cand.retireSeq <= completedSeq &&
                        (m4Idle || cand.retireM4Tick <= doneM4) &&
                        cand.sizeBytes >= alignedSize && cand.sizeBytes <= alignedSize * 2ull) {
                        id<MTLBuffer> candBuf = cand.buffer;
                        uint64_t candSize = cand.sizeBytes;
                        bool wasVolatile = cand.isVolatile;
                        ctx->tboFallbackPoolBytes -= std::min(ctx->tboFallbackPoolBytes, candSize);
                        ctx->tboFallbackPool.erase(ctx->tboFallbackPool.begin() + static_cast<ptrdiff_t>(pi));
                        if (wasVolatile &&
                            [candBuf setPurgeableState:MTLPurgeableStateNonVolatile] == MTLPurgeableStateEmpty) {
                            rbx_metal::UntrackResidencyResourceLocked(ctx, candBuf, candSize);
                            continue;
                        }
                        alignedBuf = candBuf;
                        reusedFromPool = true;
                        break;
                    }
                    ++pi;
                }
                if (!alignedBuf) {
                    alignedBuf = [ctx->device newBufferWithLength:static_cast<NSUInteger>(alignedSize)
                                                          options:MTLResourceStorageModePrivate];
                }
                if (alignedBuf) {
                    if (!reusedFromPool) {
                        rbx_metal::TrackResidencyResourceLocked(ctx, alignedBuf);
                    }
                    uint64_t byteSpan = std::min<uint64_t>(copySpan, alignedSize);
                    if (byteSpan > 0ull) {
                        bool backgrounded = ctx->asyncState && ctx->asyncState->backgrounded.load(std::memory_order_acquire);
                        bool copied = false;
                        if ((rbx_metal::HasActiveRenderEncLocked(ctx) || rbx_metal::HasActiveComputeEncLocked(ctx)) &&
                            it->second.lastActiveCmdTag != ctx->activeCmdTag &&
                            !backgrounded &&
                            rbx_metal::HasAnyQueueLocked(ctx)) {
                            copied = rbx_metal::EncodeCopyBufferLocked(
                                ctx, /*preload=*/true, mtlBuf, offset, alignedBuf, 0ull, byteSpan, /*dstMayAliasTexture=*/true);
                            if (copied) {
                                usedFallbackPreload = true;
                                it->second.lastPreloadTag = ctx->pendingPreloadTag;
                            }
                        }
                        if (!copied) {
                            rbx_metal::EncodeCopyBufferLocked(
                                ctx, /*preload=*/false, mtlBuf, offset, alignedBuf, 0ull, byteSpan, /*dstMayAliasTexture=*/true);
                        }
                    }
                    @try {
                        MTLTextureDescriptor *tbd =
                            [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:mtlFmt
                                                                                   width:texelCount
                                                                         resourceOptions:MTLResourceStorageModePrivate
                                                                                   usage:tbUsage];
                        tex = [alignedBuf newTextureWithDescriptor:tbd offset:0 bytesPerRow:static_cast<NSUInteger>(alignedBpr)];
                    } @catch (NSException *) {
                        tex = nil;
                    }
                    if (tex) {
                        ownedBackingBuf = alignedBuf;
                        trackedSourceSize = byteSpan;
                        isTbFallback = 1u;
                    } else {
                        uint64_t abLen = static_cast<uint64_t>([alignedBuf length]);
                        if (abLen <= rbx_metal::kMaxTboFallbackSingleBufferBytes &&
                            ctx->tboFallbackPool.size() < rbx_metal::kMaxTboFallbackPoolBuffers &&
                            ctx->tboFallbackPoolBytes + abLen <= rbx_metal::kMaxTboFallbackPoolBytes) {
                            ctx->tboFallbackPool.push_back(rbx_metal::PooledBackingBuffer{
                                alignedBuf,
                                abLen,
                                ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u,
                                rbx_metal::NextRetireM4TickLocked(ctx),
                                false});
                            ctx->tboFallbackPoolBytes += abLen;
                        } else {
                            rbx_metal::UntrackResidencyResourceLocked(ctx, alignedBuf, abLen);
                        }
                    }
                }
            }
        } else {
            uint64_t texelBytes = rbx_metal::PixelFormatBytesPerTexel(pixel_format);
            NSUInteger max2D = ctx->caps.max_texture_2d_size;
            bool eligibleLinear =
                !rbx_metal::IsCompressedPixelFormat(pixel_format) &&
                !rbx_metal::IsDepthOrStencilPixelFormat(pixel_format) &&
                texelBytes > 0u &&
                [mtlBuf storageMode] != MTLStorageModeMemoryless &&
                width <= max2D && height <= max2D;

            NSUInteger align = 0u;
            if (eligibleLinear) {
                @try {
                    align = std::max<NSUInteger>(16u, [ctx->device minimumLinearTextureAlignmentForPixelFormat:mtlFmt]);
                } @catch (NSException *) {
                    align = 0u;
                }
            }

            bool canAliasDirect =
                eligibleLinear &&
                align > 0u &&
                (offset % align == 0) &&
                (bytes_per_row % align == 0) &&
                (bytes_per_row >= align) &&
                (static_cast<uint64_t>(bytes_per_row) >= static_cast<uint64_t>(width) * texelBytes) &&
                (offset + static_cast<uint64_t>(bytes_per_row) * height <= it->second.sizeBytes);

            if (canAliasDirect) {
                @try {
                    MTLTextureDescriptor *tdesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:mtlFmt
                                                                                                       width:width
                                                                                                      height:height
                                                                                                   mipmapped:NO];
                    tdesc.usage = tbUsage & ~(MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView);
                    tdesc.resourceOptions = [mtlBuf resourceOptions];
                    tex = [mtlBuf newTextureWithDescriptor:tdesc offset:static_cast<NSUInteger>(offset) bytesPerRow:bytes_per_row];
                    if (tex) {
                        isAlias = 1;
                        aliasSpan = static_cast<uint64_t>(bytes_per_row) * height;
                    }
                } @catch (NSException *) {
                    tex = nil;
                }
            }

            if (!tex) {
                uint32_t effW = std::min<uint32_t>(width, static_cast<uint32_t>(max2D));
                uint32_t effH = std::min<uint32_t>(height, static_cast<uint32_t>(max2D));
                MTLTextureDescriptor *tdesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:mtlFmt
                                                                                                   width:effW
                                                                                                  height:effH
                                                                                               mipmapped:NO];
                tdesc.usage = tbUsage;
                tdesc.storageMode = MTLStorageModePrivate;
                @try {
                    tex = [ctx->device newTextureWithDescriptor:tdesc];
                } @catch (NSException *) {
                    tex = nil;
                }
                if (!tex) {
                    return RBX_METAL_ERR_OOM;
                }
                uint64_t availBytes = it->second.sizeBytes - offset;
                uint64_t neededBytes = static_cast<uint64_t>(bytes_per_row) * effH;
                uint64_t minRow = texelBytes > 0u ? static_cast<uint64_t>(effW) * texelBytes : 4ull;
                if (!rbx_metal::HasDepthAspect(pixel_format) &&
                    !rbx_metal::HasStencilAspect(pixel_format) &&
                    !rbx_metal::IsCompressedPixelFormat(pixel_format) &&
                    bytes_per_row >= minRow &&
                    availBytes >= neededBytes) {
                    if (rbx_metal::EncodeCopyBufferToTextureLocked(
                            ctx, /*preload=*/false, mtlBuf, offset, bytes_per_row, 0,
                            MTLSizeMake(effW, effH, 1), tex, 0, 0, MTLOriginMake(0, 0, 0), MTLBlitOptionNone)) {
                        trackedSourceSize = neededBytes;
                    }
                }
            }
        }
        if (!tex) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }

        bool trackedTexRes = false;
        uint64_t aliasHeapId = 0ull;
        if (ownedBackingBuf) {
            trackedTexRes = true;
        } else if (isAlias) {
            // Keep the backing buffer or its MTLHeap resident for the full lifetime of buffer-backed aliases.
            if (it->second.heapId != 0) {
                auto hit = ctx->heaps.find(it->second.heapId);
                if (hit != ctx->heaps.end()) {
                    hit->second.activeAllocations++;
                    aliasHeapId = it->second.heapId;
                }
            } else if (mtlBuf) {
                rbx_metal::TrackResidencyResourceLocked(ctx, mtlBuf);
                trackedTexRes = true;
            }
        } else {
            rbx_metal::TrackResidencyResourceLocked(ctx, tex);
            trackedTexRes = true;
        }

        if (isAlias) {
            it->second.textureAliasCount++;
        }
        uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
        rbx_metal::TextureRecord rec;
        rec.texture = tex;
        rec.sampledTexture = tex;
        rec.backingBuffer = ownedBackingBuf;
        rec.fallbackBackingSize = ownedBackingBuf ? static_cast<uint64_t>([ownedBackingBuf length]) : 0ull;
        uint64_t fbActualBytes = 0ull;
        if (!isAlias) {
            if (ownedBackingBuf) {
                fbActualBytes = static_cast<uint64_t>([ownedBackingBuf allocatedSize]);
                if (fbActualBytes == 0ull) fbActualBytes = static_cast<uint64_t>([ownedBackingBuf length]);
            } else {
                fbActualBytes = static_cast<uint64_t>([tex allocatedSize]);
                if (fbActualBytes == 0ull) fbActualBytes = static_cast<uint64_t>(bytes_per_row) * height;
            }
        }
        rec.estimatedBytes = fbActualBytes;
        rec.gpuResourceId = ResourceIdToU64([tex gpuResourceID]);
        rec.sampledGpuResourceId = rec.gpuResourceId;
        rec.effectiveStorage = RBX_METAL_STORAGE_PRIVATE;
        rec.width = static_cast<uint32_t>([tex width]);
        rec.height = static_cast<uint32_t>([tex height]);
        rec.pixelFormat = pixel_format;
        rec.heapId = aliasHeapId;
        rec.residencyTracked = trackedTexRes;
        rec.isAlias = isAlias;
        rec.ownsBufferAliasRef = isAlias;
        rec.sourceBufferHandle = buffer;
        rec.sourceBufferOffset = offset;
        rec.sourceBufferSize = isAlias ? aliasSpan : trackedSourceSize;
        if (!isAlias && trackedSourceSize > 0ull) {
            rec.sourceWriteGeneration = it->second.writeGeneration;
            rec.isTextureBufferFallback = isTbFallback;
            rec.countedAsSourceBufTexture = 1u;
            ctx->liveNonAliasSourceBufTextures++;
            it->second.lastActiveCmdTag = ctx->activeCmdTag;
            it->second.lastUsedCmdSeq = nextSeq;
            rec.lastActiveCmdTag = ctx->activeCmdTag;
            rec.lastUsedCmdSeq = nextSeq;
            if (usedFallbackPreload) {
                rec.lastPreloadTag = ctx->pendingPreloadTag;
            }
        }
        uint64_t estBytes = rec.estimatedBytes;
        bool registerSourceBufDep = (!isAlias && trackedSourceSize > 0ull);
        PopulateTextureRecordMetaLocked(rec);
        uint64_t handle = ctx->textures.insert(std::move(rec));
        if (isAlias != 0u) {
            uint64_t rStart = (aliasSpan > 0ull) ? offset : 0ull;
            uint64_t rEnd = (aliasSpan > 0ull) ? (offset + aliasSpan) : it->second.sizeBytes;
            it->second.textureAliasRanges.push_back(
                rbx_metal::BufferAliasRange{handle, rStart, rEnd});
        }
        if (registerSourceBufDep) {
            auto inserted = ctx->textures.find(handle);
            if (inserted != ctx->textures.end()) {
                inserted->second.selfHandle = handle;
            }
            it->second.nonAliasSourceBufTexHandles.push_back(handle);
        }
        if (!isAlias) {
            ctx->texturesPrivateBytes += estBytes;
            ctx->texturesPrivateCount++;
        }
        *out_texture = handle;
        return RBX_METAL_OK;
    }
}

void rbx_metal_texture_destroy(rbx_metal_device_t device, rbx_metal_texture_t texture) {
    if (texture == 0) return;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return;

    @autoreleasepool {
        std::unique_lock<std::mutex> lock(ctx->mutex);
        auto it = ctx->textures.find(texture);
        if (it == ctx->textures.end()) return;
        if (!ctx->m4PendingBcCopies.empty()) {
            rbx_metal::FlushPendingBcCopiesLocked(ctx, /*preload=*/false);
        }
        if (!ctx->m4PendingPreloadBcCopies.empty()) {
            rbx_metal::FlushPendingBcCopiesLocked(ctx, /*preload=*/true);
        }
        if (rbx_metal::HasPendingPreloadLocked(ctx)) {
            bool needsPreloadFlush = (it->second.lastPreloadTag == ctx->pendingPreloadTag);
            if (!needsPreloadFlush && it->second.sourceBufferHandle != 0u) {
                auto sbit = ctx->buffers.find(it->second.sourceBufferHandle);
                if (sbit != ctx->buffers.end() && sbit->second.lastPreloadTag == ctx->pendingPreloadTag) {
                    needsPreloadFlush = true;
                }
            }
            if (needsPreloadFlush) {
                rbx_metal::FlushPendingPreloadLocked(ctx, false);
                it = ctx->textures.find(texture);
                if (it == ctx->textures.end()) return;
            }
        }
        if (it->second.fallbackDirtyWrite != 0u && it->second.sourceBufferHandle != 0u) {
            rbx_metal::FlushDirtyFallbackTextureBuffersLocked(ctx);
            rbx_metal::EndActiveEncodersLocked(ctx);
            it = ctx->textures.find(texture);
            if (it == ctx->textures.end()) return;
        }
        const auto &rec = it->second;
        if (rec.ownsBufferAliasRef && rec.sourceBufferHandle != 0u) {
            auto bit = ctx->buffers.find(rec.sourceBufferHandle);
            if (bit != ctx->buffers.end()) {
                if (bit->second.textureAliasCount > 0u) {
                    bit->second.textureAliasCount--;
                }
                auto &ar = bit->second.textureAliasRanges;
                ar.erase(
                    std::remove_if(ar.begin(), ar.end(), [texture](const rbx_metal::BufferAliasRange &e) {
                        return e.texHandle == texture;
                    }),
                    ar.end());
            }
        }
        uint64_t completedSeq = rbx_metal::RefreshCompletedCmdSeqLocked(ctx);
        bool texInActive = rbx_metal::HasActiveCmdLocked(ctx) &&
            ((rec.lastActiveCmdTag == ctx->activeCmdTag) ||
             ((rec.bindlessRefCount > 0u || rec.inBindlessArray != 0u) && ctx->activeCmdHasBindlessTextures) ||
             (rec.texture && ctx->activeCmdTextures.count((__bridge const void *)rec.texture) > 0u));
        bool m4Busy = ctx->useMetal4Commands && !rbx_metal::IsMetal4QueueIdleLocked(ctx);
        bool bindlessOrViewedInFlight = (rec.bindlessRefCount > 0u || rec.activeViewCount > 0u) && m4Busy;
        bool inUse = texInActive ||
                     (rec.lastUsedCmdSeq > 0ull && completedSeq < rec.lastUsedCmdSeq) ||
                     rbx_metal::IsResourcePreloadActiveLocked(ctx, rec.lastPreloadTag) ||
                     bindlessOrViewedInFlight;
        if (rec.parentTexHandle != 0u) {
            auto pit = ctx->textures.find(rec.parentTexHandle);
            if (pit != ctx->textures.end()) {
                if (pit->second.activeViewCount > 0u) {
                    pit->second.activeViewCount--;
                }
                pit->second.lastUsedCmdSeq = std::max(pit->second.lastUsedCmdSeq, rec.lastUsedCmdSeq);
                pit->second.lastPreloadTag = std::max(pit->second.lastPreloadTag, rec.lastPreloadTag);
                if (texInActive) {
                    pit->second.lastActiveCmdTag = ctx->activeCmdTag;
                }
            }
        }

        if (rec.backingBuffer) {
            if (rec.fallbackBackingSize > 0ull &&
                rec.fallbackBackingSize <= rbx_metal::kMaxTboFallbackSingleBufferBytes &&
                ctx->tboFallbackPool.size() < rbx_metal::kMaxTboFallbackPoolBuffers &&
                ctx->tboFallbackPoolBytes + rec.fallbackBackingSize <= rbx_metal::kMaxTboFallbackPoolBytes) {
                uint64_t retireSeq = inUse ? (ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u) : 0ull;
                uint64_t retireM4 = inUse ? rbx_metal::NextRetireM4TickLocked(ctx) : 0ull;
                bool markVolatile = false;
                ctx->tboFallbackPool.push_back(rbx_metal::PooledBackingBuffer{
                    rec.backingBuffer, rec.fallbackBackingSize, retireSeq, retireM4, markVolatile});
                ctx->tboFallbackPoolBytes += rec.fallbackBackingSize;
            } else {
                uint64_t backingBytes = rec.fallbackBackingSize > 0ull ? rec.fallbackBackingSize : rec.estimatedBytes;
                rbx_metal::UntrackResidencyResourceLocked(ctx, rec.backingBuffer, backingBytes);
                if (inUse) {
                    rbx_metal::DeferObjectRetirementLocked(ctx, rec.backingBuffer);
                }
            }
        } else if (rec.residencyTracked && rec.heapId == 0 && rec.effectiveStorage != RBX_METAL_STORAGE_MEMORYLESS && rec.texture) {
            id<MTLTexture> resTex = [rec.texture parentTexture] ? [rec.texture parentTexture] : rec.texture;
            while (id<MTLTexture> parent = [resTex parentTexture]) {
                resTex = parent;
            }
            id resRoot = [resTex buffer] ? static_cast<id>([resTex buffer]) : static_cast<id>(resTex);
            if (inUse) {
                rbx_metal::UntrackResidencyResourceLocked(ctx, resRoot, rec.estimatedBytes);
            } else {
                rbx_metal::RemoveResidencyResourceImmediateLocked(ctx, resRoot, rec.estimatedBytes);
            }
        }
        if (inUse) {
            if (rec.texture) {
                rbx_metal::DeferObjectRetirementLocked(ctx, rec.texture);
            }
            if (rec.sampledTexture && rec.sampledTexture != rec.texture) {
                rbx_metal::DeferObjectRetirementLocked(ctx, rec.sampledTexture);
            }
            if (rec.storageWriteTexture &&
                rec.storageWriteTexture != rec.texture &&
                rec.storageWriteTexture != rec.sampledTexture) {
                rbx_metal::DeferObjectRetirementLocked(ctx, rec.storageWriteTexture);
            }
            for (uint32_t rv = 0u; rv < 10u; ++rv) {
                if (rec.retypedViews[rv]) {
                    rbx_metal::DeferObjectRetirementLocked(ctx, rec.retypedViews[rv]);
                }
                if (rec.sampledRetypedViews[rv]) {
                    rbx_metal::DeferObjectRetirementLocked(ctx, rec.sampledRetypedViews[rv]);
                }
            }
        }
        if (rec.inBindlessArray != 0u || rec.bindlessRefCount > 0u) {
            rbx_metal::ScrubDestroyedTextureFromResourceArraysLocked(ctx, texture, rec.parentTexHandle);
        }
        if (rec.effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS) {
            ctx->texturesMemorylessVirtualBytes -= std::min(ctx->texturesMemorylessVirtualBytes, rec.estimatedBytes);
            if (ctx->texturesMemorylessCount > 0) ctx->texturesMemorylessCount--;
        } else if (!rec.isAlias) {
            ctx->texturesPrivateBytes -= std::min(ctx->texturesPrivateBytes, rec.estimatedBytes);
            if (ctx->texturesPrivateCount > 0) ctx->texturesPrivateCount--;
        }
        if (rec.countedAsSourceBufTexture != 0u) {
            if (ctx->liveNonAliasSourceBufTextures > 0u) {
                ctx->liveNonAliasSourceBufTextures--;
            }
            if (rec.markedStale != 0u) {
                ctx->staleSourceBufTextures.erase(texture);
            }
            if (rec.sourceBufferHandle != 0u) {
                auto sbit = ctx->buffers.find(rec.sourceBufferHandle);
                if (sbit != ctx->buffers.end()) {
                    auto &deps = sbit->second.nonAliasSourceBufTexHandles;
                    for (size_t di = 0u; di < deps.size(); ++di) {
                        if (deps[di] == texture) {
                            deps[di] = deps.back();
                            deps.pop_back();
                            break;
                        }
                    }
                }
            }
        }
        if (rec.heapId != 0) {
            auto hit = ctx->heaps.find(rec.heapId);
            if (hit != ctx->heaps.end() && hit->second.activeAllocations > 0) {
                uint64_t holdSeq = inUse
                    ? (ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u)
                    : rec.lastUsedCmdSeq;
                hit->second.lastUsedCmdSeq = std::max(hit->second.lastUsedCmdSeq, holdSeq);
                uint64_t holdM4 = inUse ? rbx_metal::NextRetireM4TickLocked(ctx) : 0ull;
                hit->second.lastUsedM4Tick = std::max(hit->second.lastUsedM4Tick, holdM4);
                hit->second.activeAllocations--;
                if (hit->second.activeAllocations == 0 && !inUse) {
                    ReclaimExcessEmptyHeapsLocked(ctx, hit->second.heapClass);
                }
            }
        }
        ctx->textures.erase(it);
    }
}

rbx_metal_status_t rbx_metal_texture_upload_region(
    rbx_metal_device_t device,
    rbx_metal_texture_t texture,
    uint32_t mip_level,
    uint32_t slice,
    uint32_t x,
    uint32_t y,
    uint32_t z,
    uint32_t width,
    uint32_t height,
    uint32_t depth,
    uint32_t bytes_per_row,
    uint32_t bytes_per_image,
    const void *pixels,
    uint64_t pixel_bytes) {
    if (!pixels || pixel_bytes == 0 || width == 0 || height == 0 || depth == 0 || bytes_per_row == 0) {
        return RBX_METAL_ERR_INVALID_ARG;
    }
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    @autoreleasepool {
        std::unique_lock<std::mutex> lock(ctx->mutex);
        rbx_metal::MaybePaceRingRetiredMemoryLocked(ctx);
        auto it = ctx->textures.find(texture);
        if (it == ctx->textures.end() || !it->second.texture) return RBX_METAL_ERR_INVALID_ARG;
        if (it->second.effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }
        if (rbx_metal::IsEmulatedBcFormat(ctx, it->second.pixelFormat) &&
            ctx->bcTranscode &&
            !ctx->bcTranscode->finished.load(std::memory_order_acquire)) {
            std::shared_ptr<rbx_metal::BcTranscodeState> bcState = ctx->bcTranscode;
            id<MTLDevice> warmDev = ctx->device;
            lock.unlock();
            rbx_metal::EnsureBcTranscodePipelines(bcState, warmDev);
            lock.lock();
            it = ctx->textures.find(texture);
            if (it == ctx->textures.end() || !it->second.texture) return RBX_METAL_ERR_INVALID_ARG;
            if (it->second.effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS) {
                return RBX_METAL_ERR_UNSUPPORTED;
            }
        }

        id<MTLTexture> dstTex = it->second.texture;
        const void *preloadRootKey = it->second.rootKey
            ? it->second.rootKey
            : (it->second.parentTexKey
                ? it->second.parentTexKey
                : (it->second.texKey ? it->second.texKey : (__bridge const void *)dstTex));
        const uint32_t absPreloadLevel = it->second.absBaseLevel + mip_level;
        const uint32_t absPreloadSlice = it->second.absBaseSlice + slice;
        auto flushSameTexPreloadIfNeeded = [&]() -> bool {
            if (!rbx_metal::HasPendingPreloadLocked(ctx)) {
                return true;
            }
            bool needsFlush = (it->second.lastPreloadTag == ctx->pendingPreloadTag);
            if (!needsFlush) {
                for (const auto &e : ctx->m4PendingPreloadTexSubres) {
                    if (e.rootTexKey == preloadRootKey) {
                        needsFlush = true;
                        break;
                    }
                }
            }
            if (needsFlush) {
                rbx_metal::FlushPendingPreloadLocked(ctx, false);
                it = ctx->textures.find(texture);
                if (it == ctx->textures.end() || !it->second.texture) {
                    return false;
                }
                dstTex = it->second.texture;
                preloadRootKey = it->second.rootKey
                    ? it->second.rootKey
                    : (it->second.parentTexKey
                        ? it->second.parentTexKey
                        : (it->second.texKey ? it->second.texKey : (__bridge const void *)dstTex));
            }
            return true;
        };
        auto flushPreloadIfColliding = [&](uint8_t uploadKind) -> bool {
            if (!rbx_metal::HasPendingPreloadLocked(ctx)) {
                return true;
            }
            bool foundSameRoot = false;
            bool collisionOrMix = (ctx->m4PendingPreloadTexSubres.size() >= 256u);
            for (const auto &e : ctx->m4PendingPreloadTexSubres) {
                if (e.rootTexKey == preloadRootKey) {
                    foundSameRoot = true;
                    if (e.kind != uploadKind || (e.absLevel == absPreloadLevel && e.absSlice == absPreloadSlice)) {
                        collisionOrMix = true;
                        break;
                    }
                }
            }
            if (!collisionOrMix && !foundSameRoot && it->second.lastPreloadTag == ctx->pendingPreloadTag) {
                collisionOrMix = true;
            }
            if (collisionOrMix) {
                rbx_metal::FlushPendingPreloadLocked(ctx, false);
                it = ctx->textures.find(texture);
                if (it == ctx->textures.end() || !it->second.texture) {
                    return false;
                }
                dstTex = it->second.texture;
                preloadRootKey = it->second.rootKey
                    ? it->second.rootKey
                    : (it->second.parentTexKey
                        ? it->second.parentTexKey
                        : (it->second.texKey ? it->second.texKey : (__bridge const void *)dstTex));
            }
            return true;
        };
        MTLTextureType dstType = [dstTex textureType];
        if (dstType == MTLTextureTypeTextureBuffer) {
            if (!flushSameTexPreloadIfNeeded()) return RBX_METAL_ERR_INVALID_ARG;
            id<MTLBuffer> tbBuf = [dstTex buffer];
            if (!tbBuf) return RBX_METAL_ERR_UNSUPPORTED;
            NSUInteger tbOff = [dstTex bufferOffset];
            NSUInteger tbLen = [tbBuf length];
            if (tbOff >= tbLen) return RBX_METAL_ERR_INVALID_ARG;
            uint64_t span = std::min<uint64_t>(pixel_bytes, static_cast<uint64_t>(tbLen - tbOff));
            id<MTLBuffer> staging = nil;
            uint64_t stagingOff = 0ull;
            __unsafe_unretained id<MTLBuffer> ringTmp = nil;
            if (span <= rbx_metal::kUploadRingMaxSuballocBytes &&
                rbx_metal::AllocateUploadSpaceLocked(ctx, span, 16ull, &ringTmp, &stagingOff) &&
                ringTmp) {
                staging = ringTmp;
                std::memcpy(static_cast<uint8_t *>([staging contents]) + stagingOff, pixels, static_cast<size_t>(span));
            } else {
                staging = [ctx->device newBufferWithBytes:pixels
                                                  length:static_cast<NSUInteger>(span)
                                                 options:MTLResourceStorageModeShared];
                stagingOff = 0ull;
                if (!staging) return RBX_METAL_ERR_OOM;
                rbx_metal::TrackTransientResidencyLocked(ctx, staging, span);
            }
            if (!rbx_metal::EncodeCopyBufferLocked(
                    ctx, /*preload=*/false, staging, stagingOff, tbBuf, static_cast<uint64_t>(tbOff), span,
                    /*dstMayAliasTexture=*/true)) {
                return RBX_METAL_ERR_INTERNAL;
            }
            it->second.lastActiveCmdTag = ctx->activeCmdTag;
            it->second.lastUsedCmdSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
            if (it->second.sourceBufferHandle != 0u) {
                if (it->second.isAlias != 0u) {
                    rbx_metal::TouchAliasSourceBufferLocked(ctx, it->second, it->second.lastUsedCmdSeq, /*isWrite=*/true);
                } else if (it->second.isTextureBufferFallback != 0u && it->second.fallbackDirtyWrite == 0u) {
                    it->second.fallbackDirtyWrite = 1u;
                    ctx->dirtyFallbackTextures.push_back(texture);
                }
            }
            return RBX_METAL_OK;
        }

        if (mip_level >= [dstTex mipmapLevelCount] || slice >= MaxSlicesForTexture(dstTex)) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        if ([dstTex sampleCount] > 1u) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }
        uint32_t blockW = 1u, blockH = 1u, blockBytes = 0u;
        if (!rbx_metal::GetPixelFormatBlockLayout(it->second.pixelFormat, blockW, blockH, blockBytes) || blockBytes == 0u) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }
        NSUInteger mipW = std::max<NSUInteger>(1u, [dstTex width] >> mip_level);
        NSUInteger mipH = (dstType == MTLTextureType1D || dstType == MTLTextureType1DArray)
                              ? 1u
                              : std::max<NSUInteger>(1u, [dstTex height] >> mip_level);
        NSUInteger mipD = (dstType == MTLTextureType3D)
                              ? std::max<NSUInteger>(1u, [dstTex depth] >> mip_level)
                              : 1u;
        uint32_t effY = (dstType == MTLTextureType1D || dstType == MTLTextureType1DArray) ? 0u : y;
        uint32_t effH = (dstType == MTLTextureType1D || dstType == MTLTextureType1DArray) ? 1u : height;
        if (static_cast<NSUInteger>(x) + width > mipW ||
            static_cast<NSUInteger>(effY) + effH > mipH ||
            static_cast<NSUInteger>(z) + depth > mipD) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        if (blockW > 1u || blockH > 1u) {
            if ((x % blockW) != 0u || (effY % blockH) != 0u ||
                ((width % blockW) != 0u && static_cast<NSUInteger>(x) + width != mipW) ||
                ((effH % blockH) != 0u && static_cast<NSUInteger>(effY) + effH != mipH)) {
                return RBX_METAL_ERR_INVALID_ARG;
            }
        }

        bool is1D = (dstType == MTLTextureType1D || dstType == MTLTextureType1DArray);
        bool usedInActiveCmd = (it->second.lastActiveCmdTag == ctx->activeCmdTag) ||
                               (it->second.inBindlessArray != 0u && ctx->activeCmdHasBindlessTextures);
        if (!usedInActiveCmd && it->second.parentTexHandle != 0u) {
            auto pit = ctx->textures.find(it->second.parentTexHandle);
            if (pit != ctx->textures.end() &&
                (pit->second.lastActiveCmdTag == ctx->activeCmdTag ||
                 (pit->second.inBindlessArray != 0u && ctx->activeCmdHasBindlessTextures))) {
                usedInActiveCmd = true;
            }
        }
        if (!usedInActiveCmd) {
            const void *tk = it->second.texKey ? it->second.texKey : (__bridge const void *)dstTex;
            if (ctx->activeCmdTextures.find(tk) != ctx->activeCmdTextures.end()) {
                usedInActiveCmd = true;
            } else if (it->second.parentTexKey != nullptr) {
                if (ctx->activeCmdTextures.find(it->second.parentTexKey) != ctx->activeCmdTextures.end()) {
                    usedInActiveCmd = true;
                }
            }
        }
        bool isEmulatedBc = rbx_metal::IsEmulatedBcFormat(ctx, it->second.pixelFormat);
        bool backgrounded = ctx->asyncState && ctx->asyncState->backgrounded.load(std::memory_order_acquire);
        bool canPreload = rbx_metal::HasActiveRenderEncLocked(ctx) &&
                          (!isEmulatedBc || ctx->useMetal4Commands) &&
                          (it->second.isAlias == 0u) &&
                          !usedInActiveCmd &&
                          !backgrounded &&
                          rbx_metal::HasAnyQueueLocked(ctx);
        if (!canPreload && !flushSameTexPreloadIfNeeded()) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        MTLPixelFormat mtlFmt = [dstTex pixelFormat];
        const bool isSplitDepthStencilUpload =
            !is1D &&
            (it->second.pixelFormat == RBX_METAL_FMT_D24_UNORM_S8 ||
             it->second.pixelFormat == RBX_METAL_FMT_D32_FLOAT_S8) &&
            mtlFmt == MTLPixelFormatDepth32Float_Stencil8;
        const uint8_t preloadUploadKind = isEmulatedBc ? 2u : (isSplitDepthStencilUpload ? 3u : 1u);
        if (canPreload && !flushPreloadIfColliding(preloadUploadKind)) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        if (isSplitDepthStencilUpload) {
            bool isD24 = (it->second.pixelFormat == RBX_METAL_FMT_D24_UNORM_S8);
            uint64_t srcTexelBytes = isD24 ? 4ull : 8ull;
            uint64_t srcRowBytes = std::max<uint64_t>(bytes_per_row, static_cast<uint64_t>(width) * srcTexelBytes);
            uint64_t srcSliceStride = (bytes_per_image > 0u) ? static_cast<uint64_t>(bytes_per_image) : (srcRowBytes * effH);
            uint64_t dBpr = AlignUpU64(static_cast<uint64_t>(width) * 4ull, 4ull);
            uint64_t sBpr = AlignUpU64(static_cast<uint64_t>(width), 4ull);
            uint64_t dImgBytes = dBpr * effH;
            uint64_t sImgBytes = sBpr * effH;
            uint64_t dTotal = dImgBytes * depth;
            uint64_t sTotal = sImgBytes * depth;
            uint64_t maxBufLen = rbx_metal::DeviceMaxBufferLengthLocked(ctx);
            if (dTotal == 0ull || sTotal == 0ull || dTotal > maxBufLen || sTotal > maxBufLen) {
                return RBX_METAL_ERR_OOM;
            }
            id<MTLBuffer> dStaging = nil;
            id<MTLBuffer> sStaging = nil;
            uint64_t dOff = 0ull;
            uint64_t sOff = 0ull;
            uint8_t *dDst = nullptr;
            uint8_t *sDst = nullptr;
            uint64_t dAligned = AlignUpU64(dTotal, 16ull);
            uint64_t combinedTotal = (dAligned <= UINT64_MAX - sTotal) ? (dAligned + sTotal) : UINT64_MAX;
            if (combinedTotal <= rbx_metal::kUploadRingMaxSuballocBytes) {
                __unsafe_unretained id<MTLBuffer> dsStaging = nil;
                uint64_t dsOff = 0ull;
                if (rbx_metal::AllocateUploadSpaceLocked(ctx, combinedTotal, 16ull, &dsStaging, &dsOff) && dsStaging) {
                    dStaging = dsStaging;
                    sStaging = dsStaging;
                    dOff = dsOff;
                    sOff = dsOff + dAligned;
                    uint8_t *base = (dsStaging == ctx->uploadRingActive && ctx->uploadRingActivePtr)
                        ? ctx->uploadRingActivePtr
                        : static_cast<uint8_t *>([dsStaging contents]);
                    dDst = base + dOff;
                    sDst = base + sOff;
                }
            }
            if (!dStaging || !sStaging) {
                dStaging = [ctx->device newBufferWithLength:static_cast<NSUInteger>(dTotal)
                                                   options:MTLResourceStorageModeShared];
                sStaging = [ctx->device newBufferWithLength:static_cast<NSUInteger>(sTotal)
                                                   options:MTLResourceStorageModeShared];
                if (!dStaging || !sStaging) return RBX_METAL_ERR_OOM;
                rbx_metal::TrackTransientResidencyLocked(ctx, dStaging, dTotal);
                rbx_metal::TrackTransientResidencyLocked(ctx, sStaging, sTotal);
                dOff = 0ull;
                sOff = 0ull;
                dDst = static_cast<uint8_t *>([dStaging contents]);
                sDst = static_cast<uint8_t *>([sStaging contents]);
            }
            std::memset(dDst, 0, static_cast<size_t>(dTotal));
            std::memset(sDst, 0, static_cast<size_t>(sTotal));

            const uint8_t *srcBase = static_cast<const uint8_t *>(pixels);
            for (uint32_t dIdx = 0u; dIdx < depth; ++dIdx) {
                uint64_t srcSliceOff = static_cast<uint64_t>(dIdx) * srcSliceStride;
                if (srcSliceOff >= pixel_bytes) break;
                for (uint32_t r = 0u; r < effH; ++r) {
                    uint64_t rowOff = srcSliceOff + static_cast<uint64_t>(r) * srcRowBytes;
                    if (rowOff >= pixel_bytes) break;
                    float *dRow = reinterpret_cast<float *>(dDst + static_cast<uint64_t>(dIdx) * dImgBytes + static_cast<uint64_t>(r) * dBpr);
                    uint8_t *sRow = sDst + static_cast<uint64_t>(dIdx) * sImgBytes + static_cast<uint64_t>(r) * sBpr;
                    for (uint32_t c = 0u; c < width; ++c) {
                        uint64_t texelOff = rowOff + static_cast<uint64_t>(c) * srcTexelBytes;
                        if (texelOff + srcTexelBytes > pixel_bytes) break;
                        if (isD24) {
                            uint32_t w = 0u;
                            std::memcpy(&w, srcBase + texelOff, sizeof(uint32_t));
                            dRow[c] = static_cast<float>(w & 0x00FFFFFFu) / 16777215.0f;
                            sRow[c] = static_cast<uint8_t>((w >> 24) & 0xFFu);
                        } else {
                            float df = 0.0f;
                            uint32_t sw = 0u;
                            std::memcpy(&df, srcBase + texelOff, sizeof(float));
                            std::memcpy(&sw, srcBase + texelOff + 4ull, sizeof(uint32_t));
                            dRow[c] = df;
                            sRow[c] = static_cast<uint8_t>(sw & 0xFFu);
                        }
                    }
                }
            }

            NSUInteger dImgStride = (dstType == MTLTextureType3D || depth > 1u) ? static_cast<NSUInteger>(dImgBytes) : 0u;
            NSUInteger sImgStride = (dstType == MTLTextureType3D || depth > 1u) ? static_cast<NSUInteger>(sImgBytes) : 0u;
            bool usedPreloadDs = false;
            if (canPreload) {
                usedPreloadDs =
                    rbx_metal::EncodeCopyBufferToTextureLocked(
                        ctx, /*preload=*/true, dStaging, dOff, static_cast<NSUInteger>(dBpr), dImgStride,
                        MTLSizeMake(width, effH, depth), dstTex, slice, mip_level,
                        MTLOriginMake(x, effY, z), MTLBlitOptionDepthFromDepthStencil,
                        /*srcIsImmutableStaging=*/true) &&
                    rbx_metal::EncodeCopyBufferToTextureLocked(
                        ctx, /*preload=*/true, sStaging, sOff, static_cast<NSUInteger>(sBpr), sImgStride,
                        MTLSizeMake(width, effH, depth), dstTex, slice, mip_level,
                        MTLOriginMake(x, effY, z), MTLBlitOptionStencilFromDepthStencil,
                        /*srcIsImmutableStaging=*/true);
            }
            if (!usedPreloadDs) {
                if (canPreload && !flushSameTexPreloadIfNeeded()) {
                    return RBX_METAL_ERR_INVALID_ARG;
                }
                if (!rbx_metal::EncodeCopyBufferToTextureLocked(
                        ctx, /*preload=*/false, dStaging, dOff, static_cast<NSUInteger>(dBpr), dImgStride,
                        MTLSizeMake(width, effH, depth), dstTex, slice, mip_level,
                        MTLOriginMake(x, effY, z), MTLBlitOptionDepthFromDepthStencil,
                        /*srcIsImmutableStaging=*/true) ||
                    !rbx_metal::EncodeCopyBufferToTextureLocked(
                        ctx, /*preload=*/false, sStaging, sOff, static_cast<NSUInteger>(sBpr), sImgStride,
                        MTLSizeMake(width, effH, depth), dstTex, slice, mip_level,
                        MTLOriginMake(x, effY, z), MTLBlitOptionStencilFromDepthStencil,
                        /*srcIsImmutableStaging=*/true)) {
                    return RBX_METAL_ERR_INTERNAL;
                }
            }
            uint64_t boundSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
            if (usedPreloadDs) {
                it->second.lastUsedCmdSeq = std::max(it->second.lastUsedCmdSeq, boundSeq);
                it->second.lastPreloadTag = ctx->pendingPreloadTag;
                ctx->m4PendingPreloadTexSubres.push_back(
                    rbx_metal::PendingPreloadTexSubres{preloadRootKey, absPreloadLevel, absPreloadSlice, preloadUploadKind});
                rbx_metal::MarkTextureGpuWrittenLocked(ctx, texture, boundSeq);
            } else {
                it->second.lastActiveCmdTag = ctx->activeCmdTag;
                it->second.lastUsedCmdSeq = boundSeq;
                rbx_metal::MarkTextureGpuWrittenLocked(ctx, texture, boundSeq);
                rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, dstTex);
            }
            return RBX_METAL_OK;
        }

        uint64_t numBlocksX = (static_cast<uint64_t>(width) + blockW - 1ull) / blockW;
        uint64_t numRows = (static_cast<uint64_t>(effH) + blockH - 1ull) / blockH;
        uint64_t minRowBytes = numBlocksX * blockBytes;
        uint64_t rowAlign = std::max<uint64_t>(blockBytes, 1ull);
        uint64_t effBpr = is1D ? 0ull : AlignUpU64(std::max<uint64_t>(bytes_per_row, minRowBytes), rowAlign);
        uint64_t effBpi = 0ull;
        uint64_t requiredBytes = 0ull;
        if (is1D) {
            requiredBytes = minRowBytes;
        } else if (dstType == MTLTextureType3D || depth > 1u) {
            uint64_t minImgBytes = effBpr * numRows;
            uint64_t candImgBytes = std::max<uint64_t>(minImgBytes, bytes_per_image);
            effBpi = AlignUpU64(candImgBytes, rowAlign);
            requiredBytes = effBpi * depth;
        } else {
            requiredBytes = effBpr * numRows;
        }
        uint64_t maxBufLen = rbx_metal::DeviceMaxBufferLengthLocked(ctx);
        if (requiredBytes == 0ull || requiredBytes > maxBufLen || effBpr > 32767ull * blockBytes) {
            return RBX_METAL_ERR_OOM;
        }

        id<MTLBuffer> staging = nil;
        __unsafe_unretained id<MTLBuffer> stagingRingTmp = nil;
        uint64_t stagingOff = 0ull;
        if (requiredBytes <= rbx_metal::kUploadRingMaxSuballocBytes &&
            rbx_metal::AllocateUploadSpaceLocked(ctx, requiredBytes, std::max<uint64_t>(rowAlign, 16ull), &stagingRingTmp, &stagingOff) &&
            stagingRingTmp) {
            staging = stagingRingTmp;
            // Allocated inside persistent write-combined upload ring.
        } else {
            staging = [ctx->device newBufferWithLength:static_cast<NSUInteger>(requiredBytes)
                                               options:MTLResourceStorageModeShared];
            stagingOff = 0ull;
            if (!staging) return RBX_METAL_ERR_OOM;
            rbx_metal::TrackTransientResidencyLocked(ctx, staging, requiredBytes);
        }
        uint8_t *dstBase = (staging == ctx->uploadRingActive && ctx->uploadRingActivePtr)
            ? ctx->uploadRingActivePtr
            : static_cast<uint8_t *>([staging contents]);
        uint8_t *dstPtr = dstBase + stagingOff;

        if (is1D || (effBpr == bytes_per_row && (effBpi == 0ull || effBpi == bytes_per_image))) {
            uint64_t copyLen = std::min<uint64_t>(pixel_bytes, requiredBytes);
            std::memcpy(dstPtr, pixels, static_cast<size_t>(copyLen));
            if (copyLen < requiredBytes) {
                std::memset(dstPtr + copyLen, 0, static_cast<size_t>(requiredBytes - copyLen));
            }
        } else {
            const uint8_t *srcPtr = static_cast<const uint8_t *>(pixels);
            uint64_t srcRowBytes = bytes_per_row;
            uint64_t srcSliceStride = bytes_per_image > 0u ? static_cast<uint64_t>(bytes_per_image) : (srcRowBytes * numRows);
            uint64_t copyPerRow = std::min<uint64_t>(srcRowBytes, effBpr);
            uint64_t dstSliceStride = (effBpi > 0ull) ? effBpi : (effBpr * numRows);
            uint64_t dstRowsBytes = effBpr * numRows;
            for (uint32_t d = 0u; d < depth; ++d) {
                uint64_t srcSliceOff = static_cast<uint64_t>(d) * srcSliceStride;
                uint64_t dstSliceOff = static_cast<uint64_t>(d) * dstSliceStride;
                if (srcSliceOff >= pixel_bytes) {
                    if (dstSliceOff < requiredBytes) {
                        std::memset(dstPtr + dstSliceOff, 0, static_cast<size_t>(requiredBytes - dstSliceOff));
                    }
                    break;
                }
                bool hitEofInSlice = false;
                for (uint64_t r = 0ull; r < numRows; ++r) {
                    uint64_t srcOff = srcSliceOff + r * srcRowBytes;
                    uint64_t dstRowOff = dstSliceOff + r * effBpr;
                    if (srcOff >= pixel_bytes) {
                        uint64_t sliceEnd = std::min<uint64_t>(dstSliceOff + dstSliceStride, requiredBytes);
                        if (dstRowOff < sliceEnd) {
                            std::memset(dstPtr + dstRowOff, 0, static_cast<size_t>(sliceEnd - dstRowOff));
                        }
                        hitEofInSlice = true;
                        break;
                    }
                    uint64_t avail = std::min<uint64_t>(copyPerRow, pixel_bytes - srcOff);
                    std::memcpy(dstPtr + dstRowOff, srcPtr + srcOff, static_cast<size_t>(avail));
                    if (avail < effBpr) {
                        std::memset(dstPtr + dstRowOff + avail, 0, static_cast<size_t>(effBpr - avail));
                    }
                }
                if (!hitEofInSlice && dstRowsBytes < dstSliceStride) {
                    std::memset(dstPtr + dstSliceOff + dstRowsBytes, 0, static_cast<size_t>(dstSliceStride - dstRowsBytes));
                }
            }
        }

        bool dstTexInBindless = (it->second.inBindlessArray != 0u || it->second.bindlessRefCount > 0u);
        if (!dstTexInBindless && it->second.parentTexHandle != 0u) {
            auto pit = ctx->textures.find(it->second.parentTexHandle);
            if (pit != ctx->textures.end() &&
                (pit->second.inBindlessArray != 0u || pit->second.bindlessRefCount > 0u)) {
                dstTexInBindless = true;
            }
        }
        if (isEmulatedBc) {
            uint64_t srcSliceStride = (effBpi > 0ull) ? effBpi : (effBpr * numRows);
            bool usedPreloadBc = canPreload && EncodeTranscodeBcBufferToTextureLocked(
                ctx,
                staging,
                stagingOff,
                effBpr,
                srcSliceStride,
                it->second.pixelFormat,
                dstTex,
                slice,
                mip_level,
                x,
                effY,
                z,
                width,
                effH,
                depth,
                /*srcIsImmutableStaging=*/true,
                /*preload=*/true,
                dstTexInBindless);
            if (!usedPreloadBc) {
                if (canPreload && !flushSameTexPreloadIfNeeded()) {
                    return RBX_METAL_ERR_INVALID_ARG;
                }
                if (!EncodeTranscodeBcBufferToTextureLocked(
                        ctx,
                        staging,
                        stagingOff,
                        effBpr,
                        srcSliceStride,
                        it->second.pixelFormat,
                        dstTex,
                        slice,
                        mip_level,
                        x,
                        effY,
                        z,
                        width,
                        effH,
                        depth,
                        /*srcIsImmutableStaging=*/true,
                        /*preload=*/false,
                        dstTexInBindless)) {
                    return RBX_METAL_ERR_INTERNAL;
                }
            }
            uint64_t boundSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
            if (usedPreloadBc) {
                it->second.lastUsedCmdSeq = std::max(it->second.lastUsedCmdSeq, boundSeq);
                it->second.lastPreloadTag = ctx->pendingPreloadTag;
                ctx->m4PendingPreloadTexSubres.push_back(
                    rbx_metal::PendingPreloadTexSubres{preloadRootKey, absPreloadLevel, absPreloadSlice, preloadUploadKind});
                rbx_metal::MarkTextureGpuWrittenLocked(ctx, texture, boundSeq);
            } else {
                it->second.lastActiveCmdTag = ctx->activeCmdTag;
                it->second.lastUsedCmdSeq = boundSeq;
                rbx_metal::MarkTextureGpuWrittenLocked(ctx, texture, boundSeq);
                rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, dstTex);
            }
            return RBX_METAL_OK;
        }

        NSUInteger bpr = static_cast<NSUInteger>(effBpr);
        NSUInteger imgStride = (dstType == MTLTextureType3D || depth > 1u) ? static_cast<NSUInteger>(effBpi) : 0u;
        MTLBlitOption blitOpts = MTLBlitOptionNone;
        if (mtlFmt == MTLPixelFormatDepth32Float_Stencil8
#if TARGET_OS_OSX
            || mtlFmt == MTLPixelFormatDepth24Unorm_Stencil8
#endif
        ) {
            blitOpts = MTLBlitOptionDepthFromDepthStencil;
        } else if (mtlFmt == MTLPixelFormatX32_Stencil8) {
            blitOpts = MTLBlitOptionStencilFromDepthStencil;
        }
        bool usedPreload = false;
        if (canPreload) {
            usedPreload = rbx_metal::EncodeCopyBufferToTextureLocked(
                ctx, /*preload=*/true, staging, stagingOff, bpr, imgStride,
                MTLSizeMake(width, effH, depth), dstTex, slice, mip_level,
                MTLOriginMake(x, effY, z), blitOpts,
                /*srcIsImmutableStaging=*/true,
                /*srcByteSizeOverride=*/0ull,
                dstTexInBindless);
        }
        if (!usedPreload) {
            if (canPreload && !flushSameTexPreloadIfNeeded()) {
                return RBX_METAL_ERR_INVALID_ARG;
            }
            if (!rbx_metal::EncodeCopyBufferToTextureLocked(
                    ctx, /*preload=*/false, staging, stagingOff, bpr, imgStride,
                    MTLSizeMake(width, effH, depth), dstTex, slice, mip_level,
                    MTLOriginMake(x, effY, z), blitOpts,
                    /*srcIsImmutableStaging=*/true,
                    /*srcByteSizeOverride=*/0ull,
                    dstTexInBindless,
                    texture)) {
                return RBX_METAL_ERR_INTERNAL;
            }
        }
        uint64_t boundSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
        if (usedPreload) {
            it->second.lastUsedCmdSeq = std::max(it->second.lastUsedCmdSeq, boundSeq);
            it->second.lastPreloadTag = ctx->pendingPreloadTag;
            ctx->m4PendingPreloadTexSubres.push_back(
                rbx_metal::PendingPreloadTexSubres{preloadRootKey, absPreloadLevel, absPreloadSlice, preloadUploadKind});
            rbx_metal::MarkTextureGpuWrittenLocked(ctx, texture, boundSeq);
        } else {
            it->second.lastActiveCmdTag = ctx->activeCmdTag;
            it->second.lastUsedCmdSeq = boundSeq;
            rbx_metal::MarkTextureGpuWrittenLocked(ctx, texture, boundSeq);
            rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, dstTex);
        }
        rbx_metal::TouchAliasSourceBufferLocked(ctx, it->second, boundSeq, /*isWrite=*/true, /*usedPreload=*/usedPreload);
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_texture_upload_2d(
    rbx_metal_device_t device,
    rbx_metal_texture_t texture,
    uint32_t mip_level,
    uint32_t slice,
    uint32_t x,
    uint32_t y,
    uint32_t width,
    uint32_t height,
    uint32_t bytes_per_row,
    const void *pixels,
    uint64_t pixel_bytes) {
    return rbx_metal_texture_upload_region(
        device, texture, mip_level, slice, x, y, 0, width, height, 1,
        bytes_per_row, static_cast<uint32_t>(std::min<uint64_t>(pixel_bytes, UINT32_MAX)),
        pixels, pixel_bytes);
}

rbx_metal_status_t rbx_metal_texture_readback_2d(
    rbx_metal_device_t device,
    rbx_metal_texture_t texture,
    uint32_t mip_level,
    uint32_t slice,
    uint32_t width,
    uint32_t height,
    uint32_t bytes_per_row,
    void *dst_pixels,
    uint64_t dst_bytes) {
    if (!dst_pixels || dst_bytes == 0 || width == 0 || height == 0 || bytes_per_row == 0) {
        return RBX_METAL_ERR_INVALID_ARG;
    }
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    @autoreleasepool {
        std::unique_lock<std::mutex> lock(ctx->mutex);
        auto it = ctx->textures.find(texture);
        if (it == ctx->textures.end() || !it->second.texture) return RBX_METAL_ERR_INVALID_ARG;
        if (rbx_metal::HasPendingPreloadLocked(ctx)) {
            bool needsPreloadFlush = (it->second.lastPreloadTag == ctx->pendingPreloadTag);
            if (!needsPreloadFlush && it->second.sourceBufferHandle != 0u) {
                auto sbit = ctx->buffers.find(it->second.sourceBufferHandle);
                if (sbit != ctx->buffers.end() && sbit->second.lastPreloadTag == ctx->pendingPreloadTag) {
                    needsPreloadFlush = true;
                }
            }
            if (needsPreloadFlush) {
                rbx_metal::FlushPendingPreloadLocked(ctx, false);
                it = ctx->textures.find(texture);
                if (it == ctx->textures.end() || !it->second.texture) return RBX_METAL_ERR_INVALID_ARG;
            }
        }
        if (it->second.effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }
        id<MTLTexture> srcTex = it->second.texture;
        MTLTextureType srcType = [srcTex textureType];
        if (srcType == MTLTextureTypeTextureBuffer ||
            mip_level >= [srcTex mipmapLevelCount]) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }
        NSUInteger maxSlices = (srcType == MTLTextureType3D)
            ? std::max<NSUInteger>(1u, [srcTex depth] >> mip_level)
            : MaxSlicesForTexture(srcTex);
        if (slice >= maxSlices) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }
        uint32_t blockW = 1u, blockH = 1u, blockBytes = 0u;
        if (!rbx_metal::GetBackingPixelFormatBlockLayout(ctx, it->second.pixelFormat, blockW, blockH, blockBytes) || blockBytes == 0u) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }
        NSUInteger mipW = std::max<NSUInteger>(1u, [srcTex width] >> mip_level);
        NSUInteger mipH = (srcType == MTLTextureType1D || srcType == MTLTextureType1DArray)
                              ? 1u
                              : std::max<NSUInteger>(1u, [srcTex height] >> mip_level);
        uint32_t effH = (srcType == MTLTextureType1D || srcType == MTLTextureType1DArray) ? 1u : height;
        if (width > mipW || effH > mipH) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        if (blockW > 1u || blockH > 1u) {
            if (((width % blockW) != 0u && width != mipW) || ((effH % blockH) != 0u && effH != mipH)) {
                return RBX_METAL_ERR_INVALID_ARG;
            }
        }

        bool backgrounded = ctx->asyncState && ctx->asyncState->backgrounded.load(std::memory_order_acquire);
        if (backgrounded) {
            return RBX_METAL_ERR_LAYER;
        }
        bool usedInActiveCmd = (it->second.lastActiveCmdTag == ctx->activeCmdTag) ||
                               (it->second.inBindlessArray != 0u && ctx->activeCmdHasBindlessTextures);
        if (!usedInActiveCmd && it->second.parentTexHandle != 0u) {
            auto pit = ctx->textures.find(it->second.parentTexHandle);
            if (pit != ctx->textures.end() &&
                (pit->second.lastActiveCmdTag == ctx->activeCmdTag ||
                 (pit->second.inBindlessArray != 0u && ctx->activeCmdHasBindlessTextures))) {
                usedInActiveCmd = true;
            }
        }
        if (!usedInActiveCmd) {
            id<MTLTexture> cur = srcTex;
            while (cur) {
                if (ctx->activeCmdTextures.find((__bridge const void *)cur) != ctx->activeCmdTextures.end()) {
                    usedInActiveCmd = true;
                    break;
                }
                cur = [cur parentTexture];
            }
        }
        bool needDedicatedCmd = rbx_metal::HasActiveCmdLocked(ctx) &&
                                !usedInActiveCmd &&
                                !backgrounded &&
                                rbx_metal::HasAnyQueueLocked(ctx);

        uint32_t effMip = mip_level;
        uint32_t effSlice = slice;
        bool doMsResolve = false;
        id<MTLTexture> msView = nil;
        id<MTLTexture> resolvedTex = nil;
        id<MTLRenderPipelineState> resolvePso = nil;
        id<MTLDepthStencilState> resolveDepthState = nil;
        bool isDepthMs = false;
        MTLPixelFormat resolveStencilFmt = MTLPixelFormatInvalid;
        if ([srcTex sampleCount] > 1u) {
            if (rbx_metal::IsIntegerPixelFormat(it->second.pixelFormat) ||
                (srcType != MTLTextureType2DMultisample && srcType != MTLTextureType2DMultisampleArray)) {
                return RBX_METAL_ERR_UNSUPPORTED;
            }
            msView = srcTex;
            if (srcType == MTLTextureType2DMultisampleArray) {
                @try {
                    msView = [srcTex newTextureViewWithPixelFormat:[srcTex pixelFormat]
                                                       textureType:MTLTextureType2DMultisample
                                                            levels:NSMakeRange(0, 1)
                                                            slices:NSMakeRange(slice, 1)
                                                           swizzle:[srcTex swizzle]];
                } @catch (NSException *) {
                    msView = nil;
                }
                if (!msView) return RBX_METAL_ERR_UNSUPPORTED;
                // Parent MSAA texture is already resident; keep the temporary view alive until GPU completion.
                rbx_metal::DeferObjectRetirementLocked(ctx, msView);
            }
            isDepthMs = rbx_metal::HasDepthAspect(it->second.pixelFormat);
            MTLPixelFormat resolveFmt = [srcTex pixelFormat];
            resolveStencilFmt =
                (isDepthMs && rbx_metal::HasStencilAspect(it->second.pixelFormat)) ? resolveFmt : MTLPixelFormatInvalid;
            resolvePso =
                rbx_metal::GetOrCreateBlitPipelineExLocked(ctx, isDepthMs ? 3u : 1u, resolveFmt, resolveStencilFmt, 1u);
            if (!resolvePso) return RBX_METAL_ERR_UNSUPPORTED;

            if (isDepthMs) {
                resolveDepthState = rbx_metal::GetOrCreateDepthStencilStateLocked(ctx, true, MTLCompareFunctionAlways);
                if (!resolveDepthState) return RBX_METAL_ERR_INTERNAL;
            }

            MTLTextureDescriptor *tmpDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:resolveFmt
                                                                                               width:mipW
                                                                                              height:mipH
                                                                                           mipmapped:NO];
            tmpDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            tmpDesc.storageMode = MTLStorageModePrivate;
            resolvedTex = [ctx->device newTextureWithDescriptor:tmpDesc];
            if (!resolvedTex) return RBX_METAL_ERR_OOM;
            rbx_metal::TrackTransientResidencyLocked(
                ctx, resolvedTex, static_cast<uint64_t>(mipW) * static_cast<uint64_t>(mipH) * 8ull);
            doMsResolve = true;
            srcType = MTLTextureType2D;
            effMip = 0u;
            effSlice = 0u;
        }

        bool is3D = (srcType == MTLTextureType3D);
        NSUInteger blitSlice = is3D ? 0u : effSlice;
        MTLOrigin blitOrigin = is3D ? MTLOriginMake(0, 0, effSlice) : MTLOriginMake(0, 0, 0);

        bool is1D = (srcType == MTLTextureType1D || srcType == MTLTextureType1DArray);
        MTLPixelFormat mtlFmt = doMsResolve ? [resolvedTex pixelFormat] : [srcTex pixelFormat];
        if (!is1D &&
            (it->second.pixelFormat == RBX_METAL_FMT_D24_UNORM_S8 ||
             it->second.pixelFormat == RBX_METAL_FMT_D32_FLOAT_S8) &&
            mtlFmt == MTLPixelFormatDepth32Float_Stencil8) {
            bool isD24 = (it->second.pixelFormat == RBX_METAL_FMT_D24_UNORM_S8);
            uint64_t dBpr = AlignUpU64(static_cast<uint64_t>(width) * 4ull, 4ull);
            uint64_t sBpr = AlignUpU64(static_cast<uint64_t>(width), 4ull);
            uint64_t dTotal = dBpr * effH;
            uint64_t sTotal = sBpr * effH;
            uint64_t maxBufLen = rbx_metal::DeviceMaxBufferLengthLocked(ctx);
            if (dTotal == 0ull || sTotal == 0ull || dTotal > maxBufLen || sTotal > maxBufLen) {
                return RBX_METAL_ERR_OOM;
            }
            id<MTLBuffer> dStaging = nil;
            id<MTLBuffer> sStaging = nil;
            uint64_t dOff = 0ull;
            uint64_t sOff = 0ull;
            bool ownedPersistent = false;
            uint64_t dAligned = AlignUpU64(dTotal, 16ull);
            uint64_t combinedTotal = (dAligned <= UINT64_MAX - sTotal) ? (dAligned + sTotal) : UINT64_MAX;
            if (combinedTotal <= rbx_metal::kMaxReadbackStagingBytes) {
                id<MTLBuffer> dsStaging = AcquireReadbackStagingLocked(ctx, combinedTotal, &ownedPersistent);
                if (!dsStaging) return RBX_METAL_ERR_OOM;
                dStaging = dsStaging;
                sStaging = dsStaging;
                dOff = 0ull;
                sOff = dAligned;
            } else {
                dStaging = [ctx->device newBufferWithLength:static_cast<NSUInteger>(dTotal)
                                                   options:MTLResourceStorageModeShared];
                sStaging = [ctx->device newBufferWithLength:static_cast<NSUInteger>(sTotal)
                                                   options:MTLResourceStorageModeShared];
                if (!dStaging || !sStaging) return RBX_METAL_ERR_OOM;
                rbx_metal::TrackTransientResidencyLocked(ctx, dStaging, dTotal);
                rbx_metal::TrackTransientResidencyLocked(ctx, sStaging, sTotal);
            }
            ReadbackStagingGuard stagingGuard{lock, ctx, ownedPersistent};

            NSUInteger dBpi = is3D ? static_cast<NSUInteger>(dTotal) : 0u;
            NSUInteger sBpi = is3D ? static_cast<NSUInteger>(sTotal) : 0u;
            rbx_metal_status_t cst = rbx_metal::EncodeTextureReadback2DUnlocked(
                lock, ctx, needDedicatedCmd, doMsResolve,
                msView, resolvedTex, resolvePso, resolveDepthState, isDepthMs, resolveStencilFmt,
                mipW, mipH, srcTex, blitSlice, effMip, blitOrigin, width, effH,
                /*splitDepthStencil=*/true, dStaging, dBpr, dBpi, sStaging, sBpr, sBpi,
                nil, 0, 0, MTLBlitOptionNone, dOff, sOff, 0ull);
            if (cst != RBX_METAL_OK) {
                stagingGuard.retireOnError = true;
                return cst;
            }

            const uint8_t *dSrc = static_cast<const uint8_t *>([dStaging contents]) + dOff;
            const uint8_t *sSrc = static_cast<const uint8_t *>([sStaging contents]) + sOff;
            uint8_t *dstPtr = static_cast<uint8_t *>(dst_pixels);
            uint64_t dstTexelBytes = isD24 ? 4ull : 8ull;
            for (uint32_t r = 0u; r < effH; ++r) {
                uint64_t dstRowOff = static_cast<uint64_t>(r) * bytes_per_row;
                if (dstRowOff >= dst_bytes) break;
                const float *dRow = reinterpret_cast<const float *>(dSrc + static_cast<uint64_t>(r) * dBpr);
                const uint8_t *sRow = sSrc + static_cast<uint64_t>(r) * sBpr;
                for (uint32_t c = 0u; c < width; ++c) {
                    uint64_t outOff = dstRowOff + static_cast<uint64_t>(c) * dstTexelBytes;
                    if (outOff + dstTexelBytes > dst_bytes) break;
                    if (isD24) {
                        float cl = std::clamp(dRow[c], 0.0f, 1.0f);
                        uint32_t d24 = static_cast<uint32_t>(cl * 16777215.0f + 0.5f) & 0x00FFFFFFu;
                        uint32_t w = d24 | (static_cast<uint32_t>(sRow[c]) << 24);
                        std::memcpy(dstPtr + outOff, &w, sizeof(uint32_t));
                    } else {
                        float df = dRow[c];
                        uint32_t sw = static_cast<uint32_t>(sRow[c]);
                        std::memcpy(dstPtr + outOff, &df, sizeof(float));
                        std::memcpy(dstPtr + outOff + 4ull, &sw, sizeof(uint32_t));
                    }
                }
            }
            return RBX_METAL_OK;
        }

        uint64_t numBlocksX = (static_cast<uint64_t>(width) + blockW - 1ull) / blockW;
        uint64_t numRows = (static_cast<uint64_t>(effH) + blockH - 1ull) / blockH;
        uint64_t minRowBytes = numBlocksX * blockBytes;
        uint64_t rowAlign = std::max<uint64_t>(blockBytes, 1ull);
        uint64_t effBpr = is1D ? 0ull : AlignUpU64(std::max<uint64_t>(bytes_per_row, minRowBytes), rowAlign);
        uint64_t requiredBytes = is1D ? minRowBytes : (effBpr * numRows);
        uint64_t maxBufLen = rbx_metal::DeviceMaxBufferLengthLocked(ctx);
        if (requiredBytes == 0ull || requiredBytes > maxBufLen || effBpr > 32767ull * blockBytes) {
            return RBX_METAL_ERR_OOM;
        }

        bool ownedPersistent = false;
        id<MTLBuffer> staging = AcquireReadbackStagingLocked(ctx, requiredBytes, &ownedPersistent);
        if (!staging) return RBX_METAL_ERR_OOM;
        ReadbackStagingGuard stagingGuard{lock, ctx, ownedPersistent};

        NSUInteger bpr = static_cast<NSUInteger>(effBpr);
        NSUInteger bpi = is3D ? static_cast<NSUInteger>(requiredBytes) : 0u;
        MTLBlitOption blitOpts = MTLBlitOptionNone;
        if (mtlFmt == MTLPixelFormatDepth32Float_Stencil8
#if TARGET_OS_OSX
            || mtlFmt == MTLPixelFormatDepth24Unorm_Stencil8
#endif
        ) {
            blitOpts = MTLBlitOptionDepthFromDepthStencil;
        } else if (mtlFmt == MTLPixelFormatX32_Stencil8) {
            blitOpts = MTLBlitOptionStencilFromDepthStencil;
        }
        rbx_metal_status_t cst = rbx_metal::EncodeTextureReadback2DUnlocked(
            lock, ctx, needDedicatedCmd, doMsResolve,
            msView, resolvedTex, resolvePso, resolveDepthState, isDepthMs, resolveStencilFmt,
            mipW, mipH, srcTex, blitSlice, effMip, blitOrigin, width, effH,
            /*splitDepthStencil=*/false, nil, 0ull, 0, nil, 0ull, 0,
            staging, bpr, bpi, blitOpts, 0ull, 0ull, 0ull);
        if (cst != RBX_METAL_OK) {
            stagingGuard.retireOnError = true;
            return cst;
        }

        const uint8_t *srcPtr = static_cast<const uint8_t *>([staging contents]);
        if (is1D || effBpr == bytes_per_row) {
            uint64_t copyLen = std::min<uint64_t>(dst_bytes, requiredBytes);
            std::memcpy(dst_pixels, srcPtr, static_cast<size_t>(copyLen));
        } else {
            uint8_t *dstPtr = static_cast<uint8_t *>(dst_pixels);
            uint64_t copyPerRow = std::min<uint64_t>(bytes_per_row, minRowBytes);
            for (uint64_t r = 0ull; r < numRows; ++r) {
                uint64_t dstOff = r * bytes_per_row;
                if (dstOff >= dst_bytes) break;
                uint64_t avail = std::min<uint64_t>(copyPerRow, dst_bytes - dstOff);
                std::memcpy(dstPtr + dstOff, srcPtr + r * effBpr, static_cast<size_t>(avail));
            }
        }
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_texture_copy(
    rbx_metal_device_t device,
    rbx_metal_texture_t src,
    uint32_t src_slice,
    uint32_t src_level,
    uint32_t src_x,
    uint32_t src_y,
    uint32_t src_z,
    rbx_metal_texture_t dst,
    uint32_t dst_slice,
    uint32_t dst_level,
    uint32_t dst_x,
    uint32_t dst_y,
    uint32_t dst_z,
    uint32_t width,
    uint32_t height,
    uint32_t depth) {
    if (width == 0 || height == 0 || depth == 0) return RBX_METAL_ERR_INVALID_ARG;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    @autoreleasepool {
        std::unique_lock<std::mutex> lock(ctx->mutex);
        auto sit = ctx->textures.find(src);
        auto dit = ctx->textures.find(dst);
        if (sit == ctx->textures.end() || dit == ctx->textures.end() ||
            !sit->second.texture || !dit->second.texture) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        if (rbx_metal::IsEmulatedBcFormat(ctx, dit->second.pixelFormat) &&
            ctx->bcTranscode &&
            !ctx->bcTranscode->finished.load(std::memory_order_acquire)) {
            std::shared_ptr<rbx_metal::BcTranscodeState> bcState = ctx->bcTranscode;
            id<MTLDevice> warmDev = ctx->device;
            lock.unlock();
            rbx_metal::EnsureBcTranscodePipelines(bcState, warmDev);
            lock.lock();
            sit = ctx->textures.find(src);
            dit = ctx->textures.find(dst);
            if (sit == ctx->textures.end() || dit == ctx->textures.end() ||
                !sit->second.texture || !dit->second.texture) {
                return RBX_METAL_ERR_INVALID_ARG;
            }
        }
        if (rbx_metal::HasPendingPreloadLocked(ctx) &&
            (sit->second.lastPreloadTag == ctx->pendingPreloadTag ||
             dit->second.lastPreloadTag == ctx->pendingPreloadTag)) {
            rbx_metal::FlushPendingPreloadLocked(ctx, false);
            sit = ctx->textures.find(src);
            dit = ctx->textures.find(dst);
            if (sit == ctx->textures.end() || dit == ctx->textures.end() ||
                !sit->second.texture || !dit->second.texture) {
                return RBX_METAL_ERR_INVALID_ARG;
            }
        }
        id<MTLTexture> sTex = sit->second.texture;
        id<MTLTexture> dTex = dit->second.texture;
        if ([sTex storageMode] == MTLStorageModeMemoryless ||
            [dTex storageMode] == MTLStorageModeMemoryless ||
            [sTex textureType] == MTLTextureTypeTextureBuffer ||
            [dTex textureType] == MTLTextureTypeTextureBuffer) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }
        if (src_level >= [sTex mipmapLevelCount] || dst_level >= [dTex mipmapLevelCount] ||
            src_slice >= MaxSlicesForTexture(sTex) || dst_slice >= MaxSlicesForTexture(dTex) ||
            [sTex sampleCount] != [dTex sampleCount]) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        MTLTextureType sType = [sTex textureType];
        MTLTextureType dType = [dTex textureType];
        bool sIs1D = (sType == MTLTextureType1D || sType == MTLTextureType1DArray);
        bool dIs1D = (dType == MTLTextureType1D || dType == MTLTextureType1DArray);
        if (sIs1D != dIs1D) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }
        bool sDepth = rbx_metal::IsDepthOrStencilPixelFormat(sit->second.pixelFormat);
        bool dDepth = rbx_metal::IsDepthOrStencilPixelFormat(dit->second.pixelFormat);
        bool sComp = rbx_metal::IsCompressedPixelFormat(sit->second.pixelFormat);
        bool dComp = rbx_metal::IsCompressedPixelFormat(dit->second.pixelFormat);
        bool sEmuBc = rbx_metal::IsEmulatedBcFormat(ctx, sit->second.pixelFormat);
        bool dEmuBc = rbx_metal::IsEmulatedBcFormat(ctx, dit->second.pixelFormat);
        if (sDepth != dDepth) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }
        uint32_t sBW = 1u, sBH = 1u, sBB = 0u;
        uint32_t dBW = 1u, dBH = 1u, dBB = 0u;
        uint32_t sBackBW = 1u, sBackBH = 1u, sBackBB = 0u;
        uint32_t dBackBW = 1u, dBackBH = 1u, dBackBB = 0u;
        if (!rbx_metal::GetPixelFormatBlockLayout(sit->second.pixelFormat, sBW, sBH, sBB) ||
            !rbx_metal::GetPixelFormatBlockLayout(dit->second.pixelFormat, dBW, dBH, dBB) ||
            !rbx_metal::GetBackingPixelFormatBlockLayout(ctx, sit->second.pixelFormat, sBackBW, sBackBH, sBackBB) ||
            !rbx_metal::GetBackingPixelFormatBlockLayout(ctx, dit->second.pixelFormat, dBackBW, dBackBH, dBackBB) ||
            sBB == 0u || dBB == 0u || sBackBB == 0u || dBackBB == 0u) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }
        NSUInteger sW = std::max<NSUInteger>(1u, [sTex width] >> src_level);
        NSUInteger sH = sIs1D ? 1u : std::max<NSUInteger>(1u, [sTex height] >> src_level);
        NSUInteger sD = (sType == MTLTextureType3D) ? std::max<NSUInteger>(1u, [sTex depth] >> src_level) : 1u;
        NSUInteger dW = std::max<NSUInteger>(1u, [dTex width] >> dst_level);
        NSUInteger dH = dIs1D ? 1u : std::max<NSUInteger>(1u, [dTex height] >> dst_level);
        NSUInteger dD = (dType == MTLTextureType3D) ? std::max<NSUInteger>(1u, [dTex depth] >> dst_level) : 1u;

        auto isSrgbPair = [](MTLPixelFormat a, MTLPixelFormat b) -> bool {
            if (a == b) return true;
            auto canon = [](MTLPixelFormat f) -> MTLPixelFormat {
                switch (f) {
                    case MTLPixelFormatRGBA8Unorm_sRGB: return MTLPixelFormatRGBA8Unorm;
                    case MTLPixelFormatBGRA8Unorm_sRGB: return MTLPixelFormatBGRA8Unorm;
                    case MTLPixelFormatETC2_RGB8_sRGB:  return MTLPixelFormatETC2_RGB8;
                    case MTLPixelFormatETC2_RGB8A1_sRGB: return MTLPixelFormatETC2_RGB8A1;
                    case MTLPixelFormatEAC_RGBA8_sRGB:  return MTLPixelFormatEAC_RGBA8;
                    case MTLPixelFormatASTC_4x4_sRGB:   return MTLPixelFormatASTC_4x4_LDR;
                    case MTLPixelFormatASTC_5x4_sRGB:   return MTLPixelFormatASTC_5x4_LDR;
                    case MTLPixelFormatASTC_5x5_sRGB:   return MTLPixelFormatASTC_5x5_LDR;
                    case MTLPixelFormatASTC_6x5_sRGB:   return MTLPixelFormatASTC_6x5_LDR;
                    case MTLPixelFormatASTC_6x6_sRGB:   return MTLPixelFormatASTC_6x6_LDR;
                    case MTLPixelFormatASTC_8x5_sRGB:   return MTLPixelFormatASTC_8x5_LDR;
                    case MTLPixelFormatASTC_8x6_sRGB:   return MTLPixelFormatASTC_8x6_LDR;
                    case MTLPixelFormatASTC_8x8_sRGB:   return MTLPixelFormatASTC_8x8_LDR;
                    case MTLPixelFormatASTC_10x5_sRGB:  return MTLPixelFormatASTC_10x5_LDR;
                    case MTLPixelFormatASTC_10x6_sRGB:  return MTLPixelFormatASTC_10x6_LDR;
                    case MTLPixelFormatASTC_10x8_sRGB:  return MTLPixelFormatASTC_10x8_LDR;
                    case MTLPixelFormatASTC_10x10_sRGB: return MTLPixelFormatASTC_10x10_LDR;
                    case MTLPixelFormatASTC_12x10_sRGB: return MTLPixelFormatASTC_12x10_LDR;
                    case MTLPixelFormatASTC_12x12_sRGB: return MTLPixelFormatASTC_12x12_LDR;
#if TARGET_OS_OSX
                    case MTLPixelFormatBC1_RGBA_sRGB:   return MTLPixelFormatBC1_RGBA;
                    case MTLPixelFormatBC2_RGBA_sRGB:   return MTLPixelFormatBC2_RGBA;
                    case MTLPixelFormatBC3_RGBA_sRGB:   return MTLPixelFormatBC3_RGBA;
                    case MTLPixelFormatBC7_RGBAUnorm_sRGB: return MTLPixelFormatBC7_RGBAUnorm;
#endif
                    default: return f;
                }
            };
            return canon(a) == canon(b);
        };

        if (sComp != dComp || (([sTex pixelFormat] != [dTex pixelFormat]) && !isSrgbPair([sTex pixelFormat], [dTex pixelFormat]))) {
            if (sDepth || sBB != dBB || [sTex sampleCount] != 1u || [dTex sampleCount] != 1u || sIs1D) {
                return RBX_METAL_ERR_UNSUPPORTED;
            }
            if (sComp && dComp && (sBW != dBW || sBH != dBH)) {
                return RBX_METAL_ERR_UNSUPPORTED;
            }
            if (static_cast<NSUInteger>(src_x) + width > sW ||
                static_cast<NSUInteger>(src_y) + height > sH ||
                static_cast<NSUInteger>(src_z) + depth > sD) {
                return RBX_METAL_ERR_INVALID_ARG;
            }
            if (sComp && ((src_x % sBW) != 0u || (src_y % sBH) != 0u ||
                          ((width % sBW) != 0u && static_cast<NSUInteger>(src_x) + width != sW) ||
                          ((height % sBH) != 0u && static_cast<NSUInteger>(src_y) + height != sH))) {
                return RBX_METAL_ERR_INVALID_ARG;
            }
            if (!sComp && !dComp) {
                if (static_cast<NSUInteger>(dst_x) + width > dW ||
                    static_cast<NSUInteger>(dst_y) + height > dH ||
                    static_cast<NSUInteger>(dst_z) + depth > dD) {
                    return RBX_METAL_ERR_INVALID_ARG;
                }
                uint64_t tmpBpr = AlignUpU64(static_cast<uint64_t>(width) * sBB, sBB);
                uint64_t tmpBpi = tmpBpr * height;
                uint64_t tmpBytes = tmpBpi * depth;
                if (tmpBytes == 0ull || tmpBytes > rbx_metal::DeviceMaxBufferLengthLocked(ctx)) {
                    return RBX_METAL_ERR_OOM;
                }
                id<MTLBuffer> tmp = nil;
                uint64_t tmpOff = 0ull;
                if (!AllocateTempPrivateScratchLocked(ctx, tmpBytes, 256ull, &tmp, &tmpOff) || !tmp) {
                    return RBX_METAL_ERR_OOM;
                }
                NSUInteger bpiArg = (depth > 1u || sType == MTLTextureType3D || dType == MTLTextureType3D)
                    ? static_cast<NSUInteger>(tmpBpi)
                    : 0u;
                if (!rbx_metal::EncodeCopyTextureToBufferLocked(
                        ctx, sTex, src_slice, src_level, MTLOriginMake(src_x, src_y, src_z),
                        MTLSizeMake(width, height, depth), tmp, tmpOff,
                        static_cast<NSUInteger>(tmpBpr), bpiArg, MTLBlitOptionNone) ||
                    !rbx_metal::EncodeCopyBufferToTextureLocked(
                        ctx, /*preload=*/false, tmp, tmpOff,
                        static_cast<NSUInteger>(tmpBpr), bpiArg, MTLSizeMake(width, height, depth),
                        dTex, dst_slice, dst_level, MTLOriginMake(dst_x, dst_y, dst_z), MTLBlitOptionNone,
                        /*srcIsImmutableStaging=*/false, /*srcByteSizeOverride=*/tmpBytes)) {
                    return RBX_METAL_ERR_INTERNAL;
                }
            } else {
                if (sEmuBc && !dComp && (sBackBW != sBW || sBackBB != sBB)) {
                    return RBX_METAL_ERR_UNSUPPORTED;
                }
                if (sComp && dComp && (sBackBW != dBackBW || sBackBH != dBackBH || sBackBB != dBackBB)) {
                    return RBX_METAL_ERR_UNSUPPORTED;
                }
                uint32_t blocksX = sComp ? ((width + sBW - 1u) / sBW) : width;
                uint32_t blocksY = sComp ? ((height + sBH - 1u) / sBH) : height;
                uint32_t dstW = (sComp && dComp)
                    ? width
                    : (sComp ? blocksX : std::min<uint32_t>(static_cast<uint32_t>(dW - std::min<NSUInteger>(dst_x, dW)), width * dBW));
                uint32_t dstH = (sComp && dComp)
                    ? height
                    : (sComp ? blocksY : std::min<uint32_t>(static_cast<uint32_t>(dH - std::min<NSUInteger>(dst_y, dH)), height * dBH));
                if (dstW == 0u || dstH == 0u ||
                    static_cast<NSUInteger>(dst_x) + dstW > dW ||
                    static_cast<NSUInteger>(dst_y) + dstH > dH ||
                    static_cast<NSUInteger>(dst_z) + depth > dD) {
                    return RBX_METAL_ERR_INVALID_ARG;
                }
                if (dComp && ((dst_x % dBW) != 0u || (dst_y % dBH) != 0u ||
                              ((dstW % dBW) != 0u && static_cast<NSUInteger>(dst_x) + dstW != dW) ||
                              ((dstH % dBH) != 0u && static_cast<NSUInteger>(dst_y) + dstH != dH))) {
                    return RBX_METAL_ERR_INVALID_ARG;
                }
                uint64_t tmpBpr = AlignUpU64(static_cast<uint64_t>(blocksX) * sBB, sBB);
                uint64_t tmpBpi = tmpBpr * blocksY;
                uint64_t tmpBytes = tmpBpi * depth;
                if (tmpBytes == 0ull || tmpBytes > rbx_metal::DeviceMaxBufferLengthLocked(ctx)) {
                    return RBX_METAL_ERR_OOM;
                }
                id<MTLBuffer> tmp = nil;
                uint64_t tmpOff = 0ull;
                if (!AllocateTempPrivateScratchLocked(ctx, tmpBytes, 256ull, &tmp, &tmpOff) || !tmp) {
                    return RBX_METAL_ERR_OOM;
                }
                NSUInteger bpiArg = (depth > 1u || sType == MTLTextureType3D || dType == MTLTextureType3D)
                    ? static_cast<NSUInteger>(tmpBpi)
                    : 0u;
                if (!rbx_metal::EncodeCopyTextureToBufferLocked(
                        ctx, sTex, src_slice, src_level, MTLOriginMake(src_x, src_y, src_z),
                        MTLSizeMake(width, height, depth), tmp, tmpOff,
                        static_cast<NSUInteger>(tmpBpr), bpiArg, MTLBlitOptionNone)) {
                    return RBX_METAL_ERR_INTERNAL;
                }
                if (!sComp && dEmuBc) {
                    if (!EncodeTranscodeBcBufferToTextureLocked(
                            ctx, tmp, tmpOff, tmpBpr, tmpBpi,
                            dit->second.pixelFormat, dTex,
                            dst_slice, dst_level, dst_x, dst_y, dst_z,
                            dstW, dstH, depth,
                            /*srcIsImmutableStaging=*/false)) {
                        return RBX_METAL_ERR_INTERNAL;
                    }
                } else if (!rbx_metal::EncodeCopyBufferToTextureLocked(
                        ctx, /*preload=*/false, tmp, tmpOff,
                        static_cast<NSUInteger>(tmpBpr), bpiArg, MTLSizeMake(dstW, dstH, depth),
                        dTex, dst_slice, dst_level, MTLOriginMake(dst_x, dst_y, dst_z), MTLBlitOptionNone,
                        /*srcIsImmutableStaging=*/false, /*srcByteSizeOverride=*/tmpBytes)) {
                    return RBX_METAL_ERR_INTERNAL;
                }
            }
            uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
            sit->second.lastActiveCmdTag = ctx->activeCmdTag;
            sit->second.lastUsedCmdSeq = nextSeq;
            dit->second.lastActiveCmdTag = ctx->activeCmdTag;
            dit->second.lastUsedCmdSeq = nextSeq;
            rbx_metal::MarkTextureGpuBoundLocked(ctx, src);
            rbx_metal::MarkTextureGpuWrittenLocked(ctx, dst, nextSeq);
            rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, sTex);
            rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, dTex);
            rbx_metal::TouchAliasSourceBufferLocked(ctx, sit->second, nextSeq, /*isWrite=*/false);
            rbx_metal::TouchAliasSourceBufferLocked(ctx, dit->second, nextSeq, /*isWrite=*/true);
            return RBX_METAL_OK;
        }

        if (sBackBW != dBackBW || sBackBH != dBackBH || sBackBB != dBackBB) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }
        if (static_cast<NSUInteger>(src_x) + width > sW ||
            static_cast<NSUInteger>(src_y) + height > sH ||
            static_cast<NSUInteger>(src_z) + depth > sD ||
            static_cast<NSUInteger>(dst_x) + width > dW ||
            static_cast<NSUInteger>(dst_y) + height > dH ||
            static_cast<NSUInteger>(dst_z) + depth > dD) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        if (sBackBW > 1u || sBackBH > 1u) {
            if ((src_x % sBackBW) != 0u || (src_y % sBackBH) != 0u ||
                (dst_x % sBackBW) != 0u || (dst_y % sBackBH) != 0u ||
                ((width % sBackBW) != 0u && static_cast<NSUInteger>(src_x) + width != sW && static_cast<NSUInteger>(dst_x) + width != dW) ||
                ((height % sBackBH) != 0u && static_cast<NSUInteger>(src_y) + height != sH && static_cast<NSUInteger>(dst_y) + height != dH)) {
                return RBX_METAL_ERR_INVALID_ARG;
            }
        }
        bool dstCopyInBindless = (dit->second.inBindlessArray != 0u || dit->second.bindlessRefCount > 0u);
        if (!dstCopyInBindless && dit->second.parentTexHandle != 0u) {
            auto pit = ctx->textures.find(dit->second.parentTexHandle);
            if (pit != ctx->textures.end() &&
                (pit->second.inBindlessArray != 0u || pit->second.bindlessRefCount > 0u)) {
                dstCopyInBindless = true;
            }
        }
        if (!rbx_metal::EncodeCopyTextureToTextureLocked(
                ctx, sTex, src_slice, src_level, MTLOriginMake(src_x, src_y, src_z),
                MTLSizeMake(width, height, depth), dTex, dst_slice, dst_level,
                MTLOriginMake(dst_x, dst_y, dst_z),
                dstCopyInBindless)) {
            return RBX_METAL_ERR_INTERNAL;
        }
        uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
        sit->second.lastActiveCmdTag = ctx->activeCmdTag;
        sit->second.lastUsedCmdSeq = nextSeq;
        dit->second.lastActiveCmdTag = ctx->activeCmdTag;
        dit->second.lastUsedCmdSeq = nextSeq;
        rbx_metal::MarkTextureGpuBoundLocked(ctx, src);
        rbx_metal::MarkTextureGpuWrittenLocked(ctx, dst, nextSeq);
        rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, sTex);
        rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, dTex);
        rbx_metal::TouchAliasSourceBufferLocked(ctx, sit->second, nextSeq, /*isWrite=*/false);
        rbx_metal::TouchAliasSourceBufferLocked(ctx, dit->second, nextSeq, /*isWrite=*/true);
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_texture_blit_scaled(
    rbx_metal_device_t device,
    rbx_metal_texture_t src,
    uint32_t src_slice,
    uint32_t src_level,
    float src_x0,
    float src_y0,
    float src_x1,
    float src_y1,
    rbx_metal_texture_t dst,
    uint32_t dst_slice,
    uint32_t dst_level,
    float dst_x0,
    float dst_y0,
    float dst_x1,
    float dst_y1,
    uint8_t linear_filter) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto sit = ctx->textures.find(src);
        auto dit = ctx->textures.find(dst);
        if (sit == ctx->textures.end() || dit == ctx->textures.end() ||
            !sit->second.texture || !dit->second.texture) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        if (rbx_metal::HasPendingPreloadLocked(ctx) &&
            (sit->second.lastPreloadTag == ctx->pendingPreloadTag ||
             dit->second.lastPreloadTag == ctx->pendingPreloadTag)) {
            rbx_metal::FlushPendingPreloadLocked(ctx, false);
            sit = ctx->textures.find(src);
            dit = ctx->textures.find(dst);
            if (sit == ctx->textures.end() || dit == ctx->textures.end() ||
                !sit->second.texture || !dit->second.texture) {
                return RBX_METAL_ERR_INVALID_ARG;
            }
        }
        id<MTLTexture> srcTex = sit->second.sampledTexture ? sit->second.sampledTexture : sit->second.texture;
        id<MTLTexture> dstTex = dit->second.texture;
        MTLTextureType sType = [srcTex textureType];
        MTLTextureType dType = [dstTex textureType];
        bool srcIsDepth = rbx_metal::HasDepthAspect(sit->second.pixelFormat);
        bool dstIsDepth = rbx_metal::HasDepthAspect(dit->second.pixelFormat);
        bool srcIsInt = rbx_metal::IsIntegerPixelFormat(sit->second.pixelFormat);
        bool dstIsInt = rbx_metal::IsIntegerPixelFormat(dit->second.pixelFormat);
        bool srcIsSint = rbx_metal::IsSignedIntegerPixelFormat(sit->second.pixelFormat);
        bool dstIsSint = rbx_metal::IsSignedIntegerPixelFormat(dit->second.pixelFormat);
        NSUInteger srcSamples = [srcTex sampleCount];
        if ([srcTex storageMode] == MTLStorageModeMemoryless ||
            [dstTex storageMode] == MTLStorageModeMemoryless ||
            sType == MTLTextureTypeTextureBuffer ||
            sType == MTLTextureType3D ||
            sType == MTLTextureType1D ||
            sType == MTLTextureType1DArray ||
            ([srcTex usage] & MTLTextureUsageShaderRead) == 0 ||
            dType == MTLTextureTypeTextureBuffer ||
            dType == MTLTextureType1D ||
            dType == MTLTextureType1DArray ||
            [dstTex sampleCount] > 1u ||
            ([dstTex usage] & MTLTextureUsageRenderTarget) == 0 ||
            srcIsDepth != dstIsDepth ||
            srcIsInt != dstIsInt ||
            (srcIsInt && (srcIsSint != dstIsSint || srcSamples > 1u)) ||
            (!srcIsDepth && !srcIsInt && (rbx_metal::IsDepthOrStencilPixelFormat(sit->second.pixelFormat) || rbx_metal::IsDepthOrStencilPixelFormat(dit->second.pixelFormat))) ||
            src_level >= [srcTex mipmapLevelCount] ||
            dst_level >= [dstTex mipmapLevelCount] ||
            src_slice >= MaxSlicesForTexture(srcTex)) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }
        NSUInteger maxDstSlices = (dType == MTLTextureType3D)
                                      ? std::max<NSUInteger>(1u, [dstTex depth] >> dst_level)
                                      : MaxSlicesForTexture(dstTex);
        if (dst_slice >= maxDstSlices) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }

        id<MTLTexture> transientBlitView = nil;
        if (sType == MTLTextureType2DMultisample) {
            if (src_level != 0u || src_slice != 0u) {
                return RBX_METAL_ERR_UNSUPPORTED;
            }
        } else if (sType == MTLTextureType2DMultisampleArray) {
            id<MTLTexture> viewTex = nil;
            @try {
                viewTex = [srcTex newTextureViewWithPixelFormat:[srcTex pixelFormat]
                                                   textureType:MTLTextureType2DMultisample
                                                        levels:NSMakeRange(0, 1)
                                                        slices:NSMakeRange(src_slice, 1)
                                                       swizzle:[srcTex swizzle]];
            } @catch (NSException *) {
                viewTex = nil;
            }
            if (!viewTex) return RBX_METAL_ERR_UNSUPPORTED;
            transientBlitView = viewTex;
            srcTex = viewTex;
        } else if (src_level != 0 || src_slice != 0 || sType != MTLTextureType2D) {
            id<MTLTexture> viewTex = nil;
            @try {
                viewTex = [srcTex newTextureViewWithPixelFormat:[srcTex pixelFormat]
                                                   textureType:MTLTextureType2D
                                                        levels:NSMakeRange(src_level, 1)
                                                        slices:NSMakeRange(src_slice, 1)
                                                       swizzle:[srcTex swizzle]];
            } @catch (NSException *) {
                viewTex = nil;
            }
            if (!viewTex) return RBX_METAL_ERR_UNSUPPORTED;
            transientBlitView = viewTex;
            srcTex = viewTex;
        }

        uint32_t kind = 0u;
        if (srcIsDepth) {
            kind = (srcSamples > 1u) ? 3u : 2u;
        } else if (srcSamples > 1u) {
            kind = 1u;
        } else if (srcIsInt) {
            kind = srcIsSint ? 5u : 4u;
        }
        MTLPixelFormat dstFmt = [dstTex pixelFormat];
        MTLPixelFormat dstStencilFmt =
            (srcIsDepth && rbx_metal::HasStencilAspect(dit->second.pixelFormat)) ? dstFmt : MTLPixelFormatInvalid;
        id<MTLRenderPipelineState> pso =
            rbx_metal::GetOrCreateBlitPipelineExLocked(ctx, kind, dstFmt, dstStencilFmt, 1u);
        if (!pso) return RBX_METAL_ERR_PIPELINE;

        id<MTLDepthStencilState> depthWriteState = nil;
        if (srcIsDepth) {
            depthWriteState = rbx_metal::GetOrCreateDepthStencilStateLocked(ctx, true, MTLCompareFunctionAlways);
            if (!depthWriteState) return RBX_METAL_ERR_INTERNAL;
        }

        NSUInteger dstW = std::max<NSUInteger>(1, [dstTex width] >> dst_level);
        NSUInteger dstH = std::max<NSUInteger>(1, [dstTex height] >> dst_level);
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        if (srcIsDepth) {
            rp.depthAttachment.texture = dstTex;
            rp.depthAttachment.level = dst_level;
            rp.depthAttachment.slice = (dType == MTLTextureType3D) ? 0 : dst_slice;
            rp.depthAttachment.loadAction = MTLLoadActionLoad;
            rp.depthAttachment.storeAction = MTLStoreActionStore;
            if (dstStencilFmt != MTLPixelFormatInvalid) {
                rp.stencilAttachment.texture = dstTex;
                rp.stencilAttachment.level = dst_level;
                rp.stencilAttachment.slice = (dType == MTLTextureType3D) ? 0 : dst_slice;
                rp.stencilAttachment.loadAction = MTLLoadActionLoad;
                rp.stencilAttachment.storeAction = MTLStoreActionStore;
            }
        } else {
            rp.colorAttachments[0].texture = dstTex;
            rp.colorAttachments[0].level = dst_level;
            if (dType == MTLTextureType3D) {
                rp.colorAttachments[0].slice = 0;
                rp.colorAttachments[0].depthPlane = dst_slice;
            } else {
                rp.colorAttachments[0].slice = dst_slice;
            }
            rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        }

        struct BlitUniforms {
            float srcRect[4];
            float dstRect[4];
            uint32_t flags[2];
        } uniforms{};

        auto finiteCoord = [](float v, float fallback) -> float {
            return std::isfinite(v) ? v : fallback;
        };
        float sx0 = finiteCoord(src_x0, 0.0f);
        float sy0 = finiteCoord(src_y0, 0.0f);
        float sx1 = finiteCoord(src_x1, 1.0f);
        float sy1 = finiteCoord(src_y1, 1.0f);
        float dx0 = finiteCoord(dst_x0, 0.0f);
        float dy0 = finiteCoord(dst_y0, 0.0f);
        float dx1 = finiteCoord(dst_x1, 1.0f);
        float dy1 = finiteCoord(dst_y1, 1.0f);
        uint32_t flipX = 0u;
        uint32_t flipY = 0u;
        if (dx0 > dx1) {
            std::swap(dx0, dx1);
            flipX ^= 1u;
        }
        if (dy0 > dy1) {
            std::swap(dy0, dy1);
            flipY ^= 1u;
        }
        uniforms.srcRect[0] = sx0;
        uniforms.srcRect[1] = sy0;
        uniforms.srcRect[2] = sx1;
        uniforms.srcRect[3] = sy1;
        uniforms.dstRect[0] = dx0;
        uniforms.dstRect[1] = dy0;
        uniforms.dstRect[2] = dx1;
        uniforms.dstRect[3] = dy1;
        uniforms.flags[0] = flipX;
        uniforms.flags[1] = flipY;

        MTLViewport vp{0.0, 0.0, static_cast<double>(dstW), static_cast<double>(dstH), 0.0, 1.0};
        id<MTLSamplerState> samp = (kind == 0u || kind == 2u)
            ? ((kind == 2u || !linear_filter) ? ctx->nearestSampler : ctx->linearSampler)
            : nil;
        rbx_metal_status_t bst = rbx_metal::EncodeFullscreenBlitPassLocked(
            ctx, rp, pso, depthWriteState, vp, &uniforms, sizeof(uniforms), srcTex, samp);
        if (bst != RBX_METAL_OK) return bst;
        if (transientBlitView) {
            // Metal 4 argument tables store only gpuResourceID without retaining the Objective-C view.
            rbx_metal::DeferObjectRetirementLocked(ctx, transientBlitView);
        }
        uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
        sit->second.lastActiveCmdTag = ctx->activeCmdTag;
        sit->second.lastUsedCmdSeq = nextSeq;
        dit->second.lastActiveCmdTag = ctx->activeCmdTag;
        dit->second.lastUsedCmdSeq = nextSeq;
        rbx_metal::MarkTextureGpuBoundLocked(ctx, src);
        rbx_metal::MarkTextureGpuWrittenLocked(ctx, dst, nextSeq);
        rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, srcTex);
        rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, dstTex);
        rbx_metal::TouchAliasSourceBufferLocked(ctx, sit->second, nextSeq, /*isWrite=*/false);
        rbx_metal::TouchAliasSourceBufferLocked(ctx, dit->second, nextSeq, /*isWrite=*/true);
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_texture_copy_to_buffer(
    rbx_metal_device_t device,
    rbx_metal_texture_t src,
    uint32_t slice,
    uint32_t level,
    uint32_t width,
    uint32_t height,
    uint32_t bytes_per_row,
    rbx_metal_buffer_t dst,
    uint64_t dst_offset) {
    if (width == 0 || height == 0 || bytes_per_row == 0) return RBX_METAL_ERR_INVALID_ARG;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto sit = ctx->textures.find(src);
        auto dit = ctx->buffers.find(dst);
        if (sit == ctx->textures.end() || dit == ctx->buffers.end() ||
            !sit->second.texture || !dit->second.buffer) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        if (!dit->second.inPassShadows.empty()) {
            if (rbx_metal::HasActiveComputeEncLocked(ctx)) {
                rbx_metal::FlushInPassShadowsForBufferIntoActiveComputeLocked(ctx, dst);
            } else {
                rbx_metal::EndActiveEncodersLocked(ctx);
            }
            sit = ctx->textures.find(src);
            dit = ctx->buffers.find(dst);
            if (sit == ctx->textures.end() || dit == ctx->buffers.end() ||
                !sit->second.texture || !dit->second.buffer) {
                return RBX_METAL_ERR_INVALID_ARG;
            }
        }
        id<MTLTexture> sTex = sit->second.texture;
        MTLTextureType sType = [sTex textureType];
        if (sit->second.effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS ||
            sType == MTLTextureTypeTextureBuffer ||
            [sTex sampleCount] > 1u ||
            level >= [sTex mipmapLevelCount]) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }
        NSUInteger maxSlices = (sType == MTLTextureType3D)
            ? std::max<NSUInteger>(1u, [sTex depth] >> level)
            : MaxSlicesForTexture(sTex);
        if (slice >= maxSlices) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }
        uint32_t blockW = 1u, blockH = 1u, blockBytes = 0u;
        if (!rbx_metal::GetBackingPixelFormatBlockLayout(ctx, sit->second.pixelFormat, blockW, blockH, blockBytes) || blockBytes == 0u) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }
        NSUInteger mipW = std::max<NSUInteger>(1u, [sTex width] >> level);
        NSUInteger mipH = (sType == MTLTextureType1D || sType == MTLTextureType1DArray)
                              ? 1u
                              : std::max<NSUInteger>(1u, [sTex height] >> level);
        uint32_t effH = (sType == MTLTextureType1D || sType == MTLTextureType1DArray) ? 1u : height;
        if (width > mipW || effH > mipH || dst_offset >= dit->second.sizeBytes) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        if (blockW > 1u || blockH > 1u) {
            if (((width % blockW) != 0u && width != mipW) || ((effH % blockH) != 0u && effH != mipH)) {
                return RBX_METAL_ERR_INVALID_ARG;
            }
        }
        bool is1D = (sType == MTLTextureType1D || sType == MTLTextureType1DArray);
        if (!is1D &&
            (sit->second.pixelFormat == RBX_METAL_FMT_D24_UNORM_S8 ||
             sit->second.pixelFormat == RBX_METAL_FMT_D32_FLOAT_S8) &&
            [sTex pixelFormat] == MTLPixelFormatDepth32Float_Stencil8) {
            bool isD24 = (sit->second.pixelFormat == RBX_METAL_FMT_D24_UNORM_S8);
            id<MTLComputePipelineState> packPso = isD24 ? ctx->packD32S8ToD24S8Pso : ctx->packD32S8ToD32S8Pso;
            uint64_t minRow = static_cast<uint64_t>(width) * (isD24 ? 4ull : 8ull);
            uint64_t outBpr = std::max<uint64_t>(bytes_per_row, minRow);
            uint64_t neededSpan = (effH > 1u) ? (outBpr * (effH - 1u) + minRow) : minRow;
            if (packPso && dst_offset + neededSpan <= dit->second.sizeBytes) {
                id<MTLTexture> dView = sTex;
                id<MTLTexture> sView = nil;
                @try {
                    if (sType != MTLTextureType2D || level != 0u || slice != 0u) {
                        dView = [sTex newTextureViewWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8
                                                        textureType:MTLTextureType2D
                                                             levels:NSMakeRange(level, 1)
                                                             slices:NSMakeRange(slice, 1)];
                    }
                    sView = [sTex newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8
                                                    textureType:MTLTextureType2D
                                                         levels:NSMakeRange(level, 1)
                                                         slices:NSMakeRange(slice, 1)];
                } @catch (NSException *) {
                    dView = nil;
                    sView = nil;
                }
                if (dView && sView) {
                    uint64_t dstAligned = dst_offset & ~3ull;
                    uint32_t dstRem = static_cast<uint32_t>(dst_offset & 3ull);
                    struct PackDepthStencilUniforms {
                        uint32_t width;
                        uint32_t height;
                        uint32_t dstStrideBytes;
                        uint32_t dstOffsetBytes;
                    } pu{width, effH, static_cast<uint32_t>(outBpr), dstRem};
                    if (!rbx_metal::EncodeInternalComputeDispatchLocked(
                            ctx,
                            packPso,
                            dit->second.buffer, dstAligned,
                            nil, 0ull,
                            &pu, sizeof(pu), 1u,
                            dView, sView,
                            MTLSizeMake(width, effH, 1u),
                            MTLSizeMake(8u, 8u, 1u))) {
                        return RBX_METAL_ERR_INTERNAL;
                    }
                    // Defer temporary view retirement AFTER EncodeInternalComputeDispatchLocked opens activeCmd4
                    // so Metal 4 argument tables never dangle against an autoreleased view.
                    if (dView != sTex) {
                        rbx_metal::DeferObjectRetirementLocked(ctx, dView);
                    }
                    rbx_metal::DeferObjectRetirementLocked(ctx, sView);
                    uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
                    sit->second.lastActiveCmdTag = ctx->activeCmdTag;
                    sit->second.lastUsedCmdSeq = nextSeq;
                    rbx_metal::MarkTextureGpuBoundLocked(ctx, src);
                    rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, sTex);
                    rbx_metal::TouchAliasSourceBufferLocked(ctx, sit->second, nextSeq, /*isWrite=*/false);
                    uint64_t packSpan = std::min<uint64_t>(outBpr * effH, dit->second.sizeBytes - dst_offset);
                    rbx_metal::TouchBufferInActiveCmdLocked(
                        ctx, dit->second, nextSeq, dst_offset, packSpan, /*isWrite=*/true, /*forceAllDirty=*/(packSpan == 0ull));
                    rbx_metal::BumpBufferWriteGenerationLocked(ctx, dit->second, dst_offset, packSpan);
                    return RBX_METAL_OK;
                }
            }
        }
        uint64_t numBlocksX = (static_cast<uint64_t>(width) + blockW - 1ull) / blockW;
        uint64_t numRows = (static_cast<uint64_t>(effH) + blockH - 1ull) / blockH;
        uint64_t minRowBytes = numBlocksX * blockBytes;
        uint64_t rowAlign = std::max<uint64_t>(blockBytes, 1ull);
        uint64_t effBpr = is1D ? 0ull : AlignUpU64(std::max<uint64_t>(bytes_per_row, minRowBytes), rowAlign);
        uint64_t requiredBytes = is1D ? minRowBytes : (effBpr * numRows);
        uint64_t maxBufLen = rbx_metal::DeviceMaxBufferLengthLocked(ctx);
        if (requiredBytes == 0ull || requiredBytes > maxBufLen || effBpr > 32767ull * blockBytes) {
            return RBX_METAL_ERR_OOM;
        }

        MTLBlitOption blitOpts = MTLBlitOptionNone;
        MTLPixelFormat mtlFmt = [sTex pixelFormat];
        if (mtlFmt == MTLPixelFormatDepth32Float_Stencil8
#if TARGET_OS_OSX
            || mtlFmt == MTLPixelFormatDepth24Unorm_Stencil8
#endif
        ) {
            blitOpts = MTLBlitOptionDepthFromDepthStencil;
        } else if (mtlFmt == MTLPixelFormatX32_Stencil8) {
            blitOpts = MTLBlitOptionStencilFromDepthStencil;
        }

        NSUInteger blitSlice = (sType == MTLTextureType3D) ? 0u : slice;
        MTLOrigin blitOrigin = (sType == MTLTextureType3D) ? MTLOriginMake(0, 0, slice) : MTLOriginMake(0, 0, 0);
        uint64_t availDst = dit->second.sizeBytes - dst_offset;
        bool directOk =
            ((dst_offset % rowAlign) == 0ull) &&
            (is1D || bytes_per_row == effBpr) &&
            (requiredBytes <= availDst);
        if (directOk) {
            NSUInteger bpr = static_cast<NSUInteger>(effBpr);
            NSUInteger bpi = (sType == MTLTextureType3D) ? static_cast<NSUInteger>(requiredBytes) : 0u;
            if (!rbx_metal::EncodeCopyTextureToBufferLocked(
                    ctx, sTex, blitSlice, level, blitOrigin, MTLSizeMake(width, effH, 1),
                    dit->second.buffer, dst_offset, bpr, bpi, blitOpts)) {
                return RBX_METAL_ERR_INTERNAL;
            }
            uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
            sit->second.lastActiveCmdTag = ctx->activeCmdTag;
            sit->second.lastUsedCmdSeq = nextSeq;
            rbx_metal::MarkTextureGpuBoundLocked(ctx, src);
            rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, sTex);
            rbx_metal::TouchAliasSourceBufferLocked(ctx, sit->second, nextSeq, /*isWrite=*/false);
            rbx_metal::TouchBufferInActiveCmdLocked(
                ctx, dit->second, nextSeq, dst_offset, requiredBytes, /*isWrite=*/true, /*forceAllDirty=*/false);
            rbx_metal::BumpBufferWriteGenerationLocked(ctx, dit->second, dst_offset, requiredBytes);
            return RBX_METAL_OK;
        }

        id<MTLBuffer> staging = nil;
        uint64_t stagingOff = 0ull;
        if (!AllocateTempPrivateScratchLocked(ctx, requiredBytes, 256ull, &staging, &stagingOff) || !staging) {
            return RBX_METAL_ERR_OOM;
        }
        if (!rbx_metal::EncodeCopyTextureToBufferLocked(
                ctx, sTex, blitSlice, level, blitOrigin, MTLSizeMake(width, effH, 1),
                staging, stagingOff, static_cast<NSUInteger>(effBpr),
                (sType == MTLTextureType3D ? static_cast<NSUInteger>(requiredBytes) : 0u), blitOpts)) {
            return RBX_METAL_ERR_INTERNAL;
        }
        if (is1D || effBpr == bytes_per_row) {
            uint64_t span = std::min<uint64_t>(requiredBytes, availDst);
            if (span > 0ull) {
                if (!rbx_metal::EncodeCopyBufferLocked(
                        ctx, /*preload=*/false, staging, stagingOff, dit->second.buffer, dst_offset, span,
                        /*dstMayAliasTexture=*/rbx_metal::DoesRangeOverlapTextureAliasLocked(dit->second, dst_offset, span))) {
                    return RBX_METAL_ERR_INTERNAL;
                }
            }
        } else {
            uint64_t copyPerRow = std::min<uint64_t>(bytes_per_row, minRowBytes);
            for (uint64_t r = 0ull; r < numRows; ++r) {
                uint64_t rowDstRel = r * bytes_per_row;
                if (rowDstRel >= availDst) break;
                uint64_t rowSpan = std::min<uint64_t>(copyPerRow, availDst - rowDstRel);
                if (rowSpan > 0ull) {
                    if (!rbx_metal::EncodeCopyBufferLocked(
                            ctx, /*preload=*/false, staging, stagingOff + r * effBpr,
                            dit->second.buffer, dst_offset + rowDstRel, rowSpan,
                            /*dstMayAliasTexture=*/rbx_metal::DoesRangeOverlapTextureAliasLocked(
                                dit->second, dst_offset + rowDstRel, rowSpan))) {
                        return RBX_METAL_ERR_INTERNAL;
                    }
                }
            }
        }
        uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
        sit->second.lastActiveCmdTag = ctx->activeCmdTag;
        sit->second.lastUsedCmdSeq = nextSeq;
        rbx_metal::MarkTextureGpuBoundLocked(ctx, src);
        rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, sTex);
        rbx_metal::TouchAliasSourceBufferLocked(ctx, sit->second, nextSeq, /*isWrite=*/false);
        uint64_t writtenSpan = (is1D || effBpr == bytes_per_row)
            ? std::min<uint64_t>(requiredBytes, availDst)
            : std::min<uint64_t>(availDst, numRows * bytes_per_row);
        rbx_metal::TouchBufferInActiveCmdLocked(
            ctx, dit->second, nextSeq, dst_offset, writtenSpan, /*isWrite=*/true, /*forceAllDirty=*/(writtenSpan == 0ull));
        rbx_metal::BumpBufferWriteGenerationLocked(ctx, dit->second, dst_offset, writtenSpan);
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_memory_trim(
    rbx_metal_device_t device,
    int32_t device_available_percent,
    uint64_t *out_reclaimed_bytes) {
    std::shared_ptr<rbx_metal::DeviceContext> ctxSp = rbx_metal::AcquireDevice(device);
    rbx_metal::DeviceContext *ctx = ctxSp.get();
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    uint64_t reclaimed = 0;
    rbx_metal::ApplyDirectSsdStreamingToOpenGameFds(false);
    @autoreleasepool {
        std::vector<rbx_metal::CompiledShaderCacheEntry> evictedShaders;
        std::vector<id> evictedObjs;
        {
            std::lock_guard<std::mutex> lock(ctx->mutex);
            rbx_metal::DrainDeferredRetirementsLocked(ctx, false);
            uint64_t completedSeq = ctx->asyncState
                ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
                : 0ull;
            uint64_t doneM4 = rbx_metal::Metal4CompletedTickLocked(ctx);
            bool m4Idle = rbx_metal::IsMetal4QueueIdleLocked(ctx);
            bool memWarn = ctx->asyncState &&
                           (ctx->asyncState->memoryWarningActive.load(std::memory_order_acquire) ||
                            ctx->asyncState->pendingMemoryTrim.load(std::memory_order_acquire));
            bool hardPressure = memWarn || (device_available_percent >= 0 && device_available_percent <= 5);
            bool critical = device_available_percent >= 0 && device_available_percent <= 10;
            bool constrained = device_available_percent >= 0 && device_available_percent <= 15;
            bool moderate = device_available_percent >= 0 && device_available_percent <= 20;
            uint64_t devCurBytes = ctx->device
                ? static_cast<uint64_t>([ctx->device currentAllocatedSize])
                : 0ull;
            uint32_t keepEmptyPerClass = (hardPressure || critical || constrained || devCurBytes >= (900ull * 1024ull * 1024ull))
                ? 0u
                : 1u;
            uint32_t emptyKept[3] = {0, 0, 0};

            for (auto it = ctx->heaps.begin(); it != ctx->heaps.end();) {
                if (it->second.activeAllocations == 0) {
                    uint8_t cls = static_cast<uint8_t>(it->second.heapClass);
                    if (cls < 3 && emptyKept[cls] < keepEmptyPerClass) {
                        emptyKept[cls]++;
                        ++it;
                        continue;
                    }
                    reclaimed += it->second.sizeBytes;
                    if (it->second.heap) {
                        bool heapInFlight = (it->second.lastUsedCmdSeq > completedSeq) ||
                            (!m4Idle && it->second.lastUsedM4Tick > doneM4);
                        evictedObjs.push_back(it->second.heap);
                        rbx_metal::UntrackResidencyResourceLocked(ctx, it->second.heap, it->second.sizeBytes);
                        if (heapInFlight) {
                            rbx_metal::DeferObjectRetirementLocked(ctx, it->second.heap);
                        }
                    }
                    it = ctx->heaps.erase(it);
                } else {
                    ++it;
                }
            }
            if (hardPressure || critical) {
                uint64_t retireM4Tick = ctx->useMetal4Commands
                    ? std::max(rbx_metal::NextRetireM4TickLocked(ctx),
                               ctx->m4TimelineSeq.load(std::memory_order_acquire) + 1ull)
                    : 0ull;
                for (auto &[raId, raRec] : ctx->resourceArrays) {
                    (void)raId;
                    if (raRec.combinedStridedBuffers.empty()) continue;
                    for (auto &sb : raRec.combinedStridedBuffers) {
                        if (!sb.buffer) continue;
                        uint64_t sLen = static_cast<uint64_t>([sb.buffer length]);
                        if (sb.heapId != 0) {
                            auto hit = ctx->heaps.find(sb.heapId);
                            if (hit != ctx->heaps.end() && hit->second.activeAllocations > 0) {
                                hit->second.activeAllocations--;
                                uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1ull;
                                hit->second.lastUsedCmdSeq = std::max(hit->second.lastUsedCmdSeq, nextSeq);
                                if (ctx->useMetal4Commands) {
                                    hit->second.lastUsedM4Tick = std::max(hit->second.lastUsedM4Tick, retireM4Tick);
                                }
                            }
                        } else {
                            rbx_metal::UntrackResidencyResourceLocked(ctx, sb.buffer, sLen);
                        }
                        raRec.bufferBytes -= std::min(raRec.bufferBytes, sLen);
                        ctx->argumentBuffersBytes -= std::min(ctx->argumentBuffersBytes, sLen);
                        rbx_metal::DeferObjectRetirementLocked(ctx, sb.buffer);
                        evictedObjs.push_back(sb.buffer);
                        reclaimed += sLen;
                    }
                    raRec.combinedStridedBuffers.clear();
                }
            }
            // Non-destructive LRU pruning across all pressure tiers: only wipe to 0 on an actual
            // OS memoryWarning so soft/VRAM-pressure trims don't thrash active shader libraries.
            if (ctx->presentUpscalerMode == 0u) {
                rbx_metal::ReleaseMetalFxStateLocked(ctx);
            }
            if (hardPressure || critical || moderate) {
                size_t totalCached = 0u;
                for (const auto &kv : ctx->compiledShaderCache) {
                    totalCached += kv.second.size();
                }
                const size_t keepShaderEntries = memWarn
                    ? 0u
                    : ((hardPressure || devCurBytes >= (1050ull * 1024ull * 1024ull))
                        ? 32u
                        : ((critical || devCurBytes >= (900ull * 1024ull * 1024ull))
                            ? 64u
                            : 128u));
                if (totalCached > keepShaderEntries) {
                    std::vector<uint64_t> ticks;
                    ticks.reserve(totalCached);
                    for (const auto &kv : ctx->compiledShaderCache) {
                        for (const auto &entry : kv.second) {
                            ticks.push_back(entry.lastUseTick);
                        }
                    }
                    size_t dropCount = ticks.size() - keepShaderEntries;
                    std::nth_element(ticks.begin(), ticks.begin() + static_cast<ptrdiff_t>(dropCount), ticks.end());
                    uint64_t cutoff = ticks[dropCount];
                    evictedShaders.reserve(dropCount);
                    for (auto it = ctx->compiledShaderCache.begin(); it != ctx->compiledShaderCache.end() && totalCached > keepShaderEntries;) {
                        auto &vec = it->second;
                        for (size_t i = 0; i < vec.size() && totalCached > keepShaderEntries;) {
                            if (vec[i].lastUseTick < cutoff) {
                                evictedShaders.push_back(std::move(vec[i]));
                                vec[i] = std::move(vec.back());
                                vec.pop_back();
                                totalCached--;
                            } else {
                                ++i;
                            }
                        }
                        if (vec.empty()) {
                            it = ctx->compiledShaderCache.erase(it);
                        } else {
                            ++it;
                        }
                    }
                    for (auto it = ctx->compiledShaderCache.begin(); it != ctx->compiledShaderCache.end() && totalCached > keepShaderEntries;) {
                        auto &vec = it->second;
                        for (size_t i = 0; i < vec.size() && totalCached > keepShaderEntries;) {
                            if (vec[i].lastUseTick == cutoff) {
                                evictedShaders.push_back(std::move(vec[i]));
                                vec[i] = std::move(vec.back());
                                vec.pop_back();
                                totalCached--;
                            } else {
                                ++i;
                            }
                        }
                        if (vec.empty()) {
                            it = ctx->compiledShaderCache.erase(it);
                        } else {
                            ++it;
                        }
                    }
                }
            }
            {
                uint64_t completedSeq = ctx->asyncState
                    ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
                    : 0u;
                uint64_t doneM4 = rbx_metal::Metal4CompletedTickLocked(ctx);
                bool m4Idle = rbx_metal::IsMetal4QueueIdleLocked(ctx);
                size_t keepTbo = hardPressure ? 0u : (constrained ? 4u : (moderate ? 8u : 16u));
                size_t idx = 0u;
                while (idx < ctx->tboFallbackPool.size() &&
                       (ctx->tboFallbackPool.size() > keepTbo ||
                        (hardPressure && ctx->tboFallbackPoolBytes > 0ull))) {
                    if (ctx->tboFallbackPool[idx].retireSeq <= completedSeq &&
                        (m4Idle || ctx->tboFallbackPool[idx].retireM4Tick <= doneM4)) {
                        uint64_t sb = ctx->tboFallbackPool[idx].sizeBytes;
                        if (ctx->tboFallbackPool[idx].buffer) {
                            if (ctx->tboFallbackPool[idx].isVolatile) {
                                [ctx->tboFallbackPool[idx].buffer setPurgeableState:MTLPurgeableStateNonVolatile];
                            }
                            evictedObjs.push_back(ctx->tboFallbackPool[idx].buffer);
                            rbx_metal::UntrackResidencyResourceLocked(ctx, ctx->tboFallbackPool[idx].buffer, sb);
                        }
                        reclaimed += sb;
                        ctx->tboFallbackPoolBytes -= std::min(ctx->tboFallbackPoolBytes, sb);
                        ctx->tboFallbackPool.erase(ctx->tboFallbackPool.begin() + static_cast<ptrdiff_t>(idx));
                    } else {
                        ++idx;
                    }
                }
                // Pooled TBO fallback buffers stay tracked by the committed MTLResidencySet;
                // never mark them MTLPurgeableStateVolatile while resident.
            }
            if (constrained) {
                {
                    std::lock_guard<std::mutex> scratchLk(ctx->argTemplateScratchMutex);
                    ctx->argTemplateScratchPool.clear();
                }
                const size_t keepCount = hardPressure ? 0u : (critical ? 1u : 2u);
                rbx_metal::ReleaseRingPoolsLocked(
                    ctx,
                    keepCount,
                    /*includeActive=*/false,
                    /*markRemainingVolatile=*/(critical || hardPressure),
                    &reclaimed);
                if (hardPressure || critical) {
                    rbx_metal::ReleaseReadbackStagingLocked(ctx, &reclaimed);
                }
                if (ctx->asyncState) {
                    ctx->asyncState->pendingMemoryTrim.store(false, std::memory_order_release);
                }
            } else {
                rbx_metal::ReclaimCompletedRingChunksLocked(ctx, false);
            }
            rbx_metal::TrimMetal4OverflowSlotsLocked(ctx);
            if (critical || hardPressure || devCurBytes >= (850ull * 1024ull * 1024ull)) {
                rbx_metal::RecycleIdleMetal4CommandAllocatorsLocked(ctx, 4u);
            }
            rbx_metal::DrainDeferredRetirementsLocked(ctx, false);
            bool residencyDirty = ctx->residencyHasAdditions || ctx->residencyPendingRemovedCount > 0u ||
                                  ctx->recentResidencyHasAdditions || ctx->recentResidencyPendingRemovedCount > 0u ||
                                  !ctx->recentResidencyMembers.empty() ||
                                  ctx->transientResidencyHasAdditions || ctx->transientResidencyPendingRemovedCount > 0u;
            rbx_metal::CommitResidencyIfNeededLocked(ctx, residencyDirty || critical || hardPressure);
            ctx->trimPasses++;
            ctx->trimReclaimedBytes += reclaimed;
        }
    }
    if (out_reclaimed_bytes) {
        *out_reclaimed_bytes = reclaimed;
    }
    return RBX_METAL_OK;
}

} // extern "C"
