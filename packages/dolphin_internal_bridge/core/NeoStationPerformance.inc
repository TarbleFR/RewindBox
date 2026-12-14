// Thread-safe, passive telemetry for the optional in-game performance graph.
// SPDX-License-Identifier: GPL-2.0-or-later
#include <cmath>
#include "VideoCommon/PerformanceMetrics.h"

extern "C" void neostation_dolphin_present_metrics_snapshot(double* presented_fps,
                                                            double* interpolated_fps,
                                                            bool* metalfx_upscaling,
                                                            bool* frame_gen_active);
extern "C" bool neostation_dolphin_is_metal4_active(void);
extern "C" void neostation_dolphin_metal4_stats_snapshot(
    uint64_t* render_passes, uint64_t* compute_passes, uint64_t* commits,
    uint64_t* barriers, uint64_t* slot_waits, uint64_t* residency_commits,
    uint64_t* draw_calls);

namespace
{
// Only the GPU thread publishes a successful EFB allocation. Readers never
// dereference a renderer, texture, or mutable VideoConfig from the host queue.
// Packing both dimensions into one atomic prevents a mixed old/new size.
std::atomic<uint64_t> g_performance_render_size{0};
struct DOLMetal4LastCounters
{
  uint64_t render_passes = 0;
  uint64_t compute_passes = 0;
  uint64_t commits = 0;
  uint64_t barriers = 0;
  uint64_t slot_waits = 0;
  uint64_t residency_commits = 0;
  uint64_t draw_calls = 0;
  bool initialized = false;
};
DOLMetal4LastCounters g_m4_last_counters;

id DOLPerformanceNumber(double value)
{
  return std::isfinite(value) && value >= 0 ? @(value) : [NSNull null];
}
}

extern "C" void neostation_dolphin_record_render_size(uint32_t width, uint32_t height)
{
  g_performance_render_size.store((uint64_t{width} << 32) | height,
                                  std::memory_order_relaxed);
}

extern "C" __attribute__((visibility("default")))
char* neostation_dolphin_performance_snapshot(void)
{
  // The bridge calls this on its serial runtime queue only while visible.
  // GetFPS/GetVPS/GetSpeed and the frame-time getters read upstream atomics.
  // Do not use CPUThreadGuard, GPU readback, or the host queue for telemetry.
  if (!g_initialized || !g_running || g_cleanup_started) return nullptr;
  @autoreleasepool {
    const auto size = g_performance_render_size.load(std::memory_order_relaxed);
    const auto timestamp = std::chrono::duration<double, std::milli>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
    double presented_fps = 0.0;
    double interpolated_fps = 0.0;
    bool metalfx_upscaling = false;
    bool frame_gen_active = false;
    neostation_dolphin_present_metrics_snapshot(&presented_fps, &interpolated_fps,
                                                &metalfx_upscaling, &frame_gen_active);
    uint64_t rp = 0, cp = 0, cm = 0, br = 0, sw = 0, rc = 0, dc = 0;
    neostation_dolphin_metal4_stats_snapshot(&rp, &cp, &cm, &br, &sw, &rc, &dc);
    auto delta = [](uint64_t cur, uint64_t& prev, bool init) -> uint64_t {
      const uint64_t d = (init && cur >= prev) ? (cur - prev) : 0;
      prev = cur;
      return d;
    };
    const bool init = g_m4_last_counters.initialized;
    const uint64_t d_rp = delta(rp, g_m4_last_counters.render_passes, init);
    const uint64_t d_cp = delta(cp, g_m4_last_counters.compute_passes, init);
    const uint64_t d_cm = delta(cm, g_m4_last_counters.commits, init);
    const uint64_t d_br = delta(br, g_m4_last_counters.barriers, init);
    const uint64_t d_sw = delta(sw, g_m4_last_counters.slot_waits, init);
    const uint64_t d_rc = delta(rc, g_m4_last_counters.residency_commits, init);
    const uint64_t d_dc = delta(dc, g_m4_last_counters.draw_calls, init);
    g_m4_last_counters.initialized = true;

    auto& sys = Core::System::GetInstance();
    const auto& perf = sys.GetPerfMetrics();
    const int ra_err = g_achievement_login_error.load(std::memory_order_relaxed) != 0
                           ? g_achievement_login_error.load(std::memory_order_relaxed)
                           : g_achievement_load_error.load(std::memory_order_relaxed);
    NSDictionary* snapshot = @{
      @"timestampMs": @(timestamp),
      @"fps": DOLPerformanceNumber(perf.GetFPS()),
      @"vps": DOLPerformanceNumber(perf.GetVPS()),
      @"speedPercent": DOLPerformanceNumber(perf.GetSpeed() * 100.0),
      @"frameTimeMs": DOLPerformanceNumber(perf.GetFrameTimeMs()),
      @"lastFrameTimeMs": DOLPerformanceNumber(perf.GetLastFrameTimeMs()),
      @"frameTimeStdMs": DOLPerformanceNumber(perf.GetFrameTimeStdMs()),
      @"renderWidth": @(static_cast<uint32_t>(size >> 32)),
      @"renderHeight": @(static_cast<uint32_t>(size)),
      @"presentedFps": DOLPerformanceNumber(presented_fps),
      @"interpolatedFps": DOLPerformanceNumber(interpolated_fps),
      @"metalFxUpscalingActive": @(metalfx_upscaling),
      @"metalFxFrameGenActive": @(frame_gen_active),
      @"metalApi": neostation_dolphin_is_metal4_active() ? @"Metal4" : @"Metal3",
      @"dualCore": @(sys.IsDualCoreMode()),
      @"raEnabled": @(g_achievement_configuration.enabled),
      @"raGameLoaded": @(g_achievement_game_loaded_cached.load(std::memory_order_relaxed)),
      @"raActive": @(g_achievement_active_cached.load(std::memory_order_relaxed)),
      @"raHardcore": @(g_achievement_hardcore_cached.load(std::memory_order_relaxed)),
      @"raError": @(ra_err),
      @"raGameId": @(g_achievement_game_id.load(std::memory_order_relaxed)),
      @"m4RenderPasses": @(d_rp),
      @"m4ComputePasses": @(d_cp),
      @"m4Commits": @(d_cm),
      @"m4Barriers": @(d_br),
      @"m4SlotWaits": @(d_sw),
      @"m4ResidencyCommits": @(d_rc),
      @"m4DrawCalls": @(d_dc),
    };
    NSData* encoded = [NSJSONSerialization dataWithJSONObject:snapshot options:0 error:nil];
    NSString* json = encoded ? [[NSString alloc] initWithData:encoded encoding:NSUTF8StringEncoding] : nil;
    // Copy inside the pool: no borrowed Foundation object crosses the C ABI.
    return json.UTF8String ? strdup(json.UTF8String) : nullptr;
  }
}
