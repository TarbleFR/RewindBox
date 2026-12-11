// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// Apple Silicon TBDR Render Pass Manager:
//  - Merges consecutive compatible draws into a single MTLRenderCommandEncoder
//  - Fuses full-surface ClearTexture() calls into MTLLoadActionClear
//  - Uses MTLStoreActionDontCare for MTLStorageModeMemoryless depth/stencil targets

#pragma once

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

class RenderManager {
public:
    explicit RenderManager(const Instance& instance, Scheduler& scheduler);
    ~RenderManager();

    RenderManager(const RenderManager&) = delete;
    RenderManager& operator=(const RenderManager&) = delete;

    /// Begins or continues an active render pass on `framebuffer`.
    void BeginRendering(const Framebuffer* framebuffer, Common::Rectangle<u32> draw_rect);

    /// Ends the active render command encoder, if any.
    void EndRendering();

    /// Returns true if a render command encoder is currently open.
    bool IsRendering() const noexcept { return active_encoder != nil_ptr; }

    /// Records a draw call on the active render pass (for LiveDebug metrics).
    void NoteDrawCall() noexcept { ++pass_draws; }

    /// Returns true if `surface` is currently bound as an attachment in the open render pass.
    bool UsesSurface(const Surface* surface) const noexcept;

#ifdef __OBJC__
    id<MTLRenderCommandEncoder> ActiveEncoder() const noexcept { return active_encoder; }
#endif

private:
    const Instance& instance;
    Scheduler& scheduler;

#ifdef __OBJC__
    static constexpr id<MTLRenderCommandEncoder> nil_ptr = nil;
    id<MTLRenderCommandEncoder> active_encoder{nil};
    id<MTLTexture> current_color{nil};
    id<MTLTexture> current_depth{nil};
#else
    static constexpr void* nil_ptr = nullptr;
    void* active_encoder{nullptr};
    void* current_color{nullptr};
    void* current_depth{nullptr};
#endif

    const Surface* current_color_surface{nullptr};
    const Surface* current_depth_surface{nullptr};
    u32 current_color_level{0};
    u32 current_depth_level{0};
    u32 pass_draws{0};
};

} // namespace Metal
