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

uint64_t EstimateTextureBytes(const rbx_metal_texture_desc_t &desc) {
    uint64_t bppBits = 32;
    switch (desc.pixel_format) {
        case RBX_METAL_FMT_R8_UNORM:
        case RBX_METAL_FMT_R8_SNORM:
        case RBX_METAL_FMT_R8_UINT:
        case RBX_METAL_FMT_R8_SINT:
        case RBX_METAL_FMT_S8_UINT:
            bppBits = 8; break;
        case RBX_METAL_FMT_RG8_UNORM:
        case RBX_METAL_FMT_RG8_SNORM:
        case RBX_METAL_FMT_RG8_UINT:
        case RBX_METAL_FMT_RG8_SINT:
        case RBX_METAL_FMT_R16_FLOAT:
        case RBX_METAL_FMT_R16_UNORM:
        case RBX_METAL_FMT_R16_SNORM:
        case RBX_METAL_FMT_R16_UINT:
        case RBX_METAL_FMT_R16_SINT:
        case RBX_METAL_FMT_B5G6R5_UNORM:
        case RBX_METAL_FMT_BGR5A1_UNORM:
        case RBX_METAL_FMT_A1BGR5_UNORM:
        case RBX_METAL_FMT_ABGR4_UNORM:
        case RBX_METAL_FMT_D16_UNORM:
            bppBits = 16; break;
        case RBX_METAL_FMT_RGBA16_FLOAT:
        case RBX_METAL_FMT_RGBA16_UNORM:
        case RBX_METAL_FMT_RGBA16_SNORM:
        case RBX_METAL_FMT_RGBA16_UINT:
        case RBX_METAL_FMT_RGBA16_SINT:
        case RBX_METAL_FMT_RG32_FLOAT:
        case RBX_METAL_FMT_RG32_UINT:
        case RBX_METAL_FMT_RG32_SINT:
        case RBX_METAL_FMT_D32_FLOAT_S8:
        case RBX_METAL_FMT_D24_UNORM_S8:
            bppBits = 64; break;
        case RBX_METAL_FMT_RGBA32_FLOAT:
        case RBX_METAL_FMT_RGBA32_UINT:
        case RBX_METAL_FMT_RGBA32_SINT:
            bppBits = 128; break;
        case RBX_METAL_FMT_BC1_RGBA_UNORM:
        case RBX_METAL_FMT_BC1_RGBA_SRGB:
        case RBX_METAL_FMT_BC4_UNORM:
        case RBX_METAL_FMT_BC4_SNORM:
        case RBX_METAL_FMT_ETC2_RGB8:
        case RBX_METAL_FMT_ETC2_RGB8_SRGB:
        case RBX_METAL_FMT_ETC2_RGB8A1:
        case RBX_METAL_FMT_ETC2_RGB8A1_SRGB:
        case RBX_METAL_FMT_EAC_R11_UNORM:
        case RBX_METAL_FMT_EAC_R11_SNORM:
            bppBits = 4; break;
        case RBX_METAL_FMT_BC2_UNORM:
        case RBX_METAL_FMT_BC2_SRGB:
        case RBX_METAL_FMT_BC3_UNORM:
        case RBX_METAL_FMT_BC3_SRGB:
        case RBX_METAL_FMT_BC5_UNORM:
        case RBX_METAL_FMT_BC5_SNORM:
        case RBX_METAL_FMT_BC6H_UF16:
        case RBX_METAL_FMT_BC6H_SF16:
        case RBX_METAL_FMT_BC7_UNORM:
        case RBX_METAL_FMT_BC7_SRGB:
        case RBX_METAL_FMT_EAC_RGBA8:
        case RBX_METAL_FMT_EAC_RGBA8_SRGB:
        case RBX_METAL_FMT_EAC_RG11_UNORM:
        case RBX_METAL_FMT_EAC_RG11_SNORM:
            bppBits = 8; break;
        default:
            if (IsAstcPixelFormat(desc.pixel_format)) {
                bppBits = 8;
            }
            break;
    }
    uint64_t w = std::max<uint64_t>(1, desc.width);
    uint64_t h = std::max<uint64_t>(1, desc.height);
    uint64_t d = std::max<uint64_t>(1, desc.depth_or_layers);
    if (desc.texture_type == RBX_METAL_TEX_CUBE && d < 6ull) {
        d = 6ull;
    }
    uint64_t samples = std::max<uint64_t>(1, desc.sample_count);
    uint64_t base = ((w * h * d * samples * bppBits) + 7ull) / 8ull;
    if (desc.mip_levels > 1) {
        base = (base * 4ull) / 3ull;
    }
    return base;
}

void ReleaseAllHeapsLocked(DeviceContext *ctx) {
    for (const auto &kv : ctx->heaps) {
        if (kv.second.heap) {
            UntrackResidencyResourceLocked(ctx, kv.second.heap);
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
    for (auto &[id, entry] : ctx->heaps) {
        if (entry.heapClass != heapClass) {
            continue;
        }
        uint64_t maxAvail = static_cast<uint64_t>(
            [entry.heap maxAvailableSizeWithAlignment:std::max<uint64_t>(requiredAlign, 256ull)]);
        if (maxAvail >= requiredBytes) {
            *outHeapId = id;
            return entry.heap;
        }
    }

    MTLHeapDescriptor *hdesc = [[MTLHeapDescriptor alloc] init];
    hdesc.type = MTLHeapTypeAutomatic;
    hdesc.storageMode = storageMode;
    hdesc.hazardTrackingMode = MTLHazardTrackingModeTracked;
    hdesc.size = static_cast<NSUInteger>(std::max(heapCapacityBytes, requiredBytes + 65536ull));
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
    uint64_t completedSeq = ctx->asyncState
        ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
        : 0ull;
    uint32_t emptyCount = 0u;
    for (const auto &kv : ctx->heaps) {
        if (kv.second.heapClass == heapClass && kv.second.activeAllocations == 0u) {
            emptyCount++;
        }
    }
    if (emptyCount <= 1u) return;
    for (auto hit = ctx->heaps.begin(); hit != ctx->heaps.end() && emptyCount > 1u;) {
        if (hit->second.heapClass == heapClass && hit->second.activeAllocations == 0u) {
            if (hit->second.heap) {
                rbx_metal::UntrackResidencyResourceLocked(ctx, hit->second.heap, hit->second.sizeBytes);
                if (hit->second.lastUsedCmdSeq > completedSeq) {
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

} // namespace

namespace rbx_metal {

void ReclaimRetiredEmptyHeapsLocked(DeviceContext *ctx) {
    if (!ctx || ctx->heaps.size() <= 3u) return;
    uint64_t completedSeq = ctx->asyncState
        ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
        : 0ull;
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
            hit->second.lastUsedCmdSeq <= completedSeq) {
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
    if (!ctx || rec.sourceBufferHandle == 0u || rec.isAlias != 0u) {
        return;
    }
    auto bit = ctx->buffers.find(rec.sourceBufferHandle);
    if (bit == ctx->buffers.end() || !bit->second.buffer) {
        rec.sourceBufferHandle = 0u;
        return;
    }
    if (bit->second.writeGeneration == rec.sourceWriteGeneration) {
        return;
    }
    uint64_t avail = (bit->second.sizeBytes > rec.sourceBufferOffset)
        ? (bit->second.sizeBytes - rec.sourceBufferOffset)
        : 0ull;
    uint64_t span = std::min(rec.sourceBufferSize, avail);
    if (span == 0ull) {
        rec.sourceWriteGeneration = bit->second.writeGeneration;
        return;
    }
    bool backgrounded = ctx->asyncState && ctx->asyncState->backgrounded.load(std::memory_order_acquire);
    bool inActivePass = (ctx->renderEnc != nil || ctx->computeEnc != nil);
    if (inActivePass &&
        bit->second.lastActiveCmdTag != ctx->activeCmdTag &&
        !backgrounded &&
        ctx->queue) {
        id<MTLBlitCommandEncoder> preloadBlit = EnsurePreloadBlitEncoderLocked(ctx);
        if (preloadBlit) {
            bool encoded = false;
            if (rec.backingBuffer) {
                uint64_t dstLen = static_cast<uint64_t>([rec.backingBuffer length]);
                uint64_t copyLen = std::min(span, dstLen);
                if (copyLen > 0ull) {
                    [preloadBlit copyFromBuffer:bit->second.buffer
                                   sourceOffset:static_cast<NSUInteger>(rec.sourceBufferOffset)
                                       toBuffer:rec.backingBuffer
                              destinationOffset:0
                                           size:static_cast<NSUInteger>(copyLen)];
                    encoded = true;
                }
            } else if (rec.texture && rec.height > 0u) {
                uint32_t bpr = static_cast<uint32_t>(rec.sourceBufferSize / std::max(1u, rec.height));
                if (bpr > 0u && span >= rec.sourceBufferSize) {
                    [preloadBlit copyFromBuffer:bit->second.buffer
                                   sourceOffset:static_cast<NSUInteger>(rec.sourceBufferOffset)
                              sourceBytesPerRow:bpr
                            sourceBytesPerImage:0
                                     sourceSize:MTLSizeMake(std::max(1u, rec.width), std::max(1u, rec.height), 1u)
                                      toTexture:rec.texture
                               destinationSlice:0
                               destinationLevel:0
                              destinationOrigin:MTLOriginMake(0, 0, 0)];
                    encoded = true;
                }
            }
            if (encoded) {
                uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
                rec.sourceWriteGeneration = bit->second.writeGeneration;
                bit->second.lastPreloadTag = ctx->pendingPreloadTag;
                rec.lastPreloadTag = ctx->pendingPreloadTag;
                bit->second.lastUsedCmdSeq = std::max(bit->second.lastUsedCmdSeq, nextSeq);
                rec.lastUsedCmdSeq = std::max(rec.lastUsedCmdSeq, nextSeq);
                return;
            }
        }
    }

    // Preserve active compute encoder & pipeline if activeCmd modified the source buffer mid-pass.
    id<MTLComputePipelineState> restoreComputePso = nil;
    uint32_t restoreTgX = 1u, restoreTgY = 1u, restoreTgZ = 1u;
    uint32_t restoreReqComputeMask = 0u;
    if (ctx->computeEnc != nil) {
        restoreComputePso = ctx->boundComputePso;
        restoreTgX = ctx->boundTgX;
        restoreTgY = ctx->boundTgY;
        restoreTgZ = ctx->boundTgZ;
        restoreReqComputeMask = ctx->boundComputeReqBufMask;
    }

    id<MTLBlitCommandEncoder> blit = EnsureBlitEncoderLocked(ctx);
    if (!blit) {
        return;
    }
    if (rec.backingBuffer) {
        uint64_t dstLen = static_cast<uint64_t>([rec.backingBuffer length]);
        uint64_t copyLen = std::min(span, dstLen);
        if (copyLen > 0ull) {
            [blit copyFromBuffer:bit->second.buffer
                    sourceOffset:static_cast<NSUInteger>(rec.sourceBufferOffset)
                        toBuffer:rec.backingBuffer
               destinationOffset:0
                            size:static_cast<NSUInteger>(copyLen)];
        }
    } else if (rec.texture && rec.height > 0u) {
        uint32_t bpr = static_cast<uint32_t>(rec.sourceBufferSize / std::max(1u, rec.height));
        if (bpr > 0u && span >= rec.sourceBufferSize) {
            [blit copyFromBuffer:bit->second.buffer
                    sourceOffset:static_cast<NSUInteger>(rec.sourceBufferOffset)
               sourceBytesPerRow:bpr
             sourceBytesPerImage:0
                      sourceSize:MTLSizeMake(std::max(1u, rec.width), std::max(1u, rec.height), 1u)
                       toTexture:rec.texture
                destinationSlice:0
                destinationLevel:0
               destinationOrigin:MTLOriginMake(0, 0, 0)];
        }
    }
    rec.sourceWriteGeneration = bit->second.writeGeneration;
    uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
    bit->second.lastActiveCmdTag = ctx->activeCmdTag;
    bit->second.lastUsedCmdSeq = nextSeq;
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
    id<MTLBlitCommandEncoder> __strong &blit,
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
    uint64_t avail = (bit->second.sizeBytes > tit->second.sourceBufferOffset)
        ? (bit->second.sizeBytes - tit->second.sourceBufferOffset)
        : 0ull;
    uint64_t dstLen = static_cast<uint64_t>([tit->second.backingBuffer length]);
    uint64_t copyLen = std::min({tit->second.sourceBufferSize, avail, dstLen});
    if (copyLen == 0ull) {
        return;
    }
    if (!blit) {
        blit = EnsureBlitEncoderLocked(ctx);
        if (!blit) return;
    }
    [blit copyFromBuffer:tit->second.backingBuffer
            sourceOffset:0
                toBuffer:bit->second.buffer
       destinationOffset:static_cast<NSUInteger>(tit->second.sourceBufferOffset)
                    size:static_cast<NSUInteger>(copyLen)];
    bit->second.writeGeneration++;
    bit->second.lastActiveCmdTag = ctx->activeCmdTag;
    bit->second.lastUsedCmdSeq = nextSeq;
    tit->second.sourceWriteGeneration = bit->second.writeGeneration;
    tit->second.lastActiveCmdTag = ctx->activeCmdTag;
    tit->second.lastUsedCmdSeq = nextSeq;
}

void FlushDirtyFallbackTextureBuffersLocked(DeviceContext *ctx) {
    if (!ctx || ctx->dirtyFallbackTextures.empty()) return;
    std::vector<uint64_t> handles;
    handles.swap(ctx->dirtyFallbackTextures);
    id<MTLBlitCommandEncoder> blit = nil;
    uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
    for (uint64_t texHandle : handles) {
        FlushSingleFallbackTextureLocked(ctx, texHandle, blit, nextSeq);
    }
}

void FlushDirtyFallbackForBufferLocked(DeviceContext *ctx, uint64_t bufHandle) {
    if (!ctx || ctx->dirtyFallbackTextures.empty()) return;
    if (bufHandle == 0u) {
        FlushDirtyFallbackTextureBuffersLocked(ctx);
        return;
    }
    id<MTLBlitCommandEncoder> blit = nil;
    uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
    std::vector<uint64_t> remaining;
    remaining.reserve(ctx->dirtyFallbackTextures.size());
    for (uint64_t texHandle : ctx->dirtyFallbackTextures) {
        auto tit = ctx->textures.find(texHandle);
        if (tit != ctx->textures.end() &&
            tit->second.fallbackDirtyWrite != 0u &&
            tit->second.sourceBufferHandle == bufHandle) {
            FlushSingleFallbackTextureLocked(ctx, texHandle, blit, nextSeq);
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
        bool isCacheFile =
            isStagesSpill ||
            (st.st_size >= (1ll * 1024ll * 1024ll) &&
             (endsWith(lowerPath, "guest.data") || endsWith(lowerPath, "shared.data") ||
              endsWith(lowerPath, ".mtlarchive") || isArchiveShard(lowerPath)));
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
        uint64_t maxLen = static_cast<uint64_t>([ctx->device maxBufferLength]);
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
        uint64_t maxLen = static_cast<uint64_t>([ctx->device maxBufferLength]);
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
        uint64_t completedSeq = ctx->asyncState
            ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
            : 0ull;
        bool inUse = (ctx->activeCmd != nil && rec.lastActiveCmdTag == ctx->activeCmdTag) ||
                     (rec.lastUsedCmdSeq > 0ull && completedSeq < rec.lastUsedCmdSeq);
        if (rec.heapId == 0 && rec.buffer) {
            if (inUse) {
                rbx_metal::UntrackResidencyResourceLocked(ctx, rec.buffer, rec.sizeBytes);
            } else if (@available(iOS 18.0, macOS 15.0, *)) {
                if (ctx->residencySet) {
                    const void *key = (__bridge const void *)rec.buffer;
                    auto rit = ctx->residencyRefcounts.find(key);
                    if (rit != ctx->residencyRefcounts.end()) {
                        if (rit->second > 1u) {
                            rit->second--;
                        } else {
                            ctx->residencyRefcounts.erase(rit);
                            [(id<MTLResidencySet>)ctx->residencySet removeAllocation:rec.buffer];
                            ctx->residencyPendingRemovedBytes += rec.sizeBytes;
                            ctx->residencyPendingRemovedCount++;
                        }
                    }
                }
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
                hit->second.activeAllocations--;
                if (hit->second.activeAllocations == 0 && !inUse) {
                    ReclaimExcessEmptyHeapsLocked(ctx, hit->second.heapClass);
                }
            }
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

rbx_metal_status_t rbx_metal_buffer_write(
    rbx_metal_device_t device,
    rbx_metal_buffer_t buffer,
    uint64_t offset,
    const void *src,
    uint64_t size) {
    if (!src || size == 0) return RBX_METAL_ERR_INVALID_ARG;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto it = ctx->buffers.find(buffer);
        if (it == ctx->buffers.end() || offset > it->second.sizeBytes || size > it->second.sizeBytes - offset) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        it->second.writeGeneration++;
        uint64_t completedSeq = ctx->asyncState ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire) : 0ull;
        bool bufSafeForCpuWrite = (it->second.lastActiveCmdTag != ctx->activeCmdTag) &&
                                  (completedSeq >= it->second.lastUsedCmdSeq);
        if (it->second.hostPtr && it->second.textureAliasCount == 0u && bufSafeForCpuWrite) {
            std::memcpy(static_cast<uint8_t *>(it->second.hostPtr) + offset, src, static_cast<size_t>(size));
            return RBX_METAL_OK;
        }
        @autoreleasepool {
            if (size > static_cast<uint64_t>([ctx->device maxBufferLength])) {
                return RBX_METAL_ERR_OOM;
            }

            // Non-disruptive batched preload command buffer upload when mid-render-pass and buffer is untouched in activeCmd
            bool backgrounded = ctx->asyncState && ctx->asyncState->backgrounded.load(std::memory_order_acquire);
            if ((ctx->renderEnc != nil || ctx->computeEnc != nil) &&
                it->second.lastActiveCmdTag != ctx->activeCmdTag &&
                !backgrounded &&
                ctx->queue) {
                id<MTLBuffer> preloadStaging = nil;
                uint64_t preloadOff = 0ull;
                if (size <= 1024ull * 1024ull &&
                    rbx_metal::AllocateUploadSpaceLocked(ctx, size, 16ull, &preloadStaging, &preloadOff) &&
                    preloadStaging) {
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
                }
                id<MTLBlitCommandEncoder> preloadBlit = rbx_metal::EnsurePreloadBlitEncoderLocked(ctx);
                if (preloadBlit) {
                    [preloadBlit copyFromBuffer:preloadStaging
                                   sourceOffset:static_cast<NSUInteger>(preloadOff)
                                       toBuffer:it->second.buffer
                              destinationOffset:static_cast<NSUInteger>(offset)
                                           size:static_cast<NSUInteger>(size)];
                    uint64_t boundSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
                    it->second.lastUsedCmdSeq = std::max(it->second.lastUsedCmdSeq, boundSeq);
                    it->second.lastPreloadTag = ctx->pendingPreloadTag;
                    return RBX_METAL_OK;
                }
            }

            // Deferred ordered upload via persistent write-combined ring or fallback staging buffer
            id<MTLBuffer> staging = nil;
            uint64_t stagingOff = 0ull;
            if (size <= 1024ull * 1024ull &&
                rbx_metal::AllocateUploadSpaceLocked(ctx, size, 16ull, &staging, &stagingOff) &&
                staging) {
                uint8_t *dstBase = (staging == ctx->uploadRingActive && ctx->uploadRingActivePtr)
                    ? ctx->uploadRingActivePtr
                    : static_cast<uint8_t *>([staging contents]);
                std::memcpy(dstBase + stagingOff, src, static_cast<size_t>(size));
            } else {
                staging = [ctx->device newBufferWithBytes:src
                                                  length:static_cast<NSUInteger>(size)
                                                 options:MTLResourceStorageModeShared];
                stagingOff = 0ull;
                if (!staging) return RBX_METAL_ERR_OOM;
            }
            id<MTLBlitCommandEncoder> blit = rbx_metal::EnsureBlitEncoderLocked(ctx);
            if (!blit) return RBX_METAL_ERR_INTERNAL;
            [blit copyFromBuffer:staging
                    sourceOffset:static_cast<NSUInteger>(stagingOff)
                        toBuffer:it->second.buffer
               destinationOffset:static_cast<NSUInteger>(offset)
                            size:static_cast<NSUInteger>(size)];
            it->second.lastActiveCmdTag = ctx->activeCmdTag;
            it->second.lastUsedCmdSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
            return RBX_METAL_OK;
        }
    }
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
        if (ctx->pendingPreloadCmd && it->second.lastPreloadTag == ctx->pendingPreloadTag) {
            rbx_metal::FlushPendingPreloadLocked(ctx, false);
        }
        if (ctx->lastPreloadCmd && ctx->lastPreloadCmd.status >= MTLCommandBufferStatusCompleted) {
            if (ctx->lastPreloadCmdTag > ctx->completedPreloadTag) {
                ctx->completedPreloadTag = ctx->lastPreloadCmdTag;
            }
            ctx->lastPreloadCmd = nil;
            ctx->lastPreloadCmdTag = 0ull;
        }
        if (it->second.hostPtr) {
            if (ctx->activeCmd && it->second.lastActiveCmdTag == ctx->activeCmdTag) {
                rbx_metal_status_t fst = rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
                if (fst != RBX_METAL_OK) return fst;
                id<MTLCommandBuffer> waitCmd = ctx->lastSubmittedCmd;
                if (waitCmd) {
                    rbx_metal_status_t wst = rbx_metal::WaitCommandBufferUnlocked(lock, ctx, waitCmd, "bufferReadSync");
                    if (wst != RBX_METAL_OK) return wst;
                }
                it = ctx->buffers.find(buffer);
                if (it == ctx->buffers.end() || !it->second.hostPtr ||
                    offset > it->second.sizeBytes || size > it->second.sizeBytes - offset) {
                    return RBX_METAL_ERR_INVALID_ARG;
                }
            } else {
                if (ctx->lastPreloadCmd &&
                    it->second.lastPreloadTag != 0ull &&
                    it->second.lastPreloadTag > ctx->completedPreloadTag) {
                    id<MTLCommandBuffer> preCmd = ctx->lastPreloadCmd;
                    rbx_metal_status_t pst = rbx_metal::WaitCommandBufferUnlocked(lock, ctx, preCmd, "bufferReadPreload");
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
                if (completedSeq < it->second.lastUsedCmdSeq && ctx->lastSubmittedCmd) {
                    id<MTLCommandBuffer> waitCmd = ctx->lastSubmittedCmd;
                    rbx_metal_status_t wst = rbx_metal::WaitCommandBufferUnlocked(lock, ctx, waitCmd, "bufferReadWait");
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
        if (size > static_cast<uint64_t>([ctx->device maxBufferLength])) {
            return RBX_METAL_ERR_OOM;
        }
        // Only commit activeCmd if this Private buffer was touched in the open command buffer;
        // otherwise keep activeCmd / renderEnc intact and stage via a dedicated command buffer
        // ordered serially after any previously committed queue work.
        bool usedInActive = (ctx->activeCmd != nil && it->second.lastActiveCmdTag == ctx->activeCmdTag);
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
        if (!srcBuf || !ctx->queue) {
            return RBX_METAL_ERR_INTERNAL;
        }
        id<MTLBuffer> staging = [ctx->device newBufferWithLength:static_cast<NSUInteger>(size)
                                                         options:MTLResourceStorageModeShared];
        if (!staging) return RBX_METAL_ERR_OOM;

        id<MTLCommandBuffer> readCmd = [ctx->queue commandBuffer];
        if (!readCmd) return RBX_METAL_ERR_INTERNAL;
        id<MTLBlitCommandEncoder> blit = [readCmd blitCommandEncoder];
        if (!blit) return RBX_METAL_ERR_INTERNAL;
        [blit copyFromBuffer:srcBuf
                sourceOffset:static_cast<NSUInteger>(offset)
                    toBuffer:staging
           destinationOffset:0
                        size:static_cast<NSUInteger>(size)];
        [blit endEncoding];
        [readCmd commit];
        rbx_metal_status_t wst = rbx_metal::WaitCommandBufferUnlocked(lock, ctx, readCmd, "bufferReadCopy");
        if (wst != RBX_METAL_OK) return wst;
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
        if (ctx->pendingPreloadCmd && it->second.lastPreloadTag == ctx->pendingPreloadTag) {
            rbx_metal::FlushPendingPreloadLocked(ctx, false);
        }
        if (ctx->lastPreloadCmd && ctx->lastPreloadCmd.status >= MTLCommandBufferStatusCompleted) {
            if (ctx->lastPreloadCmdTag > ctx->completedPreloadTag) {
                ctx->completedPreloadTag = ctx->lastPreloadCmdTag;
            }
            ctx->lastPreloadCmd = nil;
            ctx->lastPreloadCmdTag = 0ull;
        }

        bool inActiveCmd = (ctx->activeCmd != nil && it->second.lastActiveCmdTag == ctx->activeCmdTag);
        bool inPreload = (ctx->lastPreloadCmd != nil &&
                          it->second.lastPreloadTag != 0ull &&
                          it->second.lastPreloadTag > ctx->completedPreloadTag);
        uint64_t completedSeq = ctx->asyncState
            ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
            : 0ull;
        bool inFlightSubmitted = (completedSeq < it->second.lastUsedCmdSeq && ctx->lastSubmittedCmd != nil);

        if (!inActiveCmd && !inPreload && !inFlightSubmitted) {
            if (out_waited) *out_waited = 0u;
            return RBX_METAL_OK;
        }

        if (inActiveCmd) {
            rbx_metal_status_t fst = rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
            if (fst != RBX_METAL_OK) return fst;
            id<MTLCommandBuffer> waitCmd = ctx->lastSubmittedCmd;
            if (waitCmd) {
                rbx_metal_status_t wst = rbx_metal::WaitCommandBufferUnlocked(lock, ctx, waitCmd, "bufferEnsureIdleActive");
                if (wst != RBX_METAL_OK) return wst;
            }
        } else {
            if (inPreload && ctx->lastPreloadCmd) {
                id<MTLCommandBuffer> preCmd = ctx->lastPreloadCmd;
                rbx_metal_status_t pst = rbx_metal::WaitCommandBufferUnlocked(lock, ctx, preCmd, "bufferEnsureIdlePreload");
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
            if (completedSeq < it->second.lastUsedCmdSeq && ctx->lastSubmittedCmd) {
                id<MTLCommandBuffer> waitCmd = ctx->lastSubmittedCmd;
                rbx_metal_status_t wst = rbx_metal::WaitCommandBufferUnlocked(lock, ctx, waitCmd, "bufferEnsureIdleWait");
                if (wst != RBX_METAL_OK) return wst;
            }
        }

        if (out_waited) *out_waited = 1u;
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_buffer_copy(
    rbx_metal_device_t device,
    rbx_metal_buffer_t src,
    uint64_t src_offset,
    rbx_metal_buffer_t dst,
    uint64_t dst_offset,
    uint64_t size) {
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
        uint64_t completedSeq = ctx->asyncState
            ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
            : 0ull;
        bool preloadIdleSrc =
            (!ctx->pendingPreloadCmd || sit->second.lastPreloadTag != ctx->pendingPreloadTag) &&
            (!ctx->lastPreloadCmd || sit->second.lastPreloadTag <= ctx->completedPreloadTag);
        bool preloadIdleDst =
            (!ctx->pendingPreloadCmd || dit->second.lastPreloadTag != ctx->pendingPreloadTag) &&
            (!ctx->lastPreloadCmd || dit->second.lastPreloadTag <= ctx->completedPreloadTag);
        if (ctx->dirtyFallbackTextures.empty() &&
            sit->second.hostPtr && dit->second.hostPtr &&
            sit->second.textureAliasCount == 0u && dit->second.textureAliasCount == 0u &&
            sit->second.lastActiveCmdTag != ctx->activeCmdTag &&
            dit->second.lastActiveCmdTag != ctx->activeCmdTag &&
            completedSeq >= sit->second.lastUsedCmdSeq &&
            completedSeq >= dit->second.lastUsedCmdSeq &&
            preloadIdleSrc && preloadIdleDst) {
            std::memmove(
                static_cast<uint8_t *>(dit->second.hostPtr) + dst_offset,
                static_cast<const uint8_t *>(sit->second.hostPtr) + src_offset,
                static_cast<size_t>(size));
            dit->second.writeGeneration++;
            return RBX_METAL_OK;
        }
        @autoreleasepool {
            rbx_metal::FlushDirtyFallbackForBufferLocked(ctx, src);
            if (dst != src) {
                rbx_metal::FlushDirtyFallbackForBufferLocked(ctx, dst);
            }
            sit = ctx->buffers.find(src);
            dit = ctx->buffers.find(dst);
            if (sit == ctx->buffers.end() || dit == ctx->buffers.end()) {
                return RBX_METAL_ERR_INVALID_ARG;
            }
            if (sit->second.buffer == dit->second.buffer &&
                src_offset < dst_offset + size &&
                dst_offset < src_offset + size) {
                if (src_offset == dst_offset) {
                    return RBX_METAL_OK;
                }
                if (size > static_cast<uint64_t>([ctx->device maxBufferLength])) {
                    return RBX_METAL_ERR_OOM;
                }
                id<MTLBuffer> staging = [ctx->device newBufferWithLength:static_cast<NSUInteger>(size)
                                                                 options:MTLResourceStorageModePrivate];
                if (!staging) return RBX_METAL_ERR_OOM;
                id<MTLBlitCommandEncoder> blit = rbx_metal::EnsureBlitEncoderLocked(ctx);
                if (!blit) return RBX_METAL_ERR_INTERNAL;
                [blit copyFromBuffer:sit->second.buffer
                        sourceOffset:static_cast<NSUInteger>(src_offset)
                            toBuffer:staging
                   destinationOffset:0
                                size:static_cast<NSUInteger>(size)];
                [blit copyFromBuffer:staging
                        sourceOffset:0
                            toBuffer:dit->second.buffer
                   destinationOffset:static_cast<NSUInteger>(dst_offset)
                                size:static_cast<NSUInteger>(size)];
                uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
                sit->second.lastActiveCmdTag = ctx->activeCmdTag;
                sit->second.lastUsedCmdSeq = nextSeq;
                dit->second.lastActiveCmdTag = ctx->activeCmdTag;
                dit->second.lastUsedCmdSeq = nextSeq;
                dit->second.writeGeneration++;
                return RBX_METAL_OK;
            }
            id<MTLBlitCommandEncoder> blit = rbx_metal::EnsureBlitEncoderLocked(ctx);
            if (!blit) return RBX_METAL_ERR_INTERNAL;
            [blit copyFromBuffer:sit->second.buffer
                    sourceOffset:static_cast<NSUInteger>(src_offset)
                        toBuffer:dit->second.buffer
               destinationOffset:static_cast<NSUInteger>(dst_offset)
                            size:static_cast<NSUInteger>(size)];
            uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
            sit->second.lastActiveCmdTag = ctx->activeCmdTag;
            sit->second.lastUsedCmdSeq = nextSeq;
            dit->second.lastActiveCmdTag = ctx->activeCmdTag;
            dit->second.lastUsedCmdSeq = nextSeq;
            dit->second.writeGeneration++;
            return RBX_METAL_OK;
        }
    }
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
        uint8_t byteVal = static_cast<uint8_t>(value & 0xFFu);
        bool allSameByte = ((value >> 8) & 0xFFu) == byteVal &&
                           ((value >> 16) & 0xFFu) == byteVal &&
                           ((value >> 24) & 0xFFu) == byteVal;
        if (allSameByte) {
            id<MTLBlitCommandEncoder> blit = rbx_metal::EnsureBlitEncoderLocked(ctx);
            if (!blit) return RBX_METAL_ERR_INTERNAL;
            [blit fillBuffer:it->second.buffer
                       range:NSMakeRange(static_cast<NSUInteger>(offset), static_cast<NSUInteger>(size))
                       value:byteVal];
            it->second.writeGeneration++;
            it->second.lastActiveCmdTag = ctx->activeCmdTag;
            it->second.lastUsedCmdSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
            return RBX_METAL_OK;
        }

        // General 32-bit pattern fill staged cleanly onto upload ring / activeCmd.
        if (size > static_cast<uint64_t>([ctx->device maxBufferLength])) {
            return RBX_METAL_ERR_OOM;
        }
        id<MTLBuffer> staging = nil;
        uint64_t stagingOff = 0ull;
        if (size <= 1024ull * 1024ull &&
            rbx_metal::AllocateUploadSpaceLocked(ctx, size, 16ull, &staging, &stagingOff) &&
            staging) {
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
        }
        id<MTLBlitCommandEncoder> blit = rbx_metal::EnsureBlitEncoderLocked(ctx);
        if (!blit) return RBX_METAL_ERR_INTERNAL;
        [blit copyFromBuffer:staging
                sourceOffset:static_cast<NSUInteger>(stagingOff)
                    toBuffer:it->second.buffer
           destinationOffset:static_cast<NSUInteger>(offset)
                        size:static_cast<NSUInteger>(size)];
        it->second.writeGeneration++;
        it->second.lastActiveCmdTag = ctx->activeCmdTag;
        it->second.lastUsedCmdSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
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
        if (dispatchCount == 0ull) {
            return RBX_METAL_OK;
        }
        if (!ctx->convertIndicesPso) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }
        id<MTLComputeCommandEncoder> enc = rbx_metal::EnsureComputeEncoderLocked(ctx);
        if (!enc) return RBX_METAL_ERR_INTERNAL;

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

        [enc setComputePipelineState:ctx->convertIndicesPso];
        [enc setBuffer:sit->second.buffer offset:static_cast<NSUInteger>(srcAligned) atIndex:0];
        [enc setBuffer:dit->second.buffer offset:static_cast<NSUInteger>(dstAligned) atIndex:1];
        [enc setBytes:&u length:sizeof(u) atIndex:2];
        NSUInteger tgW = std::min<NSUInteger>(std::max<NSUInteger>(1u, [ctx->convertIndicesPso maxTotalThreadsPerThreadgroup]), 64u);
        [enc dispatchThreads:MTLSizeMake(static_cast<NSUInteger>(dispatchCount), 1u, 1u)
            threadsPerThreadgroup:MTLSizeMake(tgW, 1u, 1u)];
        ctx->boundComputePso = nil;
        ctx->boundComputeBufMask &= ~0x7u;

        uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
        sit->second.lastActiveCmdTag = ctx->activeCmdTag;
        sit->second.lastUsedCmdSeq = nextSeq;
        dit->second.lastActiveCmdTag = ctx->activeCmdTag;
        dit->second.lastUsedCmdSeq = nextSeq;
        dit->second.writeGeneration++;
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

    MTLPixelFormat mtlFmt = rbx_metal::ToMetalPixelFormat(desc->pixel_format);
    if (mtlFmt == MTLPixelFormatInvalid) {
        return RBX_METAL_ERR_UNSUPPORTED;
    }

    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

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

        uint64_t estimatedBytes = rbx_metal::EstimateTextureBytes(*desc);
        id<MTLTexture> texture = nil;
        uint64_t heapId = 0;

        bool canHeap = desc->allow_heap_suballoc &&
                       effectiveStorage == RBX_METAL_STORAGE_PRIVATE &&
                       effSamples == 1u &&
                       !(effTexType == RBX_METAL_TEX_3D && rbx_metal::IsCompressedPixelFormat(desc->pixel_format)) &&
                       !rbx_metal::IsDepthOrStencilPixelFormat(desc->pixel_format);
        if (canHeap) {
            bool isAstc = rbx_metal::IsAstcPixelFormat(desc->pixel_format);
            uint64_t limit = isAstc ? rbx_metal::kAstcPrivateTextureMaxBytes : rbx_metal::kSmallPrivateTextureMaxBytes;
            if (estimatedBytes <= limit) {
                MTLSizeAndAlign sa{0, 0};
                @try {
                    sa = [ctx->device heapTextureSizeAndAlignWithDescriptor:tdesc];
                } @catch (NSException *) {
                    sa = {0, 0};
                }
                if (sa.size > 0u) {
                    id<MTLHeap> heap = EnsureHeapLocked(
                        ctx,
                        isAstc ? rbx_metal::HeapClass::AstcPrivateTexture : rbx_metal::HeapClass::SmallPrivateTexture,
                        static_cast<uint64_t>(sa.size),
                        static_cast<uint64_t>(sa.align),
                        isAstc ? rbx_metal::kAstcPrivateTextureHeapBytes : rbx_metal::kSmallPrivateTextureHeapBytes,
                        MTLStorageModePrivate,
                        &heapId);
                    if (heap) {
                        @try {
                            texture = [heap newTextureWithDescriptor:tdesc];
                        } @catch (NSException *) {
                            texture = nil;
                        }
                        if (!texture) heapId = 0;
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

        rbx_metal::TextureRecord rec;
        rec.texture = texture;
        rec.sampledTexture = texture;
        rec.estimatedBytes = estimatedBytes;
        rec.gpuResourceId = (effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS) ? 0ull : ResourceIdToU64([texture gpuResourceID]);
        rec.sampledGpuResourceId = rec.gpuResourceId;
        rec.effectiveStorage = effectiveStorage;
        rec.width = effW;
        rec.height = effH;
        rec.pixelFormat = desc->pixel_format;
        rec.heapId = heapId;
        rec.residencyTracked = trackedResidency;
        rec.isAlias = 0;
        uint64_t handle = ctx->textures.insert(std::move(rec));

        if (effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS) {
            ctx->texturesMemorylessVirtualBytes += estimatedBytes;
            ctx->texturesMemorylessCount++;
        } else {
            ctx->texturesPrivateBytes += estimatedBytes;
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
    MTLPixelFormat viewFmt = rbx_metal::ToMetalPixelFormat(desc->pixel_format);
    if (viewFmt == MTLPixelFormatInvalid) {
        return RBX_METAL_ERR_UNSUPPORTED;
    }

    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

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
        uint32_t srcEffectiveStorage = it->second.effectiveStorage;
        if (srcEffectiveStorage != RBX_METAL_STORAGE_MEMORYLESS &&
            it->second.heapId == 0 &&
            it->second.residencyTracked) {
            id<MTLTexture> resRoot = [identityView parentTexture] ? [identityView parentTexture] : identityView;
            while (id<MTLTexture> parent = [resRoot parentTexture]) {
                resRoot = parent;
            }
            rbx_metal::TrackResidencyResourceLocked(ctx, resRoot);
            trackedViewRes = true;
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
        rec.heapId = 0;
        rec.parentTexHandle = desc->source_texture;
        rec.residencyTracked = trackedViewRes;
        rec.isAlias = 1;
        uint64_t handle = ctx->textures.insert(std::move(rec));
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
    MTLPixelFormat mtlFmt = rbx_metal::ToMetalPixelFormat(pixel_format);
    if (mtlFmt == MTLPixelFormatInvalid) {
        return RBX_METAL_ERR_UNSUPPORTED;
    }

    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto it = ctx->buffers.find(buffer);
        if (it == ctx->buffers.end() || !it->second.buffer || offset >= it->second.sizeBytes) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        id<MTLBuffer> mtlBuf = it->second.buffer;
        id<MTLTexture> tex = nil;
        id<MTLBuffer> ownedBackingBuf = nil;
        uint8_t isAlias = 0;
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
            uint64_t maxBufLen = static_cast<uint64_t>([ctx->device maxBufferLength]);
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
                    if (tex) isAlias = 1;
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
                for (size_t pi = 0; pi < ctx->tboFallbackPool.size(); ++pi) {
                    const auto &cand = ctx->tboFallbackPool[pi];
                    if (cand.buffer && cand.retireSeq <= completedSeq &&
                        cand.sizeBytes >= alignedSize && cand.sizeBytes <= alignedSize * 2ull) {
                        alignedBuf = cand.buffer;
                        reusedFromPool = true;
                        ctx->tboFallbackPoolBytes -= std::min(ctx->tboFallbackPoolBytes, cand.sizeBytes);
                        ctx->tboFallbackPool.erase(ctx->tboFallbackPool.begin() + static_cast<ptrdiff_t>(pi));
                        break;
                    }
                }
                if (!alignedBuf) {
                    alignedBuf = [ctx->device newBufferWithLength:static_cast<NSUInteger>(alignedSize)
                                                          options:MTLResourceStorageModePrivate];
                }
                if (alignedBuf) {
                    uint64_t byteSpan = std::min<uint64_t>(copySpan, alignedSize);
                    if (byteSpan > 0ull) {
                        bool backgrounded = ctx->asyncState && ctx->asyncState->backgrounded.load(std::memory_order_acquire);
                        id<MTLBlitCommandEncoder> blit = nil;
                        if ((ctx->renderEnc != nil || ctx->computeEnc != nil) &&
                            it->second.lastActiveCmdTag != ctx->activeCmdTag &&
                            !backgrounded &&
                            ctx->queue) {
                            blit = rbx_metal::EnsurePreloadBlitEncoderLocked(ctx);
                            if (blit) {
                                usedFallbackPreload = true;
                                it->second.lastPreloadTag = ctx->pendingPreloadTag;
                            }
                        }
                        if (!blit) {
                            blit = rbx_metal::EnsureBlitEncoderLocked(ctx);
                        }
                        if (blit) {
                            [blit copyFromBuffer:mtlBuf
                                    sourceOffset:static_cast<NSUInteger>(offset)
                                        toBuffer:alignedBuf
                               destinationOffset:0
                                            size:static_cast<NSUInteger>(byteSpan)];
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
                        if (!reusedFromPool) {
                            rbx_metal::TrackResidencyResourceLocked(ctx, alignedBuf);
                        }
                        trackedSourceSize = byteSpan;
                        isTbFallback = 1u;
                    } else {
                        uint64_t abLen = static_cast<uint64_t>([alignedBuf length]);
                        if (abLen <= rbx_metal::kMaxTboFallbackSingleBufferBytes &&
                            ctx->tboFallbackPool.size() < rbx_metal::kMaxTboFallbackPoolBuffers &&
                            ctx->tboFallbackPoolBytes + abLen <= rbx_metal::kMaxTboFallbackPoolBytes) {
                            if (!reusedFromPool) {
                                rbx_metal::TrackResidencyResourceLocked(ctx, alignedBuf);
                            }
                            ctx->tboFallbackPool.push_back(rbx_metal::PooledBackingBuffer{
                                alignedBuf,
                                abLen,
                                ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u});
                            ctx->tboFallbackPoolBytes += abLen;
                        } else if (reusedFromPool) {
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
                    id<MTLBlitCommandEncoder> blit = rbx_metal::EnsureBlitEncoderLocked(ctx);
                    if (blit) {
                        [blit copyFromBuffer:mtlBuf
                                sourceOffset:static_cast<NSUInteger>(offset)
                           sourceBytesPerRow:bytes_per_row
                         sourceBytesPerImage:0
                                  sourceSize:MTLSizeMake(effW, effH, 1)
                                   toTexture:tex
                            destinationSlice:0
                            destinationLevel:0
                           destinationOrigin:MTLOriginMake(0, 0, 0)];
                        trackedSourceSize = neededBytes;
                    }
                }
            }
        }
        if (!tex) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }

        bool trackedTexRes = false;
        if (ownedBackingBuf) {
            trackedTexRes = true;
        } else if (!isAlias) {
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
        rec.estimatedBytes = isAlias ? 0 : static_cast<uint64_t>(bytes_per_row) * height;
        rec.gpuResourceId = ResourceIdToU64([tex gpuResourceID]);
        rec.sampledGpuResourceId = rec.gpuResourceId;
        rec.effectiveStorage = RBX_METAL_STORAGE_PRIVATE;
        rec.width = static_cast<uint32_t>([tex width]);
        rec.height = static_cast<uint32_t>([tex height]);
        rec.pixelFormat = pixel_format;
        rec.heapId = 0;
        rec.residencyTracked = trackedTexRes;
        rec.isAlias = isAlias;
        rec.sourceBufferHandle = buffer;
        if (!isAlias && trackedSourceSize > 0ull) {
            rec.sourceBufferOffset = offset;
            rec.sourceBufferSize = trackedSourceSize;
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
        uint64_t handle = ctx->textures.insert(std::move(rec));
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
        if (ctx->pendingPreloadCmd) {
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
        if (rec.isAlias && rec.sourceBufferHandle != 0u) {
            auto bit = ctx->buffers.find(rec.sourceBufferHandle);
            if (bit != ctx->buffers.end() && bit->second.textureAliasCount > 0u) {
                bit->second.textureAliasCount--;
            }
        }
        uint64_t completedSeq = ctx->asyncState
            ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
            : 0ull;
        bool texInActive = (ctx->activeCmd != nil) &&
            ((rec.lastActiveCmdTag == ctx->activeCmdTag) ||
             (rec.texture && ctx->activeCmdTextures.count((__bridge const void *)rec.texture) > 0u));
        bool inUse = texInActive || (rec.lastUsedCmdSeq > 0ull && completedSeq < rec.lastUsedCmdSeq);

        if (rec.backingBuffer) {
            if (rec.fallbackBackingSize > 0ull &&
                rec.fallbackBackingSize <= rbx_metal::kMaxTboFallbackSingleBufferBytes &&
                ctx->tboFallbackPool.size() < rbx_metal::kMaxTboFallbackPoolBuffers &&
                ctx->tboFallbackPoolBytes + rec.fallbackBackingSize <= rbx_metal::kMaxTboFallbackPoolBytes) {
                uint64_t retireSeq = inUse ? (ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u) : 0ull;
                ctx->tboFallbackPool.push_back(rbx_metal::PooledBackingBuffer{
                    rec.backingBuffer, rec.fallbackBackingSize, retireSeq});
                ctx->tboFallbackPoolBytes += rec.fallbackBackingSize;
            } else {
                uint64_t backingBytes = rec.fallbackBackingSize > 0ull ? rec.fallbackBackingSize : rec.estimatedBytes;
                rbx_metal::UntrackResidencyResourceLocked(ctx, rec.backingBuffer, backingBytes);
                if (inUse) {
                    rbx_metal::DeferObjectRetirementLocked(ctx, rec.backingBuffer);
                }
            }
        } else if (rec.residencyTracked && rec.heapId == 0 && rec.effectiveStorage != RBX_METAL_STORAGE_MEMORYLESS && rec.texture) {
            id<MTLTexture> resRoot = [rec.texture parentTexture] ? [rec.texture parentTexture] : rec.texture;
            while (id<MTLTexture> parent = [resRoot parentTexture]) {
                resRoot = parent;
            }
            if (inUse) {
                rbx_metal::UntrackResidencyResourceLocked(ctx, resRoot, rec.estimatedBytes);
            } else if (@available(iOS 18.0, macOS 15.0, *)) {
                if (ctx->residencySet) {
                    const void *key = (__bridge const void *)resRoot;
                    auto rit = ctx->residencyRefcounts.find(key);
                    if (rit != ctx->residencyRefcounts.end()) {
                        if (rit->second > 1u) {
                            rit->second--;
                        } else {
                            ctx->residencyRefcounts.erase(rit);
                            [(id<MTLResidencySet>)ctx->residencySet removeAllocation:resRoot];
                            ctx->residencyPendingRemovedBytes += rec.estimatedBytes;
                            ctx->residencyPendingRemovedCount++;
                            if (ctx->residencyPendingRemovedBytes >= (8ull * 1024ull * 1024ull) ||
                                ctx->residencyPendingRemovedCount >= 128u) {
                                rbx_metal::CommitResidencyIfNeededLocked(ctx, false);
                            }
                        }
                    }
                }
            }
        }
        if (inUse) {
            if (rec.texture) {
                rbx_metal::DeferObjectRetirementLocked(ctx, rec.texture);
            }
            if (rec.sampledTexture && rec.sampledTexture != rec.texture) {
                rbx_metal::DeferObjectRetirementLocked(ctx, rec.sampledTexture);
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
        if (rec.inBindlessArray != 0u) {
            rbx_metal::ScrubDestroyedTextureFromResourceArraysLocked(ctx, texture);
        }
        if (rec.effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS) {
            ctx->texturesMemorylessVirtualBytes -= std::min(ctx->texturesMemorylessVirtualBytes, rec.estimatedBytes);
            if (ctx->texturesMemorylessCount > 0) ctx->texturesMemorylessCount--;
        } else if (!rec.isAlias) {
            ctx->texturesPrivateBytes -= std::min(ctx->texturesPrivateBytes, rec.estimatedBytes);
            if (ctx->texturesPrivateCount > 0) ctx->texturesPrivateCount--;
        }
        if (rec.countedAsSourceBufTexture != 0u && ctx->liveNonAliasSourceBufTextures > 0u) {
            ctx->liveNonAliasSourceBufTextures--;
        }
        if (rec.heapId != 0) {
            auto hit = ctx->heaps.find(rec.heapId);
            if (hit != ctx->heaps.end() && hit->second.activeAllocations > 0) {
                uint64_t holdSeq = inUse
                    ? (ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u)
                    : rec.lastUsedCmdSeq;
                hit->second.lastUsedCmdSeq = std::max(hit->second.lastUsedCmdSeq, holdSeq);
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
        auto it = ctx->textures.find(texture);
        if (it == ctx->textures.end() || !it->second.texture) return RBX_METAL_ERR_INVALID_ARG;
        if (ctx->pendingPreloadCmd && it->second.lastPreloadTag == ctx->pendingPreloadTag) {
            rbx_metal::FlushPendingPreloadLocked(ctx, false);
            it = ctx->textures.find(texture);
            if (it == ctx->textures.end() || !it->second.texture) return RBX_METAL_ERR_INVALID_ARG;
        }
        if (it->second.effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }

        id<MTLTexture> dstTex = it->second.texture;
        MTLTextureType dstType = [dstTex textureType];
        if (dstType == MTLTextureTypeTextureBuffer) {
            id<MTLBuffer> tbBuf = [dstTex buffer];
            if (!tbBuf) return RBX_METAL_ERR_UNSUPPORTED;
            NSUInteger tbOff = [dstTex bufferOffset];
            NSUInteger tbLen = [tbBuf length];
            if (tbOff >= tbLen) return RBX_METAL_ERR_INVALID_ARG;
            uint64_t span = std::min<uint64_t>(pixel_bytes, static_cast<uint64_t>(tbLen - tbOff));
            id<MTLBuffer> staging = nil;
            uint64_t stagingOff = 0ull;
            if (span <= 1024ull * 1024ull &&
                rbx_metal::AllocateUploadSpaceLocked(ctx, span, 16ull, &staging, &stagingOff) &&
                staging) {
                std::memcpy(static_cast<uint8_t *>([staging contents]) + stagingOff, pixels, static_cast<size_t>(span));
            } else {
                staging = [ctx->device newBufferWithBytes:pixels
                                                  length:static_cast<NSUInteger>(span)
                                                 options:MTLResourceStorageModeShared];
                stagingOff = 0ull;
                if (!staging) return RBX_METAL_ERR_OOM;
            }
            id<MTLBlitCommandEncoder> blit = rbx_metal::EnsureBlitEncoderLocked(ctx);
            if (!blit) return RBX_METAL_ERR_INTERNAL;
            [blit copyFromBuffer:staging
                    sourceOffset:static_cast<NSUInteger>(stagingOff)
                        toBuffer:tbBuf
               destinationOffset:tbOff
                            size:static_cast<NSUInteger>(span)];
            it->second.lastActiveCmdTag = ctx->activeCmdTag;
            it->second.lastUsedCmdSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
            if (it->second.sourceBufferHandle != 0u) {
                if (it->second.isAlias != 0u) {
                    auto bit = ctx->buffers.find(it->second.sourceBufferHandle);
                    if (bit != ctx->buffers.end()) {
                        bit->second.writeGeneration++;
                    }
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
        bool usedInActiveCmd = (it->second.lastActiveCmdTag == ctx->activeCmdTag);
        if (!usedInActiveCmd && it->second.parentTexHandle != 0u) {
            auto pit = ctx->textures.find(it->second.parentTexHandle);
            if (pit != ctx->textures.end() && pit->second.lastActiveCmdTag == ctx->activeCmdTag) {
                usedInActiveCmd = true;
            }
        }
        if (!usedInActiveCmd) {
            if (ctx->activeCmdTextures.find((__bridge const void *)dstTex) != ctx->activeCmdTextures.end()) {
                usedInActiveCmd = true;
            } else if (id<MTLTexture> parent = [dstTex parentTexture]) {
                if (ctx->activeCmdTextures.find((__bridge const void *)parent) != ctx->activeCmdTextures.end()) {
                    usedInActiveCmd = true;
                }
            }
        }
        bool backgrounded = ctx->asyncState && ctx->asyncState->backgrounded.load(std::memory_order_acquire);
        bool canPreload = (ctx->renderEnc != nil) &&
                          (it->second.isAlias == 0u) &&
                          !usedInActiveCmd &&
                          !backgrounded &&
                          (ctx->queue != nil);
        MTLPixelFormat mtlFmt = [dstTex pixelFormat];
        if (!is1D &&
            (it->second.pixelFormat == RBX_METAL_FMT_D24_UNORM_S8 ||
             it->second.pixelFormat == RBX_METAL_FMT_D32_FLOAT_S8) &&
            mtlFmt == MTLPixelFormatDepth32Float_Stencil8) {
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
            uint64_t maxBufLen = static_cast<uint64_t>([ctx->device maxBufferLength]);
            if (dTotal == 0ull || sTotal == 0ull || dTotal > maxBufLen || sTotal > maxBufLen) {
                return RBX_METAL_ERR_OOM;
            }
            id<MTLBuffer> dStaging = [ctx->device newBufferWithLength:static_cast<NSUInteger>(dTotal)
                                                             options:MTLResourceStorageModeShared];
            id<MTLBuffer> sStaging = [ctx->device newBufferWithLength:static_cast<NSUInteger>(sTotal)
                                                             options:MTLResourceStorageModeShared];
            if (!dStaging || !sStaging) return RBX_METAL_ERR_OOM;

            const uint8_t *srcBase = static_cast<const uint8_t *>(pixels);
            uint8_t *dDst = static_cast<uint8_t *>([dStaging contents]);
            uint8_t *sDst = static_cast<uint8_t *>([sStaging contents]);
            std::memset(dDst, 0, static_cast<size_t>(dTotal));
            std::memset(sDst, 0, static_cast<size_t>(sTotal));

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
            id<MTLBlitCommandEncoder> targetBlit = nil;
            id<MTLCommandBuffer> preloadCmd = nil;
            if (canPreload) {
                preloadCmd = [ctx->queue commandBuffer];
                targetBlit = preloadCmd ? [preloadCmd blitCommandEncoder] : nil;
            }
            if (!targetBlit) {
                preloadCmd = nil;
                targetBlit = rbx_metal::EnsureBlitEncoderLocked(ctx);
                if (!targetBlit) return RBX_METAL_ERR_INTERNAL;
            }
            [targetBlit copyFromBuffer:dStaging
                          sourceOffset:0
                     sourceBytesPerRow:static_cast<NSUInteger>(dBpr)
                   sourceBytesPerImage:dImgStride
                            sourceSize:MTLSizeMake(width, effH, depth)
                             toTexture:dstTex
                      destinationSlice:slice
                      destinationLevel:mip_level
                     destinationOrigin:MTLOriginMake(x, effY, z)
                               options:MTLBlitOptionDepthFromDepthStencil];
            [targetBlit copyFromBuffer:sStaging
                          sourceOffset:0
                     sourceBytesPerRow:static_cast<NSUInteger>(sBpr)
                   sourceBytesPerImage:sImgStride
                            sourceSize:MTLSizeMake(width, effH, depth)
                             toTexture:dstTex
                      destinationSlice:slice
                      destinationLevel:mip_level
                     destinationOrigin:MTLOriginMake(x, effY, z)
                               options:MTLBlitOptionStencilFromDepthStencil];
            if (preloadCmd) {
                [targetBlit endEncoding];
                uint64_t preloadSeq = 0;
                rbx_metal::CommitPreloadCommandBufferLocked(ctx, preloadCmd, &preloadSeq);
                it->second.lastUsedCmdSeq = std::max(it->second.lastUsedCmdSeq, preloadSeq);
            } else {
                it->second.lastActiveCmdTag = ctx->activeCmdTag;
                it->second.lastUsedCmdSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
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
        uint64_t maxBufLen = static_cast<uint64_t>([ctx->device maxBufferLength]);
        if (requiredBytes == 0ull || requiredBytes > maxBufLen || effBpr > 32767ull * blockBytes) {
            return RBX_METAL_ERR_OOM;
        }

        id<MTLBuffer> staging = nil;
        uint64_t stagingOff = 0ull;
        if (requiredBytes <= 1024ull * 1024ull &&
            rbx_metal::AllocateUploadSpaceLocked(ctx, requiredBytes, std::max<uint64_t>(rowAlign, 16ull), &staging, &stagingOff) &&
            staging) {
            // Allocated inside persistent write-combined upload ring.
        } else {
            staging = [ctx->device newBufferWithLength:static_cast<NSUInteger>(requiredBytes)
                                               options:MTLResourceStorageModeShared];
            stagingOff = 0ull;
            if (!staging) return RBX_METAL_ERR_OOM;
        }
        uint8_t *dstPtr = static_cast<uint8_t *>([staging contents]) + stagingOff;

        if (is1D || (effBpr == bytes_per_row && (effBpi == 0ull || effBpi == bytes_per_image))) {
            uint64_t copyLen = std::min<uint64_t>(pixel_bytes, requiredBytes);
            std::memcpy(dstPtr, pixels, static_cast<size_t>(copyLen));
            if (copyLen < requiredBytes) {
                std::memset(dstPtr + copyLen, 0, static_cast<size_t>(requiredBytes - copyLen));
            }
        } else {
            std::memset(dstPtr, 0, static_cast<size_t>(requiredBytes));
            const uint8_t *srcPtr = static_cast<const uint8_t *>(pixels);
            uint64_t srcRowBytes = bytes_per_row;
            uint64_t srcSliceStride = bytes_per_image > 0u ? static_cast<uint64_t>(bytes_per_image) : (srcRowBytes * numRows);
            uint64_t copyPerRow = std::min<uint64_t>(srcRowBytes, effBpr);
            uint64_t dstSliceStride = (effBpi > 0ull) ? effBpi : (effBpr * numRows);
            for (uint32_t d = 0u; d < depth; ++d) {
                uint64_t srcSliceOff = static_cast<uint64_t>(d) * srcSliceStride;
                uint64_t dstSliceOff = static_cast<uint64_t>(d) * dstSliceStride;
                if (srcSliceOff >= pixel_bytes) break;
                for (uint64_t r = 0ull; r < numRows; ++r) {
                    uint64_t srcOff = srcSliceOff + r * srcRowBytes;
                    if (srcOff >= pixel_bytes) break;
                    uint64_t avail = std::min<uint64_t>(copyPerRow, pixel_bytes - srcOff);
                    std::memcpy(dstPtr + dstSliceOff + r * effBpr, srcPtr + srcOff, static_cast<size_t>(avail));
                }
            }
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
        id<MTLBlitCommandEncoder> blit = nil;
        if (canPreload) {
            blit = rbx_metal::EnsurePreloadBlitEncoderLocked(ctx);
            usedPreload = (blit != nil);
        }
        if (!blit) {
            blit = rbx_metal::EnsureBlitEncoderLocked(ctx);
            if (!blit) return RBX_METAL_ERR_INTERNAL;
        }
        [blit copyFromBuffer:staging
                sourceOffset:static_cast<NSUInteger>(stagingOff)
           sourceBytesPerRow:bpr
         sourceBytesPerImage:imgStride
                  sourceSize:MTLSizeMake(width, effH, depth)
                   toTexture:dstTex
            destinationSlice:slice
            destinationLevel:mip_level
           destinationOrigin:MTLOriginMake(x, effY, z)
                     options:blitOpts];
        uint64_t boundSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
        if (usedPreload) {
            it->second.lastUsedCmdSeq = std::max(it->second.lastUsedCmdSeq, boundSeq);
            it->second.lastPreloadTag = ctx->pendingPreloadTag;
        } else {
            it->second.lastActiveCmdTag = ctx->activeCmdTag;
            it->second.lastUsedCmdSeq = boundSeq;
            rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, dstTex);
        }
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
        if (ctx->pendingPreloadCmd) {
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
        if (!rbx_metal::GetPixelFormatBlockLayout(it->second.pixelFormat, blockW, blockH, blockBytes) || blockBytes == 0u) {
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
        bool usedInActiveCmd = (it->second.lastActiveCmdTag == ctx->activeCmdTag);
        if (!usedInActiveCmd && it->second.parentTexHandle != 0u) {
            auto pit = ctx->textures.find(it->second.parentTexHandle);
            if (pit != ctx->textures.end() && pit->second.lastActiveCmdTag == ctx->activeCmdTag) {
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
        bool needDedicatedCmd = (ctx->activeCmd != nil) &&
                                !usedInActiveCmd &&
                                !backgrounded &&
                                (ctx->queue != nil);
        id<MTLCommandBuffer> dedicatedCmd = nil;
        auto getReadbackCmd = [&]() -> id<MTLCommandBuffer> {
            if (needDedicatedCmd) {
                if (!dedicatedCmd) dedicatedCmd = [ctx->queue commandBuffer];
                return dedicatedCmd;
            }
            rbx_metal::EndActiveEncodersLocked(ctx);
            return rbx_metal::EnsureCommandBufferLocked(ctx);
        };
        auto finishReadbackCmd = [&]() -> rbx_metal_status_t {
            if (dedicatedCmd) {
                [dedicatedCmd commit];
                return rbx_metal::WaitCommandBufferUnlocked(lock, ctx, dedicatedCmd, "readbackCmd");
            }
            rbx_metal_status_t fst = rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
            if (fst != RBX_METAL_OK) return fst;
            if (ctx->lastPreloadCmd) {
                rbx_metal_status_t pst = rbx_metal::WaitCommandBufferUnlocked(lock, ctx, ctx->lastPreloadCmd, "readbackPreload");
                if (pst != RBX_METAL_OK) return pst;
            }
            if (ctx->lastSubmittedCmd) {
                return rbx_metal::WaitCommandBufferUnlocked(lock, ctx, ctx->lastSubmittedCmd, "readbackCmd");
            }
            return RBX_METAL_OK;
        };

        uint32_t effMip = mip_level;
        uint32_t effSlice = slice;
        if ([srcTex sampleCount] > 1u) {
            if (rbx_metal::IsIntegerPixelFormat(it->second.pixelFormat) ||
                (srcType != MTLTextureType2DMultisample && srcType != MTLTextureType2DMultisampleArray)) {
                return RBX_METAL_ERR_UNSUPPORTED;
            }
            id<MTLTexture> msView = srcTex;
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
            }
            bool isDepthMs = rbx_metal::HasDepthAspect(it->second.pixelFormat);
            MTLPixelFormat resolveFmt = [srcTex pixelFormat];
            MTLPixelFormat stencilFmt =
                (isDepthMs && rbx_metal::HasStencilAspect(it->second.pixelFormat)) ? resolveFmt : MTLPixelFormatInvalid;
            id<MTLRenderPipelineState> resolvePso =
                rbx_metal::GetOrCreateBlitPipelineExLocked(ctx, isDepthMs ? 3u : 1u, resolveFmt, stencilFmt, 1u);
            if (!resolvePso) return RBX_METAL_ERR_UNSUPPORTED;

            id<MTLDepthStencilState> depthWriteState = nil;
            if (isDepthMs) {
                depthWriteState = rbx_metal::GetOrCreateDepthStencilStateLocked(ctx, true, MTLCompareFunctionAlways);
                if (!depthWriteState) return RBX_METAL_ERR_INTERNAL;
            }

            MTLTextureDescriptor *tmpDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:resolveFmt
                                                                                               width:mipW
                                                                                              height:mipH
                                                                                           mipmapped:NO];
            tmpDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            tmpDesc.storageMode = MTLStorageModePrivate;
            id<MTLTexture> resolvedTex = [ctx->device newTextureWithDescriptor:tmpDesc];
            if (!resolvedTex) return RBX_METAL_ERR_OOM;

            id<MTLCommandBuffer> resolveCmd = getReadbackCmd();
            if (!resolveCmd) return RBX_METAL_ERR_INTERNAL;
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            if (isDepthMs) {
                rp.depthAttachment.texture = resolvedTex;
                rp.depthAttachment.loadAction = MTLLoadActionDontCare;
                rp.depthAttachment.storeAction = MTLStoreActionStore;
                if (stencilFmt != MTLPixelFormatInvalid) {
                    rp.stencilAttachment.texture = resolvedTex;
                    rp.stencilAttachment.loadAction = MTLLoadActionDontCare;
                    rp.stencilAttachment.storeAction = MTLStoreActionStore;
                }
            } else {
                rp.colorAttachments[0].texture = resolvedTex;
                rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            }
            id<MTLRenderCommandEncoder> renc = [resolveCmd renderCommandEncoderWithDescriptor:rp];
            if (!renc) return RBX_METAL_ERR_INTERNAL;
            struct MsBlitUniforms {
                float srcRect[4];
                float dstRect[4];
                uint32_t flags[2];
            } u{{0.0f, 0.0f, 1.0f, 1.0f}, {0.0f, 0.0f, 1.0f, 1.0f}, {0u, 0u}};
            MTLViewport vp{0.0, 0.0, static_cast<double>(mipW), static_cast<double>(mipH), 0.0, 1.0};
            [renc setViewport:vp];
            [renc setRenderPipelineState:resolvePso];
            if (depthWriteState) [renc setDepthStencilState:depthWriteState];
            [renc setVertexBytes:&u length:sizeof(u) atIndex:0];
            [renc setFragmentTexture:msView atIndex:0];
            [renc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [renc endEncoding];
            srcTex = resolvedTex;
            srcType = MTLTextureType2D;
            effMip = 0u;
            effSlice = 0u;
        }

        bool is3D = (srcType == MTLTextureType3D);
        NSUInteger blitSlice = is3D ? 0u : effSlice;
        MTLOrigin blitOrigin = is3D ? MTLOriginMake(0, 0, effSlice) : MTLOriginMake(0, 0, 0);

        bool is1D = (srcType == MTLTextureType1D || srcType == MTLTextureType1DArray);
        MTLPixelFormat mtlFmt = [srcTex pixelFormat];
        if (!is1D &&
            (it->second.pixelFormat == RBX_METAL_FMT_D24_UNORM_S8 ||
             it->second.pixelFormat == RBX_METAL_FMT_D32_FLOAT_S8) &&
            mtlFmt == MTLPixelFormatDepth32Float_Stencil8) {
            bool isD24 = (it->second.pixelFormat == RBX_METAL_FMT_D24_UNORM_S8);
            uint64_t dBpr = AlignUpU64(static_cast<uint64_t>(width) * 4ull, 4ull);
            uint64_t sBpr = AlignUpU64(static_cast<uint64_t>(width), 4ull);
            uint64_t dTotal = dBpr * effH;
            uint64_t sTotal = sBpr * effH;
            uint64_t maxBufLen = static_cast<uint64_t>([ctx->device maxBufferLength]);
            if (dTotal == 0ull || sTotal == 0ull || dTotal > maxBufLen || sTotal > maxBufLen) {
                return RBX_METAL_ERR_OOM;
            }
            id<MTLBuffer> dStaging = [ctx->device newBufferWithLength:static_cast<NSUInteger>(dTotal)
                                                             options:MTLResourceStorageModeShared];
            id<MTLBuffer> sStaging = [ctx->device newBufferWithLength:static_cast<NSUInteger>(sTotal)
                                                             options:MTLResourceStorageModeShared];
            if (!dStaging || !sStaging) return RBX_METAL_ERR_OOM;

            id<MTLCommandBuffer> cmd = getReadbackCmd();
            id<MTLBlitCommandEncoder> blit = cmd ? [cmd blitCommandEncoder] : nil;
            if (!blit) return RBX_METAL_ERR_INTERNAL;
            NSUInteger dBpi = is3D ? static_cast<NSUInteger>(dTotal) : 0u;
            NSUInteger sBpi = is3D ? static_cast<NSUInteger>(sTotal) : 0u;
            [blit copyFromTexture:srcTex
                      sourceSlice:blitSlice
                      sourceLevel:effMip
                     sourceOrigin:blitOrigin
                       sourceSize:MTLSizeMake(width, effH, 1)
                         toBuffer:dStaging
                destinationOffset:0
           destinationBytesPerRow:static_cast<NSUInteger>(dBpr)
         destinationBytesPerImage:dBpi
                          options:MTLBlitOptionDepthFromDepthStencil];
            [blit copyFromTexture:srcTex
                      sourceSlice:blitSlice
                      sourceLevel:effMip
                     sourceOrigin:blitOrigin
                       sourceSize:MTLSizeMake(width, effH, 1)
                         toBuffer:sStaging
                destinationOffset:0
           destinationBytesPerRow:static_cast<NSUInteger>(sBpr)
         destinationBytesPerImage:sBpi
                          options:MTLBlitOptionStencilFromDepthStencil];
            [blit endEncoding];

            rbx_metal_status_t cst = finishReadbackCmd();
            if (cst != RBX_METAL_OK) return cst;

            const uint8_t *dSrc = static_cast<const uint8_t *>([dStaging contents]);
            const uint8_t *sSrc = static_cast<const uint8_t *>([sStaging contents]);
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
        uint64_t maxBufLen = static_cast<uint64_t>([ctx->device maxBufferLength]);
        if (requiredBytes == 0ull || requiredBytes > maxBufLen || effBpr > 32767ull * blockBytes) {
            return RBX_METAL_ERR_OOM;
        }

        id<MTLBuffer> staging = [ctx->device newBufferWithLength:static_cast<NSUInteger>(requiredBytes)
                                                         options:MTLResourceStorageModeShared];
        if (!staging) return RBX_METAL_ERR_OOM;

        id<MTLCommandBuffer> cmd = getReadbackCmd();
        id<MTLBlitCommandEncoder> blit = cmd ? [cmd blitCommandEncoder] : nil;
        if (!blit) return RBX_METAL_ERR_INTERNAL;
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
        [blit copyFromTexture:srcTex
                  sourceSlice:blitSlice
                  sourceLevel:effMip
                 sourceOrigin:blitOrigin
                   sourceSize:MTLSizeMake(width, effH, 1)
                     toBuffer:staging
            destinationOffset:0
       destinationBytesPerRow:bpr
     destinationBytesPerImage:bpi
                      options:blitOpts];
        [blit endEncoding];

        rbx_metal_status_t cst = finishReadbackCmd();
        if (cst != RBX_METAL_OK) return cst;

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
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto sit = ctx->textures.find(src);
        auto dit = ctx->textures.find(dst);
        if (sit == ctx->textures.end() || dit == ctx->textures.end() ||
            !sit->second.texture || !dit->second.texture) {
            return RBX_METAL_ERR_INVALID_ARG;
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
        if (sDepth != dDepth) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }
        uint32_t sBW = 1u, sBH = 1u, sBB = 0u;
        uint32_t dBW = 1u, dBH = 1u, dBB = 0u;
        if (!rbx_metal::GetPixelFormatBlockLayout(sit->second.pixelFormat, sBW, sBH, sBB) ||
            !rbx_metal::GetPixelFormatBlockLayout(dit->second.pixelFormat, dBW, dBH, dBB) ||
            sBB == 0u || dBB == 0u) {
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
                if (tmpBytes == 0ull || tmpBytes > static_cast<uint64_t>([ctx->device maxBufferLength])) {
                    return RBX_METAL_ERR_OOM;
                }
                id<MTLBuffer> tmp = [ctx->device newBufferWithLength:static_cast<NSUInteger>(tmpBytes)
                                                            options:MTLResourceStorageModePrivate];
                if (!tmp) return RBX_METAL_ERR_OOM;
                id<MTLBlitCommandEncoder> blit = rbx_metal::EnsureBlitEncoderLocked(ctx);
                if (!blit) return RBX_METAL_ERR_INTERNAL;
                NSUInteger bpiArg = (depth > 1u || sType == MTLTextureType3D || dType == MTLTextureType3D)
                    ? static_cast<NSUInteger>(tmpBpi)
                    : 0u;
                [blit copyFromTexture:sTex
                          sourceSlice:src_slice
                          sourceLevel:src_level
                         sourceOrigin:MTLOriginMake(src_x, src_y, src_z)
                           sourceSize:MTLSizeMake(width, height, depth)
                             toBuffer:tmp
                    destinationOffset:0
               destinationBytesPerRow:static_cast<NSUInteger>(tmpBpr)
             destinationBytesPerImage:bpiArg];
                [blit copyFromBuffer:tmp
                        sourceOffset:0
                   sourceBytesPerRow:static_cast<NSUInteger>(tmpBpr)
                 sourceBytesPerImage:bpiArg
                          sourceSize:MTLSizeMake(width, height, depth)
                           toTexture:dTex
                    destinationSlice:dst_slice
                    destinationLevel:dst_level
                   destinationOrigin:MTLOriginMake(dst_x, dst_y, dst_z)];
            } else {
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
                if (tmpBytes == 0ull || tmpBytes > static_cast<uint64_t>([ctx->device maxBufferLength])) {
                    return RBX_METAL_ERR_OOM;
                }
                id<MTLBuffer> tmp = [ctx->device newBufferWithLength:static_cast<NSUInteger>(tmpBytes)
                                                            options:MTLResourceStorageModePrivate];
                if (!tmp) return RBX_METAL_ERR_OOM;
                id<MTLBlitCommandEncoder> blit = rbx_metal::EnsureBlitEncoderLocked(ctx);
                if (!blit) return RBX_METAL_ERR_INTERNAL;
                NSUInteger bpiArg = (depth > 1u || sType == MTLTextureType3D || dType == MTLTextureType3D)
                    ? static_cast<NSUInteger>(tmpBpi)
                    : 0u;
                [blit copyFromTexture:sTex
                          sourceSlice:src_slice
                          sourceLevel:src_level
                         sourceOrigin:MTLOriginMake(src_x, src_y, src_z)
                           sourceSize:MTLSizeMake(width, height, depth)
                             toBuffer:tmp
                    destinationOffset:0
               destinationBytesPerRow:static_cast<NSUInteger>(tmpBpr)
             destinationBytesPerImage:bpiArg];
                [blit copyFromBuffer:tmp
                        sourceOffset:0
                   sourceBytesPerRow:static_cast<NSUInteger>(tmpBpr)
                 sourceBytesPerImage:bpiArg
                          sourceSize:MTLSizeMake(dstW, dstH, depth)
                           toTexture:dTex
                    destinationSlice:dst_slice
                    destinationLevel:dst_level
                   destinationOrigin:MTLOriginMake(dst_x, dst_y, dst_z)];
            }
            uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
            sit->second.lastActiveCmdTag = ctx->activeCmdTag;
            sit->second.lastUsedCmdSeq = nextSeq;
            dit->second.lastActiveCmdTag = ctx->activeCmdTag;
            dit->second.lastUsedCmdSeq = nextSeq;
            rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, sTex);
            rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, dTex);
            return RBX_METAL_OK;
        }

        if (sBW != dBW || sBH != dBH || sBB != dBB) {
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
        if (sBW > 1u || sBH > 1u) {
            if ((src_x % sBW) != 0u || (src_y % sBH) != 0u ||
                (dst_x % sBW) != 0u || (dst_y % sBH) != 0u ||
                ((width % sBW) != 0u && static_cast<NSUInteger>(src_x) + width != sW && static_cast<NSUInteger>(dst_x) + width != dW) ||
                ((height % sBH) != 0u && static_cast<NSUInteger>(src_y) + height != sH && static_cast<NSUInteger>(dst_y) + height != dH)) {
                return RBX_METAL_ERR_INVALID_ARG;
            }
        }
        id<MTLBlitCommandEncoder> blit = rbx_metal::EnsureBlitEncoderLocked(ctx);
        if (!blit) return RBX_METAL_ERR_INTERNAL;
        [blit copyFromTexture:sTex
                  sourceSlice:src_slice
                  sourceLevel:src_level
                 sourceOrigin:MTLOriginMake(src_x, src_y, src_z)
                   sourceSize:MTLSizeMake(width, height, depth)
                    toTexture:dTex
             destinationSlice:dst_slice
             destinationLevel:dst_level
            destinationOrigin:MTLOriginMake(dst_x, dst_y, dst_z)];
        uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
        sit->second.lastActiveCmdTag = ctx->activeCmdTag;
        sit->second.lastUsedCmdSeq = nextSeq;
        dit->second.lastActiveCmdTag = ctx->activeCmdTag;
        dit->second.lastUsedCmdSeq = nextSeq;
        rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, sTex);
        rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, dTex);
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

        rbx_metal::EndActiveEncodersLocked(ctx);
        id<MTLCommandBuffer> cmd = rbx_metal::EnsureCommandBufferLocked(ctx);
        if (!cmd) return RBX_METAL_ERR_INTERNAL;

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

        id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
        if (!enc) return RBX_METAL_ERR_INTERNAL;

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
        [enc setViewport:vp];
        [enc setRenderPipelineState:pso];
        if (depthWriteState) {
            [enc setDepthStencilState:depthWriteState];
        }
        [enc setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:0];
        [enc setFragmentTexture:srcTex atIndex:0];
        if (kind == 0u || kind == 2u) {
            id<MTLSamplerState> samp = (kind == 2u || !linear_filter) ? ctx->nearestSampler : ctx->linearSampler;
            [enc setFragmentSamplerState:samp atIndex:0];
        }
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [enc endEncoding];
        uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
        sit->second.lastActiveCmdTag = ctx->activeCmdTag;
        sit->second.lastUsedCmdSeq = nextSeq;
        dit->second.lastActiveCmdTag = ctx->activeCmdTag;
        dit->second.lastUsedCmdSeq = nextSeq;
        rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, srcTex);
        rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, dstTex);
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
        if (!rbx_metal::GetPixelFormatBlockLayout(sit->second.pixelFormat, blockW, blockH, blockBytes) || blockBytes == 0u) {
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
                    id<MTLComputeCommandEncoder> enc = rbx_metal::EnsureComputeEncoderLocked(ctx);
                    if (!enc) return RBX_METAL_ERR_INTERNAL;
                    uint64_t dstAligned = dst_offset & ~3ull;
                    uint32_t dstRem = static_cast<uint32_t>(dst_offset & 3ull);
                    struct PackDepthStencilUniforms {
                        uint32_t width;
                        uint32_t height;
                        uint32_t dstStrideBytes;
                        uint32_t dstOffsetBytes;
                    } pu{width, effH, static_cast<uint32_t>(outBpr), dstRem};
                    [enc setComputePipelineState:packPso];
                    [enc setTexture:dView atIndex:0];
                    [enc setTexture:sView atIndex:1];
                    [enc setBuffer:dit->second.buffer offset:static_cast<NSUInteger>(dstAligned) atIndex:0];
                    [enc setBytes:&pu length:sizeof(pu) atIndex:1];
                    [enc dispatchThreads:MTLSizeMake(width, effH, 1u)
                        threadsPerThreadgroup:MTLSizeMake(8u, 8u, 1u)];
                    ctx->boundComputePso = nil;
                    ctx->boundComputeBufMask &= ~0x3u;
                    uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
                    sit->second.lastActiveCmdTag = ctx->activeCmdTag;
                    sit->second.lastUsedCmdSeq = nextSeq;
                    rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, sTex);
                    dit->second.lastActiveCmdTag = ctx->activeCmdTag;
                    dit->second.lastUsedCmdSeq = nextSeq;
                    dit->second.writeGeneration++;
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
        uint64_t maxBufLen = static_cast<uint64_t>([ctx->device maxBufferLength]);
        if (requiredBytes == 0ull || requiredBytes > maxBufLen || effBpr > 32767ull * blockBytes) {
            return RBX_METAL_ERR_OOM;
        }

        id<MTLBlitCommandEncoder> blit = rbx_metal::EnsureBlitEncoderLocked(ctx);
        if (!blit) return RBX_METAL_ERR_INTERNAL;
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
            [blit copyFromTexture:sTex
                      sourceSlice:blitSlice
                      sourceLevel:level
                     sourceOrigin:blitOrigin
                       sourceSize:MTLSizeMake(width, effH, 1)
                         toBuffer:dit->second.buffer
                destinationOffset:static_cast<NSUInteger>(dst_offset)
           destinationBytesPerRow:bpr
         destinationBytesPerImage:bpi
                          options:blitOpts];
            uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
            sit->second.lastActiveCmdTag = ctx->activeCmdTag;
            sit->second.lastUsedCmdSeq = nextSeq;
            rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, sTex);
            dit->second.lastActiveCmdTag = ctx->activeCmdTag;
            dit->second.lastUsedCmdSeq = nextSeq;
            dit->second.writeGeneration++;
            return RBX_METAL_OK;
        }

        id<MTLBuffer> staging = [ctx->device newBufferWithLength:static_cast<NSUInteger>(requiredBytes)
                                                         options:MTLResourceStorageModePrivate];
        if (!staging) return RBX_METAL_ERR_OOM;
        [blit copyFromTexture:sTex
                  sourceSlice:blitSlice
                  sourceLevel:level
                 sourceOrigin:blitOrigin
                   sourceSize:MTLSizeMake(width, effH, 1)
                     toBuffer:staging
            destinationOffset:0
       destinationBytesPerRow:static_cast<NSUInteger>(effBpr)
     destinationBytesPerImage:(sType == MTLTextureType3D ? static_cast<NSUInteger>(requiredBytes) : 0u)
                      options:blitOpts];
        if (is1D || effBpr == bytes_per_row) {
            uint64_t span = std::min<uint64_t>(requiredBytes, availDst);
            if (span > 0ull) {
                [blit copyFromBuffer:staging
                        sourceOffset:0
                            toBuffer:dit->second.buffer
                   destinationOffset:static_cast<NSUInteger>(dst_offset)
                                size:static_cast<NSUInteger>(span)];
            }
        } else {
            uint64_t copyPerRow = std::min<uint64_t>(bytes_per_row, minRowBytes);
            for (uint64_t r = 0ull; r < numRows; ++r) {
                uint64_t rowDstRel = r * bytes_per_row;
                if (rowDstRel >= availDst) break;
                uint64_t rowSpan = std::min<uint64_t>(copyPerRow, availDst - rowDstRel);
                if (rowSpan > 0ull) {
                    [blit copyFromBuffer:staging
                            sourceOffset:static_cast<NSUInteger>(r * effBpr)
                                toBuffer:dit->second.buffer
                       destinationOffset:static_cast<NSUInteger>(dst_offset + rowDstRel)
                                    size:static_cast<NSUInteger>(rowSpan)];
                }
            }
        }
        uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
        sit->second.lastActiveCmdTag = ctx->activeCmdTag;
        sit->second.lastUsedCmdSeq = nextSeq;
        rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, sTex);
        dit->second.lastActiveCmdTag = ctx->activeCmdTag;
        dit->second.lastUsedCmdSeq = nextSeq;
        dit->second.writeGeneration++;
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
        std::lock_guard<std::mutex> lock(ctx->mutex);
        uint64_t completedSeq = ctx->asyncState
            ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
            : 0ull;
        bool memWarn = ctx->asyncState &&
                       (ctx->asyncState->memoryWarningActive.load(std::memory_order_acquire) ||
                        ctx->asyncState->pendingMemoryTrim.load(std::memory_order_acquire));
        bool hardPressure = memWarn || (device_available_percent >= 0 && device_available_percent <= 5);
        bool critical = device_available_percent >= 0 && device_available_percent <= 10;
        bool constrained = device_available_percent >= 0 && device_available_percent <= 15;
        bool moderate = device_available_percent >= 0 && device_available_percent <= 20;
        uint32_t keepEmptyPerClass = hardPressure ? 0u : (constrained ? 1u : 2u);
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
                    rbx_metal::UntrackResidencyResourceLocked(ctx, it->second.heap, it->second.sizeBytes);
                    if (it->second.lastUsedCmdSeq > completedSeq) {
                        rbx_metal::DeferObjectRetirementLocked(ctx, it->second.heap);
                    }
                }
                it = ctx->heaps.erase(it);
            } else {
                ++it;
            }
        }
        // Never wipe the entire compiled MTLLibrary/MTLFunction cache during routine 6-10%
        // availability trims; keep a hot LRU window unless iOS signals an actual memory warning.
        if (hardPressure) {
            ctx->compiledShaderCache.clear();
            if (ctx->presentUpscalerMode == 0u) {
                rbx_metal::ReleaseMetalFxStateLocked(ctx);
            }
        } else if (critical || moderate) {
            size_t totalCached = 0u;
            for (const auto &kv : ctx->compiledShaderCache) {
                totalCached += kv.second.size();
            }
            const size_t keepShaderEntries = critical ? 256u : 512u;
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
                for (auto it = ctx->compiledShaderCache.begin(); it != ctx->compiledShaderCache.end() && totalCached > keepShaderEntries;) {
                    auto &vec = it->second;
                    for (size_t i = 0; i < vec.size() && totalCached > keepShaderEntries;) {
                        if (vec[i].lastUseTick < cutoff) {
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
            size_t keepTbo = hardPressure ? 0u : (constrained ? 4u : (moderate ? 8u : 16u));
            size_t idx = 0u;
            while (idx < ctx->tboFallbackPool.size() &&
                   (ctx->tboFallbackPool.size() > keepTbo ||
                    (hardPressure && ctx->tboFallbackPoolBytes > 0ull))) {
                if (ctx->tboFallbackPool[idx].retireSeq <= completedSeq) {
                    uint64_t sb = ctx->tboFallbackPool[idx].sizeBytes;
                    if (ctx->tboFallbackPool[idx].buffer) {
                        rbx_metal::UntrackResidencyResourceLocked(ctx, ctx->tboFallbackPool[idx].buffer, sb);
                    }
                    reclaimed += sb;
                    ctx->tboFallbackPoolBytes -= std::min(ctx->tboFallbackPoolBytes, sb);
                    ctx->tboFallbackPool.erase(ctx->tboFallbackPool.begin() + static_cast<ptrdiff_t>(idx));
                } else {
                    ++idx;
                }
            }
        }
        if (constrained) {
            if (ctx->asyncState) {
                std::vector<id<MTLBuffer>> evicted;
                const size_t keepCount = hardPressure ? 0u : 2u;
                {
                    std::lock_guard<std::mutex> ringLock(ctx->asyncState->argRingPoolMutex);
                    while (ctx->asyncState->argRingFree.size() > keepCount) {
                        evicted.push_back(ctx->asyncState->argRingFree.back());
                        ctx->asyncState->argRingFree.pop_back();
                    }
                }
                {
                    std::lock_guard<std::mutex> upLock(ctx->asyncState->uploadRingPoolMutex);
                    while (ctx->asyncState->uploadRingFree.size() > keepCount) {
                        evicted.push_back(ctx->asyncState->uploadRingFree.back());
                        ctx->asyncState->uploadRingFree.pop_back();
                    }
                }
                for (id<MTLBuffer> b : evicted) {
                    if (b) {
                        [b setPurgeableState:MTLPurgeableStateNonVolatile];
                        uint64_t len = static_cast<uint64_t>([b length]);
                        reclaimed += len;
                    }
                }
                ctx->asyncState->pendingMemoryTrim.store(false, std::memory_order_release);
            }
        }
        bool residencyDirty = ctx->residencyHasAdditions || ctx->residencyPendingRemovedCount > 0u;
        rbx_metal::CommitResidencyIfNeededLocked(ctx, residencyDirty);
        rbx_metal::DrainDeferredRetirementsLocked(ctx, false);
        ctx->trimPasses++;
        ctx->trimReclaimedBytes += reclaimed;
    }
    if (out_reclaimed_bytes) {
        *out_reclaimed_bytes = reclaimed;
    }
    return RBX_METAL_OK;
}

} // extern "C"
