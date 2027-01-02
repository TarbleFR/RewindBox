// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// Structured LiveDebug telemetry sink for AzaharMetalCore.
// Writes real, measured hardware GPU/CPU/RAM/thermal/PSO metrics to
// Documents/Diagnostics/Nintendo3DS/AzaharMetal/session.log for side-by-side
// A/B comparison with Libretro Azahar on iPhone.

#pragma once

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <deque>
#include <mutex>
#include <pthread.h>
#include <string>

#include "video_core/renderer_metal/mtl_common.h"

namespace Core {
class System;
}

namespace Metal {

struct PerfSnapshot {
    double native_fps{0.0};
    double system_fps{0.0};
    double presented_fps{0.0};
    double interpolated_fps{0.0};
    double emu_speed_pct{0.0};
    double frame_p50_ms{0.0};
    double frame_p95_ms{0.0};
    double frame_p99_ms{0.0};
    double cpu_ms{0.0};
    double gpu_ms{0.0};
    double present_gpu_ms{0.0};
    double ram_mb{0.0};
    int thermal_state{0};
    u32 resolution_scale{1};
    u64 guest_frames{0};
    u64 presented_frames{0};
    u64 duplicate_frames{0};
    u64 render_passes{0};
    u64 draw_calls{0};
    u64 sync_waits{0};
    u64 pso_hits{0};
    u64 pso_compiles{0};
    u64 binary_archive_hits{0};
    bool jit_active{false};
    bool fastinterp_active{false};
    bool shader_jit_active{false};
    bool is_new_3ds{false};
    bool shaders_accurate_mul{true};
    bool memoryless_depth{false};
    bool metal4_active{false};
    bool metalfx_spatial_active{false};
    bool fi_active{false};
};

struct SwapStageSample {
    double prep_ms{0.0};
    double flush_ms{0.0};
    double pres_ms{0.0};
    double tick_ms{0.0};
    double drawable_wait_ms{0.0};
    u32 fb_cpu_uploads{0};
};

class LiveDebugLogger {
public:
    LiveDebugLogger() = default;
    ~LiveDebugLogger();

    void Open(const std::string& log_path, u32 resolution_scale, bool jit_active,
              bool fastinterp_active, bool shader_jit_active, bool is_new_3ds,
              bool shaders_accurate_mul, bool metal4_active, const std::string& gpu_name,
              const std::string& gpu_family);
    void Close();

    void RecordGuestFrame(double frame_ms, double cpu_ms, LiveMetrics& metrics,
                          Core::System& system, const SwapStageSample* swap_sample = nullptr);
    void ResetWindow(LiveMetrics& metrics, Core::System& system);
    void LogEvent(const char* tag, const std::string& message);

    PerfSnapshot LatestSnapshot() const;

private:
    struct PendingWindow {
        double game_fps{0.0};
        double sys_fps{0.0};
        double pres_fps{0.0};
        double interp_fps{0.0};
        double emu_pct{0.0};
        double p50{0.0};
        double p95{0.0};
        double p99{0.0};
        double avg_cpu_ms{0.0};
        double avg_gpu_ms{0.0};
        double avg_gpu_3ds_ms{0.0};
        double avg_fi_gpu_ms{0.0};
        double avg_present_gpu_ms{0.0};
        double avg_async_nd_ms{0.0};
        u64 d_async_nd_cnt{0};
        double avg_passes{0.0};
        double avg_draws{0.0};
        double wait_ms{0.0};
        double avg_prep_ms{0.0};
        double avg_flush_ms{0.0};
        double avg_pres_ms{0.0};
        double avg_tick_ms{0.0};
        double avg_dw_ms{0.0};
        u64 d_fb_cpu_uploads{0};
        u64 d_dup{0};
        u64 d_waits{0};
        u64 d_pso_hits{0};
        u64 d_pso_comp{0};
        u64 d_arch_hits{0};
        std::array<u64, LiveMetrics::kWaitReasonCount> d_wait_reasons{};
        std::array<u64, LiveMetrics::kWaitReasonCount> d_wait_reason_ns{};
        std::array<u64, LiveMetrics::kStreamBufCount> d_stream_buf_waits{};
        std::array<u64, LiveMetrics::kStreamBufCount> d_stream_buf_wait_ns{};
        std::array<u64, LiveMetrics::kStreamBufCount> d_stream_buf_wraps{};
        std::array<u64, LiveMetrics::kStreamBufCount> d_stream_buf_bytes{};
        std::array<u64, LiveMetrics::kStreamBufCount> d_stream_buf_self_flushes{};
        double avg_fl_enc_ms{0.0};
        double avg_fl_cbk_ms{0.0};
        double avg_fl_end_ms{0.0};
        double avg_fl_res_ms{0.0};
        double avg_fl_com_ms{0.0};
        u64 d_res_commits{0};
        u64 d_res_adds{0};
        u64 d_res_rems{0};
        std::array<u64, LiveMetrics::kTexAllocSiteCount> d_tex_alloc_count{};
        std::array<u64, LiveMetrics::kTexAllocSiteCount> d_tex_alloc_bytes{};
        u64 max_alloc_bytes{0};
        u32 max_alloc_w{0};
        u32 max_alloc_h{0};
        u32 max_alloc_site{static_cast<u32>(TexAllocSite::Other)};
        std::array<u64, LiveMetrics::kPicaDiagCount> d_pica_diag{};
        u64 d_pso_fallback{0};
        u32 pica_rt_fmt_mask{0};
        u32 pica_tex_fmt_mask{0};
        u32 pica_logic_op_mask{0};
        u64 cur_frames{0};
        u64 cur_presented{0};
        u64 cur_dup{0};
        u64 cur_passes{0};
        u64 cur_draws{0};
        u64 cur_waits{0};
        u64 cur_pso_hits{0};
        u64 cur_pso_comp{0};
        u64 cur_arch_hits{0};
        u32 resolution_scale{1};
        bool memoryless_depth{false};
        bool metalfx_spatial_active{false};
        bool fi_active{false};
        std::atomic<u32>* ram_mb_x10_out{nullptr};
        std::atomic<u32>* avail_ram_mb_out{nullptr};
        std::atomic<int>* thermal_state_out{nullptr};
    };

    struct PendingLogItem {
        bool is_window{false};
        PendingWindow window{};
        std::string raw_line;
    };

    static double QueryPhysFootprintMB();
    static u32 QueryAvailableMemoryMB();
    static int QueryThermalState();
    static void* WriterEntry(void* arg);
    void StartWriterLocked();
    void StopWriter();
    void WriterLoop();

    mutable std::mutex snapshot_mutex;
    std::mutex io_mutex;
    std::condition_variable io_cv;
    std::deque<PendingLogItem> io_queue;
    pthread_t io_pthread{};
    bool io_thread_created{false};
    bool io_stop{false};
    bool io_running{false};

    FILE* file{nullptr};
    u32 resolution_scale{1};
    bool jit_active{false};
    bool fastinterp_active{false};
    bool shader_jit_active{false};
    bool is_new_3ds{false};
    bool shaders_accurate_mul{true};
    bool metal4_active{false};

    // Owned exclusively by AzaharMetal.Emu (zero mutex lock on the per-frame fast path)
    std::chrono::steady_clock::time_point window_start{};
    std::array<double, 128> frame_ms_ring{};
    u32 frame_ms_count{0};
    double cpu_ms_accum{0.0};
    double prep_ms_accum{0.0};
    double flush_ms_accum{0.0};
    double pres_ms_accum{0.0};
    double tick_ms_accum{0.0};
    double dw_ms_accum{0.0};
    u64 fb_cpu_uploads_accum{0};
    u64 prev_guest_frames{0};
    u64 prev_presented_frames{0};
    u64 prev_interpolated_frames{0};
    u64 prev_duplicate_frames{0};
    u64 prev_render_passes{0};
    u64 prev_draw_calls{0};
    u64 prev_sync_waits{0};
    u64 prev_sync_wait_ns{0};
    std::array<u64, LiveMetrics::kWaitReasonCount> prev_wait_reasons{};
    std::array<u64, LiveMetrics::kWaitReasonCount> prev_wait_reason_ns{};
    std::array<u64, LiveMetrics::kStreamBufCount> prev_stream_buf_waits{};
    std::array<u64, LiveMetrics::kStreamBufCount> prev_stream_buf_wait_ns{};
    std::array<u64, LiveMetrics::kStreamBufCount> prev_stream_buf_wraps{};
    std::array<u64, LiveMetrics::kStreamBufCount> prev_stream_buf_bytes{};
    std::array<u64, LiveMetrics::kStreamBufCount> prev_stream_buf_self_flushes{};
    u64 prev_flush_end_enc_ns{0};
    u64 prev_flush_on_end_ns{0};
    u64 prev_flush_cb_end_ns{0};
    u64 prev_flush_residency_ns{0};
    u64 prev_flush_q_commit_ns{0};
    u64 prev_flush_residency_commits{0};
    u64 prev_residency_adds{0};
    u64 prev_residency_removes{0};
    std::array<u64, LiveMetrics::kTexAllocSiteCount> prev_tex_alloc_count{};
    std::array<u64, LiveMetrics::kTexAllocSiteCount> prev_tex_alloc_bytes{};
    std::array<u64, LiveMetrics::kPicaDiagCount> prev_pica_diag{};
    u64 prev_pso_fallback{0};
    u64 prev_gpu_time_ns{0};
    u64 prev_gpu_3ds_time_ns{0};
    u64 prev_gpu_present_ns{0};
    u64 prev_gpu_present_samples{0};
    u64 prev_async_nd_ns{0};
    u64 prev_async_nd_count{0};
    u64 prev_gpu_cmdbufs{0};
    u32 gpu_diag_window_counter{0};
    u32 pica_diag_window_counter{0};
    u64 last_logged_pica_sig{0};
    u64 prev_pso_hits{0};
    u64 prev_pso_compiles{0};
    u64 prev_archive_hits{0};
    PerfSnapshot snapshot{};
};

} // namespace Metal
