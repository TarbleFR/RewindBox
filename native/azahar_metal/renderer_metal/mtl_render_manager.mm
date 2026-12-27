// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <chrono>
#include <utility>

#include <fmt/format.h>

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

namespace {

constexpr u32 AlignUp32(u32 v, u32 cap) noexcept {
    return std::min<u32>(cap, (v + 31u) & ~31u);
}

constexpr u32 QuantizeKey128(u32 v) noexcept {
    return (v + 127u) & ~127u;
}

std::pair<u32, u32> MinActiveExtentForDiscardDepth(const Surface* s, u32 full_w,
                                                   u32 full_h) noexcept {
    if (s && !s->IsCustom() && !s->has_upper_pad_write && s->levels == 1u &&
        s->texture_type == VideoCore::TextureType::Texture2D) {
        if (s->width == 256u && s->height == 512u) {
            return {std::min(full_w, 240u * s->res_scale), std::min(full_h, 400u * s->res_scale)};
        }
        if (s->width == 128u && s->height == 256u) {
            return {std::min(full_w, 120u * s->res_scale), std::min(full_h, 200u * s->res_scale)};
        }
    }
    return {full_w, full_h};
}

} // namespace

int RenderManager::FindOrCreateTrimEntry(u32 color_addr, u32 depth_addr, u16 color_lvl,
                                         u16 depth_lvl, u32 full_w, u32 full_h, u32 first_key_r,
                                         u32 first_key_t) noexcept {
    const u64 gen = ++trim_use_gen;
    int free_idx = -1;
    int lru_idx = 0;
    u64 lru_gen = trim_history[0].last_use_gen;
    for (u32 i = 0; i < kTrimHistorySize; ++i) {
        TrimEntry& e = trim_history[i];
        if (e.full_w == 0u) {
            if (free_idx < 0) {
                free_idx = static_cast<int>(i);
            }
            continue;
        }
        if (e.color_addr == color_addr && e.depth_addr == depth_addr &&
            e.color_level == color_lvl && e.depth_level == depth_lvl && e.full_w == full_w &&
            e.full_h == full_h && e.first_key_r == first_key_r && e.first_key_t == first_key_t) {
            e.last_use_gen = gen;
            return static_cast<int>(i);
        }
        if (e.last_use_gen < lru_gen) {
            lru_gen = e.last_use_gen;
            lru_idx = static_cast<int>(i);
        }
    }
    const int dst_idx = (free_idx >= 0) ? free_idx : lru_idx;
    trim_history[dst_idx] = TrimEntry{
        .color_addr = color_addr,
        .depth_addr = depth_addr,
        .color_level = color_lvl,
        .depth_level = depth_lvl,
        .full_w = full_w,
        .full_h = full_h,
        .first_key_r = first_key_r,
        .first_key_t = first_key_t,
        .last_use_gen = gen,
    };
    return dst_idx;
}

void RenderManager::BeginRendering(const Framebuffer* framebuffer, Surface* color_surf_in,
                                   Surface* depth_surf_in, Common::Rectangle<u32> draw_scissor,
                                   bool shadow_rendering, const StencilPlan& stencil_plan,
                                   bool keep_open_depth, const PassLoadOverrides& load_overrides,
                                   id<MTLTexture> const* initial_reads, u32 initial_read_count) {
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

    u32 full_w = 0;
    u32 full_h = 0;
    bool mismatched_dims = false;
    if (shadow_rendering) {
        full_w = std::max<u32>(1u, framebuffer->Width());
        full_h = std::max<u32>(1u, framebuffer->Height());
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
        full_w = std::min(cw, dw);
        full_h = std::min(ch, dh);
        mismatched_dims = (cw != dw || ch != dh);
    } else if (color_tex) {
        full_w = std::max<u32>(1u, static_cast<u32>(color_tex.width) >> color_lvl);
        full_h = std::max<u32>(1u, static_cast<u32>(color_tex.height) >> color_lvl);
    } else if (depth_tex) {
        full_w = std::max<u32>(1u, static_cast<u32>(depth_tex.width) >> depth_lvl);
        full_h = std::max<u32>(1u, static_cast<u32>(depth_tex.height) >> depth_lvl);
    }

    const u32 draw_r =
        (!shadow_rendering && full_w > 0u)
            ? std::clamp<u32>(std::max(draw_scissor.left, draw_scissor.right), 1u, full_w)
            : full_w;
    const u32 draw_t =
        (!shadow_rendering && full_h > 0u)
            ? std::clamp<u32>(std::max(draw_scissor.bottom, draw_scissor.top), 1u, full_h)
            : full_h;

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
    // and neither a pending clear, a virtual-stencil upgrade, nor a trim expansion requires
    // starting a fresh pass!
    // When `keep_open_depth` is set (depth/stencil test & write all disabled on the same color
    // target), keep the open pass's depth attachment bound untouched to avoid splitting TBDR passes.
    const bool depth_matches =
        (keep_open_depth && !shadow_rendering && depth_tex == nil && current_depth != nil) ||
        (current_depth == depth_tex && current_depth_level == depth_lvl);
    const bool same_open_targets =
        (active_encoder || active_encoder4) && current_shadow_pass == shadow_rendering &&
        current_color == color_tex && current_color_level == color_lvl && depth_matches &&
        (!shadow_rendering || (current_width == full_w && current_height == full_h)) &&
        !color_needs_clear && !depth_needs_clear && !stencil_needs_upgrade;
    const bool fits_current_trim =
        !current_trimmed || (draw_r <= current_width && draw_t <= current_height);
    if (same_open_targets && fits_current_trim) {
        if (!shadow_rendering) {
            if (color_surf) {
                color_surf->NoteColorDrawExtent(draw_r, draw_t, current_full_w, current_full_h);
            }
            pass_max_r = std::max(pass_max_r, draw_r);
            pass_max_t = std::max(pass_max_t, draw_t);
        }
        return;
    }

    const bool same_pass_trim_split = same_open_targets && !shadow_rendering && !fits_current_trim;
    if (same_pass_trim_split) {
        if (active_trim_idx >= 0 && active_trim_idx < static_cast<int>(kTrimHistorySize)) {
            TrimEntry& e = trim_history[active_trim_idx];
            e.width = std::max(e.width, current_full_w);
            e.height = std::max(e.height, current_full_h);
            e.stable_count = 0u;
            e.shrink_streak = 0u;
            e.shrink_max_w = 0u;
            e.shrink_max_h = 0u;
        }
        trim_split_aborted = true;
        if (current_depth_discarded && depth_surf) {
            depth_surf->runtime.MarkFullClearDepthRead(depth_surf->addr, depth_surf->width,
                                                       depth_surf->height, 180u);
            depth_surf->full_clear_dead_store_streak = 0u;
        }
    }

    PassLoadOverrides eff_overrides = load_overrides;
    if (same_pass_trim_split) {
        eff_overrides.discard_color_load = false;
        eff_overrides.discard_depth_load = false;
        eff_overrides.discard_stencil_load = false;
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
            const bool full_clear_depth = depth_needs_clear || eff_overrides.discard_depth_load;
            const bool full_clear_stencil = !has_stencil_att || depth_needs_clear ||
                                            stencil_plan.virtual_plane ||
                                            eff_overrides.discard_stencil_load;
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
            } else if (eff_overrides.depth_overwrite_only) {
                pass_owns_full_clear = true;
                if (depth_surf->last_depth_pass_discarded) {
                    clear_after_discard = true;
                }
            } else if (depth_surf->last_depth_pass_was_full_clear) {
                depth_surf->runtime.MarkFullClearDepthRead(depth_surf->addr, depth_surf->width,
                                                           depth_surf->height, 180u);
                depth_surf->full_clear_dead_store_streak = 0u;
            }
            ++depth_surf->depth_pass_count_in_frame;
            if (!depth_needs_clear && !eff_overrides.discard_depth_load) {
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
                        full_w = std::min(cw, dw);
                        full_h = std::min(ch, dh);
                        mismatched_dims = (cw != dw || ch != dh);
                    } else if (depth_tex) {
                        full_w = std::max<u32>(1u, static_cast<u32>(depth_tex.width) >> depth_lvl);
                        full_h = std::max<u32>(1u, static_cast<u32>(depth_tex.height) >> depth_lvl);
                    }
                    has_stencil_att =
                        depth_tex != nil &&
                        depth_tex.pixelFormat == MTLPixelFormatDepth32Float_Stencil8;
                    want_stencil_store =
                        !has_stencil_att || !stencil_plan.virtual_plane || stencil_plan.store;
                }
            }
            const bool depth_cleared_on_load = started_with_full_clear || clear_after_discard;
            full_clear_dontcare =
                depth_cleared_on_load && !depth_surf->is_memoryless &&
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

        const u32 clamped_draw_r =
            (!shadow_rendering && full_w > 0u) ? std::min(draw_r, full_w) : full_w;
        const u32 clamped_draw_t =
            (!shadow_rendering && full_h > 0u) ? std::min(draw_t, full_h) : full_h;
        const bool discard_depth_store_plan =
            (depth_tex != nil) &&
            ((depth_tex.storageMode == MTLStorageModeMemoryless) || full_clear_dontcare);

        std::array<f32, 4> eff_color_clear{0.0f, 0.0f, 0.0f, 1.0f};
        if (!shadow_rendering && color_surf && color_needs_clear) {
            const auto& cv = color_surf->PendingClearValue();
            eff_color_clear = {
                cv.color[0],
                cv.color[1],
                cv.color[2],
                (color_surf->pixel_format == VideoCore::PixelFormat::RGB565 ||
                 color_surf->pixel_format == VideoCore::PixelFormat::RGB8)
                    ? 1.0f
                    : cv.color[3],
            };
        }

        u32 target_w = full_w;
        u32 target_h = full_h;
        bool is_trimmed = false;
        bool color_outer_pad_clean = false;
        int trim_idx = -1;
        const bool trim_candidate =
            !shadow_rendering && !same_pass_trim_split && !same_depth_stencil_upgrade &&
            full_w >= 256u && full_h >= 256u &&
            !(stencil_plan.virtual_plane && stencil_plan.store);
        if (trim_candidate) {
            u32 req_clear_w = 0u;
            u32 req_clear_h = 0u;
            if (color_needs_clear) {
                const u32 cw = color_surf->PendingClearWidth();
                const u32 ch = color_surf->PendingClearHeight();
                if (cw == 0u || ch == 0u) {
                    u32 pad_w = 0u;
                    u32 pad_h = 0u;
                    if (color_surf->IsOuterPadCleanForClear(eff_color_clear, full_w, full_h, pad_w,
                                                            pad_h)) {
                        color_outer_pad_clean = true;
                        req_clear_w = std::max(req_clear_w, pad_w);
                        req_clear_h = std::max(req_clear_h, pad_h);
                    } else {
                        req_clear_w = full_w;
                        req_clear_h = full_h;
                    }
                } else {
                    req_clear_w = std::max(req_clear_w, std::min(cw, full_w));
                    req_clear_h = std::max(req_clear_h, std::min(ch, full_h));
                }
            }
            if (depth_needs_clear) {
                if (!discard_depth_store_plan) {
                    const u32 dw = depth_surf->PendingClearWidth();
                    const u32 dh = depth_surf->PendingClearHeight();
                    if (dw == 0u || dh == 0u) {
                        req_clear_w = full_w;
                        req_clear_h = full_h;
                    } else {
                        req_clear_w = std::max(req_clear_w, std::min(dw, full_w));
                        req_clear_h = std::max(req_clear_h, std::min(dh, full_h));
                    }
                } else {
                    const auto [min_dw, min_dh] =
                        MinActiveExtentForDiscardDepth(depth_surf, full_w, full_h);
                    req_clear_w = std::max(req_clear_w, min_dw);
                    req_clear_h = std::max(req_clear_h, min_dh);
                }
            }
            const u32 color_addr = color_surf ? static_cast<u32>(color_surf->addr) : 0u;
            const u32 depth_addr = depth_surf ? static_cast<u32>(depth_surf->addr) : 0u;
            trim_idx = FindOrCreateTrimEntry(color_addr, depth_addr,
                                             static_cast<u16>(color_lvl),
                                             static_cast<u16>(depth_lvl), full_w, full_h,
                                             QuantizeKey128(clamped_draw_r),
                                             QuantizeKey128(clamped_draw_t));
            const TrimEntry& e = trim_history[trim_idx];
            const u32 min_stable = discard_depth_store_plan ? 4u : 2u;
            if (e.stable_count >= min_stable) {
                const u32 tw = AlignUp32(std::max({e.width, clamped_draw_r, req_clear_w}), full_w);
                const u32 th = AlignUp32(std::max({e.height, clamped_draw_t, req_clear_h}), full_h);
                if (tw < full_w || th < full_h) {
                    target_w = tw;
                    target_h = th;
                    is_trimmed = true;
                }
            }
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
            if (mismatched_dims || is_trimmed) {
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
                } else if (eff_overrides.discard_color_load) {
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
                } else if (is_memoryless || eff_overrides.discard_depth_load ||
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
                    } else if (is_memoryless || eff_overrides.discard_stencil_load ||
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

        id<MTLTexture> shadow_tex =
            (shadow_rendering && color_surf_in) ? color_surf_in->Texture() : nil;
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
                std::array<id<MTLTexture>, 2> pass_writes{};
                u32 pass_write_count = 0;
                if (shadow_rendering) {
                    if (shadow_tex) {
                        pass_writes[pass_write_count++] = shadow_tex;
                    }
                } else {
                    if (color_tex) {
                        pass_writes[pass_write_count++] = color_tex;
                    }
                    if (depth_tex) {
                        pass_writes[pass_write_count++] = depth_tex;
                    }
                }
                scheduler.EmitRenderPassEntryBarrier4(enc4, pass_writes.data(), pass_write_count,
                                                      initial_reads, initial_read_count);
                [enc4 setArgumentTable:(id<MTL4ArgumentTable>)scheduler.VsArgTable()
                              atStages:MTLRenderStageVertex];
                [enc4 setArgumentTable:(id<MTL4ArgumentTable>)scheduler.FsArgTable()
                              atStages:MTLRenderStageFragment];
                active_encoder4 = enc4;
                if (shadow_tex) {
                    scheduler.NoteTextureTouchedInCb4(shadow_tex);
                }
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
        current_shadow_tex = shadow_tex;
        current_color_level = color_lvl;
        current_depth_level = depth_lvl;
        current_width = std::max<u32>(1u, target_w);
        current_height = std::max<u32>(1u, target_h);
        current_full_w = std::max<u32>(1u, full_w);
        current_full_h = std::max<u32>(1u, full_h);
        current_trimmed = is_trimmed;
        active_trim_idx = trim_idx;
        pass_max_r = clamped_draw_r;
        pass_max_t = clamped_draw_t;
        trim_split_aborted = false;
        if (shadow_rendering) {
            if (color_surf_in) {
                color_surf_in->InvalidateUniformClear();
                color_surf_in->InvalidateUploadedAlpha();
            }
        } else {
            if (color_surf) {
                color_surf->InvalidateUniformClear();
                color_surf->InvalidateUploadedAlpha();
                if (color_needs_clear) {
                    if ((!is_trimmed && target_w == full_w && target_h == full_h) ||
                        color_outer_pad_clean) {
                        color_surf->MarkOuterPadClear(eff_color_clear, clamped_draw_r,
                                                      clamped_draw_t, full_w, full_h);
                    } else {
                        color_surf->NoteColorDrawExtent(std::max(clamped_draw_r, target_w),
                                                        std::max(clamped_draw_t, target_h), full_w,
                                                        full_h);
                    }
                } else if (eff_overrides.discard_color_load) {
                    if (!is_trimmed) {
                        color_surf->InvalidateOuterPadClear();
                    } else {
                        color_surf->NoteColorDrawExtent(std::max(clamped_draw_r, target_w),
                                                        std::max(clamped_draw_t, target_h), full_w,
                                                        full_h);
                    }
                } else {
                    color_surf->NoteColorDrawExtent(clamped_draw_r, clamped_draw_t, full_w, full_h);
                }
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

        // Temporary rc89 zero-flush pass layout dump (remove cleanly after next iPhone capture).
        if (!dump_done_title || !dump_done_game) {
            const u64 rf = color_surf
                               ? color_surf->runtime.CurrentFrame()
                               : (color_surf_in ? color_surf_in->runtime.CurrentFrame()
                                                : (depth_surf ? depth_surf->runtime.CurrentFrame()
                                                              : 0u));
            if (rf != dump_cur_frame) {
                if (dump_active_bucket == 1u) {
                    dump_done_title = true;
                } else if (dump_active_bucket == 2u) {
                    dump_done_game = true;
                }
                dump_active_bucket = 0u;
                dump_emitted_in_frame = 0u;
                if (rf >= 300u) {
                    if (!dump_done_title && dump_cur_frame_passes >= 15u &&
                        dump_cur_frame_draws >= 200u) {
                        dump_active_bucket = 1u;
                    } else if (!dump_done_game && dump_cur_frame_passes >= 5u &&
                               dump_cur_frame_passes <= 12u && dump_cur_frame_draws >= 50u) {
                        dump_active_bucket = 2u;
                    }
                }
                dump_cur_frame = rf;
                dump_cur_frame_passes = 0u;
                dump_cur_frame_draws = 0u;
            }
            const u32 p_idx = dump_cur_frame_passes++;
            const u32 cap = (dump_active_bucket == 1u) ? 28u : 16u;
            if (dump_active_bucket != 0u && dump_emitted_in_frame < cap) {
                const char c_la = color_needs_clear ? 'C' : (eff_overrides.discard_color_load ? 'D' : 'L');
                const char c_sa = (color_tex && color_tex.storageMode == MTLStorageModeMemoryless) ? 'D' : 'S';
                const bool d_ml = depth_tex && (depth_tex.storageMode == MTLStorageModeMemoryless);
                const char d_la = depth_needs_clear ? 'C'
                                : (d_ml || eff_overrides.discard_depth_load || clear_after_discard) ? 'D'
                                : 'L';
                const char d_sa = current_depth_discarded ? 'D' : 'S';
                const char s_la = depth_needs_clear ? 'C'
                                : stencil_plan.virtual_plane ? 'V'
                                : (d_ml || eff_overrides.discard_stencil_load || clear_after_discard) ? 'D'
                                : 'L';
                const char s_sa = current_stencil_stored && !current_depth_discarded ? 'S' : 'D';
                dump_pending_line = fmt::format(
                    "b={} f={} p={} sh={} c={:#x} d={:#x} rt={}x{}/{}x{} trim={} la={}{}{} sa={}{}{} ml={} fc={} ov={} pop={} st={}",
                    dump_active_bucket, rf, p_idx, shadow_rendering ? 1 : 0,
                    color_surf ? color_surf->addr : (color_surf_in ? color_surf_in->addr : 0u),
                    depth_surf ? depth_surf->addr : 0u,
                    target_w, target_h, full_w, full_h, is_trimmed ? 1 : 0,
                    c_la, d_la, s_la, c_sa, d_sa, s_sa,
                    d_ml ? 1 : 0, full_clear_dontcare ? 1 : 0,
                    eff_overrides.depth_overwrite_only ? 1 : 0,
                    (depth_surf && depth_surf->populated_by_copy) ? 1 : 0,
                    want_stencil_store ? 1 : 0);
            } else {
                dump_pending_line.clear();
            }
        }
    }
}

void RenderManager::EndRenderingAndFlushIfMajor() {
    // Submit heavy high-res passes (>=1.5M px) immediately on pass switch so the GPU
    // overlaps the 10x Top Screen 3D pass with Bottom Screen CPU emulation. On Metal 4,
    // skip mid-frame flushes while a prior frame is still executing on q4 so passes batch
    // into a single MTL4CommandBuffer with lower submission/completion-handler churn.
    const bool is_m4 = instance.IsMetal4Active();
    const bool gpu_idle_soon =
        !is_m4 || scheduler.LastSubmittedTick() == 0 ||
        scheduler.IsFree(scheduler.LastSubmittedTick());
    const bool flush_major_pass =
        gpu_idle_soon && (is_m4 ? (active_encoder4 != nil) : (active_encoder != nil)) &&
        !current_shadow_pass && pass_draws >= (is_m4 ? 16u : 4u) &&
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
    if (!dump_done_title || !dump_done_game) {
        dump_cur_frame_draws += closed_pass_draws;
        if (!dump_pending_line.empty()) {
            instance.EmitDiagnostic(
                "rb-metal-pass-dump",
                fmt::format("{} drw={}", dump_pending_line, closed_pass_draws));
            dump_pending_line.clear();
            ++dump_emitted_in_frame;
        }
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
            if (current_shadow_pass) {
                scheduler.MarkRenderWrite4(current_shadow_tex, nil);
            } else {
                id<MTLTexture> w_color =
                    (current_color && current_color.storageMode != MTLStorageModeMemoryless)
                        ? current_color
                        : nil;
                id<MTLTexture> w_depth =
                    (current_depth && !current_depth_discarded &&
                     current_depth.storageMode != MTLStorageModeMemoryless)
                        ? current_depth
                        : nil;
                if (w_color || w_depth) {
                    scheduler.MarkRenderWrite4(w_color, w_depth);
                }
                if (current_color && !w_color) {
                    scheduler.MarkRenderReadOnly4(current_color);
                }
                if (current_depth && !w_depth) {
                    scheduler.MarkRenderReadOnly4(current_depth);
                }
            }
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
        current_shadow_tex = nil;
        current_color_level = 0;
        current_depth_level = 0;
        if (active_trim_idx >= 0 && active_trim_idx < static_cast<int>(kTrimHistorySize) &&
            !trim_split_aborted && pass_max_r > 0u && pass_max_t > 0u) {
            TrimEntry& e = trim_history[active_trim_idx];
            const u32 obs_w = AlignUp32(pass_max_r, current_full_w);
            const u32 obs_h = AlignUp32(pass_max_t, current_full_h);
            if (e.width == 0u || obs_w > e.width || obs_h > e.height) {
                e.width = std::max(e.width, obs_w);
                e.height = std::max(e.height, obs_h);
                e.stable_count = 1u;
                e.shrink_streak = 0u;
                e.shrink_max_w = 0u;
                e.shrink_max_h = 0u;
            } else {
                if (e.stable_count < 32u) {
                    ++e.stable_count;
                }
                if (obs_w < e.width || obs_h < e.height) {
                    e.shrink_max_w = std::max(e.shrink_max_w, obs_w);
                    e.shrink_max_h = std::max(e.shrink_max_h, obs_h);
                    ++e.shrink_streak;
                    if (e.shrink_streak >= 60u) {
                        e.width = e.shrink_max_w;
                        e.height = e.shrink_max_h;
                        e.shrink_streak = 0u;
                        e.shrink_max_w = 0u;
                        e.shrink_max_h = 0u;
                    }
                } else {
                    e.shrink_streak = 0u;
                    e.shrink_max_w = 0u;
                    e.shrink_max_h = 0u;
                }
            }
        }
        active_trim_idx = -1;
        pass_max_r = 0u;
        pass_max_t = 0u;
        current_full_w = 1u;
        current_full_h = 1u;
        current_trimmed = false;
        trim_split_aborted = false;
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
