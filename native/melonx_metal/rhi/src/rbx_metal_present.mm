// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

#include "rbx_metal_internal.h"
#import <QuartzCore/QuartzCore.h>

#include <algorithm>
#include <cstring>

namespace rbx_metal {

id<MTLRenderPipelineState> GetOrCreateBlitPipelineLocked(DeviceContext *ctx, MTLPixelFormat colorFmt) {
    uint32_t key = static_cast<uint32_t>(colorFmt);
    auto it = ctx->blitPipelines.find(key);
    if (it != ctx->blitPipelines.end() && it->second) {
        return it->second;
    }
    if (!ctx->blitVertFn || !ctx->blitFragFn) {
        return nil;
    }
    MTLRenderPipelineDescriptor *rp = [[MTLRenderPipelineDescriptor alloc] init];
    rp.vertexFunction = ctx->blitVertFn;
    rp.fragmentFunction = ctx->blitFragFn;
    rp.colorAttachments[0].pixelFormat = colorFmt;
    rp.colorAttachments[0].blendingEnabled = NO;
    NSError *err = nil;
    id<MTLRenderPipelineState> pso = [ctx->device newRenderPipelineStateWithDescriptor:rp error:&err];
    if (pso) {
        ctx->blitPipelines.emplace(key, pso);
    }
    return pso;
}

} // namespace rbx_metal

extern "C" {

rbx_metal_status_t rbx_metal_present(
    rbx_metal_device_t device,
    const rbx_metal_present_desc_t *desc,
    uint64_t *out_last_presented_ns) {
    if (!desc) return RBX_METAL_ERR_INVALID_ARG;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    if (out_last_presented_ns) {
        *out_last_presented_ns = ctx->lastPresentedTimeNs.load(std::memory_order_acquire);
    }

    @autoreleasepool {
        CAMetalLayer *layer = nil;
        id<MTLTexture> srcTex = nil;
        id<MTLSamplerState> samp = nil;
        id<MTLRenderPipelineState> pso = nil;
        id<MTLCommandBuffer> cmd = nil;

        {
            std::lock_guard<std::mutex> lock(ctx->mutex);
            layer = ctx->layer;
            if (!layer) {
                // Headless or offscreen mode without a layer: flush pending GPU work cleanly.
                rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
                ctx->presentsCount.fetch_add(1u, std::memory_order_relaxed);
                return RBX_METAL_OK;
            }

            if (desc->texture != 0u) {
                auto tit = ctx->textures.find(desc->texture);
                if (tit != ctx->textures.end() && tit->second.texture &&
                    tit->second.effectiveStorage != RBX_METAL_STORAGE_MEMORYLESS) {
                    srcTex = tit->second.texture;
                }
            }
            if (!srcTex) srcTex = ctx->dummyTexture;

            if (desc->passthrough_colorspace &&
                layer.pixelFormat != MTLPixelFormatBGRA8Unorm) {
                layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
            }
            if (!layer.framebufferOnly) {
                layer.framebufferOnly = YES;
            }

            pso = rbx_metal::GetOrCreateBlitPipelineLocked(ctx, layer.pixelFormat);
            samp = desc->linear_filter ? ctx->linearSampler : ctx->nearestSampler;
            rbx_metal::EndActiveEncodersLocked(ctx);
            cmd = rbx_metal::EnsureCommandBufferLocked(ctx);
            if (cmd) {
                rbx_metal::AttachArgRingRecycleLocked(ctx, cmd);
            }
            ctx->activeCmd = nil;
        }

        if (!cmd || !pso) return RBX_METAL_ERR_INTERNAL;

        id<CAMetalDrawable> drawable = [layer nextDrawable];
        if (!drawable) {
            [cmd commit];
            return RBX_METAL_ERR_LAYER;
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
        uniforms.srcRect[0] = desc->src_x0;
        uniforms.srcRect[1] = desc->src_y0;
        uniforms.srcRect[2] = desc->src_x1;
        uniforms.srcRect[3] = desc->src_y1;
        uniforms.dstRect[0] = desc->dst_x0;
        uniforms.dstRect[1] = desc->dst_y0;
        uniforms.dstRect[2] = desc->dst_x1;
        uniforms.dstRect[3] = desc->dst_y1;
        uniforms.flags[0] = desc->flip_x ? 1u : 0u;
        uniforms.flags[1] = desc->flip_y ? 1u : 0u;

        NSUInteger dw = std::max<NSUInteger>(1, [drawable.texture width]);
        NSUInteger dh = std::max<NSUInteger>(1, [drawable.texture height]);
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
            if (ts > 0.0) {
                uint64_t ns = static_cast<uint64_t>(ts * 1000000000.0);
                ctx->lastPresentedTimeNs.store(ns, std::memory_order_release);
            }
        }];

        if (desc->target_present_ns > 0) {
            CFTimeInterval targetSec = static_cast<double>(desc->target_present_ns) / 1000000000.0;
            CFTimeInterval nowSec = CACurrentMediaTime();
            if (targetSec > nowSec + 0.0005 && targetSec < nowSec + 0.1) {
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

        uint64_t signalVal = 0;
        {
            std::lock_guard<std::mutex> lock(ctx->mutex);
            if (ctx->pendingSignalSync > 0 && ctx->sharedEvent) {
                signalVal = ctx->pendingSignalSync;
                [cmd encodeSignalEvent:ctx->sharedEvent value:signalVal];
                ctx->lastSubmittedSync.store(signalVal, std::memory_order_release);
                ctx->pendingSignalSync = 0;
            }
        }
        [cmd addCompletedHandler:^(id<MTLCommandBuffer>) {
            if (signalVal > 0) {
                uint64_t prev = ctx->lastCompletedSync.load(std::memory_order_relaxed);
                while (signalVal > prev &&
                       !ctx->lastCompletedSync.compare_exchange_weak(
                           prev, signalVal, std::memory_order_release)) {
                }
            }
        }];
        [cmd commit];
        ctx->presentsCount.fetch_add(1u, std::memory_order_relaxed);
        rbx_metal::UpdatePeakAllocated(ctx);
        return RBX_METAL_OK;
    }
}

} // extern "C"
