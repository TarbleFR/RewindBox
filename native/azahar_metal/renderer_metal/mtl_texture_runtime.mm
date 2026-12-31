// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>

#include <fmt/format.h>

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

constexpr u64 UPLOAD_BUFFER_SIZE = 24_MiB;
constexpr u64 DOWNLOAD_BUFFER_SIZE = 4_MiB;

bool IsDepthFormat(MTLPixelFormat fmt) {
    return fmt == MTLPixelFormatDepth16Unorm || fmt == MTLPixelFormatDepth32Float ||
           fmt == MTLPixelFormatDepth32Float_Stencil8;
}

constexpr bool IsDiagMainTarget(u32 w, u32 h) noexcept {
    return (w == 256u && (h == 416u || h == 512u)) ||
           (w == 240u && (h == 400u || h == 320u));
}

bool HasStencilFormat(MTLPixelFormat fmt) {
    return fmt == MTLPixelFormatDepth32Float_Stencil8;
}

bool IsPacked16Format(PixelFormat fmt) {
    return fmt == PixelFormat::RGBA4 || fmt == PixelFormat::RGB5A1 || fmt == PixelFormat::RGB565;
}

u64 StorageHintKey(PAddr addr, u32 width, u32 height) noexcept {
    return (static_cast<u64>(addr) << 32) ^ (static_cast<u64>(width) << 16) ^
           static_cast<u64>(height);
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
      layers(std::exchange(other.layers, 0)),
      outer_pad_clear_valid(std::exchange(other.outer_pad_clear_valid, false)),
      outer_pad_is_depth(std::exchange(other.outer_pad_is_depth, false)),
      outer_pad_has_stencil(std::exchange(other.outer_pad_has_stencil, false)),
      outer_pad_clear_stencil(std::exchange(other.outer_pad_clear_stencil, 0u)),
      outer_pad_clear_depth(std::exchange(other.outer_pad_clear_depth, 1.0f)),
      outer_pad_clear_color(other.outer_pad_clear_color),
      outer_pad_dirty_w(std::exchange(other.outer_pad_dirty_w, 0u)),
      outer_pad_dirty_h(std::exchange(other.outer_pad_dirty_h, 0u)) {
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
    outer_pad_clear_valid = std::exchange(other.outer_pad_clear_valid, false);
    outer_pad_is_depth = std::exchange(other.outer_pad_is_depth, false);
    outer_pad_has_stencil = std::exchange(other.outer_pad_has_stencil, false);
    outer_pad_clear_stencil = std::exchange(other.outer_pad_clear_stencil, 0u);
    outer_pad_clear_depth = std::exchange(other.outer_pad_clear_depth, 1.0f);
    outer_pad_clear_color = other.outer_pad_clear_color;
    outer_pad_dirty_w = std::exchange(other.outer_pad_dirty_w, 0u);
    outer_pad_dirty_h = std::exchange(other.outer_pad_dirty_h, 0u);
    other.texture = nil;
    other.stencil_view = nil;
    other.storage_view = nil;
    return *this;
}

void Handle::Create(u32 w, u32 h, u32 lvls, TextureType type, MTLPixelFormat format, u32 samples,
                    MTLTextureUsage usage, MTLStorageMode storage_mode,
                    std::string_view debug_name, TexAllocSite alloc_site,
                    TextureRuntime* recycle_pool) {
    Destroy();
    @autoreleasepool {
        id<MTLDevice> dev = instance.GetDevice();
        if (!dev || w == 0 || h == 0 || format == MTLPixelFormatInvalid) {
            return;
        }
        const bool is_cube = (type == TextureType::CubeMap);
        const u32 max_dim = instance.MaxTextureSize();
        u32 cw = std::min<u32>(w, max_dim);
        u32 ch = std::min<u32>(h, max_dim);
        if (is_cube) {
            const u32 side = std::min(cw, ch);
            cw = side;
            ch = side;
        }
        u32 max_mips = 1u;
        for (u32 m = std::max(cw, ch); m > 1u; m >>= 1u) {
            ++max_mips;
        }
        const u32 mip_count = (samples > 1) ? 1u : std::clamp<u32>(lvls, 1u, max_mips);
        const MTLTextureUsage final_usage =
            (storage_mode == MTLStorageModeMemoryless) ? MTLTextureUsageRenderTarget : usage;

        // Fast path: reuse an already-resident, GPU-completed MTLStorageModePrivate 2D texture
        // from TextureRuntime's bounded recycle pool with zero Metal allocation and zero
        // MTLResidencySet commit (`fl_res = 0`). Ownership of the residency refcount transfers.
        if (recycle_pool != nullptr && storage_mode == MTLStorageModePrivate && samples == 1 &&
            !is_cube) {
            if (id<MTLTexture> recycled = recycle_pool->AcquireRecycledTexture(
                    cw, ch, mip_count, MTLTextureType2D, format, samples, final_usage)) {
                texture = recycled;
                if (!debug_name.empty()) {
                    texture.label = [[NSString alloc] initWithBytes:debug_name.data()
                                                             length:debug_name.size()
                                                           encoding:NSUTF8StringEncoding];
                }
                width = static_cast<u32>(texture.width);
                height = static_cast<u32>(texture.height);
                levels = static_cast<u32>(texture.mipmapLevelCount);
                layers = 1u;
                return;
            }
        }

        MTLTextureDescriptor* desc = [[MTLTextureDescriptor alloc] init];
        if (samples > 1) {
            desc.textureType = MTLTextureType2DMultisample;
            desc.sampleCount = samples;
            desc.mipmapLevelCount = 1;
        } else {
            desc.textureType = is_cube ? MTLTextureTypeCube : MTLTextureType2D;
            desc.mipmapLevelCount = mip_count;
        }
        desc.pixelFormat = format;
        desc.width = cw;
        desc.height = ch;
        desc.storageMode = storage_mode;
        // Memoryless textures on iOS only allow RenderTarget usage.
        desc.usage = final_usage;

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
        outer_pad_clear_valid = false;
        outer_pad_is_depth = false;
        outer_pad_has_stencil = false;
        outer_pad_clear_stencil = 0u;
        outer_pad_dirty_w = 0u;
        outer_pad_dirty_h = 0u;
        if (storage_mode != MTLStorageModeMemoryless) {
            instance.RegisterAllocation(texture);
            instance.Metrics().RecordTexAlloc(alloc_site, static_cast<u64>(texture.allocatedSize),
                                              width, height);
        }
    }
}

id<MTLTexture> Handle::StencilView() noexcept {
    if (!texture || !HasStencilFormat(texture.pixelFormat)) {
        return nil;
    }
    if (!stencil_view && texture.storageMode != MTLStorageModeMemoryless &&
        (texture.usage & MTLTextureUsagePixelFormatView) != 0) {
        stencil_view = [texture newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
        instance.RegisterAllocation(stencil_view);
    }
    return stencil_view;
}

id<MTLTexture> Handle::StorageView() noexcept {
    if (!texture || texture.storageMode == MTLStorageModeMemoryless) {
        return nil;
    }
    if (!storage_view && texture.pixelFormat == MTLPixelFormatRGBA8Unorm &&
        (texture.usage & MTLTextureUsagePixelFormatView) != 0) {
        if (texture.textureType == MTLTextureTypeCube) {
            storage_view =
                [texture newTextureViewWithPixelFormat:MTLPixelFormatR32Uint
                                           textureType:MTLTextureType2DArray
                                                levels:NSMakeRange(0, texture.mipmapLevelCount)
                                                slices:NSMakeRange(0, 6)];
        } else {
            storage_view = [texture newTextureViewWithPixelFormat:MTLPixelFormatR32Uint];
        }
        if (storage_view) {
            instance.RegisterAllocation(storage_view);
        }
    }
    return storage_view ? storage_view : texture;
}

void Handle::Destroy() {
    @autoreleasepool {
        if (storage_view) {
            instance.UnregisterAllocation(storage_view);
            storage_view = nil;
        }
        if (stencil_view) {
            instance.UnregisterAllocation(stencil_view);
            stencil_view = nil;
        }
        if (texture) {
            if (texture.storageMode != MTLStorageModeMemoryless) {
                instance.UnregisterAllocation(texture);
            }
            texture = nil;
        }
        width = 0;
        height = 0;
        levels = 0;
        layers = 0;
        outer_pad_clear_valid = false;
        outer_pad_is_depth = false;
        outer_pad_has_stencil = false;
        outer_pad_clear_stencil = 0u;
        outer_pad_dirty_w = 0u;
        outer_pad_dirty_h = 0u;
    }
}

// ============================================================================
// TextureRuntime
// ============================================================================

TextureRuntime::TextureRuntime(const Instance& instance_, Scheduler& scheduler_,
                               RenderManager& renderpass_cache_)
    : instance{instance_}, scheduler{scheduler_}, renderpass_cache{renderpass_cache_},
      blit_helper{instance_, scheduler_, renderpass_cache_},
      upload_buffer{instance_, scheduler_, UPLOAD_BUFFER_SIZE, BufferType::Upload,
                    StreamBufId::Upload},
      download_buffer{instance_, scheduler_, DOWNLOAD_BUFFER_SIZE, BufferType::Download,
                      StreamBufId::Download} {
    renderpass_cache.RegisterOnEndRendering([this]() {
        id<MTLTexture> closed_depth = renderpass_cache.ConsumeLastClosedDepthTexture();
        ExecutePendingDeferredDepthCopies();
        OnDepthPassEnded(closed_depth);
    });
    @autoreleasepool {
        if (id<MTLDevice> dev = instance.GetDevice()) {
            pre_stage_buffer = [dev newBufferWithLength:PRE_STAGE_SLOTS * PRE_STAGE_SLOT_SIZE
                                                options:MTLResourceStorageModeShared];
            if (pre_stage_buffer) {
                pre_stage_buffer.label = @"AzaharMetal.D24S8PreStageRing";
                pre_stage_mapped = static_cast<u8*>([pre_stage_buffer contents]);
                instance.RegisterAllocation(pre_stage_buffer);
            }
        }
    }
}

TextureRuntime::~TextureRuntime() {
    renderpass_cache.RegisterOnEndRendering({});
    FlushDeferredDepthCopies();
    Finish();
    ClearPipelinedD24S8Probes();
    for (Surface* s : live_surfaces) {
        if (s) {
            s->registered_in_runtime = false;
        }
    }
    live_surfaces.clear();
    @autoreleasepool {
        pending_depth_copies.clear();
        if (pre_stage_buffer) {
            instance.UnregisterAllocation(pre_stage_buffer);
            pre_stage_buffer = nil;
        }
        pre_stage_mapped = nullptr;
        for (const auto& r : retired_textures) {
            if (r.texture && r.texture.storageMode != MTLStorageModeMemoryless) {
                instance.UnregisterAllocation(r.texture);
            }
        }
        retired_textures.clear();
        PurgeRecycledTextures(true);
        instance.MaintainResidencySets(true);
    }
}

bool TextureRuntime::CanPreStageD24S8(const Surface& dest) const noexcept {
    return pre_stage_buffer != nil && pre_stage_mapped != nullptr && !dest.IsCustom() &&
           dest.levels == 1 && dest.texture_type == TextureType::Texture2D &&
           dest.pixel_format == PixelFormat::D24S8 && dest.sample_count == 1 && dest.width >= 1 &&
           dest.height >= 1 && dest.width <= 512 && dest.height <= 512 &&
           static_cast<u64>(dest.width) * static_cast<u64>(dest.height) * 4ULL <=
               PRE_STAGE_SLOT_SIZE;
}

bool TextureRuntime::CanPreStageD24S8Rect(const Surface& surf,
                                          const Common::Rectangle<u32>& rect) const noexcept {
    if (pre_stage_buffer == nil || pre_stage_mapped == nullptr || surf.IsCustom() ||
        surf.levels != 1 || surf.texture_type != TextureType::Texture2D ||
        surf.pixel_format != PixelFormat::D24S8 || surf.sample_count != 1) {
        return false;
    }
    if (rect.right <= rect.left || rect.top <= rect.bottom || rect.right > surf.width ||
        rect.top > surf.height) {
        return false;
    }
    const u64 rw = rect.GetWidth();
    const u64 rh = rect.GetHeight();
    return rw * rh * 4ULL <= PRE_STAGE_SLOT_SIZE;
}

TextureRuntime::LearnedD24S8Readback* TextureRuntime::FindLearnedD24S8(PAddr addr) noexcept {
    if (addr == 0) {
        return nullptr;
    }
    for (u32 i = 0; i < learned_d24s8_count; ++i) {
        if (learned_d24s8_readbacks[i].addr == addr) {
            return &learned_d24s8_readbacks[i];
        }
    }
    return nullptr;
}

TextureRuntime::LearnedDirectD24S8Readback* TextureRuntime::FindLearnedDirectD24S8(
    PAddr addr) noexcept {
    if (addr == 0) {
        return nullptr;
    }
    for (u32 i = 0; i < learned_direct_d24s8_count; ++i) {
        if (learned_direct_d24s8_readbacks[i].addr == addr) {
            return &learned_direct_d24s8_readbacks[i];
        }
    }
    return nullptr;
}

void TextureRuntime::LearnD24S8Readback(PAddr addr, bool needs_early_flush) noexcept {
    if (addr == 0) {
        return;
    }
    if (auto* existing = FindLearnedD24S8(addr)) {
        if (needs_early_flush) {
            existing->needs_early_flush = true;
        }
        return;
    }
    const LearnedD24S8Readback entry{
        .addr = addr,
        .needs_early_flush = needs_early_flush,
    };
    if (learned_d24s8_count < learned_d24s8_readbacks.size()) {
        learned_d24s8_readbacks[learned_d24s8_count++] = entry;
    } else {
        learned_d24s8_readbacks[learned_d24s8_next % learned_d24s8_readbacks.size()] = entry;
        ++learned_d24s8_next;
    }
}

void TextureRuntime::LearnDirectD24S8Readback(PAddr addr, const Common::Rectangle<u32>& rect,
                                              bool needs_early_flush) noexcept {
    if (addr == 0 || rect.right <= rect.left || rect.top <= rect.bottom) {
        return;
    }
    if (auto* existing = FindLearnedDirectD24S8(addr)) {
        existing->rect = rect;
        if (needs_early_flush) {
            existing->needs_early_flush = true;
        }
        return;
    }
    const LearnedDirectD24S8Readback entry{
        .addr = addr,
        .rect = rect,
        .needs_early_flush = needs_early_flush,
    };
    if (learned_direct_d24s8_count < learned_direct_d24s8_readbacks.size()) {
        learned_direct_d24s8_readbacks[learned_direct_d24s8_count++] = entry;
    } else {
        learned_direct_d24s8_readbacks[learned_direct_d24s8_next %
                                       learned_direct_d24s8_readbacks.size()] = entry;
        ++learned_direct_d24s8_next;
    }
}

bool TextureRuntime::CanPipelineD24S8Probe(const Surface& surf) const noexcept {
    return pre_stage_buffer != nil && pre_stage_mapped != nullptr && !surf.IsCustom() &&
           surf.levels == 1 && surf.texture_type == TextureType::Texture2D &&
           surf.pixel_format == PixelFormat::D24S8 && surf.sample_count == 1 &&
           surf.populated_by_copy && surf.width >= 1 && surf.height >= 1 &&
           surf.width <= PIPELINED_PROBE_MAX_DIM && surf.height <= PIPELINED_PROBE_MAX_DIM &&
           static_cast<u64>(surf.width) * static_cast<u64>(surf.height) * 4ULL <=
               PIPELINED_PROBE_MAX_BYTES;
}

TextureRuntime::PipelinedD24S8Probe* TextureRuntime::FindPipelinedD24S8Probe(
    PAddr addr, u32 width, u32 height) noexcept {
    if (addr == 0) {
        return nullptr;
    }
    for (u32 i = 0; i < pipelined_d24s8_count; ++i) {
        auto& entry = pipelined_d24s8_probes[i];
        if (entry.addr == addr && entry.width == width && entry.height == height) {
            return &entry;
        }
    }
    return nullptr;
}

TextureRuntime::PipelinedD24S8Probe* TextureRuntime::UpsertPipelinedD24S8Probe(
    PAddr addr, u32 width, u32 height) noexcept {
    if (addr == 0 || width == 0 || height == 0 || width > PIPELINED_PROBE_MAX_DIM ||
        height > PIPELINED_PROBE_MAX_DIM) {
        return nullptr;
    }
    if (auto* existing = FindPipelinedD24S8Probe(addr, width, height)) {
        return existing;
    }
    PipelinedD24S8Probe* slot = nullptr;
    if (pipelined_d24s8_count < pipelined_d24s8_probes.size()) {
        slot = &pipelined_d24s8_probes[pipelined_d24s8_count++];
    } else {
        slot = &pipelined_d24s8_probes[pipelined_d24s8_next % pipelined_d24s8_probes.size()];
        ++pipelined_d24s8_next;
    }
    *slot = PipelinedD24S8Probe{};
    slot->addr = addr;
    slot->width = width;
    slot->height = height;
    slot->byte_size = width * height * 4u;
    return slot;
}

void TextureRuntime::InvalidatePipelinedD24S8Probe(PAddr addr) noexcept {
    if (addr == 0) {
        return;
    }
    for (u32 i = 0; i < pipelined_d24s8_count; ++i) {
        auto& entry = pipelined_d24s8_probes[i];
        if (entry.addr == addr) {
            entry.has_last_bytes = false;
            entry.pending_states.fill(nullptr);
            entry.pending_count = 0;
        }
    }
}

void TextureRuntime::ClearPipelinedD24S8Probes() noexcept {
    for (u32 i = 0; i < pipelined_d24s8_count; ++i) {
        pipelined_d24s8_probes[i] = PipelinedD24S8Probe{};
    }
    pipelined_d24s8_count = 0;
    pipelined_d24s8_next = 0;
}

void TextureRuntime::HarvestCompletedProbe(PipelinedD24S8Probe& probe) noexcept {
    if (probe.pending_count == 0) {
        return;
    }
    // Scan from newest to oldest to harvest the freshest completed GPU probe without blocking.
    for (s32 i = static_cast<s32>(probe.pending_count) - 1; i >= 0; --i) {
        auto& st = probe.pending_states[static_cast<std::size_t>(i)];
        if (st && st->valid && st->byte_size == probe.byte_size && scheduler.IsFree(st->tick) &&
            HarvestPreStagedToBytes(*st, probe.last_bytes.data(),
                                    static_cast<u32>(probe.last_bytes.size()))) {
            probe.has_last_bytes = true;
            // Mark harvested entry and all older entries consumed; keep only newer in-flight
            // or still-deferred depth-copy entries.
            for (s32 j = 0; j <= i; ++j) {
                if (auto& old = probe.pending_states[static_cast<std::size_t>(j)]) {
                    old->consumed = true;
                }
            }
            const u32 keep_start = static_cast<u32>(i) + 1u;
            u32 out = 0u;
            for (u32 k = keep_start; k < probe.pending_count; ++k) {
                auto& entry = probe.pending_states[k];
                if (entry && !entry->consumed &&
                    ((entry->valid && entry->byte_size == probe.byte_size) ||
                     (!entry->valid && HasPendingDeferredDepthCopy()))) {
                    probe.pending_states[out++] = std::move(entry);
                } else {
                    entry.reset();
                }
            }
            for (u32 k = out; k < PIPELINED_PROBE_QUEUE_DEPTH; ++k) {
                probe.pending_states[k].reset();
            }
            probe.pending_count = out;
            return;
        }
    }
    // Drop entries that were invalidated or consumed externally; preserve still-deferred entries.
    u32 out = 0u;
    for (u32 k = 0; k < probe.pending_count; ++k) {
        auto& entry = probe.pending_states[k];
        if (entry && !entry->consumed &&
            ((entry->valid && entry->byte_size == probe.byte_size) ||
             (!entry->valid && HasPendingDeferredDepthCopy()))) {
            if (out != k) {
                probe.pending_states[out] = std::move(entry);
            }
            ++out;
        } else {
            entry.reset();
        }
    }
    for (u32 k = out; k < probe.pending_count; ++k) {
        probe.pending_states[k].reset();
    }
    probe.pending_count = out;
}

void TextureRuntime::HarvestCompletedPipelinedProbes() noexcept {
    if (pipelined_d24s8_count == 0) {
        return;
    }
    scheduler.GetMasterSemaphore()->Refresh();
    for (u32 i = 0; i < pipelined_d24s8_count; ++i) {
        HarvestCompletedProbe(pipelined_d24s8_probes[i]);
    }
}

bool TextureRuntime::HarvestPreStagedToBytes(const PreStagedDepth& state, u8* dst,
                                             u32 dst_size) const noexcept {
    if (!state.valid || pre_stage_mapped == nullptr || !dst || state.byte_size == 0 ||
        state.slot >= PRE_STAGE_SLOTS || state.byte_size > PRE_STAGE_SLOT_SIZE ||
        dst_size < state.byte_size) {
        return false;
    }
    const u8* base_src = pre_stage_mapped + static_cast<std::size_t>(state.slot) * PRE_STAGE_SLOT_SIZE;
    std::memcpy(dst, base_src, state.byte_size);
    if (state.patch_virtual_stencil) {
        const std::size_t words = static_cast<std::size_t>(state.byte_size) / sizeof(u32);
        for (std::size_t i = 0; i < words; ++i) {
            dst[i * 4u] = state.virtual_stencil_val;
        }
    }
    return true;
}

std::optional<u32> TextureRuntime::AcquirePreStageSlot(
    u32 width, u32 height, const std::shared_ptr<PreStagedDepth>& state) noexcept {
    if (!pre_stage_buffer || !pre_stage_mapped || !state || width == 0 || height == 0) {
        return std::nullopt;
    }
    const u32 byte_size = width * height * 4u;
    if (byte_size == 0 || byte_size > PRE_STAGE_SLOT_SIZE) {
        return std::nullopt;
    }
    scheduler.GetMasterSemaphore()->Refresh();
    for (u32 attempt = 0; attempt < PRE_STAGE_SLOTS; ++attempt) {
        const u32 idx = (pre_stage_next_slot + attempt) % PRE_STAGE_SLOTS;
        if (!pre_stage_slot_owners[idx].expired()) {
            continue;
        }
        const u64 busy_tick = pre_stage_slot_ticks[idx];
        if (busy_tick == 0 || scheduler.IsFree(busy_tick)) {
            return idx;
        }
    }
    // Fallback: reclaim an already-consumed slot whose GPU work has completed.
    for (u32 attempt = 0; attempt < PRE_STAGE_SLOTS; ++attempt) {
        const u32 idx = (pre_stage_next_slot + attempt) % PRE_STAGE_SLOTS;
        const u64 busy_tick = pre_stage_slot_ticks[idx];
        if (busy_tick != 0 && !scheduler.IsFree(busy_tick)) {
            continue;
        }
        if (auto owner = pre_stage_slot_owners[idx].lock(); owner && owner->consumed) {
            owner->valid = false;
            pre_stage_slot_owners[idx].reset();
            return idx;
        }
    }
    return std::nullopt;
}

bool TextureRuntime::RecordPreStageDepthRaw(
    u32 slot, id<MTLTexture> depth_tex, id<MTLTexture> stencil_tex, u32 src_w, u32 src_h,
    Common::Rectangle<u32> sub_rect, PAddr dst_addr, bool patch_virtual_stencil,
    u8 virtual_stencil_val, const std::shared_ptr<PreStagedDepth>& state) {
    const u32 rw = sub_rect.GetWidth();
    const u32 rh = sub_rect.GetHeight();
    const u32 byte_size = rw * rh * 4u;
    if (byte_size == 0 || byte_size > PRE_STAGE_SLOT_SIZE) {
        return false;
    }
    pre_stage_next_slot = (slot + 1u) % PRE_STAGE_SLOTS;

    const u64 dst_offset = static_cast<u64>(slot) * PRE_STAGE_SLOT_SIZE;
    const VideoCore::BufferTextureCopy copy{
        .buffer_offset = static_cast<u32>(dst_offset),
        .buffer_size = byte_size,
        .texture_rect = sub_rect,
        .texture_level = 0,
    };
    if (!blit_helper.DepthToBufferRaw(depth_tex, stencil_tex, src_w, src_h, PixelFormat::D24S8,
                                      pre_stage_buffer, dst_offset, copy)) {
        return false;
    }

    const u64 tick = scheduler.CurrentTick();
    state->valid = true;
    state->consumed = false;
    state->slot = slot;
    state->byte_size = byte_size;
    state->width = src_w;
    state->height = src_h;
    state->rect = sub_rect;
    state->tick = tick;
    state->patch_virtual_stencil = patch_virtual_stencil;
    state->virtual_stencil_val = virtual_stencil_val;
    pre_stage_slot_ticks[slot] = tick;
    pre_stage_slot_owners[slot] = state;

    const auto* learned = FindLearnedD24S8(dst_addr);
    const auto* learned_direct = FindLearnedDirectD24S8(dst_addr);
    return (learned != nullptr && learned->needs_early_flush) ||
           (learned_direct != nullptr && learned_direct->needs_early_flush);
}

bool TextureRuntime::RecordPreStageDepth(u32 slot, Surface& dest,
                                         const std::shared_ptr<PreStagedDepth>& state,
                                         const std::optional<Common::Rectangle<u32>>& sub_rect) {
    dest.EnsureMaterialized();
    if (!dest.stencil_virtual) {
        dest.EnsureStencilMaterialized();
    }
    id<MTLTexture> depth_tex = dest.Texture();
    id<MTLTexture> stencil_tex = dest.stencil_virtual ? dest.RawStencilView() : dest.StencilView();
    const Common::Rectangle<u32> rect =
        sub_rect.value_or(Common::Rectangle<u32>{0, dest.height, dest.width, 0});
    return RecordPreStageDepthRaw(slot, depth_tex, stencil_tex, dest.width, dest.height, rect,
                                  dest.addr, dest.stencil_virtual, dest.stencil_value, state);
}

bool TextureRuntime::IsDeferredDepthCopySource(id<MTLTexture> tex) const noexcept {
    if (!tex || pending_depth_copies.empty()) return false;
    return std::any_of(pending_depth_copies.begin(), pending_depth_copies.end(),
                       [tex](const DeferredDepthCopy& c) { return c.src_tex == tex; });
}

bool TextureRuntime::IsDeferredDepthCopyDest(id<MTLTexture> tex) const noexcept {
    if (!tex || pending_depth_copies.empty()) return false;
    return std::any_of(pending_depth_copies.begin(), pending_depth_copies.end(),
                       [tex](const DeferredDepthCopy& c) { return c.dst_tex == tex; });
}

bool TextureRuntime::IsDeferredDepthCopySourceOverlapping(
    id<MTLTexture> tex, const Common::Rectangle<u32>& rect) const noexcept {
    if (!tex || pending_depth_copies.empty()) return false;
    const u32 r_left = std::min(rect.left, rect.right);
    const u32 r_right = std::max(rect.left, rect.right);
    const u32 r_bottom = std::min(rect.bottom, rect.top);
    const u32 r_top = std::max(rect.bottom, rect.top);
    if (r_left >= r_right || r_bottom >= r_top) return false;
    for (const DeferredDepthCopy& c : pending_depth_copies) {
        if (c.src_tex != tex) continue;
        for (u32 k = 0; k < c.copy_count; ++k) {
            const auto& tc = c.copies[k];
            const u32 sx0 = tc.src_offset.x;
            const u32 sy0 = tc.src_offset.y;
            const u32 sx1 = sx0 + tc.extent.width;
            const u32 sy1 = sy0 + tc.extent.height;
            if (r_left < sx1 && r_right > sx0 && r_bottom < sy1 && r_top > sy0) {
                return true;
            }
        }
    }
    return false;
}

void TextureRuntime::FlushDeferredDepthCopies() {
    if (pending_depth_copies.empty()) return;
    if (renderpass_cache.IsRendering()) {
        renderpass_cache.EndRendering();
    }
    if (!pending_depth_copies.empty()) {
        ExecutePendingDeferredDepthCopies();
    }
}

void TextureRuntime::FlushDeferredDepthCopiesForTexture(id<MTLTexture> tex) {
    if (pending_depth_copies.empty() || !tex) return;
    if (IsDeferredDepthCopySource(tex) || IsDeferredDepthCopyDest(tex)) {
        FlushDeferredDepthCopies();
    }
}

void TextureRuntime::FlushDeferredDepthCopiesOverlapping(id<MTLTexture> src_tex,
                                                         const Common::Rectangle<u32>& rect) {
    if (pending_depth_copies.empty() || !src_tex) return;
    if (IsDeferredDepthCopySourceOverlapping(src_tex, rect)) {
        FlushDeferredDepthCopies();
    }
}

void TextureRuntime::DiscardDeferredDepthCopiesForDest(id<MTLTexture> dst_tex) noexcept {
    if (pending_depth_copies.empty() || !dst_tex) return;
    auto it = std::remove_if(pending_depth_copies.begin(), pending_depth_copies.end(),
                             [dst_tex](const DeferredDepthCopy& item) {
                                 return item.dst_tex == dst_tex;
                             });
    pending_depth_copies.erase(it, pending_depth_copies.end());
}

void TextureRuntime::ExecutePendingDeferredDepthCopies() {
    if (pending_depth_copies.empty()) return;
    auto batch = std::move(pending_depth_copies);
    pending_depth_copies.clear();
    bool need_early_flush = false;

    for (const DeferredDepthCopy& item : batch) {
        if (!item.src_tex || !item.dst_tex) continue;
        @autoreleasepool {
            const auto encode_deferred_copy = [&](auto enc) {
                const u32 src_slices = (item.src_tex.textureType == MTLTextureTypeCube)
                                           ? 6u
                                           : static_cast<u32>(std::max<NSUInteger>(
                                                 1u, item.src_tex.arrayLength));
                const u32 dst_slices = (item.dst_tex.textureType == MTLTextureTypeCube)
                                           ? 6u
                                           : static_cast<u32>(std::max<NSUInteger>(
                                                 1u, item.dst_tex.arrayLength));
                for (u32 k = 0; k < item.copy_count; ++k) {
                    const auto& copy = item.copies[k];
                    if (copy.src_level >= item.src_tex.mipmapLevelCount ||
                        copy.dst_level >= item.dst_tex.mipmapLevelCount ||
                        copy.src_layer >= src_slices || copy.dst_layer >= dst_slices) {
                        continue;
                    }
                    const u32 sw =
                        std::max<u32>(1u, static_cast<u32>(item.src_tex.width) >> copy.src_level);
                    const u32 sh =
                        std::max<u32>(1u, static_cast<u32>(item.src_tex.height) >> copy.src_level);
                    const u32 dw =
                        std::max<u32>(1u, static_cast<u32>(item.dst_tex.width) >> copy.dst_level);
                    const u32 dh =
                        std::max<u32>(1u, static_cast<u32>(item.dst_tex.height) >> copy.dst_level);
                    if (copy.src_offset.x >= sw || copy.src_offset.y >= sh ||
                        copy.dst_offset.x >= dw || copy.dst_offset.y >= dh) {
                        continue;
                    }
                    const u32 cw = std::min(
                        {copy.extent.width, sw - copy.src_offset.x, dw - copy.dst_offset.x});
                    const u32 ch = std::min(
                        {copy.extent.height, sh - copy.src_offset.y, dh - copy.dst_offset.y});
                    if (cw == 0 || ch == 0) continue;
                    [enc copyFromTexture:item.src_tex
                             sourceSlice:copy.src_layer
                             sourceLevel:copy.src_level
                            sourceOrigin:MTLOriginMake(copy.src_offset.x, copy.src_offset.y, 0)
                              sourceSize:MTLSizeMake(cw, ch, 1)
                               toTexture:item.dst_tex
                        destinationSlice:copy.dst_layer
                        destinationLevel:copy.dst_level
                       destinationOrigin:MTLOriginMake(copy.dst_offset.x, copy.dst_offset.y, 0)];
                }
            };
            if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
                if (@available(iOS 26.0, *)) {
                    id<MTL4ComputeCommandEncoder> enc4 =
                        (id<MTL4ComputeCommandEncoder>)scheduler.BeginComputeOrBlit4(
                            @"AzaharMetal.DeferredDepthCopy4");
                    if (!enc4) continue;
                    scheduler.NoteTextureTouchedInCb4(item.src_tex);
                    scheduler.NoteTextureTouchedInCb4(item.dst_tex);
                    encode_deferred_copy(enc4);
                    scheduler.EndComputeOrBlit4(enc4);
                }
#endif
            } else {
                id<MTLCommandBuffer> cmd = scheduler.CommandBuffer();
                if (!cmd) continue;
                id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
                blit.label = @"AzaharMetal.DeferredDepthCopy";
                encode_deferred_copy(blit);
                [blit endEncoding];
                scheduler.NoteNonPassCommand();
            }
        }
        if (item.want_pre_stage) {
            if (auto state = item.dst_pre_stage.lock()) {
                if (auto slot = AcquirePreStageSlot(item.dst_width, item.dst_height, state)) {
                    const Common::Rectangle<u32> full_rect{0, item.dst_height, item.dst_width, 0};
                    if (RecordPreStageDepthRaw(*slot, item.dst_tex, item.dst_stencil_view,
                                               item.dst_width, item.dst_height, full_rect,
                                               item.dst_addr, item.dst_stencil_virtual,
                                               item.dst_stencil_value, state)) {
                        need_early_flush = true;
                    }
                }
            }
        }
    }
    if (need_early_flush && !scheduler.IsSubmitting()) {
        scheduler.Flush();
    }
}

void TextureRuntime::OnDepthPassEnded(id<MTLTexture> closed_depth_tex) {
    if (!closed_depth_tex || learned_direct_d24s8_count == 0 || pre_stage_buffer == nil ||
        pre_stage_mapped == nullptr) {
        return;
    }
    Surface* match = nullptr;
    for (Surface* s : live_surfaces) {
        if (s && s->Texture() == closed_depth_tex) {
            match = s;
            break;
        }
    }
    if (!match || match->is_memoryless || match->HasPendingClear()) {
        return;
    }
    const auto* learned = FindLearnedDirectD24S8(match->addr);
    if (!learned || !CanPreStageD24S8Rect(*match, learned->rect)) {
        return;
    }
    auto state = std::make_shared<PreStagedDepth>();
    if (auto slot =
            AcquirePreStageSlot(learned->rect.GetWidth(), learned->rect.GetHeight(), state)) {
        const bool early_flush = RecordPreStageDepth(*slot, *match, state, learned->rect);
        if (state->valid) {
            match->pre_staged_depth = std::move(state);
            if ((early_flush || learned->needs_early_flush) && !scheduler.IsSubmitting()) {
                scheduler.Flush();
            }
        }
    }
}

void TextureRuntime::NoteShaderStorage(PAddr addr, u32 width, u32 height) {
    if (addr == 0 || storage_hints.size() >= 1024) {
        return;
    }
    storage_hints.insert(StorageHintKey(addr, width, height));
}

bool TextureRuntime::WantsShaderStorage(PAddr addr, u32 width, u32 height) const {
    return addr != 0 && storage_hints.contains(StorageHintKey(addr, width, height));
}

void TextureRuntime::NoteStencilView(PAddr addr, u32 width, u32 height) {
    if (addr == 0 || stencil_view_hints.size() >= 1024) {
        return;
    }
    stencil_view_hints.insert(StorageHintKey(addr, width, height));
}

bool TextureRuntime::WantsStencilView(PAddr addr, u32 width, u32 height) const {
    return addr != 0 && stencil_view_hints.contains(StorageHintKey(addr, width, height));
}

void TextureRuntime::LogUpperPadWrite(PAddr addr, u32 type, u32 top, u32 thr,
                                      bool sc) noexcept {
    if (diag_pad_logs < 8u) {
        ++diag_pad_logs;
        try {
            instance.EmitDiagnostic(
                "rb-metal-mk7clr",
                fmt::format("upad_set addr=0x{:08x} type={} top={} thr={} sc={}",
                            static_cast<u32>(addr), type, top, thr, sc ? 1u : 0u));
        } catch (...) {
        }
    }
}

void TextureRuntime::MarkPersistentDepth(PAddr addr, u32 width, u32 height,
                                         u64 cooldown_frames, const char* tag) {
    if (addr == 0) {
        return;
    }
    const char* tag_s = tag ? tag : "other";
    if (IsDiagMainTarget(width, height) && diag_persist_logs < 16u &&
        (diag_last_persist_tag != tag_s || diag_last_persist_addr != addr ||
         current_frame >= diag_last_persist_frame + 600u)) {
        ++diag_persist_logs;
        diag_last_persist_tag = tag_s;
        diag_last_persist_addr = addr;
        diag_last_persist_frame = current_frame;
        instance.EmitDiagnostic(
            "rb-metal-mk7clr",
            fmt::format("mark_persist tag={} addr=0x{:08x}({}x{}) cd={} f={}", tag_s,
                        static_cast<u32>(addr), width, height, cooldown_frames, current_frame));
    }
    const u64 key = StorageHintKey(addr, width, height);
    const u64 expire = current_frame + cooldown_frames;
    auto it = persistent_depth_cooldowns.find(key);
    if (it != persistent_depth_cooldowns.end()) {
        it->second = std::max(it->second, expire);
        return;
    }
    if (persistent_depth_cooldowns.size() >= 1024) {
        for (auto cit = persistent_depth_cooldowns.begin();
             cit != persistent_depth_cooldowns.end();) {
            if (current_frame >= cit->second) {
                cit = persistent_depth_cooldowns.erase(cit);
            } else {
                ++cit;
            }
        }
        if (persistent_depth_cooldowns.size() >= 1024) {
            return;
        }
    }
    persistent_depth_cooldowns.emplace(key, expire);
}

bool TextureRuntime::IsPersistentDepth(PAddr addr, u32 width, u32 height) const {
    if (addr == 0) {
        return false;
    }
    const auto it = persistent_depth_cooldowns.find(StorageHintKey(addr, width, height));
    return it != persistent_depth_cooldowns.end() && current_frame < it->second;
}

void TextureRuntime::MarkFullClearDepthRead(PAddr addr, u32 width, u32 height,
                                            u64 cooldown_frames, const char* tag) {
    if (addr == 0) {
        return;
    }
    const char* tag_s = tag ? tag : "other";
    if (IsDiagMainTarget(width, height) && diag_fcread_logs < 16u &&
        (diag_last_fcread_tag != tag_s || diag_last_fcread_addr != addr ||
         current_frame >= diag_last_fcread_frame + 600u)) {
        ++diag_fcread_logs;
        diag_last_fcread_tag = tag_s;
        diag_last_fcread_addr = addr;
        diag_last_fcread_frame = current_frame;
        instance.EmitDiagnostic(
            "rb-metal-mk7clr",
            fmt::format("mark_fcread tag={} addr=0x{:08x}({}x{}) cd={} f={}", tag_s,
                        static_cast<u32>(addr), width, height, cooldown_frames, current_frame));
    }
    const u64 key = StorageHintKey(addr, width, height);
    const u64 expire = current_frame + cooldown_frames;
    auto it = full_clear_depth_read_cooldowns.find(key);
    if (it != full_clear_depth_read_cooldowns.end()) {
        it->second = std::max(it->second, expire);
        return;
    }
    if (full_clear_depth_read_cooldowns.size() >= 1024) {
        for (auto cit = full_clear_depth_read_cooldowns.begin();
             cit != full_clear_depth_read_cooldowns.end();) {
            if (current_frame >= cit->second) {
                cit = full_clear_depth_read_cooldowns.erase(cit);
            } else {
                ++cit;
            }
        }
        if (full_clear_depth_read_cooldowns.size() >= 1024) {
            return;
        }
    }
    full_clear_depth_read_cooldowns.emplace(key, expire);
}

bool TextureRuntime::IsFullClearDepthRead(PAddr addr, u32 width, u32 height) const {
    if (addr == 0) {
        return false;
    }
    const auto it = full_clear_depth_read_cooldowns.find(StorageHintKey(addr, width, height));
    return it != full_clear_depth_read_cooldowns.end() && current_frame < it->second;
}

bool TextureRuntime::HasPendingClearSurface(PAddr addr, u32 width, u32 height) const noexcept {
    if (addr == 0) {
        return false;
    }
    for (const Surface* s : live_surfaces) {
        if (s && s->addr == addr && s->width == width && s->height == height &&
            s->HasPendingClear()) {
            return true;
        }
    }
    return false;
}

bool TextureRuntime::IsPinGpuDone(const std::shared_ptr<PinnedTexture>& pin,
                                  u64 free_tick) const noexcept {
    if (!pin) {
        return true;
    }
    if (pin->last_read_tick != 0 && free_tick < pin->last_read_tick) {
        return false;
    }
    if (pin->last_present_tick != 0 && !scheduler.IsPresentFree(pin->last_present_tick)) {
        return false;
    }
    return true;
}

void TextureRuntime::RegisterSurface(Surface* surface) {
    if (surface) {
        live_surfaces.insert(surface);
    }
}

void TextureRuntime::UnregisterSurface(Surface* surface) {
    if (surface) {
        live_surfaces.erase(surface);
    }
}

void TextureRuntime::TrimIdleResources(u64 frame_number) {
    current_frame = frame_number;
    HarvestCompletedPipelinedProbes();
    const bool memless_enabled = IsMemorylessDepthEnabled();
    u32 active_memoryless = 0;
    static constexpr std::array<u64, 5> kMk7ClrFrames{240u, 600u, 1200u, 2400u, 4200u};
    bool log_depth_ml = false;
    u32 logged_depth_this_frame = 0u;
    if (diag_depth_stage < kMk7ClrFrames.size() && frame_number >= kMk7ClrFrames[diag_depth_stage]) {
        log_depth_ml = true;
    }

    for (Surface* s : live_surfaces) {
        if (!s) continue;
        if (IsDepthFormat(s->traits.native)) {
            if (s->depth_pass_count_in_frame > 0) {
                if (log_depth_ml && logged_depth_this_frame < 2u &&
                    IsDiagMainTarget(s->width, s->height)) {
                    const bool persist = IsPersistentDepth(s->addr, s->width, s->height);
                    const bool fcread = IsFullClearDepthRead(s->addr, s->width, s->height);
                    instance.EmitDiagnostic(
                        "rb-metal-mk7clr",
                        fmt::format(
                            "depth_ml f={} addr=0x{:08x}({}x{}) ml_en={} is_ml={} dpass={} "
                            "dload={} streak={} fcdc={}/{} persist={} fcread={} pop_cp={} "
                            "upad={} cur={} lvl={} scale={}",
                            frame_number, static_cast<u32>(s->addr), s->width, s->height,
                            memless_enabled ? 1u : 0u, s->is_memoryless ? 1u : 0u,
                            s->depth_pass_count_in_frame, s->depth_loaded_in_frame ? 1u : 0u,
                            s->single_pass_clear_streak, s->full_clear_dead_store_streak[0],
                            s->full_clear_dead_store_streak[1], persist ? 1u : 0u,
                            fcread ? 1u : 0u, s->populated_by_copy ? 1u : 0u,
                            s->has_upper_pad_write ? 1u : 0u, static_cast<u32>(s->current),
                            s->levels, s->res_scale));
                    ++logged_depth_this_frame;
                }
                const bool eligible =
                    memless_enabled && s->depth_pass_count_in_frame >= 1 &&
                    !s->depth_loaded_in_frame && s->res_scale > 1 &&
                    s->current == Type::Scaled && s->levels == 1 &&
                    s->texture_type == TextureType::Texture2D && !s->populated_by_copy &&
                    !IsPersistentDepth(s->addr, s->width, s->height);
                if (eligible) {
                    if (s->single_pass_clear_streak < 32u) {
                        ++s->single_pass_clear_streak;
                    }
                    if (!s->is_memoryless && s->single_pass_clear_streak >= 16u) {
                        s->TryPromoteToMemoryless();
                    }
                } else {
                    s->single_pass_clear_streak = 0;
                }
                s->depth_pass_count_in_frame = 0;
                s->depth_loaded_in_frame = false;
            }
            if (s->is_memoryless ||
                (s->last_full_clear_discard_frame != 0u &&
                 frame_number <= s->last_full_clear_discard_frame + 4u)) {
                ++active_memoryless;
            }
        }
    }
    if (logged_depth_this_frame > 0u) {
        ++diag_depth_stage;
    }
    instance.Metrics().memoryless_depth_active.store(active_memoryless > 0,
                                                     std::memory_order_relaxed);

    const u32 avail_mb = instance.Metrics().last_avail_ram_mb.load(std::memory_order_relaxed);
    const u32 ram_x10 = instance.Metrics().last_ram_mb_x10.load(std::memory_order_relaxed);
    const bool ram_pressure = (avail_mb > 0u && avail_mb < 1600u) || (ram_x10 >= 24000u);
    const u64 trim_interval = ram_pressure ? 30u : 60u;
    if ((frame_number % trim_interval) != 0u || live_surfaces.empty()) {
        return;
    }

    for (auto cit = persistent_depth_cooldowns.begin();
         cit != persistent_depth_cooldowns.end();) {
        if (frame_number >= cit->second) {
            cit = persistent_depth_cooldowns.erase(cit);
        } else {
            ++cit;
        }
    }
    for (auto cit = full_clear_depth_read_cooldowns.begin();
         cit != full_clear_depth_read_cooldowns.end();) {
        if (frame_number >= cit->second) {
            cit = full_clear_depth_read_cooldowns.erase(cit);
        } else {
            ++cit;
        }
    }

    const u64 idle_frames = ram_pressure ? 30u : 480u;
    const u64 extra_slot_frames = ram_pressure ? 180u : 600u;
    const u64 copy_idle_frames = ram_pressure ? 20u : 60u;
    const u64 base_idle_frames = ram_pressure ? 30u : 90u;

    const u64 free_tick = KnownCompletedTick();
    PurgeRecycledTextures(false, ram_pressure ? 60u : 240u);
    @autoreleasepool {
        for (Surface* s : live_surfaces) {
            if (!s) continue;
            const bool is_idle = (frame_number >= s->last_used_frame + idle_frames);
            const bool active_identity_pin =
                (s->last_identity_pin_frame != 0u &&
                 frame_number <= s->last_identity_pin_frame + 60u);
            const bool bypass_tier2 = s->AllBlitDetachSlotsBypassed() && !active_identity_pin;
            const bool trim_extra_slots =
                is_idle || bypass_tier2 ||
                (frame_number >= s->last_slot_alloc_frame + extra_slot_frames);
            if (trim_extra_slots) {
                const std::size_t keep_slots =
                    (is_idle || bypass_tier2) ? 0u : 2u;
                for (std::size_t i = s->ring_slots.size();
                     i-- > 0 && s->ring_slots.size() > keep_slots;) {
                    auto& slot = s->ring_slots[i];
                    const bool slot_stale =
                        is_idle || bypass_tier2 ||
                        (frame_number >= slot.last_used_frame + extra_slot_frames);
                    const bool unpinned = !slot.pin || slot.pin.use_count() == 1;
                    const bool gpu_done = IsPinGpuDone(slot.pin, free_tick);
                    id<MTLTexture> tex = slot.handle.Texture();
                    if (slot_stale && unpinned && gpu_done &&
                        (!tex || !renderpass_cache.UsesTexture(tex))) {
                        RetireHandle(slot.handle);
                        slot.pin.reset();
                        s->ring_slots.erase(s->ring_slots.begin() + static_cast<std::ptrdiff_t>(i));
                    }
                }
            }
        if (id<MTLTexture> copy_tex = s->handles[Type::Copy].Texture()) {
            if (frame_number >= s->copy_handle_last_used_frame + copy_idle_frames &&
                !renderpass_cache.UsesTexture(copy_tex)) {
                RetireHandle(s->handles[Type::Copy]);
                s->handles[Type::Copy].Destroy();
                s->MarkCopyViewDirty();
            }
        }
        if (s->current == Type::Scaled) {
            if (id<MTLTexture> base_tex = s->handles[Type::Base].Texture()) {
                if (frame_number >= s->base_handle_last_used_frame + base_idle_frames &&
                    !renderpass_cache.UsesTexture(base_tex)) {
                    RetireHandle(s->handles[Type::Base]);
                    s->handles[Type::Base].Destroy();
                }
            }
        }
        }
    }
}

u64 TextureRuntime::GetResourceTick() {
    return scheduler.HasActiveCommandBuffer() ? scheduler.CurrentTick()
                                              : scheduler.LastSubmittedTick();
}

u64 TextureRuntime::KnownCompletedTick() {
    scheduler.GetMasterSemaphore()->Refresh();
    return scheduler.GetMasterSemaphore()->KnownGpuTick();
}

u64 TextureRuntime::GetResourceFreeTick() {
    return KnownCompletedTick() + 1u;
}

void TextureRuntime::Finish() {
    FlushDeferredDepthCopies();
    ClearPipelinedD24S8Probes();
    scheduler.Finish();
    ReleaseRetired();
    PurgeRecycledTextures(true);
    instance.MaintainResidencySets(true);
}

void TextureRuntime::RetireTextureWithTicks(id<MTLTexture> tex, u64 gpu_tick, u64 present_tick) {
    if (!tex) return;
    // Retain residency across retirement until both `gpu_tick <= free_tick` and `present_tick`
    // have completed on the GPU. Memoryless attachments are never placed in MTLResidencySet.
    if (tex.storageMode != MTLStorageModeMemoryless) {
        instance.RegisterAllocation(tex);
    }
    if (gpu_tick == 0 && scheduler.HasActiveCommandBuffer()) {
        gpu_tick = scheduler.CurrentTick();
    }
    retired_textures.push_back(RetiredTexture{gpu_tick, present_tick, tex});
}

void TextureRuntime::RetireTexture(id<MTLTexture> tex) {
    if (!tex) return;
    // Tag with CurrentTick() only when an uncommitted command buffer is open (it may reference
    // `tex`, or a kept-open PresentWithoutEndingPass may precede it on the serial queue). When
    // idle, only ticks <= LastSubmittedTick() can reference `tex`, so ClearAll/HandleMemoryWarning
    // reclaims retired textures immediately instead of stranding them on an unsubmitted tick!
    const u64 retire_tick = scheduler.HasActiveCommandBuffer() ? scheduler.CurrentTick()
                                                               : scheduler.LastSubmittedTick();
    RetireTextureWithTicks(tex, retire_tick, 0u);
}

void TextureRuntime::RetireHandle(Handle& handle, id<MTLTexture> skip_tex) {
    if (handle.texture && (!skip_tex || handle.texture != skip_tex)) {
        RetireTexture(handle.texture);
    }
    if (handle.stencil_view) {
        RetireTexture(handle.stencil_view);
    }
    if (handle.storage_view) {
        RetireTexture(handle.storage_view);
    }
}

void TextureRuntime::PurgeRecycledTextures(bool force, u64 idle_frames) {
    if (recycled_textures.empty()) return;
    @autoreleasepool {
        auto it = std::remove_if(
            recycled_textures.begin(), recycled_textures.end(), [&](const RecycledTexture& e) {
                if (!force && current_frame < e.last_used_frame + idle_frames) {
                    return false;
                }
                if (e.texture && e.texture.storageMode != MTLStorageModeMemoryless) {
                    instance.UnregisterAllocation(e.texture);
                }
                recycled_bytes = (recycled_bytes >= e.bytes) ? (recycled_bytes - e.bytes) : 0u;
                return true;
            });
        recycled_textures.erase(it, recycled_textures.end());
    }
}

id<MTLTexture> TextureRuntime::AcquireRecycledTexture(u32 w, u32 h, u32 lvls,
                                                      MTLTextureType mtl_type,
                                                      MTLPixelFormat format, u32 samples,
                                                      MTLTextureUsage usage) {
    auto try_pop = [&]() -> id<MTLTexture> {
        for (std::size_t i = recycled_textures.size(); i-- > 0;) {
            id<MTLTexture> t = recycled_textures[i].texture;
            if (!t) {
                const u64 b = recycled_textures[i].bytes;
                recycled_bytes = (recycled_bytes >= b) ? (recycled_bytes - b) : 0u;
                recycled_textures.erase(recycled_textures.begin() + static_cast<std::ptrdiff_t>(i));
                continue;
            }
            if (t.width == w && t.height == h && t.mipmapLevelCount == lvls &&
                t.textureType == mtl_type && t.pixelFormat == format && t.sampleCount == samples &&
                t.usage == usage && t.storageMode == MTLStorageModePrivate &&
                !renderpass_cache.UsesTexture(t)) {
                const u64 b = recycled_textures[i].bytes;
                recycled_bytes = (recycled_bytes >= b) ? (recycled_bytes - b) : 0u;
                recycled_textures.erase(recycled_textures.begin() + static_cast<std::ptrdiff_t>(i));
                return t;
            }
        }
        return nil;
    };

    if (id<MTLTexture> hit = try_pop()) {
        return hit;
    }
    if (!retired_textures.empty()) {
        ReleaseRetired();
        return try_pop();
    }
    return nil;
}

void TextureRuntime::ReleaseRetired() {
    const u64 free_tick = KnownCompletedTick();
    blit_helper.PruneRetiredViews();
    if (retired_textures.empty()) return;
    const u32 avail_mb = instance.Metrics().last_avail_ram_mb.load(std::memory_order_relaxed);
    const u32 ram_x10 = instance.Metrics().last_ram_mb_x10.load(std::memory_order_relaxed);
    const bool ram_pressure = (avail_mb > 0u && avail_mb < 1600u) || (ram_x10 >= 24000u);
    // Keep a small, fast-expiring recycle pool even under RAM pressure so active 51 MiB
    // RotateSlot() targets and 64.5 MiB 2560x5120 10x scaled targets recycle in-place
    // (zero Metal alloc churn, zero residency commits) while unused textures still purge
    // within 60 frames or immediately on memory warnings.
    const std::size_t max_recycled_textures = ram_pressure ? 3u : 4u;
    constexpr u64 kMinRecycleBytes = 1024ULL * 1024ULL;
    const u64 max_recycled_bytes =
        ram_pressure ? (72ULL * 1024ULL * 1024ULL) : (144ULL * 1024ULL * 1024ULL);
    @autoreleasepool {
        auto it = std::remove_if(
            retired_textures.begin(), retired_textures.end(), [&](const RetiredTexture& r) {
                const bool gpu_done =
                    (r.tick <= free_tick) &&
                    (r.present_tick == 0u || scheduler.IsPresentFree(r.present_tick));
                if (!gpu_done) {
                    return false;
                }
                if (r.texture && r.texture.storageMode != MTLStorageModeMemoryless) {
                    const u64 sz = static_cast<u64>(r.texture.allocatedSize);
                    const bool can_recycle =
                        r.texture.storageMode == MTLStorageModePrivate &&
                        r.texture.textureType == MTLTextureType2D && r.texture.sampleCount == 1 &&
                        r.texture.parentTexture == nil && r.texture.buffer == nil &&
                        sz >= kMinRecycleBytes &&
                        recycled_textures.size() < max_recycled_textures &&
                        recycled_bytes + sz <= max_recycled_bytes &&
                        !renderpass_cache.UsesTexture(r.texture) &&
                        std::none_of(recycled_textures.begin(), recycled_textures.end(),
                                     [&](const RecycledTexture& e) {
                                         return e.texture == r.texture;
                                     });
                    if (can_recycle) {
                        // Keep the texture resident in MTLResidencySet (refcount ownership
                        // transfers from retired_textures to recycled_textures).
                        recycled_textures.push_back(RecycledTexture{r.texture, sz, current_frame});
                        recycled_bytes += sz;
                        return true;
                    }
                    instance.UnregisterAllocation(r.texture);
                }
                return true;
            });
        retired_textures.erase(it, retired_textures.end());
    }
    // Removals are batched and committed by MaintainResidencySets() in TickFrame().
}

TextureRuntime::PinnedTexture::~PinnedTexture() {
    if (texture && runtime) {
        if (detached) {
            const u64 gpu_tick = std::max(create_tick, last_read_tick);
            runtime->RetireTextureWithTicks(texture, gpu_tick, last_present_tick);
        }
        runtime->GetInstance().UnregisterAllocation(texture);
        texture = nil;
    }
}

bool TextureRuntime::PropagateClear(Surface& source, Surface& dest, u32 src_level, u32 src_layer) {
    const auto is_rgb_only = [](PixelFormat pf) noexcept {
        return pf == PixelFormat::RGB565 || pf == PixelFormat::RGB8;
    };
    const bool format_compat =
        (source.traits.native == dest.traits.native) ||
        (is_rgb_only(source.pixel_format) && is_rgb_only(dest.pixel_format));
    if (!source.HasPendingClear() || &source == &dest || src_level != 0 || src_layer != 0 ||
        source.sample_count != 1 || dest.sample_count != 1 || source.IsCustom() ||
        dest.IsCustom() || source.type != SurfaceType::Color || dest.type != SurfaceType::Color ||
        !format_compat || dest.levels != 1 ||
        dest.texture_type != TextureType::Texture2D) {
        return false;
    }
    dest.ClearPreStagedDepth();
    dest.populated_by_copy = false;
    dest.MarkCopyViewDirty();
    dest.ClearDeferredBlit();
    dest.ClearPartialFallback();
    dest.ResetAllBlitDetachStreaks();
    if (dest.IsPinned()) {
        dest.RotateSlot();
    }
    const bool same_dims = (dest.GetScaledWidth() == source.GetScaledWidth() &&
                            dest.GetScaledHeight() == source.GetScaledHeight());
    dest.SetPendingClear(source.PendingClearValue(), same_dims ? source.PendingClearWidth() : 0u,
                         same_dims ? source.PendingClearHeight() : 0u);
    return true;
}

bool TextureRuntime::TryZeroCopyIdentityPin(Surface& source, Surface& dest) {
    if (&source == &dest) {
        return false;
    }
    source.MaterializePartialFallback();
    source.EnsureMaterialized();
    id<MTLTexture> src_tex = source.Texture();
    if (!src_tex) {
        return false;
    }
    const u32 sw = source.GetScaledWidth();
    const u32 sh = source.GetScaledHeight();
    if (sw == 0u || sh == 0u || sw != dest.GetScaledWidth() || sh != dest.GetScaledHeight()) {
        return false;
    }
    if (renderpass_cache.UsesTexture(src_tex)) {
        renderpass_cache.EndRenderingAndFlushIfMajor();
    } else if (id<MTLTexture> dst_tex = dest.Texture();
               dst_tex && renderpass_cache.UsesTexture(dst_tex)) {
        renderpass_cache.EndRendering();
    }
    dest.ClearPreStagedDepth();
    dest.populated_by_copy = false;
    dest.has_pending_clear = false;
    dest.pending_clear_w = 0u;
    dest.pending_clear_h = 0u;
    dest.ClearDeferredBlit();
    dest.ClearPartialFallback();
    dest.InvalidateUniformClear();
    dest.InvalidateOuterPadClear();
    dest.InvalidateUploadedAlpha();
    dest.MarkCopyViewDirty();
    if (dest.IsPinned()) {
        dest.RotateSlot();
    }
    if (dest.width == 256u && (dest.height == 512u || dest.height == 416u) &&
        source.width == 256u && source.height == dest.height) {
        dest.has_upper_pad_write = source.has_upper_pad_write;
    } else if (dest.width == 128u && dest.height == 256u && source.width == 128u &&
               source.height == 256u) {
        dest.has_upper_pad_write = source.has_upper_pad_write;
    }
    if (!source.current_pin || source.current_pin->texture != src_tex ||
        source.current_pin->detached) {
        source.current_pin = std::make_shared<PinnedTexture>();
        source.current_pin->runtime = this;
        source.current_pin->texture = src_tex;
        source.current_pin->width = sw;
        source.current_pin->height = sh;
        source.current_pin->create_tick = GetResourceTick();
        instance.RegisterAllocation(src_tex);
    }
    source.last_identity_pin_frame = current_frame;
    source.last_used_frame = current_frame;
    dest.last_used_frame = current_frame;
    const Common::Rectangle<u32> full_rect{0u, sh, sw, 0u};
    dest.deferred_blit = Surface::DeferredBlit{
        .pin = source.current_pin,
        .src_rect = full_rect,
        .dst_rect = full_rect,
    };
    return true;
}

void TextureRuntime::DetachAndCopyForPartialWrite(Surface& surface) {
    if (!surface.IsPinned()) {
        return;
    }
    surface.MaterializePartialFallback();
    surface.NotePartialDetach();
    if (surface.last_identity_pin_frame != 0u &&
        current_frame <= surface.last_identity_pin_frame + 2u &&
        surface.identity_pin_detach_streak < 16u) {
        ++surface.identity_pin_detach_streak;
    }
    auto old_pin = surface.current_pin;
    surface.RotateSlot();
    surface.MarkCopyViewDirty();
    surface.InvalidateUniformClear();
    renderpass_cache.EndRendering();
    @autoreleasepool {
        id<MTLTexture> src_tex = old_pin ? old_pin->texture : nil;
        id<MTLTexture> dst_tex = surface.Texture();
        if (src_tex && dst_tex && src_tex != dst_tex) {
            scheduler.NoteTextureTouchedInCb4(src_tex);
            scheduler.NoteTextureTouchedInCb4(dst_tex);
            const auto encode_partial = [&](auto enc) {
                const u32 slices = (surface.texture_type == TextureType::CubeMap) ? 6u : 1u;
                const u32 lvls =
                    static_cast<u32>(std::min(src_tex.mipmapLevelCount, dst_tex.mipmapLevelCount));
                for (u32 slice = 0; slice < slices; ++slice) {
                    for (u32 lvl = 0; lvl < lvls; ++lvl) {
                        const u32 mw = std::max<u32>(1u, static_cast<u32>(src_tex.width) >> lvl);
                        const u32 mh = std::max<u32>(1u, static_cast<u32>(src_tex.height) >> lvl);
                        [enc copyFromTexture:src_tex
                                 sourceSlice:slice
                                 sourceLevel:lvl
                                sourceOrigin:MTLOriginMake(0, 0, 0)
                                  sourceSize:MTLSizeMake(mw, mh, 1)
                                   toTexture:dst_tex
                            destinationSlice:slice
                            destinationLevel:lvl
                           destinationOrigin:MTLOriginMake(0, 0, 0)];
                    }
                }
            };
            bool copied = false;
            if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
                if (@available(iOS 26.0, *)) {
                    if (id<MTL4ComputeCommandEncoder> enc4 =
                            (id<MTL4ComputeCommandEncoder>)scheduler.BeginComputeOrBlit4(
                                @"AzaharMetal.DetachPartialCopy4")) {
                        encode_partial(enc4);
                        scheduler.EndComputeOrBlit4(enc4);
                        copied = true;
                    }
                }
#endif
            } else if (id<MTLCommandBuffer> cmd = scheduler.CommandBuffer()) {
                id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
                blit.label = @"AzaharMetal.DetachPartialCopy";
                encode_partial(blit);
                [blit endEncoding];
                scheduler.NoteNonPassCommand();
                copied = true;
            }
            if (copied && old_pin) {
                old_pin->last_read_tick = scheduler.CurrentTick();
            }
        }
    }
}

VideoCore::StagingData TextureRuntime::FindStaging(u32 size, bool upload) {
    auto& buf = upload ? upload_buffer : download_buffer;
    auto [ptr, offset, _] = buf.Map(size, 16);
    if (!ptr) {
        return VideoCore::StagingData{};
    }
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
    surface.last_used_frame = current_frame;
    surface.ClearPreStagedDepth();
    surface.populated_by_copy = false;
    surface.MarkCopyViewDirty();
    surface.InvalidateUploadedAlpha();

    const u32 w = surface.GetScaledWidth();
    const u32 h = surface.GetScaledHeight();
    const bool exact_full_surface =
        (clear.texture_level == 0 && clear.texture_layer == 0 &&
         clear.texture_rect.left == 0 && clear.texture_rect.bottom == 0 &&
         clear.texture_rect.right >= w && clear.texture_rect.top >= h);
    if (exact_full_surface) {
        surface.has_upper_pad_write = false;
    }
    const u32 pad_limit = 16u * surface.res_scale;
    const bool is_padded_screen_target =
        IsDepthFormat(surface.traits.native) ||
        (surface.type == SurfaceType::Color && !surface.IsCustom() &&
         surface.width <= 256u && surface.height <= 416u);
    const bool padded_viewport_clear =
        !exact_full_surface && is_padded_screen_target &&
        surface.texture_type == TextureType::Texture2D && surface.levels == 1 &&
        clear.texture_level == 0 && clear.texture_layer == 0 &&
        clear.texture_rect.left == 0 && clear.texture_rect.bottom == 0 &&
        (clear.texture_rect.right >= w ||
         (clear.texture_rect.right >= 240u * surface.res_scale &&
          clear.texture_rect.right + pad_limit >= w)) &&
        (clear.texture_rect.top >= h ||
         (clear.texture_rect.top >= 320u * surface.res_scale &&
          clear.texture_rect.top + pad_limit >= h));
    // PoT-padded 3DS top-screen framebuffers (256x512, e.g. Resident Evil: Revelations):
    // rows [400..512) are power-of-two texture padding unless a write actually touched y > 400.
    // Fusing [0..240+)x[0..400+) clears into MTLLoadActionClear avoids DetachAndCopyForPartialWrite
    // (102 MB), ClearTextureImmediate (51-64 MB), and MTLLoadActionLoad, while keeping virtual
    // stencil & MemorylessDepth eligibility intact.
    const bool pot_top_screen_clear =
        !exact_full_surface && !surface.IsCustom() && !surface.has_upper_pad_write &&
        (IsDepthFormat(surface.traits.native) || surface.type == SurfaceType::Color) &&
        surface.texture_type == TextureType::Texture2D && surface.levels == 1 &&
        surface.width == 256u && surface.height == 512u &&
        clear.texture_level == 0 && clear.texture_layer == 0 &&
        clear.texture_rect.left == 0 && clear.texture_rect.bottom == 0 &&
        clear.texture_rect.right >= 240u * surface.res_scale &&
        clear.texture_rect.top >= 400u * surface.res_scale;
    const bool full_surface =
        exact_full_surface || padded_viewport_clear || pot_top_screen_clear;

    if (id<MTLTexture> tex = surface.Texture()) {
        if (full_surface && surface.texture_type == TextureType::Texture2D) {
            DiscardDeferredDepthCopiesForDest(tex);
            if (IsDeferredDepthCopySource(tex)) {
                FlushDeferredDepthCopies();
            }
        } else {
            FlushDeferredDepthCopiesForTexture(tex);
        }
    }

    // Apple Silicon TBDR optimization: fuse full-surface clears into the next render pass's
    // MTLLoadActionClear (and avoid allocating scaled handles for clear-only surfaces!).
    if (full_surface) {
        surface.NoteFullClearWrite();
        surface.ResetAllBlitDetachStreaks();
        surface.ClearDeferredBlit();
        surface.ClearPartialFallback();
        if (surface.IsPinned()) {
            surface.RotateSlot();
        }
        if (id<MTLTexture> tex = surface.Texture(); tex && renderpass_cache.UsesTexture(tex)) {
            renderpass_cache.EndRendering();
        }
        if (exact_full_surface) {
            surface.SetPendingClear(clear.value, 0u, 0u);
        } else {
            surface.SetPendingClear(clear.value, std::min<u32>(w, clear.texture_rect.right),
                                    std::min<u32>(h, clear.texture_rect.top));
        }
        if (surface.pixel_format == PixelFormat::D24S8) {
            surface.stencil_virtual = true;
            surface.stencil_value = clear.value.stencil;
        }
        return true;
    }

    surface.NotePartialWrite();
    surface.NoteWriteRect(clear.texture_rect.top, true, "clear");
    surface.MaterializeDeferredBlit();
    surface.MaterializePartialFallback();
    if (surface.IsPinned()) {
        DetachAndCopyForPartialWrite(surface);
    }
    surface.InvalidateUniformClear();
    surface.InvalidateOuterPadClear();
    if (surface.pixel_format == PixelFormat::D24S8 && surface.stencil_virtual) {
        surface.EnsureStencilMaterialized();
    }
    ClearTextureImmediate(surface, clear);
    return true;
}

void TextureRuntime::ClearTextureImmediate(Surface& surface, const VideoCore::TextureClear& clear) {
    FlushDeferredDepthCopiesForTexture(surface.Texture());
    surface.ClearPreStagedDepth();
    surface.populated_by_copy = false;
    surface.MarkCopyViewDirty();
    surface.InvalidateOuterPadClear();
    surface.EnsureMaterialized();
    id<MTLTexture> tex = surface.Texture();
    if (!tex) return;

    const bool is_color =
        (surface.type == SurfaceType::Color || surface.type == SurfaceType::Texture);
    VideoCore::TextureClear adj_clear = clear;
    if (is_color && (surface.pixel_format == PixelFormat::RGB565 ||
                     surface.pixel_format == PixelFormat::RGB8)) {
        adj_clear.value.color[3] = 1.0f;
    }
    if (!is_color && HasStencilFormat(tex.pixelFormat)) {
        surface.stencil_virtual = false;
    }
    if (!is_color) {
        surface.last_depth_pass_was_full_clear = false;
        surface.last_depth_pass_discarded = false;
        surface.last_depth_pass_slot = 0xFFu;
    }
    surface.InvalidateUniformClear();
    surface.InvalidateUploadedAlpha();
    blit_helper.ClearTextureRect(tex, adj_clear, is_color);
    const bool full_clear =
        clear.texture_level == 0u && clear.texture_layer == 0u &&
        clear.texture_rect.left == 0u && clear.texture_rect.bottom == 0u &&
        clear.texture_rect.right >= surface.GetScaledWidth() &&
        clear.texture_rect.top >= surface.GetScaledHeight();
    if (full_clear) {
        surface.uniform_clear_valid = true;
        surface.uniform_clear_value = adj_clear.value;
    }
}

bool TextureRuntime::CopyTextures(Surface& source, Surface& dest,
                                  std::span<const VideoCore::TextureCopy> copies) {
    if (copies.empty()) return true;
    source.last_used_frame = current_frame;
    dest.last_used_frame = current_frame;
    dest.InvalidateUniformClear();
    dest.InvalidateOuterPadClear();
    dest.InvalidateUploadedAlpha();
    dest.MarkCopyViewDirty();

    const bool whole_dest = [&] {
        if (dest.levels != 1 || dest.texture_type != TextureType::Texture2D) {
            return false;
        }
        const u32 dst_w = dest.GetScaledWidth();
        const u32 dst_h = dest.GetScaledHeight();
        if (copies.size() == 1) {
            const auto& c = copies[0];
            return c.dst_level == 0 && c.dst_layer == 0 && c.dst_offset.x == 0 &&
                   c.dst_offset.y == 0 && c.extent.width >= dst_w && c.extent.height >= dst_h;
        }
        if (copies.size() == 2) {
            const auto& a = copies[0];
            const auto& b = copies[1];
            if (a.dst_level == 0 && a.dst_layer == 0 && b.dst_level == 0 && b.dst_layer == 0 &&
                a.dst_offset.y == 0 && b.dst_offset.y == 0 && a.extent.height == dst_h &&
                b.extent.height == dst_h && a.extent.width + b.extent.width == dst_w) {
                const bool ab = (a.dst_offset.x == 0 && b.dst_offset.x == a.extent.width);
                const bool ba = (b.dst_offset.x == 0 && a.dst_offset.x == b.extent.width);
                return ab || ba;
            }
        }
        return false;
    }();

    const bool all_src_level0 = std::all_of(copies.begin(), copies.end(), [](const auto& c) {
        return c.src_level == 0 && c.src_layer == 0;
    });
    const bool both_d24s8 =
        (source.pixel_format == PixelFormat::D24S8 && dest.pixel_format == PixelFormat::D24S8);
    if ((dest.width == 256u && (dest.height == 512u || dest.height == 416u)) ||
        (dest.width == 128u && dest.height == 256u)) {
        if (whole_dest && source.width == dest.width && source.height == dest.height) {
            dest.has_upper_pad_write = source.has_upper_pad_write;
        } else {
            for (const auto& c : copies) {
                if (c.dst_level == 0) {
                    dest.NoteWriteRect(c.dst_offset.y + c.extent.height, true, "copy_dst");
                }
            }
        }
    }
    if (source.type == SurfaceType::Depth || source.type == SurfaceType::DepthStencil) {
        MarkPersistentDepth(source.addr, source.width, source.height, 180u, "copy_src");
        MarkFullClearDepthRead(source.addr, source.width, source.height, 300u, "copy_src");
        source.single_pass_clear_streak = 0;
        source.ResetFullClearDeadStoreStreaks();
    }
    if (dest.type == SurfaceType::Depth || dest.type == SurfaceType::DepthStencil) {
        MarkPersistentDepth(dest.addr, dest.width, dest.height, 180u, "copy_dst");
        dest.single_pass_clear_streak = 0;
        dest.last_depth_pass_was_full_clear = false;
        dest.last_depth_pass_discarded = false;
        dest.last_depth_pass_slot = 0xFFu;
    }

    // Defer whole-dest D24S8 copy out of an open render pass's depth attachment until pass end
    // or hazard: ExecutePendingDeferredDepthCopies runs the copy + pre-staging + early Flush() at
    // natural pass close without splitting full-res TBDR passes mid-frame.
    if (whole_dest && (copies.size() == 1 || copies.size() == 2) &&
        all_src_level0 && &source != &dest && both_d24s8 && source.sample_count == 1 &&
        dest.sample_count == 1 && !source.HasPendingClear() && !source.is_memoryless &&
        !source.HasDeferredBlit()) {
        source.EnsureCurrentHandle();
        id<MTLTexture> src_tex = source.Texture();
        id<MTLTexture> cur_dst_tex = dest.Texture();
        if (src_tex && renderpass_cache.UsesTexture(src_tex) &&
            renderpass_cache.ActiveDepthTexture() == src_tex &&
            (!cur_dst_tex || !renderpass_cache.UsesTexture(cur_dst_tex))) {
            if (pending_depth_copies.size() >= 8 || IsDeferredDepthCopyDest(src_tex) ||
                (cur_dst_tex && (IsDeferredDepthCopySource(cur_dst_tex) ||
                                 IsDeferredDepthCopyDest(cur_dst_tex)))) {
                FlushDeferredDepthCopies();
            }
            if (renderpass_cache.ActiveDepthTexture() == src_tex) {
                dest.ClearPreStagedDepth();
                dest.populated_by_copy = true;
                dest.ClearDeferredBlit();
                dest.has_pending_clear = false;
                if (dest.IsPinned()) {
                    dest.RotateSlot();
                }
                dest.EnsureCurrentHandle();
                id<MTLTexture> dst_tex = dest.Texture();
                if (dst_tex && dst_tex != src_tex && dst_tex.pixelFormat == src_tex.pixelFormat) {
                    DiscardDeferredDepthCopiesForDest(dst_tex);
                    if (source.stencil_virtual) {
                        dest.stencil_virtual = true;
                        dest.stencil_value = source.stencil_value;
                    } else {
                        dest.stencil_virtual = false;
                    }
                    const bool is_tiny_probe =
                        (dest.width <= PIPELINED_PROBE_MAX_DIM &&
                         dest.height <= PIPELINED_PROBE_MAX_DIM);
                    const bool want_pre_stage =
                        CanPreStageD24S8(dest) &&
                        (is_tiny_probe || FindLearnedD24S8(dest.addr) != nullptr ||
                         FindPipelinedD24S8Probe(dest.addr, dest.width, dest.height) != nullptr);
                    if (want_pre_stage) {
                        dest.pre_staged_depth = std::make_shared<PreStagedDepth>();
                    }
                    DeferredDepthCopy item{};
                    item.src_tex = src_tex;
                    item.dst_tex = dst_tex;
                    item.dst_stencil_view = dest.stencil_virtual ? nil : dest.RawStencilView();
                    item.copy_count = static_cast<u32>(copies.size());
                    for (u32 k = 0; k < item.copy_count; ++k) {
                        item.copies[k] = copies[k];
                    }
                    item.dst_width = dest.width;
                    item.dst_height = dest.height;
                    item.dst_addr = dest.addr;
                    item.dst_stencil_virtual = dest.stencil_virtual;
                    item.dst_stencil_value = dest.stencil_value;
                    item.want_pre_stage = want_pre_stage;
                    item.dst_pre_stage = dest.pre_staged_depth;
                    pending_depth_copies.push_back(std::move(item));
                    return true;
                }
            }
        }
    }

    if (id<MTLTexture> stex = source.Texture()) {
        if (IsDeferredDepthCopyDest(stex)) {
            FlushDeferredDepthCopies();
        }
    }
    if (id<MTLTexture> dtex = dest.Texture()) {
        if (whole_dest) {
            DiscardDeferredDepthCopiesForDest(dtex);
            if (IsDeferredDepthCopySource(dtex)) {
                FlushDeferredDepthCopies();
            }
        } else {
            FlushDeferredDepthCopiesForTexture(dtex);
        }
    }

    dest.ClearPreStagedDepth();
    dest.populated_by_copy = false;
    if (whole_dest && copies.size() == 1 &&
        PropagateClear(source, dest, copies[0].src_level, copies[0].src_layer)) {
        return true;
    }

    source.MaterializePartialFallback();
    source.EnsureMaterialized();
    if (whole_dest) {
        dest.ClearDeferredBlit();
        dest.ClearPartialFallback();
        dest.has_pending_clear = false;
        if (dest.IsPinned()) {
            dest.RotateSlot();
        }
        dest.EnsureCurrentHandle();
    } else {
        dest.MaterializeDeferredBlit();
        dest.MaterializePartialFallback();
        if (dest.IsPinned()) {
            DetachAndCopyForPartialWrite(dest);
        }
        dest.EnsureMaterialized();
    }
    id<MTLTexture> src_tex = source.Texture();
    id<MTLTexture> dst_tex = dest.Texture();
    if (!src_tex || !dst_tex) return false;

    if (both_d24s8) {
        if (whole_dest && &source != &dest && all_src_level0 && source.stencil_virtual) {
            dest.stencil_virtual = true;
            dest.stencil_value = source.stencil_value;
        } else {
            if (source.stencil_virtual) {
                source.EnsureStencilMaterialized();
            }
            if (!whole_dest && dest.stencil_virtual) {
                dest.EnsureStencilMaterialized();
            }
            dest.stencil_virtual = false;
        }
    } else if (dest.pixel_format == PixelFormat::D24S8) {
        if (!whole_dest && dest.stencil_virtual) {
            dest.EnsureStencilMaterialized();
        }
        dest.stencil_virtual = false;
    }

    renderpass_cache.EndRendering();
    scheduler.NoteTextureTouchedInCb4(src_tex);
    scheduler.NoteTextureTouchedInCb4(dst_tex);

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
        const auto encode_copies = [&](auto enc) {
            const u32 src_slices =
                (src_tex.textureType == MTLTextureTypeCube)
                    ? 6u
                    : static_cast<u32>(std::max<NSUInteger>(1u, src_tex.arrayLength));
            const u32 dst_slices =
                (dst_tex.textureType == MTLTextureTypeCube)
                    ? 6u
                    : static_cast<u32>(std::max<NSUInteger>(1u, dst_tex.arrayLength));
            for (const auto& copy : copies) {
                if (copy.src_level >= src_tex.mipmapLevelCount ||
                    copy.dst_level >= dst_tex.mipmapLevelCount || copy.src_layer >= src_slices ||
                    copy.dst_layer >= dst_slices) {
                    continue;
                }
                const u32 sw =
                    std::max<u32>(1u, static_cast<u32>(src_tex.width) >> copy.src_level);
                const u32 sh =
                    std::max<u32>(1u, static_cast<u32>(src_tex.height) >> copy.src_level);
                const u32 dw =
                    std::max<u32>(1u, static_cast<u32>(dst_tex.width) >> copy.dst_level);
                const u32 dh =
                    std::max<u32>(1u, static_cast<u32>(dst_tex.height) >> copy.dst_level);
                if (copy.src_offset.x >= sw || copy.src_offset.y >= sh ||
                    copy.dst_offset.x >= dw || copy.dst_offset.y >= dh) {
                    continue;
                }
                const u32 cw = std::min(
                    {copy.extent.width, sw - copy.src_offset.x, dw - copy.dst_offset.x});
                const u32 ch = std::min(
                    {copy.extent.height, sh - copy.src_offset.y, dh - copy.dst_offset.y});
                if (cw == 0 || ch == 0) continue;
                [enc copyFromTexture:src_tex
                         sourceSlice:copy.src_layer
                         sourceLevel:copy.src_level
                        sourceOrigin:MTLOriginMake(copy.src_offset.x, copy.src_offset.y, 0)
                          sourceSize:MTLSizeMake(cw, ch, 1)
                           toTexture:dst_tex
                    destinationSlice:copy.dst_layer
                    destinationLevel:copy.dst_level
                   destinationOrigin:MTLOriginMake(copy.dst_offset.x, copy.dst_offset.y, 0)];
            }
        };
        if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
            if (@available(iOS 26.0, *)) {
                id<MTL4ComputeCommandEncoder> enc4 =
                    (id<MTL4ComputeCommandEncoder>)scheduler.BeginComputeOrBlit4(
                        @"AzaharMetal.CopyTextures4");
                if (!enc4) return false;
                encode_copies(enc4);
                scheduler.EndComputeOrBlit4(enc4);
            }
#endif
        } else {
            id<MTLCommandBuffer> cmd = scheduler.CommandBuffer();
            if (!cmd) return false;
            id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
            blit.label = @"AzaharMetal.CopyTextures";
            encode_copies(blit);
            [blit endEncoding];
            scheduler.NoteNonPassCommand();
        }
    }

    // Series 13: asynchronously pre-stage learned small D24S8 readbacks (<= 32 KiB) into our
    // persistent shared ring right after the copy so subsequent Download() waits only on this tick!
    if (&source != &dest && dest.pixel_format == PixelFormat::D24S8 && dest.levels == 1 &&
        dest.texture_type == TextureType::Texture2D && dest.sample_count == 1) {
        if (whole_dest) {
            dest.populated_by_copy = true;
            const bool is_tiny_probe =
                (dest.width <= PIPELINED_PROBE_MAX_DIM && dest.height <= PIPELINED_PROBE_MAX_DIM);
            if (CanPreStageD24S8(dest) &&
                (is_tiny_probe || FindLearnedD24S8(dest.addr) != nullptr ||
                 FindPipelinedD24S8Probe(dest.addr, dest.width, dest.height) != nullptr)) {
                auto state = std::make_shared<PreStagedDepth>();
                if (auto slot = AcquirePreStageSlot(dest.width, dest.height, state)) {
                    const bool early_flush = RecordPreStageDepth(*slot, dest, state);
                    if (state->valid) {
                        dest.pre_staged_depth = std::move(state);
                        if (early_flush) {
                            scheduler.Flush();
                        }
                    }
                }
            }
        } else if (copies.size() == 1 &&
                   (FindLearnedD24S8(dest.addr) != nullptr ||
                    FindLearnedDirectD24S8(dest.addr) != nullptr)) {
            const auto& c = copies[0];
            if (c.dst_level == 0 && c.dst_layer == 0) {
                const u32 scale = std::max<u32>(1u, dest.res_scale);
                const u32 u_left = c.dst_offset.x / scale;
                const u32 u_bottom = c.dst_offset.y / scale;
                const u32 u_right = std::min<u32>(
                    dest.width, (c.dst_offset.x + c.extent.width + scale - 1u) / scale);
                const u32 u_top = std::min<u32>(
                    dest.height, (c.dst_offset.y + c.extent.height + scale - 1u) / scale);
                const Common::Rectangle<u32> sub_rect{u_left, u_top, u_right, u_bottom};
                if (CanPreStageD24S8Rect(dest, sub_rect)) {
                    auto state = std::make_shared<PreStagedDepth>();
                    if (auto slot = AcquirePreStageSlot(sub_rect.GetWidth(), sub_rect.GetHeight(),
                                                        state)) {
                        const bool early_flush =
                            RecordPreStageDepth(*slot, dest, state, sub_rect);
                        if (state->valid) {
                            dest.pre_staged_depth = std::move(state);
                            if (early_flush) {
                                scheduler.Flush();
                            }
                        }
                    }
                }
            }
        }
    }
    return true;
}

bool TextureRuntime::BlitTextures(Surface& source, Surface& dest,
                                  const VideoCore::TextureBlit& blit) {
    source.last_used_frame = current_frame;
    dest.last_used_frame = current_frame;
    dest.InvalidateUniformClear();
    dest.InvalidateOuterPadClear();
    dest.InvalidateUploadedAlpha();
    dest.MarkCopyViewDirty();
    if (source.type == SurfaceType::Depth || source.type == SurfaceType::DepthStencil) {
        MarkPersistentDepth(source.addr, source.width, source.height, 180u, "blit_src");
        MarkFullClearDepthRead(source.addr, source.width, source.height, 300u, "blit_src");
        source.single_pass_clear_streak = 0;
        source.ResetFullClearDeadStoreStreaks();
    }
    if (dest.type == SurfaceType::Depth || dest.type == SurfaceType::DepthStencil) {
        dest.last_depth_pass_was_full_clear = false;
        dest.last_depth_pass_discarded = false;
        dest.last_depth_pass_slot = 0xFFu;
    }
    FlushDeferredDepthCopiesForTexture(source.Texture());
    FlushDeferredDepthCopiesForTexture(dest.Texture());
    const auto& src = blit.src_rect;
    const auto& dst = blit.dst_rect;
    const u32 src_w = src.right > src.left ? (src.right - src.left) : (src.left - src.right);
    const u32 src_h = src.top > src.bottom ? (src.top - src.bottom) : (src.bottom - src.top);
    const u32 dst_w = dst.right > dst.left ? (dst.right - dst.left) : 0u;
    const u32 dst_h = dst.top > dst.bottom ? (dst.top - dst.bottom) : 0u;
    const bool whole_dest =
        blit.dst_level == 0 && blit.dst_layer == 0 && dst.left == 0 && dst.bottom == 0 &&
        dst_w == dest.GetScaledWidth() && dst_h == dest.GetScaledHeight() && dest.levels == 1 &&
        dest.texture_type == TextureType::Texture2D;
    if (blit.dst_level == 0 &&
        ((dest.width == 256u && (dest.height == 512u || dest.height == 416u)) ||
         (dest.width == 128u && dest.height == 256u))) {
        if (whole_dest && source.width == dest.width && source.height == dest.height) {
            dest.has_upper_pad_write = source.has_upper_pad_write;
        } else {
            dest.NoteWriteRect(std::max(dst.top, dst.bottom), true, "blit_dst");
        }
    }

    // Tier 1: propagate pending whole-surface clear without materializing either surface.
    if (whole_dest && PropagateClear(source, dest, blit.src_level, blit.src_layer)) {
        return true;
    }

    // Tier 2: zero-copy deferred display-transfer blit (avoids full-res fragment blit passes
    // and lazy-defers allocating destination Scaled textures used only for Present!).
    const bool exact_color_copy =
        source.sample_count == 1 && dest.sample_count == 1 && !source.IsCustom() &&
        !dest.IsCustom() && &source != &dest &&
        (source.type == SurfaceType::Color || source.type == SurfaceType::Texture) &&
        dest.type == SurfaceType::Color && blit.src_level == 0 && blit.src_layer == 0 &&
        source.texture_type == TextureType::Texture2D && src_w > 0 && src_h > 0 &&
        src_w == dst_w && src_h == dst_h &&
        std::max(src.left, src.right) <= source.GetScaledWidth() &&
        std::max(src.bottom, src.top) <= source.GetScaledHeight();
    const auto is_rgb_only = [](PixelFormat pf) noexcept {
        return pf == PixelFormat::RGB565 || pf == PixelFormat::RGB8;
    };
    const bool format_compat =
        (source.traits.native == dest.traits.native) ||
        (is_rgb_only(source.pixel_format) && is_rgb_only(dest.pixel_format));
    if (exact_color_copy && whole_dest && format_compat &&
        source.levels == 1) {
        source.NoteBlitAwaitingFirstWrite(dest.width, dest.height);
    }
    const bool t2_eligible =
        exact_color_copy && whole_dest && format_compat && source.levels == 1 &&
        source.BlitDetachStreak(dest.width, dest.height) < 2u;
    if (IsDiagMainTarget(source.width, source.height)) {
        static constexpr std::array<u64, 5> kMk7ClrFrames{240u, 600u, 1200u, 2400u, 4200u};
        if (diag_blit_stage < kMk7ClrFrames.size() && current_frame >= kMk7ClrFrames[diag_blit_stage]) {
            diag_blit_frame = current_frame;
            ++diag_blit_stage;
            diag_blit_count = 0u;
        }
        if (diag_blit_frame != 0u && current_frame == diag_blit_frame && diag_blit_count < 2u) {
            ++diag_blit_count;
            instance.EmitDiagnostic(
                "rb-metal-mk7clr",
                fmt::format(
                    "blit f={} src=0x{:08x}({}x{}) dst=0x{:08x}({}x{}) exact={} whole={} "
                    "fmt_ok={} lvl={} pds={} t2={} sr={},{},{},{} dr={},{},{},{} slots={}",
                    current_frame, static_cast<u32>(source.addr), source.width, source.height,
                    static_cast<u32>(dest.addr), dest.width, dest.height,
                    exact_color_copy ? 1u : 0u, whole_dest ? 1u : 0u, format_compat ? 1u : 0u,
                    source.levels,
                    static_cast<u32>(source.BlitDetachStreak(dest.width, dest.height)),
                    t2_eligible ? 1u : 0u, src.left, src.bottom, src.right, src.top, dst.left,
                    dst.bottom, dst.right, dst.top, source.FormatBlitDetachSlots()));
        }
    }
    if (t2_eligible) {
        const u32 src_max_r = std::max(src.left, src.right);
        const u32 src_max_t = std::max(src.bottom, src.top);
        if (!source.PartialFallbackCoversRead(src_max_r, src_max_t)) {
            source.MaterializePartialFallback();
        }
        source.EnsureMaterialized();
        id<MTLTexture> src_tex = source.Texture();
        if (src_tex) {
            if (renderpass_cache.UsesTexture(src_tex)) {
                renderpass_cache.EndRendering();
            }
            dest.ClearPreStagedDepth();
            dest.populated_by_copy = false;
            dest.has_pending_clear = false;
            dest.ClearDeferredBlit();
            dest.ClearPartialFallback();
            if (dest.IsPinned()) {
                dest.RotateSlot();
            }
            if (!source.current_pin || source.current_pin->texture != src_tex) {
                source.current_pin = std::make_shared<PinnedTexture>();
                source.current_pin->runtime = this;
                source.current_pin->texture = src_tex;
                source.current_pin->width = source.GetScaledWidth();
                source.current_pin->height = source.GetScaledHeight();
                source.current_pin->create_tick = GetResourceTick();
                instance.RegisterAllocation(src_tex);
            }
            dest.deferred_blit = Surface::DeferredBlit{
                .pin = source.current_pin,
                .src_rect = src,
                .dst_rect = dst,
            };
            return true;
        }
    }

    if (whole_dest) {
        dest.ClearPreStagedDepth();
        dest.populated_by_copy = false;
        dest.ClearDeferredBlit();
        dest.ClearPartialFallback();
        dest.has_pending_clear = false;
        if (dest.IsPinned()) {
            dest.RotateSlot();
        }
        dest.EnsureCurrentHandle();
    } else {
        dest.MaterializeDeferredBlit();
        dest.MaterializePartialFallback();
        if (dest.IsPinned()) {
            DetachAndCopyForPartialWrite(dest);
        }
        dest.EnsureMaterialized();
    }
    if (!source.PartialFallbackCoversRead(std::max(src.left, src.right),
                                          std::max(src.bottom, src.top))) {
        source.MaterializePartialFallback();
    }

    // Tier 3: unflipped 1:1 color copy uses native Metal DMA blit instead of a fragment pass.
    if (source.sample_count == 1 && dest.sample_count == 1 && !source.IsCustom() &&
        !dest.IsCustom() && &source != &dest && source.type != SurfaceType::Depth &&
        source.type != SurfaceType::DepthStencil && dest.type != SurfaceType::Depth &&
        dest.type != SurfaceType::DepthStencil && source.traits.native == dest.traits.native &&
        src.right > src.left && src.top > src.bottom && dst.right > dst.left &&
        dst.top > dst.bottom && src_w == dst_w && src_h == dst_h) {
        const VideoCore::TextureCopy copy{
            .src_level = blit.src_level,
            .dst_level = blit.dst_level,
            .src_layer = blit.src_layer,
            .dst_layer = blit.dst_layer,
            .src_offset = {src.left, src.bottom},
            .dst_offset = {dst.left, dst.bottom},
            .extent = {src_w, src_h},
        };
        return CopyTextures(source, dest, copy);
    }

    const bool ok = blit_helper.BlitTextures(source, dest, blit);
    if (ok && whole_dest && &source != &dest && dest.pixel_format == PixelFormat::D24S8) {
        dest.populated_by_copy = true;
        const bool is_tiny_probe =
            (dest.width <= PIPELINED_PROBE_MAX_DIM && dest.height <= PIPELINED_PROBE_MAX_DIM);
        if (CanPreStageD24S8(dest) &&
            (is_tiny_probe || FindLearnedD24S8(dest.addr) != nullptr ||
             FindPipelinedD24S8Probe(dest.addr, dest.width, dest.height) != nullptr)) {
            auto state = std::make_shared<PreStagedDepth>();
            if (auto slot = AcquirePreStageSlot(dest.width, dest.height, state)) {
                const bool early_flush = RecordPreStageDepth(*slot, dest, state);
                if (state->valid) {
                    dest.pre_staged_depth = std::move(state);
                    if (early_flush) {
                        scheduler.Flush();
                    }
                }
            }
        }
    }
    return ok;
}

bool TextureRuntime::Reinterpret(Surface& source, Surface& dest,
                                 const VideoCore::TextureCopy& copy) {
    if (source.type == SurfaceType::Depth || source.type == SurfaceType::DepthStencil) {
        MarkPersistentDepth(source.addr, source.width, source.height, 180u, "reint_src");
        MarkFullClearDepthRead(source.addr, source.width, source.height, 300u, "reint_src");
        source.single_pass_clear_streak = 0;
        source.ResetFullClearDeadStoreStreaks();
    }
    if (dest.type == SurfaceType::Depth || dest.type == SurfaceType::DepthStencil) {
        dest.last_depth_pass_was_full_clear = false;
        dest.last_depth_pass_discarded = false;
        dest.last_depth_pass_slot = 0xFFu;
    }
    FlushDeferredDepthCopiesForTexture(source.Texture());
    FlushDeferredDepthCopiesForTexture(dest.Texture());
    const bool whole_dest =
        copy.dst_level == 0 && copy.dst_layer == 0 && copy.dst_offset.x == 0 &&
        copy.dst_offset.y == 0 && copy.extent.width >= dest.GetScaledWidth() &&
        copy.extent.height >= dest.GetScaledHeight() && dest.levels == 1 &&
        dest.texture_type == TextureType::Texture2D;
    source.MaterializePartialFallback();
    source.EnsureMaterialized();
    dest.InvalidateUniformClear();
    dest.InvalidateOuterPadClear();
    dest.InvalidateUploadedAlpha();
    dest.MarkCopyViewDirty();
    if (whole_dest) {
        dest.ClearPreStagedDepth();
        dest.populated_by_copy = false;
        dest.ClearDeferredBlit();
        dest.ClearPartialFallback();
        dest.has_pending_clear = false;
        if (dest.IsPinned()) {
            dest.RotateSlot();
        }
        dest.EnsureCurrentHandle();
    } else {
        dest.MaterializeDeferredBlit();
        dest.MaterializePartialFallback();
        if (dest.IsPinned()) {
            DetachAndCopyForPartialWrite(dest);
        }
        dest.EnsureMaterialized();
    }
    if (source.pixel_format == PixelFormat::D24S8 && dest.pixel_format == PixelFormat::RGBA8) {
        instance.Metrics().RecordPicaStat(PicaDiagStat::ReintD24ToRgba);
        return blit_helper.ConvertDS24S8ToRGBA8(source, dest, copy);
    }
    if (source.pixel_format == PixelFormat::RGBA8 && dest.pixel_format == PixelFormat::D24S8) {
        instance.Metrics().RecordPicaStat(PicaDiagStat::ReintRgbaToD24);
        return blit_helper.ConvertRGBA8ToD24S8(source, dest, copy);
    }
    if (IsPacked16Format(source.pixel_format) && IsPacked16Format(dest.pixel_format)) {
        instance.Metrics().RecordPicaStat(PicaDiagStat::ReintP16);
        return blit_helper.ReinterpretPacked16(source, dest, copy);
    }
    return false;
}

void TextureRuntime::GenerateMipmaps(Surface& surface) {
    surface.EnsureMaterialized();
    id<MTLTexture> tex = surface.Texture();
    if (!tex || tex.mipmapLevelCount <= 1) return;
    if (VideoCore::IsCustomFormatCompressed(surface.custom_format)) return;
    surface.MarkCopyViewDirty();
    if (surface.uploaded_alpha_valid && (surface.level_min_alpha_known_mask & 1u) != 0u &&
        surface.levels <= Surface::kMaxTrackedAlphaLevels) {
        const u8 base_min = surface.level_min_alpha[0];
        for (u32 lvl = 1u; lvl < surface.levels; ++lvl) {
            surface.level_min_alpha[lvl] = base_min;
            surface.level_min_alpha_known_mask |= static_cast<u16>(1u << lvl);
        }
    } else {
        surface.InvalidateUploadedAlpha();
    }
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
        runtime.RegisterSurface(this);
        registered_in_runtime = true;
        last_used_frame = runtime.CurrentFrame();
        return;
    }
    runtime.RegisterSurface(this);
    registered_in_runtime = true;
    last_used_frame = runtime.CurrentFrame();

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
    // Apple Silicon lossless texture compression: do NOT attach ShaderWrite / PixelFormatView
    // to regular 2D RGBA8 render targets (which disables hardware lossless compression!).
    // Enable them only for shadow targets, cubemaps, or addresses previously seen using storage.
    const bool want_storage =
        (format == MTLPixelFormatRGBA8Unorm) &&
        (True(flags & VideoCore::SurfaceFlagBits::ShadowSource) ||
         runtime.WantsShaderStorage(addr, width, height));
    const bool want_stencil_view =
        HasStencilFormat(format) && runtime.WantsStencilView(addr, width, height);
    stencil_view_capable = want_stencil_view;
    if (want_storage) {
        usage |= MTLTextureUsagePixelFormatView | MTLTextureUsageShaderWrite;
        shader_storage = true;
    } else if (want_stencil_view || texture_type == TextureType::CubeMap) {
        usage |= MTLTextureUsagePixelFormatView;
    }

    // Lazily allocate the scaled handle on first actual render/upload/blit use so clear-only or
    // zero-copy deferred display-transfer targets (e.g. LCD double buffers at 10x) allocate 0 bytes!
    // Fidelity rule: persistent cache depth surfaces MUST use MTLStorageModePrivate because 3DS
    // titles resume depth passes (e.g. MK7 Pass 2), copy D24S8 probes, and reinterpret D24S8.
    if (res_scale != 1) {
        is_memoryless = false;
        current = Type::Scaled;
    } else {
        handles[Type::Base].Create(width, height, levels, texture_type, format, 1, usage,
                                   MTLStorageModePrivate, {}, TexAllocSite::BaseInit);
        current = Type::Base;
    }
}

Surface::Surface(TextureRuntime& runtime_, const VideoCore::SurfaceBase& surface,
                 const VideoCore::Material* mat)
    : SurfaceBase{surface}, runtime{runtime_}, instance{runtime_.GetInstance()},
      scheduler{runtime_.GetScheduler()}, traits{instance.GetTraits(mat->format)},
      handles{Handle(instance), Handle(instance), Handle(instance), Handle(instance),
              Handle(instance)} {
    runtime.RegisterSurface(this);
    registered_in_runtime = true;
    last_used_frame = runtime.CurrentFrame();
    if (!traits.transfer_support || !mat) {
        return;
    }
    const MTLPixelFormat format = traits.native;
    const MTLTextureUsage usage = MTLTextureUsageShaderRead;
    handles[Type::Base].Create(mat->width, mat->height, levels, texture_type, format, 1, usage,
                               MTLStorageModePrivate, {}, TexAllocSite::BaseInit);
    if (mat->Map(MapType::Normal)) {
        handles[Type::Custom].Create(mat->width, mat->height, levels, texture_type, format, 1,
                                     usage, MTLStorageModePrivate, {}, TexAllocSite::BaseInit);
    }
    current = Type::Base;
}

Surface::Surface(Surface&& other) noexcept
    : SurfaceBase{std::move(other)}, runtime{other.runtime}, instance{other.instance},
      scheduler{other.scheduler}, traits{std::move(other.traits)},
      handles{std::move(other.handles)}, current{std::exchange(other.current, Type::Base)},
      is_framebuffer{std::exchange(other.is_framebuffer, false)},
      is_storage{std::exchange(other.is_storage, false)},
      shader_storage{std::exchange(other.shader_storage, false)},
      stencil_view_capable{std::exchange(other.stencil_view_capable, false)},
      is_memoryless{std::exchange(other.is_memoryless, false)},
      has_pending_clear{std::exchange(other.has_pending_clear, false)},
      pending_clear_value{std::exchange(other.pending_clear_value, VideoCore::ClearValue{})},
      pending_clear_w{std::exchange(other.pending_clear_w, 0u)},
      pending_clear_h{std::exchange(other.pending_clear_h, 0u)},
      uniform_clear_valid{std::exchange(other.uniform_clear_valid, false)},
      uniform_clear_value{std::exchange(other.uniform_clear_value, VideoCore::ClearValue{})},
      stencil_virtual{std::exchange(other.stencil_virtual, false)},
      stencil_value{std::exchange(other.stencil_value, 0)},
      stencil_write_frame{std::exchange(other.stencil_write_frame, 0)},
      pre_staged_depth{std::move(other.pre_staged_depth)},
      last_pre_stage_tick{std::exchange(other.last_pre_stage_tick, 0)},
      populated_by_copy{std::exchange(other.populated_by_copy, false)},
      current_pin{std::move(other.current_pin)}, ring_slots{std::move(other.ring_slots)},
      next_ring_gen{std::exchange(other.next_ring_gen, 1u)},
      deferred_blit{std::move(other.deferred_blit)},
      last_used_frame{std::exchange(other.last_used_frame, 0)},
      last_slot_alloc_frame{std::exchange(other.last_slot_alloc_frame, 0)},
      base_handle_last_used_frame{std::exchange(other.base_handle_last_used_frame, 0)},
      copy_handle_last_used_frame{std::exchange(other.copy_handle_last_used_frame, 0)},
      copy_view_dirty{std::exchange(other.copy_view_dirty, true)},
      copy_view_full_dirty{std::exchange(other.copy_view_full_dirty, true)},
      copy_dirty_x0{std::exchange(other.copy_dirty_x0, 0u)},
      copy_dirty_y0{std::exchange(other.copy_dirty_y0, 0u)},
      copy_dirty_x1{std::exchange(other.copy_dirty_x1, 0u)},
      copy_dirty_y1{std::exchange(other.copy_dirty_y1, 0u)},
      copy_view_src_ptr{std::exchange(other.copy_view_src_ptr, nullptr)},
      copy_view_gen{std::exchange(other.copy_view_gen, 0u)},
      depth_pass_count_in_frame{std::exchange(other.depth_pass_count_in_frame, 0)},
      depth_loaded_in_frame{std::exchange(other.depth_loaded_in_frame, false)},
      single_pass_clear_streak{std::exchange(other.single_pass_clear_streak, 0)},
      last_depth_pass_was_full_clear{std::exchange(other.last_depth_pass_was_full_clear, false)},
      last_depth_pass_discarded{std::exchange(other.last_depth_pass_discarded, false)},
      last_depth_pass_slot{std::exchange(other.last_depth_pass_slot, 0xFFu)},
      full_clear_dead_store_streak{std::exchange(other.full_clear_dead_store_streak, {})},
      last_full_clear_discard_frame{std::exchange(other.last_full_clear_discard_frame, 0)},
      has_upper_pad_write{std::exchange(other.has_upper_pad_write, false)},
      blit_detach_slots{std::exchange(other.blit_detach_slots, {})},
      last_blit_detach_slot{std::exchange(other.last_blit_detach_slot, 0xFFu)},
      partial_fallback_pin{std::move(other.partial_fallback_pin)},
      partial_valid_w{std::exchange(other.partial_valid_w, 0u)},
      partial_valid_h{std::exchange(other.partial_valid_h, 0u)},
      last_identity_pin_frame{std::exchange(other.last_identity_pin_frame, 0u)},
      identity_pin_detach_streak{std::exchange(other.identity_pin_detach_streak, 0u)},
      last_render_frame{std::exchange(other.last_render_frame, ~u64{0})},
      render_frame_count{std::exchange(other.render_frame_count, 0u)},
      level_min_alpha{other.level_min_alpha},
      level_min_alpha_known_mask{std::exchange(other.level_min_alpha_known_mask, 0u)},
      uploaded_alpha_valid{std::exchange(other.uploaded_alpha_valid, false)} {
    if (other.registered_in_runtime) {
        runtime.UnregisterSurface(&other);
        other.registered_in_runtime = false;
    }
    runtime.RegisterSurface(this);
    registered_in_runtime = true;
}

Surface::~Surface() {
    if (registered_in_runtime) {
        runtime.UnregisterSurface(this);
        registered_in_runtime = false;
    }
    ClearPreStagedDepth();
    ClearDeferredBlit();
    ClearPartialFallback();
    id<MTLTexture> pinned_current_tex = nil;
    if (current_pin) {
        if (current_pin.use_count() > 1) {
            current_pin->detached = true;
            pinned_current_tex = current_pin->texture;
        }
        current_pin.reset();
    }
    DetachAllPins();
    for (auto& h : handles) {
        runtime.RetireHandle(h, pinned_current_tex);
    }
}

void Surface::DetachAllPins() noexcept {
    if (current_pin) {
        if (current_pin.use_count() > 1) {
            current_pin->detached = true;
        }
        current_pin.reset();
    }
    for (auto& slot : ring_slots) {
        if (slot.pin && slot.pin.use_count() > 1) {
            slot.pin->detached = true;
            runtime.RetireHandle(slot.handle, slot.pin->texture);
        } else {
            runtime.RetireHandle(slot.handle);
        }
    }
    ring_slots.clear();
}

void Surface::SetPendingClear(const VideoCore::ClearValue& val, u32 clear_w,
                              u32 clear_h) noexcept {
    if (uniform_clear_valid && !has_pending_clear && !HasDeferredBlit() && !IsPinned()) {
        if (IsDepthFormat(traits.native)) {
            const bool depth_same = std::fabs(val.depth - uniform_clear_value.depth) <= 1e-6f;
            const bool stencil_same =
                (pixel_format != PixelFormat::D24S8) ||
                (val.stencil == uniform_clear_value.stencil);
            if (depth_same && stencil_same) {
                return;
            }
        } else if (type == SurfaceType::Color || type == SurfaceType::Texture) {
            const auto to_u8 = [](f32 c) -> s32 {
                return static_cast<s32>(std::lround(std::clamp(c, 0.0f, 1.0f) * 255.0f));
            };
            const bool rgb_same =
                to_u8(val.color[0]) == to_u8(uniform_clear_value.color[0]) &&
                to_u8(val.color[1]) == to_u8(uniform_clear_value.color[1]) &&
                to_u8(val.color[2]) == to_u8(uniform_clear_value.color[2]);
            const bool no_alpha =
                (pixel_format == PixelFormat::RGB565 || pixel_format == PixelFormat::RGB8);
            const bool a_same =
                no_alpha || (to_u8(val.color[3]) == to_u8(uniform_clear_value.color[3]));
            if (rgb_same && a_same) {
                return;
            }
        }
    }
    uniform_clear_valid = false;
    if (has_pending_clear) {
        pending_clear_w =
            (pending_clear_w == 0u || clear_w == 0u) ? 0u : std::max(pending_clear_w, clear_w);
        pending_clear_h =
            (pending_clear_h == 0u || clear_h == 0u) ? 0u : std::max(pending_clear_h, clear_h);
    } else {
        pending_clear_w = clear_w;
        pending_clear_h = clear_h;
    }
    has_pending_clear = true;
    pending_clear_value = val;
    MarkCopyViewDirty();
}

void Surface::EnsureCurrentHandle() {
    if (handles[current].Texture() != nil || pixel_format == PixelFormat::Invalid ||
        !traits.transfer_support) {
        return;
    }
    if (current == Type::Base) {
        EnsureBaseHandle();
        return;
    }
    if (current == Type::Scaled) {
        const MTLPixelFormat format = traits.native;
        const bool is_depth = IsDepthFormat(format);
        MTLTextureUsage usage = MTLTextureUsageShaderRead;
        if (traits.attachment_support || !is_depth) {
            usage |= MTLTextureUsageRenderTarget;
        }
        if (shader_storage && format == MTLPixelFormatRGBA8Unorm) {
            usage |= MTLTextureUsagePixelFormatView | MTLTextureUsageShaderWrite;
        } else if ((HasStencilFormat(format) && stencil_view_capable) ||
                   texture_type == TextureType::CubeMap) {
            usage |= MTLTextureUsagePixelFormatView;
        }
        handles[Type::Scaled].Create(GetScaledWidth(), GetScaledHeight(), levels, texture_type,
                                     format, 1, usage, MTLStorageModePrivate, {},
                                     TexAllocSite::EnsureScaled, &runtime);
        is_memoryless = false;
        InvalidateUniformClear();
        MarkCopyViewDirty();
    }
}

void Surface::MaterializeDeferredBlit() {
    if (!deferred_blit.pin) {
        return;
    }
    auto pin = std::move(deferred_blit.pin);
    const VideoCore::TextureBlit blit{
        .src_level = 0,
        .dst_level = 0,
        .src_layer = 0,
        .dst_layer = 0,
        .src_rect = deferred_blit.src_rect,
        .dst_rect = deferred_blit.dst_rect,
    };
    has_pending_clear = false;
    pending_clear_w = 0u;
    pending_clear_h = 0u;
    InvalidateUniformClear();
    InvalidateOuterPadClear();
    InvalidateUploadedAlpha();
    MarkCopyViewDirty();
    EnsureCurrentHandle();
    id<MTLTexture> dst_tex = handles[current].Texture();
    if (pin->texture && dst_tex) {
        const u32 sw = blit.src_rect.right > blit.src_rect.left
                           ? (blit.src_rect.right - blit.src_rect.left)
                           : (blit.src_rect.left - blit.src_rect.right);
        const u32 sh = blit.src_rect.top > blit.src_rect.bottom
                           ? (blit.src_rect.top - blit.src_rect.bottom)
                           : (blit.src_rect.bottom - blit.src_rect.top);
        const u32 dw = blit.dst_rect.right > blit.dst_rect.left
                           ? (blit.dst_rect.right - blit.dst_rect.left)
                           : 0u;
        const u32 dh = blit.dst_rect.top > blit.dst_rect.bottom
                           ? (blit.dst_rect.top - blit.dst_rect.bottom)
                           : 0u;
        const bool linear = (sw != dw || sh != dh);
        runtime.blit_helper.BlitColorTexture(pin->texture, 0, 0, dst_tex, 0, 0, blit, linear, 0);
        pin->last_read_tick = scheduler.CurrentTick();
    }
}

void Surface::MaterializePartialFallback() {
    if (!partial_fallback_pin) {
        return;
    }
    auto pin = std::move(partial_fallback_pin);
    const u32 vw = partial_valid_w;
    const u32 vh = partial_valid_h;
    partial_valid_w = 0u;
    partial_valid_h = 0u;
    FlushPendingClearIfAny();
    EnsureCurrentHandle();
    id<MTLTexture> src_tex = pin->texture;
    id<MTLTexture> dst_tex = handles[current].Texture();
    if (!src_tex || !dst_tex || src_tex == dst_tex ||
        src_tex.width != dst_tex.width || src_tex.height != dst_tex.height ||
        src_tex.pixelFormat != dst_tex.pixelFormat) {
        return;
    }
    const u32 tw = static_cast<u32>(dst_tex.width);
    const u32 th = static_cast<u32>(dst_tex.height);
    const u32 cw = std::min(vw, tw);
    const u32 ch = std::min(vh, th);
    if (cw >= tw && ch >= th) {
        return;
    }
    runtime.renderpass_cache.EndRendering();
    MarkCopyViewDirty();
    InvalidateUniformClear();
    InvalidateOuterPadClear();
    @autoreleasepool {
        scheduler.NoteTextureTouchedInCb4(src_tex);
        scheduler.NoteTextureTouchedInCb4(dst_tex);
        const auto encode_strips = [&](auto enc) {
            if (cw < tw && ch > 0u) {
                [enc copyFromTexture:src_tex
                         sourceSlice:0
                         sourceLevel:0
                        sourceOrigin:MTLOriginMake(cw, 0, 0)
                          sourceSize:MTLSizeMake(tw - cw, ch, 1)
                           toTexture:dst_tex
                    destinationSlice:0
                    destinationLevel:0
                   destinationOrigin:MTLOriginMake(cw, 0, 0)];
            }
            if (ch < th) {
                [enc copyFromTexture:src_tex
                         sourceSlice:0
                         sourceLevel:0
                        sourceOrigin:MTLOriginMake(0, ch, 0)
                          sourceSize:MTLSizeMake(tw, th - ch, 1)
                           toTexture:dst_tex
                    destinationSlice:0
                    destinationLevel:0
                   destinationOrigin:MTLOriginMake(0, ch, 0)];
            }
        };
        bool copied = false;
        if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
            if (@available(iOS 26.0, *)) {
                if (id<MTL4ComputeCommandEncoder> enc4 =
                        (id<MTL4ComputeCommandEncoder>)scheduler.BeginComputeOrBlit4(
                            @"AzaharMetal.PartialFallbackCopy4")) {
                    encode_strips(enc4);
                    scheduler.EndComputeOrBlit4(enc4);
                    copied = true;
                }
            }
#endif
        } else if (id<MTLCommandBuffer> cmd = scheduler.CommandBuffer()) {
            id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
            blit.label = @"AzaharMetal.PartialFallbackCopy";
            encode_strips(blit);
            [blit endEncoding];
            scheduler.NoteNonPassCommand();
            copied = true;
        }
        if (copied) {
            pin->last_read_tick = scheduler.CurrentTick();
        }
    }
}

void Surface::RotateSlot() {
    runtime.FlushDeferredDepthCopiesForTexture(Texture());
    EnsureCurrentHandle();
    ClearPreStagedDepth();
    InvalidateUniformClear();
    MarkCopyViewDirty();
    const u32 avail_mb = instance.Metrics().last_avail_ram_mb.load(std::memory_order_relaxed);
    const u32 ram_x10 = instance.Metrics().last_ram_mb_x10.load(std::memory_order_relaxed);
    const bool ram_pressure = (avail_mb > 0u && avail_mb < 1600u) || (ram_x10 >= 24000u);
    constexpr std::size_t MaxRingSlots = 4;
    const std::size_t MaxPinnedRingSlots = ram_pressure ? 5u : 6u;
    const std::size_t SteadyRingSlots = 2u;
    constexpr u64 IdleRetireFrames = 600;
    last_used_frame = runtime.CurrentFrame();

    u64 free_tick = runtime.KnownCompletedTick();
    std::size_t reused_idx = ring_slots.size();
    for (std::size_t i = 0; i < ring_slots.size(); ++i) {
        const RingSlot& slot = ring_slots[i];
        if ((!slot.pin || slot.pin.use_count() == 1) && runtime.IsPinGpuDone(slot.pin, free_tick)) {
            reused_idx = i;
            break;
        }
    }
    if (reused_idx == ring_slots.size() && ring_slots.size() >= MaxRingSlots) {
        std::size_t best_idx = ring_slots.size();
        u64 best_read = ~u64{0};
        u64 best_present = ~u64{0};
        for (std::size_t i = 0; i < ring_slots.size(); ++i) {
            const RingSlot& slot = ring_slots[i];
            if (slot.pin && slot.pin.use_count() > 1) {
                continue;
            }
            id<MTLTexture> tex = slot.handle.Texture();
            if (tex && runtime.GetRenderpassCache().UsesTexture(tex)) {
                continue;
            }
            const u64 r_tick = slot.pin ? slot.pin->last_read_tick : 0u;
            const u64 p_tick = slot.pin ? slot.pin->last_present_tick : 0u;
            if (best_idx == ring_slots.size() || r_tick < best_read ||
                (r_tick == best_read && p_tick < best_present)) {
                best_idx = i;
                best_read = r_tick;
                best_present = p_tick;
            }
        }
        if (best_idx < ring_slots.size()) {
            if (ring_slots[best_idx].pin) {
                if (ring_slots[best_idx].pin->last_read_tick != 0) {
                    scheduler.Wait(ring_slots[best_idx].pin->last_read_tick, WaitReason::SlotReuse);
                }
                if (ring_slots[best_idx].pin->last_present_tick != 0) {
                    scheduler.WaitPresent4(ring_slots[best_idx].pin->last_present_tick,
                                           WaitReason::SlotReuse);
                }
            }
            free_tick = runtime.KnownCompletedTick();
            reused_idx = best_idx;
        }
    }
    if (reused_idx < ring_slots.size()) {
        last_slot_alloc_frame = last_used_frame;
        RingSlot& slot = ring_slots[reused_idx];
        Handle reused = std::move(slot.handle);
        const u32 reused_gen = slot.gen;
        slot.handle = std::move(handles[current]);
        slot.gen = view_generation;
        slot.last_used_frame = last_used_frame;
        slot.pin = std::move(current_pin);
        handles[current] = std::move(reused);
        view_generation = reused_gen;
        current_pin.reset();

        if (ring_slots.size() > SteadyRingSlots) {
            for (std::size_t i = ring_slots.size();
                 i-- > 0 && ring_slots.size() > SteadyRingSlots;) {
                if (i == reused_idx) {
                    continue;
                }
                RingSlot& extra = ring_slots[i];
                const bool unpinned = !extra.pin || extra.pin.use_count() == 1;
                const bool gpu_done = runtime.IsPinGpuDone(extra.pin, free_tick);
                const bool idle_long = (last_used_frame >= extra.last_used_frame + IdleRetireFrames);
                if (unpinned && gpu_done && idle_long) {
                    runtime.RetireHandle(extra.handle);
                    extra.pin.reset();
                    ring_slots.erase(ring_slots.begin() + static_cast<std::ptrdiff_t>(i));
                    if (i < reused_idx) {
                        --reused_idx;
                    }
                }
            }
        }
        return;
    }

    last_slot_alloc_frame = last_used_frame;

    const MTLPixelFormat format = traits.native;
    const bool is_depth = IsDepthFormat(format);
    MTLTextureUsage usage = MTLTextureUsageShaderRead;
    if (traits.attachment_support || !is_depth) {
        usage |= MTLTextureUsageRenderTarget;
    }
    if (shader_storage && format == MTLPixelFormatRGBA8Unorm) {
        usage |= MTLTextureUsagePixelFormatView | MTLTextureUsageShaderWrite;
    } else if ((HasStencilFormat(format) && stencil_view_capable) ||
               texture_type == TextureType::CubeMap) {
        usage |= MTLTextureUsagePixelFormatView;
    }
    Handle fresh{instance};
    fresh.Create(handles[current].width, handles[current].height, handles[current].levels,
                 texture_type, format, 1, usage, MTLStorageModePrivate, {}, TexAllocSite::Rotate,
                 &runtime);
    if (!fresh.Texture()) {
        return;
    }
    if (ring_slots.size() < MaxPinnedRingSlots) {
        ring_slots.push_back(RingSlot{
            .handle = std::move(handles[current]),
            .pin = std::move(current_pin),
            .gen = view_generation,
            .last_used_frame = last_used_frame,
        });
    } else {
        // Evict the oldest pinned slot instead of discarding the freshly rendered `current` slot
        // so stale/orphaned deferred-blit pins never permanently zombie-lock `ring_slots`.
        std::size_t evict_idx = 0;
        u64 oldest_frame = ~u64{0};
        bool found_victim = false;
        for (std::size_t i = 0; i < ring_slots.size(); ++i) {
            id<MTLTexture> tex = ring_slots[i].handle.Texture();
            if (tex && runtime.GetRenderpassCache().UsesTexture(tex)) {
                continue;
            }
            if (!found_victim || ring_slots[i].last_used_frame < oldest_frame) {
                oldest_frame = ring_slots[i].last_used_frame;
                evict_idx = i;
                found_victim = true;
            }
        }
        if (found_victim) {
            RingSlot& victim = ring_slots[evict_idx];
            if (victim.pin && victim.pin.use_count() > 1) {
                victim.pin->detached = true;
                runtime.RetireHandle(victim.handle, victim.pin->texture);
            } else {
                runtime.RetireHandle(victim.handle);
            }
            victim.handle = std::move(handles[current]);
            victim.pin = std::move(current_pin);
            victim.gen = view_generation;
            victim.last_used_frame = last_used_frame;
        } else if (current_pin && current_pin.use_count() > 1) {
            current_pin->detached = true;
            runtime.RetireHandle(handles[current], current_pin->texture);
        } else {
            runtime.RetireHandle(handles[current]);
        }
        current_pin.reset();
    }
    handles[current] = std::move(fresh);
    view_generation = ++next_ring_gen;
}

void Surface::ClearPreStagedDepth() noexcept {
    if (pre_staged_depth) {
        if (pre_staged_depth->valid && pre_staged_depth->tick > last_pre_stage_tick) {
            last_pre_stage_tick = pre_staged_depth->tick;
        }
        // Only invalidate when no PipelinedD24S8Probe still holds this frame N-1 state across
        // frame N's CopyTextures().
        if (pre_staged_depth.use_count() == 1) {
            pre_staged_depth->valid = false;
        }
        pre_staged_depth.reset();
    }
}

bool Surface::CanRecycle() const noexcept {
    if (IsPinned() || HasPartialFallback()) {
        return false;
    }
    for (const auto& slot : ring_slots) {
        if (slot.pin && (slot.pin.use_count() > 1 ||
                         (slot.pin->last_read_tick != 0 &&
                          !scheduler.IsFree(slot.pin->last_read_tick)) ||
                         (slot.pin->last_present_tick != 0 &&
                          !scheduler.IsPresentFree(slot.pin->last_present_tick)))) {
            return false;
        }
    }
    if (pre_staged_depth && pre_staged_depth->valid && !scheduler.IsFree(pre_staged_depth->tick)) {
        return false;
    }
    if (last_pre_stage_tick != 0 && !scheduler.IsFree(last_pre_stage_tick)) {
        return false;
    }
    return true;
}

void Surface::PrepareForRecycle() noexcept {
    runtime.FlushDeferredDepthCopiesForTexture(Texture());
    ClearPreStagedDepth();
    ClearDeferredBlit();
    ClearPartialFallback();
    DetachAllPins();
    populated_by_copy = false;
    has_pending_clear = false;
    pending_clear_w = 0u;
    pending_clear_h = 0u;
    InvalidateUniformClear();
    for (auto& h : handles) {
        h.outer_pad_clear_valid = false;
        h.outer_pad_dirty_w = 0u;
        h.outer_pad_dirty_h = 0u;
    }
    for (auto& slot : ring_slots) {
        slot.handle.outer_pad_clear_valid = false;
        slot.handle.outer_pad_dirty_w = 0u;
        slot.handle.outer_pad_dirty_h = 0u;
    }
    stencil_virtual = false;
    stencil_value = 0;
    stencil_write_frame = 0;
    depth_pass_count_in_frame = 0;
    depth_loaded_in_frame = false;
    single_pass_clear_streak = 0;
    ResetFullClearDeadStoreStreaks();
    last_full_clear_discard_frame = 0u;
    has_upper_pad_write = false;
    ResetAllBlitDetachStreaks();
    last_identity_pin_frame = 0u;
    identity_pin_detach_streak = 0u;
    last_render_frame = ~u64{0};
    render_frame_count = 0u;
    InvalidateUploadedAlpha();
    last_used_frame = runtime.CurrentFrame();
    view_generation = ++next_ring_gen;
    MarkCopyViewDirty();
}

void Surface::FlushPendingClearIfAny() {
    if (!has_pending_clear) return;
    EnsureCurrentHandle();
    const auto cv = ConsumePendingClear();
    const VideoCore::TextureClear tc{
        .texture_level = 0,
        .texture_layer = 0,
        .texture_rect = GetScaledRect(),
        .value = cv,
    };
    runtime.ClearTextureImmediate(*this, tc);
}

bool Surface::TryPromoteToMemoryless() {
    if (is_memoryless || res_scale <= 1 || current != Type::Scaled || levels != 1 ||
        texture_type != TextureType::Texture2D || !instance.SupportsMemorylessTargets()) {
        return false;
    }
    const MTLPixelFormat format = traits.native;
    if (!IsDepthFormat(format)) {
        return false;
    }
    id<MTLTexture> old = handles[Type::Scaled].Texture();
    if (old) {
        if (runtime.renderpass_cache.UsesTexture(old) ||
            runtime.IsDeferredDepthCopySource(old) || runtime.IsDeferredDepthCopyDest(old)) {
            return false;
        }
    }
    Handle fresh{instance};
    fresh.Create(GetScaledWidth(), GetScaledHeight(), levels, texture_type, format, 1,
                 MTLTextureUsageRenderTarget, MTLStorageModeMemoryless,
                 "AzaharMetal.MemorylessDepth");
    if (!fresh.Texture()) {
        return false;
    }
    if (old) {
        runtime.RetireHandle(handles[Type::Scaled]);
    }
    handles[Type::Scaled] = std::move(fresh);
    is_memoryless = true;
    last_depth_pass_was_full_clear = false;
    last_depth_pass_discarded = false;
    last_depth_pass_slot = 0xFFu;
    InvalidateUniformClear();
    view_generation = ++next_ring_gen;
    MarkCopyViewDirty();
    return true;
}

void Surface::EnsureMaterialized() {
    runtime.FlushDeferredDepthCopiesForTexture(Texture());
    MaterializeDeferredBlit();
    if (is_memoryless && current == Type::Scaled) {
        runtime.renderpass_cache.EndRendering();
        if (IsDepthFormat(traits.native)) {
            runtime.MarkPersistentDepth(addr, width, height, 3600u, "materialize");
            single_pass_clear_streak = 0;
            last_depth_pass_was_full_clear = false;
            last_depth_pass_discarded = false;
            last_depth_pass_slot = 0xFFu;
        }
        const MTLPixelFormat format = traits.native;
        MTLTextureUsage usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        if (HasStencilFormat(format) && stencil_view_capable) {
            usage |= MTLTextureUsagePixelFormatView;
        }
        runtime.RetireHandle(handles[Type::Scaled]);
        handles[Type::Scaled].Create(GetScaledWidth(), GetScaledHeight(), levels, texture_type,
                                     format, 1, usage, MTLStorageModePrivate, {},
                                     TexAllocSite::Materialize, &runtime);
        is_memoryless = false;
        InvalidateUniformClear();
        view_generation = ++next_ring_gen;
        MarkCopyViewDirty();
        if (!has_pending_clear) {
            VideoCore::ClearValue init_clear{};
            init_clear.depth = 1.0f;
            init_clear.stencil = 0;
            SetPendingClear(init_clear);
        }
    }
    EnsureCurrentHandle();
    FlushPendingClearIfAny();
}

void Surface::EnsureStencilMaterialized() {
    if (!stencil_virtual) {
        return;
    }
    runtime.FlushDeferredDepthCopiesForTexture(Texture());
    const u8 clear_val = stencil_value;
    stencil_virtual = false;
    InvalidateUniformClear();
    MarkCopyViewDirty();
    // If a deferred full-surface clear is still pending, FlushPendingClearIfAny() runs
    // ClearTextureImmediate() which clears both depth and stencil to clear_val.
    if (has_pending_clear) {
        EnsureMaterialized();
        return;
    }
    id<MTLTexture> tex = Texture();
    if (!tex || !HasStencilFormat(tex.pixelFormat)) {
        return;
    }
    runtime.renderpass_cache.EndRendering();
    @autoreleasepool {
        if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
            if (@available(iOS 26.0, *)) {
                id cb4 = scheduler.CommandBuffer4();
                if (!cb4) return;
                MTL4RenderPassDescriptor* rp = [[MTL4RenderPassDescriptor alloc] init];
                rp.stencilAttachment.texture = tex;
                rp.stencilAttachment.level = 0;
                rp.stencilAttachment.slice = 0;
                rp.stencilAttachment.loadAction = MTLLoadActionClear;
                rp.stencilAttachment.clearStencil = clear_val;
                rp.stencilAttachment.storeAction = MTLStoreActionStore;
                id<MTL4RenderCommandEncoder> enc4 =
                    [(id<MTL4CommandBuffer>)cb4 renderCommandEncoderWithDescriptor:rp];
                if (!enc4) return;
                enc4.label = @"AzaharMetal.MaterializeStencil4";
                scheduler.EmitRenderPassEntryBarrier4(enc4, &tex, 1u, nullptr, 0u);
                [enc4 endEncoding];
                scheduler.MarkRenderWrite4(tex, nil);
                scheduler.NoteNonPassCommand();
            }
#endif
            return;
        }
        id<MTLCommandBuffer> cmd = scheduler.CommandBuffer();
        if (!cmd) return;
        // Stencil-only render pass: leaves the depth plane completely untouched!
        MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.stencilAttachment.texture = tex;
        rp.stencilAttachment.level = 0;
        rp.stencilAttachment.slice = 0;
        rp.stencilAttachment.loadAction = MTLLoadActionClear;
        rp.stencilAttachment.clearStencil = clear_val;
        rp.stencilAttachment.storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
        enc.label = @"AzaharMetal.MaterializeStencil";
        [enc endEncoding];
        scheduler.NoteNonPassCommand();
    }
}

bool Surface::EnsureShaderStorage(bool preserve_contents) {
    if (shader_storage || traits.native != MTLPixelFormatRGBA8Unorm || IsCustom()) {
        return false;
    }
    runtime.FlushDeferredDepthCopiesForTexture(Texture());
    runtime.NoteShaderStorage(addr, width, height);
    if (preserve_contents) {
        MaterializeDeferredBlit();
        MaterializePartialFallback();
    } else {
        ClearDeferredBlit();
        ClearPartialFallback();
        InvalidateUniformClear();
    }
    InvalidateUploadedAlpha();
    DetachAllPins();
    shader_storage = true;

    const bool copy_old = preserve_contents && !has_pending_clear;
    const MTLTextureUsage usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget |
                                  MTLTextureUsagePixelFormatView | MTLTextureUsageShaderWrite;

    auto upgrade_handle = [&](Handle& h) {
        id<MTLTexture> old_tex = h.Texture();
        if (!old_tex) return;
        const u32 w = h.width;
        const u32 hh = h.height;
        const u32 lvls = h.levels;
        runtime.renderpass_cache.EndRendering();
        if (copy_old) {
            instance.RegisterAllocation(old_tex);
        }
        runtime.RetireHandle(h, copy_old ? old_tex : nil);
        h.Create(w, hh, lvls, texture_type, traits.native, 1, usage, MTLStorageModePrivate, {},
                 TexAllocSite::ShaderStorage, &runtime);
        id<MTLTexture> new_tex = h.Texture();
        if (copy_old && new_tex) {
            scheduler.NoteTextureTouchedInCb4(old_tex);
            scheduler.NoteTextureTouchedInCb4(new_tex);
            @autoreleasepool {
                const auto encode_upgrade = [&](auto enc) {
                    const u32 slices = (texture_type == TextureType::CubeMap) ? 6u : 1u;
                    for (u32 slice = 0; slice < slices; ++slice) {
                        for (u32 lvl = 0; lvl < lvls; ++lvl) {
                            const u32 mw = std::max<u32>(1u, w >> lvl);
                            const u32 mh = std::max<u32>(1u, hh >> lvl);
                            [enc copyFromTexture:old_tex
                                     sourceSlice:slice
                                     sourceLevel:lvl
                                    sourceOrigin:MTLOriginMake(0, 0, 0)
                                      sourceSize:MTLSizeMake(mw, mh, 1)
                                       toTexture:new_tex
                                destinationSlice:slice
                                destinationLevel:lvl
                               destinationOrigin:MTLOriginMake(0, 0, 0)];
                        }
                    }
                };
                if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
                    if (@available(iOS 26.0, *)) {
                        if (id<MTL4ComputeCommandEncoder> enc4 =
                                (id<MTL4ComputeCommandEncoder>)scheduler.BeginComputeOrBlit4(
                                    @"AzaharMetal.UpgradeShaderStorage4")) {
                            encode_upgrade(enc4);
                            scheduler.EndComputeOrBlit4(enc4);
                        }
                    }
#endif
                } else if (id<MTLCommandBuffer> cmd = scheduler.CommandBuffer()) {
                    id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
                    blit.label = @"AzaharMetal.UpgradeShaderStorage";
                    encode_upgrade(blit);
                    [blit endEncoding];
                    scheduler.NoteNonPassCommand();
                }
            }
        }
        if (copy_old) {
            runtime.RetireTexture(old_tex);
            instance.UnregisterAllocation(old_tex);
        }
    };

    upgrade_handle(handles[Type::Base]);
    if (handles[Type::Scaled]) {
        upgrade_handle(handles[Type::Scaled]);
    }
    view_generation = ++next_ring_gen;
    MarkCopyViewDirty();
    return true;
}

bool Surface::EnsureStencilView(bool preserve_contents) {
    if (stencil_view_capable || !HasStencilFormat(traits.native) || IsCustom()) {
        return false;
    }
    runtime.FlushDeferredDepthCopiesForTexture(Texture());
    runtime.NoteStencilView(addr, width, height);
    stencil_view_capable = true;
    if (preserve_contents) {
        MaterializePartialFallback();
        EnsureMaterialized();
    } else {
        ClearDeferredBlit();
        ClearPartialFallback();
        InvalidateUniformClear();
    }
    DetachAllPins();

    const bool copy_old = preserve_contents && !has_pending_clear;
    const MTLTextureUsage usage =
        MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView;

    bool upgraded = false;
    auto upgrade_handle = [&](Handle& h) {
        id<MTLTexture> old_tex = h.Texture();
        if (!old_tex || (old_tex.usage & MTLTextureUsagePixelFormatView) != 0) {
            return;
        }
        upgraded = true;
        const u32 w = h.width;
        const u32 hh = h.height;
        const u32 lvls = h.levels;
        runtime.renderpass_cache.EndRendering();
        if (copy_old) {
            instance.RegisterAllocation(old_tex);
        }
        runtime.RetireHandle(h, copy_old ? old_tex : nil);
        h.Create(w, hh, lvls, texture_type, traits.native, 1, usage, MTLStorageModePrivate, {},
                 TexAllocSite::Other, &runtime);
        id<MTLTexture> new_tex = h.Texture();
        if (copy_old && new_tex) {
            scheduler.NoteTextureTouchedInCb4(old_tex);
            scheduler.NoteTextureTouchedInCb4(new_tex);
            @autoreleasepool {
                const auto encode_upgrade = [&](auto enc) {
                    const u32 slices = (texture_type == TextureType::CubeMap) ? 6u : 1u;
                    for (u32 slice = 0; slice < slices; ++slice) {
                        for (u32 lvl = 0; lvl < lvls; ++lvl) {
                            const u32 mw = std::max<u32>(1u, w >> lvl);
                            const u32 mh = std::max<u32>(1u, hh >> lvl);
                            [enc copyFromTexture:old_tex
                                     sourceSlice:slice
                                     sourceLevel:lvl
                                    sourceOrigin:MTLOriginMake(0, 0, 0)
                                      sourceSize:MTLSizeMake(mw, mh, 1)
                                       toTexture:new_tex
                                destinationSlice:slice
                                destinationLevel:lvl
                               destinationOrigin:MTLOriginMake(0, 0, 0)];
                        }
                    }
                };
                if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
                    if (@available(iOS 26.0, *)) {
                        if (id<MTL4ComputeCommandEncoder> enc4 =
                                (id<MTL4ComputeCommandEncoder>)scheduler.BeginComputeOrBlit4(
                                    @"AzaharMetal.UpgradeStencilView4")) {
                            encode_upgrade(enc4);
                            scheduler.EndComputeOrBlit4(enc4);
                        }
                    }
#endif
                } else if (id<MTLCommandBuffer> cmd = scheduler.CommandBuffer()) {
                    id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
                    blit.label = @"AzaharMetal.UpgradeStencilView";
                    encode_upgrade(blit);
                    [blit endEncoding];
                    scheduler.NoteNonPassCommand();
                }
            }
        }
        if (copy_old) {
            runtime.RetireTexture(old_tex);
            instance.UnregisterAllocation(old_tex);
        }
    };

    upgrade_handle(handles[Type::Base]);
    if (handles[Type::Scaled]) {
        upgrade_handle(handles[Type::Scaled]);
    }
    if (upgraded) {
        view_generation = ++next_ring_gen;
        MarkCopyViewDirty();
    }
    return upgraded;
}

void Surface::EnsureBaseHandle() {
    base_handle_last_used_frame = runtime.CurrentFrame();
    if (handles[Type::Base].Texture() != nil || pixel_format == PixelFormat::Invalid ||
        !traits.transfer_support) {
        return;
    }
    const MTLPixelFormat format = traits.native;
    const bool is_depth = IsDepthFormat(format);
    MTLTextureUsage usage = MTLTextureUsageShaderRead;
    if (traits.attachment_support || !is_depth) {
        usage |= MTLTextureUsageRenderTarget;
    }
    if (shader_storage && format == MTLPixelFormatRGBA8Unorm) {
        usage |= MTLTextureUsagePixelFormatView | MTLTextureUsageShaderWrite;
    } else if ((HasStencilFormat(format) && stencil_view_capable) ||
               texture_type == TextureType::CubeMap) {
        usage |= MTLTextureUsagePixelFormatView;
    }
    handles[Type::Base].Create(width, height, levels, texture_type, format, 1, usage,
                               MTLStorageModePrivate, {}, TexAllocSite::EnsureBase);
    InvalidateUniformClear();
    MarkCopyViewDirty();
}

id<MTLTexture> Surface::SampleView(Type view_type) noexcept {
    last_used_frame = runtime.CurrentFrame();
    if (this->type == SurfaceType::Depth || this->type == SurfaceType::DepthStencil) {
        runtime.MarkPersistentDepth(addr, width, height, 180u, "sample");
        runtime.MarkFullClearDepthRead(addr, width, height, 300u, "sample");
        single_pass_clear_streak = 0;
        ResetFullClearDeadStoreStreaks();
    } else if (view_type != Type::Base && deferred_blit.pin && deferred_blit.pin->texture &&
               !HasPendingClear() && current == Type::Scaled && levels == 1 &&
               texture_type == TextureType::Texture2D) {
        const u32 sw = GetScaledWidth();
        const u32 sh = GetScaledHeight();
        const auto& db = deferred_blit;
        const bool exact_full_pin =
            sw > 0u && sh > 0u && db.pin->width == sw && db.pin->height == sh &&
            static_cast<u32>(db.pin->texture.width) == sw &&
            static_cast<u32>(db.pin->texture.height) == sh &&
            db.pin->texture.pixelFormat == traits.native &&
            db.src_rect.left == 0u && db.src_rect.bottom == 0u &&
            db.src_rect.right == sw && db.src_rect.top == sh &&
            db.dst_rect.left == 0u && db.dst_rect.bottom == 0u &&
            db.dst_rect.right == sw && db.dst_rect.top == sh;
        if (exact_full_pin) {
            db.pin->last_read_tick = scheduler.CurrentTick();
            runtime.FlushDeferredDepthCopiesForTexture(db.pin->texture);
            return db.pin->texture;
        }
    }
    MaterializePartialFallback();
    EnsureMaterialized();
    if (view_type == Type::Base) {
        EnsureBaseHandle();
    }
    id<MTLTexture> tex = Texture(view_type);
    runtime.FlushDeferredDepthCopiesForTexture(tex);
    return tex;
}

id<MTLTexture> Surface::StencilView() noexcept {
    runtime.MarkPersistentDepth(addr, width, height, 180u, "stencil_view");
    runtime.MarkFullClearDepthRead(addr, width, height, 300u, "stencil_view");
    single_pass_clear_streak = 0;
    ResetFullClearDeadStoreStreaks();
    EnsureStencilView(true);
    EnsureMaterialized();
    EnsureStencilMaterialized();
    return handles[current].StencilView();
}

id<MTLTexture> Surface::RawStencilView() noexcept {
    runtime.MarkPersistentDepth(addr, width, height, 180u, "raw_stencil");
    runtime.MarkFullClearDepthRead(addr, width, height, 300u, "raw_stencil");
    single_pass_clear_streak = 0;
    ResetFullClearDeadStoreStreaks();
    EnsureStencilView(true);
    EnsureMaterialized();
    return handles[current].StencilView();
}

id<MTLTexture> Surface::StorageView() noexcept {
    EnsureShaderStorage(true);
    MaterializePartialFallback();
    EnsureMaterialized();
    is_storage = true;
    InvalidateUploadedAlpha();
    MarkCopyViewDirty();
    return handles[current].StorageView();
}

id<MTLTexture> Surface::ShadowRenderView() noexcept {
    flags |= VideoCore::SurfaceFlagBits::ShadowSource;
    EnsureShaderStorage(true);
    MaterializeDeferredBlit();
    MaterializePartialFallback();
    EnsureCurrentHandle();
    is_storage = true;
    InvalidateUploadedAlpha();
    MarkCopyViewDirty();
    return handles[current].StorageView();
}

id<MTLTexture> Surface::CopyImageView() noexcept {
    last_used_frame = runtime.CurrentFrame();
    copy_handle_last_used_frame = runtime.CurrentFrame();
    MaterializePartialFallback();
    EnsureMaterialized();
    id<MTLTexture> src = Texture();
    if (!src) return nil;
    runtime.FlushDeferredDepthCopiesForTexture(src);

    const void* src_ptr = (__bridge const void*)src;
    if (!copy_view_dirty && copy_view_src_ptr == src_ptr && copy_view_gen == view_generation &&
        handles[Type::Copy] && handles[Type::Copy].width == src.width &&
        handles[Type::Copy].height == src.height) {
        if (id<MTLTexture> cached = handles[Type::Copy].Texture();
            cached && cached.pixelFormat == src.pixelFormat) {
            return cached;
        }
    }

    const bool need_alloc =
        !handles[Type::Copy] || handles[Type::Copy].width != src.width ||
        handles[Type::Copy].height != src.height ||
        (handles[Type::Copy].Texture() &&
         handles[Type::Copy].Texture().pixelFormat != src.pixelFormat);
    if (need_alloc) {
        runtime.RetireHandle(handles[Type::Copy]);
        handles[Type::Copy].Create(static_cast<u32>(src.width), static_cast<u32>(src.height),
                                   static_cast<u32>(src.mipmapLevelCount), texture_type,
                                   src.pixelFormat, 1,
                                   MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget,
                                   MTLStorageModePrivate, {}, TexAllocSite::CopyView, &runtime);
    }

    id<MTLTexture> dst = handles[Type::Copy].Texture();
    const u32 tex_w = static_cast<u32>(src.width);
    const u32 tex_h = static_cast<u32>(src.height);
    const bool full_copy = need_alloc || copy_view_full_dirty || copy_view_src_ptr != src_ptr ||
                           copy_view_gen != view_generation;
    u32 cx = 0u;
    u32 cy = 0u;
    u32 cw = tex_w;
    u32 ch = tex_h;
    if (full_copy) {
        if (!has_upper_pad_write && !IsCustom() && texture_type == TextureType::Texture2D &&
            levels == 1u) {
            if (width == 256u && (height == 512u || height == 416u)) {
                ch = std::min<u32>(tex_h, 400u * res_scale);
            } else if (width == 128u && height == 256u) {
                ch = std::min<u32>(tex_h, 200u * res_scale);
            }
        }
    } else {
        cx = std::min(copy_dirty_x0, tex_w);
        cy = std::min(copy_dirty_y0, tex_h);
        const u32 cx1 = std::min(copy_dirty_x1, tex_w);
        const u32 cy1 = std::min(copy_dirty_y1, tex_h);
        if (cx1 <= cx || cy1 <= cy) {
            copy_view_dirty = false;
            copy_dirty_x0 = 0u;
            copy_dirty_y0 = 0u;
            copy_dirty_x1 = 0u;
            copy_dirty_y1 = 0u;
            return dst;
        }
        cw = cx1 - cx;
        ch = cy1 - cy;
    }

    runtime.renderpass_cache.EndRendering();
    bool copied = false;
    @autoreleasepool {
        if (dst) {
            if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
                if (@available(iOS 26.0, *)) {
                    if (id<MTL4ComputeCommandEncoder> enc4 =
                            (id<MTL4ComputeCommandEncoder>)scheduler.BeginComputeOrBlit4(
                                @"AzaharMetal.FeedbackCopy4")) {
                        scheduler.NoteTextureTouchedInCb4(src);
                        scheduler.NoteTextureTouchedInCb4(dst);
                        [enc4 copyFromTexture:src
                                  sourceSlice:0
                                  sourceLevel:0
                                 sourceOrigin:MTLOriginMake(cx, cy, 0)
                                   sourceSize:MTLSizeMake(cw, ch, 1)
                                    toTexture:dst
                             destinationSlice:0
                             destinationLevel:0
                            destinationOrigin:MTLOriginMake(cx, cy, 0)];
                        scheduler.EndComputeOrBlit4(enc4);
                        copied = true;
                    }
                }
#endif
            } else if (id<MTLCommandBuffer> cmd = scheduler.CommandBuffer()) {
                id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
                blit.label = @"AzaharMetal.FeedbackCopy";
                [blit copyFromTexture:src
                          sourceSlice:0
                          sourceLevel:0
                         sourceOrigin:MTLOriginMake(cx, cy, 0)
                           sourceSize:MTLSizeMake(cw, ch, 1)
                            toTexture:dst
                     destinationSlice:0
                     destinationLevel:0
                    destinationOrigin:MTLOriginMake(cx, cy, 0)];
                [blit endEncoding];
                scheduler.NoteNonPassCommand();
                copied = true;
            }
        }
    }
    if (copied) {
        instance.Metrics().RecordPicaStat(PicaDiagStat::FbCopy);
        copy_view_dirty = false;
        copy_view_full_dirty = false;
        copy_dirty_x0 = 0u;
        copy_dirty_y0 = 0u;
        copy_dirty_x1 = 0u;
        copy_dirty_y1 = 0u;
        copy_view_src_ptr = src_ptr;
        copy_view_gen = view_generation;
    }
    return dst;
}

id<MTLTexture> Surface::TrySwapFeedbackCopy(bool& swapped_out) noexcept {
    swapped_out = false;
    if (IsCustom() || is_memoryless || is_storage || shader_storage || IsPinned() ||
        HasDeferredBlit() || HasPartialFallback() || texture_type != TextureType::Texture2D ||
        levels != 1u) {
        return CopyImageView();
    }
    EnsureMaterialized();
    id<MTLTexture> src = Texture();
    constexpr MTLTextureUsage kSwapUsage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    if (!src || src.mipmapLevelCount != 1u || src.storageMode != MTLStorageModePrivate ||
        src.usage != kSwapUsage) {
        return CopyImageView();
    }
    runtime.FlushDeferredDepthCopiesForTexture(src);
    runtime.renderpass_cache.EndRendering();

    const bool need_alloc =
        !handles[Type::Copy] || handles[Type::Copy].width != src.width ||
        handles[Type::Copy].height != src.height ||
        !handles[Type::Copy].Texture() ||
        handles[Type::Copy].Texture().pixelFormat != src.pixelFormat ||
        handles[Type::Copy].Texture().mipmapLevelCount != 1u ||
        handles[Type::Copy].Texture().storageMode != MTLStorageModePrivate ||
        handles[Type::Copy].Texture().usage != kSwapUsage;
    if (need_alloc) {
        runtime.RetireHandle(handles[Type::Copy]);
        handles[Type::Copy].Create(static_cast<u32>(src.width), static_cast<u32>(src.height), 1u,
                                   TextureType::Texture2D, src.pixelFormat, 1u, kSwapUsage,
                                   MTLStorageModePrivate, {}, TexAllocSite::CopyView, &runtime);
    }
    if (!handles[Type::Copy].Texture()) {
        return CopyImageView();
    }

    last_used_frame = runtime.CurrentFrame();
    copy_handle_last_used_frame = runtime.CurrentFrame();
    std::swap(handles[current], handles[Type::Copy]);
    view_generation = ++next_ring_gen;
    InvalidateUniformClear();
    MarkCopyViewDirty();
    swapped_out = true;
    return handles[Type::Copy].Texture();
}

void Surface::UndoSwapFeedbackCopy() noexcept {
    std::swap(handles[current], handles[Type::Copy]);
    view_generation = ++next_ring_gen;
    InvalidateUniformClear();
    MarkCopyViewDirty();
}

void Surface::BlitScale(const VideoCore::TextureBlit& blit, bool up_scale) {
    InvalidateUniformClear();
    if (!up_scale) {
        InvalidateUploadedAlpha();
    }
    MarkCopyViewDirty();
    if (is_memoryless || !up_scale) {
        if (!up_scale) {
            MaterializePartialFallback();
        }
        EnsureMaterialized();
    }
    if (IsDepthFormat(traits.native) && !stencil_virtual) {
        EnsureStencilView(true);
    }
    EnsureBaseHandle();
    Handle& src_handle = handles[up_scale ? Type::Base : Type::Scaled];
    Handle& dst_handle = handles[up_scale ? Type::Scaled : Type::Base];
    id<MTLTexture> src = src_handle.Texture();
    id<MTLTexture> dst = dst_handle.Texture();
    if (!src || !dst) return;
    if (IsDepthFormat(src.pixelFormat)) {
        const bool copy_stencil = !stencil_virtual;
        runtime.blit_helper.BlitDepthStencilRaw(src, copy_stencil ? src_handle.StencilView() : nil,
                                                dst, blit, copy_stencil);
    } else {
        runtime.blit_helper.BlitColorTexture(src, blit.src_level, blit.src_layer, dst,
                                             blit.dst_level, blit.dst_layer, blit, true, 0);
    }
}

void Surface::Upload(const VideoCore::BufferTextureCopy& upload,
                     const VideoCore::StagingData& staging) {
    SCOPE_EXIT({ runtime.upload_buffer.Commit(staging.size); });
    if (staging.mapped.empty()) {
        return;
    }

    runtime.FlushDeferredDepthCopiesForTexture(Texture());
    ClearPreStagedDepth();
    populated_by_copy = false;
    stencil_virtual = false;
    MarkCopyViewDirty();
    const auto& rect = upload.texture_rect;
    const bool full_level0_upload =
        upload.texture_level == 0 && rect.left == 0 && rect.bottom == 0 &&
        rect.right >= width && rect.top >= height && texture_type == TextureType::Texture2D;
    if (full_level0_upload) {
        ResetAllBlitDetachStreaks();
        ClearDeferredBlit();
        ClearPartialFallback();
        has_pending_clear = false;
        if (IsPinned()) {
            RotateSlot();
        }
    } else {
        MaterializeDeferredBlit();
        MaterializePartialFallback();
        if (IsPinned()) {
            runtime.DetachAndCopyForPartialWrite(*this);
        }
    }

    // Fast path for whole-level-0 upscaled uploads of uniform/zeroed staging data (common on
    // newly zeroed VRAM render targets): fold directly into a deferred tile clear without
    // allocating a 1x Base handle or running a 10x BlitScale pass!
    if (full_level0_upload && levels == 1 && res_scale > 1 && !IsCustom() &&
        rect.GetWidth() == width && rect.GetHeight() == height) {
        const u64 px_count = static_cast<u64>(width) * static_cast<u64>(height);
        if (pixel_format == PixelFormat::D24S8 && px_count > 0 &&
            staging.size >= px_count * 5ULL) {
            const u8* ptr = staging.mapped.data();
            u32 first = 0;
            std::memcpy(&first, ptr, 4);
            bool uniform = true;
            for (u64 i = 1; i < px_count; ++i) {
                u32 v = 0;
                std::memcpy(&v, ptr + i * 4ULL, 4);
                if (v != first) {
                    uniform = false;
                    break;
                }
            }
            if (uniform) {
                has_upper_pad_write = false;
                VideoCore::ClearValue cv{};
                cv.depth = static_cast<f32>(first >> 8) / 16777215.0f;
                cv.stencil = static_cast<u8>(first & 0xFFu);
                SetPendingClear(cv);
                stencil_virtual = true;
                stencil_value = cv.stencil;
                return;
            }
        } else if (pixel_format != PixelFormat::D24S8 &&
                   traits.native == MTLPixelFormatB5G6R5Unorm && px_count > 0 &&
                   staging.size >= px_count * 2ULL) {
            const u8* ptr = staging.mapped.data();
            u16 first = 0;
            std::memcpy(&first, ptr, 2);
            bool uniform = true;
            for (u64 i = 1; i < px_count; ++i) {
                u16 v = 0;
                std::memcpy(&v, ptr + i * 2ULL, 2);
                if (v != first) {
                    uniform = false;
                    break;
                }
            }
            if (uniform) {
                has_upper_pad_write = false;
                const u32 r5 = (first >> 11u) & 0x1Fu;
                const u32 g6 = (first >> 5u) & 0x3Fu;
                const u32 b5 = first & 0x1Fu;
                VideoCore::ClearValue cv{};
                cv.color = {
                    static_cast<f32>(r5) / 31.0f,
                    static_cast<f32>(g6) / 63.0f,
                    static_cast<f32>(b5) / 31.0f,
                    1.0f,
                };
                InvalidateUploadedAlpha();
                SetPendingClear(cv);
                return;
            }
        } else if (pixel_format != PixelFormat::D24S8 &&
                   traits.native == MTLPixelFormatRGBA8Unorm && px_count > 0 &&
                   staging.size >= px_count * 4ULL) {
            const u8* ptr = staging.mapped.data();
            u32 first = 0;
            std::memcpy(&first, ptr, 4);
            bool uniform = true;
            for (u64 i = 1; i < px_count; ++i) {
                u32 v = 0;
                std::memcpy(&v, ptr + i * 4ULL, 4);
                if (v != first) {
                    uniform = false;
                    break;
                }
            }
            if (uniform) {
                has_upper_pad_write = false;
                VideoCore::ClearValue cv{};
                const f32 r = static_cast<f32>(first & 0xFFu) / 255.0f;
                const f32 g = static_cast<f32>((first >> 8u) & 0xFFu) / 255.0f;
                const f32 b = static_cast<f32>((first >> 16u) & 0xFFu) / 255.0f;
                const f32 a =
                    (pixel_format == PixelFormat::RGB565 || pixel_format == PixelFormat::RGB8)
                        ? 1.0f
                        : (static_cast<f32>((first >> 24u) & 0xFFu) / 255.0f);
                cv.color = {r, g, b, a};
                InvalidateUploadedAlpha();
                SetPendingClear(cv);
                return;
            }
        }
    }
    if (upload.texture_level == 0) {
        const bool is_pot_fb =
            (width == 256u && (height == 512u || height == 416u)) ||
            (width == 128u && height == 256u);
        const u32 active_h = (width == 256u && (height == 512u || height == 416u)) ? 400u : 200u;
        const bool is_pot_pad_backfill =
            res_scale > 1u && !IsCustom() && is_pot_fb &&
            texture_type == TextureType::Texture2D && rect.left == 0u && rect.right >= width &&
            rect.top >= height && (rect.bottom == 0u || rect.bottom >= active_h);
        if (is_pot_pad_backfill) {
            if (full_level0_upload) {
                has_upper_pad_write = false;
            }
        } else {
            InvalidateOuterPadClear();
            NoteWriteRect(rect.top, false, "upload");
        }
    }
    if (res_scale == 1) {
        EnsureMaterialized();
    } else {
        FlushPendingClearIfAny();
    }
    if (IsDepthFormat(traits.native)) {
        runtime.MarkPersistentDepth(addr, width, height, 180u, "upload");
        single_pass_clear_streak = 0;
        last_depth_pass_was_full_clear = false;
        last_depth_pass_discarded = false;
        last_depth_pass_slot = 0xFFu;
    }
    InvalidateUniformClear();
    EnsureBaseHandle();
    id<MTLTexture> dst = handles[Type::Base].Texture();
    if (!dst) return;

    if (upload.texture_level >= dst.mipmapLevelCount) return;

    const u32 mip_w = std::max<u32>(1u, static_cast<u32>(dst.width) >> upload.texture_level);
    const u32 mip_h = std::max<u32>(1u, static_cast<u32>(dst.height) >> upload.texture_level);
    if (rect.left >= mip_w || rect.bottom >= mip_h) return;
    const u32 src_row_pixels = rect.GetWidth();
    const u32 rw = std::min<u32>(src_row_pixels, mip_w - rect.left);
    const u32 rh = std::min<u32>(rect.GetHeight(), mip_h - rect.bottom);
    if (rw == 0 || rh == 0) return;

    // Track exact minimum alpha across uploaded RGBA8/ETC1A4 texture mip levels BEFORE any
    // pre-pass fast path so Draw() can fold GreaterThan(0) alpha tests on fully opaque meshes.
    if (IsDepthFormat(traits.native) || IsCustom() || texture_type != TextureType::Texture2D ||
        upload.texture_level >= Surface::kMaxTrackedAlphaLevels) {
        InvalidateUploadedAlpha();
    } else if ((traits.native == MTLPixelFormatRGBA8Unorm && GetInternalBytesPerPixel() == 4u) ||
               (traits.native == MTLPixelFormatB5G6R5Unorm && GetInternalBytesPerPixel() == 2u)) {
        const bool is_opaque_fmt =
            pixel_format == PixelFormat::RGB8 || pixel_format == PixelFormat::RGB565 ||
            pixel_format == PixelFormat::ETC1 || pixel_format == PixelFormat::RG8 ||
            pixel_format == PixelFormat::I8 || pixel_format == PixelFormat::I4;
        bool scan_ok = true;
        u8 min_a = 255u;
        if (!is_opaque_fmt) {
            if (upload.buffer_offset < staging.offset) {
                scan_ok = false;
            } else {
                const u64 rel = static_cast<u64>(upload.buffer_offset - staging.offset);
                const u64 req_bytes = static_cast<u64>(src_row_pixels) * rh * 4u;
                if (rel + req_bytes > staging.mapped.size()) {
                    scan_ok = false;
                } else {
                    const u8* base = staging.mapped.data() + rel;
                    for (u32 y = 0; y < rh && min_a != 0u; ++y) {
                        const u8* row = base + static_cast<std::size_t>(y) * src_row_pixels * 4u;
                        for (u32 x = 0; x < rw; ++x) {
                            const u8 a = row[static_cast<std::size_t>(x) * 4u + 3u];
                            if (a < min_a) {
                                min_a = a;
                                if (min_a == 0u) {
                                    break;
                                }
                            }
                        }
                    }
                }
            }
        }
        if (!scan_ok) {
            InvalidateUploadedAlpha();
        } else {
            const u32 lvl = upload.texture_level;
            const u16 bit = static_cast<u16>(1u << lvl);
            const bool full_mip =
                (rect.left == 0u && rect.bottom == 0u && rw >= mip_w && rh >= mip_h);
            if (full_mip) {
                if (!uploaded_alpha_valid) {
                    level_min_alpha_known_mask = 0u;
                    uploaded_alpha_valid = true;
                }
                level_min_alpha[lvl] = min_a;
                level_min_alpha_known_mask |= bit;
            } else if (uploaded_alpha_valid && (level_min_alpha_known_mask & bit) != 0u) {
                level_min_alpha[lvl] = std::min(level_min_alpha[lvl], min_a);
            } else if (uploaded_alpha_valid) {
                level_min_alpha_known_mask &= static_cast<u16>(~bit);
            }
        }
    } else {
        InvalidateUploadedAlpha();
    }

    // Metal 4 zero-split TBDR fast path: when uploading an ordinary 1x sampled texture that is
    // NOT attached to the open render pass and has NOT been read or written yet in the current
    // uncommitted command buffer, submit the copy in a tiny pre-pass CB ahead of the open pass
    // and emit an intra-encoder queue barrier — avoiding splitting the 10x TBDR render pass
    // (saves ~250 MB/frame DRAM spill/reload and preserves MemorylessDepth eligibility!).
    if (instance.IsMetal4Active() && runtime.renderpass_cache.IsRendering() && res_scale == 1 &&
        !IsCustom() && pixel_format != PixelFormat::D24S8 &&
        !runtime.renderpass_cache.UsesTexture(dst) && !scheduler.IsTextureTouchedInCb4(dst)) {
        const u32 bpp = GetInternalBytesPerPixel();
        const u64 required_bytes = static_cast<u64>(src_row_pixels) * rh * bpp;
        if (staging.size < required_bytes) {
            return;
        }
        const bool submitted = scheduler.SubmitPrePassUpload4(dst, [&](id enc4_obj) {
#if RB_HAS_METAL4_SDK
            if (@available(iOS 26.0, *)) {
                id<MTL4ComputeCommandEncoder> enc4 = (id<MTL4ComputeCommandEncoder>)enc4_obj;
                [enc4 copyFromBuffer:runtime.upload_buffer.Handle()
                        sourceOffset:upload.buffer_offset
                   sourceBytesPerRow:src_row_pixels * bpp
                 sourceBytesPerImage:src_row_pixels * rh * bpp
                          sourceSize:MTLSizeMake(rw, rh, 1)
                           toTexture:dst
                    destinationSlice:0
                    destinationLevel:upload.texture_level
                   destinationOrigin:MTLOriginMake(rect.left, rect.bottom, 0)];
            }
#else
            (void)enc4_obj;
#endif
        });
        if (submitted) {
            return;
        }
    }

    runtime.renderpass_cache.EndRendering();
    scheduler.NoteTextureTouchedInCb4(dst);

    @autoreleasepool {
        if (pixel_format == PixelFormat::D24S8) {
            const u64 required_bytes = static_cast<u64>(src_row_pixels) * rect.GetHeight() * 5u;
            if (staging.size < required_bytes) {
                return;
            }
            const u32 stencil_rel = UnpackD24S8ToD32FS8(staging);
            const auto encode_d24s8_upload = [&](auto enc) {
                [enc copyFromBuffer:runtime.upload_buffer.Handle()
                        sourceOffset:upload.buffer_offset
                   sourceBytesPerRow:src_row_pixels * 4u
                 sourceBytesPerImage:src_row_pixels * rect.GetHeight() * 4u
                          sourceSize:MTLSizeMake(rw, rh, 1)
                           toTexture:dst
                    destinationSlice:0
                    destinationLevel:upload.texture_level
                   destinationOrigin:MTLOriginMake(rect.left, rect.bottom, 0)
                             options:MTLBlitOptionDepthFromDepthStencil];
                [enc copyFromBuffer:runtime.upload_buffer.Handle()
                        sourceOffset:upload.buffer_offset + stencil_rel
                   sourceBytesPerRow:src_row_pixels
                 sourceBytesPerImage:src_row_pixels * rect.GetHeight()
                          sourceSize:MTLSizeMake(rw, rh, 1)
                           toTexture:dst
                    destinationSlice:0
                    destinationLevel:upload.texture_level
                   destinationOrigin:MTLOriginMake(rect.left, rect.bottom, 0)
                             options:MTLBlitOptionStencilFromDepthStencil];
            };
            if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
                if (@available(iOS 26.0, *)) {
                    id<MTL4ComputeCommandEncoder> enc4 =
                        (id<MTL4ComputeCommandEncoder>)scheduler.BeginComputeOrBlit4(
                            @"AzaharMetal.Upload4");
                    if (!enc4) return;
                    encode_d24s8_upload(enc4);
                    scheduler.EndComputeOrBlit4(enc4);
                }
#endif
            } else {
                id<MTLCommandBuffer> cmd = scheduler.CommandBuffer();
                if (!cmd) return;
                id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
                blit.label = @"AzaharMetal.Upload";
                encode_d24s8_upload(blit);
                [blit endEncoding];
                scheduler.NoteNonPassCommand();
            }
        } else {
            const u32 bpp = GetInternalBytesPerPixel();
            const u64 required_bytes = static_cast<u64>(src_row_pixels) * rh * bpp;
            if (staging.size < required_bytes) {
                return;
            }
            const auto encode_upload = [&](auto enc) {
                [enc copyFromBuffer:runtime.upload_buffer.Handle()
                        sourceOffset:upload.buffer_offset
                   sourceBytesPerRow:src_row_pixels * bpp
                 sourceBytesPerImage:src_row_pixels * rh * bpp
                          sourceSize:MTLSizeMake(rw, rh, 1)
                           toTexture:dst
                    destinationSlice:0
                    destinationLevel:upload.texture_level
                   destinationOrigin:MTLOriginMake(rect.left, rect.bottom, 0)];
            };
            if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
                if (@available(iOS 26.0, *)) {
                    id<MTL4ComputeCommandEncoder> enc4 =
                        (id<MTL4ComputeCommandEncoder>)scheduler.BeginComputeOrBlit4(
                            @"AzaharMetal.Upload4");
                    if (!enc4) return;
                    encode_upload(enc4);
                    scheduler.EndComputeOrBlit4(enc4);
                }
#endif
            } else {
                id<MTLCommandBuffer> cmd = scheduler.CommandBuffer();
                if (!cmd) return;
                id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
                blit.label = @"AzaharMetal.Upload";
                encode_upload(blit);
                [blit endEncoding];
                scheduler.NoteNonPassCommand();
            }
        }
    }

    if (res_scale != 1) {
        EnsureCurrentHandle();
        if (handles[Type::Scaled].Texture()) {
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
}

void Surface::UploadCustom(const VideoCore::Material* material, u32 level) {
    if (!material) return;
    const auto* color = material->textures[static_cast<u32>(MapType::Color)];
    if (!color) return;

    InvalidateUniformClear();
    InvalidateUploadedAlpha();
    MarkCopyViewDirty();
    runtime.renderpass_cache.EndRendering();

    auto do_upload = [&](Type type, const VideoCore::CustomTexture* tex) {
        id<MTLTexture> dst = handles[type].Texture();
        if (!dst || !tex || tex->data.empty()) return;
        scheduler.NoteTextureTouchedInCb4(dst);

        const u32 w = std::max<u32>(1u, tex->width >> level);
        const u32 h = std::max<u32>(1u, tex->height >> level);
        const u32 sz = static_cast<u32>(tex->data.size());
        auto [ptr, offset, _] = runtime.upload_buffer.Map(sz, 16);
        if (!ptr) return;
        std::memcpy(ptr, tex->data.data(), sz);
        runtime.upload_buffer.Commit(sz);

        @autoreleasepool {
            const u32 bytes_per_row = (h > 0) ? (sz / h) : sz;
            const auto encode_custom = [&](auto enc) {
                [enc copyFromBuffer:runtime.upload_buffer.Handle()
                        sourceOffset:offset
                   sourceBytesPerRow:bytes_per_row
                 sourceBytesPerImage:sz
                          sourceSize:MTLSizeMake(w, h, 1)
                           toTexture:dst
                    destinationSlice:0
                    destinationLevel:level
                   destinationOrigin:MTLOriginMake(0, 0, 0)];
            };
            if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
                if (@available(iOS 26.0, *)) {
                    id<MTL4ComputeCommandEncoder> enc4 =
                        (id<MTL4ComputeCommandEncoder>)scheduler.BeginComputeOrBlit4(
                            @"AzaharMetal.UploadCustom4");
                    if (!enc4) return;
                    encode_custom(enc4);
                    scheduler.EndComputeOrBlit4(enc4);
                }
#endif
            } else {
                id<MTLCommandBuffer> cmd = scheduler.CommandBuffer();
                if (!cmd) return;
                id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
                blit.label = @"AzaharMetal.UploadCustom";
                encode_custom(blit);
                [blit endEncoding];
                scheduler.NoteNonPassCommand();
            }
        }
    };

    do_upload(Type::Base, color);
    if (const auto* normal = material->textures[static_cast<u32>(MapType::Normal)]) {
        do_upload(Type::Custom, normal);
    }
}

void Surface::Download(const VideoCore::BufferTextureCopy& download,
                       const VideoCore::StagingData& staging) {
    if (staging.mapped.empty()) {
        return;
    }

    const auto& drect = download.texture_rect;
    const u32 drw = (drect.right > drect.left) ? drect.GetWidth() : 0u;
    const u32 drh = (drect.top > drect.bottom) ? drect.GetHeight() : 0u;
    const u32 copy_bytes = drw * drh * 4u;

    const auto copy_bytes_rect_to_staging = [&](const u8* src_base) {
        if (drect.left == 0 && drect.bottom == 0 && drect.right == width && drect.top == height) {
            std::memcpy(staging.mapped.data(), src_base, copy_bytes);
        } else {
            const std::size_t row_bytes = static_cast<std::size_t>(drw) * 4u;
            const std::size_t src_stride = static_cast<std::size_t>(width) * 4u;
            for (u32 y = 0; y < drh; ++y) {
                const u8* src_row = src_base +
                                    static_cast<std::size_t>(drect.bottom + y) * src_stride +
                                    static_cast<std::size_t>(drect.left) * 4u;
                std::memcpy(staging.mapped.data() + static_cast<std::size_t>(y) * row_bytes,
                            src_row, row_bytes);
            }
        }
    };

    // 1-frame pipelined readback for small continuous D24S8 probes (e.g. MK7 sun occlusion):
    // serve frame N from the harvested frame N-1 probe BEFORE FlushDeferredDepthCopiesForTexture(),
    // avoiding both mid-pass TBDR pass splitting and synchronous GPU waits.
    if (pixel_format == PixelFormat::D24S8 && !has_pending_clear && download.texture_level == 0 &&
        drect.right > drect.left && drect.top > drect.bottom && drect.right <= width &&
        drect.top <= height && staging.size >= copy_bytes && runtime.CanPipelineD24S8Probe(*this)) {
        if (auto* probe = runtime.FindPipelinedD24S8Probe(addr, width, height);
            probe != nullptr && probe->has_last_bytes &&
            runtime.current_frame >= probe->last_download_frame &&
            (runtime.current_frame - probe->last_download_frame) <=
                TextureRuntime::PIPELINED_PROBE_MAX_FRAME_GAP) {
            scheduler.GetMasterSemaphore()->Refresh();
            runtime.HarvestCompletedProbe(*probe);
            if (pre_staged_depth && pre_staged_depth->valid &&
                pre_staged_depth->width == width && pre_staged_depth->height == height &&
                pre_staged_depth->byte_size == width * height * 4u &&
                scheduler.IsFree(pre_staged_depth->tick) &&
                runtime.HarvestPreStagedToBytes(*pre_staged_depth, probe->last_bytes.data(),
                                                static_cast<u32>(probe->last_bytes.size()))) {
                pre_staged_depth->consumed = true;
                for (u32 k = 0; k < probe->pending_count; ++k) {
                    if (auto& old = probe->pending_states[k]) {
                        old->consumed = true;
                    }
                    probe->pending_states[k].reset();
                }
                probe->pending_count = 0;
                copy_bytes_rect_to_staging(probe->last_bytes.data());
                probe->last_download_frame = runtime.current_frame;
                runtime.download_buffer.Commit(staging.size);
                return;
            }
            const bool pre_stage_ready_or_deferred =
                pre_staged_depth != nullptr &&
                ((pre_staged_depth->valid && pre_staged_depth->width == width &&
                  pre_staged_depth->height == height &&
                  pre_staged_depth->byte_size == probe->byte_size) ||
                 (!pre_staged_depth->valid && runtime.IsDeferredDepthCopyDest(Texture())));
            if (pre_stage_ready_or_deferred) {
                bool already_queued = false;
                for (u32 k = 0; k < probe->pending_count; ++k) {
                    if (probe->pending_states[k] == pre_staged_depth) {
                        already_queued = true;
                        break;
                    }
                }
                if (!already_queued) {
                    if (probe->pending_count >= TextureRuntime::PIPELINED_PROBE_QUEUE_DEPTH) {
                        auto oldest = probe->pending_states[0];
                        if (oldest && oldest->valid && oldest->tick < scheduler.CurrentTick() &&
                            oldest->byte_size == probe->byte_size) {
                            scheduler.Wait(oldest->tick, WaitReason::D24S8QFull);
                            (void)runtime.HarvestPreStagedToBytes(
                                *oldest, probe->last_bytes.data(),
                                static_cast<u32>(probe->last_bytes.size()));
                            oldest->consumed = true;
                        }
                        for (u32 k = 1; k < probe->pending_count; ++k) {
                            probe->pending_states[k - 1] = std::move(probe->pending_states[k]);
                        }
                        --probe->pending_count;
                        probe->pending_states[probe->pending_count].reset();
                    }
                    probe->pending_states[probe->pending_count++] = pre_staged_depth;
                }
                copy_bytes_rect_to_staging(probe->last_bytes.data());
                probe->last_download_frame = runtime.current_frame;
                runtime.download_buffer.Commit(staging.size);
                return;
            }
        }
    }

    if (pixel_format == PixelFormat::D24S8) {
        runtime.FlushDeferredDepthCopiesForTexture(Texture());
        if (!has_pending_clear) {
            runtime.MarkPersistentDepth(addr, width, height, 180u, "dl_fast");
            runtime.MarkFullClearDepthRead(addr, width, height, 300u, "dl_fast");
            single_pass_clear_streak = 0;
            ResetFullClearDeadStoreStreaks();
        }
    }

    // Fast CPU path when the surface holds only an unrendered pending clear: synthesize the
    // exact clear bytes into staging with zero GPU work, zero scaling, and zero FlushAndWait!
    if (has_pending_clear && download.texture_level == 0 && !IsCustom()) {
        const u32 w = download.texture_rect.GetWidth();
        const u32 h = download.texture_rect.GetHeight();
        const u32 px_count = w * h;
        const auto to_u8 = [](f32 v) -> u8 {
            return static_cast<u8>(std::clamp<s32>(
                static_cast<s32>(std::lround(std::clamp(v, 0.0f, 1.0f) * 255.0f)), 0, 255));
        };
        if (pixel_format == PixelFormat::D16 && staging.size >= px_count * 2u) {
            const u16 d16 = static_cast<u16>(std::clamp<s32>(
                static_cast<s32>(std::lround(std::clamp(pending_clear_value.depth, 0.0f, 1.0f) *
                                             65535.0f)),
                0, 65535));
            auto* dst16 = reinterpret_cast<u16*>(staging.mapped.data());
            std::fill(dst16, dst16 + px_count, d16);
            runtime.download_buffer.Commit(staging.size);
            return;
        }
        if ((pixel_format == PixelFormat::D24 || pixel_format == PixelFormat::D24S8) &&
            staging.size >= px_count * 4u) {
            const u32 d24 = static_cast<u32>(std::clamp<s64>(
                static_cast<s64>(std::lround(std::clamp(pending_clear_value.depth, 0.0f, 1.0f) *
                                             16777215.0)),
                0, 16777215));
            const u32 s = (pixel_format == PixelFormat::D24S8)
                              ? static_cast<u32>(pending_clear_value.stencil)
                              : 0u;
            const u32 packed = s | (d24 << 8u);
            auto* dst32 = reinterpret_cast<u32*>(staging.mapped.data());
            std::fill(dst32, dst32 + px_count, packed);
            runtime.download_buffer.Commit(staging.size);
            return;
        }
        if (traits.native == MTLPixelFormatB5G6R5Unorm && staging.size >= px_count * 2u) {
            const u16 r5 = static_cast<u16>(std::clamp<s32>(
                static_cast<s32>(std::lround(std::clamp(pending_clear_value.color[0], 0.0f, 1.0f) *
                                             31.0f)),
                0, 31));
            const u16 g6 = static_cast<u16>(std::clamp<s32>(
                static_cast<s32>(std::lround(std::clamp(pending_clear_value.color[1], 0.0f, 1.0f) *
                                             63.0f)),
                0, 63));
            const u16 b5 = static_cast<u16>(std::clamp<s32>(
                static_cast<s32>(std::lround(std::clamp(pending_clear_value.color[2], 0.0f, 1.0f) *
                                             31.0f)),
                0, 31));
            const u16 packed = static_cast<u16>((r5 << 11u) | (g6 << 5u) | b5);
            auto* dst16 = reinterpret_cast<u16*>(staging.mapped.data());
            std::fill(dst16, dst16 + px_count, packed);
            runtime.download_buffer.Commit(staging.size);
            return;
        }
        if (traits.native == MTLPixelFormatRGBA8Unorm && staging.size >= px_count * 4u) {
            const std::array<u8, 4> c{
                to_u8(pending_clear_value.color[0]),
                to_u8(pending_clear_value.color[1]),
                to_u8(pending_clear_value.color[2]),
                to_u8(pending_clear_value.color[3]),
            };
            u32 packed = 0;
            std::memcpy(&packed, c.data(), sizeof(packed));
            auto* dst32 = reinterpret_cast<u32*>(staging.mapped.data());
            std::fill(dst32, dst32 + px_count, packed);
            runtime.download_buffer.Commit(staging.size);
            return;
        }
    }

    // Series 13 fast path: learned pre-staged small D24S8 readback (e.g. MK7 sun occlusion).
    if (!PartialFallbackCoversRead(drect.right * res_scale, drect.top * res_scale)) {
        MaterializePartialFallback();
    }
    if (pixel_format == PixelFormat::D24S8 && pre_staged_depth && pre_staged_depth->valid &&
        download.texture_level == 0 && drect.right > drect.left && drect.top > drect.bottom &&
        drect.left >= pre_staged_depth->rect.left &&
        drect.bottom >= pre_staged_depth->rect.bottom &&
        drect.right <= pre_staged_depth->rect.right &&
        drect.top <= pre_staged_depth->rect.top && pre_staged_depth->width == width &&
        pre_staged_depth->height == height && staging.size >= copy_bytes &&
        runtime.pre_stage_mapped != nullptr) {
        auto state = pre_staged_depth;
        const auto& p_rect = state->rect;
        if (state->tick >= scheduler.CurrentTick()) {
            // The pre-staged copy is still inside the uncommitted command buffer: mark this
            // address for immediate early flush on future copies so next frame won't stall.
            if (p_rect.left == 0 && p_rect.bottom == 0 && p_rect.GetWidth() == width &&
                p_rect.GetHeight() == height) {
                runtime.LearnD24S8Readback(addr, true);
            } else {
                runtime.LearnDirectD24S8Readback(addr, p_rect, true);
            }
        }
        scheduler.Wait(state->tick, WaitReason::D24S8Fast);
        runtime.download_buffer.Commit(staging.size);
        const u8* base_src =
            runtime.pre_stage_mapped +
            static_cast<std::size_t>(state->slot) * TextureRuntime::PRE_STAGE_SLOT_SIZE;
        if (drect.left == p_rect.left && drect.bottom == p_rect.bottom &&
            drect.right == p_rect.right && drect.top == p_rect.top) {
            std::memcpy(staging.mapped.data(), base_src, state->byte_size);
        } else {
            const u32 p_w = p_rect.GetWidth();
            const std::size_t row_bytes = static_cast<std::size_t>(drw) * 4u;
            const std::size_t src_stride = static_cast<std::size_t>(p_w) * 4u;
            const u32 rel_x = drect.left - p_rect.left;
            const u32 rel_y = drect.bottom - p_rect.bottom;
            for (u32 y = 0; y < drh; ++y) {
                const u8* src_row = base_src +
                                    static_cast<std::size_t>(rel_y + y) * src_stride +
                                    static_cast<std::size_t>(rel_x) * 4u;
                std::memcpy(staging.mapped.data() + static_cast<std::size_t>(y) * row_bytes,
                            src_row, row_bytes);
            }
        }
        if (state->patch_virtual_stencil) {
            u8* dst = staging.mapped.data();
            const std::size_t words = static_cast<std::size_t>(drw) * drh;
            for (std::size_t i = 0; i < words; ++i) {
                dst[i * 4] = state->virtual_stencil_val;
            }
        }
        state->consumed = true;
        if (runtime.CanPipelineD24S8Probe(*this) && download.texture_level == 0 && drect.left == 0 &&
            drect.bottom == 0 && drect.right == width && drect.top == height &&
            copy_bytes <= TextureRuntime::PIPELINED_PROBE_MAX_BYTES &&
            staging.mapped.size() >= copy_bytes) {
            if (auto* probe = runtime.UpsertPipelinedD24S8Probe(addr, width, height)) {
                std::memcpy(probe->last_bytes.data(), staging.mapped.data(), copy_bytes);
                probe->byte_size = copy_bytes;
                probe->has_last_bytes = true;
                probe->last_download_frame = runtime.current_frame;
                probe->pending_states.fill(nullptr);
                probe->pending_count = 0;
            }
        }
        return;
    }

    const bool patch_virtual_stencil = (pixel_format == PixelFormat::D24S8) && stencil_virtual;
    const u8 virtual_stencil_val = stencil_value;
    bool encoded = false;
    SCOPE_EXIT({
        if (encoded) {
            scheduler.FlushAndWait(WaitReason::DlSyncOther);
        }
        runtime.download_buffer.Commit(staging.size);
        if (encoded && patch_virtual_stencil) {
            // metal_depth_to_buffer_comp packs s | (d24 << 8) (little-endian byte 0 = stencil).
            u8* dst = staging.mapped.data();
            const std::size_t words = staging.mapped.size() / sizeof(u32);
            for (std::size_t i = 0; i < words; ++i) {
                dst[i * 4] = virtual_stencil_val;
            }
        }
        if (encoded && pixel_format == PixelFormat::D24S8 &&
            runtime.CanPipelineD24S8Probe(*this) && download.texture_level == 0 && drect.left == 0 &&
            drect.bottom == 0 && drect.right == width && drect.top == height &&
            copy_bytes <= TextureRuntime::PIPELINED_PROBE_MAX_BYTES &&
            staging.mapped.size() >= copy_bytes) {
            if (auto* probe = runtime.UpsertPipelinedD24S8Probe(addr, width, height)) {
                std::memcpy(probe->last_bytes.data(), staging.mapped.data(), copy_bytes);
                probe->byte_size = copy_bytes;
                probe->has_last_bytes = true;
                probe->last_download_frame = runtime.current_frame;
                probe->pending_states.fill(nullptr);
                probe->pending_count = 0;
            }
        }
    });

    if (HasDeferredBlit() && pixel_format != PixelFormat::D24S8 && download.texture_level == 0) {
        auto pin = deferred_blit.pin;
        id<MTLTexture> pin_tex = pin ? pin->texture : nil;
        if (pin_tex) {
            EnsureBaseHandle();
            id<MTLTexture> base_tex = handles[Type::Base].Texture();
            if (base_tex) {
                const auto& db = deferred_blit;
                const auto req = download.texture_rect * res_scale;
                const s32 s_left = (db.src_rect.left <= db.src_rect.right)
                                       ? (static_cast<s32>(db.src_rect.left) +
                                          static_cast<s32>(req.left))
                                       : (static_cast<s32>(db.src_rect.left) -
                                          static_cast<s32>(req.left));
                const s32 s_right = (db.src_rect.left <= db.src_rect.right)
                                        ? (static_cast<s32>(db.src_rect.left) +
                                           static_cast<s32>(req.right))
                                        : (static_cast<s32>(db.src_rect.left) -
                                           static_cast<s32>(req.right));
                const s32 s_bottom = (db.src_rect.bottom <= db.src_rect.top)
                                         ? (static_cast<s32>(db.src_rect.bottom) +
                                            static_cast<s32>(req.bottom))
                                         : (static_cast<s32>(db.src_rect.bottom) -
                                            static_cast<s32>(req.bottom));
                const s32 s_top = (db.src_rect.bottom <= db.src_rect.top)
                                      ? (static_cast<s32>(db.src_rect.bottom) +
                                         static_cast<s32>(req.top))
                                      : (static_cast<s32>(db.src_rect.bottom) -
                                         static_cast<s32>(req.top));
                const VideoCore::TextureBlit blit_info{
                    .src_level = 0,
                    .dst_level = 0,
                    .src_layer = 0,
                    .dst_layer = 0,
                    .src_rect = Common::Rectangle<u32>{
                        static_cast<u32>(std::max<s32>(0, s_left)),
                        static_cast<u32>(std::max<s32>(0, s_top)),
                        static_cast<u32>(std::max<s32>(0, s_right)),
                        static_cast<u32>(std::max<s32>(0, s_bottom)),
                    },
                    .dst_rect = download.texture_rect,
                };
                runtime.blit_helper.BlitColorTexture(pin_tex, 0, 0, base_tex, 0, 0, blit_info,
                                                     res_scale != 1, 0);
                pin->last_read_tick = scheduler.CurrentTick();
            }
        }
    } else {
        EnsureMaterialized();
        runtime.renderpass_cache.EndRendering();

        if (pixel_format == PixelFormat::D24S8) {
            runtime.MarkPersistentDepth(addr, width, height, 300u, "download");
            runtime.MarkFullClearDepthRead(addr, width, height, 300u, "download");
            single_pass_clear_streak = 0;
            ResetFullClearDeadStoreStreaks();
            const bool had_pre_staged = (pre_staged_depth && pre_staged_depth->valid);
            if (populated_by_copy && runtime.CanPreStageD24S8(*this) &&
                download.texture_level == 0 && drect.right > drect.left &&
                drect.top > drect.bottom && drect.right <= width && drect.top <= height) {
                runtime.LearnD24S8Readback(addr, true);
            } else if (download.texture_level == 0 &&
                       runtime.CanPreStageD24S8Rect(*this, drect)) {
                runtime.LearnDirectD24S8Readback(addr, drect, true);
            }
            static std::atomic<u32> sync_d24s8_logs{0};
            if (sync_d24s8_logs.fetch_add(1, std::memory_order_relaxed) < 4u) {
                char msg[160];
                std::snprintf(msg, sizeof(msg),
                              "d24s8_sync_dl surf=%ux%u drect=%u,%u-%u,%u pop_copy=%u prestaged=%u",
                              width, height, drect.left, drect.bottom, drect.right, drect.top,
                              populated_by_copy ? 1u : 0u, had_pre_staged ? 1u : 0u);
                instance.EmitDiagnostic("rb-metal", msg);
            }
            encoded = runtime.blit_helper.DepthToBuffer(
                *this, runtime.download_buffer.Handle(), download.buffer_offset, download,
                /*skip_stencil_materialize=*/patch_virtual_stencil);
            return;
        }

        EnsureBaseHandle();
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
        const auto encode_download = [&](auto enc) {
            [enc copyFromTexture:src
                      sourceSlice:0
                      sourceLevel:download.texture_level
                     sourceOrigin:MTLOriginMake(rect.left, rect.bottom, 0)
                       sourceSize:MTLSizeMake(rw, rh, 1)
                         toBuffer:runtime.download_buffer.Handle()
                destinationOffset:download.buffer_offset
           destinationBytesPerRow:dst_row_pixels * bpp
         destinationBytesPerImage:dst_row_pixels * rh * bpp];
        };
        if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
            if (@available(iOS 26.0, *)) {
                id<MTL4ComputeCommandEncoder> enc4 =
                    (id<MTL4ComputeCommandEncoder>)scheduler.BeginComputeOrBlit4(
                        @"AzaharMetal.Download4");
                if (!enc4) return;
                encode_download(enc4);
                scheduler.EndComputeOrBlit4(enc4);
                encoded = true;
            }
#endif
        } else {
            id<MTLCommandBuffer> cmd = scheduler.CommandBuffer();
            if (!cmd) return;
            id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
            blit.label = @"AzaharMetal.Download";
            encode_download(blit);
            [blit endEncoding];
            scheduler.NoteNonPassCommand();
            encoded = true;
        }
    }
}

void Surface::ScaleUp(u32 new_scale, u8) {
    if (res_scale == new_scale) return;
    ClearPreStagedDepth();
    InvalidateUniformClear();
    MarkCopyViewDirty();
    MaterializePartialFallback();
    EnsureMaterialized();
    DetachAllPins();

    const u32 old_scale = res_scale;
    res_scale = new_scale;
    if (new_scale == 1) {
        InvalidateUploadedAlpha();
        EnsureBaseHandle();
        if (old_scale != 1 && handles[Type::Scaled].Texture()) {
            const VideoCore::TextureBlit down_blit{
                .src_level = 0,
                .dst_level = 0,
                .src_layer = 0,
                .dst_layer = 0,
                .src_rect = {0, height * old_scale, width * old_scale, 0},
                .dst_rect = {0, height, width, 0},
            };
            BlitScale(down_blit, false);
        }
        current = Type::Base;
        view_generation = ++next_ring_gen;
        return;
    }

    const MTLPixelFormat format = traits.native;
    MTLTextureUsage usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    if (shader_storage && format == MTLPixelFormatRGBA8Unorm) {
        usage |= MTLTextureUsagePixelFormatView | MTLTextureUsageShaderWrite;
    } else if ((HasStencilFormat(format) && stencil_view_capable) ||
               texture_type == TextureType::CubeMap) {
        usage |= MTLTextureUsagePixelFormatView;
    }

    const bool was_memoryless = is_memoryless;
    bool preserve_scaled = false;
    if (old_scale > 1 && handles[Type::Scaled].Texture() != nil && !has_pending_clear &&
        !was_memoryless) {
        EnsureBaseHandle();
        const VideoCore::TextureBlit down_blit{
            .src_level = 0,
            .dst_level = 0,
            .src_layer = 0,
            .dst_layer = 0,
            .src_rect = {0, height * old_scale, width * old_scale, 0},
            .dst_rect = {0, height, width, 0},
        };
        BlitScale(down_blit, false);
        preserve_scaled = true;
    }

    runtime.RetireHandle(handles[Type::Scaled]);
    handles[Type::Scaled].Create(GetScaledWidth(), GetScaledHeight(), levels, texture_type, format,
                                 1, usage, MTLStorageModePrivate, {}, TexAllocSite::ScaleUp,
                                 &runtime);
    is_memoryless = false;
    view_generation = ++next_ring_gen;

    const VideoCore::TextureBlit blit_info{
        .src_level = 0,
        .dst_level = 0,
        .src_layer = 0,
        .dst_layer = 0,
        .src_rect = {0, height, width, 0},
        .dst_rect = {0, GetScaledHeight(), GetScaledWidth(), 0},
    };
    if (old_scale == 1 || preserve_scaled) {
        if (preserve_scaled) {
            InvalidateUploadedAlpha();
        }
        BlitScale(blit_info, true);
    }
    current = Type::Scaled;
}

// ============================================================================
// Framebuffer
// ============================================================================

Framebuffer::Framebuffer(TextureRuntime&, const VideoCore::FramebufferParams& params,
                         Surface* color, Surface* depth_stencil)
    : VideoCore::FramebufferParams{params}, has_color{color != nullptr},
      has_depth{depth_stencil != nullptr} {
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
        desc.supportArgumentBuffers = YES;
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
