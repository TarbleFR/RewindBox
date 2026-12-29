// Copyright 2026 RewindBox
// Licensed under GPL-2.0-or-later.
//
// Native Apple Metal parameter constants for GLideN64 (zero OpenGL headers).

#include <Graphics/Parameters.h>
#include "metal_Parameters.h"

namespace graphics {

namespace colorFormat {
	ColorFormatParam RED_GREEN_BLUE(MUPEN_MTL_FMT_RGB);
	ColorFormatParam RGBA(MUPEN_MTL_FMT_RGBA);
	ColorFormatParam RG(MUPEN_MTL_FMT_RG);
	ColorFormatParam RED(MUPEN_MTL_FMT_RED);
	ColorFormatParam DEPTH(MUPEN_MTL_FMT_DEPTH);
	ColorFormatParam LUMINANCE(MUPEN_MTL_FMT_LUMINANCE);
}

namespace internalcolorFormat {
	InternalColorFormatParam NOCOLOR(0U);
	InternalColorFormatParam RGB8(MUPEN_MTL_IFMT_RGB8);
	InternalColorFormatParam RGBA8(MUPEN_MTL_IFMT_RGBA8);
	InternalColorFormatParam RGBA4(MUPEN_MTL_IFMT_RGBA4);
	InternalColorFormatParam RGB5_A1(MUPEN_MTL_IFMT_RGB5_A1);
	InternalColorFormatParam RG(MUPEN_MTL_IFMT_RG8);
	InternalColorFormatParam R16F(MUPEN_MTL_IFMT_R16F);
	InternalColorFormatParam DEPTH(MUPEN_MTL_IFMT_DEPTH24);
	InternalColorFormatParam RG32F(MUPEN_MTL_IFMT_RG32F);
	InternalColorFormatParam LUMINANCE(MUPEN_MTL_IFMT_LUMINANCE);
	InternalColorFormatParam COLOR_INDEX8(MUPEN_MTL_IFMT_COLOR_INDEX8);
}

namespace datatype {
	DatatypeParam UNSIGNED_BYTE(MUPEN_MTL_TYPE_UBYTE);
	DatatypeParam UNSIGNED_SHORT(MUPEN_MTL_TYPE_USHORT);
	DatatypeParam UNSIGNED_INT(MUPEN_MTL_TYPE_UINT);
	DatatypeParam FLOAT(MUPEN_MTL_TYPE_FLOAT);
	DatatypeParam UNSIGNED_SHORT_5_6_5(MUPEN_MTL_TYPE_USHORT_565);
	DatatypeParam UNSIGNED_SHORT_5_5_5_1(MUPEN_MTL_TYPE_USHORT_5551);
	DatatypeParam UNSIGNED_SHORT_4_4_4_4(MUPEN_MTL_TYPE_USHORT_4444);
}

namespace textureTarget {
	TextureTargetParam TEXTURE_2D(MUPEN_MTL_TGT_2D);
	TextureTargetParam TEXTURE_2D_MULTISAMPLE(MUPEN_MTL_TGT_2D_MS);
	TextureTargetParam RENDERBUFFER(MUPEN_MTL_TGT_RENDERBUFFER);
	TextureTargetParam TEXTURE_EXTERNAL(MUPEN_MTL_TGT_EXTERNAL);
}

namespace bufferTarget {
	BufferTargetParam FRAMEBUFFER(MUPEN_MTL_BUF_FB);
	BufferTargetParam DRAW_FRAMEBUFFER(MUPEN_MTL_BUF_DRAW_FB);
	BufferTargetParam READ_FRAMEBUFFER(MUPEN_MTL_BUF_READ_FB);
}

namespace bufferAttachment {
	BufferAttachmentParam COLOR_ATTACHMENT0(MUPEN_MTL_ATT_COLOR0);
	BufferAttachmentParam COLOR_ATTACHMENT1(MUPEN_MTL_ATT_COLOR1);
	BufferAttachmentParam COLOR_ATTACHMENT2(MUPEN_MTL_ATT_COLOR2);
	BufferAttachmentParam COLOR_ATTACHMENT3(MUPEN_MTL_ATT_COLOR3);
	BufferAttachmentParam COLOR_ATTACHMENT4(MUPEN_MTL_ATT_COLOR4);
	BufferAttachmentParam DEPTH_ATTACHMENT(MUPEN_MTL_ATT_DEPTH);
}

namespace enable {
	EnableParam BLEND(MUPEN_MTL_EN_BLEND);
	EnableParam CULL_FACE(MUPEN_MTL_EN_CULL_FACE);
	EnableParam DEPTH_TEST(MUPEN_MTL_EN_DEPTH_TEST);
	EnableParam DEPTH_CLAMP(MUPEN_MTL_EN_DEPTH_CLAMP);
	EnableParam CLIP_DISTANCE0(MUPEN_MTL_EN_CLIP_DISTANCE0);
	EnableParam DITHER(MUPEN_MTL_EN_DITHER);
	EnableParam POLYGON_OFFSET_FILL(MUPEN_MTL_EN_POLYGON_OFFSET);
	EnableParam SCISSOR_TEST(MUPEN_MTL_EN_SCISSOR_TEST);
}

namespace textureIndices {
	TextureUnitParam Tex[2] = { 0U, 1U };
	TextureUnitParam DepthTex(2U);
	TextureUnitParam ZLUTTex(3U);
	TextureUnitParam PaletteTex(4U);
	TextureUnitParam MSTex[2] = { 5U, 6U };
}

namespace textureImageUnits {
	ImageUnitParam DepthZ(2U);
	ImageUnitParam DepthDeltaZ(3U);
	ImageUnitParam DepthZCopy(4U);
	ImageUnitParam DepthDeltaZCopy(5U);
}

namespace textureImageAccessMode {
	ImageAccessModeParam READ_ONLY(1U);
	ImageAccessModeParam WRITE_ONLY(2U);
	ImageAccessModeParam READ_WRITE(3U);
}

namespace textureParameters {
	TextureParam FILTER_NEAREST(MUPEN_MTL_FILTER_NEAREST);
	TextureParam FILTER_LINEAR(MUPEN_MTL_FILTER_LINEAR);
	TextureParam FILTER_NEAREST_MIPMAP_NEAREST(MUPEN_MTL_FILTER_NEAREST_MIP_NEAREST);
	TextureParam FILTER_LINEAR_MIPMAP_NEAREST(MUPEN_MTL_FILTER_LINEAR_MIP_NEAREST);
	TextureParam WRAP_CLAMP_TO_EDGE(MUPEN_MTL_WRAP_CLAMP);
	TextureParam WRAP_REPEAT(MUPEN_MTL_WRAP_REPEAT);
	TextureParam WRAP_MIRRORED_REPEAT(MUPEN_MTL_WRAP_MIRROR);
}

namespace cullMode {
	// Matches GLideN64's inverted FBO Y winding (MTLWindingClockwise in MetalContext)
	CullModeParam FRONT(MUPEN_MTL_CULL_BACK);
	CullModeParam BACK(MUPEN_MTL_CULL_FRONT);
	CullModeParam FRONT_AND_BACK(MUPEN_MTL_CULL_FRONT_AND_BACK);
}

namespace compare {
	CompareParam LEQUAL(MUPEN_MTL_CMP_LEQUAL);
	CompareParam LESS(MUPEN_MTL_CMP_LESS);
	CompareParam ALWAYS(MUPEN_MTL_CMP_ALWAYS);
}

namespace blend {
	BlendParam ZERO(MUPEN_MTL_BLEND_ZERO);
	BlendParam ONE(MUPEN_MTL_BLEND_ONE);
	BlendParam SRC_ALPHA(MUPEN_MTL_BLEND_SRC_ALPHA);
	BlendParam DST_ALPHA(MUPEN_MTL_BLEND_DST_ALPHA);
	BlendParam ONE_MINUS_SRC_ALPHA(MUPEN_MTL_BLEND_ONE_MINUS_SRC_ALPHA);
	BlendParam CONSTANT_ALPHA(MUPEN_MTL_BLEND_CONST_ALPHA);
	BlendParam ONE_MINUS_CONSTANT_ALPHA(MUPEN_MTL_BLEND_ONE_MINUS_CONST_ALPHA);
	BlendParam SRC1_COLOR(MUPEN_MTL_BLEND_SRC1_COLOR);
	BlendParam ONE_MINUS_SRC1_COLOR(MUPEN_MTL_BLEND_ONE_MINUS_SRC1_COLOR);
	BlendParam SRC1_ALPHA(MUPEN_MTL_BLEND_SRC1_ALPHA);
	BlendParam ONE_MINUS_SRC1_ALPHA(MUPEN_MTL_BLEND_ONE_MINUS_SRC1_ALPHA);
}

namespace drawmode {
	DrawModeParam TRIANGLES(MUPEN_MTL_DRAW_TRIANGLES);
	DrawModeParam TRIANGLE_STRIP(MUPEN_MTL_DRAW_TRIANGLE_STRIP);
	DrawModeParam TRIANGLE_FAN(MUPEN_MTL_DRAW_TRIANGLE_FAN);
	DrawModeParam LINES(MUPEN_MTL_DRAW_LINES);
}

namespace blitMask {
	BlitMaskParam COLOR_BUFFER(MUPEN_MTL_BLIT_COLOR);
	BlitMaskParam DEPTH_BUFFER(MUPEN_MTL_BLIT_DEPTH);
	BlitMaskParam STENCIL_BUFFER(MUPEN_MTL_BLIT_STENCIL);
}

} // namespace graphics
