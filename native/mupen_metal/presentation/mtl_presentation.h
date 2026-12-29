// Copyright 2026 RewindBox
// Licensed under GPL-2.0-or-later.
//
// Native Apple Metal 4 Presentation Engine for MupenMetalCore:
//   - Single-screen N64 presentation with aspect-ratio framing & custom skin viewport
//   - Post-filters (None, Bilinear, CAS, CRT, FXAA, Anime4K) + Color Grading
//   - Genuine Apple MetalFX Spatial Upscaling (MTL4FXSpatialScaler / MTLFXSpatialScaler)
//   - Genuine Apple MetalFX Frame Interpolation (MTL4FXFrameInterpolator / MTLFXFrameInterpolator,
//     iOS 26+, with 1/4-res optical-flow motion vectors & scene-cut guard & 120 Hz pacing)
//   - AirPlay external CAMetalLayer mirror + RGBA screenshot/OCR capture

#ifndef MUPEN_METAL_PRESENTATION_H
#define MUPEN_METAL_PRESENTATION_H

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

#include <atomic>
#include <cstdint>
#include <mutex>

#include "MupenMetalCoreABI.h"
#include "rhi_metal/mtl4_context.h"

namespace MupenMetal {

struct PresentMetrics {
    bool metal4Active = false;
    bool metalfxSpatialActive = false;
    bool fiActive = false;
    uint32_t outputWidth = 0;
    uint32_t outputHeight = 0;
    double presentedFps = 0.0;
    double interpolatedFps = 0.0;
    char fiStatus[64] = {0};
};

class MetalPresenter {
public:
    MetalPresenter(MetalRuntime* runtime, id<MTLLibrary> library, id<MTLBinaryArchive> archive);
    ~MetalPresenter();

    MetalPresenter(const MetalPresenter&) = delete;
    MetalPresenter& operator=(const MetalPresenter&) = delete;

    void SetMainLayer(CAMetalLayer* layer, uint32_t pixelW, uint32_t pixelH, bool isPortrait, uint32_t maxDisplayHz);
    void SetExternalLayer(CAMetalLayer* layer);
    void SetCustomViewportRect(bool enabled, float x, float y, float w, float h);
    void ApplyConfig(const NeoMupenMetalGraphicsConfig& cfg);
    void SetPaused(bool paused);
    void EvictTransientTargets();

    // Presents a completed GLideN64 Metal texture (from MetalDisplayWindow::_swapBuffers).
    // syncValue is the MTLSharedEvent value signaled by GLideN64's command buffer.
    void Present(id<MTLTexture> gliden64Tex, uint32_t srcW, uint32_t srcH,
                 uint64_t syncValue, PresentMetrics& outMetrics);

    // Captures last presented RGBA8888 image for screenshots & RewindTranslation OCR.
    int CaptureLastRGBA(uint8_t** outRgba, uint32_t* outW, uint32_t* outH);

private:
    bool EnsurePipelines();
    void ComputeViewportNorm(uint32_t surfW, uint32_t surfH, uint32_t srcW, uint32_t srcH,
                             const NeoMupenMetalGraphicsConfig& cfg, float outRect[4]) const;
    id<MTLTexture> EnsureSpatialOutput(uint32_t inW, uint32_t inH, uint32_t outW, uint32_t outH);
    bool EnsureFrameInterpResources(uint32_t w, uint32_t h);
    void ReleaseFrameInterpResources();

    MetalRuntime* runtime_ = nullptr;
    id<MTLLibrary> library_ = nil;
    id<MTLBinaryArchive> archive_ = nil;

    mutable std::mutex mutex_;
    CAMetalLayer* mainLayer_ = nil;
    CAMetalLayer* externalLayer_ = nil;
    uint32_t surfaceW_ = 1280;
    uint32_t surfaceH_ = 720;
    bool isPortrait_ = false;
    uint32_t maxDisplayHz_ = 60;
    bool paused_ = false;

    bool customRectEnabled_ = false;
    float customRect_[4] = {0.0f, 0.0f, 1.0f, 1.0f};
    NeoMupenMetalGraphicsConfig cfg_{};

    // Pipelines & samplers
    id<MTLRenderPipelineState> presentPso_ = nil;
    id<MTLRenderPipelineState> presentRgbaPso_ = nil;
    id<MTLComputePipelineState> lumaDownPso_ = nil;
    id<MTLComputePipelineState> opticalFlowPso_ = nil;
    id<MTLSamplerState> linearSamp_ = nil;
    id<MTLSamplerState> nearestSamp_ = nil;

    // Last presented copy for screenshots/OCR (RGBA8Unorm)
    id<MTLTexture> lastFrameTex_ = nil;
    uint32_t lastFrameW_ = 0;
    uint32_t lastFrameH_ = 0;

    // MetalFX Spatial Scaler state
    id spatialScaler_ = nil;
    id<MTLTexture> spatialOutTex_ = nil;
    uint32_t spatialInW_ = 0, spatialInH_ = 0, spatialOutW_ = 0, spatialOutH_ = 0;

    // MetalFX Frame Interpolation (iOS 26+) state
    id frameInterpolator_ = nil;
    id<MTLTexture> fiPrevColor_ = nil;
    id<MTLTexture> fiCurrColor_ = nil;
    id<MTLTexture> fiOutColor_ = nil;
    id<MTLTexture> fiPrevLuma_ = nil;
    id<MTLTexture> fiCurrLuma_ = nil;
    id<MTLTexture> fiMotionVecs_ = nil;
    id<MTLBuffer>  fiSceneDiffBuf_ = nil;
    uint32_t fiW_ = 0, fiH_ = 0;
    bool fiHasPrev_ = false;

    // FPS tracking
    uint64_t presentedCount_ = 0;
    uint64_t interpCount_ = 0;
    double fpsWindowStart_ = 0.0;
    uint64_t fpsWindowPres_ = 0;
    uint64_t fpsWindowInterp_ = 0;
    double cachedPresFps_ = 0.0;
    double cachedInterpFps_ = 0.0;
};

} // namespace MupenMetal

#endif // MUPEN_METAL_PRESENTATION_H
