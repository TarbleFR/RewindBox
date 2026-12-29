// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <utility>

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
    return current_color == tex || current_depth == tex || current_shadow_tex == tex ||
           current_shadow_parent == tex;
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
        if (s->width == 256u && s->height == 416u) {
            const u32 active_h =
                (!s->has_write_above_320 && s->render_frame_count >= 2u) ? 320u : 400u;
            return {std::min(full_w, 240u * s->res_scale), std::min(full_h, active_h * s->res_scale)};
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

void RenderManager::NoteProbeDraw(u64 fs_hash, u32 verts, u8 tex_mask, bool lit, bool sh2,
                                  bool cube, bool fog, bool proctex, bool pmask, bool p2a,
                                  bool atst, bool blend, bool fbf, bool writes_depth) {
    if (!probe_pass_active) {
        return;
    }
    probe_verts += verts;
    if (lit) ++probe_lit;
    if (sh2) ++probe_sh2;
    if (cube) ++probe_cube;
    if (fog) ++probe_fog;
    if (proctex) ++probe_pt;
    if (pmask) ++probe_pmask;
    if (p2a) ++probe_p2a;
    if (atst) ++probe_atst;
    if (blend) ++probe_blend;
    if (fbf) ++probe_fbf;
    if (writes_depth) ++probe_dw;

    const u8 flags = static_cast<u8>((lit ? 1u : 0u) | (sh2 ? 2u : 0u) | (cube ? 4u : 0u) |
                                     (fog ? 8u : 0u) | (proctex ? 16u : 0u) | (pmask ? 32u : 0u) |
                                     (atst ? 64u : 0u) | (blend ? 128u : 0u));
    for (u32 i = 0; i < probe_shader_count; ++i) {
        if (probe_shaders[i].fs_hash == fs_hash) {
            ++probe_shaders[i].draws;
            probe_shaders[i].verts += verts;
            probe_shaders[i].flags |= flags;
            probe_shaders[i].tex_mask |= tex_mask;
            return;
        }
    }
    if (probe_shader_count < probe_shaders.size()) {
        probe_shaders[probe_shader_count++] = ProbePassShader{
            .fs_hash = fs_hash,
            .draws = 1u,
            .verts = verts,
            .flags = flags,
            .tex_mask = tex_mask,
        };
    } else {
        u32 min_i = 0;
        for (u32 i = 1; i < probe_shaders.size(); ++i) {
            if (probe_shaders[i].verts < probe_shaders[min_i].verts) {
                min_i = i;
            }
        }
        if (verts > probe_shaders[min_i].verts) {
            probe_shaders[min_i] = ProbePassShader{
                .fs_hash = fs_hash,
                .draws = 1u,
                .verts = verts,
                .flags = flags,
                .tex_mask = tex_mask,
            };
        }
    }
}

void RenderManager::SetProbePassNote(const char* note) noexcept {
    if (!probe_pass_active || probe_note[0] != '\0' || !note) {
        return;
    }
    std::snprintf(probe_note, sizeof(probe_note), "%s", note);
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
    id<MTLTexture> shadow_rt = nil;
    id<MTLTexture> shadow_parent = nil;
    if (shadow_rendering) {
        if (!color_surf_in) {
            EndRendering();
            return;
        }
        shadow_rt = color_surf_in->ShadowRenderView();
        shadow_parent = color_surf_in->Texture();
        if (!shadow_rt || shadow_rt.pixelFormat != MTLPixelFormatR32Uint) {
            EndRendering();
            return;
        }
    } else {
        if (color_surf) {
            color_surf->EnsureCurrentHandle();
        }
        if (depth_surf) {
            depth_surf->EnsureCurrentHandle();
        }
    }
    id<MTLTexture> color_tex = shadow_rendering ? shadow_rt : (color_surf ? color_surf->Texture() : nil);
    id<MTLTexture> depth_tex = depth_surf ? depth_surf->Texture() : nil;
    const u32 color_lvl = framebuffer->ColorLevel();
    const u32 depth_lvl = shadow_rendering ? 0u : framebuffer->DepthLevel();

    u32 full_w = 0;
    u32 full_h = 0;
    bool mismatched_dims = false;
    if (shadow_rendering) {
        full_w = std::max<u32>(1u, static_cast<u32>(shadow_rt.width) >> color_lvl);
        full_h = std::max<u32>(1u, static_cast<u32>(shadow_rt.height) >> color_lvl);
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

    const bool color_needs_clear = shadow_rendering
                                       ? (color_surf_in && color_surf_in->HasPendingClear())
                                       : (color_surf && color_surf->HasPendingClear());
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
            if (depth_surf) {
                depth_surf->NoteDepthDrawExtent(draw_r, draw_t, current_full_w, current_full_h);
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
            depth_surf->ResetFullClearDeadStoreStreaks();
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
        } else if (shadow_rendering && color_surf_in) {
            color_surf_in->last_used_frame = color_surf_in->runtime.CurrentFrame();
        }
        // Only count a new render pass after the fast-path merge above returns!
        bool clear_after_discard = false;
        bool full_clear_dontcare = false;
        bool started_with_full_clear = false;
        bool pass_owns_full_clear = false;
        u32 cur_depth_slot = Surface::kMaxDepthPassSlots;
        if (depth_surf) {
            const bool continuing_same_depth_pass =
                same_depth_stencil_upgrade || same_pass_trim_split;
            cur_depth_slot = continuing_same_depth_pass
                                 ? static_cast<u32>(depth_surf->last_depth_pass_slot)
                                 : depth_surf->depth_pass_count_in_frame;
            const u32 prev_depth_slot = static_cast<u32>(depth_surf->last_depth_pass_slot);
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
                    prev_depth_slot < Surface::kMaxDepthPassSlots &&
                    depth_surf->full_clear_dead_store_streak[prev_depth_slot] < 32u) {
                    ++depth_surf->full_clear_dead_store_streak[prev_depth_slot];
                }
            } else if (same_depth_stencil_upgrade) {
                // Mid-pass virtual-stencil upgrade on the same render pass is not a cross-pass
                // depth read; keep streak & full-clear ownership intact so full_clear_dontcare
                // can promote (once active, stencil stays on-chip and upgrades do not occur).
            } else if (eff_overrides.depth_overwrite_only) {
                if (depth_surf->last_depth_pass_discarded) {
                    clear_after_discard = true;
                }
            } else if (depth_surf->last_depth_pass_was_full_clear) {
                if (depth_surf->last_depth_pass_discarded) {
                    depth_surf->runtime.MarkFullClearDepthRead(depth_surf->addr, depth_surf->width,
                                                               depth_surf->height, 180u);
                    depth_surf->ResetFullClearDeadStoreStreaks();
                } else if (prev_depth_slot < Surface::kMaxDepthPassSlots) {
                    depth_surf->full_clear_dead_store_streak[prev_depth_slot] = 0u;
                }
            }
            if (!continuing_same_depth_pass) {
                ++depth_surf->depth_pass_count_in_frame;
            }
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
            full_clear_dontcare =
                started_with_full_clear && !depth_surf->is_memoryless &&
                depth_surf->runtime.IsMemorylessDepthEnabled() &&
                depth_surf->res_scale > 1u && depth_surf->current == Type::Scaled &&
                depth_surf->levels == 1u &&
                depth_surf->texture_type == VideoCore::TextureType::Texture2D &&
                !depth_surf->populated_by_copy &&
                cur_depth_slot < Surface::kMaxDepthPassSlots &&
                depth_surf->full_clear_dead_store_streak[cur_depth_slot] >= 16u &&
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

        f32 eff_depth_clear = 1.0f;
        u8 eff_stencil_clear = 0u;
        if (!shadow_rendering && depth_surf && depth_needs_clear) {
            const auto& dv = depth_surf->PendingClearValue();
            eff_depth_clear = dv.depth;
            eff_stencil_clear = dv.stencil;
        }

        u32 target_w = full_w;
        u32 target_h = full_h;
        bool is_trimmed = false;
        bool color_outer_pad_clean = false;
        bool depth_outer_pad_clean = false;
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
                        u32 dpad_w = 0u;
                        u32 dpad_h = 0u;
                        if (depth_surf->IsOuterPadCleanForDepthClear(
                                eff_depth_clear, has_stencil_att, eff_stencil_clear, full_w, full_h,
                                dpad_w, dpad_h)) {
                            depth_outer_pad_clean = true;
                            req_clear_w = std::max(req_clear_w, dpad_w);
                            req_clear_h = std::max(req_clear_h, dpad_h);
                        } else {
                            req_clear_w = full_w;
                            req_clear_h = full_h;
                        }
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
        char la_c = '-', la_d = '-', la_s = '-';
        char sa_c = '-', sa_d = '-', sa_s = '-';
        const auto la_ch = [](MTLLoadAction la) noexcept -> char {
            return (la == MTLLoadActionClear) ? 'C' : ((la == MTLLoadActionLoad) ? 'L' : 'D');
        };
        const auto sa_ch = [](MTLStoreAction sa) noexcept -> char {
            return (sa == MTLStoreActionStore) ? 'S' : 'D';
        };

        const auto fill_descriptor = [&](auto* desc) {
            if (shadow_rendering) {
                // Apple Silicon TBDR programmable blending on R32Uint [[color(0)]]: keeps all
                // UpdateShadow() RMWs inside on-chip tile memory and fuses full-surface clears
                // directly into MTLLoadActionClear (zero DRAM read/write clear pass or ROG stall).
                MTLRenderPassColorAttachmentDescriptor* att = desc.colorAttachments[0];
                att.texture = shadow_rt;
                att.level = color_lvl;
                att.slice = 0;
                if (color_needs_clear) {
                    const auto cv = color_surf_in->ConsumePendingClear();
                    color_surf_in->MarkCopyViewDirty();
                    const auto to_u8 = [](f32 v) noexcept -> u32 {
                        return static_cast<u32>(std::clamp<s32>(
                            static_cast<s32>(std::lround(std::clamp(v, 0.0f, 1.0f) * 255.0f)), 0,
                            255));
                    };
                    const u32 packed = to_u8(cv.color[0]) | (to_u8(cv.color[1]) << 8u) |
                                       (to_u8(cv.color[2]) << 16u) | (to_u8(cv.color[3]) << 24u);
                    att.loadAction = MTLLoadActionClear;
                    att.clearColor = MTLClearColorMake(static_cast<double>(packed), 0.0, 0.0, 0.0);
                } else {
                    att.loadAction = MTLLoadActionLoad;
                }
                att.storeAction = MTLStoreActionStore;
                la_c = la_ch(att.loadAction);
                sa_c = sa_ch(att.storeAction);
                color_fmt = MTLPixelFormatR32Uint;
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
                la_c = la_ch(att.loadAction);
                sa_c = sa_ch(att.storeAction);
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
                la_d = la_ch(desc.depthAttachment.loadAction);
                sa_d = sa_ch(desc.depthAttachment.storeAction);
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
                    } else if (is_memoryless || eff_overrides.discard_stencil_load) {
                        desc.stencilAttachment.loadAction = MTLLoadActionClear;
                        desc.stencilAttachment.clearStencil = 0;
                    } else {
                        desc.stencilAttachment.loadAction = MTLLoadActionLoad;
                    }
                    desc.stencilAttachment.storeAction =
                        (discard_depth_store || !want_stencil_store) ? MTLStoreActionDontCare
                                                                      : MTLStoreActionStore;
                    la_s = la_ch(desc.stencilAttachment.loadAction);
                    sa_s = sa_ch(desc.stencilAttachment.storeAction);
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
                std::array<id<MTLTexture>, 2> pass_writes{};
                u32 pass_write_count = 0;
                if (shadow_rendering) {
                    if (shadow_rt) {
                        pass_writes[pass_write_count++] = shadow_rt;
                    }
                    if (shadow_parent && shadow_parent != shadow_rt) {
                        pass_writes[pass_write_count++] = shadow_parent;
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
                if (shadow_rt) {
                    scheduler.NoteTextureTouchedInCb4(shadow_rt);
                }
                if (shadow_parent && shadow_parent != shadow_rt) {
                    scheduler.NoteTextureTouchedInCb4(shadow_parent);
                }
                if (!shadow_rendering && color_tex) {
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
        current_shadow_tex = shadow_rt;
        current_shadow_parent = shadow_parent;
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
                color_surf_in->InvalidateOuterPadClear();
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
                if (discard_depth_store_plan ||
                    (has_stencil_att && stencil_plan.virtual_plane && !depth_needs_clear)) {
                    depth_surf->InvalidateOuterPadClear();
                } else if (depth_needs_clear) {
                    if ((!is_trimmed && target_w == full_w && target_h == full_h) ||
                        depth_outer_pad_clean) {
                        depth_surf->MarkOuterPadDepthClear(eff_depth_clear, has_stencil_att,
                                                           eff_stencil_clear, clamped_draw_r,
                                                           clamped_draw_t, full_w, full_h);
                    } else {
                        depth_surf->InvalidateOuterPadClear();
                    }
                } else if (eff_overrides.discard_depth_load) {
                    if (!is_trimmed) {
                        depth_surf->InvalidateOuterPadClear();
                    } else {
                        depth_surf->NoteDepthDrawExtent(std::max(clamped_draw_r, target_w),
                                                        std::max(clamped_draw_t, target_h), full_w,
                                                        full_h);
                    }
                } else {
                    depth_surf->NoteDepthDrawExtent(clamped_draw_r, clamped_draw_t, full_w, full_h);
                }
            }
        }
        current_shadow_pass = shadow_rendering;
        current_depth_discarded =
            (depth_surf != nullptr) && (depth_surf->is_memoryless || full_clear_dontcare);
        current_stencil_stored = want_stencil_store || current_depth_discarded;
        if (depth_surf) {
            depth_surf->last_depth_pass_was_full_clear = pass_owns_full_clear;
            depth_surf->last_depth_pass_discarded = current_depth_discarded;
            depth_surf->last_depth_pass_slot = (cur_depth_slot < Surface::kMaxDepthPassSlots)
                                                   ? static_cast<u8>(cur_depth_slot)
                                                   : 0xFFu;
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

        if (scheduler.IsGpuProbeActive() && instance.IsMetal4Active()) {
            probe_pass_active = true;
            probe_has_pass = true;
            probe_shader_count = 0;
            std::snprintf(probe_tag, sizeof(probe_tag), "%s", shadow_rendering ? "shw" : "pass");
            probe_w = current_width;
            probe_h = current_height;
            probe_full_w = current_full_w;
            probe_full_h = current_full_h;
            probe_color_fmt = static_cast<u32>(color_fmt);
            probe_la[0] = la_c;
            probe_la[1] = la_d;
            probe_la[2] = la_s;
            probe_la[3] = '\0';
            probe_sa[0] = sa_c;
            probe_sa[1] = sa_d;
            probe_sa[2] = sa_s;
            probe_sa[3] = '\0';
            probe_trimmed = is_trimmed;
            probe_memless = (depth_tex != nil && depth_tex.storageMode == MTLStorageModeMemoryless);
            probe_full_clear_dc = full_clear_dontcare;
            probe_verts = 0;
            probe_lit = 0;
            probe_sh2 = 0;
            probe_cube = 0;
            probe_fog = 0;
            probe_pt = 0;
            probe_pmask = 0;
            probe_p2a = 0;
            probe_atst = 0;
            probe_blend = 0;
            probe_fbf = 0;
            probe_dw = 0;
            probe_color_addr = shadow_rendering
                                   ? (color_surf_in ? static_cast<u32>(color_surf_in->addr) : 0u)
                                   : (color_surf ? static_cast<u32>(color_surf->addr) : 0u);
            probe_depth_addr = depth_surf ? static_cast<u32>(depth_surf->addr) : 0u;
            probe_note[0] = '\0';
        } else {
            probe_pass_active = false;
            probe_has_pass = false;
            probe_color_addr = 0u;
            probe_depth_addr = 0u;
            probe_note[0] = '\0';
        }

        instance.Metrics().render_passes.fetch_add(1, std::memory_order_relaxed);
        scheduler.MakeDirty(StateFlags::AllDirty);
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
        !scheduler.IsGpuProbeActive() && gpu_idle_soon &&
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
            if (current_shadow_pass) {
                scheduler.MarkRenderWrite4(current_shadow_tex, current_shadow_parent);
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
        current_shadow_parent = nil;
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
    if (probe_has_pass) {
        GpuProbeOp op{};
        std::snprintf(op.tag, sizeof(op.tag), "%s", probe_tag);
        op.w = probe_w;
        op.h = probe_h;
        op.full_w = probe_full_w;
        op.full_h = probe_full_h;
        op.color_fmt = probe_color_fmt;
        std::copy_n(probe_la, 4, op.la);
        std::copy_n(probe_sa, 4, op.sa);
        op.trimmed = probe_trimmed;
        op.memless = probe_memless;
        op.full_clear_dc = probe_full_clear_dc;
        op.draws = closed_pass_draws;
        op.verts = probe_verts;
        op.lit_draws = probe_lit;
        op.sh2_draws = probe_sh2;
        op.cube_draws = probe_cube;
        op.fog_draws = probe_fog;
        op.pt_draws = probe_pt;
        op.pmask_draws = probe_pmask;
        op.p2a_draws = probe_p2a;
        op.atst_draws = probe_atst;
        op.blend_draws = probe_blend;
        op.fbf_draws = probe_fbf;
        op.dw_draws = probe_dw;
        op.color_addr = probe_color_addr;
        op.depth_addr = probe_depth_addr;
        std::snprintf(op.note, sizeof(op.note), "%s", probe_note);
        if (probe_shader_count > 0) {
            std::sort(probe_shaders.begin(), probe_shaders.begin() + probe_shader_count,
                      [](const ProbePassShader& a, const ProbePassShader& b) {
                          return a.verts > b.verts;
                      });
            op.top_count = std::min<u32>(3u, probe_shader_count);
            for (u32 i = 0; i < op.top_count; ++i) {
                op.top[i] = GpuProbeTopShader{
                    .fs_hash = probe_shaders[i].fs_hash,
                    .draws = probe_shaders[i].draws,
                    .verts = probe_shaders[i].verts,
                    .flags = probe_shaders[i].flags,
                    .tex_mask = probe_shaders[i].tex_mask,
                };
            }
        }
        probe_pass_active = false;
        probe_has_pass = false;
        probe_shader_count = 0;
        probe_color_addr = 0u;
        probe_depth_addr = 0u;
        probe_note[0] = '\0';
        if (!scheduler.IsSubmitting()) {
            scheduler.RecordAndFlushProbeOp4(op);
        } else {
            scheduler.AttachPendingProbeOp4(op);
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
}

} // namespace Metal
