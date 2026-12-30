// Thread-safe, passive telemetry for the optional in-game performance graph.
// SPDX-License-Identifier: GPL-2.0-or-later
#include <cmath>
#include "VideoCommon/PerformanceMetrics.h"

namespace CIRProfiler
{
std::string BuildSliceSampleReport(uint32_t top_n, uint64_t min_samples);
}

#pragma GCC visibility push(default)
extern "C" void neostation_dolphin_present_metrics_snapshot(double* presented_fps,
                                                            double* interpolated_fps,
                                                            bool* metalfx_upscaling,
                                                            bool* frame_gen_active);
extern "C" bool neostation_dolphin_is_metal4_active(void);
extern "C" void neostation_dolphin_metal4_stats_snapshot(
    uint64_t* render_passes, uint64_t* compute_passes, uint64_t* commits,
    uint64_t* barriers, uint64_t* slot_waits, uint64_t* residency_commits,
    uint64_t* draw_calls);
extern "C" void neostation_dolphin_metal4_xray_snapshot(
    uint64_t* depth_free_passes, uint64_t* subrect_passes, uint64_t* subrect_saved_bps,
    uint64_t* clear_passes, uint64_t* self_heal_splits, uint64_t* next_drawable_us,
    uint64_t* next_drawable_calls, uint64_t* last_gpu_us);
extern "C" void neostation_dolphin_metal4_breakdown_snapshot(
    uint64_t* gpu_offscreen_us, uint64_t* gpu_present_us, uint64_t* gpu_frames,
    uint64_t* gpu_frame_max_us, uint64_t* blit_tex_copies, uint64_t* blit_downloads,
    uint64_t* blit_uploads, uint64_t* compute_dispatches, uint64_t* rp_efb_3d,
    uint64_t* rp_efb_copy, uint64_t* rp_utility_other, uint64_t* rp_present,
    uint64_t* dc_fbfetch, uint64_t* dc_alpha_discard, uint64_t* cpu_encode_us,
    uint64_t* cpu_gpu_sync_wait_us, uint64_t* cpu_gpu_sync_count, bool reset_window_max);
extern "C" void neostation_dolphin_metal4_prof_snapshot(
    bool* gpu_ts_avail, uint64_t* gpu_ts_frames, uint64_t* gpu_stage_us_out6,
    uint64_t* gpu_wall_us, uint64_t* ad_tex, uint64_t* ad_ras, uint64_t* ad_other,
    uint64_t* dc_uber, uint64_t* barriers_dev_vis);
extern "C" void neostation_dolphin_metal4_summary_line(char* out_buf, size_t out_cap);
#pragma GCC visibility pop

namespace
{
// Only the GPU thread publishes a successful EFB allocation. Readers never
// dereference a renderer, texture, or mutable VideoConfig from the host queue.
// Packing both dimensions into one atomic prevents a mixed old/new size.
std::atomic<uint64_t> g_performance_render_size{0};
std::atomic<uint64_t> g_gc_input_total_polls[4] = {};
std::atomic<uint64_t> g_gc_input_active_polls[4] = {};
std::atomic<uint64_t> g_wii_input_total_polls[4] = {};
std::atomic<uint64_t> g_wii_input_active_polls[4] = {};
// Per-stage CPU timing buckets in microseconds: 0=Fifo::RunGpuOnCpu, 1=AchievementManager::DoFrame,
// 2=VertexManagerBase::Flush.
std::atomic<uint64_t> g_cpu_stage_us[3] = {};

void DOLResetInputTelemetryCounters()
{
  for (int i = 0; i < 4; ++i)
  {
    g_gc_input_total_polls[i].store(0, std::memory_order_relaxed);
    g_gc_input_active_polls[i].store(0, std::memory_order_relaxed);
    g_wii_input_total_polls[i].store(0, std::memory_order_relaxed);
    g_wii_input_active_polls[i].store(0, std::memory_order_relaxed);
  }
  for (int i = 0; i < 3; ++i)
    g_cpu_stage_us[i].store(0, std::memory_order_relaxed);
}

struct DOLMetal4LastCounters
{
  uint64_t render_passes = 0;
  uint64_t compute_passes = 0;
  uint64_t commits = 0;
  uint64_t barriers = 0;
  uint64_t slot_waits = 0;
  uint64_t residency_commits = 0;
  uint64_t draw_calls = 0;
  uint64_t depth_free_passes = 0;
  uint64_t subrect_passes = 0;
  uint64_t subrect_saved_bps = 0;
  uint64_t clear_passes = 0;
  uint64_t self_heal_splits = 0;
  uint64_t next_drawable_us = 0;
  uint64_t next_drawable_calls = 0;
  uint64_t gpu_offscreen_us = 0;
  uint64_t gpu_present_us = 0;
  uint64_t gpu_frames = 0;
  uint64_t blit_tex_copies = 0;
  uint64_t blit_downloads = 0;
  uint64_t blit_uploads = 0;
  uint64_t compute_dispatches = 0;
  uint64_t rp_efb_3d = 0;
  uint64_t rp_efb_copy = 0;
  uint64_t rp_utility_other = 0;
  uint64_t rp_present = 0;
  uint64_t dc_fbfetch = 0;
  uint64_t dc_alpha_discard = 0;
  uint64_t cpu_encode_us = 0;
  uint64_t cpu_gpu_sync_wait_us = 0;
  uint64_t cpu_gpu_sync_count = 0;
  uint64_t latched_rp = 0;
  uint64_t latched_cp = 0;
  uint64_t latched_cm = 0;
  uint64_t latched_br = 0;
  uint64_t latched_sw = 0;
  uint64_t latched_rc = 0;
  uint64_t latched_dc = 0;
  uint64_t latched_df = 0;
  uint64_t latched_sr = 0;
  uint64_t latched_sr_bps = 0;
  uint64_t latched_clr = 0;
  uint64_t latched_sh = 0;
  uint64_t latched_nd_us = 0;
  uint64_t latched_nd_n = 0;
  uint64_t latched_gpu_off_us = 0;
  uint64_t latched_gpu_pres_us = 0;
  uint64_t latched_gpu_frames = 0;
  uint64_t latched_gpu_max_us = 0;
  uint64_t latched_blit_copies = 0;
  uint64_t latched_blit_downloads = 0;
  uint64_t latched_blit_uploads = 0;
  uint64_t latched_compute_dispatches = 0;
  uint64_t latched_rp_efb_3d = 0;
  uint64_t latched_rp_efb_copy = 0;
  uint64_t latched_rp_utility_other = 0;
  uint64_t latched_rp_present = 0;
  uint64_t latched_dc_fbfetch = 0;
  uint64_t latched_dc_alpha_discard = 0;
  uint64_t latched_cpu_encode_us = 0;
  uint64_t latched_cpu_sync_us = 0;
  uint64_t latched_cpu_sync_n = 0;
  bool gpu_ts_avail = false;
  uint64_t gpu_ts_frames = 0;
  uint64_t gpu_stage_us[6] = {};
  uint64_t gpu_wall_us = 0;
  uint64_t ad_tex = 0;
  uint64_t ad_ras = 0;
  uint64_t ad_other = 0;
  uint64_t dc_uber = 0;
  uint64_t barriers_dev_vis = 0;
  uint64_t cpu_stage_us[3] = {};
  uint64_t latched_gpu_ts_frames = 0;
  uint64_t latched_gpu_stage_us[6] = {};
  uint64_t latched_gpu_wall_us = 0;
  uint64_t latched_ad_tex = 0;
  uint64_t latched_ad_ras = 0;
  uint64_t latched_ad_other = 0;
  uint64_t latched_dc_uber = 0;
  uint64_t latched_barriers_dev_vis = 0;
  uint64_t latched_cpu_stage_us[3] = {};
  uint64_t gc_tot[4] = {};
  uint64_t gc_act[4] = {};
  uint64_t wii_tot[4] = {};
  uint64_t wii_act[4] = {};
  uint64_t latched_gc_tot[4] = {};
  uint64_t latched_gc_act[4] = {};
  uint64_t latched_wii_tot[4] = {};
  uint64_t latched_wii_act[4] = {};
  double last_window_ms = 0.0;
  bool initialized = false;
};
DOLMetal4LastCounters g_m4_last_counters;

id DOLPerformanceNumber(double value)
{
  return std::isfinite(value) && value >= 0 ? @(value) : [NSNull null];
}
}

extern "C" __attribute__((visibility("default")))
void neostation_dolphin_record_render_size(uint32_t width, uint32_t height)
{
  g_performance_render_size.store((uint64_t{width} << 32) | height,
                                  std::memory_order_relaxed);
}

extern "C" __attribute__((visibility("default")))
void neostation_dolphin_record_gc_input(int32_t slot, int32_t active)
{
  if (slot < 0 || slot > 3) return;
  g_gc_input_total_polls[slot].fetch_add(1, std::memory_order_relaxed);
  if (active != 0)
    g_gc_input_active_polls[slot].fetch_add(1, std::memory_order_relaxed);
}

extern "C" __attribute__((visibility("default")))
void neostation_dolphin_record_wii_input(int32_t slot, int32_t active)
{
  if (slot < 0 || slot > 3) return;
  g_wii_input_total_polls[slot].fetch_add(1, std::memory_order_relaxed);
  if (active != 0)
    g_wii_input_active_polls[slot].fetch_add(1, std::memory_order_relaxed);
}

extern "C" __attribute__((visibility("default")))
void neostation_dolphin_record_cpu_stage_us(uint32_t stage, uint64_t us)
{
  if (stage < 3u && us != 0u)
    g_cpu_stage_us[stage].fetch_add(us, std::memory_order_relaxed);
}

extern "C" __attribute__((visibility("default")))
int32_t neostation_dolphin_last_frame_sample(double* out_last_frame_ms, double* out_fps)
{
  // Lock-free zero-allocation 10 Hz frame-time sampler (no JSON, malloc, or ObjC churn).
  if (!g_initialized || !g_running || g_cleanup_started) return 0;
  const auto& perf = Core::System::GetInstance().GetPerfMetrics();
  const double last_ms = perf.GetLastFrameTimeMs();
  const double fps = perf.GetFPS();
  if (out_last_frame_ms) *out_last_frame_ms = std::isfinite(last_ms) && last_ms >= 0.0 ? last_ms : -1.0;
  if (out_fps) *out_fps = std::isfinite(fps) && fps >= 0.0 ? fps : 0.0;
  return 1;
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
    uint64_t df = 0, sr = 0, sr_bps = 0, clr = 0, sh = 0, nd_us = 0, nd_n = 0, last_gpu_us = 0;
    neostation_dolphin_metal4_xray_snapshot(&df, &sr, &sr_bps, &clr, &sh, &nd_us, &nd_n,
                                            &last_gpu_us);
    uint64_t gc_tot_now[4], gc_act_now[4], wii_tot_now[4], wii_act_now[4];
    bool input_counter_reset = false;
    auto& m4 = g_m4_last_counters;
    for (int i = 0; i < 4; ++i)
    {
      gc_tot_now[i] = g_gc_input_total_polls[i].load(std::memory_order_relaxed);
      gc_act_now[i] = g_gc_input_active_polls[i].load(std::memory_order_relaxed);
      wii_tot_now[i] = g_wii_input_total_polls[i].load(std::memory_order_relaxed);
      wii_act_now[i] = g_wii_input_active_polls[i].load(std::memory_order_relaxed);
      if (gc_tot_now[i] < m4.gc_tot[i] || wii_tot_now[i] < m4.wii_tot[i])
        input_counter_reset = true;
    }
    const bool needs_reset = !m4.initialized || rp < m4.render_passes || dc < m4.draw_calls ||
                             nd_n < m4.next_drawable_calls || input_counter_reset;
    const bool should_latch = !needs_reset && (timestamp - m4.last_window_ms >= 450.0);
    uint64_t gpu_off_us = 0, gpu_pres_us = 0, gpu_fr = 0, gpu_max_us = 0;
    uint64_t bl_copy = 0, bl_dl = 0, bl_ul = 0, cs_disp = 0;
    uint64_t rp3d = 0, rpefb = 0, rputil = 0, rppres = 0, dcfbf = 0, dcdisc = 0;
    uint64_t enc_us = 0, sync_us = 0, sync_n = 0;
    neostation_dolphin_metal4_breakdown_snapshot(
        &gpu_off_us, &gpu_pres_us, &gpu_fr, &gpu_max_us, &bl_copy, &bl_dl, &bl_ul, &cs_disp,
        &rp3d, &rpefb, &rputil, &rppres, &dcfbf, &dcdisc, &enc_us, &sync_us, &sync_n,
        needs_reset || should_latch);
    bool gpu_ts_avail = false;
    uint64_t gpu_ts_fr = 0, gpu_stage_now[6] = {}, gpu_wall = 0;
    uint64_t ad_tex = 0, ad_ras = 0, ad_other = 0, dc_uber = 0, br_dev_vis = 0;
    neostation_dolphin_metal4_prof_snapshot(&gpu_ts_avail, &gpu_ts_fr, gpu_stage_now, &gpu_wall,
                                            &ad_tex, &ad_ras, &ad_other, &dc_uber, &br_dev_vis);
    uint64_t cpu_st_now[3] = {};
    bool prof_counter_reset = false;
    for (int i = 0; i < 3; ++i)
    {
      cpu_st_now[i] = g_cpu_stage_us[i].load(std::memory_order_relaxed);
      if (cpu_st_now[i] < m4.cpu_stage_us[i])
        prof_counter_reset = true;
    }
    if (gpu_ts_fr < m4.gpu_ts_frames || gpu_wall < m4.gpu_wall_us || ad_tex < m4.ad_tex ||
        ad_ras < m4.ad_ras || ad_other < m4.ad_other || dc_uber < m4.dc_uber ||
        br_dev_vis < m4.barriers_dev_vis)
    {
      prof_counter_reset = true;
    }
    if (needs_reset || prof_counter_reset || gpu_fr < m4.gpu_frames || enc_us < m4.cpu_encode_us)
    {
      m4.render_passes = rp;
      m4.compute_passes = cp;
      m4.commits = cm;
      m4.barriers = br;
      m4.slot_waits = sw;
      m4.residency_commits = rc;
      m4.draw_calls = dc;
      m4.depth_free_passes = df;
      m4.subrect_passes = sr;
      m4.subrect_saved_bps = sr_bps;
      m4.clear_passes = clr;
      m4.self_heal_splits = sh;
      m4.next_drawable_us = nd_us;
      m4.next_drawable_calls = nd_n;
      m4.gpu_offscreen_us = gpu_off_us;
      m4.gpu_present_us = gpu_pres_us;
      m4.gpu_frames = gpu_fr;
      m4.blit_tex_copies = bl_copy;
      m4.blit_downloads = bl_dl;
      m4.blit_uploads = bl_ul;
      m4.compute_dispatches = cs_disp;
      m4.rp_efb_3d = rp3d;
      m4.rp_efb_copy = rpefb;
      m4.rp_utility_other = rputil;
      m4.rp_present = rppres;
      m4.dc_fbfetch = dcfbf;
      m4.dc_alpha_discard = dcdisc;
      m4.cpu_encode_us = enc_us;
      m4.cpu_gpu_sync_wait_us = sync_us;
      m4.cpu_gpu_sync_count = sync_n;
      m4.latched_rp = m4.latched_cp = m4.latched_cm = m4.latched_br = 0;
      m4.latched_sw = m4.latched_rc = m4.latched_dc = 0;
      m4.latched_df = m4.latched_sr = m4.latched_sr_bps = m4.latched_clr = 0;
      m4.latched_sh = m4.latched_nd_us = m4.latched_nd_n = 0;
      m4.latched_gpu_off_us = m4.latched_gpu_pres_us = m4.latched_gpu_frames = 0;
      m4.latched_gpu_max_us = 0;
      m4.latched_blit_copies = m4.latched_blit_downloads = m4.latched_blit_uploads = 0;
      m4.latched_compute_dispatches = 0;
      m4.latched_rp_efb_3d = m4.latched_rp_efb_copy = m4.latched_rp_utility_other = 0;
      m4.latched_rp_present = m4.latched_dc_fbfetch = m4.latched_dc_alpha_discard = 0;
      m4.latched_cpu_encode_us = m4.latched_cpu_sync_us = m4.latched_cpu_sync_n = 0;
      m4.gpu_ts_avail = gpu_ts_avail;
      m4.gpu_ts_frames = gpu_ts_fr;
      m4.gpu_wall_us = gpu_wall;
      m4.ad_tex = ad_tex;
      m4.ad_ras = ad_ras;
      m4.ad_other = ad_other;
      m4.dc_uber = dc_uber;
      m4.barriers_dev_vis = br_dev_vis;
      m4.latched_gpu_ts_frames = 0;
      m4.latched_gpu_wall_us = 0;
      m4.latched_ad_tex = m4.latched_ad_ras = m4.latched_ad_other = 0;
      m4.latched_dc_uber = m4.latched_barriers_dev_vis = 0;
      for (int i = 0; i < 6; ++i)
      {
        m4.gpu_stage_us[i] = gpu_stage_now[i];
        m4.latched_gpu_stage_us[i] = 0;
      }
      for (int i = 0; i < 3; ++i)
      {
        m4.cpu_stage_us[i] = cpu_st_now[i];
        m4.latched_cpu_stage_us[i] = 0;
      }
      for (int i = 0; i < 4; ++i)
      {
        m4.gc_tot[i] = gc_tot_now[i];
        m4.gc_act[i] = gc_act_now[i];
        m4.wii_tot[i] = wii_tot_now[i];
        m4.wii_act[i] = wii_act_now[i];
        m4.latched_gc_tot[i] = m4.latched_gc_act[i] = 0;
        m4.latched_wii_tot[i] = m4.latched_wii_act[i] = 0;
      }
      m4.last_window_ms = timestamp;
      m4.initialized = true;
    }
    else if (should_latch)
    {
      // Latch on a >=450 ms window so 60 Hz HUD overlay snapshots do not wipe
      // the 500 ms JSONL telemetry deltas.
      m4.latched_rp = rp - m4.render_passes;
      m4.latched_cp = cp - m4.compute_passes;
      m4.latched_cm = cm - m4.commits;
      m4.latched_br = br - m4.barriers;
      m4.latched_sw = sw - m4.slot_waits;
      m4.latched_rc = rc - m4.residency_commits;
      m4.latched_dc = dc - m4.draw_calls;
      m4.latched_df = df - m4.depth_free_passes;
      m4.latched_sr = sr - m4.subrect_passes;
      m4.latched_sr_bps = sr_bps - m4.subrect_saved_bps;
      m4.latched_clr = clr - m4.clear_passes;
      m4.latched_sh = sh - m4.self_heal_splits;
      m4.latched_nd_us = nd_us - m4.next_drawable_us;
      m4.latched_nd_n = nd_n - m4.next_drawable_calls;
      m4.latched_gpu_off_us = gpu_off_us - m4.gpu_offscreen_us;
      m4.latched_gpu_pres_us = gpu_pres_us - m4.gpu_present_us;
      m4.latched_gpu_frames = gpu_fr - m4.gpu_frames;
      m4.latched_gpu_max_us = gpu_max_us;
      m4.latched_blit_copies = bl_copy - m4.blit_tex_copies;
      m4.latched_blit_downloads = bl_dl - m4.blit_downloads;
      m4.latched_blit_uploads = bl_ul - m4.blit_uploads;
      m4.latched_compute_dispatches = cs_disp - m4.compute_dispatches;
      m4.latched_rp_efb_3d = rp3d - m4.rp_efb_3d;
      m4.latched_rp_efb_copy = rpefb - m4.rp_efb_copy;
      m4.latched_rp_utility_other = rputil - m4.rp_utility_other;
      m4.latched_rp_present = rppres - m4.rp_present;
      m4.latched_dc_fbfetch = dcfbf - m4.dc_fbfetch;
      m4.latched_dc_alpha_discard = dcdisc - m4.dc_alpha_discard;
      m4.latched_cpu_encode_us = enc_us - m4.cpu_encode_us;
      m4.latched_cpu_sync_us = sync_us - m4.cpu_gpu_sync_wait_us;
      m4.latched_cpu_sync_n = sync_n - m4.cpu_gpu_sync_count;
      m4.render_passes = rp;
      m4.compute_passes = cp;
      m4.commits = cm;
      m4.barriers = br;
      m4.slot_waits = sw;
      m4.residency_commits = rc;
      m4.draw_calls = dc;
      m4.depth_free_passes = df;
      m4.subrect_passes = sr;
      m4.subrect_saved_bps = sr_bps;
      m4.clear_passes = clr;
      m4.self_heal_splits = sh;
      m4.next_drawable_us = nd_us;
      m4.next_drawable_calls = nd_n;
      m4.gpu_offscreen_us = gpu_off_us;
      m4.gpu_present_us = gpu_pres_us;
      m4.gpu_frames = gpu_fr;
      m4.blit_tex_copies = bl_copy;
      m4.blit_downloads = bl_dl;
      m4.blit_uploads = bl_ul;
      m4.compute_dispatches = cs_disp;
      m4.rp_efb_3d = rp3d;
      m4.rp_efb_copy = rpefb;
      m4.rp_utility_other = rputil;
      m4.rp_present = rppres;
      m4.dc_fbfetch = dcfbf;
      m4.dc_alpha_discard = dcdisc;
      m4.cpu_encode_us = enc_us;
      m4.cpu_gpu_sync_wait_us = sync_us;
      m4.cpu_gpu_sync_count = sync_n;
      m4.gpu_ts_avail = gpu_ts_avail;
      m4.latched_gpu_ts_frames = gpu_ts_fr - m4.gpu_ts_frames;
      m4.latched_gpu_wall_us = gpu_wall - m4.gpu_wall_us;
      m4.latched_ad_tex = ad_tex - m4.ad_tex;
      m4.latched_ad_ras = ad_ras - m4.ad_ras;
      m4.latched_ad_other = ad_other - m4.ad_other;
      m4.latched_dc_uber = dc_uber - m4.dc_uber;
      m4.latched_barriers_dev_vis = br_dev_vis - m4.barriers_dev_vis;
      m4.gpu_ts_frames = gpu_ts_fr;
      m4.gpu_wall_us = gpu_wall;
      m4.ad_tex = ad_tex;
      m4.ad_ras = ad_ras;
      m4.ad_other = ad_other;
      m4.dc_uber = dc_uber;
      m4.barriers_dev_vis = br_dev_vis;
      for (int i = 0; i < 6; ++i)
      {
        m4.latched_gpu_stage_us[i] =
            gpu_stage_now[i] >= m4.gpu_stage_us[i] ? (gpu_stage_now[i] - m4.gpu_stage_us[i]) : 0;
        m4.gpu_stage_us[i] = gpu_stage_now[i];
      }
      for (int i = 0; i < 3; ++i)
      {
        m4.latched_cpu_stage_us[i] = cpu_st_now[i] - m4.cpu_stage_us[i];
        m4.cpu_stage_us[i] = cpu_st_now[i];
      }
      for (int i = 0; i < 4; ++i)
      {
        m4.latched_gc_tot[i] = gc_tot_now[i] - m4.gc_tot[i];
        m4.latched_gc_act[i] = gc_act_now[i] - m4.gc_act[i];
        m4.latched_wii_tot[i] = wii_tot_now[i] - m4.wii_tot[i];
        m4.latched_wii_act[i] = wii_act_now[i] - m4.wii_act[i];
        m4.gc_tot[i] = gc_tot_now[i];
        m4.gc_act[i] = gc_act_now[i];
        m4.wii_tot[i] = wii_tot_now[i];
        m4.wii_act[i] = wii_act_now[i];
      }
      m4.last_window_ms = timestamp;
    }
    const uint64_t d_rp = m4.latched_rp;
    const uint64_t d_cp = m4.latched_cp;
    const uint64_t d_cm = m4.latched_cm;
    const uint64_t d_br = m4.latched_br;
    const uint64_t d_sw = m4.latched_sw;
    const uint64_t d_rc = m4.latched_rc;
    const uint64_t d_dc = m4.latched_dc;
    const uint64_t d_df = m4.latched_df;
    const uint64_t d_sr = m4.latched_sr;
    const uint64_t d_sr_bps = m4.latched_sr_bps;
    const uint64_t d_clr = m4.latched_clr;
    const uint64_t d_sh = m4.latched_sh;
    const uint64_t d_gpu_fr = m4.latched_gpu_frames;
    const uint64_t frame_denom = d_gpu_fr > 0 ? d_gpu_fr : m4.latched_nd_n;
    const double nd_ms = m4.latched_nd_n > 0
                             ? (static_cast<double>(m4.latched_nd_us) /
                                (static_cast<double>(m4.latched_nd_n) * 1000.0))
                             : 0.0;
    const double sr_saved_pct = d_sr > 0
                                    ? (static_cast<double>(d_sr_bps) /
                                       (static_cast<double>(d_sr) * 100.0))
                                    : 0.0;
    const double gpu_off_ms = d_gpu_fr > 0
                                  ? (static_cast<double>(m4.latched_gpu_off_us) /
                                     (static_cast<double>(d_gpu_fr) * 1000.0))
                                  : 0.0;
    const double gpu_pres_ms = d_gpu_fr > 0
                                   ? (static_cast<double>(m4.latched_gpu_pres_us) /
                                      (static_cast<double>(d_gpu_fr) * 1000.0))
                                   : 0.0;
    const double gpu_max_ms = m4.latched_gpu_max_us > 0
                                  ? (static_cast<double>(m4.latched_gpu_max_us) / 1000.0)
                                  : 0.0;
    const double gpu_ms =
        d_gpu_fr > 0 ? (gpu_off_ms + gpu_pres_ms)
                     : (last_gpu_us > 0 ? (static_cast<double>(last_gpu_us) / 1000.0) : -1.0);
    const double cpu_encode_ms = frame_denom > 0
                                     ? (static_cast<double>(m4.latched_cpu_encode_us) /
                                        (static_cast<double>(frame_denom) * 1000.0))
                                     : 0.0;
    const double cpu_sync_wait_ms = frame_denom > 0
                                        ? (static_cast<double>(m4.latched_cpu_sync_us) /
                                           (static_cast<double>(frame_denom) * 1000.0))
                                        : 0.0;
    const double gpu_wall_ms = d_gpu_fr > 0
                                   ? (static_cast<double>(m4.latched_gpu_wall_us) /
                                      (static_cast<double>(d_gpu_fr) * 1000.0))
                                   : 0.0;
    const uint64_t ts_denom = m4.latched_gpu_ts_frames;
    double gpu_stage_ms[6] = {};
    if (ts_denom > 0)
    {
      for (int i = 0; i < 6; ++i)
      {
        gpu_stage_ms[i] = static_cast<double>(m4.latched_gpu_stage_us[i]) /
                          (static_cast<double>(ts_denom) * 1000.0);
      }
    }
    const double cpu_fifo_ms = frame_denom > 0
                                   ? (static_cast<double>(m4.latched_cpu_stage_us[0]) /
                                      (static_cast<double>(frame_denom) * 1000.0))
                                   : 0.0;
    const double cpu_ra_ms = frame_denom > 0
                                 ? (static_cast<double>(m4.latched_cpu_stage_us[1]) /
                                    (static_cast<double>(frame_denom) * 1000.0))
                                 : 0.0;
    const double cpu_vtx_ms = frame_denom > 0
                                  ? (static_cast<double>(m4.latched_cpu_stage_us[2]) /
                                     (static_cast<double>(frame_denom) * 1000.0))
                                  : 0.0;

    auto& sys = Core::System::GetInstance();
    const auto& perf = sys.GetPerfMetrics();
    const char* raw_cpu = sys.GetPowerPC().GetCPUName();
    const bool is_jit_arm64 = raw_cpu != nullptr && std::strcmp(raw_cpu, "JITARM64") == 0;
    const bool is_cir = raw_cpu != nullptr && std::strcmp(raw_cpu, "Cached Interpreter") == 0;
    if (is_cir && g_running.load(std::memory_order_relaxed))
    {
      static int64_t s_last_cir_hot_log_ms = 0;
      if (s_last_cir_hot_log_ms == 0 || timestamp < s_last_cir_hot_log_ms)
      {
        s_last_cir_hot_log_ms = timestamp;
      }
      else if (timestamp - s_last_cir_hot_log_ms >= 30000)
      {
        s_last_cir_hot_log_ms = timestamp;
        const std::string hot_report = CIRProfiler::BuildSliceSampleReport(12, 4000);
        if (!hot_report.empty())
          Log("cir.hot_blocks", hot_report);
      }
    }
    if (g_running.load(std::memory_order_relaxed) && neostation_dolphin_is_metal4_active())
    {
      static int64_t s_last_m4_summary_log_ms = 0;
      if (s_last_m4_summary_log_ms == 0 || timestamp < s_last_m4_summary_log_ms)
      {
        s_last_m4_summary_log_ms = timestamp;
      }
      else if (timestamp - s_last_m4_summary_log_ms >= 30000)
      {
        s_last_m4_summary_log_ms = timestamp;
        char m4_sum[256];
        m4_sum[0] = '\0';
        neostation_dolphin_metal4_summary_line(m4_sum, sizeof(m4_sum));
        if (m4_sum[0] != '\0')
          Log("m4.summary", m4_sum);
      }
    }
    NSString* cpu_core_label = is_jit_arm64
                                   ? @"JITARM64"
                                   : (is_cir ? @"CachedInterpreter (CIR)"
                                             : (raw_cpu ? [NSString stringWithUTF8String:raw_cpu] : @"unknown"));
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
      @"cpuCore": cpu_core_label ?: @"unknown",
      @"jitActive": @(is_jit_arm64),
      @"cirActive": @(is_cir),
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
      @"m4BarriersDeviceVis": @(m4.latched_barriers_dev_vis),
      @"m4SlotWaits": @(d_sw),
      @"m4ResidencyCommits": @(d_rc),
      @"m4DrawCalls": @(d_dc),
      @"m4GpuMs": DOLPerformanceNumber(gpu_ms),
      @"gpuOffscreenMs": DOLPerformanceNumber(gpu_off_ms),
      @"gpuPresentMs": DOLPerformanceNumber(gpu_pres_ms),
      @"gpuFrameMaxMs": DOLPerformanceNumber(gpu_max_ms),
      @"gpuWallMs": DOLPerformanceNumber(gpu_wall_ms),
      @"gpuPassTsAvail": @(m4.gpu_ts_avail),
      @"gpuEfb3DDiscardMs": DOLPerformanceNumber(gpu_stage_ms[0]),
      @"gpuEfb3DOpaqueMs": DOLPerformanceNumber(gpu_stage_ms[1]),
      @"gpuEfbCopyMs": DOLPerformanceNumber(gpu_stage_ms[2]),
      @"gpuUtilityMs": DOLPerformanceNumber(gpu_stage_ms[3]),
      @"gpuBlitMs": DOLPerformanceNumber(gpu_stage_ms[4]),
      @"gpuPresentPassMs": DOLPerformanceNumber(gpu_stage_ms[5]),
      @"m4NextDrawableMs": DOLPerformanceNumber(nd_ms),
      @"cpuEncodeMs": DOLPerformanceNumber(cpu_encode_ms),
      @"cpuFifoMs": DOLPerformanceNumber(cpu_fifo_ms),
      @"cpuVtxMs": DOLPerformanceNumber(cpu_vtx_ms),
      @"cpuRaMs": DOLPerformanceNumber(cpu_ra_ms),
      @"cpuGpuSyncWaitMs": DOLPerformanceNumber(cpu_sync_wait_ms),
      @"cpuGpuSyncCount": @(m4.latched_cpu_sync_n),
      @"m4BlitTexCopies": @(m4.latched_blit_copies),
      @"m4BlitDownloads": @(m4.latched_blit_downloads),
      @"m4BlitUploads": @(m4.latched_blit_uploads),
      @"m4ComputeDispatches": @(m4.latched_compute_dispatches),
      @"rpEfb3D": @(m4.latched_rp_efb_3d),
      @"rpEfbCopy": @(m4.latched_rp_efb_copy),
      @"rpUtilityOther": @(m4.latched_rp_utility_other),
      @"rpPresent": @(m4.latched_rp_present),
      @"dcFbfetch": @(m4.latched_dc_fbfetch),
      @"dcAlphaDiscard": @(m4.latched_dc_alpha_discard),
      @"dcAlphaDiscardTex": @(m4.latched_ad_tex),
      @"dcAlphaDiscardRas": @(m4.latched_ad_ras),
      @"dcAlphaDiscardOther": @(m4.latched_ad_other),
      @"dcUberShader": @(m4.latched_dc_uber),
      @"m4DepthFreePasses": @(d_df),
      @"m4SubRectPasses": @(d_sr),
      @"m4SubRectSavedPct": DOLPerformanceNumber(sr_saved_pct),
      @"m4ClearPasses": @(d_clr),
      @"m4SelfHealSplits": @(d_sh),
      @"physicalControllers": @(g_telemetry_physical_count.load(std::memory_order_relaxed)),
      @"gcPortsMask": @(g_telemetry_gc_ports_mask.load(std::memory_order_relaxed)),
      @"wiiPortsMask": @(g_telemetry_wii_ports_mask.load(std::memory_order_relaxed)),
      @"gcInputPolls": @[
        @(m4.latched_gc_tot[0]), @(m4.latched_gc_tot[1]),
        @(m4.latched_gc_tot[2]), @(m4.latched_gc_tot[3]),
      ],
      @"gcInputActive": @[
        @(m4.latched_gc_act[0]), @(m4.latched_gc_act[1]),
        @(m4.latched_gc_act[2]), @(m4.latched_gc_act[3]),
      ],
      @"wiiInputPolls": @[
        @(m4.latched_wii_tot[0]), @(m4.latched_wii_tot[1]),
        @(m4.latched_wii_tot[2]), @(m4.latched_wii_tot[3]),
      ],
      @"wiiInputActive": @[
        @(m4.latched_wii_act[0]), @(m4.latched_wii_act[1]),
        @(m4.latched_wii_act[2]), @(m4.latched_wii_act[3]),
      ],
    };
    NSData* encoded = [NSJSONSerialization dataWithJSONObject:snapshot options:0 error:nil];
    NSString* json = encoded ? [[NSString alloc] initWithData:encoded encoding:NSUTF8StringEncoding] : nil;
    // Copy inside the pool: no borrowed Foundation object crosses the C ABI.
    return json.UTF8String ? strdup(json.UTF8String) : nullptr;
  }
}
