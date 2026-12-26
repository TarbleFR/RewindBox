// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// Heap-allocated MetalFX Spatial Upscaling (default-on, active only when upscaling)
// and opt-in full-resolution t-space bidirectional YCoCg optical-flow Frame Interpolation
// (decoupled Metal 4 present_queue4 + ready-gated 120 Hz CADisplayLink pacer with 5-slot
// snapshot ring; Metal 3 synchronous fallback; zero allocations and zero threads when OFF).

#pragma once

#include <array>
#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>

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
    void OnResume() noexcept;
    void OnSurfaceChanged() noexcept;
    void HandleMemoryWarning(Scheduler& scheduler);
    void Shutdown(Scheduler& scheduler);
    void OnAsyncDisplayTick(double observed_display_hz);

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
                                u32 fi_box_x,
                                u32 fi_box_y,
                                u32 fi_box_w,
                                u32 fi_box_h,
                                bool has_external_display,
                                double frame_limit_pct,
                                u32 dups_before_unique,
                                LiveDebugLogger& live_debug);

    // Runs CB1 (offscreen: Spatial + Compose + Bidirectional YCoCg Optical Flow) on `q4`.
    // On Metal 4 with `present_queue4`, publishes into a 5-slot ring for the ready-gated
    // 120 Hz CADisplayLink pacer (0 nextDrawable calls on EmuThread, full-res t-space
    // Catmull-Rom synthesis on present_queue4). Falls back to synchronous 3-CB split
    // presentation on Metal 3 or if `present_queue4` is unavailable.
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
                               u32 fi_box_w,
                               u32 fi_box_h,
                               const std::array<float, 4>& fi_rect_ndc,
                               const std::array<float, 4>& bg_color,
                               LiveDebugLogger& live_debug,
                               u64& out_source_read_ptick,
                               double& drawable_wait_ms);

    void ReleaseFiResources(Scheduler& scheduler);
#endif

private:
    static constexpr u32 kFiSnapCount = 5u;
    static constexpr u32 kAsyncPresentSlots = 4u;

    struct AsyncFiSnapshot {
        u64 seq{0};
        u64 ready_val{0};
        u32 snap_idx{0};
        u32 prev_snap_idx{0};
        u32 surf_w{0};
        u32 surf_h{0};
        u32 mv_w{0};
        u32 mv_h{0};
        u32 frame_step{1};
        u32 target_hz{120};
        bool do_interp{false};
        bool adaptive_2x{false};
        std::array<float, 4> rect_ndc{-1.0f, -1.0f, 2.0f, 2.0f};
        std::array<float, 4> bg_color{0.0f, 0.0f, 0.0f, 1.0f};
    };

    struct AsyncHandlerState {
        std::mutex mutex;
        std::condition_variable cv;
        std::atomic<u32> in_flight{0};
        std::atomic<u32> error_count{0};
        bool alive{true};
    };

#ifdef __OBJC__
    bool EnsureFiPipelines();
    bool EnsureFiResources(Scheduler& scheduler, u32 surf_w, u32 surf_h);
    bool EnsureAsyncPresentResources();
    void StartOrUpdateAsyncPacer(u32 target_hz);
    void PauseAsyncPacerAndDrain() noexcept;
    void StopAsyncPacer() noexcept;
    void WaitAsyncPresentIdle() noexcept;
    void DrainAsyncFeedbackHandlers() noexcept;
    void EncodeFlowAndInterpolate(Scheduler& scheduler,
                                  id cmd_obj,
                                  bool is_m4,
                                  u32 curr,
                                  u32 prev,
                                  u32 snap_idx,
                                  const FiFramePlan& plan);
    void EncodeCopyPass(Scheduler& scheduler,
                        id cmd_obj,
                        bool is_m4,
                        id<MTLTexture> dst_tex,
                        u32 prev_snap_idx,
                        u32 snap_idx,
                        bool use_interp,
                        float phase_t,
                        const std::array<float, 4>& rect_ndc,
                        const std::array<float, 4>& bg_color);
    void ReleaseObjWithResidency(id __strong& obj, bool& need_commit);
#endif
    void UpdateStatus(LiveDebugLogger& live_debug, const char* new_status);

    Instance& instance;

    bool metalfx_spatial_enabled{true};
    u32 fi_mode{0};         // 0 = Off (default), 1 = MetalFX FI
    u32 fi_target_hz{120};  // 120 (ProMotion) or 60 (30->60 FPS games)
    u32 max_display_hz{60};

    bool fg_pipelines_init{false};
    bool fg_has_prev{false};
    bool fg_reset_next{true};
    bool fg_uses_metal4{false};
    bool last_unique_fi_active{false};
    u32 fg_slot{0};
    u32 fg_box_x{0};
    u32 fg_box_y{0};
    u32 fg_w{0};
    u32 fg_h{0};
    u32 fg_mv_w{0};
    u32 fg_mv_h{0};
    u32 fg_l16_w{0};
    u32 fg_l16_h{0};
    u32 fg_coarse_bx{0};
    u32 fg_coarse_by{0};
    u32 fg_fine_bx{0};
    u32 fg_fine_by{0};
    u32 fg_fine4_bx{0};
    u32 fg_fine4_by{0};
    double fg_last_native_time_s{0.0};
    char last_status[48]{"off"};

    // Spatial state per screen slot (0=top L, 1=top R, 2=bottom)
    std::array<u32, 3> mfx_in_w{};
    std::array<u32, 3> mfx_in_h{};
    std::array<u32, 3> mfx_out_w{};
    std::array<u32, 3> mfx_out_h{};
    std::array<u64, 3> mfx_fmt{};
    std::array<bool, 3> mfx_is_m4{};

    // Async Metal 4 120 Hz ProMotion pacer state (inactive & zero threads when fi_mode == 0)
    std::mutex async_tick_mutex;
    std::mutex async_snap_mutex;
    std::atomic<bool> async_pacer_enabled{false};
    std::atomic<bool> async_paused{false};
    std::atomic<u64> async_latest_seq{0};
    std::atomic<u64> fi_ready_seq{0};
    std::array<AsyncFiSnapshot, kFiSnapCount> async_snaps{};
    std::array<u64, kFiSnapCount> fi_consumed_seq{};
    std::array<u64, kFiSnapCount> fi_consumed_next{};
    std::array<u64, kAsyncPresentSlots> async_slot_ticks{};
    u64 async_present_seq{0};
    u32 async_slot_cursor{0};
    u32 fi_snap_cursor{0};
    u64 async_publish_seq{0};
    int last_published_snap_idx{-1};
    int pacer_in_use_slot{-1};
    int pacer_in_use_prev_slot{-1};
    // PresentThread-only playback state (accessed strictly under async_tick_mutex)
    AsyncFiSnapshot active_async_snap{};
    u32 active_async_phase{0};
    u32 active_async_planned_ticks{2};
    u32 active_async_mid_skip{0};
    u64 last_completed_async_seq{0};
    // EmuThread-only adaptive 2x (60 FPS) pacing state for GPU-bound 30 FPS titles
    bool fi_adaptive_2x{false};
    u32 fi_rate_samples{0};
    u32 fi_heavy_windows{0};
    u32 fi_light_windows{0};
    u64 fi_rate_last_gpu_ns{0};
    u64 fi_rate_last_gf{0};
    double fi_rate_dt_sum_s{0.0};
    double fi_rate_nom_sum_s{0.0};
    std::shared_ptr<AsyncHandlerState> async_handler_state{std::make_shared<AsyncHandlerState>()};

#ifdef __OBJC__
    std::array<id, 3> mfx_spatial{nil, nil, nil};
    std::array<id<MTLFence>, 3> mfx_spatial_fence{nil, nil, nil};
    std::array<id<MTLTexture>, 3> mfx_in_tex{nil, nil, nil};
    std::array<id<MTLTexture>, 3> mfx_out_tex{nil, nil, nil};

    // Full-resolution t-space optical-flow Frame Interpolation pipelines
    id<MTLRenderPipelineState> fg_copy_pso{nil};
    id<MTLRenderPipelineState> fg_interp_pso{nil};
    id<MTLComputePipelineState> fg_luma_pso{nil};
    id<MTLComputePipelineState> fg_coarse_pso{nil};
    id<MTLComputePipelineState> fg_coarse_smooth_pso{nil};
    id<MTLComputePipelineState> fg_fine_pso{nil};
    id<MTLComputePipelineState> fg_refine4_pso{nil};
    id<MTLComputePipelineState> fg_upsample_pso{nil};
    id<MTLComputePipelineState> fg_splat_mid_pso{nil};
    id<MTLComputePipelineState> fg_resolve_mid_pso{nil};

    // Frame Interpolation GPU resources (nil when fi_mode == 0)
    std::array<id<MTLTexture>, kFiSnapCount> fg_composed_tex{nil, nil, nil, nil, nil};
    std::array<id<MTLTexture>, kFiSnapCount> fg_motion_tex{nil, nil, nil, nil, nil};
    std::array<id<MTLTexture>, kFiSnapCount> fg_conf_tex{nil, nil, nil, nil, nil};
    std::array<id<MTLBuffer>, kFiSnapCount> fg_scene_cut_flag{nil, nil, nil, nil, nil};
    std::array<id<MTLTexture>, 2> fg_luma4{nil, nil};
    std::array<id<MTLTexture>, 2> fg_luma16{nil, nil};
    id<MTLTexture> fg_fwd_mv_tex{nil};
    id<MTLTexture> fg_bwd_mv_tex{nil};
    id<MTLBuffer> fg_coarse_mv{nil};
    id<MTLBuffer> fg_coarse_smooth{nil};
    id<MTLBuffer> fg_global_mv{nil};
    id<MTLBuffer> fg_fine_mv{nil};
    id<MTLBuffer> fg_bwd_mv{nil};
    id<MTLBuffer> fg_fine4_mv{nil};
    id<MTLBuffer> fg_bwd4_mv{nil};
    id<MTLBuffer> fg_mid_packed{nil};
    id<MTLBuffer> fg_cut_counter{nil};

    // Dedicated Metal 4 async presentation resources (nil when fi_mode == 0)
    id async_pacer{nil};
    CAMetalLayer* async_layer{nil};
    id<MTLSharedEvent> fi_ready_event{nil};
    std::array<id<MTLSharedEvent>, kFiSnapCount> fi_consumed_event{nil, nil, nil, nil, nil};
    id<MTLSharedEvent> async_present_event{nil};
    std::array<id, kAsyncPresentSlots> async_allocators{nil, nil, nil, nil};
    std::array<id, kAsyncPresentSlots> async_cmdbufs{nil, nil, nil, nil};
    id async_vs_arg_table{nil};
    id async_fs_arg_table{nil};
    id<MTLBuffer> async_rect_buf{nil};
#endif
};

} // namespace Metal
