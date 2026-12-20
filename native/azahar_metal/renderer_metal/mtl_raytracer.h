// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// Experimental Metal 4 Hardware Ray Tracing (Opt-In, Zero Cost When Off).
// Captures view-space 3D opaque triangles purely on GPU, builds a triple-buffered
// BLAS each frame (MTL4ComputeCommandEncoder on Metal 4, MTLAccelerationStructureCommandEncoder
// fallback on Metal 3), traces half-res RTAO / Soft Shadows / Reflections, runs a
// 2-pass bilateral A-Trous denoiser, and softly composites onto the Top Screen.

#pragma once

#include <array>
#include <atomic>

#include "common/common_types.h"
#include "video_core/renderer_metal/mtl_common.h"

namespace Pica {
struct RegsInternal;
}

namespace Metal {

class Instance;
class Scheduler;

struct RtPassAttachments {
#ifdef __OBJC__
    id<MTLTexture> gbuf_pos{nil};
    id<MTLTexture> gbuf_norm{nil};
#else
    void* gbuf_pos{nullptr};
    void* gbuf_norm{nullptr};
#endif
    bool clear_gbuf{false};
};

struct RtLightSnapshot {
    std::array<f32, 4> light0_dir{0.0f, 0.0f, 1.0f, 0.0f};
    std::array<f32, 4> light1_dir{0.0f, 0.0f, 1.0f, 0.0f};
    std::array<f32, 4> light0_color{1.0f, 1.0f, 1.0f, 0.0f};
    std::array<f32, 4> light1_color{1.0f, 1.0f, 1.0f, 0.0f};
    u32 light_count{0};
    f32 ambient_ratio{0.5f};
};

class RayTracer {
public:
    static constexpr u32 kRingSlots = 3;
    static constexpr u32 kMaxVertices = 131072u;
    static constexpr u32 kMaxIndices = 196608u;
    static constexpr u32 kMaxTriangles = 65536u;
    static constexpr u32 kMaxBatches = 1024u;

    RayTracer(const Instance& instance, Scheduler& scheduler);
    ~RayTracer();

    RayTracer(const RayTracer&) = delete;
    RayTracer& operator=(const RayTracer&) = delete;

    /// Thread-safe: stores desired RT mode (0=Off, 1=RTAO+Shadows, 2=Full, 3=Debug).
    /// Actual GPU allocation/release runs strictly on the emulation thread via SyncMode().
    void SetMode(u32 mode) noexcept;

    /// Synchronizes live RT state with desired mode (allocates lazily, releases on Off).
    void SyncMode();

    /// Effective mode on the emulation thread (always 0 if device lacks hardware RT).
    u32 ActiveMode() const noexcept { return active_mode; }
    bool IsActive() const noexcept { return active_mode > 0 && resources_ready; }
    bool HasPendingFrame() const noexcept { return pending_work; }

    /// Ensures RT mode is synced and compute/arg-table pipelines are built before MRT capture.
    bool PreparePipelines();

    /// Releases all GPU buffers, textures, BLAS, and pipelines immediately (after Finish()).
    void ReleaseResources();

#ifdef __OBJC__
    /// Ensures G-Buffer/ring resources match Top Screen dimensions and prepares a capture slot.
    RtPassAttachments BeginTopScreenPass(id<MTLTexture> color_tex, u32 width, u32 height,
                                         bool clear_targets);

    /// Records a 3D opaque draw batch into the active frame slot and returns VS capture constants.
    /// `cpu_indices` is optional (only when `is_indexed == true`, copied from CPU staging u16).
    MetalRtVertexCapture RecordDrawBatch(u32 vertex_count, u32 index_count, bool is_strip,
                                         bool is_indexed, const u16* cpu_indices,
                                         __strong id<MTLBuffer>& out_vtx_pool);

    /// Updates dominant active lights (view-space) from PICA lighting registers & FS uniforms.
    void RecordLightInfo(const Pica::RegsInternal& regs, const void* fs_uniform_data_ptr);

    /// Returns true if `tex` is the Top Screen color target with pending RT work.
    bool MatchesPendingTarget(id<MTLTexture> tex) const noexcept {
        return pending_work && pending_color_tex != nil && pending_color_tex == tex;
    }

    id<MTLTexture> PendingTarget() const noexcept { return pending_color_tex; }

    /// Assembles triangles, builds BLAS, traces rays, denoises, and composites onto target.
    void ExecuteAndComposite(id<MTLTexture> target_color_tex);
#endif

private:
    bool EnsurePipelines();
    bool EnsureSharedTextures(u32 width, u32 height, bool need_refl);
    bool EnsureRingSlots();
    void PublishMetrics(u32 tris, u32 draws, u32 build_us, u32 trace_us, u32 thermal_level);
    void ComputeRamBytes();
    void LogFailureOnce(const char* stage, const char* err);

    struct DrawBatchRecord {
        u32 vtx_base;
        u32 idx_base;
        u32 tri_base;
        u32 tri_count;
        u32 topology;
        u32 is_indexed;
        u32 vtx_count;
        u32 pad0;
    };

    const Instance& instance;
    Scheduler& scheduler;

    std::atomic<u32> desired_mode{0};
    u32 active_mode{0};
    bool pipelines_ready{false};
    bool pipelines_failed{false};
    bool resources_ready{false};
    bool logged_active{false};
    bool logged_failure{false};
    bool pending_work{false};
    bool gbuf_cleared_this_frame{false};
    u32 cur_slot_idx{0};
    u32 frame_index{0};
    u32 tex_w{0};
    u32 tex_h{0};
    u32 trace_div{2};
    u32 trace_w{0};
    u32 trace_h{0};
    bool has_refl_tex{false};

    u32 cap_vtx_cursor{0};
    u32 cap_idx_cursor{0};
    u32 cap_tri_cursor{0};
    u32 cap_batch_count{0};
    u32 cap_hits_this_frame{0};
    u64 allocated_bytes{0};
    RtLightSnapshot light_state{};

#ifdef __OBJC__
    struct RingSlot {
        id<MTLBuffer> vtx_pool{nil};
        id<MTLBuffer> idx_buf{nil};
        id<MTLBuffer> batch_buf{nil};
        id<MTLBuffer> tri_buf{nil};
        id<MTLAccelerationStructure> blas{nil};
        id<MTLBuffer> scratch_buf{nil};
        u64 gpu_tick{0};
    };

    std::array<RingSlot, kRingSlots> slots{};
    id<MTLTexture> gbuf_pos{nil};
    id<MTLTexture> gbuf_norm{nil};
    id<MTLTexture> rt_raw_tex{nil};
    id<MTLTexture> rt_tmp_tex{nil};
    id<MTLTexture> rt_refl_tex{nil};
    id<MTLTexture> pending_color_tex{nil};
    id<MTLComputePipelineState> pso_assemble{nil};
    id<MTLComputePipelineState> pso_trace{nil};
    id<MTLComputePipelineState> pso_denoise{nil};
    id<MTLRenderPipelineState> pso_composite_render{nil};
    MTLPixelFormat composite_render_fmt{MTLPixelFormatInvalid};
    id cs_arg_table4{nil};
    id fs_arg_table4{nil};
    bool EnsureCompositeRenderPipeline(MTLPixelFormat color_fmt);
#endif
};

} // namespace Metal
