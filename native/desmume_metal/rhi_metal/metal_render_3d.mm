// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Native Apple Metal 4 Hardware 3D Renderer for Nintendo DS (`MetalRender3D : public Render3D`),
// with automatic Metal 3 fallback on iOS 18..25 and zero-copy UMA readback into GPUEngineA.

#import "metal_render_3d.h"

#define BOOL desmume_BOOL
#include "GPU.h"
#include "MMU.h"
#include "NDSSystem.h"
#include "gfx3d.h"
#include "texcache.h"
#ifdef REWINDBOX_PERF
#include "utils/rb_perf.h"
#endif
#undef BOOL

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstddef>
#include <cstring>
#include <mutex>
#include <unordered_map>
#include <vector>

namespace DesmumeMetal {

namespace {

// Exact 32-byte 16-byte-aligned vertex layout matching MSL Nds3DVertex with zero wasted padding
// (halves WriteCombined CPU writes & GPU vertex fetch bandwidth vs legacy 64-byte layout).
struct alignas(16) Nds3DVertex {
    float position[4];   // offset  0 (MSL float4)
    float texCoord[2];   // offset 16 (MSL float2, pre-normalized u/texW, v/texH)
    uint32_t colorRgba;  // offset 24 (MSL uint, packed RGBA8888)
    uint32_t polyFlags;  // offset 28 (MSL uint)
};
static_assert(sizeof(Nds3DVertex) == 32, "Nds3DVertex must match MSL 32-byte stride");
static_assert(offsetof(Nds3DVertex, texCoord) == 16, "Nds3DVertex.texCoord offset");
static_assert(offsetof(Nds3DVertex, colorRgba) == 24, "Nds3DVertex.colorRgba offset");
static_assert(offsetof(Nds3DVertex, polyFlags) == 28, "Nds3DVertex.polyFlags offset");

struct alignas(16) Nds3DFrameUniforms {
    uint32_t enableTexturing;
    uint32_t enableAlphaTest;
    uint32_t enableFog;
    uint32_t enableFogAlphaOnly;
    uint32_t enableEdgeMark;
    uint32_t shadingMode;
    uint32_t useWBuffer;
    uint32_t clearPolyID;
    float alphaTestRef;
    float clearDepth;
    float fogOffset;
    float fogStep;
    uint32_t fbWidth;
    uint32_t fbHeight;
    uint32_t texSmoothing;
    uint32_t write5551;
    float fogColor[4];
    float toonTable[32][4];
    float edgeColor[8][4];
    float fogDensity[32];
};
static_assert(sizeof(Nds3DFrameUniforms) == 848, "Nds3DFrameUniforms must match MSL layout");

struct DrawBatch {
    uint32_t firstVertex = 0;
    uint32_t vertexCount = 0;
    id<MTLTexture> texture = nil;
    uint32_t viewportVal = 0;
    uint8_t cullMode = 3; // 0=both, 1=front, 2=back, 3=none
    uint8_t polyID = 0;   // 0..63 (used for stencil polyID & shadow mask/render distinction)
    bool isShadow = false;
    bool isTranslucent = false; // DS translucent pass membership (stencil bit 0x40)
    bool blend = false;         // Color blending enabled (isTranslucent && alphaBlendGlobal)
    bool depthEqual = false;
    bool depthWrite = true;
    bool wireframe = false;
    bool noDiscard = false;
};

struct PolyWorkItem {
    uint32_t polyIndex = 0;
    uint32_t viewportVal = 0;
    uint32_t polyFlags = 0;
    uint32_t alphaShifted = 0xFF000000u;
    float invW = 1.0f;
    float invH = 1.0f;
    id<MTLTexture> texture = nil;
    uint8_t cullMode = 3;
    uint8_t polyID = 0;
    bool isShadow = false;
    bool isTranslucent = false;
    bool blend = false;
    bool depthEqual = false;
    bool depthWrite = true;
    bool wireframe = false;
    bool noDiscard = false;
};

struct CachedMetalTex {
    id<MTLTexture> texture = nil;
    id<MTLTexture> altTexture = nil; // Lazy 2nd slot for zero-stall animated texture reloads
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t scale = 1;
    uint64_t lastUsedFrame = 0;
    bool isOpaque = false;
};

static MetalRuntime* gRuntime = nullptr;
static id<MTLLibrary> gLibrary = nil;
static id<MTLBinaryArchive> gArchive = nil;
static std::mutex gSettingsMutex;
static Metal3DSettings gSettings{};
static std::atomic<uint32_t> gLastPolyCount{0};
static std::atomic<bool> gPressureFlush{false};
static std::atomic<uint64_t> gMetalDisplayToken{1};

static inline void Unpack555ToFloat4(u16 c, float out[4], float alpha = 1.0f) {
    out[0] = float((c >> 0) & 0x1F) / 31.0f;
    out[1] = float((c >> 5) & 0x1F) / 31.0f;
    out[2] = float((c >> 10) & 0x1F) / 31.0f;
    out[3] = alpha;
}

class MetalRender3D : public Render3D {
public:
    MetalRender3D() : Render3D() {
        _deviceInfo.renderID = RENDERID_METAL;
        _deviceInfo.renderName = "Apple Metal 4";
        _deviceInfo.isTexturingSupported = true;
        _deviceInfo.isEdgeMarkSupported = true;
        _deviceInfo.isFogSupported = true;
        _deviceInfo.isTextureSmoothingSupported = true;
        _deviceInfo.maxAnisotropy = 1.0f;
        _deviceInfo.maxSamples = 1;

        _internalRenderingFormat = NDSColorFormat_BGR888_Rev;
        _outputFormat = NDSColorFormat_BGR888_Rev;

        EnsurePipelines();
        EnsureTargets(_framebufferWidth, _framebufferHeight);
    }

    ~MetalRender3D() {
        if (gRuntime) gRuntime->WaitIdle();
        ReleaseTextureCache();
        ReleaseTargets();
        if (vertexBuf_ && gRuntime) gRuntime->UntrackAndDeferRelease(vertexBuf_);
        if (whiteTex_ && gRuntime) gRuntime->UntrackAndDeferRelease(whiteTex_);
        if (clearColorTex_ && gRuntime) gRuntime->UntrackAndDeferRelease(clearColorTex_);
        if (clearDepthTex_ && gRuntime) gRuntime->UntrackAndDeferRelease(clearDepthTex_);
        if (clearFogTex_ && gRuntime) gRuntime->UntrackAndDeferRelease(clearFogTex_);
    }

    ClipperMode GetPreferredPolygonClippingMode() const override {
        return ClipperMode_FullColorInterpolate;
    }

    NDSColorFormat RequestColorFormat(NDSColorFormat colorFormat) override {
        // Keep full 32-bit RGBA8888 internally and externally for crisp Metal 4 composition.
        _internalRenderingFormat = NDSColorFormat_BGR888_Rev;
        _outputFormat = (colorFormat == NDSColorFormat_BGR555_Rev)
                            ? NDSColorFormat_BGR666_Rev
                            : NDSColorFormat_BGR888_Rev;
        return _outputFormat;
    }

    FragmentColor* GetFramebuffer() override {
        if (_outputFormat == NDSColorFormat_BGR888_Rev && outColor8888Buf_[dispSlot_]) {
            return reinterpret_cast<FragmentColor*>(outColor8888Buf_[dispSlot_].contents);
        }
        return Render3D::GetFramebuffer();
    }

    u64 GetDisplayCacheToken() const override {
        if (_outputFormat != NDSColorFormat_BGR888_Rev || !hasValidDisp_ || !outColor8888Buf_[dispSlot_]) {
            return 0;
        }
        if (pendingFinish_ && drawSlot_ == dispSlot_) {
            return 0;
        }
        return slotToken_[dispSlot_];
    }

    bool BeginFrame3D(const bool willDisplayCapture) override {
        asyncFrameCounter_++;
        if (willDisplayCapture) {
            lastCaptureFrame_ = asyncFrameCounter_;
        }
        displayDeferred_ = false;
        if (!pendingFinish_) {
            if (hasValidDisp_) {
                dispShown_ = true;
            }
            return false;
        }
        // Steady 1-frame pipeline: if dispSlot_ holds a completed render that has NOT been
        // displayed yet (finished at VBlankEnd when the next render started), display it now
        // instead of jumping ahead to drawSlot_. Guarantees every 60 FPS 3D render is shown
        // once in strict monotonic order (0 duplicated frames, 0 skipped renders, 0 ms wait).
        const bool canDefer = !willDisplayCapture && hasValidDisp_ && drawSlot_ != dispSlot_ &&
                              (asyncFrameCounter_ - lastCaptureFrame_) >= 2u;
        if (canDefer && !dispShown_) {
            displayDeferred_ = true;
            dispShown_ = true;
#ifdef REWINDBOX_PERF
            rb_perf.deferredFrames++;
#endif
            return false;
        }
        // If Metal 4 3D already finished during VBlank (or 30 FPS game where dispSlot_ was
        // already shown and no new render replaced drawSlot_), flip immediately with 0 ms wait.
        if (gRuntime && gRuntime->Is3DComplete(pendingTimelineVal_)) {
            RenderFinish();
            dispShown_ = true;
            return true;
        }
        // Still drawing on transition frame: defer once to enter steady 1-frame pipelining.
        if (canDefer) {
            displayDeferred_ = true;
            dispShown_ = true;
#ifdef REWINDBOX_PERF
            rb_perf.deferredFrames++;
#endif
            return false;
        }
        return false;
    }

    bool IsDisplayDeferred() const override {
        return displayDeferred_;
    }

    void EndDisplayDeferral() override {
        lastCaptureFrame_ = asyncFrameCounter_;
        displayDeferred_ = false;
    }

    bool CanRenderStayInFlight() const override {
        return hasValidDisp_ && (drawSlot_ != dispSlot_);
    }

    bool IsRenderDoneInFlight() const override {
        return pendingFinish_ && CanRenderStayInFlight() && gRuntime &&
               gRuntime->Is3DComplete(pendingTimelineVal_);
    }

    bool WaitRenderBeforeNext() override {
        return true;
    }

    void ShowLatestRender() override {
        if (pendingFinish_) {
            RenderFinish();
        }
        displayDeferred_ = false;
        if (outColor8888Buf_[dispSlot_]) {
            hasValidDisp_ = true;
            dispShown_ = true;
            slotToken_[dispSlot_] = gMetalDisplayToken.fetch_add(1, std::memory_order_relaxed);
        }
    }

    Render3DError RenderPowerOff() override {
        if (pendingFinish_) {
            RenderFinish();
        }
        for (int i = 0; i < 2; ++i) {
            if (outColor8888Buf_[i]) {
                std::memset(outColor8888Buf_[i].contents, 0, outColor8888Buf_[i].length);
            }
            slotToken_[i] = 0;
        }
        hasValidDisp_ = false;
        dispShown_ = false;
        displayDeferred_ = false;
        drawSlot_ = 0;
        dispSlot_ = 0;
        return Render3D::RenderPowerOff();
    }

    Render3DError SetFramebufferSize(size_t w, size_t h) override {
        Render3DError err = Render3D::SetFramebufferSize(w, h);
        if (err != RENDER3DERROR_NOERR) return err;
        EnsureTargets(_framebufferWidth, _framebufferHeight);
        return RENDER3DERROR_NOERR;
    }

    Render3DError Reset() override {
        if (gRuntime) gRuntime->WaitIdle();
        ReleaseTextureCache();
        for (int i = 0; i < 2; ++i) {
            if (outColor8888Buf_[i]) {
                std::memset(outColor8888Buf_[i].contents, 0, outColor8888Buf_[i].length);
            }
            slotToken_[i] = 0;
        }
        if (outColor5551Buf_) {
            std::memset(outColor5551Buf_.contents, 0, outColor5551Buf_.length);
        }
        pendingFinish_ = false;
        displayDeferred_ = false;
        hasValidDisp_ = false;
        dispShown_ = false;
        drawSlot_ = 0;
        dispSlot_ = 0;
        lastCaptureFrame_ = 0;
        asyncFrameCounter_ = 0;
        flush16Cooldown_ = 0;
        didWrite5551ThisFrame_ = false;
        return Render3D::Reset();
    }

    Render3DError VramReconfigureSignal() override {
        // Let DeSmuME's TextureCache mark cached entries suspected-invalid so
        // GetTexture() compares VRAM/palette bytes and sets IsLoadNeeded() only
        // for textures that actually changed (avoiding full GPU cache rebuilds).
        return Render3D::VramReconfigureSignal();
    }

    Render3DError ApplyRenderingSettings(const GFX3D_State& renderState) override {
        Metal3DSettings s{};
        {
            std::lock_guard<std::mutex> lk(gSettingsMutex);
            s = gSettings;
        }
        CommonSettings.GFX3D_Texture = true;
        CommonSettings.GFX3D_EdgeMark = s.edgeMarking;
        CommonSettings.GFX3D_Fog = s.fogEnabled;
        CommonSettings.GFX3D_Renderer_TextureSmoothing = s.textureSmoothing;
        CommonSettings.GFX3D_Renderer_TextureScalingFactor = int(s.textureScaling);
        return Render3D::ApplyRenderingSettings(renderState);
    }

    Render3DError BeginRender(const GFX3D& engine) override {
        if (!gRuntime || !gRuntime->Device() || !EnsurePipelines()) {
            return RENDER3DERROR_NOERR;
        }
        // Ensure any in-flight 3D GPU submission has completed before we overwrite
        // shared vertex buffers, clear-image textures, or updated cached textures.
        if (pendingFinish_) {
            RenderFinish();
        }
        if (gPressureFlush.exchange(false, std::memory_order_acq_rel)) {
            ReleaseTextureCache();
        }
        EnsureTargets(_framebufferWidth, _framebufferHeight);
        drawSlot_ = (hasValidDisp_ && outColor8888Buf_[1u - dispSlot_]) ? (1u - dispSlot_) : 0u;

        frameCounter_++;
        _clippedPolyList = engine.clippedPolyList;
        _clippedPolyCount = engine.clippedPolyCount;
        _clippedPolyOpaqueCount = engine.clippedPolyOpaqueCount;
        gLastPolyCount.store(uint32_t(_clippedPolyCount), std::memory_order_relaxed);

        ApplyRenderingSettings(engine.renderState);
        SetTextureProcessingProperties();

        std::memset(&uniforms_, 0, sizeof(uniforms_));
        uniforms_.enableTexturing = _enableTextureSampling ? 1u : 0u;
        uniforms_.enableAlphaTest = engine.renderState.enableAlphaTest ? 1u : 0u;
        uniforms_.enableFog = _enableFog ? 1u : 0u;
        uniforms_.enableFogAlphaOnly = engine.renderState.enableFogAlphaOnly ? 1u : 0u;
        uniforms_.enableEdgeMark = _enableEdgeMark ? 1u : 0u;
        uniforms_.shadingMode = engine.renderState.shading;
        uniforms_.useWBuffer = engine.renderState.wbuffer ? 1u : 0u;
        uniforms_.clearPolyID = _clearAttributes.opaquePolyID;
        uniforms_.alphaTestRef = float(engine.renderState.alphaTestRef) / 31.0f;
        uniforms_.clearDepth = float(_clearAttributes.depth & 0xFFFFFFu) / 16777215.0f;
        uniforms_.fbWidth = uint32_t(_framebufferWidth);
        uniforms_.fbHeight = uint32_t(_framebufferHeight);
        uniforms_.texSmoothing = _enableTextureSmoothing ? 1u : 0u;

        useClearImage_ = false;
        clearColor_[0] = float(_clearColor6665.r) / 63.0f;
        clearColor_[1] = float(_clearColor6665.g) / 63.0f;
        clearColor_[2] = float(_clearColor6665.b) / 63.0f;
        clearColor_[3] = float(_clearColor6665.a) / 31.0f;
        clearDepth_ = double(_clearAttributes.depth & 0xFFFFFFu) / 16777215.0;
        clearFogBit_ = _clearAttributes.isFogged ? 1.0 : 0.0;

        return RENDER3DERROR_NOERR;
    }

    Render3DError UpdateToonTable(const u16* toonTableBuffer) override {
        if (!toonTableBuffer) return RENDER3DERROR_NOERR;
        for (int i = 0; i < 32; ++i) {
            Unpack555ToFloat4(LE_TO_LOCAL_16(toonTableBuffer[i]), uniforms_.toonTable[i], 1.0f);
        }
        return RENDER3DERROR_NOERR;
    }

    Render3DError ClearUsingImage(const u16* __restrict colorBuffer,
                                  const u32* __restrict depthBuffer,
                                  const u8* __restrict fogBuffer,
                                  const u8 opaquePolyID) override {
        if (!gRuntime || !gRuntime->Device() || !colorBuffer || !depthBuffer || !fogBuffer) {
            return RENDER3DERROR_NOERR;
        }
        EnsureClearImageTextures();
        if (!clearColorTex_ || !clearDepthTex_ || !clearFogTex_) return RENDER3DERROR_NOERR;

        constexpr size_t kN = GPU_FRAMEBUFFER_NATIVE_WIDTH * GPU_FRAMEBUFFER_NATIVE_HEIGHT;
        clearRgbaScratch_.resize(kN);
        clearDepthScratch_.resize(kN);
        clearFogScratch_.resize(kN);

        for (size_t i = 0; i < kN; ++i) {
            const u16 c = colorBuffer[i];
            const uint8_t r = uint8_t(((c >> 0) & 0x1F) * 255u / 31u);
            const uint8_t g = uint8_t(((c >> 5) & 0x1F) * 255u / 31u);
            const uint8_t b = uint8_t(((c >> 10) & 0x1F) * 255u / 31u);
            const uint8_t a = (c & 0x8000u) ? 255u : 0u;
            clearRgbaScratch_[i] = uint32_t(r) | (uint32_t(g) << 8) | (uint32_t(b) << 16) | (uint32_t(a) << 24);
            clearDepthScratch_[i] = float(depthBuffer[i] & 0xFFFFFFu) / 16777215.0f;
            clearFogScratch_[i] = fogBuffer[i] ? 255u : 0u;
        }

        [clearColorTex_ replaceRegion:MTLRegionMake2D(0, 0, GPU_FRAMEBUFFER_NATIVE_WIDTH, GPU_FRAMEBUFFER_NATIVE_HEIGHT)
                          mipmapLevel:0
                            withBytes:clearRgbaScratch_.data()
                          bytesPerRow:GPU_FRAMEBUFFER_NATIVE_WIDTH * 4u];
        [clearDepthTex_ replaceRegion:MTLRegionMake2D(0, 0, GPU_FRAMEBUFFER_NATIVE_WIDTH, GPU_FRAMEBUFFER_NATIVE_HEIGHT)
                          mipmapLevel:0
                            withBytes:clearDepthScratch_.data()
                          bytesPerRow:GPU_FRAMEBUFFER_NATIVE_WIDTH * 4u];
        [clearFogTex_ replaceRegion:MTLRegionMake2D(0, 0, GPU_FRAMEBUFFER_NATIVE_WIDTH, GPU_FRAMEBUFFER_NATIVE_HEIGHT)
                        mipmapLevel:0
                          withBytes:clearFogScratch_.data()
                        bytesPerRow:GPU_FRAMEBUFFER_NATIVE_WIDTH];

        uniforms_.clearPolyID = opaquePolyID;
        useClearImage_ = true;
        return RENDER3DERROR_NOERR;
    }

    Render3DError ClearUsingValues(const FragmentColor& clearColor6665,
                                   const FragmentAttributes& clearAttributes) override {
        useClearImage_ = false;
        clearColor_[0] = float(clearColor6665.r) / 63.0f;
        clearColor_[1] = float(clearColor6665.g) / 63.0f;
        clearColor_[2] = float(clearColor6665.b) / 63.0f;
        clearColor_[3] = float(clearColor6665.a) / 31.0f;
        clearDepth_ = double(clearAttributes.depth & 0xFFFFFFu) / 16777215.0;
        clearFogBit_ = clearAttributes.isFogged ? 1.0 : 0.0;
        uniforms_.clearPolyID = clearAttributes.opaquePolyID;
        return RENDER3DERROR_NOERR;
    }

    Render3DError RenderGeometry(const GFX3D_State& renderState,
                                 const POLYLIST* /*polyList*/,
                                 const INDEXLIST* /*indexList*/) override {
        batches_.clear();
        workItems_.clear();
        if (!_clippedPolyList || _clippedPolyCount == 0 || !gRuntime || !gRuntime->Device()) {
            return RENDER3DERROR_NOERR;
        }

        const bool alphaBlendGlobal = renderState.enableAlphaBlending != 0;
        workItems_.reserve(_clippedPolyCount);

        uint32_t lastTexParam = UINT32_MAX;
        uint32_t lastTexPal = UINT32_MAX;
        id<MTLTexture> lastTex = nil;
        bool lastTexOpaque = false;
        float lastInvW = 1.0f;
        float lastInvH = 1.0f;
        size_t totalVerts = 0;

        // Pass 1: resolve textures, classify polygons, and accumulate exact vertex count.
        for (size_t i = 0; i < _clippedPolyCount; ++i) {
            const CPoly& cpoly = _clippedPolyList[i];
            const int vCount = static_cast<int>(cpoly.type);
            if (!cpoly.poly || vCount < 3 || vCount > MAX_CLIPPED_VERTS) continue;
            const POLY& poly = *cpoly.poly;
            const uint8_t cullMode = poly.attribute.SurfaceCullingMode;
            if (cullMode == 0) continue; // Cull front & back

            const bool isShadow = (poly.attribute.Mode == POLYGON_MODE_SHADOW);
            const uint8_t polyID = uint8_t(poly.attribute.PolygonID & 0x3Fu);
            const bool isTranslucent = (i >= _clippedPolyOpaqueCount);
            const bool isWireframe = poly.isWireframe() && !isShadow;
            const bool polyEnableTex = _enableTextureSampling && !isShadow && (poly.texParam.PackedFormat != TEXMODE_NONE);

            id<MTLTexture> tex = whiteTex_;
            bool texIsOpaque = true;
            float invW = 1.0f;
            float invH = 1.0f;
            if (polyEnableTex) {
                const uint32_t tp = poly.texParam.value;
                const uint32_t pal = poly.texPalette;
                if (lastTex && tp == lastTexParam && pal == lastTexPal) {
                    tex = lastTex;
                    texIsOpaque = lastTexOpaque;
                    invW = lastInvW;
                    invH = lastInvH;
                } else {
                    tex = ResolveMetalTexture(poly, &texIsOpaque);
                    const uint32_t tw = 8u << poly.texParam.SizeShiftS;
                    const uint32_t th = 8u << poly.texParam.SizeShiftT;
                    invW = 1.0f / float(std::max(1u, tw));
                    invH = 1.0f / float(std::max(1u, th));
                    lastTexParam = tp;
                    lastTexPal = pal;
                    lastTex = tex;
                    lastTexOpaque = texIsOpaque;
                    lastInvW = invW;
                    lastInvH = invH;
                }
            }

            const uint32_t wrapS = poly.texParam.RepeatS_Enable
                                       ? (poly.texParam.MirroredRepeatS_Enable ? 2u : 1u)
                                       : 0u;
            const uint32_t wrapT = poly.texParam.RepeatT_Enable
                                       ? (poly.texParam.MirroredRepeatT_Enable ? 2u : 1u)
                                       : 0u;
            const bool singleBitAlpha =
                (poly.texParam.PackedFormat == TEXMODE_I2 ||
                 poly.texParam.PackedFormat == TEXMODE_I4 ||
                 poly.texParam.PackedFormat == TEXMODE_I8 ||
                 poly.texParam.PackedFormat == TEXMODE_4X4 ||
                 poly.texParam.PackedFormat == TEXMODE_16BPP);

            PolyWorkItem item{};
            item.polyIndex = uint32_t(i);
            item.viewportVal = poly.viewport;
            item.polyFlags =
                (uint32_t(polyID) << 0u) |
                (uint32_t(poly.attribute.Mode & 0x03u) << 6u) |
                (polyEnableTex ? (1u << 8u) : 0u) |
                (poly.attribute.Fog_Enable ? (1u << 9u) : 0u) |
                (isWireframe ? (1u << 10u) : 0u) |
                (poly.attribute.DepthEqualTest_Enable ? (1u << 11u) : 0u) |
                (singleBitAlpha ? (1u << 12u) : 0u) |
                (wrapS << 15u) |
                (wrapT << 17u);
            const uint32_t a8 = isWireframe ? 255u : ((uint32_t(poly.attribute.Alpha) * 255u + 15u) / 31u);
            item.alphaShifted = a8 << 24u;
            item.invW = invW;
            item.invH = invH;
            item.texture = tex;
            item.cullMode = cullMode;
            item.polyID = polyID;
            item.isShadow = isShadow;
            item.isTranslucent = isTranslucent;
            item.blend = isTranslucent && alphaBlendGlobal;
            item.depthEqual = (poly.attribute.DepthEqualTest_Enable != 0);
            item.depthWrite = !isTranslucent || (poly.attribute.TranslucentDepthWrite_Enable != 0);
            item.wireframe = isWireframe;
            item.noDiscard = !isShadow && !isTranslucent && !item.blend &&
                             (poly.attribute.Alpha == 31u || isWireframe) &&
                             (!polyEnableTex || texIsOpaque);

            totalVerts += isWireframe ? (size_t(vCount) * 2u) : (size_t(vCount - 2) * 3u);
            workItems_.push_back(item);
        }

        if (totalVerts == 0 || workItems_.empty()) {
            if ((frameCounter_ & 31u) == 0u) {
                texCache.Evict();
            }
            return RENDER3DERROR_NOERR;
        }

        // Batch contiguous runs of standard opaque depth-writing polygons by state:
        // (1) draws discard-free solid HSR polygons FIRST to prime the Z-buffer before alpha-tested
        //     foliage/fences, and (2) merges draw calls sharing identical texture/cull/polyID state.
        // Shadows, depthEqual decals, wireframes, and ALL translucent polygons stay strictly ordered.
        const size_t nItems = workItems_.size();
        size_t pos = 0;
        while (pos < nItems) {
            auto isSortableOpaque = [](const PolyWorkItem& it) {
                return !it.isTranslucent && !it.isShadow && !it.wireframe && !it.depthEqual && it.depthWrite;
            };
            if (!isSortableOpaque(workItems_[pos])) {
                pos++;
                continue;
            }
            size_t runEnd = pos + 1u;
            while (runEnd < nItems && isSortableOpaque(workItems_[runEnd])) {
                runEnd++;
            }
            if ((runEnd - pos) > 1u) {
                std::stable_sort(workItems_.begin() + ptrdiff_t(pos),
                                 workItems_.begin() + ptrdiff_t(runEnd),
                                 [](const PolyWorkItem& a, const PolyWorkItem& b) {
                                     if (a.viewportVal != b.viewportVal) return a.viewportVal < b.viewportVal;
                                     if (a.noDiscard != b.noDiscard) return a.noDiscard > b.noDiscard;
                                     const uintptr_t ta = reinterpret_cast<uintptr_t>((__bridge void*)a.texture);
                                     const uintptr_t tb = reinterpret_cast<uintptr_t>((__bridge void*)b.texture);
                                     if (ta != tb) return ta < tb;
                                     if (a.cullMode != b.cullMode) return a.cullMode < b.cullMode;
                                     return a.polyID < b.polyID;
                                 });
            }
            pos = runEnd;
        }

        const size_t neededBytes = totalVerts * sizeof(Nds3DVertex);
        if (!vertexBuf_ || vertexBuf_.length < neededBytes) {
            if (vertexBuf_) gRuntime->UntrackAndDeferRelease(vertexBuf_);
            const size_t cap = std::max<size_t>(neededBytes, 512u * 1024u);
            vertexBuf_ = [gRuntime->Device()
                newBufferWithLength:cap
                            options:MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined];
            if (vertexBuf_) {
                vertexBuf_.label = @"DesmumeMetal.3D.Vertices";
                gRuntime->TrackResource(vertexBuf_);
            }
        }
        if (!vertexBuf_) return RENDER3DERROR_NOERR;
        Nds3DVertex* __restrict dstVerts = static_cast<Nds3DVertex*>(vertexBuf_.contents);
        size_t vtxWrite = 0;

        static constexpr float kRgb63To255 = 255.0f / 63.0f;
        batches_.reserve(std::min<size_t>(nItems, 512u));

        // Pass 2: stream compact 32-byte vertices directly into WriteCombined GPU memory and merge batches.
        for (const PolyWorkItem& item : workItems_) {
            const CPoly& cpoly = _clippedPolyList[item.polyIndex];
            const int vCount = static_cast<int>(cpoly.type);
            const uint32_t firstVtx = uint32_t(vtxWrite);

            auto emitVert = [&](const VERT& v) {
                if (vtxWrite >= totalVerts) return;
                Nds3DVertex& mv = dstVerts[vtxWrite++];
                mv.position[0] = v.coord[0];
                mv.position[1] = v.coord[1];
                mv.position[2] = v.coord[2];
                mv.position[3] = v.coord[3];
                mv.texCoord[0] = v.texcoord[0] * item.invW;
                mv.texCoord[1] = v.texcoord[1] * item.invH;
                const uint32_t r8 = uint32_t(std::clamp(int(v.fcolor[0] * kRgb63To255 + 0.5f), 0, 255));
                const uint32_t g8 = uint32_t(std::clamp(int(v.fcolor[1] * kRgb63To255 + 0.5f), 0, 255));
                const uint32_t b8 = uint32_t(std::clamp(int(v.fcolor[2] * kRgb63To255 + 0.5f), 0, 255));
                mv.colorRgba = r8 | (g8 << 8u) | (b8 << 16u) | item.alphaShifted;
                mv.polyFlags = item.polyFlags;
            };

            if (item.wireframe) {
                for (int k = 0; k < vCount; ++k) {
                    emitVert(cpoly.clipVerts[k]);
                    emitVert(cpoly.clipVerts[(k + 1) % vCount]);
                }
            } else {
                for (int k = 1; k + 1 < vCount; ++k) {
                    emitVert(cpoly.clipVerts[0]);
                    emitVert(cpoly.clipVerts[k]);
                    emitVert(cpoly.clipVerts[k + 1]);
                }
            }

            const uint32_t addedVerts = uint32_t(vtxWrite) - firstVtx;
            if (addedVerts == 0) continue;

            if (!batches_.empty()) {
                DrawBatch& prev = batches_.back();
                if (prev.texture == item.texture &&
                    prev.viewportVal == item.viewportVal &&
                    prev.cullMode == item.cullMode &&
                    prev.polyID == item.polyID &&
                    prev.isShadow == item.isShadow &&
                    prev.isTranslucent == item.isTranslucent &&
                    prev.blend == item.blend &&
                    prev.depthEqual == item.depthEqual &&
                    prev.depthWrite == item.depthWrite &&
                    prev.wireframe == item.wireframe &&
                    prev.noDiscard == item.noDiscard) {
                    prev.vertexCount += addedVerts;
                    continue;
                }
            }

            DrawBatch b{};
            b.firstVertex = firstVtx;
            b.vertexCount = addedVerts;
            b.texture = item.texture;
            b.viewportVal = item.viewportVal;
            b.cullMode = item.cullMode;
            b.polyID = item.polyID;
            b.isShadow = item.isShadow;
            b.isTranslucent = item.isTranslucent;
            b.blend = item.blend;
            b.depthEqual = item.depthEqual;
            b.depthWrite = item.depthWrite;
            b.wireframe = item.wireframe;
            b.noDiscard = item.noDiscard;
            batches_.push_back(b);
        }

        // Release ARC texture refs held by temporary workItems_ immediately.
        workItems_.clear();

        // Keep DeSmuME's CPU TextureCache bounded (amortized every 32 frames) and evict stale GPU textures
        if ((frameCounter_ & 31u) == 0u) {
            texCache.Evict();
        }
        if ((frameCounter_ & 127u) == 0u && texMap_.size() > 256u) {
            EvictOldTextures();
        }
        return RENDER3DERROR_NOERR;
    }

    Render3DError RenderEdgeMarking(const u16* colorTable, const bool /*useAntialias*/) override {
        if (!colorTable) return RENDER3DERROR_NOERR;
        for (int i = 0; i < 8; ++i) {
            Unpack555ToFloat4(LE_TO_LOCAL_16(colorTable[i]), uniforms_.edgeColor[i], 1.0f);
        }
        return RENDER3DERROR_NOERR;
    }

    Render3DError RenderFog(const u8* densityTable,
                            const u32 color,
                            const u16 offset,
                            const u8 shift,
                            const bool alphaOnly) override {
        const u32 c = LE_TO_LOCAL_32(color);
        Unpack555ToFloat4(u16(c & 0x7FFFu), uniforms_.fogColor, float((c >> 16) & 0x1Fu) / 31.0f);
        uniforms_.enableFogAlphaOnly = alphaOnly ? 1u : 0u;
        uniforms_.fogOffset = float(uint32_t(offset & 0x7FFFu) << 9u) / 16777215.0f;
        const uint32_t stepInt = (0x400u >> std::min<uint8_t>(shift, 10u)) << 9u;
        uniforms_.fogStep = float(stepInt) / 16777215.0f;
        if (densityTable) {
            for (int i = 0; i < 32; ++i) {
                uniforms_.fogDensity[i] = float(densityTable[i] & 0x7Fu) / 127.0f;
            }
        }
        return RENDER3DERROR_NOERR;
    }

    Render3DError EndRender(const u64 /*frameCount*/) override {
        id<MTLBuffer> outBuf = outColor8888Buf_[drawSlot_];
        if (!gRuntime || !gRuntime->Device() || !polyInfoTex_ || !depthTex_ || !stencilTex_ || !outBuf) {
            return RENDER3DERROR_NOERR;
        }

        @autoreleasepool {
            const bool want5551 = (flush16Cooldown_ > 0u);
            if (flush16Cooldown_ > 0u) {
                flush16Cooldown_--;
            }
            if (want5551) {
                EnsureOut5551Buffer();
            }
            const bool actualWrite5551 = want5551 && (outColor5551Buf_ != nil);
            uniforms_.write5551 = actualWrite5551 ? 1u : 0u;
            didWrite5551ThisFrame_ = actualWrite5551;
            id<MTLBuffer> out16Buf = actualWrite5551 ? outColor5551Buf_ : outBuf;

            const bool needPostAux = (uniforms_.enableEdgeMark != 0u) || (uniforms_.enableFog != 0u) ||
                                     (!postCopyFastPso_ && (actualWrite5551 || !outColor8888Tex_[drawSlot_]));
            if (needPostAux && auxMemoryless_) {
                UpgradeAuxTargetsToPrivate();
                if (!polyInfoTex_ || !depthTex_) return RENDER3DERROR_NOERR;
            }

            // Direct TBDR linear render target fast path: when neither EdgeMark/Fog nor 5551 capture
            // is active, Apple Silicon TBDR writes straight from tile SRAM into outColor8888Buf_[drawSlot_]
            // — eliminating colorTex_ (19.66 MiB VRAM) and the entire nds3d_post_copy_fast compute pass
            // (-39.32 MiB/frame DRAM traffic at 10x!).
            const bool directLinearOut = !needPostAux && !actualWrite5551 && (outColor8888Tex_[drawSlot_] != nil);
            id<MTLTexture> activeColorTarget = directLinearOut ? outColor8888Tex_[drawSlot_] : EnsurePrivateColorTarget();
            if (!activeColorTarget) return RENDER3DERROR_NOERR;

            Frame3DPacket pkt = gRuntime->Begin3DFrame(@"DesmumeMetal.3D");

            UniformSlice uSlice = gRuntime->Alloc3DUniform(sizeof(uniforms_));
            if (uSlice.cpuPtr) {
                std::memcpy(uSlice.cpuPtr, &uniforms_, sizeof(uniforms_));
            }

            const bool useZBufFast = (uniforms_.useWBuffer == 0u) &&
                                     geomOpaqueZBufPso_ && geomBlendZBufPso_ && geomShadowStencilZBufPso_;
            id<MTLRenderPipelineState> activeOpaquePso = useZBufFast ? geomOpaqueZBufPso_ : geomOpaquePso_;
            id<MTLRenderPipelineState> activeOpaqueNoDiscardPso =
                (useZBufFast && geomOpaqueZBufNoDiscardPso_) ? geomOpaqueZBufNoDiscardPso_ : activeOpaquePso;
            id<MTLRenderPipelineState> activeBlendPso = useZBufFast ? geomBlendZBufPso_ : geomBlendPso_;
            id<MTLRenderPipelineState> activeShadowPso = useZBufFast ? geomShadowStencilZBufPso_ : geomShadowStencilPso_;

            auto makeViewport = [&](uint32_t vpVal) -> MTLViewport {
                VIEWPORT vp{};
                vp.decode(vpVal);
                const double sx = double(_framebufferWidth) / double(GPU_FRAMEBUFFER_NATIVE_WIDTH);
                const double sy = double(_framebufferHeight) / double(GPU_FRAMEBUFFER_NATIVE_HEIGHT);
                const double w = std::max(1.0, double(vp.width) * sx);
                const double h = std::max(1.0, double(vp.height) * sy);
                const double x = double(vp.x) * sx;
                // DS viewport y=0 is bottom of 192-line display; convert to Metal top-down originY
                const double topDs = double(GPU_FRAMEBUFFER_NATIVE_HEIGHT) - double(vp.y + vp.height);
                const double y = std::clamp(topDs * sy, 0.0, double(_framebufferHeight) - 1.0);
                MTLViewport mv{};
                mv.originX = std::clamp(x, 0.0, double(_framebufferWidth) - 1.0);
                mv.originY = y;
                mv.width = std::min(w, double(_framebufferWidth) - mv.originX);
                mv.height = std::min(h, double(_framebufferHeight) - mv.originY);
                mv.znear = 0.0;
                mv.zfar = 1.0;
                return mv;
            };

            auto selectOpaqueDss = [&](bool depthEqual, bool depthWrite) -> id<MTLDepthStencilState> {
                const int idx = (depthEqual ? 2 : 0) | (depthWrite ? 1 : 0);
                return dssOpaque_[idx];
            };

            auto selectTranslucentDss = [&](bool depthEqual, bool depthWrite) -> id<MTLDepthStencilState> {
                const int idx = (depthEqual ? 2 : 0) | (depthWrite ? 1 : 0);
                return dssTranslucent_[idx];
            };

            auto selectShadowPass5Dss = [&](bool depthEqual, bool depthWrite) -> id<MTLDepthStencilState> {
                const int idx = (depthEqual ? 2 : 0) | (depthWrite ? 1 : 0);
                return dssShadowPass5_[idx];
            };

            auto selectCull = [&](uint8_t dsCull) -> MTLCullMode {
                // DS SurfaceCullingMode: 1=cull front, 2=cull back, 3=none
                if (dsCull == 1) return MTLCullModeFront;
                if (dsCull == 2) return MTLCullModeBack;
                return MTLCullModeNone;
            };

#if DM_HAS_METAL4_SDK
            if (pkt.useMetal4 && pkt.m4CmdBuf && uSlice.cpuPtr) {
                if (@available(iOS 26.0, *)) {
                    id<MTL4CommandBuffer> cb4 = pkt.m4CmdBuf;
                    MTL4RenderPassDescriptor* rp = [MTL4RenderPassDescriptor new];
                    rp.colorAttachments[0].texture = activeColorTarget;
                    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                    rp.colorAttachments[0].clearColor =
                        MTLClearColorMake(clearColor_[0], clearColor_[1], clearColor_[2], clearColor_[3]);

                    rp.colorAttachments[1].texture = polyInfoTex_;
                    rp.colorAttachments[1].loadAction = MTLLoadActionClear;
                    rp.colorAttachments[1].storeAction = needPostAux ? MTLStoreActionStore : MTLStoreActionDontCare;
                    rp.colorAttachments[1].clearColor = MTLClearColorMake(
                        double(uniforms_.clearPolyID) / 63.0, 0.0, clearFogBit_, 1.0);

                    rp.depthAttachment.texture = depthTex_;
                    rp.depthAttachment.loadAction = MTLLoadActionClear;
                    rp.depthAttachment.storeAction = needPostAux ? MTLStoreActionStore : MTLStoreActionDontCare;
                    rp.depthAttachment.clearDepth = clearDepth_;

                    rp.stencilAttachment.texture = stencilTex_;
                    rp.stencilAttachment.loadAction = MTLLoadActionClear;
                    rp.stencilAttachment.storeAction = MTLStoreActionDontCare;
                    rp.stencilAttachment.clearStencil = uniforms_.clearPolyID & 0x3Fu;

                    id<MTL4RenderCommandEncoder> enc = [cb4 renderCommandEncoderWithDescriptor:rp];
                    if (enc) {
                        enc.label = @"DesmumeMetal.3D.Geom4";
                        [enc setFrontFacingWinding:MTLWindingCounterClockwise];
                        id<MTL4ArgumentTable> tv = pkt.m4ArgTableV;
                        id<MTL4ArgumentTable> tf = pkt.m4ArgTableF;
                        [enc setArgumentTable:tv atStages:MTLRenderStageVertex];
                        [enc setArgumentTable:tf atStages:MTLRenderStageFragment];

                        if (useClearImage_ && clearImagePso_ && clearColorTex_ && clearDepthTex_ && clearFogTex_) {
                            [enc setRenderPipelineState:clearImagePso_];
                            [enc setDepthStencilState:dssAlwaysWrite_];
                            [enc setStencilReferenceValue:(uniforms_.clearPolyID & 0x3Fu)];
                            [enc setCullMode:MTLCullModeNone];
                            [tf setTexture:clearColorTex_.gpuResourceID atIndex:0];
                            [tf setTexture:clearDepthTex_.gpuResourceID atIndex:1];
                            [tf setTexture:clearFogTex_.gpuResourceID atIndex:2];
                            [tf setAddress:uSlice.gpuAddress atIndex:0];
                            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                        }

                        if (!batches_.empty() && vertexBuf_) {
                            [tv setAddress:vertexBuf_.gpuAddress atIndex:0];
                            [tf setAddress:uSlice.gpuAddress atIndex:0];

                            uint32_t lastVp = UINT32_MAX;
                            uint8_t lastCull = 0xFFu;
                            uint32_t lastStencilRef = UINT32_MAX;
                            id<MTLRenderPipelineState> lastPso = nil;
                            id<MTLDepthStencilState> lastDss = nil;
                            id<MTLTexture> lastTexBound = nil;
                            auto bindPso = [&](id<MTLRenderPipelineState> pso) {
                                if (pso && pso != lastPso) {
                                    [enc setRenderPipelineState:pso];
                                    lastPso = pso;
                                }
                            };
                            auto bindDss = [&](id<MTLDepthStencilState> dss) {
                                if (dss && dss != lastDss) {
                                    [enc setDepthStencilState:dss];
                                    lastDss = dss;
                                }
                            };
                            auto bindStencil = [&](uint32_t ref) {
                                if (ref != lastStencilRef) {
                                    [enc setStencilReferenceValue:ref];
                                    lastStencilRef = ref;
                                }
                            };
                            auto bindTex = [&](id<MTLTexture> tex) {
                                id<MTLTexture> t = tex ?: whiteTex_;
                                if (t != lastTexBound) {
                                    [tf setTexture:t.gpuResourceID atIndex:0];
                                    lastTexBound = t;
                                }
                            };

                            for (const DrawBatch& b : batches_) {
                                if (b.viewportVal != lastVp) {
                                    [enc setViewport:makeViewport(b.viewportVal)];
                                    lastVp = b.viewportVal;
                                }
                                if (b.cullMode != lastCull) {
                                    [enc setCullMode:selectCull(b.cullMode)];
                                    lastCull = b.cullMode;
                                }
                                const MTLPrimitiveType prim =
                                    b.wireframe ? MTLPrimitiveTypeLine : MTLPrimitiveTypeTriangle;

                                if (b.isShadow) {
                                    const int de = b.depthEqual ? 1 : 0;
                                    if (!activeShadowPso) continue;
                                    if (b.polyID == 0u) {
                                        bindPso(activeShadowPso);
                                        bindDss(dssShadowMask_[de]);
                                        bindStencil(0x80u);
                                        [enc drawPrimitives:prim vertexStart:b.firstVertex vertexCount:b.vertexCount];
                                    } else {
                                        bindPso(activeShadowPso);
                                        bindDss(dssShadowPass2_[de]);
                                        bindStencil(b.polyID);
                                        [enc drawPrimitives:prim vertexStart:b.firstVertex vertexCount:b.vertexCount];

                                        if (b.isTranslucent) {
                                            bindDss(dssShadowPass3_[de]);
                                            bindStencil(0xC0u | b.polyID);
                                            [enc drawPrimitives:prim vertexStart:b.firstVertex vertexCount:b.vertexCount];
                                        }

                                        bindDss(dssShadowPass4_[de]);
                                        bindStencil((b.isTranslucent ? 0xC0u : 0x80u) | b.polyID);
                                        [enc drawPrimitives:prim vertexStart:b.firstVertex vertexCount:b.vertexCount];

                                        id<MTLRenderPipelineState> colorPso = b.blend ? activeBlendPso : activeOpaquePso;
                                        if (!colorPso) continue;
                                        bindPso(colorPso);
                                        bindDss(selectShadowPass5Dss(b.depthEqual, b.depthWrite));
                                        bindStencil(0x80u);
                                        bindTex(whiteTex_);
                                        [enc drawPrimitives:prim vertexStart:b.firstVertex vertexCount:b.vertexCount];
                                    }
                                } else {
                                    id<MTLRenderPipelineState> pso =
                                        b.blend ? activeBlendPso
                                                : (b.noDiscard ? activeOpaqueNoDiscardPso : activeOpaquePso);
                                    if (!pso) continue;
                                    bindPso(pso);
                                    if (b.isTranslucent) {
                                        bindDss(selectTranslucentDss(b.depthEqual, b.depthWrite));
                                        bindStencil(0x40u | b.polyID);
                                    } else {
                                        bindDss(selectOpaqueDss(b.depthEqual, b.depthWrite));
                                        bindStencil(b.polyID);
                                    }
                                    bindTex(b.texture);
                                    [enc drawPrimitives:prim vertexStart:b.firstVertex vertexCount:b.vertexCount];
                                }
                            }
                        }
                        [enc endEncoding];
                    }

                    // Post-3D compute: skipped completely on directLinearOut!
                    if (!directLinearOut) {
                        id<MTL4ComputeCommandEncoder> cenc = [cb4 computeCommandEncoder];
                        if (cenc && (postCopyFastPso_ || postComputePso_)) {
                            cenc.label = needPostAux ? @"DesmumeMetal.3D.Post4" : @"DesmumeMetal.3D.Copy4";
                            [cenc barrierAfterQueueStages:MTLStageAll
                                             beforeStages:MTLStageDispatch
                                        visibilityOptions:MTL4VisibilityOptionDevice];
                            id<MTL4ArgumentTable> tc = pkt.m4ArgTableC;
                            [cenc setArgumentTable:tc];
                            if (!needPostAux && postCopyFastPso_) {
                                [cenc setComputePipelineState:postCopyFastPso_];
                                [tc setTexture:activeColorTarget.gpuResourceID atIndex:0];
                                [tc setAddress:outBuf.gpuAddress atIndex:0];
                                [tc setAddress:out16Buf.gpuAddress atIndex:1];
                                [tc setAddress:uSlice.gpuAddress atIndex:2];
                                const size_t xGroups = ((_framebufferWidth + 3u) / 4u + 15u) / 16u;
                                [cenc dispatchThreadgroups:MTLSizeMake(xGroups, (_framebufferHeight + 15u) / 16u, 1)
                                     threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                            } else if (postComputePso_) {
                                [cenc setComputePipelineState:postComputePso_];
                                [tc setTexture:activeColorTarget.gpuResourceID atIndex:0];
                                [tc setTexture:polyInfoTex_.gpuResourceID atIndex:1];
                                [tc setTexture:depthTex_.gpuResourceID atIndex:2];
                                [tc setAddress:outBuf.gpuAddress atIndex:0];
                                [tc setAddress:out16Buf.gpuAddress atIndex:1];
                                [tc setAddress:uSlice.gpuAddress atIndex:2];
                                [cenc dispatchThreadgroups:MTLSizeMake((_framebufferWidth + 15u) / 16u,
                                                                       (_framebufferHeight + 15u) / 16u, 1)
                                     threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                            }
                            [cenc endEncoding];
                        }
                    }

                    pendingTimelineVal_ = pkt.seq;
                    gRuntime->Commit3DFrame(pkt);
                    pendingFinish_ = true;
                    _renderNeedsFinish = true;
                    _renderNeedsFlushMain = true;
                    _renderNeedsFlush16 = true;
                    return RENDER3DERROR_NOERR;
                }
            }
#endif
            // Metal 3 fallback path
            if (pkt.m3CmdBuf) {
                MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = activeColorTarget;
                rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                rp.colorAttachments[0].clearColor =
                    MTLClearColorMake(clearColor_[0], clearColor_[1], clearColor_[2], clearColor_[3]);

                rp.colorAttachments[1].texture = polyInfoTex_;
                rp.colorAttachments[1].loadAction = MTLLoadActionClear;
                rp.colorAttachments[1].storeAction = needPostAux ? MTLStoreActionStore : MTLStoreActionDontCare;
                rp.colorAttachments[1].clearColor = MTLClearColorMake(
                    double(uniforms_.clearPolyID) / 63.0, 0.0, clearFogBit_, 1.0);

                rp.depthAttachment.texture = depthTex_;
                rp.depthAttachment.loadAction = MTLLoadActionClear;
                rp.depthAttachment.storeAction = needPostAux ? MTLStoreActionStore : MTLStoreActionDontCare;
                rp.depthAttachment.clearDepth = clearDepth_;

                rp.stencilAttachment.texture = stencilTex_;
                rp.stencilAttachment.loadAction = MTLLoadActionClear;
                rp.stencilAttachment.storeAction = MTLStoreActionDontCare;
                rp.stencilAttachment.clearStencil = uniforms_.clearPolyID & 0x3Fu;

                id<MTLRenderCommandEncoder> enc = [pkt.m3CmdBuf renderCommandEncoderWithDescriptor:rp];
                if (enc) {
                    enc.label = @"DesmumeMetal.3D.Geom3";
                    [enc setFrontFacingWinding:MTLWindingCounterClockwise];

                    if (useClearImage_ && clearImagePso_ && clearColorTex_ && clearDepthTex_ && clearFogTex_) {
                        [enc setRenderPipelineState:clearImagePso_];
                        [enc setDepthStencilState:dssAlwaysWrite_];
                        [enc setStencilReferenceValue:(uniforms_.clearPolyID & 0x3Fu)];
                        [enc setCullMode:MTLCullModeNone];
                        [enc setFragmentTexture:clearColorTex_ atIndex:0];
                        [enc setFragmentTexture:clearDepthTex_ atIndex:1];
                        [enc setFragmentTexture:clearFogTex_ atIndex:2];
                        [enc setFragmentBytes:&uniforms_ length:sizeof(uniforms_) atIndex:0];
                        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    }

                    if (!batches_.empty() && vertexBuf_) {
                        [enc setVertexBuffer:vertexBuf_ offset:0 atIndex:0];
                        [enc setFragmentBytes:&uniforms_ length:sizeof(uniforms_) atIndex:0];

                        uint32_t lastVp = UINT32_MAX;
                        uint8_t lastCull = 0xFFu;
                        uint32_t lastStencilRef = UINT32_MAX;
                        id<MTLRenderPipelineState> lastPso = nil;
                        id<MTLDepthStencilState> lastDss = nil;
                        id<MTLTexture> lastTexBound = nil;
                        auto bindPso = [&](id<MTLRenderPipelineState> pso) {
                            if (pso && pso != lastPso) {
                                [enc setRenderPipelineState:pso];
                                lastPso = pso;
                            }
                        };
                        auto bindDss = [&](id<MTLDepthStencilState> dss) {
                            if (dss && dss != lastDss) {
                                [enc setDepthStencilState:dss];
                                lastDss = dss;
                            }
                        };
                        auto bindStencil = [&](uint32_t ref) {
                            if (ref != lastStencilRef) {
                                [enc setStencilReferenceValue:ref];
                                lastStencilRef = ref;
                            }
                        };
                        auto bindTex = [&](id<MTLTexture> tex) {
                            id<MTLTexture> t = tex ?: whiteTex_;
                            if (t != lastTexBound) {
                                [enc setFragmentTexture:t atIndex:0];
                                lastTexBound = t;
                            }
                        };

                        for (const DrawBatch& b : batches_) {
                            if (b.viewportVal != lastVp) {
                                [enc setViewport:makeViewport(b.viewportVal)];
                                lastVp = b.viewportVal;
                            }
                            if (b.cullMode != lastCull) {
                                [enc setCullMode:selectCull(b.cullMode)];
                                lastCull = b.cullMode;
                            }
                            const MTLPrimitiveType prim =
                                b.wireframe ? MTLPrimitiveTypeLine : MTLPrimitiveTypeTriangle;

                            if (b.isShadow) {
                                const int de = b.depthEqual ? 1 : 0;
                                if (!activeShadowPso) continue;
                                if (b.polyID == 0u) {
                                    bindPso(activeShadowPso);
                                    bindDss(dssShadowMask_[de]);
                                    bindStencil(0x80u);
                                    [enc drawPrimitives:prim vertexStart:b.firstVertex vertexCount:b.vertexCount];
                                } else {
                                    bindPso(activeShadowPso);
                                    bindDss(dssShadowPass2_[de]);
                                    bindStencil(b.polyID);
                                    [enc drawPrimitives:prim vertexStart:b.firstVertex vertexCount:b.vertexCount];

                                    if (b.isTranslucent) {
                                        bindDss(dssShadowPass3_[de]);
                                        bindStencil(0xC0u | b.polyID);
                                        [enc drawPrimitives:prim vertexStart:b.firstVertex vertexCount:b.vertexCount];
                                    }

                                    bindDss(dssShadowPass4_[de]);
                                    bindStencil((b.isTranslucent ? 0xC0u : 0x80u) | b.polyID);
                                    [enc drawPrimitives:prim vertexStart:b.firstVertex vertexCount:b.vertexCount];

                                    id<MTLRenderPipelineState> colorPso = b.blend ? activeBlendPso : activeOpaquePso;
                                    if (!colorPso) continue;
                                    bindPso(colorPso);
                                    bindDss(selectShadowPass5Dss(b.depthEqual, b.depthWrite));
                                    bindStencil(0x80u);
                                    bindTex(whiteTex_);
                                    [enc drawPrimitives:prim vertexStart:b.firstVertex vertexCount:b.vertexCount];
                                }
                            } else {
                                id<MTLRenderPipelineState> pso =
                                    b.blend ? activeBlendPso
                                            : (b.noDiscard ? activeOpaqueNoDiscardPso : activeOpaquePso);
                                if (!pso) continue;
                                bindPso(pso);
                                if (b.isTranslucent) {
                                    bindDss(selectTranslucentDss(b.depthEqual, b.depthWrite));
                                    bindStencil(0x40u | b.polyID);
                                } else {
                                    bindDss(selectOpaqueDss(b.depthEqual, b.depthWrite));
                                    bindStencil(b.polyID);
                                }
                                bindTex(b.texture);
                                [enc drawPrimitives:prim vertexStart:b.firstVertex vertexCount:b.vertexCount];
                            }
                        }
                    }
                    [enc endEncoding];
                }

                if (!directLinearOut) {
                    id<MTLComputeCommandEncoder> cenc = [pkt.m3CmdBuf computeCommandEncoder];
                    if (cenc && (postCopyFastPso_ || postComputePso_)) {
                        cenc.label = needPostAux ? @"DesmumeMetal.3D.Post3" : @"DesmumeMetal.3D.Copy3";
                        if (!needPostAux && postCopyFastPso_) {
                            [cenc setComputePipelineState:postCopyFastPso_];
                            [cenc setTexture:activeColorTarget atIndex:0];
                            [cenc setBuffer:outBuf offset:0 atIndex:0];
                            [cenc setBuffer:out16Buf offset:0 atIndex:1];
                            [cenc setBytes:&uniforms_ length:sizeof(uniforms_) atIndex:2];
                            const size_t xGroups = ((_framebufferWidth + 3u) / 4u + 15u) / 16u;
                            [cenc dispatchThreadgroups:MTLSizeMake(xGroups, (_framebufferHeight + 15u) / 16u, 1)
                                 threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                        } else if (postComputePso_) {
                            [cenc setComputePipelineState:postComputePso_];
                            [cenc setTexture:activeColorTarget atIndex:0];
                            [cenc setTexture:polyInfoTex_ atIndex:1];
                            [cenc setTexture:depthTex_ atIndex:2];
                            [cenc setBuffer:outBuf offset:0 atIndex:0];
                            [cenc setBuffer:out16Buf offset:0 atIndex:1];
                            [cenc setBytes:&uniforms_ length:sizeof(uniforms_) atIndex:2];
                            [cenc dispatchThreadgroups:MTLSizeMake((_framebufferWidth + 15u) / 16u,
                                                                   (_framebufferHeight + 15u) / 16u, 1)
                                 threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                        }
                        [cenc endEncoding];
                    }
                }

                pendingTimelineVal_ = pkt.seq;
                gRuntime->Commit3DFrame(pkt);
                pendingFinish_ = true;
                _renderNeedsFinish = true;
                _renderNeedsFlushMain = true;
                _renderNeedsFlush16 = true;
            }
        }
        return RENDER3DERROR_NOERR;
    }

    Render3DError RenderFinish() override {
        if (!pendingFinish_) return RENDER3DERROR_NOERR;
        pendingFinish_ = false;
        if (gRuntime && pendingTimelineVal_ > 0) {
#ifdef REWINDBOX_PERF
            const u64 t0 = rb_perf_now();
#endif
            gRuntime->Wait3D(pendingTimelineVal_, 250u);
#ifdef REWINDBOX_PERF
            rb_perf.wait3d += rb_perf_now() - t0;
#endif
        }
        dispSlot_ = drawSlot_;
        hasValidDisp_ = (outColor8888Buf_[dispSlot_] != nil);
        dispShown_ = false;
        slotToken_[dispSlot_] = hasValidDisp_ ? gMetalDisplayToken.fetch_add(1, std::memory_order_relaxed) : 0;
        displayDeferred_ = false;
        _renderNeedsFinish = false;
        return RENDER3DERROR_NOERR;
    }

    Render3DError RenderFlush(bool willFlushBuffer32, bool willFlushBuffer16) override {
        if (pendingFinish_) {
            RenderFinish();
        }
        id<MTLBuffer> dispBuf = outColor8888Buf_[dispSlot_];
        if (willFlushBuffer32 && dispBuf) {
            dispShown_ = true;
            if (_outputFormat == NDSColorFormat_BGR888_Rev) {
                // Zero-copy UMA path: GetFramebuffer() already points to outColor8888Buf_[dispSlot_].contents!
                _renderNeedsFlushMain = false;
            } else {
                FragmentColor* dstMain = GPU->GetEngineMain()->Get3DFramebufferMain();
                if (dstMain) {
                    ColorspaceConvertBuffer8888To6665<false, false>(
                        reinterpret_cast<const u32*>(dispBuf.contents),
                        reinterpret_cast<u32*>(dstMain),
                        _framebufferPixCount);
                }
                _renderNeedsFlushMain = false;
            }
        }
        if (willFlushBuffer16) {
            u16* dst16 = GPU->GetEngineMain()->Get3DFramebuffer16ForWriting();
            if (dst16) {
                if (didWrite5551ThisFrame_ && outColor5551Buf_) {
                    std::memcpy(dst16, outColor5551Buf_.contents, _framebufferPixCount * sizeof(u16));
                } else if (dispBuf) {
                    // First frame of a DISPCAPCNT 16-bit capture: convert RGBA8888 -> RGBA5551 on CPU
                    // and arm lazy GPU 5551 output for the next 120 frames.
                    const uint32_t* __restrict src = static_cast<const uint32_t*>(dispBuf.contents);
                    for (size_t i = 0; i < _framebufferPixCount; ++i) {
                        const uint32_t p = src[i];
                        const uint16_t r5 = uint16_t((p >> 3u) & 0x1Fu);
                        const uint16_t g5 = uint16_t((p >> 11u) & 0x1Fu);
                        const uint16_t b5 = uint16_t((p >> 19u) & 0x1Fu);
                        const uint16_t a1 = (p & 0xFF000000u) ? 0x8000u : 0x0000u;
                        dst16[i] = a1 | (b5 << 10u) | (g5 << 5u) | r5;
                    }
                }
            }
            flush16Cooldown_ = 120u;
            _renderNeedsFlush16 = false;
        }
        return RENDER3DERROR_NOERR;
    }

private:
    bool EnsurePipelines() {
        if (pipelinesReady_) return geomOpaquePso_ != nil;
        pipelinesReady_ = true;
        if (!gRuntime || !gRuntime->Device() || !gLibrary) return false;
        id<MTLDevice> dev = gRuntime->Device();

        NSError* err = nil;
        id<MTLFunction> vGeom = [gLibrary newFunctionWithName:@"nds3d_geometry_vertex"];
        id<MTLFunction> fGeom = [gLibrary newFunctionWithName:@"nds3d_geometry_fragment"];
        id<MTLFunction> fGeomZ = [gLibrary newFunctionWithName:@"nds3d_geometry_fragment_zbuf"];
        id<MTLFunction> fGeomZOpq = [gLibrary newFunctionWithName:@"nds3d_geometry_fragment_zbuf_opaque"];
        id<MTLFunction> fShdw = [gLibrary newFunctionWithName:@"nds3d_shadow_stencil_fragment"];
        id<MTLFunction> fShdwZ = [gLibrary newFunctionWithName:@"nds3d_shadow_stencil_fragment_zbuf"];
        id<MTLFunction> vFull = [gLibrary newFunctionWithName:@"nds3d_fullscreen_vertex"];
        id<MTLFunction> fClr  = [gLibrary newFunctionWithName:@"nds3d_clear_image_fragment"];
        id<MTLFunction> cPost = [gLibrary newFunctionWithName:@"nds3d_post_edgemark_fog"];
        id<MTLFunction> cFast = [gLibrary newFunctionWithName:@"nds3d_post_copy_fast"];
        if (!vGeom || !fGeom || !fShdw || !vFull || !fClr || !cPost) return false;

        auto makeGeomPair = [&](id<MTLFunction> fragFn,
                                id<MTLRenderPipelineState> __strong& outOpaque,
                                id<MTLRenderPipelineState> __strong& outBlend) {
            if (!fragFn) return;
            MTLRenderPipelineDescriptor* desc = [MTLRenderPipelineDescriptor new];
            desc.vertexFunction = vGeom;
            desc.fragmentFunction = fragFn;
            desc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            desc.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA8Unorm;
            desc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
            desc.stencilAttachmentPixelFormat = MTLPixelFormatStencil8;
            outOpaque = gRuntime->NewRenderPSO(desc, gArchive, &err);

            desc.colorAttachments[0].blendingEnabled = YES;
            desc.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
            desc.colorAttachments[0].alphaBlendOperation = MTLBlendOperationMax;
            desc.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
            desc.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
            desc.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
            desc.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;
            // Preserve underlying opaque polyID/fog when blending translucent fragments (out.polyInfo.a == 0)
            desc.colorAttachments[1].blendingEnabled = YES;
            desc.colorAttachments[1].rgbBlendOperation = MTLBlendOperationAdd;
            desc.colorAttachments[1].alphaBlendOperation = MTLBlendOperationMax;
            desc.colorAttachments[1].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
            desc.colorAttachments[1].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
            desc.colorAttachments[1].sourceAlphaBlendFactor = MTLBlendFactorOne;
            desc.colorAttachments[1].destinationAlphaBlendFactor = MTLBlendFactorOne;
            outBlend = gRuntime->NewRenderPSO(desc, gArchive, &err);
        };

        makeGeomPair(fGeom, geomOpaquePso_, geomBlendPso_);
        makeGeomPair(fGeomZ, geomOpaqueZBufPso_, geomBlendZBufPso_);
        if (fGeomZOpq) {
            MTLRenderPipelineDescriptor* opqDesc = [MTLRenderPipelineDescriptor new];
            opqDesc.vertexFunction = vGeom;
            opqDesc.fragmentFunction = fGeomZOpq;
            opqDesc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            opqDesc.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA8Unorm;
            opqDesc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
            opqDesc.stencilAttachmentPixelFormat = MTLPixelFormatStencil8;
            geomOpaqueZBufNoDiscardPso_ = gRuntime->NewRenderPSO(opqDesc, gArchive, &err);
        }

        auto makeShadowPso = [&](id<MTLFunction> fragFn) -> id<MTLRenderPipelineState> {
            if (!fragFn) return nil;
            MTLRenderPipelineDescriptor* shdwDesc = [MTLRenderPipelineDescriptor new];
            shdwDesc.vertexFunction = vGeom;
            shdwDesc.fragmentFunction = fragFn;
            shdwDesc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            shdwDesc.colorAttachments[0].writeMask = MTLColorWriteMaskNone;
            shdwDesc.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA8Unorm;
            shdwDesc.colorAttachments[1].writeMask = MTLColorWriteMaskNone;
            shdwDesc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
            shdwDesc.stencilAttachmentPixelFormat = MTLPixelFormatStencil8;
            return gRuntime->NewRenderPSO(shdwDesc, gArchive, &err);
        };
        geomShadowStencilPso_ = makeShadowPso(fShdw);
        geomShadowStencilZBufPso_ = makeShadowPso(fShdwZ);

        MTLRenderPipelineDescriptor* clrDesc = [MTLRenderPipelineDescriptor new];
        clrDesc.vertexFunction = vFull;
        clrDesc.fragmentFunction = fClr;
        clrDesc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        clrDesc.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA8Unorm;
        clrDesc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
        clrDesc.stencilAttachmentPixelFormat = MTLPixelFormatStencil8;
        clearImagePso_ = gRuntime->NewRenderPSO(clrDesc, gArchive, &err);

        postComputePso_ = gRuntime->NewComputePSO(cPost, &err);
        postCopyFastPso_ = cFast ? gRuntime->NewComputePSO(cFast, &err) : nil;

        auto makeDss = [&](MTLCompareFunction depthCmp, bool depthWrite,
                           MTLCompareFunction stencilCmp, uint32_t readMask, uint32_t writeMask,
                           MTLStencilOperation sfail, MTLStencilOperation dpfail, MTLStencilOperation dppass) {
            MTLStencilDescriptor* st = [MTLStencilDescriptor new];
            st.stencilCompareFunction = stencilCmp;
            st.readMask = readMask;
            st.writeMask = writeMask;
            st.stencilFailureOperation = sfail;
            st.depthFailureOperation = dpfail;
            st.depthStencilPassOperation = dppass;
            MTLDepthStencilDescriptor* dd = [MTLDepthStencilDescriptor new];
            dd.depthCompareFunction = depthCmp;
            dd.depthWriteEnabled = depthWrite ? YES : NO;
            dd.frontFaceStencil = st;
            dd.backFaceStencil = st;
            return [dev newDepthStencilStateWithDescriptor:dd];
        };

        // DS Stencil layout (matches DeSmuME OGLRender):
        //   bits 0..5 (0x3F): PolygonID
        //   bit  6    (0x40): Translucent fragment flag
        //   bit  7    (0x80): Shadow volume mask bit
        for (int i = 0; i < 4; ++i) {
            const MTLCompareFunction cmp = (i & 2) ? MTLCompareFunctionLessEqual : MTLCompareFunctionLess;
            const bool dw = (i & 1) != 0;
            // Opaque non-shadow: write polyID, clear translucent & shadow mask bits
            dssOpaque_[i] = makeDss(cmp, dw, MTLCompareFunctionAlways, 0x3Fu, 0xFFu,
                                    MTLStencilOperationKeep, MTLStencilOperationKeep, MTLStencilOperationReplace);
            // Translucent non-shadow: reject same-polyID translucent overlap, write 0x40|polyID & clear bit 0x80
            dssTranslucent_[i] = makeDss(cmp, dw, MTLCompareFunctionNotEqual, 0x7Fu, 0xFFu,
                                         MTLStencilOperationKeep, MTLStencilOperationKeep, MTLStencilOperationReplace);
            // Shadow Pass 5: draw shadow color only where bit 0x80 is set, clear bit 0x80 on draw/sfail
            dssShadowPass5_[i] = makeDss(cmp, dw, MTLCompareFunctionEqual, 0x80u, 0x80u,
                                         MTLStencilOperationZero, MTLStencilOperationKeep, MTLStencilOperationZero);
        }
        for (int de = 0; de < 2; ++de) {
            const MTLCompareFunction cmp = de ? MTLCompareFunctionLessEqual : MTLCompareFunctionLess;
            // Shadow Pass 1 (polyID == 0): set bit 0x80 on depth-fail only
            dssShadowMask_[de] = makeDss(cmp, false, MTLCompareFunctionAlways, 0x80u, 0x80u,
                                         MTLStencilOperationKeep, MTLStencilOperationReplace, MTLStencilOperationKeep);
            // Shadow Pass 2 (polyID != 0): clear bit 0x80 when dstPolyID == shadowPolyID
            dssShadowPass2_[de] = makeDss(cmp, false, MTLCompareFunctionNotEqual, 0x3Fu, 0x80u,
                                          MTLStencilOperationZero, MTLStencilOperationKeep, MTLStencilOperationKeep);
            // Shadow Pass 3 (translucent): clear bit 0x80 when dst translucent polyID == shadowPolyID
            dssShadowPass3_[de] = makeDss(cmp, false, MTLCompareFunctionNotEqual, 0x7Fu, 0x80u,
                                          MTLStencilOperationZero, MTLStencilOperationKeep, MTLStencilOperationKeep);
            // Shadow Pass 4: update bits 0..6 with shadow polyID/translucent flag inside bit 0x80 mask
            dssShadowPass4_[de] = makeDss(cmp, false, MTLCompareFunctionEqual, 0x80u, 0x7Fu,
                                          MTLStencilOperationKeep, MTLStencilOperationKeep, MTLStencilOperationReplace);
        }
        dssAlwaysWrite_ = makeDss(MTLCompareFunctionAlways, true, MTLCompareFunctionAlways, 0xFFu, 0xFFu,
                                  MTLStencilOperationKeep, MTLStencilOperationKeep, MTLStencilOperationReplace);

        // 1x1 opaque white fallback texture
        MTLTextureDescriptor* wt =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                               width:1
                                                              height:1
                                                           mipmapped:NO];
        wt.storageMode = MTLStorageModeShared;
        wt.usage = MTLTextureUsageShaderRead;
        whiteTex_ = [dev newTextureWithDescriptor:wt];
        if (whiteTex_) {
            const uint32_t white = 0xFFFFFFFFu;
            [whiteTex_ replaceRegion:MTLRegionMake2D(0, 0, 1, 1)
                         mipmapLevel:0
                           withBytes:&white
                         bytesPerRow:4];
            gRuntime->TrackResource(whiteTex_);
        }
        return geomOpaquePso_ != nil && geomBlendPso_ != nil && geomShadowStencilPso_ != nil && postComputePso_ != nil;
    }

    void EnsureTargets(size_t w, size_t h) {
        if (!gRuntime || !gRuntime->Device()) return;
        w = std::clamp<size_t>(w, GPU_FRAMEBUFFER_NATIVE_WIDTH, 2560);
        h = std::clamp<size_t>(h, GPU_FRAMEBUFFER_NATIVE_HEIGHT, 1920);
        if (targetW_ == w && targetH_ == h && outColor8888Buf_[0] && polyInfoTex_ && depthTex_ && stencilTex_) {
            return;
        }

        ReleaseTargets();
        id<MTLDevice> dev = gRuntime->Device();

        auto makeTex = [&](MTLPixelFormat fmt, MTLTextureUsage usage, NSString* lbl) -> id<MTLTexture> {
            MTLTextureDescriptor* td =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                   width:w
                                                                  height:h
                                                               mipmapped:NO];
            td.storageMode = MTLStorageModePrivate;
            td.usage = usage;
            id<MTLTexture> t = [dev newTextureWithDescriptor:td];
            if (t) {
                t.label = lbl;
                gRuntime->TrackResource(t);
            }
            return t;
        };

        auto makeMemorylessTex = [&](MTLPixelFormat fmt, NSString* lbl) -> id<MTLTexture> {
            MTLTextureDescriptor* td =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                   width:w
                                                                  height:h
                                                               mipmapped:NO];
            td.storageMode = MTLStorageModeMemoryless;
            td.usage = MTLTextureUsageRenderTarget;
            id<MTLTexture> t = [dev newTextureWithDescriptor:td];
            if (t) {
                t.label = lbl;
            }
            return t;
        };

        const MTLTextureUsage rtRead = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        // Keep PolyInfo + Depth purely in Apple Silicon TBDR tile SRAM (-39.3 MiB at 10x)
        // until a game actually activates EdgeMark or Fog (lazy UpgradeAuxTargetsToPrivate).
        polyInfoTex_ = makeMemorylessTex(MTLPixelFormatRGBA8Unorm, @"DesmumeMetal.3D.PolyInfo.Tile");
        depthTex_    = makeMemorylessTex(MTLPixelFormatDepth32Float, @"DesmumeMetal.3D.Depth.Tile");
        auxMemoryless_ = (polyInfoTex_ != nil && depthTex_ != nil);
        if (!auxMemoryless_) {
            polyInfoTex_ = makeTex(MTLPixelFormatRGBA8Unorm, rtRead, @"DesmumeMetal.3D.PolyInfo");
            depthTex_    = makeTex(MTLPixelFormatDepth32Float, rtRead, @"DesmumeMetal.3D.Depth");
        }
        // Transient stencil attachment lives purely in Apple Silicon TBDR tile SRAM (0 bytes DRAM).
        stencilTex_ = makeMemorylessTex(MTLPixelFormatStencil8, @"DesmumeMetal.3D.Stencil");

        // Double-buffered RGBA8888 UMA output + linear buffer-backed render targets (Apple3+ TBDR):
        // lets Metal write directly from tile SRAM into outColor8888Buf_[i] with ZERO post-copy compute pass!
        const NSUInteger linAlign = std::max<NSUInteger>(
            16u, [dev minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatRGBA8Unorm]);
        const size_t rowBytes = w * 4u;
        const bool canDirectLinear =
            [dev supportsFamily:MTLGPUFamilyApple3] && ((rowBytes % linAlign) == 0u);
        MTLTextureDescriptor* linDesc = nil;
        if (canDirectLinear) {
            linDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                         width:w
                                                                        height:h
                                                                     mipmapped:NO];
            linDesc.storageMode = MTLStorageModeShared;
            linDesc.usage = MTLTextureUsageRenderTarget;
        }

        for (int i = 0; i < 2; ++i) {
            outColor8888Buf_[i] = [dev newBufferWithLength:(rowBytes * h) options:MTLResourceStorageModeShared];
            if (outColor8888Buf_[i]) {
                outColor8888Buf_[i].label = (i == 0) ? @"DesmumeMetal.3D.Out8888.0" : @"DesmumeMetal.3D.Out8888.1";
                std::memset(outColor8888Buf_[i].contents, 0, outColor8888Buf_[i].length);
                gRuntime->TrackResource(outColor8888Buf_[i]);
                if (linDesc) {
                    linDesc.resourceOptions = outColor8888Buf_[i].resourceOptions;
                    outColor8888Tex_[i] =
                        [outColor8888Buf_[i] newTextureWithDescriptor:linDesc offset:0 bytesPerRow:rowBytes];
                    if (outColor8888Tex_[i]) {
                        outColor8888Tex_[i].label =
                            (i == 0) ? @"DesmumeMetal.3D.Out8888Tex.0" : @"DesmumeMetal.3D.Out8888Tex.1";
                    }
                }
            }
            slotToken_[i] = 0;
        }
        // Lazily allocate private colorTex_ only if direct linear RT is unavailable or EdgeMark/Fog/5551 activates.
        colorTex_ = nil;
        if (!outColor8888Tex_[0] || !outColor8888Tex_[1]) {
            colorTex_ = makeTex(MTLPixelFormatRGBA8Unorm, rtRead, @"DesmumeMetal.3D.Color");
        }
        outColor5551Buf_ = nil;
        pendingFinish_ = false;
        displayDeferred_ = false;
        hasValidDisp_ = false;
        dispShown_ = false;
        drawSlot_ = 0;
        dispSlot_ = 0;
        didWrite5551ThisFrame_ = false;
        targetW_ = w;
        targetH_ = h;
    }

    id<MTLTexture> EnsurePrivateColorTarget() {
        if (colorTex_) return colorTex_;
        if (!gRuntime || !gRuntime->Device() || targetW_ == 0 || targetH_ == 0) return nil;
        MTLTextureDescriptor* td =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                               width:targetW_
                                                              height:targetH_
                                                           mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        colorTex_ = [gRuntime->Device() newTextureWithDescriptor:td];
        if (colorTex_) {
            colorTex_.label = @"DesmumeMetal.3D.Color";
            gRuntime->TrackResource(colorTex_);
        }
        return colorTex_;
    }

    void UpgradeAuxTargetsToPrivate() {
        if (!auxMemoryless_ || !gRuntime || !gRuntime->Device() || targetW_ == 0 || targetH_ == 0) return;
        id<MTLDevice> dev = gRuntime->Device();
        if (polyInfoTex_) gRuntime->UntrackAndDeferRelease(polyInfoTex_);
        if (depthTex_) gRuntime->UntrackAndDeferRelease(depthTex_);
        auto makePriv = [&](MTLPixelFormat fmt, NSString* lbl) -> id<MTLTexture> {
            MTLTextureDescriptor* td =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                   width:targetW_
                                                                  height:targetH_
                                                               mipmapped:NO];
            td.storageMode = MTLStorageModePrivate;
            td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            id<MTLTexture> t = [dev newTextureWithDescriptor:td];
            if (t) {
                t.label = lbl;
                gRuntime->TrackResource(t);
            }
            return t;
        };
        polyInfoTex_ = makePriv(MTLPixelFormatRGBA8Unorm, @"DesmumeMetal.3D.PolyInfo");
        depthTex_    = makePriv(MTLPixelFormatDepth32Float, @"DesmumeMetal.3D.Depth");
        auxMemoryless_ = false;
    }

    void EnsureOut5551Buffer() {
        if (outColor5551Buf_ || !gRuntime || !gRuntime->Device() || targetW_ == 0 || targetH_ == 0) return;
        outColor5551Buf_ = [gRuntime->Device() newBufferWithLength:(targetW_ * targetH_ * 2u)
                                                           options:MTLResourceStorageModeShared];
        if (outColor5551Buf_) {
            outColor5551Buf_.label = @"DesmumeMetal.3D.Out5551";
            std::memset(outColor5551Buf_.contents, 0, outColor5551Buf_.length);
            gRuntime->TrackResource(outColor5551Buf_);
        }
    }

    void ReleaseTargets() {
        if (pendingFinish_) {
            RenderFinish();
        }
        if (!gRuntime) return;
        if (colorTex_) gRuntime->UntrackAndDeferRelease(colorTex_);
        if (polyInfoTex_) gRuntime->UntrackAndDeferRelease(polyInfoTex_);
        if (depthTex_) gRuntime->UntrackAndDeferRelease(depthTex_);
        if (stencilTex_) gRuntime->UntrackAndDeferRelease(stencilTex_);
        for (int i = 0; i < 2; ++i) {
            outColor8888Tex_[i] = nil;
            if (outColor8888Buf_[i]) gRuntime->UntrackAndDeferRelease(outColor8888Buf_[i]);
            outColor8888Buf_[i] = nil;
            slotToken_[i] = 0;
        }
        if (outColor5551Buf_) gRuntime->UntrackAndDeferRelease(outColor5551Buf_);
        colorTex_ = nil;
        polyInfoTex_ = nil;
        depthTex_ = nil;
        stencilTex_ = nil;
        outColor5551Buf_ = nil;
        auxMemoryless_ = false;
        hasValidDisp_ = false;
        dispShown_ = false;
        displayDeferred_ = false;
        drawSlot_ = 0;
        dispSlot_ = 0;
        targetW_ = targetH_ = 0;
    }

    void EnsureClearImageTextures() {
        if (clearColorTex_ || !gRuntime || !gRuntime->Device()) return;
        id<MTLDevice> dev = gRuntime->Device();
        auto mk = [&](MTLPixelFormat fmt, NSString* lbl) -> id<MTLTexture> {
            MTLTextureDescriptor* td =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                   width:GPU_FRAMEBUFFER_NATIVE_WIDTH
                                                                  height:GPU_FRAMEBUFFER_NATIVE_HEIGHT
                                                               mipmapped:NO];
            td.storageMode = MTLStorageModeShared;
            td.usage = MTLTextureUsageShaderRead;
            id<MTLTexture> t = [dev newTextureWithDescriptor:td];
            if (t) {
                t.label = lbl;
                gRuntime->TrackResource(t);
            }
            return t;
        };
        clearColorTex_ = mk(MTLPixelFormatRGBA8Unorm, @"DesmumeMetal.3D.ClearColor");
        clearDepthTex_ = mk(MTLPixelFormatR32Float, @"DesmumeMetal.3D.ClearDepth");
        clearFogTex_   = mk(MTLPixelFormatR8Unorm, @"DesmumeMetal.3D.ClearFog");
    }

    id<MTLTexture> ResolveMetalTexture(const POLY& poly, bool* outIsOpaque) {
        TextureStore* item = texCache.GetTexture(poly.texParam, poly.texPalette);
        if (!item) {
            // TextureCache::GetTexture() is lookup-only and returns NULL on cache miss;
            // allocate and register the TextureStore (mirroring OGLRender / SoftRasterizer).
            item = new TextureStore(poly.texParam, poly.texPalette);
            texCache.Add(item);
        }
        item->ResetCacheAge();
        item->IncreaseCacheUsageCount(1);

        const uint32_t w = item->GetWidth();
        const uint32_t h = item->GetHeight();
        if (w == 0 || h == 0 || w > 1024 || h > 1024) {
            if (outIsOpaque) *outIsOpaque = true;
            return whiteTex_;
        }

        const TextureCacheKey key = item->GetCacheKey();
        auto it = texMap_.find(key);
        const bool needReload = (it == texMap_.end()) || item->IsLoadNeeded() ||
                                it->second.width != w || it->second.height != h;

        if (!needReload) {
            it->second.lastUsedFrame = frameCounter_;
            if (outIsOpaque) *outIsOpaque = it->second.isOpaque;
            return it->second.texture ?: whiteTex_;
        }

        const size_t n = size_t(w) * h;
        unpackScratch_.resize(n);
        // TextureStore::Load unpacks TexFormat_32bpp into RGBA8888 (FragmentColor) and clears isLoadNeeded
        item->Load(unpackScratch_.data());

        // Scan unpacked alpha bytes once on upload to classify fully opaque textures for Early-Z/HSR.
        uint32_t alphaAnd = 0xFF000000u;
        const u32* __restrict px = unpackScratch_.data();
        for (size_t k = 0; k < n; ++k) {
            alphaAnd &= px[k];
        }
        const bool isOpaque = (alphaAnd == 0xFF000000u);

        id<MTLTexture> mtlTex = nil;
        id<MTLTexture> altTex = nil;
        auto makeSharedTex = [&]() -> id<MTLTexture> {
            MTLTextureDescriptor* td =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                   width:w
                                                                  height:h
                                                               mipmapped:NO];
            td.storageMode = MTLStorageModeShared;
            td.usage = MTLTextureUsageShaderRead;
            id<MTLTexture> t = [gRuntime->Device() newTextureWithDescriptor:td];
            if (t && gRuntime) {
                gRuntime->TrackResource(t);
            }
            return t;
        };

        if (it != texMap_.end() && it->second.texture && it->second.width == w && it->second.height == h) {
            if (pendingFinish_) {
                // Zero-stall animated texture ping-pong: swap into altTexture instead of blocking RenderFinish().
                altTex = it->second.texture;
                mtlTex = it->second.altTexture ?: makeSharedTex();
            } else {
                mtlTex = it->second.texture;
                altTex = it->second.altTexture;
            }
        } else {
            if (it != texMap_.end() && gRuntime) {
                if (it->second.texture) gRuntime->UntrackAndDeferRelease(it->second.texture);
                if (it->second.altTexture) gRuntime->UntrackAndDeferRelease(it->second.altTexture);
            }
            mtlTex = makeSharedTex();
        }
        if (!mtlTex) {
            if (outIsOpaque) *outIsOpaque = true;
            return whiteTex_;
        }

        [mtlTex replaceRegion:MTLRegionMake2D(0, 0, w, h)
                  mipmapLevel:0
                    withBytes:unpackScratch_.data()
                  bytesPerRow:w * 4u];

        CachedMetalTex entry{};
        entry.texture = mtlTex;
        entry.altTexture = altTex;
        entry.width = w;
        entry.height = h;
        entry.scale = 1;
        entry.lastUsedFrame = frameCounter_;
        entry.isOpaque = isOpaque;
        texMap_[key] = entry;
        if (outIsOpaque) *outIsOpaque = isOpaque;
        return mtlTex;
    }

    void EvictOldTextures() {
        for (auto it = texMap_.begin(); it != texMap_.end();) {
            if (frameCounter_ - it->second.lastUsedFrame > 180u) {
                if (gRuntime) {
                    if (it->second.texture) gRuntime->UntrackAndDeferRelease(it->second.texture);
                    if (it->second.altTexture) gRuntime->UntrackAndDeferRelease(it->second.altTexture);
                }
                it = texMap_.erase(it);
            } else {
                ++it;
            }
        }
    }

    void ReleaseTextureCache() {
        for (auto& kv : texMap_) {
            if (gRuntime) {
                if (kv.second.texture) gRuntime->UntrackAndDeferRelease(kv.second.texture);
                if (kv.second.altTexture) gRuntime->UntrackAndDeferRelease(kv.second.altTexture);
            }
        }
        texMap_.clear();
    }

    bool pipelinesReady_ = false;
    id<MTLRenderPipelineState> geomOpaquePso_ = nil;
    id<MTLRenderPipelineState> geomBlendPso_ = nil;
    id<MTLRenderPipelineState> geomShadowStencilPso_ = nil;
    id<MTLRenderPipelineState> geomOpaqueZBufPso_ = nil;
    id<MTLRenderPipelineState> geomOpaqueZBufNoDiscardPso_ = nil;
    id<MTLRenderPipelineState> geomBlendZBufPso_ = nil;
    id<MTLRenderPipelineState> geomShadowStencilZBufPso_ = nil;
    id<MTLRenderPipelineState> clearImagePso_ = nil;
    id<MTLComputePipelineState> postComputePso_ = nil;
    id<MTLComputePipelineState> postCopyFastPso_ = nil;
    id<MTLDepthStencilState> dssOpaque_[4] = {nil, nil, nil, nil};
    id<MTLDepthStencilState> dssTranslucent_[4] = {nil, nil, nil, nil};
    id<MTLDepthStencilState> dssShadowMask_[2] = {nil, nil};
    id<MTLDepthStencilState> dssShadowPass2_[2] = {nil, nil};
    id<MTLDepthStencilState> dssShadowPass3_[2] = {nil, nil};
    id<MTLDepthStencilState> dssShadowPass4_[2] = {nil, nil};
    id<MTLDepthStencilState> dssShadowPass5_[4] = {nil, nil, nil, nil};
    id<MTLDepthStencilState> dssAlwaysWrite_ = nil;

    id<MTLTexture> whiteTex_ = nil;
    id<MTLTexture> colorTex_ = nil;
    id<MTLTexture> polyInfoTex_ = nil;
    id<MTLTexture> depthTex_ = nil;
    id<MTLTexture> stencilTex_ = nil;
    id<MTLBuffer> outColor8888Buf_[2] = {nil, nil};
    id<MTLTexture> outColor8888Tex_[2] = {nil, nil};
    id<MTLBuffer> outColor5551Buf_ = nil;
    bool auxMemoryless_ = false;
    uint32_t drawSlot_ = 0;
    uint32_t dispSlot_ = 0;
    bool hasValidDisp_ = false;
    bool dispShown_ = false;
    bool displayDeferred_ = false;
    uint64_t slotToken_[2] = {0, 0};
    uint64_t asyncFrameCounter_ = 0;
    uint64_t lastCaptureFrame_ = 0;
    size_t targetW_ = 0;
    size_t targetH_ = 0;

    id<MTLTexture> clearColorTex_ = nil;
    id<MTLTexture> clearDepthTex_ = nil;
    id<MTLTexture> clearFogTex_ = nil;
    std::vector<uint32_t> clearRgbaScratch_;
    std::vector<float> clearDepthScratch_;
    std::vector<uint8_t> clearFogScratch_;

    id<MTLBuffer> vertexBuf_ = nil;
    std::vector<PolyWorkItem> workItems_;
    std::vector<DrawBatch> batches_;
    std::vector<u32> unpackScratch_;
    std::unordered_map<TextureCacheKey, CachedMetalTex> texMap_;

    Nds3DFrameUniforms uniforms_{};
    float clearColor_[4] = {0, 0, 0, 0};
    double clearDepth_ = 1.0;
    double clearFogBit_ = 0.0;
    bool useClearImage_ = false;

    uint64_t frameCounter_ = 0;
    uint64_t pendingTimelineVal_ = 0;
    bool pendingFinish_ = false;
    uint32_t flush16Cooldown_ = 0;
    bool didWrite5551ThisFrame_ = false;
};

static Render3D* Metal3DInit() {
    return new MetalRender3D();
}

static void Metal3DClose() {
    Render3DBaseDestroy();
}

} // namespace

void SetMetal3DRuntime(MetalRuntime* runtime, id<MTLLibrary> library, id<MTLBinaryArchive> archive) {
    gRuntime = runtime;
    gLibrary = library;
    gArchive = archive;
}

void ApplyMetal3DSettings(const Metal3DSettings& settings) {
    std::lock_guard<std::mutex> lk(gSettingsMutex);
    gSettings = settings;
}

uint32_t GetMetal3DLastPolyCount() {
    return gLastPolyCount.load(std::memory_order_relaxed);
}

void NotifyMetal3DMemoryPressure() {
    gPressureFlush.store(true, std::memory_order_release);
}

} // namespace DesmumeMetal

GPU3DInterface gpu3DMetal = {
    "Apple Metal 4",
    DesmumeMetal::Metal3DInit,
    DesmumeMetal::Metal3DClose
};
