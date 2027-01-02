// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

#ifndef REWINDBOX_MELONX_METAL_INTERNAL_H
#define REWINDBOX_MELONX_METAL_INTERNAL_H

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

#include "melonx_metal_rhi.h"

#include <TargetConditionals.h>
#if !TARGET_OS_SIMULATOR && __has_include(<Metal/MTL4CommandQueue.h>) && \
    ((defined(__IPHONE_26_0) && (__IPHONE_OS_VERSION_MAX_ALLOWED >= __IPHONE_26_0)) || \
     (defined(__MAC_26_0) && (__MAC_OS_X_VERSION_MAX_ALLOWED >= __MAC_26_0)))
#define RBX_HAS_METAL4_SDK 1
#else
#define RBX_HAS_METAL4_SDK 0
#endif
#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <iterator>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

namespace rbx_metal {

template <typename T>
class SlotMap {
public:
    struct Entry {
        uint64_t first = 0u;
        T second{};
    };

private:
    struct Slot {
        Entry entry{};
        uint32_t gen = 1u;
        bool occupied = false;
    };

    std::vector<Slot> slots_;
    std::vector<uint32_t> freeList_;
    size_t count_ = 0u;

public:
    template <bool IsConst>
    class IteratorImpl {
    public:
        using MapPtr = std::conditional_t<IsConst, const SlotMap *, SlotMap *>;
        using ValType = std::conditional_t<IsConst, const Entry, Entry>;
        using difference_type = std::ptrdiff_t;
        using value_type = Entry;
        using pointer = ValType *;
        using reference = ValType &;
        using iterator_category = std::forward_iterator_tag;

        IteratorImpl() = default;
        IteratorImpl(MapPtr owner, size_t idx) : owner_(owner), idx_(idx) {
            advanceToOccupied();
        }

        template <bool OtherConst, typename = std::enable_if_t<IsConst && !OtherConst>>
        IteratorImpl(const IteratorImpl<OtherConst> &other) : owner_(other.owner_), idx_(other.idx_) {}

        reference operator*() const { return owner_->slots_[idx_].entry; }
        pointer operator->() const { return &owner_->slots_[idx_].entry; }

        IteratorImpl &operator++() {
            if (owner_ && idx_ < owner_->slots_.size()) {
                ++idx_;
                advanceToOccupied();
            }
            return *this;
        }
        IteratorImpl operator++(int) {
            IteratorImpl tmp = *this;
            ++(*this);
            return tmp;
        }
        bool operator==(const IteratorImpl &o) const { return owner_ == o.owner_ && idx_ == o.idx_; }
        bool operator!=(const IteratorImpl &o) const { return !(*this == o); }

        size_t slotIndex() const { return idx_; }

    private:
        friend class SlotMap;
        MapPtr owner_ = nullptr;
        size_t idx_ = 0u;

        void advanceToOccupied() {
            if (!owner_) return;
            const size_t n = owner_->slots_.size();
            while (idx_ < n && !owner_->slots_[idx_].occupied) {
                ++idx_;
            }
        }
    };

    using iterator = IteratorImpl<false>;
    using const_iterator = IteratorImpl<true>;

    uint64_t insert(T &&val) {
        uint32_t pos = 0u;
        if (!freeList_.empty()) {
            pos = freeList_.back();
            freeList_.pop_back();
        } else {
            pos = static_cast<uint32_t>(slots_.size());
            slots_.emplace_back();
        }
        Slot &s = slots_[pos];
        if (s.gen == 0u) s.gen = 1u;
        uint64_t handle = (static_cast<uint64_t>(s.gen) << 32) | static_cast<uint64_t>(pos + 1u);
        s.entry.first = handle;
        s.entry.second = std::move(val);
        s.occupied = true;
        ++count_;
        return handle;
    }

    uint64_t insert(const T &val) {
        T copy(val);
        return insert(std::move(copy));
    }

    iterator find(uint64_t handle) {
        uint32_t idx1 = static_cast<uint32_t>(handle & 0xFFFFFFFFull);
        uint32_t gen = static_cast<uint32_t>(handle >> 32);
        if (idx1 == 0u || idx1 > slots_.size()) return end();
        Slot &s = slots_[idx1 - 1u];
        if (!s.occupied || s.gen != gen) return end();
        iterator it;
        it.owner_ = this;
        it.idx_ = idx1 - 1u;
        return it;
    }

    const_iterator find(uint64_t handle) const {
        uint32_t idx1 = static_cast<uint32_t>(handle & 0xFFFFFFFFull);
        uint32_t gen = static_cast<uint32_t>(handle >> 32);
        if (idx1 == 0u || idx1 > slots_.size()) return end();
        const Slot &s = slots_[idx1 - 1u];
        if (!s.occupied || s.gen != gen) return end();
        const_iterator it;
        it.owner_ = this;
        it.idx_ = idx1 - 1u;
        return it;
    }

    iterator erase(iterator it) {
        if (it.owner_ != this || it.idx_ >= slots_.size()) return end();
        Slot &s = slots_[it.idx_];
        if (s.occupied) {
            s.entry.second = T{};
            s.entry.first = 0u;
            s.occupied = false;
            s.gen++;
            if (s.gen == 0u) s.gen = 1u;
            freeList_.push_back(static_cast<uint32_t>(it.idx_));
            if (count_ > 0u) --count_;
        }
        return iterator(this, it.idx_ + 1u);
    }

    size_t erase(uint64_t handle) {
        iterator it = find(handle);
        if (it == end()) return 0u;
        erase(it);
        return 1u;
    }

    void clear() {
        slots_.clear();
        freeList_.clear();
        count_ = 0u;
    }

    size_t size() const { return count_; }
    bool empty() const { return count_ == 0u; }

    iterator begin() { return iterator(this, 0u); }
    iterator end() {
        iterator it;
        it.owner_ = this;
        it.idx_ = slots_.size();
        return it;
    }
    const_iterator begin() const { return const_iterator(this, 0u); }
    const_iterator end() const {
        const_iterator it;
        it.owner_ = this;
        it.idx_ = slots_.size();
        return it;
    }
};

inline constexpr uint64_t kSmallSharedBufferMaxBytes    = 256ull * 1024ull;
inline constexpr uint64_t kSmallSharedBufferHeapBytes   = 2ull * 1024ull * 1024ull;
inline constexpr uint64_t kSmallPrivateTextureMaxBytes  = 256ull * 1024ull;
inline constexpr uint64_t kSmallPrivateTextureHeapBytes = 2ull * 1024ull * 1024ull;
inline constexpr uint64_t kAstcPrivateTextureMaxBytes   = 512ull * 1024ull;
inline constexpr uint64_t kAstcPrivateTextureHeapBytes  = 4ull * 1024ull * 1024ull;
inline constexpr size_t   kRecentResidencyPromoteThreshold = 512u;
inline constexpr uint32_t kMaxOcclusionQuerySlots       = 16384u;
inline constexpr uint32_t kBufferSizeSlot               = 29u;
inline constexpr uint64_t kArgRingChunkBytes            = 4ull * 1024ull * 1024ull;
inline constexpr uint64_t kUploadRingChunkBytes         = 4ull * 1024ull * 1024ull;
inline constexpr uint64_t kUploadRingMaxSuballocBytes   = 4ull * 1024ull * 1024ull;
inline constexpr uint64_t kPrivateScratchRingChunkBytes = 4ull * 1024ull * 1024ull;
inline constexpr uint64_t kMaxReadbackStagingBytes      = 4ull * 1024ull * 1024ull;
inline constexpr uint64_t kInPassShadowMaxWriteBytes    = 256ull * 1024ull;
inline constexpr uint64_t kInPassShadowMaxTotalBytes    = 4ull * 1024ull * 1024ull;
inline constexpr size_t   kInPassShadowMaxPerBuffer     = 256u;
inline constexpr uint32_t kMaxFramesInFlight            = 2u;
#if TARGET_OS_OSX
inline constexpr size_t   kMaxCompiledShaderCache       = 4096u;
#else
inline constexpr size_t   kMaxCompiledShaderCache       = 128u;
#endif
inline constexpr size_t   kMaxArgRingPoolChunks            = 2u;
inline constexpr size_t   kMaxUploadRingPoolChunks         = 2u;
inline constexpr size_t   kMaxPrivateScratchRingPoolChunks = 2u;
inline constexpr size_t   kMaxTboFallbackPoolBuffers       = 32u;
inline constexpr uint64_t kMaxTboFallbackPoolBytes         = 32ull * 1024ull * 1024ull;
inline constexpr uint64_t kMaxTboFallbackSingleBufferBytes = 4ull * 1024ull * 1024ull;
inline constexpr int      kMetal4SlotCount                 = 16;
inline constexpr int      kMetal4MaxSlotCount              = 64;
inline constexpr uint32_t kM4StageVertex                   = 1u << 0;
inline constexpr uint32_t kM4StageFragment                 = 1u << 1;
inline constexpr uint32_t kM4StageDispatch                 = 1u << 2;
inline constexpr uint32_t kM4StageBlit                     = 1u << 3;
inline constexpr uint32_t kM4StageAll                      = kM4StageVertex | kM4StageFragment | kM4StageDispatch | kM4StageBlit;

struct Metal4CommandSlot {
    id allocator = nil;   // id<MTL4CommandAllocator>
    id cmdbuf = nil;      // id<MTL4CommandBuffer>
    id tsHeap = nil;      // id<MTL4CounterHeap> (3 timestamps: cb_start, pres_start, pres_end)
    std::shared_ptr<std::atomic<bool>> tsBusy;
    uint64_t retireTick = 0ull;
    bool inUse = false;
    bool tsStartStamped = false;
};

struct Metal4WorkerCompilerSlot {
    std::mutex libMutex;
    id libCompiler = nil;      // serializer-free id<MTL4Compiler> (MSL->MTLLibrary & warm lookupArchives hits)
    std::mutex captureMutex;
    id captureCompiler = nil;  // capturing id<MTL4Compiler> (created lazily on cold PSO compile)
    id serializer = nil;       // id<MTL4PipelineDataSetSerializer> (detached & reset on archive serialize)
    std::vector<uint64_t> capturedPsoHashes;
    uint64_t deviceInstanceId = 0ull;
    std::atomic<uint32_t> harvestedCount{0u};
};

struct ReadArchive4Entry {
    std::string path;
    id archive = nil;          // immutable id<MTL4Archive>
    uint64_t bytes = 0ull;
    uint32_t shardId = 0u;     // 0 = primary, 1..127 = .sN shard
};

struct StageDiskIndexEntry {
    uint64_t spirvHashHi = 0ull;
    uint64_t spirvHashLo = 0ull;
    uint32_t spirvSize = 0u;
    uint32_t compileFlags = 0u;
    uint64_t fileOffset = 0ull;
    uint32_t blobLength = 0u;
    uint32_t blobChecksum = 0u;
};

struct PendingStageDiskRecord {
    StageDiskIndexEntry meta{};
    std::vector<uint8_t> blob;
};

struct StageDiskIndexRecord {
    StageDiskIndexEntry disk{};
    uint32_t cachedFirstVbSlot = 0u;
    uint64_t cachedMslHash = 0ull;
    std::string cachedEntryName;
    bool metaCached = false;
};

struct ShaderFlightKey {
    uint64_t hi = 0ull;
    uint64_t lo = 0ull;
    uint32_t size = 0u;
    uint32_t flags = 0u;
    bool operator==(const ShaderFlightKey &o) const {
        return hi == o.hi && lo == o.lo && size == o.size && flags == o.flags;
    }
};

struct ShaderFlightKeyHash {
    size_t operator()(const ShaderFlightKey &k) const noexcept {
        uint64_t h = k.hi ^ (k.lo * 0x9e3779b97f4a7c15ull);
        h ^= (static_cast<uint64_t>(k.size) << 32) | k.flags;
        h ^= h >> 30;
        h *= 0xbf58476d1ce4e5b9ull;
        h ^= h >> 27;
        return static_cast<size_t>(h);
    }
};

struct InFlightCompileWait {
    std::mutex m;
    std::condition_variable cv;
    bool done = false;
};

struct StageDiskCache {
    std::mutex flushMutex;
    std::mutex mutex;
    int readFd = -1;
    std::string dataPath;
    std::string indexPath;
    uint64_t envHash = 0ull;
    uint64_t fileEndOffset = 0ull;
    std::unordered_map<uint64_t, std::vector<StageDiskIndexRecord>> index;
    std::unordered_set<uint64_t> indexedFlagSizeKeys;
    std::vector<PendingStageDiskRecord> pendingWrites;
    std::vector<PendingStageDiskRecord> flushingWrites;
    size_t pendingBytes = 0u;
    std::atomic<uint32_t> pendingCount{0u};
    std::atomic<bool> flushInFlight{false};
    bool dirtyIndex = false;

    ~StageDiskCache();
};

struct M4BlitRange {
    const void *resource = nullptr;
    uint64_t start = 0ull; // buffer: byte offset; texture: (absLevelStart << 32) | absSliceStart
    uint64_t end = 0ull;   // buffer: byte end (excl.); texture: (absLevelEnd << 32) | absSliceEnd
    bool isTexture = false;
    bool isFullResource = false;
};

struct PendingBcTexCopy {
    id<MTLBuffer> srcBuf = nil;
    uint64_t srcOff = 0ull;
    uint64_t srcBytes = 0ull;
    NSUInteger bpr = 0u;
    NSUInteger bpi = 0u;
    MTLSize size{};
    id<MTLTexture> dstTex = nil;
    NSUInteger dstSlice = 0u;
    NSUInteger dstLevel = 0u;
    MTLOrigin dstOrigin{};
    bool dstInBindless = true;
};

struct PendingPreloadTexSubres {
    const void *rootTexKey = nullptr;
    uint32_t absLevel = 0u;
    uint32_t absSlice = 0u;
    uint8_t kind = 0u; // 1 = blit, 2 = bc, 3 = ds
};

enum class HeapClass : uint8_t {
    SmallSharedBuffer = 0,
    SmallPrivateTexture = 1,
    AstcPrivateTexture = 2,
};

struct HeapBucketEntry {
    id<MTLHeap> heap = nil;
    uint64_t sizeBytes = 0;
    uint32_t activeAllocations = 0;
    uint64_t lastUsedCmdSeq = 0;
    uint64_t lastUsedM4Tick = 0;
    HeapClass heapClass = HeapClass::SmallSharedBuffer;
    bool isVolatile = false;
};

struct BufferActiveRange {
    uint64_t start = 0ull;
    uint64_t end = 0ull; // exclusive
    uint8_t hasWrite = 0u;
};

struct BufferInFlightRange {
    uint64_t start = 0ull;
    uint64_t end = 0ull; // exclusive
    uint64_t seq = 0ull;
    uint64_t m4Tick = 0ull;
    uint8_t hasWrite = 0u;
};

struct BufferPreloadRange {
    uint64_t start = 0ull;
    uint64_t end = 0ull; // exclusive
    uint64_t tag = 0ull;
};

struct BufferAliasRange {
    uint64_t texHandle = 0ull;
    uint64_t start = 0ull;
    uint64_t end = 0ull; // exclusive
};

struct BufferInPassShadow {
    uint64_t start = 0ull;
    uint64_t end = 0ull; // exclusive
    id<MTLBuffer> shadowBuf = nil;
    uint64_t shadowOff = 0ull;
    uint64_t shadowBufGpuAddr = 0ull;
    uint8_t *shadowHostPtr = nullptr; // byte 0 of this shadow slice (contents + shadowOff)
};

struct RenderPipelineVbLayoutInfo {
    uint32_t stride = 0u;
    uint32_t minElemBytes = 0u;
    uint32_t stepRate = 1u;
    uint8_t stepFunction = 0u; // 0=PerVertex, 1=PerInstance, 2=Constant
    uint8_t active = 0u;
};

struct InPassBoundVbRecord {
    uint64_t bufHandle = 0ull;
    uint64_t offset = 0ull;
    uint64_t span = 0ull; // 0 = unknown span
    uint8_t valid = 0u;
    uint8_t touchedFull = 0u;
    uint8_t boundShadow = 0u;
};

struct InPassBoundStageBufEntry {
    uint64_t bufHandle = 0ull;
    uint64_t offset = 0ull;
    uint64_t span = 0ull;
    uint32_t byteOffset = 0u;
    uint8_t isWritable = 0u;
    uint8_t boundShadow = 0u;
};

struct InPassBoundStageSetRecord {
    static constexpr uint8_t kMaxInPassBoundStageBufs = 32u;
    uint32_t argBufSlot = UINT32_MAX;
    uint64_t alignedBytes = 0ull;
    uint64_t alignBytes = 16ull;
    bool valid = false;
    bool directOk = false;
    const uint8_t *srcBytes = nullptr;
    InPassBoundStageBufEntry bufEntries[kMaxInPassBoundStageBufs]{};
    uint8_t bufEntryCount = 0u;
    bool bufEntriesOverflow = false;
};

enum class InPassShadowLookup : uint8_t {
    None = 0u,
    Covered = 1u,
    Partial = 2u,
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
    uint64_t activeCmdSeq = 0ull;
    uint64_t activeCmdWriteM4Tick = 0ull;
    uint64_t lastUsedCmdSeq = 0u;
    uint64_t prevUsedCmdSeq = 0u;
    uint64_t inFlightAllDirtySeq = 0ull;
    uint64_t inFlightAllWriteSeq = 0ull;
    uint64_t inFlightAllWriteM4Tick = 0ull;
    uint64_t lastPreloadTag = 0u;
    uint64_t preloadAllDirtyTag = 0ull;
    uint64_t writeGeneration = 1u;
    uint64_t lastGpuWriteM4Tick = 0ull;
    uint64_t lastGpuMutateSeq = 0ull;
    uint32_t lastGpuMutateTag = 0u;
    uint64_t lastPreloadMutateTag = 0ull;
    uint32_t lastActiveWriteTag = 0u;
    uint32_t textureAliasCount = 0u;
    uint32_t encUseEpoch = 0u;
    uint8_t encUseMask = 0u;
    uint8_t activeCmdAllDirty = 0u;
    uint8_t activeCmdHasWrite = 0u;
    uint64_t recentTouchStart[4]{0ull, 0ull, 0ull, 0ull};
    uint64_t recentTouchEnd[4]{0ull, 0ull, 0ull, 0ull};
    uint8_t recentTouchWrite[4]{0u, 0u, 0u, 0u};
    uint8_t recentTouchCount = 0u;
    uint8_t recentTouchCursor = 0u;
    std::vector<BufferActiveRange> activeCmdRanges;
    std::vector<BufferInFlightRange> inFlightRanges;
    std::vector<BufferPreloadRange> preloadRanges;
    std::vector<BufferAliasRange> textureAliasRanges;
    std::vector<uint64_t> nonAliasSourceBufTexHandles;
    std::vector<BufferInPassShadow> inPassShadows; // sorted, strictly disjoint: s[i].end <= s[i+1].start
};

struct TextureRecord {
    id<MTLTexture> texture = nil;
    id<MTLTexture> sampledTexture = nil;
    id<MTLTexture> storageWriteTexture = nil; // Pre-resolved linear parent for sRGB storage writes, else texture
    id<MTLBuffer> backingBuffer = nil; // Owned fallback buffer for TextureBuffer alignment
    const void *texKey = nullptr;
    const void *parentTexKey = nullptr;
    const void *rootKey = nullptr;
    uint64_t selfHandle = 0ull;
    uint64_t fallbackBackingSize = 0u;
    uint64_t estimatedBytes = 0;
    uint64_t gpuResourceId = 0;
    uint64_t sampledGpuResourceId = 0;
    uint64_t storageWriteGpuResourceId = 0;
    MTLTextureType textureType = MTLTextureType2D;
    MTLTextureUsage textureUsage = MTLTextureUsageUnknown;
    MTLTextureType sampledTextureType = MTLTextureType2D;
    MTLTextureUsage sampledTextureUsage = MTLTextureUsageUnknown;
    MTLTextureType storageWriteTexType = MTLTextureType2D;
    MTLTextureUsage storageWriteTexUsage = MTLTextureUsageUnknown;
    uint32_t effectiveStorage = RBX_METAL_STORAGE_PRIVATE;
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t absBaseLevel = 0u;
    uint32_t levelCount = 0u;
    uint32_t absBaseSlice = 0u;
    uint32_t sliceCount = 0u;
    uint32_t pixelFormat = RBX_METAL_FMT_RGBA8_UNORM;
    uint64_t heapId = 0; // 0 = dedicated allocation / view
    uint64_t parentTexHandle = 0;
    bool residencyTracked = false;
    uint8_t isAlias = 0;
    uint8_t ownsBufferAliasRef = 0u;
    uint32_t lastActiveCmdTag = 0u;
    uint32_t lastActiveWriteTag = 0u;
    uint64_t lastUsedCmdSeq = 0u;
    uint64_t lastWriteCmdSeq = 0ull;
    uint64_t lastPreloadTag = 0u;
    bool everBoundToGpu = false;
    bool everInBindlessImage = false;
    uint64_t sourceBufferHandle = 0u;
    uint64_t sourceBufferOffset = 0u;
    uint64_t sourceBufferSize = 0u;
    uint64_t sourceWriteGeneration = 0u;
    uint8_t isTextureBufferFallback = 0;
    uint8_t fallbackDirtyWrite = 0;
    uint8_t countedAsSourceBufTexture = 0;
    uint8_t markedStale = 0;
    uint8_t inBindlessArray = 0;
    uint32_t activeViewCount = 0u;
    uint32_t bindlessRefCount = 0u;
    uint32_t encUseEpoch = 0u;
    uint8_t encUseMask = 0u;
    id<MTLTexture> retypedViews[10]{};
    id<MTLTexture> sampledRetypedViews[10]{};
    uint64_t retypedViewGpuIds[10]{};
    uint64_t sampledRetypedViewGpuIds[10]{};
    MTLTextureUsage retypedViewUsages[10]{};
    MTLTextureUsage sampledRetypedViewUsages[10]{};
};

struct SamplerRecord {
    id<MTLSamplerState> sampler = nil;
    uint64_t resourceId = 0;
};

struct ArgSlotDefault {
    uint32_t argId = 0;
    uint8_t kind = 0;    // 0 = buffer, 1 = texture, 2 = sampler
    uint8_t texType = RBX_METAL_TEX_2D;
    uint8_t isWritable = 0;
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
    uint32_t usedSetsMask = 0u;
    bool readsTextures = true;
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
    std::vector<uint8_t> setSlotWritable[4]; // 0 = read-only at runtime, 1 = may write at runtime
    std::vector<uint8_t> setDefaultBytes[4];
    uint16_t setDefaultDummyBitmask[4]{};
    std::vector<uint32_t> setSlotByteOffset[4];
    bool setDirectArgWriteOk[4]{ false, false, false, false };
    uint64_t spirvHashHi = 0;
    uint64_t spirvHashLo = 0;
    uint32_t spirvSize = 0;
    uint32_t compileFlags = 0;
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
    uint32_t usedSetsMask = 0u;
    bool readsTextures = true;
    uint32_t setArgBufSlot[8]{ UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX };
    uint32_t setBufferSizesArgId[4]{ UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX };
    uint8_t extraSetKind[4]{ 0u, 0u, 0u, 0u };
    uint32_t extraSetSamplerOffset[4]{ 0u, 0u, 0u, 0u };
    id<MTLArgumentEncoder> setArgEncoders[4]{ nil, nil, nil, nil };
    uint64_t setArgEncodedLength[4]{ 0, 0, 0, 0 };
    uint64_t setArgAlignment[4]{ 256, 256, 256, 256 };
    std::vector<ArgSlotDefault> setDefaults[4];
    std::vector<ArgDescriptorItem> setArgDescs[4];
    std::vector<uint8_t> setSlotKind[4];
    std::vector<uint8_t> setSlotTexType[4];
    std::vector<uint8_t> setSlotWritable[4];
    std::vector<uint8_t> setDefaultBytes[4];
    uint16_t setDefaultDummyBitmask[4]{};
    std::vector<uint32_t> setSlotByteOffset[4];
    bool setDirectArgWriteOk[4]{ false, false, false, false };
    uint64_t spirvHashHi = 0;
    uint64_t spirvHashLo = 0;
    uint64_t spirvSize = 0;
    uint32_t compileFlags = 0;
    uint64_t lastUseTick = 0;
};

struct ArchiveRecord {
    id<MTLBinaryArchive> archive = nil;
    std::vector<id<MTLBinaryArchive>> readArchives;
    std::vector<ReadArchive4Entry> readArchives4; // immutable id<MTL4Archive> handles + paths loaded from disk / flushed shards
    std::unordered_map<uint64_t, uint32_t> archivedPsoShards; // Metal 4 archive key -> shardId (0=primary, 1..127=.sN, UINT32_MAX=legacy v1)
    id<MTLBinaryArchive> writeArchive = nil;
    std::string basePath;
    uint64_t envHash = 0ull;
    uint32_t nextShardIndex = 1u;
    bool hasWrittenPrimary = false;
    bool writeArchiveTargetsPrimary = true;
    bool useMetal4Archive = false;
    uint32_t lastSerializedCount = 0u;
    std::shared_ptr<std::mutex> archiveMutex = std::make_shared<std::mutex>();
    std::shared_ptr<std::atomic<uint32_t>> archivedCount = std::make_shared<std::atomic<uint32_t>>(0);
    std::shared_ptr<std::atomic<uint32_t>> pendingArchiveAdds = std::make_shared<std::atomic<uint32_t>>(0);
    std::shared_ptr<std::atomic<bool>> serializing = std::make_shared<std::atomic<bool>>(false);
    dispatch_queue_t writeQueue = nil;
};

struct SharedPsoEntry {
    id<MTLRenderPipelineState> pso = nil;
    uint32_t refCount = 0;
    MTLPixelFormat colorFormats[8]{};
    MTLPixelFormat depthFormat = MTLPixelFormatInvalid;
    MTLPixelFormat stencilFormat = MTLPixelFormatInvalid;
    uint32_t sampleCount = 1u;
    uint8_t depthStencilAgnostic = 0u;
    uint32_t requiredVertexBufMask = 0u;
    uint32_t requiredFragmentBufMask = 0u;
    RenderPipelineVbLayoutInfo vbLayouts[31]{};
};

struct SharedComputePsoEntry {
    id<MTLComputePipelineState> pso = nil;
    uint32_t requiredComputeBufMask = 0u;
    uint32_t refCount = 0u;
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
    uint8_t depthStencilAgnostic = 0u;
    uint32_t requiredVertexBufMask = 0u;
    uint32_t requiredFragmentBufMask = 0u;
    uint32_t requiredComputeBufMask = 0u;
    RenderPipelineVbLayoutInfo vbLayouts[31]{};
    bool vsReadsTextures = true;
};

struct StridedCombinedBuffer {
    uint32_t stride = 0u;
    uint64_t version = 0u;
    id<MTLBuffer> buffer = nil;
    uint64_t gpuAddr = 0ull;
    uint64_t heapId = 0ull;
};

struct ResourceArrayRecord {
    id<MTLBuffer> texArgBuffer = nil;
    uint64_t texArgBufferGpuAddr = 0ull;
    uint64_t texArgHeapId = 0ull;
    id<MTLBuffer> sampArgBuffer = nil;
    uint64_t sampArgBufferGpuAddr = 0ull;
    uint64_t sampArgHeapId = 0ull;
    id<MTLBuffer> combinedArgBuffer = nil;
    uint64_t combinedArgBufferGpuAddr = 0ull;
    uint64_t combinedArgHeapId = 0ull;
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
    std::vector<uint64_t> fallbackTextureHandles;
    std::vector<uint64_t> slotTextureHandles;
    std::vector<uint64_t> trackedTextureHandles;
    std::vector<uint64_t> trackedFallbackHandles;
    std::unordered_map<uint64_t, std::vector<uint32_t>> handleToSlots;
    std::unordered_map<uint64_t, uint32_t> fallbackHandleRefCount;
    bool fallbackListDirty = false;
    bool trackedDirty = false;
    bool trackedResourcesM3Pending = false;
    uint32_t encUseEpoch = 0u;
    uint64_t encUseDataVersion = 0ull;
    uint8_t encUseStageMask = 0u;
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

struct QueryExtraSlot {
    uint32_t slot = 0;
    uint64_t retireSeq = 0;
};

struct QueryRecord {
    uint32_t slot = 0;
    uint8_t usedInRenderPass = 0;
    std::vector<QueryExtraSlot> extraSlots;
    uint64_t retiredSamples = 0;
    uint64_t primarySlotRetireSeq = 0;
    uint64_t signalAtEnd = 0;
    uint64_t submitSeq = 0;
    uint64_t submitM4Tick = 0;
    uint64_t lastUsedCmdSeq = 0;
    uint64_t lastUsedM4Tick = 0;
    uint8_t usedInActiveCmd = 0;
    uint8_t noGpuWrites = 0;
    uint8_t ended = 0;
};

struct DeferredResidencyRemoval {
    id allocation = nil;
    uint64_t bytes = 0;
    uint64_t retireSeq = 0;
    uint64_t retireM4Tick = 0;
};

struct DeferredObjectRetirement {
    id object = nil;
    uint64_t retireSeq = 0;
    uint64_t retireM4Tick = 0;
};

struct DeferredVisibilitySlotRelease {
    uint32_t slot = 0;
    uint64_t retireSeq = 0;
    uint64_t retireM4Tick = 0;
};

struct PooledBackingBuffer {
    id<MTLBuffer> buffer = nil;
    uint64_t sizeBytes = 0;
    uint64_t retireSeq = 0;
    uint64_t retireM4Tick = 0;
    bool isVolatile = false;
};

struct RingRetiredChunk {
    id<MTLBuffer> buffer = nil;
    uint64_t retireSeq = 0;
    uint64_t preloadTag = 0;
    uint64_t retireM4Tick = 0;
    uint64_t sizeBytes = 0ull;
};

struct AsyncDeviceState {
    std::atomic<uint64_t> lastCompletedSync{0};
    std::atomic<uint64_t> completedCmdSeq{0};
    std::atomic<uint64_t> completedPreloadTag{0};
    std::atomic<uint64_t> m4CompletedTick{0};
    std::mutex m4TickMutex;
    std::condition_variable m4TickCv;
    std::atomic<uint32_t> m4TimeoutCount{0};
    std::atomic<bool> m4FallbackRequested{false};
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
    std::atomic<uint64_t> lastMemoryWarningTrimNs{0};
    std::atomic<uint32_t> activeCompiles{0};
    std::atomic<uint64_t> lastCompileEndNs{0};
    std::atomic<uint64_t> frameGpuAccumNs{0};
    std::atomic<double> lastFrameGpuMs{-1.0};
    std::atomic<double> lastPresentPassMs{-1.0};
    std::atomic<uint64_t> lastPresentConfigKey{0};
    std::atomic<uint64_t> lastGpuTimingUpdateNs{0};
    dispatch_semaphore_t inFlightFramesSem = nil;
    std::atomic<bool> destroyed{false};
};

struct BcTranscodeState {
    std::mutex mutex;
    std::atomic<bool> ready{false};
    std::atomic<bool> finished{false};
    bool attempted = false;
    id<MTLLibrary> lib = nil;
    id<MTLComputePipelineState> bc1 = nil;
    id<MTLComputePipelineState> bc2 = nil;
    id<MTLComputePipelineState> bc3 = nil;
    id<MTLComputePipelineState> bc4 = nil;
    id<MTLComputePipelineState> bc5 = nil;
    id<MTLComputePipelineState> bc6h = nil;
    id<MTLComputePipelineState> bc7 = nil;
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
    id residencySet = nil; // Persistent MTLResidencySet (iOS 18+ / macOS 15+)
    id recentResidencySet = nil; // Small staging tier for newly created allocations to avoid committing the full residencySet
    id transientResidencySet = nil; // Lightweight MTLResidencySet for one-shot staging/temp allocations
    id layerResidencySet = nil; // Attached to CAMetalLayer when supported (iOS 18+ / macOS 15+)
    std::unordered_map<const void *, uint32_t> residencyRefcounts;
    std::deque<DeferredResidencyRemoval> deferredResidencyRemovals;
    std::unordered_map<const void *, id> recentResidencyMembers;
    std::deque<DeferredResidencyRemoval> deferredRecentResidencyRemovals;
    std::unordered_map<const void *, uint32_t> transientResidencyRefcounts;
    std::deque<DeferredResidencyRemoval> deferredTransientResidencyRemovals;
    std::deque<DeferredObjectRetirement> deferredObjectRetirements;
    std::deque<DeferredVisibilitySlotRelease> deferredVisibilitySlotReleases;
    std::deque<PooledBackingBuffer> tboFallbackPool;
    uint64_t tboFallbackPoolBytes = 0ull;
    std::vector<uint64_t> dirtyFallbackTextures;
    std::vector<uint64_t> activeRenderWriteBuffers[2]; // [0]=VS, [1]=FS
    std::vector<uint64_t> activeRenderDirtyFallbacks[2]; // [0]=VS, [1]=FS (direct set=3)
    std::vector<std::pair<uint8_t, uint64_t>> activeRenderBindlessDirtyFallbacks[2]; // [0]=VS, [1]=FS (extra sets)
    std::vector<uint64_t> activeComputeWriteBuffers;
    std::vector<uint64_t> activeComputeDirtyFallbacks;
    std::vector<std::pair<uint8_t, uint64_t>> activeComputeBindlessDirtyFallbacks;
    uint64_t shaderCacheUseCounter = 0;
    bool residencyHasAdditions = false;
    uint64_t residencyPendingRemovedBytes = 0;
    uint32_t residencyPendingRemovedCount = 0;
    uint32_t residencyCommitsSinceRemoval = 0;
    bool recentResidencyHasAdditions = false;
    uint64_t recentResidencyPendingRemovedBytes = 0;
    uint32_t recentResidencyPendingRemovedCount = 0;
    uint32_t recentResidencyCommitsSinceRemoval = 0;
    bool transientResidencyHasAdditions = false;
    uint64_t transientResidencyPendingRemovedBytes = 0;
    uint32_t transientResidencyPendingRemovedCount = 0;
    uint32_t transientResidencyCommitsSinceRemoval = 0;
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
    id<MTLTexture> altDummyTexture = nil; // 2D (non-nil A/B Tier-2 probe)
    id<MTLTexture> altDummyTex1D = nil;
    id<MTLTexture> altDummyTex1DArray = nil;
    id<MTLTexture> altDummyTex2DArray = nil;
    id<MTLTexture> altDummyTex3D = nil;
    id<MTLTexture> altDummyTexCube = nil;
    id<MTLTexture> altDummyTexCubeArray = nil;
    id<MTLTexture> altDummyTex2DMs = nil;
    id<MTLTexture> altDummyTex2DMsArray = nil;
    id<MTLTexture> altDummyTexBuffer = nil;
    id<MTLSamplerState> dummySampler = nil;
    id<MTLBuffer> zeroBuffer = nil;
    uint64_t zeroBufferGpuAddr = 0ull;
    id<MTLBuffer> visibilityBuffer = nil;
    std::vector<uint8_t> visibilitySlotInUse;
    uint32_t visibilitySlotCursor = 0u;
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
    id<MTLFunction> clearFragFloatFns[8]{};
    id<MTLFunction> clearFragUintFns[8]{};
    id<MTLFunction> clearFragSintFns[8]{};
    id<MTLFunction> clearDepthVertFn = nil;
    id<MTLFunction> convertIndicesCompFn = nil;
    id<MTLFunction> packD32S8ToD24S8CompFn = nil;
    id<MTLFunction> packD32S8ToD32S8CompFn = nil;
    id<MTLComputePipelineState> convertIndicesPso = nil;
    id<MTLComputePipelineState> packD32S8ToD24S8Pso = nil;
    id<MTLComputePipelineState> packD32S8ToD32S8Pso = nil;
    std::shared_ptr<BcTranscodeState> bcTranscode = std::make_shared<BcTranscodeState>();
    id<MTLSamplerState> nearestSampler = nil;
    id<MTLSamplerState> linearSampler = nil;
    std::unordered_map<uint64_t, id<MTLRenderPipelineState>> blitPipelines;
    std::unordered_map<uint32_t, id<MTLRenderPipelineState>> presentPipelines;
    std::unordered_map<uint64_t, id<MTLRenderPipelineState>> clearPipelines;
    std::unordered_map<uint64_t, id<MTLRenderPipelineState>> clearDepthPipelines;
    std::unordered_map<uint64_t, id<MTLRenderPipelineState>> inPassClearColorPipelines;
    std::unordered_map<uint64_t, id<MTLRenderPipelineState>> inPassClearDepthPipelines;
    uint8_t lastLayerPassthroughColorspace = 2u; // 2 = uninitialized

    // Metal 4 runtime objects (iOS 26+ / macOS 26+, stored as id for iOS 18 deployment target)
    uint64_t deviceInstanceId = 0ull;
    uint64_t maxBufferLength = 0ull;
    bool supportsMetal4 = false;
    bool useMetal4Commands = false;
    bool hasMetal4Compiler = false;
    id metalFxCompiler4 = nil;        // lazy id<MTL4Compiler> dedicated to MetalFX Spatial Scaler only
    std::mutex m4CompilerRegistryMutex;
    std::array<std::shared_ptr<Metal4WorkerCompilerSlot>, 4> sharedM4CaptureSlots;
    std::vector<std::shared_ptr<Metal4WorkerCompilerSlot>> m4WorkerCompilers;
    id queue4 = nil;                  // id<MTL4CommandQueue>
    id timelineEvent4 = nil;          // id<MTLSharedEvent>
    dispatch_queue_t eventQueue4 = nil;
    id eventListener4 = nil;          // MTLSharedEventListener *
    id vsArgTable4 = nil;             // id<MTL4ArgumentTable>
    id fsArgTable4 = nil;             // id<MTL4ArgumentTable>
    id csArgTable4 = nil;             // id<MTL4ArgumentTable>
    id preloadCsArgTable4 = nil;      // dedicated id<MTL4ArgumentTable> for pendingPreloadEnc4
    id cachedRpDesc4 = nil;           // MTL4RenderPassDescriptor *
    id attachedLayerResidency4 = nil; // id<MTLResidencySet> from CAMetalLayer attached to queue4
    std::vector<Metal4CommandSlot> m4Slots;
    uint64_t m4TimestampFreq = 0ull;
    int m4SlotCursor = 0;
    bool m4FellBackToMetal3 = false;
    int activeM4Slot = -1;
    id activeCmd4 = nil;              // id<MTL4CommandBuffer>
    int preloadM4Slot = -1;
    id pendingPreloadCmd4 = nil;      // id<MTL4CommandBuffer>
    id pendingPreloadEnc4 = nil;      // id<MTL4ComputeCommandEncoder>
    id renderEnc4 = nil;              // id<MTL4RenderCommandEncoder>
    id computeEnc4 = nil;             // id<MTL4ComputeCommandEncoder> (unified compute + blit)
    uint32_t m4CommittedDirtyStages = 0u;
    uint32_t m4QueueDirtyStages = 0u;
    uint32_t m4QueueDirtyStagesForVertex = 0u;
    uint32_t m4DirtyBufferWriteStagesForVertex = 0u;
    bool boundVsReadsTextures = true;
    uint32_t m4ActiveDirtyStages = 0u;
    uint32_t m4PendingQueueAfterForBlit = 0u;
    uint32_t m4PendingQueueAfterForDispatch = 0u;
    uint32_t m4BlitWarCoveredStages = 0u;
    uint32_t m4ComputeBoundShaderSetsMask = 0xFFFu;
    uint64_t m4ComputeLastShaderHandle = 0ull;
    uint32_t m4ComputeEncDirtyStages = 0u;
    uint32_t m4ComputeEncExplicitBarrierAfter = 0u;
    bool m4ComputeEncHadDispatch = false;
    bool m4ComputeEncHadBlit = false;
    bool m4ComputeEncWroteNonTexture = false;
    bool m4RenderEncHadDraw = false;
    bool m4RenderEncWroteBuffer = false;
    bool m4RenderEncPendingVertexBarrier = false;
    bool m4RenderEncPendingQueueBarrier = false;
    bool m4PreloadQueueBarrierEmitted = false;
    uint32_t m4ActiveCoveredPreloadStages = 0u;
    bool m4ActiveCoveredPreloadDispatch = false;
    bool m4ActivePreloadBarrierSafe = true;
    std::vector<const void *> m4DirtyRenderTexKeys;
    bool m4DirtyRenderTexOverflow = false;
    std::vector<const void *> m4PendingPassTexKeys;
    bool m4PendingPassTexOverflow = false;
    uint64_t m4ActiveWaitTickBeforeCommit = 0ull;
    std::vector<M4BlitRange> m4ComputeBlitWrittenRanges;
    std::vector<M4BlitRange> m4ComputeBlitReadRanges;
    bool m4ComputeBlitOverflow = false;
    bool m4ComputeBlitWroteTexture = false;
    bool m4ComputeBlitWroteBindlessTex = false;
    bool m4ComputeBlitReadTexture = false;
    std::vector<M4BlitRange> m4PreloadBlitWrittenRanges;
    std::vector<M4BlitRange> m4PreloadBlitReadRanges;
    bool m4PreloadBlitOverflow = false;
    bool m4PreloadEncHadDispatch = false;
    bool m4PreloadHadDispatch = false;
    std::vector<M4BlitRange> m4PreloadDispatchWrittenRanges;
    std::vector<M4BlitRange> m4PreloadDispatchReadRanges;
    bool m4PreloadDispatchOverflow = false;
    std::vector<PendingBcTexCopy> m4PendingBcCopies;
    std::vector<PendingBcTexCopy> m4PendingPreloadBcCopies;
    std::vector<PendingPreloadTexSubres> m4PendingPreloadTexSubres;
    bool m4FlushingBcCopies = false;
    std::vector<M4BlitRange> m4ComputeDispatchWrittenRanges;
    std::vector<M4BlitRange> m4ComputeDispatchReadRanges;
    bool m4ComputeDispatchOpaque = false;
    bool m4ComputeDispatchReadsTex = false;
    bool m4ComputeDispatchWroteTexture = false;
    bool m4ComputeDispatchWroteBindlessTex = false;
    bool m4ComputeDispatchReadTexOpaque = false;
    bool m4ComputeDispatchWriteTexOpaque = false;
    std::array<std::vector<M4BlitRange>, 12> m4ComputeBoundSetReads;
    std::array<std::vector<M4BlitRange>, 12> m4ComputeBoundSetWrites;
    std::array<bool, 12> m4ComputeBoundSetOpaque{};
    std::array<bool, 12> m4ComputeBoundSetReadsTex{};
    std::array<bool, 12> m4ComputeBoundSetReadTexOpaque{};
    std::array<bool, 12> m4ComputeBoundSetWritesTex{};
    std::array<bool, 12> m4ComputeBoundSetWriteTexOpaque{};
    std::array<bool, 12> m4ComputeBoundSetWritesBindlessTex{};
    bool m4ComputeDiscreteOpaque = false;
    uint64_t m4ComputeBoundPsoHandle = 0ull;
    std::atomic<uint64_t> m4TimelineSeq{0};
    std::atomic<uint64_t> m4CompletedTick{0};
    uint64_t lastSubmittedM4Tick = 0ull;
    uint64_t lastPreloadM4Tick = 0ull;
    std::atomic<uint64_t> m4Commits{0};
    std::atomic<uint64_t> m4Barriers{0};
    // [temp-probe] Seg 88/91 attribution: break down barriers across 4 buckets + compI/renQ reasons.
    std::atomic<uint64_t> m4BarCompQ{0};
    std::atomic<uint64_t> m4BarCompIntra{0};
    std::atomic<uint64_t> m4BarRenQ{0};
    std::atomic<uint64_t> m4BarRenV{0};
    std::atomic<uint64_t> m4CiExp{0};
    std::atomic<uint64_t> m4CiOpq{0};
    std::atomic<uint64_t> m4CiRaw{0};
    std::atomic<uint64_t> m4CiWar{0};
    std::atomic<uint64_t> m4RqR{0};
    std::atomic<uint64_t> m4RqC{0};
    std::atomic<uint64_t> m4RqB{0};
    std::atomic<uint64_t> m4RqP{0};
    // [temp-probe] Seg 113 mid-pass render-pass split attribution: bw/vb/st/sy/ix/rp.
    std::atomic<uint64_t> m4SplitBufWrite{0};
    std::atomic<uint64_t> m4SplitVb{0};
    std::atomic<uint64_t> m4SplitStage{0};
    std::atomic<uint64_t> m4SplitSync{0};
    std::atomic<uint64_t> m4SplitIdx{0};
    std::atomic<uint64_t> m4ShadowPartialMiss{0};
    std::atomic<uint64_t> m4SlotWaits{0};
    std::atomic<uint64_t> m4SlotWaitUs{0};
    uint32_t featureFlags = 0u;

    // MetalFX Spatial Scaler & ProMotion presentation state
    bool supportsMetalFxSpatial = false;
    uint32_t presentUpscalerMode = 0u;
    float presentMetalFxFactor = 1.0f;
    uint32_t cachedDisplayHz = 60u;
    id metalFxScaler = nil;
    id<MTLTexture> metalFxOutTex = nil;
    uint32_t metalFxInW = 0u;
    uint32_t metalFxInH = 0u;
    uint32_t metalFxOutW = 0u;
    uint32_t metalFxOutH = 0u;
    MTLPixelFormat metalFxInFmt = MTLPixelFormatInvalid;
    MTLPixelFormat metalFxOutFmt = MTLPixelFormatInvalid;

    // Scratch shared buffer pool for one-time shader default template encoding (used outside ctx->mutex)
    std::mutex argTemplateScratchMutex;
    std::vector<id<MTLBuffer>> argTemplateScratchPool;

    // Handle tables (O(1) generation-checked SlotMap)
    SlotMap<BufferRecord> buffers;
    SlotMap<TextureRecord> textures;
    SlotMap<SamplerRecord> samplers;
    SlotMap<ShaderRecord> shaders;
    std::unordered_map<uint64_t, std::vector<uint64_t>> liveShaderIndex;
    std::unordered_map<uint64_t, std::vector<CompiledShaderCacheEntry>> compiledShaderCache;
    std::unordered_set<uint64_t> knownShaderFlagSizeKeys;
    std::shared_ptr<StageDiskCache> stageDiskCache;
    std::mutex inFlightShaderMutex;
    std::unordered_map<ShaderFlightKey, std::shared_ptr<InFlightCompileWait>, ShaderFlightKeyHash> inFlightShaders;
    std::mutex inFlightPsoMutex;
    std::unordered_map<uint64_t, std::shared_ptr<InFlightCompileWait>> inFlightPsos;
    SlotMap<ArchiveRecord> archives;
    SlotMap<PipelineRecord> pipelines;
    std::unordered_map<uint64_t, SharedPsoEntry> sharedRenderPsos;
    std::unordered_map<uint64_t, SharedComputePsoEntry> sharedComputePsos;
    SlotMap<ResourceArrayRecord> resourceArrays;
    SlotMap<QueryRecord> queries;
    uint32_t pendingEndedQueries = 0u;
    std::deque<std::pair<uint64_t, uint64_t>> m4PendingSeqTicks;
    SlotMap<HeapBucketEntry> heaps;

    // Active command recording state (owned by render thread)
    id<MTLCommandBuffer> activeCmd = nil;
    id<MTLCommandBuffer> pendingPreloadCmd = nil;
    id<MTLBlitCommandEncoder> pendingPreloadBlit = nil;
    id<MTLCommandBuffer> lastPreloadCmd = nil;
    uint64_t pendingPreloadTag = 1ull;
    uint64_t lastPreloadCmdTag = 0ull;
    uint64_t completedPreloadTag = 0ull;
    uint32_t activeCmdTag = 1u;
    uint32_t encoderUseEpoch = 1u;
    uint32_t dummyEncUseEpoch[12]{};
    uint8_t dummyEncUseMask[12]{};
    id<MTLRenderCommandEncoder> renderEnc = nil;
    id<MTLComputeCommandEncoder> computeEnc = nil;
    id<MTLBlitCommandEncoder> blitEnc = nil;
    uint64_t computeEncEpoch = 0ull;
    uint64_t lastComputeBatchEncEpoch = 0ull;
    id<MTLRenderPipelineState> boundRenderPso = nil;
    id<MTLComputePipelineState> boundComputePso = nil;
    uint32_t boundTgX = 1u;
    uint32_t boundTgY = 1u;
    uint32_t boundTgZ = 1u;
    std::vector<id<MTLResource>> pendingUseResources;
    std::vector<MTLRenderStages> pendingUseStages;
    std::unordered_map<const void *, uint8_t> encoderUsedResMask;
    std::unordered_set<const void *> activeCmdTextures;
    bool activeCmdHasBindlessTextures = false;
    std::vector<id<MTLResource>> scratchBatchRead;
    std::vector<id<MTLResource>> scratchBatchWrite;
    uint32_t activeRenderWidth = 0;
    uint32_t activeRenderHeight = 0;
    bool activeRenderPassHasVisibilityBuffer = false;
    MTLPixelFormat activeColorFormats[8]{};
    MTLPixelFormat activeDepthFormat = MTLPixelFormatInvalid;
    MTLPixelFormat activeStencilFormat = MTLPixelFormatInvalid;
    uint32_t activeSampleCount = 1u;
    uint64_t activeColorHandles[8]{};
    uint32_t activeColorSlices[8]{};
    uint32_t activeColorMips[8]{};
    uint32_t activeColorCount = 0u;
    uint64_t activeDepthHandle = 0u;
    uint32_t activeDepthSlice = 0u;
    uint32_t activeDepthMip = 0u;
    uint64_t activeStencilHandle = 0u;
    uint32_t activeStencilSlice = 0u;
    uint32_t activeStencilMip = 0u;
    id<MTLDepthStencilState> lastBoundDsState = nil;
    uint32_t lastFrontStencilRef = 0u;
    uint32_t lastBackStencilRef = 0u;
    MTLCullMode lastCullMode = MTLCullModeNone;
    MTLWinding lastFrontWinding = MTLWindingClockwise;
    MTLDepthClipMode lastDepthClipMode = MTLDepthClipModeClip;
    MTLTriangleFillMode lastFillMode = MTLTriangleFillModeFill;
    float lastBiasUnits = 0.0f;
    float lastBiasSlope = 0.0f;
    float lastBiasClamp = 0.0f;
    float lastBlendColor[4]{ 0.0f, 0.0f, 0.0f, 0.0f };
    MTLViewport lastViewports[16]{};
    uint32_t lastViewportCount = 0u;
    MTLScissorRect lastScissors[16]{};
    uint32_t lastScissorCount = 0u;
    bool encDsStateValid = false;
    bool encRasterStateValid = false;
    bool encBlendColorValid = false;
    bool encViewportsValid = false;
    bool encScissorsValid = false;
    bool directTier2ArgEncodingVerified = false;
    bool directTier2BufVerified = false;
    bool directTier2TexVerified = false;
    bool directTier2SampVerified = false;
    uint32_t m4BoundVsAddrMask = 0u;
    uint32_t m4BoundFsAddrMask = 0u;
    uint32_t m4BoundCsAddrMask = 0u;
    uint64_t m4BoundVsAddr[31]{};
    uint64_t m4BoundFsAddr[31]{};
    uint64_t m4BoundCsAddr[31]{};
    uint32_t boundRenderReqVertMask = 0u;
    uint32_t boundRenderReqFragMask = 0u;
    RenderPipelineVbLayoutInfo boundVbLayouts[31]{};
    uint32_t boundVertexBufMask = 0u;
    uint32_t boundFragmentBufMask = 0u;
    uint32_t boundComputeReqBufMask = 0u;
    uint32_t boundComputeBufMask = 0u;
    id<MTLBuffer> argRingActive = nil;
    uint64_t argRingActiveLen = 0;
    uint8_t *argRingActivePtr = nullptr;
    uint64_t argRingActiveGpuAddr = 0;
    uint64_t argRingOffset = 0;
    uint64_t argRingActiveLastSeq = 0;
    uint64_t argRingActiveLastM4Tick = 0;
    bool argRingActiveDirty = false;
    bool argRingFreeVolatile = false;
    std::deque<RingRetiredChunk> argRingRetired;
    std::vector<id<MTLBuffer>> argRingFree;
    uint32_t liveNonAliasSourceBufTextures = 0u;
    std::unordered_set<uint64_t> staleSourceBufTextures;
    id<MTLBuffer> uploadRingActive = nil;
    uint64_t uploadRingActiveLen = 0;
    uint8_t *uploadRingActivePtr = nullptr;
    uint64_t uploadRingActiveGpuAddr = 0;
    uint64_t uploadRingOffset = 0;
    uint64_t uploadRingActiveLastSeq = 0;
    uint64_t uploadRingActiveLastM4Tick = 0;
    uint64_t uploadRingActivePreloadTag = 0;
    bool uploadRingActiveDirty = false;
    bool uploadRingFreeVolatile = false;
    std::deque<RingRetiredChunk> uploadRingRetired;
    uint64_t uploadRingRetiredBytes = 0ull;
    std::vector<id<MTLBuffer>> uploadRingFree;
    id<MTLBuffer> privateScratchRingActive = nil;
    uint64_t privateScratchRingActiveLen = 0;
    uint64_t privateScratchRingOffset = 0;
    uint64_t privateScratchRingActiveLastSeq = 0;
    uint64_t privateScratchRingActiveLastM4Tick = 0;
    uint64_t privateScratchRingActivePreloadTag = 0;
    bool privateScratchRingActiveDirty = false;
    bool privateScratchRingFreeVolatile = false;
    std::deque<RingRetiredChunk> privateScratchRingRetired;
    uint64_t privateScratchRingRetiredBytes = 0ull;
    std::vector<id<MTLBuffer>> privateScratchRingFree;
    id<MTLBuffer> readbackStagingBuf = nil;
    uint64_t readbackStagingCap = 0ull;
    bool readbackStagingBusy = false;
    std::vector<uint64_t> inPassShadowBufHandles;
    uint64_t inPassShadowTotalBytes = 0ull;
    uint64_t inPassShadowGen = 0ull;
    uint64_t inPassSyncedShadowGen = 0ull;
    uint64_t inPassSyncedComputeShadowGen = 0ull;
    bool inPassShadowFlushing = false;
    bool inPassHasUntrackedStageBinds = false;
    bool inPassComputeHasUntrackedBinds = false;
    InPassBoundVbRecord inPassBoundVbs[31]{};
    InPassBoundStageSetRecord inPassBoundSets[2][2]{}; // [0=VS, 1=FS][0=UBO set, 1=SSBO set]
    InPassBoundStageSetRecord inPassBoundComputeSets[2]{}; // [0=UBO set, 1=SSBO set]
    ActiveStageArgs activeStageArgs[3];
    std::chrono::steady_clock::time_point renderPassStartedAt{};
    std::atomic<uint32_t> stageTextureMismatchWarnCount{0};
    std::atomic<uint32_t> batchTexMismatchWarnCount{0};
    std::atomic<uint32_t> querySlotPoolExhaustedWarnCount{0};
    std::atomic<uint32_t> compileCancelEpoch{0};
    std::atomic<bool> urgentFlushRequested{false};
    bool flushBeforeNextRenderPass = false;
    std::unordered_set<uint64_t> archiveMissedPsoHashes;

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
    std::atomic<uint32_t> stageCacheHits{0};
    std::atomic<uint32_t> stageCacheMisses{0};
    std::atomic<uint32_t> pipelinesCompiled{0};
    std::atomic<uint32_t> pipelinesShared{0};
    std::atomic<uint32_t> binaryArchiveHits{0};
    std::atomic<uint32_t> binaryArchiveMisses{0};
    std::atomic<uint32_t> renderArchiveHits{0};
    std::atomic<uint32_t> renderArchiveMisses{0};
    std::atomic<uint32_t> computeArchiveHits{0};
    std::atomic<uint32_t> computeArchiveMisses{0};
    std::atomic<uint32_t> m4PipelineCompileFallbacks{0};
    std::atomic<uint32_t> m4FastLookupConsecutiveSlow{0};
    std::atomic<bool> m4FastLookupDisabled{false};
    std::atomic<uint32_t> m4RenderCompileErrLogged{0};
    std::atomic<uint32_t> m4ComputeCompileErrLogged{0};
    uint32_t archiveShardsLoaded = 0u;
    uint32_t archiveKeysLoaded = 0u;
    std::atomic<uint32_t> drawCalls{0};
    std::atomic<uint32_t> droppedDrawCalls{0};
    std::atomic<uint32_t> computeDispatches{0};
    std::atomic<uint32_t> presentsCount{0};
};

DeviceContext *FromHandle(rbx_metal_device_t handle);
std::shared_ptr<DeviceContext> AcquireDevice(rbx_metal_device_t handle);
void UpdatePeakAllocated(DeviceContext *ctx);
MTLPixelFormat ToMetalPixelFormat(uint32_t fmt);
bool IsBcPixelFormat(uint32_t fmt);
bool IsEmulatedBcFormat(const DeviceContext *ctx, uint32_t fmt);
MTLPixelFormat ResolveBackingMetalPixelFormat(const DeviceContext *ctx, uint32_t fmt);
bool GetBackingPixelFormatBlockLayout(
    const DeviceContext *ctx,
    uint32_t fmt,
    uint32_t &blockW,
    uint32_t &blockH,
    uint32_t &blockBytes);
bool EnsureBcTranscodePipelines(const std::shared_ptr<BcTranscodeState> &state, id<MTLDevice> device);
bool EnsureBcTranscodePipelinesLocked(DeviceContext *ctx);
MTLTextureType ToMetalTextureType(uint32_t texType);
id<MTLTexture> GetDummyTextureForType(DeviceContext *ctx, uint32_t texType);
id<MTLTexture> GetAltDummyTextureForType(DeviceContext *ctx, uint32_t texType);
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
uint64_t EstimateTextureBytesForDevice(const DeviceContext *ctx, const rbx_metal_texture_desc_t &desc);
void ReleaseAllHeapsLocked(DeviceContext *ctx);
void ReclaimRetiredEmptyHeapsLocked(DeviceContext *ctx);
void ScrubDestroyedTextureFromResourceArraysLocked(
    DeviceContext *ctx,
    uint64_t textureHandle,
    uint64_t parentTexHandle = 0ull);

inline bool HasActiveCmdLocked(const DeviceContext *ctx) {
    return ctx && (ctx->activeCmd != nil || ctx->activeCmd4 != nil);
}
inline bool HasActiveRenderEncLocked(const DeviceContext *ctx) {
    return ctx && (ctx->renderEnc != nil || ctx->renderEnc4 != nil);
}
inline bool HasActiveComputeEncLocked(const DeviceContext *ctx) {
    return ctx && (ctx->computeEnc != nil || ctx->computeEnc4 != nil);
}
inline bool ShouldUsePreloadForActiveEncLocked(const DeviceContext *ctx) {
    return HasActiveRenderEncLocked(ctx) ||
           (ctx && !ctx->useMetal4Commands && HasActiveComputeEncLocked(ctx));
}
inline bool HasPendingPreloadLocked(const DeviceContext *ctx) {
    return ctx && (ctx->pendingPreloadCmd != nil || ctx->pendingPreloadCmd4 != nil);
}
inline bool HasAnyQueueLocked(const DeviceContext *ctx) {
    return ctx && (ctx->queue4 != nil || ctx->queue != nil);
}
inline uint64_t DeviceMaxBufferLengthLocked(const DeviceContext *ctx) {
    if (!ctx) return 0ull;
    return ctx->maxBufferLength != 0ull
        ? ctx->maxBufferLength
        : static_cast<uint64_t>([ctx->device maxBufferLength]);
}
inline void ClearActiveCmdTexturesLocked(DeviceContext *ctx) {
    if (!ctx) return;
    ctx->activeCmdTextures.clear();
    ctx->activeCmdHasBindlessTextures = false;
}

inline void StampQueriesOnCommitLocked(DeviceContext *ctx, uint64_t cmdSeq, uint64_t m4Tick) {
    if (!ctx) return;
    if (ctx->activeQueryHandle != 0u) {
        auto ait = ctx->queries.find(ctx->activeQueryHandle);
        if (ait != ctx->queries.end() && ait->second.usedInActiveCmd != 0u) {
            ait->second.lastUsedCmdSeq = cmdSeq;
            ait->second.lastUsedM4Tick = m4Tick;
            ait->second.usedInActiveCmd = 0u;
        }
    }
    if (ctx->pendingEndedQueries > 0u) {
        for (auto &[qid, qrec] : ctx->queries) {
            (void)qid;
            if (qrec.ended && qrec.submitSeq == 0ull && qrec.noGpuWrites == 0u) {
                qrec.submitSeq = cmdSeq;
                qrec.submitM4Tick = m4Tick;
                qrec.usedInActiveCmd = 0u;
            }
        }
        ctx->pendingEndedQueries = 0u;
    }
}

inline void MarkTextureRecordUsedInActiveCmdLocked(
    DeviceContext *ctx,
    const TextureRecord &rec,
    id<MTLTexture> boundTex) {
    if (!ctx) return;
    const void *bk = (__bridge const void *)boundTex;
    if (bk) {
        ctx->activeCmdTextures.insert(bk);
    }
    if (rec.texKey && rec.texKey != bk) {
        ctx->activeCmdTextures.insert(rec.texKey);
    }
    if (rec.parentTexKey) {
        ctx->activeCmdTextures.insert(rec.parentTexKey);
    }
}

inline bool DoesRangeOverlapNonAliasSourceBufTexLocked(
    const DeviceContext *ctx,
    const BufferRecord &rec,
    uint64_t offset,
    uint64_t size) {
    if (!ctx || rec.nonAliasSourceBufTexHandles.empty()) {
        return false;
    }
    if (size == 0ull) {
        return true;
    }
    uint64_t end = (offset > (UINT64_MAX - size)) ? UINT64_MAX : (offset + size);
    for (uint64_t th : rec.nonAliasSourceBufTexHandles) {
        auto tit = ctx->textures.find(th);
        if (tit == ctx->textures.end()) {
            continue;
        }
        uint64_t tStart = tit->second.sourceBufferOffset;
        uint64_t tSize = tit->second.sourceBufferSize;
        if (tSize == 0ull) {
            return true;
        }
        uint64_t tEnd = (tStart > (UINT64_MAX - tSize)) ? UINT64_MAX : (tStart + tSize);
        if (tStart < end && offset < tEnd) {
            return true;
        }
    }
    return false;
}

inline void BumpBufferWriteGenerationLocked(
    DeviceContext *ctx,
    BufferRecord &bufRec,
    uint64_t offset = 0ull,
    uint64_t size = 0ull,
    uint64_t skipTexHandle = 0ull) {
    bufRec.writeGeneration++;
    if (!ctx || bufRec.nonAliasSourceBufTexHandles.empty()) return;
    uint64_t end = (size == 0ull)
        ? UINT64_MAX
        : ((offset > (UINT64_MAX - size)) ? UINT64_MAX : (offset + size));
    for (uint64_t th : bufRec.nonAliasSourceBufTexHandles) {
        if (th == skipTexHandle) continue;
        auto tit = ctx->textures.find(th);
        if (tit == ctx->textures.end()) continue;
        uint64_t tStart = tit->second.sourceBufferOffset;
        uint64_t tSize = tit->second.sourceBufferSize;
        bool overlaps = (size == 0ull || tSize == 0ull);
        if (!overlaps) {
            uint64_t tEnd = (tStart > (UINT64_MAX - tSize)) ? UINT64_MAX : (tStart + tSize);
            overlaps = (tStart < end && offset < tEnd);
        }
        if (overlaps) {
            if (tit->second.markedStale == 0u) {
                tit->second.markedStale = 1u;
                ctx->staleSourceBufTextures.insert(th);
            }
        } else if (tit->second.markedStale == 0u &&
                   tit->second.sourceWriteGeneration + 1ull == bufRec.writeGeneration) {
            tit->second.sourceWriteGeneration = bufRec.writeGeneration;
        }
    }
}

uint64_t Metal4CompletedTickLocked(const DeviceContext *ctx);

inline void TouchBufferInActiveCmdLocked(
    const DeviceContext *ctx,
    BufferRecord &rec,
    uint64_t nextSeq,
    uint64_t offset,
    uint64_t size,
    bool isWrite,
    bool forceAllDirty = false) {
    if (!ctx) return;
    if (rec.lastActiveCmdTag != ctx->activeCmdTag) {
        rec.prevUsedCmdSeq = rec.lastUsedCmdSeq;
        uint64_t completedSeq = ctx->asyncState
            ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
            : 0ull;
        uint64_t completedM4Tick = ctx->useMetal4Commands ? Metal4CompletedTickLocked(ctx) : 0ull;
        if (rec.inFlightAllDirtySeq <= completedSeq) {
            rec.inFlightAllDirtySeq = 0ull;
        }
        if (rec.inFlightAllWriteSeq <= completedSeq) {
            rec.inFlightAllWriteSeq = 0ull;
        }
        if (rec.inFlightAllWriteM4Tick <= completedM4Tick) {
            rec.inFlightAllWriteM4Tick = 0ull;
        }
        for (size_t i = 0u; i < rec.inFlightRanges.size(); ) {
            const auto &fr = rec.inFlightRanges[i];
            bool writeStillInFlight = (fr.hasWrite != 0u) && ctx->useMetal4Commands && (fr.m4Tick > completedM4Tick);
            if (fr.seq <= completedSeq && !writeStillInFlight) {
                rec.inFlightRanges[i] = rec.inFlightRanges.back();
                rec.inFlightRanges.pop_back();
            } else {
                ++i;
            }
        }
        bool prevWriteTickInFlight = (rec.activeCmdHasWrite != 0u) && ctx->useMetal4Commands &&
                                     (rec.activeCmdWriteM4Tick > completedM4Tick);
        if (rec.activeCmdSeq > completedSeq || prevWriteTickInFlight) {
            if (rec.activeCmdAllDirty != 0u) {
                if (rec.activeCmdSeq > completedSeq) {
                    rec.inFlightAllDirtySeq = std::max(rec.inFlightAllDirtySeq, rec.activeCmdSeq);
                }
                if (rec.activeCmdHasWrite != 0u) {
                    if (rec.activeCmdSeq > completedSeq) {
                        rec.inFlightAllWriteSeq = std::max(rec.inFlightAllWriteSeq, rec.activeCmdSeq);
                    }
                    if (ctx->useMetal4Commands && rec.activeCmdWriteM4Tick > completedM4Tick) {
                        rec.inFlightAllWriteM4Tick = std::max(rec.inFlightAllWriteM4Tick, rec.activeCmdWriteM4Tick);
                    }
                }
            } else if (!rec.activeCmdRanges.empty()) {
                if (rec.inFlightRanges.size() + rec.activeCmdRanges.size() > 128u) {
                    uint64_t maxSeq = rec.activeCmdSeq;
                    uint64_t maxWriteSeq = (rec.activeCmdHasWrite != 0u) ? rec.activeCmdSeq : 0ull;
                    uint64_t maxWriteM4Tick = (rec.activeCmdHasWrite != 0u && ctx->useMetal4Commands)
                        ? rec.activeCmdWriteM4Tick
                        : 0ull;
                    for (const auto &fr : rec.inFlightRanges) {
                        if (fr.seq > maxSeq) maxSeq = fr.seq;
                        if (fr.hasWrite != 0u) {
                            if (fr.seq > maxWriteSeq) maxWriteSeq = fr.seq;
                            if (ctx->useMetal4Commands && fr.m4Tick > maxWriteM4Tick) maxWriteM4Tick = fr.m4Tick;
                        }
                    }
                    if (maxSeq > completedSeq) {
                        rec.inFlightAllDirtySeq = std::max(rec.inFlightAllDirtySeq, maxSeq);
                    }
                    if (maxWriteSeq > completedSeq) {
                        rec.inFlightAllWriteSeq = std::max(rec.inFlightAllWriteSeq, maxWriteSeq);
                    }
                    if (maxWriteM4Tick > completedM4Tick) {
                        rec.inFlightAllWriteM4Tick = std::max(rec.inFlightAllWriteM4Tick, maxWriteM4Tick);
                    }
                    rec.inFlightRanges.clear();
                } else {
                    for (const auto &ar : rec.activeCmdRanges) {
                        uint64_t arM4Tick = (ar.hasWrite != 0u && ctx->useMetal4Commands)
                            ? rec.activeCmdWriteM4Tick
                            : 0ull;
                        if (rec.activeCmdSeq <= completedSeq && arM4Tick <= completedM4Tick) {
                            continue;
                        }
                        bool merged = false;
                        for (auto &fr : rec.inFlightRanges) {
                            if (fr.hasWrite != ar.hasWrite) continue;
                            if (fr.start == ar.start && fr.end == ar.end) {
                                fr.seq = std::max(fr.seq, rec.activeCmdSeq);
                                fr.m4Tick = std::max(fr.m4Tick, arM4Tick);
                                merged = true;
                                break;
                            }
                            if (fr.seq == rec.activeCmdSeq && fr.m4Tick == arM4Tick &&
                                fr.start <= ar.end && ar.start <= fr.end) {
                                fr.start = std::min(fr.start, ar.start);
                                fr.end = std::max(fr.end, ar.end);
                                merged = true;
                                break;
                            }
                        }
                        if (!merged) {
                            rec.inFlightRanges.push_back(
                                BufferInFlightRange{ar.start, ar.end, rec.activeCmdSeq, arM4Tick, ar.hasWrite});
                        }
                    }
                }
            }
        }
        rec.lastActiveCmdTag = ctx->activeCmdTag;
        rec.activeCmdSeq = nextSeq;
        rec.activeCmdWriteM4Tick = 0ull;
        rec.activeCmdAllDirty = 0u;
        rec.activeCmdHasWrite = 0u;
        rec.recentTouchCount = 0u;
        rec.recentTouchCursor = 0u;
        rec.activeCmdRanges.clear();
    } else if (nextSeq > rec.activeCmdSeq) {
        rec.activeCmdSeq = nextSeq;
    }
    if (nextSeq > rec.lastUsedCmdSeq) {
        rec.lastUsedCmdSeq = nextSeq;
    }
    if (isWrite) {
        rec.activeCmdHasWrite = 1u;
        rec.lastActiveWriteTag = ctx->activeCmdTag;
        rec.lastGpuMutateSeq = std::max(rec.lastGpuMutateSeq, nextSeq);
        rec.lastGpuMutateTag = ctx->activeCmdTag;
        if (ctx->useMetal4Commands) {
            uint64_t tickAdvance = (ctx->pendingPreloadCmd4 != nil) ? 2ull : 1ull;
            uint64_t writeTick = ctx->m4TimelineSeq.load(std::memory_order_acquire) + tickAdvance;
            rec.lastGpuWriteM4Tick = std::max(rec.lastGpuWriteM4Tick, writeTick);
            rec.activeCmdWriteM4Tick = std::max(rec.activeCmdWriteM4Tick, writeTick);
        }
    }
    if (forceAllDirty || size == 0ull || rec.activeCmdAllDirty != 0u) {
        rec.activeCmdAllDirty = 1u;
        rec.activeCmdRanges.clear();
        return;
    }
    uint64_t start = std::min(offset, rec.sizeBytes);
    uint64_t maxSpan = rec.sizeBytes - start;
    uint64_t clampedSize = std::min(size, maxSpan);
    if (clampedSize == 0ull) return;
    uint64_t end = start + clampedSize;
    uint8_t w = isWrite ? 1u : 0u;

    for (uint8_t k = 0u; k < rec.recentTouchCount; ++k) {
        if (start >= rec.recentTouchStart[k] &&
            end <= rec.recentTouchEnd[k] &&
            (!isWrite || rec.recentTouchWrite[k] != 0u)) {
            return;
        }
    }

    auto rememberRange = [&](uint64_t rs, uint64_t re, uint8_t rw) {
        for (uint8_t k = 0u; k < rec.recentTouchCount; ++k) {
            if (rs >= rec.recentTouchStart[k] && re <= rec.recentTouchEnd[k] &&
                (rw == 0u || rec.recentTouchWrite[k] != 0u)) {
                return;
            }
            if (rec.recentTouchStart[k] >= rs && rec.recentTouchEnd[k] <= re &&
                (rw != 0u || rec.recentTouchWrite[k] == 0u)) {
                rec.recentTouchStart[k] = rs;
                rec.recentTouchEnd[k] = re;
                rec.recentTouchWrite[k] = rw;
                return;
            }
        }
        uint8_t slot;
        if (rec.recentTouchCount < 4u) {
            slot = rec.recentTouchCount++;
            rec.recentTouchCursor = rec.recentTouchCount & 3u;
        } else {
            slot = rec.recentTouchCursor;
            rec.recentTouchCursor = (rec.recentTouchCursor + 1u) & 3u;
        }
        rec.recentTouchStart[slot] = rs;
        rec.recentTouchEnd[slot] = re;
        rec.recentTouchWrite[slot] = rw;
    };

    // Maintain sorted, strictly disjoint intervals (r[k].start < r[k].end <= r[k+1].start)
    // so conflict/write queries are O(log N) and merged Ryujinx BufferCache buffers do not
    // degrade into false-positive activeCmdAllDirty render-pass splits.
    auto &ranges = rec.activeCmdRanges;
    if (ranges.empty()) {
        ranges.push_back(BufferActiveRange{start, end, w});
        rec.recentTouchStart[0] = start;
        rec.recentTouchEnd[0] = end;
        rec.recentTouchWrite[0] = w;
        rec.recentTouchCount = 1u;
        rec.recentTouchCursor = 1u;
        return;
    }
    auto it = std::lower_bound(
        ranges.begin(), ranges.end(), start,
        [](const BufferActiveRange &r, uint64_t s) { return r.end < s; });
    if (it != ranges.end() && it->end == start && it->hasWrite != w) {
        ++it;
    }
    if (it != ranges.end() &&
        it->start <= start &&
        it->end >= end &&
        (!isWrite || it->hasWrite != 0u)) {
        rememberRange(it->start, it->end, it->hasWrite);
        return;
    }
    uint64_t mStart = start;
    uint64_t mEnd = end;
    uint8_t mWrite = w;
    auto eraseEnd = it;
    while (eraseEnd != ranges.end()) {
        if (eraseEnd->start < mEnd || (eraseEnd->start == mEnd && eraseEnd->hasWrite == mWrite)) {
            mStart = std::min(mStart, eraseEnd->start);
            mEnd = std::max(mEnd, eraseEnd->end);
            mWrite |= eraseEnd->hasWrite;
            ++eraseEnd;
        } else {
            break;
        }
    }
    if (it != ranges.begin()) {
        auto prev = std::prev(it);
        if (prev->end == mStart && prev->hasWrite == mWrite) {
            mStart = prev->start;
            it = prev;
        }
    }
    if (it != eraseEnd) {
        *it = BufferActiveRange{mStart, mEnd, mWrite};
        if (std::next(it) != eraseEnd) {
            ranges.erase(std::next(it), eraseEnd);
        }
        rememberRange(mStart, mEnd, mWrite);
        return;
    }
    if (ranges.size() >= 512u) {
        rec.activeCmdAllDirty = 1u;
        ranges.clear();
        return;
    }
    ranges.insert(it, BufferActiveRange{mStart, mEnd, mWrite});
    rememberRange(mStart, mEnd, mWrite);
}

inline uint64_t GetBufferInFlightCmdSeqLocked(const DeviceContext *ctx, const BufferRecord &rec) {
    if (ctx && HasActiveCmdLocked(ctx) && rec.lastActiveCmdTag == ctx->activeCmdTag) {
        return rec.prevUsedCmdSeq;
    }
    return rec.lastUsedCmdSeq;
}

bool IsResourcePreloadActiveLocked(const DeviceContext *ctx, uint64_t lastPreloadTag);

inline uint64_t GetBufferRangeInFlightCmdSeqLocked(
    const DeviceContext *ctx,
    const BufferRecord &rec,
    uint64_t offset,
    uint64_t size,
    uint64_t completedSeq) {
    uint64_t maxSeq = (rec.inFlightAllDirtySeq > completedSeq) ? rec.inFlightAllDirtySeq : 0ull;
    uint64_t end = (size == 0ull || offset > (UINT64_MAX - size)) ? UINT64_MAX : (offset + size);
    for (const auto &r : rec.inFlightRanges) {
        if (r.seq > completedSeq && (size == 0ull || (r.start < end && offset < r.end))) {
            maxSeq = std::max(maxSeq, r.seq);
        }
    }
    bool activeHasRec = ctx && HasActiveCmdLocked(ctx) && rec.lastActiveCmdTag == ctx->activeCmdTag;
    if (!activeHasRec && rec.activeCmdSeq > completedSeq) {
        if (rec.activeCmdAllDirty != 0u || size == 0ull) {
            maxSeq = std::max(maxSeq, rec.activeCmdSeq);
        } else {
            auto it = std::lower_bound(
                rec.activeCmdRanges.begin(), rec.activeCmdRanges.end(), offset,
                [](const BufferActiveRange &r, uint64_t off) { return r.end <= off; });
            if (it != rec.activeCmdRanges.end() && it->start < end) {
                maxSeq = std::max(maxSeq, rec.activeCmdSeq);
            }
        }
    }
    return maxSeq;
}

inline void RecordBufferPreloadRangeLocked(
    const DeviceContext *ctx,
    BufferRecord &rec,
    uint64_t offset,
    uint64_t size,
    uint64_t preloadTag) {
    rec.lastPreloadTag = preloadTag;
    if (preloadTag > rec.lastPreloadMutateTag) {
        rec.lastPreloadMutateTag = preloadTag;
    }
    if (preloadTag == 0ull) return;
    for (size_t i = 0u; i < rec.preloadRanges.size(); ) {
        if (!IsResourcePreloadActiveLocked(ctx, rec.preloadRanges[i].tag)) {
            rec.preloadRanges[i] = rec.preloadRanges.back();
            rec.preloadRanges.pop_back();
        } else {
            ++i;
        }
    }
    if (rec.preloadAllDirtyTag != 0ull && !IsResourcePreloadActiveLocked(ctx, rec.preloadAllDirtyTag)) {
        rec.preloadAllDirtyTag = 0ull;
    }
    if (size == 0ull || rec.preloadRanges.size() >= 64u) {
        uint64_t maxTag = std::max(rec.preloadAllDirtyTag, preloadTag);
        for (const auto &r : rec.preloadRanges) {
            maxTag = std::max(maxTag, r.tag);
        }
        rec.preloadAllDirtyTag = maxTag;
        rec.preloadRanges.clear();
        return;
    }
    uint64_t start = std::min(offset, rec.sizeBytes);
    uint64_t clamped = std::min(size, rec.sizeBytes - start);
    if (clamped == 0ull) return;
    uint64_t end = start + clamped;
    for (auto &r : rec.preloadRanges) {
        if (r.tag == preloadTag && r.start <= end && start <= r.end) {
            r.start = std::min(r.start, start);
            r.end = std::max(r.end, end);
            return;
        }
    }
    rec.preloadRanges.push_back(BufferPreloadRange{start, end, preloadTag});
}

inline bool IsBufferRangePreloadActiveLocked(
    const DeviceContext *ctx,
    const BufferRecord &rec,
    uint64_t offset,
    uint64_t size) {
    if (rec.preloadAllDirtyTag != 0ull && IsResourcePreloadActiveLocked(ctx, rec.preloadAllDirtyTag)) {
        return true;
    }
    uint64_t end = (size == 0ull || offset > (UINT64_MAX - size)) ? UINT64_MAX : (offset + size);
    for (const auto &r : rec.preloadRanges) {
        if ((size == 0ull || (r.start < end && offset < r.end)) &&
            IsResourcePreloadActiveLocked(ctx, r.tag)) {
            return true;
        }
    }
    return false;
}

inline bool DoesBufferRangeConflictActiveCmdLocked(
    const DeviceContext *ctx,
    const BufferRecord &rec,
    uint64_t offset,
    uint64_t size) {
    if (!ctx || !HasActiveCmdLocked(ctx) || rec.lastActiveCmdTag != ctx->activeCmdTag) {
        return false;
    }
    if (rec.activeCmdAllDirty != 0u || size == 0ull) {
        return true;
    }
    uint64_t end = (offset > (UINT64_MAX - size)) ? UINT64_MAX : (offset + size);
    auto it = std::lower_bound(
        rec.activeCmdRanges.begin(), rec.activeCmdRanges.end(), offset,
        [](const BufferActiveRange &r, uint64_t off) { return r.end <= off; });
    return (it != rec.activeCmdRanges.end() && it->start < end);
}

inline bool IsBufferActiveRenderWriteLocked(const DeviceContext *ctx, uint64_t handle) {
    if (!ctx || handle == 0ull) return false;
    for (int st = 0; st < 2; ++st) {
        for (uint64_t h : ctx->activeRenderWriteBuffers[st]) {
            if (h == handle) return true;
        }
    }
    return false;
}

inline bool IsBufferActiveComputeWriteLocked(const DeviceContext *ctx, uint64_t handle) {
    if (!ctx || handle == 0ull) return false;
    for (uint64_t h : ctx->activeComputeWriteBuffers) {
        if (h == handle) return true;
    }
    return false;
}

inline bool DoesBufferRangeHaveActiveWriteLocked(
    const DeviceContext *ctx,
    const BufferRecord &rec,
    uint64_t offset,
    uint64_t size) {
    if (!ctx || !HasActiveCmdLocked(ctx) || rec.lastActiveCmdTag != ctx->activeCmdTag || rec.activeCmdHasWrite == 0u) {
        return false;
    }
    if (rec.activeCmdAllDirty != 0u || size == 0ull) {
        return true;
    }
    uint64_t end = (offset > (UINT64_MAX - size)) ? UINT64_MAX : (offset + size);
    auto it = std::lower_bound(
        rec.activeCmdRanges.begin(), rec.activeCmdRanges.end(), offset,
        [](const BufferActiveRange &r, uint64_t off) { return r.end <= off; });
    for (; it != rec.activeCmdRanges.end() && it->start < end; ++it) {
        if (it->hasWrite != 0u) {
            return true;
        }
    }
    return false;
}

inline bool DoesBufferRangeHavePendingGpuWriteLocked(
    const DeviceContext *ctx,
    const BufferRecord &rec,
    uint64_t offset,
    uint64_t size,
    uint64_t completedSeq,
    uint64_t completedM4Tick) {
    if (DoesBufferRangeHaveActiveWriteLocked(ctx, rec, offset, size)) {
        return true;
    }
    if (IsBufferRangePreloadActiveLocked(ctx, rec, offset, size)) {
        return true;
    }
    const bool useM4 = ctx && ctx->useMetal4Commands;
    if (rec.inFlightAllWriteSeq > completedSeq ||
        (useM4 && rec.inFlightAllWriteM4Tick > completedM4Tick)) {
        return true;
    }
    const uint64_t end = (size == 0ull || offset > (UINT64_MAX - size)) ? UINT64_MAX : (offset + size);
    for (const auto &fr : rec.inFlightRanges) {
        if (fr.hasWrite == 0u) continue;
        if (fr.seq <= completedSeq && (!useM4 || fr.m4Tick <= completedM4Tick)) continue;
        if (size == 0ull || (fr.start < end && offset < fr.end)) {
            return true;
        }
    }
    const bool activeHasRec = ctx && HasActiveCmdLocked(ctx) && rec.lastActiveCmdTag == ctx->activeCmdTag;
    if (!activeHasRec &&
        rec.activeCmdHasWrite != 0u &&
        (rec.activeCmdSeq > completedSeq || (useM4 && rec.activeCmdWriteM4Tick > completedM4Tick))) {
        if (rec.activeCmdAllDirty != 0u || size == 0ull) {
            return true;
        }
        auto it = std::lower_bound(
            rec.activeCmdRanges.begin(), rec.activeCmdRanges.end(), offset,
            [](const BufferActiveRange &r, uint64_t off) { return r.end <= off; });
        for (; it != rec.activeCmdRanges.end() && it->start < end; ++it) {
            if (it->hasWrite != 0u) {
                return true;
            }
        }
    }
    return false;
}

inline bool DoesRangeOverlapTextureAliasLocked(
    const BufferRecord &rec,
    uint64_t offset,
    uint64_t size) {
    if (rec.textureAliasCount == 0u) {
        return false;
    }
    if (rec.textureAliasRanges.empty() || size == 0ull) {
        return true;
    }
    uint64_t end = (offset > (UINT64_MAX - size)) ? UINT64_MAX : (offset + size);
    for (const auto &r : rec.textureAliasRanges) {
        if (r.start < end && offset < r.end) {
            return true;
        }
    }
    return false;
}

inline InPassShadowLookup LookupInPassShadowLocked(
    const BufferRecord &rec,
    uint64_t offset,
    uint64_t size,
    const BufferInPassShadow **outShadow = nullptr) {
    if (outShadow) *outShadow = nullptr;
    if (rec.inPassShadows.empty()) {
        return InPassShadowLookup::None;
    }
    auto it = std::lower_bound(
        rec.inPassShadows.begin(), rec.inPassShadows.end(), offset,
        [](const BufferInPassShadow &s, uint64_t off) { return s.end <= off; });
    if (it == rec.inPassShadows.end()) {
        return InPassShadowLookup::None;
    }
    if (size == 0ull) {
        return InPassShadowLookup::Partial;
    }
    uint64_t end = (offset > (UINT64_MAX - size)) ? UINT64_MAX : (offset + size);
    if (it->start >= end) {
        return InPassShadowLookup::None;
    }
    if (it->start <= offset && it->end >= end) {
        if (outShadow) *outShadow = &(*it);
        return InPassShadowLookup::Covered;
    }
    return InPassShadowLookup::Partial;
}

inline bool HasOverlappingInPassShadowLocked(
    const BufferRecord &rec,
    uint64_t offset,
    uint64_t size) {
    return LookupInPassShadowLocked(rec, offset, size, nullptr) != InPassShadowLookup::None;
}

inline void TouchAliasSourceBufferLocked(
    DeviceContext *ctx,
    const TextureRecord &texRec,
    uint64_t nextSeq,
    bool isWrite,
    bool usedPreload = false) {
    if (!ctx || texRec.isAlias == 0u || texRec.sourceBufferHandle == 0u) {
        return;
    }
    auto bit = ctx->buffers.find(texRec.sourceBufferHandle);
    if (bit == ctx->buffers.end()) {
        return;
    }
    if (usedPreload) {
        bit->second.lastUsedCmdSeq = std::max(bit->second.lastUsedCmdSeq, nextSeq);
        RecordBufferPreloadRangeLocked(
            ctx,
            bit->second,
            texRec.sourceBufferOffset,
            texRec.sourceBufferSize,
            ctx->pendingPreloadTag);
    } else {
        TouchBufferInActiveCmdLocked(
            ctx,
            bit->second,
            nextSeq,
            texRec.sourceBufferOffset,
            texRec.sourceBufferSize,
            isWrite,
            /*forceAllDirty=*/(texRec.sourceBufferSize == 0ull));
    }
    if (isWrite) {
        BumpBufferWriteGenerationLocked(ctx, bit->second, texRec.sourceBufferOffset, texRec.sourceBufferSize);
    }
}

bool InitMetal4RuntimeLocked(DeviceContext *ctx);
void ShutdownMetal4RuntimeLocked(DeviceContext *ctx);
void MaybeFallbackMetal4ToMetal3Locked(DeviceContext *ctx);
void TrimMetal4OverflowSlotsLocked(DeviceContext *ctx);
void RecycleIdleMetal4CommandAllocatorsLocked(DeviceContext *ctx, uint32_t maxSlots);
void AttachLayerResidencyToQueue4Locked(DeviceContext *ctx, CAMetalLayer *layer);
void DetachLayerResidencyFromQueue4Locked(DeviceContext *ctx);
uint64_t Metal4CompletedTickLocked(const DeviceContext *ctx);
uint64_t RefreshCompletedCmdSeqLocked(DeviceContext *ctx);
uint64_t NextRetireM4TickLocked(const DeviceContext *ctx);
bool IsMetal4QueueIdleLocked(const DeviceContext *ctx);
bool IsResourcePreloadActiveLocked(const DeviceContext *ctx, uint64_t lastPreloadTag);
bool HasLastPreloadInFlightLocked(const DeviceContext *ctx);
bool HasLastSubmittedInFlightLocked(const DeviceContext *ctx);
void Metal4WaitTickUnlocked(std::unique_lock<std::mutex> &lk, DeviceContext *ctx, uint64_t targetTick);
void Metal4WaitIdleUnlocked(std::unique_lock<std::mutex> &lk, DeviceContext *ctx);
void DiscardActiveMetal4CmdsLocked(DeviceContext *ctx);
bool EnsureActiveCommandBufferLocked(DeviceContext *ctx);
rbx_metal_status_t WaitLastSubmittedWorkUnlocked(
    std::unique_lock<std::mutex> &lk,
    DeviceContext *ctx,
    const char *origin);
rbx_metal_status_t WaitLastPreloadWorkUnlocked(
    std::unique_lock<std::mutex> &lk,
    DeviceContext *ctx,
    const char *origin);
id OpenRenderEncoderFromM3DescLocked(
    DeviceContext *ctx,
    MTLRenderPassDescriptor *rp,
    bool useVisibilityBuffer,
    bool persistentPass,
    bool clearOnlyPass = false);
void EndOneShotRenderEncoderLocked(DeviceContext *ctx, id enc, bool clearOnlyPass = false);
rbx_metal_status_t CommitMetal4PresentLocked(
    DeviceContext *ctx,
    id<CAMetalDrawable> drawable,
    id<MTLTexture> srcTex,
    id<MTLSamplerState> samp,
    id<MTLRenderPipelineState> pso,
    uint32_t dw,
    uint32_t dh,
    const void *uniforms,
    uint64_t uniformsSize,
    uint64_t targetPresentNs,
    dispatch_semaphore_t frameSem,
    bool &acquiredInFlightSem,
    uint64_t cmdSeq,
    uint64_t signalVal);
bool EncodeMetal4ClearProbeLocked(
    DeviceContext *ctx,
    CAMetalLayer *layer,
    float r,
    float g,
    float b,
    float a);

void TrackTransientResidencyLocked(DeviceContext *ctx, id allocation, uint64_t bytes = 0);
inline bool ComputeShaderReadsTextures(const ShaderRecord &rec) {
    for (uint32_t s = 0u; s < 4u; ++s) {
        if (rec.extraSetKind[s] == 1u || rec.extraSetKind[s] == 3u || rec.extraSetKind[s] == 4u) {
            return true;
        }
        for (uint8_t k : rec.setSlotKind[s]) {
            if (k == 1u) {
                return true;
            }
        }
        for (const auto &d : rec.setArgDescs[s]) {
            if (d.kind == 1u) {
                return true;
            }
        }
    }
    for (const auto &b : rec.bindings) {
        if (b.kind == RBX_METAL_BIND_TEXTURE ||
            b.kind == RBX_METAL_BIND_SAMPLED_IMAGE ||
            b.kind == RBX_METAL_BIND_IMAGE ||
            b.kind == RBX_METAL_BIND_BUFFER_TEXTURE) {
            return true;
        }
        if (b.kind == RBX_METAL_BIND_ARG_BUFFER && b.set >= 4u) {
            return true;
        }
    }
    return false;
}

inline void MarkTextureGpuBoundLocked(DeviceContext *ctx, uint64_t texHandle) {
    if (!ctx || texHandle == 0ull) return;
    auto it = ctx->textures.find(texHandle);
    if (it == ctx->textures.end()) return;
    it->second.everBoundToGpu = true;
    if (it->second.parentTexHandle != 0ull) {
        auto pit = ctx->textures.find(it->second.parentTexHandle);
        if (pit != ctx->textures.end()) {
            pit->second.everBoundToGpu = true;
        }
    }
}

inline void MarkTextureGpuWrittenLocked(DeviceContext *ctx, uint64_t texHandle, uint64_t nextSeq) {
    if (!ctx || texHandle == 0ull) return;
    auto it = ctx->textures.find(texHandle);
    if (it == ctx->textures.end()) return;
    it->second.everBoundToGpu = true;
    it->second.lastActiveWriteTag = ctx->activeCmdTag;
    it->second.lastWriteCmdSeq = std::max(it->second.lastWriteCmdSeq, nextSeq);
    if (it->second.parentTexHandle != 0ull) {
        auto pit = ctx->textures.find(it->second.parentTexHandle);
        if (pit != ctx->textures.end()) {
            pit->second.everBoundToGpu = true;
            pit->second.lastActiveWriteTag = ctx->activeCmdTag;
            pit->second.lastWriteCmdSeq = std::max(pit->second.lastWriteCmdSeq, nextSeq);
        }
    }
}

inline uint32_t ComputeShaderUsedSetsMask(const ShaderRecord &rec) {
    uint32_t mask = 0u;
    for (const auto &b : rec.bindings) {
        if (b.set < 12u) {
            mask |= (1u << b.set);
        }
    }
    for (uint32_t s = 0u; s < 8u; ++s) {
        if (rec.setArgBufSlot[s] != UINT32_MAX) {
            mask |= (1u << s);
        }
    }
    return mask != 0u ? mask : 0xFFFu;
}

bool EncodeCopyBufferLocked(
    DeviceContext *ctx,
    bool preload,
    id<MTLBuffer> src,
    uint64_t srcOffset,
    id<MTLBuffer> dst,
    uint64_t dstOffset,
    uint64_t size,
    bool dstMayAliasTexture = false,
    bool srcIsImmutableStaging = false,
    bool dstNoQueueHazard = false,
    bool dstPureWarQueueHazard = false);
bool EncodeFillBufferLocked(
    DeviceContext *ctx,
    id<MTLBuffer> dst,
    uint64_t offset,
    uint64_t size,
    uint8_t value,
    bool dstMayAliasTexture = false);
bool EncodeCopyBufferToTextureLocked(
    DeviceContext *ctx,
    bool preload,
    id<MTLBuffer> src,
    uint64_t srcOffset,
    NSUInteger sourceBytesPerRow,
    NSUInteger sourceBytesPerImage,
    MTLSize sourceSize,
    id<MTLTexture> dst,
    NSUInteger dstSlice,
    NSUInteger dstLevel,
    MTLOrigin dstOrigin,
    MTLBlitOption options,
    bool srcIsImmutableStaging = false,
    uint64_t srcByteSizeOverride = 0ull,
    bool dstInBindless = true,
    uint64_t dstTexHandle = 0ull);
bool EncodeCopyTextureToBufferLocked(
    DeviceContext *ctx,
    id<MTLTexture> src,
    NSUInteger srcSlice,
    NSUInteger srcLevel,
    MTLOrigin srcOrigin,
    MTLSize srcSize,
    id<MTLBuffer> dst,
    uint64_t dstOffset,
    NSUInteger dstBytesPerRow,
    NSUInteger dstBytesPerImage,
    MTLBlitOption options);
bool EncodeCopyTextureToTextureLocked(
    DeviceContext *ctx,
    id<MTLTexture> src,
    NSUInteger srcSlice,
    NSUInteger srcLevel,
    MTLOrigin srcOrigin,
    MTLSize srcSize,
    id<MTLTexture> dst,
    NSUInteger dstSlice,
    NSUInteger dstLevel,
    MTLOrigin dstOrigin,
    bool dstInBindless = true);
bool EncodeInternalComputeDispatchLocked(
    DeviceContext *ctx,
    id<MTLComputePipelineState> pso,
    id<MTLBuffer> b0,
    uint64_t off0,
    id<MTLBuffer> b1,
    uint64_t off1,
    const void *uniforms,
    uint64_t uniformsSize,
    uint32_t uniformSlot,
    id<MTLTexture> t0,
    id<MTLTexture> t1,
    MTLSize gridThreads,
    MTLSize tgSize,
    uint64_t b0Size = 0ull,
    uint64_t b1Size = 0ull,
    bool b0IsImmutableStaging = false,
    bool preload = false);
void FlushPendingBcCopiesLocked(DeviceContext *ctx, bool preload);
rbx_metal_status_t EncodeDedicatedReadbackCopyBufferUnlocked(
    std::unique_lock<std::mutex> &lk,
    DeviceContext *ctx,
    id<MTLBuffer> srcBuf,
    uint64_t offset,
    id<MTLBuffer> staging,
    uint64_t size);
rbx_metal_status_t EncodeFullscreenBlitPassLocked(
    DeviceContext *ctx,
    MTLRenderPassDescriptor *rp,
    id<MTLRenderPipelineState> pso,
    id<MTLDepthStencilState> dsState,
    MTLViewport vp,
    const void *uniforms,
    uint64_t uniformsSize,
    id<MTLTexture> srcTex,
    id<MTLSamplerState> samp);
rbx_metal_status_t EncodeTextureReadback2DUnlocked(
    std::unique_lock<std::mutex> &lk,
    DeviceContext *ctx,
    bool needDedicated,
    bool doMsResolve,
    id<MTLTexture> msView,
    id<MTLTexture> resolvedTex,
    id<MTLRenderPipelineState> resolvePso,
    id<MTLDepthStencilState> resolveDepthState,
    bool isDepthMs,
    MTLPixelFormat resolveStencilFmt,
    NSUInteger mipW,
    NSUInteger mipH,
    id<MTLTexture> srcTex,
    NSUInteger blitSlice,
    uint32_t effMip,
    MTLOrigin blitOrigin,
    uint32_t width,
    uint32_t effH,
    bool splitDepthStencil,
    id<MTLBuffer> dStaging,
    uint64_t dBpr,
    NSUInteger dBpi,
    id<MTLBuffer> sStaging,
    uint64_t sBpr,
    NSUInteger sBpi,
    id<MTLBuffer> staging,
    NSUInteger bpr,
    NSUInteger bpi,
    MTLBlitOption blitOpts,
    uint64_t dStagingOffset = 0ull,
    uint64_t sStagingOffset = 0ull,
    uint64_t stagingOffset = 0ull);

void ClearInPassShadowsWithoutReplayLocked(DeviceContext *ctx);
void FlushInPassShadowsForBufferIntoActiveComputeLocked(DeviceContext *ctx, uint64_t bufHandle);
void FlushAllInPassShadowsIntoActiveComputeLocked(DeviceContext *ctx);
void EndActiveEncodersLocked(
    DeviceContext *ctx,
    bool replayInPassShadows = true,
    bool keepReplayComputeEnc4 = false,
    bool deferInPassShadows = false);
id<MTLCommandBuffer> EnsureCommandBufferLocked(DeviceContext *ctx);
void MarkTextureUsedInActiveCmdLocked(DeviceContext *ctx, id<MTLTexture> tex);
id<MTLBlitCommandEncoder> EnsureBlitEncoderLocked(DeviceContext *ctx);
id<MTLComputeCommandEncoder> EnsureComputeEncoderLocked(DeviceContext *ctx);
rbx_metal_status_t CommitActiveCommandBufferLocked(DeviceContext *ctx, bool waitCompleted);
void CommitPreloadCommandBufferLocked(
    DeviceContext *ctx,
    id<MTLCommandBuffer> preloadCmd,
    uint64_t *outSeq,
    uint64_t preloadTag = 0ull);
id<MTLBlitCommandEncoder> EnsurePreloadBlitEncoderLocked(DeviceContext *ctx);
void FlushPendingPreloadLocked(DeviceContext *ctx, bool attachFenceBeforeActive = false);
void FlushDirtyFallbackTextureBuffersLocked(DeviceContext *ctx);
void FlushDirtyFallbackForBufferLocked(DeviceContext *ctx, uint64_t bufHandle);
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
void RemoveResidencyResourceImmediateLocked(DeviceContext *ctx, id allocation, uint64_t bytes = 0);
void CommitResidencyIfNeededLocked(DeviceContext *ctx, bool forceCommit = false);
id<MTLBuffer> AllocateSmallSharedHeapBufferLocked(
    DeviceContext *ctx,
    uint64_t sizeBytes,
    uint64_t *outHeapId);
void ReleaseHeapOrResidencyBufferLocked(
    DeviceContext *ctx,
    id<MTLBuffer> buf,
    uint64_t heapId,
    uint64_t sizeBytes,
    bool inUse);
void NoteRingChunksCommittedLocked(DeviceContext *ctx, uint64_t cmdSeq, uint64_t m4Tick = 0ull);
void ReclaimCompletedRingChunksLocked(DeviceContext *ctx, bool forceAll = false);
void MaybePaceRingRetiredMemoryLocked(DeviceContext *ctx);
void ReleaseRingPoolsLocked(
    DeviceContext *ctx,
    size_t keepFreeCount,
    bool includeActive,
    bool markRemainingVolatile,
    uint64_t *outReclaimedBytes = nullptr);
void ReleaseReadbackStagingLocked(
    DeviceContext *ctx,
    uint64_t *outReclaimedBytes = nullptr);
bool AllocateArgSpaceLocked(
    DeviceContext *ctx,
    uint64_t sizeBytes,
    uint64_t alignBytes,
    id<MTLBuffer> __unsafe_unretained *outBuf,
    uint64_t *outOffset);
bool AllocateUploadSpaceLocked(
    DeviceContext *ctx,
    uint64_t sizeBytes,
    uint64_t alignBytes,
    id<MTLBuffer> __unsafe_unretained *outBuf,
    uint64_t *outOffset);
bool AllocatePrivateScratchSpaceLocked(
    DeviceContext *ctx,
    uint64_t sizeBytes,
    uint64_t alignBytes,
    id<MTLBuffer> __unsafe_unretained *outBuf,
    uint64_t *outOffset);
void AdvanceCompletedPreloadTag(const std::shared_ptr<AsyncDeviceState> &state, uint64_t tag);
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
void ReleaseMetalFxStateLocked(DeviceContext *ctx);
uint32_t QueryHostDisplayMaxHz(CAMetalLayer *layer);
uint64_t NowSteadyNs() noexcept;
void RegisterActiveAsyncState(const std::shared_ptr<AsyncDeviceState> &state);
void UnregisterActiveAsyncState(const std::shared_ptr<AsyncDeviceState> &state);

} // namespace rbx_metal

#endif // REWINDBOX_MELONX_METAL_INTERNAL_H
