// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <Foundation/Foundation.h>
#import <TargetConditionals.h>
#include <mach/mach.h>
#if defined(__APPLE__) && TARGET_OS_IPHONE
#include <os/proc.h>
#endif
#include <cstdarg>
#include <pthread.h>

#include "common/settings.h"
#include "core/core.h"
#include "core/core_timing.h"
#include "core/perf_stats.h"
#include "video_core/renderer_metal/mtl_live_debug.h"

namespace Metal {

LiveDebugLogger::~LiveDebugLogger() {
    Close();
}

void* LiveDebugLogger::WriterEntry(void* arg) {
    static_cast<LiveDebugLogger*>(arg)->WriterLoop();
    return nullptr;
}

void LiveDebugLogger::StartWriterLocked() {
    if (io_running) return;
    io_stop = false;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    constexpr std::size_t kLogIoStackBytes = 1024u * 1024u;
    pthread_attr_setstacksize(&attr, kLogIoStackBytes);
    int rc = pthread_create(&io_pthread, &attr, &LiveDebugLogger::WriterEntry, this);
    if (rc != 0) {
        rc = pthread_create(&io_pthread, nullptr, &LiveDebugLogger::WriterEntry, this);
    }
    pthread_attr_destroy(&attr);
    if (rc == 0) {
        io_thread_created = true;
        io_running = true;
    } else {
        io_thread_created = false;
        io_running = false;
    }
}

void LiveDebugLogger::StopWriter() {
    pthread_t tid{};
    bool should_join = false;
    {
        std::scoped_lock lock{io_mutex};
        if (!io_running && !io_thread_created) return;
        io_stop = true;
        should_join = io_thread_created;
        tid = io_pthread;
        io_thread_created = false;
    }
    io_cv.notify_all();
    if (should_join) {
        pthread_join(tid, nullptr);
    }
    std::scoped_lock lock{io_mutex};
    io_running = false;
    io_stop = false;
    io_queue.clear();
}

void LiveDebugLogger::WriterLoop() {
    pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
    pthread_setname_np("AzaharMetal.LogIO");

    for (;;) {
        PendingLogItem item{};
        {
            std::unique_lock lock{io_mutex};
            io_cv.wait(lock, [this]() { return io_stop || !io_queue.empty(); });
            if (io_queue.empty() && io_stop) {
                break;
            }
            item = std::move(io_queue.front());
            io_queue.pop_front();
        }

        @autoreleasepool {
            @try {
                try {
                    if (!item.is_window) {
                        std::scoped_lock lock{io_mutex};
                        if (file != nullptr) {
                            std::fputs(item.raw_line.c_str(), file);
                            std::fflush(file);
                        }
                    } else {
                        // Run Mach VM footprint walk & NSProcessInfo thermal query off the
                        // emulation thread.
                        const double ram_mb = QueryPhysFootprintMB();
                        if (item.window.ram_mb_x10_out != nullptr && ram_mb > 0.0) {
                            const u32 clamped_x10 =
                                static_cast<u32>(std::clamp(ram_mb * 10.0, 0.0, 1000000.0));
                            item.window.ram_mb_x10_out->store(clamped_x10,
                                                              std::memory_order_relaxed);
                        }
                        const u32 avail_mb = QueryAvailableMemoryMB();
                        if (item.window.avail_ram_mb_out != nullptr && avail_mb > 0u) {
                            item.window.avail_ram_mb_out->store(avail_mb,
                                                                std::memory_order_relaxed);
                        }
                        const int thermal = QueryThermalState();
                        if (item.window.thermal_state_out != nullptr) {
                            item.window.thermal_state_out->store(thermal,
                                                                 std::memory_order_relaxed);
                        }
                        const auto& w = item.window;

                        u32 res_scale = 1;
                        bool jit = false;
                        bool fi = false;
                        bool sh_jit = false;
                        bool m4 = false;
                        {
                            std::scoped_lock slock{snapshot_mutex};
                            if (w.resolution_scale >= 1u && w.resolution_scale <= 10u) {
                                resolution_scale = w.resolution_scale;
                            }
                            snapshot.native_fps = w.game_fps;
                            snapshot.system_fps = w.sys_fps;
                            snapshot.presented_fps = w.pres_fps;
                            snapshot.interpolated_fps = w.interp_fps;
                            snapshot.emu_speed_pct = w.emu_pct;
                            snapshot.frame_p50_ms = w.p50;
                            snapshot.frame_p95_ms = w.p95;
                            snapshot.frame_p99_ms = w.p99;
                            snapshot.cpu_ms = w.avg_cpu_ms;
                            snapshot.gpu_ms = w.avg_gpu_ms;
                            snapshot.present_gpu_ms = w.avg_present_gpu_ms;
                            snapshot.ram_mb = ram_mb;
                            snapshot.thermal_state = thermal;
                            snapshot.resolution_scale = resolution_scale;
                            snapshot.guest_frames = w.cur_frames;
                            snapshot.presented_frames = w.cur_presented;
                            snapshot.duplicate_frames = w.cur_dup;
                            snapshot.render_passes = w.cur_passes;
                            snapshot.draw_calls = w.cur_draws;
                            snapshot.sync_waits = w.cur_waits;
                            snapshot.pso_hits = w.cur_pso_hits;
                            snapshot.pso_compiles = w.cur_pso_comp;
                            snapshot.binary_archive_hits = w.cur_arch_hits;
                            snapshot.jit_active = jit_active;
                            snapshot.fastinterp_active = fastinterp_active;
                            snapshot.shader_jit_active = shader_jit_active;
                            snapshot.is_new_3ds = is_new_3ds;
                            snapshot.shaders_accurate_mul = shaders_accurate_mul;
                            snapshot.memoryless_depth = w.memoryless_depth;
                            snapshot.metal4_active = metal4_active;
                            snapshot.metalfx_spatial_active = w.metalfx_spatial_active;
                            snapshot.fi_active = w.fi_active;
                            res_scale = resolution_scale;
                            jit = jit_active;
                            fi = fastinterp_active;
                            sh_jit = shader_jit_active;
                            m4 = metal4_active;
                        }

                        const char* cpu_label =
                            jit ? "dynarmic_jit" : (fi ? "fastinterp" : "interpreter");
                        std::scoped_lock lock{io_mutex};
                        if (file != nullptr) {
                            std::fprintf(
                                file,
                                "[rb-metal-perf] engine=azahar_metal game_fps=%.2f sys_fps=%.2f "
                                "pres_fps=%.2f dup=%llu emu=%.1f%% p50=%.2fms p95=%.2fms "
                                "p99=%.2fms cpu=%.2fms gpu=%.2fms passes=%.1f draws=%.1f "
                                "waits=%llu(%.2fms) pso_hit=%llu pso_comp=%llu arch_hit=%llu "
                                "ram=%.1fMB thermal=%d scale=%ux memless=%d cpu_mode=%s "
                                "shader_jit=%d api=%s mfx=%d fi=%d interp_fps=%.2f\n",
                                w.game_fps, w.sys_fps, w.pres_fps,
                                static_cast<unsigned long long>(w.d_dup), w.emu_pct, w.p50, w.p95,
                                w.p99, w.avg_cpu_ms, w.avg_gpu_ms, w.avg_passes, w.avg_draws,
                                static_cast<unsigned long long>(w.d_waits), w.wait_ms,
                                static_cast<unsigned long long>(w.d_pso_hits),
                                static_cast<unsigned long long>(w.d_pso_comp),
                                static_cast<unsigned long long>(w.d_arch_hits), ram_mb, thermal,
                                res_scale, w.memoryless_depth ? 1 : 0, cpu_label, sh_jit ? 1 : 0,
                                m4 ? "metal4" : "metal3",
                                w.metalfx_spatial_active ? 1 : 0,
                                w.fi_active ? 1 : 0,
                                w.interp_fps);
                            static_assert(LiveMetrics::kPicaDiagCount <= 31,
                                          "PicaDiagStat exceeds 31-bit presence mask");
                            u32 pica_present_mask = 0u;
                            for (std::size_t p = 0; p < LiveMetrics::kPicaDiagCount; ++p) {
                                if (w.d_pica_diag[p] > 0) {
                                    pica_present_mask |= (1u << static_cast<u32>(p));
                                }
                            }
                            if (w.d_pso_fallback > 0) {
                                pica_present_mask |= (1u << 31u);
                            }
                            const bool has_pica_diag =
                                w.pica_rt_fmt_mask != 0u || w.pica_tex_fmt_mask != 0u ||
                                w.pica_logic_op_mask != 0u || pica_present_mask != 0u;
                            u64 pica_sig = 0ULL;
                            if (has_pica_diag) {
                                pica_sig = (static_cast<u64>(pica_present_mask) << 32) ^
                                           (static_cast<u64>(w.pica_rt_fmt_mask & 0xFFu) << 24) ^
                                           (static_cast<u64>(w.pica_tex_fmt_mask & 0xFFFFu) << 8) ^
                                           static_cast<u64>(w.pica_logic_op_mask & 0xFFFFu);
                                if (pica_sig == 0ULL) {
                                    pica_sig = 1ULL;
                                }
                            }
                            const bool diag_urgent =
                                w.d_waits > 0 || w.avg_cpu_ms >= 1.5 || w.avg_fl_res_ms >= 0.5 ||
                                w.d_res_adds >= 8;
                            const bool diag_gpu_periodic =
                                !diag_urgent && (w.avg_gpu_ms >= 14.5 || w.avg_fi_gpu_ms > 0.0) &&
                                ((++gpu_diag_window_counter % 4u) == 1u);
                            const bool diag_pica_changed =
                                has_pica_diag && (pica_sig != last_logged_pica_sig);
                            const bool diag_pica_periodic =
                                !diag_urgent && !diag_gpu_periodic && !diag_pica_changed &&
                                has_pica_diag && ((++pica_diag_window_counter % 4u) == 1u);
                            if (diag_urgent || diag_gpu_periodic || diag_pica_changed ||
                                diag_pica_periodic) {
                                if (has_pica_diag) {
                                    last_logged_pica_sig = pica_sig;
                                }
                                static constexpr std::array<const char*,
                                                            LiveMetrics::kWaitReasonCount>
                                    kWaitNames = {
                                        "d24s8_fast",    "d24s8_qfull",   "dl_sync_other",
                                        "slot_reuse",    "stream_buf",    "present_ring",
                                        "limit_inflight","present_slot4", "cmd_slot4",
                                        "other",
                                    };
                                static constexpr std::array<const char*,
                                                            LiveMetrics::kStreamBufCount>
                                    kStreamBufNames = {
                                        "vtx", "idx", "ubo", "lut_lf", "lut_rg", "lut_rgba",
                                        "up",  "dl",
                                    };
                                static constexpr std::array<const char*,
                                                            LiveMetrics::kTexAllocSiteCount>
                                    kTexAllocSiteNames = {
                                        "rot", "cur", "binit", "base", "copy",
                                        "sc",  "sh",  "mat",   "oth",
                                    };
                                static constexpr std::array<const char*,
                                                            LiveMetrics::kPicaDiagCount>
                                    kPicaDiagNames = {
                                        "rgb8",  "rt16",  "mm_hw", "mm_fb", "lop",   "shw",
                                        "sh2",   "shc",   "cube",  "ptx",   "fog",   "gas",
                                        "p2a",   "lit2s", "fbc",   "pmask", "wbuf",  "dmap",
                                        "r_d2r", "r_r2d", "r_p16",
                                    };
                                char diag_buf[1536];
                                int pos = 0;
                                auto append_fmt = [&](const char* fmt, ...) {
                                    if (pos >= static_cast<int>(sizeof(diag_buf)) - 1) {
                                        return;
                                    }
                                    const std::size_t rem =
                                        sizeof(diag_buf) - static_cast<std::size_t>(pos);
                                    va_list args;
                                    va_start(args, fmt);
                                    const int written =
                                        std::vsnprintf(diag_buf + pos, rem, fmt, args);
                                    va_end(args);
                                    if (written > 0) {
                                        if (static_cast<std::size_t>(written) >= rem) {
                                            pos = static_cast<int>(sizeof(diag_buf)) - 1;
                                        } else {
                                            pos += written;
                                        }
                                    }
                                };
                                append_fmt(
                                    "[rb-metal-diag] swap=%.2f/%.2f/%.2f/%.2f/%.2fms fb_cpu=%llu",
                                    w.avg_prep_ms, w.avg_flush_ms, w.avg_pres_ms, w.avg_tick_ms,
                                    w.avg_dw_ms,
                                    static_cast<unsigned long long>(w.d_fb_cpu_uploads));
                                if (w.avg_gpu_3ds_ms > 0.0 || w.avg_fi_gpu_ms > 0.0 ||
                                    w.d_async_nd_cnt > 0) {
                                    append_fmt(
                                        " gpu_3ds=%.2fms gpu_fi=%.2fms fi_nd=%.2fms(%llu)",
                                        w.avg_gpu_3ds_ms, w.avg_fi_gpu_ms, w.avg_async_nd_ms,
                                        static_cast<unsigned long long>(w.d_async_nd_cnt));
                                }
                                for (std::size_t r = 0; r < LiveMetrics::kWaitReasonCount; ++r) {
                                    if (w.d_wait_reasons[r] > 0) {
                                        append_fmt(
                                            " w_%s=%llu(%.2fms)", kWaitNames[r],
                                            static_cast<unsigned long long>(w.d_wait_reasons[r]),
                                            static_cast<double>(w.d_wait_reason_ns[r]) / 1.0e6);
                                    }
                                }
                                append_fmt(
                                    " fl=%.2f/%.2f/%.2f/%.2f/%.2fms res_n=%llu(+%llu/-%llu)",
                                    w.avg_fl_enc_ms, w.avg_fl_cbk_ms, w.avg_fl_end_ms,
                                    w.avg_fl_res_ms, w.avg_fl_com_ms,
                                    static_cast<unsigned long long>(w.d_res_commits),
                                    static_cast<unsigned long long>(w.d_res_adds),
                                    static_cast<unsigned long long>(w.d_res_rems));
                                u64 total_tex_allocs = 0;
                                u64 total_tex_bytes = 0;
                                for (std::size_t s = 0; s < LiveMetrics::kTexAllocSiteCount; ++s) {
                                    total_tex_allocs += w.d_tex_alloc_count[s];
                                    total_tex_bytes += w.d_tex_alloc_bytes[s];
                                }
                                if (total_tex_allocs > 0) {
                                    append_fmt(" alloc=");
                                    bool first_site = true;
                                    for (std::size_t s = 0; s < LiveMetrics::kTexAllocSiteCount;
                                         ++s) {
                                        if (w.d_tex_alloc_count[s] == 0) continue;
                                        append_fmt("%s%s:%llu(%.1fMB)", first_site ? "" : ",",
                                                   kTexAllocSiteNames[s],
                                                   static_cast<unsigned long long>(
                                                       w.d_tex_alloc_count[s]),
                                                   static_cast<double>(w.d_tex_alloc_bytes[s]) /
                                                       (1024.0 * 1024.0));
                                        first_site = false;
                                    }
                                    if (w.max_alloc_bytes > 0) {
                                        const std::size_t ms =
                                            (w.max_alloc_site < LiveMetrics::kTexAllocSiteCount)
                                                ? static_cast<std::size_t>(w.max_alloc_site)
                                                : static_cast<std::size_t>(TexAllocSite::Other);
                                        append_fmt(" max_alloc=%ux%u(%.1fMB@%s,tot=%.1fMB)",
                                                   w.max_alloc_w, w.max_alloc_h,
                                                   static_cast<double>(w.max_alloc_bytes) /
                                                       (1024.0 * 1024.0),
                                                   kTexAllocSiteNames[ms],
                                                   static_cast<double>(total_tex_bytes) /
                                                       (1024.0 * 1024.0));
                                    }
                                }
                                for (std::size_t b = 0; b < LiveMetrics::kStreamBufCount; ++b) {
                                    if (w.d_stream_buf_waits[b] > 0 ||
                                        w.d_stream_buf_wraps[b] > 0) {
                                        append_fmt(
                                            " sb_%s=%llu(%.1fms,%lluw,%.1fMB,%llusf)",
                                            kStreamBufNames[b],
                                            static_cast<unsigned long long>(
                                                w.d_stream_buf_waits[b]),
                                            static_cast<double>(w.d_stream_buf_wait_ns[b]) / 1.0e6,
                                            static_cast<unsigned long long>(
                                                w.d_stream_buf_wraps[b]),
                                            static_cast<double>(w.d_stream_buf_bytes[b]) /
                                                (1024.0 * 1024.0),
                                            static_cast<unsigned long long>(
                                                w.d_stream_buf_self_flushes[b]));
                                    }
                                }
                                if (has_pica_diag) {
                                    append_fmt(" pica=rt=0x%x,tf=0x%x", w.pica_rt_fmt_mask,
                                               w.pica_tex_fmt_mask);
                                    if (w.pica_logic_op_mask != 0u) {
                                        append_fmt(",lopm=0x%x", w.pica_logic_op_mask);
                                    }
                                    for (std::size_t p = 0; p < LiveMetrics::kPicaDiagCount; ++p) {
                                        if (w.d_pica_diag[p] > 0) {
                                            append_fmt(",%s:%llu", kPicaDiagNames[p],
                                                       static_cast<unsigned long long>(
                                                           w.d_pica_diag[p]));
                                        }
                                    }
                                    if (w.d_pso_fallback > 0) {
                                        append_fmt(",pso_fb:%llu",
                                                   static_cast<unsigned long long>(
                                                       w.d_pso_fallback));
                                    }
                                }
                                diag_buf[pos] = '\0';
                                std::fprintf(file, "%s\n", diag_buf);
                            }
                            std::fflush(file);
                        }
                    }
                } catch (...) {
                }
            } @catch (NSException*) {
            }
        }
    }
}

void LiveDebugLogger::Open(const std::string& log_path, u32 scale, bool jit, bool fastinterp,
                           bool shader_jit, bool new_3ds, bool accurate_mul, bool metal4,
                           const std::string& gpu_name, const std::string& gpu_family) {
    Close();
    {
        std::scoped_lock slock{snapshot_mutex};
        resolution_scale = scale;
        jit_active = jit;
        fastinterp_active = fastinterp;
        shader_jit_active = shader_jit;
        is_new_3ds = new_3ds;
        shaders_accurate_mul = accurate_mul;
        metal4_active = metal4;
        snapshot = {};
        snapshot.resolution_scale = resolution_scale;
        snapshot.jit_active = jit_active;
        snapshot.fastinterp_active = fastinterp_active;
        snapshot.shader_jit_active = shader_jit_active;
        snapshot.is_new_3ds = is_new_3ds;
        snapshot.shaders_accurate_mul = shaders_accurate_mul;
        snapshot.metal4_active = metal4_active;
    }

    window_start = std::chrono::steady_clock::now();
    frame_ms_count = 0;
    cpu_ms_accum = 0.0;
    prep_ms_accum = 0.0;
    flush_ms_accum = 0.0;
    pres_ms_accum = 0.0;
    tick_ms_accum = 0.0;
    dw_ms_accum = 0.0;
    fb_cpu_uploads_accum = 0;
    prev_guest_frames = 0;
    prev_presented_frames = 0;
    prev_interpolated_frames = 0;
    prev_duplicate_frames = 0;
    prev_render_passes = 0;
    prev_draw_calls = 0;
    prev_sync_waits = 0;
    prev_sync_wait_ns = 0;
    prev_wait_reasons.fill(0);
    prev_wait_reason_ns.fill(0);
    prev_stream_buf_waits.fill(0);
    prev_stream_buf_wait_ns.fill(0);
    prev_stream_buf_wraps.fill(0);
    prev_stream_buf_bytes.fill(0);
    prev_stream_buf_self_flushes.fill(0);
    prev_flush_end_enc_ns = 0;
    prev_flush_on_end_ns = 0;
    prev_flush_cb_end_ns = 0;
    prev_flush_residency_ns = 0;
    prev_flush_q_commit_ns = 0;
    prev_flush_residency_commits = 0;
    prev_residency_adds = 0;
    prev_residency_removes = 0;
    prev_tex_alloc_count.fill(0);
    prev_tex_alloc_bytes.fill(0);
    prev_pica_diag.fill(0);
    prev_pso_fallback = 0;
    prev_gpu_time_ns = 0;
    prev_gpu_3ds_time_ns = 0;
    prev_async_nd_ns = 0;
    prev_async_nd_count = 0;
    prev_gpu_cmdbufs = 0;
    gpu_diag_window_counter = 0;
    pica_diag_window_counter = 0;
    last_logged_pica_sig = 0;
    prev_pso_hits = 0;
    prev_pso_compiles = 0;
    prev_archive_hits = 0;

    const char* cpu_label =
        jit ? "dynarmic_jit" : (fastinterp ? "fastinterp" : "interpreter");
    std::scoped_lock lock{io_mutex};
    if (!log_path.empty()) {
        file = std::fopen(log_path.c_str(), "a");
        if (file != nullptr) {
            std::fprintf(file,
                         "[rb-metal] engine=azahar_metal backend=Metal-Native api=%s gpu=\"%s\" "
                         "family=%s scale=%ux model=%s cpu=%s shader_jit=%d accurate_mul=%d\n",
                         metal4 ? "metal4" : "metal3", gpu_name.c_str(), gpu_family.c_str(), scale,
                         new_3ds ? "N3DS" : "O3DS", cpu_label, shader_jit ? 1 : 0,
                         accurate_mul ? 1 : 0);
            std::fflush(file);
        }
    }
    StartWriterLocked();
}

void LiveDebugLogger::Close() {
    StopWriter();
    std::scoped_lock lock{io_mutex};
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

u32 LiveDebugLogger::QueryAvailableMemoryMB() {
#if defined(__APPLE__) && TARGET_OS_IPHONE
    if (@available(iOS 13.0, *)) {
        const size_t avail = os_proc_available_memory();
        return static_cast<u32>(avail / (1024u * 1024u));
    }
#endif
    return 0u;
}

int LiveDebugLogger::QueryThermalState() {
    @autoreleasepool {
        return static_cast<int>([NSProcessInfo processInfo].thermalState);
    }
}

void LiveDebugLogger::ResetWindow(LiveMetrics& metrics, Core::System& system) {
    if (system.perf_stats) {
        (void)system.perf_stats->GetAndResetStats(system.CoreTiming().GetGlobalTimeUs(), false);
    }
    window_start = std::chrono::steady_clock::now();
    frame_ms_count = 0;
    cpu_ms_accum = 0.0;
    prep_ms_accum = 0.0;
    flush_ms_accum = 0.0;
    pres_ms_accum = 0.0;
    tick_ms_accum = 0.0;
    dw_ms_accum = 0.0;
    fb_cpu_uploads_accum = 0;
    prev_guest_frames = metrics.guest_frames.load(std::memory_order_relaxed);
    prev_presented_frames = metrics.presented_frames.load(std::memory_order_relaxed);
    prev_interpolated_frames = metrics.interpolated_frames.load(std::memory_order_relaxed);
    prev_duplicate_frames = metrics.duplicate_frames.load(std::memory_order_relaxed);
    prev_render_passes = metrics.render_passes.load(std::memory_order_relaxed);
    prev_draw_calls = metrics.draw_calls.load(std::memory_order_relaxed);
    prev_sync_waits = metrics.sync_waits.load(std::memory_order_relaxed);
    prev_sync_wait_ns = metrics.sync_wait_ns.load(std::memory_order_relaxed);
    for (std::size_t r = 0; r < LiveMetrics::kWaitReasonCount; ++r) {
        prev_wait_reasons[r] = metrics.sync_wait_reasons[r].load(std::memory_order_relaxed);
        prev_wait_reason_ns[r] = metrics.sync_wait_reason_ns[r].load(std::memory_order_relaxed);
    }
    for (std::size_t b = 0; b < LiveMetrics::kStreamBufCount; ++b) {
        prev_stream_buf_waits[b] = metrics.stream_buf_waits[b].load(std::memory_order_relaxed);
        prev_stream_buf_wait_ns[b] = metrics.stream_buf_wait_ns[b].load(std::memory_order_relaxed);
        prev_stream_buf_wraps[b] = metrics.stream_buf_wraps[b].load(std::memory_order_relaxed);
        prev_stream_buf_bytes[b] = metrics.stream_buf_bytes[b].load(std::memory_order_relaxed);
        prev_stream_buf_self_flushes[b] =
            metrics.stream_buf_self_flushes[b].load(std::memory_order_relaxed);
    }
    prev_flush_end_enc_ns = metrics.flush_end_enc_ns.load(std::memory_order_relaxed);
    prev_flush_on_end_ns = metrics.flush_on_end_ns.load(std::memory_order_relaxed);
    prev_flush_cb_end_ns = metrics.flush_cb_end_ns.load(std::memory_order_relaxed);
    prev_flush_residency_ns = metrics.flush_residency_ns.load(std::memory_order_relaxed);
    prev_flush_q_commit_ns = metrics.flush_q_commit_ns.load(std::memory_order_relaxed);
    prev_flush_residency_commits =
        metrics.flush_residency_commits.load(std::memory_order_relaxed);
    prev_residency_adds = metrics.residency_adds.load(std::memory_order_relaxed);
    prev_residency_removes = metrics.residency_removes.load(std::memory_order_relaxed);
    for (std::size_t s = 0; s < LiveMetrics::kTexAllocSiteCount; ++s) {
        prev_tex_alloc_count[s] = metrics.tex_alloc_count[s].load(std::memory_order_relaxed);
        prev_tex_alloc_bytes[s] = metrics.tex_alloc_bytes[s].load(std::memory_order_relaxed);
    }
    metrics.win_max_alloc_bytes.store(0, std::memory_order_relaxed);
    for (std::size_t p = 0; p < LiveMetrics::kPicaDiagCount; ++p) {
        prev_pica_diag[p] = metrics.pica_diag[p].load(std::memory_order_relaxed);
    }
    prev_pso_fallback = metrics.pso_fallback_draws.load(std::memory_order_relaxed);
    metrics.pica_rt_fmt_mask.store(0, std::memory_order_relaxed);
    metrics.pica_tex_fmt_mask.store(0, std::memory_order_relaxed);
    metrics.pica_logic_op_mask.store(0, std::memory_order_relaxed);
    prev_gpu_time_ns = metrics.gpu_time_ns.load(std::memory_order_relaxed);
    prev_gpu_3ds_time_ns = metrics.gpu_3ds_time_ns.load(std::memory_order_relaxed);
    prev_gpu_present_ns = metrics.gpu_present_time_ns.load(std::memory_order_relaxed);
    prev_gpu_present_samples = metrics.gpu_present_samples.load(std::memory_order_relaxed);
    prev_async_nd_ns = metrics.async_nd_ns.load(std::memory_order_relaxed);
    prev_async_nd_count = metrics.async_nd_count.load(std::memory_order_relaxed);
    prev_gpu_cmdbufs = metrics.gpu_cmdbuf_count.load(std::memory_order_relaxed);
    prev_pso_hits = metrics.pso_cache_hits.load(std::memory_order_relaxed);
    prev_pso_compiles = metrics.pso_async_compiles.load(std::memory_order_relaxed) +
                        metrics.pso_sync_compiles.load(std::memory_order_relaxed);
    prev_archive_hits = metrics.binary_archive_hits.load(std::memory_order_relaxed);
}

void LiveDebugLogger::RecordGuestFrame(double frame_ms, double cpu_ms, LiveMetrics& metrics,
                                       Core::System& system, const SwapStageSample* swap_sample) {
    // Fast per-frame path: zero mutex locks, zero I/O, zero Mach syscalls on AzaharMetal.Emu.
    if (frame_ms_count < frame_ms_ring.size()) {
        frame_ms_ring[frame_ms_count++] = frame_ms;
    } else {
        frame_ms_ring[frame_ms_count % frame_ms_ring.size()] = frame_ms;
    }
    cpu_ms_accum += cpu_ms;
    if (swap_sample != nullptr) {
        prep_ms_accum += swap_sample->prep_ms;
        flush_ms_accum += swap_sample->flush_ms;
        pres_ms_accum += swap_sample->pres_ms;
        tick_ms_accum += swap_sample->tick_ms;
        dw_ms_accum += swap_sample->drawable_wait_ms;
        fb_cpu_uploads_accum += swap_sample->fb_cpu_uploads;
    }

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
    const u64 cur_interp = metrics.interpolated_frames.load(std::memory_order_relaxed);
    const u64 cur_dup = metrics.duplicate_frames.load(std::memory_order_relaxed);
    const u64 cur_passes = metrics.render_passes.load(std::memory_order_relaxed);
    const u64 cur_draws = metrics.draw_calls.load(std::memory_order_relaxed);
    const u64 cur_waits = metrics.sync_waits.load(std::memory_order_relaxed);
    const u64 cur_wait_ns = metrics.sync_wait_ns.load(std::memory_order_relaxed);
    std::array<u64, LiveMetrics::kWaitReasonCount> cur_wait_reasons{};
    std::array<u64, LiveMetrics::kWaitReasonCount> cur_wait_reason_ns{};
    if (cur_waits != prev_sync_waits) {
        for (std::size_t r = 0; r < LiveMetrics::kWaitReasonCount; ++r) {
            cur_wait_reasons[r] = metrics.sync_wait_reasons[r].load(std::memory_order_relaxed);
            cur_wait_reason_ns[r] = metrics.sync_wait_reason_ns[r].load(std::memory_order_relaxed);
        }
    } else {
        cur_wait_reasons = prev_wait_reasons;
        cur_wait_reason_ns = prev_wait_reason_ns;
    }
    std::array<u64, LiveMetrics::kStreamBufCount> cur_sb_waits{};
    std::array<u64, LiveMetrics::kStreamBufCount> cur_sb_wait_ns{};
    std::array<u64, LiveMetrics::kStreamBufCount> cur_sb_wraps{};
    std::array<u64, LiveMetrics::kStreamBufCount> cur_sb_bytes{};
    std::array<u64, LiveMetrics::kStreamBufCount> cur_sb_self_flushes{};
    for (std::size_t b = 0; b < LiveMetrics::kStreamBufCount; ++b) {
        cur_sb_waits[b] = metrics.stream_buf_waits[b].load(std::memory_order_relaxed);
        cur_sb_wait_ns[b] = metrics.stream_buf_wait_ns[b].load(std::memory_order_relaxed);
        cur_sb_wraps[b] = metrics.stream_buf_wraps[b].load(std::memory_order_relaxed);
        cur_sb_bytes[b] = metrics.stream_buf_bytes[b].load(std::memory_order_relaxed);
        cur_sb_self_flushes[b] =
            metrics.stream_buf_self_flushes[b].load(std::memory_order_relaxed);
    }
    const u64 cur_fl_enc_ns = metrics.flush_end_enc_ns.load(std::memory_order_relaxed);
    const u64 cur_fl_cbk_ns = metrics.flush_on_end_ns.load(std::memory_order_relaxed);
    const u64 cur_fl_end_ns = metrics.flush_cb_end_ns.load(std::memory_order_relaxed);
    const u64 cur_fl_res_ns = metrics.flush_residency_ns.load(std::memory_order_relaxed);
    const u64 cur_fl_com_ns = metrics.flush_q_commit_ns.load(std::memory_order_relaxed);
    const u64 cur_res_commits = metrics.flush_residency_commits.load(std::memory_order_relaxed);
    const u64 cur_res_adds = metrics.residency_adds.load(std::memory_order_relaxed);
    const u64 cur_res_rems = metrics.residency_removes.load(std::memory_order_relaxed);
    std::array<u64, LiveMetrics::kTexAllocSiteCount> cur_tex_alloc_count{};
    std::array<u64, LiveMetrics::kTexAllocSiteCount> cur_tex_alloc_bytes{};
    for (std::size_t s = 0; s < LiveMetrics::kTexAllocSiteCount; ++s) {
        cur_tex_alloc_count[s] = metrics.tex_alloc_count[s].load(std::memory_order_relaxed);
        cur_tex_alloc_bytes[s] = metrics.tex_alloc_bytes[s].load(std::memory_order_relaxed);
    }
    const u64 win_max_bytes = metrics.win_max_alloc_bytes.exchange(0, std::memory_order_relaxed);
    const u32 win_max_w = metrics.win_max_alloc_w.load(std::memory_order_relaxed);
    const u32 win_max_h = metrics.win_max_alloc_h.load(std::memory_order_relaxed);
    const u32 win_max_site = metrics.win_max_alloc_site.load(std::memory_order_relaxed);
    std::array<u64, LiveMetrics::kPicaDiagCount> cur_pica_diag{};
    for (std::size_t p = 0; p < LiveMetrics::kPicaDiagCount; ++p) {
        cur_pica_diag[p] = metrics.pica_diag[p].load(std::memory_order_relaxed);
    }
    const u64 cur_pso_fallback = metrics.pso_fallback_draws.load(std::memory_order_relaxed);
    const u32 win_pica_rt_fmt_mask =
        metrics.pica_rt_fmt_mask.exchange(0, std::memory_order_relaxed);
    const u32 win_pica_tex_fmt_mask =
        metrics.pica_tex_fmt_mask.exchange(0, std::memory_order_relaxed);
    const u32 win_pica_logic_op_mask =
        metrics.pica_logic_op_mask.exchange(0, std::memory_order_relaxed);
    const u64 cur_gpu_ns = metrics.gpu_time_ns.load(std::memory_order_relaxed);
    const u64 cur_gpu_3ds_ns = metrics.gpu_3ds_time_ns.load(std::memory_order_relaxed);
    const u64 cur_gpu_pres_ns = metrics.gpu_present_time_ns.load(std::memory_order_relaxed);
    const u64 cur_gpu_pres_samples = metrics.gpu_present_samples.load(std::memory_order_relaxed);
    const u64 cur_async_nd_ns = metrics.async_nd_ns.load(std::memory_order_relaxed);
    const u64 cur_async_nd_cnt = metrics.async_nd_count.load(std::memory_order_relaxed);
    const u64 cur_cmdbufs = metrics.gpu_cmdbuf_count.load(std::memory_order_relaxed);
    const u64 cur_pso_hits = metrics.pso_cache_hits.load(std::memory_order_relaxed);
    const u64 cur_pso_comp = metrics.pso_async_compiles.load(std::memory_order_relaxed) +
                             metrics.pso_sync_compiles.load(std::memory_order_relaxed);
    const u64 cur_arch_hits = metrics.binary_archive_hits.load(std::memory_order_relaxed);

    const u64 d_frames = cur_frames - prev_guest_frames;
    const u64 d_presented = cur_presented - prev_presented_frames;
    const u64 d_interp = cur_interp - prev_interpolated_frames;
    const u64 d_dup = cur_dup - prev_duplicate_frames;
    const u64 d_passes = cur_passes - prev_render_passes;
    const u64 d_draws = cur_draws - prev_draw_calls;
    const u64 d_waits = cur_waits - prev_sync_waits;
    const u64 d_wait_ns = cur_wait_ns - prev_sync_wait_ns;
    const u64 d_gpu_ns = cur_gpu_ns - prev_gpu_time_ns;
    const u64 d_gpu_3ds_ns = cur_gpu_3ds_ns - prev_gpu_3ds_time_ns;
    const u64 d_gpu_pres_ns = cur_gpu_pres_ns - prev_gpu_present_ns;
    const u64 d_gpu_pres_samples = cur_gpu_pres_samples - prev_gpu_present_samples;
    const u64 d_async_nd_ns = cur_async_nd_ns - prev_async_nd_ns;
    const u64 d_async_nd_cnt = cur_async_nd_cnt - prev_async_nd_count;
    const u64 d_pso_hits = cur_pso_hits - prev_pso_hits;
    const u64 d_pso_comp = cur_pso_comp - prev_pso_compiles;
    const u64 d_arch_hits = cur_arch_hits - prev_archive_hits;

    double p50 = 0.0, p95 = 0.0, p99 = 0.0;
    const u32 n = std::min<u32>(frame_ms_count, static_cast<u32>(frame_ms_ring.size()));
    if (n > 0) {
        std::array<double, 128> sorted{};
        std::copy_n(frame_ms_ring.begin(), n, sorted.begin());
        std::sort(sorted.begin(), sorted.begin() + n);
        // Nearest-rank percentiles: ceil(p * n / 100) - 1 so single-frame stalls in 1s windows
        // (n = 36..60) are faithfully captured in p99 instead of silently masked by integer floor!
        const auto nearest_rank = [n](u32 pct) -> u32 {
            const u32 rank = (n * pct + 99u) / 100u;
            return std::min<u32>(n - 1u, rank > 0u ? (rank - 1u) : 0u);
        };
        p50 = sorted[nearest_rank(50u)];
        p95 = sorted[nearest_rank(95u)];
        p99 = sorted[nearest_rank(99u)];
    }

    PendingLogItem item{};
    item.is_window = true;
    item.window.game_fps = core_perf.game_fps;
    item.window.sys_fps = core_perf.system_fps;
    item.window.pres_fps = static_cast<double>(d_presented) / elapsed_s;
    item.window.interp_fps = static_cast<double>(d_interp) / elapsed_s;
    item.window.emu_pct = core_perf.emulation_speed * 100.0;
    item.window.p50 = p50;
    item.window.p95 = p95;
    item.window.p99 = p99;
    item.window.avg_cpu_ms =
        (d_frames > 0) ? (cpu_ms_accum / static_cast<double>(d_frames)) : 0.0;
    item.window.avg_prep_ms =
        (d_frames > 0) ? (prep_ms_accum / static_cast<double>(d_frames)) : 0.0;
    item.window.avg_flush_ms =
        (d_frames > 0) ? (flush_ms_accum / static_cast<double>(d_frames)) : 0.0;
    item.window.avg_pres_ms =
        (d_frames > 0) ? (pres_ms_accum / static_cast<double>(d_frames)) : 0.0;
    item.window.avg_tick_ms =
        (d_frames > 0) ? (tick_ms_accum / static_cast<double>(d_frames)) : 0.0;
    item.window.avg_dw_ms =
        (d_frames > 0) ? (dw_ms_accum / static_cast<double>(d_frames)) : 0.0;
    item.window.d_fb_cpu_uploads = fb_cpu_uploads_accum;
    item.window.avg_gpu_ms =
        (d_frames > 0) ? (static_cast<double>(d_gpu_ns) / 1.0e6 / static_cast<double>(d_frames))
                       : 0.0;
    item.window.avg_gpu_3ds_ms =
        (d_frames > 0) ? (static_cast<double>(d_gpu_3ds_ns) / 1.0e6 / static_cast<double>(d_frames))
                       : 0.0;
    item.window.avg_fi_gpu_ms =
        std::max(0.0, item.window.avg_gpu_ms - item.window.avg_gpu_3ds_ms);
    const bool fi_now = metrics.fi_active.load(std::memory_order_relaxed);
    if (fi_now && item.window.avg_fi_gpu_ms > 0.01) {
        item.window.avg_present_gpu_ms = item.window.avg_fi_gpu_ms;
    } else if (d_gpu_pres_samples > 0) {
        item.window.avg_present_gpu_ms =
            static_cast<double>(d_gpu_pres_ns) / 1.0e6 / static_cast<double>(d_gpu_pres_samples);
    } else {
        item.window.avg_present_gpu_ms = 0.0;
    }
    item.window.avg_async_nd_ms =
        (d_async_nd_cnt > 0)
            ? (static_cast<double>(d_async_nd_ns) / 1.0e6 / static_cast<double>(d_async_nd_cnt))
            : 0.0;
    item.window.d_async_nd_cnt = d_async_nd_cnt;
    item.window.avg_passes =
        (d_frames > 0) ? (static_cast<double>(d_passes) / static_cast<double>(d_frames)) : 0.0;
    item.window.avg_draws =
        (d_frames > 0) ? (static_cast<double>(d_draws) / static_cast<double>(d_frames)) : 0.0;
    item.window.wait_ms = static_cast<double>(d_wait_ns) / 1.0e6;
    item.window.d_dup = d_dup;
    item.window.d_waits = d_waits;
    for (std::size_t r = 0; r < LiveMetrics::kWaitReasonCount; ++r) {
        item.window.d_wait_reasons[r] = cur_wait_reasons[r] - prev_wait_reasons[r];
        item.window.d_wait_reason_ns[r] = cur_wait_reason_ns[r] - prev_wait_reason_ns[r];
    }
    for (std::size_t b = 0; b < LiveMetrics::kStreamBufCount; ++b) {
        item.window.d_stream_buf_waits[b] = cur_sb_waits[b] - prev_stream_buf_waits[b];
        item.window.d_stream_buf_wait_ns[b] = cur_sb_wait_ns[b] - prev_stream_buf_wait_ns[b];
        item.window.d_stream_buf_wraps[b] = cur_sb_wraps[b] - prev_stream_buf_wraps[b];
        item.window.d_stream_buf_bytes[b] = cur_sb_bytes[b] - prev_stream_buf_bytes[b];
        item.window.d_stream_buf_self_flushes[b] =
            cur_sb_self_flushes[b] - prev_stream_buf_self_flushes[b];
    }
    if (d_frames > 0) {
        const double inv = 1.0 / (1.0e6 * static_cast<double>(d_frames));
        item.window.avg_fl_enc_ms = static_cast<double>(cur_fl_enc_ns - prev_flush_end_enc_ns) * inv;
        item.window.avg_fl_cbk_ms = static_cast<double>(cur_fl_cbk_ns - prev_flush_on_end_ns) * inv;
        item.window.avg_fl_end_ms = static_cast<double>(cur_fl_end_ns - prev_flush_cb_end_ns) * inv;
        item.window.avg_fl_res_ms =
            static_cast<double>(cur_fl_res_ns - prev_flush_residency_ns) * inv;
        item.window.avg_fl_com_ms =
            static_cast<double>(cur_fl_com_ns - prev_flush_q_commit_ns) * inv;
    }
    item.window.d_res_commits = cur_res_commits - prev_flush_residency_commits;
    item.window.d_res_adds = cur_res_adds - prev_residency_adds;
    item.window.d_res_rems = cur_res_rems - prev_residency_removes;
    for (std::size_t s = 0; s < LiveMetrics::kTexAllocSiteCount; ++s) {
        item.window.d_tex_alloc_count[s] = cur_tex_alloc_count[s] - prev_tex_alloc_count[s];
        item.window.d_tex_alloc_bytes[s] = cur_tex_alloc_bytes[s] - prev_tex_alloc_bytes[s];
    }
    item.window.max_alloc_bytes = win_max_bytes;
    item.window.max_alloc_w = win_max_w;
    item.window.max_alloc_h = win_max_h;
    item.window.max_alloc_site = win_max_site;
    for (std::size_t p = 0; p < LiveMetrics::kPicaDiagCount; ++p) {
        item.window.d_pica_diag[p] = cur_pica_diag[p] - prev_pica_diag[p];
    }
    item.window.d_pso_fallback = cur_pso_fallback - prev_pso_fallback;
    item.window.pica_rt_fmt_mask = win_pica_rt_fmt_mask;
    item.window.pica_tex_fmt_mask = win_pica_tex_fmt_mask;
    item.window.pica_logic_op_mask = win_pica_logic_op_mask;
    item.window.d_pso_hits = d_pso_hits;
    item.window.d_pso_comp = d_pso_comp;
    item.window.d_arch_hits = d_arch_hits;
    item.window.cur_frames = cur_frames;
    item.window.cur_presented = cur_presented;
    item.window.cur_dup = cur_dup;
    item.window.cur_passes = cur_passes;
    item.window.cur_draws = cur_draws;
    item.window.cur_waits = cur_waits;
    item.window.cur_pso_hits = cur_pso_hits;
    item.window.cur_pso_comp = cur_pso_comp;
    item.window.cur_arch_hits = cur_arch_hits;
    item.window.resolution_scale =
        std::clamp<u32>(Settings::values.resolution_factor.GetValue(), 1u, 10u);
    item.window.memoryless_depth = metrics.memoryless_depth_active.load(std::memory_order_relaxed);
    item.window.metalfx_spatial_active =
        metrics.metalfx_spatial_active.load(std::memory_order_relaxed);
    item.window.fi_active = metrics.fi_active.load(std::memory_order_relaxed);
    item.window.ram_mb_x10_out = &metrics.last_ram_mb_x10;
    item.window.avail_ram_mb_out = &metrics.last_avail_ram_mb;
    item.window.thermal_state_out = &metrics.last_thermal_state;

    {
        std::scoped_lock lock{io_mutex};
        if (io_running && io_queue.size() < 64) {
            io_queue.push_back(std::move(item));
            io_cv.notify_one();
        }
    }

    window_start = now;
    frame_ms_count = 0;
    cpu_ms_accum = 0.0;
    prep_ms_accum = 0.0;
    flush_ms_accum = 0.0;
    pres_ms_accum = 0.0;
    tick_ms_accum = 0.0;
    dw_ms_accum = 0.0;
    fb_cpu_uploads_accum = 0;
    prev_guest_frames = cur_frames;
    prev_presented_frames = cur_presented;
    prev_interpolated_frames = cur_interp;
    prev_duplicate_frames = cur_dup;
    prev_render_passes = cur_passes;
    prev_draw_calls = cur_draws;
    prev_sync_waits = cur_waits;
    prev_sync_wait_ns = cur_wait_ns;
    prev_wait_reasons = cur_wait_reasons;
    prev_wait_reason_ns = cur_wait_reason_ns;
    prev_stream_buf_waits = cur_sb_waits;
    prev_stream_buf_wait_ns = cur_sb_wait_ns;
    prev_stream_buf_wraps = cur_sb_wraps;
    prev_stream_buf_bytes = cur_sb_bytes;
    prev_stream_buf_self_flushes = cur_sb_self_flushes;
    prev_flush_end_enc_ns = cur_fl_enc_ns;
    prev_flush_on_end_ns = cur_fl_cbk_ns;
    prev_flush_cb_end_ns = cur_fl_end_ns;
    prev_flush_residency_ns = cur_fl_res_ns;
    prev_flush_q_commit_ns = cur_fl_com_ns;
    prev_flush_residency_commits = cur_res_commits;
    prev_residency_adds = cur_res_adds;
    prev_residency_removes = cur_res_rems;
    prev_tex_alloc_count = cur_tex_alloc_count;
    prev_tex_alloc_bytes = cur_tex_alloc_bytes;
    prev_pica_diag = cur_pica_diag;
    prev_pso_fallback = cur_pso_fallback;
    prev_gpu_time_ns = cur_gpu_ns;
    prev_gpu_3ds_time_ns = cur_gpu_3ds_ns;
    prev_gpu_present_ns = cur_gpu_pres_ns;
    prev_gpu_present_samples = cur_gpu_pres_samples;
    prev_async_nd_ns = cur_async_nd_ns;
    prev_async_nd_count = cur_async_nd_cnt;
    prev_gpu_cmdbufs = cur_cmdbufs;
    prev_pso_hits = cur_pso_hits;
    prev_pso_compiles = cur_pso_comp;
    prev_archive_hits = cur_arch_hits;
}

void LiveDebugLogger::LogEvent(const char* tag, const std::string& message) {
    std::string sanitized = message;
    for (char& ch : sanitized) {
        if (ch == '\r' || ch == '\n') {
            ch = ' ';
        }
    }
    while (!sanitized.empty() && sanitized.back() == ' ') {
        sanitized.pop_back();
    }
    PendingLogItem item{};
    item.is_window = false;
    item.raw_line = std::string("[") + (tag ? tag : "rb-metal") + "] " + sanitized + "\n";
    std::scoped_lock lock{io_mutex};
    if (io_running && io_queue.size() < 64) {
        io_queue.push_back(std::move(item));
        io_cv.notify_one();
    } else if (file != nullptr) {
        std::fputs(item.raw_line.c_str(), file);
        std::fflush(file);
    }
}

PerfSnapshot LiveDebugLogger::LatestSnapshot() const {
    std::scoped_lock lock{snapshot_mutex};
    return snapshot;
}

} // namespace Metal
