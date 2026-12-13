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
#include <string>
#include <unordered_map>
#include <vector>

namespace rbx_metal {

inline constexpr uint64_t kSmallSharedBufferMaxBytes    = 512ull * 1024ull;
inline constexpr uint64_t kSmallSharedBufferHeapBytes   = 2ull * 1024ull * 1024ull;
inline constexpr uint64_t kSmallPrivateTextureMaxBytes  = 256ull * 1024ull;
inline constexpr uint64_t kSmallPrivateTextureHeapBytes = 2ull * 1024ull * 1024ull;
inline constexpr uint64_t kAstcPrivateTextureMaxBytes   = 1024ull * 1024ull;
inline constexpr uint64_t kAstcPrivateTextureHeapBytes  = 4ull * 1024ull * 1024ull;
inline constexpr uint32_t kMaxOcclusionQuerySlots       = 2048u;
inline constexpr uint32_t kBufferSizeSlot               = 29u;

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
    uint32_t pixelFormat = RBX_METAL_FMT_RGBA8_UNORM;
    uint64_t heapId = 0; // 0 = dedicated allocation / view
    uint8_t isAlias = 0;
};

struct SamplerRecord {
    id<MTLSamplerState> sampler = nil;
    uint64_t resourceId = 0;
};

struct ShaderRecord {
    id<MTLLibrary> library = nil;
    id<MTLFunction> function = nil;
    uint32_t stage = RBX_METAL_STAGE_VERTEX;
    uint32_t firstVbSlot = 16u;
    uint32_t tgSizeX = 1u;
    uint32_t tgSizeY = 1u;
    uint32_t tgSizeZ = 1u;
    uint8_t needsBufferSizes = 0;
    uint8_t preciseMath = 0;
    std::string entryName = "main0";
    std::string mslSource;
    std::vector<rbx_metal_shader_binding_t> bindings;
};

struct ArchiveRecord {
    id<MTLBinaryArchive> archive = nil;
};

struct SharedPsoEntry {
    id<MTLRenderPipelineState> pso = nil;
    uint32_t refCount = 0;
};

struct PipelineRecord {
    id<MTLRenderPipelineState> renderPso = nil;
    id<MTLComputePipelineState> computePso = nil;
    uint64_t psoKeyHash = 0;
    uint32_t tgSizeX = 1u;
    uint32_t tgSizeY = 1u;
    uint32_t tgSizeZ = 1u;
    uint8_t isCompute = 0;
    uint8_t sharedKey = 0;
};

struct ResourceArrayRecord {
    id<MTLBuffer> argBuffer = nil;
    uint32_t count = 0;
    uint8_t isImage = 0;
    uint8_t isBuffer = 0;
    uint64_t bufferBytes = 0;
    std::vector<id<MTLResource>> trackedResources;
};

struct QueryRecord {
    uint32_t slot = 0;
    uint64_t signalAtEnd = 0;
    uint8_t ended = 0;
};

struct DeviceContext {
    std::mutex mutex;
    id<MTLDevice> device = nil;
    id<MTLCommandQueue> queue = nil;
    __weak CAMetalLayer *layer = nil;
    rbx_metal_caps_t caps{};

    // Synchronization & iOS 18 residency
    id<MTLSharedEvent> sharedEvent = nil;
    id residencySet = nil; // MTLResidencySet (iOS 18+ / macOS 15+)
    std::atomic<uint64_t> lastSubmittedSync{0};
    std::atomic<uint64_t> lastCompletedSync{0};
    uint64_t pendingSignalSync = 0;

    // Dummy / internal resources
    id<MTLTexture> dummyTexture = nil;
    id<MTLSamplerState> dummySampler = nil;
    id<MTLBuffer> zeroBuffer = nil;
    id<MTLBuffer> visibilityBuffer = nil;
    std::vector<uint8_t> visibilitySlotInUse;
    uint64_t activeQueryHandle = 0;
    std::unordered_map<uint64_t, id<MTLDepthStencilState>> depthStencilCache;

    // Internal fullscreen blit/present pipelines
    id<MTLLibrary> internalLib = nil;
    id<MTLFunction> blitVertFn = nil;
    id<MTLFunction> blitFragFn = nil;
    id<MTLSamplerState> nearestSampler = nil;
    id<MTLSamplerState> linearSampler = nil;
    std::unordered_map<uint32_t, id<MTLRenderPipelineState>> blitPipelines;

    // Handle tables
    uint64_t nextHandle = 1;
    std::unordered_map<uint64_t, BufferRecord> buffers;
    std::unordered_map<uint64_t, TextureRecord> textures;
    std::unordered_map<uint64_t, SamplerRecord> samplers;
    std::unordered_map<uint64_t, ShaderRecord> shaders;
    std::unordered_map<uint64_t, ArchiveRecord> archives;
    std::unordered_map<uint64_t, PipelineRecord> pipelines;
    std::unordered_map<uint64_t, SharedPsoEntry> sharedRenderPsos;
    std::unordered_map<uint64_t, ResourceArrayRecord> resourceArrays;
    std::unordered_map<uint64_t, QueryRecord> queries;
    std::unordered_map<uint64_t, HeapBucketEntry> heaps;

    // Active command recording state (owned by render thread)
    id<MTLCommandBuffer> activeCmd = nil;
    id<MTLRenderCommandEncoder> renderEnc = nil;
    id<MTLComputeCommandEncoder> computeEnc = nil;
    id<MTLBlitCommandEncoder> blitEnc = nil;
    id<MTLRenderPipelineState> boundRenderPso = nil;
    id<MTLComputePipelineState> boundComputePso = nil;
    uint32_t boundTgX = 1u;
    uint32_t boundTgY = 1u;
    uint32_t boundTgZ = 1u;
    std::vector<id<MTLResource>> pendingUseResources;
    std::vector<MTLRenderStages> pendingUseStages;
    std::atomic<uint64_t> lastPresentedTimeNs{0};
    std::atomic<uint32_t> compileCancelEpoch{0};

    // Telemetry counters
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
    std::atomic<uint32_t> shadersCompiled{0};
    std::atomic<uint32_t> pipelinesCompiled{0};
    std::atomic<uint32_t> pipelinesShared{0};
    std::atomic<uint32_t> binaryArchiveHits{0};
    std::atomic<uint32_t> binaryArchiveMisses{0};
    std::atomic<uint32_t> drawCalls{0};
    std::atomic<uint32_t> computeDispatches{0};
    std::atomic<uint32_t> presentsCount{0};
};

DeviceContext *FromHandle(rbx_metal_device_t handle);
void UpdatePeakAllocated(DeviceContext *ctx);
MTLPixelFormat ToMetalPixelFormat(uint32_t fmt);
bool IsAstcPixelFormat(uint32_t fmt);
bool IsDepthOrStencilPixelFormat(uint32_t fmt);
uint64_t EstimateTextureBytes(const rbx_metal_texture_desc_t &desc);
void ReleaseAllHeapsLocked(DeviceContext *ctx);

void EndActiveEncodersLocked(DeviceContext *ctx);
id<MTLCommandBuffer> EnsureCommandBufferLocked(DeviceContext *ctx);
id<MTLBlitCommandEncoder> EnsureBlitEncoderLocked(DeviceContext *ctx);
id<MTLComputeCommandEncoder> EnsureComputeEncoderLocked(DeviceContext *ctx);
rbx_metal_status_t CommitActiveCommandBufferLocked(DeviceContext *ctx, bool waitCompleted);
void TrackResidencyResourceLocked(DeviceContext *ctx, id<MTLResource> resource);
void UntrackResidencyResourceLocked(DeviceContext *ctx, id<MTLResource> resource);
id<MTLRenderPipelineState> GetOrCreateBlitPipelineLocked(DeviceContext *ctx, MTLPixelFormat colorFmt);

} // namespace rbx_metal

#endif // REWINDBOX_MELONX_METAL_INTERNAL_H
