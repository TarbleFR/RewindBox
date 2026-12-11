// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <cstring>

#include "common/alignment.h"
#include "common/assert.h"
#include "common/literals.h"
#include "common/logging/log.h"
#include "common/scope_exit.h"
#include "video_core/custom_textures/material.h"
#include "video_core/rasterizer_cache/pixel_format.h"
#include "video_core/rasterizer_cache/utils.h"
#include "video_core/renderer_metal/mtl_instance.h"
#include "video_core/renderer_metal/mtl_render_manager.h"
#include "video_core/renderer_metal/mtl_scheduler.h"
#include "video_core/renderer_metal/mtl_texture_runtime.h"
#include "video_core/renderer_metal/pica_to_mtl.h"

namespace Metal {

namespace {

using namespace Common::Literals;
using VideoCore::MapType;
using VideoCore::PixelFormat;
using VideoCore::SurfaceType;
using VideoCore::TextureType;

constexpr u64 UPLOAD_BUFFER_SIZE = 32_MiB;
constexpr u64 DOWNLOAD_BUFFER_SIZE = 16_MiB;

bool IsDepthFormat(MTLPixelFormat fmt) {
    return fmt == MTLPixelFormatDepth16Unorm || fmt == MTLPixelFormatDepth32Float ||
           fmt == MTLPixelFormatDepth32Float_Stencil8;
}

bool HasStencilFormat(MTLPixelFormat fmt) {
    return fmt == MTLPixelFormatDepth32Float_Stencil8;
}

bool IsPacked16Format(PixelFormat fmt) {
    return fmt == PixelFormat::RGBA4 || fmt == PixelFormat::RGB5A1 || fmt == PixelFormat::RGB565;
}

// Unpacks Azahar's interleaved D24S8 buffer into a float32 depth region followed by a u8 stencil
// region inside staging.mapped, returning the byte offset of the stencil plane.
u32 UnpackD24S8ToD32FS8(const VideoCore::StagingData& data) {
    const u32 num_pixels = data.size / 5;
    u32 depth_offset = 0;
    u32 stencil_offset = num_pixels * 4;
    const auto& mapped = data.mapped;
    for (u32 i = 0; i < num_pixels; ++i) {
        u8* ptr = mapped.data() + depth_offset;
        u32 d24s8 = 0;
        std::memcpy(&d24s8, ptr, 4);
        const f32 d32 = static_cast<f32>(d24s8 >> 8) / 16777215.0f;
        mapped[stencil_offset + i] = static_cast<u8>(d24s8 & 0xFFu);
        std::memcpy(ptr, &d32, 4);
        depth_offset += 4;
    }
    return stencil_offset;
}

} // namespace

// ============================================================================
// Handle
// ============================================================================

Handle::Handle(Handle&& other) noexcept
    : instance(other.instance), texture(other.texture), stencil_view(other.stencil_view),
      storage_view(other.storage_view), width(std::exchange(other.width, 0)),
      height(std::exchange(other.height, 0)), levels(std::exchange(other.levels, 0)),
      layers(std::exchange(other.layers, 0)) {
    other.texture = nil;
    other.stencil_view = nil;
    other.storage_view = nil;
}

Handle& Handle::operator=(Handle&& other) noexcept {
    if (this == &other) return *this;
    Destroy();
    texture = other.texture;
    stencil_view = other.stencil_view;
    storage_view = other.storage_view;
    width = std::exchange(other.width, 0);
    height = std::exchange(other.height, 0);
    levels = std::exchange(other.levels, 0);
    layers = std::exchange(other.layers, 0);
    other.texture = nil;
    other.stencil_view = nil;
    other.storage_view = nil;
    return *this;
}

void Handle::Create(u32 w, u32 h, u32 lvls, TextureType type, MTLPixelFormat format, u32 samples,
                    MTLTextureUsage usage, MTLStorageMode storage_mode,
                    std::string_view debug_name) {
    Destroy();
    @autoreleasepool {
        id<MTLDevice> dev = instance.GetDevice();
        if (!dev || w == 0 || h == 0 || format == MTLPixelFormatInvalid) {
            return;
        }
        const bool is_cube = (type == TextureType::CubeMap);
        MTLTextureDescriptor* desc = [[MTLTextureDescriptor alloc] init];
        if (samples > 1) {
            desc.textureType = MTLTextureType2DMultisample;
            desc.sampleCount = samples;
            desc.mipmapLevelCount = 1;
        } else {
            desc.textureType = is_cube ? MTLTextureTypeCube : MTLTextureType2D;
            desc.mipmapLevelCount = std::max<u32>(1u, lvls);
        }
        desc.pixelFormat = format;
        desc.width = std::min<u32>(w, instance.MaxTextureSize());
        desc.height = std::min<u32>(h, instance.MaxTextureSize());
        desc.storageMode = storage_mode;
        // Memoryless textures on iOS only allow RenderTarget usage.
        if (storage_mode == MTLStorageModeMemoryless) {
            desc.usage = MTLTextureUsageRenderTarget;
        } else {
            desc.usage = usage;
        }

        texture = [dev newTextureWithDescriptor:desc];
        if (!texture) {
            LOG_CRITICAL(Render, "Metal: failed allocating {}x{} texture fmt={}", w, h,
                         static_cast<u32>(format));
            return;
        }
        if (!debug_name.empty()) {
            texture.label = [[NSString alloc] initWithBytes:debug_name.data()
                                                     length:debug_name.size()
                                                   encoding:NSUTF8StringEncoding];
        }
        width = static_cast<u32>(texture.width);
        height = static_cast<u32>(texture.height);
        levels = static_cast<u32>(texture.mipmapLevelCount);
        layers = is_cube ? 6u : 1u;
    }
}

id<MTLTexture> Handle::StencilView() noexcept {
    if (!texture || !HasStencilFormat(texture.pixelFormat)) {
        return nil;
    }
    if (!stencil_view && texture.storageMode != MTLStorageModeMemoryless) {
        stencil_view = [texture newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
    }
    return stencil_view;
}

id<MTLTexture> Handle::StorageView() noexcept {
    if (!texture || texture.storageMode == MTLStorageModeMemoryless) {
        return nil;
    }
    if (!storage_view && texture.pixelFormat == MTLPixelFormatRGBA8Unorm) {
        storage_view = [texture newTextureViewWithPixelFormat:MTLPixelFormatR32Uint];
    }
    return storage_view ? storage_view : texture;
}

void Handle::Destroy() {
    @autoreleasepool {
        storage_view = nil;
        stencil_view = nil;
        texture = nil;
        width = 0;
        height = 0;
        levels = 0;
        layers = 0;
    }
}

// ============================================================================
// TextureRuntime
// ============================================================================

TextureRuntime::TextureRuntime(const Instance& instance_, Scheduler& scheduler_,
                               RenderManager& renderpass_cache_)
    : instance{instance_}, scheduler{scheduler_}, renderpass_cache{renderpass_cache_},
      blit_helper{instance_, scheduler_, renderpass_cache_},
      upload_buffer{instance_, scheduler_, UPLOAD_BUFFER_SIZE, BufferType::Upload},
      download_buffer{instance_, scheduler_, DOWNLOAD_BUFFER_SIZE, BufferType::Download} {}

TextureRuntime::~TextureRuntime() {
    Finish();
    @autoreleasepool {
        retired_textures.clear();
    }
}

u64 TextureRuntime::GetResourceTick() {
    return scheduler.CurrentTick();
}

u64 TextureRuntime::GetResourceFreeTick() {
    scheduler.GetMasterSemaphore()->Refresh();
    return scheduler.GetMasterSemaphore()->KnownGpuTick();
}

void TextureRuntime::Finish() {
    scheduler.Finish();
    ReleaseRetired();
}

void TextureRuntime::RetireTexture(id<MTLTexture> tex) {
    if (!tex) return;
    retired_textures.push_back(RetiredTexture{scheduler.CurrentTick(), tex});
}

void TextureRuntime::ReleaseRetired() {
    if (retired_textures.empty()) return;
    const u64 free_tick = GetResourceFreeTick();
    @autoreleasepool {
        auto it = std::remove_if(retired_textures.begin(), retired_textures.end(),
                                 [free_tick](const RetiredTexture& r) { return r.tick <= free_tick; });
        retired_textures.erase(it, retired_textures.end());
    }
}

VideoCore::StagingData TextureRuntime::FindStaging(u32 size, bool upload) {
    auto& buf = upload ? upload_buffer : download_buffer;
    auto [ptr, offset, _] = buf.Map(size, 16);
    return VideoCore::StagingData{
        .size = size,
        .offset = offset,
        .mapped = std::span<u8>{ptr, size},
    };
}

bool TextureRuntime::NeedsConversion(const Surface& surface) const {
    return surface.traits.needs_conversion;
}

bool TextureRuntime::ClearTexture(Surface& surface, const VideoCore::TextureClear& clear) {
    const u32 w = surface.GetScaledWidth();
    const u32 h = surface.GetScaledHeight();
    const bool full_surface = (clear.texture_level == 0 && clear.texture_layer == 0 &&
                               clear.texture_rect.left == 0 && clear.texture_rect.bottom == 0 &&
                               clear.texture_rect.right >= w && clear.texture_rect.top >= h);

    // Apple Silicon TBDR optimization: fuse full-surface clears into the next render pass's
    // MTLLoadActionClear, completely eliminating standalone clear passes & tile DRAM traffic!
    if (full_surface) {
        if (renderpass_cache.UsesSurface(&surface)) {
            renderpass_cache.EndRendering();
        }
        surface.SetPendingClear(clear.value);
        return true;
    }

    ClearTextureImmediate(surface, clear);
    return true;
}

void TextureRuntime::ClearTextureImmediate(Surface& surface, const VideoCore::TextureClear& clear) {
    surface.EnsureMaterialized();
    id<MTLTexture> tex = surface.Texture();
    if (!tex) return;

    renderpass_cache.EndRendering();

    @autoreleasepool {
        id<MTLCommandBuffer> cmd = scheduler.CommandBuffer();
        if (!cmd) return;

        MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
        if (surface.type == SurfaceType::Color || surface.type == SurfaceType::Texture) {
            rp.colorAttachments[0].texture = tex;
            rp.colorAttachments[0].level = clear.texture_level;
            rp.colorAttachments[0].slice = clear.texture_layer;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].clearColor =
                MTLClearColorMake(clear.value.color[0], clear.value.color[1],
                                  clear.value.color[2], clear.value.color[3]);
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        } else {
            rp.depthAttachment.texture = tex;
            rp.depthAttachment.level = clear.texture_level;
            rp.depthAttachment.slice = clear.texture_layer;
            rp.depthAttachment.loadAction = MTLLoadActionClear;
            rp.depthAttachment.clearDepth = clear.value.depth;
            rp.depthAttachment.storeAction = MTLStoreActionStore;
            if (HasStencilFormat(tex.pixelFormat)) {
                rp.stencilAttachment.texture = tex;
                rp.stencilAttachment.level = clear.texture_level;
                rp.stencilAttachment.slice = clear.texture_layer;
                rp.stencilAttachment.loadAction = MTLLoadActionClear;
                rp.stencilAttachment.clearStencil = clear.value.stencil;
                rp.stencilAttachment.storeAction = MTLStoreActionStore;
            }
        }

        id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
        enc.label = @"AzaharMetal.ClearPass";
        [enc endEncoding];
    }
}

bool TextureRuntime::CopyTextures(Surface& source, Surface& dest,
                                  std::span<const VideoCore::TextureCopy> copies) {
    source.EnsureMaterialized();
    dest.EnsureMaterialized();
    id<MTLTexture> src_tex = source.Texture();
    id<MTLTexture> dst_tex = dest.Texture();
    if (!src_tex || !dst_tex) return false;

    renderpass_cache.EndRendering();

    // If pixel formats differ, fall back to shader blit.
    if (src_tex.pixelFormat != dst_tex.pixelFormat) {
        for (const auto& copy : copies) {
            const VideoCore::TextureBlit blit{
                .src_level = copy.src_level,
                .dst_level = copy.dst_level,
                .src_layer = copy.src_layer,
                .dst_layer = copy.dst_layer,
                .src_rect = {copy.src_offset.x, copy.src_offset.y + copy.extent.height,
                             copy.src_offset.x + copy.extent.width, copy.src_offset.y},
                .dst_rect = {copy.dst_offset.x, copy.dst_offset.y + copy.extent.height,
                             copy.dst_offset.x + copy.extent.width, copy.dst_offset.y},
            };
            blit_helper.BlitTextures(source, dest, blit);
        }
        return true;
    }

    @autoreleasepool {
        id<MTLCommandBuffer> cmd = scheduler.CommandBuffer();
        if (!cmd) return false;
        id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
        blit.label = @"AzaharMetal.CopyTextures";
        for (const auto& copy : copies) {
            const u32 sw = std::max<u32>(1u, static_cast<u32>(src_tex.width) >> copy.src_level);
            const u32 sh = std::max<u32>(1u, static_cast<u32>(src_tex.height) >> copy.src_level);
            const u32 dw = std::max<u32>(1u, static_cast<u32>(dst_tex.width) >> copy.dst_level);
            const u32 dh = std::max<u32>(1u, static_cast<u32>(dst_tex.height) >> copy.dst_level);
            if (copy.src_offset.x >= sw || copy.src_offset.y >= sh ||
                copy.dst_offset.x >= dw || copy.dst_offset.y >= dh) {
                continue;
            }
            const u32 cw = std::min({copy.extent.width, sw - copy.src_offset.x,
                                     dw - copy.dst_offset.x});
            const u32 ch = std::min({copy.extent.height, sh - copy.src_offset.y,
                                     dh - copy.dst_offset.y});
            if (cw == 0 || ch == 0) continue;
            [blit copyFromTexture:src_tex
                      sourceSlice:copy.src_layer
                      sourceLevel:copy.src_level
                     sourceOrigin:MTLOriginMake(copy.src_offset.x, copy.src_offset.y, 0)
                       sourceSize:MTLSizeMake(cw, ch, 1)
                        toTexture:dst_tex
                 destinationSlice:copy.dst_layer
                 destinationLevel:copy.dst_level
                destinationOrigin:MTLOriginMake(copy.dst_offset.x, copy.dst_offset.y, 0)];
        }
        [blit endEncoding];
    }
    return true;
}

bool TextureRuntime::BlitTextures(Surface& source, Surface& dest,
                                  const VideoCore::TextureBlit& blit) {
    return blit_helper.BlitTextures(source, dest, blit);
}

bool TextureRuntime::Reinterpret(Surface& source, Surface& dest,
                                 const VideoCore::TextureCopy& copy) {
    if (source.pixel_format == PixelFormat::D24S8 && dest.pixel_format == PixelFormat::RGBA8) {
        return blit_helper.ConvertDS24S8ToRGBA8(source, dest, copy);
    }
    if (source.pixel_format == PixelFormat::RGBA8 && dest.pixel_format == PixelFormat::D24S8) {
        return blit_helper.ConvertRGBA8ToD24S8(source, dest, copy);
    }
    if (IsPacked16Format(source.pixel_format) && IsPacked16Format(dest.pixel_format)) {
        return blit_helper.ReinterpretPacked16(source, dest, copy);
    }
    return false;
}

void TextureRuntime::GenerateMipmaps(Surface& surface) {
    surface.EnsureMaterialized();
    id<MTLTexture> tex = surface.Texture();
    if (!tex || tex.mipmapLevelCount <= 1) return;
    if (VideoCore::IsCustomFormatCompressed(surface.custom_format)) return;
    blit_helper.GenerateMipmaps(tex);
}

// ============================================================================
// Surface
// ============================================================================

Surface::Surface(TextureRuntime& runtime_, const VideoCore::SurfaceParams& params,
                 const VideoCore::SurfaceFlagBits& initial_flag_bits)
    : SurfaceBase{params, initial_flag_bits}, runtime{runtime_}, instance{runtime_.GetInstance()},
      scheduler{runtime_.GetScheduler()}, traits{instance.GetTraits(pixel_format)},
      handles{Handle(instance), Handle(instance), Handle(instance), Handle(instance),
              Handle(instance)} {
    if (pixel_format == PixelFormat::Invalid || !traits.transfer_support) {
        return;
    }

    if (True(flags & VideoCore::SurfaceFlagBits::ShadowSource) &&
        traits.native != MTLPixelFormatRGBA8Unorm) {
        traits = instance.GetTraits(PixelFormat::RGBA8);
        traits.needs_conversion = true;
    }

    const MTLPixelFormat format = traits.native;
    const bool is_depth = IsDepthFormat(format);
    MTLTextureUsage usage = MTLTextureUsageShaderRead;
    if (traits.attachment_support || !is_depth) {
        usage |= MTLTextureUsageRenderTarget;
    }
    if (format == MTLPixelFormatRGBA8Unorm) {
        usage |= MTLTextureUsagePixelFormatView | MTLTextureUsageShaderWrite;
    } else if (HasStencilFormat(format)) {
        usage |= MTLTextureUsagePixelFormatView;
    }

    // Create base (1x) texture with Private storage
    handles[Type::Base].Create(width, height, levels, texture_type, format, 1, usage,
                               MTLStorageModePrivate);

    // Create scaled texture if resolution scale > 1x.
    // Note: transient depth buffers can start as MTLStorageModeMemoryless if enabled and later
    // materialize to MTLStorageModePrivate on first copy/download/sample!
    if (res_scale != 1) {
        const bool can_use_memoryless = is_depth && runtime.IsMemorylessDepthEnabled() &&
                                        texture_type == TextureType::Texture2D && levels == 1;
        const MTLStorageMode storage =
            can_use_memoryless ? MTLStorageModeMemoryless : MTLStorageModePrivate;
        handles[Type::Scaled].Create(GetScaledWidth(), GetScaledHeight(), levels, texture_type,
                                     format, 1, usage, storage);
        is_memoryless = can_use_memoryless;
        if (can_use_memoryless) {
            instance.Metrics().memoryless_depth_active.store(true, std::memory_order_relaxed);
        }
    }

    current = (res_scale != 1) ? Type::Scaled : Type::Base;
}

Surface::Surface(TextureRuntime& runtime_, const VideoCore::SurfaceBase& surface,
                 const VideoCore::Material* mat)
    : SurfaceBase{surface}, runtime{runtime_}, instance{runtime_.GetInstance()},
      scheduler{runtime_.GetScheduler()}, traits{instance.GetTraits(mat->format)},
      handles{Handle(instance), Handle(instance), Handle(instance), Handle(instance),
              Handle(instance)} {
    if (!traits.transfer_support || !mat) {
        return;
    }
    const MTLPixelFormat format = traits.native;
    const MTLTextureUsage usage = MTLTextureUsageShaderRead;
    handles[Type::Base].Create(mat->width, mat->height, levels, texture_type, format, 1, usage,
                               MTLStorageModePrivate);
    if (mat->Map(MapType::Normal)) {
        handles[Type::Custom].Create(mat->width, mat->height, levels, texture_type, format, 1,
                                     usage, MTLStorageModePrivate);
    }
    current = Type::Base;
}

Surface::~Surface() {
    for (auto& h : handles) {
        if (id<MTLTexture> tex = h.Texture()) {
            runtime.RetireTexture(tex);
        }
    }
}

void Surface::FlushPendingClearIfAny() {
    if (!has_pending_clear) return;
    const auto cv = ConsumePendingClear();
    const VideoCore::TextureClear tc{
        .texture_level = 0,
        .texture_layer = 0,
        .texture_rect = GetScaledRect(),
        .value = cv,
    };
    runtime.ClearTextureImmediate(*this, tc);
}

void Surface::EnsureMaterialized() {
    if (is_memoryless && current == Type::Scaled) {
        runtime.renderpass_cache.EndRendering();
        const MTLPixelFormat format = traits.native;
        MTLTextureUsage usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        if (HasStencilFormat(format)) {
            usage |= MTLTextureUsagePixelFormatView;
        }
        if (id<MTLTexture> old = handles[Type::Scaled].Texture()) {
            runtime.RetireTexture(old);
        }
        handles[Type::Scaled].Create(GetScaledWidth(), GetScaledHeight(), levels, texture_type,
                                     format, 1, usage, MTLStorageModePrivate);
        is_memoryless = false;
        if (!has_pending_clear) {
            VideoCore::ClearValue init_clear{};
            init_clear.depth = 1.0f;
            init_clear.stencil = 0;
            SetPendingClear(init_clear);
        }
    }
    FlushPendingClearIfAny();
}

id<MTLTexture> Surface::SampleView(Type type) noexcept {
    EnsureMaterialized();
    return Texture(type);
}

id<MTLTexture> Surface::StencilView() noexcept {
    EnsureMaterialized();
    return handles[current].StencilView();
}

id<MTLTexture> Surface::StorageView() noexcept {
    EnsureMaterialized();
    is_storage = true;
    return handles[current].StorageView();
}

id<MTLTexture> Surface::CopyImageView() noexcept {
    EnsureMaterialized();
    id<MTLTexture> src = Texture();
    if (!src) return nil;

    if (!handles[Type::Copy] || handles[Type::Copy].width != src.width ||
        handles[Type::Copy].height != src.height) {
        if (id<MTLTexture> old = handles[Type::Copy].Texture()) {
            runtime.RetireTexture(old);
        }
        handles[Type::Copy].Create(static_cast<u32>(src.width), static_cast<u32>(src.height),
                                   static_cast<u32>(src.mipmapLevelCount), texture_type,
                                   src.pixelFormat, 1,
                                   MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget,
                                   MTLStorageModePrivate);
    }

    id<MTLTexture> dst = handles[Type::Copy].Texture();
    runtime.renderpass_cache.EndRendering();
    @autoreleasepool {
        id<MTLCommandBuffer> cmd = scheduler.CommandBuffer();
        if (cmd && dst) {
            id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
            blit.label = @"AzaharMetal.FeedbackCopy";
            [blit copyFromTexture:src
                      sourceSlice:0
                      sourceLevel:0
                     sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(src.width, src.height, 1)
                        toTexture:dst
                 destinationSlice:0
                 destinationLevel:0
                destinationOrigin:MTLOriginMake(0, 0, 0)];
            [blit endEncoding];
        }
    }
    return dst;
}

void Surface::BlitScale(const VideoCore::TextureBlit& blit, bool up_scale) {
    if (is_memoryless) {
        EnsureMaterialized();
    }
    Handle& src_handle = handles[up_scale ? Type::Base : Type::Scaled];
    Handle& dst_handle = handles[up_scale ? Type::Scaled : Type::Base];
    id<MTLTexture> src = src_handle.Texture();
    id<MTLTexture> dst = dst_handle.Texture();
    if (!src || !dst) return;
    if (IsDepthFormat(src.pixelFormat)) {
        runtime.blit_helper.BlitDepthStencilRaw(src, src_handle.StencilView(), dst, blit);
    } else {
        runtime.blit_helper.BlitColorTexture(src, blit.src_level, blit.src_layer, dst,
                                             blit.dst_level, blit.dst_layer, blit, true, 0);
    }
}

void Surface::Upload(const VideoCore::BufferTextureCopy& upload,
                     const VideoCore::StagingData& staging) {
    SCOPE_EXIT({ runtime.upload_buffer.Commit(staging.size); });

    EnsureMaterialized();
    id<MTLTexture> dst = handles[Type::Base].Texture();
    if (!dst) return;

    runtime.renderpass_cache.EndRendering();

    if (upload.texture_level >= dst.mipmapLevelCount) return;

    const auto& rect = upload.texture_rect;
    const u32 mip_w = std::max<u32>(1u, static_cast<u32>(dst.width) >> upload.texture_level);
    const u32 mip_h = std::max<u32>(1u, static_cast<u32>(dst.height) >> upload.texture_level);
    if (rect.left >= mip_w || rect.bottom >= mip_h) return;
    const u32 src_row_pixels = rect.GetWidth();
    const u32 rw = std::min<u32>(src_row_pixels, mip_w - rect.left);
    const u32 rh = std::min<u32>(rect.GetHeight(), mip_h - rect.bottom);
    if (rw == 0 || rh == 0) return;

    @autoreleasepool {
        id<MTLCommandBuffer> cmd = scheduler.CommandBuffer();
        if (!cmd) return;

        if (pixel_format == PixelFormat::D24S8) {
            const u64 required_bytes = static_cast<u64>(src_row_pixels) * rect.GetHeight() * 5u;
            if (staging.size < required_bytes) {
                return;
            }
            const u32 stencil_rel = UnpackD24S8ToD32FS8(staging);
            id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
            blit.label = @"AzaharMetal.Upload";
            [blit copyFromBuffer:runtime.upload_buffer.Handle()
                    sourceOffset:upload.buffer_offset
               sourceBytesPerRow:src_row_pixels * 4u
             sourceBytesPerImage:src_row_pixels * rect.GetHeight() * 4u
                      sourceSize:MTLSizeMake(rw, rh, 1)
                       toTexture:dst
                destinationSlice:0
                destinationLevel:upload.texture_level
               destinationOrigin:MTLOriginMake(rect.left, rect.bottom, 0)
                         options:MTLBlitOptionDepthFromDepthStencil];
            [blit copyFromBuffer:runtime.upload_buffer.Handle()
                    sourceOffset:upload.buffer_offset + stencil_rel
               sourceBytesPerRow:src_row_pixels
             sourceBytesPerImage:src_row_pixels * rect.GetHeight()
                      sourceSize:MTLSizeMake(rw, rh, 1)
                       toTexture:dst
                destinationSlice:0
                destinationLevel:upload.texture_level
               destinationOrigin:MTLOriginMake(rect.left, rect.bottom, 0)
                         options:MTLBlitOptionStencilFromDepthStencil];
            [blit endEncoding];
        } else {
            const u32 bpp = GetInternalBytesPerPixel();
            const u64 required_bytes = static_cast<u64>(src_row_pixels) * rh * bpp;
            if (staging.size < required_bytes) {
                return;
            }
            id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
            blit.label = @"AzaharMetal.Upload";
            [blit copyFromBuffer:runtime.upload_buffer.Handle()
                    sourceOffset:upload.buffer_offset
               sourceBytesPerRow:src_row_pixels * bpp
             sourceBytesPerImage:src_row_pixels * rh * bpp
                      sourceSize:MTLSizeMake(rw, rh, 1)
                       toTexture:dst
                destinationSlice:0
                destinationLevel:upload.texture_level
               destinationOrigin:MTLOriginMake(rect.left, rect.bottom, 0)];
            [blit endEncoding];
        }
    }

    if (res_scale != 1 && handles[Type::Scaled].Texture()) {
        const VideoCore::TextureBlit blit_info{
            .src_level = upload.texture_level,
            .dst_level = upload.texture_level,
            .src_layer = 0,
            .dst_layer = 0,
            .src_rect = rect,
            .dst_rect = rect * res_scale,
        };
        BlitScale(blit_info, true);
    }
}

void Surface::UploadCustom(const VideoCore::Material* material, u32 level) {
    if (!material) return;
    const auto* color = material->textures[static_cast<u32>(MapType::Color)];
    if (!color) return;

    runtime.renderpass_cache.EndRendering();

    auto do_upload = [&](Type type, const VideoCore::CustomTexture* tex) {
        id<MTLTexture> dst = handles[type].Texture();
        if (!dst || !tex || tex->data.empty()) return;

        const u32 w = std::max<u32>(1u, tex->width >> level);
        const u32 h = std::max<u32>(1u, tex->height >> level);
        const u32 sz = static_cast<u32>(tex->data.size());
        auto [ptr, offset, _] = runtime.upload_buffer.Map(sz, 16);
        std::memcpy(ptr, tex->data.data(), sz);
        runtime.upload_buffer.Commit(sz);

        @autoreleasepool {
            id<MTLCommandBuffer> cmd = scheduler.CommandBuffer();
            if (!cmd) return;
            id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
            blit.label = @"AzaharMetal.UploadCustom";
            const u32 bytes_per_row = (h > 0) ? (sz / h) : sz;
            [blit copyFromBuffer:runtime.upload_buffer.Handle()
                    sourceOffset:offset
               sourceBytesPerRow:bytes_per_row
             sourceBytesPerImage:sz
                      sourceSize:MTLSizeMake(w, h, 1)
                       toTexture:dst
                destinationSlice:0
                destinationLevel:level
               destinationOrigin:MTLOriginMake(0, 0, 0)];
            [blit endEncoding];
        }
    };

    do_upload(Type::Base, color);
    if (const auto* normal = material->textures[static_cast<u32>(MapType::Normal)]) {
        do_upload(Type::Custom, normal);
    }
}

void Surface::Download(const VideoCore::BufferTextureCopy& download,
                       const VideoCore::StagingData& staging) {
    SCOPE_EXIT({
        scheduler.Finish();
        runtime.download_buffer.Commit(staging.size);
    });

    EnsureMaterialized();
    runtime.renderpass_cache.EndRendering();

    if (pixel_format == PixelFormat::D24S8) {
        runtime.blit_helper.DepthToBuffer(*this, runtime.download_buffer.Handle(),
                                          download.buffer_offset, download);
        return;
    }

    if (res_scale != 1 && handles[Type::Scaled].Texture()) {
        const VideoCore::TextureBlit blit_info{
            .src_level = download.texture_level,
            .dst_level = download.texture_level,
            .src_layer = 0,
            .dst_layer = 0,
            .src_rect = download.texture_rect * res_scale,
            .dst_rect = download.texture_rect,
        };
        BlitScale(blit_info, false);
    }

    id<MTLTexture> src = handles[Type::Base].Texture();
    if (!src || download.texture_level >= src.mipmapLevelCount) return;
    const auto& rect = download.texture_rect;
    const u32 mip_w = std::max<u32>(1u, static_cast<u32>(src.width) >> download.texture_level);
    const u32 mip_h = std::max<u32>(1u, static_cast<u32>(src.height) >> download.texture_level);
    if (rect.left >= mip_w || rect.bottom >= mip_h) return;
    const u32 dst_row_pixels = rect.GetWidth();
    const u32 rw = std::min<u32>(dst_row_pixels, mip_w - rect.left);
    const u32 rh = std::min<u32>(rect.GetHeight(), mip_h - rect.bottom);
    if (rw == 0 || rh == 0) return;

    const u32 bpp = GetInternalBytesPerPixel();
    if (staging.size < static_cast<u64>(dst_row_pixels) * rh * bpp) return;

    @autoreleasepool {
        id<MTLCommandBuffer> cmd = scheduler.CommandBuffer();
        if (!cmd) return;
        id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
        blit.label = @"AzaharMetal.Download";
        [blit copyFromTexture:src
                  sourceSlice:0
                  sourceLevel:download.texture_level
                 sourceOrigin:MTLOriginMake(rect.left, rect.bottom, 0)
                   sourceSize:MTLSizeMake(rw, rh, 1)
                     toBuffer:runtime.download_buffer.Handle()
            destinationOffset:download.buffer_offset
       destinationBytesPerRow:dst_row_pixels * bpp
     destinationBytesPerImage:dst_row_pixels * rh * bpp];
        [blit endEncoding];
    }
}

void Surface::ScaleUp(u32 new_scale, u8) {
    if (res_scale == new_scale) return;
    EnsureMaterialized();

    const u32 old_scale = res_scale;
    res_scale = new_scale;
    if (new_scale == 1) {
        current = Type::Base;
        return;
    }

    const MTLPixelFormat format = traits.native;
    MTLTextureUsage usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    if (format == MTLPixelFormatRGBA8Unorm || HasStencilFormat(format)) {
        usage |= MTLTextureUsagePixelFormatView;
    }
    if (format == MTLPixelFormatRGBA8Unorm) {
        usage |= MTLTextureUsageShaderWrite;
    }

    if (id<MTLTexture> old = handles[Type::Scaled].Texture()) {
        runtime.RetireTexture(old);
    }
    handles[Type::Scaled].Create(GetScaledWidth(), GetScaledHeight(), levels, texture_type, format,
                                 1, usage, MTLStorageModePrivate);
    is_memoryless = false;

    const VideoCore::TextureBlit blit_info{
        .src_level = 0,
        .dst_level = 0,
        .src_layer = 0,
        .dst_layer = 0,
        .src_rect = {0, height, width, 0},
        .dst_rect = {0, GetScaledHeight(), GetScaledWidth(), 0},
    };
    if (old_scale == 1) {
        BlitScale(blit_info, true);
    }
    current = Type::Scaled;
}

// ============================================================================
// Framebuffer
// ============================================================================

Framebuffer::Framebuffer(TextureRuntime&, const VideoCore::FramebufferParams& params,
                         Surface* color, Surface* depth_stencil)
    : VideoCore::FramebufferParams{params}, color_surface{color}, depth_surface{depth_stencil} {
    if (color) {
        formats[Index(SurfaceType::Color)] = color->pixel_format;
        width = color->GetScaledWidth();
        height = color->GetScaledHeight();
        res_scale = color->res_scale;
    }
    if (depth_stencil) {
        formats[Index(SurfaceType::Depth)] = depth_stencil->pixel_format;
        if (width == 0) {
            width = depth_stencil->GetScaledWidth();
            height = depth_stencil->GetScaledHeight();
            res_scale = depth_stencil->res_scale;
        }
    }
    sample_count = 1;
}

// ============================================================================
// Sampler
// ============================================================================

Sampler::Sampler(TextureRuntime& runtime, const VideoCore::SamplerParams& params) {
    @autoreleasepool {
        id<MTLDevice> dev = runtime.GetInstance().GetDevice();
        if (!dev) return;

        MTLSamplerDescriptor* desc = [[MTLSamplerDescriptor alloc] init];
        desc.magFilter = PicaToMTL::TextureFilterMode(params.mag_filter);
        desc.minFilter = PicaToMTL::TextureFilterMode(params.min_filter);
        desc.mipFilter = PicaToMTL::TextureMipFilterMode(params.mip_filter);
        desc.sAddressMode = PicaToMTL::WrapMode(params.wrap_s);
        desc.tAddressMode = PicaToMTL::WrapMode(params.wrap_t);
        desc.rAddressMode = MTLSamplerAddressModeClampToEdge;
        const f32 lod_min = std::max(0.0f, static_cast<f32>(params.lod_min));
        const f32 lod_max = std::max(lod_min, static_cast<f32>(params.lod_max));
        desc.lodMinClamp = lod_min;
        desc.lodMaxClamp = lod_max;
        desc.normalizedCoordinates = YES;
        desc.maxAnisotropy = 1;
        sampler = [dev newSamplerStateWithDescriptor:desc];
    }
}

Sampler::~Sampler() {
    @autoreleasepool {
        sampler = nil;
    }
}

Sampler::Sampler(Sampler&& other) noexcept : sampler(other.sampler) {
    other.sampler = nil;
}

Sampler& Sampler::operator=(Sampler&& other) noexcept {
    if (this == &other) return *this;
    @autoreleasepool {
        sampler = other.sampler;
        other.sampler = nil;
    }
    return *this;
}

} // namespace Metal
