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
// (packages/beetle_metal_internal_bridge) and the standalone native Apple Metal
// PlayStation engine (BeetleMetalCore.framework).
//
// Zero Vulkan, zero MoltenVK, zero OpenGL, zero Libretro runtime dependency.

#ifndef REWINDBOX_BEETLE_METAL_CORE_ABI_H
#define REWINDBOX_BEETLE_METAL_CORE_ABI_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define NEO_BEETLE_METAL_ABI_VERSION 1u
#define NEO_BEETLE_METAL_GET_API_SYMBOL "NeoBeetleMetal_GetAPI"

// PlayStation 1 controller button bitmask (DualShock / Digital)
enum NeoPS1ButtonBits {
    NEO_PS1_BTN_SELECT   = (1u << 0),
    NEO_PS1_BTN_L3       = (1u << 1),
    NEO_PS1_BTN_R3       = (1u << 2),
    NEO_PS1_BTN_START    = (1u << 3),
    NEO_PS1_BTN_UP       = (1u << 4),
    NEO_PS1_BTN_RIGHT    = (1u << 5),
    NEO_PS1_BTN_DOWN     = (1u << 6),
    NEO_PS1_BTN_LEFT     = (1u << 7),
    NEO_PS1_BTN_L2       = (1u << 8),
    NEO_PS1_BTN_R2       = (1u << 9),
    NEO_PS1_BTN_L1       = (1u << 10),
    NEO_PS1_BTN_R1       = (1u << 11),
    NEO_PS1_BTN_TRIANGLE = (1u << 12),
    NEO_PS1_BTN_CIRCLE   = (1u << 13),
    NEO_PS1_BTN_CROSS    = (1u << 14),
    NEO_PS1_BTN_SQUARE   = (1u << 15),
    NEO_PS1_BTN_ANALOG   = (1u << 16),
};

// PS1 controller port device type
enum NeoPS1ControllerType {
    NEO_PS1_CTRL_NONE              = 0, // Aucun peripherique
    NEO_PS1_CTRL_DIGITAL           = 1, // Manette PlayStation numerique (0x41)
    NEO_PS1_CTRL_DUALSHOCK         = 2, // DualShock analogique (demarrage 0x73)
    NEO_PS1_CTRL_ANALOG            = 3, // Controleur analogique compatible (DualAnalog 0x73)
    NEO_PS1_CTRL_NEGCON            = 4, // neGcon (0x23)
    NEO_PS1_CTRL_AUTO              = 5, // Automatique (base compatibilite + DualShock demarrage 0x41)
    NEO_PS1_CTRL_DUALSHOCK_DIGITAL = 6, // DualShock avec demarrage numerique (0x41 -> 0x73)
    NEO_PS1_CTRL_ANALOG_JOYSTICK   = 7, // Analog Joystick (0x53)
};

// Renderer selection (Metal Native default; Software reference for A/B validation)
enum NeoPS1RendererMode {
    NEO_PS1_RENDERER_METAL    = 0,
    NEO_PS1_RENDERER_SOFTWARE = 1,
};

// Dithering modes
enum NeoPS1DitherMode {
    NEO_PS1_DITHER_NATIVE   = 0,
    NEO_PS1_DITHER_INTERNAL = 1,
    NEO_PS1_DITHER_OFF      = 2,
};

// PGXP precision modes
enum NeoPS1PgxpMode {
    NEO_PS1_PGXP_OFF        = 0,
    NEO_PS1_PGXP_MEMORY     = 1,
    NEO_PS1_PGXP_MEMORY_CPU = 2,
};

// Texture filtering modes (native Metal 3.0 shaders)
enum NeoPS1TextureFilter {
    NEO_PS1_TEXFILTER_NEAREST  = 0,
    NEO_PS1_TEXFILTER_BILINEAR = 1,
    NEO_PS1_TEXFILTER_3POINT   = 2,
    NEO_PS1_TEXFILTER_SABR     = 3,
    NEO_PS1_TEXFILTER_XBR      = 4,
    NEO_PS1_TEXFILTER_XBRZ     = 5,
    NEO_PS1_TEXFILTER_JINC2    = 6,
};

// Output / Post-processing filter modes
enum NeoPS1PostFilter {
    NEO_PS1_POST_NONE    = 0,
    NEO_PS1_POST_FSR1    = 1, // AMD FidelityFX FSR 1 (MIT): EASU + RCAS
    NEO_PS1_POST_CAS     = 2, // Contrast Adaptive Sharpening
    NEO_PS1_POST_FXAA    = 3, // Fast Approximate Anti-Aliasing
    NEO_PS1_POST_ANIME4K = 4, // Anime4K cel/2D restoration & upscale
    NEO_PS1_POST_CRT     = 5, // Retro CRT aperture grille & scanlines
};

// SMAA quality presets (MIT Jimenez et al. AreaTex + SearchTex LUTs)
enum NeoPS1SmaaPreset {
    NEO_PS1_SMAA_OFF    = 0,
    NEO_PS1_SMAA_LOW    = 1,
    NEO_PS1_SMAA_MEDIUM = 2,
    NEO_PS1_SMAA_HIGH   = 3,
    NEO_PS1_SMAA_ULTRA  = 4,
};

// Frame Interpolation backends (OFF by default; iOS 26+ hardware accelerated)
// Note: MetalFX Temporal Scaler is intentionally NOT exposed with zero motion
// vectors because PS1 lacks true depth/camera motion vectors.
enum NeoPS1FrameInterpMode {
    NEO_PS1_FI_OFF         = 0,
    NEO_PS1_FI_METALFX     = 1, // MTLFXFrameInterpolator (iOS 26+)
    NEO_PS1_FI_VIDEOTOOLBOX = 2, // VTLowLatencyFrameInterpolation (iOS 26+)
};

// Aspect ratio & widescreen choices
enum NeoPS1AspectMode {
    NEO_PS1_ASPECT_AUTO_4_3 = 0,
    NEO_PS1_ASPECT_16_9     = 1,
    NEO_PS1_ASPECT_16_10    = 2,
    NEO_PS1_ASPECT_19_5_9   = 3,
    NEO_PS1_ASPECT_20_9     = 4,
    NEO_PS1_ASPECT_21_9     = 5,
    NEO_PS1_ASPECT_STRETCH  = 6,
    NEO_PS1_ASPECT_INTEGER  = 7,
};

// Dual-mapped W^X ARM64 JIT arena contract (16 MiB RW/RX for Lightrec).
// Identical semantics to RewindBoxLibretroJitV1 so Beetle's Lightrec + SMC fix
// runs unchanged with zero vm_protect/mach_vm_protect inside the core.
typedef struct NeoBeetleMetalJitV1 {
    uint32_t version;     // == 1
    uint32_t struct_size; // == sizeof(NeoBeetleMetalJitV1)
    uint64_t page_bytes;  // 16384 on iOS arm64
    uint64_t (*available)(void);
    int (*allocate)(uint64_t bytes, uint64_t* out_rx, uint64_t* out_rw);
    void (*flush)(uint64_t rx_addr, uint64_t bytes);
} NeoBeetleMetalJitV1;

// Optional callback allowing the iOS host bridge (NeoSlangRenderer) to apply
// an active RetroArch Slang shader preset directly on the Metal presentation
// command buffer without extra CPU/GPU round-trips.
// Receives opaque id<MTLTexture> src, id<MTLTexture> dst, id<MTLCommandBuffer> cmd.
// Returns 1 if the callback encoded dst, 0 if core should present directly.
typedef int (*NeoBeetleMetalSlangHookFn)(
    void* user_data,
    void* mtl_device,
    void* mtl_command_buffer,
    void* src_texture,
    void* dst_texture,
    uint32_t frame_count);

// Optional DualShock rumble callback (strong / weak motor 0..65535)
typedef void (*NeoBeetleMetalRumbleFn)(
    void* user_data,
    uint32_t port,
    uint16_t strong_motor,
    uint16_t weak_motor);

// Complete runtime graphics & emulation configuration (live hot-updatable)
typedef struct NeoBeetleMetalGraphicsConfig {
    uint32_t struct_size;

    // Renderer & internal resolution
    uint32_t renderer_mode;          // NeoPS1RendererMode (0=Metal, 1=Software)
    uint32_t resolution_scale_x100;  // 100, 125, 150, 175, 200, 400, 800, 1600
    uint32_t dither_mode;            // NeoPS1DitherMode
    uint32_t deinterlace_mode;       // 0=Weave, 1=Bob
    uint32_t crop_overscan;          // 0=Off, 1=Manual, 2=Smart
    uint32_t aspect_mode;            // NeoPS1AspectMode
    uint8_t  widescreen_hack;        // 0 or 1
    uint8_t  mdec_yuv_filter;        // 0 or 1 (chroma smoothing on FMV)
    uint8_t  adaptive_smoothing;     // 0 or 1 (dirty-region adaptive smoothing)
    uint8_t  memoryless_depth;       // 0 or 1 (Apple Silicon TBDR 0-RAM depth)

    // PGXP geometry & texture precision
    uint32_t pgxp_mode;              // NeoPS1PgxpMode
    uint8_t  pgxp_vertex_cache;      // 0 or 1
    uint8_t  pgxp_perspective_tex;   // 0 or 1
    uint8_t  pgxp_depth_buffer;      // 0 or 1
    uint8_t  async_pso;              // 0 or 1 (prewarm + MTLBinaryArchive)

    // Texture filter & Post-processing filter
    uint32_t texture_filter;         // NeoPS1TextureFilter
    uint32_t post_filter;            // NeoPS1PostFilter
    float    sharpness;              // 0.0 .. 1.0 (FSR1 RCAS / CAS / grade)

    // SMAA anti-aliasing (MIT LUTs)
    uint32_t smaa_preset;            // NeoPS1SmaaPreset (0..4)
    uint8_t  smaa_pixel_art_preserve;// 0 or 1
    uint8_t  smaa_adaptive_threshold;// 0 or 1
    uint8_t  smaa_linear_space;      // 0 or 1
    uint8_t  _pad_smaa;
    float    smaa_edge_threshold;    // 0.03 .. 0.30 (default 0.10)

    // MetalFX Spatial & Frame Interpolation (OFF by default)
    uint8_t  metalfx_spatial;        // 0 or 1 (MTLFXSpatialScaler, iOS 16+)
    uint8_t  frame_interp_mode;      // NeoPS1FrameInterpMode (default 0=OFF)
    uint8_t  frame_interp_target_hz; // 60 or 120
    uint8_t  hdr_enabled;            // 0 or 1 (EDR / extended linear)
    float    hdr_peak_nits;          // default 1000.0
    float    hdr_paper_white_nits;   // default 200.0

    // Full Color Grading & Artistic Post Effects
    float    saturation;             // 0.0 .. 2.0 (default 1.0)
    float    brightness;             // -0.5 .. 0.5 (default 0.0)
    float    contrast;               // 0.5 .. 2.0 (default 1.0)
    float    vibrance;               // -1.0 .. 1.0 (default 0.0)
    float    exposure;               // -2.0 .. 2.0 EV (default 0.0)
    float    gamma;                  // 0.5 .. 2.5 (default 1.0)
    float    color_temperature;      // -1.0 (cool) .. +1.0 (warm), default 0.0
    float    bloom_intensity;        // 0.0 .. 1.0 (default 0.0)
    float    bloom_radius;           // 0.5 .. 4.0 (default 1.5)
    float    vignette_intensity;     // 0.0 .. 1.0 (default 0.0)
    float    vignette_radius;        // 0.2 .. 1.2 (default 0.75)
    float    shadow_lift;            // -0.25 .. 0.25 (default 0.0)
    float    highlight_rolloff;      // 0.0 .. 1.0 (default 0.0)

    // HD Texture Replacement & Dumping (Beetle HW compatible rhi_tt.c)
    uint8_t  hd_textures_enabled;    // 0 or 1
    uint8_t  hd_dump_enabled;        // 0 or 1
    uint8_t  hd_dump_pages;          // 0 or 1
    uint8_t  hd_replace_pages;       // 0 or 1
    uint32_t hd_ram_budget_mb;       // default 512
    uint32_t hd_vram_budget_mb;      // default 512

    // CPU / Emulation options
    uint32_t cpu_overclock_pct;      // 100 .. 400 (default 100)
    uint32_t cd_speedup;             // 1 .. 8 (default 1)
    uint8_t  gte_overclock;          // 0 or 1
    uint8_t  skip_bios;              // 0 or 1
    uint8_t  fast_pal;               // 0 or 1
    uint8_t  enable_memcard1;        // 0 or 1 (shared slot 2)
    uint8_t  multitap_p1;            // 0 or 1
    uint8_t  multitap_p2;            // 0 or 1
    uint8_t  show_hud;               // 0 or 1
    uint8_t  left_stick_to_dpad;     // 0=Auto (digital 0x41 only), 1=Always, 2=Off
} NeoBeetleMetalGraphicsConfig;

// Launch parameters passed once on session creation
typedef struct NeoBeetleMetalLaunchConfig {
    uint32_t    struct_size;
    const char* rom_path;        // .cue / .chd / .pbp / .m3u / .bin / .ccd / .exe
    const char* system_dir;      // Documents/Libretro/System (BIOS: scph5500/5501/5502)
    const char* saves_dir;       // Documents/Libretro/Saves (memcards & HD textures)
    const char* states_dir;      // Documents/Libretro/States/Beetle PSX HW
    const char* cache_dir;       // Application Support/BeetleMetal (MTLBinaryArchive)
    const char* log_path;        // Documents/Diagnostics/PS1/BeetleMetal/session.log
    uint8_t     enable_jit;      // 1 = use Lightrec JIT if arena installed; 0 = interpreter
    uint8_t     _pad[3];
    NeoBeetleMetalGraphicsConfig graphics;
} NeoBeetleMetalLaunchConfig;

// LiveDebug & HUD metrics — strict separation of native, presented, duplicated, interpolated FPS
typedef struct NeoBeetleMetalMetrics {
    uint32_t struct_size;

    // Distinct cadence counters (never conflated!)
    float    native_fps;             // Unique PS1 GPU frames actually rendered
    float    presented_fps;          // Drawables presented to CAMetalLayer
    float    duplicated_fps;         // Repeated identical PS1 frames (no new draw)
    float    interpolated_fps;       // Synthetic frames emitted by FI backend
    float    target_fps;             // 50.0 (PAL) or 59.94 (NTSC)
    float    emulation_speed_pct;    // Native emulation speed percentage

    // Frametime & CPU/GPU breakdown (ms)
    float    frametime_p50_ms;
    float    frametime_p95_ms;
    float    frametime_p99_ms;
    float    cpu_ms;
    float    gpu_ms;
    float    gpu_wait_ms;

    // Metal renderer counters (per second / cumulative)
    uint32_t render_passes_per_frame;
    uint32_t draw_calls_per_frame;
    uint32_t vram_uploads_per_frame;
    uint32_t vram_copies_per_frame;
    uint32_t vram_readbacks_total;
    uint32_t vram_readbacks_skipped;
    uint32_t pso_cached_count;
    uint32_t pso_async_pending;
    uint32_t hd_textures_active;
    uint32_t hd_textures_dumped;

    // Memory, thermal, resolution & active features
    float    resident_memory_mb;
    uint32_t thermal_state;          // 0=Nominal, 1=Fair, 2=Serious, 3=Critical
    uint32_t internal_width;
    uint32_t internal_height;
    uint32_t output_width;
    uint32_t output_height;
    uint8_t  is_pal;
    uint8_t  is_interlaced;
    uint8_t  is_24bpp;
    uint8_t  jit_active;
    uint8_t  renderer_mode;          // 0=Metal, 1=Software
    uint8_t  metalfx_spatial_active;
    uint8_t  fi_active;
    uint8_t  hdr_active;
    char     fi_status[64];
    char     gpu_name[64];
    float    present_gpu_ms;         // Constant-work Present/FI GPU pass (ms) for DVFS @max; <=0 if unavailable
} NeoBeetleMetalMetrics;

// Per-port controller compatibility & SIO telemetry snapshot
typedef struct NeoBeetleMetalPortInfo {
    uint32_t struct_size;
    uint32_t port;
    uint32_t requested_mode;         // NeoPS1ControllerType
    uint32_t effective_retro_device; // RETRO_DEVICE_* mounted in FrontIO
    uint32_t compat_db_mask;         // BEETLE_DB_CTRL_* mask from psx_games.inc (0 if unrestricted)
    uint32_t sio_poll_count;         // Game 0x42 pad polls answered by this port
    uint32_t host_input_updates;     // Host set_pad_state updates received on this port
    uint32_t core_input_reads;       // Core input_state queries on this port
    uint32_t sio_unhandled_cmds;     // Unhandled SIO peripheral commands on this port
    uint8_t  last_reply_id;          // PS1 SIO reply ID: 0x41, 0x73, 0x53, 0x23, 0xF3, 0x00
    uint8_t  analog_active;          // 1 if currently replying in analog mode
    uint8_t  config_mode;            // 1 if DualShock is in 0x43 config mode (0xF3)
    uint8_t  db_override_applied;    // 1 if compatibility DB narrowed effective device in AUTO mode
    char     effective_name[32];     // Effective peripheral tag ("gamepad", "dualshock", "dualanalog", ...)
} NeoBeetleMetalPortInfo;

// Opaque engine handle
typedef struct NeoBeetleMetalInstance NeoBeetleMetalInstance;

// Versioned function table returned by NeoBeetleMetal_GetAPI(NEO_BEETLE_METAL_ABI_VERSION)
typedef struct NeoBeetleMetalAPI {
    uint32_t version;
    uint32_t size;

    // Metadata
    const char* (*core_version)(void);
    const char* (*source_revision)(void);

    // JIT installation (call before load_game; safe to omit for interpreter mode)
    int  (*install_jit)(const NeoBeetleMetalJitV1* jit);
    int  (*is_jit_installed)(void);

    // Session lifecycle
    NeoBeetleMetalInstance* (*create)(void);
    void (*destroy)(NeoBeetleMetalInstance* inst);

    // Render view management (UIView backed by CAMetalLayer)
    void* (*create_render_view)(NeoBeetleMetalInstance* inst, float width, float height);
    void  (*release_render_view)(NeoBeetleMetalInstance* inst);
    void  (*resize_surface)(NeoBeetleMetalInstance* inst, uint32_t width, uint32_t height);
    void  (*set_external_display_layer)(NeoBeetleMetalInstance* inst, void* ca_metal_layer);
    void  (*set_slang_hook)(NeoBeetleMetalInstance* inst, NeoBeetleMetalSlangHookFn fn, void* user_data);

    // Game lifecycle
    int  (*load_game)(NeoBeetleMetalInstance* inst, const NeoBeetleMetalLaunchConfig* cfg, char* err_buf, size_t err_cap);
    void (*unload_game)(NeoBeetleMetalInstance* inst);
    void (*reset)(NeoBeetleMetalInstance* inst);
    void (*set_paused)(NeoBeetleMetalInstance* inst, int paused);
    int  (*is_running)(NeoBeetleMetalInstance* inst);

    // Live configuration update
    void (*update_graphics_config)(NeoBeetleMetalInstance* inst, const NeoBeetleMetalGraphicsConfig* cfg);
    void (*reload_hd_textures)(NeoBeetleMetalInstance* inst);

    // Input & Rumble
    void (*set_controller_type)(NeoBeetleMetalInstance* inst, uint32_t port, uint32_t controller_type);
    void (*set_pad_state)(NeoBeetleMetalInstance* inst, uint32_t port, uint32_t buttons,
                          float lx, float ly, float rx, float ry);
    void (*set_rumble_callback)(NeoBeetleMetalInstance* inst, NeoBeetleMetalRumbleFn fn, void* user_data);

    // Audio control
    void (*set_audio_muted)(NeoBeetleMetalInstance* inst, int muted);
    void (*set_audio_volume)(NeoBeetleMetalInstance* inst, float volume);

    // Savestates & Memory Cards (100% Beetle PSX HW/SW compatible binary format)
    int    (*save_state_file)(NeoBeetleMetalInstance* inst, const char* path);
    int    (*load_state_file)(NeoBeetleMetalInstance* inst, const char* path);
    size_t (*serialize_size)(NeoBeetleMetalInstance* inst);
    int    (*serialize)(NeoBeetleMetalInstance* inst, void* data, size_t size);
    int    (*unserialize)(NeoBeetleMetalInstance* inst, const void* data, size_t size);
    void   (*flush_memcards)(NeoBeetleMetalInstance* inst);

    // Multi-disc (M3U) control
    uint32_t (*disc_get_count)(NeoBeetleMetalInstance* inst);
    uint32_t (*disc_get_index)(NeoBeetleMetalInstance* inst);
    int      (*disc_set_index)(NeoBeetleMetalInstance* inst, uint32_t index);
    int      (*disc_get_label)(NeoBeetleMetalInstance* inst, uint32_t index, char* buf, size_t cap);

    // Cheats & RetroAchievements memory inspection
    void  (*cheat_reset)(NeoBeetleMetalInstance* inst);
    void  (*cheat_set)(NeoBeetleMetalInstance* inst, uint32_t index, int enabled, const char* code);
    void* (*get_main_ram)(NeoBeetleMetalInstance* inst, size_t* out_size);

    // Screenshot & LiveDebug metrics
    int  (*capture_screenshot_rgba)(NeoBeetleMetalInstance* inst, uint8_t** out_rgba,
                                    uint32_t* out_w, uint32_t* out_h);
    void (*free_buffer)(void* ptr);
    void (*get_metrics)(NeoBeetleMetalInstance* inst, NeoBeetleMetalMetrics* out_metrics);
    void (*notify_memory_pressure)(NeoBeetleMetalInstance* inst, uint32_t level);

    // Controller, disc compatibility & LiveDebug host-event telemetry (ABI v1 extension)
    int  (*get_port_info)(NeoBeetleMetalInstance* inst, uint32_t port, NeoBeetleMetalPortInfo* out_info);
    int  (*get_disc_info)(NeoBeetleMetalInstance* inst, char* serial_buf, size_t serial_cap,
                          char* title_buf, size_t title_cap, uint32_t* out_compat_flags);
    void (*note_host_event)(NeoBeetleMetalInstance* inst, const char* tag, const char* detail);
} NeoBeetleMetalAPI;

typedef const NeoBeetleMetalAPI* (*NeoBeetleMetalGetAPIFn)(uint32_t abi_version);

#ifdef __cplusplus
}
#endif

#endif // REWINDBOX_BEETLE_METAL_CORE_ABI_H
