"""RPCS3 host policy fixture for correctness checks only; no performance model."""
from __future__ import annotations
import json
from pathlib import Path
import subprocess

POLICY_HARNESS_CPP = r"""
#include <atomic>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <iostream>
#include <string>
#include <string_view>

// Minimal host shims so we compile the REAL RPCS3IOSExperimentalPolicy.cpp verbatim
#define RPCS3_IOS 1
#define ARCH_ARM64 1

// Replace inline ARM64 cntfrq_el0 read only for x86_64 host compilation (A18 Pro cntfrq = 1 GHz)
#if !defined(__aarch64__) && !defined(__arm64__)
static inline uint64_t rbx_host_mock_cntfrq() noexcept { return 1'000'000'000ULL; }
#endif

// Weak hook matching pinned MoltenVK d19d3a42 (Core 655+)
extern "C" int rbx_mvk_in_pass_read_barrier_waits(void) { return 1; }

namespace utils {
inline uint64_t arm_timer_scale = 1;
inline void init_arm_timer_scale() noexcept { arm_timer_scale = 1; }
inline uint64_t get_tsc() noexcept { return 0; }
}

// Stubs for util/types.hpp and enums
#include "util/types.hpp"

enum class ios_experimental_mode : uint32_t { automatic = 0, enabled = 1, disabled = 2 };
enum class ios_fifo_cache_size : uint32_t { _1_kib = 0, _4_kib = 1 };
enum class ios_fifo_idle_mode : uint32_t { yield = 0, wait_for_event = 1, bounded_sleep = 2 };
enum class ios_spu_spin_timing : uint32_t { reference = 0, calibrated = 1 };
enum class ios_spu_warmup_scope : uint32_t { god_of_war_iii = 0, all_titles_with_metadata = 1 };

template <typename T>
struct mock_cfg_node {
    T val{};
    mock_cfg_node() = default;
    mock_cfg_node(T v) : val(v) {}
    operator T() const noexcept { return val; }
    T get() const noexcept { return val; }
    mock_cfg_node& operator=(T v) noexcept { val = v; return *this; }
};

struct mock_cfg_t {
    struct {
        mock_cfg_node<bool> rsx_accurate_res_access{false};
    } core;
    struct {
        struct {
            mock_cfg_node<bool> asynchronous_texture_streaming{false};
        } vk;
    } video;
    struct {
        mock_cfg_node<ios_experimental_mode> fps_optimization_batch{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> dma_copy_specialization{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> texture_hash_hybrid{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> texture_validation_epoch{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> deferred_fbo_writeback{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> early_submit{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> noop_putllc_keeps_reservations{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> rsx_idle_park{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> rsx_thread_priority{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> passive_lock_fairness{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> ppu_grace{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> metal_renderer{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> texture_residency{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> stale_texture_sweep{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> scoped_texture_revalidation{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> scoped_cpu_blit{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> writer_yield_no_depress{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> writer_park_spin{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> lever_comparison{ios_experimental_mode::disabled};
        mock_cfg_node<ios_experimental_mode> event_waits_when_hot{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> texture_prehash{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> put_epoch_horizon{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> heavy_putllc_trace{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> ppu_region_profile{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> texture_lookup_memo{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> neon_byte_swap{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> gpu_memory_packing{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> neon_primitive_restart{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> precomputed_indices{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> mobile_spu_scheduling{ios_experimental_mode::automatic};
        mock_cfg_node<ios_fifo_cache_size> fifo_cache_size{ios_fifo_cache_size::_1_kib};
        mock_cfg_node<ios_fifo_idle_mode> fifo_idle_mode{ios_fifo_idle_mode::yield};
        mock_cfg_node<ios_experimental_mode> deferred_get_publishing{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> getllar_backoff{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> rsx_dma_wait_parking{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> vulkan_command_buffer_reclamation{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> expanded_spu_scratch{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> gow3_mlaa_bypass{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> post_aa{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> gow3_poll_sleep{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> frame_work_interval{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> moltenvk_async_submits{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> mvk_encode_lowered{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> ppu_wait_floor{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> waiting_suspend{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> position_invariance{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> spu_object_prefetch{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> zcull_on_demand{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> zcull_wait_guard{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> zcull_cond_no_wait{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> zcull_async_reads{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> zcull_depth_guard{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> fast_jit_load{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> jit_object_release{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> spirv_disk_cache{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> hardware_crypto{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> zcull_conservative_reports{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> spu_noop_spin_wait{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> spu_direct_object_hits{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> in_pass_read_transitions{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> native_half_registers{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> load_op_clear{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> spu_qos_below_rsx{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> fifo_nop_fast_path{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> light_measurement{ios_experimental_mode::automatic};
        mock_cfg_node<ios_experimental_mode> gpu_timing{ios_experimental_mode::automatic};
        mock_cfg_node<ios_spu_spin_timing> spu_spin_timing{ios_spu_spin_timing::reference};
        mock_cfg_node<ios_experimental_mode> busy_wait_reference{ios_experimental_mode::automatic};
        mock_cfg_node<uint32_t> spu_object_cache_retained_keys{2};
        mock_cfg_node<ios_spu_warmup_scope> spu_warmup_scope{ios_spu_warmup_scope::god_of_war_iii};
        mock_cfg_node<ios_experimental_mode> persistent_spu_object_cache{ios_experimental_mode::automatic};
    } ios_experimental;
};
static mock_cfg_t g_cfg;

struct mock_emu_t {
    std::string title_id = "BLES01807";
    std::string app_ver = "01.00";
    const std::string& GetTitleID() const noexcept { return title_id; }
    const std::string& GetAppVersion() const noexcept { return app_ver; }
};
static mock_emu_t Emu;

namespace rpcs3::spu::object_cache { inline constexpr bool arm64_objects_relocatable = true; }
inline void configure_buffer_optimizations(bool, bool, bool) noexcept {}
namespace fs { inline bool write_file(const std::string&, int, const void*, size_t) { return true; } }

struct mock_log_ch {
    template <typename... Args> void notice(const char*, Args&&...) const noexcept {}
    template <typename... Args> void warning(const char*, Args&&...) const noexcept {}
};
#define LOG_CHANNEL(name, ...) static mock_log_ch name

// Include preprocessed real policy source (inline asm line patched only on x86_64)
#include "policy_unit.inc"

static void set_all_mode(ios_experimental_mode m) {
    auto& e = g_cfg.ios_experimental;
    e.fps_optimization_batch = m;
    e.dma_copy_specialization = m;
    e.texture_hash_hybrid = m;
    e.texture_validation_epoch = m;
    e.deferred_fbo_writeback = m;
    e.early_submit = m;
    e.noop_putllc_keeps_reservations = m;
    e.rsx_idle_park = m;
    e.rsx_thread_priority = m;
    e.passive_lock_fairness = m;
    e.ppu_grace = m;
    e.texture_residency = m;
    e.stale_texture_sweep = m;
    e.scoped_texture_revalidation = m;
    e.scoped_cpu_blit = m;
    e.writer_yield_no_depress = m;
    e.writer_park_spin = m;
    e.event_waits_when_hot = m;
    e.texture_prehash = m;
    e.put_epoch_horizon = m;
    e.texture_lookup_memo = m;
    e.gpu_memory_packing = m;
    e.frame_work_interval = m;
    e.moltenvk_async_submits = m;
    e.mvk_encode_lowered = m;
    e.ppu_wait_floor = m;
    e.waiting_suspend = m;
    e.spu_object_prefetch = m;
    e.zcull_on_demand = m;
    e.zcull_wait_guard = m;
    e.zcull_cond_no_wait = m;
    e.zcull_async_reads = m;
    e.zcull_depth_guard = m;
    e.spu_noop_spin_wait = m;
    e.in_pass_read_transitions = m;
    e.native_half_registers = m;
    e.load_op_clear = m;
    e.spu_qos_below_rsx = m;
    e.fifo_nop_fast_path = m;
    e.gpu_timing = m;
}

static void emit_policy(const char* title, const char* mode_name, ios_experimental_mode m) {
    Emu.title_id = title;
    g_cfg = mock_cfg_t{};
    set_all_mode(m);
    rpcs3::ios::resolve_experimental_policy();
    const auto& p = rpcs3::ios::get_experimental_policy();
    std::printf(
        "{\"title\":\"%s\",\"mode\":\"%s\","
        "\"dma_copy\":%d,\"tex_hash_hybrid\":%d,\"tex_epoch\":%d,\"scoped_reval\":%d,"
        "\"put_horizon\":%d,\"tex_memo\":%d,\"tex_prehash\":%d,\"tex_residency\":%d,"
        "\"stale_sweep\":%d,\"noop_putllc\":%d,\"spu_noop_spin\":%d,\"spu_qos\":%d,"
        "\"waiting_suspend\":%d,\"ppu_wait_floor\":%d,\"frame_wi\":%d,\"mvk_qos\":%d,"
        "\"early_submit\":%d,\"early_boundary\":%d,\"zcull_demand\":%d,\"zcull_async\":%d,"
        "\"zcull_watched\":%d,\"zcull_depth_guard\":%d,\"zcull_cond_no_wait\":%d,"
        "\"in_pass_read\":%d,\"load_op_clear\":%d,\"native_half\":%d,\"fifo_nop\":%d,"
        "\"spu_prefetch\":%d,\"gpu_packing\":%d,\"gpu_timing\":%d,\"mvk_async\":%d,"
        "\"rsx_park\":%d,\"rsx_prio\":%d,\"passive_fair\":%d,\"ppu_grace\":%d,"
        "\"spu_direct\":%d,\"fast_jit\":%d,\"spirv_cache\":%d,\"hw_crypto\":%d}\n",
        title, mode_name,
        (int)p.dma_copy_specialization, (int)p.texture_hash_hybrid, (int)p.texture_validation_epoch,
        (int)p.scoped_texture_revalidation, (int)p.put_epoch_horizon, (int)p.texture_lookup_memo,
        (int)p.texture_prehash, (int)p.texture_residency, (int)p.stale_texture_sweep,
        (int)p.noop_putllc_keeps_reservations, (int)p.spu_noop_spin_wait, (int)p.spu_qos_below_rsx,
        (int)p.waiting_suspend, (int)p.ppu_wait_floor, (int)p.frame_work_interval, (int)p.mvk_encode_lowered,
        (int)p.early_submit, (int)p.early_submit_at_pass_boundary, (int)p.zcull_on_demand,
        (int)p.zcull_async_reads, (int)p.zcull_watched_flush, (int)p.zcull_depth_guard,
        (int)p.zcull_cond_no_wait, (int)p.in_pass_read_transitions, (int)p.load_op_clear,
        (int)p.native_half_registers, (int)p.fifo_nop_fast_path, (int)p.spu_object_prefetch,
        (int)p.gpu_memory_packing, (int)p.gpu_timing, (int)p.moltenvk_async_submits,
        (int)p.rsx_idle_park, (int)p.rsx_thread_priority, (int)p.passive_lock_fairness,
        (int)p.ppu_grace, (int)p.spu_direct_object_hits, (int)p.fast_jit_load,
        (int)p.spirv_disk_cache, (int)p.hardware_crypto);
}

int main() {
    const char* titles[] = {"BLES01807", "BLES01717", "BCES00510", "BLES00158", "BLUS99999"};
    for (const char* t : titles) {
        emit_policy(t, "auto", ios_experimental_mode::automatic);
        emit_policy(t, "disabled", ios_experimental_mode::disabled);
    }
    return 0;
}
"""


def read_text(path: Path) -> str:
    return path.read_text(encoding="utf-8", errors="replace")


def compile_and_run_policy(source: Path, cxx: str, work: Path) -> dict:
    # Prepare real RPCS3IOSExperimentalPolicy.cpp with ONLY the x86_64 host asm stub for cntfrq_el0
    policy_src = read_text(source / "rpcs3/ios/RPCS3IOSExperimentalPolicy.cpp")
    # Strip #include lines that depend on full RPCS3 build tree; keep real iOS header includes!
    keep_lines = []
    skip_headers = {
        '"stdafx.h"', '"Emu/Cell/SPUObjectCachePolicy.h"', '"Emu/RSX/Common/BufferUtils.h"',
        '"Emu/system_config.h"', '"Emu/System.h"', '"Utilities/File.h"', '"util/asm.hpp"',
        '"util/logs.hpp"', '"IOSCryptoA64.h"', '"IOSMemoryPressurePolicy.h"',
        '"IOSLocalProfileStore933.h"', '"IOSDeferredCommit.h"', '"IOSEarlySubmit.h"',
        '"IOSRsxIdlePark.h"', '"IOSPassiveLockGate.h"', '"IOSReservationLockPolicy.h"',
        '"IOSWriterParkSpin917.h"', '"IOSTextureResidency.h"', '"IOSSpuObjectBindings.h"',
        '"IOSFlipDoneReplay.h"', '"IOSPostAA942.h"', '"IOSCapture912.h"',
        '"IOSTexturePrehash.h"', '"IOSJitLoad.h"',
    }
    for line in policy_src.splitlines():
        s = line.strip()
        if s.startswith("#include "):
            hdr = s[len("#include "):].split("//")[0].strip()
            if hdr in skip_headers:
                continue
        if '__asm__ volatile("mrs %0, cntfrq_el0"' in line:
            line = "\tfreq = rbx_host_mock_cntfrq();"
        keep_lines.append(line)

    # Provide lightweight stubs for the skipped pure-counter headers right before policy_unit.inc
    stubs = """
#include <chrono>
#include "RPCS3IOSExperimentalPolicy.h"
#include "IOSTitleLevers.h"
#include "IOSTextureValidationProfile.h"
#include "IOSStaleTextureSweep.h"
#include "IOSLoadOpClear907.h"
#include "IOSThreadQoS.h"
#include "IOSInPassReadTransition.h"
#include "IOSTextureLookupMemo.h"
#include "IOSZcullWatched.h"
#include "IOSGpuMemoryPacking.h"
#include "IOSThermalPolicy931.h"
#include "IOSLocalProfile933.h"
#include "IOSFrameInterval943.h"
#include "IOSMoltenVKEncodeQoS943.h"
#include "IOSPpuWaitFloor943.h"
#include "IOSWaitingSuspend944.h"

namespace rpcs3::ios {
namespace deferred_commit { inline std::atomic<bool> enabled{false}; constexpr bool is_dbz_budokai_hd_title(std::string_view t) noexcept { return t == "BLES01686" || t == "BLUS31036"; } }
namespace early_submit { inline std::atomic<bool> enabled{false}; inline std::atomic<bool> at_pass_boundary{false}; inline constexpr uint32_t max_deferred_draws = 32; inline constexpr uint32_t max_per_frame = 6; }
namespace rsx_idle_park { inline std::atomic<bool> enabled{false}; }
namespace passive_gate { inline std::atomic<bool> enabled{false}; inline std::atomic<uint64_t> grace_until{0}; inline std::atomic<bool> grace_enabled{false}; inline constexpr std::chrono::microseconds grace_window{100}; inline constexpr std::chrono::microseconds writer_deferral{500}; inline constexpr uint32_t starving_after = 3; }
inline std::atomic<bool> reservation_yield_no_depress{false};
namespace texture_residency { inline std::atomic<bool> enabled{false}; inline constexpr uint64_t min_idle_frames = 120; }
namespace texture_validation_scope { inline std::atomic<bool> enabled{false}; }
namespace texture_prehash { inline std::atomic<bool> enabled{false}; }
namespace capture912 { namespace putllc_trace { inline std::atomic<bool> armed{false}; } namespace ppu_profile { inline std::atomic<bool> armed{false}; } }
namespace post_aa { inline std::atomic<bool> forced{false}; inline std::atomic<bool> automatic{false}; }
namespace jit_load { inline std::atomic<bool> fast_load{false}; inline std::atomic<bool> release_bytes{false}; }
namespace spu_direct_hit { inline std::atomic<bool> enabled{false}; }
namespace flip_done_replay { inline std::atomic<bool> enabled{false}; struct st { std::atomic<uint64_t> flips_since_clear{0}, absorbed_at_us{0}, absorbed{0}, replays{0}; }; inline st& state() { static st s; return s; } }
namespace local_profile933 { struct current { static current& instance() { static current c; return c; } prefetch_record prefetch() const { return {}; } void begin_boot(bool, bool) {} load_status status() const { return load_status::absent; } uint32_t skipped_lines() const { return 0; } }; }
constexpr bool is_god_of_war_iii_title(std::string_view t) noexcept { return t == "BCES00510" || t == "BCUS98111" || t == "BCES00516" || t == "BCES00791" || t == "BCAS25003" || t == "BCJS37001"; }
}
"""
    (work / "policy_unit.inc").write_text(stubs + "\n" + "\n".join(keep_lines) + "\n", encoding="utf-8")
    (work / "policy_harness.cpp").write_text(POLICY_HARNESS_CPP, encoding="utf-8")

    # Minimal util/types.hpp shim so we don't pull full RPCS3 boost/asm deps
    (work / "util").mkdir(exist_ok=True)
    (work / "util/types.hpp").write_text(
        "#pragma once\n#include <cstdint>\n#include <cstddef>\n"
        "using u8=std::uint8_t; using u16=std::uint16_t; using u32=std::uint32_t; using u64=std::uint64_t;\n"
        "using s8=std::int8_t; using s16=std::int16_t; using s32=std::int32_t; using s64=std::int64_t;\n"
        "using usz=std::size_t;\n",
        encoding="utf-8",
    )

    binary = work / "policy_harness"
    cmd = [
        cxx, "-std=c++20", "-O2", "-Wno-unused-function", "-Wno-unused-parameter",
        "-I", str(work),
        "-I", str(source / "rpcs3/ios"),
        str(work / "policy_harness.cpp"),
        "-o", str(binary),
    ]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"Policy harness compile failed:\n{r.stderr}")
    run_r = subprocess.run([str(binary)], capture_output=True, text=True, check=True)
    out = {}
    for line in run_r.stdout.strip().splitlines():
        row = json.loads(line)
        out.setdefault(row["title"], {})[row["mode"]] = row
    return out
