// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

#include "rbx_metal_internal.h"

#import <objc/message.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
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
static_assert(sizeof(rbx_metal_stage_arg_item_t) == 32, "rbx_metal_stage_arg_item_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_vb_bind_t) == 24, "rbx_metal_vb_bind_t ABI layout mismatch");
static_assert(sizeof(rbx_metal_draw_submit_t) == 248, "rbx_metal_draw_submit_t ABI layout mismatch");

extern "C" __attribute__((used)) const char kRewindBoxMetalRhiMarker[] =
    "RewindBoxMetalRhi 1: native Metal RHI static library";

namespace {

struct DeviceSlot {
    uint64_t id = 0u;
    std::shared_ptr<rbx_metal::DeviceContext> ctx;
};

std::mutex g_devicesMutex;
std::vector<DeviceSlot> g_devices;
uint64_t g_nextDeviceId = 1;
std::atomic<uint64_t> g_nextDeviceInstanceId{1u};
std::atomic<uint64_t> g_fastDeviceId{0u};
std::atomic<rbx_metal::DeviceContext *> g_fastDevicePtr{nullptr};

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
"fragment float4 rbx_present_frag(BlitOut in [[stage_in]], texture2d<float> tex [[texture(0)]], sampler samp [[sampler(0)]]) {\n"
"    float4 c = tex.sample(samp, in.uv);\n"
"    return float4(c.rgb, 1.0f);\n"
"}\n"
"fragment float4 rbx_blit_ms_frag(BlitOut in [[stage_in]], texture2d_ms<float> tex [[texture(0)]]) {\n"
"    uint2 dims = uint2(max(tex.get_width(), 1u), max(tex.get_height(), 1u));\n"
"    uint2 coord = min(uint2(clamp(in.uv, 0.0f, 0.999999f) * float2(dims)), dims - 1u);\n"
"    uint sc = max(tex.get_num_samples(), 1u);\n"
"    float4 acc = float4(0.0f);\n"
"    for (uint s = 0u; s < sc; ++s) {\n"
"        acc += tex.read(coord, s);\n"
"    }\n"
"    return acc / float(sc);\n"
"}\n"
"struct DepthOut {\n"
"    float depth [[depth(any)]];\n"
"};\n"
"fragment DepthOut rbx_blit_depth_frag(BlitOut in [[stage_in]], depth2d<float> tex [[texture(0)]], sampler samp [[sampler(0)]]) {\n"
"    DepthOut o;\n"
"    o.depth = tex.sample(samp, in.uv);\n"
"    return o;\n"
"}\n"
"fragment DepthOut rbx_blit_depth_ms_frag(BlitOut in [[stage_in]], depth2d_ms<float> tex [[texture(0)]]) {\n"
"    uint2 dims = uint2(max(tex.get_width(), 1u), max(tex.get_height(), 1u));\n"
"    uint2 coord = min(uint2(clamp(in.uv, 0.0f, 0.999999f) * float2(dims)), dims - 1u);\n"
"    DepthOut o;\n"
"    o.depth = tex.read(coord, 0u);\n"
"    return o;\n"
"}\n"
"fragment uint4 rbx_blit_uint_frag(BlitOut in [[stage_in]], texture2d<uint> tex [[texture(0)]]) {\n"
"    uint2 dims = uint2(max(tex.get_width(), 1u), max(tex.get_height(), 1u));\n"
"    uint2 coord = min(uint2(clamp(in.uv, 0.0f, 0.999999f) * float2(dims)), dims - 1u);\n"
"    return tex.read(coord, 0u);\n"
"}\n"
"fragment int4 rbx_blit_sint_frag(BlitOut in [[stage_in]], texture2d<int> tex [[texture(0)]]) {\n"
"    uint2 dims = uint2(max(tex.get_width(), 1u), max(tex.get_height(), 1u));\n"
"    uint2 coord = min(uint2(clamp(in.uv, 0.0f, 0.999999f) * float2(dims)), dims - 1u);\n"
"    return tex.read(coord, 0u);\n"
"}\n"
"struct ClearUniforms {\n"
"    float4 rect01;\n"
"    float4 color;\n"
"};\n"
"vertex float4 rbx_clear_vert(uint vid [[vertex_id]], constant ClearUniforms& u [[buffer(30)]]) {\n"
"    float2 corner = float2((vid == 1 || vid == 3) ? 1.0f : 0.0f, (vid >= 2) ? 1.0f : 0.0f);\n"
"    float2 pos01 = mix(u.rect01.xy, u.rect01.zw, corner);\n"
"    return float4(pos01.x * 2.0f - 1.0f, 1.0f - pos01.y * 2.0f, 0.0f, 1.0f);\n"
"}\n"
"vertex float4 rbx_clear_depth_vert(uint vid [[vertex_id]], constant ClearUniforms& u [[buffer(30)]]) {\n"
"    float2 corner = float2((vid == 1 || vid == 3) ? 1.0f : 0.0f, (vid >= 2) ? 1.0f : 0.0f);\n"
"    float2 pos01 = mix(u.rect01.xy, u.rect01.zw, corner);\n"
"    return float4(pos01.x * 2.0f - 1.0f, 1.0f - pos01.y * 2.0f, clamp(u.color.x, 0.0f, 1.0f), 1.0f);\n"
"}\n"
"fragment float4 rbx_clear_frag_float(constant ClearUniforms& u [[buffer(30)]]) {\n"
"    return u.color;\n"
"}\n"
"fragment uint4 rbx_clear_frag_uint(constant ClearUniforms& u [[buffer(30)]]) {\n"
"    return as_type<uint4>(u.color);\n"
"}\n"
"fragment int4 rbx_clear_frag_sint(constant ClearUniforms& u [[buffer(30)]]) {\n"
"    return as_type<int4>(u.color);\n"
"}\n"
"struct ConvertIndicesUniforms {\n"
"    uint srcOffset;\n"
"    uint dstOffset;\n"
"    uint count;\n"
"    uint mode;\n"
"};\n"
"static inline uint rbx_read_idx(const device uchar* src, uint srcOffset, uint srcType, uint idx) {\n"
"    if (srcType == 0u) {\n"
"        return uint(src[srcOffset + idx]);\n"
"    } else if (srcType == 1u) {\n"
"        uint off = srcOffset + idx * 2u;\n"
"        return uint(src[off]) | (uint(src[off + 1u]) << 8);\n"
"    }\n"
"    uint off = srcOffset + idx * 4u;\n"
"    return uint(src[off]) | (uint(src[off + 1u]) << 8) | (uint(src[off + 2u]) << 16) | (uint(src[off + 3u]) << 24);\n"
"}\n"
"static inline void rbx_write_u16(device uchar* dst, uint dstOffset, uint idx, uint val) {\n"
"    uint off = dstOffset + idx * 2u;\n"
"    dst[off] = uchar(val & 0xFFu);\n"
"    dst[off + 1u] = uchar((val >> 8) & 0xFFu);\n"
"}\n"
"static inline void rbx_write_u32(device uchar* dst, uint dstOffset, uint idx, uint val) {\n"
"    uint off = dstOffset + idx * 4u;\n"
"    dst[off] = uchar(val & 0xFFu);\n"
"    dst[off + 1u] = uchar((val >> 8) & 0xFFu);\n"
"    dst[off + 2u] = uchar((val >> 16) & 0xFFu);\n"
"    dst[off + 3u] = uchar((val >> 24) & 0xFFu);\n"
"}\n"
"kernel void rbx_convert_indices_comp(\n"
"    const device uchar* src [[buffer(0)]],\n"
"    device uchar* dst [[buffer(1)]],\n"
"    constant ConvertIndicesUniforms& u [[buffer(2)]],\n"
"    uint gid [[thread_position_in_grid]]) {\n"
"    uint srcType = (u.mode & 0x3u);\n"
"    uint topoMode = ((u.mode >> 2) & 0x7u);\n"
"    if (topoMode == 0u) {\n"
"        if (gid >= u.count) return;\n"
"        rbx_write_u16(dst, u.dstOffset, gid, rbx_read_idx(src, u.srcOffset, srcType, gid));\n"
"    } else if (topoMode == 1u) {\n"
"        uint qCount = u.count / 4u;\n"
"        if (gid >= qCount) return;\n"
"        uint s = gid * 4u;\n"
"        uint d = gid * 6u;\n"
"        uint i0 = rbx_read_idx(src, u.srcOffset, srcType, s + 0u);\n"
"        uint i1 = rbx_read_idx(src, u.srcOffset, srcType, s + 1u);\n"
"        uint i2 = rbx_read_idx(src, u.srcOffset, srcType, s + 2u);\n"
"        uint i3 = rbx_read_idx(src, u.srcOffset, srcType, s + 3u);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 0u, i0);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 1u, i1);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 2u, i2);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 3u, i0);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 4u, i2);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 5u, i3);\n"
"    } else if (topoMode == 2u) {\n"
"        uint qCount = (u.count >= 4u) ? ((u.count - 2u) / 2u) : 0u;\n"
"        if (gid >= qCount) return;\n"
"        uint s = gid * 2u;\n"
"        uint d = gid * 6u;\n"
"        uint i0 = rbx_read_idx(src, u.srcOffset, srcType, s + 0u);\n"
"        uint i1 = rbx_read_idx(src, u.srcOffset, srcType, s + 1u);\n"
"        uint i2 = rbx_read_idx(src, u.srcOffset, srcType, s + 2u);\n"
"        uint i3 = rbx_read_idx(src, u.srcOffset, srcType, s + 3u);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 0u, i0);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 1u, i1);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 2u, i3);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 3u, i0);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 4u, i3);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 5u, i2);\n"
"    } else if (topoMode == 3u) {\n"
"        uint tCount = (u.count >= 3u) ? (u.count - 2u) : 0u;\n"
"        if (gid >= tCount) return;\n"
"        uint d = gid * 3u;\n"
"        uint i0 = rbx_read_idx(src, u.srcOffset, srcType, 0u);\n"
"        uint i1 = rbx_read_idx(src, u.srcOffset, srcType, gid + 1u);\n"
"        uint i2 = rbx_read_idx(src, u.srcOffset, srcType, gid + 2u);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 0u, i0);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 1u, i1);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 2u, i2);\n"
"    } else if (topoMode == 4u) {\n"
"        uint lCount = (u.count >= 2u) ? u.count : 0u;\n"
"        if (gid >= lCount) return;\n"
"        uint d = gid * 2u;\n"
"        uint i0 = rbx_read_idx(src, u.srcOffset, srcType, gid);\n"
"        uint i1 = rbx_read_idx(src, u.srcOffset, srcType, (gid + 1u) % u.count);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 0u, i0);\n"
"        rbx_write_u32(dst, u.dstOffset, d + 1u, i1);\n"
"    }\n"
"}\n"
"struct PackDepthStencilUniforms {\n"
"    uint width;\n"
"    uint height;\n"
"    uint dstStrideBytes;\n"
"    uint dstOffsetBytes;\n"
"};\n"
"kernel void rbx_pack_d32s8_to_d24s8_comp(\n"
"    depth2d<float> depthTex [[texture(0)]],\n"
"    texture2d<uint> stencilTex [[texture(1)]],\n"
"    device uchar* dst [[buffer(0)]],\n"
"    constant PackDepthStencilUniforms& u [[buffer(1)]],\n"
"    uint2 gid [[thread_position_in_grid]]) {\n"
"    if (gid.x >= u.width || gid.y >= u.height) return;\n"
"    float d = depthTex.read(gid, 0u);\n"
"    uint s = stencilTex.read(gid, 0u).x & 0xFFu;\n"
"    uint d24 = uint(clamp(d, 0.0f, 1.0f) * 16777215.0f + 0.5f) & 0xFFFFFFu;\n"
"    uint packed = d24 | (s << 24);\n"
"    uint off = u.dstOffsetBytes + gid.y * u.dstStrideBytes + gid.x * 4u;\n"
"    dst[off] = uchar(packed & 0xFFu);\n"
"    dst[off + 1u] = uchar((packed >> 8) & 0xFFu);\n"
"    dst[off + 2u] = uchar((packed >> 16) & 0xFFu);\n"
"    dst[off + 3u] = uchar((packed >> 24) & 0xFFu);\n"
"}\n"
"kernel void rbx_pack_d32s8_to_d32s8_comp(\n"
"    depth2d<float> depthTex [[texture(0)]],\n"
"    texture2d<uint> stencilTex [[texture(1)]],\n"
"    device uchar* dst [[buffer(0)]],\n"
"    constant PackDepthStencilUniforms& u [[buffer(1)]],\n"
"    uint2 gid [[thread_position_in_grid]]) {\n"
"    if (gid.x >= u.width || gid.y >= u.height) return;\n"
"    uint dBits = as_type<uint>(depthTex.read(gid, 0u));\n"
"    uint s = stencilTex.read(gid, 0u).x & 0xFFu;\n"
"    uint off = u.dstOffsetBytes + gid.y * u.dstStrideBytes + gid.x * 8u;\n"
"    dst[off] = uchar(dBits & 0xFFu);\n"
"    dst[off + 1u] = uchar((dBits >> 8) & 0xFFu);\n"
"    dst[off + 2u] = uchar((dBits >> 16) & 0xFFu);\n"
"    dst[off + 3u] = uchar((dBits >> 24) & 0xFFu);\n"
"    dst[off + 4u] = uchar(s);\n"
"    dst[off + 5u] = 0;\n"
"    dst[off + 6u] = 0;\n"
"    dst[off + 7u] = 0;\n"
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

void ApplyLayerConfigOnMain(CAMetalLayer *layer, id<MTLDevice> dev, id residencySetToAttach) {
    if (!layer) return;
    if (!layer.device && dev) {
        layer.device = dev;
    }
    if (layer.pixelFormat == MTLPixelFormatInvalid) {
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    }
#if TARGET_OS_IOS || TARGET_OS_OSX
    if ([layer respondsToSelector:@selector(setMaximumDrawableCount:)] && layer.maximumDrawableCount < 3) {
        layer.maximumDrawableCount = 3;
    }
#endif
#if TARGET_OS_IOS
    if ([layer respondsToSelector:@selector(setAllowsNextDrawableTimeout:)]) {
        layer.allowsNextDrawableTimeout = YES;
    }
#endif
    if (residencySetToAttach) {
        if (@available(iOS 18.0, macOS 15.0, *)) {
            SEL addSel = NSSelectorFromString(@"addResidencySet:");
            if ([layer respondsToSelector:addSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(layer, addSel, residencySetToAttach);
            }
        }
    }
}

void DetachLayerResidencyLocked(rbx_metal::DeviceContext *ctx) {
    if (!ctx) {
        return;
    }
    rbx_metal::DetachLayerResidencyFromQueue4Locked(ctx);
    if (!ctx->layerResidencySet) {
        return;
    }
    CAMetalLayer *oldLayer = ctx->layer;
    id oldRset = ctx->layerResidencySet;
    ctx->layerResidencySet = nil;
    if (!oldLayer) {
        return;
    }
    dispatch_block_t detachBlock = ^{
        if (@available(iOS 18.0, macOS 15.0, *)) {
            SEL remSel = NSSelectorFromString(@"removeResidencySet:");
            if ([oldLayer respondsToSelector:remSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(oldLayer, remSel, oldRset);
            }
        }
    };
    if ([NSThread isMainThread]) {
        detachBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), detachBlock);
    }
}

void ConfigureLayerLocked(rbx_metal::DeviceContext *ctx, void *caMetalLayer) {
    CAMetalLayer *newLayer = caMetalLayer ? (__bridge CAMetalLayer *)caMetalLayer : nil;
    if (ctx->layer != newLayer) {
        DetachLayerResidencyLocked(ctx);
    }
    ctx->lastLayerPassthroughColorspace = 2u;
    if (!newLayer) {
        ctx->layer = nil;
        return;
    }
    ctx->layer = newLayer;
    ctx->cachedDisplayHz = rbx_metal::QueryHostDisplayMaxHz(newLayer);
    if (ctx->cachedDisplayHz > 60u) {
        ctx->featureFlags |= RBX_METAL_FEATURE_PROMOTION_120HZ;
    }
    id<MTLDevice> dev = ctx->device;
    id rset = ctx->residencySet;
    if (rset) {
        ctx->layerResidencySet = rset;
    }
    rbx_metal::AttachLayerResidencyToQueue4Locked(ctx, newLayer);
    if ([NSThread isMainThread]) {
        ApplyLayerConfigOnMain(newLayer, dev, rset);
    } else {
        std::shared_ptr<rbx_metal::AsyncDeviceState> asyncState = ctx->asyncState;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (asyncState && asyncState->destroyed.load(std::memory_order_acquire)) {
                return;
            }
            ApplyLayerConfigOnMain(newLayer, dev, rset);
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
                if ([rset respondsToSelector:@selector(requestResidency)]) {
                    [rset requestResidency];
                }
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
        ctx->zeroBufferGpuAddr = [ctx->zeroBuffer gpuAddress];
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

    // Internal blit / present / clear / compute shader library
    NSError *libErr = nil;
    MTLCompileOptions *opts = [[MTLCompileOptions alloc] init];
    ctx->internalLib = [ctx->device newLibraryWithSource:kInternalBlitMsl options:opts error:&libErr];
    if (ctx->internalLib) {
        ctx->blitVertFn = [ctx->internalLib newFunctionWithName:@"rbx_blit_vert"];
        ctx->blitFragFn = [ctx->internalLib newFunctionWithName:@"rbx_blit_frag"];
        ctx->presentFragFn = [ctx->internalLib newFunctionWithName:@"rbx_present_frag"];
        ctx->blitMsFragFn = [ctx->internalLib newFunctionWithName:@"rbx_blit_ms_frag"];
        ctx->blitDepthFragFn = [ctx->internalLib newFunctionWithName:@"rbx_blit_depth_frag"];
        ctx->blitDepthMsFragFn = [ctx->internalLib newFunctionWithName:@"rbx_blit_depth_ms_frag"];
        ctx->blitUintFragFn = [ctx->internalLib newFunctionWithName:@"rbx_blit_uint_frag"];
        ctx->blitSintFragFn = [ctx->internalLib newFunctionWithName:@"rbx_blit_sint_frag"];
        ctx->clearVertFn = [ctx->internalLib newFunctionWithName:@"rbx_clear_vert"];
        ctx->clearFragFloatFn = [ctx->internalLib newFunctionWithName:@"rbx_clear_frag_float"];
        ctx->clearFragUintFn = [ctx->internalLib newFunctionWithName:@"rbx_clear_frag_uint"];
        ctx->clearFragSintFn = [ctx->internalLib newFunctionWithName:@"rbx_clear_frag_sint"];
        ctx->clearDepthVertFn = [ctx->internalLib newFunctionWithName:@"rbx_clear_depth_vert"];
        ctx->convertIndicesCompFn = [ctx->internalLib newFunctionWithName:@"rbx_convert_indices_comp"];
        ctx->packD32S8ToD24S8CompFn = [ctx->internalLib newFunctionWithName:@"rbx_pack_d32s8_to_d24s8_comp"];
        ctx->packD32S8ToD32S8CompFn = [ctx->internalLib newFunctionWithName:@"rbx_pack_d32s8_to_d32s8_comp"];

        NSError *psoErr = nil;
        if (ctx->convertIndicesCompFn) {
            ctx->convertIndicesPso = [ctx->device newComputePipelineStateWithFunction:ctx->convertIndicesCompFn error:&psoErr];
        }
        if (ctx->packD32S8ToD24S8CompFn) {
            ctx->packD32S8ToD24S8Pso = [ctx->device newComputePipelineStateWithFunction:ctx->packD32S8ToD24S8CompFn error:&psoErr];
        }
        if (ctx->packD32S8ToD32S8CompFn) {
            ctx->packD32S8ToD32S8Pso = [ctx->device newComputePipelineStateWithFunction:ctx->packD32S8ToD32S8CompFn error:&psoErr];
        }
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

    // Runtime self-verification of Tier-2 direct 64-bit argument buffer layout
    // (buffer gpuAddress + offset, texture gpuResourceID, sampler gpuResourceID).
    // If anything differs on future hardware/OS, directTier2ArgEncodingVerified stays false
    // and draw binding falls back cleanly to MTLArgumentEncoder.
    ctx->directTier2ArgEncodingVerified = false;
    if (ctx->device && ctx->zeroBuffer && ctx->dummyTexture && ctx->dummySampler &&
        [ctx->device argumentBuffersSupport] == MTLArgumentBuffersTier2 &&
        [ctx->zeroBuffer length] >= 1024u) {
        @try {
            MTLArgumentDescriptor *d0 = [MTLArgumentDescriptor argumentDescriptor];
            d0.index = 0;
            d0.dataType = MTLDataTypePointer;
            d0.access = MTLBindingAccessReadOnly;

            MTLArgumentDescriptor *d1 = [MTLArgumentDescriptor argumentDescriptor];
            d1.index = 1;
            d1.dataType = MTLDataTypeTexture;
            d1.textureType = MTLTextureType2D;
            d1.access = MTLBindingAccessReadOnly;

            MTLArgumentDescriptor *d2 = [MTLArgumentDescriptor argumentDescriptor];
            d2.index = 2;
            d2.dataType = MTLDataTypeSampler;
            d2.access = MTLBindingAccessReadOnly;

            id<MTLArgumentEncoder> probeEnc = [ctx->device newArgumentEncoderWithArguments:@[d0, d1, d2]];
            NSUInteger encLen = probeEnc ? [probeEnc encodedLength] : 0u;
            if (probeEnc && encLen >= 24u && (encLen % 8u) == 0u && encLen <= 256u) {
                id<MTLBuffer> probeBuf = [ctx->device newBufferWithLength:encLen options:MTLResourceStorageModeShared];
                if (probeBuf && [probeBuf contents]) {
                    uint8_t *raw = static_cast<uint8_t *>([probeBuf contents]);
                    std::memset(raw, 0, encLen);
                    [probeEnc setArgumentBuffer:probeBuf offset:0];
                    [probeEnc setBuffer:ctx->zeroBuffer offset:256 atIndex:0];
                    [probeEnc setTexture:ctx->dummyTexture atIndex:1];
                    [probeEnc setSamplerState:ctx->dummySampler atIndex:2];

                    uint64_t wantBuf = static_cast<uint64_t>([ctx->zeroBuffer gpuAddress]) + 256ull;
                    uint64_t wantTex = 0ull;
                    uint64_t wantSamp = 0ull;
                    MTLResourceID texRid = [ctx->dummyTexture gpuResourceID];
                    MTLResourceID sampRid = [ctx->dummySampler gpuResourceID];
                    std::memcpy(&wantTex, &texRid, sizeof(wantTex));
                    std::memcpy(&wantSamp, &sampRid, sizeof(wantSamp));

                    if (wantBuf != 0ull && wantTex != 0ull && wantSamp != 0ull &&
                        wantBuf != wantTex && wantBuf != wantSamp && wantTex != wantSamp) {
                        const uint64_t *w = reinterpret_cast<const uint64_t *>(raw);
                        size_t nWords = encLen / 8u;
                        size_t bufIdx = SIZE_MAX, texIdx = SIZE_MAX, sampIdx = SIZE_MAX;
                        uint32_t bufCnt = 0u, texCnt = 0u, sampCnt = 0u;
                        for (size_t i = 0u; i < nWords; ++i) {
                            if (w[i] == wantBuf) { bufIdx = i; bufCnt++; }
                            if (w[i] == wantTex) { texIdx = i; texCnt++; }
                            if (w[i] == wantSamp) { sampIdx = i; sampCnt++; }
                        }
                        if (bufCnt == 1u && texCnt == 1u && sampCnt == 1u) {
                            std::vector<uint64_t> snap(w, w + nWords);
                            [probeEnc setBuffer:ctx->zeroBuffer offset:512 atIndex:0];
                            [probeEnc setTexture:nil atIndex:1];
                            [probeEnc setSamplerState:nil atIndex:2];
                            bool exact = (w[bufIdx] == wantBuf + 256ull) &&
                                         (w[texIdx] == 0ull) &&
                                         (w[sampIdx] == 0ull);
                            for (size_t i = 0u; exact && i < nWords; ++i) {
                                if (i != bufIdx && i != texIdx && i != sampIdx && w[i] != snap[i]) {
                                    exact = false;
                                }
                            }
                            ctx->directTier2ArgEncodingVerified = exact;
                        }
                    }
                }
            }
        } @catch (NSException *) {
            ctx->directTier2ArgEncodingVerified = false;
        }
    }
    NSLog(@"[RewindBoxMetalRHI] Direct Tier-2 arg encoding verified=%u",
          ctx->directTier2ArgEncodingVerified ? 1u : 0u);

    // Probe Metal 4 runtime capabilities (iOS 26+ / macOS 26+, safe Metal 3 fallback).
    // Shader compilation creates 1 dedicated MTL4Compiler + MTL4PipelineDataSetSerializer per worker
    // thread lazily (never a single global shared compiler across threads).
#if RBX_HAS_METAL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        if ([ctx->device supportsFamily:MTLGPUFamilyMetal4]) {
            ctx->supportsMetal4 = true;
            ctx->featureFlags |= RBX_METAL_FEATURE_METAL4;
            NSError *m4Err = nil;
            MTL4CompilerDescriptor *cdesc = [[MTL4CompilerDescriptor alloc] init];
            cdesc.label = @"RewindBoxMetal4CompilerProbe";
            @try {
                id<MTL4Compiler> comp = [ctx->device newCompilerWithDescriptor:cdesc error:&m4Err];
                if (comp) {
                    ctx->hasMetal4Compiler = true;
                    ctx->featureFlags |= RBX_METAL_FEATURE_METAL4_COMPILER;
                }
            } @catch (NSException *) {
                ctx->hasMetal4Compiler = false;
            }
            rbx_metal::InitMetal4RuntimeLocked(ctx);
        }
    }
#endif

    // Probe MetalFX Spatial Scaler via dynamic framework loading (zero hard link)
    {
        static dispatch_once_t sMfxOnce;
        static Class sMfxDescClass = Nil;
        dispatch_once(&sMfxOnce, ^{
            dlopen("/System/Library/Frameworks/MetalFX.framework/MetalFX", RTLD_LAZY | RTLD_LOCAL);
            sMfxDescClass = NSClassFromString(@"MTLFXSpatialScalerDescriptor");
        });
        if (sMfxDescClass) {
            SEL supSel = NSSelectorFromString(@"supportsDevice:");
            if ([sMfxDescClass respondsToSelector:supSel]) {
                BOOL supported = ((BOOL (*)(Class, SEL, id<MTLDevice>))objc_msgSend)(sMfxDescClass, supSel, ctx->device);
                if (supported) {
                    ctx->supportsMetalFxSpatial = true;
                    ctx->featureFlags |= RBX_METAL_FEATURE_METALFX_SPATIAL;
                }
            }
        }
    }

    ctx->cachedDisplayHz = rbx_metal::QueryHostDisplayMaxHz(nil);
    if (ctx->cachedDisplayHz > 60u) {
        ctx->featureFlags |= RBX_METAL_FEATURE_PROMOTION_120HZ;
    }

    return ctx->dummyTexture && ctx->dummySampler && ctx->zeroBuffer && ctx->visibilityBuffer;
}

} // namespace

namespace rbx_metal {

uint32_t QueryHostDisplayMaxHz(CAMetalLayer *layer) {
    (void)layer;
    uint32_t hz = 60u;
#if TARGET_OS_IOS
    Class screenCls = NSClassFromString(@"UIScreen");
    if (screenCls) {
        SEL mainSel = NSSelectorFromString(@"mainScreen");
        SEL fpsSel = NSSelectorFromString(@"maximumFramesPerSecond");
        if ([screenCls respondsToSelector:mainSel]) {
            id mainScreen = ((id (*)(Class, SEL))objc_msgSend)(screenCls, mainSel);
            if (mainScreen && [mainScreen respondsToSelector:fpsSel]) {
                NSInteger fps = ((NSInteger (*)(id, SEL))objc_msgSend)(mainScreen, fpsSel);
                if (fps >= 60 && fps <= 240) {
                    hz = static_cast<uint32_t>(fps);
                }
            }
        }
    }
#elif TARGET_OS_OSX
    Class screenCls = NSClassFromString(@"NSScreen");
    if (screenCls) {
        SEL mainSel = NSSelectorFromString(@"mainScreen");
        SEL fpsSel = NSSelectorFromString(@"maximumFramesPerSecond");
        if ([screenCls respondsToSelector:mainSel]) {
            id mainScreen = ((id (*)(Class, SEL))objc_msgSend)(screenCls, mainSel);
            if (mainScreen && [mainScreen respondsToSelector:fpsSel]) {
                NSInteger fps = ((NSInteger (*)(id, SEL))objc_msgSend)(mainScreen, fpsSel);
                if (fps >= 60 && fps <= 240) {
                    hz = static_cast<uint32_t>(fps);
                }
            }
        }
    }
#endif
    return hz;
}

DeviceContext *FromHandle(rbx_metal_device_t handle) {
    if (handle == 0) {
        return nullptr;
    }
    if (g_fastDeviceId.load(std::memory_order_acquire) == handle) {
        DeviceContext *fast = g_fastDevicePtr.load(std::memory_order_relaxed);
        if (fast) {
            return fast;
        }
    }
    std::lock_guard<std::mutex> lock(g_devicesMutex);
    for (const auto &slot : g_devices) {
        if (slot.id == handle) {
            return slot.ctx.get();
        }
    }
    return nullptr;
}

std::shared_ptr<DeviceContext> AcquireDevice(rbx_metal_device_t handle) {
    if (handle == 0) {
        return nullptr;
    }
    std::lock_guard<std::mutex> lock(g_devicesMutex);
    for (const auto &slot : g_devices) {
        if (slot.id == handle) {
            return slot.ctx;
        }
    }
    return nullptr;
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
        id<MTLCommandQueue> queue = [device newCommandQueueWithMaxCommandBufferCount:256];
        if (!queue) {
            queue = [device newCommandQueue];
        }
        if (!queue) {
            return RBX_METAL_ERR_INTERNAL;
        }

        auto ctxSp = std::make_shared<rbx_metal::DeviceContext>();
        rbx_metal::DeviceContext *ctx = ctxSp.get();
        ctx->deviceInstanceId = g_nextDeviceInstanceId.fetch_add(1u, std::memory_order_relaxed);
        ctx->device = device;
        ctx->queue = queue;
        ctx->asyncState->inFlightFramesSem = dispatch_semaphore_create(rbx_metal::kMaxFramesInFlight);

        long osPage = sysconf(_SC_PAGESIZE);
        uint32_t pageSize = osPage > 0 ? static_cast<uint32_t>(osPage) : 16384u;

        rbx_metal_caps_t caps{};
        caps.abi_version = RBX_METAL_RHI_ABI_VERSION;
        uint64_t maxBufBytes = static_cast<uint64_t>([device maxBufferLength]);
        ctx->maxBufferLength = maxBufBytes;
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
        if (!InitializeInternalResourcesLocked(ctx)) {
            return RBX_METAL_ERR_INTERNAL;
        }
        ConfigureLayerLocked(ctx, ca_metal_layer);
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
                id<MTLCommandBuffer> pendingPreload = nil;
                {
                    std::lock_guard<std::mutex> lk(lockedCtx->mutex);
                    if (lockedCtx->pendingPreloadBlit) {
                        [lockedCtx->pendingPreloadBlit endEncoding];
                        lockedCtx->pendingPreloadBlit = nil;
                    }
                    lockedCtx->pendingPreloadCmd = nil;
                    pendingPreload = lockedCtx->lastPreloadCmd;
                    lockedCtx->lastPreloadCmd = nil;
                    lockedCtx->lastPreloadCmdTag = 0ull;
                    if (lockedCtx->activeCmd) {
                        rbx_metal::EndActiveEncodersLocked(lockedCtx.get());
                        lockedCtx->activeCmd = nil;
                        rbx_metal::ClearActiveCmdTexturesLocked(lockedCtx.get());
                    }
                    rbx_metal::DiscardActiveMetal4CmdsLocked(lockedCtx.get());
                    lockedCtx->argRingActiveDirty = false;
                    lockedCtx->uploadRingActiveDirty = false;
                    pendingCmd = lockedCtx->lastSubmittedCmd;
                    lockedCtx->lastSubmittedCmd = nil;
                }
                if (pendingPreload) {
                    [pendingPreload waitUntilCompleted];
                }
                if (pendingCmd) {
                    [pendingCmd waitUntilCompleted];
                }
                {
                    std::unique_lock<std::mutex> lk(lockedCtx->mutex);
                    rbx_metal::Metal4WaitIdleUnlocked(lk, lockedCtx.get());
                    // Only while backgrounded: release active rings back to pool and mark spares
                    // volatile so iOS can reclaim them without jetsam while foreground stays zero-fault.
                    rbx_metal::ReleaseRingPoolsLocked(
                        lockedCtx.get(),
                        rbx_metal::kMaxArgRingPoolChunks,
                        /*includeActive=*/true,
                        /*markRemainingVolatile=*/true);
                    rbx_metal::CommitResidencyIfNeededLocked(lockedCtx.get(), true);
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
                uint64_t nowNs = static_cast<uint64_t>(
                    std::chrono::duration_cast<std::chrono::nanoseconds>(
                        std::chrono::steady_clock::now().time_since_epoch()).count());
                uint64_t prevNs = asyncState->lastMemoryWarningTrimNs.load(std::memory_order_acquire);
                constexpr uint64_t kMinMemoryWarningTrimIntervalNs = 15ull * 1000ull * 1000ull * 1000ull; // 15 s
                if (prevNs != 0ull && nowNs >= prevNs && (nowNs - prevNs) < kMinMemoryWarningTrimIntervalNs) {
                    return;
                }
                if (!asyncState->lastMemoryWarningTrimNs.compare_exchange_strong(
                        prevNs, nowNs, std::memory_order_acq_rel)) {
                    return;
                }
                asyncState->memoryWarningActive.store(true, std::memory_order_release);
                if (!asyncState->pendingMemoryTrim.exchange(true, std::memory_order_acq_rel)) {
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                        if (!asyncState->destroyed.load(std::memory_order_acquire)) {
                            uint64_t devId = asyncState->selfDeviceId.load(std::memory_order_acquire);
                            if (devId != 0u) {
                                rbx_metal_memory_trim(devId, 5u, nullptr);
                            }
                        }
                        asyncState->memoryWarningActive.store(false, std::memory_order_release);
                        asyncState->pendingMemoryTrim.store(false, std::memory_order_release);
                    });
                }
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
            ctxSp->asyncState->selfDeviceId.store(id, std::memory_order_release);
            rbx_metal::DeviceContext *rawPtr = ctxSp.get();
            g_devices.push_back(DeviceSlot{id, std::move(ctxSp)});
            if (g_devices.size() == 1u) {
                g_fastDevicePtr.store(rawPtr, std::memory_order_relaxed);
                g_fastDeviceId.store(id, std::memory_order_release);
            } else {
                g_fastDeviceId.store(0u, std::memory_order_release);
                g_fastDevicePtr.store(nullptr, std::memory_order_relaxed);
            }
        }

        *out_device = id;
        if (out_caps) {
            *out_caps = caps;
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            rbx_metal::ApplyDirectSsdStreamingToOpenGameFds(true);
        });
    }
    return RBX_METAL_OK;
}

uint32_t rbx_metal_device_get_feature_flags(rbx_metal_device_t device) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return 0u;
    std::lock_guard<std::mutex> lock(ctx->mutex);
    return ctx->featureFlags;
}

void rbx_metal_device_destroy(rbx_metal_device_t device) {
    std::shared_ptr<rbx_metal::DeviceContext> ctxSp;
    {
        std::lock_guard<std::mutex> lock(g_devicesMutex);
        g_fastDeviceId.store(0u, std::memory_order_release);
        g_fastDevicePtr.store(nullptr, std::memory_order_relaxed);
        for (size_t i = 0; i < g_devices.size(); ++i) {
            if (g_devices[i].id == device) {
                ctxSp = std::move(g_devices[i].ctx);
                g_devices.erase(g_devices.begin() + static_cast<ptrdiff_t>(i));
                break;
            }
        }
        if (g_devices.size() == 1u) {
            g_fastDevicePtr.store(g_devices[0].ctx.get(), std::memory_order_relaxed);
            g_fastDeviceId.store(g_devices[0].id, std::memory_order_release);
        }
        if (!ctxSp) {
            return;
        }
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
        id<MTLCommandBuffer> pendingPreloadCmd = nil;
        std::vector<dispatch_queue_t> archiveWriteQueues;
        {
            std::lock_guard<std::mutex> lock(ctx->mutex);
            ctx->compileCancelEpoch.fetch_add(1u, std::memory_order_relaxed);
            if (ctx->pendingPreloadBlit) {
                [ctx->pendingPreloadBlit endEncoding];
                ctx->pendingPreloadBlit = nil;
            }
            bool backgrounded = ctx->asyncState && ctx->asyncState->backgrounded.load(std::memory_order_acquire);
            if (ctx->pendingPreloadCmd) {
                if (!backgrounded) {
                    [ctx->pendingPreloadCmd commit];
                    pendingPreloadCmd = ctx->pendingPreloadCmd;
                }
                ctx->pendingPreloadCmd = nil;
            } else {
                pendingPreloadCmd = ctx->lastPreloadCmd;
            }
            ctx->lastPreloadCmd = nil;
            ctx->lastPreloadCmdTag = 0ull;
            if (backgrounded) {
                rbx_metal::EndActiveEncodersLocked(ctx);
                ctx->activeCmd = nil;
                rbx_metal::ClearActiveCmdTexturesLocked(ctx);
                rbx_metal::DiscardActiveMetal4CmdsLocked(ctx);
            } else {
                rbx_metal::CommitActiveCommandBufferLocked(ctx, true);
            }
            pendingLastCmd = ctx->lastSubmittedCmd;
            ctx->lastSubmittedCmd = nil;
            for (auto &kv : ctx->archives) {
                if (kv.second.writeQueue) {
                    archiveWriteQueues.push_back(kv.second.writeQueue);
                    kv.second.writeQueue = nil;
                }
            }
        }
        for (dispatch_queue_t q : archiveWriteQueues) {
            if (q) {
                dispatch_sync(q, ^{});
            }
        }
        archiveWriteQueues.clear();
        if (pendingPreloadCmd) {
            [pendingPreloadCmd waitUntilCompleted];
            pendingPreloadCmd = nil;
        }
        if (pendingLastCmd) {
            [pendingLastCmd waitUntilCompleted];
            pendingLastCmd = nil;
        }
        {
            std::unique_lock<std::mutex> m4lk(ctx->mutex);
            rbx_metal::Metal4WaitIdleUnlocked(m4lk, ctx);
        }
        if (ctx->asyncState) {
            ctx->asyncState->destroyed.store(true, std::memory_order_release);
            std::unique_lock<std::mutex> hlk(ctx->asyncState->handlersMutex);
            ctx->asyncState->handlersCv.wait_for(hlk, std::chrono::seconds(2), [&] {
                return ctx->asyncState->inFlightHandlers.load(std::memory_order_acquire) == 0u;
            });
        }

        std::lock_guard<std::mutex> lock(ctx->mutex);
        if (ctx->asyncState) {
            if (ctx->asyncState->inFlightFramesSem) {
                for (uint32_t k = 0u; k < rbx_metal::kMaxFramesInFlight; ++k) {
                    dispatch_semaphore_signal(ctx->asyncState->inFlightFramesSem);
                }
                ctx->asyncState->inFlightFramesSem = nil;
            }
        }
        rbx_metal::ReleaseRingPoolsLocked(ctx, 0u, /*includeActive=*/true, /*markRemainingVolatile=*/false);
        ctx->liveNonAliasSourceBufTextures = 0u;
        ctx->staleSourceBufTextures.clear();

        ctx->queries.clear();
        ctx->resourceArrays.clear();
        ctx->pipelines.clear();
        ctx->sharedRenderPsos.clear();
        ctx->shaders.clear();
        ctx->compiledShaderCache.clear();
        ctx->stageDiskCache.reset();
        ctx->archives.clear();
        ctx->samplers.clear();
        ctx->textures.clear();
        ctx->buffers.clear();
        ctx->depthStencilCache.clear();
        ctx->blitPipelines.clear();
        ctx->presentPipelines.clear();
        ctx->clearPipelines.clear();
        ctx->clearDepthPipelines.clear();
        ctx->inPassClearColorPipelines.clear();
        ctx->inPassClearDepthPipelines.clear();
        rbx_metal::ReleaseMetalFxStateLocked(ctx);
        ctx->argTemplateScratchBuf = nil;
        ctx->deferredResidencyRemovals.clear();
        ctx->deferredVisibilitySlotReleases.clear();
        ctx->tboFallbackPool.clear();
        ctx->tboFallbackPoolBytes = 0ull;
        ctx->dirtyFallbackTextures.clear();
        rbx_metal::DrainDeferredRetirementsLocked(ctx, true);
        ctx->residencyRefcounts.clear();
        rbx_metal::ReleaseAllHeapsLocked(ctx);

        DetachLayerResidencyLocked(ctx);
        rbx_metal::ShutdownMetal4RuntimeLocked(ctx);

        ctx->metalFxCompiler4 = nil;
        {
            std::vector<std::shared_ptr<rbx_metal::Metal4WorkerCompilerSlot>> slots;
            {
                std::lock_guard<std::mutex> regLk(ctx->m4CompilerRegistryMutex);
                slots.swap(ctx->m4WorkerCompilers);
            }
            for (auto &slot : slots) {
                if (!slot) continue;
                {
                    std::lock_guard<std::mutex> libLk(slot->libMutex);
                    slot->libCompiler = nil;
                }
                {
                    std::lock_guard<std::mutex> capLk(slot->captureMutex);
                    slot->captureCompiler = nil;
                    slot->serializer = nil;
                    slot->capturedPsoHashes.clear();
                    slot->harvestedCount.store(0u, std::memory_order_release);
                }
            }
        }

        if (@available(iOS 18.0, macOS 15.0, *)) {
            if (ctx->residencySet && ctx->queue) {
                id<MTLResidencySet> rset = (id<MTLResidencySet>)ctx->residencySet;
                [ctx->queue removeResidencySet:rset];
                if ([rset respondsToSelector:@selector(endResidency)]) {
                    [rset endResidency];
                }
                [rset removeAllAllocations];
                [rset commit];
            }
        }
        ctx->residencySet = nil;
        ctx->convertIndicesPso = nil;
        ctx->packD32S8ToD24S8Pso = nil;
        ctx->packD32S8ToD32S8Pso = nil;
        ctx->convertIndicesCompFn = nil;
        ctx->packD32S8ToD24S8CompFn = nil;
        ctx->packD32S8ToD32S8CompFn = nil;
        ctx->clearDepthVertFn = nil;
        ctx->clearFragSintFn = nil;
        ctx->clearFragUintFn = nil;
        ctx->clearFragFloatFn = nil;
        ctx->clearVertFn = nil;
        ctx->blitSintFragFn = nil;
        ctx->blitUintFragFn = nil;
        ctx->blitDepthMsFragFn = nil;
        ctx->blitDepthFragFn = nil;
        ctx->blitMsFragFn = nil;
        ctx->presentFragFn = nil;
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
        bool useM4 = false;
        id<MTLCommandQueue> queue = nil;
        CAMetalLayer *layer = nil;
        {
            std::lock_guard<std::mutex> lock(ctx->mutex);
            rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
            useM4 = ctx->useMetal4Commands;
            queue = ctx->queue;
            layer = ctx->layer;
            if (useM4 && layer) {
                bool ok = rbx_metal::EncodeMetal4ClearProbeLocked(ctx, layer, r, g, b, a);
                rbx_metal::UpdatePeakAllocated(ctx);
                return ok ? RBX_METAL_OK : RBX_METAL_ERR_INTERNAL;
            }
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
