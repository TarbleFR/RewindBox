// Copyright 2026 RewindBox
// SPDX-License-Identifier: MIT
//
// Versioned C ABI between RewindBox's iOS host bridge (desmume_metal_internal_bridge)
// and the standalone native Apple Metal 4 Nintendo DS engine (DesmumeMetalCore.framework).
//
// Single exported symbol: `_NeoDesmumeMetal_GetAPI`
// Strictly zero OpenGL, zero Vulkan, zero MoltenVK, zero Libretro runtime dependency.

#ifndef NEO_DESMUME_METAL_CORE_ABI_H
#define NEO_DESMUME_METAL_CORE_ABI_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define NEO_DESMUME_METAL_ABI_VERSION 1u
#define NEO_DESMUME_METAL_GET_API_SYMBOL "NeoDesmumeMetal_GetAPI"

// Nintendo DS digital buttons + hardware switches bitmask
typedef enum NeoNdsButtonMask {
    NEO_NDS_BTN_A      = (1u << 0),
    NEO_NDS_BTN_B      = (1u << 1),
    NEO_NDS_BTN_X      = (1u << 2),
    NEO_NDS_BTN_Y      = (1u << 3),
    NEO_NDS_BTN_UP     = (1u << 4),
    NEO_NDS_BTN_DOWN   = (1u << 5),
    NEO_NDS_BTN_LEFT   = (1u << 6),
    NEO_NDS_BTN_RIGHT  = (1u << 7),
    NEO_NDS_BTN_L      = (1u << 8),
    NEO_NDS_BTN_R      = (1u << 9),
    NEO_NDS_BTN_START  = (1u << 10),
    NEO_NDS_BTN_SELECT = (1u << 11),
    NEO_NDS_BTN_LID    = (1u << 12),
    NEO_NDS_BTN_MIC    = (1u << 13),
} NeoNdsButtonMask;

// 3D renderer mode
typedef enum NeoDesmumeMetalRendererMode {
    NEO_NDS_RENDERER_METAL_HW = 0,     // Native Apple Metal 4 Hardware 3D (Metal 3 fallback)
    NEO_NDS_RENDERER_SOFTWARE_REF = 1, // DeSmuME SoftRasterizer reference (A/B)
} NeoDesmumeMetalRendererMode;

// Dual-screen layout mode
typedef enum NeoDesmumeMetalLayoutMode {
    NEO_NDS_LAYOUT_AUTO         = 0, // Portrait: Stacked; Landscape: Side-by-Side
    NEO_NDS_LAYOUT_STACKED      = 1, // Top over Bottom
    NEO_NDS_LAYOUT_SIDE_BY_SIDE = 2, // Left / Right
    NEO_NDS_LAYOUT_LARGE_TOP    = 3, // Hybrid: Large primary + smaller secondary
    NEO_NDS_LAYOUT_TOP_ONLY     = 4, // Top screen only
    NEO_NDS_LAYOUT_BOTTOM_ONLY  = 5, // Bottom screen only
    NEO_NDS_LAYOUT_BOOK_LEFT    = 6, // Vertical Book Mode (90 deg CCW: Top on left, Bottom on right)
    NEO_NDS_LAYOUT_BOOK_RIGHT   = 7, // Vertical Book Mode (90 deg CW: Bottom on left, Top on right)
} NeoDesmumeMetalLayoutMode;

// Presentation post-filter mode
typedef enum NeoDesmumeMetalPostFilter {
    NEO_NDS_POST_NEAREST   = 0, // Crisp pixel-accurate nearest
    NEO_NDS_POST_BILINEAR  = 1, // Smooth bilinear
    NEO_NDS_POST_LCD_GRID  = 2, // Subtle Nintendo DS LCD subpixel grid
    NEO_NDS_POST_CAS       = 3, // Contrast Adaptive Sharpening
    NEO_NDS_POST_2D_SHARP  = 4, // Anti-shimmer Sharp Bilinear on 2D layers (3D stays native high-res)
    NEO_NDS_POST_2D_XBRZ     = 5, // Edge-directed xBRZ smoothing on 2D layers only (3D stays native high-res)
    NEO_NDS_POST_HD_SMOOTH   = 6, // HD Smooth: anti-pixel smooth 2D text/HUD + edge-preserving 3D pixel softening
    NEO_NDS_POST_SMOOTH_TEXT = 7, // Anti-pixel smooth 2D text/sprites only (3D stays crisp bilinear)
} NeoDesmumeMetalPostFilter;

// Frame Interpolation mode (opt-in, iOS 26+ MetalFX Frame Interpolator)
typedef enum NeoDesmumeMetalFrameInterpMode {
    NEO_NDS_FI_OFF        = 0, // Disabled (default)
    NEO_NDS_FI_METALFX    = 1, // Apple MetalFX Frame Interpolation (MTL4FXFrameInterpolator / MTLFXFrameInterpolator)
} NeoDesmumeMetalFrameInterpMode;

// RewindBox per-game-type visual theme for lighting & shadows
typedef enum NeoDesmumeMetalVisualTheme {
    NEO_NDS_THEME_AUTO          = 0, // Auto-detect from DS ROM header/title
    NEO_NDS_THEME_RACING_ARCADE = 1, // Racing & Arcade (crisp bright shadows, vibrant vehicles)
    NEO_NDS_THEME_COZY_PASTEL   = 2, // Cozy & Pastel (soft elongated natural shadows)
    NEO_NDS_THEME_ADVENTURE_3D  = 3, // 3D Adventure & Action (balanced fallback)
    NEO_NDS_THEME_RPG_DARK      = 4, // RPG & Dark Worlds (readable dark areas)
    NEO_NDS_THEME_2D_HYBRID     = 5, // 2D & Hybrid (zero synthetic 3D shadows)
} NeoDesmumeMetalVisualTheme;

// CPU execution engine preference
typedef enum NeoDesmumeMetalCpuMode {
    NEO_NDS_CPU_AUTO        = 0, // AArch64 JIT when arena is ready, else Cached Interpreter
    NEO_NDS_CPU_JIT_EXACT   = 1, // AArch64 JIT (jit_exact) when available
    NEO_NDS_CPU_CACHED      = 2, // Cached interpreter (no executable memory required)
    NEO_NDS_CPU_INTERPRETER = 3, // Pure interpreter (maximum accuracy)
} NeoDesmumeMetalCpuMode;

// Dual-mapped 64 MiB W^X JIT interface provided by the iOS host (via LibretroJITHelper.appex)
typedef struct NeoDesmumeMetalJitV1 {
    uint32_t version;
    uint32_t structBytes;
    uint64_t capacity;
    uint64_t pageBytes;
    uint64_t (*available)(void);
    int (*allocate)(uint64_t bytes, uint64_t* rxOut, uint64_t* rwOut);
    void (*flush)(uint64_t rxAddr, uint64_t bytes);
} NeoDesmumeMetalJitV1;

// Graphics, upscaling, MetalFX Spatial, Metal Frame Interpolation & CPU config
typedef struct NeoDesmumeMetalGraphicsConfig {
    uint32_t structSize;           // Must equal sizeof(NeoDesmumeMetalGraphicsConfig)
    uint32_t rendererMode;         // NeoDesmumeMetalRendererMode (0=Metal 4 HW, 1=Software Ref)
    uint32_t resolutionScale;      // 1..10 (default 4 -> 1024x768 per screen)
    uint32_t layoutMode;           // NeoDesmumeMetalLayoutMode
    uint32_t swapScreens;          // 0=normal, 1=swap top & bottom
    uint32_t screenGap;            // 0..96 virtual DS pixels between screens
    uint32_t textureSmoothing;     // 0=nearest 3D texels, 1=bilinear 3D textures
    uint32_t edgeMarking;          // 0=off, 1=DS hardware edge marking
    uint32_t fogEnabled;           // 0=off, 1=DS hardware distance fog
    uint32_t textureScaling;       // 1, 2, or 4 (xBRZ texture upscale in texCache)
    uint32_t postFilter;           // NeoDesmumeMetalPostFilter
    float sharpness;               // 0.0 .. 1.0 (CAS / LCD intensity)
    uint32_t metalfxSpatial;       // 0=off, 1=Apple MetalFX Spatial Upscaling (MTL4FX / MTLFX)
    uint32_t frameInterpMode;      // NeoDesmumeMetalFrameInterpMode (0=off, 1=MetalFX FI)
    uint32_t frameInterpTargetHz;  // 60 or 120 (ProMotion)
    float saturation;              // 0.0 .. 2.0 (default 1.0)
    float brightness;              // -0.5 .. 0.5 (default 0.0)
    float contrast;                // 0.5 .. 2.0 (default 1.0)
    float gamma;                   // 0.5 .. 2.2 (default 1.0)
    uint32_t cpuMode;              // NeoDesmumeMetalCpuMode
    uint32_t jitBlockSize;         // 1..100 (default 100)
    uint32_t useExternalBios;      // 0=built-in HLE firmware, 1=bios7/bios9/firmware.bin
    uint32_t firmwareLanguage;     // 0=JP, 1=EN, 2=FR, 3=DE, 4=IT, 5=ES
    uint32_t fastForward;          // 0=1x paced (59.8261 Hz), 1=uncapped fast-forward
    uint32_t showHud;              // Host HUD flag mirror
} NeoDesmumeMetalGraphicsConfig;

// Session paths & launch options
typedef struct NeoDesmumeMetalCreateParams {
    uint32_t structSize;           // Must equal sizeof(NeoDesmumeMetalCreateParams)
    const char* romPath;           // Path to .nds/.ids/.bin file
    const char* systemDir;         // Documents/Libretro/System (bios7.bin, bios9.bin, firmware.bin)
    const char* savesDir;          // Documents/Libretro/Saves (shared .dsv/.sav with DeSmuME Libretro)
    const char* statesDir;         // Documents/Libretro/States/DeSmuME (shared savestates)
    const char* cacheDir;          // Binary shader archive cache directory
    const char* logPath;           // LiveDebug / diagnostics session.log path
    const char* sessionId;         // Session ID token for logs
    const char* nickname;          // DS firmware nickname (optional)
    NeoDesmumeMetalGraphicsConfig graphics;
} NeoDesmumeMetalCreateParams;

// Hardware capability probe (queryable before booting a game)
typedef struct NeoDesmumeMetalCapabilities {
    uint32_t structSize;
    uint32_t abiVersion;
    uint32_t metal4Supported;
    uint32_t metalfxSpatialSupported;
    uint32_t metalfxFiSupported;
    uint32_t maxTextureSize;
    char metalDeviceName[64];
    char sourceRevision[48];
} NeoDesmumeMetalCapabilities;

// Truthful real-time runtime telemetry (separating native, presented, duplicated, interpolated FPS)
typedef struct NeoDesmumeMetalStats {
    uint32_t structSize;
    double nativeFps;
    double presentedFps;
    double duplicatedFps;
    double interpolatedFps;
    double cpuFrameMs;
    double gpuFrameMs;
    double p95FrameMs;
    uint32_t internalWidth;
    uint32_t internalHeight;
    uint32_t outputWidth;
    uint32_t outputHeight;
    uint32_t metal4Active;
    uint32_t metalfxSpatialActive;
    uint32_t fiActive;
    uint32_t jitActive;
    uint32_t jitMode;              // 0=interpreter, 1=cached, 2=jit_arm64
    uint32_t rendererMode;         // 0=Metal 4 HW, 1=Software Ref
    uint32_t polyCount;
    uint32_t totalFrames;
    char cpuEngineTag[24];
    char rendererTag[24];
    char fiStatus[64];
    char gpuDeviceName[64];
    double presentGpuMs;           // Constant-work Compose/Present GPU pass (ms) for DVFS @max; <=0 if unavailable
} NeoDesmumeMetalStats;

// 3D & 2D texture remastering filter mode (ABI numeric values preserved; 0/1 redirect to Anime4K HD)
typedef enum NeoDesmumeMetalTextureFilterMode {
    NEO_NDS_TEX_FILTER_AUTO               = 0, // Legacy alias -> Anime4K HD
    NEO_NDS_TEX_FILTER_REDS_REMASTER      = 1, // Legacy alias -> Anime4K HD (reDS Remaster removed)
    NEO_NDS_TEX_FILTER_ANIME4K_HD         = 2, // Anime4K HD (crisp inked lineart, cel-shaded fills, remake portraits/sprites)
    NEO_NDS_TEX_FILTER_NATIVE             = 3, // Natif (original pixel-art without filtering)
    NEO_NDS_TEX_FILTER_XBRZ               = 0, // Legacy alias
    NEO_NDS_TEX_FILTER_KUWAHARA_DIR_CUBIC = 1, // Legacy alias
} NeoDesmumeMetalTextureFilterMode;

// Screen-space ambient occlusion mode (per-game configurable)
typedef enum NeoDesmumeMetalAoMode {
    NEO_NDS_AO_OFF  = 0, // Disabled (fastest, depth stays TBDR Memoryless)
    NEO_NDS_AO_SSAO = 1, // Fast single-ring 4-tap SSAO
    NEO_NDS_AO_MXAO = 2, // Rich dual-ring 8-tap multi-scale MXAO
} NeoDesmumeMetalAoMode;

// Per-game Lighting & Texture Filter configuration (optional trailing ABI entrypoint)
typedef struct NeoDesmumeMetalLightingConfig {
    uint32_t structSize;        // Must equal sizeof(NeoDesmumeMetalLightingConfig)
    uint32_t aoMode;            // NeoDesmumeMetalAoMode (0=Off, 1=SSAO, 2=MXAO)
    float    aoDistance;        // 0.4 .. 3.0 (default 1.2)
    uint32_t smoothedModels;    // 0=off, 1=crease-aware smooth vertex normals
    uint32_t billboardModels;   // 0=off, 1=volumetric 3D shading/shadows for cutout billboards
    uint32_t sunShadows;        // 0=off, 1=true 3D Sun Shadow Map
    uint32_t rimLight;          // 0=off, 1=subtle Fresnel edge rim light
    uint32_t textureFilterMode; // NeoDesmumeMetalTextureFilterMode (2=Anime4K HD, 3=Native)
} NeoDesmumeMetalLightingConfig;

typedef struct NeoDesmumeMetalAPI {
    uint32_t version;
    uint32_t size;

    // Optional: install dual-mapped 64 MiB W^X JIT arena before create/boot
    int (*install_jit)(const NeoDesmumeMetalJitV1* jit);

    // Query Metal 4 / MetalFX Spatial / MetalFX Frame Interpolation capabilities
    int (*probe_capabilities)(NeoDesmumeMetalCapabilities* outCaps);

    // Core session lifecycle
    int (*create)(const NeoDesmumeMetalCreateParams* params, char* errBuf, size_t errCap);
    void (*destroy)(void);
    int (*boot)(char* errBuf, size_t errCap);
    void (*request_stop)(void);
    int (*shutdown)(uint32_t timeoutMs, char* errBuf, size_t errCap);
    void (*set_paused)(int paused);
    void (*reset)(void);

    // Rendering surface (UIView* backed by CAMetalLayer, bridged as void*)
    void* (*get_render_view)(void);
    void (*release_render_view)(void);
    void (*resize)(uint32_t pixelWidth, uint32_t pixelHeight, int isPortrait);
    void (*set_external_layer)(void* caMetalLayer);

    // Live graphics / MetalFX / Frame Interpolation updates (safe during gameplay)
    void (*apply_graphics_config)(const NeoDesmumeMetalGraphicsConfig* cfg);

    // Input (buttons + direct touch-view mapping + raw DS 0..255x0..191 touch + lid/mic)
    void (*set_buttons)(uint32_t buttonMask);
    void (*set_touch_view_point)(float viewX, float viewY, float viewW, float viewH, int pressed);
    void (*set_touch_raw)(uint16_t dsX, uint16_t dsY, int pressed);
    void (*set_lid_closed)(int closed);
    void (*set_mic_pressed)(int pressed);

    // Savestates & battery saves (canonical DeSmuME .dsv / .sav format)
    int (*save_state)(const char* path, char* errBuf, size_t errCap);
    int (*load_state)(const char* path, char* errBuf, size_t errCap);
    void (*flush_saves)(void);

    // Audio controls
    void (*set_audio_muted)(int muted);
    void (*set_audio_volume)(float volume);

    // Cheats (Action Replay)
    void (*clear_cheats)(void);
    int (*add_ar_cheat)(const char* code, const char* description);

    // RetroAchievements / memory inspection (DS Main RAM: 4 MiB or 16 MiB DSi)
    void* (*get_main_ram)(size_t* outBytes);

    // Screenshots & RewindTranslation OCR capture (caller frees *outRgba via free_buffer)
    int (*capture_frame_rgba)(uint8_t** outRgba, uint32_t* outWidth, uint32_t* outHeight);
    void (*free_buffer)(void* ptr);

    // Telemetry & OS lifecycle
    void (*get_stats)(NeoDesmumeMetalStats* outStats);
    void (*notify_memory_pressure)(int level);

    // Optional custom normalized dual-screen placement (0..1 within renderView,
    // top-left origin) for custom Delta/Manic skins. enabled=0 restores layoutMode.
    void (*set_custom_screen_rects)(int enabled,
                                    float topX, float topY, float topW, float topH,
                                    float botX, float botY, float botW, float botH);

    // Optional real iPhone microphone mode (0=InternalNoise hotkey, 1=Real iPhone mic + hotkey backup).
    void (*set_mic_mode)(int mode);

    // Optional hardware 3D MSAA sample count (1=Off, 2=2x MSAA, 4=4x MSAA, TBDR Memoryless).
    void (*set_msaa_samples)(uint32_t samples);

    // Optional real 3D soft shadows & contact occlusion (0=DS Native, 1=Subtle GTAO + Soft Penumbra, 2=Rich).
    void (*set_shadow_mode)(uint32_t mode);

    // Optional 3-pass Metal 4 SMAA 1x anti-aliasing on 3D output (0=Off, 1=Medium, 2=High).
    void (*set_smaa_preset)(uint32_t preset);

    // Optional per-game-type visual theme (0=Auto, 1=Racing, 2=Cozy, 3=Adventure, 4=RPG, 5=2D/Hybrid).
    void (*set_visual_theme)(uint32_t theme);

    // Returns the resolved effective visual theme (1..5) for the active ROM.
    uint32_t (*get_resolved_visual_theme)(void);

    // Optional independent per-game Lighting & Texture Filter configuration.
    void (*set_lighting_config)(const NeoDesmumeMetalLightingConfig* cfg);
} NeoDesmumeMetalAPI;

typedef const NeoDesmumeMetalAPI* (*NeoDesmumeMetalGetAPIFn)(uint32_t requestedVersion);

#ifdef __cplusplus
}
#endif

#endif // NEO_DESMUME_METAL_CORE_ABI_H
