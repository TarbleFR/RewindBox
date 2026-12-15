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
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace rbx_metal {

inline constexpr uint64_t kSmallSharedBufferMaxBytes    = 512ull * 1024ull;
inline constexpr uint64_t kSmallSharedBufferHeapBytes   = 2ull * 1024ull * 1024ull;
inline constexpr uint64_t kSmallPrivateTextureMaxBytes  = 256ull * 1024ull;
inline constexpr uint64_t kSmallPrivateTextureHeapBytes = 2ull * 1024ull * 1024ull;
inline constexpr uint64_t kAstcPrivateTextureMaxBytes   = 1024ull * 1024ull;
inline constexpr uint64_t kAstcPrivateTextureHeapBytes  = 4ull * 1024ull * 1024ull;
inline constexpr uint32_t kMaxOcclusionQuerySlots       = 8192u;
inline constexpr uint32_t kBufferSizeSlot               = 29u;
inline constexpr uint64_t kArgRingChunkBytes            = 4ull * 1024ull * 1024ull;
inline constexpr uint64_t kUploadRingChunkBytes         = 2ull * 1024ull * 1024ull;
inline constexpr uint32_t kMaxFramesInFlight            = 3u;
#if TARGET_OS_OSX
inline constexpr size_t   kMaxCompiledShaderCache       = 4096u;
#else
inline constexpr size_t   kMaxCompiledShaderCache       = 1024u;
#endif
inline constexpr size_t   kMaxArgRingPoolChunks         = 8u;
inline constexpr size_t   kMaxUploadRingPoolChunks      = 8u;
inline constexpr size_t   kMaxTboFallbackPoolBuffers    = 128u;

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
    uint64_t gpuAddress = 0;
    uint32_t storage = RBX_METAL_STORAGE_PRIVATE;
    uint32_t usage = RBX_METAL_BUF_DEFAULT;
    uint64_t heapId = 0; // 0 = dedicated allocation
    void *hostPtr = nullptr;
    uint32_t lastActiveCmdTag = 0u;
    uint64_t lastUsedCmdSeq = 0u;
    uint64_t writeGeneration = 1u;
    uint32_t textureAliasCount = 0u;
};

struct TextureRecord {
    id<MTLTexture> texture = nil;
    id<MTLTexture> sampledTexture = nil;
    id<MTLBuffer> backingBuffer = nil; // Owned fallback buffer for TextureBuffer alignment
    uint64_t fallbackBackingSize = 0u;
    uint64_t estimatedBytes = 0;
    uint64_t gpuResourceId = 0;
    uint64_t sampledGpuResourceId = 0;
    uint32_t effectiveStorage = RBX_METAL_STORAGE_PRIVATE;
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t pixelFormat = RBX_METAL_FMT_RGBA8_UNORM;
    uint64_t heapId = 0; // 0 = dedicated allocation / view
    uint64_t parentTexHandle = 0;
    bool residencyTracked = false;
    uint8_t isAlias = 0;
    uint32_t lastActiveCmdTag = 0u;
    uint64_t lastUsedCmdSeq = 0u;
    uint64_t sourceBufferHandle = 0u;
    uint64_t sourceBufferOffset = 0u;
    uint64_t sourceBufferSize = 0u;
    uint64_t sourceWriteGeneration = 0u;
    uint8_t isTextureBufferFallback = 0;
    uint8_t fallbackDirtyWrite = 0;
    uint8_t inBindlessArray = 0;
    id<MTLTexture> retypedViews[10]{};
    id<MTLTexture> sampledRetypedViews[10]{};
};

struct SamplerRecord {
    id<MTLSamplerState> sampler = nil;
    uint64_t resourceId = 0;
};

struct ArgSlotDefault {
    uint32_t argId = 0;
    uint8_t kind = 0;    // 0 = buffer, 1 = texture, 2 = sampler
    uint8_t texType = RBX_METAL_TEX_2D;
};

struct ArgDescriptorItem {
    uint32_t baseId = 0;
    uint32_t count = 1;
    uint8_t kind = 0;    // 0 = buffer (pointer), 1 = texture, 2 = sampler
    uint8_t texType = RBX_METAL_TEX_2D;
    uint8_t isWritable = 0;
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
    uint8_t hasDualSourceOutput = 0;
    uint64_t mslHash = 0;
    std::string entryName = "main0";
    std::vector<rbx_metal_shader_binding_t> bindings;
    uint32_t setArgBufSlot[8]{ UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX };
    uint32_t setBufferSizesArgId[4]{ UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX };
    uint8_t extraSetKind[4]{ 0u, 0u, 0u, 0u }; // 0=unused, 1=texture-only, 2=sampler-only, 3=combined(tex+samp), 4=image
    uint32_t extraSetSamplerOffset[4]{ 0u, 0u, 0u, 0u };
    id<MTLArgumentEncoder> setArgEncoders[4]{ nil, nil, nil, nil };
    uint64_t setArgEncodedLength[4]{ 0, 0, 0, 0 };
    uint64_t setArgAlignment[4]{ 256, 256, 256, 256 };
    std::vector<ArgSlotDefault> setDefaults[4];
    std::vector<ArgDescriptorItem> setArgDescs[4];
    std::vector<uint8_t> setSlotKind[4];    // 0xFF = invalid, 0=buffer, 1=texture, 2=sampler
    std::vector<uint8_t> setSlotTexType[4]; // RBX_METAL_TEX_*
};

struct CompiledShaderCacheEntry {
    id<MTLLibrary> library = nil;
    id<MTLFunction> function = nil;
    uint32_t stage = RBX_METAL_STAGE_VERTEX;
    uint32_t firstVbSlot = 16u;
    uint32_t tgSizeX = 1u;
    uint32_t tgSizeY = 1u;
    uint32_t tgSizeZ = 1u;
    uint8_t needsBufferSizes = 0;
    uint8_t preciseMath = 0;
    uint8_t hasDualSourceOutput = 0;
    uint64_t mslHash = 0;
    std::string entryName = "main0";
    std::vector<rbx_metal_shader_binding_t> bindings;
    uint32_t setArgBufSlot[8]{ UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX };
    uint32_t setBufferSizesArgId[4]{ UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX };
    uint8_t extraSetKind[4]{ 0u, 0u, 0u, 0u };
    uint32_t extraSetSamplerOffset[4]{ 0u, 0u, 0u, 0u };
    std::vector<ArgSlotDefault> setDefaults[4];
    std::vector<ArgDescriptorItem> setArgDescs[4];
    std::vector<uint8_t> setSlotKind[4];
    std::vector<uint8_t> setSlotTexType[4];
    uint64_t spirvHashHi = 0;
    uint64_t spirvHashLo = 0;
    uint64_t spirvSize = 0;
    uint32_t compileFlags = 0;
    uint64_t lastUseTick = 0;
};

struct ArchiveRecord {
    id<MTLBinaryArchive> archive = nil;
    std::vector<id<MTLBinaryArchive>> readArchives;
    id<MTLBinaryArchive> writeArchive = nil;
    std::string basePath;
    uint32_t nextShardIndex = 1u;
    bool hasWrittenPrimary = false;
    bool writeArchiveTargetsPrimary = true;
    uint32_t lastSerializedCount = 0u;
    std::shared_ptr<std::mutex> archiveMutex = std::make_shared<std::mutex>();
    std::shared_ptr<std::atomic<uint32_t>> archivedCount = std::make_shared<std::atomic<uint32_t>>(0);
    dispatch_queue_t writeQueue = nil;
};

struct SharedPsoEntry {
    id<MTLRenderPipelineState> pso = nil;
    uint32_t refCount = 0;
    MTLPixelFormat colorFormats[8]{};
    MTLPixelFormat depthFormat = MTLPixelFormatInvalid;
    MTLPixelFormat stencilFormat = MTLPixelFormatInvalid;
    uint32_t sampleCount = 1u;
    uint32_t requiredVertexBufMask = 0u;
    uint32_t requiredFragmentBufMask = 0u;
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
    MTLPixelFormat colorFormats[8]{};
    MTLPixelFormat depthFormat = MTLPixelFormatInvalid;
    MTLPixelFormat stencilFormat = MTLPixelFormatInvalid;
    uint32_t sampleCount = 1u;
    uint32_t requiredVertexBufMask = 0u;
    uint32_t requiredFragmentBufMask = 0u;
    uint32_t requiredComputeBufMask = 0u;
};

struct StridedCombinedBuffer {
    uint32_t stride = 0u;
    uint64_t version = 0u;
    id<MTLBuffer> buffer = nil;
};

struct ResourceArrayRecord {
    id<MTLBuffer> texArgBuffer = nil;
    id<MTLBuffer> sampArgBuffer = nil;
    id<MTLBuffer> combinedArgBuffer = nil;
    std::vector<StridedCombinedBuffer> combinedStridedBuffers;
    uint32_t count = 0;
    uint32_t maxPopulatedSlotEnd = 0;
    uint8_t isImage = 0;
    uint8_t isBuffer = 0;
    uint8_t hasTextures = 0;
    uint8_t hasSamplers = 0;
    uint64_t bufferBytes = 0;
    uint64_t dataVersion = 1u;
    uint64_t combinedVersion = 0u;
    std::vector<id<MTLResource>> slotResources;
    std::vector<id<MTLResource>> trackedResources;
    std::vector<uint64_t> textureResourceIds;
    std::vector<uint64_t> samplerResourceIds;
    std::vector<uint64_t> fallbackTextureHandles;
    bool trackedDirty = false;
};

struct ActiveStageArgs {
    uint64_t shaderHandle = 0;
    id<MTLBuffer> setBuf[4]{ nil, nil, nil, nil };
    uint64_t setOff[4]{ 0, 0, 0, 0 };
    uint32_t setSlot[4]{ UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX };
    uint32_t setBufSizesId[4]{ UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX };
    id<MTLArgumentEncoder> setEnc[4]{ nil, nil, nil, nil };
    bool setUsed[4]{ false, false, false, false };
    uint8_t discreteFallback = 0;
    std::vector<uint32_t> pendingBufferSizes;
    std::vector<id<MTLResource>> usedReadRes;
    std::vector<id<MTLResource>> usedWriteRes;
};

struct QueryRecord {
    uint32_t slot = 0;
    uint8_t usedInRenderPass = 0;
    std::vector<uint32_t> extraSlots;
    uint64_t signalAtEnd = 0;
    uint64_t submitSeq = 0;
    uint8_t ended = 0;
};

struct DeferredResidencyRemoval {
    id allocation = nil;
    uint64_t bytes = 0;
    uint64_t retireSeq = 0;
};

struct DeferredObjectRetirement {
    id object = nil;
    uint64_t retireSeq = 0;
};

struct DeferredVisibilitySlotRelease {
    uint32_t slot = 0;
    uint64_t retireSeq = 0;
};

struct PooledBackingBuffer {
    id<MTLBuffer> buffer = nil;
    uint64_t sizeBytes = 0;
    uint64_t retireSeq = 0;
};

struct AsyncDeviceState {
    std::atomic<uint64_t> lastCompletedSync{0};
    std::atomic<uint64_t> completedCmdSeq{0};
    std::atomic<uint64_t> waitingSyncTarget{0};
    std::atomic<uint64_t> lastPresentedTimeNs{0};
    std::atomic<uint32_t> inFlightHandlers{0};
    std::mutex handlersMutex;
    std::condition_variable handlersCv;
    std::atomic<uint64_t> selfDeviceId{0};
    std::atomic<uint32_t> gpuErrorCount{0};
    std::atomic<bool> backgrounded{false};
    std::atomic<bool> memoryWarningActive{false};
    std::atomic<bool> pendingMemoryTrim{false};
    std::mutex argRingPoolMutex;
    std::vector<id<MTLBuffer>> argRingFree;
    std::mutex uploadRingPoolMutex;
    std::vector<id<MTLBuffer>> uploadRingFree;
    dispatch_semaphore_t inFlightFramesSem = nil;
    std::atomic<bool> destroyed{false};
};

struct DeviceContext {
    std::mutex mutex;
    id<MTLDevice> device = nil;
    id<MTLCommandQueue> queue = nil;
    __weak CAMetalLayer *layer = nil;
    rbx_metal_caps_t caps{};
    std::shared_ptr<AsyncDeviceState> asyncState = std::make_shared<AsyncDeviceState>();

    // Synchronization & iOS 18 residency
    id<MTLSharedEvent> sharedEvent = nil;
    id residencySet = nil; // MTLResidencySet (iOS 18+ / macOS 15+)
    id layerResidencySet = nil; // Attached to CAMetalLayer when supported (iOS 18+ / macOS 15+)
    std::unordered_map<const void *, uint32_t> residencyRefcounts;
    std::deque<DeferredResidencyRemoval> deferredResidencyRemovals;
    std::deque<DeferredObjectRetirement> deferredObjectRetirements;
    std::deque<DeferredVisibilitySlotRelease> deferredVisibilitySlotReleases;
    std::deque<PooledBackingBuffer> tboFallbackPool;
    std::vector<uint64_t> dirtyFallbackTextures;
    uint64_t shaderCacheUseCounter = 0;
    bool residencyHasAdditions = false;
    uint64_t residencyPendingRemovedBytes = 0;
    uint32_t residencyPendingRemovedCount = 0;
    uint32_t residencyCommitsSinceRemoval = 0;
    std::atomic<uint64_t> lastSubmittedSync{0};
    std::atomic<uint64_t> lastCommittedCmdSeq{0};
    uint64_t pendingSignalSync = 0;
    id<MTLCommandBuffer> lastSubmittedCmd = nil;
    uint64_t lastSubmittedCmdSeq = 0;
    std::vector<id> notificationObservers;

    // Dummy / internal resources
    id<MTLTexture> dummyTexture = nil; // 2D
    id<MTLTexture> dummyTex1D = nil;
    id<MTLTexture> dummyTex1DArray = nil;
    id<MTLTexture> dummyTex2DArray = nil;
    id<MTLTexture> dummyTex3D = nil;
    id<MTLTexture> dummyTexCube = nil;
    id<MTLTexture> dummyTexCubeArray = nil;
    id<MTLTexture> dummyTex2DMs = nil;
    id<MTLTexture> dummyTex2DMsArray = nil;
    id<MTLTexture> dummyTexBuffer = nil;
    id<MTLSamplerState> dummySampler = nil;
    id<MTLBuffer> zeroBuffer = nil;
    id<MTLBuffer> visibilityBuffer = nil;
    std::vector<uint8_t> visibilitySlotInUse;
    uint64_t activeQueryHandle = 0;
    std::unordered_map<uint64_t, id<MTLDepthStencilState>> depthStencilCache;

    // Internal fullscreen blit/present/clear/compute pipelines
    id<MTLLibrary> internalLib = nil;
    id<MTLFunction> blitVertFn = nil;
    id<MTLFunction> blitFragFn = nil;
    id<MTLFunction> presentFragFn = nil;
    id<MTLFunction> blitMsFragFn = nil;
    id<MTLFunction> blitDepthFragFn = nil;
    id<MTLFunction> blitDepthMsFragFn = nil;
    id<MTLFunction> blitUintFragFn = nil;
    id<MTLFunction> blitSintFragFn = nil;
    id<MTLFunction> clearVertFn = nil;
    id<MTLFunction> clearFragFloatFn = nil;
    id<MTLFunction> clearFragUintFn = nil;
    id<MTLFunction> clearFragSintFn = nil;
    id<MTLFunction> clearDepthVertFn = nil;
    id<MTLFunction> convertIndicesCompFn = nil;
    id<MTLFunction> packD32S8ToD24S8CompFn = nil;
    id<MTLFunction> packD32S8ToD32S8CompFn = nil;
    id<MTLComputePipelineState> convertIndicesPso = nil;
    id<MTLComputePipelineState> packD32S8ToD24S8Pso = nil;
    id<MTLComputePipelineState> packD32S8ToD32S8Pso = nil;
    id<MTLSamplerState> nearestSampler = nil;
    id<MTLSamplerState> linearSampler = nil;
    std::unordered_map<uint64_t, id<MTLRenderPipelineState>> blitPipelines;
    std::unordered_map<uint32_t, id<MTLRenderPipelineState>> presentPipelines;
    std::unordered_map<uint64_t, id<MTLRenderPipelineState>> clearPipelines;
    std::unordered_map<uint64_t, id<MTLRenderPipelineState>> clearDepthPipelines;
    uint8_t lastLayerPassthroughColorspace = 2u; // 2 = uninitialized

    // Handle tables
    uint64_t nextHandle = 1;
    std::unordered_map<uint64_t, BufferRecord> buffers;
    std::unordered_map<uint64_t, TextureRecord> textures;
    std::unordered_map<uint64_t, SamplerRecord> samplers;
    std::unordered_map<uint64_t, ShaderRecord> shaders;
    std::unordered_map<uint64_t, std::vector<CompiledShaderCacheEntry>> compiledShaderCache;
    std::unordered_map<uint64_t, ArchiveRecord> archives;
    std::unordered_map<uint64_t, PipelineRecord> pipelines;
    std::unordered_map<uint64_t, SharedPsoEntry> sharedRenderPsos;
    std::unordered_map<uint64_t, ResourceArrayRecord> resourceArrays;
    std::unordered_map<uint64_t, QueryRecord> queries;
    std::unordered_map<uint64_t, HeapBucketEntry> heaps;

    // Active command recording state (owned by render thread)
    id<MTLCommandBuffer> activeCmd = nil;
    id<MTLCommandBuffer> pendingPreloadCmd = nil;
    id<MTLBlitCommandEncoder> pendingPreloadBlit = nil;
    id<MTLCommandBuffer> lastPreloadCmd = nil;
    uint32_t activeCmdTag = 1u;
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
    std::unordered_map<const void *, uint8_t> encoderUsedResMask;
    std::unordered_set<const void *> activeCmdTextures;
    std::vector<id<MTLResource>> scratchBatchRead;
    std::vector<id<MTLResource>> scratchBatchWrite;
    uint32_t activeRenderWidth = 0;
    uint32_t activeRenderHeight = 0;
    bool activeRenderPassHasVisibilityBuffer = false;
    MTLPixelFormat activeColorFormats[8]{};
    MTLPixelFormat activeDepthFormat = MTLPixelFormatInvalid;
    MTLPixelFormat activeStencilFormat = MTLPixelFormatInvalid;
    uint32_t activeSampleCount = 1u;
    uint32_t boundRenderReqVertMask = 0u;
    uint32_t boundRenderReqFragMask = 0u;
    uint32_t boundVertexBufMask = 0u;
    uint32_t boundFragmentBufMask = 0u;
    uint32_t boundComputeReqBufMask = 0u;
    uint32_t boundComputeBufMask = 0u;
    id<MTLBuffer> argRingActive = nil;
    uint64_t argRingOffset = 0;
    std::vector<id<MTLBuffer>> argRingInFlight;
    id<MTLBuffer> uploadRingActive = nil;
    uint64_t uploadRingOffset = 0;
    std::vector<id<MTLBuffer>> uploadRingInFlight;
    ActiveStageArgs activeStageArgs[3];
    std::chrono::steady_clock::time_point renderPassStartedAt{};
    std::atomic<uint32_t> stageTextureMismatchWarnCount{0};
    std::atomic<uint32_t> querySlotPoolExhaustedWarnCount{0};
    std::atomic<uint32_t> compileCancelEpoch{0};
    std::atomic<bool> urgentFlushRequested{false};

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
std::shared_ptr<DeviceContext> AcquireDevice(rbx_metal_device_t handle);
void UpdatePeakAllocated(DeviceContext *ctx);
MTLPixelFormat ToMetalPixelFormat(uint32_t fmt);
MTLTextureType ToMetalTextureType(uint32_t texType);
id<MTLTexture> GetDummyTextureForType(DeviceContext *ctx, uint32_t texType);
bool IsAstcPixelFormat(uint32_t fmt);
bool IsDepthOrStencilPixelFormat(uint32_t fmt);
bool IsCompressedPixelFormat(uint32_t fmt);
uint32_t PixelFormatBytesPerTexel(uint32_t fmt);
bool IsIntegerPixelFormat(uint32_t fmt);
bool Is32BitPerChannelFormat(uint32_t fmt);
bool GetPixelFormatBlockLayout(uint32_t fmt, uint32_t &blockW, uint32_t &blockH, uint32_t &blockBytes);
bool HasDepthAspect(uint32_t fmt);
bool HasStencilAspect(uint32_t fmt);
uint64_t EstimateTextureBytes(const rbx_metal_texture_desc_t &desc);
void ReleaseAllHeapsLocked(DeviceContext *ctx);

void EndActiveEncodersLocked(DeviceContext *ctx);
id<MTLCommandBuffer> EnsureCommandBufferLocked(DeviceContext *ctx);
void MarkTextureUsedInActiveCmdLocked(DeviceContext *ctx, id<MTLTexture> tex);
id<MTLBlitCommandEncoder> EnsureBlitEncoderLocked(DeviceContext *ctx);
id<MTLComputeCommandEncoder> EnsureComputeEncoderLocked(DeviceContext *ctx);
rbx_metal_status_t CommitActiveCommandBufferLocked(DeviceContext *ctx, bool waitCompleted);
void CommitPreloadCommandBufferLocked(
    DeviceContext *ctx,
    id<MTLCommandBuffer> preloadCmd,
    uint64_t *outSeq);
id<MTLBlitCommandEncoder> EnsurePreloadBlitEncoderLocked(DeviceContext *ctx);
void FlushPendingPreloadLocked(DeviceContext *ctx, bool attachFenceBeforeActive = false);
void FlushDirtyFallbackTextureBuffersLocked(DeviceContext *ctx);
rbx_metal_status_t WaitCommandBufferUnlocked(
    std::unique_lock<std::mutex> &lk,
    DeviceContext *ctx,
    id<MTLCommandBuffer> cmd,
    const char *origin);
id<MTLDepthStencilState> GetOrCreateDepthStencilStateLocked(
    DeviceContext *ctx,
    bool depthWrite,
    MTLCompareFunction cmp);
void TrackResidencyResourceLocked(DeviceContext *ctx, id allocation);
void UntrackResidencyResourceLocked(DeviceContext *ctx, id allocation, uint64_t bytes = 0);
void CommitResidencyIfNeededLocked(DeviceContext *ctx, bool forceCommit = false);
void AttachArgRingRecycleLocked(DeviceContext *ctx, id<MTLCommandBuffer> cmd);
bool AllocateArgSpaceLocked(
    DeviceContext *ctx,
    uint64_t sizeBytes,
    uint64_t alignBytes,
    id<MTLBuffer> *outBuf,
    uint64_t *outOffset);
void AttachUploadRingRecycleLocked(DeviceContext *ctx, id<MTLCommandBuffer> cmd);
bool AllocateUploadSpaceLocked(
    DeviceContext *ctx,
    uint64_t sizeBytes,
    uint64_t alignBytes,
    id<MTLBuffer> *outBuf,
    uint64_t *outOffset);
void NoteCommandBufferErrorLockedOrAsync(
    const std::shared_ptr<AsyncDeviceState> &state,
    id<MTLCommandBuffer> completed,
    const char *origin);
void AdvanceCompletedSeq(const std::shared_ptr<AsyncDeviceState> &state, uint64_t seq);
void AdvanceCompletedSync(const std::shared_ptr<AsyncDeviceState> &state, uint64_t syncVal);
void DeferObjectRetirementLocked(DeviceContext *ctx, id object);
void DrainDeferredRetirementsLocked(DeviceContext *ctx, bool forceAll = false);
void SyncTextureBufferIfStaleLocked(DeviceContext *ctx, TextureRecord &rec);
uint32_t ApplyDirectSsdStreamingToOpenGameFds(bool force = false);
id<MTLRenderPipelineState> GetOrCreatePresentPipelineLocked(DeviceContext *ctx, MTLPixelFormat colorFmt);
id<MTLRenderPipelineState> GetOrCreateBlitPipelineExLocked(
    DeviceContext *ctx,
    uint32_t kind, // 0=color, 1=colorMS, 2=depth, 3=depthMS, 4=uint, 5=sint
    MTLPixelFormat colorOrDepthFmt,
    MTLPixelFormat stencilFmt,
    uint32_t sampleCount);
id<MTLRenderPipelineState> GetOrCreateBlitPipelineLocked(DeviceContext *ctx, MTLPixelFormat colorFmt);

} // namespace rbx_metal

#endif // REWINDBOX_MELONX_METAL_INTERNAL_H
