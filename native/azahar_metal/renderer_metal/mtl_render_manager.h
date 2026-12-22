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
                        const StencilPlan& stencil_plan = {}, bool keep_open_depth = false);

    /// Ends the active render command encoder, if any.
    void EndRendering();

    /// Registers a callback invoked immediately after a render encoder closes (outside submit_mutex).
    void RegisterOnEndRendering(std::function<void()> cb) { on_end_rendering = std::move(cb); }

    /// Returns true if a render command encoder is currently open.
    bool IsRendering() const noexcept { return active_encoder != nil_ptr || active_encoder4 != nil; }

    /// Records a draw call on the active render pass (for LiveDebug metrics).
    void NoteDrawCall() noexcept { ++pass_draws; }
    void NoteProbeDraw(u32 verts, bool lit, u8 light_count, bool sh2, bool fog, bool dmap, bool at,
                       bool bl, bool fbf, bool pmask, bool dw, bool zwr) noexcept {
        probe_verts += verts;
        probe_lit += lit ? 1u : 0u;
        if (light_count > probe_max_lights) {
            probe_max_lights = light_count;
        }
        probe_sh2 += sh2 ? 1u : 0u;
        probe_fog += fog ? 1u : 0u;
        probe_dmap += dmap ? 1u : 0u;
        probe_at += at ? 1u : 0u;
        probe_bl += bl ? 1u : 0u;
        probe_fbf += fbf ? 1u : 0u;
        probe_pmask += pmask ? 1u : 0u;
        probe_dw += dw ? 1u : 0u;
        probe_zwr += zwr ? 1u : 0u;
    }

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
    char probe_c_ls[3]{"--"};
    char probe_d_ls[3]{"--"};
    char probe_s_ls[3]{"--"};
    char probe_fmt[8]{};
    u8 probe_split_why{0};
    u32 probe_verts{0};
    u32 probe_lit{0};
    u8 probe_max_lights{0};
    u32 probe_sh2{0};
    u32 probe_fog{0};
    u32 probe_dmap{0};
    u32 probe_at{0};
    u32 probe_bl{0};
    u32 probe_fbf{0};
    u32 probe_pmask{0};
    u32 probe_dw{0};
    u32 probe_zwr{0};
};

} // namespace Metal
