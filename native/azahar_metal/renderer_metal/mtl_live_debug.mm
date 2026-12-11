// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <Foundation/Foundation.h>
#include <mach/mach.h>

#include "core/core.h"
#include "core/core_timing.h"
#include "core/perf_stats.h"
#include "video_core/renderer_metal/mtl_live_debug.h"

namespace Metal {

LiveDebugLogger::~LiveDebugLogger() {
    Close();
}

void LiveDebugLogger::Open(const std::string& log_path, u32 scale, bool jit, bool fastinterp,
                           bool shader_jit, bool new_3ds, bool accurate_mul,
                           const std::string& gpu_name, const std::string& gpu_family) {
    std::scoped_lock lock{mutex};
    if (file != nullptr) {
        std::fclose(file);
        file = nullptr;
    }
    resolution_scale = scale;
    jit_active = jit;
    fastinterp_active = fastinterp;
    shader_jit_active = shader_jit;
    is_new_3ds = new_3ds;
    shaders_accurate_mul = accurate_mul;
    window_start = std::chrono::steady_clock::now();
    frame_ms_count = 0;
    cpu_ms_accum = 0.0;
    prev_guest_frames = 0;
    prev_presented_frames = 0;
    prev_duplicate_frames = 0;
    prev_render_passes = 0;
    prev_draw_calls = 0;
    prev_sync_waits = 0;
    prev_sync_wait_ns = 0;
    prev_gpu_time_ns = 0;
    prev_gpu_cmdbufs = 0;
    prev_pso_hits = 0;
    prev_pso_compiles = 0;
    prev_archive_hits = 0;
    snapshot = {};
    snapshot.resolution_scale = resolution_scale;
    snapshot.jit_active = jit_active;
    snapshot.fastinterp_active = fastinterp_active;
    snapshot.shader_jit_active = shader_jit_active;
    snapshot.is_new_3ds = is_new_3ds;
    snapshot.shaders_accurate_mul = shaders_accurate_mul;

    const char* cpu_label =
        jit_active ? "dynarmic_jit" : (fastinterp_active ? "fastinterp" : "interpreter");
    if (!log_path.empty()) {
        file = std::fopen(log_path.c_str(), "a");
        if (file != nullptr) {
            std::fprintf(file,
                         "[rb-metal] engine=azahar_metal backend=Metal-Native gpu=\"%s\" "
                         "family=%s scale=%ux model=%s cpu=%s shader_jit=%d accurate_mul=%d\n",
                         gpu_name.c_str(), gpu_family.c_str(), resolution_scale,
                         is_new_3ds ? "N3DS" : "O3DS", cpu_label, shader_jit_active ? 1 : 0,
                         shaders_accurate_mul ? 1 : 0);
            std::fflush(file);
        }
    }
}

void LiveDebugLogger::Close() {
    std::scoped_lock lock{mutex};
    if (file != nullptr) {
        std::fflush(file);
        std::fclose(file);
        file = nullptr;
    }
}

double LiveDebugLogger::QueryPhysFootprintMB() {
    task_vm_info_data_t vm_info{};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, reinterpret_cast<task_info_t>(&vm_info),
                  &count) == KERN_SUCCESS) {
        return static_cast<double>(vm_info.phys_footprint) / (1024.0 * 1024.0);
    }
    return 0.0;
}

int LiveDebugLogger::QueryThermalState() {
    @autoreleasepool {
        return static_cast<int>([NSProcessInfo processInfo].thermalState);
    }
}

void LiveDebugLogger::RecordGuestFrame(double frame_ms, double cpu_ms, LiveMetrics& metrics,
                                       Core::System& system) {
    std::scoped_lock lock{mutex};
    if (frame_ms_count < frame_ms_ring.size()) {
        frame_ms_ring[frame_ms_count++] = frame_ms;
    } else {
        frame_ms_ring[frame_ms_count % frame_ms_ring.size()] = frame_ms;
    }
    cpu_ms_accum += cpu_ms;

    const auto now = std::chrono::steady_clock::now();
    const double elapsed_s = std::chrono::duration<double>(now - window_start).count();
    if (elapsed_s < 1.0) {
        return;
    }

    // Query true core emulation speed, game FPS, and system VBlank FPS without activating
    // per-SVC/IPC Clock::now() detailed timing overhead (enable_detailed_timing = false).
    Core::PerfStats::Results core_perf{};
    if (system.perf_stats) {
        core_perf = system.perf_stats->GetAndResetStats(
            system.CoreTiming().GetGlobalTimeUs(), false);
    }

    const u64 cur_frames = metrics.guest_frames.load(std::memory_order_relaxed);
    const u64 cur_presented = metrics.presented_frames.load(std::memory_order_relaxed);
    const u64 cur_dup = metrics.duplicate_frames.load(std::memory_order_relaxed);
    const u64 cur_passes = metrics.render_passes.load(std::memory_order_relaxed);
    const u64 cur_draws = metrics.draw_calls.load(std::memory_order_relaxed);
    const u64 cur_waits = metrics.sync_waits.load(std::memory_order_relaxed);
    const u64 cur_wait_ns = metrics.sync_wait_ns.load(std::memory_order_relaxed);
    const u64 cur_gpu_ns = metrics.gpu_time_ns.load(std::memory_order_relaxed);
    const u64 cur_cmdbufs = metrics.gpu_cmdbuf_count.load(std::memory_order_relaxed);
    const u64 cur_pso_hits = metrics.pso_cache_hits.load(std::memory_order_relaxed);
    const u64 cur_pso_comp = metrics.pso_async_compiles.load(std::memory_order_relaxed) +
                             metrics.pso_sync_compiles.load(std::memory_order_relaxed);
    const u64 cur_arch_hits = metrics.binary_archive_hits.load(std::memory_order_relaxed);

    const u64 d_frames = cur_frames - prev_guest_frames;
    const u64 d_presented = cur_presented - prev_presented_frames;
    const u64 d_dup = cur_dup - prev_duplicate_frames;
    const u64 d_passes = cur_passes - prev_render_passes;
    const u64 d_draws = cur_draws - prev_draw_calls;
    const u64 d_waits = cur_waits - prev_sync_waits;
    const u64 d_wait_ns = cur_wait_ns - prev_sync_wait_ns;
    const u64 d_gpu_ns = cur_gpu_ns - prev_gpu_time_ns;
    const u64 d_pso_hits = cur_pso_hits - prev_pso_hits;
    const u64 d_pso_comp = cur_pso_comp - prev_pso_compiles;
    const u64 d_arch_hits = cur_arch_hits - prev_archive_hits;

    double p50 = 0.0, p95 = 0.0, p99 = 0.0;
    const u32 n = std::min<u32>(frame_ms_count, static_cast<u32>(frame_ms_ring.size()));
    if (n > 0) {
        std::array<double, 128> sorted{};
        std::copy_n(frame_ms_ring.begin(), n, sorted.begin());
        std::sort(sorted.begin(), sorted.begin() + n);
        p50 = sorted[(n - 1) * 50 / 100];
        p95 = sorted[(n - 1) * 95 / 100];
        p99 = sorted[(n - 1) * 99 / 100];
    }

    // Distinct core & renderer rates (never synthesize emulation speed from fps / 59.8312!).
    const double game_fps = core_perf.game_fps;
    const double sys_fps = core_perf.system_fps;
    const double pres_fps = static_cast<double>(d_presented) / elapsed_s;
    const double emu_pct = core_perf.emulation_speed * 100.0;
    const double avg_cpu_ms = (d_frames > 0) ? (cpu_ms_accum / static_cast<double>(d_frames)) : 0.0;
    const double avg_gpu_ms =
        (d_frames > 0) ? (static_cast<double>(d_gpu_ns) / 1.0e6 / static_cast<double>(d_frames))
                       : 0.0;
    const double ram_mb = QueryPhysFootprintMB();
    const int thermal = QueryThermalState();

    snapshot.native_fps = game_fps;
    snapshot.system_fps = sys_fps;
    snapshot.presented_fps = pres_fps;
    snapshot.emu_speed_pct = emu_pct;
    snapshot.frame_p50_ms = p50;
    snapshot.frame_p95_ms = p95;
    snapshot.frame_p99_ms = p99;
    snapshot.cpu_ms = avg_cpu_ms;
    snapshot.gpu_ms = avg_gpu_ms;
    snapshot.ram_mb = ram_mb;
    snapshot.thermal_state = thermal;
    snapshot.resolution_scale = resolution_scale;
    snapshot.guest_frames = cur_frames;
    snapshot.presented_frames = cur_presented;
    snapshot.duplicate_frames = cur_dup;
    snapshot.render_passes = cur_passes;
    snapshot.draw_calls = cur_draws;
    snapshot.sync_waits = cur_waits;
    snapshot.pso_hits = cur_pso_hits;
    snapshot.pso_compiles = cur_pso_comp;
    snapshot.binary_archive_hits = cur_arch_hits;
    snapshot.jit_active = jit_active;
    snapshot.fastinterp_active = fastinterp_active;
    snapshot.shader_jit_active = shader_jit_active;
    snapshot.is_new_3ds = is_new_3ds;
    snapshot.shaders_accurate_mul = shaders_accurate_mul;
    snapshot.memoryless_depth = metrics.memoryless_depth_active.load(std::memory_order_relaxed);

    const char* cpu_label =
        jit_active ? "dynarmic_jit" : (fastinterp_active ? "fastinterp" : "interpreter");
    if (file != nullptr) {
        const double avg_passes =
            d_frames > 0 ? static_cast<double>(d_passes) / static_cast<double>(d_frames) : 0.0;
        const double avg_draws =
            d_frames > 0 ? static_cast<double>(d_draws) / static_cast<double>(d_frames) : 0.0;
        const double wait_ms = static_cast<double>(d_wait_ns) / 1.0e6;
        std::fprintf(file,
                     "[rb-metal-perf] engine=azahar_metal game_fps=%.2f sys_fps=%.2f "
                     "pres_fps=%.2f dup=%llu emu=%.1f%% p50=%.2fms p95=%.2fms p99=%.2fms "
                     "cpu=%.2fms gpu=%.2fms passes=%.1f draws=%.1f waits=%llu(%.2fms) "
                     "pso_hit=%llu pso_comp=%llu arch_hit=%llu ram=%.1fMB thermal=%d "
                     "scale=%ux memless=%d cpu_mode=%s shader_jit=%d\n",
                     game_fps, sys_fps, pres_fps, static_cast<unsigned long long>(d_dup), emu_pct,
                     p50, p95, p99, avg_cpu_ms, avg_gpu_ms, avg_passes, avg_draws,
                     static_cast<unsigned long long>(d_waits), wait_ms,
                     static_cast<unsigned long long>(d_pso_hits),
                     static_cast<unsigned long long>(d_pso_comp),
                     static_cast<unsigned long long>(d_arch_hits), ram_mb, thermal,
                     resolution_scale, snapshot.memoryless_depth ? 1 : 0, cpu_label,
                     shader_jit_active ? 1 : 0);
        std::fflush(file);
    }

    window_start = now;
    frame_ms_count = 0;
    cpu_ms_accum = 0.0;
    prev_guest_frames = cur_frames;
    prev_presented_frames = cur_presented;
    prev_duplicate_frames = cur_dup;
    prev_render_passes = cur_passes;
    prev_draw_calls = cur_draws;
    prev_sync_waits = cur_waits;
    prev_sync_wait_ns = cur_wait_ns;
    prev_gpu_time_ns = cur_gpu_ns;
    prev_gpu_cmdbufs = cur_cmdbufs;
    prev_pso_hits = cur_pso_hits;
    prev_pso_compiles = cur_pso_comp;
    prev_archive_hits = cur_arch_hits;
}

void LiveDebugLogger::LogEvent(const char* tag, const std::string& message) {
    std::scoped_lock lock{mutex};
    if (file != nullptr) {
        std::fprintf(file, "[%s] %s\n", tag, message.c_str());
        std::fflush(file);
    }
}

PerfSnapshot LiveDebugLogger::LatestSnapshot() const {
    std::scoped_lock lock{mutex};
    return snapshot;
}

} // namespace Metal
