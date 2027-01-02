// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// Native Apple Metal PICA200 Rasterizer (Metal::RasterizerMetal).

#pragma once

#include <array>
#include <optional>
#include <string>

#include "video_core/rasterizer_accelerated.h"
#include "video_core/shader/generator/shader_uniforms.h"
#include "video_core/renderer_metal/mtl_common.h"
#include "video_core/renderer_metal/mtl_pipeline_cache.h"
#include "video_core/renderer_metal/mtl_stream_buffer.h"
#include "video_core/renderer_metal/mtl_texture_runtime.h"

namespace Frontend {
class EmuWindow;
}

namespace VideoCore {
class CustomTexManager;
class RendererBase;
} // namespace VideoCore

namespace Pica {
struct DisplayTransferConfig;
struct MemoryFillConfig;
struct FramebufferConfig;
} // namespace Pica

namespace Metal {

struct ScreenInfo;
class Instance;
class Scheduler;
class RenderManager;

class RasterizerMetal : public VideoCore::RasterizerAccelerated {
public:
    explicit RasterizerMetal(Memory::MemorySystem& memory, Pica::PicaCore& pica,
                             VideoCore::CustomTexManager& custom_tex_manager,
                             VideoCore::RendererBase& renderer, Frontend::EmuWindow& emu_window,
                             const Instance& instance, Scheduler& scheduler,
                             RenderManager& renderpass_cache);
    ~RasterizerMetal() override;

    bool TickFrame();
    void SetShaderCacheDirectory(const std::string& dir);
    void SetMemorylessDepthEnabled(bool enabled);
    void SavePipelineCache();
    void HandleMemoryWarning();

    void LoadDefaultDiskResources(const std::atomic_bool& stop_loading,
                                  const VideoCore::DiskResourceLoadCallback& callback) override;

    void DrawTriangles() override;
    void FlushAll() override;
    void FlushRegion(PAddr addr, u32 size) override;
    void InvalidateRegion(PAddr addr, u32 size) override;
    void FlushAndInvalidateRegion(PAddr addr, u32 size) override;
    void ClearAll(bool flush) override;
    bool AccelerateDisplayTransfer(const Pica::DisplayTransferConfig& config) override;
    bool AccelerateTextureCopy(const Pica::DisplayTransferConfig& config) override;
    bool AccelerateFill(const Pica::MemoryFillConfig& config) override;
    bool AccelerateDisplay(const Pica::FramebufferConfig& config, PAddr framebuffer_addr,
                           u32 pixel_stride, ScreenInfo& screen_info);
    bool AccelerateDrawBatch(bool is_indexed) override;

    void SwitchDiskResources(u64 title_id) override;
    bool DiskResourcesLoadCrashed(u64 title_id) override { return false; }

    TextureRuntime& Runtime() noexcept { return runtime; }
    PipelineCache& Pipelines() noexcept { return pipeline_cache; }

private:
    void SyncDrawState();
    void SyncAndUploadLUTs();
    void SyncAndUploadLUTsLF();
    void SyncTextureUnits(VideoCore::SurfaceId fb_color_id, bool shadow_rendering, u8 used_tex_mask,
                          bool& tex0_is_2d, u8& tex0_diag_kind, bool allow_feedback_swap = false,
                          bool* feedback_swapped = nullptr);
    void RefreshCachedVSPica();
    struct FullscreenClearInfo {
        bool uniform_z{false};
        f32 z{1.0f};
        bool uniform_primary_color{false};
        std::array<f32, 4> primary_color{1.0f, 1.0f, 1.0f, 1.0f};
    };
    struct Tex0IdentityQuery {
        f32 tex_w{0.0f};
        f32 tex_h{0.0f};
        bool is_identity{false};
    };
    struct VSAlphaCacheEntry {
        enum class State : u8 { Invalid, Dynamic, Uniform };
        u64 vs_hash{0};
        u32 main_offset{0};
        u32 b_mask{0};
        u16 varying_mask{0};
        u8 out_reg{0};
        u8 out_comp{3};
        State state{State::Invalid};
        u64 used_f_lo{0};
        u32 used_f_hi{0};
        u16 used_fix_mask{0};
        bool has_cached_val{false};
        u64 cached_val_hash{0};
        u8 cached_lo{0};
        u8 cached_hi{255};
    };
    static constexpr u32 kMaxSmallDrawVerts = 48u;
    static constexpr u32 kMaxCoverageVerts = 512u;
    bool ResolvePrimaryColorAlpha(bool accelerate, u8& out_lo, u8& out_hi) noexcept;
    bool ResolveSmallDrawPrimaryColorAlpha(bool is_indexed, u8& out_lo, u8& out_hi) noexcept;
    template <typename VertexFn>
    bool ReadAndEvalDrawVS(bool is_indexed, u32 num_vertices, u32 max_vertices,
                           std::array<u16, kMaxCoverageVerts>& vert_to_unique,
                           u32& out_unique_count, VertexFn&& on_unique_vertex) noexcept;
    bool EvaluateFullscreenQuadCoverage(bool is_indexed, u32 req_w, u32 req_h, bool depth_clamp,
                                        FullscreenClearInfo* out_clear = nullptr,
                                        Tex0IdentityQuery* out_tex0_id = nullptr) noexcept;
    void UploadUniforms(bool accelerate_draw);
    bool Draw(bool accelerate, bool is_indexed);
    void FlushFbfPostChain();
    void FinalizeObservedFbfChain();
    void ResetFbfPostState() noexcept;
    bool SetupVertexArray();
    u32 SetupFixedAttribs(u8* fixed_ptr, u32 fixed_offset);
    bool SetupVertexShader();
    void MakeSoftwareVertexLayout();
    void BindDrawResources(bool accelerate_draw);
    void ResetBoundTexturesToNull();

    const Instance& instance;
    Scheduler& scheduler;
    RenderManager& renderpass_cache;
    PipelineCache pipeline_cache;
    TextureRuntime runtime;
    RasterizerCache res_cache;

    VertexLayout software_layout{};
    std::array<u32, 16> binding_offsets{};
    std::array<bool, 16> enable_attributes{};
    VertexArrayInfo vertex_info{};
    PipelineInfo pipeline_info{};

    StreamBuffer stream_buffer;
    StreamBuffer index_buffer;
    StreamBuffer uniform_buffer;
    StreamBuffer texture_lf_buffer;
    StreamBuffer texture_rg_buffer;
    StreamBuffer texture_rgba_buffer;

    u32 uniform_buffer_alignment{256};
    u32 uniform_size_aligned_vs_pica{0};
    u32 uniform_size_aligned_vs{0};
    u32 uniform_size_aligned_fs{0};
    u32 vs_pica_offset{0};
    u32 vs_data_offset{0};
    u32 fs_data_offset{0};
    u32 lut_lf_offset{0};
    u32 lut_rg_offset{0};
    u32 lut_rgba_offset{0};
    Pica::Shader::Generator::VSPicaUniformData cached_vs_pica{};
    bool vs_data_uploaded{false};
    bool fs_data_uploaded{false};
    bool vs_pica_uploaded{false};
    bool vs_pica_pending_upload{false};
    struct alignas(4) LutHalf2 {
        __fp16 x{};
        __fp16 y{};
    };
    struct CachedLutsLF {
        std::array<std::array<LutHalf2, 256>, Pica::LightingRegs::NumLightingSampler> lighting{};
        std::array<LutHalf2, 128> fog{};
    };
    std::unique_ptr<CachedLutsLF> cached_luts_lf;
    bool luts_lf_initialized{false};
    bool async_shaders{true};
    u64 frame_counter{1};
    u64 last_tick_passes{0};
    u64 last_tick_draws{0};
    u32 consecutive_zero_draw_frames{0};
    u64 last_inter_race_trim_frame{0};

    struct PassTargets {
        PAddr color_addr{0};
        PAddr depth_addr{0};
        u32 fb_w{0};
        u32 fb_h{0};
        Pica::FramebufferRegs::ColorFormat color_fmt{};
        Pica::FramebufferRegs::DepthFormat depth_fmt{};
        bool has_color{false};
        bool has_depth{false};

        bool SameFramebuffer(const PassTargets& o) const noexcept {
            return color_addr == o.color_addr && depth_addr == o.depth_addr &&
                   fb_w == o.fb_w && fb_h == o.fb_h &&
                   color_fmt == o.color_fmt && depth_fmt == o.depth_fmt;
        }
        bool SameColorTarget(const PassTargets& o) const noexcept {
            return color_addr != 0 && color_addr == o.color_addr &&
                   fb_w == o.fb_w && fb_h == o.fb_h && color_fmt == o.color_fmt;
        }
    };
    static constexpr std::size_t MaxCZTargets = 8;
    PassTargets kept_targets{};
    VideoCore::PixelFormat kept_depth_pixel_format{VideoCore::PixelFormat::Invalid};
    u64 kept_pass_gen{0};
    PassTargets last_pass_targets{};
    std::array<PassTargets, MaxCZTargets> cz_target_history{};
    std::size_t cz_target_count{0};
    std::size_t cz_target_cursor{0};
    u16 varying_vs_attr_mask{0};
    std::array<std::array<f32, 4>, 16> fixed_vs_attrs{};
    static constexpr std::size_t VSAlphaCacheSize = 64;
    std::array<VSAlphaCacheEntry, VSAlphaCacheSize> vs_alpha_cache{};

    static constexpr std::size_t kMaxKnownFbfChains = 128;
    struct FbfObservedChain {
        VideoCore::SurfaceId color_id{};
        VideoCore::SurfaceId depth_id{};
        u32 color_level{0};
        u32 depth_level{0};
        u32 color_fmt{0};
        u32 depth_fmt{0};
        u32 stencil_fmt{0};
        u32 sample_count{1};
        Common::Rectangle<u32> scissor{};
        u32 count{0};
        std::array<std::optional<Pica::Shader::FSConfig>, kMaxFusedFbfLinks> cfgs{};
        std::array<u64, kMaxFusedFbfLinks> hashes{};

        void Reset() noexcept {
            count = 0;
            for (auto& c : cfgs) {
                c.reset();
            }
        }
    };
    struct FbfKnownChain {
        u64 head_sig{0};
        u32 expected_count{0};
        u8 mismatch_streak{0};
        bool reobserve_once{false};
        std::array<u64, kMaxFusedFbfLinks> link_hashes{};
        std::array<u64, kMaxFusedFbfLinks> prefix_keys{};
    };
    struct FbfPendingChain {
        VideoCore::FramebufferParams fb_params{};
        VideoCore::SurfaceId color_id{};
        VideoCore::SurfaceId depth_id{};
        u32 color_level{0};
        u32 depth_level{0};
        PassTargets targets{};
        bool using_depth_fb{false};
        Common::Rectangle<u32> scissor{};
        u32 expected_count{0};
        u32 count{0};
        std::size_t known_index{kMaxKnownFbfChains};
        std::array<u64, kMaxFusedFbfLinks> expected_hashes{};
        std::array<u64, kMaxFusedFbfLinks> prefix_keys{};
        MetalFusedFbfPostUniforms uniforms{};

        void Reset() noexcept {
            count = 0;
            known_index = kMaxKnownFbfChains;
        }
    };
    FbfObservedChain fbf_obs{};
    FbfPendingChain fbf_pending{};
    std::array<FbfKnownChain, kMaxKnownFbfChains> fbf_known_chains{};
    std::size_t fbf_known_count{0};

#ifdef __OBJC__
    std::array<id<MTLTexture>, 7> bound_textures{};
    std::array<id<MTLSamplerState>, 3> bound_samplers{};
    id<MTLTexture> const_unshadowed_2d_storage{nil};

    // Per-encoder binding cache to eliminate redundant Metal encoder calls
    id last_bind_encoder{nil};
    u64 last_bind_pass_gen{0};
    u32 bound_vs_pica_off{0xFFFFFFFFu};
    u32 bound_vs_data_off{0xFFFFFFFFu};
    u32 bound_fs_data_off{0xFFFFFFFFu};
    u32 bound_lut_lf_off{0xFFFFFFFFu};
    u32 bound_lut_rg_off{0xFFFFFFFFu};
    u32 bound_lut_rgba_off{0xFFFFFFFFu};
    std::array<id<MTLTexture>, 7> bound_enc_textures{};
    std::array<id<MTLSamplerState>, 3> bound_enc_samplers{};
#endif
};

} // namespace Metal
