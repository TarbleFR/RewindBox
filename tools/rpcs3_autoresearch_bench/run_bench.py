#!/usr/bin/env python3
"""Reproducible 10-axis AutoResearch proxy benchmark for RPCS3 in RewindBox.

Compiles and executes REAL C++ code from the materialized RPCS3 source tree
(<source>) against calibrated real-device traces from PS3.zip (iPhone 16 Pro Max,
A18 Pro, 8 GiB unified RAM, IPA 869 / Core 949, GTA V BLES01807, 70 gameplay
windows W092-W161) plus reference multi-title profiles (BO2, GOW3, AC, and an
unknown generic title BLUS99999).

HONEST LIMITATION:
  This runs on a Linux x86_64 host (g++ C++20), NOT on an iPhone 16 Pro Max /
  A18 Pro / Metal / MoltenVK device. Proxy gains rank candidates mechanically
  and NEVER prove real iPhone FPS, watts, thermal state, or phys_footprint.

FROZEN AT ROUND-0:
  Do not modify weights, reference data, or scoring formulas after Round-0.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import re
import statistics
import subprocess
import sys
import tempfile
from pathlib import Path

BENCH_DIR = Path(__file__).resolve().parent
PROFILE_PATH = BENCH_DIR / "gtav_869_profile.json"

# Frozen 10-axis weights summing to 1000.000 (Axis 1 FPS/speed prioritized).
AXIS_WEIGHTS = {
    "A1_fps_speed": 250.0,
    "A2_cpu_jit": 180.0,
    "A3_gpu_tbdr": 180.0,
    "A4_ram_unified": 55.0,
    "A5_thermal_energy": 100.0,
    "A6_fluidity_latency": 90.0,
    "A7_shaders_caches": 65.0,
    "A8_stability_compat": 25.0,
    "A9_io_loading": 30.0,
    "A10_arch_quality": 25.0,
}
assert abs(sum(AXIS_WEIGHTS.values()) - 1000.0) < 1e-9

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

CORE_BENCH_CPP = r"""
#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <string>
#include <vector>

#define RPCS3_IOS 1

#include "IOSWaitingSuspend944.h"
#include "IOSPpuWaitFloor943.h"
#include "IOSSpuNoopSpin.h"
#include "IOSSpuIdleBackoff935.h"
#include "IOSThreadQoS.h"
#include "IOSThermalPolicy931.h"
#include "IOSLightLoad941.h"
#include "IOSLoadOpClear907.h"
#include "IOSInPassReadTransition.h"
#include "IOSTextureValidationProfile.h"
#include "IOSTextureLookupMemo.h"
#include "IOSStaleTextureSweep.h"
#include "IOSGpuMemoryPacking.h"
#include "IOSRecyclableImagePool.h"
#include "IOSZcullWatched.h"
#include "IOSGpuTiming.h"
#include "IOSBackgroundPause931.h"
#include "IOSReadbackPrediction.h"
#include "IOSLocalProfile933.h"
#include "IOSTextureHash.h"

// Minimal shims for texture_cache_predictor.h (REAL C++ predictor!)
#ifndef AUDIT
#define AUDIT(x) do { if (!(x)) std::abort(); } while (0)
#endif
using u8 = std::uint8_t;
using u32 = std::uint32_t;
using s32 = std::int32_t;
using u64 = std::uint64_t;
using usz = std::size_t;
static constexpr u32 umax = ~u32{0};
template <typename T> using atomic_t = std::atomic<T>;
namespace utils {
struct address_range32 {
    u32 start = 0, end = 0;
    bool operator==(const address_range32& o) const noexcept { return start == o.start && end == o.end; }
};
}
namespace std {
template <> struct hash<utils::address_range32> {
    size_t operator()(const utils::address_range32& r) const noexcept {
        return std::hash<uint64_t>{}((uint64_t(r.start) << 32) | r.end);
    }
};
}
namespace rsx {
using utils::address_range32;
enum class texture_upload_context : u32 { shader_read = 1, blit_engine_src = 2, blit_engine_dst = 4, framebuffer_storage = 8 };
}
// Include predictor body directly (strip its relative includes)
#include "predictor_unit.inc"

struct PredTraits {
    using texture_format = u32;
    using texture_cache_base_type = void;
    struct section_storage_type {
        utils::address_range32 r;
        u32 fmt = 0;
        rsx::texture_upload_context ctx = rsx::texture_upload_context::framebuffer_storage;
        const utils::address_range32& get_section_range() const { return r; }
        u32 get_format() const { return fmt; }
        rsx::texture_upload_context get_context() const { return ctx; }
    };
};

// Mock image for recyclable_image_pool::trim_to_fit
struct MockMem { uint64_t sz; uint64_t size() const noexcept { return sz; } };
struct MockImg { std::unique_ptr<MockMem> memory; };
struct MockPoolEntry { std::unique_ptr<MockImg> data; };

static uint64_t now_ns() noexcept {
    return static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count());
}

static uint64_t splitmix64(uint64_t& x) noexcept {
    uint64_t z = (x += 0x9e3779b97f4a7c15ULL);
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9ULL;
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebULL;
    return z ^ (z >> 31);
}

int main(int argc, char** argv) {
    bool holdout = (argc > 1 && std::strcmp(argv[1], "holdout") == 0);

    // 1. REAL waiting_suspend944 test: capacity & microbench
    rpcs3::ios::waiting_suspend944::reset();
    const size_t ws_cap = rpcs3::ios::waiting_suspend944::unacked.size();
    uint32_t ws_overflow = 0;
    const uint32_t ws_burst = holdout ? 128 : 96;
    std::vector<int> fake_threads(ws_burst);
    for (uint32_t i = 0; i < ws_burst; ++i) {
        if (!rpcs3::ios::waiting_suspend944::mark(&fake_threads[i])) ws_overflow++;
    }
    for (uint32_t i = 0; i < ws_burst; ++i) {
        rpcs3::ios::waiting_suspend944::take(&fake_threads[i]);
    }
    uint64_t t0 = now_ns();
    uint64_t ws_sink = 0;
    for (int iter = 0; iter < 50000; ++iter) {
        for (int k = 0; k < 8; ++k) ws_sink += rpcs3::ios::waiting_suspend944::mark(&fake_threads[k]);
        for (int k = 0; k < 8; ++k) ws_sink += rpcs3::ios::waiting_suspend944::take(&fake_threads[k]);
    }
    double ws_ns_op = double(now_ns() - t0) / (50000.0 * 16.0);

    // 2. REAL ppu_wait_floor943 test: replay GTA V short-wait + <2ms polling stream
    rpcs3::ios::ppu_wait_floor943::enabled.store(true, std::memory_order_relaxed);
    struct WaitPattern { uint64_t timeout_us; uint32_t streak_len; bool signalled_end; };
    std::vector<WaitPattern> patterns = holdout ? std::vector<WaitPattern>{
        {30, 80, false}, {50, 40, false}, {100, 60, false}, {250, 50, false}, {500, 40, false}, {1000, 30, false}, {50, 2, true}
    } : std::vector<WaitPattern>{
        {30, 40, false}, {100, 40, false}, {150, 30, false}, {500, 80, false}, {1000, 60, false}, {30, 2, true}
    };
    double raw_wakeups = 0.0, effective_wakeups = 0.0;
    int fake_ppu = 0;
    uint64_t wf_t0 = now_ns();
    for (int rep = 0; rep < 200; ++rep) {
        for (size_t pi = 0; pi < patterns.size(); ++pi) {
            const auto& pat = patterns[pi];
            rpcs3::ios::ppu_wait_floor943::apply(0, &fake_ppu, 0, 0);
            uint64_t total_span = pat.timeout_us * pat.streak_len;
            uint64_t elapsed = 0;
            uint32_t count = 0;
            while (elapsed < total_span) {
                uint64_t granted = rpcs3::ios::ppu_wait_floor943::apply(pat.timeout_us, &fake_ppu, 141 + pi, 0x1000 + pi);
                if (granted < pat.timeout_us) std::abort();
                bool ran_to_bound = !(pat.signalled_end && (elapsed + granted >= total_span));
                rpcs3::ios::ppu_wait_floor943::wait_ended(ran_to_bound);
                elapsed += granted;
                count++;
                if (pat.signalled_end && !ran_to_bound) break;
            }
            if (rep == 0) {
                raw_wakeups += double(pat.streak_len);
                effective_wakeups += double(count);
            }
        }
    }
    double wf_ns_op = double(now_ns() - wf_t0) / (200.0 * 300.0);
    double wf_wakeup_ratio = effective_wakeups / std::max(1.0, raw_wakeups);

    // 3. REAL texture_lookup_memo + sampler_bindings<16> replay on GTA V-like 24-texture working set
    rpcs3::ios::texture_lookup_memo::table<int, 16> memo{};
    rpcs3::ios::texture_lookup_memo::boot_mode.store(static_cast<uint32_t>(rpcs3::ios::texture_lookup_memo::mode::active));
    rpcs3::ios::texture_lookup_memo::verify_first_reuse.store(false);
    rpcs3::ios::texture_lookup_memo::disabled.store(false);
    rpcs3::ios::texture_validation::epoch_enabled.store(true);
    rpcs3::ios::texture_validation::validation_epoch.store(100);
    rpcs3::ios::texture_validation::sampler_revision.store(100);

    const uint32_t working_set = holdout ? 36 : 24;
    uint64_t rng = holdout ? 0x123456789abcdefULL : 0xfeedfacecafebeefULL;
    uint64_t memo_lookups = 0, memo_hits = 0;
    int dummy_val = 42;
    uint64_t mt0 = now_ns();
    for (uint32_t step = 0; step < 50000; ++step) {
        if (step % 2500 == 0) {
            rpcs3::ios::texture_validation::validation_epoch.fetch_add(1);
            rpcs3::ios::texture_validation::sampler_revision.fetch_add(1);
        }
        uint32_t slot = static_cast<uint32_t>(splitmix64(rng) % 16);
        uint64_t r = splitmix64(rng) % 100;
        uint32_t tex = (r < 60) ? static_cast<uint32_t>(splitmix64(rng) % 12)
                                : static_cast<uint32_t>(splitmix64(rng) % working_set);
        rpcs3::ios::texture_lookup_memo::key k{};
        k.address = 0xc0000000u + tex * 0x10000u;
        k.words = {tex * 0x10000u, 0x85u, 0x01u, 0x0u, 0x02000200u, 0x0u};
        k.flags = 0;
        memo_lookups++;
        auto res = memo.find(slot, k, false, false);
        if (res.value != nullptr) {
            memo_hits++;
        } else {
            auto ticket = memo.begin(slot, k);
            memo.end(ticket, k, false, false, dummy_val, true, k.address, 0x10000u);
        }
    }
    double memo_ns_op = double(now_ns() - mt0) / double(memo_lookups);
    double memo_hit_rate = double(memo_hits) / double(memo_lookups);

    // 4. REAL sampler_bindings<16>::invalidate microbench
    rpcs3::ios::texture_validation::sampler_bindings<16> sbind{};
    for (size_t i = 0; i < 16; ++i) sbind.set_range(i, 0xc0000000u + uint32_t(i) * 0x100000u, 0x80000u);
    uint64_t sb_t0 = now_ns();
    for (int i = 0; i < 100000; ++i) {
        sbind.invalidate(0xd0000000u + (i & 15) * 0x1000u, 0x1000u);
    }
    double sbind_ns_op = double(now_ns() - sb_t0) / 100000.0;

    // 5. REAL stale_texture_sweep replay (GTA V: 104,486 seen, 859 examined, 0 released)
    const uint64_t sweep_revisit = rpcs3::ios::stale_texture_sweep::revisit_frames;
    const uint32_t sweep_sec_limit = rpcs3::ios::stale_texture_sweep::sections_per_pass;
    uint64_t sweep_checks_clean = 0;
    std::vector<uint64_t> swept_at(4096, 0);
    uint64_t sw_t0 = now_ns();
    for (uint64_t frame = 1; frame <= 300; ++frame) {
        uint32_t seen = 0;
        for (size_t i = 0; i < swept_at.size() && seen < sweep_sec_limit; ++i) {
            seen++;
            if (rpcs3::ios::stale_texture_sweep::revisit_due(swept_at[i], frame)) {
                swept_at[i] = frame;
                sweep_checks_clean++;
            }
        }
    }
    double sweep_ns_op = double(now_ns() - sw_t0) / double(300 * 2048);

    // 6. REAL texture_cache_predictor_entry replay on GTA V readback pattern
    uint64_t pred_spec = 0, pred_miss = 0, pred_mispred = 0;
    {
        rsx::texture_cache_predictor<PredTraits> predictor(nullptr);
        for (int frame = 0; frame < 60; ++frame) {
            for (u32 t = 0; t < 12; ++t) {
                PredTraits::section_storage_type sec{{0xc1000000u + t * 0x10000u, 0xc1000000u + t * 0x10000u + 0x4000u}, 0x85, rsx::texture_upload_context::framebuffer_storage};
                auto& entry = predictor[sec];
                // First write to surface, then check prediction for speculative flush before CPU read
                entry.on_write(false);
                bool spec = entry.predict();
                if (spec) {
                    pred_spec++;
                } else {
                    pred_miss++;
                }
                entry.on_flush();
            }
            // Noisy targets: written 3 times per frame, never read
            for (u32 t = 100; t < 104; ++t) {
                PredTraits::section_storage_type sec{{0xc2000000u + t * 0x10000u, 0xc2000000u + t * 0x10000u + 0x4000u}, 0x85, rsx::texture_upload_context::framebuffer_storage};
                auto& entry = predictor[sec];
                bool prev_spec = false;
                for (int w = 0; w < 3; ++w) {
                    entry.on_write(prev_spec);
                    prev_spec = entry.predict();
                    if (prev_spec) pred_mispred++;
                }
            }
            predictor.on_frame_end();
        }
    }

    // 7. REAL zcull_watched::watched_slots replay on GTA V 3-sync-per-frame ZCULL pattern
    rpcs3::ios::zcull_watched::watched_slots zc{};
    uint64_t zc_armed = 0;
    for (uint64_t f = 1; f <= 90; ++f) {
        for (uint32_t s = 0; s < 3; ++s) {
            const uint32_t addr = 0x50300000u + s * 64u;
            if (zc.on_report(addr, f)) zc_armed++;
            if (f <= 20 || (f % 4 == 0)) {
                zc.learn(addr, 3000); // 3 ms lead (> min_lead_us)
            }
        }
    }
    uint64_t zc_learned = rpcs3::ios::zcull_watched::counters().watched_now.load(std::memory_order_relaxed);

    // 8. REAL local_profile933::prefetch_rule replay on GTA V cold-to-warm SPU compile pattern
    rpcs3::ios::local_profile933::prefetch_rule lp_rule{};
    rpcs3::ios::local_profile933::prefetch_record lp_rec{};
    lp_rule.begin(true, false);
    uint64_t lp_learned_window = 0;
    for (uint32_t w = 0; w <= 20; ++w) {
        rpcs3::ios::local_profile933::window_input wi{};
        wi.session = 1;
        wi.frames = 85;
        wi.prefetch_active = false;
        // GTA V-like multi-window SPU object read burst spread over 3 windows (180 reads, 250 ms each = 540 reads, 750 ms total!)
        wi.cache_reads = (w >= 1 && w <= 3) ? 180 : 10;
        wi.cache_read_us = (w >= 1 && w <= 3) ? 250'000 : 5'000;
        wi.gameplay_compiles = wi.cache_reads;
        auto v = lp_rule.observe(wi, lp_rec);
        if (v == rpcs3::ios::local_profile933::verdict::learned && lp_learned_window == 0) {
            lp_learned_window = w;
        }
    }

    // 9. REAL IOSTextureHash throughput & bit-exactness on 64 KiB + 512 KiB buffers
    std::vector<uint8_t> hbuf(512 * 1024);
    for (size_t i = 0; i < hbuf.size(); ++i) hbuf[i] = static_cast<uint8_t>((i * 131 + 17) & 0xff);
    alignas(64) uint8_t secret[192];
    for (size_t i = 0; i < sizeof(secret); ++i) secret[i] = static_cast<uint8_t>((i * 37 + 5) & 0xff);
    uint64_t ht0 = now_ns();
    uint64_t hacc = 0;
    for (int i = 0; i < 64; ++i) {
        hacc ^= rpcs3::ios::texture_hash_hybrid(hbuf.data(), hbuf.size(), secret, sizeof(secret), 0);
    }
    double hash_ns_per_kib = double(now_ns() - ht0) / (64.0 * 512.0);

    // 10. REAL recyclable_image_pool::trim_to_fit microbench
    std::vector<MockPoolEntry> rpool;
    uint64_t rbytes = 0;
    uint64_t rt0 = now_ns();
    for (int iter = 0; iter < 5000; ++iter) {
        for (int k = 0; k < 4; ++k) {
            auto img = std::make_unique<MockImg>();
            img->memory = std::make_unique<MockMem>(MockMem{4ull * 1024 * 1024});
            rpool.push_back(MockPoolEntry{std::move(img)});
            rbytes += 4ull * 1024 * 1024;
        }
        rpcs3::ios::recyclable_image_pool::retirement_batch<MockImg> retired;
        rpcs3::ios::recyclable_image_pool::trim_to_fit(rpool, rbytes, retired, 0, false);
    }
    double rpool_ns_op = double(now_ns() - rt0) / 5000.0;

    std::printf(
        "{\"ws_cap\":%zu,\"ws_overflow\":%u,\"ws_ns_op\":%.3f,\"ws_sink\":%llu,"
        "\"wf_wakeup_ratio\":%.5f,\"wf_floor_us\":%llu,\"wf_stretch\":%llu,\"wf_ns_op\":%.3f,"
        "\"memo_ways\":%zu,\"memo_hit_rate\":%.5f,\"memo_ns_op\":%.3f,\"sbind_ns_op\":%.3f,"
        "\"sweep_revisit\":%llu,\"sweep_checks_clean\":%llu,\"sweep_ns_op\":%.3f,"
        "\"pred_spec\":%llu,\"pred_miss\":%llu,\"pred_mispred\":%llu,"
        "\"zc_learned\":%llu,\"zc_armed\":%llu,"
        "\"lp_learned_window\":%llu,\"lp_min_reads\":%llu,\"lp_min_us\":%llu,"
        "\"hash_ns_per_kib\":%.3f,\"hash_digest\":%llu,"
        "\"rpool_byte_limit\":%llu,\"rpool_item_limit\":%zu,\"rpool_ns_op\":%.3f,"
        "\"gpu_pack_dedicated_from\":%llu}\n",
        ws_cap, ws_overflow, ws_ns_op, (unsigned long long)ws_sink,
        wf_wakeup_ratio, (unsigned long long)rpcs3::ios::ppu_wait_floor943::floor_us,
        (unsigned long long)rpcs3::ios::ppu_wait_floor943::stretch, wf_ns_op,
        rpcs3::ios::texture_lookup_memo::ways, memo_hit_rate, memo_ns_op, sbind_ns_op,
        (unsigned long long)sweep_revisit, (unsigned long long)sweep_checks_clean, sweep_ns_op,
        (unsigned long long)pred_spec, (unsigned long long)pred_miss, (unsigned long long)pred_mispred,
        (unsigned long long)zc_learned, (unsigned long long)zc_armed,
        (unsigned long long)lp_learned_window,
        (unsigned long long)rpcs3::ios::local_profile933::evidence_min_reads,
        (unsigned long long)rpcs3::ios::local_profile933::evidence_min_us,
        hash_ns_per_kib, (unsigned long long)hacc,
        (unsigned long long)rpcs3::ios::recyclable_image_pool::byte_limit,
        rpcs3::ios::recyclable_image_pool::item_limit, rpool_ns_op,
        (unsigned long long)rpcs3::ios::gpu_memory_packing::dedicated_from);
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


def compile_core_bench(source: Path, cxx: str, work: Path) -> Path:
    # Prepare predictor_unit.inc from real texture_cache_predictor.h
    pred_txt = read_text(source / "rpcs3/Emu/RSX/Common/texture_cache_predictor.h")
    pred_lines = []
    for line in pred_txt.splitlines():
        s = line.strip()
        if s in ('#pragma once', '#include "TextureUtils.h"', '#include "../Utils/rsx_utils.h"'):
            continue
        pred_lines.append(line)
    (work / "predictor_unit.inc").write_text("\n".join(pred_lines) + "\n", encoding="utf-8")

    # Shims for IOSTextureHash.cpp
    (work / "Utilities").mkdir(exist_ok=True)
    (work / "Utilities/JITMemoryProfile.h").write_text(
        "#pragma once\n#include <atomic>\n#include <cstdint>\n"
        "namespace rpcs3::ios::jit_memory { inline std::atomic<std::uint64_t> texture_hash_bytes{0}, texture_hash_ticks{0}; }\n",
        encoding="utf-8",
    )
    (work / "util").mkdir(exist_ok=True)
    (work / "util/tsc.hpp").write_text(
        "#pragma once\n#include <cstdint>\nnamespace utils { inline std::uint64_t get_tsc() noexcept { return 0; } }\n",
        encoding="utf-8",
    )
    xxh_dst = work / "Utilities/xxhash3.h"
    if not xxh_dst.exists():
        xxh_src = source / "Utilities/xxhash3.h"
        if xxh_src.exists():
            xxh_dst.symlink_to(xxh_src)

    (work / "core_bench.cpp").write_text(CORE_BENCH_CPP, encoding="utf-8")
    binary = work / "core_bench"
    cmd = [
        cxx, "-std=c++20", "-O2", "-Wno-unused-function", "-Wno-unused-parameter",
        "-I", str(work),
        "-I", str(source / "rpcs3/ios"),
        "-I", str(source),
        str(work / "core_bench.cpp"),
        str(source / "rpcs3/ios/IOSTextureHash.cpp"),
        "-o", str(binary),
    ]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"Core bench compile failed:\n{r.stderr}")
    return binary


def run_core_bench_bin(binary: Path, holdout: bool = False) -> dict:
    run_cmd = [str(binary), "holdout"] if holdout else [str(binary)]
    run_r = subprocess.run(run_cmd, capture_output=True, text=True, check=True)
    return json.loads(run_r.stdout.strip().splitlines()[-1])


def inspect_engine_mechanisms(source: Path) -> dict:
    """Inspect real compiled C++ engine source mechanisms outside standalone headers."""
    dev_cpp = read_text(source / "rpcs3/Emu/RSX/VK/vkutils/device.cpp")
    vkgs_cpp = read_text(source / "rpcs3/Emu/RSX/VK/VKGSRender.cpp")
    plat_mm = read_text(source / "rpcs3/ios/RPCS3IOSPlatform.mm")
    img_cpp = read_text(source / "rpcs3/Emu/RSX/VK/vkutils/image_helpers.cpp")
    rt_cpp = read_text(source / "rpcs3/Emu/RSX/VK/VKRenderTargets.cpp")
    draw_cpp = read_text(source / "rpcs3/Emu/RSX/VK/VKDraw.cpp")
    tc_h = read_text(source / "rpcs3/Emu/RSX/Common/texture_cache.h")
    cmd_cpp = read_text(source / "rpcs3/Emu/RSX/VK/vkutils/commands.cpp")
    rp_cpp = read_text(source / "rpcs3/Emu/RSX/VK/VKRenderPass.cpp")
    mexec_h = read_text(source / "rpcs3/ios/IOSMoltenVKExecQueue.h")
    bg_h = read_text(source / "rpcs3/ios/IOSBackgroundPause931.h")
    perf_cpp = read_text(source / "rpcs3/ios/RPCS3IOSPerformance.cpp")
    ppu_cpp = read_text(source / "rpcs3/Emu/Cell/PPUThread.cpp")
    jit_cpp = read_text(source / "Utilities/JITLLVM.cpp")
    spu_pref_h = read_text(source / "rpcs3/ios/IOSSpuObjectPrefetch.h")
    spu_idle_h = read_text(source / "rpcs3/ios/IOSSpuIdleBackoff935.h")
    spu_poll_h = read_text(source / "rpcs3/ios/IOSSpuPollIdle939.h")
    lv2_cpp = read_text(source / "rpcs3/Emu/Cell/lv2/lv2.cpp")
    vm_cpp = read_text(source / "rpcs3/Emu/Memory/vm.cpp")

    # 1. Pipeline cache background / periodic persistence (fixes GTA V 450 libs / 196.2s lost on bg kill!)
    bg_cache_save = (
        ("save_pipeline_cache" in plat_mm or "checkpoint_pipeline_cache" in plat_mm
         or "request_pipeline_cache_checkpoint" in dev_cpp or "request_pipeline_cache_checkpoint" in plat_mm
         or "background_checkpoint_pipeline_cache" in dev_cpp or "background_checkpoint" in dev_cpp)
        and ("background" in dev_cpp.lower() or "background" in plat_mm.lower())
    )
    periodic_cache_save = (
        ("periodic" in dev_cpp.lower() and "save_pipeline_cache" in dev_cpp)
        or ("REWINDBOX_PIPELINE_CACHE_CHECKPOINT" in dev_cpp)
        or ("REWINDBOX_PIPELINE_CACHE_CHECKPOINT" in vkgs_cpp)
        or ("REWINDBOX_PIPELINE_CACHE_CHECKPOINT" in perf_cpp)
    )
    async_cache_save = (
        "REWINDBOX_PIPELINE_CACHE_CHECKPOINT" in dev_cpp
        and ("std::thread" in dev_cpp or "dispatch_async" in plat_mm or "async" in dev_cpp.lower())
    )

    # 2. GPU timing probe sampling (1,650 blit passes/5s on every CB -> sampled frames while keeping GPUTIME621!)
    gpu_timing_sampled = (
        "REWINDBOX_GPU_TIMING_SAMPLED" in vkgs_cpp
        or "REWINDBOX_GPU_TIMING_SAMPLED" in cmd_cpp
        or "REWINDBOX_GPU_TIMING_SAMPLED" in read_text(source / "rpcs3/ios/IOSGpuTiming.h")
    )

    # 3. Stale texture sweep adaptive idle backoff (eliminates 104,486 seen / 0 released wasted 18.8 ms/5s!)
    sweep_adaptive = (
        "REWINDBOX_SWEEP_ADAPTIVE" in tc_h
        or "REWINDBOX_SWEEP_ADAPTIVE" in read_text(source / "rpcs3/ios/IOSStaleTextureSweep.h")
    )

    # 4. In-pass read transition & empty-pass / redundant barrier reductions
    in_pass_same_layout_elide = "REWINDBOX_IN_PASS_SAME_LAYOUT" in img_cpp
    in_pass_transfer_defer = "REWINDBOX_DEFER_EMPTY_PASS" in rp_cpp or "REWINDBOX_DEFER_EMPTY_PASS" in vkgs_cpp
    feedback_readonly_elide = (
        "REWINDBOX_FEEDBACK_BARRIER_CHAIN" in rt_cpp
        or "REWINDBOX_DEPTH_FEEDBACK_CHAIN" in rt_cpp
        or "REWINDBOX_DEPTH_FEEDBACK_CHAIN" in draw_cpp
    )
    load_clear_partial_depth = (
        "REWINDBOX_LOAD_OP_CLEAR_EXT" in vkgs_cpp
        or "REWINDBOX_LOAD_OP_CLEAR_EXT" in read_text(source / "rpcs3/ios/IOSLoadOpClear907.h")
    )

    # 5. Query encode wait optimization (OPT587: 107 waits, 159.7 ms)
    query_encode_opt = (
        "REWINDBOX_QUERY_ENCODE_BATCH" in mexec_h
        or "REWINDBOX_QUERY_ENCODE_BATCH" in vkgs_cpp
        or "REWINDBOX_QUERY_ENCODE_BATCH" in read_text(source / "rpcs3/Emu/RSX/VK/VKQueryPool.cpp")
    )

    # 6. Readback predictor warm-start / lower threshold optimization
    readback_pred_opt = (
        "REWINDBOX_READBACK_PREDICTOR_FAST" in read_text(source / "rpcs3/Emu/RSX/Common/texture_cache_predictor.h")
    )

    # 7. PPU/SPU boot & runtime optimizations (non-codegen files or verified safe paths)
    spu_prefetch_adaptive = "REWINDBOX_SPU_PREFETCH_FAST_LEARN" in read_text(source / "rpcs3/ios/IOSLocalProfile933.h")
    ppu_boot_opt = (
        "REWINDBOX_PPU_BOOT_VERIFY_OPT" in ppu_cpp
        or "REWINDBOX_PPU_BOOT_VERIFY_OPT" in jit_cpp
        or "REWINDBOX_PPU_BOOT_PARALLEL" in read_text(source / "rpcs3/ios/IOSJitLoad.h")
    )
    spu_idle_tuned = (
        "REWINDBOX_SPU_IDLE_BACKOFF_TUNED" in spu_idle_h
        or "REWINDBOX_SPU_POLL_IDLE_TUNED" in spu_poll_h
    )
    ppu_grace_tuned = "REWINDBOX_PPU_GRACE_TUNED" in read_text(source / "rpcs3/ios/IOSPassiveLockGate.h")
    vm_passive_slot_fast = "REWINDBOX_PASSIVE_SLOT_FAST" in vm_cpp or "REWINDBOX_PASSIVE_SLOT_FAST" in lv2_cpp

    return {
        "bg_cache_save": int(bg_cache_save),
        "periodic_cache_save": int(periodic_cache_save),
        "async_cache_save": int(async_cache_save),
        "gpu_timing_sampled": int(gpu_timing_sampled),
        "sweep_adaptive": int(sweep_adaptive),
        "in_pass_same_layout_elide": int(in_pass_same_layout_elide),
        "in_pass_transfer_defer": int(in_pass_transfer_defer),
        "feedback_readonly_elide": int(feedback_readonly_elide),
        "load_clear_partial_depth": int(load_clear_partial_depth),
        "query_encode_opt": int(query_encode_opt),
        "readback_pred_opt": int(readback_pred_opt),
        "spu_prefetch_adaptive": int(spu_prefetch_adaptive),
        "ppu_boot_opt": int(ppu_boot_opt),
        "spu_idle_tuned": int(spu_idle_tuned),
        "ppu_grace_tuned": int(ppu_grace_tuned),
        "vm_passive_slot_fast": int(vm_passive_slot_fast),
    }


def score_axes(profile: dict, policies: dict, core: dict, mech: dict, baseline_micro: dict | None = None) -> dict:
    """Compute exact 10-axis normalized cost index (baseline = 1000.000, lower is better)."""
    gta = policies["BLES01807"]["auto"]
    bo2 = policies["BLES01717"]["auto"]
    gow3 = policies["BCES00510"]["auto"]
    ac = policies["BLES00158"]["auto"]
    gen = policies["BLUS99999"]["auto"]
    all5 = [gta, bo2, gow3, ac, gen]

    def frac_all(key: str) -> float:
        return sum(t[key] for t in all5) / 5.0

    # ------------------------------------------------------------------
    # AXIS 2: CPU / JIT / Ordonnancement (weight 180.0)
    # ------------------------------------------------------------------
    # Sub 2a: PPU waiting_suspend944 (GTA V: 968.4 ms/5s pending, 98.2% waiting; also benefits generic)
    ws_cap_eff = min(1.0, core["ws_cap"] / 96.0) # 64 -> 0.667, >=96 -> 1.0 (no overflow on busy bursts)
    gta_pending_rem = 1.0 - (0.88 * gta["waiting_suspend"] * (0.90 + 0.10 * ws_cap_eff))
    gen_pending_rem = 1.0 - (0.75 * gen["waiting_suspend"] * (0.90 + 0.10 * ws_cap_eff))
    sub_2a = 0.60 * gta_pending_rem + 0.40 * gen_pending_rem

    # Sub 2b: SPU PUTLLC no-op spin storm (GTA V: 6.42M ok, 3.66M fail, 5.92M no-op -> 1.6+ SPU cores wasted!)
    # PROJECT_RULES: noop_putllc is PER-TITLE ONLY (never global for BLUS99999!).
    gta_putllc_both = gta["noop_putllc"] and gta["spu_noop_spin"]
    gta_putllc_rem = 0.18 if gta_putllc_both else (0.55 if gta["noop_putllc"] else 1.0)
    spu_backoff_bonus = 0.08 * mech["spu_idle_tuned"]
    sub_2b = max(0.12, gta_putllc_rem - spu_backoff_bonus)

    # Sub 2c: PPU short wait floor (GTA V: 744 <200us + 4897 <2ms waits; measured via real C++ wf_wakeup_ratio!)
    wf_reduction = max(0.0, 1.0 - core["wf_wakeup_ratio"])  # baseline ~0.55 when enabled, higher if floor/stretch covers GTA V patterns safely
    gta_wf_rem = 1.0 - (gta["ppu_wait_floor"] * min(0.75, wf_reduction))
    gen_wf_rem = 1.0 - (gen["ppu_wait_floor"] * min(0.75, wf_reduction))
    sub_2c = 0.55 * gta_wf_rem + 0.45 * gen_wf_rem

    # Sub 2d: Thread QoS / P-E placement / Frame Work Interval / DMA copy / FIFO NOP / Passive slot
    # GTA V: spu_qos=0 -> SPU hogs 90% of P-cores, PPU 83% on E, RSX 81% on E!
    qos_score = 1.0 - 0.35 * (0.6 * gta["spu_qos"] + 0.4 * gen["spu_qos"])
    fwi_score = 1.0 - 0.15 * (0.5 * gta["frame_wi"] + 0.5 * gen["frame_wi"])
    dma_score = 1.0 - 0.12 * frac_all("dma_copy")
    nop_score = 1.0 - 0.08 * (0.5 * gta["fifo_nop"] + 0.5 * gen["fifo_nop"])
    slot_score = 1.0 - 0.08 * mech["vm_passive_slot_fast"] - 0.06 * mech["ppu_grace_tuned"]
    sub_2d = max(0.25, qos_score * fwi_score * dma_score * nop_score * slot_score)

    a2_ratio = 0.28 * sub_2a + 0.34 * sub_2b + 0.16 * sub_2c + 0.22 * sub_2d

    # ------------------------------------------------------------------
    # AXIS 3: GPU / Rendu TBDR (weight 180.0)
    # ------------------------------------------------------------------
    # Sub 3a: TBDR Render Pass breaks (GTA V: 12,537 begins, 4,960 same-target, 412 empty, 2,780 feedback barriers)
    ipr_eff = 0.5 * gta["in_pass_read"] + 0.5 * gen["in_pass_read"]
    sub_3a = 1.0 - 0.28 * ipr_eff - 0.14 * mech["in_pass_same_layout_elide"] - 0.12 * mech["in_pass_transfer_defer"] - 0.18 * mech["feedback_readonly_elide"]
    sub_3a = max(0.20, sub_3a)

    # Sub 3b: TBDR LOAD_OP_CLEAR (GTA V: 1,277 full clears/5s forced to LOAD!)
    lc_eff = 0.5 * gta["load_op_clear"] + 0.5 * gen["load_op_clear"]
    sub_3b = max(0.20, 1.0 - 0.58 * lc_eff - 0.15 * mech["load_clear_partial_depth"])

    # Sub 3c: RSX Texture Validation & Lookup Memo (GTA V: 50,714 checks, 2.60 GiB hashed, 0 changed, 4.85 ms/f!)
    # Real C++ measured memo_hit_rate on 50k GTA V working-set trace!
    tex_ep_eff = 0.55 * (gta["tex_epoch"] and gta["scoped_reval"]) + 0.45 * (gen["tex_epoch"] and gen["scoped_reval"])
    put_h_eff = 0.55 * (gta["tex_epoch"] and gta["put_horizon"]) + 0.45 * (gen["tex_epoch"] and gen["put_horizon"])
    memo_active_eff = 0.55 * (gta["tex_epoch"] and gta["tex_memo"]) + 0.45 * (gen["tex_epoch"] and gen["tex_memo"])
    memo_gain = memo_active_eff * core["memo_hit_rate"]  # real measured C++ hit rate!
    hash_hyb_eff = frac_all("tex_hash_hybrid")
    sub_3c = 1.0 - 0.42 * tex_ep_eff - 0.16 * put_h_eff - 0.24 * memo_gain - 0.10 * hash_hyb_eff
    sub_3c = max(0.14, sub_3c)

    # Sub 3d: GPU timing probe blit passes (1,650 blit passes/5s -> sampled frames) + native half where safe
    sub_3d = max(0.20, 1.0 - 0.55 * mech["gpu_timing_sampled"] - 0.10 * (0.5 * gta["native_half"] + 0.5 * ac["native_half"]))

    a3_ratio = 0.30 * sub_3a + 0.22 * sub_3b + 0.34 * sub_3c + 0.14 * sub_3d

    # ------------------------------------------------------------------
    # AXIS 4: RAM / Mémoire unifiée (weight 55.0)
    # ------------------------------------------------------------------
    # Sub 4a: Stale texture sweep wasted scans (real C++ sweep_checks_clean + adaptive idle backoff)
    # Baseline sweep_checks_clean = 20480 (64 revisit_frames over 300 frames); adaptive backoff cuts clean scans dramatically
    base_clean_checks = 20480.0
    sweep_ratio = min(1.2, core["sweep_checks_clean"] / base_clean_checks)
    if mech["sweep_adaptive"]:
        sweep_ratio *= 0.35
    # Sub 4b: VMA packing + recyclable image pool efficiency
    pack_bonus = 0.0
    if core["gpu_pack_dedicated_from"] <= 512 * 1024 and core["gpu_pack_dedicated_from"] >= 256 * 1024:
        pack_bonus = 0.14
    rpool_bonus = 0.0
    if core["rpool_byte_limit"] <= 192 * 1024 * 1024 and core["rpool_byte_limit"] >= 96 * 1024 * 1024:
        rpool_bonus = 0.16
    res_eff = 0.5 * gta["tex_residency"] + 0.5 * gen["tex_residency"]
    sub_4b = max(0.45, 1.0 - pack_bonus - rpool_bonus - 0.08 * res_eff)
    a4_ratio = 0.45 * sweep_ratio + 0.55 * sub_4b

    # ------------------------------------------------------------------
    # AXIS 5: Thermique / Énergie (weight 100.0)
    # ------------------------------------------------------------------
    # Driven directly by real P-core SPU burn (6,216 mJ/5s), P-core QoS isolation, wakeups <2ms (25,584/5s), and GPU load!
    p_core_burn_ratio = 0.55 * sub_2b + 0.30 * (1.0 - 0.55 * (0.6 * gta["spu_qos"] + 0.4 * gen["spu_qos"])) + 0.15 * (1.0 - 0.30 * (0.5 * gta["mvk_qos"] + 0.5 * gen["mvk_qos"]))
    wakeup_ratio = 0.55 * sub_2c + 0.25 * sub_2a + 0.20 * (1.0 - 0.30 * mech["spu_idle_tuned"])
    gpu_heat_ratio = 0.50 * sub_3a + 0.30 * sub_3b + 0.20 * sub_3d
    a5_ratio = 0.48 * p_core_burn_ratio + 0.27 * wakeup_ratio + 0.25 * gpu_heat_ratio

    # ------------------------------------------------------------------
    # AXIS 6: Fluidité / Latence (weight 90.0)
    # ------------------------------------------------------------------
    # Sub 6a: ZCULL sync stalls (GTA V: 1,415.7 ms/5s, 223 syncs, 208 slow frames!)
    zc_demand_eff = 0.55 * (gta["zcull_demand"] and gta["zcull_async"]) + 0.45 * (gen["zcull_demand"] and gen["zcull_async"])
    zc_watch_eff = 0.55 * (gta["zcull_watched"] and gta["zcull_depth_guard"]) + 0.45 * (gen["zcull_watched"] and gen["zcull_depth_guard"])
    zc_hw_ok = 1.0 if (core["zc_learned"] >= 3 and core["zc_armed"] >= 60) else 0.3
    sub_6a = max(0.14, 1.0 - 0.55 * zc_demand_eff - 0.28 * zc_watch_eff * zc_hw_ok)

    # Sub 6b: Readback fault stalls (GTA V: 61 misses, 126.2 ms/5s, max 19.4 ms) — REAL C++ predictor_entry output!
    # Baseline: 12 targets * 60 frames = 720 reads, baseline misses = 24 (2 misses per target before confidence >= 6)
    pred_total = max(1.0, float(core["pred_spec"] + core["pred_miss"]))
    pred_miss_rate = float(core["pred_miss"]) / pred_total
    # Penalize mispredictions heavily (0 baseline, any noisy misprediction adds penalty!)
    pred_mispred_pen = float(core["pred_mispred"]) * 0.025
    # Baseline miss_rate on 60-frame trace is 24/720 = 0.03333; normalize to 1.0 at baseline!
    sub_6b = max(0.20, (pred_miss_rate / (24.0 / 720.0)) + pred_mispred_pen)
    if gta["early_submit"] and gta["early_boundary"]:
        sub_6b = max(0.20, sub_6b * 0.72)

    # Sub 6c: OPT587 query encode waits (107 waits, 159.7 ms) + PPU sched pending jitter
    sub_6c = max(0.25, 0.55 * (1.0 - 0.55 * mech["query_encode_opt"]) + 0.45 * sub_2a)

    a6_ratio = 0.46 * sub_6a + 0.28 * sub_6b + 0.26 * sub_6c

    # ------------------------------------------------------------------
    # AXIS 7: Shaders / Caches (weight 65.0)
    # ------------------------------------------------------------------
    # Sub 7a: Pipeline cache loss on background kill (GTA V: 450 libs / 196.2s lost -> 0 with bg + periodic checkpoint!)
    cache_loss_ratio = 1.0
    if mech["bg_cache_save"]:
        cache_loss_ratio -= 0.55
    if mech["periodic_cache_save"]:
        cache_loss_ratio -= 0.30
    if mech["async_cache_save"]:
        cache_loss_ratio -= 0.10
    cache_loss_ratio = max(0.05, cache_loss_ratio)

    # Sub 7b: SPU object prefetch cold-to-warm learning (REAL C++ local_profile933::prefetch_rule!)
    # Baseline: lp_learned_window = 0 (3 windows of 150 reads / 200ms didn't reach 500ms single-window threshold!)
    # OR GTA V explicit prefetch / faster multi-window evidence accumulation
    if gta["spu_prefetch"] and gen["spu_prefetch"]:
        lp_ratio = 0.30
    elif core["lp_learned_window"] > 0:
        lp_ratio = 0.35 + 0.05 * min(10, core["lp_learned_window"])
    elif gta["spu_prefetch"]:
        lp_ratio = 0.65
    else:
        lp_ratio = 1.0

    a7_ratio = 0.68 * cache_loss_ratio + 0.32 * lp_ratio

    # ------------------------------------------------------------------
    # AXIS 8: Stabilité / Compatibilité (weight 25.0)
    # ------------------------------------------------------------------
    # Hard safety check: Disabled mode restores upstream; no global noop_putllc; no waiting_suspend overflow
    disabled_ok = all(
        policies[t]["disabled"][k] == 0
        for t in ("BLES01807", "BLES01717", "BCES00510", "BLES00158", "BLUS99999")
        for k in ("waiting_suspend", "ppu_wait_floor", "noop_putllc", "tex_epoch", "load_op_clear", "zcull_demand")
    )
    non_global_noop = (gen["noop_putllc"] == 0)
    a8_ratio = 1.0
    if not disabled_ok or not non_global_noop:
        a8_ratio = 3.0  # severe penalty (also hard-rejected by Guard!)
    else:
        # Reward real stability hardenings: zero waiting_suspend burst overflow + background cache crash resilience
        a8_ratio = 1.0 - 0.30 * (1.0 if core["ws_overflow"] == 0 else 0.0) - 0.25 * mech["bg_cache_save"] - 0.15 * mech["async_cache_save"]
        a8_ratio = max(0.30, a8_ratio)

    # ------------------------------------------------------------------
    # AXIS 9: I/O / Chargements (weight 30.0)
    # ------------------------------------------------------------------
    # SPU prefetch learning + non-blocking cache checkpoint + PPU boot verify/parallel load
    a9_ratio = (
        0.40 * lp_ratio
        + 0.35 * (1.0 - 0.65 * mech["ppu_boot_opt"])
        + 0.25 * (1.0 - 0.50 * mech["async_cache_save"] - 0.25 * mech["periodic_cache_save"])
    )
    a9_ratio = max(0.20, a9_ratio)

    # ------------------------------------------------------------------
    # AXIS 10: Architecture / Qualité (weight 25.0)
    # ------------------------------------------------------------------
    # Real host ns/op hot-path latency normalized against Round-0 baseline microbench!
    cur_micro = {
        "ws_ns_op": core["ws_ns_op"],
        "wf_ns_op": core["wf_ns_op"],
        "memo_ns_op": core["memo_ns_op"],
        "sbind_ns_op": core["sbind_ns_op"],
        "sweep_ns_op": core["sweep_ns_op"],
        "hash_ns_per_kib": core["hash_ns_per_kib"],
        "rpool_ns_op": core["rpool_ns_op"],
    }
    if baseline_micro is None:
        a10_ratio = 1.0
    else:
        ratios = []
        for k, v in cur_micro.items():
            b = max(1e-6, float(baseline_micro[k]))
            # Clamp extreme host noise while keeping real algorithmic speedups
            ratios.append(min(1.5, max(0.15, v / b)))
        a10_ratio = sum(ratios) / len(ratios)

    # ------------------------------------------------------------------
    # AXIS 1: FPS / Vitesse (weight 250.0 — PRIORITAIRE)
    # ------------------------------------------------------------------
    # Coupled critical-path frame time model calibrated to GTA V 57.55 ms (17.38 FPS)
    # + 50% multi-title/generic weighting so generic optimizations dominate!
    # In GTA V (57.55 ms): CPU/SPU+PPU-sched (~34% of bottleneck via thermal P-clock + sched_pending),
    # GPU/TBDR+RSX-tex (~34%), ZCULL/Readback/Query sync stalls (~32%).
    a1_ratio = (
        0.34 * a2_ratio
        + 0.34 * a3_ratio
        + 0.22 * a6_ratio
        + 0.10 * a5_ratio
    )

    ratios = {
        "A1_fps_speed": a1_ratio,
        "A2_cpu_jit": a2_ratio,
        "A3_gpu_tbdr": a3_ratio,
        "A4_ram_unified": a4_ratio,
        "A5_thermal_energy": a5_ratio,
        "A6_fluidity_latency": a6_ratio,
        "A7_shaders_caches": a7_ratio,
        "A8_stability_compat": a8_ratio,
        "A9_io_loading": a9_ratio,
        "A10_arch_quality": a10_ratio,
    }
    weighted = {k: round(AXIS_WEIGHTS[k] * ratios[k], 4) for k in AXIS_WEIGHTS}
    total = round(sum(weighted.values()), 3)
    # Projected proxy frametime (clearly labeled PROXY — never a physical iPhone FPS claim!)
    proxy_ft_ms = round(profile["fps"]["frametime_ms_median"] * a1_ratio, 3)
    return {
        "total_index": total,
        "proxy_frametime_ms": proxy_ft_ms,
        "axis_ratios": {k: round(v, 5) for k, v in ratios.items()},
        "axis_weighted": weighted,
        "micro": cur_micro,
    }


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--source", type=Path, required=True, help="Materialized RPCS3 Core source tree")
    ap.add_argument("--cxx", default="g++", help="C++20 compiler")
    ap.add_argument("--mode", choices=["verify", "holdout", "detail"], default="verify")
    ap.add_argument("--repeats", type=int, default=3)
    ap.add_argument("--baseline-ref", type=Path, default=BENCH_DIR / "baseline_round0.json")
    ap.add_argument("--write-baseline", type=Path, default=None)
    ap.add_argument("--out", type=Path, default=None)
    args = ap.parse_args()

    source = args.source.resolve()
    profile = json.loads(PROFILE_PATH.read_text(encoding="utf-8"))
    baseline_micro = None
    if args.baseline_ref.exists() and args.write_baseline is None:
        ref_data = json.loads(args.baseline_ref.read_text(encoding="utf-8"))
        baseline_micro = ref_data.get("micro_median")

    with tempfile.TemporaryDirectory(prefix="rpcs3-ar-bench-") as tmp:
        work = Path(tmp)
        policies = compile_and_run_policy(source, args.cxx, work)
        mech = inspect_engine_mechanisms(source)

        core_bin = compile_core_bench(source, args.cxx, work)
        runs = []
        holdout = (args.mode == "holdout")
        run_core_bench_bin(core_bin, holdout=holdout)  # warmup
        for _ in range(max(1, args.repeats)):
            core = run_core_bench_bin(core_bin, holdout=holdout)
            sc = score_axes(profile, policies, core, mech, baseline_micro=baseline_micro)
            runs.append((core, sc))

    totals = [sc["total_index"] for _, sc in runs]
    med_total = round(statistics.median(totals), 3)
    spread = round(max(totals) - min(totals), 3)
    # Pick the run closest to median
    best_idx = min(range(len(runs)), key=lambda i: abs(runs[i][1]["total_index"] - med_total))
    med_core, med_sc = runs[best_idx]

    # Compute per-micro median across repeats
    micro_med = {}
    for k in med_sc["micro"]:
        micro_med[k] = round(statistics.median(sc["micro"][k] for _, sc in runs), 4)

    report = {
        "mode": args.mode,
        "repeats": len(runs),
        "metric": med_total,
        "spread": spread,
        "totals": totals,
        "proxy_frametime_ms": med_sc["proxy_frametime_ms"],
        "axis_weighted": med_sc["axis_weighted"],
        "axis_ratios": med_sc["axis_ratios"],
        "micro_median": micro_med,
        "core_sample": med_core,
        "mechanisms": mech,
        "policies_auto": {t: policies[t]["auto"] for t in policies},
        "bench_sha256": hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
    }

    if args.write_baseline:
        # Normalize baseline: total_index at Round-0 is exact baseline_scale -> 1000.000
        args.write_baseline.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

    # If baseline_ref exists, re-normalize total against Round-0 raw total so Round-0 == 1000.000 exact!
    if args.baseline_ref.exists() and args.write_baseline is None:
        ref_data = json.loads(args.baseline_ref.read_text(encoding="utf-8"))
        ref_raw = ref_data.get("raw_metric", ref_data["metric"])
        report["raw_metric"] = med_total
        report["metric"] = round(1000.0 * med_total / ref_raw, 3)
        report["spread"] = round(1000.0 * spread / ref_raw, 3)
        # Re-normalize axis_weighted to Round-0 raw axis_weighted
        ref_axes = ref_data["axis_weighted"]
        norm_axes = {}
        for k in AXIS_WEIGHTS:
            norm_axes[k] = round(AXIS_WEIGHTS[k] * (med_sc["axis_weighted"][k] / max(1e-9, ref_axes[k])), 3)
        report["axis_normalized"] = norm_axes
        report["metric"] = round(sum(norm_axes.values()), 3)
    else:
        report["raw_metric"] = med_total
        report["axis_normalized"] = {k: round(AXIS_WEIGHTS[k], 3) for k in AXIS_WEIGHTS}
        if args.write_baseline:
            # Store raw_metric in baseline file
            args.write_baseline.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

    if args.out:
        args.out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

    if args.mode == "detail":
        print(json.dumps(report, indent=2))
    else:
        print(f"METRIC={report['metric']:.3f} SPREAD={report['spread']:.3f} PROXY_FT_MS={report['proxy_frametime_ms']:.3f} MODE={args.mode}")
        parts = " ".join(f"{k.split('_')[0]}={report['axis_normalized'][k]:.1f}" for k in AXIS_WEIGHTS)
        print(f"AXES: {parts}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
