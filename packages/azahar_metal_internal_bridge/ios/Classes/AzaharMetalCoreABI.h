/*
 * Versioned C ABI between RewindBox's Flutter/iOS bridge and AzaharMetalCore.framework
 * (RewindBox's standalone native Apple Metal Nintendo 3DS engine).
 *
 * Only `NeoAzaharMetal_GetAPI` is exported by AzaharMetalCore.framework so all Azahar,
 * Boost, Dynarmic, Oaknut, Crypto++, Teakra and FAAD2 symbols stay hidden from other engines.
 *
 * License: MIT (this ABI header only) so host bridge and GPLv3+ core can both include it cleanly.
 */
#ifndef REWINDBOX_AZAHAR_METAL_CORE_ABI_H
#define REWINDBOX_AZAHAR_METAL_CORE_ABI_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define NEO_AZAHAR_METAL_ABI_VERSION 1u
#define NEO_AZAHAR_METAL_GET_API_SYMBOL "NeoAzaharMetal_GetAPI"

/* Dual-mapped W^X JIT arena provided by the host when StikJIT is active (iOS 18-26). */
typedef struct NeoAzaharMetalJitV1 {
  uint32_t version;     /* 1 */
  uint32_t struct_bytes;/* sizeof(NeoAzaharMetalJitV1) */
  uint64_t page_bytes;  /* 16384 on arm64 iOS */
  uint64_t capacity;    /* arena bytes prepared for this session */
  int (*allocate)(uint64_t bytes, uint64_t* rx, uint64_t* rw);
  void (*flush)(uint64_t rx, uint64_t bytes);
  uint64_t (*available)(void);
} NeoAzaharMetalJitV1;

/* 3DS button bitmask matching Azahar/Citra standard pad mapping */
enum NeoAzaharMetalButtonBits {
  NEO_N3DS_BTN_A       = 1u << 0,
  NEO_N3DS_BTN_B       = 1u << 1,
  NEO_N3DS_BTN_X       = 1u << 2,
  NEO_N3DS_BTN_Y       = 1u << 3,
  NEO_N3DS_BTN_UP      = 1u << 4,
  NEO_N3DS_BTN_DOWN    = 1u << 5,
  NEO_N3DS_BTN_LEFT    = 1u << 6,
  NEO_N3DS_BTN_RIGHT   = 1u << 7,
  NEO_N3DS_BTN_L       = 1u << 8,
  NEO_N3DS_BTN_R       = 1u << 9,
  NEO_N3DS_BTN_START   = 1u << 10,
  NEO_N3DS_BTN_SELECT  = 1u << 11,
  NEO_N3DS_BTN_ZL      = 1u << 12,
  NEO_N3DS_BTN_ZR      = 1u << 13,
  NEO_N3DS_BTN_HOME    = 1u << 14,
};

/* Screen layout presets */
enum NeoAzaharMetalLayoutMode {
  NEO_N3DS_LAYOUT_DEFAULT       = 0, /* Auto portrait stacked / landscape large-top */
  NEO_N3DS_LAYOUT_LARGE_TOP     = 1,
  NEO_N3DS_LAYOUT_SIDE_BY_SIDE  = 2,
  NEO_N3DS_LAYOUT_SINGLE_TOP    = 3,
  NEO_N3DS_LAYOUT_SINGLE_BOTTOM = 4,
};

/* MetalFX Frame Interpolation modes */
enum NeoAzaharMetalFrameInterpMode {
  NEO_N3DS_FI_OFF     = 0, /* Disabled (default, zero allocs) */
  NEO_N3DS_FI_METALFX = 1, /* Apple MetalFX Frame Interpolation (iOS 26+) */
};

/* Async events emitted by the Core on any thread: "firstFrame", "paused", "resumed", "stopped", "error". */
typedef void (*NeoAzaharMetalEventFn)(void* context, uint64_t transaction,
                                      const char* event, const char* detail);

typedef struct NeoAzaharMetalConfig {
  uint32_t size;              /* sizeof(NeoAzaharMetalConfig) */
  uint32_t reserved;
  uint64_t transaction;
  const char* user_dir;       /* Shared 3DS user root (Documents/Libretro/Saves/Azahar/Azahar) */
  const char* cache_dir;      /* Shader & MTLBinaryArchive root (Library/Caches/AzaharMetal) */
  const char* states_dir;     /* Native save states root */
  const char* log_path;       /* LiveDebug log file path (Documents/Diagnostics/Nintendo3DS/AzaharMetal/session.log) */
  uint32_t resolution_scale;  /* 1..10 (10x native target!) */
  uint32_t layout_mode;       /* NeoAzaharMetalLayoutMode */
  int32_t language;           /* 3DS system language index (0..11, -1 = keep/auto) */
  uint32_t frame_limit_pct;   /* 100 = 100% native speed, 0 = unthrottled */
  uint8_t use_cpu_jit;        /* 1 = Dynarmic when JIT arena installed, 0 = interpreter */
  uint8_t use_shader_jit;     /* 1 = AArch64 shader JIT when JIT arena installed */
  uint8_t use_fastinterp;     /* 1 = FastInterp ARM64 interpreter when non-JIT */
  uint8_t async_shaders;      /* 1 = background MSL/PSO compilation with zero-stutter fallback */
  uint8_t memoryless_depth;   /* 1 = MTLStorageModeMemoryless transient depth/stencil on Apple GPU */
  uint8_t bicubic_present;    /* 1 = bicubic presentation filter */
  uint8_t is_new_3ds;         /* 1 = New 3DS mode (4 cores), 0 = Old 3DS (2 cores) */
  uint8_t swap_screens;       /* 1 = swap top/bottom */
  NeoAzaharMetalEventFn event;
  void* context;
  /* Extended preserved 3DS settings (present when size >= sizeof(NeoAzaharMetalConfig)) */
  int32_t region_value;       /* -1 = Auto, 0=JPN, 1=USA, 2=EUR, 3=AUS, 4=CHN, 5=KOR, 6=TWN */
  uint32_t cpu_clock_pct;     /* 100 = native 3DS clock (5..400, 0 -> 100) */
  uint8_t shaders_accurate_mul;/* 1 = accurate PICA mul (default), 0 = fast */
  uint8_t custom_textures;    /* 1 = load custom textures */
  uint8_t metalfx_spatial;    /* 1 = MetalFX Spatial upscaling enabled (default) */
  uint8_t frame_interp_mode;  /* NeoAzaharMetalFrameInterpMode (0 = Off default) */
  uint16_t pad_fi;
  uint32_t frame_interp_target_hz; /* 120 (ProMotion) or 60 (30->60 FPS games) */
  uint32_t max_display_hz;    /* Host screen maximumFramesPerSecond */
} NeoAzaharMetalConfig;

/* Real measured hardware & emulation telemetry for HUD and LiveDebug comparison. */
enum NeoAzaharMetalStatFlags {
  NEO_N3DS_STAT_DYNARMIC_ACTIVE      = 1u << 0, /* Dynarmic CPU JIT verified allocated & active */
  NEO_N3DS_STAT_MEMORYLESS_DEPTH     = 1u << 1, /* MTLStorageModeMemoryless depth active */
  NEO_N3DS_STAT_FASTINTERP_ACTIVE    = 1u << 2, /* FastInterp ARM64 CPU active */
  NEO_N3DS_STAT_SHADER_JIT_ACTIVE    = 1u << 3, /* PICA ARM64 Shader JIT active */
  NEO_N3DS_STAT_DYNARMIC_FLUSHED     = 1u << 4, /* Dynarmic icache flush observed (blocks emitted) */
  NEO_N3DS_STAT_NEW_3DS              = 1u << 5, /* New 3DS 4-core model active */
  NEO_N3DS_STAT_SHADERS_ACCURATE_MUL = 1u << 6, /* shaders_accurate_mul enabled */
  NEO_N3DS_STAT_METAL4_ACTIVE            = 1u << 7,  /* Apple Metal 4 native pipeline active (iOS 26+) */
  NEO_N3DS_STAT_METALFX_SPATIAL_SUPPORTED = 1u << 8, /* MetalFX Spatial supported on this GPU */
  NEO_N3DS_STAT_METALFX_SPATIAL_ACTIVE    = 1u << 9, /* MetalFX Spatial upscaling active this frame */
  NEO_N3DS_STAT_FI_SUPPORTED              = 1u << 10,/* MetalFX Frame Interpolation supported (iOS 26+) */
  NEO_N3DS_STAT_FI_ACTIVE                 = 1u << 11,/* MetalFX Frame Interpolation emitting mid frames */
};

typedef struct NeoAzaharMetalStats {
  uint32_t size; /* sizeof(NeoAzaharMetalStats) */
  uint32_t resolution_scale;
  double native_fps;          /* Core native game FPS (GSP frame submissions / s) */
  double emu_speed_pct;       /* Core real emulation speed % (emulated time / walltime * 100) */
  double frame_p50_ms;
  double frame_p95_ms;
  double frame_p99_ms;
  double cpu_ms;
  double gpu_ms;
  double ram_mb;
  int32_t thermal_state;
  uint32_t flags;             /* NeoAzaharMetalStatFlags bitmask */
  uint64_t guest_frames;
  uint64_t presented_frames;
  uint64_t render_passes;
  uint64_t draw_calls;
  uint64_t sync_waits;
  uint64_t pso_hits;
  uint64_t pso_compiles;
  uint64_t binary_archive_hits;
  /* Extended real core & JIT counters (present when size >= sizeof(NeoAzaharMetalStats)) */
  double system_fps;          /* Core 3DS LCD VBlank rate (Hz) */
  double presented_fps;       /* Actual CAMetalLayer presented FPS */
  uint64_t duplicate_frames;
  uint64_t jit_cpu_blocks;    /* Live Dynarmic allocations inside W^X arena */
  uint64_t jit_cpu_flushes;   /* Instruction-cache flushes on Dynarmic code */
  uint64_t jit_shader_blocks; /* Live PICA shader JIT allocations inside W^X arena */
  double interpolated_fps;    /* Synthetic intermediate frames presented / s (0 when FI off) */
  double present_gpu_ms;      /* Constant-work Present/FI GPU pass (ms) for DVFS @max; <=0 if unavailable */
} NeoAzaharMetalStats;

typedef struct NeoAzaharMetalAPI {
  uint32_t size;
  uint32_t version;
  const char* source_revision;
  const char* engine_version;

  /* UIKit main-thread calls: create/release CAMetalLayer-backed render UIView */
  void* (*create_render_view)(char* error, size_t capacity);
  void (*release_render_view)(void);
  void (*set_external_layer)(void* ca_metal_layer, uint32_t width, uint32_t height);
  void (*resize)(uint32_t width, uint32_t height, uint8_t is_portrait);

  /* Optional dual-mapped JIT arena (call before boot when StikJIT prepared one) */
  int (*install_jit)(const NeoAzaharMetalJitV1* jit);

  /* Session lifecycle (blocking calls run off main thread) */
  int (*boot)(const char* rom_path, const NeoAzaharMetalConfig* cfg, char* error, size_t capacity);
  void (*set_paused)(int paused);
  void (*request_stop)(void);
  int (*shutdown)(uint32_t timeout_ms, char* error, size_t capacity);
  int (*reset)(char* error, size_t capacity);

  /* Save states */
  int (*save_state_slot)(uint32_t slot, char* error, size_t capacity);
  int (*load_state_slot)(uint32_t slot, char* error, size_t capacity);

  /* Input (lock-free, any thread) */
  void (*set_buttons)(uint32_t mask);
  void (*set_circle_pad)(float x, float y);
  void (*set_c_stick)(float x, float y);
  void (*set_touch)(float norm_x, float norm_y, int pressed);
  void (*set_touch_view_point)(float view_x, float view_y, float view_w, float view_h, int pressed);
  void (*set_motion)(float ax, float ay, float az, float gx, float gy, float gz);

  /* Live settings & memory pressure */
  void (*set_resolution_scale)(uint32_t scale);
  void (*set_layout_mode)(uint32_t layout_mode, uint8_t swap_screens);
  void (*set_frame_limit)(uint32_t pct);
  void (*handle_memory_warning)(void);

  /* Telemetry (any thread) */
  int (*get_stats)(NeoAzaharMetalStats* out);

  /* MetalFX Spatial & Frame Interpolation runtime setters (appended; check api->size) */
  void (*set_metalfx_spatial)(uint8_t enabled);
  void (*set_frame_interp)(uint32_t mode, uint32_t target_hz, uint32_t max_display_hz);

  /* Live 3DS Gateway cheat file reload (<user_dir>/cheats/<TITLEID>.txt; check api->size) */
  int (*reload_cheats)(char* error, size_t capacity);

  /* Live HD custom textures toggle/load and custom skin screen layout (check api->size) */
  void (*set_custom_textures)(uint8_t enabled);
  void (*set_custom_layout)(uint32_t top_x, uint32_t top_y, uint32_t top_w, uint32_t top_h,
                            uint32_t bot_x, uint32_t bot_y, uint32_t bot_w, uint32_t bot_h,
                            uint8_t enabled);
} NeoAzaharMetalAPI;

typedef const NeoAzaharMetalAPI* (*NeoAzaharMetalGetAPIFn)(uint32_t version);
__attribute__((visibility("default"))) const NeoAzaharMetalAPI* NeoAzaharMetal_GetAPI(
    uint32_t version);

#ifdef __cplusplus
}
#endif

#endif /* REWINDBOX_AZAHAR_METAL_CORE_ABI_H */
