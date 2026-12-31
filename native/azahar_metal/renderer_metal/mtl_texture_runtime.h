// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// Native Metal TextureRuntime, Surface, Sampler, Framebuffer, and RasterizerCache specialization.
// Exploits Apple Silicon TBDR (deferred tile clears, optional MTLStorageModeMemoryless depth)
// and Unified Memory (zero-copy MTLStorageModeShared upload/download ring buffers).

#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <memory>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

#include <fmt/format.h>

#include "video_core/rasterizer_cache/framebuffer_base.h"
#include "video_core/rasterizer_cache/rasterizer_cache_base.h"
#include "video_core/rasterizer_cache/surface_base.h"
#include "video_core/renderer_metal/mtl_blit_helper.h"
#include "video_core/renderer_metal/mtl_common.h"
#include "video_core/renderer_metal/mtl_instance.h"
#include "video_core/renderer_metal/mtl_stream_buffer.h"

namespace VideoCore {
struct Material;
}

namespace Metal {

class RenderManager;
class Scheduler;
class Surface;
class TextureRuntime;

enum Type : s32 {
    Current = -1,
    Base = 0,
    Scaled,
    MultiSampled,
    Custom,
    Copy,
    Num,
};

struct Handle {
    explicit Handle(const Instance& instance_) : instance(instance_) {}
    ~Handle() { Destroy(); }

    Handle(const Handle&) = delete;
    Handle& operator=(const Handle&) = delete;

    Handle(Handle&& other) noexcept;
    Handle& operator=(Handle&& other) noexcept;

#ifdef __OBJC__
    void Create(u32 width, u32 height, u32 levels, VideoCore::TextureType type,
                MTLPixelFormat format, u32 samples, MTLTextureUsage usage,
                MTLStorageMode storage_mode, std::string_view debug_name = {},
                TexAllocSite alloc_site = TexAllocSite::Other,
                TextureRuntime* recycle_pool = nullptr);
    id<MTLTexture> Texture() const noexcept { return texture; }
    id<MTLTexture> StencilView() noexcept;
    id<MTLTexture> StorageView() noexcept;
#endif
    void Destroy();

    explicit operator bool() const noexcept { return width != 0 && height != 0; }

    const Instance& instance;
#ifdef __OBJC__
    id<MTLTexture> texture{nil};
    id<MTLTexture> stencil_view{nil};
    id<MTLTexture> storage_view{nil};
#else
    void* texture{nullptr};
    void* stencil_view{nullptr};
    void* storage_view{nullptr};
#endif
    u32 width{0};
    u32 height{0};
    u32 levels{0};
    u32 layers{0};
    bool outer_pad_clear_valid{false};
    bool outer_pad_is_depth{false};
    bool outer_pad_has_stencil{false};
    u8 outer_pad_clear_stencil{0};
    f32 outer_pad_clear_depth{1.0f};
    std::array<f32, 4> outer_pad_clear_color{};
    u32 outer_pad_dirty_w{0};
    u32 outer_pad_dirty_h{0};
};

class TextureRuntime {
    friend class Surface;

public:
    explicit TextureRuntime(const Instance& instance, Scheduler& scheduler,
                            RenderManager& renderpass_cache);
    ~TextureRuntime();

    const Instance& GetInstance() const noexcept { return instance; }
    Scheduler& GetScheduler() const noexcept { return scheduler; }
    RenderManager& GetRenderpassCache() noexcept { return renderpass_cache; }
    BlitHelper& GetBlitHelper() noexcept { return blit_helper; }

    bool HasDebuggingToolAttached() const noexcept { return false; }
    void NoteRetainedSurface() noexcept {}

    bool SupportsCustomFormat(VideoCore::CustomPixelFormat pixel_format) const {
        return instance.GetTraits(pixel_format).transfer_support;
    }

    u64 GetResourceTick();
    u64 GetResourceFreeTick();
    u64 GetResourceRecycleTick() { return GetResourceFreeTick(); }
    void Finish();

    VideoCore::StagingData FindStaging(u32 size, bool upload);

    bool Reinterpret(Surface& source, Surface& dest, const VideoCore::TextureCopy& copy);
    bool ClearTexture(Surface& surface, const VideoCore::TextureClear& clear);
    bool CopyTextures(Surface& source, Surface& dest,
                      std::span<const VideoCore::TextureCopy> copies);
    bool CopyTextures(Surface& source, Surface& dest, const VideoCore::TextureCopy& copy) {
        return CopyTextures(source, dest, std::array{copy});
    }
    bool BlitTextures(Surface& source, Surface& dest, const VideoCore::TextureBlit& blit);
    void GenerateMipmaps(Surface& surface);
    bool NeedsConversion(const Surface& surface) const;

    /// Series 13: learned async pre-staging for small D24S8 readbacks (<= 64x64, e.g. sun/occlusion
    /// probes) using a persistent 128 KiB (8 x 16 KiB) shared unified-memory ring buffer.
    struct PreStagedDepth {
        bool valid{false};
        bool consumed{false};
        u32 slot{0};
        u32 byte_size{0};
        u32 width{0};
        u32 height{0};
        Common::Rectangle<u32> rect{0, 0, 0, 0};
        u64 tick{0};
        bool patch_virtual_stencil{false};
        u8 virtual_stencil_val{0};
    };

    static constexpr u32 PRE_STAGE_SLOTS = 16;
    static constexpr u32 PRE_STAGE_SLOT_SIZE = 32768;
    static constexpr u32 PIPELINED_PROBE_MAX_DIM = 16;
    static constexpr u32 PIPELINED_PROBE_MAX_BYTES =
        PIPELINED_PROBE_MAX_DIM * PIPELINED_PROBE_MAX_DIM * 4u;
    static constexpr u32 PIPELINED_PROBE_QUEUE_DEPTH = 4;
    static constexpr u64 PIPELINED_PROBE_MAX_FRAME_GAP = 12;

    [[nodiscard]] bool CanPreStageD24S8(const Surface& dest) const noexcept;
    [[nodiscard]] bool CanPreStageD24S8Rect(const Surface& surf,
                                            const Common::Rectangle<u32>& rect) const noexcept;
    void LearnD24S8Readback(PAddr addr, bool needs_early_flush) noexcept;
    void LearnDirectD24S8Readback(PAddr addr, const Common::Rectangle<u32>& rect,
                                  bool needs_early_flush) noexcept;
    void ClearPipelinedD24S8Probes() noexcept;

    [[nodiscard]] bool HasPendingDeferredDepthCopy() const noexcept {
        return !pending_depth_copies.empty();
    }
    void FlushDeferredDepthCopies();
#ifdef __OBJC__
    [[nodiscard]] bool IsDeferredDepthCopySource(id<MTLTexture> tex) const noexcept;
    [[nodiscard]] bool IsDeferredDepthCopySourceOverlapping(
        id<MTLTexture> tex, const Common::Rectangle<u32>& rect) const noexcept;
    [[nodiscard]] bool IsDeferredDepthCopyDest(id<MTLTexture> tex) const noexcept;
    void FlushDeferredDepthCopiesForTexture(id<MTLTexture> tex);
    void FlushDeferredDepthCopiesOverlapping(id<MTLTexture> src_tex,
                                             const Common::Rectangle<u32>& rect);
    void DiscardDeferredDepthCopiesForDest(id<MTLTexture> dst_tex) noexcept;
#endif

    /// Apple GPU lossless compression hint: RGBA8 render targets only enable ShaderWrite +
    /// PixelFormatView when a surface actually needs R32 atomic shadow storage or compute write.
    void NoteShaderStorage(PAddr addr, u32 width, u32 height);
    [[nodiscard]] bool WantsShaderStorage(PAddr addr, u32 width, u32 height) const;

    /// Apple9 lossless depth / Hi-Z compression hint: D24S8 surfaces only attach
    /// MTLTextureUsagePixelFormatView when a CPU download/blit/reinterpret actually needs
    /// a separate X32_Stencil8 view.
    void NoteStencilView(PAddr addr, u32 width, u32 height);
    [[nodiscard]] bool WantsStencilView(PAddr addr, u32 width, u32 height) const;

    /// Fidelity-safe memoryless depth tracking: single-pass clear-only scaled depth targets
    /// promote to MTLStorageModeMemoryless only when never read back or resumed across passes.
    void MarkPersistentDepth(PAddr addr, u32 width, u32 height, u64 cooldown_frames = 180u,
                             const char* tag = "other");
    [[nodiscard]] bool IsPersistentDepth(PAddr addr, u32 width, u32 height) const;
    void MarkFullClearDepthRead(PAddr addr, u32 width, u32 height, u64 cooldown_frames = 300u,
                                const char* tag = "other");
    [[nodiscard]] bool IsFullClearDepthRead(PAddr addr, u32 width, u32 height) const;
    void LogUpperPadWrite(PAddr addr, u32 type, u32 top, u32 thr, bool sc) noexcept;
    [[nodiscard]] bool HasPendingClearSurface(PAddr addr, u32 width, u32 height) const noexcept;
    [[nodiscard]] u64 CurrentFrame() const noexcept { return current_frame; }
    void RegisterSurface(Surface* surface);
    void UnregisterSurface(Surface* surface);
    void TrimIdleResources(u64 frame_number);

    void SetMemorylessDepthEnabled(bool enabled) noexcept { memoryless_depth_enabled = enabled; }
    bool IsMemorylessDepthEnabled() const noexcept {
        return memoryless_depth_enabled && instance.SupportsMemorylessTargets();
    }

    /// Releases retired Metal textures whose GPU timeline tick has completed.
    void ReleaseRetired();

    /// Zero-copy deferred display-transfer pin keeping an upstream texture alive until Present/Blit finishes.
    struct PinnedTexture {
        TextureRuntime* runtime{nullptr};
#ifdef __OBJC__
        id<MTLTexture> texture{nil};
#else
        void* texture{nullptr};
#endif
        u32 width{0};
        u32 height{0};
        u64 create_tick{0};
        u64 last_read_tick{0};
        u64 last_present_tick{0};
        bool detached{false};
        ~PinnedTexture();
    };

    [[nodiscard]] bool IsPinGpuDone(const std::shared_ptr<PinnedTexture>& pin,
                                    u64 free_tick) const noexcept;

    void DetachAndCopyForPartialWrite(Surface& surface);
    bool PropagateClear(Surface& source, Surface& dest, u32 src_level, u32 src_layer);
    bool TryZeroCopyIdentityPin(Surface& source, Surface& dest);

#ifdef __OBJC__
    void RetireTexture(id<MTLTexture> tex);
    void RetireTextureWithTicks(id<MTLTexture> tex, u64 gpu_tick, u64 present_tick);
    void RetireHandle(Handle& handle, id<MTLTexture> skip_tex = nil);
    id<MTLTexture> AcquireRecycledTexture(u32 width, u32 height, u32 levels,
                                          MTLTextureType mtl_type, MTLPixelFormat format,
                                          u32 samples, MTLTextureUsage usage);
    void PurgeRecycledTextures(bool force, u64 idle_frames = 180u);
#endif

private:
    struct LearnedD24S8Readback {
        PAddr addr{0};
        bool needs_early_flush{false};
    };

    struct LearnedDirectD24S8Readback {
        PAddr addr{0};
        Common::Rectangle<u32> rect{0, 0, 0, 0};
        bool needs_early_flush{false};
    };

    struct PipelinedD24S8Probe {
        PAddr addr{0};
        u32 width{0};
        u32 height{0};
        u64 last_download_frame{0};
        u32 byte_size{0};
        bool has_last_bytes{false};
        std::array<u8, PIPELINED_PROBE_MAX_BYTES> last_bytes{};
        std::array<std::shared_ptr<PreStagedDepth>, PIPELINED_PROBE_QUEUE_DEPTH> pending_states{};
        u32 pending_count{0};
    };

    void HarvestCompletedProbe(PipelinedD24S8Probe& probe) noexcept;
    void HarvestCompletedPipelinedProbes() noexcept;

    [[nodiscard]] LearnedD24S8Readback* FindLearnedD24S8(PAddr addr) noexcept;
    [[nodiscard]] LearnedDirectD24S8Readback* FindLearnedDirectD24S8(PAddr addr) noexcept;
    [[nodiscard]] bool CanPipelineD24S8Probe(const Surface& surf) const noexcept;
    [[nodiscard]] PipelinedD24S8Probe* FindPipelinedD24S8Probe(PAddr addr, u32 width,
                                                               u32 height) noexcept;
    [[nodiscard]] PipelinedD24S8Probe* UpsertPipelinedD24S8Probe(PAddr addr, u32 width,
                                                                 u32 height) noexcept;
    void InvalidatePipelinedD24S8Probe(PAddr addr) noexcept;
    bool HarvestPreStagedToBytes(const PreStagedDepth& state, u8* dst,
                                 u32 dst_size) const noexcept;
    u64 KnownCompletedTick();
    [[nodiscard]] std::optional<u32> AcquirePreStageSlot(
        u32 width, u32 height, const std::shared_ptr<PreStagedDepth>& state) noexcept;
#ifdef __OBJC__
    bool RecordPreStageDepthRaw(u32 slot, id<MTLTexture> depth_tex, id<MTLTexture> stencil_tex,
                                u32 src_w, u32 src_h, Common::Rectangle<u32> sub_rect,
                                PAddr dst_addr, bool patch_virtual_stencil,
                                u8 virtual_stencil_val,
                                const std::shared_ptr<PreStagedDepth>& state);
    void ExecutePendingDeferredDepthCopies();
    void OnDepthPassEnded(id<MTLTexture> closed_depth_tex);
#endif
    bool RecordPreStageDepth(u32 slot, Surface& dest, const std::shared_ptr<PreStagedDepth>& state,
                             const std::optional<Common::Rectangle<u32>>& sub_rect = std::nullopt);
    void ClearTextureImmediate(Surface& surface, const VideoCore::TextureClear& clear);

    const Instance& instance;
    Scheduler& scheduler;
    RenderManager& renderpass_cache;
    BlitHelper blit_helper;
    StreamBuffer upload_buffer;
    StreamBuffer download_buffer;
    bool memoryless_depth_enabled{false};

#ifdef __OBJC__
    id<MTLBuffer> pre_stage_buffer{nil};
#else
    void* pre_stage_buffer{nullptr};
#endif
    u8* pre_stage_mapped{nullptr};
    std::array<u64, PRE_STAGE_SLOTS> pre_stage_slot_ticks{};
    std::array<std::weak_ptr<PreStagedDepth>, PRE_STAGE_SLOTS> pre_stage_slot_owners{};
    u32 pre_stage_next_slot{0};
    std::array<LearnedD24S8Readback, 16> learned_d24s8_readbacks{};
    u32 learned_d24s8_count{0};
    u32 learned_d24s8_next{0};
    std::array<LearnedDirectD24S8Readback, 16> learned_direct_d24s8_readbacks{};
    u32 learned_direct_d24s8_count{0};
    u32 learned_direct_d24s8_next{0};
    std::array<PipelinedD24S8Probe, 16> pipelined_d24s8_probes{};
    u32 pipelined_d24s8_count{0};
    u32 pipelined_d24s8_next{0};
    std::unordered_set<u64> storage_hints;
    std::unordered_set<u64> stencil_view_hints;
    std::unordered_map<u64, u64> persistent_depth_cooldowns;
    std::unordered_map<u64, u64> full_clear_depth_read_cooldowns;
    std::unordered_set<Surface*> live_surfaces;
    u64 current_frame{0};
    // Temporary 1-shot [rb-metal-mk7clr] diagnostic counters (remove after IPA 1004).
    u32 diag_pad_logs{0};
    u32 diag_persist_logs{0};
    PAddr diag_last_persist_addr{0};
    const char* diag_last_persist_tag{nullptr};
    u64 diag_last_persist_frame{0};
    u32 diag_fcread_logs{0};
    PAddr diag_last_fcread_addr{0};
    const char* diag_last_fcread_tag{nullptr};
    u64 diag_last_fcread_frame{0};
    u32 diag_depth_stage{0};
    u32 diag_blit_stage{0};
    u64 diag_blit_frame{0};
    u32 diag_blit_count{0};

#ifdef __OBJC__
    struct DeferredDepthCopy {
        id<MTLTexture> src_tex{nil};
        id<MTLTexture> dst_tex{nil};
        id<MTLTexture> dst_stencil_view{nil};
        std::array<VideoCore::TextureCopy, 2> copies{};
        u32 copy_count{0};
        u32 dst_width{0};
        u32 dst_height{0};
        PAddr dst_addr{0};
        bool dst_stencil_virtual{false};
        u8 dst_stencil_value{0};
        bool want_pre_stage{false};
        std::weak_ptr<PreStagedDepth> dst_pre_stage;
    };
    std::vector<DeferredDepthCopy> pending_depth_copies;

    struct RetiredTexture {
        u64 tick{0};
        u64 present_tick{0};
        id<MTLTexture> texture{nil};
    };
    std::vector<RetiredTexture> retired_textures;

    struct RecycledTexture {
        id<MTLTexture> texture{nil};
        u64 bytes{0};
        u64 last_used_frame{0};
    };
    std::vector<RecycledTexture> recycled_textures;
    u64 recycled_bytes{0};
#endif
};

class Surface : public VideoCore::SurfaceBase {
    friend class TextureRuntime;

public:
    explicit Surface(TextureRuntime& runtime, const VideoCore::SurfaceParams& params,
                     const VideoCore::SurfaceFlagBits& initial_flag_bits = {});
    explicit Surface(TextureRuntime& runtime, const VideoCore::SurfaceBase& surface,
                     const VideoCore::Material* material);
    ~Surface();

    Surface(const Surface&) = delete;
    Surface& operator=(const Surface&) = delete;
    Surface(Surface&& other) noexcept;
    Surface& operator=(Surface&& other) noexcept = default;

    u32 GetWidth() const noexcept { return width; }
    u32 GetHeight() const noexcept { return height; }
    u32 GetResScale() const noexcept { return res_scale; }
    u32 GetInternalBytesPerPixel() const noexcept { return traits.native_bpp; }

    /// Pending TBDR tile clear fusion (0x0 = full texture clear required)
    bool HasPendingClear() const noexcept { return has_pending_clear; }
    const VideoCore::ClearValue& PendingClearValue() const noexcept { return pending_clear_value; }
    u32 PendingClearWidth() const noexcept { return pending_clear_w; }
    u32 PendingClearHeight() const noexcept { return pending_clear_h; }
    VideoCore::ClearValue ConsumePendingClear() noexcept {
        has_pending_clear = false;
        pending_clear_w = 0u;
        pending_clear_h = 0u;
        return pending_clear_value;
    }
    void SetPendingClear(const VideoCore::ClearValue& val, u32 clear_w = 0u,
                         u32 clear_h = 0u) noexcept;
    bool IsUniformClearValid() const noexcept { return uniform_clear_valid; }
    const VideoCore::ClearValue& UniformClearValue() const noexcept { return uniform_clear_value; }
    void InvalidateUniformClear() noexcept { uniform_clear_valid = false; }
    bool SupportsOuterPadTracking() const noexcept {
        return !IsCustom() && !has_upper_pad_write && levels == 1u &&
               texture_type == VideoCore::TextureType::Texture2D && width > 0u && height > 0u;
    }
    void InvalidateOuterPadClear() noexcept {
        handles[current].outer_pad_clear_valid = false;
        handles[current].outer_pad_is_depth = false;
        handles[current].outer_pad_has_stencil = false;
        handles[current].outer_pad_clear_stencil = 0u;
        handles[current].outer_pad_dirty_w = 0u;
        handles[current].outer_pad_dirty_h = 0u;
    }
    void MarkOuterPadClear(const std::array<f32, 4>& rgba, u32 dirty_w, u32 dirty_h, u32 full_w,
                           u32 full_h) noexcept {
        if (!SupportsOuterPadTracking() || (dirty_w >= full_w && dirty_h >= full_h)) {
            InvalidateOuterPadClear();
            return;
        }
        handles[current].outer_pad_clear_valid = true;
        handles[current].outer_pad_is_depth = false;
        handles[current].outer_pad_clear_color = rgba;
        handles[current].outer_pad_dirty_w = std::min(dirty_w, full_w);
        handles[current].outer_pad_dirty_h = std::min(dirty_h, full_h);
    }
    bool IsOuterPadCleanForClear(const std::array<f32, 4>& rgba, u32 full_w, u32 full_h,
                                 u32& out_dirty_w, u32& out_dirty_h) const noexcept {
        if (!SupportsOuterPadTracking()) {
            return false;
        }
        const Handle& h = handles[current];
        if (!h.outer_pad_clear_valid || h.outer_pad_is_depth || h.outer_pad_clear_color != rgba ||
            (h.outer_pad_dirty_w >= full_w && h.outer_pad_dirty_h >= full_h)) {
            return false;
        }
        out_dirty_w = std::min(h.outer_pad_dirty_w, full_w);
        out_dirty_h = std::min(h.outer_pad_dirty_h, full_h);
        return true;
    }
    void MarkOuterPadDepthClear(f32 depth, bool has_stencil, u8 stencil, u32 dirty_w, u32 dirty_h,
                                u32 full_w, u32 full_h) noexcept {
        if (!SupportsOuterPadTracking() || (dirty_w >= full_w && dirty_h >= full_h)) {
            InvalidateOuterPadClear();
            return;
        }
        handles[current].outer_pad_clear_valid = true;
        handles[current].outer_pad_is_depth = true;
        handles[current].outer_pad_has_stencil = has_stencil;
        handles[current].outer_pad_clear_depth = depth;
        handles[current].outer_pad_clear_stencil = has_stencil ? stencil : 0u;
        handles[current].outer_pad_dirty_w = std::min(dirty_w, full_w);
        handles[current].outer_pad_dirty_h = std::min(dirty_h, full_h);
    }
    bool IsOuterPadCleanForDepthClear(f32 depth, bool has_stencil, u8 stencil, u32 full_w,
                                      u32 full_h, u32& out_dirty_w,
                                      u32& out_dirty_h) const noexcept {
        if (!SupportsOuterPadTracking()) {
            return false;
        }
        const Handle& h = handles[current];
        if (!h.outer_pad_clear_valid || !h.outer_pad_is_depth ||
            h.outer_pad_clear_depth != depth ||
            (has_stencil && (!h.outer_pad_has_stencil || h.outer_pad_clear_stencil != stencil)) ||
            (h.outer_pad_dirty_w >= full_w && h.outer_pad_dirty_h >= full_h)) {
            return false;
        }
        out_dirty_w = std::min(h.outer_pad_dirty_w, full_w);
        out_dirty_h = std::min(h.outer_pad_dirty_h, full_h);
        return true;
    }
    void NoteColorDrawExtent(u32 draw_r, u32 draw_t, u32 full_w, u32 full_h) noexcept {
        Handle& h = handles[current];
        if (!h.outer_pad_clear_valid) {
            return;
        }
        h.outer_pad_dirty_w = std::max(h.outer_pad_dirty_w, std::min(draw_r, full_w));
        h.outer_pad_dirty_h = std::max(h.outer_pad_dirty_h, std::min(draw_t, full_h));
        if (h.outer_pad_dirty_w >= full_w && h.outer_pad_dirty_h >= full_h) {
            h.outer_pad_clear_valid = false;
            h.outer_pad_is_depth = false;
            h.outer_pad_has_stencil = false;
            h.outer_pad_clear_stencil = 0u;
            h.outer_pad_dirty_w = 0u;
            h.outer_pad_dirty_h = 0u;
        }
    }
    void NoteDepthDrawExtent(u32 draw_r, u32 draw_t, u32 full_w, u32 full_h) noexcept {
        NoteColorDrawExtent(draw_r, draw_t, full_w, full_h);
    }
    bool IsUniformClearWhite() const noexcept {
        if (pixel_format != VideoCore::PixelFormat::RGBA8 || IsCustom() || HasDeferredBlit()) {
            return false;
        }
        const VideoCore::ClearValue* cv =
            has_pending_clear ? &pending_clear_value
                              : (uniform_clear_valid ? &uniform_clear_value : nullptr);
        if (!cv) {
            return false;
        }
        constexpr f32 kWhiteThresh = 254.5f / 255.0f;
        return cv->color[0] >= kWhiteThresh && cv->color[1] >= kWhiteThresh &&
               cv->color[2] >= kWhiteThresh && cv->color[3] >= kWhiteThresh;
    }
    void InvalidateUploadedAlpha() noexcept {
        level_min_alpha_known_mask = 0u;
        uploaded_alpha_valid = false;
    }
    [[nodiscard]] u8 EffectiveMinAlpha(u32 max_sample_level) const noexcept {
        if (IsCustom() || texture_type != VideoCore::TextureType::Texture2D ||
            HasDeferredBlit() || is_storage ||
            (type != VideoCore::SurfaceType::Color && type != VideoCore::SurfaceType::Texture)) {
            return 0u;
        }
        if (has_pending_clear || uniform_clear_valid) {
            if (pixel_format == VideoCore::PixelFormat::RGB565 ||
                pixel_format == VideoCore::PixelFormat::RGB8) {
                return 255u;
            }
            const VideoCore::ClearValue& cv =
                has_pending_clear ? pending_clear_value : uniform_clear_value;
            return static_cast<u8>(std::clamp<s32>(
                static_cast<s32>(std::lround(std::clamp(cv.color[3], 0.0f, 1.0f) * 255.0f)), 0,
                255));
        }
        if (!uploaded_alpha_valid || levels == 0u || levels > kMaxTrackedAlphaLevels) {
            return 0u;
        }
        const u32 check_levels = std::min<u32>(levels, max_sample_level + 1u);
        const u16 req_mask = static_cast<u16>((1u << check_levels) - 1u);
        if ((level_min_alpha_known_mask & req_mask) != req_mask) {
            return 0u;
        }
        u8 min_a = 255u;
        for (u32 lvl = 0; lvl < check_levels; ++lvl) {
            min_a = std::min(min_a, level_min_alpha[lvl]);
            if (min_a == 0u) {
                break;
            }
        }
        return min_a;
    }

    /// Zero-copy deferred blit & ring slot helpers
    bool HasDeferredBlit() const noexcept { return deferred_blit.pin != nullptr; }
    void ClearDeferredBlit() noexcept { deferred_blit.pin.reset(); }
    bool HasPartialFallback() const noexcept { return partial_fallback_pin != nullptr; }
    void ClearPartialFallback() noexcept {
        partial_fallback_pin.reset();
        partial_valid_w = 0u;
        partial_valid_h = 0u;
    }
    bool PartialFallbackCoversRead(u32 read_r, u32 read_t) const noexcept {
        if (!partial_fallback_pin) {
            return true;
        }
        u32 eff_w = partial_valid_w;
        u32 eff_h = partial_valid_h;
        if (!IsCustom() && !has_upper_pad_write && levels == 1u &&
            texture_type == VideoCore::TextureType::Texture2D && width == 256u &&
            (height == 416u || height == 512u)) {
            if (eff_w >= 240u * res_scale) {
                eff_w = GetScaledWidth();
            }
            if (eff_h >= 400u * res_scale) {
                eff_h = GetScaledHeight();
            }
        }
        return read_r <= eff_w && read_t <= eff_h;
    }
    void MaterializePartialFallback();
    bool IsPinned() const noexcept { return current_pin && current_pin.use_count() > 1; }
    void EnsureCurrentHandle();
    void MaterializeDeferredBlit();
    void RotateSlot();
    void DetachAllPins() noexcept;

    /// Materializes a memoryless surface to MTLStorageModePrivate if needed for reads/copies
    /// and flushes any pending deferred clear before non-renderpass operations.
    void EnsureMaterialized();
    bool TryPromoteToMemoryless();

    /// Materializes a virtual stencil plane into the GPU texture without disturbing depth.
    void EnsureStencilMaterialized();

    /// Upgrades RGBA8 texture usage to include ShaderWrite + PixelFormatView on demand,
    /// preserving Apple GPU lossless compression for ordinary color render targets.
    bool EnsureShaderStorage(bool preserve_contents = true);

    /// Upgrades D24S8 texture usage to include PixelFormatView on demand, preserving
    /// Apple9 lossless depth and Hi-Z compression for ordinary 3D depth passes.
    bool EnsureStencilView(bool preserve_contents = true);

    [[nodiscard]] bool CanRecycle() const noexcept;
    void PrepareForRecycle() noexcept;
    void ClearPreStagedDepth() noexcept;
    void ResetFullClearDeadStoreStreaks() noexcept {
        full_clear_dead_store_streak.fill(0u);
        last_depth_pass_slot = 0xFFu;
        last_depth_pass_was_full_clear = false;
        last_depth_pass_discarded = false;
    }
    void MarkCopyViewDirty() noexcept {
        copy_view_dirty = true;
        copy_view_full_dirty = true;
        copy_view_src_ptr = nullptr;
        copy_dirty_x0 = 0;
        copy_dirty_y0 = 0;
        copy_dirty_x1 = 0;
        copy_dirty_y1 = 0;
    }
    void MarkCopyViewDirtyRect(const Common::Rectangle<u32>& rect) noexcept {
        const u32 x0 = std::min(rect.left, rect.right);
        const u32 x1 = std::max(rect.left, rect.right);
        const u32 y0 = std::min(rect.bottom, rect.top);
        const u32 y1 = std::max(rect.bottom, rect.top);
        if (x1 <= x0 || y1 <= y0) {
            return;
        }
        if (copy_view_full_dirty) {
            copy_view_dirty = true;
            return;
        }
        if (!copy_view_dirty || copy_dirty_x1 <= copy_dirty_x0 ||
            copy_dirty_y1 <= copy_dirty_y0) {
            copy_dirty_x0 = x0;
            copy_dirty_y0 = y0;
            copy_dirty_x1 = x1;
            copy_dirty_y1 = y1;
        } else {
            copy_dirty_x0 = std::min(copy_dirty_x0, x0);
            copy_dirty_y0 = std::min(copy_dirty_y0, y0);
            copy_dirty_x1 = std::max(copy_dirty_x1, x1);
            copy_dirty_y1 = std::max(copy_dirty_y1, y1);
        }
        copy_view_dirty = true;
    }
    void NoteWriteRect(u32 rect_top, bool scaled_coords, const char* tag = "other") noexcept {
        if (width == 256u && (height == 512u || height == 416u)) {
            const u32 threshold = scaled_coords ? (400u * res_scale) : 400u;
            if (rect_top > threshold) {
                if (height == 416u && !has_upper_pad_write) {
                    runtime.LogUpperPadWrite(addr, static_cast<u32>(type), rect_top, threshold,
                                             scaled_coords);
                }
                has_upper_pad_write = true;
            }
        } else if (width == 128u && height == 256u) {
            const u32 threshold = scaled_coords ? (200u * res_scale) : 200u;
            if (rect_top > threshold) {
                has_upper_pad_write = true;
            }
        }
        (void)tag;
    }
    void NoteRenderFrame(u64 frame) noexcept {
        if (frame != last_render_frame) {
            last_render_frame = frame;
            if (render_frame_count < 0xFFFFFFFFu) {
                ++render_frame_count;
            }
        }
    }
    u8 FindOrCreateBlitDetachSlot(u32 dst_w, u32 dst_h) noexcept {
        const u16 w = static_cast<u16>(std::min<u32>(dst_w, 0xFFFFu));
        const u16 h = static_cast<u16>(std::min<u32>(dst_h, 0xFFFFu));
        u8 free_idx = 0xFFu;
        for (u8 i = 0u; i < kMaxBlitDetachSlots; ++i) {
            if (blit_detach_slots[i].dst_w == w && blit_detach_slots[i].dst_h == h) {
                return i;
            }
            if (free_idx == 0xFFu && blit_detach_slots[i].dst_w == 0u) {
                free_idx = i;
            }
        }
        const u8 idx = (free_idx != 0xFFu) ? free_idx : 0u;
        blit_detach_slots[idx] = BlitDetachSlot{.dst_w = w, .dst_h = h};
        return idx;
    }
    u8 BlitDetachStreak(u32 dst_w, u32 dst_h) const noexcept {
        const u16 w = static_cast<u16>(std::min<u32>(dst_w, 0xFFFFu));
        const u16 h = static_cast<u16>(std::min<u32>(dst_h, 0xFFFFu));
        for (u8 i = 0u; i < kMaxBlitDetachSlots; ++i) {
            if (blit_detach_slots[i].dst_w == w && blit_detach_slots[i].dst_h == h) {
                return blit_detach_slots[i].partial_detach_streak;
            }
        }
        return 0u;
    }
    bool AllBlitDetachSlotsBypassed() const noexcept {
        bool any = false;
        for (u8 i = 0u; i < kMaxBlitDetachSlots; ++i) {
            if (blit_detach_slots[i].dst_w == 0u) {
                continue;
            }
            any = true;
            if (blit_detach_slots[i].partial_detach_streak < 2u) {
                return false;
            }
        }
        return any;
    }
    void NoteBlitAwaitingFirstWrite(u32 dst_w, u32 dst_h) noexcept {
        const u8 idx = FindOrCreateBlitDetachSlot(dst_w, dst_h);
        blit_detach_slots[idx].awaiting_first_write = true;
        last_blit_detach_slot = idx;
    }
    void NoteFullClearWrite() noexcept {
        if (last_blit_detach_slot >= kMaxBlitDetachSlots) {
            return;
        }
        BlitDetachSlot& slot = blit_detach_slots[last_blit_detach_slot];
        if (!slot.awaiting_first_write) {
            return;
        }
        slot.awaiting_first_write = false;
        if (slot.partial_detach_streak > 0u) {
            if (slot.clean_clear_streak < 32u) {
                ++slot.clean_clear_streak;
            }
            if (slot.clean_clear_streak >= 16u) {
                slot.partial_detach_streak = 0u;
                slot.clean_clear_streak = 0u;
            }
        }
    }
    void NotePartialWrite() noexcept {
        if (last_blit_detach_slot >= kMaxBlitDetachSlots) {
            return;
        }
        BlitDetachSlot& slot = blit_detach_slots[last_blit_detach_slot];
        slot.awaiting_first_write = false;
        slot.clean_clear_streak = 0u;
    }
    void NotePartialDetach() noexcept {
        NotePartialWrite();
        if (last_blit_detach_slot >= kMaxBlitDetachSlots) {
            return;
        }
        BlitDetachSlot& slot = blit_detach_slots[last_blit_detach_slot];
        if (slot.partial_detach_streak < 16u) {
            ++slot.partial_detach_streak;
        }
    }
    void ResetAllBlitDetachStreaks() noexcept {
        blit_detach_slots.fill(BlitDetachSlot{});
        last_blit_detach_slot = 0xFFu;
    }
    std::string FormatBlitDetachSlots() const {
        std::string out = "[";
        bool first = true;
        for (u8 i = 0u; i < kMaxBlitDetachSlots; ++i) {
            const auto& sl = blit_detach_slots[i];
            if (sl.dst_w == 0u) {
                continue;
            }
            if (!first) {
                out += ';';
            }
            first = false;
            out += fmt::format("{}x{}:pds={},cln={},aw={}", static_cast<u32>(sl.dst_w),
                               static_cast<u32>(sl.dst_h),
                               static_cast<u32>(sl.partial_detach_streak),
                               static_cast<u32>(sl.clean_clear_streak),
                               sl.awaiting_first_write ? 1u : 0u);
        }
        out += ']';
        return out;
    }

#ifdef __OBJC__
    id<MTLTexture> Texture(Type type = Type::Current) const noexcept {
        const Type idx = (type == Type::Current) ? current : type;
        return handles[idx].Texture();
    }

    id<MTLTexture> SampleView(Type type = Type::Current) noexcept;
    id<MTLTexture> FramebufferView() noexcept {
        is_framebuffer = true;
        return Texture();
    }
    id<MTLTexture> CopyImageView() noexcept;
    id<MTLTexture> TrySwapFeedbackCopy(bool& swapped_out) noexcept;
    void UndoSwapFeedbackCopy() noexcept;
    id<MTLTexture> StencilView() noexcept;
    id<MTLTexture> RawStencilView() noexcept;
    id<MTLTexture> StorageView() noexcept;
    id<MTLTexture> ShadowRenderView() noexcept;
    id<MTLTexture> CustomNormalView() const noexcept { return handles[Type::Custom].Texture(); }
#endif

    void Upload(const VideoCore::BufferTextureCopy& upload, const VideoCore::StagingData& staging);
    void UploadCustom(const VideoCore::Material* material, u32 level);
    void Download(const VideoCore::BufferTextureCopy& download,
                  const VideoCore::StagingData& staging);
    void ScaleUp(u32 new_scale, u8 new_sample_count);

private:
    void EnsureBaseHandle();
    void BlitScale(const VideoCore::TextureBlit& blit, bool up_scale);
    void FlushPendingClearIfAny();

public:
    TextureRuntime& runtime;
    const Instance& instance;
    Scheduler& scheduler;
    FormatTraits traits;
    std::array<Handle, Type::Num> handles;
    Type current{Type::Base};
    bool is_framebuffer{false};
    bool is_storage{false};
    bool shader_storage{false};
    bool stencil_view_capable{false};
    bool is_memoryless{false};
    bool has_pending_clear{false};
    VideoCore::ClearValue pending_clear_value{};
    u32 pending_clear_w{0};
    u32 pending_clear_h{0};
    bool uniform_clear_valid{false};
    VideoCore::ClearValue uniform_clear_value{};
    // Virtual stencil plane (TBDR bandwidth win without losing depth fidelity).
    bool stencil_virtual{false};
    u8 stencil_value{0};
    u64 stencil_write_frame{0};
    // Series 13 async D24S8 pre-staged readback state.
    std::shared_ptr<TextureRuntime::PreStagedDepth> pre_staged_depth{};
    u64 last_pre_stage_tick{0};
    bool populated_by_copy{false};
    // Zero-copy deferred display-transfer blit + pinned ring slots.
    struct DeferredBlit {
        std::shared_ptr<TextureRuntime::PinnedTexture> pin;
        Common::Rectangle<u32> src_rect{};
        Common::Rectangle<u32> dst_rect{};
    };
    struct RingSlot {
        Handle handle;
        std::shared_ptr<TextureRuntime::PinnedTexture> pin;
        u32 gen{0};
        u64 last_used_frame{0};
    };
    std::shared_ptr<TextureRuntime::PinnedTexture> current_pin{};
    std::vector<RingSlot> ring_slots;
    u32 next_ring_gen{1};
    DeferredBlit deferred_blit{};
    bool registered_in_runtime{false};
    u64 last_used_frame{0};
    u64 last_slot_alloc_frame{0};
    u64 base_handle_last_used_frame{0};
    u64 copy_handle_last_used_frame{0};
    bool copy_view_dirty{true};
    bool copy_view_full_dirty{true};
    u32 copy_dirty_x0{0};
    u32 copy_dirty_y0{0};
    u32 copy_dirty_x1{0};
    u32 copy_dirty_y1{0};
    const void* copy_view_src_ptr{nullptr};
    u32 copy_view_gen{0};
    static constexpr u32 kMaxDepthPassSlots = 4u;
    u32 depth_pass_count_in_frame{0};
    bool depth_loaded_in_frame{false};
    u32 single_pass_clear_streak{0};
    bool last_depth_pass_was_full_clear{false};
    bool last_depth_pass_discarded{false};
    u8 last_depth_pass_slot{0xFFu};
    std::array<u32, kMaxDepthPassSlots> full_clear_dead_store_streak{};
    u64 last_full_clear_discard_frame{0};
    bool has_upper_pad_write{false};
    static constexpr u32 kMaxBlitDetachSlots = 4u;
    struct BlitDetachSlot {
        u16 dst_w{0};
        u16 dst_h{0};
        u8 partial_detach_streak{0};
        u8 clean_clear_streak{0};
        bool awaiting_first_write{false};
    };
    std::array<BlitDetachSlot, kMaxBlitDetachSlots> blit_detach_slots{};
    u8 last_blit_detach_slot{0xFFu};
    std::shared_ptr<TextureRuntime::PinnedTexture> partial_fallback_pin{};
    u32 partial_valid_w{0};
    u32 partial_valid_h{0};
    u64 last_identity_pin_frame{0};
    u32 identity_pin_detach_streak{0};
    u64 last_render_frame{~u64{0}};
    u32 render_frame_count{0};
    static constexpr u32 kMaxTrackedAlphaLevels = 12u;
    std::array<u8, kMaxTrackedAlphaLevels> level_min_alpha{};
    u16 level_min_alpha_known_mask{0};
    bool uploaded_alpha_valid{false};
};

class Framebuffer : public VideoCore::FramebufferParams {
public:
    explicit Framebuffer(TextureRuntime& runtime, const VideoCore::FramebufferParams& params,
                         Surface* color, Surface* depth_stencil);
    ~Framebuffer() = default;

    Framebuffer(const Framebuffer&) = delete;
    Framebuffer& operator=(const Framebuffer&) = delete;
    Framebuffer(Framebuffer&& other) noexcept = default;
    Framebuffer& operator=(Framebuffer&& other) noexcept = default;

    bool IsValid() const noexcept { return has_color || has_depth; }
    bool HasColor() const noexcept { return has_color; }
    bool HasDepth() const noexcept { return has_depth; }

    VideoCore::PixelFormat Format(VideoCore::SurfaceType type) const noexcept {
        return formats[Index(type)];
    }

    u32 ColorLevel() const noexcept { return color_level; }
    u32 DepthLevel() const noexcept { return depth_level; }
    u32 Scale() const noexcept { return res_scale; }
    u8 Samples() const noexcept { return sample_count; }
    u32 Width() const noexcept { return width; }
    u32 Height() const noexcept { return height; }

private:
    // Never cache raw Surface* pointers into RasterizerCache::slot_surfaces:
    // Common::SlotVector::Reserve() moves all Surfaces and delete[]s the old backing array
    // whenever capacity doubles! Resolve live Surfaces via FramebufferParams::color_id / depth_id.
    bool has_color{false};
    bool has_depth{false};
    std::array<VideoCore::PixelFormat, 2> formats{
        VideoCore::PixelFormat::Invalid,
        VideoCore::PixelFormat::Invalid,
    };
    u32 width{0};
    u32 height{0};
    u32 res_scale{1};
    u8 sample_count{1};
};

class Sampler {
public:
    Sampler(TextureRuntime& runtime, const VideoCore::SamplerParams& params);
    ~Sampler();

    Sampler(const Sampler&) = delete;
    Sampler& operator=(const Sampler&) = delete;
    Sampler(Sampler&& other) noexcept;
    Sampler& operator=(Sampler&& other) noexcept;

#ifdef __OBJC__
    id<MTLSamplerState> Handle() const noexcept { return sampler; }
#endif

private:
#ifdef __OBJC__
    id<MTLSamplerState> sampler{nil};
#else
    void* sampler{nullptr};
#endif
};

class DebugScope {
public:
    template <typename... T>
    explicit DebugScope(TextureRuntime&, Common::Vec4f, fmt::format_string<T...>, T...) {}
    explicit DebugScope(TextureRuntime&, Common::Vec4f, std::string_view) {}
    ~DebugScope() = default;
};

struct Traits {
    using Runtime = Metal::TextureRuntime;
    using Surface = Metal::Surface;
    using Sampler = Metal::Sampler;
    using Framebuffer = Metal::Framebuffer;
    using DebugScope = Metal::DebugScope;
};

using RasterizerCache = VideoCore::RasterizerCache<Traits>;

} // namespace Metal
