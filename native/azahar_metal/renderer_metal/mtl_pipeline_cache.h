// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// Native Metal Pipeline Cache with:
//  - Decoupled MTLDepthStencilState cache (dramatically fewer PSOs than Vulkan)
//  - Async background MSL + PSO compilation with zero-stutter fallback from default.metallib
//  - Persistent per-Title-ID MTLBinaryArchive + MSL source disk cache & prewarming

#pragma once

#include <array>
#include <atomic>
#include <condition_variable>
#include <cstring>
#include <deque>
#include <functional>
#include <memory>
#include <mutex>
#include <pthread.h>
#include <shared_mutex>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include <tsl/robin_map.h>

#include "common/common_types.h"
#include "common/hash.h"
#include "common/math_util.h"
#include "video_core/pica/regs_framebuffer.h"
#include "video_core/pica/regs_pipeline.h"
#include "video_core/pica/regs_rasterizer.h"
#include "video_core/rasterizer_cache/pixel_format.h"
#include "video_core/renderer_base.h"
#include "video_core/shader/generator/pica_fs_config.h"
#include "video_core/shader/generator/profile.h"
#include "video_core/shader/generator/shader_gen.h"

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

namespace Pica {
struct RegsInternal;
struct ShaderSetup;
} // namespace Pica

namespace Metal {

class Instance;
class RenderManager;
class Scheduler;

/// POSIX pthread worker pool with explicit 4 MiB stack per worker (Darwin std::thread defaults to
/// 512 KiB, which overflows inside Apple Metal's LLVM/AGX shader/PSO/archive compiler on iOS).
class MetalWorkerPool {
public:
    MetalWorkerPool(std::size_t num_workers, std::string name,
                    std::size_t stack_bytes = 4u * 1024u * 1024u);
    ~MetalWorkerPool();

    MetalWorkerPool(const MetalWorkerPool&) = delete;
    MetalWorkerPool& operator=(const MetalWorkerPool&) = delete;

    void QueueWork(std::function<void()> task);
    void QueueLowPriority(std::function<void()> task);
    void WaitForRequests();
    [[nodiscard]] bool IsIdle() const;

private:
    static void* WorkerEntry(void* arg);
    void WorkerLoop();
    void EnqueueTask(std::deque<std::function<void()>>& target_queue, std::function<void()> task);

    std::string pool_name;
    std::vector<pthread_t> threads;
    mutable std::mutex queue_mutex;
    std::condition_variable work_cv;
    std::condition_variable idle_cv;
    std::deque<std::function<void()>> high_queue;
    std::deque<std::function<void()>> low_queue;
    std::size_t active_tasks{0};
    std::size_t active_low_tasks{0};
    bool stop{false};
};

constexpr u32 MAX_VERTEX_ATTRIBUTES = 16;
constexpr u32 MAX_VERTEX_BINDINGS = 13;

union RasterizationState {
    u8 value{0};
    BitField<0, 2, Pica::PipelineRegs::TriangleTopology> topology;
    BitField<4, 2, Pica::RasterizerRegs::CullMode> cull_mode;
    BitField<6, 1, u8> flip_viewport;
};

union DepthStencilState {
    u32 value{0};
    BitField<0, 1, u32> depth_test_enable;
    BitField<1, 1, u32> depth_write_enable;
    BitField<2, 1, u32> stencil_test_enable;
    BitField<3, 3, Pica::FramebufferRegs::CompareFunc> depth_compare_op;
    BitField<6, 3, Pica::FramebufferRegs::StencilAction> stencil_fail_op;
    BitField<9, 3, Pica::FramebufferRegs::StencilAction> stencil_pass_op;
    BitField<12, 3, Pica::FramebufferRegs::StencilAction> stencil_depth_fail_op;
    BitField<15, 3, Pica::FramebufferRegs::CompareFunc> stencil_compare_op;
};

struct BlendingState {
    u16 blend_enable{0};
    u16 color_write_mask{0xF};
    Pica::FramebufferRegs::LogicOp logic_op{Pica::FramebufferRegs::LogicOp::Copy};
    union {
        u32 value{0};
        BitField<0, 4, Pica::FramebufferRegs::BlendFactor> src_color_blend_factor;
        BitField<4, 4, Pica::FramebufferRegs::BlendFactor> dst_color_blend_factor;
        BitField<8, 3, Pica::FramebufferRegs::BlendEquation> color_blend_eq;
        BitField<11, 4, Pica::FramebufferRegs::BlendFactor> src_alpha_blend_factor;
        BitField<15, 4, Pica::FramebufferRegs::BlendFactor> dst_alpha_blend_factor;
        BitField<19, 3, Pica::FramebufferRegs::BlendEquation> alpha_blend_eq;
        BitField<22, 1, u32> rgb_blend_emulation;
        BitField<23, 1, u32> alpha_blend_emulation;
    };
};

struct AttachmentInfo {
    VideoCore::PixelFormat color{VideoCore::PixelFormat::Invalid};
    VideoCore::PixelFormat depth{VideoCore::PixelFormat::Invalid};
    u8 sample_count{1};
};

union VertexBinding {
    u16 value{0};
    BitField<0, 4, u16> binding;
    BitField<4, 1, u16> fixed;
    BitField<5, 11, u16> byte_count;
};

union VertexAttribute {
    u32 value{0};
    BitField<0, 4, u32> binding;
    BitField<4, 4, u32> location;
    BitField<8, 12, u32> offset;
    BitField<20, 2, Pica::PipelineRegs::VertexAttributeFormat> type;
    BitField<22, 3, u32> size;
};

struct VertexLayout {
    u8 binding_count{0};
    u8 attribute_count{0};
    std::array<VertexBinding, MAX_VERTEX_BINDINGS> bindings{};
    std::array<VertexAttribute, MAX_VERTEX_ATTRIBUTES> attributes{};
};

struct DynamicPipelineInfo {
    Common::Rectangle<s32> viewport{};
    Common::Rectangle<u32> scissor{};
    u32 stencil_compare_mask{0xFF};
    u32 stencil_write_mask{0xFF};
    u32 stencil_reference{0};
    u32 blend_color{0};
    bool depth_clamp{false};
};

struct StaticPipelineInfo {
    BlendingState blending{};
    AttachmentInfo attachments{};
    RasterizationState rasterization{};
    DepthStencilState depth_stencil{};
    VertexLayout vertex_layout{};
    u64 vs_hash{0};
    u64 fs_hash{0};
    bool is_trivial_vs{true};
    bool is_shadow_rendering{false};
};

struct PipelineInfo {
    StaticPipelineInfo state{};
    DynamicPipelineInfo dynamic_info{};

    u32 GetFinalColorWriteMask() const noexcept {
        if (state.blending.blend_enable == 0 &&
            state.blending.logic_op == Pica::FramebufferRegs::LogicOp::NoOp) {
            return 0;
        }
        u32 mask = state.blending.color_write_mask;
        if (state.attachments.color == VideoCore::PixelFormat::RGB565 ||
            state.attachments.color == VideoCore::PixelFormat::RGB8) {
            mask &= 0x7u;
        }
        return mask;
    }

    bool IsDepthWriteEnabled() const noexcept {
        return state.depth_stencil.depth_write_enable != 0;
    }
};

struct CompiledFunctionEntry {
    std::atomic<bool> started{false};
    std::atomic<bool> queued{false};
    std::atomic<bool> ready{false};
    std::atomic<bool> ever_compiled{false};
    std::atomic<bool> failed{false};
    std::atomic<bool> has_source{false};
    std::mutex compile_mutex;
    std::condition_variable compile_cv;
    bool sanitize_mul{true};
    bool writes_depth{false};
    bool uses_fb_fetch{false};
    bool is_shadow{false};
    bool alpha_test_never{false};
    bool depth_only_noop{false};
    bool gas_mode{false};
    bool uses_lighting{false};
    u8 used_tex_mask{0x0Fu};
    std::string msl_source;
#ifdef __OBJC__
    id<MTLFunction> function{nil};
    id<MTLLibrary> library{nil};
#else
    void* function{nullptr};
    void* library{nullptr};
#endif
};

struct CompiledPipelineEntry {
    std::atomic<bool> started{false};
    std::atomic<bool> queued_high{false};
    std::atomic<bool> ready{false};
    std::atomic<bool> failed{false};
    std::mutex build_mutex;
    std::condition_variable build_cv;
#ifdef __OBJC__
    id<MTLRenderPipelineState> pipeline{nil};
#else
    void* pipeline{nullptr};
#endif
};

struct VSColorAlphaMap {
    enum class Mode : u8 { Dynamic, ConstOne, ConstZero, MappedOut };
    Mode mode{Mode::Dynamic};
    u8 out_reg{0};
    u8 out_comp{3};
    u32 main_offset{0};
};

class PipelineCache {
public:
    explicit PipelineCache(const Instance& instance, Scheduler& scheduler,
                           RenderManager& renderpass_cache);
    ~PipelineCache();

    PipelineCache(const PipelineCache&) = delete;
    PipelineCache& operator=(const PipelineCache&) = delete;

    void SetCacheDirectory(std::string dir);
    void SetProgramID(u64 program_id_) { program_id = program_id_; }
    u64 GetProgramID() const noexcept { return program_id; }
    void SetAccurateMul(bool accurate) noexcept { profile.enable_accurate_mul = accurate; }
    void SetAsyncShaders(bool async) noexcept { async_shaders = async; }

    void LoadCache(const std::atomic_bool& stop_loading,
                   const VideoCore::DiskResourceLoadCallback& callback);
    void SaveBinaryArchive();
    void SaveBinaryArchiveAsync();
    void TickFrame();
    void ClearMemoryCaches();
    void TrimTransientMemory();

    Pica::Shader::Generator::ExtraVSConfig CalcExtraConfig(
        const Pica::Shader::Generator::PicaVSConfig& config) const;

    bool UseProgrammableVertexShader(const Pica::RegsInternal& regs, Pica::ShaderSetup& setup,
                                     const VertexLayout& layout);
    void UseTrivialVertexShader();
    void UseFragmentShader(const Pica::RegsInternal& regs, const Pica::Shader::UserConfig& user,
                           u8 fs_overrides = Pica::Shader::FSOverride::None,
                           u8 metal_fs_flags = 0u);
    u8 PeekFSUsedTexMask(const Pica::RegsInternal& regs, u8 fs_overrides) const noexcept;
    void QueryBlendEmulation(const Pica::RegsInternal& regs, bool& rgb_emulation,
                             bool& alpha_emulation) const;

    u64 CurrentVSHash() const noexcept { return current_vs_hash; }
    VSColorAlphaMap CurrentVSColorAlphaMap() const noexcept { return current_vs_color_alpha_map; }
    bool CurrentFSWritesDepth() const noexcept { return current_fs_writes_depth; }
    bool CurrentFSUsesFramebufferFetch() const noexcept { return current_fs_uses_fb_fetch; }
    u8 CurrentFSUsedTexMask() const noexcept { return current_fs_used_tex_mask; }
    bool CurrentFSAlphaTestNever() const noexcept { return current_fs_alpha_test_never; }
    bool CurrentFSUsesLighting() const noexcept { return current_fs_uses_lighting; }
    u16 CurrentFSDiagBits() const noexcept { return current_fs_diag_bits; }

    /// Binds pipeline, depth-stencil, viewport, scissor, cull, and blend state onto active encoder.
    /// Returns true if a valid pipeline (specialized or fallback) was bound.
    bool BindPipeline(const PipelineInfo& info, bool wait_built, bool fallback_tex0_is_2d = true,
                      bool fallback_alpha_test = false);

    /// Asynchronously precompiles a fused fullscreen Tex0FbFetch post-processing chain
    /// (1..4 pure TEV links combined into a single fullscreen triangle draw). Never stalls.
    /// Returns the chain key (0 if invalid).
    u64 PrecompileFusedFbfPost(const Pica::Shader::FSConfig* configs, u32 count,
                               const u64* link_hashes, u32 color_fmt, u32 depth_fmt,
                               u32 stencil_fmt, u32 sample_count);

    /// Returns true iff the fused PSO for `key` finished compiling and succeeded.
    bool IsFusedFbfPostReady(u64 key) const noexcept;

    /// Binds a ready fused PSO, sets cull=None, no-op depth/stencil (if depth attached),
    /// fullscreen viewport, and exact scissor; invalidates cached encoder state afterwards.
    bool BindFusedFbfPostPipeline(u64 key, Common::Rectangle<u32> scissor);

    /// Resets per-render-pass state tracking cache when starting a new encoder.
    void ResetBoundState() noexcept;

private:
    struct ManifestVsRecord {
        u64 hash{0};
        bool sanitize_mul{true};
        std::string msl_source;
    };

    struct ManifestFsRecord {
        u64 hash{0};
        bool writes_depth{false};
        bool uses_fb_fetch{false};
        bool is_shadow{false};
        bool alpha_test_never{false};
        bool depth_only_noop{false};
        bool gas_mode{false};
        bool uses_lighting{false};
        u8 used_tex_mask{0x0Fu};
        std::string msl_source;
    };

    struct ManifestPsoRecord {
        u64 key{0};
        StaticPipelineInfo st{};
        u32 color_fmt{0};
        u32 depth_fmt{0};
        u32 stencil_fmt{0};
        bool in_archive{false};
    };

    u64 HashPipelineKey(const StaticPipelineInfo& st) const noexcept;
    u64 HashDepthStencilKey(const DepthStencilState& ds, u32 read_mask, u32 write_mask) const noexcept;

    std::string GetArchivePath() const;
    std::string GetDeltaArchivePath() const;
    std::string GetShardArchivePath(u32 shard_idx) const;
    std::string GetManifestPath() const;
    void OpenBinaryArchive();
    void PrewarmFromManifest();
    void SaveManifestNow();
    void SaveBinaryArchiveNow();

#ifdef __OBJC__
    void EnsureVertexCompiled(const std::shared_ptr<CompiledFunctionEntry>& entry,
                              bool is_async = false);
    void EnsureFragmentCompiled(const std::shared_ptr<CompiledFunctionEntry>& entry,
                                bool is_async = false);
    id<MTLDepthStencilState> GetOrCreateDepthStencil(const DepthStencilState& ds, u32 read_mask,
                                                     u32 write_mask);
    MTLVertexDescriptor* MakeVertexDescriptor(const VertexLayout& layout,
                                              bool is_trivial_vs = true) const;
    MTLRenderPipelineDescriptor* MakeRenderPipelineDescriptor(const StaticPipelineInfo& st,
                                                              id<MTLFunction> vs_fn,
                                                              id<MTLFunction> fs_fn,
                                                              MTLPixelFormat color_fmt,
                                                              MTLPixelFormat depth_fmt,
                                                              MTLPixelFormat stencil_fmt,
                                                              bool uses_fb_fetch = false) const;
    NSArray<id<MTLBinaryArchive>>* ActiveBinaryArchivesLocked() const;
    bool CanArchivePipeline(const StaticPipelineInfo& st, MTLPixelFormat color_fmt,
                            const CompiledFunctionEntry* fs_ref) const noexcept;
    id<MTLRenderPipelineState> TryLookupBinaryArchive(const StaticPipelineInfo& st,
                                                      id<MTLFunction> vs_fn,
                                                      id<MTLFunction> fs_fn,
                                                      MTLPixelFormat color_fmt,
                                                      MTLPixelFormat depth_fmt,
                                                      MTLPixelFormat stencil_fmt);
    id<MTLRenderPipelineState> BuildRenderPipelineSync(const StaticPipelineInfo& st,
                                                       id<MTLFunction> vs_fn,
                                                       id<MTLFunction> fs_fn,
                                                       MTLPixelFormat color_fmt,
                                                       MTLPixelFormat depth_fmt,
                                                       MTLPixelFormat stencil_fmt,
                                                       bool add_to_archive,
                                                       bool is_async = false,
                                                       bool uses_fb_fetch = false);
    id<MTLRenderPipelineState> BuildFallbackPipeline4(const StaticPipelineInfo& st,
                                                      id<MTLLibrary> vs_lib, NSString* vs_name,
                                                      id<MTLLibrary> def_lib, NSString* fs_name,
                                                      MTLPixelFormat color_fmt, bool blocking);
    enum class FallbackMode : u8 {
        UnlitNotex = 0,
        UnlitTex0,
        LitNotex,
        LitTex0,
        LitTex1,
    };

    id<MTLRenderPipelineState> GetOrCreateFallbackPipeline(const StaticPipelineInfo& st,
                                                           MTLPixelFormat color_fmt,
                                                           MTLPixelFormat depth_fmt,
                                                           MTLPixelFormat stencil_fmt,
                                                           FallbackMode mode, bool alpha_test,
                                                           bool allow_sync_compile);
    id<MTLLibrary> CompileLibrary4(NSString* source, bool safe_math, NSError** error_out,
                                   bool is_async = false, bool preserve_invariance = false);
    id<MTLRenderPipelineState> TryLookupArchive4(const StaticPipelineInfo& st,
                                                 id<MTLLibrary> vs_lib, NSString* vs_name,
                                                 id<MTLLibrary> fs_lib, NSString* fs_name,
                                                 MTLPixelFormat color_fmt, u64 pipeline_key,
                                                 bool uses_fb_fetch);
    id<MTLRenderPipelineState> BuildRenderPipeline4(const StaticPipelineInfo& st,
                                                    id<MTLLibrary> vs_lib, NSString* vs_name,
                                                    id<MTLLibrary> fs_lib, NSString* fs_name,
                                                    MTLPixelFormat color_fmt, bool add_to_archive,
                                                    bool is_async, bool uses_fb_fetch = false,
                                                    u64 pipeline_key = 0);
#endif

    const Instance& instance;
    Scheduler& scheduler;
    RenderManager& renderpass_cache;
    // Declared before `workers` so PSO workers always join before the archive writer stops.
    MetalWorkerPool archive_worker;
    MetalWorkerPool workers;
    Pica::Shader::Profile profile{};

    std::string cache_dir;
    u64 program_id{0};
    bool async_shaders{true};
    std::atomic<bool> stop_prewarm{false};
    std::atomic<bool> archive_dirty{false};
    std::atomic<bool> manifest_dirty{false};
    std::atomic<u64> archive_dirty_count{0};
    std::atomic<bool> archive_save_queued{false};
    std::atomic<bool> compiler4_arenas_dirty{false};
    std::atomic<u64> last_prewarm_render_passes{0};
    std::atomic<u32> high_prio_compile4_waiters{0};
    static constexpr u32 kMaxArchiveShards = 16u;
    u64 last_observed_dirty_count{0};
    u64 last_saved_dirty_count{0};
    u32 frames_since_archive_add{0};
    u32 burst_frames_since_save{0};
    u32 idle_trim_frames{0};
    u32 fallback_builds_this_frame{0};
    std::string active_write_shard_path;
    std::unordered_set<u64> archived_pso_keys;
    std::unordered_set<u64> session_captured_pso_keys4;

    // Strict lock hierarchy: compile4_mutex -> sync_compile4_mutex ->
    // archive_lookup4_mutexes[0..2] -> compile_lib4_mutexes[0..3] -> serializer4_mutex ->
    // archive_mutex; never nested with mutex.
    static constexpr std::size_t kAsyncCompileLib4Slots = 3;
    static constexpr std::size_t kCompileLib4Slots = kAsyncCompileLib4Slots + 1;
    static constexpr std::size_t kTwinCompile4Slots = 3;
    mutable std::mutex mutex;
    mutable std::shared_mutex archive_mutex;
    mutable std::mutex compile4_mutex;
    mutable std::mutex sync_compile4_mutex;
    mutable std::array<std::mutex, kTwinCompile4Slots> archive_lookup4_mutexes;
    std::atomic<u32> twin_compile4_rr{0};
    mutable std::array<std::mutex, kCompileLib4Slots> compile_lib4_mutexes;
    std::atomic<u32> compile_lib4_rr{0};
    mutable std::shared_mutex serializer4_mutex;
    mutable std::mutex manifest_mutex;
    struct FsConfigCacheEntry {
        u64 canonical_hash{0};
        u16 diag_bits{0};
    };

    std::unordered_map<u64, u64> vs_config_to_hash;
    std::unordered_map<u64, FsConfigCacheEntry> fs_config_to_hash;
    tsl::robin_map<u64, std::shared_ptr<CompiledFunctionEntry>> vs_cache;
    tsl::robin_map<u64, std::shared_ptr<CompiledFunctionEntry>> fs_cache;
    tsl::robin_map<u64, std::shared_ptr<CompiledPipelineEntry>> pso_cache;
    tsl::robin_map<u64, std::shared_ptr<CompiledPipelineEntry>> fallback_pso_cache;
    tsl::robin_map<u64, std::shared_ptr<CompiledPipelineEntry>> fused_fbf_pso_cache;
    std::unordered_map<u64, ManifestVsRecord> manifest_vs;
    std::unordered_map<u64, ManifestFsRecord> manifest_fs;
    std::unordered_map<u64, ManifestPsoRecord> manifest_psos;

    std::shared_ptr<CompiledFunctionEntry> current_vs;
    std::shared_ptr<CompiledFunctionEntry> current_fs;
    u64 current_vs_hash{0};
    u64 current_fs_hash{0};
    bool current_is_trivial_vs{true};
    VSColorAlphaMap current_vs_color_alpha_map{};
    bool current_fs_writes_depth{false};
    bool current_fs_uses_fb_fetch{false};
    u8 current_fs_used_tex_mask{0x0Fu};
    bool current_fs_alpha_test_never{false};
    bool current_fs_uses_lighting{false};
    u16 current_fs_diag_bits{0};

#ifdef __OBJC__
    static constexpr std::size_t PSO_MRU_SIZE = 32;
    struct PsoMruSlot {
        u64 key{0};
        id<MTLRenderPipelineState> pso{nil};
    };
    std::array<PsoMruSlot, PSO_MRU_SIZE> pso_mru{};
    std::size_t pso_mru_cursor{0};

    id<MTLFunction> trivial_vs_fn{nil};
    id<MTLLibrary> trivial_vs_lib{nil};
    id<MTLFunction> fallback_fs_fn{nil};
    id<MTLFunction> fallback_fs_notex_fn{nil};
    id<MTLFunction> fallback_fs_opaque_fn{nil};
    id<MTLFunction> fallback_fs_notex_opaque_fn{nil};
    id<MTLFunction> fallback_fs_lit_fn{nil};
    id<MTLFunction> fallback_fs_lit_opaque_fn{nil};
    id<MTLFunction> fallback_fs_lit_tex1_fn{nil};
    id<MTLFunction> fallback_fs_lit_tex1_opaque_fn{nil};
    id<MTLFunction> fallback_fs_lit_notex_fn{nil};
    id<MTLFunction> fallback_fs_lit_notex_opaque_fn{nil};
    bool trivial_vs_archivable{false};
    id serializer4{nil};
    id compiler4_capturing{nil};
    std::array<id, kTwinCompile4Slots> compiler4_twins{};
    id compiler4_sync{nil};
    std::array<id, kCompileLib4Slots> compiler4_libs{};
    struct ReadArchive4Entry {
        std::string path;
        id archive{nil};
    };
    std::vector<ReadArchive4Entry> read_archives4;
    std::vector<id<MTLBinaryArchive>> read_archives;
    id<MTLBinaryArchive> write_archive{nil};
    std::vector<MTLRenderPipelineDescriptor*> session_archive_descriptors;
    std::unordered_map<u64, id<MTLFunction>> vs_msl_fn_cache;
    std::unordered_map<u64, id<MTLLibrary>> vs_msl_lib_cache;
    std::unordered_map<u64, id<MTLDepthStencilState>> depth_stencil_cache;

    // Bound encoder state cache to avoid redundant Metal calls
    id last_encoder{nil};
    id<MTLRenderPipelineState> bound_pso{nil};
    id<MTLDepthStencilState> bound_ds{nil};
    Common::Rectangle<s32> bound_viewport{};
    Common::Rectangle<u32> bound_scissor{};
    u32 bound_stencil_ref{0xFFFFFFFFu};
    u32 bound_blend_color{0xFFFFFFFFu};
    u8 bound_cull_key{0xFFu};
    s8 bound_depth_clamp{-1};
#endif
};

} // namespace Metal
