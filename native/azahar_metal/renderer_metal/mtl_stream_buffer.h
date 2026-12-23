// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// Zero-copy Apple Silicon Unified Memory ring buffer (MTLStorageModeShared).

#pragma once

#include <optional>
#include <tuple>
#include <vector>

#include "common/common_types.h"
#include "video_core/renderer_metal/mtl_common.h"

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

namespace Metal {

enum class BufferType : u32 {
    Upload = 0,
    Download = 1,
    Stream = 2,
};

class Instance;
class Scheduler;

class StreamBuffer final {
public:
    explicit StreamBuffer(const Instance& instance, Scheduler& scheduler, u64 size,
                          BufferType type = BufferType::Stream,
                          StreamBufId buf_id = StreamBufId::Vertex);
    ~StreamBuffer();

    StreamBuffer(const StreamBuffer&) = delete;
    StreamBuffer& operator=(const StreamBuffer&) = delete;

    /// Reserves an aligned slice from the ring buffer.
    /// Returns (cpu_ptr, byte_offset, wrapped_or_invalidated).
    std::tuple<u8*, u32, bool> Map(u32 size, u64 alignment);

    /// Returns true if mapping `size` bytes with `alignment` would wrap the ring buffer.
    bool WillWrap(u32 size, u64 alignment) const noexcept;

    /// Advances the ring cursor by `size` bytes.
    void Commit(u32 size);

    u64 Size() const noexcept { return stream_buffer_size; }

#ifdef __OBJC__
    id<MTLBuffer> Handle() const noexcept { return buffer; }
#endif

private:
    struct Watch {
        u64 tick{};
        u64 upper_bound{};
    };

    void CreateBuffers(u64 preferred_size);
    void ReserveWatches(std::vector<Watch>& watches, std::size_t grow_size);
    void WaitPendingOperations(u64 requested_upper_bound);

    const Instance& instance;
    Scheduler& scheduler;
#ifdef __OBJC__
    id<MTLBuffer> buffer{nil};
#else
    void* buffer{nullptr};
#endif
    u8* mapped{nullptr};
    u64 stream_buffer_size{0};
    BufferType type{BufferType::Stream};
    StreamBufId buf_id{StreamBufId::Vertex};

    u32 offset{0};
    u32 mapped_size{0};

    std::vector<Watch> current_watches;
    std::size_t current_watch_cursor{0};
    std::optional<std::size_t> invalidation_mark;

    std::vector<Watch> previous_watches;
    std::size_t wait_cursor{0};
    u64 wait_bound{0};
};

} // namespace Metal
