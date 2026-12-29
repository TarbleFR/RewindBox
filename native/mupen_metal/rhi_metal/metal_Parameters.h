// Copyright 2026 RewindBox
// Licensed under GPL-2.0-or-later.

#ifndef MUPEN_METAL_PARAMETERS_H
#define MUPEN_METAL_PARAMETERS_H

#include <stdint.h>

enum MupenMetalColorFormat : uint32_t {
    MUPEN_MTL_FMT_RGB       = 1,
    MUPEN_MTL_FMT_RGBA      = 2,
    MUPEN_MTL_FMT_RG        = 3,
    MUPEN_MTL_FMT_RED       = 4,
    MUPEN_MTL_FMT_DEPTH     = 5,
    MUPEN_MTL_FMT_LUMINANCE = 6,
};

enum MupenMetalInternalFormat : uint32_t {
    MUPEN_MTL_IFMT_RGB8          = 1,
    MUPEN_MTL_IFMT_RGBA8         = 2,
    MUPEN_MTL_IFMT_RGBA4         = 3,
    MUPEN_MTL_IFMT_RGB5_A1       = 4,
    MUPEN_MTL_IFMT_RG8           = 5,
    MUPEN_MTL_IFMT_R16F          = 6,
    MUPEN_MTL_IFMT_DEPTH24       = 7,
    MUPEN_MTL_IFMT_RG32F         = 8,
    MUPEN_MTL_IFMT_LUMINANCE     = 9,
    MUPEN_MTL_IFMT_COLOR_INDEX8  = 10,
    MUPEN_MTL_IFMT_R16UI         = 11,
    MUPEN_MTL_IFMT_R8            = 12,
    MUPEN_MTL_IFMT_R32F          = 13,
};

enum MupenMetalDataType : uint32_t {
    MUPEN_MTL_TYPE_UBYTE       = 1,
    MUPEN_MTL_TYPE_USHORT      = 2,
    MUPEN_MTL_TYPE_UINT        = 3,
    MUPEN_MTL_TYPE_FLOAT       = 4,
    MUPEN_MTL_TYPE_USHORT_565  = 5,
    MUPEN_MTL_TYPE_USHORT_5551 = 6,
    MUPEN_MTL_TYPE_USHORT_4444 = 7,
};

enum MupenMetalTextureTarget : uint32_t {
    MUPEN_MTL_TGT_2D           = 1,
    MUPEN_MTL_TGT_2D_MS        = 2,
    MUPEN_MTL_TGT_RENDERBUFFER = 3,
    MUPEN_MTL_TGT_EXTERNAL     = 4,
};

enum MupenMetalBufferTarget : uint32_t {
    MUPEN_MTL_BUF_FB      = 1,
    MUPEN_MTL_BUF_DRAW_FB = 2,
    MUPEN_MTL_BUF_READ_FB = 3,
};

enum MupenMetalBufferAttachment : uint32_t {
    MUPEN_MTL_ATT_COLOR0 = 0,
    MUPEN_MTL_ATT_COLOR1 = 1,
    MUPEN_MTL_ATT_COLOR2 = 2,
    MUPEN_MTL_ATT_COLOR3 = 3,
    MUPEN_MTL_ATT_COLOR4 = 4,
    MUPEN_MTL_ATT_DEPTH  = 10,
};

enum MupenMetalEnable : uint32_t {
    MUPEN_MTL_EN_BLEND          = 0,
    MUPEN_MTL_EN_CULL_FACE      = 1,
    MUPEN_MTL_EN_DEPTH_TEST     = 2,
    MUPEN_MTL_EN_DEPTH_CLAMP    = 3,
    MUPEN_MTL_EN_CLIP_DISTANCE0 = 4,
    MUPEN_MTL_EN_DITHER         = 5,
    MUPEN_MTL_EN_POLYGON_OFFSET = 6,
    MUPEN_MTL_EN_SCISSOR_TEST   = 7,
    MUPEN_MTL_EN_COUNT          = 8,
};

enum MupenMetalTextureParam : uint32_t {
    MUPEN_MTL_FILTER_NEAREST             = 1,
    MUPEN_MTL_FILTER_LINEAR              = 2,
    MUPEN_MTL_FILTER_NEAREST_MIP_NEAREST = 3,
    MUPEN_MTL_FILTER_LINEAR_MIP_NEAREST  = 4,
    MUPEN_MTL_WRAP_CLAMP                 = 10,
    MUPEN_MTL_WRAP_REPEAT                = 11,
    MUPEN_MTL_WRAP_MIRROR                = 12,
};

enum MupenMetalCullMode : uint32_t {
    MUPEN_MTL_CULL_FRONT          = 1,
    MUPEN_MTL_CULL_BACK           = 2,
    MUPEN_MTL_CULL_FRONT_AND_BACK = 3,
};

enum MupenMetalCompare : uint32_t {
    MUPEN_MTL_CMP_LEQUAL = 1,
    MUPEN_MTL_CMP_LESS   = 2,
    MUPEN_MTL_CMP_ALWAYS = 3,
};

enum MupenMetalBlend : uint32_t {
    MUPEN_MTL_BLEND_ZERO                 = 0,
    MUPEN_MTL_BLEND_ONE                  = 1,
    MUPEN_MTL_BLEND_SRC_ALPHA            = 2,
    MUPEN_MTL_BLEND_DST_ALPHA            = 3,
    MUPEN_MTL_BLEND_ONE_MINUS_SRC_ALPHA  = 4,
    MUPEN_MTL_BLEND_CONST_ALPHA          = 5,
    MUPEN_MTL_BLEND_ONE_MINUS_CONST_ALPHA = 6,
    MUPEN_MTL_BLEND_SRC1_COLOR           = 7,
    MUPEN_MTL_BLEND_ONE_MINUS_SRC1_COLOR = 8,
    MUPEN_MTL_BLEND_SRC1_ALPHA           = 9,
    MUPEN_MTL_BLEND_ONE_MINUS_SRC1_ALPHA = 10,
};

enum MupenMetalDrawMode : uint32_t {
    MUPEN_MTL_DRAW_TRIANGLES      = 1,
    MUPEN_MTL_DRAW_TRIANGLE_STRIP = 2,
    MUPEN_MTL_DRAW_TRIANGLE_FAN   = 3,
    MUPEN_MTL_DRAW_LINES          = 4,
};

enum MupenMetalBlitMask : uint32_t {
    MUPEN_MTL_BLIT_COLOR   = 1u << 0,
    MUPEN_MTL_BLIT_DEPTH   = 1u << 1,
    MUPEN_MTL_BLIT_STENCIL = 1u << 2,
};

#endif // MUPEN_METAL_PARAMETERS_H
