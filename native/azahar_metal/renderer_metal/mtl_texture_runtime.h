// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// Native Metal TextureRuntime, Surface, Sampler, Framebuffer, and RasterizerCache specialization.
// Exploits Apple Silicon TBDR (deferred tile clears, optional MTLStorageModeMemoryless depth)
// and Unified Memory (zero-copy MTLStorageModeShared upload/download ring buffers).

#pragma once

#include <array>
#include <span>
#include <string_view>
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
                MTLStorageMode storage_mode, std::string_view debug_name = {});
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

    bool SupportsCustomFormat(VideoCore::CustomPixelFormat pixel_format) const {
        return instance.GetTraits(pixel_format).transfer_support;
    }

    u64 GetResourceTick();
    u64 GetResourceFreeTick();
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

    void SetMemorylessDepthEnabled(bool enabled) noexcept { memoryless_depth_enabled = enabled; }
    bool IsMemorylessDepthEnabled() const noexcept {
        return memoryless_depth_enabled && instance.SupportsMemorylessTargets();
    }

    /// Releases retired Metal textures whose GPU timeline tick has completed.
    void ReleaseRetired();

#ifdef __OBJC__
    void RetireTexture(id<MTLTexture> tex);
#endif

private:
    void ClearTextureImmediate(Surface& surface, const VideoCore::TextureClear& clear);

    const Instance& instance;
    Scheduler& scheduler;
    RenderManager& renderpass_cache;
    BlitHelper blit_helper;
    StreamBuffer upload_buffer;
    StreamBuffer download_buffer;
    bool memoryless_depth_enabled{true};

#ifdef __OBJC__
    struct RetiredTexture {
        u64 tick;
        id<MTLTexture> texture;
    };
    std::vector<RetiredTexture> retired_textures;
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
    Surface(Surface&& other) noexcept = default;
    Surface& operator=(Surface&& other) noexcept = default;

    u32 GetWidth() const noexcept { return width; }
    u32 GetHeight() const noexcept { return height; }
    u32 GetResScale() const noexcept { return res_scale; }
    u32 GetInternalBytesPerPixel() const noexcept { return traits.native_bpp; }

    /// Pending TBDR tile clear fusion
    bool HasPendingClear() const noexcept { return has_pending_clear; }
    VideoCore::ClearValue ConsumePendingClear() noexcept {
        has_pending_clear = false;
        return pending_clear_value;
    }
    void SetPendingClear(const VideoCore::ClearValue& val) noexcept {
        has_pending_clear = true;
        pending_clear_value = val;
    }

    /// Materializes a memoryless surface to MTLStorageModePrivate if needed for reads/copies
    /// and flushes any pending deferred clear before non-renderpass operations.
    void EnsureMaterialized();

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
    id<MTLTexture> StencilView() noexcept;
    id<MTLTexture> StorageView() noexcept;
    id<MTLTexture> CustomNormalView() const noexcept { return handles[Type::Custom].Texture(); }
#endif

    void Upload(const VideoCore::BufferTextureCopy& upload, const VideoCore::StagingData& staging);
    void UploadCustom(const VideoCore::Material* material, u32 level);
    void Download(const VideoCore::BufferTextureCopy& download,
                  const VideoCore::StagingData& staging);
    void ScaleUp(u32 new_scale, u8 new_sample_count);

private:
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
    bool is_memoryless{false};
    bool has_pending_clear{false};
    VideoCore::ClearValue pending_clear_value{};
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

    bool IsValid() const noexcept { return color_surface != nullptr || depth_surface != nullptr; }

    VideoCore::PixelFormat Format(VideoCore::SurfaceType type) const noexcept {
        return formats[Index(type)];
    }

    Surface* ColorSurface() const noexcept { return color_surface; }
    Surface* DepthSurface() const noexcept { return depth_surface; }
    u32 ColorLevel() const noexcept { return color_level; }
    u32 DepthLevel() const noexcept { return depth_level; }
    u32 Scale() const noexcept { return res_scale; }
    u8 Samples() const noexcept { return sample_count; }
    u32 Width() const noexcept { return width; }
    u32 Height() const noexcept { return height; }

#ifdef __OBJC__
    id<MTLTexture> ColorTexture() const noexcept {
        return color_surface ? color_surface->Texture() : nil;
    }
    id<MTLTexture> DepthTexture() const noexcept {
        return depth_surface ? depth_surface->Texture() : nil;
    }
#endif

private:
    Surface* color_surface{nullptr};
    Surface* depth_surface{nullptr};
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
