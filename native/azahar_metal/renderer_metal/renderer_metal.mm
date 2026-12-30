// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <mach/mach.h>

#include "common/logging/log.h"
#include "common/settings.h"
#include "core/core.h"
#include "core/core_timing.h"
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

constexpr std::array<f32, 16> MakeOrthographicSubRectMatrix(u32 origin_x, u32 origin_y, u32 width,
                                                            u32 height) {
    const f32 ox = static_cast<f32>(origin_x);
    const f32 oy = static_cast<f32>(origin_y);
    const f32 w = static_cast<f32>(std::max<u32>(1u, width));
    const f32 h = static_cast<f32>(std::max<u32>(1u, height));
    return {
        2.0f / w, 0.0f,     0.0f, -1.0f - (2.0f * ox / w),
        0.0f,     2.0f / h, 0.0f, -1.0f - (2.0f * oy / h),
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
      live_debug{},
      present_enhancer{std::make_unique<PresentEnhancer>(instance)},
      last_swap_time{std::chrono::steady_clock::now()} {
    ConfigureLayer(false);
    if (secondary_window) {
        ConfigureLayer(true);
    }
    BuildPipelines();
}

RendererMetal::~RendererMetal() {
    if (present_enhancer) {
        present_enhancer->Shutdown(scheduler);
        present_enhancer.reset();
    }
    scheduler.Finish();
    instance.SetDiagnosticCallback({});
    live_debug.Close();
    @autoreleasepool {
        for (auto& info : screen_infos) {
            info.active_pin.reset();
            for (auto& t : info.texture.textures) {
                if (t) {
                    instance.UnregisterAllocation(t);
                    t = nil;
                }
            }
            for (auto& st : info.solid_textures) {
                if (st) {
                    instance.UnregisterAllocation(st);
                    st = nil;
                }
            }
            info.display_texture = nil;
        }
        if (blank_screen_texture) {
            instance.UnregisterAllocation(blank_screen_texture);
            blank_screen_texture = nil;
        }
        present_pso_normal = nil;
        present_pso_bicubic = nil;
        present_pso_anaglyph = nil;
        present_pso_interlaced = nil;
        present_sampler_linear = nil;
        present_sampler_nearest = nil;
        main_layer = nil;
        secondary_layer = nil;
        instance.CommitResidencyIfNeeded();
    }
}

void RendererMetal::ConfigureLiveDebug(const std::string& log_path, u32 scale, bool jit_active,
                                       bool fastinterp_active, bool shader_jit_active,
                                       bool is_new_3ds, bool shaders_accurate_mul) {
    last_swap_time = std::chrono::steady_clock::now();
    if (system.perf_stats) {
        (void)system.perf_stats->GetAndResetStats(system.CoreTiming().GetGlobalTimeUs(), false);
    }
    live_debug.Open(log_path, scale, jit_active, fastinterp_active, shader_jit_active, is_new_3ds,
                    shaders_accurate_mul, instance.IsMetal4Active(), instance.GetDeviceName(),
                    instance.GetGPUFamilyName());
    instance.SetDiagnosticCallback([this](const char* tag, const std::string& message) {
        live_debug.LogEvent(tag, message);
    });
}

void RendererMetal::SetShaderCacheDirectory(const std::string& dir) {
    rasterizer.SetShaderCacheDirectory(dir);
}

void RendererMetal::SetMemorylessDepthEnabled(bool enabled) {
    rasterizer.SetMemorylessDepthEnabled(enabled);
}

void RendererMetal::SetMetalFXSpatialEnabled(bool enabled) noexcept {
    if (present_enhancer) {
        present_enhancer->SetMetalFXSpatialEnabled(enabled);
    }
}

void RendererMetal::SetFrameInterpolation(u32 mode, u32 target_hz, u32 max_display_hz) noexcept {
    if (present_enhancer) {
        present_enhancer->SetFrameInterpolation(mode, target_hz, max_display_hz);
    }
}

void RendererMetal::SavePipelineCache() {
    rasterizer.SavePipelineCache();
}

void RendererMetal::OnEnterPause() {
    // Drain the decoupled Metal 4 presentation pacer FIRST (while q4 can still finish
    // signaling fi_ready_event), then drain q4 and block further GPU commits before iOS
    // background suspension so Metal never trips BackgroundExecutionNotPermitted.
    if (present_enhancer) {
        present_enhancer->OnPause();
    }
    scheduler.Finish();
    scheduler.SetBackgrounded(true);
    rasterizer.SavePipelineCache();
}

void RendererMetal::OnLeavePause() {
    scheduler.SetBackgrounded(false);
    if (present_enhancer) {
        present_enhancer->OnResume();
    }
    last_swap_time = std::chrono::steady_clock::now();
    live_debug.ResetWindow(instance.Metrics(), system);
}

void RendererMetal::ClearDisplayPins() {
    for (auto& info : screen_infos) {
        info.active_pin.reset();
        info.display_texture = nil;
    }
}

void RendererMetal::HandleMemoryWarning() {
    if (present_enhancer) {
        present_enhancer->HandleMemoryWarning(scheduler);
    }
    scheduler.Finish();
    ClearDisplayPins();
    rasterizer.HandleMemoryWarning();
    double ram_mb = 0.0;
    task_vm_info_data_t vm_info{};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, reinterpret_cast<task_info_t>(&vm_info),
                  &count) == KERN_SUCCESS) {
        ram_mb = static_cast<double>(vm_info.phys_footprint) / (1024.0 * 1024.0);
    }
    char buf[96] = {0};
    std::snprintf(buf, sizeof(buf), "memory_warning_trim_completed ram=%.1fMB", ram_mb);
    live_debug.LogEvent("rb-metal", buf);
}

void RendererMetal::LogLifecycleEvent(const char* tag, const std::string& message) {
    live_debug.LogEvent(tag, message);
}

void RendererMetal::ConfigureLayer(bool secondary) {
    @autoreleasepool {
        Frontend::EmuWindow* win = secondary ? secondary_window : &render_window;
        if (!win) return;
        CAMetalLayer* layer = ResolveLayerFromWindow(*win);
        if (!layer) {
            if (secondary) {
                instance.AttachLayerResidencySet(nil, true);
                secondary_layer = nil;
            }
            return;
        }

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
        const bool already_configured =
            (!dev || layer.device == dev) &&
            layer.pixelFormat == MTLPixelFormatBGRA8Unorm &&
            layer.framebufferOnly &&
            layer.maximumDrawableCount == 3 &&
            layer.allowsNextDrawableTimeout;
        if (!already_configured) {
            if ([NSThread isMainThread]) {
                apply_layer_props();
            } else {
                dispatch_sync(dispatch_get_main_queue(), apply_layer_props);
            }
        }
        instance.AttachLayerResidencySet(layer, secondary);

        if (secondary) {
            secondary_layer = layer;
        } else {
            main_layer = layer;
        }
    }
}

void RendererMetal::NotifySurfaceChanged(bool second) {
    if (!second && present_enhancer) {
        present_enhancer->OnSurfaceChanged();
    }
    scheduler.Finish();
    ConfigureLayer(second);
}

void RendererMetal::BuildPipelines() {
    @autoreleasepool {
        id<MTLDevice> dev = instance.GetDevice();
        id<MTLLibrary> lib = instance.GetDefaultLibrary();
        if (!dev || !lib) return;

        MTLVertexDescriptor* vd = [MTLVertexDescriptor vertexDescriptor];
        vd.layouts[0].stride = sizeof(ScreenRectVertex);
        vd.attributes[0].format = MTLVertexFormatFloat2;
        vd.attributes[0].offset = offsetof(ScreenRectVertex, position);
        vd.attributes[0].bufferIndex = 0;
        vd.attributes[1].format = MTLVertexFormatFloat2;
        vd.attributes[1].offset = offsetof(ScreenRectVertex, tex_coord);
        vd.attributes[1].bufferIndex = 0;

        if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
            if (@available(iOS 26.0, *)) {
                id<MTL4Compiler> comp4 = (id<MTL4Compiler>)instance.GetCompiler4();
                auto make_pso4 = [&](NSString* frag_name) -> id<MTLRenderPipelineState> {
                    if (!comp4 || !frag_name) return nil;
                    MTL4LibraryFunctionDescriptor* vfd =
                        [[MTL4LibraryFunctionDescriptor alloc] init];
                    vfd.library = lib;
                    vfd.name = @"metal_present_vert";
                    MTL4LibraryFunctionDescriptor* ffd =
                        [[MTL4LibraryFunctionDescriptor alloc] init];
                    ffd.library = lib;
                    ffd.name = frag_name;
                    MTL4RenderPipelineDescriptor* desc4 =
                        [[MTL4RenderPipelineDescriptor alloc] init];
                    desc4.vertexFunctionDescriptor = vfd;
                    desc4.fragmentFunctionDescriptor = ffd;
                    desc4.vertexDescriptor = vd;
                    desc4.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
                    NSError* err = nil;
                    return [comp4 newRenderPipelineStateWithDescriptor:desc4
                                                   compilerTaskOptions:nil
                                                                 error:&err];
                };
                present_pso_normal = make_pso4(@"metal_present_frag");
                present_pso_bicubic = make_pso4(@"metal_present_bicubic_frag");
                present_pso_anaglyph = make_pso4(@"metal_present_anaglyph_frag");
                present_pso_interlaced = make_pso4(@"metal_present_interlaced_frag");
            }
#endif
        } else {
            id<MTLFunction> vert = [lib newFunctionWithName:@"metal_present_vert"];
            id<MTLFunction> frag_normal = [lib newFunctionWithName:@"metal_present_frag"];
            id<MTLFunction> frag_bicubic = [lib newFunctionWithName:@"metal_present_bicubic_frag"];
            id<MTLFunction> frag_anaglyph =
                [lib newFunctionWithName:@"metal_present_anaglyph_frag"];
            id<MTLFunction> frag_interlaced =
                [lib newFunctionWithName:@"metal_present_interlaced_frag"];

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
        }

        MTLSamplerDescriptor* smp = [[MTLSamplerDescriptor alloc] init];
        smp.sAddressMode = MTLSamplerAddressModeClampToEdge;
        smp.tAddressMode = MTLSamplerAddressModeClampToEdge;
        smp.minFilter = MTLSamplerMinMagFilterLinear;
        smp.magFilter = MTLSamplerMinMagFilterLinear;
        smp.supportArgumentBuffers = YES;
        present_sampler_linear = [dev newSamplerStateWithDescriptor:smp];

        smp.minFilter = MTLSamplerMinMagFilterNearest;
        smp.magFilter = MTLSamplerMinMagFilterNearest;
        present_sampler_nearest = [dev newSamplerStateWithDescriptor:smp];

        // Dedicated 1x1 black fallback texture so an uninitialized/empty screen slot
        // (e.g. bottom screen before first framebuffer setup) never mirrors the top screen!
        MTLTextureDescriptor* blank_desc =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                               width:1
                                                              height:1
                                                           mipmapped:NO];
        blank_desc.storageMode = MTLStorageModeShared;
        blank_desc.usage = MTLTextureUsageShaderRead;
        blank_screen_texture = [dev newTextureWithDescriptor:blank_desc];
        if (blank_screen_texture) {
            const u32 black_px = 0xFF000000u;
            [blank_screen_texture replaceRegion:MTLRegionMake2D(0, 0, 1, 1)
                                    mipmapLevel:0
                                      withBytes:&black_px
                                    bytesPerRow:4u];
            instance.RegisterAllocation(blank_screen_texture);
        }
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
        desc.usage = MTLTextureUsageShaderRead;
        desc.allowGPUOptimizedContents = NO;
        // Quad-buffer fallback CPU upload textures to match kPresentSlotCount4 = 4 and eliminate
        // CPU replaceRegion / GPU Present read hazards!
        for (auto& slot : texture.textures) {
            if (slot) {
                rasterizer.Runtime().RetireTexture(slot);
                instance.UnregisterAllocation(slot);
            }
            slot = [dev newTextureWithDescriptor:desc];
            instance.RegisterAllocation(slot);
        }
        texture.slot_gpu_ticks.fill(0);
        texture.slot_present_ticks.fill(0);
        texture.ring_index = 0;
        texture.width = w;
        texture.height = h;
        texture.format = framebuffer.color_format;
    }
}

void RendererMetal::FillScreen(Common::Vec3<u8> color, ScreenInfo& screen_info) {
    @autoreleasepool {
        const u32 idx = screen_info.solid_ring_index % TextureInfo::RING_SIZE;
        screen_info.solid_ring_index = (screen_info.solid_ring_index + 1u) % TextureInfo::RING_SIZE;
        id<MTLTexture> solid = screen_info.solid_textures[idx];
        if (!solid) {
            id<MTLDevice> dev = instance.GetDevice();
            if (!dev) return;
            MTLTextureDescriptor* desc =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                   width:1
                                                                  height:1
                                                               mipmapped:NO];
            desc.storageMode = MTLStorageModeShared;
            desc.usage = MTLTextureUsageShaderRead;
            desc.allowGPUOptimizedContents = NO;
            solid = [dev newTextureWithDescriptor:desc];
            screen_info.solid_textures[idx] = solid;
            screen_info.solid_gpu_ticks[idx] = 0;
            screen_info.solid_present_ticks[idx] = 0;
            instance.RegisterAllocation(solid);
        }
        if (!solid) return;
        const u64 prev_gpu_tick = screen_info.solid_gpu_ticks[idx];
        if (prev_gpu_tick != 0 && !scheduler.IsFree(prev_gpu_tick)) {
            scheduler.Wait(prev_gpu_tick, WaitReason::PresentRing);
        }
        const u64 prev_present_tick = screen_info.solid_present_ticks[idx];
        if (prev_present_tick != 0 && !scheduler.IsPresentFree(prev_present_tick)) {
            scheduler.WaitPresent4(prev_present_tick, WaitReason::PresentRing);
        }
        const std::array<u8, 4> px{color.r(), color.g(), color.b(), 255u};
        [solid replaceRegion:MTLRegionMake2D(0, 0, 1, 1)
                 mipmapLevel:0
                   withBytes:px.data()
                 bytesPerRow:4u];
        screen_info.display_texture = solid;
        screen_info.texcoords = Common::Rectangle<f32>{0.0f, 0.0f, 1.0f, 1.0f};
        screen_info.active_pin.reset();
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
    if (bpp == 0 || framebuffer.stride == 0) {
        screen_info.display_texture = nil;
        return;
    }
    const u32 pixel_stride = framebuffer.stride / bpp;

    if (rasterizer.AccelerateDisplay(framebuffer, addr, pixel_stride, screen_info)) {
        screen_info.texture.width = std::max<u32>(1u, framebuffer.width.Value());
        screen_info.texture.height = std::max<u32>(1u, framebuffer.height.Value());
        screen_info.texture.format = framebuffer.color_format;
        return;
    }

    // Software fallback upload for uncached CPU-written framebuffers (e.g. boot logos / 2D menus).
    // Allocated lazily on fallback only (zero wasted shared textures on normal 3D PICA frames),
    // with triple-buffered textures + reusable scratch storage to eliminate CPU/GPU hazards.
    auto& tex = screen_info.texture;
    if (!tex.CurrentTexture() || tex.width != framebuffer.width ||
        tex.height != framebuffer.height || tex.format != framebuffer.color_format) {
        ConfigureFramebufferTexture(tex, framebuffer);
    }
    const auto src_span = memory.GetPhysicalSpan(addr);
    const u8* src_ptr = src_span.data();
    const std::size_t src_avail = src_span.size();
    id<MTLTexture> dst_tex = (src_ptr && src_avail > 0) ? screen_info.texture.AdvanceTexture()
                                                        : screen_info.texture.CurrentTexture();
    if (src_ptr && src_avail > 0 && dst_tex) {
        const u32 w = screen_info.texture.width;
        const u32 h = screen_info.texture.height;
        const std::size_t needed = static_cast<std::size_t>(w) * h * 4u;
        if (fb_upload_scratch.size() < needed) {
            fb_upload_scratch.resize(needed);
        }
        u8* rgba = fb_upload_scratch.data();
        const auto fmt = framebuffer.color_format.Value();
        const std::size_t row_bytes = static_cast<std::size_t>(w) * bpp;
        if (fmt == Pica::PixelFormat::RGBA8) {
            for (u32 y = 0; y < h; ++y) {
                const std::size_t row_off = static_cast<std::size_t>(y) * pixel_stride * 4u;
                u8* row_dst = rgba + static_cast<std::size_t>(y) * w * 4u;
                if (row_off + row_bytes > src_avail) {
                    std::memset(row_dst, 0, static_cast<std::size_t>(w) * 4u);
                    continue;
                }
                const u8* row_src = src_ptr + row_off;
                for (u32 x = 0; x < w; ++x) {
                    row_dst[x * 4 + 0] = row_src[x * 4 + 3];
                    row_dst[x * 4 + 1] = row_src[x * 4 + 2];
                    row_dst[x * 4 + 2] = row_src[x * 4 + 1];
                    row_dst[x * 4 + 3] = 255u;
                }
            }
        } else if (fmt == Pica::PixelFormat::RGB8) {
            for (u32 y = 0; y < h; ++y) {
                const std::size_t row_off = static_cast<std::size_t>(y) * pixel_stride * 3u;
                u8* row_dst = rgba + static_cast<std::size_t>(y) * w * 4u;
                if (row_off + row_bytes > src_avail) {
                    std::memset(row_dst, 0, static_cast<std::size_t>(w) * 4u);
                    continue;
                }
                const u8* row_src = src_ptr + row_off;
                for (u32 x = 0; x < w; ++x) {
                    row_dst[x * 4 + 0] = row_src[x * 3 + 2];
                    row_dst[x * 4 + 1] = row_src[x * 3 + 1];
                    row_dst[x * 4 + 2] = row_src[x * 3 + 0];
                    row_dst[x * 4 + 3] = 255u;
                }
            }
        } else if (fmt == Pica::PixelFormat::RGB565 || fmt == Pica::PixelFormat::RGB5A1 ||
                   fmt == Pica::PixelFormat::RGBA4) {
            const auto unpack_16bpp = [&](auto decode_px) {
                for (u32 y = 0; y < h; ++y) {
                    const std::size_t row_off = static_cast<std::size_t>(y) * pixel_stride * 2u;
                    u8* row_dst = rgba + static_cast<std::size_t>(y) * w * 4u;
                    if (row_off + row_bytes > src_avail) {
                        std::memset(row_dst, 0, static_cast<std::size_t>(w) * 4u);
                        continue;
                    }
                    const u8* row_src = src_ptr + row_off;
                    for (u32 x = 0; x < w; ++x) {
                        u16 px = 0;
                        std::memcpy(&px, row_src + static_cast<std::size_t>(x) * 2u, sizeof(px));
                        decode_px(px, row_dst + static_cast<std::size_t>(x) * 4u);
                    }
                }
            };
            if (fmt == Pica::PixelFormat::RGB565) {
                unpack_16bpp([](u16 px, u8* dst) {
                    const u32 r5 = (px >> 11) & 0x1Fu;
                    const u32 g6 = (px >> 5) & 0x3Fu;
                    const u32 b5 = px & 0x1Fu;
                    dst[0] = static_cast<u8>((r5 << 3) | (r5 >> 2));
                    dst[1] = static_cast<u8>((g6 << 2) | (g6 >> 4));
                    dst[2] = static_cast<u8>((b5 << 3) | (b5 >> 2));
                    dst[3] = 255u;
                });
            } else if (fmt == Pica::PixelFormat::RGB5A1) {
                unpack_16bpp([](u16 px, u8* dst) {
                    const u32 r5 = (px >> 11) & 0x1Fu;
                    const u32 g5 = (px >> 6) & 0x1Fu;
                    const u32 b5 = (px >> 1) & 0x1Fu;
                    dst[0] = static_cast<u8>((r5 << 3) | (r5 >> 2));
                    dst[1] = static_cast<u8>((g5 << 3) | (g5 >> 2));
                    dst[2] = static_cast<u8>((b5 << 3) | (b5 >> 2));
                    dst[3] = 255u;
                });
            } else {
                unpack_16bpp([](u16 px, u8* dst) {
                    const u32 r4 = (px >> 12) & 0xFu;
                    const u32 g4 = (px >> 8) & 0xFu;
                    const u32 b4 = (px >> 4) & 0xFu;
                    dst[0] = static_cast<u8>((r4 << 4) | r4);
                    dst[1] = static_cast<u8>((g4 << 4) | g4);
                    dst[2] = static_cast<u8>((b4 << 4) | b4);
                    dst[3] = 255u;
                });
            }
        } else {
            for (u32 y = 0; y < h; ++y) {
                const std::size_t row_off = static_cast<std::size_t>(y) * pixel_stride * bpp;
                u8* row_dst = rgba + static_cast<std::size_t>(y) * w * 4u;
                if (row_off + row_bytes > src_avail) {
                    std::memset(row_dst, 0, static_cast<std::size_t>(w) * 4u);
                    continue;
                }
                for (u32 x = 0; x < w; ++x) {
                    const u8* px = src_ptr + row_off + static_cast<std::size_t>(x) * bpp;
                    const auto c = Pica::Texture::LookupTexture(
                        px, 0, 0,
                        Pica::Texture::TextureInfo{
                            .physical_address = addr,
                            .width = w,
                            .height = h,
                            .stride = framebuffer.stride,
                            .format = static_cast<Pica::TexturingRegs::TextureFormat>(fmt),
                        });
                    u8* dst = row_dst + static_cast<std::size_t>(x) * 4u;
                    dst[0] = c.r();
                    dst[1] = c.g();
                    dst[2] = c.b();
                    dst[3] = 255u;
                }
            }
        }
        const u32 slot_idx = screen_info.texture.ring_index;
        const u64 prev_gpu_tick = screen_info.texture.slot_gpu_ticks[slot_idx];
        if (prev_gpu_tick != 0 && !scheduler.IsFree(prev_gpu_tick)) {
            scheduler.Wait(prev_gpu_tick, WaitReason::PresentRing);
        }
        const u64 prev_present_tick = screen_info.texture.slot_present_ticks[slot_idx];
        if (prev_present_tick != 0 && !scheduler.IsPresentFree(prev_present_tick)) {
            scheduler.WaitPresent4(prev_present_tick, WaitReason::PresentRing);
        }
        [dst_tex replaceRegion:MTLRegionMake2D(0, 0, w, h)
                   mipmapLevel:0
                     withBytes:rgba
                   bytesPerRow:w * 4u];
        ++fb_cpu_uploads_frame;
    }
    screen_info.display_texture = dst_tex;
    screen_info.texcoords = Common::Rectangle<f32>{0.0f, 0.0f, 1.0f, 1.0f};
}

void RendererMetal::PrepareRendertarget() {
    // Parity with RewindBox Vulkan renderer: skip unused stereoscopic eye in 2D mono mode
    // only when both global and layout stereo modes are Off and no secondary window requires it.
    const auto global_stereo = Settings::values.render_3d.GetValue();
    const auto layout_stereo = render_window.GetFramebufferLayout().render_3d_mode;
    const bool mono_only = !secondary_window &&
                           global_stereo == Settings::StereoRenderOption::Off &&
                           layout_stereo == Settings::StereoRenderOption::Off;
    const bool skip_right_eye =
        mono_only &&
        Settings::values.mono_render_option.GetValue() == Settings::MonoRenderOption::LeftEye;
    const bool skip_left_eye =
        mono_only &&
        Settings::values.mono_render_option.GetValue() == Settings::MonoRenderOption::RightEye;

    for (u32 i = 0; i < 3; ++i) {
        if ((i == 1 && skip_right_eye) || (i == 0 && skip_left_eye)) {
            continue;
        }
        screen_infos[i].active_pin.reset();
        const u32 fb_id = (i == 2) ? 1u : 0u;
        const auto& framebuffer = pica.regs.framebuffer_config[fb_id];
        const auto& color_fill =
            (fb_id == 0) ? pica.regs_lcd.color_fill_top : pica.regs_lcd.color_fill_bottom;

        if (color_fill.is_enabled != 0) {
            FillScreen(Common::Vec3<u8>{static_cast<u8>(color_fill.color_r.Value()),
                                        static_cast<u8>(color_fill.color_g.Value()),
                                        static_cast<u8>(color_fill.color_b.Value())},
                       screen_infos[i]);
            continue;
        }

        LoadFBToScreenInfo(framebuffer, screen_infos[i], i == 1);
    }

    // Alias the skipped eye slot to the active eye so both eye descriptors always reference a
    // valid texture and texcoords if stereo or eye-selection toggles mid-session.
    if (skip_right_eye) {
        screen_infos[1].display_texture = screen_infos[0].display_texture;
        screen_infos[1].active_pin = screen_infos[0].active_pin;
        screen_infos[1].texcoords = screen_infos[0].texcoords;
        screen_infos[1].texture.width = screen_infos[0].texture.width;
        screen_infos[1].texture.height = screen_infos[0].texture.height;
    } else if (skip_left_eye) {
        screen_infos[0].display_texture = screen_infos[1].display_texture;
        screen_infos[0].active_pin = screen_infos[1].active_pin;
        screen_infos[0].texcoords = screen_infos[1].texcoords;
        screen_infos[0].texture.width = screen_infos[1].texture.width;
        screen_infos[0].texture.height = screen_infos[1].texture.height;
    }
}

void RendererMetal::DrawSingleScreen(id enc, u32 screen_id, float x, float y, float w, float h,
                                     Layout::DisplayOrientation orientation) {
    DrawSingleScreenStereo(enc, screen_id, screen_id, x, y, w, h, orientation);
}

void RendererMetal::DrawSingleScreenStereo(id enc, u32 screen_id_l, u32 screen_id_r, float x,
                                           float y, float w, float h,
                                           Layout::DisplayOrientation orientation) {
    const auto& info = screen_infos[screen_id_l];
    const auto& tc = info.texcoords;
    // Matches Azahar RendererVulkan::DrawSingleScreen / DrawSingleScreenStereo exact UV layout.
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
        std::swap(h, w);
    } else if (orientation == Layout::DisplayOrientation::LandscapeFlipped) {
        verts = {{
            {{x, y}, {tc.top, tc.right}},
            {{x + w, y}, {tc.top, tc.left}},
            {{x, y + h}, {tc.bottom, tc.right}},
            {{x + w, y + h}, {tc.bottom, tc.left}},
        }};
    } else if (orientation == Layout::DisplayOrientation::PortraitFlipped) {
        verts = {{
            {{x, y}, {tc.top, tc.left}},
            {{x + w, y}, {tc.bottom, tc.left}},
            {{x, y + h}, {tc.top, tc.right}},
            {{x + w, y + h}, {tc.bottom, tc.right}},
        }};
        std::swap(h, w);
    }

    draw_info.screen_id_l = static_cast<s32>(screen_id_l);
    draw_info.screen_id_r = static_cast<s32>(screen_id_r);
    const f32 iw = info.display_texture ? static_cast<f32>(info.display_texture.width)
                                        : static_cast<f32>(std::max<u32>(1u, info.texture.width));
    const f32 ih = info.display_texture ? static_cast<f32>(info.display_texture.height)
                                        : static_cast<f32>(std::max<u32>(1u, info.texture.height));
    draw_info.i_resolution = Common::Vec4f{iw, ih, 1.0f / std::max(1.0f, iw),
                                           1.0f / std::max(1.0f, ih)};
    // Match RendererVulkan o_resolution = {h, w, 1/h, 1/w} for the drawn screen rect.
    draw_info.o_resolution = Common::Vec4f{h, w, 1.0f / std::max(1.0f, h),
                                           1.0f / std::max(1.0f, w)};
    // Clamp fragment sampling inside the exact source sub-rect (inset by 0.5 texels) so
    // linear/bicubic filtering on zero-copy deferred blits never bleeds outside sub-rects.
    const f32 u_min = std::min(tc.top, tc.bottom);
    const f32 u_max = std::max(tc.top, tc.bottom);
    const f32 v_min = std::min(tc.left, tc.right);
    const f32 v_max = std::max(tc.left, tc.right);
    const f32 hu = 0.5f / std::max(1.0f, iw);
    const f32 hv = 0.5f / std::max(1.0f, ih);
    const f32 u_lo = (u_min + hu <= u_max - hu) ? (u_min + hu) : (u_min + u_max) * 0.5f;
    const f32 u_hi = (u_min + hu <= u_max - hu) ? (u_max - hu) : (u_min + u_max) * 0.5f;
    const f32 v_lo = (v_min + hv <= v_max - hv) ? (v_min + hv) : (v_min + v_max) * 0.5f;
    const f32 v_hi = (v_min + hv <= v_max - hv) ? (v_max - hv) : (v_min + v_max) * 0.5f;
    draw_info.uv_bounds = Common::Vec4f{u_lo, v_lo, u_hi, v_hi};

    if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            auto [v_addr, v_ptr] = scheduler.AllocateInline4(sizeof(verts));
            auto [u_addr, u_ptr] = scheduler.AllocateInline4(sizeof(draw_info));
            if (v_ptr && u_ptr) {
                std::memcpy(v_ptr, verts.data(), sizeof(verts));
                std::memcpy(u_ptr, &draw_info, sizeof(draw_info));
                id<MTL4ArgumentTable> vs_tbl =
                    (id<MTL4ArgumentTable>)scheduler.PresentVsArgTable();
                id<MTL4ArgumentTable> fs_tbl =
                    (id<MTL4ArgumentTable>)scheduler.PresentFsArgTable();
                [vs_tbl setAddress:v_addr atIndex:0];
                [vs_tbl setAddress:u_addr atIndex:1];
                [fs_tbl setAddress:u_addr atIndex:1];
                [(id<MTL4RenderCommandEncoder>)enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
                                                      vertexStart:0
                                                      vertexCount:4
                                                    instanceCount:1];
            }
        }
#endif
        return;
    }

    // Use setVertexBytes (64 bytes inline) instead of mapping a ring buffer inside an open
    // present render encoder — avoids mid-encoder scheduler.Flush() crash on ring wrap-around!
    id<MTLRenderCommandEncoder> enc3 = (id<MTLRenderCommandEncoder>)enc;
    [enc3 setVertexBytes:verts.data() length:sizeof(verts) atIndex:0];
    [enc3 setVertexBytes:&draw_info length:sizeof(draw_info) atIndex:1];
    [enc3 setFragmentBytes:&draw_info length:sizeof(draw_info) atIndex:1];
    [enc3 drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
}

void RendererMetal::DrawTopScreen(id enc, const Layout::FramebufferLayout& layout,
                                  const Common::Rectangle<u32>& top) {
    if (!layout.top_screen_enabled || top.GetWidth() == 0 || top.GetHeight() == 0) {
        return;
    }
    const u32 leftside = Settings::values.swap_eyes_3d.GetValue() ? 1u : 0u;
    const u32 rightside = Settings::values.swap_eyes_3d.GetValue() ? 0u : 1u;
    const f32 left = static_cast<f32>(top.left);
    const f32 top_y = static_cast<f32>(top.top);
    const f32 width = static_cast<f32>(top.GetWidth());
    const f32 height = static_cast<f32>(top.GetHeight());
    const auto orient = layout.is_rotated ? Layout::DisplayOrientation::Landscape
                                          : Layout::DisplayOrientation::Portrait;

    draw_info.layer = 0;
    switch (layout.render_3d_mode) {
    case Settings::StereoRenderOption::Off: {
        const u32 eye =
            (Settings::values.mono_render_option.GetValue() == Settings::MonoRenderOption::RightEye)
                ? 1u
                : 0u;
        DrawSingleScreen(enc, eye, left, top_y, width, height, orient);
        break;
    }
    case Settings::StereoRenderOption::SideBySide: {
        DrawSingleScreen(enc, leftside, left * 0.5f, top_y, width * 0.5f, height, orient);
        draw_info.layer = 1;
        DrawSingleScreen(enc, rightside, left * 0.5f + static_cast<f32>(layout.width / 2), top_y,
                         width * 0.5f, height, orient);
        break;
    }
    case Settings::StereoRenderOption::SideBySideFull: {
        DrawSingleScreen(enc, leftside, left, top_y, width, height, orient);
        draw_info.layer = 1;
        DrawSingleScreen(enc, rightside, left + static_cast<f32>(layout.width / 2), top_y, width,
                         height, orient);
        break;
    }
    case Settings::StereoRenderOption::CardboardVR: {
        DrawSingleScreen(enc, leftside, left, top_y, width, height, orient);
        draw_info.layer = 1;
        DrawSingleScreen(
            enc, rightside,
            static_cast<f32>(layout.cardboard.top_screen_right_eye + (layout.width / 2)), top_y,
            width, height, orient);
        break;
    }
    case Settings::StereoRenderOption::Anaglyph:
    case Settings::StereoRenderOption::Interlaced:
    case Settings::StereoRenderOption::ReverseInterlaced: {
        draw_info.reverse_interlaced =
            (layout.render_3d_mode == Settings::StereoRenderOption::ReverseInterlaced) ? 1 : 0;
        DrawSingleScreenStereo(enc, leftside, rightside, left, top_y, width, height, orient);
        break;
    }
    }
}

void RendererMetal::DrawBottomScreen(id enc, const Layout::FramebufferLayout& layout,
                                     const Common::Rectangle<u32>& bottom) {
    if (!layout.bottom_screen_enabled || bottom.GetWidth() == 0 || bottom.GetHeight() == 0) {
        return;
    }
    const f32 left = static_cast<f32>(bottom.left);
    const f32 top_y = static_cast<f32>(bottom.top);
    const f32 width = static_cast<f32>(bottom.GetWidth());
    const f32 height = static_cast<f32>(bottom.GetHeight());
    const auto orient = layout.is_rotated ? Layout::DisplayOrientation::Landscape
                                          : Layout::DisplayOrientation::Portrait;

    draw_info.layer = 0;
    switch (layout.render_3d_mode) {
    case Settings::StereoRenderOption::Off: {
        DrawSingleScreen(enc, 2, left, top_y, width, height, orient);
        break;
    }
    case Settings::StereoRenderOption::SideBySide: {
        DrawSingleScreen(enc, 2, left * 0.5f, top_y, width * 0.5f, height, orient);
        draw_info.layer = 1;
        DrawSingleScreen(enc, 2, left * 0.5f + static_cast<f32>(layout.width / 2), top_y,
                         width * 0.5f, height, orient);
        break;
    }
    case Settings::StereoRenderOption::SideBySideFull: {
        DrawSingleScreen(enc, 2, left, top_y, width, height, orient);
        draw_info.layer = 1;
        DrawSingleScreen(enc, 2, left + static_cast<f32>(layout.width / 2), top_y, width, height,
                         orient);
        break;
    }
    case Settings::StereoRenderOption::CardboardVR: {
        DrawSingleScreen(enc, 2, left, top_y, width, height, orient);
        draw_info.layer = 1;
        DrawSingleScreen(
            enc, 2,
            static_cast<f32>(layout.cardboard.bottom_screen_right_eye + (layout.width / 2)), top_y,
            width, height, orient);
        break;
    }
    case Settings::StereoRenderOption::Anaglyph:
    case Settings::StereoRenderOption::Interlaced:
    case Settings::StereoRenderOption::ReverseInterlaced: {
        DrawSingleScreenStereo(enc, 2, 2, left, top_y, width, height, orient);
        break;
    }
    }
}

void RendererMetal::RenderToLayer(void* layer_ptr, const Layout::FramebufferLayout& layout,
                                  bool is_secondary, u32 dups_before_unique) {
    CAMetalLayer* layer = (__bridge CAMetalLayer*)layer_ptr;
    if (!layer || layout.width == 0 || layout.height == 0) {
        scheduler.Flush();
        return;
    }

    @autoreleasepool {
        // Resolve presented textures & kept-open-pass eligibility BEFORE acquiring nextDrawable
        // so the CAMetalDrawable is held for the shortest possible duration (Apple Metal guideline).
        // Never fall back to another screen's live texture (which would mirror top onto bottom).
        std::array<id<MTLTexture>, 3> present_tex{};
        for (u32 i = 0; i < 3; ++i) {
            id<MTLTexture> cur = screen_infos[i].texture.CurrentTexture();
            present_tex[i] = screen_infos[i].display_texture
                                 ? screen_infos[i].display_texture
                                 : (cur ? cur : blank_screen_texture);
        }

        // On Metal 4, close and submit the offscreen 3DS command buffer BEFORE acquiring the
        // CAMetalDrawable so waitForDrawable never delays offscreen GPU work or MasterSemaphore
        // signaling; Present runs in its own dedicated present_slots4 command buffer.
        const bool is_m4 = instance.IsMetal4Active();
        const auto flush_start = std::chrono::steady_clock::now();
        renderpass_cache.EndRendering();
        if (is_m4) {
            scheduler.Flush();
        }
        render_flush_ms += std::chrono::duration<double, std::milli>(
                               std::chrono::steady_clock::now() - flush_start)
                               .count();

        const u64 read_tick = is_m4 ? scheduler.LastSubmittedTick() : scheduler.CurrentTick();
        for (u32 i = 0; i < 3; ++i) {
            if (screen_infos[i].active_pin) {
                screen_infos[i].active_pin->last_read_tick = read_tick;
                screen_infos[i].active_pin->last_present_tick = 0u;
            }
        }

        // Optional MetalFX Spatial Upscaling (default-on, active only when upscaling e.g. 1x-4x;
        // zero allocations and zero overhead at 10x where internal target already exceeds screen).
        std::array<bool, 3> spatial_active_slots{false, false, false};
        bool any_spatial_active = false;
        if (!is_secondary && present_enhancer) {
            auto screen_dst_size = [&](const Common::Rectangle<u32>& rect) -> std::pair<u32, u32> {
                u32 w = rect.GetWidth();
                u32 h = rect.GetHeight();
                if (layout.is_rotated) {
                    std::swap(w, h);
                }
                return {w, h};
            };
            const auto [top_dw, top_dh] = screen_dst_size(layout.top_screen);
            const auto [bot_dw, bot_dh] = screen_dst_size(layout.bottom_screen);
            if (layout.top_screen_enabled && top_dw > 0u && top_dh > 0u) {
                present_tex[0] = present_enhancer->PrepareSpatialSlot(
                    scheduler, 0, present_tex[0], top_dw, top_dh, spatial_active_slots[0]);
                if (layout.render_3d_mode != Settings::StereoRenderOption::Off) {
                    present_tex[1] = present_enhancer->PrepareSpatialSlot(
                        scheduler, 1, present_tex[1], top_dw, top_dh, spatial_active_slots[1]);
                } else {
                    present_enhancer->ReleaseSpatialSlot(scheduler, 1);
                }
            } else {
                present_enhancer->ReleaseSpatialSlot(scheduler, 0);
                present_enhancer->ReleaseSpatialSlot(scheduler, 1);
            }
            if (layout.bottom_screen_enabled && bot_dw > 0u && bot_dh > 0u) {
                present_tex[2] = present_enhancer->PrepareSpatialSlot(
                    scheduler, 2, present_tex[2], bot_dw, bot_dh, spatial_active_slots[2]);
            } else {
                present_enhancer->ReleaseSpatialSlot(scheduler, 2);
            }
            any_spatial_active =
                spatial_active_slots[0] || spatial_active_slots[1] || spatial_active_slots[2];
            instance.Metrics().metalfx_spatial_active.store(
                any_spatial_active, std::memory_order_relaxed);
        }

        auto encode_compose_to = [&](id cmd_obj, id<MTLTexture> target_tex, u32 dw, u32 dh,
                                     u32 origin_x, u32 origin_y, u32 view_w, u32 view_h) {
            if (!cmd_obj || !target_tex || dw == 0u || dh == 0u) return;

            const auto stereo = layout.render_3d_mode;
            id<MTLRenderPipelineState> pso =
                use_bicubic_present ? present_pso_bicubic : present_pso_normal;
            if (stereo == Settings::StereoRenderOption::Anaglyph && present_pso_anaglyph) {
                pso = present_pso_anaglyph;
            } else if ((stereo == Settings::StereoRenderOption::Interlaced ||
                        stereo == Settings::StereoRenderOption::ReverseInterlaced) &&
                       present_pso_interlaced) {
                pso = present_pso_interlaced;
            }

            id<MTLSamplerState> smp = Settings::values.filter_mode.GetValue()
                                          ? present_sampler_linear
                                          : present_sampler_nearest;

            if (instance.IsMetal4Active()) {
#if RB_HAS_METAL4_SDK
                if (@available(iOS 26.0, *)) {
                    id<MTL4CommandBuffer> cb4 = (id<MTL4CommandBuffer>)cmd_obj;
                    MTL4RenderPassDescriptor* rp = [[MTL4RenderPassDescriptor alloc] init];
                    rp.colorAttachments[0].texture = target_tex;
                    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rp.colorAttachments[0].clearColor = MTLClearColorMake(
                        Settings::values.bg_red.GetValue(), Settings::values.bg_green.GetValue(),
                        Settings::values.bg_blue.GetValue(), 1.0);
                    rp.colorAttachments[0].storeAction = MTLStoreActionStore;

                    id<MTL4RenderCommandEncoder> enc4 =
                        [cb4 renderCommandEncoderWithDescriptor:rp];
                    if (!enc4) {
                        return;
                    }
                    enc4.label = @"AzaharMetal.Present4";
                    // Granular barrier in Metal 4: wait for Fragment/Blit/Dispatch writes on
                    // `present_tex[0..2]` (including optional MetalFX Spatial output) before sampling.
                    // Vertex shader only reads CPU-written inline_ring_buf4.
                    [enc4 barrierAfterQueueStages:(MTLStageFragment | MTLStageDispatch |
                                                   MTLStageBlit)
                                     beforeStages:MTLStageFragment
                                visibilityOptions:MTL4VisibilityOptionDevice];

                    if (pso) {
                        id<MTL4ArgumentTable> vs_tbl =
                            (id<MTL4ArgumentTable>)scheduler.PresentVsArgTable();
                        id<MTL4ArgumentTable> fs_tbl =
                            (id<MTL4ArgumentTable>)scheduler.PresentFsArgTable();
                        [enc4 setRenderPipelineState:pso];
                        [enc4 setViewport:MTLViewport{0.0, 0.0, static_cast<double>(dw),
                                                      static_cast<double>(dh), 0.0, 1.0}];
                        [enc4 setScissorRect:MTLScissorRect{0, 0, dw, dh}];
                        [enc4 setArgumentTable:vs_tbl atStages:MTLRenderStageVertex];
                        [enc4 setArgumentTable:fs_tbl atStages:MTLRenderStageFragment];

                        for (u32 i = 0; i < 3; ++i) {
                            if (present_tex[i]) {
                                [fs_tbl setTexture:present_tex[i].gpuResourceID atIndex:i];
                            }
                        }
                        if (smp) {
                            [fs_tbl setSamplerState:smp.gpuResourceID atIndex:0];
                        }

                        draw_info.modelview =
                            MakeOrthographicSubRectMatrix(origin_x, origin_y, view_w, view_h);
                        DrawTopScreen(enc4, layout, layout.top_screen);
                        DrawBottomScreen(enc4, layout, layout.bottom_screen);
                    }
                    [enc4 endEncoding];
                }
#endif
                return;
            }

            id<MTLCommandBuffer> cmd = (id<MTLCommandBuffer>)cmd_obj;
            MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = target_tex;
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
                [enc setFragmentSamplerState:smp atIndex:0];

                draw_info.modelview =
                    MakeOrthographicSubRectMatrix(origin_x, origin_y, view_w, view_h);
                DrawTopScreen(enc, layout, layout.top_screen);
                DrawBottomScreen(enc, layout, layout.bottom_screen);
            }
            [enc endEncoding];
        };

        const double fl = Settings::values.frame_limit.GetValue();
        const u64 prev_ptick = is_m4 ? scheduler.LastPresentTick4() : 0u;
        auto mark_present_ticks = [&](u64 override_ptick = 0u) {
            if (is_m4) {
                // Mark presented/spatial/FI source textures as read by both Fragment (Present4
                // compose) and Compute/Dispatch (MetalFX Spatial / async FI offscreen) so any
                // subsequent overwrite orders strictly after Present (and emits a Device barrier
                // on compute/blit overwrites).
                std::array<id<MTLTexture>, 9> present_reads{};
                u32 present_read_count = 0;
                for (u32 i = 0; i < 3; ++i) {
                    if (screen_infos[i].display_texture) {
                        present_reads[present_read_count++] = screen_infos[i].display_texture;
                    }
                    if (id<MTLTexture> cur = screen_infos[i].texture.CurrentTexture()) {
                        present_reads[present_read_count++] = cur;
                    }
                    if (present_tex[i]) {
                        present_reads[present_read_count++] = present_tex[i];
                    }
                }
                scheduler.MarkPresentReads4(present_reads.data(), present_read_count,
                                            any_spatial_active);
                const u64 committed_ptick =
                    (override_ptick > prev_ptick) ? override_ptick : scheduler.LastPresentTick4();
                if (committed_ptick > prev_ptick) {
                    for (u32 i = 0; i < 3; ++i) {
                        if (screen_infos[i].active_pin) {
                            screen_infos[i].active_pin->last_present_tick = committed_ptick;
                        }
                        id<MTLTexture> ptex = screen_infos[i].display_texture
                                                  ? screen_infos[i].display_texture
                                                  : screen_infos[i].texture.CurrentTexture();
                        if (!ptex) continue;
                        if (ptex == screen_infos[i].texture.CurrentTexture()) {
                            screen_infos[i].texture
                                .slot_present_ticks[screen_infos[i].texture.ring_index] =
                                committed_ptick;
                        } else {
                            for (u32 s = 0; s < TextureInfo::RING_SIZE; ++s) {
                                if (ptex == screen_infos[i].solid_textures[s]) {
                                    screen_infos[i].solid_present_ticks[s] = committed_ptick;
                                    break;
                                }
                            }
                        }
                    }
                }
            } else {
                const u64 submitted_tick = scheduler.LastSubmittedTick();
                if (submitted_tick > 0) {
                    for (u32 i = 0; i < 3; ++i) {
                        id<MTLTexture> ptex = screen_infos[i].display_texture
                                                  ? screen_infos[i].display_texture
                                                  : screen_infos[i].texture.CurrentTexture();
                        if (!ptex) continue;
                        if (ptex == screen_infos[i].texture.CurrentTexture()) {
                            screen_infos[i].texture
                                .slot_gpu_ticks[screen_infos[i].texture.ring_index] =
                                submitted_tick;
                        } else {
                            for (u32 s = 0; s < TextureInfo::RING_SIZE; ++s) {
                                if (ptex == screen_infos[i].solid_textures[s]) {
                                    screen_infos[i].solid_gpu_ticks[s] = submitted_tick;
                                    break;
                                }
                            }
                        }
                    }
                }
            }
        };

        // Path A: Opt-in MetalFX Frame Interpolation (3-CB split, primary display only).
        if (!is_secondary && present_enhancer) {
            // Compute tight 16-px aligned active bounding box enclosing all visible 3DS screens
            // (for mono / overlay-stereo modes) so MetalFX FI never wastes GPU/VRAM on black
            // letterbox / Dynamic Island margins while keeping native screens 1:1 Retina sharp.
            u32 fi_box_x = 0u;
            u32 fi_box_y = 0u;
            u32 fi_box_w = layout.width;
            u32 fi_box_h = layout.height;
            const bool can_tighten_box =
                (layout.render_3d_mode == Settings::StereoRenderOption::Off ||
                 layout.render_3d_mode == Settings::StereoRenderOption::Anaglyph ||
                 layout.render_3d_mode == Settings::StereoRenderOption::Interlaced ||
                 layout.render_3d_mode == Settings::StereoRenderOption::ReverseInterlaced);
            if (can_tighten_box) {
                u32 min_x = layout.width;
                u32 min_y = layout.height;
                u32 max_x = 0u;
                u32 max_y = 0u;
                auto include_rect = [&](const Common::Rectangle<u32>& r) {
                    const u32 rw = r.GetWidth();
                    const u32 rh = r.GetHeight();
                    if (rw == 0u || rh == 0u) return;
                    const u32 rx0 = std::min(r.left, layout.width);
                    const u32 ry0 = std::min(r.top, layout.height);
                    const u32 rx1 = std::min(r.left + rw, layout.width);
                    const u32 ry1 = std::min(r.top + rh, layout.height);
                    if (rx1 > rx0 && ry1 > ry0) {
                        min_x = std::min(min_x, rx0);
                        min_y = std::min(min_y, ry0);
                        max_x = std::max(max_x, rx1);
                        max_y = std::max(max_y, ry1);
                    }
                };
                if (layout.top_screen_enabled) {
                    include_rect(layout.top_screen);
                }
                if (layout.bottom_screen_enabled) {
                    include_rect(layout.bottom_screen);
                }
                if (max_x > min_x && max_y > min_y) {
                    const u32 x0 = min_x & ~15u;
                    const u32 y0 = min_y & ~15u;
                    const u32 x1 = std::min(layout.width, (max_x + 15u) & ~15u);
                    const u32 y1 = std::min(layout.height, (max_y + 15u) & ~15u);
                    if (x1 >= x0 + 128u && y1 >= y0 + 128u) {
                        fi_box_x = x0;
                        fi_box_y = y0;
                        fi_box_w = x1 - x0;
                        fi_box_h = y1 - y0;
                    }
                }
            }
            const FiFramePlan fi_plan = present_enhancer->EvaluateFiFrame(
                scheduler, fi_box_x, fi_box_y, fi_box_w, fi_box_h, secondary_layer != nil, fl,
                dups_before_unique, live_debug);
            if (fi_plan.run_fi) {
                const float wf = static_cast<float>(std::max<u32>(1u, layout.width));
                const float hf = static_cast<float>(std::max<u32>(1u, layout.height));
                const std::array<float, 4> fi_rect_ndc = {
                    (static_cast<float>(fi_box_x) / wf) * 2.0f - 1.0f,
                    1.0f - (static_cast<float>(fi_box_y + fi_box_h) / hf) * 2.0f,
                    (static_cast<float>(fi_box_w) / wf) * 2.0f,
                    (static_cast<float>(fi_box_h) / hf) * 2.0f,
                };
                const std::array<float, 4> bg_color = {
                    Settings::values.bg_red.GetValue(),
                    Settings::values.bg_green.GetValue(),
                    Settings::values.bg_blue.GetValue(),
                    1.0f,
                };
                auto encode_fi_compose = [&](id cmd_obj, id<MTLTexture> target_tex, u32 dw, u32 dh) {
                    encode_compose_to(cmd_obj, target_tex, dw, dh, fi_box_x, fi_box_y, fi_box_w,
                                      fi_box_h);
                };
                u64 fi_source_ptick = 0u;
                const bool handled = present_enhancer->ExecuteSplitFiPresent(
                    scheduler, layer, fi_plan, any_spatial_active, spatial_active_slots,
                    encode_fi_compose, layout.width, layout.height, fi_box_w, fi_box_h,
                    fi_rect_ndc, bg_color, live_debug, fi_source_ptick, drawable_wait_ms);
                if (handled) {
                    mark_present_ticks(fi_source_ptick);
                    return;
                }
            }
        }

        // Path B: Direct rc51 presentation (zero FI overhead).
        // Never mutate CAMetalLayer.drawableSize from the emulation thread — layoutSubviews owns
        // drawableSize on the main thread. Always size viewport & scissor to the acquired drawable.
        const auto drawable_wait_start = std::chrono::steady_clock::now();
        id<CAMetalDrawable> drawable = [layer nextDrawable];
        drawable_wait_ms += std::chrono::duration<double, std::milli>(
                                std::chrono::steady_clock::now() - drawable_wait_start)
                                .count();
        if (!drawable || !drawable.texture) {
            if (!is_m4) {
                scheduler.Flush();
            }
            return;
        }
        const u32 dw = static_cast<u32>(drawable.texture.width);
        const u32 dh = static_cast<u32>(drawable.texture.height);
        if (dw == 0 || dh == 0) {
            if (!is_m4) {
                scheduler.Flush();
            }
            return;
        }

        auto encode_present = [&](id cmd_obj) {
            if (any_spatial_active && present_enhancer) {
                present_enhancer->EncodeSpatial(cmd_obj, is_m4, spatial_active_slots);
            }
            encode_compose_to(cmd_obj, drawable.texture, dw, dh, 0u, 0u, layout.width,
                              layout.height);
        };

        const double pace_period_s =
            (fl >= 50.0 && fl <= 105.0) ? ((1.0 / 59.831223) * (100.0 / fl)) : 0.0;
        if (is_m4) {
            scheduler.PresentWithoutEndingPass(drawable, encode_present, pace_period_s);
        } else {
            id cmd = static_cast<id>(scheduler.CommandBuffer());
            if (!cmd) return;
            encode_present(cmd);
            scheduler.FlushAndPresent(drawable, pace_period_s);
        }
        mark_present_ticks();
        instance.Metrics().presented_frames.fetch_add(1, std::memory_order_relaxed);
    }
}

void RendererMetal::LimitFramesAheadOfGpu() {
    // On 30 FPS games with MetalFX FI active, skipped duplicate VBlanks do not produce a new
    // presented frame; counting them in LimitFramesInFlight(2) collapses effective GPU queue
    // depth from 2 game frames to 1 and triggers sawtooth LimitInFlight stalls.
    if (last_swap_was_skipped_dup) {
        return;
    }
    // Keep 2 in-flight frames aligned with Surface::MaxRingSlots = 2: cuts 1 frame of GPU
    // queue depth ahead of D24S8 readbacks and prevents +300..500 MiB RAM / ring-slot exhaustion.
    scheduler.LimitFramesInFlight(2);
}

void RendererMetal::SwapBuffers() {
    const auto swap_start = std::chrono::steady_clock::now();
    const double frame_ms =
        std::chrono::duration<double, std::milli>(swap_start - last_swap_time).count();
    last_swap_time = swap_start;
    drawable_wait_ms = 0.0;
    render_flush_ms = 0.0;
    fb_cpu_uploads_frame = 0;
    (void)scheduler.ConsumePresentSlotWaitMs();

    PrepareRendertarget();
    const auto after_prep = std::chrono::steady_clock::now();
    const double prep_ms = std::chrono::duration<double, std::milli>(after_prep - swap_start).count();

    const bool updated = Core::PerfStats::game_frames_updated;
    const bool fi_requested =
        present_enhancer && present_enhancer->GetFrameInterpMode() != 0u;
    const bool skip_dup_for_fi = fi_requested && !updated && dups_since_unique < 10u;
    if ((!Settings::values.use_skip_duplicate_frames.GetValue() && !skip_dup_for_fi) || updated) {
        last_swap_was_skipped_dup = false;
        const u32 dups_before = dups_since_unique;
        dups_since_unique = 0u;
        RenderToLayer((__bridge void*)main_layer, render_window.GetFramebufferLayout(),
                      false, dups_before);
        if (secondary_window && secondary_layer) {
            RenderToLayer((__bridge void*)secondary_layer,
                          secondary_window->GetFramebufferLayout(), true, dups_before);
        }
        Core::PerfStats::game_frames_updated = false;
    } else {
        last_swap_was_skipped_dup = true;
        ++dups_since_unique;
        if (present_enhancer) {
            present_enhancer->NoteSkippedDuplicate(dups_since_unique);
        }
        instance.Metrics().duplicate_frames.fetch_add(1, std::memory_order_relaxed);
        const auto flush_start = std::chrono::steady_clock::now();
        scheduler.Flush();
        render_flush_ms += std::chrono::duration<double, std::milli>(
                               std::chrono::steady_clock::now() - flush_start)
                               .count();
    }
    // Release display-side pin refs immediately once RenderToLayer() has tagged
    // last_read_tick/last_present_tick so Surface::RotateSlot() never sees stale
    // active_pin refcounts across the entire next frame.
    ClearDisplayPins();
    if (Mk7DiagCapture* cap = scheduler.ActiveMk7Diag()) {
        const bool want_msl = (cap->bucket == "SLOW_2P_MID" || cap->bucket == "SLOW_2P_HI" ||
                               cap->bucket == "SLOW_ANY" || cap->bucket == "MULTI_PASS");
        if (want_msl) {
            for (const auto& op : cap->ops) {
                if (op.kind != Mk7DiagOp::Kind::Pass || op.shaders.empty()) {
                    continue;
                }
                std::vector<std::size_t> order(op.shaders.size());
                for (std::size_t k = 0; k < order.size(); ++k) {
                    order[k] = k;
                }
                std::sort(order.begin(), order.end(), [&](std::size_t a, std::size_t b) {
                    const auto& sa = op.shaders[a];
                    const auto& sb = op.shaders[b];
                    if (sa.vtx_mpx != sb.vtx_mpx) return sa.vtx_mpx > sb.vtx_mpx;
                    if (sa.sc_mpx != sb.sc_mpx) return sa.sc_mpx > sb.sc_mpx;
                    return sa.draws > sb.draws;
                });
                u32 dumped_this_pass = 0u;
                for (std::size_t idx : order) {
                    if (dumped_this_pass >= 2u) break;
                    const u64 sh = op.shaders[idx].fs_hash;
                    if (sh == 0u || !diag_dumped_msl_hashes.insert(sh).second) {
                        continue;
                    }
                    std::string src = rasterizer.Pipelines().GetFragmentSourceForDiag(sh);
                    if (src.empty()) continue;
                    const std::size_t frag_pos = src.find("fragment ");
                    if (frag_pos != std::string::npos) {
                        src.erase(0, frag_pos);
                    }
                    std::string compact;
                    compact.reserve(src.size());
                    bool prev_ws = false;
                    for (char ch : src) {
                        const bool is_ws = (ch == '\r' || ch == '\n' || ch == '\t' || ch == ' ');
                        if (is_ws) {
                            if (!prev_ws) {
                                compact.push_back(' ');
                                prev_ws = true;
                            }
                        } else {
                            compact.push_back(ch);
                            prev_ws = false;
                        }
                    }
                    constexpr std::size_t kChunkLen = 450u;
                    const std::size_t max_chunks = 3u;
                    for (std::size_t c = 0; c < max_chunks && c * kChunkLen < compact.size(); ++c) {
                        char hdr[48];
                        std::snprintf(hdr, sizeof(hdr), "sh=%016llx[%zu] ",
                                      static_cast<unsigned long long>(sh), c);
                        cap->msl_lines.push_back(
                            std::string(hdr) + compact.substr(c * kChunkLen, kChunkLen));
                    }
                    ++dumped_this_pass;
                }
            }
        }
        scheduler.FinishMk7DiagFrame4();
    }
    const auto after_pres = std::chrono::steady_clock::now();
    const double present_slot_wait_ms = scheduler.ConsumePresentSlotWaitMs();
    const double raw_pres_ms =
        std::chrono::duration<double, std::milli>(after_pres - after_prep).count();
    const double pres_ms =
        std::max(0.0, raw_pres_ms - render_flush_ms - drawable_wait_ms - present_slot_wait_ms);

    if (rasterizer.TickFrame()) {
        rasterizer.Runtime().ReleaseRetired();
        instance.CommitResidencyIfNeeded();
    }
    const auto swap_work_end = std::chrono::steady_clock::now();
    const double tick_ms =
        std::chrono::duration<double, std::milli>(swap_work_end - after_pres).count();

    // Measure actual CPU render/present submission work BEFORE EndFrame() sleeps inside
    // frame_limiter.DoFrameLimiting(), excluding CAMetalLayer nextDrawable VSync pacing wait
    // and AcquirePresentSlot4 GPU event waits, while preserving wall-clock frame_ms for p50/p95/p99.
    const double raw_swap_ms =
        std::chrono::duration<double, std::milli>(swap_work_end - swap_start).count();
    const double cpu_ms =
        std::max(0.0, raw_swap_ms - drawable_wait_ms - present_slot_wait_ms);

    EndFrame();

    const SwapStageSample swap_sample{
        .prep_ms = prep_ms,
        .flush_ms = render_flush_ms,
        .pres_ms = pres_ms,
        .tick_ms = tick_ms,
        .drawable_wait_ms = drawable_wait_ms,
        .fb_cpu_uploads = fb_cpu_uploads_frame,
    };
    instance.Metrics().guest_frames.fetch_add(1, std::memory_order_relaxed);
    live_debug.RecordGuestFrame(frame_ms, cpu_ms, instance.Metrics(), system, &swap_sample);

    if (instance.IsMetal4Active()) {
        auto& m = instance.Metrics();
        const u64 cur_passes = m.render_passes.load(std::memory_order_relaxed);
        const u64 cur_draws = m.draw_calls.load(std::memory_order_relaxed);
        const u64 cur_g3_ns = m.gpu_3ds_time_ns.load(std::memory_order_relaxed);
        const u64 cur_gall_ns = m.gpu_time_ns.load(std::memory_order_relaxed);
        const u64 cur_gfi_ns = (cur_gall_ns >= cur_g3_ns) ? (cur_gall_ns - cur_g3_ns) : 0ULL;
        const u64 d_passes = (cur_passes >= diag_prev_passes) ? (cur_passes - diag_prev_passes) : 0ULL;
        const u64 d_draws = (cur_draws >= diag_prev_draws) ? (cur_draws - diag_prev_draws) : 0ULL;
        const u64 d_g3_ns = (cur_g3_ns >= diag_prev_g3_ns) ? (cur_g3_ns - diag_prev_g3_ns) : 0ULL;
        const u64 d_gfi_ns = (cur_gfi_ns >= diag_prev_gfi_ns) ? (cur_gfi_ns - diag_prev_gfi_ns) : 0ULL;
        diag_prev_passes = cur_passes;
        diag_prev_draws = cur_draws;
        diag_prev_g3_ns = cur_g3_ns;
        diag_prev_gfi_ns = cur_gfi_ns;
        ++diag_frame_seq;

        if (!last_swap_was_skipped_dup && d_draws > 0u) {
            const double cur_g3_ms = static_cast<double>(d_g3_ns) / 1.0e6;
            const double cur_gfi_ms = static_cast<double>(d_gfi_ns) / 1.0e6;
            if (cur_g3_ms > 0.05 && cur_g3_ms < 200.0) {
                diag_ema_g3_ms =
                    (diag_ema_g3_ms <= 0.0) ? cur_g3_ms : (diag_ema_g3_ms * 0.75 + cur_g3_ms * 0.25);
            }
            if (cur_gfi_ms > 0.05 && cur_gfi_ms < 200.0) {
                diag_ema_gfi_ms = (diag_ema_gfi_ms <= 0.0)
                                      ? cur_gfi_ms
                                      : (diag_ema_gfi_ms * 0.75 + cur_gfi_ms * 0.25);
            }
            if (!scheduler.IsMk7DiagActive() && diag_frame_seq >= 120u &&
                diag_frame_seq >= diag_last_capture_frame + 45u) {
                int bucket_idx = -1;
                const char* bucket_name = nullptr;
                bool iso = true;
                if (!diag_buckets_done[0] && d_passes == 2u && d_draws >= 70u && d_draws <= 98u &&
                    diag_ema_g3_ms > 0.5 && diag_ema_g3_ms < 11.0) {
                    bucket_idx = 0;
                    bucket_name = "FAST_2P";
                } else if (!diag_buckets_done[1] && d_passes == 2u && d_draws >= 99u &&
                           d_draws <= 112u && diag_ema_g3_ms >= 13.5) {
                    bucket_idx = 1;
                    bucket_name = "SLOW_2P_MID";
                } else if (!diag_buckets_done[2] && d_passes == 2u && d_draws >= 113u &&
                           diag_ema_g3_ms >= 13.5) {
                    bucket_idx = 2;
                    bucket_name = "SLOW_2P_HI";
                } else if (!diag_buckets_done[3] && d_passes >= 1u && d_passes <= 3u &&
                           d_draws >= 135u && diag_ema_g3_ms > 0.5 && diag_ema_g3_ms < 9.0) {
                    bucket_idx = 3;
                    bucket_name = "RACE_FAST";
                } else if (!diag_buckets_done[4] && d_passes >= 4u && diag_ema_g3_ms >= 13.5) {
                    bucket_idx = 4;
                    bucket_name = "MULTI_PASS";
                    iso = (d_passes <= 6u);
                } else if (!diag_buckets_done[5] && diag_frame_seq >= 300u &&
                           !diag_buckets_done[1] && !diag_buckets_done[2] && d_passes >= 1u &&
                           d_passes <= 3u && diag_ema_g3_ms >= 14.0) {
                    bucket_idx = 5;
                    bucket_name = "SLOW_ANY";
                }
                if (bucket_idx >= 0 && bucket_name != nullptr) {
                    diag_buckets_done[static_cast<std::size_t>(bucket_idx)] = true;
                    diag_last_capture_frame = diag_frame_seq;
                    auto cap = std::make_shared<Mk7DiagCapture>();
                    cap->bucket = bucket_name;
                    cap->frame = diag_frame_seq;
                    cap->ema_g3_ms = diag_ema_g3_ms;
                    cap->ema_gfi_ms = diag_ema_gfi_ms;
                    cap->isolate_flushes = iso;
                    scheduler.BeginMk7DiagFrame4(std::move(cap));
                }
            }
        }
    }
}

static_assert(sizeof(RendererMetal) < 65536, "Metal::RendererMetal size unexpectedly large");

std::unique_ptr<VideoCore::RendererBase> CreateRendererMetal(
    Core::System& system, Pica::PicaCore& pica, Frontend::EmuWindow& window,
    Frontend::EmuWindow* secondary_window) {
    return std::make_unique<RendererMetal>(system, pica, window, secondary_window);
}

} // namespace Metal
