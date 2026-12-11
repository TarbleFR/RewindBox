// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Complete Native Apple Metal 3.0 PlayStation 1 GPU RHI Backend for BeetleMetalCore.
// Combines full PS1 GP0/GP1 hardware accuracy with Apple Silicon TBDR & Lot 1-30
// optimizations:
//   - Zero-copy UMA shared 1024x512 R16Uint VRAM (linear texture on shared MTLBuffer)
//   - Compact tiled/windowed high-res MetalVramSurface pool (x1..x16 + fractional)
//   - Memoryless Depth32Float attachment (0 bytes physical RAM on TBDR)
//   - GP0(02h) Clear Fusion -> MTLLoadActionClear + provable no-op mask_test skip
//   - Lot 30 CPU texel/CLUT classification -> Early-Z / HSR nodiscard PSO fast path
//   - On-chip Tile Memory Programmable Blending ([[color(0)]]) for single-pass
//     exact Mask Bit + Per-Texel STP Semi-Transparency (zero encoder splits!)
//   - Triple-buffered persistent shared vertex ring buffers (zero per-frame alloc)
//   - Precompiled default.metallib + persistent MTLBinaryArchive + async PSO prewarm
//   - Full Beetle rhi_tt.c HD texture dump & replacement via Metal TTGpuBackend vtable
//   - Real MTLCommandBuffer GPU timing, memory pressure eviction & LiveDebug telemetry

#import "rhi_lib_metal.h"
#import "mtl_presentation.h"
#import "psx_shader_common.h"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <mach/mach.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <dlfcn.h>
#include <mutex>
#include <string>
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
}

namespace {

static constexpr uint32_t kVramW = 1024;
static constexpr uint32_t kVramH = 512;
static constexpr uint32_t kMaxInFlight = 3;
static constexpr uint32_t kMaxVerticesPerFrame = 131072; // 8 MiB per ring slot
static constexpr uint32_t kMaxSurfaces = 8;
static constexpr uint32_t kMaxTexDim = 16384; // Full Apple Silicon Metal 2D limit (1024x16 = 16384)

enum FragPath : uint8_t {
    kFragEarlyZ       = 0, // [[early_fragment_tests]], no discard, no [[color(0)]] -> full HSR
    kFragPunchThrough = 1, // discard allowed, NO [[color(0)]] -> no TBDR fb-fetch serialization
    kFragProgrammable = 2, // [[color(0)]] programmable blending (mask_test or semi_trans only)
};

static double NowMs() {
    using namespace std::chrono;
    return duration<double, std::milli>(steady_clock::now().time_since_epoch()).count();
}

static float QueryResidentMemoryMB() {
    task_vm_info_data_t info{};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS) {
        return float(info.phys_footprint) / (1024.0f * 1024.0f);
    }
    return 0.0f;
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
    id<MTLTexture> colorTex = nil;
    id<MTLTexture> depthTex = nil;

    // TBDR optimization states
    bool pendingClear = false;
    MTLClearColor clearColor = MTLClearColorMake(0, 0, 0, 0);
    bool maskKnownZero = false;     // Lot 30: provably zero mask bits -> skip mask_test
    bool hiResDirtyForCpu = false;  // Needs GPU->VRAM16 resolve before CPU readback
    uint64_t lastUsedFrame = 0;
    uint32_t drawOrderCounter = 0;
};

// ============================================================================
// Queued Draw Command Batch (Minimizes State/Encoder Transitions)
// ============================================================================

struct MetalDrawBatch {
    uint32_t firstVertex = 0;
    uint32_t vertexCount = 0;
    uint32_t primitiveType = 0; // 0=Triangle, 1=Line
    uint16_t clipX0 = 0, clipY0 = 0, clipX1 = 1023, clipY1 = 511;
    uint32_t psoKey = 0;        // Function constant bitmask
    uint8_t fragPath = kFragProgrammable;
    int surfaceIndex = 0;
    int feedbackSurfaceIndex = -1;
    PSXDrawUniforms uniforms{};
    MetalHdImage* hdImage = nullptr; // Owned +1 ref released after encoding
};

// ============================================================================
// Core Metal RHI Singleton State
// ============================================================================

struct MetalRHIState {
    bool initialized = false;
    bool open = false;

    id<MTLDevice> device = nil;
    id<MTLCommandQueue> queue = nil;
    id<MTLLibrary> library = nil;
    id<MTLBinaryArchive> binaryArchive = nil;
    NSString* archivePath = nil;
    dispatch_semaphore_t inflightSem = nil;
    uint32_t ringIndex = 0;

    // Zero-copy UMA shared 1024x512 16-bit VRAM
    id<MTLBuffer> vramSharedBuf = nil;
    id<MTLTexture> vram16Tex = nil;
    uint16_t* vramCpuPtr = nullptr;
    bool vramZeroCopy = false;
    bool vramUploadedThisFrame = false;

    // Triple-buffered persistent shared vertex ring
    id<MTLBuffer> vertexRing[kMaxInFlight] = {nil, nil, nil};
    uint32_t vertexRingCursor = 0;

    // Reusable samplers & fallback 1x1 textures
    id<MTLSamplerState> linearSampler = nil;
    id<MTLSamplerState> nearestSampler = nil;
    id<MTLTexture> dummyTex = nil;
    id<MTLDepthStencilState> depthAlwaysWrite = nil;
    id<MTLDepthStencilState> depthLessEqualWrite = nil;

    // Compute PSOs
    id<MTLComputePipelineState> resolveToVram16Pso = nil;
    id<MTLComputePipelineState> vramCopyPso = nil;
    id<MTLComputePipelineState> scanoutComposePso = nil;

    // Cached render PSOs (keyed by (psoKey << 8) | format)
    std::mutex psoMutex;
    NSMutableDictionary<NSNumber*, id<MTLRenderPipelineState>>* renderPsos = nil;
    std::atomic<uint32_t> psoCachedCount{0};
    std::atomic<uint32_t> psoAsyncPending{0};

    // High-res surface pool + scanout presentation texture
    MetalVramSurface surfaces[kMaxSurfaces];
    id<MTLTexture> scanoutTex = nil;
    uint32_t scanoutW = 0;
    uint32_t scanoutH = 0;
    MTLPixelFormat scanoutFmt = MTLPixelFormatInvalid;
    bool scanoutValid = false;
    uint32_t scanoutDispX = 0, scanoutDispY = 0, scanoutDispW = 0, scanoutDispH = 0;
    uint32_t scanoutFlags = 0;
    int scanoutSurfIdx = -1;
    id<MTLTexture> swUploadTex = nil;
    uint32_t swW = 0, swH = 0;
    bool frameSlotAcquired = false;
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
    std::string logPath;
    FILE* logFile = nullptr;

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

    // Lot 30: Per-CLUT-row transparency classification cache (1024 rows of 16 entries)
    // Bit 0: has_zero (raw16 == 0), Bit 1: has_stp1 (bit15 == 1)
    uint8_t clutRowFlags[512][64]; // 512 rows * 64 chunks of 16 words
    bool clutRowValid[512][64];

    // Per-frame draw batch queue + exact 16x16 (64x32px) VRAM read tile bitmask (zero false overlaps!)
    std::vector<MetalDrawBatch> batches;
    bool batchReadsVram = false;
    uint64_t batchReadTiles[4] = { 0, 0, 0, 0 };
    bool frameMutated = false;
    uint64_t frameCounter = 0;
    uint32_t frameDrawCalls = 0;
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
    double lastGpuWaitMs = 0.0;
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
};

static MetalRHIState gMtl;

static void InitDefaultConfig(NeoBeetleMetalGraphicsConfig& c) {
    std::memset(&c, 0, sizeof(c));
    c.struct_size = sizeof(c);
    c.renderer_mode = NEO_PS1_RENDERER_METAL;
    c.resolution_scale_x100 = 400; // Default 4x (user can select 1x..16x)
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

// ============================================================================
// Bundle default.metallib Loader & Persistent MTLBinaryArchive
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
    gMtl.archivePath = [dir stringByAppendingPathComponent:@"beetle_metal_pso_v2.metallib"];
    MTLBinaryArchiveDescriptor* desc = [MTLBinaryArchiveDescriptor new];
    if ([[NSFileManager defaultManager] isReadableFileAtPath:gMtl.archivePath]) {
        desc.url = [NSURL fileURLWithPath:gMtl.archivePath];
    }
    NSError* err = nil;
    gMtl.binaryArchive = [gMtl.device newBinaryArchiveWithDescriptor:desc error:&err];
    if (!gMtl.binaryArchive && desc.url != nil) {
        // Corrupt or outdated archive after iOS update — start fresh cleanly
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
// Render Pipeline Cache (Precompiled Function Constant Specialization)
// ============================================================================

static id<MTLRenderPipelineState> GetOrBuildRenderPSO(uint32_t psoKey, uint8_t fragPath, bool hasDepth, MTLPixelFormat fmt) {
    const uint64_t mapKey = (uint64_t(psoKey) << 18) | (uint64_t(fragPath & 3u) << 16) |
                            (hasDepth ? (1ull << 15) : 0ull) | uint64_t(fmt);
    {
        std::lock_guard<std::mutex> lock(gMtl.psoMutex);
        id<MTLRenderPipelineState> hit = gMtl.renderPsos[@(mapKey)];
        if (hit) return hit;
    }

    MTLFunctionConstantValues* fcv = [MTLFunctionConstantValues new];
    bool textured   = (psoKey & (1u << 0)) != 0;
    bool maskTest   = (psoKey & (1u << 1)) != 0;
    bool semiTrans  = (psoKey & (1u << 2)) != 0;
    bool dither     = (psoKey & (1u << 3)) != 0;
    bool hdTex      = (psoKey & (1u << 4)) != 0;
    bool fbFeedback = (psoKey & (1u << 5)) != 0;
    [fcv setConstantValue:&textured   type:MTLDataTypeBool atIndex:PSX_FC_TEXTURED];
    [fcv setConstantValue:&maskTest   type:MTLDataTypeBool atIndex:PSX_FC_MASK_TEST];
    [fcv setConstantValue:&semiTrans  type:MTLDataTypeBool atIndex:PSX_FC_SEMI_TRANS];
    [fcv setConstantValue:&dither     type:MTLDataTypeBool atIndex:PSX_FC_DITHER];
    [fcv setConstantValue:&hdTex      type:MTLDataTypeBool atIndex:PSX_FC_HD_TEXTURE];
    [fcv setConstantValue:&fbFeedback type:MTLDataTypeBool atIndex:PSX_FC_FB_FEEDBACK];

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
    if (gMtl.binaryArchive) {
        desc.binaryArchives = @[ gMtl.binaryArchive ];
    }

    id<MTLRenderPipelineState> pso = [gMtl.device newRenderPipelineStateWithDescriptor:desc error:&err];
    if (pso) {
        if (gMtl.binaryArchive) {
            NSError* archErr = nil;
            [gMtl.binaryArchive addRenderPipelineFunctionsWithDescriptor:desc error:&archErr];
        }
        std::lock_guard<std::mutex> lock(gMtl.psoMutex);
        gMtl.renderPsos[@(mapKey)] = pso;
        gMtl.psoCachedCount.store((uint32_t)gMtl.renderPsos.count, std::memory_order_relaxed);
    }
    return pso;
}

static void PrewarmCommonPSOsAsync(MTLPixelFormat fmt, bool hasDepth) {
    if (!gMtl.library || !gMtl.device) return;
    static const struct { uint32_t key; uint8_t fragPath; } kHot[] = {
        { 0x00, kFragEarlyZ       }, // Untextured opaque (Early-Z HSR)
        { 0x01, kFragEarlyZ       }, // Textured opaque verified (Early-Z HSR)
        { 0x01, kFragPunchThrough }, // Textured punch-through (NO [[color(0)]])
        { 0x09, kFragEarlyZ       }, // Textured opaque + dither (Early-Z HSR)
        { 0x09, kFragPunchThrough }, // Textured punch-through + dither (NO [[color(0)]])
        { 0x08, kFragEarlyZ       }, // Untextured opaque + dither (Early-Z HSR)
        { 0x05, kFragProgrammable }, // Textured + semi-trans
        { 0x04, kFragProgrammable }, // Untextured + semi-trans
        { 0x0D, kFragProgrammable }, // Textured + semi-trans + dither
        { 0x0C, kFragProgrammable }, // Untextured + semi-trans + dither
        { 0x03, kFragProgrammable }, // Textured + mask_test
        { 0x07, kFragProgrammable }, // Textured + mask_test + semi-trans
        { 0x11, kFragPunchThrough }, // Textured + HD replacement (NO [[color(0)]])
        { 0x15, kFragProgrammable }, // Textured + HD + semi-trans
    };
    gMtl.psoAsyncPending.fetch_add(1, std::memory_order_relaxed);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (const auto& item : kHot) {
            GetOrBuildRenderPSO(item.key, item.fragPath, hasDepth, fmt);
        }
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
        h = new MetalHdImage();
        h->texture = tex;
        h->width = (uint32_t)width;
        h->height = (uint32_t)height;
        h->vramBytes = size_t(width) * size_t(height) * 4u * 4u / 3u;
    }
    // Clear sentinel (0,0,0,0) on level 0
    id<MTLCommandBuffer> cmd = [gMtl.queue commandBuffer];
    MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = h->texture;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
    [enc endEncoding];
    [cmd commit];
    return reinterpret_cast<TTGpuImage*>(h);
}

static void MtlTTPageBlit(void*, TTGpuImage* page, TTGpuImage* src, const TTPageBlit* b) {
    if (!page || !src || !b || !gMtl.queue) return;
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

    id<MTLCommandBuffer> cmd = [gMtl.queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
    [blit copyFromTexture:srcH->texture
              sourceSlice:0
              sourceLevel:0
             sourceOrigin:MTLOriginMake((NSUInteger)std::max(0, b->src_x), (NSUInteger)std::max(0, b->src_y), 0)
               sourceSize:MTLSizeMake(cw, ch, 1)
                toTexture:dstH->texture
         destinationSlice:0
         destinationLevel:0
        destinationOrigin:MTLOriginMake((NSUInteger)std::max(0, b->dst_x), (NSUInteger)std::max(0, b->dst_y), 0)];
    [blit endEncoding];
    [cmd commit];
}

static void MtlTTPageEnd(void*, TTGpuImage* page) {
    if (!page || !gMtl.queue) return;
    auto* h = reinterpret_cast<MetalHdImage*>(page);
    if (h->texture && h->texture.mipmapLevelCount > 1) {
        id<MTLCommandBuffer> cmd = [gMtl.queue commandBuffer];
        id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
        [blit generateMipmapsForTexture:h->texture];
        [blit endEncoding];
        [cmd commit];
    }
}

static void ConfigureTextureTrackerLocked() {
    if (!gMtl.texTracker) return;
    TextureTrackerConfig tc{};
    tc.dump_enabled           = (gMtl.cfg.hd_dump_enabled != 0);
    tc.hd_textures_enabled    = (gMtl.cfg.hd_textures_enabled != 0);
    tc.eager_textures         = false; // Lazy on iPhone to bound RAM!
    tc.lazy_sync              = false;
    tc.dump_mode_rect         = (gMtl.cfg.hd_dump_enabled != 0 && gMtl.cfg.hd_dump_pages == 0);
    tc.dump_mode_pages        = (gMtl.cfg.hd_dump_enabled != 0 && gMtl.cfg.hd_dump_pages != 0);
    tc.replacement_mode_pages = (gMtl.cfg.hd_replace_pages != 0);
    tc.replacement_fallback   = true;
    tc.reduce_palette_range   = false;
    texture_tracker_set_texture_dir_mode(2); // 2 = canonical Saves/Beetle PSX HW
    texture_tracker_set_config(gMtl.texTracker, &tc);
    const size_t ramB  = size_t(std::clamp(gMtl.cfg.hd_ram_budget_mb, 64u, 2048u)) * 1024u * 1024u;
    const size_t vramB = size_t(std::clamp(gMtl.cfg.hd_vram_budget_mb, 64u, 2048u)) * 1024u * 1024u;
    texture_tracker_set_cache_budgets(gMtl.texTracker, ramB, vramB);
    texture_tracker_ensure_directories(gMtl.texTracker, tc.dump_enabled, tc.hd_textures_enabled);
}

#endif // TEXTURE_DUMPING_ENABLED

// ============================================================================
// High-Res MetalVramSurface Pool Management (Apple Silicon TBDR + Memoryless Depth)
// ============================================================================

static MTLPixelFormat ActiveSurfaceFormat() {
    return (gMtl.cfg.hdr_enabled != 0) ? MTLPixelFormatRGBA16Float : MTLPixelFormatRGBA8Unorm;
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

static bool AllocateSurfaceTextures(MetalVramSurface& s) {
    uint32_t tw = 0, th = 0;
    CalcScaledSize(s.vramW, s.vramH, tw, th);
    MTLPixelFormat fmt = ActiveSurfaceFormat();
    const bool needDepth = (gMtl.cfg.pgxp_depth_buffer != 0);
    if (s.colorTex && s.texW == tw && s.texH == th && s.format == fmt &&
        (!needDepth || s.depthTex != nil)) {
        if (!needDepth) s.depthTex = nil;
        return true;
    }

    // Reclaim idle surfaces (>90 frames untouched) before allocating a new high-res surface
    // to keep unified memory lean at 16x without ever shrinking active 16x surfaces.
    for (auto& other : gMtl.surfaces) {
        if (&other != &s && other.active && other.colorTex &&
            gMtl.frameCounter > other.lastUsedFrame + 90u) {
            other.active = false;
            other.colorTex = nil;
            other.depthTex = nil;
        }
    }

    MTLTextureDescriptor* cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                  width:tw
                                                                                 height:th
                                                                              mipmapped:NO];
    cd.storageMode = MTLStorageModePrivate;
    cd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    s.colorTex = [gMtl.device newTextureWithDescriptor:cd];
    if (!s.colorTex) return false;

    if (needDepth) {
        MTLTextureDescriptor* dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                                                      width:tw
                                                                                     height:th
                                                                                  mipmapped:NO];
        // Apple Silicon TBDR: MTLStorageModeMemoryless = ZERO bytes of physical RAM!
        dd.storageMode = (gMtl.cfg.memoryless_depth != 0) ? MTLStorageModeMemoryless : MTLStorageModePrivate;
        dd.usage = MTLTextureUsageRenderTarget;
        s.depthTex = [gMtl.device newTextureWithDescriptor:dd];
    } else {
        // Painter's order without PGXP Z-buffer: omitting depth halves TBDR tile memory!
        s.depthTex = nil;
    }

    s.texW = tw;
    s.texH = th;
    s.format = fmt;
    s.pendingClear = true;
    s.clearColor = MTLClearColorMake(0, 0, 0, 0);
    s.maskKnownZero = true;
    return true;
}

// Forward declaration used when growing an active surface or resolving hazards
static void EncodeBatchesToCommandBuffer(id<MTLCommandBuffer> cmd);

// Find or create a compact MetalVramSurface covering [x0..x0+w, y0..y0+h]
static int AcquireSurfaceForRect(uint32_t x0, uint32_t y0, uint32_t w, uint32_t h) {
    x0 = std::min(x0, kVramW - 1u);
    y0 = std::min(y0, kVramH - 1u);
    w = std::max(1u, std::min(w, kVramW - x0));
    h = std::max(1u, std::min(h, kVramH - y0));

    // 1. Exact/containing active surface hit (prefer most recently used)
    int hit = -1;
    uint64_t bestFrame = 0;
    for (int i = 0; i < (int)kMaxSurfaces; ++i) {
        auto& s = gMtl.surfaces[i];
        if (!s.active) continue;
        if (s.vramX <= x0 && s.vramY <= y0 &&
            (s.vramX + s.vramW) >= (x0 + w) && (s.vramY + s.vramH) >= (y0 + h)) {
            if (hit < 0 || s.lastUsedFrame >= bestFrame) {
                hit = i;
                bestFrame = s.lastUsedFrame;
            }
        }
    }
    if (hit >= 0) {
        auto& s = gMtl.surfaces[hit];
        AllocateSurfaceTextures(s);
        s.lastUsedFrame = gMtl.frameCounter;
        return hit;
    }

    // 2. If a single smaller active surface is contained inside the new draw area
    //    (e.g. a small HUD/scissor drew first before the full framebuffer area),
    //    grow it in place and preserve its rendered pixels. Never merge multiple
    //    disjoint double-buffered surfaces into a giant >640px wide VRAM texture!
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
        {
            id<MTLTexture> oldTex = s.colorTex;
            const uint32_t oldX = s.vramX, oldY = s.vramY, oldW = s.vramW, oldH = s.vramH;
            const uint32_t oldTexW = s.texW, oldTexH = s.texH;
            const bool hadPixels = (oldTex != nil && !s.pendingClear);

            if (!gMtl.batches.empty() && gMtl.queue) {
                id<MTLCommandBuffer> flushCmd = [gMtl.queue commandBuffer];
                EncodeBatchesToCommandBuffer(flushCmd);
                [flushCmd commit];
            }

            s.vramX = x0;
            s.vramY = y0;
            s.vramW = w;
            s.vramH = h;
            s.colorTex = nil;
            s.depthTex = nil;
            s.lastUsedFrame = gMtl.frameCounter;
            AllocateSurfaceTextures(s);

            if (hadPixels && s.colorTex && gMtl.queue && s.format == oldTex.pixelFormat) {
                const float sx = float(s.texW) / float(s.vramW);
                const float sy = float(s.texH) / float(s.vramH);
                const uint32_t dstOx = uint32_t((oldX - s.vramX) * sx);
                const uint32_t dstOy = uint32_t((oldY - s.vramY) * sy);
                const uint32_t cw = std::min(oldTexW, s.texW - std::min(s.texW, dstOx));
                const uint32_t ch = std::min(oldTexH, s.texH - std::min(s.texH, dstOy));
                if (cw > 0 && ch > 0) {
                    id<MTLCommandBuffer> cmd = [gMtl.queue commandBuffer];
                    MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
                    rp.colorAttachments[0].texture = s.colorTex;
                    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
                    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                    id<MTLRenderCommandEncoder> ce = [cmd renderCommandEncoderWithDescriptor:rp];
                    [ce endEncoding];

                    id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
                    [blit copyFromTexture:oldTex sourceSlice:0 sourceLevel:0
                             sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(cw, ch, 1)
                                toTexture:s.colorTex destinationSlice:0 destinationLevel:0
                        destinationOrigin:MTLOriginMake(dstOx, dstOy, 0)];
                    [blit endEncoding];
                    [cmd commit];
                    s.pendingClear = false;
                }
            }
            return i;
        }
    }

    // 3. Pick a free or least-recently-used slot with exact non-colliding bounds
    //    (avoid rounding y0 down across 32px boundaries, which would cause
    //     double-buffered PS1 framebuffers like [0..240) and [240..480) to collide).
    int pick = 0;
    uint64_t oldest = UINT64_MAX;
    for (int i = 0; i < (int)kMaxSurfaces; ++i) {
        if (!gMtl.surfaces[i].active) { pick = i; break; }
        if (gMtl.surfaces[i].lastUsedFrame < oldest) {
            oldest = gMtl.surfaces[i].lastUsedFrame;
            pick = i;
        }
    }

    auto& s = gMtl.surfaces[pick];
    s.active = true;
    s.vramX = x0;
    s.vramY = y0;
    s.vramW = w;
    s.vramH = h;
    s.lastUsedFrame = gMtl.frameCounter;
    s.hiResDirtyForCpu = false;
    s.drawOrderCounter = 0;
    AllocateSurfaceTextures(s);
    return pick;
}

static int FindSurfaceContainingRect(uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    int best = -1;
    uint64_t bestFrame = 0;
    for (int i = 0; i < (int)kMaxSurfaces; ++i) {
        const auto& s = gMtl.surfaces[i];
        if (!s.active || !s.colorTex) continue;
        if (s.vramX <= x && s.vramY <= y &&
            (s.vramX + s.vramW) >= (x + w) && (s.vramY + s.vramH) >= (y + h)) {
            if (best < 0 || s.lastUsedFrame >= bestFrame) {
                best = i;
                bestFrame = s.lastUsedFrame;
            }
        }
    }
    return best;
}

static int FindSurfaceOverlappingRect(uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    int best = -1;
    uint64_t bestArea = 0;
    uint64_t bestFrame = 0;
    for (int i = 0; i < (int)kMaxSurfaces; ++i) {
        const auto& s = gMtl.surfaces[i];
        if (!s.active || !s.colorTex) continue;
        const uint32_t ix0 = std::max(x, s.vramX);
        const uint32_t iy0 = std::max(y, s.vramY);
        const uint32_t ix1 = std::min(x + w, s.vramX + s.vramW);
        const uint32_t iy1 = std::min(y + h, s.vramY + s.vramH);
        if (ix1 > ix0 && iy1 > iy0) {
            const uint64_t area = uint64_t(ix1 - ix0) * uint64_t(iy1 - iy0);
            if (best < 0 || area > bestArea || (area == bestArea && s.lastUsedFrame >= bestFrame)) {
                best = i;
                bestArea = area;
                bestFrame = s.lastUsedFrame;
            }
        }
    }
    return best;
}

// Lot 30: Fast CLUT 16-entry chunk classification (detects zero & STP=1 bits on CPU)
static uint8_t ClassifyClutRange(uint16_t clutX, uint16_t clutY, uint32_t count) {
    if (!gMtl.vramCpuPtr) return 0x03;
    const uint32_t row = clutY & 511u;
    const uint32_t chunk0 = (clutX & 1023u) >> 4;
    const uint32_t chunks = std::min(64u, (count + 15u) >> 4);
    uint8_t flags = 0;
    for (uint32_t c = 0; c < chunks; ++c) {
        const uint32_t idx = (chunk0 + c) & 63u;
        if (!gMtl.clutRowValid[row][idx]) {
            uint8_t f = 0;
            const uint16_t* ptr = gMtl.vramCpuPtr + row * kVramW + idx * 16u;
            for (uint32_t k = 0; k < 16u; ++k) {
                uint16_t px = ptr[k];
                if (px == 0) f |= 0x01;
                else if (px & 0x8000u) f |= 0x02;
            }
            gMtl.clutRowFlags[row][idx] = f;
            gMtl.clutRowValid[row][idx] = true;
        }
        flags |= gMtl.clutRowFlags[row][idx];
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

// ============================================================================
// Flush Queued Batches to Metal Command Buffer
// ============================================================================

static void ResetBatchVramReadBounds() {
    gMtl.batchReadsVram = false;
    gMtl.batchReadTiles[0] = 0;
    gMtl.batchReadTiles[1] = 0;
    gMtl.batchReadTiles[2] = 0;
    gMtl.batchReadTiles[3] = 0;
}

// Mark exact 64x32 VRAM tiles (16x16 grid = 256 tiles) sampled by pending batches
static void ExpandBatchVramReadRect(uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    if (!w || !h) return;
    gMtl.batchReadsVram = true;
    const uint32_t txCount = std::min(16u, ((x & 63u) + w + 63u) >> 6);
    const uint32_t tyCount = std::min(16u, ((y & 31u) + h + 31u) >> 5);
    const uint32_t tx0 = (x & 1023u) >> 6;
    const uint32_t ty0 = (y & 511u) >> 5;
    uint16_t rowMask = 0;
    for (uint32_t dx = 0; dx < txCount; ++dx) {
        rowMask |= uint16_t(1u << ((tx0 + dx) & 15u));
    }
    for (uint32_t dy = 0; dy < tyCount; ++dy) {
        const uint32_t ty = (ty0 + dy) & 15u;
        gMtl.batchReadTiles[ty >> 2] |= (uint64_t(rowMask) << ((ty & 3u) * 16u));
    }
}

static bool BatchReadTilesOverlap(uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    if (!gMtl.batchReadsVram || !w || !h) return false;
    const uint32_t txCount = std::min(16u, ((x & 63u) + w + 63u) >> 6);
    const uint32_t tyCount = std::min(16u, ((y & 31u) + h + 31u) >> 5);
    const uint32_t tx0 = (x & 1023u) >> 6;
    const uint32_t ty0 = (y & 511u) >> 5;
    uint16_t rowMask = 0;
    for (uint32_t dx = 0; dx < txCount; ++dx) {
        rowMask |= uint16_t(1u << ((tx0 + dx) & 15u));
    }
    for (uint32_t dy = 0; dy < tyCount; ++dy) {
        const uint32_t ty = (ty0 + dy) & 15u;
        const uint64_t bits = uint64_t(rowMask) << ((ty & 3u) * 16u);
        if ((gMtl.batchReadTiles[ty >> 2] & bits) != 0u) return true;
    }
    return false;
}

static void SyncVram16IfNeeded() {
    if (!gMtl.vramZeroCopy && gMtl.vramUploadedThisFrame && gMtl.vram16Tex && gMtl.vramCpuPtr) {
        [gMtl.vram16Tex replaceRegion:MTLRegionMake2D(0, 0, kVramW, kVramH)
                          mipmapLevel:0
                            withBytes:gMtl.vramCpuPtr
                          bytesPerRow:kVramW * sizeof(uint16_t)];
        gMtl.vramUploadedThisFrame = false;
    }
}

static void FlushPendingBatchesIfVramOverlap(uint16_t x, uint16_t y, uint16_t w, uint16_t h) {
    if (gMtl.batches.empty() || !gMtl.batchReadsVram || !gMtl.queue || !w || !h) return;
    if (!BatchReadTilesOverlap(x, y, w, h)) return;

    id<MTLCommandBuffer> flushCmd = [gMtl.queue commandBuffer];
    EncodeBatchesToCommandBuffer(flushCmd);
    const double t0 = NowMs();
    [flushCmd commit];
    [flushCmd waitUntilCompleted];
    gMtl.lastGpuWaitMs += (NowMs() - t0);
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
    ResetBatchVramReadBounds();
}

static void EncodeBatchesToCommandBuffer(id<MTLCommandBuffer> cmd) {
    SyncVram16IfNeeded();
    if (gMtl.batches.empty()) return;

    id<MTLBuffer> vbuf = gMtl.vertexRing[gMtl.ringIndex];
    int activeSurface = -1;
    bool activeHasDepth = false;
    id<MTLRenderCommandEncoder> enc = nil;
    id<MTLRenderPipelineState> boundPso = nil;
    id<MTLTexture> boundHdTex = nil;
    id<MTLTexture> boundFbTex = nil;
    bool hasBoundScissor = false;
    MTLScissorRect boundScissor{ 0, 0, 0, 0 };
    bool hasBoundUniforms = false;
    PSXDrawUniforms boundUniforms{};

    auto closeEncoder = [&]() {
        if (enc) {
            [enc endEncoding];
            enc = nil;
            boundPso = nil;
            boundHdTex = nil;
            boundFbTex = nil;
            hasBoundScissor = false;
            hasBoundUniforms = false;
            activeSurface = -1;
            activeHasDepth = false;
        }
    };

    for (const auto& b : gMtl.batches) {
        if (b.surfaceIndex < 0 || b.surfaceIndex >= (int)kMaxSurfaces) continue;
        MetalVramSurface& surf = gMtl.surfaces[b.surfaceIndex];
        if (!surf.colorTex) continue;
        const bool surfHasDepth = (surf.depthTex != nil && gMtl.cfg.pgxp_depth_buffer != 0);

        if (activeSurface != b.surfaceIndex || activeHasDepth != surfHasDepth || !enc) {
            closeEncoder();
            MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = surf.colorTex;
            rp.colorAttachments[0].loadAction = surf.pendingClear ? MTLLoadActionClear : MTLLoadActionLoad;
            rp.colorAttachments[0].clearColor = surf.clearColor;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            surf.pendingClear = false;

            if (surfHasDepth) {
                // Depth is ALWAYS cleared and MTLStoreActionDontCare on TBDR (0 DRAM depth traffic!)
                rp.depthAttachment.texture = surf.depthTex;
                rp.depthAttachment.loadAction = MTLLoadActionClear;
                rp.depthAttachment.clearDepth = 1.0;
                rp.depthAttachment.storeAction = MTLStoreActionDontCare;
            }

            enc = [cmd renderCommandEncoderWithDescriptor:rp];
            if (surfHasDepth) {
                [enc setDepthStencilState:gMtl.depthLessEqualWrite];
            }
            [enc setVertexBuffer:vbuf offset:0 atIndex:0];
            [enc setFragmentTexture:gMtl.vram16Tex atIndex:0];
            [enc setFragmentSamplerState:gMtl.linearSampler atIndex:0];
            activeSurface = b.surfaceIndex;
            activeHasDepth = surfHasDepth;
            gMtl.frameRenderPasses++;
        }

        id<MTLRenderPipelineState> pso = GetOrBuildRenderPSO(b.psoKey, b.fragPath, activeHasDepth, surf.format);
        if (!pso) continue;
        if (pso != boundPso) {
            [enc setRenderPipelineState:pso];
            boundPso = pso;
        }

        // Exact PS1 Draw Area Scissor mapped into high-res surface pixels
        const float sx = float(surf.texW) / float(surf.vramW);
        const float sy = float(surf.texH) / float(surf.vramH);
        const int rx0 = std::max(0, int(std::floor((float(b.clipX0) - float(surf.vramX)) * sx)));
        const int ry0 = std::max(0, int(std::floor((float(b.clipY0) - float(surf.vramY)) * sy)));
        const int rx1 = std::min((int)surf.texW, int(std::ceil((float(b.clipX1 + 1) - float(surf.vramX)) * sx)));
        const int ry1 = std::min((int)surf.texH, int(std::ceil((float(b.clipY1 + 1) - float(surf.vramY)) * sy)));
        if (rx1 <= rx0 || ry1 <= ry0) continue;

        MTLScissorRect sc{ (NSUInteger)rx0, (NSUInteger)ry0, (NSUInteger)(rx1 - rx0), (NSUInteger)(ry1 - ry0) };
        if (!hasBoundScissor || sc.x != boundScissor.x || sc.y != boundScissor.y ||
            sc.width != boundScissor.width || sc.height != boundScissor.height) {
            [enc setScissorRect:sc];
            boundScissor = sc;
            hasBoundScissor = true;
        }

        if (!hasBoundUniforms || std::memcmp(&b.uniforms, &boundUniforms, sizeof(boundUniforms)) != 0) {
            [enc setVertexBytes:&b.uniforms length:sizeof(b.uniforms) atIndex:1];
            [enc setFragmentBytes:&b.uniforms length:sizeof(b.uniforms) atIndex:1];
            boundUniforms = b.uniforms;
            hasBoundUniforms = true;
        }

        id<MTLTexture> hdTex = (b.hdImage && b.hdImage->texture) ? b.hdImage->texture : gMtl.dummyTex;
        id<MTLTexture> fbTex = (b.feedbackSurfaceIndex >= 0 && gMtl.surfaces[b.feedbackSurfaceIndex].colorTex)
                                   ? gMtl.surfaces[b.feedbackSurfaceIndex].colorTex
                                   : gMtl.dummyTex;
        if (hdTex != boundHdTex) {
            [enc setFragmentTexture:hdTex atIndex:1];
            boundHdTex = hdTex;
        }
        if (fbTex != boundFbTex) {
            [enc setFragmentTexture:fbTex atIndex:2];
            boundFbTex = fbTex;
        }

        const MTLPrimitiveType pt = (b.primitiveType == 1u) ? MTLPrimitiveTypeLine : MTLPrimitiveTypeTriangle;
        [enc drawPrimitives:pt vertexStart:b.firstVertex vertexCount:b.vertexCount];
        gMtl.frameDrawCalls++;
        surf.hiResDirtyForCpu = true;
    }

    closeEncoder();
    ReleaseBatchResources();
}

// ============================================================================
// Resolve High-Res Surface Rect back into 1024x512 R16Uint VRAM (Readbacks)
// ============================================================================

static void ResolveHiResToVram16(uint16_t x, uint16_t y, uint16_t w, uint16_t h) {
    int surfIdx = FindSurfaceOverlappingRect(x, y, w, h);
    if (surfIdx < 0) {
        gMtl.totalReadbacksSkipped++;
        return;
    }
    MetalVramSurface& s = gMtl.surfaces[surfIdx];
    bool pendingForSurf = false;
    for (const auto& b : gMtl.batches) {
        if (b.surfaceIndex == surfIdx) { pendingForSurf = true; break; }
    }
    if (!s.hiResDirtyForCpu && !pendingForSurf) {
        gMtl.totalReadbacksSkipped++;
        return;
    }

    id<MTLCommandBuffer> cmd = [gMtl.queue commandBuffer];
    EncodeBatchesToCommandBuffer(cmd);

    if (gMtl.resolveToVram16Pso && s.colorTex && gMtl.vram16Tex) {
        PSXVramOpParams p{};
        p.src_rect = { x, y, w, h };
        p.surface_rect = { float(s.vramX), float(s.vramY), float(s.vramW), float(s.vramH) };
        id<MTLComputeCommandEncoder> ce = [cmd computeCommandEncoder];
        [ce setComputePipelineState:gMtl.resolveToVram16Pso];
        [ce setTexture:s.colorTex atIndex:0];
        [ce setTexture:gMtl.vram16Tex atIndex:1];
        [ce setBytes:&p length:sizeof(p) atIndex:0];
        [ce dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce endEncoding];
    }

    const double t0 = NowMs();
    [cmd commit];
    [cmd waitUntilCompleted];
    gMtl.lastGpuWaitMs += (NowMs() - t0);

    if (!gMtl.vramZeroCopy && gMtl.vramCpuPtr && gMtl.vram16Tex) {
        [gMtl.vram16Tex getBytes:gMtl.vramCpuPtr + y * kVramW + x
                     bytesPerRow:kVramW * sizeof(uint16_t)
                      fromRegion:MTLRegionMake2D(x, y, w, h)
                     mipmapLevel:0];
    }
    s.hiResDirtyForCpu = false;
    InvalidateClutRect(x, y, w, h);
}

// ============================================================================
// Push Primitive Core Helper (Triangles, Quads, Sprites, Lines)
// ============================================================================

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
    bool isVramUpload = false)
{
    if (!gMtl.open || !gMtl.vertexRing[gMtl.ringIndex]) return;
    if (gMtl.clipX1 < gMtl.clipX0 || gMtl.clipY1 < gMtl.clipY0) return;

    const uint32_t cw = uint32_t(gMtl.clipX1 - gMtl.clipX0 + 1);
    const uint32_t ch = uint32_t(gMtl.clipY1 - gMtl.clipY0 + 1);
    int surfIdx = AcquireSurfaceForRect(gMtl.clipX0, gMtl.clipY0, cw, ch);
    MetalVramSurface& surf = gMtl.surfaces[surfIdx];

    if (gMtl.vertexRingCursor + vcount > kMaxVerticesPerFrame) {
        // Overflow safety: flush mid-frame cleanly
        id<MTLCommandBuffer> flushCmd = [gMtl.queue commandBuffer];
        EncodeBatchesToCommandBuffer(flushCmd);
        [flushCmd commit];
        [flushCmd waitUntilCompleted];
        gMtl.vertexRingCursor = 0;
    }

    const bool textured = (texBlendMode != 0u);
    const bool semiTrans = (blendMode >= 0);

    // Lot 30: Provable no-op mask_test skip if surface mask bits are known zero!
    bool effMaskTest = maskTest && !surf.maskKnownZero;
    if (setMask) {
        surf.maskKnownZero = false;
    }

    // Check HD texture replacement via Beetle's shared rhi_tt.c tracker
    MetalHdImage* hdImg = nullptr;
    PSXDrawUniforms u{};
    u.surface_rect = { float(surf.vramX), float(surf.vramY), float(surf.vramW), float(surf.vramH) };
    u.scale_params = {
        float(surf.texW) / float(surf.vramW),
        float(surf.texH) / float(surf.vramH),
        float(gMtl.cfg.dither_mode),
        float(gMtl.cfg.texture_filter),
    };
    const float wideRatio = (gMtl.cfg.widescreen_hack != 0) ? (16.0f / 9.0f) / (4.0f / 3.0f) : 1.0f;
    u.extra_params = {
        wideRatio,
        float(surf.vramX) + float(surf.vramW) * 0.5f,
        (gMtl.cfg.pgxp_mode != NEO_PS1_PGXP_OFF && gMtl.cfg.pgxp_perspective_tex != 0) ? 1.0f : 0.0f,
        (gMtl.cfg.hdr_enabled != 0) ? 1.0f : 0.0f,
    };

#ifdef TEXTURE_DUMPING_ENABLED
    if (textured && !isVramUpload && gMtl.texTracker && (gMtl.cfg.hd_textures_enabled || gMtl.cfg.hd_dump_enabled)) {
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
            }
        }
    }
#endif

    // Check high-res framebuffer feedback (e.g. sampling a previously rendered surface in 15bpp)
    int fbSurfaceIdx = -1;
    if (textured && !hdImg && !isVramUpload && depthShift == 0) {
        const uint32_t sw = std::max(1u, uint32_t(maxU - minU + 1));
        const uint32_t sh = std::max(1u, uint32_t(maxV - minV + 1));
        int candidate = FindSurfaceContainingRect(pageX + minU, pageY + minV, sw, sh);
        if (candidate >= 0 && candidate != surfIdx) {
            fbSurfaceIdx = candidate;
            const auto& fs = gMtl.surfaces[candidate];
            u.fb_src_rect = { float(fs.vramX), float(fs.vramY), float(fs.vramW), float(fs.vramH) };
        }
    }

    // Track sampled 16-bit VRAM region so subsequent CPU->VRAM writes flush pending reads first
    if (textured && !hdImg && fbSurfaceIdx < 0) {
        const uint32_t shift = (depthShift == 2) ? 2u : ((depthShift == 1) ? 1u : 0u);
        const uint32_t u0 = minU >> shift;
        const uint32_t u1 = (maxU >> shift) + 1u;
        const uint32_t v0 = minV;
        const uint32_t v1 = maxV + 1u;
        ExpandBatchVramReadRect(pageX + u0, pageY + v0,
                                std::max(1u, u1 - u0), std::max(1u, v1 - v0));
        if (depthShift == 2 || depthShift == 1) {
            ExpandBatchVramReadRect(clutX, clutY, (depthShift == 2) ? 16u : 256u, 1u);
        }
    }

    // Lot 30 Early-Z / HSR & Punch-Through classification:
    //   kFragEarlyZ:       opaque without mask_test/semi_trans & provably zero discard -> FULL HSR!
    //   kFragPunchThrough: opaque with possible discard / HD / fb-feedback, NO [[color(0)]] -> zero fb-fetch stall!
    //   kFragProgrammable: mask_test or semi_trans ONLY -> on-chip tile memory [[color(0)]] single-pass blending!
    uint8_t fragPath = kFragProgrammable;
    if (!effMaskTest && !semiTrans) {
        bool canEarlyZ = false;
        if (!hdImg && fbSurfaceIdx < 0) {
            if (!textured || isVramUpload) {
                canEarlyZ = true;
                if (isVramUpload) surf.maskKnownZero = false;
            } else if (depthShift == 2 || depthShift == 1) {
                uint8_t cf = ClassifyClutRange(clutX, clutY, (depthShift == 2) ? 16u : 256u);
                if ((cf & 0x01) == 0) canEarlyZ = true;
                if ((cf & 0x02) != 0) surf.maskKnownZero = false;
            } else {
                surf.maskKnownZero = false;
            }
        } else if (textured) {
            surf.maskKnownZero = false;
        }
        fragPath = canEarlyZ ? kFragEarlyZ : kFragPunchThrough;
    } else if (textured) {
        surf.maskKnownZero = false;
    }

    const bool effDither = dither && (gMtl.cfg.dither_mode != NEO_PS1_DITHER_OFF);
    uint32_t psoKey = 0;
    if (textured)           psoKey |= (1u << 0);
    if (effMaskTest)        psoKey |= (1u << 1);
    if (semiTrans)          psoKey |= (1u << 2);
    if (effDither)          psoKey |= (1u << 3);
    if (hdImg != nullptr)   psoKey |= (1u << 4);
    if (fbSurfaceIdx >= 0)  psoKey |= (1u << 5);

    const uint32_t flags =
        (uint32_t(depthShift & 3u)) |
        (uint32_t(texBlendMode & 3u) << 2) |
        (uint32_t((blendMode >= 0 ? (blendMode + 1) : 0) & 7u) << 4) |
        (effDither ? (1u << 7) : 0u) |
        (effMaskTest ? (1u << 8) : 0u) |
        (setMask ? (1u << 9) : 0u) |
        (hdImg ? (1u << 10) : 0u) |
        (isSprite ? (1u << 11) : 0u) |
        ((fbSurfaceIdx >= 0) ? (1u << 12) : 0u) |
        (isVramUpload ? (1u << 13) : 0u);

    const uint32_t twPacked =
        uint32_t(gMtl.twMaskX) |
        (uint32_t(gMtl.twMaskY) << 8) |
        (uint32_t(gMtl.twOrX) << 16) |
        (uint32_t(gMtl.twOrY) << 24);

    PSXMetalVertex* dst = reinterpret_cast<PSXMetalVertex*>(gMtl.vertexRing[gMtl.ringIndex].contents) + gMtl.vertexRingCursor;
    const float zDepth = 1.0f - std::min(0.9999f, float(++surf.drawOrderCounter) / 65536.0f);
    for (uint32_t i = 0; i < vcount; ++i) {
        dst[i] = verts[i];
        dst[i].pos.x += float(gMtl.drawOffX);
        dst[i].pos.y += float(gMtl.drawOffY);
        dst[i].pos.z = zDepth;
        dst[i].uv_limits = { uint32_t(minU) | (uint32_t(maxU) << 16),
                             uint32_t(minV) | (uint32_t(maxV) << 16) };
        dst[i].tex_meta = {
            uint32_t(pageX) | (uint32_t(pageY) << 16),
            uint32_t(clutX) | (uint32_t(clutY) << 16),
            twPacked,
            flags,
        };
    }

    // Coalesce consecutive compatible batches to slash draw calls on Apple Silicon!
    bool merged = false;
    if (!gMtl.batches.empty() && !hdImg && fbSurfaceIdx < 0) {
        auto& prev = gMtl.batches.back();
        if (prev.surfaceIndex == surfIdx &&
            prev.psoKey == psoKey &&
            prev.fragPath == fragPath &&
            prev.primitiveType == primType &&
            prev.hdImage == nullptr &&
            prev.feedbackSurfaceIndex < 0 &&
            prev.clipX0 == gMtl.clipX0 && prev.clipY0 == gMtl.clipY0 &&
            prev.clipX1 == gMtl.clipX1 && prev.clipY1 == gMtl.clipY1 &&
            (prev.firstVertex + prev.vertexCount) == gMtl.vertexRingCursor) {
            prev.vertexCount += vcount;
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
        batch.psoKey = psoKey;
        batch.fragPath = fragPath;
        batch.surfaceIndex = surfIdx;
        batch.feedbackSurfaceIndex = fbSurfaceIdx;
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
    // Only blit into already-active high-res draw surfaces (never allocate new surfaces for atlas uploads).
    bool anyOverlap = false;
    for (int i = 0; i < (int)kMaxSurfaces; ++i) {
        const auto& s = gMtl.surfaces[i];
        if (!s.active || !s.colorTex) continue;
        if (x < (s.vramX + s.vramW) && (uint32_t(x) + w) > s.vramX &&
            y < (s.vramY + s.vramH) && (uint32_t(y) + h) > s.vramY) {
            anyOverlap = true;
            break;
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
        const uint32_t ix0 = std::max<uint32_t>(x, s.vramX);
        const uint32_t iy0 = std::max<uint32_t>(y, s.vramY);
        const uint32_t ix1 = std::min<uint32_t>(std::min<uint32_t>(kVramW, uint32_t(x) + w), s.vramX + s.vramW);
        const uint32_t iy1 = std::min<uint32_t>(std::min<uint32_t>(kVramH, uint32_t(y) + h), s.vramY + s.vramH);
        if (ix1 <= ix0 || iy1 <= iy0) continue;

        gMtl.clipX0 = (uint16_t)ix0;
        gMtl.clipY0 = (uint16_t)iy0;
        gMtl.clipX1 = (uint16_t)(ix1 - 1u);
        gMtl.clipY1 = (uint16_t)(iy1 - 1u);

        // Tile in <=256x256 chunks so 8-bit texture-window masking in read_vram_texel_raw16 never wraps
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
                                maskTest, setMask, true, true /* isVramUpload */);
            }
        }
    }

    gMtl.clipX0 = savedX0; gMtl.clipY0 = savedY0; gMtl.clipX1 = savedX1; gMtl.clipY1 = savedY1;
    gMtl.drawOffX = savedOX; gMtl.drawOffY = savedOY;
    gMtl.twMaskX = savedTwMX; gMtl.twMaskY = savedTwMY; gMtl.twOrX = savedTwOX; gMtl.twOrY = savedTwOY;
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
    const double now = NowMs();
    std::lock_guard<std::mutex> lock(gMtl.metricsMutex);
    if (gMtl.winStartMs == 0) gMtl.winStartMs = (uint64_t)now;

    // Strictly separate:
    //  - winNativeFrames: unique visible PS1 GPU frames actually rendered/mutated
    //  - winDuplicatedFrames: genuine core-progressed frames with unchanged GPU output
    //  - winPresentedFrames: actual CAMetalDrawable presentations (never presentation-only inflation!)
    //  - winInterpolatedFrames: synthetic optical-flow frames emitted by FI
    //  - emulation_speed_pct: driven strictly by completed retro_run() core frames (winCoreFrames)
    if (coreProgressedFrame) {
        if (coreMutatedVisibleFrame) gMtl.winNativeFrames++;
        else gMtl.winDuplicatedFrames++;
    }
    gMtl.winPresentedFrames += pStats.presentedCount;
    if (pStats.emittedInterpolatedFrame) {
        gMtl.winInterpolatedFrames++;
        gMtl.winPresentedFrames++;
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
    m.fi_active = pStats.fiActive ? 1 : 0;
    m.hdr_active = pStats.hdrActive ? 1 : 0;
    std::strncpy(m.fi_status, pStats.fiStatus, sizeof(m.fi_status) - 1);
    if (gMtl.device && gMtl.device.name) {
        std::strncpy(m.gpu_name, gMtl.device.name.UTF8String, sizeof(m.gpu_name) - 1);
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
            std::fprintf(gMtl.logFile,
                "[rb-perf] engine=BeetleMetalCore backend=metal native_fps=%.1f presented_fps=%.1f "
                "dup_fps=%.1f interp_fps=%.1f core_fps=%.1f speed=%.1f%% "
                "p50=%.2f p95=%.2f p99=%.2f cpu_ms=%.2f gpu_ms=%.2f wait_ms=%.2f "
                "passes=%u draws=%u rb=%u rb_skip=%u pso=%u ram_mb=%.1f thermal=%u "
                "int=%ux%u out=%ux%u jit=%u mfx=%u fi=%s\n",
                m.native_fps, m.presented_fps, m.duplicated_fps, m.interpolated_fps,
                float(double(coreFrames) / elapsedSec),
                m.emulation_speed_pct, m.frametime_p50_ms, m.frametime_p95_ms, m.frametime_p99_ms,
                m.cpu_ms, m.gpu_ms, m.gpu_wait_ms,
                m.render_passes_per_frame, m.draw_calls_per_frame,
                m.vram_readbacks_total, m.vram_readbacks_skipped,
                m.pso_cached_count, m.resident_memory_mb, m.thermal_state,
                m.internal_width, m.internal_height, m.output_width, m.output_height,
                m.jit_active, m.metalfx_spatial_active, m.fi_status);
            std::fflush(gMtl.logFile);
        }

        gMtl.winStartMs = (uint64_t)now;
        gMtl.winCoreFrames = 0;
        gMtl.winNativeFrames = 0;
        gMtl.winPresentedFrames = 0;
        gMtl.winDuplicatedFrames = 0;
        gMtl.winInterpolatedFrames = 0;
    }
}

static bool EnsureMetalInitialized() {
    if (gMtl.initialized) return true;

    if (!gMtl.configApplied) {
        InitDefaultConfig(gMtl.cfg);
    }
    gMtl.device = MTLCreateSystemDefaultDevice();
    if (!gMtl.device) return false;
    gMtl.queue = [gMtl.device newCommandQueue];
    if (!gMtl.queue) return false;
    gMtl.library = LoadCoreMetallib(gMtl.device);
    if (!gMtl.library) return false;

    OpenBinaryArchive();

    gMtl.inflightSem = dispatch_semaphore_create(kMaxInFlight);
    gMtl.renderPsos = [NSMutableDictionary dictionary];

    // Zero-copy UMA 1024x512 R16Uint VRAM texture backed by shared MTLBuffer
    const size_t vramBytes = kVramW * kVramH * sizeof(uint16_t);
    gMtl.vramSharedBuf = [gMtl.device newBufferWithLength:vramBytes options:MTLResourceStorageModeShared];
    if (!gMtl.vramSharedBuf) return false;
    gMtl.vramCpuPtr = reinterpret_cast<uint16_t*>(gMtl.vramSharedBuf.contents);
    std::memset(gMtl.vramCpuPtr, 0, vramBytes);

    MTLTextureDescriptor* vd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Uint
                                                                                  width:kVramW
                                                                                 height:kVramH
                                                                              mipmapped:NO];
    vd.storageMode = MTLStorageModeShared;
    vd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    gMtl.vram16Tex = [gMtl.vramSharedBuf newTextureWithDescriptor:vd offset:0 bytesPerRow:kVramW * sizeof(uint16_t)];
    if (gMtl.vram16Tex) {
        gMtl.vramZeroCopy = true;
    } else {
        gMtl.vram16Tex = [gMtl.device newTextureWithDescriptor:vd];
        gMtl.vramZeroCopy = false;
    }

    // Triple-buffered persistent shared vertex ring
    const size_t ringBytes = kMaxVerticesPerFrame * sizeof(PSXMetalVertex);
    for (uint32_t i = 0; i < kMaxInFlight; ++i) {
        gMtl.vertexRing[i] = [gMtl.device newBufferWithLength:ringBytes options:MTLResourceStorageModeShared];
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

    // Depth stencil states (PS1 painter's order uses Always + write; PGXP Z-buffer uses LessEqual)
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

    // Presentation engine
    gMtl.presenter = std::make_unique<BeetleMetal::MetalPresenter>(gMtl.device, gMtl.library, gMtl.binaryArchive);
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
    gMtl.displayEnabled = false; // PS1 GPU reset state is DisplayOff=true until GP1(03h) enables display
    gMtl.fieldOdd = false;
    gMtl.frameMutated = false;
    gMtl.scanoutValid = false;
    gMtl.frameSlotAcquired = false;
    gMtl.open = true;
    gMtl.frameCounter = 0;
    gMtl.totalReadbacks = 0;
    gMtl.totalReadbacksSkipped = 0;
    if (gMtl.vramCpuPtr) {
        std::memset(gMtl.vramCpuPtr, 0, kVramW * kVramH * sizeof(uint16_t));
        gMtl.vramUploadedThisFrame = !gMtl.vramZeroCopy;
    }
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
        gMtl.lastGpuMs.store(0.0, std::memory_order_relaxed);
        gMtl.latestMetrics = NeoBeetleMetalMetrics{};
    }
    std::memset(gMtl.clutRowValid, 0, sizeof(gMtl.clutRowValid));
    ResetBatchVramReadBounds();
    gMtl.batches.reserve(1024);
    rhi_metal_refresh_variables();

    if (gMtl.cfg.async_pso) {
        PrewarmCommonPSOsAsync(ActiveSurfaceFormat(), gMtl.cfg.pgxp_depth_buffer != 0);
    }

#ifdef TEXTURE_DUMPING_ENABLED
    if (!gMtl.texTracker) {
        gMtl.defaultHdImg = new MetalHdImage();
        gMtl.defaultHdImg->texture = gMtl.dummyTex;
        gMtl.defaultHdImg->width = 1;
        gMtl.defaultHdImg->height = 1;
        gMtl.defaultHdImg->vramBytes = 4;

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
        ConfigureTextureTrackerLocked();
    }
#endif
    return true;
}

void rhi_metal_close(void) {
    gMtl.open = false;
    ReleaseBatchResources();

    if (gMtl.frameSlotAcquired && gMtl.inflightSem) {
        dispatch_semaphore_signal(gMtl.inflightSem);
        gMtl.frameSlotAcquired = false;
    }

    // Wait for all in-flight command buffers before tearing down surfaces/tracker
    if (gMtl.inflightSem) {
        uint32_t acquired = 0;
        for (uint32_t i = 0; i < kMaxInFlight; ++i) {
            if (dispatch_semaphore_wait(gMtl.inflightSem, dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC)) == 0) {
                acquired++;
            }
        }
        for (uint32_t i = 0; i < acquired; ++i) {
            dispatch_semaphore_signal(gMtl.inflightSem);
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
        s = MetalVramSurface{};
    }
    gMtl.scanoutTex = nil;
    gMtl.scanoutW = 0;
    gMtl.scanoutH = 0;
    gMtl.scanoutFmt = MTLPixelFormatInvalid;
    gMtl.scanoutValid = false;
    gMtl.scanoutSurfIdx = -1;
    gMtl.swUploadTex = nil;
    gMtl.swW = 0;
    gMtl.swH = 0;
    gMtl.copyScratch.clear();
    if (gMtl.vramCpuPtr) {
        std::memset(gMtl.vramCpuPtr, 0, kVramW * kVramH * sizeof(uint16_t));
    }
    if (gMtl.presenter) {
        gMtl.presenter->EvictTransientTargets();
    }
    if (gMtl.logFile) {
        std::fclose(gMtl.logFile);
        gMtl.logFile = nullptr;
    }
}

void rhi_metal_refresh_variables(void) {
    std::lock_guard<std::mutex> lock(gMtl.configMutex);
    psx_gpu_dither_mode = static_cast<enum dither_mode>(gMtl.cfg.dither_mode);
    widescreen_hack = gMtl.cfg.widescreen_hack;
    crop_overscan = (int)gMtl.cfg.crop_overscan;
    psx_gte_overclock = (gMtl.cfg.gte_overclock != 0);
    cd_2x_speedup = std::clamp(gMtl.cfg.cd_speedup, 1u, 8u);
    fast_pal = (gMtl.cfg.fast_pal != 0);
    if (gMtl.presenter) {
        gMtl.presenter->ApplyConfig(gMtl.cfg);
    }
#ifdef TEXTURE_DUMPING_ENABLED
    ConfigureTextureTrackerLocked();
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
    if (!gMtl.frameSlotAcquired) {
        const double t0 = NowMs();
        dispatch_semaphore_wait(gMtl.inflightSem, DISPATCH_TIME_FOREVER);
        gMtl.lastGpuWaitMs = NowMs() - t0;
        gMtl.frameSlotAcquired = true;
    }

    gMtl.ringIndex = (gMtl.ringIndex + 1u) % kMaxInFlight;
    gMtl.vertexRingCursor = 0;
    gMtl.frameMutated = false;
    gMtl.frameDrawCalls = 0;
    gMtl.frameRenderPasses = 0;
    gMtl.frameVramUploads = 0;
    gMtl.frameVramCopies = 0;
    gMtl.fieldOdd = !gMtl.fieldOdd;
    gMtl.frameCounter++;
    ReleaseBatchResources();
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
    gMtl.clipX0 = std::min<uint16_t>(x0, 1023);
    gMtl.clipY0 = std::min<uint16_t>(y0, 511);
    gMtl.clipX1 = std::min<uint16_t>(x1, 1023);
    gMtl.clipY1 = std::min<uint16_t>(y1, 511);
}

void rhi_metal_set_vram_framebuffer_coords(uint32_t xstart, uint32_t ystart) {
    gMtl.dispVramX = xstart & 1023u;
    gMtl.dispVramY = ystart & 511u;
}

void rhi_metal_set_horizontal_display_range(uint16_t x1, uint16_t x2) {
    gMtl.horizStart = x1;
    gMtl.horizEnd = x2;
}

void rhi_metal_set_vertical_display_range(uint16_t y1, uint16_t y2) {
    gMtl.vertStart = y1;
    gMtl.vertEnd = y2;
}

void rhi_metal_set_display_mode(bool depth_24bpp, bool is_pal, bool is_480i, int width_mode) {
    gMtl.disp24bpp = depth_24bpp;
    gMtl.dispPal = is_pal;
    gMtl.disp480i = is_480i;
    gMtl.dispWidthMode = width_mode;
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
    if (!gMtl.open || !gMtl.vramCpuPtr || !vram || !w || !h) return;

    FlushPendingBatchesIfVramOverlap(x, y, w, h);

    // Zero-copy UMA write straight into shared 1024x512 VRAM buffer!
    for (uint32_t dy = 0; dy < h; ++dy) {
        const uint32_t ry = (y + dy) & 511u;
        uint16_t* dstRow = gMtl.vramCpuPtr + ry * kVramW;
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
    gMtl.vramUploadedThisFrame = true;
    gMtl.frameVramUploads++;
    gMtl.frameMutated = true;
    InvalidateClutRect(x, y, w, h);

    // Keep overlapping high-res draw surfaces coherent with direct CPU->VRAM framebuffer writes
    // (BIOS logos, splash screens, 15bpp FMVs, 2D overlays).
    BlitVram16RectToOverlappingSurfaces(x, y, w, h, mask_test, set_mask);

#ifdef TEXTURE_DUMPING_ENABLED
    if (gMtl.texTracker) {
        TTRect r = make_rect(x, y, w, h);
        texture_tracker_upload(gMtl.texTracker, r, gMtl.vramCpuPtr);
    }
#endif
}

bool rhi_metal_read_vram(uint16_t x, uint16_t y, uint16_t w, uint16_t h, uint16_t* vram) {
    if (!gMtl.open || !gMtl.vramCpuPtr || !vram || !w || !h) return false;
    gMtl.totalReadbacks++;
    ResolveHiResToVram16(x, y, w, h);
    for (uint32_t dy = 0; dy < h; ++dy) {
        const uint32_t ry = (y + dy) & 511u;
        const uint16_t* src = gMtl.vramCpuPtr + ry * kVramW;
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
    if (gMtl.texTracker) {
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

    FlushPendingBatchesIfVramOverlap(x, y, w, h);

    const uint16_t r5 = (color >> 3) & 0x1Fu;
    const uint16_t g5 = (color >> 11) & 0x1Fu;
    const uint16_t b5 = (color >> 19) & 0x1Fu;
    const uint16_t fill16 = uint16_t(r5 | (g5 << 5) | (b5 << 10));

    // Update 1x shared UMA VRAM immediately
    if (gMtl.vramCpuPtr) {
        for (uint32_t dy = 0; dy < h; ++dy) {
            const uint32_t ry = (y + dy) & 511u;
            uint16_t* row = gMtl.vramCpuPtr + ry * kVramW;
            for (uint32_t dx = 0; dx < w; ++dx) {
                row[(x + dx) & 1023u] = fill16;
            }
        }
        gMtl.vramUploadedThisFrame = true;
        InvalidateClutRect(x, y, w, h);
    }

#ifdef TEXTURE_DUMPING_ENABLED
    if (gMtl.texTracker) {
        texture_tracker_clearRegion(gMtl.texTracker, make_rect(x, y, w, h), fill16);
    }
#endif

    // TBDR Optimization: apply GP0(02h) ONLY to already-active overlapping high-res surfaces!
    // Never allocate a giant 1024x512 high-res texture for BIOS/VRAM-wide clears (1x VRAM above
    // already holds the filled pixels until actual geometry allocates a tight framebuffer surface).
    const double cr = double(color & 0xFFu) / 255.0;
    const double cg = double((color >> 8) & 0xFFu) / 255.0;
    const double cb = double((color >> 16) & 0xFFu) / 255.0;
    const uint16_t savedX0 = gMtl.clipX0, savedY0 = gMtl.clipY0, savedX1 = gMtl.clipX1, savedY1 = gMtl.clipY1;
    const int16_t savedOX = gMtl.drawOffX, savedOY = gMtl.drawOffY;
    gMtl.frameMutated = true;

    for (int i = 0; i < (int)kMaxSurfaces; ++i) {
        MetalVramSurface& s = gMtl.surfaces[i];
        if (!s.active || !s.colorTex) continue;
        const uint32_t ix0 = std::max<uint32_t>(x, s.vramX);
        const uint32_t iy0 = std::max<uint32_t>(y, s.vramY);
        const uint32_t ix1 = std::min<uint32_t>(std::min<uint32_t>(kVramW, uint32_t(x) + w), s.vramX + s.vramW);
        const uint32_t iy1 = std::min<uint32_t>(std::min<uint32_t>(kVramH, uint32_t(y) + h), s.vramY + s.vramH);
        if (ix1 <= ix0 || iy1 <= iy0) continue;

        const bool coversAll = (ix0 == s.vramX && iy0 == s.vramY &&
                                ix1 == (s.vramX + s.vramW) && iy1 == (s.vramY + s.vramH));
        bool hasPending = false;
        for (const auto& b : gMtl.batches) {
            if (b.surfaceIndex == i) { hasPending = true; break; }
        }
        if (coversAll && !hasPending) {
            // Collapse GP0(02h) into MTLLoadActionClear (ZERO extra fill pass & ZERO DRAM load!)
            s.pendingClear = true;
            s.clearColor = MTLClearColorMake(cr, cg, cb, 0.0);
            s.maskKnownZero = true; // Lot 30: GP0(02h) clears bit 15 to 0!
            s.drawOrderCounter = 0;
            continue;
        }

        // Partial fill inside this existing surface: emit solid quad clipped strictly to intersection
        gMtl.clipX0 = (uint16_t)ix0;
        gMtl.clipY0 = (uint16_t)iy0;
        gMtl.clipX1 = (uint16_t)(ix1 - 1u);
        gMtl.clipY1 = (uint16_t)(iy1 - 1u);
        gMtl.drawOffX = 0;
        gMtl.drawOffY = 0;
        rhi_metal_push_quad(float(ix0), float(iy0), 1.0f,
                            float(ix1), float(iy0), 1.0f,
                            float(ix0), float(iy1), 1.0f,
                            float(ix1), float(iy1), 1.0f,
                            color, color, color, color,
                            nullptr, nullptr, 0,0, 0,0, 0,0, 0,0, 0,0, 0,0, 0,0, 0,0,
                            0, 0, false, -1, false, false, true, true);
    }

    gMtl.clipX0 = savedX0; gMtl.clipY0 = savedY0; gMtl.clipX1 = savedX1; gMtl.clipY1 = savedY1;
    gMtl.drawOffX = savedOX; gMtl.drawOffY = savedOY;
}

void rhi_metal_copy_rect(uint16_t src_x, uint16_t src_y, uint16_t dst_x, uint16_t dst_y,
                         uint16_t w, uint16_t h, bool mask_test, bool set_mask) {
    if (!gMtl.open || !w || !h) return;
    gMtl.frameVramCopies++;
    gMtl.frameMutated = true;

    FlushPendingBatchesIfVramOverlap(dst_x, dst_y, w, h);

    // Fast hardware MTLBlitCommandEncoder high-res -> high-res copy when non-overlapping
    bool didHiResBlit = false;
    if (!mask_test && !set_mask) {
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
                    id<MTLCommandBuffer> cmd = [gMtl.queue commandBuffer];
                    EncodeBatchesToCommandBuffer(cmd);
                    id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
                    [blit copyFromTexture:ss.colorTex sourceSlice:0 sourceLevel:0
                             sourceOrigin:MTLOriginMake(ox, oy, 0) sourceSize:MTLSizeMake(cw, ch, 1)
                                toTexture:ds.colorTex destinationSlice:0 destinationLevel:0
                        destinationOrigin:MTLOriginMake(tx, ty, 0)];
                    [blit endEncoding];
                    [cmd commit];
                    ds.pendingClear = false;
                    ds.hiResDirtyForCpu = true;
                    didHiResBlit = true;
                }
            }
        }
    }

    // If source came from a rendered high-res surface and we didn't blit directly,
    // resolve source region back to 16-bit VRAM before copying.
    if (!didHiResBlit) {
        ResolveHiResToVram16(src_x, src_y, w, h);
    }

    // Keep 1x UMA shared VRAM coherent (reusable scratch buffer -> zero heap allocs!)
    if (gMtl.vramCpuPtr) {
        gMtl.copyScratch.resize(size_t(w) * size_t(h));
        uint16_t* tmp = gMtl.copyScratch.data();
        for (uint32_t dy = 0; dy < h; ++dy) {
            const uint32_t sy = (src_y + dy) & 511u;
            for (uint32_t dx = 0; dx < w; ++dx) {
                tmp[dy * w + dx] = gMtl.vramCpuPtr[sy * kVramW + ((src_x + dx) & 1023u)];
            }
        }
        for (uint32_t dy = 0; dy < h; ++dy) {
            const uint32_t ry = (dst_y + dy) & 511u;
            for (uint32_t dx = 0; dx < w; ++dx) {
                const uint32_t rx = (dst_x + dx) & 1023u;
                if (mask_test && (gMtl.vramCpuPtr[ry * kVramW + rx] & 0x8000u)) continue;
                uint16_t px = tmp[dy * w + dx];
                if (set_mask) px |= 0x8000u;
                gMtl.vramCpuPtr[ry * kVramW + rx] = px;
            }
        }
        gMtl.vramUploadedThisFrame = true;
        InvalidateClutRect(dst_x, dst_y, w, h);
    }

    if (!didHiResBlit) {
        BlitVram16RectToOverlappingSurfaces(dst_x, dst_y, w, h, mask_test, set_mask);
    }

#ifdef TEXTURE_DUMPING_ENABLED
    if (gMtl.texTracker) {
        texture_tracker_blit(gMtl.texTracker, make_rect(dst_x, dst_y, w, h), make_rect(src_x, src_y, w, h));
    }
#endif
}

void rhi_metal_finalize_frame(const void* fb, unsigned width, unsigned height, unsigned pitch) {
    (void)fb; (void)pitch;
    if (!gMtl.open || !gMtl.queue) return;

    // Determine active PS1 display rectangle
    uint32_t dispW = 320;
    switch (gMtl.dispWidthMode) {
        case WIDTH_MODE_256: dispW = 256; break;
        case WIDTH_MODE_320: dispW = 320; break;
        case WIDTH_MODE_368: dispW = 368; break;
        case WIDTH_MODE_512: dispW = 512; break;
        case WIDTH_MODE_640: dispW = 640; break;
        default: dispW = width > 0 ? std::min<uint32_t>(width, 640) : 320; break;
    }
    uint32_t dispH = gMtl.disp480i ? (gMtl.dispPal ? 512u : 480u) : (gMtl.dispPal ? 256u : 240u);
    if (gMtl.cfg.crop_overscan == 2 && gMtl.vertEnd > gMtl.vertStart) {
        uint32_t activeLines = uint32_t(gMtl.vertEnd - gMtl.vertStart) * (gMtl.disp480i ? 2u : 1u);
        if (activeLines >= 160u && activeLines <= 512u) {
            dispH = activeLines;
        }
    }

    int dispSurfIdx = gMtl.disp24bpp ? -1 : FindSurfaceContainingRect(gMtl.dispVramX, gMtl.dispVramY, dispW, dispH);
    bool dispFullyInsideSurf = (dispSurfIdx >= 0);
    if (!gMtl.disp24bpp && dispSurfIdx < 0) {
        dispSurfIdx = FindSurfaceOverlappingRect(gMtl.dispVramX, gMtl.dispVramY, dispW, dispH);
    }

    const bool hasHiRes = (!gMtl.disp24bpp && dispSurfIdx >= 0 && gMtl.surfaces[dispSurfIdx].colorTex != nil);
    uint32_t intW = dispW, intH = dispH;
    if (hasHiRes) {
        const auto& s = gMtl.surfaces[dispSurfIdx];
        intW = std::max(1u, uint32_t(std::round(double(dispW) * double(s.texW) / double(s.vramW))));
        intH = std::max(1u, uint32_t(std::round(double(dispH) * double(s.texH) / double(s.vramH))));
    }

    // Direct True-16x Present Fast Path:
    // When displaying a 15bpp high-res surface without Bob deinterlacing or intermediate
    // full-frame post-passes, present surf.colorTex DIRECTLY with exact UV sub-rect and
    // 4-tap rotated-grid supersampling! Eliminates scanoutTex (~32-48 MiB) & compute copy pass!
    const bool bobDeint = (gMtl.disp480i && gMtl.cfg.deinterlace_mode == 1);
    const bool needsIntermediatePost =
        (gMtl.cfg.post_filter != NEO_PS1_POST_NONE) ||
        (gMtl.cfg.smaa_preset != NEO_PS1_SMAA_OFF) ||
        (gMtl.cfg.metalfx_spatial != 0) ||
        (gMtl.cfg.bloom_intensity > 0.005f) ||
        (gMtl.cfg.frame_interp_mode != NEO_PS1_FI_OFF) ||
        (gMtl.pendingSlangHook != nullptr);
    const bool directHiResPresent =
        gMtl.displayEnabled && hasHiRes && dispFullyInsideSurf && !bobDeint && !needsIntermediatePost;

    id<MTLCommandBuffer> cmd = [gMtl.queue commandBuffer];
    cmd.label = @"BeetleMetalFrame";

    // 1. Encode all coalesced PS1 GPU render batches on Apple Silicon TBDR
    EncodeBatchesToCommandBuffer(cmd);

    // Ensure a full-surface GP0(02h) clear is applied even on frames with zero polygons on top
    if (dispSurfIdx >= 0 && gMtl.surfaces[dispSurfIdx].pendingClear && gMtl.surfaces[dispSurfIdx].colorTex) {
        auto& ds = gMtl.surfaces[dispSurfIdx];
        MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = ds.colorTex;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].clearColor = ds.clearColor;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> ce = [cmd renderCommandEncoderWithDescriptor:rp];
        [ce endEncoding];
        ds.pendingClear = false;
        gMtl.frameRenderPasses++;
    }

    // 2. Choose Direct True-16x Surface Present OR Scanout Compose (24bpp / Bob / Post-Filters / 1x)
    BeetleMetal::PresentFrameInput pIn{};
    pIn.blankDisplay = !gMtl.displayEnabled;
    pIn.contentAspect = (gMtl.cfg.widescreen_hack != 0) ? (16.0f / 9.0f) : (4.0f / 3.0f);
    pIn.isDuplicateFrame = !gMtl.frameMutated;
    pIn.is24bppFmv = gMtl.disp24bpp;
    pIn.isPal = gMtl.dispPal;
    pIn.isInterlaced = gMtl.disp480i;
    pIn.frameIndex = (uint32_t)gMtl.frameCounter;

    if (directHiResPresent) {
        const auto& s = gMtl.surfaces[dispSurfIdx];
        pIn.sourceTexture = s.colorTex;
        pIn.srcWidth = intW;
        pIn.srcHeight = intH;
        pIn.srcUvRect[0] = float(gMtl.dispVramX - s.vramX) / float(s.vramW);
        pIn.srcUvRect[1] = float(gMtl.dispVramY - s.vramY) / float(s.vramH);
        pIn.srcUvRect[2] = float(dispW) / float(s.vramW);
        pIn.srcUvRect[3] = float(dispH) / float(s.vramH);
        pIn.directAdaptiveSmoothing = (gMtl.cfg.adaptive_smoothing != 0);
        // Free idle scanoutTex when direct fast-path is active to save 32-48 MiB UMA RAM
        if (gMtl.scanoutTex) {
            gMtl.scanoutTex = nil;
            gMtl.scanoutW = gMtl.scanoutH = 0;
            gMtl.scanoutValid = false;
        }
    } else if (gMtl.displayEnabled) {
        // Keep intermediate scanout texture proportional and bounded for post-filters / 24bpp / bob
        uint32_t outW = intW, outH = intH;
        const uint32_t maxScanEdge = std::max(outW, outH);
        if (maxScanEdge > 4096u) {
            outW = std::max(1u, static_cast<uint32_t>((uint64_t(outW) * 4096u) / maxScanEdge));
            outH = std::max(1u, static_cast<uint32_t>((uint64_t(outH) * 4096u) / maxScanEdge));
        }

        const MTLPixelFormat scanFmt = (gMtl.cfg.hdr_enabled != 0) ? MTLPixelFormatRGBA16Float : MTLPixelFormatBGRA8Unorm;
        if (!gMtl.scanoutTex || gMtl.scanoutW != outW || gMtl.scanoutH != outH || gMtl.scanoutFmt != scanFmt) {
            MTLTextureDescriptor* sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:scanFmt
                                                                                          width:outW height:outH mipmapped:NO];
            sd.storageMode = MTLStorageModePrivate;
            sd.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
            gMtl.scanoutTex = [gMtl.device newTextureWithDescriptor:sd];
            gMtl.scanoutW = outW;
            gMtl.scanoutH = outH;
            gMtl.scanoutFmt = scanFmt;
            gMtl.scanoutValid = false;
        }

        uint32_t sflags = 0;
        if (gMtl.disp24bpp) sflags |= (1u << 0);
        if (gMtl.cfg.mdec_yuv_filter) sflags |= (1u << 1);
        if (bobDeint) sflags |= (1u << 2);
        if (gMtl.fieldOdd) sflags |= (1u << 3);
        if (gMtl.cfg.adaptive_smoothing) sflags |= (1u << 4);
        if (hasHiRes) sflags |= (1u << 5);

        const bool needRecompose = !gMtl.scanoutValid || gMtl.frameMutated || bobDeint ||
                                   gMtl.scanoutDispX != gMtl.dispVramX || gMtl.scanoutDispY != gMtl.dispVramY ||
                                   gMtl.scanoutDispW != dispW || gMtl.scanoutDispH != dispH ||
                                   gMtl.scanoutFlags != sflags || gMtl.scanoutSurfIdx != dispSurfIdx;

        if (needRecompose && gMtl.scanoutComposePso && gMtl.scanoutTex) {
            PSXVramOpParams sp{};
            sp.src_rect = { gMtl.dispVramX, gMtl.dispVramY, dispW, dispH };
            if (hasHiRes) {
                const auto& s = gMtl.surfaces[dispSurfIdx];
                sp.surface_rect = { float(s.vramX), float(s.vramY), float(s.vramW), float(s.vramH) };
            }
            sp.flags = { sflags, outW, outH, gMtl.cfg.resolution_scale_x100 };

            id<MTLComputeCommandEncoder> ce = [cmd computeCommandEncoder];
            [ce setComputePipelineState:gMtl.scanoutComposePso];
            [ce setTexture:(hasHiRes ? gMtl.surfaces[dispSurfIdx].colorTex : gMtl.dummyTex) atIndex:0];
            [ce setTexture:gMtl.vram16Tex atIndex:1];
            [ce setTexture:gMtl.scanoutTex atIndex:2];
            [ce setBytes:&sp length:sizeof(sp) atIndex:0];
            [ce dispatchThreads:MTLSizeMake(outW, outH, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [ce endEncoding];

            gMtl.scanoutValid = true;
            gMtl.scanoutDispX = gMtl.dispVramX; gMtl.scanoutDispY = gMtl.dispVramY;
            gMtl.scanoutDispW = dispW; gMtl.scanoutDispH = dispH;
            gMtl.scanoutFlags = sflags;
            gMtl.scanoutSurfIdx = dispSurfIdx;
        }
        pIn.sourceTexture = gMtl.scanoutTex;
        pIn.srcWidth = outW;
        pIn.srcHeight = outH;
    }

    BeetleMetal::PresentStats pStats{};
    if (gMtl.presenter) {
        gMtl.presenter->Present(cmd, gMtl.queue, pIn, gMtl.lastGpuMs.load(std::memory_order_relaxed), pStats);
    }

    dispatch_semaphore_t sem = gMtl.inflightSem;
    const bool releaseSlot = gMtl.frameSlotAcquired;
    gMtl.frameSlotAcquired = false;
    [cmd addCompletedHandler:^(id<MTLCommandBuffer> cb) {
        if (cb.GPUEndTime > cb.GPUStartTime) {
            gMtl.lastGpuMs.store((cb.GPUEndTime - cb.GPUStartTime) * 1000.0, std::memory_order_relaxed);
        }
        if (releaseSlot) {
            dispatch_semaphore_signal(sem);
        }
    }];
    [cmd commit];

#ifdef TEXTURE_DUMPING_ENABLED
    if (gMtl.texTracker) {
        texture_tracker_endFrame(gMtl.texTracker);
    }
#endif

    const bool coreMutatedVisible = gMtl.displayEnabled && gMtl.frameMutated;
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

void rhi_metal_host_set_log_path(const char* log_path) {
    gMtl.logPath = log_path ? log_path : "";
    if (gMtl.logFile) {
        std::fclose(gMtl.logFile);
        gMtl.logFile = nullptr;
    }
    if (!gMtl.logPath.empty()) {
        gMtl.logFile = std::fopen(gMtl.logPath.c_str(), "a");
    }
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
    {
        std::lock_guard<std::mutex> lock(gMtl.configMutex);
        gMtl.cfg = *cfg;
        gMtl.configApplied = true;
        gMtl.scanoutValid = false;
    }
    rhi_metal_refresh_variables();
}

void rhi_metal_host_reload_hd_textures(void) {
#ifdef TEXTURE_DUMPING_ENABLED
    if (gMtl.texTracker) {
        texture_tracker_reload_textures_from_disk(gMtl.texTracker);
    }
#endif
}

void rhi_metal_host_notify_memory_pressure(uint32_t level) {
    if (level >= 1) {
        // Evict idle surfaces not touched in the last 30 frames & transient post buffers
        for (auto& s : gMtl.surfaces) {
            if (s.active && (gMtl.frameCounter - s.lastUsedFrame) > 30) {
                s.active = false;
                s.colorTex = nil;
                s.depthTex = nil;
            }
        }
        if (gMtl.presenter) {
            gMtl.presenter->EvictTransientTargets();
        }
#ifdef TEXTURE_DUMPING_ENABLED
        if (level >= 2 && gMtl.texTracker) {
            texture_tracker_flush_hd_state(gMtl.texTracker);
        }
#endif
    }
}

void rhi_metal_host_present_software_frame(const void* fb, unsigned width, unsigned height, unsigned pitch) {
    if (!EnsureMetalInitialized() || !fb || width == 0 || height == 0 || !gMtl.presenter) return;
    const double t0 = NowMs();
    dispatch_semaphore_wait(gMtl.inflightSem, DISPATCH_TIME_FOREVER);
    gMtl.lastGpuWaitMs = NowMs() - t0;

    if (!gMtl.swUploadTex || gMtl.swW != width || gMtl.swH != height) {
        MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                     width:width height:height mipmapped:NO];
        d.storageMode = MTLStorageModeShared;
        d.usage = MTLTextureUsageShaderRead;
        gMtl.swUploadTex = [gMtl.device newTextureWithDescriptor:d];
        gMtl.swW = width;
        gMtl.swH = height;
    }
    [gMtl.swUploadTex replaceRegion:MTLRegionMake2D(0, 0, width, height)
                        mipmapLevel:0
                          withBytes:fb
                        bytesPerRow:pitch];

    id<MTLCommandBuffer> cmd = [gMtl.queue commandBuffer];
    BeetleMetal::PresentFrameInput pIn{};
    pIn.sourceTexture = gMtl.swUploadTex;
    pIn.srcWidth = width;
    pIn.srcHeight = height;
    pIn.contentAspect = 4.0f / 3.0f;
    pIn.frameIndex = (uint32_t)(++gMtl.frameCounter);

    BeetleMetal::PresentStats pStats{};
    gMtl.presenter->Present(cmd, gMtl.queue, pIn, gMtl.lastGpuMs.load(std::memory_order_relaxed), pStats);

    dispatch_semaphore_t sem = gMtl.inflightSem;
    [cmd addCompletedHandler:^(id<MTLCommandBuffer> cb) {
        if (cb.GPUEndTime > cb.GPUStartTime) {
            gMtl.lastGpuMs.store((cb.GPUEndTime - cb.GPUStartTime) * 1000.0, std::memory_order_relaxed);
        }
        dispatch_semaphore_signal(sem);
    }];
    [cmd commit];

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
        gMtl.frametimes[gMtl.ftCursor] = frame_ms;
        gMtl.ftCursor = (gMtl.ftCursor + 1u) % 120u;
        if (gMtl.ftCount < 120u) gMtl.ftCount++;
    }
    gMtl.latestMetrics.jit_active = jit_active ? 1 : 0;
    gMtl.latestMetrics.renderer_mode = renderer_mode;
}

void rhi_metal_host_get_metrics(NeoBeetleMetalMetrics* out_metrics) {
    if (!out_metrics) return;
    std::lock_guard<std::mutex> lock(gMtl.metricsMutex);
    *out_metrics = gMtl.latestMetrics;
}

int rhi_metal_host_capture_screenshot(uint8_t** out_rgba, uint32_t* out_w, uint32_t* out_h) {
    if (!gMtl.presenter || !gMtl.queue) return -1;
    return gMtl.presenter->CaptureLastRGBA(gMtl.queue, out_rgba, out_w, out_h);
}

} // extern "C"
