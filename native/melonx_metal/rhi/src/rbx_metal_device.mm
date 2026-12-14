// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

#include "rbx_metal_internal.h"

#include <cmath>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <unistd.h>

static_assert(sizeof(rbx_metal_caps_t) == 176, "rbx_metal_caps_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_texture_desc_t) == 40, "rbx_metal_texture_desc_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_memory_stats_t) == 160, "rbx_metal_memory_stats_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_texture_view_desc_t) == 40, "rbx_metal_texture_view_desc_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_sampler_desc_t) == 48, "rbx_metal_sampler_desc_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_shader_binding_t) == 24, "rbx_metal_shader_binding_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_shader_compile_desc_t) == 48, "rbx_metal_shader_compile_desc_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_vertex_attrib_t) == 16, "rbx_metal_vertex_attrib_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_vertex_buffer_layout_t) == 16, "rbx_metal_vertex_buffer_layout_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_blend_attachment_t) == 8, "rbx_metal_blend_attachment_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_render_pipeline_desc_t) == 1176, "rbx_metal_render_pipeline_desc_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_depth_stencil_desc_t) == 32, "rbx_metal_depth_stencil_desc_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_viewport_t) == 24, "rbx_metal_viewport_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_scissor_t) == 16, "rbx_metal_scissor_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_color_attachment_t) == 40, "rbx_metal_color_attachment_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_render_pass_desc_t) == 384, "rbx_metal_render_pass_desc_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_present_desc_t) == 56, "rbx_metal_present_desc_t ABI layout mismatch");

extern "C" __attribute__((used)) const char kRewindBoxMetalRhiMarker[] =
    "RewindBoxMetalRhi 1: native Metal RHI static library";

namespace {

std::mutex g_devicesMutex;
std::unordered_map<uint64_t, std::shared_ptr<rbx_metal::DeviceContext>> g_devices;
uint64_t g_nextDeviceId = 1;

static NSString *const kInternalBlitMsl =
@"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct BlitUniforms {\n"
"    float4 srcRect;\n"
"    float4 dstRect;\n"
"    uint2 flags;\n"
"};\n"
"struct BlitOut {\n"
"    float4 pos [[position]];\n"
"    float2 uv;\n"
"};\n"
"vertex BlitOut rbx_blit_vert(uint vid [[vertex_id]], constant BlitUniforms& u [[buffer(0)]]) {\n"
"    float2 corner = float2((vid == 1 || vid == 3) ? 1.0f : 0.0f, (vid >= 2) ? 1.0f : 0.0f);\n"
"    float2 pos01 = mix(u.dstRect.xy, u.dstRect.zw, corner);\n"
"    BlitOut o;\n"
"    o.pos = float4(pos01.x * 2.0f - 1.0f, 1.0f - pos01.y * 2.0f, 0.0f, 1.0f);\n"
"    float2 uvc = corner;\n"
"    if (u.flags.x != 0u) uvc.x = 1.0f - uvc.x;\n"
"    if (u.flags.y != 0u) uvc.y = 1.0f - uvc.y;\n"
"    o.uv = mix(u.srcRect.xy, u.srcRect.zw, uvc);\n"
"    return o;\n"
"}\n"
"fragment float4 rbx_blit_frag(BlitOut in [[stage_in]], texture2d<float> tex [[texture(0)]], sampler samp [[sampler(0)]]) {\n"
"    return tex.sample(samp, in.uv);\n"
"}\n"
"struct ClearUniforms {\n"
"    float4 rect01;\n"
"    float4 color;\n"
"};\n"
"vertex float4 rbx_clear_vert(uint vid [[vertex_id]], constant ClearUniforms& u [[buffer(0)]]) {\n"
"    float2 corner = float2((vid == 1 || vid == 3) ? 1.0f : 0.0f, (vid >= 2) ? 1.0f : 0.0f);\n"
"    float2 pos01 = mix(u.rect01.xy, u.rect01.zw, corner);\n"
"    return float4(pos01.x * 2.0f - 1.0f, 1.0f - pos01.y * 2.0f, 0.0f, 1.0f);\n"
"}\n"
"fragment float4 rbx_clear_frag_float(constant ClearUniforms& u [[buffer(0)]]) {\n"
"    return u.color;\n"
"}\n"
"fragment uint4 rbx_clear_frag_uint(constant ClearUniforms& u [[buffer(0)]]) {\n"
"    return uint4(u.color);\n"
"}\n"
"fragment int4 rbx_clear_frag_sint(constant ClearUniforms& u [[buffer(0)]]) {\n"
"    return int4(u.color);\n"
"}\n";

bool ProbeNoCopyPageAligned(id<MTLDevice> device, uint32_t pageSize) {
    if (!device || pageSize == 0) {
        return false;
    }
    void *ptr = nullptr;
    if (posix_memalign(&ptr, pageSize, pageSize) != 0 || !ptr) {
        return false;
    }
    std::memset(ptr, 0, pageSize);
    bool supported = false;
    @autoreleasepool {
        id<MTLBuffer> buf = [device newBufferWithBytesNoCopy:ptr
                                                      length:pageSize
                                                     options:MTLResourceStorageModeShared
                                                 deallocator:^(void *pointer, NSUInteger) {
                                                     std::free(pointer);
                                                 }];
        if (!buf) {
            std::free(ptr);
            return false;
        }
        supported = true;
        buf = nil;
    }
    return supported;
}

bool ProbeMemorylessRenderTarget(id<MTLDevice> device) {
    if (!device) {
        return false;
    }
    @try {
        MTLTextureDescriptor *desc =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                               width:64
                                                              height:64
                                                           mipmapped:NO];
        desc.usage = MTLTextureUsageRenderTarget;
        desc.storageMode = MTLStorageModeMemoryless;
        id<MTLTexture> tex = [device newTextureWithDescriptor:desc];
        return tex != nil;
    } @catch (NSException *) {
        return false;
    }
}

uint32_t DetectAppleGpuFamily(id<MTLDevice> device) {
    if ([device supportsFamily:MTLGPUFamilyApple9]) return 9;
    if ([device supportsFamily:MTLGPUFamilyApple8]) return 8;
    if ([device supportsFamily:MTLGPUFamilyApple7]) return 7;
    if ([device supportsFamily:MTLGPUFamilyApple6]) return 6;
    if ([device supportsFamily:MTLGPUFamilyApple5]) return 5;
    if ([device supportsFamily:MTLGPUFamilyApple4]) return 4;
    if ([device supportsFamily:MTLGPUFamilyApple3]) return 3;
    if ([device supportsFamily:MTLGPUFamilyApple2]) return 2;
    if ([device supportsFamily:MTLGPUFamilyApple1]) return 1;
    return 0;
}

void ApplyLayerConfigOnMain(CAMetalLayer *layer, id<MTLDevice> dev) {
    if (!layer) return;
    if (!layer.device && dev) {
        layer.device = dev;
    }
    if (layer.pixelFormat == MTLPixelFormatInvalid) {
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    }
#if TARGET_OS_IOS || TARGET_OS_OSX
    if ([layer respondsToSelector:@selector(setMaximumDrawableCount:)] && layer.maximumDrawableCount < 2) {
        layer.maximumDrawableCount = 3;
    }
#endif
#if TARGET_OS_IOS
    if ([layer respondsToSelector:@selector(setAllowsNextDrawableTimeout:)]) {
        layer.allowsNextDrawableTimeout = YES;
    }
#endif
}

void ConfigureLayerLocked(rbx_metal::DeviceContext *ctx, void *caMetalLayer) {
    if (!caMetalLayer) {
        ctx->layer = nil;
        return;
    }
    CAMetalLayer *layer = (__bridge CAMetalLayer *)caMetalLayer;
    ctx->layer = layer;
    id<MTLDevice> dev = ctx->device;
    if ([NSThread isMainThread]) {
        ApplyLayerConfigOnMain(layer, dev);
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            ApplyLayerConfigOnMain(layer, dev);
        });
    }
}

bool InitializeInternalResourcesLocked(rbx_metal::DeviceContext *ctx) {
    ctx->sharedEvent = [ctx->device newSharedEvent];
    if (!ctx->sharedEvent) {
        return false;
    }

    if (@available(iOS 18.0, macOS 15.0, *)) {
        if ([ctx->device respondsToSelector:@selector(newResidencySetWithDescriptor:error:)]) {
            MTLResidencySetDescriptor *rdesc = [[MTLResidencySetDescriptor alloc] init];
            rdesc.label = @"RewindBoxMetalResidency";
            rdesc.initialCapacity = 64;
            NSError *err = nil;
            id<MTLResidencySet> rset = [ctx->device newResidencySetWithDescriptor:rdesc error:&err];
            if (rset) {
                [rset commit];
                [ctx->queue addResidencySet:rset];
                ctx->residencySet = rset;
                ctx->caps.supports_residency_sets = 1u;
            }
        }
    }

    // 1x1 dummy textures across all Metal texture types so unbound slots match MSL types
    MTLTextureDescriptor *dummyTexDesc =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                           width:1
                                                          height:1
                                                       mipmapped:NO];
    dummyTexDesc.usage = MTLTextureUsageShaderRead;
    dummyTexDesc.storageMode = MTLStorageModePrivate;
    ctx->dummyTexture = [ctx->device newTextureWithDescriptor:dummyTexDesc];

    @try {
        MTLTextureDescriptor *d1 = [[MTLTextureDescriptor alloc] init];
        d1.textureType = MTLTextureType1D;
        d1.pixelFormat = MTLPixelFormatRGBA8Unorm;
        d1.width = 1;
        d1.height = 1;
        d1.depth = 1;
        d1.mipmapLevelCount = 1;
        d1.usage = MTLTextureUsageShaderRead;
        d1.storageMode = MTLStorageModePrivate;
        ctx->dummyTex1D = [ctx->device newTextureWithDescriptor:d1];

        d1.textureType = MTLTextureType1DArray;
        d1.arrayLength = 1;
        ctx->dummyTex1DArray = [ctx->device newTextureWithDescriptor:d1];

        MTLTextureDescriptor *d2a = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                       width:1
                                                                                      height:1
                                                                                   mipmapped:NO];
        d2a.textureType = MTLTextureType2DArray;
        d2a.arrayLength = 1;
        d2a.usage = MTLTextureUsageShaderRead;
        d2a.storageMode = MTLStorageModePrivate;
        ctx->dummyTex2DArray = [ctx->device newTextureWithDescriptor:d2a];

        MTLTextureDescriptor *d3 = [[MTLTextureDescriptor alloc] init];
        d3.textureType = MTLTextureType3D;
        d3.pixelFormat = MTLPixelFormatRGBA8Unorm;
        d3.width = 1;
        d3.height = 1;
        d3.depth = 1;
        d3.mipmapLevelCount = 1;
        d3.usage = MTLTextureUsageShaderRead;
        d3.storageMode = MTLStorageModePrivate;
        ctx->dummyTex3D = [ctx->device newTextureWithDescriptor:d3];

        MTLTextureDescriptor *dc = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                         size:1
                                                                                    mipmapped:NO];
        dc.usage = MTLTextureUsageShaderRead;
        dc.storageMode = MTLStorageModePrivate;
        ctx->dummyTexCube = [ctx->device newTextureWithDescriptor:dc];

        dc.textureType = MTLTextureTypeCubeArray;
        dc.arrayLength = 1;
        ctx->dummyTexCubeArray = [ctx->device newTextureWithDescriptor:dc];

        NSUInteger msSamples = [ctx->device supportsTextureSampleCount:4] ? 4 :
                               ([ctx->device supportsTextureSampleCount:2] ? 2 : 0);
        if (msSamples >= 2) {
            MTLTextureDescriptor *dms = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                           width:1
                                                                                          height:1
                                                                                       mipmapped:NO];
            dms.textureType = MTLTextureType2DMultisample;
            dms.sampleCount = msSamples;
            dms.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
            dms.storageMode = MTLStorageModePrivate;
            ctx->dummyTex2DMs = [ctx->device newTextureWithDescriptor:dms];

            dms.textureType = MTLTextureType2DMultisampleArray;
            dms.arrayLength = 1;
            ctx->dummyTex2DMsArray = [ctx->device newTextureWithDescriptor:dms];
        }
    } @catch (NSException *) {
        // Keep best-effort dummy fallbacks
    }

    // Dummy nearest + linear samplers
    MTLSamplerDescriptor *nearDesc = [[MTLSamplerDescriptor alloc] init];
    nearDesc.minFilter = MTLSamplerMinMagFilterNearest;
    nearDesc.magFilter = MTLSamplerMinMagFilterNearest;
    nearDesc.mipFilter = MTLSamplerMipFilterNotMipmapped;
    nearDesc.sAddressMode = MTLSamplerAddressModeClampToEdge;
    nearDesc.tAddressMode = MTLSamplerAddressModeClampToEdge;
    nearDesc.rAddressMode = MTLSamplerAddressModeClampToEdge;
    nearDesc.supportArgumentBuffers = YES;
    ctx->nearestSampler = [ctx->device newSamplerStateWithDescriptor:nearDesc];
    ctx->dummySampler = ctx->nearestSampler;

    MTLSamplerDescriptor *linDesc = [[MTLSamplerDescriptor alloc] init];
    linDesc.minFilter = MTLSamplerMinMagFilterLinear;
    linDesc.magFilter = MTLSamplerMinMagFilterLinear;
    linDesc.mipFilter = MTLSamplerMipFilterNotMipmapped;
    linDesc.sAddressMode = MTLSamplerAddressModeClampToEdge;
    linDesc.tAddressMode = MTLSamplerAddressModeClampToEdge;
    linDesc.rAddressMode = MTLSamplerAddressModeClampToEdge;
    linDesc.supportArgumentBuffers = YES;
    ctx->linearSampler = [ctx->device newSamplerStateWithDescriptor:linDesc];

    // Zero buffer (>= 64 KiB, aligned for TextureBuffer) for IsZero attributes / fallback bindings + dummy texture buffer
    NSUInteger tbMinAlign = [ctx->device minimumTextureBufferAlignmentForPixelFormat:MTLPixelFormatRGBA8Unorm];
    NSUInteger linMinAlign = [ctx->device minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatRGBA8Unorm];
    NSUInteger tbAlign = std::max<NSUInteger>(16u, std::max(tbMinAlign, linMinAlign));
    NSUInteger dummyBpr = ((16u * 4u + tbAlign - 1u) / tbAlign) * tbAlign;
    NSUInteger zeroBufLen = std::max<NSUInteger>(65536u, dummyBpr);
    std::vector<uint8_t> zeros(zeroBufLen, 0u);
    ctx->zeroBuffer = [ctx->device newBufferWithBytes:zeros.data()
                                               length:zeroBufLen
                                              options:MTLResourceStorageModeShared];
    if (ctx->zeroBuffer) {
        @try {
            MTLTextureDescriptor *tbd =
                [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                       width:16
                                                             resourceOptions:MTLResourceStorageModeShared
                                                                       usage:MTLTextureUsageShaderRead];
            ctx->dummyTexBuffer = [ctx->zeroBuffer newTextureWithDescriptor:tbd offset:0 bytesPerRow:dummyBpr];
        } @catch (NSException *) {
            ctx->dummyTexBuffer = nil;
        }
    }

    // Shared visibilityResultBuffer for hardware occlusion queries
    ctx->visibilityBuffer = [ctx->device newBufferWithLength:rbx_metal::kMaxOcclusionQuerySlots * sizeof(uint64_t)
                                                     options:MTLResourceStorageModeShared];
    ctx->visibilitySlotInUse.assign(rbx_metal::kMaxOcclusionQuerySlots, 0u);

    // Internal blit / present shader library
    NSError *libErr = nil;
    MTLCompileOptions *opts = [[MTLCompileOptions alloc] init];
    ctx->internalLib = [ctx->device newLibraryWithSource:kInternalBlitMsl options:opts error:&libErr];
    if (ctx->internalLib) {
        ctx->blitVertFn = [ctx->internalLib newFunctionWithName:@"rbx_blit_vert"];
        ctx->blitFragFn = [ctx->internalLib newFunctionWithName:@"rbx_blit_frag"];
        ctx->clearVertFn = [ctx->internalLib newFunctionWithName:@"rbx_clear_vert"];
        ctx->clearFragFloatFn = [ctx->internalLib newFunctionWithName:@"rbx_clear_frag_float"];
        ctx->clearFragUintFn = [ctx->internalLib newFunctionWithName:@"rbx_clear_frag_uint"];
        ctx->clearFragSintFn = [ctx->internalLib newFunctionWithName:@"rbx_clear_frag_sint"];
    }

    if (ctx->dummyTexture) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->dummyTexture);
    if (ctx->dummyTex1D) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->dummyTex1D);
    if (ctx->dummyTex1DArray) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->dummyTex1DArray);
    if (ctx->dummyTex2DArray) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->dummyTex2DArray);
    if (ctx->dummyTex3D) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->dummyTex3D);
    if (ctx->dummyTexCube) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->dummyTexCube);
    if (ctx->dummyTexCubeArray) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->dummyTexCubeArray);
    if (ctx->dummyTex2DMs) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->dummyTex2DMs);
    if (ctx->dummyTex2DMsArray) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->dummyTex2DMsArray);
    if (ctx->dummyTexBuffer) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->dummyTexBuffer);
    if (ctx->zeroBuffer) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->zeroBuffer);
    if (ctx->visibilityBuffer) rbx_metal::TrackResidencyResourceLocked(ctx, ctx->visibilityBuffer);
    return ctx->dummyTexture && ctx->dummySampler && ctx->zeroBuffer && ctx->visibilityBuffer;
}

} // namespace

namespace rbx_metal {

DeviceContext *FromHandle(rbx_metal_device_t handle) {
    if (handle == 0) {
        return nullptr;
    }
    std::lock_guard<std::mutex> lock(g_devicesMutex);
    auto it = g_devices.find(handle);
    return it != g_devices.end() ? it->second.get() : nullptr;
}

std::shared_ptr<DeviceContext> AcquireDevice(rbx_metal_device_t handle) {
    if (handle == 0) {
        return nullptr;
    }
    std::lock_guard<std::mutex> lock(g_devicesMutex);
    auto it = g_devices.find(handle);
    return it != g_devices.end() ? it->second : nullptr;
}

void UpdatePeakAllocated(DeviceContext *ctx) {
    uint64_t current = static_cast<uint64_t>([ctx->device currentAllocatedSize]);
    uint64_t observed = ctx->peakAllocatedBytes.load(std::memory_order_relaxed);
    while (current > observed &&
           !ctx->peakAllocatedBytes.compare_exchange_weak(
               observed, current, std::memory_order_relaxed)) {
    }
}

} // namespace rbx_metal

extern "C" {

uint32_t rbx_metal_abi_version(void) {
    (void)kRewindBoxMetalRhiMarker[0];
    return RBX_METAL_RHI_ABI_VERSION;
}

rbx_metal_status_t rbx_metal_device_create(
    void *ca_metal_layer,
    rbx_metal_device_t *out_device,
    rbx_metal_caps_t *out_caps) {
    if (!out_device) {
        return RBX_METAL_ERR_INVALID_ARG;
    }
    *out_device = 0;

    @autoreleasepool {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (!device) {
            return RBX_METAL_ERR_NO_DEVICE;
        }
        id<MTLCommandQueue> queue = [device newCommandQueueWithMaxCommandBufferCount:64];
        if (!queue) {
            queue = [device newCommandQueue];
        }
        if (!queue) {
            return RBX_METAL_ERR_INTERNAL;
        }

        auto ctxSp = std::make_shared<rbx_metal::DeviceContext>();
        rbx_metal::DeviceContext *ctx = ctxSp.get();
        ctx->device = device;
        ctx->queue = queue;
        ctx->asyncState->inFlightFramesSem = dispatch_semaphore_create(rbx_metal::kMaxFramesInFlight);

        long osPage = sysconf(_SC_PAGESIZE);
        uint32_t pageSize = osPage > 0 ? static_cast<uint32_t>(osPage) : 16384u;

        rbx_metal_caps_t caps{};
        caps.abi_version = RBX_METAL_RHI_ABI_VERSION;
        uint64_t maxBufBytes = static_cast<uint64_t>([device maxBufferLength]);
        caps.max_buffer_length_mb = static_cast<uint32_t>(maxBufBytes / (1024ull * 1024ull));
        uint32_t gpuFamily = DetectAppleGpuFamily(device);
        caps.gpu_family_apple = gpuFamily;
        caps.max_texture_2d_size = (gpuFamily >= 3 || [device supportsFamily:MTLGPUFamilyMac2]) ? 16384u : 8192u;
        caps.max_texture_3d_size = 2048u;
        caps.max_texture_layers = 2048u;
        caps.page_size_bytes = pageSize;
        caps.argument_buffers_tier =
            ([device argumentBuffersSupport] >= MTLArgumentBuffersTier2) ? 2u : 1u;
        caps.recommended_max_working_set_bytes =
            static_cast<uint64_t>([device recommendedMaxWorkingSetSize]);
        caps.has_unified_memory = [device hasUnifiedMemory] ? 1u : 0u;
        caps.supports_nocopy_16k = ProbeNoCopyPageAligned(device, pageSize) ? 1u : 0u;
        caps.supports_memoryless_rt = ProbeMemorylessRenderTarget(device) ? 1u : 0u;
        caps.supports_residency_sets = 0u;
        caps.supports_astc = [device supportsFamily:MTLGPUFamilyApple2] ? 1u : 0u;
#if TARGET_OS_OSX
        caps.supports_bc_formats = [device supportsBCTextureCompression] ? 1u : 0u;
#else
        caps.supports_bc_formats = 0u;
#endif
        caps.supports_barycentric = [device supportsShaderBarycentricCoordinates] ? 1u : 0u;
        caps.supports_shader_bfloat16 = 0u;

        const char *nameUtf8 = device.name ? [device.name UTF8String] : "Apple Metal GPU";
        if (nameUtf8) {
            std::strncpy(caps.device_name, nameUtf8, sizeof(caps.device_name) - 1);
            caps.device_name[sizeof(caps.device_name) - 1] = '\0';
        }

        ctx->caps = caps;
        ConfigureLayerLocked(ctx, ca_metal_layer);
        if (!InitializeInternalResourcesLocked(ctx)) {
            return RBX_METAL_ERR_INTERNAL;
        }
        {
            std::lock_guard<std::mutex> lock(ctx->mutex);
            rbx_metal::CommitResidencyIfNeededLocked(ctx, true);
        }
        caps = ctx->caps;
        rbx_metal::UpdatePeakAllocated(ctx);

        {
            std::weak_ptr<rbx_metal::DeviceContext> weakCtx = ctxSp;
            std::shared_ptr<rbx_metal::AsyncDeviceState> asyncState = ctx->asyncState;
            NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
            id obsBg = [nc addObserverForName:@"UIApplicationDidEnterBackgroundNotification"
                                       object:nil
                                        queue:nil
                                   usingBlock:^(NSNotification *) {
                if (!asyncState || asyncState->destroyed.load(std::memory_order_acquire)) return;
                asyncState->backgrounded.store(true, std::memory_order_release);
                std::shared_ptr<rbx_metal::DeviceContext> lockedCtx = weakCtx.lock();
                if (!lockedCtx) return;
                id<MTLCommandBuffer> pendingCmd = nil;
                {
                    std::lock_guard<std::mutex> lk(lockedCtx->mutex);
                    if (lockedCtx->activeCmd) {
                        rbx_metal::EndActiveEncodersLocked(lockedCtx.get());
                        lockedCtx->activeCmd = nil;
                    }
                    pendingCmd = lockedCtx->lastSubmittedCmd;
                    lockedCtx->lastSubmittedCmd = nil;
                }
                if (pendingCmd) {
                    [pendingCmd waitUntilCompleted];
                }
            }];
            id obsFg = [nc addObserverForName:@"UIApplicationWillEnterForegroundNotification"
                                       object:nil
                                        queue:nil
                                   usingBlock:^(NSNotification *) {
                if (!asyncState || asyncState->destroyed.load(std::memory_order_acquire)) return;
                asyncState->backgrounded.store(false, std::memory_order_release);
                asyncState->memoryWarningActive.store(false, std::memory_order_release);
            }];
            id obsAct = [nc addObserverForName:@"UIApplicationDidBecomeActiveNotification"
                                        object:nil
                                         queue:nil
                                    usingBlock:^(NSNotification *) {
                if (!asyncState || asyncState->destroyed.load(std::memory_order_acquire)) return;
                asyncState->backgrounded.store(false, std::memory_order_release);
            }];
            id obsMem = [nc addObserverForName:@"UIApplicationDidReceiveMemoryWarningNotification"
                                        object:nil
                                         queue:nil
                                    usingBlock:^(NSNotification *) {
                if (!asyncState || asyncState->destroyed.load(std::memory_order_acquire)) return;
                asyncState->memoryWarningActive.store(true, std::memory_order_release);
                asyncState->pendingMemoryTrim.store(true, std::memory_order_release);
            }];
            if (obsBg) ctx->notificationObservers.push_back(obsBg);
            if (obsFg) ctx->notificationObservers.push_back(obsFg);
            if (obsAct) ctx->notificationObservers.push_back(obsAct);
            if (obsMem) ctx->notificationObservers.push_back(obsMem);
        }

        uint64_t id = 0;
        {
            std::lock_guard<std::mutex> lock(g_devicesMutex);
            id = g_nextDeviceId++;
            g_devices.emplace(id, std::move(ctxSp));
        }

        *out_device = id;
        if (out_caps) {
            *out_caps = caps;
        }
    }
    return RBX_METAL_OK;
}

void rbx_metal_device_destroy(rbx_metal_device_t device) {
    std::shared_ptr<rbx_metal::DeviceContext> ctxSp;
    {
        std::lock_guard<std::mutex> lock(g_devicesMutex);
        auto it = g_devices.find(device);
        if (it == g_devices.end()) {
            return;
        }
        ctxSp = std::move(it->second);
        g_devices.erase(it);
    }
    rbx_metal::DeviceContext *ctx = ctxSp.get();
    if (!ctx) return;

    @autoreleasepool {
        {
            NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
            std::vector<id> observers;
            {
                std::lock_guard<std::mutex> lock(ctx->mutex);
                observers.swap(ctx->notificationObservers);
            }
            for (id obs : observers) {
                if (obs) [nc removeObserver:obs];
            }
        }

        id<MTLCommandBuffer> pendingLastCmd = nil;
        {
            std::lock_guard<std::mutex> lock(ctx->mutex);
            ctx->compileCancelEpoch.fetch_add(1u, std::memory_order_relaxed);
            rbx_metal::CommitActiveCommandBufferLocked(ctx, true);
            pendingLastCmd = ctx->lastSubmittedCmd;
            ctx->lastSubmittedCmd = nil;
        }
        if (pendingLastCmd) {
            [pendingLastCmd waitUntilCompleted];
            pendingLastCmd = nil;
        }
        if (ctx->asyncState) {
            ctx->asyncState->destroyed.store(true, std::memory_order_release);
            for (int i = 0; i < 2000 && ctx->asyncState->inFlightHandlers.load(std::memory_order_acquire) > 0u; ++i) {
                usleep(1000);
            }
        }

        std::lock_guard<std::mutex> lock(ctx->mutex);
        if (ctx->asyncState) {
            {
                std::lock_guard<std::mutex> ringLock(ctx->asyncState->argRingPoolMutex);
                for (id<MTLBuffer> b : ctx->asyncState->argRingFree) {
                    if (b) {
                        [b setPurgeableState:MTLPurgeableStateNonVolatile];
                        rbx_metal::UntrackResidencyResourceLocked(ctx, b);
                    }
                }
                ctx->asyncState->argRingFree.clear();
            }
            {
                std::lock_guard<std::mutex> upLock(ctx->asyncState->uploadRingPoolMutex);
                for (id<MTLBuffer> b : ctx->asyncState->uploadRingFree) {
                    if (b) {
                        [b setPurgeableState:MTLPurgeableStateNonVolatile];
                        rbx_metal::UntrackResidencyResourceLocked(ctx, b);
                    }
                }
                ctx->asyncState->uploadRingFree.clear();
            }
            if (ctx->asyncState->inFlightFramesSem) {
                for (uint32_t k = 0u; k < rbx_metal::kMaxFramesInFlight; ++k) {
                    dispatch_semaphore_signal(ctx->asyncState->inFlightFramesSem);
                }
                ctx->asyncState->inFlightFramesSem = nil;
            }
        }
        for (id<MTLBuffer> b : ctx->argRingInFlight) {
            if (b) rbx_metal::UntrackResidencyResourceLocked(ctx, b);
        }
        ctx->argRingInFlight.clear();
        if (ctx->argRingActive) {
            rbx_metal::UntrackResidencyResourceLocked(ctx, ctx->argRingActive);
            ctx->argRingActive = nil;
        }
        ctx->argRingOffset = 0;

        for (id<MTLBuffer> b : ctx->uploadRingInFlight) {
            if (b) rbx_metal::UntrackResidencyResourceLocked(ctx, b);
        }
        ctx->uploadRingInFlight.clear();
        if (ctx->uploadRingActive) {
            rbx_metal::UntrackResidencyResourceLocked(ctx, ctx->uploadRingActive);
            ctx->uploadRingActive = nil;
        }
        ctx->uploadRingOffset = 0;

        ctx->queries.clear();
        ctx->resourceArrays.clear();
        ctx->pipelines.clear();
        ctx->sharedRenderPsos.clear();
        ctx->shaders.clear();
        ctx->compiledShaderCache.clear();
        ctx->archives.clear();
        ctx->samplers.clear();
        ctx->textures.clear();
        ctx->buffers.clear();
        ctx->depthStencilCache.clear();
        ctx->blitPipelines.clear();
        ctx->deferredResidencyRemovals.clear();
        ctx->residencyRefcounts.clear();
        rbx_metal::ReleaseAllHeapsLocked(ctx);

        if (@available(iOS 18.0, macOS 15.0, *)) {
            if (ctx->residencySet && ctx->queue) {
                id<MTLResidencySet> rset = (id<MTLResidencySet>)ctx->residencySet;
                [ctx->queue removeResidencySet:rset];
                [rset removeAllAllocations];
                [rset commit];
            }
        }
        ctx->residencySet = nil;
        ctx->blitFragFn = nil;
        ctx->blitVertFn = nil;
        ctx->internalLib = nil;
        ctx->nearestSampler = nil;
        ctx->linearSampler = nil;
        ctx->dummySampler = nil;
        ctx->dummyTexture = nil;
        ctx->dummyTex1D = nil;
        ctx->dummyTex1DArray = nil;
        ctx->dummyTex2DArray = nil;
        ctx->dummyTex3D = nil;
        ctx->dummyTexCube = nil;
        ctx->dummyTexCubeArray = nil;
        ctx->dummyTex2DMs = nil;
        ctx->dummyTex2DMsArray = nil;
        ctx->dummyTexBuffer = nil;
        ctx->zeroBuffer = nil;
        ctx->visibilityBuffer = nil;
        ctx->sharedEvent = nil;
        ctx->layer = nil;
        ctx->queue = nil;
        ctx->device = nil;
    }
}

rbx_metal_status_t rbx_metal_device_set_layer(
    rbx_metal_device_t device,
    void *ca_metal_layer) {
    std::shared_ptr<rbx_metal::DeviceContext> ctxSp = rbx_metal::AcquireDevice(device);
    rbx_metal::DeviceContext *ctx = ctxSp.get();
    if (!ctx) {
        return RBX_METAL_ERR_NO_DEVICE;
    }
    std::lock_guard<std::mutex> lock(ctx->mutex);
    ConfigureLayerLocked(ctx, ca_metal_layer);
    return RBX_METAL_OK;
}

rbx_metal_status_t rbx_metal_device_resize_layer(
    rbx_metal_device_t device,
    uint32_t width,
    uint32_t height,
    float contents_scale) {
    if (width == 0 || height == 0 || !std::isfinite(contents_scale) || contents_scale <= 0.0f) {
        return RBX_METAL_ERR_INVALID_ARG;
    }
    std::shared_ptr<rbx_metal::DeviceContext> ctxSp = rbx_metal::AcquireDevice(device);
    rbx_metal::DeviceContext *ctx = ctxSp.get();
    if (!ctx) {
        return RBX_METAL_ERR_NO_DEVICE;
    }
    CAMetalLayer *layer = nil;
    {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        layer = ctx->layer;
    }
    if (!layer) {
        return RBX_METAL_ERR_LAYER;
    }
    CGFloat targetW = static_cast<CGFloat>(width);
    CGFloat targetH = static_cast<CGFloat>(height);
    CGFloat targetScale = static_cast<CGFloat>(contents_scale);
    auto applyResize = ^{
        if (std::fabs(static_cast<double>(layer.contentsScale - targetScale)) > 0.01) {
            layer.contentsScale = targetScale;
        }
        CGSize cur = layer.drawableSize;
        if (std::fabs(static_cast<double>(cur.width - targetW)) >= 0.5 ||
            std::fabs(static_cast<double>(cur.height - targetH)) >= 0.5) {
            layer.drawableSize = CGSizeMake(targetW, targetH);
        }
    };
    if ([NSThread isMainThread]) {
        applyResize();
    } else {
        dispatch_async(dispatch_get_main_queue(), applyResize);
    }
    return RBX_METAL_OK;
}

rbx_metal_status_t rbx_metal_device_present_clear_probe(
    rbx_metal_device_t device,
    float r,
    float g,
    float b,
    float a) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) {
        return RBX_METAL_ERR_NO_DEVICE;
    }
    @autoreleasepool {
        id<MTLCommandQueue> queue = nil;
        CAMetalLayer *layer = nil;
        {
            std::lock_guard<std::mutex> lock(ctx->mutex);
            rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
            queue = ctx->queue;
            layer = ctx->layer;
        }
        if (!queue) {
            return RBX_METAL_ERR_NO_DEVICE;
        }
        if (!layer) {
            return RBX_METAL_ERR_LAYER;
        }
        id<CAMetalDrawable> drawable = [layer nextDrawable];
        if (!drawable) {
            return RBX_METAL_ERR_LAYER;
        }
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = drawable.texture;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(r, g, b, a);

        id<MTLCommandBuffer> cmd = [queue commandBuffer];
        if (!cmd) {
            return RBX_METAL_ERR_INTERNAL;
        }
        id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:pass];
        if (!enc) {
            return RBX_METAL_ERR_INTERNAL;
        }
        [enc endEncoding];
        [cmd presentDrawable:drawable];
        [cmd commit];
        [cmd waitUntilCompleted];
        rbx_metal::UpdatePeakAllocated(ctx);
        return cmd.status == MTLCommandBufferStatusCompleted ? RBX_METAL_OK : RBX_METAL_ERR_INTERNAL;
    }
}

} // extern "C"
