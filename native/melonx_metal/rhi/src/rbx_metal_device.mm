// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

#include "rbx_metal_internal.h"

#include <cstdlib>
#include <cstring>
#include <mutex>
#include <unistd.h>

static_assert(sizeof(rbx_metal_caps_t) == 176, "rbx_metal_caps_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_texture_desc_t) == 40, "rbx_metal_texture_desc_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_memory_stats_t) == 128, "rbx_metal_memory_stats_t ABI layout mismatch");

extern "C" __attribute__((used)) const char kRewindBoxMetalRhiMarker[] =
    "RewindBoxMetalRhi 1: native Metal RHI static library";

namespace {

std::mutex g_devicesMutex;
std::unordered_map<uint64_t, rbx_metal::DeviceContext *> g_devices;
uint64_t g_nextDeviceId = 1;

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

void ConfigureLayerLocked(rbx_metal::DeviceContext *ctx, void *caMetalLayer) {
    if (!caMetalLayer) {
        ctx->layer = nil;
        return;
    }
    CAMetalLayer *layer = (__bridge CAMetalLayer *)caMetalLayer;
    layer.device = ctx->device;
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.framebufferOnly = YES;
#if TARGET_OS_IOS || TARGET_OS_OSX
    if ([layer respondsToSelector:@selector(setMaximumDrawableCount:)]) {
        layer.maximumDrawableCount = 3;
    }
#endif
    ctx->layer = layer;
}

} // namespace

namespace rbx_metal {

DeviceContext *FromHandle(rbx_metal_device_t handle) {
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

        auto *ctx = new rbx_metal::DeviceContext();
        ctx->device = device;
        ctx->queue = queue;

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
        if (@available(iOS 18.0, macOS 15.0, *)) {
            caps.supports_residency_sets =
                [device respondsToSelector:@selector(newResidencySetWithDescriptor:error:)] ? 1u : 0u;
        } else {
            caps.supports_residency_sets = 0u;
        }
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
        rbx_metal::UpdatePeakAllocated(ctx);

        uint64_t id = 0;
        {
            std::lock_guard<std::mutex> lock(g_devicesMutex);
            id = g_nextDeviceId++;
            g_devices.emplace(id, ctx);
        }

        *out_device = id;
        if (out_caps) {
            *out_caps = caps;
        }
    }
    return RBX_METAL_OK;
}

void rbx_metal_device_destroy(rbx_metal_device_t device) {
    rbx_metal::DeviceContext *ctx = nullptr;
    {
        std::lock_guard<std::mutex> lock(g_devicesMutex);
        auto it = g_devices.find(device);
        if (it == g_devices.end()) {
            return;
        }
        ctx = it->second;
        g_devices.erase(it);
    }

    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        ctx->textures.clear();
        ctx->buffers.clear();
        rbx_metal::ReleaseAllHeapsLocked(ctx);
        ctx->layer = nil;
        ctx->queue = nil;
        ctx->device = nil;
    }
    delete ctx;
}

rbx_metal_status_t rbx_metal_device_set_layer(
    rbx_metal_device_t device,
    void *ca_metal_layer) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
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
    if (width == 0 || height == 0 || contents_scale <= 0.0f) {
        return RBX_METAL_ERR_INVALID_ARG;
    }
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) {
        return RBX_METAL_ERR_NO_DEVICE;
    }
    std::lock_guard<std::mutex> lock(ctx->mutex);
    CAMetalLayer *layer = ctx->layer;
    if (!layer) {
        return RBX_METAL_ERR_LAYER;
    }
    layer.contentsScale = static_cast<CGFloat>(contents_scale);
    layer.drawableSize = CGSizeMake(static_cast<CGFloat>(width), static_cast<CGFloat>(height));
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
