// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#pragma once

#include <algorithm>
#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <mutex>
#include <string>
#include <utility>
#include <vector>

#include "common/common_types.h"
#include "common/vector_math.h"
#include "video_core/rasterizer_cache/pixel_format.h"

#ifdef __OBJC__
#import <Availability.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#if defined(__IPHONE_26_0) && (__IPHONE_OS_VERSION_MAX_ALLOWED >= __IPHONE_26_0)
#define RB_HAS_METAL4_SDK 1
#else
#define RB_HAS_METAL4_SDK 0
#endif
#else
#define RB_HAS_METAL4_SDK 0
#endif

namespace Metal {

// Metal buffer binding indices shared across vertex/fragment shaders and encoders.
// Vertex uniform buffers occupy slots 0..1; vertex attribute buffers start at slot 4
// so all 13 PICA vertex bindings sit safely in [4..16], well below Metal's 30-slot limit.
constexpr u32 VERTEX_BUFFER_BASE_SLOT = 4;

constexpr u32 BUFFER_SLOT_VS_PICA = 0; // VSPicaUniformData
constexpr u32 BUFFER_SLOT_VS_DATA = 1; // MetalVSUniformData
constexpr u32 BUFFER_SLOT_FS_DATA = 2; // FSUniformData
constexpr u32 BUFFER_SLOT_LUT_LF = 3;  // Lighting + Fog half2 LUT buffer
constexpr u32 BUFFER_SLOT_LUT_RG = 4;  // ProcTex noise/map float2 LUT buffer
constexpr u32 BUFFER_SLOT_LUT_RGBA = 5; // ProcTex color/diff float4 LUT buffer

// Texture binding slots in fragment shaders
constexpr u32 TEXTURE_SLOT_TEX0 = 0;
constexpr u32 TEXTURE_SLOT_TEX1 = 1;
constexpr u32 TEXTURE_SLOT_TEX2 = 2;
constexpr u32 TEXTURE_SLOT_TEX_CUBE = 3;
constexpr u32 TEXTURE_SLOT_SHADOW_2D = 4;
constexpr u32 TEXTURE_SLOT_SHADOW_CUBE = 5;
constexpr u32 TEXTURE_SLOT_NORMAL = 6;

// Extended Metal VS uniform block: layout-identical (48 bytes) to patched
// Pica::Shader::Generator::VSUniformData. Applies custom Z-buffer depth maps in VS
// (depth_map == 1) so standard Z-buffer draws never write [[depth(any)]] in FS,
// preserving Apple Silicon hardware Early-Z and TBDR Hidden Surface Removal.
struct alignas(16) MetalVSUniformData {
    u32 enable_clip1{0};
    u32 flip_viewport{0};
    f32 depth_scale{-1.0f};
    f32 depth_offset{0.0f};
    alignas(16) Common::Vec4f clip_coef{0.0f, 0.0f, 0.0f, 0.0f};
    u32 depth_map{0};
    u32 pad0{0};
    u32 pad1{0};
    u32 pad2{0};
};
static_assert(sizeof(MetalVSUniformData) == 48, "MetalVSUniformData must match MSL struct");

// Compact native FP16 fragment uniform block for Apple Silicon (832 B vs 1360 B FP32).
// Color and direction fields pack directly as half4; positions, distances, depths, biases,
// and ProcTex parameters stay FP32. Layout MUST match MSL struct FSUniformData exactly.
struct alignas(8) MetalHalf4 {
    __fp16 x{};
    __fp16 y{};
    __fp16 z{};
    __fp16 w{};
};
static_assert(sizeof(MetalHalf4) == 8 && alignof(MetalHalf4) == 8);

struct alignas(8) MetalFloat2 {
    f32 x{0.0f};
    f32 y{0.0f};
};
static_assert(sizeof(MetalFloat2) == 8 && alignof(MetalFloat2) == 8);

struct alignas(16) MetalFloat4 {
    f32 x{0.0f};
    f32 y{0.0f};
    f32 z{0.0f};
    f32 w{0.0f};
};
static_assert(sizeof(MetalFloat4) == 16 && alignof(MetalFloat4) == 16);

struct alignas(16) MetalInt4 {
    s32 x{0};
    s32 y{0};
    s32 z{0};
    s32 w{0};
};
static_assert(sizeof(MetalInt4) == 16 && alignof(MetalInt4) == 16);

struct alignas(16) MetalLightSrc {
    MetalHalf4 specular_0{};
    MetalHalf4 specular_1{};
    MetalHalf4 diffuse{};
    MetalHalf4 ambient{};
    MetalHalf4 spot_direction{};
    f32 dist_atten_bias{0.0f};
    f32 dist_atten_scale{0.0f};
    MetalFloat4 position{};
};
static_assert(sizeof(MetalLightSrc) == 64);

struct alignas(16) MetalFSUniformData {
    s32 framebuffer_scale{1};
    s32 alphatest_ref{0};
    f32 depth_scale{-1.0f};
    f32 depth_offset{0.0f};
    f32 shadow_bias_constant{0.0f};
    f32 shadow_bias_linear{0.0f};
    s32 scissor_x1{0};
    s32 scissor_y1{0};
    s32 scissor_x2{0};
    s32 scissor_y2{0};
    s32 fog_lut_offset{0};
    s32 proctex_noise_lut_offset{0};
    s32 proctex_color_map_offset{0};
    s32 proctex_alpha_map_offset{0};
    s32 proctex_lut_offset{0};
    s32 proctex_diff_lut_offset{0};
    f32 proctex_bias{0.0f};
    s32 shadow_texture_bias{0};
    f32 tev_combiner_buffer_color_a_f{0.0f};
    f32 _pad0{0.0f};
    MetalInt4 lighting_lut_offset[6]{};
    MetalFloat2 proctex_noise_f{};
    MetalFloat2 proctex_noise_a{};
    MetalFloat2 proctex_noise_p{};
    MetalHalf4 fog_color{};
    MetalHalf4 lighting_global_ambient{};
    MetalHalf4 tev_combiner_buffer_color{};
    MetalHalf4 blend_color{};
    MetalHalf4 const_color[6]{};
    MetalHalf4 tex_border_color[3]{};
    MetalFloat4 tex_lod_bias{};
    MetalLightSrc light_src[8]{};
};
static_assert(sizeof(MetalFSUniformData) == 832);
static_assert(offsetof(MetalFSUniformData, lighting_lut_offset) == 80);
static_assert(offsetof(MetalFSUniformData, fog_color) == 200);
static_assert(offsetof(MetalFSUniformData, tex_lod_bias) == 304);
static_assert(offsetof(MetalFSUniformData, light_src) == 320);

constexpr u32 kMaxFusedFbfLinks = 4u;

struct alignas(8) MetalFusedFbfLinkUniforms {
    MetalHalf4 const_color[6]{};
    MetalHalf4 tev_combiner_buffer_color{};
    MetalHalf4 primary_color{};
};
static_assert(sizeof(MetalFusedFbfLinkUniforms) == 64);

struct alignas(16) MetalFusedFbfPostUniforms {
    MetalFusedFbfLinkUniforms links[kMaxFusedFbfLinks]{};
};
static_assert(sizeof(MetalFusedFbfPostUniforms) == 256);

struct FormatTraits {
    bool transfer_support{false};
    bool blit_support{false};
    bool attachment_support{false};
    bool storage_support{false};
    bool needs_conversion{false};
    u32 native_bpp{4};
#ifdef __OBJC__
    MTLPixelFormat native{MTLPixelFormatInvalid};
#else
    std::uintptr_t native{0};
#endif
};

// Per-origin synchronous GPU wait categories surfaced compactly in `[rb-metal-diag]`.
enum class WaitReason : u32 {
    D24S8Fast = 0,
    D24S8QFull,
    DlSyncOther,
    SlotReuse,
    StreamBuf,
    PresentRing,
    LimitInFlight,
    PresentSlot4,
    CmdSlot4,
    Other,
    Count,
};

// Per-instance StreamBuffer categories surfaced compactly in `[rb-metal-diag]`.
enum class StreamBufId : u32 {
    Vertex = 0,
    Index,
    Uniform,
    LutLF,
    LutRG,
    LutRGBA,
    Upload,
    Download,
    Count,
};

// Per-caller texture allocation categories surfaced compactly in `[rb-metal-diag]` to attribute
// Metal 4 residency commits (`fl_res`) and RAM churn to the exact allocator site.
enum class TexAllocSite : u32 {
    Rotate = 0,
    EnsureScaled,
    BaseInit,
    EnsureBase,
    CopyView,
    ScaleUp,
    ShaderStorage,
    Materialize,
    Other,
    Count,
};

// Lightweight per-draw / per-pass PICA200 feature counters surfaced compactly in `[rb-metal-diag]`.
enum class PicaDiagStat : u32 {
    RtRgb8 = 0,
    Rt16b,
    MinMaxHw,
    MinMaxFb,
    LogicOp,
    ShadowWr,
    Shadow2D,
    ShadowCube,
    TexCube,
    ProcTex,
    Fog,
    Gas,
    TevPrevRgbToA,
    TwoSidedLit,
    FbCopy,
    PartialMask,
    WBuf,
    DepthMap,
    ReintD24ToRgba,
    ReintRgbaToD24,
    ReintP16,
    Count,
};

namespace PicaFsDiagBit {
constexpr u16 ProcTex = 1u << 0;
constexpr u16 Fog = 1u << 1;
constexpr u16 Gas = 1u << 2;
constexpr u16 WBuf = 1u << 3;
constexpr u16 TevPrevRgbToA = 1u << 4;
constexpr u16 TwoSidedLit = 1u << 5;
} // namespace PicaFsDiagBit

// Runtime diagnostics counters exposed directly to LiveDebug & the iOS HUD
// (strictly native GPU/CPU metrics, zero fabricated/interpolated FPS).
struct LiveMetrics {
    static constexpr std::size_t kWaitReasonCount = static_cast<std::size_t>(WaitReason::Count);
    static constexpr std::size_t kStreamBufCount = static_cast<std::size_t>(StreamBufId::Count);
    static constexpr std::size_t kTexAllocSiteCount = static_cast<std::size_t>(TexAllocSite::Count);
    static constexpr std::size_t kPicaDiagCount = static_cast<std::size_t>(PicaDiagStat::Count);

    std::atomic<u64> guest_frames{0};
    std::atomic<u64> presented_frames{0};
    std::atomic<u64> duplicate_frames{0};
    std::atomic<u64> render_passes{0};
    std::atomic<u64> draw_calls{0};
    std::atomic<u64> sync_waits{0};
    std::atomic<u64> sync_wait_ns{0};
    std::array<std::atomic<u64>, kWaitReasonCount> sync_wait_reasons{};
    std::array<std::atomic<u64>, kWaitReasonCount> sync_wait_reason_ns{};
    std::array<std::atomic<u64>, kStreamBufCount> stream_buf_waits{};
    std::array<std::atomic<u64>, kStreamBufCount> stream_buf_wait_ns{};
    std::array<std::atomic<u64>, kStreamBufCount> stream_buf_wraps{};
    std::array<std::atomic<u64>, kStreamBufCount> stream_buf_bytes{};
    std::array<std::atomic<u64>, kStreamBufCount> stream_buf_self_flushes{};
    std::atomic<u64> flush_end_enc_ns{0};
    std::atomic<u64> flush_on_end_ns{0};
    std::atomic<u64> flush_cb_end_ns{0};
    std::atomic<u64> flush_residency_ns{0};
    std::atomic<u64> flush_q_commit_ns{0};
    std::atomic<u64> flush_residency_commits{0};
    std::atomic<u64> residency_adds{0};
    std::atomic<u64> residency_removes{0};
    std::array<std::atomic<u64>, kTexAllocSiteCount> tex_alloc_count{};
    std::array<std::atomic<u64>, kTexAllocSiteCount> tex_alloc_bytes{};
    std::atomic<u64> win_max_alloc_bytes{0};
    std::atomic<u32> win_max_alloc_w{0};
    std::atomic<u32> win_max_alloc_h{0};
    std::atomic<u32> win_max_alloc_site{static_cast<u32>(TexAllocSite::Other)};
    std::array<std::atomic<u64>, kPicaDiagCount> pica_diag{};
    std::atomic<u32> pica_rt_fmt_mask{0};
    std::atomic<u32> pica_tex_fmt_mask{0};
    std::atomic<u32> pica_logic_op_mask{0};

    void RecordPicaStat(PicaDiagStat stat) noexcept {
        const auto idx = static_cast<std::size_t>(stat);
        if (idx < kPicaDiagCount) {
            pica_diag[idx].fetch_add(1, std::memory_order_relaxed);
        }
    }

    static void RecordPicaBit(std::atomic<u32>& mask, u32 bit) noexcept {
        if ((mask.load(std::memory_order_relaxed) & bit) == 0u) {
            mask.fetch_or(bit, std::memory_order_relaxed);
        }
    }

    void RecordTexAlloc(TexAllocSite site, u64 bytes, u32 w, u32 h) noexcept {
        const auto idx = static_cast<std::size_t>(site);
        if (idx < kTexAllocSiteCount) {
            tex_alloc_count[idx].fetch_add(1, std::memory_order_relaxed);
            tex_alloc_bytes[idx].fetch_add(bytes, std::memory_order_relaxed);
        }
        if (bytes == 0) {
            return;
        }
        u64 cur_max = win_max_alloc_bytes.load(std::memory_order_relaxed);
        while (bytes > cur_max) {
            if (win_max_alloc_bytes.compare_exchange_weak(cur_max, bytes,
                                                          std::memory_order_relaxed)) {
                win_max_alloc_w.store(w, std::memory_order_relaxed);
                win_max_alloc_h.store(h, std::memory_order_relaxed);
                win_max_alloc_site.store(static_cast<u32>(site), std::memory_order_relaxed);
                break;
            }
        }
    }

    void RecordSyncWait(WaitReason reason, u64 elapsed_ns) noexcept {
        sync_waits.fetch_add(1, std::memory_order_relaxed);
        sync_wait_ns.fetch_add(elapsed_ns, std::memory_order_relaxed);
        const auto idx = static_cast<std::size_t>(reason);
        if (idx < kWaitReasonCount) {
            sync_wait_reasons[idx].fetch_add(1, std::memory_order_relaxed);
            sync_wait_reason_ns[idx].fetch_add(elapsed_ns, std::memory_order_relaxed);
        }
    }
    std::atomic<u64> gpu_time_ns{0};
    std::atomic<u64> gpu_3ds_time_ns{0};
    std::atomic<u64> gpu_present_time_ns{0};
    std::atomic<u64> gpu_present_samples{0};
    std::atomic<u64> async_nd_ns{0};
    std::atomic<u64> async_nd_count{0};
    std::atomic<u64> gpu_cmdbuf_count{0};
    std::atomic<u64> pso_cache_hits{0};
    std::atomic<u64> pso_async_compiles{0};
    std::atomic<u64> pso_sync_compiles{0};
    std::atomic<u64> pso_fallback_draws{0};
    std::atomic<u64> binary_archive_hits{0};
    std::atomic<u64> memory_warning_trims{0};
    std::atomic<bool> memoryless_depth_active{false};
    std::atomic<bool> metal4_active{false};
    std::atomic<u32> last_ram_mb_x10{0};
    std::atomic<u32> last_avail_ram_mb{0};
    std::atomic<int> last_thermal_state{0};
    std::atomic<u64> interpolated_frames{0};
    std::atomic<bool> metalfx_spatial_active{false};
    std::atomic<bool> fi_active{false};

    /// Records a command buffer [GPUStartTime, GPUEndTime] interval without double-counting
    /// overlapping command buffers executing concurrently on the GPU timeline.
    /// When `is_3ds_commit` is true, also records into the dedicated 3DS-only timeline so
    /// `gpu_3ds` vs `gpu_fi_net = max(0, gpu_total - gpu_3ds)` is never distorted by queue overlap.
    void RecordGpuInterval(double start_s, double end_s, bool is_3ds_commit = false) {
        gpu_cmdbuf_count.fetch_add(1, std::memory_order_relaxed);
        if (end_s <= start_s || start_s <= 0.0) {
            return;
        }
        u64 newly_covered_ns = 0;
        u64 newly_covered_3ds_ns = 0;
        {
            std::scoped_lock lock{gpu_span_mutex};
            newly_covered_ns = RecordSpanLocked(gpu_spans, start_s, end_s);
            if (is_3ds_commit) {
                newly_covered_3ds_ns = RecordSpanLocked(gpu_3ds_spans, start_s, end_s);
            }
        }
        if (newly_covered_ns > 0) {
            gpu_time_ns.fetch_add(newly_covered_ns, std::memory_order_relaxed);
        }
        if (newly_covered_3ds_ns > 0) {
            gpu_3ds_time_ns.fetch_add(newly_covered_3ds_ns, std::memory_order_relaxed);
        }
    }

private:
    static u64 RecordSpanLocked(std::vector<std::pair<double, double>>& spans, double start_s,
                                double end_s) {
        const double cutoff = start_s - 2.0;
        std::erase_if(spans, [cutoff](const auto& span) { return span.second < cutoff; });
        double uncovered = 0.0;
        double cur = start_s;
        for (const auto& span : spans) {
            if (span.second <= cur) continue;
            if (span.first >= end_s) break;
            if (span.first > cur) {
                uncovered += (span.first - cur);
            }
            cur = std::max(cur, span.second);
            if (cur >= end_s) break;
        }
        if (cur < end_s) {
            uncovered += (end_s - cur);
        }
        auto it = std::lower_bound(
            spans.begin(), spans.end(), std::make_pair(start_s, end_s),
            [](const auto& a, const auto& b) { return a.first < b.first; });
        spans.insert(it, {start_s, end_s});
        std::vector<std::pair<double, double>> merged;
        merged.reserve(spans.size());
        for (const auto& s : spans) {
            if (merged.empty() || merged.back().second < s.first) {
                merged.push_back(s);
            } else {
                merged.back().second = std::max(merged.back().second, s.second);
            }
        }
        spans.swap(merged);
        if (spans.size() > 64) {
            spans.erase(spans.begin(),
                        spans.begin() + static_cast<std::ptrdiff_t>(spans.size() - 64));
        }
        return static_cast<u64>(uncovered * 1.0e9);
    }

    std::mutex gpu_span_mutex;
    std::vector<std::pair<double, double>> gpu_spans;
    std::vector<std::pair<double, double>> gpu_3ds_spans;
};

/// Records a concise async-signal-safe breadcrumb appended to `[rb-metal-crash]` logs.
void SetCrashBreadcrumb(const char* text) noexcept;

} // namespace Metal
