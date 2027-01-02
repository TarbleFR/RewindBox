// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Native Apple Metal 4 Hardware 3D Renderer for Nintendo DS (`MetalRender3D : public Render3D`),
// with automatic Metal 3 fallback on iOS 18..25 and zero-copy UMA readback into GPUEngineA.

#import "metal_render_3d.h"
#include "rhi_metal/metal_direct_2d3d.h"

#define BOOL desmume_BOOL
#include "GPU.h"
#include "MMU.h"
#include "NDSSystem.h"
#include "gfx3d.h"
#include "texcache.h"
#ifdef REWINDBOX_PERF
#include "utils/rb_perf.h"
#endif
#undef BOOL

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstddef>
#include <cstring>
#include <mutex>
#include <unordered_map>
#include <vector>

namespace DesmumeMetal {

namespace {

// Exact 32-byte 16-byte-aligned vertex layout matching MSL Nds3DVertex with zero implicit padding.
struct alignas(16) Nds3DVertex {
    float position[4];   // offset  0 (MSL float4)
    float texCoord[2];   // offset 16 (MSL float2, pre-normalized)
    uint32_t colorRgba8; // offset 24 (MSL uchar4: R=bits 0..7, G=8..15, B=16..23, A=24..31)
    uint32_t polyFlags;  // offset 28 (MSL uint)
};
static_assert(sizeof(Nds3DVertex) == 32, "Nds3DVertex must match MSL 32-byte stride");
static_assert(offsetof(Nds3DVertex, texCoord) == 16, "Nds3DVertex.texCoord offset");
static_assert(offsetof(Nds3DVertex, colorRgba8) == 24, "Nds3DVertex.colorRgba8 offset");
static_assert(offsetof(Nds3DVertex, polyFlags) == 28, "Nds3DVertex.polyFlags offset");

struct alignas(16) Nds3DFrameUniforms {
    uint32_t enableTexturing;
    uint32_t enableAlphaTest;
    uint32_t enableFog;
    uint32_t enableFogAlphaOnly;
    uint32_t enableEdgeMark;
    uint32_t shadingMode;
    uint32_t useWBuffer;
    uint32_t clearPolyID;
    float alphaTestRef;
    float clearDepth;
    float fogOffset;
    float fogStep;
    uint32_t fbWidth;
    uint32_t fbHeight;
    uint32_t texSmoothing;
    uint32_t write5551;
    float fogColor[4];
    float toonTable[32][4];
    float edgeColor[8][4];
    float fogDensity[32];
    float jitterNdc[4];
};
static_assert(sizeof(Nds3DFrameUniforms) == 864, "Nds3DFrameUniforms must match MSL layout");

struct alignas(16) Nds3DFlowMatchParams {
    uint32_t cur_w = 0;
    uint32_t cur_h = 0;
    uint32_t bx = 0;
    uint32_t by = 0;
    uint32_t pred_bx = 0;
    uint32_t pred_by = 0;
    uint32_t pred_stride = 1;
    uint32_t pad0 = 0;
};
static_assert(sizeof(Nds3DFlowMatchParams) == 32, "Nds3DFlowMatchParams must match MSL NdsFGMatchParams");

struct DrawBatch {
    uint32_t firstVertex = 0;
    uint32_t vertexCount = 0;
    id<MTLTexture> texture = nil;
    uint32_t viewportVal = 0;
    uint8_t cullMode = 3; // 0=both, 1=front, 2=back, 3=none
    uint8_t polyID = 0;   // 0..63 (used for stencil polyID & shadow mask/render distinction)
    bool isShadow = false;
    bool isTranslucent = false; // DS translucent pass membership (stencil bit 0x40)
    bool blend = false;         // Color blending enabled (isTranslucent && alphaBlendGlobal)
    bool depthEqual = false;
    bool depthWrite = true;
    bool wireframe = false;
    bool noDiscard = false;
    bool isShadowCaster = false;
    bool isTranslucentCaster = false;
    bool blobShadowCandidate = false;
    bool suppressBlobShadow = false;
    bool isBackdropTile = false;
    bool isActorEntity = false;
    uint32_t texLumaStats = 0xFF0000FFu;
};

struct CachedMetalTex {
    id<MTLTexture> texture = nil;
    id<MTLTexture> altTexture = nil;
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t scale = 1;
    uint32_t filterMode = 2;
    uint64_t gpuBytes = 0;
    uint64_t lastUsedFrame = 0;
    bool isOpaque = false;
    bool mipmapped = false;
    bool isDarkShadowBlob = false;
    bool isAchromaticSoftMask = false;
    uint32_t texLumaStats = 0xFF0000FFu;
};

struct alignas(16) Nds3DXbrzParams {
    uint32_t srcW = 0;
    uint32_t srcH = 0;
    uint32_t singleBitAlpha = 0;
    uint32_t filterMode = 2; // 0 = xBRZ fallback, 2 = Anime4K HD
};
static_assert(sizeof(Nds3DXbrzParams) == 16, "Nds3DXbrzParams must match MSL layout");

struct alignas(16) Nds3DShadowParams {
    uint32_t fbWidth = 0;
    uint32_t fbHeight = 0;
    uint32_t shWidth = 0;
    uint32_t shHeight = 0;
    uint32_t useWBuffer = 0;
    uint32_t shadowMode = 0;
    uint32_t aaPreset = 0;
    float clearDepth = 1.0f;
    float aoDistance = 1.2f;
    uint32_t aoMode = 0;
    uint32_t pad0 = 0;
    uint32_t pad1 = 0;
};
static_assert(sizeof(Nds3DShadowParams) == 48, "Nds3DShadowParams must match MSL layout");

struct alignas(16) Nds3DIndoorProbeParams {
    uint32_t clearIsBlack = 0u;
    uint32_t pad0 = 0u;
    uint32_t pad1 = 0u;
    uint32_t pad2 = 0u;
};
static_assert(sizeof(Nds3DIndoorProbeParams) == 16, "Nds3DIndoorProbeParams must match MSL layout");

struct alignas(16) Nds3DEnhanceUniforms {
    float sunVP[16];     // offset   0 (64 B): column-major eye-space E -> Sun clip [-1..1, -1..1, 0..1]
    float sunDir[4];     // offset  64 (16 B): xyz = unit dir toward Sun in E space, w = shadowStrength
    float params[4];     // offset  80 (16 B): x = rimStrength, y = smoothNormalStrength, z = invShadowMapSize, w = normalBiasWorld
    float groundUp[4];   // offset  96 (16 B): xyz = unit scene ground-up vector W_up in E space, w = sunLiftStrength
    float shadowTint[4]; // offset 112 (16 B): xyz = directional shadow multiplier, w = backFloor
    uint32_t flags = 0;  // offset 128 ( 4 B): bit0=hasSunShadow, bit1=enableRim, bit2=enableSmoothNormals, bit3=isRacingTheme
    float farStartW = 1e9f; // offset 132 ( 4 B): clipW where shadow/lighting falloff starts
    float farEndW = 2e9f;   // offset 136 ( 4 B): clipW where shadow/lighting fully fades to 0 (distant bg untouched)
    float tunnelBlend = 0.0f; // offset 140 ( 4 B): smoothed overhead tunnel/overpass blend (Theme 1)
    float depthProj[4] = {0.0f, 0.0f, 0.0f, 0.0f}; // offset 144 (16 B): x=projAlpha, y=projBeta, z=useWBuffer, w=skyDepthCutoff
};
static_assert(sizeof(Nds3DEnhanceUniforms) == 160, "Nds3DEnhanceUniforms must match MSL layout");

struct ThemeLightingSpec {
    float sunR;
    float sunU;
    float sunF;
    float shadowStrength;
    float shadowTint[3];
    float backFloor;
    float sunLift;
    float rimStrength;
    float smoothNormalStrength;
    float normalBiasScale;
};

static inline ThemeLightingSpec GetThemeLightingSpec(uint32_t themeId) {
    switch (themeId) {
        case 1u: // Racing & Arcade (Mario Kart DS, Ridge Racer, DKR): crisp near-kart shadow, zero road halo, deep tunnels
            return {-0.52f, 0.80f, 0.28f, 0.58f, {0.48f, 0.52f, 0.62f}, 0.78f, 0.00f, 0.26f, 0.36f, 1.50f};
        case 2u: // Cozy & Pastel (Animal Crossing, Pokemon, Nintendogs): elongated golden afternoon
            return {-0.82f, 0.50f, 0.28f, 0.72f, {0.44f, 0.48f, 0.60f}, 0.74f, 0.08f, 0.30f, 0.44f, 1.35f};
        case 4u: // RPG & Dark Worlds (Suikoden, DQ, FF, Golden Sun): sculpted Dec 26 cast shadows + warm key lift
            return {-0.82f, 0.48f, 0.28f, 0.80f, {0.32f, 0.36f, 0.48f}, 0.66f, 0.11f, 0.34f, 0.48f, 1.15f};
        case 3u: // 3D Adventure & Action (balanced fallback)
        default:
            return {-0.74f, 0.61f, 0.28f, 0.64f, {0.46f, 0.50f, 0.62f}, 0.78f, 0.06f, 0.28f, 0.40f, 1.35f};
    }
}

struct FlatNormalSlot {
    uint64_t key = 0;
    uint32_t gen = 0;
    uint8_t count = 0;
    float nx[3] = {0.0f, 0.0f, 0.0f};
    float ny[3] = {0.0f, 0.0f, 0.0f};
    float nz[3] = {0.0f, 0.0f, 0.0f};
};

struct CachedTriNormal {
    uint32_t firstVtx = 0;
    float ux = 0.0f;
    float uy = 0.0f;
    float uz = -1.0f;
    uint64_t key[3] = {0, 0, 0};
};

struct TransBatchNormalAcc {
    size_t batchIdx = 0;
    float nx = 0.0f;
    float ny = 0.0f;
    float nz = 0.0f;
};

struct BillboardPolySpan {
    uint32_t firstVtx = 0;
    uint32_t vtxCount = 0;
    uint32_t batchIdx = 0;
    uint32_t basePolyFlags = 0;
};

struct ShadowCatcherBatch {
    uint32_t firstVertex = 0;
    uint32_t vertexCount = 0;
    uint32_t viewportVal = 0;
};

struct GroundTriNdc {
    float minX = 0.0f, maxX = 0.0f;
    float minY = 0.0f, maxY = 0.0f;
    float ux = 0.0f, uy = 0.0f, uz = 0.0f;
    float e0[3] = {0.0f, 0.0f, 0.0f};
    float e1[3] = {0.0f, 0.0f, 0.0f};
    float e2[3] = {0.0f, 0.0f, 0.0f};
};

static constexpr uint32_t kSunShadowMapSize = 1536u;
static constexpr uint32_t kSunShadowMapSizeHigh = 2048u;

struct PendingTexUpscale {
    id<MTLTexture> dstTex = nil;
    id<MTLTexture> scratchTex = nil;
    size_t paramsOffset = 0;
    size_t pixelsOffset = 0;
    uint32_t srcW = 0;
    uint32_t srcH = 0;
    uint32_t dstW = 0;
    uint32_t dstH = 0;
    uint32_t scale = 2;
    uint32_t filterMode = 1;
    bool mipmapped = false;
};

class MetalRender3D;
static MetalRender3D* gActiveRender3D = nullptr;
static void EnsureMetal3DCpuReadbackBridge();

static MetalRuntime* gRuntime = nullptr;
static id<MTLLibrary> gLibrary = nil;
static id<MTLBinaryArchive> gArchive = nil;
static std::mutex gSettingsMutex;
static Metal3DSettings gSettings{};
static std::atomic<uint32_t> gLastPolyCount{0};
static std::atomic<bool> gPressureFlush{false};
static std::atomic<uint64_t> gMetalDisplayToken{1};
static std::atomic<bool> gAllowFusedPostEnhance{false};
static std::atomic<int32_t> gPlayerPadDir{0};

struct Metal3DDiagAtomics {
    std::atomic<uint64_t> frames{0};
    std::atomic<uint64_t> sumVerts{0};
    std::atomic<uint64_t> sumNoDiscVerts{0};
    std::atomic<uint64_t> sumBatches{0};
    std::atomic<uint64_t> texReloads{0};
    std::atomic<uint64_t> xbrzJobs{0};
    std::atomic<uint64_t> kuwJobs{0};
    std::atomic<uint64_t> a4kJobs{0};
    std::atomic<uint64_t> mipJobs{0};
    std::atomic<uint64_t> texEvicts{0};
    std::atomic<uint64_t> lastScaledTexBytes{0};
    std::atomic<uint32_t> lastTexScale{1};
    std::atomic<uint32_t> lastTexFilter{0};
    std::atomic<uint32_t> lastUseEnh{0};
    std::atomic<uint32_t> lastUse1Mrt{0};
    std::atomic<uint32_t> lastShadowMode{0};
    std::atomic<uint32_t> lastAaPreset{0};
    std::atomic<uint32_t> lastFusedEnhance{0};
    std::atomic<uint32_t> lastShadowCatcherDiag{0};
    std::atomic<uint32_t> lastShadowCatcherDiag2{0};
    std::atomic<uint32_t> lastSuperResMode{0};
    std::atomic<uint32_t> lastRenderW{0};
    std::atomic<uint32_t> lastRenderH{0};
};
static Metal3DDiagAtomics gDiag{};

static inline void Unpack555ToFloat4(u16 c, float out[4], float alpha = 1.0f) {
    out[0] = float((c >> 0) & 0x1F) / 31.0f;
    out[1] = float((c >> 5) & 0x1F) / 31.0f;
    out[2] = float((c >> 10) & 0x1F) / 31.0f;
    out[3] = alpha;
}

class MetalRender3D : public Render3D {
public:
    MetalRender3D() : Render3D() {
        _deviceInfo.renderID = RENDERID_METAL;
        _deviceInfo.renderName = "Apple Metal 4";
        _deviceInfo.isTexturingSupported = true;
        _deviceInfo.isEdgeMarkSupported = true;
        _deviceInfo.isFogSupported = true;
        _deviceInfo.isTextureSmoothingSupported = true;
        _deviceInfo.maxAnisotropy = 1.0f;
        _deviceInfo.maxSamples = 1;

        _internalRenderingFormat = NDSColorFormat_BGR888_Rev;
        _outputFormat = NDSColorFormat_BGR888_Rev;
        // DS Texture VRAM is 512 KiB total; 8 MiB packed (~16 MiB with _workingData)
        // holds ~16x full VRAM while saving up to ~48 MiB vs the 32/64 MiB desktop default.
        texCache.SetCacheSizeThreshold(8u * 1024u * 1024u);

        EnsurePipelines();
        EnsureTargets(_framebufferWidth, _framebufferHeight);
        gActiveRender3D = this;
        gRbMetalEnsureCpuReadbackFn = &EnsureMetal3DCpuReadbackBridge;
        gRbMetalDirect2D3D.rendererReady = 0;
    }

    ~MetalRender3D() {
        if (gActiveRender3D == this) {
            gActiveRender3D = nullptr;
            gRbMetalEnsureCpuReadbackFn = nullptr;
        }
        gRbMetalDirect2D3D.rendererReady = 0;
        if (gRuntime) gRuntime->WaitIdle();
        ReleaseTextureCache();
        texCache.SetCacheSizeThreshold(TEXCACHE_DEFAULT_THRESHOLD);
        ReleaseTargets();
        for (int i = 0; i < 2; ++i) {
            if (vertexBuf_[i] && gRuntime) gRuntime->UntrackAndDeferRelease(vertexBuf_[i]);
            if (smoothNormalBuf_[i] && gRuntime) gRuntime->UntrackAndDeferRelease(smoothNormalBuf_[i]);
            if (texStageBuf_[i] && gRuntime) gRuntime->UntrackAndDeferRelease(texStageBuf_[i]);
            if (clearColorTex_[i] && gRuntime) gRuntime->UntrackAndDeferRelease(clearColorTex_[i]);
            if (clearDepthTex_[i] && gRuntime) gRuntime->UntrackAndDeferRelease(clearDepthTex_[i]);
            if (clearFogTex_[i] && gRuntime) gRuntime->UntrackAndDeferRelease(clearFogTex_[i]);
        }
        if (whiteTex_ && gRuntime) gRuntime->UntrackAndDeferRelease(whiteTex_);
        if (dummyFloatTex_ && gRuntime) gRuntime->UntrackAndDeferRelease(dummyFloatTex_);
        if (dummySunDepthTex_ && gRuntime) gRuntime->UntrackAndDeferRelease(dummySunDepthTex_);
    }

    Metal3DDirectOutput GetDirectOutput() const {
        Metal3DDirectOutput out{};
        if (!hasValidDisp_) return out;
        const uint32_t s = dispSlot_ & 1u;
        id<MTLTexture> tex = (slotUsedPostTex_[s] && postColorTex_[s]) ? postColorTex_[s] : colorTex_[s];
        if (!tex || targetW_ == 0 || targetH_ == 0) return out;
        out.colorTex = tex;
        out.width = uint32_t(targetW_);
        out.height = uint32_t(targetH_);
        out.slot = int32_t(s);
        out.readyEventVal = slotReadyEventVal_[s];
        out.superResActive = slotSuperResActive_[s];
        if (slotFusedEnhance_[s] && !slotUsedPostTex_[s]) {
            const bool hasSh = (slotFusedShadowMode_[s] > 0u);
            id<MTLTexture> dTex = (depthTex_[1] != nil) ? depthTex_[s] : depthTex_[0];
            id<MTLTexture> shTex = (shadowTexA_[1] != nil) ? shadowTexA_[s] : shadowTexA_[0];
            out.depthTex = (hasSh && dTex && !depthMemoryless_) ? dTex : dummyFloatTex_;
            out.shadowTex = (hasSh && shTex) ? shTex : whiteTex_;
            out.shWidth = slotFusedShW_[s];
            out.shHeight = slotFusedShH_[s];
            out.useWBuffer = slotFusedUseWBuffer_[s];
            out.shadowMode = hasSh ? slotFusedShadowMode_[s] : 0u;
            out.aaPreset = slotFusedAaPreset_[s];
            out.clearDepth = slotFusedClearDepth_[s];
            out.fusedEnhance = (out.depthTex != nil && out.shadowTex != nil);
        }
        return out;
    }

    void EnsureCpuReadbackForActiveSlot() {
        const uint32_t targetSlot = pendingFinish_ ? drawSlot_ : dispSlot_;
        EnsureCpuReadbackForSlot(targetSlot);
    }

    void WarmupEnhancedPipelines() {
        EnsureEnhancedPipelines();
    }

    void EnsureCpuReadbackForSlot(uint32_t slot) {
        slot &= 1u;
        cpuReadbackCooldown_ = 4u;
        if (!gRuntime || !gRuntime->Device() || targetW_ == 0 || targetH_ == 0) return;
        // Fast path: the GPU 3D submission already encoded a CPU copy into outColor8888Buf_[slot].
        // When pendingFinish_ is true, RenderFinish() immediately following will synchronize and
        // record wait3d; otherwise wait here if the slot is still in flight.
        if (slotHasCpuCopy_[slot] && outColor8888Buf_[slot]) {
            if (!pendingFinish_ && slotSeq_[slot] > 0 && !gRuntime->Is3DComplete(slotSeq_[slot])) {
#ifdef REWINDBOX_PERF
                const u64 t0 = rb_perf_now();
#endif
                gRuntime->Wait3D(slotSeq_[slot], 250u);
#ifdef REWINDBOX_PERF
                rb_perf.wait3d += rb_perf_now() - t0;
#endif
            }
            return;
        }
        if (slotSeq_[slot] > 0 && !gRuntime->Is3DComplete(slotSeq_[slot])) {
#ifdef REWINDBOX_PERF
            const u64 t0 = rb_perf_now();
#endif
            gRuntime->Wait3D(slotSeq_[slot], 250u);
#ifdef REWINDBOX_PERF
            rb_perf.wait3d += rb_perf_now() - t0;
#endif
        }
        id<MTLTexture> srcTex = (slotUsedPostTex_[slot] && postColorTex_[slot]) ? postColorTex_[slot] : colorTex_[slot];
        if (!srcTex) return;
        EnsureOut8888Buffer(slot);
        id<MTLBuffer> dstBuf = outColor8888Buf_[slot];
        if (!dstBuf || !postCopyFastPso_) return;

        Nds3DFrameUniforms copyU{};
        copyU.fbWidth = uint32_t(targetW_);
        copyU.fbHeight = uint32_t(targetH_);
        copyU.write5551 = 0u;

        @autoreleasepool {
            Frame3DPacket pkt = gRuntime->Begin3DFrame(slot, @"DesmumeMetal.3D.CpuFallbackCopy");
            UniformSlice uSlice = gRuntime->Alloc3DUniform(slot, sizeof(copyU));
            if (uSlice.cpuPtr) {
                std::memcpy(uSlice.cpuPtr, &copyU, sizeof(copyU));
            }
            const size_t xGroups = ((targetW_ + 3u) / 4u + 15u) / 16u;
            const size_t yGroups = (targetH_ + 15u) / 16u;
#if DM_HAS_METAL4_SDK
            if (pkt.useMetal4 && pkt.m4CmdBuf && uSlice.cpuPtr) {
                if (@available(iOS 26.0, *)) {
                    id<MTL4ComputeCommandEncoder> cenc =
                        [static_cast<id<MTL4CommandBuffer>>(pkt.m4CmdBuf) computeCommandEncoder];
                    if (cenc) {
                        cenc.label = @"DesmumeMetal.3D.FallbackCopy4";
                        id<MTL4ArgumentTable> tc = pkt.m4ArgTableC;
                        [cenc setArgumentTable:tc];
                        [cenc setComputePipelineState:postCopyFastPso_];
                        [tc setTexture:srcTex.gpuResourceID atIndex:0];
                        [tc setAddress:dstBuf.gpuAddress atIndex:0];
                        [tc setAddress:dstBuf.gpuAddress atIndex:1];
                        [tc setAddress:uSlice.gpuAddress atIndex:2];
                        [cenc dispatchThreadgroups:MTLSizeMake(xGroups, yGroups, 1)
                             threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                        [cenc endEncoding];
                    }
                    uint64_t readyVal = 0;
                    gRuntime->Commit3DFrame(pkt, &readyVal);
                    slotSeq_[slot] = pkt.seq;
                    slotReadyEventVal_[slot] = readyVal;
#ifdef REWINDBOX_PERF
                    const u64 t1 = rb_perf_now();
#endif
                    gRuntime->Wait3D(pkt.seq, 250u);
#ifdef REWINDBOX_PERF
                    rb_perf.wait3d += rb_perf_now() - t1;
#endif
                    slotHasCpuCopy_[slot] = true;
                    return;
                }
            }
#endif
            if (pkt.m3CmdBuf) {
                id<MTLComputeCommandEncoder> cenc = [pkt.m3CmdBuf computeCommandEncoder];
                if (cenc) {
                    cenc.label = @"DesmumeMetal.3D.FallbackCopy3";
                    [cenc setComputePipelineState:postCopyFastPso_];
                    [cenc setTexture:srcTex atIndex:0];
                    [cenc setBuffer:dstBuf offset:0 atIndex:0];
                    [cenc setBuffer:dstBuf offset:0 atIndex:1];
                    [cenc setBytes:&copyU length:sizeof(copyU) atIndex:2];
                    [cenc dispatchThreadgroups:MTLSizeMake(xGroups, yGroups, 1)
                         threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                    [cenc endEncoding];
                }
                uint64_t readyVal = 0;
                gRuntime->Commit3DFrame(pkt, &readyVal);
                slotSeq_[slot] = pkt.seq;
                slotReadyEventVal_[slot] = readyVal;
#ifdef REWINDBOX_PERF
                const u64 t1 = rb_perf_now();
#endif
                gRuntime->Wait3D(pkt.seq, 250u);
#ifdef REWINDBOX_PERF
                rb_perf.wait3d += rb_perf_now() - t1;
#endif
                slotHasCpuCopy_[slot] = true;
            }
        }
    }

    ClipperMode GetPreferredPolygonClippingMode() const override {
        return ClipperMode_FullColorInterpolate;
    }

    NDSColorFormat RequestColorFormat(NDSColorFormat colorFormat) override {
        // Keep full 32-bit RGBA8888 internally and externally for crisp Metal 4 composition.
        _internalRenderingFormat = NDSColorFormat_BGR888_Rev;
        _outputFormat = (colorFormat == NDSColorFormat_BGR555_Rev)
                            ? NDSColorFormat_BGR666_Rev
                            : NDSColorFormat_BGR888_Rev;
        return _outputFormat;
    }

    FragmentColor* GetFramebuffer() override {
        if (_outputFormat == NDSColorFormat_BGR888_Rev) {
            if (!slotHasCpuCopy_[dispSlot_] || !outColor8888Buf_[dispSlot_]) {
                EnsureCpuReadbackForSlot(dispSlot_);
            }
            if (outColor8888Buf_[dispSlot_]) {
                return reinterpret_cast<FragmentColor*>(outColor8888Buf_[dispSlot_].contents);
            }
        }
        return Render3D::GetFramebuffer();
    }

    u64 GetDisplayCacheToken() const override {
        if (_outputFormat != NDSColorFormat_BGR888_Rev || !hasValidDisp_ ||
            !slotHasCpuCopy_[dispSlot_] || !outColor8888Buf_[dispSlot_]) {
            return 0;
        }
        if (pendingFinish_ && drawSlot_ == dispSlot_) {
            return 0;
        }
        return slotToken_[dispSlot_];
    }

    bool BeginFrame3D(const bool willDisplayCapture) override {
        asyncFrameCounter_++;
        if (willDisplayCapture) {
            lastCaptureFrame_ = asyncFrameCounter_;
        }
        displayDeferred_ = false;

        // GPU-Direct 2D+3D / GPU-Direct DISPCAPCNT path: hand over the private 3D render target to
        // MetalPresenter immediately with 0 ms CPU wait and 0-frame 3D deferral lag (GPU-to-GPU sync).
        if ((gRbMetalDirect2D3D.engine[0].eligible || gRbMetalDirect2D3D.captureActive) &&
            !willDisplayCapture &&
            _outputFormat == NDSColorFormat_BGR888_Rev &&
            (colorTex_[0] != nil || colorTex_[1] != nil)) {
            if (pendingFinish_) {
                pendingFinish_ = false;
                dispSlot_ = drawSlot_;
                hasValidDisp_ = (colorTex_[dispSlot_] != nil);
                dispShown_ = true;
                slotToken_[dispSlot_] = hasValidDisp_
                    ? gMetalDisplayToken.fetch_add(1, std::memory_order_relaxed) : 0;
                _renderNeedsFinish = false;
                gRbMetalDirect2D3D.rendererReady = hasValidDisp_ ? 1 : 0;
                return true;
            }
            hasValidDisp_ = hasValidDisp_ && (colorTex_[dispSlot_] != nil);
            if (hasValidDisp_) {
                dispShown_ = true;
            }
            gRbMetalDirect2D3D.rendererReady = hasValidDisp_ ? 1 : 0;
            return false;
        }

        if (!pendingFinish_) {
            if (hasValidDisp_) {
                if (!slotHasCpuCopy_[dispSlot_]) {
                    EnsureCpuReadbackForSlot(dispSlot_);
                }
                dispShown_ = true;
            }
            return false;
        }
        // Steady 1-frame CPU pipeline (fallback path when GPU-direct is disabled/ineligible).
        const bool dispHasCpu = hasValidDisp_ && slotHasCpuCopy_[dispSlot_] && (outColor8888Buf_[dispSlot_] != nil);
        const bool canDefer = !willDisplayCapture && dispHasCpu && drawSlot_ != dispSlot_ &&
                              (asyncFrameCounter_ - lastCaptureFrame_) >= 2u;
        if (canDefer && !dispShown_) {
            displayDeferred_ = true;
            dispShown_ = true;
#ifdef REWINDBOX_PERF
            rb_perf.deferredFrames++;
#endif
            return false;
        }
        if (gRuntime && gRuntime->Is3DComplete(pendingTimelineVal_)) {
            if (!slotHasCpuCopy_[drawSlot_]) {
                EnsureCpuReadbackForSlot(drawSlot_);
            }
            RenderFinish();
            dispShown_ = true;
            return true;
        }
        if (canDefer) {
            displayDeferred_ = true;
            dispShown_ = true;
#ifdef REWINDBOX_PERF
            rb_perf.deferredFrames++;
#endif
            return false;
        }
        return false;
    }

    bool IsDisplayDeferred() const override {
        return displayDeferred_;
    }

    void EndDisplayDeferral() override {
        lastCaptureFrame_ = asyncFrameCounter_;
        displayDeferred_ = false;
    }

    bool CanRenderStayInFlight() const override {
        const bool gpuDirectReady =
            (gRbMetalDirect2D3D.enabled != 0) &&
            (gRbMetalDirect2D3D.fallbackCooldown == 0) &&
            ((gRbMetalDirect2D3D.engine[0].eligible != 0 && gRbMetalDirect2D3D.engine[0].aborted == 0) ||
             gRbMetalDirect2D3D.captureActive != 0) &&
            (_outputFormat == NDSColorFormat_BGR888_Rev) &&
            (_framebufferWidth > GPU_FRAMEBUFFER_NATIVE_WIDTH ||
             _framebufferHeight > GPU_FRAMEBUFFER_NATIVE_HEIGHT) &&
            (colorTex_[dispSlot_] != nil);
        return hasValidDisp_ && (slotHasCpuCopy_[dispSlot_] || gpuDirectReady) && (drawSlot_ != dispSlot_);
    }

    bool IsRenderDoneInFlight() const override {
        return pendingFinish_ && CanRenderStayInFlight() && gRuntime &&
               gRuntime->Is3DComplete(pendingTimelineVal_);
    }

    bool WaitRenderBeforeNext() override {
        return true;
    }

    void ShowLatestRender() override {
        if (pendingFinish_) {
            RenderFinish();
        }
        displayDeferred_ = false;
        if (hasValidDisp_) {
            EnsureCpuReadbackForSlot(dispSlot_);
            if (outColor8888Buf_[dispSlot_]) {
                dispShown_ = true;
                slotToken_[dispSlot_] = gMetalDisplayToken.fetch_add(1, std::memory_order_relaxed);
            }
        }
    }

    Render3DError RenderPowerOff() override {
        if (pendingFinish_) {
            RenderFinish();
        }
        for (int i = 0; i < 2; ++i) {
            if (gRuntime && slotSeq_[i] > 0) {
                gRuntime->Wait3D(slotSeq_[i], 250u);
            }
            if (outColor8888Buf_[i] && gRuntime) {
                gRuntime->UntrackAndDeferRelease(outColor8888Buf_[i]);
            }
            outColor8888Buf_[i] = nil;
            slotToken_[i] = 0;
            slotSeq_[i] = 0;
            slotReadyEventVal_[i] = 0;
            slotHasCpuCopy_[i] = false;
            slotUsedPostTex_[i] = false;
            slotFusedEnhance_[i] = false;
            slotSuperResActive_[i] = false;
            slotFusedShadowMode_[i] = 0u;
            slotFusedAaPreset_[i] = 0u;
            slotFusedUseWBuffer_[i] = 0u;
            slotFusedClearDepth_[i] = 1.0f;
            slotFusedShW_[i] = 1u;
            slotFusedShH_[i] = 1u;
        }
        if (outColor5551Buf_ && gRuntime) {
            gRuntime->UntrackAndDeferRelease(outColor5551Buf_);
        }
        outColor5551Buf_ = nil;
        hasValidDisp_ = false;
        dispShown_ = false;
        displayDeferred_ = false;
        drawSlot_ = 0;
        dispSlot_ = 0;
        cpuReadbackCooldown_ = 0;
        flush16Cooldown_ = 0;
        didWrite5551ThisFrame_ = false;
        cpuCopyIdleFrames_ = 0;
        out5551IdleFrames_ = 0;
        postAuxIdleFrames_ = 0;
        gRbMetalDirect2D3D.rendererReady = 0;
        // Avoid Render3D::RenderPowerOff() which faults 29.49 MiB of unused CPU _3DFramebufferMain/16.
        if (_isPoweredOn) {
            _isPoweredOn = false;
            if (GPU && GPU->GetEngineMain()) {
                GPU->GetEngineMain()->Zero3DFramebuffer16(_framebufferPixCount);
            }
        }
        return RENDER3DERROR_NOERR;
    }

    Render3DError SetFramebufferSize(size_t w, size_t h) override {
        Render3DError err = Render3D::SetFramebufferSize(w, h);
        if (err != RENDER3DERROR_NOERR) return err;
        EnsureTargets(_framebufferWidth, _framebufferHeight);
        return RENDER3DERROR_NOERR;
    }

    Render3DError Reset() override {
        if (gRuntime) gRuntime->WaitIdle();
        ReleaseTextureCache();
        for (int i = 0; i < 2; ++i) {
            if (outColor8888Buf_[i] && gRuntime) {
                gRuntime->UntrackAndDeferRelease(outColor8888Buf_[i]);
            }
            if (postColorTex_[i] && gRuntime) {
                gRuntime->UntrackAndDeferRelease(postColorTex_[i]);
            }
            outColor8888Buf_[i] = nil;
            postColorTex_[i] = nil;
            slotToken_[i] = 0;
            slotSeq_[i] = 0;
            slotReadyEventVal_[i] = 0;
            slotHasCpuCopy_[i] = false;
            slotUsedPostTex_[i] = false;
            slotFusedEnhance_[i] = false;
            slotSuperResActive_[i] = false;
            slotFusedShadowMode_[i] = 0u;
            slotFusedAaPreset_[i] = 0u;
            slotFusedUseWBuffer_[i] = 0u;
            slotFusedClearDepth_[i] = 1.0f;
            slotFusedShW_[i] = 1u;
            slotFusedShH_[i] = 1u;
        }
        if (outColor5551Buf_ && gRuntime) {
            gRuntime->UntrackAndDeferRelease(outColor5551Buf_);
        }
        outColor5551Buf_ = nil;
        ReleaseShadowTargets();
        ReleaseSunShadowTargets();
        ReleasePostScratchTex();
        ReleaseSuperResResources();
        DemotePolyInfoToMemoryless();
        DemoteDepthToMemoryless();
        pendingFinish_ = false;
        displayDeferred_ = false;
        hasValidDisp_ = false;
        dispShown_ = false;
        drawSlot_ = 0;
        dispSlot_ = 0;
        lastCaptureFrame_ = 0;
        asyncFrameCounter_ = 0;
        flush16Cooldown_ = 0;
        cpuReadbackCooldown_ = 0;
        didWrite5551ThisFrame_ = false;
        cpuCopyIdleFrames_ = 0;
        out5551IdleFrames_ = 0;
        postAuxIdleFrames_ = 0;
        shadowIdleFrames_ = 0;
        postScratchIdleFrames_ = 0;
        fusedIdleFrames_ = 0;
        postTexFusedIdleFrames_ = 0;
        hasSunShadowThisFrame_ = false;
        hasActorAoMaskThisFrame_ = false;
        actorAoMaskEmptyThisFrame_ = false;
        shadowCatcherBatches_.clear();
        shadowCatcherClipPos_.clear();
        smoothGroundUp_[0] = 0.0f;
        smoothGroundUp_[1] = 0.766f;
        smoothGroundUp_[2] = -0.643f;
        hasSmoothGroundUp_ = false;
        lastExpGroundUp_[0] = 0.0f;
        lastExpGroundUp_[1] = 0.643f;
        lastExpGroundUp_[2] = -0.766f;
        hasLastExpGroundUp_ = false;
        prevHas3DGroundFloor_ = false;
        hasPrev3DGroundFloor_ = false;
        clearImageHasFloorDepth_ = false;
        backdropTileBatchesThisFrame_ = 0u;
        indoorSunlessActive_ = false;
        indoorSunlessStreak_ = 0u;
        outdoorSunlitStreak_ = 0u;
        smoothShadowSpan_ = 0.0f;
        shadowSpanBucket_ = 0.0f;
        shadowSpanShrinkFrames_ = 0u;
        smoothTunnelBlend_ = 0.0f;
        rawPolyList_ = nullptr;
        rawVertList_ = nullptr;
        rawVertCount_ = 0u;
        gRbMetalDirect2D3D.rendererReady = 0;
        // Mirror Render3D::Reset() without faulting 19.66 MiB of unused CPU _3DFramebufferMain.
        _clearColor6665.color = 0;
        std::memset(&_clearAttributes, 0, sizeof(FragmentAttributes));
        _renderNeedsFinish = false;
        _renderNeedsFlushMain = false;
        _renderNeedsFlush16 = false;
        _isPoweredOn = false;
        texCache.Reset();
        return RENDER3DERROR_NOERR;
    }

    Render3DError VramReconfigureSignal() override {
        // Let DeSmuME's TextureCache mark cached entries suspected-invalid so
        // GetTexture() compares VRAM/palette bytes and sets IsLoadNeeded() only
        // for textures that actually changed (avoiding full GPU cache rebuilds).
        return Render3D::VramReconfigureSignal();
    }

    Render3DError ApplyRenderingSettings(const GFX3D_State& renderState) override {
        Metal3DSettings s{};
        {
            std::lock_guard<std::mutex> lk(gSettingsMutex);
            s = gSettings;
        }
        CommonSettings.GFX3D_Texture = true;
        CommonSettings.GFX3D_EdgeMark = s.edgeMarking;
        CommonSettings.GFX3D_Fog = s.fogEnabled;
        CommonSettings.GFX3D_Renderer_TextureSmoothing = s.textureSmoothing;
        // MetalRender3D upscales textures directly on GPU via compute Anime4K HD (xBRZ fallback) when textureScaling > 1;
        // keep CPU xBRZ scaling at 1 so Render3D never allocates/leaks a dead 16-64 MiB _textureUpscaleBuffer.
        activeTexScale_ = (s.textureScaling == 2u || s.textureScaling == 4u) ? s.textureScaling : 1u;
        activeTexFilterMode_ = (s.textureFilterMode == 3u) ? 3u : 2u;
        // Native (3) strictly bypasses GPU texture upscaling & bilinear smoothing.
        if (activeTexFilterMode_ == 3u) {
            activeTexScale_ = 1u;
            CommonSettings.GFX3D_Renderer_TextureSmoothing = false;
        }
        // Hot-switching filter mode or upscale factor safely evicts mismatched cached textures.
        if (texFilterTrackingInit_ &&
            (prevTexFilterMode_ != activeTexFilterMode_ || prevTexScale_ != activeTexScale_)) {
            for (int i = 0; i < 2; ++i) {
                if (slotSeq_[i] > 0 && gRuntime) {
                    gRuntime->Wait3D(slotSeq_[i], 250u);
                }
            }
            ReleaseTextureCache();
            texCache.Reset();
        }
        prevTexFilterMode_ = activeTexFilterMode_;
        prevTexScale_ = activeTexScale_;
        texFilterTrackingInit_ = true;
        uint32_t reqMsaa = (s.msaaSamples == 4u) ? 4u : ((s.msaaSamples == 2u) ? 2u : 1u);
        if (reqMsaa > 1u && gRuntime && gRuntime->Device() &&
            ![gRuntime->Device() supportsTextureSampleCount:reqMsaa]) {
            reqMsaa = (reqMsaa == 4u && [gRuntime->Device() supportsTextureSampleCount:2u]) ? 2u : 1u;
        }
        activeMsaaSamples_ = reqMsaa;
        activeShadowMode_ = (s.shadowMode >= 2u) ? 2u : s.shadowMode;
        activeSmaaPreset_ = (s.smaaPreset >= 2u) ? 2u : s.smaaPreset;
        activeVisualTheme_ = (s.visualTheme >= 1u && s.visualTheme <= 5u) ? s.visualTheme : 3u;
        activeGameProfile_ = s.gameProfile;
        if (s.hasExplicitLighting) {
            activeAoMode_ = (s.aoMode <= 2u) ? s.aoMode : 0u;
            activeAoDistance_ = std::clamp(s.aoDistance, 0.4f, 3.0f);
            activeSmoothedModels_ = s.smoothedModels;
            activeBillboardModels_ = s.billboardModels;
            activeSunShadows_ = s.sunShadows;
            activeRimLight_ = s.rimLight;
        } else {
            const bool wantLegacy = (activeShadowMode_ > 0u) && (activeVisualTheme_ != 5u);
            activeAoMode_ = (wantLegacy && activeVisualTheme_ != 1u) ? 2u : 0u;
            activeAoDistance_ = 1.2f;
            activeSmoothedModels_ = wantLegacy;
            activeBillboardModels_ = false;
            activeSunShadows_ = wantLegacy;
            activeRimLight_ = wantLegacy;
        }
        wantSuperRes3D_ = (activeSmaaPreset_ > 0u || activeAoMode_ > 0u || activeSunShadows_) &&
                          (activeMsaaSamples_ <= 1u) && (activeVisualTheme_ != 5u);
        CommonSettings.GFX3D_Renderer_TextureScalingFactor = 1;
        return Render3D::ApplyRenderingSettings(renderState);
    }

    Render3DError BeginRender(const GFX3D& engine) override {
        if (!gRuntime || !gRuntime->Device() || !EnsurePipelines()) {
            return RENDER3DERROR_NOERR;
        }
        // Ensure any in-flight 3D GPU submission has completed before we overwrite
        // shared vertex buffers, clear-image textures, or updated cached textures.
        if (pendingFinish_) {
            RenderFinish();
        }
        if (gPressureFlush.exchange(false, std::memory_order_acq_rel)) {
            // Drain any in-flight 3D GPU submission before removing allocations from
            // Metal 4's MTLResidencySet (avoids GPU residency faults on queue3D4_).
            for (int i = 0; i < 2; ++i) {
                if (slotSeq_[i] > 0) {
                    gRuntime->Wait3D(slotSeq_[i], 250u);
                }
            }
            ReleaseTextureCache();
            texCache.Reset();
            ReclaimIdleCpuReadbackBuffers();
            ReclaimIdle5551Buffer();
            if (postAuxIdleFrames_ >= 2u) {
                ReclaimIdlePostAuxTargets();
            }
            if (shadowIdleFrames_ >= 2u) {
                ReleaseShadowTargets();
                ReleaseSunShadowTargets();
                if (postAuxIdleFrames_ >= 2u) {
                    DemoteDepthToMemoryless();
                }
            }
            if (postScratchIdleFrames_ >= 2u) {
                ReleasePostScratchTex();
            }
            ReleaseMsaaTargets();
        }
        EnsureTargets(_framebufferWidth, _framebufferHeight);
        drawSlot_ = hasValidDisp_ ? (1u - dispSlot_) : 0u;
        // Wait ONLY if this exact drawSlot_ (2 frames ago) is still active on queue3D,
        // ensuring vertexBuf_[drawSlot_], texStageBuf_[drawSlot_], clear*Tex_[drawSlot_], and altTexture are safe to write.
#ifdef REWINDBOX_PERF
        const u64 w0 = rb_perf_now();
#endif
        gRuntime->Wait3DSlot(drawSlot_, 250u);
#ifdef REWINDBOX_PERF
        rb_perf.wait3d += rb_perf_now() - w0;
#endif
        ReleaseInFlightTexScratch(drawSlot_);
        pendingTexUpscales_.clear();
        texStageOffset_[drawSlot_] = 0;

        frameCounter_++;
        rawPolyList_ = engine.polylist;
        rawVertList_ = engine.vertList;
        rawVertCount_ = engine.vertListCount;
        _clippedPolyList = engine.clippedPolyList;
        _clippedPolyCount = engine.clippedPolyCount;
        _clippedPolyOpaqueCount = engine.clippedPolyOpaqueCount;
        gLastPolyCount.store(uint32_t(_clippedPolyCount), std::memory_order_relaxed);

        ApplyRenderingSettings(engine.renderState);
        if (didStageTexThisFrame_) {
            texStageIdleFrames_ = 0u;
            didStageTexThisFrame_ = false;
        } else if (texStageBuf_[0] || texStageBuf_[1]) {
            if (texStageIdleFrames_ < 120u) {
                texStageIdleFrames_++;
            }
            const bool anyOversizedStage =
                (texStageBuf_[0] && texStageBuf_[0].length > (8u * 1024u * 1024u)) ||
                (texStageBuf_[1] && texStageBuf_[1].length > (8u * 1024u * 1024u));
            if (activeTexScale_ == 1u || (texStageIdleFrames_ >= 120u && anyOversizedStage)) {
                ReclaimIdleTexStageBuffers();
                texStageIdleFrames_ = 0u;
            }
        } else {
            texStageIdleFrames_ = 0u;
        }
        if (activeMsaaSamples_ == 1u && msaaColorTex_) {
            ReleaseMsaaTargetsIfIdle();
        }
        SetTextureProcessingProperties();

        std::memset(&uniforms_, 0, sizeof(uniforms_));
        uniforms_.enableTexturing = _enableTextureSampling ? 1u : 0u;
        uniforms_.enableAlphaTest = engine.renderState.enableAlphaTest ? 1u : 0u;
        uniforms_.enableFog = _enableFog ? 1u : 0u;
        uniforms_.enableFogAlphaOnly = engine.renderState.enableFogAlphaOnly ? 1u : 0u;
        uniforms_.enableEdgeMark = _enableEdgeMark ? 1u : 0u;
        uniforms_.shadingMode = engine.renderState.shading;
        uniforms_.useWBuffer = engine.renderState.wbuffer ? 1u : 0u;
        uniforms_.clearPolyID = _clearAttributes.opaquePolyID;
        uniforms_.alphaTestRef = float(engine.renderState.alphaTestRef) / 31.0f;
        uniforms_.clearDepth = float(_clearAttributes.depth & 0xFFFFFFu) / 16777215.0f;
        uniforms_.fbWidth = uint32_t(renderW_ > 0u ? renderW_ : _framebufferWidth);
        uniforms_.fbHeight = uint32_t(renderH_ > 0u ? renderH_ : _framebufferHeight);
        uniforms_.texSmoothing = _enableTextureSmoothing ? 1u : 0u;
        uniforms_.jitterNdc[0] = 0.0f;
        uniforms_.jitterNdc[1] = 0.0f;
        uniforms_.jitterNdc[2] = 0.0f;
        uniforms_.jitterNdc[3] = 0.0f;

        useClearImage_ = false;
        clearImageHasFloorDepth_ = false;
        clearColor_[0] = float(_clearColor6665.r) / 63.0f;
        clearColor_[1] = float(_clearColor6665.g) / 63.0f;
        clearColor_[2] = float(_clearColor6665.b) / 63.0f;
        clearColor_[3] = float(_clearColor6665.a) / 31.0f;
        clearDepth_ = double(_clearAttributes.depth & 0xFFFFFFu) / 16777215.0;
        clearFogBit_ = _clearAttributes.isFogged ? 1.0 : 0.0;

        return RENDER3DERROR_NOERR;
    }

    Render3DError UpdateToonTable(const u16* toonTableBuffer) override {
        if (!toonTableBuffer) return RENDER3DERROR_NOERR;
        for (int i = 0; i < 32; ++i) {
            Unpack555ToFloat4(LE_TO_LOCAL_16(toonTableBuffer[i]), uniforms_.toonTable[i], 1.0f);
        }
        return RENDER3DERROR_NOERR;
    }

    Render3DError ClearUsingImage(const u16* __restrict colorBuffer,
                                  const u32* __restrict depthBuffer,
                                  const u8* __restrict fogBuffer,
                                  const u8 opaquePolyID) override {
        if (!gRuntime || !gRuntime->Device() || !colorBuffer || !depthBuffer || !fogBuffer) {
            return RENDER3DERROR_NOERR;
        }
        EnsureClearImageTextures(drawSlot_);
        id<MTLTexture> cCol = clearColorTex_[drawSlot_];
        id<MTLTexture> cDep = clearDepthTex_[drawSlot_];
        id<MTLTexture> cFog = clearFogTex_[drawSlot_];
        if (!cCol || !cDep || !cFog) return RENDER3DERROR_NOERR;

        constexpr size_t kN = GPU_FRAMEBUFFER_NATIVE_WIDTH * GPU_FRAMEBUFFER_NATIVE_HEIGHT;
        clearRgbaScratch_.resize(kN);
        clearDepthScratch_.resize(kN);
        clearFogScratch_.resize(kN);

        uint32_t floorDepthPx = 0u;
        for (size_t i = 0; i < kN; ++i) {
            const u16 c = colorBuffer[i];
            const uint8_t r = uint8_t(((c >> 0) & 0x1F) * 255u / 31u);
            const uint8_t g = uint8_t(((c >> 5) & 0x1F) * 255u / 31u);
            const uint8_t b = uint8_t(((c >> 10) & 0x1F) * 255u / 31u);
            const uint8_t a = (c & 0x8000u) ? 255u : 0u;
            clearRgbaScratch_[i] = uint32_t(r) | (uint32_t(g) << 8) | (uint32_t(b) << 16) | (uint32_t(a) << 24);
            const float cd = float(depthBuffer[i] & 0xFFFFFFu) / 16777215.0f;
            clearDepthScratch_[i] = cd;
            if (cd > 0.0005f && cd < 0.9992f) floorDepthPx++;
            clearFogScratch_[i] = fogBuffer[i] ? 255u : 0u;
        }

        [cCol replaceRegion:MTLRegionMake2D(0, 0, GPU_FRAMEBUFFER_NATIVE_WIDTH, GPU_FRAMEBUFFER_NATIVE_HEIGHT)
                mipmapLevel:0
                  withBytes:clearRgbaScratch_.data()
                bytesPerRow:GPU_FRAMEBUFFER_NATIVE_WIDTH * 4u];
        [cDep replaceRegion:MTLRegionMake2D(0, 0, GPU_FRAMEBUFFER_NATIVE_WIDTH, GPU_FRAMEBUFFER_NATIVE_HEIGHT)
                mipmapLevel:0
                  withBytes:clearDepthScratch_.data()
                bytesPerRow:GPU_FRAMEBUFFER_NATIVE_WIDTH * 4u];
        [cFog replaceRegion:MTLRegionMake2D(0, 0, GPU_FRAMEBUFFER_NATIVE_WIDTH, GPU_FRAMEBUFFER_NATIVE_HEIGHT)
                mipmapLevel:0
                  withBytes:clearFogScratch_.data()
                bytesPerRow:GPU_FRAMEBUFFER_NATIVE_WIDTH];

        uniforms_.clearPolyID = opaquePolyID;
        useClearImage_ = true;
        clearImageHasFloorDepth_ = (floorDepthPx >= 256u);
        return RENDER3DERROR_NOERR;
    }

    Render3DError ClearUsingValues(const FragmentColor& clearColor6665,
                                   const FragmentAttributes& clearAttributes) override {
        useClearImage_ = false;
        clearImageHasFloorDepth_ = false;
        clearColor_[0] = float(clearColor6665.r) / 63.0f;
        clearColor_[1] = float(clearColor6665.g) / 63.0f;
        clearColor_[2] = float(clearColor6665.b) / 63.0f;
        clearColor_[3] = float(clearColor6665.a) / 31.0f;
        clearDepth_ = double(clearAttributes.depth & 0xFFFFFFu) / 16777215.0;
        clearFogBit_ = clearAttributes.isFogged ? 1.0 : 0.0;
        uniforms_.clearPolyID = clearAttributes.opaquePolyID;
        return RENDER3DERROR_NOERR;
    }

    Render3DError RenderGeometry(const GFX3D_State& renderState,
                                 const POLYLIST* /*polyList*/,
                                 const INDEXLIST* /*indexList*/) override {
        batches_.clear();
        sunOffscreenBatches_.clear();
        sunOffscreenClipPos_.clear();
        shadowCatcherBatches_.clear();
        shadowCatcherClipPos_.clear();
        hasSunShadowThisFrame_ = false;
        hasEnhVertsThisFrame_ = false;
        hasActorAoMaskThisFrame_ = false;
        actorAoMaskEmptyThisFrame_ = false;
        hasShadowVolumeThisFrame_ = false;
        allShadowVolumesDarkAchromatic_ = true;
        has3DGroundFloor_ = false;
        useClearImageShadowCatcher_ = false;
        hasZProjFitThisFrame_ = false;
        backdropTileBatchesThisFrame_ = 0u;
        billboardSpans_.clear();
        if (!_clippedPolyList || _clippedPolyCount == 0 || !gRuntime || !gRuntime->Device()) {
            if (!useClearImage_ && activeAoMode_ > 0u) {
                actorAoMaskEmptyThisFrame_ = true;
            }
            indoorSunlessActive_ = false;
            indoorSunlessStreak_ = 0u;
            outdoorSunlitStreak_ = 0u;
            slotIndoorProbePending_[0] = false;
            slotIndoorProbePending_[1] = false;
            return RENDER3DERROR_NOERR;
        }

        const bool wantEnhLighting = (activeSunShadows_ || activeSmoothedModels_ ||
                                      activeBillboardModels_ || activeRimLight_ ||
                                      activeAoMode_ > 0u) &&
                                     (activeMsaaSamples_ == 1u || activeSmaaPreset_ > 0u);
        const bool wantOffscreenSunCasters =
            wantEnhLighting && activeSunShadows_ &&
            (activeVisualTheme_ == 2u || activeVisualTheme_ == 3u || activeVisualTheme_ == 4u) &&
            rawPolyList_ && rawVertList_ && rawVertCount_ > 0u &&
            rawPolyList_->count > 0u && rawPolyList_->count <= POLYLIST_SIZE;
        if (wantOffscreenSunCasters) {
            rawPolyClipState_.assign(rawPolyList_->count, 0u);
        }

        // Fast prepass for exact vertex count so vertices write straight into WriteCombined GPU
        // memory without an intermediate std::vector allocation or memcpy in EndRender().
        size_t totalVerts = 0;
        for (size_t i = 0; i < _clippedPolyCount; ++i) {
            const CPoly& cpoly = _clippedPolyList[i];
            const int vCount = static_cast<int>(cpoly.type);
            if (!cpoly.poly || vCount < 3 || vCount > MAX_CLIPPED_VERTS) continue;
            const POLY& poly = *cpoly.poly;
            if (poly.attribute.SurfaceCullingMode == 0) continue;
            const bool isShadow = (poly.attribute.Mode == POLYGON_MODE_SHADOW);
            const bool isWireframe = poly.isWireframe() && !isShadow;
            totalVerts += isWireframe ? (size_t(vCount) * 2u) : (size_t(vCount - 2) * 3u);
            if (wantOffscreenSunCasters) {
                const size_t rIdx = size_t(cpoly.index);
                if (rIdx < rawPolyList_->count) {
                    bool wasClipped = (cpoly.type != poly.type);
                    if (!wasClipped) {
                        const int rc = (poly.type == POLYGON_TYPE_QUAD) ? 4 : 3;
                        for (int k = 0; k < rc; ++k) {
                            const size_t vIdx = size_t(poly.vertIndexes[k]);
                            if (vIdx >= rawVertCount_) {
                                wasClipped = true;
                                break;
                            }
                            const VERT& rv = rawVertList_[vIdx];
                            const float w = rv.coord[3];
                            if (w <= 1e-4f ||
                                std::fabs(rv.coord[0]) > w ||
                                std::fabs(rv.coord[1]) > w ||
                                std::fabs(rv.coord[2]) > w) {
                                wasClipped = true;
                                break;
                            }
                        }
                    }
                    rawPolyClipState_[rIdx] = wasClipped ? 2u : 1u;
                }
            }
        }
        if (totalVerts == 0) {
            if ((frameCounter_ & 31u) == 0u) {
                texCache.Evict();
            }
            return RENDER3DERROR_NOERR;
        }

        auto isEligibleOffscreenSunPoly = [&](const POLY& poly, int& outRc) -> bool {
            if (poly.attribute.SurfaceCullingMode == 0) return false;
            if (poly.isWireframe()) return false;
            if (poly.attribute.Mode == POLYGON_MODE_SHADOW) return false;
            outRc = (poly.type == POLYGON_TYPE_QUAD) ? 4
                                                     : ((poly.type == POLYGON_TYPE_TRIANGLE) ? 3 : 0);
            if (outRc == 0) return false;
            const bool rTrans = poly.isTranslucent();
            if (rTrans && (poly.attribute.Alpha < 24u || poly.attribute.TranslucentDepthWrite_Enable == 0)) {
                return false;
            }
            float maxAbsNdcX = 0.0f;
            float maxAbsNdcY = 0.0f;
            float sumNdcZ = 0.0f;
            for (int k = 0; k < outRc; ++k) {
                const size_t vIdx = size_t(poly.vertIndexes[k]);
                if (vIdx >= rawVertCount_) return false;
                const VERT& rv = rawVertList_[vIdx];
                const float x = rv.coord[0], y = rv.coord[1], z = rv.coord[2], w = rv.coord[3];
                if (!std::isfinite(x) || !std::isfinite(y) || !std::isfinite(z) || !std::isfinite(w)) {
                    return false;
                }
                if (w <= 1e-3f) return false;
                const float invW = 1.0f / w;
                maxAbsNdcX = std::max(maxAbsNdcX, std::fabs(x * invW));
                maxAbsNdcY = std::max(maxAbsNdcY, std::fabs(y * invW));
                sumNdcZ += 0.5f * (z * invW + 1.0f);
            }
            const float avgNdcZ = sumNdcZ / float(outRc);
            if (maxAbsNdcX > 3.0f || maxAbsNdcY > 3.0f) return false;
            if (avgNdcZ <= 0.0005f || avgNdcZ >= 0.99999f) return false;
            return true;
        };

        static constexpr size_t kMaxOffscreenSunVerts = 8192u;
        static constexpr size_t kMaxShadowCatcherVerts = 768u;
        const bool canSuppressBlobsPre =
            wantEnhLighting && activeSunShadows_ &&
            (activeVisualTheme_ == 2u || activeVisualTheme_ == 3u || activeVisualTheme_ == 4u);
        size_t offscreenSunVerts = 0u;
        if (wantOffscreenSunCasters) {
            const size_t rawCount = rawPolyList_->count;
            for (size_t r = 0u; r < rawCount; ++r) {
                if (rawPolyClipState_[r] == 1u) continue;
                int rc = 0;
                if (!isEligibleOffscreenSunPoly(rawPolyList_->list[r], rc)) continue;
                const size_t addV = size_t(rc - 2) * 3u;
                if (offscreenSunVerts + addV > kMaxOffscreenSunVerts) break;
                offscreenSunVerts += addV;
            }
        }

        const size_t shadowCatcherReserve = canSuppressBlobsPre ? kMaxShadowCatcherVerts : 0u;
        const size_t totalBufVerts = totalVerts + offscreenSunVerts + shadowCatcherReserve;
        const size_t neededBytes = totalBufVerts * sizeof(Nds3DVertex);
        id<MTLBuffer> __strong& vBuf = vertexBuf_[drawSlot_];
        if (!vBuf || vBuf.length < neededBytes) {
            if (vBuf) gRuntime->UntrackAndDeferRelease(vBuf);
            const size_t cap = std::max<size_t>(neededBytes, 1024u * 1024u);
            vBuf = [gRuntime->Device()
                newBufferWithLength:cap
                            options:MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined];
            if (vBuf) {
                vBuf.label = (drawSlot_ == 0) ? @"DesmumeMetal.3D.Vertices.0" : @"DesmumeMetal.3D.Vertices.1";
                gRuntime->TrackResource(vBuf);
            }
        }
        if (!vBuf) return RENDER3DERROR_NOERR;
        Nds3DVertex* __restrict dstVerts = static_cast<Nds3DVertex*>(vBuf.contents);
        size_t vtxWrite = 0;

        static constexpr float k63To255 = 255.0f / 63.0f;
        static constexpr float k31To255 = 255.0f / 31.0f;

        const bool alphaBlendGlobal = renderState.enableAlphaBlending != 0;
        enhClipPos_.clear();
        if (wantEnhLighting) {
            enhClipPos_.reserve(totalVerts);
        }
        batches_.reserve(std::min<size_t>(_clippedPolyCount, 1024u));

        uint32_t lastTexParam = UINT32_MAX;
        uint32_t lastTexPal = UINT32_MAX;
        id<MTLTexture> lastTex = nil;
        bool lastTexOpaque = false;
        bool lastTexDarkBlob = false;
        bool lastTexSoftMask = false;
        uint32_t lastTexLumaStats = 0xFF0000FFu;
        float lastInvW = 1.0f;
        float lastInvH = 1.0f;
        const bool canSuppressBlobs =
            wantEnhLighting && activeSunShadows_ &&
            (activeVisualTheme_ == 2u || activeVisualTheme_ == 3u || activeVisualTheme_ == 4u);
        const bool isZeldaDsGeom = (activeGameProfile_ == METAL3D_GAME_PROFILE_ZELDA_DS);
        const bool isPokemonDsGeom = (activeGameProfile_ == METAL3D_GAME_PROFILE_POKEMON_DS);
        const bool isRaymanDsGeom = (activeGameProfile_ == METAL3D_GAME_PROFILE_RAYMAN_DS);
        const bool isSteepTopDownGeom = isZeldaDsGeom || isPokemonDsGeom;

        for (size_t i = 0; i < _clippedPolyCount; ++i) {
            const CPoly& cpoly = _clippedPolyList[i];
            const int vCount = static_cast<int>(cpoly.type);
            if (!cpoly.poly || vCount < 3 || vCount > MAX_CLIPPED_VERTS) continue;
            const POLY& poly = *cpoly.poly;
            const uint8_t cullMode = poly.attribute.SurfaceCullingMode;
            if (cullMode == 0) continue; // Cull front & back

            const bool isShadow = (poly.attribute.Mode == POLYGON_MODE_SHADOW);
            const uint8_t polyID = uint8_t(poly.attribute.PolygonID & 0x3Fu);
            const bool isTranslucent = (i >= _clippedPolyOpaqueCount);
            const bool isWireframe = poly.isWireframe() && !isShadow;
            const bool polyEnableTex = _enableTextureSampling && !isShadow && (poly.texParam.PackedFormat != TEXMODE_NONE);

            float sumNdcZ = 0.0f;
            for (int k = 0; k < vCount; ++k) {
                const float iw = 1.0f / std::max(std::fabs(cpoly.clipVerts[k].coord[3]), 1e-4f);
                sumNdcZ += 0.5f * (cpoly.clipVerts[k].coord[2] * iw + 1.0f);
            }
            const float avgNdcZ = sumNdcZ / float(vCount);
            const bool isNearHudOverlay = (avgNdcZ <= 0.0005f);
            const bool isFarSkybox = (avgNdcZ >= 0.99999f);
            const bool isScene3D = !isShadow && !isWireframe && !isNearHudOverlay && !isFarSkybox;
            const bool isStrongAlpha = (poly.attribute.Alpha >= ((isSteepTopDownGeom || isRaymanDsGeom) ? 18u : 24u));
            const bool isShadowCaster = isScene3D && !isTranslucent;

            id<MTLTexture> tex = whiteTex_;
            bool texIsOpaque = true;
            bool texIsDarkShadowBlob = false;
            bool texIsAchromaticSoftMask = false;
            uint32_t texLumaStats = 0xFF0000FFu;
            float invW = 1.0f;
            float invH = 1.0f;
            if (polyEnableTex) {
                const uint32_t tp = poly.texParam.value;
                const uint32_t pal = poly.texPalette;
                if (lastTex && tp == lastTexParam && pal == lastTexPal) {
                    tex = lastTex;
                    texIsOpaque = lastTexOpaque;
                    texIsDarkShadowBlob = lastTexDarkBlob;
                    texIsAchromaticSoftMask = lastTexSoftMask;
                    texLumaStats = lastTexLumaStats;
                    invW = lastInvW;
                    invH = lastInvH;
                } else {
                    tex = ResolveMetalTexture(poly, &texIsOpaque, &texIsDarkShadowBlob, &texIsAchromaticSoftMask, &texLumaStats);
                    const uint32_t tw = 8u << poly.texParam.SizeShiftS;
                    const uint32_t th = 8u << poly.texParam.SizeShiftT;
                    invW = 1.0f / float(std::max(1u, tw));
                    invH = 1.0f / float(std::max(1u, th));
                    lastTexParam = tp;
                    lastTexPal = pal;
                    lastTex = tex;
                    lastTexOpaque = texIsOpaque;
                    lastTexDarkBlob = texIsDarkShadowBlob;
                    lastTexSoftMask = texIsAchromaticSoftMask;
                    lastTexLumaStats = texLumaStats;
                    lastInvW = invW;
                    lastInvH = invH;
                }
            }

            const uint32_t wrapS = poly.texParam.RepeatS_Enable
                                       ? (poly.texParam.MirroredRepeatS_Enable ? 2u : 1u)
                                       : 0u;
            const uint32_t wrapT = poly.texParam.RepeatT_Enable
                                       ? (poly.texParam.MirroredRepeatT_Enable ? 2u : 1u)
                                       : 0u;
            const bool singleBitAlpha =
                (poly.texParam.PackedFormat == TEXMODE_I2 ||
                 poly.texParam.PackedFormat == TEXMODE_I4 ||
                 poly.texParam.PackedFormat == TEXMODE_I8 ||
                 poly.texParam.PackedFormat == TEXMODE_4X4 ||
                 poly.texParam.PackedFormat == TEXMODE_16BPP);

            const uint32_t polyAlpha8 =
                isWireframe ? 255u : std::min<uint32_t>(255u, uint32_t(float(poly.attribute.Alpha) * k31To255 + 0.5f));
            const uint32_t alphaShift = polyAlpha8 << 24u;
            const bool depthWrite = !isTranslucent || (poly.attribute.TranslucentDepthWrite_Enable != 0);
            const bool depthEqual = (poly.attribute.DepthEqualTest_Enable != 0);
            const bool blend = isTranslucent && alphaBlendGlobal;
            uint32_t polyMaxC = 0u;
            uint32_t polyMinC = 255u;
            if (canSuppressBlobs && (isShadow || (isScene3D && isTranslucent && !depthWrite && blend))) {
                for (int k = 0; k < vCount; ++k) {
                    const uint32_t r8 = uint32_t(std::clamp(cpoly.clipVerts[k].fcolor[0] * k63To255 + 0.5f, 0.0f, 255.0f));
                    const uint32_t g8 = uint32_t(std::clamp(cpoly.clipVerts[k].fcolor[1] * k63To255 + 0.5f, 0.0f, 255.0f));
                    const uint32_t b8 = uint32_t(std::clamp(cpoly.clipVerts[k].fcolor[2] * k63To255 + 0.5f, 0.0f, 255.0f));
                    polyMaxC = std::max(polyMaxC, std::max(r8, std::max(g8, b8)));
                    polyMinC = std::min(polyMinC, std::min(r8, std::min(g8, b8)));
                }
            }
            const uint32_t texAvgL = texLumaStats & 0xFFu;
            const uint32_t texDarkQ = (texLumaStats >> 8u) & 0xFFu;
            const uint32_t texBrightQ = (texLumaStats >> 24u) & 0xFFu;
            const bool isEmissiveGlowQuad =
                (activeGameProfile_ == METAL3D_GAME_PROFILE_DQM_JOKER || isSteepTopDownGeom || isRaymanDsGeom) &&
                canSuppressBlobs && isScene3D && isTranslucent && !depthWrite && blend &&
                (vCount <= 8) && (polyMaxC >= 160u) &&
                (polyEnableTex
                     ? ((isSteepTopDownGeom || isRaymanDsGeom)
                            ? (!texIsOpaque && texAvgL >= 205u && texBrightQ >= 210u && texDarkQ <= 10u)
                            : (!texIsOpaque && texAvgL >= 155u && texBrightQ >= 155u && texDarkQ <= 40u))
                     : (polyMaxC >= 200u && polyMinC >= 100u));
            const bool isReceiver = isScene3D && (!isTranslucent || isStrongAlpha) && !isEmissiveGlowQuad;
            const bool isTranslucentCaster = isScene3D && isTranslucent && isStrongAlpha && !isEmissiveGlowQuad;

            const uint32_t polyFlags =
                (uint32_t(poly.attribute.PolygonID & 0x3Fu) << 0u) |
                (uint32_t(poly.attribute.Mode & 0x03u) << 6u) |
                (polyEnableTex ? (1u << 8u) : 0u) |
                (poly.attribute.Fog_Enable ? (1u << 9u) : 0u) |
                (isWireframe ? (1u << 10u) : 0u) |
                (poly.attribute.DepthEqualTest_Enable ? (1u << 11u) : 0u) |
                (singleBitAlpha ? (1u << 12u) : 0u) |
                (wrapS << 15u) |
                (wrapT << 17u) |
                (isReceiver ? (1u << 20u) : 0u) |
                ((cullMode == 3u) ? (1u << 21u) : 0u);
            const uint32_t polyChroma = (polyMaxC >= polyMinC) ? (polyMaxC - polyMinC) : 0u;
            if (canSuppressBlobs && isShadow && polyID != 0u) {
                hasShadowVolumeThisFrame_ = true;
                if (!blend || polyMaxC > 96u || polyChroma > 32u) {
                    allShadowVolumesDarkAchromatic_ = false;
                }
            }
            const uint32_t maxDarkBlobChroma = (activeVisualTheme_ == 4u || isSteepTopDownGeom || isRaymanDsGeom) ? 64u : 36u;
            const uint32_t maxSoftMaskC = (activeVisualTheme_ == 4u || isSteepTopDownGeom || isRaymanDsGeom) ? 104u : 72u;
            const uint32_t maxSoftMaskChroma = (activeVisualTheme_ == 4u || isSteepTopDownGeom || isRaymanDsGeom) ? 48u : 24u;
            const bool zeldaDarkTreeBlobTex =
                (isSteepTopDownGeom || isRaymanDsGeom) && polyEnableTex && !texIsOpaque &&
                (texAvgL <= 78u) && (texDarkQ >= 160u) && (texBrightQ <= 12u) &&
                (polyChroma <= 64u);
            const bool blobShadowCandidate =
                canSuppressBlobs && isScene3D && isTranslucent && !depthWrite && blend &&
                (poly.attribute.Mode <= ((isSteepTopDownGeom || isRaymanDsGeom) ? 2u : 1u)) && (vCount <= 8) &&
                (polyEnableTex
                     ? ((texIsDarkShadowBlob && polyChroma <= maxDarkBlobChroma) ||
                        (texIsAchromaticSoftMask && polyMaxC <= maxSoftMaskC && polyChroma <= maxSoftMaskChroma) ||
                        zeldaDarkTreeBlobTex)
                     : (polyMaxC <= maxSoftMaskC && polyChroma <= maxSoftMaskChroma && poly.attribute.Alpha < 31u));
            // Solid opaque polygon guaranteed to have outCol.a == 1.0 everywhere: safe to use
            // the discard-free Z-buffer shader so Apple Silicon TBDR enables hardware HSR/Early-Z.
            const bool noDiscard = !isShadow && !isTranslucent && !blend &&
                                   (poly.attribute.Alpha == 31u || isWireframe) &&
                                   (!polyEnableTex || texIsOpaque);

            const uint32_t firstVtx = uint32_t(vtxWrite);
            auto emitVert = [&](const VERT& v) {
                if (vtxWrite >= totalVerts) return;
                Nds3DVertex& mv = dstVerts[vtxWrite++];
                mv.position[0] = v.coord[0];
                mv.position[1] = v.coord[1];
                mv.position[2] = v.coord[2];
                mv.position[3] = v.coord[3];
                mv.texCoord[0] = v.texcoord[0] * invW;
                mv.texCoord[1] = v.texcoord[1] * invH;
                // ClipperMode_FullColorInterpolate writes interpolated colors to fcolor[0..2] (0..63),
                // leaving integer color[0..2] uninitialized on newly clipped edge vertices.
                const uint32_t r8 = uint32_t(std::clamp(v.fcolor[0] * k63To255 + 0.5f, 0.0f, 255.0f));
                const uint32_t g8 = uint32_t(std::clamp(v.fcolor[1] * k63To255 + 0.5f, 0.0f, 255.0f));
                const uint32_t b8 = uint32_t(std::clamp(v.fcolor[2] * k63To255 + 0.5f, 0.0f, 255.0f));
                mv.colorRgba8 = r8 | (g8 << 8u) | (b8 << 16u) | alphaShift;
                mv.polyFlags = polyFlags;
                if (wantEnhLighting) {
                    enhClipPos_.push_back({v.coord[0], v.coord[1], v.coord[2], v.coord[3]});
                }
            };

            if (isWireframe) {
                for (int k = 0; k < vCount; ++k) {
                    emitVert(cpoly.clipVerts[k]);
                    emitVert(cpoly.clipVerts[(k + 1) % vCount]);
                }
            } else {
                // Triangulate clipped convex polygon fan (0, k, k+1)
                for (int k = 1; k + 1 < vCount; ++k) {
                    emitVert(cpoly.clipVerts[0]);
                    emitVert(cpoly.clipVerts[k]);
                    emitVert(cpoly.clipVerts[k + 1]);
                }
            }

            const uint32_t addedVerts = uint32_t(vtxWrite) - firstVtx;
            if (addedVerts == 0) continue;

            // Merge consecutive batches with identical pipeline/stencil/texture/viewport state.
            // Keep blobShadowCandidate polygons unmerged so each disc's spatial extent is verified individually.
            if (!batches_.empty() && !blobShadowCandidate && !batches_.back().blobShadowCandidate) {
                DrawBatch& prev = batches_.back();
                if (prev.texture == tex &&
                    prev.viewportVal == poly.viewport &&
                    prev.cullMode == cullMode &&
                    prev.polyID == polyID &&
                    prev.isShadow == isShadow &&
                    prev.isTranslucent == isTranslucent &&
                    prev.blend == blend &&
                    prev.depthEqual == depthEqual &&
                    prev.depthWrite == depthWrite &&
                    prev.wireframe == isWireframe &&
                    prev.noDiscard == noDiscard &&
                    prev.isShadowCaster == isShadowCaster &&
                    prev.isTranslucentCaster == isTranslucentCaster) {
                    prev.vertexCount += addedVerts;
                    continue;
                }
            }

            DrawBatch b{};
            b.firstVertex = firstVtx;
            b.vertexCount = addedVerts;
            b.texture = tex;
            b.viewportVal = poly.viewport;
            b.cullMode = cullMode;
            b.polyID = polyID;
            b.isShadow = isShadow;
            b.isTranslucent = isTranslucent;
            b.blend = blend;
            b.depthEqual = depthEqual;
            b.depthWrite = depthWrite;
            b.wireframe = isWireframe;
            b.noDiscard = noDiscard;
            b.isShadowCaster = isShadowCaster;
            b.isTranslucentCaster = isTranslucentCaster;
            b.blobShadowCandidate = blobShadowCandidate;
            b.suppressBlobShadow = false;
            b.texLumaStats = texLumaStats;
            batches_.push_back(b);

            if (wantEnhLighting && activeBillboardModels_ && isScene3D && polyEnableTex &&
                !texIsOpaque && !isWireframe && !isShadow && vCount >= 3 && vCount <= 6) {
                billboardSpans_.push_back({firstVtx, addedVerts, uint32_t(batches_.size() - 1u), polyFlags});
            }
        }

        const size_t mainVerts = vtxWrite;
        if (wantOffscreenSunCasters && offscreenSunVerts > 0u) {
            sunOffscreenClipPos_.reserve(offscreenSunVerts);
            const size_t rawCount = rawPolyList_->count;
            for (size_t r = 0u; r < rawCount; ++r) {
                if (rawPolyClipState_[r] == 1u) continue;
                const POLY& poly = rawPolyList_->list[r];
                int rc = 0;
                if (!isEligibleOffscreenSunPoly(poly, rc)) continue;
                const size_t addV = size_t(rc - 2) * 3u;
                if (vtxWrite + addV > totalBufVerts) break;

                const bool polyEnableTex = _enableTextureSampling && (poly.texParam.PackedFormat != TEXMODE_NONE);
                id<MTLTexture> tex = whiteTex_;
                bool texIsOpaque = true;
                float invW = 1.0f;
                float invH = 1.0f;
                if (polyEnableTex) {
                    const uint32_t tp = poly.texParam.value;
                    const uint32_t pal = poly.texPalette;
                    if (lastTex && tp == lastTexParam && pal == lastTexPal) {
                        tex = lastTex;
                        texIsOpaque = lastTexOpaque;
                        invW = lastInvW;
                        invH = lastInvH;
                    } else {
                        tex = ResolveMetalTexture(poly, &texIsOpaque);
                        const uint32_t tw = 8u << poly.texParam.SizeShiftS;
                        const uint32_t th = 8u << poly.texParam.SizeShiftT;
                        invW = 1.0f / float(std::max(1u, tw));
                        invH = 1.0f / float(std::max(1u, th));
                        lastTexParam = tp;
                        lastTexPal = pal;
                        lastTex = tex;
                        lastTexOpaque = texIsOpaque;
                        lastInvW = invW;
                        lastInvH = invH;
                    }
                }

                const uint32_t wrapS = poly.texParam.RepeatS_Enable
                                           ? (poly.texParam.MirroredRepeatS_Enable ? 2u : 1u)
                                           : 0u;
                const uint32_t wrapT = poly.texParam.RepeatT_Enable
                                           ? (poly.texParam.MirroredRepeatT_Enable ? 2u : 1u)
                                           : 0u;
                const bool singleBitAlpha =
                    (poly.texParam.PackedFormat == TEXMODE_I2 ||
                     poly.texParam.PackedFormat == TEXMODE_I4 ||
                     poly.texParam.PackedFormat == TEXMODE_I8 ||
                     poly.texParam.PackedFormat == TEXMODE_4X4 ||
                     poly.texParam.PackedFormat == TEXMODE_16BPP);
                const uint32_t polyFlags =
                    (polyEnableTex ? (1u << 8u) : 0u) |
                    (singleBitAlpha ? (1u << 12u) : 0u) |
                    (wrapS << 15u) |
                    (wrapT << 17u);
                const bool rTrans = poly.isTranslucent();
                const bool noDiscard = !rTrans && (poly.attribute.Alpha == 31u) && (!polyEnableTex || texIsOpaque);

                const uint32_t firstVtx = uint32_t(vtxWrite);
                auto emitOffscreenVert = [&](const VERT& v) {
                    if (vtxWrite >= totalBufVerts) return;
                    Nds3DVertex& mv = dstVerts[vtxWrite++];
                    mv.position[0] = v.coord[0];
                    mv.position[1] = v.coord[1];
                    mv.position[2] = v.coord[2];
                    mv.position[3] = v.coord[3];
                    mv.texCoord[0] = v.texcoord[0] * invW;
                    mv.texCoord[1] = v.texcoord[1] * invH;
                    mv.colorRgba8 = 0xFFFFFFFFu;
                    mv.polyFlags = polyFlags;
                    sunOffscreenClipPos_.push_back({v.coord[0], v.coord[1], v.coord[2], v.coord[3]});
                };

                for (int k = 1; k + 1 < rc; ++k) {
                    emitOffscreenVert(rawVertList_[poly.vertIndexes[0]]);
                    emitOffscreenVert(rawVertList_[poly.vertIndexes[k]]);
                    emitOffscreenVert(rawVertList_[poly.vertIndexes[k + 1]]);
                }
                const uint32_t addedVerts = uint32_t(vtxWrite) - firstVtx;
                if (addedVerts == 0u) continue;

                if (!sunOffscreenBatches_.empty()) {
                    DrawBatch& prev = sunOffscreenBatches_.back();
                    if (prev.noDiscard == noDiscard && (noDiscard || prev.texture == tex)) {
                        prev.vertexCount += addedVerts;
                        continue;
                    }
                }
                DrawBatch sb{};
                sb.firstVertex = firstVtx;
                sb.vertexCount = addedVerts;
                sb.texture = tex;
                sb.noDiscard = noDiscard;
                sb.isShadowCaster = true;
                sunOffscreenBatches_.push_back(sb);
            }
        }

        if (wantEnhLighting && mainVerts > 0u && enhClipPos_.size() == mainVerts && !batches_.empty()) {
            hasEnhVertsThisFrame_ = true;
            BuildEnhancedLighting(mainVerts, enhClipPos_.data(), dstVerts, vtxWrite, totalBufVerts);
        } else if (batches_.empty() && !useClearImage_ && activeAoMode_ > 0u) {
            actorAoMaskEmptyThisFrame_ = true;
        }
        {
            uint64_t ndVerts = 0;
            for (const DrawBatch& b : batches_) {
                if (b.noDiscard) ndVerts += uint64_t(b.vertexCount);
            }
            gDiag.frames.fetch_add(1u, std::memory_order_relaxed);
            gDiag.sumVerts.fetch_add(uint64_t(vtxWrite), std::memory_order_relaxed);
            gDiag.sumNoDiscVerts.fetch_add(ndVerts, std::memory_order_relaxed);
            gDiag.sumBatches.fetch_add(uint64_t(batches_.size()), std::memory_order_relaxed);
            gDiag.lastScaledTexBytes.store(scaledTexBytes_, std::memory_order_relaxed);
            gDiag.lastTexScale.store(activeTexScale_, std::memory_order_relaxed);
            gDiag.lastTexFilter.store(activeTexFilterMode_, std::memory_order_relaxed);
        }

        // Keep DeSmuME's CPU TextureCache bounded (amortized every 32 frames) and evict stale GPU textures
        if ((frameCounter_ & 31u) == 0u) {
            texCache.Evict();
        }
        if ((frameCounter_ & 127u) == 0u && texMap_.size() > 128u) {
            EvictOldTextures();
        }
        return RENDER3DERROR_NOERR;
    }

    Render3DError RenderEdgeMarking(const u16* colorTable, const bool /*useAntialias*/) override {
        if (!colorTable) return RENDER3DERROR_NOERR;
        for (int i = 0; i < 8; ++i) {
            Unpack555ToFloat4(LE_TO_LOCAL_16(colorTable[i]), uniforms_.edgeColor[i], 1.0f);
        }
        return RENDER3DERROR_NOERR;
    }

    Render3DError RenderFog(const u8* densityTable,
                            const u32 color,
                            const u16 offset,
                            const u8 shift,
                            const bool alphaOnly) override {
        const u32 c = LE_TO_LOCAL_32(color);
        Unpack555ToFloat4(u16(c & 0x7FFFu), uniforms_.fogColor, float((c >> 16) & 0x1Fu) / 31.0f);
        uniforms_.enableFogAlphaOnly = alphaOnly ? 1u : 0u;
        uniforms_.fogOffset = float(uint32_t(offset & 0x7FFFu) << 9u) / 16777215.0f;
        const uint32_t stepInt = (0x400u >> std::min<uint8_t>(shift, 10u)) << 9u;
        uniforms_.fogStep = float(stepInt) / 16777215.0f;
        if (densityTable) {
            for (int i = 0; i < 32; ++i) {
                uniforms_.fogDensity[i] = float(densityTable[i] & 0x7Fu) / 127.0f;
            }
        }
        return RENDER3DERROR_NOERR;
    }

    Render3DError EndRender(const u64 /*frameCount*/) override {
        const uint32_t slot = drawSlot_ & 1u;
        id<MTLTexture> cTex = colorTex_[slot];
        if (!gRuntime || !gRuntime->Device() || !cTex || !polyInfoTex_ || !depthTex_[0] || !stencilTex_) {
            return RENDER3DERROR_NOERR;
        }

        @autoreleasepool {
            bool wantCpuCopy = (gRbMetalDirect2D3D.enabled == 0) ||
                               (gRbMetalDirect2D3D.fallbackCooldown > 0) ||
                               (cpuReadbackCooldown_ > 0) ||
                               (flush16Cooldown_ > 0) ||
                               (_outputFormat != NDSColorFormat_BGR888_Rev) ||
                               IsFramebufferNativeSize();
            if (cpuReadbackCooldown_ > 0u) {
                cpuReadbackCooldown_--;
            }

            const bool isSubResSuperRes =
                (renderW_ > 0u && renderH_ > 0u && renderW_ < targetW_ && renderH_ < targetH_) &&
                (postEnhanceRenderPso_ != nil) && (mfxAlphaMergePso_ != nil);
            const bool needPostAux = (uniforms_.enableEdgeMark != 0u) || (uniforms_.enableFog != 0u) ||
                                     (wantCpuCopy && !postCopyFastPso_);
            const bool hasPostEnhance = (postEnhanceRenderPso_ != nil) || (postEnhancePso_ != nil);
            const bool needAa = (activeSmaaPreset_ > 0u) && (postCopyFastPso_ != nil) &&
                                hasPostEnhance;
            const bool wantAo = (activeAoMode_ > 0u) && !actorAoMaskEmptyThisFrame_;
            const bool wantSunShadows = activeSunShadows_;
            bool needShadows = wantAo &&
                               (postCopyFastPso_ != nil) &&
                               (shadowDepthDownPso_ != nil) && (shadowMapPso_ != nil) &&
                               (shadowBlurHPso_ != nil) && (shadowBlurVPso_ != nil) && hasPostEnhance;

            if (needPostAux) {
                postAuxIdleFrames_ = 0u;
                if (polyInfoMemoryless_) {
                    UpgradePolyInfoToPrivate();
                    if (!polyInfoTex_) return RENDER3DERROR_NOERR;
                }
                if (depthMemoryless_) {
                    UpgradeDepthToPrivate();
                    if (!depthTex_[0]) return RENDER3DERROR_NOERR;
                }
            } else {
                if (postAuxIdleFrames_ < 181u) {
                    postAuxIdleFrames_++;
                }
                if (postAuxIdleFrames_ > 180u && !polyInfoMemoryless_) {
                    DemotePolyInfoToMemoryless();
                }
            }

            if (needShadows) {
                shadowIdleFrames_ = 0u;
                if (depthMemoryless_) {
                    UpgradeDepthToPrivate();
                }
                if (!depthTex_[0] || !EnsureShadowTargets(false)) {
                    needShadows = false;
                }
            } else {
                if (shadowIdleFrames_ < 181u) {
                    shadowIdleFrames_++;
                }
                if (shadowIdleFrames_ > 180u &&
                    (shadowTexA_[0] != nil || shadowTexA_[1] != nil || shadowTexB_ != nil ||
                     aoMaskTex_ != nil || (!wantSunShadows && sunShadowTex_ != nil))) {
                    ReleaseShadowTargetsIfIdle();
                    if (!wantSunShadows) {
                        const bool keepNormals = activeSmoothedModels_ || activeBillboardModels_ || activeRimLight_;
                        ReleaseSunShadowTargetsIfIdle(!keepNormals);
                    }
                }
            }

            bool needEnhance = needShadows || needAa || isSubResSuperRes;
            if (!needPostAux && !needShadows && !isSubResSuperRes && postAuxIdleFrames_ > 180u && shadowIdleFrames_ > 180u) {
                if (!depthMemoryless_) {
                    DemoteDepthToMemoryless();
                }
            }
            if (!needPostAux && !needEnhance && postAuxIdleFrames_ > 180u && shadowIdleFrames_ > 180u) {
                if (postColorTex_[0] != nil || postColorTex_[1] != nil) {
                    ReclaimIdlePostAuxTargets();
                }
            }

            const bool fogOnlyPost = (uniforms_.enableFog != 0u) && (uniforms_.enableEdgeMark == 0u);
            id<MTLComputePipelineState> activePostTexPso =
                (fogOnlyPost && postFogOnlyTexPso_) ? postFogOnlyTexPso_ : postComputeTexPso_;
            id<MTLComputePipelineState> activePostCpuPso =
                (fogOnlyPost && postFogOnlyPso_) ? postFogOnlyPso_ : postComputePso_;

            const bool needEdgeOrFog = (uniforms_.enableEdgeMark != 0u) || (uniforms_.enableFog != 0u);
            bool runTexPostChain = false;
            uint32_t gpuPostStages = 0u;
            if (needEnhance) {
                const bool canEdgeTex = needEdgeOrFog && (activePostTexPso != nil);
                // Fused single full-res pass handles Shadows + AA together (1 stage instead of 2)
                gpuPostStages = (canEdgeTex ? 1u : 0u) + 1u;
                runTexPostChain = true;
            } else if (!wantCpuCopy && needPostAux) {
                if (activePostTexPso != nil) {
                    gpuPostStages = 1u;
                    runTexPostChain = true;
                } else {
                    wantCpuCopy = true;
                }
            }

            id<MTLTexture> postTex = nil;
            bool wantRenderEnhance = false;
            bool fusedEnhanceThisFrame = false;
            if (runTexPostChain) {
                if (gpuPostStages >= 2u) {
                    postScratchIdleFrames_ = 0u;
                    EnsurePostScratchTex();
                    if (!postScratchTex_) {
                        needShadows = false;
                        needEnhance = false;
                        gpuPostStages = (needEdgeOrFog && activePostTexPso) ? 1u : 0u;
                        runTexPostChain = (!wantCpuCopy && gpuPostStages > 0u);
                    }
                }
                if (runTexPostChain) {
                    wantRenderEnhance = needEnhance && (postEnhanceRenderPso_ != nil);
                    const bool wantFused = wantRenderEnhance && !wantCpuCopy && !needEdgeOrFog &&
                                           !isSubResSuperRes &&
                                           !(needShadows && hasActorAoMaskThisFrame_) &&
                                           (activeMsaaSamples_ <= 1u) &&
                                           gAllowFusedPostEnhance.load(std::memory_order_acquire) &&
                                           (gRbMetalDirect2D3D.captureActive == 0u) &&
                                           (gRbMetalDirect2D3D.engine[0].eligible != 0u) &&
                                           (gRbMetalDirect2D3D.engine[0].aborted == 0u);
                    if (wantFused) {
                        bool dualOk = true;
                        if (needShadows) {
                            dualOk = EnsureDualDepthTarget() && EnsureShadowTargets(true);
                        }
                        if (dualOk) {
                            fusedEnhanceThisFrame = true;
                            if (fusedIdleFrames_ > 0u) fusedIdleFrames_ = 0u;
                            if (postColorTex_[0] != nil || postColorTex_[1] != nil) {
                                if (++postTexFusedIdleFrames_ > 180u &&
                                    !slotUsedPostTex_[0] && !slotUsedPostTex_[1]) {
                                    ReleasePostColorTexturesIfIdle();
                                    postTexFusedIdleFrames_ = 0u;
                                }
                            }
                        }
                    }
                    if (!fusedEnhanceThisFrame) {
                        postTexFusedIdleFrames_ = 0u;
                        if (++fusedIdleFrames_ > 180u &&
                            !slotFusedEnhance_[0] && !slotFusedEnhance_[1]) {
                            ReleaseDualEnhanceTargetsIfIdle();
                            fusedIdleFrames_ = 0u;
                        }
                        EnsurePostColorTex(slot, !wantRenderEnhance);
                        postTex = postColorTex_[slot];
                        if (!postTex) {
                            runTexPostChain = false;
                            needShadows = false;
                            needEnhance = false;
                            wantRenderEnhance = false;
                            gpuPostStages = 0u;
                            if (!wantCpuCopy && needPostAux) wantCpuCopy = true;
                        }
                    }
                }
            }
            const bool useRenderEnhance =
                (fusedEnhanceThisFrame && wantRenderEnhance) ||
                (wantRenderEnhance && postTex && !postColorWritable_[slot]);
            id<MTLTexture> activeDepthTex = (depthTex_[1] != nil) ? depthTex_[slot] : depthTex_[0];
            id<MTLTexture> activeShadowTexA = (shadowTexA_[1] != nil) ? shadowTexA_[slot] : shadowTexA_[0];
            if (gpuPostStages < 2u) {
                if (postScratchIdleFrames_ < 181u) {
                    postScratchIdleFrames_++;
                }
                if (postScratchIdleFrames_ > 180u && postScratchTex_ != nil) {
                    ReleasePostScratchTexIfIdle();
                }
            }

            id<MTLBuffer> outBuf = nil;
            if (wantCpuCopy) {
                cpuCopyIdleFrames_ = 0u;
                EnsureOut8888Buffer(slot);
                outBuf = outColor8888Buf_[slot];
                if (!outBuf) return RENDER3DERROR_NOERR;
            } else {
                if (cpuCopyIdleFrames_ < 181u) {
                    cpuCopyIdleFrames_++;
                }
                if (cpuCopyIdleFrames_ > 180u &&
                    (outColor8888Buf_[0] != nil || outColor8888Buf_[1] != nil)) {
                    ReclaimIdleCpuReadbackBuffers();
                }
            }

            const bool want5551 = wantCpuCopy && (flush16Cooldown_ > 0u);
            if (flush16Cooldown_ > 0u) {
                flush16Cooldown_--;
            }
            if (want5551) {
                out5551IdleFrames_ = 0u;
                EnsureOut5551Buffer();
            } else if (flush16Cooldown_ == 0u) {
                if (out5551IdleFrames_ < 181u) {
                    out5551IdleFrames_++;
                }
                if (out5551IdleFrames_ > 180u && outColor5551Buf_ != nil) {
                    ReclaimIdle5551Buffer();
                }
            }
            const bool actualWrite5551 = want5551 && (outColor5551Buf_ != nil);
            uniforms_.write5551 = actualWrite5551 ? 1u : 0u;
            didWrite5551ThisFrame_ = actualWrite5551;
            id<MTLBuffer> out16Buf = actualWrite5551 ? outColor5551Buf_ : outBuf;
            id<MTLBuffer> vBuf = vertexBuf_[slot];
            id<MTLTexture> cClr = clearColorTex_[slot];
            id<MTLTexture> cDep = clearDepthTex_[slot];
            id<MTLTexture> cFog = clearFogTex_[slot];

            // Segment 60 iPhone proof (IPA 1007, DQM Joker): without native per-vertex DS motion vectors,
            // optical-flow MTL4FXTemporalScaler + Halton vertex jitter costs u=9..28 ms (+680 MiB RAM),
            // drops native cadence to 32..50 FPS, and causes intro texture trembling & hair/railing ghosting.
            // Route 3D Mode Qualite (~67%) cleanly through jitter-free MetalFX Spatial Scaler (up=S).
            const bool sceneEligibleForTemporal = false;
            if (isSubResSuperRes) {
                EnsureSuperResResources(sceneEligibleForTemporal);
            } else if (mfxInTex_ || mfxUpOutTex_ || mfxTemporalScaler_ || mfxSpatialScaler_) {
                if ((slotSeq_[0] == 0 || gRuntime->Is3DComplete(slotSeq_[0])) &&
                    (slotSeq_[1] == 0 || gRuntime->Is3DComplete(slotSeq_[1]))) {
                    ReleaseSuperResResources();
                }
            }
            const bool useTemporalThisFrame =
                sceneEligibleForTemporal && (mfxTemporalScaler_ != nil) &&
                (mfxInTex_ != nil) && (mfxUpOutTex_ != nil) && (mfxMotionTex_ != nil) &&
                (mfxLuma4Tex_[0] != nil) && (mfxLuma4Tex_[1] != nil) &&
                (mfxLuma16Tex_[0] != nil) && (mfxLuma16Tex_[1] != nil) &&
                (mfxCoarseMvBuf_ != nil) && (mfxFineMvBuf_ != nil) &&
                (mfxCutCounterBuf_ != nil) && (mfxCutFlagBuf_[slot] != nil) &&
                (mfxLumaPso_ != nil) && (mfxCoarsePso_ != nil) &&
                (mfxFinePso_ != nil) && (mfxUpsampleMvPso_ != nil);
            const bool useSpatialThisFrame =
                isSubResSuperRes && !useTemporalThisFrame &&
                (mfxSpatialScaler_ != nil) && (mfxInTex_ != nil) && (mfxUpOutTex_ != nil);
            const bool runSuperResThisFrame =
                isSubResSuperRes && (mfxInTex_ != nil) && (postTex != nil) && useRenderEnhance;

            float mfxJitterX = 0.0f;
            float mfxJitterY = 0.0f;
            bool mfxTemporalReset = false;
            uint32_t mfxCurrLuma = mfxLumaPhase_ & 1u;
            uint32_t mfxPrevLuma = 1u - mfxCurrLuma;
            if (useTemporalThisFrame) {
                static constexpr float kHalton8[8][2] = {
                    { 0.000000f, -0.166667f},
                    {-0.250000f,  0.166667f},
                    { 0.250000f, -0.388889f},
                    {-0.375000f, -0.055556f},
                    { 0.125000f,  0.277778f},
                    {-0.125000f, -0.277778f},
                    { 0.375000f,  0.055556f},
                    {-0.437500f,  0.388889f},
                };
                const uint32_t prevSlot = 1u - slot;
                bool gpuCut = false;
                if (mfxCutFlagBuf_[prevSlot] &&
                    (slotSeq_[prevSlot] == 0 || gRuntime->Is3DComplete(slotSeq_[prevSlot]))) {
                    gpuCut = (static_cast<const uint32_t*>(mfxCutFlagBuf_[prevSlot].contents)[0] != 0u);
                }
                const uint32_t curVtx = uint32_t(batches_.empty() ? 0u : (batches_.back().firstVertex + batches_.back().vertexCount));
                const bool cpuCut = !mfxPrevTemporalValid_ || mfxTemporalForceReset_ ||
                                    (hasPrev3DGroundFloor_ && (has3DGroundFloor_ != prevHas3DGroundFloor_)) ||
                                    (mfxPrevVtxCount_ > 0u &&
                                     (curVtx == 0u || (std::abs(int(curVtx) - int(mfxPrevVtxCount_)) > std::max<int>(1200, int(mfxPrevVtxCount_) * 2 / 3))));
                mfxTemporalReset = cpuCut || gpuCut;
                mfxTemporalForceReset_ = false;
                static_cast<uint32_t*>(mfxCutFlagBuf_[slot].contents)[0] = 0u;
                mfxPrevVtxCount_ = curVtx;
                mfxCurrLuma = mfxTemporalReset ? 0u : ((mfxLumaPhase_ + 1u) & 1u);
                mfxPrevLuma = 1u - mfxCurrLuma;
                mfxLumaPhase_ = mfxCurrLuma;
                const uint32_t jIdx = mfxTemporalReset ? 0u : ((mfxJitterIdx_ + 1u) & 7u);
                mfxJitterIdx_ = jIdx;
                mfxJitterX = kHalton8[jIdx][0];
                mfxJitterY = kHalton8[jIdx][1];
                uniforms_.jitterNdc[0] = (2.0f * mfxJitterX) / float(renderW_);
                uniforms_.jitterNdc[1] = (-2.0f * mfxJitterY) / float(renderH_);
                mfxPrevTemporalValid_ = true;
            } else {
                uniforms_.jitterNdc[0] = 0.0f;
                uniforms_.jitterNdc[1] = 0.0f;
                mfxPrevTemporalValid_ = false;
            }
            uniforms_.fbWidth = uint32_t(renderW_ > 0u ? renderW_ : _framebufferWidth);
            uniforms_.fbHeight = uint32_t(renderH_ > 0u ? renderH_ : _framebufferHeight);

            Frame3DPacket pkt = gRuntime->Begin3DFrame(slot, @"DesmumeMetal.3D");

            UniformSlice uSlice = gRuntime->Alloc3DUniform(slot, sizeof(uniforms_));
            if (uSlice.cpuPtr) {
                std::memcpy(uSlice.cpuPtr, &uniforms_, sizeof(uniforms_));
            }
            Nds3DFrameUniforms copyUniforms = uniforms_;
            copyUniforms.fbWidth = uint32_t(targetW_ > 0u ? targetW_ : _framebufferWidth);
            copyUniforms.fbHeight = uint32_t(targetH_ > 0u ? targetH_ : _framebufferHeight);
            UniformSlice copyUSlice = uSlice;
            if (wantCpuCopy && (copyUniforms.fbWidth != uniforms_.fbWidth || copyUniforms.fbHeight != uniforms_.fbHeight)) {
                copyUSlice = gRuntime->Alloc3DUniform(slot, sizeof(copyUniforms));
                if (copyUSlice.cpuPtr) {
                    std::memcpy(copyUSlice.cpuPtr, &copyUniforms, sizeof(copyUniforms));
                }
            }
            Nds3DShadowParams shParams{};
            UniformSlice shSlice{};
            const uint32_t themeBits = (activeVisualTheme_ & 7u) << 3u;
            const bool needShadowComputeGlobal =
                runTexPostChain && (postTex || fusedEnhanceThisFrame) && (gpuPostStages > 0u) &&
                needShadows && (activeShadowTexA != nil) && (shadowTexB_ != nil);
            const bool useActorAoMask =
                needShadowComputeGlobal && hasActorAoMaskThisFrame_ &&
                (aoMaskTex_ != nil) && (aoMaskDepthTex_ != nil) &&
                (aoMaskOpaquePso_ != nil) && (aoMaskAlphaPso_ != nil) &&
                (dssAoMask_ != nil) && (vBuf != nil) && !batches_.empty();
            const uint32_t effAaPreset =
                needAa
                    ? ((activeGameProfile_ == METAL3D_GAME_PROFILE_SUIKODEN_TIERKREIS &&
                        activeSmaaPreset_ >= 2u)
                           ? 3u
                           : activeSmaaPreset_)
                    : 0u;
            if (needEnhance) {
                shParams.fbWidth = uint32_t(renderW_ > 0u ? renderW_ : _framebufferWidth);
                shParams.fbHeight = uint32_t(renderH_ > 0u ? renderH_ : _framebufferHeight);
                shParams.shWidth = (needShadows && activeShadowTexA) ? uint32_t(activeShadowTexA.width) : 1u;
                shParams.shHeight = (needShadows && activeShadowTexA) ? uint32_t(activeShadowTexA.height) : 1u;
                shParams.useWBuffer = uniforms_.useWBuffer;
                // Bit 4 ensures cool-tinted AO shading in both nds_3d.metal and nds_presentation.metal even when Sun shadows are OFF.
                shParams.shadowMode = needShadows ? ((activeAoMode_ & 3u) | 4u | themeBits) : 0u;
                shParams.aaPreset = effAaPreset;
                shParams.clearDepth = uniforms_.clearDepth;
                shParams.aoDistance = activeAoDistance_;
                shParams.aoMode = needShadows ? activeAoMode_ : 0u;
                shParams.pad0 = (useActorAoMask ? 1u : 0u) | (runSuperResThisFrame ? 2u : 0u);
                shSlice = gRuntime->Alloc3DUniform(slot, sizeof(shParams));
                if (shSlice.cpuPtr) {
                    std::memcpy(shSlice.cpuPtr, &shParams, sizeof(shParams));
                }
            }

            const bool use1Mrt = !needPostAux &&
                                 geomOpaque1MrtPso_ && geomBlend1MrtPso_ && geomShadowStencil1MrtPso_ &&
                                 geomOpaqueZBuf1MrtPso_ && geomBlendZBuf1MrtPso_ && geomShadowStencilZBuf1MrtPso_ &&
                                 clearImage1MrtPso_;
            const int msaaIdx = (activeMsaaSamples_ == 4u) ? 1 : ((activeMsaaSamples_ == 2u) ? 0 : -1);
            const bool canResolveMsaaDepth =
                !needShadows || [gRuntime->Device() supportsFamily:MTLGPUFamilyApple5];
            // Never stack redundant 2x/4x MSAA on top of post-process AA at high resolution.
            const bool useMsaa = use1Mrt && !needAa && canResolveMsaaDepth && (msaaIdx >= 0) &&
                                 EnsureMsaaPipelines(activeMsaaSamples_) &&
                                 EnsureMsaaTargets(_framebufferWidth, _framebufferHeight, activeMsaaSamples_);
            const bool wantAnyEnh = activeSunShadows_ || activeSmoothedModels_ || activeBillboardModels_ || activeRimLight_;
            const bool runSunShadowPass =
                activeSunShadows_ && hasSunShadowThisFrame_ && EnsureSunShadowTarget(ActiveSunShadowMapSize());
            const bool useEnhLighting = wantAnyEnh && !useMsaa && hasEnhVertsThisFrame_ &&
                                        (smoothNormalBuf_[slot] != nil) &&
                                        EnsureEnhancedPipelines() &&
                                        (runSunShadowPass || EnsureDummySunDepthTex());
            id<MTLTexture> activeSunTex = (runSunShadowPass && sunShadowTex_) ? sunShadowTex_ : dummySunDepthTex_;
            UniformSlice enhSlice{};
            if (useEnhLighting) {
                enhSlice = gRuntime->Alloc3DUniform(slot, sizeof(enhUniforms_));
                if (enhSlice.cpuPtr) {
                    std::memcpy(enhSlice.cpuPtr, &enhUniforms_, sizeof(enhUniforms_));
                }
            }
            const bool needIndoorProbe =
                useEnhLighting && (activeVisualTheme_ == 4u) && !has3DGroundFloor_ &&
                (backdropTileBatchesThisFrame_ >= 4u) && (indoorProbePso_ != nil) &&
                EnsureIndoorProbeBuffers() && (indoorProbeBuf_[slot] != nil);
            Nds3DIndoorProbeParams probeParams{};
            UniformSlice probeSlice{};
            if (needIndoorProbe) {
                const float clearLuma = 0.25f * clearColor_[0] + 0.50f * clearColor_[1] + 0.25f * clearColor_[2];
                probeParams.clearIsBlack = (clearLuma <= 0.05f) ? 1u : 0u;
                static_cast<uint32_t*>(indoorProbeBuf_[slot].contents)[6] = 0u;
                probeSlice = gRuntime->Alloc3DUniform(slot, sizeof(probeParams));
                if (probeSlice.cpuPtr) {
                    std::memcpy(probeSlice.cpuPtr, &probeParams, sizeof(probeParams));
                }
            }
            gDiag.lastUseEnh.store(useEnhLighting ? 1u : 0u, std::memory_order_relaxed);
            gDiag.lastUse1Mrt.store(use1Mrt ? 1u : 0u, std::memory_order_relaxed);
            gDiag.lastShadowMode.store(needShadows ? activeShadowMode_ : 0u, std::memory_order_relaxed);
            gDiag.lastAaPreset.store(effAaPreset, std::memory_order_relaxed);
            gDiag.lastFusedEnhance.store(fusedEnhanceThisFrame ? 1u : 0u, std::memory_order_relaxed);
            gDiag.lastSuperResMode.store(
                runSuperResThisFrame ? (useTemporalThisFrame ? 2u : (useSpatialThisFrame ? 1u : 0u)) : 0u,
                std::memory_order_relaxed);
            gDiag.lastRenderW.store(uint32_t(renderW_ > 0u ? renderW_ : _framebufferWidth), std::memory_order_relaxed);
            gDiag.lastRenderH.store(uint32_t(renderH_ > 0u ? renderH_ : _framebufferHeight), std::memory_order_relaxed);
            const bool useZBufFast = (uniforms_.useWBuffer == 0u) &&
                                     (useMsaa
                                          ? (msaaOpaqueZBuf1MrtPso_[msaaIdx] && msaaBlendZBuf1MrtPso_[msaaIdx] && msaaShadowZBuf1MrtPso_[msaaIdx])
                                          : (use1Mrt
                                                 ? (geomOpaqueZBuf1MrtPso_ && geomBlendZBuf1MrtPso_ && geomShadowStencilZBuf1MrtPso_)
                                                 : (geomOpaqueZBufPso_ && geomBlendZBufPso_ && geomShadowStencilZBufPso_)));
            id<MTLRenderPipelineState> activeOpaquePso =
                useMsaa ? (useZBufFast ? msaaOpaqueZBuf1MrtPso_[msaaIdx] : msaaOpaque1MrtPso_[msaaIdx])
                        : (use1Mrt ? (useZBufFast ? geomOpaqueZBuf1MrtPso_ : geomOpaque1MrtPso_)
                                   : (useZBufFast ? geomOpaqueZBufPso_ : geomOpaquePso_));
            id<MTLRenderPipelineState> activeOpaqueNoDiscardPso =
                useMsaa ? ((useZBufFast && msaaOpaqueZBufNoDiscard1MrtPso_[msaaIdx]) ? msaaOpaqueZBufNoDiscard1MrtPso_[msaaIdx] : activeOpaquePso)
                        : (use1Mrt ? ((useZBufFast && geomOpaqueZBufNoDiscard1MrtPso_) ? geomOpaqueZBufNoDiscard1MrtPso_ : activeOpaquePso)
                                   : ((useZBufFast && geomOpaqueZBufNoDiscardPso_) ? geomOpaqueZBufNoDiscardPso_ : activeOpaquePso));
            id<MTLRenderPipelineState> activeEnhOpaquePso =
                useEnhLighting
                    ? (use1Mrt ? (useZBufFast ? enhOpaqueZBuf1MrtPso_ : enhOpaque1MrtPso_)
                               : (useZBufFast ? enhOpaqueZBufPso_ : enhOpaquePso_))
                    : nil;
            id<MTLRenderPipelineState> activeEnhOpaqueNoDiscardPso =
                useEnhLighting
                    ? (use1Mrt ? ((useZBufFast && enhOpaqueZBufNoDiscard1MrtPso_) ? enhOpaqueZBufNoDiscard1MrtPso_ : activeEnhOpaquePso)
                               : ((useZBufFast && enhOpaqueZBufNoDiscardPso_) ? enhOpaqueZBufNoDiscardPso_ : activeEnhOpaquePso))
                    : nil;
            id<MTLRenderPipelineState> activeEnhBlendPso =
                useEnhLighting
                    ? (use1Mrt ? (useZBufFast ? enhBlendZBuf1MrtPso_ : enhBlend1MrtPso_)
                               : (useZBufFast ? enhBlendZBufPso_ : enhBlendPso_))
                    : nil;
            id<MTLRenderPipelineState> activeBlendPso =
                useMsaa ? (useZBufFast ? msaaBlendZBuf1MrtPso_[msaaIdx] : msaaBlend1MrtPso_[msaaIdx])
                        : (use1Mrt ? (useZBufFast ? geomBlendZBuf1MrtPso_ : geomBlend1MrtPso_)
                                   : (useZBufFast ? geomBlendZBufPso_ : geomBlendPso_));
            id<MTLRenderPipelineState> activeShadowPso =
                useMsaa ? (useZBufFast ? msaaShadowZBuf1MrtPso_[msaaIdx] : msaaShadow1MrtPso_[msaaIdx])
                        : (use1Mrt ? (useZBufFast ? geomShadowStencilZBuf1MrtPso_ : geomShadowStencil1MrtPso_)
                                   : (useZBufFast ? geomShadowStencilZBufPso_ : geomShadowStencilPso_));
            id<MTLRenderPipelineState> activeClearImagePso =
                useMsaa ? msaaClearImage1MrtPso_[msaaIdx]
                        : (use1Mrt ? clearImage1MrtPso_ : clearImagePso_);
            id<MTLRenderPipelineState> activeShadowCatcherPso =
                use1Mrt ? (useZBufFast ? shadowCatcherZBuf1MrtPso_ : shadowCatcher1MrtPso_)
                        : (useZBufFast ? shadowCatcherZBufPso_ : shadowCatcherPso_);
            id<MTLRenderPipelineState> activeClearShadowCatcherPso =
                use1Mrt ? clearShadowCatcher1MrtPso_ : clearShadowCatcherPso_;
            const bool canEmitClearCatcher =
                useEnhLighting && runSunShadowPass && useClearImageShadowCatcher_ &&
                activeClearShadowCatcherPso && dssClearShadowCatcher_ && cClr && cDep;
            const bool canEmitPlaneCatchers =
                useEnhLighting && runSunShadowPass && activeShadowCatcherPso &&
                dssShadowCatcher_ && !shadowCatcherBatches_.empty();
            const bool protectCharStencil =
                canEmitPlaneCatchers && (activeVisualTheme_ == 4u) &&
                !has3DGroundFloor_ && !hasShadowVolumeThisFrame_;
            const bool allowSuppressNativeShadows =
                useEnhLighting && runSunShadowPass &&
                (has3DGroundFloor_ || canEmitClearCatcher || canEmitPlaneCatchers);
            const bool suppressNativeShadowVolumes =
                allowSuppressNativeShadows &&
                (activeVisualTheme_ == 2u || activeVisualTheme_ == 3u || activeVisualTheme_ == 4u) &&
                hasShadowVolumeThisFrame_ && allShadowVolumesDarkAchromatic_;
            {
                uint32_t suppressedBlobs = 0u;
                uint32_t blobCands = 0u;
                uint32_t transNonTile = 0u;
                for (const DrawBatch& b : batches_) {
                    if (b.suppressBlobShadow && allowSuppressNativeShadows) suppressedBlobs++;
                    if (b.blobShadowCandidate) blobCands++;
                    if (b.isTranslucent && !b.depthWrite && b.blend && !b.isBackdropTile && !b.isShadow) {
                        transNonTile++;
                    }
                }
                const uint32_t svState =
                    hasShadowVolumeThisFrame_ ? (suppressNativeShadowVolumes ? 2u : 1u) : 0u;
                const uint32_t diagSc =
                    (useClearImage_ ? 1u : 0u) |
                    (has3DGroundFloor_ ? (1u << 1u) : 0u) |
                    (canEmitClearCatcher ? (1u << 2u) : 0u) |
                    (std::min<uint32_t>(uint32_t(shadowCatcherBatches_.size()), 15u) << 3u) |
                    (std::min<uint32_t>(suppressedBlobs, 15u) << 7u) |
                    (svState << 11u) |
                    ((uniforms_.useWBuffer != 0u) ? (1u << 13u) : 0u) |
                    (hasZProjFitThisFrame_ ? (1u << 14u) : 0u) |
                    (std::min<uint32_t>(backdropTileBatchesThisFrame_, 255u) << 15u);
                const uint32_t diagSc2 =
                    std::min<uint32_t>(blobCands, 63u) |
                    (std::min<uint32_t>(transNonTile, 63u) << 6u) |
                    (std::min<uint32_t>(lastCasterWRatioX1000_, 65535u) << 12u);
                gDiag.lastShadowCatcherDiag.store(diagSc, std::memory_order_relaxed);
                gDiag.lastShadowCatcherDiag2.store(diagSc2, std::memory_order_relaxed);
            }

            const size_t curRenderW = (renderW_ > 0u) ? renderW_ : _framebufferWidth;
            const size_t curRenderH = (renderH_ > 0u) ? renderH_ : _framebufferHeight;
            auto makeViewport = [&](uint32_t vpVal) -> MTLViewport {
                VIEWPORT vp{};
                vp.decode(vpVal);
                const double sx = double(curRenderW) / double(GPU_FRAMEBUFFER_NATIVE_WIDTH);
                const double sy = double(curRenderH) / double(GPU_FRAMEBUFFER_NATIVE_HEIGHT);
                const double w = std::max(1.0, double(vp.width) * sx);
                const double h = std::max(1.0, double(vp.height) * sy);
                const double x = double(vp.x) * sx;
                // DS viewport y=0 is bottom of 192-line display; convert to Metal top-down originY
                const double topDs = double(GPU_FRAMEBUFFER_NATIVE_HEIGHT) - double(vp.y + vp.height);
                const double y = std::clamp(topDs * sy, 0.0, double(curRenderH) - 1.0);
                MTLViewport mv{};
                mv.originX = std::clamp(x, 0.0, double(curRenderW) - 1.0);
                mv.originY = y;
                mv.width = std::min(w, double(curRenderW) - mv.originX);
                mv.height = std::min(h, double(curRenderH) - mv.originY);
                mv.znear = 0.0;
                mv.zfar = 1.0;
                return mv;
            };

            auto makeShViewport = [&](uint32_t vpVal, uint32_t dstW, uint32_t dstH) -> MTLViewport {
                VIEWPORT vp{};
                vp.decode(vpVal);
                const double sx = double(dstW) / double(GPU_FRAMEBUFFER_NATIVE_WIDTH);
                const double sy = double(dstH) / double(GPU_FRAMEBUFFER_NATIVE_HEIGHT);
                const double w = std::max(1.0, double(vp.width) * sx);
                const double h = std::max(1.0, double(vp.height) * sy);
                const double x = double(vp.x) * sx;
                const double topDs = double(GPU_FRAMEBUFFER_NATIVE_HEIGHT) - double(vp.y + vp.height);
                const double y = std::clamp(topDs * sy, 0.0, double(dstH) - 1.0);
                MTLViewport mv{};
                mv.originX = std::clamp(x, 0.0, double(dstW) - 1.0);
                mv.originY = y;
                mv.width = std::min(w, double(dstW) - mv.originX);
                mv.height = std::min(h, double(dstH) - mv.originY);
                mv.znear = 0.0;
                mv.zfar = 1.0;
                return mv;
            };

            auto selectOpaqueDss = [&](bool depthEqual, bool depthWrite) -> id<MTLDepthStencilState> {
                const int idx = (depthEqual ? 2 : 0) | (depthWrite ? 1 : 0);
                return dssOpaque_[idx];
            };

            auto selectTranslucentDss = [&](bool depthEqual, bool depthWrite) -> id<MTLDepthStencilState> {
                const int idx = (depthEqual ? 2 : 0) | (depthWrite ? 1 : 0);
                return dssTranslucent_[idx];
            };

            auto selectShadowPass5Dss = [&](bool depthEqual, bool depthWrite) -> id<MTLDepthStencilState> {
                const int idx = (depthEqual ? 2 : 0) | (depthWrite ? 1 : 0);
                return dssShadowPass5_[idx];
            };

            auto selectCull = [&](uint8_t dsCull) -> MTLCullMode {
                // DS SurfaceCullingMode: 1=cull front, 2=cull back, 3=none
                if (dsCull == 1) return MTLCullModeFront;
                if (dsCull == 2) return MTLCullModeBack;
                return MTLCullModeNone;
            };

#if DM_HAS_METAL4_SDK
            if (pkt.useMetal4 && pkt.m4CmdBuf && uSlice.cpuPtr) {
                if (@available(iOS 26.0, *)) {
                    id<MTL4CommandBuffer> cb4 = pkt.m4CmdBuf;
                    if (!pendingTexUpscales_.empty() && texStageBuf_[slot]) {
                        const int tsTok = gRuntime->Begin3DGpuPass(pkt, Gpu3DPassStage::TexXbrz);
                        id<MTL4ComputeCommandEncoder> uenc = [cb4 computeCommandEncoder];
                        if (uenc) {
                            uenc.label = @"DesmumeMetal.3D.TexXbrz4";
                            id<MTL4ArgumentTable> tc = pkt.m4ArgTableC;
                            [uenc setArgumentTable:tc];
                            id<MTLComputePipelineState> lastUpscalePso = nil;
                            const uint64_t stageBase = texStageBuf_[slot].gpuAddress;
                            for (const PendingTexUpscale& job : pendingTexUpscales_) {
                                id<MTLComputePipelineState> pso = nil;
                                if (job.filterMode == 2u) {
                                    pso = (job.scale == 4u)
                                              ? (anime4k4xPso_ ?: xbrz4xPso_)
                                              : (anime4k2xPso_ ?: xbrz2xPso_);
                                } else {
                                    pso = (job.scale == 4u) ? xbrz4xPso_ : xbrz2xPso_;
                                }
                                if (!pso || !job.scratchTex || !job.dstTex) continue;
                                if (pso != lastUpscalePso) {
                                    [uenc setComputePipelineState:pso];
                                    lastUpscalePso = pso;
                                }
                                [tc setAddress:(stageBase + job.pixelsOffset) atIndex:0];
                                [tc setAddress:(stageBase + job.paramsOffset) atIndex:1];
                                [tc setTexture:job.scratchTex.gpuResourceID atIndex:0];
                                [uenc dispatchThreadgroups:MTLSizeMake((job.srcW + 7u) / 8u, (job.srcH + 7u) / 8u, 1)
                                     threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                            }
                            [uenc barrierAfterEncoderStages:MTLStageDispatch
                                        beforeEncoderStages:MTLStageBlit
                                          visibilityOptions:MTL4VisibilityOptionDevice];
                            bool anyMip = false;
                            for (const PendingTexUpscale& job : pendingTexUpscales_) {
                                if (!job.scratchTex || !job.dstTex) continue;
                                [uenc copyFromTexture:job.scratchTex
                                          sourceSlice:0
                                          sourceLevel:0
                                         sourceOrigin:MTLOriginMake(0, 0, 0)
                                           sourceSize:MTLSizeMake(job.dstW, job.dstH, 1)
                                            toTexture:job.dstTex
                                     destinationSlice:0
                                     destinationLevel:0
                                    destinationOrigin:MTLOriginMake(0, 0, 0)];
                                if (job.mipmapped) anyMip = true;
                            }
                            if (anyMip) {
                                [uenc barrierAfterEncoderStages:MTLStageBlit
                                            beforeEncoderStages:(MTLStageBlit | MTLStageDispatch)
                                              visibilityOptions:MTL4VisibilityOptionDevice];
                                for (const PendingTexUpscale& job : pendingTexUpscales_) {
                                    if (job.mipmapped && job.scratchTex && job.dstTex) {
                                        [uenc generateMipmapsForTexture:job.dstTex];
                                    }
                                }
                            }
                            [uenc barrierAfterStages:(MTLStageDispatch | MTLStageBlit)
                                   beforeQueueStages:MTLStageFragment
                                   visibilityOptions:MTL4VisibilityOptionDevice];
                            [uenc endEncoding];
                        }
                        gRuntime->End3DGpuPass(pkt, tsTok);
                        pendingTexUpscales_.clear();
                    }

                    if (useEnhLighting && runSunShadowPass && sunShadowTex_ && enhSlice.cpuPtr && vBuf && !batches_.empty()) {
                        const int tsTok = gRuntime->Begin3DGpuPass(pkt, Gpu3DPassStage::SunShadow);
                        MTL4RenderPassDescriptor* srp = [MTL4RenderPassDescriptor new];
                        srp.depthAttachment.texture = sunShadowTex_;
                        srp.depthAttachment.loadAction = MTLLoadActionClear;
                        srp.depthAttachment.storeAction = MTLStoreActionStore;
                        srp.depthAttachment.clearDepth = 1.0;
                        id<MTL4RenderCommandEncoder> senc = [cb4 renderCommandEncoderWithDescriptor:srp];
                        if (senc) {
                            senc.label = @"DesmumeMetal.3D.SunShadow4";
                            const double sunSz = double(sunShadowTexSize_ > 0u ? sunShadowTexSize_ : kSunShadowMapSize);
                            [senc setViewport:MTLViewport{0.0, 0.0, sunSz, sunSz, 0.0, 1.0}];
                            [senc setCullMode:MTLCullModeNone];
                            if (activeGameProfile_ == METAL3D_GAME_PROFILE_DQM_JOKER ||
                                activeGameProfile_ == METAL3D_GAME_PROFILE_ZELDA_DS ||
                                activeGameProfile_ == METAL3D_GAME_PROFILE_POKEMON_DS ||
                                activeGameProfile_ == METAL3D_GAME_PROFILE_RAYMAN_DS) {
                                [senc setDepthBias:1.5f slopeScale:1.75f clamp:0.004f];
                            } else {
                                [senc setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
                            }
                            [senc setDepthStencilState:dssSunDepth_];
                            id<MTL4ArgumentTable> tv = pkt.m4ArgTableV;
                            id<MTL4ArgumentTable> tf = pkt.m4ArgTableF;
                            [senc setArgumentTable:tv atStages:MTLRenderStageVertex];
                            [senc setArgumentTable:tf atStages:MTLRenderStageFragment];
                            [tv setAddress:vBuf.gpuAddress atIndex:0];
                            [tv setAddress:enhSlice.gpuAddress atIndex:1];
                            [tf setAddress:uSlice.gpuAddress atIndex:0];
                            id<MTLRenderPipelineState> lastSunPso = nil;
                            id<MTLTexture> lastSunTex = nil;
                            auto emitSunBatch = [&](const DrawBatch& b) {
                                if (!b.isShadowCaster) return;
                                id<MTLRenderPipelineState> spso = b.noDiscard ? sunDepthOpaquePso_ : sunDepthAlphaPso_;
                                if (!spso) return;
                                if (spso != lastSunPso) {
                                    [senc setRenderPipelineState:spso];
                                    lastSunPso = spso;
                                }
                                if (!b.noDiscard) {
                                    id<MTLTexture> t = b.texture ?: whiteTex_;
                                    if (t && t != lastSunTex) {
                                        [tf setTexture:t.gpuResourceID atIndex:0];
                                        lastSunTex = t;
                                    }
                                }
                                [senc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:b.firstVertex vertexCount:b.vertexCount];
                            };
                            for (const DrawBatch& b : batches_) emitSunBatch(b);
                            for (const DrawBatch& b : sunOffscreenBatches_) emitSunBatch(b);
                            [senc endEncoding];
                        }
                        gRuntime->End3DGpuPass(pkt, tsTok);
                    }

                    MTL4RenderPassDescriptor* rp = [MTL4RenderPassDescriptor new];
                    if (useMsaa) {
                        rp.colorAttachments[0].texture = msaaColorTex_;
                        rp.colorAttachments[0].resolveTexture = cTex;
                        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                        rp.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
                    } else {
                        rp.colorAttachments[0].texture = cTex;
                        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                    }
                    rp.colorAttachments[0].clearColor =
                        MTLClearColorMake(clearColor_[0], clearColor_[1], clearColor_[2], clearColor_[3]);

                    if (!use1Mrt) {
                        rp.colorAttachments[1].texture = polyInfoTex_;
                        rp.colorAttachments[1].loadAction = MTLLoadActionClear;
                        rp.colorAttachments[1].storeAction = needPostAux ? MTLStoreActionStore : MTLStoreActionDontCare;
                        rp.colorAttachments[1].clearColor = MTLClearColorMake(
                            double(uniforms_.clearPolyID) / 63.0, 0.0, clearFogBit_, 1.0);
                    }

                    rp.depthAttachment.texture = useMsaa ? msaaDepthTex_ : activeDepthTex;
                    rp.depthAttachment.loadAction = MTLLoadActionClear;
                    if (useMsaa && needShadows) {
                        rp.depthAttachment.resolveTexture = activeDepthTex;
                        rp.depthAttachment.storeAction = MTLStoreActionMultisampleResolve;
                        rp.depthAttachment.depthResolveFilter = MTLMultisampleDepthResolveFilterSample0;
                    } else {
                        rp.depthAttachment.storeAction =
                            (!useMsaa && (needPostAux || needShadows || useTemporalThisFrame)) ? MTLStoreActionStore : MTLStoreActionDontCare;
                    }
                    rp.depthAttachment.clearDepth = clearDepth_;

                    rp.stencilAttachment.texture = useMsaa ? msaaStencilTex_ : stencilTex_;
                    rp.stencilAttachment.loadAction = MTLLoadActionClear;
                    rp.stencilAttachment.storeAction = MTLStoreActionDontCare;
                    rp.stencilAttachment.clearStencil = uniforms_.clearPolyID & 0x3Fu;

                    const int geomTsTok = gRuntime->Begin3DGpuPass(pkt, Gpu3DPassStage::Geom);
                    id<MTL4RenderCommandEncoder> enc = [cb4 renderCommandEncoderWithDescriptor:rp];
                    if (enc) {
                        enc.label = @"DesmumeMetal.3D.Geom4";
                        if (useEnhLighting && runSunShadowPass && sunShadowTex_) {
                            [enc barrierAfterQueueStages:MTLStageFragment
                                            beforeStages:MTLStageFragment
                                       visibilityOptions:MTL4VisibilityOptionDevice];
                        }
                        [enc setFrontFacingWinding:MTLWindingCounterClockwise];
                        id<MTL4ArgumentTable> tv = pkt.m4ArgTableV;
                        id<MTL4ArgumentTable> tf = pkt.m4ArgTableF;
                        [enc setArgumentTable:tv atStages:MTLRenderStageVertex];
                        [enc setArgumentTable:tf atStages:MTLRenderStageFragment];

                        if (useClearImage_ && activeClearImagePso && cClr && cDep && cFog) {
                            [enc setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
                            [enc setRenderPipelineState:activeClearImagePso];
                            [enc setDepthStencilState:dssAlwaysWrite_];
                            [enc setStencilReferenceValue:(uniforms_.clearPolyID & 0x3Fu)];
                            [enc setCullMode:MTLCullModeNone];
                            [tf setTexture:cClr.gpuResourceID atIndex:0];
                            [tf setTexture:cDep.gpuResourceID atIndex:1];
                            if (!use1Mrt) {
                                [tf setTexture:cFog.gpuResourceID atIndex:2];
                                [tf setAddress:uSlice.gpuAddress atIndex:0];
                            }
                            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                        }

                        if (!batches_.empty() && vBuf) {
                            [tv setAddress:vBuf.gpuAddress atIndex:0];
                            [tv setAddress:uSlice.gpuAddress atIndex:3];
                            [tf setAddress:uSlice.gpuAddress atIndex:0];
                            if (useEnhLighting && smoothNormalBuf_[slot] && activeSunTex && enhSlice.cpuPtr) {
                                [tv setAddress:smoothNormalBuf_[slot].gpuAddress atIndex:1];
                                [tv setAddress:enhSlice.gpuAddress atIndex:2];
                                [tf setAddress:enhSlice.gpuAddress atIndex:1];
                                [tf setTexture:activeSunTex.gpuResourceID atIndex:1];
                            }

                            uint32_t lastVp = UINT32_MAX;
                            uint8_t lastCullDs = 0xFFu;
                            id<MTLRenderPipelineState> lastPso = nil;
                            id<MTLDepthStencilState> lastDss = nil;
                            uint32_t lastStencilRef = UINT32_MAX;
                            id<MTLTexture> lastTex = nil;
                            int lastDepthBiasState = -1;
                            auto bindPso = [&](id<MTLRenderPipelineState> pso) {
                                if (pso && pso != lastPso) {
                                    [enc setRenderPipelineState:pso];
                                    lastPso = pso;
                                }
                            };
                            auto bindDss = [&](id<MTLDepthStencilState> dss) {
                                if (dss && dss != lastDss) {
                                    [enc setDepthStencilState:dss];
                                    lastDss = dss;
                                }
                            };
                            auto bindStencil = [&](uint32_t ref) {
                                if (ref != lastStencilRef) {
                                    [enc setStencilReferenceValue:ref];
                                    lastStencilRef = ref;
                                }
                            };
                            auto bindTex = [&](id<MTLTexture> tex) {
                                if (tex && tex != lastTex) {
                                    [tf setTexture:tex.gpuResourceID atIndex:0];
                                    lastTex = tex;
                                }
                            };
                            auto bindDepthBias = [&](int mode) {
                                if (mode != lastDepthBiasState) {
                                    if (mode == 1) {
                                        [enc setDepthBias:-128.0f slopeScale:-2.0f clamp:-0.000031f];
                                    } else if (mode == 2) {
                                        if (protectCharStencil) {
                                            // Depth32Float ULP near d=0.95..0.999 is ~5.96e-8; -42000 ULPs (clamped -0.0035)
                                            // bridges quantized 2D-in-3D floor tile seams without cutting shadows while stencil bit 0x80 protects hero/NPC boots & legs.
                                            [enc setDepthBias:-42000.0f slopeScale:-2.5f clamp:-0.0035f];
                                        } else {
                                            [enc setDepthBias:-128.0f slopeScale:-1.5f clamp:-0.00008f];
                                        }
                                    } else {
                                        [enc setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
                                    }
                                    lastDepthBiasState = mode;
                                }
                            };

                            bool shadowCatchersEmitted = false;
                            auto emitShadowCatchers = [&]() {
                                if (shadowCatchersEmitted || (!canEmitClearCatcher && !canEmitPlaneCatchers)) {
                                    return;
                                }
                                shadowCatchersEmitted = true;
                                bindDepthBias(0);
                                [enc setCullMode:MTLCullModeNone];
                                lastCullDs = 0xFFu;
                                bindStencil(0x80u);
                                if (canEmitClearCatcher) {
                                    bindPso(activeClearShadowCatcherPso);
                                    bindDss(dssClearShadowCatcher_);
                                    [enc setViewport:MTLViewport{0.0, 0.0, double(curRenderW), double(curRenderH), 0.0, 1.0}];
                                    [tf setTexture:cClr.gpuResourceID atIndex:0];
                                    [tf setTexture:cDep.gpuResourceID atIndex:2];
                                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                                    lastTex = nil;
                                    lastVp = UINT32_MAX;
                                    lastCullDs = 0xFFu;
                                    return;
                                }
                                bindDepthBias(useZBufFast ? 2 : 0);
                                bindPso(activeShadowCatcherPso);
                                bindDss(dssShadowCatcher_);
                                for (const ShadowCatcherBatch& sc : shadowCatcherBatches_) {
                                    if (sc.viewportVal != lastVp) {
                                        [enc setViewport:makeViewport(sc.viewportVal)];
                                        lastVp = sc.viewportVal;
                                    }
                                    [enc drawPrimitives:MTLPrimitiveTypeTriangle
                                            vertexStart:sc.firstVertex
                                            vertexCount:sc.vertexCount];
                                }
                            };
                            const bool emitCatchersBeforeTrans =
                                !hasShadowVolumeThisFrame_ || suppressNativeShadowVolumes;

                            auto emitBatch = [&](const DrawBatch& b) {
                                if (b.suppressBlobShadow && allowSuppressNativeShadows) return;
                                if (b.isShadow && suppressNativeShadowVolumes) return;
                                if (emitCatchersBeforeTrans && b.isTranslucent) {
                                    emitShadowCatchers();
                                }
                                if (b.viewportVal != lastVp) {
                                    [enc setViewport:makeViewport(b.viewportVal)];
                                    lastVp = b.viewportVal;
                                }
                                if (b.cullMode != lastCullDs) {
                                    [enc setCullMode:selectCull(b.cullMode)];
                                    lastCullDs = b.cullMode;
                                }
                                const MTLPrimitiveType prim =
                                    b.wireframe ? MTLPrimitiveTypeLine : MTLPrimitiveTypeTriangle;

                                if (b.isShadow) {
                                    bindDepthBias(0);
                                    const int de = b.depthEqual ? 1 : 0;
                                    if (!activeShadowPso) return;
                                    if (b.polyID == 0u) {
                                        // Pass 1: Shadow volume mask — set stencil bit 0x80 on depth-fail only (no color)
                                        bindPso(activeShadowPso);
                                        bindDss(dssShadowMask_[de]);
                                        bindStencil(0x80u);
                                        [enc drawPrimitives:prim vertexStart:b.firstVertex vertexCount:b.vertexCount];
                                    } else {
                                        // Pass 2: Reject self-shadowing (dstPolyID == polyID -> clear bit 0x80)
                                        bindPso(activeShadowPso);
                                        bindDss(dssShadowPass2_[de]);
                                        bindStencil(b.polyID);
                                        [enc drawPrimitives:prim vertexStart:b.firstVertex vertexCount:b.vertexCount];

                                        // Pass 3: Reject translucent same-polyID overlap
                                        if (b.isTranslucent) {
                                            bindDss(dssShadowPass3_[de]);
                                            bindStencil(0xC0u | b.polyID);
                                            [enc drawPrimitives:prim vertexStart:b.firstVertex vertexCount:b.vertexCount];
                                        }

                                        // Pass 4: Update stencil polyID + translucent flag inside shadow volume mask
                                        bindDss(dssShadowPass4_[de]);
                                        bindStencil((b.isTranslucent ? 0xC0u : 0x80u) | b.polyID);
                                        [enc drawPrimitives:prim vertexStart:b.firstVertex vertexCount:b.vertexCount];

                                        // Pass 5: Draw shadow color only where bit 0x80 is set, then clear bit 0x80
                                        id<MTLRenderPipelineState> colorPso = b.blend ? activeBlendPso : activeOpaquePso;
                                        if (!colorPso) return;
                                        bindPso(colorPso);
                                        bindDss(selectShadowPass5Dss(b.depthEqual, b.depthWrite));
                                        bindStencil(0x80u);
                                        bindTex(whiteTex_);
                                        [enc drawPrimitives:prim vertexStart:b.firstVertex vertexCount:b.vertexCount];
                                    }
                                } else {
                                    const bool batchUseEnh = useEnhLighting && !b.isBackdropTile;
                                    id<MTLRenderPipelineState> pso =
                                        b.blend
                                            ? (batchUseEnh ? (activeEnhBlendPso ?: activeBlendPso) : activeBlendPso)
                                            : (b.isTranslucent
                                                   ? (batchUseEnh
                                                          ? (b.noDiscard ? (activeEnhOpaqueNoDiscardPso ?: activeOpaqueNoDiscardPso)
                                                                         : (activeEnhOpaquePso ?: activeOpaquePso))
                                                          : (b.noDiscard ? activeOpaqueNoDiscardPso : activeOpaquePso))
                                                   : (batchUseEnh
                                                          ? (b.noDiscard ? (activeEnhOpaqueNoDiscardPso ?: activeOpaqueNoDiscardPso)
                                                                         : (activeEnhOpaquePso ?: activeOpaquePso))
                                                          : (b.noDiscard ? activeOpaqueNoDiscardPso : activeOpaquePso)));
                                    if (!pso) return;
                                    bindPso(pso);
                                    bindDepthBias((useZBufFast && b.depthEqual) ? 1 : 0);
                                    if (b.isTranslucent) {
                                        bindDss(selectTranslucentDss(b.depthEqual, b.depthWrite));
                                        bindStencil(0x40u | b.polyID);
                                    } else {
                                        bindDss(selectOpaqueDss(b.depthEqual, b.depthWrite));
                                        bindStencil((protectCharStencil && !b.isBackdropTile) ? (0x80u | b.polyID) : b.polyID);
                                    }
                                    bindTex(b.texture ?: whiteTex_);
                                    [enc drawPrimitives:prim vertexStart:b.firstVertex vertexCount:b.vertexCount];
                                }
                            };
                            if (useZBufFast) {
                                // Emit solid discard-free opaque geometry first to unlock TBDR HSR/Early-Z
                                // rejection for occluded cutout/alpha-test polygons in Pass 2.
                                auto isSolidOpaque = [](const DrawBatch& b) -> bool {
                                    return !b.isShadow && !b.isTranslucent && !b.depthEqual && !b.wireframe && b.noDiscard;
                                };
                                for (const DrawBatch& b : batches_) {
                                    if (isSolidOpaque(b)) emitBatch(b);
                                }
                                for (const DrawBatch& b : batches_) {
                                    if (!isSolidOpaque(b)) emitBatch(b);
                                }
                            } else {
                                for (const DrawBatch& b : batches_) {
                                    emitBatch(b);
                                }
                            }
                            emitShadowCatchers();
                        }
                        [enc endEncoding];
                    }
                    gRuntime->End3DGpuPass(pkt, geomTsTok);

                    if (useActorAoMask) {
                        const int aoMaskTsTok = gRuntime->Begin3DGpuPass(pkt, Gpu3DPassStage::ShadowMxao);
                        MTL4RenderPassDescriptor* arp = [MTL4RenderPassDescriptor new];
                        arp.colorAttachments[0].texture = aoMaskTex_;
                        arp.colorAttachments[0].loadAction = MTLLoadActionClear;
                        arp.colorAttachments[0].storeAction = MTLStoreActionStore;
                        arp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 0.0);
                        arp.depthAttachment.texture = aoMaskDepthTex_;
                        arp.depthAttachment.loadAction = MTLLoadActionClear;
                        arp.depthAttachment.storeAction = MTLStoreActionDontCare;
                        arp.depthAttachment.clearDepth = 1.0;
                        id<MTL4RenderCommandEncoder> aenc = [cb4 renderCommandEncoderWithDescriptor:arp];
                        if (aenc) {
                            aenc.label = @"DesmumeMetal.3D.AoMask4";
                            [aenc setFrontFacingWinding:MTLWindingCounterClockwise];
                            [aenc setDepthStencilState:dssAoMask_];
                            id<MTL4ArgumentTable> tv = pkt.m4ArgTableV;
                            id<MTL4ArgumentTable> tf = pkt.m4ArgTableF;
                            [aenc setArgumentTable:tv atStages:MTLRenderStageVertex];
                            [aenc setArgumentTable:tf atStages:MTLRenderStageFragment];
                            [tv setAddress:vBuf.gpuAddress atIndex:0];
                            [tv setAddress:uSlice.gpuAddress atIndex:3];
                            [tf setAddress:uSlice.gpuAddress atIndex:0];
                            id<MTLRenderPipelineState> lastAoPso = nil;
                            id<MTLTexture> lastAoTex = nil;
                            uint32_t lastAoVp = UINT32_MAX;
                            uint8_t lastAoCull = 255u;
                            const uint32_t aoW = uint32_t(aoMaskTex_.width);
                            const uint32_t aoH = uint32_t(aoMaskTex_.height);
                            for (const DrawBatch& b : batches_) {
                                if (b.isShadow || b.wireframe || b.blobShadowCandidate ||
                                    (b.isTranslucent && !b.depthWrite) || b.vertexCount < 3u) {
                                    continue;
                                }
                                if (b.viewportVal != lastAoVp) {
                                    [aenc setViewport:makeShViewport(b.viewportVal, aoW, aoH)];
                                    lastAoVp = b.viewportVal;
                                }
                                if (b.cullMode != lastAoCull) {
                                    [aenc setCullMode:selectCull(b.cullMode)];
                                    lastAoCull = b.cullMode;
                                }
                                id<MTLRenderPipelineState> apso = b.noDiscard ? aoMaskOpaquePso_ : aoMaskAlphaPso_;
                                if (apso != lastAoPso) {
                                    [aenc setRenderPipelineState:apso];
                                    lastAoPso = apso;
                                }
                                if (!b.noDiscard) {
                                    id<MTLTexture> t = b.texture ?: whiteTex_;
                                    if (t && t != lastAoTex) {
                                        [tf setTexture:t.gpuResourceID atIndex:0];
                                        lastAoTex = t;
                                    }
                                }
                                [aenc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:b.firstVertex vertexCount:b.vertexCount];
                            }
                            [aenc endEncoding];
                        }
                        gRuntime->End3DGpuPass(pkt, aoMaskTsTok);
                    }

                    // Post-3D chain:
                    //   - GPU-Direct & zero post stages: ZERO compute pass (-39.3 MiB/frame DRAM!)
                    //   - useRenderEnhance: EdgeMark/Fog & quarter-res shadow compute -> compressed fullscreen
                    //     PostEnhance render pass (NO ShaderWrite!) -> optional CPU copy.
                    bool usedPostTexThisFrame = false;
                    bool didIndoorProbe = false;
                    bool didSuperResThisFrame = false;
                    if (runTexPostChain && (postTex || fusedEnhanceThisFrame) && gpuPostStages > 0u && useRenderEnhance && shSlice.cpuPtr) {
                        id<MTLTexture> curTex = cTex;
                        bool didCompute = false;
                        const MTLSize fullGroups = MTLSizeMake((curRenderW + 15u) / 16u,
                                                               (curRenderH + 15u) / 16u, 1);
                        const MTLSize tg16 = MTLSizeMake(16, 16, 1);
                        const bool needEdgeCompute = needEdgeOrFog && (activePostTexPso != nil);
                        const bool needShadowCompute = needShadows && (activeShadowTexA != nil) && (shadowTexB_ != nil);

                        if (needEdgeCompute || needShadowCompute || (needIndoorProbe && probeSlice.cpuPtr)) {
                            const int tsTok = gRuntime->Begin3DGpuPass(pkt, Gpu3DPassStage::ShadowMxao);
                            id<MTL4ComputeCommandEncoder> cenc = [cb4 computeCommandEncoder];
                            if (cenc) {
                                cenc.label = @"DesmumeMetal.3D.PostShadow4";
                                [cenc barrierAfterQueueStages:MTLStageFragment
                                                 beforeStages:MTLStageDispatch
                                            visibilityOptions:MTL4VisibilityOptionDevice];
                                id<MTL4ArgumentTable> tc = pkt.m4ArgTableC;
                                [cenc setArgumentTable:tc];

                                if (needIndoorProbe && probeSlice.cpuPtr) {
                                    [cenc setComputePipelineState:indoorProbePso_];
                                    [tc setTexture:cTex.gpuResourceID atIndex:0];
                                    [tc setAddress:indoorProbeBuf_[slot].gpuAddress atIndex:0];
                                    [tc setAddress:probeSlice.gpuAddress atIndex:1];
                                    [cenc dispatchThreadgroups:MTLSizeMake(1, 1, 1)
                                         threadsPerThreadgroup:MTLSizeMake(16, 12, 1)];
                                    didIndoorProbe = true;
                                    slotIndoorProbePending_[slot] = true;
                                }

                                if (needEdgeCompute) {
                                    [cenc setComputePipelineState:activePostTexPso];
                                    [tc setTexture:curTex.gpuResourceID atIndex:0];
                                    [tc setTexture:polyInfoTex_.gpuResourceID atIndex:1];
                                    [tc setTexture:activeDepthTex.gpuResourceID atIndex:2];
                                    [tc setTexture:postScratchTex_.gpuResourceID atIndex:3];
                                    [tc setAddress:uSlice.gpuAddress atIndex:0];
                                    [cenc dispatchThreadgroups:fullGroups threadsPerThreadgroup:tg16];
                                    curTex = postScratchTex_;
                                    didCompute = true;
                                }

                                if (needShadowCompute) {
                                    if (didCompute) {
                                        [cenc barrierAfterEncoderStages:MTLStageDispatch
                                                    beforeEncoderStages:MTLStageDispatch
                                                      visibilityOptions:MTL4VisibilityOptionDevice];
                                    }
                                    const MTLSize shGroups = MTLSizeMake((shParams.shWidth + 15u) / 16u,
                                                                         (shParams.shHeight + 15u) / 16u, 1);
                                    id<MTLTexture> aoMaskBind = useActorAoMask ? aoMaskTex_ : whiteTex_;

                                    [cenc setComputePipelineState:shadowDepthDownPso_];
                                    [tc setTexture:curTex.gpuResourceID atIndex:0];
                                    [tc setTexture:activeDepthTex.gpuResourceID atIndex:1];
                                    [tc setTexture:shadowTexB_.gpuResourceID atIndex:2];
                                    [tc setTexture:aoMaskBind.gpuResourceID atIndex:3];
                                    [tc setAddress:shSlice.gpuAddress atIndex:0];
                                    [cenc dispatchThreadgroups:shGroups threadsPerThreadgroup:tg16];

                                    [cenc barrierAfterEncoderStages:MTLStageDispatch
                                                beforeEncoderStages:MTLStageDispatch
                                                  visibilityOptions:MTL4VisibilityOptionDevice];
                                    [cenc setComputePipelineState:shadowMapPso_];
                                    [tc setTexture:shadowTexB_.gpuResourceID atIndex:0];
                                    [tc setTexture:activeShadowTexA.gpuResourceID atIndex:1];
                                    [tc setAddress:shSlice.gpuAddress atIndex:0];
                                    [cenc dispatchThreadgroups:shGroups threadsPerThreadgroup:tg16];

                                    [cenc barrierAfterEncoderStages:MTLStageDispatch
                                                beforeEncoderStages:MTLStageDispatch
                                                  visibilityOptions:MTL4VisibilityOptionDevice];
                                    [cenc setComputePipelineState:shadowBlurHPso_];
                                    [tc setTexture:activeShadowTexA.gpuResourceID atIndex:0];
                                    [tc setTexture:shadowTexB_.gpuResourceID atIndex:1];
                                    [tc setTexture:aoMaskBind.gpuResourceID atIndex:2];
                                    [tc setAddress:shSlice.gpuAddress atIndex:0];
                                    [cenc dispatchThreadgroups:shGroups threadsPerThreadgroup:tg16];

                                    [cenc barrierAfterEncoderStages:MTLStageDispatch
                                                beforeEncoderStages:MTLStageDispatch
                                                  visibilityOptions:MTL4VisibilityOptionDevice];
                                    [cenc setComputePipelineState:shadowBlurVPso_];
                                    [tc setTexture:shadowTexB_.gpuResourceID atIndex:0];
                                    [tc setTexture:activeShadowTexA.gpuResourceID atIndex:1];
                                    [tc setTexture:aoMaskBind.gpuResourceID atIndex:2];
                                    [tc setAddress:shSlice.gpuAddress atIndex:0];
                                    [cenc dispatchThreadgroups:shGroups threadsPerThreadgroup:tg16];
                                    didCompute = true;
                                }
                                [cenc endEncoding];
                            }
                            gRuntime->End3DGpuPass(pkt, tsTok);
                        }

                        if (!fusedEnhanceThisFrame) {
                            id<MTLTexture> enhanceDst = runSuperResThisFrame ? mfxInTex_ : postTex;
                            const int tsTok = gRuntime->Begin3DGpuPass(pkt, Gpu3DPassStage::PostEnhance);
                            MTL4RenderPassDescriptor* prp = [MTL4RenderPassDescriptor new];
                            prp.colorAttachments[0].texture = enhanceDst;
                            prp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                            prp.colorAttachments[0].storeAction = MTLStoreActionStore;
                            id<MTL4RenderCommandEncoder> penc = [cb4 renderCommandEncoderWithDescriptor:prp];
                            if (penc) {
                                penc.label = @"DesmumeMetal.3D.PostEnhance4";
                                [penc barrierAfterQueueStages:(didCompute ? MTLStageDispatch : MTLStageFragment)
                                                 beforeStages:MTLStageFragment
                                            visibilityOptions:MTL4VisibilityOptionDevice];
                                id<MTL4ArgumentTable> tf = pkt.m4ArgTableF;
                                id<MTLTexture> depthBind = needShadows ? activeDepthTex : dummyFloatTex_;
                                id<MTLTexture> shBind = needShadows ? activeShadowTexA : whiteTex_;
                                id<MTLTexture> aoMaskBind = useActorAoMask ? aoMaskTex_ : whiteTex_;
                                [penc setRenderPipelineState:postEnhanceRenderPso_];
                                [penc setArgumentTable:tf atStages:MTLRenderStageFragment];
                                [tf setTexture:curTex.gpuResourceID atIndex:0];
                                [tf setTexture:depthBind.gpuResourceID atIndex:1];
                                [tf setTexture:shBind.gpuResourceID atIndex:2];
                                [tf setTexture:aoMaskBind.gpuResourceID atIndex:3];
                                [tf setAddress:shSlice.gpuAddress atIndex:0];
                                [penc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                                if (runSuperResThisFrame && useSpatialThisFrame) {
                                    [penc barrierAfterStages:MTLStageFragment
                                           beforeQueueStages:MTLStageAll
                                           visibilityOptions:MTL4VisibilityOptionDevice];
                                }
                                [penc endEncoding];
                                curTex = enhanceDst;
                                if (!runSuperResThisFrame) {
                                    usedPostTexThisFrame = true;
                                }
                            }
                            gRuntime->End3DGpuPass(pkt, tsTok);

                            if (runSuperResThisFrame) {
                                const int srTok = gRuntime->Begin3DGpuPass(pkt, Gpu3DPassStage::SuperRes);
                                id<MTLTexture> mfxRgbOut = mfxInTex_;
#if DM_HAS_METALFX_SDK
                                if (useTemporalThisFrame) {
                                    // 1. Luma pyramid + optical-flow motion vectors (reusing Battle-Tested FG block matchers)
                                    id<MTL4ComputeCommandEncoder> fenc = [cb4 computeCommandEncoder];
                                    if (fenc) {
                                        fenc.label = @"DesmumeMetal.3D.MfxFlow4";
                                        const bool doMotion = !mfxTemporalReset;
                                        if (doMotion) {
                                            [fenc fillBuffer:mfxCutCounterBuf_ range:NSMakeRange(0, 16) value:0];
                                        }
                                        [fenc barrierAfterQueueStages:MTLStageFragment
                                                         beforeStages:MTLStageDispatch
                                                    visibilityOptions:MTL4VisibilityOptionDevice];
                                        id<MTL4ArgumentTable> tc = pkt.m4ArgTableC;
                                        [fenc setArgumentTable:tc];

                                        const uint32_t qw = uint32_t(mfxLuma4Tex_[mfxCurrLuma].width);
                                        const uint32_t qh = uint32_t(mfxLuma4Tex_[mfxCurrLuma].height);
                                        [fenc setComputePipelineState:mfxLumaPso_];
                                        [tc setTexture:mfxInTex_.gpuResourceID atIndex:0];
                                        [tc setTexture:mfxLuma4Tex_[mfxCurrLuma].gpuResourceID atIndex:1];
                                        [tc setTexture:mfxLuma16Tex_[mfxCurrLuma].gpuResourceID atIndex:2];
                                        [fenc dispatchThreadgroups:MTLSizeMake((qw + 15u) / 16u, (qh + 15u) / 16u, 1)
                                             threadsPerThreadgroup:tg16];

                                        if (doMotion) {
                                            UniformSlice flSlice = gRuntime->Alloc3DUniform(slot, 256u);
                                            if (flSlice.cpuPtr) {
                                                uint8_t* pbase = static_cast<uint8_t*>(flSlice.cpuPtr);
                                                const uint32_t cW = uint32_t(mfxLuma16Tex_[mfxCurrLuma].width);
                                                const uint32_t cH = uint32_t(mfxLuma16Tex_[mfxCurrLuma].height);
                                                const uint32_t cBx = std::max(1u, (cW + 7u) / 8u);
                                                const uint32_t cBy = std::max(1u, (cH + 7u) / 8u);
                                                const uint32_t fBx = std::max(1u, (qw + 7u) / 8u);
                                                const uint32_t fBy = std::max(1u, (qh + 7u) / 8u);
                                                Nds3DFlowMatchParams coarseP{cW, cH, cBx, cBy, 0u, 0u, 1u, 0u};
                                                Nds3DFlowMatchParams fineP{qw, qh, fBx, fBy, cBx, cBy, 4u, 0u};
                                                uint32_t dims[4] = {uint32_t(curRenderW), uint32_t(curRenderH), fBx, fBy};
                                                std::memcpy(pbase + 0, &coarseP, sizeof(coarseP));
                                                std::memcpy(pbase + 64, &fineP, sizeof(fineP));
                                                std::memcpy(pbase + 128, dims, sizeof(dims));

                                                [fenc barrierAfterEncoderStages:MTLStageDispatch
                                                            beforeEncoderStages:MTLStageDispatch
                                                              visibilityOptions:MTL4VisibilityOptionDevice];
                                                [fenc setComputePipelineState:mfxCoarsePso_];
                                                [tc setTexture:mfxLuma16Tex_[mfxCurrLuma].gpuResourceID atIndex:0];
                                                [tc setTexture:mfxLuma16Tex_[mfxPrevLuma].gpuResourceID atIndex:1];
                                                [tc setAddress:(flSlice.gpuAddress + 0) atIndex:0];
                                                [tc setAddress:mfxCoarseMvBuf_.gpuAddress atIndex:1];
                                                [fenc dispatchThreadgroups:MTLSizeMake(cBx, cBy, 1)
                                                     threadsPerThreadgroup:tg16];

                                                [fenc barrierAfterEncoderStages:(MTLStageDispatch | MTLStageBlit)
                                                            beforeEncoderStages:MTLStageDispatch
                                                              visibilityOptions:MTL4VisibilityOptionDevice];
                                                [fenc setComputePipelineState:mfxFinePso_];
                                                [tc setTexture:mfxLuma4Tex_[mfxCurrLuma].gpuResourceID atIndex:0];
                                                [tc setTexture:mfxLuma4Tex_[mfxPrevLuma].gpuResourceID atIndex:1];
                                                [tc setAddress:(flSlice.gpuAddress + 64) atIndex:0];
                                                [tc setAddress:mfxCoarseMvBuf_.gpuAddress atIndex:1];
                                                [tc setAddress:mfxFineMvBuf_.gpuAddress atIndex:2];
                                                [tc setAddress:mfxCutCounterBuf_.gpuAddress atIndex:3];
                                                [fenc dispatchThreadgroups:MTLSizeMake(fBx, fBy, 1)
                                                     threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

                                                [fenc barrierAfterEncoderStages:MTLStageDispatch
                                                            beforeEncoderStages:MTLStageDispatch
                                                              visibilityOptions:MTL4VisibilityOptionDevice];
                                                [fenc setComputePipelineState:mfxUpsampleMvPso_];
                                                [tc setAddress:mfxFineMvBuf_.gpuAddress atIndex:0];
                                                [tc setAddress:mfxCutCounterBuf_.gpuAddress atIndex:1];
                                                [tc setAddress:mfxCutFlagBuf_[slot].gpuAddress atIndex:2];
                                                [tc setAddress:(flSlice.gpuAddress + 128) atIndex:3];
                                                [tc setTexture:mfxMotionTex_.gpuResourceID atIndex:0];
                                                [tc setTexture:mfxLuma4Tex_[mfxCurrLuma].gpuResourceID atIndex:1];
                                                [tc setTexture:mfxLuma4Tex_[mfxPrevLuma].gpuResourceID atIndex:2];
                                                [fenc dispatchThreadgroups:fullGroups threadsPerThreadgroup:tg16];
                                            }
                                        }
                                        [fenc barrierAfterStages:MTLStageDispatch
                                               beforeQueueStages:MTLStageAll
                                               visibilityOptions:MTL4VisibilityOptionDevice];
                                        [fenc endEncoding];
                                    }

                                    // 2. Encode Metal 4 MetalFX Temporal Super-Resolution Scaler
                                    if (mfxTemporalIsM4_) {
                                        id<MTL4FXTemporalScaler> t4 = mfxTemporalScaler_;
                                        t4.colorTexture = mfxInTex_;
                                        t4.depthTexture = activeDepthTex;
                                        t4.motionTexture = mfxMotionTex_;
                                        t4.outputTexture = mfxUpOutTex_;
                                        t4.jitterOffsetX = mfxJitterX;
                                        t4.jitterOffsetY = mfxJitterY;
                                        t4.motionVectorScaleX = 4.0f;
                                        t4.motionVectorScaleY = 4.0f;
                                        t4.depthReversed = NO;
                                        t4.reset = mfxTemporalReset ? YES : NO;
                                        [t4 encodeToCommandBuffer:cb4];
                                        t4.colorTexture = nil;
                                        t4.depthTexture = nil;
                                        t4.motionTexture = nil;
                                        t4.outputTexture = nil;
                                        mfxRgbOut = mfxUpOutTex_;
                                        didSuperResThisFrame = true;
                                    }
                                } else if (useSpatialThisFrame && mfxSpatialIsM4_) {
                                    // Encode Metal 4 MetalFX Spatial Scaler (2D-in-3D / ClearImage / fallback)
                                    id<MTL4FXSpatialScaler> s4 = mfxSpatialScaler_;
                                    s4.colorTexture = mfxInTex_;
                                    s4.outputTexture = mfxUpOutTex_;
                                    [s4 encodeToCommandBuffer:cb4];
                                    s4.colorTexture = nil;
                                    s4.outputTexture = nil;
                                    mfxRgbOut = mfxUpOutTex_;
                                    didSuperResThisFrame = true;
                                }
#endif
                                // 3. Reconstruct exact DS alpha channel into compressed full-res postTex
                                MTL4RenderPassDescriptor* mrp = [MTL4RenderPassDescriptor new];
                                mrp.colorAttachments[0].texture = postTex;
                                mrp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                                mrp.colorAttachments[0].storeAction = MTLStoreActionStore;
                                id<MTL4RenderCommandEncoder> menc = [cb4 renderCommandEncoderWithDescriptor:mrp];
                                if (menc) {
                                    menc.label = @"DesmumeMetal.3D.MfxAlphaMerge4";
                                    [menc barrierAfterQueueStages:MTLStageAll
                                                     beforeStages:MTLStageFragment
                                                visibilityOptions:MTL4VisibilityOptionDevice];
                                    id<MTL4ArgumentTable> tf = pkt.m4ArgTableF;
                                    [menc setRenderPipelineState:mfxAlphaMergePso_];
                                    [menc setArgumentTable:tf atStages:MTLRenderStageFragment];
                                    [tf setTexture:mfxRgbOut.gpuResourceID atIndex:0];
                                    [tf setTexture:mfxInTex_.gpuResourceID atIndex:1];
                                    [menc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                                    [menc endEncoding];
                                    curTex = postTex;
                                    usedPostTexThisFrame = true;
                                }
                                gRuntime->End3DGpuPass(pkt, srTok);
                            }
                        }

                        if (wantCpuCopy && outBuf && postCopyFastPso_) {
                            id<MTL4ComputeCommandEncoder> ccenc = [cb4 computeCommandEncoder];
                            if (ccenc) {
                                ccenc.label = @"DesmumeMetal.3D.PostCopy4";
                                [ccenc barrierAfterQueueStages:MTLStageFragment
                                                  beforeStages:MTLStageDispatch
                                             visibilityOptions:MTL4VisibilityOptionDevice];
                                id<MTL4ArgumentTable> tc = pkt.m4ArgTableC;
                                [ccenc setArgumentTable:tc];
                                [ccenc setComputePipelineState:postCopyFastPso_];
                                [tc setTexture:curTex.gpuResourceID atIndex:0];
                                [tc setAddress:outBuf.gpuAddress atIndex:0];
                                [tc setAddress:out16Buf.gpuAddress atIndex:1];
                                [tc setAddress:copyUSlice.gpuAddress atIndex:2];
                                const size_t xGroups = ((_framebufferWidth + 3u) / 4u + 15u) / 16u;
                                [ccenc dispatchThreadgroups:MTLSizeMake(xGroups, (_framebufferHeight + 15u) / 16u, 1)
                                      threadsPerThreadgroup:tg16];
                                [ccenc endEncoding];
                            }
                        }
                    } else if (runTexPostChain && postTex && gpuPostStages > 0u) {
                        id<MTL4ComputeCommandEncoder> cenc = [cb4 computeCommandEncoder];
                        if (cenc) {
                            cenc.label = @"DesmumeMetal.3D.PostChain4";
                            [cenc barrierAfterQueueStages:MTLStageFragment
                                             beforeStages:MTLStageDispatch
                                        visibilityOptions:MTL4VisibilityOptionDevice];
                            id<MTL4ArgumentTable> tc = pkt.m4ArgTableC;
                            [cenc setArgumentTable:tc];

                            id<MTLTexture> curTex = cTex;
                            uint32_t remStages = gpuPostStages;
                            bool didDispatch = false;
                            const MTLSize fullGroups = MTLSizeMake((_framebufferWidth + 15u) / 16u,
                                                                   (_framebufferHeight + 15u) / 16u, 1);
                            const MTLSize tg16 = MTLSizeMake(16, 16, 1);

                            if (needEdgeOrFog && activePostTexPso) {
                                remStages--;
                                id<MTLTexture> dst = ((remStages & 1u) == 0u) ? postTex : postScratchTex_;
                                [cenc setComputePipelineState:activePostTexPso];
                                [tc setTexture:curTex.gpuResourceID atIndex:0];
                                [tc setTexture:polyInfoTex_.gpuResourceID atIndex:1];
                                [tc setTexture:activeDepthTex.gpuResourceID atIndex:2];
                                [tc setTexture:dst.gpuResourceID atIndex:3];
                                [tc setAddress:uSlice.gpuAddress atIndex:0];
                                [cenc dispatchThreadgroups:fullGroups threadsPerThreadgroup:tg16];
                                curTex = dst;
                                didDispatch = true;
                            }

                            if (needEnhance && shSlice.cpuPtr) {
                                if (needShadows && activeShadowTexA && shadowTexB_) {
                                    if (didDispatch) {
                                        [cenc barrierAfterEncoderStages:MTLStageDispatch
                                                    beforeEncoderStages:MTLStageDispatch
                                                      visibilityOptions:MTL4VisibilityOptionDevice];
                                    }
                                    const MTLSize shGroups = MTLSizeMake((shParams.shWidth + 15u) / 16u,
                                                                         (shParams.shHeight + 15u) / 16u, 1);
                                    id<MTLTexture> aoMaskBind = useActorAoMask ? aoMaskTex_ : whiteTex_;

                                    [cenc setComputePipelineState:shadowDepthDownPso_];
                                    [tc setTexture:curTex.gpuResourceID atIndex:0];
                                    [tc setTexture:activeDepthTex.gpuResourceID atIndex:1];
                                    [tc setTexture:shadowTexB_.gpuResourceID atIndex:2];
                                    [tc setTexture:aoMaskBind.gpuResourceID atIndex:3];
                                    [tc setAddress:shSlice.gpuAddress atIndex:0];
                                    [cenc dispatchThreadgroups:shGroups threadsPerThreadgroup:tg16];

                                    [cenc barrierAfterEncoderStages:MTLStageDispatch
                                                beforeEncoderStages:MTLStageDispatch
                                                  visibilityOptions:MTL4VisibilityOptionDevice];
                                    [cenc setComputePipelineState:shadowMapPso_];
                                    [tc setTexture:shadowTexB_.gpuResourceID atIndex:0];
                                    [tc setTexture:activeShadowTexA.gpuResourceID atIndex:1];
                                    [tc setAddress:shSlice.gpuAddress atIndex:0];
                                    [cenc dispatchThreadgroups:shGroups threadsPerThreadgroup:tg16];

                                    [cenc barrierAfterEncoderStages:MTLStageDispatch
                                                beforeEncoderStages:MTLStageDispatch
                                                  visibilityOptions:MTL4VisibilityOptionDevice];
                                    [cenc setComputePipelineState:shadowBlurHPso_];
                                    [tc setTexture:activeShadowTexA.gpuResourceID atIndex:0];
                                    [tc setTexture:shadowTexB_.gpuResourceID atIndex:1];
                                    [tc setTexture:aoMaskBind.gpuResourceID atIndex:2];
                                    [tc setAddress:shSlice.gpuAddress atIndex:0];
                                    [cenc dispatchThreadgroups:shGroups threadsPerThreadgroup:tg16];

                                    [cenc barrierAfterEncoderStages:MTLStageDispatch
                                                beforeEncoderStages:MTLStageDispatch
                                                  visibilityOptions:MTL4VisibilityOptionDevice];
                                    [cenc setComputePipelineState:shadowBlurVPso_];
                                    [tc setTexture:shadowTexB_.gpuResourceID atIndex:0];
                                    [tc setTexture:activeShadowTexA.gpuResourceID atIndex:1];
                                    [tc setTexture:aoMaskBind.gpuResourceID atIndex:2];
                                    [tc setAddress:shSlice.gpuAddress atIndex:0];
                                    [cenc dispatchThreadgroups:shGroups threadsPerThreadgroup:tg16];
                                    didDispatch = true;
                                }

                                if (didDispatch) {
                                    [cenc barrierAfterEncoderStages:MTLStageDispatch
                                                beforeEncoderStages:MTLStageDispatch
                                                  visibilityOptions:MTL4VisibilityOptionDevice];
                                }
                                remStages--;
                                id<MTLTexture> dst = ((remStages & 1u) == 0u) ? postTex : postScratchTex_;
                                id<MTLTexture> depthBind = needShadows ? activeDepthTex : dummyFloatTex_;
                                id<MTLTexture> shBind = needShadows ? activeShadowTexA : whiteTex_;
                                id<MTLTexture> aoMaskBind = useActorAoMask ? aoMaskTex_ : whiteTex_;

                                [cenc setComputePipelineState:postEnhancePso_];
                                [tc setTexture:curTex.gpuResourceID atIndex:0];
                                [tc setTexture:depthBind.gpuResourceID atIndex:1];
                                [tc setTexture:shBind.gpuResourceID atIndex:2];
                                [tc setTexture:dst.gpuResourceID atIndex:3];
                                [tc setTexture:aoMaskBind.gpuResourceID atIndex:4];
                                [tc setAddress:shSlice.gpuAddress atIndex:0];
                                [cenc dispatchThreadgroups:fullGroups threadsPerThreadgroup:tg16];
                                curTex = dst;
                                didDispatch = true;
                            }

                            usedPostTexThisFrame = (curTex == postTex);

                            if (wantCpuCopy && outBuf && postCopyFastPso_) {
                                if (didDispatch) {
                                    [cenc barrierAfterEncoderStages:MTLStageDispatch
                                                beforeEncoderStages:MTLStageDispatch
                                                  visibilityOptions:MTL4VisibilityOptionDevice];
                                }
                                [cenc setComputePipelineState:postCopyFastPso_];
                                [tc setTexture:curTex.gpuResourceID atIndex:0];
                                [tc setAddress:outBuf.gpuAddress atIndex:0];
                                [tc setAddress:out16Buf.gpuAddress atIndex:1];
                                [tc setAddress:uSlice.gpuAddress atIndex:2];
                                const size_t xGroups = ((_framebufferWidth + 3u) / 4u + 15u) / 16u;
                                [cenc dispatchThreadgroups:MTLSizeMake(xGroups, (_framebufferHeight + 15u) / 16u, 1)
                                     threadsPerThreadgroup:tg16];
                            }
                            [cenc endEncoding];
                        }
                    } else if (wantCpuCopy && outBuf && (postCopyFastPso_ || activePostCpuPso)) {
                        id<MTL4ComputeCommandEncoder> cenc = [cb4 computeCommandEncoder];
                        if (cenc) {
                            cenc.label = needPostAux ? (fogOnlyPost ? @"DesmumeMetal.3D.PostFog4" : @"DesmumeMetal.3D.Post4")
                                                     : @"DesmumeMetal.3D.Copy4";
                            [cenc barrierAfterQueueStages:MTLStageFragment
                                             beforeStages:MTLStageDispatch
                                        visibilityOptions:MTL4VisibilityOptionDevice];
                            id<MTL4ArgumentTable> tc = pkt.m4ArgTableC;
                            [cenc setArgumentTable:tc];
                            if (!needPostAux && postCopyFastPso_) {
                                [cenc setComputePipelineState:postCopyFastPso_];
                                [tc setTexture:cTex.gpuResourceID atIndex:0];
                                [tc setAddress:outBuf.gpuAddress atIndex:0];
                                [tc setAddress:out16Buf.gpuAddress atIndex:1];
                                [tc setAddress:uSlice.gpuAddress atIndex:2];
                                const size_t xGroups = ((_framebufferWidth + 3u) / 4u + 15u) / 16u;
                                [cenc dispatchThreadgroups:MTLSizeMake(xGroups, (_framebufferHeight + 15u) / 16u, 1)
                                     threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                            } else if (activePostCpuPso) {
                                [cenc setComputePipelineState:activePostCpuPso];
                                [tc setTexture:cTex.gpuResourceID atIndex:0];
                                [tc setTexture:polyInfoTex_.gpuResourceID atIndex:1];
                                [tc setTexture:activeDepthTex.gpuResourceID atIndex:2];
                                [tc setAddress:outBuf.gpuAddress atIndex:0];
                                [tc setAddress:out16Buf.gpuAddress atIndex:1];
                                [tc setAddress:uSlice.gpuAddress atIndex:2];
                                [cenc dispatchThreadgroups:MTLSizeMake((_framebufferWidth + 15u) / 16u,
                                                                       (_framebufferHeight + 15u) / 16u, 1)
                                     threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                            }
                            [cenc endEncoding];
                        }
                    }

                    if (needIndoorProbe && !didIndoorProbe && probeSlice.cpuPtr) {
                        id<MTL4ComputeCommandEncoder> penc4 = [cb4 computeCommandEncoder];
                        if (penc4) {
                            penc4.label = @"DesmumeMetal.3D.IndoorProbe4";
                            [penc4 barrierAfterQueueStages:MTLStageFragment
                                              beforeStages:MTLStageDispatch
                                         visibilityOptions:MTL4VisibilityOptionDevice];
                            id<MTL4ArgumentTable> tc = pkt.m4ArgTableC;
                            [penc4 setArgumentTable:tc];
                            [penc4 setComputePipelineState:indoorProbePso_];
                            [tc setTexture:cTex.gpuResourceID atIndex:0];
                            [tc setAddress:indoorProbeBuf_[slot].gpuAddress atIndex:0];
                            [tc setAddress:probeSlice.gpuAddress atIndex:1];
                            [penc4 dispatchThreadgroups:MTLSizeMake(1, 1, 1)
                                  threadsPerThreadgroup:MTLSizeMake(16, 12, 1)];
                            [penc4 endEncoding];
                            didIndoorProbe = true;
                            slotIndoorProbePending_[slot] = true;
                        }
                    }

                    uint64_t readyVal = 0;
                    pendingTimelineVal_ = pkt.seq;
                    slotSeq_[slot] = pkt.seq;
                    slotUsedPostTex_[slot] = usedPostTexThisFrame;
                    slotFusedEnhance_[slot] = fusedEnhanceThisFrame;
                    slotSuperResActive_[slot] = didSuperResThisFrame;
                    if (fusedEnhanceThisFrame) {
                        slotFusedShadowMode_[slot] = shParams.shadowMode;
                        slotFusedAaPreset_[slot] = shParams.aaPreset;
                        slotFusedUseWBuffer_[slot] = shParams.useWBuffer;
                        slotFusedClearDepth_[slot] = shParams.clearDepth;
                        slotFusedShW_[slot] = shParams.shWidth;
                        slotFusedShH_[slot] = shParams.shHeight;
                    }
                    slotHasCpuCopy_[slot] = wantCpuCopy;
                    gRuntime->Commit3DFrame(pkt, &readyVal);
                    slotReadyEventVal_[slot] = readyVal;
                    pendingFinish_ = true;
                    _renderNeedsFinish = true;
                    _renderNeedsFlushMain = true;
                    _renderNeedsFlush16 = true;
                    return RENDER3DERROR_NOERR;
                }
            }
#endif
            // Metal 3 fallback path
            if (pkt.m3CmdBuf) {
                if (!pendingTexUpscales_.empty() && texStageBuf_[slot]) {
                    id<MTLComputeCommandEncoder> uenc = [pkt.m3CmdBuf computeCommandEncoder];
                    if (uenc) {
                        uenc.label = @"DesmumeMetal.3D.TexXbrz3";
                        id<MTLComputePipelineState> lastUpscalePso = nil;
                        id<MTLBuffer> stageBuf = texStageBuf_[slot];
                        for (const PendingTexUpscale& job : pendingTexUpscales_) {
                            id<MTLComputePipelineState> pso = nil;
                            if (job.filterMode == 2u) {
                                pso = (job.scale == 4u)
                                          ? (anime4k4xPso_ ?: xbrz4xPso_)
                                          : (anime4k2xPso_ ?: xbrz2xPso_);
                            } else {
                                pso = (job.scale == 4u) ? xbrz4xPso_ : xbrz2xPso_;
                            }
                            if (!pso || !job.scratchTex || !job.dstTex) continue;
                            if (pso != lastUpscalePso) {
                                [uenc setComputePipelineState:pso];
                                lastUpscalePso = pso;
                            }
                            [uenc setBuffer:stageBuf offset:job.pixelsOffset atIndex:0];
                            [uenc setBuffer:stageBuf offset:job.paramsOffset atIndex:1];
                            [uenc setTexture:job.scratchTex atIndex:0];
                            [uenc dispatchThreadgroups:MTLSizeMake((job.srcW + 7u) / 8u, (job.srcH + 7u) / 8u, 1)
                                 threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                        }
                        [uenc endEncoding];
                    }
                    id<MTLBlitCommandEncoder> benc = [pkt.m3CmdBuf blitCommandEncoder];
                    if (benc) {
                        benc.label = @"DesmumeMetal.3D.TexXbrzBlit3";
                        for (const PendingTexUpscale& job : pendingTexUpscales_) {
                            if (!job.scratchTex || !job.dstTex) continue;
                            [benc copyFromTexture:job.scratchTex
                                      sourceSlice:0
                                      sourceLevel:0
                                     sourceOrigin:MTLOriginMake(0, 0, 0)
                                       sourceSize:MTLSizeMake(job.dstW, job.dstH, 1)
                                        toTexture:job.dstTex
                                 destinationSlice:0
                                 destinationLevel:0
                                destinationOrigin:MTLOriginMake(0, 0, 0)];
                            if (job.mipmapped) {
                                [benc generateMipmapsForTexture:job.dstTex];
                            }
                        }
                        [benc endEncoding];
                    }
                    pendingTexUpscales_.clear();
                }

                if (useEnhLighting && runSunShadowPass && sunShadowTex_ && vBuf && !batches_.empty()) {
                    MTLRenderPassDescriptor* srp = [MTLRenderPassDescriptor renderPassDescriptor];
                    srp.depthAttachment.texture = sunShadowTex_;
                    srp.depthAttachment.loadAction = MTLLoadActionClear;
                    srp.depthAttachment.storeAction = MTLStoreActionStore;
                    srp.depthAttachment.clearDepth = 1.0;
                    id<MTLRenderCommandEncoder> senc = [pkt.m3CmdBuf renderCommandEncoderWithDescriptor:srp];
                    if (senc) {
                        senc.label = @"DesmumeMetal.3D.SunShadow3";
                        const double sunSz = double(sunShadowTexSize_ > 0u ? sunShadowTexSize_ : kSunShadowMapSize);
                        [senc setViewport:MTLViewport{0.0, 0.0, sunSz, sunSz, 0.0, 1.0}];
                        [senc setCullMode:MTLCullModeNone];
                        if (activeGameProfile_ == METAL3D_GAME_PROFILE_DQM_JOKER ||
                            activeGameProfile_ == METAL3D_GAME_PROFILE_ZELDA_DS ||
                            activeGameProfile_ == METAL3D_GAME_PROFILE_POKEMON_DS ||
                            activeGameProfile_ == METAL3D_GAME_PROFILE_RAYMAN_DS) {
                            [senc setDepthBias:1.5f slopeScale:1.75f clamp:0.004f];
                        } else {
                            [senc setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
                        }
                        [senc setDepthStencilState:dssSunDepth_];
                        [senc setVertexBuffer:vBuf offset:0 atIndex:0];
                        [senc setVertexBytes:&enhUniforms_ length:sizeof(enhUniforms_) atIndex:1];
                        [senc setFragmentBytes:&uniforms_ length:sizeof(uniforms_) atIndex:0];
                        id<MTLRenderPipelineState> lastSunPso = nil;
                        id<MTLTexture> lastSunTex = nil;
                        auto emitSunBatch = [&](const DrawBatch& b) {
                            if (!b.isShadowCaster) return;
                            id<MTLRenderPipelineState> spso = b.noDiscard ? sunDepthOpaquePso_ : sunDepthAlphaPso_;
                            if (!spso) return;
                            if (spso != lastSunPso) {
                                [senc setRenderPipelineState:spso];
                                lastSunPso = spso;
                            }
                            if (!b.noDiscard) {
                                id<MTLTexture> t = b.texture ?: whiteTex_;
                                if (t && t != lastSunTex) {
                                    [senc setFragmentTexture:t atIndex:0];
                                    lastSunTex = t;
                                }
                            }
                            [senc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:b.firstVertex vertexCount:b.vertexCount];
                        };
                        for (const DrawBatch& b : batches_) emitSunBatch(b);
                        for (const DrawBatch& b : sunOffscreenBatches_) emitSunBatch(b);
                        [senc endEncoding];
                    }
                }

                MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
                if (useMsaa) {
                    rp.colorAttachments[0].texture = msaaColorTex_;
                    rp.colorAttachments[0].resolveTexture = cTex;
                    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rp.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
                } else {
                    rp.colorAttachments[0].texture = cTex;
                    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                }
                rp.colorAttachments[0].clearColor =
                    MTLClearColorMake(clearColor_[0], clearColor_[1], clearColor_[2], clearColor_[3]);

                if (!use1Mrt) {
                    rp.colorAttachments[1].texture = polyInfoTex_;
                    rp.colorAttachments[1].loadAction = MTLLoadActionClear;
                    rp.colorAttachments[1].storeAction = needPostAux ? MTLStoreActionStore : MTLStoreActionDontCare;
                    rp.colorAttachments[1].clearColor = MTLClearColorMake(
                        double(uniforms_.clearPolyID) / 63.0, 0.0, clearFogBit_, 1.0);
                }

                rp.depthAttachment.texture = useMsaa ? msaaDepthTex_ : activeDepthTex;
                rp.depthAttachment.loadAction = MTLLoadActionClear;
                if (useMsaa && needShadows) {
                    rp.depthAttachment.resolveTexture = activeDepthTex;
                    rp.depthAttachment.storeAction = MTLStoreActionMultisampleResolve;
                    rp.depthAttachment.depthResolveFilter = MTLMultisampleDepthResolveFilterSample0;
                } else {
                    rp.depthAttachment.storeAction =
                        (!useMsaa && (needPostAux || needShadows || useTemporalThisFrame)) ? MTLStoreActionStore : MTLStoreActionDontCare;
                }
                rp.depthAttachment.clearDepth = clearDepth_;

                rp.stencilAttachment.texture = useMsaa ? msaaStencilTex_ : stencilTex_;
                rp.stencilAttachment.loadAction = MTLLoadActionClear;
                rp.stencilAttachment.storeAction = MTLStoreActionDontCare;
                rp.stencilAttachment.clearStencil = uniforms_.clearPolyID & 0x3Fu;

                id<MTLRenderCommandEncoder> enc = [pkt.m3CmdBuf renderCommandEncoderWithDescriptor:rp];
                if (enc) {
                    enc.label = @"DesmumeMetal.3D.Geom3";
                    [enc setFrontFacingWinding:MTLWindingCounterClockwise];

                    if (useClearImage_ && activeClearImagePso && cClr && cDep && cFog) {
                        [enc setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
                        [enc setRenderPipelineState:activeClearImagePso];
                        [enc setDepthStencilState:dssAlwaysWrite_];
                        [enc setStencilReferenceValue:(uniforms_.clearPolyID & 0x3Fu)];
                        [enc setCullMode:MTLCullModeNone];
                        [enc setFragmentTexture:cClr atIndex:0];
                        [enc setFragmentTexture:cDep atIndex:1];
                        if (!use1Mrt) {
                            [enc setFragmentTexture:cFog atIndex:2];
                            [enc setFragmentBytes:&uniforms_ length:sizeof(uniforms_) atIndex:0];
                        }
                        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    }

                    if (!batches_.empty() && vBuf) {
                        [enc setVertexBuffer:vBuf offset:0 atIndex:0];
                        [enc setVertexBytes:&uniforms_ length:sizeof(uniforms_) atIndex:3];
                        [enc setFragmentBytes:&uniforms_ length:sizeof(uniforms_) atIndex:0];
                        if (useEnhLighting && smoothNormalBuf_[slot] && activeSunTex) {
                            [enc setVertexBuffer:smoothNormalBuf_[slot] offset:0 atIndex:1];
                            [enc setVertexBytes:&enhUniforms_ length:sizeof(enhUniforms_) atIndex:2];
                            [enc setFragmentBytes:&enhUniforms_ length:sizeof(enhUniforms_) atIndex:1];
                            [enc setFragmentTexture:activeSunTex atIndex:1];
                        }

                        uint32_t lastVp = UINT32_MAX;
                        uint8_t lastCullDs = 0xFFu;
                        id<MTLRenderPipelineState> lastPso = nil;
                        id<MTLDepthStencilState> lastDss = nil;
                        uint32_t lastStencilRef = UINT32_MAX;
                        id<MTLTexture> lastTex = nil;
                        int lastDepthBiasState = -1;
                        auto bindPso = [&](id<MTLRenderPipelineState> pso) {
                            if (pso && pso != lastPso) {
                                [enc setRenderPipelineState:pso];
                                lastPso = pso;
                            }
                        };
                        auto bindDss = [&](id<MTLDepthStencilState> dss) {
                            if (dss && dss != lastDss) {
                                [enc setDepthStencilState:dss];
                                lastDss = dss;
                            }
                        };
                        auto bindStencil = [&](uint32_t ref) {
                            if (ref != lastStencilRef) {
                                [enc setStencilReferenceValue:ref];
                                lastStencilRef = ref;
                            }
                        };
                        auto bindTex = [&](id<MTLTexture> tex) {
                            if (tex && tex != lastTex) {
                                [enc setFragmentTexture:tex atIndex:0];
                                lastTex = tex;
                            }
                        };
                        auto bindDepthBias = [&](int mode) {
                            if (mode != lastDepthBiasState) {
                                if (mode == 1) {
                                    [enc setDepthBias:-128.0f slopeScale:-2.0f clamp:-0.000031f];
                                } else if (mode == 2) {
                                    if (protectCharStencil) {
                                        // Depth32Float ULP near d=0.95..0.999 is ~5.96e-8; -42000 ULPs (clamped -0.0035)
                                        // bridges quantized 2D-in-3D floor tile seams without cutting shadows while stencil bit 0x80 protects hero/NPC boots & legs.
                                        [enc setDepthBias:-42000.0f slopeScale:-2.5f clamp:-0.0035f];
                                    } else {
                                        [enc setDepthBias:-128.0f slopeScale:-1.5f clamp:-0.00008f];
                                    }
                                } else {
                                    [enc setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
                                }
                                lastDepthBiasState = mode;
                            }
                        };

                        bool shadowCatchersEmitted = false;
                        auto emitShadowCatchers = [&]() {
                            if (shadowCatchersEmitted || (!canEmitClearCatcher && !canEmitPlaneCatchers)) {
                                return;
                            }
                            shadowCatchersEmitted = true;
                            bindDepthBias(0);
                            [enc setCullMode:MTLCullModeNone];
                            lastCullDs = 0xFFu;
                            bindStencil(0x80u);
                            if (canEmitClearCatcher) {
                                bindPso(activeClearShadowCatcherPso);
                                bindDss(dssClearShadowCatcher_);
                                [enc setViewport:MTLViewport{0.0, 0.0, double(curRenderW), double(curRenderH), 0.0, 1.0}];
                                [enc setFragmentTexture:cClr atIndex:0];
                                [enc setFragmentTexture:cDep atIndex:2];
                                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                                lastTex = nil;
                                lastVp = UINT32_MAX;
                                lastCullDs = 0xFFu;
                                return;
                            }
                            bindDepthBias(useZBufFast ? 2 : 0);
                            bindPso(activeShadowCatcherPso);
                            bindDss(dssShadowCatcher_);
                            for (const ShadowCatcherBatch& sc : shadowCatcherBatches_) {
                                if (sc.viewportVal != lastVp) {
                                    [enc setViewport:makeViewport(sc.viewportVal)];
                                    lastVp = sc.viewportVal;
                                }
                                [enc drawPrimitives:MTLPrimitiveTypeTriangle
                                        vertexStart:sc.firstVertex
                                        vertexCount:sc.vertexCount];
                            }
                        };
                        const bool emitCatchersBeforeTrans =
                            !hasShadowVolumeThisFrame_ || suppressNativeShadowVolumes;

                        auto emitBatch = [&](const DrawBatch& b) {
                            if (b.suppressBlobShadow && allowSuppressNativeShadows) return;
                            if (b.isShadow && suppressNativeShadowVolumes) return;
                            if (emitCatchersBeforeTrans && b.isTranslucent) {
                                emitShadowCatchers();
                            }
                            if (b.viewportVal != lastVp) {
                                [enc setViewport:makeViewport(b.viewportVal)];
                                lastVp = b.viewportVal;
                            }
                            if (b.cullMode != lastCullDs) {
                                [enc setCullMode:selectCull(b.cullMode)];
                                lastCullDs = b.cullMode;
                            }
                            const MTLPrimitiveType prim =
                                b.wireframe ? MTLPrimitiveTypeLine : MTLPrimitiveTypeTriangle;

                            if (b.isShadow) {
                                bindDepthBias(0);
                                const int de = b.depthEqual ? 1 : 0;
                                if (!activeShadowPso) return;
                                if (b.polyID == 0u) {
                                    bindPso(activeShadowPso);
                                    bindDss(dssShadowMask_[de]);
                                    bindStencil(0x80u);
                                    [enc drawPrimitives:prim vertexStart:b.firstVertex vertexCount:b.vertexCount];
                                } else {
                                    bindPso(activeShadowPso);
                                    bindDss(dssShadowPass2_[de]);
                                    bindStencil(b.polyID);
                                    [enc drawPrimitives:prim vertexStart:b.firstVertex vertexCount:b.vertexCount];

                                    if (b.isTranslucent) {
                                        bindDss(dssShadowPass3_[de]);
                                        bindStencil(0xC0u | b.polyID);
                                        [enc drawPrimitives:prim vertexStart:b.firstVertex vertexCount:b.vertexCount];
                                    }

                                    bindDss(dssShadowPass4_[de]);
                                    bindStencil((b.isTranslucent ? 0xC0u : 0x80u) | b.polyID);
                                    [enc drawPrimitives:prim vertexStart:b.firstVertex vertexCount:b.vertexCount];

                                    id<MTLRenderPipelineState> colorPso = b.blend ? activeBlendPso : activeOpaquePso;
                                    if (!colorPso) return;
                                    bindPso(colorPso);
                                    bindDss(selectShadowPass5Dss(b.depthEqual, b.depthWrite));
                                    bindStencil(0x80u);
                                    bindTex(whiteTex_);
                                    [enc drawPrimitives:prim vertexStart:b.firstVertex vertexCount:b.vertexCount];
                                }
                            } else {
                                const bool batchUseEnh = useEnhLighting && !b.isBackdropTile;
                                id<MTLRenderPipelineState> pso =
                                    b.blend
                                        ? (batchUseEnh ? (activeEnhBlendPso ?: activeBlendPso) : activeBlendPso)
                                        : (b.isTranslucent
                                               ? (batchUseEnh
                                                      ? (b.noDiscard ? (activeEnhOpaqueNoDiscardPso ?: activeOpaqueNoDiscardPso)
                                                                     : (activeEnhOpaquePso ?: activeOpaquePso))
                                                      : (b.noDiscard ? activeOpaqueNoDiscardPso : activeOpaquePso))
                                               : (batchUseEnh
                                                      ? (b.noDiscard ? (activeEnhOpaqueNoDiscardPso ?: activeOpaqueNoDiscardPso)
                                                                     : (activeEnhOpaquePso ?: activeOpaquePso))
                                                      : (b.noDiscard ? activeOpaqueNoDiscardPso : activeOpaquePso)));
                                if (!pso) return;
                                bindPso(pso);
                                bindDepthBias((useZBufFast && b.depthEqual) ? 1 : 0);
                                if (b.isTranslucent) {
                                    bindDss(selectTranslucentDss(b.depthEqual, b.depthWrite));
                                    bindStencil(0x40u | b.polyID);
                                } else {
                                    bindDss(selectOpaqueDss(b.depthEqual, b.depthWrite));
                                    bindStencil((protectCharStencil && !b.isBackdropTile) ? (0x80u | b.polyID) : b.polyID);
                                }
                                bindTex(b.texture ?: whiteTex_);
                                [enc drawPrimitives:prim vertexStart:b.firstVertex vertexCount:b.vertexCount];
                            }
                        };
                        if (useZBufFast) {
                            // Emit solid discard-free opaque geometry first to unlock TBDR HSR/Early-Z
                            // rejection for occluded cutout/alpha-test polygons in Pass 2.
                            auto isSolidOpaque = [](const DrawBatch& b) -> bool {
                                return !b.isShadow && !b.isTranslucent && !b.depthEqual && !b.wireframe && b.noDiscard;
                            };
                            for (const DrawBatch& b : batches_) {
                                if (isSolidOpaque(b)) emitBatch(b);
                            }
                            for (const DrawBatch& b : batches_) {
                                if (!isSolidOpaque(b)) emitBatch(b);
                            }
                        } else {
                            for (const DrawBatch& b : batches_) {
                                emitBatch(b);
                            }
                        }
                        emitShadowCatchers();
                    }
                    [enc endEncoding];
                }

                if (useActorAoMask) {
                    MTLRenderPassDescriptor* arp = [MTLRenderPassDescriptor renderPassDescriptor];
                    arp.colorAttachments[0].texture = aoMaskTex_;
                    arp.colorAttachments[0].loadAction = MTLLoadActionClear;
                    arp.colorAttachments[0].storeAction = MTLStoreActionStore;
                    arp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 0.0);
                    arp.depthAttachment.texture = aoMaskDepthTex_;
                    arp.depthAttachment.loadAction = MTLLoadActionClear;
                    arp.depthAttachment.storeAction = MTLStoreActionDontCare;
                    arp.depthAttachment.clearDepth = 1.0;
                    id<MTLRenderCommandEncoder> aenc = [pkt.m3CmdBuf renderCommandEncoderWithDescriptor:arp];
                    if (aenc) {
                        aenc.label = @"DesmumeMetal.3D.AoMask3";
                        [aenc setFrontFacingWinding:MTLWindingCounterClockwise];
                        [aenc setDepthStencilState:dssAoMask_];
                        [aenc setVertexBuffer:vBuf offset:0 atIndex:0];
                        [aenc setVertexBytes:&uniforms_ length:sizeof(uniforms_) atIndex:3];
                        [aenc setFragmentBytes:&uniforms_ length:sizeof(uniforms_) atIndex:0];
                        id<MTLRenderPipelineState> lastAoPso = nil;
                        id<MTLTexture> lastAoTex = nil;
                        uint32_t lastAoVp = UINT32_MAX;
                        uint8_t lastAoCull = 255u;
                        const uint32_t aoW = uint32_t(aoMaskTex_.width);
                        const uint32_t aoH = uint32_t(aoMaskTex_.height);
                        for (const DrawBatch& b : batches_) {
                            if (b.isShadow || b.wireframe || b.blobShadowCandidate ||
                                (b.isTranslucent && !b.depthWrite) || b.vertexCount < 3u) {
                                continue;
                            }
                            if (b.viewportVal != lastAoVp) {
                                [aenc setViewport:makeShViewport(b.viewportVal, aoW, aoH)];
                                lastAoVp = b.viewportVal;
                            }
                            if (b.cullMode != lastAoCull) {
                                [aenc setCullMode:selectCull(b.cullMode)];
                                lastAoCull = b.cullMode;
                            }
                            id<MTLRenderPipelineState> apso = b.noDiscard ? aoMaskOpaquePso_ : aoMaskAlphaPso_;
                            if (apso != lastAoPso) {
                                [aenc setRenderPipelineState:apso];
                                lastAoPso = apso;
                            }
                            if (!b.noDiscard) {
                                id<MTLTexture> t = b.texture ?: whiteTex_;
                                if (t && t != lastAoTex) {
                                    [aenc setFragmentTexture:t atIndex:0];
                                    lastAoTex = t;
                                }
                            }
                            [aenc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:b.firstVertex vertexCount:b.vertexCount];
                        }
                        [aenc endEncoding];
                    }
                }

                bool usedPostTexThisFrame = false;
                bool didIndoorProbe = false;
                bool didSuperResThisFrame = false;
                if (runTexPostChain && (postTex || fusedEnhanceThisFrame) && gpuPostStages > 0u && useRenderEnhance) {
                    id<MTLTexture> curTex = cTex;
                    const MTLSize fullGroups = MTLSizeMake((curRenderW + 15u) / 16u,
                                                           (curRenderH + 15u) / 16u, 1);
                    const MTLSize tg16 = MTLSizeMake(16, 16, 1);
                    const bool needEdgeCompute = needEdgeOrFog && (activePostTexPso != nil);
                    const bool needShadowCompute = needShadows && (activeShadowTexA != nil) && (shadowTexB_ != nil);

                    if (needEdgeCompute || needShadowCompute || needIndoorProbe) {
                        id<MTLComputeCommandEncoder> cenc = [pkt.m3CmdBuf computeCommandEncoder];
                        if (cenc) {
                            cenc.label = @"DesmumeMetal.3D.PostShadow3";
                            if (needIndoorProbe) {
                                [cenc setComputePipelineState:indoorProbePso_];
                                [cenc setTexture:cTex atIndex:0];
                                [cenc setBuffer:indoorProbeBuf_[slot] offset:0 atIndex:0];
                                [cenc setBytes:&probeParams length:sizeof(probeParams) atIndex:1];
                                [cenc dispatchThreadgroups:MTLSizeMake(1, 1, 1)
                                     threadsPerThreadgroup:MTLSizeMake(16, 12, 1)];
                                didIndoorProbe = true;
                                slotIndoorProbePending_[slot] = true;
                            }
                            if (needEdgeCompute) {
                                [cenc setComputePipelineState:activePostTexPso];
                                [cenc setTexture:curTex atIndex:0];
                                [cenc setTexture:polyInfoTex_ atIndex:1];
                                [cenc setTexture:activeDepthTex atIndex:2];
                                [cenc setTexture:postScratchTex_ atIndex:3];
                                [cenc setBytes:&uniforms_ length:sizeof(uniforms_) atIndex:0];
                                [cenc dispatchThreadgroups:fullGroups threadsPerThreadgroup:tg16];
                                curTex = postScratchTex_;
                            }

                            if (needShadowCompute) {
                                const MTLSize shGroups = MTLSizeMake((shParams.shWidth + 15u) / 16u,
                                                                     (shParams.shHeight + 15u) / 16u, 1);
                                id<MTLTexture> aoMaskBind = useActorAoMask ? aoMaskTex_ : whiteTex_;

                                [cenc setComputePipelineState:shadowDepthDownPso_];
                                [cenc setTexture:curTex atIndex:0];
                                [cenc setTexture:activeDepthTex atIndex:1];
                                [cenc setTexture:shadowTexB_ atIndex:2];
                                [cenc setTexture:aoMaskBind atIndex:3];
                                [cenc setBytes:&shParams length:sizeof(shParams) atIndex:0];
                                [cenc dispatchThreadgroups:shGroups threadsPerThreadgroup:tg16];

                                [cenc setComputePipelineState:shadowMapPso_];
                                [cenc setTexture:shadowTexB_ atIndex:0];
                                [cenc setTexture:activeShadowTexA atIndex:1];
                                [cenc setBytes:&shParams length:sizeof(shParams) atIndex:0];
                                [cenc dispatchThreadgroups:shGroups threadsPerThreadgroup:tg16];

                                [cenc setComputePipelineState:shadowBlurHPso_];
                                [cenc setTexture:activeShadowTexA atIndex:0];
                                [cenc setTexture:shadowTexB_ atIndex:1];
                                [cenc setTexture:aoMaskBind atIndex:2];
                                [cenc setBytes:&shParams length:sizeof(shParams) atIndex:0];
                                [cenc dispatchThreadgroups:shGroups threadsPerThreadgroup:tg16];

                                [cenc setComputePipelineState:shadowBlurVPso_];
                                [cenc setTexture:shadowTexB_ atIndex:0];
                                [cenc setTexture:activeShadowTexA atIndex:1];
                                [cenc setTexture:aoMaskBind atIndex:2];
                                [cenc setBytes:&shParams length:sizeof(shParams) atIndex:0];
                                [cenc dispatchThreadgroups:shGroups threadsPerThreadgroup:tg16];
                            }
                            [cenc endEncoding];
                        }
                    }

                    if (!fusedEnhanceThisFrame) {
                        id<MTLTexture> enhanceDst = runSuperResThisFrame ? mfxInTex_ : postTex;
                        MTLRenderPassDescriptor* prp = [MTLRenderPassDescriptor renderPassDescriptor];
                        prp.colorAttachments[0].texture = enhanceDst;
                        prp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                        prp.colorAttachments[0].storeAction = MTLStoreActionStore;
                        id<MTLRenderCommandEncoder> penc = [pkt.m3CmdBuf renderCommandEncoderWithDescriptor:prp];
                        if (penc) {
                            penc.label = @"DesmumeMetal.3D.PostEnhance3";
                            id<MTLTexture> depthBind = needShadows ? activeDepthTex : dummyFloatTex_;
                            id<MTLTexture> shBind = needShadows ? activeShadowTexA : whiteTex_;
                            id<MTLTexture> aoMaskBind = useActorAoMask ? aoMaskTex_ : whiteTex_;
                            [penc setRenderPipelineState:postEnhanceRenderPso_];
                            [penc setFragmentTexture:curTex atIndex:0];
                            [penc setFragmentTexture:depthBind atIndex:1];
                            [penc setFragmentTexture:shBind atIndex:2];
                            [penc setFragmentTexture:aoMaskBind atIndex:3];
                            [penc setFragmentBytes:&shParams length:sizeof(shParams) atIndex:0];
                            [penc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                            [penc endEncoding];
                            curTex = enhanceDst;
                            if (!runSuperResThisFrame) {
                                usedPostTexThisFrame = true;
                            }
                        }

                        if (runSuperResThisFrame) {
                            id<MTLTexture> mfxRgbOut = mfxInTex_;
#if DM_HAS_METALFX_SDK
                            if (useTemporalThisFrame) {
                                const bool doMotion = !mfxTemporalReset;
                                const uint32_t qw = uint32_t(mfxLuma4Tex_[mfxCurrLuma].width);
                                const uint32_t qh = uint32_t(mfxLuma4Tex_[mfxCurrLuma].height);
                                {
                                    id<MTLComputeCommandEncoder> fenc = [pkt.m3CmdBuf computeCommandEncoder];
                                    if (fenc) {
                                        fenc.label = @"DesmumeMetal.3D.MfxLuma3";
                                        [fenc setComputePipelineState:mfxLumaPso_];
                                        [fenc setTexture:mfxInTex_ atIndex:0];
                                        [fenc setTexture:mfxLuma4Tex_[mfxCurrLuma] atIndex:1];
                                        [fenc setTexture:mfxLuma16Tex_[mfxCurrLuma] atIndex:2];
                                        [fenc dispatchThreadgroups:MTLSizeMake((qw + 15u) / 16u, (qh + 15u) / 16u, 1)
                                             threadsPerThreadgroup:tg16];
                                        [fenc endEncoding];
                                    }
                                }
                                if (doMotion) {
                                    id<MTLBlitCommandEncoder> blit = [pkt.m3CmdBuf blitCommandEncoder];
                                    if (blit) {
                                        [blit fillBuffer:mfxCutCounterBuf_ range:NSMakeRange(0, 16) value:0];
                                        [blit endEncoding];
                                    }
                                    id<MTLComputeCommandEncoder> fenc = [pkt.m3CmdBuf computeCommandEncoder];
                                    if (fenc) {
                                        fenc.label = @"DesmumeMetal.3D.MfxFlow3";
                                        const uint32_t cW = uint32_t(mfxLuma16Tex_[mfxCurrLuma].width);
                                        const uint32_t cH = uint32_t(mfxLuma16Tex_[mfxCurrLuma].height);
                                        const uint32_t cBx = std::max(1u, (cW + 7u) / 8u);
                                        const uint32_t cBy = std::max(1u, (cH + 7u) / 8u);
                                        const uint32_t fBx = std::max(1u, (qw + 7u) / 8u);
                                        const uint32_t fBy = std::max(1u, (qh + 7u) / 8u);
                                        Nds3DFlowMatchParams coarseP{cW, cH, cBx, cBy, 0u, 0u, 1u, 0u};
                                        Nds3DFlowMatchParams fineP{qw, qh, fBx, fBy, cBx, cBy, 4u, 0u};
                                        uint32_t dims[4] = {uint32_t(curRenderW), uint32_t(curRenderH), fBx, fBy};

                                        [fenc setComputePipelineState:mfxCoarsePso_];
                                        [fenc setTexture:mfxLuma16Tex_[mfxCurrLuma] atIndex:0];
                                        [fenc setTexture:mfxLuma16Tex_[mfxPrevLuma] atIndex:1];
                                        [fenc setBytes:&coarseP length:sizeof(coarseP) atIndex:0];
                                        [fenc setBuffer:mfxCoarseMvBuf_ offset:0 atIndex:1];
                                        [fenc dispatchThreadgroups:MTLSizeMake(cBx, cBy, 1)
                                             threadsPerThreadgroup:tg16];

                                        [fenc setComputePipelineState:mfxFinePso_];
                                        [fenc setTexture:mfxLuma4Tex_[mfxCurrLuma] atIndex:0];
                                        [fenc setTexture:mfxLuma4Tex_[mfxPrevLuma] atIndex:1];
                                        [fenc setBytes:&fineP length:sizeof(fineP) atIndex:0];
                                        [fenc setBuffer:mfxCoarseMvBuf_ offset:0 atIndex:1];
                                        [fenc setBuffer:mfxFineMvBuf_ offset:0 atIndex:2];
                                        [fenc setBuffer:mfxCutCounterBuf_ offset:0 atIndex:3];
                                        [fenc dispatchThreadgroups:MTLSizeMake(fBx, fBy, 1)
                                             threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

                                        [fenc setComputePipelineState:mfxUpsampleMvPso_];
                                        [fenc setBuffer:mfxFineMvBuf_ offset:0 atIndex:0];
                                        [fenc setBuffer:mfxCutCounterBuf_ offset:0 atIndex:1];
                                        [fenc setBuffer:mfxCutFlagBuf_[slot] offset:0 atIndex:2];
                                        [fenc setBytes:dims length:sizeof(dims) atIndex:3];
                                        [fenc setTexture:mfxMotionTex_ atIndex:0];
                                        [fenc setTexture:mfxLuma4Tex_[mfxCurrLuma] atIndex:1];
                                        [fenc setTexture:mfxLuma4Tex_[mfxPrevLuma] atIndex:2];
                                        [fenc dispatchThreadgroups:fullGroups threadsPerThreadgroup:tg16];
                                        [fenc endEncoding];
                                    }
                                }
                                if (!mfxTemporalIsM4_) {
                                    id<MTLFXTemporalScaler> t3 = mfxTemporalScaler_;
                                    t3.colorTexture = mfxInTex_;
                                    t3.depthTexture = activeDepthTex;
                                    t3.motionTexture = mfxMotionTex_;
                                    t3.outputTexture = mfxUpOutTex_;
                                    t3.jitterOffsetX = mfxJitterX;
                                    t3.jitterOffsetY = mfxJitterY;
                                    t3.motionVectorScaleX = 4.0f;
                                    t3.motionVectorScaleY = 4.0f;
                                    t3.depthReversed = NO;
                                    t3.reset = mfxTemporalReset ? YES : NO;
                                    [t3 encodeToCommandBuffer:pkt.m3CmdBuf];
                                    t3.colorTexture = nil;
                                    t3.depthTexture = nil;
                                    t3.motionTexture = nil;
                                    t3.outputTexture = nil;
                                    mfxRgbOut = mfxUpOutTex_;
                                    didSuperResThisFrame = true;
                                }
                            } else if (useSpatialThisFrame && !mfxSpatialIsM4_) {
                                id<MTLFXSpatialScaler> s3 = mfxSpatialScaler_;
                                s3.colorTexture = mfxInTex_;
                                s3.outputTexture = mfxUpOutTex_;
                                [s3 encodeToCommandBuffer:pkt.m3CmdBuf];
                                s3.colorTexture = nil;
                                s3.outputTexture = nil;
                                mfxRgbOut = mfxUpOutTex_;
                                didSuperResThisFrame = true;
                            }
#endif
                            MTLRenderPassDescriptor* mrp = [MTLRenderPassDescriptor renderPassDescriptor];
                            mrp.colorAttachments[0].texture = postTex;
                            mrp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                            mrp.colorAttachments[0].storeAction = MTLStoreActionStore;
                            id<MTLRenderCommandEncoder> menc = [pkt.m3CmdBuf renderCommandEncoderWithDescriptor:mrp];
                            if (menc) {
                                menc.label = @"DesmumeMetal.3D.MfxAlphaMerge3";
                                [menc setRenderPipelineState:mfxAlphaMergePso_];
                                [menc setFragmentTexture:mfxRgbOut atIndex:0];
                                [menc setFragmentTexture:mfxInTex_ atIndex:1];
                                [menc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                                [menc endEncoding];
                                curTex = postTex;
                                usedPostTexThisFrame = true;
                            }
                        }
                    }

                    if (wantCpuCopy && outBuf && postCopyFastPso_) {
                        id<MTLComputeCommandEncoder> ccenc = [pkt.m3CmdBuf computeCommandEncoder];
                        if (ccenc) {
                            ccenc.label = @"DesmumeMetal.3D.PostCopy3";
                            [ccenc setComputePipelineState:postCopyFastPso_];
                            [ccenc setTexture:curTex atIndex:0];
                            [ccenc setBuffer:outBuf offset:0 atIndex:0];
                            [ccenc setBuffer:out16Buf offset:0 atIndex:1];
                            [ccenc setBytes:&copyUniforms length:sizeof(copyUniforms) atIndex:2];
                            const size_t xGroups = ((_framebufferWidth + 3u) / 4u + 15u) / 16u;
                            [ccenc dispatchThreadgroups:MTLSizeMake(xGroups, (_framebufferHeight + 15u) / 16u, 1)
                                  threadsPerThreadgroup:tg16];
                            [ccenc endEncoding];
                        }
                    }
                } else if (runTexPostChain && postTex && gpuPostStages > 0u) {
                    id<MTLComputeCommandEncoder> cenc = [pkt.m3CmdBuf computeCommandEncoder];
                    if (cenc) {
                        cenc.label = @"DesmumeMetal.3D.PostChain3";
                        id<MTLTexture> curTex = cTex;
                        uint32_t remStages = gpuPostStages;
                        const MTLSize fullGroups = MTLSizeMake((_framebufferWidth + 15u) / 16u,
                                                               (_framebufferHeight + 15u) / 16u, 1);
                        const MTLSize tg16 = MTLSizeMake(16, 16, 1);

                        if (needEdgeOrFog && activePostTexPso) {
                            remStages--;
                            id<MTLTexture> dst = ((remStages & 1u) == 0u) ? postTex : postScratchTex_;
                            [cenc setComputePipelineState:activePostTexPso];
                            [cenc setTexture:curTex atIndex:0];
                            [cenc setTexture:polyInfoTex_ atIndex:1];
                            [cenc setTexture:activeDepthTex atIndex:2];
                            [cenc setTexture:dst atIndex:3];
                            [cenc setBytes:&uniforms_ length:sizeof(uniforms_) atIndex:0];
                            [cenc dispatchThreadgroups:fullGroups threadsPerThreadgroup:tg16];
                            curTex = dst;
                        }

                        if (needEnhance) {
                            if (needShadows && activeShadowTexA && shadowTexB_) {
                                const MTLSize shGroups = MTLSizeMake((shParams.shWidth + 15u) / 16u,
                                                                     (shParams.shHeight + 15u) / 16u, 1);
                                id<MTLTexture> aoMaskBind = useActorAoMask ? aoMaskTex_ : whiteTex_;

                                [cenc setComputePipelineState:shadowDepthDownPso_];
                                [cenc setTexture:curTex atIndex:0];
                                [cenc setTexture:activeDepthTex atIndex:1];
                                [cenc setTexture:shadowTexB_ atIndex:2];
                                [cenc setTexture:aoMaskBind atIndex:3];
                                [cenc setBytes:&shParams length:sizeof(shParams) atIndex:0];
                                [cenc dispatchThreadgroups:shGroups threadsPerThreadgroup:tg16];

                                [cenc setComputePipelineState:shadowMapPso_];
                                [cenc setTexture:shadowTexB_ atIndex:0];
                                [cenc setTexture:activeShadowTexA atIndex:1];
                                [cenc setBytes:&shParams length:sizeof(shParams) atIndex:0];
                                [cenc dispatchThreadgroups:shGroups threadsPerThreadgroup:tg16];

                                [cenc setComputePipelineState:shadowBlurHPso_];
                                [cenc setTexture:activeShadowTexA atIndex:0];
                                [cenc setTexture:shadowTexB_ atIndex:1];
                                [cenc setTexture:aoMaskBind atIndex:2];
                                [cenc setBytes:&shParams length:sizeof(shParams) atIndex:0];
                                [cenc dispatchThreadgroups:shGroups threadsPerThreadgroup:tg16];

                                [cenc setComputePipelineState:shadowBlurVPso_];
                                [cenc setTexture:shadowTexB_ atIndex:0];
                                [cenc setTexture:activeShadowTexA atIndex:1];
                                [cenc setTexture:aoMaskBind atIndex:2];
                                [cenc setBytes:&shParams length:sizeof(shParams) atIndex:0];
                                [cenc dispatchThreadgroups:shGroups threadsPerThreadgroup:tg16];
                            }

                            remStages--;
                            id<MTLTexture> dst = ((remStages & 1u) == 0u) ? postTex : postScratchTex_;
                            id<MTLTexture> depthBind = needShadows ? activeDepthTex : dummyFloatTex_;
                            id<MTLTexture> shBind = needShadows ? activeShadowTexA : whiteTex_;
                            id<MTLTexture> aoMaskBind = useActorAoMask ? aoMaskTex_ : whiteTex_;

                            [cenc setComputePipelineState:postEnhancePso_];
                            [cenc setTexture:curTex atIndex:0];
                            [cenc setTexture:depthBind atIndex:1];
                            [cenc setTexture:shBind atIndex:2];
                            [cenc setTexture:dst atIndex:3];
                            [cenc setTexture:aoMaskBind atIndex:4];
                            [cenc setBytes:&shParams length:sizeof(shParams) atIndex:0];
                            [cenc dispatchThreadgroups:fullGroups threadsPerThreadgroup:tg16];
                            curTex = dst;
                        }

                        usedPostTexThisFrame = (curTex == postTex);

                        if (wantCpuCopy && outBuf && postCopyFastPso_) {
                            [cenc setComputePipelineState:postCopyFastPso_];
                            [cenc setTexture:curTex atIndex:0];
                            [cenc setBuffer:outBuf offset:0 atIndex:0];
                            [cenc setBuffer:out16Buf offset:0 atIndex:1];
                            [cenc setBytes:&uniforms_ length:sizeof(uniforms_) atIndex:2];
                            const size_t xGroups = ((_framebufferWidth + 3u) / 4u + 15u) / 16u;
                            [cenc dispatchThreadgroups:MTLSizeMake(xGroups, (_framebufferHeight + 15u) / 16u, 1)
                                 threadsPerThreadgroup:tg16];
                        }
                        [cenc endEncoding];
                    }
                } else if (wantCpuCopy && outBuf && (postCopyFastPso_ || activePostCpuPso)) {
                    id<MTLComputeCommandEncoder> cenc = [pkt.m3CmdBuf computeCommandEncoder];
                    if (cenc) {
                        cenc.label = needPostAux ? (fogOnlyPost ? @"DesmumeMetal.3D.PostFog3" : @"DesmumeMetal.3D.Post3")
                                                 : @"DesmumeMetal.3D.Copy3";
                        if (!needPostAux && postCopyFastPso_) {
                            [cenc setComputePipelineState:postCopyFastPso_];
                            [cenc setTexture:cTex atIndex:0];
                            [cenc setBuffer:outBuf offset:0 atIndex:0];
                            [cenc setBuffer:out16Buf offset:0 atIndex:1];
                            [cenc setBytes:&uniforms_ length:sizeof(uniforms_) atIndex:2];
                            const size_t xGroups = ((_framebufferWidth + 3u) / 4u + 15u) / 16u;
                            [cenc dispatchThreadgroups:MTLSizeMake(xGroups, (_framebufferHeight + 15u) / 16u, 1)
                                 threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                        } else if (activePostCpuPso) {
                            [cenc setComputePipelineState:activePostCpuPso];
                            [cenc setTexture:cTex atIndex:0];
                            [cenc setTexture:polyInfoTex_ atIndex:1];
                            [cenc setTexture:activeDepthTex atIndex:2];
                            [cenc setBuffer:outBuf offset:0 atIndex:0];
                            [cenc setBuffer:out16Buf offset:0 atIndex:1];
                            [cenc setBytes:&uniforms_ length:sizeof(uniforms_) atIndex:2];
                            [cenc dispatchThreadgroups:MTLSizeMake((_framebufferWidth + 15u) / 16u,
                                                                   (_framebufferHeight + 15u) / 16u, 1)
                                 threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                        }
                        [cenc endEncoding];
                    }
                }

                if (needIndoorProbe && !didIndoorProbe) {
                    id<MTLComputeCommandEncoder> penc3 = [pkt.m3CmdBuf computeCommandEncoder];
                    if (penc3) {
                        penc3.label = @"DesmumeMetal.3D.IndoorProbe3";
                        [penc3 setComputePipelineState:indoorProbePso_];
                        [penc3 setTexture:cTex atIndex:0];
                        [penc3 setBuffer:indoorProbeBuf_[slot] offset:0 atIndex:0];
                        [penc3 setBytes:&probeParams length:sizeof(probeParams) atIndex:1];
                        [penc3 dispatchThreadgroups:MTLSizeMake(1, 1, 1)
                              threadsPerThreadgroup:MTLSizeMake(16, 12, 1)];
                        [penc3 endEncoding];
                        didIndoorProbe = true;
                        slotIndoorProbePending_[slot] = true;
                    }
                }

                uint64_t readyVal = 0;
                pendingTimelineVal_ = pkt.seq;
                slotSeq_[slot] = pkt.seq;
                slotUsedPostTex_[slot] = usedPostTexThisFrame;
                slotFusedEnhance_[slot] = fusedEnhanceThisFrame;
                slotSuperResActive_[slot] = didSuperResThisFrame;
                if (fusedEnhanceThisFrame) {
                    slotFusedShadowMode_[slot] = shParams.shadowMode;
                    slotFusedAaPreset_[slot] = shParams.aaPreset;
                    slotFusedUseWBuffer_[slot] = shParams.useWBuffer;
                    slotFusedClearDepth_[slot] = shParams.clearDepth;
                    slotFusedShW_[slot] = shParams.shWidth;
                    slotFusedShH_[slot] = shParams.shHeight;
                }
                slotHasCpuCopy_[slot] = wantCpuCopy;
                gRuntime->Commit3DFrame(pkt, &readyVal);
                slotReadyEventVal_[slot] = readyVal;
                pendingFinish_ = true;
                _renderNeedsFinish = true;
                _renderNeedsFlushMain = true;
                _renderNeedsFlush16 = true;
            }
        }
        return RENDER3DERROR_NOERR;
    }

    Render3DError RenderFinish() override {
        if (!pendingFinish_) return RENDER3DERROR_NOERR;
        pendingFinish_ = false;
        if (gRuntime && pendingTimelineVal_ > 0) {
#ifdef REWINDBOX_PERF
            const u64 t0 = rb_perf_now();
#endif
            gRuntime->Wait3D(pendingTimelineVal_, 250u);
#ifdef REWINDBOX_PERF
            rb_perf.wait3d += rb_perf_now() - t0;
#endif
        }
        dispSlot_ = drawSlot_;
        hasValidDisp_ = (colorTex_[dispSlot_] != nil);
        dispShown_ = false;
        slotToken_[dispSlot_] = hasValidDisp_ ? gMetalDisplayToken.fetch_add(1, std::memory_order_relaxed) : 0;
        displayDeferred_ = false;
        _renderNeedsFinish = false;
        gRbMetalDirect2D3D.rendererReady = hasValidDisp_ ? 1 : 0;
        return RENDER3DERROR_NOERR;
    }

    Render3DError RenderFlush(bool willFlushBuffer32, bool willFlushBuffer16) override {
        if (pendingFinish_) {
            RenderFinish();
        }
        if ((willFlushBuffer32 || willFlushBuffer16) && hasValidDisp_ && !slotHasCpuCopy_[dispSlot_]) {
            EnsureCpuReadbackForSlot(dispSlot_);
        }
        id<MTLBuffer> dispBuf = outColor8888Buf_[dispSlot_];
        if (willFlushBuffer32 && dispBuf) {
            dispShown_ = true;
            if (_outputFormat == NDSColorFormat_BGR888_Rev) {
                // Zero-copy UMA path: GetFramebuffer() already points to outColor8888Buf_[dispSlot_].contents!
                _renderNeedsFlushMain = false;
            } else {
                FragmentColor* dstMain = GPU->GetEngineMain()->Get3DFramebufferMain();
                if (dstMain) {
                    ColorspaceConvertBuffer8888To6665<false, false>(
                        reinterpret_cast<const u32*>(dispBuf.contents),
                        reinterpret_cast<u32*>(dstMain),
                        _framebufferPixCount);
                }
                _renderNeedsFlushMain = false;
            }
        }
        if (willFlushBuffer16) {
            u16* dst16 = GPU->GetEngineMain()->Get3DFramebuffer16ForWriting();
            if (dst16) {
                if (didWrite5551ThisFrame_ && outColor5551Buf_) {
                    std::memcpy(dst16, outColor5551Buf_.contents, _framebufferPixCount * sizeof(u16));
                } else if (dispBuf) {
                    // First frame of a DISPCAPCNT 16-bit capture: convert RGBA8888 -> RGBA5551 on CPU
                    // and arm lazy GPU 5551 output for the next 120 frames.
                    const uint32_t* __restrict src = static_cast<const uint32_t*>(dispBuf.contents);
                    for (size_t i = 0; i < _framebufferPixCount; ++i) {
                        const uint32_t p = src[i];
                        const uint16_t r5 = uint16_t((p >> 3u) & 0x1Fu);
                        const uint16_t g5 = uint16_t((p >> 11u) & 0x1Fu);
                        const uint16_t b5 = uint16_t((p >> 19u) & 0x1Fu);
                        const uint16_t a1 = (p & 0xFF000000u) ? 0x8000u : 0x0000u;
                        dst16[i] = a1 | (b5 << 10u) | (g5 << 5u) | r5;
                    }
                }
            }
            flush16Cooldown_ = 120u;
            _renderNeedsFlush16 = false;
        }
        return RENDER3DERROR_NOERR;
    }

private:
    bool EnsurePipelines() {
        if (pipelinesReady_) return geomOpaquePso_ != nil;
        pipelinesReady_ = true;
        if (!gRuntime || !gRuntime->Device() || !gLibrary) return false;
        id<MTLDevice> dev = gRuntime->Device();

        NSError* err = nil;
        id<MTLFunction> vGeom = [gLibrary newFunctionWithName:@"nds3d_geometry_vertex"];
        id<MTLFunction> fGeom = [gLibrary newFunctionWithName:@"nds3d_geometry_fragment"];
        id<MTLFunction> fGeomZ = [gLibrary newFunctionWithName:@"nds3d_geometry_fragment_zbuf"];
        id<MTLFunction> fGeomZOpq = [gLibrary newFunctionWithName:@"nds3d_geometry_fragment_zbuf_opaque"];
        id<MTLFunction> fShdw = [gLibrary newFunctionWithName:@"nds3d_shadow_stencil_fragment"];
        id<MTLFunction> fShdwZ = [gLibrary newFunctionWithName:@"nds3d_shadow_stencil_fragment_zbuf"];
        id<MTLFunction> fGeom1 = [gLibrary newFunctionWithName:@"nds3d_geometry_fragment_1mrt"];
        id<MTLFunction> fGeomZ1 = [gLibrary newFunctionWithName:@"nds3d_geometry_fragment_zbuf_1mrt"];
        id<MTLFunction> fGeomZOpq1 = [gLibrary newFunctionWithName:@"nds3d_geometry_fragment_zbuf_opaque_1mrt"];
        id<MTLFunction> fShdw1 = [gLibrary newFunctionWithName:@"nds3d_shadow_stencil_fragment_1mrt"];
        id<MTLFunction> fShdwZ1 = [gLibrary newFunctionWithName:@"nds3d_shadow_stencil_fragment_zbuf_1mrt"];
        id<MTLFunction> vFull = [gLibrary newFunctionWithName:@"nds3d_fullscreen_vertex"];
        id<MTLFunction> fClr  = [gLibrary newFunctionWithName:@"nds3d_clear_image_fragment"];
        id<MTLFunction> fClr1 = [gLibrary newFunctionWithName:@"nds3d_clear_image_fragment_1mrt"];
        id<MTLFunction> cPost = [gLibrary newFunctionWithName:@"nds3d_post_edgemark_fog"];
        id<MTLFunction> cPostTex = [gLibrary newFunctionWithName:@"nds3d_post_edgemark_fog_tex"];
        id<MTLFunction> cFogOnly = [gLibrary newFunctionWithName:@"nds3d_post_fog_only"];
        id<MTLFunction> cFogOnlyTex = [gLibrary newFunctionWithName:@"nds3d_post_fog_only_tex"];
        id<MTLFunction> cFast = [gLibrary newFunctionWithName:@"nds3d_post_copy_fast"];
        id<MTLFunction> cXbrz2x = [gLibrary newFunctionWithName:@"nds3d_xbrz_2x"];
        id<MTLFunction> cXbrz4x = [gLibrary newFunctionWithName:@"nds3d_xbrz_4x"];
        id<MTLFunction> cAnime4k2x = [gLibrary newFunctionWithName:@"nds3d_anime4k_2x"];
        id<MTLFunction> cAnime4k4x = [gLibrary newFunctionWithName:@"nds3d_anime4k_4x"];
        id<MTLFunction> cShadowDepthDown = [gLibrary newFunctionWithName:@"nds3d_shadow_depth_down"];
        id<MTLFunction> cShadowMap = [gLibrary newFunctionWithName:@"nds3d_shadow_map"];
        id<MTLFunction> cShadowBlurH = [gLibrary newFunctionWithName:@"nds3d_shadow_blur_h"];
        id<MTLFunction> cShadowBlurV = [gLibrary newFunctionWithName:@"nds3d_shadow_blur_v"];
        id<MTLFunction> fAoMaskOpq = [gLibrary newFunctionWithName:@"nds3d_ao_mask_opaque_fragment"];
        id<MTLFunction> fAoMaskAlp = [gLibrary newFunctionWithName:@"nds3d_ao_mask_alpha_fragment"];
        id<MTLFunction> cMfxLuma = [gLibrary newFunctionWithName:@"nds3d_mfx_luma_pyramid"];
        id<MTLFunction> cMfxCoarse = [gLibrary newFunctionWithName:@"nds_fg_block_match_coarse"];
        id<MTLFunction> cMfxFine = [gLibrary newFunctionWithName:@"nds_fg_block_match_fine"];
        id<MTLFunction> cMfxUpMv = [gLibrary newFunctionWithName:@"nds3d_mfx_upsample_mv"];
        id<MTLFunction> fMfxMerge = [gLibrary newFunctionWithName:@"nds3d_mfx_alpha_merge_fragment"];
        id<MTLFunction> cPostEnhance = [gLibrary newFunctionWithName:@"nds3d_post_enhance"];
        id<MTLFunction> fPostEnhance = [gLibrary newFunctionWithName:@"nds3d_post_enhance_fragment"];
        if (!vGeom || !fGeom || !fShdw || !vFull || !fClr || !cPost) return false;

        auto makeGeomPair = [&](id<MTLFunction> fragFn,
                                bool twoMrt,
                                id<MTLRenderPipelineState> __strong& outOpaque,
                                id<MTLRenderPipelineState> __strong& outBlend) {
            if (!fragFn) return;
            MTLRenderPipelineDescriptor* desc = [MTLRenderPipelineDescriptor new];
            desc.vertexFunction = vGeom;
            desc.fragmentFunction = fragFn;
            desc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            if (twoMrt) {
                desc.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA8Unorm;
            }
            desc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
            desc.stencilAttachmentPixelFormat = MTLPixelFormatStencil8;
            outOpaque = gRuntime->NewRenderPSO(desc, gArchive, &err);

            desc.colorAttachments[0].blendingEnabled = YES;
            desc.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
            desc.colorAttachments[0].alphaBlendOperation = MTLBlendOperationMax;
            desc.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
            desc.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
            desc.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
            desc.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;
            if (twoMrt) {
                // Preserve underlying opaque polyID/fog when blending translucent fragments (out.polyInfo.a == 0)
                desc.colorAttachments[1].blendingEnabled = YES;
                desc.colorAttachments[1].rgbBlendOperation = MTLBlendOperationAdd;
                desc.colorAttachments[1].alphaBlendOperation = MTLBlendOperationMax;
                desc.colorAttachments[1].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
                desc.colorAttachments[1].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
                desc.colorAttachments[1].sourceAlphaBlendFactor = MTLBlendFactorOne;
                desc.colorAttachments[1].destinationAlphaBlendFactor = MTLBlendFactorOne;
            }
            outBlend = gRuntime->NewRenderPSO(desc, gArchive, &err);
        };

        auto makeOpaqueOnlyPso = [&](id<MTLFunction> fragFn, bool twoMrt) -> id<MTLRenderPipelineState> {
            if (!fragFn) return nil;
            MTLRenderPipelineDescriptor* opqDesc = [MTLRenderPipelineDescriptor new];
            opqDesc.vertexFunction = vGeom;
            opqDesc.fragmentFunction = fragFn;
            opqDesc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            if (twoMrt) {
                opqDesc.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA8Unorm;
            }
            opqDesc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
            opqDesc.stencilAttachmentPixelFormat = MTLPixelFormatStencil8;
            return gRuntime->NewRenderPSO(opqDesc, gArchive, &err);
        };

        auto makeShadowPso = [&](id<MTLFunction> fragFn, bool twoMrt) -> id<MTLRenderPipelineState> {
            if (!fragFn) return nil;
            MTLRenderPipelineDescriptor* shdwDesc = [MTLRenderPipelineDescriptor new];
            shdwDesc.vertexFunction = vGeom;
            shdwDesc.fragmentFunction = fragFn;
            shdwDesc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            shdwDesc.colorAttachments[0].writeMask = MTLColorWriteMaskNone;
            if (twoMrt) {
                shdwDesc.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA8Unorm;
                shdwDesc.colorAttachments[1].writeMask = MTLColorWriteMaskNone;
            }
            shdwDesc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
            shdwDesc.stencilAttachmentPixelFormat = MTLPixelFormatStencil8;
            return gRuntime->NewRenderPSO(shdwDesc, gArchive, &err);
        };

        auto makeClearPso = [&](id<MTLFunction> fragFn, bool twoMrt) -> id<MTLRenderPipelineState> {
            if (!fragFn) return nil;
            MTLRenderPipelineDescriptor* clrDesc = [MTLRenderPipelineDescriptor new];
            clrDesc.vertexFunction = vFull;
            clrDesc.fragmentFunction = fragFn;
            clrDesc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            if (twoMrt) {
                clrDesc.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA8Unorm;
            }
            clrDesc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
            clrDesc.stencilAttachmentPixelFormat = MTLPixelFormatStencil8;
            return gRuntime->NewRenderPSO(clrDesc, gArchive, &err);
        };

        // 2-MRT pipelines (when Edge Marking or Distance Fog needs polyInfoTex_)
        makeGeomPair(fGeom, true, geomOpaquePso_, geomBlendPso_);
        makeGeomPair(fGeomZ, true, geomOpaqueZBufPso_, geomBlendZBufPso_);
        geomOpaqueZBufNoDiscardPso_ = makeOpaqueOnlyPso(fGeomZOpq, true);
        geomShadowStencilPso_ = makeShadowPso(fShdw, true);
        geomShadowStencilZBufPso_ = makeShadowPso(fShdwZ, true);
        clearImagePso_ = makeClearPso(fClr, true);

        // 1-MRT pipelines (when Edge Marking and Fog are inactive: omits color(1) to halve TBDR tile color SRAM)
        makeGeomPair(fGeom1, false, geomOpaque1MrtPso_, geomBlend1MrtPso_);
        makeGeomPair(fGeomZ1, false, geomOpaqueZBuf1MrtPso_, geomBlendZBuf1MrtPso_);
        geomOpaqueZBufNoDiscard1MrtPso_ = makeOpaqueOnlyPso(fGeomZOpq1, false);
        geomShadowStencil1MrtPso_ = makeShadowPso(fShdw1, false);
        geomShadowStencilZBuf1MrtPso_ = makeShadowPso(fShdwZ1, false);
        clearImage1MrtPso_ = makeClearPso(fClr1, false);

        postComputePso_ = gRuntime->NewComputePSO(cPost, gArchive, &err);
        postComputeTexPso_ = cPostTex ? gRuntime->NewComputePSO(cPostTex, gArchive, &err) : nil;
        postFogOnlyPso_ = cFogOnly ? gRuntime->NewComputePSO(cFogOnly, gArchive, &err) : nil;
        postFogOnlyTexPso_ = cFogOnlyTex ? gRuntime->NewComputePSO(cFogOnlyTex, gArchive, &err) : nil;
        postCopyFastPso_ = cFast ? gRuntime->NewComputePSO(cFast, gArchive, &err) : nil;
        xbrz2xPso_ = cXbrz2x ? gRuntime->NewComputePSO(cXbrz2x, gArchive, &err) : nil;
        xbrz4xPso_ = cXbrz4x ? gRuntime->NewComputePSO(cXbrz4x, gArchive, &err) : nil;
        anime4k2xPso_ = cAnime4k2x ? gRuntime->NewComputePSO(cAnime4k2x, gArchive, &err) : nil;
        anime4k4xPso_ = cAnime4k4x ? gRuntime->NewComputePSO(cAnime4k4x, gArchive, &err) : nil;
        shadowDepthDownPso_ = cShadowDepthDown ? gRuntime->NewComputePSO(cShadowDepthDown, gArchive, &err) : nil;
        shadowMapPso_ = cShadowMap ? gRuntime->NewComputePSO(cShadowMap, gArchive, &err) : nil;
        shadowBlurHPso_ = cShadowBlurH ? gRuntime->NewComputePSO(cShadowBlurH, gArchive, &err) : nil;
        shadowBlurVPso_ = cShadowBlurV ? gRuntime->NewComputePSO(cShadowBlurV, gArchive, &err) : nil;
        postEnhancePso_ = cPostEnhance ? gRuntime->NewComputePSO(cPostEnhance, gArchive, &err) : nil;
        if (fPostEnhance) {
            MTLRenderPipelineDescriptor* peDesc = [MTLRenderPipelineDescriptor new];
            peDesc.vertexFunction = vFull;
            peDesc.fragmentFunction = fPostEnhance;
            peDesc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            postEnhanceRenderPso_ = gRuntime->NewRenderPSO(peDesc, gArchive, &err);
        }
        if (fAoMaskOpq && fAoMaskAlp) {
            MTLRenderPipelineDescriptor* amDesc = [MTLRenderPipelineDescriptor new];
            amDesc.vertexFunction = vGeom;
            amDesc.fragmentFunction = fAoMaskOpq;
            amDesc.colorAttachments[0].pixelFormat = MTLPixelFormatR8Unorm;
            amDesc.depthAttachmentPixelFormat = MTLPixelFormatDepth16Unorm;
            aoMaskOpaquePso_ = gRuntime->NewRenderPSO(amDesc, gArchive, &err);

            amDesc.fragmentFunction = fAoMaskAlp;
            aoMaskAlphaPso_ = gRuntime->NewRenderPSO(amDesc, gArchive, &err);

            MTLDepthStencilDescriptor* amDd = [MTLDepthStencilDescriptor new];
            amDd.depthCompareFunction = MTLCompareFunctionLessEqual;
            amDd.depthWriteEnabled = YES;
            dssAoMask_ = [dev newDepthStencilStateWithDescriptor:amDd];
        }
        mfxLumaPso_ = cMfxLuma ? gRuntime->NewComputePSO(cMfxLuma, gArchive, &err) : nil;
        mfxCoarsePso_ = cMfxCoarse ? gRuntime->NewComputePSO(cMfxCoarse, gArchive, &err) : nil;
        mfxFinePso_ = cMfxFine ? gRuntime->NewComputePSO(cMfxFine, gArchive, &err) : nil;
        mfxUpsampleMvPso_ = cMfxUpMv ? gRuntime->NewComputePSO(cMfxUpMv, gArchive, &err) : nil;
        if (fMfxMerge) {
            MTLRenderPipelineDescriptor* mmDesc = [MTLRenderPipelineDescriptor new];
            mmDesc.vertexFunction = vFull;
            mmDesc.fragmentFunction = fMfxMerge;
            mmDesc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            mfxAlphaMergePso_ = gRuntime->NewRenderPSO(mmDesc, gArchive, &err);
        }

        auto makeDss = [&](MTLCompareFunction depthCmp, bool depthWrite,
                           MTLCompareFunction stencilCmp, uint32_t readMask, uint32_t writeMask,
                           MTLStencilOperation sfail, MTLStencilOperation dpfail, MTLStencilOperation dppass) {
            MTLStencilDescriptor* st = [MTLStencilDescriptor new];
            st.stencilCompareFunction = stencilCmp;
            st.readMask = readMask;
            st.writeMask = writeMask;
            st.stencilFailureOperation = sfail;
            st.depthFailureOperation = dpfail;
            st.depthStencilPassOperation = dppass;
            MTLDepthStencilDescriptor* dd = [MTLDepthStencilDescriptor new];
            dd.depthCompareFunction = depthCmp;
            dd.depthWriteEnabled = depthWrite ? YES : NO;
            dd.frontFaceStencil = st;
            dd.backFaceStencil = st;
            return [dev newDepthStencilStateWithDescriptor:dd];
        };

        // DS Stencil layout (matches DeSmuME OGLRender):
        //   bits 0..5 (0x3F): PolygonID
        //   bit  6    (0x40): Translucent fragment flag
        //   bit  7    (0x80): Shadow volume mask bit
        for (int i = 0; i < 4; ++i) {
            const MTLCompareFunction cmp = (i & 2) ? MTLCompareFunctionLessEqual : MTLCompareFunctionLess;
            const bool dw = (i & 1) != 0;
            // Opaque non-shadow: write polyID, clear translucent & shadow mask bits
            dssOpaque_[i] = makeDss(cmp, dw, MTLCompareFunctionAlways, 0x3Fu, 0xFFu,
                                    MTLStencilOperationKeep, MTLStencilOperationKeep, MTLStencilOperationReplace);
            // Translucent non-shadow: reject same-polyID translucent overlap, write 0x40|polyID & clear bit 0x80
            dssTranslucent_[i] = makeDss(cmp, dw, MTLCompareFunctionNotEqual, 0x7Fu, 0xFFu,
                                         MTLStencilOperationKeep, MTLStencilOperationKeep, MTLStencilOperationReplace);
            // Shadow Pass 5: draw shadow color only where bit 0x80 is set, clear bit 0x80 on draw/sfail
            dssShadowPass5_[i] = makeDss(cmp, dw, MTLCompareFunctionEqual, 0x80u, 0x80u,
                                         MTLStencilOperationZero, MTLStencilOperationKeep, MTLStencilOperationZero);
        }
        for (int de = 0; de < 2; ++de) {
            const MTLCompareFunction cmp = de ? MTLCompareFunctionLessEqual : MTLCompareFunctionLess;
            // Shadow Pass 1 (polyID == 0): set bit 0x80 on depth-fail only
            dssShadowMask_[de] = makeDss(cmp, false, MTLCompareFunctionAlways, 0x80u, 0x80u,
                                         MTLStencilOperationKeep, MTLStencilOperationReplace, MTLStencilOperationKeep);
            // Shadow Pass 2 (polyID != 0): clear bit 0x80 when dstPolyID == shadowPolyID
            dssShadowPass2_[de] = makeDss(cmp, false, MTLCompareFunctionNotEqual, 0x3Fu, 0x80u,
                                          MTLStencilOperationZero, MTLStencilOperationKeep, MTLStencilOperationKeep);
            // Shadow Pass 3 (translucent): clear bit 0x80 when dst translucent polyID == shadowPolyID
            dssShadowPass3_[de] = makeDss(cmp, false, MTLCompareFunctionNotEqual, 0x7Fu, 0x80u,
                                          MTLStencilOperationZero, MTLStencilOperationKeep, MTLStencilOperationKeep);
            // Shadow Pass 4: update bits 0..6 with shadow polyID/translucent flag inside bit 0x80 mask
            dssShadowPass4_[de] = makeDss(cmp, false, MTLCompareFunctionEqual, 0x80u, 0x7Fu,
                                          MTLStencilOperationKeep, MTLStencilOperationKeep, MTLStencilOperationReplace);
        }
        dssAlwaysWrite_ = makeDss(MTLCompareFunctionAlways, true, MTLCompareFunctionAlways, 0xFFu, 0xFFu,
                                  MTLStencilOperationKeep, MTLStencilOperationKeep, MTLStencilOperationReplace);

        // 1x1 opaque white fallback texture
        MTLTextureDescriptor* wt =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                               width:1
                                                              height:1
                                                           mipmapped:NO];
        wt.storageMode = MTLStorageModeShared;
        wt.usage = MTLTextureUsageShaderRead;
        whiteTex_ = [dev newTextureWithDescriptor:wt];
        if (whiteTex_) {
            const uint32_t white = 0xFFFFFFFFu;
            [whiteTex_ replaceRegion:MTLRegionMake2D(0, 0, 1, 1)
                         mipmapLevel:0
                           withBytes:&white
                         bytesPerRow:4];
            gRuntime->TrackResource(whiteTex_);
        }
        // 1x1 R32Float fallback texture (avoids binding Memoryless depthTex_ when shadows are OFF)
        MTLTextureDescriptor* ft =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                                               width:1
                                                              height:1
                                                           mipmapped:NO];
        ft.storageMode = MTLStorageModeShared;
        ft.usage = MTLTextureUsageShaderRead;
        dummyFloatTex_ = [dev newTextureWithDescriptor:ft];
        if (dummyFloatTex_) {
            const float one = 1.0f;
            [dummyFloatTex_ replaceRegion:MTLRegionMake2D(0, 0, 1, 1)
                              mipmapLevel:0
                                withBytes:&one
                              bytesPerRow:4];
            gRuntime->TrackResource(dummyFloatTex_);
        }
        return geomOpaquePso_ != nil && geomBlendPso_ != nil && geomShadowStencilPso_ != nil && postComputePso_ != nil;
    }

    bool EnsureMsaaPipelines(uint32_t sampleCount) {
        const int idx = (sampleCount == 4u) ? 1 : ((sampleCount == 2u) ? 0 : -1);
        if (idx < 0) return false;
        if (msaaPipelinesAttempted_[idx]) {
            return msaaOpaque1MrtPso_[idx] != nil && msaaBlend1MrtPso_[idx] != nil &&
                   msaaShadow1MrtPso_[idx] != nil && msaaClearImage1MrtPso_[idx] != nil;
        }
        msaaPipelinesAttempted_[idx] = true;
        if (!gRuntime || !gRuntime->Device() || !gLibrary) return false;
        if (![gRuntime->Device() supportsTextureSampleCount:sampleCount]) return false;

        NSError* err = nil;
        id<MTLFunction> vGeom = [gLibrary newFunctionWithName:@"nds3d_geometry_vertex"];
        id<MTLFunction> fGeom1 = [gLibrary newFunctionWithName:@"nds3d_geometry_fragment_1mrt"];
        id<MTLFunction> fGeomZ1 = [gLibrary newFunctionWithName:@"nds3d_geometry_fragment_zbuf_1mrt"];
        id<MTLFunction> fGeomZOpq1 = [gLibrary newFunctionWithName:@"nds3d_geometry_fragment_zbuf_opaque_1mrt"];
        id<MTLFunction> fShdw1 = [gLibrary newFunctionWithName:@"nds3d_shadow_stencil_fragment_1mrt"];
        id<MTLFunction> fShdwZ1 = [gLibrary newFunctionWithName:@"nds3d_shadow_stencil_fragment_zbuf_1mrt"];
        id<MTLFunction> vFull = [gLibrary newFunctionWithName:@"nds3d_fullscreen_vertex"];
        id<MTLFunction> fClr1 = [gLibrary newFunctionWithName:@"nds3d_clear_image_fragment_1mrt"];
        if (!vGeom || !fGeom1 || !fShdw1 || !vFull || !fClr1) return false;

        auto makeMsaaPair = [&](id<MTLFunction> fragFn,
                                id<MTLRenderPipelineState> __strong& outOpq,
                                id<MTLRenderPipelineState> __strong& outBld) {
            if (!fragFn) return;
            MTLRenderPipelineDescriptor* d = [MTLRenderPipelineDescriptor new];
            d.rasterSampleCount = sampleCount;
            d.vertexFunction = vGeom;
            d.fragmentFunction = fragFn;
            d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            d.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
            d.stencilAttachmentPixelFormat = MTLPixelFormatStencil8;
            outOpq = gRuntime->NewRenderPSO(d, gArchive, &err);

            d.colorAttachments[0].blendingEnabled = YES;
            d.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
            d.colorAttachments[0].alphaBlendOperation = MTLBlendOperationMax;
            d.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
            d.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
            d.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
            d.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;
            outBld = gRuntime->NewRenderPSO(d, gArchive, &err);
        };

        auto makeMsaaSimple = [&](id<MTLFunction> vFn, id<MTLFunction> fFn, bool noColorWrite) -> id<MTLRenderPipelineState> {
            if (!vFn || !fFn) return nil;
            MTLRenderPipelineDescriptor* d = [MTLRenderPipelineDescriptor new];
            d.rasterSampleCount = sampleCount;
            d.vertexFunction = vFn;
            d.fragmentFunction = fFn;
            d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            if (noColorWrite) {
                d.colorAttachments[0].writeMask = MTLColorWriteMaskNone;
            }
            d.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
            d.stencilAttachmentPixelFormat = MTLPixelFormatStencil8;
            return gRuntime->NewRenderPSO(d, gArchive, &err);
        };

        makeMsaaPair(fGeom1, msaaOpaque1MrtPso_[idx], msaaBlend1MrtPso_[idx]);
        makeMsaaPair(fGeomZ1, msaaOpaqueZBuf1MrtPso_[idx], msaaBlendZBuf1MrtPso_[idx]);
        msaaOpaqueZBufNoDiscard1MrtPso_[idx] = makeMsaaSimple(vGeom, fGeomZOpq1, false);
        msaaShadow1MrtPso_[idx] = makeMsaaSimple(vGeom, fShdw1, true);
        msaaShadowZBuf1MrtPso_[idx] = makeMsaaSimple(vGeom, fShdwZ1, true);
        msaaClearImage1MrtPso_[idx] = makeMsaaSimple(vFull, fClr1, false);

        return msaaOpaque1MrtPso_[idx] != nil && msaaBlend1MrtPso_[idx] != nil &&
               msaaShadow1MrtPso_[idx] != nil && msaaClearImage1MrtPso_[idx] != nil;
    }

    bool EnsureMsaaTargets(size_t w, size_t h, uint32_t sampleCount) {
        if (!gRuntime || !gRuntime->Device() || w == 0 || h == 0 || sampleCount <= 1u) return false;
        if (msaaColorTex_ && msaaDepthTex_ && msaaStencilTex_ &&
            msaaTargetW_ == w && msaaTargetH_ == h && msaaTargetSamples_ == sampleCount) {
            return true;
        }
        ReleaseMsaaTargets();
        id<MTLDevice> dev = gRuntime->Device();
        auto makeMsaaMemless = [&](MTLPixelFormat fmt, NSString* lbl) -> id<MTLTexture> {
            MTLTextureDescriptor* td =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                   width:w
                                                                  height:h
                                                               mipmapped:NO];
            td.textureType = MTLTextureType2DMultisample;
            td.sampleCount = sampleCount;
            td.storageMode = MTLStorageModeMemoryless;
            td.usage = MTLTextureUsageRenderTarget;
            id<MTLTexture> t = [dev newTextureWithDescriptor:td];
            if (t) t.label = lbl;
            return t;
        };
        msaaColorTex_   = makeMsaaMemless(MTLPixelFormatRGBA8Unorm, @"DesmumeMetal.3D.Color.MSAA");
        msaaDepthTex_   = makeMsaaMemless(MTLPixelFormatDepth32Float, @"DesmumeMetal.3D.Depth.MSAA");
        msaaStencilTex_ = makeMsaaMemless(MTLPixelFormatStencil8, @"DesmumeMetal.3D.Stencil.MSAA");
        if (!msaaColorTex_ || !msaaDepthTex_ || !msaaStencilTex_) {
            ReleaseMsaaTargets();
            return false;
        }
        msaaTargetW_ = w;
        msaaTargetH_ = h;
        msaaTargetSamples_ = sampleCount;
        return true;
    }

    void ReleaseMsaaTargets() {
        msaaColorTex_ = nil;
        msaaDepthTex_ = nil;
        msaaStencilTex_ = nil;
        msaaTargetW_ = 0;
        msaaTargetH_ = 0;
        msaaTargetSamples_ = 0;
    }

    void ReleaseMsaaTargetsIfIdle() {
        if (!msaaColorTex_ || !gRuntime) return;
        if ((slotSeq_[0] == 0 || gRuntime->Is3DComplete(slotSeq_[0])) &&
            (slotSeq_[1] == 0 || gRuntime->Is3DComplete(slotSeq_[1]))) {
            ReleaseMsaaTargets();
        }
    }

    void EnsureTargets(size_t w, size_t h) {
        if (!gRuntime || !gRuntime->Device()) return;
        w = std::clamp<size_t>(w, GPU_FRAMEBUFFER_NATIVE_WIDTH, 2560);
        h = std::clamp<size_t>(h, GPU_FRAMEBUFFER_NATIVE_HEIGHT, 1920);
        id<MTLDevice> dev = gRuntime->Device();
        const bool canSuperResDevice =
            wantSuperRes3D_ && (w >= 1024u) && (h >= 768u) &&
            (postEnhanceRenderPso_ != nil) && (mfxAlphaMergePso_ != nil) &&
            (MetalRuntime::DeviceSupportsMetalFXTemporal(dev) ||
             MetalRuntime::DeviceSupportsMetalFXSpatial(dev));
        size_t rw = w;
        size_t rh = h;
        if (canSuperResDevice) {
            // Quality mode (~67%): 4:3 exact, 64x48 aligned (e.g. 2560x1920 -> 1728x1296).
            const size_t qBlocks = std::max<size_t>(4u, size_t(std::lround((double(w) * 0.67) / 64.0)));
            const size_t candW = qBlocks * 64u;
            const size_t candH = qBlocks * 48u;
            if (candW < w && candH < h) {
                rw = candW;
                rh = candH;
            }
        }
        if (colorTex_[0] && colorTex_[1] &&
            targetW_ == w && targetH_ == h &&
            renderW_ == rw && renderH_ == rh) {
            return;
        }

        ReleaseTargets();

        auto makeTex = [&](MTLPixelFormat fmt, MTLTextureUsage usage, NSString* lbl) -> id<MTLTexture> {
            MTLTextureDescriptor* td =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                   width:rw
                                                                  height:rh
                                                               mipmapped:NO];
            td.storageMode = MTLStorageModePrivate;
            td.usage = usage;
            id<MTLTexture> t = [dev newTextureWithDescriptor:td];
            if (t) {
                t.label = lbl;
                gRuntime->TrackResource(t);
            }
            return t;
        };

        auto makeMemorylessTex = [&](MTLPixelFormat fmt, NSString* lbl) -> id<MTLTexture> {
            MTLTextureDescriptor* td =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                   width:rw
                                                                  height:rh
                                                               mipmapped:NO];
            td.storageMode = MTLStorageModeMemoryless;
            td.usage = MTLTextureUsageRenderTarget;
            id<MTLTexture> t = [dev newTextureWithDescriptor:td];
            if (t) {
                t.label = lbl;
            }
            return t;
        };

        const MTLTextureUsage rtRead = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        // Double-buffered private compressed color targets for zero-stall GPU-Direct 2D+3D composition.
        // outColor8888Buf_[2], postColorTex_[2], and outColor5551Buf_ are allocated lazily on demand.
        colorTex_[0] = makeTex(MTLPixelFormatRGBA8Unorm, rtRead, @"DesmumeMetal.3D.Color.0");
        colorTex_[1] = makeTex(MTLPixelFormatRGBA8Unorm, rtRead, @"DesmumeMetal.3D.Color.1");
        if (postCopyFastPso_) {
            polyInfoTex_ = makeMemorylessTex(MTLPixelFormatRGBA8Unorm, @"DesmumeMetal.3D.PolyInfo.Tile");
            depthTex_[0] = makeMemorylessTex(MTLPixelFormatDepth32Float, @"DesmumeMetal.3D.Depth.Tile");
            depthTex_[1] = nil;
            polyInfoMemoryless_ = (polyInfoTex_ != nil);
            depthMemoryless_ = (depthTex_[0] != nil);
        } else {
            polyInfoTex_ = makeTex(MTLPixelFormatRGBA8Unorm, rtRead, @"DesmumeMetal.3D.PolyInfo");
            depthTex_[0] = makeTex(MTLPixelFormatDepth32Float, rtRead, @"DesmumeMetal.3D.Depth.0");
            depthTex_[1] = nil;
            polyInfoMemoryless_ = false;
            depthMemoryless_ = false;
        }
        stencilTex_ = makeMemorylessTex(MTLPixelFormatStencil8, @"DesmumeMetal.3D.Stencil");

        for (int i = 0; i < 2; ++i) {
            postColorTex_[i] = nil;
            postColorWritable_[i] = false;
            outColor8888Buf_[i] = nil;
            slotToken_[i] = 0;
            slotSeq_[i] = 0;
            slotReadyEventVal_[i] = 0;
            slotHasCpuCopy_[i] = false;
            slotUsedPostTex_[i] = false;
            slotFusedEnhance_[i] = false;
            slotSuperResActive_[i] = false;
            slotFusedShadowMode_[i] = 0u;
            slotFusedAaPreset_[i] = 0u;
            slotFusedUseWBuffer_[i] = 0u;
            slotFusedClearDepth_[i] = 1.0f;
            slotFusedShW_[i] = 1u;
            slotFusedShH_[i] = 1u;
        }
        outColor5551Buf_ = nil;
        postScratchTex_ = nil;
        shadowTexA_[0] = nil;
        shadowTexA_[1] = nil;
        shadowTexB_ = nil;
        aoMaskTex_ = nil;
        aoMaskDepthTex_ = nil;
        pendingFinish_ = false;
        displayDeferred_ = false;
        hasValidDisp_ = false;
        dispShown_ = false;
        drawSlot_ = 0;
        dispSlot_ = 0;
        didWrite5551ThisFrame_ = false;
        cpuReadbackCooldown_ = 0;
        cpuCopyIdleFrames_ = 0;
        out5551IdleFrames_ = 0;
        postAuxIdleFrames_ = 0;
        shadowIdleFrames_ = 0;
        postScratchIdleFrames_ = 0;
        fusedIdleFrames_ = 0;
        postTexFusedIdleFrames_ = 0;
        gRbMetalDirect2D3D.rendererReady = 0;
        targetW_ = w;
        targetH_ = h;
        renderW_ = rw;
        renderH_ = rh;
    }

    void EnsureOut8888Buffer(uint32_t slot) {
        slot &= 1u;
        if (outColor8888Buf_[slot] || !gRuntime || !gRuntime->Device() || targetW_ == 0 || targetH_ == 0) return;
        outColor8888Buf_[slot] = [gRuntime->Device() newBufferWithLength:(targetW_ * targetH_ * 4u)
                                                                 options:MTLResourceStorageModeShared];
        if (outColor8888Buf_[slot]) {
            outColor8888Buf_[slot].label = (slot == 0) ? @"DesmumeMetal.3D.Out8888.0" : @"DesmumeMetal.3D.Out8888.1";
            std::memset(outColor8888Buf_[slot].contents, 0, outColor8888Buf_[slot].length);
            gRuntime->TrackResource(outColor8888Buf_[slot]);
        }
    }

    void EnsurePostColorTex(uint32_t slot, bool needShaderWrite) {
        slot &= 1u;
        if (!gRuntime || !gRuntime->Device() || targetW_ == 0 || targetH_ == 0) return;
        if (postColorTex_[slot] && postColorWritable_[slot] == needShaderWrite) return;
        if (postColorTex_[slot]) {
            if (slotSeq_[slot] > 0 && !gRuntime->Is3DComplete(slotSeq_[slot])) {
                gRuntime->Wait3D(slotSeq_[slot], 250u);
            }
            gRuntime->UntrackAndDeferRelease(postColorTex_[slot]);
            postColorTex_[slot] = nil;
            postColorWritable_[slot] = false;
        }
        MTLTextureDescriptor* td =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                               width:targetW_
                                                              height:targetH_
                                                           mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = needShaderWrite
                       ? (MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite)
                       : (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
        postColorTex_[slot] = [gRuntime->Device() newTextureWithDescriptor:td];
        if (postColorTex_[slot]) {
            postColorTex_[slot].label = (slot == 0) ? @"DesmumeMetal.3D.PostColor.0" : @"DesmumeMetal.3D.PostColor.1";
            postColorWritable_[slot] = needShaderWrite;
            gRuntime->TrackResource(postColorTex_[slot]);
        }
    }

    void EnsurePostScratchTex() {
        const size_t rw = (renderW_ > 0u) ? renderW_ : targetW_;
        const size_t rh = (renderH_ > 0u) ? renderH_ : targetH_;
        if (postScratchTex_ || !gRuntime || !gRuntime->Device() || rw == 0 || rh == 0) return;
        MTLTextureDescriptor* td =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                               width:rw
                                                              height:rh
                                                           mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        postScratchTex_ = [gRuntime->Device() newTextureWithDescriptor:td];
        if (postScratchTex_) {
            postScratchTex_.label = @"DesmumeMetal.3D.PostScratch";
            gRuntime->TrackResource(postScratchTex_);
        }
    }

    void ReleasePostScratchTex() {
        if (postScratchTex_ && gRuntime) {
            gRuntime->UntrackAndDeferRelease(postScratchTex_);
        }
        postScratchTex_ = nil;
    }

    void ReleasePostScratchTexIfIdle() {
        if (!postScratchTex_ || !gRuntime) return;
        if ((slotSeq_[0] == 0 || gRuntime->Is3DComplete(slotSeq_[0])) &&
            (slotSeq_[1] == 0 || gRuntime->Is3DComplete(slotSeq_[1]))) {
            ReleasePostScratchTex();
        }
    }

    bool EnsureShadowTargets(bool needDualSlot) {
        const size_t rw = (renderW_ > 0u) ? renderW_ : targetW_;
        const size_t rh = (renderH_ > 0u) ? renderH_ : targetH_;
        if (!gRuntime || !gRuntime->Device() || rw == 0 || rh == 0) return false;
        // Quarter-res (640x480 at 10x, 432x324 in Quality mode) when rw >= 1024, half-res otherwise:
        // stays completely inside Apple Silicon L2 cache.
        const size_t div = (rw >= 1024u) ? 4u : 2u;
        const size_t shW = std::max<size_t>(1u, (rw + div - 1u) / div);
        const size_t shH = std::max<size_t>(1u, (rh + div - 1u) / div);
        auto makeSh = [&](MTLPixelFormat fmt, NSString* lbl) -> id<MTLTexture> {
            MTLTextureDescriptor* td =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                   width:shW
                                                                  height:shH
                                                               mipmapped:NO];
            td.storageMode = MTLStorageModePrivate;
            td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            id<MTLTexture> t = [gRuntime->Device() newTextureWithDescriptor:td];
            if (t) {
                t.label = lbl;
                gRuntime->TrackResource(t);
            }
            return t;
        };
        auto makeAoMask = [&]() -> bool {
            if (!aoMaskTex_) {
                MTLTextureDescriptor* td =
                    [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                                       width:shW
                                                                      height:shH
                                                                   mipmapped:NO];
                td.storageMode = MTLStorageModePrivate;
                td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
                aoMaskTex_ = [gRuntime->Device() newTextureWithDescriptor:td];
                if (aoMaskTex_) {
                    aoMaskTex_.label = @"DesmumeMetal.3D.AoMask";
                    gRuntime->TrackResource(aoMaskTex_);
                }
            }
            if (!aoMaskDepthTex_) {
                MTLTextureDescriptor* td =
                    [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth16Unorm
                                                                       width:shW
                                                                      height:shH
                                                                   mipmapped:NO];
                td.storageMode = MTLStorageModeMemoryless;
                td.usage = MTLTextureUsageRenderTarget;
                aoMaskDepthTex_ = [gRuntime->Device() newTextureWithDescriptor:td];
                if (aoMaskDepthTex_) {
                    aoMaskDepthTex_.label = @"DesmumeMetal.3D.AoMaskDepth.Tile";
                }
            }
            return (aoMaskTex_ != nil) && (aoMaskDepthTex_ != nil);
        };
        if (shadowTexA_[0] && shadowTexB_ &&
            shadowTexA_[0].width == shW && shadowTexA_[0].height == shH) {
            if (needDualSlot && !shadowTexA_[1]) {
                shadowTexA_[1] = makeSh(MTLPixelFormatRG16Float, @"DesmumeMetal.3D.Shadow.A1");
                if (!shadowTexA_[1]) return false;
            }
            makeAoMask();
            return true;
        }
        ReleaseShadowTargets();
        // Packed RG16Float (r=shadowVis/nearFade, g=linearDepth) stays resident in Apple Silicon L2 (~1.2 MiB each).
        shadowTexA_[0] = makeSh(MTLPixelFormatRG16Float, @"DesmumeMetal.3D.Shadow.A0");
        shadowTexB_    = makeSh(MTLPixelFormatRG16Float, @"DesmumeMetal.3D.Shadow.B");
        if (needDualSlot) {
            shadowTexA_[1] = makeSh(MTLPixelFormatRG16Float, @"DesmumeMetal.3D.Shadow.A1");
        }
        if (!shadowTexA_[0] || !shadowTexB_ || (needDualSlot && !shadowTexA_[1])) {
            ReleaseShadowTargets();
            return false;
        }
        makeAoMask();
        return true;
    }

    bool EnsureDualDepthTarget() {
        const size_t rw = (renderW_ > 0u) ? renderW_ : targetW_;
        const size_t rh = (renderH_ > 0u) ? renderH_ : targetH_;
        if (depthMemoryless_ || !depthTex_[0] || !gRuntime || !gRuntime->Device() ||
            rw == 0 || rh == 0) {
            return false;
        }
        if (depthTex_[1] && depthTex_[1].width == rw && depthTex_[1].height == rh) {
            return true;
        }
        MTLTextureDescriptor* td =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                               width:rw
                                                              height:rh
                                                           mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        id<MTLTexture> t = [gRuntime->Device() newTextureWithDescriptor:td];
        if (!t) return false;
        t.label = @"DesmumeMetal.3D.Depth.1";
        gRuntime->TrackResource(t);
        if (depthTex_[1]) gRuntime->UntrackAndDeferRelease(depthTex_[1]);
        depthTex_[1] = t;
        return true;
    }

    void ReleaseDualEnhanceTargetsIfIdle() {
        if ((!depthTex_[1] && !shadowTexA_[1]) || !gRuntime) return;
        if (slotFusedEnhance_[0] || slotFusedEnhance_[1]) return;
        if ((slotSeq_[0] != 0 && !gRuntime->Is3DComplete(slotSeq_[0])) ||
            (slotSeq_[1] != 0 && !gRuntime->Is3DComplete(slotSeq_[1]))) {
            return;
        }
        if (depthTex_[1]) {
            gRuntime->UntrackAndDeferRelease(depthTex_[1]);
            depthTex_[1] = nil;
        }
        if (shadowTexA_[1]) {
            gRuntime->UntrackAndDeferRelease(shadowTexA_[1]);
            shadowTexA_[1] = nil;
        }
    }

    void ReleasePostColorTexturesIfIdle() {
        if (!gRuntime || slotUsedPostTex_[0] || slotUsedPostTex_[1]) return;
        if ((slotSeq_[0] != 0 && !gRuntime->Is3DComplete(slotSeq_[0])) ||
            (slotSeq_[1] != 0 && !gRuntime->Is3DComplete(slotSeq_[1]))) {
            return;
        }
        for (int i = 0; i < 2; ++i) {
            if (postColorTex_[i]) {
                gRuntime->UntrackAndDeferRelease(postColorTex_[i]);
                postColorTex_[i] = nil;
                postColorWritable_[i] = false;
            }
        }
    }

    void ReleaseShadowTargets() {
        if (shadowTexA_[0] && gRuntime) gRuntime->UntrackAndDeferRelease(shadowTexA_[0]);
        if (shadowTexA_[1] && gRuntime) gRuntime->UntrackAndDeferRelease(shadowTexA_[1]);
        if (shadowTexB_ && gRuntime) gRuntime->UntrackAndDeferRelease(shadowTexB_);
        if (aoMaskTex_ && gRuntime) gRuntime->UntrackAndDeferRelease(aoMaskTex_);
        shadowTexA_[0] = nil;
        shadowTexA_[1] = nil;
        shadowTexB_ = nil;
        aoMaskTex_ = nil;
        aoMaskDepthTex_ = nil;
    }

    void ReleaseShadowTargetsIfIdle() {
        if ((!shadowTexA_[0] && !shadowTexA_[1] && !shadowTexB_ && !aoMaskTex_) || !gRuntime) return;
        if ((slotSeq_[0] == 0 || gRuntime->Is3DComplete(slotSeq_[0])) &&
            (slotSeq_[1] == 0 || gRuntime->Is3DComplete(slotSeq_[1]))) {
            ReleaseShadowTargets();
        }
    }

    void ReleaseSuperResResources() {
        if (gRuntime) {
            if (mfxInTex_) gRuntime->UntrackAndDeferRelease(mfxInTex_);
            if (mfxUpOutTex_) gRuntime->UntrackAndDeferRelease(mfxUpOutTex_);
            if (mfxMotionTex_) gRuntime->UntrackAndDeferRelease(mfxMotionTex_);
            for (int i = 0; i < 2; ++i) {
                if (mfxLuma4Tex_[i]) gRuntime->UntrackAndDeferRelease(mfxLuma4Tex_[i]);
                if (mfxLuma16Tex_[i]) gRuntime->UntrackAndDeferRelease(mfxLuma16Tex_[i]);
                if (mfxCutFlagBuf_[i]) gRuntime->UntrackAndDeferRelease(mfxCutFlagBuf_[i]);
            }
            if (mfxCoarseMvBuf_) gRuntime->UntrackAndDeferRelease(mfxCoarseMvBuf_);
            if (mfxFineMvBuf_) gRuntime->UntrackAndDeferRelease(mfxFineMvBuf_);
            if (mfxCutCounterBuf_) gRuntime->UntrackAndDeferRelease(mfxCutCounterBuf_);
        }
        mfxInTex_ = nil;
        mfxUpOutTex_ = nil;
        mfxMotionTex_ = nil;
        for (int i = 0; i < 2; ++i) {
            mfxLuma4Tex_[i] = nil;
            mfxLuma16Tex_[i] = nil;
            mfxCutFlagBuf_[i] = nil;
        }
        mfxCoarseMvBuf_ = nil;
        mfxFineMvBuf_ = nil;
        mfxCutCounterBuf_ = nil;
        mfxSpatialScaler_ = nil;
        mfxSpatialFence_ = nil;
        mfxTemporalScaler_ = nil;
        mfxTemporalFence_ = nil;
        mfxSpatialIsM4_ = false;
        mfxTemporalIsM4_ = false;
        mfxInW_ = mfxInH_ = mfxOutW_ = mfxOutH_ = 0u;
        mfxPrevTemporalValid_ = false;
        mfxTemporalForceReset_ = true;
        mfxJitterIdx_ = 0u;
        mfxLumaPhase_ = 0u;
        mfxPrevVtxCount_ = 0u;
    }

    void EnsureSuperResResources(bool needTemporal) {
        if (!gRuntime || !gRuntime->Device() || renderW_ < 64u || renderH_ < 64u ||
            targetW_ <= renderW_ || targetH_ <= renderH_) {
            return;
        }
        id<MTLDevice> dev = gRuntime->Device();
        const bool wantM4 = gRuntime->IsMetal4Active();
        const bool dimsMatch =
            (mfxInW_ == renderW_ && mfxInH_ == renderH_ &&
             mfxOutW_ == targetW_ && mfxOutH_ == targetH_ &&
             mfxInTex_ != nil && mfxUpOutTex_ != nil);
        if (dimsMatch &&
            (!needTemporal || (mfxTemporalScaler_ != nil && mfxMotionTex_ != nil && mfxLuma4Tex_[0] != nil)) &&
            (mfxSpatialScaler_ != nil || mfxTemporalScaler_ != nil)) {
            return;
        }
        if (!dimsMatch) {
            ReleaseSuperResResources();
        }

        MetalRuntime::EnsureMetalFXLoaded();
        MTLTextureUsage inColorUsage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        MTLTextureUsage upOutUsage = MTLTextureUsageShaderRead;
        MTLTextureUsage motionUsage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;

#if DM_HAS_METALFX_SDK
        // 1. Spatial Scaler (always kept ready for 2D-in-3D / ClearImage / fallback)
        if (!mfxSpatialScaler_) {
            Class spCls = NSClassFromString(@"MTLFXSpatialScalerDescriptor");
            if (spCls && [spCls supportsDevice:dev]) {
                MTLFXSpatialScalerDescriptor* sd = [MTLFXSpatialScalerDescriptor new];
                sd.inputWidth = renderW_;
                sd.inputHeight = renderH_;
                sd.outputWidth = targetW_;
                sd.outputHeight = targetH_;
                sd.colorTextureFormat = MTLPixelFormatRGBA8Unorm;
                sd.outputTextureFormat = MTLPixelFormatRGBA8Unorm;
                sd.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
#if DM_HAS_METAL4_SDK
                if (wantM4) {
                    if (@available(iOS 26.0, *)) {
                        id<MTL4Compiler> comp4 = gRuntime->Compiler4();
                        if (comp4 &&
                            [spCls respondsToSelector:@selector(supportsMetal4FX:)] &&
                            [spCls supportsMetal4FX:dev] &&
                            [sd respondsToSelector:@selector(newSpatialScalerWithDevice:compiler:)]) {
                            id<MTL4FXSpatialScaler> s4 = [sd newSpatialScalerWithDevice:dev compiler:comp4];
                            if (s4) {
                                mfxSpatialFence_ = [dev newFence];
                                if (mfxSpatialFence_) s4.fence = mfxSpatialFence_;
                                inColorUsage |= s4.colorTextureUsage;
                                upOutUsage |= s4.outputTextureUsage;
                                mfxSpatialScaler_ = s4;
                                mfxSpatialIsM4_ = true;
                            }
                        }
                    }
                }
#endif
                if (!mfxSpatialScaler_) {
                    id<MTLFXSpatialScaler> s3 = [sd newSpatialScalerWithDevice:dev];
                    if (s3) {
                        inColorUsage |= s3.colorTextureUsage;
                        upOutUsage |= s3.outputTextureUsage;
                        mfxSpatialScaler_ = s3;
                        mfxSpatialIsM4_ = false;
                    }
                }
            }
        }

        // 2. Temporal Scaler (Apple Metal 4 DLSS counterpart for pure 3D scenes)
        if (needTemporal && !mfxTemporalScaler_) {
            Class tpCls = NSClassFromString(@"MTLFXTemporalScalerDescriptor");
            if (tpCls && [tpCls supportsDevice:dev]) {
                MTLFXTemporalScalerDescriptor* td = [MTLFXTemporalScalerDescriptor new];
                td.inputWidth = renderW_;
                td.inputHeight = renderH_;
                td.outputWidth = targetW_;
                td.outputHeight = targetH_;
                td.colorTextureFormat = MTLPixelFormatRGBA8Unorm;
                td.depthTextureFormat = MTLPixelFormatDepth32Float;
                td.motionTextureFormat = MTLPixelFormatRG16Float;
                td.outputTextureFormat = MTLPixelFormatRGBA8Unorm;
                td.autoExposureEnabled = NO;
#if DM_HAS_METAL4_SDK
                if (wantM4) {
                    if (@available(iOS 26.0, *)) {
                        id<MTL4Compiler> comp4 = gRuntime->Compiler4();
                        if (comp4 &&
                            [tpCls respondsToSelector:@selector(supportsMetal4FX:)] &&
                            [tpCls supportsMetal4FX:dev] &&
                            [td respondsToSelector:@selector(newTemporalScalerWithDevice:compiler:)]) {
                            id<MTL4FXTemporalScaler> t4 = [td newTemporalScalerWithDevice:dev compiler:comp4];
                            if (t4) {
                                mfxTemporalFence_ = [dev newFence];
                                if (mfxTemporalFence_) t4.fence = mfxTemporalFence_;
                                inColorUsage |= t4.colorTextureUsage;
                                upOutUsage |= t4.outputTextureUsage;
                                motionUsage |= t4.motionTextureUsage;
                                mfxTemporalScaler_ = t4;
                                mfxTemporalIsM4_ = true;
                            }
                        }
                    }
                }
#endif
                if (!mfxTemporalScaler_) {
                    id<MTLFXTemporalScaler> t3 = [td newTemporalScalerWithDevice:dev];
                    if (t3) {
                        inColorUsage |= t3.colorTextureUsage;
                        upOutUsage |= t3.outputTextureUsage;
                        motionUsage |= t3.motionTextureUsage;
                        mfxTemporalScaler_ = t3;
                        mfxTemporalIsM4_ = false;
                    }
                }
            }
        }
#endif
        if (upOutUsage == MTLTextureUsageShaderRead) {
            upOutUsage |= MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite;
        }

        auto mkPrivTex = [&](MTLPixelFormat fmt, size_t tw, size_t th, MTLTextureUsage u, NSString* lbl) -> id<MTLTexture> {
            MTLTextureDescriptor* d =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:tw height:th mipmapped:NO];
            d.storageMode = MTLStorageModePrivate;
            d.usage = u;
            id<MTLTexture> t = [dev newTextureWithDescriptor:d];
            if (t) {
                t.label = lbl;
                gRuntime->TrackResource(t);
            }
            return t;
        };

        if (!mfxInTex_ || (mfxInTex_.usage & inColorUsage) != inColorUsage) {
            if (mfxInTex_) gRuntime->UntrackAndDeferRelease(mfxInTex_);
            mfxInTex_ = mkPrivTex(MTLPixelFormatRGBA8Unorm, renderW_, renderH_, inColorUsage, @"DesmumeMetal.3D.MfxIn");
        }
        if (!mfxUpOutTex_ || (mfxUpOutTex_.usage & upOutUsage) != upOutUsage) {
            if (mfxUpOutTex_) gRuntime->UntrackAndDeferRelease(mfxUpOutTex_);
            mfxUpOutTex_ = mkPrivTex(MTLPixelFormatRGBA8Unorm, targetW_, targetH_, upOutUsage, @"DesmumeMetal.3D.MfxOut");
        }
        if (mfxTemporalScaler_ && !mfxMotionTex_) {
            const size_t qW = std::max<size_t>(16u, renderW_ / 4u);
            const size_t qH = std::max<size_t>(16u, renderH_ / 4u);
            const size_t cW = std::max<size_t>(8u, qW / 4u);
            const size_t cH = std::max<size_t>(8u, qH / 4u);
            const size_t cBx = std::max<size_t>(1u, (cW + 7u) / 8u);
            const size_t cBy = std::max<size_t>(1u, (cH + 7u) / 8u);
            const size_t fBx = std::max<size_t>(1u, (qW + 7u) / 8u);
            const size_t fBy = std::max<size_t>(1u, (qH + 7u) / 8u);
            const MTLTextureUsage rwU = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;

            mfxMotionTex_ = mkPrivTex(MTLPixelFormatRG16Float, renderW_, renderH_, motionUsage, @"DesmumeMetal.3D.MfxMotion");
            mfxLuma4Tex_[0] = mkPrivTex(MTLPixelFormatR16Float, qW, qH, rwU, @"DesmumeMetal.3D.MfxLuma4.0");
            mfxLuma4Tex_[1] = mkPrivTex(MTLPixelFormatR16Float, qW, qH, rwU, @"DesmumeMetal.3D.MfxLuma4.1");
            mfxLuma16Tex_[0] = mkPrivTex(MTLPixelFormatR16Float, cW, cH, rwU, @"DesmumeMetal.3D.MfxLuma16.0");
            mfxLuma16Tex_[1] = mkPrivTex(MTLPixelFormatR16Float, cW, cH, rwU, @"DesmumeMetal.3D.MfxLuma16.1");

            mfxCoarseMvBuf_ = [dev newBufferWithLength:std::max<size_t>(256u, cBx * cBy * 8u)
                                               options:MTLResourceStorageModePrivate];
            mfxFineMvBuf_ = [dev newBufferWithLength:std::max<size_t>(256u, fBx * fBy * 8u)
                                             options:MTLResourceStorageModePrivate];
            mfxCutCounterBuf_ = [dev newBufferWithLength:16u options:MTLResourceStorageModePrivate];
            for (int i = 0; i < 2; ++i) {
                mfxCutFlagBuf_[i] = [dev newBufferWithLength:16u options:MTLResourceStorageModeShared];
                if (mfxCutFlagBuf_[i]) {
                    std::memset(mfxCutFlagBuf_[i].contents, 0, 16u);
                    mfxCutFlagBuf_[i].label = (i == 0) ? @"DesmumeMetal.3D.MfxCut.0" : @"DesmumeMetal.3D.MfxCut.1";
                    gRuntime->TrackResource(mfxCutFlagBuf_[i]);
                }
            }
            if (mfxCoarseMvBuf_) {
                mfxCoarseMvBuf_.label = @"DesmumeMetal.3D.MfxCoarseMv";
                gRuntime->TrackResource(mfxCoarseMvBuf_);
            }
            if (mfxFineMvBuf_) {
                mfxFineMvBuf_.label = @"DesmumeMetal.3D.MfxFineMv";
                gRuntime->TrackResource(mfxFineMvBuf_);
            }
            if (mfxCutCounterBuf_) {
                mfxCutCounterBuf_.label = @"DesmumeMetal.3D.MfxCutCnt";
                gRuntime->TrackResource(mfxCutCounterBuf_);
            }
            mfxTemporalForceReset_ = true;
        }
        mfxInW_ = renderW_;
        mfxInH_ = renderH_;
        mfxOutW_ = targetW_;
        mfxOutH_ = targetH_;
    }

    bool EnsureEnhancedPipelines() {
        if (enhPipelinesAttempted_) {
            return sunDepthOpaquePso_ != nil && sunDepthAlphaPso_ != nil &&
                   enhOpaqueZBuf1MrtPso_ != nil && enhOpaqueZBufPso_ != nil &&
                   enhBlendZBuf1MrtPso_ != nil && enhBlendZBufPso_ != nil;
        }
        enhPipelinesAttempted_ = true;
        if (!gRuntime || !gRuntime->Device() || !gLibrary) return false;
        id<MTLDevice> dev = gRuntime->Device();
        NSError* err = nil;

        id<MTLFunction> vSun = [gLibrary newFunctionWithName:@"nds3d_shadow_depth_vertex"];
        id<MTLFunction> fSunAlpha = [gLibrary newFunctionWithName:@"nds3d_shadow_depth_alphatest_fragment"];
        id<MTLFunction> vEnh = [gLibrary newFunctionWithName:@"nds3d_geometry_vertex_enh"];
        id<MTLFunction> fEnh = [gLibrary newFunctionWithName:@"nds3d_geometry_fragment_enh"];
        id<MTLFunction> fEnhZ = [gLibrary newFunctionWithName:@"nds3d_geometry_fragment_zbuf_enh"];
        id<MTLFunction> fEnhZOpq = [gLibrary newFunctionWithName:@"nds3d_geometry_fragment_zbuf_opaque_enh"];
        id<MTLFunction> fEnh1 = [gLibrary newFunctionWithName:@"nds3d_geometry_fragment_1mrt_enh"];
        id<MTLFunction> fEnhZ1 = [gLibrary newFunctionWithName:@"nds3d_geometry_fragment_zbuf_1mrt_enh"];
        id<MTLFunction> fEnhZOpq1 = [gLibrary newFunctionWithName:@"nds3d_geometry_fragment_zbuf_opaque_1mrt_enh"];
        if (!vSun || !vEnh || !fEnh || !fEnhZ || !fEnh1 || !fEnhZ1) return false;

        MTLRenderPipelineDescriptor* sd = [MTLRenderPipelineDescriptor new];
        sd.vertexFunction = vSun;
        sd.fragmentFunction = nil;
        sd.colorAttachments[0].pixelFormat = MTLPixelFormatInvalid;
        sd.depthAttachmentPixelFormat = MTLPixelFormatDepth16Unorm;
        sunDepthOpaquePso_ = gRuntime->NewRenderPSO(sd, gArchive, &err);

        if (fSunAlpha) {
            sd.fragmentFunction = fSunAlpha;
            sunDepthAlphaPso_ = gRuntime->NewRenderPSO(sd, gArchive, &err);
        }

        MTLDepthStencilDescriptor* sdd = [MTLDepthStencilDescriptor new];
        sdd.depthCompareFunction = MTLCompareFunctionLess;
        sdd.depthWriteEnabled = YES;
        dssSunDepth_ = [dev newDepthStencilStateWithDescriptor:sdd];

        auto makeEnhPair = [&](id<MTLFunction> fragFn,
                               bool twoMrt,
                               id<MTLRenderPipelineState> __strong& outOpq,
                               id<MTLRenderPipelineState> __strong& outBlend) {
            if (!fragFn) return;
            MTLRenderPipelineDescriptor* d = [MTLRenderPipelineDescriptor new];
            d.vertexFunction = vEnh;
            d.fragmentFunction = fragFn;
            d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            if (twoMrt) {
                d.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA8Unorm;
            }
            d.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
            d.stencilAttachmentPixelFormat = MTLPixelFormatStencil8;
            outOpq = gRuntime->NewRenderPSO(d, gArchive, &err);

            d.colorAttachments[0].blendingEnabled = YES;
            d.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
            d.colorAttachments[0].alphaBlendOperation = MTLBlendOperationMax;
            d.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
            d.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
            d.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
            d.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;
            if (twoMrt) {
                // Preserve underlying opaque polyID/fog when blending translucent fragments (out.polyInfo.a == 0)
                d.colorAttachments[1].blendingEnabled = YES;
                d.colorAttachments[1].rgbBlendOperation = MTLBlendOperationAdd;
                d.colorAttachments[1].alphaBlendOperation = MTLBlendOperationMax;
                d.colorAttachments[1].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
                d.colorAttachments[1].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
                d.colorAttachments[1].sourceAlphaBlendFactor = MTLBlendFactorOne;
                d.colorAttachments[1].destinationAlphaBlendFactor = MTLBlendFactorOne;
            }
            outBlend = gRuntime->NewRenderPSO(d, gArchive, &err);
        };
        auto makeEnhPso = [&](id<MTLFunction> fragFn, bool twoMrt) -> id<MTLRenderPipelineState> {
            if (!fragFn) return nil;
            MTLRenderPipelineDescriptor* d = [MTLRenderPipelineDescriptor new];
            d.vertexFunction = vEnh;
            d.fragmentFunction = fragFn;
            d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            if (twoMrt) {
                d.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA8Unorm;
            }
            d.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
            d.stencilAttachmentPixelFormat = MTLPixelFormatStencil8;
            return gRuntime->NewRenderPSO(d, gArchive, &err);
        };
        makeEnhPair(fEnh, true, enhOpaquePso_, enhBlendPso_);
        makeEnhPair(fEnhZ, true, enhOpaqueZBufPso_, enhBlendZBufPso_);
        enhOpaqueZBufNoDiscardPso_ = makeEnhPso(fEnhZOpq, true);
        makeEnhPair(fEnh1, false, enhOpaque1MrtPso_, enhBlend1MrtPso_);
        makeEnhPair(fEnhZ1, false, enhOpaqueZBuf1MrtPso_, enhBlendZBuf1MrtPso_);
        enhOpaqueZBufNoDiscard1MrtPso_ = makeEnhPso(fEnhZOpq1, false);

        id<MTLFunction> vCatcher = [gLibrary newFunctionWithName:@"nds3d_shadow_catcher_vertex"];
        id<MTLFunction> fCatcherZ = [gLibrary newFunctionWithName:@"nds3d_shadow_catcher_fragment_zbuf"];
        id<MTLFunction> fCatcherW = [gLibrary newFunctionWithName:@"nds3d_shadow_catcher_fragment_wbuf"];
        auto makeCatcherPso = [&](id<MTLFunction> fragFn, bool twoMrt) -> id<MTLRenderPipelineState> {
            if (!vCatcher || !fragFn) return nil;
            MTLRenderPipelineDescriptor* d = [MTLRenderPipelineDescriptor new];
            d.vertexFunction = vCatcher;
            d.fragmentFunction = fragFn;
            d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            d.colorAttachments[0].blendingEnabled = YES;
            d.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
            d.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
            d.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
            d.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
            d.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
            d.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
            if (twoMrt) {
                d.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA8Unorm;
                d.colorAttachments[1].writeMask = MTLColorWriteMaskNone;
            }
            d.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
            d.stencilAttachmentPixelFormat = MTLPixelFormatStencil8;
            return gRuntime->NewRenderPSO(d, gArchive, &err);
        };
        shadowCatcherPso_ = makeCatcherPso(fCatcherW, true);
        shadowCatcherZBufPso_ = makeCatcherPso(fCatcherZ, true);
        shadowCatcher1MrtPso_ = makeCatcherPso(fCatcherW, false);
        shadowCatcherZBuf1MrtPso_ = makeCatcherPso(fCatcherZ, false);
        MTLStencilDescriptor* scSt = [MTLStencilDescriptor new];
        scSt.stencilCompareFunction = MTLCompareFunctionNotEqual;
        scSt.readMask = 0x80u;
        scSt.writeMask = 0x80u;
        scSt.stencilFailureOperation = MTLStencilOperationKeep;
        scSt.depthFailureOperation = MTLStencilOperationKeep;
        scSt.depthStencilPassOperation = MTLStencilOperationReplace;
        MTLDepthStencilDescriptor* scDd = [MTLDepthStencilDescriptor new];
        scDd.depthCompareFunction = MTLCompareFunctionLess;
        scDd.depthWriteEnabled = NO;
        scDd.frontFaceStencil = scSt;
        scDd.backFaceStencil = scSt;
        dssShadowCatcher_ = [dev newDepthStencilStateWithDescriptor:scDd];

        id<MTLFunction> vFull = [gLibrary newFunctionWithName:@"nds3d_fullscreen_vertex"];
        id<MTLFunction> fClearCatcher = [gLibrary newFunctionWithName:@"nds3d_clear_shadow_catcher_fragment"];
        auto makeClearCatcherPso = [&](bool twoMrt) -> id<MTLRenderPipelineState> {
            if (!vFull || !fClearCatcher) return nil;
            MTLRenderPipelineDescriptor* d = [MTLRenderPipelineDescriptor new];
            d.vertexFunction = vFull;
            d.fragmentFunction = fClearCatcher;
            d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            d.colorAttachments[0].blendingEnabled = NO;
            if (twoMrt) {
                d.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA8Unorm;
                d.colorAttachments[1].writeMask = MTLColorWriteMaskNone;
            }
            d.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
            d.stencilAttachmentPixelFormat = MTLPixelFormatStencil8;
            return gRuntime->NewRenderPSO(d, gArchive, &err);
        };
        clearShadowCatcherPso_ = makeClearCatcherPso(true);
        clearShadowCatcher1MrtPso_ = makeClearCatcherPso(false);
        id<MTLFunction> cIndoorProbe = [gLibrary newFunctionWithName:@"nds3d_probe_indoor_void"];
        indoorProbePso_ = cIndoorProbe ? gRuntime->NewComputePSO(cIndoorProbe, gArchive, &err) : nil;
        MTLStencilDescriptor* cscSt = [MTLStencilDescriptor new];
        cscSt.stencilCompareFunction = MTLCompareFunctionNotEqual;
        cscSt.readMask = 0x80u;
        cscSt.writeMask = 0x80u;
        cscSt.stencilFailureOperation = MTLStencilOperationKeep;
        cscSt.depthFailureOperation = MTLStencilOperationKeep;
        cscSt.depthStencilPassOperation = MTLStencilOperationReplace;
        MTLDepthStencilDescriptor* cscDd = [MTLDepthStencilDescriptor new];
        cscDd.depthCompareFunction = MTLCompareFunctionEqual;
        cscDd.depthWriteEnabled = NO;
        cscDd.frontFaceStencil = cscSt;
        cscDd.backFaceStencil = cscSt;
        dssClearShadowCatcher_ = [dev newDepthStencilStateWithDescriptor:cscDd];

        return sunDepthOpaquePso_ != nil && sunDepthAlphaPso_ != nil &&
               enhOpaqueZBuf1MrtPso_ != nil && enhOpaqueZBufPso_ != nil &&
               enhBlendZBuf1MrtPso_ != nil && enhBlendZBufPso_ != nil;
    }

    bool EnsureDummySunDepthTex() {
        if (dummySunDepthTex_) return true;
        if (!gRuntime || !gRuntime->Device()) return false;
        MTLTextureDescriptor* td =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth16Unorm
                                                               width:1
                                                              height:1
                                                           mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        dummySunDepthTex_ = [gRuntime->Device() newTextureWithDescriptor:td];
        if (dummySunDepthTex_) {
            dummySunDepthTex_.label = @"DesmumeMetal.3D.DummySunDepth";
            gRuntime->TrackResource(dummySunDepthTex_);
        }
        return dummySunDepthTex_ != nil;
    }

    bool EnsureIndoorProbeBuffers() {
        if (indoorProbeBuf_[0] && indoorProbeBuf_[1]) return true;
        if (!gRuntime || !gRuntime->Device()) return false;
        for (int i = 0; i < 2; ++i) {
            if (!indoorProbeBuf_[i]) {
                indoorProbeBuf_[i] = [gRuntime->Device() newBufferWithLength:32u
                                                                     options:MTLResourceStorageModeShared];
                if (indoorProbeBuf_[i]) {
                    indoorProbeBuf_[i].label = (i == 0) ? @"DesmumeMetal.3D.IndoorProbe.0"
                                                        : @"DesmumeMetal.3D.IndoorProbe.1";
                    std::memset(indoorProbeBuf_[i].contents, 0, 32u);
                    gRuntime->TrackResource(indoorProbeBuf_[i]);
                }
            }
        }
        return indoorProbeBuf_[0] != nil && indoorProbeBuf_[1] != nil;
    }

    uint32_t ActiveSunShadowMapSize() const {
        return (activeGameProfile_ == METAL3D_GAME_PROFILE_DQM_JOKER ||
                activeGameProfile_ == METAL3D_GAME_PROFILE_ZELDA_DS ||
                activeGameProfile_ == METAL3D_GAME_PROFILE_POKEMON_DS ||
                activeGameProfile_ == METAL3D_GAME_PROFILE_RAYMAN_DS)
                   ? kSunShadowMapSizeHigh
                   : kSunShadowMapSize;
    }

    bool EnsureSunShadowTarget(uint32_t mapSize) {
        if (sunShadowTex_ && sunShadowTexSize_ == mapSize) return true;
        if (sunShadowTex_) {
            if (gRuntime) gRuntime->UntrackAndDeferRelease(sunShadowTex_);
            sunShadowTex_ = nil;
            sunShadowTexSize_ = 0u;
        }
        if (!gRuntime || !gRuntime->Device()) return false;
        MTLTextureDescriptor* td =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth16Unorm
                                                               width:mapSize
                                                              height:mapSize
                                                           mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        sunShadowTex_ = [gRuntime->Device() newTextureWithDescriptor:td];
        if (sunShadowTex_) {
            sunShadowTex_.label = @"DesmumeMetal.3D.SunShadowMap";
            sunShadowTexSize_ = mapSize;
            gRuntime->TrackResource(sunShadowTex_);
        }
        return sunShadowTex_ != nil;
    }

    void ReleaseSunShadowTexOnly() {
        if (sunShadowTex_ && gRuntime) {
            gRuntime->UntrackAndDeferRelease(sunShadowTex_);
        }
        sunShadowTex_ = nil;
        sunShadowTexSize_ = 0u;
        hasSunShadowThisFrame_ = false;
    }

    void ReleaseSunShadowTargets() {
        ReleaseSunShadowTexOnly();
        for (int i = 0; i < 2; ++i) {
            if (smoothNormalBuf_[i] && gRuntime) {
                gRuntime->UntrackAndDeferRelease(smoothNormalBuf_[i]);
            }
            smoothNormalBuf_[i] = nil;
        }
    }

    void ReleaseSunShadowTargetsIfIdle(bool releaseNormals = true) {
        if ((!sunShadowTex_ && (!releaseNormals || (!smoothNormalBuf_[0] && !smoothNormalBuf_[1]))) || !gRuntime) return;
        if ((slotSeq_[0] == 0 || gRuntime->Is3DComplete(slotSeq_[0])) &&
            (slotSeq_[1] == 0 || gRuntime->Is3DComplete(slotSeq_[1]))) {
            if (releaseNormals) {
                ReleaseSunShadowTargets();
            } else {
                ReleaseSunShadowTexOnly();
            }
        }
    }

    struct CachedClipPos {
        float x;
        float y;
        float z;
        float w;
    };

    void BuildEnhancedLighting(size_t totalVerts,
                               const CachedClipPos* clipPos,
                               Nds3DVertex* dstVerts,
                               size_t& vtxWrite,
                               size_t totalBufVerts) {
        if (!gRuntime || !gRuntime->Device() || totalVerts == 0u || !clipPos) return;
        const size_t nBytes = totalVerts * 4u;
        id<MTLBuffer> __strong& nBuf = smoothNormalBuf_[drawSlot_];
        if (!nBuf || nBuf.length < nBytes) {
            if (nBuf) gRuntime->UntrackAndDeferRelease(nBuf);
            const size_t cap = std::max<size_t>(nBytes, 128u * 1024u);
            nBuf = [gRuntime->Device()
                newBufferWithLength:cap
                            options:MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined];
            if (nBuf) {
                nBuf.label = (drawSlot_ == 0) ? @"DesmumeMetal.3D.SmoothNormals.0" : @"DesmumeMetal.3D.SmoothNormals.1";
                gRuntime->TrackResource(nBuf);
            }
        }
        if (!nBuf) return;

        bool useOrthoEye = false;
        float orthoZScale = 1.0f;
        float orthoZCenter = 0.0f;
        float orthoBlobW = 1.0f;
        auto toEye = [&](const CachedClipPos& p, float out[3]) {
            const float w = std::max(p.w, 1e-4f);
            if (useOrthoEye) {
                const float iw = 1.0f / w;
                out[0] = 1.333333f * p.x * iw;
                out[1] = p.y * iw;
                out[2] = orthoZScale * (p.z * iw - orthoZCenter) + 2.0f;
            } else {
                out[0] = 1.333333f * p.x;
                out[1] = p.y;
                out[2] = 2.0f * w;
            }
        };

        // Pre-Pass 0: Deterministic consensus perspective depth fit (d = alpha + beta / w)
        // and Theme 4 2D-in-3D backdrop tile classification before caster statistics.
        float projAlpha = 1.0f;
        float projBeta = -1.0f;
        hasZProjFitThisFrame_ = false;
        backdropTileBatchesThisFrame_ = 0u;
        struct BatchProjMeta {
            bool isFlatConstW = false;
            bool isAxisAlignedQuad = false;
            float avgW = 0.0f;
            float avgD = 0.0f;
            float minNx = 1.0f;
            float maxNx = -1.0f;
            float minNy = 1.0f;
            float maxNy = -1.0f;
            uint32_t validV = 0u;
            uint32_t geomV = 0u;
        };
        std::vector<BatchProjMeta> batchMeta(batches_.size());
        size_t nonFlatValidVerts = 0u;
        for (size_t bi = 0u; bi < batches_.size(); ++bi) {
            const DrawBatch& b = batches_[bi];
            if ((!b.isShadowCaster && !b.isTranslucent) || b.wireframe || b.isShadow || b.blobShadowCandidate) continue;
            BatchProjMeta& bm = batchMeta[bi];
            float minBw = 1e30f, maxBw = -1e30f;
            float minBd = 1e30f, maxBd = -1e30f;
            float minNx = 1e30f, maxNx = -1e30f;
            float minNy = 1e30f, maxNy = -1e30f;
            double sumBw = 0.0, sumBd = 0.0;
            const uint32_t end = b.firstVertex + b.vertexCount;
            for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                const float w = clipPos[vi].w;
                if (w <= 1e-3f) continue;
                const float d = 0.5f * (clipPos[vi].z / w + 1.0f);
                if (d <= 0.0005f || d >= 0.99999f) continue;
                const float invW = 1.0f / w;
                const float nx = clipPos[vi].x * invW;
                const float ny = clipPos[vi].y * invW;
                minBw = std::min(minBw, w); maxBw = std::max(maxBw, w);
                minBd = std::min(minBd, d); maxBd = std::max(maxBd, d);
                minNx = std::min(minNx, nx); maxNx = std::max(maxNx, nx);
                minNy = std::min(minNy, ny); maxNy = std::max(maxNy, ny);
                sumBw += double(w);
                sumBd += double(d);
                bm.geomV++;
                if (d > 0.001f && d < 0.9999f) {
                    bm.validV++;
                }
            }
            if (bm.geomV > 0u) {
                bm.avgW = float(sumBw / double(bm.geomV));
                bm.avgD = float(sumBd / double(bm.geomV));
                bm.minNx = minNx;
                bm.maxNx = maxNx;
                bm.minNy = minNy;
                bm.maxNy = maxNy;
                bool isScreenFacing = false;
                if (bm.geomV >= 3u &&
                    (maxBw - minBw) <= std::max(maxBw * 1e-4f, 1e-5f) &&
                    ((maxBd - minBd) <= 1.5e-4f) &&
                    (b.vertexCount % 3u) == 0u) {
                    bool allTrisScreen = true;
                    bool hasNonDegTri = false;
                    for (uint32_t vi = b.firstVertex; vi + 2u < end; vi += 3u) {
                        float e0[3], e1[3], e2[3];
                        toEye(clipPos[vi], e0);
                        toEye(clipPos[vi + 1u], e1);
                        toEye(clipPos[vi + 2u], e2);
                        const float d1x = e2[0] - e0[0], d1y = e2[1] - e0[1], d1z = e2[2] - e0[2];
                        const float d2x = e1[0] - e0[0], d2y = e1[1] - e0[1], d2z = e1[2] - e0[2];
                        const float fnx = d1y * d2z - d1z * d2y;
                        const float fny = d1z * d2x - d1x * d2z;
                        const float fnz = d1x * d2y - d1y * d2x;
                        const float len2 = fnx * fnx + fny * fny + fnz * fnz;
                        if (len2 <= 1e-12f) continue;
                        hasNonDegTri = true;
                        if ((fnz * fnz) < (0.990025f * len2)) {
                            allTrisScreen = false;
                            break;
                        }
                    }
                    isScreenFacing = hasNonDegTri && allTrisScreen;
                }
                bm.isFlatConstW = isScreenFacing;
                if (!bm.isFlatConstW && b.isShadowCaster) {
                    nonFlatValidVerts += bm.validV;
                }
                if (activeVisualTheme_ == 4u && bm.isFlatConstW && (b.vertexCount % 3u) == 0u && b.vertexCount >= 6u) {
                    const float ndcW = maxNx - minNx;
                    const float ndcH = maxNy - minNy;
                    const bool atScreenEdge = (minNx <= -0.985f || maxNx >= 0.985f || minNy <= -0.985f || maxNy >= 0.985f);
                    const bool sizeOkTile = (ndcW >= 0.05f && ndcH >= 0.05f && (ndcW * ndcH) >= 0.004f);
                    const bool clippedEdgeTile = atScreenEdge && (b.vertexCount <= 12u) &&
                                                 (ndcW >= 0.05f || ndcH >= 0.05f) &&
                                                 (ndcW >= 0.008f && ndcH >= 0.008f);
                    if (sizeOkTile || clippedEdgeTile) {
                        bool allTrisHV = true;
                        float sumTriNdcArea = 0.0f;
                        for (uint32_t vi = b.firstVertex; vi + 2u < end; vi += 3u) {
                            const float iw0 = 1.0f / std::max(clipPos[vi].w, 1e-4f);
                            const float iw1 = 1.0f / std::max(clipPos[vi + 1u].w, 1e-4f);
                            const float iw2 = 1.0f / std::max(clipPos[vi + 2u].w, 1e-4f);
                            const float x0 = clipPos[vi].x * iw0, y0 = clipPos[vi].y * iw0;
                            const float x1 = clipPos[vi + 1u].x * iw1, y1 = clipPos[vi + 1u].y * iw1;
                            const float x2 = clipPos[vi + 2u].x * iw2, y2 = clipPos[vi + 2u].y * iw2;
                            const bool hasH =
                                (std::fabs(x1 - x0) >= 0.03f && std::fabs(y1 - y0) <= 0.003f) ||
                                (std::fabs(x2 - x1) >= 0.03f && std::fabs(y2 - y1) <= 0.003f) ||
                                (std::fabs(x0 - x2) >= 0.03f && std::fabs(y0 - y2) <= 0.003f);
                            const bool hasV =
                                (std::fabs(y1 - y0) >= 0.03f && std::fabs(x1 - x0) <= 0.003f) ||
                                (std::fabs(y2 - y1) >= 0.03f && std::fabs(x2 - x1) <= 0.003f) ||
                                (std::fabs(y0 - y2) >= 0.03f && std::fabs(x0 - x2) <= 0.003f);
                            if (!hasH || !hasV) allTrisHV = false;
                            sumTriNdcArea += 0.5f * std::fabs((x1 - x0) * (y2 - y0) - (x2 - x0) * (y1 - y0));
                        }
                        bool quadBorderOk = (b.vertexCount <= 12u) && (sumTriNdcArea >= 0.90f * ndcW * ndcH);
                        if (quadBorderOk) {
                            for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                                const float iw = 1.0f / std::max(clipPos[vi].w, 1e-4f);
                                const float nx = clipPos[vi].x * iw;
                                const float ny = clipPos[vi].y * iw;
                                const bool onBorder =
                                    (std::fabs(nx - minNx) < 0.004f) || (std::fabs(nx - maxNx) < 0.004f) ||
                                    (std::fabs(ny - minNy) < 0.004f) || (std::fabs(ny - maxNy) < 0.004f);
                                if (!onBorder) {
                                    quadBorderOk = false;
                                    break;
                                }
                            }
                        }
                        bm.isAxisAlignedQuad = (sizeOkTile && allTrisHV) || quadBorderOk;
                    }
                }
            }
        }
        if (uniforms_.useWBuffer == 0u) {
            const bool useNonFlatOnly = (nonFlatValidVerts >= 3u);
            struct ProjHyp { double alpha; double beta; };
            std::vector<ProjHyp> hyps;
            hyps.reserve(9u);
            olsSamplesScratch_.clear();
            auto fitOlsCentered = [&](const std::vector<std::pair<double, double>>& pts) {
                const size_t n = pts.size();
                if (n < 3u) return;
                const double invN = 1.0 / double(n);
                double sumU = 0.0, sumD = 0.0;
                for (const auto& pt : pts) {
                    sumU += pt.first;
                    sumD += pt.second;
                }
                const double meanU = sumU * invN;
                const double meanD = sumD * invN;
                double sUU = 0.0, sUD = 0.0;
                for (const auto& pt : pts) {
                    const double du = pt.first - meanU;
                    const double dd = pt.second - meanD;
                    sUU += du * du;
                    sUD += du * dd;
                }
                const double varU = sUU * invN;
                if (varU <= 1e-16) return;
                const double beta = (sUD * invN) / varU;
                const double alpha = meanD - beta * meanU;
                if (std::isfinite(alpha) && std::isfinite(beta) &&
                    beta < -1e-7 && alpha > 0.4 && alpha < 1.5) {
                    hyps.push_back({alpha, beta});
                }
            };
            uint32_t totalEvalVerts = 0u;
            std::vector<size_t> candBatches;
            candBatches.reserve(batches_.size());
            for (size_t bi = 0u; bi < batches_.size(); ++bi) {
                const DrawBatch& b = batches_[bi];
                if (!b.isShadowCaster || b.wireframe) continue;
                const BatchProjMeta& bm = batchMeta[bi];
                if (useNonFlatOnly && bm.isFlatConstW) continue;
                if (!bm.isFlatConstW && bm.validV >= 3u) {
                    candBatches.push_back(bi);
                }
                const uint32_t end = b.firstVertex + b.vertexCount;
                for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                    const float w = clipPos[vi].w;
                    if (w <= 1e-3f) continue;
                    const float d = 0.5f * (clipPos[vi].z / w + 1.0f);
                    if (d <= 0.0005f || d >= 0.99998f) continue;
                    olsSamplesScratch_.push_back({1.0 / double(w), double(d)});
                    totalEvalVerts++;
                }
            }
            fitOlsCentered(olsSamplesScratch_);
            std::sort(candBatches.begin(), candBatches.end(), [&](size_t a, size_t b) {
                if (batchMeta[a].validV != batchMeta[b].validV) {
                    return batchMeta[a].validV > batchMeta[b].validV;
                }
                return a < b;
            });
            const size_t maxBatchHyps = std::min<size_t>(candBatches.size(), 8u);
            for (size_t ci = 0u; ci < maxBatchHyps; ++ci) {
                const DrawBatch& b = batches_[candBatches[ci]];
                olsSamplesScratch_.clear();
                const uint32_t end = b.firstVertex + b.vertexCount;
                for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                    const float w = clipPos[vi].w;
                    if (w <= 1e-3f) continue;
                    const float d = 0.5f * (clipPos[vi].z / w + 1.0f);
                    if (d <= 0.0005f || d >= 0.99998f) continue;
                    olsSamplesScratch_.push_back({1.0 / double(w), double(d)});
                }
                fitOlsCentered(olsSamplesScratch_);
            }
            if (!hyps.empty() && totalEvalVerts >= 3u) {
                size_t bestIdx = 0u;
                uint32_t bestInliers = 0u;
                for (size_t hi = 0u; hi < hyps.size(); ++hi) {
                    const ProjHyp& h = hyps[hi];
                    uint32_t inliers = 0u;
                    for (size_t bi = 0u; bi < batches_.size(); ++bi) {
                        const DrawBatch& b = batches_[bi];
                        if (!b.isShadowCaster || b.wireframe) continue;
                        if (useNonFlatOnly && batchMeta[bi].isFlatConstW) continue;
                        const uint32_t end = b.firstVertex + b.vertexCount;
                        for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                            const float w = clipPos[vi].w;
                            if (w <= 1e-3f) continue;
                            const float d = 0.5f * (clipPos[vi].z / w + 1.0f);
                            if (d <= 0.0005f || d >= 0.99998f) continue;
                            if (std::fabs(double(d) - (h.alpha + h.beta / double(w))) < 0.003) {
                                inliers++;
                            }
                        }
                    }
                    if (inliers > bestInliers) {
                        bestInliers = inliers;
                        bestIdx = hi;
                    }
                }
                if (bestInliers >= 3u && bestInliers * 2u >= totalEvalVerts) {
                    const ProjHyp& bh = hyps[bestIdx];
                    olsSamplesScratch_.clear();
                    for (size_t bi = 0u; bi < batches_.size(); ++bi) {
                        const DrawBatch& b = batches_[bi];
                        if (!b.isShadowCaster || b.wireframe) continue;
                        if (useNonFlatOnly && batchMeta[bi].isFlatConstW) continue;
                        const uint32_t end = b.firstVertex + b.vertexCount;
                        for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                            const float w = clipPos[vi].w;
                            if (w <= 1e-3f) continue;
                            const float d = 0.5f * (clipPos[vi].z / w + 1.0f);
                            if (d <= 0.0005f || d >= 0.99998f) continue;
                            if (std::fabs(double(d) - (bh.alpha + bh.beta / double(w))) < 0.004) {
                                olsSamplesScratch_.push_back({1.0 / double(w), double(d)});
                            }
                        }
                    }
                    const size_t rn = olsSamplesScratch_.size();
                    if (rn >= 3u) {
                        const double invN = 1.0 / double(rn);
                        double sumU = 0.0, sumD = 0.0;
                        for (const auto& pt : olsSamplesScratch_) {
                            sumU += pt.first;
                            sumD += pt.second;
                        }
                        const double meanU = sumU * invN;
                        const double meanD = sumD * invN;
                        double sUU = 0.0, sUD = 0.0;
                        for (const auto& pt : olsSamplesScratch_) {
                            const double du = pt.first - meanU;
                            const double dd = pt.second - meanD;
                            sUU += du * du;
                            sUD += du * dd;
                        }
                        const double varU = sUU * invN;
                        if (varU > 1e-16) {
                            const double rb = (sUD * invN) / varU;
                            const double ra = meanD - rb * meanU;
                            if (std::isfinite(ra) && std::isfinite(rb) &&
                                rb < -1e-7 && ra > 0.4 && ra < 1.5) {
                                double sse = 0.0;
                                for (const auto& pt : olsSamplesScratch_) {
                                    const double err = pt.second - (ra + rb * pt.first);
                                    sse += err * err;
                                }
                                if (std::sqrt(sse * invN) < 0.005) {
                                    projAlpha = float(ra);
                                    projBeta = float(rb);
                                    hasZProjFitThisFrame_ = true;
                                }
                            }
                        }
                    }
                }
            }
        }
        // Theme 4: exclude 2D-in-3D backdrop tiles whose constant depth disagrees with the fitted perspective camera.
        if (activeVisualTheme_ == 4u && hasZProjFitThisFrame_) {
            for (size_t bi = 0u; bi < batches_.size(); ++bi) {
                DrawBatch& b = batches_[bi];
                if (!b.isShadowCaster || b.wireframe || !batchMeta[bi].isFlatConstW) continue;
                const float predD = projAlpha + projBeta / std::max(batchMeta[bi].avgW, 1e-4f);
                if (std::fabs(batchMeta[bi].avgD - predD) > 0.015f) {
                    b.isBackdropTile = true;
                    b.isShadowCaster = false;
                    backdropTileBatchesThisFrame_++;
                    if (dstVerts) {
                        const uint32_t end = b.firstVertex + b.vertexCount;
                        for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                            dstVerts[vi].polyFlags &= ~(1u << 20u);
                        }
                    }
                }
            }
        }

        // Theme 4: reconstruct orthographic / ultra-telephoto eye-space depth when perspective OLS fails
        // (e.g., Flesaria, Nord where hero shadow disc & meshes share near-constant clip W).
        if (activeVisualTheme_ == 4u && !useClearImage_ && uniforms_.useWBuffer == 0u && !hasZProjFitThisFrame_) {
            uint32_t preBackdropTiles = 0u;
            for (size_t bi = 0u; bi < batches_.size(); ++bi) {
                const DrawBatch& b = batches_[bi];
                if (b.isShadowCaster && !b.wireframe &&
                    batchMeta[bi].isFlatConstW && batchMeta[bi].isAxisAlignedQuad) {
                    preBackdropTiles++;
                }
            }
            if (preBackdropTiles >= 4u) {
                bool foundTilted = false;
                float bestDx = 0.0f, bestDy = 0.0f, bestDz = 0.0f;
                float bestAvgNz = 0.0f, bestAvgW = 1.0f;
                float bestMinNx = 0.0f, bestMaxNx = 0.0f, bestMinNy = 0.0f, bestMaxNy = 0.0f;

                bool foundFlat = false;
                float fbBestDx = 0.0f, fbAvgNz = 0.0f, fbAvgW = 1.0f;

                for (const DrawBatch& b : batches_) {
                    if (!b.blobShadowCandidate || b.vertexCount < 3u) continue;
                    float minW = 1e30f, maxW = -1e30f;
                    float minNx = 1e30f, maxNx = -1e30f;
                    float minNy = 1e30f, maxNy = -1e30f;
                    float minNz = 1e30f, maxNz = -1e30f;
                    double sumW = 0.0, sumNz = 0.0;
                    uint32_t cnt = 0u;
                    const uint32_t end = b.firstVertex + b.vertexCount;
                    for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                        const float w = clipPos[vi].w;
                        if (w <= 1e-4f) continue;
                        const float iw = 1.0f / w;
                        const float nx = clipPos[vi].x * iw;
                        const float ny = clipPos[vi].y * iw;
                        const float nz = clipPos[vi].z * iw;
                        minW = std::min(minW, w); maxW = std::max(maxW, w);
                        minNx = std::min(minNx, nx); maxNx = std::max(maxNx, nx);
                        minNy = std::min(minNy, ny); maxNy = std::max(maxNy, ny);
                        minNz = std::min(minNz, nz); maxNz = std::max(maxNz, nz);
                        sumW += double(w);
                        sumNz += double(nz);
                        cnt++;
                    }
                    if (cnt < 3u || (maxW - minW) > maxW * 0.010f) continue;
                    const float dx = 1.333333f * (maxNx - minNx);
                    const float dy = maxNy - minNy;
                    const float dz = maxNz - minNz;
                    const float avgNz = float(sumNz / double(cnt));
                    const float avgW = float(sumW / double(cnt));
                    if (dx > 0.004f && dy > 0.002f && dz > 1e-6f && dx > bestDx) {
                        foundTilted = true;
                        bestDx = dx; bestDy = dy; bestDz = dz;
                        bestAvgNz = avgNz; bestAvgW = avgW;
                        bestMinNx = minNx; bestMaxNx = maxNx;
                        bestMinNy = minNy; bestMaxNy = maxNy;
                    } else if (dx > 0.004f && dy > 0.002f && dx > fbBestDx) {
                        foundFlat = true;
                        fbBestDx = dx; fbAvgNz = avgNz; fbAvgW = avgW;
                    }
                }

                if (foundTilted) {
                    const float sinT = std::clamp(bestDy / std::max(bestDx, 1e-5f), 0.25f, 0.92f);
                    const float cosT = std::sqrt(std::max(1.0f - sinT * sinT, 0.08f));
                    float candScale = std::clamp((bestDx * cosT) / bestDz, 0.25f, 8192.0f);
                    const bool unclipped = (bestMinNx > -0.96f && bestMaxNx < 0.96f &&
                                            bestMinNy > -0.96f && bestMaxNy < 0.96f);
                    if (unclipped) {
                        lastOrthoZScale_ = candScale;
                        hasLastOrthoZScale_ = true;
                    } else if (hasLastOrthoZScale_) {
                        candScale = lastOrthoZScale_;
                    }
                    useOrthoEye = true;
                    orthoZScale = candScale;
                    orthoZCenter = bestAvgNz;
                    orthoBlobW = bestAvgW;
                } else if (foundFlat) {
                    float heroMinNy = 1e30f, heroMaxNy = -1e30f;
                    float heroMinNz = 1e30f, heroMaxNz = -1e30f;
                    for (size_t bi = 0u; bi < batches_.size(); ++bi) {
                        const DrawBatch& b = batches_[bi];
                        if (!b.isShadowCaster || b.wireframe || batchMeta[bi].isFlatConstW) continue;
                        const uint32_t end = b.firstVertex + b.vertexCount;
                        for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                            const float w = clipPos[vi].w;
                            if (w < 0.75f * fbAvgW || w > 1.35f * fbAvgW) continue;
                            const float iw = 1.0f / std::max(w, 1e-4f);
                            const float ny = clipPos[vi].y * iw;
                            const float nz = clipPos[vi].z * iw;
                            heroMinNy = std::min(heroMinNy, ny); heroMaxNy = std::max(heroMaxNy, ny);
                            heroMinNz = std::min(heroMinNz, nz); heroMaxNz = std::max(heroMaxNz, nz);
                        }
                    }
                    if ((heroMaxNz - heroMinNz) > 1e-5f && (heroMaxNy - heroMinNy) > 0.01f) {
                        orthoZScale = std::clamp((0.55f * (heroMaxNy - heroMinNy)) / (heroMaxNz - heroMinNz), 0.25f, 8192.0f);
                        useOrthoEye = true;
                        orthoZCenter = fbAvgNz;
                        orthoBlobW = fbAvgW;
                    }
                }

                if (useOrthoEye) {
                    for (size_t bi = 0u; bi < batches_.size(); ++bi) {
                        DrawBatch& b = batches_[bi];
                        if (!b.isShadowCaster || b.wireframe || !batchMeta[bi].isFlatConstW) continue;
                        if (std::fabs(batchMeta[bi].avgW - orthoBlobW) > orthoBlobW * 0.25f) {
                            b.isBackdropTile = true;
                            b.isShadowCaster = false;
                            backdropTileBatchesThisFrame_++;
                            if (dstVerts) {
                                const uint32_t end = b.firstVertex + b.vertexCount;
                                for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                                    dstVerts[vi].polyFlags &= ~(1u << 20u);
                                }
                            }
                        }
                    }
                }
            }
        }

        // Pass 1: Scale-invariant depth percentiles across opaque & strong-alpha translucent casters
        float maxW = 0.0f;
        float wP05 = 1.0f, wP50 = 4.0f, wP92 = 16.0f;
        float sceneSpan = 12.0f;
        auto recomputeCasterDepthStats = [&]() {
            casterWs_.clear();
            casterWs_.reserve(totalVerts);
            maxW = 0.0f;
            for (const DrawBatch& b : batches_) {
                if ((!b.isShadowCaster && !b.isTranslucentCaster) || b.wireframe || b.isBackdropTile) continue;
                const uint32_t end = b.firstVertex + b.vertexCount;
                for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                    const float w = std::max(clipPos[vi].w, 1e-4f);
                    casterWs_.push_back(w);
                    if (w > maxW) maxW = w;
                }
            }
            wP05 = 1.0f; wP50 = 4.0f; wP92 = 16.0f;
            if (casterWs_.size() >= 3u) {
                const size_t n = casterWs_.size();
                const size_t i05 = std::min(n - 1u, (n * 5u) / 100u);
                const size_t i50 = n / 2u;
                const size_t i92 = std::min(n - 1u, (n * 92u) / 100u);
                std::nth_element(casterWs_.begin(), casterWs_.begin() + i05, casterWs_.end());
                wP05 = casterWs_[i05];
                std::nth_element(casterWs_.begin() + i05, casterWs_.begin() + i50, casterWs_.end());
                wP50 = casterWs_[i50];
                std::nth_element(casterWs_.begin() + i50, casterWs_.begin() + i92, casterWs_.end());
                wP92 = casterWs_[i92];
            }
            sceneSpan = useOrthoEye ? 1.0f : std::max(std::max(wP92 - wP05, wP50 * 0.15f), 1e-4f);
            lastCasterWRatioX1000_ = uint32_t(std::clamp((wP92 / std::max(wP05, 1e-4f)) * 1000.0f, 0.0f, 65535.0f));
        };
        recomputeCasterDepthStats();
        const float eps = std::max(sceneSpan * 2.0e-4f, 1e-6f);
        const float invEps = 1.0f / eps;
        const float area2Min = std::max(sceneSpan * sceneSpan * 1e-12f, 1e-18f);

        auto quantKey = [&](const float e[3]) -> uint64_t {
            const float sx = std::clamp(e[0] * invEps, -1048575.0f, 1048575.0f);
            const float sy = std::clamp(e[1] * invEps, -1048575.0f, 1048575.0f);
            const float sz = std::clamp(e[2] * invEps, -1048575.0f, 1048575.0f);
            const uint64_t qx = uint64_t(int64_t(std::llround(sx)) & 0x1FFFFFLL);
            const uint64_t qy = uint64_t(int64_t(std::llround(sy)) & 0x1FFFFFLL);
            const uint64_t qz = uint64_t(int64_t(std::llround(sz)) & 0x1FFFFFLL);
            return qx | (qy << 21u) | (qz << 42u);
        };

        // Pass 2 (fused with Pass 2b translucent batch normal accumulation):
        // flat generation-stamped open-addressing hash table (zero heap alloc/free per frame),
        // skipped cleanly when Smoothed Models is disabled.
        if (activeSmoothedModels_) {
            size_t wantTableSize = 4096u;
            const size_t targetTableSize = std::min<size_t>(262144u, std::max<size_t>(4096u, totalVerts * 2u));
            while (wantTableSize < targetTableSize && wantTableSize < 262144u) {
                wantTableSize <<= 1u;
            }
            if (flatNormalTable_.size() < wantTableSize) {
                flatNormalTable_.assign(wantTableSize, FlatNormalSlot{});
                flatNormalGen_ = 1u;
            } else {
                flatNormalGen_++;
                if (flatNormalGen_ == 0u) {
                    for (FlatNormalSlot& s : flatNormalTable_) {
                        s.gen = 0u;
                    }
                    flatNormalGen_ = 1u;
                }
            }
        }
        const uint32_t tableMask = uint32_t(flatNormalTable_.size() - 1u);
        const uint32_t curGen = flatNormalGen_;
        auto hashKey = [tableMask](uint64_t key) -> uint32_t {
            return uint32_t(((key ^ (key >> 30u)) * 0xbf58476d1ce4e5b9ull) >> 32u) & tableMask;
        };
        auto lookupOrInsert = [&](uint64_t key) -> FlatNormalSlot* {
            uint32_t idx = hashKey(key);
            for (uint32_t probe = 0u; probe < 64u; ++probe) {
                FlatNormalSlot& s = flatNormalTable_[idx];
                if (s.gen != curGen) {
                    s.key = key;
                    s.gen = curGen;
                    s.count = 0u;
                    return &s;
                }
                if (s.key == key) {
                    return &s;
                }
                idx = (idx + 1u) & tableMask;
            }
            return nullptr;
        };
        auto lookupOnly = [&](uint64_t key) -> const FlatNormalSlot* {
            uint32_t idx = hashKey(key);
            for (uint32_t probe = 0u; probe < 64u; ++probe) {
                const FlatNormalSlot& s = flatNormalTable_[idx];
                if (s.gen != curGen) {
                    return nullptr;
                }
                if (s.key == key) {
                    return &s;
                }
                idx = (idx + 1u) & tableMask;
            }
            return nullptr;
        };

        const bool isRacingTheme = (activeVisualTheme_ == 1u);
        const bool isZeldaDs = (activeGameProfile_ == METAL3D_GAME_PROFILE_ZELDA_DS);
        const bool isPokemonDs = (activeGameProfile_ == METAL3D_GAME_PROFILE_POKEMON_DS);
        const bool isRaymanDs = (activeGameProfile_ == METAL3D_GAME_PROFILE_RAYMAN_DS);
        const bool isSteepTopDown = isZeldaDs || isPokemonDs;
        const float prevUp[3] = {smoothGroundUp_[0], smoothGroundUp_[1], smoothGroundUp_[2]};
        float tunnelCeilMinX = 1e9f;
        float tunnelCeilMaxX = -1e9f;
        float tunnelCeilMaxY = -1e9f;
        float tunnelScreenArea = 0.0f;
        const float tunnelMaxW = wP50 * 2.25f;

        float gxSum = 0.0f, gySum = 0.0f, gzSum = 0.0f;
        float groundWeightSum = 0.0f;
        float nonBlobGroundArea = 0.0f;
        float opaqueGroundNdcArea = 0.0f;
        groundTrisScratch_.clear();
        float blobGySum = 0.0f, blobGzSum = 0.0f, blobWeightSum = 0.0f;
        float gyFbSum = 0.0f, gzFbSum = 0.0f;
        float groundFbWeightSum = 0.0f;
        triNormalsScratch_.clear();
        triNormalsScratch_.reserve(totalVerts / 3u + 1u);
        transBatchNormalScratch_.clear();
        for (size_t bi = 0u; bi < batches_.size(); ++bi) {
            DrawBatch& b = batches_[bi];
            if (b.wireframe || b.isShadow || b.isBackdropTile) continue;
            const bool isTransCasterNoDw = b.isTranslucentCaster && !b.depthWrite;
            if (b.isTranslucentCaster && b.depthWrite) {
                b.isShadowCaster = true;
            }
            float bnx = 0.0f, bny = 0.0f, bnz = 0.0f;
            const uint32_t end = b.firstVertex + b.vertexCount;
            for (uint32_t vi = b.firstVertex; vi + 2u < end; vi += 3u) {
                float e0[3], e1[3], e2[3];
                toEye(clipPos[vi], e0);
                toEye(clipPos[vi + 1u], e1);
                toEye(clipPos[vi + 2u], e2);
                const float d1x = e2[0] - e0[0], d1y = e2[1] - e0[1], d1z = e2[2] - e0[2];
                const float d2x = e1[0] - e0[0], d2y = e1[1] - e0[1], d2z = e1[2] - e0[2];
                float fnx = d1y * d2z - d1z * d2y;
                float fny = d1z * d2x - d1x * d2z;
                float fnz = d1x * d2y - d1y * d2x;
                const float area2 = fnx * fnx + fny * fny + fnz * fnz;
                if (area2 < area2Min) continue;
                const float triArea = std::sqrt(area2);
                const float invLen = 1.0f / triArea;
                if (b.cullMode == 1u) {
                    fnx = -fnx; fny = -fny; fnz = -fnz;
                } else if (b.cullMode == 3u) {
                    const float cx = (e0[0] + e1[0] + e2[0]) * (1.0f / 3.0f);
                    const float cy = (e0[1] + e1[1] + e2[1]) * (1.0f / 3.0f);
                    const float cz = (e0[2] + e1[2] + e2[2]) * (1.0f / 3.0f);
                    if (-(fnx * cx + fny * cy + fnz * cz) < 0.0f) {
                        fnx = -fnx; fny = -fny; fnz = -fnz;
                    }
                }
                if (isTransCasterNoDw) {
                    bnx += fnx; bny += fny; bnz += fnz;
                }
                const float ux = fnx * invLen, uy = fny * invLen, uz = fnz * invLen;
                if (isRacingTheme && b.isShadowCaster && !b.isTranslucent) {
                    const float upDotPrev = ux * prevUp[0] + uy * prevUp[1] + uz * prevUp[2];
                    if (upDotPrev < -0.55f) {
                        const float avgW = (clipPos[vi].w + clipPos[vi + 1u].w + clipPos[vi + 2u].w) * (1.0f / 3.0f);
                        if (avgW > 1e-4f && avgW <= tunnelMaxW) {
                            const float iw0 = 1.0f / std::max(clipPos[vi].w, 1e-4f);
                            const float iw1 = 1.0f / std::max(clipPos[vi + 1u].w, 1e-4f);
                            const float iw2 = 1.0f / std::max(clipPos[vi + 2u].w, 1e-4f);
                            const float nx0 = clipPos[vi].x * iw0, ny0 = clipPos[vi].y * iw0;
                            const float nx1 = clipPos[vi + 1u].x * iw1, ny1 = clipPos[vi + 1u].y * iw1;
                            const float nx2 = clipPos[vi + 2u].x * iw2, ny2 = clipPos[vi + 2u].y * iw2;
                            const float tMinX = std::min(nx0, std::min(nx1, nx2));
                            const float tMaxX = std::max(nx0, std::max(nx1, nx2));
                            const float tMaxY = std::max(ny0, std::max(ny1, ny2));
                            const float avgNy = (ny0 + ny1 + ny2) * (1.0f / 3.0f);
                            if (avgNy > 0.30f && tMaxX > -0.65f && tMinX < 0.65f) {
                                tunnelCeilMinX = std::min(tunnelCeilMinX, tMinX);
                                tunnelCeilMaxX = std::max(tunnelCeilMaxX, tMaxX);
                                tunnelCeilMaxY = std::max(tunnelCeilMaxY, tMaxY);
                                const float ndcA = 0.5f * std::fabs((nx1 - nx0) * (ny2 - ny0) - (nx2 - nx0) * (ny1 - ny0));
                                tunnelScreenArea += std::min(ndcA, 2.0f);
                            }
                        }
                    }
                }
                if (b.blobShadowCandidate) {
                    float by = fny, bz = fnz;
                    float bux = ux, buy = uy, buz = uz;
                    if (buy < -1e-4f || (std::fabs(buy) <= 1e-4f && buz > 0.0f)) {
                        by = -by; bz = -bz;
                        bux = -bux; buy = -buy; buz = -buz;
                    }
                    if (std::fabs(bux) < 0.55f &&
                        (isSteepTopDown ? (buy > 0.05f && buz < 0.25f && buz > -0.999f)
                                        : (buy > 0.18f && buz < 0.25f && buz > -0.985f))) {
                        blobGySum += by;
                        blobGzSum += bz;
                        blobWeightSum += triArea;
                    }
                } else if (isRacingTheme) {
                    if (uy > 0.25f && uz < 0.25f && uz > -0.94f) {
                        gxSum += fnx;
                        gySum += fny;
                        gzSum += fnz;
                        groundWeightSum += triArea;
                    }
                } else if (std::fabs(ux) < (isRaymanDs ? 0.38f : 0.30f) &&
                           (isSteepTopDown ? (uy > 0.06f && uz < 0.15f && uz > -0.9985f)
                                           : (isRaymanDs ? (uy > 0.25f && uz < 0.25f && uz > -0.96f)
                                                         : (uy > 0.42f && uz < 0.22f && uz > -0.92f)))) {
                    if (activeVisualTheme_ == 2u && !isPokemonDs) {
                        // Theme 2 (ACWW rolling-log cylinder): keep only the flat central playable band
                        // so horizon curvature and side cliffs/houses never tilt the sun vector while walking.
                        const float avgW = (clipPos[vi].w + clipPos[vi + 1u].w + clipPos[vi + 2u].w) * (1.0f / 3.0f);
                        const float iw0 = 1.0f / std::max(clipPos[vi].w, 1e-4f);
                        const float iw1 = 1.0f / std::max(clipPos[vi + 1u].w, 1e-4f);
                        const float iw2 = 1.0f / std::max(clipPos[vi + 2u].w, 1e-4f);
                        const float avgNdcX = (clipPos[vi].x * iw0 + clipPos[vi + 1u].x * iw1 + clipPos[vi + 2u].x * iw2) * (1.0f / 3.0f);
                        const float avgNdcY = (clipPos[vi].y * iw0 + clipPos[vi + 1u].y * iw1 + clipPos[vi + 2u].y * iw2) * (1.0f / 3.0f);
                        if (std::fabs(avgNdcX) < 0.60f && avgNdcY >= -0.75f && avgNdcY <= 0.15f && avgW <= wP50 * 1.40f) {
                            gySum += fny;
                            gzSum += fnz;
                            groundWeightSum += triArea;
                        } else {
                            gyFbSum += fny;
                            gzFbSum += fnz;
                            groundFbWeightSum += triArea;
                        }
                        nonBlobGroundArea += triArea;
                    } else {
                        gySum += fny;
                        gzSum += fnz;
                        groundWeightSum += triArea;
                        nonBlobGroundArea += triArea;
                    }
                    if (!b.blobShadowCandidate && b.isShadowCaster && !b.isTranslucent) {
                        const float iw0 = 1.0f / std::max(clipPos[vi].w, 1e-4f);
                        const float iw1 = 1.0f / std::max(clipPos[vi + 1u].w, 1e-4f);
                        const float iw2 = 1.0f / std::max(clipPos[vi + 2u].w, 1e-4f);
                        const float nx0 = clipPos[vi].x * iw0, ny0 = clipPos[vi].y * iw0;
                        const float nx1 = clipPos[vi + 1u].x * iw1, ny1 = clipPos[vi + 1u].y * iw1;
                        const float nx2 = clipPos[vi + 2u].x * iw2, ny2 = clipPos[vi + 2u].y * iw2;
                        const float ndcA = 0.5f * std::fabs((nx1 - nx0) * (ny2 - ny0) - (nx2 - nx0) * (ny1 - ny0));
                        opaqueGroundNdcArea += std::min(ndcA, 2.0f);
                        GroundTriNdc gt{};
                        gt.minX = std::min(nx0, std::min(nx1, nx2));
                        gt.maxX = std::max(nx0, std::max(nx1, nx2));
                        gt.minY = std::min(ny0, std::min(ny1, ny2));
                        gt.maxY = std::max(ny0, std::max(ny1, ny2));
                        gt.ux = ux; gt.uy = uy; gt.uz = uz;
                        gt.e0[0] = e0[0]; gt.e0[1] = e0[1]; gt.e0[2] = e0[2];
                        gt.e1[0] = e1[0]; gt.e1[1] = e1[1]; gt.e1[2] = e1[2];
                        gt.e2[0] = e2[0]; gt.e2[1] = e2[1]; gt.e2[2] = e2[2];
                        groundTrisScratch_.push_back(gt);
                    }
                }
                CachedTriNormal tri{};
                tri.firstVtx = vi;
                tri.ux = ux;
                tri.uy = uy;
                tri.uz = uz;
                if (activeSmoothedModels_) {
                    const float* ep[3] = {e0, e1, e2};
                    for (int k = 0; k < 3; ++k) {
                        const uint64_t key = quantKey(ep[k]);
                        tri.key[k] = key;
                        FlatNormalSlot* bk = lookupOrInsert(key);
                        if (!bk) continue;
                        int hit = -1;
                        for (int c = 0; c < bk->count; ++c) {
                            const float cl2 = bk->nx[c] * bk->nx[c] + bk->ny[c] * bk->ny[c] + bk->nz[c] * bk->nz[c];
                            if (cl2 > 1e-18f) {
                                const float rawDot = bk->nx[c] * ux + bk->ny[c] * uy + bk->nz[c] * uz;
                                if (rawDot > 0.0f && (rawDot * rawDot) > (0.0625f * cl2)) {
                                    hit = c;
                                    break;
                                }
                            }
                        }
                        if (hit >= 0) {
                            bk->nx[hit] += fnx;
                            bk->ny[hit] += fny;
                            bk->nz[hit] += fnz;
                        } else if (bk->count < 3u) {
                            const uint8_t c = bk->count++;
                            bk->nx[c] = fnx;
                            bk->ny[c] = fny;
                            bk->nz[c] = fnz;
                        }
                    }
                }
                triNormalsScratch_.push_back(tri);
            }
            if (isTransCasterNoDw) {
                transBatchNormalScratch_.push_back({bi, bnx, bny, bnz});
            }
        }

        if (isRacingTheme) {
            const bool spansCenter = (tunnelCeilMinX < -0.25f) && (tunnelCeilMaxX > 0.25f) && (tunnelCeilMaxY >= 0.72f);
            const float rawTunnel = spansCenter ? std::clamp((tunnelScreenArea - 0.14f) / 0.24f, 0.0f, 1.0f) : 0.0f;
            smoothTunnelBlend_ += 0.25f * (rawTunnel - smoothTunnelBlend_);
            if (smoothTunnelBlend_ < 0.002f) smoothTunnelBlend_ = 0.0f;
        } else {
            smoothTunnelBlend_ = 0.0f;
        }

        const bool isDqmJoker = (activeGameProfile_ == METAL3D_GAME_PROFILE_DQM_JOKER);
        const bool strong3DFloor = (opaqueGroundNdcArea >= 0.35f);
        const bool closeUp3DCombatFloor =
            (activeVisualTheme_ == 4u) && (backdropTileBatchesThisFrame_ < 4u) &&
            ((opaqueGroundNdcArea >= 0.14f && casterWs_.size() >= 1800u) ||
             (prevHas3DGroundFloor_ && opaqueGroundNdcArea >= 0.06f && casterWs_.size() >= 1200u));
        const bool full3DWBufFloor =
            !useClearImage_ && (backdropTileBatchesThisFrame_ == 0u) &&
            (uniforms_.useWBuffer != 0u) && (wP92 > wP05 * 1.015f) &&
            (opaqueGroundNdcArea >= 0.08f || (isDqmJoker && hasShadowVolumeThisFrame_));
        const bool pokemon3DFloor =
            isPokemonDs && !useClearImage_ && (wP92 > wP05 * 1.05f) &&
            (opaqueGroundNdcArea >= 0.25f);
        has3DGroundFloor_ =
            (!useClearImage_ && (wP92 > wP05 * 1.35f) && (strong3DFloor || closeUp3DCombatFloor)) ||
            full3DWBufFloor || pokemon3DFloor;
        if (activeVisualTheme_ == 4u && !has3DGroundFloor_) {
            bool excludedAny = false;
            for (size_t bi = 0u; bi < batches_.size(); ++bi) {
                DrawBatch& b = batches_[bi];
                if (!b.isShadowCaster || b.wireframe || b.isBackdropTile) continue;
                if (batchMeta[bi].isFlatConstW && batchMeta[bi].isAxisAlignedQuad) {
                    b.isBackdropTile = true;
                    b.isShadowCaster = false;
                    backdropTileBatchesThisFrame_++;
                    excludedAny = true;
                    if (dstVerts) {
                        const uint32_t end = b.firstVertex + b.vertexCount;
                        for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                            dstVerts[vi].polyFlags &= ~(1u << 20u);
                        }
                    }
                }
            }
            if (excludedAny) {
                recomputeCasterDepthStats();
            }
        }
        if (activeVisualTheme_ == 4u && (!has3DGroundFloor_ || backdropTileBatchesThisFrame_ > 0u)) {
            sunOffscreenBatches_.clear();
            sunOffscreenClipPos_.clear();
        }
        if (activeVisualTheme_ == 4u && !has3DGroundFloor_ && backdropTileBatchesThisFrame_ >= 4u) {
            const uint32_t probeSlot = drawSlot_ & 1u;
            if (slotIndoorProbePending_[probeSlot] && indoorProbeBuf_[probeSlot] != nil &&
                (slotSeq_[probeSlot] == 0 || gRuntime->Is3DComplete(slotSeq_[probeSlot]))) {
                slotIndoorProbePending_[probeSlot] = false;
                const uint32_t* p = static_cast<const uint32_t*>(indoorProbeBuf_[probeSlot].contents);
                if (p && p[6] == 0x52424950u) {
                    const float avgL = float(p[0]) / (768.0f * 255.0f);
                    if (avgL > 0.04f) {
                        const float br = float(p[1]) / 768.0f;
                        const float blk6 = float(p[2]) / 768.0f;
                        const float bdr6 = float(p[3]) / 248.0f;
                        const float blk12 = float(p[4]) / 768.0f;
                        const float bdr12 = float(p[5]) / 248.0f;
                        const bool rawSunlessIndoor =
                            (bdr6 >= 0.045f && blk6 >= 0.015f) ||
                            (blk6 >= 0.035f) ||
                            (bdr12 >= 0.095f && blk12 >= 0.038f && avgL < 0.34f && br < 0.24f) ||
                            (avgL < 0.24f && br < 0.15f);
                        if (rawSunlessIndoor) {
                            indoorSunlessStreak_ = std::min<uint32_t>(indoorSunlessStreak_ + 1u, 100u);
                            outdoorSunlitStreak_ = 0u;
                            if (indoorSunlessStreak_ >= 2u) {
                                indoorSunlessActive_ = true;
                            }
                        } else {
                            outdoorSunlitStreak_ = std::min<uint32_t>(outdoorSunlitStreak_ + 1u, 100u);
                            indoorSunlessStreak_ = 0u;
                            if (outdoorSunlitStreak_ >= 2u) {
                                indoorSunlessActive_ = false;
                            }
                        }
                    }
                }
            }
        } else {
            indoorSunlessActive_ = false;
            indoorSunlessStreak_ = 0u;
            outdoorSunlitStreak_ = 0u;
            slotIndoorProbePending_[0] = false;
            slotIndoorProbePending_[1] = false;
        }
        const bool floorStateChanged = hasPrev3DGroundFloor_ && (has3DGroundFloor_ != prevHas3DGroundFloor_);
        prevHas3DGroundFloor_ = has3DGroundFloor_;
        hasPrev3DGroundFloor_ = true;

        float targetUp[3] = {0.0f, 0.766f, -0.643f};
        const float minGroundW = sceneSpan * sceneSpan * 1e-4f;
        if (isRacingTheme) {
            const float gLen2 = gxSum * gxSum + gySum * gySum + gzSum * gzSum;
            if (groundWeightSum >= minGroundW && gLen2 > 1e-12f) {
                const float invG = 1.0f / std::sqrt(gLen2);
                targetUp[0] = gxSum * invG;
                targetUp[1] = gySum * invG;
                targetUp[2] = gzSum * invG;
            }
        } else if (activeVisualTheme_ == 4u && !has3DGroundFloor_) {
            const float bLen2 = blobGySum * blobGySum + blobGzSum * blobGzSum;
            if (blobWeightSum > 1e-8f && bLen2 > 1e-12f) {
                const float invB = 1.0f / std::sqrt(bLen2);
                targetUp[0] = 0.0f;
                targetUp[1] = blobGySum * invB;
                targetUp[2] = blobGzSum * invB;
                lastExpGroundUp_[0] = targetUp[0];
                lastExpGroundUp_[1] = targetUp[1];
                lastExpGroundUp_[2] = targetUp[2];
                hasLastExpGroundUp_ = true;
            } else {
                targetUp[0] = lastExpGroundUp_[0];
                targetUp[1] = lastExpGroundUp_[1];
                targetUp[2] = lastExpGroundUp_[2];
            }
        } else {
            // Strictly eliminate lateral roll (X = 0) so roofs/cliffs/houses on screen edges
            // can never rotate cast-shadow orientation as the player walks.
            float uY = gySum;
            float uZ = gzSum;
            float uW = groundWeightSum;
            if (!has3DGroundFloor_ && blobWeightSum > 1e-6f) {
                // On pre-rendered 2D backgrounds without a 3D floor, native ground shadow discs
                // provide a much cleaner W_up estimate than animated hero torso/hat triangles.
                uY = blobGySum;
                uZ = blobGzSum;
                uW = blobWeightSum;
            } else if (uW < minGroundW && groundFbWeightSum >= minGroundW) {
                uY = gyFbSum;
                uZ = gzFbSum;
                uW = groundFbWeightSum;
            }
            const float yzLen2 = uY * uY + uZ * uZ;
            if (uW >= minGroundW && yzLen2 > 1e-12f) {
                const float invYZ = 1.0f / std::sqrt(yzLen2);
                targetUp[0] = 0.0f;
                targetUp[1] = uY * invYZ;
                targetUp[2] = uZ * invYZ;
            }
        }
        if (!hasSmoothGroundUp_) {
            smoothGroundUp_[0] = targetUp[0];
            smoothGroundUp_[1] = targetUp[1];
            smoothGroundUp_[2] = targetUp[2];
            hasSmoothGroundUp_ = true;
        } else {
            const float dotUp = smoothGroundUp_[0] * targetUp[0] +
                                smoothGroundUp_[1] * targetUp[1] +
                                smoothGroundUp_[2] * targetUp[2];
            if (isRacingTheme) {
                if (dotUp < 0.70f) {
                    smoothGroundUp_[0] = targetUp[0];
                    smoothGroundUp_[1] = targetUp[1];
                    smoothGroundUp_[2] = targetUp[2];
                } else {
                    const float ax = smoothGroundUp_[0] + 0.15f * (targetUp[0] - smoothGroundUp_[0]);
                    const float ay = smoothGroundUp_[1] + 0.15f * (targetUp[1] - smoothGroundUp_[1]);
                    const float az = smoothGroundUp_[2] + 0.15f * (targetUp[2] - smoothGroundUp_[2]);
                    const float aLen = std::sqrt(ax * ax + ay * ay + az * az);
                    if (aLen > 1e-5f) {
                        smoothGroundUp_[0] = ax / aLen;
                        smoothGroundUp_[1] = ay / aLen;
                        smoothGroundUp_[2] = az / aLen;
                    }
                }
            } else if (activeVisualTheme_ == 4u && !has3DGroundFloor_) {
                if (dotUp < 0.88f || floorStateChanged) {
                    smoothGroundUp_[0] = targetUp[0];
                    smoothGroundUp_[1] = targetUp[1];
                    smoothGroundUp_[2] = targetUp[2];
                } else if (dotUp < 0.9985f) {
                    const float ay = smoothGroundUp_[1] + 0.25f * (targetUp[1] - smoothGroundUp_[1]);
                    const float az = smoothGroundUp_[2] + 0.25f * (targetUp[2] - smoothGroundUp_[2]);
                    const float aLen = std::sqrt(ay * ay + az * az);
                    if (aLen > 1e-5f) {
                        smoothGroundUp_[0] = 0.0f;
                        smoothGroundUp_[1] = ay / aLen;
                        smoothGroundUp_[2] = az / aLen;
                    }
                }
            } else if (dotUp < 0.72f || floorStateChanged) {
                // Real camera cut (e.g. indoor/outdoor or combat transition): snap cleanly.
                smoothGroundUp_[0] = targetUp[0];
                smoothGroundUp_[1] = targetUp[1];
                smoothGroundUp_[2] = targetUp[2];
            } else if (dotUp < (isSteepTopDown ? 0.996f : (isRaymanDs ? 0.995f : 0.9945f))) {
                // Outside deadband: smooth zero-roll drift (faster pitch tracking on Zelda/Pokemon/Rayman camera moves).
                const float upAlpha = isSteepTopDown ? 0.12f : (isRaymanDs ? 0.06f : 0.025f);
                const float ay = smoothGroundUp_[1] + upAlpha * (targetUp[1] - smoothGroundUp_[1]);
                const float az = smoothGroundUp_[2] + upAlpha * (targetUp[2] - smoothGroundUp_[2]);
                const float aLen = std::sqrt(ay * ay + az * az);
                if (aLen > 1e-5f) {
                    smoothGroundUp_[0] = 0.0f;
                    smoothGroundUp_[1] = ay / aLen;
                    smoothGroundUp_[2] = az / aLen;
                }
            }
        }
        const float W_up[3] = {smoothGroundUp_[0], smoothGroundUp_[1], smoothGroundUp_[2]};
        // W_right = normalize(cross(W_up, (0, 0, 1))) = normalize((W_up.y, -W_up.x, 0))
        const float wrLen = std::sqrt(W_up[1] * W_up[1] + W_up[0] * W_up[0]);
        const float W_right[3] = {
            (wrLen > 1e-5f) ? (W_up[1] / wrLen) : 1.0f,
            (wrLen > 1e-5f) ? (-W_up[0] / wrLen) : 0.0f,
            0.0f
        };
        // W_fwd = normalize(cross(W_right, W_up))
        float wfx = W_right[1] * W_up[2] - W_right[2] * W_up[1];
        float wfy = W_right[2] * W_up[0] - W_right[0] * W_up[2];
        float wfz = W_right[0] * W_up[1] - W_right[1] * W_up[0];
        const float wfLen = std::sqrt(wfx * wfx + wfy * wfy + wfz * wfz);
        const float W_fwd[3] = {
            (wfLen > 1e-5f) ? (wfx / wfLen) : 0.0f,
            (wfLen > 1e-5f) ? (wfy / wfLen) : 0.0f,
            (wfLen > 1e-5f) ? (wfz / wfLen) : 1.0f
        };

        // Pass 2b: Promote upright A3I5/A5I3 translucent casters using normals accumulated in Pass 2.
        // For Zelda DS, also measure area-weighted non-flat side fraction & 3D height span so closed
        // symmetric 3D props (grey boulders, stones, wooden barrels, pots) whose opposite side normals
        // vector-cancel to +W_up still cast crisp 3D shadows while flat water/footprints stay excluded.
        for (const TransBatchNormalAcc& tb : transBatchNormalScratch_) {
            DrawBatch& b = batches_[tb.batchIdx];
            if (b.blobShadowCandidate) continue;
            if (activeVisualTheme_ == 4u && !has3DGroundFloor_ &&
                batchMeta[tb.batchIdx].isFlatConstW && batchMeta[tb.batchIdx].isAxisAlignedQuad) {
                continue;
            }
            bool promote = false;
            const float bLen = std::sqrt(tb.nx * tb.nx + tb.ny * tb.ny + tb.nz * tb.nz);
            if (bLen > 1e-9f) {
                const float upDot = std::fabs((tb.nx * W_up[0] + tb.ny * W_up[1] + tb.nz * W_up[2]) / bLen);
                if (upDot < 0.85f) {
                    promote = true;
                }
            }
            if (!promote && (isSteepTopDown || isRaymanDs) && b.vertexCount >= 6u && (b.vertexCount % 3u) == 0u) {
                float totalArea = 0.0f;
                float uprightArea = 0.0f;
                float minUp = 1e30f, maxUp = -1e30f;
                float minR = 1e30f, maxR = -1e30f;
                float minF = 1e30f, maxF = -1e30f;
                const uint32_t end = b.firstVertex + b.vertexCount;
                for (uint32_t vi = b.firstVertex; vi + 2u < end; vi += 3u) {
                    float e0[3], e1[3], e2[3];
                    toEye(clipPos[vi], e0);
                    toEye(clipPos[vi + 1u], e1);
                    toEye(clipPos[vi + 2u], e2);
                    const float* ep[3] = {e0, e1, e2};
                    for (int k = 0; k < 3; ++k) {
                        const float r = ep[k][0] * W_right[0] + ep[k][1] * W_right[1] + ep[k][2] * W_right[2];
                        const float u = ep[k][0] * W_up[0]    + ep[k][1] * W_up[1]    + ep[k][2] * W_up[2];
                        const float f = ep[k][0] * W_fwd[0]   + ep[k][1] * W_fwd[1]   + ep[k][2] * W_fwd[2];
                        minR = std::min(minR, r); maxR = std::max(maxR, r);
                        minUp = std::min(minUp, u); maxUp = std::max(maxUp, u);
                        minF = std::min(minF, f); maxF = std::max(maxF, f);
                    }
                    const float d1x = e2[0] - e0[0], d1y = e2[1] - e0[1], d1z = e2[2] - e0[2];
                    const float d2x = e1[0] - e0[0], d2y = e1[1] - e0[1], d2z = e1[2] - e0[2];
                    const float fnx = d1y * d2z - d1z * d2y;
                    const float fny = d1z * d2x - d1x * d2z;
                    const float fnz = d1x * d2y - d1y * d2x;
                    const float a2 = fnx * fnx + fny * fny + fnz * fnz;
                    if (a2 < area2Min) continue;
                    const float triA = std::sqrt(a2);
                    const float tUpDot = std::fabs((fnx * W_up[0] + fny * W_up[1] + fnz * W_up[2]) / triA);
                    totalArea += triA;
                    if (tUpDot < 0.78f) {
                        uprightArea += triA;
                    }
                }
                const float heightSpan = (maxUp > minUp) ? (maxUp - minUp) : 0.0f;
                const float horizSpan = std::sqrt((maxR - minR) * (maxR - minR) + (maxF - minF) * (maxF - minF));
                if (totalArea > 1e-8f && uprightArea >= totalArea * 0.22f && heightSpan >= wP50 * 0.012f) {
                    promote = true;
                } else if (isPokemonDs && b.vertexCount <= 12u && totalArea > 1e-8f &&
                           heightSpan >= wP50 * 0.015f && horizSpan <= sceneSpan * 0.45f) {
                    // Tilted camera-facing character/NPC/following-Pokemon billboard sprite quads.
                    promote = true;
                }
            }
            if (promote) {
                b.isShadowCaster = true;
            }
        }

        // Pass 3: Pack smooth normals in cached RAM, then single contiguous burst copy to WriteCombined
        constexpr uint32_t kDefaultPackedNormal = 0x00810000u; // int8_t{0, 0, -127, 0} little-endian
        packedNormalsScratch_.assign(totalVerts, kDefaultPackedNormal);
        for (const CachedTriNormal& tri : triNormalsScratch_) {
            const float ux = tri.ux, uy = tri.uy, uz = tri.uz;
            for (int k = 0; k < 3; ++k) {
                const uint32_t outIdx = tri.firstVtx + uint32_t(k);
                float ox = ux, oy = uy, oz = uz;
                const FlatNormalSlot* bk = activeSmoothedModels_ ? lookupOnly(tri.key[k]) : nullptr;
                if (bk) {
                    int bestSlot = -1;
                    float bestCos2 = 0.0625f; // 0.25^2
                    float bestCl2 = 0.0f;
                    for (uint8_t c = 0u; c < bk->count; ++c) {
                        const float cl2 = bk->nx[c] * bk->nx[c] + bk->ny[c] * bk->ny[c] + bk->nz[c] * bk->nz[c];
                        if (cl2 > 1e-18f) {
                            const float rawDot = bk->nx[c] * ux + bk->ny[c] * uy + bk->nz[c] * uz;
                            if (rawDot > 0.0f) {
                                const float cos2 = (rawDot * rawDot) / cl2;
                                if (cos2 > bestCos2) {
                                    bestCos2 = cos2;
                                    bestCl2 = cl2;
                                    bestSlot = int(c);
                                }
                            }
                        }
                    }
                    if (bestSlot >= 0) {
                        const float cil = 1.0f / std::sqrt(bestCl2);
                        ox = bk->nx[bestSlot] * cil;
                        oy = bk->ny[bestSlot] * cil;
                        oz = bk->nz[bestSlot] * cil;
                    }
                }
                const uint32_t qx = uint32_t(uint8_t(int8_t(std::clamp(int(std::lround(ox * 127.0f)), -127, 127))));
                const uint32_t qy = uint32_t(uint8_t(int8_t(std::clamp(int(std::lround(oy * 127.0f)), -127, 127))));
                const uint32_t qz = uint32_t(uint8_t(int8_t(std::clamp(int(std::lround(oz * 127.0f)), -127, 127))));
                packedNormalsScratch_[outIdx] = qx | (qy << 8u) | (qz << 16u);
            }
        }

        // Pass 3b: Volumetric cylindrical/spherical normals + grounding byte for flat camera-facing cutout billboards
        if (activeBillboardModels_ && dstVerts && !billboardSpans_.empty()) {
            const float maxBbSpan = sceneSpan * 0.48f;
            for (const BillboardPolySpan& sp : billboardSpans_) {
                if (sp.vtxCount < 3u || sp.vtxCount > 12u || sp.firstVtx + sp.vtxCount > totalVerts) continue;
                float e0[3], e1[3], e2[3];
                toEye(clipPos[sp.firstVtx], e0);
                toEye(clipPos[sp.firstVtx + 1u], e1);
                toEye(clipPos[sp.firstVtx + 2u], e2);
                const float d1x = e2[0] - e0[0], d1y = e2[1] - e0[1], d1z = e2[2] - e0[2];
                const float d2x = e1[0] - e0[0], d2y = e1[1] - e0[1], d2z = e1[2] - e0[2];
                float fnx = d1y * d2z - d1z * d2y;
                float fny = d1z * d2x - d1x * d2z;
                float fnz = d1x * d2y - d1y * d2x;
                const float fnLen = std::sqrt(fnx * fnx + fny * fny + fnz * fnz);
                if (fnLen < 1e-6f) continue;
                fnx /= fnLen; fny /= fnLen; fnz /= fnLen;

                float cx = 0.0f, cy = 0.0f, cz = 0.0f;
                for (uint32_t k = 0u; k < sp.vtxCount; ++k) {
                    float ev[3];
                    toEye(clipPos[sp.firstVtx + k], ev);
                    cx += ev[0]; cy += ev[1]; cz += ev[2];
                }
                const float invN = 1.0f / float(sp.vtxCount);
                cx *= invN; cy *= invN; cz *= invN;
                const float cLen = std::sqrt(cx * cx + cy * cy + cz * cz);
                if (cLen < 1e-5f) continue;
                const float vx = -cx / cLen, vy = -cy / cLen, vz = -cz / cLen;
                if (fnx * vx + fny * vy + fnz * vz < 0.0f) {
                    fnx = -fnx; fny = -fny; fnz = -fnz;
                }
                // Verify upright, camera-facing, localized billboard sprite/foliage quad
                const float maxBbUpDot = isPokemonDs ? 0.80f : 0.45f;
                if (std::fabs(fnx * W_up[0] + fny * W_up[1] + fnz * W_up[2]) >= maxBbUpDot) continue;
                if (fnx * vx + fny * vy + fnz * vz <= 0.50f) continue;

                float brx = W_up[1] * fnz - W_up[2] * fny;
                float bry = W_up[2] * fnx - W_up[0] * fnz;
                float brz = W_up[0] * fny - W_up[1] * fnx;
                const float brLen = std::sqrt(brx * brx + bry * bry + brz * brz);
                if (brLen < 1e-5f) continue;
                brx /= brLen; bry /= brLen; brz /= brLen;

                float minU = 1e30f, maxU = -1e30f, minV = 1e30f, maxV = -1e30f;
                for (uint32_t k = 0u; k < sp.vtxCount; ++k) {
                    float ev[3];
                    toEye(clipPos[sp.firstVtx + k], ev);
                    const float rx = ev[0] - cx, ry = ev[1] - cy, rz = ev[2] - cz;
                    const float uC = rx * brx + ry * bry + rz * brz;
                    const float vC = rx * W_up[0] + ry * W_up[1] + rz * W_up[2];
                    minU = std::min(minU, uC); maxU = std::max(maxU, uC);
                    minV = std::min(minV, vC); maxV = std::max(maxV, vC);
                }
                const float uSpan = maxU - minU;
                const float vSpan = maxV - minV;
                if (uSpan <= 1e-4f || vSpan <= 1e-4f || std::max(uSpan, vSpan) >= maxBbSpan) continue;
                if (isPokemonDs && vSpan < wP50 * 0.015f) continue;

                const uint32_t bbFlags = sp.basePolyFlags | (1u << 22u);
                for (uint32_t k = 0u; k < sp.vtxCount; ++k) {
                    const uint32_t vi = sp.firstVtx + k;
                    float ev[3];
                    toEye(clipPos[vi], ev);
                    const float rx = ev[0] - cx, ry = ev[1] - cy, rz = ev[2] - cz;
                    const float uC = rx * brx + ry * bry + rz * brz;
                    const float vC = rx * W_up[0] + ry * W_up[1] + rz * W_up[2];
                    const float uNorm = std::clamp(2.0f * (uC - minU) / uSpan - 1.0f, -1.0f, 1.0f);
                    const float vNorm = std::clamp((vC - minV) / vSpan, 0.0f, 1.0f);
                    float nx = fnx * 0.62f + brx * (uNorm * 0.68f) + W_up[0] * ((vNorm - 0.35f) * 0.42f);
                    float ny = fny * 0.62f + bry * (uNorm * 0.68f) + W_up[1] * ((vNorm - 0.35f) * 0.42f);
                    float nz = fnz * 0.62f + brz * (uNorm * 0.68f) + W_up[2] * ((vNorm - 0.35f) * 0.42f);
                    const float nLen = std::sqrt(nx * nx + ny * ny + nz * nz);
                    if (nLen > 1e-5f) {
                        nx /= nLen; ny /= nLen; nz /= nLen;
                    }
                    const uint32_t qx = uint32_t(uint8_t(int8_t(std::clamp(int(std::lround(nx * 127.0f)), -127, 127))));
                    const uint32_t qy = uint32_t(uint8_t(int8_t(std::clamp(int(std::lround(ny * 127.0f)), -127, 127))));
                    const uint32_t qz = uint32_t(uint8_t(int8_t(std::clamp(int(std::lround(nz * 127.0f)), -127, 127))));
                    const uint32_t qw = uint32_t(uint8_t(int8_t(std::clamp(int(std::lround(vNorm * 127.0f)), 0, 127))));
                    packedNormalsScratch_[vi] = qx | (qy << 8u) | (qz << 16u) | (qw << 24u);
                    dstVerts[vi].polyFlags = bbFlags;
                }
                if (activeSunShadows_ && sp.batchIdx < batches_.size() &&
                    batches_[sp.batchIdx].isTranslucentCaster) {
                    batches_[sp.batchIdx].isShadowCaster = true;
                }
            }
        }
        std::memcpy(nBuf.contents, packedNormalsScratch_.data(), totalVerts * sizeof(uint32_t));

        // Pass 4: Build theme-calibrated texel-snapped orthographic Sun VP matrix (1536x1536/2048x2048, scale-invariant)
        ThemeLightingSpec ts = GetThemeLightingSpec(activeVisualTheme_);
        if (isDqmJoker || isZeldaDs || isPokemonDs || isRaymanDs) {
            // Harmonized full-3D lighting for DQM Joker, Zelda DS, Pokemon DS & Rayman DS:
            // crisp 2048px shadows and sculpted shading anchored to the true ground plane.
            ts.shadowStrength = isZeldaDs ? 0.84f : (isPokemonDs ? 0.82f : (isRaymanDs ? 0.78f : 0.72f));
            ts.shadowTint[0] = isZeldaDs ? 0.28f : (isPokemonDs ? 0.29f : (isRaymanDs ? 0.30f : 0.42f));
            ts.shadowTint[1] = isZeldaDs ? 0.33f : (isPokemonDs ? 0.34f : (isRaymanDs ? 0.35f : 0.46f));
            ts.shadowTint[2] = isZeldaDs ? 0.45f : (isPokemonDs ? 0.46f : (isRaymanDs ? 0.48f : 0.56f));
            ts.backFloor = isRaymanDs ? 0.80f : 0.84f;
            ts.sunLift = isRaymanDs ? 0.06f : 0.05f;
            ts.rimStrength = isPokemonDs ? 0.22f : 0.24f;
            ts.smoothNormalStrength = isRaymanDs ? 0.34f : 0.28f;
            ts.normalBiasScale = isRaymanDs ? 1.10f : 1.15f;
            if (isZeldaDs) {
                // Static island sun in true ground frame (W_right, W_up, W_fwd): ~31.5 deg elevation
                // calibrated for Zelda's steep telephoto top-down camera (wr ~1.10-1.30) so Link,
                // NPCs, monsters, palm trees, pine trees, boulders, and cliffs project rich, unobstructed
                // shadows toward the lower-right across bright green grass, dirt paths, and yellow sand.
                ts.sunR = -0.58f;
                ts.sunU =  0.52f;
                ts.sunF =  0.63f;
            } else if (isPokemonDs) {
                // Static top-down sun in true ground frame (W_right, W_up, W_fwd): ~44 deg elevation
                // from front-upper-left (sunF < 0) so tilted camera-facing character/NPC/Pokemon
                // billboard sprites receive ~85% frontal sun exposure (full grounded silhouettes cast
                // toward the upper-right, never edge-on razor slivers) while houses, trees, signs,
                // windmills, and mailboxes cast crisp 2048px shadows across grass and sandy paths.
                ts.sunR = -0.52f;
                ts.sunU =  0.70f;
                ts.sunF = -0.49f;
            } else if (isRaymanDs) {
                // Static sun in true ground frame (W_right, W_up, W_fwd): ~52 deg elevation from
                // upper-front-left so Rayman's full limbless silhouette (head, hair, torso, hands,
                // shoes), Globox, Murfy, enemies, giant forest trees, branches, and wooden bridges
                // cast continuous, grounded 2048px shadows onto hills, grass, planks, and slide tracks.
                ts.sunR = -0.46f;
                ts.sunU =  0.79f;
                ts.sunF = -0.40f;
            }
        }
        std::memset(&enhUniforms_, 0, sizeof(enhUniforms_));
        float L[3];
        float F[3];
        float R[3];
        float U[3];
        const bool isSuikodenExp =
            (activeGameProfile_ == METAL3D_GAME_PROFILE_SUIKODEN_TIERKREIS) && !has3DGroundFloor_;
        const bool usePlayerMoveShadow = isDqmJoker || isSuikodenExp;
        if (usePlayerMoveShadow) {
            // Movement-aligned dynamic shadow direction for DQM Joker & Suikoden Tierkreis exploration:
            // light stays ahead of the player's travel direction on the ground plane (W_right, W_fwd)
            // so walking forward (+W_fwd) casts the shadow cleanly behind the player (-W_fwd),
            // walking backward (-W_fwd) casts it in front (+W_fwd), and turning left/right/diagonal
            // smoothly glides the shadow opposite to movement. Frozen menus/pauses never rotate shadows.
            uint64_t scenePosHash = 1469598103934665603ull;
            const size_t hashStride = std::max<size_t>(1u, totalVerts / 8u);
            for (size_t vi = 0u; vi < totalVerts; vi += hashStride) {
                const float w = std::max(clipPos[vi].w, 1e-4f);
                const float iw = 1.0f / w;
                const int64_t qx = int64_t(std::llround(clipPos[vi].x * iw * 512.0f));
                const int64_t qy = int64_t(std::llround(clipPos[vi].y * iw * 512.0f));
                const int64_t qw = int64_t(std::llround(w * 256.0f));
                scenePosHash = (scenePosHash ^ uint64_t(qx)) * 1099511628211ull;
                scenePosHash = (scenePosHash ^ uint64_t(qy)) * 1099511628211ull;
                scenePosHash = (scenePosHash ^ uint64_t(qw)) * 1099511628211ull;
            }
            const bool sceneMoved = !hasPrevScenePosHash_ || (scenePosHash != prevScenePosHash_);
            prevScenePosHash_ = scenePosHash;
            hasPrevScenePosHash_ = true;

            const int32_t packedPad = gPlayerPadDir.load(std::memory_order_relaxed);
            const int8_t padX = int8_t(uint8_t(packedPad & 0xFF));
            const int8_t padY = int8_t(uint8_t((packedPad >> 8) & 0xFF));
            if (padX != 0 || padY != 0) {
                if (sceneMoved) {
                    if (playerPadActiveFrames_ < 100u) playerPadActiveFrames_++;
                    if (playerPadActiveFrames_ >= 2u) {
                        constexpr float kPi = 3.14159265f;
                        constexpr float kTwoPi = 6.28318530f;
                        float curAng = std::atan2(playerShadowDirR_, playerShadowDirF_);
                        const float tgtAng = std::atan2(float(padX), float(padY));
                        float diff = tgtAng - curAng;
                        while (diff >  kPi) diff -= kTwoPi;
                        while (diff < -kPi) diff += kTwoPi;
                        if (std::fabs(diff) > 3.12f) {
                            diff = kPi;
                        }
                        curAng += std::clamp(diff * 0.20f, -0.28f, 0.28f);
                        playerShadowDirR_ = std::sin(curAng);
                        playerShadowDirF_ = std::cos(curAng);
                    }
                }
            } else {
                playerPadActiveFrames_ = 0u;
            }

            const float elevSin = isDqmJoker ? 0.72f : 0.64f;
            const float elevCos = std::sqrt(std::max(1.0f - elevSin * elevSin, 0.01f));
            const float lR = elevCos * playerShadowDirR_;
            const float lU = elevSin;
            const float lF = elevCos * playerShadowDirF_;
            const float lRaw[3] = {
                lR * W_right[0] + lU * W_up[0] + lF * W_fwd[0],
                lR * W_right[1] + lU * W_up[1] + lF * W_fwd[1],
                lR * W_right[2] + lU * W_up[2] + lF * W_fwd[2]
            };
            const float lInv = 1.0f / std::sqrt(lRaw[0] * lRaw[0] + lRaw[1] * lRaw[1] + lRaw[2] * lRaw[2]);
            L[0] = lRaw[0] * lInv; L[1] = lRaw[1] * lInv; L[2] = lRaw[2] * lInv;
            F[0] = -L[0]; F[1] = -L[1]; F[2] = -L[2];
            // R = normalize(cross(W_up, F)) — non-singular across all 360 deg since |cross| = elevCos >= 0.69.
            float rx = W_up[1] * F[2] - W_up[2] * F[1];
            float ry = W_up[2] * F[0] - W_up[0] * F[2];
            float rz = W_up[0] * F[1] - W_up[1] * F[0];
            const float rLen = std::sqrt(rx * rx + ry * ry + rz * rz);
            R[0] = (rLen > 1e-5f) ? (rx / rLen) : 1.0f;
            R[1] = (rLen > 1e-5f) ? (ry / rLen) : 0.0f;
            R[2] = (rLen > 1e-5f) ? (rz / rLen) : 0.0f;
            U[0] = F[1] * R[2] - F[2] * R[1];
            U[1] = F[2] * R[0] - F[0] * R[2];
            U[2] = F[0] * R[1] - F[1] * R[0];
        } else if (activeVisualTheme_ == 4u || (activeVisualTheme_ == 3u && !isZeldaDs && !isRaymanDs)) {
            // Static eye-space sun for Suikoden 3D combat & generic Theme 3 (Zelda DS uses
            // ground-frame static sun anchored to the true top-down W_up normal below).
            const float sx = (activeVisualTheme_ == 3u) ? -0.56f : -0.80f;
            const float sy = (activeVisualTheme_ == 3u) ?  0.78f :  0.56f;
            const float sz = (activeVisualTheme_ == 3u) ? -0.28f : -0.22f;
            const float sInv = 1.0f / std::sqrt(sx * sx + sy * sy + sz * sz);
            L[0] = sx * sInv; L[1] = sy * sInv; L[2] = sz * sInv;
            F[0] = -L[0]; F[1] = -L[1]; F[2] = -L[2];
            const float sunUpRef[3] = {0.0f, 0.766f, -0.643f};
            float rx = sunUpRef[1] * F[2] - sunUpRef[2] * F[1];
            float ry = sunUpRef[2] * F[0] - sunUpRef[0] * F[2];
            float rz = sunUpRef[0] * F[1] - sunUpRef[1] * F[0];
            const float rLen = std::sqrt(rx * rx + ry * ry + rz * rz);
            R[0] = (rLen > 1e-5f) ? (rx / rLen) : 1.0f;
            R[1] = (rLen > 1e-5f) ? (ry / rLen) : 0.0f;
            R[2] = (rLen > 1e-5f) ? (rz / rLen) : 0.0f;
            U[0] = F[1] * R[2] - F[2] * R[1];
            U[1] = F[2] * R[0] - F[0] * R[2];
            U[2] = F[0] * R[1] - F[1] * R[0];
        } else {
            const float lRaw[3] = {
                ts.sunR * W_right[0] + ts.sunU * W_up[0] + ts.sunF * W_fwd[0],
                ts.sunR * W_right[1] + ts.sunU * W_up[1] + ts.sunF * W_fwd[1],
                ts.sunR * W_right[2] + ts.sunU * W_up[2] + ts.sunF * W_fwd[2]
            };
            const float lInv = 1.0f / std::sqrt(lRaw[0] * lRaw[0] + lRaw[1] * lRaw[1] + lRaw[2] * lRaw[2]);
            L[0] = lRaw[0] * lInv; L[1] = lRaw[1] * lInv; L[2] = lRaw[2] * lInv;
            F[0] = -L[0]; F[1] = -L[1]; F[2] = -L[2];
            // R = normalize(cross(W_up, F))
            float rx = W_up[1] * F[2] - W_up[2] * F[1];
            float ry = W_up[2] * F[0] - W_up[0] * F[2];
            float rz = W_up[0] * F[1] - W_up[1] * F[0];
            const float rLen = std::sqrt(rx * rx + ry * ry + rz * rz);
            R[0] = (rLen > 1e-5f) ? (rx / rLen) : 1.0f;
            R[1] = (rLen > 1e-5f) ? (ry / rLen) : 0.0f;
            R[2] = (rLen > 1e-5f) ? (rz / rLen) : 0.0f;
            // U = cross(F, R)
            U[0] = F[1] * R[2] - F[2] * R[1];
            U[1] = F[2] * R[0] - F[0] * R[2];
            U[2] = F[0] * R[1] - F[1] * R[0];
        }

        size_t finalCasterVerts = 0u;
        for (const DrawBatch& b : batches_) {
            if (b.isShadowCaster && !b.wireframe) {
                finalCasterVerts += b.vertexCount;
            }
        }

        const float minDepthRatio =
            ((activeVisualTheme_ == 4u || isZeldaDs || isRaymanDs) && finalCasterVerts >= 24u)
                ? (!has3DGroundFloor_ ? 1.0008f : 1.004f)
                : 1.015f;
        hasSunShadowThisFrame_ =
            activeSunShadows_ && !indoorSunlessActive_ && (finalCasterVerts >= 3u) &&
            (useOrthoEye ? (finalCasterVerts >= 24u) : (wP92 > wP05 * minDepthRatio));
        const uint32_t sunMapSz = ActiveSunShadowMapSize();
        bool isRpg3DEnvScene = false;
        bool isDqm3DWorld = (activeVisualTheme_ == 4u) && isDqmJoker && has3DGroundFloor_;
        bool didClassifyActors = false;
        auto classifyActorsForFrame = [&]() {
            if (didClassifyActors || !dstVerts) return;
            didClassifyActors = true;
            for (DrawBatch& b : batches_) {
                b.isActorEntity = false;
            }
            if (isPokemonDs || isRaymanDs) {
                // Pokemon DS billboards have no 3D depth relief for MXAO, and Rayman DS's limbless
                // floating parts + jumping break actor-column MXAO (causing sh=0<->2 flicker and
                // 3.5-4.3 ms/frame GPU overhead). Skip actor MXAO cleanly while keeping full 2048px
                // 5-tap PCF sun shadows, smooth normals, and rim shading continuous on every frame.
                hasActorAoMaskThisFrame_ = false;
                actorAoMaskEmptyThisFrame_ = (activeAoMode_ > 0u);
                return;
            }
            if (activeVisualTheme_ == 4u && !has3DGroundFloor_) {
                // Case A: Pre-rendered 2D RPG exploration (e.g. Suikoden Tierkreis towns/dungeons):
                // every non-backdrop, non-shadow, non-blob 3D mesh is a character or NPC.
                for (DrawBatch& b : batches_) {
                    if (b.wireframe || b.isShadow || b.isBackdropTile ||
                        b.blobShadowCandidate || b.suppressBlobShadow ||
                        (b.isTranslucent && !b.depthWrite) || b.vertexCount < 3u) {
                        continue;
                    }
                    b.isActorEntity = true;
                    const uint32_t end = b.firstVertex + b.vertexCount;
                    for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                        dstVerts[vi].polyFlags |= (1u << 24u);
                    }
                }
            } else if (isRpg3DEnvScene) {
                // Case B: 3D RPG combat arena (Suikoden Tierkreis battles):
                // surviving caster batches after floor/wall/ceiling stripping are party members & monsters.
                for (DrawBatch& b : batches_) {
                    if (!b.isShadowCaster || b.wireframe || b.isShadow || b.isBackdropTile ||
                        b.blobShadowCandidate || b.suppressBlobShadow ||
                        (b.isTranslucent && !b.depthWrite) || b.vertexCount < 3u) {
                        continue;
                    }
                    bool anyTagged = false;
                    const uint32_t end = b.firstVertex + b.vertexCount;
                    for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                        if (((dstVerts[vi].polyFlags >> 19u) & 1u) != 0u) continue;
                        dstVerts[vi].polyFlags |= (1u << 24u);
                        anyTagged = true;
                    }
                    b.isActorEntity = anyTagged;
                }
            } else {
                // Case C: Full continuous 3D worlds (DQM Joker, Animal Crossing, 3D Adventure, Racing):
                // build tight vertical Actor Columns from per-actor shadow blobs and spatially clustered
                // DS hardware shadow volumes (POLYGON_MODE_SHADOW), then assemble complete character/NPC/monster
                // meshes via distance- & depth-ratio-invariant world-space filters + 2-pass connected-limb expansion.
                // IMPORTANT: sceneSpan (= wP92 - wP05) collapses to ~0.15*wP50 when facing a flat wall
                // (e.g. DQM Joker office bookcases/doors, wr=1.08..1.55), while eye-space coordinates span
                // ~2.67*wP50 horizontally. Always anchor world-space scale to refScale >= 1.60*wP50!
                const float refScale = std::max(sceneSpan, wP50 * 1.60f);
                const bool strictActorOnly = isDqm3DWorld || (activeVisualTheme_ == 3u);
                struct ActorCol {
                    float minR, maxR;
                    float minUp, maxUp;
                    float minF, maxF;
                    float minNx, maxNx;
                    float minNy, maxNy;
                    float minW, maxW;
                    float cR, cF, rHoriz, wMid;
                };
                std::vector<ActorCol> cols;
                cols.reserve(24u);

                auto addColumnFromBatch = [&](const DrawBatch& b) {
                    if (b.vertexCount < 3u) return;
                    ActorCol c{1e30f, -1e30f, 1e30f, -1e30f, 1e30f, -1e30f,
                               1e30f, -1e30f, 1e30f, -1e30f, 1e30f, -1e30f,
                               0.0f, 0.0f, 0.0f, 0.0f};
                    const uint32_t end = b.firstVertex + b.vertexCount;
                    for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                        const float w = std::max(clipPos[vi].w, 1e-4f);
                        const float iw = 1.0f / w;
                        const float nx = clipPos[vi].x * iw;
                        const float ny = clipPos[vi].y * iw;
                        c.minNx = std::min(c.minNx, nx); c.maxNx = std::max(c.maxNx, nx);
                        c.minNy = std::min(c.minNy, ny); c.maxNy = std::max(c.maxNy, ny);
                        c.minW = std::min(c.minW, w); c.maxW = std::max(c.maxW, w);
                        float ev[3];
                        toEye(clipPos[vi], ev);
                        const float r = ev[0] * W_right[0] + ev[1] * W_right[1] + ev[2] * W_right[2];
                        const float u = ev[0] * W_up[0]    + ev[1] * W_up[1]    + ev[2] * W_up[2];
                        const float f = ev[0] * W_fwd[0]   + ev[1] * W_fwd[1]   + ev[2] * W_fwd[2];
                        c.minR = std::min(c.minR, r); c.maxR = std::max(c.maxR, r);
                        c.minUp = std::min(c.minUp, u); c.maxUp = std::max(c.maxUp, u);
                        c.minF = std::min(c.minF, f); c.maxF = std::max(c.maxF, f);
                    }
                    const float ndcDx = c.maxNx - c.minNx;
                    const float ndcDy = c.maxNy - c.minNy;
                    const float ndcDiag = std::sqrt(ndcDx * ndcDx + ndcDy * ndcDy);
                    const float dR = c.maxR - c.minR;
                    const float dF = c.maxF - c.minF;
                    const float horizSpan = std::sqrt(dR * dR + dF * dF);
                    c.wMid = 0.5f * (c.minW + c.maxW);
                    const float colRef = std::max(refScale, c.wMid * 1.60f);
                    if (horizSpan > colRef * 0.45f || ndcDiag > 1.75f) return;
                    c.cR = 0.5f * (c.minR + c.maxR);
                    c.cF = 0.5f * (c.minF + c.maxF);
                    c.rHoriz = strictActorOnly
                        ? std::max(0.5f * horizSpan, std::max(c.wMid * 0.065f, refScale * 0.012f))
                        : std::max(0.5f * horizSpan, std::max(c.wMid * 0.11f, refScale * 0.022f));
                    cols.push_back(c);
                };

                // Tight spatial clustering for POLYGON_MODE_SHADOW volumes so nearby actors stay separate.
                std::vector<ActorCol> svClusters;
                svClusters.reserve(24u);
                const float svMergePad = std::max(wP50 * 0.018f, refScale * 0.006f);
                for (const DrawBatch& b : batches_) {
                    if (b.blobShadowCandidate) {
                        addColumnFromBatch(b);
                    } else if (b.isShadow && b.polyID != 0u && b.vertexCount >= 3u && (b.vertexCount % 3u) == 0u) {
                        const uint32_t end = b.firstVertex + b.vertexCount;
                        for (uint32_t vi = b.firstVertex; vi + 2u < end; vi += 3u) {
                            float tMinR = 1e30f, tMaxR = -1e30f;
                            float tMinUp = 1e30f, tMaxUp = -1e30f;
                            float tMinF = 1e30f, tMaxF = -1e30f;
                            float tMinNx = 1e30f, tMaxNx = -1e30f;
                            float tMinNy = 1e30f, tMaxNy = -1e30f;
                            float tMinW = 1e30f, tMaxW = -1e30f;
                            for (uint32_t k = 0u; k < 3u; ++k) {
                                const uint32_t idx = vi + k;
                                const float w = std::max(clipPos[idx].w, 1e-4f);
                                const float iw = 1.0f / w;
                                const float nx = clipPos[idx].x * iw;
                                const float ny = clipPos[idx].y * iw;
                                tMinNx = std::min(tMinNx, nx); tMaxNx = std::max(tMaxNx, nx);
                                tMinNy = std::min(tMinNy, ny); tMaxNy = std::max(tMaxNy, ny);
                                tMinW = std::min(tMinW, w); tMaxW = std::max(tMaxW, w);
                                float ev[3];
                                toEye(clipPos[idx], ev);
                                const float r = ev[0] * W_right[0] + ev[1] * W_right[1] + ev[2] * W_right[2];
                                const float u = ev[0] * W_up[0]    + ev[1] * W_up[1]    + ev[2] * W_up[2];
                                const float f = ev[0] * W_fwd[0]   + ev[1] * W_fwd[1]   + ev[2] * W_fwd[2];
                                tMinR = std::min(tMinR, r); tMaxR = std::max(tMaxR, r);
                                tMinUp = std::min(tMinUp, u); tMaxUp = std::max(tMaxUp, u);
                                tMinF = std::min(tMinF, f); tMaxF = std::max(tMaxF, f);
                            }
                            int hitIdx = -1;
                            for (size_t ci = 0u; ci < svClusters.size(); ++ci) {
                                const ActorCol& cl = svClusters[ci];
                                if (tMaxR >= cl.minR - svMergePad && tMinR <= cl.maxR + svMergePad &&
                                    tMaxF >= cl.minF - svMergePad && tMinF <= cl.maxF + svMergePad &&
                                    tMaxUp >= cl.minUp - svMergePad * 1.5f && tMinUp <= cl.maxUp + svMergePad * 1.5f) {
                                    hitIdx = int(ci);
                                    break;
                                }
                            }
                            if (hitIdx >= 0) {
                                ActorCol& cl = svClusters[size_t(hitIdx)];
                                cl.minR = std::min(cl.minR, tMinR); cl.maxR = std::max(cl.maxR, tMaxR);
                                cl.minUp = std::min(cl.minUp, tMinUp); cl.maxUp = std::max(cl.maxUp, tMaxUp);
                                cl.minF = std::min(cl.minF, tMinF); cl.maxF = std::max(cl.maxF, tMaxF);
                                cl.minNx = std::min(cl.minNx, tMinNx); cl.maxNx = std::max(cl.maxNx, tMaxNx);
                                cl.minNy = std::min(cl.minNy, tMinNy); cl.maxNy = std::max(cl.maxNy, tMaxNy);
                                cl.minW = std::min(cl.minW, tMinW); cl.maxW = std::max(cl.maxW, tMaxW);
                            } else if (svClusters.size() < 64u) {
                                svClusters.push_back({tMinR, tMaxR, tMinUp, tMaxUp, tMinF, tMaxF,
                                                      tMinNx, tMaxNx, tMinNy, tMaxNy, tMinW, tMaxW,
                                                      0.0f, 0.0f, 0.0f, 0.0f});
                            }
                        }
                    }
                }
                for (size_t i = 0u; i < svClusters.size(); ++i) {
                    for (size_t j = i + 1u; j < svClusters.size(); ) {
                        ActorCol& a = svClusters[i];
                        const ActorCol& b = svClusters[j];
                        if (b.maxR >= a.minR - svMergePad && b.minR <= a.maxR + svMergePad &&
                            b.maxF >= a.minF - svMergePad && b.minF <= a.maxF + svMergePad &&
                            b.maxUp >= a.minUp - svMergePad * 1.5f && b.minUp <= a.maxUp + svMergePad * 1.5f) {
                            a.minR = std::min(a.minR, b.minR); a.maxR = std::max(a.maxR, b.maxR);
                            a.minUp = std::min(a.minUp, b.minUp); a.maxUp = std::max(a.maxUp, b.maxUp);
                            a.minF = std::min(a.minF, b.minF); a.maxF = std::max(a.maxF, b.maxF);
                            a.minNx = std::min(a.minNx, b.minNx); a.maxNx = std::max(a.maxNx, b.maxNx);
                            a.minNy = std::min(a.minNy, b.minNy); a.maxNy = std::max(a.maxNy, b.maxNy);
                            a.minW = std::min(a.minW, b.minW); a.maxW = std::max(a.maxW, b.maxW);
                            svClusters.erase(svClusters.begin() + ptrdiff_t(j));
                        } else {
                            ++j;
                        }
                    }
                }
                for (ActorCol& cl : svClusters) {
                    const float ndcDx = cl.maxNx - cl.minNx;
                    const float ndcDy = cl.maxNy - cl.minNy;
                    const float ndcDiag = std::sqrt(ndcDx * ndcDx + ndcDy * ndcDy);
                    const float dR = cl.maxR - cl.minR;
                    const float dF = cl.maxF - cl.minF;
                    const float horizSpan = std::sqrt(dR * dR + dF * dF);
                    cl.wMid = 0.5f * (cl.minW + cl.maxW);
                    const float colRef = std::max(refScale, cl.wMid * 1.60f);
                    if (horizSpan > colRef * 0.45f || ndcDiag > 1.75f) continue;
                    cl.cR = 0.5f * (cl.minR + cl.maxR);
                    cl.cF = 0.5f * (cl.minF + cl.maxF);
                    cl.rHoriz = strictActorOnly
                        ? std::max(0.5f * horizSpan, std::max(cl.wMid * 0.065f, refScale * 0.012f))
                        : std::max(0.5f * horizSpan, std::max(cl.wMid * 0.11f, refScale * 0.022f));
                    cols.push_back(cl);
                }

                struct ActorBatchMeta {
                    bool eligible = false;
                    float minR = 1e30f, maxR = -1e30f;
                    float minUp = 1e30f, maxUp = -1e30f;
                    float minF = 1e30f, maxF = -1e30f;
                    float minW = 1e30f;
                    float minNdcX = 1e30f;
                    float maxNdcX = -1e30f;
                    float minNdcY = 1e30f;
                    float maxNdcY = -1e30f;
                    float horizSpan = 0.0f;
                    float heightSpan = 0.0f;
                    float batchSpan = 0.0f;
                    float maxTriEdgeWorld = 0.0f;
                    float avgTriNdcArea = 0.0f;
                    float floorFrac = 0.0f;
                    float ceilFrac = 0.0f;
                    float vertFrac = 0.0f;
                    uint32_t totalTris = 0u;
                };
                std::vector<ActorBatchMeta> bMeta(batches_.size());

                for (size_t bi = 0u; bi < batches_.size(); ++bi) {
                    const DrawBatch& b = batches_[bi];
                    if (b.wireframe || b.isShadow || b.isBackdropTile ||
                        b.blobShadowCandidate || b.suppressBlobShadow ||
                        (b.isTranslucent && !b.depthWrite) || b.vertexCount < 3u ||
                        (b.vertexCount % 3u) != 0u) {
                        continue;
                    }
                    ActorBatchMeta& m = bMeta[bi];
                    const uint32_t end = b.firstVertex + b.vertexCount;
                    uint32_t floorTris = 0u;
                    uint32_t ceilTris = 0u;
                    uint32_t vertTris = 0u;
                    float maxTriEdge2 = 0.0f;
                    float sumTriNdcArea = 0.0f;

                    for (uint32_t vi = b.firstVertex; vi + 2u < end; vi += 3u) {
                        if (((dstVerts[vi].polyFlags >> 19u) & 1u) != 0u) continue;
                        m.totalTris++;
                        float e0[3], e1[3], e2[3];
                        toEye(clipPos[vi], e0);
                        toEye(clipPos[vi + 1u], e1);
                        toEye(clipPos[vi + 2u], e2);
                        const float* ep[3] = {e0, e1, e2};
                        for (int k = 0; k < 3; ++k) {
                            const float r = ep[k][0] * W_right[0] + ep[k][1] * W_right[1] + ep[k][2] * W_right[2];
                            const float u = ep[k][0] * W_up[0]    + ep[k][1] * W_up[1]    + ep[k][2] * W_up[2];
                            const float f = ep[k][0] * W_fwd[0]   + ep[k][1] * W_fwd[1]   + ep[k][2] * W_fwd[2];
                            m.minR = std::min(m.minR, r); m.maxR = std::max(m.maxR, r);
                            m.minUp = std::min(m.minUp, u); m.maxUp = std::max(m.maxUp, u);
                            m.minF = std::min(m.minF, f); m.maxF = std::max(m.maxF, f);
                        }
                        const float e01 = (e1[0] - e0[0]) * (e1[0] - e0[0]) + (e1[1] - e0[1]) * (e1[1] - e0[1]) + (e1[2] - e0[2]) * (e1[2] - e0[2]);
                        const float e12 = (e2[0] - e1[0]) * (e2[0] - e1[0]) + (e2[1] - e1[1]) * (e2[1] - e1[1]) + (e2[2] - e1[2]) * (e2[2] - e1[2]);
                        const float e20 = (e0[0] - e2[0]) * (e0[0] - e2[0]) + (e0[1] - e2[1]) * (e0[1] - e2[1]) + (e0[2] - e2[2]) * (e0[2] - e2[2]);
                        maxTriEdge2 = std::max(maxTriEdge2, std::max(e01, std::max(e12, e20)));

                        const float w0 = std::max(clipPos[vi].w, 1e-4f);
                        const float w1 = std::max(clipPos[vi + 1u].w, 1e-4f);
                        const float w2 = std::max(clipPos[vi + 2u].w, 1e-4f);
                        m.minW = std::min(m.minW, std::min(w0, std::min(w1, w2)));
                        const float nx0 = clipPos[vi].x / w0, ny0 = clipPos[vi].y / w0;
                        const float nx1 = clipPos[vi + 1u].x / w1, ny1 = clipPos[vi + 1u].y / w1;
                        const float nx2 = clipPos[vi + 2u].x / w2, ny2 = clipPos[vi + 2u].y / w2;
                        m.minNdcX = std::min(m.minNdcX, std::min(nx0, std::min(nx1, nx2)));
                        m.maxNdcX = std::max(m.maxNdcX, std::max(nx0, std::max(nx1, nx2)));
                        m.minNdcY = std::min(m.minNdcY, std::min(ny0, std::min(ny1, ny2)));
                        m.maxNdcY = std::max(m.maxNdcY, std::max(ny0, std::max(ny1, ny2)));
                        sumTriNdcArea += 0.5f * std::fabs((nx1 - nx0) * (ny2 - ny0) - (nx2 - nx0) * (ny1 - ny0));

                        const float d1x = e2[0] - e0[0], d1y = e2[1] - e0[1], d1z = e2[2] - e0[2];
                        const float d2x = e1[0] - e0[0], d2y = e1[1] - e0[1], d2z = e1[2] - e0[2];
                        float fnx = d1y * d2z - d1z * d2y;
                        float fny = d1z * d2x - d1x * d2z;
                        float fnz = d1x * d2y - d1y * d2x;
                        const float area2 = fnx * fnx + fny * fny + fnz * fnz;
                        if (area2 > 1e-12f) {
                            const float triArea = std::sqrt(area2);
                            if (b.cullMode == 1u) {
                                fnx = -fnx; fny = -fny; fnz = -fnz;
                            } else if (b.cullMode == 3u) {
                                const float tcx = (e0[0] + e1[0] + e2[0]) * (1.0f / 3.0f);
                                const float tcy = (e0[1] + e1[1] + e2[1]) * (1.0f / 3.0f);
                                const float tcz = (e0[2] + e1[2] + e2[2]) * (1.0f / 3.0f);
                                if (-(fnx * tcx + fny * tcy + fnz * tcz) < 0.0f) {
                                    fnx = -fnx; fny = -fny; fnz = -fnz;
                                }
                            }
                            const float triUpDot = (fnx * W_up[0] + fny * W_up[1] + fnz * W_up[2]) / triArea;
                            if (triUpDot >= 0.65f) {
                                floorTris++;
                            } else if (triUpDot <= -0.30f) {
                                ceilTris++;
                            } else if (std::fabs(triUpDot) <= 0.25f) {
                                vertTris++;
                            }
                        }
                    }
                    if (m.totalTris == 0u) continue;

                    const float dR = m.maxR - m.minR;
                    const float heightSpan = m.maxUp - m.minUp;
                    const float dF = m.maxF - m.minF;
                    m.horizSpan = std::sqrt(dR * dR + dF * dF);
                    m.heightSpan = heightSpan;
                    m.batchSpan = std::sqrt(dR * dR + heightSpan * heightSpan + dF * dF);
                    m.maxTriEdgeWorld = std::sqrt(maxTriEdge2);
                    m.avgTriNdcArea = sumTriNdcArea / float(m.totalTris);

                    m.floorFrac = float(floorTris) / float(m.totalTris);
                    m.ceilFrac = float(ceilTris) / float(m.totalTris);
                    m.vertFrac = float(vertTris) / float(m.totalTris);
                    const float localRef = std::max(refScale, m.minW * 1.60f);

                    // Distance- & depth-ratio-invariant world-space architecture filters.
                    const bool isFlatFloor =
                        (m.floorFrac >= 0.65f) &&
                        (m.heightSpan <= std::max(m.batchSpan * 0.14f, localRef * 0.015f)) &&
                        (m.horizSpan > localRef * 0.08f);
                    const bool isCeiling =
                        (m.ceilFrac >= 0.50f) &&
                        (m.batchSpan > localRef * 0.22f) &&
                        (m.maxNdcY > 0.35f);
                    const bool isLargeArchTri =
                        (m.maxTriEdgeWorld > localRef * (strictActorOnly ? 0.22f : 0.28f));
                    const bool isHugeWorld = (m.batchSpan > localRef * 0.58f);
                    const bool isElongatedRailingOrPipe =
                        strictActorOnly &&
                        (m.horizSpan > std::max(m.heightSpan * 2.8f, m.minW * 0.34f)) &&
                        (m.heightSpan < m.horizSpan * 0.40f);
                    const bool isFlatWallOrDoor =
                        strictActorOnly &&
                        (m.vertFrac >= 0.80f) && (m.totalTris <= 12u) && (m.avgTriNdcArea > 0.006f);
                    if (isFlatFloor || isCeiling || isLargeArchTri || isHugeWorld ||
                        isElongatedRailingOrPipe || isFlatWallOrDoor) {
                        continue;
                    }
                    m.eligible = true;
                }

                auto batchVertsInsideCylinder = [&](size_t bi, const ActorCol& col, float radH,
                                                    float minUpLim, float maxUpLim, float minFrac) -> bool {
                    const DrawBatch& b = batches_[bi];
                    const uint32_t end = b.firstVertex + b.vertexCount;
                    const float radH2 = radH * radH;
                    uint32_t inside = 0u;
                    uint32_t counted = 0u;
                    for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                        if (((dstVerts[vi].polyFlags >> 19u) & 1u) != 0u) continue;
                        counted++;
                        float ev[3];
                        toEye(clipPos[vi], ev);
                        const float r = ev[0] * W_right[0] + ev[1] * W_right[1] + ev[2] * W_right[2];
                        const float u = ev[0] * W_up[0]    + ev[1] * W_up[1]    + ev[2] * W_up[2];
                        const float f = ev[0] * W_fwd[0]   + ev[1] * W_fwd[1]   + ev[2] * W_fwd[2];
                        const float dr = r - col.cR;
                        const float df = f - col.cF;
                        if ((dr * dr + df * df) <= radH2 && u >= minUpLim && u <= maxUpLim) {
                            inside++;
                        }
                    }
                    return (counted > 0u) && (float(inside) >= float(counted) * minFrac);
                };

                std::vector<int> batchColIdx(batches_.size(), -1);
                if (!cols.empty()) {
                    // Pass 1: Core actor column seeds (feet, legs, torso inside each shadow volume column).
                    for (size_t bi = 0u; bi < batches_.size(); ++bi) {
                        const ActorBatchMeta& m = bMeta[bi];
                        if (!m.eligible) continue;
                        const float bMidR = 0.5f * (m.minR + m.maxR);
                        const float bMidF = 0.5f * (m.minF + m.maxF);
                        const float bHalfRF = 0.5f * m.horizSpan;
                        const float localRef = std::max(refScale, m.minW * 1.60f);
                        int bestCol = -1;
                        float bestDist = 1e30f;
                        for (size_t ci = 0u; ci < cols.size(); ++ci) {
                            const ActorCol& col = cols[ci];
                            const float colScale = strictActorOnly ? col.rHoriz : std::max(col.rHoriz, col.wMid * 0.11f);
                            const float maxH = strictActorOnly
                                ? std::min(std::max(4.6f * colScale, col.wMid * 0.48f), localRef * 0.42f)
                                : std::max(8.5f * colScale, refScale * 0.35f);
                            const float maxV = strictActorOnly
                                ? std::max(10.5f * colScale, std::max(col.wMid * 0.98f, refScale * 0.45f))
                                : std::max(10.5f * colScale, refScale * 0.45f);
                            if (m.horizSpan > maxH || m.heightSpan > maxV) continue;
                            const float hPad = (strictActorOnly ? 1.70f : 2.65f) * colScale;
                            if (m.maxR < col.cR - hPad || m.minR > col.cR + hPad ||
                                m.maxF < col.cF - hPad || m.minF > col.cF + hPad) {
                                continue;
                            }
                            const float minUpLim = col.minUp - (strictActorOnly ? 0.45f : 0.70f) * colScale;
                            const float topUpLim = strictActorOnly
                                ? (col.minUp + std::max(10.0f * colScale, col.wMid * 0.95f))
                                : (col.minUp + 11.0f * colScale);
                            if (m.maxUp < minUpLim ||
                                m.minUp > col.maxUp + (strictActorOnly ? std::max(8.5f * colScale, col.wMid * 0.80f) : 9.0f * colScale) ||
                                m.maxUp > topUpLim) {
                                continue;
                            }
                            const float drC = bMidR - col.cR;
                            const float dfC = bMidF - col.cF;
                            const float distRF = std::sqrt(drC * drC + dfC * dfC);
                            const float maxCentroidDist = strictActorOnly
                                ? (1.55f * colScale)
                                : (2.90f * colScale + 0.50f * bHalfRF);
                            if (distRF <= maxCentroidDist && distRF < bestDist) {
                                if (strictActorOnly &&
                                    !batchVertsInsideCylinder(bi, col, 2.45f * colScale, minUpLim, topUpLim, 0.65f)) {
                                    continue;
                                }
                                bestDist = distRF;
                                bestCol = int(ci);
                            }
                        }
                        batchColIdx[bi] = bestCol;
                    }

                    // Foreground off-screen-feet hero seed: ONLY when no foreground centered actor column
                    // already exists (hero standing close to camera with boots genuinely clipped off the bottom),
                    // preventing foreground railings/barrels/consoles at the screen borders from seeding fake actors.
                    bool hasForegroundCenterCol = false;
                    for (const ActorCol& col : cols) {
                        const float cNx = 0.5f * (col.minNx + col.maxNx);
                        if (col.minW <= wP05 * 2.40f && std::fabs(cNx) < 0.70f) {
                            hasForegroundCenterCol = true;
                            break;
                        }
                    }
                    if (!hasForegroundCenterCol) {
                        for (size_t bi = 0u; bi < batches_.size(); ++bi) {
                            const ActorBatchMeta& m = bMeta[bi];
                            if (!m.eligible || batchColIdx[bi] >= 0) continue;
                            const float localRef = std::max(refScale, m.minW * 1.60f);
                            const float midNx = 0.5f * (m.minNdcX + m.maxNdcX);
                            if (m.totalTris >= 16u &&
                                m.minNdcY < -0.88f &&
                                std::fabs(midNx) < 0.45f &&
                                m.minW <= wP05 * 1.45f &&
                                m.heightSpan >= m.horizSpan * 0.55f &&
                                m.floorFrac < 0.30f && m.ceilFrac < 0.30f &&
                                m.batchSpan <= localRef * 0.34f &&
                                m.maxTriEdgeWorld <= localRef * 0.14f &&
                                m.avgTriNdcArea <= 0.0055f &&
                                cols.size() < 48u) {
                                ActorCol fg{};
                                fg.minR = m.minR; fg.maxR = m.maxR;
                                fg.minUp = m.minUp; fg.maxUp = m.maxUp;
                                fg.minF = m.minF; fg.maxF = m.maxF;
                                fg.minNx = m.minNdcX; fg.maxNx = m.maxNdcX;
                                fg.minNy = m.minNdcY; fg.maxNy = m.maxNdcY;
                                fg.minW = m.minW; fg.maxW = m.minW;
                                fg.wMid = m.minW;
                                fg.cR = 0.5f * (m.minR + m.maxR);
                                fg.cF = 0.5f * (m.minF + m.maxF);
                                fg.rHoriz = strictActorOnly
                                    ? std::max(0.5f * m.horizSpan, std::max(m.minW * 0.075f, refScale * 0.015f))
                                    : std::max(0.5f * m.horizSpan, std::max(m.minW * 0.12f, refScale * 0.025f));
                                batchColIdx[bi] = int(cols.size());
                                cols.push_back(fg);
                            }
                        }
                    }

                    // Pass 2: 2-iteration 3D spatial connected-limb expansion to attach leaning heads,
                    // spiky hair, scarves, capes, outstretched arms, weapons, wings, and monster tails
                    // without ever leaking into nearby floor props, barrels, crates, or railings.
                    std::vector<size_t> matchedIdx;
                    matchedIdx.reserve(batches_.size());
                    for (int iter = 0; iter < 2; ++iter) {
                        matchedIdx.clear();
                        for (size_t bi = 0u; bi < batches_.size(); ++bi) {
                            if (batchColIdx[bi] >= 0) matchedIdx.push_back(bi);
                        }
                        if (matchedIdx.empty()) break;
                        bool expanded = false;
                        for (size_t bi = 0u; bi < batches_.size(); ++bi) {
                            const ActorBatchMeta& m = bMeta[bi];
                            if (!m.eligible || batchColIdx[bi] >= 0) continue;
                            const float localRef = std::max(refScale, m.minW * 1.60f);
                            const float maxLimbSpan = localRef * (strictActorOnly ? 0.28f : 0.32f);
                            const float maxLimbEdge = localRef * (strictActorOnly ? 0.14f : 0.18f);
                            if (m.batchSpan > maxLimbSpan || m.maxTriEdgeWorld > maxLimbEdge) continue;
                            const float bMidR = 0.5f * (m.minR + m.maxR);
                            const float bMidF = 0.5f * (m.minF + m.maxF);
                            for (size_t seedBi : matchedIdx) {
                                const int ci = batchColIdx[seedBi];
                                const ActorCol& col = cols[size_t(ci)];
                                const float colScale = strictActorOnly ? col.rHoriz : std::max(col.rHoriz, col.wMid * 0.11f);
                                const float envH = (strictActorOnly ? 2.85f : 4.6f) * colScale;
                                if (bMidR < col.cR - envH || bMidR > col.cR + envH ||
                                    bMidF < col.cF - envH || bMidF > col.cF + envH) {
                                    continue;
                                }
                                const float minUpLim = col.minUp - (strictActorOnly ? 0.30f : 0.35f) * colScale;
                                const float topUpLim = strictActorOnly
                                    ? (col.minUp + std::max(10.0f * colScale, col.wMid * 0.95f))
                                    : (col.minUp + 12.0f * colScale);
                                if (m.maxUp <= col.minUp + 0.15f * colScale ||
                                    m.minUp < minUpLim ||
                                    m.maxUp > topUpLim) {
                                    continue;
                                }
                                const float drC = bMidR - col.cR;
                                const float dfC = bMidF - col.cF;
                                const float distRF = std::sqrt(drC * drC + dfC * dfC);
                                if (strictActorOnly) {
                                    if (distRF > envH) continue;
                                    // Reject floor-resting props (barrels, crates, consoles, railing posts) outside actor core.
                                    if (distRF > 1.35f * colScale && m.minUp < col.minUp + 0.45f * colScale) {
                                        continue;
                                    }
                                    if (m.horizSpan > std::max(3.8f * colScale, col.wMid * 0.38f)) {
                                        continue;
                                    }
                                } else if (distRF > 2.2f * colScale && m.minUp < col.minUp + 0.45f * colScale) {
                                    continue;
                                }
                                const ActorBatchMeta& s = bMeta[seedBi];
                                const float linkPad = strictActorOnly
                                    ? std::max(std::min(colScale * 0.18f, refScale * 0.012f), colScale * 0.08f)
                                    : std::max(colScale * 0.42f, refScale * 0.010f);
                                if (m.maxR >= s.minR - linkPad && m.minR <= s.maxR + linkPad &&
                                    m.maxUp >= s.minUp - linkPad && m.minUp <= s.maxUp + linkPad &&
                                    m.maxF >= s.minF - linkPad && m.minF <= s.maxF + linkPad) {
                                    if (strictActorOnly &&
                                        !batchVertsInsideCylinder(bi, col, envH, minUpLim, topUpLim, 0.65f)) {
                                        continue;
                                    }
                                    batchColIdx[bi] = ci;
                                    expanded = true;
                                    break;
                                }
                            }
                        }
                        if (!expanded) break;
                    }
                } else {
                    // Close-up cutscene fallback (feet/shadow volume clipped below screen):
                    // match fine foreground multi-triangle character geometry in world space.
                    for (size_t bi = 0u; bi < batches_.size(); ++bi) {
                        const ActorBatchMeta& m = bMeta[bi];
                        if (!m.eligible) continue;
                        const float localRef = std::max(refScale, m.minW * 1.60f);
                        if (m.totalTris >= 12u &&
                            m.batchSpan <= localRef * 0.36f &&
                            m.maxTriEdgeWorld <= localRef * (strictActorOnly ? 0.15f : 0.18f) &&
                            m.minW <= wP50 * 1.25f &&
                            m.avgTriNdcArea <= (strictActorOnly ? 0.0065f : 0.0085f) &&
                            (!strictActorOnly || (m.floorFrac < 0.35f && m.ceilFrac < 0.35f))) {
                            batchColIdx[bi] = 0;
                        }
                    }
                }

                for (size_t bi = 0u; bi < batches_.size(); ++bi) {
                    if (batchColIdx[bi] < 0) continue;
                    DrawBatch& b = batches_[bi];
                    const uint32_t end = b.firstVertex + b.vertexCount;
                    bool anyTagged = false;
                    for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                        if (((dstVerts[vi].polyFlags >> 19u) & 1u) != 0u) continue;
                        dstVerts[vi].polyFlags |= (1u << 24u);
                        anyTagged = true;
                    }
                    b.isActorEntity = anyTagged;
                }
            }
            bool anyActorBatch = false;
            for (const DrawBatch& b : batches_) {
                if (b.isActorEntity) {
                    anyActorBatch = true;
                    break;
                }
            }
            hasActorAoMaskThisFrame_ = (activeAoMode_ > 0u) && anyActorBatch;
            actorAoMaskEmptyThisFrame_ = (activeAoMode_ > 0u) && !anyActorBatch;
        };
        float maxSpan = sceneSpan;
        float texelWorld = maxSpan / float(sunMapSz);
        float racingFocusMaxW = wP50 * 1.5f;
        float combatFloorRecvMaxW = wP50 * 2.35f;
        float raymanFocusMaxW = wP50 * 2.65f;
        if (hasSunShadowThisFrame_) {
            const float focusMaxW = useOrthoEye
                ? (orthoBlobW * 1.50f)
                : ((activeVisualTheme_ == 1u)
                       ? std::min(maxW, std::max(wP05 * 3.6f, wP05 + sceneSpan * 0.14f))
                       : ((activeVisualTheme_ == 4u)
                              ? std::min(maxW, std::max(wP92 * 1.20f, wP50 * 3.0f))
                              : std::min(maxW, std::max(wP92 * 1.35f, wP50 * 4.0f))));
            if (activeVisualTheme_ == 1u) {
                racingFocusMaxW = focusMaxW;
            }

            auto emitGroundPlaneQuad = [&](const float centerEye[3], float halfExtent, uint32_t viewportVal, uint32_t polyFlagsVal = 0u) -> bool {
                if (!dstVerts || !hasZProjFitThisFrame_ || halfExtent <= 1e-4f || vtxWrite + 6u > totalBufVerts) {
                    return false;
                }
                const float minAllowZ = std::max(centerEye[2] * 0.25f, 0.10f);
                float he = halfExtent;
                static constexpr float kSx[4] = {-1.0f, 1.0f, 1.0f, -1.0f};
                static constexpr float kSz[4] = {-1.0f, -1.0f, 1.0f, 1.0f};
                for (int c = 0; c < 4; ++c) {
                    const float dz = kSx[c] * W_right[2] + kSz[c] * W_fwd[2];
                    if (dz < -1e-6f) {
                        he = std::min(he, (minAllowZ - centerEye[2]) / dz);
                    }
                }
                if (he <= 1e-4f) return false;
                CachedClipPos cc[4];
                for (int c = 0; c < 4; ++c) {
                    const float ex = centerEye[0] + he * (kSx[c] * W_right[0] + kSz[c] * W_fwd[0]);
                    const float ey = centerEye[1] + he * (kSx[c] * W_right[1] + kSz[c] * W_fwd[1]);
                    const float ez = centerEye[2] + he * (kSx[c] * W_right[2] + kSz[c] * W_fwd[2]);
                    const float w = 0.5f * ez;
                    if (w <= 1e-3f) return false;
                    const float d = std::clamp(projAlpha + projBeta / w, 0.0f, 1.0f);
                    cc[c] = {ex * 0.75f, ey, (2.0f * d - 1.0f) * w, w};
                }
                static constexpr int kTriIdx[6] = {0, 1, 2, 0, 2, 3};
                const uint32_t firstCatcherVtx = uint32_t(vtxWrite);
                for (int t = 0; t < 6; ++t) {
                    const int ci = kTriIdx[t];
                    Nds3DVertex& mv = dstVerts[vtxWrite++];
                    mv.position[0] = cc[ci].x;
                    mv.position[1] = cc[ci].y;
                    mv.position[2] = cc[ci].z;
                    mv.position[3] = cc[ci].w;
                    mv.texCoord[0] = kSx[ci];
                    mv.texCoord[1] = kSz[ci];
                    mv.colorRgba8 = 0xFFFFFFFFu;
                    mv.polyFlags = polyFlagsVal;
                    shadowCatcherClipPos_.push_back(cc[ci]);
                }
                shadowCatcherBatches_.push_back({firstCatcherVtx, 6u, viewportVal});
                return true;
            };

            auto packFootDepthBits = [](float clipZ, float clipW) -> uint32_t {
                const float d = std::clamp(0.5f * (clipZ / std::max(clipW, 1e-4f) + 1.0f), 0.001f, 0.9999f);
                uint32_t bits = 0u;
                std::memcpy(&bits, &d, sizeof(uint32_t));
                return bits;
            };

            auto emitOrthoGroundPlaneQuad = [&](const float centerEye[3], float halfExtent, uint32_t viewportVal) -> bool {
                if (!dstVerts || !useOrthoEye || orthoZScale <= 1e-4f || halfExtent <= 1e-4f || vtxWrite + 6u > totalBufVerts) {
                    return false;
                }
                static constexpr float kSx[4] = {-1.0f, 1.0f, 1.0f, -1.0f};
                static constexpr float kSz[4] = {-1.0f, -1.0f, 1.0f, 1.0f};
                CachedClipPos cc[4];
                for (int c = 0; c < 4; ++c) {
                    const float ex = centerEye[0] + halfExtent * (kSx[c] * W_right[0] + kSz[c] * W_fwd[0]);
                    const float ey = centerEye[1] + halfExtent * (kSx[c] * W_right[1] + kSz[c] * W_fwd[1]);
                    const float ez = centerEye[2] + halfExtent * (kSx[c] * W_right[2] + kSz[c] * W_fwd[2]);
                    cc[c] = {ex * 0.75f * orthoBlobW,
                             ey * orthoBlobW,
                             ((ez - 2.0f) / orthoZScale + orthoZCenter) * orthoBlobW,
                             orthoBlobW};
                }
                const float footClipZ = ((centerEye[2] - 2.0f) / orthoZScale + orthoZCenter) * orthoBlobW;
                const uint32_t footBits = packFootDepthBits(footClipZ, orthoBlobW);
                static constexpr int kTriIdx[6] = {0, 1, 2, 0, 2, 3};
                const uint32_t firstCatcherVtx = uint32_t(vtxWrite);
                for (int t = 0; t < 6; ++t) {
                    const int ci = kTriIdx[t];
                    Nds3DVertex& mv = dstVerts[vtxWrite++];
                    mv.position[0] = cc[ci].x;
                    mv.position[1] = cc[ci].y;
                    mv.position[2] = cc[ci].z;
                    mv.position[3] = cc[ci].w;
                    mv.texCoord[0] = kSx[ci];
                    mv.texCoord[1] = kSz[ci];
                    mv.colorRgba8 = 0xFFFFFFFFu;
                    mv.polyFlags = footBits;
                    shadowCatcherClipPos_.push_back(cc[ci]);
                }
                shadowCatcherBatches_.push_back({firstCatcherVtx, 6u, viewportVal});
                return true;
            };

            useClearImageShadowCatcher_ =
                hasSunShadowThisFrame_ && useClearImage_ && clearImageHasFloorDepth_ &&
                (activeVisualTheme_ == 2u || activeVisualTheme_ == 3u || activeVisualTheme_ == 4u) &&
                (uniforms_.useWBuffer != 0u || hasZProjFitThisFrame_);

            auto hasLocal3DFloorUnderBlob = [&](float mNdcX, float mNdcY, const float mEye[3], float blobDiag, float customUpTol = -1.0f) -> bool {
                if (!has3DGroundFloor_) return false;
                const float mUp = mEye[0] * W_up[0] + mEye[1] * W_up[1] + mEye[2] * W_up[2];
                const float upTol = (customUpTol >= 0.0f) ? customUpTol : std::max(blobDiag * 1.15f, wP50 * 0.14f);
                const float ndcPad = 0.04f;
                for (const GroundTriNdc& gt : groundTrisScratch_) {
                    if (mNdcX < gt.minX - ndcPad || mNdcX > gt.maxX + ndcPad ||
                        mNdcY < gt.minY - ndcPad || mNdcY > gt.maxY + ndcPad) {
                        continue;
                    }
                    const float tUpDot = gt.ux * W_up[0] + gt.uy * W_up[1] + gt.uz * W_up[2];
                    if (tUpDot < 0.50f) continue;
                    const float u0 = gt.e0[0] * W_up[0] + gt.e0[1] * W_up[1] + gt.e0[2] * W_up[2];
                    const float u1 = gt.e1[0] * W_up[0] + gt.e1[1] * W_up[1] + gt.e1[2] * W_up[2];
                    const float u2 = gt.e2[0] * W_up[0] + gt.e2[1] * W_up[1] + gt.e2[2] * W_up[2];
                    const float triMinUp = std::min(u0, std::min(u1, u2));
                    const float triMaxUp = std::max(u0, std::max(u1, u2));
                    if (mUp >= triMinUp - upTol && mUp <= triMaxUp + upTol) {
                        return true;
                    }
                }
                return false;
            };

            const bool isTheme4Exp = (activeVisualTheme_ == 4u && !has3DGroundFloor_);
            const bool isTheme4Combat = (activeVisualTheme_ == 4u && has3DGroundFloor_);
            if (activeVisualTheme_ == 2u || activeVisualTheme_ == 3u || activeVisualTheme_ == 4u) {
                for (DrawBatch& b : batches_) {
                    if (!b.blobShadowCandidate || b.vertexCount < 3u) continue;
                    float bnx = 0.0f, bny = 0.0f, bnz = 0.0f;
                    float minEx = 1e30f, maxEx = -1e30f;
                    float minEy = 1e30f, maxEy = -1e30f;
                    float minEz = 1e30f, maxEz = -1e30f;
                    float minNx = 1e30f, maxNx = -1e30f;
                    float minNy = 1e30f, maxNy = -1e30f;
                    const uint32_t end = b.firstVertex + b.vertexCount;
                    for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                        float ev[3];
                        toEye(clipPos[vi], ev);
                        minEx = std::min(minEx, ev[0]); maxEx = std::max(maxEx, ev[0]);
                        minEy = std::min(minEy, ev[1]); maxEy = std::max(maxEy, ev[1]);
                        minEz = std::min(minEz, ev[2]); maxEz = std::max(maxEz, ev[2]);
                        const float iw = 1.0f / std::max(clipPos[vi].w, 1e-4f);
                        minNx = std::min(minNx, clipPos[vi].x * iw);
                        maxNx = std::max(maxNx, clipPos[vi].x * iw);
                        minNy = std::min(minNy, clipPos[vi].y * iw);
                        maxNy = std::max(maxNy, clipPos[vi].y * iw);
                    }
                    for (uint32_t vi = b.firstVertex; vi + 2u < end; vi += 3u) {
                        float e0[3], e1[3], e2[3];
                        toEye(clipPos[vi], e0);
                        toEye(clipPos[vi + 1u], e1);
                        toEye(clipPos[vi + 2u], e2);
                        const float d1x = e2[0] - e0[0], d1y = e2[1] - e0[1], d1z = e2[2] - e0[2];
                        const float d2x = e1[0] - e0[0], d2y = e1[1] - e0[1], d2z = e1[2] - e0[2];
                        bnx += d1y * d2z - d1z * d2y;
                        bny += d1z * d2x - d1x * d2z;
                        bnz += d1x * d2y - d1y * d2x;
                    }
                    const float bLen = std::sqrt(bnx * bnx + bny * bny + bnz * bnz);
                    if (bLen <= 1e-9f) continue;

                    float mX = 0.0f, mY = 0.0f, mZ = 0.0f, mW = 0.0f;
                    uint32_t uniqCount = 0u;
                    auto accUnique = [&](uint32_t idx) {
                        mX += clipPos[idx].x;
                        mY += clipPos[idx].y;
                        mZ += clipPos[idx].z;
                        mW += clipPos[idx].w;
                        uniqCount++;
                    };
                    accUnique(b.firstVertex);
                    accUnique(b.firstVertex + 1u);
                    accUnique(b.firstVertex + 2u);
                    for (uint32_t t = 3u; t + 2u < b.vertexCount; t += 3u) {
                        accUnique(b.firstVertex + t + 2u);
                    }
                    if (uniqCount == 0u) continue;
                    const float invU = 1.0f / float(uniqCount);
                    mX *= invU; mY *= invU; mZ *= invU; mW *= invU;
                    const CachedClipPos mClip{mX, mY, mZ, mW};
                    float mEye[3];
                    toEye(mClip, mEye);

                    float bNx = bnx / bLen, bNy = bny / bLen, bNz = bnz / bLen;
                    if (bNy < -1e-4f || (std::fabs(bNy) <= 1e-4f && bNz > 0.0f)) {
                        bNx = -bNx; bNy = -bNy; bNz = -bNz;
                    }
                    const float upDot = std::fabs(bNx * W_up[0] + bNy * W_up[1] + bNz * W_up[2]);
                    const float dx = maxEx - minEx;
                    const float dy = maxEy - minEy;
                    const float dz = maxEz - minEz;
                    const float diag = std::sqrt(dx * dx + dy * dy + dz * dz);
                    const float ndcDx = maxNx - minNx;
                    const float ndcDy = maxNy - minNy;
                    const float ndcDiag = std::sqrt(ndcDx * ndcDx + ndcDy * ndcDy);
                    const float maxBlobDiag = useOrthoEye
                        ? 0.85f
                        : ((isTheme4Exp || isTheme4Combat)
                               ? std::max(sceneSpan * 0.28f, mW * 0.95f)
                               : ((isSteepTopDown || isRaymanDs)
                                      ? std::max(sceneSpan * 0.45f, mW * 1.15f)
                                      : std::max(sceneSpan * 0.16f, mW * 0.42f)));
                    const float maxBlobNdcDiag = isSteepTopDown
                        ? 0.95f
                        : (isRaymanDs ? 0.90f : ((isTheme4Exp || isTheme4Combat) ? 0.60f : 0.55f));
                    const bool blobLooksHorizontal = (isTheme4Exp || isTheme4Combat)
                        ? (std::fabs(bNx) < 0.60f && bNy > 0.08f && bNz < 0.30f && bNz > -0.997f)
                        : ((isSteepTopDown || isRaymanDs)
                               ? (std::fabs(bNx) < 0.60f && bNy > 0.03f && bNz < 0.28f && bNz > -0.9995f)
                               : (std::fabs(bNx) < 0.55f && bNy > 0.18f && bNz < 0.25f && bNz > -0.985f));
                    const float minUpDot = isSteepTopDown
                        ? 0.55f
                        : (isRaymanDs ? 0.50f : (has3DGroundFloor_ ? 0.82f : (isTheme4Exp ? 0.48f : 0.65f)));
                    const bool orientOk = (upDot >= minUpDot) || ((isTheme4Exp || isSteepTopDown || isRaymanDs) && blobLooksHorizontal);
                    const bool sizeOk = (diag > 1e-5f && diag <= maxBlobDiag && ndcDiag <= maxBlobNdcDiag);
                    if (isTheme4Combat) {
                        if (sizeOk) {
                            const float invMW = 1.0f / std::max(mW, 1e-4f);
                            const float mNdcX = mX * invMW;
                            const float mNdcY = mY * invMW;
                            if (orientOk || blobLooksHorizontal || (mNdcY < 0.35f && mW <= wP92 * 1.15f)) {
                                const float customTol = (upDot < 0.48f) ? std::max(diag * 0.65f, wP50 * 0.08f) : -1.0f;
                                const bool dqmGroundBlob =
                                    isDqmJoker && (upDot >= 0.80f) && (mNdcY < 0.38f) && (mW <= wP92 * 1.15f);
                                if (dqmGroundBlob || hasLocal3DFloorUnderBlob(mNdcX, mNdcY, mEye, diag, customTol)) {
                                    b.suppressBlobShadow = true;
                                    b.isShadowCaster = false;
                                    b.isTranslucentCaster = false;
                                }
                            }
                        }
                        continue;
                    }
                    if (useOrthoEye && !orientOk && sizeOk) {
                        if (emitOrthoGroundPlaneQuad(mEye, std::max(diag * 7.0f, 0.35f), b.viewportVal)) {
                            b.suppressBlobShadow = true;
                            b.isShadowCaster = false;
                            b.isTranslucentCaster = false;
                        }
                        continue;
                    }
                    if (!orientOk || !sizeOk) continue;

                    const float invMW = 1.0f / std::max(mW, 1e-4f);
                    const bool local3DFloor = hasLocal3DFloorUnderBlob(mX * invMW, mY * invMW, mEye, diag);
                    if (local3DFloor || ((isSteepTopDown || isRaymanDs) && has3DGroundFloor_) || useClearImageShadowCatcher_) {
                        b.suppressBlobShadow = true;
                        b.isShadowCaster = false;
                        b.isTranslucentCaster = false;
                        continue;
                    }

                    bool emittedCatcher = false;
                    float brx = bNy, bry = -bNx, brz = 0.0f;
                    float brLen = std::sqrt(brx * brx + bry * bry);
                    if (brLen <= 1e-4f) {
                        brx = 1.0f; bry = 0.0f; brz = 0.0f;
                        brLen = 1.0f;
                    }
                    brx /= brLen; bry /= brLen;
                    float bfx = bry * bNz - brz * bNy;
                    float bfy = brz * bNx - brx * bNz;
                    float bfz = brx * bNy - bry * bNx;
                    const float bfLen = std::sqrt(bfx * bfx + bfy * bfy + bfz * bfz);
                    if (bfLen > 1e-5f) {
                        bfx /= bfLen; bfy /= bfLen; bfz /= bfLen;
                    }
                    float rOrig = 0.0f;
                    for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                        float ev[3];
                        toEye(clipPos[vi], ev);
                        const float ex = ev[0] - mEye[0], ey = ev[1] - mEye[1], ez = ev[2] - mEye[2];
                        const float u = ex * brx + ey * bry + ez * brz;
                        const float v = ex * bfx + ey * bfy + ez * bfz;
                        rOrig = std::max(rOrig, std::sqrt(u * u + v * v));
                    }
                    if (isTheme4Exp && orientOk && dstVerts && (b.vertexCount % 3u) == 0u && vtxWrite + 6u <= totalBufVerts) {
                        // Fit a tight directional shadow-corridor quad along ground-projected -L
                        // using exact 2x2 affine clip-space derivatives so adjacent characters never double-stack shadows.
                        const float negL[3] = {-L[0], -L[1], -L[2]};
                        const float dDotN = negL[0] * bNx + negL[1] * bNy + negL[2] * bNz;
                        float sdx = negL[0] - dDotN * bNx;
                        float sdy = negL[1] - dDotN * bNy;
                        float sdz = negL[2] - dDotN * bNz;
                        const float sdLen = std::sqrt(sdx * sdx + sdy * sdy + sdz * sdz);
                        if (sdLen > 1e-4f) {
                            sdx /= sdLen; sdy /= sdLen; sdz /= sdLen;
                        } else {
                            sdx = bfx; sdy = bfy; sdz = bfz;
                        }
                        float spx = bNy * sdz - bNz * sdy;
                        float spy = bNz * sdx - bNx * sdz;
                        float spz = bNx * sdy - bNy * sdx;
                        const float spLen = std::sqrt(spx * spx + spy * spy + spz * spz);
                        if (spLen > 1e-4f) {
                            spx /= spLen; spy /= spLen; spz /= spLen;
                        } else {
                            spx = brx; spy = bry; spz = brz;
                        }
                        double sUU = 0.0, sUV = 0.0, sVV = 0.0;
                        double sUC[4] = {0.0, 0.0, 0.0, 0.0};
                        double sVC[4] = {0.0, 0.0, 0.0, 0.0};
                        auto accFit = [&](uint32_t idx) {
                            float ev[3];
                            toEye(clipPos[idx], ev);
                            const double ex = double(ev[0] - mEye[0]);
                            const double ey = double(ev[1] - mEye[1]);
                            const double ez = double(ev[2] - mEye[2]);
                            const double u = ex * double(sdx) + ey * double(sdy) + ez * double(sdz);
                            const double v = ex * double(spx) + ey * double(spy) + ez * double(spz);
                            sUU += u * u;
                            sUV += u * v;
                            sVV += v * v;
                            const double dcx = double(clipPos[idx].x - mX);
                            const double dcy = double(clipPos[idx].y - mY);
                            const double dcz = double(clipPos[idx].z - mZ);
                            const double dcw = double(clipPos[idx].w - mW);
                            sUC[0] += u * dcx; sUC[1] += u * dcy; sUC[2] += u * dcz; sUC[3] += u * dcw;
                            sVC[0] += v * dcx; sVC[1] += v * dcy; sVC[2] += v * dcz; sVC[3] += v * dcw;
                        };
                        accFit(b.firstVertex);
                        accFit(b.firstVertex + 1u);
                        accFit(b.firstVertex + 2u);
                        for (uint32_t t = 3u; t + 2u < b.vertexCount; t += 3u) {
                            accFit(b.firstVertex + t + 2u);
                        }
                        const uint32_t catcherPolyFlags = packFootDepthBits(mZ, mW);
                        const double det = sUU * sVV - sUV * sUV;
                        if (det > 1e-12 && rOrig > 1e-5f) {
                            float clipPerSd[4];
                            float clipPerSp[4];
                            for (int k = 0; k < 4; ++k) {
                                clipPerSd[k] = float((sVV * sUC[k] - sUV * sVC[k]) / det);
                                clipPerSp[k] = float((sUU * sVC[k] - sUV * sUC[k]) / det);
                            }
                            const float aMin = -1.30f * rOrig;
                            const float aMax =  9.00f * rOrig;
                            const float bHalf = 2.60f * rOrig;
                            const float cornerA[4] = {aMin, aMax, aMax, aMin};
                            const float cornerB[4] = {-bHalf, -bHalf, bHalf, bHalf};
                            const float minAllowW = std::max(mW * 0.20f, 0.05f);
                            float sSafe = 1.0f;
                            for (int c = 0; c < 4; ++c) {
                                const float dw = cornerA[c] * clipPerSd[3] + cornerB[c] * clipPerSp[3];
                                if (dw < -1e-6f) {
                                    sSafe = std::min(sSafe, (minAllowW - mW) / dw);
                                }
                            }
                            sSafe = std::clamp(sSafe, 0.25f, 1.0f);
                            CachedClipPos cc[4];
                            for (int c = 0; c < 4; ++c) {
                                const float ac = sSafe * cornerA[c];
                                const float bc = sSafe * cornerB[c];
                                cc[c] = {
                                    mX + ac * clipPerSd[0] + bc * clipPerSp[0],
                                    mY + ac * clipPerSd[1] + bc * clipPerSp[1],
                                    mZ + ac * clipPerSd[2] + bc * clipPerSp[2],
                                    mW + ac * clipPerSd[3] + bc * clipPerSp[3]
                                };
                            }
                            static constexpr float kSx[4] = {-1.0f, 1.0f, 1.0f, -1.0f};
                            static constexpr float kSz[4] = {-1.0f, -1.0f, 1.0f, 1.0f};
                            static constexpr int kTriIdx[6] = {0, 1, 2, 0, 2, 3};
                            const uint32_t firstCatcherVtx = uint32_t(vtxWrite);
                            for (int t = 0; t < 6; ++t) {
                                const int ci = kTriIdx[t];
                                Nds3DVertex& mv = dstVerts[vtxWrite++];
                                mv.position[0] = cc[ci].x;
                                mv.position[1] = cc[ci].y;
                                mv.position[2] = cc[ci].z;
                                mv.position[3] = cc[ci].w;
                                mv.texCoord[0] = kSx[ci];
                                mv.texCoord[1] = kSz[ci];
                                mv.colorRgba8 = 0xFFFFFFFFu;
                                mv.polyFlags = catcherPolyFlags;
                                shadowCatcherClipPos_.push_back(cc[ci]);
                            }
                            shadowCatcherBatches_.push_back({firstCatcherVtx, 6u, b.viewportVal});
                            emittedCatcher = true;
                        } else if (vtxWrite + b.vertexCount <= totalBufVerts) {
                            float sQuad = 6.5f;
                            const float minAllowW = std::max(mW * 0.20f, 0.05f);
                            for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                                const float dw = clipPos[vi].w - mW;
                                if (dw < -1e-6f) {
                                    sQuad = std::min(sQuad, (minAllowW - mW) / dw);
                                }
                            }
                            sQuad = std::max(sQuad, 1.0f);
                            const float invExpR = 1.0f / std::max(rOrig * sQuad, 1e-4f);
                            const uint32_t firstCatcherVtx = uint32_t(vtxWrite);
                            for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                                const float px = mX + sQuad * (clipPos[vi].x - mX);
                                const float py = mY + sQuad * (clipPos[vi].y - mY);
                                const float pz = mZ + sQuad * (clipPos[vi].z - mZ);
                                const float pw = mW + sQuad * (clipPos[vi].w - mW);
                                const CachedClipPos ec{px, py, pz, pw};
                                float eExp[3];
                                toEye(ec, eExp);
                                const float ex = eExp[0] - mEye[0], ey = eExp[1] - mEye[1], ez = eExp[2] - mEye[2];
                                const float ru = (ex * brx + ey * bry + ez * brz) * invExpR;
                                const float rv = (ex * bfx + ey * bfy + ez * bfz) * invExpR;
                                Nds3DVertex& mv = dstVerts[vtxWrite++];
                                mv.position[0] = px;
                                mv.position[1] = py;
                                mv.position[2] = pz;
                                mv.position[3] = pw;
                                mv.texCoord[0] = ru;
                                mv.texCoord[1] = rv;
                                mv.colorRgba8 = 0xFFFFFFFFu;
                                mv.polyFlags = catcherPolyFlags;
                                shadowCatcherClipPos_.push_back(ec);
                            }
                            shadowCatcherBatches_.push_back({firstCatcherVtx, b.vertexCount, b.viewportVal});
                            emittedCatcher = true;
                        }
                    } else if (upDot >= 0.65f && dstVerts && (b.vertexCount % 3u) == 0u && vtxWrite + b.vertexCount <= totalBufVerts) {
                        float sQuad = 9.0f;
                        const float minAllowW = std::max(mW * 0.22f, 0.05f);
                        for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                            const float dw = clipPos[vi].w - mW;
                            if (dw < -1e-6f) {
                                sQuad = std::min(sQuad, (minAllowW - mW) / dw);
                            }
                        }
                        sQuad = std::max(sQuad, 1.0f);
                        const float invExpR = 1.0f / std::max(rOrig * sQuad, 1e-4f);
                        const uint32_t firstCatcherVtx = uint32_t(vtxWrite);
                        for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                            const float px = mX + sQuad * (clipPos[vi].x - mX);
                            const float py = mY + sQuad * (clipPos[vi].y - mY);
                            const float pz = mZ + sQuad * (clipPos[vi].z - mZ);
                            const float pw = mW + sQuad * (clipPos[vi].w - mW);
                            const CachedClipPos ec{px, py, pz, pw};
                            float eExp[3];
                            toEye(ec, eExp);
                            const float ex = eExp[0] - mEye[0], ey = eExp[1] - mEye[1], ez = eExp[2] - mEye[2];
                            const float ru = (ex * brx + ey * bry + ez * brz) * invExpR;
                            const float rv = (ex * bfx + ey * bfy + ez * bfz) * invExpR;
                            Nds3DVertex& mv = dstVerts[vtxWrite++];
                            mv.position[0] = px;
                            mv.position[1] = py;
                            mv.position[2] = pz;
                            mv.position[3] = pw;
                            mv.texCoord[0] = ru;
                            mv.texCoord[1] = rv;
                            mv.colorRgba8 = 0xFFFFFFFFu;
                            mv.polyFlags = 0u;
                            shadowCatcherClipPos_.push_back(ec);
                        }
                        shadowCatcherBatches_.push_back({firstCatcherVtx, b.vertexCount, b.viewportVal});
                        emittedCatcher = true;
                    } else if (hasZProjFitThisFrame_) {
                        const uint32_t pf = isTheme4Exp ? packFootDepthBits(mZ, mW) : 0u;
                        emittedCatcher = emitGroundPlaneQuad(mEye, std::max(rOrig * (isTheme4Exp ? 13.0f : 9.0f), mW * 0.45f), b.viewportVal, pf);
                    }
                    if (emittedCatcher) {
                        b.suppressBlobShadow = true;
                        b.isShadowCaster = false;
                        b.isTranslucentCaster = false;
                    }
                }

                // Hardware shadow volumes (POLYGON_MODE_SHADOW) on pure 2D pre-rendered backgrounds:
                // anchor a world-horizontal shadow-catcher plane at each volume's feet before suppressing it.
                if (!has3DGroundFloor_ && !useClearImageShadowCatcher_ &&
                    hasShadowVolumeThisFrame_ && allShadowVolumesDarkAchromatic_ && hasZProjFitThisFrame_) {
                    for (const DrawBatch& b : batches_) {
                        if (!b.isShadow || b.polyID == 0u || b.vertexCount < 3u) continue;
                        float minR = 1e30f, maxR = -1e30f;
                        float minUp = 1e30f;
                        float minF = 1e30f, maxF = -1e30f;
                        const uint32_t end = b.firstVertex + b.vertexCount;
                        for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                            float ev[3];
                            toEye(clipPos[vi], ev);
                            const float r = ev[0] * W_right[0] + ev[1] * W_right[1] + ev[2] * W_right[2];
                            const float u = ev[0] * W_up[0] + ev[1] * W_up[1] + ev[2] * W_up[2];
                            const float f = ev[0] * W_fwd[0] + ev[1] * W_fwd[1] + ev[2] * W_fwd[2];
                            minR = std::min(minR, r); maxR = std::max(maxR, r);
                            minUp = std::min(minUp, u);
                            minF = std::min(minF, f); maxF = std::max(maxF, f);
                        }
                        if (maxR < minR || maxF < minF) continue;
                        const float cR = 0.5f * (minR + maxR);
                        const float cF = 0.5f * (minF + maxF);
                        const float footCenter[3] = {
                            cR * W_right[0] + minUp * W_up[0] + cF * W_fwd[0],
                            cR * W_right[1] + minUp * W_up[1] + cF * W_fwd[1],
                            cR * W_right[2] + minUp * W_up[2] + cF * W_fwd[2]
                        };
                        const float halfExt = std::max(0.5f * std::max(maxR - minR, maxF - minF) + wP50 * 0.40f, wP50 * 0.45f);
                        uint32_t pf = 0u;
                        if (isTheme4Exp) {
                            const float fw = std::max(0.5f * footCenter[2], 1e-4f);
                            const float fd = std::clamp(projAlpha + projBeta / fw, 0.001f, 0.9999f);
                            std::memcpy(&pf, &fd, sizeof(uint32_t));
                        }
                        emitGroundPlaneQuad(footCenter, halfExt, b.viewportVal, pf);
                    }
                }

                // Theme 4 RPG fallback: pure 2D pre-rendered room with no detected blob or shadow volume.
                if (activeVisualTheme_ == 4u && !has3DGroundFloor_ && !useClearImageShadowCatcher_ &&
                    shadowCatcherBatches_.empty() && (hasZProjFitThisFrame_ || useOrthoEye) && finalCasterVerts >= 24u) {
                    float minR = 1e30f, maxR = -1e30f;
                    float minUp = 1e30f, maxUp = -1e30f;
                    float minF = 1e30f, maxF = -1e30f;
                    uint32_t vpVal = 0u;
                    bool foundVp = false;
                    for (const DrawBatch& b : batches_) {
                        if (!b.isShadowCaster || b.wireframe) continue;
                        const uint32_t end = b.firstVertex + b.vertexCount;
                        for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                            const float w = clipPos[vi].w;
                            if (w <= 1e-4f || w > focusMaxW) continue;
                            const float invW = 1.0f / w;
                            if (std::fabs(clipPos[vi].x * invW) > 1.25f ||
                                std::fabs(clipPos[vi].y * invW) > 1.25f) {
                                continue;
                            }
                            if (!foundVp) {
                                vpVal = b.viewportVal;
                                foundVp = true;
                            }
                            float ev[3];
                            toEye(clipPos[vi], ev);
                            const float r = ev[0] * W_right[0] + ev[1] * W_right[1] + ev[2] * W_right[2];
                            const float u = ev[0] * W_up[0] + ev[1] * W_up[1] + ev[2] * W_up[2];
                            const float f = ev[0] * W_fwd[0] + ev[1] * W_fwd[1] + ev[2] * W_fwd[2];
                            minR = std::min(minR, r); maxR = std::max(maxR, r);
                            minUp = std::min(minUp, u); maxUp = std::max(maxUp, u);
                            minF = std::min(minF, f); maxF = std::max(maxF, f);
                        }
                    }
                    if (foundVp && maxR >= minR && maxUp >= minUp && maxF >= minF) {
                        const float cR = 0.5f * (minR + maxR);
                        const float cF = 0.5f * (minF + maxF);
                        const float footCenter[3] = {
                            cR * W_right[0] + minUp * W_up[0] + cF * W_fwd[0],
                            cR * W_right[1] + minUp * W_up[1] + cF * W_fwd[1],
                            cR * W_right[2] + minUp * W_up[2] + cF * W_fwd[2]
                        };
                        const float halfExt = std::max(
                            0.5f * std::max(maxR - minR, maxF - minF) + (maxUp - minUp) * 2.2f,
                            useOrthoEye ? 0.35f : (wP50 * 0.35f));
                        if (useOrthoEye) {
                            emitOrthoGroundPlaneQuad(footCenter, halfExt, vpVal);
                        } else {
                            uint32_t pf = 0u;
                            if (isTheme4Exp) {
                                const float fw = std::max(0.5f * footCenter[2], 1e-4f);
                                const float fd = std::clamp(projAlpha + projBeta / fw, 0.001f, 0.9999f);
                                std::memcpy(&pf, &fd, sizeof(uint32_t));
                            }
                            emitGroundPlaneQuad(footCenter, halfExt, vpVal, pf);
                        }
                    }
                }
            }

            float rpgActorCastMaxW = focusMaxW;
            isRpg3DEnvScene =
                (activeVisualTheme_ == 4u) && !isDqmJoker && has3DGroundFloor_ && shadowCatcherBatches_.empty();
            isDqm3DWorld =
                (activeVisualTheme_ == 4u) && isDqmJoker && has3DGroundFloor_ && shadowCatcherBatches_.empty();
            if (isRpg3DEnvScene) {
                sunOffscreenBatches_.clear();
                sunOffscreenClipPos_.clear();
                triAreasScratch_.clear();
                for (const DrawBatch& b : batches_) {
                    if (!b.isShadowCaster || b.wireframe || b.vertexCount < 3u || (b.vertexCount % 3u) != 0u) continue;
                    const uint32_t end = b.firstVertex + b.vertexCount;
                    for (uint32_t vi = b.firstVertex; vi + 2u < end; vi += 3u) {
                        float e0[3], e1[3], e2[3];
                        toEye(clipPos[vi], e0);
                        toEye(clipPos[vi + 1u], e1);
                        toEye(clipPos[vi + 2u], e2);
                        const float d1x = e2[0] - e0[0], d1y = e2[1] - e0[1], d1z = e2[2] - e0[2];
                        const float d2x = e1[0] - e0[0], d2y = e1[1] - e0[1], d2z = e1[2] - e0[2];
                        float fnx = d1y * d2z - d1z * d2y;
                        float fny = d1z * d2x - d1x * d2z;
                        float fnz = d1x * d2y - d1y * d2x;
                        const float area2 = fnx * fnx + fny * fny + fnz * fnz;
                        if (area2 <= 1e-12f) continue;
                        const float triArea = std::sqrt(area2);
                        if (b.cullMode == 1u) {
                            fnx = -fnx; fny = -fny; fnz = -fnz;
                        } else if (b.cullMode == 3u) {
                            const float tcx = (e0[0] + e1[0] + e2[0]) * (1.0f / 3.0f);
                            const float tcy = (e0[1] + e1[1] + e2[1]) * (1.0f / 3.0f);
                            const float tcz = (e0[2] + e1[2] + e2[2]) * (1.0f / 3.0f);
                            if (-(fnx * tcx + fny * tcy + fnz * tcz) < 0.0f) {
                                fnx = -fnx; fny = -fny; fnz = -fnz;
                            }
                        }
                        const float triUpDot = (fnx * W_up[0] + fny * W_up[1] + fnz * W_up[2]) / triArea;
                        if (triUpDot < 0.65f) {
                            triAreasScratch_.push_back(triArea);
                        }
                    }
                }
                float p35TriArea = sceneSpan * sceneSpan * 1e-4f;
                if (!triAreasScratch_.empty()) {
                    const size_t i35 = std::min(triAreasScratch_.size() - 1u, (triAreasScratch_.size() * 35u) / 100u);
                    std::nth_element(triAreasScratch_.begin(), triAreasScratch_.begin() + i35, triAreasScratch_.end());
                    p35TriArea = std::max(triAreasScratch_[i35], 1e-6f);
                }

                float arenaMinEx = 1e30f, arenaMaxEx = -1e30f;
                float arenaMinEy = 1e30f, arenaMaxEy = -1e30f;
                float arenaMinEz = 1e30f, arenaMaxEz = -1e30f;
                for (const DrawBatch& b : batches_) {
                    if (!b.isShadowCaster || b.wireframe) continue;
                    const uint32_t end = b.firstVertex + b.vertexCount;
                    for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                        const float w = std::max(clipPos[vi].w, 1e-4f);
                        if (w > wP92 * 1.25f) continue;
                        float ev[3];
                        toEye(clipPos[vi], ev);
                        arenaMinEx = std::min(arenaMinEx, ev[0]); arenaMaxEx = std::max(arenaMaxEx, ev[0]);
                        arenaMinEy = std::min(arenaMinEy, ev[1]); arenaMaxEy = std::max(arenaMaxEy, ev[1]);
                        arenaMinEz = std::min(arenaMinEz, ev[2]); arenaMaxEz = std::max(arenaMaxEz, ev[2]);
                    }
                }
                const float arenaEyeSpan = (arenaMaxEx >= arenaMinEx)
                    ? std::max(sceneSpan, std::sqrt(
                          (arenaMaxEx - arenaMinEx) * (arenaMaxEx - arenaMinEx) +
                          (arenaMaxEy - arenaMinEy) * (arenaMaxEy - arenaMinEy) +
                          (arenaMaxEz - arenaMinEz) * (arenaMaxEz - arenaMinEz)))
                    : sceneSpan;

                float combatActorMaxW = 0.0f;
                for (const DrawBatch& b : batches_) {
                    if (!b.blobShadowCandidate || b.vertexCount < 3u) continue;
                    float minNx = 1e30f, maxNx = -1e30f;
                    float minNy = 1e30f, maxNy = -1e30f;
                    float bMaxW = 0.0f;
                    const uint32_t end = b.firstVertex + b.vertexCount;
                    for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                        const float w = std::max(clipPos[vi].w, 1e-4f);
                        const float iw = 1.0f / w;
                        const float nx = clipPos[vi].x * iw;
                        const float ny = clipPos[vi].y * iw;
                        minNx = std::min(minNx, nx); maxNx = std::max(maxNx, nx);
                        minNy = std::min(minNy, ny); maxNy = std::max(maxNy, ny);
                        if (w < wP92 * 1.25f) {
                            bMaxW = std::max(bMaxW, w);
                        }
                    }
                    const float ndcDx = maxNx - minNx;
                    const float ndcDy = maxNy - minNy;
                    if (std::sqrt(ndcDx * ndcDx + ndcDy * ndcDy) <= 0.65f) {
                        combatActorMaxW = std::max(combatActorMaxW, bMaxW);
                    }
                }
                const float actorCastMaxW = std::max(combatActorMaxW * 1.28f, wP50 * 2.15f);
                const float floorRecvMaxW = std::max(combatActorMaxW * 1.45f, wP50 * 2.35f);
                rpgActorCastMaxW = actorCastMaxW;
                combatFloorRecvMaxW = floorRecvMaxW;

                double floorUpSum = 0.0;
                double floorUpW = 0.0;
                for (const GroundTriNdc& gt : groundTrisScratch_) {
                    if (gt.e0[2] > floorRecvMaxW * 2.0f ||
                        gt.e1[2] > floorRecvMaxW * 2.0f ||
                        gt.e2[2] > floorRecvMaxW * 2.0f) {
                        continue;
                    }
                    const float tUpDot = gt.ux * W_up[0] + gt.uy * W_up[1] + gt.uz * W_up[2];
                    if (tUpDot < 0.60f) continue;
                    const float d1x = gt.e2[0] - gt.e0[0], d1y = gt.e2[1] - gt.e0[1], d1z = gt.e2[2] - gt.e0[2];
                    const float d2x = gt.e1[0] - gt.e0[0], d2y = gt.e1[1] - gt.e0[1], d2z = gt.e1[2] - gt.e0[2];
                    const float cxA = d1y * d2z - d1z * d2y;
                    const float cyA = d1z * d2x - d1x * d2z;
                    const float czA = d1x * d2y - d1y * d2x;
                    const float wArea = std::sqrt(cxA * cxA + cyA * cyA + czA * czA);
                    if (wArea <= 1e-6f) continue;
                    const float u0 = gt.e0[0] * W_up[0] + gt.e0[1] * W_up[1] + gt.e0[2] * W_up[2];
                    const float u1 = gt.e1[0] * W_up[0] + gt.e1[1] * W_up[1] + gt.e1[2] * W_up[2];
                    const float u2 = gt.e2[0] * W_up[0] + gt.e2[1] * W_up[1] + gt.e2[2] * W_up[2];
                    floorUpSum += double((u0 + u1 + u2) * (1.0f / 3.0f)) * double(wArea);
                    floorUpW += double(wArea);
                }
                const bool hasArenaFloorUp = (floorUpW > 1e-6);
                const float arenaFloorUp = hasArenaFloorUp ? float(floorUpSum / floorUpW) : 0.0f;
                const float floorBandTol = std::max(arenaEyeSpan * 0.045f, wP50 * 0.12f);

                for (DrawBatch& b : batches_) {
                    if (!b.isShadowCaster || b.wireframe || b.vertexCount < 3u || (b.vertexCount % 3u) != 0u) continue;
                    const uint32_t end = b.firstVertex + b.vertexCount;
                    float batchMinW = 1e30f;
                    float bMinEx = 1e30f, bMaxEx = -1e30f;
                    float bMinEy = 1e30f, bMaxEy = -1e30f;
                    float bMinEz = 1e30f, bMaxEz = -1e30f;
                    float batchMinNdcY = 1e30f;
                    float batchMaxNdcY = -1e30f;
                    uint32_t totalTris = 0u;
                    uint32_t nonFloorTriCount = 0u;
                    uint32_t ceilTriCount = 0u;
                    double nonFloorAreaSum = 0.0;
                    for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                        const float w = std::max(clipPos[vi].w, 1e-4f);
                        batchMinW = std::min(batchMinW, w);
                        const float ny = clipPos[vi].y / w;
                        batchMinNdcY = std::min(batchMinNdcY, ny);
                        batchMaxNdcY = std::max(batchMaxNdcY, ny);
                        float ev[3];
                        toEye(clipPos[vi], ev);
                        bMinEx = std::min(bMinEx, ev[0]); bMaxEx = std::max(bMaxEx, ev[0]);
                        bMinEy = std::min(bMinEy, ev[1]); bMaxEy = std::max(bMaxEy, ev[1]);
                        bMinEz = std::min(bMinEz, ev[2]); bMaxEz = std::max(bMaxEz, ev[2]);
                    }
                    const float bDx = bMaxEx - bMinEx, bDy = bMaxEy - bMinEy, bDz = bMaxEz - bMinEz;
                    const float batchSpan = std::sqrt(bDx * bDx + bDy * bDy + bDz * bDz);
                    for (uint32_t vi = b.firstVertex; vi + 2u < end; vi += 3u) {
                        totalTris++;
                        float e0[3], e1[3], e2[3];
                        toEye(clipPos[vi], e0);
                        toEye(clipPos[vi + 1u], e1);
                        toEye(clipPos[vi + 2u], e2);
                        const float d1x = e2[0] - e0[0], d1y = e2[1] - e0[1], d1z = e2[2] - e0[2];
                        const float d2x = e1[0] - e0[0], d2y = e1[1] - e0[1], d2z = e1[2] - e0[2];
                        float fnx = d1y * d2z - d1z * d2y;
                        float fny = d1z * d2x - d1x * d2z;
                        float fnz = d1x * d2y - d1y * d2x;
                        const float area2 = fnx * fnx + fny * fny + fnz * fnz;
                        if (area2 <= 1e-12f) continue;
                        const float triArea = std::sqrt(area2);
                        if (b.cullMode == 1u) {
                            fnx = -fnx; fny = -fny; fnz = -fnz;
                        } else if (b.cullMode == 3u) {
                            const float tcx = (e0[0] + e1[0] + e2[0]) * (1.0f / 3.0f);
                            const float tcy = (e0[1] + e1[1] + e2[1]) * (1.0f / 3.0f);
                            const float tcz = (e0[2] + e1[2] + e2[2]) * (1.0f / 3.0f);
                            if (-(fnx * tcx + fny * tcy + fnz * tcz) < 0.0f) {
                                fnx = -fnx; fny = -fny; fnz = -fnz;
                            }
                        }
                        const float triUpDot = (fnx * W_up[0] + fny * W_up[1] + fnz * W_up[2]) / triArea;
                        if (triUpDot < -0.35f) ceilTriCount++;
                        if (triUpDot < 0.65f) {
                            nonFloorTriCount++;
                            nonFloorAreaSum += double(triArea);
                        }
                    }
                    const float batchNonFloorAvgArea = (nonFloorTriCount > 0u)
                        ? float(nonFloorAreaSum / double(nonFloorTriCount))
                        : 0.0f;
                    const float batchNonFloorFrac = float(nonFloorTriCount) / float(std::max(totalTris, 1u));
                    const bool isLargeCeil =
                        (ceilTriCount * 2u >= totalTris && ceilTriCount > 0u) &&
                        (batchSpan > arenaEyeSpan * 0.20f ||
                         batchNonFloorAvgArea > p35TriArea * 28.0f ||
                         (batchMinNdcY > 0.20f && batchMinW > wP50 * 1.10f));
                    const bool isEnvBackdropBatch =
                        isLargeCeil ||
                        (batchMinW > actorCastMaxW) ||
                        (batchSpan > std::max(arenaEyeSpan * 0.45f, sceneSpan * 0.75f)) ||
                        (nonFloorTriCount > 0u && batchNonFloorAvgArea > p35TriArea * 55.0f) ||
                        (batchMaxNdcY > 0.68f && batchMinNdcY > 0.15f && batchNonFloorFrac > 0.55f &&
                         batchSpan > arenaEyeSpan * 0.22f &&
                         (batchMinW > actorCastMaxW * 0.85f || batchNonFloorAvgArea > p35TriArea * 18.0f));
                    if (isEnvBackdropBatch) {
                        b.isShadowCaster = false;
                        if (dstVerts) {
                            for (uint32_t vi = b.firstVertex; vi + 2u < end; vi += 3u) {
                                float e0[3], e1[3], e2[3];
                                toEye(clipPos[vi], e0);
                                toEye(clipPos[vi + 1u], e1);
                                toEye(clipPos[vi + 2u], e2);
                                const float d1x = e2[0] - e0[0], d1y = e2[1] - e0[1], d1z = e2[2] - e0[2];
                                const float d2x = e1[0] - e0[0], d2y = e1[1] - e0[1], d2z = e1[2] - e0[2];
                                float fnx = d1y * d2z - d1z * d2y;
                                float fny = d1z * d2x - d1x * d2z;
                                float fnz = d1x * d2y - d1y * d2x;
                                const float area2 = fnx * fnx + fny * fny + fnz * fnz;
                                float triUpDot = 0.0f;
                                if (area2 > 1e-12f) {
                                    const float triArea = std::sqrt(area2);
                                    if (b.cullMode == 1u) {
                                        fnx = -fnx; fny = -fny; fnz = -fnz;
                                    } else if (b.cullMode == 3u) {
                                        const float tcx = (e0[0] + e1[0] + e2[0]) * (1.0f / 3.0f);
                                        const float tcy = (e0[1] + e1[1] + e2[1]) * (1.0f / 3.0f);
                                        const float tcz = (e0[2] + e1[2] + e2[2]) * (1.0f / 3.0f);
                                        if (-(fnx * tcx + fny * tcy + fnz * tcz) < 0.0f) {
                                            fnx = -fnx; fny = -fny; fnz = -fnz;
                                        }
                                    }
                                    triUpDot = (fnx * W_up[0] + fny * W_up[1] + fnz * W_up[2]) / triArea;
                                }
                                const float triMinW = std::min(std::max(clipPos[vi].w, 1e-4f),
                                                      std::min(std::max(clipPos[vi + 1u].w, 1e-4f),
                                                               std::max(clipPos[vi + 2u].w, 1e-4f)));
                                uint32_t mask = (1u << 19u);
                                if (triUpDot < 0.55f || triMinW > floorRecvMaxW) {
                                    mask |= (1u << 23u);
                                }
                                dstVerts[vi].polyFlags |= mask;
                                dstVerts[vi + 1u].polyFlags |= mask;
                                dstVerts[vi + 2u].polyFlags |= mask;
                            }
                        }
                    } else if (dstVerts) {
                        uint32_t activeCasterTris = 0u;
                        for (uint32_t vi = b.firstVertex; vi + 2u < end; vi += 3u) {
                            float e0[3], e1[3], e2[3];
                            toEye(clipPos[vi], e0);
                            toEye(clipPos[vi + 1u], e1);
                            toEye(clipPos[vi + 2u], e2);
                            const float d1x = e2[0] - e0[0], d1y = e2[1] - e0[1], d1z = e2[2] - e0[2];
                            const float d2x = e1[0] - e0[0], d2y = e1[1] - e0[1], d2z = e1[2] - e0[2];
                            float fnx = d1y * d2z - d1z * d2y;
                            float fny = d1z * d2x - d1x * d2z;
                            float fnz = d1x * d2y - d1y * d2x;
                            const float area2 = fnx * fnx + fny * fny + fnz * fnz;
                            if (area2 <= 1e-12f) continue;
                            const float triArea = std::sqrt(area2);
                            if (b.cullMode == 1u) {
                                fnx = -fnx; fny = -fny; fnz = -fnz;
                            } else if (b.cullMode == 3u) {
                                const float tcx = (e0[0] + e1[0] + e2[0]) * (1.0f / 3.0f);
                                const float tcy = (e0[1] + e1[1] + e2[1]) * (1.0f / 3.0f);
                                const float tcz = (e0[2] + e1[2] + e2[2]) * (1.0f / 3.0f);
                                if (-(fnx * tcx + fny * tcy + fnz * tcz) < 0.0f) {
                                    fnx = -fnx; fny = -fny; fnz = -fnz;
                                }
                            }
                            const float triUpDot = (fnx * W_up[0] + fny * W_up[1] + fnz * W_up[2]) / triArea;
                            const float w0 = std::max(clipPos[vi].w, 1e-4f);
                            const float w1 = std::max(clipPos[vi + 1u].w, 1e-4f);
                            const float w2 = std::max(clipPos[vi + 2u].w, 1e-4f);
                            const float triMinW = std::min(w0, std::min(w1, w2));
                            const float nx0 = clipPos[vi].x / w0, ny0 = clipPos[vi].y / w0;
                            const float nx1 = clipPos[vi + 1u].x / w1, ny1 = clipPos[vi + 1u].y / w1;
                            const float nx2 = clipPos[vi + 2u].x / w2, ny2 = clipPos[vi + 2u].y / w2;
                            const float triNdcArea = 0.5f * std::fabs((nx1 - nx0) * (ny2 - ny0) - (nx2 - nx0) * (ny1 - ny0));
                            const float u0 = e0[0] * W_up[0] + e0[1] * W_up[1] + e0[2] * W_up[2];
                            const float u1 = e1[0] * W_up[0] + e1[1] * W_up[1] + e1[2] * W_up[2];
                            const float u2 = e2[0] * W_up[0] + e2[1] * W_up[1] + e2[2] * W_up[2];
                            const float triMaxUp = std::max(u0, std::max(u1, u2));
                            const bool nearArenaFloor = hasArenaFloorUp && (triMaxUp <= arenaFloorUp + floorBandTol);
                            if (triUpDot >= 0.65f && ((nearArenaFloor && (triArea > p35TriArea * 6.0f || triNdcArea >= 0.025f)) ||
                                                      triArea > p35TriArea * 45.0f)) {
                                const uint32_t mask = (1u << 19u);
                                dstVerts[vi].polyFlags |= mask;
                                dstVerts[vi + 1u].polyFlags |= mask;
                                dstVerts[vi + 2u].polyFlags |= mask;
                            } else if ((triUpDot < -0.55f && triArea > p35TriArea * 30.0f) ||
                                       triMinW > actorCastMaxW ||
                                       (triUpDot < 0.65f && triArea > p35TriArea * 55.0f && triNdcArea >= 0.06f)) {
                                const uint32_t mask = (1u << 19u) | (1u << 23u);
                                dstVerts[vi].polyFlags |= mask;
                                dstVerts[vi + 1u].polyFlags |= mask;
                                dstVerts[vi + 2u].polyFlags |= mask;
                            } else if (triArea > 1e-6f) {
                                activeCasterTris++;
                            }
                        }
                        if (activeCasterTris == 0u) {
                            b.isShadowCaster = false;
                        }
                    }
                }
            }

            const float raymanHudMaxW = (isRaymanDs && wP50 > wP05 * 10.0f) ? (wP50 * 0.05f) : 0.0f;
            if (isRaymanDs && dstVerts) {
                // Rayman DS: (1) exclude near-camera 3D dialogue portraits (Globox/Murfy HUD at w ~ 0.01,
                // which otherwise cause wr=65535 and erratic shadow frustums) from shadow casting;
                // (2) exclude large downward-facing indoor ceilings & enclosed tunnel vaults (triUpDot <= -0.32)
                // in both visible and offscreen batches so pirate-ship interiors & slide tubes stay sunlit
                // while Rayman's full limbless body, Globox, Murfy, trees, branches, and bridges cast full shadows.
                const float rayRefScale = std::max(sceneSpan, wP50 * 1.60f);
                const float ceilEdgeMin2 = (rayRefScale * 0.055f) * (rayRefScale * 0.055f);
                const float hudStrictMaxW = (raymanHudMaxW > 0.0f) ? (wP50 * 0.015f) : 0.0f;
                for (DrawBatch& b : batches_) {
                    if (!b.isShadowCaster || b.wireframe || b.vertexCount < 3u || (b.vertexCount % 3u) != 0u) continue;
                    const uint32_t end = b.firstVertex + b.vertexCount;
                    float bMaxW = 0.0f;
                    float bMaxNy = -1e30f;
                    float bMinEx = 1e30f, bMaxEx = -1e30f;
                    float bMinEy = 1e30f, bMaxEy = -1e30f;
                    float bMinEz = 1e30f, bMaxEz = -1e30f;
                    uint32_t totalTris = 0u;
                    uint32_t ceilTris = 0u;
                    for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                        const float w = std::max(clipPos[vi].w, 1e-4f);
                        bMaxW = std::max(bMaxW, w);
                        bMaxNy = std::max(bMaxNy, clipPos[vi].y / w);
                        float ev[3];
                        toEye(clipPos[vi], ev);
                        bMinEx = std::min(bMinEx, ev[0]); bMaxEx = std::max(bMaxEx, ev[0]);
                        bMinEy = std::min(bMinEy, ev[1]); bMaxEy = std::max(bMaxEy, ev[1]);
                        bMinEz = std::min(bMinEz, ev[2]); bMaxEz = std::max(bMaxEz, ev[2]);
                    }
                    if (raymanHudMaxW > 0.0f && bMaxW <= raymanHudMaxW) {
                        b.isShadowCaster = false;
                        const uint32_t hudMask = (bMaxW <= hudStrictMaxW || bMaxNy < -0.35f)
                                                     ? ((1u << 19u) | (1u << 23u))
                                                     : (1u << 19u);
                        for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                            dstVerts[vi].polyFlags |= hudMask;
                        }
                        continue;
                    }
                    const float bDx = bMaxEx - bMinEx, bDy = bMaxEy - bMinEy, bDz = bMaxEz - bMinEz;
                    const float batchSpan = std::sqrt(bDx * bDx + bDy * bDy + bDz * bDz);
                    for (uint32_t vi = b.firstVertex; vi + 2u < end; vi += 3u) {
                        totalTris++;
                        float e0[3], e1[3], e2[3];
                        toEye(clipPos[vi], e0);
                        toEye(clipPos[vi + 1u], e1);
                        toEye(clipPos[vi + 2u], e2);
                        const float d1x = e2[0] - e0[0], d1y = e2[1] - e0[1], d1z = e2[2] - e0[2];
                        const float d2x = e1[0] - e0[0], d2y = e1[1] - e0[1], d2z = e1[2] - e0[2];
                        float fnx = d1y * d2z - d1z * d2y;
                        float fny = d1z * d2x - d1x * d2z;
                        float fnz = d1x * d2y - d1y * d2x;
                        const float area2 = fnx * fnx + fny * fny + fnz * fnz;
                        if (area2 <= 1e-12f) continue;
                        if (b.cullMode == 1u) {
                            fnx = -fnx; fny = -fny; fnz = -fnz;
                        } else if (b.cullMode == 3u) {
                            const float tcx = (e0[0] + e1[0] + e2[0]) * (1.0f / 3.0f);
                            const float tcy = (e0[1] + e1[1] + e2[1]) * (1.0f / 3.0f);
                            const float tcz = (e0[2] + e1[2] + e2[2]) * (1.0f / 3.0f);
                            if (-(fnx * tcx + fny * tcy + fnz * tcz) < 0.0f) {
                                fnx = -fnx; fny = -fny; fnz = -fnz;
                            }
                        }
                        const float triUpDot = (fnx * W_up[0] + fny * W_up[1] + fnz * W_up[2]) / std::sqrt(area2);
                        if (triUpDot <= -0.32f) {
                            ceilTris++;
                            const float e01 = (e1[0] - e0[0]) * (e1[0] - e0[0]) + (e1[1] - e0[1]) * (e1[1] - e0[1]) + (e1[2] - e0[2]) * (e1[2] - e0[2]);
                            const float e12 = (e2[0] - e1[0]) * (e2[0] - e1[0]) + (e2[1] - e1[1]) * (e2[1] - e1[1]) + (e2[2] - e1[2]) * (e2[2] - e1[2]);
                            const float e20 = (e0[0] - e2[0]) * (e0[0] - e2[0]) + (e0[1] - e2[1]) * (e0[1] - e2[1]) + (e0[2] - e2[2]) * (e0[2] - e2[2]);
                            if (std::max(e01, std::max(e12, e20)) >= ceilEdgeMin2) {
                                dstVerts[vi].polyFlags |= (1u << 19u);
                                dstVerts[vi + 1u].polyFlags |= (1u << 19u);
                                dstVerts[vi + 2u].polyFlags |= (1u << 19u);
                            }
                        }
                    }
                    if (totalTris > 0u && ceilTris * 5u >= totalTris * 2u && batchSpan > rayRefScale * 0.18f) {
                        b.isShadowCaster = false;
                        for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                            dstVerts[vi].polyFlags |= (1u << 19u);
                        }
                    }
                }
                const float offCeilEdgeMin2 = (rayRefScale * 0.06f) * (rayRefScale * 0.06f);
                const size_t offClipCount = sunOffscreenClipPos_.size();
                for (const DrawBatch& sb : sunOffscreenBatches_) {
                    if (!sb.isShadowCaster || sb.vertexCount < 3u || (sb.vertexCount % 3u) != 0u) continue;
                    if (sb.firstVertex < totalVerts) continue;
                    const uint32_t end = sb.firstVertex + sb.vertexCount;
                    if (end > totalBufVerts || size_t(end - totalVerts) > offClipCount) continue;
                    for (uint32_t vi = sb.firstVertex; vi + 2u < end; vi += 3u) {
                        const size_t oi = size_t(vi - totalVerts);
                        const CachedClipPos c0 = sunOffscreenClipPos_[oi];
                        const CachedClipPos c1 = sunOffscreenClipPos_[oi + 1u];
                        const CachedClipPos c2 = sunOffscreenClipPos_[oi + 2u];
                        const float triMaxW = std::max(c0.w, std::max(c1.w, c2.w));
                        if (raymanHudMaxW > 0.0f && triMaxW <= raymanHudMaxW) {
                            dstVerts[vi].polyFlags |= (1u << 19u);
                            dstVerts[vi + 1u].polyFlags |= (1u << 19u);
                            dstVerts[vi + 2u].polyFlags |= (1u << 19u);
                            sunOffscreenClipPos_[oi].w = -1.0f;
                            sunOffscreenClipPos_[oi + 1u].w = -1.0f;
                            sunOffscreenClipPos_[oi + 2u].w = -1.0f;
                            continue;
                        }
                        float e0[3], e1[3], e2[3];
                        toEye(c0, e0);
                        toEye(c1, e1);
                        toEye(c2, e2);
                        const float e01 = (e1[0] - e0[0]) * (e1[0] - e0[0]) + (e1[1] - e0[1]) * (e1[1] - e0[1]) + (e1[2] - e0[2]) * (e1[2] - e0[2]);
                        const float e12 = (e2[0] - e1[0]) * (e2[0] - e1[0]) + (e2[1] - e1[1]) * (e2[1] - e1[1]) + (e2[2] - e1[2]) * (e2[2] - e1[2]);
                        const float e20 = (e0[0] - e2[0]) * (e0[0] - e2[0]) + (e0[1] - e2[1]) * (e0[1] - e2[1]) + (e0[2] - e2[2]) * (e0[2] - e2[2]);
                        if (std::max(e01, std::max(e12, e20)) < offCeilEdgeMin2) continue;
                        const float d1x = e2[0] - e0[0], d1y = e2[1] - e0[1], d1z = e2[2] - e0[2];
                        const float d2x = e1[0] - e0[0], d2y = e1[1] - e0[1], d2z = e1[2] - e0[2];
                        float fnx = d1y * d2z - d1z * d2y;
                        float fny = d1z * d2x - d1x * d2z;
                        float fnz = d1x * d2y - d1y * d2x;
                        const float area2 = fnx * fnx + fny * fny + fnz * fnz;
                        if (area2 <= 1e-12f) continue;
                        const float tcx = (e0[0] + e1[0] + e2[0]) * (1.0f / 3.0f);
                        const float tcy = (e0[1] + e1[1] + e2[1]) * (1.0f / 3.0f);
                        const float tcz = (e0[2] + e1[2] + e2[2]) * (1.0f / 3.0f);
                        if (-(fnx * tcx + fny * tcy + fnz * tcz) < 0.0f) {
                            fnx = -fnx; fny = -fny; fnz = -fnz;
                        }
                        const float triUpDot = (fnx * W_up[0] + fny * W_up[1] + fnz * W_up[2]) / std::sqrt(area2);
                        if (triUpDot <= -0.32f) {
                            dstVerts[vi].polyFlags |= (1u << 19u);
                            dstVerts[vi + 1u].polyFlags |= (1u << 19u);
                            dstVerts[vi + 2u].polyFlags |= (1u << 19u);
                            sunOffscreenClipPos_[oi].w = -1.0f;
                            sunOffscreenClipPos_[oi + 1u].w = -1.0f;
                            sunOffscreenClipPos_[oi + 2u].w = -1.0f;
                        }
                    }
                }
            }

            if (activeAoMode_ > 0u || isDqm3DWorld || activeVisualTheme_ == 3u) {
                classifyActorsForFrame();
            }
            if (isDqm3DWorld || (activeVisualTheme_ == 3u && !isZeldaDs && !isRaymanDs)) {
                // Keep all regular world/environment shadows static (walls, stairs, railings,
                // doors, furniture, buildings) and cast real-time dynamic 3D shadows strictly
                // from player characters, NPCs, and monsters so shadows follow actor orientation.
                // Zelda DS & Rayman DS keep full 3D geometry + off-screen casters in the static-sun
                // 2048px shadow map so limbless characters, trees, branches, and bridges cast seamlessly.
                sunOffscreenBatches_.clear();
                sunOffscreenClipPos_.clear();
                for (DrawBatch& b : batches_) {
                    b.isShadowCaster =
                        b.isActorEntity && !b.wireframe && !b.isShadow && !b.isBackdropTile &&
                        !b.blobShadowCandidate && !b.suppressBlobShadow;
                }
            }

            float focusMinW = (isRaymanDs && raymanHudMaxW > 0.0f) ? raymanHudMaxW : 1e-4f;
            float effFocusMaxW = isRpg3DEnvScene
                                     ? std::min(focusMaxW, rpgActorCastMaxW)
                                     : (isDqm3DWorld
                                            ? std::min(maxW, wP50 * 3.10f)
                                            : (isSteepTopDown
                                                   ? std::min(maxW, std::max(wP92 * 1.18f, wP50 * 2.60f))
                                                   : (isRaymanDs
                                                          ? std::min(maxW, std::max(std::max(wP05, raymanHudMaxW) * 3.50f,
                                                                                    std::min(wP92 * 1.15f, wP50 * 2.65f)))
                                                          : focusMaxW)));
            if (isRaymanDs) {
                raymanFocusMaxW = effFocusMaxW;
            }
            const bool boundTheme4CatcherW = isTheme4Exp && !shadowCatcherBatches_.empty();
            if (boundTheme4CatcherW) {
                float catcherMinW = 1e30f, catcherMaxW = -1e30f;
                for (const CachedClipPos& sc : shadowCatcherClipPos_) {
                    if (sc.w <= 1e-4f) continue;
                    catcherMinW = std::min(catcherMinW, sc.w);
                    catcherMaxW = std::max(catcherMaxW, sc.w);
                }
                if (catcherMaxW >= catcherMinW && catcherMinW > 1e-4f) {
                    focusMinW = useOrthoEye ? (orthoBlobW * 0.70f) : (catcherMinW * 0.55f);
                    effFocusMaxW = useOrthoEye ? (orthoBlobW * 1.35f) : std::min(focusMaxW, catcherMaxW * 1.65f);
                }
            }

            const float ndcLimX = (activeVisualTheme_ == 1u) ? 0.85f : (isDqm3DWorld ? 1.08f : ((isSteepTopDown || isRaymanDs) ? 1.25f : 1.55f));
            const float ndcLimY = (activeVisualTheme_ == 1u) ? 0.95f : (isDqm3DWorld ? 1.08f : ((isSteepTopDown || isRaymanDs) ? 1.25f : 1.55f));
            float minX = 1e30f, maxX = -1e30f, minY = 1e30f, maxY = -1e30f;
            size_t focusedCount = 0u;
            for (const DrawBatch& b : batches_) {
                if (!b.isShadowCaster || b.wireframe) continue;
                const uint32_t end = b.firstVertex + b.vertexCount;
                for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                    if (dstVerts && ((dstVerts[vi].polyFlags >> 19u) & 1u) != 0u) continue;
                    const float w = clipPos[vi].w;
                    if (w < focusMinW || w > effFocusMaxW) continue;
                    const float invW = 1.0f / w;
                    if (std::fabs(clipPos[vi].x * invW) > ndcLimX ||
                        std::fabs(clipPos[vi].y * invW) > ndcLimY) {
                        continue;
                    }
                    float e[3];
                    toEye(clipPos[vi], e);
                    const float lx = e[0] * R[0] + e[1] * R[1] + e[2] * R[2];
                    const float ly = e[0] * U[0] + e[1] * U[1] + e[2] * U[2];
                    minX = std::min(minX, lx); maxX = std::max(maxX, lx);
                    minY = std::min(minY, ly); maxY = std::max(maxY, ly);
                    focusedCount++;
                }
            }
            if (focusedCount < 3u) {
                minX = 1e30f; maxX = -1e30f; minY = 1e30f; maxY = -1e30f;
                for (const DrawBatch& b : batches_) {
                    if (!b.isShadowCaster || b.wireframe) continue;
                    const uint32_t end = b.firstVertex + b.vertexCount;
                    for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                        if (dstVerts && ((dstVerts[vi].polyFlags >> 19u) & 1u) != 0u) continue;
                        float e[3];
                        toEye(clipPos[vi], e);
                        const float lx = e[0] * R[0] + e[1] * R[1] + e[2] * R[2];
                        const float ly = e[0] * U[0] + e[1] * U[1] + e[2] * U[2];
                        minX = std::min(minX, lx); maxX = std::max(maxX, lx);
                        minY = std::min(minY, ly); maxY = std::max(maxY, ly);
                    }
                }
            }
            if (maxX < minX || maxY < minY) {
                hasSunShadowThisFrame_ = false;
                useClearImageShadowCatcher_ = false;
            } else {
                const float spanPad = isRacingTheme
                                          ? 1.08f
                                          : (isDqm3DWorld
                                                 ? 1.08f
                                                 : ((isSteepTopDown || isRaymanDs)
                                                        ? 1.12f
                                                        : ((isTheme4Exp && !shadowCatcherBatches_.empty()) ? 1.24f : 1.16f)));
                const float minRawSpan = (isDqm3DWorld || isSteepTopDown || isRaymanDs) ? (sceneSpan * 0.14f) : (sceneSpan * 0.10f);
                const float rawSpan = std::max(std::max(maxX - minX, maxY - minY), minRawSpan) * spanPad;
                if (isRacingTheme) {
                    const float shrinkRate = 0.18f;
                    if (smoothShadowSpan_ <= 0.0f || rawSpan < smoothShadowSpan_ * 0.4f || rawSpan > smoothShadowSpan_ * 2.5f) {
                        smoothShadowSpan_ = rawSpan;
                    } else if (rawSpan > smoothShadowSpan_) {
                        smoothShadowSpan_ = rawSpan;
                    } else {
                        smoothShadowSpan_ += shrinkRate * (rawSpan - smoothShadowSpan_);
                    }
                    maxSpan = std::min(std::max(rawSpan, smoothShadowSpan_), rawSpan * 1.25f);
                } else {
                    // Quantize shadow frustum span to discrete buckets with 60-frame hysteresis
                    // so texelWorld stays bit-identical while walking (zero shadow swimming/waving).
                    const float bucketStep = (isDqm3DWorld || isSteepTopDown || isRaymanDs) ? 1.14f : 1.25f;
                    const float invLogStep = 1.0f / std::log(bucketStep);
                    const float expK = std::ceil(std::log(std::max(rawSpan, 1e-3f)) * invLogStep);
                    const float bucket = std::pow(bucketStep, expK);
                    const float shrinkTrigger = (isDqm3DWorld || isSteepTopDown || isRaymanDs) ? 0.78f : 0.72f;
                    if (shadowSpanBucket_ <= 0.0f || rawSpan > shadowSpanBucket_ ||
                        rawSpan < shadowSpanBucket_ * 0.45f) {
                        shadowSpanBucket_ = bucket;
                        shadowSpanShrinkFrames_ = 0u;
                    } else if (rawSpan < shadowSpanBucket_ * shrinkTrigger) {
                        if (++shadowSpanShrinkFrames_ >= 60u) {
                            shadowSpanBucket_ = bucket;
                            shadowSpanShrinkFrames_ = 0u;
                        }
                    } else {
                        shadowSpanShrinkFrames_ = 0u;
                    }
                    maxSpan = shadowSpanBucket_;
                    smoothShadowSpan_ = maxSpan;
                }
                texelWorld = maxSpan / float(sunMapSz);
                const float halfSpan = 0.5f * maxSpan;
                const float cx = std::floor(0.5f * (minX + maxX) / texelWorld + 0.5f) * texelWorld;
                const float cy = std::floor(0.5f * (minY + maxY) / texelWorld + 0.5f) * texelWorld;

                float minZ = 1e30f, maxZ = -1e30f;
                bool anyZ = false;
                for (const DrawBatch& b : batches_) {
                    if (!b.isShadowCaster || b.wireframe) continue;
                    const uint32_t end = b.firstVertex + b.vertexCount;
                    for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                        if (dstVerts && ((dstVerts[vi].polyFlags >> 19u) & 1u) != 0u) continue;
                        if ((boundTheme4CatcherW || isDqm3DWorld || isSteepTopDown || isRaymanDs) &&
                            (clipPos[vi].w < focusMinW || clipPos[vi].w > effFocusMaxW)) {
                            continue;
                        }
                        float e[3];
                        toEye(clipPos[vi], e);
                        const float lx = e[0] * R[0] + e[1] * R[1] + e[2] * R[2];
                        const float ly = e[0] * U[0] + e[1] * U[1] + e[2] * U[2];
                        if (lx < cx - halfSpan * 1.25f || lx > cx + halfSpan * 1.25f ||
                            ly < cy - halfSpan * 1.25f || ly > cy + halfSpan * 1.25f) {
                            continue;
                        }
                        const float lz = e[0] * F[0] + e[1] * F[1] + e[2] * F[2];
                        minZ = std::min(minZ, lz);
                        maxZ = std::max(maxZ, lz);
                        anyZ = true;
                    }
                }
                for (const CachedClipPos& op : sunOffscreenClipPos_) {
                    if (isRaymanDs && (op.w <= 0.0f || op.w < focusMinW || op.w > effFocusMaxW * 1.15f)) {
                        continue;
                    }
                    float e[3];
                    toEye(op, e);
                    const float lx = e[0] * R[0] + e[1] * R[1] + e[2] * R[2];
                    const float ly = e[0] * U[0] + e[1] * U[1] + e[2] * U[2];
                    if (lx < cx - halfSpan * 1.25f || lx > cx + halfSpan * 1.25f ||
                        ly < cy - halfSpan * 1.25f || ly > cy + halfSpan * 1.25f) {
                        continue;
                    }
                    const float lz = e[0] * F[0] + e[1] * F[1] + e[2] * F[2];
                    minZ = std::min(minZ, lz);
                    maxZ = std::max(maxZ, lz);
                    anyZ = true;
                }
                const bool hasBaseCasterZ = anyZ;
                const float baseCasterMinZ = minZ;
                const float baseCasterMaxZ = maxZ;
                for (const CachedClipPos& sc : shadowCatcherClipPos_) {
                    float e[3];
                    toEye(sc, e);
                    float lz = e[0] * F[0] + e[1] * F[1] + e[2] * F[2];
                    if (hasBaseCasterZ) {
                        lz = std::clamp(lz,
                                        baseCasterMinZ - maxSpan * 0.50f,
                                        baseCasterMaxZ + std::max(maxSpan * 2.50f, sceneSpan * 1.20f));
                    }
                    minZ = std::min(minZ, lz);
                    maxZ = std::max(maxZ, lz);
                    anyZ = true;
                }
                if (!anyZ) {
                    for (const DrawBatch& b : batches_) {
                        if (!b.isShadowCaster || b.wireframe) continue;
                        const uint32_t end = b.firstVertex + b.vertexCount;
                        for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                            if (dstVerts && ((dstVerts[vi].polyFlags >> 19u) & 1u) != 0u) continue;
                            float e[3];
                            toEye(clipPos[vi], e);
                            const float lz = e[0] * F[0] + e[1] * F[1] + e[2] * F[2];
                            minZ = std::min(minZ, lz);
                            maxZ = std::max(maxZ, lz);
                            anyZ = true;
                        }
                    }
                }
                if (!shadowCatcherBatches_.empty() && anyZ) {
                    const float baseMaxZ = hasBaseCasterZ ? baseCasterMaxZ : maxZ;
                    maxZ = std::max(maxZ, baseMaxZ + std::max(maxSpan * 1.50f, sceneSpan * 0.65f));
                }
                if (isRpg3DEnvScene && anyZ) {
                    const float casterMaxZ = maxZ;
                    for (const GroundTriNdc& gt : groundTrisScratch_) {
                        const float* ep[3] = {gt.e0, gt.e1, gt.e2};
                        for (int k = 0; k < 3; ++k) {
                            const float* e = ep[k];
                            if (e[2] > combatFloorRecvMaxW * 2.0f) continue;
                            const float lx = e[0] * R[0] + e[1] * R[1] + e[2] * R[2];
                            const float ly = e[0] * U[0] + e[1] * U[1] + e[2] * U[2];
                            if (lx < cx - halfSpan * 1.25f || lx > cx + halfSpan * 1.25f ||
                                ly < cy - halfSpan * 1.25f || ly > cy + halfSpan * 1.25f) {
                                continue;
                            }
                            const float lz = e[0] * F[0] + e[1] * F[1] + e[2] * F[2];
                            maxZ = std::max(maxZ, std::min(lz, casterMaxZ + maxSpan * 1.15f));
                        }
                    }
                    maxZ = std::max(maxZ, casterMaxZ + maxSpan * 0.50f);
                } else if ((isDqm3DWorld || isSteepTopDown || isRaymanDs) && anyZ) {
                    // Include visible floor receivers inside the shadow frustum so cast shadows
                    // never clip at refZ >= 0.999 (including high jumps in Rayman DS) while keeping 16-bit depth tight.
                    const float casterMaxZ = maxZ;
                    const float zCap = casterMaxZ + maxSpan * (isRaymanDs ? 1.10f : (isSteepTopDown ? 0.85f : 0.95f));
                    for (const DrawBatch& b : batches_) {
                        if (b.wireframe || b.isShadow || b.isBackdropTile || b.blobShadowCandidate) continue;
                        const uint32_t end = b.firstVertex + b.vertexCount;
                        for (uint32_t vi = b.firstVertex; vi < end; ++vi) {
                            if (dstVerts && (((dstVerts[vi].polyFlags >> 20u) & 1u) == 0u ||
                                             ((dstVerts[vi].polyFlags >> 23u) & 1u) != 0u)) {
                                continue;
                            }
                            const float w = clipPos[vi].w;
                            if (w < focusMinW || w > effFocusMaxW * 1.15f) continue;
                            float e[3];
                            toEye(clipPos[vi], e);
                            const float lx = e[0] * R[0] + e[1] * R[1] + e[2] * R[2];
                            const float ly = e[0] * U[0] + e[1] * U[1] + e[2] * U[2];
                            if (lx < cx - halfSpan * 1.15f || lx > cx + halfSpan * 1.15f ||
                                ly < cy - halfSpan * 1.15f || ly > cy + halfSpan * 1.15f) {
                                continue;
                            }
                            const float lz = e[0] * F[0] + e[1] * F[1] + e[2] * F[2];
                            if (lz > maxZ) {
                                maxZ = std::min(lz, zCap);
                            }
                        }
                    }
                    maxZ = std::max(maxZ, casterMaxZ + maxSpan * (isRaymanDs ? 0.45f : 0.35f));
                }
                if (!anyZ || maxZ <= minZ + 1e-6f) {
                    hasSunShadowThisFrame_ = false;
                    useClearImageShadowCatcher_ = false;
                } else {
                    const float zPad = (useClearImageShadowCatcher_ || !shadowCatcherBatches_.empty())
                        ? std::max((maxZ - minZ) * 0.25f, maxSpan * 0.18f)
                        : std::max((maxZ - minZ) * 0.12f, maxSpan * 0.08f);
                    minZ -= zPad;
                    maxZ += zPad;
                    const float invHalf = 1.0f / halfSpan;
                    const float invSpanZ = 1.0f / std::max(maxZ - minZ, sceneSpan * 0.05f);
                    // Column-major 4x4 matrix matching MSL float4x4 * float4(E, 1)
                    float* m = enhUniforms_.sunVP;
                    m[0]  = R[0] * invHalf;  m[1]  = U[0] * invHalf;  m[2]  = F[0] * invSpanZ; m[3]  = 0.0f;
                    m[4]  = R[1] * invHalf;  m[5]  = U[1] * invHalf;  m[6]  = F[1] * invSpanZ; m[7]  = 0.0f;
                    m[8]  = R[2] * invHalf;  m[9]  = U[2] * invHalf;  m[10] = F[2] * invSpanZ; m[11] = 0.0f;
                    m[12] = -cx * invHalf;   m[13] = -cy * invHalf;   m[14] = -minZ * invSpanZ; m[15] = 1.0f;
                }
            }
        }
        if (!didClassifyActors && activeAoMode_ > 0u) {
            classifyActorsForFrame();
        }

        const float modeScale = (activeShadowMode_ >= 2u || activeShadowMode_ == 0u) ? 1.0f : 0.82f;
        enhUniforms_.sunDir[0] = L[0];
        enhUniforms_.sunDir[1] = L[1];
        enhUniforms_.sunDir[2] = L[2];
        enhUniforms_.sunDir[3] = ts.shadowStrength * modeScale;
        enhUniforms_.params[0] = ts.rimStrength * modeScale;          // Subtle Rim Light
        enhUniforms_.params[1] = ts.smoothNormalStrength * modeScale; // Smooth Normal Shading strength
        enhUniforms_.params[2] = 1.0f / float(sunMapSz);
        enhUniforms_.params[3] = texelWorld * ts.normalBiasScale;     // Normal-offset bias
        enhUniforms_.groundUp[0] = W_up[0];
        enhUniforms_.groundUp[1] = W_up[1];
        enhUniforms_.groundUp[2] = W_up[2];
        enhUniforms_.groundUp[3] = ts.sunLift * modeScale;            // Subtle sunlit key lift
        enhUniforms_.shadowTint[0] = ts.shadowTint[0];
        enhUniforms_.shadowTint[1] = ts.shadowTint[1];
        enhUniforms_.shadowTint[2] = ts.shadowTint[2];
        enhUniforms_.shadowTint[3] = ts.backFloor;
        const bool enableVertexAoAtten =
            (activeSunShadows_ || activeSmoothedModels_ || activeAoMode_ > 0u) &&
            (activeVisualTheme_ != 4u) && (activeVisualTheme_ != 5u) && !isSteepTopDown && !isRaymanDs;
        const bool enableSculptedKeyLight =
            (activeVisualTheme_ == 4u || isSteepTopDown || isRaymanDs) && (activeSmoothedModels_ || activeSunShadows_);
        const bool staticEnvLighting =
            isDqm3DWorld || (activeVisualTheme_ == 3u && !isRaymanDs) || isPokemonDs;
        enhUniforms_.flags = (hasSunShadowThisFrame_ ? 1u : 0u) |
                             (activeRimLight_ ? 2u : 0u) |
                             (activeSmoothedModels_ ? 4u : 0u) |
                             ((activeVisualTheme_ == 1u) ? 8u : 0u) |
                             (activeBillboardModels_ ? 16u : 0u) |
                             (enableVertexAoAtten ? 32u : 0u) |
                             (isRpg3DEnvScene ? 64u : 0u) |
                             (useOrthoEye ? 128u : 0u) |
                             (enableSculptedKeyLight ? 256u : 0u) |
                             ((isDqm3DWorld || isSteepTopDown || isRaymanDs) ? 512u : 0u) |
                             (staticEnvLighting ? 1024u : 0u);
        // Scale-invariant camera-distance falloff: exclude distant sky/hills/backdrop from shadow & lighting tint.
        float farStart = wP50 * 1.85f;
        float farEnd = wP50 * 3.40f;
        if (useOrthoEye) {
            farStart = 1e5f;
            farEnd = 2e5f;
        } else if (activeVisualTheme_ == 1u) {
            farStart = racingFocusMaxW * 0.65f;
            farEnd = racingFocusMaxW * 1.10f;
        } else if (activeVisualTheme_ == 2u) {
            // Keep shadows of approaching trees/houses visible well before they reach camera center.
            farStart = wP50 * 2.45f;
            farEnd = wP50 * 4.45f;
        } else if (activeVisualTheme_ == 3u) {
            if (isRaymanDs) {
                farStart = raymanFocusMaxW * 0.85f;
                farEnd = raymanFocusMaxW * 1.28f;
            } else {
                farStart = wP50 * 2.20f;
                farEnd = wP50 * 4.00f;
            }
        } else if (activeVisualTheme_ == 4u) {
            if (isRpg3DEnvScene) {
                // Combat/3D arena: exclude distant backdrop walls while keeping characters, monsters, and near ground crisp.
                farStart = combatFloorRecvMaxW;
                farEnd = combatFloorRecvMaxW * 1.45f;
            } else if (isDqm3DWorld) {
                // Full 3D RPG world (DQM Joker): stable distance falloff covering distant hallway/balcony NPCs.
                farStart = wP50 * 2.50f;
                farEnd = wP50 * 3.65f;
            } else {
                // Pre-rendered 2D exploration: keep full cast shadows across all party members and ground catchers.
                farStart = wP50 * 2.45f;
                farEnd = wP50 * 4.20f;
            }
        }
        enhUniforms_.farStartW = std::max(farStart, 1e-4f);
        enhUniforms_.farEndW = std::max(farEnd, enhUniforms_.farStartW * 1.15f + 1e-3f);
        enhUniforms_.tunnelBlend = (activeVisualTheme_ == 1u) ? smoothTunnelBlend_ : 0.0f;
        enhUniforms_.depthProj[0] = useOrthoEye ? orthoZScale : projAlpha;
        enhUniforms_.depthProj[1] = useOrthoEye ? orthoZCenter : projBeta;
        enhUniforms_.depthProj[2] = (uniforms_.useWBuffer != 0u) ? 1.0f : 0.0f;
        enhUniforms_.depthProj[3] = useClearImage_ ? 0.9992f : std::max(uniforms_.clearDepth - 1e-4f, 0.0f);
    }

    void UpgradePolyInfoToPrivate() {
        const size_t rw = (renderW_ > 0u) ? renderW_ : targetW_;
        const size_t rh = (renderH_ > 0u) ? renderH_ : targetH_;
        if (!polyInfoMemoryless_ || !gRuntime || !gRuntime->Device() || rw == 0 || rh == 0) return;
        MTLTextureDescriptor* td =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                               width:rw
                                                              height:rh
                                                           mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        id<MTLTexture> t = [gRuntime->Device() newTextureWithDescriptor:td];
        if (!t) return;
        t.label = @"DesmumeMetal.3D.PolyInfo";
        gRuntime->TrackResource(t);
        polyInfoTex_ = t;
        polyInfoMemoryless_ = false;
    }

    void UpgradeDepthToPrivate() {
        const size_t rw = (renderW_ > 0u) ? renderW_ : targetW_;
        const size_t rh = (renderH_ > 0u) ? renderH_ : targetH_;
        if (!depthMemoryless_ || !gRuntime || !gRuntime->Device() || rw == 0 || rh == 0) return;
        MTLTextureDescriptor* td =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                               width:rw
                                                              height:rh
                                                           mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        id<MTLTexture> t = [gRuntime->Device() newTextureWithDescriptor:td];
        if (!t) return;
        t.label = @"DesmumeMetal.3D.Depth.0";
        gRuntime->TrackResource(t);
        depthTex_[0] = t;
        depthTex_[1] = nil;
        depthMemoryless_ = false;
    }

    void DemotePolyInfoToMemoryless() {
        const size_t rw = (renderW_ > 0u) ? renderW_ : targetW_;
        const size_t rh = (renderH_ > 0u) ? renderH_ : targetH_;
        if (polyInfoMemoryless_ || !postCopyFastPso_ || !gRuntime || !gRuntime->Device() ||
            rw == 0 || rh == 0) {
            return;
        }
        if ((slotSeq_[0] != 0 && !gRuntime->Is3DComplete(slotSeq_[0])) ||
            (slotSeq_[1] != 0 && !gRuntime->Is3DComplete(slotSeq_[1]))) {
            return;
        }
        MTLTextureDescriptor* td =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                               width:rw
                                                              height:rh
                                                           mipmapped:NO];
        td.storageMode = MTLStorageModeMemoryless;
        td.usage = MTLTextureUsageRenderTarget;
        id<MTLTexture> newPoly = [gRuntime->Device() newTextureWithDescriptor:td];
        if (!newPoly) return;
        newPoly.label = @"DesmumeMetal.3D.PolyInfo.Tile";
        if (polyInfoTex_) gRuntime->UntrackAndDeferRelease(polyInfoTex_);
        polyInfoTex_ = newPoly;
        polyInfoMemoryless_ = true;
    }

    void DemoteDepthToMemoryless() {
        const size_t rw = (renderW_ > 0u) ? renderW_ : targetW_;
        const size_t rh = (renderH_ > 0u) ? renderH_ : targetH_;
        if (depthMemoryless_ || !postCopyFastPso_ || !gRuntime || !gRuntime->Device() ||
            rw == 0 || rh == 0) {
            return;
        }
        if ((slotSeq_[0] != 0 && !gRuntime->Is3DComplete(slotSeq_[0])) ||
            (slotSeq_[1] != 0 && !gRuntime->Is3DComplete(slotSeq_[1]))) {
            return;
        }
        MTLTextureDescriptor* td =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                               width:rw
                                                              height:rh
                                                           mipmapped:NO];
        td.storageMode = MTLStorageModeMemoryless;
        td.usage = MTLTextureUsageRenderTarget;
        id<MTLTexture> newDepth = [gRuntime->Device() newTextureWithDescriptor:td];
        if (!newDepth) return;
        newDepth.label = @"DesmumeMetal.3D.Depth.Tile";
        if (depthTex_[0]) gRuntime->UntrackAndDeferRelease(depthTex_[0]);
        if (depthTex_[1]) gRuntime->UntrackAndDeferRelease(depthTex_[1]);
        depthTex_[0] = newDepth;
        depthTex_[1] = nil;
        depthMemoryless_ = true;
    }

    void ReclaimIdleCpuReadbackBuffers() {
        if (!gRuntime) return;
        for (int i = 0; i < 2; ++i) {
            if (!outColor8888Buf_[i] || slotHasCpuCopy_[i]) continue;
            if (slotSeq_[i] == 0 || gRuntime->Is3DComplete(slotSeq_[i])) {
                gRuntime->UntrackAndDeferRelease(outColor8888Buf_[i]);
                outColor8888Buf_[i] = nil;
            }
        }
    }

    void ReclaimIdle5551Buffer() {
        if (!gRuntime || !outColor5551Buf_ || flush16Cooldown_ > 0u || didWrite5551ThisFrame_) return;
        if ((slotSeq_[0] == 0 || gRuntime->Is3DComplete(slotSeq_[0])) &&
            (slotSeq_[1] == 0 || gRuntime->Is3DComplete(slotSeq_[1]))) {
            gRuntime->UntrackAndDeferRelease(outColor5551Buf_);
            outColor5551Buf_ = nil;
        }
    }

    void ReclaimIdlePostAuxTargets() {
        if (!gRuntime || slotUsedPostTex_[0] || slotUsedPostTex_[1]) return;
        if ((slotSeq_[0] != 0 && !gRuntime->Is3DComplete(slotSeq_[0])) ||
            (slotSeq_[1] != 0 && !gRuntime->Is3DComplete(slotSeq_[1]))) {
            return;
        }
        for (int i = 0; i < 2; ++i) {
            if (postColorTex_[i]) {
                gRuntime->UntrackAndDeferRelease(postColorTex_[i]);
                postColorTex_[i] = nil;
                postColorWritable_[i] = false;
            }
        }
        DemotePolyInfoToMemoryless();
    }

    void EnsureOut5551Buffer() {
        if (outColor5551Buf_ || !gRuntime || !gRuntime->Device() || targetW_ == 0 || targetH_ == 0) return;
        outColor5551Buf_ = [gRuntime->Device() newBufferWithLength:(targetW_ * targetH_ * 2u)
                                                           options:MTLResourceStorageModeShared];
        if (outColor5551Buf_) {
            outColor5551Buf_.label = @"DesmumeMetal.3D.Out5551";
            std::memset(outColor5551Buf_.contents, 0, outColor5551Buf_.length);
            gRuntime->TrackResource(outColor5551Buf_);
        }
    }

    void ReleaseTargets() {
        gRbMetalDirect2D3D.rendererReady = 0;
        if (!gRuntime) return;
        gRuntime->WaitIdle();
        for (int i = 0; i < 2; ++i) {
            if (colorTex_[i]) gRuntime->UntrackAndDeferRelease(colorTex_[i]);
            if (postColorTex_[i]) gRuntime->UntrackAndDeferRelease(postColorTex_[i]);
            if (outColor8888Buf_[i]) gRuntime->UntrackAndDeferRelease(outColor8888Buf_[i]);
            if (indoorProbeBuf_[i]) gRuntime->UntrackAndDeferRelease(indoorProbeBuf_[i]);
            colorTex_[i] = nil;
            postColorTex_[i] = nil;
            postColorWritable_[i] = false;
            outColor8888Buf_[i] = nil;
            indoorProbeBuf_[i] = nil;
            slotIndoorProbePending_[i] = false;
            slotToken_[i] = 0;
            slotSeq_[i] = 0;
            slotReadyEventVal_[i] = 0;
            slotHasCpuCopy_[i] = false;
            slotUsedPostTex_[i] = false;
            slotFusedEnhance_[i] = false;
            slotSuperResActive_[i] = false;
            slotFusedShadowMode_[i] = 0u;
            slotFusedAaPreset_[i] = 0u;
            slotFusedUseWBuffer_[i] = 0u;
            slotFusedClearDepth_[i] = 1.0f;
            slotFusedShW_[i] = 1u;
            slotFusedShH_[i] = 1u;
        }
        if (polyInfoTex_ && !polyInfoMemoryless_) gRuntime->UntrackAndDeferRelease(polyInfoTex_);
        if (depthTex_[0] && !depthMemoryless_) gRuntime->UntrackAndDeferRelease(depthTex_[0]);
        if (depthTex_[1] && !depthMemoryless_) gRuntime->UntrackAndDeferRelease(depthTex_[1]);
        if (outColor5551Buf_) gRuntime->UntrackAndDeferRelease(outColor5551Buf_);
        polyInfoTex_ = nil;
        depthTex_[0] = nil;
        depthTex_[1] = nil;
        stencilTex_ = nil;
        outColor5551Buf_ = nil;
        ReleaseShadowTargets();
        ReleaseSunShadowTargets();
        ReleasePostScratchTex();
        ReleaseSuperResResources();
        ReleaseMsaaTargets();
        ReleaseInFlightTexScratch(0);
        ReleaseInFlightTexScratch(1);
        polyInfoMemoryless_ = false;
        depthMemoryless_ = false;
        hasValidDisp_ = false;
        dispShown_ = false;
        displayDeferred_ = false;
        drawSlot_ = 0;
        dispSlot_ = 0;
        cpuReadbackCooldown_ = 0;
        cpuCopyIdleFrames_ = 0;
        out5551IdleFrames_ = 0;
        postAuxIdleFrames_ = 0;
        shadowIdleFrames_ = 0;
        postScratchIdleFrames_ = 0;
        fusedIdleFrames_ = 0;
        postTexFusedIdleFrames_ = 0;
        smoothGroundUp_[0] = 0.0f;
        smoothGroundUp_[1] = 0.766f;
        smoothGroundUp_[2] = -0.643f;
        hasSmoothGroundUp_ = false;
        lastExpGroundUp_[0] = 0.0f;
        lastExpGroundUp_[1] = 0.643f;
        lastExpGroundUp_[2] = -0.766f;
        hasLastExpGroundUp_ = false;
        prevHas3DGroundFloor_ = false;
        hasPrev3DGroundFloor_ = false;
        clearImageHasFloorDepth_ = false;
        backdropTileBatchesThisFrame_ = 0u;
        indoorSunlessActive_ = false;
        indoorSunlessStreak_ = 0u;
        outdoorSunlitStreak_ = 0u;
        smoothShadowSpan_ = 0.0f;
        shadowSpanBucket_ = 0.0f;
        shadowSpanShrinkFrames_ = 0u;
        smoothTunnelBlend_ = 0.0f;
        rawPolyList_ = nullptr;
        rawVertList_ = nullptr;
        rawVertCount_ = 0u;
        targetW_ = targetH_ = 0;
        renderW_ = renderH_ = 0;
    }

    void EnsureClearImageTextures(uint32_t slot) {
        slot &= 1u;
        if (clearColorTex_[slot] || !gRuntime || !gRuntime->Device()) return;
        id<MTLDevice> dev = gRuntime->Device();
        auto mk = [&](MTLPixelFormat fmt, NSString* lbl) -> id<MTLTexture> {
            MTLTextureDescriptor* td =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                   width:GPU_FRAMEBUFFER_NATIVE_WIDTH
                                                                  height:GPU_FRAMEBUFFER_NATIVE_HEIGHT
                                                               mipmapped:NO];
            td.storageMode = MTLStorageModeShared;
            td.usage = MTLTextureUsageShaderRead;
            id<MTLTexture> t = [dev newTextureWithDescriptor:td];
            if (t) {
                t.label = lbl;
                gRuntime->TrackResource(t);
            }
            return t;
        };
        clearColorTex_[slot] = mk(MTLPixelFormatRGBA8Unorm, @"DesmumeMetal.3D.ClearColor");
        clearDepthTex_[slot] = mk(MTLPixelFormatR32Float, @"DesmumeMetal.3D.ClearDepth");
        clearFogTex_[slot]   = mk(MTLPixelFormatR8Unorm, @"DesmumeMetal.3D.ClearFog");
    }

    bool StageTexUpscalePixels(uint32_t slot,
                               const u32* rgba,
                               uint32_t srcW,
                               uint32_t srcH,
                               bool singleBitAlpha,
                               uint32_t filterMode,
                               size_t& outParamsOffset,
                               size_t& outPixelsOffset) {
        if (!gRuntime || !gRuntime->Device() || !rgba || srcW == 0 || srcH == 0) return false;
        slot &= 1u;
        const size_t alignOff = (texStageOffset_[slot] + 15u) & ~size_t(15u);
        const size_t paramsBytes = sizeof(Nds3DXbrzParams);
        const size_t pixelsBytes = size_t(srcW) * size_t(srcH) * sizeof(uint32_t);
        const size_t needed = alignOff + paramsBytes + pixelsBytes;

        id<MTLBuffer> __strong& buf = texStageBuf_[slot];
        if (!buf || buf.length < needed) {
            const size_t newCap = std::max<size_t>(needed, buf ? (buf.length * 2u) : (256u * 1024u));
            id<MTLBuffer> nextBuf = [gRuntime->Device()
                newBufferWithLength:newCap
                            options:MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined];
            if (!nextBuf) return false;
            nextBuf.label = (slot == 0) ? @"DesmumeMetal.3D.TexStage.0" : @"DesmumeMetal.3D.TexStage.1";
            if (buf && texStageOffset_[slot] > 0) {
                std::memcpy(nextBuf.contents, buf.contents, texStageOffset_[slot]);
            }
            if (buf) gRuntime->UntrackAndDeferRelease(buf);
            buf = nextBuf;
            gRuntime->TrackResource(buf);
        }

        uint8_t* dst = static_cast<uint8_t*>(buf.contents);
        Nds3DXbrzParams params{};
        params.srcW = srcW;
        params.srcH = srcH;
        params.singleBitAlpha = singleBitAlpha ? 1u : 0u;
        params.filterMode = filterMode;
        std::memcpy(dst + alignOff, &params, paramsBytes);
        std::memcpy(dst + alignOff + paramsBytes, rgba, pixelsBytes);

        outParamsOffset = alignOff;
        outPixelsOffset = alignOff + paramsBytes;
        texStageOffset_[slot] = alignOff + paramsBytes + pixelsBytes;
        didStageTexThisFrame_ = true;
        texStageIdleFrames_ = 0u;
        return true;
    }

    void ReclaimIdleTexStageBuffers() {
        if (!gRuntime) return;
        for (int i = 0; i < 2; ++i) {
            if (!texStageBuf_[i]) continue;
            if (slotSeq_[i] == 0 || gRuntime->Is3DComplete(slotSeq_[i])) {
                gRuntime->UntrackAndDeferRelease(texStageBuf_[i]);
                texStageBuf_[i] = nil;
                texStageOffset_[i] = 0;
            }
        }
    }

    id<MTLTexture> ResolveMetalTexture(const POLY& poly,
                                       bool* outIsOpaque,
                                       bool* outIsDarkShadowBlob = nullptr,
                                       bool* outIsAchromaticSoftMask = nullptr,
                                       uint32_t* outTexLumaStats = nullptr) {
        TextureStore* item = texCache.GetTexture(poly.texParam, poly.texPalette);
        if (!item) {
            // TextureCache::GetTexture() is lookup-only and returns NULL on cache miss;
            // allocate and register the TextureStore (mirroring OGLRender / SoftRasterizer).
            item = new TextureStore(poly.texParam, poly.texPalette);
            texCache.Add(item);
        }
        item->ResetCacheAge();
        item->IncreaseCacheUsageCount(1);

        const uint32_t w = item->GetWidth();
        const uint32_t h = item->GetHeight();
        if (w == 0 || h == 0 || w > 1024 || h > 1024) {
            if (outIsOpaque) *outIsOpaque = true;
            if (outIsDarkShadowBlob) *outIsDarkShadowBlob = false;
            if (outIsAchromaticSoftMask) *outIsAchromaticSoftMask = false;
            if (outTexLumaStats) *outTexLumaStats = 0xFF0000FFu;
            return whiteTex_;
        }

        const bool isNativeTex = (activeTexFilterMode_ == 3u);
        uint32_t effScale = isNativeTex ? 1u : activeTexScale_;
        uint32_t effFilter = isNativeTex ? 3u : 2u;
        auto pickUpscalePso = [&](uint32_t scaleVal, uint32_t fMode) -> id<MTLComputePipelineState> {
            if (fMode == 2u) {
                return (scaleVal == 4u)
                           ? (anime4k4xPso_ ?: xbrz4xPso_)
                           : (anime4k2xPso_ ?: xbrz2xPso_);
            }
            return (scaleVal == 4u) ? xbrz4xPso_ : xbrz2xPso_;
        };
        if (effScale == 4u) {
            if (!pickUpscalePso(4u, effFilter) || w * 4u > 2048u || h * 4u > 2048u) {
                effScale = 2u;
            }
        }
        if (effScale == 2u) {
            if (!pickUpscalePso(2u, effFilter) || w * 2u > 2048u || h * 2u > 2048u) {
                effScale = 1u;
            }
        }
        if (effFilter == 2u &&
            ((effScale == 4u && !anime4k4xPso_) || (effScale == 2u && !anime4k2xPso_))) {
            effFilter = 0u;
        }

        const uint32_t dstW = w * effScale;
        const uint32_t dstH = h * effScale;
        const bool useGpuXbrz = (effScale > 1u);

        const TextureCacheKey key = item->GetCacheKey();
        auto it = texMap_.find(key);
        const bool cachedWantMip = (it != texMap_.end()) && useGpuXbrz && it->second.isOpaque &&
                                   (dstW >= 32u) && (dstH >= 32u);
        const bool needReload = (it == texMap_.end()) || item->IsLoadNeeded() ||
                                it->second.width != w || it->second.height != h ||
                                it->second.scale != effScale ||
                                (useGpuXbrz && it->second.filterMode != effFilter) ||
                                it->second.mipmapped != cachedWantMip;

        if (!needReload) {
            it->second.lastUsedFrame = frameCounter_;
            if (outIsOpaque) *outIsOpaque = it->second.isOpaque;
            if (outIsDarkShadowBlob) *outIsDarkShadowBlob = it->second.isDarkShadowBlob;
            if (outIsAchromaticSoftMask) *outIsAchromaticSoftMask = it->second.isAchromaticSoftMask;
            if (outTexLumaStats) *outTexLumaStats = it->second.texLumaStats;
            return it->second.texture ?: whiteTex_;
        }

        const size_t n = size_t(w) * h;
        gDiag.texReloads.fetch_add(1u, std::memory_order_relaxed);
        unpackScratch_.resize(n);
        // TextureStore::Load unpacks TexFormat_32bpp into RGBA8888 (FragmentColor) and clears isLoadNeeded
        item->Load(unpackScratch_.data());

        // Single-pass alpha classification (Early-Z/HSR) + dark blob-shadow texture detection
        uint32_t alphaAnd = 0xFF000000u;
        uint32_t visPx = 0u;
        uint32_t transparentPx = 0u;
        uint32_t sumLuma = 0u;
        uint32_t maxLuma = 0u;
        uint32_t maxChroma = 0u;
        uint32_t darkPx = 0u;
        uint32_t blackPx = 0u;
        uint32_t brightPx = 0u;
        const u32* __restrict px = unpackScratch_.data();
        for (size_t k = 0; k < n; ++k) {
            const uint32_t c0 = px[k];
            alphaAnd &= c0;
            const uint32_t a = (c0 >> 24) & 0xFFu;
            if (a < 16u) {
                transparentPx++;
            } else {
                visPx++;
                const uint32_t r = c0 & 0xFFu;
                const uint32_t g = (c0 >> 8) & 0xFFu;
                const uint32_t b = (c0 >> 16) & 0xFFu;
                const uint32_t lum = (r + 2u * g + b) >> 2u;
                const uint32_t mx = std::max(r, std::max(g, b));
                const uint32_t mn = std::min(r, std::min(g, b));
                sumLuma += lum;
                if (lum > maxLuma) maxLuma = lum;
                if (lum < 76u) darkPx++;
                if (mx <= 6u) blackPx++;
                if (lum >= 128u) brightPx++;
                const uint32_t ch = mx - mn;
                if (ch > maxChroma) maxChroma = ch;
            }
        }
        uint32_t texLumaStats = 0xFF0000FFu;
        if (visPx > 0u) {
            const uint32_t avgL = std::min<uint32_t>(255u, sumLuma / visPx);
            const uint32_t darkQ = std::min<uint32_t>(255u, (darkPx * 255u) / visPx);
            const uint32_t blackQ = std::min<uint32_t>(255u, (blackPx * 255u) / visPx);
            const uint32_t brightQ = std::min<uint32_t>(255u, (brightPx * 255u) / visPx);
            texLumaStats = avgL | (darkQ << 8u) | (blackQ << 16u) | (brightQ << 24u);
        }
        const bool isOpaque = (alphaAnd == 0xFF000000u);
        const bool hasAlphaRim = (transparentPx > 0u) || !isOpaque;
        const bool smallBlobDim = (w <= 64u && h <= 64u);
        const bool isDarkShadowBlob =
            smallBlobDim && hasAlphaRim && visPx > 0u &&
            ((sumLuma / visPx) <= 64u) && (maxLuma <= 128u) && (maxChroma <= 36u);
        const bool isAchromaticSoftMask =
            smallBlobDim && hasAlphaRim && visPx > 0u && (maxChroma <= 28u);
        const bool singleBitAlpha =
            (poly.texParam.PackedFormat == TEXMODE_I2 ||
             poly.texParam.PackedFormat == TEXMODE_I4 ||
             poly.texParam.PackedFormat == TEXMODE_I8 ||
             poly.texParam.PackedFormat == TEXMODE_4X4 ||
             poly.texParam.PackedFormat == TEXMODE_16BPP);

        size_t stagedParamsOff = 0;
        size_t stagedPixelsOff = 0;
        if (useGpuXbrz &&
            !StageTexUpscalePixels(drawSlot_, unpackScratch_.data(), w, h, singleBitAlpha, effFilter,
                                   stagedParamsOff, stagedPixelsOff)) {
            effScale = 1u;
        }

        const uint32_t finalDstW = w * effScale;
        const uint32_t finalDstH = h * effScale;
        const bool finalUseGpuXbrz = (effScale > 1u);
        const bool wantMip = finalUseGpuXbrz && isOpaque && (finalDstW >= 32u) && (finalDstH >= 32u);

        auto makeTex = [&]() -> id<MTLTexture> {
            MTLTextureDescriptor* td =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                   width:finalDstW
                                                                  height:finalDstH
                                                               mipmapped:wantMip];
            td.storageMode = finalUseGpuXbrz ? MTLStorageModePrivate : MTLStorageModeShared;
            // Omit MTLTextureUsageShaderWrite on cached GPU textures to unlock Apple Lossless Compression;
            // mipmapped opaque targets use RenderTarget | ShaderRead for generateMipmapsForTexture:.
            td.usage = wantMip ? (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead)
                               : MTLTextureUsageShaderRead;
            id<MTLTexture> t = [gRuntime->Device() newTextureWithDescriptor:td];
            if (t && gRuntime) {
                gRuntime->TrackResource(t);
            }
            return t;
        };

        auto makeScratchTex = [&]() -> id<MTLTexture> {
            MTLTextureDescriptor* td =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                   width:finalDstW
                                                                  height:finalDstH
                                                               mipmapped:NO];
            td.storageMode = MTLStorageModePrivate;
            td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            id<MTLTexture> t = [gRuntime->Device() newTextureWithDescriptor:td];
            if (t && gRuntime) {
                gRuntime->TrackResource(t);
            }
            return t;
        };

        id<MTLTexture> mtlTex = nil;
        id<MTLTexture> altTex = nil;
        if (it != texMap_.end() && it->second.texture &&
            it->second.width == w && it->second.height == h &&
            it->second.scale == effScale && it->second.mipmapped == wantMip) {
            const bool prev3DBusy = hasValidDisp_ && slotSeq_[dispSlot_] > 0 &&
                                    gRuntime && !gRuntime->Is3DComplete(slotSeq_[dispSlot_]);
            if (prev3DBusy) {
                // Ping-pong to altTexture so animated texture reloads never stall or tear an in-flight 3D frame.
                altTex = it->second.texture;
                mtlTex = it->second.altTexture ?: makeTex();
            } else {
                mtlTex = it->second.texture;
                altTex = it->second.altTexture;
            }
            if (scaledTexBytes_ >= it->second.gpuBytes) {
                scaledTexBytes_ -= it->second.gpuBytes;
            } else {
                scaledTexBytes_ = 0;
            }
        } else {
            if (it != texMap_.end()) {
                if (scaledTexBytes_ >= it->second.gpuBytes) {
                    scaledTexBytes_ -= it->second.gpuBytes;
                } else {
                    scaledTexBytes_ = 0;
                }
                if (gRuntime) {
                    if (it->second.texture) gRuntime->UntrackAndDeferRelease(it->second.texture);
                    if (it->second.altTexture) gRuntime->UntrackAndDeferRelease(it->second.altTexture);
                }
            }
            mtlTex = makeTex();
        }
        if (!mtlTex) {
            if (outIsOpaque) *outIsOpaque = true;
            if (outIsDarkShadowBlob) *outIsDarkShadowBlob = false;
            if (outIsAchromaticSoftMask) *outIsAchromaticSoftMask = false;
            if (outTexLumaStats) *outTexLumaStats = 0xFF0000FFu;
            return whiteTex_;
        }

        if (finalUseGpuXbrz) {
            id<MTLTexture> scratchTex = makeScratchTex();
            if (!scratchTex) {
                if (outIsOpaque) *outIsOpaque = true;
                if (outIsDarkShadowBlob) *outIsDarkShadowBlob = false;
                if (outIsAchromaticSoftMask) *outIsAchromaticSoftMask = false;
                if (outTexLumaStats) *outTexLumaStats = 0xFF0000FFu;
                return whiteTex_;
            }
            inFlightTexScratch_[drawSlot_ & 1u].push_back(scratchTex);
            PendingTexUpscale job{};
            job.dstTex = mtlTex;
            job.scratchTex = scratchTex;
            job.paramsOffset = stagedParamsOff;
            job.pixelsOffset = stagedPixelsOff;
            job.srcW = w;
            job.srcH = h;
            job.dstW = finalDstW;
            job.dstH = finalDstH;
            job.scale = effScale;
            job.filterMode = effFilter;
            job.mipmapped = wantMip;
            if (effFilter == 2u) {
                gDiag.a4kJobs.fetch_add(1u, std::memory_order_relaxed);
            } else if (effFilter == 1u) {
                gDiag.kuwJobs.fetch_add(1u, std::memory_order_relaxed);
            } else {
                gDiag.xbrzJobs.fetch_add(1u, std::memory_order_relaxed);
            }
            if (wantMip) {
                gDiag.mipJobs.fetch_add(1u, std::memory_order_relaxed);
            }
            pendingTexUpscales_.push_back(job);
        } else {
            [mtlTex replaceRegion:MTLRegionMake2D(0, 0, w, h)
                      mipmapLevel:0
                        withBytes:unpackScratch_.data()
                      bytesPerRow:w * 4u];
        }

        uint64_t perTexBytes = uint64_t(finalDstW) * uint64_t(finalDstH) * 4u;
        if (wantMip) {
            perTexBytes += perTexBytes / 3u;
        }
        const uint64_t totalEntryBytes = perTexBytes * (altTex ? 2u : 1u);

        CachedMetalTex entry{};
        entry.texture = mtlTex;
        entry.altTexture = altTex;
        entry.width = w;
        entry.height = h;
        entry.scale = effScale;
        entry.filterMode = effFilter;
        entry.gpuBytes = totalEntryBytes;
        entry.lastUsedFrame = frameCounter_;
        entry.isOpaque = isOpaque;
        entry.mipmapped = wantMip;
        entry.isDarkShadowBlob = isDarkShadowBlob;
        entry.isAchromaticSoftMask = isAchromaticSoftMask;
        entry.texLumaStats = texLumaStats;
        texMap_[key] = entry;
        scaledTexBytes_ += totalEntryBytes;
        if (scaledTexBytes_ > (64u * 1024u * 1024u)) {
            EvictOldTextures(true);
        }
        if (outIsOpaque) *outIsOpaque = isOpaque;
        if (outIsDarkShadowBlob) *outIsDarkShadowBlob = isDarkShadowBlob;
        if (outIsAchromaticSoftMask) *outIsAchromaticSoftMask = isAchromaticSoftMask;
        if (outTexLumaStats) *outTexLumaStats = texLumaStats;
        return mtlTex;
    }

    void EvictOldTextures(bool aggressiveBudget = false) {
        const uint64_t maxAge = aggressiveBudget ? 16u : 180u;
        for (auto it = texMap_.begin(); it != texMap_.end();) {
            const uint64_t age = (frameCounter_ >= it->second.lastUsedFrame)
                                     ? (frameCounter_ - it->second.lastUsedFrame)
                                     : 0u;
            if (age > maxAge) {
                if (scaledTexBytes_ >= it->second.gpuBytes) {
                    scaledTexBytes_ -= it->second.gpuBytes;
                } else {
                    scaledTexBytes_ = 0;
                }
                if (gRuntime) {
                    if (it->second.texture) gRuntime->UntrackAndDeferRelease(it->second.texture);
                    if (it->second.altTexture) gRuntime->UntrackAndDeferRelease(it->second.altTexture);
                }
                it = texMap_.erase(it);
                gDiag.texEvicts.fetch_add(1u, std::memory_order_relaxed);
            } else {
                ++it;
            }
        }
        if (aggressiveBudget && scaledTexBytes_ > (64u * 1024u * 1024u)) {
            struct LruCand {
                TextureCacheKey key;
                uint64_t lastUsed;
            };
            std::vector<LruCand> cands;
            cands.reserve(texMap_.size());
            for (const auto& kv : texMap_) {
                const uint64_t age = (frameCounter_ >= kv.second.lastUsedFrame)
                                         ? (frameCounter_ - kv.second.lastUsedFrame)
                                         : 0u;
                // Never evict textures bound on the current or previous in-flight 3D frame.
                if (age >= 2u) {
                    cands.push_back({kv.first, kv.second.lastUsedFrame});
                }
            }
            std::sort(cands.begin(), cands.end(), [](const LruCand& a, const LruCand& b) {
                return a.lastUsed < b.lastUsed;
            });
            constexpr uint64_t kLruTargetBytes = 48u * 1024u * 1024u;
            for (const LruCand& c : cands) {
                if (scaledTexBytes_ <= kLruTargetBytes) break;
                auto it = texMap_.find(c.key);
                if (it == texMap_.end()) continue;
                if (scaledTexBytes_ >= it->second.gpuBytes) {
                    scaledTexBytes_ -= it->second.gpuBytes;
                } else {
                    scaledTexBytes_ = 0;
                }
                if (gRuntime) {
                    if (it->second.texture) gRuntime->UntrackAndDeferRelease(it->second.texture);
                    if (it->second.altTexture) gRuntime->UntrackAndDeferRelease(it->second.altTexture);
                }
                texMap_.erase(it);
                gDiag.texEvicts.fetch_add(1u, std::memory_order_relaxed);
            }
        }
    }

    void ReleaseInFlightTexScratch(uint32_t slot) {
        slot &= 1u;
        if (gRuntime) {
            for (id<MTLTexture> t : inFlightTexScratch_[slot]) {
                if (t) gRuntime->UntrackAndDeferRelease(t);
            }
        }
        inFlightTexScratch_[slot].clear();
    }

    void ReleaseTextureCache() {
        for (auto& kv : texMap_) {
            if (gRuntime) {
                if (kv.second.texture) gRuntime->UntrackAndDeferRelease(kv.second.texture);
                if (kv.second.altTexture) gRuntime->UntrackAndDeferRelease(kv.second.altTexture);
            }
        }
        texMap_.clear();
        scaledTexBytes_ = 0;
        pendingTexUpscales_.clear();
        ReleaseInFlightTexScratch(0);
        ReleaseInFlightTexScratch(1);
        ReclaimIdleTexStageBuffers();
    }

    bool pipelinesReady_ = false;
    id<MTLRenderPipelineState> geomOpaquePso_ = nil;
    id<MTLRenderPipelineState> geomBlendPso_ = nil;
    id<MTLRenderPipelineState> geomShadowStencilPso_ = nil;
    id<MTLRenderPipelineState> geomOpaqueZBufPso_ = nil;
    id<MTLRenderPipelineState> geomOpaqueZBufNoDiscardPso_ = nil;
    id<MTLRenderPipelineState> geomBlendZBufPso_ = nil;
    id<MTLRenderPipelineState> geomShadowStencilZBufPso_ = nil;
    id<MTLRenderPipelineState> clearImagePso_ = nil;
    id<MTLRenderPipelineState> geomOpaque1MrtPso_ = nil;
    id<MTLRenderPipelineState> geomBlend1MrtPso_ = nil;
    id<MTLRenderPipelineState> geomShadowStencil1MrtPso_ = nil;
    id<MTLRenderPipelineState> geomOpaqueZBuf1MrtPso_ = nil;
    id<MTLRenderPipelineState> geomOpaqueZBufNoDiscard1MrtPso_ = nil;
    id<MTLRenderPipelineState> geomBlendZBuf1MrtPso_ = nil;
    id<MTLRenderPipelineState> geomShadowStencilZBuf1MrtPso_ = nil;
    id<MTLRenderPipelineState> clearImage1MrtPso_ = nil;
    bool msaaPipelinesAttempted_[2] = {false, false};
    id<MTLRenderPipelineState> msaaOpaque1MrtPso_[2] = {nil, nil};
    id<MTLRenderPipelineState> msaaBlend1MrtPso_[2] = {nil, nil};
    id<MTLRenderPipelineState> msaaShadow1MrtPso_[2] = {nil, nil};
    id<MTLRenderPipelineState> msaaOpaqueZBuf1MrtPso_[2] = {nil, nil};
    id<MTLRenderPipelineState> msaaOpaqueZBufNoDiscard1MrtPso_[2] = {nil, nil};
    id<MTLRenderPipelineState> msaaBlendZBuf1MrtPso_[2] = {nil, nil};
    id<MTLRenderPipelineState> msaaShadowZBuf1MrtPso_[2] = {nil, nil};
    id<MTLRenderPipelineState> msaaClearImage1MrtPso_[2] = {nil, nil};
    id<MTLComputePipelineState> postComputePso_ = nil;
    id<MTLComputePipelineState> postComputeTexPso_ = nil;
    id<MTLComputePipelineState> postFogOnlyPso_ = nil;
    id<MTLComputePipelineState> postFogOnlyTexPso_ = nil;
    id<MTLComputePipelineState> postCopyFastPso_ = nil;
    id<MTLComputePipelineState> xbrz2xPso_ = nil;
    id<MTLComputePipelineState> xbrz4xPso_ = nil;
    id<MTLComputePipelineState> anime4k2xPso_ = nil;
    id<MTLComputePipelineState> anime4k4xPso_ = nil;
    id<MTLComputePipelineState> shadowDepthDownPso_ = nil;
    id<MTLComputePipelineState> shadowMapPso_ = nil;
    id<MTLComputePipelineState> shadowBlurHPso_ = nil;
    id<MTLComputePipelineState> shadowBlurVPso_ = nil;
    id<MTLRenderPipelineState> aoMaskOpaquePso_ = nil;
    id<MTLRenderPipelineState> aoMaskAlphaPso_ = nil;
    id<MTLDepthStencilState> dssAoMask_ = nil;
    id<MTLComputePipelineState> mfxLumaPso_ = nil;
    id<MTLComputePipelineState> mfxCoarsePso_ = nil;
    id<MTLComputePipelineState> mfxFinePso_ = nil;
    id<MTLComputePipelineState> mfxUpsampleMvPso_ = nil;
    id<MTLRenderPipelineState> mfxAlphaMergePso_ = nil;
    id<MTLComputePipelineState> postEnhancePso_ = nil;
    id<MTLRenderPipelineState> postEnhanceRenderPso_ = nil;
    bool enhPipelinesAttempted_ = false;
    id<MTLRenderPipelineState> sunDepthOpaquePso_ = nil;
    id<MTLRenderPipelineState> sunDepthAlphaPso_ = nil;
    id<MTLRenderPipelineState> enhOpaquePso_ = nil;
    id<MTLRenderPipelineState> enhOpaqueZBufPso_ = nil;
    id<MTLRenderPipelineState> enhOpaqueZBufNoDiscardPso_ = nil;
    id<MTLRenderPipelineState> enhBlendPso_ = nil;
    id<MTLRenderPipelineState> enhBlendZBufPso_ = nil;
    id<MTLRenderPipelineState> enhOpaque1MrtPso_ = nil;
    id<MTLRenderPipelineState> enhOpaqueZBuf1MrtPso_ = nil;
    id<MTLRenderPipelineState> enhOpaqueZBufNoDiscard1MrtPso_ = nil;
    id<MTLRenderPipelineState> enhBlend1MrtPso_ = nil;
    id<MTLRenderPipelineState> enhBlendZBuf1MrtPso_ = nil;
    id<MTLRenderPipelineState> shadowCatcherPso_ = nil;
    id<MTLRenderPipelineState> shadowCatcherZBufPso_ = nil;
    id<MTLRenderPipelineState> shadowCatcher1MrtPso_ = nil;
    id<MTLRenderPipelineState> shadowCatcherZBuf1MrtPso_ = nil;
    id<MTLDepthStencilState> dssShadowCatcher_ = nil;
    id<MTLRenderPipelineState> clearShadowCatcherPso_ = nil;
    id<MTLRenderPipelineState> clearShadowCatcher1MrtPso_ = nil;
    id<MTLComputePipelineState> indoorProbePso_ = nil;
    id<MTLDepthStencilState> dssClearShadowCatcher_ = nil;
    id<MTLDepthStencilState> dssSunDepth_ = nil;
    id<MTLDepthStencilState> dssOpaque_[4] = {nil, nil, nil, nil};
    id<MTLDepthStencilState> dssTranslucent_[4] = {nil, nil, nil, nil};
    id<MTLDepthStencilState> dssShadowMask_[2] = {nil, nil};
    id<MTLDepthStencilState> dssShadowPass2_[2] = {nil, nil};
    id<MTLDepthStencilState> dssShadowPass3_[2] = {nil, nil};
    id<MTLDepthStencilState> dssShadowPass4_[2] = {nil, nil};
    id<MTLDepthStencilState> dssShadowPass5_[4] = {nil, nil, nil, nil};
    id<MTLDepthStencilState> dssAlwaysWrite_ = nil;

    id<MTLTexture> whiteTex_ = nil;
    id<MTLTexture> dummyFloatTex_ = nil;
    id<MTLTexture> dummySunDepthTex_ = nil;
    id<MTLTexture> colorTex_[2] = {nil, nil};
    id<MTLTexture> postColorTex_[2] = {nil, nil};
    bool postColorWritable_[2] = {false, false};
    id<MTLTexture> postScratchTex_ = nil;
    id<MTLTexture> shadowTexA_[2] = {nil, nil};
    id<MTLTexture> shadowTexB_ = nil;
    id<MTLTexture> aoMaskTex_ = nil;
    id<MTLTexture> aoMaskDepthTex_ = nil;
    id<MTLTexture> mfxInTex_ = nil;
    id<MTLTexture> mfxUpOutTex_ = nil;
    id<MTLTexture> mfxMotionTex_ = nil;
    id<MTLTexture> mfxLuma4Tex_[2] = {nil, nil};
    id<MTLTexture> mfxLuma16Tex_[2] = {nil, nil};
    id<MTLBuffer> mfxCoarseMvBuf_ = nil;
    id<MTLBuffer> mfxFineMvBuf_ = nil;
    id<MTLBuffer> mfxCutCounterBuf_ = nil;
    id<MTLBuffer> mfxCutFlagBuf_[2] = {nil, nil};
    id mfxSpatialScaler_ = nil;
    id<MTLFence> mfxSpatialFence_ = nil;
    id mfxTemporalScaler_ = nil;
    id<MTLFence> mfxTemporalFence_ = nil;
    bool mfxSpatialIsM4_ = false;
    bool mfxTemporalIsM4_ = false;
    size_t mfxInW_ = 0;
    size_t mfxInH_ = 0;
    size_t mfxOutW_ = 0;
    size_t mfxOutH_ = 0;
    bool wantSuperRes3D_ = false;
    bool mfxPrevTemporalValid_ = false;
    bool mfxTemporalForceReset_ = true;
    uint32_t mfxJitterIdx_ = 0;
    uint32_t mfxLumaPhase_ = 0;
    uint32_t mfxPrevVtxCount_ = 0;
    bool slotSuperResActive_[2] = {false, false};
    id<MTLTexture> sunShadowTex_ = nil;
    uint32_t sunShadowTexSize_ = 0u;
    id<MTLTexture> polyInfoTex_ = nil;
    id<MTLTexture> depthTex_[2] = {nil, nil};
    id<MTLTexture> stencilTex_ = nil;
    id<MTLTexture> msaaColorTex_ = nil;
    id<MTLTexture> msaaDepthTex_ = nil;
    id<MTLTexture> msaaStencilTex_ = nil;
    size_t msaaTargetW_ = 0;
    size_t msaaTargetH_ = 0;
    uint32_t msaaTargetSamples_ = 0;
    uint32_t activeMsaaSamples_ = 1;
    uint32_t activeShadowMode_ = 0;
    uint32_t activeSmaaPreset_ = 0;
    uint32_t activeVisualTheme_ = 3;
    uint32_t activeGameProfile_ = METAL3D_GAME_PROFILE_DEFAULT;
    uint32_t activeAoMode_ = 0;
    float activeAoDistance_ = 1.2f;
    bool activeSmoothedModels_ = true;
    bool activeBillboardModels_ = false;
    bool activeSunShadows_ = true;
    bool activeRimLight_ = true;
    id<MTLBuffer> outColor8888Buf_[2] = {nil, nil};
    id<MTLBuffer> outColor5551Buf_ = nil;
    id<MTLBuffer> indoorProbeBuf_[2] = {nil, nil};
    bool slotIndoorProbePending_[2] = {false, false};
    bool polyInfoMemoryless_ = false;
    bool depthMemoryless_ = false;
    uint32_t drawSlot_ = 0;
    uint32_t dispSlot_ = 0;
    bool hasValidDisp_ = false;
    bool dispShown_ = false;
    bool displayDeferred_ = false;
    uint64_t slotToken_[2] = {0, 0};
    uint64_t slotSeq_[2] = {0, 0};
    uint64_t slotReadyEventVal_[2] = {0, 0};
    bool slotHasCpuCopy_[2] = {false, false};
    bool slotUsedPostTex_[2] = {false, false};
    bool slotFusedEnhance_[2] = {false, false};
    uint32_t slotFusedShadowMode_[2] = {0u, 0u};
    uint32_t slotFusedAaPreset_[2] = {0u, 0u};
    uint32_t slotFusedUseWBuffer_[2] = {0u, 0u};
    float slotFusedClearDepth_[2] = {1.0f, 1.0f};
    uint32_t slotFusedShW_[2] = {1u, 1u};
    uint32_t slotFusedShH_[2] = {1u, 1u};
    uint32_t fusedIdleFrames_ = 0;
    uint32_t postTexFusedIdleFrames_ = 0;
    uint32_t cpuReadbackCooldown_ = 0;
    uint32_t cpuCopyIdleFrames_ = 0;
    uint32_t out5551IdleFrames_ = 0;
    uint32_t postAuxIdleFrames_ = 0;
    uint32_t shadowIdleFrames_ = 0;
    uint32_t postScratchIdleFrames_ = 0;
    uint64_t asyncFrameCounter_ = 0;
    uint64_t lastCaptureFrame_ = 0;
    size_t targetW_ = 0;
    size_t targetH_ = 0;
    size_t renderW_ = 0;
    size_t renderH_ = 0;

    id<MTLTexture> clearColorTex_[2] = {nil, nil};
    id<MTLTexture> clearDepthTex_[2] = {nil, nil};
    id<MTLTexture> clearFogTex_[2] = {nil, nil};
    std::vector<uint32_t> clearRgbaScratch_;
    std::vector<float> clearDepthScratch_;
    std::vector<uint8_t> clearFogScratch_;

    id<MTLBuffer> vertexBuf_[2] = {nil, nil};
    id<MTLBuffer> smoothNormalBuf_[2] = {nil, nil};
    id<MTLBuffer> texStageBuf_[2] = {nil, nil};
    std::vector<FlatNormalSlot> flatNormalTable_;
    uint32_t flatNormalGen_ = 0;
    std::vector<CachedTriNormal> triNormalsScratch_;
    std::vector<TransBatchNormalAcc> transBatchNormalScratch_;
    std::vector<BillboardPolySpan> billboardSpans_;
    std::vector<float> casterWs_;
    std::vector<std::pair<double, double>> olsSamplesScratch_;
    std::vector<float> triAreasScratch_;
    std::vector<CachedClipPos> enhClipPos_;
    std::vector<CachedClipPos> sunOffscreenClipPos_;
    std::vector<DrawBatch> sunOffscreenBatches_;
    std::vector<CachedClipPos> shadowCatcherClipPos_;
    std::vector<ShadowCatcherBatch> shadowCatcherBatches_;
    std::vector<GroundTriNdc> groundTrisScratch_;
    std::vector<uint8_t> rawPolyClipState_;
    const POLYLIST* rawPolyList_ = nullptr;
    const VERT* rawVertList_ = nullptr;
    size_t rawVertCount_ = 0u;
    std::vector<uint32_t> packedNormalsScratch_;
    float smoothGroundUp_[3] = {0.0f, 0.766f, -0.643f};
    bool hasSmoothGroundUp_ = false;
    float lastExpGroundUp_[3] = {0.0f, 0.643f, -0.766f};
    bool hasLastExpGroundUp_ = false;
    float lastOrthoZScale_ = 16.0f;
    bool hasLastOrthoZScale_ = false;
    float smoothShadowSpan_ = 0.0f;
    float shadowSpanBucket_ = 0.0f;
    uint32_t shadowSpanShrinkFrames_ = 0u;
    float smoothTunnelBlend_ = 0.0f;
    float playerShadowDirR_ = -0.35f;
    float playerShadowDirF_ = 0.937f;
    uint32_t playerPadActiveFrames_ = 0u;
    uint64_t prevScenePosHash_ = 0u;
    bool hasPrevScenePosHash_ = false;
    Nds3DEnhanceUniforms enhUniforms_{};
    bool hasSunShadowThisFrame_ = false;
    bool hasEnhVertsThisFrame_ = false;
    bool hasActorAoMaskThisFrame_ = false;
    bool actorAoMaskEmptyThisFrame_ = false;
    bool hasShadowVolumeThisFrame_ = false;
    bool allShadowVolumesDarkAchromatic_ = true;
    bool has3DGroundFloor_ = false;
    bool prevHas3DGroundFloor_ = false;
    bool hasPrev3DGroundFloor_ = false;
    bool useClearImageShadowCatcher_ = false;
    bool clearImageHasFloorDepth_ = false;
    bool hasZProjFitThisFrame_ = false;
    uint32_t backdropTileBatchesThisFrame_ = 0u;
    bool indoorSunlessActive_ = false;
    uint32_t indoorSunlessStreak_ = 0u;
    uint32_t outdoorSunlitStreak_ = 0u;
    uint32_t lastCasterWRatioX1000_ = 0u;
    size_t texStageOffset_[2] = {0, 0};
    uint32_t texStageIdleFrames_ = 0;
    bool didStageTexThisFrame_ = false;
    uint32_t activeTexScale_ = 1;
    uint32_t activeTexFilterMode_ = 0;
    uint32_t prevTexScale_ = 1;
    uint32_t prevTexFilterMode_ = 0;
    bool texFilterTrackingInit_ = false;
    uint64_t scaledTexBytes_ = 0;
    std::vector<PendingTexUpscale> pendingTexUpscales_;
    std::vector<id<MTLTexture>> inFlightTexScratch_[2];
    std::vector<DrawBatch> batches_;
    std::vector<u32> unpackScratch_;
    std::unordered_map<TextureCacheKey, CachedMetalTex> texMap_;

    Nds3DFrameUniforms uniforms_{};
    float clearColor_[4] = {0, 0, 0, 0};
    double clearDepth_ = 1.0;
    double clearFogBit_ = 0.0;
    bool useClearImage_ = false;

    uint64_t frameCounter_ = 0;
    uint64_t pendingTimelineVal_ = 0;
    bool pendingFinish_ = false;
    uint32_t flush16Cooldown_ = 0;
    bool didWrite5551ThisFrame_ = false;
};

static void EnsureMetal3DCpuReadbackBridge() {
    if (gActiveRender3D) {
        gActiveRender3D->EnsureCpuReadbackForActiveSlot();
    }
}

static Render3D* Metal3DInit() {
    return new MetalRender3D();
}

static void Metal3DClose() {
    Render3DBaseDestroy();
}

} // namespace

void SetMetal3DRuntime(MetalRuntime* runtime, id<MTLLibrary> library, id<MTLBinaryArchive> archive) {
    gRuntime = runtime;
    gLibrary = library;
    gArchive = archive;
}

void ApplyMetal3DSettings(const Metal3DSettings& settings) {
    std::lock_guard<std::mutex> lk(gSettingsMutex);
    gSettings = settings;
}

uint32_t GetMetal3DLastPolyCount() {
    return gLastPolyCount.load(std::memory_order_relaxed);
}

void NotifyMetal3DMemoryPressure() {
    gPressureFlush.store(true, std::memory_order_release);
}

void WarmupMetal3DEnhancedPipelines() {
    if (gActiveRender3D) {
        gActiveRender3D->WarmupEnhancedPipelines();
    }
}

void SetMetal3DFusedPostEnhanceAllowed(bool allowed) {
    gAllowFusedPostEnhance.store(allowed, std::memory_order_release);
}

void SetMetal3DPlayerPadInput(int8_t dirX, int8_t dirY) {
    const int32_t packed = (int32_t(uint8_t(dirX))) | (int32_t(uint8_t(dirY)) << 8);
    gPlayerPadDir.store(packed, std::memory_order_relaxed);
}

Metal3DDiagSnapshot GetMetal3DDiagSnapshot() {
    Metal3DDiagSnapshot s{};
    s.frames = gDiag.frames.load(std::memory_order_relaxed);
    s.sumVerts = gDiag.sumVerts.load(std::memory_order_relaxed);
    s.sumNoDiscVerts = gDiag.sumNoDiscVerts.load(std::memory_order_relaxed);
    s.sumBatches = gDiag.sumBatches.load(std::memory_order_relaxed);
    s.texReloads = gDiag.texReloads.load(std::memory_order_relaxed);
    s.xbrzJobs = gDiag.xbrzJobs.load(std::memory_order_relaxed);
    s.kuwJobs = gDiag.kuwJobs.load(std::memory_order_relaxed);
    s.a4kJobs = gDiag.a4kJobs.load(std::memory_order_relaxed);
    s.mipJobs = gDiag.mipJobs.load(std::memory_order_relaxed);
    s.texEvicts = gDiag.texEvicts.load(std::memory_order_relaxed);
    s.lastScaledTexBytes = gDiag.lastScaledTexBytes.load(std::memory_order_relaxed);
    s.lastTexScale = gDiag.lastTexScale.load(std::memory_order_relaxed);
    s.lastTexFilter = gDiag.lastTexFilter.load(std::memory_order_relaxed);
    s.lastUseEnh = gDiag.lastUseEnh.load(std::memory_order_relaxed);
    s.lastUse1Mrt = gDiag.lastUse1Mrt.load(std::memory_order_relaxed);
    s.lastShadowMode = gDiag.lastShadowMode.load(std::memory_order_relaxed);
    s.lastAaPreset = gDiag.lastAaPreset.load(std::memory_order_relaxed);
    s.lastFusedEnhance = gDiag.lastFusedEnhance.load(std::memory_order_relaxed);
    s.lastShadowCatcherDiag = gDiag.lastShadowCatcherDiag.load(std::memory_order_relaxed);
    s.lastShadowCatcherDiag2 = gDiag.lastShadowCatcherDiag2.load(std::memory_order_relaxed);
    s.lastSuperResMode = gDiag.lastSuperResMode.load(std::memory_order_relaxed);
    s.lastRenderW = gDiag.lastRenderW.load(std::memory_order_relaxed);
    s.lastRenderH = gDiag.lastRenderH.load(std::memory_order_relaxed);
    return s;
}

Metal3DDirectOutput GetMetal3DDirectOutput() {
    return gActiveRender3D ? gActiveRender3D->GetDirectOutput() : Metal3DDirectOutput{};
}

} // namespace DesmumeMetal

GPU3DInterface gpu3DMetal = {
    "Apple Metal 4",
    DesmumeMetal::Metal3DInit,
    DesmumeMetal::Metal3DClose
};
