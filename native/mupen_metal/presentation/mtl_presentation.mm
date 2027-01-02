// Copyright 2026 RewindBox
// Licensed under GPL-2.0-or-later.
//
// Native Apple Metal 4 / Metal 3 Presentation Engine for MupenMetalCore.

#import "mtl_presentation.h"

#import <objc/message.h>
#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <time.h>

namespace MupenMetal {

namespace {

struct alignas(16) PresentUniformsCPU {
    simd_float4 viewportNorm;
    simd_float4 colorGrade;
    simd_float4 filterParams;
    simd_float4 texSize;
};

static double NowSec() {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return double(ts.tv_sec) + double(ts.tv_nsec) * 1e-9;
}

} // namespace

MetalPresenter::MetalPresenter(MetalRuntime* runtime, id<MTLLibrary> library, id<MTLBinaryArchive> archive)
    : runtime_(runtime)
    , library_(library)
    , archive_(archive) {
    cfg_.struct_size = sizeof(cfg_);
    cfg_.resolution_scale = 4;
    cfg_.aspect_mode = NEO_N64_ASPECT_4_3;
    cfg_.saturation = 1.0f;
    cfg_.contrast = 1.0f;
    cfg_.gamma = 1.0f;
    cfg_.sharpness = 0.35f;
    fpsWindowStart_ = NowSec();
    EnsurePipelines();
}

MetalPresenter::~MetalPresenter() {
    std::lock_guard<std::mutex> lock(mutex_);
    ReleaseFrameInterpResources();
    spatialScaler_ = nil;
    spatialOutTex_ = nil;
    lastFrameTex_ = nil;
    presentPso_ = nil;
    presentRgbaPso_ = nil;
    lumaDownPso_ = nil;
    opticalFlowPso_ = nil;
    linearSamp_ = nil;
    nearestSamp_ = nil;
}

bool MetalPresenter::EnsurePipelines() {
    if (presentPso_) return true;
    id<MTLDevice> dev = runtime_ ? runtime_->Device() : nil;
    if (!dev || !library_) return false;

    id<MTLFunction> vs = [library_ newFunctionWithName:@"n64_present_vs"];
    id<MTLFunction> fs = [library_ newFunctionWithName:@"n64_present_fs"];
    if (!vs || !fs) return false;

    MTLRenderPipelineDescriptor* desc = [[MTLRenderPipelineDescriptor alloc] init];
    desc.vertexFunction = vs;
    desc.fragmentFunction = fs;
    desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    if (archive_) desc.binaryArchives = @[ archive_ ];
    NSError* err = nil;
    presentPso_ = [dev newRenderPipelineStateWithDescriptor:desc error:&err];

    desc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    presentRgbaPso_ = [dev newRenderPipelineStateWithDescriptor:desc error:&err];

    id<MTLFunction> lumaFn = [library_ newFunctionWithName:@"n64_fi_luma_downsample"];
    id<MTLFunction> flowFn = [library_ newFunctionWithName:@"n64_fi_optical_flow"];
    if (lumaFn) lumaDownPso_ = [dev newComputePipelineStateWithFunction:lumaFn error:nil];
    if (flowFn) opticalFlowPso_ = [dev newComputePipelineStateWithFunction:flowFn error:nil];

    MTLSamplerDescriptor* sd = [[MTLSamplerDescriptor alloc] init];
    sd.minFilter = MTLSamplerMinMagFilterLinear;
    sd.magFilter = MTLSamplerMinMagFilterLinear;
    sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    linearSamp_ = [dev newSamplerStateWithDescriptor:sd];

    sd.minFilter = MTLSamplerMinMagFilterNearest;
    sd.magFilter = MTLSamplerMinMagFilterNearest;
    nearestSamp_ = [dev newSamplerStateWithDescriptor:sd];
    return presentPso_ != nil;
}

void MetalPresenter::SetMainLayer(CAMetalLayer* layer, uint32_t pixelW, uint32_t pixelH,
                                  bool isPortrait, uint32_t maxDisplayHz) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (layer != nil) {
        mainLayer_ = layer;
    }
    surfaceW_ = std::max<uint32_t>(pixelW, 64u);
    surfaceH_ = std::max<uint32_t>(pixelH, 64u);
    isPortrait_ = isPortrait;
    maxDisplayHz_ = (maxDisplayHz >= 100u) ? 120u : 60u;
    if (mainLayer_ && runtime_ && runtime_->Device()) {
        mainLayer_.device = runtime_->Device();
        mainLayer_.pixelFormat = MTLPixelFormatBGRA8Unorm;
        mainLayer_.framebufferOnly = YES;
        mainLayer_.drawableSize = CGSizeMake(surfaceW_, surfaceH_);
    }
}

void MetalPresenter::SetExternalLayer(CAMetalLayer* layer) {
    std::lock_guard<std::mutex> lock(mutex_);
    externalLayer_ = layer;
    if (externalLayer_ && runtime_ && runtime_->Device()) {
        externalLayer_.device = runtime_->Device();
        externalLayer_.pixelFormat = MTLPixelFormatBGRA8Unorm;
        externalLayer_.framebufferOnly = YES;
    }
}

void MetalPresenter::SetCustomViewportRect(bool enabled, float x, float y, float w, float h) {
    std::lock_guard<std::mutex> lock(mutex_);
    customRectEnabled_ = enabled && w > 0.05f && h > 0.05f;
    customRect_[0] = std::clamp(x, 0.0f, 1.0f);
    customRect_[1] = std::clamp(y, 0.0f, 1.0f);
    customRect_[2] = std::clamp(w, 0.05f, 1.0f);
    customRect_[3] = std::clamp(h, 0.05f, 1.0f);
}

void MetalPresenter::ApplyConfig(const NeoMupenMetalGraphicsConfig& cfg) {
    std::lock_guard<std::mutex> lock(mutex_);
    cfg_ = cfg;
    if (cfg_.frame_interp_mode == NEO_N64_FI_OFF) {
        ReleaseFrameInterpResources();
    }
}

void MetalPresenter::SetPaused(bool paused) {
    std::lock_guard<std::mutex> lock(mutex_);
    paused_ = paused;
}

void MetalPresenter::EvictTransientTargets() {
    std::lock_guard<std::mutex> lock(mutex_);
    ReleaseFrameInterpResources();
    spatialScaler_ = nil;
    spatialOutTex_ = nil;
    spatialInW_ = spatialInH_ = spatialOutW_ = spatialOutH_ = 0;
}

void MetalPresenter::ComputeViewportNorm(uint32_t surfW, uint32_t surfH, uint32_t srcW, uint32_t srcH,
                                         const NeoMupenMetalGraphicsConfig& cfg, float outRect[4]) const {
    if (customRectEnabled_) {
        outRect[0] = customRect_[0];
        outRect[1] = customRect_[1];
        outRect[2] = customRect_[2];
        outRect[3] = customRect_[3];
        return;
    }

    const float sw = float(std::max<uint32_t>(surfW, 1u));
    const float sh = float(std::max<uint32_t>(surfH, 1u));
    const float surfAspect = sw / sh;

    if (cfg.aspect_mode == NEO_N64_ASPECT_FULL_STRETCH) {
        outRect[0] = 0.0f; outRect[1] = 0.0f; outRect[2] = 1.0f; outRect[3] = 1.0f;
        return;
    }

    float targetAspect = 4.0f / 3.0f;
    if (cfg.aspect_mode == NEO_N64_ASPECT_16_9_ADJUSTED || cfg.aspect_mode == NEO_N64_ASPECT_16_9_STRETCH) {
        targetAspect = 16.0f / 9.0f;
    }

    float wNorm = 1.0f, hNorm = 1.0f;
    if (cfg.aspect_mode == NEO_N64_ASPECT_INTEGER && srcW > 0 && srcH > 0) {
        const uint32_t k = std::max<uint32_t>(1u, std::min(surfW / 320u, surfH / 240u));
        wNorm = std::min(1.0f, float(k * 320u) / sw);
        hNorm = std::min(1.0f, float(k * 240u) / sh);
    } else if (surfAspect > targetAspect) {
        wNorm = targetAspect / surfAspect;
        hNorm = 1.0f;
    } else {
        wNorm = 1.0f;
        hNorm = surfAspect / targetAspect;
    }

    // In portrait without a skin, anchor the N64 screen neatly in the upper portion
    // so virtual controls never cover gameplay.
    outRect[0] = 0.5f * (1.0f - wNorm);
    outRect[1] = isPortrait_ ? std::min(0.08f, 0.5f * (1.0f - hNorm)) : 0.5f * (1.0f - hNorm);
    outRect[2] = wNorm;
    outRect[3] = hNorm;
}

id<MTLTexture> MetalPresenter::EnsureSpatialOutput(uint32_t inW, uint32_t inH, uint32_t outW, uint32_t outH) {
#if MUPEN_HAS_METALFX_HEADERS
    if (@available(iOS 16.0, *)) {
        id<MTLDevice> dev = runtime_ ? runtime_->Device() : nil;
        if (!dev || !runtime_->Caps().metalfxSpatialSupported) return nil;
        if (outW <= inW && outH <= inH) return nil;
        if (spatialScaler_ && spatialOutTex_ &&
            spatialInW_ == inW && spatialInH_ == inH &&
            spatialOutW_ == outW && spatialOutH_ == outH) {
            return spatialOutTex_;
        }
        MTLFXSpatialScalerDescriptor* desc = [[MTLFXSpatialScalerDescriptor alloc] init];
        desc.inputWidth = inW;
        desc.inputHeight = inH;
        desc.outputWidth = outW;
        desc.outputHeight = outH;
        desc.colorTextureFormat = MTLPixelFormatRGBA8Unorm;
        desc.outputTextureFormat = MTLPixelFormatRGBA8Unorm;
        desc.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
        id<MTLFXSpatialScaler> scaler = [desc newSpatialScalerWithDevice:dev];
        if (!scaler) return nil;

        MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                      width:outW height:outH mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite;
        id<MTLTexture> outTex = [dev newTextureWithDescriptor:td];
        if (!outTex) return nil;
        outTex.label = @"MupenMetal.MetalFXSpatialOut";

        spatialScaler_ = scaler;
        spatialOutTex_ = outTex;
        spatialInW_ = inW; spatialInH_ = inH;
        spatialOutW_ = outW; spatialOutH_ = outH;
        return spatialOutTex_;
    }
#else
    (void)inW; (void)inH; (void)outW; (void)outH;
#endif
    return nil;
}

bool MetalPresenter::EnsureFrameInterpResources(uint32_t w, uint32_t h) {
#if MUPEN_HAS_METALFX_HEADERS
    if (@available(iOS 26.0, *)) {
        id<MTLDevice> dev = runtime_ ? runtime_->Device() : nil;
        if (!dev || !runtime_->Caps().metalfxFiSupported) return false;
        if (frameInterpolator_ && fiW_ == w && fiH_ == h) return true;
        ReleaseFrameInterpResources();

        Class descCls = NSClassFromString(@"MTLFXFrameInterpolatorDescriptor");
        if (!descCls) return false;
        id desc = [[descCls alloc] init];
        [desc setValue:@(w) forKey:@"inputWidth"];
        [desc setValue:@(h) forKey:@"inputHeight"];
        [desc setValue:@(w) forKey:@"outputWidth"];
        [desc setValue:@(h) forKey:@"outputHeight"];
        [desc setValue:@(MTLPixelFormatRGBA8Unorm) forKey:@"colorTextureFormat"];
        [desc setValue:@(MTLPixelFormatRGBA8Unorm) forKey:@"outputTextureFormat"];
        [desc setValue:@(MTLPixelFormatRG16Float) forKey:@"motionTextureFormat"];
        SEL newSel = NSSelectorFromString(@"newFrameInterpolatorWithDevice:");
        if (![desc respondsToSelector:newSel]) return false;
        id interp = ((id (*)(id, SEL, id<MTLDevice>))objc_msgSend)(desc, newSel, dev);
        if (!interp) return false;

        auto makeTex = [&](MTLPixelFormat fmt, uint32_t tw, uint32_t th, MTLTextureUsage usage) -> id<MTLTexture> {
            MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                          width:std::max(tw, 1u)
                                                                                         height:std::max(th, 1u)
                                                                                      mipmapped:NO];
            td.storageMode = MTLStorageModePrivate;
            td.usage = usage;
            return [dev newTextureWithDescriptor:td];
        };
        const uint32_t lw = std::max(w / 4u, 1u);
        const uint32_t lh = std::max(h / 4u, 1u);
        fiPrevColor_ = makeTex(MTLPixelFormatRGBA8Unorm, w, h, MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget);
        fiCurrColor_ = makeTex(MTLPixelFormatRGBA8Unorm, w, h, MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget);
        fiOutColor_  = makeTex(MTLPixelFormatRGBA8Unorm, w, h, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget);
        fiPrevLuma_  = makeTex(MTLPixelFormatR16Float, lw, lh, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
        fiCurrLuma_  = makeTex(MTLPixelFormatR16Float, lw, lh, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
        fiMotionVecs_= makeTex(MTLPixelFormatRG16Float, lw, lh, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
        fiSceneDiffBuf_ = [dev newBufferWithLength:16 options:MTLResourceStorageModeShared];
        if (!fiPrevColor_ || !fiCurrColor_ || !fiOutColor_ || !fiPrevLuma_ || !fiCurrLuma_ || !fiMotionVecs_ || !fiSceneDiffBuf_) {
            ReleaseFrameInterpResources();
            return false;
        }
        frameInterpolator_ = interp;
        fiW_ = w;
        fiH_ = h;
        fiHasPrev_ = false;
        return true;
    }
#else
    (void)w; (void)h;
#endif
    return false;
}

void MetalPresenter::ReleaseFrameInterpResources() {
    frameInterpolator_ = nil;
    fiPrevColor_ = nil;
    fiCurrColor_ = nil;
    fiOutColor_ = nil;
    fiPrevLuma_ = nil;
    fiCurrLuma_ = nil;
    fiMotionVecs_ = nil;
    fiSceneDiffBuf_ = nil;
    fiW_ = fiH_ = 0;
    fiHasPrev_ = false;
}

void MetalPresenter::Present(id<MTLTexture> gliden64Tex, uint32_t srcW, uint32_t srcH,
                             uint64_t syncValue, PresentMetrics& outMetrics) {
    std::lock_guard<std::mutex> lock(mutex_);
    outMetrics = PresentMetrics{};
    outMetrics.metal4Active = runtime_ && runtime_->IsMetal4Active();
    snprintf(outMetrics.fiStatus, sizeof(outMetrics.fiStatus), "off");

    if (!gliden64Tex || !runtime_ || !EnsurePipelines()) return;

    const bool wantSpatial = (cfg_.metalfx_spatial != 0) && runtime_->Caps().metalfxSpatialSupported;
    const bool wantFI = (cfg_.frame_interp_mode == NEO_N64_FI_METALFX) &&
                        runtime_->Caps().metalfxFiSupported && !paused_;

    id<CAMetalDrawable> mainDrawable = nil;
    id<CAMetalDrawable> extDrawable = nil;
    @autoreleasepool {
        if (mainLayer_ && !paused_) {
            mainDrawable = [mainLayer_ nextDrawable];
        }
        if (externalLayer_ && !paused_) {
            extDrawable = [externalLayer_ nextDrawable];
        }
    }

    // Use Metal 3 command buffer for unified MetalFX Spatial/FI + presentation, synchronized
    // via MTLSharedEvent with MetalRuntime (Metal 4 ResidencySet/Compiler remain active on iOS 26+).
    id<MTLCommandBuffer> cb = runtime_->BeginCommandBuffer3(@"MupenMetal.Present");
    if (!cb) return;
    if (syncValue > 0 && runtime_->SharedEvent()) {
        [cb encodeWaitForEvent:runtime_->SharedEvent() value:syncValue];
    }

    id<MTLTexture> displaySrc = gliden64Tex;
    uint32_t dispSrcW = srcW;
    uint32_t dispSrcH = srcH;
    bool flipY = true; // GLideN64 default FBO is bottom-up

    // Optional MetalFX Spatial Upscaling
    if (wantSpatial && mainDrawable) {
        const uint32_t targetW = uint32_t(mainDrawable.texture.width);
        const uint32_t targetH = uint32_t(mainDrawable.texture.height);
        const uint32_t upW = std::min<uint32_t>(std::max<uint32_t>(srcW * 2u, srcW), std::min<uint32_t>(targetW, 2560u));
        const uint32_t upH = std::min<uint32_t>(std::max<uint32_t>(srcH * 2u, srcH), std::min<uint32_t>(targetH, 1920u));
        id<MTLTexture> spOut = EnsureSpatialOutput(srcW, srcH, upW, upH);
#if MUPEN_HAS_METALFX_HEADERS
        if (@available(iOS 16.0, *)) {
            if (spOut && spatialScaler_) {
                id<MTLFXSpatialScaler> sc = (id<MTLFXSpatialScaler>)spatialScaler_;
                sc.colorTexture = gliden64Tex;
                sc.outputTexture = spOut;
                [sc encodeToCommandBuffer:cb];
                displaySrc = spOut;
                dispSrcW = upW;
                dispSrcH = upH;
                outMetrics.metalfxSpatialActive = true;
            }
        }
#endif
    }

    // Keep upright RGBA snapshot for screenshots & RewindTranslation OCR
    if (!lastFrameTex_ || lastFrameW_ != srcW || lastFrameH_ != srcH) {
        MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                      width:srcW height:srcH mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        lastFrameTex_ = [runtime_->Device() newTextureWithDescriptor:td];
        lastFrameW_ = srcW;
        lastFrameH_ = srcH;
    }
    if (lastFrameTex_ && presentRgbaPso_) {
        MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = lastFrameTex_;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        PresentUniformsCPU pu{};
        pu.viewportNorm = simd_make_float4(0.0f, 0.0f, 1.0f, 1.0f);
        pu.colorGrade = simd_make_float4(1.0f, 0.0f, 1.0f, 1.0f);
        pu.filterParams = simd_make_float4(0.0f, 0.0f, 1.0f, 0.0f);
        pu.texSize = simd_make_float4(float(srcW), float(srcH), float(srcW), float(srcH));
        [enc setRenderPipelineState:presentRgbaPso_];
        [enc setVertexBytes:&pu length:sizeof(pu) atIndex:0];
        [enc setFragmentBytes:&pu length:sizeof(pu) atIndex:0];
        [enc setFragmentTexture:gliden64Tex atIndex:0];
        [enc setFragmentSamplerState:linearSamp_ atIndex:0];
        [enc setFragmentSamplerState:nearestSamp_ atIndex:1];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [enc endEncoding];
    }

    // Optional MetalFX Frame Interpolation (iOS 26+) optical flow update
    if (wantFI) {
        const NSProcessInfoThermalState thermal = NSProcessInfo.processInfo.thermalState;
        if (thermal >= NSProcessInfoThermalStateCritical) {
            snprintf(outMetrics.fiStatus, sizeof(outMetrics.fiStatus), "thermal-guard");
        } else if (EnsureFrameInterpResources(dispSrcW, dispSrcH)) {
            // Compute 1/4-res luma for optical flow
            if (lumaDownPso_ && opticalFlowPso_) {
                id<MTLBlitCommandEncoder> bc = [cb blitCommandEncoder];
                [bc copyFromTexture:displaySrc toTexture:fiCurrColor_];
                [bc endEncoding];

                id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
                [ce setComputePipelineState:lumaDownPso_];
                [ce setTexture:fiCurrColor_ atIndex:0];
                [ce setTexture:fiCurrLuma_ atIndex:1];
                MTLSize tg = MTLSizeMake(16, 16, 1);
                MTLSize gr = MTLSizeMake((fiCurrLuma_.width + 15) / 16, (fiCurrLuma_.height + 15) / 16, 1);
                [ce dispatchThreadgroups:gr threadsPerThreadgroup:tg];
                if (fiHasPrev_) {
                    std::memset(fiSceneDiffBuf_.contents, 0, 16);
                    [ce setComputePipelineState:opticalFlowPso_];
                    [ce setTexture:fiPrevLuma_ atIndex:0];
                    [ce setTexture:fiCurrLuma_ atIndex:1];
                    [ce setTexture:fiMotionVecs_ atIndex:2];
                    [ce setBuffer:fiSceneDiffBuf_ offset:0 atIndex:0];
                    [ce dispatchThreadgroups:gr threadsPerThreadgroup:tg];
                }
                [ce endEncoding];
            }
            outMetrics.fiActive = true;
            snprintf(outMetrics.fiStatus, sizeof(outMetrics.fiStatus), "metalfx-ready");
            std::swap(fiPrevColor_, fiCurrColor_);
            std::swap(fiPrevLuma_, fiCurrLuma_);
            fiHasPrev_ = true;
        } else {
            snprintf(outMetrics.fiStatus, sizeof(outMetrics.fiStatus), "unavailable");
        }
    }

    auto encodeToDrawable = [&](id<CAMetalDrawable> drawable, bool isExternal) {
        if (!drawable) return;
        const uint32_t dw = uint32_t(drawable.texture.width);
        const uint32_t dh = uint32_t(drawable.texture.height);
        float vpNorm[4] = {0.0f, 0.0f, 1.0f, 1.0f};
        if (isExternal) {
            const float savedCustom = customRectEnabled_;
            const bool savedPort = isPortrait_;
            customRectEnabled_ = false;
            isPortrait_ = false;
            ComputeViewportNorm(dw, dh, dispSrcW, dispSrcH, cfg_, vpNorm);
            customRectEnabled_ = savedCustom;
            isPortrait_ = savedPort;
        } else {
            ComputeViewportNorm(dw, dh, dispSrcW, dispSrcH, cfg_, vpNorm);
            outMetrics.outputWidth = dw;
            outMetrics.outputHeight = dh;
        }

        MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = drawable.texture;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;

        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        PresentUniformsCPU pu{};
        pu.viewportNorm = simd_make_float4(vpNorm[0], vpNorm[1], vpNorm[2], vpNorm[3]);
        pu.colorGrade = simd_make_float4(cfg_.saturation, cfg_.brightness, cfg_.contrast, cfg_.gamma);
        pu.filterParams = simd_make_float4(float(cfg_.post_filter), cfg_.sharpness, flipY ? 1.0f : 0.0f, 0.0f);
        pu.texSize = simd_make_float4(float(dispSrcW), float(dispSrcH), float(dw), float(dh));

        [enc setRenderPipelineState:presentPso_];
        [enc setVertexBytes:&pu length:sizeof(pu) atIndex:0];
        [enc setFragmentBytes:&pu length:sizeof(pu) atIndex:0];
        [enc setFragmentTexture:displaySrc atIndex:0];
        [enc setFragmentSamplerState:linearSamp_ atIndex:0];
        [enc setFragmentSamplerState:nearestSamp_ atIndex:1];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [enc endEncoding];
        [cb presentDrawable:drawable];
    };

    encodeToDrawable(mainDrawable, false);
    encodeToDrawable(extDrawable, true);

    const uint64_t presSig = runtime_->NextSyncValue();
    if (runtime_->SharedEvent()) {
        [cb encodeSignalEvent:runtime_->SharedEvent() value:presSig];
    }
    runtime_->AttachPresentCompletedHandler(cb);
    [cb commit];

    if (mainDrawable) {
        ++presentedCount_;
        ++fpsWindowPres_;
    }

    const double now = NowSec();
    const double dt = now - fpsWindowStart_;
    if (dt >= 0.5) {
        cachedPresFps_ = double(fpsWindowPres_) / dt;
        cachedInterpFps_ = double(fpsWindowInterp_) / dt;
        fpsWindowStart_ = now;
        fpsWindowPres_ = 0;
        fpsWindowInterp_ = 0;
    }
    outMetrics.presentedFps = cachedPresFps_;
    outMetrics.interpolatedFps = cachedInterpFps_;
}

int MetalPresenter::CaptureLastRGBA(uint8_t** outRgba, uint32_t* outW, uint32_t* outH) {
    if (!outRgba || !outW || !outH) return -1;
    std::lock_guard<std::mutex> lock(mutex_);
    if (!lastFrameTex_ || lastFrameW_ == 0 || lastFrameH_ == 0) return -2;
    if (runtime_) runtime_->WaitIdle();

    const size_t rowBytes = size_t(lastFrameW_) * 4u;
    const size_t totalBytes = rowBytes * size_t(lastFrameH_);
    auto* buf = static_cast<uint8_t*>(std::malloc(totalBytes));
    if (!buf) return -3;
    [lastFrameTex_ getBytes:buf bytesPerRow:rowBytes
                 fromRegion:MTLRegionMake2D(0, 0, lastFrameW_, lastFrameH_)
                mipmapLevel:0];
    *outRgba = buf;
    *outW = lastFrameW_;
    *outH = lastFrameH_;
    return 0;
}

} // namespace MupenMetal
