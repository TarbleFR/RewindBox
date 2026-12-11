// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include "video_core/renderer_metal/mtl_instance.h"
#include "video_core/renderer_metal/mtl_render_manager.h"
#include "video_core/renderer_metal/mtl_scheduler.h"
#include "video_core/renderer_metal/mtl_texture_runtime.h"

namespace Metal {

RenderManager::RenderManager(const Instance& instance_, Scheduler& scheduler_)
    : instance{instance_}, scheduler{scheduler_} {}

RenderManager::~RenderManager() {
    EndRendering();
}

bool RenderManager::UsesSurface(const Surface* surface) const noexcept {
    if (!active_encoder || !surface) {
        return false;
    }
    return current_color_surface == surface || current_depth_surface == surface;
}

void RenderManager::BeginRendering(const Framebuffer* framebuffer, Common::Rectangle<u32>) {
    if (!framebuffer) {
        return;
    }

    Surface* color_surf = framebuffer->ColorSurface();
    Surface* depth_surf = framebuffer->DepthSurface();
    id<MTLTexture> color_tex = framebuffer->ColorTexture();
    id<MTLTexture> depth_tex = framebuffer->DepthTexture();
    const u32 color_lvl = framebuffer->ColorLevel();
    const u32 depth_lvl = framebuffer->DepthLevel();

    const bool color_needs_clear = color_surf && color_surf->HasPendingClear();
    const bool depth_needs_clear = depth_surf && depth_surf->HasPendingClear();

    // Fast path: merge into the already-open TBDR render pass if attachments match
    // and no pending clear requires starting a fresh load action!
    if (active_encoder && current_color == color_tex && current_depth == depth_tex &&
        current_color_level == color_lvl && current_depth_level == depth_lvl &&
        !color_needs_clear && !depth_needs_clear) {
        return;
    }

    EndRendering();

    @autoreleasepool {
        id<MTLCommandBuffer> cmd = scheduler.CommandBuffer();
        if (!cmd) {
            return;
        }

        MTLRenderPassDescriptor* desc = [MTLRenderPassDescriptor renderPassDescriptor];

        if (color_tex) {
            MTLRenderPassColorAttachmentDescriptor* att = desc.colorAttachments[0];
            att.texture = color_tex;
            att.level = color_lvl;
            att.slice = 0;
            if (color_needs_clear) {
                const auto cv = color_surf->ConsumePendingClear();
                att.loadAction = MTLLoadActionClear;
                att.clearColor =
                    MTLClearColorMake(cv.color[0], cv.color[1], cv.color[2], cv.color[3]);
            } else {
                att.loadAction = MTLLoadActionLoad;
            }
            att.storeAction = (color_tex.storageMode == MTLStorageModeMemoryless)
                                  ? MTLStoreActionDontCare
                                  : MTLStoreActionStore;
        }

        if (depth_tex) {
            const bool is_memoryless = (depth_tex.storageMode == MTLStorageModeMemoryless);
            const bool has_stencil =
                (depth_tex.pixelFormat == MTLPixelFormatDepth32Float_Stencil8);
            const VideoCore::ClearValue dv =
                depth_needs_clear ? depth_surf->ConsumePendingClear() : VideoCore::ClearValue{};

            desc.depthAttachment.texture = depth_tex;
            desc.depthAttachment.level = depth_lvl;
            desc.depthAttachment.slice = 0;
            if (depth_needs_clear) {
                desc.depthAttachment.loadAction = MTLLoadActionClear;
                desc.depthAttachment.clearDepth = dv.depth;
            } else if (is_memoryless) {
                // Memoryless targets cannot use MTLLoadActionLoad on Apple GPUs.
                desc.depthAttachment.loadAction = MTLLoadActionClear;
                desc.depthAttachment.clearDepth = 1.0;
            } else {
                desc.depthAttachment.loadAction = MTLLoadActionLoad;
            }
            desc.depthAttachment.storeAction =
                is_memoryless ? MTLStoreActionDontCare : MTLStoreActionStore;

            if (has_stencil) {
                desc.stencilAttachment.texture = depth_tex;
                desc.stencilAttachment.level = depth_lvl;
                desc.stencilAttachment.slice = 0;
                if (depth_needs_clear) {
                    desc.stencilAttachment.loadAction = MTLLoadActionClear;
                    desc.stencilAttachment.clearStencil = dv.stencil;
                } else if (is_memoryless) {
                    desc.stencilAttachment.loadAction = MTLLoadActionClear;
                    desc.stencilAttachment.clearStencil = 0;
                } else {
                    desc.stencilAttachment.loadAction = MTLLoadActionLoad;
                }
                desc.stencilAttachment.storeAction =
                    is_memoryless ? MTLStoreActionDontCare : MTLStoreActionStore;
            }
        }

        if (!color_tex && !depth_tex) {
            return;
        }

        active_encoder = [cmd renderCommandEncoderWithDescriptor:desc];
        active_encoder.label = @"AzaharMetal.PicaPass";
        current_color = color_tex;
        current_depth = depth_tex;
        current_color_surface = color_surf;
        current_depth_surface = depth_surf;
        current_color_level = color_lvl;
        current_depth_level = depth_lvl;
        pass_draws = 0;

        instance.Metrics().render_passes.fetch_add(1, std::memory_order_relaxed);
        scheduler.MakeDirty(StateFlags::AllDirty);
    }
}

void RenderManager::EndRendering() {
    if (!active_encoder) {
        return;
    }
    @autoreleasepool {
        [active_encoder endEncoding];
        active_encoder = nil;
        current_color = nil;
        current_depth = nil;
        current_color_surface = nullptr;
        current_depth_surface = nullptr;
        current_color_level = 0;
        current_depth_level = 0;
        pass_draws = 0;
        scheduler.MakeDirty(StateFlags::AllDirty);
    }
}

} // namespace Metal
