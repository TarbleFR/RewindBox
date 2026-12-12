// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#pragma once

#include <atomic>
#include <cstdint>
#include <string>

#include "common/common_types.h"
#include "common/vector_math.h"
#include "video_core/rasterizer_cache/pixel_format.h"

#ifdef __OBJC__
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#endif

namespace Metal {

// Metal buffer binding indices shared across vertex/fragment shaders and encoders.
// Vertex uniform buffers occupy slots 0..1; vertex attribute buffers start at slot 4
// so all 13 PICA vertex bindings sit safely in [4..16], well below Metal's 30-slot limit.
constexpr u32 VERTEX_BUFFER_BASE_SLOT = 4;

constexpr u32 BUFFER_SLOT_VS_PICA = 0; // VSPicaUniformData
constexpr u32 BUFFER_SLOT_VS_DATA = 1; // MetalVSUniformData
constexpr u32 BUFFER_SLOT_FS_DATA = 2; // FSUniformData
constexpr u32 BUFFER_SLOT_LUT_LF = 3;  // Lighting + Fog float2 LUT buffer
constexpr u32 BUFFER_SLOT_LUT_RG = 4;  // ProcTex noise/map float2 LUT buffer
constexpr u32 BUFFER_SLOT_LUT_RGBA = 5; // ProcTex color/diff float4 LUT buffer

// Texture binding slots in fragment shaders
constexpr u32 TEXTURE_SLOT_TEX0 = 0;
constexpr u32 TEXTURE_SLOT_TEX1 = 1;
constexpr u32 TEXTURE_SLOT_TEX2 = 2;
constexpr u32 TEXTURE_SLOT_TEX_CUBE = 3;
constexpr u32 TEXTURE_SLOT_SHADOW_2D = 4;
constexpr u32 TEXTURE_SLOT_SHADOW_CUBE = 5;
constexpr u32 TEXTURE_SLOT_NORMAL = 6;

// Extended Metal VS uniform block: layout-identical (48 bytes) to patched
// Pica::Shader::Generator::VSUniformData. Applies custom Z-buffer depth maps in VS
// (depth_map == 1) so standard Z-buffer draws never write [[depth(any)]] in FS,
// preserving Apple Silicon hardware Early-Z and TBDR Hidden Surface Removal.
struct alignas(16) MetalVSUniformData {
    u32 enable_clip1{0};
    u32 flip_viewport{0};
    f32 depth_scale{-1.0f};
    f32 depth_offset{0.0f};
    alignas(16) Common::Vec4f clip_coef{0.0f, 0.0f, 0.0f, 0.0f};
    u32 depth_map{0};
    u32 pad0{0};
    u32 pad1{0};
    u32 pad2{0};
};
static_assert(sizeof(MetalVSUniformData) == 48, "MetalVSUniformData must match MSL struct");

struct FormatTraits {
    bool transfer_support{false};
    bool blit_support{false};
    bool attachment_support{false};
    bool storage_support{false};
    bool needs_conversion{false};
    u32 native_bpp{4};
#ifdef __OBJC__
    MTLPixelFormat native{MTLPixelFormatInvalid};
#else
    std::uintptr_t native{0};
#endif
};

// Runtime diagnostics counters exposed directly to LiveDebug & the iOS HUD
// (strictly native GPU/CPU metrics, zero fabricated/interpolated FPS).
struct LiveMetrics {
    std::atomic<u64> guest_frames{0};
    std::atomic<u64> presented_frames{0};
    std::atomic<u64> duplicate_frames{0};
    std::atomic<u64> render_passes{0};
    std::atomic<u64> draw_calls{0};
    std::atomic<u64> sync_waits{0};
    std::atomic<u64> sync_wait_ns{0};
    std::atomic<u64> gpu_time_ns{0};
    std::atomic<u64> gpu_cmdbuf_count{0};
    std::atomic<u64> pso_cache_hits{0};
    std::atomic<u64> pso_async_compiles{0};
    std::atomic<u64> pso_sync_compiles{0};
    std::atomic<u64> pso_fallback_draws{0};
    std::atomic<u64> binary_archive_hits{0};
    std::atomic<u64> memory_warning_trims{0};
    std::atomic<bool> memoryless_depth_active{false};
};

} // namespace Metal
