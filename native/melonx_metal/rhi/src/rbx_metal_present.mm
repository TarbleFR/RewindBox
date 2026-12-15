// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

#include "rbx_metal_internal.h"
#import <QuartzCore/QuartzCore.h>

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

extern "C" {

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
            ctx->activeCmd = nil;
            ctx->activeCmdTextures.clear();
            return RBX_METAL_ERR_LAYER;
        }

        CAMetalLayer *layer = nil;
        id<MTLTexture> srcTex = nil;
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
            rbx_metal::EndActiveEncodersLocked(ctx);
        }

        if (state && state->backgrounded.load(std::memory_order_acquire)) {
            return RBX_METAL_ERR_LAYER;
        }

        bool acquiredInFlightSem = false;
        dispatch_semaphore_t frameSem = state ? state->inFlightFramesSem : nil;
        if (frameSem) {
            if (dispatch_semaphore_wait(frameSem, dispatch_time(DISPATCH_TIME_NOW, 200ll * NSEC_PER_MSEC)) != 0) {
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
            return RBX_METAL_ERR_LAYER;
        }

        id<CAMetalDrawable> drawable = [layer nextDrawable];
        if (!drawable || !drawable.texture) {
            releaseSemIfHeld();
            std::lock_guard<std::mutex> lock(ctx->mutex);
            rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
            return RBX_METAL_ERR_LAYER;
        }

        uint64_t signalVal = 0;
        uint64_t cmdSeq = 0;
        {
            std::lock_guard<std::mutex> lock(ctx->mutex);
            if (state && state->backgrounded.load(std::memory_order_acquire)) {
                ctx->activeCmd = nil;
                ctx->activeCmdTextures.clear();
                releaseSemIfHeld();
                return RBX_METAL_ERR_LAYER;
            }
            MTLPixelFormat drawFmt = [drawable.texture pixelFormat];
            if (drawFmt != layerPixelFmt || !pso) {
                pso = rbx_metal::GetOrCreatePresentPipelineLocked(ctx, drawFmt);
            }
            rbx_metal::EndActiveEncodersLocked(ctx);
            rbx_metal::CommitResidencyIfNeededLocked(ctx, false);
            rbx_metal::DrainDeferredRetirementsLocked(ctx, false);
            cmd = rbx_metal::EnsureCommandBufferLocked(ctx);
            if (cmd) {
                rbx_metal::AttachArgRingRecycleLocked(ctx, cmd);
                rbx_metal::AttachUploadRingRecycleLocked(ctx, cmd);
                cmdSeq = ctx->lastCommittedCmdSeq.fetch_add(1u, std::memory_order_acq_rel) + 1u;
                for (auto &[qid, qrec] : ctx->queries) {
                    (void)qid;
                    if (qrec.ended && qrec.submitSeq == 0u) {
                        qrec.submitSeq = cmdSeq;
                    }
                }
                if (ctx->pendingSignalSync > 0 && ctx->sharedEvent) {
                    signalVal = ctx->pendingSignalSync;
                    [cmd encodeSignalEvent:ctx->sharedEvent value:signalVal];
                    ctx->lastSubmittedSync.store(signalVal, std::memory_order_release);
                    ctx->pendingSignalSync = 0;
                }
            }
            ctx->activeCmd = nil;
            ctx->activeCmdTextures.clear();
        }

        if (!cmd) {
            releaseSemIfHeld();
            return RBX_METAL_ERR_INTERNAL;
        }
        bool semOwnedByHandler = acquiredInFlightSem;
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
                uint64_t cprev = state->completedCmdSeq.load(std::memory_order_relaxed);
                while (cmdSeq > cprev &&
                       !state->completedCmdSeq.compare_exchange_weak(
                           cprev, cmdSeq, std::memory_order_release)) {
                }
                if (signalVal > 0) {
                    uint64_t prev = state->lastCompletedSync.load(std::memory_order_relaxed);
                    while (signalVal > prev &&
                           !state->lastCompletedSync.compare_exchange_weak(
                               prev, signalVal, std::memory_order_release)) {
                    }
                }
                if (state->inFlightHandlers.fetch_sub(1u, std::memory_order_acq_rel) == 1u) {
                    std::lock_guard<std::mutex> hlk(state->handlersMutex);
                    state->handlersCv.notify_all();
                }
            }
        }];
        {
            std::lock_guard<std::mutex> lock(ctx->mutex);
            ctx->lastSubmittedCmd = cmd;
            ctx->lastSubmittedCmdSeq = cmdSeq;
        }
        if (!pso) {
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
            [cmd commit];
            return RBX_METAL_ERR_INTERNAL;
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

        MTLViewport vp{0.0, 0.0, static_cast<double>(dw), static_cast<double>(dh), 0.0, 1.0};
        [enc setViewport:vp];
        [enc setRenderPipelineState:pso];
        [enc setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:0];
        [enc setFragmentTexture:srcTex atIndex:0];
        [enc setFragmentSamplerState:samp atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [enc endEncoding];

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
            CFTimeInterval delta = targetSec - nowSec;
            if (delta > 0.0005 && delta <= 0.05) {
                uint64_t lastNs = state ? state->lastPresentedTimeNs.load(std::memory_order_acquire) : 0ull;
                CFTimeInterval minDur = (lastNs > 0ull && desc->target_present_ns > lastNs)
                    ? static_cast<double>(desc->target_present_ns - lastNs) / 1000000000.0
                    : 0.0;
                if (minDur >= 0.008 && minDur <= 0.020 && [cmd respondsToSelector:@selector(presentDrawable:afterMinimumDuration:)]) {
                    [cmd presentDrawable:drawable afterMinimumDuration:std::min(minDur, 0.0155)];
                } else {
                    [cmd presentDrawable:drawable atTime:targetSec];
                }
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
        rbx_metal::UpdatePeakAllocated(ctx);
        return RBX_METAL_OK;
    }
}

} // extern "C"
