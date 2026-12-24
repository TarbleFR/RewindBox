// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <chrono>
#include <cstdio>
#include <string>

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

void RenderManager::TickProbeFrame(u64 frame_idx) noexcept {
    const u32 prev_passes = frame_passes_seen;
    const u32 prev_shw = frame_shw_draws;
    const u32 prev_total = frame_total_draws;
    frame_passes_seen = 0u;
    frame_shw_draws = 0u;
    frame_total_draws = 0u;

    // 30 FPS games run on a 60 Hz TickFrame cadence: empty duplicate frames emit 0 passes.
    // Keep the probe armed across empty frames so it captures the next real rendered frame.
    if (probe_active) {
        if (probe_pass_idx == 0u && !probe_pass_open) {
            probe_frame = frame_idx;
            return;
        }
        if (probe_pass_idx > 0u) {
            if (probe_active_bucket == 2u) {
                probe_last_ep1_frame = frame_idx;
            } else if (probe_active_bucket == 3u) {
                probe_last_deck_frame = frame_idx;
            }
            probe_active = false;
            probe_timed = false;
            probe_pass_open = false;
            probe_has_d0 = false;
            probe_pass_idx = 0u;
            probe_active_bucket = 0u;
        } else {
            return;
        }
    }

    probe_active = false;
    probe_timed = false;
    probe_pass_open = false;
    probe_has_d0 = false;
    probe_pass_idx = 0u;
    probe_active_bucket = 0u;
    probe_frame = frame_idx;

    if (probe_boot_logged < 1u && frame_idx >= 180u && prev_total > 0u) {
        probe_active = true;
        probe_timed = false;
        probe_active_bucket = 1u;
        ++probe_boot_logged;
    } else if (probe_ep1_logged < 8u && prev_shw == 0u && prev_passes >= 14u &&
               prev_total >= 40u &&
               (probe_ep1_logged == 0u || frame_idx >= probe_last_ep1_frame + 300u)) {
        probe_active = true;
        probe_active_bucket = 2u;
        ++probe_ep1_logged;
        probe_last_ep1_frame = frame_idx;
        probe_timed = ((probe_ep1_logged % 2u) == 0u);
    } else if (probe_deck_logged < 24u && prev_shw >= 5u &&
               (probe_deck_logged == 0u || frame_idx >= probe_last_deck_frame + 600u)) {
        probe_active = true;
        probe_active_bucket = 3u;
        ++probe_deck_logged;
        probe_last_deck_frame = frame_idx;
        probe_timed = ((probe_deck_logged % 2u) == 0u);
    }
}

void RenderManager::NoteProbeDraw(u32 vtx, bool bl_raw, bool bl_eff, bool at_raw, bool at_eff,
                                  bool zwr, bool sh2, bool cube, bool fog, bool color_sampled,
                                  bool feedback_swapped, const char* d0_str,
                                  const char* fswap_fail_str) noexcept {
    if (!probe_active || !probe_pass_open) {
        return;
    }
    ++probe_drw;
    probe_vtx += vtx;
    if (bl_raw) ++probe_bl_raw;
    if (bl_eff) ++probe_bl_eff;
    if (at_raw) ++probe_at_raw;
    if (at_eff) ++probe_at_eff;
    if (zwr) ++probe_zwr;
    if (sh2) ++probe_sh2;
    if (cube) ++probe_cube;
    if (fog) ++probe_fog;
    if (color_sampled) ++probe_fbc;
    if (feedback_swapped) ++probe_fswap;
    if (!probe_has_d0 && d0_str && d0_str[0] != '\0') {
        probe_d0_str = d0_str;
        probe_has_d0 = true;
    }
    if (probe_fswap_fail_str.empty() && fswap_fail_str && fswap_fail_str[0] != '\0') {
        probe_fswap_fail_str = fswap_fail_str;
    }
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
        }
        if (!shadow_rendering && !color_tex && !depth_tex) {
            return;
        }

        MTLPixelFormat color_fmt = MTLPixelFormatInvalid;
        MTLPixelFormat depth_fmt = MTLPixelFormatInvalid;
        MTLPixelFormat stencil_fmt = MTLPixelFormatInvalid;
        const char* p_c_ls = "--";
        const char* p_d_ls = "--";
        const char* p_s_ls = "--";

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
                const bool c_clear = (att.loadAction == MTLLoadActionClear);
                const bool c_store = (att.storeAction == MTLStoreActionStore);
                p_c_ls = c_clear ? (c_store ? "CS" : "CD") : (c_store ? "LS" : "LD");
                color_fmt = color_tex.pixelFormat;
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
                } else if (is_memoryless || load_overrides.discard_depth_load) {
                    desc.depthAttachment.loadAction = MTLLoadActionClear;
                    desc.depthAttachment.clearDepth = 1.0;
                } else {
                    desc.depthAttachment.loadAction = MTLLoadActionLoad;
                }
                desc.depthAttachment.storeAction =
                    is_memoryless ? MTLStoreActionDontCare : MTLStoreActionStore;
                const bool d_clear = (desc.depthAttachment.loadAction == MTLLoadActionClear);
                const bool d_store = (desc.depthAttachment.storeAction == MTLStoreActionStore);
                p_d_ls = is_memoryless ? "CM"
                                       : (d_clear ? (d_store ? "CS" : "CD")
                                                  : (d_store ? "LS" : "LD"));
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
                    } else if (is_memoryless || load_overrides.discard_stencil_load) {
                        desc.stencilAttachment.loadAction = MTLLoadActionClear;
                        desc.stencilAttachment.clearStencil = 0;
                    } else {
                        desc.stencilAttachment.loadAction = MTLLoadActionLoad;
                    }
                    desc.stencilAttachment.storeAction =
                        (is_memoryless || !want_stencil_store) ? MTLStoreActionDontCare
                                                               : MTLStoreActionStore;
                    const bool s_clear = (desc.stencilAttachment.loadAction == MTLLoadActionClear);
                    const bool s_store = (desc.stencilAttachment.storeAction == MTLStoreActionStore);
                    p_s_ls = s_clear ? (s_store ? "CS" : "CD") : (s_store ? "LS" : "LD");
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
        current_shadow_pass = shadow_rendering;
        current_stencil_stored = want_stencil_store;
        current_color_format = color_fmt;
        current_depth_format = depth_fmt;
        current_stencil_format = stencil_fmt;
        pass_draws = 0;
        kept_open_frames = 0;
        ++pass_generation;
        ++frame_passes_seen;
        if (probe_active) {
            probe_pass_open = true;
            probe_shadow = shadow_rendering;
            probe_w = std::max<u32>(1u, target_w);
            probe_h = std::max<u32>(1u, target_h);
            probe_c_addr = color_surf_in ? color_surf_in->addr : 0u;
            probe_d_addr = depth_surf ? depth_surf->addr : 0u;
            probe_c_upad = color_surf_in ? color_surf_in->has_upper_pad_write : false;
            probe_c_upad_site = color_surf_in ? color_surf_in->upper_pad_site : "none";
            probe_c_upad_top = color_surf_in ? color_surf_in->upper_pad_rect_top : 0u;
            probe_c_pin = color_surf_in ? color_surf_in->IsPinned() : false;
            probe_c_ls = p_c_ls;
            probe_d_ls = p_d_ls;
            probe_s_ls = p_s_ls;
            probe_drw = 0u;
            probe_vtx = 0u;
            probe_bl_raw = 0u;
            probe_bl_eff = 0u;
            probe_at_raw = 0u;
            probe_at_eff = 0u;
            probe_zwr = 0u;
            probe_sh2 = 0u;
            probe_cube = 0u;
            probe_fog = 0u;
            probe_fbc = 0u;
            probe_fswap = 0u;
            probe_has_d0 = false;
            probe_d0_str.clear();
            probe_fswap_fail_str.clear();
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
    bool do_timed_flush = false;
    if (probe_active && probe_pass_open) {
        char buf[640]{};
        const u32 p_idx = probe_pass_idx++;
        probe_pass_open = false;
        std::snprintf(buf, sizeof(buf),
                      "f=%llu p=%u %s %ux%u C:%s D:%s S:%s addr=0x%x/0x%x upad=%d(%s:%u) pin=%d "
                      "drw=%u vtx=%u bl=%u/%u at=%u/%u zwr=%u sh2=%u cube=%u fog=%u "
                      "fbc=%u fswap=%u timed=%d",
                      static_cast<unsigned long long>(probe_frame), p_idx,
                      probe_shadow ? "SHADOW" : "rp", probe_w, probe_h, probe_c_ls, probe_d_ls,
                      probe_s_ls, probe_c_addr, probe_d_addr, probe_c_upad ? 1 : 0,
                      probe_c_upad_site ? probe_c_upad_site : "none", probe_c_upad_top,
                      probe_c_pin ? 1 : 0, probe_drw, probe_vtx, probe_bl_eff, probe_bl_raw,
                      probe_at_eff, probe_at_raw, probe_zwr, probe_sh2, probe_cube, probe_fog,
                      probe_fbc, probe_fswap, probe_timed ? 1 : 0);
        std::string line = buf;
        if (!probe_fswap_fail_str.empty()) {
            line += " fswap_fail=";
            line += probe_fswap_fail_str;
        }
        if (!probe_d0_str.empty()) {
            line += " d0=[";
            line += probe_d0_str;
            line += "]";
        }
        instance.EmitDiagnostic("rb-metal-pica-probe", line);
        if (probe_timed && instance.IsMetal4Active()) {
            char tbuf[256]{};
            std::snprintf(tbuf, sizeof(tbuf),
                          "f=%llu p=%u %s %ux%u C:%s D:%s drw=%u addr=0x%x sh2=%u cube=%u fog=%u",
                          static_cast<unsigned long long>(probe_frame), p_idx,
                          probe_shadow ? "SHADOW" : "rp", probe_w, probe_h, probe_c_ls,
                          probe_d_ls, probe_drw, probe_c_addr, probe_sh2, probe_cube, probe_fog);
            scheduler.SetNextCommitProbeTag4(tbuf);
            do_timed_flush = !scheduler.IsSubmitting() && !in_end_rendering_callback;
        }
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
    if (do_timed_flush) {
        scheduler.Flush();
    }
}

} // namespace Metal
