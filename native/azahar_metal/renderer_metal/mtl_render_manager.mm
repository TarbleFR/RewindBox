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

void RenderManager::BeginRendering(const Framebuffer* framebuffer, Common::Rectangle<u32>,
                                   bool shadow_rendering) {
    if (!framebuffer) {
        return;
    }

    Surface* color_surf = shadow_rendering ? nullptr : framebuffer->ColorSurface();
    Surface* depth_surf = shadow_rendering ? nullptr : framebuffer->DepthSurface();
    id<MTLTexture> color_tex = shadow_rendering ? nil : framebuffer->ColorTexture();
    id<MTLTexture> depth_tex = shadow_rendering ? nil : framebuffer->DepthTexture();
    const u32 color_lvl = shadow_rendering ? 0u : framebuffer->ColorLevel();
    const u32 depth_lvl = shadow_rendering ? 0u : framebuffer->DepthLevel();

    u32 target_w = 0;
    u32 target_h = 0;
    if (shadow_rendering) {
        target_w = std::max<u32>(1u, framebuffer->Width());
        target_h = std::max<u32>(1u, framebuffer->Height());
        // Flush any pending clear on the shadow storage texture before binding it read/write.
        if (Surface* shadow_surf = framebuffer->ColorSurface()) {
            shadow_surf->EnsureMaterialized();
        }
    } else if (color_tex) {
        target_w = std::max<u32>(1u, static_cast<u32>(color_tex.width) >> color_lvl);
        target_h = std::max<u32>(1u, static_cast<u32>(color_tex.height) >> color_lvl);
    } else if (depth_tex) {
        target_w = std::max<u32>(1u, static_cast<u32>(depth_tex.width) >> depth_lvl);
        target_h = std::max<u32>(1u, static_cast<u32>(depth_tex.height) >> depth_lvl);
    }

    // Metal requires all attachments in a render pass to share identical mip dimensions.
    if (color_tex && depth_tex) {
        const u32 dw = std::max<u32>(1u, static_cast<u32>(depth_tex.width) >> depth_lvl);
        const u32 dh = std::max<u32>(1u, static_cast<u32>(depth_tex.height) >> depth_lvl);
        if (dw != target_w || dh != target_h) {
            depth_tex = nil;
            depth_surf = nullptr;
        }
    }

    const bool color_needs_clear = color_surf && color_surf->HasPendingClear();
    const bool depth_needs_clear = depth_surf && depth_surf->HasPendingClear();

    // Fast path: merge into the already-open TBDR render pass if attachments match
    // and no pending clear requires starting a fresh load action!
    if (active_encoder && current_shadow_pass == shadow_rendering &&
        current_color == color_tex && current_depth == depth_tex &&
        current_color_level == color_lvl && current_depth_level == depth_lvl &&
        (!shadow_rendering || (current_width == target_w && current_height == target_h)) &&
        !color_needs_clear && !depth_needs_clear) {
        return;
    }

    // When switching away from a heavy high-res pass (e.g. x10 4000x2400 top screen), submit it
    // non-blockingly so the Apple Silicon GPU overlaps rasterizing Pass 1 while the CPU emulates
    // Pass 2. Called here (never inside EndRendering) to stay outside Scheduler::submit_mutex.
    const bool flush_major_pass =
        active_encoder != nil && !current_shadow_pass && pass_draws >= 4 &&
        (static_cast<u64>(current_width) * static_cast<u64>(current_height) >= 1'500'000ULL);
    EndRendering();
    if (flush_major_pass) {
        scheduler.Flush();
    }

    @autoreleasepool {
        id<MTLCommandBuffer> cmd = scheduler.CommandBuffer();
        if (!cmd) {
            return;
        }

        MTLRenderPassDescriptor* desc = [MTLRenderPassDescriptor renderPassDescriptor];
        MTLPixelFormat color_fmt = MTLPixelFormatInvalid;
        MTLPixelFormat depth_fmt = MTLPixelFormatInvalid;
        MTLPixelFormat stencil_fmt = MTLPixelFormatInvalid;

        if (shadow_rendering) {
            // Attachmentless shadow pass: fragment shader writes shadow_buffer [[texture(7)]]
            // via raster_order_group(0), avoiding simultaneous color-attachment/storage hazard.
            desc.renderTargetWidth = target_w;
            desc.renderTargetHeight = target_h;
            desc.defaultRasterSampleCount = 1;
        } else {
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
                color_fmt = color_tex.pixelFormat;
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
                depth_fmt = depth_tex.pixelFormat;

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
                    stencil_fmt = depth_tex.pixelFormat;
                }
            }

            if (!color_tex && !depth_tex) {
                return;
            }
        }

        active_encoder = [cmd renderCommandEncoderWithDescriptor:desc];
        if (!active_encoder) {
            return;
        }
        active_encoder.label = shadow_rendering ? @"AzaharMetal.ShadowPass" : @"AzaharMetal.PicaPass";
        current_color = color_tex;
        current_depth = depth_tex;
        current_color_surface = color_surf;
        current_depth_surface = depth_surf;
        current_color_level = color_lvl;
        current_depth_level = depth_lvl;
        current_width = std::max<u32>(1u, target_w);
        current_height = std::max<u32>(1u, target_h);
        current_shadow_pass = shadow_rendering;
        current_color_format = color_fmt;
        current_depth_format = depth_fmt;
        current_stencil_format = stencil_fmt;
        pass_draws = 0;
        ++pass_generation;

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
        current_width = 1;
        current_height = 1;
        current_shadow_pass = false;
        current_color_format = MTLPixelFormatInvalid;
        current_depth_format = MTLPixelFormatInvalid;
        current_stencil_format = MTLPixelFormatInvalid;
        pass_draws = 0;
        scheduler.MakeDirty(StateFlags::AllDirty);
    }
}

} // namespace Metal
