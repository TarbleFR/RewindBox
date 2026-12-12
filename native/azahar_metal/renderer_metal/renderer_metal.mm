// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

#include <algorithm>
#include <cmath>
#include <cstring>

#include "common/logging/log.h"
#include "common/settings.h"
#include "core/core.h"
#include "core/frontend/emu_window.h"
#include "core/perf_stats.h"
#include "video_core/gpu.h"
#include "video_core/pica/pica_core.h"
#include "video_core/renderer_metal/renderer_metal.h"
#include "video_core/texture/texture_decode.h"

namespace Metal {

namespace {

struct ScreenRectVertex {
    Common::Vec2f position;
    Common::Vec2f tex_coord;
};

constexpr std::array<f32, 16> MakeOrthographicMatrix(u32 width, u32 height) {
    const f32 w = static_cast<f32>(std::max<u32>(1u, width));
    const f32 h = static_cast<f32>(std::max<u32>(1u, height));
    return {
        2.0f / w, 0.0f,     0.0f, -1.0f,
        0.0f,     2.0f / h, 0.0f, -1.0f,
        0.0f,     0.0f,     1.0f,  0.0f,
        0.0f,     0.0f,     0.0f,  1.0f,
    };
}

CAMetalLayer* ResolveLayerFromWindow(const Frontend::EmuWindow& win) {
    void* ptr = win.GetWindowInfo().render_surface;
    if (!ptr) return nil;
    id obj = (__bridge id)ptr;
    if ([obj isKindOfClass:[CAMetalLayer class]]) {
        return (CAMetalLayer*)obj;
    }
    return nil;
}

} // namespace

RendererMetal::RendererMetal(Core::System& system_, Pica::PicaCore& pica_,
                             Frontend::EmuWindow& window, Frontend::EmuWindow* secondary_window_)
    : RendererBase{system_, window, secondary_window_}, system{system_}, memory{system_.Memory()},
      pica{pica_}, instance{window}, scheduler{instance}, renderpass_cache{instance, scheduler},
      rasterizer{memory, pica_, system_.CustomTexManager(), *this, window, instance, scheduler,
                 renderpass_cache},
      last_swap_time{std::chrono::steady_clock::now()} {
    ConfigureLayer(false);
    if (secondary_window) {
        ConfigureLayer(true);
    }
    BuildPipelines();
}

RendererMetal::~RendererMetal() {
    scheduler.Finish();
    live_debug.Close();
    @autoreleasepool {
        for (auto& info : screen_infos) {
            for (auto& t : info.texture.textures) {
                t = nil;
            }
            info.display_texture = nil;
        }
        present_pso_normal = nil;
        present_pso_bicubic = nil;
        present_pso_anaglyph = nil;
        present_pso_interlaced = nil;
        present_sampler_linear = nil;
        present_sampler_nearest = nil;
        main_layer = nil;
        secondary_layer = nil;
    }
}

void RendererMetal::ConfigureLiveDebug(const std::string& log_path, u32 scale, bool jit_active,
                                       bool fastinterp_active, bool shader_jit_active,
                                       bool is_new_3ds, bool shaders_accurate_mul) {
    live_debug.Open(log_path, scale, jit_active, fastinterp_active, shader_jit_active, is_new_3ds,
                    shaders_accurate_mul, instance.GetDeviceName(), instance.GetGPUFamilyName());
}

void RendererMetal::SetShaderCacheDirectory(const std::string& dir) {
    rasterizer.SetShaderCacheDirectory(dir);
}

void RendererMetal::SetMemorylessDepthEnabled(bool enabled) {
    rasterizer.SetMemorylessDepthEnabled(enabled);
}

void RendererMetal::SavePipelineCache() {
    rasterizer.SavePipelineCache();
}

void RendererMetal::HandleMemoryWarning() {
    rasterizer.HandleMemoryWarning();
    live_debug.LogEvent("rb-metal", "memory_warning_trim_completed");
}

void RendererMetal::ConfigureLayer(bool secondary) {
    @autoreleasepool {
        Frontend::EmuWindow* win = secondary ? secondary_window : &render_window;
        if (!win) return;
        CAMetalLayer* layer = ResolveLayerFromWindow(*win);
        if (!layer) return;

        id<MTLDevice> dev = instance.GetDevice();
        auto apply_layer_props = ^{
            if (dev && layer.device != dev) {
                layer.device = dev;
            }
            if (layer.pixelFormat != MTLPixelFormatBGRA8Unorm) {
                layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
            }
            layer.framebufferOnly = YES;
            layer.maximumDrawableCount = 3;
            layer.allowsNextDrawableTimeout = YES;
        };
        if ([NSThread isMainThread]) {
            apply_layer_props();
        } else {
            dispatch_sync(dispatch_get_main_queue(), apply_layer_props);
        }

        if (secondary) {
            secondary_layer = layer;
        } else {
            main_layer = layer;
        }
    }
}

void RendererMetal::NotifySurfaceChanged(bool second) {
    scheduler.Finish();
    ConfigureLayer(second);
}

void RendererMetal::BuildPipelines() {
    @autoreleasepool {
        id<MTLDevice> dev = instance.GetDevice();
        id<MTLLibrary> lib = instance.GetDefaultLibrary();
        if (!dev || !lib) return;

        id<MTLFunction> vert = [lib newFunctionWithName:@"metal_present_vert"];
        id<MTLFunction> frag_normal = [lib newFunctionWithName:@"metal_present_frag"];
        id<MTLFunction> frag_bicubic = [lib newFunctionWithName:@"metal_present_bicubic_frag"];
        id<MTLFunction> frag_anaglyph = [lib newFunctionWithName:@"metal_present_anaglyph_frag"];
        id<MTLFunction> frag_interlaced =
            [lib newFunctionWithName:@"metal_present_interlaced_frag"];

        MTLVertexDescriptor* vd = [MTLVertexDescriptor vertexDescriptor];
        vd.layouts[0].stride = sizeof(ScreenRectVertex);
        vd.attributes[0].format = MTLVertexFormatFloat2;
        vd.attributes[0].offset = offsetof(ScreenRectVertex, position);
        vd.attributes[0].bufferIndex = 0;
        vd.attributes[1].format = MTLVertexFormatFloat2;
        vd.attributes[1].offset = offsetof(ScreenRectVertex, tex_coord);
        vd.attributes[1].bufferIndex = 0;

        auto make_pso = [&](id<MTLFunction> frag) -> id<MTLRenderPipelineState> {
            if (!vert || !frag) return nil;
            MTLRenderPipelineDescriptor* desc = [[MTLRenderPipelineDescriptor alloc] init];
            desc.vertexFunction = vert;
            desc.fragmentFunction = frag;
            desc.vertexDescriptor = vd;
            desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            NSError* err = nil;
            return [dev newRenderPipelineStateWithDescriptor:desc error:&err];
        };

        present_pso_normal = make_pso(frag_normal);
        present_pso_bicubic = make_pso(frag_bicubic);
        present_pso_anaglyph = make_pso(frag_anaglyph);
        present_pso_interlaced = make_pso(frag_interlaced);

        MTLSamplerDescriptor* smp = [[MTLSamplerDescriptor alloc] init];
        smp.sAddressMode = MTLSamplerAddressModeClampToEdge;
        smp.tAddressMode = MTLSamplerAddressModeClampToEdge;
        smp.minFilter = MTLSamplerMinMagFilterLinear;
        smp.magFilter = MTLSamplerMinMagFilterLinear;
        present_sampler_linear = [dev newSamplerStateWithDescriptor:smp];

        smp.minFilter = MTLSamplerMinMagFilterNearest;
        smp.magFilter = MTLSamplerMinMagFilterNearest;
        present_sampler_nearest = [dev newSamplerStateWithDescriptor:smp];
    }
}

void RendererMetal::ConfigureFramebufferTexture(TextureInfo& texture,
                                                const Pica::FramebufferConfig& framebuffer) {
    @autoreleasepool {
        id<MTLDevice> dev = instance.GetDevice();
        if (!dev) return;

        const u32 w = std::max<u32>(1u, framebuffer.width.Value());
        const u32 h = std::max<u32>(1u, framebuffer.height.Value());
        MTLTextureDescriptor* desc =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                               width:w
                                                              height:h
                                                           mipmapped:NO];
        desc.storageMode = MTLStorageModeShared;
        desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        // Triple-buffer fallback CPU upload textures to match 3 frames in flight and eliminate
        // CPU replaceRegion / GPU Present read hazards!
        for (auto& slot : texture.textures) {
            slot = [dev newTextureWithDescriptor:desc];
        }
        texture.ring_index = 0;
        texture.width = w;
        texture.height = h;
        texture.format = framebuffer.color_format;
    }
}

void RendererMetal::FillScreen(Common::Vec3<u8> color, TextureInfo& texture) {
    id<MTLTexture> dst = texture.AdvanceTexture();
    if (!dst) return;
    renderpass_cache.EndRendering();
    @autoreleasepool {
        id<MTLCommandBuffer> cmd = scheduler.CommandBuffer();
        if (!cmd) return;
        MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = dst;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].clearColor =
            MTLClearColorMake(color.r() / 255.0, color.g() / 255.0, color.b() / 255.0, 1.0);
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
        enc.label = @"AzaharMetal.FillScreen";
        [enc endEncoding];
        scheduler.NoteNonPassCommand();
    }
}

void RendererMetal::LoadFBToScreenInfo(const Pica::FramebufferConfig& framebuffer,
                                       ScreenInfo& screen_info, bool right_eye) {
    if (framebuffer.address_right1 == 0 || framebuffer.address_right2 == 0) {
        right_eye = false;
    }

    const PAddr addr =
        framebuffer.active_fb == 0
            ? (right_eye ? framebuffer.address_right1 : framebuffer.address_left1)
            : (right_eye ? framebuffer.address_right2 : framebuffer.address_left2);

    const u32 bpp = Pica::BytesPerPixel(framebuffer.color_format);
    if (bpp == 0 || framebuffer.stride == 0) return;
    const u32 pixel_stride = framebuffer.stride / bpp;

    if (rasterizer.AccelerateDisplay(framebuffer, addr, pixel_stride, screen_info)) {
        return;
    }

    // Software fallback upload for uncached CPU-written framebuffers (e.g. boot logos / 2D menus).
    // Uses triple-buffered textures + reusable scratch storage to avoid per-frame heap churn and
    // GPU in-flight replaceRegion stalls.
    if (!screen_info.texture.CurrentTexture()) {
        ConfigureFramebufferTexture(screen_info.texture, framebuffer);
    }
    const u8* src_ptr = memory.GetPhysicalPointer(addr);
    id<MTLTexture> dst_tex =
        src_ptr ? screen_info.texture.AdvanceTexture() : screen_info.texture.CurrentTexture();
    if (src_ptr && dst_tex) {
        const u32 w = screen_info.texture.width;
        const u32 h = screen_info.texture.height;
        const std::size_t needed = static_cast<std::size_t>(w) * h * 4u;
        if (fb_upload_scratch.size() < needed) {
            fb_upload_scratch.resize(needed);
        }
        u8* rgba = fb_upload_scratch.data();
        const auto fmt = framebuffer.color_format.Value();
        if (fmt == Pica::PixelFormat::RGBA8) {
            for (u32 y = 0; y < h; ++y) {
                const u8* row_src = src_ptr + static_cast<std::size_t>(y) * pixel_stride * 4u;
                u8* row_dst = rgba + static_cast<std::size_t>(y) * w * 4u;
                for (u32 x = 0; x < w; ++x) {
                    row_dst[x * 4 + 0] = row_src[x * 4 + 3];
                    row_dst[x * 4 + 1] = row_src[x * 4 + 2];
                    row_dst[x * 4 + 2] = row_src[x * 4 + 1];
                    row_dst[x * 4 + 3] = 255u;
                }
            }
        } else if (fmt == Pica::PixelFormat::RGB8) {
            for (u32 y = 0; y < h; ++y) {
                const u8* row_src = src_ptr + static_cast<std::size_t>(y) * pixel_stride * 3u;
                u8* row_dst = rgba + static_cast<std::size_t>(y) * w * 4u;
                for (u32 x = 0; x < w; ++x) {
                    row_dst[x * 4 + 0] = row_src[x * 3 + 2];
                    row_dst[x * 4 + 1] = row_src[x * 3 + 1];
                    row_dst[x * 4 + 2] = row_src[x * 3 + 0];
                    row_dst[x * 4 + 3] = 255u;
                }
            }
        } else {
            for (u32 y = 0; y < h; ++y) {
                for (u32 x = 0; x < w; ++x) {
                    const u8* px =
                        src_ptr + (static_cast<std::size_t>(y) * pixel_stride + x) * bpp;
                    const auto c = Pica::Texture::LookupTexture(
                        px, 0, 0,
                        Pica::Texture::TextureInfo{
                            .physical_address = addr,
                            .width = w,
                            .height = h,
                            .stride = framebuffer.stride,
                            .format = static_cast<Pica::TexturingRegs::TextureFormat>(fmt),
                        });
                    u8* dst = rgba + (static_cast<std::size_t>(y) * w + x) * 4u;
                    dst[0] = c.r();
                    dst[1] = c.g();
                    dst[2] = c.b();
                    dst[3] = 255u;
                }
            }
        }
        [dst_tex replaceRegion:MTLRegionMake2D(0, 0, w, h)
                   mipmapLevel:0
                     withBytes:rgba
                   bytesPerRow:w * 4u];
    }
    screen_info.display_texture = dst_tex;
    screen_info.texcoords = Common::Rectangle<f32>{0.0f, 0.0f, 1.0f, 1.0f};
}

void RendererMetal::PrepareRendertarget() {
    // Parity with RewindBox Vulkan renderer: skip unused stereoscopic eye in 2D mono mode
    // so we never pay for wasted right-eye CPU uploads, surface lookups, or FillScreen passes!
    const auto stereo = Settings::values.render_3d.GetValue();
    const bool skip_right_eye =
        (stereo == Settings::StereoRenderOption::Off &&
         Settings::values.mono_render_option.GetValue() == Settings::MonoRenderOption::LeftEye);
    const bool skip_left_eye =
        (stereo == Settings::StereoRenderOption::Off &&
         Settings::values.mono_render_option.GetValue() == Settings::MonoRenderOption::RightEye);

    for (u32 i = 0; i < 3; ++i) {
        if ((i == 1 && skip_right_eye) || (i == 0 && skip_left_eye)) {
            continue;
        }
        const u32 fb_id = (i == 2) ? 1u : 0u;
        const auto& framebuffer = pica.regs.framebuffer_config[fb_id];
        const auto& color_fill =
            (fb_id == 0) ? pica.regs_lcd.color_fill_top : pica.regs_lcd.color_fill_bottom;

        if (color_fill.is_enabled != 0) {
            auto& tex = screen_infos[i].texture;
            if (!tex.CurrentTexture() || tex.width == 0 || tex.height == 0) {
                Pica::FramebufferConfig dummy = framebuffer;
                if (dummy.width.Value() == 0) dummy.width.Assign(240);
                if (dummy.height.Value() == 0) dummy.height.Assign(fb_id == 0 ? 400 : 320);
                ConfigureFramebufferTexture(tex, dummy);
            }
            FillScreen(Common::Vec3<u8>{static_cast<u8>(color_fill.color_r.Value()),
                                        static_cast<u8>(color_fill.color_g.Value()),
                                        static_cast<u8>(color_fill.color_b.Value())},
                       tex);
            screen_infos[i].display_texture = tex.CurrentTexture();
            screen_infos[i].texcoords = Common::Rectangle<f32>{0.0f, 0.0f, 1.0f, 1.0f};
            continue;
        }

        auto& tex = screen_infos[i].texture;
        if (tex.width != framebuffer.width || tex.height != framebuffer.height ||
            tex.format != framebuffer.color_format || !tex.CurrentTexture()) {
            ConfigureFramebufferTexture(tex, framebuffer);
        }

        LoadFBToScreenInfo(framebuffer, screen_infos[i], i == 1);
    }
}

void RendererMetal::DrawSingleScreen(id<MTLRenderCommandEncoder> enc, u32 screen_id, float x,
                                     float y, float w, float h,
                                     Layout::DisplayOrientation orientation) {
    const auto& info = screen_infos[screen_id];
    const auto& tc = info.texcoords;
    // Matches Azahar RendererVulkan::DrawSingleScreen exact UV orientation.
    std::array<ScreenRectVertex, 4> verts = {{
        {{x, y}, {tc.bottom, tc.left}},
        {{x + w, y}, {tc.bottom, tc.right}},
        {{x, y + h}, {tc.top, tc.left}},
        {{x + w, y + h}, {tc.top, tc.right}},
    }};

    if (orientation == Layout::DisplayOrientation::Portrait) {
        verts = {{
            {{x, y}, {tc.bottom, tc.right}},
            {{x + w, y}, {tc.top, tc.right}},
            {{x, y + h}, {tc.bottom, tc.left}},
            {{x + w, y + h}, {tc.top, tc.left}},
        }};
    } else if (orientation == Layout::DisplayOrientation::LandscapeFlipped) {
        verts = {{
            {{x, y}, {tc.top, tc.right}},
            {{x + w, y}, {tc.top, tc.left}},
            {{x, y + h}, {tc.bottom, tc.right}},
            {{x + w, y + h}, {tc.bottom, tc.left}},
        }};
    }

    draw_info.screen_id_l = static_cast<s32>(screen_id);
    draw_info.screen_id_r = static_cast<s32>(screen_id);
    draw_info.i_resolution = Common::Vec4f{static_cast<f32>(info.texture.width),
                                           static_cast<f32>(info.texture.height), 0.0f, 0.0f};

    // Use setVertexBytes (64 bytes inline) instead of mapping a ring buffer inside an open
    // present render encoder — avoids mid-encoder scheduler.Flush() crash on ring wrap-around!
    [enc setVertexBytes:verts.data() length:sizeof(verts) atIndex:0];
    [enc setVertexBytes:&draw_info length:sizeof(draw_info) atIndex:1];
    [enc setFragmentBytes:&draw_info length:sizeof(draw_info) atIndex:1];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
}

void RendererMetal::DrawSingleScreenStereo(id<MTLRenderCommandEncoder> enc, u32 screen_id_l,
                                           u32 screen_id_r, float x, float y, float w, float h,
                                           Layout::DisplayOrientation orientation) {
    draw_info.screen_id_l = static_cast<s32>(screen_id_l);
    draw_info.screen_id_r = static_cast<s32>(screen_id_r);
    DrawSingleScreen(enc, screen_id_l, x, y, w, h, orientation);
}

void RendererMetal::DrawTopScreen(id<MTLRenderCommandEncoder> enc,
                                  const Layout::FramebufferLayout& layout,
                                  const Common::Rectangle<u32>& top) {
    if (!layout.top_screen_enabled || top.GetWidth() == 0 || top.GetHeight() == 0) {
        return;
    }
    const auto orient = layout.is_rotated ? Layout::DisplayOrientation::Landscape
                                          : Layout::DisplayOrientation::Portrait;
    const auto stereo = Settings::values.render_3d.GetValue();
    if (stereo == Settings::StereoRenderOption::Anaglyph ||
        stereo == Settings::StereoRenderOption::Interlaced ||
        stereo == Settings::StereoRenderOption::ReverseInterlaced) {
        draw_info.reverse_interlaced =
            (stereo == Settings::StereoRenderOption::ReverseInterlaced) ? 1 : 0;
        DrawSingleScreenStereo(enc, 0, 1, static_cast<f32>(top.left), static_cast<f32>(top.top),
                               static_cast<f32>(top.GetWidth()), static_cast<f32>(top.GetHeight()),
                               orient);
    } else {
        const u32 eye =
            (stereo == Settings::StereoRenderOption::Off &&
             Settings::values.mono_render_option.GetValue() == Settings::MonoRenderOption::RightEye)
                ? 1u
                : 0u;
        DrawSingleScreen(enc, eye, static_cast<f32>(top.left), static_cast<f32>(top.top),
                         static_cast<f32>(top.GetWidth()), static_cast<f32>(top.GetHeight()),
                         orient);
    }
}

void RendererMetal::DrawBottomScreen(id<MTLRenderCommandEncoder> enc,
                                     const Layout::FramebufferLayout& layout,
                                     const Common::Rectangle<u32>& bottom) {
    if (!layout.bottom_screen_enabled || bottom.GetWidth() == 0 || bottom.GetHeight() == 0) {
        return;
    }
    const auto orient = layout.is_rotated ? Layout::DisplayOrientation::Landscape
                                          : Layout::DisplayOrientation::Portrait;
    DrawSingleScreen(enc, 2, static_cast<f32>(bottom.left), static_cast<f32>(bottom.top),
                     static_cast<f32>(bottom.GetWidth()), static_cast<f32>(bottom.GetHeight()),
                     orient);
}

void RendererMetal::RenderToLayer(void* layer_ptr, const Layout::FramebufferLayout& layout) {
    CAMetalLayer* layer = (__bridge CAMetalLayer*)layer_ptr;
    if (!layer || layout.width == 0 || layout.height == 0) {
        scheduler.Flush();
        return;
    }

    @autoreleasepool {
        // Never mutate CAMetalLayer.drawableSize from the emulation thread — layoutSubviews owns
        // drawableSize on the main thread. Always size viewport & scissor to the acquired drawable.
        id<CAMetalDrawable> drawable = [layer nextDrawable];
        if (!drawable || !drawable.texture) {
            scheduler.Flush();
            return;
        }
        const u32 dw = static_cast<u32>(drawable.texture.width);
        const u32 dh = static_cast<u32>(drawable.texture.height);
        if (dw == 0 || dh == 0) {
            scheduler.Flush();
            return;
        }

        id<MTLTexture> fallback = screen_infos[0].display_texture
                                      ? screen_infos[0].display_texture
                                      : screen_infos[0].texture.CurrentTexture();
        std::array<id<MTLTexture>, 3> present_tex{};
        for (u32 i = 0; i < 3; ++i) {
            id<MTLTexture> cur = screen_infos[i].texture.CurrentTexture();
            present_tex[i] = screen_infos[i].display_texture
                                 ? screen_infos[i].display_texture
                                 : (cur ? cur : fallback);
        }

        auto encode_present = [&](id<MTLCommandBuffer> cmd) {
            if (!cmd) return;
            MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = drawable.texture;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].clearColor = MTLClearColorMake(
                Settings::values.bg_red.GetValue(), Settings::values.bg_green.GetValue(),
                Settings::values.bg_blue.GetValue(), 1.0);
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;

            id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
            if (!enc) {
                return;
            }
            enc.label = @"AzaharMetal.Present";

            const auto stereo = Settings::values.render_3d.GetValue();
            id<MTLRenderPipelineState> pso =
                use_bicubic_present ? present_pso_bicubic : present_pso_normal;
            if (stereo == Settings::StereoRenderOption::Anaglyph && present_pso_anaglyph) {
                pso = present_pso_anaglyph;
            } else if ((stereo == Settings::StereoRenderOption::Interlaced ||
                        stereo == Settings::StereoRenderOption::ReverseInterlaced) &&
                       present_pso_interlaced) {
                pso = present_pso_interlaced;
            }

            if (pso) {
                [enc setRenderPipelineState:pso];
                [enc setViewport:MTLViewport{0.0, 0.0, static_cast<double>(dw),
                                             static_cast<double>(dh), 0.0, 1.0}];
                [enc setScissorRect:MTLScissorRect{0, 0, dw, dh}];

                for (u32 i = 0; i < 3; ++i) {
                    if (present_tex[i]) {
                        [enc setFragmentTexture:present_tex[i] atIndex:i];
                    }
                }
                id<MTLSamplerState> smp = Settings::values.filter_mode.GetValue()
                                              ? present_sampler_linear
                                              : present_sampler_nearest;
                [enc setFragmentSamplerState:smp atIndex:0];

                draw_info.modelview = MakeOrthographicMatrix(layout.width, layout.height);
                draw_info.o_resolution = Common::Vec4f{static_cast<f32>(dw),
                                                       static_cast<f32>(dh), 0.0f, 0.0f};
                DrawTopScreen(enc, layout, layout.top_screen);
                DrawBottomScreen(enc, layout, layout.bottom_screen);
            }
            [enc endEncoding];
        };

        // Series 16 Metal native equivalent: keep an active render pass open across Present
        // (up to 1 frame boundary) whenever the uncommitted command buffer contains no prior
        // transfers and none of the presented textures are attached to the open pass.
        const bool can_keep_pass_open =
            renderpass_cache.IsRendering() && renderpass_cache.KeptOpenFrames() < 1 &&
            !scheduler.HasPrePassCommands() &&
            !renderpass_cache.UsesTexture(present_tex[0]) &&
            !renderpass_cache.UsesTexture(present_tex[1]) &&
            !renderpass_cache.UsesTexture(present_tex[2]);

        if (can_keep_pass_open) {
            scheduler.PresentWithoutEndingPass(drawable, encode_present);
            renderpass_cache.NoteKeptOpenFrame();
        } else {
            renderpass_cache.EndRendering();
            id<MTLCommandBuffer> cmd = scheduler.CommandBuffer();
            if (!cmd) return;
            encode_present(cmd);
            scheduler.FlushAndPresent(drawable);
        }
        instance.Metrics().presented_frames.fetch_add(1, std::memory_order_relaxed);
    }
}

void RendererMetal::LimitFramesAheadOfGpu() {
    // Allow up to 3 command buffers in flight so mid-frame major-pass flushes
    // (Pass 1 + Pass 2/Present) keep ~1.5-2 frames overlapped without stalling mid-frame.
    scheduler.LimitFramesInFlight(3);
}

void RendererMetal::SwapBuffers() {
    const auto swap_start = std::chrono::steady_clock::now();
    const double frame_ms =
        std::chrono::duration<double, std::milli>(swap_start - last_swap_time).count();
    last_swap_time = swap_start;

    PrepareRendertarget();

    const bool updated = Core::PerfStats::game_frames_updated;
    if (!Settings::values.use_skip_duplicate_frames.GetValue() || updated) {
        RenderToLayer((__bridge void*)main_layer, render_window.GetFramebufferLayout());
        if (secondary_window && secondary_layer) {
            RenderToLayer((__bridge void*)secondary_layer,
                          secondary_window->GetFramebufferLayout());
        }
        Core::PerfStats::game_frames_updated = false;
    } else {
        instance.Metrics().duplicate_frames.fetch_add(1, std::memory_order_relaxed);
        if (renderpass_cache.IsRendering() && renderpass_cache.KeptOpenFrames() < 1 &&
            !scheduler.HasPrePassCommands()) {
            renderpass_cache.NoteKeptOpenFrame();
        } else {
            scheduler.Flush();
        }
    }

    rasterizer.TickFrame();

    // Measure actual CPU render/present submission work BEFORE EndFrame() sleeps inside
    // frame_limiter.DoFrameLimiting(), while preserving wall-clock frame_ms for p50/p95/p99.
    const auto swap_work_end = std::chrono::steady_clock::now();
    const double cpu_ms =
        std::chrono::duration<double, std::milli>(swap_work_end - swap_start).count();

    EndFrame();

    instance.Metrics().guest_frames.fetch_add(1, std::memory_order_relaxed);
    live_debug.RecordGuestFrame(frame_ms, cpu_ms, instance.Metrics(), system);
}

static_assert(sizeof(RendererMetal) < 65536, "Metal::RendererMetal size unexpectedly large");

std::unique_ptr<VideoCore::RendererBase> CreateRendererMetal(
    Core::System& system, Pica::PicaCore& pica, Frontend::EmuWindow& window,
    Frontend::EmuWindow* secondary_window) {
    return std::make_unique<RendererMetal>(system, pica, window, secondary_window);
}

} // namespace Metal
