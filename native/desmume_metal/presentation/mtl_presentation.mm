// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Native Apple Metal 4 Dual-Screen Presentation Engine + Genuine MetalFX Spatial +
// Genuine Apple MetalFX Frame Interpolation (MTL4FXFrameInterpolator / MTLFXFrameInterpolator).

#import "mtl_presentation.h"

namespace DesmumeMetal {
void SetMetal3DFusedPostEnhanceAllowed(bool allowed);
}

#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <cstring>

// Dedicated high-QoS CADisplayLink thread driving 120 Hz ProMotion presentation
// (1 single drawable per 8.33 ms VSync on presentQueue4_, zero EmuThread blocking).
@interface RBDesmumeMetalDisplayPacer : NSObject {
    DesmumeMetal::MetalPresenter* _presenter;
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
- (instancetype)initWithPresenter:(DesmumeMetal::MetalPresenter*)presenter;
- (void)startWithTargetHz:(uint32_t)targetHz;
- (void)updateTargetHz:(uint32_t)targetHz;
- (void)stop;
@end

@implementation RBDesmumeMetalDisplayPacer

- (instancetype)initWithPresenter:(DesmumeMetal::MetalPresenter*)presenter {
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
    _startedSem = dispatch_semaphore_create(0);
    _stoppedSem = dispatch_semaphore_create(0);
    _thread = [[NSThread alloc] initWithTarget:self selector:@selector(pacerThreadMain) object:nil];
    _thread.qualityOfService = NSQualityOfServiceUserInteractive;
    _thread.name = @"DesmumeMetal.ProMotion120Hz";
    _running = true;
    [_thread start];
    dispatch_semaphore_wait(_startedSem, dispatch_time(DISPATCH_TIME_NOW, 500LL * NSEC_PER_MSEC));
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
        dispatch_semaphore_wait(stopSem, dispatch_time(DISPATCH_TIME_NOW, 1500LL * NSEC_PER_MSEC));
    }
    std::lock_guard<std::mutex> lk(_stateMutex);
    _running = false;
    _thread = nil;
    _startedSem = nil;
    _stoppedSem = nil;
}

- (void)pacerThreadMain {
    @autoreleasepool {
        CFRunLoopRef rl = CFRunLoopGetCurrent();
        {
            std::lock_guard<std::mutex> lk(_stateMutex);
            _runLoop = rl;
            if (_runLoop) CFRetain(_runLoop);
        }
        _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(onDisplayLinkTick:)];
        [self applyPreferredRateToLink:_link targetHz:_desiredHz.load(std::memory_order_acquire)];
        [_link addToRunLoop:[NSRunLoop currentRunLoop] forMode:NSRunLoopCommonModes];
        if (_startedSem) {
            dispatch_semaphore_signal(_startedSem);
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
        if (_stoppedSem) {
            dispatch_semaphore_signal(_stoppedSem);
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

namespace DesmumeMetal {

namespace {

struct NdsPresentUniforms {
    float screenRect[4];
    float srcTexSize[2];
    float dstPixelSize[2];
    uint32_t postFilter;
    float sharpness;
    float saturation;
    float brightness;
    float contrast;
    float gamma;
    uint32_t isRgb555Input;
    uint32_t rotMode;
    uint32_t texFilterMode;
    uint32_t visualTheme;
    uint32_t padU0;
    uint32_t padU1;
};
static_assert(sizeof(NdsPresentUniforms) == 80, "NdsPresentUniforms must match MSL layout");

struct NdsCaptureBlendUniforms {
    uint32_t mode;
    uint32_t srcAIs3DOnly;
    uint32_t srcBIsNative16;
    uint32_t eva;
    uint32_t evb;
    uint32_t pad0;
    uint32_t pad1;
    uint32_t pad2;
};

struct NdsVec2DPlanParams {
    uint32_t alphaOverlay;
    uint32_t softPixels;
    uint32_t texFilterMode;
    uint32_t visualTheme;
};
static_assert(sizeof(NdsVec2DPlanParams) == 16, "NdsVec2DPlanParams must match MSL layout");

struct NdsFusedPostEnhanceParams {
    uint32_t fbWidth;
    uint32_t fbHeight;
    uint32_t shWidth;
    uint32_t shHeight;
    uint32_t useWBuffer;
    uint32_t shadowMode;
    uint32_t aaPreset;
    float    clearDepth;
};

struct NdsFGMatchParams {
    uint32_t cur_w, cur_h;
    uint32_t bx, by;
    uint32_t pred_bx, pred_by;
    uint32_t pred_stride;
    uint32_t pad0;
};

static inline bool IsNeutralColorGrade(const NeoDesmumeMetalGraphicsConfig& cfg) {
    return (std::fabs(cfg.saturation - 1.0f) <= 0.002f) &&
           (std::fabs(cfg.brightness) <= 0.002f) &&
           (std::fabs(cfg.contrast - 1.0f) <= 0.002f) &&
           (std::fabs(cfg.gamma - 1.0f) <= 0.002f);
}

static inline bool IsNeutralPresentFast(const NeoDesmumeMetalGraphicsConfig& cfg) {
    return (cfg.postFilter <= NEO_NDS_POST_BILINEAR) && IsNeutralColorGrade(cfg);
}

static bool IsThermalOrPowerConstrained() {
    NSProcessInfo* info = [NSProcessInfo processInfo];
    if ([info isLowPowerModeEnabled]) return true;
    return [info thermalState] >= NSProcessInfoThermalStateSerious;
}

static id<MTLTexture> MakePrivateTex(id<MTLDevice> dev,
                                     MetalRuntime* rt,
                                     MTLPixelFormat fmt,
                                     uint32_t w,
                                     uint32_t h,
                                     MTLTextureUsage usage,
                                     NSString* label) {
    MTLTextureDescriptor* td =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                           width:std::max(1u, w)
                                                          height:std::max(1u, h)
                                                       mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = usage;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
    if (tex && label) tex.label = label;
    if (tex && rt) rt->TrackResource(tex);
    return tex;
}

static ScreenRectPx FitAspect(float boxX, float boxY, float boxW, float boxH, float aspect) {
    ScreenRectPx r{};
    if (boxW <= 1.0f || boxH <= 1.0f) return r;
    const float boxAspect = boxW / boxH;
    if (boxAspect > aspect) {
        r.h = boxH;
        r.w = boxH * aspect;
        r.x = boxX + (boxW - r.w) * 0.5f;
        r.y = boxY;
    } else {
        r.w = boxW;
        r.h = boxW / aspect;
        r.x = boxX;
        r.y = boxY + (boxH - r.h) * 0.5f;
    }
    r.visible = true;
    return r;
}

} // namespace

MetalPresenter::MetalPresenter(MetalRuntime* runtime,
                               id<MTLLibrary> library,
                               id<MTLBinaryArchive> archive)
    : rt_(runtime),
      device_(runtime ? runtime->Device() : nil),
      library_(library),
      archive_(archive) {
    cfg_.structSize = sizeof(cfg_);
    cfg_.resolutionScale = 4;
    cfg_.layoutMode = NEO_NDS_LAYOUT_AUTO;
    cfg_.postFilter = NEO_NDS_POST_BILINEAR;
    cfg_.sharpness = 0.25f;
    cfg_.saturation = 1.0f;
    cfg_.brightness = 0.0f;
    cfg_.contrast = 1.0f;
    cfg_.gamma = 1.0f;
    cfg_.frameInterpTargetHz = 120;
    for (uint32_t i = 0; i < kFiSnapCount; ++i) {
        asyncSlotLiveSeq_[i].store(0, std::memory_order_relaxed);
        fgSnapConsumedVal_[i].store(0, std::memory_order_relaxed);
    }
}

MetalPresenter::~MetalPresenter() {
    StopAsyncPacer();
    if (rt_) {
        rt_->WaitIdle();
    }
    ReleaseFrameInterpResources();
    for (int i = 0; i < 2; ++i) {
        if (mfxOutTex_[i] && rt_) rt_->UntrackAndDeferRelease(mfxOutTex_[i]);
        mfxOutTex_[i] = nil;
        mfxSpatial_[i] = nil;
        mfxSpatialFence_[i] = nil;
        ReleaseScreenSlot(i);
    }
    for (int s = 0; s < 3; ++s) {
        for (int r = 0; r < 2; ++r) {
            if (directUnderTex_[s][r] && rt_) rt_->UntrackAndDeferRelease(directUnderTex_[s][r]);
            if (directOverTex_[s][r] && rt_) rt_->UntrackAndDeferRelease(directOverTex_[s][r]);
            if (directLineBuf_[s][r] && rt_) rt_->UntrackAndDeferRelease(directLineBuf_[s][r]);
            directUnderTex_[s][r] = nil;
            directOverTex_[s][r] = nil;
            directLineBuf_[s][r] = nil;
        }
    }
    ReleaseDirectPrecompTex(-1);
    ReleaseVec2DPlanTextures();
    InvalidateVramCaptureTargets(true);
    {
        std::lock_guard<std::mutex> clk(captureMutex_);
        lastScreenTex_[0] = nil;
        lastScreenTex_[1] = nil;
        lastScreenW_[0] = lastScreenH_[0] = 0;
        lastScreenW_[1] = lastScreenH_[1] = 0;
        lastScreenIsDirect_[0] = lastScreenIsDirect_[1] = false;
        lastDirectBind_[0] = DirectScreenBinding{};
        lastDirectBind_[1] = DirectScreenBinding{};
    }
}

void MetalPresenter::SetMaxDisplayHz(uint32_t hz) {
    maxDisplayHz_.store(std::max<uint32_t>(60u, hz), std::memory_order_release);
}

void MetalPresenter::SetMainLayer(CAMetalLayer* layer, uint32_t pixelW, uint32_t pixelH, bool isPortrait) {
    const uint32_t newW = std::max(1u, pixelW);
    const uint32_t newH = std::max(1u, pixelH);
    bool layerOrSizeChanged = false;
    {
        std::lock_guard<std::mutex> lk(layerMutex_);
        layerOrSizeChanged = (mainLayer_ != layer) || (surfaceW_ != newW) || (surfaceH_ != newH);
    }
    if (layerOrSizeChanged) {
        PauseAsyncPacerAndDrain();
    }
    CAMetalLayer* prevLayer = nil;
    {
        std::lock_guard<std::mutex> lk(layerMutex_);
        if (mainLayer_ && mainLayer_ != layer) {
            prevLayer = mainLayer_;
        }
        mainLayer_ = layer;
        surfaceW_ = newW;
        surfaceH_ = newH;
        isPortrait_ = isPortrait;
        if (layerOrSizeChanged) {
            layerConfigGen_++;
        }
        if (mainLayer_ && device_) {
            mainLayer_.device = device_;
            mainLayer_.pixelFormat = MTLPixelFormatBGRA8Unorm;
            mainLayer_.framebufferOnly = YES;
            mainLayer_.maximumDrawableCount = 3;
            mainLayer_.drawableSize = CGSizeMake(surfaceW_, surfaceH_);
            if (rt_) rt_->AttachLayerResidency(mainLayer_);
        }
    }
    if (prevLayer && rt_) {
        rt_->DetachLayerResidency(prevLayer);
    }
    fgResetNext_ = true;
}

void MetalPresenter::SetExternalLayer(CAMetalLayer* layer) {
    if (layer != nil) {
        PauseAsyncPacerAndDrain();
    }
    CAMetalLayer* prevLayer = nil;
    {
        std::lock_guard<std::mutex> lk(layerMutex_);
        if (externalLayer_ && externalLayer_ != layer) {
            prevLayer = externalLayer_;
        }
        externalLayer_ = layer;
        if (externalLayer_ && device_) {
            externalLayer_.device = device_;
            externalLayer_.pixelFormat = MTLPixelFormatBGRA8Unorm;
            externalLayer_.framebufferOnly = YES;
            externalLayer_.maximumDrawableCount = 3;
            if (rt_) rt_->AttachLayerResidency(externalLayer_);
        }
    }
    if (prevLayer && rt_) {
        rt_->DetachLayerResidency(prevLayer);
    }
}

void MetalPresenter::ApplyConfig(const NeoDesmumeMetalGraphicsConfig& cfg) {
    std::lock_guard<std::mutex> lk(cfgMutex_);
    const bool fiChanged = (cfg_.frameInterpMode != cfg.frameInterpMode);
    cfg_ = cfg;
    if (fiChanged) {
        fgResetNext_ = true;
    }
}

void MetalPresenter::SetCustomScreenRects(bool enabled,
                                          float topX, float topY, float topW, float topH,
                                          float botX, float botY, float botW, float botH) {
    auto clamp01 = [](float v) -> float {
        return std::isfinite(v) ? std::clamp(v, 0.0f, 1.0f) : 0.0f;
    };
    const float tx = clamp01(topX);
    const float ty = clamp01(topY);
    const float tw = std::min(clamp01(topW), 1.0f - tx);
    const float th = std::min(clamp01(topH), 1.0f - ty);
    const float bx = clamp01(botX);
    const float by = clamp01(botY);
    const float bw = std::min(clamp01(botW), 1.0f - bx);
    const float bh = std::min(clamp01(botH), 1.0f - by);

    std::lock_guard<std::mutex> lk(cfgMutex_);
    const bool changed =
        (customRectsEnabled_ != enabled) ||
        (enabled && (std::fabs(customTopNorm_[0] - tx) > 0.0005f ||
                     std::fabs(customTopNorm_[1] - ty) > 0.0005f ||
                     std::fabs(customTopNorm_[2] - tw) > 0.0005f ||
                     std::fabs(customTopNorm_[3] - th) > 0.0005f ||
                     std::fabs(customBotNorm_[0] - bx) > 0.0005f ||
                     std::fabs(customBotNorm_[1] - by) > 0.0005f ||
                     std::fabs(customBotNorm_[2] - bw) > 0.0005f ||
                     std::fabs(customBotNorm_[3] - bh) > 0.0005f));
    customRectsEnabled_ = enabled;
    customTopNorm_[0] = tx;
    customTopNorm_[1] = ty;
    customTopNorm_[2] = tw;
    customTopNorm_[3] = th;
    customBotNorm_[0] = bx;
    customBotNorm_[1] = by;
    customBotNorm_[2] = bw;
    customBotNorm_[3] = bh;
    if (changed) {
        fgResetNext_ = true;
    }
}

void MetalPresenter::SetTextureFilterMode(uint32_t filterMode, uint32_t visualTheme) {
    const uint32_t clampedFilter =
        (filterMode == NEO_NDS_TEX_FILTER_NATIVE) ? NEO_NDS_TEX_FILTER_NATIVE : NEO_NDS_TEX_FILTER_ANIME4K_HD;
    const uint32_t clampedTheme = (visualTheme >= 1u && visualTheme <= 5u) ? visualTheme : 3u;
    const uint32_t prevFilter = texFilterMode_.exchange(clampedFilter, std::memory_order_relaxed);
    visualTheme_.store(clampedTheme, std::memory_order_relaxed);
    if (prevFilter != clampedFilter) {
        vec2dScreenPlanValid_[0] = false;
        vec2dScreenPlanValid_[1] = false;
    }
}

void MetalPresenter::SetPaused(bool paused) {
    paused_.store(paused, std::memory_order_release);
    if (paused) {
        PauseAsyncPacerAndDrain();
        fgResetNext_ = true;
    }
}

void MetalPresenter::WarmupPipelines() {
    EnsurePipelines();
}

void MetalPresenter::EvictTransientTargets() {
    ReleaseFrameInterpResources();
    ReleaseDirectPrecompTex(-1);
    ReleaseVec2DPlanTextures();
    InvalidateVramCaptureTargets(true);
    for (int i = 0; i < 2; ++i) {
        if (mfxOutTex_[i] && rt_) rt_->UntrackAndDeferRelease(mfxOutTex_[i]);
        mfxOutTex_[i] = nil;
        mfxSpatial_[i] = nil;
        mfxSpatialFence_[i] = nil;
        mfxInW_[i] = mfxInH_[i] = mfxOutW_[i] = mfxOutH_[i] = 0;
        mfxOutValid_[i] = false;
    }
    {
        std::lock_guard<std::mutex> clk(captureMutex_);
        for (int s = 0; s < 2; ++s) {
            lastScreenTex_[s] = nil;
            lastScreenIsDirect_[s] = false;
            lastDirectBind_[s] = DirectScreenBinding{};
        }
    }
}

void MetalPresenter::ReleaseVramCaptureBank(int blockID) {
    if (blockID < 0 || blockID >= 4) return;
    id<MTLTexture> doomedTex = vramCaptureTex_[blockID];
    if (doomedTex) {
        std::lock_guard<std::mutex> clk(captureMutex_);
        for (int s = 0; s < 2; ++s) {
            if (lastDirectBind_[s].tex3D == doomedTex) {
                lastScreenIsDirect_[s] = false;
                lastDirectBind_[s] = DirectScreenBinding{};
            }
        }
    }
    if (vramCaptureTex_[blockID] && rt_) {
        rt_->UntrackAndDeferRelease(vramCaptureTex_[blockID]);
    }
    if (vramNative5551Buf_[blockID] && rt_) {
        rt_->UntrackAndDeferRelease(vramNative5551Buf_[blockID]);
    }
    vramCaptureTex_[blockID] = nil;
    vramNative5551Buf_[blockID] = nil;
    vramCaptureW_[blockID] = 0;
    vramCaptureH_[blockID] = 0;
    vramCaptureTimelineVal_[blockID] = 0;
    vramCaptureIdleFrames_[blockID] = 0;
    vramCaptureHasData_[blockID] = false;
}

void MetalPresenter::ReleaseVramCaptureAux() {
    if (vramCaptureScratchTex_ && rt_) {
        rt_->UntrackAndDeferRelease(vramCaptureScratchTex_);
    }
    vramCaptureScratchTex_ = nil;
    vramCaptureScratchW_ = 0;
    vramCaptureScratchH_ = 0;
    vramCaptureScratchIdleFrames_ = 0;
    for (int i = 0; i < 2; ++i) {
        if (vramSrcBNativeTex_[i] && rt_) {
            rt_->UntrackAndDeferRelease(vramSrcBNativeTex_[i]);
        }
        vramSrcBNativeTex_[i] = nil;
    }
    if (vramSrcBDummyTex_ && rt_) {
        rt_->UntrackAndDeferRelease(vramSrcBDummyTex_);
    }
    vramSrcBDummyTex_ = nil;
    vramSrcBIdleFrames_ = 0;
}

void MetalPresenter::InvalidateVramCaptureTargets(bool releaseTextures) {
    for (int b = 0; b < 4; ++b) {
        vramCaptureHasData_[b] = false;
        vramCaptureTimelineVal_[b] = 0;
        vramCaptureIdleFrames_[b] = 0;
        if (releaseTextures) {
            ReleaseVramCaptureBank(b);
        }
    }
    if (releaseTextures) {
        ReleaseVramCaptureAux();
    }
}

bool MetalPresenter::HasValidVramCaptureTex(int blockID, uint32_t w, uint32_t h) const {
    if (blockID < 0 || blockID >= 4) return false;
    return vramCaptureHasData_[blockID] &&
           vramCaptureTex_[blockID] != nil &&
           vramCaptureW_[blockID] == w &&
           vramCaptureH_[blockID] == h;
}

int MetalPresenter::SyncVramBankToNative(int blockID, bool blocking,
                                         void* dstNative16, void* dstCaptureCopy16) {
    if (blockID < 0 || blockID >= 4 || !dstNative16 || !dstCaptureCopy16) return 0;
    if (!vramCaptureHasData_[blockID] || !vramNative5551Buf_[blockID]) return 0;
    const uint64_t tval = vramCaptureTimelineVal_[blockID];
    if (rt_) {
        if (!blocking) {
            if (!rt_->IsTimelineComplete(tval)) {
                return 0;
            }
        } else {
            rt_->WaitTimelineValue(tval, 250u);
        }
    }
    constexpr size_t kLineBytes = 256u * sizeof(uint16_t);
    constexpr size_t kNativeBytes = 192u * kLineBytes;
    const uint8_t* src = static_cast<const uint8_t*>(vramNative5551Buf_[blockID].contents);
    if (!src) return 0;
    uint8_t* dstN = static_cast<uint8_t*>(dstNative16);
    uint8_t* dstC = static_cast<uint8_t*>(dstCaptureCopy16);
    // Fast path: ARM9 did not modify this VRAM bank since the GPU capture was scheduled.
    if (std::memcmp(dstN, dstC, kNativeBytes) == 0) {
        std::memcpy(dstN, src, kNativeBytes);
        std::memcpy(dstC, src, kNativeBytes);
        return 1;
    }
    // Slow path: preserve any scanlines overwritten by ARM9 CPU/DMA while syncing untouched lines.
    for (size_t y = 0; y < 192u; ++y) {
        const size_t off = y * kLineBytes;
        if (std::memcmp(dstN + off, dstC + off, kLineBytes) == 0) {
            std::memcpy(dstN + off, src + off, kLineBytes);
            std::memcpy(dstC + off, src + off, kLineBytes);
        } else {
            std::memcpy(dstC + off, dstN + off, kLineBytes);
        }
    }
    return 2;
}

void MetalPresenter::ComputeLayout(uint32_t surfW, uint32_t surfH, bool isPortrait,
                                   const NeoDesmumeMetalGraphicsConfig& cfg,
                                   ScreenRectPx& outTop, ScreenRectPx& outBottom,
                                   bool useCustomRects,
                                   const float* customTopNorm,
                                   const float* customBotNorm,
                                   uint32_t* outRotMode) const {
    if (outRotMode) *outRotMode = 0u;
    const float W = float(std::max(1u, surfW));
    const float H = float(std::max(1u, surfH));
    constexpr float kNdsAspect = 256.0f / 192.0f; // 4:3
    constexpr float kBookAspect = 192.0f / 256.0f; // 3:4 rotated 90 deg

    if (useCustomRects && customTopNorm && customBotNorm) {
        ScreenRectPx primary{};
        ScreenRectPx secondary{};
        if (customTopNorm[2] > 0.005f && customTopNorm[3] > 0.005f) {
            primary = {customTopNorm[0] * W, customTopNorm[1] * H,
                       customTopNorm[2] * W, customTopNorm[3] * H, true};
        }
        if (customBotNorm[2] > 0.005f && customBotNorm[3] > 0.005f) {
            secondary = {customBotNorm[0] * W, customBotNorm[1] * H,
                         customBotNorm[2] * W, customBotNorm[3] * H, true};
        }
        if (primary.visible || secondary.visible) {
            if (cfg.swapScreens) {
                outTop = secondary;
                outBottom = primary;
            } else {
                outTop = primary;
                outBottom = secondary;
            }
            return;
        }
    }

    uint32_t mode = cfg.layoutMode;
    if (mode == NEO_NDS_LAYOUT_AUTO) {
        mode = isPortrait ? NEO_NDS_LAYOUT_STACKED : NEO_NDS_LAYOUT_SIDE_BY_SIDE;
    }

    const float gapPx = std::clamp(float(cfg.screenGap), 0.0f, 96.0f) * (std::min(W, H) / 384.0f);

    ScreenRectPx primary{};
    ScreenRectPx secondary{};

    switch (mode) {
        case NEO_NDS_LAYOUT_TOP_ONLY:
            primary = FitAspect(0.0f, 0.0f, W, H, kNdsAspect);
            secondary.visible = false;
            break;

        case NEO_NDS_LAYOUT_BOTTOM_ONLY:
            primary.visible = false;
            secondary = FitAspect(0.0f, 0.0f, W, H, kNdsAspect);
            break;

        case NEO_NDS_LAYOUT_SIDE_BY_SIDE: {
            const float availW = std::max(2.0f, W - gapPx);
            const float halfW = availW * 0.5f;
            float sW = halfW;
            float sH = sW / kNdsAspect;
            if (sH > H) {
                sH = H;
                sW = sH * kNdsAspect;
            }
            const float totalW = sW * 2.0f + gapPx;
            const float startX = (W - totalW) * 0.5f;
            const float startY = (H - sH) * 0.5f;
            primary   = {startX, startY, sW, sH, true};
            secondary = {startX + sW + gapPx, startY, sW, sH, true};
            break;
        }

        case NEO_NDS_LAYOUT_LARGE_TOP: {
            // Hybrid: Primary screen gets ~72% width on left, secondary on right (bottom-aligned or centered)
            const float availW = std::max(2.0f, W - gapPx);
            const float leftRatio = 0.72f;
            const float rightRatio = 1.0f - leftRatio;
            float pW = availW * leftRatio;
            float pH = pW / kNdsAspect;
            if (pH > H) {
                pH = H;
                pW = pH * kNdsAspect;
            }
            float sW = std::min(availW - pW, availW * rightRatio);
            float sH = sW / kNdsAspect;
            if (sH > pH) {
                sH = pH;
                sW = sH * kNdsAspect;
            }
            const float totalW = pW + gapPx + sW;
            const float startX = (W - totalW) * 0.5f;
            const float pY = (H - pH) * 0.5f;
            const float sY = pY + (pH - sH) * 0.5f;
            primary   = {startX, pY, pW, pH, true};
            secondary = {startX + pW + gapPx, sY, sW, sH, true};
            break;
        }

        case NEO_NDS_LAYOUT_BOOK_LEFT:
        case NEO_NDS_LAYOUT_BOOK_RIGHT: {
            // Vertical Book Mode (Hotel Dusk, Brain Age, Rhythm Paradise):
            // Both DS screens rotated 90 deg side-by-side (each 3:4 aspect).
            // BOOK_LEFT (90 deg CCW): Top on left, Bottom (touch) on right.
            // BOOK_RIGHT (90 deg CW): Bottom (touch) on left, Top on right.
            if (outRotMode) {
                *outRotMode = (mode == NEO_NDS_LAYOUT_BOOK_LEFT) ? 1u : 2u;
            }
            const float availW = std::max(2.0f, W - gapPx);
            const float halfW = availW * 0.5f;
            float sW = halfW;
            float sH = sW / kBookAspect;
            if (sH > H) {
                sH = H;
                sW = sH * kBookAspect;
            }
            const float totalW = sW * 2.0f + gapPx;
            const float startX = (W - totalW) * 0.5f;
            const float startY = (H - sH) * 0.5f;
            const ScreenRectPx leftRect  = {startX, startY, sW, sH, true};
            const ScreenRectPx rightRect = {startX + sW + gapPx, startY, sW, sH, true};
            if (mode == NEO_NDS_LAYOUT_BOOK_LEFT) {
                primary = leftRect;
                secondary = rightRect;
            } else {
                primary = rightRect;
                secondary = leftRect;
            }
            break;
        }

        case NEO_NDS_LAYOUT_STACKED:
        default: {
            // In portrait, keep both stacked DS screens in the upper portion so virtual controls
            // sit cleanly underneath if shown; in landscape, center vertically.
            const float usableH = isPortrait ? (H * 0.72f) : H;
            const float availH = std::max(2.0f, usableH - gapPx);
            float sH = availH * 0.5f;
            float sW = sH * kNdsAspect;
            if (sW > W) {
                sW = W;
                sH = sW / kNdsAspect;
            }
            const float totalH = sH * 2.0f + gapPx;
            const float startX = (W - sW) * 0.5f;
            const float startY = isPortrait ? 0.0f : ((H - totalH) * 0.5f);
            primary   = {startX, startY, sW, sH, true};
            secondary = {startX, startY + sH + gapPx, sW, sH, true};
            break;
        }
    }

    if (cfg.swapScreens) {
        outTop = secondary;
        outBottom = primary;
    } else {
        outTop = primary;
        outBottom = secondary;
    }
}

bool MetalPresenter::MapViewPointToTouch(float viewX, float viewY, float viewW, float viewH,
                                         uint16_t& outDsX, uint16_t& outDsY) const {
    if (viewW <= 1.0f || viewH <= 1.0f) return false;
    ScreenRectPx bot{};
    uint32_t surfW = 1, surfH = 1;
    uint32_t rotMode = 0u;
    {
        std::lock_guard<std::mutex> lk(layerMutex_);
        bot = lastBottomRect_;
        surfW = surfaceW_;
        surfH = surfaceH_;
        rotMode = lastRotMode_;
    }
    if (!bot.visible || bot.w <= 1.0f || bot.h <= 1.0f) return false;

    const float px = (viewX / viewW) * float(surfW);
    const float py = (viewY / viewH) * float(surfH);
    if (px < bot.x || px > (bot.x + bot.w) || py < bot.y || py > (bot.y + bot.h)) {
        return false;
    }

    const float nx = std::clamp((px - bot.x) / bot.w, 0.0f, 1.0f);
    const float ny = std::clamp((py - bot.y) / bot.h, 0.0f, 1.0f);
    float dsU = nx;
    float dsV = ny;
    if (rotMode == 1u) {
        // Exact inverse of 90 deg CCW vertex UV transform (u = 1 - cy, v = cx)
        dsU = 1.0f - ny;
        dsV = nx;
    } else if (rotMode == 2u) {
        // Exact inverse of 90 deg CW vertex UV transform (u = cy, v = 1 - cx)
        dsU = ny;
        dsV = 1.0f - nx;
    }
    outDsX = uint16_t(std::clamp(int(std::lround(dsU * 255.0f)), 0, 255));
    outDsY = uint16_t(std::clamp(int(std::lround(dsV * 191.0f)), 0, 191));
    return true;
}

bool MetalPresenter::EnsurePipelines() {
    if (pipelinesInit_) return presentPso_ != nil;
    pipelinesInit_ = true;
    if (!device_ || !library_ || !rt_) return false;

    NSError* err = nil;
    auto makeRenderFmt = [&](NSString* vName, NSString* fName, MTLPixelFormat fmt) -> id<MTLRenderPipelineState> {
        id<MTLFunction> vf = [library_ newFunctionWithName:vName];
        id<MTLFunction> ff = [library_ newFunctionWithName:fName];
        if (!vf || !ff) return nil;
        MTLRenderPipelineDescriptor* desc = [MTLRenderPipelineDescriptor new];
        desc.vertexFunction = vf;
        desc.fragmentFunction = ff;
        desc.colorAttachments[0].pixelFormat = fmt;
        return rt_->NewRenderPSO(desc, archive_, &err);
    };

    auto makeCompute = [&](NSString* name) -> id<MTLComputePipelineState> {
        id<MTLFunction> fn = [library_ newFunctionWithName:name];
        if (!fn) return nil;
        return rt_->NewComputePSO(fn, archive_, &err);
    };

    presentPso_                = makeRenderFmt(@"nds_present_vertex", @"nds_present_fragment", MTLPixelFormatBGRA8Unorm);
    presentFastPso_            = makeRenderFmt(@"nds_present_vertex", @"nds_present_copy_fast_fragment", MTLPixelFormatBGRA8Unorm);
    presentVec2DFastPso_       = makeRenderFmt(@"nds_present_vertex", @"nds_present_vector2d_fast_fragment", MTLPixelFormatBGRA8Unorm);
    presentVec2DPlanPso_       = makeRenderFmt(@"nds_present_vertex", @"nds_present_vector2d_plan_fragment", MTLPixelFormatBGRA8Unorm);
    directPresentPso_          = makeRenderFmt(@"nds_present_vertex", @"nds_present_direct3d_fragment", MTLPixelFormatBGRA8Unorm);
    directPresentFastPso_      = makeRenderFmt(@"nds_present_vertex", @"nds_present_direct3d_fast_fragment", MTLPixelFormatBGRA8Unorm);
    directPresentBaseVec2DPso_ = makeRenderFmt(@"nds_present_vertex", @"nds_present_direct3d_base_vec2d_fragment", MTLPixelFormatBGRA8Unorm);
    directPresentOverVec2DPso_ = makeRenderFmt(@"nds_present_vertex", @"nds_present_direct3d_over_vec2d_fragment", MTLPixelFormatBGRA8Unorm);
    directPresentBaseVec2DPlanPso_ = makeRenderFmt(@"nds_present_vertex", @"nds_present_direct3d_base_vec2d_plan_fragment", MTLPixelFormatBGRA8Unorm);
    directPresentBaseVec2DPlanEnhPso_ = makeRenderFmt(@"nds_present_vertex", @"nds_present_direct3d_base_vec2d_plan_enh_fragment", MTLPixelFormatBGRA8Unorm);
    directPresentOverVec2DPlanPso_ = makeRenderFmt(@"nds_present_vertex", @"nds_present_direct3d_over_vec2d_plan_fragment", MTLPixelFormatBGRA8Unorm);
    vec2dPlanPso_              = makeCompute(@"nds_vec2d_plan_kernel");
    directPrecompPso_          = makeRenderFmt(@"nds_present_vertex", @"nds_present_direct3d_fast_fragment", MTLPixelFormatRGBA8Unorm);
    directPrecompFilterPso_ = makeRenderFmt(@"nds_present_vertex", @"nds_present_direct3d_fragment", MTLPixelFormatRGBA8Unorm);
    if (!directPrecompPso_) {
        directPrecompPso_ = directPrecompFilterPso_;
    }
    capture3DCopyPso_ = makeRenderFmt(@"nds_present_vertex", @"nds_capture_3d_copy_fragment", MTLPixelFormatRGBA8Unorm);
    captureBlendPso_  = makeRenderFmt(@"nds_present_vertex", @"nds_capture_blend_fragment", MTLPixelFormatRGBA8Unorm);
    vramReduce5551Pso_ = makeCompute(@"nds_vram_reduce_5551");
    fgCopyPso_        = makeRenderFmt(@"nds_fg_copy_vertex", @"nds_fg_copy_fragment", MTLPixelFormatBGRA8Unorm);
    fgCopyCutPso_     = makeRenderFmt(@"nds_fg_copy_vertex", @"nds_fg_copy_cut_fragment", MTLPixelFormatBGRA8Unorm);
    fgLumaPso_        = makeCompute(@"nds_fg_luma_pyramid");
    fgCoarsePso_      = makeCompute(@"nds_fg_block_match_coarse");
    fgFinePso_        = makeCompute(@"nds_fg_block_match_fine");
    fgUpsamplePso_    = makeCompute(@"nds_fg_upsample_mv");
    return presentPso_ != nil;
}

bool MetalPresenter::EnsureDirectUploadRing(int ringSlot) {
    if (ringSlot < 0 || ringSlot >= 3) return false;
    if (directUnderTex_[ringSlot][0] && directUnderTex_[ringSlot][1] &&
        directOverTex_[ringSlot][0] && directOverTex_[ringSlot][1] &&
        directLineBuf_[ringSlot][0] && directLineBuf_[ringSlot][1]) {
        return true;
    }
    if (!device_) return false;
    MTLTextureDescriptor* td =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                           width:256
                                                          height:192
                                                       mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead;
    for (int r = 0; r < 2; ++r) {
        if (!directUnderTex_[ringSlot][r]) {
            directUnderTex_[ringSlot][r] = [device_ newTextureWithDescriptor:td];
            if (directUnderTex_[ringSlot][r]) {
                directUnderTex_[ringSlot][r].label =
                    [NSString stringWithFormat:@"DesmumeMetal.DirectUnder.%d.%d", ringSlot, r];
                if (rt_) rt_->TrackResource(directUnderTex_[ringSlot][r]);
            }
        }
        if (!directOverTex_[ringSlot][r]) {
            directOverTex_[ringSlot][r] = [device_ newTextureWithDescriptor:td];
            if (directOverTex_[ringSlot][r]) {
                directOverTex_[ringSlot][r].label =
                    [NSString stringWithFormat:@"DesmumeMetal.DirectOver.%d.%d", ringSlot, r];
                if (rt_) rt_->TrackResource(directOverTex_[ringSlot][r]);
            }
        }
        if (!directLineBuf_[ringSlot][r]) {
            directLineBuf_[ringSlot][r] = [device_
                newBufferWithLength:(192u * 8u)
                            options:MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined];
            if (directLineBuf_[ringSlot][r]) {
                directLineBuf_[ringSlot][r].label =
                    [NSString stringWithFormat:@"DesmumeMetal.DirectLines.%d.%d", ringSlot, r];
                if (rt_) rt_->TrackResource(directLineBuf_[ringSlot][r]);
            }
        }
        if (!directUnderTex_[ringSlot][r] || !directOverTex_[ringSlot][r] || !directLineBuf_[ringSlot][r]) {
            return false;
        }
    }
    return true;
}

MetalPresenter::DirectScreenBinding MetalPresenter::UploadDirectPlanes(int ringSlot,
                                                                       id<MTLTexture> tex3D,
                                                                       uint32_t w,
                                                                       uint32_t h,
                                                                       const uint32_t* underRgba,
                                                                       const uint32_t* overRgba,
                                                                       const void* line3D) {
    DirectScreenBinding bind{};
    if (ringSlot < 0 || ringSlot >= 3 || !tex3D || !underRgba || !overRgba || !line3D ||
        !EnsureDirectUploadRing(ringSlot)) {
        return bind;
    }
    const uint32_t r = directRingIdx_[ringSlot];
    directRingIdx_[ringSlot] ^= 1u;

    [directUnderTex_[ringSlot][r] replaceRegion:MTLRegionMake2D(0, 0, 256, 192)
                                    mipmapLevel:0
                                      withBytes:underRgba
                                    bytesPerRow:256u * 4u];
    [directOverTex_[ringSlot][r] replaceRegion:MTLRegionMake2D(0, 0, 256, 192)
                                   mipmapLevel:0
                                     withBytes:overRgba
                                   bytesPerRow:256u * 4u];
    std::memcpy(directLineBuf_[ringSlot][r].contents, line3D, 192u * 8u);

    bind.active = true;
    bind.tex3D = tex3D;
    bind.underTex = directUnderTex_[ringSlot][r];
    bind.overTex = directOverTex_[ringSlot][r];
    bind.lineBuf = directLineBuf_[ringSlot][r];
    bind.width3D = w;
    bind.height3D = h;
    bind.ringIdx = r;
    return bind;
}

id<MTLTexture> MetalPresenter::EnsureDirectPrecompTex(int slot, uint32_t w, uint32_t h) {
    if (slot < 0 || slot > 1 || !device_ || w == 0 || h == 0) return nil;
    if (directPrecompTex_[slot] && directPrecompW_[slot] == w && directPrecompH_[slot] == h) {
        return directPrecompTex_[slot];
    }
    ReleaseDirectPrecompTex(slot);
    directPrecompTex_[slot] = MakePrivateTex(
        device_, rt_, MTLPixelFormatRGBA8Unorm, w, h,
        MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead,
        slot == 0 ? @"DesmumeMetal.DirectPrecomp.Top" : @"DesmumeMetal.DirectPrecomp.Bot");
    if (directPrecompTex_[slot]) {
        directPrecompW_[slot] = w;
        directPrecompH_[slot] = h;
    }
    return directPrecompTex_[slot];
}

void MetalPresenter::ReleaseDirectPrecompTex(int slot) {
    const int begin = (slot < 0) ? 0 : slot;
    const int end = (slot < 0) ? 1 : slot;
    for (int s = begin; s <= end; ++s) {
        if (s < 0 || s > 1) continue;
        if (directPrecompTex_[s] && rt_) {
            rt_->UntrackAndDeferRelease(directPrecompTex_[s]);
        }
        directPrecompTex_[s] = nil;
        directPrecompW_[s] = 0;
        directPrecompH_[s] = 0;
    }
}

id<MTLTexture> MetalPresenter::EnsureVec2DPlanTex(id<MTLTexture> __strong& slotTex, NSString* label) {
    if (slotTex) return slotTex;
    if (!device_) return nil;
    slotTex = MakePrivateTex(
        device_, rt_, MTLPixelFormatR16Uint, 512u, 384u,
        MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, label);
    return slotTex;
}

void MetalPresenter::ReleaseVec2DPlanTextures() {
    auto rel = [&](id<MTLTexture> __strong& t) {
        if (t && rt_) rt_->UntrackAndDeferRelease(t);
        t = nil;
    };
    for (int s = 0; s < 2; ++s) {
        for (int r = 0; r < 2; ++r) {
            rel(vec2dDirectUnderPlanTex_[s][r]);
            rel(vec2dDirectOverPlanTex_[s][r]);
            rel(vec2dScreenPlanTex_[s][r]);
        }
        vec2dScreenPlanRing_[s] = 0;
        vec2dScreenPlanSrc_[s] = nil;
        vec2dScreenPlanSoft_[s] = false;
        vec2dScreenPlanValid_[s] = false;
    }
}

bool MetalPresenter::EncodeVec2DPlanPass(FramePacket& pkt,
                                         DirectScreenBinding* directBinds,
                                         id<MTLTexture> topSrc, bool topChanged, bool topUsePlan,
                                         id<MTLTexture> botSrc, bool botChanged, bool botUsePlan,
                                         bool softPixels,
                                         id<MTLTexture> __strong& outTopPlan,
                                         id<MTLTexture> __strong& outBotPlan) {
    outTopPlan = nil;
    outBotPlan = nil;
    if (!vec2dPlanPso_ || !rt_) return false;

    struct PlanJob {
        id<MTLTexture> srcTex = nil;
        id<MTLTexture> dstPlan = nil;
        uint32_t alphaOverlay = 0;
    };
    PlanJob jobs[4];
    int jobCount = 0;

    id<MTLTexture> srcs[2] = {topSrc, botSrc};
    const bool changed[2] = {topChanged, botChanged};
    const bool want[2] = {topUsePlan, botUsePlan};
    id<MTLTexture> __strong* outs[2] = {&outTopPlan, &outBotPlan};

    const uint32_t effTexFilter = texFilterMode_.load(std::memory_order_relaxed);
    const uint32_t effTheme = visualTheme_.load(std::memory_order_relaxed);
    const bool effSoftPixels = softPixels && (effTexFilter != NEO_NDS_TEX_FILTER_NATIVE);

    for (int s = 0; s < 2; ++s) {
        if (directBinds) {
            directBinds[s].underPlanTex = nil;
            directBinds[s].overPlanTex = nil;
        }
        if (!want[s]) continue;
        if (directBinds && directBinds[s].active && directBinds[s].underTex && directBinds[s].overTex) {
            const uint32_t r = directBinds[s].ringIdx & 1u;
            id<MTLTexture> uPlan = EnsureVec2DPlanTex(
                vec2dDirectUnderPlanTex_[s][r],
                [NSString stringWithFormat:@"DesmumeMetal.Vec2DPlan.Under.%d.%u", s, r]);
            id<MTLTexture> oPlan = EnsureVec2DPlanTex(
                vec2dDirectOverPlanTex_[s][r],
                [NSString stringWithFormat:@"DesmumeMetal.Vec2DPlan.Over.%d.%u", s, r]);
            if (uPlan && oPlan) {
                directBinds[s].underPlanTex = uPlan;
                directBinds[s].overPlanTex = oPlan;
                jobs[jobCount++] = {directBinds[s].underTex, uPlan, 0u};
                jobs[jobCount++] = {directBinds[s].overTex, oPlan, 1u};
            }
        } else if (srcs[s] && srcs[s].width == 256u && srcs[s].height == 192u) {
            const bool needUpdate = !vec2dScreenPlanValid_[s] || changed[s] ||
                                    vec2dScreenPlanSrc_[s] != srcs[s] ||
                                    vec2dScreenPlanSoft_[s] != effSoftPixels ||
                                    vec2dScreenPlanFilter_[s] != effTexFilter;
            if (needUpdate) {
                const uint32_t nextRing = vec2dScreenPlanValid_[s] ? (vec2dScreenPlanRing_[s] ^ 1u) : 0u;
                id<MTLTexture> pTex = EnsureVec2DPlanTex(
                    vec2dScreenPlanTex_[s][nextRing],
                    [NSString stringWithFormat:@"DesmumeMetal.Vec2DPlan.Scr.%d.%u", s, nextRing]);
                if (pTex) {
                    vec2dScreenPlanRing_[s] = nextRing;
                    vec2dScreenPlanSrc_[s] = srcs[s];
                    vec2dScreenPlanSoft_[s] = effSoftPixels;
                    vec2dScreenPlanFilter_[s] = effTexFilter;
                    vec2dScreenPlanValid_[s] = true;
                    jobs[jobCount++] = {srcs[s], pTex, 0u};
                }
            }
            if (vec2dScreenPlanValid_[s]) {
                *outs[s] = vec2dScreenPlanTex_[s][vec2dScreenPlanRing_[s]];
            }
        }
    }

    if (jobCount == 0) return false;
    diagVec2DJobs_.fetch_add(uint32_t(jobCount), std::memory_order_relaxed);
    const MTLSize groups = MTLSizeMake(512u / 16u, 384u / 16u, 1u);
    const MTLSize tg = MTLSizeMake(16u, 16u, 1u);

#if DM_HAS_METAL4_SDK
    if (pkt.useMetal4 && pkt.m4CmdBuf) {
        if (@available(iOS 26.0, *)) {
            id<MTL4ComputeCommandEncoder> enc =
                [static_cast<id<MTL4CommandBuffer>>(pkt.m4CmdBuf) computeCommandEncoder];
            if (!enc) return false;
            enc.label = @"DesmumeMetal.Vec2DPlan4";
            id<MTL4ArgumentTable> tc = pkt.m4ArgTableC;
            [enc setArgumentTable:tc];
            [enc setComputePipelineState:vec2dPlanPso_];
            for (int i = 0; i < jobCount; ++i) {
                NdsVec2DPlanParams pp{jobs[i].alphaOverlay, effSoftPixels ? 1u : 0u, effTexFilter, effTheme};
                UniformSlice sl = rt_->AllocUniform(pkt.slotIndex, sizeof(pp));
                if (!sl.cpuPtr) continue;
                std::memcpy(sl.cpuPtr, &pp, sizeof(pp));
                [tc setTexture:jobs[i].srcTex.gpuResourceID atIndex:0];
                [tc setTexture:jobs[i].dstPlan.gpuResourceID atIndex:1];
                [tc setAddress:sl.gpuAddress atIndex:0];
                [enc dispatchThreadgroups:groups threadsPerThreadgroup:tg];
            }
            [enc barrierAfterStages:MTLStageDispatch
                  beforeQueueStages:MTLStageFragment
                  visibilityOptions:MTL4VisibilityOptionDevice];
            [enc endEncoding];
            return true;
        }
    }
#endif
    if (pkt.m3CmdBuf) {
        id<MTLComputeCommandEncoder> enc = [pkt.m3CmdBuf computeCommandEncoder];
        if (!enc) return false;
        enc.label = @"DesmumeMetal.Vec2DPlan3";
        [enc setComputePipelineState:vec2dPlanPso_];
        for (int i = 0; i < jobCount; ++i) {
            NdsVec2DPlanParams pp{jobs[i].alphaOverlay, effSoftPixels ? 1u : 0u, effTexFilter, effTheme};
            [enc setTexture:jobs[i].srcTex atIndex:0];
            [enc setTexture:jobs[i].dstPlan atIndex:1];
            [enc setBytes:&pp length:sizeof(pp) atIndex:0];
            [enc dispatchThreadgroups:groups threadsPerThreadgroup:tg];
        }
        [enc endEncoding];
        return true;
    }
    return false;
}

void MetalPresenter::EncodeDirectPrecompPass(FramePacket& pkt,
                                             id<MTLTexture> dstTex,
                                             const DirectScreenBinding& bind,
                                             bool ignoreMasterBrightness,
                                             bool barrierBeforeFragment,
                                             uint32_t postFilter) {
    if (!dstTex || !bind.active || !bind.tex3D || !bind.underTex || !bind.overTex || !bind.lineBuf ||
        !directPrecompPso_) {
        return;
    }
    const bool apply2DFilter = !ignoreMasterBrightness &&
                               (postFilter >= NEO_NDS_POST_2D_SHARP) &&
                               (directPrecompFilterPso_ != nil);
    // Avoid double-softening 3D when postFilter == HD_SMOOTH (EncodeComposePass softens 3D once after MetalFX Spatial).
    const uint32_t preFilter = apply2DFilter
                                   ? ((postFilter == NEO_NDS_POST_HD_SMOOTH) ? NEO_NDS_POST_SMOOTH_TEXT : postFilter)
                                   : 0u;
    id<MTLRenderPipelineState> activePso = apply2DFilter ? directPrecompFilterPso_ : directPrecompPso_;

    NdsPresentUniforms u{};
    u.screenRect[0] = -1.0f;
    u.screenRect[1] = -1.0f;
    u.screenRect[2] = 2.0f;
    u.screenRect[3] = 2.0f;
    u.srcTexSize[0] = float(bind.width3D);
    u.srcTexSize[1] = float(bind.height3D);
    u.dstPixelSize[0] = float(dstTex.width);
    u.dstPixelSize[1] = float(dstTex.height);
    u.postFilter = preFilter;
    u.sharpness = 0.0f;
    u.saturation = 1.0f;
    u.brightness = 0.0f;
    u.contrast = 1.0f;
    u.gamma = 1.0f;
    u.isRgb555Input = ignoreMasterBrightness ? 2u : 0u;
    u.texFilterMode = texFilterMode_.load(std::memory_order_relaxed);
    u.visualTheme = visualTheme_.load(std::memory_order_relaxed);

#if DM_HAS_METAL4_SDK
    if (pkt.useMetal4 && pkt.m4CmdBuf) {
        if (@available(iOS 26.0, *)) {
            MTL4RenderPassDescriptor* rp = [MTL4RenderPassDescriptor new];
            rp.colorAttachments[0].texture = dstTex;
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTL4RenderCommandEncoder> enc =
                [static_cast<id<MTL4CommandBuffer>>(pkt.m4CmdBuf) renderCommandEncoderWithDescriptor:rp];
            if (!enc) return;
            enc.label = ignoreMasterBrightness ? @"DesmumeMetal.DirectCap4" : @"DesmumeMetal.DirectPrecomp4";
            if (barrierBeforeFragment) {
                [enc barrierAfterQueueStages:MTLStageFragment
                                beforeStages:MTLStageFragment
                           visibilityOptions:MTL4VisibilityOptionDevice];
            }
            UniformSlice sl = rt_->AllocUniform(pkt.slotIndex, sizeof(u));
            if (sl.cpuPtr) {
                std::memcpy(sl.cpuPtr, &u, sizeof(u));
                [enc setRenderPipelineState:activePso];
                id<MTL4ArgumentTable> tv = pkt.m4ArgTableV;
                id<MTL4ArgumentTable> tf = pkt.m4ArgTableF;
                [enc setArgumentTable:tv atStages:MTLRenderStageVertex];
                [enc setArgumentTable:tf atStages:MTLRenderStageFragment];
                [tv setAddress:sl.gpuAddress atIndex:0];
                [tf setAddress:sl.gpuAddress atIndex:0];
                [tf setAddress:bind.lineBuf.gpuAddress atIndex:1];
                [tf setTexture:bind.tex3D.gpuResourceID atIndex:0];
                [tf setTexture:bind.underTex.gpuResourceID atIndex:1];
                [tf setTexture:bind.overTex.gpuResourceID atIndex:2];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
            }
            [enc barrierAfterStages:MTLStageFragment
                  beforeQueueStages:(MTLStageDispatch | MTLStageFragment)
                  visibilityOptions:MTL4VisibilityOptionDevice];
            [enc endEncoding];
            return;
        }
    }
#endif
    if (pkt.m3CmdBuf) {
        MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = dstTex;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc = [pkt.m3CmdBuf renderCommandEncoderWithDescriptor:rp];
        if (!enc) return;
        enc.label = ignoreMasterBrightness ? @"DesmumeMetal.DirectCap3" : @"DesmumeMetal.DirectPrecomp3";
        [enc setRenderPipelineState:activePso];
        [enc setVertexBytes:&u length:sizeof(u) atIndex:0];
        [enc setFragmentBytes:&u length:sizeof(u) atIndex:0];
        [enc setFragmentBuffer:bind.lineBuf offset:0 atIndex:1];
        [enc setFragmentTexture:bind.tex3D atIndex:0];
        [enc setFragmentTexture:bind.underTex atIndex:1];
        [enc setFragmentTexture:bind.overTex atIndex:2];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
        [enc endEncoding];
    }
}

id<MTLTexture> MetalPresenter::EnsureVramCaptureTex(int blockID, uint32_t w, uint32_t h) {
    if (blockID < 0 || blockID >= 4 || !device_ || w == 0 || h == 0) return nil;
    if (vramCaptureTex_[blockID] && vramNative5551Buf_[blockID] &&
        vramCaptureW_[blockID] == w && vramCaptureH_[blockID] == h) {
        return vramCaptureTex_[blockID];
    }
    ReleaseVramCaptureBank(blockID);
    vramCaptureTex_[blockID] = MakePrivateTex(
        device_, rt_, MTLPixelFormatRGBA8Unorm, w, h,
        MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead,
        [NSString stringWithFormat:@"DesmumeMetal.VramCapture.%d", blockID]);
    vramNative5551Buf_[blockID] = [device_
        newBufferWithLength:(256u * 192u * sizeof(uint16_t))
                    options:MTLResourceStorageModeShared];
    if (vramNative5551Buf_[blockID]) {
        vramNative5551Buf_[blockID].label =
            [NSString stringWithFormat:@"DesmumeMetal.VramNative5551.%d", blockID];
        if (rt_) rt_->TrackResource(vramNative5551Buf_[blockID]);
    }
    if (!vramCaptureTex_[blockID] || !vramNative5551Buf_[blockID]) {
        ReleaseVramCaptureBank(blockID);
        return nil;
    }
    vramCaptureW_[blockID] = w;
    vramCaptureH_[blockID] = h;
    return vramCaptureTex_[blockID];
}

id<MTLTexture> MetalPresenter::EnsureVramCaptureScratchTex(uint32_t w, uint32_t h) {
    if (!device_ || w == 0 || h == 0) return nil;
    if (vramCaptureScratchTex_ && vramCaptureScratchW_ == w && vramCaptureScratchH_ == h) {
        return vramCaptureScratchTex_;
    }
    if (vramCaptureScratchTex_ && rt_) {
        rt_->UntrackAndDeferRelease(vramCaptureScratchTex_);
    }
    vramCaptureScratchTex_ = MakePrivateTex(
        device_, rt_, MTLPixelFormatRGBA8Unorm, w, h,
        MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead,
        @"DesmumeMetal.VramCapture.Scratch");
    if (!vramCaptureScratchTex_) {
        vramCaptureScratchW_ = vramCaptureScratchH_ = 0;
        return nil;
    }
    vramCaptureScratchW_ = w;
    vramCaptureScratchH_ = h;
    return vramCaptureScratchTex_;
}

id<MTLTexture> MetalPresenter::EnsureVramSrcBNativeTex(int ringIdx) {
    ringIdx &= 1;
    if (!device_) return nil;
    if (vramSrcBNativeTex_[ringIdx]) return vramSrcBNativeTex_[ringIdx];
    MTLTextureDescriptor* td =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Uint
                                                           width:256
                                                          height:192
                                                       mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> t = [device_ newTextureWithDescriptor:td];
    if (t) {
        t.label = (ringIdx == 0) ? @"DesmumeMetal.VramSrcB.Nat.0" : @"DesmumeMetal.VramSrcB.Nat.1";
        if (rt_) rt_->TrackResource(t);
        vramSrcBNativeTex_[ringIdx] = t;
    }
    return vramSrcBNativeTex_[ringIdx];
}

id<MTLTexture> MetalPresenter::EnsureVramSrcBDummyTex() {
    if (!device_) return nil;
    if (vramSrcBDummyTex_) return vramSrcBDummyTex_;
    MTLTextureDescriptor* td =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Uint
                                                           width:1
                                                          height:1
                                                       mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> t = [device_ newTextureWithDescriptor:td];
    if (t) {
        const uint16_t zero = 0u;
        [t replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&zero bytesPerRow:2];
        t.label = @"DesmumeMetal.VramSrcB.Dummy";
        if (rt_) rt_->TrackResource(t);
        vramSrcBDummyTex_ = t;
    }
    return vramSrcBDummyTex_;
}

bool MetalPresenter::EncodeDirectCapturePass(FramePacket& pkt,
                                             const DirectVramCaptureInfo& cap,
                                             const DirectScreenBinding* capBind,
                                             bool barrierAfterCompose) {
    if (!cap.active || cap.writeBlock >= 4u || cap.width == 0 || cap.height == 0) {
        return false;
    }
    if (cap.srcMode != 1u && !cap.tex3D) {
        return false;
    }
    const int b = int(cap.writeBlock);
    id<MTLTexture> bankTex = EnsureVramCaptureTex(b, cap.width, cap.height);
    id<MTLBuffer> nativeBuf = vramNative5551Buf_[b];
    if (!bankTex || !nativeBuf) return false;

    id<MTLTexture> dstTex = bankTex;

    if (cap.srcMode == 0u) {
        if (cap.src3DOnly) {
            if (!capture3DCopyPso_) return false;
            NdsPresentUniforms u{};
            u.screenRect[0] = -1.0f;
            u.screenRect[1] = -1.0f;
            u.screenRect[2] = 2.0f;
            u.screenRect[3] = 2.0f;
            u.srcTexSize[0] = float(cap.width);
            u.srcTexSize[1] = float(cap.height);
            u.dstPixelSize[0] = float(cap.width);
            u.dstPixelSize[1] = float(cap.height);
#if DM_HAS_METAL4_SDK
            if (pkt.useMetal4 && pkt.m4CmdBuf) {
                if (@available(iOS 26.0, *)) {
                    MTL4RenderPassDescriptor* rp = [MTL4RenderPassDescriptor new];
                    rp.colorAttachments[0].texture = dstTex;
                    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                    id<MTL4RenderCommandEncoder> enc =
                        [static_cast<id<MTL4CommandBuffer>>(pkt.m4CmdBuf) renderCommandEncoderWithDescriptor:rp];
                    if (enc) {
                        enc.label = @"DesmumeMetal.DirectCap3DOnly4";
                        if (barrierAfterCompose) {
                            [enc barrierAfterQueueStages:MTLStageFragment
                                            beforeStages:MTLStageFragment
                                       visibilityOptions:MTL4VisibilityOptionDevice];
                        }
                        UniformSlice sl = rt_->AllocUniform(pkt.slotIndex, sizeof(u));
                        if (sl.cpuPtr) {
                            std::memcpy(sl.cpuPtr, &u, sizeof(u));
                            [enc setRenderPipelineState:capture3DCopyPso_];
                            id<MTL4ArgumentTable> tv = pkt.m4ArgTableV;
                            id<MTL4ArgumentTable> tf = pkt.m4ArgTableF;
                            [enc setArgumentTable:tv atStages:MTLRenderStageVertex];
                            [enc setArgumentTable:tf atStages:MTLRenderStageFragment];
                            [tv setAddress:sl.gpuAddress atIndex:0];
                            [tf setTexture:cap.tex3D.gpuResourceID atIndex:0];
                            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
                        }
                        [enc barrierAfterStages:MTLStageFragment
                              beforeQueueStages:(MTLStageDispatch | MTLStageFragment)
                              visibilityOptions:MTL4VisibilityOptionDevice];
                        [enc endEncoding];
                    }
                }
            } else
#endif
            if (pkt.m3CmdBuf) {
                MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = dstTex;
                rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLRenderCommandEncoder> enc = [pkt.m3CmdBuf renderCommandEncoderWithDescriptor:rp];
                if (enc) {
                    enc.label = @"DesmumeMetal.DirectCap3DOnly3";
                    [enc setRenderPipelineState:capture3DCopyPso_];
                    [enc setVertexBytes:&u length:sizeof(u) atIndex:0];
                    [enc setFragmentTexture:cap.tex3D atIndex:0];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
                    [enc endEncoding];
                }
            }
        } else {
            if (!capBind || !capBind->active || !directPrecompPso_) return false;
            // Note: EncodeDirectPrecompPass with ignoreMasterBrightness=true matches DS pre-MasterBright DISPCAPCNT,
            // and barrierBeforeFragment inserts the queue barrier inside the render encoder when Compose read this bank.
            EncodeDirectPrecompPass(pkt, dstTex, *capBind, true, barrierAfterCompose);
        }
    } else {
        // CaptureSrc == 1 (SrcB VRAM only) or CaptureSrc == 2/3 (SrcA + SrcB VRAM blend)
        if (!captureBlendPso_) return false;
        const bool needDisplayBind = (cap.srcMode == 2u && !cap.src3DOnly);
        if (needDisplayBind && (!capBind || !capBind->active)) return false;

        const bool readGpuAvailable =
            !cap.readIsBlank && cap.readIsGpu && cap.readBlock < 4u &&
            vramCaptureHasData_[cap.readBlock] && vramCaptureTex_[cap.readBlock] != nil;
        const bool selfFeedback = readGpuAvailable && (int(cap.readBlock) == b);

        id<MTLTexture> srcBGpuTex = nil;
        id<MTLTexture> srcBNatTex = EnsureVramSrcBDummyTex();
        uint32_t srcBMode = 2u; // 0=GPU RGBA8, 1=Native 256x192 R16Uint, 2=Blank
        if (readGpuAvailable) {
            srcBGpuTex = vramCaptureTex_[cap.readBlock];
            srcBMode = 0u;
            vramCaptureIdleFrames_[cap.readBlock] = 0;
        } else if (!cap.readIsBlank && cap.srcBNative16) {
            const int rIdx = int(vramSrcBRingIdx_ & 1u);
            vramSrcBRingIdx_++;
            id<MTLTexture> natTex = EnsureVramSrcBNativeTex(rIdx);
            if (!natTex) return false;
            [natTex replaceRegion:MTLRegionMake2D(0, 0, 256, 192)
                      mipmapLevel:0
                        withBytes:cap.srcBNative16
                      bytesPerRow:256u * sizeof(uint16_t)];
            srcBNatTex = natTex;
            srcBMode = 1u;
            vramSrcBIdleFrames_ = 0;
        }

        if (selfFeedback) {
            dstTex = EnsureVramCaptureScratchTex(cap.width, cap.height);
            if (!dstTex) return false;
            vramCaptureScratchIdleFrames_ = 0;
        }

        // Bind valid non-aliasing dummy textures for unused slots so Metal 4/3 validation stays clean.
        id<MTLTexture> dummyTex = cap.tex3D ?: srcBGpuTex;
        if (!dummyTex) {
            if (!EnsureDirectUploadRing(2)) return false;
            dummyTex = directUnderTex_[2][0];
        }
        id<MTLTexture> bindTex3D = cap.tex3D ?: dummyTex;
        id<MTLTexture> bindUnder = (needDisplayBind && capBind->underTex) ? capBind->underTex : dummyTex;
        id<MTLTexture> bindOver  = (needDisplayBind && capBind->overTex) ? capBind->overTex : dummyTex;
        id<MTLBuffer>  bindLines = (needDisplayBind && capBind->lineBuf) ? capBind->lineBuf : nil;
        if (!bindLines) {
            if (!EnsureDirectUploadRing(2)) return false;
            bindLines = directLineBuf_[2][0];
        }
        if (!srcBGpuTex) {
            srcBGpuTex = dummyTex;
        }
        if (!srcBNatTex || !bindTex3D || !bindUnder || !bindOver || !bindLines) return false;

        NdsPresentUniforms u{};
        u.screenRect[0] = -1.0f;
        u.screenRect[1] = -1.0f;
        u.screenRect[2] = 2.0f;
        u.screenRect[3] = 2.0f;
        u.srcTexSize[0] = float(cap.width);
        u.srcTexSize[1] = float(cap.height);
        u.dstPixelSize[0] = float(cap.width);
        u.dstPixelSize[1] = float(cap.height);
        u.postFilter = NEO_NDS_POST_NEAREST;
        u.isRgb555Input = 2u; // Skip MasterBrightness for pre-MasterBright DISPCAPCNT

        NdsCaptureBlendUniforms cb{};
        cb.mode = cap.srcMode;
        cb.srcAIs3DOnly = cap.src3DOnly ? 1u : 0u;
        cb.srcBIsNative16 = srcBMode;
        cb.eva = std::min<uint32_t>(cap.eva, 16u);
        cb.evb = std::min<uint32_t>(cap.evb, 16u);

#if DM_HAS_METAL4_SDK
        if (pkt.useMetal4 && pkt.m4CmdBuf) {
            if (@available(iOS 26.0, *)) {
                MTL4RenderPassDescriptor* rp = [MTL4RenderPassDescriptor new];
                rp.colorAttachments[0].texture = dstTex;
                rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTL4RenderCommandEncoder> enc =
                    [static_cast<id<MTL4CommandBuffer>>(pkt.m4CmdBuf) renderCommandEncoderWithDescriptor:rp];
                if (enc) {
                    enc.label = (cap.srcMode == 1u) ? @"DesmumeMetal.DirectCapVram4" : @"DesmumeMetal.DirectCapBlend4";
                    if (barrierAfterCompose || selfFeedback) {
                        [enc barrierAfterQueueStages:MTLStageFragment
                                        beforeStages:MTLStageFragment
                                   visibilityOptions:MTL4VisibilityOptionDevice];
                    }
                    UniformSlice slU = rt_->AllocUniform(pkt.slotIndex, sizeof(u));
                    UniformSlice slCb = rt_->AllocUniform(pkt.slotIndex, sizeof(cb));
                    if (slU.cpuPtr && slCb.cpuPtr) {
                        std::memcpy(slU.cpuPtr, &u, sizeof(u));
                        std::memcpy(slCb.cpuPtr, &cb, sizeof(cb));
                        [enc setRenderPipelineState:captureBlendPso_];
                        id<MTL4ArgumentTable> tv = pkt.m4ArgTableV;
                        id<MTL4ArgumentTable> tf = pkt.m4ArgTableF;
                        [enc setArgumentTable:tv atStages:MTLRenderStageVertex];
                        [enc setArgumentTable:tf atStages:MTLRenderStageFragment];
                        [tv setAddress:slU.gpuAddress atIndex:0];
                        [tf setAddress:slU.gpuAddress atIndex:0];
                        [tf setAddress:bindLines.gpuAddress atIndex:1];
                        [tf setAddress:slCb.gpuAddress atIndex:2];
                        [tf setTexture:bindTex3D.gpuResourceID atIndex:0];
                        [tf setTexture:bindUnder.gpuResourceID atIndex:1];
                        [tf setTexture:bindOver.gpuResourceID atIndex:2];
                        [tf setTexture:srcBGpuTex.gpuResourceID atIndex:3];
                        [tf setTexture:srcBNatTex.gpuResourceID atIndex:4];
                        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
                    }
                    [enc barrierAfterStages:MTLStageFragment
                          beforeQueueStages:(MTLStageDispatch | MTLStageFragment)
                          visibilityOptions:MTL4VisibilityOptionDevice];
                    [enc endEncoding];
                }
            }
        } else
#endif
        if (pkt.m3CmdBuf) {
            MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = dstTex;
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> enc = [pkt.m3CmdBuf renderCommandEncoderWithDescriptor:rp];
            if (enc) {
                enc.label = (cap.srcMode == 1u) ? @"DesmumeMetal.DirectCapVram3" : @"DesmumeMetal.DirectCapBlend3";
                [enc setRenderPipelineState:captureBlendPso_];
                [enc setVertexBytes:&u length:sizeof(u) atIndex:0];
                [enc setFragmentBytes:&u length:sizeof(u) atIndex:0];
                [enc setFragmentBuffer:bindLines offset:0 atIndex:1];
                [enc setFragmentBytes:&cb length:sizeof(cb) atIndex:2];
                [enc setFragmentTexture:bindTex3D atIndex:0];
                [enc setFragmentTexture:bindUnder atIndex:1];
                [enc setFragmentTexture:bindOver atIndex:2];
                [enc setFragmentTexture:srcBGpuTex atIndex:3];
                [enc setFragmentTexture:srcBNatTex atIndex:4];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
                [enc endEncoding];
            }
        }

        if (selfFeedback) {
            std::swap(vramCaptureTex_[b], vramCaptureScratchTex_);
            dstTex = vramCaptureTex_[b];
        }
    }

    // Reduce captured GPU VRAM texture to native 256x192 RGBA5551 (96 KiB, <0.03 ms) for MMU.ARM9_LCD fidelity.
    if (vramReduce5551Pso_) {
#if DM_HAS_METAL4_SDK
        if (pkt.useMetal4 && pkt.m4CmdBuf) {
            if (@available(iOS 26.0, *)) {
                id<MTL4ComputeCommandEncoder> cenc =
                    [static_cast<id<MTL4CommandBuffer>>(pkt.m4CmdBuf) computeCommandEncoder];
                if (cenc) {
                    cenc.label = @"DesmumeMetal.VramReduce5551.4";
                    [cenc barrierAfterQueueStages:MTLStageFragment
                                     beforeStages:MTLStageDispatch
                                visibilityOptions:MTL4VisibilityOptionDevice];
                    id<MTL4ArgumentTable> tc = pkt.m4ArgTableC;
                    [cenc setArgumentTable:tc];
                    [cenc setComputePipelineState:vramReduce5551Pso_];
                    [tc setTexture:dstTex.gpuResourceID atIndex:0];
                    [tc setAddress:nativeBuf.gpuAddress atIndex:0];
                    [cenc dispatchThreadgroups:MTLSizeMake(256u / 16u, 192u / 16u, 1)
                         threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                    [cenc endEncoding];
                }
            }
        } else
#endif
        if (pkt.m3CmdBuf) {
            id<MTLComputeCommandEncoder> cenc = [pkt.m3CmdBuf computeCommandEncoder];
            if (cenc) {
                cenc.label = @"DesmumeMetal.VramReduce5551.3";
                [cenc setComputePipelineState:vramReduce5551Pso_];
                [cenc setTexture:dstTex atIndex:0];
                [cenc setBuffer:nativeBuf offset:0 atIndex:0];
                [cenc dispatchThreadgroups:MTLSizeMake(256u / 16u, 192u / 16u, 1)
                     threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                [cenc endEncoding];
            }
        }
    }

    vramCaptureTimelineVal_[b] = pkt.timelineValue;
    vramCaptureIdleFrames_[b] = 0;
    vramCaptureHasData_[b] = true;
    return true;
}

void MetalPresenter::ReleaseScreenSlot(int slot) {
    if (slot < 0 || slot > 1) return;
    for (int r = 0; r < 2; ++r) {
        if (screenTiledTex_[slot][r]) {
            if (rt_) rt_->UntrackAndDeferRelease(screenTiledTex_[slot][r]);
            screenTiledTex_[slot][r] = nil;
        }
        if (screenLinTex_[slot][r]) {
            if (rt_) rt_->UntrackAndDeferRelease(screenLinTex_[slot][r]);
            screenLinTex_[slot][r] = nil;
        }
        if (screenLinBuf_[slot][r]) {
            if (rt_) rt_->UntrackAndDeferRelease(screenLinBuf_[slot][r]);
            screenLinBuf_[slot][r] = nil;
        }
    }
    screenLinRowBytes_[slot] = 0;
    screenW_[slot] = 0;
    screenH_[slot] = 0;
    screenIsLinear_[slot] = false;
    screenRingIdx_[slot] = 0;
    compactCache_[slot].clear();
    compactCacheW_[slot] = 0;
    compactCacheH_[slot] = 0;
    lastTiledTex_[slot] = nil;
    mfxOutValid_[slot] = false;
    for (int r = 0; r < 2; ++r) {
        if (vec2dScreenPlanTex_[slot][r] && rt_) {
            rt_->UntrackAndDeferRelease(vec2dScreenPlanTex_[slot][r]);
        }
        vec2dScreenPlanTex_[slot][r] = nil;
    }
    vec2dScreenPlanRing_[slot] = 0;
    vec2dScreenPlanSrc_[slot] = nil;
    vec2dScreenPlanSoft_[slot] = false;
    vec2dScreenPlanValid_[slot] = false;
}

id<MTLTexture> MetalPresenter::UploadScreenTexture(int slot,
                                                   const void* rgba,
                                                   uint32_t reqW,
                                                   uint32_t reqH,
                                                   bool needTiledForSpatial,
                                                   bool* outChanged) {
    if (outChanged) *outChanged = true;
    if (slot < 0 || slot > 1 || !device_) return nil;
    reqW = std::clamp(reqW, 1u, 4096u);
    reqH = std::clamp(reqH, 1u, 4096u);

    // High-res (>= 256K px, e.g. 4x..10x) screens that do NOT feed MetalFX Spatial use a 2-slot
    // linear MTLBuffer-backed MTLTexture ring so CPU upload is a pure linear NEON memcpy (~0.4 ms
    // at 2560x1920 instead of ~5-6 ms single-threaded Morton swizzle inside replaceRegion:).
    const bool wantLinear = !needTiledForSpatial && (size_t(reqW) * reqH >= 256u * 1024u);
    NSString* label = (slot == 0) ? @"DesmumeMetal.TopScreen" : @"DesmumeMetal.BottomScreen";

    if (wantLinear) {
        const bool match = screenIsLinear_[slot] &&
                           screenW_[slot] == reqW && screenH_[slot] == reqH &&
                           screenLinBuf_[slot][0] && screenLinBuf_[slot][1] &&
                           screenLinTex_[slot][0] && screenLinTex_[slot][1];
        if (!match) {
            ReleaseScreenSlot(slot);
            const size_t align = std::max<size_t>(
                16u, [device_ minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatRGBA8Unorm]);
            const size_t srcRow = size_t(reqW) * 4u;
            const size_t rowBytes = (srcRow + align - 1u) & ~(align - 1u);
            const size_t bufBytes = rowBytes * size_t(reqH);

            MTLTextureDescriptor* td =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                   width:reqW
                                                                  height:reqH
                                                               mipmapped:NO];
            td.storageMode = MTLStorageModeShared;
            td.usage = MTLTextureUsageShaderRead;

            bool ok = true;
            for (int r = 0; r < 2; ++r) {
                id<MTLBuffer> buf = [device_
                    newBufferWithLength:bufBytes
                                options:MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined];
                if (!buf) {
                    ok = false;
                    break;
                }
                td.resourceOptions = buf.resourceOptions;
                id<MTLTexture> tex = [buf newTextureWithDescriptor:td offset:0 bytesPerRow:rowBytes];
                if (!tex) {
                    ok = false;
                    break;
                }
                buf.label = label;
                tex.label = label;
                if (rt_) {
                    // Track only the backing MTLBuffer in MTLResidencySet (buffer-backed textures
                    // inherit residency from their backing buffer in Metal 4).
                    rt_->TrackResource(buf);
                }
                screenLinBuf_[slot][r] = buf;
                screenLinTex_[slot][r] = tex;
            }
            if (ok) {
                screenLinRowBytes_[slot] = rowBytes;
                screenW_[slot] = reqW;
                screenH_[slot] = reqH;
                screenIsLinear_[slot] = true;
                screenRingIdx_[slot] = 0;
            } else {
                ReleaseScreenSlot(slot);
            }
        }

        if (screenIsLinear_[slot]) {
            const uint32_t r = screenRingIdx_[slot];
            screenRingIdx_[slot] ^= 1u;
            id<MTLBuffer> dstBuf = screenLinBuf_[slot][r];
            id<MTLTexture> dstTex = screenLinTex_[slot][r];
            if (rgba && dstBuf) {
                const size_t srcRow = size_t(reqW) * 4u;
                const size_t dstRow = screenLinRowBytes_[slot];
                uint8_t* dst = static_cast<uint8_t*>(dstBuf.contents);
                if (dstRow == srcRow) {
                    std::memcpy(dst, rgba, srcRow * size_t(reqH));
                } else {
                    const uint8_t* src = static_cast<const uint8_t*>(rgba);
                    for (uint32_t y = 0; y < reqH; ++y) {
                        std::memcpy(dst + size_t(y) * dstRow, src + size_t(y) * srcRow, srcRow);
                    }
                }
            }
            {
                std::lock_guard<std::mutex> clk(captureMutex_);
                lastScreenTex_[slot] = dstTex;
                lastScreenW_[slot] = reqW;
                lastScreenH_[slot] = reqH;
                lastScreenIsDirect_[slot] = false;
                lastDirectBind_[slot] = DirectScreenBinding{};
            }
            return dstTex;
        }
    }

    // Compact 256x192 or MetalFX Spatial input path (2-slot tiled MTLStorageModeShared ring
    // so CPU replaceRegion: never races an in-flight queue4_ frame reading the prior slot).
    if (screenIsLinear_[slot] || !screenTiledTex_[slot][0] || !screenTiledTex_[slot][1] ||
        screenW_[slot] != reqW || screenH_[slot] != reqH) {
        ReleaseScreenSlot(slot);
        MTLTextureDescriptor* td =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                               width:reqW
                                                              height:reqH
                                                           mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageShaderRead;
        bool ok = true;
        for (int r = 0; r < 2; ++r) {
            id<MTLTexture> t = [device_ newTextureWithDescriptor:td];
            if (!t) {
                ok = false;
                break;
            }
            t.label = label;
            if (rt_) rt_->TrackResource(t);
            screenTiledTex_[slot][r] = t;
        }
        if (ok) {
            screenW_[slot] = reqW;
            screenH_[slot] = reqH;
            screenIsLinear_[slot] = false;
            screenRingIdx_[slot] = 0;
        } else {
            ReleaseScreenSlot(slot);
        }
    }

    // Bit-exact static-screen check for compact screens (<= 64K px, e.g. 256x192 = 192 KiB):
    // memcmp takes ~15 us on A18 Pro and lets us skip BOTH replaceRegion: AND MetalFX Spatial!
    const size_t pixCount = size_t(reqW) * size_t(reqH);
    const size_t byteCount = pixCount * 4u;
    if (rgba && pixCount <= 65536u && lastTiledTex_[slot] &&
        compactCacheW_[slot] == reqW && compactCacheH_[slot] == reqH &&
        compactCache_[slot].size() == pixCount &&
        std::memcmp(compactCache_[slot].data(), rgba, byteCount) == 0) {
        if (outChanged) *outChanged = false;
        return lastTiledTex_[slot];
    }

    const uint32_t tr = screenRingIdx_[slot];
    screenRingIdx_[slot] ^= 1u;
    id<MTLTexture> tex = screenTiledTex_[slot][tr];
    if (rgba && tex) {
        [tex replaceRegion:MTLRegionMake2D(0, 0, reqW, reqH)
               mipmapLevel:0
                 withBytes:rgba
               bytesPerRow:reqW * 4u];
        if (pixCount <= 65536u) {
            compactCache_[slot].resize(pixCount);
            std::memcpy(compactCache_[slot].data(), rgba, byteCount);
            compactCacheW_[slot] = reqW;
            compactCacheH_[slot] = reqH;
            lastTiledTex_[slot] = tex;
        } else {
            compactCache_[slot].clear();
            compactCacheW_[slot] = compactCacheH_[slot] = 0;
            lastTiledTex_[slot] = nil;
        }
    }
    {
        std::lock_guard<std::mutex> clk(captureMutex_);
        lastScreenTex_[slot] = tex;
        lastScreenW_[slot] = reqW;
        lastScreenH_[slot] = reqH;
        lastScreenIsDirect_[slot] = false;
        lastDirectBind_[slot] = DirectScreenBinding{};
    }
    return tex;
}

id<MTLTexture> MetalPresenter::EnsureMetalFXSpatial(int slot, uint32_t inW, uint32_t inH,
                                                    uint32_t outW, uint32_t outH) {
    if (slot < 0 || slot > 1 || !device_ || !rt_) return nil;
    if (inW < 32 || inH < 32 || outW <= inW || outH <= inH) return nil;
    // Clamp output scale to valid MetalFX Spatial bounds (<= 4096)
    outW = std::min(outW, 3840u);
    outH = std::min(outH, 2880u);
    const bool wantM4 = rt_->IsMetal4Active();

    if (mfxSpatial_[slot] && mfxOutTex_[slot] &&
        mfxInW_[slot] == inW && mfxInH_[slot] == inH &&
        mfxOutW_[slot] == outW && mfxOutH_[slot] == outH &&
        mfxSpatialIsM4_[slot] == wantM4) {
        return mfxOutTex_[slot];
    }

    if (mfxOutTex_[slot]) {
        rt_->UntrackAndDeferRelease(mfxOutTex_[slot]);
        mfxOutTex_[slot] = nil;
    }
    mfxSpatial_[slot] = nil;
    mfxSpatialFence_[slot] = nil;

    MetalRuntime::EnsureMetalFXLoaded();
#if DM_HAS_METALFX_SDK
    Class descCls = NSClassFromString(@"MTLFXSpatialScalerDescriptor");
    if (!descCls || ![descCls supportsDevice:device_]) return nil;

    MTLFXSpatialScalerDescriptor* desc = [MTLFXSpatialScalerDescriptor new];
    desc.inputWidth = inW;
    desc.inputHeight = inH;
    desc.outputWidth = outW;
    desc.outputHeight = outH;
    desc.colorTextureFormat = MTLPixelFormatRGBA8Unorm;
    desc.outputTextureFormat = MTLPixelFormatRGBA8Unorm;
    desc.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;

    id scaler = nil;
    id<MTLFence> fence = nil;
    MTLTextureUsage outUsage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite;
    bool builtM4 = false;

#if DM_HAS_METAL4_SDK
    if (wantM4) {
        if (@available(iOS 26.0, *)) {
            id<MTL4Compiler> comp4 = rt_->Compiler4();
            if (comp4 &&
                [descCls respondsToSelector:@selector(supportsMetal4FX:)] &&
                [descCls supportsMetal4FX:device_] &&
                [desc respondsToSelector:@selector(newSpatialScalerWithDevice:compiler:)]) {
                id<MTL4FXSpatialScaler> s4 = [desc newSpatialScalerWithDevice:device_ compiler:comp4];
                if (s4) {
                    fence = [device_ newFence];
                    if (fence) s4.fence = fence;
                    outUsage |= s4.outputTextureUsage;
                    scaler = s4;
                    builtM4 = true;
                }
            }
        }
    }
#endif
    if (!scaler) {
        id<MTLFXSpatialScaler> s3 = [desc newSpatialScalerWithDevice:device_];
        if (!s3) return nil;
        outUsage |= s3.outputTextureUsage;
        scaler = s3;
        builtM4 = false;
    }

    id<MTLTexture> outTex = MakePrivateTex(device_, rt_, MTLPixelFormatRGBA8Unorm,
                                           outW, outH, outUsage,
                                           slot == 0 ? @"DesmumeMetal.MFXSpatial.Top"
                                                     : @"DesmumeMetal.MFXSpatial.Bot");
    if (!outTex) return nil;

    mfxSpatial_[slot] = scaler;
    mfxSpatialFence_[slot] = fence;
    mfxOutTex_[slot] = outTex;
    mfxInW_[slot] = inW;
    mfxInH_[slot] = inH;
    mfxOutW_[slot] = outW;
    mfxOutH_[slot] = outH;
    mfxSpatialIsM4_[slot] = builtM4;
    mfxOutValid_[slot] = false;
    return outTex;
#else
    return nil;
#endif
}

bool MetalPresenter::EnsureFrameInterpResources(uint32_t surfW, uint32_t surfH) {
    if (!device_ || !rt_ || surfW < 128 || surfH < 128 || surfW > 4096 || surfH > 4096) {
        return false;
    }
    if (!fgLumaPso_ || !fgCoarsePso_ || !fgFinePso_ || !fgUpsamplePso_ || !fgCopyPso_ || !fgCopyCutPso_) {
        return false;
    }
    const bool wantM4 = rt_->IsMetal4Active();
    if (fgInterpolator_ && fgW_ == surfW && fgH_ == surfH && fgUsesMetal4_ == wantM4) {
        return true;
    }

    ReleaseFrameInterpResources();
    MetalRuntime::EnsureMetalFXLoaded();

#if DM_HAS_METALFX_SDK
    if (@available(iOS 26.0, *)) {
        Class cls = NSClassFromString(@"MTLFXFrameInterpolatorDescriptor");
        if (!cls || ![cls supportsDevice:device_]) return false;

        const uint32_t mvW = std::max<uint32_t>(surfW / 4u, 16u);
        const uint32_t mvH = std::max<uint32_t>(surfH / 4u, 16u);
        const uint32_t interpW = mvW * 2u;
        const uint32_t interpH = mvH * 2u;
        const uint32_t l16W = std::max<uint32_t>(mvW / 4u, 8u);
        const uint32_t l16H = std::max<uint32_t>(mvH / 4u, 8u);

        MTLFXFrameInterpolatorDescriptor* desc = [MTLFXFrameInterpolatorDescriptor new];
        desc.colorTextureFormat = MTLPixelFormatBGRA8Unorm;
        desc.outputTextureFormat = MTLPixelFormatBGRA8Unorm;
        desc.depthTextureFormat = MTLPixelFormatR32Float;
        desc.motionTextureFormat = MTLPixelFormatRG16Float;
        desc.inputWidth = mvW;
        desc.inputHeight = mvH;
        desc.outputWidth = interpW;
        desc.outputHeight = interpH;

        id fiObj = nil;
        id<MTLFence> fence = nil;
        MTLTextureUsage colorU = MTLTextureUsageShaderRead;
        MTLTextureUsage outU = MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
        MTLTextureUsage depthU = MTLTextureUsageShaderRead;
        MTLTextureUsage motionU = MTLTextureUsageShaderRead;
        bool builtM4 = false;

#if DM_HAS_METAL4_SDK
        if (wantM4) {
            id<MTL4Compiler> comp4 = rt_->Compiler4();
            if (comp4 &&
                [cls respondsToSelector:@selector(supportsMetal4FX:)] &&
                [cls supportsMetal4FX:device_] &&
                [desc respondsToSelector:@selector(newFrameInterpolatorWithDevice:compiler:)]) {
                id<MTL4FXFrameInterpolator> fi4 =
                    [desc newFrameInterpolatorWithDevice:device_ compiler:comp4];
                if (fi4) {
                    fence = [device_ newFence];
                    if (fence) fi4.fence = fence;
                    colorU = fi4.colorTextureUsage;
                    outU = fi4.outputTextureUsage;
                    depthU = fi4.depthTextureUsage;
                    motionU = fi4.motionTextureUsage;
                    fiObj = fi4;
                    builtM4 = true;
                }
            }
        }
#endif
        if (!fiObj) {
            id<MTLFXFrameInterpolator> fi3 = [desc newFrameInterpolatorWithDevice:device_];
            if (!fi3) return false;
            colorU = fi3.colorTextureUsage;
            outU = fi3.outputTextureUsage;
            depthU = fi3.depthTextureUsage;
            motionU = fi3.motionTextureUsage;
            fiObj = fi3;
            builtM4 = false;
        }

        const MTLTextureUsage nativeU = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        const MTLTextureUsage halfU = colorU | MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
        const MTLTextureUsage midU = outU | MTLTextureUsageShaderRead;
        const MTLTextureUsage depthFinalU = depthU | MTLTextureUsageRenderTarget;
        const MTLTextureUsage motionFinalU =
            motionU | MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;

        // 4-slot FI composed + mid + scene-cut ring so queue4_ (offscreen) and
        // presentQueue4_ (120 Hz ready-gated CADisplayLink pacer) never contend on the same slot.
        bool ringOk = true;
        for (uint32_t i = 0; i < kFiSnapCount; ++i) {
            fgComposedTex_[i] = MakePrivateTex(
                device_, rt_, MTLPixelFormatBGRA8Unorm, surfW, surfH, nativeU,
                [NSString stringWithFormat:@"NDS.FG.Composed.%u", i]);
            fgMidTex_[i] = MakePrivateTex(
                device_, rt_, MTLPixelFormatBGRA8Unorm, interpW, interpH, midU,
                [NSString stringWithFormat:@"NDS.FG.Mid.%u", i]);
            fgSceneCutFlag_[i] = [device_ newBufferWithLength:16 options:MTLResourceStorageModePrivate];
            if (fgSceneCutFlag_[i] && rt_) {
                rt_->TrackResource(fgSceneCutFlag_[i]);
            }
            fgSnapConsumedVal_[i].store(0, std::memory_order_relaxed);
            asyncSlotLiveSeq_[i].store(0, std::memory_order_relaxed);
            if (!fgComposedTex_[i] || !fgMidTex_[i] || !fgSceneCutFlag_[i]) {
                ringOk = false;
            }
        }
        for (int i = 0; i < 2; ++i) {
            fgHalfColor_[i] = MakePrivateTex(device_, rt_, MTLPixelFormatBGRA8Unorm, interpW, interpH,
                                             halfU, i == 0 ? @"NDS.FG.Half0" : @"NDS.FG.Half1");
            fgLuma4_[i] = MakePrivateTex(device_, rt_, MTLPixelFormatR8Unorm, mvW, mvH,
                                         MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
                                         @"NDS.FG.Luma4");
            fgLuma16_[i] = MakePrivateTex(device_, rt_, MTLPixelFormatR8Unorm, l16W, l16H,
                                          MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
                                          @"NDS.FG.Luma16");
        }
        fgDepthTex_ = MakePrivateTex(device_, rt_, MTLPixelFormatR32Float, mvW, mvH, depthFinalU, @"NDS.FG.Depth");
        fgMotionTex_ = MakePrivateTex(device_, rt_, MTLPixelFormatRG16Float, mvW, mvH, motionFinalU, @"NDS.FG.Motion");

        fgCoarseBx_ = (l16W + 7u) / 8u;
        fgCoarseBy_ = (l16H + 7u) / 8u;
        fgFineBx_ = (mvW + 7u) / 8u;
        fgFineBy_ = (mvH + 7u) / 8u;

        fgCoarseMv_ = [device_ newBufferWithLength:std::max<size_t>(size_t(fgCoarseBx_) * fgCoarseBy_ * 8u, 16u)
                                           options:MTLResourceStorageModePrivate];
        fgFineMv_ = [device_ newBufferWithLength:std::max<size_t>(size_t(fgFineBx_) * fgFineBy_ * 8u, 16u)
                                         options:MTLResourceStorageModePrivate];
        fgCutCounter_ = [device_ newBufferWithLength:16 options:MTLResourceStorageModePrivate];

        if (!ringOk || !fgHalfColor_[0] || !fgHalfColor_[1] ||
            !fgLuma4_[0] || !fgLuma4_[1] || !fgLuma16_[0] || !fgLuma16_[1] ||
            !fgDepthTex_ || !fgMotionTex_ ||
            !fgCoarseMv_ || !fgFineMv_ || !fgCutCounter_) {
            ReleaseFrameInterpResources();
            return false;
        }

        if (rt_) {
            rt_->TrackResource(fgCoarseMv_);
            rt_->TrackResource(fgFineMv_);
            rt_->TrackResource(fgCutCounter_);
        }

        fgInterpolator_ = fiObj;
        fgFence_ = fence;
        fgUsesMetal4_ = builtM4;
        fgW_ = surfW;
        fgH_ = surfH;
        fgMvW_ = mvW;
        fgMvH_ = mvH;
        fgInterpW_ = interpW;
        fgInterpH_ = interpH;
        fgDepthCleared_ = false;
        fgHasPrev_ = false;
        fgResetNext_ = true;
        fgSlot_ = 0;
        fgSnapCursor_ = 0;
        return true;
    }
#endif
    return false;
}

void MetalPresenter::EnsureAsyncPacerStarted(uint32_t targetHz) {
    if (!asyncPacerObj_) {
        asyncPacerObj_ = [[RBDesmumeMetalDisplayPacer alloc] initWithPresenter:this];
    }
    RBDesmumeMetalDisplayPacer* pacer = static_cast<RBDesmumeMetalDisplayPacer*>(asyncPacerObj_);
    [pacer startWithTargetHz:targetHz];
    asyncPacerEnabled_.store(true, std::memory_order_release);
}

void MetalPresenter::PauseAsyncPacerAndDrain() {
    asyncPacerEnabled_.store(false, std::memory_order_release);
    {
        std::lock_guard<std::mutex> tlk(asyncTickMutex_);
        activeAsyncSnap_ = AsyncFiSnapshot{};
        activeAsyncTickIdx_ = 0;
    }
    {
        std::lock_guard<std::mutex> slk(asyncSnapMutex_);
        for (uint32_t i = 0; i < kFiSnapCount; ++i) {
            asyncSnaps_[i] = AsyncFiSnapshot{};
            asyncSlotLiveSeq_[i].store(0, std::memory_order_release);
            fgSnapConsumedVal_[i].store(0, std::memory_order_relaxed);
        }
        asyncLatestSeq_.store(0, std::memory_order_release);
    }
    if (rt_) {
        rt_->WaitAsyncPresentIdle();
    }
}

void MetalPresenter::StopAsyncPacer() {
    PauseAsyncPacerAndDrain();
    if (asyncPacerObj_) {
        RBDesmumeMetalDisplayPacer* pacer = static_cast<RBDesmumeMetalDisplayPacer*>(asyncPacerObj_);
        [pacer stop];
        asyncPacerObj_ = nil;
    }
}

void MetalPresenter::OnAsyncDisplayTick(double /*observedDisplayHz*/) {
    if (!rt_ || !asyncPacerEnabled_.load(std::memory_order_acquire) ||
        paused_.load(std::memory_order_acquire)) {
        return;
    }

    std::unique_lock<std::mutex> tickLk(asyncTickMutex_, std::try_to_lock);
    if (!tickLk.owns_lock()) return;
    if (!asyncPacerEnabled_.load(std::memory_order_acquire) ||
        paused_.load(std::memory_order_acquire)) {
        return;
    }

    CAMetalLayer* mainL = nil;
    uint64_t curConfigGen = 0;
    {
        std::lock_guard<std::mutex> lk(layerMutex_);
        mainL = mainLayer_;
        curConfigGen = layerConfigGen_;
        if (externalLayer_ != nil) return;
    }
    if (!mainL) return;

    if (asyncLatestSeq_.load(std::memory_order_acquire) == 0u) return;

    // Ready-gate async presentation on GPU completion of fiReadyEvent_:
    // never acquire a CAMetalLayer drawable for an unfinished queue4_ snapshot, or PresentThread
    // stacks all 3 drawables behind [presentQueue4_ waitForEvent:fiReadyEvent_] and stalls nextDrawable.
    const uint64_t readyGpuVal = rt_->GetFiReadySignaledValue();

    const bool activeSlotRecycled =
        (activeAsyncSnap_.seq != 0u) &&
        (activeAsyncSnap_.snapIdx >= kFiSnapCount ||
         asyncSlotLiveSeq_[activeAsyncSnap_.snapIdx].load(std::memory_order_acquire) != activeAsyncSnap_.seq);
    const bool configStale =
        (activeAsyncSnap_.seq != 0u) && (activeAsyncSnap_.configGen != curConfigGen);
    if (activeSlotRecycled || configStale) {
        activeAsyncSnap_ = AsyncFiSnapshot{};
        activeAsyncTickIdx_ = 0;
    }

    AsyncFiSnapshot nextReady{};
    AsyncFiSnapshot newestReady{};
    {
        std::lock_guard<std::mutex> slk(asyncSnapMutex_);
        for (uint32_t i = 0; i < kFiSnapCount; ++i) {
            const AsyncFiSnapshot& s = asyncSnaps_[i];
            if (s.seq != 0u &&
                s.readyEventVal <= readyGpuVal &&
                s.configGen == curConfigGen &&
                s.composedTex != nil &&
                s.midTex != nil) {
                if (s.seq > newestReady.seq) {
                    newestReady = s;
                }
                if (s.seq > activeAsyncSnap_.seq &&
                    (nextReady.seq == 0u || s.seq < nextReady.seq)) {
                    nextReady = s;
                }
            }
        }
    }

    const uint64_t backlog =
        (activeAsyncSnap_.seq != 0u && newestReady.seq > activeAsyncSnap_.seq)
            ? (newestReady.seq - activeAsyncSnap_.seq)
            : 0u;
    const bool snapFinished = (activeAsyncSnap_.seq == 0u) || (activeAsyncTickIdx_ >= 2);
    // Tolerate a 1-2 frame offscreen GPU buffer inside the 4-slot ring without aborting the
    // current (Mid, Native) pair or starving the very next VSync; only jump ahead when >= 3
    // newer frames are already GPU-complete.
    const bool fellBehind = (activeAsyncSnap_.seq != 0u) && (backlog >= 3u);

    if (snapFinished || fellBehind) {
        if (newestReady.seq == 0u || newestReady.seq <= activeAsyncSnap_.seq) {
            // No newer GPU-completed snapshot yet: skip this VSync without consuming a drawable
            // (zero fake duplicate frames, zero nextDrawable stall, zero swapchain starvation).
            return;
        }
        // On startup/reset or real >= 3-frame backlog jump to newestReady to bound latency;
        // in steady state consume completed snapshots in strict FIFO order (K -> K+1 -> K+2)
        // so normal GPU/CPU jitter never drops a frame and triggers a 2:1 ap_lag/ap_skip stall.
        activeAsyncSnap_ = (activeAsyncSnap_.seq == 0u || fellBehind || nextReady.seq == 0u)
                               ? newestReady
                               : nextReady;
        activeAsyncTickIdx_ = 0;
    }

    if (activeAsyncTickIdx_ >= 2) return;
    if (activeAsyncSnap_.snapIdx >= kFiSnapCount ||
        asyncSlotLiveSeq_[activeAsyncSnap_.snapIdx].load(std::memory_order_acquire) != activeAsyncSnap_.seq) {
        activeAsyncSnap_ = AsyncFiSnapshot{};
        activeAsyncTickIdx_ = 0;
        return;
    }

    @autoreleasepool {
        id<CAMetalDrawable> drawable = [mainL nextDrawable];
        if (!drawable || !drawable.texture) return;
        if (uint32_t(drawable.texture.width) != activeAsyncSnap_.drawW ||
            uint32_t(drawable.texture.height) != activeAsyncSnap_.drawH ||
            asyncSlotLiveSeq_[activeAsyncSnap_.snapIdx].load(std::memory_order_acquire) != activeAsyncSnap_.seq) {
            return;
        }

        const bool isMidTick = (activeAsyncTickIdx_ == 0);
        id<MTLRenderPipelineState> pso = isMidTick ? activeAsyncSnap_.copyCutPso : activeAsyncSnap_.copyPso;
        id<MTLTexture> tex0 = isMidTick ? activeAsyncSnap_.midTex : activeAsyncSnap_.composedTex;
        id<MTLTexture> tex1 = isMidTick ? activeAsyncSnap_.composedTex : nil;
        id<MTLBuffer> cutBuf = isMidTick ? activeAsyncSnap_.sceneCutBuf : nil;
        if (!pso || !tex0) return;

        uint64_t consumedVal = 0;
        if (rt_->SubmitAsyncPresentPass(
                drawable, pso, tex0, tex1, cutBuf,
                activeAsyncSnap_.rectNdc,
                activeAsyncSnap_.readyEventVal,
                activeAsyncSnap_.snapIdx,
                consumedVal,
                &asyncSlotLiveSeq_[activeAsyncSnap_.snapIdx],
                activeAsyncSnap_.seq)) {
            if (consumedVal > 0 && activeAsyncSnap_.snapIdx < kFiSnapCount) {
                fgSnapConsumedVal_[activeAsyncSnap_.snapIdx].store(consumedVal, std::memory_order_release);
            }
            activeAsyncTickIdx_++;
            asyncPresentedDelta_.fetch_add(1u, std::memory_order_relaxed);
            if (isMidTick) {
                asyncInterpolatedDelta_.fetch_add(1u, std::memory_order_relaxed);
            }
        }
    }
}

void MetalPresenter::ReleaseFrameInterpResources() {
    PauseAsyncPacerAndDrain();
    auto releaseObj = [&](auto& obj) {
        if (obj && rt_) {
            if ([obj conformsToProtocol:@protocol(MTLAllocation)]) {
                rt_->UntrackAndDeferRelease(obj);
            }
        }
        obj = nil;
    };
    fgInterpolator_ = nil;
    fgFence_ = nil;
    for (uint32_t i = 0; i < kFiSnapCount; ++i) {
        releaseObj(fgComposedTex_[i]);
        releaseObj(fgMidTex_[i]);
        releaseObj(fgSceneCutFlag_[i]);
        fgSnapConsumedVal_[i].store(0, std::memory_order_relaxed);
        asyncSlotLiveSeq_[i].store(0, std::memory_order_release);
    }
    for (int i = 0; i < 2; ++i) {
        releaseObj(fgHalfColor_[i]);
        releaseObj(fgLuma4_[i]);
        releaseObj(fgLuma16_[i]);
    }
    releaseObj(fgDepthTex_);
    releaseObj(fgMotionTex_);
    releaseObj(fgCoarseMv_);
    releaseObj(fgFineMv_);
    releaseObj(fgCutCounter_);
    fgW_ = fgH_ = 0;
    fgHasPrev_ = false;
    fgDepthCleared_ = false;
}

void MetalPresenter::RecordPresented(uint32_t presentedCount, uint32_t interpolatedCount) {
    const double now = CACurrentMediaTime();
    if (metricsWindowStartS_ <= 0.0) {
        metricsWindowStartS_ = now;
        metricsWindowPresented_ = 0;
        metricsWindowInterpolated_ = 0;
    }
    metricsWindowPresented_ += presentedCount;
    metricsWindowInterpolated_ += interpolatedCount;
    const double elapsed = now - metricsWindowStartS_;
    if (elapsed >= 0.5) {
        lastPresentedFps_ = double(metricsWindowPresented_) / elapsed;
        lastInterpolatedFps_ = double(metricsWindowInterpolated_) / elapsed;
        metricsWindowStartS_ = now;
        metricsWindowPresented_ = 0;
        metricsWindowInterpolated_ = 0;
    }
}

void MetalPresenter::EncodeComposePass(FramePacket& pkt,
                                       id<MTLTexture> targetTex,
                                       uint32_t surfW,
                                       uint32_t surfH,
                                       const ScreenRectPx& topRect,
                                       const ScreenRectPx& botRect,
                                       id<MTLTexture> topSrc,
                                       id<MTLTexture> botSrc,
                                       const NeoDesmumeMetalGraphicsConfig& cfg,
                                       bool needSpatialBarrier,
                                       const DirectScreenBinding* topDirect,
                                       const DirectScreenBinding* botDirect,
                                       uint32_t rotMode,
                                       id<MTLTexture> topPlan,
                                       id<MTLTexture> botPlan) {
    if (!targetTex || !presentPso_) return;

    auto makeUniform = [&](const ScreenRectPx& r, uint32_t srcW, uint32_t srcH) -> NdsPresentUniforms {
        NdsPresentUniforms u{};
        const float W = float(std::max(1u, surfW));
        const float H = float(std::max(1u, surfH));
        // Convert pixel rect (origin top-left) to NDC [-1..1] (origin bottom-left)
        const float ndcX = (r.x / W) * 2.0f - 1.0f;
        const float ndcW = (r.w / W) * 2.0f;
        const float ndcBottomY = 1.0f - ((r.y + r.h) / H) * 2.0f;
        const float ndcH = (r.h / H) * 2.0f;
        u.screenRect[0] = ndcX;
        u.screenRect[1] = ndcBottomY;
        u.screenRect[2] = ndcW;
        u.screenRect[3] = ndcH;
        u.srcTexSize[0] = float(std::max(1u, srcW));
        u.srcTexSize[1] = float(std::max(1u, srcH));
        u.dstPixelSize[0] = r.w;
        u.dstPixelSize[1] = r.h;
        u.postFilter = cfg.postFilter;
        u.sharpness = std::clamp(cfg.sharpness, 0.0f, 1.0f);
        u.saturation = std::clamp(cfg.saturation, 0.0f, 2.0f);
        u.brightness = std::clamp(cfg.brightness, -0.5f, 0.5f);
        u.contrast = std::clamp(cfg.contrast, 0.5f, 2.0f);
        u.gamma = std::clamp(cfg.gamma, 0.5f, 2.2f);
        u.rotMode = rotMode;
        u.texFilterMode = texFilterMode_.load(std::memory_order_relaxed);
        u.visualTheme = visualTheme_.load(std::memory_order_relaxed);
        return u;
    };

    const bool useFastNeutral = IsNeutralPresentFast(cfg);
    const bool useVec2DNeutral = IsNeutralColorGrade(cfg) && (cfg.postFilter >= NEO_NDS_POST_2D_XBRZ);
    id<MTLRenderPipelineState> activePresentPso =
        (useFastNeutral && presentFastPso_)
            ? presentFastPso_
            : ((useVec2DNeutral && presentVec2DFastPso_) ? presentVec2DFastPso_ : presentPso_);
    const bool useSplitDirectVec2D =
        (useVec2DNeutral || (topDirect && topDirect->fusedEnhance) || (botDirect && botDirect->fusedEnhance)) &&
        directPresentBaseVec2DPso_ && directPresentOverVec2DPso_;
    id<MTLRenderPipelineState> activeDirectPso =
        (useFastNeutral && directPresentFastPso_) ? directPresentFastPso_ : directPresentPso_;

#if DM_HAS_METAL4_SDK
    if (pkt.useMetal4 && pkt.m4CmdBuf) {
        if (@available(iOS 26.0, *)) {
            MTL4RenderPassDescriptor* rp = [MTL4RenderPassDescriptor new];
            rp.colorAttachments[0].texture = targetTex;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            rp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
            id<MTL4RenderCommandEncoder> enc =
                [static_cast<id<MTL4CommandBuffer>>(pkt.m4CmdBuf) renderCommandEncoderWithDescriptor:rp];
            if (!enc) return;
            enc.label = @"DesmumeMetal.Compose4";
            if (needSpatialBarrier) {
                // Vertex shader only reads CPU uniform buffer; defer barrier to Fragment stage so TBDR overlaps vertex/tiler.
                [enc barrierAfterQueueStages:(MTLStageDispatch | MTLStageFragment)
                                beforeStages:MTLStageFragment
                           visibilityOptions:MTL4VisibilityOptionDevice];
            }
            id<MTL4ArgumentTable> tv = pkt.m4ArgTableV;
            id<MTL4ArgumentTable> tf = pkt.m4ArgTableF;
            [enc setArgumentTable:tv atStages:MTLRenderStageVertex];
            [enc setArgumentTable:tf atStages:MTLRenderStageFragment];
            id<MTLRenderPipelineState> boundPso = nil;

            auto drawOne = [&](const ScreenRectPx& r, id<MTLTexture> src, const DirectScreenBinding* direct, id<MTLTexture> planTex) {
                if (!r.visible) return;
                const bool useDirect = direct && direct->active && direct->tex3D &&
                                       direct->underTex && direct->overTex && direct->lineBuf &&
                                       activeDirectPso;
                if (useDirect) {
                    NdsPresentUniforms u = makeUniform(r, direct->width3D, direct->height3D);
                    UniformSlice sl = rt_->AllocUniform(pkt.slotIndex, sizeof(u));
                    if (!sl.cpuPtr) return;
                    std::memcpy(sl.cpuPtr, &u, sizeof(u));
                    [tv setAddress:sl.gpuAddress atIndex:0];
                    [tf setAddress:sl.gpuAddress atIndex:0];
                    [tf setAddress:direct->lineBuf.gpuAddress atIndex:1];
                    if (useSplitDirectVec2D) {
                        const bool usePlanDirect = directPresentBaseVec2DPlanPso_ && directPresentOverVec2DPlanPso_ &&
                                                   direct->underPlanTex && direct->overPlanTex;
                        if (usePlanDirect) {
                            const bool useFusedEnh = direct->fusedEnhance && directPresentBaseVec2DPlanEnhPso_ &&
                                                     direct->depthTex && direct->shadowTex;
                            if (useFusedEnh) {
                                NdsFusedPostEnhanceParams ep{};
                                ep.fbWidth = direct->width3D;
                                ep.fbHeight = direct->height3D;
                                ep.shWidth = std::max(1u, direct->shWidth);
                                ep.shHeight = std::max(1u, direct->shHeight);
                                ep.useWBuffer = direct->useWBuffer;
                                ep.shadowMode = direct->shadowMode;
                                ep.aaPreset = direct->aaPreset;
                                ep.clearDepth = direct->clearDepth;
                                UniformSlice esl = rt_->AllocUniform(pkt.slotIndex, sizeof(ep));
                                if (esl.cpuPtr) {
                                    std::memcpy(esl.cpuPtr, &ep, sizeof(ep));
                                    if (boundPso != directPresentBaseVec2DPlanEnhPso_) {
                                        [enc setRenderPipelineState:directPresentBaseVec2DPlanEnhPso_];
                                        boundPso = directPresentBaseVec2DPlanEnhPso_;
                                    }
                                    [tf setTexture:direct->tex3D.gpuResourceID atIndex:0];
                                    [tf setTexture:direct->underTex.gpuResourceID atIndex:1];
                                    [tf setTexture:direct->underPlanTex.gpuResourceID atIndex:2];
                                    [tf setTexture:direct->depthTex.gpuResourceID atIndex:3];
                                    [tf setTexture:direct->shadowTex.gpuResourceID atIndex:4];
                                    [tf setAddress:esl.gpuAddress atIndex:2];
                                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];

                                    [enc setRenderPipelineState:directPresentOverVec2DPlanPso_];
                                    boundPso = directPresentOverVec2DPlanPso_;
                                    [tf setTexture:direct->overTex.gpuResourceID atIndex:0];
                                    [tf setTexture:direct->overPlanTex.gpuResourceID atIndex:1];
                                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
                                    return;
                                }
                            }
                            if (boundPso != directPresentBaseVec2DPlanPso_) {
                                [enc setRenderPipelineState:directPresentBaseVec2DPlanPso_];
                                boundPso = directPresentBaseVec2DPlanPso_;
                            }
                            [tf setTexture:direct->tex3D.gpuResourceID atIndex:0];
                            [tf setTexture:direct->underTex.gpuResourceID atIndex:1];
                            [tf setTexture:direct->underPlanTex.gpuResourceID atIndex:2];
                            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];

                            [enc setRenderPipelineState:directPresentOverVec2DPlanPso_];
                            boundPso = directPresentOverVec2DPlanPso_;
                            [tf setTexture:direct->overTex.gpuResourceID atIndex:0];
                            [tf setTexture:direct->overPlanTex.gpuResourceID atIndex:1];
                            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
                            return;
                        }
                        if (boundPso != directPresentBaseVec2DPso_) {
                            [enc setRenderPipelineState:directPresentBaseVec2DPso_];
                            boundPso = directPresentBaseVec2DPso_;
                        }
                        [tf setTexture:direct->tex3D.gpuResourceID atIndex:0];
                        [tf setTexture:direct->underTex.gpuResourceID atIndex:1];
                        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];

                        [enc setRenderPipelineState:directPresentOverVec2DPso_];
                        boundPso = directPresentOverVec2DPso_;
                        [tf setTexture:direct->overTex.gpuResourceID atIndex:0];
                        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
                        return;
                    }
                    if (boundPso != activeDirectPso) {
                        [enc setRenderPipelineState:activeDirectPso];
                        boundPso = activeDirectPso;
                    }
                    [tf setTexture:direct->tex3D.gpuResourceID atIndex:0];
                    [tf setTexture:direct->underTex.gpuResourceID atIndex:1];
                    [tf setTexture:direct->overTex.gpuResourceID atIndex:2];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
                    return;
                }
                if (!src) return;
                const bool usePlan2D = useVec2DNeutral && presentVec2DPlanPso_ && planTex &&
                                       src.width == 256u && src.height == 192u;
                id<MTLRenderPipelineState> targetPso = usePlan2D ? presentVec2DPlanPso_ : activePresentPso;
                if (boundPso != targetPso) {
                    [enc setRenderPipelineState:targetPso];
                    boundPso = targetPso;
                }
                NdsPresentUniforms u = makeUniform(r, uint32_t(src.width), uint32_t(src.height));
                UniformSlice sl = rt_->AllocUniform(pkt.slotIndex, sizeof(u));
                if (!sl.cpuPtr) return;
                std::memcpy(sl.cpuPtr, &u, sizeof(u));
                [tv setAddress:sl.gpuAddress atIndex:0];
                [tf setAddress:sl.gpuAddress atIndex:0];
                [tf setTexture:src.gpuResourceID atIndex:0];
                if (usePlan2D) {
                    [tf setTexture:planTex.gpuResourceID atIndex:1];
                }
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
            };
            drawOne(topRect, topSrc, topDirect, topPlan);
            drawOne(botRect, botSrc, botDirect, botPlan);
            [enc endEncoding];
            return;
        }
    }
#endif
    if (pkt.m3CmdBuf) {
        MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = targetTex;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
        id<MTLRenderCommandEncoder> enc = [pkt.m3CmdBuf renderCommandEncoderWithDescriptor:rp];
        if (!enc) return;
        enc.label = @"DesmumeMetal.Compose3";
        id<MTLRenderPipelineState> boundPso = nil;
        auto drawOne = [&](const ScreenRectPx& r, id<MTLTexture> src, const DirectScreenBinding* direct, id<MTLTexture> planTex) {
            if (!r.visible) return;
            const bool useDirect = direct && direct->active && direct->tex3D &&
                                   direct->underTex && direct->overTex && direct->lineBuf &&
                                   activeDirectPso;
            if (useDirect) {
                NdsPresentUniforms u = makeUniform(r, direct->width3D, direct->height3D);
                [enc setVertexBytes:&u length:sizeof(u) atIndex:0];
                [enc setFragmentBytes:&u length:sizeof(u) atIndex:0];
                [enc setFragmentBuffer:direct->lineBuf offset:0 atIndex:1];
                if (useSplitDirectVec2D) {
                    const bool usePlanDirect = directPresentBaseVec2DPlanPso_ && directPresentOverVec2DPlanPso_ &&
                                               direct->underPlanTex && direct->overPlanTex;
                    if (usePlanDirect) {
                        const bool useFusedEnh = direct->fusedEnhance && directPresentBaseVec2DPlanEnhPso_ &&
                                                 direct->depthTex && direct->shadowTex;
                        if (useFusedEnh) {
                            NdsFusedPostEnhanceParams ep{};
                            ep.fbWidth = direct->width3D;
                            ep.fbHeight = direct->height3D;
                            ep.shWidth = std::max(1u, direct->shWidth);
                            ep.shHeight = std::max(1u, direct->shHeight);
                            ep.useWBuffer = direct->useWBuffer;
                            ep.shadowMode = direct->shadowMode;
                            ep.aaPreset = direct->aaPreset;
                            ep.clearDepth = direct->clearDepth;
                            if (boundPso != directPresentBaseVec2DPlanEnhPso_) {
                                [enc setRenderPipelineState:directPresentBaseVec2DPlanEnhPso_];
                                boundPso = directPresentBaseVec2DPlanEnhPso_;
                            }
                            [enc setFragmentTexture:direct->tex3D atIndex:0];
                            [enc setFragmentTexture:direct->underTex atIndex:1];
                            [enc setFragmentTexture:direct->underPlanTex atIndex:2];
                            [enc setFragmentTexture:direct->depthTex atIndex:3];
                            [enc setFragmentTexture:direct->shadowTex atIndex:4];
                            [enc setFragmentBytes:&ep length:sizeof(ep) atIndex:2];
                            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];

                            [enc setRenderPipelineState:directPresentOverVec2DPlanPso_];
                            boundPso = directPresentOverVec2DPlanPso_;
                            [enc setFragmentTexture:direct->overTex atIndex:0];
                            [enc setFragmentTexture:direct->overPlanTex atIndex:1];
                            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
                            return;
                        }
                        if (boundPso != directPresentBaseVec2DPlanPso_) {
                            [enc setRenderPipelineState:directPresentBaseVec2DPlanPso_];
                            boundPso = directPresentBaseVec2DPlanPso_;
                        }
                        [enc setFragmentTexture:direct->tex3D atIndex:0];
                        [enc setFragmentTexture:direct->underTex atIndex:1];
                        [enc setFragmentTexture:direct->underPlanTex atIndex:2];
                        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];

                        [enc setRenderPipelineState:directPresentOverVec2DPlanPso_];
                        boundPso = directPresentOverVec2DPlanPso_;
                        [enc setFragmentTexture:direct->overTex atIndex:0];
                        [enc setFragmentTexture:direct->overPlanTex atIndex:1];
                        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
                        return;
                    }
                    if (boundPso != directPresentBaseVec2DPso_) {
                        [enc setRenderPipelineState:directPresentBaseVec2DPso_];
                        boundPso = directPresentBaseVec2DPso_;
                    }
                    [enc setFragmentTexture:direct->tex3D atIndex:0];
                    [enc setFragmentTexture:direct->underTex atIndex:1];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];

                    [enc setRenderPipelineState:directPresentOverVec2DPso_];
                    boundPso = directPresentOverVec2DPso_;
                    [enc setFragmentTexture:direct->overTex atIndex:0];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
                    return;
                }
                if (boundPso != activeDirectPso) {
                    [enc setRenderPipelineState:activeDirectPso];
                    boundPso = activeDirectPso;
                }
                [enc setFragmentTexture:direct->tex3D atIndex:0];
                [enc setFragmentTexture:direct->underTex atIndex:1];
                [enc setFragmentTexture:direct->overTex atIndex:2];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
                return;
            }
            if (!src) return;
            const bool usePlan2D = useVec2DNeutral && presentVec2DPlanPso_ && planTex &&
                                   src.width == 256u && src.height == 192u;
            id<MTLRenderPipelineState> targetPso = usePlan2D ? presentVec2DPlanPso_ : activePresentPso;
            if (boundPso != targetPso) {
                [enc setRenderPipelineState:targetPso];
                boundPso = targetPso;
            }
            NdsPresentUniforms u = makeUniform(r, uint32_t(src.width), uint32_t(src.height));
            [enc setVertexBytes:&u length:sizeof(u) atIndex:0];
            [enc setFragmentBytes:&u length:sizeof(u) atIndex:0];
            [enc setFragmentTexture:src atIndex:0];
            if (usePlan2D) {
                [enc setFragmentTexture:planTex atIndex:1];
            }
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
        };
        drawOne(topRect, topSrc, topDirect, topPlan);
        drawOne(botRect, botSrc, botDirect, botPlan);
        [enc endEncoding];
    }
}

void MetalPresenter::Present(const DualScreenFrame& frame, PresentMetrics& outMetrics) {
    outMetrics = PresentMetrics{};
    if (!rt_ || !device_ || paused_.load(std::memory_order_acquire)) return;
    if (!EnsurePipelines()) return;

    CAMetalLayer* layer = nil;
    CAMetalLayer* extLayer = nil;
    uint32_t surfW = 1, surfH = 1;
    bool portrait = false;
    uint64_t curLayerConfigGen = 0;
    {
        std::lock_guard<std::mutex> lk(layerMutex_);
        layer = mainLayer_;
        extLayer = externalLayer_;
        surfW = surfaceW_;
        surfH = surfaceH_;
        portrait = isPortrait_;
        curLayerConfigGen = layerConfigGen_;
    }
    if (!layer || surfW < 2 || surfH < 2) return;

    NeoDesmumeMetalGraphicsConfig cfg{};
    bool useCustomRects = false;
    float customTopNorm[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    float customBotNorm[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    {
        std::lock_guard<std::mutex> lk(cfgMutex_);
        cfg = cfg_;
        useCustomRects = customRectsEnabled_;
        std::memcpy(customTopNorm, customTopNorm_, sizeof(customTopNorm));
        std::memcpy(customBotNorm, customBotNorm_, sizeof(customBotNorm));
    }

    @autoreleasepool {
        // 1. Compute dual-screen layout FIRST so we know whether each screen needs MetalFX Spatial
        //    (tiled input) vs high-res direct sampling (fast linear UMA memcpy ring).
        ScreenRectPx topRect{}, botRect{};
        uint32_t rotMode = 0u;
        ComputeLayout(surfW, surfH, portrait, cfg, topRect, botRect,
                      useCustomRects, customTopNorm, customBotNorm, &rotMode);
        {
            std::lock_guard<std::mutex> lk(layerMutex_);
            lastTopRect_ = topRect;
            lastBottomRect_ = botRect;
            lastRotMode_ = rotMode;
        }

        // In Book Mode (90 deg CCW/CW), source DS textures are 4:3 while screen rects are 3:4:
        // pass swapped target dims to MetalFX Spatial so it upscales in exact 4:3 before rotation.
        const uint32_t topOutW = uint32_t(std::lround(rotMode != 0u ? topRect.h : topRect.w));
        const uint32_t topOutH = uint32_t(std::lround(rotMode != 0u ? topRect.w : topRect.h));
        const uint32_t botOutW = uint32_t(std::lround(rotMode != 0u ? botRect.h : botRect.w));
        const uint32_t botOutH = uint32_t(std::lround(rotMode != 0u ? botRect.w : botRect.h));
        // Bypass MetalFX Spatial on native/low-res pure-2D screens (<= 512px) when vector 2D / smooth-text
        // post-filtering is active, so 2D text & sprites go straight through our anti-pixel shader to Retina.
        const bool bypassSpatialFor2D = (cfg.postFilter >= NEO_NDS_POST_2D_XBRZ);
        const bool superResTop = frame.direct3D[0].active && frame.direct3D[0].superResActive;
        const bool superResBot = frame.direct3D[1].active && frame.direct3D[1].superResActive;
        const bool willSpatialTop = cfg.metalfxSpatial && topRect.visible && !superResTop &&
                                    frame.topWidth >= 32 && frame.topHeight >= 32 &&
                                    (!bypassSpatialFor2D || frame.topWidth > 512u) &&
                                    topOutW > frame.topWidth && topOutH > frame.topHeight;
        const bool willSpatialBot = cfg.metalfxSpatial && botRect.visible && !superResBot &&
                                    frame.bottomWidth >= 32 && frame.bottomHeight >= 32 &&
                                    (!bypassSpatialFor2D || frame.bottomWidth > 512u) &&
                                    botOutW > frame.bottomWidth && botOutH > frame.bottomHeight;

        // 2. Ensure the 2-slot screen upload rings cannot overwrite a frame still being read on queue4_,
        //    then upload DS top & bottom screens (or tiny 256x192 under/over planes for GPU-Direct 3D).
        rt_->WaitTimelineLag(2u);
        const double upT0 = CACurrentMediaTime();
        bool topChanged = true;
        bool botChanged = true;
        DirectScreenBinding directBind[2]{};
        DirectScreenBinding composeDirect[2]{};
        DirectScreenBinding captureDirectBind{};
        bool directPrecompUsed[2] = {false, false};
        bool composeReadVramBank[4] = {false, false, false, false};
        int32_t wait3dSlot = -1;
        uint64_t wait3dReadyVal = 0;

        id<MTLTexture> topUploaded = nil;
        id<MTLTexture> botUploaded = nil;
        for (int s = 0; s < 2; ++s) {
            const bool wantSpatial = (s == 0) ? willSpatialTop : willSpatialBot;
            const Direct3DScreenInfo& d3d = frame.direct3D[s];
            id<MTLTexture> srcTex = nil;
            uint32_t srcW = d3d.width3D;
            uint32_t srcH = d3d.height3D;
            if (d3d.active) {
                if (d3d.vramBlock >= 0 && d3d.vramBlock < 4) {
                    const int vb = int(d3d.vramBlock);
                    if (vramCaptureHasData_[vb] && vramCaptureTex_[vb]) {
                        srcTex = vramCaptureTex_[vb];
                        srcW = vramCaptureW_[vb];
                        srcH = vramCaptureH_[vb];
                        composeReadVramBank[vb] = true;
                        vramCaptureIdleFrames_[vb] = 0;
                    }
                } else {
                    srcTex = d3d.tex3D;
                }
            }
            const bool canDirect = d3d.active && srcTex && d3d.underRgba && d3d.overRgba && d3d.line3D &&
                                   directPresentPso_ && (!wantSpatial || directPrecompPso_);
            if (canDirect) {
                // Free any stale 19.66 MiB linear CPU upload buffers once this slot runs GPU-direct
                if (screenIsLinear_[s] || screenLinBuf_[s][0] || screenTiledTex_[s][0]) {
                    ReleaseScreenSlot(s);
                }
                directBind[s] = UploadDirectPlanes(s, srcTex, srcW, srcH,
                                                   d3d.underRgba, d3d.overRgba, d3d.line3D);
                if (directBind[s].active && d3d.vramBlock < 0 && d3d.fusedEnhance) {
                    directBind[s].depthTex = d3d.depthTex;
                    directBind[s].shadowTex = d3d.shadowTex;
                    directBind[s].shWidth = d3d.shWidth;
                    directBind[s].shHeight = d3d.shHeight;
                    directBind[s].useWBuffer = d3d.useWBuffer;
                    directBind[s].shadowMode = d3d.shadowMode;
                    directBind[s].aaPreset = d3d.aaPreset;
                    directBind[s].clearDepth = d3d.clearDepth;
                    directBind[s].fusedEnhance = true;
                }
            }
            if (directBind[s].active) {
                if (d3d.slot3D >= 0 && d3d.readyEventVal3D > 0) {
                    wait3dSlot = d3d.slot3D;
                    wait3dReadyVal = d3d.readyEventVal3D;
                }
                {
                    std::lock_guard<std::mutex> clk(captureMutex_);
                    lastScreenTex_[s] = nil;
                    lastScreenW_[s] = directBind[s].width3D;
                    lastScreenH_[s] = directBind[s].height3D;
                    lastScreenIsDirect_[s] = true;
                    lastDirectBind_[s] = directBind[s];
                }
                if (wantSpatial) {
                    id<MTLTexture> preTex = EnsureDirectPrecompTex(s, directBind[s].width3D, directBind[s].height3D);
                    if (preTex) {
                        directPrecompUsed[s] = true;
                        if (s == 0) {
                            topUploaded = preTex;
                            topChanged = true;
                        } else {
                            botUploaded = preTex;
                            botChanged = true;
                        }
                    } else {
                        composeDirect[s] = directBind[s];
                    }
                } else {
                    composeDirect[s] = directBind[s];
                }
            } else {
                const void* rgba = (s == 0) ? frame.topRgba : frame.bottomRgba;
                const uint32_t rw = (s == 0) ? frame.topWidth : frame.bottomWidth;
                const uint32_t rh = (s == 0) ? frame.topHeight : frame.bottomHeight;
                bool* chg = (s == 0) ? &topChanged : &botChanged;
                id<MTLTexture> up = UploadScreenTexture(s, rgba, rw, rh, wantSpatial, chg);
                if (s == 0) topUploaded = up;
                else botUploaded = up;
            }
        }
        for (int s = 0; s < 2; ++s) {
            if (!directPrecompUsed[s] && directPrecompTex_[s]) {
                ReleaseDirectPrecompTex(s);
            }
        }

        // Upload capture-only 2D planes when DISPCAPCNT SrcA==0 does not reuse an already uploaded screen slot
        const DirectVramCaptureInfo& capInfo = frame.directCapture;
        const bool capHasSrcA = (capInfo.srcMode != 1u);
        const bool runDirectCapture = capInfo.active && capInfo.writeBlock < 4u &&
                                      (!capHasSrcA || capInfo.tex3D != nil) &&
                                      capInfo.width > 0 && capInfo.height > 0;
        const DirectScreenBinding* capBindPtr = nullptr;
        if (runDirectCapture) {
            if (capHasSrcA && capInfo.slot3D >= 0 && capInfo.readyEventVal3D > 0) {
                wait3dSlot = capInfo.slot3D;
                wait3dReadyVal = capInfo.readyEventVal3D;
            }
            if (capHasSrcA && !capInfo.src3DOnly) {
                if (capInfo.reuseScreenSlot >= 0 && capInfo.reuseScreenSlot <= 1 &&
                    directBind[capInfo.reuseScreenSlot].active &&
                    directBind[capInfo.reuseScreenSlot].tex3D == capInfo.tex3D) {
                    capBindPtr = &directBind[capInfo.reuseScreenSlot];
                } else if (capInfo.underRgba && capInfo.overRgba && capInfo.line3D) {
                    captureDirectBind = UploadDirectPlanes(2, capInfo.tex3D, capInfo.width, capInfo.height,
                                                           capInfo.underRgba, capInfo.overRgba, capInfo.line3D);
                    if (captureDirectBind.active) {
                        capBindPtr = &captureDirectBind;
                    }
                }
            }
        }
        // Reclaim idle GPU VRAM capture banks & auxiliary blend scratch after 180 frames (~3s).
        for (int b = 0; b < 4; ++b) {
            const bool activeThisFrame =
                composeReadVramBank[b] ||
                (runDirectCapture && (int(capInfo.writeBlock) == b ||
                                      (capInfo.srcMode != 0u && capInfo.readIsGpu && !capInfo.readIsBlank && int(capInfo.readBlock) == b)));
            if (activeThisFrame) {
                vramCaptureIdleFrames_[b] = 0;
            } else if (vramCaptureTex_[b] != nil) {
                vramCaptureIdleFrames_[b]++;
                if (vramCaptureIdleFrames_[b] > 180u &&
                    (!rt_ || rt_->IsTimelineComplete(vramCaptureTimelineVal_[b]))) {
                    ReleaseVramCaptureBank(b);
                }
            }
        }
        if (vramCaptureScratchTex_ != nil) {
            const bool scratchUsed = runDirectCapture && capInfo.srcMode != 0u &&
                                     capInfo.readIsGpu && !capInfo.readIsBlank &&
                                     capInfo.readBlock == capInfo.writeBlock;
            if (scratchUsed) {
                vramCaptureScratchIdleFrames_ = 0;
            } else if (++vramCaptureScratchIdleFrames_ > 180u) {
                if (rt_) rt_->UntrackAndDeferRelease(vramCaptureScratchTex_);
                vramCaptureScratchTex_ = nil;
                vramCaptureScratchW_ = vramCaptureScratchH_ = 0;
                vramCaptureScratchIdleFrames_ = 0;
            }
        }
        if (vramSrcBNativeTex_[0] != nil || vramSrcBNativeTex_[1] != nil) {
            const bool natSrcBUsed = runDirectCapture && capInfo.srcMode != 0u &&
                                     !capInfo.readIsGpu && !capInfo.readIsBlank && capInfo.srcBNative16 != nullptr;
            if (natSrcBUsed) {
                vramSrcBIdleFrames_ = 0;
            } else if (++vramSrcBIdleFrames_ > 180u) {
                for (int i = 0; i < 2; ++i) {
                    if (vramSrcBNativeTex_[i] && rt_) rt_->UntrackAndDeferRelease(vramSrcBNativeTex_[i]);
                    vramSrcBNativeTex_[i] = nil;
                }
                vramSrcBIdleFrames_ = 0;
            }
        }
        outMetrics.uploadMs = (CACurrentMediaTime() - upT0) * 1000.0;

        // 3. Optional genuine Apple MetalFX Spatial Upscaling per screen (reuses cached output on static screens)
        id<MTLTexture> topSrc = topUploaded;
        id<MTLTexture> botSrc = botUploaded;
        bool spatialRanTop = false;
        bool spatialRanBot = false;
        bool spatialActiveTop = false;
        bool spatialActiveBot = false;

        auto releaseSpatialSlot = [&](int slot) {
            if (mfxOutTex_[slot]) {
                rt_->UntrackAndDeferRelease(mfxOutTex_[slot]);
                mfxOutTex_[slot] = nil;
            }
            mfxSpatial_[slot] = nil;
            mfxSpatialFence_[slot] = nil;
            mfxInW_[slot] = mfxInH_[slot] = mfxOutW_[slot] = mfxOutH_[slot] = 0;
            mfxOutValid_[slot] = false;
        };

        if (cfg.metalfxSpatial) {
            if (willSpatialTop && topUploaded) {
                id<MTLTexture> upscaled = EnsureMetalFXSpatial(
                    0, frame.topWidth, frame.topHeight, topOutW, topOutH);
                if (upscaled) {
                    topSrc = upscaled;
                    spatialActiveTop = true;
                    spatialRanTop = topChanged || !mfxOutValid_[0];
                } else if (mfxOutTex_[0] || mfxSpatial_[0]) {
                    releaseSpatialSlot(0);
                }
            } else if (mfxOutTex_[0] || mfxSpatial_[0]) {
                releaseSpatialSlot(0);
            }
            if (willSpatialBot && botUploaded) {
                id<MTLTexture> upscaled = EnsureMetalFXSpatial(
                    1, frame.bottomWidth, frame.bottomHeight, botOutW, botOutH);
                if (upscaled) {
                    botSrc = upscaled;
                    spatialActiveBot = true;
                    spatialRanBot = botChanged || !mfxOutValid_[1];
                } else if (mfxOutTex_[1] || mfxSpatial_[1]) {
                    releaseSpatialSlot(1);
                }
            } else if (mfxOutTex_[1] || mfxSpatial_[1]) {
                releaseSpatialSlot(1);
            }
        } else {
            if (mfxOutTex_[0] || mfxSpatial_[0]) releaseSpatialSlot(0);
            if (mfxOutTex_[1] || mfxSpatial_[1]) releaseSpatialSlot(1);
        }

        // Compute tight 16-px aligned active bounding box enclosing all visible DS screens so
        // MetalFX FI optical-flow & interpolation never waste 20-40% GPU/VRAM on black borders.
        uint32_t fiBoxX = 0, fiBoxY = 0, fiBoxW = surfW, fiBoxH = surfH;
        {
            float minX = float(surfW), minY = float(surfH), maxX = 0.0f, maxY = 0.0f;
            if (topRect.visible && topRect.w > 0.0f && topRect.h > 0.0f) {
                minX = std::min(minX, topRect.x);
                minY = std::min(minY, topRect.y);
                maxX = std::max(maxX, topRect.x + topRect.w);
                maxY = std::max(maxY, topRect.y + topRect.h);
            }
            if (botRect.visible && botRect.w > 0.0f && botRect.h > 0.0f) {
                minX = std::min(minX, botRect.x);
                minY = std::min(minY, botRect.y);
                maxX = std::max(maxX, botRect.x + botRect.w);
                maxY = std::max(maxY, botRect.y + botRect.h);
            }
            if (maxX > minX + 1.0f && maxY > minY + 1.0f) {
                const uint32_t x0 = uint32_t(std::clamp(int(std::floor(minX)), 0, int(surfW))) & ~15u;
                const uint32_t y0 = uint32_t(std::clamp(int(std::floor(minY)), 0, int(surfH))) & ~15u;
                const uint32_t x1 = std::min(
                    surfW, (uint32_t(std::clamp(int(std::ceil(maxX)), 0, int(surfW))) + 15u) & ~15u);
                const uint32_t y1 = std::min(
                    surfH, (uint32_t(std::clamp(int(std::ceil(maxY)), 0, int(surfH))) + 15u) & ~15u);
                if (x1 >= x0 + 128u && y1 >= y0 + 128u) {
                    fiBoxX = x0;
                    fiBoxY = y0;
                    fiBoxW = x1 - x0;
                    fiBoxH = y1 - y0;
                }
            }
        }
        ScreenRectPx fiTopRect = topRect;
        ScreenRectPx fiBotRect = botRect;
        diagFiBoxW_.store(fiBoxW, std::memory_order_relaxed);
        diagFiBoxH_.store(fiBoxH, std::memory_order_relaxed);
        diagPostFilter_.store(cfg.postFilter, std::memory_order_relaxed);
        fiTopRect.x -= float(fiBoxX);
        fiTopRect.y -= float(fiBoxY);
        fiBotRect.x -= float(fiBoxX);
        fiBotRect.y -= float(fiBoxY);
        const float Wf = float(std::max(1u, surfW));
        const float Hf = float(std::max(1u, surfH));
        const float fiRectNdc[4] = {
            (float(fiBoxX) / Wf) * 2.0f - 1.0f,
            1.0f - (float(fiBoxY + fiBoxH) / Hf) * 2.0f,
            (float(fiBoxW) / Wf) * 2.0f,
            (float(fiBoxH) / Hf) * 2.0f,
        };

        // 4. Decide whether Apple MetalFX Frame Interpolation runs this frame
        //    (DS native is already 59.83 Hz, so FI requires ProMotion >= 100 Hz and 120 Hz target).
        const bool wantFI = (cfg.frameInterpMode == NEO_NDS_FI_METALFX) && !cfg.fastForward;
        bool fiReady = false;
        const char* fiStatus = "off";
        if (wantFI) {
            if (IsThermalOrPowerConstrained()) {
                fiStatus = "paused_thermal";
                if (fgInterpolator_) ReleaseFrameInterpResources();
            } else if (cfg.frameInterpTargetHz < 100) {
                fiStatus = "bypass:native_at_60hz";
                if (fgInterpolator_) ReleaseFrameInterpResources();
            } else if (extLayer != nil) {
                fiStatus = "bypass:airplay";
                if (fgInterpolator_) ReleaseFrameInterpResources();
            } else if (maxDisplayHz_.load(std::memory_order_acquire) < 100u) {
                fiStatus = "unsupported_60hz";
                if (fgInterpolator_) ReleaseFrameInterpResources();
            } else if (!MetalRuntime::DeviceSupportsMetalFXFrameInterp(device_)) {
                fiStatus = "unsupported_ios";
            } else if (EnsureFrameInterpResources(fiBoxW, fiBoxH)) {
                fiReady = true;
                fiStatus = fgUsesMetal4_ ? "active_metal4" : "active_metal3";
            } else {
                fiStatus = "init_failed";
            }
        } else if (fgInterpolator_ || fgComposedTex_[0]) {
            // Free FI GPU buffers immediately when user disables FI
            ReleaseFrameInterpResources();
        }

        const double nowS = CACurrentMediaTime();
        const double dtS = (fgLastNativeTimeS_ > 0.0) ? (nowS - fgLastNativeTimeS_) : 0.0;
        fgLastNativeTimeS_ = nowS;

        FramePacket pkt = rt_->BeginFrame(@"DesmumeMetal.Present");
        if (wait3dReadyVal > 0 && wait3dSlot >= 0) {
            rt_->EncodeWaitFor3D(pkt, wait3dReadyVal, wait3dSlot);
        }
        for (int s = 0; s < 2; ++s) {
            if (directPrecompUsed[s] && directPrecompTex_[s]) {
                EncodeDirectPrecompPass(pkt, directPrecompTex_[s], directBind[s], false, false, cfg.postFilter);
            }
        }

        // Helper: encode MetalFX Spatial scalers into this command buffer
        auto encodeSpatial = [&]() {
#if DM_HAS_METALFX_SDK
            for (int s = 0; s < 2; ++s) {
                const bool active = (s == 0) ? spatialRanTop : spatialRanBot;
                if (!active || !mfxSpatial_[s] || !mfxOutTex_[s]) continue;
                id<MTLTexture> inTex = (s == 0) ? topUploaded : botUploaded;
                if (!inTex) continue;
#if DM_HAS_METAL4_SDK
                if (pkt.useMetal4 && mfxSpatialIsM4_[s]) {
                    if (@available(iOS 26.0, *)) {
                        id<MTL4FXSpatialScaler> s4 = mfxSpatial_[s];
                        s4.colorTexture = inTex;
                        s4.outputTexture = mfxOutTex_[s];
                        [s4 encodeToCommandBuffer:pkt.m4CmdBuf];
                        s4.colorTexture = nil;
                        s4.outputTexture = nil;
                        mfxOutValid_[s] = true;
                        continue;
                    }
                }
#endif
                if (!pkt.useMetal4 && !mfxSpatialIsM4_[s]) {
                    id<MTLFXSpatialScaler> s3 = mfxSpatial_[s];
                    s3.colorTexture = inTex;
                    s3.outputTexture = mfxOutTex_[s];
                    [s3 encodeToCommandBuffer:pkt.m3CmdBuf];
                    s3.colorTexture = nil;
                    s3.outputTexture = nil;
                    mfxOutValid_[s] = true;
                }
            }
#endif
        };

        const int preSpTok = (spatialRanTop || spatialRanBot) ? rt_->BeginPresGpuPass(pkt, GpuPresPassStage::PreSpatial) : -1;
        encodeSpatial();
        rt_->EndPresGpuPass(pkt, preSpTok);
        const bool anySpatialRan = spatialRanTop || spatialRanBot;

        id<MTLTexture> topPlanTex = nil;
        id<MTLTexture> botPlanTex = nil;
        bool ranVec2DPlan = false;
        const bool anyFusedDirect = (composeDirect[0].active && composeDirect[0].fusedEnhance) ||
                                    (composeDirect[1].active && composeDirect[1].fusedEnhance);
        const bool allowFusedNext = IsNeutralColorGrade(cfg) &&
                                    (cfg.postFilter >= NEO_NDS_POST_2D_XBRZ) &&
                                    (vec2dPlanPso_ != nil) &&
                                    (directPresentBaseVec2DPlanEnhPso_ != nil) &&
                                    (directPresentOverVec2DPlanPso_ != nil) &&
                                    !willSpatialTop && !willSpatialBot &&
                                    (!composeDirect[0].active || (composeDirect[0].width3D > topOutW && composeDirect[0].height3D > topOutH)) &&
                                    (!composeDirect[1].active || (composeDirect[1].width3D > botOutW && composeDirect[1].height3D > botOutH));
        SetMetal3DFusedPostEnhanceAllowed(allowFusedNext);
        const bool useVec2DPlanMode =
            (IsNeutralColorGrade(cfg) && (cfg.postFilter >= NEO_NDS_POST_2D_XBRZ) &&
             vec2dPlanPso_ != nil) || anyFusedDirect;
        if (useVec2DPlanMode) {
            const bool wantTopPlan = topRect.visible && !spatialActiveTop;
            const bool wantBotPlan = botRect.visible && !spatialActiveBot;
            const int v2pTok = rt_->BeginPresGpuPass(pkt, GpuPresPassStage::Vec2DPlan);
            ranVec2DPlan = EncodeVec2DPlanPass(
                pkt, composeDirect,
                topSrc, topChanged, wantTopPlan,
                botSrc, botChanged, wantBotPlan,
                cfg.postFilter >= NEO_NDS_POST_HD_SMOOTH,
                topPlanTex, botPlanTex);
            rt_->EndPresGpuPass(pkt, v2pTok);
        } else {
            bool anyPlanAlloc = false;
            for (int s = 0; s < 2; ++s) {
                for (int r = 0; r < 2; ++r) {
                    if (vec2dScreenPlanTex_[s][r] || vec2dDirectUnderPlanTex_[s][r] || vec2dDirectOverPlanTex_[s][r]) {
                        anyPlanAlloc = true;
                    }
                }
            }
            if (anyPlanAlloc) {
                ReleaseVec2DPlanTextures();
            }
        }
        const bool needComposeBarrier = anySpatialRan || ranVec2DPlan;

        // 5. Path A: Genuine Apple MetalFX Frame Interpolation (iOS 26+, 120 Hz ProMotion)
        //    Decoupled Metal 4 architecture:
        //      - Offscreen queue4_: Spatial + Compose + Optical Flow + MetalFX FI into triple-buffered
        //        snapshot slot `snapIdx`, signaling fiReadyEvent_ WITHOUT ever calling nextDrawable!
        //      - Dedicated 120 Hz CADisplayLink thread + presentQueue4_: acquires 1 single drawable per
        //        8.33 ms VSync tick (Mid then crisp Native), zero EmuThread blocking, zero queue4_ stall!
        //      - Metal 3 fallback (or warmup frame): synchronous 3-CB split presentation.
        if (fiReady && fgInterpolator_ && fgComposedTex_[0]) {
            const uint32_t curr = fgSlot_;
            const uint32_t prev = curr ^ 1u;

            // Anchor optical-flow deltaTime strictly to nominal DS frame period (never stalled
            // wall-clock dtS, eliminating positive-feedback pacing spirals).
            constexpr double kNomDt = 1.0 / 59.8261;
            const bool steadyDt = (dtS >= 0.0005 && dtS <= 0.120);
            const bool doInterp = fgHasPrev_ && steadyDt && !paused_.load(std::memory_order_acquire);
            if (!steadyDt) {
                fgResetNext_ = true;
            }

            const bool useAsyncPacer = doInterp && pkt.useMetal4 && fgUsesMetal4_ &&
                                       rt_->IsAsyncPresentReady() && (extLayer == nil);
            if (!useAsyncPacer && asyncPacerEnabled_.load(std::memory_order_acquire)) {
                PauseAsyncPacerAndDrain();
            }

            const uint32_t snapIdx = useAsyncPacer ? (fgSnapCursor_ % kFiSnapCount) : 0u;
            if (useAsyncPacer) {
                fgSnapCursor_++;
                // Invalidate this slot before queue4_ overwrites its textures/buffer so PresentThread
                // can never concurrently submit a read of a recycled slot.
                std::lock_guard<std::mutex> slk(asyncSnapMutex_);
                asyncSnaps_[snapIdx] = AsyncFiSnapshot{};
                asyncSlotLiveSeq_[snapIdx].store(0u, std::memory_order_release);
            }
            id<MTLTexture> composedTex = fgComposedTex_[snapIdx];
            id<MTLTexture> midTex = fgMidTex_[snapIdx];
            id<MTLBuffer> cutBuf = fgSceneCutFlag_[snapIdx];

            // Compose native DS dual-screen frame into tight active-box composedTex (fiBoxW x fiBoxH)
            const int cmpTok = rt_->BeginPresGpuPass(pkt, GpuPresPassStage::Compose);
            EncodeComposePass(pkt, composedTex, fiBoxW, fiBoxH, fiTopRect, fiBotRect, topSrc, botSrc, cfg,
                              needComposeBarrier, &composeDirect[0], &composeDirect[1], rotMode, topPlanTex, botPlanTex);
            rt_->EndPresGpuPass(pkt, cmpTok);
            // Run GPU-Direct DISPCAPCNT -> VRAM capture AFTER Compose so same-bank read sees N-1 (DS hardware order)
            if (runDirectCapture) {
                outMetrics.didRunDirectCapture =
                    EncodeDirectCapturePass(pkt, capInfo, capBindPtr, composeReadVramBank[capInfo.writeBlock]);
            }

            // Clear flat depth texture once (1.0)
            if (!fgDepthCleared_) {
#if DM_HAS_METAL4_SDK
                if (pkt.useMetal4 && pkt.m4CmdBuf) {
                    if (@available(iOS 26.0, *)) {
                        MTL4RenderPassDescriptor* drp = [MTL4RenderPassDescriptor new];
                        drp.colorAttachments[0].texture = fgDepthTex_;
                        drp.colorAttachments[0].loadAction = MTLLoadActionClear;
                        drp.colorAttachments[0].storeAction = MTLStoreActionStore;
                        drp.colorAttachments[0].clearColor = MTLClearColorMake(1.0, 0.0, 0.0, 1.0);
                        id<MTL4RenderCommandEncoder> denc =
                            [static_cast<id<MTL4CommandBuffer>>(pkt.m4CmdBuf) renderCommandEncoderWithDescriptor:drp];
                        [denc endEncoding];
                    }
                } else
#endif
                if (pkt.m3CmdBuf) {
                    MTLRenderPassDescriptor* drp = [MTLRenderPassDescriptor renderPassDescriptor];
                    drp.colorAttachments[0].texture = fgDepthTex_;
                    drp.colorAttachments[0].loadAction = MTLLoadActionClear;
                    drp.colorAttachments[0].storeAction = MTLStoreActionStore;
                    drp.colorAttachments[0].clearColor = MTLClearColorMake(1.0, 0.0, 0.0, 1.0);
                    id<MTLRenderCommandEncoder> denc = [pkt.m3CmdBuf renderCommandEncoderWithDescriptor:drp];
                    [denc endEncoding];
                }
                fgDepthCleared_ = true;
            }

            // Encode luma pyramid + optional optical flow motion search
            auto encodeFlow4 = [&](bool doMotion) {
#if DM_HAS_METAL4_SDK
                if (@available(iOS 26.0, *)) {
                    id<MTL4CommandBuffer> m4cb = pkt.m4CmdBuf;
                    id<MTL4ComputeCommandEncoder> enc = [m4cb computeCommandEncoder];
                    if (!enc) return;
                    enc.label = @"DesmumeMetal.FG.LumaFlow4";
                    // Zero fgCutCounter_ up front (independent of composedTex) so blit overlaps with luma + coarse.
                    if (doMotion) {
                        [enc fillBuffer:fgCutCounter_ range:NSMakeRange(0, 16) value:0];
                    }
                    [enc barrierAfterQueueStages:MTLStageFragment
                                    beforeStages:MTLStageDispatch
                               visibilityOptions:MTL4VisibilityOptionDevice];
                    id<MTL4ArgumentTable> tc = pkt.m4ArgTableC;
                    [enc setArgumentTable:tc];

                    [enc setComputePipelineState:fgLumaPso_];
                    [tc setTexture:composedTex.gpuResourceID atIndex:0];
                    [tc setTexture:fgLuma4_[curr].gpuResourceID atIndex:1];
                    [tc setTexture:fgLuma16_[curr].gpuResourceID atIndex:2];
                    [tc setTexture:fgHalfColor_[curr].gpuResourceID atIndex:3];
                    [enc dispatchThreadgroups:MTLSizeMake((fgMvW_ + 15u) / 16u, (fgMvH_ + 15u) / 16u, 1)
                        threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

                    if (doMotion) {
                        UniformSlice uSlice = rt_->AllocUniform(pkt.slotIndex, 256);
                        if (uSlice.cpuPtr) {
                            uint8_t* pbase = static_cast<uint8_t*>(uSlice.cpuPtr);
                            NdsFGMatchParams coarseP = {
                                uint32_t(fgLuma16_[curr].width), uint32_t(fgLuma16_[curr].height),
                                fgCoarseBx_, fgCoarseBy_, 0u, 0u, 1u, 0u
                            };
                            NdsFGMatchParams fineP = {
                                fgMvW_, fgMvH_, fgFineBx_, fgFineBy_, fgCoarseBx_, fgCoarseBy_, 4u, 0u
                            };
                            uint32_t dims[4] = {fgMvW_, fgMvH_, fgFineBx_, fgFineBy_};
                            std::memcpy(pbase + 0, &coarseP, sizeof(coarseP));
                            std::memcpy(pbase + 64, &fineP, sizeof(fineP));
                            std::memcpy(pbase + 128, dims, sizeof(dims));

                            [enc barrierAfterEncoderStages:MTLStageDispatch
                                       beforeEncoderStages:MTLStageDispatch
                                         visibilityOptions:MTL4VisibilityOptionDevice];

                            [enc setComputePipelineState:fgCoarsePso_];
                            [tc setTexture:fgLuma16_[curr].gpuResourceID atIndex:0];
                            [tc setTexture:fgLuma16_[prev].gpuResourceID atIndex:1];
                            [tc setAddress:(uSlice.gpuAddress + 0) atIndex:0];
                            [tc setAddress:fgCoarseMv_.gpuAddress atIndex:1];
                            [enc dispatchThreadgroups:MTLSizeMake(fgCoarseBx_, fgCoarseBy_, 1)
                                threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                            [enc barrierAfterEncoderStages:(MTLStageDispatch | MTLStageBlit)
                                       beforeEncoderStages:MTLStageDispatch
                                         visibilityOptions:MTL4VisibilityOptionDevice];

                            [enc setComputePipelineState:fgFinePso_];
                            [tc setTexture:fgLuma4_[curr].gpuResourceID atIndex:0];
                            [tc setTexture:fgLuma4_[prev].gpuResourceID atIndex:1];
                            [tc setAddress:(uSlice.gpuAddress + 64) atIndex:0];
                            [tc setAddress:fgCoarseMv_.gpuAddress atIndex:1];
                            [tc setAddress:fgFineMv_.gpuAddress atIndex:2];
                            [tc setAddress:fgCutCounter_.gpuAddress atIndex:3];
                            [enc dispatchThreadgroups:MTLSizeMake(fgFineBx_, fgFineBy_, 1)
                                threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                            [enc barrierAfterEncoderStages:MTLStageDispatch
                                       beforeEncoderStages:MTLStageDispatch
                                         visibilityOptions:MTL4VisibilityOptionDevice];

                            [enc setComputePipelineState:fgUpsamplePso_];
                            [tc setAddress:fgFineMv_.gpuAddress atIndex:0];
                            [tc setAddress:fgCutCounter_.gpuAddress atIndex:1];
                            [tc setAddress:cutBuf.gpuAddress atIndex:2];
                            [tc setAddress:(uSlice.gpuAddress + 128) atIndex:3];
                            [tc setTexture:fgMotionTex_.gpuResourceID atIndex:0];
                            [tc setTexture:fgLuma4_[curr].gpuResourceID atIndex:1];
                            [tc setTexture:fgLuma4_[prev].gpuResourceID atIndex:2];
                            [enc dispatchThreadgroups:MTLSizeMake((fgMvW_ + 15u) / 16u, (fgMvH_ + 15u) / 16u, 1)
                                threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                        }
                    }
                    [enc barrierAfterStages:MTLStageDispatch
                          beforeQueueStages:MTLStageAll
                          visibilityOptions:MTL4VisibilityOptionDevice];
                    [enc endEncoding];
                }
#endif
            };

            auto encodeFlow3 = [&](bool doMotion) {
                id<MTLCommandBuffer> cb = pkt.m3CmdBuf;
                if (!cb) return;
                {
                    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
                    [enc setComputePipelineState:fgLumaPso_];
                    [enc setTexture:composedTex atIndex:0];
                    [enc setTexture:fgLuma4_[curr] atIndex:1];
                    [enc setTexture:fgLuma16_[curr] atIndex:2];
                    [enc setTexture:fgHalfColor_[curr] atIndex:3];
                    [enc dispatchThreadgroups:MTLSizeMake((fgMvW_ + 15u) / 16u, (fgMvH_ + 15u) / 16u, 1)
                        threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                    [enc endEncoding];
                }

                if (doMotion) {
                    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
                    [blit fillBuffer:fgCutCounter_ range:NSMakeRange(0, 16) value:0];
                    [blit endEncoding];

                    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
                    NdsFGMatchParams coarseP = {
                        uint32_t(fgLuma16_[curr].width), uint32_t(fgLuma16_[curr].height),
                        fgCoarseBx_, fgCoarseBy_, 0u, 0u, 1u, 0u
                    };
                    [enc setComputePipelineState:fgCoarsePso_];
                    [enc setTexture:fgLuma16_[curr] atIndex:0];
                    [enc setTexture:fgLuma16_[prev] atIndex:1];
                    [enc setBytes:&coarseP length:sizeof(coarseP) atIndex:0];
                    [enc setBuffer:fgCoarseMv_ offset:0 atIndex:1];
                    [enc dispatchThreadgroups:MTLSizeMake(fgCoarseBx_, fgCoarseBy_, 1)
                        threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

                    NdsFGMatchParams fineP = {
                        fgMvW_, fgMvH_, fgFineBx_, fgFineBy_, fgCoarseBx_, fgCoarseBy_, 4u, 0u
                    };
                    [enc setComputePipelineState:fgFinePso_];
                    [enc setTexture:fgLuma4_[curr] atIndex:0];
                    [enc setTexture:fgLuma4_[prev] atIndex:1];
                    [enc setBytes:&fineP length:sizeof(fineP) atIndex:0];
                    [enc setBuffer:fgCoarseMv_ offset:0 atIndex:1];
                    [enc setBuffer:fgFineMv_ offset:0 atIndex:2];
                    [enc setBuffer:fgCutCounter_ offset:0 atIndex:3];
                    [enc dispatchThreadgroups:MTLSizeMake(fgFineBx_, fgFineBy_, 1)
                        threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

                    uint32_t dims[4] = {fgMvW_, fgMvH_, fgFineBx_, fgFineBy_};
                    [enc setComputePipelineState:fgUpsamplePso_];
                    [enc setBuffer:fgFineMv_ offset:0 atIndex:0];
                    [enc setBuffer:fgCutCounter_ offset:0 atIndex:1];
                    [enc setBuffer:cutBuf offset:0 atIndex:2];
                    [enc setBytes:dims length:sizeof(dims) atIndex:3];
                    [enc setTexture:fgMotionTex_ atIndex:0];
                    [enc setTexture:fgLuma4_[curr] atIndex:1];
                    [enc setTexture:fgLuma4_[prev] atIndex:2];
                    [enc dispatchThreadgroups:MTLSizeMake((fgMvW_ + 15u) / 16u, (fgMvH_ + 15u) / 16u, 1)
                        threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                    [enc endEncoding];
                }
            };

            const int flowTok = rt_->BeginPresGpuPass(pkt, GpuPresPassStage::Flow);
            if (pkt.useMetal4) {
                encodeFlow4(doInterp);
            } else {
                encodeFlow3(doInterp);
            }
            rt_->EndPresGpuPass(pkt, flowTok);

            if (doInterp) {
                const int fiTok = rt_->BeginPresGpuPass(pkt, GpuPresPassStage::MetalFxFi);
#if DM_HAS_METALFX_SDK
                if (@available(iOS 26.0, *)) {
                    const bool reset = fgResetNext_;
#if DM_HAS_METAL4_SDK
                    if (pkt.useMetal4 && fgUsesMetal4_) {
                        id<MTL4FXFrameInterpolator> fi4 = fgInterpolator_;
                        fi4.colorTexture = fgHalfColor_[curr];
                        fi4.prevColorTexture = fgHalfColor_[prev];
                        fi4.depthTexture = fgDepthTex_;
                        fi4.motionTexture = fgMotionTex_;
                        fi4.outputTexture = midTex;
                        fi4.motionVectorScaleX = 1.0f;
                        fi4.motionVectorScaleY = 1.0f;
                        fi4.deltaTime = float(kNomDt);
                        fi4.nearPlane = 0.1f;
                        fi4.farPlane = 1000.0f;
                        fi4.fieldOfView = 60.0f;
                        fi4.aspectRatio = float(fgInterpW_) / float(std::max(1u, fgInterpH_));
                        fi4.jitterOffsetX = 0.0f;
                        fi4.jitterOffsetY = 0.0f;
                        fi4.depthReversed = NO;
                        fi4.shouldResetHistory = reset;
                        [fi4 encodeToCommandBuffer:pkt.m4CmdBuf];
                        fi4.colorTexture = nil;
                        fi4.prevColorTexture = nil;
                        fi4.depthTexture = nil;
                        fi4.motionTexture = nil;
                        fi4.outputTexture = nil;
                    } else
#endif
                    if (!pkt.useMetal4 && !fgUsesMetal4_) {
                        id<MTLFXFrameInterpolator> fi3 = fgInterpolator_;
                        fi3.colorTexture = fgHalfColor_[curr];
                        fi3.prevColorTexture = fgHalfColor_[prev];
                        fi3.depthTexture = fgDepthTex_;
                        fi3.motionTexture = fgMotionTex_;
                        fi3.outputTexture = midTex;
                        fi3.motionVectorScaleX = 1.0f;
                        fi3.motionVectorScaleY = 1.0f;
                        fi3.deltaTime = float(kNomDt);
                        fi3.nearPlane = 0.1f;
                        fi3.farPlane = 1000.0f;
                        fi3.fieldOfView = 60.0f;
                        fi3.aspectRatio = float(fgInterpW_) / float(std::max(1u, fgInterpH_));
                        fi3.jitterOffsetX = 0.0f;
                        fi3.jitterOffsetY = 0.0f;
                        fi3.depthReversed = NO;
                        fi3.shouldResetHistory = reset;
                        [fi3 encodeToCommandBuffer:pkt.m3CmdBuf];
                        fi3.colorTexture = nil;
                        fi3.prevColorTexture = nil;
                        fi3.depthTexture = nil;
                        fi3.motionTexture = nil;
                        fi3.outputTexture = nil;
                    }
                }
#endif
                fgResetNext_ = false;
                rt_->EndPresGpuPass(pkt, fiTok);
            }

            uint64_t asyncReadyVal = 0;
            if (useAsyncPacer &&
                rt_->CommitOffscreenAndSignalFiReady(
                    pkt, snapIdx, fgSnapConsumedVal_[snapIdx].load(std::memory_order_acquire), asyncReadyVal)) {
                AsyncFiSnapshot snap{};
                snap.seq = ++fgSnapSeq_;
                snap.readyEventVal = asyncReadyVal;
                snap.configGen = curLayerConfigGen;
                snap.snapIdx = snapIdx;
                snap.drawW = surfW;
                snap.drawH = surfH;
                std::memcpy(snap.rectNdc, fiRectNdc, sizeof(fiRectNdc));
                snap.composedTex = composedTex;
                snap.midTex = midTex;
                snap.sceneCutBuf = cutBuf;
                snap.copyPso = fgCopyPso_;
                snap.copyCutPso = fgCopyCutPso_;
                {
                    std::lock_guard<std::mutex> slk(asyncSnapMutex_);
                    asyncSnaps_[snapIdx] = snap;
                    asyncSlotLiveSeq_[snapIdx].store(snap.seq, std::memory_order_release);
                    asyncLatestSeq_.store(snap.seq, std::memory_order_release);
                }
                EnsureAsyncPacerStarted(cfg.frameInterpTargetHz);
                const uint32_t presDelta = asyncPresentedDelta_.exchange(0u, std::memory_order_relaxed);
                const uint32_t interpDelta = asyncInterpolatedDelta_.exchange(0u, std::memory_order_relaxed);
                if (presDelta > 0u) {
                    RecordPresented(presDelta, interpDelta);
                }
                outMetrics.emittedInterpolated = (interpDelta > 0u);
                fgHasPrev_ = true;
                fgSlot_ ^= 1u;
            } else {
                // Synchronous 3-CB fallback (Metal 3 or warmup frame)
                rt_->CommitOffscreenSplit(pkt);

                auto encodeSubCopy = [&](PresentSubPacket& sub, id<MTLTexture> dstTex, bool useCutMid) {
                    if (!dstTex) return;
#if DM_HAS_METAL4_SDK
                    if (sub.useMetal4 && sub.m4CmdBuf) {
                        if (@available(iOS 26.0, *)) {
                            UniformSlice rSlice = rt_->AllocUniform(pkt.slotIndex, sizeof(fiRectNdc));
                            if (!rSlice.cpuPtr) return;
                            std::memcpy(rSlice.cpuPtr, fiRectNdc, sizeof(fiRectNdc));

                            MTL4RenderPassDescriptor* crp = [MTL4RenderPassDescriptor new];
                            crp.colorAttachments[0].texture = dstTex;
                            crp.colorAttachments[0].loadAction = MTLLoadActionClear;
                            crp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
                            crp.colorAttachments[0].storeAction = MTLStoreActionStore;
                            id<MTL4RenderCommandEncoder> enc =
                                [static_cast<id<MTL4CommandBuffer>>(sub.m4CmdBuf) renderCommandEncoderWithDescriptor:crp];
                            if (enc) {
                                [enc barrierAfterQueueStages:MTLStageAll
                                                beforeStages:MTLStageFragment
                                           visibilityOptions:MTL4VisibilityOptionDevice];
                                id<MTL4ArgumentTable> tv = sub.m4ArgTableV;
                                id<MTL4ArgumentTable> tf = sub.m4ArgTableF;
                                [enc setArgumentTable:tv atStages:MTLRenderStageVertex];
                                [enc setArgumentTable:tf atStages:MTLRenderStageFragment];
                                [tv setAddress:rSlice.gpuAddress atIndex:0];
                                if (useCutMid) {
                                    [enc setRenderPipelineState:fgCopyCutPso_];
                                    [tf setTexture:midTex.gpuResourceID atIndex:0];
                                    [tf setTexture:composedTex.gpuResourceID atIndex:1];
                                    [tf setAddress:cutBuf.gpuAddress atIndex:0];
                                } else {
                                    [enc setRenderPipelineState:fgCopyPso_];
                                    [tf setTexture:composedTex.gpuResourceID atIndex:0];
                                }
                                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
                                [enc endEncoding];
                            }
                            return;
                        }
                    }
#endif
                    if (sub.m3CmdBuf) {
                        MTLRenderPassDescriptor* crp = [MTLRenderPassDescriptor renderPassDescriptor];
                        crp.colorAttachments[0].texture = dstTex;
                        crp.colorAttachments[0].loadAction = MTLLoadActionClear;
                        crp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
                        crp.colorAttachments[0].storeAction = MTLStoreActionStore;
                        id<MTLRenderCommandEncoder> enc = [sub.m3CmdBuf renderCommandEncoderWithDescriptor:crp];
                        if (enc) {
                            [enc setVertexBytes:fiRectNdc length:sizeof(fiRectNdc) atIndex:0];
                            if (useCutMid) {
                                [enc setRenderPipelineState:fgCopyCutPso_];
                                [enc setFragmentTexture:midTex atIndex:0];
                                [enc setFragmentTexture:composedTex atIndex:1];
                                [enc setFragmentBuffer:cutBuf offset:0 atIndex:0];
                            } else {
                                [enc setRenderPipelineState:fgCopyPso_];
                                [enc setFragmentTexture:composedTex atIndex:0];
                            }
                            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
                            [enc endEncoding];
                        }
                    }
                };

                // CB 2: Acquire drawable 1 and present IMMEDIATELY (never stalled behind drawable 2)
                const double nd1T0 = CACurrentMediaTime();
                id<CAMetalDrawable> drawable1 = [layer nextDrawable];
                outMetrics.nextDrawable1Ms = (CACurrentMediaTime() - nd1T0) * 1000.0;
                if (!drawable1) {
                    rt_->FinalizeSplitPacketNoDrawable(pkt);
                    if (doInterp) {
                        fiStatus = "bypass:drawable_busy";
                    }
                } else if (doInterp) {
                    PresentSubPacket sub1 = rt_->BeginPresentSubPacket(pkt, false, @"DesmumeMetal.FG.Mid");
                    encodeSubCopy(sub1, drawable1.texture, true);
                    rt_->CommitPresentSubPacket(pkt, sub1, drawable1, 0.0, false);

                    const double nd2T0 = CACurrentMediaTime();
                    id<CAMetalDrawable> drawable2 = [layer nextDrawable];
                    outMetrics.nextDrawable2Ms = (CACurrentMediaTime() - nd2T0) * 1000.0;
                    if (drawable2) {
                        PresentSubPacket sub2 = rt_->BeginPresentSubPacket(pkt, true, @"DesmumeMetal.FG.Native");
                        encodeSubCopy(sub2, drawable2.texture, false);
                        rt_->CommitPresentSubPacket(pkt, sub2, drawable2, 0.005, true);
                        RecordPresented(2u, 1u);
                        outMetrics.emittedInterpolated = true;
                    } else {
                        rt_->FinalizeSplitPacketNoDrawable(pkt);
                        RecordPresented(1u, 0u);
                        fiStatus = "bypass:drawable_busy";
                    }
                } else {
                    PresentSubPacket sub1 = rt_->BeginPresentSubPacket(pkt, false, @"DesmumeMetal.FG.Warmup");
                    encodeSubCopy(sub1, drawable1.texture, false);
                    rt_->CommitPresentSubPacket(pkt, sub1, drawable1, 0.0, true);
                    RecordPresented(1u, 0u);
                }

                fgHasPrev_ = true;
                fgSlot_ ^= 1u;
            }
        } else {
            if (asyncPacerEnabled_.load(std::memory_order_acquire)) {
                PauseAsyncPacerAndDrain();
            }
            // 6. Path B: Standard direct Metal 4 / Metal 3 presentation (zero FI overhead)
            const double nd1T0 = CACurrentMediaTime();
            id<CAMetalDrawable> drawable = [layer nextDrawable];
            outMetrics.nextDrawable1Ms = (CACurrentMediaTime() - nd1T0) * 1000.0;
            if (drawable) {
                const int cmpTok = rt_->BeginPresGpuPass(pkt, GpuPresPassStage::Compose);
                EncodeComposePass(pkt, drawable.texture, surfW, surfH, topRect, botRect, topSrc, botSrc, cfg,
                                  needComposeBarrier, &composeDirect[0], &composeDirect[1], rotMode, topPlanTex, botPlanTex);
                rt_->EndPresGpuPass(pkt, cmpTok);
            }
            // Optional AirPlay external display mirror
            id<CAMetalDrawable> extDrawable = extLayer ? [extLayer nextDrawable] : nil;
            if (extDrawable) {
                const uint32_t ew = uint32_t(extDrawable.texture.width);
                const uint32_t eh = uint32_t(extDrawable.texture.height);
                ScreenRectPx et{}, eb{};
                uint32_t extRot = 0u;
                ComputeLayout(ew, eh, false, cfg, et, eb, false, nullptr, nullptr, &extRot);
                EncodeComposePass(pkt, extDrawable.texture, ew, eh, et, eb, topSrc, botSrc, cfg,
                                  needComposeBarrier, &composeDirect[0], &composeDirect[1], extRot, topPlanTex, botPlanTex);
            }
            if (runDirectCapture) {
                outMetrics.didRunDirectCapture =
                    EncodeDirectCapturePass(pkt, capInfo, capBindPtr, composeReadVramBank[capInfo.writeBlock]);
            }
            rt_->CommitFrame(pkt, drawable, false);
            if (extDrawable) {
                [extDrawable present];
            }
            if (drawable) {
                RecordPresented(1u, 0u);
            }
        }

        outMetrics.metal4Active = rt_->IsMetal4Active();
        outMetrics.metalfxSpatialActive = (spatialActiveTop || spatialActiveBot || superResTop || superResBot);
        outMetrics.fiActive = fiReady;
        outMetrics.outputWidth = surfW;
        outMetrics.outputHeight = surfH;
        outMetrics.presentedFps = lastPresentedFps_;
        outMetrics.interpolatedFps = lastInterpolatedFps_;
        std::snprintf(outMetrics.fiStatus, sizeof(outMetrics.fiStatus), "%s", fiStatus);
    }
}

int MetalPresenter::CaptureLastRGBA(uint8_t** outRgba, uint32_t* outW, uint32_t* outH) {
    if (!outRgba || !outW || !outH) return -1;
    *outRgba = nullptr;
    *outW = 0;
    *outH = 0;

    id<MTLTexture> texs[2] = {nil, nil};
    bool isDirect[2] = {false, false};
    DirectScreenBinding binds[2]{};
    uint32_t w[2] = {0, 0};
    uint32_t h[2] = {0, 0};
    {
        std::lock_guard<std::mutex> clk(captureMutex_);
        for (int s = 0; s < 2; ++s) {
            texs[s] = lastScreenTex_[s];
            isDirect[s] = lastScreenIsDirect_[s];
            binds[s] = lastDirectBind_[s];
            w[s] = lastScreenW_[s];
            h[s] = lastScreenH_[s];
        }
    }
    const bool hasTop = (isDirect[0] ? (binds[0].tex3D != nil) : (texs[0] != nil)) && w[0] > 0 && h[0] > 0;
    const bool hasBot = (isDirect[1] ? (binds[1].tex3D != nil) : (texs[1] != nil)) && w[1] > 0 && h[1] > 0;
    if (!hasTop) return -1;

    const uint32_t tw = w[0], th = h[0];
    const uint32_t bw = hasBot ? w[1] : 0u;
    const uint32_t bh = hasBot ? h[1] : 0u;
    const uint32_t outWidth = std::max(tw, bw);
    const uint32_t outHeight = th + bh;
    if (outWidth == 0 || outHeight == 0) return -1;

    uint8_t* buf = static_cast<uint8_t*>(std::calloc(size_t(outWidth) * outHeight, 4u));
    if (!buf) return -1;

    auto readScreenInto = [&](int s, uint8_t* dst, uint32_t sw, uint32_t sh) {
        if (!isDirect[s]) {
            if (texs[s]) {
                [texs[s] getBytes:dst
                      bytesPerRow:outWidth * 4u
                       fromRegion:MTLRegionMake2D(0, 0, sw, sh)
                      mipmapLevel:0];
            }
            return;
        }
        // Private GPU-Direct 3D render target: compose 1-shot onto a temporary shared RGBA8 texture.
        if (!device_ || !rt_ || !rt_->Queue3() || !directPrecompPso_ ||
            !binds[s].tex3D || !binds[s].underTex || !binds[s].overTex || !binds[s].lineBuf) {
            return;
        }
        rt_->WaitIdle();
        @autoreleasepool {
            MTLTextureDescriptor* td =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                   width:sw
                                                                  height:sh
                                                               mipmapped:NO];
            td.storageMode = MTLStorageModeShared;
            td.usage = MTLTextureUsageRenderTarget;
            id<MTLTexture> tmpTex = [device_ newTextureWithDescriptor:td];
            if (!tmpTex) return;
            id<MTLCommandBuffer> cb = [rt_->Queue3() commandBuffer];
            if (!cb) return;
            cb.label = @"DesmumeMetal.CaptureDirect";
            MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = tmpTex;
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            if (enc) {
                NdsPresentUniforms u{};
                u.screenRect[0] = -1.0f;
                u.screenRect[1] = -1.0f;
                u.screenRect[2] = 2.0f;
                u.screenRect[3] = 2.0f;
                u.srcTexSize[0] = float(binds[s].width3D);
                u.srcTexSize[1] = float(binds[s].height3D);
                u.dstPixelSize[0] = float(sw);
                u.dstPixelSize[1] = float(sh);
                u.postFilter = 0u;
                u.saturation = 1.0f;
                u.brightness = 0.0f;
                u.contrast = 1.0f;
                u.gamma = 1.0f;
                [enc setRenderPipelineState:directPrecompPso_];
                [enc setVertexBytes:&u length:sizeof(u) atIndex:0];
                [enc setFragmentBytes:&u length:sizeof(u) atIndex:0];
                [enc setFragmentBuffer:binds[s].lineBuf offset:0 atIndex:1];
                [enc setFragmentTexture:binds[s].tex3D atIndex:0];
                [enc setFragmentTexture:binds[s].underTex atIndex:1];
                [enc setFragmentTexture:binds[s].overTex atIndex:2];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
                [enc endEncoding];
            }
            [cb commit];
            [cb waitUntilCompleted];
            [tmpTex getBytes:dst
                 bytesPerRow:outWidth * 4u
                  fromRegion:MTLRegionMake2D(0, 0, sw, sh)
                 mipmapLevel:0];
        }
    };

    readScreenInto(0, buf, tw, th);
    if (hasBot && bw > 0 && bh > 0) {
        readScreenInto(1, buf + size_t(th) * outWidth * 4u, bw, bh);
    }

    *outRgba = buf;
    *outW = outWidth;
    *outH = outHeight;
    return 0;
}

MetalPresenter::DiagSnapshot MetalPresenter::GetDiagSnapshot() const {
    DiagSnapshot s{};
    s.fiBoxW = diagFiBoxW_.load(std::memory_order_relaxed);
    s.fiBoxH = diagFiBoxH_.load(std::memory_order_relaxed);
    s.postFilter = diagPostFilter_.load(std::memory_order_relaxed);
    s.vec2dJobs = diagVec2DJobs_.load(std::memory_order_relaxed);
    return s;
}

} // namespace DesmumeMetal
