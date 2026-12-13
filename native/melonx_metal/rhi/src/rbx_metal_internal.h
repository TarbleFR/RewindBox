// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

#ifndef REWINDBOX_MELONX_METAL_INTERNAL_H
#define REWINDBOX_MELONX_METAL_INTERNAL_H

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

#include "melonx_metal_rhi.h"

#include <TargetConditionals.h>
#include <atomic>
#include <cstdint>
#include <mutex>
#include <unordered_map>
#include <vector>

namespace rbx_metal {

inline constexpr uint64_t kSmallSharedBufferMaxBytes     = 512ull * 1024ull;
inline constexpr uint64_t kSmallSharedBufferHeapBytes    = 2ull * 1024ull * 1024ull;
inline constexpr uint64_t kSmallPrivateTextureMaxBytes   = 256ull * 1024ull;
inline constexpr uint64_t kSmallPrivateTextureHeapBytes  = 2ull * 1024ull * 1024ull;
inline constexpr uint64_t kAstcPrivateTextureMaxBytes    = 1024ull * 1024ull;
inline constexpr uint64_t kAstcPrivateTextureHeapBytes   = 4ull * 1024ull * 1024ull;

enum class HeapClass : uint8_t {
    SmallSharedBuffer = 0,
    SmallPrivateTexture = 1,
    AstcPrivateTexture = 2,
};

struct HeapBucketEntry {
    id<MTLHeap> heap = nil;
    uint64_t sizeBytes = 0;
    uint32_t activeAllocations = 0;
    HeapClass heapClass = HeapClass::SmallSharedBuffer;
};

struct BufferRecord {
    id<MTLBuffer> buffer = nil;
    uint64_t sizeBytes = 0;
    uint32_t storage = RBX_METAL_STORAGE_PRIVATE;
    uint32_t usage = RBX_METAL_BUF_DEFAULT;
    uint64_t heapId = 0; // 0 = dedicated allocation
    void *hostPtr = nullptr;
};

struct TextureRecord {
    id<MTLTexture> texture = nil;
    uint64_t estimatedBytes = 0;
    uint32_t effectiveStorage = RBX_METAL_STORAGE_PRIVATE;
    uint32_t width = 0;
    uint32_t height = 0;
    uint64_t heapId = 0; // 0 = dedicated allocation
};

struct DeviceContext {
    std::mutex mutex;
    id<MTLDevice> device = nil;
    id<MTLCommandQueue> queue = nil;
    __weak CAMetalLayer *layer = nil;
    rbx_metal_caps_t caps{};

    uint64_t nextHandle = 1;
    std::unordered_map<uint64_t, BufferRecord> buffers;
    std::unordered_map<uint64_t, TextureRecord> textures;
    std::unordered_map<uint64_t, HeapBucketEntry> heaps;

    std::atomic<uint64_t> peakAllocatedBytes{0};
    uint64_t unifiedNoCopyBytes = 0;
    uint64_t sharedBuffersBytes = 0;
    uint64_t privateBuffersBytes = 0;
    uint64_t texturesPrivateBytes = 0;
    uint64_t texturesMemorylessVirtualBytes = 0;
    uint64_t argumentBuffersBytes = 0;
    uint32_t unifiedNoCopyCount = 0;
    uint32_t sharedBuffersCount = 0;
    uint32_t privateBuffersCount = 0;
    uint32_t texturesPrivateCount = 0;
    uint32_t texturesMemorylessCount = 0;
    uint32_t trimPasses = 0;
    uint64_t trimReclaimedBytes = 0;
};

DeviceContext *FromHandle(rbx_metal_device_t handle);
void UpdatePeakAllocated(DeviceContext *ctx);
MTLPixelFormat ToMetalPixelFormat(uint32_t fmt);
bool IsAstcPixelFormat(uint32_t fmt);
bool IsDepthOrStencilPixelFormat(uint32_t fmt);
uint64_t EstimateTextureBytes(const rbx_metal_texture_desc_t &desc);
void ReleaseAllHeapsLocked(DeviceContext *ctx);

} // namespace rbx_metal

#endif // REWINDBOX_MELONX_METAL_INTERNAL_H
