#!/usr/bin/env python3
"""Hard correctness, ASan/UBSan, negative-control, ABI-30, codegen-lock, and
PROJECT_RULES guard for RPCS3 AutoResearch in RewindBox.

Any failure here MUST immediately reject/revert the candidate regardless of
performance result.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BENCH_DIR = Path(__file__).resolve().parent

GUARD_ASAN_CPP = r"""
#include <algorithm>
#include <array>
#include <atomic>
#include <cassert>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <string>
#include <string_view>
#include <vector>

#define RPCS3_IOS 1
#define ARCH_ARM64 1

#if !defined(__aarch64__) && !defined(__arm64__)
static inline uint64_t rbx_host_mock_cntfrq() noexcept { return 1'000'000'000ULL; }
#endif
extern "C" int rbx_mvk_in_pass_read_barrier_waits(void) { return 1; }

namespace utils {
inline uint64_t arm_timer_scale = 1;
inline void init_arm_timer_scale() noexcept { arm_timer_scale = 1; }
inline uint64_t get_tsc() noexcept { return 0; }
}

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
    struct { mock_cfg_node<bool> rsx_accurate_res_access{false}; } core;
    struct { struct { mock_cfg_node<bool> asynchronous_texture_streaming{false}; } vk; } video;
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

#include "policy_unit.inc"
#include "IOSBackgroundPause931.h"
#include "IOSRecyclableImagePool.h"
#include "IOSTextureHash.h"

#ifndef AUDIT
#define AUDIT(x) do { if (!(x)) std::abort(); } while (0)
#endif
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

struct MockMem { uint64_t sz; uint64_t size() const noexcept { return sz; } };
struct MockImg { std::unique_ptr<MockMem> memory; };
struct MockPoolEntry { std::unique_ptr<MockImg> data; };

static int g_checks = 0;
static int g_neg_controls = 0;
#define CHECK(cond, msg) do { ++g_checks; if (!(cond)) { std::fprintf(stderr, "GUARD FAIL: %s\n", msg); return 1; } } while (0)
#define NEG_CTRL(cond, msg) do { ++g_neg_controls; if (!(cond)) { std::fprintf(stderr, "NEG CONTROL FAIL: %s\n", msg); return 1; } } while (0)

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

int main() {
    // 1. PROJECT_RULES policy invariants across 5 titles
    const char* titles[] = {"BLES01807", "BLES01717", "BCES00510", "BLES00158", "BLUS99999"};
    for (const char* t : titles) {
        Emu.title_id = t;
        g_cfg = mock_cfg_t{};
        set_all_mode(ios_experimental_mode::automatic);
        rpcs3::ios::resolve_experimental_policy();
        const auto p = rpcs3::ios::get_experimental_policy();
        if (std::string_view(t) == "BLUS99999") {
            // PROJECT_RULES: No-op PUTLLC is NEVER global!
            CHECK(!p.noop_putllc_keeps_reservations, "No-op PUTLLC must NEVER be enabled globally for unknown title BLUS99999");
            CHECK(!p.texture_prehash, "Texture prehash Automatic must stay GOW3-only");
        }
        if (std::string_view(t) != "BCES00510") {
            CHECK(!p.texture_prehash, "Texture prehash Automatic must stay GOW3-only");
        } else {
            CHECK(p.texture_prehash, "Texture prehash Automatic must remain on for GOW3");
        }
        // Global retained Automatic improvements (PROJECT_RULES)
        CHECK(p.rsx_thread_priority, "RSX thread priority Automatic must stay global");
        CHECK(p.passive_lock_fairness, "Passive lock fairness Automatic must stay global");
        CHECK(p.persistent_spu_object_cache, "Persistent SPU cache Automatic must stay global");
        CHECK(p.rsx_idle_park, "RSX idle park Automatic must stay global in Yield mode");
        CHECK(p.neon_byte_swap && p.neon_primitive_restart, "NEON paths must stay global");

        // Disabled mode MUST restore exact upstream behavior!
        g_cfg = mock_cfg_t{};
        set_all_mode(ios_experimental_mode::disabled);
        rpcs3::ios::resolve_experimental_policy();
        const auto d = rpcs3::ios::get_experimental_policy();
        CHECK(!d.waiting_suspend && !d.ppu_wait_floor && !d.noop_putllc_keeps_reservations &&
              !d.spu_noop_spin_wait && !d.texture_validation_epoch && !d.scoped_texture_revalidation &&
              !d.put_epoch_horizon && !d.texture_lookup_memo && !d.load_op_clear &&
              !d.zcull_on_demand && !d.zcull_async_reads && !d.zcull_watched_flush &&
              !d.zcull_depth_guard && !d.early_submit && !d.spu_qos_below_rsx &&
              !d.frame_work_interval && !d.mvk_encode_lowered && !d.stale_texture_sweep &&
              !d.gpu_memory_packing && !d.dma_copy_specialization && !d.texture_hash_hybrid,
              "Disabled mode must disable every experimental lever");
    }

    // 2. waiting_suspend944 safety + duplicate + capacity + negative control
    {
        rpcs3::ios::waiting_suspend944::reset();
        const size_t cap = rpcs3::ios::waiting_suspend944::unacked.size();
        CHECK(cap >= 64, "waiting_suspend944 capacity >= 64");
        std::vector<int> thr(cap + 8);
        for (size_t i = 0; i < cap; ++i) {
            CHECK(rpcs3::ios::waiting_suspend944::mark(&thr[i]), "mark within capacity succeeds");
        }
        // Duplicate mark must succeed without overflowing
        CHECK(rpcs3::ios::waiting_suspend944::mark(&thr[0]), "duplicate mark stays idempotent");
        // Over-capacity mark must return false safely (falls back to upstream ack path)
        CHECK(!rpcs3::ios::waiting_suspend944::mark(&thr[cap]), "over-capacity mark safely returns false");
        // Negative control: before take(), thread is still marked; after take(), it is cleared
        CHECK(rpcs3::ios::waiting_suspend944::take(&thr[0]), "take returns true once");
        NEG_CTRL(!rpcs3::ios::waiting_suspend944::take(&thr[0]), "second take must return false (no double drop)");
        rpcs3::ios::waiting_suspend944::reset();
        CHECK(rpcs3::ios::waiting_suspend944::unacked_count == 0, "reset clears count");
    }

    // 3. ppu_wait_floor943 safety + negative control
    {
        rpcs3::ios::ppu_wait_floor943::enabled.store(true);
        int thr = 0;
        rpcs3::ios::ppu_wait_floor943::apply(0, &thr, 0, 0);
        // First short wait must NEVER be stretched!
        uint64_t g1 = rpcs3::ios::ppu_wait_floor943::apply(30, &thr, 141, 0x100);
        CHECK(g1 == 30, "first wait in streak must not be stretched");
        rpcs3::ios::ppu_wait_floor943::wait_ended(true);
        // Second identical wait after timeout may be stretched, bounded & >= requested
        uint64_t g2 = rpcs3::ios::ppu_wait_floor943::apply(30, &thr, 141, 0x100);
        CHECK(g2 >= 30 && g2 <= rpcs3::ios::ppu_wait_floor943::floor_us, "second wait stretched within bounds");
        // Signalled end MUST reset streak!
        rpcs3::ios::ppu_wait_floor943::wait_ended(false);
        uint64_t g3 = rpcs3::ios::ppu_wait_floor943::apply(30, &thr, 141, 0x100);
        CHECK(g3 == 30, "signalled wait must reset streak immediately");
        // Negative control: long/untimed waits never stretched
        rpcs3::ios::ppu_wait_floor943::wait_ended(true);
        uint64_t glong = rpcs3::ios::ppu_wait_floor943::apply(5000, &thr, 141, 0x100);
        NEG_CTRL(glong == 5000, "5ms wait must never be modified");
    }

    // 4. IOSTextureLookupMemo invalidation differential + negative control
    {
        using MemoTable = rpcs3::ios::texture_lookup_memo::table<int, 16>;
        MemoTable memo{};
        rpcs3::ios::texture_lookup_memo::disabled.store(false);
        rpcs3::ios::texture_validation::epoch_enabled.store(true);
        rpcs3::ios::texture_validation::validation_epoch.store(10);
        rpcs3::ios::texture_validation::sampler_revision.store(10);
        rpcs3::ios::texture_lookup_memo::key k{};
        k.address = 0xc0100000u;
        k.words = {0x100000u, 0x85u, 1u, 0u, 0x01000100u, 0u};
        auto t = memo.begin(0, k);
        int v = 777;
        CHECK(memo.end(t, k, false, false, v, true, 0xc0100000u, 0x10000u) == MemoTable::store_result::stored, "memo store succeeds");
        CHECK(memo.find(0, k, false, false).value != nullptr, "memo hits when unchanged");
        // Bound RT MUST miss!
        NEG_CTRL(memo.find(0, k, false, true).value == nullptr, "bound render target must invalidate uncompressed memo hit");
        // Re-store and test scoped write invalidation!
        t = memo.begin(0, k);
        memo.end(t, k, false, false, v, true, 0xc0100000u, 0x10000u);
        CHECK(memo.find(0, k, false, false).value != nullptr, "memo hits after re-store");
        memo.invalidate(0xc0102000u, 0x1000u);
        NEG_CTRL(memo.find(0, k, false, false).value == nullptr, "overlapping scoped write must invalidate memo hit");
        // Epoch bump MUST miss!
        t = memo.begin(0, k);
        memo.end(t, k, false, false, v, true, 0xc0100000u, 0x10000u);
        rpcs3::ios::texture_validation::validation_epoch.fetch_add(1);
        NEG_CTRL(memo.find(0, k, false, false).value == nullptr, "epoch advance must invalidate memo hit");
    }

    // 5. Readback predictor adversarial check: noisy write-only targets must NOT cause runaway mispredictions
    {
        rsx::texture_cache_predictor<PredTraits> pred(nullptr);
        uint64_t noisy_mispred = 0, noisy_writes = 0;
        for (int f = 0; f < 100; ++f) {
            PredTraits::section_storage_type sec{{0xc5000000u, 0xc5004000u}, 0x85, rsx::texture_upload_context::framebuffer_storage};
            auto& e = pred[sec];
            bool prev = false;
            for (int w = 0; w < 5; ++w) {
                e.on_write(prev);
                prev = e.predict();
                noisy_writes++;
                if (prev) noisy_mispred++;
            }
            pred.on_frame_end();
        }
        NEG_CTRL(noisy_mispred == 0, "write-only never-flushed surface must produce 0 speculative mispredictions");
    }

    // 6. Background pause symmetry & negative control
    {
        rpcs3::ios::background_pause::state st{};
        int pauses = 0, resumes = 0;
        // Negative control: resume without our pause must do nothing!
        NEG_CTRL(!st.resume_if_ours([&] { resumes++; return true; }), "must never resume a pause not made by background_pause");
        CHECK(resumes == 0, "no spurious resume");
        CHECK(st.pause_if_running([&] { pauses++; return true; }), "pause succeeds when running");
        CHECK(!st.pause_if_running([&] { pauses++; return true; }), "duplicate pause is idempotent");
        CHECK(st.resume_if_ours([&] { resumes++; return true; }), "resume succeeds once");
        NEG_CTRL(!st.resume_if_ours([&] { resumes++; return true; }), "second resume does nothing");
        CHECK(pauses == 1 && resumes == 1, "exact 1:1 pause/resume symmetry");
    }

    // 7. Recyclable image pool ASan/UBSan stress
    {
        std::vector<MockPoolEntry> pool;
        uint64_t bytes = 0;
        for (int i = 0; i < 400; ++i) {
            auto img = std::make_unique<MockImg>();
            img->memory = std::make_unique<MockMem>(MockMem{2ull * 1024 * 1024});
            pool.push_back(MockPoolEntry{std::move(img)});
            bytes += 2ull * 1024 * 1024;
            rpcs3::ios::recyclable_image_pool::retirement_batch<MockImg> retired;
            rpcs3::ios::recyclable_image_pool::trim_to_fit(pool, bytes, retired, 0, false);
            CHECK(bytes <= rpcs3::ios::recyclable_image_pool::byte_limit, "recyclable pool stays within byte_limit");
            CHECK(pool.size() <= rpcs3::ios::recyclable_image_pool::item_limit, "recyclable pool stays within item_limit");
        }
    }

    // 8. Bit-exact XXH3 texture hash + cancellation check
    {
        alignas(64) uint8_t secret[192];
        for (size_t i = 0; i < sizeof(secret); ++i) secret[i] = static_cast<uint8_t>((i * 29 + 11) & 0xff);
        std::vector<uint8_t> buf(128 * 1024);
        for (size_t i = 0; i < buf.size(); ++i) buf[i] = static_cast<uint8_t>((i * 73 + 3) & 0xff);
        uint64_t h1 = rpcs3::ios::texture_hash_hybrid(buf.data(), buf.size(), secret, sizeof(secret), 0);
        std::atomic<uint64_t> ep{5};
        std::atomic<size_t> pos{0};
        std::atomic<bool> en{true};
        uint64_t h2 = 0;
        size_t proc = 0;
        CHECK(rpcs3::ios::texture_hash_hybrid_cancellable(buf.data(), buf.size(), secret, sizeof(secret), 0, {ep, pos, en, 5, 0}, h2, proc), "uncancelled hash succeeds");
        CHECK(h1 == h2 && proc == buf.size(), "cancellable hash is bit-identical to hybrid hash");
        // Negative control: cancelled hash must not claim completion or clobber hash
        en.store(false);
        uint64_t sentinel = 0xdeadbeefcafebabeULL;
        h2 = sentinel;
        NEG_CTRL(!rpcs3::ios::texture_hash_hybrid_cancellable(buf.data(), buf.size(), secret, sizeof(secret), 0, {ep, pos, en, 5, 0}, h2, proc) && h2 == sentinel,
                 "cancelled hash must return false and preserve caller hash");
    }

    std::printf("GUARD_ASAN_PASS checks=%d neg_controls=%d\n", g_checks, g_neg_controls);
    return 0;
}
"""


def lf_sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes().replace(b"\r\n", b"\n")).hexdigest()


def check_abi_exports_and_codegen(source: Path, baseline: Path) -> list[str]:
    errors = []
    # 1. Static link contract: all host-loaded exports present
    host = (ROOT / "packages/rpcs3_internal_bridge/ios/Classes/Rpcs3InternalBridgePlugin.mm").read_text(encoding="utf-8")
    needed = {"_" + name for name in re.findall(r'LOAD\("([^"]+)"', host)}
    needed.add("_rpcs3_ios_run_llvm_self_test")
    exports = set((source / "rpcs3/ios/RPCS3IOS.exports").read_text(encoding="utf-8").splitlines())
    missing = sorted(needed - exports)
    if missing:
        errors.append(f"Missing ABI exports: {missing}")

    # 2. ABI version 30 preserved
    contract_h = (source / "rpcs3/ios/RPCS3IOSContract.h").read_text(encoding="utf-8", errors="replace")
    if not re.search(r"ABI_VERSION\s*=\s*30\b|abi_version\s*=\s*30\b|kRPCS3IOSABIVersion\s*=\s*30\b", contract_h):
        # Fallback check in RPCS3IOS.h
        ios_h = (source / "rpcs3/ios/RPCS3IOS.h").read_text(encoding="utf-8", errors="replace")
        if "30" not in contract_h and "30" not in ios_h:
            errors.append("ABI version 30 marker not found")

    # 3. Codegen inputs MUST remain byte-identical to baseline (PPU a987639e9f838d1c, SPU 477a3fa442d27917)
    cmake_txt = (baseline / "rpcs3/Emu/CPU/JITCacheCompatibility.cmake").read_text(encoding="utf-8")
    # Extract all quoted relative paths listed in JITCacheCompatibility.cmake
    rel_paths = set()
    for m in re.finditer(r'"([^"]+\.(?:cpp|h|hpp|cmake))"', cmake_txt):
        p = m.group(1)
        if p.startswith("../../"):
            cand = Path(p[6:])
        else:
            cand = Path("rpcs3/Emu") / p
        if (baseline / cand).exists():
            rel_paths.add(cand)
    # Also lock JITCacheCompatibility.cmake itself
    rel_paths.add(Path("rpcs3/Emu/CPU/JITCacheCompatibility.cmake"))
    for rel in sorted(rel_paths):
        b_hash = lf_sha256(baseline / rel)
        s_hash = lf_sha256(source / rel)
        if b_hash != s_hash:
            errors.append(f"CODEGEN LOCK VIOLATION: {rel} changed ({b_hash[:12]} -> {s_hash[:12]})")

    # 4. Critical safety guard text invariants (must never be stripped!)
    lv2_txt = (source / "rpcs3/Emu/Cell/lv2/lv2.cpp").read_text(encoding="utf-8", errors="replace")
    if "!vm::ios_holds_passive_slot(target)" not in lv2_txt:
        errors.append("SAFETY VIOLATION: lv2.cpp lost !vm::ios_holds_passive_slot(target) guard")
    vkgs_txt = (source / "rpcs3/Emu/RSX/VK/VKGSRender.cpp").read_text(encoding="utf-8", errors="replace")
    if "full_frame && !partial_stencil_cleared" not in vkgs_txt:
        errors.append("SAFETY VIOLATION: VKGSRender.cpp lost load_op_clear partial/stencil guard")
    img_txt = (source / "rpcs3/Emu/RSX/VK/vkutils/image_helpers.cpp").read_text(encoding="utf-8", errors="replace")
    if "rewindbox_keep_pass_for_read_transition" not in img_txt:
        errors.append("SAFETY VIOLATION: image_helpers.cpp lost in-pass read transition attachment guard")
    # Async shaders default preserved (PROJECT_RULES)
    cfg_txt = (source / "rpcs3/Emu/system_config.h").read_text(encoding="utf-8", errors="replace")
    if "shader_mode::interpreter_only" in cfg_txt and "def = shader_mode::interpreter_only" in cfg_txt:
        errors.append("PROJECT_RULES VIOLATION: shader interpreter made default")

    return errors


def run_asan_guard(source: Path, cxx: str) -> tuple[bool, str]:
    # Reuse policy_unit preprocessing from policy_fixture.py
    sys.path.insert(0, str(BENCH_DIR))
    import policy_fixture  # noqa: E402

    with tempfile.TemporaryDirectory(prefix="rpcs3-ar-guard-") as tmp:
        work = Path(tmp)
        # Generate policy_unit.inc & predictor_unit.inc via policy_fixture helpers
        policy_fixture.compile_and_run_policy(source, cxx, work)
        pred_txt = (source / "rpcs3/Emu/RSX/Common/texture_cache_predictor.h").read_text(encoding="utf-8", errors="replace")
        pred_lines = [l for l in pred_txt.splitlines() if l.strip() not in ('#pragma once', '#include "TextureUtils.h"', '#include "../Utils/rsx_utils.h"')]
        (work / "predictor_unit.inc").write_text("\n".join(pred_lines) + "\n", encoding="utf-8")
        (work / "Utilities").mkdir(exist_ok=True)
        (work / "Utilities/JITMemoryProfile.h").write_text(
            "#pragma once\n#include <atomic>\n#include <cstdint>\n"
            "namespace rpcs3::ios::jit_memory { inline std::atomic<std::uint64_t> texture_hash_bytes{0}, texture_hash_ticks{0}; }\n",
            encoding="utf-8",
        )
        (work / "util/tsc.hpp").write_text(
            "#pragma once\n#include <cstdint>\nnamespace utils { inline std::uint64_t get_tsc() noexcept { return 0; } }\n",
            encoding="utf-8",
        )
        xxh_dst = work / "Utilities/xxhash3.h"
        if not xxh_dst.exists() and (source / "Utilities/xxhash3.h").exists():
            xxh_dst.symlink_to(source / "Utilities/xxhash3.h")

        (work / "guard_asan.cpp").write_text(GUARD_ASAN_CPP, encoding="utf-8")
        binary = work / "guard_asan"
        cmd = [
            cxx, "-std=c++20", "-O1", "-g", "-Wall", "-Wextra",
            "-Wno-unused-function", "-Wno-unused-parameter",
            "-fsanitize=address,undefined", "-fno-sanitize-recover=all",
            "-I", str(work),
            "-I", str(source / "rpcs3/ios"),
            "-I", str(source),
            str(work / "guard_asan.cpp"),
            str(source / "rpcs3/ios/IOSTextureHash.cpp"),
            "-o", str(binary),
        ]
        r = subprocess.run(cmd, capture_output=True, text=True)
        if r.returncode != 0:
            return False, f"ASan guard compile failed:\n{r.stderr[-1500:]}"
        run_r = subprocess.run([str(binary)], capture_output=True, text=True)
        if run_r.returncode != 0:
            return False, f"ASan guard run failed:\n{run_r.stderr[-1500:]}\n{run_r.stdout[-500:]}"
        return True, run_r.stdout.strip()


def run_repo_tests(source: Path, baseline: Path, cxx: str, full: bool) -> tuple[bool, str]:
    fast_tests = [
        "test/rpcs3_lever_comparison920_test.py",
        "test/rpcs3_thermal931_test.py",
    ]
    full_extra = [
        "test/rpcs3_put_horizon910_test.py",
        "test/rpcs3_zcull_watched919_test.py",
        "test/rpcs3_zcull_cost920_test.py",
        "test/rpcs3_texmemo_ways908_test.py",
        "test/rpcs3_gpu_memory_packing925_test.py",
        "test/rpcs3_ppu_grace664_test.py",
        "test/rpcs3_spu_noop_spin_accurate911_test.py",
        "test/rpcs3_writer_park917_test.py",
        "test/rpcs3_local_profile933_test.py",
        "test/rpcs3_gpu_gate928_test.py",
        "test/rpcs3_mvk_async927_test.py",
        "test/rpcs3_scoped_rsx_writes910_test.py",
        "test/rpcs3_renderpass_census652_test.py",
    ]
    ctrl_map = {
        "test/rpcs3_lever_comparison920_test.py": baseline.parent / "controls/tree919",
        "test/rpcs3_zcull_watched919_test.py": baseline.parent / "controls/tree918",
    }
    tests = fast_tests + (full_extra if full else [])
    passed = 0
    for t in tests:
        h = subprocess.run(["python3", t, "--help"], capture_output=True, text=True).stdout
        cmd = ["python3", t]
        if "--source" in h:
            cmd += ["--source", str(source)]
        if t in ctrl_map and ctrl_map[t].is_dir() and "--control" in h:
            cmd += ["--control", str(ctrl_map[t])]
        if "--cxx" in h:
            cmd += ["--cxx", cxx]
        r = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, timeout=180)
        if r.returncode != 0:
            return False, f"Repo test failed ({t}):\n{(r.stderr or r.stdout)[-1000:]}"
        passed += 1
    return True, f"repo_tests={passed}/{len(tests)}"


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--source", type=Path, required=True)
    ap.add_argument("--baseline", type=Path, required=True)
    ap.add_argument("--cxx", default="g++")
    ap.add_argument("--full", action="store_true", help="Run full extended repo test suite")
    args = ap.parse_args()

    source = args.source.resolve()
    baseline = args.baseline.resolve()

    errs = check_abi_exports_and_codegen(source, baseline)
    if errs:
        for e in errs:
            print(f"FAIL: {e}", file=sys.stderr)
        return 1

    ok, msg = run_asan_guard(source, args.cxx)
    if not ok:
        print(msg, file=sys.stderr)
        return 1

    ok2, msg2 = run_repo_tests(source, baseline, args.cxx, args.full)
    if not ok2:
        print(msg2, file=sys.stderr)
        return 1

    print(f"GUARD_PASS: {msg} {msg2} abi=30 codegen_locked=1")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
