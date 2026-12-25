// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Native Metal 4 Presentation & Post-Processing Pipeline for BeetleMetalCore
// (with automatic Metal 3 fallback on iOS < 26).
// - Precompiled default.metallib + persistent MTLBinaryArchive.
// - MIT SMAA 3-pass (AreaTex + SearchTex), AMD FSR 1 (EASU+RCAS), CAS, FXAA,
//   Anime4K, CRT, Bloom, Full Color Grading, HDR/EDR, NeoSlangRenderer hook.
// - Genuine MetalFX Spatial (MTL4FXSpatialScaler on Metal 4 / MTLFXSpatialScaler on Metal 3).
// - MetalFX Temporal is intentionally NOT faked with zero motion vectors.
// - Opt-in iOS 26 Frame Interpolation (MTLFXFrameInterpolator / VideoToolbox
//   VTLowLatencyFrameInterpolation), OFF by default, with strict scene-cut,
//   duplicate-frame, 24bpp FMV, thermal, and GPU-budget safety guards.

#import "mtl_presentation.h"

#import <CoreGraphics/CoreGraphics.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <pthread.h>
#include <time.h>

#include "psx_shader_common.h"
#include "third_party/smaa/AreaTex.h"
#include "third_party/smaa/SearchTex.h"

// Dedicated high-QoS CADisplayLink thread driving 120 Hz ProMotion presentation
// (1 single drawable per 8.33 ms VSYNC, zero MainThread or EmuThread blocking).
@interface RBBeetleMetalDisplayPacer : NSObject {
    BeetleMetal::MetalPresenter* _presenter;
    NSThread* _thread;
    CADisplayLink* _link;
    CFRunLoopRef _runLoop;
    std::mutex _stateMutex;
    std::atomic<bool> _stopRequested;
    std::atomic<uint32_t> _desiredHz;
    std::atomic<bool> _hzDirty;
    dispatch_semaphore_t _startedSem;
    dispatch_semaphore_t _stoppedSem;
    bool _running;
}
- (instancetype)initWithPresenter:(BeetleMetal::MetalPresenter*)presenter;
- (void)startWithTargetHz:(uint32_t)targetHz;
- (void)updateTargetHz:(uint32_t)targetHz;
- (void)stop;
@end

@implementation RBBeetleMetalDisplayPacer

- (instancetype)initWithPresenter:(BeetleMetal::MetalPresenter*)presenter {
    self = [super init];
    if (self) {
        _presenter = presenter;
        _runLoop = NULL;
        _stopRequested.store(false, std::memory_order_relaxed);
        _desiredHz.store(120u, std::memory_order_relaxed);
        _hzDirty.store(false, std::memory_order_relaxed);
        _running = false;
    }
    return self;
}

- (void)applyPreferredRateToLink:(CADisplayLink*)link targetHz:(uint32_t)hz {
    if (!link) return;
    if (@available(iOS 15.0, *)) {
        const float rate = (hz >= 100u) ? 120.0f : 60.0f;
        link.preferredFrameRateRange = CAFrameRateRangeMake(rate, rate, rate);
    }
}

- (void)startWithTargetHz:(uint32_t)targetHz {
    const uint32_t norm = (targetHz >= 100u) ? 120u : 60u;
    dispatch_semaphore_t startSem = nil;
    {
        std::lock_guard<std::mutex> lk(_stateMutex);
        if (_running) {
            if (_desiredHz.exchange(norm, std::memory_order_acq_rel) != norm) {
                _hzDirty.store(true, std::memory_order_release);
            }
            return;
        }
        _desiredHz.store(norm, std::memory_order_release);
        _stopRequested.store(false, std::memory_order_release);
        _hzDirty.store(false, std::memory_order_release);
        startSem = dispatch_semaphore_create(0);
        _startedSem = startSem;
        _stoppedSem = dispatch_semaphore_create(0);
        _thread = [[NSThread alloc] initWithTarget:self selector:@selector(pacerThreadMain) object:nil];
        _thread.qualityOfService = NSQualityOfServiceUserInteractive;
        _thread.name = @"BeetleMetal.ProMotion120Hz";
        _running = true;
        [_thread start];
    }
    // Wait AFTER releasing _stateMutex so pacerThreadMain can acquire _stateMutex, register
    // its CFRunLoop, and signal startSem immediately instead of self-deadlocking for 500 ms.
    if (startSem) {
        dispatch_semaphore_wait(startSem, dispatch_time(DISPATCH_TIME_NOW, 500ll * NSEC_PER_MSEC));
    }
}

- (void)updateTargetHz:(uint32_t)targetHz {
    const uint32_t norm = (targetHz >= 100u) ? 120u : 60u;
    if (_desiredHz.exchange(norm, std::memory_order_acq_rel) != norm) {
        _hzDirty.store(true, std::memory_order_release);
    }
}

- (void)stop {
    dispatch_semaphore_t stopSem = nil;
    {
        std::lock_guard<std::mutex> lk(_stateMutex);
        if (!_running) return;
        _stopRequested.store(true, std::memory_order_release);
        if (_runLoop != NULL) {
            CFRunLoopStop(_runLoop);
        }
        stopSem = _stoppedSem;
    }
    if (stopSem) {
        dispatch_semaphore_wait(stopSem, dispatch_time(DISPATCH_TIME_NOW, 1500ll * NSEC_PER_MSEC));
    }
    std::lock_guard<std::mutex> lk(_stateMutex);
    _running = false;
    _thread = nil;
    _startedSem = nil;
    _stoppedSem = nil;
}

- (void)pacerThreadMain {
    @autoreleasepool {
        /* TEMP PROBE Seg51 - remove after next capture */
        pthread_setname_np("BM.Present");
        CFRunLoopRef rl = CFRunLoopGetCurrent();
        dispatch_semaphore_t startSem = nil;
        dispatch_semaphore_t stopSem = nil;
        {
            std::lock_guard<std::mutex> lk(_stateMutex);
            _runLoop = rl;
            if (_runLoop) CFRetain(_runLoop);
            startSem = _startedSem;
            stopSem = _stoppedSem;
        }
        _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(onDisplayLinkTick:)];
        [self applyPreferredRateToLink:_link targetHz:_desiredHz.load(std::memory_order_acquire)];
        [_link addToRunLoop:[NSRunLoop currentRunLoop] forMode:NSRunLoopCommonModes];
        if (startSem) {
            dispatch_semaphore_signal(startSem);
        }
        while (!_stopRequested.load(std::memory_order_acquire)) {
            @autoreleasepool {
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
            }
        }
        [_link invalidate];
        _link = nil;
        {
            std::lock_guard<std::mutex> lk(_stateMutex);
            if (_runLoop) {
                CFRelease(_runLoop);
                _runLoop = NULL;
            }
        }
        if (stopSem) {
            dispatch_semaphore_signal(stopSem);
        }
    }
}

- (void)onDisplayLinkTick:(CADisplayLink*)link {
    if (_stopRequested.load(std::memory_order_acquire)) return;
    if (_hzDirty.exchange(false, std::memory_order_acq_rel)) {
        [self applyPreferredRateToLink:link targetHz:_desiredHz.load(std::memory_order_acquire)];
    }
    double hz = 0.0;
    const CFTimeInterval dt = link.targetTimestamp - link.timestamp;
    if (dt > 0.002 && dt < 0.1) {
        hz = 1.0 / dt;
    }
    if (_presenter) {
        _presenter->OnAsyncDisplayTick(hz);
    }
}

@end

namespace BeetleMetal {

static inline uint64_t PresNowUptimeNs() {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static id<MTLTexture> CreateTargetTex(MetalRuntime* rt, id<MTLDevice> dev, uint32_t w, uint32_t h,
                                      MTLPixelFormat fmt, MTLTextureUsage usage,
                                      MTLStorageMode storage = MTLStorageModePrivate) {
    w = std::max(1u, std::min(w, 8192u));
    h = std::max(1u, std::min(h, 8192u));
    MTLTextureDescriptor* desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                    width:w
                                                                                   height:h
                                                                                mipmapped:NO];
    desc.storageMode = storage;
    desc.usage = usage;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:desc];
    if (rt && tex) rt->TrackAllocation(tex);
    return tex;
}

MetalPresenter::MetalPresenter(MetalRuntime* runtime, id<MTLLibrary> library, id<MTLBinaryArchive> archive)
    : rt_(runtime), device_(runtime ? runtime->Device() : nil), library_(library), archive_(archive) {
    psoCache_ = [NSMutableDictionary dictionary];
    sadScratchBuf_ = [device_ newBufferWithLength:sizeof(uint32_t) options:MTLResourceStorageModeShared];
    if (rt_ && sadScratchBuf_) rt_->TrackAllocation(sadScratchBuf_);

    id<MTLFunction> diffFn = [library_ newFunctionWithName:@"psx_frame_diff_comp"];
    if (diffFn) {
        NSError* err = nil;
        frameDiffComp_ = [device_ newComputePipelineStateWithFunction:diffFn error:&err];
    }

    // Default safe configuration
    cfg_.struct_size = sizeof(cfg_);
    cfg_.saturation = 1.0f;
    cfg_.contrast = 1.0f;
    cfg_.gamma = 1.0f;
    cfg_.bloom_radius = 1.5f;
    cfg_.vignette_radius = 0.75f;
    cfg_.smaa_edge_threshold = 0.10f;
    cfg_.hdr_peak_nits = 1000.0f;
    cfg_.hdr_paper_white_nits = 200.0f;
    cfg_.frame_interp_mode = NEO_PS1_FI_OFF;
    cfg_.frame_interp_target_hz = 120;
    pendingCfg_ = cfg_;
    for (uint32_t i = 0; i < kFiSnapCount; ++i) {
        fiSnapConsumedVal_[i].store(0u, std::memory_order_relaxed);
        asyncSlotLiveSeq_[i].store(0u, std::memory_order_relaxed);
    }
    fiBuildQueue_ = dispatch_queue_create(
        "com.rewindbox.beetle.fi_build",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
}

MetalPresenter::~MetalPresenter() {
    shuttingDown_.store(true, std::memory_order_release);
    fiBuildGen_.fetch_add(1u, std::memory_order_acq_rel);
    if (fiBuildQueue_) {
        dispatch_sync(fiBuildQueue_, ^{});
    }
    {
        std::lock_guard<std::mutex> blk(fiBuildMutex_);
        pendingFiBuild_ = PendingFiBuild{};
    }
    fiBuildQueue_ = nil;
    StopAsyncPacer();
    {
        std::lock_guard<std::mutex> lk(layerMutex_);
        if (rt_) {
            if (attachedMainLayerResSet_) rt_->DetachResidencyHandle(attachedMainLayerResSet_);
            if (attachedExtLayerResSet_) rt_->DetachResidencyHandle(attachedExtLayerResSet_);
        }
        attachedMainLayerResSet_ = nil;
        attachedExtLayerResSet_ = nil;
        mainLayer_ = nil;
        externalLayer_ = nil;
    }
    EvictTransientTargets();
    ReleaseFrameInterpolator();
    if (rt_) {
        if (smaaAreaTex_) rt_->RetireAllocation(smaaAreaTex_);
        if (smaaSearchTex_) rt_->RetireAllocation(smaaSearchTex_);
        if (sadScratchBuf_) rt_->RetireAllocation(sadScratchBuf_);
    }
    smaaAreaTex_ = nil;
    smaaSearchTex_ = nil;
    psoCache_ = nil;
    frameDiffComp_ = nil;
    fiLumaPso_ = nil;
    fiCoarsePso_ = nil;
    fiFinePso_ = nil;
    fiUpsamplePso_ = nil;
    sadScratchBuf_ = nil;
}

void MetalPresenter::SetMainLayer(CAMetalLayer* layer, uint32_t width, uint32_t height) {
    bool layerChangedQuick = false;
    {
        std::lock_guard<std::mutex> lk(layerMutex_);
        layerChangedQuick = (mainLayer_ != layer);
        if (layerChangedQuick || surfaceW_ != std::max(1u, width) || surfaceH_ != std::max(1u, height)) {
            asyncPacerEnabled_.store(false, std::memory_order_release);
        }
    }
    if (layerChangedQuick) {
        PauseAsyncPacerAndDrain();
    }
    std::lock_guard<std::mutex> lk(layerMutex_);
    const bool layerChanged = (mainLayer_ != layer);
    if (layerChanged && rt_ && attachedMainLayerResSet_) {
        rt_->DetachResidencyHandle(attachedMainLayerResSet_);
        attachedMainLayerResSet_ = nil;
    }
    mainLayer_ = layer;
    surfaceW_ = std::max(1u, width);
    surfaceH_ = std::max(1u, height);
    configGen_++;
    if (layerChanged) {
        lastPresentedBlank_ = false;
        lastDrawW_ = 0;
        lastDrawH_ = 0;
        lastInputSourceTex_ = nil;
        lastPresentedSmaaFused_ = false;
        lastPresentedConfigGen_ = 0;
        consecutiveDupSkips_ = 0;
    }
    if (mainLayer_) {
        if ([NSThread isMainThread]) {
            const NSInteger maxHz = [UIScreen mainScreen].maximumFramesPerSecond;
            if (maxHz > 0) {
                maxDisplayHz_.store((uint32_t)maxHz, std::memory_order_relaxed);
            }
        }
        if (layerChanged) {
            mainLayer_.device = device_;
            mainLayer_.maximumDrawableCount = 3;
            // Set framebufferOnly only on initial attach so RewindTranslation's temporary
            // framebufferOnly=NO override survives orientation and skin layout resizes.
            mainLayer_.framebufferOnly = YES;
        }
        if (mainLayer_.drawableSize.width <= 0 || mainLayer_.drawableSize.height <= 0) {
            mainLayer_.drawableSize = CGSizeMake(surfaceW_, surfaceH_);
        }
        if (layerChanged) {
            ConfigureLayerPixelFormat(mainLayer_, pendingCfg_.hdr_enabled != 0);
        }
        if (rt_) {
            attachedMainLayerResSet_ =
                rt_->AttachLayerResidencyHandle(mainLayer_, attachedMainLayerResSet_);
        }
    }
}

void MetalPresenter::SetExternalLayer(CAMetalLayer* layer) {
    if (layer != nil) {
        asyncPacerEnabled_.store(false, std::memory_order_release);
    }
    std::lock_guard<std::mutex> lk(layerMutex_);
    const bool layerChanged = (externalLayer_ != layer);
    if (layerChanged && rt_ && attachedExtLayerResSet_) {
        rt_->DetachResidencyHandle(attachedExtLayerResSet_);
        attachedExtLayerResSet_ = nil;
    }
    externalLayer_ = layer;
    configGen_++;
    if (externalLayer_) {
        if (layerChanged) {
            externalLayer_.device = device_;
            externalLayer_.maximumDrawableCount = 3;
            externalLayer_.framebufferOnly = YES;
            ConfigureLayerPixelFormat(externalLayer_, pendingCfg_.hdr_enabled != 0);
        }
        if (rt_) {
            attachedExtLayerResSet_ =
                rt_->AttachLayerResidencyHandle(externalLayer_, attachedExtLayerResSet_);
        }
    }
}

void MetalPresenter::SetSlangHook(NeoBeetleMetalSlangHookFn fn, void* userData) {
    std::lock_guard<std::mutex> lk(layerMutex_);
    slangHook_ = fn;
    slangUserData_ = userData;
    configGen_++;
}

void MetalPresenter::ApplyConfig(const NeoBeetleMetalGraphicsConfig& cfg) {
    std::lock_guard<std::mutex> lk(layerMutex_);
    const bool hdrChanged = (pendingCfg_.hdr_enabled != cfg.hdr_enabled);
    if (hdrChanged || cfg.frame_interp_mode == NEO_PS1_FI_OFF ||
        cfg.frame_interp_target_hz != pendingCfg_.frame_interp_target_hz ||
        cfg.aspect_mode != pendingCfg_.aspect_mode) {
        asyncPacerEnabled_.store(false, std::memory_order_release);
    }
    pendingCfg_ = cfg;
    configGen_++;
    if (hdrChanged) {
        if (mainLayer_) ConfigureLayerPixelFormat(mainLayer_, pendingCfg_.hdr_enabled != 0);
        if (externalLayer_) ConfigureLayerPixelFormat(externalLayer_, pendingCfg_.hdr_enabled != 0);
    }
}

void MetalPresenter::ConfigureLayerPixelFormat(CAMetalLayer* layer, bool wantHdr) {
    if (!layer) return;
    if (wantHdr) {
        layer.pixelFormat = MTLPixelFormatRGBA16Float;
        layer.wantsExtendedDynamicRangeContent = YES;
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearSRGB);
        if (cs) {
            layer.colorspace = cs;
            CGColorSpaceRelease(cs);
        }
    } else {
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        layer.wantsExtendedDynamicRangeContent = NO;
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if (cs) {
            layer.colorspace = cs;
            CGColorSpaceRelease(cs);
        }
    }
}

void MetalPresenter::PauseAsyncPacer() {
    asyncPacerEnabled_.store(false, std::memory_order_release);
    fiPendingResumeGrace_.store(true, std::memory_order_release);
}

void MetalPresenter::EnsureAsyncPacerStarted(uint32_t targetHz) {
    RBBeetleMetalDisplayPacer* pacer = (RBBeetleMetalDisplayPacer*)asyncPacerObj_;
    if (!pacer) {
        pacer = [[RBBeetleMetalDisplayPacer alloc] initWithPresenter:this];
        asyncPacerObj_ = pacer;
    }
    [pacer startWithTargetHz:targetHz];
}

void MetalPresenter::PauseAsyncPacerAndDrain() {
    const bool wasEnabled = asyncPacerEnabled_.exchange(false, std::memory_order_acq_rel);
    if (wasEnabled || asyncPacerObj_ != nil) {
        std::lock_guard<std::mutex> lk(asyncTickMutex_);
        activeAsyncSnap_ = AsyncFiSnapshot{};
        activeAsyncTickIdx_ = 0;
        activeAsyncPlannedTicks_ = 0;
        activeAsyncTrimmed_ = false;
        activeAsyncNextEmitSkip_ = 0;
        activeAsyncMidToNativeSkip_ = 1;
        asyncPhaseAccum_ = 0.0;
        asyncHalfRateAccum_ = 0.0;
    }
    asyncPresNdEmaUs_.store(0ull, std::memory_order_relaxed);
    asyncPresBackpressureDelta_.store(0u, std::memory_order_relaxed);
    {
        std::lock_guard<std::mutex> slk(asyncSnapMutex_);
        for (uint32_t i = 0; i < kFiSnapCount; ++i) {
            asyncSnaps_[i] = AsyncFiSnapshot{};
            asyncSlotLiveSeq_[i].store(0u, std::memory_order_release);
        }
        asyncLatestSeq_.store(0u, std::memory_order_release);
    }
    if (rt_) {
        rt_->WaitAsyncPresentIdle();
    }
}

void MetalPresenter::StopAsyncPacer() {
    asyncPacerEnabled_.store(false, std::memory_order_release);
    RBBeetleMetalDisplayPacer* pacer = (RBBeetleMetalDisplayPacer*)asyncPacerObj_;
    if (pacer) {
        [pacer stop];
        asyncPacerObj_ = nil;
    }
    {
        std::lock_guard<std::mutex> lk(asyncTickMutex_);
        activeAsyncSnap_ = AsyncFiSnapshot{};
        activeAsyncTickIdx_ = 0;
        activeAsyncPlannedTicks_ = 0;
        activeAsyncTrimmed_ = false;
        activeAsyncNextEmitSkip_ = 0;
        activeAsyncMidToNativeSkip_ = 1;
        asyncPhaseAccum_ = 0.0;
        asyncHalfRateAccum_ = 0.0;
    }
    asyncPresNdEmaUs_.store(0ull, std::memory_order_relaxed);
    asyncPresBackpressureDelta_.store(0u, std::memory_order_relaxed);
    {
        std::lock_guard<std::mutex> slk(asyncSnapMutex_);
        for (uint32_t i = 0; i < kFiSnapCount; ++i) {
            asyncSnaps_[i] = AsyncFiSnapshot{};
            asyncSlotLiveSeq_[i].store(0u, std::memory_order_release);
        }
        asyncLatestSeq_.store(0u, std::memory_order_release);
    }
    if (rt_) {
        rt_->WaitAsyncPresentIdle();
    }
}

void MetalPresenter::TakeAsyncPresentStats(uint32_t& outPresented,
                                           uint32_t& outInterpolated,
                                           double& outNextDrawMs,
                                           double& outNextDrawMaxMs,
                                           uint32_t& outNextDrawCount,
                                           double& outPresGpuMs) {
    outPresented = asyncPresentedDelta_.exchange(0u, std::memory_order_relaxed);
    outInterpolated = asyncInterpolatedDelta_.exchange(0u, std::memory_order_relaxed);
    const uint64_t ndNs = asyncNextDrawNsDelta_.exchange(0ull, std::memory_order_relaxed);
    outNextDrawCount = asyncNextDrawCountDelta_.exchange(0u, std::memory_order_relaxed);
    const uint64_t maxNs = asyncNextDrawMaxNs_.exchange(0ull, std::memory_order_relaxed);
    outNextDrawMs = double(ndNs) * 1e-6;
    outNextDrawMaxMs = double(maxNs) * 1e-6;
    double gpuTotMs = 0.0;
    uint32_t gpuCnt = 0u;
    if (rt_) {
        rt_->TakeAsyncPresentGpuStats(gpuTotMs, gpuCnt);
    }
    outPresGpuMs = (gpuCnt > 0u) ? (gpuTotMs / double(gpuCnt)) : 0.0;
}

void MetalPresenter::EvictTransientTargets() {
    StopAsyncPacer();
    ClearPendingQuadFi();
    {
        std::lock_guard<std::mutex> capLk(captureMutex_);
        if (rt_ && captureStagingTex_) {
            rt_->RetireAllocation(captureStagingTex_);
        }
        captureStagingTex_ = nil;
        captureStagingW_ = 0;
        captureStagingH_ = 0;
        lastPresentedTex_ = nil;
    }
    if (rt_) {
        if (pingTex_) rt_->RetireAllocation(pingTex_);
        if (pongTex_) rt_->RetireAllocation(pongTex_);
        if (smaaEdgeTex_) rt_->RetireAllocation(smaaEdgeTex_);
        if (smaaWeightTex_) rt_->RetireAllocation(smaaWeightTex_);
        if (bloomA_) rt_->RetireAllocation(bloomA_);
        if (bloomB_) rt_->RetireAllocation(bloomB_);
        if (prevNativeTex_) rt_->RetireAllocation(prevNativeTex_);
        if (metalfxSpatial_) rt_->RetireAllocation(metalfxSpatial_);
    }
    pingTex_ = nil;
    pongTex_ = nil;
    smaaEdgeTex_ = nil;
    smaaWeightTex_ = nil;
    bloomA_ = nil;
    bloomB_ = nil;
    lastInputSourceTex_ = nil;
    lastPresentedSmaaFused_ = false;
    prevNativeTex_ = nil;
    metalfxSpatial_ = nil;
    ReleaseFrameInterpolator();
    cachedW_ = cachedH_ = 0;
    cachedFmt_ = MTLPixelFormatInvalid;
    cachedShaderWrite_ = false;
    mfxInW_ = mfxInH_ = mfxOutW_ = mfxOutH_ = 0;
    mfxWasMetal4_ = false;
    hasPrevFrame_ = false;
    lastPresentedBlank_ = false;
    lastDrawW_ = 0;
    lastDrawH_ = 0;
    lastPresentedConfigGen_ = 0;
    consecutiveDupSkips_ = 0;
    workTargetIdleFrames_ = 0;
    {
        std::lock_guard<std::mutex> lk(layerMutex_);
        configGen_++;
    }
}

id<MTLRenderPipelineState> MetalPresenter::BuildPostPSO(NSString* vertName,
                                                        NSString* fragName,
                                                        MTLPixelFormat fmt) {
    NSString* key = [NSString stringWithFormat:@"%@|%@|%lu", vertName, fragName, (unsigned long)fmt];
    {
        std::lock_guard<std::mutex> lk(psoCacheMutex_);
        id<MTLRenderPipelineState> cached = psoCache_[key];
        if (cached) return cached;
    }

    id<MTLFunction> vf = [library_ newFunctionWithName:vertName];
    id<MTLFunction> ff = [library_ newFunctionWithName:fragName];
    if (!vf || !ff) return nil;

    MTLRenderPipelineDescriptor* desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = vf;
    desc.fragmentFunction = ff;
    desc.colorAttachments[0].pixelFormat = fmt;
    if (archive_) {
        desc.binaryArchives = @[ archive_ ];
    }

    NSError* err = nil;
    id<MTLRenderPipelineState> pso = [device_ newRenderPipelineStateWithDescriptor:desc error:&err];
    if (pso) {
        if (archive_) {
            NSError* archErr = nil;
            [archive_ addRenderPipelineFunctionsWithDescriptor:desc error:&archErr];
        }
        std::lock_guard<std::mutex> lk(psoCacheMutex_);
        psoCache_[key] = pso;
    }
    return pso;
}

id<MTLRenderPipelineState> MetalPresenter::BuildPreResolvePSO(uint8_t ssMode,
                                                              bool adaptive,
                                                              bool hdr,
                                                              MTLPixelFormat fmt) {
    const uint8_t cSs = std::min<uint8_t>(ssMode, 3u);
    NSString* key = [NSString stringWithFormat:@"psx_present_vert|psx_preresolve_spec_frag|%u|%u|%u|%lu",
                     (unsigned)cSs, adaptive ? 1u : 0u, hdr ? 1u : 0u, (unsigned long)fmt];
    {
        std::lock_guard<std::mutex> lk(psoCacheMutex_);
        id<MTLRenderPipelineState> cached = psoCache_[key];
        if (cached) return cached;
    }

    MTLFunctionConstantValues* fcv = [MTLFunctionConstantValues new];
    uint8_t ssVal = cSs;
    bool adaptVal = adaptive;
    bool hdrVal = hdr;
    [fcv setConstantValue:&ssVal    type:MTLDataTypeUChar atIndex:PSX_PRE_FC_SS_MODE];
    [fcv setConstantValue:&adaptVal type:MTLDataTypeBool  atIndex:PSX_PRE_FC_ADAPTIVE];
    [fcv setConstantValue:&hdrVal   type:MTLDataTypeBool  atIndex:PSX_PRE_FC_HDR];

    NSError* err = nil;
    id<MTLFunction> vf = [library_ newFunctionWithName:@"psx_present_vert"];
    id<MTLFunction> ff = [library_ newFunctionWithName:@"psx_preresolve_spec_frag"
                                        constantValues:fcv
                                                 error:&err];
    if (!vf || !ff) {
        return BuildPostPSO(@"psx_present_vert", @"psx_preresolve_frag", fmt);
    }

    MTLRenderPipelineDescriptor* desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = vf;
    desc.fragmentFunction = ff;
    desc.colorAttachments[0].pixelFormat = fmt;
    if (archive_) {
        desc.binaryArchives = @[ archive_ ];
    }

    id<MTLRenderPipelineState> pso = [device_ newRenderPipelineStateWithDescriptor:desc error:&err];
    if (!pso && archive_) {
        desc.binaryArchives = nil;
        pso = [device_ newRenderPipelineStateWithDescriptor:desc error:&err];
    }
    if (pso) {
        if (archive_) {
            NSError* archErr = nil;
            [archive_ addRenderPipelineFunctionsWithDescriptor:desc error:&archErr];
        }
        std::lock_guard<std::mutex> lk(psoCacheMutex_);
        psoCache_[key] = pso;
        return pso;
    }
    return BuildPostPSO(@"psx_present_vert", @"psx_preresolve_frag", fmt);
}

void MetalPresenter::EnsureSmaaLuts() {
    if (!smaaAreaTex_) {
        MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG8Unorm
                                                                                     width:AREATEX_WIDTH
                                                                                    height:AREATEX_HEIGHT
                                                                                 mipmapped:NO];
        d.storageMode = MTLStorageModeShared;
        d.usage = MTLTextureUsageShaderRead;
        smaaAreaTex_ = [device_ newTextureWithDescriptor:d];
        [smaaAreaTex_ replaceRegion:MTLRegionMake2D(0, 0, AREATEX_WIDTH, AREATEX_HEIGHT)
                        mipmapLevel:0
                          withBytes:areaTexBytes
                        bytesPerRow:AREATEX_PITCH];
        if (rt_ && smaaAreaTex_) rt_->TrackAllocation(smaaAreaTex_);
    }
    if (!smaaSearchTex_) {
        MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                                                     width:SEARCHTEX_WIDTH
                                                                                    height:SEARCHTEX_HEIGHT
                                                                                 mipmapped:NO];
        d.storageMode = MTLStorageModeShared;
        d.usage = MTLTextureUsageShaderRead;
        smaaSearchTex_ = [device_ newTextureWithDescriptor:d];
        [smaaSearchTex_ replaceRegion:MTLRegionMake2D(0, 0, SEARCHTEX_WIDTH, SEARCHTEX_HEIGHT)
                          mipmapLevel:0
                            withBytes:searchTexBytes
                          bytesPerRow:SEARCHTEX_PITCH];
        if (rt_ && smaaSearchTex_) rt_->TrackAllocation(smaaSearchTex_);
    }
}

void MetalPresenter::EnsureIntermediateTargets(uint32_t w, uint32_t h, MTLPixelFormat fmt,
                                               bool needSmaa, bool needBloom, bool needShaderWrite,
                                               bool needPong) {
    // Omit MTLTextureUsageShaderWrite when MetalFX/Slang compute writes are inactive
    // so Apple Silicon GPUs enable Lossless Color Compression (LCC) on ping/pong targets.
    const MTLTextureUsage rw = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead |
                               (needShaderWrite ? MTLTextureUsageShaderWrite : 0);
    if (cachedW_ != w || cachedH_ != h || cachedFmt_ != fmt || cachedShaderWrite_ != needShaderWrite) {
        PauseAsyncPacerAndDrain();
        {
            std::lock_guard<std::mutex> capLk(captureMutex_);
            if (lastPresentedTex_ == pingTex_ || lastPresentedTex_ == pongTex_) {
                lastPresentedTex_ = nil;
            }
        }
        if (rt_) {
            if (pingTex_) rt_->RetireAllocation(pingTex_);
            if (pongTex_) rt_->RetireAllocation(pongTex_);
            if (smaaEdgeTex_) rt_->RetireAllocation(smaaEdgeTex_);
            if (smaaWeightTex_) rt_->RetireAllocation(smaaWeightTex_);
            if (bloomA_) rt_->RetireAllocation(bloomA_);
            if (bloomB_) rt_->RetireAllocation(bloomB_);
            if (prevNativeTex_) rt_->RetireAllocation(prevNativeTex_);
        }
        pingTex_ = CreateTargetTex(rt_, device_, w, h, fmt, rw);
        pongTex_ = needPong ? CreateTargetTex(rt_, device_, w, h, fmt, rw) : nil;
        smaaEdgeTex_ = nil;
        smaaWeightTex_ = nil;
        bloomA_ = nil;
        bloomB_ = nil;
        prevNativeTex_ = nil;
        hasPrevFrame_ = false;
        cachedW_ = w;
        cachedH_ = h;
        cachedFmt_ = fmt;
        cachedShaderWrite_ = needShaderWrite;
    } else if (needPong && !pongTex_) {
        pongTex_ = CreateTargetTex(rt_, device_, w, h, fmt, rw);
    } else if (!needPong && pongTex_) {
        {
            std::lock_guard<std::mutex> capLk(captureMutex_);
            if (lastPresentedTex_ == pongTex_) {
                lastPresentedTex_ = nil;
            }
        }
        if (rt_) rt_->RetireAllocation(pongTex_);
        pongTex_ = nil;
    }
    if (needSmaa && (!smaaEdgeTex_ || !smaaWeightTex_)) {
        EnsureSmaaLuts();
        smaaEdgeTex_ = CreateTargetTex(rt_, device_, w, h, MTLPixelFormatRG8Unorm,
                                       MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
        smaaWeightTex_ = CreateTargetTex(rt_, device_, w, h, MTLPixelFormatRGBA8Unorm,
                                         MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    } else if (!needSmaa && (smaaEdgeTex_ || smaaWeightTex_)) {
        if (rt_) {
            if (smaaEdgeTex_) rt_->RetireAllocation(smaaEdgeTex_);
            if (smaaWeightTex_) rt_->RetireAllocation(smaaWeightTex_);
        }
        smaaEdgeTex_ = nil;
        smaaWeightTex_ = nil;
    }
    if (needBloom && (!bloomA_ || !bloomB_)) {
        uint32_t bw = std::max(1u, w / 4u);
        uint32_t bh = std::max(1u, h / 4u);
        bloomA_ = CreateTargetTex(rt_, device_, bw, bh, fmt, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
        bloomB_ = CreateTargetTex(rt_, device_, bw, bh, fmt, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    } else if (!needBloom && (bloomA_ || bloomB_)) {
        if (rt_) {
            if (bloomA_) rt_->RetireAllocation(bloomA_);
            if (bloomB_) rt_->RetireAllocation(bloomB_);
        }
        bloomA_ = nil;
        bloomB_ = nil;
    }
}

void MetalPresenter::EnsureMetalFXSpatial(uint32_t inW, uint32_t inH, uint32_t outW, uint32_t outH, MTLPixelFormat fmt) {
    if (!rt_) return;
    const bool curM4 = rt_->IsMetal4Active();
    if (metalfxSpatial_ && mfxWasMetal4_ == curM4 &&
        mfxInW_ == inW && mfxInH_ == inH && mfxOutW_ == outW && mfxOutH_ == outH && mfxFmt_ == fmt) {
        return;
    }
    if (metalfxSpatial_) {
        rt_->RetireAllocation(metalfxSpatial_);
        metalfxSpatial_ = nil;
    }
    id scaler = rt_->CreateMetalFXSpatialScaler(inW, inH, outW, outH, fmt, cfg_.hdr_enabled != 0);
    metalfxSpatial_ = scaler;
    if (scaler) {
        mfxInW_ = inW; mfxInH_ = inH; mfxOutW_ = outW; mfxOutH_ = outH; mfxFmt_ = fmt;
        mfxWasMetal4_ = curM4;
    }
}

void MetalPresenter::ComputeViewportRect(uint32_t drawW, uint32_t drawH, float contentAspect,
                                         const NeoBeetleMetalGraphicsConfig& cfg, float outRect[4]) const {
    float targetAspect = contentAspect;
    switch (cfg.aspect_mode) {
        case NEO_PS1_ASPECT_16_9:   targetAspect = 16.0f / 9.0f; break;
        case NEO_PS1_ASPECT_16_10:  targetAspect = 16.0f / 10.0f; break;
        case NEO_PS1_ASPECT_19_5_9: targetAspect = 19.5f / 9.0f; break;
        case NEO_PS1_ASPECT_20_9:   targetAspect = 20.0f / 9.0f; break;
        case NEO_PS1_ASPECT_21_9:   targetAspect = 21.0f / 9.0f; break;
        case NEO_PS1_ASPECT_STRETCH:
            outRect[0] = 0.0f; outRect[1] = 0.0f; outRect[2] = 1.0f; outRect[3] = 1.0f;
            return;
        case NEO_PS1_ASPECT_AUTO_4_3:
        default:
            if (cfg.widescreen_hack) {
                targetAspect = 16.0f / 9.0f;
            }
            break;
    }

    const float screenAspect = float(drawW) / std::max(float(drawH), 1.0f);
    if (cfg.aspect_mode == NEO_PS1_ASPECT_INTEGER && drawW >= 320 && drawH >= 240) {
        uint32_t mult = std::max(1u, std::min(drawW / 320u, drawH / 240u));
        float w = float(320u * mult) / float(drawW);
        float h = float(240u * mult) / float(drawH);
        outRect[0] = (1.0f - w) * 0.5f;
        outRect[1] = (1.0f - h) * 0.5f;
        outRect[2] = w;
        outRect[3] = h;
        return;
    }

    if (screenAspect > targetAspect) {
        float w = targetAspect / screenAspect;
        outRect[0] = (1.0f - w) * 0.5f;
        outRect[1] = 0.0f;
        outRect[2] = w;
        outRect[3] = 1.0f;
    } else {
        float h = screenAspect / targetAspect;
        outRect[0] = 0.0f;
        outRect[1] = (1.0f - h) * 0.5f;
        outRect[2] = 1.0f;
        outRect[3] = h;
    }
}

bool MetalPresenter::GetTargetViewportSize(float contentAspect, uint32_t& outW, uint32_t& outH) const {
    CAMetalLayer* mainL = nil;
    CAMetalLayer* extL = nil;
    uint32_t sw = 1, sh = 1;
    NeoBeetleMetalGraphicsConfig cfgSnap{};
    {
        std::lock_guard<std::mutex> lk(layerMutex_);
        mainL = mainLayer_;
        extL = externalLayer_;
        sw = surfaceW_;
        sh = surfaceH_;
        cfgSnap = pendingCfg_;
    }
    if (!mainL) return false;
    const CGSize ds = mainL.drawableSize;
    const uint32_t drawW = std::max(1u, static_cast<uint32_t>(ds.width > 0 ? ds.width : sw));
    const uint32_t drawH = std::max(1u, static_cast<uint32_t>(ds.height > 0 ? ds.height : sh));
    float vp[4] = { 0.0f, 0.0f, 1.0f, 1.0f };
    ComputeViewportRect(drawW, drawH, contentAspect, cfgSnap, vp);
    uint32_t targetW = std::clamp(
        static_cast<uint32_t>(std::lround(double(drawW) * double(vp[2]))), 1u, 3840u);
    uint32_t targetH = std::clamp(
        static_cast<uint32_t>(std::lround(double(drawH) * double(vp[3]))), 1u, 2160u);
    if (extL) {
        const CGSize eds = extL.drawableSize;
        if (eds.width > 0 && eds.height > 0) {
            const uint32_t edw = std::max(1u, static_cast<uint32_t>(eds.width));
            const uint32_t edh = std::max(1u, static_cast<uint32_t>(eds.height));
            float extVp[4] = { 0.0f, 0.0f, 1.0f, 1.0f };
            ComputeViewportRect(edw, edh, contentAspect, cfgSnap, extVp);
            targetW = std::max(targetW, std::clamp(
                static_cast<uint32_t>(std::lround(double(edw) * double(extVp[2]))), 1u, 3840u));
            targetH = std::max(targetH, std::clamp(
                static_cast<uint32_t>(std::lround(double(edh) * double(extVp[3]))), 1u, 2160u));
        }
    }
    outW = targetW;
    outH = targetH;
    return true;
}

static inline bool IsNeutralPresentConfig(const NeoBeetleMetalGraphicsConfig& cfg) {
    const bool hasBloom = (cfg.bloom_intensity > 0.001f);
    const bool hasGrading =
        (cfg.hdr_enabled != 0) ||
        (std::fabs(cfg.exposure) > 0.001f) ||
        (std::fabs(cfg.brightness) > 0.001f) ||
        (std::fabs(cfg.contrast - 1.0f) > 0.001f) ||
        (std::fabs(cfg.gamma - 1.0f) > 0.002f) ||
        (std::fabs(cfg.saturation - 1.0f) > 0.001f) ||
        (std::fabs(cfg.vibrance) > 0.001f) ||
        (std::fabs(cfg.color_temperature) > 0.001f) ||
        (std::fabs(cfg.shadow_lift) > 0.001f) ||
        (std::fabs(cfg.highlight_rolloff) > 0.001f) ||
        (std::fabs(cfg.vignette_intensity) > 0.001f);
    const bool hasPresentUnsharp =
        (cfg.sharpness > 0.01f && cfg.post_filter == NEO_PS1_POST_NONE);
    return (!hasBloom && !hasGrading && !hasPresentUnsharp);
}

static void EncodeFullscreenPass(MetalRuntime* rt,
                                 id<MTLRenderPipelineState> pso,
                                 id<MTLTexture> dst,
                                 id<MTLTexture> t0,
                                 id<MTLTexture> t1,
                                 id<MTLTexture> t2,
                                 const PSXPostUniforms& u) {
    if (!rt || !pso || !dst) return;
    rt->EncodeFullscreenPass(pso, dst, MTLLoadActionDontCare, MTLClearColorMake(0, 0, 0, 1),
                             t0, t1, t2, &u, sizeof(u), false,
                             MTLPrimitiveTypeTriangle, 3u, false);
}

void MetalPresenter::ClearPendingQuadFi() {
    fiPendingSecondHalf_ = false;
    fiPendingCurTex_ = nil;
    fiPendingBloomTex_ = nil;
    fiPendingAuxTex_ = nil;
    fiPendingUsedIntermediate_ = false;
    fiPendingConfigGen_ = 0;
    fiPendingDrawW_ = 0;
    fiPendingDrawH_ = 0;
}

bool MetalPresenter::HasPendingFiBuild() {
    std::lock_guard<std::mutex> blk(fiBuildMutex_);
    return pendingFiBuild_.inFlight || pendingFiBuild_.done;
}

void MetalPresenter::ReleaseFrameInterpolator() {
    fiBuildGen_.fetch_add(1u, std::memory_order_acq_rel);
    {
        std::lock_guard<std::mutex> blk(fiBuildMutex_);
        pendingFiBuild_ = PendingFiBuild{};
    }
    fiBuildFailed_ = false;
    fiFailedW_ = fiFailedH_ = 0;
    fiFailedFmt_ = MTLPixelFormatInvalid;
    fiFailedMetal4_ = false;
    PauseAsyncPacerAndDrain();
    ClearPendingQuadFi();
    {
        std::lock_guard<std::mutex> slk(asyncSnapMutex_);
        for (uint32_t i = 0; i < kFiSnapCount; ++i) {
            asyncSnaps_[i] = AsyncFiSnapshot{};
            fiSnapConsumedVal_[i].store(0u, std::memory_order_relaxed);
            asyncSlotLiveSeq_[i].store(0u, std::memory_order_release);
        }
        asyncLatestSeq_.store(0u, std::memory_order_release);
    }
    {
        std::lock_guard<std::mutex> capLk(captureMutex_);
        for (uint32_t i = 0; i < kFiSnapCount; ++i) {
            if (lastPresentedTex_ == fiCurrTex_[i]) {
                lastPresentedTex_ = nil;
            }
        }
    }
    if (rt_) {
        for (uint32_t i = 0; i < kFiHalfCount; ++i) {
            if (fiHalfColor_[i]) rt_->RetireAllocation(fiHalfColor_[i]);
        }
        for (int i = 0; i < 2; ++i) {
            if (fiLuma4_[i])  rt_->RetireAllocation(fiLuma4_[i]);
            if (fiLuma16_[i]) rt_->RetireAllocation(fiLuma16_[i]);
        }
        for (uint32_t i = 0; i < kFiSnapCount; ++i) {
            if (fiCurrTex_[i])     rt_->RetireAllocation(fiCurrTex_[i]);
            if (fiBloomTex_[i])    rt_->RetireAllocation(fiBloomTex_[i]);
            if (fiMotionTex_[i])   rt_->RetireAllocation(fiMotionTex_[i]);
            if (fiConfTex_[i])     rt_->RetireAllocation(fiConfTex_[i]);
            if (fiMidTex_[i])      rt_->RetireAllocation(fiMidTex_[i]);
            if (fiSceneCutBuf_[i]) rt_->RetireAllocation(fiSceneCutBuf_[i]);
        }
        if (fiDepthTex_)      rt_->RetireAllocation(fiDepthTex_);
        if (fiCoarseMvBuf_)   rt_->RetireAllocation(fiCoarseMvBuf_);
        if (fiFineMvBuf_)     rt_->RetireAllocation(fiFineMvBuf_);
        if (fiBwdMvBuf_)      rt_->RetireAllocation(fiBwdMvBuf_);
        if (fiFine4MvBuf_)    rt_->RetireAllocation(fiFine4MvBuf_);
        if (fiCutCounterBuf_) rt_->RetireAllocation(fiCutCounterBuf_);
    }
    for (uint32_t i = 0; i < kFiHalfCount; ++i) {
        fiHalfColor_[i] = nil;
    }
    for (int i = 0; i < 2; ++i) {
        fiLuma4_[i] = nil;
        fiLuma16_[i] = nil;
    }
    for (uint32_t i = 0; i < kFiSnapCount; ++i) {
        fiCurrTex_[i] = nil;
        fiBloomTex_[i] = nil;
        fiMotionTex_[i] = nil;
        fiConfTex_[i] = nil;
        fiMidTex_[i] = nil;
        fiSceneCutBuf_[i] = nil;
    }
    fiDepthTex_ = nil;
    fiCoarseMvBuf_ = nil;
    fiFineMvBuf_ = nil;
    fiBwdMvBuf_ = nil;
    fiFine4MvBuf_ = nil;
    fiCutCounterBuf_ = nil;
    mfxInterpolator_ = nil;
    vtProcessor_ = nil;
    fiFence_ = nil;
    fiW_ = fiH_ = 0;
    fiMvW_ = fiMvH_ = fiInterpW_ = fiInterpH_ = 0;
    fiL16W_ = fiL16H_ = 0;
    fiCoarseBx_ = fiCoarseBy_ = fiFineBx_ = fiFineBy_ = 0;
    fiFine4Bx_ = fiFine4By_ = 0;
    fiFmt_ = MTLPixelFormatInvalid;
    fiWasMetal4_ = false;
    fiDepthCleared_ = false;
    fiLumaSlot_ = 0;
    fiHalfCursor_ = 0;
    fiLastPrevHalfIdx_ = 0;
    fiLastCurrHalfIdx_ = 0;
    fiSnapCursor_ = 0;
    fiLastPublishedSnapIdx_ = 0;
    fiHasPublishedCurr_ = false;
    fiLastSyncSnapIdx_ = 0;
    fiHasPrev_ = false;
    fiResetNext_ = true;
    fiDupsSinceUnique_ = 0;
    fiGpuLoadEma_ = 0.0;
    fiNextDrawEmaMs_ = 0.0;
    fiSlotWaitEmaMs_ = 0.0;
    std::strncpy(fiLastUniqueStatus_, "off", sizeof(fiLastUniqueStatus_) - 1);
    fiLastUniqueStatus_[sizeof(fiLastUniqueStatus_) - 1] = '\0';
    fiOverBudgetStreak_ = 0;
    fiBudgetCooldown_ = 0;
    fiBudgetBackoff_ = 0;
    fiHealthyStreak_ = 0;
    fiBudgetBypassed_ = false;
    fiRateSteppedTo60_ = false;
    fiRateOverStreak_ = 0;
    fiRateStepCooldown_ = 0;
    fiRateStepBackoff_ = 0;
    fiRateHealthyStreak_ = 0;
    fiRateGraceFrames_ = 0;
    fiResumeGraceFrames_ = 0;
    fiPendingResumeGrace_.store(false, std::memory_order_relaxed);
    if (cfg_.frame_interp_mode == NEO_PS1_FI_OFF) {
        StopAsyncPacer();
    }
}

bool MetalPresenter::EnsureFrameInterpolator(uint32_t w, uint32_t h, MTLPixelFormat fmt) {
    if (!rt_ || !device_ || w < 64u || h < 64u) return false;
    if (fmt != MTLPixelFormatRGBA8Unorm && fmt != MTLPixelFormatBGRA8Unorm) return false;
    const bool curM4 = rt_->IsMetal4Active();
    if (mfxInterpolator_ && fiWasMetal4_ == curM4 &&
        fiW_ == w && fiH_ == h && fiFmt_ == fmt) {
        return true;
    }

    if (fiBuildFailed_ && fiFailedMetal4_ == curM4 &&
        fiFailedW_ == w && fiFailedH_ == h && fiFailedFmt_ == fmt) {
        return false;
    }

    const uint32_t mvW = std::max<uint32_t>(w / 4u, 16u);
    const uint32_t mvH = std::max<uint32_t>(h / 4u, 16u);
    const uint32_t interpW = mvW * 2u;
    const uint32_t interpH = mvH * 2u;
    const uint32_t l16W = std::max<uint32_t>(mvW / 4u, 8u);
    const uint32_t l16H = std::max<uint32_t>(mvH / 4u, 8u);

    PendingFiBuild adopted{};
    bool haveAdopted = false;
    bool needLaunch = false;
    {
        std::lock_guard<std::mutex> blk(fiBuildMutex_);
        const bool keyMatches = (pendingFiBuild_.w == w && pendingFiBuild_.h == h &&
                                 pendingFiBuild_.fmt == fmt && pendingFiBuild_.useMetal4 == curM4);
        if (keyMatches && pendingFiBuild_.inFlight && !pendingFiBuild_.done) {
            return false;
        }
        if (keyMatches && pendingFiBuild_.done) {
            adopted = std::move(pendingFiBuild_);
            pendingFiBuild_ = PendingFiBuild{};
            haveAdopted = true;
        } else {
            needLaunch = true;
        }
    }

    if (needLaunch) {
        if (mfxInterpolator_ || fiMidTex_[0] || asyncPacerObj_) {
            ReleaseFrameInterpolator();
        }
        if (!fiBuildQueue_ || shuttingDown_.load(std::memory_order_acquire)) {
            return false;
        }
        const uint64_t launchGen = fiBuildGen_.fetch_add(1u, std::memory_order_acq_rel) + 1u;
        fiBuildFailed_ = false;
        {
            std::lock_guard<std::mutex> blk(fiBuildMutex_);
            pendingFiBuild_ = PendingFiBuild{};
            pendingFiBuild_.gen = launchGen;
            pendingFiBuild_.w = w;
            pendingFiBuild_.h = h;
            pendingFiBuild_.fmt = fmt;
            pendingFiBuild_.useMetal4 = curM4;
            pendingFiBuild_.inFlight = true;
        }
        const bool needPsos = (!fiLumaPso_ || !fiCoarsePso_ || !fiFinePso_ || !fiRefine4Pso_ || !fiUpsamplePso_ || !fiDepthPso_);
        id<MTLDevice> dev = device_;
        id<MTLLibrary> lib = library_;
        dispatch_async(fiBuildQueue_, ^{
            @autoreleasepool {
                if (shuttingDown_.load(std::memory_order_acquire) ||
                    fiBuildGen_.load(std::memory_order_acquire) != launchGen) {
                    return;
                }
                id<MTLComputePipelineState> lumaPso = nil;
                id<MTLComputePipelineState> coarsePso = nil;
                id<MTLComputePipelineState> finePso = nil;
                id<MTLComputePipelineState> refine4Pso = nil;
                id<MTLComputePipelineState> upsamplePso = nil;
                id<MTLComputePipelineState> depthPso = nil;
                bool psosOk = true;
                if (needPsos) {
                    auto buildComp = [&](NSString* fnName) -> id<MTLComputePipelineState> {
                        id<MTLFunction> fn = [lib newFunctionWithName:fnName];
                        if (!fn) return nil;
                        NSError* err = nil;
                        return [dev newComputePipelineStateWithFunction:fn error:&err];
                    };
                    lumaPso     = buildComp(@"psx_fi_luma_pyramid_comp");
                    coarsePso   = buildComp(@"psx_fi_block_match_coarse_comp");
                    finePso     = buildComp(@"psx_fi_block_match_fine_comp");
                    refine4Pso  = buildComp(@"psx_fi_refine_4x4_comp");
                    upsamplePso = buildComp(@"psx_fi_upsample_mv_comp");
                    depthPso    = buildComp(@"psx_fi_depth_downsample_comp");
                    psosOk = (lumaPso && coarsePso && finePso && refine4Pso && upsamplePso && depthPso);
                }
                if (shuttingDown_.load(std::memory_order_acquire) ||
                    fiBuildGen_.load(std::memory_order_acquire) != launchGen) {
                    return;
                }
                MTLTextureUsage colorU = MTLTextureUsageShaderRead;
                MTLTextureUsage outU = MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
                MTLTextureUsage depthU = MTLTextureUsageShaderRead;
                MTLTextureUsage motionU = MTLTextureUsageShaderRead;
                id<MTLFence> fence = nil;
                id fiObj = nil;
                if (psosOk) {
                    fiObj = MetalRuntime::BuildMetalFXFrameInterpolatorStandalone(
                        dev, curM4, mvW, mvH, interpW, interpH, fmt,
                        colorU, outU, depthU, motionU, fence);
                }
                std::lock_guard<std::mutex> blk(fiBuildMutex_);
                if (shuttingDown_.load(std::memory_order_acquire) ||
                    fiBuildGen_.load(std::memory_order_acquire) != launchGen ||
                    pendingFiBuild_.gen != launchGen) {
                    return;
                }
                pendingFiBuild_.lumaPso = lumaPso;
                pendingFiBuild_.coarsePso = coarsePso;
                pendingFiBuild_.finePso = finePso;
                pendingFiBuild_.refine4Pso = refine4Pso;
                pendingFiBuild_.upsamplePso = upsamplePso;
                pendingFiBuild_.depthPso = depthPso;
                pendingFiBuild_.mfxInterpolator = fiObj;
                pendingFiBuild_.fiFence = fence;
                pendingFiBuild_.colorUsage = colorU;
                pendingFiBuild_.outputUsage = outU;
                pendingFiBuild_.depthUsage = depthU;
                pendingFiBuild_.motionUsage = motionU;
                pendingFiBuild_.ok = (psosOk && fiObj != nil);
                pendingFiBuild_.inFlight = false;
                pendingFiBuild_.done = true;
            }
        });
        return false;
    }

    if (!haveAdopted) {
        return false;
    }
    if (adopted.lumaPso)     fiLumaPso_     = adopted.lumaPso;
    if (adopted.coarsePso)   fiCoarsePso_   = adopted.coarsePso;
    if (adopted.finePso)     fiFinePso_     = adopted.finePso;
    if (adopted.refine4Pso)  fiRefine4Pso_  = adopted.refine4Pso;
    if (adopted.upsamplePso) fiUpsamplePso_ = adopted.upsamplePso;
    if (adopted.depthPso)    fiDepthPso_    = adopted.depthPso;
    if (!adopted.ok || !adopted.mfxInterpolator ||
        !fiLumaPso_ || !fiCoarsePso_ || !fiFinePso_ || !fiRefine4Pso_ || !fiUpsamplePso_ || !fiDepthPso_) {
        fiBuildFailed_ = true;
        fiFailedW_ = w;
        fiFailedH_ = h;
        fiFailedFmt_ = fmt;
        fiFailedMetal4_ = curM4;
        return false;
    }

    ReleaseFrameInterpolator();

    const MTLTextureUsage colorU = adopted.colorUsage;
    const MTLTextureUsage outU = adopted.outputUsage;
    const MTLTextureUsage depthU = adopted.depthUsage;
    const MTLTextureUsage motionU = adopted.motionUsage;
    id fiObj = adopted.mfxInterpolator;
    id<MTLFence> fence = adopted.fiFence;

    // Keep fiCurrTex_ strictly RenderTarget|ShaderRead (never ShaderWrite) so Apple Silicon
    // retains Lossless Color Compression (LCC) and toggling MetalFX Spatial on 320x240 boot
    // frames never reallocates or recompiles the Frame Interpolator.
    const MTLTextureUsage currUsage      = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    const MTLTextureUsage halfColorUsage = colorU | MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
    const MTLTextureUsage midUsage       = outU | MTLTextureUsageShaderRead;
    const MTLTextureUsage depthUsage     = depthU | MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite;
    const MTLTextureUsage motionUsage    = motionU | MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
    const MTLTextureUsage lumaUsage      = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;

    bool allocOk = true;
    for (uint32_t i = 0; i < kFiHalfCount; ++i) {
        fiHalfColor_[i] = CreateTargetTex(rt_, device_, interpW, interpH, fmt, halfColorUsage);
        if (!fiHalfColor_[i]) allocOk = false;
    }
    for (int i = 0; i < 2; ++i) {
        fiLuma4_[i]  = CreateTargetTex(rt_, device_, mvW, mvH, MTLPixelFormatRGBA8Unorm, lumaUsage);
        fiLuma16_[i] = CreateTargetTex(rt_, device_, l16W, l16H, MTLPixelFormatRGBA8Unorm, lumaUsage);
        if (!fiLuma4_[i] || !fiLuma16_[i]) allocOk = false;
    }
    for (uint32_t i = 0; i < kFiSnapCount; ++i) {
        fiCurrTex_[i]     = CreateTargetTex(rt_, device_, w, h, fmt, currUsage);
        fiMotionTex_[i]   = CreateTargetTex(rt_, device_, mvW, mvH, MTLPixelFormatRG16Float, motionUsage);
        fiConfTex_[i]     = CreateTargetTex(rt_, device_, mvW, mvH, MTLPixelFormatRG8Unorm, lumaUsage);
        fiMidTex_[i]      = CreateTargetTex(rt_, device_, interpW, interpH, fmt, midUsage);
        fiSceneCutBuf_[i] = [device_ newBufferWithLength:16 options:MTLResourceStorageModePrivate];
        if (fiSceneCutBuf_[i]) rt_->TrackAllocation(fiSceneCutBuf_[i]);
        fiSnapConsumedVal_[i].store(0u, std::memory_order_relaxed);
        asyncSlotLiveSeq_[i].store(0u, std::memory_order_relaxed);
        if (!fiCurrTex_[i] || !fiMotionTex_[i] || !fiConfTex_[i] || !fiMidTex_[i] || !fiSceneCutBuf_[i]) {
            allocOk = false;
        }
    }
    fiDepthTex_ = CreateTargetTex(rt_, device_, mvW, mvH, MTLPixelFormatR32Float, depthUsage);

    const uint32_t coarseBx = (l16W + 7u) / 8u;
    const uint32_t coarseBy = (l16H + 7u) / 8u;
    const uint32_t fineBx   = (mvW + 7u) / 8u;
    const uint32_t fineBy   = (mvH + 7u) / 8u;
    const uint32_t fine4Bx  = (mvW + 3u) / 4u;
    const uint32_t fine4By  = (mvH + 3u) / 4u;

    fiCoarseMvBuf_   = [device_ newBufferWithLength:std::max<size_t>(size_t(coarseBx) * coarseBy * 8u, 16u)
                                            options:MTLResourceStorageModePrivate];
    fiFineMvBuf_     = [device_ newBufferWithLength:std::max<size_t>(size_t(fineBx) * fineBy * 8u, 16u)
                                            options:MTLResourceStorageModePrivate];
    fiBwdMvBuf_      = [device_ newBufferWithLength:std::max<size_t>(size_t(fineBx) * fineBy * 8u, 16u)
                                            options:MTLResourceStorageModePrivate];
    fiFine4MvBuf_    = [device_ newBufferWithLength:std::max<size_t>(size_t(fine4Bx) * fine4By * 8u, 16u)
                                            options:MTLResourceStorageModePrivate];
    fiCutCounterBuf_ = [device_ newBufferWithLength:16 options:MTLResourceStorageModePrivate];
    if (fiCoarseMvBuf_)   rt_->TrackAllocation(fiCoarseMvBuf_);
    if (fiFineMvBuf_)     rt_->TrackAllocation(fiFineMvBuf_);
    if (fiBwdMvBuf_)      rt_->TrackAllocation(fiBwdMvBuf_);
    if (fiFine4MvBuf_)    rt_->TrackAllocation(fiFine4MvBuf_);
    if (fiCutCounterBuf_) rt_->TrackAllocation(fiCutCounterBuf_);

    if (!allocOk || !fiDepthTex_ || !fiCoarseMvBuf_ || !fiFineMvBuf_ || !fiBwdMvBuf_ ||
        !fiFine4MvBuf_ || !fiCutCounterBuf_) {
        ReleaseFrameInterpolator();
        return false;
    }

    mfxInterpolator_ = fiObj;
    fiFence_ = fence;
    fiW_ = w;
    fiH_ = h;
    fiMvW_ = mvW;
    fiMvH_ = mvH;
    fiInterpW_ = interpW;
    fiInterpH_ = interpH;
    fiL16W_ = l16W;
    fiL16H_ = l16H;
    fiCoarseBx_ = coarseBx;
    fiCoarseBy_ = coarseBy;
    fiFineBx_ = fineBx;
    fiFineBy_ = fineBy;
    fiFine4Bx_ = fine4Bx;
    fiFine4By_ = fine4By;
    fiFmt_ = fmt;
    fiWasMetal4_ = curM4;
    fiDepthCleared_ = false;
    fiLumaSlot_ = 0;
    fiHalfCursor_ = 0;
    fiLastPrevHalfIdx_ = 0;
    fiLastCurrHalfIdx_ = 0;
    fiSnapCursor_ = 0;
    fiLastPublishedSnapIdx_ = 0;
    fiHasPublishedCurr_ = false;
    fiLastSyncSnapIdx_ = 0;
    fiHasPrev_ = false;
    fiResetNext_ = true;
    return true;
}

bool MetalPresenter::EvaluateFiPreGuards(const PresentFrameInput& input,
                                         bool hasExternalDisplay,
                                         uint32_t dupsBeforeUnique,
                                         PresentStats& stats,
                                         double& outFiDtSec,
                                         uint32_t& outFrameStep) {
    stats.fiActive = false;
    stats.interpolatedCount = 0u;
    outFiDtSec = 0.0;
    outFrameStep = 1u;

    if (cfg_.frame_interp_mode == NEO_PS1_FI_OFF) {
        if (mfxInterpolator_ || fiMidTex_[0] || asyncPacerObj_ || HasPendingFiBuild()) {
            ReleaseFrameInterpolator();
        }
        std::strncpy(stats.fiStatus, "off", sizeof(stats.fiStatus) - 1);
        return false;
    }
    if (!fiProbed_) {
        fiProbed_ = true;
        fiMetalFXAvailable_ = (NSClassFromString(@"MTLFXFrameInterpolatorDescriptor") != nil);
        fiVideoToolboxAvailable_ = (NSClassFromString(@"VTLowLatencyFrameInterpolationConfiguration") != nil &&
                                    NSClassFromString(@"VTFrameProcessor") != nil);
    }
    if (!fiMetalFXAvailable_) {
        std::strncpy(stats.fiStatus, "unavailable:requires_ios26_metalfx_fi", sizeof(stats.fiStatus) - 1);
        return false;
    }

    // Strict runtime safety guards: never corrupt image, never critically overheat, never stall!
    // Nominal/Fair/Serious stay active as long as real emulation speed & swapchain hold;
    // any thermal GPU throttling is caught dynamically by backpressure below.
    NSProcessInfo* procInfo = [NSProcessInfo processInfo];
    if (procInfo.thermalState >= NSProcessInfoThermalStateCritical) {
        fiHasPrev_ = false;
        fiHasPublishedCurr_ = false;
        fiResetNext_ = true;
        std::strncpy(stats.fiStatus, "bypass:thermal", sizeof(stats.fiStatus) - 1);
        return false;
    }
    if (procInfo.lowPowerModeEnabled) {
        fiHasPrev_ = false;
        fiHasPublishedCurr_ = false;
        fiResetNext_ = true;
        std::strncpy(stats.fiStatus, "bypass:low_power", sizeof(stats.fiStatus) - 1);
        return false;
    }
    if (hasExternalDisplay) {
        fiHasPrev_ = false;
        fiHasPublishedCurr_ = false;
        fiResetNext_ = true;
        std::strncpy(stats.fiStatus, "bypass:airplay", sizeof(stats.fiStatus) - 1);
        return false;
    }
    if (cfg_.frame_interp_target_hz >= 100 && maxDisplayHz_.load(std::memory_order_relaxed) < 100u) {
        fiHasPrev_ = false;
        fiHasPublishedCurr_ = false;
        fiResetNext_ = true;
        std::strncpy(stats.fiStatus, "bypass:low_refresh", sizeof(stats.fiStatus) - 1);
        return false;
    }
    if (input.isDuplicateFrame) {
        if (fiDupsSinceUnique_ < 10u && fiLastUniqueStatus_[0] != '\0') {
            std::strncpy(stats.fiStatus, fiLastUniqueStatus_, sizeof(stats.fiStatus) - 1);
            stats.fiActive = (std::strncmp(fiLastUniqueStatus_, "active:", 7) == 0);
        } else {
            std::strncpy(stats.fiStatus, "bypass:duplicate", sizeof(stats.fiStatus) - 1);
        }
        return false;
    }
    if (input.is24bppFmv) {
        fiHasPrev_ = false;
        fiHasPublishedCurr_ = false;
        fiResetNext_ = true;
        std::strncpy(stats.fiStatus, "bypass:fmv24bpp", sizeof(stats.fiStatus) - 1);
        return false;
    }
    if (cfg_.hdr_enabled != 0) {
        fiHasPrev_ = false;
        fiHasPublishedCurr_ = false;
        fiResetNext_ = true;
        std::strncpy(stats.fiStatus, "bypass:hdr_format", sizeof(stats.fiStatus) - 1);
        return false;
    }

    // 60 Hz target only doubles true 25/30 FPS games (which emit duplicate frame slots
    // between unique frames inside the 50/60 Hz PS1 container). Never trigger on consecutive
    // unique 50/60 Hz frames — using wall-clock measuredDt would cause a 20 FPS death spiral!
    if (cfg_.frame_interp_target_hz < 100 && dupsBeforeUnique == 0u) {
        fiHasPrev_ = false;
        fiHasPublishedCurr_ = false;
        fiResetNext_ = true;
        std::strncpy(stats.fiStatus, "bypass:native_at_60hz", sizeof(stats.fiStatus) - 1);
        return false;
    }

    // Resuming from a static screen / pause (>100-120 ms without a unique frame) or explicit pause:
    // reset temporal history and grant a short grace window so transient menu-close/savestate
    // slot waits never step 120 Hz down to 60hz_adapt before steady gameplay starts.
    if (dupsBeforeUnique >= 6u || fiPendingResumeGrace_.exchange(false, std::memory_order_acq_rel)) {
        fiHasPrev_ = false;
        fiHasPublishedCurr_ = false;
        fiResetNext_ = true;
        fiSlotWaitEmaMs_ = 0.0;
        fiRateOverStreak_ = 0u;
        fiOverBudgetStreak_ = 0u;
        fiResumeGraceFrames_ = 12u;
    }
    const bool inResumeGrace = (fiResumeGraceFrames_ > 0u);
    if (fiResumeGraceFrames_ > 0u) {
        fiResumeGraceFrames_--;
    }

    // Anchor optical-flow deltaTime & pacing to the true unique-frame cadence (1x for 50/60 FPS,
    // 2x for 25/30 FPS, 3x for 16/20 FPS) at BOTH 60 Hz and 120 Hz, while keeping GPU budget
    // normalized by cycle duration and guarded against CAMetalLayer drawable starvation.
    const uint32_t frameStep = (dupsBeforeUnique >= 1u && dupsBeforeUnique < 6u)
        ? std::min(dupsBeforeUnique + 1u, 3u)
        : 1u;
    const double nomDt = input.isPal ? (1.0 / 49.76) : (1.0 / 59.826);
    const double fiDt = nomDt * double(frameStep);
    const double nomPeriodMs = nomDt * 1000.0;
    const double ndWarnMs  = nomPeriodMs * 0.45;
    const double ndEnterMs = nomPeriodMs * 0.78;
    const double ndExitMs  = nomPeriodMs * 0.40;

    // Apple Silicon AGX DVFS scales GPU clocks down under sustained power-cap saturation
    // even while thermalState == Nominal. On the async Metal 4 CADisplayLink pacer, monitor
    // real presentQ4_ GPU duration, nextDrawable stalls, and in-flight backpressure in addition
    // to offscreen ring waits. For 25/30 FPS games targeting 120 Hz, smoothly step down to
    // 2x ProMotion pacing (midPso + nativePso on the 120 Hz grid, zero quarterPso warps)
    // BEFORE ever tripping a hard bypass:gpu_budget cliff back to native 25/30 FPS.
    const bool asyncCapable = (rt_ != nullptr) && rt_->IsAsyncPresentReady() && !hasExternalDisplay;
    const double asyncPresGpuMs = asyncCapable ? rt_->GetAsyncPresentGpuEmaMs() : 0.0;
    const double asyncPresNdMs  = asyncCapable
        ? (double(asyncPresNdEmaUs_.load(std::memory_order_relaxed)) * 1e-3)
        : 0.0;
    const uint32_t asyncBpTicks = asyncCapable
        ? asyncPresBackpressureDelta_.exchange(0u, std::memory_order_relaxed)
        : 0u;
    const bool canStepHalfRate = asyncCapable &&
                                 (cfg_.frame_interp_target_hz >= 100) &&
                                 (maxDisplayHz_.load(std::memory_order_relaxed) >= 100u) &&
                                 (frameStep >= 2u);
    if (!canStepHalfRate) {
        fiRateSteppedTo60_ = false;
        fiRateOverStreak_ = 0u;
        fiRateStepCooldown_ = 0u;
        fiRateHealthyStreak_ = 0u;
        fiRateGraceFrames_ = 0u;
    }

    if (!fiBudgetBypassed_ && canStepHalfRate) {
        if (!fiRateSteppedTo60_) {
            // Only step 120 Hz down to 2x ProMotion pacing on real async queue saturation or
            // drawable/slot stalls — never punish smooth 110-120 FPS (slot=0, nd<1 ms) during
            // normal Apple Silicon AGX DVFS or transient 2-tick presentQ4_/q4_ overlap.
            const bool highHzPressure = !inResumeGrace && (
                (asyncPresGpuMs > 11.0) ||
                (asyncPresNdMs > 3.5) ||
                (fiSlotWaitEmaMs_ > 2.0) ||
                (asyncBpTicks >= 4u) ||
                ((fiGpuLoadEma_ > 0.96) &&
                 (fiSlotWaitEmaMs_ > 0.5 || asyncPresNdMs > 2.0 || asyncBpTicks >= 3u)));
            const bool severe120Stall = !inResumeGrace && (
                (fiSlotWaitEmaMs_ > 5.0) ||
                (asyncPresGpuMs > 15.0) ||
                (asyncPresNdMs > 8.0));
            if (highHzPressure) {
                fiRateHealthyStreak_ = 0u;
                fiRateOverStreak_ += severe120Stall ? 5u : 1u;
                if (fiRateOverStreak_ >= 10u) {
                    fiRateSteppedTo60_ = true;
                    fiRateStepCooldown_ = 100u << std::min(fiRateStepBackoff_, 2u); // 4s, 8s, 16s @ 25 FPS
                    fiRateStepBackoff_ = std::min(fiRateStepBackoff_ + 1u, 2u);
                    fiRateOverStreak_ = 0u;
                    fiRateHealthyStreak_ = 0u;
                    fiRateGraceFrames_ = 40u; // ~1.6s grace for 120 Hz backlog & AGX power DVFS recovery
                    fiOverBudgetStreak_ = 0u;
                    asyncPresNdEmaUs_.store(0ull, std::memory_order_relaxed);
                }
            } else {
                fiRateOverStreak_ = 0u;
                if (fiRateStepBackoff_ > 0u &&
                    fiGpuLoadEma_ < 0.92 &&
                    fiSlotWaitEmaMs_ < 0.5 &&
                    asyncPresNdMs < 1.5) {
                    if (++fiRateHealthyStreak_ >= 250u) { // 10s clean @ 25 FPS
                        fiRateStepBackoff_ = 0u;
                        fiRateHealthyStreak_ = 0u;
                    }
                }
            }
        } else {
            if (fiRateGraceFrames_ > 0u) {
                fiRateGraceFrames_--;
            }
            // Apple Silicon AGX DVFS naturally downclocks under steady 25 FPS loads to ~88-92%
            // duty cycle (35.5-36.8 ms / 40.19 ms) with zero slot wait, nd < 0.1 ms, and bp = 0.
            const bool halfRateVeryLight =
                (fiGpuLoadEma_ < 0.93) &&
                (fiSlotWaitEmaMs_ < 0.5) &&
                (asyncPresNdMs < 1.5) &&
                (asyncBpTicks == 0u);
            if (fiRateStepCooldown_ > 0u) {
                if (halfRateVeryLight) {
                    fiRateStepCooldown_--;
                }
            } else if (halfRateVeryLight) {
                fiRateSteppedTo60_ = false;
                fiRateOverStreak_ = 0u;
                fiRateHealthyStreak_ = 0u;
                fiRateGraceFrames_ = 0u;
            }
        }
    }

    const bool inStepDownGrace = fiRateSteppedTo60_ && (fiRateGraceFrames_ > 0u) && (fiSlotWaitEmaMs_ <= 15.0);
    const bool allowHardBypassNow = (!canStepHalfRate || fiRateSteppedTo60_) && !inStepDownGrace && !inResumeGrace;
    const bool gpuSaturated = asyncCapable
        ? ((fiGpuLoadEma_ > 0.94) && (fiSlotWaitEmaMs_ > 1.5))
        : ((fiGpuLoadEma_ > 0.98) && (fiNextDrawEmaMs_ > ndWarnMs || fiSlotWaitEmaMs_ > 1.5));
    const bool severeStall  = asyncCapable
        ? (fiSlotWaitEmaMs_ > 5.0)
        : ((fiNextDrawEmaMs_ > ndEnterMs) || (fiSlotWaitEmaMs_ > 4.0));
    const bool overBudgetNow = allowHardBypassNow && (gpuSaturated || severeStall);
    const bool underBudgetNow = asyncCapable
        ? ((fiGpuLoadEma_ < 0.85) && (fiSlotWaitEmaMs_ < 1.0) && (asyncPresGpuMs < 9.0) && (asyncPresNdMs < 2.0))
        : ((fiGpuLoadEma_ < 0.95) && (fiNextDrawEmaMs_ < ndExitMs) && (fiSlotWaitEmaMs_ < 1.0));
    if (fiBudgetBypassed_) {
        if (fiBudgetCooldown_ > 0u) {
            fiBudgetCooldown_--;
        }
        if (fiBudgetCooldown_ == 0u && underBudgetNow) {
            fiBudgetBypassed_ = false;
            fiOverBudgetStreak_ = 0u;
            fiHealthyStreak_ = 0u;
            if (canStepHalfRate) {
                // Re-enter conservatively at 2x ProMotion pacing (4-8s) before testing 120 Hz again.
                fiRateSteppedTo60_ = true;
                fiRateStepCooldown_ = 100u << std::min(fiRateStepBackoff_, 1u);
                fiRateOverStreak_ = 0u;
                fiRateHealthyStreak_ = 0u;
                fiRateGraceFrames_ = 40u;
            }
        } else {
            fiHasPrev_ = false;
            fiHasPublishedCurr_ = false;
            fiResetNext_ = true;
            std::strncpy(stats.fiStatus, "bypass:gpu_budget", sizeof(stats.fiStatus) - 1);
            return false;
        }
    } else if (overBudgetNow) {
        fiHealthyStreak_ = 0u;
        if (++fiOverBudgetStreak_ >= 6u) {
            fiBudgetBypassed_ = true;
            fiBudgetCooldown_ = 50u << std::min(fiBudgetBackoff_, 3u); // 50, 100, 200, 400 unique frames (2-16s @ 25fps)
            fiBudgetBackoff_ = std::min(fiBudgetBackoff_ + 1u, 3u);
            fiOverBudgetStreak_ = 0u;
            fiHasPrev_ = false;
            fiHasPublishedCurr_ = false;
            fiResetNext_ = true;
            std::strncpy(stats.fiStatus, "bypass:gpu_budget", sizeof(stats.fiStatus) - 1);
            return false;
        }
    } else {
        fiOverBudgetStreak_ = 0u;
        if (underBudgetNow && !fiRateSteppedTo60_ && fiBudgetBackoff_ > 0u && fiGpuLoadEma_ < 0.78) {
            if (++fiHealthyStreak_ >= 300u) { // 12s sustained clean headroom before resetting backoff
                fiBudgetBackoff_ = 0u;
                fiHealthyStreak_ = 0u;
            }
        }
    }

    outFiDtSec = fiDt;
    outFrameStep = frameStep;
    return true;
}

void MetalPresenter::TryEmitInterpolatedFrame(id<MTLTexture> curTex,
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
                                              bool& outAsyncReady) {
    stats.fiActive = false;
    stats.interpolatedCount = 0u;
    outMinDurationSec = 0.0;
    outQuadFi = false;
    outAsyncReady = false;

    if (!curTex || snapIdx >= kFiSnapCount) {
        std::strncpy(stats.fiStatus, "warming_up", sizeof(stats.fiStatus) - 1);
        return;
    }
    if (curTex.pixelFormat != MTLPixelFormatRGBA8Unorm && curTex.pixelFormat != MTLPixelFormatBGRA8Unorm) {
        fiHasPrev_ = false;
        fiHasPublishedCurr_ = false;
        fiResetNext_ = true;
        std::strncpy(stats.fiStatus, "bypass:hdr_format", sizeof(stats.fiStatus) - 1);
        return;
    }

    if (!EnsureFrameInterpolator((uint32_t)curTex.width, (uint32_t)curTex.height,
                                 curTex.pixelFormat)) {
        const char* st = HasPendingFiBuild() ? "warming_up" : "unavailable:metalfx_fi_init";
        std::strncpy(stats.fiStatus, st, sizeof(stats.fiStatus) - 1);
        return;
    }

    ScopedGpuPass gpFi(rt_, GpuPassStage::FrameInterp);
    const bool useRealDepth = (srcDepthTex != nil && fiDepthPso_ != nil &&
                               depthSrcUv != nullptr && depthActiveSub != nullptr);
    if (!useRealDepth && !fiDepthCleared_) {
        rt_->EncodeClearTexture(fiDepthTex_, MTLClearColorMake(1.0, 0.0, 0.0, 0.0), false);
        fiDepthCleared_ = true;
    }

    const uint32_t currLuma = fiLumaSlot_;
    const uint32_t prevLuma = currLuma ^ 1u;

    if (!fiHasPrev_) {
        fiHalfCursor_ = 0u;
        fiSnapCursor_ = 0u;
        fiLastPublishedSnapIdx_ = 0u;
        fiHasPublishedCurr_ = false;
        const uint32_t currHalf = fiHalfCursor_;
        rt_->EncodeFiOpticalFlow(
            fiLumaPso_, fiCoarsePso_, fiFinePso_, fiRefine4Pso_, fiUpsamplePso_,
            curTex, fiHalfColor_[currHalf], fiLuma4_[currLuma], fiLuma16_[currLuma],
            nil, nil, nil, nil, nil, nil, nil, nil, nil, nil,
            fiMvW_, fiMvH_, fiL16W_, fiL16H_,
            fiCoarseBx_, fiCoarseBy_, fiFineBx_, fiFineBy_, fiFine4Bx_, fiFine4By_,
            false);
        fiHasPrev_ = true;
        fiResetNext_ = true;
        fiLumaSlot_ ^= 1u;
        fiHalfCursor_ = (currHalf + 1u) % kFiHalfCount;
        std::strncpy(stats.fiStatus, "warming_up", sizeof(stats.fiStatus) - 1);
        return;
    }

    const uint32_t currHalf = fiHalfCursor_;
    const uint32_t prevHalf = (fiHalfCursor_ + kFiHalfCount - 1u) % kFiHalfCount;
    if (useRealDepth) {
        fiDepthCleared_ = false;
    }

    rt_->EncodeFiOpticalFlow(
        fiLumaPso_, fiCoarsePso_, fiFinePso_, fiRefine4Pso_, fiUpsamplePso_,
        curTex, fiHalfColor_[currHalf], fiLuma4_[currLuma], fiLuma16_[currLuma],
        fiLuma4_[prevLuma], fiLuma16_[prevLuma], fiMotionTex_[snapIdx], fiConfTex_[snapIdx],
        fiCoarseMvBuf_, fiFineMvBuf_, fiBwdMvBuf_, fiFine4MvBuf_, fiCutCounterBuf_, fiSceneCutBuf_[snapIdx],
        fiMvW_, fiMvH_, fiL16W_, fiL16H_,
        fiCoarseBx_, fiCoarseBy_, fiFineBx_, fiFineBy_, fiFine4Bx_, fiFine4By_,
        true,
        useRealDepth ? fiDepthPso_ : nil,
        useRealDepth ? srcDepthTex : nil,
        useRealDepth ? fiDepthTex_ : nil,
        useRealDepth ? depthSrcUv : nullptr,
        useRealDepth ? depthActiveSub : nullptr);

    const float aspect = float(fiInterpW_) / std::max(float(fiInterpH_), 1.0f);
    const bool encoded = rt_->EncodeMetalFXFrameInterpolate(
        mfxInterpolator_,
        fiHalfColor_[currHalf], fiHalfColor_[prevHalf],
        fiDepthTex_, fiMotionTex_[snapIdx], fiMidTex_[snapIdx],
        float(fiDtSec), aspect, fiResetNext_);
    fiLastPrevHalfIdx_ = prevHalf;
    fiLastCurrHalfIdx_ = currHalf;
    fiLastSyncSnapIdx_ = snapIdx;
    fiResetNext_ = false;
    fiLumaSlot_ ^= 1u;
    fiHalfCursor_ = (currHalf + 1u) % kFiHalfCount;

    if (!encoded) {
        std::strncpy(stats.fiStatus, "bypass:encode_failed", sizeof(stats.fiStatus) - 1);
        return;
    }

    if (asyncPacerMode) {
        const bool highHz = (cfg_.frame_interp_target_hz >= 100) &&
                            (maxDisplayHz_.load(std::memory_order_relaxed) >= 100u);
        outAsyncReady = true;
        stats.fiActive = true;
        const char* asyncStatus = "active:metalfx_ios26_60hz";
        if (highHz) {
            asyncStatus = fiRateSteppedTo60_
                ? "active:metalfx_ios26_60hz_adapt"
                : "active:metalfx_ios26_120hz";
        }
        std::strncpy(stats.fiStatus, asyncStatus, sizeof(stats.fiStatus) - 1);
        return;
    }

    // Synchronous fallback pacing (used only when Metal 4 async present queue is unavailable)
    if (cfg_.frame_interp_target_hz >= 100) {
        if (frameStep >= 2u && maxDisplayHz_.load(std::memory_order_relaxed) >= 100u) {
            outQuadFi = true;
            outMinDurationSec = 0.005;
            stats.fiActive = true;
            stats.interpolatedCount = 2u;
            std::strncpy(stats.fiStatus, "active:metalfx_ios26_4x", sizeof(stats.fiStatus) - 1);
            return;
        }
        if (frameStep >= 3u) {
            outMinDurationSec = 0.020;
        } else if (frameStep == 2u) {
            outMinDurationSec = isPal ? 0.014 : 0.012;
        } else {
            outMinDurationSec = 0.005;
        }
    } else {
        outMinDurationSec = 0.010;
    }
    stats.fiActive = true;
    stats.interpolatedCount = 1u;
    std::strncpy(stats.fiStatus, "active:metalfx_ios26", sizeof(stats.fiStatus) - 1);
}

void MetalPresenter::OnAsyncDisplayTick(double observedDisplayHz) {
    if (!rt_ || !asyncPacerEnabled_.load(std::memory_order_acquire)) return;

    std::unique_lock<std::mutex> tickLk(asyncTickMutex_, std::try_to_lock);
    if (!tickLk.owns_lock()) return;
    if (!asyncPacerEnabled_.load(std::memory_order_acquire)) return;

    CAMetalLayer* mainL = nil;
    uint64_t curConfigGen = 0;
    {
        std::lock_guard<std::mutex> lk(layerMutex_);
        mainL = mainLayer_;
        curConfigGen = configGen_;
        if (externalLayer_ != nil) return;
    }
    if (!mainL) return;

    const uint64_t latestSeq = asyncLatestSeq_.load(std::memory_order_acquire);
    if (latestSeq == 0u) return;

    // Ready-gate async presentation on GPU completion of fiReadyEvent_:
    // Never call [mainL nextDrawable] for an unfinished q4_ offscreen snapshot, or PresentThread
    // stacks all 3 CAMetalLayer drawables behind [presentQ4_ waitForEvent:fiReadyEvent_] and stalls
    // 10-74 ms in nextDrawable + stretches async present GPU time + backpressures q4_ / EmuThread.
    const uint64_t readyGpuVal = rt_->GetFiReadySignaledValue();

    // Pick the newest GPU-completed snapshot that matches the current config generation.
    AsyncFiSnapshot bestReady{};
    {
        std::lock_guard<std::mutex> slk(asyncSnapMutex_);
        for (uint32_t i = 0; i < kFiSnapCount; ++i) {
            const AsyncFiSnapshot& s = asyncSnaps_[i];
            if (s.seq != 0u &&
                s.readyEventVal <= readyGpuVal &&
                s.configGen == curConfigGen &&
                s.currTex != nil &&
                s.midTex != nil &&
                s.seq > bestReady.seq) {
                bestReady = s;
            }
        }
    }

    const bool activeSlotRecycled =
        (activeAsyncSnap_.seq != 0u) &&
        (activeAsyncSnap_.snapIdx >= kFiSnapCount ||
         asyncSlotLiveSeq_[activeAsyncSnap_.snapIdx].load(std::memory_order_acquire) != activeAsyncSnap_.seq);
    const bool configStale =
        (activeAsyncSnap_.seq != 0u) && (activeAsyncSnap_.configGen != curConfigGen);
    if (activeSlotRecycled || configStale) {
        activeAsyncSnap_ = AsyncFiSnapshot{};
        activeAsyncTickIdx_ = 0;
        activeAsyncPlannedTicks_ = 0;
        activeAsyncTrimmed_ = false;
        activeAsyncNextEmitSkip_ = 0;
        activeAsyncMidToNativeSkip_ = 1;
        asyncPhaseAccum_ = 0.0;
        asyncHalfRateAccum_ = 0.0;
    }

    const bool snapFinished = (activeAsyncSnap_.seq == 0u) ||
                              (activeAsyncTickIdx_ >= activeAsyncPlannedTicks_);
    const bool fellBehind = (activeAsyncSnap_.seq != 0u) &&
                            (bestReady.seq >= activeAsyncSnap_.seq + 2u);

    if (activeAsyncNextEmitSkip_ > 0 && !fellBehind) {
        activeAsyncNextEmitSkip_--;
        return;
    }
    if (fellBehind) {
        activeAsyncNextEmitSkip_ = 0;
    }

    // If a newer completed snapshot is ready while >= 2 interpolated ticks remain and cadence
    // sped up (e.g. 25 FPS -> 50 FPS transition), jump directly to the native frame tick now so
    // we complete the current cycle cleanly on F_N and start the faster cycle on the next VSYNC.
    if (!snapFinished && !fellBehind &&
        bestReady.seq > activeAsyncSnap_.seq &&
        (activeAsyncPlannedTicks_ - activeAsyncTickIdx_) >= 2 &&
        activeAsyncSnap_.cycleDurationSec > bestReady.cycleDurationSec * 1.25) {
        activeAsyncTickIdx_ = activeAsyncPlannedTicks_ - 1;
    }

    // Gentle input-lag backlog drain: if the next GPU-completed snapshot (seq+1) is ALREADY
    // ready while >= 3 ticks (25+ ms) remain on the stale snapshot, trim 1 interpolated tick
    // once per cycle (preserving monotone phaseT and crisp native F_N) to drain excess lag.
    if (!snapFinished && !fellBehind && !activeAsyncTrimmed_ &&
        !activeAsyncSnap_.adaptiveHalfRate &&
        bestReady.seq == activeAsyncSnap_.seq + 1u &&
        (activeAsyncPlannedTicks_ - activeAsyncTickIdx_) >= 3) {
        activeAsyncPlannedTicks_--;
        activeAsyncTrimmed_ = true;
    }

    if (snapFinished || fellBehind) {
        if (bestReady.seq == 0u || bestReady.seq <= activeAsyncSnap_.seq) {
            // No newer GPU-completed snapshot yet: skip this VSYNC without acquiring a drawable
            // (0 fake duplicates, 0 nextDrawable stall, 0 swapchain starvation).
            return;
        }
        const bool missedNativeOnBehind = fellBehind && !snapFinished;
        const bool discontinuous = (activeAsyncSnap_.seq == 0u) ||
                                   (bestReady.seq > activeAsyncSnap_.seq + 1u);
        activeAsyncSnap_ = bestReady;
        activeAsyncTrimmed_ = false;
        if (missedNativeOnBehind) {
            // PresentThread fell >= 2 snapshots behind before emitting the previous native tick:
            // jump straight to the newest full-res native frame F_N so we never loop interpolated
            // ticks without showing native frames, and immediately clear the latency backlog.
            asyncPhaseAccum_ = 0.0;
            asyncHalfRateAccum_ = 0.0;
            activeAsyncPlannedTicks_ = 1;
            activeAsyncTickIdx_ = 0;
            activeAsyncNextEmitSkip_ = 0;
            activeAsyncMidToNativeSkip_ = 1;
        } else if (activeAsyncSnap_.adaptiveHalfRate) {
            // 2x ProMotion adaptive pacing on the 120 Hz VSYNC grid: emit 1-tap midPso (t=0.50)
            // then 1-tap nativePso (t=1.00) spaced by cycleDuration/2 (16.7/25.0 ms on PAL 25 FPS,
            // 16.7 ms exact on NTSC 30 FPS) with zero quarterPso warps and zero display-Hz glitch.
            const double effHz = (observedDisplayHz >= 45.0 && observedDisplayHz <= 140.0)
                ? observedDisplayHz
                : double(activeAsyncSnap_.targetHz);
            const double halfTicks = std::clamp(activeAsyncSnap_.cycleDurationSec * effHz * 0.5, 1.5, 4.0);
            if (discontinuous) {
                asyncHalfRateAccum_ = 0.0;
            }
            asyncHalfRateAccum_ += halfTicks;
            const int delayTicks = std::clamp(int(std::floor(asyncHalfRateAccum_ + 0.5)), 2, 4);
            asyncHalfRateAccum_ = std::clamp(asyncHalfRateAccum_ - double(delayTicks), -0.6, 0.6);
            asyncPhaseAccum_ = 0.0;
            activeAsyncPlannedTicks_ = 2;
            activeAsyncTickIdx_ = 0;
            activeAsyncNextEmitSkip_ = 0;
            activeAsyncMidToNativeSkip_ = delayTicks - 1;
        } else {
            const double effHz = (observedDisplayHz >= 45.0 && observedDisplayHz <= 140.0)
                ? observedDisplayHz
                : double(activeAsyncSnap_.targetHz);
            const double exactTicks = std::clamp(activeAsyncSnap_.cycleDurationSec * effHz, 1.5, 6.5);
            if (discontinuous) {
                asyncPhaseAccum_ = 0.0;
            }
            asyncPhaseAccum_ += exactTicks;
            int planned = int(std::floor(asyncPhaseAccum_ + 0.5));
            planned = std::clamp(planned, 2, 6);
            asyncPhaseAccum_ = std::clamp(asyncPhaseAccum_ - double(planned), -0.6, 0.6);
            asyncHalfRateAccum_ = 0.0;
            activeAsyncPlannedTicks_ = planned;
            activeAsyncTickIdx_ = 0;
            activeAsyncNextEmitSkip_ = 0;
            activeAsyncMidToNativeSkip_ = 1;
        }
    }

    if (activeAsyncTickIdx_ >= activeAsyncPlannedTicks_) return;
    if (activeAsyncSnap_.snapIdx >= kFiSnapCount ||
        asyncSlotLiveSeq_[activeAsyncSnap_.snapIdx].load(std::memory_order_acquire) != activeAsyncSnap_.seq) {
        activeAsyncSnap_ = AsyncFiSnapshot{};
        activeAsyncTickIdx_ = 0;
        activeAsyncPlannedTicks_ = 0;
        activeAsyncTrimmed_ = false;
        activeAsyncNextEmitSkip_ = 0;
        activeAsyncMidToNativeSkip_ = 1;
        return;
    }

    // Never queue a 3rd drawable on presentQ4_ while 2 async presents are still in flight on GPU:
    // prevents 10-25 ms CAMetalLayer nextDrawable stalls and GPU contention with q4_.
    if (rt_->GetAsyncPresentInFlightCount() >= 2u) {
        asyncPresBackpressureDelta_.fetch_add(1u, std::memory_order_relaxed);
        return;
    }

    const int k = activeAsyncTickIdx_;
    const int N = activeAsyncPlannedTicks_;
    bool isNativeTick = (k >= N - 1);
    float phaseT = isNativeTick ? 1.0f : (float(k + 1) / float(N));

    const uint64_t nd0 = PresNowUptimeNs();
    id<CAMetalDrawable> drawable = [mainL nextDrawable];
    const uint64_t ndNs = PresNowUptimeNs() - nd0;
    asyncNextDrawNsDelta_.fetch_add(ndNs, std::memory_order_relaxed);
    asyncNextDrawCountDelta_.fetch_add(1u, std::memory_order_relaxed);
    uint64_t prevMax = asyncNextDrawMaxNs_.load(std::memory_order_relaxed);
    while (ndNs > prevMax &&
           !asyncNextDrawMaxNs_.compare_exchange_weak(prevMax, ndNs, std::memory_order_relaxed)) {}
    const uint64_t ndUs = ndNs / 1000ull;
    const uint64_t prevNdUs = asyncPresNdEmaUs_.load(std::memory_order_relaxed);
    const uint64_t nextNdUs = (prevNdUs == 0ull) ? ndUs : ((prevNdUs * 7ull + ndUs) >> 3);
    asyncPresNdEmaUs_.store(nextNdUs, std::memory_order_relaxed);

    if (!drawable || !drawable.texture) return;

    const uint32_t dTexW = (uint32_t)drawable.texture.width;
    const uint32_t dTexH = (uint32_t)drawable.texture.height;
    const MTLPixelFormat dTexFmt = drawable.texture.pixelFormat;

    // If the active slot recycled while blocked inside nextDrawable, adopt the newest matching
    // GPU-completed snapshot at its native tick instead of discarding the acquired drawable.
    if (activeAsyncSnap_.snapIdx >= kFiSnapCount ||
        asyncSlotLiveSeq_[activeAsyncSnap_.snapIdx].load(std::memory_order_acquire) != activeAsyncSnap_.seq) {
        if (!asyncPacerEnabled_.load(std::memory_order_acquire)) {
            return;
        }
        const uint64_t freshReadyGpuVal = rt_->GetFiReadySignaledValue();
        AsyncFiSnapshot freshReady{};
        {
            std::lock_guard<std::mutex> slk(asyncSnapMutex_);
            for (uint32_t i = 0; i < kFiSnapCount; ++i) {
                const AsyncFiSnapshot& s = asyncSnaps_[i];
                if (s.seq != 0u &&
                    s.readyEventVal <= freshReadyGpuVal &&
                    s.configGen == curConfigGen &&
                    s.drawW == dTexW && s.drawH == dTexH &&
                    s.drawableFmt == dTexFmt &&
                    s.currTex != nil && s.midTex != nil &&
                    s.seq > freshReady.seq) {
                    freshReady = s;
                }
            }
        }
        if (freshReady.seq == 0u) {
            return;
        }
        activeAsyncSnap_ = freshReady;
        activeAsyncPlannedTicks_ = 1;
        activeAsyncTickIdx_ = 0;
        activeAsyncTrimmed_ = false;
        activeAsyncNextEmitSkip_ = 0;
        activeAsyncMidToNativeSkip_ = 1;
        asyncPhaseAccum_ = 0.0;
        asyncHalfRateAccum_ = 0.0;
        isNativeTick = true;
        phaseT = 1.0f;
    }

    // Abort cleanly if layer resized, format changed, or slot recycled mid-flight.
    if (dTexW != activeAsyncSnap_.drawW ||
        dTexH != activeAsyncSnap_.drawH ||
        dTexFmt != activeAsyncSnap_.drawableFmt ||
        asyncSlotLiveSeq_[activeAsyncSnap_.snapIdx].load(std::memory_order_acquire) != activeAsyncSnap_.seq) {
        return;
    }

    PSXPostUniforms pu = activeAsyncSnap_.pu;
    id<MTLRenderPipelineState> pso = nil;
    id<MTLTexture> t0 = nil, t1 = nil, t2 = nil, t3 = nil, t4 = nil;
    id<MTLBuffer> extraBuf = nil;
    id<MTLTexture> bloomTex = activeAsyncSnap_.hasBloom && activeAsyncSnap_.bloomTex
        ? activeAsyncSnap_.bloomTex
        : activeAsyncSnap_.currTex;

    if (isNativeTick) {
        pso = activeAsyncSnap_.nativePso;
        t0 = activeAsyncSnap_.currTex;
        t1 = bloomTex;
    } else if (std::fabs(phaseT - 0.50f) < 0.02f) {
        pso = activeAsyncSnap_.midPso;
        t0 = activeAsyncSnap_.midTex;
        t1 = activeAsyncSnap_.currTex;
        t2 = bloomTex;
        t3 = activeAsyncSnap_.motionTex ? activeAsyncSnap_.motionTex : activeAsyncSnap_.currTex;
        extraBuf = activeAsyncSnap_.sceneCutBuf;
    } else if (phaseT < 0.50f && activeAsyncSnap_.prevNativeTex && activeAsyncSnap_.motionTex && activeAsyncSnap_.confTex) {
        const float w = std::clamp(2.0f * phaseT, 0.05f, 0.95f);
        const float invMvW = 1.0f / std::max(float(activeAsyncSnap_.motionTex.width), 1.0f);
        const float invMvH = 1.0f / std::max(float(activeAsyncSnap_.motionTex.height), 1.0f);
        pu.adaptive_params = { 0.5f * w, 0.5f * (1.0f - w), 1.0f - phaseT, w };
        pu.smaa_params     = { invMvW, invMvH, 0.0f, 0.0f };
        pso = activeAsyncSnap_.quarterPso;
        t0 = activeAsyncSnap_.prevNativeTex;
        t1 = activeAsyncSnap_.midTex;
        t2 = activeAsyncSnap_.motionTex;
        t3 = activeAsyncSnap_.confTex;
        t4 = bloomTex;
        extraBuf = activeAsyncSnap_.sceneCutBuf;
    } else if (activeAsyncSnap_.motionTex && activeAsyncSnap_.confTex) {
        const float w = std::clamp(2.0f * (phaseT - 0.5f), 0.05f, 0.95f);
        const float invMvW = 1.0f / std::max(float(activeAsyncSnap_.motionTex.width), 1.0f);
        const float invMvH = 1.0f / std::max(float(activeAsyncSnap_.motionTex.height), 1.0f);
        pu.adaptive_params = { 0.5f * w, 0.5f * (1.0f - w), 1.0f - phaseT, w };
        pu.smaa_params     = { invMvW, invMvH, 1.0f, 0.0f };
        pso = activeAsyncSnap_.quarterPso;
        t0 = activeAsyncSnap_.midTex;
        t1 = activeAsyncSnap_.currTex;
        t2 = activeAsyncSnap_.motionTex;
        t3 = activeAsyncSnap_.confTex;
        t4 = bloomTex;
        extraBuf = activeAsyncSnap_.sceneCutBuf;
    } else {
        pso = activeAsyncSnap_.midPso;
        t0 = activeAsyncSnap_.midTex;
        t1 = activeAsyncSnap_.currTex;
        t2 = bloomTex;
        t3 = activeAsyncSnap_.motionTex ? activeAsyncSnap_.motionTex : activeAsyncSnap_.currTex;
        extraBuf = activeAsyncSnap_.sceneCutBuf;
    }

    if (!pso) return;

    uint64_t consumedVal = 0u;
    if (rt_->SubmitAsyncPresentPass(
            drawable, pso, activeAsyncSnap_.loadAct,
            MTLClearColorMake(0.0, 0.0, 0.0, 1.0),
            t0, t1, t2, t3, t4, extraBuf,
            &pu, sizeof(pu),
            activeAsyncSnap_.readyEventVal,
            activeAsyncSnap_.snapIdx,
            consumedVal,
            &asyncSlotLiveSeq_[activeAsyncSnap_.snapIdx],
            activeAsyncSnap_.seq)) {
        if (consumedVal > 0u && activeAsyncSnap_.snapIdx < kFiSnapCount) {
            fiSnapConsumedVal_[activeAsyncSnap_.snapIdx].store(consumedVal, std::memory_order_release);
        }
        activeAsyncTickIdx_++;
        if (activeAsyncSnap_.adaptiveHalfRate) {
            if (activeAsyncTickIdx_ == 1 && activeAsyncPlannedTicks_ >= 2) {
                activeAsyncNextEmitSkip_ = activeAsyncMidToNativeSkip_;
            } else if (activeAsyncTickIdx_ >= activeAsyncPlannedTicks_) {
                activeAsyncNextEmitSkip_ = 1;
            }
        }
        asyncPresentedDelta_.fetch_add(1u, std::memory_order_relaxed);
        if (!isNativeTick) {
            asyncInterpolatedDelta_.fetch_add(1u, std::memory_order_relaxed);
        }
    }
}

bool MetalPresenter::WillSkipDuplicatePresent(const PresentFrameInput& input) {
    if (!rt_ || !input.isDuplicateFrame || input.blankDisplay || !input.sourceTexture) {
        return false;
    }
    CAMetalLayer* mainL = nil;
    CAMetalLayer* extL = nil;
    uint32_t sw = 1, sh = 1;
    uint64_t curConfigGen = 0;
    NeoBeetleMetalSlangHookFn activeSlangHook = nullptr;
    uint32_t pendFiMode = 0;
    uint32_t pendFiHz = 0;
    {
        std::lock_guard<std::mutex> lk(layerMutex_);
        mainL = mainLayer_;
        extL = externalLayer_;
        sw = surfaceW_;
        sh = surfaceH_;
        curConfigGen = configGen_;
        activeSlangHook = slangHook_;
        pendFiMode = pendingCfg_.frame_interp_mode;
        pendFiHz = pendingCfg_.frame_interp_target_hz;
    }
    if (!mainL) return true;
    if (pendFiMode != fiLastMode_ || pendFiHz != fiLastTargetHz_) return false;
    if (fiPendingSecondHalf_) return false;

    const CGSize ds = mainL.drawableSize;
    const uint32_t drawW = std::max(1u, static_cast<uint32_t>(ds.width > 0 ? ds.width : sw));
    const uint32_t drawH = std::max(1u, static_cast<uint32_t>(ds.height > 0 ? ds.height : sh));
    const bool sameTarget =
        !lastPresentedBlank_ &&
        (lastInputSourceTex_ == input.sourceTexture) &&
        (lastDrawW_ == drawW) && (lastDrawH_ == drawH) &&
        (lastPresentedConfigGen_ == curConfigGen) &&
        (lastPresentedAdaptive_ == input.directAdaptiveSmoothing) &&
        (std::memcmp(lastInputUvRect_, input.srcUvRect, sizeof(lastInputUvRect_)) == 0) &&
        (std::memcmp(lastInputActiveSubRect_, input.activeDisplaySubRect, sizeof(lastInputActiveSubRect_)) == 0);
    if (!sameTarget) return false;

    if (asyncPacerEnabled_.load(std::memory_order_acquire) &&
        extL == nil && activeSlangHook == nullptr &&
        (fiDupsSinceUnique_ + 1u) < 10u) {
        return true;
    }
    if (input.allowDuplicateSkip && consecutiveDupSkips_ < 9u) {
        return true;
    }
    return false;
}

void MetalPresenter::Present(const PresentFrameInput& input,
                             double lastGpuMs,
                             PresentStats& outStats) {
    outStats = PresentStats{};
    if (!rt_) return;

    const uint64_t presStartNs = PresNowUptimeNs();
    uint64_t nextDrawTotalNs = 0;
    uint32_t nextDrawCount = 0;
    struct ScopedPresentCpuTimer {
        uint64_t t0;
        uint64_t& nextDrawNs;
        uint32_t& nextDrawCnt;
        PresentStats& stats;
        ~ScopedPresentCpuTimer() {
            const uint64_t tot = PresNowUptimeNs() - t0;
            const uint64_t enc = (tot > nextDrawNs) ? (tot - nextDrawNs) : 0ull;
            stats.nextDrawableMs = double(nextDrawNs) * 1e-6;
            stats.presentEncodeMs = double(enc) * 1e-6;
            stats.nextDrawableCount = nextDrawCnt;
        }
    } presCpuTimer{ presStartNs, nextDrawTotalNs, nextDrawCount, outStats };
    auto acquireDrawable = [&](CAMetalLayer* layer) -> id<CAMetalDrawable> {
        const uint64_t nd0 = PresNowUptimeNs();
        id<CAMetalDrawable> d = [layer nextDrawable];
        nextDrawTotalNs += (PresNowUptimeNs() - nd0);
        nextDrawCount++;
        return d;
    };

    auto ensureFrameSlot = [&]() {
        if (input.ensureFrameSlotFn) {
            input.ensureFrameSlotFn(input.ensureFrameSlotCtx);
        }
    };

    CAMetalLayer* mainL = nil;
    CAMetalLayer* extL = nil;
    uint32_t sw = 1, sh = 1;
    uint64_t curConfigGen = 0;
    NeoBeetleMetalSlangHookFn activeSlangHook = nullptr;
    void* activeSlangUserData = nullptr;
    {
        std::lock_guard<std::mutex> lk(layerMutex_);
        mainL = mainLayer_;
        extL = externalLayer_;
        sw = surfaceW_;
        sh = surfaceH_;
        cfg_ = pendingCfg_;
        curConfigGen = configGen_;
        activeSlangHook = slangHook_;
        activeSlangUserData = slangUserData_;
        if (mainL) {
            attachedMainLayerResSet_ =
                rt_->AttachLayerResidencyHandle(mainL, attachedMainLayerResSet_);
        }
        if (extL) {
            attachedExtLayerResSet_ =
                rt_->AttachLayerResidencyHandle(extL, attachedExtLayerResSet_);
        }
    }

    if (!mainL) return;
    if (!input.blankDisplay && !input.sourceTexture) return;

    const CGSize ds = mainL.drawableSize;
    const uint32_t drawW = std::max(1u, static_cast<uint32_t>(ds.width > 0 ? ds.width : sw));
    const uint32_t drawH = std::max(1u, static_cast<uint32_t>(ds.height > 0 ? ds.height : sh));
    outStats.outputWidth = drawW;
    outStats.outputHeight = drawH;
    outStats.hdrActive = (cfg_.hdr_enabled != 0);

    if (cfg_.frame_interp_mode != fiLastMode_ || cfg_.frame_interp_target_hz != fiLastTargetHz_) {
        PauseAsyncPacerAndDrain();
        fiLastMode_ = cfg_.frame_interp_mode;
        fiLastTargetHz_ = cfg_.frame_interp_target_hz;
        ClearPendingQuadFi();
        fiBudgetBypassed_ = false;
        fiOverBudgetStreak_ = 0u;
        fiBudgetCooldown_ = 0u;
        fiBudgetBackoff_ = 0u;
        fiHealthyStreak_ = 0u;
        fiRateSteppedTo60_ = false;
        fiRateOverStreak_ = 0u;
        fiRateStepCooldown_ = 0u;
        fiRateStepBackoff_ = 0u;
        fiRateHealthyStreak_ = 0u;
        fiRateGraceFrames_ = 0u;
        fiResumeGraceFrames_ = 0u;
        fiPendingResumeGrace_.store(false, std::memory_order_relaxed);
        fiGpuLoadEma_ = 0.0;
        fiNextDrawEmaMs_ = 0.0;
        fiSlotWaitEmaMs_ = 0.0;
        std::strncpy(fiLastUniqueStatus_, (cfg_.frame_interp_mode == NEO_PS1_FI_OFF) ? "off" : "warming_up",
                     sizeof(fiLastUniqueStatus_) - 1);
        fiLastUniqueStatus_[sizeof(fiLastUniqueStatus_) - 1] = '\0';
        fiResetNext_ = true;
    }

    if (input.blankDisplay) {
        PauseAsyncPacerAndDrain();
        ClearPendingQuadFi();
        fiHasPrev_ = false;
        fiHasPublishedCurr_ = false;
        fiResetNext_ = true;
        fiDupsSinceUnique_ = 0u;
        const char* blankStatus = (cfg_.frame_interp_mode == NEO_PS1_FI_OFF) ? "off" : "bypass:duplicate";
        std::strncpy(fiLastUniqueStatus_, blankStatus, sizeof(fiLastUniqueStatus_) - 1);
        fiLastUniqueStatus_[sizeof(fiLastUniqueStatus_) - 1] = '\0';
        if (input.isDuplicateFrame && input.allowDuplicateSkip && lastPresentedBlank_ &&
            lastDrawW_ == drawW && lastDrawH_ == drawH && lastPresentedConfigGen_ == curConfigGen &&
            consecutiveDupSkips_ < 9u) {
            consecutiveDupSkips_++;
            std::strncpy(outStats.fiStatus, blankStatus, sizeof(outStats.fiStatus) - 1);
            return;
        }
        std::strncpy(outStats.fiStatus, blankStatus, sizeof(outStats.fiStatus) - 1);
        auto clearLayer = [&](CAMetalLayer* layer, bool countPrimary) {
            if (!layer) return;
            id<CAMetalDrawable> drawable = acquireDrawable(layer);
            if (!drawable || !drawable.texture) return;
            {
                ScopedGpuPass gp(rt_, GpuPassStage::Present);
                rt_->EncodeClearTexture(drawable.texture, MTLClearColorMake(0.0, 0.0, 0.0, 1.0), true);
            }
            rt_->QueuePendingDrawable(drawable);
            if (countPrimary) outStats.presentedCount++;
        };
        // Flush any pending offscreen work (e.g., VRAM uploads/eviction) before nextDrawable stall
        ensureFrameSlot();
        rt_->FlushOffscreenBeforePresent(false);
        clearLayer(mainL, true);
        if (extL) clearLayer(extL, false);
        lastPresentedBlank_ = true;
        lastDrawW_ = drawW;
        lastDrawH_ = drawH;
        lastPresentedConfigGen_ = curConfigGen;
        consecutiveDupSkips_ = 0;
        return;
    }

    // Track consecutive duplicate frames BEFORE the unchanged-frame skip so 60/120 Hz FI
    // accurately detects true 25/30 FPS PS1 games inside a 50/60 Hz container.
    uint32_t dupsBeforeUnique = 0u;
    if (input.isDuplicateFrame) {
        fiDupsSinceUnique_ = std::min(fiDupsSinceUnique_ + 1u, 1000u);
    } else {
        dupsBeforeUnique = fiDupsSinceUnique_;
        fiDupsSinceUnique_ = 0u;
        const uint32_t effStep = (dupsBeforeUnique >= 1u && dupsBeforeUnique < 6u)
            ? std::min(dupsBeforeUnique + 1u, 3u)
            : 1u;
        const double nomDt = input.isPal ? (1.0 / 49.76) : (1.0 / 59.826);
        const double cycleBudgetMs = nomDt * double(effStep) * 1000.0;
        if (lastGpuMs > 0.0 && std::isfinite(lastGpuMs)) {
            const double unpresGpu = (effStep > 1u &&
                                      input.lastUnpresentedGpuMs > 0.0 &&
                                      std::isfinite(input.lastUnpresentedGpuMs))
                ? (input.lastUnpresentedGpuMs * double(effStep - 1u))
                : 0.0;
            const double loadRatio = std::clamp((lastGpuMs + unpresGpu) / cycleBudgetMs, 0.02, 4.0);
            fiGpuLoadEma_ = (fiGpuLoadEma_ <= 0.0) ? loadRatio : (fiGpuLoadEma_ * 0.80 + loadRatio * 0.20);
        }
        if (dupsBeforeUnique < 6u && fiResumeGraceFrames_ == 0u) {
            const double waitMs = std::clamp(
                (std::isfinite(input.lastGpuWaitMs) && input.lastGpuWaitMs > 0.0) ? input.lastGpuWaitMs : 0.0,
                0.0, 60.0);
            // Always damp slot waits (never seed EMA to raw spike on frame 1 after resume)
            fiSlotWaitEmaMs_ = fiSlotWaitEmaMs_ * 0.75 + waitMs * 0.25;
        } else {
            fiSlotWaitEmaMs_ = 0.0;
        }
    }

    // 4x ProMotion 120 Hz second half (Vblank A after a 25/30 FPS unique frame):
    // Emit M_75 (quarter-step optical-flow warp between fiMidTex_ and native cur) immediately
    // in CB 2, then native full-res F_N (cur) in CB 3 after 5 ms (~1 VSYNC @ 120 Hz).
    // Runs AFTER fiDupsSinceUnique_++ so the next unique frame still detects frameStep >= 2!
    if (!input.isDuplicateFrame) {
        ClearPendingQuadFi();
    } else if (fiPendingSecondHalf_) {
        const uint32_t pendSnap = fiPendingSnapIdx_;
        const bool canEmitSecondHalf =
            (extL == nil) &&
            (curConfigGen == fiPendingConfigGen_) &&
            (drawW == fiPendingDrawW_) && (drawH == fiPendingDrawH_) &&
            (input.sourceTexture == lastInputSourceTex_) &&
            (cfg_.frame_interp_mode != NEO_PS1_FI_OFF) &&
            (cfg_.frame_interp_target_hz >= 100) &&
            !fiBudgetBypassed_ &&
            (pendSnap < kFiSnapCount) &&
            (fiMidTex_[pendSnap] != nil) && (fiMotionTex_[pendSnap] != nil) &&
            (fiConfTex_[pendSnap] != nil) &&
            (fiSceneCutBuf_[pendSnap] != nil) && (fiPendingCurTex_ != nil);
        id<MTLTexture> pendCur = fiPendingCurTex_;
        id<MTLTexture> pendBloom = fiPendingBloomTex_ ? fiPendingBloomTex_ : pendCur;
        id<MTLTexture> pendAux = fiPendingAuxTex_ ? fiPendingAuxTex_ : pendCur;
        PSXPostUniforms pendPu = fiPendingPu_;
        const MTLLoadAction pendLoadAct = fiPendingLoadAct_;
        const bool pendUsedInt = fiPendingUsedIntermediate_;
        const double pendMinDur = fiPendingMinDurSec_;
        ClearPendingQuadFi();

        if (canEmitSecondHalf) {
            PauseAsyncPacerAndDrain();
            ensureFrameSlot();
            rt_->FlushOffscreenBeforePresent(true);
            id<CAMetalDrawable> qDrawable = acquireDrawable(mainL);
            if (!qDrawable || !qDrawable.texture) {
                outStats.fiActive = false;
                outStats.interpolatedCount = 0u;
                std::strncpy(outStats.fiStatus, "bypass:drawable_busy", sizeof(outStats.fiStatus) - 1);
                return;
            }
            const MTLPixelFormat dFmt = qDrawable.texture.pixelFormat;
            const bool pendNeutral = IsNeutralPresentConfig(cfg_);
            constexpr uint32_t kSpecialPresentMask =
                (1u << 3) | (1u << 4) | (1u << 5) | (1u << 6) | (1u << 7);
            NSString* qFrag = pendNeutral ? @"psx_fi_present_quarter_fast_frag" : @"psx_fi_present_quarter_frag";
            NSString* nFrag = (pendNeutral && ((pendPu.flags.y & kSpecialPresentMask) == 0u))
                                  ? @"psx_present_copy_fast_frag"
                                  : @"psx_present_grade_frag";
            id<MTLRenderPipelineState> quarterPso =
                BuildPostPSO(@"psx_present_vert", qFrag, dFmt);
            id<MTLRenderPipelineState> nativePso =
                BuildPostPSO(@"psx_present_vert", nFrag, dFmt);
            if (quarterPso && nativePso) {
                PSXPostUniforms qPu = pendPu;
                const float invMvW = 1.0f / std::max(float(fiMotionTex_[pendSnap].width), 1.0f);
                const float invMvH = 1.0f / std::max(float(fiMotionTex_[pendSnap].height), 1.0f);
                qPu.adaptive_params = { 0.25f, 0.25f, 0.25f, 0.5f };
                qPu.smaa_params     = { invMvW, invMvH, 1.0f, 0.0f };
                {
                    ScopedGpuPass gp(rt_, GpuPassStage::Present);
                    rt_->EncodeFullscreenPass(quarterPso, qDrawable.texture,
                                              pendLoadAct, MTLClearColorMake(0.0, 0.0, 0.0, 1.0),
                                              fiMidTex_[pendSnap], pendCur, fiMotionTex_[pendSnap],
                                              &qPu, sizeof(qPu), true,
                                              MTLPrimitiveTypeTriangleStrip, 4u, false,
                                              fiSceneCutBuf_[pendSnap], fiConfTex_[pendSnap], pendBloom);
                }
                rt_->QueuePendingDrawable(qDrawable, 0.0);
                rt_->FlushPresentMidDrawable();
                outStats.presentedCount = 1u;
                outStats.interpolatedCount = 1u;

                id<CAMetalDrawable> nDrawable = acquireDrawable(mainL);
                if (!nDrawable || !nDrawable.texture) {
                    outStats.fiActive = false;
                    std::strncpy(outStats.fiStatus, "bypass:drawable_busy", sizeof(outStats.fiStatus) - 1);
                    consecutiveDupSkips_ = 0;
                    const double ndMs = std::clamp(double(nextDrawTotalNs) * 1e-6, 0.0, 60.0);
                    fiNextDrawEmaMs_ = (fiNextDrawEmaMs_ <= 0.0) ? ndMs : (fiNextDrawEmaMs_ * 0.75 + ndMs * 0.25);
                    return;
                }
                if (nDrawable.texture.pixelFormat != dFmt) {
                    nativePso = BuildPostPSO(@"psx_present_vert", nFrag,
                                             nDrawable.texture.pixelFormat);
                }
                if (nativePso) {
                    {
                        ScopedGpuPass gp(rt_, GpuPassStage::Present);
                        rt_->EncodeFullscreenPass(nativePso, nDrawable.texture,
                                                  pendLoadAct, MTLClearColorMake(0.0, 0.0, 0.0, 1.0),
                                                  pendCur, pendAux, nil,
                                                  &pendPu, sizeof(pendPu), true,
                                                  MTLPrimitiveTypeTriangleStrip, 4u, false);
                    }
                    rt_->QueuePendingDrawableAfterMinDuration(nDrawable, pendMinDur);
                    if (!pendUsedInt) {
                        rt_->SetNextSlotNeedsConsumerBarrier();
                    }
                    outStats.presentedCount = 2u;
                    outStats.fiActive = true;
                    std::strncpy(outStats.fiStatus, "active:metalfx_ios26_4x", sizeof(outStats.fiStatus) - 1);
                    std::strncpy(fiLastUniqueStatus_, outStats.fiStatus, sizeof(fiLastUniqueStatus_) - 1);
                    fiLastUniqueStatus_[sizeof(fiLastUniqueStatus_) - 1] = '\0';
                }
            } else if (nativePso) {
                {
                    ScopedGpuPass gp(rt_, GpuPassStage::Present);
                    rt_->EncodeFullscreenPass(nativePso, qDrawable.texture,
                                              pendLoadAct, MTLClearColorMake(0.0, 0.0, 0.0, 1.0),
                                              pendCur, pendAux, nil,
                                              &pendPu, sizeof(pendPu), true,
                                              MTLPrimitiveTypeTriangleStrip, 4u, false);
                }
                rt_->QueuePendingDrawable(qDrawable, 0.0);
                if (!pendUsedInt) {
                    rt_->SetNextSlotNeedsConsumerBarrier();
                }
                outStats.presentedCount = 1u;
                outStats.interpolatedCount = 0u;
                outStats.fiActive = false;
                std::strncpy(outStats.fiStatus, "bypass:quarter_pso_missing", sizeof(outStats.fiStatus) - 1);
            }
            consecutiveDupSkips_ = 0;
            const double ndMs = std::clamp(double(nextDrawTotalNs) * 1e-6, 0.0, 60.0);
            fiNextDrawEmaMs_ = (fiNextDrawEmaMs_ <= 0.0) ? ndMs : (fiNextDrawEmaMs_ * 0.75 + ndMs * 0.25);
            return;
        }
    }

    // Async CADisplayLink 120 Hz duplicate-frame fast path: while the dedicated pacer is
    // actively presenting interpolated + native frames for the current 25/30 FPS cycle,
    // EmuThread returns immediately on duplicate vblanks (0 nextDrawable, 0 stall).
    if (input.isDuplicateFrame &&
        asyncPacerEnabled_.load(std::memory_order_acquire) &&
        extL == nil && activeSlangHook == nullptr &&
        !lastPresentedBlank_ &&
        fiDupsSinceUnique_ < 10u &&
        lastInputSourceTex_ == input.sourceTexture &&
        lastDrawW_ == drawW && lastDrawH_ == drawH &&
        lastPresentedConfigGen_ == curConfigGen &&
        lastPresentedAdaptive_ == input.directAdaptiveSmoothing &&
        std::memcmp(lastInputUvRect_, input.srcUvRect, sizeof(lastInputUvRect_)) == 0 &&
        std::memcmp(lastInputActiveSubRect_, input.activeDisplaySubRect, sizeof(lastInputActiveSubRect_)) == 0) {
        outStats.fiActive = true;
        if (fiLastUniqueStatus_[0] != '\0') {
            std::strncpy(outStats.fiStatus, fiLastUniqueStatus_, sizeof(outStats.fiStatus) - 1);
        } else {
            std::strncpy(outStats.fiStatus, "active:metalfx_ios26_120hz", sizeof(outStats.fiStatus) - 1);
        }
        consecutiveDupSkips_ = 0;
        return;
    }

    // Lot 1 / Lot 26 L7: Unchanged-frame presentation skip (capped at 9 consecutive skips
    // so static screens refresh >= 5 Hz and UI/resize/config changes appear within <= 200 ms).
    if (input.isDuplicateFrame && input.allowDuplicateSkip && !lastPresentedBlank_ &&
        lastInputSourceTex_ == input.sourceTexture &&
        lastDrawW_ == drawW && lastDrawH_ == drawH &&
        lastPresentedConfigGen_ == curConfigGen &&
        lastPresentedAdaptive_ == input.directAdaptiveSmoothing &&
        std::memcmp(lastInputUvRect_, input.srcUvRect, sizeof(lastInputUvRect_)) == 0 &&
        std::memcmp(lastInputActiveSubRect_, input.activeDisplaySubRect, sizeof(lastInputActiveSubRect_)) == 0 &&
        consecutiveDupSkips_ < 9u) {
        consecutiveDupSkips_++;
        if (cfg_.frame_interp_mode == NEO_PS1_FI_OFF) {
            std::strncpy(outStats.fiStatus, "off", sizeof(outStats.fiStatus) - 1);
        } else if (fiDupsSinceUnique_ < 10u && fiLastUniqueStatus_[0] != '\0') {
            std::strncpy(outStats.fiStatus, fiLastUniqueStatus_, sizeof(outStats.fiStatus) - 1);
            outStats.fiActive = (std::strncmp(fiLastUniqueStatus_, "active:", 7) == 0);
        } else {
            std::strncpy(outStats.fiStatus, "bypass:duplicate", sizeof(outStats.fiStatus) - 1);
            std::strncpy(fiLastUniqueStatus_, "bypass:duplicate", sizeof(fiLastUniqueStatus_) - 1);
            fiLastUniqueStatus_[sizeof(fiLastUniqueStatus_) - 1] = '\0';
        }
        return;
    }

    ensureFrameSlot();

    double fiDtSec = 0.0;
    uint32_t fiFrameStep = 1u;
    const bool willAttemptFi = EvaluateFiPreGuards(input, extL != nil, dupsBeforeUnique, outStats, fiDtSec, fiFrameStep);

    uint32_t targetVpW = std::min(drawW, 3840u);
    uint32_t targetVpH = std::min(drawH, 2160u);
    GetTargetViewportSize(input.contentAspect, targetVpW, targetVpH);

    const MTLPixelFormat workFmt = (cfg_.hdr_enabled != 0) ? MTLPixelFormatRGBA16Float : MTLPixelFormatBGRA8Unorm;
    const bool mfxSrcCompatible =
        (input.sourceTexture != nil) &&
        (input.sourceTexture.pixelFormat == workFmt) &&
        (input.sourceTexture.width == input.srcWidth) &&
        (input.sourceTexture.height == input.srcHeight) &&
        (std::fabs(input.srcUvRect[0]) < 1e-5f && std::fabs(input.srcUvRect[1]) < 1e-5f &&
         std::fabs(input.srcUvRect[2] - 1.0f) < 1e-5f && std::fabs(input.srcUvRect[3] - 1.0f) < 1e-5f) &&
        (std::fabs(input.activeDisplaySubRect[0]) < 1e-5f && std::fabs(input.activeDisplaySubRect[1]) < 1e-5f &&
         std::fabs(input.activeDisplaySubRect[2] - 1.0f) < 1e-5f && std::fabs(input.activeDisplaySubRect[3] - 1.0f) < 1e-5f);
    const bool wantMetalFx = (cfg_.metalfx_spatial != 0 && mfxSrcCompatible &&
                              targetVpW >= input.srcWidth && targetVpH >= input.srcHeight &&
                              (targetVpW > input.srcWidth || targetVpH > input.srcHeight));
    const bool wantFsr1    = (cfg_.post_filter == NEO_PS1_POST_FSR1);
    const bool wantSmaa    = (cfg_.smaa_preset != NEO_PS1_SMAA_OFF);
    const bool wantBloom   = (cfg_.bloom_intensity > 0.005f);
    const bool wantOtherPost = (cfg_.post_filter == NEO_PS1_POST_CAS ||
                                cfg_.post_filter == NEO_PS1_POST_FXAA ||
                                cfg_.post_filter == NEO_PS1_POST_ANIME4K ||
                                cfg_.post_filter == NEO_PS1_POST_CRT);

    // Work resolution: exact physical viewport for upscalers or when hi-res source exceeds OLED viewport
    // (preserves true 16x internal rasterization via 4-tap supersampled resolve while cutting post/SMAA
    // memory & fillrate from 4096x3584 to native OLED viewport, without ever downscaling 1x-4x or FMV).
    const uint32_t workW = (wantMetalFx || wantFsr1)
        ? targetVpW
        : std::max(1u, std::min(input.srcWidth, targetVpW));
    const uint32_t workH = (wantMetalFx || wantFsr1)
        ? targetVpH
        : std::max(1u, std::min(input.srcHeight, targetVpH));

    const bool needWorkTargets = wantMetalFx || wantFsr1 || wantSmaa || wantOtherPost ||
                                 wantBloom || (activeSlangHook != nullptr) || willAttemptFi;
    const bool fuseSmaaIntoPresent = wantSmaa && !wantBloom && (activeSlangHook == nullptr) && !willAttemptFi;
    const bool needPong = (wantFsr1 && cfg_.sharpness > 0.01f) || wantOtherPost ||
                          (activeSlangHook != nullptr) || (wantSmaa && !fuseSmaaIntoPresent);
    const bool needShaderWrite = wantMetalFx || (activeSlangHook != nullptr);
    bool wantAsyncFi = !input.isDuplicateFrame && willAttemptFi && fiHasPrev_ &&
                       (extL == nil) && (activeSlangHook == nullptr) &&
                       rt_->IsAsyncPresentReady() && (cfg_.frame_interp_mode != NEO_PS1_FI_OFF);
    if (wantAsyncFi) {
        if (!EnsureFrameInterpolator(workW, workH, workFmt) || !fiHasPrev_) {
            wantAsyncFi = false;
        }
    }
    if (!wantAsyncFi && asyncPacerEnabled_.load(std::memory_order_acquire)) {
        PauseAsyncPacerAndDrain();
    }
    const uint32_t asyncSnapIdx = fiSnapCursor_ % kFiSnapCount;
    if (wantAsyncFi) {
        const uint32_t nextSnapIdx = (asyncSnapIdx + 1u) % kFiSnapCount;
        bool clearNextSnap = false;
        {
            std::lock_guard<std::mutex> slk(asyncSnapMutex_);
            asyncSnaps_[asyncSnapIdx] = AsyncFiSnapshot{};
            asyncSlotLiveSeq_[asyncSnapIdx].store(0u, std::memory_order_release);
            if (fiCurrTex_[asyncSnapIdx] != nil &&
                asyncSnaps_[nextSnapIdx].prevNativeTex == fiCurrTex_[asyncSnapIdx]) {
                asyncSnaps_[nextSnapIdx] = AsyncFiSnapshot{};
                asyncSlotLiveSeq_[nextSnapIdx].store(0u, std::memory_order_release);
                clearNextSnap = true;
            }
        }
        if (fiHasPublishedCurr_ && fiLastPublishedSnapIdx_ == asyncSnapIdx) {
            fiHasPublishedCurr_ = false;
        }
        rt_->QueueMainWaitFiSnapConsumed(
            asyncSnapIdx, fiSnapConsumedVal_[asyncSnapIdx].load(std::memory_order_acquire));
        if (clearNextSnap) {
            rt_->QueueMainWaitFiSnapConsumed(
                nextSnapIdx, fiSnapConsumedVal_[nextSnapIdx].load(std::memory_order_acquire));
        }
    }

    if (needWorkTargets) {
        workTargetIdleFrames_ = 0;
        EnsureIntermediateTargets(workW, workH, workFmt, wantSmaa, wantBloom, needShaderWrite, needPong);
    } else if (pingTex_ || pongTex_ || smaaEdgeTex_ || bloomA_) {
        // Reclaim ~100-175 MiB of unused SMAA/post-filter targets within 4 frames (~80 ms)
        // instead of holding them for 120 frames after disabling post-processing.
        if (++workTargetIdleFrames_ > 4u) {
            {
                std::lock_guard<std::mutex> capLk(captureMutex_);
                if (lastPresentedTex_ == pingTex_ || lastPresentedTex_ == pongTex_) {
                    lastPresentedTex_ = nil;
                }
            }
            if (pingTex_) rt_->RetireAllocation(pingTex_);
            if (pongTex_) rt_->RetireAllocation(pongTex_);
            if (smaaEdgeTex_) rt_->RetireAllocation(smaaEdgeTex_);
            if (smaaWeightTex_) rt_->RetireAllocation(smaaWeightTex_);
            if (bloomA_) rt_->RetireAllocation(bloomA_);
            if (bloomB_) rt_->RetireAllocation(bloomB_);
            if (prevNativeTex_) rt_->RetireAllocation(prevNativeTex_);
            if (metalfxSpatial_) rt_->RetireAllocation(metalfxSpatial_);
            pingTex_ = nil; pongTex_ = nil;
            smaaEdgeTex_ = nil; smaaWeightTex_ = nil;
            bloomA_ = nil; bloomB_ = nil;
            prevNativeTex_ = nil; metalfxSpatial_ = nil;
            cachedW_ = cachedH_ = 0;
            cachedFmt_ = MTLPixelFormatInvalid;
            cachedShaderWrite_ = false;
            hasPrevFrame_ = false;
            lastPresentedSmaaFused_ = false;
            workTargetIdleFrames_ = 0;
        }
    }

    PSXPostUniforms u{};
    u.src_size = { float(input.srcWidth), float(input.srcHeight),
                   1.0f / std::max(float(input.srcWidth), 1.0f),
                   1.0f / std::max(float(input.srcHeight), 1.0f) };
    u.dst_size = { float(workW), float(workH),
                   1.0f / std::max(float(workW), 1.0f),
                   1.0f / std::max(float(workH), 1.0f) };
    u.src_uv_rect = { input.srcUvRect[0], input.srcUvRect[1], input.srcUvRect[2], input.srcUvRect[3] };
    u.grade_a = { cfg_.exposure, cfg_.brightness, cfg_.contrast, cfg_.gamma };
    u.grade_b = { cfg_.saturation, cfg_.vibrance, cfg_.color_temperature, cfg_.sharpness };
    u.grade_c = { cfg_.shadow_lift, cfg_.highlight_rolloff, cfg_.vignette_intensity, cfg_.vignette_radius };
    const float pwScale = std::max(0.5f, cfg_.hdr_paper_white_nits / 100.0f);
    const float pkScale = std::max(pwScale, cfg_.hdr_peak_nits / 100.0f);
    u.grade_d = { cfg_.bloom_intensity, cfg_.bloom_radius, pwScale, pkScale };
    u.flags = {
        cfg_.post_filter,
        (cfg_.smaa_pixel_art_preserve ? 1u : 0u) |
            (cfg_.smaa_adaptive_threshold ? 2u : 0u) |
            (cfg_.smaa_linear_space ? 4u : 0u),
        input.frameIndex,
        cfg_.hdr_enabled ? 1u : 0u,
    };

    // SMAA search budget per preset (Low / Medium / High / Ultra)
    float smaaSteps = 8.0f;
    switch (cfg_.smaa_preset) {
        case NEO_PS1_SMAA_LOW:    smaaSteps = 4.0f;  break;
        case NEO_PS1_SMAA_MEDIUM: smaaSteps = 8.0f;  break;
        case NEO_PS1_SMAA_HIGH:   smaaSteps = 16.0f; break;
        case NEO_PS1_SMAA_ULTRA:  smaaSteps = 32.0f; break;
        default: break;
    }
    u.smaa_params = { std::clamp(cfg_.smaa_edge_threshold, 0.03f, 0.30f), smaaSteps, smaaSteps * 0.5f, 25.0f };

    // Static keepalive refresh fast path: when an unchanged frame reaches the 5 Hz keepalive tick,
    // reuse the already-computed intermediate target & SMAA weights instead of re-running
    // Step 0 + SMAA Edge + SMAA Weight (~8.8 ms -> ~1.0 ms GPU on BIOS/menus/pause screens).
    const bool reuseCachedPost =
        input.isDuplicateFrame && !lastPresentedBlank_ && lastPresentedTex_ != nil &&
        lastInputSourceTex_ == input.sourceTexture &&
        lastDrawW_ == drawW && lastDrawH_ == drawH &&
        lastPresentedConfigGen_ == curConfigGen &&
        lastPresentedAdaptive_ == input.directAdaptiveSmoothing &&
        std::memcmp(lastInputUvRect_, input.srcUvRect, sizeof(lastInputUvRect_)) == 0 &&
        std::memcmp(lastInputActiveSubRect_, input.activeDisplaySubRect, sizeof(lastInputActiveSubRect_)) == 0 &&
        (!lastPresentedSmaaFused_ || smaaWeightTex_ != nil) &&
        (!wantBloom || bloomA_ != nil) &&
        !willAttemptFi &&
        (activeSlangHook == nullptr);

    id<MTLTexture> cur = input.sourceTexture;
    id<MTLTexture> bloomSrc = cur;
    bool smaaFusedInPresent = false;
    double fiMinDurationSec = 0.0;
    bool fiQuadMode = false;
    bool asyncFiReady = false;
    bool usePingNext = true;

    const bool fullSrcUv =
        (std::fabs(input.srcUvRect[0]) < 1e-5f && std::fabs(input.srcUvRect[1]) < 1e-5f &&
         std::fabs(input.srcUvRect[2] - 1.0f) < 1e-5f && std::fabs(input.srcUvRect[3] - 1.0f) < 1e-5f);
    const bool fullActiveSubRect =
        (std::fabs(input.activeDisplaySubRect[0]) < 1e-5f && std::fabs(input.activeDisplaySubRect[1]) < 1e-5f &&
         std::fabs(input.activeDisplaySubRect[2] - 1.0f) < 1e-5f && std::fabs(input.activeDisplaySubRect[3] - 1.0f) < 1e-5f);
    const bool needPreResolve =
        needWorkTargets && !wantMetalFx && !wantFsr1 &&
        (cur.width != workW || cur.height != workH ||
         !fullSrcUv || !fullActiveSubRect ||
         cur.pixelFormat == MTLPixelFormatA1BGR5Unorm ||
         (input.directAdaptiveSmoothing && float(cur.width) * input.srcUvRect[2] >= 640.0f));

    if (!reuseCachedPost && wantMetalFx) {
        EnsureMetalFXSpatial(input.srcWidth, input.srcHeight, workW, workH, workFmt);
    }
    uint32_t totalWorkPasses = 0u;
    if (wantAsyncFi) {
        if (needPreResolve) totalWorkPasses++;
        if (wantMetalFx) {
            if (metalfxSpatial_) totalWorkPasses++;
        } else if (wantFsr1) {
            totalWorkPasses += (cfg_.sharpness > 0.01f) ? 2u : 1u;
        }
        if (wantOtherPost) totalWorkPasses++;
        if (wantSmaa && !fuseSmaaIntoPresent && smaaEdgeTex_ && smaaWeightTex_ && smaaAreaTex_ && smaaSearchTex_) {
            totalWorkPasses++;
        }
    }
    uint32_t workPassCounter = 0u;
    auto nextDst = [&](bool requiresShaderWrite = false) -> id<MTLTexture> {
        workPassCounter++;
        if (!requiresShaderWrite && wantAsyncFi && totalWorkPasses > 0u &&
            workPassCounter == totalWorkPasses && fiCurrTex_[asyncSnapIdx] != nil) {
            return fiCurrTex_[asyncSnapIdx];
        }
        id<MTLTexture> dst = usePingNext ? pingTex_ : pongTex_;
        usePingNext = !usePingNext;
        return dst;
    };

    if (reuseCachedPost) {
        cur = lastPresentedTex_;
        smaaFusedInPresent = lastPresentedSmaaFused_;
        bloomSrc = wantBloom ? bloomA_ : cur;
    } else {
        if (needWorkTargets) {
            // Ensure previous frame's Present fragment reads of persistent post/SMAA/FI textures
            // complete on Metal 4 before overwriting ping/pong/SMAA/FI targets in CB 1.
            rt_->MarkConsumerBarrierNeeded();
        }
        // Step 0: Lean 4-tap rotated-grid supersampled resolve directly from true hi-res surface
        // into viewport-sized LCC pingTex_ (or fiCurrTex_[asyncSnapIdx] directly when last pass)
        // before running SMAA / CAS / FXAA / Anime4K / CRT / Bloom / Slang.
        if (needPreResolve) {
            const float dstRegionW = std::max(1.0f, float(workW) * input.activeDisplaySubRect[2]);
            const float dstRegionH = std::max(1.0f, float(workH) * input.activeDisplaySubRect[3]);
            const float srcRegionW = float(cur.width) * input.srcUvRect[2];
            const float srcRegionH = float(cur.height) * input.srcUvRect[3];
            const bool wantAdapt = (input.directAdaptiveSmoothing && srcRegionW >= 640.0f);
            const bool ssX = (srcRegionW > dstRegionW * 1.75f);
            const bool ssY = (srcRegionH > dstRegionH * 1.75f);
            const uint8_t ssMode = (ssX && ssY) ? 3u : (ssY ? 2u : (ssX ? 1u : 0u));
            const bool wantHdr = (cfg_.hdr_enabled != 0);
            id<MTLRenderPipelineState> resPso = BuildPreResolvePSO(ssMode, wantAdapt, wantHdr, workFmt);
            id<MTLTexture> resDst = nextDst();
            if (resPso && resDst) {
                PSXPostUniforms ru{};
                ru.src_size = { float(cur.width), float(cur.height),
                                1.0f / std::max(float(cur.width), 1.0f),
                                1.0f / std::max(float(cur.height), 1.0f) };
                ru.dst_size = { dstRegionW, dstRegionH, 1.0f / dstRegionW, 1.0f / dstRegionH };
                ru.viewport_rect = { input.activeDisplaySubRect[0], input.activeDisplaySubRect[1],
                                     input.activeDisplaySubRect[2], input.activeDisplaySubRect[3] };
                ru.src_uv_rect = { input.srcUvRect[0], input.srcUvRect[1],
                                   input.srcUvRect[2], input.srcUvRect[3] };
                ru.adaptive_params = { input.psxTexelStep[0], input.psxTexelStep[1], 0.0f, 0.0f };
                uint32_t resolveFlagsY = 0u;
                if (wantAdapt) resolveFlagsY |= (1u << 3);
                if (ssMode == 3u) resolveFlagsY |= (1u << 4);
                else if (ssMode == 1u) resolveFlagsY |= (1u << 6);
                else if (ssMode == 2u) resolveFlagsY |= (1u << 7);
                ru.flags = { 0u, resolveFlagsY, input.frameIndex, wantHdr ? 1u : 0u };
                {
                    ScopedGpuPass gp(rt_, GpuPassStage::PreResolve);
                    rt_->EncodeFullscreenPass(
                        resPso, resDst,
                        fullActiveSubRect ? MTLLoadActionDontCare : MTLLoadActionClear,
                        MTLClearColorMake(0.0, 0.0, 0.0, 1.0),
                        cur, nil, nil, &ru, sizeof(ru), true,
                        MTLPrimitiveTypeTriangleStrip, 4u, false);
                }
                cur = resDst;
                u.src_size = { float(workW), float(workH),
                               1.0f / std::max(float(workW), 1.0f),
                               1.0f / std::max(float(workH), 1.0f) };
                u.src_uv_rect = { 0.0f, 0.0f, 1.0f, 1.0f };
            }
        }

        // Pass A: MetalFX Spatial Upscaling (MTL4FXSpatialScaler on Metal 4 / MTLFX on Metal 3) OR AMD FSR 1 EASU+RCAS
        if (wantMetalFx) {
            EnsureMetalFXSpatial(input.srcWidth, input.srcHeight, workW, workH, workFmt);
            if (metalfxSpatial_) {
                id<MTLTexture> dst = nextDst(true /* requiresShaderWrite */);
                bool encodedMfx = false;
                if (dst) {
                    ScopedGpuPass gp(rt_, GpuPassStage::MetalFx);
                    encodedMfx = rt_->EncodeMetalFXSpatial(metalfxSpatial_, cur, dst);
                }
                if (encodedMfx) {
                    cur = dst;
                    outStats.metalfxSpatialActive = true;
                    u.src_size = u.dst_size;
                }
            }
        } else if (wantFsr1) {
            id<MTLRenderPipelineState> easuPso = BuildPostPSO(@"psx_quad_vert", @"psx_fsr1_easu_frag", workFmt);
            id<MTLTexture> easuDst = nextDst();
            if (easuPso && easuDst) {
                ScopedGpuPass gp(rt_, GpuPassStage::MetalFx);
                EncodeFullscreenPass(rt_, easuPso, easuDst, cur, nil, nil, u);
                cur = easuDst;
                u.src_size = u.dst_size;

                if (cfg_.sharpness > 0.01f) {
                    id<MTLRenderPipelineState> rcasPso = BuildPostPSO(@"psx_quad_vert", @"psx_rcas_cas_frag", workFmt);
                    id<MTLTexture> rcasDst = nextDst();
                    if (rcasPso && rcasDst) {
                        EncodeFullscreenPass(rt_, rcasPso, rcasDst, cur, nil, nil, u);
                        cur = rcasDst;
                    }
                }
            }
        }

        // Pass B: Standalone Post Filter (CAS / FXAA / Anime4K / CRT)
        if (wantOtherPost) {
            NSString* frag = @"psx_rcas_cas_frag";
            if (cfg_.post_filter == NEO_PS1_POST_FXAA)    frag = @"psx_fxaa_frag";
            if (cfg_.post_filter == NEO_PS1_POST_ANIME4K) frag = @"psx_anime4k_frag";
            if (cfg_.post_filter == NEO_PS1_POST_CRT)     frag = @"psx_crt_frag";
            id<MTLRenderPipelineState> pso = BuildPostPSO(@"psx_quad_vert", frag, workFmt);
            id<MTLTexture> dst = nextDst();
            if (pso && dst) {
                ScopedGpuPass gp(rt_, GpuPassStage::Post);
                EncodeFullscreenPass(rt_, pso, dst, cur, nil, nil, u);
            }
            cur = dst;
        }

        // Pass C: 3-Pass SMAA (MIT AreaTex + SearchTex); when fuseSmaaIntoPresent is true,
        // Pass C3 is fused straight into Pass G (eliminates pongTex_ and 1 full 2868x1320 render pass).
        if (wantSmaa && smaaEdgeTex_ && smaaWeightTex_ && smaaAreaTex_ && smaaSearchTex_) {
            NSString* edgeFrag = (cfg_.smaa_linear_space != 0) ? @"psx_smaa_edge_frag" : @"psx_smaa_edge_srgb_frag";
            id<MTLRenderPipelineState> edgePso   = BuildPostPSO(@"psx_quad_vert", edgeFrag, MTLPixelFormatRG8Unorm);
            id<MTLRenderPipelineState> weightPso = BuildPostPSO(@"psx_quad_vert", @"psx_smaa_weight_frag", MTLPixelFormatRGBA8Unorm);
            if (edgePso) {
                ScopedGpuPass gp(rt_, GpuPassStage::SmaaEdge);
                EncodeFullscreenPass(rt_, edgePso, smaaEdgeTex_, cur, nil, nil, u);
            }
            if (weightPso) {
                ScopedGpuPass gp(rt_, GpuPassStage::SmaaWeight);
                EncodeFullscreenPass(rt_, weightPso, smaaWeightTex_, smaaEdgeTex_, smaaAreaTex_, smaaSearchTex_, u);
            }
            if (fuseSmaaIntoPresent) {
                smaaFusedInPresent = true;
            } else {
                id<MTLRenderPipelineState> blendPso = BuildPostPSO(@"psx_quad_vert", @"psx_smaa_blend_frag", workFmt);
                id<MTLTexture> smaaDst = nextDst();
                if (blendPso && smaaDst) {
                    ScopedGpuPass gp(rt_, GpuPassStage::SmaaBlend);
                    EncodeFullscreenPass(rt_, blendPso, smaaDst, cur, smaaWeightTex_, nil, u);
                }
                cur = smaaDst;
            }
        }

        // Pass D: Optional RewindBox NeoSlangRenderer hook (cross-queue MTLSharedEvent bridged on Metal 4)
        if (activeSlangHook) {
            id<MTLTexture> slangDst = nextDst();
            if (rt_->RunSlangBridgePass(activeSlangHook, activeSlangUserData, cur, slangDst, input.frameIndex)) {
                cur = slangDst;
            }
        }

        // Guarantee an isolated snapshot texture when publishing to the async 120 Hz pacer
        // (zero extra copy when any work pass ran; single lightweight copy only when all post filters are off).
        if (wantAsyncFi && fiCurrTex_[asyncSnapIdx] != nil && cur != fiCurrTex_[asyncSnapIdx]) {
            id<MTLRenderPipelineState> cpPso =
                BuildPreResolvePSO(0u, false, cfg_.hdr_enabled != 0, workFmt);
            if (cpPso) {
                PSXPostUniforms cu{};
                cu.src_size = { float(cur.width), float(cur.height),
                                1.0f / std::max(float(cur.width), 1.0f),
                                1.0f / std::max(float(cur.height), 1.0f) };
                cu.dst_size = { float(workW), float(workH),
                                1.0f / std::max(float(workW), 1.0f),
                                1.0f / std::max(float(workH), 1.0f) };
                cu.viewport_rect = { 0.0f, 0.0f, 1.0f, 1.0f };
                cu.src_uv_rect = u.src_uv_rect;
                cu.flags = { 0u, 0u, input.frameIndex, cfg_.hdr_enabled ? 1u : 0u };
                {
                    ScopedGpuPass gp(rt_, GpuPassStage::PreResolve);
                    rt_->EncodeFullscreenPass(
                        cpPso, fiCurrTex_[asyncSnapIdx],
                        MTLLoadActionDontCare, MTLClearColorMake(0.0, 0.0, 0.0, 1.0),
                        cur, nil, nil, &cu, sizeof(cu), true,
                        MTLPrimitiveTypeTriangleStrip, 4u, false);
                }
                cur = fiCurrTex_[asyncSnapIdx];
                u.src_size = { float(workW), float(workH),
                               1.0f / std::max(float(workW), 1.0f),
                               1.0f / std::max(float(workH), 1.0f) };
                u.src_uv_rect = { 0.0f, 0.0f, 1.0f, 1.0f };
            } else {
                wantAsyncFi = false;
            }
        }

        // Pass E: Optional Separable Bloom
        bloomSrc = cur;
        if (wantBloom && bloomA_ && bloomB_) {
            id<MTLTexture> bloomFinalDst = bloomA_;
            if (wantAsyncFi) {
                const uint32_t bw = (uint32_t)bloomA_.width;
                const uint32_t bh = (uint32_t)bloomA_.height;
                if (!fiBloomTex_[asyncSnapIdx] ||
                    fiBloomTex_[asyncSnapIdx].width != bw ||
                    fiBloomTex_[asyncSnapIdx].height != bh ||
                    fiBloomTex_[asyncSnapIdx].pixelFormat != workFmt) {
                    if (fiBloomTex_[asyncSnapIdx]) {
                        rt_->RetireAllocation(fiBloomTex_[asyncSnapIdx]);
                    }
                    fiBloomTex_[asyncSnapIdx] = CreateTargetTex(
                        rt_, device_, bw, bh, workFmt,
                        MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
                }
                if (fiBloomTex_[asyncSnapIdx]) {
                    bloomFinalDst = fiBloomTex_[asyncSnapIdx];
                }
            }
            id<MTLRenderPipelineState> extPso  = BuildPostPSO(@"psx_quad_vert", @"psx_bloom_extract_frag", workFmt);
            id<MTLRenderPipelineState> blurPso = BuildPostPSO(@"psx_quad_vert", @"psx_bloom_blur_frag", workFmt);
            if (extPso && blurPso) {
                ScopedGpuPass gp(rt_, GpuPassStage::Bloom);
                EncodeFullscreenPass(rt_, extPso, bloomA_, cur, nil, nil, u);

                PSXPostUniforms bu = u;
                bu.src_size = { float(bloomA_.width), float(bloomA_.height),
                                1.0f / float(bloomA_.width), 1.0f / float(bloomA_.height) };
                bu.flags.x = 0u; // Horizontal blur
                EncodeFullscreenPass(rt_, blurPso, bloomB_, bloomA_, nil, nil, bu);
                bu.flags.x = 1u; // Vertical blur
                EncodeFullscreenPass(rt_, blurPso, bloomFinalDst, bloomB_, nil, nil, bu);
                bloomSrc = bloomFinalDst;
            }
        }

        // Pass F: Opt-in iOS 26 MetalFX Frame Interpolation (optical flow + half-res synthesis)
        if (willAttemptFi) {
            const uint32_t fiSnapIdx = wantAsyncFi ? asyncSnapIdx : 0u;
            id<MTLTexture> fiSrcDepth = nil;
            if (input.depthTexture != nil && input.sourceTexture != nil &&
                input.depthTexture.width == input.sourceTexture.width &&
                input.depthTexture.height == input.sourceTexture.height) {
                fiSrcDepth = input.depthTexture;
            }
            const float fullRect[4] = { 0.0f, 0.0f, 1.0f, 1.0f };
            const float* depthActive = (!needPreResolve && wantFsr1) ? fullRect : input.activeDisplaySubRect;
            TryEmitInterpolatedFrame(cur, fiSrcDepth, input.srcUvRect, depthActive,
                                     fiSnapIdx, wantAsyncFi, fiDtSec, fiFrameStep,
                                     input.isPal, outStats, fiMinDurationSec, fiQuadMode, asyncFiReady);
        }
    }

    // Keep reference to last pre-present texture for screenshots & unchanged-frame skip
    const bool usedIntermediate = (cur != input.sourceTexture);
    {
        std::lock_guard<std::mutex> capLk(captureMutex_);
        lastPresentedTex_ = cur;
        if (usedIntermediate) {
            lastPresentedUvRect_[0] = 0.0f; lastPresentedUvRect_[1] = 0.0f;
            lastPresentedUvRect_[2] = 1.0f; lastPresentedUvRect_[3] = 1.0f;
            lastActiveSubRect_[0] = 0.0f; lastActiveSubRect_[1] = 0.0f;
            lastActiveSubRect_[2] = 1.0f; lastActiveSubRect_[3] = 1.0f;
        } else {
            std::memcpy(lastPresentedUvRect_, input.srcUvRect, sizeof(lastPresentedUvRect_));
            std::memcpy(lastActiveSubRect_, input.activeDisplaySubRect, sizeof(lastActiveSubRect_));
        }
    }
    lastInputSourceTex_ = input.sourceTexture;
    lastPresentedBlank_ = false;
    lastDrawW_ = drawW;
    lastDrawH_ = drawH;
    lastPresentedConfigGen_ = curConfigGen;
    lastPresentedAdaptive_ = input.directAdaptiveSmoothing;
    lastPresentedSmaaFused_ = smaaFusedInPresent;
    consecutiveDupSkips_ = 0;
    std::memcpy(lastInputUvRect_, input.srcUvRect, sizeof(lastInputUvRect_));
    std::memcpy(lastInputActiveSubRect_, input.activeDisplaySubRect, sizeof(lastInputActiveSubRect_));

    const bool isNeutralPresent = IsNeutralPresentConfig(cfg_) && !wantBloom;
    auto buildPresentParams = [&](uint32_t dw, uint32_t dh, PSXPostUniforms& puOut,
                                  MTLLoadAction& loadActOut, id<MTLTexture> __strong& auxOut,
                                  bool& leanSmaaOut, bool& leanCopyOut) {
        float vp[4] = { 0.0f, 0.0f, 1.0f, 1.0f };
        ComputeViewportRect(dw, dh, input.contentAspect, cfg_, vp);
        if (!usedIntermediate) {
            // Direct PAL black-border letterboxing: position active surface inside display viewport
            // while MTLLoadActionClear {0,0,0,1} paints borders for free on TBDR!
            vp[0] += vp[2] * lastActiveSubRect_[0];
            vp[1] += vp[3] * lastActiveSubRect_[1];
            vp[2] *= lastActiveSubRect_[2];
            vp[3] *= lastActiveSubRect_[3];
        }
        puOut = u;
        puOut.viewport_rect = { vp[0], vp[1], vp[2], vp[3] };
        puOut.src_uv_rect = { lastPresentedUvRect_[0], lastPresentedUvRect_[1],
                              lastPresentedUvRect_[2], lastPresentedUvRect_[3] };
        puOut.adaptive_params = { input.psxTexelStep[0], input.psxTexelStep[1], 0.0f, 0.0f };
        puOut.src_size = { float(cur.width), float(cur.height),
                           1.0f / std::max(float(cur.width), 1.0f),
                           1.0f / std::max(float(cur.height), 1.0f) };
        const float dstRegionW = std::max(1.0f, float(dw) * vp[2]);
        const float dstRegionH = std::max(1.0f, float(dh) * vp[3]);
        puOut.dst_size = { dstRegionW, dstRegionH, 1.0f / dstRegionW, 1.0f / dstRegionH };

        auxOut = bloomSrc;
        leanSmaaOut = false;
        leanCopyOut = false;
        if (smaaFusedInPresent && smaaWeightTex_) {
            puOut.flags.y |= (1u << 5);
            auxOut = smaaWeightTex_;
            leanSmaaOut = isNeutralPresent;
        } else {
            const float srcRegionW = float(cur.width) * lastPresentedUvRect_[2];
            const float srcRegionH = float(cur.height) * lastPresentedUvRect_[3];
            if (!usedIntermediate && input.directAdaptiveSmoothing && srcRegionW >= 640.0f) {
                puOut.flags.y |= (1u << 3);
            }
            const bool ssX = (srcRegionW > dstRegionW * 1.75f);
            const bool ssY = (srcRegionH > dstRegionH * 1.75f);
            if (ssX && ssY) {
                puOut.flags.y |= (1u << 4);
            } else if (ssX) {
                puOut.flags.y |= (1u << 6);
            } else if (ssY) {
                puOut.flags.y |= (1u << 7);
            }
            constexpr uint32_t kSpecialPresentMask =
                (1u << 3) | (1u << 4) | (1u << 5) | (1u << 6) | (1u << 7);
            leanCopyOut = isNeutralPresent && ((puOut.flags.y & kSpecialPresentMask) == 0u);
        }

        const bool fullDrawableVp =
            (vp[0] <= 1e-5f && vp[1] <= 1e-5f &&
             vp[2] >= 1.0f - 1e-5f && vp[3] >= 1.0f - 1e-5f);
        loadActOut = fullDrawableVp ? MTLLoadActionDontCare : MTLLoadActionClear;
    };

    // Pass G (Async Metal 4 ProMotion 120 Hz path): publish offscreen FI snapshot to the
    // dedicated CADisplayLink pacer and return immediately WITHOUT calling [mainL nextDrawable].
    // The pacer presents 1 single drawable per 8.33 ms VSYNC on presentQ4_, synchronized
    // GPU-to-GPU via MTLSharedEvent — zero EmuThread stall, zero swapchain starvation!
    if (asyncFiReady && wantAsyncFi && extL == nil) {
        MTLPixelFormat dFmt = mainL.pixelFormat;
        if (dFmt == MTLPixelFormatInvalid) dFmt = MTLPixelFormatBGRA8Unorm;
        PSXPostUniforms pu{};
        MTLLoadAction loadAct = MTLLoadActionClear;
        id<MTLTexture> auxTex = nil;
        bool leanSmaa = false;
        bool leanCopy = false;
        buildPresentParams(drawW, drawH, pu, loadAct, auxTex, leanSmaa, leanCopy);

        NSString* qFrag = isNeutralPresent ? @"psx_fi_present_quarter_fast_frag" : @"psx_fi_present_quarter_frag";
        NSString* mFrag = isNeutralPresent ? @"psx_fi_present_cut_fast_frag" : @"psx_fi_present_cut_frag";
        NSString* nFrag = leanCopy ? @"psx_present_copy_fast_frag" : @"psx_present_grade_frag";
        id<MTLRenderPipelineState> qPso = BuildPostPSO(@"psx_present_vert", qFrag, dFmt);
        id<MTLRenderPipelineState> mPso = BuildPostPSO(@"psx_present_vert", mFrag, dFmt);
        id<MTLRenderPipelineState> nPso = BuildPostPSO(@"psx_present_vert", nFrag, dFmt);
        uint64_t readyVal = 0u;
        if (qPso && mPso && nPso && rt_->FlushOffscreenAndSignalFiReady(readyVal)) {

            AsyncFiSnapshot snap{};
            snap.seq = ++asyncPublishSeq_;
            snap.readyEventVal = readyVal;
            snap.configGen = curConfigGen;
            snap.snapIdx = asyncSnapIdx;
            snap.drawW = drawW;
            snap.drawH = drawH;
            snap.targetHz = (cfg_.frame_interp_target_hz >= 100 &&
                             maxDisplayHz_.load(std::memory_order_relaxed) >= 100u)
                ? 120u : 60u;
            snap.adaptiveHalfRate = (snap.targetHz >= 100u && fiRateSteppedTo60_);
            snap.cycleDurationSec = fiDtSec;
            snap.drawableFmt = dFmt;
            snap.loadAct = loadAct;
            snap.hasBloom = wantBloom;
            snap.pu = pu;
            const bool havePrevNative =
                fiHasPublishedCurr_ &&
                (fiLastPublishedSnapIdx_ < kFiSnapCount) &&
                (fiLastPublishedSnapIdx_ != asyncSnapIdx) &&
                (fiCurrTex_[fiLastPublishedSnapIdx_] != nil);
            snap.prevNativeTex = havePrevNative ? fiCurrTex_[fiLastPublishedSnapIdx_] : nil;
            snap.midTex = fiMidTex_[asyncSnapIdx];
            snap.currTex = cur;
            snap.motionTex = fiMotionTex_[asyncSnapIdx];
            snap.confTex = fiConfTex_[asyncSnapIdx];
            snap.bloomTex = bloomSrc;
            snap.sceneCutBuf = fiSceneCutBuf_[asyncSnapIdx];
            snap.quarterPso = qPso;
            snap.midPso = mPso;
            snap.nativePso = nPso;

            {
                std::lock_guard<std::mutex> slk(asyncSnapMutex_);
                asyncSnaps_[asyncSnapIdx] = snap;
                asyncSlotLiveSeq_[asyncSnapIdx].store(snap.seq, std::memory_order_release);
            }
            fiLastPublishedSnapIdx_ = asyncSnapIdx;
            fiHasPublishedCurr_ = (cur == fiCurrTex_[asyncSnapIdx]);
            if (outStats.fiStatus[0] != '\0') {
                std::strncpy(fiLastUniqueStatus_, outStats.fiStatus, sizeof(fiLastUniqueStatus_) - 1);
                fiLastUniqueStatus_[sizeof(fiLastUniqueStatus_) - 1] = '\0';
            }
            fiSnapCursor_ = (asyncSnapIdx + 1u) % kFiSnapCount;
            EnsureAsyncPacerStarted(snap.targetHz);
            asyncLatestSeq_.store(snap.seq, std::memory_order_release);
            asyncPacerEnabled_.store(true, std::memory_order_release);
            outStats.asyncSnapshotPublished = true;
            return;
        }
        // Fallback cleanly to synchronous native present if async flush or PSO build failed
        fiHasPublishedCurr_ = false;
        outStats.fiActive = false;
        outStats.interpolatedCount = 0u;
        std::strncpy(outStats.fiStatus, "bypass:async_publish_failed", sizeof(outStats.fiStatus) - 1);
    }

    if (asyncPacerEnabled_.load(std::memory_order_acquire)) {
        PauseAsyncPacerAndDrain();
    }

    // Pass G (Synchronous path — fi=off, warmup, bypass, AirPlay, Slang, or Metal 3 fallback):
    // Final Color Grading + Fused SMAA Blend / Direct 16x Supersampling + Split-CB Timed FI Mid/Native + HDR/EDR Present
    const uint32_t syncSnap = fiLastSyncSnapIdx_ % kFiSnapCount;
    const bool willEmitDualFi = (outStats.interpolatedCount > 0u) &&
                                fiMidTex_[syncSnap] != nil && fiSceneCutBuf_[syncSnap] != nil &&
                                fiMotionTex_[syncSnap] != nil &&
                                fiMinDurationSec > 0.0 && (extL == nil);
    const bool willEmitQuadFi = willEmitDualFi && fiQuadMode &&
                                fiHalfColor_[fiLastPrevHalfIdx_] != nil &&
                                fiConfTex_[syncSnap] != nil;
    // Reset interpolatedCount before presentToLayer so it records the exact synthesized drawables emitted.
    outStats.interpolatedCount = 0u;

    auto presentToLayer = [&](CAMetalLayer* layer, bool countPrimary) {
        if (!layer) return;
        const bool wantDualFi = countPrimary && willEmitDualFi;
        const bool wantQuadFi = countPrimary && willEmitQuadFi;
        id<CAMetalDrawable> drawable = acquireDrawable(layer);
        if (!drawable || !drawable.texture) {
            if (wantDualFi) {
                outStats.fiActive = false;
                outStats.interpolatedCount = 0u;
                std::strncpy(outStats.fiStatus, "bypass:drawable_busy", sizeof(outStats.fiStatus) - 1);
            }
            return;
        }

        PSXPostUniforms pu{};
        MTLLoadAction loadAct = MTLLoadActionClear;
        id<MTLTexture> auxTex = nil;
        bool useLeanSmaaPresent = false;
        bool useLeanCopyPresent = false;
        const uint32_t dw = (uint32_t)drawable.texture.width;
        const uint32_t dh = (uint32_t)drawable.texture.height;
        buildPresentParams(dw, dh, pu, loadAct, auxTex, useLeanSmaaPresent, useLeanCopyPresent);

        NSString* presentFrag = useLeanSmaaPresent
            ? @"psx_present_smaa_fast_frag"
            : (useLeanCopyPresent ? @"psx_present_copy_fast_frag" : @"psx_present_grade_frag");
        NSString* fiQuarterFrag = isNeutralPresent ? @"psx_fi_present_quarter_fast_frag" : @"psx_fi_present_quarter_frag";
        NSString* fiMidFrag = isNeutralPresent ? @"psx_fi_present_cut_fast_frag" : @"psx_fi_present_cut_frag";
        id<MTLRenderPipelineState> presentPso =
            BuildPostPSO(@"psx_present_vert", presentFrag, drawable.texture.pixelFormat);
        if (!presentPso) return;

        if (wantQuadFi) {
            id<MTLRenderPipelineState> fiQuarterPso =
                BuildPostPSO(@"psx_present_vert", fiQuarterFrag, drawable.texture.pixelFormat);
            id<MTLRenderPipelineState> fiMidPso =
                BuildPostPSO(@"psx_present_vert", fiMidFrag, drawable.texture.pixelFormat);
            if (fiQuarterPso && fiMidPso) {
                id<MTLTexture> bloomTex = wantBloom ? bloomSrc : cur;
                // CB 2: Drawable 1 = quarter-step M_25 (t=0.25 between prev & MetalFX mid), presented IMMEDIATELY
                PSXPostUniforms qPu = pu;
                const float invMvW = 1.0f / std::max(float(fiMotionTex_[syncSnap].width), 1.0f);
                const float invMvH = 1.0f / std::max(float(fiMotionTex_[syncSnap].height), 1.0f);
                qPu.adaptive_params = { 0.25f, 0.25f, 0.75f, 0.5f };
                qPu.smaa_params     = { invMvW, invMvH, 0.0f, 0.0f };
                {
                    ScopedGpuPass gp(rt_, GpuPassStage::Present);
                    rt_->EncodeFullscreenPass(fiQuarterPso, drawable.texture,
                                              loadAct, MTLClearColorMake(0.0, 0.0, 0.0, 1.0),
                                              fiHalfColor_[fiLastPrevHalfIdx_], fiMidTex_[syncSnap], fiMotionTex_[syncSnap],
                                              &qPu, sizeof(qPu), true,
                                              MTLPrimitiveTypeTriangleStrip, 4u, false,
                                              fiSceneCutBuf_[syncSnap], fiConfTex_[syncSnap], bloomTex);
                }
                rt_->QueuePendingDrawable(drawable, 0.0);
                rt_->FlushPresentMidDrawable();
                outStats.presentedCount = 1u;
                outStats.interpolatedCount = 1u;

                // CB 3: Drawable 2 = Apple MetalFX midpoint M_50 (t=0.50), paced +1 VSYNC @ 120 Hz.
                // Second half (M_75 + native F_N) is armed for the immediately following duplicate vblank.
                id<CAMetalDrawable> midDrawable = acquireDrawable(layer);
                if (!midDrawable || !midDrawable.texture) {
                    outStats.fiActive = false;
                    std::strncpy(outStats.fiStatus, "bypass:drawable_busy", sizeof(outStats.fiStatus) - 1);
                    return;
                }
                const uint32_t mdw = (uint32_t)midDrawable.texture.width;
                const uint32_t mdh = (uint32_t)midDrawable.texture.height;
                if (mdw != dw || mdh != dh || midDrawable.texture.pixelFormat != drawable.texture.pixelFormat) {
                    buildPresentParams(mdw, mdh, pu, loadAct, auxTex, useLeanSmaaPresent, useLeanCopyPresent);
                    fiMidPso = BuildPostPSO(@"psx_present_vert", fiMidFrag,
                                            midDrawable.texture.pixelFormat);
                    if (!fiMidPso) {
                        outStats.fiActive = false;
                        return;
                    }
                }
                {
                    ScopedGpuPass gp(rt_, GpuPassStage::Present);
                    rt_->EncodeFullscreenPass(fiMidPso, midDrawable.texture,
                                              loadAct, MTLClearColorMake(0.0, 0.0, 0.0, 1.0),
                                              fiMidTex_[syncSnap], cur, bloomTex,
                                              &pu, sizeof(pu), true,
                                              MTLPrimitiveTypeTriangleStrip, 4u, false,
                                              fiSceneCutBuf_[syncSnap], fiMotionTex_[syncSnap]);
                }
                rt_->QueuePendingDrawableAfterMinDuration(midDrawable, fiMinDurationSec);
                outStats.presentedCount = 2u;
                outStats.interpolatedCount = 2u;
                outStats.fiActive = true;

                // Arm second half (M_75 + native F_N) for the paired duplicate vblank
                fiPendingCurTex_ = cur;
                fiPendingBloomTex_ = bloomTex;
                fiPendingAuxTex_ = auxTex;
                fiPendingSnapIdx_ = syncSnap;
                fiPendingPu_ = pu;
                fiPendingLoadAct_ = loadAct;
                fiPendingUsedIntermediate_ = usedIntermediate;
                fiPendingConfigGen_ = curConfigGen;
                fiPendingDrawW_ = mdw;
                fiPendingDrawH_ = mdh;
                fiPendingMinDurSec_ = fiMinDurationSec;
                fiPendingSecondHalf_ = true;
                return;
            }
            // Fall through to 2x path if quarter PSO was unavailable
        }

        if (wantDualFi) {
            id<MTLRenderPipelineState> fiMidPso =
                BuildPostPSO(@"psx_present_vert", fiMidFrag, drawable.texture.pixelFormat);
            if (fiMidPso) {
                // CB 2: Drawable 1 = synthesized midpoint frame, committed & presented IMMEDIATELY
                // (never held behind Drawable 2 waitForDrawable:!). isFinalDrawable=false emits
                // the Metal 4 post-fragment read-hazard barrier protecting fiMidTex_/cur.
                {
                    ScopedGpuPass gp(rt_, GpuPassStage::Present);
                    rt_->EncodeFullscreenPass(fiMidPso, drawable.texture,
                                              loadAct, MTLClearColorMake(0.0, 0.0, 0.0, 1.0),
                                              fiMidTex_[syncSnap], cur, wantBloom ? bloomSrc : cur,
                                              &pu, sizeof(pu), true,
                                              MTLPrimitiveTypeTriangleStrip, 4u, false,
                                              fiSceneCutBuf_[syncSnap], fiMotionTex_[syncSnap]);
                }
                rt_->QueuePendingDrawable(drawable, 0.0);
                rt_->FlushPresentMidDrawable();
                if (countPrimary) {
                    outStats.presentedCount = 1u;
                    outStats.interpolatedCount = 1u;
                }

                // CB 3: Acquire Drawable 2 AFTER CB 2 is already in flight and present with
                // hardware-relative pacing (presentAfterMinimumDuration: 5 ms @ 120 Hz / 10 ms @ 60 Hz).
                id<CAMetalDrawable> nativeDrawable = acquireDrawable(layer);
                if (!nativeDrawable || !nativeDrawable.texture) {
                    outStats.fiActive = false;
                    std::strncpy(outStats.fiStatus, "bypass:drawable_busy", sizeof(outStats.fiStatus) - 1);
                    return;
                }

                const uint32_t ndw = (uint32_t)nativeDrawable.texture.width;
                const uint32_t ndh = (uint32_t)nativeDrawable.texture.height;
                if (ndw != dw || ndh != dh || nativeDrawable.texture.pixelFormat != drawable.texture.pixelFormat) {
                    buildPresentParams(ndw, ndh, pu, loadAct, auxTex, useLeanSmaaPresent, useLeanCopyPresent);
                    presentFrag = useLeanSmaaPresent
                        ? @"psx_present_smaa_fast_frag"
                        : (useLeanCopyPresent ? @"psx_present_copy_fast_frag" : @"psx_present_grade_frag");
                    presentPso = BuildPostPSO(@"psx_present_vert", presentFrag, nativeDrawable.texture.pixelFormat);
                    if (!presentPso) {
                        outStats.fiActive = false;
                        return;
                    }
                }
                {
                    ScopedGpuPass gp(rt_, GpuPassStage::Present);
                    rt_->EncodeFullscreenPass(presentPso, nativeDrawable.texture,
                                              loadAct, MTLClearColorMake(0.0, 0.0, 0.0, 1.0),
                                              cur, auxTex, nil, &pu, sizeof(pu), true,
                                              MTLPrimitiveTypeTriangleStrip, 4u, false);
                }
                rt_->QueuePendingDrawableAfterMinDuration(nativeDrawable, fiMinDurationSec);
                if (!usedIntermediate) {
                    rt_->SetNextSlotNeedsConsumerBarrier();
                }
                if (countPrimary) {
                    outStats.presentedCount = 2u;
                    outStats.interpolatedCount = 1u;
                }
                return;
            }
            outStats.fiActive = false;
            outStats.interpolatedCount = 0u;
            std::strncpy(outStats.fiStatus, "bypass:mid_pso_missing", sizeof(outStats.fiStatus) - 1);
        }

        {
            ScopedGpuPass gp(rt_, GpuPassStage::Present);
            rt_->EncodeFullscreenPass(presentPso, drawable.texture,
                                      loadAct,
                                      MTLClearColorMake(0.0, 0.0, 0.0, 1.0),
                                      cur, auxTex, nil, &pu, sizeof(pu), true,
                                      MTLPrimitiveTypeTriangleStrip, 4u, false);
        }
        rt_->QueuePendingDrawable(drawable, 0.0);
        if (!usedIntermediate) {
            rt_->SetNextSlotNeedsConsumerBarrier();
        }
        if (countPrimary) outStats.presentedCount = 1u;
    };

    // Submit all offscreen passes (VRAM, raster, scanout/pre-resolve, post, SMAA, bloom, FI)
    // to Metal 4 q4_ BEFORE [CAMetalLayer nextDrawable] so the GPU executes them immediately
    // while the CPU waits for display scanout and only Pass G waits behind waitForDrawable:.
    rt_->FlushOffscreenBeforePresent(willEmitDualFi);

    presentToLayer(mainL, true);
    if (extL) {
        presentToLayer(extL, false);
    }

    if (!input.isDuplicateFrame) {
        if (outStats.fiStatus[0] != '\0') {
            std::strncpy(fiLastUniqueStatus_, outStats.fiStatus, sizeof(fiLastUniqueStatus_) - 1);
            fiLastUniqueStatus_[sizeof(fiLastUniqueStatus_) - 1] = '\0';
        }
        if (outStats.presentedCount > 0u) {
            const double ndMs = std::clamp(double(nextDrawTotalNs) * 1e-6, 0.0, 60.0);
            fiNextDrawEmaMs_ = (fiNextDrawEmaMs_ <= 0.0) ? ndMs : (fiNextDrawEmaMs_ * 0.75 + ndMs * 0.25);
        }
    } else if (fiDupsSinceUnique_ >= 10u) {
        const char* dupStatus = (cfg_.frame_interp_mode == NEO_PS1_FI_OFF) ? "off" : "bypass:duplicate";
        std::strncpy(fiLastUniqueStatus_, dupStatus, sizeof(fiLastUniqueStatus_) - 1);
        fiLastUniqueStatus_[sizeof(fiLastUniqueStatus_) - 1] = '\0';
    }
}

int MetalPresenter::CaptureLastRGBA(uint8_t** outRgba, uint32_t* outW, uint32_t* outH) {
    if (!rt_ || !outRgba || !outW || !outH) return -1;
    std::lock_guard<std::mutex> capLk(captureMutex_);
    id<MTLTexture> srcTex = lastPresentedTex_;
    if (!srcTex) return -1;

    uint32_t w = std::max(1u, uint32_t(std::round(float(srcTex.width) * lastPresentedUvRect_[2])));
    uint32_t h = std::max(1u, uint32_t(std::round(float(srcTex.height) * lastPresentedUvRect_[3])));
    const uint32_t maxCap = std::max(w, h);
    if (maxCap > 2048u) {
        w = std::max(1u, uint32_t((uint64_t(w) * 2048u) / maxCap));
        h = std::max(1u, uint32_t((uint64_t(h) * 2048u) / maxCap));
    }

    // Reuse a persistently tracked staging texture across RewindTranslation OCR captures &
    // screenshots so we never re-allocate ~7.7 MiB or rebuild MTLResidencySet per capture.
    if (!captureStagingTex_ || captureStagingW_ != w || captureStagingH_ != h) {
        if (captureStagingTex_) {
            rt_->RetireAllocation(captureStagingTex_);
            captureStagingTex_ = nil;
        }
        captureStagingTex_ = CreateTargetTex(rt_, device_, w, h, MTLPixelFormatRGBA8Unorm,
                                             MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead,
                                             MTLStorageModeShared);
        captureStagingW_ = captureStagingTex_ ? w : 0u;
        captureStagingH_ = captureStagingTex_ ? h : 0u;
    }
    if (!captureStagingTex_) return -1;

    id<MTLRenderPipelineState> copyPso = BuildPostPSO(@"psx_present_vert", @"psx_preresolve_frag", MTLPixelFormatRGBA8Unorm);
    if (!copyPso) {
        copyPso = BuildPostPSO(@"psx_present_vert", @"psx_present_grade_frag", MTLPixelFormatRGBA8Unorm);
    }
    if (!copyPso) return -1;

    PSXPostUniforms u{};
    u.src_size = { float(srcTex.width), float(srcTex.height),
                   1.0f / std::max(float(srcTex.width), 1.0f),
                   1.0f / std::max(float(srcTex.height), 1.0f) };
    u.dst_size = { float(w), float(h), 1.0f / float(w), 1.0f / float(h) };
    u.viewport_rect = { 0.0f, 0.0f, 1.0f, 1.0f };
    u.src_uv_rect = { lastPresentedUvRect_[0], lastPresentedUvRect_[1],
                      lastPresentedUvRect_[2], lastPresentedUvRect_[3] };
    u.grade_a = { 0.0f, 0.0f, 1.0f, 1.0f };
    u.grade_b = { 1.0f, 0.0f, 0.0f, 0.0f };

    if (!rt_->EncodeAndWaitSyncCopy(copyPso, captureStagingTex_, srcTex, &u, sizeof(u), true)) {
        return -1;
    }

    const size_t rowBytes = size_t(w) * 4u;
    uint8_t* pixels = static_cast<uint8_t*>(malloc(rowBytes * h));
    if (!pixels) return -1;
    [captureStagingTex_ getBytes:pixels bytesPerRow:rowBytes fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
    *outRgba = pixels;
    *outW = w;
    *outH = h;
    return 0;
}

} // namespace BeetleMetal
