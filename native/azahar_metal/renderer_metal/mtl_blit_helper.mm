// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <cstring>

#include "common/logging/log.h"
#include "video_core/renderer_metal/mtl_blit_helper.h"
#include "video_core/renderer_metal/mtl_common.h"
#include "video_core/renderer_metal/mtl_instance.h"
#include "video_core/renderer_metal/mtl_render_manager.h"
#include "video_core/renderer_metal/mtl_scheduler.h"
#include "video_core/renderer_metal/mtl_texture_runtime.h"

namespace Metal {

namespace {

struct BlitPushConstants {
    f32 tex_scale[2];
    f32 tex_offset[2];
    u32 bit_mask;
    u32 flags;
    f32 texel_size[2];
};

struct ComputeCopyInfo {
    s32 src_offset[2];
    s32 dst_offset[2];
    s32 extent[2];
    u32 stride_pixels;
    u32 format_kind;
};

struct ClearPushConstants {
    f32 color[4];
    f32 depth;
    f32 pad0;
    f32 pad1;
    f32 pad2;
};

u32 Packed16Code(VideoCore::PixelFormat fmt) {
    switch (fmt) {
    case VideoCore::PixelFormat::RGBA4: return 0u;
    case VideoCore::PixelFormat::RGB5A1: return 1u;
    case VideoCore::PixelFormat::RGB565: return 2u;
    default: return 0u;
    }
}

} // namespace

BlitHelper::BlitHelper(const Instance& instance_, Scheduler& scheduler_,
                       RenderManager& renderpass_cache_)
    : instance{instance_}, scheduler{scheduler_}, renderpass_cache{renderpass_cache_} {
    @autoreleasepool {
        id<MTLDevice> dev = instance.GetDevice();
        id<MTLLibrary> lib = instance.GetDefaultLibrary();
        if (!dev || !lib) {
            return;
        }

        fullscreen_vert = [lib newFunctionWithName:@"metal_full_screen_triangle_vert"];
        blit_color_frag = [lib newFunctionWithName:@"metal_blit_color_frag"];
        display_transfer_box_frag = [lib newFunctionWithName:@"metal_display_transfer_box_frag"];
        blit_depth_frag = [lib newFunctionWithName:@"metal_blit_depth_frag"];
        blit_stencil_bit_frag = [lib newFunctionWithName:@"metal_blit_stencil_bit_frag"];
        rgba8_to_d24s8_depth_frag = [lib newFunctionWithName:@"metal_rgba8_to_d24s8_depth_frag"];
        rgba8_to_d24s8_stencil_frag =
            [lib newFunctionWithName:@"metal_rgba8_to_d24s8_stencil_bit_frag"];
        reinterpret_packed16_frag = [lib newFunctionWithName:@"metal_reinterpret_packed16_frag"];
        clear_color_frag = [lib newFunctionWithName:@"metal_clear_color_frag"];
        clear_depth_frag = [lib newFunctionWithName:@"metal_clear_depth_frag"];

        d24s8_to_rgba8_comp = MakeComputePipeline("metal_d24s8_to_rgba8_comp");
        depth_to_buffer_comp = MakeComputePipeline("metal_depth_to_buffer_comp");

        MTLSamplerDescriptor* smp = [[MTLSamplerDescriptor alloc] init];
        smp.sAddressMode = MTLSamplerAddressModeClampToEdge;
        smp.tAddressMode = MTLSamplerAddressModeClampToEdge;
        smp.minFilter = MTLSamplerMinMagFilterNearest;
        smp.magFilter = MTLSamplerMinMagFilterNearest;
        smp.supportArgumentBuffers = YES;
        nearest_sampler = [dev newSamplerStateWithDescriptor:smp];

        smp.minFilter = MTLSamplerMinMagFilterLinear;
        smp.magFilter = MTLSamplerMinMagFilterLinear;
        linear_sampler = [dev newSamplerStateWithDescriptor:smp];

        MTLDepthStencilDescriptor* dsd = [[MTLDepthStencilDescriptor alloc] init];
        dsd.depthCompareFunction = MTLCompareFunctionAlways;
        dsd.depthWriteEnabled = YES;
        depth_write_state = [dev newDepthStencilStateWithDescriptor:dsd];

        MTLStencilDescriptor* clear_sd = [[MTLStencilDescriptor alloc] init];
        clear_sd.stencilCompareFunction = MTLCompareFunctionAlways;
        clear_sd.stencilFailureOperation = MTLStencilOperationReplace;
        clear_sd.depthFailureOperation = MTLStencilOperationReplace;
        clear_sd.depthStencilPassOperation = MTLStencilOperationReplace;
        clear_sd.readMask = 0xFF;
        clear_sd.writeMask = 0xFF;
        MTLDepthStencilDescriptor* dsd_s = [[MTLDepthStencilDescriptor alloc] init];
        dsd_s.depthCompareFunction = MTLCompareFunctionAlways;
        dsd_s.depthWriteEnabled = YES;
        dsd_s.frontFaceStencil = clear_sd;
        dsd_s.backFaceStencil = clear_sd;
        depth_stencil_write_state = [dev newDepthStencilStateWithDescriptor:dsd_s];

        // 1x1 R8Uint dummy texture so DepthToBuffer never binds a float depth texture
        // to texture2d<uint> stencil_tex [[texture(1)]] on D16/D24 surfaces.
        MTLTextureDescriptor* udesc =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Uint
                                                               width:1
                                                              height:1
                                                           mipmapped:NO];
        udesc.storageMode = MTLStorageModePrivate;
        udesc.usage = MTLTextureUsageShaderRead;
        dummy_uint_tex = [dev newTextureWithDescriptor:udesc];
        instance.RegisterAllocation(dummy_uint_tex);

        // Pre-warm standard 3DS blit PSOs & stencil states from default.metallib at init
        // so first upload/upscale/display-transfer/depth-blit never compiles synchronously mid-frame.
        EnsureStencilStates();
        (void)GetColorBlitPipeline(MTLPixelFormatRGBA8Unorm, false);
        (void)GetColorBlitPipeline(MTLPixelFormatRGBA8Unorm, true);
        (void)GetDepthBlitPipeline(MTLPixelFormatDepth32Float_Stencil8, false, true);
        (void)GetDepthBlitPipeline(MTLPixelFormatDepth32Float_Stencil8, false, false);
        (void)GetDepthBlitPipeline(MTLPixelFormatDepth32Float, false, false);
        (void)GetDepthBlitPipeline(MTLPixelFormatDepth16Unorm, false, false);
        (void)GetStencilBitPipeline(MTLPixelFormatDepth32Float_Stencil8, false);
        (void)GetClearColorPipeline(MTLPixelFormatRGBA8Unorm);
        (void)GetClearDepthPipeline(MTLPixelFormatDepth32Float_Stencil8, true);
        (void)GetDepthBlitPipeline(MTLPixelFormatDepth32Float_Stencil8, true, true);
        (void)GetStencilBitPipeline(MTLPixelFormatDepth32Float_Stencil8, true);
        (void)GetPacked16Pipeline(MTLPixelFormatRGBA8Unorm);
        if (instance.GetTraits(VideoCore::PixelFormat::RGB565).native ==
            MTLPixelFormatB5G6R5Unorm) {
            (void)GetColorBlitPipeline(MTLPixelFormatB5G6R5Unorm, false);
            (void)GetColorBlitPipeline(MTLPixelFormatB5G6R5Unorm, true);
            (void)GetClearColorPipeline(MTLPixelFormatB5G6R5Unorm);
            (void)GetPacked16Pipeline(MTLPixelFormatB5G6R5Unorm);
        }
    }
}

BlitHelper::~BlitHelper() {
    @autoreleasepool {
        if (dummy_uint_tex) {
            instance.UnregisterAllocation(dummy_uint_tex);
            dummy_uint_tex = nil;
        }
        for (auto& [_, tex] : retired_views) {
            if (tex) {
                instance.UnregisterAllocation(tex);
            }
        }
        retired_views.clear();
        color_pipelines.clear();
        depth_pipelines.clear();
        stencil_pipelines.clear();
        packed16_pipelines.clear();
        clear_color_pipelines.clear();
        clear_depth_pipelines.clear();
        for (auto& st : stencil_bit_states) {
            st = nil;
        }
        depth_write_state = nil;
        depth_stencil_write_state = nil;
        nearest_sampler = nil;
        linear_sampler = nil;
        d24s8_to_rgba8_comp = nil;
        depth_to_buffer_comp = nil;
        fullscreen_vert = nil;
        blit_color_frag = nil;
        display_transfer_box_frag = nil;
        blit_depth_frag = nil;
        blit_stencil_bit_frag = nil;
        rgba8_to_d24s8_depth_frag = nil;
        rgba8_to_d24s8_stencil_frag = nil;
        reinterpret_packed16_frag = nil;
        clear_color_frag = nil;
        clear_depth_frag = nil;
    }
}

void BlitHelper::PruneRetiredViews() {
    if (retired_views.empty()) return;
    std::erase_if(retired_views, [&](const auto& entry) {
        if (scheduler.IsFree(entry.first)) {
            if (entry.second) {
                instance.UnregisterAllocation(entry.second);
            }
            return true;
        }
        return false;
    });
}

id<MTLComputePipelineState> BlitHelper::MakeComputePipeline(const char* name) {
    id<MTLDevice> dev = instance.GetDevice();
    id<MTLLibrary> lib = instance.GetDefaultLibrary();
    if (!dev || !lib) return nil;
    NSString* fn_name = [NSString stringWithUTF8String:name];
    NSError* err = nil;
    id<MTLComputePipelineState> pso = nil;
    if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            id<MTL4Compiler> comp4 = (id<MTL4Compiler>)instance.GetCompiler4();
            if (comp4) {
                MTL4LibraryFunctionDescriptor* fd = [[MTL4LibraryFunctionDescriptor alloc] init];
                fd.library = lib;
                fd.name = fn_name;
                MTL4ComputePipelineDescriptor* desc4 =
                    [[MTL4ComputePipelineDescriptor alloc] init];
                desc4.computeFunctionDescriptor = fd;
                pso = [comp4 newComputePipelineStateWithDescriptor:desc4
                                               compilerTaskOptions:nil
                                                             error:&err];
            }
        }
#endif
    } else {
        id<MTLFunction> fn = [lib newFunctionWithName:fn_name];
        if (!fn) {
            LOG_ERROR(Render, "Metal BlitHelper: missing compute function {}", name);
            return nil;
        }
        pso = [dev newComputePipelineStateWithFunction:fn error:&err];
    }
    if (!pso) {
        LOG_ERROR(Render, "Metal BlitHelper: failed compute PSO {}: {}", name,
                  err ? err.localizedDescription.UTF8String : "unknown");
    }
    return pso;
}

id<MTLRenderPipelineState> BlitHelper::BuildRenderPSO(NSString* frag_name, MTLPixelFormat color_fmt,
                                                      MTLPixelFormat depth_fmt,
                                                      MTLPixelFormat stencil_fmt) {
    id<MTLLibrary> lib = instance.GetDefaultLibrary();
    id<MTLDevice> dev = instance.GetDevice();
    if (!lib || !dev || !frag_name) return nil;
    NSError* err = nil;
    if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            id<MTL4Compiler> comp4 = (id<MTL4Compiler>)instance.GetCompiler4();
            if (!comp4) return nil;
            MTL4LibraryFunctionDescriptor* vfd = [[MTL4LibraryFunctionDescriptor alloc] init];
            vfd.library = lib;
            vfd.name = @"metal_full_screen_triangle_vert";
            MTL4LibraryFunctionDescriptor* ffd = [[MTL4LibraryFunctionDescriptor alloc] init];
            ffd.library = lib;
            ffd.name = frag_name;
            MTL4RenderPipelineDescriptor* desc4 = [[MTL4RenderPipelineDescriptor alloc] init];
            desc4.vertexFunctionDescriptor = vfd;
            desc4.fragmentFunctionDescriptor = ffd;
            if (color_fmt != MTLPixelFormatInvalid) {
                desc4.colorAttachments[0].pixelFormat = color_fmt;
            }
            return [comp4 newRenderPipelineStateWithDescriptor:desc4
                                           compilerTaskOptions:nil
                                                         error:&err];
        }
#endif
        return nil;
    }

    MTLRenderPipelineDescriptor* desc = [[MTLRenderPipelineDescriptor alloc] init];
    desc.vertexFunction = fullscreen_vert;
    desc.fragmentFunction = [lib newFunctionWithName:frag_name];
    if (!desc.vertexFunction || !desc.fragmentFunction) return nil;
    if (color_fmt != MTLPixelFormatInvalid) {
        desc.colorAttachments[0].pixelFormat = color_fmt;
    }
    if (depth_fmt != MTLPixelFormatInvalid) {
        desc.depthAttachmentPixelFormat = depth_fmt;
    }
    if (stencil_fmt != MTLPixelFormatInvalid) {
        desc.stencilAttachmentPixelFormat = stencil_fmt;
    }
    return [dev newRenderPipelineStateWithDescriptor:desc error:&err];
}

void BlitHelper::EnsureStencilStates() {
    if (stencil_bit_states[0]) return;
    id<MTLDevice> dev = instance.GetDevice();
    if (!dev) return;
    for (u32 bit = 0; bit < 8; ++bit) {
        MTLStencilDescriptor* sd = [[MTLStencilDescriptor alloc] init];
        sd.stencilCompareFunction = MTLCompareFunctionAlways;
        sd.stencilFailureOperation = MTLStencilOperationKeep;
        sd.depthFailureOperation = MTLStencilOperationKeep;
        sd.depthStencilPassOperation = MTLStencilOperationReplace;
        sd.readMask = 0xFF;
        sd.writeMask = (1u << bit);

        MTLDepthStencilDescriptor* dsd = [[MTLDepthStencilDescriptor alloc] init];
        dsd.depthCompareFunction = MTLCompareFunctionAlways;
        dsd.depthWriteEnabled = NO;
        dsd.frontFaceStencil = sd;
        dsd.backFaceStencil = sd;
        stencil_bit_states[bit] = [dev newDepthStencilStateWithDescriptor:dsd];
    }
}

id<MTLRenderPipelineState> BlitHelper::GetColorBlitPipeline(MTLPixelFormat format,
                                                            bool box_filter) {
    const u64 key = (static_cast<u64>(format) << 1) | (box_filter ? 1ULL : 0ULL);
    if (auto it = color_pipelines.find(key); it != color_pipelines.end()) {
        return it->second;
    }
    id<MTLRenderPipelineState> pso = BuildRenderPSO(
        box_filter ? @"metal_display_transfer_box_frag" : @"metal_blit_color_frag", format,
        MTLPixelFormatInvalid, MTLPixelFormatInvalid);
    if (pso) {
        color_pipelines.emplace(key, pso);
    }
    return pso;
}

id<MTLRenderPipelineState> BlitHelper::GetDepthBlitPipeline(MTLPixelFormat format,
                                                            bool from_rgba8, bool with_stencil) {
    const bool attach_stencil =
        with_stencil && (format == MTLPixelFormatDepth32Float_Stencil8);
    const MTLPixelFormat key_fmt = instance.IsMetal4Active() ? MTLPixelFormatDepth32Float : format;
    const bool key_stencil = instance.IsMetal4Active() ? false : attach_stencil;
    const u64 key = (static_cast<u64>(key_fmt) << 2) | (from_rgba8 ? 2ULL : 0ULL) |
                    (key_stencil ? 1ULL : 0ULL);
    if (auto it = depth_pipelines.find(key); it != depth_pipelines.end()) {
        return it->second;
    }
    id<MTLRenderPipelineState> pso = BuildRenderPSO(
        from_rgba8 ? @"metal_rgba8_to_d24s8_depth_frag" : @"metal_blit_depth_frag",
        MTLPixelFormatInvalid, format, attach_stencil ? format : MTLPixelFormatInvalid);
    if (pso) {
        depth_pipelines.emplace(key, pso);
    }
    return pso;
}

id<MTLRenderPipelineState> BlitHelper::GetStencilBitPipeline(MTLPixelFormat format,
                                                             bool from_rgba8) {
    const MTLPixelFormat key_fmt = instance.IsMetal4Active() ? MTLPixelFormatDepth32Float : format;
    const u64 key = (static_cast<u64>(key_fmt) << 1) | (from_rgba8 ? 1ULL : 0ULL);
    if (auto it = stencil_pipelines.find(key); it != stencil_pipelines.end()) {
        return it->second;
    }
    id<MTLRenderPipelineState> pso = BuildRenderPSO(
        from_rgba8 ? @"metal_rgba8_to_d24s8_stencil_bit_frag" : @"metal_blit_stencil_bit_frag",
        MTLPixelFormatInvalid, format, format);
    if (pso) {
        stencil_pipelines.emplace(key, pso);
    }
    return pso;
}

id<MTLRenderPipelineState> BlitHelper::GetPacked16Pipeline(MTLPixelFormat format) {
    const u64 key = static_cast<u64>(format);
    if (auto it = packed16_pipelines.find(key); it != packed16_pipelines.end()) {
        return it->second;
    }
    id<MTLRenderPipelineState> pso =
        BuildRenderPSO(@"metal_reinterpret_packed16_frag", format, MTLPixelFormatInvalid,
                       MTLPixelFormatInvalid);
    if (pso) {
        packed16_pipelines.emplace(key, pso);
    }
    return pso;
}

id<MTLRenderPipelineState> BlitHelper::GetClearColorPipeline(MTLPixelFormat format) {
    const u64 key = static_cast<u64>(format);
    if (auto it = clear_color_pipelines.find(key); it != clear_color_pipelines.end()) {
        return it->second;
    }
    id<MTLRenderPipelineState> pso = BuildRenderPSO(
        @"metal_clear_color_frag", format, MTLPixelFormatInvalid, MTLPixelFormatInvalid);
    if (pso) {
        clear_color_pipelines.emplace(key, pso);
    }
    return pso;
}

id<MTLRenderPipelineState> BlitHelper::GetClearDepthPipeline(MTLPixelFormat format,
                                                             bool with_stencil) {
    const bool attach_stencil =
        with_stencil && (format == MTLPixelFormatDepth32Float_Stencil8);
    const MTLPixelFormat key_fmt = instance.IsMetal4Active() ? MTLPixelFormatDepth32Float : format;
    const bool key_stencil = instance.IsMetal4Active() ? false : attach_stencil;
    const u64 key = (static_cast<u64>(key_fmt) << 1) | (key_stencil ? 1ULL : 0ULL);
    if (auto it = clear_depth_pipelines.find(key); it != clear_depth_pipelines.end()) {
        return it->second;
    }
    id<MTLRenderPipelineState> pso = BuildRenderPSO(
        @"metal_clear_depth_frag", MTLPixelFormatInvalid, format,
        attach_stencil ? format : MTLPixelFormatInvalid);
    if (pso) {
        clear_depth_pipelines.emplace(key, pso);
    }
    return pso;
}

void BlitHelper::ClearTextureRect(id<MTLTexture> tex, const VideoCore::TextureClear& clear,
                                  bool is_color) {
    if (!tex) return;
    const u32 slices = (tex.textureType == MTLTextureTypeCube)
                           ? 6u
                           : static_cast<u32>(std::max<NSUInteger>(1u, tex.arrayLength));
    if (clear.texture_level >= tex.mipmapLevelCount || clear.texture_layer >= slices) {
        return;
    }
    const u32 mip_w = std::max<u32>(1u, static_cast<u32>(tex.width) >> clear.texture_level);
    const u32 mip_h = std::max<u32>(1u, static_cast<u32>(tex.height) >> clear.texture_level);
    const u32 left = std::min(clear.texture_rect.left, mip_w);
    const u32 bottom = std::min(clear.texture_rect.bottom, mip_h);
    const u32 right = std::min(clear.texture_rect.right, mip_w);
    const u32 top = std::min(clear.texture_rect.top, mip_h);
    if (right <= left || top <= bottom) {
        return;
    }

    const bool full_mip_rect = (left == 0 && bottom == 0 && right == mip_w && top == mip_h);
    renderpass_cache.EndRendering();
    scheduler.NoteTextureTouchedInCb4(tex);

    @autoreleasepool {
        const bool is_m4 = instance.IsMetal4Active();
        const bool has_stencil =
            !is_color && (tex.pixelFormat == MTLPixelFormatDepth32Float_Stencil8);
        const auto fill_clear_rp = [&](auto* rp) {
            if (is_color) {
                rp.colorAttachments[0].texture = tex;
                rp.colorAttachments[0].level = clear.texture_level;
                rp.colorAttachments[0].slice = clear.texture_layer;
                rp.colorAttachments[0].loadAction =
                    full_mip_rect ? MTLLoadActionClear : MTLLoadActionLoad;
                rp.colorAttachments[0].clearColor =
                    MTLClearColorMake(clear.value.color[0], clear.value.color[1],
                                      clear.value.color[2], clear.value.color[3]);
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            } else {
                rp.depthAttachment.texture = tex;
                rp.depthAttachment.level = clear.texture_level;
                rp.depthAttachment.slice = clear.texture_layer;
                rp.depthAttachment.loadAction =
                    full_mip_rect ? MTLLoadActionClear : MTLLoadActionLoad;
                rp.depthAttachment.clearDepth = clear.value.depth;
                rp.depthAttachment.storeAction = MTLStoreActionStore;
                if (has_stencil) {
                    rp.stencilAttachment.texture = tex;
                    rp.stencilAttachment.level = clear.texture_level;
                    rp.stencilAttachment.slice = clear.texture_layer;
                    rp.stencilAttachment.loadAction =
                        full_mip_rect ? MTLLoadActionClear : MTLLoadActionLoad;
                    rp.stencilAttachment.clearStencil = clear.value.stencil;
                    rp.stencilAttachment.storeAction = MTLStoreActionStore;
                }
            }
        };

        if (is_m4) {
#if RB_HAS_METAL4_SDK
            if (@available(iOS 26.0, *)) {
                id cb4 = scheduler.CommandBuffer4();
                if (!cb4) return;
                MTL4RenderPassDescriptor* rp = [[MTL4RenderPassDescriptor alloc] init];
                fill_clear_rp(rp);
                id<MTL4RenderCommandEncoder> enc4 =
                    [(id<MTL4CommandBuffer>)cb4 renderCommandEncoderWithDescriptor:rp];
                if (!enc4) return;
                enc4.label = full_mip_rect ? @"AzaharMetal.ClearPass4" : @"AzaharMetal.ClearRectPass4";
                scheduler.EmitRenderPassEntryBarrier4(enc4, &tex, 1u, nullptr, 0u);
                if (!full_mip_rect) {
                    id<MTLRenderPipelineState> pso =
                        is_color ? GetClearColorPipeline(tex.pixelFormat)
                                 : GetClearDepthPipeline(tex.pixelFormat, has_stencil);
                    if (pso) {
                        BlitPushConstants v_pc{};
                        v_pc.tex_scale[0] = 1.0f;
                        v_pc.tex_scale[1] = 1.0f;
                        ClearPushConstants f_pc{};
                        f_pc.color[0] = clear.value.color[0];
                        f_pc.color[1] = clear.value.color[1];
                        f_pc.color[2] = clear.value.color[2];
                        f_pc.color[3] = clear.value.color[3];
                        f_pc.depth = clear.value.depth;
                        auto [v_addr, v_ptr] = scheduler.AllocateInline4(sizeof(v_pc));
                        auto [f_addr, f_ptr] = scheduler.AllocateInline4(sizeof(f_pc));
                        if (v_ptr && f_ptr) {
                            std::memcpy(v_ptr, &v_pc, sizeof(v_pc));
                            std::memcpy(f_ptr, &f_pc, sizeof(f_pc));
                            id<MTL4ArgumentTable> vs_tbl =
                                (id<MTL4ArgumentTable>)scheduler.VsArgTable();
                            id<MTL4ArgumentTable> fs_tbl =
                                (id<MTL4ArgumentTable>)scheduler.FsArgTable();
                            [vs_tbl setAddress:v_addr atIndex:0];
                            [fs_tbl setAddress:f_addr atIndex:0];
                            [enc4 setArgumentTable:vs_tbl atStages:MTLRenderStageVertex];
                            [enc4 setArgumentTable:fs_tbl atStages:MTLRenderStageFragment];
                            [enc4 setRenderPipelineState:pso];
                            [enc4 setViewport:MTLViewport{
                                                  static_cast<double>(left),
                                                  static_cast<double>(bottom),
                                                  static_cast<double>(right - left),
                                                  static_cast<double>(top - bottom),
                                                  0.0,
                                                  1.0,
                                              }];
                            [enc4 setScissorRect:MTLScissorRect{left, bottom, right - left,
                                                                top - bottom}];
                            if (!is_color) {
                                [enc4 setDepthStencilState:(has_stencil ? depth_stencil_write_state
                                                                        : depth_write_state)];
                                if (has_stencil) {
                                    [enc4 setStencilFrontReferenceValue:clear.value.stencil
                                                     backReferenceValue:clear.value.stencil];
                                }
                            }
                            [enc4 drawPrimitives:MTLPrimitiveTypeTriangle
                                     vertexStart:0
                                     vertexCount:3
                                   instanceCount:1];
                        }
                    }
                }
                [enc4 endEncoding];
                scheduler.MarkRenderWrite4(tex, nil);
                scheduler.NoteNonPassCommand();
            }
#endif
            return;
        }

        id<MTLCommandBuffer> cmd = scheduler.CommandBuffer();
        if (!cmd) return;

        MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
        fill_clear_rp(rp);

        id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
        if (!enc) return;
        enc.label = full_mip_rect ? @"AzaharMetal.ClearPass" : @"AzaharMetal.ClearRectPass";
        if (!full_mip_rect) {
            id<MTLRenderPipelineState> pso =
                is_color ? GetClearColorPipeline(tex.pixelFormat)
                         : GetClearDepthPipeline(tex.pixelFormat, has_stencil);
            if (pso) {
                BlitPushConstants v_pc{};
                v_pc.tex_scale[0] = 1.0f;
                v_pc.tex_scale[1] = 1.0f;
                ClearPushConstants f_pc{};
                f_pc.color[0] = clear.value.color[0];
                f_pc.color[1] = clear.value.color[1];
                f_pc.color[2] = clear.value.color[2];
                f_pc.color[3] = clear.value.color[3];
                f_pc.depth = clear.value.depth;
                [enc setRenderPipelineState:pso];
                [enc setViewport:MTLViewport{
                                     static_cast<double>(left),
                                     static_cast<double>(bottom),
                                     static_cast<double>(right - left),
                                     static_cast<double>(top - bottom),
                                     0.0,
                                     1.0,
                                 }];
                [enc setScissorRect:MTLScissorRect{left, bottom, right - left, top - bottom}];
                if (!is_color) {
                    [enc setDepthStencilState:(has_stencil ? depth_stencil_write_state
                                                           : depth_write_state)];
                    if (has_stencil) {
                        [enc setStencilReferenceValue:clear.value.stencil];
                    }
                }
                [enc setVertexBytes:&v_pc length:sizeof(v_pc) atIndex:0];
                [enc setFragmentBytes:&f_pc length:sizeof(f_pc) atIndex:0];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            }
        }
        [enc endEncoding];
        scheduler.NoteNonPassCommand();
    }
}

void BlitHelper::BlitColorTexture(id<MTLTexture> src_tex, u32 src_level, u32 src_layer,
                                  id<MTLTexture> dst_tex, u32 dst_level, u32 dst_layer,
                                  const VideoCore::TextureBlit& blit, bool linear, u32 box_flags) {
    if (!src_tex || !dst_tex) return;
    renderpass_cache.EndRendering();
    scheduler.NoteTextureTouchedInCb4(src_tex);
    scheduler.NoteTextureTouchedInCb4(dst_tex);

    PruneRetiredViews();

    @autoreleasepool {
        id<MTLRenderPipelineState> pso =
            GetColorBlitPipeline(dst_tex.pixelFormat, box_flags != 0);
        if (!pso) return;

        const u32 src_slices = (src_tex.textureType == MTLTextureTypeCube)
                                   ? 6u
                                   : static_cast<u32>(std::max<NSUInteger>(1u, src_tex.arrayLength));
        const u32 dst_slices = (dst_tex.textureType == MTLTextureTypeCube)
                                   ? 6u
                                   : static_cast<u32>(std::max<NSUInteger>(1u, dst_tex.arrayLength));
        if (src_level >= src_tex.mipmapLevelCount || dst_level >= dst_tex.mipmapLevelCount ||
            src_layer >= src_slices || dst_layer >= dst_slices) {
            return;
        }
        const u32 src_w = std::max<u32>(1u, static_cast<u32>(src_tex.width) >> src_level);
        const u32 src_h = std::max<u32>(1u, static_cast<u32>(src_tex.height) >> src_level);
        const u32 dst_w = std::max<u32>(1u, static_cast<u32>(dst_tex.width) >> dst_level);
        const u32 dst_h = std::max<u32>(1u, static_cast<u32>(dst_tex.height) >> dst_level);

        const u32 dst_left = std::min(blit.dst_rect.left, dst_w);
        const u32 dst_bottom = std::min(blit.dst_rect.bottom, dst_h);
        const u32 dst_right = std::min(blit.dst_rect.right, dst_w);
        const u32 dst_top = std::min(blit.dst_rect.top, dst_h);
        if (dst_right <= dst_left || dst_top <= dst_bottom) return;

        const bool full_dst =
            (dst_left == 0 && dst_bottom == 0 && dst_right == dst_w && dst_top == dst_h);

        const s32 src_dx = static_cast<s32>(blit.src_rect.right) - static_cast<s32>(blit.src_rect.left);
        const s32 src_dy = static_cast<s32>(blit.src_rect.top) - static_cast<s32>(blit.src_rect.bottom);
        BlitPushConstants pc{};
        pc.tex_offset[0] = static_cast<f32>(blit.src_rect.left) / static_cast<f32>(src_w);
        pc.tex_offset[1] = static_cast<f32>(blit.src_rect.bottom) / static_cast<f32>(src_h);
        pc.tex_scale[0] = static_cast<f32>(src_dx) / static_cast<f32>(src_w);
        pc.tex_scale[1] = static_cast<f32>(src_dy) / static_cast<f32>(src_h);
        pc.flags = box_flags;
        pc.texel_size[0] = 1.0f / static_cast<f32>(src_w);
        pc.texel_size[1] = 1.0f / static_cast<f32>(src_h);

        id<MTLTexture> sample_src = src_tex;
        if (src_level != 0 || src_layer != 0 || src_tex.textureType == MTLTextureTypeCube) {
            if (src_tex.textureType == MTLTextureTypeCube &&
                (src_tex.usage & MTLTextureUsagePixelFormatView) == 0) {
                return;
            }
            sample_src = [src_tex newTextureViewWithPixelFormat:src_tex.pixelFormat
                                                    textureType:MTLTextureType2D
                                                         levels:NSMakeRange(src_level, 1)
                                                         slices:NSMakeRange(src_layer, 1)];
            if (!sample_src) {
                return;
            }
            if (instance.IsMetal4Active()) {
                instance.RegisterAllocation(sample_src);
                retired_views.emplace_back(scheduler.CurrentTick(), sample_src);
            }
        }
        id<MTLSamplerState> smp = linear ? linear_sampler : nearest_sampler;

        if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
            if (@available(iOS 26.0, *)) {
                id cb4 = scheduler.CommandBuffer4();
                if (!cb4) return;
                MTL4RenderPassDescriptor* rp = [[MTL4RenderPassDescriptor alloc] init];
                rp.colorAttachments[0].texture = dst_tex;
                rp.colorAttachments[0].level = dst_level;
                rp.colorAttachments[0].slice = dst_layer;
                rp.colorAttachments[0].loadAction =
                    full_dst ? MTLLoadActionDontCare : MTLLoadActionLoad;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTL4RenderCommandEncoder> enc4 =
                    [(id<MTL4CommandBuffer>)cb4 renderCommandEncoderWithDescriptor:rp];
                if (!enc4) return;
                enc4.label = @"AzaharMetal.ColorBlit4";
                scheduler.EmitRenderPassEntryBarrier4(enc4, &dst_tex, 1u, &sample_src, 1u);
                auto [pc_addr, pc_ptr] = scheduler.AllocateInline4(sizeof(pc));
                if (pc_ptr) {
                    std::memcpy(pc_ptr, &pc, sizeof(pc));
                    id<MTL4ArgumentTable> vs_tbl = (id<MTL4ArgumentTable>)scheduler.VsArgTable();
                    id<MTL4ArgumentTable> fs_tbl = (id<MTL4ArgumentTable>)scheduler.FsArgTable();
                    [vs_tbl setAddress:pc_addr atIndex:0];
                    [fs_tbl setAddress:pc_addr atIndex:0];
                    [fs_tbl setTexture:sample_src.gpuResourceID atIndex:0];
                    [fs_tbl setSamplerState:smp.gpuResourceID atIndex:0];
                    [enc4 setArgumentTable:vs_tbl atStages:MTLRenderStageVertex];
                    [enc4 setArgumentTable:fs_tbl atStages:MTLRenderStageFragment];
                    [enc4 setRenderPipelineState:pso];
                    [enc4 setViewport:MTLViewport{
                                          static_cast<double>(dst_left),
                                          static_cast<double>(dst_bottom),
                                          static_cast<double>(dst_right - dst_left),
                                          static_cast<double>(dst_top - dst_bottom),
                                          0.0,
                                          1.0,
                                      }];
                    [enc4 setScissorRect:MTLScissorRect{dst_left, dst_bottom, dst_right - dst_left,
                                                        dst_top - dst_bottom}];
                    [enc4 drawPrimitives:MTLPrimitiveTypeTriangle
                             vertexStart:0
                             vertexCount:3
                           instanceCount:1];
                }
                [enc4 endEncoding];
                scheduler.MarkRenderWrite4(dst_tex, nil);
                scheduler.NoteNonPassCommand();
                if (Mk7DiagCapture* diag = scheduler.ActiveMk7Diag()) {
                    Mk7DiagOp op{};
                    op.kind = Mk7DiagOp::Kind::Blit;
                    op.w = dst_w;
                    op.h = dst_h;
                    op.full_w = src_w;
                    op.full_h = src_h;
                    op.color_fmt = static_cast<u32>(dst_tex.pixelFormat);
                    op.depth_fmt = static_cast<u32>(src_tex.pixelFormat);
                    op.la[0] = full_dst ? 'D' : 'L';
                    op.sa[0] = 'S';
                    op.ent_bar_kind = scheduler.ConsumeLastEntryBarrierKind4();
                    if (diag->pending_blit.valid) {
                        op.blit = std::move(diag->pending_blit);
                        diag->pending_blit = {};
                    } else {
                        op.blit.valid = true;
                        op.blit.src_w = src_w;
                        op.blit.src_h = src_h;
                        op.blit.dst_w = dst_w;
                        op.blit.dst_h = dst_h;
                        op.blit.srect = {blit.src_rect.left, blit.src_rect.bottom,
                                         blit.src_rect.right, blit.src_rect.top};
                        op.blit.drect = {blit.dst_rect.left, blit.dst_rect.bottom,
                                         blit.dst_rect.right, blit.dst_rect.top};
                        op.blit.linear = linear;
                        op.blit.box_flags = box_flags;
                        op.blit.t2skip = "direct";
                    }
                    const int op_idx = static_cast<int>(diag->ops.size());
                    const bool want_iso = diag->isolate_flushes && (diag->ops.size() < 10u);
                    diag->ops.push_back(std::move(op));
                    scheduler.SetPendingMk7DiagOp(op_idx);
                    if (want_iso && !scheduler.IsSubmitting()) {
                        scheduler.Flush();
                    }
                }
            }
#endif
            return;
        }

        id<MTLCommandBuffer> cmd = scheduler.CommandBuffer();
        if (!cmd) return;

        MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = dst_tex;
        rp.colorAttachments[0].level = dst_level;
        rp.colorAttachments[0].slice = dst_layer;
        rp.colorAttachments[0].loadAction =
            full_dst ? MTLLoadActionDontCare : MTLLoadActionLoad;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;

        id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
        enc.label = @"AzaharMetal.ColorBlit";
        [enc setRenderPipelineState:pso];
        [enc setViewport:MTLViewport{
                             static_cast<double>(dst_left),
                             static_cast<double>(dst_bottom),
                             static_cast<double>(dst_right - dst_left),
                             static_cast<double>(dst_top - dst_bottom),
                             0.0,
                             1.0,
                         }];
        [enc setScissorRect:MTLScissorRect{
                                dst_left,
                                dst_bottom,
                                dst_right - dst_left,
                                dst_top - dst_bottom,
                            }];

        [enc setVertexBytes:&pc length:sizeof(pc) atIndex:0];
        [enc setFragmentBytes:&pc length:sizeof(pc) atIndex:0];
        [enc setFragmentTexture:sample_src atIndex:0];
        [enc setFragmentSamplerState:smp atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding];
        scheduler.NoteNonPassCommand();
    }
}

bool BlitHelper::BlitTextures(Surface& source, Surface& dest, const VideoCore::TextureBlit& blit) {
    source.EnsureMaterialized();
    dest.EnsureMaterialized();
    dest.ClearPreStagedDepth();
    dest.populated_by_copy = false;
    if (source.type == VideoCore::SurfaceType::Depth ||
        source.type == VideoCore::SurfaceType::DepthStencil) {
        return BlitDepthStencil(source, dest, blit);
    }
    const u32 src_w = blit.src_rect.right > blit.src_rect.left
                          ? (blit.src_rect.right - blit.src_rect.left)
                          : (blit.src_rect.left - blit.src_rect.right);
    const u32 src_h = blit.src_rect.top > blit.src_rect.bottom
                          ? (blit.src_rect.top - blit.src_rect.bottom)
                          : (blit.src_rect.bottom - blit.src_rect.top);
    const u32 dst_w = blit.dst_rect.right > blit.dst_rect.left
                          ? (blit.dst_rect.right - blit.dst_rect.left)
                          : 0u;
    const u32 dst_h = blit.dst_rect.top > blit.dst_rect.bottom
                          ? (blit.dst_rect.top - blit.dst_rect.bottom)
                          : 0u;
    const bool linear = (dest.type == VideoCore::SurfaceType::Color) &&
                        (src_w != dst_w || src_h != dst_h);
    BlitColorTexture(source.Texture(), blit.src_level, blit.src_layer, dest.Texture(),
                     blit.dst_level, blit.dst_layer, blit, linear, 0);
    return true;
}

bool BlitHelper::BlitDisplayTransfer(Surface& source, Surface& dest,
                                     const VideoCore::TextureBlit& blit, u32 scale_flags) {
    source.EnsureMaterialized();
    dest.EnsureMaterialized();
    dest.ClearPreStagedDepth();
    dest.populated_by_copy = false;
    BlitColorTexture(source.Texture(), blit.src_level, blit.src_layer, dest.Texture(),
                     blit.dst_level, blit.dst_layer, blit, true, scale_flags);
    return true;
}

bool BlitHelper::BlitDepthStencil(Surface& source, Surface& dest,
                                  const VideoCore::TextureBlit& blit) {
    source.EnsureMaterialized();
    dest.EnsureMaterialized();
    dest.ClearPreStagedDepth();
    dest.populated_by_copy = false;

    const u32 dw = dest.GetScaledWidth();
    const u32 dh = dest.GetScaledHeight();
    const bool full_dst =
        (blit.dst_level == 0 && blit.dst_layer == 0 && blit.dst_rect.left == 0 &&
         blit.dst_rect.bottom == 0 && blit.dst_rect.right >= dw && blit.dst_rect.top >= dh);

    // If source stencil is virtual and we overwrite the whole destination, propagate virtual
    // stencil directly and skip the 8-pass stencil bit-blit!
    bool copy_stencil = true;
    if (source.stencil_virtual && full_dst &&
        dest.pixel_format == VideoCore::PixelFormat::D24S8) {
        dest.stencil_virtual = true;
        dest.stencil_value = source.stencil_value;
        copy_stencil = false;
    } else {
        source.EnsureStencilMaterialized();
        if (dest.stencil_virtual && !full_dst) {
            dest.EnsureStencilMaterialized();
        }
        dest.stencil_virtual = false;
    }

    return BlitDepthStencilRaw(source.Texture(),
                               copy_stencil ? source.StencilView() : nil,
                               dest.Texture(), blit, copy_stencil);
}

bool BlitHelper::BlitDepthStencilRaw(id<MTLTexture> src_tex, id<MTLTexture> src_stencil,
                                     id<MTLTexture> dst_tex, const VideoCore::TextureBlit& blit,
                                     bool copy_stencil) {
    if (!src_tex || !dst_tex) return false;

    renderpass_cache.EndRendering();
    scheduler.NoteTextureTouchedInCb4(src_tex);
    if (src_stencil) {
        scheduler.NoteTextureTouchedInCb4(src_stencil);
    }
    scheduler.NoteTextureTouchedInCb4(dst_tex);

    @autoreleasepool {
        if (blit.src_level >= src_tex.mipmapLevelCount ||
            blit.dst_level >= dst_tex.mipmapLevelCount) {
            return true;
        }
        const u32 src_w = std::max<u32>(1u, static_cast<u32>(src_tex.width) >> blit.src_level);
        const u32 src_h = std::max<u32>(1u, static_cast<u32>(src_tex.height) >> blit.src_level);
        const u32 dst_w = std::max<u32>(1u, static_cast<u32>(dst_tex.width) >> blit.dst_level);
        const u32 dst_h = std::max<u32>(1u, static_cast<u32>(dst_tex.height) >> blit.dst_level);

        const u32 dst_left = std::min(blit.dst_rect.left, dst_w);
        const u32 dst_bottom = std::min(blit.dst_rect.bottom, dst_h);
        const u32 dst_right = std::min(blit.dst_rect.right, dst_w);
        const u32 dst_top = std::min(blit.dst_rect.top, dst_h);
        if (dst_right <= dst_left || dst_top <= dst_bottom) return true;

        const s32 src_dx = static_cast<s32>(blit.src_rect.right) - static_cast<s32>(blit.src_rect.left);
        const s32 src_dy = static_cast<s32>(blit.src_rect.top) - static_cast<s32>(blit.src_rect.bottom);
        BlitPushConstants pc{};
        pc.tex_offset[0] = static_cast<f32>(blit.src_rect.left) / static_cast<f32>(src_w);
        pc.tex_offset[1] = static_cast<f32>(blit.src_rect.bottom) / static_cast<f32>(src_h);
        pc.tex_scale[0] = static_cast<f32>(src_dx) / static_cast<f32>(src_w);
        pc.tex_scale[1] = static_cast<f32>(src_dy) / static_cast<f32>(src_h);

        const bool has_stencil = copy_stencil &&
                                 (dst_tex.pixelFormat == MTLPixelFormatDepth32Float_Stencil8) &&
                                 (src_tex.pixelFormat == MTLPixelFormatDepth32Float_Stencil8);
        const bool full_dst =
            (dst_left == 0 && dst_bottom == 0 && dst_right == dst_w && dst_top == dst_h);

        if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
            if (@available(iOS 26.0, *)) {
                id cb4 = scheduler.CommandBuffer4();
                if (!cb4) return false;
                MTL4RenderPassDescriptor* rp = [[MTL4RenderPassDescriptor alloc] init];
                rp.depthAttachment.texture = dst_tex;
                rp.depthAttachment.level = blit.dst_level;
                rp.depthAttachment.slice = blit.dst_layer;
                rp.depthAttachment.loadAction = full_dst ? MTLLoadActionDontCare : MTLLoadActionLoad;
                rp.depthAttachment.storeAction = MTLStoreActionStore;
                if (has_stencil) {
                    rp.stencilAttachment.texture = dst_tex;
                    rp.stencilAttachment.level = blit.dst_level;
                    rp.stencilAttachment.slice = blit.dst_layer;
                    rp.stencilAttachment.loadAction =
                        full_dst ? MTLLoadActionClear : MTLLoadActionLoad;
                    rp.stencilAttachment.clearStencil = 0;
                    rp.stencilAttachment.storeAction = MTLStoreActionStore;
                }
                id<MTL4RenderCommandEncoder> enc4 =
                    [(id<MTL4CommandBuffer>)cb4 renderCommandEncoderWithDescriptor:rp];
                if (!enc4) return false;
                enc4.label = @"AzaharMetal.DepthStencilBlit4";
                id<MTLTexture> ds_reads[2] = {src_tex, src_stencil};
                const u32 ds_read_count = src_stencil ? 2u : 1u;
                scheduler.EmitRenderPassEntryBarrier4(enc4, &dst_tex, 1u, ds_reads, ds_read_count);
                id<MTL4ArgumentTable> vs_tbl = (id<MTL4ArgumentTable>)scheduler.VsArgTable();
                id<MTL4ArgumentTable> fs_tbl = (id<MTL4ArgumentTable>)scheduler.FsArgTable();
                [enc4 setArgumentTable:vs_tbl atStages:MTLRenderStageVertex];
                [enc4 setArgumentTable:fs_tbl atStages:MTLRenderStageFragment];
                [enc4 setViewport:MTLViewport{
                                      static_cast<double>(dst_left),
                                      static_cast<double>(dst_bottom),
                                      static_cast<double>(dst_right - dst_left),
                                      static_cast<double>(dst_top - dst_bottom),
                                      0.0,
                                      1.0,
                                  }];
                [enc4 setScissorRect:MTLScissorRect{dst_left, dst_bottom, dst_right - dst_left,
                                                    dst_top - dst_bottom}];

                if (id<MTLRenderPipelineState> depth_pso =
                        GetDepthBlitPipeline(dst_tex.pixelFormat, false, has_stencil)) {
                    auto [v_addr, v_ptr] = scheduler.AllocateInline4(sizeof(pc));
                    if (v_ptr) {
                        std::memcpy(v_ptr, &pc, sizeof(pc));
                        [vs_tbl setAddress:v_addr atIndex:0];
                        [fs_tbl setTexture:src_tex.gpuResourceID atIndex:0];
                        [fs_tbl setSamplerState:nearest_sampler.gpuResourceID atIndex:0];
                        [enc4 setRenderPipelineState:depth_pso];
                        if (has_stencil && !full_dst) {
                            [enc4 setStencilFrontReferenceValue:0 backReferenceValue:0];
                            [enc4 setDepthStencilState:depth_stencil_write_state];
                        } else {
                            [enc4 setDepthStencilState:depth_write_state];
                        }
                        [enc4 drawPrimitives:MTLPrimitiveTypeTriangle
                                 vertexStart:0
                                 vertexCount:3
                               instanceCount:1];
                    }
                }
                if (has_stencil) {
                    EnsureStencilStates();
                    id<MTLTexture> stencil_view = src_stencil;
                    id<MTLRenderPipelineState> stencil_pso =
                        GetStencilBitPipeline(dst_tex.pixelFormat, false);
                    if (stencil_view && stencil_pso) {
                        [enc4 setRenderPipelineState:stencil_pso];
                        [fs_tbl setTexture:stencil_view.gpuResourceID atIndex:0];
                        [enc4 setStencilFrontReferenceValue:0xFF backReferenceValue:0xFF];
                        for (u32 bit = 0; bit < 8; ++bit) {
                            pc.bit_mask = (1u << bit);
                            auto [f_addr, f_ptr] = scheduler.AllocateInline4(sizeof(pc));
                            if (f_ptr) {
                                std::memcpy(f_ptr, &pc, sizeof(pc));
                                [fs_tbl setAddress:f_addr atIndex:0];
                                [enc4 setDepthStencilState:stencil_bit_states[bit]];
                                [enc4 drawPrimitives:MTLPrimitiveTypeTriangle
                                         vertexStart:0
                                         vertexCount:3
                                       instanceCount:1];
                            }
                        }
                    }
                }
                [enc4 endEncoding];
                scheduler.MarkRenderWrite4(dst_tex, nil);
                scheduler.NoteNonPassCommand();
            }
#endif
            return true;
        }

        id<MTLCommandBuffer> cmd = scheduler.CommandBuffer();
        if (!cmd) return false;

        MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.depthAttachment.texture = dst_tex;
        rp.depthAttachment.level = blit.dst_level;
        rp.depthAttachment.slice = blit.dst_layer;
        rp.depthAttachment.loadAction = full_dst ? MTLLoadActionDontCare : MTLLoadActionLoad;
        rp.depthAttachment.storeAction = MTLStoreActionStore;
        if (has_stencil) {
            rp.stencilAttachment.texture = dst_tex;
            rp.stencilAttachment.level = blit.dst_level;
            rp.stencilAttachment.slice = blit.dst_layer;
            rp.stencilAttachment.loadAction = full_dst ? MTLLoadActionClear : MTLLoadActionLoad;
            rp.stencilAttachment.clearStencil = 0;
            rp.stencilAttachment.storeAction = MTLStoreActionStore;
        }

        id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
        enc.label = @"AzaharMetal.DepthStencilBlit";
        [enc setViewport:MTLViewport{
                             static_cast<double>(dst_left),
                             static_cast<double>(dst_bottom),
                             static_cast<double>(dst_right - dst_left),
                             static_cast<double>(dst_top - dst_bottom),
                             0.0,
                             1.0,
                         }];
        [enc setScissorRect:MTLScissorRect{
                                dst_left,
                                dst_bottom,
                                dst_right - dst_left,
                                dst_top - dst_bottom,
                            }];

        if (id<MTLRenderPipelineState> depth_pso =
                GetDepthBlitPipeline(dst_tex.pixelFormat, false, has_stencil)) {
            [enc setRenderPipelineState:depth_pso];
            if (has_stencil && !full_dst) {
                [enc setStencilReferenceValue:0];
                [enc setDepthStencilState:depth_stencil_write_state];
            } else {
                [enc setDepthStencilState:depth_write_state];
            }
            [enc setVertexBytes:&pc length:sizeof(pc) atIndex:0];
            [enc setFragmentTexture:src_tex atIndex:0];
            [enc setFragmentSamplerState:nearest_sampler atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        }

        if (has_stencil) {
            EnsureStencilStates();
            id<MTLTexture> stencil_view = src_stencil;
            id<MTLRenderPipelineState> stencil_pso =
                GetStencilBitPipeline(dst_tex.pixelFormat, false);
            if (stencil_view && stencil_pso) {
                [enc setRenderPipelineState:stencil_pso];
                [enc setFragmentTexture:stencil_view atIndex:0];
                [enc setStencilReferenceValue:0xFF];
                for (u32 bit = 0; bit < 8; ++bit) {
                    pc.bit_mask = (1u << bit);
                    [enc setDepthStencilState:stencil_bit_states[bit]];
                    [enc setFragmentBytes:&pc length:sizeof(pc) atIndex:0];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                }
            }
        }

        [enc endEncoding];
        scheduler.NoteNonPassCommand();
    }
    return true;
}

bool BlitHelper::ConvertDS24S8ToRGBA8(Surface& source, Surface& dest,
                                      const VideoCore::TextureCopy& copy) {
    source.EnsureMaterialized();
    source.EnsureStencilMaterialized();
    dest.EnsureMaterialized();
    dest.ClearPreStagedDepth();
    dest.populated_by_copy = false;
    const bool whole_dest =
        copy.dst_level == 0 && copy.dst_layer == 0 && copy.dst_offset.x == 0 &&
        copy.dst_offset.y == 0 && copy.extent.width >= dest.GetScaledWidth() &&
        copy.extent.height >= dest.GetScaledHeight();
    dest.EnsureShaderStorage(!whole_dest);
    if (!d24s8_to_rgba8_comp) return false;
    id<MTLTexture> depth_tex = source.Texture();
    id<MTLTexture> stencil_tex = source.StencilView();
    id<MTLTexture> dst_tex = dest.Texture();
    if (!depth_tex || !stencil_tex || !dst_tex) return false;

    renderpass_cache.EndRendering();
    scheduler.NoteTextureTouchedInCb4(depth_tex);
    scheduler.NoteTextureTouchedInCb4(stencil_tex);
    scheduler.NoteTextureTouchedInCb4(dst_tex);

    @autoreleasepool {
        ComputeCopyInfo info{};
        info.src_offset[0] = static_cast<s32>(copy.src_offset.x);
        info.src_offset[1] = static_cast<s32>(copy.src_offset.y);
        info.dst_offset[0] = static_cast<s32>(copy.dst_offset.x);
        info.dst_offset[1] = static_cast<s32>(copy.dst_offset.y);
        info.extent[0] = static_cast<s32>(copy.extent.width);
        info.extent[1] = static_cast<s32>(copy.extent.height);

        MTLSize tg = MTLSizeMake(8, 8, 1);
        MTLSize grid = MTLSizeMake((copy.extent.width + 7) / 8, (copy.extent.height + 7) / 8, 1);

        if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
            if (@available(iOS 26.0, *)) {
                id<MTL4ComputeCommandEncoder> enc4 =
                    (id<MTL4ComputeCommandEncoder>)scheduler.BeginComputeOrBlit4(
                        @"AzaharMetal.D24S8ToRGBA8_4");
                if (!enc4) return false;
                auto [i_addr, i_ptr] = scheduler.AllocateInline4(sizeof(info));
                if (i_ptr) {
                    std::memcpy(i_ptr, &info, sizeof(info));
                    id<MTL4ArgumentTable> cs_tbl = (id<MTL4ArgumentTable>)scheduler.CsArgTable();
                    [cs_tbl setTexture:depth_tex.gpuResourceID atIndex:0];
                    [cs_tbl setTexture:stencil_tex.gpuResourceID atIndex:1];
                    [cs_tbl setTexture:dst_tex.gpuResourceID atIndex:2];
                    [cs_tbl setAddress:i_addr atIndex:0];
                    [enc4 setComputePipelineState:d24s8_to_rgba8_comp];
                    [enc4 setArgumentTable:cs_tbl];
                    [enc4 dispatchThreadgroups:grid threadsPerThreadgroup:tg];
                }
                scheduler.EndComputeOrBlit4(enc4);
            }
#endif
            return true;
        }

        id<MTLCommandBuffer> cmd = scheduler.CommandBuffer();
        if (!cmd) return false;

        id<MTLComputeCommandEncoder> enc = [cmd computeCommandEncoder];
        enc.label = @"AzaharMetal.D24S8ToRGBA8";
        [enc setComputePipelineState:d24s8_to_rgba8_comp];
        [enc setTexture:depth_tex atIndex:0];
        [enc setTexture:stencil_tex atIndex:1];
        [enc setTexture:dst_tex atIndex:2];
        [enc setBytes:&info length:sizeof(info) atIndex:0];
        [enc dispatchThreadgroups:grid threadsPerThreadgroup:tg];
        [enc endEncoding];
        scheduler.NoteNonPassCommand();
    }
    return true;
}

bool BlitHelper::ConvertRGBA8ToD24S8(Surface& source, Surface& dest,
                                      const VideoCore::TextureCopy& copy) {
    source.EnsureMaterialized();
    dest.EnsureMaterialized();
    dest.ClearPreStagedDepth();
    dest.populated_by_copy = false;
    dest.stencil_virtual = false;
    id<MTLTexture> src_tex = source.Texture();
    id<MTLTexture> dst_tex = dest.Texture();
    if (!src_tex || !dst_tex) return false;

    renderpass_cache.EndRendering();
    scheduler.NoteTextureTouchedInCb4(src_tex);
    scheduler.NoteTextureTouchedInCb4(dst_tex);

    @autoreleasepool {
        const u32 dst_w = static_cast<u32>(dst_tex.width);
        const u32 dst_h = static_cast<u32>(dst_tex.height);
        if (copy.dst_offset.x >= dst_w || copy.dst_offset.y >= dst_h) return true;
        const u32 cw = std::min<u32>(copy.extent.width, dst_w - copy.dst_offset.x);
        const u32 ch = std::min<u32>(copy.extent.height, dst_h - copy.dst_offset.y);
        if (cw == 0 || ch == 0) return true;

        const u32 src_w = std::max<u32>(1u, static_cast<u32>(src_tex.width));
        const u32 src_h = std::max<u32>(1u, static_cast<u32>(src_tex.height));
        BlitPushConstants pc{};
        pc.tex_offset[0] = static_cast<f32>(copy.src_offset.x) / static_cast<f32>(src_w);
        pc.tex_offset[1] = static_cast<f32>(copy.src_offset.y) / static_cast<f32>(src_h);
        pc.tex_scale[0] = static_cast<f32>(cw) / static_cast<f32>(src_w);
        pc.tex_scale[1] = static_cast<f32>(ch) / static_cast<f32>(src_h);

        const bool has_stencil = (dst_tex.pixelFormat == MTLPixelFormatDepth32Float_Stencil8);
        const bool full_dst =
            (copy.dst_offset.x == 0 && copy.dst_offset.y == 0 && cw == dst_w && ch == dst_h);

        if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
            if (@available(iOS 26.0, *)) {
                id cb4 = scheduler.CommandBuffer4();
                if (!cb4) return false;
                MTL4RenderPassDescriptor* rp = [[MTL4RenderPassDescriptor alloc] init];
                rp.depthAttachment.texture = dst_tex;
                rp.depthAttachment.loadAction = full_dst ? MTLLoadActionDontCare : MTLLoadActionLoad;
                rp.depthAttachment.storeAction = MTLStoreActionStore;
                if (has_stencil) {
                    rp.stencilAttachment.texture = dst_tex;
                    rp.stencilAttachment.loadAction = full_dst ? MTLLoadActionClear : MTLLoadActionLoad;
                    rp.stencilAttachment.clearStencil = 0;
                    rp.stencilAttachment.storeAction = MTLStoreActionStore;
                }
                id<MTL4RenderCommandEncoder> enc4 =
                    [(id<MTL4CommandBuffer>)cb4 renderCommandEncoderWithDescriptor:rp];
                if (!enc4) return false;
                enc4.label = @"AzaharMetal.RGBA8ToD24S8_4";
                scheduler.EmitRenderPassEntryBarrier4(enc4, &dst_tex, 1u, &src_tex, 1u);
                id<MTL4ArgumentTable> vs_tbl = (id<MTL4ArgumentTable>)scheduler.VsArgTable();
                id<MTL4ArgumentTable> fs_tbl = (id<MTL4ArgumentTable>)scheduler.FsArgTable();
                [enc4 setArgumentTable:vs_tbl atStages:MTLRenderStageVertex];
                [enc4 setArgumentTable:fs_tbl atStages:MTLRenderStageFragment];
                [enc4 setViewport:MTLViewport{
                                      static_cast<double>(copy.dst_offset.x),
                                      static_cast<double>(copy.dst_offset.y),
                                      static_cast<double>(cw),
                                      static_cast<double>(ch),
                                      0.0,
                                      1.0,
                                  }];
                [enc4 setScissorRect:MTLScissorRect{copy.dst_offset.x, copy.dst_offset.y, cw, ch}];
                if (id<MTLRenderPipelineState> depth_pso =
                        GetDepthBlitPipeline(dst_tex.pixelFormat, true, has_stencil)) {
                    auto [v_addr, v_ptr] = scheduler.AllocateInline4(sizeof(pc));
                    if (v_ptr) {
                        std::memcpy(v_ptr, &pc, sizeof(pc));
                        [vs_tbl setAddress:v_addr atIndex:0];
                        [fs_tbl setTexture:src_tex.gpuResourceID atIndex:0];
                        [enc4 setRenderPipelineState:depth_pso];
                        if (has_stencil && !full_dst) {
                            [enc4 setStencilFrontReferenceValue:0 backReferenceValue:0];
                            [enc4 setDepthStencilState:depth_stencil_write_state];
                        } else {
                            [enc4 setDepthStencilState:depth_write_state];
                        }
                        [enc4 drawPrimitives:MTLPrimitiveTypeTriangle
                                 vertexStart:0
                                 vertexCount:3
                               instanceCount:1];
                    }
                }
                if (has_stencil) {
                    EnsureStencilStates();
                    if (id<MTLRenderPipelineState> stencil_pso =
                            GetStencilBitPipeline(dst_tex.pixelFormat, true)) {
                        [enc4 setRenderPipelineState:stencil_pso];
                        [fs_tbl setTexture:src_tex.gpuResourceID atIndex:0];
                        [enc4 setStencilFrontReferenceValue:0xFF backReferenceValue:0xFF];
                        for (u32 bit = 0; bit < 8; ++bit) {
                            pc.bit_mask = (1u << bit);
                            auto [f_addr, f_ptr] = scheduler.AllocateInline4(sizeof(pc));
                            if (f_ptr) {
                                std::memcpy(f_ptr, &pc, sizeof(pc));
                                [fs_tbl setAddress:f_addr atIndex:0];
                                [enc4 setDepthStencilState:stencil_bit_states[bit]];
                                [enc4 drawPrimitives:MTLPrimitiveTypeTriangle
                                         vertexStart:0
                                         vertexCount:3
                                       instanceCount:1];
                            }
                        }
                    }
                }
                [enc4 endEncoding];
                scheduler.MarkRenderWrite4(dst_tex, nil);
                scheduler.NoteNonPassCommand();
            }
#endif
            return true;
        }

        id<MTLCommandBuffer> cmd = scheduler.CommandBuffer();
        if (!cmd) return false;

        MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.depthAttachment.texture = dst_tex;
        rp.depthAttachment.loadAction = full_dst ? MTLLoadActionDontCare : MTLLoadActionLoad;
        rp.depthAttachment.storeAction = MTLStoreActionStore;
        if (has_stencil) {
            rp.stencilAttachment.texture = dst_tex;
            rp.stencilAttachment.loadAction = full_dst ? MTLLoadActionClear : MTLLoadActionLoad;
            rp.stencilAttachment.clearStencil = 0;
            rp.stencilAttachment.storeAction = MTLStoreActionStore;
        }

        id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
        enc.label = @"AzaharMetal.RGBA8ToD24S8";
        [enc setViewport:MTLViewport{
                             static_cast<double>(copy.dst_offset.x),
                             static_cast<double>(copy.dst_offset.y),
                             static_cast<double>(cw),
                             static_cast<double>(ch),
                             0.0,
                             1.0,
                         }];
        [enc setScissorRect:MTLScissorRect{
                                copy.dst_offset.x,
                                copy.dst_offset.y,
                                cw,
                                ch,
                            }];

        if (id<MTLRenderPipelineState> depth_pso =
                GetDepthBlitPipeline(dst_tex.pixelFormat, true, has_stencil)) {
            [enc setRenderPipelineState:depth_pso];
            if (has_stencil && !full_dst) {
                [enc setStencilReferenceValue:0];
                [enc setDepthStencilState:depth_stencil_write_state];
            } else {
                [enc setDepthStencilState:depth_write_state];
            }
            [enc setVertexBytes:&pc length:sizeof(pc) atIndex:0];
            [enc setFragmentTexture:src_tex atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        }

        if (has_stencil) {
            EnsureStencilStates();
            if (id<MTLRenderPipelineState> stencil_pso =
                    GetStencilBitPipeline(dst_tex.pixelFormat, true)) {
                [enc setRenderPipelineState:stencil_pso];
                [enc setFragmentTexture:src_tex atIndex:0];
                [enc setStencilReferenceValue:0xFF];
                for (u32 bit = 0; bit < 8; ++bit) {
                    pc.bit_mask = (1u << bit);
                    [enc setDepthStencilState:stencil_bit_states[bit]];
                    [enc setFragmentBytes:&pc length:sizeof(pc) atIndex:0];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                }
            }
        }
        [enc endEncoding];
        scheduler.NoteNonPassCommand();
    }
    return true;
}

bool BlitHelper::ReinterpretPacked16(Surface& source, Surface& dest,
                                     const VideoCore::TextureCopy& copy) {
    source.EnsureMaterialized();
    dest.EnsureMaterialized();
    dest.ClearPreStagedDepth();
    dest.populated_by_copy = false;
    id<MTLTexture> src_tex = source.Texture();
    id<MTLTexture> dst_tex = dest.Texture();
    if (!src_tex || !dst_tex) return false;

    renderpass_cache.EndRendering();
    scheduler.NoteTextureTouchedInCb4(src_tex);
    scheduler.NoteTextureTouchedInCb4(dst_tex);

    @autoreleasepool {
        id<MTLRenderPipelineState> pso = GetPacked16Pipeline(dst_tex.pixelFormat);
        if (!pso) return false;

        const u32 dst_w = static_cast<u32>(dst_tex.width);
        const u32 dst_h = static_cast<u32>(dst_tex.height);
        if (copy.dst_offset.x >= dst_w || copy.dst_offset.y >= dst_h) return true;
        const u32 cw = std::min<u32>(copy.extent.width, dst_w - copy.dst_offset.x);
        const u32 ch = std::min<u32>(copy.extent.height, dst_h - copy.dst_offset.y);
        if (cw == 0 || ch == 0) return true;

        const u32 src_w = std::max<u32>(1u, static_cast<u32>(src_tex.width));
        const u32 src_h = std::max<u32>(1u, static_cast<u32>(src_tex.height));
        BlitPushConstants pc{};
        pc.tex_offset[0] = static_cast<f32>(copy.src_offset.x) / static_cast<f32>(src_w);
        pc.tex_offset[1] = static_cast<f32>(copy.src_offset.y) / static_cast<f32>(src_h);
        pc.tex_scale[0] = static_cast<f32>(cw) / static_cast<f32>(src_w);
        pc.tex_scale[1] = static_cast<f32>(ch) / static_cast<f32>(src_h);
        pc.flags = Packed16Code(source.pixel_format) | (Packed16Code(dest.pixel_format) << 4u);
        const bool full_dst =
            (copy.dst_offset.x == 0 && copy.dst_offset.y == 0 && cw == dst_w && ch == dst_h);

        if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
            if (@available(iOS 26.0, *)) {
                id cb4 = scheduler.CommandBuffer4();
                if (!cb4) return false;
                MTL4RenderPassDescriptor* rp = [[MTL4RenderPassDescriptor alloc] init];
                rp.colorAttachments[0].texture = dst_tex;
                rp.colorAttachments[0].loadAction = full_dst ? MTLLoadActionDontCare : MTLLoadActionLoad;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTL4RenderCommandEncoder> enc4 =
                    [(id<MTL4CommandBuffer>)cb4 renderCommandEncoderWithDescriptor:rp];
                if (!enc4) return false;
                enc4.label = @"AzaharMetal.ReinterpretPacked16_4";
                scheduler.EmitRenderPassEntryBarrier4(enc4, &dst_tex, 1u, &src_tex, 1u);
                auto [pc_addr, pc_ptr] = scheduler.AllocateInline4(sizeof(pc));
                if (pc_ptr) {
                    std::memcpy(pc_ptr, &pc, sizeof(pc));
                    id<MTL4ArgumentTable> vs_tbl = (id<MTL4ArgumentTable>)scheduler.VsArgTable();
                    id<MTL4ArgumentTable> fs_tbl = (id<MTL4ArgumentTable>)scheduler.FsArgTable();
                    [vs_tbl setAddress:pc_addr atIndex:0];
                    [fs_tbl setAddress:pc_addr atIndex:0];
                    [fs_tbl setTexture:src_tex.gpuResourceID atIndex:0];
                    [enc4 setArgumentTable:vs_tbl atStages:MTLRenderStageVertex];
                    [enc4 setArgumentTable:fs_tbl atStages:MTLRenderStageFragment];
                    [enc4 setRenderPipelineState:pso];
                    [enc4 setViewport:MTLViewport{
                                          static_cast<double>(copy.dst_offset.x),
                                          static_cast<double>(copy.dst_offset.y),
                                          static_cast<double>(cw),
                                          static_cast<double>(ch),
                                          0.0,
                                          1.0,
                                      }];
                    [enc4 setScissorRect:MTLScissorRect{copy.dst_offset.x, copy.dst_offset.y, cw,
                                                        ch}];
                    [enc4 drawPrimitives:MTLPrimitiveTypeTriangle
                             vertexStart:0
                             vertexCount:3
                           instanceCount:1];
                }
                [enc4 endEncoding];
                scheduler.MarkRenderWrite4(dst_tex, nil);
                scheduler.NoteNonPassCommand();
            }
#endif
            return true;
        }

        id<MTLCommandBuffer> cmd = scheduler.CommandBuffer();
        if (!cmd) return false;

        MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = dst_tex;
        rp.colorAttachments[0].loadAction = full_dst ? MTLLoadActionDontCare : MTLLoadActionLoad;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;

        id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
        enc.label = @"AzaharMetal.ReinterpretPacked16";
        [enc setRenderPipelineState:pso];
        [enc setViewport:MTLViewport{
                             static_cast<double>(copy.dst_offset.x),
                             static_cast<double>(copy.dst_offset.y),
                             static_cast<double>(cw),
                             static_cast<double>(ch),
                             0.0,
                             1.0,
                         }];
        [enc setScissorRect:MTLScissorRect{
                                copy.dst_offset.x,
                                copy.dst_offset.y,
                                cw,
                                ch,
                            }];
        [enc setVertexBytes:&pc length:sizeof(pc) atIndex:0];
        [enc setFragmentBytes:&pc length:sizeof(pc) atIndex:0];
        [enc setFragmentTexture:src_tex atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding];
        scheduler.NoteNonPassCommand();
    }
    return true;
}

bool BlitHelper::DepthToBuffer(Surface& source, id<MTLBuffer> dst_buffer, u64 dst_offset,
                               const VideoCore::BufferTextureCopy& copy,
                               bool skip_stencil_materialize) {
    source.EnsureMaterialized();
    if (!skip_stencil_materialize) {
        source.EnsureStencilMaterialized();
    }
    id<MTLTexture> depth_tex = source.Texture();
    id<MTLTexture> stencil_tex =
        skip_stencil_materialize ? source.RawStencilView() : source.StencilView();
    return DepthToBufferRaw(depth_tex, stencil_tex, source.GetWidth(), source.GetHeight(),
                            source.pixel_format, dst_buffer, dst_offset, copy);
}

bool BlitHelper::DepthToBufferRaw(id<MTLTexture> depth_tex, id<MTLTexture> stencil_tex, u32 src_w,
                                  u32 src_h, VideoCore::PixelFormat format,
                                  id<MTLBuffer> dst_buffer, u64 dst_offset,
                                  const VideoCore::BufferTextureCopy& copy) {
    if (!depth_to_buffer_comp || !dst_buffer || !depth_tex) return false;

    renderpass_cache.EndRendering();
    scheduler.NoteTextureTouchedInCb4(depth_tex);
    if (stencil_tex) {
        scheduler.NoteTextureTouchedInCb4(stencil_tex);
    }

    @autoreleasepool {
        const u32 w = copy.texture_rect.GetWidth();
        const u32 h = copy.texture_rect.GetHeight();
        if (w == 0 || h == 0) {
            return false;
        }
        ComputeCopyInfo info{};
        info.src_offset[0] = static_cast<s32>(copy.texture_rect.left);
        info.src_offset[1] = static_cast<s32>(copy.texture_rect.bottom);
        // dst_offset carries source full texture dimensions for normalized sampling
        info.dst_offset[0] = static_cast<s32>(std::max<u32>(1u, src_w));
        info.dst_offset[1] = static_cast<s32>(std::max<u32>(1u, src_h));
        info.extent[0] = static_cast<s32>(w);
        info.extent[1] = static_cast<s32>(h);
        info.stride_pixels = w;
        u32 elem_bytes = 4u;
        if (format == VideoCore::PixelFormat::D16) {
            info.format_kind = 2u;
            elem_bytes = 2u;
        } else if (format == VideoCore::PixelFormat::D24) {
            info.format_kind = 1u;
            elem_bytes = 4u;
        } else {
            info.format_kind = 0u;
            elem_bytes = 4u;
        }
        const u64 required_bytes = static_cast<u64>(w) * static_cast<u64>(h) * elem_bytes;
        const u64 buf_len = static_cast<u64>(dst_buffer.length);
        if (dst_offset > buf_len || required_bytes > buf_len - dst_offset) {
            LOG_WARNING(Render,
                        "Metal BlitHelper::DepthToBuffer: output {}+{} exceeds buffer length {}",
                        dst_offset, required_bytes, buf_len);
            return false;
        }

        id<MTLTexture> bound_stencil = stencil_tex ? stencil_tex : dummy_uint_tex;
        if (!bound_stencil) {
            return false;
        }
        MTLSize tg = MTLSizeMake(8, 8, 1);
        MTLSize grid = MTLSizeMake((info.extent[0] + 7) / 8, (info.extent[1] + 7) / 8, 1);

        if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
            if (@available(iOS 26.0, *)) {
                id<MTL4ComputeCommandEncoder> enc4 =
                    (id<MTL4ComputeCommandEncoder>)scheduler.BeginComputeOrBlit4(
                        @"AzaharMetal.DepthToBuffer4");
                if (!enc4) return false;
                auto [i_addr, i_ptr] = scheduler.AllocateInline4(sizeof(info));
                if (i_ptr) {
                    std::memcpy(i_ptr, &info, sizeof(info));
                    id<MTL4ArgumentTable> cs_tbl = (id<MTL4ArgumentTable>)scheduler.CsArgTable();
                    [cs_tbl setTexture:depth_tex.gpuResourceID atIndex:0];
                    [cs_tbl setTexture:bound_stencil.gpuResourceID atIndex:1];
                    [cs_tbl setAddress:(dst_buffer.gpuAddress + dst_offset) atIndex:0];
                    [cs_tbl setAddress:i_addr atIndex:1];
                    [enc4 setComputePipelineState:depth_to_buffer_comp];
                    [enc4 setArgumentTable:cs_tbl];
                    [enc4 dispatchThreadgroups:grid threadsPerThreadgroup:tg];
                }
                scheduler.EndComputeOrBlit4(enc4);
            }
#endif
            return true;
        }

        id<MTLCommandBuffer> cmd = scheduler.CommandBuffer();
        if (!cmd) return false;

        id<MTLComputeCommandEncoder> enc = [cmd computeCommandEncoder];
        enc.label = @"AzaharMetal.DepthToBuffer";
        [enc setComputePipelineState:depth_to_buffer_comp];
        [enc setTexture:depth_tex atIndex:0];
        [enc setTexture:bound_stencil atIndex:1];
        [enc setBuffer:dst_buffer offset:static_cast<NSUInteger>(dst_offset) atIndex:0];
        [enc setBytes:&info length:sizeof(info) atIndex:1];
        [enc dispatchThreadgroups:grid threadsPerThreadgroup:tg];
        [enc endEncoding];
        scheduler.NoteNonPassCommand();
    }
    return true;
}

void BlitHelper::GenerateMipmaps(id<MTLTexture> texture) {
    if (!texture || texture.mipmapLevelCount <= 1) return;
    renderpass_cache.EndRendering();
    scheduler.NoteTextureTouchedInCb4(texture);

    @autoreleasepool {
        if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
            if (@available(iOS 26.0, *)) {
                id<MTL4ComputeCommandEncoder> enc4 =
                    (id<MTL4ComputeCommandEncoder>)scheduler.BeginComputeOrBlit4(
                        @"AzaharMetal.GenerateMipmaps4");
                if (!enc4) return;
                [enc4 generateMipmapsForTexture:texture];
                scheduler.EndComputeOrBlit4(enc4);
            }
#endif
            return;
        }
        id<MTLCommandBuffer> cmd = scheduler.CommandBuffer();
        if (!cmd) return;
        id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
        blit.label = @"AzaharMetal.GenerateMipmaps";
        [blit generateMipmapsForTexture:texture];
        [blit endEncoding];
        scheduler.NoteNonPassCommand();
    }
}

} // namespace Metal
