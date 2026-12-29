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
    void NoteProbeDraw(u64 fs_hash, u32 verts, u8 tex_mask, bool lit, bool sh2, bool cube,
                       bool fog, bool proctex, bool pmask, bool p2a, bool atst, bool blend,
                       bool fbf, bool writes_depth);
    void SetProbePassNote(const char* note) noexcept;
    bool IsProbeNoteEmpty() const noexcept { return probe_pass_active && probe_note[0] == '\0'; }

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
    id<MTLTexture> current_shadow_tex{nil};
    id<MTLTexture> current_shadow_parent{nil};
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

    // Temporary rc93 per-pass GPU attribution state (active only on probed frames).
    bool probe_pass_active{false};
    bool probe_has_pass{false};
    struct ProbePassShader {
        u64 fs_hash{0};
        u32 draws{0};
        u32 verts{0};
        u8 flags{0};
        u8 tex_mask{0};
    };
    std::array<ProbePassShader, 16> probe_shaders{};
    u32 probe_shader_count{0};
    // Avoid pulling full GpuProbeOp header into every TU; mirror fields needed in .mm.
    char probe_tag[16]{};
    u32 probe_w{0};
    u32 probe_h{0};
    u32 probe_full_w{0};
    u32 probe_full_h{0};
    u32 probe_color_fmt{0};
    char probe_la[4]{'-', '-', '-', '\0'};
    char probe_sa[4]{'-', '-', '-', '\0'};
    bool probe_trimmed{false};
    bool probe_memless{false};
    bool probe_full_clear_dc{false};
    u32 probe_verts{0};
    u32 probe_lit{0};
    u32 probe_sh2{0};
    u32 probe_cube{0};
    u32 probe_fog{0};
    u32 probe_pt{0};
    u32 probe_pmask{0};
    u32 probe_p2a{0};
    u32 probe_atst{0};
    u32 probe_blend{0};
    u32 probe_fbf{0};
    u32 probe_dw{0};
    u32 probe_color_addr{0};
    u32 probe_depth_addr{0};
    char probe_note[192]{};
};

} // namespace Metal
