// Copyright 2026 RewindBox
// Licensed under GPL-2.0-or-later.
//
// Native Apple Metal 4 / Metal 3 implementation of GLideN64 graphics::ContextImpl.

#import "metal_ContextImpl.h"

#include <algorithm>
#include <cmath>
#include <cstring>

#include <Config.h>
#include <Graphics/CombinerProgram.h>
#include <Graphics/Context.h>
#include <Graphics/FramebufferTextureFormats.h>
#include <Graphics/Parameters.h>
#include <GraphicsDrawer.h>
#include <Textures.h>

namespace MupenMetal {

namespace {

static MetalRuntime* gSharedRuntime = nullptr;
static id<MTLLibrary> gSharedCoreLibrary = nil;
static id<MTLBinaryArchive> gSharedBinaryArchive = nil;
static MetalContextImpl* gActiveContext = nullptr;

static constexpr uint32_t kClearShaderId = 1u;
static constexpr uint32_t kBlitColorShaderId = 2u;
static constexpr uint32_t kBlitResolveMsaaShaderId = 3u;

static MTLPixelFormat toMetalPixelFormat(uint32_t internalFmt) {
    switch (internalFmt) {
        case MUPEN_MTL_IFMT_RGBA8:
        case MUPEN_MTL_IFMT_RGB8:
        case MUPEN_MTL_IFMT_RGBA4:
        case MUPEN_MTL_IFMT_RGB5_A1:
            return MTLPixelFormatRGBA8Unorm;
        case MUPEN_MTL_IFMT_RG8:
            return MTLPixelFormatRG8Unorm;
        case MUPEN_MTL_IFMT_R8:
        case MUPEN_MTL_IFMT_LUMINANCE:
        case MUPEN_MTL_IFMT_COLOR_INDEX8:
            return MTLPixelFormatR8Unorm;
        case MUPEN_MTL_IFMT_R16F:
            return MTLPixelFormatR16Float;
        case MUPEN_MTL_IFMT_RG32F:
            return MTLPixelFormatRG32Float;
        case MUPEN_MTL_IFMT_R32F:
            return MTLPixelFormatR32Float;
        case MUPEN_MTL_IFMT_R16UI:
            return MTLPixelFormatR16Uint;
        case MUPEN_MTL_IFMT_DEPTH24:
            return MTLPixelFormatDepth32Float;
        default:
            return MTLPixelFormatRGBA8Unorm;
    }
}

static size_t bytesPerPixelForMetalFormat(MTLPixelFormat fmt) {
    switch (fmt) {
        case MTLPixelFormatR8Unorm:      return 1;
        case MTLPixelFormatRG8Unorm:
        case MTLPixelFormatR16Float:
        case MTLPixelFormatR16Uint:      return 2;
        case MTLPixelFormatRGBA8Unorm:
        case MTLPixelFormatR32Float:
        case MTLPixelFormatDepth32Float: return 4;
        case MTLPixelFormatRG32Float:    return 8;
        default:                         return 4;
    }
}

static MTLBlendFactor toMetalBlendFactor(uint32_t b) {
    switch (b) {
        case MUPEN_MTL_BLEND_ZERO:                  return MTLBlendFactorZero;
        case MUPEN_MTL_BLEND_ONE:                   return MTLBlendFactorOne;
        case MUPEN_MTL_BLEND_SRC_ALPHA:             return MTLBlendFactorSourceAlpha;
        case MUPEN_MTL_BLEND_DST_ALPHA:             return MTLBlendFactorDestinationAlpha;
        case MUPEN_MTL_BLEND_ONE_MINUS_SRC_ALPHA:   return MTLBlendFactorOneMinusSourceAlpha;
        case MUPEN_MTL_BLEND_CONST_ALPHA:           return MTLBlendFactorBlendAlpha;
        case MUPEN_MTL_BLEND_ONE_MINUS_CONST_ALPHA: return MTLBlendFactorOneMinusBlendAlpha;
        case MUPEN_MTL_BLEND_SRC1_COLOR:            return MTLBlendFactorSource1Color;
        case MUPEN_MTL_BLEND_ONE_MINUS_SRC1_COLOR:  return MTLBlendFactorOneMinusSource1Color;
        case MUPEN_MTL_BLEND_SRC1_ALPHA:            return MTLBlendFactorSource1Alpha;
        case MUPEN_MTL_BLEND_ONE_MINUS_SRC1_ALPHA:  return MTLBlendFactorOneMinusSource1Alpha;
        default:                                    return MTLBlendFactorOne;
    }
}

static MTLCompareFunction toMetalCompare(uint32_t c) {
    switch (c) {
        case MUPEN_MTL_CMP_LESS:   return MTLCompareFunctionLess;
        case MUPEN_MTL_CMP_LEQUAL: return MTLCompareFunctionLessEqual;
        case MUPEN_MTL_CMP_ALWAYS: return MTLCompareFunctionAlways;
        default:                   return MTLCompareFunctionAlways;
    }
}

static MTLSamplerAddressMode toMetalWrap(uint8_t w) {
    switch (w) {
        case MUPEN_MTL_WRAP_REPEAT: return MTLSamplerAddressModeRepeat;
        case MUPEN_MTL_WRAP_MIRROR: return MTLSamplerAddressModeMirrorRepeat;
        default:                    return MTLSamplerAddressModeClampToEdge;
    }
}

static MTLSamplerMinMagFilter toMetalFilter(uint8_t f) {
    switch (f) {
        case MUPEN_MTL_FILTER_LINEAR:
        case MUPEN_MTL_FILTER_LINEAR_MIP_NEAREST:
            return MTLSamplerMinMagFilterLinear;
        default:
            return MTLSamplerMinMagFilterNearest;
    }
}

static MTLPrimitiveType toMetalPrimitive(uint32_t m) {
    switch (m) {
        case MUPEN_MTL_DRAW_TRIANGLE_STRIP: return MTLPrimitiveTypeTriangleStrip;
        case MUPEN_MTL_DRAW_LINES:          return MTLPrimitiveTypeLine;
        default:                            return MTLPrimitiveTypeTriangle;
    }
}

// UMA ColorBufferReader reading directly from MetalContextImpl via shared staging buffer
class MetalColorBufferReader final : public graphics::ColorBufferReader {
public:
    MetalColorBufferReader(MetalContextImpl* ctx, CachedTexture* pTex)
        : graphics::ColorBufferReader(pTex)
        , m_ctx(ctx) {}

    void cleanUp() override {}

protected:
    const u8* _readPixels(const ReadColorBufferParams& _params, u32& _heightOffset, u32& _stride) override {
        _heightOffset = 0;
        _stride = _params.width * _params.colorFormatBytes;
        const size_t totalBytes = size_t(_stride) * size_t(_params.height);
        if (totalBytes == 0 || !m_ctx) return nullptr;
        if (m_pixelData.size() < totalBytes) {
            m_pixelData.resize(totalBytes);
        }
        const bool ok = m_ctx->readCurrentReadFboSync(
            _params.x0, _params.y0, _params.width, _params.height,
            u32(_params.colorFormat), u32(_params.colorType),
            m_pixelData.data(), totalBytes);
        return ok ? m_pixelData.data() : nullptr;
    }

private:
    MetalContextImpl* m_ctx = nullptr;
};

// UMA PixelReadBuffer for DepthBufferToRDRAM / screenshots
class MetalPixelReadBuffer final : public graphics::PixelReadBuffer {
public:
    MetalPixelReadBuffer(MetalContextImpl* ctx, size_t sizeBytes)
        : m_ctx(ctx)
        , m_data(sizeBytes, 0) {}

    void readPixels(s32 _x, s32 _y, u32 _width, u32 _height,
                    graphics::Parameter _format, graphics::Parameter _type) override {
        if (!m_ctx || _width == 0 || _height == 0) return;
        const size_t bpp = (u32(_format) == MUPEN_MTL_FMT_RGBA) ? 4u :
                           (u32(_type) == MUPEN_MTL_TYPE_FLOAT ? 4u : 2u);
        const size_t need = size_t(_width) * size_t(_height) * bpp;
        if (m_data.size() < need) m_data.resize(need);
        m_ctx->readCurrentReadFboSync(_x, _y, _width, _height, u32(_format), u32(_type),
                                      m_data.data(), need);
    }

    void* getDataRange(u32 _offset, u32 _range) override {
        if (_offset >= m_data.size()) return nullptr;
        (void)_range;
        return m_data.data() + _offset;
    }

    void closeReadBuffer() override {}
    void bind() override {}
    void unbind() override {}

private:
    MetalContextImpl* m_ctx = nullptr;
    std::vector<uint8_t> m_data;
};

} // namespace

void MetalContextImpl::SetSharedRuntime(MetalRuntime* runtime, id<MTLLibrary> coreLibrary,
                                        id<MTLBinaryArchive> binaryArchive) {
    gSharedRuntime = runtime;
    gSharedCoreLibrary = coreLibrary;
    gSharedBinaryArchive = binaryArchive;
}

MetalContextImpl* MetalContextImpl::ActiveInstance() {
    return gActiveContext;
}

MetalContextImpl::MetalContextImpl() {
    m_runtime = gSharedRuntime;
    m_coreLibrary = gSharedCoreLibrary;
    m_binaryArchive = gSharedBinaryArchive;
    gActiveContext = this;
}

MetalContextImpl::~MetalContextImpl() {
    destroy();
    if (gActiveContext == this) {
        gActiveContext = nullptr;
    }
}

void MetalContextImpl::init() {
    m_runtime = gSharedRuntime;
    m_coreLibrary = gSharedCoreLibrary;
    m_binaryArchive = gSharedBinaryArchive;
    gActiveContext = this;

    m_clampMode = graphics::ClampMode::ClippingEnabled;
    for (uint32_t i = 0; i < MUPEN_MTL_EN_COUNT; ++i) m_enables[i] = false;
    m_enables[MUPEN_MTL_EN_SCISSOR_TEST] = true;
    m_combinerOptionsBits = graphics::CombinerProgram::getShaderCombinerOptionsBits();

    id<MTLDevice> dev = device();
    if (!dev || !m_coreLibrary) return;

    m_vsFuncs[int(MetalVertexKind::Triangle)]          = [m_coreLibrary newFunctionWithName:@"n64_vs_triangle"];
    m_vsFuncs[int(MetalVertexKind::TexturedTriangle)]  = [m_coreLibrary newFunctionWithName:@"n64_vs_textured_triangle"];
    m_vsFuncs[int(MetalVertexKind::Rect)]              = [m_coreLibrary newFunctionWithName:@"n64_vs_rect"];
    m_vsFuncs[int(MetalVertexKind::TexturedRect)]      = [m_coreLibrary newFunctionWithName:@"n64_vs_textured_rect"];
    m_vsFuncs[int(MetalVertexKind::SpecialNdcRect)]    = [m_coreLibrary newFunctionWithName:@"n64_special_vs_ndc_rect"];
    m_vsFuncs[int(MetalVertexKind::SpecialScreenRect)] = [m_coreLibrary newFunctionWithName:@"n64_special_vs_screen_rect"];
    m_vsFuncs[int(MetalVertexKind::SpecialBlit)]       = [m_coreLibrary newFunctionWithName:@"n64_special_vs_blit"];

    m_fsClear       = [m_coreLibrary newFunctionWithName:@"n64_special_fs_clear"];
    m_fsCopy        = [m_coreLibrary newFunctionWithName:@"n64_special_fs_copy"];
    m_fsResolveMsaa = [m_coreLibrary newFunctionWithName:@"n64_special_fs_resolve_msaa"];

    registerShaderEntry(kClearShaderId, m_fsClear, nil, MetalVertexKind::SpecialBlit);
    registerShaderEntry(kBlitColorShaderId, m_fsCopy, nil, MetalVertexKind::SpecialBlit);
    registerShaderEntry(kBlitResolveMsaaShaderId, m_fsResolveMsaa, nil, MetalVertexKind::SpecialBlit);

    // Create 1x1 dummy textures
    {
        MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                     width:1 height:1 mipmapped:NO];
        d.usage = MTLTextureUsageShaderRead;
        d.storageMode = MTLStorageModeShared;
        m_dummyRgbaTex = [dev newTextureWithDescriptor:d];
        const uint32_t zeroPx = 0x00000000u;
        [m_dummyRgbaTex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&zeroPx bytesPerRow:4];

        MTLTextureDescriptor* du = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Uint
                                                                                      width:1 height:1 mipmapped:NO];
        du.usage = MTLTextureUsageShaderRead;
        du.storageMode = MTLStorageModeShared;
        m_dummyUintTex = [dev newTextureWithDescriptor:du];
        const uint16_t zeroU16 = 0;
        [m_dummyUintTex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&zeroU16 bytesPerRow:2];

        MTLTextureDescriptor* dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                                                      width:1 height:1 mipmapped:NO];
        dd.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        dd.storageMode = MTLStorageModePrivate;
        m_dummyDepthTex = [dev newTextureWithDescriptor:dd];

        MTLTextureDescriptor* dms = [[MTLTextureDescriptor alloc] init];
        dms.textureType = MTLTextureType2DMultisample;
        dms.pixelFormat = MTLPixelFormatRGBA8Unorm;
        dms.width = 1;
        dms.height = 1;
        dms.sampleCount = [dev supportsTextureSampleCount:4] ? 4 : 2;
        dms.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        dms.storageMode = MTLStorageModePrivate;
        m_dummyMsaaTex = [dev newTextureWithDescriptor:dms];
    }

    ensureRingBuffers();
    ensureDefaultFramebuffer(std::max<uint32_t>(m_defaultWidth, 320u),
                             std::max<uint32_t>(m_defaultHeight, 240u));
}

void MetalContextImpl::destroy() {
    endRenderEncoder();
    if (m_cmdBuf) {
        [m_cmdBuf commit];
        [m_cmdBuf waitUntilCompleted];
        m_cmdBuf = nil;
    }
    m_textures.clear();
    m_framebuffers.clear();
    m_shaders.clear();
    m_psoCache.clear();
    m_depthStencilCache.clear();
    m_samplerCache.clear();
    for (uint32_t i = 0; i < kMaxFramesInFlight; ++i) {
        m_ringBuffers[i] = nil;
        m_ringWaitValues[i] = 0;
    }
    m_readbackBuf = nil;
    m_readbackBufSize = 0;
    m_defaultColorTex = nil;
    m_defaultDepthTex = nil;
    m_dummyRgbaTex = nil;
    m_dummyUintTex = nil;
    m_dummyDepthTex = nil;
    m_dummyMsaaTex = nil;
    m_activeCombiner = nullptr;
    m_activeSpecial = nullptr;
    m_shaderCount.store(0, std::memory_order_relaxed);
}

void MetalContextImpl::ensureRingBuffers() {
    id<MTLDevice> dev = device();
    if (!dev) return;
    for (uint32_t i = 0; i < kMaxFramesInFlight; ++i) {
        if (!m_ringBuffers[i]) {
            m_ringBuffers[i] = [dev newBufferWithLength:kRingSlotBytes options:MTLResourceStorageModeShared];
            m_ringBuffers[i].label = [NSString stringWithFormat:@"MupenMetal.Ring.%u", i];
        }
    }
}

uint64_t MetalContextImpl::allocRingBytes(size_t bytes, size_t alignment, void** outCpuPtr, id<MTLBuffer>* outBuf) {
    ensureRingBuffers();
    size_t aligned = (m_ringOffset + alignment - 1u) & ~(alignment - 1u);
    if (aligned + bytes > kRingSlotBytes) {
        // Flush current command buffer and advance ring slot
        endRenderEncoder();
        if (m_cmdBuf) {
            const uint64_t sig = m_runtime->NextSyncValue();
            if (m_runtime->SharedEvent()) {
                [m_cmdBuf encodeSignalEvent:m_runtime->SharedEvent() value:sig];
            }
            m_ringWaitValues[m_ringSlot] = sig;
            if (m_runtime) m_runtime->Attach3DCompletedHandler(m_cmdBuf);
            [m_cmdBuf commit];
            m_cmdBuf = nil;
        }
        m_ringSlot = (m_ringSlot + 1u) % kMaxFramesInFlight;
        if (m_ringWaitValues[m_ringSlot] > 0 && m_runtime && m_runtime->SharedEvent()) {
            if (m_runtime->SharedEvent().signaledValue < m_ringWaitValues[m_ringSlot]) {
                [m_runtime->SharedEvent() waitUntilSignaledValue:m_ringWaitValues[m_ringSlot] timeoutMS:250];
            }
        }
        m_ringOffset = 0;
        aligned = 0;
        ensureCommandBuffer();
    }
    id<MTLBuffer> buf = m_ringBuffers[m_ringSlot];
    *outBuf = buf;
    *outCpuPtr = static_cast<uint8_t*>(buf.contents) + aligned;
    m_ringOffset = aligned + bytes;
    return static_cast<uint64_t>(aligned);
}

void MetalContextImpl::ensureDefaultFramebuffer(uint32_t width, uint32_t height) {
    id<MTLDevice> dev = device();
    if (!dev) return;
    width = std::clamp<uint32_t>(width, 64u, 4096u);
    height = std::clamp<uint32_t>(height, 64u, 4096u);
    if (m_defaultColorTex && m_defaultWidth == width && m_defaultHeight == height) {
        return;
    }
    endRenderEncoder();
    m_defaultWidth = width;
    m_defaultHeight = height;

    MTLTextureDescriptor* cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                  width:width height:height mipmapped:NO];
    cd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    cd.storageMode = MTLStorageModePrivate;
    m_defaultColorTex = [dev newTextureWithDescriptor:cd];
    m_defaultColorTex.label = @"MupenMetal.DefaultColor";
    if (m_runtime) m_runtime->AddResidentResource(m_defaultColorTex);

    MTLTextureDescriptor* dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                                                  width:width height:height mipmapped:NO];
    dd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    dd.storageMode = MTLStorageModePrivate;
    m_defaultDepthTex = [dev newTextureWithDescriptor:dd];
    m_defaultDepthTex.label = @"MupenMetal.DefaultDepth";

    m_defaultFbo = MetalFramebufferObject{};
    m_defaultFbo.colorValid = true;
    m_defaultFbo.depthValid = true;
    m_defaultFbo.pendingColorClear = true;
    m_defaultFbo.pendingDepthClear = true;
}

void MetalContextImpl::ensureCommandBuffer() {
    if (!m_cmdBuf && m_runtime) {
        m_cmdBuf = m_runtime->BeginCommandBuffer3(@"MupenMetal.GLideN64");
    }
}

void MetalContextImpl::endRenderEncoder() {
    if (m_renderEnc) {
        [m_renderEnc endEncoding];
        m_renderEnc = nil;
    }
    m_encoderFboHandle = UINT32_MAX;
    m_encoderHasDraws = false;
}

MetalFramebufferObject* MetalContextImpl::getFbo(uint32_t handle) {
    if (handle == 0) return &m_defaultFbo;
    auto it = m_framebuffers.find(handle);
    return (it != m_framebuffers.end()) ? &it->second : nullptr;
}

id<MTLTexture> MetalContextImpl::resolveFboColorTex(uint32_t fboHandle, uint32_t* outW, uint32_t* outH) {
    if (fboHandle == 0) {
        if (outW) *outW = m_defaultWidth;
        if (outH) *outH = m_defaultHeight;
        return m_defaultColorTex;
    }
    auto it = m_framebuffers.find(fboHandle);
    if (it == m_framebuffers.end() || it->second.colorHandle[0] == 0) return nil;
    auto tit = m_textures.find(it->second.colorHandle[0]);
    if (tit == m_textures.end() || !tit->second.tex) return nil;
    if (outW) *outW = tit->second.width;
    if (outH) *outH = tit->second.height;
    return tit->second.tex;
}

id<MTLTexture> MetalContextImpl::resolveFboDepthTex(uint32_t fboHandle) {
    if (fboHandle == 0) return m_defaultDepthTex;
    auto it = m_framebuffers.find(fboHandle);
    if (it == m_framebuffers.end() || it->second.depthHandle == 0) return nil;
    auto tit = m_textures.find(it->second.depthHandle);
    if (tit == m_textures.end()) return nil;
    return tit->second.tex;
}

bool MetalContextImpl::ensureRenderEncoder() {
    if (m_renderEnc && m_encoderFboHandle == m_drawFbo) {
        return true;
    }
    endRenderEncoder();
    ensureCommandBuffer();
    if (!m_cmdBuf) return false;

    MetalFramebufferObject* fbo = getFbo(m_drawFbo);
    if (!fbo) return false;

    uint32_t w = 0, h = 0;
    id<MTLTexture> colorTex = resolveFboColorTex(m_drawFbo, &w, &h);
    id<MTLTexture> depthTex = resolveFboDepthTex(m_drawFbo);

    if (!colorTex && !depthTex) return false;
    if (!colorTex && depthTex) {
        w = uint32_t(depthTex.width);
        h = uint32_t(depthTex.height);
    }

    // Verify depth texture dimensions and sampleCount match colorTex (Metal requirement)
    if (colorTex && depthTex) {
        if (depthTex.width != colorTex.width || depthTex.height != colorTex.height ||
            depthTex.sampleCount != colorTex.sampleCount) {
            depthTex = nil;
        }
    }

    MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
    if (colorTex) {
        rp.colorAttachments[0].texture = colorTex;
        if (fbo->pendingColorClear) {
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].clearColor = MTLClearColorMake(
                fbo->clearColor[0], fbo->clearColor[1], fbo->clearColor[2], fbo->clearColor[3]);
            fbo->pendingColorClear = false;
            fbo->pendingColorDiscard = false;
        } else if (fbo->pendingColorDiscard) {
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            fbo->pendingColorDiscard = false;
        } else {
            rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
        }
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        m_encoderColorFmt = colorTex.pixelFormat;
        m_encoderSampleCount = uint32_t(colorTex.sampleCount);
    } else {
        m_encoderColorFmt = MTLPixelFormatInvalid;
        m_encoderSampleCount = depthTex ? uint32_t(depthTex.sampleCount) : 1u;
    }

    if (depthTex) {
        rp.depthAttachment.texture = depthTex;
        if (fbo->pendingDepthClear) {
            rp.depthAttachment.loadAction = MTLLoadActionClear;
            rp.depthAttachment.clearDepth = 1.0;
            fbo->pendingDepthClear = false;
            fbo->pendingDepthDiscard = false;
        } else if (fbo->pendingDepthDiscard) {
            rp.depthAttachment.loadAction = MTLLoadActionDontCare;
            fbo->pendingDepthDiscard = false;
        } else {
            rp.depthAttachment.loadAction = MTLLoadActionLoad;
        }
        rp.depthAttachment.storeAction = MTLStoreActionStore;
        m_encoderDepthFmt = depthTex.pixelFormat;
    } else {
        m_encoderDepthFmt = MTLPixelFormatInvalid;
    }

    m_renderEnc = [m_cmdBuf renderCommandEncoderWithDescriptor:rp];
    if (!m_renderEnc) return false;
    m_encoderFboHandle = m_drawFbo;
    m_encoderTargetW = w;
    m_encoderTargetH = h;
    m_encoderHasDraws = false;
    [m_renderEnc setFrontFacingWinding:MTLWindingClockwise];
    return true;
}

id<MTLTexture> MetalContextImpl::finishFrameAndGetDefaultTexture(uint64_t* outSyncValue) {
    endRenderEncoder();
    m_lastFrameDrawCalls.store(m_frameDrawCalls, std::memory_order_relaxed);
    m_frameDrawCalls = 0;

    if (m_cmdBuf) {
        const uint64_t sig = m_runtime ? m_runtime->NextSyncValue() : 0;
        if (m_runtime && m_runtime->SharedEvent() && sig > 0) {
            [m_cmdBuf encodeSignalEvent:m_runtime->SharedEvent() value:sig];
        }
        m_ringWaitValues[m_ringSlot] = sig;
        if (outSyncValue) *outSyncValue = sig;
        if (m_runtime) m_runtime->Attach3DCompletedHandler(m_cmdBuf);
        [m_cmdBuf commit];
        m_cmdBuf = nil;
    } else if (outSyncValue) {
        *outSyncValue = 0;
    }

    // Advance ring slot for next frame
    m_ringSlot = (m_ringSlot + 1u) % kMaxFramesInFlight;
    if (m_ringWaitValues[m_ringSlot] > 0 && m_runtime && m_runtime->SharedEvent()) {
        if (m_runtime->SharedEvent().signaledValue < m_ringWaitValues[m_ringSlot]) {
            [m_runtime->SharedEvent() waitUntilSignaledValue:m_ringWaitValues[m_ringSlot] timeoutMS:250];
        }
    }
    m_ringOffset = 0;
    return m_defaultColorTex;
}

void MetalContextImpl::flushPendingWorkBlocking() {
    endRenderEncoder();
    if (m_cmdBuf) {
        if (m_runtime) m_runtime->Attach3DCompletedHandler(m_cmdBuf);
        [m_cmdBuf commit];
        [m_cmdBuf waitUntilCompleted];
        m_cmdBuf = nil;
    }
}

void MetalContextImpl::registerShaderEntry(uint32_t shaderId, id<MTLFunction> colorFunc,
                                           id<MTLFunction> depthFunc, MetalVertexKind vKind) {
    ShaderEntry e;
    e.colorFunc = colorFunc;
    e.depthFunc = depthFunc;
    e.vertexKind = vKind;
    m_shaders[shaderId] = e;
    if (shaderId >= 100u) {
        m_shaderCount.fetch_add(1, std::memory_order_relaxed);
    }
}

void MetalContextImpl::unregisterShaderEntry(uint32_t shaderId) {
    m_shaders.erase(shaderId);
}

void MetalContextImpl::setActiveCombiner(MetalCombinerProgram* prog) {
    m_activeCombiner = prog;
    m_activeSpecial = nullptr;
}

void MetalContextImpl::setActiveSpecial(const MetalShaderBase* shader, const N64SpecialUniforms& uniforms) {
    m_activeSpecial = shader;
    m_activeSpecialUniforms = uniforms;
    m_activeCombiner = nullptr;
}

id<MTLTexture> MetalContextImpl::lookupTexture(uint32_t handle) const {
    auto it = m_textures.find(handle);
    return (it != m_textures.end()) ? it->second.tex : nil;
}

id<MTLRenderPipelineState> MetalContextImpl::getOrCreatePipeline(const PipelineKey& key) {
    auto it = m_psoCache.find(key);
    if (it != m_psoCache.end()) return it->second;

    auto sit = m_shaders.find(key.shaderId);
    if (sit == m_shaders.end()) return nil;
    id<MTLFunction> vs = m_vsFuncs[int(sit->second.vertexKind)];
    id<MTLFunction> fs = (key.useDepthOut && sit->second.depthFunc) ? sit->second.depthFunc : sit->second.colorFunc;
    if (!vs || !fs || !device()) return nil;

    MTLRenderPipelineDescriptor* desc = [[MTLRenderPipelineDescriptor alloc] init];
    desc.vertexFunction = vs;
    desc.fragmentFunction = fs;
    desc.rasterSampleCount = std::max<NSUInteger>(key.sampleCount, 1u);

    if (key.colorFmt != MTLPixelFormatInvalid) {
        MTLRenderPipelineColorAttachmentDescriptor* ca = desc.colorAttachments[0];
        ca.pixelFormat = static_cast<MTLPixelFormat>(key.colorFmt);
        if (key.blendEnabled) {
            ca.blendingEnabled = YES;
            ca.rgbBlendOperation = MTLBlendOperationAdd;
            ca.alphaBlendOperation = MTLBlendOperationAdd;
            ca.sourceRGBBlendFactor = toMetalBlendFactor(key.srcRGB);
            ca.destinationRGBBlendFactor = toMetalBlendFactor(key.dstRGB);
            ca.sourceAlphaBlendFactor = toMetalBlendFactor(key.srcA);
            ca.destinationAlphaBlendFactor = toMetalBlendFactor(key.dstA);
        } else {
            ca.blendingEnabled = NO;
        }
    }
    if (key.depthFmt != MTLPixelFormatInvalid) {
        desc.depthAttachmentPixelFormat = static_cast<MTLPixelFormat>(key.depthFmt);
    }
    if (m_binaryArchive) {
        desc.binaryArchives = @[ m_binaryArchive ];
    }

    NSError* err = nil;
    id<MTLRenderPipelineState> pso = [device() newRenderPipelineStateWithDescriptor:desc error:&err];
    if (!pso) {
        NSLog(@"[MupenMetal] PSO create failed (shader=%u): %@", key.shaderId, err.localizedDescription);
        return nil;
    }
    if (m_binaryArchive) {
        [m_binaryArchive addRenderPipelineFunctionsWithDescriptor:desc error:nil];
    }
    m_psoCache[key] = pso;
    return pso;
}

id<MTLDepthStencilState> MetalContextImpl::getOrCreateDepthStencil(bool depthTest, bool depthWrite, uint32_t compareFunc) {
    const uint32_t key = (depthTest ? 1u : 0u) | (depthWrite ? 2u : 0u) | ((compareFunc & 0xFu) << 2);
    auto it = m_depthStencilCache.find(key);
    if (it != m_depthStencilCache.end()) return it->second;

    MTLDepthStencilDescriptor* desc = [[MTLDepthStencilDescriptor alloc] init];
    desc.depthCompareFunction = depthTest ? toMetalCompare(compareFunc) : MTLCompareFunctionAlways;
    desc.depthWriteEnabled = (depthTest && depthWrite) ? YES : NO;
    id<MTLDepthStencilState> ds = [device() newDepthStencilStateWithDescriptor:desc];
    m_depthStencilCache[key] = ds;
    return ds;
}

id<MTLSamplerState> MetalContextImpl::getOrCreateSampler(const SamplerKey& key) {
    auto it = m_samplerCache.find(key);
    if (it != m_samplerCache.end()) return it->second;

    MTLSamplerDescriptor* desc = [[MTLSamplerDescriptor alloc] init];
    desc.minFilter = toMetalFilter(key.minF);
    desc.magFilter = toMetalFilter(key.magF);
    desc.mipFilter = MTLSamplerMipFilterNotMipmapped;
    desc.sAddressMode = toMetalWrap(key.wrapS);
    desc.tAddressMode = toMetalWrap(key.wrapT);
    desc.maxAnisotropy = std::clamp<NSUInteger>(key.aniso, 1u, 16u);
    id<MTLSamplerState> samp = [device() newSamplerStateWithDescriptor:desc];
    m_samplerCache[key] = samp;
    return samp;
}

void MetalContextImpl::applyDynamicEncoderState(id<MTLRenderCommandEncoder> enc, uint32_t targetW, uint32_t targetH) {
    MTLViewport vp;
    vp.originX = double(m_vpX);
    vp.originY = double(m_vpY);
    vp.width = double(std::max<s32>(m_vpW, 1));
    vp.height = double(std::max<s32>(m_vpH, 1));
    vp.znear = 0.0;
    vp.zfar = 1.0;
    [enc setViewport:vp];

    MTLScissorRect sc;
    if (m_enables[MUPEN_MTL_EN_SCISSOR_TEST]) {
        s32 x0 = std::clamp<s32>(m_scX, 0, s32(targetW));
        s32 y0 = std::clamp<s32>(m_scY, 0, s32(targetH));
        s32 x1 = std::clamp<s32>(m_scX + m_scW, x0, s32(targetW));
        s32 y1 = std::clamp<s32>(m_scY + m_scH, y0, s32(targetH));
        sc.x = NSUInteger(x0);
        sc.y = NSUInteger(y0);
        sc.width = NSUInteger(x1 - x0);
        sc.height = NSUInteger(y1 - y0);
    } else {
        sc.x = 0;
        sc.y = 0;
        sc.width = targetW;
        sc.height = targetH;
    }
    [enc setScissorRect:sc];

    if (m_enables[MUPEN_MTL_EN_CULL_FACE]) {
        if (m_cullMode == MUPEN_MTL_CULL_FRONT) [enc setCullMode:MTLCullModeFront];
        else if (m_cullMode == MUPEN_MTL_CULL_BACK) [enc setCullMode:MTLCullModeBack];
        else [enc setCullMode:MTLCullModeBack];
    } else {
        [enc setCullMode:MTLCullModeNone];
    }

    const bool clampDepth = (m_clampMode != graphics::ClampMode::ClippingEnabled);
    [enc setDepthClipMode:clampDepth ? MTLDepthClipModeClamp : MTLDepthClipModeClip];

    if (m_enables[MUPEN_MTL_EN_POLYGON_OFFSET]) {
        [enc setDepthBias:m_polyOffsetUnits slopeScale:m_polyOffsetFactor clamp:0.0f];
    } else {
        [enc setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
    }

    if (m_encoderDepthFmt != MTLPixelFormatInvalid) {
        [enc setDepthStencilState:getOrCreateDepthStencil(m_enables[MUPEN_MTL_EN_DEPTH_TEST], m_depthWrite, m_depthCompare)];
    }

    [enc setBlendColorRed:m_blendColor[0] green:m_blendColor[1] blue:m_blendColor[2] alpha:m_blendColor[3]];
}

void MetalContextImpl::bindActiveTextures(id<MTLRenderCommandEncoder> enc) {
    // Slots 0, 1: color textures + samplers
    for (uint32_t u = 0; u < 2; ++u) {
        id<MTLTexture> tex = m_dummyRgbaTex;
        SamplerKey sk{};
        sk.minF = MUPEN_MTL_FILTER_NEAREST;
        sk.magF = MUPEN_MTL_FILTER_NEAREST;
        sk.wrapS = MUPEN_MTL_WRAP_CLAMP;
        sk.wrapT = MUPEN_MTL_WRAP_CLAMP;
        sk.aniso = 1;
        auto it = m_textures.find(m_boundTextures[u]);
        if (it != m_textures.end() && it->second.tex && it->second.tex.textureType == MTLTextureType2D) {
            tex = it->second.tex;
            sk.minF = uint8_t(it->second.minFilter);
            sk.magF = uint8_t(it->second.magFilter);
            sk.wrapS = uint8_t(it->second.wrapS);
            sk.wrapT = uint8_t(it->second.wrapT);
            sk.aniso = uint8_t(std::max<uint32_t>(it->second.maxAnisotropy, 1u));
        }
        [enc setFragmentTexture:tex atIndex:u];
        [enc setFragmentSamplerState:getOrCreateSampler(sk) atIndex:u];
    }
    // Slot 2: DepthTex (2D float/depth)
    id<MTLTexture> dTex = lookupTexture(m_boundTextures[2]);
    [enc setFragmentTexture:(dTex && dTex.textureType == MTLTextureType2D ? dTex : m_dummyDepthTex) atIndex:2];
    // Slot 3: ZLUTTex (R16Uint)
    id<MTLTexture> zTex = lookupTexture(m_boundTextures[3]);
    [enc setFragmentTexture:(zTex && zTex.pixelFormat == MTLPixelFormatR16Uint ? zTex : m_dummyUintTex) atIndex:3];
    // Slot 4: PaletteTex (R16Uint)
    id<MTLTexture> pTex = lookupTexture(m_boundTextures[4]);
    [enc setFragmentTexture:(pTex && pTex.pixelFormat == MTLPixelFormatR16Uint ? pTex : m_dummyUintTex) atIndex:4];
    // Slots 5, 6: MSAA textures
    for (uint32_t u = 5; u <= 6; ++u) {
        id<MTLTexture> msTex = lookupTexture(m_boundTextures[u]);
        [enc setFragmentTexture:(msTex && msTex.textureType == MTLTextureType2DMultisample ? msTex : m_dummyMsaaTex) atIndex:u];
    }
}

void MetalContextImpl::encodeClearQuad(float r, float g, float b, float a, bool scissored) {
    if (!ensureRenderEncoder() || m_encoderColorFmt == MTLPixelFormatInvalid) return;
    PipelineKey pk{};
    pk.shaderId = kClearShaderId;
    pk.colorFmt = uint16_t(m_encoderColorFmt);
    pk.depthFmt = uint16_t(m_encoderDepthFmt);
    pk.sampleCount = uint8_t(m_encoderSampleCount);
    pk.blendEnabled = 0;
    id<MTLRenderPipelineState> pso = getOrCreatePipeline(pk);
    if (!pso) return;

    N64SpecialUniforms su{};
    su.color = simd_make_float4(r, g, b, a);
    su.srcDstRect = simd_make_float4(0.0f, 0.0f, 1.0f, 1.0f);

    id<MTLBuffer> uBuf = nil;
    void* uPtr = nullptr;
    uint64_t uOff = allocRingBytes(sizeof(su), 256, &uPtr, &uBuf);
    std::memcpy(uPtr, &su, sizeof(su));

    [m_renderEnc setRenderPipelineState:pso];
    MTLViewport vp{0.0, 0.0, double(m_encoderTargetW), double(m_encoderTargetH), 0.0, 1.0};
    [m_renderEnc setViewport:vp];
    if (scissored) {
        s32 x0 = std::clamp<s32>(m_scX, 0, s32(m_encoderTargetW));
        s32 y0 = std::clamp<s32>(m_scY, 0, s32(m_encoderTargetH));
        s32 x1 = std::clamp<s32>(m_scX + m_scW, x0, s32(m_encoderTargetW));
        s32 y1 = std::clamp<s32>(m_scY + m_scH, y0, s32(m_encoderTargetH));
        [m_renderEnc setScissorRect:MTLScissorRect{NSUInteger(x0), NSUInteger(y0), NSUInteger(x1 - x0), NSUInteger(y1 - y0)}];
    } else {
        [m_renderEnc setScissorRect:MTLScissorRect{0, 0, m_encoderTargetW, m_encoderTargetH}];
    }
    [m_renderEnc setCullMode:MTLCullModeNone];
    if (m_encoderDepthFmt != MTLPixelFormatInvalid) {
        [m_renderEnc setDepthStencilState:getOrCreateDepthStencil(false, false, MUPEN_MTL_CMP_ALWAYS)];
    }
    [m_renderEnc setVertexBuffer:uBuf offset:uOff atIndex:1];
    [m_renderEnc setFragmentBuffer:uBuf offset:uOff atIndex:1];
    [m_renderEnc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    m_encoderHasDraws = true;
}

// ============================================================================
// State Methods
// ============================================================================

void MetalContextImpl::setClampMode(graphics::ClampMode _mode) { m_clampMode = _mode; }
graphics::ClampMode MetalContextImpl::getClampMode() { return m_clampMode; }

void MetalContextImpl::enable(graphics::EnableParam _parameter, bool _enable) {
    const uint32_t idx = u32(_parameter);
    if (idx < MUPEN_MTL_EN_COUNT) m_enables[idx] = _enable;
}

u32 MetalContextImpl::isEnabled(graphics::EnableParam _parameter) {
    const uint32_t idx = u32(_parameter);
    return (idx < MUPEN_MTL_EN_COUNT && m_enables[idx]) ? 1u : 0u;
}

void MetalContextImpl::cullFace(graphics::CullModeParam _mode) { m_cullMode = u32(_mode); }
void MetalContextImpl::enableDepthWrite(bool _enable) { m_depthWrite = _enable; }
void MetalContextImpl::setDepthCompare(graphics::CompareParam _mode) { m_depthCompare = u32(_mode); }

void MetalContextImpl::setViewport(s32 _x, s32 _y, s32 _width, s32 _height) {
    m_vpX = _x; m_vpY = _y; m_vpW = _width; m_vpH = _height;
}

void MetalContextImpl::setScissor(s32 _x, s32 _y, s32 _width, s32 _height) {
    m_scX = _x; m_scY = _y; m_scW = _width; m_scH = _height;
}

void MetalContextImpl::setBlending(graphics::BlendParam _sfactor, graphics::BlendParam _dfactor) {
    m_blendSeparate = false;
    m_srcRGB = m_srcA = u32(_sfactor);
    m_dstRGB = m_dstA = u32(_dfactor);
}

void MetalContextImpl::setBlendingSeparate(graphics::BlendParam _sfactorcolor, graphics::BlendParam _dfactorcolor,
                                           graphics::BlendParam _sfactoralpha, graphics::BlendParam _dfactoralpha) {
    m_blendSeparate = true;
    m_srcRGB = u32(_sfactorcolor);
    m_dstRGB = u32(_dfactorcolor);
    m_srcA = u32(_sfactoralpha);
    m_dstA = u32(_dfactoralpha);
}

void MetalContextImpl::setBlendColor(f32 _red, f32 _green, f32 _blue, f32 _alpha) {
    m_blendColor[0] = _red; m_blendColor[1] = _green; m_blendColor[2] = _blue; m_blendColor[3] = _alpha;
}

void MetalContextImpl::clearColorBuffer(f32 _red, f32 _green, f32 _blue, f32 _alpha) {
    m_enables[MUPEN_MTL_EN_SCISSOR_TEST] = false;
    MetalFramebufferObject* fbo = getFbo(m_drawFbo);
    if (fbo) {
        if (!m_renderEnc || m_encoderFboHandle != m_drawFbo || !m_encoderHasDraws) {
            endRenderEncoder();
            fbo->pendingColorClear = true;
            fbo->pendingColorDiscard = false;
            fbo->clearColor[0] = _red;
            fbo->clearColor[1] = _green;
            fbo->clearColor[2] = _blue;
            fbo->clearColor[3] = _alpha;
        } else {
            encodeClearQuad(_red, _green, _blue, _alpha, false);
        }
    }
    m_enables[MUPEN_MTL_EN_SCISSOR_TEST] = true;
}

void MetalContextImpl::clearColorBufferScissored(f32 _red, f32 _green, f32 _blue, f32 _alpha) {
    m_enables[MUPEN_MTL_EN_SCISSOR_TEST] = true;
    encodeClearQuad(_red, _green, _blue, _alpha, true);
}

void MetalContextImpl::clearDepthBuffer() {
    m_enables[MUPEN_MTL_EN_SCISSOR_TEST] = false;
    m_depthWrite = true;
    MetalFramebufferObject* fbo = getFbo(m_drawFbo);
    if (fbo) {
        endRenderEncoder();
        fbo->pendingDepthClear = true;
        fbo->pendingDepthDiscard = false;
    }
    m_enables[MUPEN_MTL_EN_SCISSOR_TEST] = true;
}

void MetalContextImpl::setPolygonOffset(f32 _factor, f32 _units) {
    m_polyOffsetFactor = _factor;
    m_polyOffsetUnits = _units;
}

// ============================================================================
// Textures
// ============================================================================

graphics::ObjectHandle MetalContextImpl::createTexture(graphics::Parameter _target) {
    const uint32_t h = m_nextHandle++;
    MetalTextureObject obj{};
    obj.isRenderbuffer = (u32(_target) == MUPEN_MTL_TGT_RENDERBUFFER);
    m_textures[h] = obj;
    return graphics::ObjectHandle(h);
}

void MetalContextImpl::deleteTexture(graphics::ObjectHandle _name) {
    const uint32_t h = u32(_name);
    if (h == 0) return;
    for (uint32_t i = 0; i < 8; ++i) {
        if (m_boundTextures[i] == h) m_boundTextures[i] = 0;
    }
    auto it = m_textures.find(h);
    if (it != m_textures.end()) {
        if (m_runtime && it->second.tex) m_runtime->RemoveResidentResource(it->second.tex);
        m_textures.erase(it);
    }
}

void MetalContextImpl::uploadTextureData(MetalTextureObject& obj, u32 x, u32 y, u32 w, u32 h,
                                         u32 srcColorFmt, u32 srcDataType, const void* data) {
    if (!obj.tex || !data || w == 0 || h == 0) return;
    if (x + w > obj.width || y + h > obj.height) return;

    const void* uploadPtr = data;
    size_t srcBytesPerRow = 0;

    const bool needUnpackToRgba8 = (obj.pixelFormat == MTLPixelFormatRGBA8Unorm) &&
        (srcColorFmt == MUPEN_MTL_FMT_RGB ||
         srcDataType == MUPEN_MTL_TYPE_USHORT_565 ||
         srcDataType == MUPEN_MTL_TYPE_USHORT_5551 ||
         srcDataType == MUPEN_MTL_TYPE_USHORT_4444);

    if (needUnpackToRgba8) {
        const size_t totalPx = size_t(w) * size_t(h);
        m_unpackScratch.resize(totalPx * 4u);
        uint8_t* dst = m_unpackScratch.data();

        if (srcDataType == MUPEN_MTL_TYPE_USHORT_4444) {
            const uint16_t* src = static_cast<const uint16_t*>(data);
            for (size_t i = 0; i < totalPx; ++i) {
                uint16_t p = src[i];
                uint8_t r = (p >> 12) & 0xF;
                uint8_t g = (p >> 8) & 0xF;
                uint8_t b = (p >> 4) & 0xF;
                uint8_t a = p & 0xF;
                dst[i * 4 + 0] = (r << 4) | r;
                dst[i * 4 + 1] = (g << 4) | g;
                dst[i * 4 + 2] = (b << 4) | b;
                dst[i * 4 + 3] = (a << 4) | a;
            }
        } else if (srcDataType == MUPEN_MTL_TYPE_USHORT_5551) {
            const uint16_t* src = static_cast<const uint16_t*>(data);
            for (size_t i = 0; i < totalPx; ++i) {
                uint16_t p = src[i];
                uint8_t r = (p >> 11) & 0x1F;
                uint8_t g = (p >> 6) & 0x1F;
                uint8_t b = (p >> 1) & 0x1F;
                uint8_t a = (p & 1u) ? 255u : 0u;
                dst[i * 4 + 0] = (r << 3) | (r >> 2);
                dst[i * 4 + 1] = (g << 3) | (g >> 2);
                dst[i * 4 + 2] = (b << 3) | (b >> 2);
                dst[i * 4 + 3] = a;
            }
        } else if (srcDataType == MUPEN_MTL_TYPE_USHORT_565) {
            const uint16_t* src = static_cast<const uint16_t*>(data);
            for (size_t i = 0; i < totalPx; ++i) {
                uint16_t p = src[i];
                uint8_t r = (p >> 11) & 0x1F;
                uint8_t g = (p >> 5) & 0x3F;
                uint8_t b = p & 0x1F;
                dst[i * 4 + 0] = (r << 3) | (r >> 2);
                dst[i * 4 + 1] = (g << 2) | (g >> 4);
                dst[i * 4 + 2] = (b << 3) | (b >> 2);
                dst[i * 4 + 3] = 255u;
            }
        } else {
            // RGB888 -> RGBA8888
            const uint8_t* src = static_cast<const uint8_t*>(data);
            const size_t align = std::max<size_t>(size_t(m_unpackAlignment), 1u);
            const size_t rowStride = ((size_t(w) * 3u) + align - 1u) & ~(align - 1u);
            for (u32 row = 0; row < h; ++row) {
                const uint8_t* sr = src + row * rowStride;
                uint8_t* dr = dst + size_t(row) * size_t(w) * 4u;
                for (u32 col = 0; col < w; ++col) {
                    dr[col * 4 + 0] = sr[col * 3 + 0];
                    dr[col * 4 + 1] = sr[col * 3 + 1];
                    dr[col * 4 + 2] = sr[col * 3 + 2];
                    dr[col * 4 + 3] = 255u;
                }
            }
        }
        uploadPtr = dst;
        srcBytesPerRow = size_t(w) * 4u;
    } else {
        const size_t bpp = bytesPerPixelForMetalFormat(obj.pixelFormat);
        const size_t align = std::max<size_t>(size_t(m_unpackAlignment), 1u);
        srcBytesPerRow = ((size_t(w) * bpp) + align - 1u) & ~(align - 1u);
    }

    if (obj.tex.storageMode == MTLStorageModeShared) {
        // Direct UMA copy (note: if the texture might be in-flight on GPU, flush encoder first)
        if (m_renderEnc) {
            endRenderEncoder();
        }
        [obj.tex replaceRegion:MTLRegionMake2D(x, y, w, h)
                   mipmapLevel:0
                     withBytes:uploadPtr
                   bytesPerRow:srcBytesPerRow];
    } else {
        // Private texture: stage via ring buffer and blit on the active command buffer
        endRenderEncoder();
        ensureCommandBuffer();
        if (!m_cmdBuf) return;
        const size_t totalBytes = srcBytesPerRow * size_t(h);
        id<MTLBuffer> stageBuf = nil;
        void* stagePtr = nullptr;
        uint64_t stageOff = allocRingBytes(totalBytes, 16, &stagePtr, &stageBuf);
        std::memcpy(stagePtr, uploadPtr, totalBytes);
        id<MTLBlitCommandEncoder> blit = [m_cmdBuf blitCommandEncoder];
        [blit copyFromBuffer:stageBuf
                sourceOffset:stageOff
           sourceBytesPerRow:srcBytesPerRow
         sourceBytesPerImage:totalBytes
                  sourceSize:MTLSizeMake(w, h, 1)
                   toTexture:obj.tex
            destinationSlice:0
            destinationLevel:0
           destinationOrigin:MTLOriginMake(x, y, 0)];
        [blit endEncoding];
    }
}

void MetalContextImpl::init2DTexture(const graphics::Context::InitTextureParams& _params) {
    id<MTLDevice> dev = device();
    if (!dev) return;
    const uint32_t h = u32(_params.handle);
    auto& obj = m_textures[h];

    const bool isMsaa = (u32(_params.target) == MUPEN_MTL_TGT_2D_MS) || (_params.msaaLevel > 1);
    const uint32_t samples = isMsaa ? std::clamp<uint32_t>(_params.msaaLevel, 2u, uint32_t(getMaxMSAALevel())) : 1u;
    const MTLPixelFormat fmt = toMetalPixelFormat(u32(_params.internalFormat));
    const bool isDepth = (fmt == MTLPixelFormatDepth32Float);
    const uint32_t w = std::max<uint32_t>(_params.width, 1u);
    const uint32_t ht = std::max<uint32_t>(_params.height, 1u);

    const bool needsAlloc = (!obj.tex || obj.width != w || obj.height != ht ||
                             obj.pixelFormat != fmt || obj.sampleCount != samples);
    if (needsAlloc) {
        if (m_runtime && obj.tex) m_runtime->RemoveResidentResource(obj.tex);
        MTLTextureDescriptor* desc = [[MTLTextureDescriptor alloc] init];
        desc.textureType = isMsaa ? MTLTextureType2DMultisample : MTLTextureType2D;
        desc.pixelFormat = fmt;
        desc.width = w;
        desc.height = ht;
        desc.mipmapLevelCount = 1;
        desc.sampleCount = samples;

        // Render targets & depth & MSAA use Private storage; CPU-uploaded N64 textures use Shared UMA
        const bool cpuUploaded = (_params.data != nullptr) || (!isDepth && !isMsaa && fmt != MTLPixelFormatR16Float);
        if (isDepth || isMsaa) {
            desc.storageMode = MTLStorageModePrivate;
            desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        } else {
            desc.storageMode = cpuUploaded ? MTLStorageModeShared : MTLStorageModePrivate;
            desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        }
        obj.tex = [dev newTextureWithDescriptor:desc];
        obj.pixelFormat = fmt;
        obj.width = w;
        obj.height = ht;
        obj.sampleCount = samples;
        obj.isDepth = isDepth;
        obj.srcInternalFormat = u32(_params.internalFormat);
        if (m_runtime && obj.tex) m_runtime->AddResidentResource(obj.tex);
    }

    if (_params.data != nullptr && !isMsaa && !isDepth) {
        uploadTextureData(obj, 0, 0, w, ht, u32(_params.format), u32(_params.dataType), _params.data);
    }
    const uint32_t unit = u32(_params.textureUnitIndex);
    if (unit < 8u) m_boundTextures[unit] = h;
}

void MetalContextImpl::update2DTexture(const graphics::Context::UpdateTextureDataParams& _params) {
    auto it = m_textures.find(u32(_params.handle));
    if (it == m_textures.end() || !_params.data) return;
    uploadTextureData(it->second, _params.x, _params.y, _params.width, _params.height,
                      u32(_params.format), u32(_params.dataType), _params.data);
}

void MetalContextImpl::setTextureParameters(const graphics::Context::TexParameters& _parameters) {
    const uint32_t h = u32(_parameters.handle);
    auto it = m_textures.find(h);
    if (it == m_textures.end()) return;
    if (_parameters.minFilter.isValid()) it->second.minFilter = u32(_parameters.minFilter);
    if (_parameters.magFilter.isValid()) it->second.magFilter = u32(_parameters.magFilter);
    if (_parameters.wrapS.isValid()) it->second.wrapS = u32(_parameters.wrapS);
    if (_parameters.wrapT.isValid()) it->second.wrapT = u32(_parameters.wrapT);
    if (_parameters.maxAnisotropy.isValid()) {
        it->second.maxAnisotropy = std::clamp<uint32_t>(uint32_t(f32(_parameters.maxAnisotropy)), 1u, 16u);
    }
    const uint32_t unit = u32(_parameters.textureUnitIndex);
    if (unit < 8u) m_boundTextures[unit] = h;
}

void MetalContextImpl::bindTexture(const graphics::Context::BindTextureParameters& _params) {
    const uint32_t unit = u32(_params.textureUnitIndex);
    if (unit < 8u) m_boundTextures[unit] = u32(_params.texture);
}

void MetalContextImpl::setTextureUnpackAlignment(s32 _param) { m_unpackAlignment = std::max<s32>(_param, 1); }
s32 MetalContextImpl::getTextureUnpackAlignment() const { return m_unpackAlignment; }
s32 MetalContextImpl::getMaxTextureSize() const { return 8192; }
f32 MetalContextImpl::getMaxAnisotropy() const { return 16.0f; }
void MetalContextImpl::bindImageTexture(const graphics::Context::BindImageTextureParameters&) {}
u32 MetalContextImpl::convertInternalTextureFormat(u32 _format) const { return _format; }
void MetalContextImpl::textureBarrier() { endRenderEncoder(); }

// ============================================================================
// Framebuffers & Readbacks
// ============================================================================

graphics::FramebufferTextureFormats* MetalContextImpl::getFramebufferTextureFormats() {
    auto* f = new graphics::FramebufferTextureFormats();
    f->colorInternalFormat = graphics::internalcolorFormat::RGBA8;
    f->colorFormat = graphics::colorFormat::RGBA;
    f->colorType = graphics::datatype::UNSIGNED_BYTE;
    f->colorFormatBytes = 4;

    f->monochromeInternalFormat = graphics::internalcolorFormat::RGBA8;
    f->monochromeFormat = graphics::colorFormat::RGBA;
    f->monochromeType = graphics::datatype::UNSIGNED_BYTE;
    f->monochromeFormatBytes = 4;

    f->depthInternalFormat = graphics::internalcolorFormat::DEPTH;
    f->depthFormat = graphics::colorFormat::DEPTH;
    f->depthType = graphics::datatype::FLOAT;
    f->depthFormatBytes = 4;

    f->depthImageInternalFormat = graphics::internalcolorFormat::R16F;
    f->depthImageFormat = graphics::colorFormat::RED;
    f->depthImageType = graphics::datatype::FLOAT;
    f->depthImageFormatBytes = 2;

    f->lutInternalFormat = graphics::InternalColorFormatParam(MUPEN_MTL_IFMT_R16UI);
    f->lutFormat = graphics::colorFormat::RED;
    f->lutType = graphics::datatype::UNSIGNED_SHORT;
    f->lutFormatBytes = 2;

    f->fontInternalFormat = graphics::InternalColorFormatParam(MUPEN_MTL_IFMT_R8);
    f->fontFormat = graphics::colorFormat::RED;
    f->fontType = graphics::datatype::UNSIGNED_BYTE;
    f->fontFormatBytes = 1;
    return f;
}

graphics::ObjectHandle MetalContextImpl::createFramebuffer() {
    const uint32_t h = m_nextHandle++;
    m_framebuffers[h] = MetalFramebufferObject{};
    return graphics::ObjectHandle(h);
}

void MetalContextImpl::deleteFramebuffer(graphics::ObjectHandle _name) {
    const uint32_t h = u32(_name);
    if (h == 0) return;
    if (m_encoderFboHandle == h) endRenderEncoder();
    if (m_drawFbo == h) m_drawFbo = 0;
    if (m_readFbo == h) m_readFbo = 0;
    m_framebuffers.erase(h);
}

void MetalContextImpl::bindFramebuffer(graphics::BufferTargetParam _target, graphics::ObjectHandle _name) {
    const uint32_t h = u32(_name);
    const uint32_t t = u32(_target);
    if (t == MUPEN_MTL_BUF_FB || t == MUPEN_MTL_BUF_DRAW_FB) {
        if (m_drawFbo != h) {
            endRenderEncoder();
            m_drawFbo = h;
        }
    }
    if (t == MUPEN_MTL_BUF_FB || t == MUPEN_MTL_BUF_READ_FB) {
        m_readFbo = h;
    }
}

void MetalContextImpl::invalidateFramebuffer(graphics::BufferTargetParam _target, graphics::BufferAttachmentParam _attachment) {
    const uint32_t t = u32(_target);
    const uint32_t h = (t == MUPEN_MTL_BUF_READ_FB) ? m_readFbo : m_drawFbo;
    MetalFramebufferObject* fbo = getFbo(h);
    if (!fbo) return;
    if (u32(_attachment) == MUPEN_MTL_ATT_DEPTH) {
        if (!m_renderEnc || m_encoderFboHandle != h || !m_encoderHasDraws) {
            fbo->pendingDepthDiscard = true;
        }
    } else if (u32(_attachment) == MUPEN_MTL_ATT_COLOR0) {
        if (!m_renderEnc || m_encoderFboHandle != h || !m_encoderHasDraws) {
            fbo->pendingColorDiscard = true;
        }
    }
}

void MetalContextImpl::addFrameBufferRenderTarget(const graphics::Context::FrameBufferRenderTarget& _params) {
    const uint32_t fboH = u32(_params.bufferHandle);
    MetalFramebufferObject* fbo = getFbo(fboH);
    if (!fbo) return;
    if (m_encoderFboHandle == fboH) endRenderEncoder();

    const uint32_t att = u32(_params.attachment);
    const uint32_t texH = u32(_params.textureHandle);
    if (att == MUPEN_MTL_ATT_DEPTH) {
        fbo->depthHandle = texH;
        fbo->depthValid = (texH != 0);
    } else if (att < 5u) {
        fbo->colorHandle[att] = texH;
        if (att == 0) fbo->colorValid = (texH != 0);
    }
}

graphics::ObjectHandle MetalContextImpl::createRenderbuffer() {
    return createTexture(graphics::textureTarget::RENDERBUFFER);
}

void MetalContextImpl::initRenderbuffer(const graphics::Context::InitRenderbufferParams& _params) {
    graphics::Context::InitTextureParams tp;
    tp.handle = _params.handle;
    tp.target = graphics::textureTarget::TEXTURE_2D;
    tp.textureUnitIndex = graphics::textureIndices::DepthTex;
    tp.width = _params.width;
    tp.height = _params.height;
    tp.internalFormat = graphics::InternalColorFormatParam(u32(_params.format));
    tp.format = graphics::colorFormat::DEPTH;
    tp.dataType = graphics::datatype::FLOAT;
    tp.data = nullptr;
    init2DTexture(tp);
}

bool MetalContextImpl::blitFramebuffers(const graphics::Context::BlitFramebuffersParams& _params) {
    if ((u32(_params.mask) & MUPEN_MTL_BLIT_COLOR) == 0) {
        return false;
    }
    uint32_t srcW = 0, srcH = 0, dstW = 0, dstH = 0;
    id<MTLTexture> srcTex = resolveFboColorTex(u32(_params.readBuffer), &srcW, &srcH);
    id<MTLTexture> dstTex = resolveFboColorTex(u32(_params.drawBuffer), &dstW, &dstH);
    if (!srcTex || !dstTex || srcW == 0 || srcH == 0 || dstW == 0 || dstH == 0) return false;

    const bool isSrcMsaa = (srcTex.textureType == MTLTextureType2DMultisample);
    const bool flipX = (_params.dstX0 > _params.dstX1);
    const bool flipY = (_params.dstY0 > _params.dstY1);
    const s32 dx0 = std::min(_params.dstX0, _params.dstX1);
    const s32 dx1 = std::max(_params.dstX0, _params.dstX1);
    const s32 dy0 = std::min(_params.dstY0, _params.dstY1);
    const s32 dy1 = std::max(_params.dstY0, _params.dstY1);
    if (dx1 <= dx0 || dy1 <= dy0) return true;

    const uint32_t savedDraw = m_drawFbo;
    endRenderEncoder();
    m_drawFbo = u32(_params.drawBuffer);
    if (!ensureRenderEncoder()) {
        m_drawFbo = savedDraw;
        return false;
    }

    PipelineKey pk{};
    pk.shaderId = isSrcMsaa ? kBlitResolveMsaaShaderId : kBlitColorShaderId;
    pk.colorFmt = uint16_t(m_encoderColorFmt);
    pk.depthFmt = uint16_t(m_encoderDepthFmt);
    pk.sampleCount = uint8_t(m_encoderSampleCount);
    pk.blendEnabled = 0;
    id<MTLRenderPipelineState> pso = getOrCreatePipeline(pk);
    if (!pso) {
        endRenderEncoder();
        m_drawFbo = savedDraw;
        return false;
    }

    float u0 = float(_params.srcX0) / float(srcW);
    float v0 = float(_params.srcY0) / float(srcH);
    float u1 = float(_params.srcX1) / float(srcW);
    float v1 = float(_params.srcY1) / float(srcH);
    if (flipX) std::swap(u0, u1);
    if (flipY) std::swap(v0, v1);

    N64SpecialUniforms su{};
    su.srcDstRect = simd_make_float4(u0, v0, u1, v1);

    id<MTLBuffer> uBuf = nil;
    void* uPtr = nullptr;
    uint64_t uOff = allocRingBytes(sizeof(su), 256, &uPtr, &uBuf);
    std::memcpy(uPtr, &su, sizeof(su));

    [m_renderEnc setRenderPipelineState:pso];
    [m_renderEnc setViewport:MTLViewport{double(dx0), double(dy0), double(dx1 - dx0), double(dy1 - dy0), 0.0, 1.0}];
    s32 sx0 = std::clamp<s32>(dx0, 0, s32(dstW));
    s32 sy0 = std::clamp<s32>(dy0, 0, s32(dstH));
    s32 sx1 = std::clamp<s32>(dx1, sx0, s32(dstW));
    s32 sy1 = std::clamp<s32>(dy1, sy0, s32(dstH));
    [m_renderEnc setScissorRect:MTLScissorRect{NSUInteger(sx0), NSUInteger(sy0), NSUInteger(sx1 - sx0), NSUInteger(sy1 - sy0)}];
    [m_renderEnc setCullMode:MTLCullModeNone];
    if (m_encoderDepthFmt != MTLPixelFormatInvalid) {
        [m_renderEnc setDepthStencilState:getOrCreateDepthStencil(false, false, MUPEN_MTL_CMP_ALWAYS)];
    }
    [m_renderEnc setVertexBuffer:uBuf offset:uOff atIndex:1];
    [m_renderEnc setFragmentTexture:srcTex atIndex:0];
    SamplerKey sk{};
    sk.minF = sk.magF = (u32(_params.filter) == MUPEN_MTL_FILTER_LINEAR) ? MUPEN_MTL_FILTER_LINEAR : MUPEN_MTL_FILTER_NEAREST;
    sk.wrapS = sk.wrapT = MUPEN_MTL_WRAP_CLAMP;
    sk.aniso = 1;
    [m_renderEnc setFragmentSamplerState:getOrCreateSampler(sk) atIndex:0];
    [m_renderEnc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    m_encoderHasDraws = true;

    endRenderEncoder();
    m_drawFbo = savedDraw;
    return true;
}

void MetalContextImpl::setDrawBuffers(u32) {}

bool MetalContextImpl::readTextureRegionSync(uint32_t handle, s32 x, s32 y, u32 width, u32 height,
                                             uint32_t colorFormat, uint32_t colorType, void* outDst, size_t dstBytes) {
    id<MTLTexture> tex = (handle == 0) ? m_defaultColorTex : lookupTexture(handle);
    if (!tex || !outDst || width == 0 || height == 0) return false;
    if (x < 0 || y < 0 || uint32_t(x) + width > tex.width || uint32_t(y) + height > tex.height) return false;

    const size_t bpp = bytesPerPixelForMetalFormat(tex.pixelFormat);
    const size_t rowBytes = size_t(width) * bpp;
    const size_t totalBytes = rowBytes * size_t(height);
    if (totalBytes > dstBytes) return false;

    endRenderEncoder();
    ensureCommandBuffer();
    if (!m_cmdBuf || !device()) return false;

    if (!m_readbackBuf || m_readbackBufSize < totalBytes) {
        m_readbackBufSize = std::max<size_t>(totalBytes, 512u * 1024u);
        m_readbackBuf = [device() newBufferWithLength:m_readbackBufSize options:MTLResourceStorageModeShared];
        m_readbackBuf.label = @"MupenMetal.Readback";
    }
    id<MTLBlitCommandEncoder> blit = [m_cmdBuf blitCommandEncoder];
    [blit copyFromTexture:tex
              sourceSlice:0
              sourceLevel:0
             sourceOrigin:MTLOriginMake(NSUInteger(x), NSUInteger(y), 0)
               sourceSize:MTLSizeMake(width, height, 1)
                 toBuffer:m_readbackBuf
        destinationOffset:0
   destinationBytesPerRow:rowBytes
 destinationBytesPerImage:totalBytes];
    [blit endEncoding];
    if (m_runtime) m_runtime->Attach3DCompletedHandler(m_cmdBuf);
    [m_cmdBuf commit];
    [m_cmdBuf waitUntilCompleted];
    m_cmdBuf = nil;

    (void)colorFormat;
    (void)colorType;
    std::memcpy(outDst, m_readbackBuf.contents, totalBytes);
    return true;
}

bool MetalContextImpl::readCurrentReadFboSync(s32 x, s32 y, u32 width, u32 height,
                                              uint32_t colorFormat, uint32_t colorType, void* outDst, size_t dstBytes) {
    uint32_t texHandle = 0;
    if (m_readFbo != 0) {
        auto it = m_framebuffers.find(m_readFbo);
        if (it == m_framebuffers.end()) return false;
        texHandle = (colorFormat == MUPEN_MTL_FMT_DEPTH) ? it->second.depthHandle : it->second.colorHandle[0];
        if (texHandle == 0) return false;
    }
    return readTextureRegionSync(texHandle, x, y, width, height, colorFormat, colorType, outDst, dstBytes);
}

graphics::PixelReadBuffer* MetalContextImpl::createPixelReadBuffer(size_t _sizeInBytes) {
    return new MetalPixelReadBuffer(this, _sizeInBytes);
}

graphics::ColorBufferReader* MetalContextImpl::createColorBufferReader(CachedTexture* _pTexture) {
    return new MetalColorBufferReader(this, _pTexture);
}

// ============================================================================
// Shaders & Combiners
// ============================================================================

bool MetalContextImpl::isCombinerProgramBuilderObsolete() {
    return m_combinerOptionsBits != graphics::CombinerProgram::getShaderCombinerOptionsBits();
}

void MetalContextImpl::resetCombinerProgramBuilder() {
    m_combinerOptionsBits = graphics::CombinerProgram::getShaderCombinerOptionsBits();
}

graphics::CombinerProgram* MetalContextImpl::createCombinerProgram(Combiner& _color, Combiner& _alpha, const CombinerKey& _key) {
    return MetalCombinerProgram::build(this, _color, _alpha, _key, m_nextShaderId++);
}

bool MetalContextImpl::saveShadersStorage(const graphics::Combiners&) {
    return true; // Handled natively by Apple MTLBinaryArchive
}

bool MetalContextImpl::loadShadersStorage(graphics::Combiners&) {
    return false;
}

graphics::ShaderProgram* MetalContextImpl::createDepthFogShader() {
    id<MTLFunction> fn = [m_coreLibrary newFunctionWithName:@"n64_special_fs_depth_fog"];
    return new MetalSpecialShaderProgram(this, SpecialShaderKind::DepthFog, m_nextShaderId++, fn,
                                         MetalVertexKind::SpecialScreenRect, false);
}

graphics::TexrectDrawerShaderProgram* MetalContextImpl::createTexrectDrawerDrawShader() {
    id<MTLFunction> fnColor = [m_coreLibrary newFunctionWithName:@"n64_special_fs_texrect_draw_color"];
    id<MTLFunction> fnDepth = [m_coreLibrary newFunctionWithName:@"n64_special_fs_texrect_draw"];
    const uint32_t sid = m_nextShaderId++;
    auto* prog = new MetalTexrectDrawerShaderProgram(this, sid, fnColor,
                                                     config.generalEmulation.enableFragmentDepthWrite != 0);
    registerShaderEntry(sid, fnColor, fnDepth, MetalVertexKind::SpecialNdcRect);
    return prog;
}

graphics::ShaderProgram* MetalContextImpl::createTexrectDrawerClearShader() {
    id<MTLFunction> fn = [m_coreLibrary newFunctionWithName:@"n64_special_fs_texrect_clear"];
    return new MetalSpecialShaderProgram(this, SpecialShaderKind::TexrectDrawerClear, m_nextShaderId++, fn,
                                         MetalVertexKind::SpecialNdcRect, false);
}

graphics::ShaderProgram* MetalContextImpl::createTexrectUpscaleCopyShader() {
    NSString* name = (config.generalEmulation.enableHybridFilter != 0)
        ? @"n64_special_fs_upscale_hybrid"
        : @"n64_special_fs_copy";
    id<MTLFunction> fn = [m_coreLibrary newFunctionWithName:name];
    return new MetalSpecialShaderProgram(this, SpecialShaderKind::TexrectUpscaleCopy, m_nextShaderId++, fn,
                                         MetalVertexKind::SpecialNdcRect, false);
}

graphics::ShaderProgram* MetalContextImpl::createTexrectColorAndDepthUpscaleCopyShader() {
    NSString* cName = (config.generalEmulation.enableHybridFilter != 0)
        ? @"n64_special_fs_upscale_hybrid"
        : @"n64_special_fs_copy";
    NSString* dName = (config.generalEmulation.enableHybridFilter != 0)
        ? @"n64_special_fs_upscale_hybrid_color_depth"
        : @"n64_special_fs_copy_color_depth";
    id<MTLFunction> fnC = [m_coreLibrary newFunctionWithName:cName];
    id<MTLFunction> fnD = [m_coreLibrary newFunctionWithName:dName];
    const uint32_t sid = m_nextShaderId++;
    auto* prog = new MetalSpecialShaderProgram(this, SpecialShaderKind::TexrectColorAndDepthUpscaleCopy,
                                               sid, fnC, MetalVertexKind::SpecialNdcRect, true);
    registerShaderEntry(sid, fnC, fnD, MetalVertexKind::SpecialNdcRect);
    return prog;
}

graphics::ShaderProgram* MetalContextImpl::createTexrectDownscaleCopyShader() {
    id<MTLFunction> fn = [m_coreLibrary newFunctionWithName:@"n64_special_fs_copy"];
    return new MetalSpecialShaderProgram(this, SpecialShaderKind::TexrectDownscaleCopy, m_nextShaderId++, fn,
                                         MetalVertexKind::SpecialNdcRect, false);
}

graphics::ShaderProgram* MetalContextImpl::createTexrectColorAndDepthDownscaleCopyShader() {
    id<MTLFunction> fnC = [m_coreLibrary newFunctionWithName:@"n64_special_fs_copy"];
    id<MTLFunction> fnD = [m_coreLibrary newFunctionWithName:@"n64_special_fs_copy_color_depth"];
    const uint32_t sid = m_nextShaderId++;
    auto* prog = new MetalSpecialShaderProgram(this, SpecialShaderKind::TexrectColorAndDepthDownscaleCopy,
                                               sid, fnC, MetalVertexKind::SpecialNdcRect, true);
    registerShaderEntry(sid, fnC, fnD, MetalVertexKind::SpecialNdcRect);
    return prog;
}

graphics::ShaderProgram* MetalContextImpl::createGammaCorrectionShader() {
    id<MTLFunction> fn = [m_coreLibrary newFunctionWithName:@"n64_special_fs_gamma"];
    return new MetalSpecialShaderProgram(this, SpecialShaderKind::GammaCorrection, m_nextShaderId++, fn,
                                         MetalVertexKind::SpecialNdcRect, false);
}

graphics::ShaderProgram* MetalContextImpl::createFXAAShader() {
    id<MTLFunction> fn = [m_coreLibrary newFunctionWithName:@"n64_special_fs_fxaa"];
    return new MetalSpecialShaderProgram(this, SpecialShaderKind::FXAA, m_nextShaderId++, fn,
                                         MetalVertexKind::SpecialNdcRect, false);
}

graphics::TextDrawerShaderProgram* MetalContextImpl::createTextDrawerShader() {
    id<MTLFunction> fn = [m_coreLibrary newFunctionWithName:@"n64_special_fs_text"];
    return new MetalTextDrawerShaderProgram(this, m_nextShaderId++, fn);
}

void MetalContextImpl::resetShaderProgram() {
    m_activeCombiner = nullptr;
    m_activeSpecial = nullptr;
}

// ============================================================================
// Drawing
// ============================================================================

void MetalContextImpl::drawTriangles(const graphics::Context::DrawTriangleParameters& _params) {
    if (_params.vertices == nullptr || _params.verticesCount == 0) return;
    if (!m_activeCombiner && !m_activeSpecial) return;
    if (!ensureRenderEncoder()) return;

    const MetalShaderBase* shader = m_activeCombiner ? static_cast<const MetalShaderBase*>(m_activeCombiner)
                                                     : m_activeSpecial;
    const bool isRE2 = (config.generalEmulation.hacks & hack_RE2) != 0;
    bool useDepthOut = false;
    if (m_encoderDepthFmt != MTLPixelFormatInvalid && shader->writesDepth()) {
        if (m_activeCombiner) {
            const auto& fu = m_activeCombiner->fragmentUniforms();
            useDepthOut = (fu.ctrl1.z != 0) || (fu.ctrl2.w != 0) || isRE2;
        } else {
            useDepthOut = true;
        }
    }

    PipelineKey pk{};
    pk.shaderId = shader->shaderId();
    pk.colorFmt = uint16_t(m_encoderColorFmt);
    pk.depthFmt = uint16_t(m_encoderDepthFmt);
    pk.sampleCount = uint8_t(m_encoderSampleCount);
    pk.useDepthOut = useDepthOut ? 1u : 0u;
    pk.blendEnabled = m_enables[MUPEN_MTL_EN_BLEND] ? 1u : 0u;
    pk.srcRGB = uint8_t(m_srcRGB);
    pk.dstRGB = uint8_t(m_dstRGB);
    pk.srcA = uint8_t(m_srcA);
    pk.dstA = uint8_t(m_dstA);

    id<MTLRenderPipelineState> pso = getOrCreatePipeline(pk);
    if (!pso) return;

    // Pack SPVertex array tightly into shared ring buffer
    const u32 vCount = _params.verticesCount;
    const size_t vBytes = size_t(vCount) * sizeof(N64MetalTriangleVertex);
    id<MTLBuffer> vBuf = nil;
    void* vPtr = nullptr;
    uint64_t vOff = allocRingBytes(vBytes, 16, &vPtr, &vBuf);
    auto* dstV = static_cast<N64MetalTriangleVertex*>(vPtr);

    const bool flat = _params.flatColors;
    for (u32 i = 0; i < vCount; ++i) {
        const SPVertex& s = _params.vertices[i];
        dstV[i].position = simd_make_float4(s.x, s.y, s.z, s.w);
        if (flat) {
            dstV[i].color = simd_make_float4(s.flat_r, s.flat_g, s.flat_b, s.flat_a);
        } else {
            dstV[i].color = simd_make_float4(s.r, s.g, s.b, s.a);
        }
        const int8_t m0 = int8_t(s.modify & 0xFFu);
        const int8_t m1 = int8_t((s.modify >> 8) & 0xFFu);
        const int8_t m2 = int8_t((s.modify >> 16) & 0xFFu);
        const int8_t m3 = int8_t((s.modify >> 24) & 0xFFu);
        dstV[i].modify = simd_make_float4(float(m0), float(m1), float(m2), float(m3));
        dstV[i].uvBary = simd_make_float4(s.s, s.t, s.bc0, s.bc1);
    }

    // Upload uniforms
    id<MTLBuffer> vuBuf = nil, fuBuf = nil;
    void *vuPtr = nullptr, *fuPtr = nullptr;
    uint64_t vuOff = 0, fuOff = 0;
    if (m_activeCombiner) {
        N64VertexUniforms vu = m_activeCombiner->vertexUniforms();
        vu.extra0.x = float(_params.vertices[0].HWLight);
        vuOff = allocRingBytes(sizeof(N64VertexUniforms), 256, &vuPtr, &vuBuf);
        std::memcpy(vuPtr, &vu, sizeof(vu));

        fuOff = allocRingBytes(sizeof(N64FragmentUniforms), 256, &fuPtr, &fuBuf);
        std::memcpy(fuPtr, &m_activeCombiner->fragmentUniforms(), sizeof(N64FragmentUniforms));
    } else {
        vuOff = allocRingBytes(sizeof(N64SpecialUniforms), 256, &vuPtr, &vuBuf);
        std::memcpy(vuPtr, &m_activeSpecialUniforms, sizeof(N64SpecialUniforms));
        fuBuf = vuBuf;
        fuOff = vuOff;
    }

    // Re-check render encoder in case ring rollover ended it
    if (!ensureRenderEncoder()) return;

    [m_renderEnc setRenderPipelineState:pso];
    applyDynamicEncoderState(m_renderEnc, m_encoderTargetW, m_encoderTargetH);
    bindActiveTextures(m_renderEnc);
    [m_renderEnc setVertexBuffer:vBuf offset:vOff atIndex:0];
    [m_renderEnc setVertexBuffer:vuBuf offset:vuOff atIndex:1];
    [m_renderEnc setFragmentBuffer:fuBuf offset:fuOff atIndex:1];

    const uint32_t mode = u32(_params.mode);
    if (_params.elements != nullptr && _params.elementsCount > 0) {
        const uint32_t elemType = u32(_params.elementsType);
        auto readElem = [&](u32 idx) -> uint16_t {
            if (elemType == MUPEN_MTL_TYPE_UBYTE) {
                return static_cast<const uint8_t*>(_params.elements)[idx];
            } else if (elemType == MUPEN_MTL_TYPE_UINT) {
                return uint16_t(static_cast<const uint32_t*>(_params.elements)[idx]);
            }
            return static_cast<const uint16_t*>(_params.elements)[idx];
        };
        if (mode == MUPEN_MTL_DRAW_TRIANGLE_FAN && _params.elementsCount >= 3) {
            const u32 tris = _params.elementsCount - 2u;
            const size_t iBytes = size_t(tris) * 3u * sizeof(uint16_t);
            id<MTLBuffer> iBuf = nil;
            void* iPtr = nullptr;
            uint64_t iOff = allocRingBytes(iBytes, 16, &iPtr, &iBuf);
            auto* dstI = static_cast<uint16_t*>(iPtr);
            const uint16_t i0 = readElem(0);
            for (u32 t = 0; t < tris; ++t) {
                dstI[t * 3 + 0] = i0;
                dstI[t * 3 + 1] = readElem(t + 1);
                dstI[t * 3 + 2] = readElem(t + 2);
            }
            [m_renderEnc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                                    indexCount:tris * 3u
                                     indexType:MTLIndexTypeUInt16
                                   indexBuffer:iBuf
                             indexBufferOffset:iOff];
        } else {
            const size_t iBytes = size_t(_params.elementsCount) * sizeof(uint16_t);
            id<MTLBuffer> iBuf = nil;
            void* iPtr = nullptr;
            uint64_t iOff = allocRingBytes(iBytes, 16, &iPtr, &iBuf);
            if (elemType == MUPEN_MTL_TYPE_USHORT) {
                std::memcpy(iPtr, _params.elements, iBytes);
            } else {
                auto* dstI = static_cast<uint16_t*>(iPtr);
                for (u32 k = 0; k < _params.elementsCount; ++k) {
                    dstI[k] = readElem(k);
                }
            }
            [m_renderEnc drawIndexedPrimitives:toMetalPrimitive(mode)
                                    indexCount:_params.elementsCount
                                     indexType:MTLIndexTypeUInt16
                                   indexBuffer:iBuf
                             indexBufferOffset:iOff];
        }
    } else {
        if (mode == MUPEN_MTL_DRAW_TRIANGLE_FAN && vCount >= 3) {
            const u32 tris = vCount - 2u;
            const size_t iBytes = size_t(tris) * 3u * sizeof(uint16_t);
            id<MTLBuffer> iBuf = nil;
            void* iPtr = nullptr;
            uint64_t iOff = allocRingBytes(iBytes, 16, &iPtr, &iBuf);
            auto* dstI = static_cast<uint16_t*>(iPtr);
            for (u32 t = 0; t < tris; ++t) {
                dstI[t * 3 + 0] = 0;
                dstI[t * 3 + 1] = uint16_t(t + 1);
                dstI[t * 3 + 2] = uint16_t(t + 2);
            }
            [m_renderEnc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                                    indexCount:tris * 3u
                                     indexType:MTLIndexTypeUInt16
                                   indexBuffer:iBuf
                             indexBufferOffset:iOff];
        } else {
            [m_renderEnc drawPrimitives:toMetalPrimitive(mode) vertexStart:0 vertexCount:vCount];
        }
    }
    m_encoderHasDraws = true;
    ++m_frameDrawCalls;
}

void MetalContextImpl::drawRects(const graphics::Context::DrawRectParameters& _params) {
    if (_params.vertices == nullptr || _params.verticesCount == 0) return;
    if (!m_activeCombiner && !m_activeSpecial) return;
    if (!ensureRenderEncoder()) return;

    const MetalShaderBase* shader = m_activeCombiner ? static_cast<const MetalShaderBase*>(m_activeCombiner)
                                                     : m_activeSpecial;
    bool useDepthOut = false;
    if (m_encoderDepthFmt != MTLPixelFormatInvalid && shader->writesDepth()) {
        if (m_activeCombiner) {
            const auto& fu = m_activeCombiner->fragmentUniforms();
            useDepthOut = (fu.ctrl1.z != 0) || (fu.ctrl2.w != 0);
        } else {
            useDepthOut = true;
        }
    }

    PipelineKey pk{};
    pk.shaderId = shader->shaderId();
    pk.colorFmt = uint16_t(m_encoderColorFmt);
    pk.depthFmt = uint16_t(m_encoderDepthFmt);
    pk.sampleCount = uint8_t(m_encoderSampleCount);
    pk.useDepthOut = useDepthOut ? 1u : 0u;
    pk.blendEnabled = m_enables[MUPEN_MTL_EN_BLEND] ? 1u : 0u;
    pk.srcRGB = uint8_t(m_srcRGB);
    pk.dstRGB = uint8_t(m_dstRGB);
    pk.srcA = uint8_t(m_srcA);
    pk.dstA = uint8_t(m_dstA);

    id<MTLRenderPipelineState> pso = getOrCreatePipeline(pk);
    if (!pso) return;

    const u32 vCount = _params.verticesCount;
    const size_t vBytes = size_t(vCount) * sizeof(N64MetalRectVertex);
    id<MTLBuffer> vBuf = nil;
    void* vPtr = nullptr;
    uint64_t vOff = allocRingBytes(vBytes, 16, &vPtr, &vBuf);
    auto* dstV = static_cast<N64MetalRectVertex*>(vPtr);

    for (u32 i = 0; i < vCount; ++i) {
        const RectVertex& s = _params.vertices[i];
        dstV[i].position = simd_make_float4(s.x, s.y, s.z, s.w);
        dstV[i].uv01 = simd_make_float4(s.s0, s.t0, s.s1, s.t1);
        dstV[i].baryPad = simd_make_float4(s.bc0, s.bc1, 0.0f, 0.0f);
    }

    id<MTLBuffer> vuBuf = nil, fuBuf = nil;
    void *vuPtr = nullptr, *fuPtr = nullptr;
    uint64_t vuOff = 0, fuOff = 0;
    if (m_activeCombiner) {
        vuOff = allocRingBytes(sizeof(N64VertexUniforms), 256, &vuPtr, &vuBuf);
        std::memcpy(vuPtr, &m_activeCombiner->vertexUniforms(), sizeof(N64VertexUniforms));
        fuOff = allocRingBytes(sizeof(N64FragmentUniforms), 256, &fuPtr, &fuBuf);
        std::memcpy(fuPtr, &m_activeCombiner->fragmentUniforms(), sizeof(N64FragmentUniforms));
    } else {
        vuOff = allocRingBytes(sizeof(N64SpecialUniforms), 256, &vuPtr, &vuBuf);
        std::memcpy(vuPtr, &m_activeSpecialUniforms, sizeof(N64SpecialUniforms));
        fuBuf = vuBuf;
        fuOff = vuOff;
    }

    if (!ensureRenderEncoder()) return;

    [m_renderEnc setRenderPipelineState:pso];
    applyDynamicEncoderState(m_renderEnc, m_encoderTargetW, m_encoderTargetH);
    bindActiveTextures(m_renderEnc);
    [m_renderEnc setVertexBuffer:vBuf offset:vOff atIndex:0];
    [m_renderEnc setVertexBuffer:vuBuf offset:vuOff atIndex:1];
    [m_renderEnc setFragmentBuffer:fuBuf offset:fuOff atIndex:1];

    const uint32_t mode = u32(_params.mode);
    [m_renderEnc drawPrimitives:toMetalPrimitive(mode) vertexStart:0 vertexCount:vCount];
    m_encoderHasDraws = true;
    ++m_frameDrawCalls;
}

void MetalContextImpl::drawLine(f32 _width, SPVertex* _vertices) {
    (void)_width;
    if (!_vertices) return;
    graphics::Context::DrawTriangleParameters tp{};
    tp.mode = graphics::drawmode::LINES;
    tp.flatColors = false;
    tp.verticesCount = 2;
    tp.vertices = _vertices;
    tp.combiner = m_activeCombiner;
    drawTriangles(tp);
}

f32 MetalContextImpl::getMaxLineWidth() {
    // Metal supports 1.0px native lines; GLideN64 automatically promotes thicker lines to quads (_drawThickLine)
    return 1.0f;
}

bool MetalContextImpl::isSupported(graphics::SpecialFeatures _feature) const {
    switch (_feature) {
        case graphics::SpecialFeatures::BlitFramebuffer:          return true;
        case graphics::SpecialFeatures::WeakBlitFramebuffer:      return false;
        case graphics::SpecialFeatures::Multisampling:            return true;
        case graphics::SpecialFeatures::ImageTextures:            return false;
        case graphics::SpecialFeatures::ShaderProgramBinary:      return false; // Managed via MTLBinaryArchive
        case graphics::SpecialFeatures::DepthFramebufferTextures: return true;
        case graphics::SpecialFeatures::IntegerTextures:          return true;
        case graphics::SpecialFeatures::N64DepthWithFbFetchDepth: return false;
        case graphics::SpecialFeatures::FramebufferFetchColor:    return false;
        case graphics::SpecialFeatures::TextureBarrier:           return true;
        case graphics::SpecialFeatures::EglImage:                 return false;
        case graphics::SpecialFeatures::EglImageFramebuffer:      return false;
        case graphics::SpecialFeatures::DualSourceBlending:       return false;
    }
    return false;
}

s32 MetalContextImpl::getMaxMSAALevel() {
    id<MTLDevice> dev = device();
    if (!dev) return 1;
    if ([dev supportsTextureSampleCount:4]) return 4;
    if ([dev supportsTextureSampleCount:2]) return 2;
    return 1;
}

} // namespace MupenMetal

// Factory called by patched GLideN64/src/Graphics/Context.cpp
graphics::ContextImpl* RewindBox_CreateMetalContextImpl() {
    return new MupenMetal::MetalContextImpl();
}
