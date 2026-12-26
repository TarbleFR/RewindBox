// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// Apple Silicon TBDR Render Pass Manager:
//  - Merges consecutive compatible draws into a single MTLRenderCommandEncoder
//  - Fuses full-surface ClearTexture() calls into MTLLoadActionClear
//  - Uses MTLStoreActionDontCare for MTLStorageModeMemoryless depth/stencil targets

#pragma once

#include <array>
#include <functional>
#include <string>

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
    bool depth_overwrite_only{false};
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
                        Common::Rectangle<u32> draw_scissor, bool shadow_rendering = false,
                        const StencilPlan& stencil_plan = {}, bool keep_open_depth = false,
                        const PassLoadOverrides& load_overrides = {}
#ifdef __OBJC__
                        ,
                        id<MTLTexture> const* initial_reads = nullptr,
                        u32 initial_read_count = 0
#endif
    );

    /// Ends the active render command encoder, if any.
    void EndRendering();

    /// Ends the active render encoder and flushes immediately if it was a heavy high-res pass.
    void EndRenderingAndFlushIfMajor();

    /// Registers a callback invoked immediately after a render encoder closes (outside submit_mutex).
    void RegisterOnEndRendering(std::function<void()> cb) { on_end_rendering = std::move(cb); }

    /// Returns true if a render command encoder is currently open.
    bool IsRendering() const noexcept { return active_encoder != nil_ptr || active_encoder4 != nil; }

    /// Records a draw call on the active render pass (for LiveDebug metrics).
    void NoteDrawCall() noexcept { ++pass_draws; }

    /// Tracks how many Present boundaries the currently open pass has spanned.
    u32 KeptOpenFrames() const noexcept { return kept_open_frames; }
    void NoteKeptOpenFrame() noexcept { ++kept_open_frames; }

    struct ProbeDrawInfo {
        u64 fs_hash{0};
        u32 msl_bytes{0};
        u32 vtx_count{0};
        u16 t0_w{0};
        u16 t0_h{0};
        u16 t1_w{0};
        u16 t1_h{0};
        u8 used_tex_mask{0};
        u8 lod_free_mask{0};
        u8 t0_type{0};
        u8 lit_count{0};
        u8 zero_color_lights{0};
        u8 zero_spec_lights{0};
        u8 active_luts_count{0};
        u16 light_lut_bits{0};
        u8 tev_active_stages{0};
        u8 at_keep_reason{0};
        bool blended{false};
        bool alpha_test_raw{false};
        bool alpha_test_kept{false};
        bool alpha_test_folded_by_min_alpha{false};
        bool early_alpha{false};
        bool depth_write{false};
        bool sh2{false};
        bool sh2_unshadowed{false};
        bool cube{false};
        bool fog{false};
        bool dmap{false};
        bool wbuf{false};
        bool fbf{false};
    };

    void TickProbeFrame(u64 frame_num, u32 prev_passes, u32 prev_draws, u32 prev_shw,
                        u32 prev_fog, bool prev_memless);
    [[nodiscard]] bool IsProbeFrameActive() const noexcept { return probe_frame_active; }
    [[nodiscard]] bool WantPostPassUvDiag() const noexcept {
        return probe_frame_active && probe_post_pass_logs < 24u;
    }
    [[nodiscard]] u8 ActiveProbeBucket() const noexcept { return probe_active_bucket; }
    [[nodiscard]] u32 ActiveProbePassIndex() const noexcept { return probe_pass_idx; }
    void NoteProbeDraw(const ProbeDrawInfo& info) noexcept;
    void NoteProbeFbc(bool swapped) noexcept {
        if (IsRendering()) {
            ++probe_pass_fbc;
            if (swapped) ++probe_pass_fswap;
        } else {
            ++probe_pending_fbc;
            if (swapped) ++probe_pending_fswap;
        }
    }
    void LogProbePostPass(const std::string& line);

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
    id<MTLTexture> current_shadow_tex{nil};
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

    static constexpr u32 kTrimHistorySize = 32u;
    struct TrimEntry {
        u32 color_addr{0};
        u32 depth_addr{0};
        u16 color_level{0};
        u16 depth_level{0};
        u32 full_w{0};
        u32 full_h{0};
        u32 first_key_r{0};
        u32 first_key_t{0};
        u32 width{0};
        u32 height{0};
        u32 stable_count{0};
        u32 shrink_max_w{0};
        u32 shrink_max_h{0};
        u32 shrink_streak{0};
        u64 last_use_gen{0};
    };

    int FindOrCreateTrimEntry(u32 color_addr, u32 depth_addr, u16 color_lvl, u16 depth_lvl,
                              u32 full_w, u32 full_h, u32 first_key_r, u32 first_key_t) noexcept;

    u32 current_color_level{0};
    u32 current_depth_level{0};
    u32 current_width{1};
    u32 current_height{1};
    u32 current_full_w{1};
    u32 current_full_h{1};
    bool current_shadow_pass{false};
    bool current_stencil_stored{true};
    bool current_depth_discarded{false};
    bool current_trimmed{false};
    bool trim_split_aborted{false};
    int active_trim_idx{-1};
    u32 pass_max_r{0};
    u32 pass_max_t{0};
    u64 trim_use_gen{0};
    std::array<TrimEntry, kTrimHistorySize> trim_history{};
    u32 pass_draws{0};
    u32 kept_open_frames{0};
    u64 pass_generation{0};
    std::function<void()> on_end_rendering;
    bool in_end_rendering_callback{false};

    static constexpr u32 kMaxProbeFsBuckets = 24u;
    struct ProbeFsBucket {
        u64 fs_hash{0};
        u32 draws{0};
        u32 vtx{0};
        u32 msl_bytes{0};
        u32 bl{0};
        u32 at_raw{0};
        u32 at_kept{0};
        u32 ea{0};
        u32 zwr{0};
        u32 lit_n{0};
        u32 zc{0};
        u32 zs{0};
        u32 luts{0};
        u16 lut_bits{0};
        u8 tev_st{0};
        u8 fog{0};
        u8 sh2{0};
        u8 sh2u{0};
        u8 cube{0};
        u8 tex_mask{0};
        u8 lodf_mask{0};
        u8 t0_type{0};
        u16 t0_w{0};
        u16 t0_h{0};
        u16 t1_w{0};
        u16 t1_h{0};
        u8 at_reason_mask{0};
    };

    bool probe_frame_active{false};
    bool in_probe_flush{false};
    u8 probe_active_bucket{0};
    u64 probe_frame_id{0};
    u32 probe_pass_idx{0};
    u32 probe_passes_this_frame{0};
    u32 b1_done{0};
    u32 b2_done{0};
    u32 b3_done{0};
    u64 b1_next_frame{120};
    u64 b2_next_frame{120};
    u64 b3_next_frame{120};
    u32 probe_post_pass_logs{0};
    std::array<bool, 4> fs_top_emitted_for_bucket{};

    bool probe_pass_open{false};
    char probe_c_load{'-'};
    char probe_c_store{'-'};
    char probe_d_load{'-'};
    char probe_d_store{'-'};
    char probe_s_load{'-'};
    char probe_s_store{'-'};
    u32 probe_color_addr{0};
    u32 probe_depth_addr{0};
    u32 probe_tw{0};
    u32 probe_th{0};
    u32 probe_fw{0};
    u32 probe_fh{0};
    bool probe_is_shadow{false};
    u32 probe_pass_draws{0};
    u32 probe_pass_vtx{0};
    u32 probe_pass_bl{0};
    u32 probe_pass_at_raw{0};
    u32 probe_pass_at_kept{0};
    u32 probe_pass_at_fold{0};
    u32 probe_pass_ea{0};
    std::array<u32, 7> probe_at_why{};
    u32 probe_pass_lodf{0};
    u32 probe_pass_tu{0};
    u32 probe_pass_lit{0};
    u32 probe_pass_ls{0};
    u32 probe_pass_zc{0};
    u32 probe_pass_zs{0};
    u32 probe_pass_luts{0};
    u32 probe_pass_bmp{0};
    u32 probe_pass_sh2{0};
    u32 probe_pass_sh2u{0};
    u32 probe_pass_cube{0};
    u32 probe_pass_fog{0};
    u32 probe_pass_dmap{0};
    u32 probe_pass_wbuf{0};
    u32 probe_pass_fbf{0};
    u32 probe_pass_fbc{0};
    u32 probe_pass_fswap{0};
    u32 probe_pending_fbc{0};
    u32 probe_pending_fswap{0};
    std::array<ProbeFsBucket, kMaxProbeFsBuckets> probe_fs_buckets{};
    u32 probe_fs_bucket_count{0};
};

} // namespace Metal
