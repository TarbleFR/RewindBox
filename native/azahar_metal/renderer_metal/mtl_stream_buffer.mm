// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>

#include "common/alignment.h"
#include "common/assert.h"
#include "common/logging/log.h"
#include "video_core/renderer_metal/mtl_instance.h"
#include "video_core/renderer_metal/mtl_scheduler.h"
#include "video_core/renderer_metal/mtl_stream_buffer.h"

namespace Metal {

namespace {
constexpr std::size_t WATCHES_INITIAL_RESERVE = 0x4000;
constexpr std::size_t WATCHES_RESERVE_CHUNK = 0x1000;
constexpr u64 WATCH_GRANULARITY = 0x1000;
} // namespace

StreamBuffer::StreamBuffer(const Instance& instance_, Scheduler& scheduler_, u64 size,
                           BufferType type_, StreamBufId buf_id_)
    : instance{instance_}, scheduler{scheduler_}, type{type_}, buf_id{buf_id_} {
    CreateBuffers(size);
    ReserveWatches(current_watches, WATCHES_INITIAL_RESERVE);
    ReserveWatches(previous_watches, WATCHES_INITIAL_RESERVE);
}

StreamBuffer::~StreamBuffer() {
    @autoreleasepool {
        if (buffer) {
            instance.UnregisterAllocation(buffer);
            instance.CommitResidencyIfNeeded();
            buffer = nil;
        }
        mapped = nullptr;
    }
}

void StreamBuffer::CreateBuffers(u64 preferred_size) {
    @autoreleasepool {
        id<MTLDevice> dev = instance.GetDevice();
        if (!dev) {
            return;
        }
        stream_buffer_size = Common::AlignUp<u64>(preferred_size, 4096);
        // Apple Silicon Unified Memory: MTLResourceStorageModeShared provides coherent zero-copy
        // CPU/GPU access. Write-combined mode optimizes write-only upload/stream buffers; default
        // cache mode keeps CPU readbacks fast for Download buffers.
        MTLResourceOptions opts = MTLResourceStorageModeShared;
        if (type != BufferType::Download) {
            opts |= MTLResourceCPUCacheModeWriteCombined;
        }
        buffer = [dev newBufferWithLength:static_cast<NSUInteger>(stream_buffer_size)
                                  options:opts];
        if (!buffer) {
            LOG_CRITICAL(Render, "Metal: failed allocating {} byte StreamBuffer",
                         stream_buffer_size);
            return;
        }
        switch (type) {
        case BufferType::Upload:
            buffer.label = @"AzaharMetal.UploadBuffer";
            break;
        case BufferType::Download:
            buffer.label = @"AzaharMetal.DownloadBuffer";
            break;
        case BufferType::Stream:
            buffer.label = @"AzaharMetal.StreamBuffer";
            break;
        }
        mapped = static_cast<u8*>(buffer.contents);
        instance.RegisterAllocation(buffer);
    }
}

void StreamBuffer::ReserveWatches(std::vector<Watch>& watches, std::size_t grow_size) {
    watches.resize(watches.size() + grow_size);
}

bool StreamBuffer::WillWrap(u32 size, u64 alignment) const noexcept {
    const u64 aligned_off = (alignment > 0) ? Common::AlignUp<u64>(offset, alignment) : offset;
    return aligned_off + size > stream_buffer_size;
}

std::tuple<u8*, u32, bool> StreamBuffer::Map(u32 size, u64 alignment) {
    if (!mapped || size == 0 || size > stream_buffer_size) {
        if (size > stream_buffer_size) {
            LOG_ERROR(Render, "Metal StreamBuffer::Map request {} exceeds capacity {}", size,
                      stream_buffer_size);
        }
        mapped_size = 0;
        return {nullptr, 0, false};
    }
    mapped_size = size;

    if (alignment > 0) {
        offset = static_cast<u32>(Common::AlignUp<u64>(offset, alignment));
    }

    u64 wait_tick = 0;
    bool invalidate = false;
    if (static_cast<u64>(offset) + size > stream_buffer_size) {
        // Wrap around to start of ring buffer
        const auto idx = static_cast<std::size_t>(buf_id);
        if (idx < LiveMetrics::kStreamBufCount) {
            instance.Metrics().stream_buf_wraps[idx].fetch_add(1, std::memory_order_relaxed);
        }
        invalidate = true;
        invalidation_mark = current_watch_cursor;
        std::swap(current_watches, previous_watches);
        current_watch_cursor = 0;
        offset = 0;
        wait_cursor = 0;
        wait_bound = 0;
    }

    const u64 mapped_upper_bound = static_cast<u64>(offset) + size;
    if (mapped_upper_bound > wait_bound) {
        WaitPendingOperations(mapped_upper_bound);
    }
    (void)wait_tick;

    return {mapped + offset, offset, invalidate};
}

void StreamBuffer::Commit(u32 size) {
    if (size == 0) {
        mapped_size = 0;
        return;
    }
    if (size > mapped_size) {
        LOG_ERROR(Render, "Metal StreamBuffer::Commit {} exceeded reserved {}", size, mapped_size);
        size = mapped_size;
    }

    offset += size;
    mapped_size = 0;
    const auto idx = static_cast<std::size_t>(buf_id);
    if (idx < LiveMetrics::kStreamBufCount) {
        instance.Metrics().stream_buf_bytes[idx].fetch_add(size, std::memory_order_relaxed);
    }
    if (current_watch_cursor + 1 >= current_watches.size()) {
        ReserveWatches(current_watches, WATCHES_RESERVE_CHUNK);
    }
    auto& watch = current_watches[current_watch_cursor++];
    watch.upper_bound = offset;
    watch.tick = scheduler.CurrentTick();
}

void StreamBuffer::WaitPendingOperations(u64 requested_upper_bound) {
    if (!invalidation_mark) {
        return;
    }
    u64 max_tick = 0;
    while (requested_upper_bound > wait_bound && wait_cursor < *invalidation_mark) {
        const auto& watch = previous_watches[wait_cursor];
        wait_bound = watch.upper_bound;
        ++wait_cursor;
        if (watch.tick > max_tick) {
            max_tick = watch.tick;
        }
    }
    if (max_tick != 0) {
        const auto idx = static_cast<std::size_t>(buf_id);
        auto& metrics = instance.Metrics();
        if (max_tick >= scheduler.CurrentTick()) {
            if (idx < LiveMetrics::kStreamBufCount) {
                metrics.stream_buf_self_flushes[idx].fetch_add(1, std::memory_order_relaxed);
            }
            scheduler.Flush();
        }
        constexpr auto sb_reason = static_cast<std::size_t>(WaitReason::StreamBuf);
        const u64 w0 = metrics.sync_wait_reasons[sb_reason].load(std::memory_order_relaxed);
        const u64 ns0 = metrics.sync_wait_reason_ns[sb_reason].load(std::memory_order_relaxed);
        scheduler.Wait(max_tick, WaitReason::StreamBuf);
        const u64 dw = metrics.sync_wait_reasons[sb_reason].load(std::memory_order_relaxed) - w0;
        const u64 dns =
            metrics.sync_wait_reason_ns[sb_reason].load(std::memory_order_relaxed) - ns0;
        if (dw > 0 && idx < LiveMetrics::kStreamBufCount) {
            metrics.stream_buf_waits[idx].fetch_add(dw, std::memory_order_relaxed);
            metrics.stream_buf_wait_ns[idx].fetch_add(dns, std::memory_order_relaxed);
        }
    }
}

} // namespace Metal
