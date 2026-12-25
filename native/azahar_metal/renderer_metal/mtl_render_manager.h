// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// Apple Silicon TBDR Render Pass Manager:
//  - Merges consecutive compatible draws into a single MTLRenderCommandEncoder
//  - Fuses full-surface ClearTexture() calls into MTLLoadActionClear
//  - Uses MTLStoreActionDontCare for MTLStorageModeMemoryless depth/stencil targets

#pragma once

#include <functional>

#include "common/common_types.h"
#include "common/math_util.h"
#include "video_core/rasterizer_cache/pixel_format.h"

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

namespace Metal {

class Instance;
class Scheduler;
class Framebuffer;
class Surface;

struct StencilPlan {
    bool virtual_plane{false};
    bool store{true};
    u8 value{0};
};

struct PassLoadOverrides {
    bool discard_color_load{false};
    bool discard_depth_load{false};
    bool discard_stencil_load{false};
};

class RenderManager {
public:
    explicit RenderManager(const Instance& instance, Scheduler& scheduler);
    ~RenderManager();

    RenderManager(const RenderManager&) = delete;
    RenderManager& operator=(const RenderManager&) = delete;

    /// Begins or continues an active render pass on `framebuffer`.
    /// `color_surf` and `depth_surf` must be freshly resolved from RasterizerCache after all
    /// slot_surfaces insertions for this draw (never cached across SlotVector::Reserve()).
    void BeginRendering(const Framebuffer* framebuffer, Surface* color_surf, Surface* depth_surf,
                        Common::Rectangle<u32> render_rect, bool shadow_rendering = false,
                        const StencilPlan& stencil_plan = {}, bool keep_open_depth = false,
                        const PassLoadOverrides& load_overrides = {});

    /// Ends the active render command encoder, if any.
    void EndRendering();

    /// Registers a callback invoked immediately after a render encoder closes (outside submit_mutex).
    void RegisterOnEndRendering(std::function<void()> cb) { on_end_rendering = std::move(cb); }

    /// Returns true if a render command encoder is currently open.
    bool IsRendering() const noexcept { return active_encoder != nil_ptr || active_encoder4 != nil; }

    /// Records a draw call on the active render pass (for LiveDebug metrics).
    void NoteDrawCall() noexcept { ++pass_draws; }

    /// Temporary rc75 isolated GPU pass / alpha-test / lighting probe hooks.
    void TickProbeFrame(u64 frame_idx) noexcept;
    [[nodiscard]] bool IsProbeActive() const noexcept { return probe_active; }
    void NoteFrameDrawStats(bool is_shadow, bool is_sh2) noexcept;
    void NoteProbeDraw(u32 vtx, bool bl_raw, bool bl_eff, bool at_raw, bool at_eff, bool early_a,
                       bool zwr, bool lit, u32 lsrc, bool sh2, bool cube, bool fog, bool dmap,
                       bool wbuf, bool fbf, bool color_sampled, bool feedback_swapped,
                       u8 used_tex_mask, u8 at_why_cat, u32 at_miss_tex_fmt_mask, u8 at_func_bit,
                       bool at_ref_zero) noexcept;

    /// Tracks how many Present boundaries the currently open pass has spanned.
    u32 KeptOpenFrames() const noexcept { return kept_open_frames; }
    void NoteKeptOpenFrame() noexcept { ++kept_open_frames; }

#ifdef __OBJC__
    /// Returns true if `tex` is bound as color or depth attachment of the open render pass.
    bool UsesTexture(id<MTLTexture> tex) const noexcept;
    /// Emits an intra-encoder Metal 4 queue barrier after a pre-pass blit/upload committed ahead
    /// of the currently open render command encoder.
    void EmitMidPassBlitBarrier4();
#endif

    /// Active render pass target dimensions (in pixels, at active mip level).
    u32 CurrentWidth() const noexcept { return current_width; }
    u32 CurrentHeight() const noexcept { return current_height; }
    bool IsShadowPass() const noexcept { return current_shadow_pass; }
    u64 PassGeneration() const noexcept { return pass_generation; }

#ifdef __OBJC__
    id<MTLRenderCommandEncoder> ActiveEncoder() const noexcept { return active_encoder; }
    id ActiveEncoder4() const noexcept { return active_encoder4; }
    id<MTLTexture> ActiveColorTexture() const noexcept { return current_color; }
    id<MTLTexture> ActiveDepthTexture() const noexcept { return current_depth; }
    u32 ActiveColorLevel() const noexcept { return current_color_level; }
    u32 ActiveDepthLevel() const noexcept { return current_depth_level; }
    MTLPixelFormat ActiveColorFormat() const noexcept { return current_color_format; }
    MTLPixelFormat ActiveDepthFormat() const noexcept { return current_depth_format; }
    MTLPixelFormat ActiveStencilFormat() const noexcept { return current_stencil_format; }
    [[nodiscard]] id<MTLTexture> LastClosedDepthTexture() const noexcept {
        return last_closed_depth_tex;
    }
    id<MTLTexture> ConsumeLastClosedDepthTexture() noexcept {
        id<MTLTexture> tex = last_closed_depth_tex;
        last_closed_depth_tex = nil;
        return tex;
    }
#endif

private:
    const Instance& instance;
    Scheduler& scheduler;

#ifdef __OBJC__
    static constexpr id<MTLRenderCommandEncoder> nil_ptr = nil;
    id<MTLRenderCommandEncoder> active_encoder{nil};
    id active_encoder4{nil};
    id<MTLTexture> current_color{nil};
    id<MTLTexture> current_depth{nil};
    id<MTLTexture> last_closed_depth_tex{nil};
    MTLPixelFormat current_color_format{MTLPixelFormatInvalid};
    MTLPixelFormat current_depth_format{MTLPixelFormatInvalid};
    MTLPixelFormat current_stencil_format{MTLPixelFormatInvalid};
#else
    static constexpr void* nil_ptr = nullptr;
    void* active_encoder{nullptr};
    void* active_encoder4{nullptr};
    void* current_color{nullptr};
    void* current_depth{nullptr};
#endif

    u32 current_color_level{0};
    u32 current_depth_level{0};
    u32 current_width{1};
    u32 current_height{1};
    bool current_shadow_pass{false};
    bool current_stencil_stored{true};
    u32 pass_draws{0};
    u32 kept_open_frames{0};
    u64 pass_generation{0};
    std::function<void()> on_end_rendering;
    bool in_end_rendering_callback{false};
    bool in_probe_flush{false};

    // Temporary rc75 3-bucket isolated GPU pass probe state (removed after capture).
    u64 probe_frame{0};
    bool probe_active{false};
    bool probe_timed{false};
    bool probe_pass_open{false};
    u8 probe_active_bucket{0};
    u32 probe_pass_idx{0};
    u32 probe_ep1_logged{0};
    u32 probe_deck_logged{0};
    u32 probe_int_logged{0};
    u64 probe_last_ep1_frame{0};
    u64 probe_last_deck_frame{0};
    u64 probe_last_int_frame{0};
    u32 frame_passes_seen{0};
    u32 frame_shw_draws{0};
    u32 frame_sh2_draws{0};
    u32 frame_total_draws{0};

    // Active probed render-pass snapshot & counters.
    bool probe_shadow{false};
    u32 probe_w{0};
    u32 probe_h{0};
    u32 probe_color_addr{0};
    u32 probe_depth_addr{0};
    const char* probe_c_ls{"--"};
    const char* probe_d_ls{"--"};
    const char* probe_s_ls{"--"};
    u32 probe_drw{0};
    u32 probe_vtx{0};
    u32 probe_bl_raw{0};
    u32 probe_bl_eff{0};
    u32 probe_at_raw{0};
    u32 probe_at_eff{0};
    u32 probe_ea{0};
    u32 probe_zwr{0};
    u32 probe_lit{0};
    u32 probe_lsrc_sum{0};
    u32 probe_sh2{0};
    u32 probe_cube{0};
    u32 probe_fog{0};
    u32 probe_dmap{0};
    u32 probe_wbuf{0};
    u32 probe_fbf{0};
    u32 probe_fbc{0};
    u32 probe_fswap{0};
    u32 probe_u_mask{0};
    u32 probe_at_miss_prim{0};
    u32 probe_at_miss_tex{0};
    u32 probe_at_miss_tex_fmt_mask{0};
    u32 probe_at_miss_lit{0};
    u32 probe_at_miss_other{0};
    u32 probe_at_func_mask{0};
    u32 probe_at_ref_zero{0};
};

} // namespace Metal
