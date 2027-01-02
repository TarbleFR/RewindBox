// Copyright 2026 RewindBox
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.
//
// Versioned C ABI boundary between RewindBox's iOS host bridge
// (packages/mupen_metal_internal_bridge) and the standalone native Apple Metal 4
// Nintendo 64 engine (MupenMetalCore.framework).
//
// Zero OpenGL ES, zero glsm, zero Vulkan, zero MoltenVK, zero Libretro runtime.

#ifndef REWINDBOX_MUPEN_METAL_CORE_ABI_H
#define REWINDBOX_MUPEN_METAL_CORE_ABI_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define NEO_MUPEN_METAL_ABI_VERSION 1u
#define NEO_MUPEN_METAL_GET_API_SYMBOL "NeoMupenMetal_GetAPI"

// Nintendo 64 digital button bitmask (matches N64 controller hardware bits)
enum NeoN64ButtonBits {
    NEO_N64_BTN_RIGHT   = (1u << 0),
    NEO_N64_BTN_LEFT    = (1u << 1),
    NEO_N64_BTN_DOWN    = (1u << 2),
    NEO_N64_BTN_UP      = (1u << 3),
    NEO_N64_BTN_START   = (1u << 4),
    NEO_N64_BTN_Z       = (1u << 5),
    NEO_N64_BTN_B       = (1u << 6),
    NEO_N64_BTN_A       = (1u << 7),
    NEO_N64_BTN_C_RIGHT = (1u << 8),
    NEO_N64_BTN_C_LEFT  = (1u << 9),
    NEO_N64_BTN_C_DOWN  = (1u << 10),
    NEO_N64_BTN_C_UP    = (1u << 11),
    NEO_N64_BTN_R       = (1u << 12),
    NEO_N64_BTN_L       = (1u << 13),
};

// Controller Pak type per N64 port (0..3)
enum NeoN64PakType {
    NEO_N64_PAK_NONE     = 0,
    NEO_N64_PAK_MEMPAK   = 1,
    NEO_N64_PAK_RUMBLE   = 2,
    NEO_N64_PAK_TRANSFER = 3,
};

// R4300i CPU execution core
enum NeoN64CpuMode {
    NEO_N64_CPU_AUTO             = 0, // AArch64 W^X JIT when arena ready, else Cached Interpreter
    NEO_N64_CPU_DYNAREC          = 1, // AArch64 new_dynarec JIT (fallback to Cached if unavailable)
    NEO_N64_CPU_CACHED_INTERP    = 2, // Mupen64Plus Cached Interpreter
    NEO_N64_CPU_PURE_INTERP      = 3, // Mupen64Plus Pure Interpreter (reference accuracy)
};

// RSP microcode plugin
enum NeoN64RspMode {
    NEO_N64_RSP_HLE  = 0, // High-level emulation RSP (fast, compatible with GLideN64)
    NEO_N64_RSP_CXD4 = 1, // Low-level emulation CXD4 RSP
};

// Aspect ratio modes
enum NeoN64AspectMode {
    NEO_N64_ASPECT_4_3            = 0, // Classic 4:3
    NEO_N64_ASPECT_16_9_ADJUSTED  = 1, // GLideN64 16:9 adjusted widescreen (hack-free projection adjust)
    NEO_N64_ASPECT_16_9_STRETCH   = 2, // 16:9 stretched
    NEO_N64_ASPECT_FULL_STRETCH   = 3, // Fill screen
    NEO_N64_ASPECT_INTEGER        = 4, // Integer pixel scale (4:3)
};

// GLideN64 texture bilinear mode
enum NeoN64BilinearMode {
    NEO_N64_BILINEAR_3POINT   = 0, // Authentic N64 3-point texture filtering
    NEO_N64_BILINEAR_STANDARD = 1, // Standard hardware bilinear (enables FastTex path)
};

// Presentation post-filter modes (native Metal shaders)
enum NeoN64PostFilter {
    NEO_N64_POST_NONE     = 0, // Sharp / native
    NEO_N64_POST_BILINEAR = 1, // Smooth bilinear
    NEO_N64_POST_CAS      = 2, // Contrast Adaptive Sharpening
    NEO_N64_POST_CRT      = 3, // Retro CRT scanlines & phosphor mask
    NEO_N64_POST_FXAA     = 4, // Fast Approximate Anti-Aliasing
    NEO_N64_POST_ANIME4K  = 5, // Edge-aware sharpening / restoration
};

// Frame Interpolation mode (OFF by default; iOS 26+ hardware MetalFX FI)
enum NeoN64FrameInterpMode {
    NEO_N64_FI_OFF     = 0,
    NEO_N64_FI_METALFX = 1, // MTL4FXFrameInterpolator / MTLFXFrameInterpolator (iOS 26+)
};

// Dual-mapped W^X ARM64 JIT arena contract (32 MiB RW/RX for Mupen64Plus new_dynarec).
// Matches RewindBoxLibretroJitV1 so zero vm_protect/mprotect/mach_vm_protect
// symbols exist inside MupenMetalCore.framework.
typedef struct NeoMupenMetalJitV1 {
    uint32_t version;     // == 1
    uint32_t struct_size; // == sizeof(NeoMupenMetalJitV1)
    uint64_t capacity;    // e.g. 32 MiB (33554432)
    uint64_t page_bytes;  // 16384 on iOS arm64
    uint64_t (*available)(void);
    int (*allocate)(uint64_t bytes, uint64_t* out_rx, uint64_t* out_rw);
    void (*flush)(uint64_t rx_addr, uint64_t bytes);
} NeoMupenMetalJitV1;

// Rumble Pak motor callback (active: 0 = off, 1 = on)
typedef void (*NeoMupenMetalRumbleFn)(void* user_data, uint32_t port, uint8_t active);

// Complete runtime graphics & emulation configuration (live hot-updatable)
typedef struct NeoMupenMetalGraphicsConfig {
    uint32_t struct_size;

    // Internal rendering & GLideN64 Metal 4 parameters
    uint32_t resolution_scale;        // 1..12 native res factor (default 4 -> 1280x960)
    uint32_t aspect_mode;             // NeoN64AspectMode (default 0 = 4:3)
    uint32_t msaa_samples;            // 0, 2, or 4 (default 0)
    uint32_t bilinear_mode;           // NeoN64BilinearMode (default 1 = Standard, 0 = 3-Point)
    uint32_t post_filter;             // NeoN64PostFilter (default 0 = None)
    uint32_t native_res_texrects;     // 0=Off, 1=Optimized (default 1), 2=Unoptimized
    uint32_t copy_color_to_rdram;     // 0=Off, 1=Sync, 2=Async (default 2)
    uint32_t copy_depth_to_rdram;     // 0=Off, 1=FromMem, 2=Software (default 2)

    uint8_t  fb_emulation;            // 0/1 (default 1)
    uint8_t  copy_color_from_rdram;   // 0/1 (default 0)
    uint8_t  copy_aux_to_rdram;       // 0/1 (default 0)
    uint8_t  hw_lighting;             // 0/1 (default 0)
    uint8_t  lod_emulation;           // 0/1 (default 1)
    uint8_t  hybrid_filter;           // 0/1 (default 1)
    uint8_t  dithering_pattern;       // 0/1 (default 1)
    uint8_t  dithering_quantization;  // 0/1 (default 1)
    uint8_t  legacy_blending;         // 0/1 (default 0)
    uint8_t  fragment_depth_write;    // 0/1 (default 1)
    uint8_t  tex_coord_bounds;        // 0/1 (default 1)
    uint8_t  overscan_enabled;        // 0/1 (default 0)
    uint8_t  overscan_top;            // 0..50
    uint8_t  overscan_bottom;         // 0..50
    uint8_t  overscan_left;           // 0..50
    uint8_t  overscan_right;          // 0..50

    // MetalFX Spatial & MetalFX Frame Interpolation
    uint8_t  metalfx_spatial;         // 0/1 (default 0)
    uint8_t  frame_interp_mode;       // NeoN64FrameInterpMode (default 0 = OFF)
    uint8_t  frame_interp_target_hz;  // 60 or 120 (default 120)
    uint8_t  _pad0;

    // Color grading & sharpening
    float    sharpness;               // 0.0 .. 1.0 (default 0.35)
    float    saturation;              // 0.0 .. 2.0 (default 1.0)
    float    brightness;              // -0.5 .. 0.5 (default 0.0)
    float    contrast;                // 0.5 .. 2.0 (default 1.0)
    float    gamma;                   // 0.5 .. 2.5 (default 1.0)

    // CPU / RSP / Console options
    uint32_t cpu_mode;                // NeoN64CpuMode (default 0 = Auto JIT -> Cached)
    uint32_t rsp_mode;                // NeoN64RspMode (default 0 = HLE)
    uint32_t count_per_op;            // 0=Auto, 1..4 (default 0)
    uint8_t  fullspeed_vi;            // 0=Original (default), 1=Fullspeed
    uint8_t  expansion_pak;           // 1=8 MiB RDRAM (default), 0=4 MiB
    uint8_t  pak_type[4];             // NeoN64PakType for ports 0..3 (default [MEMPAK, NONE, NONE, NONE])
    uint8_t  _pad1[2];
} NeoMupenMetalGraphicsConfig;

// Engine & Apple Metal hardware capabilities snapshot
typedef struct NeoMupenMetalCapabilities {
    uint32_t abi_version;
    uint32_t metal_family;
    uint8_t  metal4_supported;
    uint8_t  metal4_active;
    uint8_t  metalfx_spatial_supported;
    uint8_t  metalfx_fi_supported;
    uint8_t  jit_compiled;
    uint8_t  max_msaa_samples;
    uint8_t  _pad[2];
    char     metal_device_name[128];
    char     core_version[64];
} NeoMupenMetalCapabilities;

// Live session configuration passed to create()
typedef struct NeoMupenMetalSessionConfig {
    uint32_t struct_size;
    const char* rom_path;          // Path to .z64/.n64/.v64/.ndd/.bin/.u1 or .zip
    const char* saves_dir;         // Canonical Documents/Libretro/Saves (shared with Libretro Mupen64Plus-Next)
    const char* states_dir;        // Canonical Documents/Libretro/States/Mupen64Plus-Next
    const char* system_dir;        // Canonical Documents/Libretro/System/Mupen64plus
    const char* cache_dir;         // Caches/MupenMetal (binary archive + extracted ROMs + GLideN64 cache)
    const char* log_path;          // Diagnostics/N64/MupenMetal/session.log
    const char* game_name;         // Canonical display / save stem name
    void*       metal_layer;       // (__bridge void*)CAMetalLayer*
    uint32_t    surface_width;     // Initial drawable pixel width
    uint32_t    surface_height;    // Initial drawable pixel height
    uint32_t    is_portrait;       // 1 if portrait, 0 if landscape
    uint32_t    max_display_hz;    // 60 or 120
    const NeoMupenMetalJitV1* jit; // Nullable; NULL -> Cached Interpreter fallback
    NeoMupenMetalGraphicsConfig graphics;
} NeoMupenMetalSessionConfig;

// Truthful real-time runtime metrics (separating native, presented, interpolated FPS)
typedef struct NeoMupenMetalStats {
    uint32_t struct_size;
    double   native_fps;
    double   presented_fps;
    double   interpolated_fps;
    double   frame_time_ms;
    double   frame_time_p95_ms;
    uint64_t total_native_frames;
    uint64_t total_presented_frames;
    uint64_t total_interpolated_frames;
    uint32_t internal_width;
    uint32_t internal_height;
    uint32_t output_width;
    uint32_t output_height;
    uint32_t shader_count;
    uint32_t pipeline_count;
    uint32_t draw_calls_per_frame;
    uint32_t memory_footprint_mb;
    uint32_t thermal_state;          // 0=nominal, 1=fair, 2=serious, 3=critical
    uint8_t  metal4_active;
    uint8_t  metalfx_spatial_active;
    uint8_t  fi_active;
    uint8_t  jit_active;
    uint8_t  fast_forward_active;
    uint8_t  paused;
    uint8_t  is_pal;
    uint8_t  _pad;
    uint64_t jit_used_bytes;
    char     cpu_mode_name[32];
    char     rsp_mode_name[24];
    char     rom_internal_name[32];
    char     rom_crc[24];
    char     fi_status[64];
    double   gpu_ms;                 // Measured Metal GPU time per frame (3D + Present, ms); <=0 if unavailable
    double   present_gpu_ms;         // Constant-work Present/Spatial/FI GPU pass (ms) for DVFS @max; <=0 if unavailable
} NeoMupenMetalStats;

// Main engine dispatch table exported via NeoMupenMetal_GetAPI(NEO_MUPEN_METAL_ABI_VERSION)
typedef struct NeoMupenMetalAPI {
    uint32_t version;
    uint32_t size;

    // Hardware & engine probe (callable before create())
    int (*query_capabilities)(NeoMupenMetalCapabilities* out_caps);

    // Lifecycle
    int (*create)(const NeoMupenMetalSessionConfig* cfg, char* err_buf, size_t err_buf_len);
    int (*start)(char* err_buf, size_t err_buf_len);
    void (*destroy)(void);

    // Execution control
    void (*set_paused)(int paused);
    void (*set_fast_forward)(int enabled);
    void (*set_muted)(int muted);
    void (*set_volume)(float volume); // 0.0 .. 1.0
    int  (*reset)(void);

    // Surface & External Display
    void (*resize_surface)(uint32_t pixel_w, uint32_t pixel_h, uint32_t is_portrait, uint32_t max_display_hz);
    void (*set_external_layer)(void* metal_layer); // Nullable CAMetalLayer* for AirPlay
    void (*set_custom_viewport_rect)(int enabled, float x, float y, float w, float h); // Normalized 0..1 skin cutout

    // Live graphics & core settings
    void (*apply_graphics_config)(const NeoMupenMetalGraphicsConfig* cfg);

    // Input (4 N64 controllers, analog -128..127, Rumble callback)
    void (*set_controller_state)(uint32_t port, uint32_t button_mask, int8_t stick_x, int8_t stick_y);
    void (*set_controller_connected)(uint32_t port, int connected);
    void (*set_controller_pak)(uint32_t port, uint32_t pak_type);
    void (*set_rumble_callback)(NeoMupenMetalRumbleFn cb, void* user_data);

    // Canonical saves (.srm) & savestates (.state / .stN)
    int  (*flush_save)(void);
    int  (*save_state_to_file)(const char* path);
    int  (*load_state_from_file)(const char* path);

    // Cheats (N64 GameShark codes: "XXXXXXXX YYYY+XXXXXXXX YYYY")
    void (*clear_cheats)(void);
    int  (*add_cheat)(const char* name, const char* code, int enabled);

    // RetroAchievements (rcheevos) direct RDRAM access (8 MiB / 4 MiB)
    const void* (*get_main_ram)(size_t* out_size);

    // Screenshot / RewindTranslation OCR capture (caller frees with free_rgba)
    int  (*capture_rgba)(uint8_t** out_rgba, uint32_t* out_w, uint32_t* out_h);
    void (*free_rgba)(uint8_t* ptr);

    // Truthful telemetry & memory pressure handling
    void (*get_stats)(NeoMupenMetalStats* out_stats);
    void (*notify_memory_pressure)(int level); // 1=warning, 2=critical
} NeoMupenMetalAPI;

typedef const NeoMupenMetalAPI* (*NeoMupenMetalGetAPIFn)(uint32_t abi_version);

#ifdef __cplusplus
}
#endif

#endif // REWINDBOX_MUPEN_METAL_CORE_ABI_H
