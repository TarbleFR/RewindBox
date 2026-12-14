// Thread-safe, passive telemetry for the optional in-game performance graph.
// SPDX-License-Identifier: GPL-2.0-or-later
#include <cmath>
#include "VideoCommon/PerformanceMetrics.h"

extern "C" void neostation_dolphin_present_metrics_snapshot(double* presented_fps,
                                                            double* interpolated_fps,
                                                            bool* metalfx_upscaling,
                                                            bool* frame_gen_active);
extern "C" bool neostation_dolphin_is_metal4_active(void);

namespace
{
// Only the GPU thread publishes a successful EFB allocation. Readers never
// dereference a renderer, texture, or mutable VideoConfig from the host queue.
// Packing both dimensions into one atomic prevents a mixed old/new size.
std::atomic<uint64_t> g_performance_render_size{0};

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
    const auto& perf = Core::System::GetInstance().GetPerfMetrics();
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
    };
    NSData* encoded = [NSJSONSerialization dataWithJSONObject:snapshot options:0 error:nil];
    NSString* json = encoded ? [[NSString alloc] initWithData:encoded encoding:NSUTF8StringEncoding] : nil;
    // Copy inside the pool: no borrowed Foundation object crosses the C ABI.
    return json.UTF8String ? strdup(json.UTF8String) : nullptr;
  }
}
