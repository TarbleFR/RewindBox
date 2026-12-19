// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Native Apple Metal 4 Dual-Screen Presentation Engine + Genuine MetalFX Spatial +
// Genuine Apple MetalFX Frame Interpolation (MTL4FXFrameInterpolator / MTLFXFrameInterpolator).

#import "mtl_presentation.h"

#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <cstring>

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
    uint32_t pad0;
};

struct NdsFGMatchParams {
    uint32_t cur_w, cur_h;
    uint32_t bx, by;
    uint32_t pred_bx, pred_by;
    uint32_t pred_stride;
    uint32_t pad0;
};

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
      archive_(archive),
      fgState_(std::make_shared<SharedFGState>()) {
    fgPresentQueue_ = dispatch_queue_create(
        "com.neogamelab.neostation.desmume_metal.fg_present",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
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
}

MetalPresenter::~MetalPresenter() {
    if (fgState_) {
        fgState_->shutdown.store(true, std::memory_order_release);
        fgState_->followupGen.fetch_add(1, std::memory_order_acq_rel);
    }
    if (fgPresentQueue_) {
        dispatch_sync(fgPresentQueue_, ^{});
    }
    if (rt_) {
        rt_->WaitIdle();
    }
    ReleaseFrameInterpResources();
    for (int i = 0; i < 2; ++i) {
        if (mfxOutTex_[i] && rt_) rt_->UntrackAndDeferRelease(mfxOutTex_[i]);
        mfxOutTex_[i] = nil;
        mfxSpatial_[i] = nil;
    }
    if (topTex_ && rt_) rt_->UntrackAndDeferRelease(topTex_);
    if (botTex_ && rt_) rt_->UntrackAndDeferRelease(botTex_);
    if (lastComposedTex_ && rt_) rt_->UntrackAndDeferRelease(lastComposedTex_);
    topTex_ = nil;
    botTex_ = nil;
    lastComposedTex_ = nil;
}

void MetalPresenter::SetMainLayer(CAMetalLayer* layer, uint32_t pixelW, uint32_t pixelH, bool isPortrait) {
    std::lock_guard<std::mutex> lk(layerMutex_);
    mainLayer_ = layer;
    surfaceW_ = std::max(1u, pixelW);
    surfaceH_ = std::max(1u, pixelH);
    isPortrait_ = isPortrait;
    if (mainLayer_ && device_) {
        mainLayer_.device = device_;
        mainLayer_.pixelFormat = MTLPixelFormatBGRA8Unorm;
        mainLayer_.framebufferOnly = YES;
        mainLayer_.drawableSize = CGSizeMake(surfaceW_, surfaceH_);
        if (rt_) rt_->AttachLayerResidency(mainLayer_);
    }
    if (fgState_) {
        fgState_->followupGen.fetch_add(1, std::memory_order_acq_rel);
    }
    fgResetNext_ = true;
}

void MetalPresenter::SetExternalLayer(CAMetalLayer* layer) {
    std::lock_guard<std::mutex> lk(layerMutex_);
    externalLayer_ = layer;
    if (externalLayer_ && device_) {
        externalLayer_.device = device_;
        externalLayer_.pixelFormat = MTLPixelFormatBGRA8Unorm;
        externalLayer_.framebufferOnly = YES;
        if (rt_) rt_->AttachLayerResidency(externalLayer_);
    }
}

void MetalPresenter::ApplyConfig(const NeoDesmumeMetalGraphicsConfig& cfg) {
    std::lock_guard<std::mutex> lk(cfgMutex_);
    const bool fiChanged = (cfg_.frameInterpMode != cfg.frameInterpMode);
    cfg_ = cfg;
    if (fiChanged) {
        fgResetNext_ = true;
        if (fgState_) fgState_->followupGen.fetch_add(1, std::memory_order_acq_rel);
    }
}

void MetalPresenter::SetPaused(bool paused) {
    if (fgState_) {
        fgState_->paused.store(paused, std::memory_order_release);
        if (paused) {
            fgState_->followupGen.fetch_add(1, std::memory_order_acq_rel);
            fgResetNext_ = true;
        }
    }
}

void MetalPresenter::EvictTransientTargets() {
    if (fgState_) {
        fgState_->followupGen.fetch_add(1, std::memory_order_acq_rel);
    }
    ReleaseFrameInterpResources();
    for (int i = 0; i < 2; ++i) {
        if (mfxOutTex_[i] && rt_) rt_->UntrackAndDeferRelease(mfxOutTex_[i]);
        mfxOutTex_[i] = nil;
        mfxSpatial_[i] = nil;
        mfxInW_[i] = mfxInH_[i] = mfxOutW_[i] = mfxOutH_[i] = 0;
    }
}

void MetalPresenter::ComputeLayout(uint32_t surfW, uint32_t surfH, bool isPortrait,
                                   const NeoDesmumeMetalGraphicsConfig& cfg,
                                   ScreenRectPx& outTop, ScreenRectPx& outBottom) const {
    const float W = float(std::max(1u, surfW));
    const float H = float(std::max(1u, surfH));
    constexpr float kNdsAspect = 256.0f / 192.0f; // 4:3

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
    {
        std::lock_guard<std::mutex> lk(layerMutex_);
        bot = lastBottomRect_;
        surfW = surfaceW_;
        surfH = surfaceH_;
    }
    if (!bot.visible || bot.w <= 1.0f || bot.h <= 1.0f) return false;

    const float px = (viewX / viewW) * float(surfW);
    const float py = (viewY / viewH) * float(surfH);
    if (px < bot.x || px > (bot.x + bot.w) || py < bot.y || py > (bot.y + bot.h)) {
        return false;
    }

    const float nx = std::clamp((px - bot.x) / bot.w, 0.0f, 1.0f);
    const float ny = std::clamp((py - bot.y) / bot.h, 0.0f, 1.0f);
    outDsX = uint16_t(std::clamp(int(std::lround(nx * 255.0f)), 0, 255));
    outDsY = uint16_t(std::clamp(int(std::lround(ny * 191.0f)), 0, 191));
    return true;
}

bool MetalPresenter::EnsurePipelines() {
    if (pipelinesInit_) return presentPso_ != nil;
    pipelinesInit_ = true;
    if (!device_ || !library_ || !rt_) return false;

    NSError* err = nil;
    auto makeRender = [&](NSString* vName, NSString* fName) -> id<MTLRenderPipelineState> {
        id<MTLFunction> vf = [library_ newFunctionWithName:vName];
        id<MTLFunction> ff = [library_ newFunctionWithName:fName];
        if (!vf || !ff) return nil;
        MTLRenderPipelineDescriptor* desc = [MTLRenderPipelineDescriptor new];
        desc.vertexFunction = vf;
        desc.fragmentFunction = ff;
        desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        return rt_->NewRenderPSO(desc, archive_, &err);
    };

    auto makeCompute = [&](NSString* name) -> id<MTLComputePipelineState> {
        id<MTLFunction> fn = [library_ newFunctionWithName:name];
        if (!fn) return nil;
        return rt_->NewComputePSO(fn, &err);
    };

    presentPso_   = makeRender(@"nds_present_vertex", @"nds_present_fragment");
    fgCopyPso_    = makeRender(@"nds_fg_copy_vertex", @"nds_fg_copy_fragment");
    fgCopyCutPso_ = makeRender(@"nds_fg_copy_vertex", @"nds_fg_copy_cut_fragment");
    fgLumaPso_    = makeCompute(@"nds_fg_luma_pyramid");
    fgCoarsePso_  = makeCompute(@"nds_fg_block_match_coarse");
    fgFinePso_    = makeCompute(@"nds_fg_block_match_fine");
    fgUpsamplePso_= makeCompute(@"nds_fg_upsample_mv");
    return presentPso_ != nil;
}

void MetalPresenter::EnsureScreenTextures(uint32_t topW, uint32_t topH, uint32_t botW, uint32_t botH) {
    auto ensureOne = [&](id<MTLTexture> __strong& tex, uint32_t& curW, uint32_t& curH,
                         uint32_t reqW, uint32_t reqH, NSString* label) {
        reqW = std::clamp(reqW, 1u, 4096u);
        reqH = std::clamp(reqH, 1u, 4096u);
        if (tex && curW == reqW && curH == reqH) return;
        if (tex && rt_) rt_->UntrackAndDeferRelease(tex);
        MTLTextureDescriptor* td =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                               width:reqW
                                                              height:reqH
                                                           mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageShaderRead;
        tex = [device_ newTextureWithDescriptor:td];
        if (tex) {
            tex.label = label;
            if (rt_) rt_->TrackResource(tex);
            curW = reqW;
            curH = reqH;
        }
    };
    ensureOne(topTex_, topTexW_, topTexH_, topW, topH, @"DesmumeMetal.TopScreen");
    ensureOne(botTex_, botTexW_, botTexH_, botW, botH, @"DesmumeMetal.BottomScreen");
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
    mfxOutTex_[slot] = outTex;
    mfxInW_[slot] = inW;
    mfxInH_[slot] = inH;
    mfxOutW_[slot] = outW;
    mfxOutH_[slot] = outH;
    mfxSpatialIsM4_[slot] = builtM4;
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

        for (int i = 0; i < 2; ++i) {
            fgHistory_[i] = MakePrivateTex(device_, rt_, MTLPixelFormatBGRA8Unorm, surfW, surfH,
                                           nativeU, i == 0 ? @"NDS.FG.Hist0" : @"NDS.FG.Hist1");
            fgHalfColor_[i] = MakePrivateTex(device_, rt_, MTLPixelFormatBGRA8Unorm, interpW, interpH,
                                             halfU, i == 0 ? @"NDS.FG.Half0" : @"NDS.FG.Half1");
            fgLuma4_[i] = MakePrivateTex(device_, rt_, MTLPixelFormatR8Unorm, mvW, mvH,
                                         MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
                                         @"NDS.FG.Luma4");
            fgLuma16_[i] = MakePrivateTex(device_, rt_, MTLPixelFormatR8Unorm, l16W, l16H,
                                          MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
                                          @"NDS.FG.Luma16");
        }
        fgMidTex_ = MakePrivateTex(device_, rt_, MTLPixelFormatBGRA8Unorm, interpW, interpH, midU, @"NDS.FG.Mid");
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
        fgSceneCutFlag_[0] = [device_ newBufferWithLength:16 options:MTLResourceStorageModeShared];
        fgSceneCutFlag_[1] = [device_ newBufferWithLength:16 options:MTLResourceStorageModeShared];

        if (!fgHistory_[0] || !fgHistory_[1] || !fgHalfColor_[0] || !fgHalfColor_[1] ||
            !fgLuma4_[0] || !fgLuma4_[1] || !fgLuma16_[0] || !fgLuma16_[1] ||
            !fgMidTex_ || !fgDepthTex_ || !fgMotionTex_ ||
            !fgCoarseMv_ || !fgFineMv_ || !fgCutCounter_ || !fgSceneCutFlag_[0] || !fgSceneCutFlag_[1]) {
            ReleaseFrameInterpResources();
            return false;
        }

        if (rt_) {
            rt_->TrackResource(fgCoarseMv_);
            rt_->TrackResource(fgFineMv_);
            rt_->TrackResource(fgCutCounter_);
            rt_->TrackResource(fgSceneCutFlag_[0]);
            rt_->TrackResource(fgSceneCutFlag_[1]);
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
        fgLumaValid_[0] = fgLumaValid_[1] = false;
        fgResetNext_ = true;
        fgSlot_ = 0;
        return true;
    }
#endif
    return false;
}

void MetalPresenter::ReleaseFrameInterpResources() {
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
    for (int i = 0; i < 2; ++i) {
        releaseObj(fgHistory_[i]);
        releaseObj(fgHalfColor_[i]);
        releaseObj(fgLuma4_[i]);
        releaseObj(fgLuma16_[i]);
        releaseObj(fgSceneCutFlag_[i]);
    }
    releaseObj(fgMidTex_);
    releaseObj(fgDepthTex_);
    releaseObj(fgMotionTex_);
    releaseObj(fgCoarseMv_);
    releaseObj(fgFineMv_);
    releaseObj(fgCutCounter_);
    fgW_ = fgH_ = 0;
    fgHasPrev_ = false;
    fgDepthCleared_ = false;
}

void MetalPresenter::RecordPresented(bool interpolated) {
    if (!fgState_) return;
    const double now = CACurrentMediaTime();
    std::lock_guard<std::mutex> lk(fgState_->metricsMutex);
    if (fgState_->windowStartS <= 0.0) {
        fgState_->windowStartS = now;
        fgState_->windowPresented = 0;
        fgState_->windowInterpolated = 0;
    }
    fgState_->windowPresented += 1;
    if (interpolated) fgState_->windowInterpolated += 1;
    const double elapsed = now - fgState_->windowStartS;
    if (elapsed >= 0.5) {
        fgState_->presentedFps.store(double(fgState_->windowPresented) / elapsed, std::memory_order_relaxed);
        fgState_->interpolatedFps.store(double(fgState_->windowInterpolated) / elapsed, std::memory_order_relaxed);
        fgState_->windowStartS = now;
        fgState_->windowPresented = 0;
        fgState_->windowInterpolated = 0;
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
                                       const NeoDesmumeMetalGraphicsConfig& cfg) {
    if (!targetTex || !presentPso_) return;

    auto makeUniform = [&](const ScreenRectPx& r, id<MTLTexture> src) -> NdsPresentUniforms {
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
        u.srcTexSize[0] = float(src ? src.width : 256);
        u.srcTexSize[1] = float(src ? src.height : 192);
        u.dstPixelSize[0] = r.w;
        u.dstPixelSize[1] = r.h;
        u.postFilter = cfg.postFilter;
        u.sharpness = std::clamp(cfg.sharpness, 0.0f, 1.0f);
        u.saturation = std::clamp(cfg.saturation, 0.0f, 2.0f);
        u.brightness = std::clamp(cfg.brightness, -0.5f, 0.5f);
        u.contrast = std::clamp(cfg.contrast, 0.5f, 2.0f);
        u.gamma = std::clamp(cfg.gamma, 0.5f, 2.2f);
        return u;
    };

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
            [enc barrierAfterQueueStages:MTLStageAll
                            beforeStages:(MTLStageVertex | MTLStageFragment)
                       visibilityOptions:MTL4VisibilityOptionDevice];
            [enc setRenderPipelineState:presentPso_];
            id<MTL4ArgumentTable> tv = pkt.m4ArgTableV;
            id<MTL4ArgumentTable> tf = pkt.m4ArgTableF;
            [enc setArgumentTable:tv atStages:MTLRenderStageVertex];
            [enc setArgumentTable:tf atStages:MTLRenderStageFragment];

            auto drawOne = [&](const ScreenRectPx& r, id<MTLTexture> src) {
                if (!r.visible || !src) return;
                NdsPresentUniforms u = makeUniform(r, src);
                UniformSlice sl = rt_->AllocUniform(pkt.slotIndex, sizeof(u));
                if (!sl.cpuPtr) return;
                std::memcpy(sl.cpuPtr, &u, sizeof(u));
                [tv setAddress:sl.gpuAddress atIndex:0];
                [tf setAddress:sl.gpuAddress atIndex:0];
                [tf setTexture:src.gpuResourceID atIndex:0];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
            };
            drawOne(topRect, topSrc);
            drawOne(botRect, botSrc);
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
        [enc setRenderPipelineState:presentPso_];
        auto drawOne = [&](const ScreenRectPx& r, id<MTLTexture> src) {
            if (!r.visible || !src) return;
            NdsPresentUniforms u = makeUniform(r, src);
            [enc setVertexBytes:&u length:sizeof(u) atIndex:0];
            [enc setFragmentBytes:&u length:sizeof(u) atIndex:0];
            [enc setFragmentTexture:src atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
        };
        drawOne(topRect, topSrc);
        drawOne(botRect, botSrc);
        [enc endEncoding];
    }
}

void MetalPresenter::Present(const DualScreenFrame& frame, PresentMetrics& outMetrics) {
    outMetrics = PresentMetrics{};
    if (!rt_ || !device_) return;
    if (!EnsurePipelines()) return;

    CAMetalLayer* layer = nil;
    CAMetalLayer* extLayer = nil;
    uint32_t surfW = 1, surfH = 1;
    bool portrait = false;
    {
        std::lock_guard<std::mutex> lk(layerMutex_);
        layer = mainLayer_;
        extLayer = externalLayer_;
        surfW = surfaceW_;
        surfH = surfaceH_;
        portrait = isPortrait_;
    }
    if (!layer || surfW < 2 || surfH < 2) return;

    NeoDesmumeMetalGraphicsConfig cfg{};
    {
        std::lock_guard<std::mutex> lk(cfgMutex_);
        cfg = cfg_;
    }

    @autoreleasepool {
        // 1. Upload DS top & bottom screens into shared UMA textures
        EnsureScreenTextures(frame.topWidth, frame.topHeight, frame.bottomWidth, frame.bottomHeight);
        if (frame.topRgba && topTex_) {
            [topTex_ replaceRegion:MTLRegionMake2D(0, 0, frame.topWidth, frame.topHeight)
                       mipmapLevel:0
                         withBytes:frame.topRgba
                       bytesPerRow:frame.topWidth * 4u];
        }
        if (frame.bottomRgba && botTex_) {
            [botTex_ replaceRegion:MTLRegionMake2D(0, 0, frame.bottomWidth, frame.bottomHeight)
                       mipmapLevel:0
                         withBytes:frame.bottomRgba
                       bytesPerRow:frame.bottomWidth * 4u];
        }

        // 2. Compute dual-screen layout & cache rects for touch mapping
        ScreenRectPx topRect{}, botRect{};
        ComputeLayout(surfW, surfH, portrait, cfg, topRect, botRect);
        {
            std::lock_guard<std::mutex> lk(layerMutex_);
            lastTopRect_ = topRect;
            lastBottomRect_ = botRect;
        }

        // 3. Optional genuine Apple MetalFX Spatial Upscaling per screen
        id<MTLTexture> topSrc = topTex_;
        id<MTLTexture> botSrc = botTex_;
        bool spatialRanTop = false;
        bool spatialRanBot = false;

        if (cfg.metalfxSpatial) {
            if (topRect.visible && topTex_) {
                id<MTLTexture> upscaled = EnsureMetalFXSpatial(
                    0, frame.topWidth, frame.topHeight,
                    uint32_t(std::lround(topRect.w)), uint32_t(std::lround(topRect.h)));
                if (upscaled) {
                    topSrc = upscaled;
                    spatialRanTop = true;
                }
            }
            if (botRect.visible && botTex_) {
                id<MTLTexture> upscaled = EnsureMetalFXSpatial(
                    1, frame.bottomWidth, frame.bottomHeight,
                    uint32_t(std::lround(botRect.w)), uint32_t(std::lround(botRect.h)));
                if (upscaled) {
                    botSrc = upscaled;
                    spatialRanBot = true;
                }
            }
        }

        // 4. Decide whether Apple MetalFX Frame Interpolation runs this frame
        const bool wantFI = (cfg.frameInterpMode == NEO_NDS_FI_METALFX) && !cfg.fastForward;
        bool fiReady = false;
        const char* fiStatus = "off";
        if (wantFI) {
            if (IsThermalOrPowerConstrained()) {
                fiStatus = "paused_thermal";
            } else if (!MetalRuntime::DeviceSupportsMetalFXFrameInterp(device_)) {
                fiStatus = "unsupported_ios";
            } else if (EnsureFrameInterpResources(surfW, surfH)) {
                fiReady = true;
                fiStatus = fgUsesMetal4_ ? "active_metal4" : "active_metal3";
            } else {
                fiStatus = "init_failed";
            }
        }

        const double nowS = CACurrentMediaTime();
        const double dtS = (fgLastNativeTimeS_ > 0.0) ? (nowS - fgLastNativeTimeS_) : 0.0;
        fgLastNativeTimeS_ = nowS;

        FramePacket pkt = rt_->BeginFrame(@"DesmumeMetal.Present");

        // Helper: encode MetalFX Spatial scalers into this command buffer
        auto encodeSpatial = [&]() {
#if DM_HAS_METALFX_SDK
            for (int s = 0; s < 2; ++s) {
                const bool active = (s == 0) ? spatialRanTop : spatialRanBot;
                if (!active || !mfxSpatial_[s] || !mfxOutTex_[s]) continue;
                id<MTLTexture> inTex = (s == 0) ? topTex_ : botTex_;
#if DM_HAS_METAL4_SDK
                if (pkt.useMetal4 && mfxSpatialIsM4_[s]) {
                    if (@available(iOS 26.0, *)) {
                        id<MTL4FXSpatialScaler> s4 = mfxSpatial_[s];
                        s4.colorTexture = inTex;
                        s4.outputTexture = mfxOutTex_[s];
                        [s4 encodeToCommandBuffer:pkt.m4CmdBuf];
                        continue;
                    }
                }
#endif
                if (!pkt.useMetal4 && !mfxSpatialIsM4_[s]) {
                    id<MTLFXSpatialScaler> s3 = mfxSpatial_[s];
                    s3.colorTexture = inTex;
                    s3.outputTexture = mfxOutTex_[s];
                    [s3 encodeToCommandBuffer:pkt.m3CmdBuf];
                }
            }
#endif
        };

        encodeSpatial();

        // 5. Path A: Genuine Apple MetalFX Frame Interpolation (iOS 26+)
        if (fiReady && fgInterpolator_) {
            const uint32_t curr = fgSlot_;
            const uint32_t prev = curr ^ 1u;
            const uint64_t myGen = fgState_->followupGen.fetch_add(1, std::memory_order_acq_rel) + 1u;

            // Compose native DS dual-screen frame into full-res history[curr]
            EncodeComposePass(pkt, fgHistory_[curr], surfW, surfH, topRect, botRect, topSrc, botSrc, cfg);

            // Clear flat depth texture once (0.5)
            if (!fgDepthCleared_) {
#if DM_HAS_METAL4_SDK
                if (pkt.useMetal4 && pkt.m4CmdBuf) {
                    if (@available(iOS 26.0, *)) {
                        MTL4RenderPassDescriptor* drp = [MTL4RenderPassDescriptor new];
                        drp.colorAttachments[0].texture = fgDepthTex_;
                        drp.colorAttachments[0].loadAction = MTLLoadActionClear;
                        drp.colorAttachments[0].storeAction = MTLStoreActionStore;
                        drp.colorAttachments[0].clearColor = MTLClearColorMake(0.5, 0.0, 0.0, 1.0);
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
                    drp.colorAttachments[0].clearColor = MTLClearColorMake(0.5, 0.0, 0.0, 1.0);
                    id<MTLRenderCommandEncoder> denc = [pkt.m3CmdBuf renderCommandEncoderWithDescriptor:drp];
                    [denc endEncoding];
                }
                fgDepthCleared_ = true;
            }

            const bool steadyDt = (dtS >= 0.010 && dtS <= 0.045);
            const bool doInterp = fgHasPrev_ && steadyDt && !fgState_->paused.load(std::memory_order_acquire);

            // Encode luma pyramid + optional optical flow motion search
            auto encodeFlow4 = [&](bool buildPrev, bool doMotion) {
#if DM_HAS_METAL4_SDK
                if (@available(iOS 26.0, *)) {
                    id<MTL4CommandBuffer> m4cb = pkt.m4CmdBuf;
                    id<MTL4ComputeCommandEncoder> enc = [m4cb computeCommandEncoder];
                    if (!enc) return;
                    enc.label = @"DesmumeMetal.FG.LumaFlow4";
                    [enc barrierAfterQueueStages:MTLStageAll
                                    beforeStages:(MTLStageDispatch | MTLStageBlit)
                               visibilityOptions:MTL4VisibilityOptionDevice];
                    id<MTL4ArgumentTable> tc = pkt.m4ArgTableC;
                    [enc setArgumentTable:tc];

                    auto lumaPass = [&](uint32_t s) {
                        [enc setComputePipelineState:fgLumaPso_];
                        [tc setTexture:fgHistory_[s].gpuResourceID atIndex:0];
                        [tc setTexture:fgLuma4_[s].gpuResourceID atIndex:1];
                        [tc setTexture:fgLuma16_[s].gpuResourceID atIndex:2];
                        [tc setTexture:fgHalfColor_[s].gpuResourceID atIndex:3];
                        [enc dispatchThreadgroups:MTLSizeMake((fgMvW_ + 15u) / 16u, (fgMvH_ + 15u) / 16u, 1)
                            threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                        fgLumaValid_[s] = true;
                    };
                    if (buildPrev) lumaPass(prev);
                    lumaPass(curr);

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

                            [enc fillBuffer:fgCutCounter_ range:NSMakeRange(0, 16) value:0];
                            [enc barrierAfterEncoderStages:(MTLStageDispatch | MTLStageBlit)
                                       beforeEncoderStages:MTLStageDispatch
                                         visibilityOptions:MTL4VisibilityOptionDevice];

                            [enc setComputePipelineState:fgCoarsePso_];
                            [tc setTexture:fgLuma16_[curr].gpuResourceID atIndex:0];
                            [tc setTexture:fgLuma16_[prev].gpuResourceID atIndex:1];
                            [tc setAddress:(uSlice.gpuAddress + 0) atIndex:0];
                            [tc setAddress:fgCoarseMv_.gpuAddress atIndex:1];
                            [enc dispatchThreadgroups:MTLSizeMake(fgCoarseBx_, fgCoarseBy_, 1)
                                threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                            [enc barrierAfterEncoderStages:MTLStageDispatch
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
                            [tc setAddress:fgSceneCutFlag_[curr].gpuAddress atIndex:2];
                            [tc setAddress:(uSlice.gpuAddress + 128) atIndex:3];
                            [tc setTexture:fgMotionTex_.gpuResourceID atIndex:0];
                            [tc setTexture:fgLuma4_[curr].gpuResourceID atIndex:1];
                            [tc setTexture:fgLuma4_[prev].gpuResourceID atIndex:2];
                            [enc dispatchThreadgroups:MTLSizeMake((fgMvW_ + 15u) / 16u, (fgMvH_ + 15u) / 16u, 1)
                                threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                        }
                    }
                    [enc barrierAfterStages:(MTLStageDispatch | MTLStageBlit)
                          beforeQueueStages:MTLStageAll
                          visibilityOptions:MTL4VisibilityOptionDevice];
                    [enc endEncoding];
                }
#endif
            };

            auto encodeFlow3 = [&](bool buildPrev, bool doMotion) {
                id<MTLCommandBuffer> cb = pkt.m3CmdBuf;
                if (!cb) return;
                auto lumaPass = [&](uint32_t s) {
                    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
                    [enc setComputePipelineState:fgLumaPso_];
                    [enc setTexture:fgHistory_[s] atIndex:0];
                    [enc setTexture:fgLuma4_[s] atIndex:1];
                    [enc setTexture:fgLuma16_[s] atIndex:2];
                    [enc setTexture:fgHalfColor_[s] atIndex:3];
                    [enc dispatchThreadgroups:MTLSizeMake((fgMvW_ + 15u) / 16u, (fgMvH_ + 15u) / 16u, 1)
                        threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                    [enc endEncoding];
                    fgLumaValid_[s] = true;
                };
                if (buildPrev) lumaPass(prev);
                lumaPass(curr);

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
                    [enc setBuffer:fgSceneCutFlag_[curr] offset:0 atIndex:2];
                    [enc setBytes:dims length:sizeof(dims) atIndex:3];
                    [enc setTexture:fgMotionTex_ atIndex:0];
                    [enc setTexture:fgLuma4_[curr] atIndex:1];
                    [enc setTexture:fgLuma4_[prev] atIndex:2];
                    [enc dispatchThreadgroups:MTLSizeMake((fgMvW_ + 15u) / 16u, (fgMvH_ + 15u) / 16u, 1)
                        threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                    [enc endEncoding];
                }
            };

            if (pkt.useMetal4) {
                encodeFlow4(doInterp && !fgLumaValid_[prev], doInterp);
            } else {
                encodeFlow3(doInterp && !fgLumaValid_[prev], doInterp);
            }

            if (doInterp) {
#if DM_HAS_METALFX_SDK
                if (@available(iOS 26.0, *)) {
                    const bool reset = fgResetNext_ || fgState_->lastSceneCut.exchange(false, std::memory_order_acq_rel);
#if DM_HAS_METAL4_SDK
                    if (pkt.useMetal4 && fgUsesMetal4_) {
                        id<MTL4FXFrameInterpolator> fi4 = fgInterpolator_;
                        fi4.colorTexture = fgHalfColor_[curr];
                        fi4.prevColorTexture = fgHalfColor_[prev];
                        fi4.depthTexture = fgDepthTex_;
                        fi4.motionTexture = fgMotionTex_;
                        fi4.outputTexture = fgMidTex_;
                        fi4.motionVectorScaleX = 1.0f;
                        fi4.motionVectorScaleY = 1.0f;
                        fi4.deltaTime = float(dtS);
                        fi4.nearPlane = 0.1f;
                        fi4.farPlane = 1000.0f;
                        fi4.fieldOfView = 60.0f;
                        fi4.aspectRatio = float(fgInterpW_) / float(std::max(1u, fgInterpH_));
                        fi4.jitterOffsetX = 0.0f;
                        fi4.jitterOffsetY = 0.0f;
                        fi4.depthReversed = NO;
                        fi4.shouldResetHistory = reset;
                        [fi4 encodeToCommandBuffer:pkt.m4CmdBuf];
                    } else
#endif
                    if (!pkt.useMetal4 && !fgUsesMetal4_) {
                        id<MTLFXFrameInterpolator> fi3 = fgInterpolator_;
                        fi3.colorTexture = fgHalfColor_[curr];
                        fi3.prevColorTexture = fgHalfColor_[prev];
                        fi3.depthTexture = fgDepthTex_;
                        fi3.motionTexture = fgMotionTex_;
                        fi3.outputTexture = fgMidTex_;
                        fi3.motionVectorScaleX = 1.0f;
                        fi3.motionVectorScaleY = 1.0f;
                        fi3.deltaTime = float(dtS);
                        fi3.nearPlane = 0.1f;
                        fi3.farPlane = 1000.0f;
                        fi3.fieldOfView = 60.0f;
                        fi3.aspectRatio = float(fgInterpW_) / float(std::max(1u, fgInterpH_));
                        fi3.jitterOffsetX = 0.0f;
                        fi3.jitterOffsetY = 0.0f;
                        fi3.depthReversed = NO;
                        fi3.shouldResetHistory = reset;
                        [fi3 encodeToCommandBuffer:pkt.m3CmdBuf];
                    }
                }
#endif
                fgResetNext_ = false;
            }

            // Acquire drawable for immediate midpoint (or native if warming up)
            id<CAMetalDrawable> drawable = nil;
            {
                std::lock_guard<std::mutex> dlk(fgState_->drawableMutex);
                drawable = [layer nextDrawable];
            }
            if (drawable) {
                id<MTLTexture> dstTex = drawable.texture;
#if DM_HAS_METAL4_SDK
                if (pkt.useMetal4 && pkt.m4CmdBuf) {
                    if (@available(iOS 26.0, *)) {
                        MTL4RenderPassDescriptor* crp = [MTL4RenderPassDescriptor new];
                        crp.colorAttachments[0].texture = dstTex;
                        crp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                        crp.colorAttachments[0].storeAction = MTLStoreActionStore;
                        id<MTL4RenderCommandEncoder> enc =
                            [static_cast<id<MTL4CommandBuffer>>(pkt.m4CmdBuf) renderCommandEncoderWithDescriptor:crp];
                        if (enc) {
                            [enc barrierAfterQueueStages:MTLStageAll
                                            beforeStages:(MTLStageVertex | MTLStageFragment)
                                       visibilityOptions:MTL4VisibilityOptionDevice];
                            id<MTL4ArgumentTable> tf = pkt.m4ArgTableF;
                            [enc setArgumentTable:tf atStages:MTLRenderStageFragment];
                            if (doInterp) {
                                [enc setRenderPipelineState:fgCopyCutPso_];
                                [tf setTexture:fgMidTex_.gpuResourceID atIndex:0];
                                [tf setTexture:fgHistory_[curr].gpuResourceID atIndex:1];
                                [tf setAddress:fgSceneCutFlag_[curr].gpuAddress atIndex:0];
                            } else {
                                [enc setRenderPipelineState:fgCopyPso_];
                                [tf setTexture:fgHistory_[curr].gpuResourceID atIndex:0];
                            }
                            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                            [enc endEncoding];
                        }
                    }
                } else
#endif
                if (pkt.m3CmdBuf) {
                    MTLRenderPassDescriptor* crp = [MTLRenderPassDescriptor renderPassDescriptor];
                    crp.colorAttachments[0].texture = dstTex;
                    crp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                    crp.colorAttachments[0].storeAction = MTLStoreActionStore;
                    id<MTLRenderCommandEncoder> enc = [pkt.m3CmdBuf renderCommandEncoderWithDescriptor:crp];
                    if (enc) {
                        if (doInterp) {
                            [enc setRenderPipelineState:fgCopyCutPso_];
                            [enc setFragmentTexture:fgMidTex_ atIndex:0];
                            [enc setFragmentTexture:fgHistory_[curr] atIndex:1];
                            [enc setFragmentBuffer:fgSceneCutFlag_[curr] offset:0 atIndex:0];
                        } else {
                            [enc setRenderPipelineState:fgCopyPso_];
                            [enc setFragmentTexture:fgHistory_[curr] atIndex:0];
                        }
                        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                        [enc endEncoding];
                    }
                }
            }

            rt_->CommitFrame(pkt, drawable, false);
            if (drawable) {
                const bool wasCut = doInterp && fgSceneCutFlag_[curr] &&
                                    (*static_cast<const uint32_t*>(fgSceneCutFlag_[curr].contents) != 0u);
                if (wasCut) fgState_->lastSceneCut.store(true, std::memory_order_release);
                const bool emittedMid = doInterp && !wasCut;
                RecordPresented(emittedMid);
                outMetrics.emittedInterpolated = emittedMid;

                // Schedule crisp native frame halfway through the interval (120 Hz ProMotion!)
                if (doInterp && fgPresentQueue_) {
                    auto st = fgState_;
                    id<MTLTexture> nativeSnap = fgHistory_[curr];
                    id<MTLRenderPipelineState> copyPso = fgCopyPso_;
                    id<MTLCommandQueue> q3 = rt_->Queue3();
                    id<MTLSharedEvent> tlEv = rt_->TimelineEvent();
                    const uint64_t waitVal = pkt.timelineValue;
                    CAMetalLayer* targetLayer = layer;
                    const double halfDt = std::clamp(dtS * 0.45, 0.004, 0.012);
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, int64_t(halfDt * 1e9)),
                                   fgPresentQueue_, ^{
                        if (st->shutdown.load(std::memory_order_acquire) ||
                            st->paused.load(std::memory_order_acquire) ||
                            st->followupGen.load(std::memory_order_acquire) != myGen) {
                            return;
                        }
                        @autoreleasepool {
                            id<CAMetalDrawable> natDrawable = nil;
                            {
                                std::unique_lock<std::mutex> dlk(st->drawableMutex, std::try_to_lock);
                                if (!dlk.owns_lock()) return;
                                if (st->followupGen.load(std::memory_order_acquire) != myGen) return;
                                natDrawable = [targetLayer nextDrawable];
                            }
                            if (!natDrawable) return;
                            id<MTLCommandBuffer> cb = [q3 commandBuffer];
                            if (!cb) return;
                            cb.label = @"DesmumeMetal.FG.PresentNative";
                            if (tlEv && waitVal > 0) {
                                [cb encodeWaitForEvent:tlEv value:waitVal];
                            }
                            MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
                            rp.colorAttachments[0].texture = natDrawable.texture;
                            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
                            if (enc) {
                                [enc setRenderPipelineState:copyPso];
                                [enc setFragmentTexture:nativeSnap atIndex:0];
                                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                                [enc endEncoding];
                            }
                            [cb presentDrawable:natDrawable];
                            [cb commit];

                            const double now2 = CACurrentMediaTime();
                            std::lock_guard<std::mutex> mlk(st->metricsMutex);
                            if (st->windowStartS <= 0.0) st->windowStartS = now2;
                            st->windowPresented += 1;
                            const double el = now2 - st->windowStartS;
                            if (el >= 0.5) {
                                st->presentedFps.store(double(st->windowPresented) / el, std::memory_order_relaxed);
                                st->interpolatedFps.store(double(st->windowInterpolated) / el, std::memory_order_relaxed);
                                st->windowStartS = now2;
                                st->windowPresented = 0;
                                st->windowInterpolated = 0;
                            }
                        }
                    });
                }
            }

            {
                std::lock_guard<std::mutex> clk(captureMutex_);
                lastComposedTex_ = fgHistory_[curr];
                lastComposedW_ = surfW;
                lastComposedH_ = surfH;
            }
            fgHasPrev_ = true;
            fgSlot_ ^= 1u;
        } else {
            // 6. Path B: Standard direct Metal 4 / Metal 3 presentation (zero FI overhead)
            id<CAMetalDrawable> drawable = [layer nextDrawable];
            if (drawable) {
                EncodeComposePass(pkt, drawable.texture, surfW, surfH, topRect, botRect, topSrc, botSrc, cfg);
            }
            // Optional AirPlay external display mirror
            id<CAMetalDrawable> extDrawable = extLayer ? [extLayer nextDrawable] : nil;
            if (extDrawable) {
                const uint32_t ew = uint32_t(extDrawable.texture.width);
                const uint32_t eh = uint32_t(extDrawable.texture.height);
                ScreenRectPx et{}, eb{};
                ComputeLayout(ew, eh, false, cfg, et, eb);
                EncodeComposePass(pkt, extDrawable.texture, ew, eh, et, eb, topSrc, botSrc, cfg);
            }
            rt_->CommitFrame(pkt, drawable, false);
            if (extDrawable) {
                [extDrawable present];
            }
            if (drawable) {
                RecordPresented(false);
            }
        }

        outMetrics.metal4Active = rt_->IsMetal4Active();
        outMetrics.metalfxSpatialActive = (spatialRanTop || spatialRanBot);
        outMetrics.fiActive = fiReady;
        outMetrics.outputWidth = surfW;
        outMetrics.outputHeight = surfH;
        outMetrics.presentedFps = fgState_->presentedFps.load(std::memory_order_relaxed);
        outMetrics.interpolatedFps = fgState_->interpolatedFps.load(std::memory_order_relaxed);
        std::snprintf(outMetrics.fiStatus, sizeof(outMetrics.fiStatus), "%s", fiStatus);
    }
}

int MetalPresenter::CaptureLastRGBA(uint8_t** outRgba, uint32_t* outW, uint32_t* outH) {
    if (!outRgba || !outW || !outH) return -1;
    *outRgba = nullptr;
    *outW = 0;
    *outH = 0;
    if (!topTex_) return -1;

    // Capture stacked Top + Bottom directly from shared UMA textures (safe for OCR & screenshots!)
    const uint32_t tw = topTexW_;
    const uint32_t th = topTexH_;
    const uint32_t bw = botTex_ ? botTexW_ : 0;
    const uint32_t bh = botTex_ ? botTexH_ : 0;
    const uint32_t outWidth = std::max(tw, bw);
    const uint32_t outHeight = th + bh;
    if (outWidth == 0 || outHeight == 0) return -1;

    uint8_t* buf = static_cast<uint8_t*>(std::calloc(size_t(outWidth) * outHeight, 4u));
    if (!buf) return -1;

    [topTex_ getBytes:buf
          bytesPerRow:outWidth * 4u
           fromRegion:MTLRegionMake2D(0, 0, tw, th)
          mipmapLevel:0];
    if (botTex_ && bw > 0 && bh > 0) {
        [botTex_ getBytes:(buf + size_t(th) * outWidth * 4u)
              bytesPerRow:outWidth * 4u
               fromRegion:MTLRegionMake2D(0, 0, bw, bh)
              mipmapLevel:0];
    }

    *outRgba = buf;
    *outW = outWidth;
    *outH = outHeight;
    return 0;
}

} // namespace DesmumeMetal
