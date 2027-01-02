// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

#include "rbx_metal_internal.h"
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <dlfcn.h>

namespace {

void ApplyLayerColorSpaceOnMain(CAMetalLayer *targetLayer, bool passthrough) {
#if TARGET_OS_IOS || TARGET_OS_OSX
    if (!targetLayer) return;
    if (passthrough) {
        targetLayer.colorspace = nil;
        return;
    }
    using CreateWithNameFn = CGColorSpaceRef (*)(CFStringRef);
    using ReleaseFn = void (*)(CGColorSpaceRef);
    static CreateWithNameFn sCreate = nullptr;
    static ReleaseFn sRelease = nullptr;
    static CFStringRef sSrgbName = nullptr;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY | RTLD_LOCAL);
        if (!handle) {
            handle = RTLD_DEFAULT;
        }
        sCreate = reinterpret_cast<CreateWithNameFn>(dlsym(handle, "CGColorSpaceCreateWithName"));
        sRelease = reinterpret_cast<ReleaseFn>(dlsym(handle, "CGColorSpaceRelease"));
        CFStringRef *sym = reinterpret_cast<CFStringRef *>(dlsym(handle, "kCGColorSpaceSRGB"));
        if (sym) {
            sSrgbName = *sym;
        }
    });
    if (sCreate && sSrgbName) {
        CGColorSpaceRef cs = sCreate(sSrgbName);
        if (cs) {
            targetLayer.colorspace = cs;
            if (sRelease) {
                sRelease(cs);
            }
        }
    }
#else
    (void)targetLayer;
    (void)passthrough;
#endif
}

} // namespace

namespace rbx_metal {

void ReleaseMetalFxStateLocked(DeviceContext *ctx) {
    if (!ctx) return;
    if (ctx->metalFxScaler) {
        @try {
            id scaler = ctx->metalFxScaler;
            ((void (*)(id, SEL, id<MTLTexture>))objc_msgSend)(scaler, NSSelectorFromString(@"setColorTexture:"), nil);
            ((void (*)(id, SEL, id<MTLTexture>))objc_msgSend)(scaler, NSSelectorFromString(@"setOutputTexture:"), nil);
        } @catch (NSException *) {
        }
        DeferObjectRetirementLocked(ctx, ctx->metalFxScaler);
    }
    if (ctx->metalFxOutTex) {
        uint64_t fxBytes = static_cast<uint64_t>(ctx->metalFxOutW) * static_cast<uint64_t>(ctx->metalFxOutH) * 4ull;
        UntrackResidencyResourceLocked(ctx, ctx->metalFxOutTex, fxBytes);
        DeferObjectRetirementLocked(ctx, ctx->metalFxOutTex);
    }
    ctx->metalFxScaler = nil;
    ctx->metalFxOutTex = nil;
    ctx->metalFxInW = 0u;
    ctx->metalFxInH = 0u;
    ctx->metalFxOutW = 0u;
    ctx->metalFxOutH = 0u;
    ctx->metalFxInFmt = MTLPixelFormatInvalid;
    ctx->metalFxOutFmt = MTLPixelFormatInvalid;
}

id<MTLRenderPipelineState> GetOrCreatePresentPipelineLocked(DeviceContext *ctx, MTLPixelFormat colorFmt) {
    if (!ctx || colorFmt == MTLPixelFormatInvalid) {
        return nil;
    }
    uint32_t key = static_cast<uint32_t>(colorFmt);
    auto it = ctx->presentPipelines.find(key);
    if (it != ctx->presentPipelines.end() && it->second) {
        return it->second;
    }
    id<MTLFunction> fragFn = ctx->presentFragFn ? ctx->presentFragFn : ctx->blitFragFn;
    if (!ctx->blitVertFn || !fragFn) {
        return nil;
    }
    MTLRenderPipelineDescriptor *rp = [[MTLRenderPipelineDescriptor alloc] init];
    rp.vertexFunction = ctx->blitVertFn;
    rp.fragmentFunction = fragFn;
    rp.colorAttachments[0].pixelFormat = colorFmt;
    rp.colorAttachments[0].blendingEnabled = NO;
    NSError *err = nil;
    id<MTLRenderPipelineState> pso = nil;
    @try {
        pso = [ctx->device newRenderPipelineStateWithDescriptor:rp error:&err];
    } @catch (NSException *) {
        pso = nil;
    }
    if (pso) {
        ctx->presentPipelines.emplace(key, pso);
    }
    return pso;
}

id<MTLRenderPipelineState> GetOrCreateBlitPipelineExLocked(
    DeviceContext *ctx,
    uint32_t kind,
    MTLPixelFormat colorOrDepthFmt,
    MTLPixelFormat stencilFmt,
    uint32_t sampleCount) {
    if (!ctx || colorOrDepthFmt == MTLPixelFormatInvalid || !ctx->blitVertFn) {
        return nil;
    }
    uint32_t effSamples = std::max(1u, sampleCount);
    uint64_t key = (static_cast<uint64_t>(kind) << 40) |
                   (static_cast<uint64_t>(effSamples) << 32) |
                   (static_cast<uint64_t>(colorOrDepthFmt) << 16) |
                   static_cast<uint64_t>(stencilFmt);
    auto it = ctx->blitPipelines.find(key);
    if (it != ctx->blitPipelines.end() && it->second) {
        return it->second;
    }
    id<MTLFunction> fragFn = nil;
    switch (kind) {
        case 0u: fragFn = ctx->blitFragFn; break;
        case 1u: fragFn = ctx->blitMsFragFn; break;
        case 2u: fragFn = ctx->blitDepthFragFn; break;
        case 3u: fragFn = ctx->blitDepthMsFragFn; break;
        case 4u: fragFn = ctx->blitUintFragFn; break;
        case 5u: fragFn = ctx->blitSintFragFn; break;
        default: fragFn = ctx->blitFragFn; break;
    }
    if (!fragFn) {
        return nil;
    }
    MTLRenderPipelineDescriptor *rp = [[MTLRenderPipelineDescriptor alloc] init];
    rp.vertexFunction = ctx->blitVertFn;
    rp.fragmentFunction = fragFn;
    rp.rasterSampleCount = effSamples;
    if (kind == 2u || kind == 3u) {
        rp.colorAttachments[0].pixelFormat = MTLPixelFormatInvalid;
        rp.depthAttachmentPixelFormat = colorOrDepthFmt;
        rp.stencilAttachmentPixelFormat = stencilFmt;
    } else {
        rp.colorAttachments[0].pixelFormat = colorOrDepthFmt;
        rp.colorAttachments[0].blendingEnabled = NO;
    }
    NSError *err = nil;
    id<MTLRenderPipelineState> pso = nil;
    @try {
        pso = [ctx->device newRenderPipelineStateWithDescriptor:rp error:&err];
    } @catch (NSException *) {
        pso = nil;
    }
    if (pso) {
        ctx->blitPipelines.emplace(key, pso);
    }
    return pso;
}

id<MTLRenderPipelineState> GetOrCreateBlitPipelineLocked(DeviceContext *ctx, MTLPixelFormat colorFmt) {
    return GetOrCreateBlitPipelineExLocked(ctx, 0u, colorFmt, MTLPixelFormatInvalid, 1u);
}

} // namespace rbx_metal

namespace {

bool IsMetalFxInputFormatSupported(MTLPixelFormat fmt) {
    return fmt == MTLPixelFormatBGRA8Unorm ||
           fmt == MTLPixelFormatBGRA8Unorm_sRGB ||
           fmt == MTLPixelFormatRGBA8Unorm ||
           fmt == MTLPixelFormatRGBA8Unorm_sRGB ||
           fmt == MTLPixelFormatRGBA16Float ||
           fmt == MTLPixelFormatRGB10A2Unorm ||
           fmt == MTLPixelFormatRG11B10Float;
}

void EncodeMetalFxSpatialIfEligibleLocked(
    rbx_metal::DeviceContext *ctx,
    id cmdObj,
    bool isMetal4Cmd,
    id<MTLTexture> __strong &srcTex,
    NSUInteger dstW,
    NSUInteger dstH,
    float (&srcRect)[4],
    const float dstRect[4]) {
    if (!ctx || !cmdObj || !srcTex || !ctx->supportsMetalFxSpatial || ctx->presentUpscalerMode == 0u) return;
    if (isMetal4Cmd && !ctx->hasMetal4Compiler) return;
    if (srcTex == ctx->dummyTexture || [srcTex textureType] != MTLTextureType2D) return;
    if (([srcTex usage] & MTLTextureUsageShaderRead) == 0) return;

    MTLPixelFormat inFmt = [srcTex pixelFormat];
    if (!IsMetalFxInputFormatSupported(inFmt)) return;

    if (srcRect[0] <= -0.001f || srcRect[0] > 0.001f || srcRect[1] <= -0.001f || srcRect[1] > 0.001f || srcRect[2] <= 0.05f || srcRect[3] <= 0.05f) return;
    uint32_t texW = static_cast<uint32_t>([srcTex width]);
    uint32_t texH = static_cast<uint32_t>([srcTex height]);
    uint32_t inW = static_cast<uint32_t>(std::lround(static_cast<double>(texW) * srcRect[2]));
    uint32_t inH = static_cast<uint32_t>(std::lround(static_cast<double>(texH) * srcRect[3]));
    inW = std::clamp(inW, 1u, texW);
    inH = std::clamp(inH, 1u, texH);

    uint32_t targetW = static_cast<uint32_t>(std::max<double>(1.0, std::lround(static_cast<double>(dstW) * (dstRect[2] - dstRect[0]))));
    uint32_t targetH = static_cast<uint32_t>(std::max<double>(1.0, std::lround(static_cast<double>(dstH) * (dstRect[3] - dstRect[1]))));
    if (inW < 16u || inH < 16u || targetW <= inW || targetH <= inH || targetW > inW * 4u || targetH > inH * 4u) {
        return;
    }

    MTLPixelFormat outFmt = MTLPixelFormatBGRA8Unorm;
    if (!ctx->metalFxScaler ||
        !ctx->metalFxOutTex ||
        ctx->metalFxInW != texW ||
        ctx->metalFxInH != texH ||
        ctx->metalFxOutW != targetW ||
        ctx->metalFxOutH != targetH ||
        ctx->metalFxInFmt != inFmt ||
        ctx->metalFxOutFmt != outFmt) {
        rbx_metal::ReleaseMetalFxStateLocked(ctx);

        Class descCls = NSClassFromString(@"MTLFXSpatialScalerDescriptor");
        if (!descCls) return;
        id descObj = [[descCls alloc] init];
        if (!descObj) return;

        @try {
            ((void (*)(id, SEL, MTLPixelFormat))objc_msgSend)(descObj, NSSelectorFromString(@"setColorTextureFormat:"), inFmt);
            ((void (*)(id, SEL, MTLPixelFormat))objc_msgSend)(descObj, NSSelectorFromString(@"setOutputTextureFormat:"), outFmt);
            ((void (*)(id, SEL, NSUInteger))objc_msgSend)(descObj, NSSelectorFromString(@"setInputWidth:"), texW);
            ((void (*)(id, SEL, NSUInteger))objc_msgSend)(descObj, NSSelectorFromString(@"setInputHeight:"), texH);
            ((void (*)(id, SEL, NSUInteger))objc_msgSend)(descObj, NSSelectorFromString(@"setOutputWidth:"), targetW);
            ((void (*)(id, SEL, NSUInteger))objc_msgSend)(descObj, NSSelectorFromString(@"setOutputHeight:"), targetH);
            NSUInteger colorMode = (inFmt == MTLPixelFormatRGBA16Float || inFmt == MTLPixelFormatRG11B10Float) ? 1u : 0u;
            ((void (*)(id, SEL, NSUInteger))objc_msgSend)(descObj, NSSelectorFromString(@"setColorProcessingMode:"), colorMode);
            // newSpatialScalerWithDevice:* returns a +1 retained object (new* family);
            // transfer ownership via CFBridgingRelease so ARC does not add an extra +1 retain.
            void *rawScaler = nullptr;
            if (isMetal4Cmd) {
#if RBX_HAS_METAL4_SDK
                if (@available(iOS 26.0, macOS 26.0, *)) {
                    if (!ctx->metalFxCompiler4) {
                        MTL4CompilerDescriptor *cdesc = [[MTL4CompilerDescriptor alloc] init];
                        cdesc.label = @"RewindBoxMetalFx4Compiler";
                        NSError *cErr = nil;
                        ctx->metalFxCompiler4 = [ctx->device newCompilerWithDescriptor:cdesc error:&cErr];
                    }
                    if (ctx->metalFxCompiler4) {
                        SEL sel4 = NSSelectorFromString(@"newSpatialScalerWithDevice:compiler:");
                        if ([descObj respondsToSelector:sel4]) {
                            rawScaler = ((void *(*)(id, SEL, id<MTLDevice>, id))objc_msgSend)(
                                descObj, sel4, ctx->device, ctx->metalFxCompiler4);
                        }
                    }
                }
#endif
            } else {
                rawScaler = ((void *(*)(id, SEL, id<MTLDevice>))objc_msgSend)(
                    descObj, NSSelectorFromString(@"newSpatialScalerWithDevice:"), ctx->device);
            }
            id scaler = rawScaler ? CFBridgingRelease(static_cast<CFTypeRef>(rawScaler)) : nil;
            if (!scaler) return;

            MTLTextureDescriptor *outDesc =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:outFmt
                                                                   width:targetW
                                                                  height:targetH
                                                               mipmapped:NO];
            MTLTextureUsage outUsage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            SEL outUsageSel = NSSelectorFromString(@"outputTextureUsage");
            if ([scaler respondsToSelector:outUsageSel]) {
                outUsage |= ((MTLTextureUsage (*)(id, SEL))objc_msgSend)(scaler, outUsageSel);
            }
            outDesc.usage = outUsage;
            outDesc.storageMode = MTLStorageModePrivate;
            id<MTLTexture> outTex = [ctx->device newTextureWithDescriptor:outDesc];
            if (!outTex) return;
            rbx_metal::TrackResidencyResourceLocked(ctx, outTex);

            ctx->metalFxScaler = scaler;
            ctx->metalFxOutTex = outTex;
            ctx->metalFxInW = texW;
            ctx->metalFxInH = texH;
            ctx->metalFxOutW = targetW;
            ctx->metalFxOutH = targetH;
            ctx->metalFxInFmt = inFmt;
            ctx->metalFxOutFmt = outFmt;
        } @catch (NSException *) {
            rbx_metal::ReleaseMetalFxStateLocked(ctx);
            return;
        }
    }

    if (!ctx->metalFxScaler || !ctx->metalFxOutTex) return;
    @try {
#if RBX_HAS_METAL4_SDK
        if (isMetal4Cmd) {
            if (@available(iOS 26.0, macOS 26.0, *)) {
                // Synchronize prior committed scene/preload work via queue-level event wait
                // instead of opening an empty compute encoder with zero GPU commands.
                uint64_t priorTick = std::max(ctx->lastSubmittedM4Tick, ctx->lastPreloadM4Tick);
                if (priorTick > 0ull) {
                    ctx->m4ActiveWaitTickBeforeCommit = std::max(ctx->m4ActiveWaitTickBeforeCommit, priorTick);
                }
            }
        }
#endif
        id scaler = ctx->metalFxScaler;
        ((void (*)(id, SEL, id<MTLTexture>))objc_msgSend)(scaler, NSSelectorFromString(@"setColorTexture:"), srcTex);
        ((void (*)(id, SEL, NSUInteger))objc_msgSend)(scaler, NSSelectorFromString(@"setInputContentWidth:"), inW);
        ((void (*)(id, SEL, NSUInteger))objc_msgSend)(scaler, NSSelectorFromString(@"setInputContentHeight:"), inH);
        ((void (*)(id, SEL, id<MTLTexture>))objc_msgSend)(scaler, NSSelectorFromString(@"setOutputTexture:"), ctx->metalFxOutTex);
        ((void (*)(id, SEL, id))objc_msgSend)(scaler, NSSelectorFromString(@"encodeToCommandBuffer:"), cmdObj);
        ((void (*)(id, SEL, id<MTLTexture>))objc_msgSend)(scaler, NSSelectorFromString(@"setColorTexture:"), nil);
        if (isMetal4Cmd) {
            ctx->m4ActiveDirtyStages |= rbx_metal::kM4StageDispatch;
        }
        srcTex = ctx->metalFxOutTex;
        srcRect[0] = 0.0f;
        srcRect[1] = 0.0f;
        srcRect[2] = 1.0f;
        srcRect[3] = 1.0f;
    } @catch (NSException *) {
        rbx_metal::ReleaseMetalFxStateLocked(ctx);
    }
}

static void AttachPresentCompletedHandler(
    id<MTLCommandBuffer> cmd,
    std::shared_ptr<rbx_metal::AsyncDeviceState> state,
    dispatch_semaphore_t frameSem,
    bool &acquiredInFlightSem,
    uint64_t cmdSeq,
    uint64_t signalVal) {
    if (!cmd) return;
    const bool semOwnedByHandler = acquiredInFlightSem;
    acquiredInFlightSem = false;
    if (state) {
        state->inFlightHandlers.fetch_add(1u, std::memory_order_acq_rel);
    }
    [cmd addCompletedHandler:^(id<MTLCommandBuffer> completed) {
        if (semOwnedByHandler && frameSem) {
            dispatch_semaphore_signal(frameSem);
        }
        if (state) {
            rbx_metal::NoteCommandBufferErrorLockedOrAsync(state, completed, "present");
            if (completed.status == MTLCommandBufferStatusCompleted) {
                const CFTimeInterval s = completed.GPUStartTime;
                const CFTimeInterval e = completed.GPUEndTime;
                if (e > s && s > 0.0) {
                    const double dt = e - s;
                    if (dt > 1e-5 && dt < 0.5) {
                        const uint64_t prevAccumNs =
                            state->frameGpuAccumNs.exchange(0ull, std::memory_order_relaxed);
                        const double totalMs =
                            dt * 1000.0 + static_cast<double>(prevAccumNs) * 1e-6;
                        if (totalMs > 0.01 && totalMs < 200.0) {
                            const double prev = state->lastFrameGpuMs.load(std::memory_order_relaxed);
                            const double next = (prev > 0.01) ? (prev * 0.75 + totalMs * 0.25) : totalMs;
                            state->lastFrameGpuMs.store(next, std::memory_order_relaxed);
                        }
                        // Metal 3 merges 3D + Present into one CB without per-pass timestamp.
                        state->lastPresentPassMs.store(-1.0, std::memory_order_relaxed);
                        state->lastGpuTimingUpdateNs.store(rbx_metal::NowSteadyNs(),
                                                           std::memory_order_relaxed);
                    }
                }
            }
            rbx_metal::AdvanceCompletedSeq(state, cmdSeq);
            rbx_metal::AdvanceCompletedSync(state, signalVal);
            if (state->inFlightHandlers.fetch_sub(1u, std::memory_order_acq_rel) == 1u) {
                std::lock_guard<std::mutex> hlk(state->handlersMutex);
                state->handlersCv.notify_all();
            }
        }
    }];
}

} // namespace

extern "C" {

rbx_metal_status_t rbx_metal_present_set_config(
    rbx_metal_device_t device,
    uint32_t upscaler_mode,
    float metalfx_upscale_factor) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    std::lock_guard<std::mutex> lock(ctx->mutex);
    ctx->presentUpscalerMode = (upscaler_mode != 0u && ctx->supportsMetalFxSpatial) ? 1u : 0u;
    ctx->presentMetalFxFactor = std::isfinite(metalfx_upscale_factor)
        ? std::clamp(metalfx_upscale_factor, 1.0f, 4.0f)
        : 1.0f;
    if (ctx->presentUpscalerMode == 0u) {
        rbx_metal::ReleaseMetalFxStateLocked(ctx);
    }
    return RBX_METAL_OK;
}

uint32_t rbx_metal_present_get_display_hz(rbx_metal_device_t device) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return 60u;
    std::lock_guard<std::mutex> lock(ctx->mutex);
    uint32_t hz = rbx_metal::QueryHostDisplayMaxHz(ctx->layer);
    ctx->cachedDisplayHz = hz;
    if (hz > 60u) {
        ctx->featureFlags |= RBX_METAL_FEATURE_PROMOTION_120HZ;
    }
    return hz;
}

rbx_metal_status_t rbx_metal_present(
    rbx_metal_device_t device,
    const rbx_metal_present_desc_t *desc,
    uint64_t *out_last_presented_ns) {
    if (!desc) return RBX_METAL_ERR_INVALID_ARG;
    std::shared_ptr<rbx_metal::DeviceContext> ctxSp = rbx_metal::AcquireDevice(device);
    rbx_metal::DeviceContext *ctx = ctxSp.get();
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    if (out_last_presented_ns) {
        *out_last_presented_ns = ctx->asyncState
            ? ctx->asyncState->lastPresentedTimeNs.load(std::memory_order_acquire)
            : 0ull;
    }

    @autoreleasepool {
        if (ctx->asyncState && ctx->asyncState->pendingMemoryTrim.exchange(false, std::memory_order_acq_rel)) {
            rbx_metal_memory_trim(device, 5, nullptr);
        }

        if (ctx->asyncState && ctx->asyncState->backgrounded.load(std::memory_order_acquire)) {
            std::lock_guard<std::mutex> lock(ctx->mutex);
            rbx_metal::EndActiveEncodersLocked(ctx);
            rbx_metal::DiscardActiveMetal4CmdsLocked(ctx);
            ctx->activeCmd = nil;
            rbx_metal::ClearActiveCmdTexturesLocked(ctx);
            return RBX_METAL_ERR_LAYER;
        }

        CAMetalLayer *layer = nil;
        id<MTLTexture> srcTex = nil;
        id<MTLTexture> transientPresentView = nil;
        id<MTLSamplerState> samp = nil;
        id<MTLRenderPipelineState> pso = nil;
        id<MTLCommandBuffer> cmd = nil;
        MTLPixelFormat layerPixelFmt = MTLPixelFormatBGRA8Unorm;
        std::shared_ptr<rbx_metal::AsyncDeviceState> state;

        {
            std::lock_guard<std::mutex> lock(ctx->mutex);
            layer = ctx->layer;
            state = ctx->asyncState;
            if (!layer) {
                // Headless or offscreen mode without a layer: flush pending GPU work cleanly.
                rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
                ctx->presentsCount.fetch_add(1u, std::memory_order_relaxed);
                return RBX_METAL_OK;
            }

            if (desc->texture != 0u) {
                auto tit = ctx->textures.find(desc->texture);
                if (tit != ctx->textures.end() &&
                    tit->second.effectiveStorage != RBX_METAL_STORAGE_MEMORYLESS &&
                    !rbx_metal::IsIntegerPixelFormat(tit->second.pixelFormat) &&
                    !rbx_metal::IsDepthOrStencilPixelFormat(tit->second.pixelFormat)) {
                    id<MTLTexture> cand = tit->second.sampledTexture ? tit->second.sampledTexture : tit->second.texture;
                    if (cand && ([cand usage] & MTLTextureUsageShaderRead) != 0) {
                        MTLTextureType tt = [cand textureType];
                        if (tt == MTLTextureType2D) {
                            srcTex = cand;
                        } else if (tt == MTLTextureType2DArray || tt == MTLTextureTypeCube || tt == MTLTextureTypeCubeArray) {
                            @try {
                                srcTex = [cand newTextureViewWithPixelFormat:[cand pixelFormat]
                                                                 textureType:MTLTextureType2D
                                                                      levels:NSMakeRange(0, 1)
                                                                      slices:NSMakeRange(0, 1)];
                            } @catch (NSException *) {
                                srcTex = nil;
                            }
                            if (srcTex) {
                                transientPresentView = srcTex;
                            }
                        }
                    }
                }
            }
            if (!srcTex) srcTex = ctx->dummyTexture;
            samp = desc->linear_filter ? ctx->linearSampler : ctx->nearestSampler;
            MTLPixelFormat lfmt = [layer pixelFormat];
            if (lfmt != MTLPixelFormatInvalid) layerPixelFmt = lfmt;
            pso = rbx_metal::GetOrCreatePresentPipelineLocked(ctx, layerPixelFmt);
            if (desc->passthrough_colorspace != ctx->lastLayerPassthroughColorspace) {
                ctx->lastLayerPassthroughColorspace = desc->passthrough_colorspace;
                uint8_t pt = desc->passthrough_colorspace;
                CAMetalLayer *targetLayer = layer;
                dispatch_block_t updateCs = ^{
                    ApplyLayerColorSpaceOnMain(targetLayer, pt != 0u);
                };
                if ([NSThread isMainThread]) {
                    updateCs();
                } else {
                    dispatch_async(dispatch_get_main_queue(), updateCs);
                }
            }
            if (ctx->useMetal4Commands) {
                rbx_metal::AttachLayerResidencyToQueue4Locked(ctx, layer);
            }
            rbx_metal::EndActiveEncodersLocked(ctx);
            bool mightRunMetalFx = ctx->useMetal4Commands && ctx->queue4 && pso &&
                                   ctx->supportsMetalFxSpatial && ctx->presentUpscalerMode != 0u &&
                                   ctx->hasMetal4Compiler && srcTex != ctx->dummyTexture &&
                                   [srcTex textureType] == MTLTextureType2D &&
                                   ([srcTex usage] & MTLTextureUsageShaderRead) != 0 &&
                                   IsMetalFxInputFormatSupported([srcTex pixelFormat]);
            // On Metal 4 without MetalFX spatial scaling (and no pending preload CB), keep activeCmd4 open so
            // CommitMetal4PresentLocked merges the scene work and present quad into ONE commit.
            // On Metal 3, MetalFX, or pending preload, commit queued scene work before acquiring frameSem/nextDrawable.
            if (!ctx->useMetal4Commands || mightRunMetalFx || ctx->pendingPreloadCmd4 != nil) {
                rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
            }
        }

        if (state && state->backgrounded.load(std::memory_order_acquire)) {
            return RBX_METAL_ERR_LAYER;
        }

        bool acquiredInFlightSem = false;
        dispatch_semaphore_t frameSem = state ? state->inFlightFramesSem : nil;
        if (frameSem) {
            if (dispatch_semaphore_wait(frameSem, dispatch_time(DISPATCH_TIME_NOW, 200ll * NSEC_PER_MSEC)) != 0) {
                std::lock_guard<std::mutex> lock(ctx->mutex);
                if (!state || !state->backgrounded.load(std::memory_order_acquire)) {
                    rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
                }
                return RBX_METAL_ERR_LAYER;
            }
            acquiredInFlightSem = true;
        }
        auto releaseSemIfHeld = [&]() {
            if (acquiredInFlightSem && frameSem) {
                dispatch_semaphore_signal(frameSem);
                acquiredInFlightSem = false;
            }
        };

        if (state && state->backgrounded.load(std::memory_order_acquire)) {
            releaseSemIfHeld();
            std::lock_guard<std::mutex> lock(ctx->mutex);
            rbx_metal::EndActiveEncodersLocked(ctx);
            rbx_metal::DiscardActiveMetal4CmdsLocked(ctx);
            ctx->activeCmd = nil;
            rbx_metal::ClearActiveCmdTexturesLocked(ctx);
            return RBX_METAL_ERR_LAYER;
        }

        id<CAMetalDrawable> drawable = [layer nextDrawable];
        if (!drawable || !drawable.texture) {
            releaseSemIfHeld();
            std::lock_guard<std::mutex> lock(ctx->mutex);
            if (!state || !state->backgrounded.load(std::memory_order_acquire)) {
                rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
            }
            return RBX_METAL_ERR_LAYER;
        }

        struct BlitUniforms {
            float srcRect[4];
            float dstRect[4];
            uint32_t flags[2];
        } uniforms{};
        auto finiteRect = [](float v, float fallback) -> float {
            return std::isfinite(v) ? v : fallback;
        };
        NSUInteger dw = std::max<NSUInteger>(1, [drawable.texture width]);
        NSUInteger dh = std::max<NSUInteger>(1, [drawable.texture height]);
        uniforms.srcRect[0] = finiteRect(desc->src_x0, 0.0f);
        uniforms.srcRect[1] = finiteRect(desc->src_y0, 0.0f);
        uniforms.srcRect[2] = finiteRect(desc->src_x1, 1.0f);
        uniforms.srcRect[3] = finiteRect(desc->src_y1, 1.0f);
        float targetAspect = 0.0f;
        if (desc->reserved0 != 0u) {
            std::memcpy(&targetAspect, &desc->reserved0, sizeof(float));
        }
        if (std::isfinite(targetAspect) && targetAspect > 0.0f) {
            float viewAspect = static_cast<float>(dw) / static_cast<float>(dh);
            float dx0 = 0.0f, dy0 = 0.0f, dx1 = 1.0f, dy1 = 1.0f;
            if (viewAspect > targetAspect) {
                float pad = (1.0f - (targetAspect / viewAspect)) * 0.5f;
                dx0 = pad;
                dx1 = 1.0f - pad;
            } else if (viewAspect < targetAspect) {
                float pad = (1.0f - (viewAspect / targetAspect)) * 0.5f;
                dy0 = pad;
                dy1 = 1.0f - pad;
            }
            uniforms.dstRect[0] = dx0;
            uniforms.dstRect[1] = dy0;
            uniforms.dstRect[2] = dx1;
            uniforms.dstRect[3] = dy1;
        } else {
            uniforms.dstRect[0] = finiteRect(desc->dst_x0, 0.0f);
            uniforms.dstRect[1] = finiteRect(desc->dst_y0, 0.0f);
            uniforms.dstRect[2] = finiteRect(desc->dst_x1, 1.0f);
            uniforms.dstRect[3] = finiteRect(desc->dst_y1, 1.0f);
        }
        uniforms.flags[0] = desc->flip_x ? 1u : 0u;
        uniforms.flags[1] = desc->flip_y ? 1u : 0u;

        uint64_t cmdSeq = 0ull;
        uint64_t signalVal = 0ull;
        {
            std::lock_guard<std::mutex> lock(ctx->mutex);
            if (state && state->backgrounded.load(std::memory_order_acquire)) {
                releaseSemIfHeld();
                rbx_metal::EndActiveEncodersLocked(ctx);
                rbx_metal::DiscardActiveMetal4CmdsLocked(ctx);
                ctx->activeCmd = nil;
                rbx_metal::ClearActiveCmdTexturesLocked(ctx);
                return RBX_METAL_ERR_LAYER;
            }
            MTLPixelFormat drawFmt = [drawable.texture pixelFormat];
            if (drawFmt != layerPixelFmt || !pso) {
                pso = rbx_metal::GetOrCreatePresentPipelineLocked(ctx, drawFmt);
            }
            rbx_metal::EndActiveEncodersLocked(ctx);
            if (!ctx->dirtyFallbackTextures.empty()) {
                rbx_metal::FlushDirtyFallbackTextureBuffersLocked(ctx);
                rbx_metal::EndActiveEncodersLocked(ctx);
            }
            rbx_metal::FlushPendingPreloadLocked(ctx, false);
            rbx_metal::CommitResidencyIfNeededLocked(ctx, false);
            rbx_metal::DrainDeferredRetirementsLocked(ctx, false);
            rbx_metal::MaybeFallbackMetal4ToMetal3Locked(ctx);

            if (ctx->useMetal4Commands && ctx->queue4) {
                id<MTLTexture> origPresentSrc = srcTex;
                if (pso && ctx->supportsMetalFxSpatial && ctx->presentUpscalerMode != 0u && ctx->hasMetal4Compiler) {
                    if (rbx_metal::EnsureActiveCommandBufferLocked(ctx) && ctx->activeCmd4) {
                        EncodeMetalFxSpatialIfEligibleLocked(
                            ctx, ctx->activeCmd4, /*isMetal4Cmd=*/true, srcTex, dw, dh, uniforms.srcRect, uniforms.dstRect);
                    }
                }
                cmdSeq = ctx->lastCommittedCmdSeq.fetch_add(1u, std::memory_order_acq_rel) + 1u;
                if (desc->texture != 0u) {
                    auto tit = ctx->textures.find(desc->texture);
                    if (tit != ctx->textures.end()) {
                        tit->second.lastUsedCmdSeq = std::max(tit->second.lastUsedCmdSeq, cmdSeq);
                        if (tit->second.parentTexHandle != 0u) {
                            auto pit = ctx->textures.find(tit->second.parentTexHandle);
                            if (pit != ctx->textures.end()) {
                                pit->second.lastUsedCmdSeq = std::max(pit->second.lastUsedCmdSeq, cmdSeq);
                            }
                        }
                    } else if (origPresentSrc && origPresentSrc != ctx->dummyTexture && origPresentSrc != transientPresentView) {
                        rbx_metal::DeferObjectRetirementLocked(ctx, origPresentSrc);
                    }
                }
                signalVal = ctx->pendingSignalSync;
                ctx->pendingSignalSync = 0ull;
                rbx_metal_status_t m4st = rbx_metal::CommitMetal4PresentLocked(
                    ctx, drawable, srcTex, samp, pso,
                    static_cast<uint32_t>(dw), static_cast<uint32_t>(dh),
                    &uniforms, sizeof(uniforms), desc->target_present_ns,
                    frameSem, acquiredInFlightSem, cmdSeq, signalVal);
                if (transientPresentView) {
                    rbx_metal::DeferObjectRetirementLocked(ctx, transientPresentView);
                }
                rbx_metal::UpdatePeakAllocated(ctx);
                if (m4st != RBX_METAL_OK) {
                    releaseSemIfHeld();
                    return m4st;
                }
                ctx->presentsCount.fetch_add(1u, std::memory_order_relaxed);
                return RBX_METAL_OK;
            }

            // Merge scene activeCmd + present blit into a single command buffer commit per frame
            if (ctx->activeCmd) {
                cmd = ctx->activeCmd;
                ctx->activeCmd = nil;
                rbx_metal::ClearActiveCmdTexturesLocked(ctx);
                ctx->lastPreloadCmd = nil;
                ctx->lastPreloadCmdTag = 0ull;
            } else if (ctx->queue) {
                cmd = [ctx->queue commandBuffer];
                ctx->lastPreloadCmd = nil;
                ctx->lastPreloadCmdTag = 0ull;
            }
            if (!cmd) {
                releaseSemIfHeld();
                return RBX_METAL_ERR_INTERNAL;
            }

            cmdSeq = ctx->lastCommittedCmdSeq.fetch_add(1u, std::memory_order_acq_rel) + 1u;
            if (desc->texture != 0u) {
                auto tit = ctx->textures.find(desc->texture);
                if (tit != ctx->textures.end()) {
                    tit->second.lastUsedCmdSeq = std::max(tit->second.lastUsedCmdSeq, cmdSeq);
                    if (tit->second.parentTexHandle != 0u) {
                        auto pit = ctx->textures.find(tit->second.parentTexHandle);
                        if (pit != ctx->textures.end()) {
                            pit->second.lastUsedCmdSeq = std::max(pit->second.lastUsedCmdSeq, cmdSeq);
                        }
                    }
                } else if (srcTex && srcTex != ctx->dummyTexture && srcTex != transientPresentView) {
                    rbx_metal::DeferObjectRetirementLocked(ctx, srcTex);
                }
            }
            rbx_metal::NoteRingChunksCommittedLocked(ctx, cmdSeq);
            rbx_metal::StampQueriesOnCommitLocked(ctx, cmdSeq, 0ull);

            signalVal = ctx->pendingSignalSync;
            if (signalVal > 0 && ctx->sharedEvent) {
                [cmd encodeSignalEvent:ctx->sharedEvent value:signalVal];
                ctx->lastSubmittedSync.store(signalVal, std::memory_order_release);
                ctx->pendingSignalSync = 0;
            }

            ctx->lastSubmittedCmd = cmd;
            ctx->lastSubmittedCmdSeq = cmdSeq;

            if (pso) {
                EncodeMetalFxSpatialIfEligibleLocked(
                    ctx, cmd, /*isMetal4Cmd=*/false, srcTex, dw, dh, uniforms.srcRect, uniforms.dstRect);
            }
            rbx_metal::UpdatePeakAllocated(ctx);
        }

        auto abortCmdOnBackground = [&]() -> rbx_metal_status_t {
            {
                std::lock_guard<std::mutex> lock(ctx->mutex);
                if (ctx->lastSubmittedCmd == cmd) {
                    ctx->lastSubmittedCmd = nil;
                }
            }
            releaseSemIfHeld();
            return RBX_METAL_ERR_LAYER;
        };
        if (!pso) {
            if (state && state->backgrounded.load(std::memory_order_acquire)) {
                return abortCmdOnBackground();
            }
            AttachPresentCompletedHandler(cmd, state, frameSem, acquiredInFlightSem, cmdSeq, signalVal);
            [cmd commit];
            return RBX_METAL_ERR_INTERNAL;
        }

        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = drawable.texture;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);

        id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
        if (!enc) {
            if (state && state->backgrounded.load(std::memory_order_acquire)) {
                return abortCmdOnBackground();
            }
            AttachPresentCompletedHandler(cmd, state, frameSem, acquiredInFlightSem, cmdSeq, signalVal);
            [cmd commit];
            return RBX_METAL_ERR_INTERNAL;
        }

        MTLViewport vp{0.0, 0.0, static_cast<double>(dw), static_cast<double>(dh), 0.0, 1.0};
        [enc setViewport:vp];
        [enc setRenderPipelineState:pso];
        [enc setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:0];
        [enc setFragmentTexture:srcTex atIndex:0];
        [enc setFragmentSamplerState:samp atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [enc endEncoding];

        if (state && state->backgrounded.load(std::memory_order_acquire)) {
            return abortCmdOnBackground();
        }
        AttachPresentCompletedHandler(cmd, state, frameSem, acquiredInFlightSem, cmdSeq, signalVal);

#if !TARGET_OS_SIMULATOR
        [drawable addPresentedHandler:^(id<MTLDrawable> presented) {
            CFTimeInterval ts = [presented presentedTime];
            if (ts > 0.0 && state) {
                uint64_t ns = static_cast<uint64_t>(ts * 1000000000.0);
                state->lastPresentedTimeNs.store(ns, std::memory_order_release);
            }
        }];

        if (desc->target_present_ns > 0) {
            CFTimeInterval targetSec = static_cast<double>(desc->target_present_ns) / 1000000000.0;
            CFTimeInterval nowSec = CACurrentMediaTime();
            if (targetSec > nowSec + 0.042) {
                targetSec = nowSec + 0.042;
            }
            CFTimeInterval delta = targetSec - nowSec;
            if (delta > 0.0005 && delta <= 0.042) {
                [cmd presentDrawable:drawable atTime:targetSec];
            } else {
                [cmd presentDrawable:drawable];
            }
        } else {
            [cmd presentDrawable:drawable];
        }
#else
        [cmd presentDrawable:drawable];
#endif

        [cmd commit];
        ctx->presentsCount.fetch_add(1u, std::memory_order_relaxed);
        return RBX_METAL_OK;
    }
}

} // extern "C"
