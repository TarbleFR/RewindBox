// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <chrono>
#include <cstdio>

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

void RenderManager::TickProbeFrame(u64 frame) noexcept {
    if (frame >= 128u && (frame % 128u) == 0u && probe_frames_emitted < 16u) {
        probe_active = true;
        probe_frame = frame;
        probe_pass_idx = 0u;
        ++probe_frames_emitted;
    } else {
        probe_active = false;
    }
}

void RenderManager::NoteProbeDraw(u32 vtx, bool bl_raw, bool bl_eff, bool at_raw, bool at_eff,
                                  bool zwr, bool sh2, bool fbc, const char* d0_summary,
                                  const char* bl0_summary) noexcept {
    if (!probe_active) {
        return;
    }
    ++probe_pass.drw;
    probe_pass.vtx += vtx;
    if (bl_raw) ++probe_pass.bl_raw;
    if (bl_eff) ++probe_pass.bl_eff;
    if (at_raw) ++probe_pass.at_raw;
    if (at_eff) ++probe_pass.at_eff;
    if (zwr) ++probe_pass.zwr;
    if (sh2) ++probe_pass.sh2;
    if (fbc) ++probe_pass.fbc;
    if (!probe_pass.has_d0 && d0_summary != nullptr) {
        probe_pass.has_d0 = true;
        std::snprintf(probe_pass.d0_summary, sizeof(probe_pass.d0_summary), "%s", d0_summary);
    } else if (bl_eff && !probe_pass.has_bl0 && bl0_summary != nullptr) {
        probe_pass.has_bl0 = true;
        std::snprintf(probe_pass.bl0_summary, sizeof(probe_pass.bl0_summary), "%s", bl0_summary);
    }
}

void RenderManager::BeginRendering(const Framebuffer* framebuffer, Surface* color_surf_in,
                                   Surface* depth_surf_in, Common::Rectangle<u32>,
                                   bool shadow_rendering, const StencilPlan& stencil_plan,
                                   bool keep_open_depth) {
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
    // stencil and depth is preserved via Store/Load).
    const bool stencil_needs_upgrade = has_stencil_att && want_stencil_store && !current_stencil_stored;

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

    @autoreleasepool {
        if (depth_surf) {
            depth_surf->ClearPreStagedDepth();
            depth_surf->last_used_frame = depth_surf->runtime.CurrentFrame();
        }
        if (color_surf) {
            color_surf->last_used_frame = color_surf->runtime.CurrentFrame();
        }
        // Only count a new render pass after the fast-path merge above returns!
        if (depth_surf) {
            ++depth_surf->depth_pass_count_in_frame;
            if (!depth_needs_clear) {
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
        }
        if (!shadow_rendering && !color_tex && !depth_tex) {
            return;
        }

        MTLPixelFormat color_fmt = MTLPixelFormatInvalid;
        MTLPixelFormat depth_fmt = MTLPixelFormatInvalid;
        MTLPixelFormat stencil_fmt = MTLPixelFormatInvalid;
        char p_c_ls[3] = {'-', '-', '\0'};
        char p_d_ls[3] = {'-', '-', '\0'};
        char p_s_ls[3] = {'-', '-', '\0'};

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
                } else {
                    att.loadAction = MTLLoadActionLoad;
                }
                att.storeAction = (color_tex.storageMode == MTLStorageModeMemoryless)
                                      ? MTLStoreActionDontCare
                                      : MTLStoreActionStore;
                color_fmt = color_tex.pixelFormat;
                if (probe_active) {
                    p_c_ls[0] = (att.loadAction == MTLLoadActionClear) ? 'C' : 'L';
                    p_c_ls[1] = (att.storeAction == MTLStoreActionStore) ? 'S' : '-';
                }
            }

            if (depth_tex) {
                const bool is_memoryless = (depth_tex.storageMode == MTLStorageModeMemoryless);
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
                } else if (is_memoryless) {
                    desc.depthAttachment.loadAction = MTLLoadActionClear;
                    desc.depthAttachment.clearDepth = 1.0;
                } else {
                    desc.depthAttachment.loadAction = MTLLoadActionLoad;
                }
                desc.depthAttachment.storeAction =
                    is_memoryless ? MTLStoreActionDontCare : MTLStoreActionStore;
                depth_fmt = depth_tex.pixelFormat;
                if (probe_active) {
                    p_d_ls[0] = (desc.depthAttachment.loadAction == MTLLoadActionClear) ? 'C' : 'L';
                    p_d_ls[1] =
                        (desc.depthAttachment.storeAction == MTLStoreActionStore) ? 'S' : '-';
                }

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
                    } else if (is_memoryless) {
                        desc.stencilAttachment.loadAction = MTLLoadActionClear;
                        desc.stencilAttachment.clearStencil = 0;
                    } else {
                        desc.stencilAttachment.loadAction = MTLLoadActionLoad;
                    }
                    desc.stencilAttachment.storeAction =
                        (is_memoryless || !want_stencil_store) ? MTLStoreActionDontCare
                                                               : MTLStoreActionStore;
                    stencil_fmt = depth_tex.pixelFormat;
                    if (probe_active) {
                        p_s_ls[0] =
                            (desc.stencilAttachment.loadAction == MTLLoadActionClear) ? 'C' : 'L';
                        p_s_ls[1] =
                            (desc.stencilAttachment.storeAction == MTLStoreActionStore) ? 'S' : '-';
                    }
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
        current_shadow_pass = shadow_rendering;
        current_stencil_stored = want_stencil_store;
        current_color_format = color_fmt;
        current_depth_format = depth_fmt;
        current_stencil_format = stencil_fmt;
        pass_draws = 0;
        kept_open_frames = 0;
        ++pass_generation;
        if (probe_active) {
            probe_pass = PassProbeState{};
            probe_pass.frame = probe_frame;
            probe_pass.pass_idx = probe_pass_idx++;
            probe_pass.w = current_width;
            probe_pass.h = current_height;
            probe_pass.shadow = shadow_rendering;
            probe_pass.c_ls[0] = p_c_ls[0];
            probe_pass.c_ls[1] = p_c_ls[1];
            probe_pass.d_ls[0] = p_d_ls[0];
            probe_pass.d_ls[1] = p_d_ls[1];
            probe_pass.s_ls[0] = p_s_ls[0];
            probe_pass.s_ls[1] = p_s_ls[1];
        }

        instance.Metrics().render_passes.fetch_add(1, std::memory_order_relaxed);
        scheduler.MakeDirty(StateFlags::AllDirty);
    }
}

void RenderManager::EndRendering() {
    if (!active_encoder && !active_encoder4) {
        return;
    }
    id<MTLTexture> closed_depth_tex = current_depth;
    const u32 closed_pass_draws = pass_draws;
    char probe_line[640]{};
    bool emit_probe = false;
    if (probe_active && probe_pass.drw > 0) {
        emit_probe = true;
        std::snprintf(
            probe_line, sizeof(probe_line),
            "f=%llu p=%u %s %ux%u C:%s D:%s S:%s drw=%u vtx=%u bl=%u/%u at=%u/%u zwr=%u sh2=%u "
            "fbc=%u d0=[%s]%s%s%s",
            static_cast<unsigned long long>(probe_pass.frame), probe_pass.pass_idx,
            probe_pass.shadow ? "sh" : "rp", probe_pass.w, probe_pass.h, probe_pass.c_ls,
            probe_pass.d_ls, probe_pass.s_ls, probe_pass.drw, probe_pass.vtx, probe_pass.bl_eff,
            probe_pass.bl_raw, probe_pass.at_eff, probe_pass.at_raw, probe_pass.zwr,
            probe_pass.sh2, probe_pass.fbc, probe_pass.d0_summary,
            probe_pass.has_bl0 ? " bl0=[" : "", probe_pass.has_bl0 ? probe_pass.bl0_summary : "",
            probe_pass.has_bl0 ? "]" : "");
        probe_pass.drw = 0;
    }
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
    if (emit_probe) {
        instance.EmitDiagnostic("rb-metal-pica-probe", probe_line);
    }
}

} // namespace Metal
