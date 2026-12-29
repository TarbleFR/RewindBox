// Copyright 2026 RewindBox
// Licensed under GPL-2.0-or-later.
//
// Complete native Apple Metal 4 / Metal 3 implementation of GLideN64's
// graphics::ContextImpl interface (zero OpenGL, zero glsm, zero Vulkan).

#ifndef MUPEN_METAL_CONTEXT_IMPL_H
#define MUPEN_METAL_CONTEXT_IMPL_H

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <atomic>
#include <cstdint>
#include <memory>
#include <mutex>
#include <unordered_map>
#include <vector>

#include <Graphics/ContextImpl.h>
#include <Graphics/ColorBufferReader.h>
#include <Graphics/PixelBuffer.h>

#include "mtl4_context.h"
#include "metal_Parameters.h"
#include "metal_Uniforms.h"
#include "metal_CombinerProgram.h"
#include "metal_SpecialShaders.h"

namespace MupenMetal {

struct MetalTextureObject {
    id<MTLTexture> tex = nil;
    MTLPixelFormat pixelFormat = MTLPixelFormatRGBA8Unorm;
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t sampleCount = 1;
    bool isRenderbuffer = false;
    bool isDepth = false;
    uint32_t srcInternalFormat = MUPEN_MTL_IFMT_RGBA8;
    // Sampler parameters
    uint32_t minFilter = MUPEN_MTL_FILTER_NEAREST;
    uint32_t magFilter = MUPEN_MTL_FILTER_NEAREST;
    uint32_t wrapS = MUPEN_MTL_WRAP_CLAMP;
    uint32_t wrapT = MUPEN_MTL_WRAP_CLAMP;
    uint32_t maxAnisotropy = 1;
};

struct MetalFramebufferObject {
    uint32_t colorHandle[5] = {0, 0, 0, 0, 0};
    uint32_t depthHandle = 0;
    bool colorValid = false;
    bool depthValid = false;
    bool pendingColorClear = false;
    bool pendingDepthClear = false;
    bool pendingColorDiscard = false;
    bool pendingDepthDiscard = false;
    float clearColor[4] = {0.0f, 0.0f, 0.0f, 0.0f};
};

struct PipelineKey {
    uint32_t shaderId = 0;
    uint16_t colorFmt = 0;
    uint16_t depthFmt = 0;
    uint8_t  sampleCount = 1;
    uint8_t  useDepthOut = 0;
    uint8_t  blendEnabled = 0;
    uint8_t  srcRGB = MUPEN_MTL_BLEND_ONE;
    uint8_t  dstRGB = MUPEN_MTL_BLEND_ZERO;
    uint8_t  srcA = MUPEN_MTL_BLEND_ONE;
    uint8_t  dstA = MUPEN_MTL_BLEND_ZERO;
    uint8_t  pad = 0;

    bool operator==(const PipelineKey& o) const {
        return shaderId == o.shaderId && colorFmt == o.colorFmt && depthFmt == o.depthFmt &&
               sampleCount == o.sampleCount && useDepthOut == o.useDepthOut &&
               blendEnabled == o.blendEnabled && srcRGB == o.srcRGB && dstRGB == o.dstRGB &&
               srcA == o.srcA && dstA == o.dstA;
    }
};

struct PipelineKeyHash {
    size_t operator()(const PipelineKey& k) const {
        uint64_t h = uint64_t(k.shaderId) * 0x9E3779B97F4A7C15ULL;
        h ^= (uint64_t(k.colorFmt) << 0) | (uint64_t(k.depthFmt) << 16) |
             (uint64_t(k.sampleCount) << 32) | (uint64_t(k.useDepthOut) << 40) |
             (uint64_t(k.blendEnabled) << 44);
        h *= 0xBF58476D1CE4E5B9ULL;
        h ^= (uint64_t(k.srcRGB) << 0) | (uint64_t(k.dstRGB) << 8) |
             (uint64_t(k.srcA) << 16) | (uint64_t(k.dstA) << 24);
        return size_t(h ^ (h >> 32));
    }
};

struct SamplerKey {
    uint8_t minF = 0;
    uint8_t magF = 0;
    uint8_t wrapS = 0;
    uint8_t wrapT = 0;
    uint8_t aniso = 1;
    bool operator==(const SamplerKey& o) const {
        return minF == o.minF && magF == o.magF && wrapS == o.wrapS && wrapT == o.wrapT && aniso == o.aniso;
    }
};

struct SamplerKeyHash {
    size_t operator()(const SamplerKey& k) const {
        return size_t(k.minF) | (size_t(k.magF) << 4) | (size_t(k.wrapS) << 8) |
               (size_t(k.wrapT) << 12) | (size_t(k.aniso) << 16);
    }
};

class MetalContextImpl final : public graphics::ContextImpl {
public:
    MetalContextImpl();
    ~MetalContextImpl() override;

    // Static global wiring installed by MupenMetalCore before starting GLideN64
    static void SetSharedRuntime(MetalRuntime* runtime, id<MTLLibrary> coreLibrary,
                                 id<MTLBinaryArchive> binaryArchive);
    static MetalContextImpl* ActiveInstance();

    // Default framebuffer (swap target) management called by MetalDisplayWindow
    void ensureDefaultFramebuffer(uint32_t width, uint32_t height);
    id<MTLTexture> finishFrameAndGetDefaultTexture(uint64_t* outSyncValue = nullptr);
    void flushPendingWorkBlocking();

    // Runtime telemetry
    uint32_t shaderCount() const { return m_shaderCount.load(std::memory_order_relaxed); }
    uint32_t pipelineCount() const { return static_cast<uint32_t>(m_psoCache.size()); }
    uint32_t lastFrameDrawCalls() const { return m_lastFrameDrawCalls.load(std::memory_order_relaxed); }
    uint32_t defaultWidth() const { return m_defaultWidth; }
    uint32_t defaultHeight() const { return m_defaultHeight; }

    // Internal hooks for CombinerProgram / SpecialShaders
    MetalRuntime* runtime() const { return m_runtime; }
    id<MTLDevice> device() const { return m_runtime ? m_runtime->Device() : nil; }
    id<MTLLibrary> coreLibrary() const { return m_coreLibrary; }
    id<MTLBinaryArchive> binaryArchive() const { return m_binaryArchive; }
    void setActiveCombiner(MetalCombinerProgram* prog);
    void setActiveSpecial(const MetalShaderBase* shader, const N64SpecialUniforms& uniforms);
    void registerShaderEntry(uint32_t shaderId, id<MTLFunction> colorFunc, id<MTLFunction> depthFunc,
                             MetalVertexKind vKind);
    void unregisterShaderEntry(uint32_t shaderId);
    id<MTLTexture> lookupTexture(uint32_t handle) const;
    bool readTextureRegionSync(uint32_t handle, s32 x, s32 y, u32 width, u32 height,
                               uint32_t colorFormat, uint32_t colorType, void* outDst, size_t dstBytes);
    bool readCurrentReadFboSync(s32 x, s32 y, u32 width, u32 height,
                                uint32_t colorFormat, uint32_t colorType, void* outDst, size_t dstBytes);

    // graphics::ContextImpl interface
    void init() override;
    void destroy() override;
    void setClampMode(graphics::ClampMode _mode) override;
    graphics::ClampMode getClampMode() override;
    void enable(graphics::EnableParam _parameter, bool _enable) override;
    u32 isEnabled(graphics::EnableParam _parameter) override;
    void cullFace(graphics::CullModeParam _mode) override;
    void enableDepthWrite(bool _enable) override;
    void setDepthCompare(graphics::CompareParam _mode) override;
    void setViewport(s32 _x, s32 _y, s32 _width, s32 _height) override;
    void setScissor(s32 _x, s32 _y, s32 _width, s32 _height) override;
    void setBlending(graphics::BlendParam _sfactor, graphics::BlendParam _dfactor) override;
    void setBlendingSeparate(graphics::BlendParam _sfactorcolor, graphics::BlendParam _dfactorcolor,
                             graphics::BlendParam _sfactoralpha, graphics::BlendParam _dfactoralpha) override;
    void setBlendColor(f32 _red, f32 _green, f32 _blue, f32 _alpha) override;
    void clearColorBuffer(f32 _red, f32 _green, f32 _blue, f32 _alpha) override;
    void clearColorBufferScissored(f32 _red, f32 _green, f32 _blue, f32 _alpha) override;
    void clearDepthBuffer() override;
    void setPolygonOffset(f32 _factor, f32 _units) override;
    graphics::ObjectHandle createTexture(graphics::Parameter _target) override;
    void deleteTexture(graphics::ObjectHandle _name) override;
    void init2DTexture(const graphics::Context::InitTextureParams& _params) override;
    void update2DTexture(const graphics::Context::UpdateTextureDataParams& _params) override;
    void setTextureParameters(const graphics::Context::TexParameters& _parameters) override;
    void bindTexture(const graphics::Context::BindTextureParameters& _params) override;
    void setTextureUnpackAlignment(s32 _param) override;
    s32 getTextureUnpackAlignment() const override;
    s32 getMaxTextureSize() const override;
    f32 getMaxAnisotropy() const override;
    void bindImageTexture(const graphics::Context::BindImageTextureParameters& _params) override;
    u32 convertInternalTextureFormat(u32 _format) const override;
    void textureBarrier() override;
    graphics::FramebufferTextureFormats* getFramebufferTextureFormats() override;
    graphics::ObjectHandle createFramebuffer() override;
    void deleteFramebuffer(graphics::ObjectHandle _name) override;
    void bindFramebuffer(graphics::BufferTargetParam _target, graphics::ObjectHandle _name) override;
    void invalidateFramebuffer(graphics::BufferTargetParam _target, graphics::BufferAttachmentParam _attachment) override;
    void addFrameBufferRenderTarget(const graphics::Context::FrameBufferRenderTarget& _params) override;
    graphics::ObjectHandle createRenderbuffer() override;
    void initRenderbuffer(const graphics::Context::InitRenderbufferParams& _params) override;
    bool blitFramebuffers(const graphics::Context::BlitFramebuffersParams& _params) override;
    void setDrawBuffers(u32 _num) override;
    graphics::PixelReadBuffer* createPixelReadBuffer(size_t _sizeInBytes) override;
    graphics::ColorBufferReader* createColorBufferReader(CachedTexture* _pTexture) override;
    bool isCombinerProgramBuilderObsolete() override;
    void resetCombinerProgramBuilder() override;
    graphics::CombinerProgram* createCombinerProgram(Combiner& _color, Combiner& _alpha, const CombinerKey& _key) override;
    bool saveShadersStorage(const graphics::Combiners& _combiners) override;
    bool loadShadersStorage(graphics::Combiners& _combiners) override;
    graphics::ShaderProgram* createDepthFogShader() override;
    graphics::TexrectDrawerShaderProgram* createTexrectDrawerDrawShader() override;
    graphics::ShaderProgram* createTexrectDrawerClearShader() override;
    graphics::ShaderProgram* createTexrectUpscaleCopyShader() override;
    graphics::ShaderProgram* createTexrectColorAndDepthUpscaleCopyShader() override;
    graphics::ShaderProgram* createTexrectDownscaleCopyShader() override;
    graphics::ShaderProgram* createTexrectColorAndDepthDownscaleCopyShader() override;
    graphics::ShaderProgram* createGammaCorrectionShader() override;
    graphics::ShaderProgram* createFXAAShader() override;
    graphics::TextDrawerShaderProgram* createTextDrawerShader() override;
    void resetShaderProgram() override;
    void drawTriangles(const graphics::Context::DrawTriangleParameters& _params) override;
    void drawRects(const graphics::Context::DrawRectParameters& _params) override;
    void drawLine(f32 _width, SPVertex* _vertices) override;
    f32 getMaxLineWidth() override;
    bool isSupported(graphics::SpecialFeatures _feature) const override;
    s32 getMaxMSAALevel() override;
    bool isError() const override { return false; }
    bool isFramebufferError() const override { return false; }

private:
    struct ShaderEntry {
        id<MTLFunction> colorFunc = nil;
        id<MTLFunction> depthFunc = nil;
        MetalVertexKind vertexKind = MetalVertexKind::Triangle;
    };

    void ensureCommandBuffer();
    void endRenderEncoder();
    bool ensureRenderEncoder();
    void ensureRingBuffers();
    uint64_t allocRingBytes(size_t bytes, size_t alignment, void** outCpuPtr, id<MTLBuffer>* outBuf);
    id<MTLRenderPipelineState> getOrCreatePipeline(const PipelineKey& key);
    id<MTLDepthStencilState> getOrCreateDepthStencil(bool depthTest, bool depthWrite, uint32_t compareFunc);
    id<MTLSamplerState> getOrCreateSampler(const SamplerKey& key);
    void applyDynamicEncoderState(id<MTLRenderCommandEncoder> enc, uint32_t targetW, uint32_t targetH);
    void bindActiveTextures(id<MTLRenderCommandEncoder> enc);
    void uploadTextureData(MetalTextureObject& obj, u32 x, u32 y, u32 w, u32 h,
                           u32 srcColorFmt, u32 srcDataType, const void* data);
    void encodeClearQuad(float r, float g, float b, float a, bool scissored);
    MetalFramebufferObject* getFbo(uint32_t handle);
    id<MTLTexture> resolveFboColorTex(uint32_t fboHandle, uint32_t* outW = nullptr, uint32_t* outH = nullptr);
    id<MTLTexture> resolveFboDepthTex(uint32_t fboHandle);

    MetalRuntime* m_runtime = nullptr;
    id<MTLLibrary> m_coreLibrary = nil;
    id<MTLBinaryArchive> m_binaryArchive = nil;

    // Precompiled vertex & utility functions from default.metallib
    id<MTLFunction> m_vsFuncs[7] = {nil};
    id<MTLFunction> m_fsClear = nil;
    id<MTLFunction> m_fsCopy = nil;
    id<MTLFunction> m_fsResolveMsaa = nil;

    // Dummy 1x1 fallback textures so Metal never sees a nil texture slot
    id<MTLTexture> m_dummyRgbaTex = nil;
    id<MTLTexture> m_dummyUintTex = nil;
    id<MTLTexture> m_dummyDepthTex = nil;
    id<MTLTexture> m_dummyMsaaTex = nil;

    // Default framebuffer (swapchain offscreen target handed to MetalPresenter)
    uint32_t m_defaultWidth = 640;
    uint32_t m_defaultHeight = 480;
    id<MTLTexture> m_defaultColorTex = nil;
    id<MTLTexture> m_defaultDepthTex = nil;
    MetalFramebufferObject m_defaultFbo{};

    // Active frame Metal command buffer & render encoder
    id<MTLCommandBuffer> m_cmdBuf = nil;
    id<MTLRenderCommandEncoder> m_renderEnc = nil;
    uint32_t m_encoderFboHandle = UINT32_MAX;
    uint32_t m_encoderTargetW = 0;
    uint32_t m_encoderTargetH = 0;
    MTLPixelFormat m_encoderColorFmt = MTLPixelFormatRGBA8Unorm;
    MTLPixelFormat m_encoderDepthFmt = MTLPixelFormatInvalid;
    uint32_t m_encoderSampleCount = 1;
    bool m_encoderHasDraws = false;

    // Triple-buffered shared ring buffer for vertices, indices, and uniforms (16 MiB/slot)
    static constexpr size_t kRingSlotBytes = 16u * 1024u * 1024u;
    id<MTLBuffer> m_ringBuffers[kMaxFramesInFlight] = {nil};
    uint64_t m_ringWaitValues[kMaxFramesInFlight] = {0};
    uint32_t m_ringSlot = 0;
    size_t m_ringOffset = 0;

    // Readback staging buffer (shared UMA memory)
    id<MTLBuffer> m_readbackBuf = nil;
    size_t m_readbackBufSize = 0;

    // Resource tables
    uint32_t m_nextHandle = 1;
    uint32_t m_nextShaderId = 100;
    std::unordered_map<uint32_t, MetalTextureObject> m_textures;
    std::unordered_map<uint32_t, MetalFramebufferObject> m_framebuffers;
    std::unordered_map<uint32_t, ShaderEntry> m_shaders;
    std::unordered_map<PipelineKey, id<MTLRenderPipelineState>, PipelineKeyHash> m_psoCache;
    std::unordered_map<uint32_t, id<MTLDepthStencilState>> m_depthStencilCache;
    std::unordered_map<SamplerKey, id<MTLSamplerState>, SamplerKeyHash> m_samplerCache;

    // Bound GLideN64 state
    uint32_t m_drawFbo = 0;
    uint32_t m_readFbo = 0;
    uint32_t m_boundTextures[8] = {0};
    graphics::ClampMode m_clampMode = graphics::ClampMode::ClippingEnabled;
    bool m_enables[MUPEN_MTL_EN_COUNT] = {false};
    uint32_t m_cullMode = MUPEN_MTL_CULL_BACK;
    bool m_depthWrite = false;
    uint32_t m_depthCompare = MUPEN_MTL_CMP_ALWAYS;
    s32 m_vpX = 0, m_vpY = 0, m_vpW = 640, m_vpH = 480;
    s32 m_scX = 0, m_scY = 0, m_scW = 640, m_scH = 480;
    bool m_blendSeparate = false;
    uint32_t m_srcRGB = MUPEN_MTL_BLEND_ONE;
    uint32_t m_dstRGB = MUPEN_MTL_BLEND_ZERO;
    uint32_t m_srcA = MUPEN_MTL_BLEND_ONE;
    uint32_t m_dstA = MUPEN_MTL_BLEND_ZERO;
    float m_blendColor[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float m_polyOffsetFactor = 0.0f;
    float m_polyOffsetUnits = 0.0f;
    s32 m_unpackAlignment = 4;

    // Currently active shader program
    MetalCombinerProgram* m_activeCombiner = nullptr;
    const MetalShaderBase* m_activeSpecial = nullptr;
    N64SpecialUniforms m_activeSpecialUniforms{};

    u32 m_combinerOptionsBits = 0;
    uint32_t m_frameDrawCalls = 0;
    std::atomic<uint32_t> m_lastFrameDrawCalls{0};
    std::atomic<uint32_t> m_shaderCount{0};

    // Temporary scratch buffers for texture format conversion
    std::vector<uint8_t> m_unpackScratch;
    std::vector<N64MetalTriangleVertex> m_triVertScratch;
    std::vector<N64MetalRectVertex> m_rectVertScratch;
};

} // namespace MupenMetal

#endif // MUPEN_METAL_CONTEXT_IMPL_H
