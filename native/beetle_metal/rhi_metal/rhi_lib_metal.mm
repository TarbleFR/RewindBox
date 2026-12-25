// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Complete Native Apple Metal 4 PlayStation 1 GPU RHI Backend for BeetleMetalCore
// (with automatic Metal 3 fallback on iOS < 26).
// Transposes Beetle PSX HW Lots 1-30 into native Apple Silicon TBDR Metal 4:
//   - Direct 16-bit MTLPixelFormatA1BGR5Unorm (RGB555 + 1-bit STP/Mask, 64 MiB at 8192x4096
//     vs 128 MiB RGBA8) with exact 8/255 raw texture fidelity, post-blend 4-op ALU Bayer
//     dithering, Apple GPU LCC, and seamless in-place upgrade to RGBA8Unorm for HD textures
//     or smooth 24-bit (dither OFF) / RGBA16Float for HDR.
//   - Exact 16x16 BlockMask (64x32 = 2048 blocks) FBAtlas provenance tracking aligned with
//     PS1 240/256/320/480/512/640 dimensions & 16x1 CLUT rows: multi-surface recency-sorted
//     asynchronous ResolveHiResToVram16 on single activeFrameCmd (zero GPU/CPU round-trip
//     stalls on GPU texture/CLUT reads & GP0 80h copies), hardware-tiled MTLStorageModePrivate
//     vram16Tex + triple-buffered staging ring, oversized surface retirement, and safe async
//     eviction of idle surfaces & depth promotion/demotion.
//   - Compact PS1 size-stepped high-res MetalVramSurface pool (1x..16x up to 16384px) with
//     compatible texture recycling, opaque full-cover MTLLoadActionDontCare, GP0(02h) ->
//     MTLLoadActionClear fusion, and PGXP depth continuity across mid-frame splits.
//   - 512-entry direct-mapped VRAM texel/CLUT classification cache unlocking Early-Z / HSR
//     (`psx_frag_opaque_earlyz`), zero-fb-fetch punch-through (`psx_frag_punchthrough`),
//     STP-0 semi-trans demotion, all-zero draw skipping, and compile-time specialized MSL
//     PSOs with guaranteed non-dropping fallback & persistent MTLBinaryArchive v3.
//   - Direct true-16x presentation with PAL black-border letterboxing, 4-tap rotated-grid
//     supersampling, PS1-scale edge-preserving adaptive smoothing, and unchanged-frame skip.

#import "rhi_lib_metal.h"
#import "mtl4_context.h"
#import "mtl_presentation.h"
#import "psx_shader_common.h"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <mach/mach.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <dlfcn.h>
#include <mutex>
#include <string>
#include <sys/time.h>
#include <time.h>
#include <vector>

extern "C" {
#include "beetle_psx_globals.h"
#include "rhi/rhi_intf.h"
#ifdef TEXTURE_DUMPING_ENABLED
#include "rhi/rhi_tt.h"
#endif
enum dither_mode {
    DITHER_NATIVE = 0,
    DITHER_UPSCALED = 1,
    DITHER_OFF = 2,
};
extern enum dither_mode psx_gpu_dither_mode;
extern bool psx_gte_overclock;
extern unsigned cd_2x_speedup;
extern bool fast_pal;
extern unsigned int psx_pgxp_mode;
extern unsigned int psx_pgxp_texture_correction;
}

namespace {

static constexpr uint32_t kVramW = 1024;
static constexpr uint32_t kVramH = 512;
static constexpr uint32_t kBlockW = 16;   // 64 blocks across (1024 / 16): exact 256/320/368/512/640 & 16x1 CLUT alignment
static constexpr uint32_t kBlockH = 16;   // 32 blocks down   (512 / 16): exact 240/256/480/512 alignment (no y=240 bleed!)
static constexpr uint32_t kBlockCols = 64;
static constexpr uint32_t kBlockRows = 32;
static constexpr uint32_t kMaxInFlight = 3;
static constexpr uint32_t kMaxVerticesPerFrame = 131072; // 8 MiB per ring slot
static constexpr size_t   kVramUploadRingBytes = 4u * 1024u * 1024u; // 4 MiB per in-flight frame
static constexpr size_t   kVramReadbackBufBytes = 1280u * 1024u;     // 1.25 MiB (covers wrapped 1024x512 + 16B row align)
static constexpr uint32_t kMaxSurfaces = 8;
static constexpr uint32_t kMaxRecycledTex = 2;
static constexpr size_t   kMaxRecycledPoolBytes = 128u * 1024u * 1024u;
static constexpr size_t   kMaxSingleRecycledBytes = 96u * 1024u * 1024u;
static constexpr uint32_t kMaxTexDim = 16384; // Apple Silicon Metal 2D limit (1024x16)
static constexpr uint32_t kTexClassCacheSets = 1024u;
static constexpr uint32_t kTexClassCacheSize = kTexClassCacheSets * 2u; // 2-way associative (2048 entries)
static constexpr uint32_t kPsoFastCacheSize = 64;
static constexpr uint64_t kIdleSurfaceEvictFrames = 120;  // ~2.4s PAL / 2.0s NTSC
static constexpr uint64_t kIdleOversizedEvictFrames = 8;  // Fast retirement of stale BIOS/480i surfaces
static constexpr uint64_t kIdlePoolEvictFrames = 30;
static constexpr uint64_t kDepthDemoteFrames = 30;        // Demote Private depth back to Memoryless after quiet frames

enum FragPath : uint8_t {
    kFragEarlyZ       = 0, // [[early_fragment_tests]], no discard, no [[color(0)]] -> full HSR
    kFragPunchThrough = 1, // discard allowed, NO [[color(0)]] -> no TBDR fb-fetch serialization
    kFragProgrammable = 2, // [[color(0)]] programmable blending (mask_test or semi_trans only)
};

// Classification flags (Lot 12 / Lot 30):
//   bit 0: HAS_ZERO (raw16 == 0, transparent punch-through)
//   bit 1: HAS_STP1 ((raw16 & 0x8000) != 0, semi-trans / mask bit)
//   bit 2: HAS_STP0 (raw16 != 0 && (raw16 & 0x8000) == 0, solid opaque)
static constexpr uint8_t kTexHasZero = 0x01;
static constexpr uint8_t kTexHasStp1 = 0x02;
static constexpr uint8_t kTexHasStp0 = 0x04;
static constexpr uint8_t kTexAllFlags = 0x07;

static double NowMs() {
    using namespace std::chrono;
    return duration<double, std::milli>(steady_clock::now().time_since_epoch()).count();
}

static inline uint64_t NowUptimeNs() {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static void FormatUtcIsoNow(char* buf, size_t cap) {
    if (!buf || cap == 0) return;
    struct timeval tv{};
    gettimeofday(&tv, nullptr);
    struct tm tmUtc{};
    gmtime_r(&tv.tv_sec, &tmUtc);
    std::snprintf(buf, cap, "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
                  tmUtc.tm_year + 1900, tmUtc.tm_mon + 1, tmUtc.tm_mday,
                  tmUtc.tm_hour, tmUtc.tm_min, tmUtc.tm_sec,
                  int(tv.tv_usec / 1000));
}

enum class MetalSyncReason : uint32_t {
    CpuReadback       = 0,
    MaskedUpload      = 1,
    OverlapCopy       = 2,
    StagingRingFull   = 3,
    VertexRingFull    = 4,
    SurfaceTransition = 5,
    FrameSlotWait     = 6,
    Count             = 7,
};

struct SyncReasonBucket {
    uint32_t count = 0;
    double   totalMs = 0.0;
    double   maxMs = 0.0;
    std::vector<double> samples;
    void Reset() {
        count = 0;
        totalMs = 0.0;
        maxMs = 0.0;
        samples.clear();
    }
    void Record(double ms) {
        count++;
        totalMs += ms;
        if (ms > maxMs) maxMs = ms;
        if (samples.size() < 256u) {
            samples.push_back(ms);
        }
    }
};

static float QueryResidentMemoryMB() {
    task_vm_info_data_t info{};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS) {
        return float(info.phys_footprint) / (1024.0f * 1024.0f);
    }
    return 0.0f;
}

// ============================================================================
// 2048-Block (64x32 grid of 16x16px) VRAM Provenance & Hazard Bitmask
// ============================================================================

struct BlockMask {
    uint64_t row[kBlockRows] = {}; // bit bx (0..63) covers VRAM x in [bx*16 .. bx*16+15]
    uint32_t nonZeroRows = 0;      // bit by (0..31) set iff row[by] != 0
};

// Zero-UB horizontal bitmask of bxCount blocks starting at bx0 (wrapping mod 64)
static inline uint64_t MakeBlockRowBits(uint32_t bx0, uint32_t bxCount) {
    if (bxCount == 0u) return 0ull;
    if (bxCount >= kBlockCols) return ~0ull;
    bx0 &= 63u;
    const uint64_t span = (1ull << bxCount) - 1ull;
    if (bx0 == 0u) return span;
    return (span << bx0) | (span >> (64u - bx0));
}

static inline bool BlockMaskAny(const BlockMask& m) {
    return m.nonZeroRows != 0u;
}

static inline bool BlockMaskOverlaps(const BlockMask& a, const BlockMask& b) {
    uint32_t rows = a.nonZeroRows & b.nonZeroRows;
    while (rows) {
        const uint32_t by = (uint32_t)__builtin_ctz(rows);
        if ((a.row[by] & b.row[by]) != 0ull) return true;
        rows &= (rows - 1u);
    }
    return false;
}

static inline void BlockMaskOr(BlockMask& dst, const BlockMask& src) {
    uint32_t rows = src.nonZeroRows;
    dst.nonZeroRows |= rows;
    while (rows) {
        const uint32_t by = (uint32_t)__builtin_ctz(rows);
        dst.row[by] |= src.row[by];
        rows &= (rows - 1u);
    }
}

static inline void BlockMaskClear(BlockMask& dst, const BlockMask& clearBits) {
    uint32_t rows = dst.nonZeroRows & clearBits.nonZeroRows;
    while (rows) {
        const uint32_t by = (uint32_t)__builtin_ctz(rows);
        dst.row[by] &= ~clearBits.row[by];
        if (dst.row[by] == 0ull) {
            dst.nonZeroRows &= ~(1u << by);
        }
        rows &= (rows - 1u);
    }
}

// Fast in-place OR of a wrapping VRAM rect into a BlockMask (zero stack init on hot draw path)
static inline void BlockMaskOrRect(BlockMask& dst, uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    if (!w || !h) return;
    w = std::min(w, kVramW);
    h = std::min(h, kVramH);
    const uint32_t bx0 = (x & 1023u) >> 4;
    const uint32_t by0 = (y & 511u) >> 4;
    const uint32_t bxCount = std::min(kBlockCols, ((x & 15u) + w + 15u) >> 4);
    const uint32_t byCount = std::min(kBlockRows, ((y & 15u) + h + 15u) >> 4);
    const uint64_t rbits = MakeBlockRowBits(bx0, bxCount);
    for (uint32_t dy = 0; dy < byCount; ++dy) {
        const uint32_t by = (by0 + dy) & 31u;
        dst.row[by] |= rbits;
        dst.nonZeroRows |= (1u << by);
    }
}

// Fast zero-allocation overlap check between a BlockMask and a wrapping VRAM rect
static inline bool BlockMaskOverlapsRect(const BlockMask& m, uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    if (m.nonZeroRows == 0u || !w || !h) return false;
    w = std::min(w, kVramW);
    h = std::min(h, kVramH);
    const uint32_t bx0 = (x & 1023u) >> 4;
    const uint32_t by0 = (y & 511u) >> 4;
    const uint32_t bxCount = std::min(kBlockCols, ((x & 15u) + w + 15u) >> 4);
    const uint32_t byCount = std::min(kBlockRows, ((y & 15u) + h + 15u) >> 4);
    const uint64_t rbits = MakeBlockRowBits(bx0, bxCount);
    for (uint32_t dy = 0; dy < byCount; ++dy) {
        const uint32_t by = (by0 + dy) & 31u;
        if ((m.nonZeroRows & (1u << by)) && (m.row[by] & rbits) != 0ull) {
            return true;
        }
    }
    return false;
}

// Blocks overlapped (partially or fully) by [x..x+w, y..y+h] with VRAM wrapping
static inline BlockMask MakeBlockMask(uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    BlockMask m{};
    if (!w || !h) return m;
    w = std::min(w, kVramW);
    h = std::min(h, kVramH);
    const uint32_t bx0 = (x & 1023u) >> 4;
    const uint32_t by0 = (y & 511u) >> 4;
    const uint32_t bxCount = std::min(kBlockCols, ((x & 15u) + w + 15u) >> 4);
    const uint32_t byCount = std::min(kBlockRows, ((y & 15u) + h + 15u) >> 4);
    const uint64_t rbits = MakeBlockRowBits(bx0, bxCount);
    for (uint32_t dy = 0; dy < byCount; ++dy) {
        const uint32_t by = (by0 + dy) & 31u;
        m.row[by] |= rbits;
        m.nonZeroRows |= (1u << by);
    }
    return m;
}

// ONLY 16x16 blocks STRICTLY CONTAINED inside non-wrapping rect [x..x+w, y..y+h]
static inline BlockMask MakeContainedBlockMask(uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    BlockMask m{};
    if (!w || !h) return m;
    const uint32_t x1 = std::min(kVramW, x + w);
    const uint32_t y1 = std::min(kVramH, y + h);
    const uint32_t bx0 = (x + 15u) >> 4;
    const uint32_t bx1 = x1 >> 4;
    const uint32_t by0 = (y + 15u) >> 4;
    const uint32_t by1 = y1 >> 4;
    if (bx1 <= bx0 || by1 <= by0) return m;
    const uint64_t rbits = MakeBlockRowBits(bx0, bx1 - bx0);
    for (uint32_t by = by0; by < by1; ++by) {
        m.row[by] = rbits;
        m.nonZeroRows |= (1u << by);
    }
    return m;
}

struct VramRect {
    uint32_t x = 0, y = 0, w = 0, h = 0;
};

// Split a potentially wrapping PS1 VRAM rectangle into 1..4 non-wrapping sub-rects
static int SplitVramRect(uint32_t x, uint32_t y, uint32_t w, uint32_t h, VramRect out[4]) {
    if (!w || !h) return 0;
    x &= 1023u;
    y &= 511u;
    w = std::min(w, kVramW);
    h = std::min(h, kVramH);
    const uint32_t w0 = std::min(w, kVramW - x);
    const uint32_t w1 = w - w0;
    const uint32_t h0 = std::min(h, kVramH - y);
    const uint32_t h1 = h - h0;
    int n = 0;
    out[n++] = { x, y, w0, h0 };
    if (w1 > 0) out[n++] = { 0, y, w1, h0 };
    if (h1 > 0) out[n++] = { x, 0, w0, h1 };
    if (w1 > 0 && h1 > 0) out[n++] = { 0, 0, w1, h1 };
    return n;
}

static bool VramRectsDisjoint(uint32_t ax, uint32_t ay, uint32_t aw, uint32_t ah,
                              uint32_t bx, uint32_t by, uint32_t bw, uint32_t bh) {
    VramRect aSubs[4], bSubs[4];
    const int nA = SplitVramRect(ax, ay, aw, ah, aSubs);
    const int nB = SplitVramRect(bx, by, bw, bh, bSubs);
    for (int i = 0; i < nA; ++i) {
        for (int j = 0; j < nB; ++j) {
            if (aSubs[i].x < bSubs[j].x + bSubs[j].w && aSubs[i].x + aSubs[i].w > bSubs[j].x &&
                aSubs[i].y < bSubs[j].y + bSubs[j].h && aSubs[i].y + aSubs[i].h > bSubs[j].y) {
                return false;
            }
        }
    }
    return true;
}

static size_t EstimateTexBytes(uint32_t w, uint32_t h, MTLPixelFormat fmt) {
    size_t bpp = 4u;
    if (fmt == MTLPixelFormatA1BGR5Unorm) bpp = 2u;
    else if (fmt == MTLPixelFormatRGBA16Float) bpp = 8u;
    return size_t(w) * size_t(h) * bpp;
}

// ============================================================================
// Refcounted Metal HD Texture Handle for Beetle rhi_tt.c (TTGpuBackend)
// ============================================================================

struct MetalHdImage {
    std::atomic<int> refCount{1};
    id<MTLTexture> texture = nil;
    uint32_t width = 0;
    uint32_t height = 0;
    size_t vramBytes = 0;
};

// ============================================================================
// Recycled Compatible Surface Texture Pool (Avoids Allocation Churn on Transitions)
// ============================================================================

struct RecycledSurfaceTex {
    id<MTLTexture> tex = nil;
    uint32_t texW = 0;
    uint32_t texH = 0;
    MTLPixelFormat format = MTLPixelFormatInvalid;
    uint64_t freedFrame = 0;
    size_t bytes = 0;
};

struct PendingVramBlit {
    uint32_t ringSlot = 0;
    uint32_t srcOffset = 0;
    uint32_t bytesPerRow = 0;
    uint16_t dstX = 0;
    uint16_t dstY = 0;
    uint16_t w = 0;
    uint16_t h = 0;
};

// ============================================================================
// Compact High-Res PS1 Draw Surface (Windowed Redirect Architecture)
// ============================================================================

struct MetalVramSurface {
    bool active = false;
    uint32_t vramX = 0;
    uint32_t vramY = 0;
    uint32_t vramW = 0;
    uint32_t vramH = 0;
    uint32_t texW = 0;
    uint32_t texH = 0;
    MTLPixelFormat format = MTLPixelFormatRGBA8Unorm;
    bool needsHighPrecision = false; // Set when HD texture drawn onto this surface
    id<MTLTexture> colorTex = nil;
    id<MTLTexture> depthTex = nil;
    bool depthStoragePrivate = false;
    bool hasValidDepthForPresent = false;

    // TBDR optimization & FBAtlas provenance states
    bool pendingClear = false;
    MTLClearColor clearColor = MTLClearColorMake(0, 0, 0, 0);
    bool pendingDepthClear = true;
    bool maskKnownZero = false;     // Lot 30: provably zero mask bits -> skip mask_test
    bool passHasFullOpaqueCover = false; // Lot 5/11/14: full-surface opaque sky/bg -> MTLLoadActionDontCare
    bool passHasCoverAllDrawnBlack = false; // Opaque cover over all everDrawn pixels on black-base surface -> MTLLoadActionClear(0,0,0,0)
    bool passHasNonCoverDraw = false;
    bool passHasPgxpZ = false;          // True only if current pass has genuine 3D PGXP Z vertices
    uint32_t coverMinX = 0, coverMinY = 0, coverMaxX = 0, coverMaxY = 0;
    bool coverValid = false;
    bool everDrawnValid = false;
    bool baseClearIsBlack = true;   // True when every pixel outside everDrawn bounds is provably (0,0,0,0)
    uint32_t everMinX = 0, everMinY = 0, everMaxX = 0, everMaxY = 0;
    BlockMask dirtyBlocks{};        // Exact 16x16 blocks where this surface is newer than 1x VRAM
    std::vector<uint64_t> exactDirtyBits; // Pixel-exact dirty bitmap (stride=(vramW+63)>>6, rows=vramH)
    uint32_t exactDirtyStride = 0;
    uint64_t lastWriteGen = 0;      // Monotonic recency counter for VRAM coherence / duplicate detection
    uint64_t lastDrawGen = 0;       // Monotonic recency counter for real draws / copy dst (never bumped by coherence fills)
    uint64_t texGen = 0;            // Monotonic counter bumped whenever colorTex is reallocated
    uint64_t lastUsedFrame = 0;
    uint64_t lastDepthSplitFrame = 0;
    uint32_t drawOrderCounter = 0;
    bool staleFrom24bpp = false;    // Overwritten in vram16Tex while disp24bpp skipped 16x upload blits
};

// ============================================================================
// Direct-Mapped 512-Entry Exact VRAM Texel/STP Classification Cache (Lots 10-30)
// ============================================================================

struct TexClassCacheEntry {
    uint64_t key = 0;
    uint32_t tileVerHash = 0;
    uint32_t twPacked = 0;
    uint8_t flags = kTexAllFlags;
    bool valid = false;
};

struct PsoFastSlot {
    uint64_t key = 0;
    __unsafe_unretained id<MTLRenderPipelineState> pso = nil;
    bool valid = false;
};

// ============================================================================
// GPU 4x Pre-Filtered Texture Atlas Cache (SABR / xBR / xBRZ)
// Single 4096x5632 RGBA8Unorm Private texture (88 MiB, allocated only when active)
// managed by a unified dynamic super-page allocator (+0 MiB RAM vs static tiers):
//   - Pages [0..19]  (y in [0..5120)):    20 full 1024x1024 super-pages, each dynamically
//       switching between Tier 0 (16 x 256^2), Tier 1 (4 x 512^2), or Tier 2 (1 x 1024^2).
//   - Pages [20..27] (y in [5120..5632)):  8 half  512x512  pages, each dynamically
//       switching between Tier 0 (4 x 256^2) or Tier 1 (1 x 512^2), claimed first for
//       Tier 0/1 so full super-pages stay unfragmented for Tier 2.
// Adapts automatically to every PS1 game (up to 352 Tier-0, 88 Tier-1, or 20 Tier-2 slots)
// without wasting 32-48 MiB on unused static Tier-2 slots in small-tile 3D games (Spyro/Crash)
// or starving full-TPage 480i titles (Gran Turismo / Tekken 3).
// ============================================================================

static constexpr uint32_t kPreFilterAtlasW        = 4096u;
static constexpr uint32_t kPreFilterAtlasH        = 5632u;
static constexpr uint32_t kPreFilterFullCols      = 4u;
static constexpr uint32_t kPreFilterFullRows      = 5u;
static constexpr uint32_t kPreFilterFullPages     = kPreFilterFullCols * kPreFilterFullRows; // 20 x 1024^2
static constexpr uint32_t kPreFilterHalfCols      = 8u;
static constexpr uint32_t kPreFilterHalfRows      = 1u;
static constexpr uint32_t kPreFilterHalfPages     = kPreFilterHalfCols * kPreFilterHalfRows; // 8 x 512^2
static constexpr uint32_t kPreFilterHalfPageY0    = kPreFilterFullRows * 1024u;              // 5120
static constexpr uint32_t kPreFilterTotalPages    = kPreFilterFullPages + kPreFilterHalfPages; // 28
static constexpr uint32_t kPreFilterFullPageSlots = kPreFilterFullPages * 16u;                 // 320
static constexpr uint32_t kPreFilterTotalSlots    = kPreFilterFullPageSlots + kPreFilterHalfPages * 4u; // 352
static constexpr uint32_t kPreFilterHashSize      = 1024u; // Power-of-two open-addressing table (load <= 0.34)
static constexpr uint8_t  kPreFilterPageFree      = 0xFFu;

static_assert(kPreFilterFullCols * 1024u == kPreFilterAtlasW, "Full super-pages must tile atlas width");
static_assert(kPreFilterHalfCols * 512u == kPreFilterAtlasW, "Half pages must tile atlas width");
static_assert(kPreFilterHalfPageY0 + kPreFilterHalfRows * 512u == kPreFilterAtlasH,
              "PreFilter atlas height must match exact dynamic super-page packing");
static_assert((kPreFilterHashSize & (kPreFilterHashSize - 1u)) == 0u &&
              kPreFilterHashSize >= kPreFilterTotalSlots * 2u,
              "PreFilter hash table must be power-of-two with load factor <= 0.5");

struct PreFilterSlot {
    bool valid = false;
    uint8_t tier = 0;
    uint8_t filter = 0;
    uint8_t depthShift = 0;
    uint16_t pageX = 0, pageY = 0;
    uint16_t clutX = 0, clutY = 0;
    uint8_t blkU0 = 0, blkV0 = 0;
    uint64_t key = 0;
    uint32_t vramVerHash = 0;
    uint64_t lastUsedFrame = 0;
    uint32_t lastUsedBatchEpoch = 0;
};

// ============================================================================
// Queued Draw Command Batch (Minimizes State/Encoder Transitions)
// ============================================================================

struct MetalDrawBatch {
    uint32_t firstVertex = 0;
    uint32_t vertexCount = 0;
    uint32_t primitiveType = 0; // 0=Triangle, 1=Line
    uint16_t clipX0 = 0, clipY0 = 0, clipX1 = 1023, clipY1 = 511;
    uint16_t boundX0 = 0, boundY0 = 0, boundX1 = 1023, boundY1 = 511;
    bool hasTightBounds = false;
    uint32_t psoKey = 0;        // Function constant bitmask
    uint8_t fragPath = kFragProgrammable;
    uint8_t texFilter = 0;
    uint8_t texDepth = 0;
    bool texWindow = false;
    bool alphaTest = true;
    int surfaceIndex = 0;
    int feedbackSurfaceIndex = -1;
    bool hasPgxpZ = false;
    PSXDrawUniforms uniforms{};
    MetalHdImage* hdImage = nullptr; // Owned +1 ref released after encoding
};

// ============================================================================
// Core Metal RHI Singleton State
// ============================================================================

struct MetalRHIState {
    bool initialized = false;
    bool open = false;
    bool a1bgr5Renderable = false;

    id<MTLDevice> device = nil;
    BeetleMetal::MetalRuntime rt;
    id<MTLLibrary> library = nil;
    id<MTLBinaryArchive> binaryArchive = nil;
    NSString* archivePath = nil;
    dispatch_semaphore_t slotSem[kMaxInFlight] = {nil, nil, nil};
    uint32_t ringIndex = 0;

    // Hardware-tiled MTLStorageModePrivate 1024x512 R16Uint VRAM + CPU shadow + per-frame staging ring
    std::vector<uint16_t> vramShadow;
    id<MTLTexture> vram16Tex = nil;
    id<MTLTexture> vramCopyScratchTex = nil; // 1 MiB Private R16Uint scratch for 0-stall overlap GP0(80h) & masked GP0(A0h)
    id<MTLBuffer> vramUploadRing[kMaxInFlight] = {nil, nil, nil};
    uint32_t vramUploadCursor = 0;
    id<MTLBuffer> vramReadbackBuf = nil;
    std::vector<PendingVramBlit> pendingVramBlits;
    double frameMidGpuMs = 0.0;

    // Exact 16x16 FBAtlas provenance & O(1) 64x64 tile / 64x1 CLUT-chunk version counters
    // gpuResolvedBlocks tracks blocks where GPU vram16Tex is newer than CPU vramShadow.
    // Chunking CLUT versions by X (16 x 64-word chunks/row) prevents GP0(02h) framebuffer
    // clears at x=0..639 from invalidating untouched CLUTs at x>=320/512/640 every frame!
    BlockMask gpuResolvedBlocks{};
    uint32_t tileVersion[128] = {};          // 16 cols (64 px) x 8 rows (64 px)
    uint32_t clutChunkVersion[512][16] = {}; // 512 rows x 16 horizontal 64-word chunks
    uint64_t vramWriteGen = 1;

    // Triple-buffered persistent shared vertex ring
    id<MTLBuffer> vertexRing[kMaxInFlight] = {nil, nil, nil};
    uint32_t vertexRingCursor = 0;

    // Reusable samplers, fallback 1x1 texture, depth states, cross-format blit PSOs
    id<MTLSamplerState> linearSampler = nil;
    id<MTLSamplerState> nearestSampler = nil;
    id<MTLTexture> dummyTex = nil;
    id<MTLDepthStencilState> depthAlwaysWrite = nil;
    id<MTLDepthStencilState> depthLessEqualWrite = nil;

    // Compute PSOs
    id<MTLComputePipelineState> resolveToVram16Pso = nil;
    id<MTLComputePipelineState> vramCopyPso = nil;
    id<MTLComputePipelineState> scanoutComposePso = nil;
    id<MTLComputePipelineState> preFilterBakePso = nil;

    // Lazy 4x pre-filtered SABR/xBR/xBRZ GPU texture atlas cache (88 MiB, allocated only when active)
    id<MTLTexture> preFilterAtlasTex = nil;
    PreFilterSlot preFilterSlots[kPreFilterTotalSlots];
    uint8_t preFilterPageMode[kPreFilterTotalPages] = {};
    int16_t preFilterHash[kPreFilterHashSize] = {};
    uint32_t preFilterTier1Count = 0;
    uint32_t preFilterTier2Count = 0;
    uint32_t preFilterBatchEpoch = 1;
    std::vector<PSXPreFilterBakeParams> pendingPreFilterBakes;

    // Cached render PSOs + lock-free emulation-thread fast cache + cross-format blit PSOs
    std::mutex psoMutex;
    NSMutableDictionary<NSNumber*, id<MTLRenderPipelineState>>* renderPsos = nil;
    NSMutableDictionary<NSNumber*, id<MTLRenderPipelineState>>* blitPsos = nil;
    PsoFastSlot psoFastCache[kPsoFastCacheSize];
    std::atomic<uint32_t> psoCachedCount{0};
    std::atomic<uint32_t> psoAsyncPending{0};

    // High-res surface pool + recycled pool + scanout presentation texture
    MetalVramSurface surfaces[kMaxSurfaces];
    RecycledSurfaceTex recycledPool[kMaxRecycledTex];
    int lastClipSurfIdx = -1;
    uint16_t lastClipX0 = 0, lastClipY0 = 0, lastClipX1 = 0, lastClipY1 = 0;
    int lastDispSurfIdx = -1;
    id<MTLTexture> scanoutTex = nil;
    uint32_t scanoutW = 0;
    uint32_t scanoutH = 0;
    MTLPixelFormat scanoutFmt = MTLPixelFormatInvalid;
    bool scanoutValid = false;
    uint64_t scanoutLastUsedFrame = 0;
    uint32_t scanoutDispX = 0, scanoutDispY = 0, scanoutDispW = 0, scanoutDispH = 0;
    uint32_t scanoutActX = 0, scanoutActY = 0, scanoutActW = 0, scanoutActH = 0;
    uint32_t scanoutFlags = 0;
    int scanoutSurfIdx = -1;
    id<MTLTexture> swUploadTex = nil;
    uint32_t swW = 0, swH = 0;
    bool frameSlotAcquired = false;
    bool deferredBackbufferSlot = false;
    uint32_t deferredBackbufferVblanks = 0;
    std::vector<uint16_t> copyScratch;

    // Presentation engine
    std::unique_ptr<BeetleMetal::MetalPresenter> presenter;
    CAMetalLayer* pendingMainLayer = nil;
    CAMetalLayer* pendingExtLayer = nil;
    uint32_t pendingSurfaceW = 1, pendingSurfaceH = 1;
    NeoBeetleMetalSlangHookFn pendingSlangHook = nullptr;
    void* pendingSlangUserData = nullptr;

    // Configuration (protected by mutex for live UI updates)
    std::mutex configMutex;
    NeoBeetleMetalGraphicsConfig cfg{};
    bool configApplied = false;
    std::string cacheDir;
    std::string savesDir;
    std::string romPath;
    std::string logPath;
    FILE* logFile = nullptr;
    bool hdPackPresent = false;
    bool texTrackerSyncedOnce = false;
    std::atomic<bool> pendingTrackerConfig{false};
    std::atomic<bool> pendingTrackerReload{false};
    std::atomic<bool> pendingPoolFlush{false};
    std::atomic<uint32_t> pendingMemoryPressure{0};

    // PS1 GPU register mirror
    uint16_t clipX0 = 0, clipY0 = 0, clipX1 = 1023, clipY1 = 511;
    int16_t drawOffX = 0, drawOffY = 0;
    uint8_t twMaskX = 0xFF, twMaskY = 0xFF, twOrX = 0, twOrY = 0;
    uint32_t maskSetOR = 0, maskEvalAND = 0;
    uint32_t dispVramX = 0, dispVramY = 0;
    uint16_t horizStart = 0x260, horizEnd = 0xC60;
    uint16_t vertStart = 0x10, vertEnd = 0x100;
    bool disp24bpp = false;
    bool dispPal = false;
    bool disp480i = false;
    int dispWidthMode = WIDTH_MODE_320;
    bool displayEnabled = false;
    bool fieldOdd = false;

    // Lot 12/30: Per-CLUT-row 3-bit classification cache + 2-way 2048-entry UV-box cache
    uint8_t clutRowFlags[512][64];
    bool clutRowValid[512][64];
    TexClassCacheEntry texClassCache[kTexClassCacheSize];
    uint8_t texClassCacheVictim[kTexClassCacheSets] = {};

    // Per-frame draw batch queue + 16x16 block bitmask + 16x1 scanline bitmask + exact VRAM read rects for WAR
    static constexpr uint32_t kMaxBatchReadRects = 512u;
    std::vector<MetalDrawBatch> batches;
    bool batchReadsVram = false;
    BlockMask batchReadBlocks{};
    uint64_t batchReadRow16x1[kVramH] = {};
    VramRect batchReadRects[kMaxBatchReadRects]{};
    uint32_t batchReadRectCount = 0;
    bool batchReadRectsOverflow = false;
    bool frameMutated = false;
    uint64_t surfaceTexGen = 1;
    std::atomic<uint64_t> presentConfigGen{1};
    // Exact identity of the last visibly presented frame: prevents leaky page-flip flags
    // and hidden-backbuffer draws from re-presenting unchanged frontbuffers on 25/30 FPS games.
    bool lastVisValid = false;
    bool lastVisDisplayEnabled = false;
    bool lastVisDirect = false;
    int lastVisSurfIdx = -1;
    uint64_t lastVisTexGen = 0;
    uint64_t lastVisSurfWriteGen = 0;
    uint64_t lastVisVramWriteGen = 0;
    uint64_t lastVisConfigGen = 0;
    uint32_t lastVisDispX = 0, lastVisDispY = 0, lastVisDispW = 0, lastVisDispH = 0;
    uint32_t lastVisActX0 = 0, lastVisActY0 = 0, lastVisActX1 = 0, lastVisActY1 = 0;
    uint32_t lastVisSurfX = 0, lastVisSurfY = 0, lastVisSurfW = 0, lastVisSurfH = 0;
    uint16_t lastVisHorizStart = 0, lastVisHorizEnd = 0, lastVisVertStart = 0, lastVisVertEnd = 0;
    bool lastVis24bpp = false, lastVisPal = false, lastVis480i = false, lastVisBobDeint = false;
    uint64_t frameCounter = 0;
    uint32_t frameDrawCalls = 0;
    uint32_t frameVertices = 0;
    uint32_t frameRenderPasses = 0;
    uint32_t frameVramUploads = 0;
    uint32_t frameVramCopies = 0;
    uint32_t totalReadbacks = 0;
    uint32_t totalReadbacksSkipped = 0;

    // HD Texture Tracker (Beetle rhi_tt.c!)
#ifdef TEXTURE_DUMPING_ENABLED
    TextureTracker* texTracker = nullptr;
    MetalHdImage* defaultHdImg = nullptr;
    uint32_t hdActiveCount = 0;
    uint32_t hdDumpedCount = 0;
#endif

    // Real GPU timing & LiveDebug metrics window
    std::mutex metricsMutex;
    std::atomic<double> lastGpuMs{0.0};
    std::atomic<double> lastPresentedGpuMs{0.0};
    std::atomic<double> lastUnpresentedGpuMs{0.0};
    double lastGpuWaitMs = 0.0;
    double cycleGpuWaitMs = 0.0;
    double lastCpuMs = 0.0;
    double hostTargetFps = 59.94;
    double frametimes[120] = {0};
    uint32_t ftCursor = 0;
    uint32_t ftCount = 0;
    uint64_t winStartMs = 0;
    uint32_t winCoreFrames = 0;
    uint32_t winNativeFrames = 0;
    uint32_t winPresentedFrames = 0;
    uint32_t winDuplicatedFrames = 0;
    uint32_t winInterpolatedFrames = 0;
    NeoBeetleMetalMetrics latestMetrics{};

    // LiveDebug session identity, controller summary, CPU/GPU phase timers & per-reason sync stats
    std::string sessionId = "bm0";
    std::string coreVersionShort = "1.0-metal";
    std::string discSerial = "unknown";
    std::string gameTitle;
    uint32_t discCompatFlags = 0;
    std::string p1Summary = "auto";
    std::string p2Summary = "auto";
    uint32_t padErrorsTotal = 0;
    SyncReasonBucket syncBuckets[(size_t)MetalSyncReason::Count];
    double winCpuMsSum = 0.0;
    double winLightrecMsSum = 0.0;
    double winInterpMsSum = 0.0;
    double winCdReadMsSum = 0.0;
    uint32_t winInterpFallbacks = 0;
    uint32_t winCdSectors = 0;
    int lastJitStatus = 0;
    uint64_t winRhiCmdNs = 0;
    uint64_t winTexClassNs = 0;
    uint64_t winEncodeNs = 0;
    uint64_t winSyncWaitNs = 0;
    uint64_t winNextDrawNs = 0;
    double winNextDrawMaxMs = 0.0;
    uint32_t winNextDrawCount = 0;
    double winAsyncNdMs = 0.0;
    double winAsyncNdMaxMs = 0.0;
    uint32_t winAsyncNdCount = 0;
    double winAsyncPresGpuMsSum = 0.0;
    uint32_t winAsyncPresGpuSamples = 0;
    uint64_t winPresEncNs = 0;
    uint64_t winCommitNs = 0;
    uint64_t winFinOtherNs = 0;
    uint64_t winFinTotalNs = 0;
    uint64_t winVerticesSum = 0;
    uint32_t winDirectPresentFrames = 0;
    uint32_t winScanoutComposeFrames = 0;

    /* TEMP PROBE Seg51 - remove after next capture */
    struct ThrCpuSample {
        uint64_t tid = 0;
        uint64_t userUs = 0;
        uint64_t sysUs = 0;
        char name[32] = {0};
    };
    std::vector<ThrCpuSample> prevThrSamples;
    uint64_t winLrExecNs = 0;
    uint64_t winLrEvNs = 0;
    uint32_t winLrExecCalls = 0;
    uint32_t winLrDmaInvCnt = 0;
    uint64_t winLrDmaInvBytes = 0;
    uint32_t lastLrPgxpModes = 0;
    uint32_t lastLrInvMode = 0;
    uint64_t winLrCodeInvNs = 0;
    uint32_t winLrCodeInvCnt = 0;
    uint64_t winLrCodeInvBytes = 0;
    uint64_t winLrFirstPassNs = 0;
    uint32_t winLrFirstPassCnt = 0;
    uint32_t winLrPrecompileCnt = 0;
    uint32_t winLrEmitCnt = 0;
    uint64_t winLrEmitBytes = 0;
    uint64_t winLrWorkerCompileNs = 0;
    uint32_t winLrInstallCnt = 0;
    uint32_t winLrRwCnt = 0;
    uint32_t winLrRwTagCnt = 0;
    uint32_t winLrSpgpSlowCnt = 0;
    uint32_t winLrInvAllCnt = 0;
    void ResetLrProbeWindow() {
        winLrExecNs = 0;
        winLrEvNs = 0;
        winLrExecCalls = 0;
        winLrDmaInvCnt = 0;
        winLrDmaInvBytes = 0;
        winLrCodeInvNs = 0;
        winLrCodeInvCnt = 0;
        winLrCodeInvBytes = 0;
        winLrFirstPassNs = 0;
        winLrFirstPassCnt = 0;
        winLrPrecompileCnt = 0;
        winLrEmitCnt = 0;
        winLrEmitBytes = 0;
        winLrWorkerCompileNs = 0;
        winLrInstallCnt = 0;
        winLrRwCnt = 0;
        winLrRwTagCnt = 0;
        winLrSpgpSlowCnt = 0;
        winLrInvAllCnt = 0;
    }
};

/* TEMP PROBE Seg51 - remove after next capture */
static void SampleTopThreadsCpuMs(std::vector<MetalRHIState::ThrCpuSample>& prev,
                                  char* outBuf, size_t outCap) {
    if (!outBuf || outCap == 0) return;
    outBuf[0] = '\0';
    thread_act_array_t threads = nullptr;
    mach_msg_type_number_t count = 0;
    if (task_threads(mach_task_self(), &threads, &count) != KERN_SUCCESS || !threads) {
        return;
    }
    struct ThrDelta {
        double totMs;
        double userMs;
        double sysMs;
        char name[32];
    };
    std::vector<MetalRHIState::ThrCpuSample> cur;
    cur.reserve(count);
    std::vector<ThrDelta> deltas;
    deltas.reserve(count);
    for (mach_msg_type_number_t i = 0; i < count; ++i) {
        thread_t t = threads[i];
        thread_identifier_info_data_t idInfo{};
        mach_msg_type_number_t idCount = THREAD_IDENTIFIER_INFO_COUNT;
        const bool hasId = (thread_info(t, THREAD_IDENTIFIER_INFO, (thread_info_t)&idInfo, &idCount) == KERN_SUCCESS);
        thread_basic_info_data_t basic{};
        mach_msg_type_number_t bCount = THREAD_BASIC_INFO_COUNT;
        const bool hasBasic = (thread_info(t, THREAD_BASIC_INFO, (thread_info_t)&basic, &bCount) == KERN_SUCCESS);
        thread_extended_info_data_t ext{};
        mach_msg_type_number_t eCount = THREAD_EXTENDED_INFO_COUNT;
        const bool hasExt = (thread_info(t, THREAD_EXTENDED_INFO, (thread_info_t)&ext, &eCount) == KERN_SUCCESS);
        mach_port_deallocate(mach_task_self(), t);
        if (!hasId || !hasBasic) continue;
        MetalRHIState::ThrCpuSample s{};
        s.tid = idInfo.thread_id;
        s.userUs = uint64_t(basic.user_time.seconds) * 1000000ull + uint64_t(basic.user_time.microseconds);
        s.sysUs  = uint64_t(basic.system_time.seconds) * 1000000ull + uint64_t(basic.system_time.microseconds);
        if (hasExt && ext.pth_name[0] != '\0') {
            std::snprintf(s.name, sizeof(s.name), "%s", ext.pth_name);
            for (char* p = s.name; *p; ++p) {
                if (*p == ' ' || *p == ',' || *p == ':' || *p == '[' || *p == ']') *p = '_';
            }
        } else {
            std::snprintf(s.name, sizeof(s.name), "t%llx", (unsigned long long)(s.tid & 0xFFFFull));
        }
        for (const auto& p : prev) {
            if (p.tid == s.tid) {
                const uint64_t du = (s.userUs >= p.userUs) ? (s.userUs - p.userUs) : 0ull;
                const uint64_t ds = (s.sysUs >= p.sysUs) ? (s.sysUs - p.sysUs) : 0ull;
                if (du + ds >= 1000ull) {
                    ThrDelta d{};
                    d.userMs = double(du) * 1e-3;
                    d.sysMs = double(ds) * 1e-3;
                    d.totMs = d.userMs + d.sysMs;
                    std::snprintf(d.name, sizeof(d.name), "%s", s.name);
                    deltas.push_back(d);
                }
                break;
            }
        }
        cur.push_back(s);
    }
    vm_deallocate(mach_task_self(), (vm_address_t)threads, count * sizeof(thread_act_t));
    prev.swap(cur);
    std::sort(deltas.begin(), deltas.end(), [](const ThrDelta& a, const ThrDelta& b) {
        return a.totMs > b.totMs;
    });
    size_t pos = 0;
    const size_t n = std::min<size_t>(deltas.size(), 4u);
    for (size_t i = 0; i < n && pos < outCap; ++i) {
        const int w = std::snprintf(
            outBuf + pos, outCap - pos, "%s%s:%.0f+%.0f",
            (i == 0) ? "" : ",", deltas[i].name, deltas[i].userMs, deltas[i].sysMs);
        if (w <= 0) break;
        pos += (size_t)std::min<int>(w, int(outCap - pos));
    }
}

static MetalRHIState gMtl;

static void InitDefaultConfig(NeoBeetleMetalGraphicsConfig& c) {
    std::memset(&c, 0, sizeof(c));
    c.struct_size = sizeof(c);
    c.renderer_mode = NEO_PS1_RENDERER_METAL;
    c.resolution_scale_x100 = 400; // Migration in Dart restores Beetle HW 16x unless explicitly changed
    c.dither_mode = NEO_PS1_DITHER_NATIVE;
    c.deinterlace_mode = 0;
    c.crop_overscan = 2; // Smart crop
    c.aspect_mode = NEO_PS1_ASPECT_AUTO_4_3;
    c.mdec_yuv_filter = 1;
    c.memoryless_depth = 1;
    c.pgxp_mode = NEO_PS1_PGXP_MEMORY;
    c.pgxp_perspective_tex = 1;
    c.async_pso = 1;
    c.texture_filter = NEO_PS1_TEXFILTER_NEAREST;
    c.post_filter = NEO_PS1_POST_NONE;
    c.sharpness = 0.25f;
    c.smaa_preset = NEO_PS1_SMAA_OFF;
    c.smaa_edge_threshold = 0.10f;
    c.metalfx_spatial = 0;
    c.frame_interp_mode = NEO_PS1_FI_OFF;
    c.frame_interp_target_hz = 60;
    c.hdr_enabled = 0;
    c.hdr_peak_nits = 1000.0f;
    c.hdr_paper_white_nits = 200.0f;
    c.saturation = 1.0f;
    c.contrast = 1.0f;
    c.gamma = 1.0f;
    c.bloom_radius = 1.5f;
    c.vignette_radius = 0.75f;
    c.hd_textures_enabled = 1;
    c.hd_ram_budget_mb = 512;
    c.hd_vram_budget_mb = 512;
    c.cpu_overclock_pct = 100;
    c.cd_speedup = 1;
    c.show_hud = 1;
}

static void BumpVramVersions(uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    if (!w || !h) return;
    const uint32_t px0 = (x & 1023u) >> 6;
    const uint32_t ty0 = (y & 511u) >> 6;
    const uint32_t pxCount = std::min(16u, ((x & 63u) + w + 63u) >> 6);
    const uint32_t tyCount = std::min(8u, ((y & 63u) + h + 63u) >> 6);
    for (uint32_t dy = 0; dy < tyCount; ++dy) {
        const uint32_t rowBase = ((ty0 + dy) & 7u) << 4;
        for (uint32_t dx = 0; dx < pxCount; ++dx) {
            gMtl.tileVersion[rowBase | ((px0 + dx) & 15u)]++;
        }
    }
    const uint32_t rows = std::min(kVramH, h);
    for (uint32_t dy = 0; dy < rows; ++dy) {
        uint32_t* rowVer = gMtl.clutChunkVersion[(y + dy) & 511u];
        for (uint32_t dx = 0; dx < pxCount; ++dx) {
            rowVer[(px0 + dx) & 15u]++;
        }
    }
}

static uint32_t HashSampledVramVersions(uint16_t pageX, uint16_t pageY,
                                        uint16_t clutX, uint16_t clutY,
                                        uint32_t u0, uint32_t v0,
                                        uint32_t u1, uint32_t v1,
                                        uint8_t depthShift) {
    const uint32_t shift = (depthShift == 2u) ? 2u : ((depthShift == 1u) ? 1u : 0u);
    const uint32_t vx0 = pageX + (u0 >> shift);
    const uint32_t vw = std::max(1u, (u1 >> shift) - (u0 >> shift) + 1u);
    const uint32_t vy0 = pageY + v0;
    const uint32_t vh = std::max(1u, v1 - v0 + 1u);
    const uint32_t px0 = (vx0 & 1023u) >> 6;
    const uint32_t ty0 = (vy0 & 511u) >> 6;
    const uint32_t pxCount = std::min(16u, ((vx0 & 63u) + vw + 63u) >> 6);
    const uint32_t tyCount = std::min(8u, ((vy0 & 63u) + vh + 63u) >> 6);
    uint32_t h = 2166136261u;
    for (uint32_t dy = 0; dy < tyCount; ++dy) {
        const uint32_t rowBase = ((ty0 + dy) & 7u) << 4;
        for (uint32_t dx = 0; dx < pxCount; ++dx) {
            h ^= gMtl.tileVersion[rowBase | ((px0 + dx) & 15u)];
            h *= 16777619u;
        }
    }
    if (depthShift == 2u || depthShift == 1u) {
        const uint32_t cw = (depthShift == 2u) ? 16u : 256u;
        const uint32_t cx0 = (clutX & 1023u) >> 6;
        const uint32_t cxCount = std::min(16u, ((clutX & 63u) + cw + 63u) >> 6);
        const uint32_t* rowVer = gMtl.clutChunkVersion[clutY & 511u];
        for (uint32_t dx = 0; dx < cxCount; ++dx) {
            h ^= rowVer[(cx0 + dx) & 15u];
            h *= 16777619u;
        }
    }
    return h;
}

// ============================================================================
// Bundle default.metallib Loader & Persistent MTLBinaryArchive v3
// ============================================================================

static id<MTLLibrary> LoadCoreMetallib(id<MTLDevice> dev) {
    Dl_info dl{};
    if (dladdr((const void*)&LoadCoreMetallib, &dl) && dl.dli_fname) {
        NSString* binPath = [NSString stringWithUTF8String:dl.dli_fname];
        NSString* fwDir = [binPath stringByDeletingLastPathComponent];
        NSString* mlPath = [fwDir stringByAppendingPathComponent:@"default.metallib"];
        if ([[NSFileManager defaultManager] isReadableFileAtPath:mlPath]) {
            NSError* err = nil;
            NSURL* url = [NSURL fileURLWithPath:mlPath];
            id<MTLLibrary> lib = [dev newLibraryWithURL:url error:&err];
            if (lib) return lib;
        }
    }
    return [dev newDefaultLibrary];
}

static void OpenBinaryArchive() {
    if (!gMtl.device || gMtl.cacheDir.empty()) return;
    NSString* dir = [NSString stringWithUTF8String:gMtl.cacheDir.c_str()];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    gMtl.archivePath = [dir stringByAppendingPathComponent:
        gMtl.rt.IsMetal4Active() ? @"beetle_metal4_pso_v5.metallib" : @"beetle_metal_pso_v4.metallib"];
    MTLBinaryArchiveDescriptor* desc = [MTLBinaryArchiveDescriptor new];
    if ([[NSFileManager defaultManager] isReadableFileAtPath:gMtl.archivePath]) {
        desc.url = [NSURL fileURLWithPath:gMtl.archivePath];
    }
    NSError* err = nil;
    gMtl.binaryArchive = [gMtl.device newBinaryArchiveWithDescriptor:desc error:&err];
    if (!gMtl.binaryArchive && desc.url != nil) {
        desc.url = nil;
        gMtl.binaryArchive = [gMtl.device newBinaryArchiveWithDescriptor:desc error:&err];
    }
}

static void SaveBinaryArchive() {
    if (!gMtl.binaryArchive || !gMtl.archivePath) return;
    NSError* err = nil;
    [gMtl.binaryArchive serializeToURL:[NSURL fileURLWithPath:gMtl.archivePath] error:&err];
}

// ============================================================================
// Render Pipeline Cache (Compile-Time Specialized + Guaranteed Non-Dropping Fallback)
// ============================================================================

static uint64_t MakePsoMapKey(uint32_t psoKey, uint8_t fragPath, uint8_t texFilter,
                              uint8_t texDepth, bool texWindow, bool target5551,
                              bool alphaTest, bool hasDepth, MTLPixelFormat fmt) {
    const bool textured       = (psoKey & (1u << 0)) != 0;
    const bool prefilterAtlas = textured && ((psoKey & (1u << 6)) != 0);
    const uint64_t cFilter = (textured && !prefilterAtlas) ? uint64_t(texFilter & 7u) : 0ull;
    const uint64_t cDepth  = (textured && !prefilterAtlas) ? uint64_t(texDepth & 3u) : 0ull;
    const uint64_t cTw     = (textured && !prefilterAtlas && texWindow) ? 1ull : 0ull;
    const uint64_t cAlpha  = (textured && alphaTest && fragPath != kFragEarlyZ) ? 1ull : 0ull;
    const uint64_t c5551   = target5551 ? 1ull : 0ull;
    return (uint64_t(psoKey & 0x7Fu) << 28) |
           (uint64_t(fragPath & 3u) << 26) |
           (cFilter << 23) |
           (cDepth << 21) |
           (cTw << 20) |
           (c5551 << 19) |
           (cAlpha << 18) |
           (hasDepth ? (1ull << 17) : 0ull) |
           (uint64_t(fmt) & 0x1FFFFull);
}

static id<MTLRenderPipelineState> BuildRenderPSOInternal(uint32_t psoKey, uint8_t fragPath,
                                                         uint8_t texFilter, uint8_t texDepth,
                                                         bool texWindow, bool target5551,
                                                         bool alphaTest, bool hasDepth,
                                                         MTLPixelFormat fmt, bool useArchive) {
    MTLFunctionConstantValues* fcv = [MTLFunctionConstantValues new];
    bool textured       = (psoKey & (1u << 0)) != 0;
    bool maskTest       = (psoKey & (1u << 1)) != 0;
    bool semiTrans      = (psoKey & (1u << 2)) != 0;
    bool dither         = (psoKey & (1u << 3)) != 0;
    bool hdTex          = (psoKey & (1u << 4)) != 0;
    bool fbFeedback     = (psoKey & (1u << 5)) != 0;
    bool prefilterAtlas = textured && ((psoKey & (1u << 6)) != 0);
    uint8_t cFilter = (textured && !prefilterAtlas) ? (texFilter & 7u) : 0u;
    uint8_t cDepth  = (textured && !prefilterAtlas) ? (texDepth & 3u) : 0u;
    bool cTw        = textured && !prefilterAtlas && texWindow;
    bool c5551      = target5551;
    bool cAlpha     = textured && alphaTest && (fragPath != kFragEarlyZ);

    [fcv setConstantValue:&textured       type:MTLDataTypeBool  atIndex:PSX_FC_TEXTURED];
    [fcv setConstantValue:&maskTest       type:MTLDataTypeBool  atIndex:PSX_FC_MASK_TEST];
    [fcv setConstantValue:&semiTrans      type:MTLDataTypeBool  atIndex:PSX_FC_SEMI_TRANS];
    [fcv setConstantValue:&dither         type:MTLDataTypeBool  atIndex:PSX_FC_DITHER];
    [fcv setConstantValue:&hdTex          type:MTLDataTypeBool  atIndex:PSX_FC_HD_TEXTURE];
    [fcv setConstantValue:&fbFeedback     type:MTLDataTypeBool  atIndex:PSX_FC_FB_FEEDBACK];
    [fcv setConstantValue:&cFilter        type:MTLDataTypeUChar atIndex:PSX_FC_TEX_FILTER];
    [fcv setConstantValue:&cDepth         type:MTLDataTypeUChar atIndex:PSX_FC_TEX_DEPTH];
    [fcv setConstantValue:&cTw            type:MTLDataTypeBool  atIndex:PSX_FC_TEX_WINDOW];
    [fcv setConstantValue:&c5551          type:MTLDataTypeBool  atIndex:PSX_FC_TARGET_5551];
    [fcv setConstantValue:&cAlpha         type:MTLDataTypeBool  atIndex:PSX_FC_ALPHA_TEST];
    [fcv setConstantValue:&prefilterAtlas type:MTLDataTypeBool  atIndex:PSX_FC_PREFILTER_ATLAS];

    NSError* err = nil;
    id<MTLFunction> vf = [gMtl.library newFunctionWithName:@"psx_vert_main"];
    NSString* fragName = (fragPath == kFragEarlyZ)
                             ? @"psx_frag_opaque_earlyz"
                             : ((fragPath == kFragPunchThrough) ? @"psx_frag_punchthrough"
                                                                : @"psx_frag_programmable");
    id<MTLFunction> ff = [gMtl.library newFunctionWithName:fragName constantValues:fcv error:&err];
    if (!vf || !ff) return nil;

    MTLRenderPipelineDescriptor* desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = vf;
    desc.fragmentFunction = ff;
    desc.colorAttachments[0].pixelFormat = fmt;
    desc.depthAttachmentPixelFormat = hasDepth ? MTLPixelFormatDepth32Float : MTLPixelFormatInvalid;
    if (useArchive && gMtl.binaryArchive) {
        desc.binaryArchives = @[ gMtl.binaryArchive ];
    }

    id<MTLRenderPipelineState> pso = [gMtl.device newRenderPipelineStateWithDescriptor:desc error:&err];
    if (pso && useArchive && gMtl.binaryArchive) {
        NSError* archErr = nil;
        [gMtl.binaryArchive addRenderPipelineFunctionsWithDescriptor:desc error:&archErr];
    }
    return pso;
}

static id<MTLRenderPipelineState> GetOrBuildRenderPSO(uint32_t psoKey, uint8_t fragPath,
                                                      uint8_t texFilter, uint8_t texDepth,
                                                      bool texWindow, bool alphaTest,
                                                      bool hasDepth, MTLPixelFormat fmt) {
    const bool target5551 = (fmt == MTLPixelFormatA1BGR5Unorm);
    const uint64_t mapKey = MakePsoMapKey(psoKey, fragPath, texFilter, texDepth,
                                          texWindow, target5551, alphaTest, hasDepth, fmt);
    {
        std::lock_guard<std::mutex> lock(gMtl.psoMutex);
        id<MTLRenderPipelineState> hit = gMtl.renderPsos[@(mapKey)];
        if (hit) return hit;
    }

    id<MTLRenderPipelineState> pso = BuildRenderPSOInternal(
        psoKey, fragPath, texFilter, texDepth, texWindow, target5551, alphaTest, hasDepth, fmt, true);
    if (!pso && gMtl.binaryArchive) {
        // Retry without binaryArchive if cached binary is stale/incompatible
        pso = BuildRenderPSOInternal(
            psoKey, fragPath, texFilter, texDepth, texWindow, target5551, alphaTest, hasDepth, fmt, false);
    }
    if (pso) {
        std::lock_guard<std::mutex> lock(gMtl.psoMutex);
        gMtl.renderPsos[@(mapKey)] = pso;
        gMtl.psoCachedCount.store((uint32_t)gMtl.renderPsos.count, std::memory_order_relaxed);
        return pso;
    }

    // Guaranteed universal fallback PSO (runtime depth=3, filter=7, full features)
    // so a pipeline creation failure NEVER silently drops primitives!
    const uint32_t fallbackPsoKey = 0x0Fu; // textured + mask + semi_trans + dither
    const uint64_t fbKey = MakePsoMapKey(fallbackPsoKey, kFragProgrammable, 7u, 3u,
                                         true, target5551, true, hasDepth, fmt);
    {
        std::lock_guard<std::mutex> lock(gMtl.psoMutex);
        id<MTLRenderPipelineState> hit = gMtl.renderPsos[@(fbKey)];
        if (hit) return hit;
    }
    id<MTLRenderPipelineState> fbPso = BuildRenderPSOInternal(
        fallbackPsoKey, kFragProgrammable, 7u, 3u, true, target5551, true, hasDepth, fmt, false);
    if (fbPso) {
        std::lock_guard<std::mutex> lock(gMtl.psoMutex);
        gMtl.renderPsos[@(fbKey)] = fbPso;
        gMtl.psoCachedCount.store((uint32_t)gMtl.renderPsos.count, std::memory_order_relaxed);
    }
    return fbPso;
}

static id<MTLRenderPipelineState> GetOrBuildBlitPSO(MTLPixelFormat dstFmt) {
    {
        std::lock_guard<std::mutex> lock(gMtl.psoMutex);
        id<MTLRenderPipelineState> hit = gMtl.blitPsos[@((NSUInteger)dstFmt)];
        if (hit) return hit;
    }
    id<MTLFunction> vf = [gMtl.library newFunctionWithName:@"psx_present_vert"];
    id<MTLFunction> ff = [gMtl.library newFunctionWithName:@"psx_present_grade_frag"];
    if (!vf || !ff) return nil;
    MTLRenderPipelineDescriptor* desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = vf;
    desc.fragmentFunction = ff;
    desc.colorAttachments[0].pixelFormat = dstFmt;
    NSError* err = nil;
    id<MTLRenderPipelineState> pso = [gMtl.device newRenderPipelineStateWithDescriptor:desc error:&err];
    if (pso) {
        std::lock_guard<std::mutex> lock(gMtl.psoMutex);
        gMtl.blitPsos[@((NSUInteger)dstFmt)] = pso;
    }
    return pso;
}

static void ProbeA1BGR5Support() {
    gMtl.a1bgr5Renderable = false;
    if (!gMtl.device || !gMtl.library) return;
    if (![gMtl.device supportsFamily:MTLGPUFamilyApple3]) return;

    MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatA1BGR5Unorm
                                                                                  width:4 height:4 mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> testTex = [gMtl.device newTextureWithDescriptor:td];
    if (!testTex) return;

    // Verify RenderTarget + ShaderRead + [[color(0)]] programmable blending PSO succeeds
    id<MTLRenderPipelineState> testPso = BuildRenderPSOInternal(
        0x0Du, kFragProgrammable, 0u, 2u, false, true, true, false, MTLPixelFormatA1BGR5Unorm, false);
    if (!testPso) return;

    gMtl.a1bgr5Renderable = true;
}

static void PrewarmCommonPSOsAsync(MTLPixelFormat fmt, bool hasDepth, uint8_t filter) {
    if (!gMtl.library || !gMtl.device) return;
    struct HotEntry { uint32_t key; uint8_t frag; uint8_t depth; bool alpha; };
    static const HotEntry kHot[] = {
        { 0x00, kFragEarlyZ,       0, false }, // Untextured opaque (Early-Z HSR)
        { 0x08, kFragEarlyZ,       0, false }, // Untextured opaque + dither (Early-Z HSR)
        { 0x01, kFragEarlyZ,       2, false }, // 4bpp textured opaque (Early-Z HSR)
        { 0x01, kFragEarlyZ,       1, false }, // 8bpp textured opaque (Early-Z HSR)
        { 0x01, kFragPunchThrough, 2, true  }, // 4bpp textured punch-through (NO [[color(0)]])
        { 0x01, kFragPunchThrough, 1, true  }, // 8bpp textured punch-through (NO [[color(0)]])
        { 0x09, kFragEarlyZ,       2, false }, // 4bpp opaque + dither (Early-Z HSR)
        { 0x09, kFragEarlyZ,       1, false }, // 8bpp opaque + dither (Early-Z HSR)
        { 0x09, kFragPunchThrough, 2, true  }, // 4bpp punch-through + dither
        { 0x09, kFragPunchThrough, 1, true  }, // 8bpp punch-through + dither
        { 0x04, kFragProgrammable, 0, false }, // Untextured semi-trans
        { 0x0C, kFragProgrammable, 0, false }, // Untextured semi-trans + dither
        { 0x05, kFragProgrammable, 2, true  }, // 4bpp semi-trans
        { 0x0D, kFragProgrammable, 2, true  }, // 4bpp semi-trans + dither
        { 0x0D, kFragProgrammable, 2, false }, // 4bpp semi-trans + dither (no discard)
        { 0x05, kFragProgrammable, 1, true  }, // 8bpp semi-trans
        { 0x0D, kFragProgrammable, 1, true  }, // 8bpp semi-trans + dither
        { 0x03, kFragProgrammable, 2, true  }, // 4bpp mask_test
        { 0x07, kFragProgrammable, 2, true  }, // 4bpp mask_test + semi-trans
        { 0x01, kFragEarlyZ,       0, false }, // 15bpp VRAM upload / opaque
    };
    gMtl.psoAsyncPending.fetch_add(1, std::memory_order_relaxed);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (const auto& item : kHot) {
            GetOrBuildRenderPSO(item.key, item.frag, filter, item.depth, false, item.alpha, hasDepth, fmt);
        }
        if (filter == NEO_PS1_TEXFILTER_SABR ||
            filter == NEO_PS1_TEXFILTER_XBR ||
            filter == NEO_PS1_TEXFILTER_XBRZ) {
            static const HotEntry kPreFilterHot[] = {
                { 0x41, kFragEarlyZ,       0, false },
                { 0x41, kFragPunchThrough, 0, true  },
                { 0x49, kFragEarlyZ,       0, false },
                { 0x49, kFragPunchThrough, 0, true  },
                { 0x45, kFragProgrammable, 0, true  },
                { 0x4D, kFragProgrammable, 0, true  },
                { 0x4D, kFragProgrammable, 0, false },
                { 0x43, kFragProgrammable, 0, true  },
                { 0x47, kFragProgrammable, 0, true  },
            };
            for (const auto& item : kPreFilterHot) {
                GetOrBuildRenderPSO(item.key, item.frag, 0u, 0u, false, item.alpha, hasDepth, fmt);
            }
        }
        // Also warm guaranteed universal fallback PSO
        GetOrBuildRenderPSO(0x0Fu, kFragProgrammable, 7u, 3u, true, true, hasDepth, fmt);
        SaveBinaryArchive();
        gMtl.psoAsyncPending.fetch_sub(1, std::memory_order_relaxed);
    });
}

// ============================================================================
// Beetle rhi_tt.c Metal GPU Backend Vtable (HD Texture Dump & Replace)
// ============================================================================

#ifdef TEXTURE_DUMPING_ENABLED

static TTGpuImage* MtlTTUploadLevels(void*, const LoadedLevels* levels) {
    if (!gMtl.device || !levels || levels->count <= 0) return nullptr;
    const LoadedImage& lvl0 = levels->levels[0];
    if (lvl0.width <= 0 || lvl0.height <= 0 || !lvl0.owned_data) return nullptr;

    MTLTextureDescriptor* desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                    width:(NSUInteger)lvl0.width
                                                                                   height:(NSUInteger)lvl0.height
                                                                                mipmapped:(levels->count > 1)];
    desc.mipmapLevelCount = (NSUInteger)levels->count;
    desc.storageMode = MTLStorageModeShared;
    desc.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> tex = [gMtl.device newTextureWithDescriptor:desc];
    if (!tex) return nullptr;
    gMtl.rt.TrackAllocation(tex);

    size_t totalBytes = 0;
    for (int i = 0; i < levels->count; ++i) {
        const LoadedImage& img = levels->levels[i];
        if (!img.owned_data || img.width <= 0 || img.height <= 0) break;
        const size_t rowBytes = size_t(img.width) * 4u;
        [tex replaceRegion:MTLRegionMake2D(0, 0, (NSUInteger)img.width, (NSUInteger)img.height)
               mipmapLevel:(NSUInteger)i
                 withBytes:img.owned_data
               bytesPerRow:rowBytes];
        totalBytes += rowBytes * size_t(img.height);
    }

    auto* handle = new MetalHdImage();
    handle->texture = tex;
    handle->width = (uint32_t)lvl0.width;
    handle->height = (uint32_t)lvl0.height;
    handle->vramBytes = totalBytes;
    gMtl.hdActiveCount++;
    return reinterpret_cast<TTGpuImage*>(handle);
}

static void MtlTTAddRef(void*, TTGpuImage* img) {
    if (!img) return;
    reinterpret_cast<MetalHdImage*>(img)->refCount.fetch_add(1, std::memory_order_relaxed);
}

static void MtlTTRelease(void*, TTGpuImage* img) {
    if (!img) return;
    auto* h = reinterpret_cast<MetalHdImage*>(img);
    if (h->refCount.fetch_sub(1, std::memory_order_acq_rel) == 1) {
        if (h->texture) gMtl.rt.RetireAllocation(h->texture);
        h->texture = nil;
        delete h;
        if (gMtl.hdActiveCount > 0) gMtl.hdActiveCount--;
    }
}

static unsigned MtlTTWidth(void*, TTGpuImage* img) {
    return img ? reinterpret_cast<MetalHdImage*>(img)->width : 0u;
}

static unsigned MtlTTHeight(void*, TTGpuImage* img) {
    return img ? reinterpret_cast<MetalHdImage*>(img)->height : 0u;
}

static size_t MtlTTVramBytes(void*, TTGpuImage* img) {
    return img ? reinterpret_cast<MetalHdImage*>(img)->vramBytes : 0u;
}

static void EnsureFrameSlotAcquired();

static TTGpuImage* MtlTTPageBegin(void*, TTGpuImage* reuse, int width, int height, int mipLevels) {
    if (!gMtl.device || width <= 0 || height <= 0) return nullptr;
    mipLevels = std::max(1, mipLevels);
    MetalHdImage* h = reinterpret_cast<MetalHdImage*>(reuse);
    if (!h || (int)h->width != width || (int)h->height != height) {
        MTLTextureDescriptor* desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                        width:(NSUInteger)width
                                                                                       height:(NSUInteger)height
                                                                                    mipmapped:(mipLevels > 1)];
        desc.mipmapLevelCount = (NSUInteger)mipLevels;
        desc.storageMode = MTLStorageModePrivate;
        desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        id<MTLTexture> tex = [gMtl.device newTextureWithDescriptor:desc];
        if (!tex) return nullptr;
        gMtl.rt.TrackAllocation(tex);
        h = new MetalHdImage();
        h->texture = tex;
        h->width = (uint32_t)width;
        h->height = (uint32_t)height;
        h->vramBytes = size_t(width) * size_t(height) * 4u * 4u / 3u;
    }
    if (!gMtl.frameSlotAcquired) {
        EnsureFrameSlotAcquired();
    }
    gMtl.rt.EncodeClearTexture(h->texture, MTLClearColorMake(0, 0, 0, 0), false);
    return reinterpret_cast<TTGpuImage*>(h);
}

static void MtlTTPageBlit(void*, TTGpuImage* page, TTGpuImage* src, const TTPageBlit* b) {
    if (!page || !src || !b || !gMtl.initialized) return;
    auto* dstH = reinterpret_cast<MetalHdImage*>(page);
    auto* srcH = reinterpret_cast<MetalHdImage*>(src);
    if (!dstH->texture || !srcH->texture) return;

    const uint32_t cw = std::min((uint32_t)std::max(1, b->dst_w),
                                 std::min(dstH->width - std::min(dstH->width, (uint32_t)std::max(0, b->dst_x)),
                                          srcH->width - std::min(srcH->width, (uint32_t)std::max(0, b->src_x))));
    const uint32_t ch = std::min((uint32_t)std::max(1, b->dst_h),
                                 std::min(dstH->height - std::min(dstH->height, (uint32_t)std::max(0, b->dst_y)),
                                          srcH->height - std::min(srcH->height, (uint32_t)std::max(0, b->src_y))));
    if (cw == 0 || ch == 0) return;

    if (!gMtl.frameSlotAcquired) {
        EnsureFrameSlotAcquired();
    }
    BeetleMetal::TexToTexCopyItem ci{};
    ci.srcX = (uint32_t)std::max(0, b->src_x);
    ci.srcY = (uint32_t)std::max(0, b->src_y);
    ci.dstX = (uint32_t)std::max(0, b->dst_x);
    ci.dstY = (uint32_t)std::max(0, b->dst_y);
    ci.w = cw;
    ci.h = ch;
    gMtl.rt.EncodeCopyTextureToTexture(srcH->texture, dstH->texture, &ci, 1u);
}

static void MtlTTPageEnd(void*, TTGpuImage* page) {
    if (!page || !gMtl.initialized) return;
    auto* h = reinterpret_cast<MetalHdImage*>(page);
    if (h->texture && h->texture.mipmapLevelCount > 1) {
        if (!gMtl.frameSlotAcquired) {
            EnsureFrameSlotAcquired();
        }
        gMtl.rt.EncodeGenerateMipmaps(h->texture);
    }
}

static std::string ExtractRomStem(const std::string& path) {
    if (path.empty()) return "";
    const size_t slash = path.find_last_of("/\\");
    std::string base = (slash == std::string::npos) ? path : path.substr(slash + 1u);
    const size_t dot = base.find_last_of('.');
    if (dot != std::string::npos && dot > 0u) {
        base.resize(dot);
    }
    return base;
}

static std::string ParentDirPath(const std::string& path) {
    if (path.empty()) return "";
    size_t end = path.size();
    while (end > 1u && (path[end - 1u] == '/' || path[end - 1u] == '\\')) {
        --end;
    }
    const size_t slash = path.find_last_of("/\\", end - 1u);
    return (slash == std::string::npos) ? "" : path.substr(0u, slash);
}

static bool IsHdTextureImageFilename(NSString* name) {
    if (!name || name.length == 0 || [name hasPrefix:@"."]) return false;
    NSString* ext = name.pathExtension.lowercaseString;
    if (ext.length == 0) return false;
    return [ext isEqualToString:@"png"] || [ext isEqualToString:@"dds"] ||
           [ext isEqualToString:@"ktx"] || [ext isEqualToString:@"webp"] ||
           [ext isEqualToString:@"jpg"] || [ext isEqualToString:@"jpeg"] ||
           [ext isEqualToString:@"bmp"] || [ext isEqualToString:@"tga"];
}

static bool DirHasHdTextureImages(NSString* dirPath, int maxDepth = 2) {
    if (!dirPath || dirPath.length == 0 || maxDepth < 0) return false;
    NSFileManager* fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:dirPath isDirectory:&isDir] || !isDir) return false;
    NSArray<NSString*>* items = [fm contentsOfDirectoryAtPath:dirPath error:nil];
    for (NSString* name in items) {
        if (name.length == 0 || [name hasPrefix:@"."]) continue;
        NSString* child = [dirPath stringByAppendingPathComponent:name];
        BOOL childDir = NO;
        if ([fm fileExistsAtPath:child isDirectory:&childDir]) {
            if (!childDir) {
                if (IsHdTextureImageFilename(name)) return true;
            } else if (maxDepth > 0 && DirHasHdTextureImages(child, maxDepth - 1)) {
                return true;
            }
        }
    }
    return false;
}

static void ProbeHdTexturePackPresent() {
    bool found = false;
    const std::string stem = ExtractRomStem(gMtl.romPath);
    const std::string romDir = ParentDirPath(gMtl.romPath);
    const std::string savesParent = ParentDirPath(gMtl.savesDir);

    auto checkDir = [&](const std::string& dir) {
        if (found || dir.empty()) return;
        NSString* ns = [NSString stringWithUTF8String:dir.c_str()];
        if (DirHasHdTextureImages(ns)) found = true;
    };

    if (!gMtl.savesDir.empty()) {
        if (!stem.empty()) {
            checkDir(gMtl.savesDir + "/" + stem + "-texture-replacements");
            checkDir(gMtl.savesDir + "/" + stem + "-texture-replacements-pages");
        }
        checkDir(gMtl.savesDir + "/texture-replacements");
        checkDir(gMtl.savesDir + "/texture-replacements-pages");
    }
    if (!savesParent.empty() && !stem.empty()) {
        checkDir(savesParent + "/Beetle PSX HW/" + stem + "-texture-replacements");
        checkDir(savesParent + "/Beetle PSX HW/" + stem + "-texture-replacements-pages");
    }
    if (!romDir.empty() && !stem.empty()) {
        checkDir(romDir + "/" + stem + "-texture-replacements");
        checkDir(romDir + "/" + stem + "-texture-replacements-pages");
    }
    gMtl.hdPackPresent = found;
}

static inline bool ShouldRunTextureTracker() {
    return gMtl.texTracker != nullptr &&
           (gMtl.cfg.hd_dump_enabled != 0 ||
            (gMtl.cfg.hd_textures_enabled != 0 && gMtl.hdPackPresent));
}

static void EnsureTextureTrackerSyncedIfActive() {
    if (!ShouldRunTextureTracker() || gMtl.texTrackerSyncedOnce || gMtl.vramShadow.empty()) return;
    texture_tracker_upload(gMtl.texTracker, make_rect(0, 0, kVramW, kVramH), gMtl.vramShadow.data());
    gMtl.texTrackerSyncedOnce = true;
}

static void SyncTextureTrackerOnEmuThread(bool reloadFromDisk) {
    NeoBeetleMetalGraphicsConfig cfgSnap{};
    {
        std::lock_guard<std::mutex> lock(gMtl.configMutex);
        cfgSnap = gMtl.cfg;
    }
    if (reloadFromDisk) {
        ProbeHdTexturePackPresent();
    }
    const bool needTracker = gMtl.open &&
                             (cfgSnap.hd_dump_enabled != 0 ||
                              (cfgSnap.hd_textures_enabled != 0 && gMtl.hdPackPresent));
    if (!gMtl.texTracker) {
        if (!needTracker) return;
        if (!gMtl.defaultHdImg) {
            gMtl.defaultHdImg = new MetalHdImage();
            gMtl.defaultHdImg->texture = gMtl.dummyTex;
            gMtl.defaultHdImg->width = 1;
            gMtl.defaultHdImg->height = 1;
            gMtl.defaultHdImg->vramBytes = 4;
        }
        TTGpuBackend backend{};
        backend.ctx              = nullptr;
        backend.upload_levels    = &MtlTTUploadLevels;
        backend.image_addref     = &MtlTTAddRef;
        backend.image_release    = &MtlTTRelease;
        backend.image_width      = &MtlTTWidth;
        backend.image_height     = &MtlTTHeight;
        backend.image_vram_bytes = &MtlTTVramBytes;
        backend.page_begin       = &MtlTTPageBegin;
        backend.page_blit        = &MtlTTPageBlit;
        backend.page_end         = &MtlTTPageEnd;

        gMtl.texTracker = texture_tracker_new(&backend, reinterpret_cast<TTGpuImage*>(gMtl.defaultHdImg));
        gMtl.texTrackerSyncedOnce = false;
    }
    if (!gMtl.texTracker) return;

    TextureTrackerConfig tc{};
    tc.dump_enabled           = (cfgSnap.hd_dump_enabled != 0);
    tc.hd_textures_enabled    = (cfgSnap.hd_textures_enabled != 0);
    tc.eager_textures         = false;
    tc.lazy_sync              = false;
    tc.dump_mode_rect         = (cfgSnap.hd_dump_enabled != 0 && cfgSnap.hd_dump_pages == 0);
    tc.dump_mode_pages        = (cfgSnap.hd_dump_enabled != 0 && cfgSnap.hd_dump_pages != 0);
    tc.replacement_mode_pages = (cfgSnap.hd_replace_pages != 0);
    tc.replacement_fallback   = true;
    tc.reduce_palette_range   = false;
    texture_tracker_set_texture_dir_mode(2);
    texture_tracker_set_config(gMtl.texTracker, &tc);
    const size_t ramB  = size_t(std::clamp(cfgSnap.hd_ram_budget_mb, 64u, 2048u)) * 1024u * 1024u;
    const size_t vramB = size_t(std::clamp(cfgSnap.hd_vram_budget_mb, 64u, 2048u)) * 1024u * 1024u;
    texture_tracker_set_cache_budgets(gMtl.texTracker, ramB, vramB);
    if (tc.dump_enabled || gMtl.hdPackPresent) {
        texture_tracker_ensure_directories(gMtl.texTracker, tc.dump_enabled, tc.hd_textures_enabled);
    }
    if (reloadFromDisk && ShouldRunTextureTracker()) {
        EnsureTextureTrackerSyncedIfActive();
        texture_tracker_reload_textures_from_disk(gMtl.texTracker);
    }
}

#endif // TEXTURE_DUMPING_ENABLED

// ============================================================================
// Single Per-Frame Command Buffer & Private VRAM Staging Ring
// ============================================================================

// Forward declarations
static void EncodeBatchesToCommandBuffer(bool isEndOfFrame);
static void ResolveDirtyBlocksOfSurface(int surfIdx, const BlockMask& reqMask);
static void ResolveHiResToVram16(uint16_t x, uint16_t y, uint16_t w, uint16_t h, bool syncCpu,
                                 MetalSyncReason reason = MetalSyncReason::CpuReadback,
                                 int selfFeedbackSurfIdx = -1);

// ============================================================================
// Pixel-Exact Per-Surface Dirty Bitmap Helpers (O(1) set/clear/query, zero overflow)
// Eliminates false 16x16 intra-block self-feedback splits on <16x16 mosaic tiles.
// ============================================================================

static inline uint64_t MakeBitRangeMask64(uint32_t bit0, uint32_t bit1) {
    const uint32_t count = bit1 - bit0;
    return (count >= 64u) ? ~0ull : (((1ull << count) - 1ull) << bit0);
}

static inline BlockMask BlockMaskAnd(const BlockMask& a, const BlockMask& b) {
    BlockMask out{};
    uint32_t rem = a.nonZeroRows & b.nonZeroRows;
    while (rem) {
        const uint32_t by = (uint32_t)__builtin_ctz(rem);
        rem &= (rem - 1u);
        const uint64_t bits = a.row[by] & b.row[by];
        if (bits) {
            out.row[by] = bits;
            out.nonZeroRows |= (1u << by);
        }
    }
    return out;
}

static void InitSurfaceExactDirtyBits(MetalVramSurface& s) {
    s.dirtyBlocks = BlockMask{};
    s.exactDirtyStride = (s.vramW + 63u) >> 6;
    s.exactDirtyBits.assign(size_t(s.exactDirtyStride) * size_t(s.vramH), 0ull);
}

static void ClearSurfaceAllDirty(MetalVramSurface& s) {
    s.dirtyBlocks = BlockMask{};
    if (!s.exactDirtyBits.empty()) {
        std::fill(s.exactDirtyBits.begin(), s.exactDirtyBits.end(), 0ull);
    }
}

static void RebaseSurfaceExactDirtyBits(MetalVramSurface& s,
                                        uint32_t oldX, uint32_t oldY,
                                        uint32_t oldW, uint32_t oldH) {
    const uint32_t oldStride = s.exactDirtyStride;
    std::vector<uint64_t> oldBits = std::move(s.exactDirtyBits);
    const uint32_t newStride = (s.vramW + 63u) >> 6;
    s.exactDirtyStride = newStride;
    s.exactDirtyBits.assign(size_t(newStride) * size_t(s.vramH), 0ull);
    if (oldStride == 0u || oldBits.empty() || !oldW || !oldH || !newStride) return;
    const uint32_t ix0 = std::max(oldX, s.vramX);
    const uint32_t iy0 = std::max(oldY, s.vramY);
    const uint32_t ix1 = std::min(oldX + oldW, s.vramX + s.vramW);
    const uint32_t iy1 = std::min(oldY + oldH, s.vramY + s.vramH);
    if (ix1 <= ix0 || iy1 <= iy0) return;
    for (uint32_t y = iy0; y < iy1; ++y) {
        const uint64_t* srcRow = oldBits.data() + size_t(y - oldY) * oldStride;
        uint64_t* dstRow = s.exactDirtyBits.data() + size_t(y - s.vramY) * newStride;
        for (uint32_t x = ix0; x < ix1; ++x) {
            const uint32_t slx = x - oldX;
            if ((srcRow[slx >> 6] >> (slx & 63u)) & 1ull) {
                const uint32_t dlx = x - s.vramX;
                dstRow[dlx >> 6] |= (1ull << (dlx & 63u));
            }
        }
    }
}

static void SetSurfaceExactDirtySubRect(MetalVramSurface& s,
                                        uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    if (!w || !h || s.exactDirtyStride == 0u || s.exactDirtyBits.empty()) return;
    const uint32_t ix0 = std::max(x, s.vramX);
    const uint32_t iy0 = std::max(y, s.vramY);
    const uint32_t ix1 = std::min(x + w, s.vramX + s.vramW);
    const uint32_t iy1 = std::min(y + h, s.vramY + s.vramH);
    if (ix1 <= ix0 || iy1 <= iy0) return;
    const uint32_t lx0 = ix0 - s.vramX;
    const uint32_t lx1 = ix1 - s.vramX;
    const uint32_t ly0 = iy0 - s.vramY;
    const uint32_t ly1 = iy1 - s.vramY;
    const uint32_t w0 = lx0 >> 6;
    const uint32_t w1 = (lx1 - 1u) >> 6;
    const uint32_t stride = s.exactDirtyStride;
    if (w0 == w1) {
        const uint64_t mask = MakeBitRangeMask64(lx0 & 63u, ((lx1 - 1u) & 63u) + 1u);
        for (uint32_t ly = ly0; ly < ly1; ++ly) {
            s.exactDirtyBits[size_t(ly) * stride + w0] |= mask;
        }
    } else {
        const uint64_t firstMask = MakeBitRangeMask64(lx0 & 63u, 64u);
        const uint64_t lastMask = MakeBitRangeMask64(0u, ((lx1 - 1u) & 63u) + 1u);
        for (uint32_t ly = ly0; ly < ly1; ++ly) {
            uint64_t* row = s.exactDirtyBits.data() + size_t(ly) * stride;
            row[w0] |= firstMask;
            for (uint32_t wi = w0 + 1u; wi < w1; ++wi) row[wi] = ~0ull;
            row[w1] |= lastMask;
        }
    }
}

static void ClearSurfaceExactDirtySubRect(MetalVramSurface& s,
                                          uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    if (!w || !h || s.exactDirtyStride == 0u || s.exactDirtyBits.empty()) return;
    const uint32_t ix0 = std::max(x, s.vramX);
    const uint32_t iy0 = std::max(y, s.vramY);
    const uint32_t ix1 = std::min(x + w, s.vramX + s.vramW);
    const uint32_t iy1 = std::min(y + h, s.vramY + s.vramH);
    if (ix1 <= ix0 || iy1 <= iy0) return;
    const uint32_t lx0 = ix0 - s.vramX;
    const uint32_t lx1 = ix1 - s.vramX;
    const uint32_t ly0 = iy0 - s.vramY;
    const uint32_t ly1 = iy1 - s.vramY;
    const uint32_t w0 = lx0 >> 6;
    const uint32_t w1 = (lx1 - 1u) >> 6;
    const uint32_t stride = s.exactDirtyStride;
    if (w0 == w1) {
        const uint64_t invMask = ~MakeBitRangeMask64(lx0 & 63u, ((lx1 - 1u) & 63u) + 1u);
        for (uint32_t ly = ly0; ly < ly1; ++ly) {
            s.exactDirtyBits[size_t(ly) * stride + w0] &= invMask;
        }
    } else {
        const uint64_t invFirst = ~MakeBitRangeMask64(lx0 & 63u, 64u);
        const uint64_t invLast = ~MakeBitRangeMask64(0u, ((lx1 - 1u) & 63u) + 1u);
        for (uint32_t ly = ly0; ly < ly1; ++ly) {
            uint64_t* row = s.exactDirtyBits.data() + size_t(ly) * stride;
            row[w0] &= invFirst;
            for (uint32_t wi = w0 + 1u; wi < w1; ++wi) row[wi] = 0ull;
            row[w1] &= invLast;
        }
    }
}

static void MarkSurfaceDirtyRect(MetalVramSurface& s, uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    if (!w || !h) return;
    BlockMaskOrRect(s.dirtyBlocks, x, y, w, h);
    VramRect subs[4];
    const int nSub = SplitVramRect(x, y, w, h, subs);
    for (int r = 0; r < nSub; ++r) {
        SetSurfaceExactDirtySubRect(s, subs[r].x, subs[r].y, subs[r].w, subs[r].h);
    }
}

static bool SurfaceExactDirtyOverlapsSubRect(const MetalVramSurface& s,
                                             uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    const uint32_t ix0 = std::max(x, s.vramX);
    const uint32_t iy0 = std::max(y, s.vramY);
    const uint32_t ix1 = std::min(x + w, s.vramX + s.vramW);
    const uint32_t iy1 = std::min(y + h, s.vramY + s.vramH);
    if (ix1 <= ix0 || iy1 <= iy0) return false;
    const uint32_t lx0 = ix0 - s.vramX;
    const uint32_t lx1 = ix1 - s.vramX;
    const uint32_t ly0 = iy0 - s.vramY;
    const uint32_t ly1 = iy1 - s.vramY;
    const uint32_t w0 = lx0 >> 6;
    const uint32_t w1 = (lx1 - 1u) >> 6;
    const uint32_t stride = s.exactDirtyStride;
    if (w0 == w1) {
        const uint64_t mask = MakeBitRangeMask64(lx0 & 63u, ((lx1 - 1u) & 63u) + 1u);
        for (uint32_t ly = ly0; ly < ly1; ++ly) {
            if (s.exactDirtyBits[size_t(ly) * stride + w0] & mask) return true;
        }
    } else {
        const uint64_t firstMask = MakeBitRangeMask64(lx0 & 63u, 64u);
        const uint64_t lastMask = MakeBitRangeMask64(0u, ((lx1 - 1u) & 63u) + 1u);
        for (uint32_t ly = ly0; ly < ly1; ++ly) {
            const uint64_t* row = s.exactDirtyBits.data() + size_t(ly) * stride;
            if ((row[w0] & firstMask) || (row[w1] & lastMask)) return true;
            for (uint32_t wi = w0 + 1u; wi < w1; ++wi) {
                if (row[wi] != 0ull) return true;
            }
        }
    }
    return false;
}

static bool SurfaceExactDirtyOverlapsRect(const MetalVramSurface& s,
                                          uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    if (!s.active || !s.colorTex || s.dirtyBlocks.nonZeroRows == 0u || !w || !h) return false;
    const bool nonWrap = (x + w <= kVramW) && (y + h <= kVramH);
    if (nonWrap && (x + w <= s.vramX || s.vramX + s.vramW <= x ||
                    y + h <= s.vramY || s.vramY + s.vramH <= y)) {
        return false;
    }
    if (!BlockMaskOverlapsRect(s.dirtyBlocks, x, y, w, h)) return false;
    if (s.exactDirtyStride == 0u || s.exactDirtyBits.empty()) return true;
    if (nonWrap) {
        return SurfaceExactDirtyOverlapsSubRect(s, x, y, w, h);
    }
    VramRect subs[4];
    const int nSub = SplitVramRect(x, y, w, h, subs);
    for (int r = 0; r < nSub; ++r) {
        if (SurfaceExactDirtyOverlapsSubRect(s, subs[r].x, subs[r].y, subs[r].w, subs[r].h)) {
            return true;
        }
    }
    return false;
}

static void PruneEmptyDirtyBlocksInSubRect(MetalVramSurface& s,
                                           uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    if (!s.active || s.dirtyBlocks.nonZeroRows == 0u ||
        s.exactDirtyStride == 0u || s.exactDirtyBits.empty() || !w || !h) {
        return;
    }
    const uint32_t sX1 = s.vramX + s.vramW;
    const uint32_t sY1 = s.vramY + s.vramH;
    const uint32_t ix0 = std::max(x, s.vramX);
    const uint32_t iy0 = std::max(y, s.vramY);
    const uint32_t ix1 = std::min(x + w, sX1);
    const uint32_t iy1 = std::min(y + h, sY1);
    if (ix1 <= ix0 || iy1 <= iy0) return;

    const uint32_t bx0 = ix0 >> 4;
    const uint32_t bx1 = (ix1 + 15u) >> 4;
    const uint32_t by0 = iy0 >> 4;
    const uint32_t by1 = (iy1 + 15u) >> 4;
    const uint64_t colMask = MakeBlockRowBits(bx0, bx1 - bx0);
    for (uint32_t by = by0; by < by1; ++by) {
        if (!(s.dirtyBlocks.nonZeroRows & (1u << by))) continue;
        uint64_t bits = s.dirtyBlocks.row[by] & colMask;
        while (bits) {
            const uint32_t bx = (uint32_t)__builtin_ctzll(bits);
            bits &= (bits - 1ull);
            const uint32_t rx0 = std::max(s.vramX, bx << 4);
            const uint32_t ry0 = std::max(s.vramY, by << 4);
            const uint32_t rx1 = std::min(sX1, (bx + 1u) << 4);
            const uint32_t ry1 = std::min(sY1, (by + 1u) << 4);
            if (rx1 <= rx0 || ry1 <= ry0 ||
                !SurfaceExactDirtyOverlapsSubRect(s, rx0, ry0, rx1 - rx0, ry1 - ry0)) {
                s.dirtyBlocks.row[by] &= ~(1ull << bx);
            }
        }
        if (s.dirtyBlocks.row[by] == 0ull) {
            s.dirtyBlocks.nonZeroRows &= ~(1u << by);
        }
    }
}

static void ClearOtherSurfacesDirtyRect(int skipIdx, bool onlyOlderThan, uint64_t writerGen,
                                        uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    if (!w || !h) return;
    VramRect subs[4];
    const int nSub = SplitVramRect(x, y, w, h, subs);
    for (int i = 0; i < (int)kMaxSurfaces; ++i) {
        if (i == skipIdx) continue;
        MetalVramSurface& other = gMtl.surfaces[i];
        if (!other.active || other.dirtyBlocks.nonZeroRows == 0u) continue;
        if (onlyOlderThan && other.lastWriteGen >= writerGen) continue;
        const uint32_t oX1 = other.vramX + other.vramW;
        const uint32_t oY1 = other.vramY + other.vramH;
        for (int r = 0; r < nSub; ++r) {
            const uint32_t ix0 = std::max(subs[r].x, other.vramX);
            const uint32_t iy0 = std::max(subs[r].y, other.vramY);
            const uint32_t ix1 = std::min(subs[r].x + subs[r].w, oX1);
            const uint32_t iy1 = std::min(subs[r].y + subs[r].h, oY1);
            if (ix1 <= ix0 || iy1 <= iy0) continue;
            const uint32_t cBx0 = (ix0 <= other.vramX) ? (ix0 >> 4) : ((ix0 + 15u) >> 4);
            const uint32_t cBx1 = (ix1 >= oX1) ? ((ix1 + 15u) >> 4) : (ix1 >> 4);
            const uint32_t cBy0 = (iy0 <= other.vramY) ? (iy0 >> 4) : ((iy0 + 15u) >> 4);
            const uint32_t cBy1 = (iy1 >= oY1) ? ((iy1 + 15u) >> 4) : (iy1 >> 4);
            if (cBx1 > cBx0 && cBy1 > cBy0) {
                const uint64_t rbits = MakeBlockRowBits(cBx0, cBx1 - cBx0);
                for (uint32_t by = cBy0; by < cBy1; ++by) {
                    other.dirtyBlocks.row[by] &= ~rbits;
                    if (other.dirtyBlocks.row[by] == 0ull) {
                        other.dirtyBlocks.nonZeroRows &= ~(1u << by);
                    }
                }
            }
            ClearSurfaceExactDirtySubRect(other, ix0, iy0, ix1 - ix0, iy1 - iy0);
            PruneEmptyDirtyBlocksInSubRect(other, ix0, iy0, ix1 - ix0, iy1 - iy0);
        }
    }
}

static void TransferSurfaceDirtySubRect(MetalVramSurface& src, MetalVramSurface& dst,
                                        uint32_t ix0, uint32_t iy0, uint32_t ix1, uint32_t iy1) {
    if (ix1 <= ix0 || iy1 <= iy0 || src.dirtyBlocks.nonZeroRows == 0u) return;
    if (src.exactDirtyStride == 0u || src.exactDirtyBits.empty() ||
        dst.exactDirtyStride == 0u || dst.exactDirtyBits.empty()) {
        return;
    }
    const BlockMask subMask = MakeBlockMask(ix0, iy0, ix1 - ix0, iy1 - iy0);
    if (!BlockMaskOverlaps(src.dirtyBlocks, subMask)) return;
    for (uint32_t y = iy0; y < iy1; ++y) {
        const uint32_t by = y >> 4;
        if (!(src.dirtyBlocks.nonZeroRows & (1u << by))) continue;
        const uint64_t* srcRow = src.exactDirtyBits.data() + size_t(y - src.vramY) * src.exactDirtyStride;
        uint64_t* dstRow = dst.exactDirtyBits.data() + size_t(y - dst.vramY) * dst.exactDirtyStride;
        for (uint32_t x = ix0; x < ix1; ++x) {
            const uint32_t slx = x - src.vramX;
            if ((srcRow[slx >> 6] >> (slx & 63u)) & 1ull) {
                const uint32_t dlx = x - dst.vramX;
                dstRow[dlx >> 6] |= (1ull << (dlx & 63u));
                const uint32_t bx = x >> 4;
                dst.dirtyBlocks.row[by] |= (1ull << bx);
                dst.dirtyBlocks.nonZeroRows |= (1u << by);
            }
        }
    }
    ClearSurfaceExactDirtySubRect(src, ix0, iy0, ix1 - ix0, iy1 - iy0);
    PruneEmptyDirtyBlocksInSubRect(src, ix0, iy0, ix1 - ix0, iy1 - iy0);
}

struct ScopedRhiCmdTimer {
    static inline thread_local int depth = 0;
    uint64_t t0 = 0;
    bool active = false;
    ScopedRhiCmdTimer() {
        if (depth++ == 0) {
            t0 = NowUptimeNs();
            active = true;
        }
    }
    ~ScopedRhiCmdTimer() {
        if (--depth == 0 && active) {
            gMtl.winRhiCmdNs += (NowUptimeNs() - t0);
        }
    }
};

static inline void RecordSyncWait(MetalSyncReason reason, double waitMs) {
    gMtl.lastGpuWaitMs += waitMs;
    gMtl.cycleGpuWaitMs += waitMs;
    gMtl.winSyncWaitNs += uint64_t(std::max(0.0, waitMs) * 1e6);
    const size_t idx = (size_t)reason;
    if (idx < (size_t)MetalSyncReason::Count) {
        gMtl.syncBuckets[idx].Record(waitMs);
    }
}

static void EnsureFrameSlotAcquired() {
    if (gMtl.frameSlotAcquired) return;
    const uint32_t slot = gMtl.ringIndex % kMaxInFlight;
    dispatch_semaphore_t sem = gMtl.slotSem[slot];
    if (!sem) return;
    const double t0 = NowMs();
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    const double waitMs = NowMs() - t0;
    RecordSyncWait(MetalSyncReason::FrameSlotWait, waitMs);
    gMtl.frameSlotAcquired = true;
    gMtl.ringIndex = slot;
    gMtl.vertexRingCursor = 0;
    gMtl.vramUploadCursor = 0;
    gMtl.rt.BeginSlot(slot);
}

static void EnsureFrameSlotCallback(void*) {
    EnsureFrameSlotAcquired();
}

static void FlushPendingVramBlitsToCmd() {
    if (gMtl.pendingVramBlits.empty() || !gMtl.vram16Tex) return;
    EnsureFrameSlotAcquired();
    std::vector<BeetleMetal::BufferToTexCopyItem> items;
    items.reserve(gMtl.pendingVramBlits.size());
    for (const auto& b : gMtl.pendingVramBlits) {
        id<MTLBuffer> srcBuf = gMtl.vramUploadRing[b.ringSlot];
        if (!srcBuf || b.w == 0 || b.h == 0) continue;
        BeetleMetal::BufferToTexCopyItem ci{};
        ci.srcBuf = srcBuf;
        ci.srcOffset = b.srcOffset;
        ci.bytesPerRow = b.bytesPerRow;
        ci.dstX = b.dstX;
        ci.dstY = b.dstY;
        ci.w = b.w;
        ci.h = b.h;
        items.push_back(ci);
    }
    if (!items.empty()) {
        BeetleMetal::ScopedGpuPass gp(&gMtl.rt, BeetleMetal::GpuPassStage::Vram);
        gMtl.rt.EncodeCopyBuffersToTexture(items.data(), items.size(), gMtl.vram16Tex);
    }
    gMtl.pendingVramBlits.clear();
}

static void CommitActiveFrameCmdSync(MetalSyncReason reason) {
    if (!gMtl.rt.IsFrameCmdOpen()) return;
    const double t0 = NowMs();
    double gpuMs = 0.0;
    gMtl.rt.CommitFrameSync(gpuMs);
    const double waitMs = NowMs() - t0;
    RecordSyncWait(reason, waitMs);
    if (gpuMs > 0.0) {
        gMtl.frameMidGpuMs += gpuMs;
    }
}

static bool StageMaskedUploadAsyncToVram16(uint16_t x, uint16_t y, uint16_t w, uint16_t h,
                                           const uint16_t* srcVram, bool set_mask) {
    if (!w || !h || !srcVram || !gMtl.vram16Tex || !gMtl.vramCopyScratchTex || !gMtl.vramCopyPso) {
        return false;
    }
    EnsureFrameSlotAcquired();
    id<MTLBuffer> ringBuf = gMtl.vramUploadRing[gMtl.ringIndex];
    if (!ringBuf) return false;

    VramRect subs[4];
    const int nSub = SplitVramRect(x, y, w, h, subs);
    size_t needed = 0;
    uint32_t rowBytesArr[4] = {};
    for (int r = 0; r < nSub; ++r) {
        rowBytesArr[r] = ((subs[r].w * uint32_t(sizeof(uint16_t))) + 15u) & ~15u;
        needed = ((needed + 15u) & ~15u) + size_t(rowBytesArr[r]) * size_t(subs[r].h);
    }
    if (needed > kVramUploadRingBytes) return false;

    gMtl.vramUploadCursor = (gMtl.vramUploadCursor + 15u) & ~15u;
    if (size_t(gMtl.vramUploadCursor) + needed > kVramUploadRingBytes) {
        EncodeBatchesToCommandBuffer(false);
        CommitActiveFrameCmdSync(MetalSyncReason::StagingRingFull);
        gMtl.vramUploadCursor = 0;
    }

    uint32_t offsets[4] = {};
    uint8_t* basePtr = reinterpret_cast<uint8_t*>(ringBuf.contents);
    for (int r = 0; r < nSub; ++r) {
        const auto& sr = subs[r];
        const uint32_t rb = rowBytesArr[r];
        const uint32_t off = (gMtl.vramUploadCursor + 15u) & ~15u;
        offsets[r] = off;
        const size_t copyBytes = size_t(sr.w) * sizeof(uint16_t);
        uint8_t* dst = basePtr + off;
        for (uint32_t dy = 0; dy < sr.h; ++dy) {
            std::memcpy(dst + size_t(dy) * rb,
                        srcVram + size_t(sr.y + dy) * kVramW + sr.x,
                        copyBytes);
        }
        gMtl.vramUploadCursor = off + rb * sr.h;
    }

    FlushPendingVramBlitsToCmd();

    BeetleMetal::BufferToTexCopyItem copies[4] = {};
    for (int r = 0; r < nSub; ++r) {
        const auto& sr = subs[r];
        copies[r].srcBuf = ringBuf;
        copies[r].srcOffset = offsets[r];
        copies[r].bytesPerRow = rowBytesArr[r];
        copies[r].dstX = sr.x;
        copies[r].dstY = sr.y;
        copies[r].w = sr.w;
        copies[r].h = sr.h;
    }
    PSXVramOpParams cp{};
    cp.src_rect = { x, y, w, h };
    cp.dst_rect = { x, y, w, h };
    cp.flags = { (1u << 6) | (set_mask ? (1u << 7) : 0u), 0u, 0u, 0u };
    // Metal 4 fuses Buffer->ScratchTex copy + intra-encoder barrier + vramCopy compute into ONE encoder!
    {
        BeetleMetal::ScopedGpuPass gp(&gMtl.rt, BeetleMetal::GpuPassStage::Vram);
        gMtl.rt.EncodeFusedBufferCopyAndCompute(
            copies, size_t(nSub), gMtl.vramCopyScratchTex,
            gMtl.vramCopyPso, gMtl.vramCopyScratchTex, gMtl.vram16Tex,
            &cp, sizeof(cp), w, h);
    }
    return true;
}

static void StageVramRectUpload(uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    if (!w || !h || gMtl.vramShadow.empty() || !gMtl.vram16Tex) return;
    EnsureFrameSlotAcquired();
    id<MTLBuffer> ringBuf = gMtl.vramUploadRing[gMtl.ringIndex];
    if (!ringBuf) return;

    VramRect subs[4];
    const int nSub = SplitVramRect(x, y, w, h, subs);
    size_t needed = 0;
    uint32_t rowBytesArr[4] = {};
    for (int r = 0; r < nSub; ++r) {
        rowBytesArr[r] = ((subs[r].w * uint32_t(sizeof(uint16_t))) + 15u) & ~15u;
        needed = ((needed + 15u) & ~15u) + size_t(rowBytesArr[r]) * size_t(subs[r].h);
    }

    gMtl.vramUploadCursor = (gMtl.vramUploadCursor + 15u) & ~15u;
    if (size_t(gMtl.vramUploadCursor) + needed > kVramUploadRingBytes) {
        // Ring full (>4 MiB CPU VRAM uploads in one frame): flush cleanly on active frame CB
        EncodeBatchesToCommandBuffer(false);
        CommitActiveFrameCmdSync(MetalSyncReason::StagingRingFull);
        gMtl.vramUploadCursor = 0;
    }

    uint8_t* basePtr = reinterpret_cast<uint8_t*>(ringBuf.contents);
    const uint16_t* shadow = gMtl.vramShadow.data();
    for (int r = 0; r < nSub; ++r) {
        const auto& sr = subs[r];
        const uint32_t rb = rowBytesArr[r];
        const uint32_t off = (gMtl.vramUploadCursor + 15u) & ~15u;
        const size_t copyBytes = size_t(sr.w) * sizeof(uint16_t);
        uint8_t* dst = basePtr + off;
        for (uint32_t dy = 0; dy < sr.h; ++dy) {
            std::memcpy(dst + size_t(dy) * rb,
                        shadow + size_t(sr.y + dy) * kVramW + sr.x,
                        copyBytes);
        }
        gMtl.pendingVramBlits.push_back(PendingVramBlit{
            gMtl.ringIndex, off, rb,
            uint16_t(sr.x), uint16_t(sr.y), uint16_t(sr.w), uint16_t(sr.h)
        });
        gMtl.vramUploadCursor = off + rb * sr.h;
    }
}

static uint32_t DisplayClockDivider(int widthMode) {
    switch (widthMode) {
        case WIDTH_MODE_256: return 10u;
        case WIDTH_MODE_320: return 8u;
        case WIDTH_MODE_368: return 7u;
        case WIDTH_MODE_512: return 5u;
        case WIDTH_MODE_640: return 4u;
        default: return 8u;
    }
}

struct DisplayActiveWindow {
    uint32_t dispW = 320;
    uint32_t dispH = 240;
    uint32_t offX  = 0;
    uint32_t offY  = 0;
    uint32_t fbW   = 320;
    uint32_t fbH   = 240;
};

static void CurrentDisplayDimensions(uint32_t& outW, uint32_t& outH) {
    switch (gMtl.dispWidthMode) {
        case WIDTH_MODE_256: outW = 256; break;
        case WIDTH_MODE_320: outW = 320; break;
        case WIDTH_MODE_368: outW = 368; break;
        case WIDTH_MODE_512: outW = 512; break;
        case WIDTH_MODE_640: outW = 640; break;
        default: outW = 320; break;
    }
    outH = gMtl.disp480i ? (gMtl.dispPal ? 512u : 480u) : (gMtl.dispPal ? 256u : 240u);
    if (gMtl.cfg.crop_overscan == 2 && gMtl.vertEnd > gMtl.vertStart) {
        uint32_t activeLines = uint32_t(gMtl.vertEnd - gMtl.vertStart) * (gMtl.disp480i ? 2u : 1u);
        if (activeLines >= 160u && activeLines <= 512u) {
            outH = activeLines;
        }
    }
}

static DisplayActiveWindow ComputeDisplayActiveWindow(unsigned fallbackWidth) {
    DisplayActiveWindow win{};
    CurrentDisplayDimensions(win.dispW, win.dispH);
    if (gMtl.dispWidthMode != WIDTH_MODE_256 && gMtl.dispWidthMode != WIDTH_MODE_320 &&
        gMtl.dispWidthMode != WIDTH_MODE_368 && gMtl.dispWidthMode != WIDTH_MODE_512 &&
        gMtl.dispWidthMode != WIDTH_MODE_640 && fallbackWidth > 0u) {
        win.dispW = std::min<uint32_t>(fallbackWidth, 640u);
    }
    win.fbW = win.dispW;
    win.fbH = win.dispH;

    // Respect PS1 GP1(06h) horizontal display range so pixels outside the active DAC window stay pure black.
    if (gMtl.horizEnd > gMtl.horizStart) {
        const uint32_t div = DisplayClockDivider(gMtl.dispWidthMode);
        const uint32_t rawW = ((uint32_t(gMtl.horizEnd - gMtl.horizStart) / div) + 2u) & ~3u;
        if (rawW >= 64u && rawW < win.dispW) {
            win.fbW = rawW;
            const int rawOffX = (int(gMtl.horizStart) - 608) / int(div);
            win.offX = uint32_t(std::clamp(rawOffX, 0, int(win.dispW - win.fbW)));
        }
    }

    // Respect PS1 GP1(07h) vertical display range (including letterboxed FMVs with <160 active lines
    // and non-smart-crop overscan modes) so areas outside [offY..offY+fbH) never expose stale VRAM.
    if (gMtl.vertEnd > gMtl.vertStart) {
        const uint32_t activeLines = uint32_t(gMtl.vertEnd - gMtl.vertStart) * (gMtl.disp480i ? 2u : 1u);
        if (activeLines >= 64u && activeLines < win.dispH) {
            win.fbH = activeLines;
            const int baseY = gMtl.dispPal ? 20 : 16;
            const int rawOffY = (int(gMtl.vertStart) - baseY) * (gMtl.disp480i ? 2 : 1);
            win.offY = uint32_t(std::clamp(rawOffY, 0, int(win.dispH - win.fbH)));
        }
    }
    return win;
}

// ============================================================================
// High-Res MetalVramSurface Pool, 16-bit Format Selection & Safe Async Eviction
// ============================================================================

static MTLPixelFormat ActiveSurfaceFormat(bool needsHighPrecision = false) {
    if (gMtl.cfg.hdr_enabled != 0) {
        return MTLPixelFormatRGBA16Float;
    }
    // Lots 29 & 30: Direct 16-bit RGB555 + 1-bit STP/Mask (64 MiB vs 128 MiB at 8192x4096)
    // whenever higher 24-bit smooth (dither OFF) or HD texture precision is not required!
    if (gMtl.a1bgr5Renderable &&
        gMtl.cfg.dither_mode != NEO_PS1_DITHER_OFF &&
        !needsHighPrecision) {
        return MTLPixelFormatA1BGR5Unorm;
    }
    return MTLPixelFormatRGBA8Unorm;
}

static uint32_t DeviceMaxTexDim() {
    if (gMtl.device && [gMtl.device supportsFamily:MTLGPUFamilyApple3]) {
        return kMaxTexDim; // 16384 on all iOS 18+ Apple Silicon GPUs
    }
    return 8192u;
}

static void CalcScaledSize(uint32_t vramW, uint32_t vramH, uint32_t& outW, uint32_t& outH) {
    const uint32_t scale = std::clamp(gMtl.cfg.resolution_scale_x100, 100u, 1600u);
    const uint64_t limit = DeviceMaxTexDim();
    uint64_t tw = std::max<uint64_t>(1u, (uint64_t(vramW) * scale + 50u) / 100u);
    uint64_t th = std::max<uint64_t>(1u, (uint64_t(vramH) * scale + 50u) / 100u);
    const uint64_t maxEdge = std::max(tw, th);
    if (maxEdge > limit) {
        tw = std::max<uint64_t>(1u, (tw * limit) / maxEdge);
        th = std::max<uint64_t>(1u, (th * limit) / maxEdge);
    }
    outW = static_cast<uint32_t>(tw);
    outH = static_cast<uint32_t>(th);
}

static id<MTLTexture> BorrowOrAllocSurfaceTex(uint32_t tw, uint32_t th, MTLPixelFormat fmt) {
    for (auto& r : gMtl.recycledPool) {
        if (r.tex && r.texW == tw && r.texH == th && r.format == fmt) {
            id<MTLTexture> reuse = r.tex;
            r = RecycledSurfaceTex{};
            return reuse;
        }
    }
    MTLTextureDescriptor* cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                  width:tw
                                                                                 height:th
                                                                              mipmapped:NO];
    cd.storageMode = MTLStorageModePrivate;
    // Note: intentionally omit MTLTextureUsageShaderWrite so Apple GPU Lossless Color Compression (LCC) stays active!
    cd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> tex = [gMtl.device newTextureWithDescriptor:cd];
    if (tex) gMtl.rt.TrackAllocation(tex);
    return tex;
}

static void ReturnSurfaceTexToPool(id<MTLTexture> tex, uint32_t tw, uint32_t th,
                                   MTLPixelFormat fmt, bool immediateRelease) {
    if (!tex) return;
    if (immediateRelease) {
        gMtl.rt.RetireAllocation(tex);
        return;
    }
    const size_t bytes = EstimateTexBytes(tw, th, fmt);
    if (bytes > kMaxSingleRecycledBytes) {
        // Never pin giant 480i/16x textures (>96 MiB) in pool; defer-release safely on Metal 4
        gMtl.rt.RetireAllocation(tex);
        return;
    }

    size_t totalBytes = 0;
    for (const auto& r : gMtl.recycledPool) {
        if (r.tex) totalBytes += r.bytes;
    }
    while (totalBytes + bytes > kMaxRecycledPoolBytes) {
        int evictIdx = -1;
        uint64_t oldest = UINT64_MAX;
        for (int i = 0; i < (int)kMaxRecycledTex; ++i) {
            if (gMtl.recycledPool[i].tex && gMtl.recycledPool[i].freedFrame < oldest) {
                oldest = gMtl.recycledPool[i].freedFrame;
                evictIdx = i;
            }
        }
        if (evictIdx < 0) break;
        totalBytes -= gMtl.recycledPool[evictIdx].bytes;
        if (gMtl.recycledPool[evictIdx].tex) gMtl.rt.RetireAllocation(gMtl.recycledPool[evictIdx].tex);
        gMtl.recycledPool[evictIdx] = RecycledSurfaceTex{};
    }

    int slot = -1;
    uint64_t oldest = UINT64_MAX;
    for (int i = 0; i < (int)kMaxRecycledTex; ++i) {
        if (!gMtl.recycledPool[i].tex) { slot = i; break; }
        if (gMtl.recycledPool[i].freedFrame < oldest) {
            oldest = gMtl.recycledPool[i].freedFrame;
            slot = i;
        }
    }
    if (slot >= 0) {
        if (gMtl.recycledPool[slot].tex) gMtl.rt.RetireAllocation(gMtl.recycledPool[slot].tex);
        gMtl.recycledPool[slot] = { tex, tw, th, fmt, gMtl.frameCounter, bytes };
    } else {
        gMtl.rt.RetireAllocation(tex);
    }
}

static bool SurfaceReferencedByPendingBatches(int surfIdx) {
    for (const auto& b : gMtl.batches) {
        if (b.surfaceIndex == surfIdx || b.feedbackSurfaceIndex == surfIdx) return true;
    }
    return false;
}

// Safely evict a surface: ALWAYS asynchronously resolves any dirty VRAM blocks back into
// 1x vram16Tex BEFORE releasing colorTex so VRAM data is never lost, with ZERO global CPU stall!
static void EvictSurfaceSafe(int idx, bool immediateRelease) {
    if (idx < 0 || idx >= (int)kMaxSurfaces) return;
    MetalVramSurface& s = gMtl.surfaces[idx];
    if (!s.active) return;

    if (s.colorTex && BlockMaskAny(s.dirtyBlocks) && gMtl.initialized) {
        if (SurfaceReferencedByPendingBatches(idx)) {
            EncodeBatchesToCommandBuffer(false);
        } else {
            FlushPendingVramBlitsToCmd();
        }
        const BlockMask allDirty = s.dirtyBlocks;
        ResolveDirtyBlocksOfSurface(idx, allDirty);
    }

    ReturnSurfaceTexToPool(s.colorTex, s.texW, s.texH, s.format, immediateRelease);
    if (s.depthTex) gMtl.rt.RetireAllocation(s.depthTex);
    s = MetalVramSurface{};
    if (gMtl.lastClipSurfIdx == idx) gMtl.lastClipSurfIdx = -1;
    if (gMtl.lastDispSurfIdx == idx) gMtl.lastDispSurfIdx = -1;
    if (gMtl.lastVisSurfIdx == idx) gMtl.lastVisValid = false;
    if (gMtl.scanoutSurfIdx == idx) {
        gMtl.scanoutSurfIdx = -1;
        gMtl.scanoutValid = false;
    }
}

static void EvictStale24bppSurfaces() {
    struct EvictItem { int idx; uint64_t writeGen; };
    EvictItem items[kMaxSurfaces];
    int nItems = 0;
    for (int i = 0; i < (int)kMaxSurfaces; ++i) {
        if (gMtl.surfaces[i].active && gMtl.surfaces[i].staleFrom24bpp) {
            items[nItems++] = { i, gMtl.surfaces[i].lastWriteGen };
        }
    }
    std::sort(items, items + nItems, [](const EvictItem& a, const EvictItem& b) {
        return a.writeGen < b.writeGen;
    });
    for (int k = 0; k < nItems; ++k) {
        EvictSurfaceSafe(items[k].idx, true);
    }
}

static void ReclaimIdleResources(int activeDispIdx) {
    uint32_t dispW = 320, dispH = 240;
    CurrentDisplayDimensions(dispW, dispH);

    // 1. Evict idle surfaces in strict chronological (ascending lastWriteGen) order so older
    //    overlapping surfaces NEVER resolve stale pixels on top of newer clears/draws!
    const uint64_t depthDemoteLimit = gMtl.disp24bpp ? kIdleOversizedEvictFrames : kDepthDemoteFrames;
    struct EvictItem { int idx; uint64_t writeGen; bool fastEvict; };
    EvictItem evictList[kMaxSurfaces];
    int nEvict = 0;
    for (int i = 0; i < (int)kMaxSurfaces; ++i) {
        auto& s = gMtl.surfaces[i];
        if (!s.active || !s.colorTex) continue;
        if (gMtl.cfg.memoryless_depth != 0 && s.depthStoragePrivate &&
            gMtl.frameCounter > s.lastDepthSplitFrame + depthDemoteLimit) {
            if (s.depthTex) gMtl.rt.RetireAllocation(s.depthTex);
            s.depthTex = nil;
            s.depthStoragePrivate = false;
            s.pendingDepthClear = true;
            s.hasValidDepthForPresent = false;
        }
        if (i == activeDispIdx) continue;
        if (SurfaceReferencedByPendingBatches(i)) continue;
        const bool isOversized = (s.vramW > dispW + 64u) || (s.vramH > dispH + 64u);
        const bool fastEvict = isOversized || gMtl.disp24bpp;
        const uint64_t threshold = fastEvict ? kIdleOversizedEvictFrames : kIdleSurfaceEvictFrames;
        if (gMtl.frameCounter > s.lastUsedFrame + threshold) {
            evictList[nEvict++] = { i, s.lastWriteGen, fastEvict };
        }
    }
    std::sort(evictList, evictList + nEvict, [](const EvictItem& a, const EvictItem& b) {
        return a.writeGen < b.writeGen;
    });
    for (int k = 0; k < nEvict; ++k) {
        EvictSurfaceSafe(evictList[k].idx, evictList[k].fastEvict);
    }
    // 2. Release pooled textures untouched for > poolEvictLimit (fast during 24bpp FMV)
    const uint64_t poolEvictLimit = gMtl.disp24bpp ? kIdleOversizedEvictFrames : kIdlePoolEvictFrames;
    for (auto& r : gMtl.recycledPool) {
        if (r.tex && gMtl.frameCounter > r.freedFrame + poolEvictLimit) {
            gMtl.rt.RetireAllocation(r.tex);
            r = RecycledSurfaceTex{};
        }
    }
    // 3. Release idle scanoutTex after kIdlePoolEvictFrames on direct present path
    if (gMtl.scanoutTex && gMtl.frameCounter > gMtl.scanoutLastUsedFrame + kIdlePoolEvictFrames) {
        gMtl.rt.RetireAllocation(gMtl.scanoutTex);
        gMtl.scanoutTex = nil;
        gMtl.scanoutW = gMtl.scanoutH = 0;
        gMtl.scanoutFmt = MTLPixelFormatInvalid;
        gMtl.scanoutValid = false;
    }
}

// GPU cross-format surface copy (e.g., A1BGR5Unorm -> RGBA8Unorm upgrade or cross-format GP0 80h)
static void EncodeCrossFormatBlit(id<MTLTexture> srcTex,
                                  const float srcUv[4],
                                  id<MTLTexture> dstTex,
                                  const float dstVp[4],
                                  bool clearDstFirst) {
    if (!srcTex || !dstTex) return;
    id<MTLRenderPipelineState> pso = GetOrBuildBlitPSO(dstTex.pixelFormat);
    if (!pso) return;
    EnsureFrameSlotAcquired();

    PSXPostUniforms u{};
    u.src_size = { float(srcTex.width), float(srcTex.height),
                   1.0f / std::max(float(srcTex.width), 1.0f),
                   1.0f / std::max(float(srcTex.height), 1.0f) };
    u.dst_size = { float(dstTex.width), float(dstTex.height),
                   1.0f / std::max(float(dstTex.width), 1.0f),
                   1.0f / std::max(float(dstTex.height), 1.0f) };
    u.viewport_rect = { dstVp[0], dstVp[1], dstVp[2], dstVp[3] };
    u.src_uv_rect = { srcUv[0], srcUv[1], srcUv[2], srcUv[3] };
    u.grade_a = { 0.0f, 0.0f, 1.0f, 1.0f };
    u.grade_b = { 1.0f, 0.0f, 0.0f, 0.0f };
    u.grade_d = { 0.0f, 1.0f, 1.0f, 1.0f };

    gMtl.rt.EncodeFullscreenPass(
        pso, dstTex,
        clearDstFirst ? MTLLoadActionClear : MTLLoadActionLoad,
        MTLClearColorMake(0, 0, 0, 0),
        srcTex, srcTex, nil,
        &u, sizeof(u), true,
        MTLPrimitiveTypeTriangleStrip, 4u, false);
}

static void EnsureDepthTexture(MetalVramSurface& s, bool forcePrivate) {
    const bool needDepth = (gMtl.cfg.pgxp_depth_buffer != 0);
    if (!needDepth) {
        if (s.depthTex) gMtl.rt.RetireAllocation(s.depthTex);
        s.depthTex = nil;
        s.depthStoragePrivate = false;
        s.pendingDepthClear = true;
        s.hasValidDepthForPresent = false;
        return;
    }
    const bool wantPrivate = forcePrivate || (gMtl.cfg.memoryless_depth == 0);
    if (s.depthTex && s.depthTex.width == s.texW && s.depthTex.height == s.texH &&
        (!wantPrivate || s.depthStoragePrivate)) {
        return;
    }
    if (s.depthTex) gMtl.rt.RetireAllocation(s.depthTex);
    MTLTextureDescriptor* dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                                                  width:s.texW
                                                                                 height:s.texH
                                                                              mipmapped:NO];
    dd.storageMode = wantPrivate ? MTLStorageModePrivate : MTLStorageModeMemoryless;
    dd.usage = wantPrivate ? (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead) : MTLTextureUsageRenderTarget;
    s.depthTex = [gMtl.device newTextureWithDescriptor:dd];
    if (wantPrivate && s.depthTex) gMtl.rt.TrackAllocation(s.depthTex);
    s.depthStoragePrivate = wantPrivate;
    s.pendingDepthClear = true;
    s.hasValidDepthForPresent = false;
}

static void MarkSurfaceEverDrawnRect(MetalVramSurface& s, uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    if (!w || !h) return;
    const uint32_t sx0 = std::max(x, s.vramX);
    const uint32_t sy0 = std::max(y, s.vramY);
    const uint32_t sx1 = std::min(x + w, s.vramX + s.vramW);
    const uint32_t sy1 = std::min(y + h, s.vramY + s.vramH);
    if (sx1 <= sx0 || sy1 <= sy0) return;
    if (!s.everDrawnValid) {
        s.everMinX = sx0; s.everMinY = sy0;
        s.everMaxX = sx1; s.everMaxY = sy1;
        s.everDrawnValid = true;
    } else {
        s.everMinX = std::min(s.everMinX, sx0);
        s.everMinY = std::min(s.everMinY, sy0);
        s.everMaxX = std::max(s.everMaxX, sx1);
        s.everMaxY = std::max(s.everMaxY, sy1);
    }
}

static bool AllocateSurfaceTextures(MetalVramSurface& s, bool preserveOnFormatChange = false) {
    uint32_t tw = 0, th = 0;
    CalcScaledSize(s.vramW, s.vramH, tw, th);
    const MTLPixelFormat fmt = ActiveSurfaceFormat(s.needsHighPrecision);
    if (s.colorTex && s.texW == tw && s.texH == th && s.format == fmt) {
        EnsureDepthTexture(s, false);
        return true;
    }

    id<MTLTexture> oldTex = s.colorTex;
    const uint32_t oldW = s.texW, oldH = s.texH;
    const MTLPixelFormat oldFmt = s.format;
    const bool hadPixels = (oldTex != nil && !s.pendingClear && preserveOnFormatChange);
    const bool hadPendingClear = (oldTex != nil && s.pendingClear && preserveOnFormatChange);
    const MTLClearColor savedClearColor = s.clearColor;
    const bool savedBaseClearIsBlack = s.baseClearIsBlack;

    if (hadPixels && !gMtl.batches.empty() && gMtl.initialized) {
        EncodeBatchesToCommandBuffer(false);
    }

    id<MTLTexture> newTex = BorrowOrAllocSurfaceTex(tw, th, fmt);
    if (!newTex) return false;

    s.colorTex = newTex;
    s.texW = tw;
    s.texH = th;
    s.format = fmt;
    s.texGen = ++gMtl.surfaceTexGen;
    EnsureDepthTexture(s, false);

    if (hadPixels && gMtl.initialized) {
        EnsureFrameSlotAcquired();
        const float full[4] = { 0.0f, 0.0f, 1.0f, 1.0f };
        BeetleMetal::ScopedGpuPass gp(&gMtl.rt, BeetleMetal::GpuPassStage::Vram);
        EncodeCrossFormatBlit(oldTex, full, s.colorTex, full, true);
        s.pendingClear = false;
    } else {
        s.pendingClear = true;
        s.clearColor = hadPendingClear ? savedClearColor : MTLClearColorMake(0, 0, 0, 0);
        s.everDrawnValid = false;
        s.baseClearIsBlack = hadPendingClear ? savedBaseClearIsBlack : true;
        s.maskKnownZero = true;
        s.pendingDepthClear = true;
        s.hasValidDepthForPresent = false;
        s.lastWriteGen = ++gMtl.vramWriteGen;
    }

    if (oldTex) {
        ReturnSurfaceTexToPool(oldTex, oldW, oldH, oldFmt, false);
    }
    return true;
}

// PS1 display size stepping (Lots 5, 11, 12, 19): avoids reallocations on 216/224/236/240 height jitter
// while strictly avoiding collisions with other active double-buffered surfaces!
static void SnapSurfaceRectNonColliding(uint32_t x0, uint32_t y0, uint32_t& w, uint32_t& h) {
    static constexpr uint32_t kStepsW[] = { 32, 64, 128, 256, 320, 368, 512, 640, 1024 };
    static constexpr uint32_t kStepsH[] = { 32, 64, 128, 224, 240, 256, 480, 512 };
    uint32_t sw = w;
    for (uint32_t st : kStepsW) {
        if (st >= w) { sw = st; break; }
    }
    uint32_t sh = h;
    for (uint32_t st : kStepsH) {
        if (st >= h) { sh = st; break; }
    }
    sw = std::min(sw, kVramW - x0);
    sh = std::min(sh, kVramH - y0);

    // Ensure snapping does not cross into another active surface (e.g. NTSC Buffer B at y=240!)
    for (int i = 0; i < (int)kMaxSurfaces; ++i) {
        const auto& other = gMtl.surfaces[i];
        if (!other.active) continue;
        // If original rect didn't intersect other, snapped rect must not either
        const bool origOverlap = (x0 < other.vramX + other.vramW && x0 + w > other.vramX &&
                                  y0 < other.vramY + other.vramH && y0 + h > other.vramY);
        if (origOverlap) continue;
        if (x0 < other.vramX + other.vramW && x0 + sw > other.vramX &&
            y0 < other.vramY + other.vramH && y0 + sh > other.vramY) {
            if (other.vramY >= y0 + h) sh = std::min(sh, other.vramY - y0);
            if (other.vramX >= x0 + w) sw = std::min(sw, other.vramX - x0);
        }
    }
    w = std::max(w, sw);
    h = std::max(h, sh);
}

static int AcquireSurfaceForRect(uint32_t x0, uint32_t y0, uint32_t w, uint32_t h) {
    x0 = std::min(x0, kVramW - 1u);
    y0 = std::min(y0, kVramH - 1u);
    w = std::max(1u, std::min(w, kVramW - x0));
    h = std::max(1u, std::min(h, kVramH - y0));

    uint32_t dispW = 320, dispH = 240;
    CurrentDisplayDimensions(dispW, dispH);
    const uint32_t refW = std::max(w, dispW);
    const uint32_t refH = std::max(h, dispH);
    const bool fullFrameDraw = (w >= 256u && h >= 192u);

    // 1. Exact/containing active surface hit: prefer tightest non-oversized surface.
    //    Retire stale oversized BIOS/480i surfaces (e.g. 640x480 when game switched to 320x240)
    //    immediately on full-frame draws so they don't eat 4x RAM or overlap texture/CLUT VRAM!
    int hit = -1;
    uint64_t bestArea = UINT64_MAX;
    uint64_t bestFrame = 0;
    bool foundOversized = false;
    for (int i = 0; i < (int)kMaxSurfaces; ++i) {
        auto& s = gMtl.surfaces[i];
        if (!s.active) continue;
        if (s.vramX <= x0 && s.vramY <= y0 &&
            (s.vramX + s.vramW) >= (x0 + w) && (s.vramY + s.vramH) >= (y0 + h)) {
            const bool isOversized = fullFrameDraw &&
                                     ((s.vramW > refW + 64u) || (s.vramH > refH + 64u));
            if (isOversized) {
                foundOversized = true;
                continue;
            }
            const uint64_t area = uint64_t(s.vramW) * uint64_t(s.vramH);
            if (hit < 0 || area < bestArea || (area == bestArea && s.lastUsedFrame >= bestFrame)) {
                hit = i;
                bestArea = area;
                bestFrame = s.lastUsedFrame;
            }
        }
    }
    if (foundOversized && hit < 0) {
        // Safely async-evict stale oversized surfaces in ascending lastWriteGen order
        struct EvictItem { int idx; uint64_t writeGen; };
        EvictItem items[kMaxSurfaces];
        int nItems = 0;
        for (int i = 0; i < (int)kMaxSurfaces; ++i) {
            const auto& s = gMtl.surfaces[i];
            if (!s.active) continue;
            if (s.vramX <= x0 && s.vramY <= y0 &&
                (s.vramX + s.vramW) >= (x0 + w) && (s.vramY + s.vramH) >= (y0 + h) &&
                ((s.vramW > refW + 64u) || (s.vramH > refH + 64u))) {
                items[nItems++] = { i, s.lastWriteGen };
            }
        }
        std::sort(items, items + nItems, [](const EvictItem& a, const EvictItem& b) {
            return a.writeGen < b.writeGen;
        });
        for (int k = 0; k < nItems; ++k) {
            EvictSurfaceSafe(items[k].idx, true);
        }
    }
    if (hit >= 0) {
        auto& s = gMtl.surfaces[hit];
        AllocateSurfaceTextures(s, true);
        s.lastUsedFrame = gMtl.frameCounter;
        return hit;
    }

    // 2. Grow a single smaller active surface contained inside the new draw area
    //    (Never merge multiple disjoint double-buffered surfaces into a giant >640px texture!)
    int containedIdx = -1;
    int containedCount = 0;
    if (w <= 640u && h <= 512u) {
        for (int i = 0; i < (int)kMaxSurfaces; ++i) {
            const auto& s = gMtl.surfaces[i];
            if (!s.active) continue;
            if (x0 <= s.vramX && y0 <= s.vramY &&
                (x0 + w) >= (s.vramX + s.vramW) && (y0 + h) >= (s.vramY + s.vramH)) {
                containedIdx = i;
                containedCount++;
            }
        }
    }
    if (containedCount == 1 && containedIdx >= 0) {
        int i = containedIdx;
        auto& s = gMtl.surfaces[i];
        id<MTLTexture> oldTex = s.colorTex;
        const uint32_t oldX = s.vramX, oldY = s.vramY, oldW = s.vramW, oldH = s.vramH;
        const uint32_t oldTexW = s.texW, oldTexH = s.texH;
        const MTLPixelFormat oldFmt = s.format;
        if (!gMtl.batches.empty() && gMtl.initialized) {
            EncodeBatchesToCommandBuffer(false);
        }
        if (oldTex != nil && s.pendingClear && !s.baseClearIsBlack && gMtl.initialized) {
            EnsureFrameSlotAcquired();
            BeetleMetal::ScopedGpuPass gp(&gMtl.rt, BeetleMetal::GpuPassStage::Vram);
            gMtl.rt.EncodeClearTexture(oldTex, s.clearColor, false);
            s.pendingClear = false;
        }
        const bool hadPixels = (oldTex != nil && !s.pendingClear);

        uint32_t nw = w, nh = h;
        SnapSurfaceRectNonColliding(x0, y0, nw, nh);
        s.vramX = x0;
        s.vramY = y0;
        s.vramW = nw;
        s.vramH = nh;
        RebaseSurfaceExactDirtyBits(s, oldX, oldY, oldW, oldH);
        s.colorTex = nil;
        if (s.depthTex) gMtl.rt.RetireAllocation(s.depthTex);
        s.depthTex = nil;
        s.depthStoragePrivate = false;
        s.lastUsedFrame = gMtl.frameCounter;
        AllocateSurfaceTextures(s, false);

        if (hadPixels && s.colorTex && gMtl.initialized) {
            if (s.format == oldFmt) {
                const float sx = float(s.texW) / float(s.vramW);
                const float sy = float(s.texH) / float(s.vramH);
                const uint32_t dstOx = uint32_t((oldX - s.vramX) * sx);
                const uint32_t dstOy = uint32_t((oldY - s.vramY) * sy);
                const uint32_t cw = std::min(oldTexW, s.texW - std::min(s.texW, dstOx));
                const uint32_t ch = std::min(oldTexH, s.texH - std::min(s.texH, dstOy));
                if (cw > 0 && ch > 0) {
                    EnsureFrameSlotAcquired();
                    BeetleMetal::ScopedGpuPass gp(&gMtl.rt, BeetleMetal::GpuPassStage::Vram);
                    gMtl.rt.EncodeClearTexture(s.colorTex, MTLClearColorMake(0, 0, 0, 0), false);
                    BeetleMetal::TexToTexCopyItem ci{};
                    ci.dstX = dstOx;
                    ci.dstY = dstOy;
                    ci.w = cw;
                    ci.h = ch;
                    gMtl.rt.EncodeCopyTextureToTexture(oldTex, s.colorTex, &ci, 1u);
                }
            } else {
                const float full[4] = { 0.0f, 0.0f, 1.0f, 1.0f };
                const float vp[4] = {
                    float(oldX - s.vramX) / float(s.vramW),
                    float(oldY - s.vramY) / float(s.vramH),
                    float(oldW) / float(s.vramW),
                    float(oldH) / float(s.vramH),
                };
                EnsureFrameSlotAcquired();
                BeetleMetal::ScopedGpuPass gp(&gMtl.rt, BeetleMetal::GpuPassStage::Vram);
                EncodeCrossFormatBlit(oldTex, full, s.colorTex, vp, true);
            }
            s.pendingClear = false;
            s.everDrawnValid = false;
            s.baseClearIsBlack = true;
            MarkSurfaceEverDrawnRect(s, oldX, oldY, oldW, oldH);
        }
        ReturnSurfaceTexToPool(oldTex, oldTexW, oldTexH, oldFmt, false);
        return i;
    }

    // 3. Allocate a new surface; when creating a display-sized surface that heavily overlaps
    //    (>= 75%) one or more existing surfaces (e.g. FFIV 256x240 Load Menu <-> 256x224 Red Wings
    //    at y=240 vs y=224, or multiple sub-surfaces inside one framebuffer), absorb their hi-res
    //    pixels & dirty provenance in chronological order and evict them immediately so overlapping
    //    full-frame surfaces never coexist, split background/UI draws, or leak +30-60 MiB RAM.
    uint32_t nw = w, nh = h;
    SnapSurfaceRectNonColliding(x0, y0, nw, nh);

    const bool isDisplaySized = (nw <= dispW + 64u && nh <= dispH + 64u);
    struct AbsorbItem { int idx; uint64_t writeGen; };
    AbsorbItem absorbed[kMaxSurfaces];
    int nAbsorb = 0;
    bool mergedHighPrec = false;
    if (isDisplaySized) {
        for (int i = 0; i < (int)kMaxSurfaces; ++i) {
            const auto& other = gMtl.surfaces[i];
            if (!other.active) continue;
            const uint32_t ix0 = std::max(x0, other.vramX);
            const uint32_t iy0 = std::max(y0, other.vramY);
            const uint32_t ix1 = std::min(x0 + nw, other.vramX + other.vramW);
            const uint32_t iy1 = std::min(y0 + nh, other.vramY + other.vramH);
            if (ix1 <= ix0 || iy1 <= iy0) continue;
            const uint64_t overlapArea = uint64_t(ix1 - ix0) * uint64_t(iy1 - iy0);
            const uint64_t otherArea = uint64_t(other.vramW) * uint64_t(other.vramH);
            if (otherArea > 0ull && overlapArea * 4ull >= otherArea * 3ull) {
                absorbed[nAbsorb++] = { i, other.lastWriteGen };
                if (other.needsHighPrecision) mergedHighPrec = true;
            }
        }
    }

    if (nAbsorb > 0) {
        std::sort(absorbed, absorbed + nAbsorb, [](const AbsorbItem& a, const AbsorbItem& b) {
            return a.writeGen < b.writeGen;
        });
        if (!gMtl.batches.empty() && gMtl.initialized) {
            for (int k = 0; k < nAbsorb; ++k) {
                if (SurfaceReferencedByPendingBatches(absorbed[k].idx)) {
                    EncodeBatchesToCommandBuffer(false);
                    break;
                }
            }
        }

        uint32_t tw = 0, th = 0;
        CalcScaledSize(nw, nh, tw, th);
        const MTLPixelFormat fmt = ActiveSurfaceFormat(mergedHighPrec);
        id<MTLTexture> newTex = BorrowOrAllocSurfaceTex(tw, th, fmt);
        if (newTex) {
            MetalVramSurface newSurf{};
            newSurf.active = true;
            newSurf.vramX = x0;
            newSurf.vramY = y0;
            newSurf.vramW = nw;
            newSurf.vramH = nh;
            newSurf.texW = tw;
            newSurf.texH = th;
            newSurf.format = fmt;
            newSurf.needsHighPrecision = mergedHighPrec;
            newSurf.colorTex = newTex;
            newSurf.texGen = ++gMtl.surfaceTexGen;
            newSurf.pendingClear = true;
            newSurf.clearColor = MTLClearColorMake(0, 0, 0, 0);
            newSurf.maskKnownZero = true;
            newSurf.pendingDepthClear = true;
            newSurf.lastWriteGen = ++gMtl.vramWriteGen;
            newSurf.lastUsedFrame = gMtl.frameCounter;
            InitSurfaceExactDirtyBits(newSurf);

            bool dstCleared = false;
            const double nsx = double(newSurf.texW) / double(newSurf.vramW);
            const double nsy = double(newSurf.texH) / double(newSurf.vramH);
            for (int k = 0; k < nAbsorb; ++k) {
                MetalVramSurface& other = gMtl.surfaces[absorbed[k].idx];
                const uint32_t ix0 = std::max(newSurf.vramX, other.vramX);
                const uint32_t iy0 = std::max(newSurf.vramY, other.vramY);
                const uint32_t ix1 = std::min(newSurf.vramX + newSurf.vramW, other.vramX + other.vramW);
                const uint32_t iy1 = std::min(newSurf.vramY + newSurf.vramH, other.vramY + other.vramH);
                if (ix1 <= ix0 || iy1 <= iy0) continue;
                const bool coversAllNew =
                    (ix0 == newSurf.vramX && iy0 == newSurf.vramY &&
                     ix1 == (newSurf.vramX + newSurf.vramW) && iy1 == (newSurf.vramY + newSurf.vramH));
                if (other.colorTex && other.pendingClear &&
                    (dstCleared || (!other.baseClearIsBlack && !coversAllNew)) && gMtl.initialized) {
                    EnsureFrameSlotAcquired();
                    BeetleMetal::ScopedGpuPass gp(&gMtl.rt, BeetleMetal::GpuPassStage::Vram);
                    gMtl.rt.EncodeClearTexture(other.colorTex, other.clearColor, false);
                    other.pendingClear = false;
                }
                if (other.colorTex && !other.pendingClear && gMtl.initialized) {
                    const double osx = double(other.texW) / double(other.vramW);
                    const double osy = double(other.texH) / double(other.vramH);
                    if (std::fabs(osx - nsx) < 0.01 && std::fabs(osy - nsy) < 0.01 &&
                        other.format == newSurf.format) {
                        const uint32_t srcOx = std::min(other.texW, uint32_t(std::round(double(ix0 - other.vramX) * osx)));
                        const uint32_t srcOy = std::min(other.texH, uint32_t(std::round(double(iy0 - other.vramY) * osy)));
                        const uint32_t dstOx = std::min(newSurf.texW, uint32_t(std::round(double(ix0 - newSurf.vramX) * nsx)));
                        const uint32_t dstOy = std::min(newSurf.texH, uint32_t(std::round(double(iy0 - newSurf.vramY) * nsy)));
                        const uint32_t wantW = uint32_t(std::round(double(ix1 - ix0) * nsx));
                        const uint32_t wantH = uint32_t(std::round(double(iy1 - iy0) * nsy));
                        const uint32_t cw = std::min(wantW, std::min(other.texW - srcOx, newSurf.texW - dstOx));
                        const uint32_t ch = std::min(wantH, std::min(other.texH - srcOy, newSurf.texH - dstOy));
                        if (cw > 0u && ch > 0u) {
                            EnsureFrameSlotAcquired();
                            BeetleMetal::ScopedGpuPass gp(&gMtl.rt, BeetleMetal::GpuPassStage::Vram);
                            if (!dstCleared && !coversAllNew) {
                                gMtl.rt.EncodeClearTexture(newSurf.colorTex, MTLClearColorMake(0, 0, 0, 0), false);
                            }
                            BeetleMetal::TexToTexCopyItem ci{};
                            ci.srcX = srcOx; ci.srcY = srcOy;
                            ci.dstX = dstOx; ci.dstY = dstOy;
                            ci.w = cw;       ci.h = ch;
                            gMtl.rt.EncodeCopyTextureToTexture(other.colorTex, newSurf.colorTex, &ci, 1u);
                            dstCleared = true;
                            newSurf.pendingClear = false;
                        }
                    } else {
                        const float srcUv[4] = {
                            float(ix0 - other.vramX) / float(other.vramW),
                            float(iy0 - other.vramY) / float(other.vramH),
                            float(ix1 - ix0) / float(other.vramW),
                            float(iy1 - iy0) / float(other.vramH),
                        };
                        const float dstVp[4] = {
                            float(ix0 - newSurf.vramX) / float(newSurf.vramW),
                            float(iy0 - newSurf.vramY) / float(newSurf.vramH),
                            float(ix1 - ix0) / float(newSurf.vramW),
                            float(iy1 - iy0) / float(newSurf.vramH),
                        };
                        EnsureFrameSlotAcquired();
                        BeetleMetal::ScopedGpuPass gp(&gMtl.rt, BeetleMetal::GpuPassStage::Vram);
                        EncodeCrossFormatBlit(other.colorTex, srcUv, newSurf.colorTex, dstVp, !dstCleared);
                        dstCleared = true;
                        newSurf.pendingClear = false;
                    }
                    newSurf.maskKnownZero = newSurf.maskKnownZero && other.maskKnownZero;
                    newSurf.lastDrawGen = std::max(newSurf.lastDrawGen, other.lastDrawGen);
                    MarkSurfaceEverDrawnRect(newSurf, ix0, iy0, ix1 - ix0, iy1 - iy0);
                    TransferSurfaceDirtySubRect(other, newSurf, ix0, iy0, ix1, iy1);
                } else if (!dstCleared && other.pendingClear && (coversAllNew || other.baseClearIsBlack)) {
                    if (coversAllNew) {
                        newSurf.clearColor = other.clearColor;
                        newSurf.baseClearIsBlack = (other.clearColor.red == 0.0 &&
                                                    other.clearColor.green == 0.0 &&
                                                    other.clearColor.blue == 0.0);
                    }
                    newSurf.lastDrawGen = std::max(newSurf.lastDrawGen, other.lastDrawGen);
                    TransferSurfaceDirtySubRect(other, newSurf, ix0, iy0, ix1, iy1);
                }
            }

            // Evict absorbed surfaces in ascending lastWriteGen order (preserves any <25% outside
            // dirty strip back to vram16Tex and immediately frees their 30+ MiB textures).
            for (int k = 0; k < nAbsorb; ++k) {
                EvictSurfaceSafe(absorbed[k].idx, true);
            }
            const int pick = absorbed[0].idx;
            gMtl.surfaces[pick] = std::move(newSurf);
            EnsureDepthTexture(gMtl.surfaces[pick], false);
            return pick;
        }
        // Allocation fallback under memory pressure: evict absorbed surfaces first to reclaim RAM
        for (int k = 0; k < nAbsorb; ++k) {
            EvictSurfaceSafe(absorbed[k].idx, true);
        }
    }

    // Pick a free slot, or safely evict the least-recently-used non-displayed, non-pending slot
    int pick = -1;
    uint64_t oldest = UINT64_MAX;
    for (int i = 0; i < (int)kMaxSurfaces; ++i) {
        if (!gMtl.surfaces[i].active) { pick = i; break; }
        if (i == gMtl.lastDispSurfIdx || SurfaceReferencedByPendingBatches(i)) continue;
        if (gMtl.surfaces[i].lastUsedFrame < oldest) {
            oldest = gMtl.surfaces[i].lastUsedFrame;
            pick = i;
        }
    }
    if (pick < 0) {
        // All 8 active & referenced: pick overall oldest and flush/resolve safely before reuse
        oldest = UINT64_MAX;
        pick = 0;
        for (int i = 0; i < (int)kMaxSurfaces; ++i) {
            if (gMtl.surfaces[i].lastUsedFrame < oldest) {
                oldest = gMtl.surfaces[i].lastUsedFrame;
                pick = i;
            }
        }
    }
    if (gMtl.surfaces[pick].active) {
        EvictSurfaceSafe(pick, false);
    }

    auto& s = gMtl.surfaces[pick];
    s.active = true;
    s.vramX = x0;
    s.vramY = y0;
    s.vramW = nw;
    s.vramH = nh;
    s.lastUsedFrame = gMtl.frameCounter;
    InitSurfaceExactDirtyBits(s);
    s.drawOrderCounter = 0;
    AllocateSurfaceTextures(s, false);
    return pick;
}

static int FindSurfaceContainingRect(uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    int best = -1;
    uint64_t bestDrawGen = 0;
    uint64_t bestArea = UINT64_MAX;
    uint64_t bestWriteGen = 0;
    for (int i = 0; i < (int)kMaxSurfaces; ++i) {
        const auto& s = gMtl.surfaces[i];
        if (!s.active || !s.colorTex) continue;
        if (s.vramX <= x && s.vramY <= y &&
            (s.vramX + s.vramW) >= (x + w) && (s.vramY + s.vramH) >= (y + h)) {
            const uint64_t area = uint64_t(s.vramW) * uint64_t(s.vramH);
            const bool better =
                (best < 0) ||
                (s.lastDrawGen > bestDrawGen) ||
                (s.lastDrawGen == bestDrawGen && area < bestArea) ||
                (s.lastDrawGen == bestDrawGen && area == bestArea && s.lastWriteGen >= bestWriteGen);
            if (better) {
                best = i;
                bestDrawGen = s.lastDrawGen;
                bestArea = area;
                bestWriteGen = s.lastWriteGen;
            }
        }
    }
    return best;
}

static int FindSurfaceOverlappingRect(uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    int best = -1;
    uint64_t bestArea = 0;
    uint64_t bestDrawGen = 0;
    uint64_t bestWriteGen = 0;
    for (int i = 0; i < (int)kMaxSurfaces; ++i) {
        const auto& s = gMtl.surfaces[i];
        if (!s.active || !s.colorTex) continue;
        const uint32_t ix0 = std::max(x, s.vramX);
        const uint32_t iy0 = std::max(y, s.vramY);
        const uint32_t ix1 = std::min(x + w, s.vramX + s.vramW);
        const uint32_t iy1 = std::min(y + h, s.vramY + s.vramH);
        if (ix1 > ix0 && iy1 > iy0) {
            const uint64_t area = uint64_t(ix1 - ix0) * uint64_t(iy1 - iy0);
            const bool better =
                (best < 0) ||
                (area > bestArea) ||
                (area == bestArea && s.lastDrawGen > bestDrawGen) ||
                (area == bestArea && s.lastDrawGen == bestDrawGen && s.lastWriteGen >= bestWriteGen);
            if (better) {
                best = i;
                bestArea = area;
                bestDrawGen = s.lastDrawGen;
                bestWriteGen = s.lastWriteGen;
            }
        }
    }
    return best;
}

// ============================================================================
// Lot 10/12/18/22/30 CLUT & Exact UV-Box VRAM Texel Classification Cache
// ============================================================================

static uint8_t ClassifyClutRange(uint16_t clutX, uint16_t clutY, uint32_t count) {
    if (gMtl.vramShadow.empty()) return kTexAllFlags;
    const uint16_t* shadow = gMtl.vramShadow.data();
    const uint32_t row = clutY & 511u;
    const uint32_t chunk0 = (clutX & 1023u) >> 4;
    const uint32_t chunks = std::min(64u, (count + 15u) >> 4);
    uint8_t flags = 0;
    for (uint32_t c = 0; c < chunks; ++c) {
        const uint32_t idx = (chunk0 + c) & 63u;
        if (!gMtl.clutRowValid[row][idx]) {
            uint8_t f = 0;
            const uint16_t* ptr = shadow + row * kVramW + idx * 16u;
            for (uint32_t k = 0; k < 16u; ++k) {
                const uint16_t px = ptr[k];
                if (px == 0) f |= kTexHasZero;
                else if (px & 0x8000u) f |= kTexHasStp1;
                else f |= kTexHasStp0;
            }
            gMtl.clutRowFlags[row][idx] = f;
            gMtl.clutRowValid[row][idx] = true;
        }
        flags |= gMtl.clutRowFlags[row][idx];
        if (flags == kTexAllFlags) break;
    }
    return flags;
}

static void InvalidateClutRect(uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    if (!w || !h) return;
    const uint32_t rows = std::min(kVramH, h);
    const uint32_t c0 = (x & 1023u) >> 4;
    const uint32_t cCount = std::min(64u, ((x & 15u) + w + 15u) >> 4);
    for (uint32_t dy = 0; dy < rows; ++dy) {
        uint32_t row = (y + dy) & 511u;
        for (uint32_t dc = 0; dc < cCount; ++dc) {
            gMtl.clutRowValid[row][(c0 + dc) & 63u] = false;
        }
    }
}

// Exact UV-box texel classification (Lots 10/12/18/22/29/30) with 512-entry cache!
// Eliminates false positives from unused 0x0000 / STP=1 entries in sparse CLUTs & 15bpp atlases.
static uint8_t ClassifySampledTexels(uint16_t pageX, uint16_t pageY,
                                     uint16_t clutX, uint16_t clutY,
                                     uint16_t minU, uint16_t minV,
                                     uint16_t maxU, uint16_t maxV,
                                     uint8_t depthShift, bool filtered,
                                     bool hasGpuResolvedOverlap) {
    // If GPU vram16Tex holds async-resolved pixels not synced to CPU vramShadow, stay conservative
    // (100% faithful with ZERO GPU->CPU stall!).
    if (gMtl.vramShadow.empty() || hasGpuResolvedOverlap) return kTexAllFlags;
    const uint16_t* shadow = gMtl.vramShadow.data();
    // Fast CLUT check first for 4bpp/8bpp
    uint8_t clutFlags = kTexAllFlags;
    if (depthShift == 2u || depthShift == 1u) {
        clutFlags = ClassifyClutRange(clutX, clutY, (depthShift == 2u) ? 16u : 256u);
        // If CLUT itself has only one category (e.g. purely solid STP=0), no texel scan needed!
        if ((clutFlags & (clutFlags - 1u)) == 0u) return clutFlags;
    }

    // Every texture filter in psx_vram_raster.metal clamps strictly inside [minU..maxU, minV..maxV]
    // before applying GP0(E2h) texture-window masking, so scanning exact post-window texels never
    // misses a sampled texel and unlocks Early-Z / HSR even on texture-windowed repeating layers!
    (void)filtered;
    const bool twNoop = (gMtl.twMaskX == 0xFF && gMtl.twMaskY == 0xFF && gMtl.twOrX == 0 && gMtl.twOrY == 0);

    const int u0 = std::clamp<int>(minU, 0, 255);
    const int v0 = std::clamp<int>(minV, 0, 255);
    const int u1 = std::clamp<int>(maxU, u0, 255);
    const int v1 = std::clamp<int>(maxV, v0, 255);
    const uint32_t area = uint32_t(u1 - u0 + 1) * uint32_t(v1 - v0 + 1);
    if (area == 0u || area > 65536u) return clutFlags;

    const uint32_t twPacked = twNoop
        ? 0x0000FFFFu
        : (uint32_t(gMtl.twMaskX) |
           (uint32_t(gMtl.twMaskY) << 8) |
           (uint32_t(gMtl.twOrX) << 16) |
           (uint32_t(gMtl.twOrY) << 24));

    uint32_t verU0 = uint32_t(u0), verU1 = uint32_t(u1);
    uint32_t verV0 = uint32_t(v0), verV1 = uint32_t(v1);
    uint8_t uniqU[256];
    uint8_t uniqV[256];
    uint32_t nUniqU = 0u, nUniqV = 0u;
    if (!twNoop) {
        uint64_t uBits[4] = {};
        for (int u = u0; u <= u1; ++u) {
            const uint32_t eu = (uint32_t(u) & gMtl.twMaskX) | gMtl.twOrX;
            uBits[eu >> 6] |= (1ull << (eu & 63u));
        }
        for (uint32_t w = 0u; w < 4u; ++w) {
            uint64_t bits = uBits[w];
            while (bits) {
                const uint32_t b = (uint32_t)__builtin_ctzll(bits);
                bits &= (bits - 1ull);
                uniqU[nUniqU++] = uint8_t((w << 6) | b);
            }
        }
        uint64_t vBits[4] = {};
        for (int v = v0; v <= v1; ++v) {
            const uint32_t ev = (uint32_t(v) & gMtl.twMaskY) | gMtl.twOrY;
            vBits[ev >> 6] |= (1ull << (ev & 63u));
        }
        for (uint32_t w = 0u; w < 4u; ++w) {
            uint64_t bits = vBits[w];
            while (bits) {
                const uint32_t b = (uint32_t)__builtin_ctzll(bits);
                bits &= (bits - 1ull);
                uniqV[nUniqV++] = uint8_t((w << 6) | b);
            }
        }
        if (nUniqU == 0u || nUniqV == 0u) return clutFlags;
        verU0 = uniqU[0];
        verU1 = uniqU[nUniqU - 1u];
        verV0 = uniqV[0];
        verV1 = uniqV[nUniqV - 1u];
    }

    // 2048-entry 2-way set-associative cache validated by O(1) 64x64 tile + CLUT-chunk version hash
    const uint64_t key =
        (uint64_t(pageX & 1023u)) |
        (uint64_t(pageY & 511u) << 10) |
        (uint64_t(u0 & 255u) << 19) |
        (uint64_t(v0 & 255u) << 27) |
        (uint64_t(u1 & 255u) << 35) |
        (uint64_t(v1 & 255u) << 43) |
        (uint64_t(depthShift & 3u) << 51) |
        (uint64_t(((clutX >> 4) ^ (clutY << 2)) & 0x7FFu) << 53);
    const uint32_t verHash = HashSampledVramVersions(
        pageX, pageY, clutX, clutY, verU0, verV0, verU1, verV1, depthShift);
    const uint32_t set = uint32_t((key ^ (key >> 19) ^ (key >> 37) ^ (uint64_t(twPacked) * 2654435761ull)) & (kTexClassCacheSets - 1u));
    const uint32_t baseSlot = set * 2u;
    for (uint32_t way = 0u; way < 2u; ++way) {
        const TexClassCacheEntry& ce = gMtl.texClassCache[baseSlot + way];
        if (ce.valid && ce.key == key && ce.tileVerHash == verHash && ce.twPacked == twPacked) {
            gMtl.texClassCacheVictim[set] = uint8_t(way ^ 1u);
            return ce.flags;
        }
    }
    uint32_t writeWay = gMtl.texClassCacheVictim[set] & 1u;
    if (!gMtl.texClassCache[baseSlot].valid) {
        writeWay = 0u;
    } else if (!gMtl.texClassCache[baseSlot + 1u].valid) {
        writeWay = 1u;
    }
    TexClassCacheEntry& ce = gMtl.texClassCache[baseSlot + writeWay];
    gMtl.texClassCacheVictim[set] = uint8_t(writeWay ^ 1u);

    const uint64_t clsT0 = NowUptimeNs();
    uint8_t flags = 0;
    const uint16_t* clutRow = shadow + (clutY & 511u) * kVramW;
    if (twNoop) {
        if (depthShift == 2u) {
            for (int v = v0; v <= v1 && flags != clutFlags; ++v) {
                const uint16_t* row = shadow + ((pageY + uint32_t(v)) & 511u) * kVramW;
                for (int u = u0; u <= u1; ++u) {
                    const uint16_t word = row[(pageX + (uint32_t(u) >> 2)) & 1023u];
                    const uint32_t idx = (word >> ((uint32_t(u) & 3u) * 4u)) & 0xFu;
                    const uint16_t px = clutRow[(clutX + idx) & 1023u];
                    if (px == 0) flags |= kTexHasZero;
                    else if (px & 0x8000u) flags |= kTexHasStp1;
                    else flags |= kTexHasStp0;
                    if (flags == clutFlags) break;
                }
            }
        } else if (depthShift == 1u) {
            for (int v = v0; v <= v1 && flags != clutFlags; ++v) {
                const uint16_t* row = shadow + ((pageY + uint32_t(v)) & 511u) * kVramW;
                for (int u = u0; u <= u1; ++u) {
                    const uint16_t word = row[(pageX + (uint32_t(u) >> 1)) & 1023u];
                    const uint32_t idx = (word >> ((uint32_t(u) & 1u) * 8u)) & 0xFFu;
                    const uint16_t px = clutRow[(clutX + idx) & 1023u];
                    if (px == 0) flags |= kTexHasZero;
                    else if (px & 0x8000u) flags |= kTexHasStp1;
                    else flags |= kTexHasStp0;
                    if (flags == clutFlags) break;
                }
            }
        } else {
            for (int v = v0; v <= v1 && flags != clutFlags; ++v) {
                const uint16_t* row = shadow + ((pageY + uint32_t(v)) & 511u) * kVramW;
                for (int u = u0; u <= u1; ++u) {
                    const uint16_t px = row[(pageX + uint32_t(u)) & 1023u];
                    if (px == 0) flags |= kTexHasZero;
                    else if (px & 0x8000u) flags |= kTexHasStp1;
                    else flags |= kTexHasStp0;
                    if (flags == clutFlags) break;
                }
            }
        }
    } else if (depthShift == 2u) {
        for (uint32_t iv = 0u; iv < nUniqV && flags != clutFlags; ++iv) {
            const uint16_t* row = shadow + ((pageY + uint32_t(uniqV[iv])) & 511u) * kVramW;
            for (uint32_t iu = 0u; iu < nUniqU; ++iu) {
                const uint32_t eu = uniqU[iu];
                const uint16_t word = row[(pageX + (eu >> 2)) & 1023u];
                const uint32_t idx = (word >> ((eu & 3u) * 4u)) & 0xFu;
                const uint16_t px = clutRow[(clutX + idx) & 1023u];
                if (px == 0) flags |= kTexHasZero;
                else if (px & 0x8000u) flags |= kTexHasStp1;
                else flags |= kTexHasStp0;
                if (flags == clutFlags) break;
            }
        }
    } else if (depthShift == 1u) {
        for (uint32_t iv = 0u; iv < nUniqV && flags != clutFlags; ++iv) {
            const uint16_t* row = shadow + ((pageY + uint32_t(uniqV[iv])) & 511u) * kVramW;
            for (uint32_t iu = 0u; iu < nUniqU; ++iu) {
                const uint32_t eu = uniqU[iu];
                const uint16_t word = row[(pageX + (eu >> 1)) & 1023u];
                const uint32_t idx = (word >> ((eu & 1u) * 8u)) & 0xFFu;
                const uint16_t px = clutRow[(clutX + idx) & 1023u];
                if (px == 0) flags |= kTexHasZero;
                else if (px & 0x8000u) flags |= kTexHasStp1;
                else flags |= kTexHasStp0;
                if (flags == clutFlags) break;
            }
        }
    } else {
        for (uint32_t iv = 0u; iv < nUniqV && flags != clutFlags; ++iv) {
            const uint16_t* row = shadow + ((pageY + uint32_t(uniqV[iv])) & 511u) * kVramW;
            for (uint32_t iu = 0u; iu < nUniqU; ++iu) {
                const uint16_t px = row[(pageX + uint32_t(uniqU[iu])) & 1023u];
                if (px == 0) flags |= kTexHasZero;
                else if (px & 0x8000u) flags |= kTexHasStp1;
                else flags |= kTexHasStp0;
                if (flags == clutFlags) break;
            }
        }
    }

    ce.key = key;
    ce.tileVerHash = verHash;
    ce.twPacked = twPacked;
    ce.flags = flags;
    ce.valid = true;
    gMtl.winTexClassNs += (NowUptimeNs() - clsT0);
    return flags;
}

// ============================================================================
// Flush Queued Batches to Metal Command Buffer
// ============================================================================

static void ResetBatchVramReadBounds() {
    gMtl.batchReadsVram = false;
    gMtl.batchReadBlocks = BlockMask{};
    std::memset(gMtl.batchReadRow16x1, 0, sizeof(gMtl.batchReadRow16x1));
    gMtl.batchReadRectCount = 0;
    gMtl.batchReadRectsOverflow = false;
}

static void ExpandBatchVramReadRect(uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    if (!w || !h) return;
    gMtl.batchReadsVram = true;
    BlockMaskOrRect(gMtl.batchReadBlocks, x, y, w, h);
    VramRect subs[4];
    const int nSub = SplitVramRect(x, y, w, h, subs);
    for (int r = 0; r < nSub; ++r) {
        const auto& sr = subs[r];
        const uint32_t bx0 = sr.x >> 4;
        const uint32_t bx1 = (sr.x + sr.w + 15u) >> 4;
        const uint64_t xBits = MakeBlockRowBits(bx0, bx1 - bx0);
        const uint32_t ryEnd = std::min(kVramH, sr.y + sr.h);
        for (uint32_t ry = sr.y; ry < ryEnd; ++ry) {
            gMtl.batchReadRow16x1[ry] |= xBits;
        }
        if (gMtl.batchReadRectsOverflow) continue;
        bool covered = false;
        for (uint32_t i = gMtl.batchReadRectCount; i > 0u; --i) {
            const auto& e = gMtl.batchReadRects[i - 1u];
            if (sr.x >= e.x && sr.y >= e.y &&
                (sr.x + sr.w) <= (e.x + e.w) && (sr.y + sr.h) <= (e.y + e.h)) {
                covered = true;
                break;
            }
        }
        if (covered) continue;
        if (gMtl.batchReadRectCount < MetalRHIState::kMaxBatchReadRects) {
            gMtl.batchReadRects[gMtl.batchReadRectCount++] = sr;
        } else {
            gMtl.batchReadRectsOverflow = true;
        }
    }
}

static bool BatchReadBlocksOverlap(uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    if (!gMtl.batchReadsVram || !w || !h) return false;
    if (!BlockMaskOverlapsRect(gMtl.batchReadBlocks, x, y, w, h)) return false;
    VramRect qSubs[4];
    const int nQ = SplitVramRect(x, y, w, h, qSubs);
    // Exact 16x1 scanline filter: eliminates false 16x16 block-row overlaps (e.g. y=215 framebuffer
    // vs y=216 CLUT row on Crash Bandicoot PAL) even on 500+ draw frames!
    bool anyScanlineOverlap = false;
    for (int q = 0; q < nQ && !anyScanlineOverlap; ++q) {
        const auto& qr = qSubs[q];
        const uint32_t bx0 = qr.x >> 4;
        const uint32_t bx1 = (qr.x + qr.w + 15u) >> 4;
        const uint64_t qxBits = MakeBlockRowBits(bx0, bx1 - bx0);
        const uint32_t ryEnd = std::min(kVramH, qr.y + qr.h);
        for (uint32_t ry = qr.y; ry < ryEnd; ++ry) {
            if ((gMtl.batchReadRow16x1[ry] & qxBits) != 0ull) {
                anyScanlineOverlap = true;
                break;
            }
        }
    }
    if (!anyScanlineOverlap) return false;
    // 16-px X-aligned writes (e.g. every PS1 GP0 02h fill_rect) are already exact at 16x1 granularity
    if (((x | w) & 15u) == 0u || gMtl.batchReadRectsOverflow) return true;
    for (int q = 0; q < nQ; ++q) {
        const auto& qr = qSubs[q];
        const uint32_t qx1 = qr.x + qr.w;
        const uint32_t qy1 = qr.y + qr.h;
        for (uint32_t i = 0; i < gMtl.batchReadRectCount; ++i) {
            const auto& rr = gMtl.batchReadRects[i];
            if (qr.x < (rr.x + rr.w) && qx1 > rr.x &&
                qr.y < (rr.y + rr.h) && qy1 > rr.y) {
                return true;
            }
        }
    }
    return false;
}

// Asynchronous WAR hazard resolution: encodes pending draw batches onto activeFrameCmd
// BEFORE the subsequent VRAM upload blit — ZERO [cmd commit] and ZERO [cmd waitUntilCompleted]!
static void FlushPendingBatchesIfVramOverlap(uint16_t x, uint16_t y, uint16_t w, uint16_t h) {
    if (gMtl.batches.empty() || !gMtl.batchReadsVram || !gMtl.initialized || !w || !h) return;
    if (!BatchReadBlocksOverlap(x, y, w, h)) return;
    EncodeBatchesToCommandBuffer(false);
}

static inline uint64_t MakePreFilterKey(uint8_t tier, uint8_t filter, uint8_t depthShift,
                                        uint16_t pageX, uint16_t pageY,
                                        uint16_t clutX, uint16_t clutY,
                                        uint8_t blkU0, uint8_t blkV0) {
    return uint64_t(pageX & 1023u) |
           (uint64_t(pageY & 511u) << 10) |
           (uint64_t(clutX & 1023u) << 19) |
           (uint64_t(clutY & 511u) << 29) |
           (uint64_t((blkU0 >> 6) & 3u) << 38) |
           (uint64_t((blkV0 >> 6) & 3u) << 40) |
           (uint64_t(tier & 3u) << 42) |
           (uint64_t(depthShift & 3u) << 44) |
           (uint64_t(filter & 7u) << 46);
}

static inline uint32_t HashPreFilterKey(uint64_t k) {
    k ^= k >> 33;
    k *= 0xff51afd7ed558ccdULL;
    k ^= k >> 33;
    return uint32_t(k) & (kPreFilterHashSize - 1u);
}

static int PreFilterHashFind(uint64_t key) {
    constexpr uint32_t mask = kPreFilterHashSize - 1u;
    uint32_t idx = HashPreFilterKey(key);
    for (uint32_t step = 0u; step < kPreFilterHashSize; ++step) {
        const int16_t s = gMtl.preFilterHash[idx];
        if (s < 0) return -1;
        if (gMtl.preFilterSlots[s].valid && gMtl.preFilterSlots[s].key == key) {
            return int(s);
        }
        idx = (idx + 1u) & mask;
    }
    return -1;
}

static void PreFilterHashInsert(uint64_t key, int16_t slotIdx) {
    constexpr uint32_t mask = kPreFilterHashSize - 1u;
    uint32_t idx = HashPreFilterKey(key);
    for (uint32_t step = 0u; step < kPreFilterHashSize; ++step) {
        if (gMtl.preFilterHash[idx] < 0) {
            gMtl.preFilterHash[idx] = slotIdx;
            return;
        }
        idx = (idx + 1u) & mask;
    }
}

static void PreFilterHashErase(uint64_t key, int16_t slotIdx) {
    constexpr uint32_t mask = kPreFilterHashSize - 1u;
    uint32_t idx = HashPreFilterKey(key);
    uint32_t found = kPreFilterHashSize;
    for (uint32_t step = 0u; step < kPreFilterHashSize; ++step) {
        const int16_t s = gMtl.preFilterHash[idx];
        if (s < 0) return;
        if (s == slotIdx) {
            found = idx;
            break;
        }
        idx = (idx + 1u) & mask;
    }
    if (found == kPreFilterHashSize) return;
    uint32_t hole = found;
    uint32_t cur = (hole + 1u) & mask;
    while (gMtl.preFilterHash[cur] >= 0) {
        const int16_t curSlot = gMtl.preFilterHash[cur];
        const uint32_t home = HashPreFilterKey(gMtl.preFilterSlots[curSlot].key);
        if (((hole - home) & mask) < ((cur - home) & mask)) {
            gMtl.preFilterHash[hole] = curSlot;
            hole = cur;
        }
        cur = (cur + 1u) & mask;
    }
    gMtl.preFilterHash[hole] = -1;
}

static void InvalidatePreFilterCache() {
    for (auto& sl : gMtl.preFilterSlots) {
        sl = PreFilterSlot{};
    }
    std::fill_n(gMtl.preFilterPageMode, kPreFilterTotalPages, kPreFilterPageFree);
    std::fill_n(gMtl.preFilterHash, kPreFilterHashSize, int16_t(-1));
    gMtl.preFilterTier1Count = 0;
    gMtl.preFilterTier2Count = 0;
    gMtl.pendingPreFilterBakes.clear();
}

static void ReleasePreFilterAtlas() {
    InvalidatePreFilterCache();
    if (gMtl.preFilterAtlasTex) {
        gMtl.rt.RetireAllocation(gMtl.preFilterAtlasTex);
        gMtl.preFilterAtlasTex = nil;
    }
}

static bool EnsurePreFilterAtlas() {
    if (!gMtl.device || !gMtl.preFilterBakePso) return false;
    if (gMtl.preFilterAtlasTex) return true;
    MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                  width:kPreFilterAtlasW
                                                                                 height:kPreFilterAtlasH
                                                                              mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
    id<MTLTexture> tex = [gMtl.device newTextureWithDescriptor:td];
    if (!tex) return false;
    gMtl.rt.TrackAllocation(tex);
    gMtl.preFilterAtlasTex = tex;
    InvalidatePreFilterCache();
    return true;
}

static void FlushPendingPreFilterBakesToCmd() {
    if (gMtl.pendingPreFilterBakes.empty()) return;
    if (!gMtl.preFilterBakePso || !gMtl.preFilterAtlasTex || !gMtl.vram16Tex) {
        InvalidatePreFilterCache();
        return;
    }
    EnsureFrameSlotAcquired();
    const size_t total = gMtl.pendingPreFilterBakes.size();
    static constexpr size_t kChunkMax = 64u;
    BeetleMetal::MetalRuntime::ComputeDispatchItem items[kChunkMax];
    size_t pos = 0u;
    while (pos < total) {
        const size_t n = std::min(kChunkMax, total - pos);
        for (size_t i = 0; i < n; ++i) {
            const auto& bp = gMtl.pendingPreFilterBakes[pos + i];
            const uint32_t blkSize = bp.src_info.w & 0xFFFFu;
            items[i] = { &bp, sizeof(bp), blkSize, blkSize };
        }
        {
            BeetleMetal::ScopedGpuPass gp(&gMtl.rt, BeetleMetal::GpuPassStage::Vram);
            gMtl.rt.EncodeComputeDispatchBatch(
                gMtl.preFilterBakePso, gMtl.vram16Tex, gMtl.preFilterAtlasTex, nil, items, n, 8u, 8u);
        }
        pos += n;
    }
    gMtl.pendingPreFilterBakes.clear();
}

static void ReleaseBatchResources() {
    for (auto& b : gMtl.batches) {
        if (b.hdImage) {
#ifdef TEXTURE_DUMPING_ENABLED
            MtlTTRelease(nullptr, reinterpret_cast<TTGpuImage*>(b.hdImage));
#endif
            b.hdImage = nullptr;
        }
    }
    gMtl.batches.clear();
    if (!gMtl.pendingPreFilterBakes.empty()) {
        InvalidatePreFilterCache();
    }
    gMtl.preFilterBatchEpoch++;
    if (gMtl.preFilterBatchEpoch == 0u) {
        InvalidatePreFilterCache();
        gMtl.preFilterBatchEpoch = 1u;
    }
    ResetBatchVramReadBounds();
    for (auto& s : gMtl.surfaces) {
        s.passHasFullOpaqueCover = false;
        s.passHasCoverAllDrawnBlack = false;
        s.passHasNonCoverDraw = false;
        s.passHasPgxpZ = false;
        s.coverValid = false;
    }
}

static void EncodeBatchesToCommandBuffer(bool isEndOfFrame) {
    const uint64_t encT0 = NowUptimeNs();
    if (gMtl.pendingVramBlits.empty() && gMtl.batches.empty()) {
        gMtl.winEncodeNs += (NowUptimeNs() - encT0);
        return;
    }
    EnsureFrameSlotAcquired();
    FlushPendingVramBlitsToCmd();
    if (gMtl.batches.empty()) {
        gMtl.winEncodeNs += (NowUptimeNs() - encT0);
        return;
    }
    if (!gMtl.rt.EnsureFrameCommandBuffer()) {
        ReleaseBatchResources();
        gMtl.winEncodeNs += (NowUptimeNs() - encT0);
        return;
    }
    FlushPendingPreFilterBakesToCmd();

    const int rasterTsToken = gMtl.rt.BeginGpuPass(BeetleMetal::GpuPassStage::Raster);
    id<MTLBuffer> vbuf = gMtl.vertexRing[gMtl.ringIndex];
    const bool useM4 = gMtl.rt.IsMetal4Active();
    int activeSurface = -1;
    bool activeHasDepth = false;
    id enc4 = nil;
    id<MTLRenderCommandEncoder> enc3 = nil;
    id<MTLRenderPipelineState> boundPso = nil;
    uint64_t boundPsoMapKey = 0;
    bool hasBoundPsoKey = false;
    bool vramBound = false;
    bool prefilterBound = false;
    id<MTLTexture> boundHdTex = nil;
    id<MTLTexture> boundFbTex = nil;
    bool hasBoundScissor = false;
    MTLScissorRect boundScissor{ 0, 0, 0, 0 };
    bool hasBoundUniforms = false;
    PSXDrawUniforms boundUniforms{};

    auto closeEncoder = [&]() {
        if (enc4) {
#if BEETLE_HAVE_MTL4_SDK
            if (@available(iOS 26.0, *)) {
                id<MTL4RenderCommandEncoder> e4 = (id<MTL4RenderCommandEncoder>)enc4;
                // No PS1/post vertex shader reads GPU-written surfaces or VRAM textures, so
                // omitting MTLStageVertex lets Apple GPU vertex/tiling of the next pass overlap
                // freely with fragment/writeback of this raster pass.
                [e4 barrierAfterStages:MTLStageFragment
                     beforeQueueStages:(MTLStageFragment | MTLStageDispatch | MTLStageBlit)
                     visibilityOptions:MTL4VisibilityOptionDevice];
                [e4 endEncoding];
            }
#endif
            enc4 = nil;
        }
        if (enc3) {
            [enc3 endEncoding];
            enc3 = nil;
        }
        boundPso = nil;
        hasBoundPsoKey = false;
        vramBound = false;
        prefilterBound = false;
        boundHdTex = nil;
        boundFbTex = nil;
        hasBoundScissor = false;
        hasBoundUniforms = false;
        activeSurface = -1;
        activeHasDepth = false;
    };

    // Determine per-surface whether this pass actually needs a 32-bit PGXP depth buffer.
    // Pure 2D passes use monotonically decreasing painterZ (LessEqual always passes), so
    // omitting Depth32Float cuts Apple TBDR tile memory by 3x (2 B/px vs 6 B/px), skips
    // 14.7M depth clears/writes per pass, and lets TBDR skip untouched tiles on strip passes!
    const bool wantDepth = (gMtl.cfg.pgxp_depth_buffer != 0);
    bool surfNeedsDepth[kMaxSurfaces] = {};
    if (wantDepth) {
        for (int i = 0; i < (int)kMaxSurfaces; ++i) {
            const auto& s = gMtl.surfaces[i];
            if (s.active && (s.passHasPgxpZ || (s.depthStoragePrivate && !s.pendingDepthClear))) {
                surfNeedsDepth[i] = true;
            }
        }
        for (const auto& b : gMtl.batches) {
            if (b.surfaceIndex >= 0 && b.surfaceIndex < (int)kMaxSurfaces && b.hasPgxpZ) {
                surfNeedsDepth[b.surfaceIndex] = true;
            }
        }
    }

    bool surfStoredForFi[kMaxSurfaces] = {};
    for (const auto& b : gMtl.batches) {
        if (b.surfaceIndex < 0 || b.surfaceIndex >= (int)kMaxSurfaces) continue;
        MetalVramSurface& surf = gMtl.surfaces[b.surfaceIndex];
        if (!surf.colorTex) continue;
        const bool passWantsDepth = surfNeedsDepth[b.surfaceIndex];
        const bool needPersistentDepth = passWantsDepth && !isEndOfFrame && !gMtl.disp24bpp;
        const bool wantFiPrivateDepth = passWantsDepth && isEndOfFrame && !gMtl.disp24bpp &&
                                        (gMtl.cfg.frame_interp_mode != NEO_PS1_FI_OFF) &&
                                        (uint64_t(surf.texW) * uint64_t(surf.texH) <= 22000000ull);
        if (needPersistentDepth || wantFiPrivateDepth) {
            surf.lastDepthSplitFrame = gMtl.frameCounter;
            if (!surf.depthStoragePrivate) {
                // Mid-frame pass split or active FI with PGXP Z-buffer: promote depth to Private storage so Z survives!
                EnsureDepthTexture(surf, true);
            }
        } else if (passWantsDepth && !surf.depthTex) {
            EnsureDepthTexture(surf, false);
        }
        const bool surfHasDepth = (passWantsDepth && surf.depthTex != nil);

        if (activeSurface != b.surfaceIndex || activeHasDepth != surfHasDepth || (!enc4 && !enc3)) {
            closeEncoder();

            MTLLoadAction colorLoad = MTLLoadActionLoad;
            MTLClearColor passClearColor = surf.clearColor;
            if (surf.pendingClear) {
                colorLoad = MTLLoadActionClear;
                surf.pendingClear = false;
            } else if (surf.passHasFullOpaqueCover) {
                // Lot 5/11/14: Full-surface opaque sky/bg draws cover 100% -> skip 64-128 MiB DRAM load!
                colorLoad = MTLLoadActionDontCare;
            } else if (surf.passHasCoverAllDrawnBlack) {
                // Opaque sky/bg cover overwrites 100% of everDrawn pixels while every outside pixel
                // is provably black (0,0,0,0) -> clear in TBDR tile memory (0 DRAM load, bit-exact!).
                colorLoad = MTLLoadActionClear;
                passClearColor = MTLClearColorMake(0.0, 0.0, 0.0, 0.0);
            }
            surf.passHasFullOpaqueCover = false;
            surf.passHasCoverAllDrawnBlack = false;

            MTLLoadAction depthLoad = MTLLoadActionClear;
            MTLStoreAction depthStore = MTLStoreActionDontCare;
            if (surfHasDepth) {
                const bool canLoadDepth = surf.depthStoragePrivate && !surf.pendingDepthClear;
                depthLoad = canLoadDepth ? MTLLoadActionLoad : MTLLoadActionClear;
                const bool needStoreForFi = isEndOfFrame && !gMtl.disp24bpp &&
                                            surf.depthStoragePrivate &&
                                            (gMtl.cfg.frame_interp_mode != NEO_PS1_FI_OFF);
                const bool needStoreDepth = ((!isEndOfFrame || needStoreForFi) && surf.depthStoragePrivate);
                depthStore = needStoreDepth ? MTLStoreActionStore : MTLStoreActionDontCare;
                surf.pendingDepthClear = !needStoreDepth;
                surf.hasValidDepthForPresent = needStoreDepth;
                if (needStoreForFi) {
                    surfStoredForFi[b.surfaceIndex] = true;
                }
            } else {
                surf.hasValidDepthForPresent = false;
            }

            if (useM4) {
#if BEETLE_HAVE_MTL4_SDK
                if (@available(iOS 26.0, *)) {
                    MTL4RenderPassDescriptor* rp = [MTL4RenderPassDescriptor new];
                    rp.colorAttachments[0].texture = surf.colorTex;
                    rp.colorAttachments[0].loadAction = colorLoad;
                    rp.colorAttachments[0].clearColor = passClearColor;
                    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                    if (surfHasDepth) {
                        rp.depthAttachment.texture = surf.depthTex;
                        rp.depthAttachment.loadAction = depthLoad;
                        rp.depthAttachment.clearDepth = 1.0;
                        rp.depthAttachment.storeAction = depthStore;
                    }
                    id<MTL4RenderCommandEncoder> e4 =
                        [(id<MTL4CommandBuffer>)gMtl.rt.ActiveCb4() renderCommandEncoderWithDescriptor:rp];
                    if (gMtl.rt.ConsumeNeedConsumerBarrier()) {
                        [e4 barrierAfterQueueStages:MTLStageAll
                                       beforeStages:(MTLStageVertex | MTLStageFragment)
                                  visibilityOptions:MTL4VisibilityOptionDevice];
                    }
                    if (surfHasDepth) {
                        [e4 setDepthStencilState:gMtl.depthLessEqualWrite];
                    }
                    id<MTL4ArgumentTable> vt = (id<MTL4ArgumentTable>)gMtl.rt.VertArgTable();
                    id<MTL4ArgumentTable> ft = (id<MTL4ArgumentTable>)gMtl.rt.FragArgTable();
                    [vt setAddress:vbuf.gpuAddress atIndex:0];
                    [ft setSamplerState:gMtl.linearSampler.gpuResourceID atIndex:0];
                    [e4 setArgumentTable:vt atStages:MTLRenderStageVertex];
                    [e4 setArgumentTable:ft atStages:MTLRenderStageFragment];
                    enc4 = e4;
                }
#endif
            } else {
                MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = surf.colorTex;
                rp.colorAttachments[0].loadAction = colorLoad;
                rp.colorAttachments[0].clearColor = passClearColor;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                if (surfHasDepth) {
                    rp.depthAttachment.texture = surf.depthTex;
                    rp.depthAttachment.loadAction = depthLoad;
                    rp.depthAttachment.clearDepth = 1.0;
                    rp.depthAttachment.storeAction = depthStore;
                }
                enc3 = [gMtl.rt.ActiveCb3() renderCommandEncoderWithDescriptor:rp];
                if (surfHasDepth) {
                    [enc3 setDepthStencilState:gMtl.depthLessEqualWrite];
                }
                [enc3 setVertexBuffer:vbuf offset:0 atIndex:0];
                [enc3 setFragmentSamplerState:gMtl.linearSampler atIndex:0];
            }
            activeSurface = b.surfaceIndex;
            activeHasDepth = surfHasDepth;
            gMtl.frameRenderPasses++;
        }

        const bool target5551 = (surf.format == MTLPixelFormatA1BGR5Unorm);
        const uint64_t mapKey = MakePsoMapKey(b.psoKey, b.fragPath, b.texFilter, b.texDepth,
                                              b.texWindow, target5551, b.alphaTest, activeHasDepth, surf.format);
        if (!hasBoundPsoKey || mapKey != boundPsoMapKey) {
            const uint32_t fastIdx = uint32_t((mapKey ^ (mapKey >> 11) ^ (mapKey >> 23)) & (kPsoFastCacheSize - 1u));
            PsoFastSlot& fast = gMtl.psoFastCache[fastIdx];
            id<MTLRenderPipelineState> pso = nil;
            if (fast.valid && fast.key == mapKey) {
                pso = fast.pso;
            } else {
                pso = GetOrBuildRenderPSO(
                    b.psoKey, b.fragPath, b.texFilter, b.texDepth, b.texWindow,
                    b.alphaTest, activeHasDepth, surf.format);
                if (pso) {
                    fast.key = mapKey;
                    fast.pso = pso;
                    fast.valid = true;
                }
            }
            if (!pso) continue;
            if (pso != boundPso) {
                if (useM4) {
#if BEETLE_HAVE_MTL4_SDK
                    if (@available(iOS 26.0, *)) {
                        [(id<MTL4RenderCommandEncoder>)enc4 setRenderPipelineState:pso];
                    }
#endif
                } else {
                    [enc3 setRenderPipelineState:pso];
                }
                boundPso = pso;
            }
            boundPsoMapKey = mapKey;
            hasBoundPsoKey = true;
        }

        // Exact PS1 Draw Area Scissor (tightened conservatively to batch geometry when widescreen is off
        // so Apple TBDR skips untouched 32x32 tiles on narrow strip/mosaic Load+Store passes)
        const uint16_t scX0 = b.hasTightBounds ? b.boundX0 : b.clipX0;
        const uint16_t scY0 = b.hasTightBounds ? b.boundY0 : b.clipY0;
        const uint16_t scX1 = b.hasTightBounds ? b.boundX1 : b.clipX1;
        const uint16_t scY1 = b.hasTightBounds ? b.boundY1 : b.clipY1;
        const float sx = float(surf.texW) / float(surf.vramW);
        const float sy = float(surf.texH) / float(surf.vramH);
        const int rx0 = std::max(0, int(std::floor((float(scX0) - float(surf.vramX)) * sx)));
        const int ry0 = std::max(0, int(std::floor((float(scY0) - float(surf.vramY)) * sy)));
        const int rx1 = std::min((int)surf.texW, int(std::ceil((float(scX1 + 1) - float(surf.vramX)) * sx)));
        const int ry1 = std::min((int)surf.texH, int(std::ceil((float(scY1 + 1) - float(surf.vramY)) * sy)));
        if (rx1 <= rx0 || ry1 <= ry0) continue;

        MTLScissorRect sc{ (NSUInteger)rx0, (NSUInteger)ry0, (NSUInteger)(rx1 - rx0), (NSUInteger)(ry1 - ry0) };
        if (!hasBoundScissor || sc.x != boundScissor.x || sc.y != boundScissor.y ||
            sc.width != boundScissor.width || sc.height != boundScissor.height) {
            if (useM4) {
#if BEETLE_HAVE_MTL4_SDK
                if (@available(iOS 26.0, *)) {
                    [(id<MTL4RenderCommandEncoder>)enc4 setScissorRect:sc];
                }
#endif
            } else {
                [enc3 setScissorRect:sc];
            }
            boundScissor = sc;
            hasBoundScissor = true;
        }

        const MTLPrimitiveType pt = (b.primitiveType == 1u) ? MTLPrimitiveTypeLine : MTLPrimitiveTypeTriangle;
        if (useM4) {
#if BEETLE_HAVE_MTL4_SDK
            if (@available(iOS 26.0, *)) {
                id<MTL4ArgumentTable> vt = (id<MTL4ArgumentTable>)gMtl.rt.VertArgTable();
                id<MTL4ArgumentTable> ft = (id<MTL4ArgumentTable>)gMtl.rt.FragArgTable();
                if (!hasBoundUniforms || std::memcmp(&b.uniforms, &boundUniforms, sizeof(boundUniforms)) != 0) {
                    const uint64_t uAddr = gMtl.rt.AllocUniform(&b.uniforms, sizeof(b.uniforms));
                    [vt setAddress:uAddr atIndex:1];
                    [ft setAddress:uAddr atIndex:1];
                    boundUniforms = b.uniforms;
                    hasBoundUniforms = true;
                }
                if ((b.psoKey & (1u << 0)) != 0u && (b.psoKey & (1u << 6)) == 0u && !vramBound) {
                    [ft setTexture:gMtl.vram16Tex.gpuResourceID atIndex:0];
                    vramBound = true;
                }
                if ((b.psoKey & (1u << 4)) != 0u) {
                    id<MTLTexture> hdTex = (b.hdImage && b.hdImage->texture) ? b.hdImage->texture : gMtl.dummyTex;
                    if (hdTex != boundHdTex) {
                        [ft setTexture:hdTex.gpuResourceID atIndex:1];
                        boundHdTex = hdTex;
                    }
                }
                if ((b.psoKey & (1u << 5)) != 0u) {
                    id<MTLTexture> fbTex = (b.feedbackSurfaceIndex >= 0 && gMtl.surfaces[b.feedbackSurfaceIndex].colorTex)
                                               ? gMtl.surfaces[b.feedbackSurfaceIndex].colorTex
                                               : gMtl.dummyTex;
                    if (fbTex != boundFbTex) {
                        [ft setTexture:fbTex.gpuResourceID atIndex:2];
                        boundFbTex = fbTex;
                    }
                }
                if ((b.psoKey & (1u << 6)) != 0u && !prefilterBound) {
                    id<MTLTexture> pfTex = gMtl.preFilterAtlasTex ? gMtl.preFilterAtlasTex : gMtl.dummyTex;
                    [ft setTexture:pfTex.gpuResourceID atIndex:3];
                    prefilterBound = true;
                }
                [(id<MTL4RenderCommandEncoder>)enc4 drawPrimitives:pt vertexStart:b.firstVertex vertexCount:b.vertexCount];
            }
#endif
        } else {
            if (!hasBoundUniforms || std::memcmp(&b.uniforms, &boundUniforms, sizeof(boundUniforms)) != 0) {
                [enc3 setVertexBytes:&b.uniforms length:sizeof(b.uniforms) atIndex:1];
                [enc3 setFragmentBytes:&b.uniforms length:sizeof(b.uniforms) atIndex:1];
                boundUniforms = b.uniforms;
                hasBoundUniforms = true;
            }
            // Lot 28 L12: omit dead texture bindings on untextured/non-HD/non-feedback batches
            if ((b.psoKey & (1u << 0)) != 0u && (b.psoKey & (1u << 6)) == 0u && !vramBound) {
                [enc3 setFragmentTexture:gMtl.vram16Tex atIndex:0];
                vramBound = true;
            }
            if ((b.psoKey & (1u << 4)) != 0u) {
                id<MTLTexture> hdTex = (b.hdImage && b.hdImage->texture) ? b.hdImage->texture : gMtl.dummyTex;
                if (hdTex != boundHdTex) {
                    [enc3 setFragmentTexture:hdTex atIndex:1];
                    boundHdTex = hdTex;
                }
            }
            if ((b.psoKey & (1u << 5)) != 0u) {
                id<MTLTexture> fbTex = (b.feedbackSurfaceIndex >= 0 && gMtl.surfaces[b.feedbackSurfaceIndex].colorTex)
                                           ? gMtl.surfaces[b.feedbackSurfaceIndex].colorTex
                                           : gMtl.dummyTex;
                if (fbTex != boundFbTex) {
                    [enc3 setFragmentTexture:fbTex atIndex:2];
                    boundFbTex = fbTex;
                }
            }
            if ((b.psoKey & (1u << 6)) != 0u && !prefilterBound) {
                id<MTLTexture> pfTex = gMtl.preFilterAtlasTex ? gMtl.preFilterAtlasTex : gMtl.dummyTex;
                [enc3 setFragmentTexture:pfTex atIndex:3];
                prefilterBound = true;
            }
            [enc3 drawPrimitives:pt vertexStart:b.firstVertex vertexCount:b.vertexCount];
        }
        gMtl.frameDrawCalls++;
        gMtl.frameVertices += b.vertexCount;
    }

    closeEncoder();
    if (isEndOfFrame) {
        // Depth stored at end-of-frame is consumed only by this frame's MetalFX FI pass;
        // ensure the next frame always starts with a fresh depth clear instead of loading stale Z.
        for (int i = 0; i < (int)kMaxSurfaces; ++i) {
            if (surfStoredForFi[i]) {
                gMtl.surfaces[i].pendingDepthClear = true;
            }
        }
    }
    gMtl.rt.EndGpuPass(rasterTsToken);
    ReleaseBatchResources();
    gMtl.winEncodeNs += (NowUptimeNs() - encT0);
}

// ============================================================================
// Multi-Surface Provenance-Ordered Async Resolve High-Res -> Private R16Uint VRAM
// ============================================================================

static void ClearResolvedSurfaceRectMetadata(MetalVramSurface& s,
                                             uint32_t ix, uint32_t iy, uint32_t iw, uint32_t ih) {
    // Clear every 16x16 block where [ix..ix+iw, iy..iy+ih] covers 100% of surface s's pixels
    // (handles unaligned surface edges like 512x216 cleanly without leaving phantom dirty bits!).
    const uint32_t x1 = std::min(kVramW, ix + iw);
    const uint32_t y1 = std::min(kVramH, iy + ih);
    const uint32_t sX1 = s.vramX + s.vramW;
    const uint32_t sY1 = s.vramY + s.vramH;
    const uint32_t cBx0 = (ix <= s.vramX) ? (ix >> 4) : ((ix + 15u) >> 4);
    const uint32_t cBx1 = (x1 >= sX1) ? ((x1 + 15u) >> 4) : (x1 >> 4);
    const uint32_t cBy0 = (iy <= s.vramY) ? (iy >> 4) : ((iy + 15u) >> 4);
    const uint32_t cBy1 = (y1 >= sY1) ? ((y1 + 15u) >> 4) : (y1 >> 4);
    if (cBx1 > cBx0 && cBy1 > cBy0) {
        const uint64_t rbits = MakeBlockRowBits(cBx0, cBx1 - cBx0);
        for (uint32_t by = cBy0; by < cBy1; ++by) {
            s.dirtyBlocks.row[by] &= ~rbits;
            if (s.dirtyBlocks.row[by] == 0ull) {
                s.dirtyBlocks.nonZeroRows &= ~(1u << by);
            }
        }
    }
    ClearSurfaceExactDirtySubRect(s, ix, iy, iw, ih);

    // Mark resolved blocks as newer on GPU vram16Tex than CPU vramShadow
    BlockMaskOrRect(gMtl.gpuResolvedBlocks, ix, iy, iw, ih);
}

// Resolve ONLY blocks that are BOTH dirty on surfIdx AND set in reqMask, merging contiguous
// runs into minimal rectangles and dispatching ALL rects in ONE compute encoder + ONE barrier!
static void ResolveDirtyBlocksOfSurface(int surfIdx, const BlockMask& reqMask) {
    if (surfIdx < 0 || surfIdx >= (int)kMaxSurfaces) return;
    MetalVramSurface& s = gMtl.surfaces[surfIdx];
    if (!s.active || !s.colorTex || !gMtl.resolveToVram16Pso || !gMtl.vram16Tex) return;

    const uint32_t activeRows = s.dirtyBlocks.nonZeroRows & reqMask.nonZeroRows;
    if (!activeRows) return;
    EnsureFrameSlotAcquired();

    if (s.pendingClear) {
        BeetleMetal::ScopedGpuPass gp(&gMtl.rt, BeetleMetal::GpuPassStage::Vram);
        gMtl.rt.EncodeClearTexture(s.colorTex, s.clearColor, false);
        s.pendingClear = false;
    }

    const uint32_t sX0 = s.vramX, sY0 = s.vramY;
    const uint32_t sX1 = s.vramX + s.vramW, sY1 = s.vramY + s.vramH;
    const uint32_t sBx0 = sX0 >> 4;
    const uint32_t sBx1 = (sX1 + 15u) >> 4;
    const uint32_t sBy0 = sY0 >> 4;
    const uint32_t sBy1 = (sY1 + 15u) >> 4;
    const uint64_t surfColMask = MakeBlockRowBits(sBx0, sBx1 - sBx0);

    uint64_t rows[kBlockRows] = {};
    for (uint32_t by = sBy0; by < sBy1; ++by) {
        if (activeRows & (1u << by)) {
            rows[by] = s.dirtyBlocks.row[by] & reqMask.row[by] & surfColMask;
        }
    }

    static constexpr size_t kMaxBatchRects = 64u;
    PSXVramOpParams paramsBuf[kMaxBatchRects];
    BeetleMetal::MetalRuntime::ComputeDispatchItem items[kMaxBatchRects];
    size_t nItems = 0u;
    const uint32_t fmtFlag = (s.format == MTLPixelFormatA1BGR5Unorm) ? (1u << 8) : 0u;

    auto flushBatch = [&]() {
        if (nItems == 0u) return;
        {
            BeetleMetal::ScopedGpuPass gp(&gMtl.rt, BeetleMetal::GpuPassStage::Vram);
            gMtl.rt.EncodeComputeDispatchBatch(
                gMtl.resolveToVram16Pso, s.colorTex, gMtl.vram16Tex, nil, items, nItems);
        }
        nItems = 0u;
    };

    for (uint32_t by = sBy0; by < sBy1; ++by) {
        while (rows[by]) {
            const uint32_t bx0 = (uint32_t)__builtin_ctzll(rows[by]);
            const uint64_t shifted = rows[by] >> bx0;
            const uint32_t runLen = (shifted == ~0ull) ? (64u - bx0) : (uint32_t)__builtin_ctzll(~shifted);
            const uint64_t runMask = MakeBlockRowBits(bx0, runLen);

            uint32_t byEnd = by + 1u;
            while (byEnd < sBy1 && (rows[byEnd] & runMask) == runMask) {
                rows[byEnd] &= ~runMask;
                byEnd++;
            }
            rows[by] &= ~runMask;

            const uint32_t rx0 = std::max(sX0, bx0 << 4);
            const uint32_t ry0 = std::max(sY0, by << 4);
            const uint32_t rx1 = std::min(sX1, (bx0 + runLen) << 4);
            const uint32_t ry1 = std::min(sY1, byEnd << 4);
            if (rx1 > rx0 && ry1 > ry0) {
                const uint32_t rw = rx1 - rx0;
                const uint32_t rh = ry1 - ry0;
                if (nItems >= kMaxBatchRects) {
                    flushBatch();
                }
                auto& p = paramsBuf[nItems];
                p = PSXVramOpParams{};
                p.src_rect = { rx0, ry0, rw, rh };
                p.surface_rect = { float(s.vramX), float(s.vramY), float(s.vramW), float(s.vramH) };
                p.flags = { fmtFlag, 0u, 0u, 0u };
                items[nItems] = { &p, sizeof(p), rw, rh };
                nItems++;
                ClearResolvedSurfaceRectMetadata(s, rx0, ry0, rw, rh);
                ClearOtherSurfacesDirtyRect(surfIdx, true /* onlyOlderThan */, s.lastWriteGen, rx0, ry0, rw, rh);
                InvalidateClutRect(rx0, ry0, rw, rh);
                BumpVramVersions(rx0, ry0, rw, rh);
            }
        }
    }
    flushBatch();
}

static bool AnySurfaceDirtyInRect(uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    if (!w || !h) return false;
    for (int i = 0; i < (int)kMaxSurfaces; ++i) {
        if (SurfaceExactDirtyOverlapsRect(gMtl.surfaces[i], x, y, w, h)) return true;
    }
    return false;
}

static void ResolveHiResToVram16(uint16_t x, uint16_t y, uint16_t w, uint16_t h, bool syncCpu,
                                 MetalSyncReason reason,
                                 int selfFeedbackSurfIdx) {
    if (!w || !h || !gMtl.initialized) return;

    VramRect subRects[4];
    const int nSub = SplitVramRect(x, y, w, h, subRects);
    const BlockMask reqMask = MakeBlockMask(x, y, w, h);

    // Collect ONLY surfaces with actual pixel-exact dirty regions intersecting [x..x+w, y..y+h)
    struct Candidate { int idx; uint64_t writeGen; };
    Candidate cands[kMaxSurfaces];
    int nCands = 0;
    bool needBatchFlush = false;
    for (int i = 0; i < (int)kMaxSurfaces; ++i) {
        const auto& s = gMtl.surfaces[i];
        if (!SurfaceExactDirtyOverlapsRect(s, x, y, w, h)) continue;
        cands[nCands++] = { i, s.lastWriteGen };
        if (SurfaceReferencedByPendingBatches(i)) {
            needBatchFlush = true;
        }
        if (gMtl.batchReadsVram) {
            // Check WAR hazard ONLY against blocks that ResolveDirtyBlocksOfSurface will actually
            // write to vram16Tex (never against already-clean blocks in reqMask, which falsely
            // split multi-strip passes like FFIV Mode-7 World Map into 69 render passes!).
            const BlockMask actualWriteMask = (!syncCpu && i == selfFeedbackSurfIdx)
                                                  ? s.dirtyBlocks
                                                  : BlockMaskAnd(s.dirtyBlocks, reqMask);
            if (BlockMaskOverlaps(gMtl.batchReadBlocks, actualWriteMask)) {
                needBatchFlush = true;
            }
        }
    }

    if (nCands > 0) {
        // Sort ascending by recency so most recently modified pixels ALWAYS win on overlap!
        std::sort(cands, cands + nCands, [](const Candidate& a, const Candidate& b) {
            return a.writeGen < b.writeGen;
        });

        if (needBatchFlush) {
            EncodeBatchesToCommandBuffer(false);
        } else {
            FlushPendingVramBlitsToCmd();
        }

        for (int c = 0; c < nCands; ++c) {
            const int ci = cands[c].idx;
            const auto& cs = gMtl.surfaces[ci];
            bool coalesceAll = (!syncCpu && ci == selfFeedbackSurfIdx);
            if (!coalesceAll && !syncCpu && !SurfaceReferencedByPendingBatches(ci) &&
                !(gMtl.batchReadsVram && BlockMaskOverlaps(gMtl.batchReadBlocks, cs.dirtyBlocks))) {
                // Finished offscreen/backbuffer surface with zero RAW/WAR conflict: coalesce all
                // dirty blocks in one compute dispatch when no newer surface shadows them, so
                // subsequent scanline/mosaic strips skip ResolveHiResToVram16 completely!
                bool shadowedByNewer = false;
                for (int j = 0; j < (int)kMaxSurfaces; ++j) {
                    if (j == ci) continue;
                    const auto& os = gMtl.surfaces[j];
                    if (os.active && os.colorTex && os.dirtyBlocks.nonZeroRows &&
                        os.lastWriteGen > cs.lastWriteGen &&
                        BlockMaskOverlaps(os.dirtyBlocks, cs.dirtyBlocks)) {
                        shadowedByNewer = true;
                        break;
                    }
                }
                if (!shadowedByNewer) {
                    coalesceAll = true;
                }
            }
            if (coalesceAll) {
                const BlockMask allDirty = cs.dirtyBlocks;
                const uint32_t sx = cs.vramX;
                const uint32_t sy = cs.vramY;
                const uint32_t sw = cs.vramW;
                const uint32_t sh = cs.vramH;
                ResolveDirtyBlocksOfSurface(ci, allDirty);
                InvalidateClutRect(sx, sy, sw, sh);
                BumpVramVersions(sx, sy, sw, sh);
            } else {
                ResolveDirtyBlocksOfSurface(ci, reqMask);
            }
        }
        InvalidateClutRect(x, y, w, h);
        BumpVramVersions(x, y, w, h);
    }

    if (!syncCpu) {
        // GPU-only consumers (texture/CLUT sampling, async VRAM copy) NEVER stall the CPU!
        return;
    }

    // CPU readback path (rhi_metal_read_vram / masked CPU upload / overlapping GPU-dirty copy):
    // Only stall & read back if GPU vram16Tex actually has newer pixels than CPU vramShadow!
    if (!BlockMaskOverlaps(gMtl.gpuResolvedBlocks, reqMask)) {
        if (nCands == 0) {
            gMtl.totalReadbacksSkipped++;
        }
        return;
    }

    if (gMtl.vramShadow.empty() || !gMtl.vram16Tex || !gMtl.vramReadbackBuf) return;

    FlushPendingVramBlitsToCmd();

    // Snap each readback sub-rect to 16x16 blocks so gpuResolvedBlocks clears cleanly
    // (safe because vram16Tex always contains all prior CPU uploads in exact chronological order!).
    VramRect snapRects[4];
    uint32_t offsets[4] = {};
    uint32_t rowBytesArr[4] = {};
    BeetleMetal::TexToBufCopyItem rbCopies[4] = {};
    size_t nRbCopies = 0;
    uint32_t cursor = 0;
    for (int r = 0; r < nSub; ++r) {
        const uint32_t sx0 = subRects[r].x & ~15u;
        const uint32_t sy0 = subRects[r].y & ~15u;
        const uint32_t sx1 = std::min(kVramW, (subRects[r].x + subRects[r].w + 15u) & ~15u);
        const uint32_t sy1 = std::min(kVramH, (subRects[r].y + subRects[r].h + 15u) & ~15u);
        snapRects[r] = { sx0, sy0, sx1 - sx0, sy1 - sy0 };
        uint32_t rb = ((snapRects[r].w * uint32_t(sizeof(uint16_t))) + 15u) & ~15u;
        cursor = (cursor + 15u) & ~15u;
        if (size_t(cursor) + size_t(rb) * size_t(snapRects[r].h) > kVramReadbackBufBytes) {
            // Defensive bounds clamp if wrapped sub-rects ever exceed staging budget
            snapRects[r] = subRects[r];
            rb = ((snapRects[r].w * uint32_t(sizeof(uint16_t))) + 15u) & ~15u;
            if (size_t(cursor) + size_t(rb) * size_t(snapRects[r].h) > kVramReadbackBufBytes) {
                snapRects[r].w = 0;
                snapRects[r].h = 0;
                continue;
            }
        }
        offsets[r] = cursor;
        rowBytesArr[r] = rb;
        rbCopies[nRbCopies].srcX = snapRects[r].x;
        rbCopies[nRbCopies].srcY = snapRects[r].y;
        rbCopies[nRbCopies].w = snapRects[r].w;
        rbCopies[nRbCopies].h = snapRects[r].h;
        rbCopies[nRbCopies].dstOffset = offsets[r];
        rbCopies[nRbCopies].dstBytesPerRow = rb;
        nRbCopies++;
        cursor += rb * snapRects[r].h;
    }
    if (nRbCopies > 0) {
        EnsureFrameSlotAcquired();
        gMtl.rt.EncodeCopyTextureToBuffer(gMtl.vram16Tex, gMtl.vramReadbackBuf, rbCopies, nRbCopies);
    }

    CommitActiveFrameCmdSync(reason);

    const uint8_t* rbBase = reinterpret_cast<const uint8_t*>(gMtl.vramReadbackBuf.contents);
    uint16_t* shadow = gMtl.vramShadow.data();
    for (int r = 0; r < nSub; ++r) {
        const auto& sr = snapRects[r];
        if (!sr.w || !sr.h) continue;
        const uint32_t rb = rowBytesArr[r];
        const size_t copyBytes = size_t(sr.w) * sizeof(uint16_t);
        const uint8_t* src = rbBase + offsets[r];
        for (uint32_t dy = 0; dy < sr.h; ++dy) {
            std::memcpy(shadow + size_t(sr.y + dy) * kVramW + sr.x,
                        src + size_t(dy) * rb,
                        copyBytes);
        }
        const BlockMask cleared = MakeBlockMask(sr.x, sr.y, sr.w, sr.h);
        BlockMaskClear(gMtl.gpuResolvedBlocks, cleared);
        InvalidateClutRect(sr.x, sr.y, sr.w, sr.h);
        BumpVramVersions(sr.x, sr.y, sr.w, sr.h);
    }
}

// ============================================================================
// Push Primitive Core Helper (Triangles, Quads, Sprites, Lines)
// ============================================================================

static bool TryPromoteFlatFullCoverClear(
    int surfIdx,
    const PSXMetalVertex* verts,
    uint32_t vcount,
    uint32_t primType,
    bool textured,
    bool semiTrans,
    bool effMaskTest,
    bool setMask,
    bool effDither,
    bool isSprite,
    bool isVramUpload,
    bool skipDirtyMark,
    bool coherenceOnly)
{
    if (primType != 0u || vcount != 6u || textured || semiTrans || effMaskTest || setMask || isVramUpload) {
        return false;
    }
    if (!isSprite && gMtl.cfg.widescreen_hack != 0) {
        return false;
    }
    if (SurfaceReferencedByPendingBatches(surfIdx)) {
        return false;
    }

    MetalVramSurface& surf = gMtl.surfaces[surfIdx];
    if (gMtl.cfg.pgxp_depth_buffer != 0) {
        if (!surf.pendingDepthClear || surf.passHasPgxpZ) {
            return false;
        }
        for (uint32_t i = 0u; i < 6u; ++i) {
            const float w = verts[i].pos.w;
            if (std::isfinite(w) && w > 0.0001f && w < 1e7f) {
                return false;
            }
        }
    }

    const float r0 = verts[0].color.x;
    const float g0 = verts[0].color.y;
    const float b0 = verts[0].color.z;
    if (!std::isfinite(r0) || !std::isfinite(g0) || !std::isfinite(b0)) {
        return false;
    }
    for (uint32_t i = 1u; i < 6u; ++i) {
        if (verts[i].color.x != r0 || verts[i].color.y != g0 || verts[i].color.z != b0) {
            return false;
        }
    }

    const double r8 = double(r0) * 255.0;
    const double g8 = double(g0) * 255.0;
    const double b8 = double(b0) * 255.0;
    if (effDither) {
        auto isExact5Bit = [](double c8) -> bool {
            const long ci = std::lround(c8);
            // Multiples of 8 [0..248] and saturated [248..255] (e.g. pure white 0xFFFFFF)
            // produce a constant 5-bit output under Bayer [0..7] with zero dither variation.
            return ci >= 0 && ci <= 255 && (((ci & 7L) == 0L) || ci >= 248L) &&
                   std::fabs(c8 - double(ci)) < 0.01;
        };
        if (!isExact5Bit(r8) || !isExact5Bit(g8) || !isExact5Bit(b8)) {
            return false;
        }
    }

    MTLClearColor clearCol = MTLClearColorMake(0.0, 0.0, 0.0, 0.0);
    if (gMtl.cfg.hdr_enabled != 0) {
        clearCol = MTLClearColorMake(double(r0), double(g0), double(b0), 0.0);
    } else if (surf.format == MTLPixelFormatA1BGR5Unorm || effDither) {
        const double r5 = std::clamp(std::floor((r8 + 0.004) * 0.125), 0.0, 31.0);
        const double g5 = std::clamp(std::floor((g8 + 0.004) * 0.125), 0.0, 31.0);
        const double b5 = std::clamp(std::floor((b8 + 0.004) * 0.125), 0.0, 31.0);
        clearCol = MTLClearColorMake(r5 / 31.0, g5 / 31.0, b5 / 31.0, 0.0);
    } else {
        const double rq = std::clamp(std::floor(std::max(0.0, r8) + 0.004), 0.0, 255.0);
        const double gq = std::clamp(std::floor(std::max(0.0, g8) + 0.004), 0.0, 255.0);
        const double bq = std::clamp(std::floor(std::max(0.0, b8) + 0.004), 0.0, 255.0);
        clearCol = MTLClearColorMake(rq / 255.0, gq / 255.0, bq / 255.0, 0.0);
    }

    float px[6], py[6];
    float minX = 1e9f, minY = 1e9f, maxX = -1e9f, maxY = -1e9f;
    const float ox = float(gMtl.drawOffX);
    const float oy = float(gMtl.drawOffY);
    for (uint32_t i = 0u; i < 6u; ++i) {
        px[i] = verts[i].pos.x + ox;
        py[i] = verts[i].pos.y + oy;
        minX = std::min(minX, px[i]);
        minY = std::min(minY, py[i]);
        maxX = std::max(maxX, px[i]);
        maxY = std::max(maxY, py[i]);
    }
    const float rectW = maxX - minX;
    const float rectH = maxY - minY;
    if (rectW < 1.0f || rectH < 1.0f) {
        return false;
    }
    for (uint32_t i = 0u; i < 6u; ++i) {
        const bool onX = (std::fabs(px[i] - minX) < 0.01f) || (std::fabs(px[i] - maxX) < 0.01f);
        const bool onY = (std::fabs(py[i] - minY) < 0.01f) || (std::fabs(py[i] - maxY) < 0.01f);
        if (!onX || !onY) {
            return false;
        }
    }
    const float rectArea = rectW * rectH;
    const float tri0Area = 0.5f * std::fabs((px[1] - px[0]) * (py[2] - py[0]) - (py[1] - py[0]) * (px[2] - px[0]));
    const float tri1Area = 0.5f * std::fabs((px[4] - px[3]) * (py[5] - py[3]) - (py[4] - py[3]) * (px[5] - px[3]));
    if (tri0Area < 0.49f * rectArea || tri1Area < 0.49f * rectArea) {
        return false;
    }
    const float c0x = (px[0] + px[1] + px[2]) * (1.0f / 3.0f);
    const float c0y = (py[0] + py[1] + py[2]) * (1.0f / 3.0f);
    const float c1x = (px[3] + px[4] + px[5]) * (1.0f / 3.0f);
    const float c1y = (py[3] + py[4] + py[5]) * (1.0f / 3.0f);
    if ((std::fabs(c0x - c1x) + std::fabs(c0y - c1y)) < 0.25f * (rectW + rectH)) {
        return false;
    }

    const uint32_t covX0 = std::max<uint32_t>(gMtl.clipX0, uint32_t(std::max(0.0f, std::ceil(minX))));
    const uint32_t covY0 = std::max<uint32_t>(gMtl.clipY0, uint32_t(std::max(0.0f, std::ceil(minY))));
    const uint32_t covX1 = std::min<uint32_t>(gMtl.clipX1 + 1u, uint32_t(std::max(0.0f, std::floor(maxX))));
    const uint32_t covY1 = std::min<uint32_t>(gMtl.clipY1 + 1u, uint32_t(std::max(0.0f, std::floor(maxY))));
    if (covX1 <= covX0 || covY1 <= covY0) {
        return false;
    }

    const bool coversAll = (covX0 <= surf.vramX && covY0 <= surf.vramY &&
                            covX1 >= (surf.vramX + surf.vramW) &&
                            covY1 >= (surf.vramY + surf.vramH));
    const bool isBlackClear = (clearCol.red == 0.0 && clearCol.green == 0.0 && clearCol.blue == 0.0);
    const bool coversAllDrawnBlack =
        isBlackClear && surf.baseClearIsBlack &&
        (!surf.everDrawnValid ||
         (covX0 <= surf.everMinX && covY0 <= surf.everMinY &&
          covX1 >= surf.everMaxX && covY1 >= surf.everMaxY));
    if (!coversAll && !coversAllDrawnBlack) {
        return false;
    }

    surf.pendingClear = true;
    surf.clearColor = clearCol;
    surf.passHasFullOpaqueCover = false;
    surf.passHasCoverAllDrawnBlack = false;
    surf.passHasNonCoverDraw = false;
    surf.coverValid = false;
    surf.everDrawnValid = false;
    surf.baseClearIsBlack = isBlackClear;
    surf.maskKnownZero = true;
    surf.pendingDepthClear = true;
    surf.hasValidDepthForPresent = false;
    surf.drawOrderCounter = 0;

    if (skipDirtyMark) {
        if (!coherenceOnly || surfIdx == gMtl.lastDispSurfIdx) {
            surf.lastWriteGen = ++gMtl.vramWriteGen;
        }
        if (!coherenceOnly) {
            surf.lastDrawGen = surf.lastWriteGen;
        }
    } else {
        const uint32_t dx0 = std::max(covX0, surf.vramX);
        const uint32_t dy0 = std::max(covY0, surf.vramY);
        const uint32_t dx1 = std::min(covX1, surf.vramX + surf.vramW);
        const uint32_t dy1 = std::min(covY1, surf.vramY + surf.vramH);
        if (dx1 > dx0 && dy1 > dy0) {
            MarkSurfaceDirtyRect(surf, dx0, dy0, dx1 - dx0, dy1 - dy0);
            ClearOtherSurfacesDirtyRect(surfIdx, false, 0ull, dx0, dy0, dx1 - dx0, dy1 - dy0);
        }
        surf.lastWriteGen = ++gMtl.vramWriteGen;
        if (!coherenceOnly) {
            surf.lastDrawGen = surf.lastWriteGen;
        }
    }
    gMtl.frameMutated = true;
    return true;
}

static void TrackOpaqueFullCover(MetalVramSurface& surf,
                                 const PSXMetalVertex* verts,
                                 uint32_t vcount,
                                 uint32_t primType,
                                 uint8_t fragPath,
                                 bool effMaskTest,
                                 bool semiTrans,
                                 bool isSprite) {
    if (surf.pendingClear || surf.passHasFullOpaqueCover ||
        surf.passHasCoverAllDrawnBlack || surf.passHasNonCoverDraw) {
        return;
    }
    if (primType != 0u || fragPath != kFragEarlyZ || effMaskTest || semiTrans ||
        (!isSprite && gMtl.cfg.widescreen_hack != 0)) {
        surf.passHasNonCoverDraw = true;
        return;
    }
    // Check if vertices form an axis-aligned rectangle (2-triangle quad = 6 verts)
    if (vcount != 6u) {
        surf.passHasNonCoverDraw = true;
        return;
    }
    float minX = 1e9f, minY = 1e9f, maxX = -1e9f, maxY = -1e9f;
    for (uint32_t i = 0; i < 6u; ++i) {
        const float px = verts[i].pos.x + float(gMtl.drawOffX);
        const float py = verts[i].pos.y + float(gMtl.drawOffY);
        minX = std::min(minX, px);
        minY = std::min(minY, py);
        maxX = std::max(maxX, px);
        maxY = std::max(maxY, py);
    }
    // Clip conservatively against draw area
    const uint32_t cx0 = std::max<uint32_t>(gMtl.clipX0, (uint32_t)std::max(0.0f, std::ceil(minX)));
    const uint32_t cy0 = std::max<uint32_t>(gMtl.clipY0, (uint32_t)std::max(0.0f, std::ceil(minY)));
    const uint32_t cx1 = std::min<uint32_t>(gMtl.clipX1 + 1u, (uint32_t)std::max(0.0f, std::floor(maxX)));
    const uint32_t cy1 = std::min<uint32_t>(gMtl.clipY1 + 1u, (uint32_t)std::max(0.0f, std::floor(maxY)));
    if (cx1 <= cx0 || cy1 <= cy0) return;

    // Verify all 6 vertices lie on the AABB corners (strictly guarantees axis-aligned quad coverage!)
    for (uint32_t i = 0; i < 6u; ++i) {
        const float px = verts[i].pos.x + float(gMtl.drawOffX);
        const float py = verts[i].pos.y + float(gMtl.drawOffY);
        const bool onX = (std::fabs(px - minX) < 0.01f) || (std::fabs(px - maxX) < 0.01f);
        const bool onY = (std::fabs(py - minY) < 0.01f) || (std::fabs(py - maxY) < 0.01f);
        if (!onX || !onY) {
            surf.passHasNonCoverDraw = true;
            return;
        }
    }

    if (!surf.coverValid) {
        surf.coverMinX = cx0; surf.coverMinY = cy0;
        surf.coverMaxX = cx1; surf.coverMaxY = cy1;
        surf.coverValid = true;
    } else if (cx0 == surf.coverMinX && cx1 == surf.coverMaxX &&
               cy0 <= surf.coverMaxY && cy1 >= surf.coverMinY) {
        // Vertical sky strip union (common in Crash Bandicoot & PS1 sky gradients!)
        surf.coverMinY = std::min(surf.coverMinY, cy0);
        surf.coverMaxY = std::max(surf.coverMaxY, cy1);
    } else if (cy0 == surf.coverMinY && cy1 == surf.coverMaxY &&
               cx0 <= surf.coverMaxX && cx1 >= surf.coverMinX) {
        // Horizontal strip union
        surf.coverMinX = std::min(surf.coverMinX, cx0);
        surf.coverMaxX = std::max(surf.coverMaxX, cx1);
    } else {
        return;
    }

    if (surf.coverMinX <= surf.vramX && surf.coverMinY <= surf.vramY &&
        surf.coverMaxX >= (surf.vramX + surf.vramW) &&
        surf.coverMaxY >= (surf.vramY + surf.vramH)) {
        surf.passHasFullOpaqueCover = true;
    } else if (surf.baseClearIsBlack &&
               (!surf.everDrawnValid ||
                (surf.coverMinX <= surf.everMinX && surf.coverMinY <= surf.everMinY &&
                 surf.coverMaxX >= surf.everMaxX && surf.coverMaxY >= surf.everMaxY))) {
        surf.passHasCoverAllDrawnBlack = true;
    }
}

// Lookup or queue a 4x GPU pre-filtered SABR/xBR/xBRZ atlas tile for (page, clut, depth, block).
// Zero extra draw calls: atlas coords pack directly into PSXMetalVertex::tex_meta, and tiles
// remain resident across frames until O(1) tileVersion / clutChunkVersion invalidates them.
// Supports 3 tiers (64x64, 128x128 incl. 64-aligned straddlers, and full 256x256 TPages) with O(1) hash lookup.
static bool LookupOrQueuePreFilterAtlas(
    uint16_t pageX, uint16_t pageY,
    uint16_t clutX, uint16_t clutY,
    uint16_t minU, uint16_t minV, uint16_t maxU, uint16_t maxV,
    uint8_t depthShift, uint8_t effFilter,
    uint32_t& outAtlasX, uint32_t& outAtlasY,
    uint32_t& outBlkU0, uint32_t& outBlkV0,
    uint32_t& outAtlasDim)
{
    if (effFilter != NEO_PS1_TEXFILTER_SABR &&
        effFilter != NEO_PS1_TEXFILTER_XBR &&
        effFilter != NEO_PS1_TEXFILTER_XBRZ) {
        return false;
    }
    if (minU > maxU || minV > maxV || maxU > 255u || maxV > 255u) return false;
    if (!EnsurePreFilterAtlas()) return false;

    const bool fits64  = ((minU >> 6) == (maxU >> 6)) && ((minV >> 6) == (maxV >> 6));
    const bool fits128 = ((minU >> 7) == (maxU >> 7)) && ((minV >> 7) == (maxV >> 7));
    const uint8_t s64U0 = uint8_t(minU & ~63u);
    const uint8_t s64V0 = uint8_t(minV & ~63u);
    const uint8_t s128U0 = uint8_t(std::min<uint32_t>(s64U0, 128u));
    const uint8_t s128V0 = uint8_t(std::min<uint32_t>(s64V0, 128u));
    const bool fits128Straddle = !fits128 &&
                                 (uint32_t(maxU) < uint32_t(s128U0) + 128u) &&
                                 (uint32_t(maxV) < uint32_t(s128V0) + 128u);

    const uint16_t normClutX = (depthShift != 0u) ? (clutX & 1023u) : 0u;
    const uint16_t normClutY = (depthShift != 0u) ? (clutY & 511u) : 0u;
    const uint16_t normPageX = pageX & 1023u;
    const uint16_t normPageY = pageY & 511u;
    const uint32_t shift = (depthShift == 2u) ? 2u : ((depthShift == 1u) ? 1u : 0u);
    const uint32_t curEpoch = gMtl.preFilterBatchEpoch;

    auto pageBaseSlot = [](uint32_t p) -> uint32_t {
        return (p < kPreFilterFullPages)
            ? (p * 16u)
            : (kPreFilterFullPageSlots + (p - kPreFilterFullPages) * 4u);
    };
    auto pageMaxSlots = [](uint32_t p) -> uint32_t {
        return (p < kPreFilterFullPages) ? 16u : 4u;
    };
    auto pageActiveSlots = [](uint32_t p, uint8_t mode) -> uint32_t {
        if (p < kPreFilterFullPages) {
            return (mode == 0u) ? 16u : ((mode == 1u) ? 4u : ((mode == 2u) ? 1u : 0u));
        }
        return (mode == 0u) ? 4u : ((mode == 1u) ? 1u : 0u);
    };
    auto slotOrigin = [](uint32_t slotIdx, uint8_t slotTier, uint32_t& ax, uint32_t& ay) {
        if (slotIdx < kPreFilterFullPageSlots) {
            const uint32_t p   = slotIdx >> 4;
            const uint32_t sub = slotIdx & 15u;
            const uint32_t px  = (p & 3u) * 1024u;
            const uint32_t py  = (p >> 2) * 1024u;
            if (slotTier == 0u) {
                ax = px + (sub & 3u) * 256u;
                ay = py + (sub >> 2) * 256u;
            } else if (slotTier == 1u) {
                ax = px + (sub & 1u) * 512u;
                ay = py + (sub >> 1) * 512u;
            } else {
                ax = px;
                ay = py;
            }
        } else {
            const uint32_t rel = slotIdx - kPreFilterFullPageSlots;
            const uint32_t hp  = rel >> 2;
            const uint32_t sub = rel & 3u;
            const uint32_t px  = hp * 512u;
            const uint32_t py  = kPreFilterHalfPageY0;
            if (slotTier == 0u) {
                ax = px + (sub & 1u) * 256u;
                ay = py + (sub >> 1) * 256u;
            } else {
                ax = px;
                ay = py;
            }
        }
    };

    // 1. O(1) reuse of a resident Tier 2 (256x256 full TPage) if already baked and valid
    if (gMtl.preFilterTier2Count > 0u) {
        const uint64_t key2 = MakePreFilterKey(2u, effFilter, depthShift, normPageX, normPageY, normClutX, normClutY, 0u, 0u);
        const int s2 = PreFilterHashFind(key2);
        if (s2 >= 0) {
            auto& sl = gMtl.preFilterSlots[s2];
            const uint32_t ver2 = HashSampledVramVersions(
                normPageX, normPageY, normClutX, normClutY, 0u, 0u, 255u, 255u, depthShift);
            if (sl.vramVerHash == ver2 && !AnySurfaceDirtyInRect(normPageX, normPageY, 256u >> shift, 256u)) {
                sl.lastUsedFrame = gMtl.frameCounter;
                sl.lastUsedBatchEpoch = curEpoch;
                slotOrigin(uint32_t(s2), 2u, outAtlasX, outAtlasY);
                outBlkU0 = 0u;
                outBlkV0 = 0u;
                outAtlasDim = 1024u;
                return true;
            }
        }
    }

    // 2. O(1) reuse of a resident Tier 1 (128x128 quadrant) for sub-blocks inside it
    if (gMtl.preFilterTier1Count > 0u && fits64) {
        const uint8_t qU0 = uint8_t(minU & ~127u);
        const uint8_t qV0 = uint8_t(minV & ~127u);
        const uint64_t key1 = MakePreFilterKey(1u, effFilter, depthShift, normPageX, normPageY, normClutX, normClutY, qU0, qV0);
        const int s1 = PreFilterHashFind(key1);
        if (s1 >= 0) {
            auto& sl = gMtl.preFilterSlots[s1];
            const uint32_t ver1 = HashSampledVramVersions(
                normPageX, normPageY, normClutX, normClutY, qU0, qV0, uint32_t(qU0) + 127u, uint32_t(qV0) + 127u, depthShift);
            const uint32_t bTexX1 = (normPageX + (uint32_t(qU0) >> shift)) & 1023u;
            const uint32_t bTexY1 = (normPageY + uint32_t(qV0)) & 511u;
            if (sl.vramVerHash == ver1 && !AnySurfaceDirtyInRect(bTexX1, bTexY1, 128u >> shift, 128u)) {
                sl.lastUsedFrame = gMtl.frameCounter;
                sl.lastUsedBatchEpoch = curEpoch;
                slotOrigin(uint32_t(s1), 1u, outAtlasX, outAtlasY);
                outBlkU0 = qU0;
                outBlkV0 = qV0;
                outAtlasDim = 512u;
                return true;
            }
        }
    }

    // 3. Pick target tier (Tier 0: 64x64, Tier 1: 128x128 / 64-aligned straddler, Tier 2: 256x256 full TPage)
    uint8_t tier = 2u;
    uint32_t blkSize = 256u;
    uint8_t blkU0 = 0u;
    uint8_t blkV0 = 0u;
    if (fits64) {
        tier = 0u;
        blkSize = 64u;
        blkU0 = s64U0;
        blkV0 = s64V0;
    } else if (fits128) {
        tier = 1u;
        blkSize = 128u;
        blkU0 = uint8_t(minU & ~127u);
        blkV0 = uint8_t(minV & ~127u);
    } else if (fits128Straddle) {
        tier = 1u;
        blkSize = 128u;
        blkU0 = s128U0;
        blkV0 = s128V0;
    }

    const uint32_t bTexX = (normPageX + (uint32_t(blkU0) >> shift)) & 1023u;
    const uint32_t bTexY = (normPageY + uint32_t(blkV0)) & 511u;
    const uint32_t bTexW = blkSize >> shift;
    const uint32_t bTexH = blkSize;

    // Never force extra Hi-Res -> VRAM16 resolves for cache tiles; fall back cleanly to scalar filter
    if (AnySurfaceDirtyInRect(bTexX, bTexY, bTexW, bTexH)) {
        return false;
    }

    const uint32_t verHash = HashSampledVramVersions(
        normPageX, normPageY, normClutX, normClutY,
        blkU0, blkV0, uint32_t(blkU0) + blkSize - 1u, uint32_t(blkV0) + blkSize - 1u, depthShift);
    const uint64_t targetKey = MakePreFilterKey(
        tier, effFilter, depthShift, normPageX, normPageY, normClutX, normClutY, blkU0, blkV0);

    // 4. O(1) hash lookup for exact target tier
    int targetIdx = -1;
    bool reuseInPlace = false;
    const int hitSlot = PreFilterHashFind(targetKey);
    if (hitSlot >= 0) {
        auto& sl = gMtl.preFilterSlots[hitSlot];
        if (sl.vramVerHash == verHash) {
            sl.lastUsedFrame = gMtl.frameCounter;
            sl.lastUsedBatchEpoch = curEpoch;
            slotOrigin(uint32_t(hitSlot), tier, outAtlasX, outAtlasY);
            outBlkU0 = blkU0;
            outBlkV0 = blkV0;
            outAtlasDim = blkSize * 4u;
            return true;
        }
        if (sl.lastUsedBatchEpoch == curEpoch) {
            // Same key was already referenced earlier in this batch epoch and became stale:
            // fall back cleanly to scalar for this draw instead of inserting a duplicate key.
            return false;
        }
        targetIdx = hitSlot;
        reuseInPlace = true;
    }

    // Do not allocate a brand-new atlas tile for a degenerate 1x1 texel primitive
    if (!reuseInPlace && minU == maxU && minV == maxV) {
        return false;
    }

    if (!reuseInPlace) {
        // Dynamic super-page allocation (prefer half-pages [20..27] first for Tier 0/1 so
        // full 1024x1024 super-pages [0..19] remain unfragmented for Tier 2 full TPages).
        uint32_t pageOrder[kPreFilterTotalPages];
        uint32_t numEligible = 0u;
        if (tier <= 1u) {
            for (uint32_t p = kPreFilterFullPages; p < kPreFilterTotalPages; ++p) {
                pageOrder[numEligible++] = p;
            }
        }
        for (uint32_t p = 0u; p < kPreFilterFullPages; ++p) {
            pageOrder[numEligible++] = p;
        }

        int freeSlot = -1;
        int freePage = -1;
        int victimSlot = -1;
        uint64_t oldestTierFrame = UINT64_MAX;
        int reclaimPage = -1;
        uint64_t coldestOtherFrame = UINT64_MAX;
        bool reclaimIsEmpty = false;

        for (uint32_t oi = 0u; oi < numEligible; ++oi) {
            const uint32_t p = pageOrder[oi];
            const uint8_t mode = gMtl.preFilterPageMode[p];
            if (mode == kPreFilterPageFree) {
                if (freePage < 0) freePage = int(p);
                continue;
            }
            const uint32_t base = pageBaseSlot(p);
            const uint32_t count = pageActiveSlots(p, mode);
            if (mode == tier) {
                for (uint32_t s = 0u; s < count; ++s) {
                    const uint32_t idx = base + s;
                    const auto& sl = gMtl.preFilterSlots[idx];
                    if (sl.lastUsedBatchEpoch == curEpoch) continue;
                    if (!sl.valid) {
                        freeSlot = int(idx);
                        break;
                    }
                    if (sl.lastUsedFrame < oldestTierFrame) {
                        oldestTierFrame = sl.lastUsedFrame;
                        victimSlot = int(idx);
                    }
                }
                if (freeSlot >= 0) break;
            } else {
                bool pinnedInEpoch = false;
                bool anyValid = false;
                uint64_t pageMaxFrame = 0u;
                for (uint32_t s = 0u; s < count; ++s) {
                    const auto& sl = gMtl.preFilterSlots[base + s];
                    if (!sl.valid) continue;
                    if (sl.lastUsedBatchEpoch == curEpoch) {
                        pinnedInEpoch = true;
                        break;
                    }
                    anyValid = true;
                    if (sl.lastUsedFrame > pageMaxFrame) {
                        pageMaxFrame = sl.lastUsedFrame;
                    }
                }
                if (!pinnedInEpoch) {
                    if (!anyValid && !reclaimIsEmpty) {
                        reclaimPage = int(p);
                        coldestOtherFrame = 0u;
                        reclaimIsEmpty = true;
                    } else if (!reclaimIsEmpty && pageMaxFrame < coldestOtherFrame) {
                        reclaimPage = int(p);
                        coldestOtherFrame = pageMaxFrame;
                    }
                }
            }
        }

        if (freeSlot >= 0) {
            targetIdx = freeSlot;
        } else if (freePage >= 0) {
            gMtl.preFilterPageMode[freePage] = tier;
            targetIdx = int(pageBaseSlot(uint32_t(freePage)));
        } else {
            const uint64_t curFrame = gMtl.frameCounter;
            const uint64_t tierAge = (victimSlot >= 0 && curFrame >= oldestTierFrame) ? (curFrame - oldestTierFrame) : 0ull;
            const uint64_t otherAge = (reclaimPage >= 0 && curFrame >= coldestOtherFrame) ? (curFrame - coldestOtherFrame) : 0ull;
            // Repurpose another tier's page when our tier has zero evictable slots in curEpoch
            // (and the victim page wasn't used in the previous frame, preventing ping-pong),
            // or when our tier is actively thrashing (<= 2 frames) while the other page is cold (>= 8 frames).
            const bool shouldRepurpose =
                (reclaimPage >= 0) &&
                (reclaimIsEmpty ||
                 ((victimSlot < 0) && (otherAge >= 2ull)) ||
                 ((victimSlot >= 0) && (tierAge <= 2ull) && (otherAge >= 8ull)));

            if (shouldRepurpose) {
                const uint32_t rp = uint32_t(reclaimPage);
                const uint32_t base = pageBaseSlot(rp);
                const uint32_t maxS = pageMaxSlots(rp);
                for (uint32_t s = 0u; s < maxS; ++s) {
                    auto& oldSl = gMtl.preFilterSlots[base + s];
                    if (oldSl.valid) {
                        PreFilterHashErase(oldSl.key, int16_t(base + s));
                        if (oldSl.tier == 1u && gMtl.preFilterTier1Count > 0u) gMtl.preFilterTier1Count--;
                        else if (oldSl.tier == 2u && gMtl.preFilterTier2Count > 0u) gMtl.preFilterTier2Count--;
                        oldSl = PreFilterSlot{};
                    }
                }
                gMtl.preFilterPageMode[rp] = tier;
                targetIdx = int(base);
            } else if (victimSlot >= 0) {
                const auto& oldSl = gMtl.preFilterSlots[victimSlot];
                if (oldSl.valid) {
                    PreFilterHashErase(oldSl.key, int16_t(victimSlot));
                    if (oldSl.tier == 1u && gMtl.preFilterTier1Count > 0u) gMtl.preFilterTier1Count--;
                    else if (oldSl.tier == 2u && gMtl.preFilterTier2Count > 0u) gMtl.preFilterTier2Count--;
                }
                targetIdx = victimSlot;
            } else {
                return false;
            }
        }
    }

    uint32_t ax = 0u, ay = 0u;
    slotOrigin(uint32_t(targetIdx), tier, ax, ay);

    auto& sl = gMtl.preFilterSlots[targetIdx];
    sl.valid = true;
    sl.tier = tier;
    sl.filter = effFilter;
    sl.depthShift = depthShift;
    sl.pageX = normPageX;
    sl.pageY = normPageY;
    sl.clutX = normClutX;
    sl.clutY = normClutY;
    sl.blkU0 = blkU0;
    sl.blkV0 = blkV0;
    sl.key = targetKey;
    sl.vramVerHash = verHash;
    sl.lastUsedFrame = gMtl.frameCounter;
    sl.lastUsedBatchEpoch = curEpoch;
    if (!reuseInPlace) {
        PreFilterHashInsert(targetKey, int16_t(targetIdx));
        if (tier == 1u) gMtl.preFilterTier1Count++;
        else if (tier == 2u) gMtl.preFilterTier2Count++;
    }

    PSXPreFilterBakeParams bp{};
    bp.src_info = {
        uint32_t(normPageX) | (uint32_t(normPageY) << 16),
        uint32_t(normClutX) | (uint32_t(normClutY) << 16),
        uint32_t(blkU0)     | (uint32_t(blkV0) << 16),
        blkSize | (uint32_t(depthShift) << 16) | (uint32_t(effFilter) << 24)
    };
    bp.dst_info = { ax, ay, blkSize * 4u, 0u };
    gMtl.pendingPreFilterBakes.push_back(bp);

    // Track full baked block as a VRAM read for this batch epoch (100% WAR-safe!)
    ExpandBatchVramReadRect(bTexX, bTexY, bTexW, bTexH);
    if (depthShift == 2u || depthShift == 1u) {
        ExpandBatchVramReadRect(normClutX, normClutY, (depthShift == 2u) ? 16u : 256u, 1u);
    }

    outAtlasX = ax;
    outAtlasY = ay;
    outBlkU0 = blkU0;
    outBlkV0 = blkV0;
    outAtlasDim = blkSize * 4u;
    return true;
}

static void AppendPrimitive(
    const PSXMetalVertex* verts,
    uint32_t vcount,
    uint32_t primType,
    uint16_t minU, uint16_t minV, uint16_t maxU, uint16_t maxV,
    uint16_t pageX, uint16_t pageY,
    uint16_t clutX, uint16_t clutY,
    uint8_t texBlendMode,
    uint8_t depthShift,
    bool dither,
    int blendMode,
    bool maskTest,
    bool setMask,
    bool isSprite,
    bool isVramUpload = false,
    int forcedSurfIdx = -1,
    bool skipDirtyMark = false,
    bool coherenceOnly = false)
{
    if (!gMtl.open) return;
    if (gMtl.clipX1 < gMtl.clipX0 || gMtl.clipY1 < gMtl.clipY0) return;
    ScopedRhiCmdTimer rhiScope;

    // Conservative off-scissor primitive culling (skip when widescreen_hack pulls X inward)
    if (!isVramUpload && gMtl.cfg.widescreen_hack == 0 && vcount > 0u) {
        float cMinX = 1e9f, cMinY = 1e9f, cMaxX = -1e9f, cMaxY = -1e9f;
        const float ox = float(gMtl.drawOffX);
        const float oy = float(gMtl.drawOffY);
        for (uint32_t i = 0; i < vcount; ++i) {
            const float px = verts[i].pos.x + ox;
            const float py = verts[i].pos.y + oy;
            cMinX = std::min(cMinX, px);
            cMinY = std::min(cMinY, py);
            cMaxX = std::max(cMaxX, px);
            cMaxY = std::max(cMaxY, py);
        }
        if (cMaxX < float(gMtl.clipX0) - 1.0f || cMinX > float(gMtl.clipX1) + 2.0f ||
            cMaxY < float(gMtl.clipY0) - 1.0f || cMinY > float(gMtl.clipY1) + 2.0f) {
            return;
        }
    }

    EnsureFrameSlotAcquired();
    if (!gMtl.vertexRing[gMtl.ringIndex]) return;

    int surfIdx = -1;
    if (forcedSurfIdx >= 0 && forcedSurfIdx < (int)kMaxSurfaces &&
        gMtl.surfaces[forcedSurfIdx].active && gMtl.surfaces[forcedSurfIdx].colorTex) {
        surfIdx = forcedSurfIdx;
        if (!coherenceOnly) {
            gMtl.surfaces[surfIdx].lastUsedFrame = gMtl.frameCounter;
        }
    } else {
        surfIdx = gMtl.lastClipSurfIdx;
        if (surfIdx < 0 || surfIdx >= (int)kMaxSurfaces ||
            !gMtl.surfaces[surfIdx].active || !gMtl.surfaces[surfIdx].colorTex ||
            gMtl.lastClipX0 != gMtl.clipX0 || gMtl.lastClipY0 != gMtl.clipY0 ||
            gMtl.lastClipX1 != gMtl.clipX1 || gMtl.lastClipY1 != gMtl.clipY1) {
            const uint32_t cw = uint32_t(gMtl.clipX1 - gMtl.clipX0 + 1);
            const uint32_t ch = uint32_t(gMtl.clipY1 - gMtl.clipY0 + 1);
            surfIdx = AcquireSurfaceForRect(gMtl.clipX0, gMtl.clipY0, cw, ch);
            gMtl.lastClipSurfIdx = surfIdx;
            gMtl.lastClipX0 = gMtl.clipX0;
            gMtl.lastClipY0 = gMtl.clipY0;
            gMtl.lastClipX1 = gMtl.clipX1;
            gMtl.lastClipY1 = gMtl.clipY1;
        } else {
            gMtl.surfaces[surfIdx].lastUsedFrame = gMtl.frameCounter;
        }
    }
    MetalVramSurface& surf = gMtl.surfaces[surfIdx];

    if (gMtl.vertexRingCursor + vcount > kMaxVerticesPerFrame ||
        !gMtl.rt.HasUniformSpace(sizeof(PSXDrawUniforms) * 4u)) {
        EncodeBatchesToCommandBuffer(false);
        CommitActiveFrameCmdSync(MetalSyncReason::VertexRingFull);
        gMtl.vertexRingCursor = 0;
    }

    const bool textured = (texBlendMode != 0u);
    bool semiTrans = (blendMode >= 0);

    // Exact per-axis exclusive UV endpoint tightening for planar axis-aligned 2D quads:
    // Beetle's gpu_polygon_sub.c only decrements max_u/max_v when BOTH axes are 1:1 (may_be_2d).
    // On 1D-scaled 2D strips (e.g. FFIV separable mosaic transitions where one axis is 1:1 and the
    // other is stretched/shrunk), the 1:1 axis keeps its exclusive right/bottom UV endpoint (+1),
    // causing FindSurfaceContainingRect to miss and spilling 1 phantom pixel into adjacent dirty
    // strips/buffers (63-75 redundant full-surface render passes & 510ms stall!). Tighten each axis
    // independently ONLY when all 6 vertices form a planar axis-aligned rectangle whose vertex UVs
    // match the [min, max] box and whose screen extent on that axis equals (max - min) exactly.
    if (textured && !isVramUpload && vcount == 6u && primType == 0u && (maxU > minU || maxV > minV)) {
        float qMinX = verts[0].pos.x, qMaxX = verts[0].pos.x;
        float qMinY = verts[0].pos.y, qMaxY = verts[0].pos.y;
        for (uint32_t i = 1u; i < 6u; ++i) {
            qMinX = std::min(qMinX, verts[i].pos.x);
            qMaxX = std::max(qMaxX, verts[i].pos.x);
            qMinY = std::min(qMinY, verts[i].pos.y);
            qMaxY = std::max(qMaxY, verts[i].pos.y);
        }
        bool axisAlignedQuad = (qMaxX > qMinX + 0.5f) && (qMaxY > qMinY + 0.5f);
        const float fMinU = float(minU), fMaxU = float(maxU);
        const float fMinV = float(minV), fMaxV = float(maxV);
        const float refW = verts[0].pos.w;
        for (uint32_t i = 0u; i < 6u && axisAlignedQuad; ++i) {
            const bool onX = (std::fabs(verts[i].pos.x - qMinX) < 0.01f) || (std::fabs(verts[i].pos.x - qMaxX) < 0.01f);
            const bool onY = (std::fabs(verts[i].pos.y - qMinY) < 0.01f) || (std::fabs(verts[i].pos.y - qMaxY) < 0.01f);
            const bool onU = (std::fabs(verts[i].uv.x - fMinU) < 0.01f) || (std::fabs(verts[i].uv.x - fMaxU) < 0.01f);
            const bool onV = (std::fabs(verts[i].uv.y - fMinV) < 0.01f) || (std::fabs(verts[i].uv.y - fMaxV) < 0.01f);
            const bool flatW = (std::fabs(verts[i].pos.w - refW) < 0.001f);
            if (!onX || !onY || !onU || !onV || !flatW) {
                axisAlignedQuad = false;
            }
        }
        if (axisAlignedQuad) {
            if (maxU > minU && std::fabs((qMaxX - qMinX) - float(maxU - minU)) < 0.01f) {
                maxU = uint16_t(maxU - 1u);
            }
            if (maxV > minV && std::fabs((qMaxY - qMinY) - float(maxV - minV)) < 0.01f) {
                maxV = uint16_t(maxV - 1u);
            }
        }
    }

    // Lot 30: Provable no-op mask_test skip if surface mask bits are known zero!
    const bool effMaskTest = maskTest && !surf.maskKnownZero;
    if (setMask) {
        surf.maskKnownZero = false;
    }

    MetalHdImage* hdImg = nullptr;
    PSXDrawUniforms u{};
    u.surface_rect = { float(surf.vramX), float(surf.vramY), float(surf.vramW), float(surf.vramH) };
    const uint8_t effFilter = isVramUpload ? 0u : uint8_t(std::min<uint32_t>(gMtl.cfg.texture_filter, 6u));
    u.scale_params = {
        std::min(1.0f, float(surf.vramW) / float(std::max(1u, surf.texW))),
        std::min(1.0f, float(surf.vramH) / float(std::max(1u, surf.texH))),
        float(gMtl.cfg.dither_mode),
        float(effFilter),
    };
    const float wideRatio = (gMtl.cfg.widescreen_hack != 0) ? (16.0f / 9.0f) / (4.0f / 3.0f) : 1.0f;
    // Respect Beetle's live psx_pgxp_mode / psx_pgxp_texture_correction so database/psx_games.inc
    // overrides (e.g. Spyro PSX_COMPAT_PGXP_PCT_OFF, GT2/R4 PSX_COMPAT_PGXP_PCT_ON) take effect!
    const bool effPgxpPct = (psx_pgxp_mode != 0u && psx_pgxp_texture_correction != 0u);
    u.extra_params = {
        wideRatio,
        float(surf.vramX) + float(surf.vramW) * 0.5f,
        effPgxpPct ? 1.0f : 0.0f,
        (gMtl.cfg.hdr_enabled != 0) ? 1.0f : 0.0f,
    };

#ifdef TEXTURE_DUMPING_ENABLED
    if (textured && !isVramUpload && ShouldRunTextureTracker()) {
        EnsureTextureTrackerSyncedIfActive();
        const unsigned shift = (depthShift == 2) ? 2u : ((depthShift == 1) ? 1u : 0u);
        TTRect sampled = rhi_sampled_vram_rect(pageX, pageY, minU, minV, maxU, maxV,
                                               gMtl.twMaskX, gMtl.twMaskY, gMtl.twOrX, gMtl.twOrY, shift);
        UsedMode um{};
        um.mode = (depthShift == 2) ? TextureMode_Palette4bpp
                : (depthShift == 1) ? TextureMode_Palette8bpp
                                    : TextureMode_ABGR1555;
        um.palette_offset_x = clutX;
        um.palette_offset_y = clutY;
        bool fastpath = false, cacheHit = false;
        HdTextureHandle hdl = texture_tracker_get_hd_texture_index(
            gMtl.texTracker, sampled, &um, pageX, pageY, &fastpath, &cacheHit);
        if (!hd_handle_is_none(&hdl)) {
            HdTexture hd = texture_tracker_get_hd_texture(gMtl.texTracker, hdl);
            if (hd.texture) {
                hdImg = reinterpret_cast<MetalHdImage*>(hd.texture);
                const float tw = std::max(1.0f, float(hdImg->width));
                const float th = std::max(1.0f, float(hdImg->height));
                u.hd_vram_rect  = { float(hd.vram_rect.x), float(hd.vram_rect.y),
                                    float(hd.vram_rect.width), float(hd.vram_rect.height) };
                u.hd_texel_rect = { float(hd.texel_rect.x) / tw, float(hd.texel_rect.y) / th,
                                    float(hd.texel_rect.width) / tw, float(hd.texel_rect.height) / th };
                // Upgrade 16-bit A1BGR5Unorm surface in-place to RGBA8Unorm so HD textures keep full 8-bit RGB!
                if (!surf.needsHighPrecision) {
                    surf.needsHighPrecision = true;
                    AllocateSurfaceTextures(surf, true);
                }
            }
        }
    }
#endif

    // Check high-res framebuffer feedback (sampling a previously rendered surface in 15bpp)
    int fbSurfaceIdx = -1;
    bool fbSrcIs5551 = false;
    if (textured && !hdImg && !isVramUpload && depthShift == 0) {
        const uint32_t sw = std::max(1u, uint32_t(maxU - minU + 1));
        const uint32_t sh = std::max(1u, uint32_t(maxV - minV + 1));
        int candidate = FindSurfaceContainingRect(pageX + minU, pageY + minV, sw, sh);
        if (candidate >= 0 && candidate != surfIdx && !gMtl.surfaces[candidate].pendingClear) {
            fbSurfaceIdx = candidate;
            const auto& fs = gMtl.surfaces[candidate];
            fbSrcIs5551 = (fs.format == MTLPixelFormatA1BGR5Unorm);
            u.fb_src_rect = { float(fs.vramX), float(fs.vramY), float(fs.vramW), float(fs.vramH) };
        }
    }

    // Track sampled 16-bit VRAM region & asynchronously resolve any dirty GPU blocks on activeFrameCmd
    // before sampling 1x VRAM / CLUT — ZERO [cmd commit] and ZERO [cmd waitUntilCompleted]!
    const bool twActiveForBounds = textured && !isVramUpload &&
        (gMtl.twMaskX != 0xFF || gMtl.twMaskY != 0xFF || gMtl.twOrX != 0 || gMtl.twOrY != 0);
    bool hasGpuResolvedOverlap = false;
    if (textured && !hdImg && fbSurfaceIdx < 0) {
        const uint32_t shift = (depthShift == 2) ? 2u : ((depthShift == 1) ? 1u : 0u);
        uint32_t effMinU = minU;
        uint32_t effMaxU = maxU;
        uint32_t effMinV = minV;
        uint32_t effMaxV = maxV;
        if (twActiveForBounds) {
            // Exact post-GP0(E2h) texture-window texel bounds so masked/repeating texture windows
            // never cause false VRAM dirty overlaps or redundant self-feedback pass splits.
            effMinU = 255u; effMaxU = 0u;
            const uint32_t uHi = std::min<uint32_t>(maxU, 255u);
            for (uint32_t uu = std::min<uint32_t>(minU, uHi); uu <= uHi; ++uu) {
                const uint32_t eu = (uu & gMtl.twMaskX) | gMtl.twOrX;
                if (eu < effMinU) effMinU = eu;
                if (eu > effMaxU) effMaxU = eu;
            }
            effMinV = 255u; effMaxV = 0u;
            const uint32_t vHi = std::min<uint32_t>(maxV, 255u);
            for (uint32_t vv = std::min<uint32_t>(minV, vHi); vv <= vHi; ++vv) {
                const uint32_t ev = (vv & gMtl.twMaskY) | gMtl.twOrY;
                if (ev < effMinV) effMinV = ev;
                if (ev > effMaxV) effMaxV = ev;
            }
        }
        const uint32_t u0 = effMinU >> shift;
        const uint32_t u1 = (effMaxU >> shift) + 1u;
        const uint32_t v0 = effMinV;
        const uint32_t v1 = effMaxV + 1u;
        const uint32_t rw = std::max(1u, u1 - u0);
        const uint32_t rh = std::max(1u, v1 - v0);
        const uint32_t texX = (pageX + u0) & 1023u;
        const uint32_t texY = (pageY + v0) & 511u;
        const bool hasClut = (depthShift == 2 || depthShift == 1);
        const uint32_t clutW = (depthShift == 2) ? 16u : 256u;

        if (!isVramUpload) {
            if (AnySurfaceDirtyInRect(texX, texY, rw, rh)) {
                ResolveHiResToVram16(uint16_t(texX), uint16_t(texY), uint16_t(rw), uint16_t(rh),
                                     false, MetalSyncReason::CpuReadback, surfIdx);
            }
            if (hasClut && AnySurfaceDirtyInRect(clutX, clutY, clutW, 1u)) {
                ResolveHiResToVram16(uint16_t(clutX & 1023u), uint16_t(clutY & 511u), uint16_t(clutW), 1u, false);
            }
            hasGpuResolvedOverlap = BlockMaskOverlapsRect(gMtl.gpuResolvedBlocks, texX, texY, rw, rh) ||
                                    (hasClut && BlockMaskOverlapsRect(gMtl.gpuResolvedBlocks, clutX, clutY, clutW, 1u));
        }
        ExpandBatchVramReadRect(texX, texY, rw, rh);
        if (hasClut) {
            ExpandBatchVramReadRect(clutX, clutY, clutW, 1u);
        }
    }

    // Lot 10/12/18/22/30 Exact Texel & STP Classification:
    //   - Skips 100% transparent 0x0000 draws!
    //   - Demotes semi-trans textured draws with !HAS_STP1 out of [[color(0)]] programmable blending!
    //   - Unlocks Early-Z / HSR (`kFragEarlyZ`) whenever !HAS_ZERO & !mask_test & !semi_trans!
    //   - Disables alpha-test `discard_fragment()` on semi-trans/masked draws when !HAS_ZERO!
    uint8_t texFlags = kTexAllFlags;
    if (textured && !hdImg && fbSurfaceIdx < 0 && !isVramUpload) {
        texFlags = ClassifySampledTexels(pageX, pageY, clutX, clutY, minU, minV, maxU, maxV,
                                         depthShift, effFilter != 0u, hasGpuResolvedOverlap);
        if (texFlags == kTexHasZero) {
            // Every sampled texel in this primitive is 0x0000 (100% transparent) -> skip draw!
            return;
        }
        if (semiTrans && (texFlags & kTexHasStp1) == 0u) {
            // Lot 12/30: Textured semi-trans primitive has ZERO STP=1 texels -> never blends!
            semiTrans = false;
            blendMode = -1;
        }
        if ((texFlags & kTexHasStp1) != 0u) {
            surf.maskKnownZero = false;
        }
    } else if (textured) {
        surf.maskKnownZero = false;
    }

    const bool alphaTest = textured && !isVramUpload && (hdImg != nullptr || fbSurfaceIdx >= 0 || (texFlags & kTexHasZero) != 0u);
    uint8_t fragPath = kFragProgrammable;
    if (!effMaskTest && !semiTrans) {
        const bool canEarlyZ = !hdImg && fbSurfaceIdx < 0 && (!textured || isVramUpload || !alphaTest);
        fragPath = canEarlyZ ? kFragEarlyZ : kFragPunchThrough;
    }

    const bool effDither = dither && (gMtl.cfg.dither_mode != NEO_PS1_DITHER_OFF) && (gMtl.cfg.hdr_enabled == 0);
    if (TryPromoteFlatFullCoverClear(surfIdx, verts, vcount, primType,
                                     textured, semiTrans, effMaskTest, setMask, effDither,
                                     isSprite, isVramUpload, skipDirtyMark, coherenceOnly)) {
        return;
    }
    const bool twActive = textured && !isVramUpload &&
                          (gMtl.twMaskX != 0xFF || gMtl.twMaskY != 0xFF || gMtl.twOrX != 0 || gMtl.twOrY != 0);

    bool usePrefilterAtlas = false;
    uint32_t pfAtlasX = 0u, pfAtlasY = 0u, pfBlkU0 = 0u, pfBlkV0 = 0u, pfAtlasDim = 0u;
    if (textured && !hdImg && fbSurfaceIdx < 0 && !isVramUpload && !twActive) {
        usePrefilterAtlas = LookupOrQueuePreFilterAtlas(
            pageX, pageY, clutX, clutY, minU, minV, maxU, maxV,
            depthShift, effFilter,
            pfAtlasX, pfAtlasY, pfBlkU0, pfBlkV0, pfAtlasDim);
    }

    uint32_t psoKey = 0;
    if (textured)           psoKey |= (1u << 0);
    if (effMaskTest)        psoKey |= (1u << 1);
    if (semiTrans)          psoKey |= (1u << 2);
    if (effDither)          psoKey |= (1u << 3);
    if (hdImg != nullptr)   psoKey |= (1u << 4);
    if (fbSurfaceIdx >= 0)  psoKey |= (1u << 5);
    if (usePrefilterAtlas)  psoKey |= (1u << 6);

    const uint8_t effDepth = (isVramUpload || usePrefilterAtlas) ? 0u : (depthShift & 3u);
    const uint8_t batchFilter = usePrefilterAtlas ? 0u : effFilter;
    if (usePrefilterAtlas) {
        u.scale_params.w = 0.0f;
    }

    const uint32_t flags =
        (uint32_t(effDepth)) |
        (uint32_t(texBlendMode & 3u) << 2) |
        (uint32_t((semiTrans ? (blendMode + 1) : 0) & 7u) << 4) |
        (effDither ? (1u << 7) : 0u) |
        (effMaskTest ? (1u << 8) : 0u) |
        (setMask ? (1u << 9) : 0u) |
        (hdImg ? (1u << 10) : 0u) |
        (isSprite ? (1u << 11) : 0u) |
        ((fbSurfaceIdx >= 0) ? (1u << 12) : 0u) |
        (isVramUpload ? (1u << 13) : 0u) |
        (fbSrcIs5551 ? (1u << 14) : 0u) |
        (usePrefilterAtlas ? (1u << 15) : 0u);

    const uint32_t twPacked =
        uint32_t(gMtl.twMaskX) |
        (uint32_t(gMtl.twMaskY) << 8) |
        (uint32_t(gMtl.twOrX) << 16) |
        (uint32_t(gMtl.twOrY) << 24);

    // Track opaque full-surface / full-everDrawn cover for MTLLoadActionDontCare / MTLLoadActionClear
    TrackOpaqueFullCover(surf, verts, vcount, primType, fragPath, effMaskTest, semiTrans, isSprite);

    // Compute scissored primitive bounding box for exact FBAtlas tile dirty provenance (Lot 16!)
    float pMinX = 1e9f, pMinY = 1e9f, pMaxX = -1e9f, pMaxY = -1e9f;
    PSXMetalVertex* dst = reinterpret_cast<PSXMetalVertex*>(gMtl.vertexRing[gMtl.ringIndex].contents) + gMtl.vertexRingCursor;
    const bool usePgxpZ = (gMtl.cfg.pgxp_depth_buffer != 0);
    const float painterZ = 1.0f - std::min(0.9999f, float(++surf.drawOrderCounter) / 65536.0f);
    bool batchHasPgxpZ = false;
    for (uint32_t i = 0; i < vcount; ++i) {
        dst[i] = verts[i];
        dst[i].pos.x += float(gMtl.drawOffX);
        dst[i].pos.y += float(gMtl.drawOffY);
        pMinX = std::min(pMinX, dst[i].pos.x);
        pMinY = std::min(pMinY, dst[i].pos.y);
        pMaxX = std::max(pMaxX, dst[i].pos.x);
        pMaxY = std::max(pMaxY, dst[i].pos.y);
        if (usePgxpZ && std::isfinite(dst[i].pos.w) && dst[i].pos.w > 0.0001f && dst[i].pos.w < 1e7f) {
            dst[i].pos.z = std::clamp(dst[i].pos.w / 65536.0f, 0.0001f, 0.9999f);
            if (!isVramUpload && !isSprite && std::fabs(dst[i].pos.w - 1.0f) > 0.001f) {
                batchHasPgxpZ = true;
            }
        } else {
            dst[i].pos.z = painterZ;
        }
        dst[i].uv_limits = { uint32_t(minU) | (uint32_t(maxU) << 16),
                             uint32_t(minV) | (uint32_t(maxV) << 16) };
        if (usePrefilterAtlas) {
            dst[i].tex_meta = {
                pfAtlasX | (pfAtlasY << 16),
                pfBlkU0  | (pfBlkV0 << 16),
                pfAtlasDim,
                flags,
            };
        } else {
            dst[i].tex_meta = {
                uint32_t(pageX) | (uint32_t(pageY) << 16),
                uint32_t(clutX) | (uint32_t(clutY) << 16),
                twPacked,
                flags,
            };
        }
    }
    if (batchHasPgxpZ) {
        surf.passHasPgxpZ = true;
    }

    // Track exact ever-drawn bounds for zero-triangle black GP0(02h) MTLLoadActionClear promotion
    if (gMtl.cfg.widescreen_hack != 0 && !isSprite && !isVramUpload) {
        MarkSurfaceEverDrawnRect(surf, gMtl.clipX0, gMtl.clipY0,
                                 uint32_t(gMtl.clipX1 - gMtl.clipX0 + 1u),
                                 uint32_t(gMtl.clipY1 - gMtl.clipY0 + 1u));
    } else if (pMaxX >= pMinX && pMaxY >= pMinY) {
        const int ex0 = std::max<int>(gMtl.clipX0, int(std::floor(pMinX)));
        const int ey0 = std::max<int>(gMtl.clipY0, int(std::floor(pMinY)));
        const int ex1 = std::min<int>(gMtl.clipX1 + 1, int(std::ceil(pMaxX)) + (primType == 1u ? 1 : 0));
        const int ey1 = std::min<int>(gMtl.clipY1 + 1, int(std::ceil(pMaxY)) + (primType == 1u ? 1 : 0));
        if (ex1 > ex0 && ey1 > ey0) {
            MarkSurfaceEverDrawnRect(surf, uint32_t(ex0), uint32_t(ey0),
                                     uint32_t(ex1 - ex0), uint32_t(ey1 - ey0));
        }
    }

    // Mark exact scissored written pixels & 16x16 blocks dirty in FBAtlas provenance
    if (skipDirtyMark) {
        // Coherence partial clear (GP0 02h): never keep dormant surfaces alive or steal
        // lastWriteGen/lastDrawGen ownership; still refresh lastWriteGen on the active displayed
        // surface so direct-present duplicate detection observes in-place clears.
        if (!coherenceOnly || surfIdx == gMtl.lastDispSurfIdx) {
            surf.lastWriteGen = ++gMtl.vramWriteGen;
        }
        if (!coherenceOnly) {
            surf.lastDrawGen = surf.lastWriteGen;
        }
    } else if (!isVramUpload || effMaskTest) {
        const float epsX = (pMaxX > pMinX + 1e-3f) ? 1e-4f : 0.0f;
        const float epsY = (pMaxY > pMinY + 1e-3f) ? 1e-4f : 0.0f;
        const int rawX0 = int(std::floor(pMinX + epsX));
        const int rawY0 = int(std::floor(pMinY + epsY));
        const int rawX1 = (pMaxX > pMinX + 1e-3f) ? std::max(rawX0 + 1, int(std::ceil(pMaxX - epsX))) : int(std::ceil(pMaxX));
        const int rawY1 = (pMaxY > pMinY + 1e-3f) ? std::max(rawY0 + 1, int(std::ceil(pMaxY - epsY))) : int(std::ceil(pMaxY));
        const int sx0 = std::max<int>(gMtl.clipX0, rawX0);
        const int sy0 = std::max<int>(gMtl.clipY0, rawY0);
        const int sx1 = std::min<int>(gMtl.clipX1 + 1, rawX1 + (primType == 1u ? 1 : 0));
        const int sy1 = std::min<int>(gMtl.clipY1 + 1, rawY1 + (primType == 1u ? 1 : 0));
        if (sx1 > sx0 && sy1 > sy0) {
            MarkSurfaceDirtyRect(surf, uint32_t(sx0), uint32_t(sy0),
                                 uint32_t(sx1 - sx0), uint32_t(sy1 - sy0));
            surf.lastWriteGen = ++gMtl.vramWriteGen;
            if (!coherenceOnly) {
                surf.lastDrawGen = surf.lastWriteGen;
            }
            // An opaque non-discard axis-aligned quad strictly overwrites any older overlapping
            // surface inside its scissored interior (e.g. full-VRAM black clear quad before FMV).
            if (!isVramUpload && primType == 0u && vcount == 6u &&
                fragPath == kFragEarlyZ && !effMaskTest && !semiTrans &&
                (isSprite || gMtl.cfg.widescreen_hack == 0)) {
                bool axisAligned = true;
                for (uint32_t i = 0u; i < 6u; ++i) {
                    const bool onX = (std::fabs(dst[i].pos.x - pMinX) < 0.01f) || (std::fabs(dst[i].pos.x - pMaxX) < 0.01f);
                    const bool onY = (std::fabs(dst[i].pos.y - pMinY) < 0.01f) || (std::fabs(dst[i].pos.y - pMaxY) < 0.01f);
                    if (!onX || !onY) {
                        axisAligned = false;
                        break;
                    }
                }
                if (axisAligned) {
                    const uint32_t covX0 = std::max<uint32_t>(gMtl.clipX0, uint32_t(std::max(0.0f, std::ceil(pMinX))));
                    const uint32_t covY0 = std::max<uint32_t>(gMtl.clipY0, uint32_t(std::max(0.0f, std::ceil(pMinY))));
                    const uint32_t covX1 = std::min<uint32_t>(gMtl.clipX1 + 1u, uint32_t(std::max(0.0f, std::floor(pMaxX))));
                    const uint32_t covY1 = std::min<uint32_t>(gMtl.clipY1 + 1u, uint32_t(std::max(0.0f, std::floor(pMaxY))));
                    if (covX1 > covX0 && covY1 > covY0) {
                        ClearOtherSurfacesDirtyRect(surfIdx, false, 0ull,
                                                    covX0, covY0, covX1 - covX0, covY1 - covY0);
                    }
                }
            }
        }
    } else if (isVramUpload) {
        // Non-masked CPU->VRAM upload blitted onto the displayed surface: refresh lastWriteGen
        // so direct-present duplicate detection observes 15-bpp CPU uploads without keeping
        // dormant overlapping surfaces alive or stealing draw ownership.
        if (!coherenceOnly || surfIdx == gMtl.lastDispSurfIdx) {
            surf.lastWriteGen = ++gMtl.vramWriteGen;
        }
    }

    // Conservative per-batch scissor bounds (±1 PS1 pixel padding) for Apple TBDR tile skipping
    const bool canTighten = (gMtl.cfg.widescreen_hack == 0 && !isVramUpload && pMaxX >= pMinX && pMaxY >= pMinY);
    uint16_t bx0 = gMtl.clipX0, by0 = gMtl.clipY0, bx1 = gMtl.clipX1, by1 = gMtl.clipY1;
    if (canTighten) {
        const int tx0 = std::clamp<int>(int(std::floor(pMinX)) - 1, int(gMtl.clipX0), int(gMtl.clipX1));
        const int ty0 = std::clamp<int>(int(std::floor(pMinY)) - 1, int(gMtl.clipY0), int(gMtl.clipY1));
        const int tx1 = std::clamp<int>(int(std::ceil(pMaxX)) + 1, tx0, int(gMtl.clipX1));
        const int ty1 = std::clamp<int>(int(std::ceil(pMaxY)) + 1, ty0, int(gMtl.clipY1));
        bx0 = uint16_t(tx0);
        by0 = uint16_t(ty0);
        bx1 = uint16_t(tx1);
        by1 = uint16_t(ty1);
    }

    // Coalesce consecutive compatible batches to slash draw calls on Apple Silicon!
    bool merged = false;
    if (!gMtl.batches.empty() && !hdImg) {
        auto& prev = gMtl.batches.back();
        if (prev.surfaceIndex == surfIdx &&
            prev.psoKey == psoKey &&
            prev.fragPath == fragPath &&
            prev.texFilter == batchFilter &&
            prev.texDepth == effDepth &&
            prev.texWindow == twActive &&
            prev.alphaTest == alphaTest &&
            prev.primitiveType == primType &&
            prev.hdImage == nullptr &&
            prev.feedbackSurfaceIndex == fbSurfaceIdx &&
            prev.clipX0 == gMtl.clipX0 && prev.clipY0 == gMtl.clipY0 &&
            prev.clipX1 == gMtl.clipX1 && prev.clipY1 == gMtl.clipY1 &&
            (prev.firstVertex + prev.vertexCount) == gMtl.vertexRingCursor &&
            std::memcmp(&prev.uniforms, &u, sizeof(u)) == 0) {
            prev.vertexCount += vcount;
            prev.hasPgxpZ = prev.hasPgxpZ || batchHasPgxpZ;
            if (prev.hasTightBounds && canTighten) {
                prev.boundX0 = std::min(prev.boundX0, bx0);
                prev.boundY0 = std::min(prev.boundY0, by0);
                prev.boundX1 = std::max(prev.boundX1, bx1);
                prev.boundY1 = std::max(prev.boundY1, by1);
            } else {
                prev.hasTightBounds = false;
            }
            merged = true;
        }
    }

    if (!merged) {
        MetalDrawBatch batch{};
        batch.firstVertex = gMtl.vertexRingCursor;
        batch.vertexCount = vcount;
        batch.primitiveType = primType;
        batch.clipX0 = gMtl.clipX0;
        batch.clipY0 = gMtl.clipY0;
        batch.clipX1 = gMtl.clipX1;
        batch.clipY1 = gMtl.clipY1;
        batch.boundX0 = bx0;
        batch.boundY0 = by0;
        batch.boundX1 = bx1;
        batch.boundY1 = by1;
        batch.hasTightBounds = canTighten;
        batch.psoKey = psoKey;
        batch.fragPath = fragPath;
        batch.texFilter = batchFilter;
        batch.texDepth = effDepth;
        batch.texWindow = twActive;
        batch.alphaTest = alphaTest;
        batch.surfaceIndex = surfIdx;
        batch.feedbackSurfaceIndex = fbSurfaceIdx;
        batch.hasPgxpZ = batchHasPgxpZ;
        batch.uniforms = u;
        batch.hdImage = hdImg;
        gMtl.batches.push_back(batch);
    }

    gMtl.vertexRingCursor += vcount;
    gMtl.frameMutated = true;
}

static void BlitVram16RectToOverlappingSurfaces(uint16_t x, uint16_t y, uint16_t w, uint16_t h,
                                                bool maskTest, bool setMask) {
    if (!gMtl.open || !w || !h) return;
    VramRect subRects[4];
    const int nSub = SplitVramRect(x, y, w, h, subRects);

    bool anyOverlap = false;
    for (int i = 0; i < (int)kMaxSurfaces && !anyOverlap; ++i) {
        const auto& s = gMtl.surfaces[i];
        if (!s.active || !s.colorTex) continue;
        for (int r = 0; r < nSub; ++r) {
            if (subRects[r].x < (s.vramX + s.vramW) && (subRects[r].x + subRects[r].w) > s.vramX &&
                subRects[r].y < (s.vramY + s.vramH) && (subRects[r].y + subRects[r].h) > s.vramY) {
                anyOverlap = true;
                break;
            }
        }
    }
    if (!anyOverlap) return;

    const uint16_t savedX0 = gMtl.clipX0, savedY0 = gMtl.clipY0, savedX1 = gMtl.clipX1, savedY1 = gMtl.clipY1;
    const int16_t savedOX = gMtl.drawOffX, savedOY = gMtl.drawOffY;
    const uint8_t savedTwMX = gMtl.twMaskX, savedTwMY = gMtl.twMaskY, savedTwOX = gMtl.twOrX, savedTwOY = gMtl.twOrY;

    gMtl.drawOffX = 0;
    gMtl.drawOffY = 0;
    gMtl.twMaskX = 0xFF;
    gMtl.twMaskY = 0xFF;
    gMtl.twOrX = 0;
    gMtl.twOrY = 0;

    for (int i = 0; i < (int)kMaxSurfaces; ++i) {
        const auto& s = gMtl.surfaces[i];
        if (!s.active || !s.colorTex) continue;
        // Quads below are exact integer sub-rects clamped to the surface intersection; using the
        // full surface scissor allows consecutive disjoint LoadImage strips (e.g. 26 tile rows)
        // to coalesce into a single Metal render pass & draw call and unlock MTLLoadActionDontCare.
        gMtl.clipX0 = (uint16_t)s.vramX;
        gMtl.clipY0 = (uint16_t)s.vramY;
        gMtl.clipX1 = (uint16_t)(s.vramX + s.vramW - 1u);
        gMtl.clipY1 = (uint16_t)(s.vramY + s.vramH - 1u);
        for (int r = 0; r < nSub; ++r) {
            const uint32_t ix0 = std::max(subRects[r].x, s.vramX);
            const uint32_t iy0 = std::max(subRects[r].y, s.vramY);
            const uint32_t ix1 = std::min(subRects[r].x + subRects[r].w, s.vramX + s.vramW);
            const uint32_t iy1 = std::min(subRects[r].y + subRects[r].h, s.vramY + s.vramH);
            if (ix1 <= ix0 || iy1 <= iy0) continue;

            for (uint32_t ty = iy0; ty < iy1; ty += 256u) {
                const uint32_t th = std::min<uint32_t>(256u, iy1 - ty);
                for (uint32_t tx = ix0; tx < ix1; tx += 256u) {
                    const uint32_t tw = std::min<uint32_t>(256u, ix1 - tx);
                    PSXMetalVertex v[6]{};
                    PSXMetalVertex q0{}, q1{}, q2{}, q3{};
                    q0.pos = { float(tx),      float(ty),      0.0f, 1.0f }; q0.color = {1,1,1,1}; q0.uv = { 0.0f,     0.0f     };
                    q1.pos = { float(tx + tw), float(ty),      0.0f, 1.0f }; q1.color = {1,1,1,1}; q1.uv = { float(tw), 0.0f    };
                    q2.pos = { float(tx),      float(ty + th), 0.0f, 1.0f }; q2.color = {1,1,1,1}; q2.uv = { 0.0f,     float(th)};
                    q3.pos = { float(tx + tw), float(ty + th), 0.0f, 1.0f }; q3.color = {1,1,1,1}; q3.uv = { float(tw), float(th)};
                    v[0] = q0; v[1] = q1; v[2] = q2;
                    v[3] = q1; v[4] = q2; v[5] = q3;
                    AppendPrimitive(v, 6, 0, 0, 0, (uint16_t)(tw - 1u), (uint16_t)(th - 1u),
                                    (uint16_t)tx, (uint16_t)ty, 0, 0,
                                    1 /* raw */, 0 /* 15bpp */, false, -1 /* opaque */,
                                    maskTest, setMask, true, true /* isVramUpload */,
                                    i /* forcedSurfIdx */, false /* skipDirtyMark */, true /* coherenceOnly */);
                }
            }
        }
    }

    gMtl.clipX0 = savedX0; gMtl.clipY0 = savedY0; gMtl.clipX1 = savedX1; gMtl.clipY1 = savedY1;
    gMtl.drawOffX = savedOX; gMtl.drawOffY = savedOY;
    gMtl.twMaskX = savedTwMX; gMtl.twMaskY = savedTwMY; gMtl.twOrX = savedTwOX; gMtl.twOrY = savedTwOY;
}

// Lot 8/10/18/30: Prove whether every border strip of display rect outside the active surface
// is pure black (0x0000 in 1x VRAM and not covered by another dirty surface), allowing
// direct zero-copy true-16x presentation on PAL letterbox (e.g. Crash Bandicoot 512x216 in 512x256)!
static bool IsVramRectAllBlackOutsideSurface(uint32_t dispX, uint32_t dispY, uint32_t dispW, uint32_t dispH,
                                             int surfIdx, uint32_t ix0, uint32_t iy0, uint32_t ix1, uint32_t iy1) {
    if (gMtl.vramShadow.empty()) return false;
    const uint16_t* shadow = gMtl.vramShadow.data();
    VramRect borders[4];
    int nB = 0;
    const uint32_t dx1 = dispX + dispW;
    const uint32_t dy1 = dispY + dispH;
    if (iy0 > dispY) borders[nB++] = { dispX, dispY, dispW, iy0 - dispY };
    if (dy1 > iy1)   borders[nB++] = { dispX, iy1, dispW, dy1 - iy1 };
    if (ix0 > dispX) borders[nB++] = { dispX, iy0, ix0 - dispX, iy1 - iy0 };
    if (dx1 > ix1)   borders[nB++] = { ix1, iy0, dx1 - ix1, iy1 - iy0 };

    for (int b = 0; b < nB; ++b) {
        const auto& br = borders[b];
        if (!br.w || !br.h) continue;
        // Reject if GPU vram16Tex has async-resolved pixels in border (use GPU scanout compose safely)
        if (BlockMaskOverlapsRect(gMtl.gpuResolvedBlocks, br.x, br.y, br.w, br.h)) {
            return false;
        }
        // Reject if any other active surface has dirty pixels overlapping this border strip
        for (int i = 0; i < (int)kMaxSurfaces; ++i) {
            if (i == surfIdx) continue;
            const auto& other = gMtl.surfaces[i];
            if (!other.active || !other.colorTex) continue;
            if (BlockMaskOverlapsRect(other.dirtyBlocks, br.x, br.y, br.w, br.h) &&
                br.x < other.vramX + other.vramW && br.x + br.w > other.vramX &&
                br.y < other.vramY + other.vramH && br.y + br.h > other.vramY) {
                return false;
            }
        }
        // Check 1x VRAM words in this border strip
        for (uint32_t dy = 0; dy < br.h; ++dy) {
            const uint16_t* row = shadow + ((br.y + dy) & 511u) * kVramW;
            for (uint32_t dx = 0; dx < br.w; ++dx) {
                if ((row[(br.x + dx) & 1023u] & 0x7FFFu) != 0u) return false;
            }
        }
    }
    return true;
}

static inline simd_float4 UnpackColor(uint32_t c, const float* preciseRgb, uint32_t idx) {
    if (preciseRgb && gMtl.cfg.hdr_enabled) {
        return { preciseRgb[idx * 3 + 0], preciseRgb[idx * 3 + 1], preciseRgb[idx * 3 + 2], 1.0f };
    }
    return {
        float(c & 0xFFu) / 255.0f,
        float((c >> 8) & 0xFFu) / 255.0f,
        float((c >> 16) & 0xFFu) / 255.0f,
        1.0f,
    };
}

// ============================================================================
// LiveDebug Metrics Aggregation & Logging
// ============================================================================

static void UpdateMetricsAndLog(const BeetleMetal::PresentStats& pStats,
                                uint32_t intW, uint32_t intH,
                                bool coreMutatedVisibleFrame,
                                bool coreProgressedFrame) {
    uint32_t asyncPres = 0u, asyncInterp = 0u, asyncNdCnt = 0u;
    double asyncNdMs = 0.0, asyncNdMaxMs = 0.0, asyncGpuMs = 0.0;
    if (gMtl.presenter) {
        gMtl.presenter->TakeAsyncPresentStats(
            asyncPres, asyncInterp, asyncNdMs, asyncNdMaxMs, asyncNdCnt, asyncGpuMs);
    }

    const double now = NowMs();
    std::lock_guard<std::mutex> lock(gMtl.metricsMutex);
    if (gMtl.winStartMs == 0) gMtl.winStartMs = (uint64_t)now;

    if (coreProgressedFrame) {
        if (coreMutatedVisibleFrame) gMtl.winNativeFrames++;
        else gMtl.winDuplicatedFrames++;
    }
    gMtl.winPresentedFrames += pStats.presentedCount + asyncPres;
    gMtl.winInterpolatedFrames += pStats.interpolatedCount + asyncInterp;
    gMtl.winAsyncNdMs += asyncNdMs;
    if (asyncNdMaxMs > gMtl.winAsyncNdMaxMs) {
        gMtl.winAsyncNdMaxMs = asyncNdMaxMs;
    }
    gMtl.winAsyncNdCount += asyncNdCnt;
    if (asyncGpuMs > 0.0) {
        gMtl.winAsyncPresGpuMsSum += asyncGpuMs;
        gMtl.winAsyncPresGpuSamples++;
    }

    auto& m = gMtl.latestMetrics;
    m.struct_size = sizeof(m);
    const double hostFps = (gMtl.hostTargetFps > 20.0 && gMtl.hostTargetFps < 120.0)
                               ? gMtl.hostTargetFps
                               : (gMtl.dispPal ? 49.76 : 59.826);
    m.target_fps = float(hostFps);
    m.cpu_ms = float(gMtl.lastCpuMs);
    m.gpu_ms = float(gMtl.lastGpuMs.load(std::memory_order_relaxed));
    m.gpu_wait_ms = float(gMtl.lastGpuWaitMs);
    m.render_passes_per_frame = gMtl.frameRenderPasses;
    m.draw_calls_per_frame = gMtl.frameDrawCalls;
    m.vram_uploads_per_frame = gMtl.frameVramUploads;
    m.vram_copies_per_frame = gMtl.frameVramCopies;
    m.vram_readbacks_total = gMtl.totalReadbacks;
    m.vram_readbacks_skipped = gMtl.totalReadbacksSkipped;
    m.pso_cached_count = gMtl.psoCachedCount.load(std::memory_order_relaxed);
    m.pso_async_pending = gMtl.psoAsyncPending.load(std::memory_order_relaxed);
#ifdef TEXTURE_DUMPING_ENABLED
    m.hd_textures_active = gMtl.hdActiveCount;
    m.hd_textures_dumped = gMtl.hdDumpedCount;
#endif
    m.internal_width = intW;
    m.internal_height = intH;
    m.output_width = pStats.outputWidth;
    m.output_height = pStats.outputHeight;
    m.is_pal = gMtl.dispPal ? 1 : 0;
    m.is_interlaced = gMtl.disp480i ? 1 : 0;
    m.is_24bpp = gMtl.disp24bpp ? 1 : 0;
    m.metalfx_spatial_active = pStats.metalfxSpatialActive ? 1 : 0;
    m.fi_active = (pStats.fiActive || asyncInterp > 0u) ? 1 : 0;
    m.hdr_active = pStats.hdrActive ? 1 : 0;
    std::strncpy(m.fi_status, pStats.fiStatus, sizeof(m.fi_status) - 1);
    if (gMtl.device && gMtl.device.name) {
        std::snprintf(m.gpu_name, sizeof(m.gpu_name), "%s (%s)",
                      gMtl.device.name.UTF8String,
                      gMtl.rt.IsMetal4Active() ? "Metal 4" : "Metal 3");
    }

    const double elapsedSec = (now - double(gMtl.winStartMs)) / 1000.0;
    if (elapsedSec >= 1.0) {
        m.native_fps = float(gMtl.winNativeFrames / elapsedSec);
        m.presented_fps = float(gMtl.winPresentedFrames / elapsedSec);
        m.duplicated_fps = float(gMtl.winDuplicatedFrames / elapsedSec);
        m.interpolated_fps = float(gMtl.winInterpolatedFrames / elapsedSec);
        const uint32_t coreFrames = gMtl.winCoreFrames;
        m.emulation_speed_pct = (m.target_fps > 1.0f && coreFrames > 0u)
            ? float((double(coreFrames) / elapsedSec) / double(m.target_fps) * 100.0)
            : 0.0f;
        m.resident_memory_mb = QueryResidentMemoryMB();
        m.thermal_state = (uint32_t)[NSProcessInfo processInfo].thermalState;

        if (gMtl.ftCount > 0) {
            std::vector<double> sorted(gMtl.frametimes, gMtl.frametimes + gMtl.ftCount);
            std::sort(sorted.begin(), sorted.end());
            m.frametime_p50_ms = float(sorted[sorted.size() * 50 / 100]);
            m.frametime_p95_ms = float(sorted[std::min(sorted.size() - 1, sorted.size() * 95 / 100)]);
            m.frametime_p99_ms = float(sorted[std::min(sorted.size() - 1, sorted.size() * 99 / 100)]);
        }

        if (gMtl.logFile) {
            char isoBuf[40];
            FormatUtcIsoNow(isoBuf, sizeof(isoBuf));
            const char* fmtTag = (ActiveSurfaceFormat() == MTLPixelFormatA1BGR5Unorm)
                                     ? "a1bgr5"
                                     : (gMtl.cfg.hdr_enabled ? "rgba16f" : "rgba8");
            const char* backendTag = (m.renderer_mode == NEO_PS1_RENDERER_METAL)
                                         ? (gMtl.rt.IsMetal4Active() ? "metal4" : "metal3")
                                         : "software";
            const char* jitModeTag = (gMtl.lastJitStatus == 2)
                                         ? "lightrec_arm64"
                                         : (gMtl.lastJitStatus == 1 ? "warmup_interp" : "interpreter");
            uint32_t dispW = 320, dispH = 240;
            CurrentDisplayDimensions(dispW, dispH);
            const double effScale = (dispW > 0 && m.internal_width > 0)
                                        ? double(m.internal_width) / double(dispW)
                                        : (double(gMtl.cfg.resolution_scale_x100) / 100.0);
            const double reqScale = double(gMtl.cfg.resolution_scale_x100) / 100.0;
            const double sysFps = double(coreFrames) / elapsedSec;
            std::fprintf(gMtl.logFile,
                "%s [session=%s] [rb-perf] engine=BeetleMetalCore core_ver=%s backend=%s serial=%s fmt=%s "
                "req_scale=%.2fx scale=%.2fx int=%ux%u out=%ux%u jit=%u jit_mode=%s "
                "native_fps=%.1f pres_fps=%.1f presented_fps=%.1f dup_fps=%.1f interp_fps=%.1f sys_fps=%.1f speed=%.1f%% "
                "frame_ms=%.2f p50=%.2f p95=%.2f p99=%.2f cpu_ms=%.2f gpu_ms=%.2f wait_ms=%.2f "
                "passes=%u draws=%u vram_up=%u vram_cp=%u rb=%u rb_skip=%u pso=%u ram_mb=%.1f thermal=%u "
                "p1=%s p2=%s pad_err=%u mfx=%u fi=%s\n",
                isoBuf, gMtl.sessionId.c_str(), gMtl.coreVersionShort.c_str(),
                backendTag, gMtl.discSerial.c_str(), fmtTag,
                reqScale, effScale,
                m.internal_width, m.internal_height, m.output_width, m.output_height,
                m.jit_active, jitModeTag,
                m.native_fps, m.presented_fps, m.presented_fps, m.duplicated_fps, m.interpolated_fps,
                sysFps, m.emulation_speed_pct,
                m.frametime_p50_ms, m.frametime_p50_ms, m.frametime_p95_ms, m.frametime_p99_ms,
                m.cpu_ms, m.gpu_ms, m.gpu_wait_ms,
                m.render_passes_per_frame, m.draw_calls_per_frame,
                m.vram_uploads_per_frame, m.vram_copies_per_frame,
                m.vram_readbacks_total, m.vram_readbacks_skipped,
                m.pso_cached_count, m.resident_memory_mb, m.thermal_state,
                gMtl.p1Summary.c_str(), gMtl.p2Summary.c_str(), gMtl.padErrorsTotal,
                m.metalfx_spatial_active, m.fi_status);

            // Emit 1 Hz CPU/GPU phase & per-reason synchronization breakdown
            const double invFrames = (coreFrames > 0u) ? (1.0 / double(coreFrames)) : 0.0;
            uint32_t syncTotCount = 0;
            double syncTotMs = 0.0, syncMaxMs = 0.0;
            std::vector<double> allSync;
            for (size_t i = 0; i < (size_t)MetalSyncReason::Count; ++i) {
                const auto& b = gMtl.syncBuckets[i];
                syncTotCount += b.count;
                syncTotMs += b.totalMs;
                if (b.maxMs > syncMaxMs) syncMaxMs = b.maxMs;
                allSync.insert(allSync.end(), b.samples.begin(), b.samples.end());
            }
            double syncP50 = 0.0, syncP95 = 0.0, syncP99 = 0.0;
            if (!allSync.empty()) {
                std::sort(allSync.begin(), allSync.end());
                syncP50 = allSync[allSync.size() * 50 / 100];
                syncP95 = allSync[std::min(allSync.size() - 1, allSync.size() * 95 / 100)];
                syncP99 = allSync[std::min(allSync.size() - 1, allSync.size() * 99 / 100)];
            }
            const auto& sbRb   = gMtl.syncBuckets[(size_t)MetalSyncReason::CpuReadback];
            const auto& sbSlot = gMtl.syncBuckets[(size_t)MetalSyncReason::FrameSlotWait];
            const auto& sbMup  = gMtl.syncBuckets[(size_t)MetalSyncReason::MaskedUpload];
            const auto& sbOvcp = gMtl.syncBuckets[(size_t)MetalSyncReason::OverlapCopy];
            const auto& sbSrg  = gMtl.syncBuckets[(size_t)MetalSyncReason::StagingRingFull];
            const auto& sbVrg  = gMtl.syncBuckets[(size_t)MetalSyncReason::VertexRingFull];
            const double cpuAvgMs    = gMtl.winCpuMsSum * invFrames;
            const double lrAvgMs     = gMtl.winLightrecMsSum * invFrames;
            const double interpAvgMs = gMtl.winInterpMsSum * invFrames;
            const double cdAvgMs     = gMtl.winCdReadMsSum * invFrames;
            const double finTotAvgMs = (double(gMtl.winFinTotalNs) * 1e-6) * invFrames;
            const double nextDrwMs   = (double(gMtl.winNextDrawNs) * 1e-6) * invFrames;
            const double presEncMs   = (double(gMtl.winPresEncNs) * 1e-6) * invFrames;
            const double commitAvgMs = (double(gMtl.winCommitNs) * 1e-6) * invFrames;
            const double finOthAvgMs = (double(gMtl.winFinOtherNs) * 1e-6) * invFrames;
            const double emuRemMs    = std::max(0.0, cpuAvgMs - finTotAvgMs - lrAvgMs - interpAvgMs - cdAvgMs);
            const double asyncNdAvgMs = (gMtl.winAsyncNdCount > 0u)
                ? (gMtl.winAsyncNdMs / double(gMtl.winAsyncNdCount)) : 0.0;
            const double asyncPresGpuAvgMs = (gMtl.winAsyncPresGpuSamples > 0u)
                ? (gMtl.winAsyncPresGpuMsSum / double(gMtl.winAsyncPresGpuSamples)) : 0.0;
            std::fprintf(gMtl.logFile,
                "%s [session=%s] [rb-phases] frames=%u cpu_avg=%.2f lightrec=%.2f interp=%.2f fb=%u "
                "cd=%.2f(%u) rhi=%.2f texcls=%.2f enc=%.2f wait=%.2f "
                "sync=%u(%.2fms,max=%.2f,p50=%.2f,p95=%.2f,p99=%.2f) "
                "by_reason=[rb=%u/%.2f slot=%u/%.2f mup=%u/%.2f ovcp=%u/%.2f sring=%u/%.2f vring=%u/%.2f] "
                "fin_tot=%.2f nextdraw=%.2f(n=%u,max=%.2f) pres_enc=%.2f commit=%.2f fin=%.2f emu_rem=%.2f "
                "async_pres=%u(nd=%.2f,max=%.2f,gpu=%.2f)\n",
                isoBuf, gMtl.sessionId.c_str(), coreFrames,
                cpuAvgMs, lrAvgMs, interpAvgMs,
                gMtl.winInterpFallbacks,
                cdAvgMs, gMtl.winCdSectors,
                (double(gMtl.winRhiCmdNs) * 1e-6) * invFrames,
                (double(gMtl.winTexClassNs) * 1e-6) * invFrames,
                (double(gMtl.winEncodeNs) * 1e-6) * invFrames,
                (double(gMtl.winSyncWaitNs) * 1e-6) * invFrames,
                syncTotCount, syncTotMs, syncMaxMs, syncP50, syncP95, syncP99,
                sbRb.count, sbRb.totalMs,
                sbSlot.count, sbSlot.totalMs,
                sbMup.count, sbMup.totalMs,
                sbOvcp.count, sbOvcp.totalMs,
                sbSrg.count, sbSrg.totalMs,
                sbVrg.count, sbVrg.totalMs,
                finTotAvgMs, nextDrwMs, gMtl.winNextDrawCount, gMtl.winNextDrawMaxMs,
                presEncMs, commitAvgMs, finOthAvgMs, emuRemMs,
                gMtl.winAsyncNdCount, asyncNdAvgMs, gMtl.winAsyncNdMaxMs, asyncPresGpuAvgMs);

            /* TEMP PROBE Seg51 - remove after next capture */
            char topThrBuf[192] = {0};
            SampleTopThreadsCpuMs(gMtl.prevThrSamples, topThrBuf, sizeof(topThrBuf));
            std::fprintf(gMtl.logFile,
                "%s [session=%s] [rb-lr-probe] pgxp=%u inv_mode=%u exec=%.2f ev=%.2f calls=%u "
                "fp=%.2f(%u) cinv=%.2f(%u,%uKB) dma_inv=%u(%uKB) pre=%u emit=%u(%uKB) "
                "wcomp=%.2f inst=%u rw=%u rw_tag=%u spgp=%u inv_all=%u top_thr=[%s]\n",
                isoBuf, gMtl.sessionId.c_str(),
                gMtl.lastLrPgxpModes, gMtl.lastLrInvMode,
                (double(gMtl.winLrExecNs) * 1e-6) * invFrames,
                (double(gMtl.winLrEvNs) * 1e-6) * invFrames,
                gMtl.winLrExecCalls,
                (double(gMtl.winLrFirstPassNs) * 1e-6) * invFrames, gMtl.winLrFirstPassCnt,
                (double(gMtl.winLrCodeInvNs) * 1e-6) * invFrames, gMtl.winLrCodeInvCnt,
                (unsigned)(gMtl.winLrCodeInvBytes >> 10),
                gMtl.winLrDmaInvCnt, (unsigned)(gMtl.winLrDmaInvBytes >> 10),
                gMtl.winLrPrecompileCnt, gMtl.winLrEmitCnt, (unsigned)(gMtl.winLrEmitBytes >> 10),
                double(gMtl.winLrWorkerCompileNs) * 1e-6, gMtl.winLrInstallCnt,
                gMtl.winLrRwCnt, gMtl.winLrRwTagCnt,
                gMtl.winLrSpgpSlowCnt, gMtl.winLrInvAllCnt,
                topThrBuf);

            const BeetleMetal::GpuPassWindowSnapshot gp = gMtl.rt.TakeGpuPassWindow();
            const double invGp = (gp.sampleCount > 0u) ? (1.0 / double(gp.sampleCount)) : 0.0;
            auto texFilterName = [](uint32_t v) -> const char* {
                switch (v) {
                    case NEO_PS1_TEXFILTER_NEAREST:  return "nearest";
                    case NEO_PS1_TEXFILTER_BILINEAR: return "bilinear";
                    case NEO_PS1_TEXFILTER_3POINT:   return "3point";
                    case NEO_PS1_TEXFILTER_SABR:     return "sabr";
                    case NEO_PS1_TEXFILTER_XBR:      return "xbr";
                    case NEO_PS1_TEXFILTER_XBRZ:     return "xbrz";
                    case NEO_PS1_TEXFILTER_JINC2:    return "jinc2";
                    default:                         return "other";
                }
            };
            auto postFilterName = [](uint32_t v) -> const char* {
                switch (v) {
                    case NEO_PS1_POST_NONE:    return "none";
                    case NEO_PS1_POST_FSR1:    return "fsr1";
                    case NEO_PS1_POST_CAS:     return "cas";
                    case NEO_PS1_POST_FXAA:    return "fxaa";
                    case NEO_PS1_POST_ANIME4K: return "anime4k";
                    case NEO_PS1_POST_CRT:     return "crt";
                    default:                   return "other";
                }
            };
            auto smaaName = [](uint32_t v) -> const char* {
                switch (v) {
                    case NEO_PS1_SMAA_OFF:    return "off";
                    case NEO_PS1_SMAA_LOW:    return "low";
                    case NEO_PS1_SMAA_MEDIUM: return "med";
                    case NEO_PS1_SMAA_HIGH:   return "high";
                    case NEO_PS1_SMAA_ULTRA:  return "ultra";
                    default:                  return "other";
                }
            };
            const uint32_t avgVerts = uint32_t(double(gMtl.winVerticesSum) * invFrames + 0.5);
            std::fprintf(gMtl.logFile,
                "%s [session=%s] [rb-gpu-passes] cfg=texf:%s,post:%s,smaa:%s,mfx_cfg:%u,hdr:%u,adapt:%u,depth:%u "
                "direct=%u/%u scan=%u verts=%u ts=%u samples=%u ovf=%u "
                "gpu_tot=%.2f vram=%.2f raster=%.2f scanout=%.2f pre=%.2f mfx=%.2f post=%.2f "
                "smaa_e=%.2f smaa_w=%.2f smaa_b=%.2f bloom=%.2f fi=%.2f pres=%.2f "
                "off=%.2f pcb=%.2f dwg=%.2f wall=%.2f\n",
                isoBuf, gMtl.sessionId.c_str(),
                texFilterName(gMtl.cfg.texture_filter),
                postFilterName(gMtl.cfg.post_filter),
                smaaName(gMtl.cfg.smaa_preset),
                gMtl.cfg.metalfx_spatial ? 1u : 0u,
                gMtl.cfg.hdr_enabled ? 1u : 0u,
                gMtl.cfg.adaptive_smoothing ? 1u : 0u,
                gMtl.cfg.pgxp_depth_buffer ? 1u : 0u,
                gMtl.winDirectPresentFrames, coreFrames, gMtl.winScanoutComposeFrames, avgVerts,
                gp.timestampAvailable ? 1u : 0u, gp.sampleCount, gp.overflowFrames,
                gp.totalGpuMs * invGp,
                gp.stageMs[(size_t)BeetleMetal::GpuPassStage::Vram] * invGp,
                gp.stageMs[(size_t)BeetleMetal::GpuPassStage::Raster] * invGp,
                gp.stageMs[(size_t)BeetleMetal::GpuPassStage::Scanout] * invGp,
                gp.stageMs[(size_t)BeetleMetal::GpuPassStage::PreResolve] * invGp,
                gp.stageMs[(size_t)BeetleMetal::GpuPassStage::MetalFx] * invGp,
                gp.stageMs[(size_t)BeetleMetal::GpuPassStage::Post] * invGp,
                gp.stageMs[(size_t)BeetleMetal::GpuPassStage::SmaaEdge] * invGp,
                gp.stageMs[(size_t)BeetleMetal::GpuPassStage::SmaaWeight] * invGp,
                gp.stageMs[(size_t)BeetleMetal::GpuPassStage::SmaaBlend] * invGp,
                gp.stageMs[(size_t)BeetleMetal::GpuPassStage::Bloom] * invGp,
                gp.stageMs[(size_t)BeetleMetal::GpuPassStage::FrameInterp] * invGp,
                gp.stageMs[(size_t)BeetleMetal::GpuPassStage::Present] * invGp,
                gp.offscreenGpuMs * invGp,
                gp.presentCbGpuMs * invGp,
                gp.drawableWaitGapMs * invGp,
                gp.spanWallMs * invGp);
            std::fflush(gMtl.logFile);
        } else {
            gMtl.rt.ResetGpuPassWindow();
        }

        gMtl.winStartMs = (uint64_t)now;
        gMtl.winCoreFrames = 0;
        gMtl.winNativeFrames = 0;
        gMtl.winPresentedFrames = 0;
        gMtl.winDuplicatedFrames = 0;
        gMtl.winInterpolatedFrames = 0;
        gMtl.winCpuMsSum = 0.0;
        gMtl.winLightrecMsSum = 0.0;
        gMtl.winInterpMsSum = 0.0;
        gMtl.winCdReadMsSum = 0.0;
        gMtl.winInterpFallbacks = 0;
        gMtl.winCdSectors = 0;
        gMtl.winRhiCmdNs = 0;
        gMtl.winTexClassNs = 0;
        gMtl.winEncodeNs = 0;
        gMtl.winSyncWaitNs = 0;
        gMtl.winNextDrawNs = 0;
        gMtl.winNextDrawMaxMs = 0.0;
        gMtl.winNextDrawCount = 0;
        gMtl.winAsyncNdMs = 0.0;
        gMtl.winAsyncNdMaxMs = 0.0;
        gMtl.winAsyncNdCount = 0;
        gMtl.winAsyncPresGpuMsSum = 0.0;
        gMtl.winAsyncPresGpuSamples = 0;
        gMtl.winPresEncNs = 0;
        gMtl.winCommitNs = 0;
        gMtl.winFinOtherNs = 0;
        gMtl.winFinTotalNs = 0;
        gMtl.winVerticesSum = 0;
        gMtl.winDirectPresentFrames = 0;
        gMtl.winScanoutComposeFrames = 0;
        gMtl.ResetLrProbeWindow();
        for (size_t i = 0; i < (size_t)MetalSyncReason::Count; ++i) {
            gMtl.syncBuckets[i].Reset();
        }
    }
}

static void LogMetalRuntimeError(const char* msg) {
    if (!msg || !msg[0]) return;
    std::lock_guard<std::mutex> lock(gMtl.metricsMutex);
    if (gMtl.logFile) {
        char isoBuf[40];
        FormatUtcIsoNow(isoBuf, sizeof(isoBuf));
        std::fprintf(gMtl.logFile, "%s [session=%s] %s\n", isoBuf, gMtl.sessionId.c_str(), msg);
        std::fflush(gMtl.logFile);
    }
}

static bool EnsureMetalInitialized() {
    if (gMtl.initialized) return true;

    if (!gMtl.configApplied) {
        InitDefaultConfig(gMtl.cfg);
    }
    gMtl.device = MTLCreateSystemDefaultDevice();
    if (!gMtl.device) return false;
    if (!gMtl.rt.Init(gMtl.device)) return false;
    gMtl.rt.SetErrorLogCallback(&LogMetalRuntimeError);
    gMtl.library = LoadCoreMetallib(gMtl.device);
    if (!gMtl.library) return false;

    OpenBinaryArchive();

    for (uint32_t i = 0; i < kMaxInFlight; ++i) {
        gMtl.slotSem[i] = dispatch_semaphore_create(1);
    }
    gMtl.ringIndex = 0;
    gMtl.renderPsos = [NSMutableDictionary dictionary];
    gMtl.blitPsos = [NSMutableDictionary dictionary];

    ProbeA1BGR5Support();

    // Hardware-tiled MTLStorageModePrivate 1024x512 R16Uint VRAM + CPU shadow + per-frame staging ring.
    // Eliminates cross-frame shared-buffer races (kMaxInFlight=3) and unlocks Apple Silicon 2D texture cache tiling!
    gMtl.vramShadow.assign(kVramW * kVramH, 0u);

    MTLTextureDescriptor* vd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Uint
                                                                                  width:kVramW
                                                                                 height:kVramH
                                                                              mipmapped:NO];
    vd.storageMode = MTLStorageModePrivate;
    vd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    gMtl.vram16Tex = [gMtl.device newTextureWithDescriptor:vd];
    if (!gMtl.vram16Tex) return false;
    gMtl.rt.TrackAllocation(gMtl.vram16Tex);
    gMtl.vramCopyScratchTex = [gMtl.device newTextureWithDescriptor:vd];
    if (!gMtl.vramCopyScratchTex) return false;
    gMtl.rt.TrackAllocation(gMtl.vramCopyScratchTex);

    for (uint32_t i = 0; i < kMaxInFlight; ++i) {
        gMtl.vramUploadRing[i] = [gMtl.device newBufferWithLength:kVramUploadRingBytes
                                                          options:MTLResourceStorageModeShared];
        if (!gMtl.vramUploadRing[i]) return false;
        gMtl.rt.TrackAllocation(gMtl.vramUploadRing[i]);
    }
    gMtl.vramReadbackBuf = [gMtl.device newBufferWithLength:kVramReadbackBufBytes
                                                    options:MTLResourceStorageModeShared];
    if (!gMtl.vramReadbackBuf) return false;
    gMtl.rt.TrackAllocation(gMtl.vramReadbackBuf);
    gMtl.pendingVramBlits.reserve(128);

    // Triple-buffered persistent shared vertex ring
    const size_t ringBytes = kMaxVerticesPerFrame * sizeof(PSXMetalVertex);
    for (uint32_t i = 0; i < kMaxInFlight; ++i) {
        gMtl.vertexRing[i] = [gMtl.device newBufferWithLength:ringBytes options:MTLResourceStorageModeShared];
        if (!gMtl.vertexRing[i]) return false;
        gMtl.rt.TrackAllocation(gMtl.vertexRing[i]);
    }

    // Samplers & 1x1 dummy texture
    MTLSamplerDescriptor* ls = [MTLSamplerDescriptor new];
    ls.minFilter = MTLSamplerMinMagFilterLinear;
    ls.magFilter = MTLSamplerMinMagFilterLinear;
    ls.mipFilter = MTLSamplerMipFilterLinear;
    ls.sAddressMode = MTLSamplerAddressModeClampToEdge;
    ls.tAddressMode = MTLSamplerAddressModeClampToEdge;
    gMtl.linearSampler = [gMtl.device newSamplerStateWithDescriptor:ls];

    MTLSamplerDescriptor* ns = [MTLSamplerDescriptor new];
    ns.minFilter = MTLSamplerMinMagFilterNearest;
    ns.magFilter = MTLSamplerMinMagFilterNearest;
    ns.sAddressMode = MTLSamplerAddressModeClampToEdge;
    ns.tAddressMode = MTLSamplerAddressModeClampToEdge;
    gMtl.nearestSampler = [gMtl.device newSamplerStateWithDescriptor:ns];

    MTLTextureDescriptor* dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                  width:1 height:1 mipmapped:NO];
    dd.storageMode = MTLStorageModeShared;
    dd.usage = MTLTextureUsageShaderRead;
    gMtl.dummyTex = [gMtl.device newTextureWithDescriptor:dd];
    uint32_t zeroPx = 0;
    [gMtl.dummyTex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&zeroPx bytesPerRow:4];
    gMtl.rt.TrackAllocation(gMtl.dummyTex);

    // Depth stencil states
    MTLDepthStencilDescriptor* dsdA = [MTLDepthStencilDescriptor new];
    dsdA.depthCompareFunction = MTLCompareFunctionAlways;
    dsdA.depthWriteEnabled = YES;
    gMtl.depthAlwaysWrite = [gMtl.device newDepthStencilStateWithDescriptor:dsdA];

    MTLDepthStencilDescriptor* dsdL = [MTLDepthStencilDescriptor new];
    dsdL.depthCompareFunction = MTLCompareFunctionLessEqual;
    dsdL.depthWriteEnabled = YES;
    gMtl.depthLessEqualWrite = [gMtl.device newDepthStencilStateWithDescriptor:dsdL];

    // Compute pipelines
    auto buildComp = [&](NSString* name) -> id<MTLComputePipelineState> {
        id<MTLFunction> fn = [gMtl.library newFunctionWithName:name];
        NSError* err = nil;
        return fn ? [gMtl.device newComputePipelineStateWithFunction:fn error:&err] : nil;
    };
    gMtl.resolveToVram16Pso = buildComp(@"psx_resolve_to_vram16_comp");
    gMtl.vramCopyPso        = buildComp(@"psx_vram_copy_comp");
    gMtl.scanoutComposePso  = buildComp(@"psx_scanout_compose_comp");
    gMtl.preFilterBakePso   = buildComp(@"psx_prefilter_bake_comp");

    // Presentation engine (shared Metal 4 / Metal 3 runtime)
    gMtl.presenter = std::make_unique<BeetleMetal::MetalPresenter>(&gMtl.rt, gMtl.library, gMtl.binaryArchive);
    gMtl.presenter->ApplyConfig(gMtl.cfg);
    if (gMtl.pendingMainLayer) {
        gMtl.presenter->SetMainLayer(gMtl.pendingMainLayer, gMtl.pendingSurfaceW, gMtl.pendingSurfaceH);
    }
    if (gMtl.pendingExtLayer) {
        gMtl.presenter->SetExternalLayer(gMtl.pendingExtLayer);
    }
    if (gMtl.pendingSlangHook) {
        gMtl.presenter->SetSlangHook(gMtl.pendingSlangHook, gMtl.pendingSlangUserData);
    }

    gMtl.initialized = true;
    return true;
}

} // namespace

// ============================================================================
// C Interface Implementation (rhi_lib_metal.h)
// ============================================================================

extern "C" {

bool rhi_metal_open(bool is_pal) {
    if (!EnsureMetalInitialized()) return false;
    content_is_pal = is_pal;
    gMtl.clipX0 = 0; gMtl.clipY0 = 0; gMtl.clipX1 = 1023; gMtl.clipY1 = 511;
    gMtl.drawOffX = 0; gMtl.drawOffY = 0;
    gMtl.twMaskX = 0xFF; gMtl.twMaskY = 0xFF; gMtl.twOrX = 0; gMtl.twOrY = 0;
    gMtl.maskSetOR = 0; gMtl.maskEvalAND = 0;
    gMtl.dispVramX = 0; gMtl.dispVramY = 0;
    gMtl.horizStart = 0x260; gMtl.horizEnd = 0xC60;
    gMtl.vertStart = 0x10; gMtl.vertEnd = 0x100;
    gMtl.disp24bpp = false;
    gMtl.dispPal = is_pal;
    gMtl.disp480i = false;
    gMtl.dispWidthMode = WIDTH_MODE_320;
    gMtl.displayEnabled = false;
    gMtl.fieldOdd = false;
    gMtl.frameMutated = false;
    gMtl.lastVisValid = false;
    gMtl.lastVisSurfIdx = -1;
    gMtl.scanoutValid = false;
    gMtl.scanoutLastUsedFrame = 0;
    gMtl.lastClipSurfIdx = -1;
    gMtl.lastDispSurfIdx = -1;
    std::memset(gMtl.psoFastCache, 0, sizeof(gMtl.psoFastCache));
    gMtl.frameSlotAcquired = false;
    gMtl.deferredBackbufferSlot = false;
    gMtl.deferredBackbufferVblanks = 0;
    gMtl.open = true;
    gMtl.frameCounter = 0;
    gMtl.totalReadbacks = 0;
    gMtl.totalReadbacksSkipped = 0;
    gMtl.vramWriteGen = 1;
    gMtl.frameMidGpuMs = 0.0;
    gMtl.vramUploadCursor = 0;
    gMtl.pendingVramBlits.clear();
    gMtl.gpuResolvedBlocks = BlockMask{};
    gMtl.pendingPoolFlush.store(false, std::memory_order_relaxed);
    gMtl.pendingMemoryPressure.store(0u, std::memory_order_relaxed);
    gMtl.pendingTrackerConfig.store(false, std::memory_order_relaxed);
    gMtl.pendingTrackerReload.store(false, std::memory_order_relaxed);
    gMtl.texTrackerSyncedOnce = false;
    std::memset(gMtl.tileVersion, 0, sizeof(gMtl.tileVersion));
    std::memset(gMtl.clutChunkVersion, 0, sizeof(gMtl.clutChunkVersion));
    std::memset(gMtl.texClassCache, 0, sizeof(gMtl.texClassCache));
    std::memset(gMtl.texClassCacheVictim, 0, sizeof(gMtl.texClassCacheVictim));
    InvalidatePreFilterCache();
    gMtl.preFilterBatchEpoch = 1;
    gMtl.vramShadow.assign(kVramW * kVramH, 0u);
    StageVramRectUpload(0, 0, kVramW, kVramH);
    {
        std::lock_guard<std::mutex> lock(gMtl.metricsMutex);
        gMtl.winStartMs = 0;
        gMtl.winCoreFrames = 0;
        gMtl.winNativeFrames = 0;
        gMtl.winPresentedFrames = 0;
        gMtl.winDuplicatedFrames = 0;
        gMtl.winInterpolatedFrames = 0;
        gMtl.ftCursor = 0;
        gMtl.ftCount = 0;
        gMtl.lastCpuMs = 0.0;
        gMtl.lastGpuWaitMs = 0.0;
        gMtl.cycleGpuWaitMs = 0.0;
        gMtl.lastGpuMs.store(0.0, std::memory_order_relaxed);
        gMtl.lastPresentedGpuMs.store(0.0, std::memory_order_relaxed);
        gMtl.lastUnpresentedGpuMs.store(0.0, std::memory_order_relaxed);
        gMtl.latestMetrics = NeoBeetleMetalMetrics{};
        gMtl.winNextDrawNs = 0;
        gMtl.winNextDrawMaxMs = 0.0;
        gMtl.winNextDrawCount = 0;
        gMtl.winAsyncNdMs = 0.0;
        gMtl.winAsyncNdMaxMs = 0.0;
        gMtl.winAsyncNdCount = 0;
        gMtl.winAsyncPresGpuMsSum = 0.0;
        gMtl.winAsyncPresGpuSamples = 0;
        gMtl.winPresEncNs = 0;
        gMtl.winCommitNs = 0;
        gMtl.winFinOtherNs = 0;
        gMtl.winFinTotalNs = 0;
        gMtl.winVerticesSum = 0;
        gMtl.winDirectPresentFrames = 0;
        gMtl.winScanoutComposeFrames = 0;
        gMtl.rt.ResetGpuPassWindow();
    }
    std::memset(gMtl.clutRowValid, 0, sizeof(gMtl.clutRowValid));
    ResetBatchVramReadBounds();
    gMtl.batches.reserve(1024);
    rhi_metal_refresh_variables();

    if (gMtl.cfg.async_pso) {
        PrewarmCommonPSOsAsync(ActiveSurfaceFormat(),
                               gMtl.cfg.pgxp_depth_buffer != 0,
                               uint8_t(std::min<uint32_t>(gMtl.cfg.texture_filter, 6u)));
    }

#ifdef TEXTURE_DUMPING_ENABLED
    ProbeHdTexturePackPresent();
    SyncTextureTrackerOnEmuThread(false);
    gMtl.pendingTrackerConfig.store(false, std::memory_order_relaxed);
    gMtl.pendingTrackerReload.store(false, std::memory_order_relaxed);
#endif
    return true;
}

void rhi_metal_close(void) {
    gMtl.open = false;
    ReleaseBatchResources();
    gMtl.pendingVramBlits.clear();
    gMtl.rt.WaitIdleSync();

    if (gMtl.frameSlotAcquired) {
        const uint32_t heldSlot = gMtl.ringIndex % kMaxInFlight;
        if (gMtl.slotSem[heldSlot]) {
            dispatch_semaphore_signal(gMtl.slotSem[heldSlot]);
        }
        gMtl.frameSlotAcquired = false;
    }
    gMtl.deferredBackbufferSlot = false;
    gMtl.deferredBackbufferVblanks = 0;

    // Wait for all in-flight command buffers across every ring slot before tearing down surfaces/tracker
    bool acquired[kMaxInFlight] = {};
    for (uint32_t i = 0; i < kMaxInFlight; ++i) {
        if (gMtl.slotSem[i] &&
            dispatch_semaphore_wait(gMtl.slotSem[i], dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC)) == 0) {
            acquired[i] = true;
        }
    }
    for (uint32_t i = 0; i < kMaxInFlight; ++i) {
        if (acquired[i] && gMtl.slotSem[i]) {
            dispatch_semaphore_signal(gMtl.slotSem[i]);
        }
    }

    SaveBinaryArchive();

#ifdef TEXTURE_DUMPING_ENABLED
    if (gMtl.texTracker) {
        texture_tracker_free(gMtl.texTracker);
        gMtl.texTracker = nullptr;
    }
    if (gMtl.defaultHdImg) {
        MtlTTRelease(nullptr, reinterpret_cast<TTGpuImage*>(gMtl.defaultHdImg));
        gMtl.defaultHdImg = nullptr;
    }
#endif

    for (auto& s : gMtl.surfaces) {
        if (s.colorTex) gMtl.rt.RetireAllocation(s.colorTex);
        if (s.depthTex) gMtl.rt.RetireAllocation(s.depthTex);
        s = MetalVramSurface{};
    }
    for (auto& r : gMtl.recycledPool) {
        if (r.tex) gMtl.rt.RetireAllocation(r.tex);
        r = RecycledSurfaceTex{};
    }
    gMtl.lastClipSurfIdx = -1;
    gMtl.lastDispSurfIdx = -1;
    std::memset(gMtl.psoFastCache, 0, sizeof(gMtl.psoFastCache));
    if (gMtl.scanoutTex) gMtl.rt.RetireAllocation(gMtl.scanoutTex);
    gMtl.scanoutTex = nil;
    gMtl.scanoutW = 0;
    gMtl.scanoutH = 0;
    gMtl.scanoutFmt = MTLPixelFormatInvalid;
    gMtl.scanoutValid = false;
    gMtl.scanoutSurfIdx = -1;
    if (gMtl.swUploadTex) gMtl.rt.RetireAllocation(gMtl.swUploadTex);
    gMtl.swUploadTex = nil;
    gMtl.swW = 0;
    gMtl.swH = 0;
    ReleasePreFilterAtlas();
    gMtl.copyScratch.clear();
    if (!gMtl.vramShadow.empty()) {
        std::fill(gMtl.vramShadow.begin(), gMtl.vramShadow.end(), uint16_t(0));
    }
    gMtl.gpuResolvedBlocks = BlockMask{};
    gMtl.lastVisValid = false;
    gMtl.lastVisSurfIdx = -1;
    gMtl.texTrackerSyncedOnce = false;
    gMtl.pendingTrackerConfig.store(false, std::memory_order_relaxed);
    gMtl.pendingTrackerReload.store(false, std::memory_order_relaxed);
    gMtl.vramUploadCursor = 0;
    gMtl.frameMidGpuMs = 0.0;
    gMtl.winStartMs = 0;
    gMtl.winCoreFrames = 0;
    gMtl.winNativeFrames = 0;
    gMtl.winPresentedFrames = 0;
    gMtl.winDuplicatedFrames = 0;
    gMtl.winInterpolatedFrames = 0;
    gMtl.winCpuMsSum = 0.0;
    gMtl.winLightrecMsSum = 0.0;
    gMtl.winInterpMsSum = 0.0;
    gMtl.winCdReadMsSum = 0.0;
    gMtl.winInterpFallbacks = 0;
    gMtl.winCdSectors = 0;
    gMtl.winRhiCmdNs = 0;
    gMtl.winTexClassNs = 0;
    gMtl.winEncodeNs = 0;
    gMtl.winSyncWaitNs = 0;
    gMtl.winNextDrawNs = 0;
    gMtl.winNextDrawMaxMs = 0.0;
    gMtl.winNextDrawCount = 0;
    gMtl.winAsyncNdMs = 0.0;
    gMtl.winAsyncNdMaxMs = 0.0;
    gMtl.winAsyncNdCount = 0;
    gMtl.winAsyncPresGpuMsSum = 0.0;
    gMtl.winAsyncPresGpuSamples = 0;
    gMtl.winPresEncNs = 0;
    gMtl.winCommitNs = 0;
    gMtl.winFinOtherNs = 0;
    gMtl.winFinTotalNs = 0;
    gMtl.winVerticesSum = 0;
    gMtl.winDirectPresentFrames = 0;
    gMtl.winScanoutComposeFrames = 0;
    gMtl.ResetLrProbeWindow();
    gMtl.prevThrSamples.clear();
    gMtl.rt.ResetGpuPassWindow();
    for (size_t i = 0; i < (size_t)MetalSyncReason::Count; ++i) {
        gMtl.syncBuckets[i].Reset();
    }
    if (gMtl.presenter) {
        gMtl.presenter->EvictTransientTargets();
    }
    // Drain retired allocations from residency set & scrub persistent arg tables before next session
    gMtl.rt.WaitIdleSync();
    gMtl.rt.FlushResidencyAndResetArgTables(gMtl.dummyTex);
    {
        std::lock_guard<std::mutex> lock(gMtl.metricsMutex);
        gMtl.lastGpuMs.store(0.0, std::memory_order_relaxed);
        gMtl.lastPresentedGpuMs.store(0.0, std::memory_order_relaxed);
        gMtl.lastUnpresentedGpuMs.store(0.0, std::memory_order_relaxed);
        gMtl.lastCpuMs = 0.0;
        gMtl.lastGpuWaitMs = 0.0;
        gMtl.cycleGpuWaitMs = 0.0;
        gMtl.ftCursor = 0;
        gMtl.ftCount = 0;
        gMtl.latestMetrics = NeoBeetleMetalMetrics{};
        if (gMtl.logFile) {
            std::fclose(gMtl.logFile);
            gMtl.logFile = nullptr;
        }
    }
}

void rhi_metal_refresh_variables(void) {
    std::lock_guard<std::mutex> lock(gMtl.configMutex);
    psx_gpu_dither_mode = static_cast<enum dither_mode>(gMtl.cfg.dither_mode);
    widescreen_hack = gMtl.cfg.widescreen_hack;
    crop_overscan = (int)gMtl.cfg.crop_overscan;
    psx_gte_overclock = (gMtl.cfg.gte_overclock != 0);
    // Preserve libretro.c check_variables + apply_compatibility_settings cd_2x_speedup;
    // only guard against an invalid 0 multiplier (would stall PS_CDC on ARM64).
    if (cd_2x_speedup == 0) {
        cd_2x_speedup = std::clamp(gMtl.cfg.cd_speedup, 1u, 7u);
    }
    fast_pal = (gMtl.cfg.fast_pal != 0);
    if (gMtl.presenter) {
        gMtl.presenter->ApplyConfig(gMtl.cfg);
    }
#ifdef TEXTURE_DUMPING_ENABLED
    gMtl.pendingTrackerConfig.store(true, std::memory_order_release);
#endif
}

void rhi_metal_get_system_av_info(struct retro_system_av_info* info) {
    if (!info) return;
    std::memset(info, 0, sizeof(*info));
    info->timing.fps = rhi_common_get_timing_fps();
    info->timing.sample_rate = SOUND_FREQUENCY;
    info->geometry.base_width = 320;
    info->geometry.base_height = gMtl.dispPal ? 256 : 240;
    info->geometry.max_width = 640 * 16;
    info->geometry.max_height = 512 * 16;
    info->geometry.aspect_ratio = (gMtl.cfg.widescreen_hack != 0) ? (16.0f / 9.0f) : (4.0f / 3.0f);
}

void rhi_metal_prepare_frame(void) {
    if (!gMtl.open) return;

    gMtl.lastGpuWaitMs = 0.0;
    gMtl.frameMidGpuMs = 0.0;

    // Acquire the in-flight GPU slot lazily on first real GPU work (vertex/VRAM/present)
    // instead of eagerly here: zero-work duplicate vblanks on 25/30 FPS games (e.g. Crash PAL)
    // skip slotSem completely, eliminating 25-33 ms duplicate-vblank stalls and granting +20 ms
    // of extra GPU pipeline slack before the next unique frame needs the ring slot.
    // - If Vblank A deferred offscreen backbuffer draws, keep the queued batches open so Vblank B's
    //   draws coalesce into ONE single TBDR render pass with full Memoryless Early-Z/HSR.
    // - If an inter-frame savestate restore already acquired the slot and queued VRAM uploads/batches,
    //   encode them before new draws.
    if (gMtl.frameSlotAcquired) {
        if (gMtl.deferredBackbufferSlot) {
            gMtl.deferredBackbufferSlot = false;
        } else if (!gMtl.pendingVramBlits.empty() || !gMtl.batches.empty()) {
            EncodeBatchesToCommandBuffer(false);
        }
    } else {
        ReleaseBatchResources();
    }

    gMtl.frameMutated = false;
    gMtl.frameDrawCalls = 0;
    gMtl.frameVertices = 0;
    gMtl.frameRenderPasses = 0;
    gMtl.frameVramUploads = 0;
    gMtl.frameVramCopies = 0;
    gMtl.fieldOdd = !gMtl.fieldOdd;
    gMtl.frameCounter++;

    // Thread-safe flush of pooled/scanout/resized textures on scale, HDR, dither, or depth change
    if (gMtl.pendingPoolFlush.exchange(false, std::memory_order_acq_rel)) {
        if (!gMtl.pendingVramBlits.empty() || !gMtl.batches.empty()) {
            EncodeBatchesToCommandBuffer(false);
        }
        gMtl.deferredBackbufferSlot = false;
        gMtl.deferredBackbufferVblanks = 0;
        for (auto& r : gMtl.recycledPool) {
            if (r.tex) gMtl.rt.RetireAllocation(r.tex);
            r = RecycledSurfaceTex{};
        }
        if (gMtl.scanoutTex) gMtl.rt.RetireAllocation(gMtl.scanoutTex);
        gMtl.scanoutTex = nil;
        gMtl.scanoutW = gMtl.scanoutH = 0;
        gMtl.scanoutFmt = MTLPixelFormatInvalid;
        gMtl.scanoutValid = false;
        for (int i = 0; i < (int)kMaxSurfaces; ++i) {
            auto& s = gMtl.surfaces[i];
            if (s.active) {
                AllocateSurfaceTextures(s, true);
            }
        }
        // Also drop old-scale textures returned during AllocateSurfaceTextures safely!
        for (auto& r : gMtl.recycledPool) {
            if (r.tex) gMtl.rt.RetireAllocation(r.tex);
            r = RecycledSurfaceTex{};
        }
        gMtl.lastClipSurfIdx = -1;
        gMtl.lastVisValid = false;
        gMtl.frameMutated = true;
    }

#ifdef TEXTURE_DUMPING_ENABLED
    const bool doReload = gMtl.pendingTrackerReload.exchange(false, std::memory_order_acq_rel);
    const bool doCfg    = gMtl.pendingTrackerConfig.exchange(false, std::memory_order_acq_rel);
    if (doReload || doCfg) {
        SyncTextureTrackerOnEmuThread(doReload);
    }
#endif

    // Reclaim the 88 MiB pre-filter atlas immediately if user switched away from SABR/xBR/xBRZ
    if (gMtl.preFilterAtlasTex &&
        gMtl.cfg.texture_filter != NEO_PS1_TEXFILTER_SABR &&
        gMtl.cfg.texture_filter != NEO_PS1_TEXFILTER_XBR &&
        gMtl.cfg.texture_filter != NEO_PS1_TEXFILTER_XBRZ) {
        if (!gMtl.pendingVramBlits.empty() || !gMtl.batches.empty()) {
            EncodeBatchesToCommandBuffer(false);
        }
        ReleasePreFilterAtlas();
    }

    // Thread-safe handling of iOS memory pressure warnings on the emulation thread
    const uint32_t memPressure = gMtl.pendingMemoryPressure.exchange(0u, std::memory_order_acq_rel);
    if (memPressure >= 1u) {
        if (!gMtl.pendingVramBlits.empty() || !gMtl.batches.empty()) {
            EncodeBatchesToCommandBuffer(false);
        }
        ReleasePreFilterAtlas();
        for (auto& r : gMtl.recycledPool) {
            if (r.tex) gMtl.rt.RetireAllocation(r.tex);
            r = RecycledSurfaceTex{};
        }
        for (int i = 0; i < (int)kMaxSurfaces; ++i) {
            auto& s = gMtl.surfaces[i];
            if (!s.active || i == gMtl.lastDispSurfIdx) continue;
            if (gMtl.frameCounter > s.lastUsedFrame + 30u) {
                EvictSurfaceSafe(i, true);
            }
        }
        if (gMtl.presenter) {
            gMtl.presenter->EvictTransientTargets();
        }
#ifdef TEXTURE_DUMPING_ENABLED
        if (memPressure >= 2u && gMtl.texTracker) {
            texture_tracker_flush_hd_state(gMtl.texTracker);
        }
#endif
    }
}

void rhi_metal_set_tex_window(uint8_t tww, uint8_t twh, uint8_t twx, uint8_t twy) {
    gMtl.twMaskX = uint8_t(~(tww * 8u));
    gMtl.twMaskY = uint8_t(~(twh * 8u));
    gMtl.twOrX   = uint8_t((twx & tww) * 8u);
    gMtl.twOrY   = uint8_t((twy & twh) * 8u);
}

void rhi_metal_set_mask_setting(uint32_t mask_set_or, uint32_t mask_eval_and) {
    gMtl.maskSetOR = mask_set_or;
    gMtl.maskEvalAND = mask_eval_and;
}

void rhi_metal_invalidate_clut_cache(void) {
    std::memset(gMtl.clutRowValid, 0, sizeof(gMtl.clutRowValid));
}

void rhi_metal_set_draw_offset(int16_t x, int16_t y) {
    gMtl.drawOffX = x;
    gMtl.drawOffY = y;
}

void rhi_metal_set_draw_area(uint16_t x0, uint16_t y0, uint16_t x1, uint16_t y1) {
    const uint16_t nx0 = std::min<uint16_t>(x0, 1023);
    const uint16_t ny0 = std::min<uint16_t>(y0, 511);
    const uint16_t nx1 = std::min<uint16_t>(x1, 1023);
    const uint16_t ny1 = std::min<uint16_t>(y1, 511);
    if (nx0 != gMtl.clipX0 || ny0 != gMtl.clipY0 || nx1 != gMtl.clipX1 || ny1 != gMtl.clipY1) {
        gMtl.clipX0 = nx0;
        gMtl.clipY0 = ny0;
        gMtl.clipX1 = nx1;
        gMtl.clipY1 = ny1;
        gMtl.lastClipSurfIdx = -1;
    }
}

void rhi_metal_set_vram_framebuffer_coords(uint32_t xstart, uint32_t ystart) {
    const uint32_t nx = xstart & 1023u;
    const uint32_t ny = ystart & 511u;
    if (nx != gMtl.dispVramX || ny != gMtl.dispVramY) {
        gMtl.dispVramX = nx;
        gMtl.dispVramY = ny;
        gMtl.frameMutated = true; // Page flip / scroll presents new display rect
    }
}

void rhi_metal_set_horizontal_display_range(uint16_t x1, uint16_t x2) {
    if (x1 != gMtl.horizStart || x2 != gMtl.horizEnd) {
        gMtl.horizStart = x1;
        gMtl.horizEnd = x2;
        gMtl.frameMutated = true;
    }
}

void rhi_metal_set_vertical_display_range(uint16_t y1, uint16_t y2) {
    if (y1 != gMtl.vertStart || y2 != gMtl.vertEnd) {
        gMtl.vertStart = y1;
        gMtl.vertEnd = y2;
        gMtl.frameMutated = true;
    }
}

void rhi_metal_set_display_mode(bool depth_24bpp, bool is_pal, bool is_480i, int width_mode) {
    if (depth_24bpp != gMtl.disp24bpp || is_pal != gMtl.dispPal ||
        is_480i != gMtl.disp480i || width_mode != gMtl.dispWidthMode) {
        const bool leaving24bpp = gMtl.disp24bpp && !depth_24bpp;
        gMtl.disp24bpp = depth_24bpp;
        gMtl.dispPal = is_pal;
        gMtl.disp480i = is_480i;
        gMtl.dispWidthMode = width_mode;
        gMtl.lastClipSurfIdx = -1; // Re-evaluate oversized surface retirement on mode change!
        if (leaving24bpp) {
            EvictStale24bppSurfaces();
        }
        gMtl.frameMutated = true;
    }
}

void rhi_metal_toggle_display(bool status) {
    // Beetle PSX passes GPU.DisplayOff (true = display blanked/off, false = display on)
    const bool enable = !status;
    if (enable != gMtl.displayEnabled) {
        gMtl.displayEnabled = enable;
        gMtl.frameMutated = true;
    }
}

void rhi_metal_push_triangle(
    float p0x, float p0y, float p0w,
    float p1x, float p1y, float p1w,
    float p2x, float p2y, float p2w,
    uint32_t c0, uint32_t c1, uint32_t c2,
    const float* precise_rgb, const float* fog,
    uint16_t t0x, uint16_t t0y, uint16_t t1x, uint16_t t1y, uint16_t t2x, uint16_t t2y,
    uint16_t min_u, uint16_t min_v, uint16_t max_u, uint16_t max_v,
    uint16_t texpage_x, uint16_t texpage_y, uint16_t clut_x, uint16_t clut_y,
    uint8_t texture_blend_mode, uint8_t depth_shift, bool dither,
    int blend_mode, bool mask_test, bool set_mask)
{
    (void)fog;
    PSXMetalVertex v[3]{};
    v[0].pos = { p0x, p0y, 0.0f, p0w }; v[0].color = UnpackColor(c0, precise_rgb, 0); v[0].uv = { float(t0x), float(t0y) };
    v[1].pos = { p1x, p1y, 0.0f, p1w }; v[1].color = UnpackColor(c1, precise_rgb, 1); v[1].uv = { float(t1x), float(t1y) };
    v[2].pos = { p2x, p2y, 0.0f, p2w }; v[2].color = UnpackColor(c2, precise_rgb, 2); v[2].uv = { float(t2x), float(t2y) };
    AppendPrimitive(v, 3, 0, min_u, min_v, max_u, max_v, texpage_x, texpage_y, clut_x, clut_y,
                    texture_blend_mode, depth_shift, dither, blend_mode, mask_test, set_mask, false);
}

void rhi_metal_push_quad(
    float p0x, float p0y, float p0w,
    float p1x, float p1y, float p1w,
    float p2x, float p2y, float p2w,
    float p3x, float p3y, float p3w,
    uint32_t c0, uint32_t c1, uint32_t c2, uint32_t c3,
    const float* precise_rgb, const float* fog,
    uint16_t t0x, uint16_t t0y, uint16_t t1x, uint16_t t1y,
    uint16_t t2x, uint16_t t2y, uint16_t t3x, uint16_t t3y,
    uint16_t min_u, uint16_t min_v, uint16_t max_u, uint16_t max_v,
    uint16_t texpage_x, uint16_t texpage_y, uint16_t clut_x, uint16_t clut_y,
    uint8_t texture_blend_mode, uint8_t depth_shift, bool dither,
    int blend_mode, bool mask_test, bool set_mask, bool is_sprite, bool may_be_2d)
{
    (void)fog;
    PSXMetalVertex v[6]{};
    PSXMetalVertex q0{}, q1{}, q2{}, q3{};
    q0.pos = { p0x, p0y, 0.0f, p0w }; q0.color = UnpackColor(c0, precise_rgb, 0); q0.uv = { float(t0x), float(t0y) };
    q1.pos = { p1x, p1y, 0.0f, p1w }; q1.color = UnpackColor(c1, precise_rgb, 1); q1.uv = { float(t1x), float(t1y) };
    q2.pos = { p2x, p2y, 0.0f, p2w }; q2.color = UnpackColor(c2, precise_rgb, 2); q2.uv = { float(t2x), float(t2y) };
    q3.pos = { p3x, p3y, 0.0f, p3w }; q3.color = UnpackColor(c3, precise_rgb, 3); q3.uv = { float(t3x), float(t3y) };
    v[0] = q0; v[1] = q1; v[2] = q2;
    v[3] = q1; v[4] = q2; v[5] = q3;
    AppendPrimitive(v, 6, 0, min_u, min_v, max_u, max_v, texpage_x, texpage_y, clut_x, clut_y,
                    texture_blend_mode, depth_shift, dither, blend_mode, mask_test, set_mask, is_sprite || may_be_2d);
}

void rhi_metal_push_line(
    int16_t p0x, int16_t p0y, int16_t p1x, int16_t p1y,
    uint32_t c0, uint32_t c1, bool dither, int blend_mode, bool mask_test, bool set_mask)
{
    PSXMetalVertex v[2]{};
    v[0].pos = { float(p0x) + 0.5f, float(p0y) + 0.5f, 0.0f, 1.0f }; v[0].color = UnpackColor(c0, nullptr, 0);
    v[1].pos = { float(p1x) + 0.5f, float(p1y) + 0.5f, 0.0f, 1.0f }; v[1].color = UnpackColor(c1, nullptr, 1);
    AppendPrimitive(v, 2, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, dither, blend_mode, mask_test, set_mask, false);
}

void rhi_metal_load_image(uint16_t x, uint16_t y, uint16_t w, uint16_t h,
                          uint16_t* vram, bool mask_test, bool set_mask) {
    if (!gMtl.open || gMtl.vramShadow.empty() || !vram || !w || !h) return;
    ScopedRhiCmdTimer rhiScope;

    if (w == kVramW && h == kVramH && (!gMtl.batches.empty() || gMtl.deferredBackbufferSlot)) {
        // Full-VRAM restore (savestate unserialize / reset): flush any deferred batches first.
        EncodeBatchesToCommandBuffer(false);
        gMtl.deferredBackbufferSlot = false;
        gMtl.deferredBackbufferVblanks = 0;
    }
    FlushPendingBatchesIfVramOverlap(x, y, w, h);

    // In 24-bpp FMV mode, scanout reads directly from vram16Tex. Resolve any overlapping dirty
    // 15-bpp surface blocks (snapped to 16x16 block boundaries) BEFORE staging the upload so
    // non-16-word-aligned MDEC strips (24 words) preserve adjacent boundary pixels without
    // rasterizing 24-bpp RGB bytes onto 16x surfaces.
    if (gMtl.disp24bpp && !mask_test) {
        const uint16_t snapX = uint16_t(x & ~15u);
        const uint16_t snapY = uint16_t(y & ~15u);
        const uint16_t snapW = uint16_t(std::min<uint32_t>(kVramW, ((x & 15u) + w + 15u) & ~15u));
        const uint16_t snapH = uint16_t(std::min<uint32_t>(kVramH, ((y & 15u) + h + 15u) & ~15u));
        if (AnySurfaceDirtyInRect(snapX, snapY, snapW, snapH)) {
            ResolveHiResToVram16(snapX, snapY, snapW, snapH, false);
        }
    }

    // Zero-stall async GPU masked upload when GPU owns newer mask bits in the target region!
    const bool dstGpuDirty = mask_test &&
        (AnySurfaceDirtyInRect(x, y, w, h) || BlockMaskOverlapsRect(gMtl.gpuResolvedBlocks, x, y, w, h));
    bool didAsyncMaskedUpload = false;
    if (dstGpuDirty) {
        ResolveHiResToVram16(x, y, w, h, false, MetalSyncReason::MaskedUpload);
        didAsyncMaskedUpload = StageMaskedUploadAsyncToVram16(x, y, w, h, vram, set_mask);
        if (!didAsyncMaskedUpload) {
            ResolveHiResToVram16(x, y, w, h, true, MetalSyncReason::MaskedUpload);
        }
    }

    uint16_t* shadow = gMtl.vramShadow.data();
    if (didAsyncMaskedUpload) {
        // GPU vram16Tex now holds the exact mask-tested merged pixels; mark gpuResolvedBlocks so any
        // subsequent CPU readback fetches them cleanly without stalling here!
        BlockMaskOrRect(gMtl.gpuResolvedBlocks, x, y, w, h);
    } else {
        // Update CPU shadow VRAM and stage exact sub-rect blit into Private vram16Tex (zero stall!)
        for (uint32_t dy = 0; dy < h; ++dy) {
            const uint32_t ry = (y + dy) & 511u;
            uint16_t* dstRow = shadow + ry * kVramW;
            const uint16_t* srcRow = vram + ry * kVramW;
            if (!mask_test && !set_mask && (x + w <= kVramW)) {
                std::memcpy(dstRow + x, srcRow + x, size_t(w) * sizeof(uint16_t));
            } else {
                for (uint32_t dx = 0; dx < w; ++dx) {
                    const uint32_t rx = (x + dx) & 1023u;
                    if (mask_test && (dstRow[rx] & 0x8000u)) continue;
                    uint16_t px = srcRow[rx];
                    if (set_mask) px |= 0x8000u;
                    dstRow[rx] = px;
                }
            }
        }
        StageVramRectUpload(x, y, w, h);
    }
    gMtl.frameVramUploads++;
    gMtl.frameMutated = true;
    ++gMtl.vramWriteGen;
    InvalidateClutRect(x, y, w, h);
    BumpVramVersions(x, y, w, h);

    // Update FBAtlas provenance: non-masked upload makes CPU+GPU 1x VRAM authoritative on strictly contained blocks!
    if (!mask_test) {
        VramRect subs[4];
        const int nSub = SplitVramRect(x, y, w, h, subs);
        for (int r = 0; r < nSub; ++r) {
            const BlockMask contained = MakeContainedBlockMask(subs[r].x, subs[r].y, subs[r].w, subs[r].h);
            BlockMaskClear(gMtl.gpuResolvedBlocks, contained);
            for (int i = 0; i < (int)kMaxSurfaces; ++i) {
                if (gMtl.surfaces[i].active) {
                    BlockMaskClear(gMtl.surfaces[i].dirtyBlocks, contained);
                    ClearSurfaceExactDirtySubRect(gMtl.surfaces[i], subs[r].x, subs[r].y, subs[r].w, subs[r].h);
                    PruneEmptyDirtyBlocksInSubRect(gMtl.surfaces[i], subs[r].x, subs[r].y, subs[r].w, subs[r].h);
                }
            }
        }
    }

    if (gMtl.disp24bpp) {
        // 24-bpp MDEC uploads target vram16Tex directly: mark overlapped 15-bpp surfaces stale
        // and clear their overlapped dirtyBlocks instead of blitting 24-bpp RGB streams into 16x surfaces.
        const BlockMask touched = MakeBlockMask(x, y, w, h);
        VramRect subs[4];
        const int nSub = SplitVramRect(x, y, w, h, subs);
        for (int i = 0; i < (int)kMaxSurfaces; ++i) {
            auto& s = gMtl.surfaces[i];
            if (!s.active) continue;
            BlockMaskClear(s.dirtyBlocks, touched);
            for (int r = 0; r < nSub; ++r) {
                ClearSurfaceExactDirtySubRect(s, subs[r].x, subs[r].y, subs[r].w, subs[r].h);
                if (subs[r].x < (s.vramX + s.vramW) && (subs[r].x + subs[r].w) > s.vramX &&
                    subs[r].y < (s.vramY + s.vramH) && (subs[r].y + subs[r].h) > s.vramY) {
                    s.staleFrom24bpp = true;
                }
            }
        }
    } else {
        // Keep overlapping active high-res draw surfaces coherent with direct CPU->VRAM framebuffer writes
        BlitVram16RectToOverlappingSurfaces(x, y, w, h, mask_test, set_mask);
    }

    // Full-VRAM restore (e.g. savestate load via GPU_RestoreStateP3): drop stale scanout
    // cache and guarantee the very next frame presents the restored image even on static scenes.
    if (x == 0 && y == 0 && w == kVramW && h == kVramH && !mask_test && !set_mask) {
        InvalidatePreFilterCache();
        gMtl.scanoutValid = false;
        gMtl.lastClipSurfIdx = -1;
        gMtl.lastDispSurfIdx = -1;
        gMtl.scanoutSurfIdx = -1;
        gMtl.lastVisValid = false;
    }

#ifdef TEXTURE_DUMPING_ENABLED
    if (!didAsyncMaskedUpload && ShouldRunTextureTracker()) {
        EnsureTextureTrackerSyncedIfActive();
        TTRect r = make_rect(x, y, w, h);
        texture_tracker_upload(gMtl.texTracker, r, shadow);
    }
#endif
}

bool rhi_metal_read_vram(uint16_t x, uint16_t y, uint16_t w, uint16_t h, uint16_t* vram) {
    if (!gMtl.open || gMtl.vramShadow.empty() || !vram || !w || !h) return false;
    gMtl.totalReadbacks++;
    ResolveHiResToVram16(x, y, w, h, true, MetalSyncReason::CpuReadback);
    const uint16_t* shadow = gMtl.vramShadow.data();
    for (uint32_t dy = 0; dy < h; ++dy) {
        const uint32_t ry = (y + dy) & 511u;
        const uint16_t* src = shadow + ry * kVramW;
        uint16_t* dst = vram + ry * kVramW;
        if (x + w <= kVramW) {
            std::memcpy(dst + x, src + x, size_t(w) * sizeof(uint16_t));
        } else {
            for (uint32_t dx = 0; dx < w; ++dx) {
                uint32_t rx = (x + dx) & 1023u;
                dst[rx] = src[rx];
            }
        }
    }
#ifdef TEXTURE_DUMPING_ENABLED
    if (ShouldRunTextureTracker()) {
        EnsureTextureTrackerSyncedIfActive();
        TTRect r = make_rect(x, y, w, h);
        texture_tracker_notifyReadback(gMtl.texTracker, r, vram);
    }
#endif
    return true;
}

bool rhi_metal_fbread(uint16_t x, uint16_t y, uint16_t w, uint16_t h, uint16_t* vram) {
    return rhi_metal_read_vram(x, y, w, h, vram);
}

void rhi_metal_fill_rect(uint32_t color, uint16_t x, uint16_t y, uint16_t w, uint16_t h) {
    if (!gMtl.open || !w || !h) return;

    VramRect subs[4];
    const int nSub = SplitVramRect(x, y, w, h, subs);

    // Flush pending batches ONLY when required for exact GPU ordering:
    //   1) WAR hazard on vram16Tex (pending batch reads from this fill rect),
    //   2) 24-bpp mode (surfaces are marked staleFrom24bpp instead of receiving 16x fill quads), or
    //   3) Full-surface clear (coversAll) on a surface referenced by pending batches so the clear
    //      can still take the zero-triangle MTLLoadActionClear path.
    // Partial 15-bpp fills with no VRAM read overlap append a solid quad onto the active surface
    // in exact FIFO order without splitting an 8192x4096 render pass (+128 MiB DRAM store+reload).
    bool flushBatches = BatchReadBlocksOverlap(x, y, w, h);
    if (!flushBatches && !gMtl.batches.empty()) {
        for (int i = 0; i < (int)kMaxSurfaces && !flushBatches; ++i) {
            const auto& s = gMtl.surfaces[i];
            if (!s.active || !s.colorTex || !SurfaceReferencedByPendingBatches(i)) continue;
            for (int r = 0; r < nSub; ++r) {
                const uint32_t ix0 = std::max(subs[r].x, s.vramX);
                const uint32_t iy0 = std::max(subs[r].y, s.vramY);
                const uint32_t ix1 = std::min(subs[r].x + subs[r].w, s.vramX + s.vramW);
                const uint32_t iy1 = std::min(subs[r].y + subs[r].h, s.vramY + s.vramH);
                if (ix1 <= ix0 || iy1 <= iy0) continue;
                const bool coversAll = (ix0 == s.vramX && iy0 == s.vramY &&
                                        ix1 == (s.vramX + s.vramW) && iy1 == (s.vramY + s.vramH));
                if (coversAll || gMtl.disp24bpp) {
                    flushBatches = true;
                    break;
                }
            }
        }
    }
    if (flushBatches && gMtl.initialized) {
        EncodeBatchesToCommandBuffer(false);
    }

    // In 24-bpp mode, preserve unaligned partial 16x16 block neighbors before staging GP0(02h)
    // so overlapped 15-bpp surfaces can safely stay stale without emitting 16x quads.
    const bool partial24bppBlock = gMtl.disp24bpp && (((x | y | w | h) & 15u) != 0u);
    if (partial24bppBlock) {
        const uint16_t snapX = uint16_t(x & ~15u);
        const uint16_t snapY = uint16_t(y & ~15u);
        const uint16_t snapW = uint16_t(std::min<uint32_t>(kVramW, ((x & 15u) + w + 15u) & ~15u));
        const uint16_t snapH = uint16_t(std::min<uint32_t>(kVramH, ((y & 15u) + h + 15u) & ~15u));
        if (AnySurfaceDirtyInRect(snapX, snapY, snapW, snapH)) {
            ResolveHiResToVram16(snapX, snapY, snapW, snapH, false);
        }
    }

    const uint16_t r5 = (color >> 3) & 0x1Fu;
    const uint16_t g5 = (color >> 11) & 0x1Fu;
    const uint16_t b5 = (color >> 19) & 0x1Fu;
    const uint16_t fill16 = uint16_t(r5 | (g5 << 5) | (b5 << 10));

    // Update CPU shadow VRAM and stage upload to Private vram16Tex
    if (!gMtl.vramShadow.empty()) {
        uint16_t* shadow = gMtl.vramShadow.data();
        for (uint32_t dy = 0; dy < h; ++dy) {
            const uint32_t ry = (y + dy) & 511u;
            uint16_t* row = shadow + ry * kVramW;
            if (fill16 == 0 && (x + w <= kVramW)) {
                std::memset(row + x, 0, size_t(w) * sizeof(uint16_t));
            } else {
                for (uint32_t dx = 0; dx < w; ++dx) {
                    row[(x + dx) & 1023u] = fill16;
                }
            }
        }
        StageVramRectUpload(x, y, w, h);
        InvalidateClutRect(x, y, w, h);
        BumpVramVersions(x, y, w, h);
    }

    // 1x VRAM now holds exact GP0(02h) color on strictly contained 16x16 blocks!
    for (int r = 0; r < nSub; ++r) {
        const BlockMask contained = MakeContainedBlockMask(subs[r].x, subs[r].y, subs[r].w, subs[r].h);
        BlockMaskClear(gMtl.gpuResolvedBlocks, contained);
        for (int i = 0; i < (int)kMaxSurfaces; ++i) {
            if (gMtl.surfaces[i].active) {
                BlockMaskClear(gMtl.surfaces[i].dirtyBlocks, contained);
                ClearSurfaceExactDirtySubRect(gMtl.surfaces[i], subs[r].x, subs[r].y, subs[r].w, subs[r].h);
                PruneEmptyDirtyBlocksInSubRect(gMtl.surfaces[i], subs[r].x, subs[r].y, subs[r].w, subs[r].h);
            }
        }
    }

#ifdef TEXTURE_DUMPING_ENABLED
    if (ShouldRunTextureTracker()) {
        EnsureTextureTrackerSyncedIfActive();
        texture_tracker_clearRegion(gMtl.texTracker, make_rect(x, y, w, h), fill16);
    }
#endif

    // Apply GP0(02h) ONLY to already-active overlapping high-res surfaces (never allocate giant 1024x512!)
    const uint16_t savedX0 = gMtl.clipX0, savedY0 = gMtl.clipY0, savedX1 = gMtl.clipX1, savedY1 = gMtl.clipY1;
    const int16_t savedOX = gMtl.drawOffX, savedOY = gMtl.drawOffY;
    gMtl.frameMutated = true;
    ++gMtl.vramWriteGen;

    for (int i = 0; i < (int)kMaxSurfaces; ++i) {
        MetalVramSurface& s = gMtl.surfaces[i];
        if (!s.active || !s.colorTex) continue;
        for (int r = 0; r < nSub; ++r) {
            const uint32_t ix0 = std::max(subs[r].x, s.vramX);
            const uint32_t iy0 = std::max(subs[r].y, s.vramY);
            const uint32_t ix1 = std::min(subs[r].x + subs[r].w, s.vramX + s.vramW);
            const uint32_t iy1 = std::min(subs[r].y + subs[r].h, s.vramY + s.vramH);
            if (ix1 <= ix0 || iy1 <= iy0) continue;

            const bool coversAll = (ix0 == s.vramX && iy0 == s.vramY &&
                                    ix1 == (s.vramX + s.vramW) && iy1 == (s.vramY + s.vramH));
            const bool coversAllDrawnBlack =
                (fill16 == 0u) && s.baseClearIsBlack &&
                (!s.everDrawnValid ||
                 (ix0 <= s.everMinX && iy0 <= s.everMinY &&
                  ix1 >= s.everMaxX && iy1 >= s.everMaxY));
            if ((coversAll || coversAllDrawnBlack) && !SurfaceReferencedByPendingBatches(i)) {
                // Lot 30: Exact RGB555 hardware MTLLoadActionClear (0 DRAM load, 0 triangles, 0 pass split!)
                s.pendingClear = true;
                if (s.format == MTLPixelFormatA1BGR5Unorm) {
                    s.clearColor = MTLClearColorMake(double(r5) / 31.0, double(g5) / 31.0, double(b5) / 31.0, 0.0);
                } else {
                    s.clearColor = MTLClearColorMake(double(r5 * 8u) / 255.0, double(g5 * 8u) / 255.0, double(b5 * 8u) / 255.0, 0.0);
                }
                s.everDrawnValid = false;
                s.baseClearIsBlack = (fill16 == 0u);
                s.pendingDepthClear = true;
                s.hasValidDepthForPresent = false;
                s.maskKnownZero = true; // GP0(02h) clears bit 15 to 0
                s.drawOrderCounter = 0;
                s.lastWriteGen = ++gMtl.vramWriteGen;
                if (i == gMtl.lastDispSurfIdx) {
                    s.lastDrawGen = s.lastWriteGen;
                }
                ClearSurfaceAllDirty(s);
                continue;
            }

            if (gMtl.disp24bpp) {
                // In 24-bpp mode, vram16Tex is authoritative: never wake/dirty 15-bpp surfaces with 16x quads.
                s.staleFrom24bpp = true;
                continue;
            }

            // Partial fill inside this existing surface: target surface `i` explicitly so
            // AcquireSurfaceForRect can never evict `i` mid-loop or redirect to a different slot,
            // and skip re-dirtying blocks already written identically into vram16Tex.
            gMtl.clipX0 = (uint16_t)ix0;
            gMtl.clipY0 = (uint16_t)iy0;
            gMtl.clipX1 = (uint16_t)(ix1 - 1u);
            gMtl.clipY1 = (uint16_t)(iy1 - 1u);
            gMtl.drawOffX = 0;
            gMtl.drawOffY = 0;
            const uint32_t qColor = uint32_t(r5 << 3) | (uint32_t(g5 << 3) << 8) | (uint32_t(b5 << 3) << 16);
            const simd_float4 c4 = UnpackColor(qColor, nullptr, 0);
            PSXMetalVertex v[6]{};
            PSXMetalVertex q0{}, q1{}, q2{}, q3{};
            q0.pos = { float(ix0), float(iy0), 0.0f, 1.0f }; q0.color = c4;
            q1.pos = { float(ix1), float(iy0), 0.0f, 1.0f }; q1.color = c4;
            q2.pos = { float(ix0), float(iy1), 0.0f, 1.0f }; q2.color = c4;
            q3.pos = { float(ix1), float(iy1), 0.0f, 1.0f }; q3.color = c4;
            v[0] = q0; v[1] = q1; v[2] = q2;
            v[3] = q1; v[4] = q2; v[5] = q3;
            AppendPrimitive(v, 6, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                            0, 0, false, -1, false, false, true, false,
                            i /* forcedSurfIdx */, true /* skipDirtyMark */, true /* coherenceOnly */);
        }
    }

    gMtl.clipX0 = savedX0; gMtl.clipY0 = savedY0; gMtl.clipX1 = savedX1; gMtl.clipY1 = savedY1;
    gMtl.drawOffX = savedOX; gMtl.drawOffY = savedOY;
    gMtl.lastClipSurfIdx = -1;
}

void rhi_metal_copy_rect(uint16_t src_x, uint16_t src_y, uint16_t dst_x, uint16_t dst_y,
                         uint16_t w, uint16_t h, bool mask_test, bool set_mask) {
    if (!gMtl.open || !w || !h) return;
    // Lot 16: Exact self-copy no-op exit before any invalidation!
    if (src_x == dst_x && src_y == dst_y && !set_mask) return;
    ScopedRhiCmdTimer rhiScope;

    gMtl.frameVramCopies++;
    gMtl.frameMutated = true;
    ++gMtl.vramWriteGen;

    FlushPendingBatchesIfVramOverlap(dst_x, dst_y, w, h);

    const bool srcHasHiResDirty = AnySurfaceDirtyInRect(src_x, src_y, w, h);
    const bool srcGpuResolved   = BlockMaskOverlapsRect(gMtl.gpuResolvedBlocks, src_x, src_y, w, h);
    const bool dstHasHiResDirty = AnySurfaceDirtyInRect(dst_x, dst_y, w, h);
    const bool dstGpuResolved   = BlockMaskOverlapsRect(gMtl.gpuResolvedBlocks, dst_x, dst_y, w, h);

    // Fast hardware GPU high-res -> high-res copy on activeFrameCmd when non-overlapping & unmasked
    bool didHiResBlit = false;
    int dIdxUsed = -1;
    if (!mask_test && !set_mask && (src_x + w <= kVramW) && (src_y + h <= kVramH) &&
        (dst_x + w <= kVramW) && (dst_y + h <= kVramH)) {
        int sIdx = FindSurfaceContainingRect(src_x, src_y, w, h);
        int dIdx = FindSurfaceContainingRect(dst_x, dst_y, w, h);
        const bool rectDisjoint = (src_x + w <= dst_x) || (dst_x + w <= src_x) ||
                                  (src_y + h <= dst_y) || (dst_y + h <= src_y);
        if (sIdx >= 0 && dIdx >= 0 && (sIdx != dIdx || rectDisjoint)) {
            MetalVramSurface& ss = gMtl.surfaces[sIdx];
            MetalVramSurface& ds = gMtl.surfaces[dIdx];
            const float sx = float(ss.texW) / float(ss.vramW);
            const float sy = float(ss.texH) / float(ss.vramH);
            const float dxScale = float(ds.texW) / float(ds.vramW);
            const float dyScale = float(ds.texH) / float(ds.vramH);
            if (std::fabs(sx - dxScale) < 0.01f && std::fabs(sy - dyScale) < 0.01f && ss.format == ds.format) {
                const uint32_t ox = uint32_t((src_x - ss.vramX) * sx);
                const uint32_t oy = uint32_t((src_y - ss.vramY) * sy);
                const uint32_t tx = uint32_t((dst_x - ds.vramX) * sx);
                const uint32_t ty = uint32_t((dst_y - ds.vramY) * sy);
                const uint32_t cw = std::min(uint32_t(w * sx), std::min(ss.texW - ox, ds.texW - tx));
                const uint32_t ch = std::min(uint32_t(h * sy), std::min(ss.texH - oy, ds.texH - ty));
                if (cw > 0 && ch > 0) {
                    EncodeBatchesToCommandBuffer(false);
                    EnsureFrameSlotAcquired();
                    {
                        BeetleMetal::ScopedGpuPass gp(&gMtl.rt, BeetleMetal::GpuPassStage::Vram);
                        if (ss.pendingClear) {
                            gMtl.rt.EncodeClearTexture(ss.colorTex, ss.clearColor, false);
                            ss.pendingClear = false;
                        }
                        if (ds.pendingClear) {
                            gMtl.rt.EncodeClearTexture(ds.colorTex, ds.clearColor, false);
                            ds.pendingClear = false;
                        }
                        BeetleMetal::TexToTexCopyItem ci{};
                        ci.srcX = ox; ci.srcY = oy;
                        ci.dstX = tx; ci.dstY = ty;
                        ci.w = cw; ci.h = ch;
                        gMtl.rt.EncodeCopyTextureToTexture(ss.colorTex, ds.colorTex, &ci, 1u);
                    }
                    didHiResBlit = true;
                    dIdxUsed = dIdx;
                }
            } else if (sIdx != dIdx) {
                // Cross-format (e.g. A1BGR5Unorm <-> RGBA8Unorm) GPU blit without CPU stall!
                EncodeBatchesToCommandBuffer(false);
                EnsureFrameSlotAcquired();
                {
                    BeetleMetal::ScopedGpuPass gp(&gMtl.rt, BeetleMetal::GpuPassStage::Vram);
                    if (ss.pendingClear) {
                        gMtl.rt.EncodeClearTexture(ss.colorTex, ss.clearColor, false);
                        ss.pendingClear = false;
                    }
                    const float srcUv[4] = {
                        float(src_x - ss.vramX) / float(ss.vramW),
                        float(src_y - ss.vramY) / float(ss.vramH),
                        float(w) / float(ss.vramW),
                        float(h) / float(ss.vramH),
                    };
                    const float dstVp[4] = {
                        float(dst_x - ds.vramX) / float(ds.vramW),
                        float(dst_y - ds.vramY) / float(ds.vramH),
                        float(w) / float(ds.vramW),
                        float(h) / float(ds.vramH),
                    };
                    EncodeCrossFormatBlit(ss.colorTex, srcUv, ds.colorTex, dstVp, ds.pendingClear);
                }
                ds.pendingClear = false;
                didHiResBlit = true;
                dIdxUsed = dIdx;
            }

            if (didHiResBlit) {
                ds.maskKnownZero = ds.maskKnownZero && ss.maskKnownZero;
                ds.lastUsedFrame = gMtl.frameCounter;
                ds.lastWriteGen = ++gMtl.vramWriteGen;
                ds.lastDrawGen = ds.lastWriteGen;
                MarkSurfaceEverDrawnRect(ds, dst_x, dst_y, w, h);
                MarkSurfaceDirtyRect(ds, dst_x, dst_y, w, h);
                // Clear dirty bits on any OTHER surface strictly overwritten by dst
                const BlockMask dstContained = MakeContainedBlockMask(dst_x, dst_y, w, h);
                for (int i = 0; i < (int)kMaxSurfaces; ++i) {
                    if (i != dIdx && gMtl.surfaces[i].active) {
                        BlockMaskClear(gMtl.surfaces[i].dirtyBlocks, dstContained);
                        ClearSurfaceExactDirtySubRect(gMtl.surfaces[i], dst_x, dst_y, w, h);
                        PruneEmptyDirtyBlocksInSubRect(gMtl.surfaces[i], dst_x, dst_y, w, h);
                    }
                }
                InvalidateClutRect(dst_x, dst_y, w, h);
                BumpVramVersions(dst_x, dst_y, w, h);
            }
        }
    }

    // Asynchronous 1x GPU VRAM-to-VRAM copy path when GPU owns newer pixels (BOTH disjoint AND overlapping!):
    // Uses vramCopyScratchTex on overlap so ZERO [cmd commit] / [cmd waitUntilCompleted] stalls occur!
    bool didAsyncGpuVramCopy = false;
    const bool needsGpuSource = srcHasHiResDirty || srcGpuResolved ||
                                (mask_test && (dstHasHiResDirty || dstGpuResolved));
    const bool rectsDisjoint = VramRectsDisjoint(src_x, src_y, w, h, dst_x, dst_y, w, h);
    if (!didHiResBlit && needsGpuSource && gMtl.vram16Tex &&
        (rectsDisjoint || (gMtl.vramCopyScratchTex && gMtl.vramCopyPso))) {
        if (srcHasHiResDirty) {
            ResolveHiResToVram16(src_x, src_y, w, h, false, MetalSyncReason::OverlapCopy);
        }
        if (mask_test && dstHasHiResDirty) {
            ResolveHiResToVram16(dst_x, dst_y, w, h, false, MetalSyncReason::OverlapCopy);
        }
        FlushPendingVramBlitsToCmd();

        const bool nonWrap = (src_x + w <= kVramW) && (src_y + h <= kVramH) &&
                             (dst_x + w <= kVramW) && (dst_y + h <= kVramH);
        if (rectsDisjoint && !mask_test && !set_mask && nonWrap) {
            EnsureFrameSlotAcquired();
            BeetleMetal::TexToTexCopyItem ci{};
            ci.srcX = src_x; ci.srcY = src_y;
            ci.dstX = dst_x; ci.dstY = dst_y;
            ci.w = w; ci.h = h;
            {
                BeetleMetal::ScopedGpuPass gp(&gMtl.rt, BeetleMetal::GpuPassStage::Vram);
                gMtl.rt.EncodeCopyTextureToTexture(gMtl.vram16Tex, gMtl.vram16Tex, &ci, 1u);
            }
            didAsyncGpuVramCopy = true;
        } else if (gMtl.vramCopyPso) {
            EnsureFrameSlotAcquired();
            PSXVramOpParams cp{};
            cp.src_rect = { src_x, src_y, w, h };
            cp.dst_rect = { dst_x, dst_y, w, h };
            cp.flags = { (mask_test ? (1u << 6) : 0u) | (set_mask ? (1u << 7) : 0u), 0u, 0u, 0u };
            {
                BeetleMetal::ScopedGpuPass gp(&gMtl.rt, BeetleMetal::GpuPassStage::Vram);
                if (!rectsDisjoint) {
                    VramRect srcSubs[4];
                    const int nSrc = SplitVramRect(src_x, src_y, w, h, srcSubs);
                    BeetleMetal::TexToTexCopyItem copies[4] = {};
                    for (int r = 0; r < nSrc; ++r) {
                        copies[r].srcX = srcSubs[r].x; copies[r].srcY = srcSubs[r].y;
                        copies[r].dstX = srcSubs[r].x; copies[r].dstY = srcSubs[r].y;
                        copies[r].w = srcSubs[r].w;    copies[r].h = srcSubs[r].h;
                    }
                    // Metal 4 fuses Tex->ScratchTex copy + intra-encoder barrier + vramCopy compute into ONE encoder!
                    gMtl.rt.EncodeFusedTexCopyAndCompute(
                        gMtl.vram16Tex, gMtl.vramCopyScratchTex, copies, size_t(nSrc),
                        gMtl.vramCopyPso, gMtl.vramCopyScratchTex, gMtl.vram16Tex,
                        &cp, sizeof(cp), w, h);
                } else {
                    gMtl.rt.EncodeComputeDispatch(
                        gMtl.vramCopyPso, gMtl.vram16Tex, gMtl.vram16Tex, nil,
                        &cp, sizeof(cp), nil, w, h);
                }
            }
            didAsyncGpuVramCopy = true;
        }

        if (didAsyncGpuVramCopy) {
            BlockMaskOrRect(gMtl.gpuResolvedBlocks, dst_x, dst_y, w, h);
            InvalidateClutRect(dst_x, dst_y, w, h);
            BumpVramVersions(dst_x, dst_y, w, h);
            if (!mask_test) {
                VramRect subs[4];
                const int nSub = SplitVramRect(dst_x, dst_y, w, h, subs);
                for (int r = 0; r < nSub; ++r) {
                    const BlockMask contained = MakeContainedBlockMask(subs[r].x, subs[r].y, subs[r].w, subs[r].h);
                    for (int i = 0; i < (int)kMaxSurfaces; ++i) {
                        if (i != dIdxUsed && gMtl.surfaces[i].active) {
                            BlockMaskClear(gMtl.surfaces[i].dirtyBlocks, contained);
                            ClearSurfaceExactDirtySubRect(gMtl.surfaces[i], subs[r].x, subs[r].y, subs[r].w, subs[r].h);
                            PruneEmptyDirtyBlocksInSubRect(gMtl.surfaces[i], subs[r].x, subs[r].y, subs[r].w, subs[r].h);
                        }
                    }
                }
            }
        }
    }

    // Fallback CPU shadow copy path (purely CPU-resident = zero stall; fallback only if scratch unavailable)
    if (!didHiResBlit && !didAsyncGpuVramCopy) {
        if (srcHasHiResDirty || srcGpuResolved) {
            ResolveHiResToVram16(src_x, src_y, w, h, true, MetalSyncReason::OverlapCopy);
        }
        if (mask_test && (dstHasHiResDirty || dstGpuResolved)) {
            ResolveHiResToVram16(dst_x, dst_y, w, h, true, MetalSyncReason::OverlapCopy);
        }
    }

    if (!gMtl.vramShadow.empty() && !didAsyncGpuVramCopy && (!didHiResBlit || (!srcHasHiResDirty && !srcGpuResolved))) {
        uint16_t* shadow = gMtl.vramShadow.data();
        gMtl.copyScratch.resize(size_t(w) * size_t(h));
        uint16_t* tmp = gMtl.copyScratch.data();
        for (uint32_t dy = 0; dy < h; ++dy) {
            const uint32_t sy = (src_y + dy) & 511u;
            for (uint32_t dx = 0; dx < w; ++dx) {
                tmp[dy * w + dx] = shadow[sy * kVramW + ((src_x + dx) & 1023u)];
            }
        }
        for (uint32_t dy = 0; dy < h; ++dy) {
            const uint32_t ry = (dst_y + dy) & 511u;
            for (uint32_t dx = 0; dx < w; ++dx) {
                const uint32_t rx = (dst_x + dx) & 1023u;
                if (mask_test && (shadow[ry * kVramW + rx] & 0x8000u)) continue;
                uint16_t px = tmp[dy * w + dx];
                if (set_mask) px |= 0x8000u;
                shadow[ry * kVramW + rx] = px;
            }
        }
        StageVramRectUpload(dst_x, dst_y, w, h);
        InvalidateClutRect(dst_x, dst_y, w, h);
        BumpVramVersions(dst_x, dst_y, w, h);

        if (!didHiResBlit && !mask_test) {
            VramRect subs[4];
            const int nSub = SplitVramRect(dst_x, dst_y, w, h, subs);
            for (int r = 0; r < nSub; ++r) {
                const BlockMask contained = MakeContainedBlockMask(subs[r].x, subs[r].y, subs[r].w, subs[r].h);
                BlockMaskClear(gMtl.gpuResolvedBlocks, contained);
                for (int i = 0; i < (int)kMaxSurfaces; ++i) {
                    if (i != dIdxUsed && gMtl.surfaces[i].active) {
                        BlockMaskClear(gMtl.surfaces[i].dirtyBlocks, contained);
                        ClearSurfaceExactDirtySubRect(gMtl.surfaces[i], subs[r].x, subs[r].y, subs[r].w, subs[r].h);
                        PruneEmptyDirtyBlocksInSubRect(gMtl.surfaces[i], subs[r].x, subs[r].y, subs[r].w, subs[r].h);
                    }
                }
            }
        }
    }

    if (!didHiResBlit) {
        BlitVram16RectToOverlappingSurfaces(dst_x, dst_y, w, h, mask_test, set_mask);
    }

#ifdef TEXTURE_DUMPING_ENABLED
    if (ShouldRunTextureTracker()) {
        EnsureTextureTrackerSyncedIfActive();
        texture_tracker_blit(gMtl.texTracker, make_rect(dst_x, dst_y, w, h), make_rect(src_x, src_y, w, h));
    }
#endif
}

void rhi_metal_finalize_frame(const void* fb, unsigned width, unsigned height, unsigned pitch) {
    (void)fb; (void)height; (void)pitch;
    if (!gMtl.open || !gMtl.initialized) return;
    const uint64_t finT0 = NowUptimeNs();
    bool scanoutRan = false;

    // Determine active PS1 display canvas & GP1(06h/07h) active VRAM window
    const DisplayActiveWindow win = ComputeDisplayActiveWindow(width);
    const uint32_t dispW = win.dispW;
    const uint32_t dispH = win.dispH;
    const bool hasActiveWindowInset = (win.offX != 0u || win.offY != 0u || win.fbW != dispW || win.fbH != dispH);

    if (!gMtl.disp24bpp) {
        EvictStale24bppSurfaces();
    }
    int dispSurfIdx = gMtl.disp24bpp ? -1 : FindSurfaceContainingRect(gMtl.dispVramX, gMtl.dispVramY, win.fbW, win.fbH);
    bool dispFullyInsideSurf = (dispSurfIdx >= 0);
    if (!gMtl.disp24bpp && dispSurfIdx >= 0) {
        // Defensive guard: never let an empty/unwritten containing surface mask a newer
        // overlapping surface (>= 75% of display area) with live drawn pixels inside display rect.
        const auto& ds = gMtl.surfaces[dispSurfIdx];
        if (!SurfaceExactDirtyOverlapsRect(ds, gMtl.dispVramX, gMtl.dispVramY, win.fbW, win.fbH)) {
            const uint64_t dispArea = uint64_t(win.fbW) * uint64_t(win.fbH);
            int betterIdx = -1;
            uint64_t bestDrawGen = ds.lastDrawGen;
            for (int i = 0; i < (int)kMaxSurfaces; ++i) {
                if (i == dispSurfIdx) continue;
                const auto& os = gMtl.surfaces[i];
                if (!os.active || !os.colorTex || os.lastDrawGen <= bestDrawGen) continue;
                const uint32_t ix0 = std::max(gMtl.dispVramX, os.vramX);
                const uint32_t iy0 = std::max(gMtl.dispVramY, os.vramY);
                const uint32_t ix1 = std::min(gMtl.dispVramX + win.fbW, os.vramX + os.vramW);
                const uint32_t iy1 = std::min(gMtl.dispVramY + win.fbH, os.vramY + os.vramH);
                if (ix1 <= ix0 || iy1 <= iy0) continue;
                const uint64_t overlapArea = uint64_t(ix1 - ix0) * uint64_t(iy1 - iy0);
                if (overlapArea * 4ull >= dispArea * 3ull &&
                    SurfaceExactDirtyOverlapsRect(os, gMtl.dispVramX, gMtl.dispVramY, win.fbW, win.fbH)) {
                    betterIdx = i;
                    bestDrawGen = os.lastDrawGen;
                }
            }
            if (betterIdx >= 0) {
                dispSurfIdx = betterIdx;
                const auto& bs = gMtl.surfaces[dispSurfIdx];
                dispFullyInsideSurf =
                    (bs.vramX <= gMtl.dispVramX && bs.vramY <= gMtl.dispVramY &&
                     (bs.vramX + bs.vramW) >= (gMtl.dispVramX + win.fbW) &&
                     (bs.vramY + bs.vramH) >= (gMtl.dispVramY + win.fbH));
            }
        }
    }
    if (!gMtl.disp24bpp && dispSurfIdx < 0) {
        dispSurfIdx = FindSurfaceOverlappingRect(gMtl.dispVramX, gMtl.dispVramY, win.fbW, win.fbH);
    }
    gMtl.lastDispSurfIdx = dispSurfIdx;
    if (dispSurfIdx >= 0) {
        gMtl.surfaces[dispSurfIdx].lastUsedFrame = gMtl.frameCounter;
    }

    const bool hasHiRes = (!gMtl.disp24bpp && dispSurfIdx >= 0 && gMtl.surfaces[dispSurfIdx].colorTex != nil);
    uint32_t intW = dispW, intH = dispH;
    uint32_t activeIx0 = gMtl.dispVramX, activeIy0 = gMtl.dispVramY;
    uint32_t activeIx1 = gMtl.dispVramX + win.fbW, activeIy1 = gMtl.dispVramY + win.fbH;
    bool palBlackBordersDirect = false;
    if (hasHiRes) {
        const auto& s = gMtl.surfaces[dispSurfIdx];
        intW = std::max(1u, uint32_t(std::round(double(dispW) * double(s.texW) / double(s.vramW))));
        intH = std::max(1u, uint32_t(std::round(double(dispH) * double(s.texH) / double(s.vramH))));
        if (!dispFullyInsideSurf && (gMtl.dispVramX + win.fbW <= kVramW) && (gMtl.dispVramY + win.fbH <= kVramH)) {
            activeIx0 = std::max(gMtl.dispVramX, s.vramX);
            activeIy0 = std::max(gMtl.dispVramY, s.vramY);
            activeIx1 = std::min(gMtl.dispVramX + win.fbW, s.vramX + s.vramW);
            activeIy1 = std::min(gMtl.dispVramY + win.fbH, s.vramY + s.vramH);
            if (activeIx1 > activeIx0 && activeIy1 > activeIy0) {
                palBlackBordersDirect = IsVramRectAllBlackOutsideSurface(
                    gMtl.dispVramX, gMtl.dispVramY, win.fbW, win.fbH,
                    dispSurfIdx, activeIx0, activeIy0, activeIx1, activeIy1);
            }
        }
    }

    const bool bobDeint = (gMtl.disp480i && gMtl.cfg.deinterlace_mode == 1);
    const float contentAspect = (gMtl.cfg.widescreen_hack != 0) ? (16.0f / 9.0f) : (4.0f / 3.0f);
    // MetalFX Spatial only upscales when the physical display viewport strictly exceeds the
    // internal hi-res surface (matching MetalPresenter::Present). When rendering at 16x
    // (e.g. 4096x3584 > 1760x1320 viewport), MetalFX is inactive so we can take the direct
    // hi-res -> TBDR pre-resolve path instead of allocating scanoutTex and running scanout compute.
    bool willUseMetalFx = false;
    if (gMtl.cfg.metalfx_spatial != 0) {
        uint32_t vpW = 0u, vpH = 0u;
        if (gMtl.presenter && gMtl.presenter->GetTargetViewportSize(contentAspect, vpW, vpH)) {
            willUseMetalFx = (vpW >= intW && vpH >= intH && (vpW > intW || vpH > intH));
        } else {
            willUseMetalFx = true;
        }
    }
    // MetalPresenter Step 0 resolves true hi-res surfaces directly into viewport-sized LCC
    // targets with 4-tap supersampling + PAL letterbox + adaptive smoothing, so SMAA/CAS/FXAA/
    // Anime4K/CRT/Bloom/Slang/Frame Interpolation no longer require allocating scanoutTex or
    // running scanout compute.
    const bool needsScanoutForPost =
        willUseMetalFx ||
        (gMtl.cfg.post_filter == NEO_PS1_POST_FSR1);
    const bool directHiResPresent =
        gMtl.displayEnabled && hasHiRes && (dispFullyInsideSurf || palBlackBordersDirect) &&
        !bobDeint && !needsScanoutForPost;

    // Evaluate visibility identity before encoding so 25/30 FPS games (e.g., Crash PAL, GT)
    // that split one backbuffer render across two vblanks can defer Vblank A's offscreen
    // batches into Vblank B: turns 2 split 8192x4096 passes (+128 MiB store+reload & lost
    // Memoryless Z) + 2 q4_ commits into 1 coalesced pass + 1 commit (doubling slotSem depth).
    const uint64_t curCfgGen = gMtl.presentConfigGen.load(std::memory_order_acquire);
    const bool dispGeomChanged =
        !gMtl.lastVisValid ||
        (gMtl.lastVisDisplayEnabled != gMtl.displayEnabled) ||
        (gMtl.lastVisDirect != directHiResPresent) ||
        (gMtl.lastVisConfigGen != curCfgGen) ||
        (gMtl.lastVisDispX != gMtl.dispVramX) || (gMtl.lastVisDispY != gMtl.dispVramY) ||
        (gMtl.lastVisDispW != dispW) || (gMtl.lastVisDispH != dispH) ||
        (gMtl.lastVisHorizStart != gMtl.horizStart) || (gMtl.lastVisHorizEnd != gMtl.horizEnd) ||
        (gMtl.lastVisVertStart != gMtl.vertStart) || (gMtl.lastVisVertEnd != gMtl.vertEnd) ||
        (gMtl.lastVis24bpp != gMtl.disp24bpp) || (gMtl.lastVisPal != gMtl.dispPal) ||
        (gMtl.lastVis480i != gMtl.disp480i) || (gMtl.lastVisBobDeint != bobDeint);

    bool visibleFrameChanged = !gMtl.lastVisValid || gMtl.lastVisDisplayEnabled || (gMtl.lastVisConfigGen != curCfgGen);

    BeetleMetal::PresentFrameInput pIn{};
    pIn.blankDisplay = !gMtl.displayEnabled;
    pIn.contentAspect = contentAspect;
    pIn.allowDuplicateSkip = !bobDeint;
    pIn.is24bppFmv = gMtl.disp24bpp;
    pIn.isPal = gMtl.dispPal;
    pIn.isInterlaced = gMtl.disp480i;
    pIn.frameIndex = (uint32_t)gMtl.frameCounter;

    if (directHiResPresent) {
        const auto& s = gMtl.surfaces[dispSurfIdx];
        visibleFrameChanged =
            dispGeomChanged ||
            (gMtl.lastVisSurfIdx != dispSurfIdx) ||
            (gMtl.lastVisTexGen != s.texGen) ||
            (gMtl.lastVisSurfWriteGen != s.lastWriteGen) ||
            (gMtl.lastVisSurfX != s.vramX) || (gMtl.lastVisSurfY != s.vramY) ||
            (gMtl.lastVisSurfW != s.vramW) || (gMtl.lastVisSurfH != s.vramH) ||
            (gMtl.lastVisActX0 != activeIx0) || (gMtl.lastVisActY0 != activeIy0) ||
            (gMtl.lastVisActX1 != activeIx1) || (gMtl.lastVisActY1 != activeIy1);
        pIn.sourceTexture = s.colorTex;
        pIn.srcWidth = intW;
        pIn.srcHeight = intH;
        const uint32_t ux0 = dispFullyInsideSurf ? gMtl.dispVramX : activeIx0;
        const uint32_t uy0 = dispFullyInsideSurf ? gMtl.dispVramY : activeIy0;
        const uint32_t uw  = dispFullyInsideSurf ? win.fbW : (activeIx1 - activeIx0);
        const uint32_t uh  = dispFullyInsideSurf ? win.fbH : (activeIy1 - activeIy0);
        pIn.srcUvRect[0] = float(ux0 - s.vramX) / float(s.vramW);
        pIn.srcUvRect[1] = float(uy0 - s.vramY) / float(s.vramH);
        pIn.srcUvRect[2] = float(uw) / float(s.vramW);
        pIn.srcUvRect[3] = float(uh) / float(s.vramH);
        if (!dispFullyInsideSurf || hasActiveWindowInset) {
            pIn.activeDisplaySubRect[0] = float(win.offX + (ux0 - gMtl.dispVramX)) / float(dispW);
            pIn.activeDisplaySubRect[1] = float(win.offY + (uy0 - gMtl.dispVramY)) / float(dispH);
            pIn.activeDisplaySubRect[2] = float(uw) / float(dispW);
            pIn.activeDisplaySubRect[3] = float(uh) / float(dispH);
        }
        pIn.psxTexelStep[0] = 0.5f / float(s.vramW);
        pIn.psxTexelStep[1] = 0.5f / float(s.vramH);
        pIn.directAdaptiveSmoothing = (gMtl.cfg.adaptive_smoothing != 0);
        pIn.isDuplicateFrame = !visibleFrameChanged;
    }

    const bool deferBackbuffer =
        directHiResPresent &&
        !visibleFrameChanged &&
        dispSurfIdx >= 0 &&
        !gMtl.surfaces[dispSurfIdx].pendingClear &&
        gMtl.frameSlotAcquired &&
        !gMtl.batches.empty() &&
        !SurfaceReferencedByPendingBatches(dispSurfIdx) &&
        !gMtl.rt.IsFrameCmdOpen() &&
        !gMtl.rt.FrameHadAsyncCommit() &&
        (gMtl.frameMidGpuMs == 0.0) &&
        (gMtl.deferredBackbufferVblanks == 0u) &&
        (gMtl.vertexRingCursor < (kMaxVerticesPerFrame * 3u / 4u)) &&
        (gMtl.vramUploadCursor < (kVramUploadRingBytes * 3u / 4u)) &&
        (gMtl.presenter != nullptr) &&
        gMtl.presenter->WillSkipDuplicatePresent(pIn);

    // 1. Flush pending VRAM upload blits & encode all coalesced PS1 GPU render batches (isEndOfFrame=true!)
    uint64_t encEndNs = 0;
    if (!deferBackbuffer) {
        const uint64_t encEndT0 = NowUptimeNs();
        EncodeBatchesToCommandBuffer(true);
        encEndNs = NowUptimeNs() - encEndT0;

        // Ensure a full-surface GP0(02h) clear is applied even on frames with zero polygons on top
        if (dispSurfIdx >= 0 && gMtl.surfaces[dispSurfIdx].pendingClear && gMtl.surfaces[dispSurfIdx].colorTex) {
            auto& ds = gMtl.surfaces[dispSurfIdx];
            EnsureFrameSlotAcquired();
            {
                BeetleMetal::ScopedGpuPass gp(&gMtl.rt, BeetleMetal::GpuPassStage::Raster);
                gMtl.rt.EncodeClearTexture(ds.colorTex, ds.clearColor, false);
            }
            ds.pendingClear = false;
            ds.hasValidDepthForPresent = false;
            gMtl.frameRenderPasses++;
        }
    }

    // 2. Non-direct Scanout Compose (directHiResPresent already populated pIn above)
    if (!directHiResPresent && gMtl.displayEnabled) {
        uint32_t outW = intW, outH = intH;
        uint32_t vpW = 4096u, vpH = 4096u;
        if (gMtl.presenter && gMtl.presenter->GetTargetViewportSize(pIn.contentAspect, vpW, vpH)) {
            if (outW > vpW || outH > vpH) {
                outW = std::max(1u, std::min(outW, vpW));
                outH = std::max(1u, std::min(outH, vpH));
            }
        }
        const uint32_t maxScanEdge = std::max(outW, outH);
        if (maxScanEdge > 4096u) {
            outW = std::max(1u, static_cast<uint32_t>((uint64_t(outW) * 4096u) / maxScanEdge));
            outH = std::max(1u, static_cast<uint32_t>((uint64_t(outH) * 4096u) / maxScanEdge));
        }

        const MTLPixelFormat scanFmt = (gMtl.cfg.hdr_enabled != 0) ? MTLPixelFormatRGBA16Float : MTLPixelFormatBGRA8Unorm;
        if (!gMtl.scanoutTex || gMtl.scanoutW != outW || gMtl.scanoutH != outH || gMtl.scanoutFmt != scanFmt) {
            if (gMtl.scanoutTex) gMtl.rt.RetireAllocation(gMtl.scanoutTex);
            MTLTextureDescriptor* sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:scanFmt
                                                                                          width:outW height:outH mipmapped:NO];
            sd.storageMode = MTLStorageModePrivate;
            sd.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
            gMtl.scanoutTex = [gMtl.device newTextureWithDescriptor:sd];
            if (gMtl.scanoutTex) gMtl.rt.TrackAllocation(gMtl.scanoutTex);
            gMtl.scanoutW = outW;
            gMtl.scanoutH = outH;
            gMtl.scanoutFmt = scanFmt;
            gMtl.scanoutValid = false;
        }
        gMtl.scanoutLastUsedFrame = gMtl.frameCounter;

        uint32_t sflags = 0;
        if (gMtl.disp24bpp) sflags |= (1u << 0);
        if (gMtl.cfg.mdec_yuv_filter) sflags |= (1u << 1);
        if (bobDeint) sflags |= (1u << 2);
        if (gMtl.fieldOdd) sflags |= (1u << 3);
        if (gMtl.cfg.adaptive_smoothing) sflags |= (1u << 4);
        if (hasHiRes) sflags |= (1u << 5);

        bool resolvedScanoutDirty = false;
        if (gMtl.disp24bpp) {
            // 24-bpp scanout reads (win.fbW * 3 + 1) / 2 16-bit VRAM words directly from vram16Tex:
            // asynchronously resolve any dirty Hi-Res GP0 draws (e.g. FMV letterbox clears) first!
            const uint16_t dispW24 = uint16_t(std::min<uint32_t>(kVramW, (win.fbW * 3u + 1u) / 2u));
            if (AnySurfaceDirtyInRect(gMtl.dispVramX, gMtl.dispVramY, dispW24, uint16_t(win.fbH))) {
                ResolveHiResToVram16(gMtl.dispVramX, gMtl.dispVramY, dispW24, uint16_t(win.fbH), false);
                resolvedScanoutDirty = true;
            }
        } else {
            // Non-direct 15-bpp scanout falls back to vram16Tex outside dispSurfIdx:
            // asynchronously resolve dirty blocks from any OTHER overlapping surface into vram16Tex.
            const BlockMask dispMask = MakeBlockMask(gMtl.dispVramX, gMtl.dispVramY, win.fbW, win.fbH);
            struct ScanCand { int idx; uint64_t writeGen; };
            ScanCand scands[kMaxSurfaces];
            int nScands = 0;
            for (int i = 0; i < (int)kMaxSurfaces; ++i) {
                if (i == dispSurfIdx) continue;
                const auto& os = gMtl.surfaces[i];
                if (!os.active || !os.colorTex) continue;
                if (BlockMaskOverlaps(os.dirtyBlocks, dispMask)) {
                    scands[nScands++] = { i, os.lastWriteGen };
                }
            }
            if (nScands > 0) {
                std::sort(scands, scands + nScands, [](const ScanCand& a, const ScanCand& b) {
                    return a.writeGen < b.writeGen;
                });
                FlushPendingVramBlitsToCmd();
                for (int c = 0; c < nScands; ++c) {
                    ResolveDirtyBlocksOfSurface(scands[c].idx, dispMask);
                }
                resolvedScanoutDirty = true;
            }
        }

        const bool needRecompose = !gMtl.scanoutValid || !gMtl.lastVisValid || gMtl.frameMutated ||
                                   resolvedScanoutDirty || bobDeint ||
                                   (gMtl.lastVisVramWriteGen != gMtl.vramWriteGen) ||
                                   gMtl.scanoutDispX != gMtl.dispVramX || gMtl.scanoutDispY != gMtl.dispVramY ||
                                   gMtl.scanoutDispW != dispW || gMtl.scanoutDispH != dispH ||
                                   gMtl.scanoutActX != win.offX || gMtl.scanoutActY != win.offY ||
                                   gMtl.scanoutActW != win.fbW || gMtl.scanoutActH != win.fbH ||
                                   gMtl.scanoutFlags != sflags || gMtl.scanoutSurfIdx != dispSurfIdx;

        if (needRecompose && gMtl.scanoutComposePso && gMtl.scanoutTex) {
            PSXVramOpParams sp{};
            sp.src_rect = { gMtl.dispVramX, gMtl.dispVramY, dispW, dispH };
            sp.dst_rect = { win.offX, win.offY, win.fbW, win.fbH };
            if (hasHiRes) {
                const auto& s = gMtl.surfaces[dispSurfIdx];
                sp.surface_rect = { float(s.vramX), float(s.vramY), float(s.vramW), float(s.vramH) };
            }
            sp.flags = { sflags, outW, outH, gMtl.cfg.resolution_scale_x100 };

            EnsureFrameSlotAcquired();
            {
                BeetleMetal::ScopedGpuPass gp(&gMtl.rt, BeetleMetal::GpuPassStage::Scanout);
                gMtl.rt.EncodeComputeDispatch(
                    gMtl.scanoutComposePso,
                    hasHiRes ? gMtl.surfaces[dispSurfIdx].colorTex : gMtl.dummyTex,
                    gMtl.vram16Tex,
                    gMtl.scanoutTex,
                    &sp, sizeof(sp), nil, outW, outH);
            }
            scanoutRan = true;

            gMtl.scanoutValid = true;
            gMtl.scanoutDispX = gMtl.dispVramX; gMtl.scanoutDispY = gMtl.dispVramY;
            gMtl.scanoutDispW = dispW; gMtl.scanoutDispH = dispH;
            gMtl.scanoutActX = win.offX; gMtl.scanoutActY = win.offY;
            gMtl.scanoutActW = win.fbW; gMtl.scanoutActH = win.fbH;
            gMtl.scanoutFlags = sflags;
            gMtl.scanoutSurfIdx = dispSurfIdx;
        }
        visibleFrameChanged = dispGeomChanged || needRecompose;
        pIn.sourceTexture = gMtl.scanoutTex;
        pIn.srcWidth = outW;
        pIn.srcHeight = outH;
        pIn.psxTexelStep[0] = 0.5f / float(dispW);
        pIn.psxTexelStep[1] = 0.5f / float(dispH);
    }

    // 3. Safe asynchronous reclamation of idle surfaces BEFORE Present so any eviction
    // VRAM resolve encodes into the offscreen CB prior to FlushOffscreenBeforePresent(),
    // keeping presentCb_ strictly Present-only.
    ReclaimIdleResources(dispSurfIdx);

    if (directHiResPresent && dispSurfIdx >= 0 && !deferBackbuffer &&
        gMtl.cfg.pgxp_depth_buffer != 0 && !gMtl.disp24bpp) {
        const auto& ds = gMtl.surfaces[dispSurfIdx];
        if (ds.depthTex != nil && ds.depthStoragePrivate && ds.hasValidDepthForPresent) {
            pIn.depthTexture = ds.depthTex;
        }
    }

    pIn.isDuplicateFrame = !visibleFrameChanged;

    BeetleMetal::PresentStats pStats{};
    const uint64_t presT0 = NowUptimeNs();
    const double presGpuMs = gMtl.lastPresentedGpuMs.load(std::memory_order_relaxed);
    pIn.lastUnpresentedGpuMs = gMtl.lastUnpresentedGpuMs.load(std::memory_order_relaxed);
    pIn.lastGpuWaitMs = (!pIn.isDuplicateFrame) ? gMtl.cycleGpuWaitMs : gMtl.lastGpuWaitMs;
    pIn.ensureFrameSlotFn = &EnsureFrameSlotCallback;
    pIn.ensureFrameSlotCtx = nullptr;
    if (gMtl.presenter) {
        gMtl.presenter->Present(
            pIn,
            (presGpuMs > 0.0) ? presGpuMs : gMtl.lastGpuMs.load(std::memory_order_relaxed),
            pStats);
    }
    if (!pIn.isDuplicateFrame) {
        gMtl.cycleGpuWaitMs = 0.0;
    }
    const uint64_t presTotalNs = NowUptimeNs() - presT0;

    if (visibleFrameChanged && (pStats.presentedCount > 0 || pStats.asyncSnapshotPublished)) {
        gMtl.lastVisValid = true;
        gMtl.lastVisDisplayEnabled = gMtl.displayEnabled;
        gMtl.lastVisDirect = directHiResPresent;
        gMtl.lastVisConfigGen = curCfgGen;
        gMtl.lastVisDispX = gMtl.dispVramX;
        gMtl.lastVisDispY = gMtl.dispVramY;
        gMtl.lastVisDispW = dispW;
        gMtl.lastVisDispH = dispH;
        gMtl.lastVisHorizStart = gMtl.horizStart;
        gMtl.lastVisHorizEnd = gMtl.horizEnd;
        gMtl.lastVisVertStart = gMtl.vertStart;
        gMtl.lastVisVertEnd = gMtl.vertEnd;
        gMtl.lastVis24bpp = gMtl.disp24bpp;
        gMtl.lastVisPal = gMtl.dispPal;
        gMtl.lastVis480i = gMtl.disp480i;
        gMtl.lastVisBobDeint = bobDeint;
        gMtl.lastVisVramWriteGen = gMtl.vramWriteGen;
        if (directHiResPresent) {
            const auto& s = gMtl.surfaces[dispSurfIdx];
            gMtl.lastVisSurfIdx = dispSurfIdx;
            gMtl.lastVisTexGen = s.texGen;
            gMtl.lastVisSurfWriteGen = s.lastWriteGen;
            gMtl.lastVisSurfX = s.vramX;
            gMtl.lastVisSurfY = s.vramY;
            gMtl.lastVisSurfW = s.vramW;
            gMtl.lastVisSurfH = s.vramH;
            gMtl.lastVisActX0 = activeIx0;
            gMtl.lastVisActY0 = activeIy0;
            gMtl.lastVisActX1 = activeIx1;
            gMtl.lastVisActY1 = activeIy1;
        } else {
            gMtl.lastVisSurfIdx = -1;
            gMtl.lastVisTexGen = 0;
            gMtl.lastVisSurfWriteGen = 0;
        }
    }

    const uint64_t comT0 = NowUptimeNs();
    const bool keepDeferredSlot =
        deferBackbuffer &&
        (pStats.presentedCount == 0u) &&
        !pStats.asyncSnapshotPublished &&
        !gMtl.rt.IsFrameCmdOpen() &&
        !gMtl.rt.FrameHadAsyncCommit();

    if (keepDeferredSlot) {
        gMtl.deferredBackbufferSlot = true;
        gMtl.deferredBackbufferVblanks++;
        gMtl.lastUnpresentedGpuMs.store(0.0, std::memory_order_relaxed);
    } else {
        if (deferBackbuffer && (!gMtl.batches.empty() || !gMtl.pendingVramBlits.empty())) {
            // Rare UI-thread resize/config race or idle eviction opened a CB during Present:
            // flush the deferred backbuffer batches before committing this slot.
            const uint64_t encFbT0 = NowUptimeNs();
            EncodeBatchesToCommandBuffer(true);
            encEndNs += (NowUptimeNs() - encFbT0);
        }
        gMtl.deferredBackbufferSlot = false;
        gMtl.deferredBackbufferVblanks = 0;
        if (gMtl.frameSlotAcquired) {
            const uint32_t commitSlot = gMtl.ringIndex % kMaxInFlight;
            gMtl.frameSlotAcquired = false;
            const double midGpuMs = gMtl.frameMidGpuMs;
            std::atomic<double>* splitGpuPtr =
                (!pIn.isDuplicateFrame) ? &gMtl.lastPresentedGpuMs : &gMtl.lastUnpresentedGpuMs;
            const bool submitted = gMtl.rt.CommitFrameAsync(
                gMtl.slotSem[commitSlot], true, midGpuMs, &gMtl.lastGpuMs, splitGpuPtr);
            if (pIn.isDuplicateFrame && !submitted) {
                gMtl.lastUnpresentedGpuMs.store(0.0, std::memory_order_relaxed);
            }
            if (submitted) {
                gMtl.ringIndex = (commitSlot + 1u) % kMaxInFlight;
            }
        } else if (pIn.isDuplicateFrame) {
            gMtl.lastUnpresentedGpuMs.store(0.0, std::memory_order_relaxed);
        }
    }
    const uint64_t comNs = NowUptimeNs() - comT0;

#ifdef TEXTURE_DUMPING_ENABLED
    if (ShouldRunTextureTracker()) {
        texture_tracker_endFrame(gMtl.texTracker);
    }
#endif

    const uint64_t finTotalNs = NowUptimeNs() - finT0;
    const uint64_t subFinNs = encEndNs + presTotalNs + comNs;
    const uint64_t finOtherNs = (finTotalNs > subFinNs) ? (finTotalNs - subFinNs) : 0ull;
    {
        std::lock_guard<std::mutex> lock(gMtl.metricsMutex);
        gMtl.winNextDrawNs += uint64_t(std::max(0.0, pStats.nextDrawableMs) * 1e6);
        if (pStats.nextDrawableMs > gMtl.winNextDrawMaxMs) {
            gMtl.winNextDrawMaxMs = pStats.nextDrawableMs;
        }
        gMtl.winNextDrawCount += pStats.nextDrawableCount;
        gMtl.winPresEncNs += uint64_t(std::max(0.0, pStats.presentEncodeMs) * 1e6);
        gMtl.winCommitNs += comNs;
        gMtl.winFinOtherNs += finOtherNs;
        gMtl.winFinTotalNs += finTotalNs;
        gMtl.winVerticesSum += gMtl.frameVertices;
        if (directHiResPresent) gMtl.winDirectPresentFrames++;
        if (scanoutRan) gMtl.winScanoutComposeFrames++;
    }

    const bool coreMutatedVisible = gMtl.displayEnabled && visibleFrameChanged;
    UpdateMetricsAndLog(pStats, intW, intH, coreMutatedVisible, true);
}

// ============================================================================
// Native Host Bridge Controls (Called by BeetleMetalCore.mm)
// ============================================================================

void rhi_metal_host_set_layer(void* ca_metal_layer, uint32_t width, uint32_t height) {
    CAMetalLayer* layer = (__bridge CAMetalLayer*)ca_metal_layer;
    gMtl.pendingMainLayer = layer;
    gMtl.pendingSurfaceW = std::max(1u, width);
    gMtl.pendingSurfaceH = std::max(1u, height);
    if (gMtl.presenter) {
        gMtl.presenter->SetMainLayer(layer, gMtl.pendingSurfaceW, gMtl.pendingSurfaceH);
    }
}

void rhi_metal_host_set_external_layer(void* ca_metal_layer) {
    CAMetalLayer* layer = (__bridge CAMetalLayer*)ca_metal_layer;
    gMtl.pendingExtLayer = layer;
    if (gMtl.presenter) {
        gMtl.presenter->SetExternalLayer(layer);
    }
}

void rhi_metal_host_set_cache_dir(const char* cache_dir) {
    gMtl.cacheDir = cache_dir ? cache_dir : "";
}

void rhi_metal_host_set_content_paths(const char* saves_dir, const char* rom_path) {
    gMtl.savesDir = saves_dir ? saves_dir : "";
    gMtl.romPath = rom_path ? rom_path : "";
#ifdef TEXTURE_DUMPING_ENABLED
    ProbeHdTexturePackPresent();
#endif
}

void rhi_metal_host_set_log_path(const char* log_path) {
    std::lock_guard<std::mutex> lock(gMtl.metricsMutex);
    gMtl.logPath = log_path ? log_path : "";
    if (gMtl.logFile) {
        std::fclose(gMtl.logFile);
        gMtl.logFile = nullptr;
    }
    if (!gMtl.logPath.empty()) {
        gMtl.logFile = std::fopen(gMtl.logPath.c_str(), "a");
    }
}

void rhi_metal_host_set_session_info(const char* session_id, const char* core_version,
                                     const char* disc_serial, const char* game_title,
                                     uint32_t compat_flags) {
    std::lock_guard<std::mutex> lock(gMtl.metricsMutex);
    if (session_id && session_id[0]) gMtl.sessionId = session_id;
    if (core_version && core_version[0]) gMtl.coreVersionShort = core_version;
    gMtl.discSerial = (disc_serial && disc_serial[0]) ? disc_serial : "unknown";
    gMtl.gameTitle = (game_title && game_title[0]) ? game_title : "";
    gMtl.discCompatFlags = compat_flags;
}

void rhi_metal_host_set_controller_summary(const char* p1_summary, const char* p2_summary,
                                           uint32_t total_pad_errors) {
    std::lock_guard<std::mutex> lock(gMtl.metricsMutex);
    if (p1_summary && p1_summary[0]) gMtl.p1Summary = p1_summary;
    if (p2_summary && p2_summary[0]) gMtl.p2Summary = p2_summary;
    gMtl.padErrorsTotal = total_pad_errors;
}

void rhi_metal_host_set_slang_hook(NeoBeetleMetalSlangHookFn fn, void* user_data) {
    gMtl.pendingSlangHook = fn;
    gMtl.pendingSlangUserData = user_data;
    if (gMtl.presenter) {
        gMtl.presenter->SetSlangHook(fn, user_data);
    }
}

void rhi_metal_host_apply_config(const NeoBeetleMetalGraphicsConfig* cfg) {
    if (!cfg) return;
    bool needPoolFlush = false;
    {
        std::lock_guard<std::mutex> lock(gMtl.configMutex);
        if (gMtl.configApplied) {
            needPoolFlush = (gMtl.cfg.resolution_scale_x100 != cfg->resolution_scale_x100) ||
                            (gMtl.cfg.hdr_enabled != cfg->hdr_enabled) ||
                            (gMtl.cfg.dither_mode != cfg->dither_mode) ||
                            (gMtl.cfg.pgxp_depth_buffer != cfg->pgxp_depth_buffer) ||
                            (gMtl.cfg.memoryless_depth != cfg->memoryless_depth);
        }
        gMtl.cfg = *cfg;
        gMtl.configApplied = true;
        gMtl.scanoutValid = false;
        gMtl.presentConfigGen.fetch_add(1u, std::memory_order_release);
    }
    if (needPoolFlush) {
        gMtl.pendingPoolFlush.store(true, std::memory_order_release);
    }
    rhi_metal_refresh_variables();
}

void rhi_metal_host_reload_hd_textures(void) {
#ifdef TEXTURE_DUMPING_ENABLED
    gMtl.pendingTrackerReload.store(true, std::memory_order_release);
    gMtl.pendingTrackerConfig.store(true, std::memory_order_release);
#endif
}

void rhi_metal_host_notify_memory_pressure(uint32_t level) {
    if (level >= 1u) {
        uint32_t cur = gMtl.pendingMemoryPressure.load(std::memory_order_relaxed);
        while (level > cur && !gMtl.pendingMemoryPressure.compare_exchange_weak(cur, level, std::memory_order_release)) {}
    }
}

void rhi_metal_host_set_paused(int paused) {
    if (paused != 0 && gMtl.presenter) {
        gMtl.presenter->PauseAsyncPacer();
    }
}

void rhi_metal_host_present_software_frame(const void* fb, unsigned width, unsigned height, unsigned pitch) {
    if (!EnsureMetalInitialized() || !fb || width == 0 || height == 0 || !gMtl.presenter) return;
    gMtl.lastGpuWaitMs = 0.0;
    if (!gMtl.frameSlotAcquired) {
        EnsureFrameSlotAcquired();
    } else if (gMtl.deferredBackbufferSlot) {
        EncodeBatchesToCommandBuffer(true);
        gMtl.deferredBackbufferSlot = false;
        gMtl.deferredBackbufferVblanks = 0;
    }
    const uint32_t swSlot = gMtl.ringIndex % kMaxInFlight;

    if (!gMtl.swUploadTex || gMtl.swW != width || gMtl.swH != height) {
        if (gMtl.swUploadTex) gMtl.rt.RetireAllocation(gMtl.swUploadTex);
        MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                     width:width height:height mipmapped:NO];
        d.storageMode = MTLStorageModeShared;
        d.usage = MTLTextureUsageShaderRead;
        gMtl.swUploadTex = [gMtl.device newTextureWithDescriptor:d];
        if (gMtl.swUploadTex) gMtl.rt.TrackAllocation(gMtl.swUploadTex);
        gMtl.swW = width;
        gMtl.swH = height;
    }
    [gMtl.swUploadTex replaceRegion:MTLRegionMake2D(0, 0, width, height)
                        mipmapLevel:0
                          withBytes:fb
                        bytesPerRow:pitch];

    BeetleMetal::PresentFrameInput pIn{};
    pIn.sourceTexture = gMtl.swUploadTex;
    pIn.srcWidth = width;
    pIn.srcHeight = height;
    pIn.contentAspect = 4.0f / 3.0f;
    pIn.allowDuplicateSkip = false;
    pIn.frameIndex = (uint32_t)(++gMtl.frameCounter);

    BeetleMetal::PresentStats pStats{};
    const double swPresGpuMs = gMtl.lastPresentedGpuMs.load(std::memory_order_relaxed);
    pIn.lastGpuWaitMs = gMtl.cycleGpuWaitMs;
    gMtl.presenter->Present(
        pIn,
        (swPresGpuMs > 0.0) ? swPresGpuMs : gMtl.lastGpuMs.load(std::memory_order_relaxed),
        pStats);
    gMtl.cycleGpuWaitMs = 0.0;
    const bool releaseSwSlot = gMtl.frameSlotAcquired;
    gMtl.frameSlotAcquired = false;
    gMtl.lastUnpresentedGpuMs.store(0.0, std::memory_order_relaxed);
    const bool submitted = gMtl.rt.CommitFrameAsync(
        gMtl.slotSem[swSlot], releaseSwSlot, 0.0, &gMtl.lastGpuMs, &gMtl.lastPresentedGpuMs);
    if (submitted) {
        gMtl.ringIndex = (swSlot + 1u) % kMaxInFlight;
    }

    UpdateMetricsAndLog(pStats, width, height, true, true);
}

void rhi_metal_host_record_frame_timing(double cpu_ms, double frame_ms, bool jit_active,
                                        uint8_t renderer_mode, double target_fps, bool core_ran) {
    std::lock_guard<std::mutex> lock(gMtl.metricsMutex);
    gMtl.lastCpuMs = cpu_ms;
    if (target_fps > 20.0 && target_fps < 120.0) {
        gMtl.hostTargetFps = target_fps;
    }
    if (core_ran) {
        gMtl.winCoreFrames++;
        gMtl.winCpuMsSum += cpu_ms;
        gMtl.frametimes[gMtl.ftCursor] = frame_ms;
        gMtl.ftCursor = (gMtl.ftCursor + 1u) % 120u;
        if (gMtl.ftCount < 120u) gMtl.ftCount++;
    }
    gMtl.latestMetrics.jit_active = jit_active ? 1 : 0;
    gMtl.latestMetrics.renderer_mode = renderer_mode;
}

void rhi_metal_host_record_frame_phases(const RhiMetalHostPhaseStats* phases) {
    if (!phases) return;
    std::lock_guard<std::mutex> lock(gMtl.metricsMutex);
    gMtl.winLightrecMsSum += phases->lightrec_ms;
    gMtl.winInterpMsSum += phases->interp_ms;
    gMtl.winCdReadMsSum += phases->cd_read_ms;
    gMtl.winInterpFallbacks += phases->interp_fallbacks;
    gMtl.winCdSectors += phases->cd_sectors;
    gMtl.lastJitStatus = phases->jit_status;
    /* TEMP PROBE Seg51 - remove after next capture */
    gMtl.winLrExecNs += phases->lr_exec_ns;
    gMtl.winLrEvNs += phases->lr_ev_ns;
    gMtl.winLrExecCalls += phases->lr_exec_calls;
    gMtl.winLrDmaInvCnt += phases->lr_dma_inv_cnt;
    gMtl.winLrDmaInvBytes += phases->lr_dma_inv_bytes;
    gMtl.lastLrPgxpModes = phases->lr_pgxp_modes;
    gMtl.lastLrInvMode = phases->lr_inv_mode;
    gMtl.winLrCodeInvNs += phases->lr_code_inv_ns;
    gMtl.winLrCodeInvCnt += phases->lr_code_inv_cnt;
    gMtl.winLrCodeInvBytes += phases->lr_code_inv_bytes;
    gMtl.winLrFirstPassNs += phases->lr_first_pass_ns;
    gMtl.winLrFirstPassCnt += phases->lr_first_pass_cnt;
    gMtl.winLrPrecompileCnt += phases->lr_precompile_cnt;
    gMtl.winLrEmitCnt += phases->lr_emit_cnt;
    gMtl.winLrEmitBytes += phases->lr_emit_bytes;
    gMtl.winLrWorkerCompileNs += phases->lr_worker_compile_ns;
    gMtl.winLrInstallCnt += phases->lr_install_cnt;
    gMtl.winLrRwCnt += phases->lr_rw_cnt;
    gMtl.winLrRwTagCnt += phases->lr_rw_tag_cnt;
    gMtl.winLrSpgpSlowCnt += phases->lr_spgp_slow_cnt;
    gMtl.winLrInvAllCnt += phases->lr_inv_all_cnt;
}

void rhi_metal_host_reset_metrics_window(void) {
    if (gMtl.presenter) {
        uint32_t dp = 0u, di = 0u, dn = 0u;
        double dnd = 0.0, dmax = 0.0, dgpu = 0.0;
        gMtl.presenter->TakeAsyncPresentStats(dp, di, dnd, dmax, dn, dgpu);
    }
    std::lock_guard<std::mutex> lock(gMtl.metricsMutex);
    gMtl.cycleGpuWaitMs = 0.0;
    gMtl.winStartMs = 0;
    gMtl.winCoreFrames = 0;
    gMtl.winNativeFrames = 0;
    gMtl.winPresentedFrames = 0;
    gMtl.winDuplicatedFrames = 0;
    gMtl.winInterpolatedFrames = 0;
    gMtl.winCpuMsSum = 0.0;
    gMtl.winLightrecMsSum = 0.0;
    gMtl.winInterpMsSum = 0.0;
    gMtl.winCdReadMsSum = 0.0;
    gMtl.winInterpFallbacks = 0;
    gMtl.winCdSectors = 0;
    gMtl.winRhiCmdNs = 0;
    gMtl.winTexClassNs = 0;
    gMtl.winEncodeNs = 0;
    gMtl.winSyncWaitNs = 0;
    gMtl.winNextDrawNs = 0;
    gMtl.winNextDrawMaxMs = 0.0;
    gMtl.winNextDrawCount = 0;
    gMtl.winAsyncNdMs = 0.0;
    gMtl.winAsyncNdMaxMs = 0.0;
    gMtl.winAsyncNdCount = 0;
    gMtl.winAsyncPresGpuMsSum = 0.0;
    gMtl.winAsyncPresGpuSamples = 0;
    gMtl.winPresEncNs = 0;
    gMtl.winCommitNs = 0;
    gMtl.winFinOtherNs = 0;
    gMtl.winFinTotalNs = 0;
    gMtl.winVerticesSum = 0;
    gMtl.winDirectPresentFrames = 0;
    gMtl.winScanoutComposeFrames = 0;
    gMtl.ResetLrProbeWindow();
    gMtl.prevThrSamples.clear();
    gMtl.rt.ResetGpuPassWindow();
    for (size_t i = 0; i < (size_t)MetalSyncReason::Count; ++i) {
        gMtl.syncBuckets[i].Reset();
    }
}

void rhi_metal_host_get_metrics(NeoBeetleMetalMetrics* out_metrics) {
    if (!out_metrics) return;
    std::lock_guard<std::mutex> lock(gMtl.metricsMutex);
    *out_metrics = gMtl.latestMetrics;
}

int rhi_metal_host_capture_screenshot(uint8_t** out_rgba, uint32_t* out_w, uint32_t* out_h) {
    if (!gMtl.presenter || !gMtl.initialized) return -1;
    return gMtl.presenter->CaptureLastRGBA(out_rgba, out_w, out_h);
}

bool rhi_metal_host_is_metal4_active(void) {
    if (gMtl.initialized) {
        return gMtl.rt.IsMetal4Active();
    }
#if BEETLE_HAVE_MTL4_SDK
    if (@available(iOS 26.0, *)) {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        return (dev != nil && dev.hasUnifiedMemory && [dev supportsFamily:MTLGPUFamilyMetal4]);
    }
#endif
    return false;
}

} // extern "C"
