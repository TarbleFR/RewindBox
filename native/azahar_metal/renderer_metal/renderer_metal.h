// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// Native Apple Metal 3DS Renderer (Metal::RendererMetal).
// Presents dual-screen 3DS output directly into CAMetalLayer (primary + optional
// AirPlay external display), with zero Vulkan/MoltenVK/Libretro overhead.

#pragma once

#include <array>
#include <chrono>
#include <memory>
#include <string>
#include <vector>

#include "common/common_types.h"
#include "common/math_util.h"
#include "common/vector_math.h"
#include "video_core/pica/regs_external.h"
#include "video_core/renderer_base.h"

namespace Core {
class System;
}

namespace Frontend {
class EmuWindow;
}

namespace Memory {
class MemorySystem;
}

namespace Pica {
class PicaCore;
}

namespace Layout {
struct FramebufferLayout;
}

namespace Metal {

// Pure C++ factory entrypoint called by VideoCore::CreateRenderer (zero ObjC++ ODR exposure).
std::unique_ptr<VideoCore::RendererBase> CreateRendererMetal(
    Core::System& system, Pica::PicaCore& pica, Frontend::EmuWindow& window,
    Frontend::EmuWindow* secondary_window);

} // namespace Metal

#ifdef __OBJC__

#include "video_core/renderer_metal/mtl_frame_interpolator.h"
#include "video_core/renderer_metal/mtl_instance.h"
#include "video_core/renderer_metal/mtl_live_debug.h"
#include "video_core/renderer_metal/mtl_rasterizer.h"
#include "video_core/renderer_metal/mtl_render_manager.h"
#include "video_core/renderer_metal/mtl_scheduler.h"
#include "video_core/renderer_metal/mtl_stream_buffer.h"
#include "video_core/renderer_metal/mtl_texture_runtime.h"

#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

namespace Metal {

struct TextureInfo {
    static constexpr u32 RING_SIZE = 4;
    u32 width{0};
    u32 height{0};
    Pica::PixelFormat format{Pica::PixelFormat::RGBA8};
    u32 ring_index{0};
    std::array<u64, RING_SIZE> slot_gpu_ticks{};
    std::array<u64, RING_SIZE> slot_present_ticks{};
#ifdef __OBJC__
    std::array<id<MTLTexture>, RING_SIZE> textures{};
    id<MTLTexture> CurrentTexture() const noexcept { return textures[ring_index]; }
    id<MTLTexture> AdvanceTexture() noexcept {
        ring_index = (ring_index + 1u) % RING_SIZE;
        return textures[ring_index];
    }
#else
    std::array<void*, RING_SIZE> textures{};
#endif
};

struct ScreenInfo {
    TextureInfo texture{};
    Common::Rectangle<f32> texcoords{0.0f, 0.0f, 1.0f, 1.0f};
    std::shared_ptr<TextureRuntime::PinnedTexture> active_pin{};
    std::array<u64, TextureInfo::RING_SIZE> solid_gpu_ticks{};
    std::array<u64, TextureInfo::RING_SIZE> solid_present_ticks{};
#ifdef __OBJC__
    id<MTLTexture> display_texture{nil};
    std::array<id<MTLTexture>, TextureInfo::RING_SIZE> solid_textures{};
    u32 solid_ring_index{0};
#else
    void* display_texture{nullptr};
    std::array<void*, TextureInfo::RING_SIZE> solid_textures{};
    u32 solid_ring_index{0};
#endif
};

struct PresentUniformData {
    std::array<f32, 16> modelview{};
    Common::Vec4f i_resolution{};
    Common::Vec4f o_resolution{};
    s32 screen_id_l{0};
    s32 screen_id_r{0};
    s32 layer{0};
    s32 reverse_interlaced{0};
    Common::Vec4f uv_bounds{0.0f, 0.0f, 1.0f, 1.0f};
};
static_assert(sizeof(PresentUniformData) == 128, "PresentUniformData must match MSL struct");

class RendererMetal : public VideoCore::RendererBase {
public:
    explicit RendererMetal(Core::System& system, Pica::PicaCore& pica, Frontend::EmuWindow& window,
                           Frontend::EmuWindow* secondary_window);
    ~RendererMetal() override;

    [[nodiscard]] VideoCore::RasterizerInterface* Rasterizer() override {
        return &rasterizer;
    }

    void NotifySurfaceChanged(bool second) override;
    void SwapBuffers() override;
    void TryPresent(int timeout_ms, bool is_secondary) override {}

    void ConfigureLiveDebug(const std::string& log_path, u32 scale, bool jit_active,
                            bool fastinterp_active, bool shader_jit_active, bool is_new_3ds,
                            bool shaders_accurate_mul);
    void SetShaderCacheDirectory(const std::string& dir);
    void SetMemorylessDepthEnabled(bool enabled);
    void SetBicubicPresentation(bool enabled) noexcept { use_bicubic_present = enabled; }
    void SetMetalFXSpatialEnabled(bool enabled) noexcept;
    void SetFrameInterpolation(u32 mode, u32 target_hz, u32 max_display_hz) noexcept;
    void SavePipelineCache();
    void OnEnterPause();
    void OnLeavePause();
    void HandleMemoryWarning();
    void ClearDisplayPins();
    void LogLifecycleEvent(const char* tag, const std::string& message);

    PerfSnapshot LatestPerfSnapshot() const { return live_debug.LatestSnapshot(); }
    const Instance& GetInstance() const noexcept { return instance; }

private:
    void BuildPipelines();
    void ConfigureLayer(bool secondary);
    void ConfigureFramebufferTexture(TextureInfo& texture,
                                     const Pica::FramebufferConfig& framebuffer);
    void PrepareRendertarget();
    void LoadFBToScreenInfo(const Pica::FramebufferConfig& framebuffer, ScreenInfo& screen_info,
                            bool right_eye);
    void FillScreen(Common::Vec3<u8> color, ScreenInfo& screen_info);
    void RenderToLayer(void* layer_ptr, const Layout::FramebufferLayout& layout,
                       bool is_secondary, u32 dups_before_unique);
    void LimitFramesAheadOfGpu() override;

#ifdef __OBJC__
    void DrawSingleScreen(id enc, u32 screen_id, float x, float y, float w, float h,
                          Layout::DisplayOrientation orientation);
    void DrawSingleScreenStereo(id enc, u32 screen_id_l, u32 screen_id_r, float x, float y, float w,
                                float h, Layout::DisplayOrientation orientation);
    void DrawTopScreen(id enc, const Layout::FramebufferLayout& layout,
                       const Common::Rectangle<u32>& top_screen);
    void DrawBottomScreen(id enc, const Layout::FramebufferLayout& layout,
                          const Common::Rectangle<u32>& bottom_screen);
#endif

    Core::System& system;
    Memory::MemorySystem& memory;
    Pica::PicaCore& pica;

    Instance instance;
    Scheduler scheduler;
    RenderManager renderpass_cache;
    RasterizerMetal rasterizer;
    LiveDebugLogger live_debug;
    std::unique_ptr<PresentEnhancer> present_enhancer;

    std::array<ScreenInfo, 3> screen_infos{};
    std::vector<u8> fb_upload_scratch;
    PresentUniformData draw_info{};
    bool use_bicubic_present{false};
    bool last_swap_was_skipped_dup{false};
    u32 dups_since_unique{0};
    double drawable_wait_ms{0.0};
    double render_flush_ms{0.0};
    u32 fb_cpu_uploads_frame{0};
    std::chrono::steady_clock::time_point last_swap_time{};

    // Temporary rc93 auto-trigger state for Metal 4 per-pass GPU attribution probe.
    u64 probe_frame_num{0};
    u64 probe_win_frames{0};
    u64 probe_prev_gpu_3ds_ns{0};
    u64 probe_prev_gpu_ns{0};
    u64 probe_prev_shw{0};
    u64 probe_last_fire_frame{0};
    bool probe_noshw_slow_done{false};
    bool probe_noshw_peak_done{false};
    bool probe_shw_slow_done{false};
    bool probe_capturing_frame{false};
    u32 probe_capture_swaps{0};

#ifdef __OBJC__
    CAMetalLayer* main_layer{nil};
    CAMetalLayer* secondary_layer{nil};
    id<MTLRenderPipelineState> present_pso_normal{nil};
    id<MTLRenderPipelineState> present_pso_bicubic{nil};
    id<MTLRenderPipelineState> present_pso_anaglyph{nil};
    id<MTLRenderPipelineState> present_pso_interlaced{nil};
    id<MTLSamplerState> present_sampler_linear{nil};
    id<MTLSamplerState> present_sampler_nearest{nil};
    id<MTLTexture> blank_screen_texture{nil};
#endif
};

} // namespace Metal

#endif // __OBJC__
