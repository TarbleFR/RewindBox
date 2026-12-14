// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// GPU-accelerated texture blit, display-transfer box downscale, D24S8<->RGBA8,
// depth-to-buffer download, and packed16 format reinterpretation using default.metallib.

#pragma once

#include <array>
#include <unordered_map>
#include <utility>
#include <vector>

#include "common/common_types.h"
#include "video_core/rasterizer_cache/pixel_format.h"
#include "video_core/rasterizer_cache/utils.h"

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

namespace Metal {

class Instance;
class Scheduler;
class RenderManager;
class Surface;

class BlitHelper {
public:
    explicit BlitHelper(const Instance& instance, Scheduler& scheduler,
                        RenderManager& renderpass_cache);
    ~BlitHelper();

    BlitHelper(const BlitHelper&) = delete;
    BlitHelper& operator=(const BlitHelper&) = delete;

    bool BlitTextures(Surface& source, Surface& dest, const VideoCore::TextureBlit& blit);
    bool BlitDisplayTransfer(Surface& source, Surface& dest, const VideoCore::TextureBlit& blit,
                             u32 scale_flags);
    bool BlitDepthStencil(Surface& source, Surface& dest, const VideoCore::TextureBlit& blit);

    bool ConvertDS24S8ToRGBA8(Surface& source, Surface& dest, const VideoCore::TextureCopy& copy);
    bool ConvertRGBA8ToD24S8(Surface& source, Surface& dest, const VideoCore::TextureCopy& copy);
    bool ReinterpretPacked16(Surface& source, Surface& dest, const VideoCore::TextureCopy& copy);

#ifdef __OBJC__
    bool DepthToBuffer(Surface& source, id<MTLBuffer> dst_buffer, u64 dst_offset,
                       const VideoCore::BufferTextureCopy& copy,
                       bool skip_stencil_materialize = false);
    bool DepthToBufferRaw(id<MTLTexture> depth_tex, id<MTLTexture> stencil_tex, u32 src_w,
                          u32 src_h, VideoCore::PixelFormat format, id<MTLBuffer> dst_buffer,
                          u64 dst_offset, const VideoCore::BufferTextureCopy& copy);
    void GenerateMipmaps(id<MTLTexture> texture);
    void BlitColorTexture(id<MTLTexture> src_tex, u32 src_level, u32 src_layer,
                          id<MTLTexture> dst_tex, u32 dst_level, u32 dst_layer,
                          const VideoCore::TextureBlit& blit, bool linear, u32 box_flags = 0);
    bool BlitDepthStencilRaw(id<MTLTexture> src_tex, id<MTLTexture> src_stencil,
                             id<MTLTexture> dst_tex, const VideoCore::TextureBlit& blit,
                             bool copy_stencil = true);
    void ClearTextureRect(id<MTLTexture> tex, const VideoCore::TextureClear& clear, bool is_color);
#endif

private:
#ifdef __OBJC__
    id<MTLRenderPipelineState> GetColorBlitPipeline(MTLPixelFormat format, bool box_filter);
    id<MTLRenderPipelineState> GetDepthBlitPipeline(MTLPixelFormat format, bool from_rgba8,
                                                    bool with_stencil);
    id<MTLRenderPipelineState> GetStencilBitPipeline(MTLPixelFormat format, bool from_rgba8);
    id<MTLRenderPipelineState> GetPacked16Pipeline(MTLPixelFormat format);
    id<MTLRenderPipelineState> GetClearColorPipeline(MTLPixelFormat format);
    id<MTLRenderPipelineState> GetClearDepthPipeline(MTLPixelFormat format, bool with_stencil);
    id<MTLRenderPipelineState> BuildRenderPSO(NSString* frag_name, MTLPixelFormat color_fmt,
                                              MTLPixelFormat depth_fmt, MTLPixelFormat stencil_fmt);
    void PruneRetiredViews();
    id<MTLComputePipelineState> MakeComputePipeline(const char* name);
    void EnsureStencilStates();
#endif

    const Instance& instance;
    Scheduler& scheduler;
    RenderManager& renderpass_cache;

#ifdef __OBJC__
    id<MTLFunction> fullscreen_vert{nil};
    id<MTLFunction> blit_color_frag{nil};
    id<MTLFunction> display_transfer_box_frag{nil};
    id<MTLFunction> blit_depth_frag{nil};
    id<MTLFunction> blit_stencil_bit_frag{nil};
    id<MTLFunction> rgba8_to_d24s8_depth_frag{nil};
    id<MTLFunction> rgba8_to_d24s8_stencil_frag{nil};
    id<MTLFunction> reinterpret_packed16_frag{nil};
    id<MTLFunction> clear_color_frag{nil};
    id<MTLFunction> clear_depth_frag{nil};

    id<MTLComputePipelineState> d24s8_to_rgba8_comp{nil};
    id<MTLComputePipelineState> depth_to_buffer_comp{nil};

    id<MTLSamplerState> nearest_sampler{nil};
    id<MTLSamplerState> linear_sampler{nil};
    id<MTLDepthStencilState> depth_write_state{nil};
    id<MTLDepthStencilState> depth_stencil_write_state{nil};
    std::array<id<MTLDepthStencilState>, 8> stencil_bit_states{};
    id<MTLTexture> dummy_uint_tex{nil};

    std::unordered_map<u64, id<MTLRenderPipelineState>> color_pipelines;
    std::unordered_map<u64, id<MTLRenderPipelineState>> depth_pipelines;
    std::unordered_map<u64, id<MTLRenderPipelineState>> stencil_pipelines;
    std::unordered_map<u64, id<MTLRenderPipelineState>> packed16_pipelines;
    std::unordered_map<u64, id<MTLRenderPipelineState>> clear_color_pipelines;
    std::unordered_map<u64, id<MTLRenderPipelineState>> clear_depth_pipelines;
    std::vector<std::pair<u64, id<MTLTexture>>> retired_views;
#endif
};

} // namespace Metal
