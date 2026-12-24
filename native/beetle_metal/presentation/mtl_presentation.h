// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Native Metal 4 Presentation, Post-Processing (FSR1 MIT, CAS, FXAA, SMAA MIT,
// Anime4K, CRT, Bloom, Full Color Grading, HDR/EDR), MetalFX 4 Spatial,
// NeoSlangRenderer hook (cross-queue bridged on Metal 4), and opt-in iOS 26
// Frame Interpolation (MTLFX / VideoToolbox), with clean Metal 3 fallback on iOS < 26.

#ifndef BEETLE_METAL_PRESENTATION_H
#define BEETLE_METAL_PRESENTATION_H

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

#include <cstdint>
#include <mutex>
#include "BeetleMetalCoreABI.h"
#include "psx_shader_common.h"
#include "rhi_metal/mtl4_context.h"

namespace BeetleMetal {

struct PresentFrameInput {
    id<MTLTexture> sourceTexture = nil;
    id<MTLTexture> depthTexture = nil;
    uint32_t srcWidth = 0;
    uint32_t srcHeight = 0;
    float srcUvRect[4] = { 0.0f, 0.0f, 1.0f, 1.0f };
    float activeDisplaySubRect[4] = { 0.0f, 0.0f, 1.0f, 1.0f };
    float psxTexelStep[2] = { 0.0f, 0.0f };
    float contentAspect = 4.0f / 3.0f;
    bool isDuplicateFrame = false;
    bool allowDuplicateSkip = true;
    bool is24bppFmv = false;
    bool isPal = false;
    bool isInterlaced = false;
    bool blankDisplay = false;
    bool directAdaptiveSmoothing = false;
    uint32_t frameIndex = 0;
    double lastUnpresentedGpuMs = 0.0;
    double lastGpuWaitMs = 0.0;
    void (*ensureFrameSlotFn)(void*) = nullptr;
    void* ensureFrameSlotCtx = nullptr;
};

struct PresentStats {
    bool metalfxSpatialActive = false;
    bool fiActive = false;
    bool hdrActive = false;
    bool asyncSnapshotPublished = false;
    uint32_t outputWidth = 0;
    uint32_t outputHeight = 0;
    uint32_t presentedCount = 0;
    uint32_t interpolatedCount = 0;
    char fiStatus[64] = {0};
    double nextDrawableMs = 0.0;
    double presentEncodeMs = 0.0;
    uint32_t nextDrawableCount = 0;
};

class MetalPresenter {
public:
    MetalPresenter(MetalRuntime* runtime, id<MTLLibrary> library, id<MTLBinaryArchive> archive);
    ~MetalPresenter();

    void SetMainLayer(CAMetalLayer* layer, uint32_t width, uint32_t height);
    void SetExternalLayer(CAMetalLayer* layer);
    void SetSlangHook(NeoBeetleMetalSlangHookFn fn, void* userData);
    void ApplyConfig(const NeoBeetleMetalGraphicsConfig& cfg);
    void EvictTransientTargets();
    void PauseAsyncPacer();

    // Encodes post-processing, optional MetalFX Spatial, optional SMAA, optional
    // NeoSlangRenderer hook, optional bloom, color grading + HDR, and queues
    // drawables for main (and optional AirPlay) CAMetalLayer presentation.
    void Present(const PresentFrameInput& input,
                 double lastGpuMs,
                 PresentStats& outStats);

    // Invoked on the dedicated CADisplayLink 120 Hz PresentThread (1 drawable per VSYNC).
    void OnAsyncDisplayTick(double observedDisplayHz);

    // Drain atomic presentation counters produced by the async 120 Hz PresentThread.
    void TakeAsyncPresentStats(uint32_t& outPresented,
                               uint32_t& outInterpolated,
                               double& outNextDrawMs,
                               double& outNextDrawMaxMs,
                               uint32_t& outNextDrawCount,
                               double& outPresGpuMs);

    // Copy last presented image into CPU RGBA8 buffer for screenshots
    int CaptureLastRGBA(uint8_t** outRgba, uint32_t* outW, uint32_t* outH);

    // Physical destination viewport dimensions (max across main & external layers)
    bool GetTargetViewportSize(float contentAspect, uint32_t& outW, uint32_t& outH) const;

    // Fast read-only check: returns true iff Present(input) will take a zero-work duplicate-skip
    // return (no drawable acquired, no GPU pass encoded, no command buffer opened).
    bool WillSkipDuplicatePresent(const PresentFrameInput& input);

private:
    id<MTLRenderPipelineState> BuildPostPSO(NSString* vertName,
                                            NSString* fragName,
                                            MTLPixelFormat fmt);
    id<MTLRenderPipelineState> BuildPreResolvePSO(uint8_t ssMode,
                                                  bool adaptive,
                                                  bool hdr,
                                                  MTLPixelFormat fmt);
    void EnsureSmaaLuts();
    void EnsureIntermediateTargets(uint32_t w, uint32_t h, MTLPixelFormat fmt,
                                   bool needSmaa, bool needBloom, bool needShaderWrite,
                                   bool needPong);
    void EnsureMetalFXSpatial(uint32_t inW, uint32_t inH, uint32_t outW, uint32_t outH, MTLPixelFormat fmt);
    bool EnsureFrameInterpolator(uint32_t w, uint32_t h, MTLPixelFormat fmt);
    bool HasPendingFiBuild();
    void ReleaseFrameInterpolator();
    void EnsureAsyncPacerStarted(uint32_t targetHz);
    void PauseAsyncPacerAndDrain();
    void StopAsyncPacer();
    void ConfigureLayerPixelFormat(CAMetalLayer* layer, bool wantHdr);
    void ComputeViewportRect(uint32_t drawW, uint32_t drawH, float contentAspect,
                             const NeoBeetleMetalGraphicsConfig& cfg, float outRect[4]) const;
    bool EvaluateFiPreGuards(const PresentFrameInput& input,
                             bool hasExternalDisplay,
                             uint32_t dupsBeforeUnique,
                             PresentStats& stats,
                             double& outFiDtSec,
                             uint32_t& outFrameStep);
    void TryEmitInterpolatedFrame(id<MTLTexture> curTex,
                                  id<MTLTexture> srcDepthTex,
                                  const float depthSrcUv[4],
                                  const float depthActiveSub[4],
                                  uint32_t snapIdx,
                                  bool asyncPacerMode,
                                  double fiDtSec,
                                  uint32_t frameStep,
                                  bool isPal,
                                  PresentStats& stats,
                                  double& outMinDurationSec,
                                  bool& outQuadFi,
                                  bool& outAsyncReady);
    void ClearPendingQuadFi();

    MetalRuntime* rt_ = nullptr;
    id<MTLDevice> device_ = nil;
    id<MTLLibrary> library_ = nil;
    id<MTLBinaryArchive> archive_ = nil;

    mutable std::mutex layerMutex_;
    CAMetalLayer* mainLayer_ = nil;
    CAMetalLayer* externalLayer_ = nil;
    id attachedMainLayerResSet_ = nil;
    id attachedExtLayerResSet_ = nil;
    uint32_t surfaceW_ = 1;
    uint32_t surfaceH_ = 1;

    NeoBeetleMetalGraphicsConfig pendingCfg_{};
    NeoBeetleMetalGraphicsConfig cfg_{};
    NeoBeetleMetalSlangHookFn slangHook_ = nullptr;
    void* slangUserData_ = nullptr;

    // Post-processing PSOs (cached for both RGBA8Unorm and RGBA16Float)
    std::mutex psoCacheMutex_;
    NSMutableDictionary<NSString*, id<MTLRenderPipelineState>>* psoCache_ = nil;
    id<MTLComputePipelineState> frameDiffComp_ = nil;

    // Official MIT SMAA lookup tables (AreaTex 160x560 RG8, SearchTex 64x16 R8)
    id<MTLTexture> smaaAreaTex_ = nil;
    id<MTLTexture> smaaSearchTex_ = nil;

    // Reusable intermediate render targets (zero per-frame heap alloc!)
    id<MTLTexture> pingTex_ = nil;
    id<MTLTexture> pongTex_ = nil;
    id<MTLTexture> smaaEdgeTex_ = nil;
    id<MTLTexture> smaaWeightTex_ = nil;
    id<MTLTexture> bloomA_ = nil;
    id<MTLTexture> bloomB_ = nil;
    id<MTLTexture> lastPresentedTex_ = nil;
    float lastPresentedUvRect_[4] = { 0.0f, 0.0f, 1.0f, 1.0f };
    float lastActiveSubRect_[4] = { 0.0f, 0.0f, 1.0f, 1.0f };
    float lastInputUvRect_[4] = { 0.0f, 0.0f, 1.0f, 1.0f };
    float lastInputActiveSubRect_[4] = { 0.0f, 0.0f, 1.0f, 1.0f };
    id<MTLTexture> lastInputSourceTex_ = nil;
    uint32_t lastDrawW_ = 0;
    uint32_t lastDrawH_ = 0;
    uint64_t configGen_ = 1;
    uint64_t lastPresentedConfigGen_ = 0;
    bool lastPresentedBlank_ = true;
    bool lastPresentedAdaptive_ = false;
    bool lastPresentedSmaaFused_ = false;
    uint32_t consecutiveDupSkips_ = 0;
    uint32_t workTargetIdleFrames_ = 0;
    std::mutex captureMutex_;
    id<MTLTexture> captureStagingTex_ = nil;
    uint32_t captureStagingW_ = 0;
    uint32_t captureStagingH_ = 0;
    id<MTLTexture> prevNativeTex_ = nil;
    id<MTLBuffer>  sadScratchBuf_ = nil;
    uint32_t cachedW_ = 0;
    uint32_t cachedH_ = 0;
    MTLPixelFormat cachedFmt_ = MTLPixelFormatInvalid;
    bool cachedShaderWrite_ = false;

    // MetalFX Spatial Scaler (iOS 16+) — stored as id to stay clean across SDK headers
    id metalfxSpatial_ = nil;
    uint32_t mfxInW_ = 0, mfxInH_ = 0, mfxOutW_ = 0, mfxOutH_ = 0;
    MTLPixelFormat mfxFmt_ = MTLPixelFormatInvalid;
    bool mfxWasMetal4_ = false;

    // Opt-in iOS 26 MetalFX Frame Interpolation runtime handles & optical-flow ring
    // kFiSnapCount=4 (160 ms @ 25 FPS / 80 ms @ 50 FPS) allows 1-frame ready-gated async
    // presentation on presentQ4_ while q4_ renders the next frame with zero cross-queue stall.
    static constexpr uint32_t kFiSnapCount = 4u;
    static constexpr uint32_t kFiHalfCount = 5u;
    id vtProcessor_ = nil;
    id mfxInterpolator_ = nil;
    id<MTLFence> fiFence_ = nil;
    id<MTLComputePipelineState> fiLumaPso_ = nil;
    id<MTLComputePipelineState> fiCoarsePso_ = nil;
    id<MTLComputePipelineState> fiFinePso_ = nil;
    id<MTLComputePipelineState> fiRefine4Pso_ = nil;
    id<MTLComputePipelineState> fiUpsamplePso_ = nil;
    id<MTLComputePipelineState> fiDepthPso_ = nil;
    id<MTLTexture> fiHalfColor_[kFiHalfCount]   = { nil, nil, nil, nil, nil };
    id<MTLTexture> fiLuma4_[2]                  = { nil, nil };
    id<MTLTexture> fiLuma16_[2]                 = { nil, nil };
    id<MTLTexture> fiCurrTex_[kFiSnapCount]     = { nil, nil, nil, nil };
    id<MTLTexture> fiBloomTex_[kFiSnapCount]    = { nil, nil, nil, nil };
    id<MTLTexture> fiDepthTex_                  = nil;
    id<MTLTexture> fiMotionTex_[kFiSnapCount]   = { nil, nil, nil, nil };
    id<MTLTexture> fiConfTex_[kFiSnapCount]     = { nil, nil, nil, nil };
    id<MTLTexture> fiMidTex_[kFiSnapCount]      = { nil, nil, nil, nil };
    id<MTLBuffer>  fiCoarseMvBuf_               = nil;
    id<MTLBuffer>  fiFineMvBuf_                 = nil;
    id<MTLBuffer>  fiBwdMvBuf_                  = nil;
    id<MTLBuffer>  fiFine4MvBuf_                = nil;
    id<MTLBuffer>  fiCutCounterBuf_             = nil;
    id<MTLBuffer>  fiSceneCutBuf_[kFiSnapCount] = { nil, nil, nil, nil };
    uint32_t fiW_ = 0, fiH_ = 0;
    uint32_t fiMvW_ = 0, fiMvH_ = 0, fiInterpW_ = 0, fiInterpH_ = 0;
    uint32_t fiL16W_ = 0, fiL16H_ = 0;
    uint32_t fiCoarseBx_ = 0, fiCoarseBy_ = 0, fiFineBx_ = 0, fiFineBy_ = 0;
    uint32_t fiFine4Bx_ = 0, fiFine4By_ = 0;
    MTLPixelFormat fiFmt_ = MTLPixelFormatInvalid;
    bool fiWasMetal4_ = false;
    bool fiDepthCleared_ = false;
    uint32_t fiLumaSlot_ = 0;
    uint32_t fiHalfCursor_ = 0;
    uint32_t fiLastPrevHalfIdx_ = 0;
    uint32_t fiLastCurrHalfIdx_ = 0;
    uint32_t fiSnapCursor_ = 0;
    uint32_t fiLastSyncSnapIdx_ = 0;
    bool fiHasPrev_ = false;
    bool fiResetNext_ = true;

    // Asynchronous background compilation for MetalFX FI + optical-flow compute PSOs (0 ms EmuThread stall)
    struct PendingFiBuild {
        uint64_t gen = 0;
        uint32_t w = 0;
        uint32_t h = 0;
        MTLPixelFormat fmt = MTLPixelFormatInvalid;
        bool useMetal4 = false;
        bool inFlight = false;
        bool done = false;
        bool ok = false;
        id<MTLComputePipelineState> lumaPso = nil;
        id<MTLComputePipelineState> coarsePso = nil;
        id<MTLComputePipelineState> finePso = nil;
        id<MTLComputePipelineState> refine4Pso = nil;
        id<MTLComputePipelineState> upsamplePso = nil;
        id<MTLComputePipelineState> depthPso = nil;
        id mfxInterpolator = nil;
        id<MTLFence> fiFence = nil;
        MTLTextureUsage colorUsage = MTLTextureUsageShaderRead;
        MTLTextureUsage outputUsage = MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
        MTLTextureUsage depthUsage = MTLTextureUsageShaderRead;
        MTLTextureUsage motionUsage = MTLTextureUsageShaderRead;
    };
    dispatch_queue_t fiBuildQueue_ = nil;
    std::mutex fiBuildMutex_;
    std::atomic<bool> shuttingDown_{false};
    std::atomic<uint64_t> fiBuildGen_{1};
    PendingFiBuild pendingFiBuild_{};
    bool fiBuildFailed_ = false;
    uint32_t fiFailedW_ = 0;
    uint32_t fiFailedH_ = 0;
    MTLPixelFormat fiFailedFmt_ = MTLPixelFormatInvalid;
    bool fiFailedMetal4_ = false;

    // Dedicated CADisplayLink 120 Hz async presenter state (1 drawable per VSYNC, 0 EmuThread stall)
    struct AsyncFiSnapshot {
        uint64_t seq = 0;
        uint64_t readyEventVal = 0;
        uint64_t configGen = 0;
        uint32_t snapIdx = 0;
        uint32_t drawW = 0;
        uint32_t drawH = 0;
        uint32_t targetHz = 120;
        bool adaptiveHalfRate = false;
        double cycleDurationSec = 1.0 / 25.0;
        MTLPixelFormat drawableFmt = MTLPixelFormatBGRA8Unorm;
        MTLLoadAction loadAct = MTLLoadActionClear;
        bool hasBloom = false;
        PSXPostUniforms pu{};
        id<MTLTexture> prevHalfTex = nil;
        id<MTLTexture> currHalfTex = nil;
        id<MTLTexture> midTex = nil;
        id<MTLTexture> currTex = nil;
        id<MTLTexture> motionTex = nil;
        id<MTLTexture> confTex = nil;
        id<MTLTexture> bloomTex = nil;
        id<MTLBuffer>  sceneCutBuf = nil;
        id<MTLRenderPipelineState> quarterPso = nil;
        id<MTLRenderPipelineState> midPso = nil;
        id<MTLRenderPipelineState> nativePso = nil;
    };
    id asyncPacerObj_ = nil;
    std::mutex asyncTickMutex_;
    std::mutex asyncSnapMutex_;
    std::atomic<bool> asyncPacerEnabled_{false};
    std::atomic<uint64_t> asyncLatestSeq_{0};
    std::atomic<uint64_t> fiSnapConsumedVal_[kFiSnapCount];
    std::atomic<uint64_t> asyncSlotLiveSeq_[kFiSnapCount];
    AsyncFiSnapshot asyncSnaps_[kFiSnapCount];
    uint64_t asyncPublishSeq_ = 0;
    // PresentThread-only playback state (accessed strictly under asyncTickMutex_)
    AsyncFiSnapshot activeAsyncSnap_{};
    int activeAsyncTickIdx_ = 0;
    int activeAsyncPlannedTicks_ = 0;
    bool activeAsyncTrimmed_ = false;
    int activeAsyncNextEmitSkip_ = 0;
    int activeAsyncMidToNativeSkip_ = 1;
    double asyncPhaseAccum_ = 0.0;
    double asyncHalfRateAccum_ = 0.0;
    // Atomic metrics reported back to RHI 1 Hz window & FI budget controller
    std::atomic<uint32_t> asyncPresentedDelta_{0};
    std::atomic<uint32_t> asyncInterpolatedDelta_{0};
    std::atomic<uint64_t> asyncNextDrawNsDelta_{0};
    std::atomic<uint32_t> asyncNextDrawCountDelta_{0};
    std::atomic<uint64_t> asyncNextDrawMaxNs_{0};
    std::atomic<uint64_t> asyncPresNdEmaUs_{0};
    std::atomic<uint32_t> asyncPresBackpressureDelta_{0};

    // Synchronous fallback 4x state (used only when Metal 4 async queue is unavailable)
    bool fiPendingSecondHalf_ = false;
    id<MTLTexture> fiPendingCurTex_ = nil;
    id<MTLTexture> fiPendingBloomTex_ = nil;
    id<MTLTexture> fiPendingAuxTex_ = nil;
    uint32_t fiPendingSnapIdx_ = 0;
    PSXPostUniforms fiPendingPu_{};
    MTLLoadAction fiPendingLoadAct_ = MTLLoadActionClear;
    bool fiPendingUsedIntermediate_ = false;
    uint64_t fiPendingConfigGen_ = 0;
    uint32_t fiPendingDrawW_ = 0;
    uint32_t fiPendingDrawH_ = 0;
    double fiPendingMinDurSec_ = 0.005;
    uint32_t fiDupsSinceUnique_ = 0;
    double fiGpuLoadEma_ = 0.0;
    double fiNextDrawEmaMs_ = 0.0;
    double fiSlotWaitEmaMs_ = 0.0;
    char fiLastUniqueStatus_[64] = "off";
    uint32_t fiOverBudgetStreak_ = 0;
    uint32_t fiBudgetCooldown_ = 0;
    uint32_t fiBudgetBackoff_ = 0;
    uint32_t fiHealthyStreak_ = 0;
    bool fiBudgetBypassed_ = false;
    bool fiRateSteppedTo60_ = false;
    uint32_t fiRateOverStreak_ = 0;
    uint32_t fiRateStepCooldown_ = 0;
    uint32_t fiRateStepBackoff_ = 0;
    uint32_t fiRateHealthyStreak_ = 0;
    uint32_t fiRateGraceFrames_ = 0;
    uint32_t fiResumeGraceFrames_ = 0;
    std::atomic<bool> fiPendingResumeGrace_{false};
    uint8_t fiLastMode_ = 0;
    uint8_t fiLastTargetHz_ = 0;
    std::atomic<uint32_t> maxDisplayHz_{120u};
    bool fiProbed_ = false;
    bool fiMetalFXAvailable_ = false;
    bool fiVideoToolboxAvailable_ = false;
    uint32_t lastSadValue_ = 0;
    bool hasPrevFrame_ = false;
};

} // namespace BeetleMetal

#endif // BEETLE_METAL_PRESENTATION_H
