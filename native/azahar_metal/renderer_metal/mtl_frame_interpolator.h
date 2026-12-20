// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// Heap-allocated MetalFX Spatial Upscaling (default-on, active only when upscaling)
// and opt-in Apple MetalFX Frame Interpolation (3-CB split, iOS 26+ ProMotion 120 Hz
// / 60 Hz for 30 FPS titles, zero allocations when OFF).

#pragma once

#include <array>
#include <cstdint>
#include <functional>

#include "common/common_types.h"

#ifdef __OBJC__
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#endif

namespace Metal {

class Instance;
class Scheduler;
class LiveDebugLogger;

struct FiFramePlan {
    bool run_fi{false};
    bool do_interp{false};
    bool reset_history{false};
    double nom_dt_s{0.0};
    double min_duration_s{0.0};
    u32 frame_step{1};
    const char* status{"off"};
};

class PresentEnhancer {
public:
    explicit PresentEnhancer(Instance& instance);
    ~PresentEnhancer();

    PresentEnhancer(const PresentEnhancer&) = delete;
    PresentEnhancer& operator=(const PresentEnhancer&) = delete;

    void SetMetalFXSpatialEnabled(bool enabled) noexcept {
        metalfx_spatial_enabled = enabled;
    }
    [[nodiscard]] bool IsMetalFXSpatialEnabled() const noexcept {
        return metalfx_spatial_enabled;
    }

    void SetFrameInterpolation(u32 mode, u32 target_hz, u32 max_display_hz) noexcept;
    [[nodiscard]] u32 GetFrameInterpMode() const noexcept { return fi_mode; }
    [[nodiscard]] u32 GetFrameInterpTargetHz() const noexcept { return fi_target_hz; }
    [[nodiscard]] u32 GetMaxDisplayHz() const noexcept { return max_display_hz; }

    void OnPause() noexcept;
    void OnSurfaceChanged() noexcept;
    void HandleMemoryWarning(Scheduler& scheduler);
    void Shutdown(Scheduler& scheduler);

    // Sticky status helper for skipped duplicate frames on 30 FPS games.
    [[nodiscard]] bool IsLastUniqueFiActive() const noexcept { return last_unique_fi_active; }
    void NoteSkippedDuplicate(u32 dups_since_unique) noexcept;

#ifdef __OBJC__
    // MetalFX Spatial (3 screen slots: 0=left eye/top, 1=right eye, 2=bottom).
    // Returns the upscaled output texture when eligible and active; otherwise returns `in_tex`
    // and releases the slot immediately when disabled or downscaling (e.g. 10x IR).
    id<MTLTexture> PrepareSpatialSlot(Scheduler& scheduler,
                                      int slot,
                                      id<MTLTexture> in_tex,
                                      u32 dst_w,
                                      u32 dst_h,
                                      bool& out_active);
    void ReleaseSpatialSlot(Scheduler& scheduler, int slot);
    void ReleaseAllSpatial(Scheduler& scheduler);
    void EncodeSpatial(id cmd_obj, bool is_m4, const std::array<bool, 3>& active_slots);

    // MetalFX Frame Interpolation (opt-in, 0 allocs when fi_mode == 0).
    FiFramePlan EvaluateFiFrame(Scheduler& scheduler,
                                u32 surf_w,
                                u32 surf_h,
                                bool has_external_display,
                                double frame_limit_pct,
                                u32 dups_before_unique,
                                LiveDebugLogger& live_debug);

    // Runs CB1 (offscreen: Spatial + Compose + Luma/OpticalFlow + MetalFX FI)
    // and CB2/CB3 (Mid drawable + Native drawable via presentAfterMinimumDuration:).
    // `encode_compose` encodes the 3DS dual-screen compose pass into `target_tex`.
    // Writes the Metal 4 present tick of CB1 (the only CB reading 3DS source textures) to
    // `out_source_read_ptick`. Returns true if FI handled presentation.
    bool ExecuteSplitFiPresent(Scheduler& scheduler,
                               CAMetalLayer* layer,
                               const FiFramePlan& plan,
                               bool any_spatial_active,
                               const std::array<bool, 3>& spatial_active_slots,
                               const std::function<void(id, id<MTLTexture>, u32, u32)>& encode_compose,
                               u32 surf_w,
                               u32 surf_h,
                               LiveDebugLogger& live_debug,
                               u64& out_source_read_ptick,
                               double& drawable_wait_ms);

    void ReleaseFiResources(Scheduler& scheduler);
#endif

private:
#ifdef __OBJC__
    bool EnsureFiPipelines();
    bool EnsureFiResources(Scheduler& scheduler, u32 surf_w, u32 surf_h);
    void ClearDepthOnce(id cmd_obj, bool is_m4);
    void EncodeFlowAndInterpolate(Scheduler& scheduler,
                                  id cmd_obj,
                                  bool is_m4,
                                  u32 curr,
                                  u32 prev,
                                  const FiFramePlan& plan);
    void EncodeCopyPass(Scheduler& scheduler,
                        id cmd_obj,
                        bool is_m4,
                        id<MTLTexture> dst_tex,
                        bool use_cut_mid);
    void ReleaseObjWithResidency(id __strong& obj, bool& need_commit);
#endif
    void UpdateStatus(LiveDebugLogger& live_debug, const char* new_status);

    Instance& instance;

    bool metalfx_spatial_enabled{true};
    u32 fi_mode{0};         // 0 = Off (default), 1 = MetalFX FI
    u32 fi_target_hz{120};  // 120 (ProMotion) or 60 (30->60 FPS games)
    u32 max_display_hz{60};

    bool fg_pipelines_init{false};
    bool fg_depth_cleared{false};
    bool fg_has_prev{false};
    bool fg_reset_next{true};
    bool fg_uses_metal4{false};
    bool last_unique_fi_active{false};
    u32 fg_slot{0};
    u32 fg_w{0};
    u32 fg_h{0};
    u32 fg_mv_w{0};
    u32 fg_mv_h{0};
    u32 fg_interp_w{0};
    u32 fg_interp_h{0};
    u32 fg_coarse_bx{0};
    u32 fg_coarse_by{0};
    u32 fg_fine_bx{0};
    u32 fg_fine_by{0};
    double fg_last_native_time_s{0.0};
    char last_status[48]{"off"};

    // Spatial state per screen slot (0=top L, 1=top R, 2=bottom)
    std::array<u32, 3> mfx_in_w{};
    std::array<u32, 3> mfx_in_h{};
    std::array<u32, 3> mfx_out_w{};
    std::array<u32, 3> mfx_out_h{};
    std::array<u64, 3> mfx_fmt{};
    std::array<bool, 3> mfx_is_m4{};

#ifdef __OBJC__
    std::array<id, 3> mfx_spatial{nil, nil, nil};
    std::array<id<MTLFence>, 3> mfx_spatial_fence{nil, nil, nil};
    std::array<id<MTLTexture>, 3> mfx_in_tex{nil, nil, nil};
    std::array<id<MTLTexture>, 3> mfx_out_tex{nil, nil, nil};

    // Frame Interpolation pipelines
    id<MTLRenderPipelineState> fg_copy_pso{nil};
    id<MTLRenderPipelineState> fg_copy_cut_pso{nil};
    id<MTLComputePipelineState> fg_luma_pso{nil};
    id<MTLComputePipelineState> fg_coarse_pso{nil};
    id<MTLComputePipelineState> fg_fine_pso{nil};
    id<MTLComputePipelineState> fg_upsample_pso{nil};

    // Frame Interpolation GPU resources (nil when fi_mode == 0)
    id fg_interpolator{nil};
    id<MTLFence> fg_fence{nil};
    id<MTLTexture> fg_composed_tex{nil};
    std::array<id<MTLTexture>, 2> fg_half_color{nil, nil};
    std::array<id<MTLTexture>, 2> fg_luma4{nil, nil};
    std::array<id<MTLTexture>, 2> fg_luma16{nil, nil};
    id<MTLTexture> fg_mid_tex{nil};
    id<MTLTexture> fg_depth_tex{nil};
    id<MTLTexture> fg_motion_tex{nil};
    id<MTLBuffer> fg_coarse_mv{nil};
    id<MTLBuffer> fg_fine_mv{nil};
    id<MTLBuffer> fg_cut_counter{nil};
    id<MTLBuffer> fg_scene_cut_flag{nil};
#endif
};

} // namespace Metal
