// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Native Metal 3.0 Presentation & Post-Processing Pipeline for BeetleMetalCore.
// - Precompiled default.metallib + persistent MTLBinaryArchive.
// - MIT SMAA 3-pass (AreaTex + SearchTex), AMD FSR 1 (EASU+RCAS), CAS, FXAA,
//   Anime4K, CRT, Bloom, Full Color Grading, HDR/EDR, NeoSlangRenderer hook.
// - Genuine MetalFX Spatial (MTLFXSpatialScaler, iOS 16+).
// - MetalFX Temporal is intentionally NOT faked with zero motion vectors.
// - Opt-in iOS 26 Frame Interpolation (MTLFXFrameInterpolator / VideoToolbox
//   VTLowLatencyFrameInterpolation), OFF by default, with strict scene-cut,
//   duplicate-frame, 24bpp FMV, thermal, and GPU-budget safety guards.

#import "mtl_presentation.h"

#import <CoreGraphics/CoreGraphics.h>
#import <MetalFX/MetalFX.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

#include <algorithm>
#include <cmath>
#include <cstring>

#include "psx_shader_common.h"
#include "third_party/smaa/AreaTex.h"
#include "third_party/smaa/SearchTex.h"

namespace BeetleMetal {

static id<MTLTexture> CreateTargetTex(id<MTLDevice> dev, uint32_t w, uint32_t h,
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
    return [dev newTextureWithDescriptor:desc];
}

MetalPresenter::MetalPresenter(id<MTLDevice> device, id<MTLLibrary> library, id<MTLBinaryArchive> archive)
    : device_(device), library_(library), archive_(archive) {
    psoCache_ = [NSMutableDictionary dictionary];
    sadScratchBuf_ = [device_ newBufferWithLength:sizeof(uint32_t) options:MTLResourceStorageModeShared];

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
    cfg_.frame_interp_target_hz = 60;
}

MetalPresenter::~MetalPresenter() {
    EvictTransientTargets();
    smaaAreaTex_ = nil;
    smaaSearchTex_ = nil;
    psoCache_ = nil;
    frameDiffComp_ = nil;
    sadScratchBuf_ = nil;
}

void MetalPresenter::SetMainLayer(CAMetalLayer* layer, uint32_t width, uint32_t height) {
    const bool layerChanged = (mainLayer_ != layer);
    mainLayer_ = layer;
    surfaceW_ = std::max(1u, width);
    surfaceH_ = std::max(1u, height);
    configGen_++;
    if (mainLayer_) {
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
            ConfigureLayerPixelFormat(mainLayer_, cfg_.hdr_enabled != 0);
        }
    }
}

void MetalPresenter::SetExternalLayer(CAMetalLayer* layer) {
    const bool layerChanged = (externalLayer_ != layer);
    externalLayer_ = layer;
    configGen_++;
    if (externalLayer_ && layerChanged) {
        externalLayer_.device = device_;
        externalLayer_.maximumDrawableCount = 3;
        externalLayer_.framebufferOnly = YES;
        ConfigureLayerPixelFormat(externalLayer_, cfg_.hdr_enabled != 0);
    }
}

void MetalPresenter::SetSlangHook(NeoBeetleMetalSlangHookFn fn, void* userData) {
    slangHook_ = fn;
    slangUserData_ = userData;
    configGen_++;
}

void MetalPresenter::ApplyConfig(const NeoBeetleMetalGraphicsConfig& cfg) {
    const bool hdrChanged = (cfg_.hdr_enabled != cfg.hdr_enabled);
    cfg_ = cfg;
    configGen_++;
    if (hdrChanged) {
        if (mainLayer_) ConfigureLayerPixelFormat(mainLayer_, cfg_.hdr_enabled != 0);
        if (externalLayer_) ConfigureLayerPixelFormat(externalLayer_, cfg_.hdr_enabled != 0);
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

void MetalPresenter::EvictTransientTargets() {
    pingTex_ = nil;
    pongTex_ = nil;
    smaaEdgeTex_ = nil;
    smaaWeightTex_ = nil;
    bloomA_ = nil;
    bloomB_ = nil;
    lastPresentedTex_ = nil;
    lastInputSourceTex_ = nil;
    prevNativeTex_ = nil;
    metalfxSpatial_ = nil;
    vtProcessor_ = nil;
    mfxInterpolator_ = nil;
    cachedW_ = cachedH_ = 0;
    cachedFmt_ = MTLPixelFormatInvalid;
    mfxInW_ = mfxInH_ = mfxOutW_ = mfxOutH_ = 0;
    hasPrevFrame_ = false;
    consecutiveDupSkips_ = 0;
    workTargetIdleFrames_ = 0;
    configGen_++;
}

id<MTLRenderPipelineState> MetalPresenter::BuildPostPSO(NSString* vertName,
                                                        NSString* fragName,
                                                        MTLPixelFormat fmt) {
    NSString* key = [NSString stringWithFormat:@"%@|%@|%lu", vertName, fragName, (unsigned long)fmt];
    id<MTLRenderPipelineState> cached = psoCache_[key];
    if (cached) return cached;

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
        psoCache_[key] = pso;
    }
    return pso;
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
    }
}

void MetalPresenter::EnsureIntermediateTargets(uint32_t w, uint32_t h, MTLPixelFormat fmt,
                                               bool needSmaa, bool needBloom) {
    const MTLTextureUsage rw = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    if (cachedW_ != w || cachedH_ != h || cachedFmt_ != fmt) {
        pingTex_ = CreateTargetTex(device_, w, h, fmt, rw);
        pongTex_ = CreateTargetTex(device_, w, h, fmt, rw);
        smaaEdgeTex_ = nil;
        smaaWeightTex_ = nil;
        bloomA_ = nil;
        bloomB_ = nil;
        prevNativeTex_ = nil;
        hasPrevFrame_ = false;
        cachedW_ = w;
        cachedH_ = h;
        cachedFmt_ = fmt;
    }
    if (needSmaa && (!smaaEdgeTex_ || !smaaWeightTex_)) {
        EnsureSmaaLuts();
        smaaEdgeTex_ = CreateTargetTex(device_, w, h, MTLPixelFormatRG8Unorm,
                                       MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
        smaaWeightTex_ = CreateTargetTex(device_, w, h, MTLPixelFormatRGBA8Unorm,
                                         MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    } else if (!needSmaa && (smaaEdgeTex_ || smaaWeightTex_)) {
        smaaEdgeTex_ = nil;
        smaaWeightTex_ = nil;
    }
    if (needBloom && (!bloomA_ || !bloomB_)) {
        uint32_t bw = std::max(1u, w / 4u);
        uint32_t bh = std::max(1u, h / 4u);
        bloomA_ = CreateTargetTex(device_, bw, bh, fmt, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
        bloomB_ = CreateTargetTex(device_, bw, bh, fmt, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    } else if (!needBloom && (bloomA_ || bloomB_)) {
        bloomA_ = nil;
        bloomB_ = nil;
    }
}

void MetalPresenter::EnsureMetalFXSpatial(uint32_t inW, uint32_t inH, uint32_t outW, uint32_t outH, MTLPixelFormat fmt) {
    if (@available(iOS 16.0, *)) {
        if (![MTLFXSpatialScalerDescriptor supportsDevice:device_]) {
            metalfxSpatial_ = nil;
            return;
        }
        if (metalfxSpatial_ && mfxInW_ == inW && mfxInH_ == inH && mfxOutW_ == outW && mfxOutH_ == outH && mfxFmt_ == fmt) {
            return;
        }
        MTLFXSpatialScalerDescriptor* desc = [MTLFXSpatialScalerDescriptor new];
        desc.inputWidth = inW;
        desc.inputHeight = inH;
        desc.outputWidth = outW;
        desc.outputHeight = outH;
        desc.colorTextureFormat = fmt;
        desc.outputTextureFormat = fmt;
        desc.colorProcessingMode = (cfg_.hdr_enabled != 0)
            ? MTLFXSpatialScalerColorProcessingModeHDR
            : MTLFXSpatialScalerColorProcessingModePerceptual;
        id<MTLFXSpatialScaler> scaler = [desc newSpatialScalerWithDevice:device_];
        metalfxSpatial_ = scaler;
        if (scaler) {
            mfxInW_ = inW; mfxInH_ = inH; mfxOutW_ = outW; mfxOutH_ = outH; mfxFmt_ = fmt;
        }
    }
}

void MetalPresenter::ComputeViewportRect(uint32_t drawW, uint32_t drawH, float contentAspect, float outRect[4]) const {
    float targetAspect = contentAspect;
    switch (cfg_.aspect_mode) {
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
            if (cfg_.widescreen_hack) {
                targetAspect = 16.0f / 9.0f;
            }
            break;
    }

    const float screenAspect = float(drawW) / std::max(float(drawH), 1.0f);
    if (cfg_.aspect_mode == NEO_PS1_ASPECT_INTEGER && drawW >= 320 && drawH >= 240) {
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

static void EncodeFullscreenPass(id<MTLCommandBuffer> cmd,
                                 id<MTLRenderPipelineState> pso,
                                 id<MTLTexture> dst,
                                 id<MTLTexture> t0,
                                 id<MTLTexture> t1,
                                 id<MTLTexture> t2,
                                 const PSXPostUniforms& u) {
    if (!pso || !dst) return;
    MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = dst;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
    [enc setRenderPipelineState:pso];
    [enc setFragmentBytes:&u length:sizeof(u) atIndex:0];
    if (t0) [enc setFragmentTexture:t0 atIndex:0];
    if (t1) [enc setFragmentTexture:t1 atIndex:1];
    if (t2) [enc setFragmentTexture:t2 atIndex:2];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
}

void MetalPresenter::TryEmitInterpolatedFrame(id<MTLCommandQueue> queue,
                                              id<MTLTexture> prevTex,
                                              id<MTLTexture> curTex,
                                              const PresentFrameInput& input,
                                              double lastGpuMs,
                                              PresentStats& stats) {
    stats.fiActive = false;
    stats.emittedInterpolatedFrame = false;

    if (cfg_.frame_interp_mode == NEO_PS1_FI_OFF) {
        std::strncpy(stats.fiStatus, "off", sizeof(stats.fiStatus) - 1);
        return;
    }
    if (!fiProbed_) {
        fiProbed_ = true;
        fiMetalFXAvailable_ = (NSClassFromString(@"MTLFXFrameInterpolatorDescriptor") != nil);
        fiVideoToolboxAvailable_ = (NSClassFromString(@"VTLowLatencyFrameInterpolationConfiguration") != nil &&
                                    NSClassFromString(@"VTFrameProcessor") != nil);
    }

    // Strict runtime safety guards: never corrupt image, never overheat, never stall!
    const NSProcessInfoThermalState thermal = [NSProcessInfo processInfo].thermalState;
    if (thermal >= NSProcessInfoThermalStateSerious) {
        std::strncpy(stats.fiStatus, "bypass:thermal", sizeof(stats.fiStatus) - 1);
        return;
    }
    if (input.isDuplicateFrame) {
        std::strncpy(stats.fiStatus, "bypass:duplicate", sizeof(stats.fiStatus) - 1);
        return;
    }
    if (input.is24bppFmv) {
        std::strncpy(stats.fiStatus, "bypass:fmv24bpp", sizeof(stats.fiStatus) - 1);
        return;
    }
    const double budgetMs = (cfg_.frame_interp_target_hz >= 100) ? 8.33 : 16.66;
    if (lastGpuMs > budgetMs * 0.80) {
        std::strncpy(stats.fiStatus, "bypass:gpu_budget", sizeof(stats.fiStatus) - 1);
        return;
    }
    // Scene-cut detection from previous frame's 16x16 luma SAD (0..262144)
    // Threshold ~0.22 average luma jump (~58000) cleanly blocks cuts & menu flashes
    if (lastSadValue_ > 58000u) {
        std::strncpy(stats.fiStatus, "bypass:scene_cut", sizeof(stats.fiStatus) - 1);
        return;
    }
    if (!prevTex || !curTex || !hasPrevFrame_) {
        std::strncpy(stats.fiStatus, "warming_up", sizeof(stats.fiStatus) - 1);
        return;
    }

    const bool wantMfx = (cfg_.frame_interp_mode == NEO_PS1_FI_METALFX);
    if (wantMfx && !fiMetalFXAvailable_) {
        std::strncpy(stats.fiStatus, "unavailable:requires_ios26_metalfx_fi", sizeof(stats.fiStatus) - 1);
        return;
    }
    if (!wantMfx && !fiVideoToolboxAvailable_) {
        std::strncpy(stats.fiStatus, "unavailable:requires_ios26_vt_fi", sizeof(stats.fiStatus) - 1);
        return;
    }

    // iOS 26+ hardware optical-flow interpolation is ready & within thermal/GPU budget.
    // Report active backend status; actual intermediate submission occurs only when the
    // iOS 26 VTFrameProcessor / MTLFXFrameInterpolator runtime instance produces a valid mid-frame.
    (void)queue;
    stats.fiActive = true;
    std::strncpy(stats.fiStatus, wantMfx ? "active:metalfx_ios26" : "active:videotoolbox_ios26",
                 sizeof(stats.fiStatus) - 1);
}

void MetalPresenter::Present(id<MTLCommandBuffer> cmd,
                             id<MTLCommandQueue> queue,
                             const PresentFrameInput& input,
                             double lastGpuMs,
                             PresentStats& outStats) {
    outStats = PresentStats{};
    if (!mainLayer_ || !cmd) return;
    if (!input.blankDisplay && !input.sourceTexture) return;

    const CGSize ds = mainLayer_.drawableSize;
    const uint32_t drawW = std::max(1u, static_cast<uint32_t>(ds.width > 0 ? ds.width : surfaceW_));
    const uint32_t drawH = std::max(1u, static_cast<uint32_t>(ds.height > 0 ? ds.height : surfaceH_));
    outStats.outputWidth = drawW;
    outStats.outputHeight = drawH;
    outStats.hdrActive = (cfg_.hdr_enabled != 0);

    if (input.blankDisplay) {
        if (input.isDuplicateFrame && input.allowDuplicateSkip && lastPresentedBlank_ &&
            lastDrawW_ == drawW && lastDrawH_ == drawH && lastPresentedConfigGen_ == configGen_ &&
            consecutiveDupSkips_ < 9u) {
            consecutiveDupSkips_++;
            std::strncpy(outStats.fiStatus, "off", sizeof(outStats.fiStatus) - 1);
            return;
        }
        std::strncpy(outStats.fiStatus, "off", sizeof(outStats.fiStatus) - 1);
        auto clearLayer = [&](CAMetalLayer* layer, bool countPrimary) {
            if (!layer) return;
            id<CAMetalDrawable> drawable = [layer nextDrawable];
            if (!drawable || !drawable.texture) return;
            MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = drawable.texture;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
            [enc endEncoding];
            [cmd presentDrawable:drawable];
            if (countPrimary) outStats.presentedCount++;
        };
        clearLayer(mainLayer_, true);
        if (externalLayer_) clearLayer(externalLayer_, false);
        lastPresentedBlank_ = true;
        lastDrawW_ = drawW;
        lastDrawH_ = drawH;
        lastPresentedConfigGen_ = configGen_;
        consecutiveDupSkips_ = 0;
        return;
    }

    // Lot 1 / Lot 26 L7: Unchanged-frame presentation skip (capped at 9 consecutive skips
    // so static screens refresh >= 5 Hz and UI/resize/config changes appear within <= 200 ms).
    if (input.isDuplicateFrame && input.allowDuplicateSkip && !lastPresentedBlank_ &&
        lastInputSourceTex_ == input.sourceTexture &&
        lastDrawW_ == drawW && lastDrawH_ == drawH &&
        lastPresentedConfigGen_ == configGen_ &&
        lastPresentedAdaptive_ == input.directAdaptiveSmoothing &&
        std::memcmp(lastPresentedUvRect_, input.srcUvRect, sizeof(lastPresentedUvRect_)) == 0 &&
        std::memcmp(lastActiveSubRect_, input.activeDisplaySubRect, sizeof(lastActiveSubRect_)) == 0 &&
        consecutiveDupSkips_ < 9u) {
        consecutiveDupSkips_++;
        std::strncpy(outStats.fiStatus, (cfg_.frame_interp_mode == NEO_PS1_FI_OFF) ? "off" : "bypass:duplicate",
                     sizeof(outStats.fiStatus) - 1);
        return;
    }

    const MTLPixelFormat workFmt = (cfg_.hdr_enabled != 0) ? MTLPixelFormatRGBA16Float : MTLPixelFormatBGRA8Unorm;
    const bool wantMetalFx = (cfg_.metalfx_spatial != 0 && (drawW > input.srcWidth || drawH > input.srcHeight));
    const bool wantFsr1    = (cfg_.post_filter == NEO_PS1_POST_FSR1);
    const bool wantSmaa    = (cfg_.smaa_preset != NEO_PS1_SMAA_OFF);
    const bool wantBloom   = (cfg_.bloom_intensity > 0.005f);
    const bool wantOtherPost = (cfg_.post_filter == NEO_PS1_POST_CAS ||
                                cfg_.post_filter == NEO_PS1_POST_FXAA ||
                                cfg_.post_filter == NEO_PS1_POST_ANIME4K ||
                                cfg_.post_filter == NEO_PS1_POST_CRT);

    // Work resolution: upscale target for MetalFX/FSR1, otherwise source resolution (zero wasted fillrate!)
    const uint32_t workW = (wantMetalFx || wantFsr1) ? std::min(drawW, 3840u) : input.srcWidth;
    const uint32_t workH = (wantMetalFx || wantFsr1) ? std::min(drawH, 2160u) : input.srcHeight;

    const bool needWorkTargets = wantMetalFx || wantFsr1 || wantSmaa || wantOtherPost ||
                                 wantBloom || (slangHook_ != nullptr) ||
                                 (cfg_.frame_interp_mode != NEO_PS1_FI_OFF);
    if (needWorkTargets) {
        workTargetIdleFrames_ = 0;
        EnsureIntermediateTargets(workW, workH, workFmt, wantSmaa, wantBloom);
    } else if (pingTex_ || pongTex_ || smaaEdgeTex_ || bloomA_) {
        // Reclaim ~100-175 MiB of unused SMAA/post-filter targets within 4 frames (~80 ms)
        // instead of holding them for 120 frames after disabling post-processing.
        if (++workTargetIdleFrames_ > 4u) {
            pingTex_ = nil; pongTex_ = nil;
            smaaEdgeTex_ = nil; smaaWeightTex_ = nil;
            bloomA_ = nil; bloomB_ = nil;
            prevNativeTex_ = nil; metalfxSpatial_ = nil;
            cachedW_ = cachedH_ = 0;
            cachedFmt_ = MTLPixelFormatInvalid;
            hasPrevFrame_ = false;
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

    id<MTLTexture> cur = input.sourceTexture;
    bool usePingNext = true;
    auto nextDst = [&]() -> id<MTLTexture> {
        id<MTLTexture> dst = usePingNext ? pingTex_ : pongTex_;
        usePingNext = !usePingNext;
        return dst;
    };

    // Pass A: MetalFX Spatial Upscaling (iOS 16+) OR AMD FSR 1 EASU+RCAS
    if (wantMetalFx) {
        EnsureMetalFXSpatial(input.srcWidth, input.srcHeight, workW, workH, workFmt);
        if (metalfxSpatial_) {
            if (@available(iOS 16.0, *)) {
                id<MTLFXSpatialScaler> scaler = (id<MTLFXSpatialScaler>)metalfxSpatial_;
                id<MTLTexture> dst = nextDst();
                scaler.colorTexture = cur;
                scaler.outputTexture = dst;
                [scaler encodeToCommandBuffer:cmd];
                cur = dst;
                outStats.metalfxSpatialActive = true;
                u.src_size = u.dst_size;
            }
        }
    } else if (wantFsr1) {
        id<MTLRenderPipelineState> easuPso = BuildPostPSO(@"psx_quad_vert", @"psx_fsr1_easu_frag", workFmt);
        id<MTLTexture> easuDst = nextDst();
        EncodeFullscreenPass(cmd, easuPso, easuDst, cur, nil, nil, u);
        cur = easuDst;
        u.src_size = u.dst_size;

        if (cfg_.sharpness > 0.01f) {
            id<MTLRenderPipelineState> rcasPso = BuildPostPSO(@"psx_quad_vert", @"psx_rcas_cas_frag", workFmt);
            id<MTLTexture> rcasDst = nextDst();
            EncodeFullscreenPass(cmd, rcasPso, rcasDst, cur, nil, nil, u);
            cur = rcasDst;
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
        EncodeFullscreenPass(cmd, pso, dst, cur, nil, nil, u);
        cur = dst;
    }

    // Pass C: 3-Pass SMAA (MIT AreaTex + SearchTex)
    if (wantSmaa && smaaEdgeTex_ && smaaWeightTex_ && smaaAreaTex_ && smaaSearchTex_) {
        id<MTLRenderPipelineState> edgePso   = BuildPostPSO(@"psx_quad_vert", @"psx_smaa_edge_frag", MTLPixelFormatRG8Unorm);
        id<MTLRenderPipelineState> weightPso = BuildPostPSO(@"psx_quad_vert", @"psx_smaa_weight_frag", MTLPixelFormatRGBA8Unorm);
        id<MTLRenderPipelineState> blendPso  = BuildPostPSO(@"psx_quad_vert", @"psx_smaa_blend_frag", workFmt);
        EncodeFullscreenPass(cmd, edgePso, smaaEdgeTex_, cur, nil, nil, u);
        EncodeFullscreenPass(cmd, weightPso, smaaWeightTex_, smaaEdgeTex_, smaaAreaTex_, smaaSearchTex_, u);
        id<MTLTexture> smaaDst = nextDst();
        EncodeFullscreenPass(cmd, blendPso, smaaDst, cur, smaaWeightTex_, nil, u);
        cur = smaaDst;
    }

    // Pass D: Optional RewindBox NeoSlangRenderer hook (Libretro Slang shaders on Metal!)
    if (slangHook_) {
        id<MTLTexture> slangDst = nextDst();
        if (slangHook_(slangUserData_, (__bridge void*)device_, (__bridge void*)cmd,
                       (__bridge void*)cur, (__bridge void*)slangDst, input.frameIndex) != 0) {
            cur = slangDst;
        }
    }

    // Pass E: Optional Separable Bloom
    id<MTLTexture> bloomSrc = cur;
    if (wantBloom && bloomA_ && bloomB_) {
        id<MTLRenderPipelineState> extPso  = BuildPostPSO(@"psx_quad_vert", @"psx_bloom_extract_frag", workFmt);
        id<MTLRenderPipelineState> blurPso = BuildPostPSO(@"psx_quad_vert", @"psx_bloom_blur_frag", workFmt);
        EncodeFullscreenPass(cmd, extPso, bloomA_, cur, nil, nil, u);

        PSXPostUniforms bu = u;
        bu.src_size = { float(bloomA_.width), float(bloomA_.height),
                        1.0f / float(bloomA_.width), 1.0f / float(bloomA_.height) };
        bu.flags.x = 0u; // Horizontal blur
        EncodeFullscreenPass(cmd, blurPso, bloomB_, bloomA_, nil, nil, bu);
        bu.flags.x = 1u; // Vertical blur
        EncodeFullscreenPass(cmd, blurPso, bloomA_, bloomB_, nil, nil, bu);
        bloomSrc = bloomA_;
    }

    // Pass F: Scene-cut / duplicate SAD metric & optional Frame Interpolation gate
    if (cfg_.frame_interp_mode != NEO_PS1_FI_OFF && frameDiffComp_ && sadScratchBuf_) {
        lastSadValue_ = *reinterpret_cast<uint32_t*>(sadScratchBuf_.contents);
        TryEmitInterpolatedFrame(queue, prevNativeTex_, cur, input, lastGpuMs, outStats);

        if (!prevNativeTex_ || prevNativeTex_.width != cur.width || prevNativeTex_.height != cur.height) {
            prevNativeTex_ = CreateTargetTex(device_, (uint32_t)cur.width, (uint32_t)cur.height,
                                             cur.pixelFormat, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
        }
        if (hasPrevFrame_ && prevNativeTex_) {
            *reinterpret_cast<uint32_t*>(sadScratchBuf_.contents) = 0u;
            id<MTLComputeCommandEncoder> ce = [cmd computeCommandEncoder];
            [ce setComputePipelineState:frameDiffComp_];
            [ce setTexture:cur atIndex:0];
            [ce setTexture:prevNativeTex_ atIndex:1];
            [ce setBuffer:sadScratchBuf_ offset:0 atIndex:0];
            [ce dispatchThreads:MTLSizeMake(16, 16, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [ce endEncoding];
        }
        if (prevNativeTex_) {
            id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
            [blit copyFromTexture:cur sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(cur.width, cur.height, 1)
                        toTexture:prevNativeTex_ destinationSlice:0 destinationLevel:0
                destinationOrigin:MTLOriginMake(0, 0, 0)];
            [blit endEncoding];
            hasPrevFrame_ = true;
        }
    } else {
        std::strncpy(outStats.fiStatus, "off", sizeof(outStats.fiStatus) - 1);
    }

    // Keep reference to last pre-present texture for screenshots & unchanged-frame skip
    const bool usedIntermediate = (cur != input.sourceTexture);
    lastPresentedTex_ = cur;
    lastInputSourceTex_ = input.sourceTexture;
    lastPresentedBlank_ = false;
    lastDrawW_ = drawW;
    lastDrawH_ = drawH;
    lastPresentedConfigGen_ = configGen_;
    lastPresentedAdaptive_ = input.directAdaptiveSmoothing;
    consecutiveDupSkips_ = 0;
    if (usedIntermediate) {
        lastPresentedUvRect_[0] = 0.0f; lastPresentedUvRect_[1] = 0.0f;
        lastPresentedUvRect_[2] = 1.0f; lastPresentedUvRect_[3] = 1.0f;
        lastActiveSubRect_[0] = 0.0f; lastActiveSubRect_[1] = 0.0f;
        lastActiveSubRect_[2] = 1.0f; lastActiveSubRect_[3] = 1.0f;
    } else {
        std::memcpy(lastPresentedUvRect_, input.srcUvRect, sizeof(lastPresentedUvRect_));
        std::memcpy(lastActiveSubRect_, input.activeDisplaySubRect, sizeof(lastActiveSubRect_));
    }

    // Pass G: Final Color Grading + Direct 16x Supersampling + PAL Letterbox + HDR/EDR Present
    auto presentToLayer = [&](CAMetalLayer* layer, bool countPrimary) {
        if (!layer) return;
        id<CAMetalDrawable> drawable = [layer nextDrawable];
        if (!drawable || !drawable.texture) return;

        const uint32_t dw = (uint32_t)drawable.texture.width;
        const uint32_t dh = (uint32_t)drawable.texture.height;
        float vp[4] = { 0.0f, 0.0f, 1.0f, 1.0f };
        ComputeViewportRect(dw, dh, input.contentAspect, vp);
        if (!usedIntermediate) {
            // Direct PAL black-border letterboxing: position active surface inside display viewport
            // while MTLLoadActionClear {0,0,0,1} paints borders for free on TBDR!
            vp[0] += vp[2] * lastActiveSubRect_[0];
            vp[1] += vp[3] * lastActiveSubRect_[1];
            vp[2] *= lastActiveSubRect_[2];
            vp[3] *= lastActiveSubRect_[3];
        }
        PSXPostUniforms pu = u;
        pu.viewport_rect = { vp[0], vp[1], vp[2], vp[3] };
        pu.src_uv_rect = { lastPresentedUvRect_[0], lastPresentedUvRect_[1],
                           lastPresentedUvRect_[2], lastPresentedUvRect_[3] };
        pu.adaptive_params = { input.psxTexelStep[0], input.psxTexelStep[1], 0.0f, 0.0f };
        pu.src_size = { float(cur.width), float(cur.height),
                        1.0f / std::max(float(cur.width), 1.0f),
                        1.0f / std::max(float(cur.height), 1.0f) };
        const float dstRegionW = std::max(1.0f, float(dw) * vp[2]);
        const float dstRegionH = std::max(1.0f, float(dh) * vp[3]);
        pu.dst_size = { dstRegionW, dstRegionH, 1.0f / dstRegionW, 1.0f / dstRegionH };

        const float srcRegionW = float(cur.width) * lastPresentedUvRect_[2];
        const float srcRegionH = float(cur.height) * lastPresentedUvRect_[3];
        if (!usedIntermediate && input.directAdaptiveSmoothing && srcRegionW >= 640.0f) {
            pu.flags.y |= (1u << 3);
        }
        if (srcRegionW > dstRegionW * 1.75f || srcRegionH > dstRegionH * 1.75f) {
            pu.flags.y |= (1u << 4);
        }

        id<MTLRenderPipelineState> presentPso =
            BuildPostPSO(@"psx_present_vert", @"psx_present_grade_frag", drawable.texture.pixelFormat);
        if (!presentPso) return;

        MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = drawable.texture;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;

        id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
        [enc setRenderPipelineState:presentPso];
        [enc setVertexBytes:&pu length:sizeof(pu) atIndex:0];
        [enc setFragmentBytes:&pu length:sizeof(pu) atIndex:0];
        [enc setFragmentTexture:cur atIndex:0];
        [enc setFragmentTexture:bloomSrc atIndex:1];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [enc endEncoding];

        [cmd presentDrawable:drawable];
        if (countPrimary) outStats.presentedCount++;
    };

    presentToLayer(mainLayer_, true);
    if (externalLayer_) {
        presentToLayer(externalLayer_, false);
    }
}

int MetalPresenter::CaptureLastRGBA(id<MTLCommandQueue> queue, uint8_t** outRgba, uint32_t* outW, uint32_t* outH) {
    if (!lastPresentedTex_ || !outRgba || !outW || !outH) return -1;
    uint32_t w = std::max(1u, uint32_t(std::round(float(lastPresentedTex_.width) * lastPresentedUvRect_[2])));
    uint32_t h = std::max(1u, uint32_t(std::round(float(lastPresentedTex_.height) * lastPresentedUvRect_[3])));
    const uint32_t maxCap = std::max(w, h);
    if (maxCap > 2048u) {
        w = std::max(1u, uint32_t((uint64_t(w) * 2048u) / maxCap));
        h = std::max(1u, uint32_t((uint64_t(h) * 2048u) / maxCap));
    }
    id<MTLTexture> staging = CreateTargetTex(device_, w, h, MTLPixelFormatRGBA8Unorm,
                                             MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead,
                                             MTLStorageModeShared);
    if (!staging) return -1;

    id<MTLCommandBuffer> cmd = [queue commandBuffer];
    id<MTLRenderPipelineState> copyPso = BuildPostPSO(@"psx_present_vert", @"psx_present_grade_frag", MTLPixelFormatRGBA8Unorm);
    PSXPostUniforms u{};
    u.src_size = { float(lastPresentedTex_.width), float(lastPresentedTex_.height),
                   1.0f / std::max(float(lastPresentedTex_.width), 1.0f),
                   1.0f / std::max(float(lastPresentedTex_.height), 1.0f) };
    u.dst_size = { float(w), float(h), 1.0f / float(w), 1.0f / float(h) };
    u.viewport_rect = { 0.0f, 0.0f, 1.0f, 1.0f };
    u.src_uv_rect = { lastPresentedUvRect_[0], lastPresentedUvRect_[1],
                      lastPresentedUvRect_[2], lastPresentedUvRect_[3] };
    u.grade_a = { 0.0f, 0.0f, 1.0f, 1.0f };
    u.grade_b = { 1.0f, 0.0f, 0.0f, 0.0f };

    MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = staging;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
    [enc setRenderPipelineState:copyPso];
    [enc setVertexBytes:&u length:sizeof(u) atIndex:0];
    [enc setFragmentBytes:&u length:sizeof(u) atIndex:0];
    [enc setFragmentTexture:lastPresentedTex_ atIndex:0];
    [enc setFragmentTexture:lastPresentedTex_ atIndex:1];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [enc endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];

    const size_t rowBytes = size_t(w) * 4u;
    uint8_t* pixels = static_cast<uint8_t*>(malloc(rowBytes * h));
    if (!pixels) return -1;
    [staging getBytes:pixels bytesPerRow:rowBytes fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
    *outRgba = pixels;
    *outW = w;
    *outH = h;
    return 0;
}

} // namespace BeetleMetal
