// SPDX-License-Identifier: GPL-2.0-or-later
// Versioned C boundary between RewindBox and the embedded Hinoki (Vita3K)
// PS Vita Core. The Flutter host never links Vita3K's C++ ABI or its static
// third-party libraries (SDL3, FFmpeg, MoltenVK, Boost, OpenSSL, curl, fmt,
// spdlog, dynarmic): HinokiCore.framework exports only NeoHinoki_GetAPI
// (core/exports.txt).
#pragma once
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

#define NEO_HINOKI_ABI_VERSION 1u
#define NEO_HINOKI_MINIMUM_IOS_MAJOR 18u

// jit_state() bits. Callable after dlopen, before prepare.
#define NEO_HINOKI_JIT_NEEDS_TOOL (1u << 0)
#define NEO_HINOKI_JIT_TOOL_ATTACHED (1u << 1)
#define NEO_HINOKI_JIT_CS_DEBUGGED (1u << 2)
#define NEO_HINOKI_JIT_POOL_READY (1u << 3)
#define NEO_HINOKI_JIT_REQUEST_UNANSWERED (1u << 4)

// Touch phases passed to inject_touch() (coordinates normalized to [0, 1]).
#define NEO_HINOKI_TOUCH_DOWN 0
#define NEO_HINOKI_TOUCH_MOVE 1
#define NEO_HINOKI_TOUCH_UP 2
#define NEO_HINOKI_TOUCH_CANCEL 3

// Touch ports passed to inject_touch().
#define NEO_HINOKI_TOUCH_PORT_FRONT 0
#define NEO_HINOKI_TOUCH_PORT_REAR 1

// PS Vita button bits (matches SceCtrlButtons / Vita3K SCE_CTRL_*).
#define NEO_HINOKI_BTN_SELECT   (1u << 0)
#define NEO_HINOKI_BTN_L3       (1u << 1)
#define NEO_HINOKI_BTN_R3       (1u << 2)
#define NEO_HINOKI_BTN_START    (1u << 3)
#define NEO_HINOKI_BTN_UP       (1u << 4)
#define NEO_HINOKI_BTN_RIGHT    (1u << 5)
#define NEO_HINOKI_BTN_DOWN     (1u << 6)
#define NEO_HINOKI_BTN_LEFT     (1u << 7)
#define NEO_HINOKI_BTN_L1       (1u << 8)
#define NEO_HINOKI_BTN_R1       (1u << 9)
#define NEO_HINOKI_BTN_TRIANGLE (1u << 12)
#define NEO_HINOKI_BTN_CIRCLE   (1u << 13)
#define NEO_HINOKI_BTN_CROSS    (1u << 14)
#define NEO_HINOKI_BTN_SQUARE   (1u << 15)
#define NEO_HINOKI_BTN_PS       (1u << 16)

// Events reported by the Core on any thread. `event` is one of:
// "firstFrame", "paused", "resumed", "stopped", "error".
typedef void (*NeoHinokiEvent)(void* context, uint64_t transaction,
                               const char* event, const char* message);

typedef void (*NeoHinokiProgress)(void* context, float percent);

typedef struct NeoHinokiSetting {
  const char* key;
  const char* value;
} NeoHinokiSetting;

typedef struct NeoHinokiConfiguration {
  uint32_t size;
  uint64_t transaction;
  // Documents/Hinoki/Engine (config.yml, logs, shared data).
  const char* storage_root;
  // Documents/Hinoki/Vita (ux0, vs0, sa0, ur0, savedata, license).
  const char* vita_root;
  // Library/Caches/Hinoki (shader and pipeline caches).
  const char* cache_root;
  // Optional override for static assets (data/, shaders-builtin/). NULL uses
  // HinokiCore.framework's own bundle directory.
  const char* resources_root;
  // Managed settings applied for this session only (never leaked to next game).
  const NeoHinokiSetting* settings;
  uint32_t settings_count;
  NeoHinokiEvent event;
  void* context;
} NeoHinokiConfiguration;

typedef struct NeoHinokiStats {
  uint32_t size;          // Set by caller to sizeof(NeoHinokiStats).
  uint32_t reserved;
  uint64_t guest_frames;  // Frames presented by Metal/Vulkan since boot.
  uint64_t sample_ns;     // CLOCK_UPTIME_RAW in nanoseconds.
} NeoHinokiStats;

typedef struct NeoHinokiAPI {
  uint32_t size;
  uint32_t version;
  const char* source_revision;

  // Render host layer (main thread). The host owns the UIView and passes its
  // CAMetalLayer and drawable pixel dimensions.
  int (*set_render_layer)(void* ca_metal_layer, uint32_t drawable_width,
                          uint32_t drawable_height, char* error, size_t capacity);
  void (*release_render_layer)(void);

  // Initializes EmuEnvState, paths, config, users and apps list (off main).
  int (*prepare)(const NeoHinokiConfiguration* config, uint32_t timeout_ms,
                 char* error, size_t capacity);

  // JIT status & pool preparation (Tsubomi/Hinoki universal JIT script).
  uint32_t (*jit_state)(void);
  int (*prepare_jit_pool)(char* error, size_t capacity);

  // Title lifecycle (off main).
  int (*boot_title)(const char* title_id, uint32_t timeout_ms,
                    char* error, size_t capacity);
  void (*set_paused)(int paused);
  void (*request_stop)(void);
  int (*shutdown)(uint32_t timeout_ms, char* error, size_t capacity);

  // Live input (any thread).
  void (*set_buttons)(uint32_t vita_buttons_mask);
  void (*set_axes)(float left_x, float left_y, float right_x, float right_y);
  void (*inject_touch)(int port, int phase, uint64_t finger_id, float x, float y);
  void (*set_rear_touch)(int enabled);

  // Performance overlay counters (any thread).
  int (*get_stats)(NeoHinokiStats* out);

  // Content & firmware management (off main).
  int (*firmware_installed)(void);
  int (*install_content)(const char* path, const char* zrif,
                         NeoHinokiProgress progress, void* context,
                         char* out_message, size_t capacity);
  int (*install_zrif)(const char* zrif, char* out_message, size_t capacity);
  int (*installed_apps_json)(char* out_json, size_t capacity);

  // Save states (off main, while a title runs).
  int (*save_state)(int slot, char* error, size_t capacity);
  int (*load_state)(int slot, char* error, size_t capacity);
} NeoHinokiAPI;

typedef const NeoHinokiAPI* (*NeoHinokiGetAPI)(uint32_t version);
__attribute__((visibility("default"))) const NeoHinokiAPI* NeoHinoki_GetAPI(
    uint32_t version);

#ifdef __cplusplus
}
#endif
