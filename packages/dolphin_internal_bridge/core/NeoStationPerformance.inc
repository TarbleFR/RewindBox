// Thread-safe, passive telemetry for the optional in-game performance graph.
// SPDX-License-Identifier: GPL-2.0-or-later
#include <cmath>
#include <sys/resource.h>
#include "VideoCommon/PerformanceMetrics.h"

namespace CIRProfiler
{
std::string BuildSliceSampleReport(uint32_t top_n, uint64_t min_samples);
// TEMP PROBE Seg64 - remove after next capture.
void SnapshotSeg64CacheProbe(uint64_t* dojit_total, uint64_t* dojit_fp0, uint64_t* dojit_fp1,
                             uint64_t* clear_cache, uint64_t* code_bytes, uint64_t* live_blocks);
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
// TEMP PROBE Seg64 - remove after next capture.
std::atomic<bool> g_seg64_probe_reset{true};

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
  g_seg64_probe_reset.store(true, std::memory_order_release);
}

// TEMP PROBE Seg64 - remove after next physical iPhone capture.
// Runs exclusively on the serial host performance-snapshot queue every ~4 s (zero hot-loop work).
// Attributes per-thread Mach user/sys CPU, XNU VM/compressor/page-fault breakdown, and CIR+ cache stats.
struct DOLSeg64ThrSample
{
  uint64_t tid = 0;
  uint64_t user_us = 0;
  uint64_t sys_us = 0;
  char name[40] = {};
};

struct DOLSeg64ProbeState
{
  bool initialized = false;
  double last_ts_ms = 0.0;
  std::vector<DOLSeg64ThrSample> prev_threads;
  uint32_t prev_faults = 0;
  uint32_t prev_pageins = 0;
  uint32_t prev_cow = 0;
  uint32_t prev_csw = 0;
  uint32_t prev_decompr = 0;
  bool has_decompr = false;
  uint64_t prev_minflt = 0;
  uint64_t prev_majflt = 0;
  uint64_t prev_nivcsw = 0;
  uint64_t prev_dojit = 0;
  uint64_t prev_dojit_fp0 = 0;
  uint64_t prev_dojit_fp1 = 0;
  uint64_t prev_clear = 0;
};

DOLSeg64ProbeState g_seg64_probe;

void DOLMaybeEmitSeg64ThreadVmProbe(double timestamp_ms, bool is_cir)
{
  auto& st = g_seg64_probe;
  if (g_seg64_probe_reset.exchange(false, std::memory_order_acquire) ||
      !st.initialized || timestamp_ms < st.last_ts_ms)
  {
    st.initialized = false;
    st.prev_threads.clear();
  }
  const double dt_ms = st.initialized ? (timestamp_ms - st.last_ts_ms) : 0.0;
  if (st.initialized && dt_ms < 4000.0)
    return;

  // 1. Mach per-thread CPU attribution (zero Mach port or VM leaks).
  struct ThrDelta
  {
    uint64_t tot_us = 0;
    uint64_t user_us = 0;
    uint64_t sys_us = 0;
    bool is_new = false;
    char name[40] = {};
  };
  std::vector<DOLSeg64ThrSample> cur_threads;
  std::vector<ThrDelta> deltas;
  uint32_t total_threads = 0;
  uint64_t sum_u_us = 0;
  uint64_t sum_s_us = 0;
  thread_act_array_t threads = nullptr;
  mach_msg_type_number_t count = 0;
  if (task_threads(mach_task_self(), &threads, &count) == KERN_SUCCESS && threads != nullptr)
  {
    total_threads = count;
    cur_threads.reserve(count);
    deltas.reserve(count);
    for (mach_msg_type_number_t i = 0; i < count; ++i)
    {
      const thread_t t = threads[i];
      thread_identifier_info_data_t id_info{};
      mach_msg_type_number_t id_cnt = THREAD_IDENTIFIER_INFO_COUNT;
      const bool has_id =
          thread_info(t, THREAD_IDENTIFIER_INFO, reinterpret_cast<thread_info_t>(&id_info),
                      &id_cnt) == KERN_SUCCESS;
      thread_basic_info_data_t basic{};
      mach_msg_type_number_t b_cnt = THREAD_BASIC_INFO_COUNT;
      const bool has_basic =
          thread_info(t, THREAD_BASIC_INFO, reinterpret_cast<thread_info_t>(&basic), &b_cnt) ==
          KERN_SUCCESS;
      thread_extended_info_data_t ext{};
      mach_msg_type_number_t e_cnt = THREAD_EXTENDED_INFO_COUNT;
      const bool has_ext =
          thread_info(t, THREAD_EXTENDED_INFO, reinterpret_cast<thread_info_t>(&ext), &e_cnt) ==
          KERN_SUCCESS;
      mach_port_deallocate(mach_task_self(), t);
      if (!has_id || !has_basic)
        continue;
      DOLSeg64ThrSample s{};
      s.tid = id_info.thread_id;
      s.user_us = static_cast<uint64_t>(basic.user_time.seconds) * 1000000ull +
                  static_cast<uint64_t>(basic.user_time.microseconds);
      s.sys_us = static_cast<uint64_t>(basic.system_time.seconds) * 1000000ull +
                 static_cast<uint64_t>(basic.system_time.microseconds);
      if (has_ext && ext.pth_name[0] != '\0')
      {
        std::snprintf(s.name, sizeof(s.name), "%s", ext.pth_name);
        for (char* p = s.name; *p; ++p)
        {
          const unsigned char c = static_cast<unsigned char>(*p);
          if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
                c == '.' || c == '_' || c == '-'))
            *p = '_';
        }
      }
      else
      {
        std::snprintf(s.name, sizeof(s.name), "t%llx",
                      static_cast<unsigned long long>(s.tid & 0xFFFFFull));
      }
      if (st.initialized)
      {
        bool found = false;
        uint64_t du = 0;
        uint64_t ds = 0;
        for (const auto& p : st.prev_threads)
        {
          if (p.tid == s.tid)
          {
            found = true;
            du = (s.user_us >= p.user_us) ? (s.user_us - p.user_us) : 0ull;
            ds = (s.sys_us >= p.sys_us) ? (s.sys_us - p.sys_us) : 0ull;
            break;
          }
        }
        if (!found)
        {
          du = s.user_us;
          ds = s.sys_us;
        }
        sum_u_us += du;
        sum_s_us += ds;
        if (du + ds >= 10000ull)
        {
          ThrDelta d{};
          d.user_us = du;
          d.sys_us = ds;
          d.tot_us = du + ds;
          d.is_new = !found;
          std::snprintf(d.name, sizeof(d.name), "%s", s.name);
          deltas.push_back(d);
        }
      }
      cur_threads.push_back(s);
    }
    if (count > 0)
    {
      vm_deallocate(mach_task_self(), reinterpret_cast<vm_address_t>(threads),
                    static_cast<vm_size_t>(count) * sizeof(thread_act_t));
    }
  }

  // 2. XNU VM & page-fault breakdown.
  task_vm_info_data_t vm{};
  mach_msg_type_number_t vm_cnt = TASK_VM_INFO_COUNT;
  const bool has_vm =
      task_info(mach_task_self(), TASK_VM_INFO, reinterpret_cast<task_info_t>(&vm), &vm_cnt) ==
      KERN_SUCCESS;
  uint32_t cur_decompr = 0;
  bool cur_has_decompr = false;
#ifdef TASK_VM_INFO_REV5_COUNT
  if (has_vm && vm_cnt >= TASK_VM_INFO_REV5_COUNT)
  {
    cur_decompr = static_cast<uint32_t>(vm.decompressions);
    cur_has_decompr = true;
  }
#endif

  task_events_info_data_t ev{};
  mach_msg_type_number_t ev_cnt = TASK_EVENTS_INFO_COUNT;
  const bool has_ev =
      task_info(mach_task_self(), TASK_EVENTS_INFO, reinterpret_cast<task_info_t>(&ev), &ev_cnt) ==
      KERN_SUCCESS;
  const uint32_t cur_faults = has_ev ? static_cast<uint32_t>(ev.faults) : 0u;
  const uint32_t cur_pageins = has_ev ? static_cast<uint32_t>(ev.pageins) : 0u;
  const uint32_t cur_cow = has_ev ? static_cast<uint32_t>(ev.cow_faults) : 0u;
  const uint32_t cur_csw = has_ev ? static_cast<uint32_t>(ev.csw) : 0u;

  struct rusage ru{};
  const bool has_ru = (getrusage(RUSAGE_SELF, &ru) == 0);
  const uint64_t cur_minflt = (has_ru && ru.ru_minflt > 0) ? static_cast<uint64_t>(ru.ru_minflt) : 0ull;
  const uint64_t cur_majflt = (has_ru && ru.ru_majflt > 0) ? static_cast<uint64_t>(ru.ru_majflt) : 0ull;
  const uint64_t cur_nivcsw = (has_ru && ru.ru_nivcsw > 0) ? static_cast<uint64_t>(ru.ru_nivcsw) : 0ull;

  uint64_t dojit = 0, fp0 = 0, fp1 = 0, clr = 0, code_b = 0, live_blks = 0;
  if (is_cir)
    CIRProfiler::SnapshotSeg64CacheProbe(&dojit, &fp0, &fp1, &clr, &code_b, &live_blks);

  if (st.initialized && dt_ms > 100.0)
  {
    const double dt_s = dt_ms * 1e-3;
    const double pct_scale = 100.0 / (dt_ms * 1000.0);
    std::sort(deltas.begin(), deltas.end(),
              [](const ThrDelta& a, const ThrDelta& b) { return a.tot_us > b.tot_us; });
    char thr_buf[420] = {};
    size_t pos = 0;
    const size_t n = std::min<size_t>(deltas.size(), 8u);
    for (size_t i = 0; i < n && pos + 1 < sizeof(thr_buf); ++i)
    {
      const int w = std::snprintf(thr_buf + pos, sizeof(thr_buf) - pos, "%s%s%s:%.1f+%.1f",
                                  (i == 0) ? "" : ",", deltas[i].is_new ? "*" : "", deltas[i].name,
                                  static_cast<double>(deltas[i].user_us) * pct_scale,
                                  static_cast<double>(deltas[i].sys_us) * pct_scale);
      if (w <= 0)
        break;
      pos += static_cast<size_t>(std::min<int>(w, static_cast<int>(sizeof(thr_buf) - pos - 1)));
    }
    const double inv_mib = 1.0 / (1024.0 * 1024.0);
    double fp_mb = 0.0, res_mb = 0.0, comp_mb = 0.0;
    double int_mb = 0.0, ext_mb = 0.0, reus_mb = 0.0, purgv_mb = 0.0;
    if (has_vm)
    {
      res_mb = static_cast<double>(vm.resident_size) * inv_mib;
      comp_mb = static_cast<double>(vm.compressed) * inv_mib;
#ifdef TASK_VM_INFO_REV1_COUNT
      if (vm_cnt >= TASK_VM_INFO_REV1_COUNT)
      {
        fp_mb = static_cast<double>(vm.phys_footprint) * inv_mib;
        int_mb = static_cast<double>(vm.internal) * inv_mib;
        ext_mb = static_cast<double>(vm.external) * inv_mib;
        reus_mb = static_cast<double>(vm.reusable) * inv_mib;
        purgv_mb = static_cast<double>(vm.purgeable_volatile_resident) * inv_mib;
      }
#endif
    }
    const double flt_s = static_cast<double>(cur_faults - st.prev_faults) / dt_s;
    const double pi_s = static_cast<double>(cur_pageins - st.prev_pageins) / dt_s;
    const double cow_s = static_cast<double>(cur_cow - st.prev_cow) / dt_s;
    const double csw_s = static_cast<double>(cur_csw - st.prev_csw) / dt_s;
    const double decompr_s = (cur_has_decompr && st.has_decompr)
                                 ? (static_cast<double>(cur_decompr - st.prev_decompr) / dt_s)
                                 : -1.0;
    const double minflt_s =
        (cur_minflt >= st.prev_minflt) ? (static_cast<double>(cur_minflt - st.prev_minflt) / dt_s) : 0.0;
    const double majflt_s =
        (cur_majflt >= st.prev_majflt) ? (static_cast<double>(cur_majflt - st.prev_majflt) / dt_s) : 0.0;
    const double nivcsw_s =
        (cur_nivcsw >= st.prev_nivcsw) ? (static_cast<double>(cur_nivcsw - st.prev_nivcsw) / dt_s) : 0.0;

    char msg[960] = {};
    int w = std::snprintf(
        msg, sizeof(msg),
        "dt=%.2fs n_thr=%u sum=%.1f+%.1f%% vm[fp=%.0fM res=%.0fM comp=%.0fM int=%.0fM ext=%.0fM "
        "reus=%.0fM purgv=%.0fM] flt[ev=%.0f/s min=%.0f/s maj=%.0f/s pi=%.0f/s cow=%.0f/s "
        "decompr=%.0f/s csw=%.0f/s ics=%.0f/s] top_thr=[%s]",
        dt_s, total_threads, static_cast<double>(sum_u_us) * pct_scale,
        static_cast<double>(sum_s_us) * pct_scale, fp_mb, res_mb, comp_mb, int_mb, ext_mb,
        reus_mb, purgv_mb, flt_s, minflt_s, majflt_s, pi_s, cow_s, decompr_s, csw_s, nivcsw_s,
        thr_buf);
    if (is_cir && w > 0 && static_cast<size_t>(w) + 1 < sizeof(msg))
    {
      const uint64_t d_dojit = (dojit >= st.prev_dojit) ? (dojit - st.prev_dojit) : 0ull;
      const uint64_t d_fp0 = (fp0 >= st.prev_dojit_fp0) ? (fp0 - st.prev_dojit_fp0) : 0ull;
      const uint64_t d_fp1 = (fp1 >= st.prev_dojit_fp1) ? (fp1 - st.prev_dojit_fp1) : 0ull;
      const uint64_t d_clr = (clr >= st.prev_clear) ? (clr - st.prev_clear) : 0ull;
      std::snprintf(msg + w, sizeof(msg) - static_cast<size_t>(w),
                    " cir[dojit=%llu(fp0=%llu,fp1=%llu) clr=%llu code=%lluKB blks=%llu]",
                    static_cast<unsigned long long>(d_dojit),
                    static_cast<unsigned long long>(d_fp0),
                    static_cast<unsigned long long>(d_fp1),
                    static_cast<unsigned long long>(d_clr),
                    static_cast<unsigned long long>(code_b >> 10),
                    static_cast<unsigned long long>(live_blks));
    }
    Log("diag.seg64_thread_vm_probe", msg);
  }

  st.prev_threads.swap(cur_threads);
  st.last_ts_ms = timestamp_ms;
  st.prev_faults = cur_faults;
  st.prev_pageins = cur_pageins;
  st.prev_cow = cur_cow;
  st.prev_csw = cur_csw;
  st.prev_decompr = cur_decompr;
  st.has_decompr = cur_has_decompr;
  st.prev_minflt = cur_minflt;
  st.prev_majflt = cur_majflt;
  st.prev_nivcsw = cur_nivcsw;
  st.prev_dojit = dojit;
  st.prev_dojit_fp0 = fp0;
  st.prev_dojit_fp1 = fp1;
  st.prev_clear = clr;
  st.initialized = true;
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
    if (g_running.load(std::memory_order_relaxed))
    {
      // TEMP PROBE Seg64 - remove after next physical iPhone capture.
      DOLMaybeEmitSeg64ThreadVmProbe(timestamp, is_cir);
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
