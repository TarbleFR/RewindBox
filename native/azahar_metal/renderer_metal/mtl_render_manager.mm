// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <chrono>

#include "common/scope_exit.h"
#include "video_core/renderer_metal/mtl_common.h"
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

bool RenderManager::UsesTexture(id<MTLTexture> tex) const noexcept {
    if ((!active_encoder && !active_encoder4) || !tex) {
        return false;
    }
    return current_color == tex || current_depth == tex;
}

void RenderManager::EmitMidPassBlitBarrier4() {
#if RB_HAS_METAL4_SDK
    if (@available(iOS 26.0, *)) {
        if (active_encoder4) {
            [(id<MTL4CommandEncoder>)active_encoder4
                barrierAfterQueueStages:(MTLStageDispatch | MTLStageBlit)
                           beforeStages:MTLStageFragment
                      visibilityOptions:MTL4VisibilityOptionDevice];
        }
    }
#endif
}

void RenderManager::BeginRendering(const Framebuffer* framebuffer, Surface* color_surf_in,
                                   Surface* depth_surf_in, Common::Rectangle<u32>,
                                   bool shadow_rendering, const StencilPlan& stencil_plan,
                                   bool keep_open_depth, const PassLoadOverrides& load_overrides) {
    if (!framebuffer) {
        return;
    }

    Surface* color_surf = shadow_rendering ? nullptr : color_surf_in;
    Surface* depth_surf = shadow_rendering ? nullptr : depth_surf_in;
    if (color_surf) {
        color_surf->EnsureCurrentHandle();
    }
    if (depth_surf) {
        depth_surf->EnsureCurrentHandle();
    }
    id<MTLTexture> color_tex = color_surf ? color_surf->Texture() : nil;
    id<MTLTexture> depth_tex = depth_surf ? depth_surf->Texture() : nil;
    const u32 color_lvl = shadow_rendering ? 0u : framebuffer->ColorLevel();
    const u32 depth_lvl = shadow_rendering ? 0u : framebuffer->DepthLevel();

    u32 target_w = 0;
    u32 target_h = 0;
    bool mismatched_dims = false;
    if (shadow_rendering) {
        target_w = std::max<u32>(1u, framebuffer->Width());
        target_h = std::max<u32>(1u, framebuffer->Height());
        // Flush any pending clear on the shadow storage texture before binding it read/write.
        if (color_surf_in) {
            color_surf_in->EnsureMaterialized();
        }
    } else if (color_tex && depth_tex) {
        const u32 cw = std::max<u32>(1u, static_cast<u32>(color_tex.width) >> color_lvl);
        const u32 ch = std::max<u32>(1u, static_cast<u32>(color_tex.height) >> color_lvl);
        const u32 dw = std::max<u32>(1u, static_cast<u32>(depth_tex.width) >> depth_lvl);
        const u32 dh = std::max<u32>(1u, static_cast<u32>(depth_tex.height) >> depth_lvl);
        // Never silently drop a needed depth attachment when color & depth mip dimensions differ:
        // Metal supports mismatched attachment dimensions when renderTargetWidth/Height are set to
        // their shared minimum extent!
        target_w = std::min(cw, dw);
        target_h = std::min(ch, dh);
        mismatched_dims = (cw != dw || ch != dh);
    } else if (color_tex) {
        target_w = std::max<u32>(1u, static_cast<u32>(color_tex.width) >> color_lvl);
        target_h = std::max<u32>(1u, static_cast<u32>(color_tex.height) >> color_lvl);
    } else if (depth_tex) {
        target_w = std::max<u32>(1u, static_cast<u32>(depth_tex.width) >> depth_lvl);
        target_h = std::max<u32>(1u, static_cast<u32>(depth_tex.height) >> depth_lvl);
    }

    const bool color_needs_clear = color_surf && color_surf->HasPendingClear();
    const bool depth_needs_clear = depth_surf && depth_surf->HasPendingClear();
    bool has_stencil_att =
        depth_tex != nil && depth_tex.pixelFormat == MTLPixelFormatDepth32Float_Stencil8;
    bool want_stencil_store = !has_stencil_att || !stencil_plan.virtual_plane || stencil_plan.store;
    // If the open pass discarded stencil writes (virtual stencil) and this draw now writes stencil,
    // restart the pass with stencil store enabled (zero data lost because prior draws didn't touch
    // stencil and depth is preserved via Store/Load). When the entire depth/stencil target is
    // discarded on pass end (MTLStoreActionDontCare), stencil stays in tile memory on chip.
    const bool stencil_needs_upgrade =
        !current_depth_discarded && has_stencil_att && want_stencil_store && !current_stencil_stored;

    // Fast path: merge into the already-open TBDR render pass if attachments match
    // and neither a pending clear nor a virtual-stencil upgrade requires starting a fresh pass!
    // When `keep_open_depth` is set (depth/stencil test & write all disabled on the same color
    // target), keep the open pass's depth attachment bound untouched to avoid splitting TBDR passes.
    const bool depth_matches =
        (keep_open_depth && !shadow_rendering && depth_tex == nil && current_depth != nil) ||
        (current_depth == depth_tex && current_depth_level == depth_lvl);
    if ((active_encoder || active_encoder4) && current_shadow_pass == shadow_rendering &&
        current_color == color_tex && current_color_level == color_lvl && depth_matches &&
        (!shadow_rendering || (current_width == target_w && current_height == target_h)) &&
        !color_needs_clear && !depth_needs_clear && !stencil_needs_upgrade) {
        return;
    }

    const bool same_depth_stencil_upgrade =
        (active_encoder || active_encoder4) && !current_shadow_pass && !shadow_rendering &&
        current_color == color_tex && current_color_level == color_lvl &&
        current_depth == depth_tex && current_depth_level == depth_lvl &&
        !color_needs_clear && !depth_needs_clear && stencil_needs_upgrade;

    EndRenderingAndFlushIfMajor();

    @autoreleasepool {
        if (depth_surf) {
            depth_surf->ClearPreStagedDepth();
            depth_surf->last_used_frame = depth_surf->runtime.CurrentFrame();
        }
        if (color_surf) {
            color_surf->last_used_frame = color_surf->runtime.CurrentFrame();
        }
        // Only count a new render pass after the fast-path merge above returns!
        bool clear_after_discard = false;
        bool full_clear_dontcare = false;
        bool started_with_full_clear = false;
        bool pass_owns_full_clear = false;
        if (depth_surf) {
            const bool full_clear_depth = depth_needs_clear || load_overrides.discard_depth_load;
            const bool full_clear_stencil = !has_stencil_att || depth_needs_clear ||
                                            stencil_plan.virtual_plane ||
                                            load_overrides.discard_stencil_load;
            started_with_full_clear = full_clear_depth && full_clear_stencil;
            pass_owns_full_clear =
                started_with_full_clear ||
                (same_depth_stencil_upgrade && depth_surf->last_depth_pass_was_full_clear);
            if (started_with_full_clear) {
                if (depth_surf->last_depth_pass_was_full_clear &&
                    depth_surf->full_clear_dead_store_streak < 32u) {
                    ++depth_surf->full_clear_dead_store_streak;
                }
            } else if (same_depth_stencil_upgrade) {
                // Mid-pass virtual-stencil upgrade on the same render pass is not a cross-pass
                // depth read; keep streak & full-clear ownership intact so full_clear_dontcare
                // can promote (once active, stencil stays on-chip and upgrades do not occur).
            } else if (load_overrides.depth_overwrite_only) {
                if (depth_surf->last_depth_pass_discarded) {
                    clear_after_discard = true;
                }
            } else if (depth_surf->last_depth_pass_was_full_clear) {
                depth_surf->runtime.MarkFullClearDepthRead(depth_surf->addr, depth_surf->width,
                                                           depth_surf->height, 180u);
                depth_surf->full_clear_dead_store_streak = 0u;
            }
            ++depth_surf->depth_pass_count_in_frame;
            if (!depth_needs_clear && !load_overrides.discard_depth_load) {
                depth_surf->depth_loaded_in_frame = true;
                depth_surf->single_pass_clear_streak = 0;
                depth_surf->runtime.MarkPersistentDepth(depth_surf->addr, depth_surf->width,
                                                        depth_surf->height);
                if (depth_surf->is_memoryless) {
                    depth_surf->EnsureMaterialized();
                    depth_tex = depth_surf->Texture();
                    if (color_tex && depth_tex) {
                        const u32 cw = std::max<u32>(1u, static_cast<u32>(color_tex.width) >> color_lvl);
                        const u32 ch = std::max<u32>(1u, static_cast<u32>(color_tex.height) >> color_lvl);
                        const u32 dw = std::max<u32>(1u, static_cast<u32>(depth_tex.width) >> depth_lvl);
                        const u32 dh = std::max<u32>(1u, static_cast<u32>(depth_tex.height) >> depth_lvl);
                        target_w = std::min(cw, dw);
                        target_h = std::min(ch, dh);
                        mismatched_dims = (cw != dw || ch != dh);
                    } else if (depth_tex) {
                        target_w = std::max<u32>(1u, static_cast<u32>(depth_tex.width) >> depth_lvl);
                        target_h = std::max<u32>(1u, static_cast<u32>(depth_tex.height) >> depth_lvl);
                    }
                    has_stencil_att =
                        depth_tex != nil &&
                        depth_tex.pixelFormat == MTLPixelFormatDepth32Float_Stencil8;
                    want_stencil_store =
                        !has_stencil_att || !stencil_plan.virtual_plane || stencil_plan.store;
                }
            }
            full_clear_dontcare =
                started_with_full_clear && !depth_surf->is_memoryless &&
                depth_surf->runtime.IsMemorylessDepthEnabled() &&
                depth_surf->res_scale > 1u && depth_surf->current == Type::Scaled &&
                depth_surf->levels == 1u &&
                depth_surf->texture_type == VideoCore::TextureType::Texture2D &&
                !depth_surf->populated_by_copy &&
                depth_surf->full_clear_dead_store_streak >= 16u &&
                !depth_surf->runtime.IsFullClearDepthRead(depth_surf->addr, depth_surf->width,
                                                          depth_surf->height);
        }
        if (!shadow_rendering && !color_tex && !depth_tex) {
            return;
        }

        MTLPixelFormat color_fmt = MTLPixelFormatInvalid;
        MTLPixelFormat depth_fmt = MTLPixelFormatInvalid;
        MTLPixelFormat stencil_fmt = MTLPixelFormatInvalid;

        const auto fill_descriptor = [&](auto* desc) {
            if (shadow_rendering) {
                // Attachmentless shadow pass: fragment shader writes shadow_buffer [[texture(7)]]
                // via raster_order_group(0), avoiding simultaneous color-attachment/storage hazard.
                desc.renderTargetWidth = target_w;
                desc.renderTargetHeight = target_h;
                desc.defaultRasterSampleCount = 1;
                return;
            }
            if (mismatched_dims) {
                desc.renderTargetWidth = target_w;
                desc.renderTargetHeight = target_h;
            }
            if (color_tex) {
                MTLRenderPassColorAttachmentDescriptor* att = desc.colorAttachments[0];
                att.texture = color_tex;
                att.level = color_lvl;
                att.slice = 0;
                if (color_needs_clear) {
                    const auto cv = color_surf->ConsumePendingClear();
                    color_surf->MarkCopyViewDirty();
                    const double clear_alpha =
                        (color_surf->pixel_format == VideoCore::PixelFormat::RGB565 ||
                         color_surf->pixel_format == VideoCore::PixelFormat::RGB8)
                            ? 1.0
                            : static_cast<double>(cv.color[3]);
                    att.loadAction = MTLLoadActionClear;
                    att.clearColor = MTLClearColorMake(cv.color[0], cv.color[1], cv.color[2],
                                                       clear_alpha);
                } else if (load_overrides.discard_color_load) {
                    const double clear_alpha =
                        (color_surf->pixel_format == VideoCore::PixelFormat::RGB565 ||
                         color_surf->pixel_format == VideoCore::PixelFormat::RGB8)
                            ? 1.0
                            : 0.0;
                    att.loadAction = MTLLoadActionClear;
                    att.clearColor = MTLClearColorMake(0.0, 0.0, 0.0, clear_alpha);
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
                const bool discard_depth_store = is_memoryless || full_clear_dontcare;
                const bool has_stencil =
                    (depth_tex.pixelFormat == MTLPixelFormatDepth32Float_Stencil8);
                const VideoCore::ClearValue dv =
                    depth_needs_clear ? depth_surf->ConsumePendingClear() : VideoCore::ClearValue{};
                if (depth_needs_clear) {
                    depth_surf->MarkCopyViewDirty();
                }

                desc.depthAttachment.texture = depth_tex;
                desc.depthAttachment.level = depth_lvl;
                desc.depthAttachment.slice = 0;
                if (depth_needs_clear) {
                    desc.depthAttachment.loadAction = MTLLoadActionClear;
                    desc.depthAttachment.clearDepth = dv.depth;
                } else if (is_memoryless || load_overrides.discard_depth_load ||
                           clear_after_discard) {
                    desc.depthAttachment.loadAction = MTLLoadActionClear;
                    desc.depthAttachment.clearDepth = 1.0;
                } else {
                    desc.depthAttachment.loadAction = MTLLoadActionLoad;
                }
                desc.depthAttachment.storeAction =
                    discard_depth_store ? MTLStoreActionDontCare : MTLStoreActionStore;
                depth_fmt = depth_tex.pixelFormat;

                if (has_stencil) {
                    desc.stencilAttachment.texture = depth_tex;
                    desc.stencilAttachment.level = depth_lvl;
                    desc.stencilAttachment.slice = 0;
                    if (depth_needs_clear) {
                        desc.stencilAttachment.loadAction = MTLLoadActionClear;
                        desc.stencilAttachment.clearStencil = dv.stencil;
                    } else if (stencil_plan.virtual_plane) {
                        // Virtual stencil: plane holds a uniform clear value, so load as a cheap
                        // on-chip tile clear (zero DRAM read!) and only store if writes occur.
                        desc.stencilAttachment.loadAction = MTLLoadActionClear;
                        desc.stencilAttachment.clearStencil = stencil_plan.value;
                    } else if (is_memoryless || load_overrides.discard_stencil_load ||
                               clear_after_discard) {
                        desc.stencilAttachment.loadAction = MTLLoadActionClear;
                        desc.stencilAttachment.clearStencil = 0;
                    } else {
                        desc.stencilAttachment.loadAction = MTLLoadActionLoad;
                    }
                    desc.stencilAttachment.storeAction =
                        (discard_depth_store || !want_stencil_store) ? MTLStoreActionDontCare
                                                                      : MTLStoreActionStore;
                    stencil_fmt = depth_tex.pixelFormat;
                }
            }
        };

        if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
            if (@available(iOS 26.0, *)) {
                id cb4 = scheduler.CommandBuffer4();
                if (!cb4) {
                    return;
                }
                MTL4RenderPassDescriptor* desc4 = [[MTL4RenderPassDescriptor alloc] init];
                fill_descriptor(desc4);
                id<MTL4RenderCommandEncoder> enc4 =
                    [(id<MTL4CommandBuffer>)cb4 renderCommandEncoderWithDescriptor:desc4];
                if (!enc4) {
                    return;
                }
                enc4.label = shadow_rendering ? @"AzaharMetal.ShadowPass4"
                                              : @"AzaharMetal.PicaPass4";
                scheduler.EmitRenderPassEntryBarrier4(enc4);
                [enc4 setArgumentTable:(id<MTL4ArgumentTable>)scheduler.VsArgTable()
                              atStages:MTLRenderStageVertex];
                [enc4 setArgumentTable:(id<MTL4ArgumentTable>)scheduler.FsArgTable()
                              atStages:MTLRenderStageFragment];
                active_encoder4 = enc4;
                if (color_tex) {
                    scheduler.NoteTextureTouchedInCb4(color_tex);
                }
                if (depth_tex) {
                    scheduler.NoteTextureTouchedInCb4(depth_tex);
                }
            }
#endif
        } else {
            id<MTLCommandBuffer> cmd = scheduler.CommandBuffer();
            if (!cmd) {
                return;
            }
            MTLRenderPassDescriptor* desc = [MTLRenderPassDescriptor renderPassDescriptor];
            fill_descriptor(desc);
            active_encoder = [cmd renderCommandEncoderWithDescriptor:desc];
            if (!active_encoder) {
                return;
            }
            active_encoder.label =
                shadow_rendering ? @"AzaharMetal.ShadowPass" : @"AzaharMetal.PicaPass";
        }

        if (!active_encoder && !active_encoder4) {
            return;
        }
        current_color = color_tex;
        current_depth = depth_tex;
        current_color_level = color_lvl;
        current_depth_level = depth_lvl;
        current_width = std::max<u32>(1u, target_w);
        current_height = std::max<u32>(1u, target_h);
        if (shadow_rendering) {
            if (color_surf_in) {
                color_surf_in->InvalidateUniformClear();
            }
        } else {
            if (color_surf) {
                color_surf->InvalidateUniformClear();
            }
            if (depth_surf) {
                depth_surf->InvalidateUniformClear();
            }
        }
        current_shadow_pass = shadow_rendering;
        current_depth_discarded =
            (depth_surf != nullptr) && (depth_surf->is_memoryless || full_clear_dontcare);
        current_stencil_stored = want_stencil_store || current_depth_discarded;
        if (depth_surf) {
            depth_surf->last_depth_pass_was_full_clear = pass_owns_full_clear;
            depth_surf->last_depth_pass_discarded = current_depth_discarded;
            if (current_depth_discarded) {
                depth_surf->last_full_clear_discard_frame = depth_surf->runtime.CurrentFrame();
            }
        }
        current_color_format = color_fmt;
        current_depth_format = depth_fmt;
        current_stencil_format = stencil_fmt;
        pass_draws = 0;
        kept_open_frames = 0;
        ++pass_generation;

        instance.Metrics().render_passes.fetch_add(1, std::memory_order_relaxed);
        scheduler.MakeDirty(StateFlags::AllDirty);
    }
}

void RenderManager::EndRenderingAndFlushIfMajor() {
    // Submit heavy high-res passes (>=1.5M px) immediately on pass switch so the GPU
    // overlaps the 10x Top Screen 3D pass with Bottom Screen CPU emulation on both
    // Metal 3 and Metal 4 (using >=16 draws on Metal 4 to avoid flushing trivial passes).
    const bool is_m4 = instance.IsMetal4Active();
    const bool flush_major_pass =
        (is_m4 ? (active_encoder4 != nil) : (active_encoder != nil)) && !current_shadow_pass &&
        pass_draws >= (is_m4 ? 16u : 4u) &&
        (static_cast<u64>(current_width) * static_cast<u64>(current_height) >= 1'500'000ULL);
    EndRendering();
    if (flush_major_pass) {
        scheduler.Flush();
    }
}

void RenderManager::EndRendering() {
    if (!active_encoder && !active_encoder4) {
        return;
    }
    id<MTLTexture> closed_depth_tex = current_depth;
    const u32 closed_pass_draws = pass_draws;
    @autoreleasepool {
        if (active_encoder4) {
#if RB_HAS_METAL4_SDK
            if (@available(iOS 26.0, *)) {
                const auto t0 = std::chrono::steady_clock::now();
                [(id<MTL4RenderCommandEncoder>)active_encoder4 endEncoding];
                const auto dt_ns = static_cast<u64>(
                    std::chrono::duration_cast<std::chrono::nanoseconds>(
                        std::chrono::steady_clock::now() - t0)
                        .count());
                instance.Metrics().flush_end_enc_ns.fetch_add(dt_ns, std::memory_order_relaxed);
            }
#endif
            active_encoder4 = nil;
            scheduler.MarkRenderWrite4();
        }
        if (active_encoder) {
            const auto t0 = std::chrono::steady_clock::now();
            [active_encoder endEncoding];
            const auto dt_ns = static_cast<u64>(
                std::chrono::duration_cast<std::chrono::nanoseconds>(
                    std::chrono::steady_clock::now() - t0)
                    .count());
            instance.Metrics().flush_end_enc_ns.fetch_add(dt_ns, std::memory_order_relaxed);
            active_encoder = nil;
        }
        current_color = nil;
        current_depth = nil;
        current_color_level = 0;
        current_depth_level = 0;
        current_width = 1;
        current_height = 1;
        current_shadow_pass = false;
        current_stencil_stored = true;
        current_depth_discarded = false;
        current_color_format = MTLPixelFormatInvalid;
        current_depth_format = MTLPixelFormatInvalid;
        current_stencil_format = MTLPixelFormatInvalid;
        pass_draws = 0;
        kept_open_frames = 0;
        // Mark that this uncommitted command buffer now contains a completed prior render pass,
        // so PresentWithoutEndingPass() can never present ahead of this pass's writes.
        scheduler.NoteNonPassCommand();
        scheduler.MakeDirty(StateFlags::AllDirty);
    }
    last_closed_depth_tex = (closed_pass_draws > 0) ? closed_depth_tex : nil;
    if (on_end_rendering && !in_end_rendering_callback) {
        in_end_rendering_callback = true;
        SCOPE_EXIT({
            last_closed_depth_tex = nil;
            in_end_rendering_callback = false;
        });
        const auto t_cb0 = std::chrono::steady_clock::now();
        on_end_rendering();
        const auto cb_ns = static_cast<u64>(
            std::chrono::duration_cast<std::chrono::nanoseconds>(
                std::chrono::steady_clock::now() - t_cb0)
                .count());
        instance.Metrics().flush_on_end_ns.fetch_add(cb_ns, std::memory_order_relaxed);
    }
    last_closed_depth_tex = nil;
}

} // namespace Metal
