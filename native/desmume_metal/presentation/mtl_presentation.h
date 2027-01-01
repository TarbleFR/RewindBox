// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Native Apple Metal 4 Dual-Screen Presentation Engine for DesmumeMetalCore:
//   - All 6 DS layouts (Auto, Stacked, Side-by-Side, Large Top, Top Only, Bottom Only) + Swap + Gap
//   - Pixel-accurate touch-to-bottom-screen coordinate mapping
//   - Post-filters (Nearest, Bilinear, DS LCD Grid, CAS) + Color Grading
//   - Genuine Apple MetalFX Spatial Upscaling (MTL4FXSpatialScaler / MTLFXSpatialScaler)
//   - Genuine Apple MetalFX Frame Interpolation (MTL4FXFrameInterpolator / MTLFXFrameInterpolator,
//     iOS 26+, with 1/4-res hierarchical optical-flow motion vectors, scene-cut guard,
//     thermal/power safety guard, and 120 Hz ProMotion pacing)
//   - AirPlay external CAMetalLayer mirror + RGBA screenshot/OCR capture

#ifndef DESMUME_METAL_PRESENTATION_H
#define DESMUME_METAL_PRESENTATION_H

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

#include <atomic>
#include <cstdint>
#include <memory>
#include <mutex>
#include <vector>

#include "DesmumeMetalCoreABI.h"
#include "rhi_metal/mtl4_context.h"

namespace DesmumeMetal {

struct ScreenRectPx {
    float x = 0.0f;
    float y = 0.0f;
    float w = 0.0f;
    float h = 0.0f;
    bool visible = false;
};

struct Direct3DScreenInfo {
    bool active = false;
    id<MTLTexture> tex3D = nil;         // Private compressed 3D color texture (2x..10x), ignored when vramBlock >= 0
    id<MTLTexture> depthTex = nil;      // Optional double-buffered 3D depth texture when fusedEnhance == true
    id<MTLTexture> shadowTex = nil;     // Optional double-buffered quarter-res RG16F shadow/MXAO texture
    int8_t vramBlock = -1;              // -1 = live 3D texture, 0..3 = presenter's GPU VRAM capture bank A..D
    uint32_t width3D = 0;
    uint32_t height3D = 0;
    uint32_t shWidth = 0;
    uint32_t shHeight = 0;
    uint32_t useWBuffer = 0;
    uint32_t shadowMode = 0;
    uint32_t aaPreset = 0;
    float clearDepth = 1.0f;
    bool fusedEnhance = false;
    bool superResActive = false;
    int32_t slot3D = -1;                // 0 or 1 (for gpu3dConsumedEvent_ signaling; -1 when reading VRAM bank)
    uint64_t readyEventVal3D = 0;       // Value on gpu3dReadyEvent_ to wait for on GPU
    const uint32_t* underRgba = nullptr; // 256x192 RGBA8 (alpha packs dstBlend/win masks)
    const uint32_t* overRgba = nullptr;  // 256x192 RGBA8 (alpha = 0 / 1..16 / 255)
    const void* line3D = nullptr;        // 192 * 8 bytes (RbMetalDirectLine3D)
};

struct DirectVramCaptureInfo {
    bool active = false;
    uint8_t srcMode = 0;                // 0 = SrcA only, 1 = SrcB (VRAM) only, 2 = SrcA + SrcB blend
    bool src3DOnly = false;             // true = DISPCAPCNT SrcA==1 (raw 3D preserving alpha); false = Display 2D+3D
    uint8_t writeBlock = 0;             // 0..3 (VRAM bank A..D)
    uint8_t readBlock = 0;              // 0..3 (DISPCNT.VRAM_Block for SrcB)
    bool readIsGpu = false;             // true = read vramCaptureTex_[readBlock], false = srcBNative16 or blank
    bool readIsBlank = false;           // true = readBlock purpose != LCDC (blank 0)
    uint8_t eva = 16;                   // 0..16
    uint8_t evb = 0;                    // 0..16
    int8_t reuseScreenSlot = -1;        // 0 or 1 if already uploaded in direct3D[reuseScreenSlot]
    id<MTLTexture> tex3D = nil;         // Live 3D texture (2x..10x)
    uint32_t width = 0;
    uint32_t height = 0;
    int32_t slot3D = -1;
    uint64_t readyEventVal3D = 0;
    const uint32_t* underRgba = nullptr;
    const uint32_t* overRgba = nullptr;
    const void* line3D = nullptr;
    const uint16_t* srcBNative16 = nullptr; // 256x192 native RGBA5551 VRAM bank when !readIsGpu && !readIsBlank
};

struct DualScreenFrame {
    const void* topRgba = nullptr;
    uint32_t topWidth = 256;
    uint32_t topHeight = 192;
    const void* bottomRgba = nullptr;
    uint32_t bottomWidth = 256;
    uint32_t bottomHeight = 192;
    bool isDuplicate = false;
    uint32_t frameIndex = 0;
    Direct3DScreenInfo direct3D[2];     // 0=Top (NDSDisplayID_Main), 1=Bottom (NDSDisplayID_Touch)
    DirectVramCaptureInfo directCapture;
};

struct PresentMetrics {
    bool metal4Active = false;
    bool metalfxSpatialActive = false;
    bool fiActive = false;
    bool emittedInterpolated = false;
    bool didRunDirectCapture = false;
    uint32_t outputWidth = 0;
    uint32_t outputHeight = 0;
    double presentedFps = 0.0;
    double interpolatedFps = 0.0;
    double uploadMs = 0.0;
    double nextDrawable1Ms = 0.0;
    double nextDrawable2Ms = 0.0;
    char fiStatus[64] = {0};
};

class MetalPresenter {
public:
    MetalPresenter(MetalRuntime* runtime, id<MTLLibrary> library, id<MTLBinaryArchive> archive);
    ~MetalPresenter();

    MetalPresenter(const MetalPresenter&) = delete;
    MetalPresenter& operator=(const MetalPresenter&) = delete;

    void SetMainLayer(CAMetalLayer* layer, uint32_t pixelW, uint32_t pixelH, bool isPortrait);
    void SetMaxDisplayHz(uint32_t hz);
    void SetExternalLayer(CAMetalLayer* layer);
    void ApplyConfig(const NeoDesmumeMetalGraphicsConfig& cfg);
    void SetTextureFilterMode(uint32_t filterMode, uint32_t visualTheme);
    void SetCustomScreenRects(bool enabled,
                              float topX, float topY, float topW, float topH,
                              float botX, float botY, float botW, float botH);
    void SetPaused(bool paused);
    void WarmupPipelines();
    void EvictTransientTargets();
    void InvalidateVramCaptureTargets(bool releaseTextures = false);
    bool HasValidVramCaptureTex(int blockID, uint32_t w, uint32_t h) const;
    int SyncVramBankToNative(int blockID, bool blocking, void* dstNative16, void* dstCaptureCopy16);

    // Computes pixel-exact bottom-screen touch coordinates (0..255, 0..191) from view coordinates.
    bool MapViewPointToTouch(float viewX, float viewY, float viewW, float viewH,
                             uint16_t& outDsX, uint16_t& outDsY) const;

    // Uploads dual DS screens, runs optional MetalFX Spatial + Post-filters + optional MetalFX
    // Frame Interpolation, and presents to main (and optional AirPlay) CAMetalLayer.
    void Present(const DualScreenFrame& frame, PresentMetrics& outMetrics);

    // Invoked on the dedicated 120 Hz CADisplayLink thread (1 single drawable per 8.33 ms VSync).
    void OnAsyncDisplayTick(double observedDisplayHz);

    // Captures last composed dual-screen image as RGBA8888 for screenshots & RewindTranslation OCR.
    int CaptureLastRGBA(uint8_t** outRgba, uint32_t* outW, uint32_t* outH);

    // Temporary Seg 44 attribution snapshot (to be reverted after measuring next physical IPA).
    struct DiagSnapshot {
        uint32_t fiBoxW = 0;
        uint32_t fiBoxH = 0;
        uint32_t postFilter = 0;
        uint32_t vec2dJobs = 0;
    };
    DiagSnapshot GetDiagSnapshot() const;

private:
    void ComputeLayout(uint32_t surfW, uint32_t surfH, bool isPortrait,
                       const NeoDesmumeMetalGraphicsConfig& cfg,
                       ScreenRectPx& outTop, ScreenRectPx& outBottom,
                       bool useCustomRects = false,
                       const float* customTopNorm = nullptr,
                       const float* customBotNorm = nullptr,
                       uint32_t* outRotMode = nullptr) const;

    struct DirectScreenBinding {
        bool active = false;
        id<MTLTexture> tex3D = nil;
        id<MTLTexture> depthTex = nil;
        id<MTLTexture> shadowTex = nil;
        id<MTLTexture> underTex = nil;
        id<MTLTexture> overTex = nil;
        id<MTLTexture> underPlanTex = nil;
        id<MTLTexture> overPlanTex = nil;
        id<MTLBuffer> lineBuf = nil;
        uint32_t width3D = 0;
        uint32_t height3D = 0;
        uint32_t shWidth = 1;
        uint32_t shHeight = 1;
        uint32_t useWBuffer = 0;
        uint32_t shadowMode = 0;
        uint32_t aaPreset = 0;
        float clearDepth = 1.0f;
        bool fusedEnhance = false;
        uint32_t ringIdx = 0;
    };

    bool EnsurePipelines();
    bool EnsureDirectUploadRing(int ringSlot);
    DirectScreenBinding UploadDirectPlanes(int ringSlot, id<MTLTexture> tex3D,
                                           uint32_t w, uint32_t h,
                                           const uint32_t* underRgba,
                                           const uint32_t* overRgba,
                                           const void* line3D);
    id<MTLTexture> EnsureDirectPrecompTex(int slot, uint32_t w, uint32_t h);
    void ReleaseDirectPrecompTex(int slot = -1);
    id<MTLTexture> EnsureVec2DPlanTex(id<MTLTexture> __strong& slotTex, NSString* label);
    void ReleaseVec2DPlanTextures();
    bool EncodeVec2DPlanPass(FramePacket& pkt,
                             DirectScreenBinding* directBinds,
                             id<MTLTexture> topSrc, bool topChanged, bool topUsePlan,
                             id<MTLTexture> botSrc, bool botChanged, bool botUsePlan,
                             bool softPixels,
                             id<MTLTexture> __strong& outTopPlan,
                             id<MTLTexture> __strong& outBotPlan);
    void EncodeDirectPrecompPass(FramePacket& pkt,
                                 id<MTLTexture> dstTex,
                                 const DirectScreenBinding& bind,
                                 bool ignoreMasterBrightness = false,
                                 bool barrierBeforeFragment = false,
                                 uint32_t postFilter = 0u);
    id<MTLTexture> EnsureVramCaptureTex(int blockID, uint32_t w, uint32_t h);
    id<MTLTexture> EnsureVramCaptureScratchTex(uint32_t w, uint32_t h);
    id<MTLTexture> EnsureVramSrcBNativeTex(int ringIdx);
    id<MTLTexture> EnsureVramSrcBDummyTex();
    void ReleaseVramCaptureBank(int blockID);
    void ReleaseVramCaptureAux();
    bool EncodeDirectCapturePass(FramePacket& pkt,
                                 const DirectVramCaptureInfo& cap,
                                 const DirectScreenBinding* capBind,
                                 bool barrierAfterCompose);
    id<MTLTexture> UploadScreenTexture(int slot, const void* rgba, uint32_t reqW, uint32_t reqH,
                                       bool needTiledForSpatial, bool* outChanged = nullptr);
    void ReleaseScreenSlot(int slot);
    id<MTLTexture> EnsureMetalFXSpatial(int slot, uint32_t inW, uint32_t inH,
                                        uint32_t outW, uint32_t outH);
    bool EnsureFrameInterpResources(uint32_t surfW, uint32_t surfH);
    void ReleaseFrameInterpResources();
    void EnsureAsyncPacerStarted(uint32_t targetHz);
    void PauseAsyncPacerAndDrain();
    void StopAsyncPacer();

    void EncodeComposePass(FramePacket& pkt,
                           id<MTLTexture> targetTex,
                           uint32_t surfW,
                           uint32_t surfH,
                           const ScreenRectPx& topRect,
                           const ScreenRectPx& botRect,
                           id<MTLTexture> topSrc,
                           id<MTLTexture> botSrc,
                           const NeoDesmumeMetalGraphicsConfig& cfg,
                           bool needSpatialBarrier,
                           const DirectScreenBinding* topDirect = nullptr,
                           const DirectScreenBinding* botDirect = nullptr,
                           uint32_t rotMode = 0u,
                           id<MTLTexture> topPlan = nil,
                           id<MTLTexture> botPlan = nil);

    void RecordPresented(uint32_t presentedCount, uint32_t interpolatedCount);

    MetalRuntime* rt_ = nullptr;
    id<MTLDevice> device_ = nil;
    id<MTLLibrary> library_ = nil;
    id<MTLBinaryArchive> archive_ = nil;

    mutable std::mutex layerMutex_;
    CAMetalLayer* mainLayer_ = nil;
    CAMetalLayer* externalLayer_ = nil;
    uint32_t surfaceW_ = 1;
    uint32_t surfaceH_ = 1;
    bool isPortrait_ = false;
    uint64_t layerConfigGen_ = 1;
    ScreenRectPx lastTopRect_{};
    ScreenRectPx lastBottomRect_{};
    uint32_t lastRotMode_ = 0u;

    std::mutex cfgMutex_;
    NeoDesmumeMetalGraphicsConfig cfg_{};
    std::atomic<uint32_t> texFilterMode_{0};
    std::atomic<uint32_t> visualTheme_{3};
    bool customRectsEnabled_ = false;
    float customTopNorm_[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float customBotNorm_[4] = {0.0f, 0.0f, 0.0f, 0.0f};

    // Core rendering PSOs
    id<MTLRenderPipelineState> presentPso_ = nil;
    id<MTLRenderPipelineState> presentFastPso_ = nil;
    id<MTLRenderPipelineState> presentVec2DFastPso_ = nil;
    id<MTLRenderPipelineState> presentVec2DPlanPso_ = nil;
    id<MTLRenderPipelineState> directPresentPso_ = nil;
    id<MTLRenderPipelineState> directPresentFastPso_ = nil;
    id<MTLRenderPipelineState> directPresentBaseVec2DPso_ = nil;
    id<MTLRenderPipelineState> directPresentOverVec2DPso_ = nil;
    id<MTLRenderPipelineState> directPresentBaseVec2DPlanPso_ = nil;
    id<MTLRenderPipelineState> directPresentBaseVec2DPlanEnhPso_ = nil;
    id<MTLRenderPipelineState> directPresentOverVec2DPlanPso_ = nil;
    id<MTLComputePipelineState> vec2dPlanPso_ = nil;
    id<MTLRenderPipelineState> directPrecompPso_ = nil;
    id<MTLRenderPipelineState> directPrecompFilterPso_ = nil;
    id<MTLRenderPipelineState> capture3DCopyPso_ = nil;
    id<MTLRenderPipelineState> captureBlendPso_ = nil;
    id<MTLComputePipelineState> vramReduce5551Pso_ = nil;
    id<MTLRenderPipelineState> fgCopyPso_ = nil;
    id<MTLRenderPipelineState> fgCopyCutPso_ = nil;
    id<MTLComputePipelineState> fgLumaPso_ = nil;
    id<MTLComputePipelineState> fgCoarsePso_ = nil;
    id<MTLComputePipelineState> fgFinePso_ = nil;
    id<MTLComputePipelineState> fgUpsamplePso_ = nil;
    bool pipelinesInit_ = false;

    // Source screen textures (0=Top, 1=Bottom):
    // - Compact 256x192 / MetalFX Spatial inputs use 2-slot tiled MTLStorageModeShared rings
    // - High-res (>= 256K px) non-Spatial screens use 2-slot linear MTLBuffer-backed textures
    //   for ~10x faster UMA linear memcpy (eliminates single-thread CPU Morton swizzle)
    // Both 2-slot rings are protected by WaitTimelineLag(2u) so CPU uploads never race queue4_.
    id<MTLTexture> screenTiledTex_[2][2] = {{nil, nil}, {nil, nil}};
    id<MTLBuffer> screenLinBuf_[2][2] = {{nil, nil}, {nil, nil}};
    id<MTLTexture> screenLinTex_[2][2] = {{nil, nil}, {nil, nil}};
    size_t screenLinRowBytes_[2] = {0, 0};
    uint32_t screenW_[2] = {0, 0};
    uint32_t screenH_[2] = {0, 0};
    bool screenIsLinear_[2] = {false, false};
    uint32_t screenRingIdx_[2] = {0, 0};
    // Compact 256x192 (<= 64K px) CPU shadow cache for bit-exact static-screen upload/Spatial skip
    std::vector<uint32_t> compactCache_[2];
    uint32_t compactCacheW_[2] = {0, 0};
    uint32_t compactCacheH_[2] = {0, 0};
    id<MTLTexture> lastTiledTex_[2] = {nil, nil};

    // GPU-Direct 2D+3D/VRAM native 256x192 upload rings (0=Top, 1=Bottom, 2=Capture-only; protected by WaitTimelineLag(2u))
    id<MTLTexture> directUnderTex_[3][2] = {{nil, nil}, {nil, nil}, {nil, nil}};
    id<MTLTexture> directOverTex_[3][2] = {{nil, nil}, {nil, nil}, {nil, nil}};
    id<MTLBuffer> directLineBuf_[3][2] = {{nil, nil}, {nil, nil}, {nil, nil}};
    uint32_t directRingIdx_[3] = {0, 0, 0};
    id<MTLTexture> directPrecompTex_[2] = {nil, nil};
    uint32_t directPrecompW_[2] = {0, 0};
    uint32_t directPrecompH_[2] = {0, 0};

    // Pre-classified 512x384 R8Uint Vector-2D / Flex Font quadrant plans (lazy, double-buffered)
    id<MTLTexture> vec2dDirectUnderPlanTex_[2][2] = {{nil, nil}, {nil, nil}};
    id<MTLTexture> vec2dDirectOverPlanTex_[2][2] = {{nil, nil}, {nil, nil}};
    id<MTLTexture> vec2dScreenPlanTex_[2][2] = {{nil, nil}, {nil, nil}};
    uint32_t vec2dScreenPlanRing_[2] = {0, 0};
    id<MTLTexture> vec2dScreenPlanSrc_[2] = {nil, nil};
    bool vec2dScreenPlanSoft_[2] = {false, false};
    uint32_t vec2dScreenPlanFilter_[2] = {0, 0};
    bool vec2dScreenPlanValid_[2] = {false, false};

    // GPU-Direct DISPCAPCNT -> VRAM capture banks (0..3 = VRAM A..D), allocated lazily
    id<MTLTexture> vramCaptureTex_[4] = {nil, nil, nil, nil};
    id<MTLBuffer> vramNative5551Buf_[4] = {nil, nil, nil, nil};
    uint32_t vramCaptureW_[4] = {0, 0, 0, 0};
    uint32_t vramCaptureH_[4] = {0, 0, 0, 0};
    uint64_t vramCaptureTimelineVal_[4] = {0, 0, 0, 0};
    uint32_t vramCaptureIdleFrames_[4] = {0, 0, 0, 0};
    bool vramCaptureHasData_[4] = {false, false, false, false};
    id<MTLTexture> vramCaptureScratchTex_ = nil;
    uint32_t vramCaptureScratchW_ = 0;
    uint32_t vramCaptureScratchH_ = 0;
    uint32_t vramCaptureScratchIdleFrames_ = 0;
    id<MTLTexture> vramSrcBNativeTex_[2] = {nil, nil};
    id<MTLTexture> vramSrcBDummyTex_ = nil;
    uint32_t vramSrcBRingIdx_ = 0;
    uint32_t vramSrcBIdleFrames_ = 0;

    mutable std::mutex captureMutex_;
    id<MTLTexture> lastScreenTex_[2] = {nil, nil};
    uint32_t lastScreenW_[2] = {0, 0};
    uint32_t lastScreenH_[2] = {0, 0};
    bool lastScreenIsDirect_[2] = {false, false};
    DirectScreenBinding lastDirectBind_[2]{};

    // MetalFX Spatial Scalers (one per DS screen: 0=Top, 1=Bottom)
    id mfxSpatial_[2] = {nil, nil};
    id<MTLFence> mfxSpatialFence_[2] = {nil, nil};
    id<MTLTexture> mfxOutTex_[2] = {nil, nil};
    uint32_t mfxInW_[2] = {0, 0}, mfxInH_[2] = {0, 0};
    uint32_t mfxOutW_[2] = {0, 0}, mfxOutH_[2] = {0, 0};
    bool mfxSpatialIsM4_[2] = {false, false};
    bool mfxOutValid_[2] = {false, false};

    // MetalFX Frame Interpolation (iOS 26+ MTL4FXFrameInterpolator / MTLFXFrameInterpolator)
    std::atomic<uint32_t> maxDisplayHz_{60};
    std::atomic<bool> paused_{false};
    double metricsWindowStartS_ = 0.0;
    uint32_t metricsWindowPresented_ = 0;
    uint32_t metricsWindowInterpolated_ = 0;
    double lastPresentedFps_ = 0.0;
    double lastInterpolatedFps_ = 0.0;

    id fgInterpolator_ = nil;
    id<MTLFence> fgFence_ = nil;
    bool fgUsesMetal4_ = false;
    uint32_t fgW_ = 0, fgH_ = 0;
    uint32_t fgMvW_ = 0, fgMvH_ = 0;
    uint32_t fgInterpW_ = 0, fgInterpH_ = 0;
    uint32_t fgCoarseBx_ = 0, fgCoarseBy_ = 0;
    uint32_t fgFineBx_ = 0, fgFineBy_ = 0;

    static constexpr uint32_t kFiSnapCount = kFiSnapSlots;

    id<MTLTexture> fgComposedTex_[kFiSnapCount] = {nil, nil, nil, nil};
    id<MTLTexture> fgHalfColor_[2] = {nil, nil};
    id<MTLTexture> fgLuma4_[2] = {nil, nil};
    id<MTLTexture> fgLuma16_[2] = {nil, nil};
    id<MTLTexture> fgMidTex_[kFiSnapCount] = {nil, nil, nil, nil};
    id<MTLTexture> fgDepthTex_ = nil;
    id<MTLTexture> fgMotionTex_ = nil;
    id<MTLBuffer> fgCoarseMv_ = nil;
    id<MTLBuffer> fgFineMv_ = nil;
    id<MTLBuffer> fgCutCounter_ = nil;
    id<MTLBuffer> fgSceneCutFlag_[kFiSnapCount] = {nil, nil, nil, nil};

    bool fgDepthCleared_ = false;
    bool fgHasPrev_ = false;
    bool fgResetNext_ = true;
    uint32_t fgSlot_ = 0;
    uint32_t fgSnapCursor_ = 0;
    double fgLastNativeTimeS_ = 0.0;

    // Dedicated CADisplayLink 120 Hz async presenter state (0 EmuThread nextDrawable blocking)
    struct AsyncFiSnapshot {
        uint64_t seq = 0;
        uint64_t readyEventVal = 0;
        uint64_t configGen = 0;
        uint32_t snapIdx = 0;
        uint32_t drawW = 0;
        uint32_t drawH = 0;
        float rectNdc[4] = {-1.0f, -1.0f, 2.0f, 2.0f};
        id<MTLTexture> composedTex = nil;
        id<MTLTexture> midTex = nil;
        id<MTLBuffer> sceneCutBuf = nil;
        id<MTLRenderPipelineState> copyPso = nil;
        id<MTLRenderPipelineState> copyCutPso = nil;
    };
    id asyncPacerObj_ = nil; // RBDesmumeMetalDisplayPacer*
    std::atomic<bool> asyncPacerEnabled_{false};
    std::mutex asyncTickMutex_;
    std::mutex asyncSnapMutex_;
    AsyncFiSnapshot asyncSnaps_[kFiSnapCount]{};
    AsyncFiSnapshot activeAsyncSnap_{};
    int activeAsyncTickIdx_ = 0;
    uint64_t fgSnapSeq_ = 0;
    std::atomic<uint64_t> asyncLatestSeq_{0};
    std::atomic<uint64_t> asyncSlotLiveSeq_[kFiSnapCount]{};
    std::atomic<uint64_t> fgSnapConsumedVal_[kFiSnapCount]{};
    std::atomic<uint32_t> asyncPresentedDelta_{0};
    std::atomic<uint32_t> asyncInterpolatedDelta_{0};
    std::atomic<uint32_t> diagFiBoxW_{0};
    std::atomic<uint32_t> diagFiBoxH_{0};
    std::atomic<uint32_t> diagPostFilter_{0};
    std::atomic<uint32_t> diagVec2DJobs_{0};
};

} // namespace DesmumeMetal

#endif // DESMUME_METAL_PRESENTATION_H
