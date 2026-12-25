// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Standalone iOS arm64 Native Apple Metal PlayStation Core (BeetleMetalCore.framework).
// Exposes ONLY `_NeoBeetleMetal_GetAPI` (BeetleMetalCoreABI.h).
// Zero Vulkan, zero MoltenVK, zero OpenGL, zero Libretro runtime dependency.
// Preserves Lightrec ARM64 16 MiB RW/RX JIT, SMC fix, interpreter fallback,
// CPU/GTE/SPU Lot 30 optimizations, PGXP, M3U multidisc, memcards, savestates,
// cheats, RetroAchievements RAM, and Beetle rhi_tt.c HD textures.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <UIKit/UIKit.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <mach/mach_time.h>
#include <memory>
#include <mutex>
#include <pthread.h>
#include <pthread/qos.h>
#include <string>
#include <sys/time.h>
#include <thread>
#include <unordered_map>
#include <vector>
#include <zlib.h>

#include "BeetleMetalCoreABI.h"
#include "audio/core_audio_sink.h"
#include "rhi_metal/rhi_lib_metal.h"

extern "C" {
#include "libretro.h"
#include "rewindbox/RewindBoxLibretroJit.h"
int rewindbox_libretro_jit_install(const RewindBoxLibretroJitV1* jit);
int beetle_metal_cpu_is_lightrec_executing(void);
int beetle_metal_cpu_get_jit_status(void);
void beetle_metal_cpu_take_phase_stats(
    uint64_t* out_lightrec_ns, uint64_t* out_interp_ns,
    uint32_t* out_lightrec_calls, uint32_t* out_interp_calls,
    uint32_t* out_interp_fallbacks);
void beetle_metal_cdc_take_phase_stats(uint64_t* out_cd_read_ns, uint32_t* out_cd_sectors);
/* TEMP PROBE Seg51 - remove after next capture */
void beetle_metal_cpu_take_lr_probe(
    uint64_t* out_exec_ns, uint64_t* out_ev_ns, uint32_t* out_exec_calls,
    uint32_t* out_dma_inv_cnt, uint64_t* out_dma_inv_bytes,
    uint32_t* out_pgxp_modes, uint32_t* out_inv_mode);
void beetle_metal_lightrec_take_probe(
    uint64_t* out_code_inv_ns, uint32_t* out_code_inv_cnt, uint64_t* out_code_inv_bytes,
    uint64_t* out_first_pass_ns, uint32_t* out_first_pass_cnt,
    uint32_t* out_precompile_cnt, uint32_t* out_emit_cnt, uint64_t* out_emit_bytes,
    uint64_t* out_worker_compile_ns, uint32_t* out_install_cnt,
    uint32_t* out_rw_cnt, uint32_t* out_rw_tag_cnt,
    uint32_t* out_spgp_slow_cnt, uint32_t* out_inv_all_cnt);
void beetle_metal_frontio_set_port_analog_mode(unsigned port, int mode);
int  beetle_metal_frontio_is_port_digital(unsigned port);
void beetle_metal_frontio_get_port_telemetry(
    unsigned port, uint32_t* out_polls, uint32_t* out_errors,
    uint8_t* out_reply_id, uint8_t* out_analog_active, uint8_t* out_config_mode);
void beetle_metal_input_set_compat_override(unsigned port, int respect_db);
void beetle_metal_input_get_port_state(
    unsigned port, uint32_t* out_requested, uint32_t* out_effective,
    uint32_t* out_compat_mask, uint8_t* out_respect_db);
int  beetle_metal_get_disc_info(
    char* serial_buf, size_t serial_cap,
    char* title_buf, size_t title_cap,
    uint32_t* out_compat_flags);
}

#ifndef NEO_BEETLE_METAL_SOURCE_REVISION
#define NEO_BEETLE_METAL_SOURCE_REVISION "10e4b0c6ceae20daa65ddf436a4445dddd0982d2"
#endif

// ============================================================================
// UIView backed by CAMetalLayer (owned by Core until release_render_view)
// ============================================================================

@interface BeetleMetalCoreRenderView : UIView
@property(nonatomic, copy) void (^onResize)(uint32_t width, uint32_t height);
@end

@implementation BeetleMetalCoreRenderView

+ (Class)layerClass {
    return [CAMetalLayer class];
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.opaque = YES;
        self.backgroundColor = [UIColor blackColor];
        self.contentScaleFactor = [UIScreen mainScreen].nativeScale;
        self.autoresizingMask =
            UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        CAMetalLayer* ml = (CAMetalLayer*)self.layer;
        ml.contentsScale = self.contentScaleFactor;
        ml.pixelFormat = MTLPixelFormatBGRA8Unorm;
        ml.maximumDrawableCount = 3;
        ml.framebufferOnly = YES;
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    const CGFloat scale =
        self.window ? self.window.screen.nativeScale : [UIScreen mainScreen].nativeScale;
    self.contentScaleFactor = scale;
    CAMetalLayer* ml = (CAMetalLayer*)self.layer;
    ml.contentsScale = scale;
    const uint32_t w = static_cast<uint32_t>(std::max(1.0, self.bounds.size.width * scale));
    const uint32_t h = static_cast<uint32_t>(std::max(1.0, self.bounds.size.height * scale));
    ml.drawableSize = CGSizeMake(w, h);
    if (self.onResize) {
        self.onResize(w, h);
    }
}

@end

// ============================================================================
// Internal Core Instance & Libretro Static Adapter (Zero External Dependency)
// ============================================================================

struct NeoBeetleMetalInstance {
    BeetleMetalCoreRenderView* renderView = nil;
    BeetleMetal::CoreAudioSink audioSink;

    std::string romPath;
    std::string systemDir;
    std::string savesDir;
    std::string statesDir;
    std::string cacheDir;
    std::string logPath;
    std::string sessionId;
    std::string discSerial;
    std::string discTitle;
    uint32_t discCompatFlags = 0;
    std::string saveRamPath;
    std::string rtcPath;
    std::vector<uint8_t> lastFlushedSram;
    std::mutex logMutex;
    FILE* logFile = nullptr;

    NeoBeetleMetalGraphicsConfig graphics{};
    std::atomic<uint8_t> leftStickToDpadMode{0}; // 0=Auto (digital), 1=Always, 2=Off
    std::mutex varMutex;
    std::unordered_map<std::string, std::string> optionStrings;
    std::atomic<bool> varsDirty{false};

    // Emulation thread lifecycle
    std::thread emuThread;
    std::atomic<bool> running{false};
    std::atomic<bool> stopRequested{false};
    std::atomic<bool> paused{false};
    std::mutex coreMutex; // Protects savestate/reset/disc/cheat calls vs emuThread
    std::condition_variable pauseCv;
    std::mutex pauseMutex;

    // Input state (8 ports for MultiTap support)
    struct PadState {
        std::atomic<uint32_t> buttons{0};
        std::atomic<int16_t> lx{0};
        std::atomic<int16_t> ly{0};
        std::atomic<int16_t> rx{0};
        std::atomic<int16_t> ry{0};
        std::atomic<uint32_t> deviceType{NEO_PS1_CTRL_AUTO};
        std::atomic<uint32_t> hostUpdates{0};
        std::atomic<uint32_t> coreReads{0};
        std::atomic<bool> firstHostPressLogged{false};
        uint8_t lastLoggedReplyId = 0;
        uint32_t lastLoggedPolls = 0;
    };
    PadState pads[8];

    // Rumble & Disk control callbacks from Beetle
    NeoBeetleMetalRumbleFn rumbleFn = nullptr;
    void* rumbleUserData = nullptr;
    struct retro_disk_control_callback diskCb{};
    struct retro_disk_control_ext_callback diskExtCb{};
    bool hasDiskExt = false;
    bool hasDisk = false;

    bool gameLoaded = false;
    bool retroInited = false;
    bool jitRequested = false;
    std::atomic<bool> jitActive{false};
    std::atomic<int> jitStatus{0}; // 0=interp, 1=warming, 2=lightrec_arm64
    std::atomic<double> targetFps{59.94};
};

namespace {

static NeoBeetleMetalInstance* gActive = nullptr;

// Dual-mapped 16 MiB RW/RX JIT adapter bridging NeoBeetleMetalJitV1 -> RewindBoxLibretroJitV1
static NeoBeetleMetalJitV1 gHostJit{};
static RewindBoxLibretroJitV1 gLibretroJitAdapter{};
static std::atomic<bool> gJitInstalled{false};

static uint64_t JitAdapterAvailable(void) {
    return gHostJit.available ? gHostJit.available() : 0;
}

static int JitAdapterAllocate(uint64_t bytes, uint64_t* rx, uint64_t* rw) {
    return gHostJit.allocate ? gHostJit.allocate(bytes, rx, rw) : -1;
}

static void JitAdapterFlush(uint64_t rx, uint64_t bytes) {
    if (gHostJit.flush) gHostJit.flush(rx, bytes);
}

static void FormatUtcIso(char* buf, size_t cap) {
    if (!buf || cap == 0) return;
    struct timeval tv{};
    gettimeofday(&tv, nullptr);
    struct tm tmUtc{};
    gmtime_r(&tv.tv_sec, &tmUtc);
    std::snprintf(buf, cap, "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
                  tmUtc.tm_year + 1900, tmUtc.tm_mon + 1, tmUtc.tm_mday,
                  tmUtc.tm_hour, tmUtc.tm_min, tmUtc.tm_sec,
                  int(tv.tv_usec / 1000));
}

static void WriteSessionLogLine(NeoBeetleMetalInstance* inst, const char* fmt, ...) {
    if (!inst || !fmt) return;
    std::lock_guard<std::mutex> lk(inst->logMutex);
    if (!inst->logFile) return;
    char isoBuf[40];
    FormatUtcIso(isoBuf, sizeof(isoBuf));
    std::fprintf(inst->logFile, "%s [session=%s] ",
                 isoBuf, inst->sessionId.empty() ? "bm0" : inst->sessionId.c_str());
    va_list args;
    va_start(args, fmt);
    std::vfprintf(inst->logFile, fmt, args);
    va_end(args);
    std::fputc('\n', inst->logFile);
    std::fflush(inst->logFile);
}

static const char* RequestedCtrlTag(uint32_t mode) {
    switch (mode) {
        case NEO_PS1_CTRL_NONE:              return "none";
        case NEO_PS1_CTRL_DIGITAL:           return "digital";
        case NEO_PS1_CTRL_DUALSHOCK:         return "ds_analog";
        case NEO_PS1_CTRL_ANALOG:            return "analog";
        case NEO_PS1_CTRL_NEGCON:            return "negcon";
        case NEO_PS1_CTRL_AUTO:              return "auto";
        case NEO_PS1_CTRL_DUALSHOCK_DIGITAL: return "ds_digital";
        case NEO_PS1_CTRL_ANALOG_JOYSTICK:   return "analogjoy";
        default:                             return "auto";
    }
}

static const char* EffectiveRetroDeviceTag(uint32_t dev) {
    if (dev == RETRO_DEVICE_NONE) return "none";
    if (dev == RETRO_DEVICE_JOYPAD || dev == RETRO_DEVICE_SUBCLASS(RETRO_DEVICE_JOYPAD, 0)) return "gamepad";
    if (dev == RETRO_DEVICE_SUBCLASS(RETRO_DEVICE_ANALOG, 0)) return "dualanalog";
    if (dev == RETRO_DEVICE_SUBCLASS(RETRO_DEVICE_ANALOG, 1)) return "dualshock";
    if (dev == RETRO_DEVICE_SUBCLASS(RETRO_DEVICE_ANALOG, 2)) return "analogjoy";
    if (dev == RETRO_DEVICE_SUBCLASS(RETRO_DEVICE_ANALOG, 3)) return "negcon";
    if (dev == RETRO_DEVICE_SUBCLASS(RETRO_DEVICE_ANALOG, 4)) return "negconrumble";
    return "other";
}

static void PopulateOptionsFromConfig(NeoBeetleMetalInstance* inst) {
    std::lock_guard<std::mutex> lock(inst->varMutex);
    const auto& g = inst->graphics;
    auto& m = inst->optionStrings;

    inst->leftStickToDpadMode.store(g.left_stick_to_dpad, std::memory_order_relaxed);

    const bool useMetal = (g.renderer_mode == NEO_PS1_RENDERER_METAL);
    m["beetle_psx_hw_renderer"] = useMetal ? "hardware_metal" : "software";
    m["beetle_psx_hw_renderer_software_fb"] = "disabled";

    // Internal resolution (Metal keeps CPU software VRAM at 1x via RHI_METAL in libretro.c,
    // while psx_gpu_upscale_shift_hw receives the true power-of-two tier for UV precision)
    if (g.resolution_scale_x100 >= 1600) m["beetle_psx_hw_internal_resolution"] = "16x";
    else if (g.resolution_scale_x100 >= 800) m["beetle_psx_hw_internal_resolution"] = "8x";
    else if (g.resolution_scale_x100 >= 400) m["beetle_psx_hw_internal_resolution"] = "4x";
    else if (g.resolution_scale_x100 >= 200) m["beetle_psx_hw_internal_resolution"] = "2x";
    else m["beetle_psx_hw_internal_resolution"] = "1x(native)";

    // Lightrec ARM64 JIT vs Interpreter fallback (actual execution verified at runtime!)
    const bool jitOn = inst->jitRequested && gJitInstalled.load(std::memory_order_acquire);
    m["beetle_psx_hw_cpu_dynarec"] = jitOn ? "execute" : "disabled";
    m["beetle_psx_hw_dynarec_invalidate"] = "full";
    m["beetle_psx_hw_dynarec_eventcycles"] = "128";
    m["beetle_psx_hw_dynarec_spu_samples"] = "1";
    m["beetle_psx_hw_dynarec_op_cycles"] = "2";
    m["beetle_psx_hw_dynarec_spgp_opt"] = "disabled";

    // Dithering
    if (g.dither_mode == NEO_PS1_DITHER_INTERNAL) m["beetle_psx_hw_dither_mode"] = "internal resolution";
    else if (g.dither_mode == NEO_PS1_DITHER_OFF) m["beetle_psx_hw_dither_mode"] = "disabled";
    else m["beetle_psx_hw_dither_mode"] = "1x(native)";

    // PGXP & native compatibility database
    if (g.pgxp_mode == NEO_PS1_PGXP_MEMORY_CPU) m["beetle_psx_hw_pgxp_mode"] = "memory + CPU";
    else if (g.pgxp_mode == NEO_PS1_PGXP_MEMORY) m["beetle_psx_hw_pgxp_mode"] = "memory only";
    else m["beetle_psx_hw_pgxp_mode"] = "disabled";
    m["beetle_psx_hw_pgxp_vertex"] = g.pgxp_vertex_cache ? "enabled" : "disabled";
    m["beetle_psx_hw_pgxp_texture"] = g.pgxp_perspective_tex ? "enabled" : "disabled";
    m["beetle_psx_hw_pgxp_nclip"] = "disabled";
    m["beetle_psx_hw_compatibility_settings"] = "enabled";

    // Controller compatibility: match real Sony SCPH-1200 DualShock (digital 0x41 startup,
    // automatic switch to 0x73 via 0x43/0x44 config commands); per-port manual modes override cleanly.
    // Explicitly configure analog_toggle_combo/hold so libretro.c never leaves analog_combo={0,0}
    // with hold=0 (which would toggle 0x41<->0x73 on every full button release!).
    m["beetle_psx_hw_analog_toggle"] = "enabled";
    m["beetle_psx_hw_analog_toggle_combo"] = "l1+l2+r1+r2+start+select";
    m["beetle_psx_hw_analog_toggle_hold"] = "2";
    m["beetle_psx_hw_analog_calibration"] = "disabled";

    // Widescreen, overscan, MDEC, overclock, BIOS, memcards, multitap
    m["beetle_psx_hw_widescreen_hack"] = g.widescreen_hack ? "enabled" : "disabled";
    m["beetle_psx_hw_crop_overscan"] = (g.crop_overscan == 2) ? "smart" : ((g.crop_overscan == 1) ? "static" : "disabled");
    m["beetle_psx_hw_mdec_yuv"] = g.mdec_yuv_filter ? "enabled" : "disabled";
    m["beetle_psx_hw_gte_overclock"] = g.gte_overclock ? "enabled" : "disabled";
    m["beetle_psx_hw_skip_bios"] = g.skip_bios ? "enabled" : "disabled";
    m["beetle_psx_hw_enable_memcard1"] = g.enable_memcard1 ? "enabled" : "disabled";
    m["beetle_psx_hw_enable_multitap_port1"] = g.multitap_p1 ? "enabled" : "disabled";
    m["beetle_psx_hw_enable_multitap_port2"] = g.multitap_p2 ? "enabled" : "disabled";
    // Beetle PSX expects "2x(native)", "4x", ..., "14x" (libretro.c divides by 2 -> cd_2x_speedup >= 1).
    // Passing "1x" would set cd_2x_speedup = 1 / 2 = 0 and freeze PS_CDC on 2x CD reads (ARM64 div-by-zero = 0)!
    const uint32_t cdMult = std::clamp(g.cd_speedup, 1u, 7u);
    m["beetle_psx_hw_cd_fastload"] = (cdMult == 1u)
        ? "2x(native)"
        : (std::to_string(cdMult * 2u) + "x");
    m["beetle_psx_hw_cpu_freq_scale"] = std::to_string(std::clamp(g.cpu_overclock_pct, 100u, 400u)) + "%";
    m["beetle_psx_hw_pal_video_timing_override"] = g.fast_pal ? "enabled" : "disabled";
    m["beetle_psx_hw_frame_duping"] = "disabled"; // Preserve real cadence / frame metrics

    // HD textures (rhi_tt.c)
    m["beetle_psx_hw_texture_directory"] = "save";
    m["beetle_psx_hw_track_textures"] = (g.hd_textures_enabled || g.hd_dump_enabled) ? "enabled" : "disabled";
    m["beetle_psx_hw_replace_textures"] = g.hd_textures_enabled ? "enabled" : "disabled";
    m["beetle_psx_hw_dump_textures"] = g.hd_dump_enabled ? "enabled" : "disabled";
    m["beetle_psx_hw_hd_caching_method"] = "lazy";
    m["beetle_psx_hw_hd_cache_ram_budget"] = std::to_string(std::clamp(g.hd_ram_budget_mb, 64u, 2048u));
    m["beetle_psx_hw_hd_cache_vram_budget"] = std::to_string(std::clamp(g.hd_vram_budget_mb, 64u, 2048u));

    inst->varsDirty.store(true, std::memory_order_release);
}

// Internal Beetle callbacks
static void CoreLogPrintf(enum retro_log_level level, const char* fmt, ...) {
    if (!gActive || !fmt) return;
    if (level < RETRO_LOG_INFO) return;
    std::lock_guard<std::mutex> lk(gActive->logMutex);
    if (!gActive->logFile) return;
    char isoBuf[40];
    FormatUtcIso(isoBuf, sizeof(isoBuf));
    va_list args;
    va_start(args, fmt);
    std::fprintf(gActive->logFile, "%s [session=%s] [beetle] ",
                 isoBuf, gActive->sessionId.empty() ? "bm0" : gActive->sessionId.c_str());
    std::vfprintf(gActive->logFile, fmt, args);
    std::fflush(gActive->logFile);
    va_end(args);
}

static bool CoreRumbleSet(unsigned port, enum retro_rumble_effect effect, uint16_t strength) {
    static uint16_t strong[8] = {0};
    static uint16_t weak[8] = {0};
    if (!gActive || port >= 8) return false;
    if (effect == RETRO_RUMBLE_STRONG) strong[port] = strength;
    else weak[port] = strength;
    if (gActive->rumbleFn) {
        gActive->rumbleFn(gActive->rumbleUserData, port, strong[port], weak[port]);
    }
    return true;
}

static bool CoreEnvironmentCallback(unsigned cmd, void* data) {
    if (!gActive) return false;
    switch (cmd) {
        case RETRO_ENVIRONMENT_GET_SYSTEM_DIRECTORY:
            *reinterpret_cast<const char**>(data) = gActive->systemDir.c_str();
            return true;
        case RETRO_ENVIRONMENT_GET_SAVE_DIRECTORY:
            *reinterpret_cast<const char**>(data) = gActive->savesDir.c_str();
            return true;
        case RETRO_ENVIRONMENT_GET_LOG_INTERFACE: {
            auto* cb = reinterpret_cast<struct retro_log_callback*>(data);
            cb->log = &CoreLogPrintf;
            return true;
        }
        case RETRO_ENVIRONMENT_GET_VARIABLE: {
            auto* var = reinterpret_cast<struct retro_variable*>(data);
            if (!var || !var->key) return false;
            std::lock_guard<std::mutex> lock(gActive->varMutex);
            auto it = gActive->optionStrings.find(var->key);
            if (it != gActive->optionStrings.end()) {
                var->value = it->second.c_str();
                return true;
            }
            var->value = nullptr;
            return false;
        }
        case RETRO_ENVIRONMENT_GET_VARIABLE_UPDATE: {
            bool dirty = gActive->varsDirty.exchange(false, std::memory_order_acq_rel);
            *reinterpret_cast<bool*>(data) = dirty;
            return true;
        }
        case RETRO_ENVIRONMENT_SET_PIXEL_FORMAT:
            return true;
        case RETRO_ENVIRONMENT_GET_INPUT_BITMASKS:
            return true;
        case RETRO_ENVIRONMENT_SET_DISK_CONTROL_INTERFACE:
            if (data) {
                gActive->diskCb = *reinterpret_cast<const struct retro_disk_control_callback*>(data);
                gActive->hasDisk = true;
            }
            return true;
        case RETRO_ENVIRONMENT_SET_DISK_CONTROL_EXT_INTERFACE:
            if (data) {
                gActive->diskExtCb = *reinterpret_cast<const struct retro_disk_control_ext_callback*>(data);
                gActive->hasDiskExt = true;
            }
            return true;
        case RETRO_ENVIRONMENT_GET_RUMBLE_INTERFACE: {
            auto* ri = reinterpret_cast<struct retro_rumble_interface*>(data);
            ri->set_rumble_state = &CoreRumbleSet;
            return true;
        }
        case RETRO_ENVIRONMENT_SET_SYSTEM_AV_INFO:
        case RETRO_ENVIRONMENT_SET_GEOMETRY: {
            if (cmd == RETRO_ENVIRONMENT_SET_SYSTEM_AV_INFO && data) {
                const auto* av = reinterpret_cast<const struct retro_system_av_info*>(data);
                if (av->timing.fps > 20.0 && av->timing.fps < 120.0) {
                    gActive->targetFps.store(av->timing.fps, std::memory_order_release);
                }
            }
            return true;
        }
        case RETRO_ENVIRONMENT_GET_CORE_OPTIONS_VERSION:
            *reinterpret_cast<unsigned*>(data) = 0;
            return true;
#ifdef RETRO_ENVIRONMENT_GET_JIT_CAPABLE
        case RETRO_ENVIRONMENT_GET_JIT_CAPABLE:
            if (data) {
                *reinterpret_cast<bool*>(data) =
                    gActive->jitRequested && gJitInstalled.load(std::memory_order_acquire);
            }
            return true;
#endif
        case RETRO_ENVIRONMENT_SET_SUPPORT_NO_GAME:
        case RETRO_ENVIRONMENT_SET_CONTROLLER_INFO:
        case RETRO_ENVIRONMENT_SET_INPUT_DESCRIPTORS:
        case RETRO_ENVIRONMENT_SET_MEMORY_MAPS:
        case RETRO_ENVIRONMENT_SET_CORE_OPTIONS_DISPLAY:
        case RETRO_ENVIRONMENT_SET_VARIABLES:
        case RETRO_ENVIRONMENT_SET_SERIALIZATION_QUIRKS:
            return true;
        default:
            return false;
    }
}

static void CoreVideoRefreshCallback(const void* data, unsigned width, unsigned height, size_t pitch) {
    if (!gActive) return;
    // Software reference renderer path: present CPU framebuffer cleanly through MetalPresenter!
    if (data && data != RETRO_HW_FRAME_BUFFER_VALID && width > 0 && height > 0) {
        rhi_metal_host_present_software_frame(data, width, height, (unsigned)pitch);
    }
}

static void CoreAudioSampleCallback(int16_t left, int16_t right) {
    if (!gActive) return;
    int16_t pair[2] = { left, right };
    gActive->audioSink.PushStereoFrames(pair, 1);
}

static size_t CoreAudioSampleBatchCallback(const int16_t* data, size_t frames) {
    if (!gActive || !data || frames == 0) return frames;
    gActive->audioSink.PushStereoFrames(data, frames);
    return frames;
}

static void CoreInputPollCallback(void) {}

static int16_t CoreInputStateCallback(unsigned port, unsigned device, unsigned index, unsigned id) {
    if (!gActive || port >= 8) return 0;
    auto& p = gActive->pads[port];
    uint32_t b = p.buttons.load(std::memory_order_relaxed);
    const int16_t lx = p.lx.load(std::memory_order_relaxed);
    const int16_t ly = p.ly.load(std::memory_order_relaxed);

    // Left-stick -> D-pad mapping for digital-only games (0=Auto when port is in 0x41 digital mode,
    // 1=Always, 2=Off). Disengages automatically once a DualShock game switches the pad to 0x73 analog!
    const uint8_t lsMode = gActive->leftStickToDpadMode.load(std::memory_order_relaxed);
    if (lsMode == 1u || (lsMode == 0u && beetle_metal_frontio_is_port_digital(port) != 0)) {
        static constexpr int16_t kStickThresh = 13107; // ~40% deflection
        if (lx < -kStickThresh && !(b & NEO_PS1_BTN_RIGHT)) b |= NEO_PS1_BTN_LEFT;
        else if (lx > kStickThresh && !(b & NEO_PS1_BTN_LEFT)) b |= NEO_PS1_BTN_RIGHT;
        if (ly < -kStickThresh && !(b & NEO_PS1_BTN_DOWN)) b |= NEO_PS1_BTN_UP;
        else if (ly > kStickThresh && !(b & NEO_PS1_BTN_UP)) b |= NEO_PS1_BTN_DOWN;
    }

    auto bit = [&](uint32_t mask) -> uint16_t { return (b & mask) ? 1u : 0u; };

    if (device == RETRO_DEVICE_JOYPAD) {
        p.coreReads.fetch_add(1u, std::memory_order_relaxed);
        if (id == RETRO_DEVICE_ID_JOYPAD_MASK) {
            uint16_t mask = 0;
            if (bit(NEO_PS1_BTN_CROSS))    mask |= (1u << RETRO_DEVICE_ID_JOYPAD_B);
            if (bit(NEO_PS1_BTN_SQUARE))   mask |= (1u << RETRO_DEVICE_ID_JOYPAD_Y);
            if (bit(NEO_PS1_BTN_SELECT))   mask |= (1u << RETRO_DEVICE_ID_JOYPAD_SELECT);
            if (bit(NEO_PS1_BTN_START))    mask |= (1u << RETRO_DEVICE_ID_JOYPAD_START);
            if (bit(NEO_PS1_BTN_UP))       mask |= (1u << RETRO_DEVICE_ID_JOYPAD_UP);
            if (bit(NEO_PS1_BTN_DOWN))     mask |= (1u << RETRO_DEVICE_ID_JOYPAD_DOWN);
            if (bit(NEO_PS1_BTN_LEFT))     mask |= (1u << RETRO_DEVICE_ID_JOYPAD_LEFT);
            if (bit(NEO_PS1_BTN_RIGHT))    mask |= (1u << RETRO_DEVICE_ID_JOYPAD_RIGHT);
            if (bit(NEO_PS1_BTN_CIRCLE))   mask |= (1u << RETRO_DEVICE_ID_JOYPAD_A);
            if (bit(NEO_PS1_BTN_TRIANGLE)) mask |= (1u << RETRO_DEVICE_ID_JOYPAD_X);
            if (bit(NEO_PS1_BTN_L1))       mask |= (1u << RETRO_DEVICE_ID_JOYPAD_L);
            if (bit(NEO_PS1_BTN_R1))       mask |= (1u << RETRO_DEVICE_ID_JOYPAD_R);
            if (bit(NEO_PS1_BTN_L2))       mask |= (1u << RETRO_DEVICE_ID_JOYPAD_L2);
            if (bit(NEO_PS1_BTN_R2))       mask |= (1u << RETRO_DEVICE_ID_JOYPAD_R2);
            if (bit(NEO_PS1_BTN_L3))       mask |= (1u << RETRO_DEVICE_ID_JOYPAD_L3);
            if (bit(NEO_PS1_BTN_R3))       mask |= (1u << RETRO_DEVICE_ID_JOYPAD_R3);
            return (int16_t)mask;
        }
        switch (id) {
            case RETRO_DEVICE_ID_JOYPAD_B:      return bit(NEO_PS1_BTN_CROSS);
            case RETRO_DEVICE_ID_JOYPAD_Y:      return bit(NEO_PS1_BTN_SQUARE);
            case RETRO_DEVICE_ID_JOYPAD_SELECT: return bit(NEO_PS1_BTN_SELECT);
            case RETRO_DEVICE_ID_JOYPAD_START:  return bit(NEO_PS1_BTN_START);
            case RETRO_DEVICE_ID_JOYPAD_UP:     return bit(NEO_PS1_BTN_UP);
            case RETRO_DEVICE_ID_JOYPAD_DOWN:   return bit(NEO_PS1_BTN_DOWN);
            case RETRO_DEVICE_ID_JOYPAD_LEFT:   return bit(NEO_PS1_BTN_LEFT);
            case RETRO_DEVICE_ID_JOYPAD_RIGHT:  return bit(NEO_PS1_BTN_RIGHT);
            case RETRO_DEVICE_ID_JOYPAD_A:      return bit(NEO_PS1_BTN_CIRCLE);
            case RETRO_DEVICE_ID_JOYPAD_X:      return bit(NEO_PS1_BTN_TRIANGLE);
            case RETRO_DEVICE_ID_JOYPAD_L:      return bit(NEO_PS1_BTN_L1);
            case RETRO_DEVICE_ID_JOYPAD_R:      return bit(NEO_PS1_BTN_R1);
            case RETRO_DEVICE_ID_JOYPAD_L2:     return bit(NEO_PS1_BTN_L2);
            case RETRO_DEVICE_ID_JOYPAD_R2:     return bit(NEO_PS1_BTN_R2);
            case RETRO_DEVICE_ID_JOYPAD_L3:     return bit(NEO_PS1_BTN_L3);
            case RETRO_DEVICE_ID_JOYPAD_R3:     return bit(NEO_PS1_BTN_R3);
            default: return 0;
        }
    } else if (device == RETRO_DEVICE_ANALOG) {
        if (index == RETRO_DEVICE_INDEX_ANALOG_LEFT) {
            return (id == RETRO_DEVICE_ID_ANALOG_X) ? lx : ly;
        } else if (index == RETRO_DEVICE_INDEX_ANALOG_RIGHT) {
            return (id == RETRO_DEVICE_ID_ANALOG_X) ? p.rx.load(std::memory_order_relaxed)
                                                    : p.ry.load(std::memory_order_relaxed);
        } else if (index == RETRO_DEVICE_INDEX_ANALOG_BUTTON) {
            // neGcon analog button queries (input.c get_analog_button)
            switch (id) {
                case RETRO_DEVICE_ID_JOYPAD_B:  return bit(NEO_PS1_BTN_CROSS)    ? 32767 : 0;
                case RETRO_DEVICE_ID_JOYPAD_Y:  return bit(NEO_PS1_BTN_SQUARE)   ? 32767 : 0;
                case RETRO_DEVICE_ID_JOYPAD_A:  return bit(NEO_PS1_BTN_CIRCLE)   ? 32767 : 0;
                case RETRO_DEVICE_ID_JOYPAD_X:  return bit(NEO_PS1_BTN_TRIANGLE) ? 32767 : 0;
                case RETRO_DEVICE_ID_JOYPAD_L:  return bit(NEO_PS1_BTN_L1)       ? 32767 : 0;
                case RETRO_DEVICE_ID_JOYPAD_R:  return bit(NEO_PS1_BTN_R1)       ? 32767 : 0;
                case RETRO_DEVICE_ID_JOYPAD_L2: return bit(NEO_PS1_BTN_L2)       ? 32767 : 0;
                case RETRO_DEVICE_ID_JOYPAD_R2: return bit(NEO_PS1_BTN_R2)       ? 32767 : 0;
                default: return 0;
            }
        }
    }
    return 0;
}

static unsigned MapControllerDevice(uint32_t type) {
    // Exact match to Beetle PSX input.h RETRO_DEVICE_PS_* subclasses!
    switch (type) {
        case NEO_PS1_CTRL_NONE:              return RETRO_DEVICE_NONE;
        case NEO_PS1_CTRL_DIGITAL:           return RETRO_DEVICE_JOYPAD;
        case NEO_PS1_CTRL_DUALSHOCK:         return RETRO_DEVICE_SUBCLASS(RETRO_DEVICE_ANALOG, 1); // DualShock (0x73 boot)
        case NEO_PS1_CTRL_ANALOG:            return RETRO_DEVICE_SUBCLASS(RETRO_DEVICE_ANALOG, 0); // DualAnalog (0x73)
        case NEO_PS1_CTRL_NEGCON:            return RETRO_DEVICE_SUBCLASS(RETRO_DEVICE_ANALOG, 3); // neGcon (0x23)
        case NEO_PS1_CTRL_AUTO:              return RETRO_DEVICE_SUBCLASS(RETRO_DEVICE_ANALOG, 1); // Auto (DB + DS 0x41 boot)
        case NEO_PS1_CTRL_DUALSHOCK_DIGITAL: return RETRO_DEVICE_SUBCLASS(RETRO_DEVICE_ANALOG, 1); // DualShock (0x41 boot)
        case NEO_PS1_CTRL_ANALOG_JOYSTICK:   return RETRO_DEVICE_SUBCLASS(RETRO_DEVICE_ANALOG, 2); // Analog Joystick (0x53)
        default:                             return RETRO_DEVICE_SUBCLASS(RETRO_DEVICE_ANALOG, 1);
    }
}

static void FillPortInfo(NeoBeetleMetalInstance* inst, uint32_t port, NeoBeetleMetalPortInfo& out) {
    std::memset(&out, 0, sizeof(out));
    out.struct_size = sizeof(out);
    out.port = port;
    if (!inst || port >= 8) return;
    out.requested_mode = inst->pads[port].deviceType.load(std::memory_order_relaxed);
    out.host_input_updates = inst->pads[port].hostUpdates.load(std::memory_order_relaxed);
    out.core_input_reads = inst->pads[port].coreReads.load(std::memory_order_relaxed);
    uint32_t reqDev = 0, effDev = 0, compatMask = 0;
    uint8_t respectDb = 1;
    beetle_metal_input_get_port_state(port, &reqDev, &effDev, &compatMask, &respectDb);
    out.effective_retro_device = effDev;
    out.compat_db_mask = compatMask;
    out.db_override_applied = (respectDb != 0 && compatMask != 0 && effDev != reqDev) ? 1 : 0;
    beetle_metal_frontio_get_port_telemetry(
        port, &out.sio_poll_count, &out.sio_unhandled_cmds,
        &out.last_reply_id, &out.analog_active, &out.config_mode);
    std::snprintf(out.effective_name, sizeof(out.effective_name), "%s", EffectiveRetroDeviceTag(effDev));
}

static void UpdateControllerTelemetrySummary(NeoBeetleMetalInstance* inst, bool logTransitions) {
    if (!inst) return;
    char p1Buf[64] = {0}, p2Buf[64] = {0};
    uint32_t totalErr = 0;
    for (uint32_t port = 0; port < 2; ++port) {
        NeoBeetleMetalPortInfo pi{};
        FillPortInfo(inst, port, pi);
        totalErr += pi.sio_unhandled_cmds;
        char* dst = (port == 0) ? p1Buf : p2Buf;
        std::snprintf(dst, 64, "%s:%s:0x%02x",
                      RequestedCtrlTag(pi.requested_mode),
                      pi.effective_name,
                      (unsigned)pi.last_reply_id);
        if (logTransitions) {
            auto& pad = inst->pads[port];
            const bool replyChanged = (pi.last_reply_id != 0 && pi.last_reply_id != pad.lastLoggedReplyId);
            const bool firstPoll = (pad.lastLoggedPolls == 0 && pi.sio_poll_count > 0);
            if (replyChanged || firstPoll) {
                pad.lastLoggedReplyId = pi.last_reply_id;
                pad.lastLoggedPolls = pi.sio_poll_count;
                WriteSessionLogLine(
                    inst,
                    "[rb-input] event=%s port=%u req=%s eff=%s reply_id=0x%02x analog=%u cfg=%u "
                    "db_mask=0x%x host_upd=%u core_rd=%u sio_polls=%u sio_err=%u",
                    replyChanged ? "sio_reply_change" : "sio_first_poll",
                    port + 1u,
                    RequestedCtrlTag(pi.requested_mode),
                    pi.effective_name,
                    (unsigned)pi.last_reply_id,
                    (unsigned)pi.analog_active,
                    (unsigned)pi.config_mode,
                    pi.compat_db_mask,
                    pi.host_input_updates,
                    pi.core_input_reads,
                    pi.sio_poll_count,
                    pi.sio_unhandled_cmds);
            }
        }
    }
    rhi_metal_host_set_controller_summary(p1Buf, p2Buf, totalErr);
}

static void ApplyPortControllerTypeLocked(NeoBeetleMetalInstance* inst, uint32_t port,
                                          uint32_t mode, bool logEvent) {
    if (!inst || port >= 8) return;
    const int respectDb = (mode == NEO_PS1_CTRL_AUTO) ? 1 : 0;
    int analogStartupMode = -1;
    if (mode == NEO_PS1_CTRL_AUTO || mode == NEO_PS1_CTRL_DUALSHOCK_DIGITAL) {
        analogStartupMode = 0; // Digital 0x41 boot; game may switch to 0x73 via 0x43/0x44
    } else if (mode == NEO_PS1_CTRL_DUALSHOCK) {
        analogStartupMode = 1; // Forced analog 0x73 boot
    }
    beetle_metal_input_set_compat_override(port, respectDb);
    beetle_metal_frontio_set_port_analog_mode(port, analogStartupMode);
    retro_set_controller_port_device(port, MapControllerDevice(mode));
    inst->pads[port].lastLoggedReplyId = 0;
    inst->pads[port].lastLoggedPolls = 0;
    if (logEvent) {
        NeoBeetleMetalPortInfo pi{};
        FillPortInfo(inst, port, pi);
        WriteSessionLogLine(
            inst,
            "[rb-input] event=port_configured port=%u req=%s eff=%s analog_boot=%d "
            "db_mask=0x%x db_override=%u",
            port + 1u,
            RequestedCtrlTag(mode),
            pi.effective_name,
            analogStartupMode,
            pi.compat_db_mask,
            (unsigned)pi.db_override_applied);
    }
    UpdateControllerTelemetrySummary(inst, false);
}

static void RefreshDiscInfoAndSessionMetaLocked(NeoBeetleMetalInstance* inst) {
    if (!inst) return;
    char serialBuf[32] = {0};
    char titleBuf[160] = {0};
    uint32_t compatFlags = 0;
    beetle_metal_get_disc_info(serialBuf, sizeof(serialBuf), titleBuf, sizeof(titleBuf), &compatFlags);
    inst->discSerial = serialBuf[0] ? serialBuf : "unknown";
    inst->discTitle = titleBuf;
    inst->discCompatFlags = compatFlags;
    const char* coreVer = rhi_metal_host_is_metal4_active() ? "2.0-metal4" : "2.0-metal3";
    rhi_metal_host_set_session_info(
        inst->sessionId.c_str(),
        coreVer,
        inst->discSerial.c_str(),
        inst->discTitle.c_str(),
        inst->discCompatFlags);
}

static std::string ExtractFileStem(const std::string& path) {
    const size_t slash = path.find_last_of('/');
    std::string name = (slash == std::string::npos) ? path : path.substr(slash + 1);
    const size_t dot = name.find_last_of('.');
    if (dot != std::string::npos && dot > 0) {
        name = name.substr(0, dot);
    }
    return name;
}

static bool AtomicWriteBuffer(const std::string& path, const void* data, size_t size) {
    if (path.empty() || !data || size == 0) return false;
    const std::string tmpPath = path + ".tmp";
    FILE* f = std::fopen(tmpPath.c_str(), "wb");
    if (!f) return false;
    const bool ok = (std::fwrite(data, 1, size, f) == size);
    const int flushRc = std::fflush(f);
    std::fclose(f);
    if (!ok || flushRc != 0) {
        std::remove(tmpPath.c_str());
        return false;
    }
    return (std::rename(tmpPath.c_str(), path.c_str()) == 0);
}

static std::string ParentDirectory(const std::string& path) {
    if (path.empty()) return "";
    size_t end = path.size();
    while (end > 1 && path[end - 1] == '/') --end;
    const size_t slash = path.find_last_of('/', end - 1);
    return (slash == std::string::npos || slash == 0) ? "" : path.substr(0, slash);
}

static bool LoadRetroMemoryFileFromPathLocked(unsigned memId, const std::string& path, std::vector<uint8_t>* snapshot) {
    if (path.empty()) return false;
    void* ptr = retro_get_memory_data(memId);
    const size_t sz = retro_get_memory_size(memId);
    if (!ptr || sz == 0) return false;
    FILE* f = std::fopen(path.c_str(), "rb");
    if (!f) return false;
    const size_t got = std::fread(ptr, 1, sz, f);
    std::fclose(f);
    if (got > 0 && snapshot) {
        snapshot->assign(static_cast<const uint8_t*>(ptr), static_cast<const uint8_t*>(ptr) + sz);
    }
    return got > 0;
}

static void LoadRetroMemoryFileLocked(unsigned memId, const std::string& path,
                                      const std::vector<std::string>& fallbacks,
                                      std::vector<uint8_t>* snapshot) {
    if (LoadRetroMemoryFileFromPathLocked(memId, path, snapshot)) return;
    for (const auto& alt : fallbacks) {
        if (LoadRetroMemoryFileFromPathLocked(memId, alt, snapshot)) return;
    }
    if (snapshot) {
        void* ptr = retro_get_memory_data(memId);
        const size_t sz = retro_get_memory_size(memId);
        if (ptr && sz > 0) {
            snapshot->assign(static_cast<const uint8_t*>(ptr), static_cast<const uint8_t*>(ptr) + sz);
        }
    }
}

// ============================================================================
// Libretro / RetroArch Savestate Container Codec (RASTATE v1 + #RZIPv1# zlib)
// 100% bidirectional compatibility with Libretro Beetle PSX HW/SW and RetroArch.
// ============================================================================

static uint32_t ReadLE32(const uint8_t* b) {
    return uint32_t(b[0]) | (uint32_t(b[1]) << 8) | (uint32_t(b[2]) << 16) | (uint32_t(b[3]) << 24);
}

static uint64_t ReadLE64(const uint8_t* b) {
    return uint64_t(ReadLE32(b)) | (uint64_t(ReadLE32(b + 4)) << 32);
}

static void WriteLE32(uint8_t* b, uint32_t v) {
    b[0] = uint8_t(v & 0xFFu);
    b[1] = uint8_t((v >> 8) & 0xFFu);
    b[2] = uint8_t((v >> 16) & 0xFFu);
    b[3] = uint8_t((v >> 24) & 0xFFu);
}

static long InflateRzipChunk(const uint8_t* inBuf, uint32_t inSize, uint8_t* outBuf, uint32_t outCap) {
    static const int kWindowBits[2] = { MAX_WBITS + 32, -MAX_WBITS };
    for (int attempt = 0; attempt < 2; ++attempt) {
        z_stream strm{};
        if (inflateInit2(&strm, kWindowBits[attempt]) != Z_OK) continue;
        strm.next_in = const_cast<Bytef*>(reinterpret_cast<const Bytef*>(inBuf));
        strm.avail_in = inSize;
        strm.next_out = reinterpret_cast<Bytef*>(outBuf);
        strm.avail_out = outCap;
        const int rc = inflate(&strm, Z_FINISH);
        const uLong produced = strm.total_out;
        inflateEnd(&strm);
        if (rc == Z_STREAM_END && produced > 0) return static_cast<long>(produced);
    }
    return -1;
}

static bool DecodeStateContainer(const std::vector<uint8_t>& fileBytes,
                                 std::vector<uint8_t>& outCoreState) {
    static constexpr size_t kRzipHeaderSize = 20;
    static constexpr uint32_t kRzipMaxChunk = 64u * 1024u * 1024u;
    static constexpr uint64_t kMaxUnpacked = 128ull * 1024ull * 1024ull;

    const uint8_t* data = fileBytes.data();
    size_t len = fileBytes.size();
    std::vector<uint8_t> inflated;

    // 1. Decompress #RZIPv1# (zlib-framed chunks) if present
    if (len >= kRzipHeaderSize && std::memcmp(data, "#RZIPv", 6) == 0 && data[7] == '#') {
        if (data[6] != 1) return false;
        const uint32_t chunkSize = ReadLE32(data + 8);
        const uint64_t totalSize = ReadLE64(data + 12);
        if (chunkSize == 0 || chunkSize > kRzipMaxChunk || totalSize == 0 || totalSize > kMaxUnpacked) {
            return false;
        }
        inflated.reserve(static_cast<size_t>(totalSize));
        std::vector<uint8_t> chunkBuf(chunkSize);
        size_t offset = kRzipHeaderSize;
        while (inflated.size() < totalSize) {
            if (offset + 4 > len) return false;
            const uint32_t compSize = ReadLE32(data + offset);
            offset += 4;
            if (compSize == 0 || compSize > uint64_t(chunkSize) * 2ull || compSize > len - offset) {
                return false;
            }
            const long got = InflateRzipChunk(data + offset, compSize, chunkBuf.data(), chunkSize);
            if (got < 0) return false;
            const size_t take = static_cast<size_t>(
                std::min<uint64_t>(static_cast<uint64_t>(got), totalSize - inflated.size()));
            inflated.insert(inflated.end(), chunkBuf.begin(), chunkBuf.begin() + take);
            offset += compSize;
        }
        data = inflated.data();
        len = inflated.size();
    }

    // 2. Unwrap RASTATE v1 container ("RASTATE\x01" + "MEM " + le32(size) + payload + "END ")
    if (len >= 8 && std::memcmp(data, "RASTATE", 7) == 0) {
        size_t offset = 8;
        while (offset + 8 <= len) {
            const uint8_t* id = data + offset;
            const uint32_t blockSize = ReadLE32(data + offset + 4);
            offset += 8;
            if (std::memcmp(id, "END ", 4) == 0) break;
            if (blockSize > len - offset) return false;
            if (std::memcmp(id, "MEM ", 4) == 0) {
                outCoreState.assign(data + offset, data + offset + blockSize);
                return !outCoreState.empty();
            }
            const size_t aligned = (size_t(blockSize) + 7u) & ~size_t(7u);
            offset += std::min(aligned, len - offset);
        }
        return false;
    }

    // 3. Raw Mednafen savestate fallback
    outCoreState.assign(data, data + len);
    return !outCoreState.empty();
}

static std::vector<uint8_t> EncodeRastateContainer(const std::vector<uint8_t>& coreState) {
    const size_t aligned = (coreState.size() + 7u) & ~size_t(7u);
    std::vector<uint8_t> container(8 + 8 + aligned + 8, 0);
    std::memcpy(container.data(), "RASTATE", 7);
    container[7] = 1;
    std::memcpy(container.data() + 8, "MEM ", 4);
    WriteLE32(container.data() + 12, static_cast<uint32_t>(coreState.size()));
    if (!coreState.empty()) {
        std::memcpy(container.data() + 16, coreState.data(), coreState.size());
    }
    std::memcpy(container.data() + 16 + aligned, "END ", 4);
    WriteLE32(container.data() + 20 + aligned, 0);
    return container;
}

static void FlushRetroMemoryFilesLocked(NeoBeetleMetalInstance* inst, bool onlyIfDirty) {
    if (!inst || !inst->gameLoaded) return;
    if (!inst->saveRamPath.empty()) {
        const void* ptr = retro_get_memory_data(RETRO_MEMORY_SAVE_RAM);
        const size_t sz = retro_get_memory_size(RETRO_MEMORY_SAVE_RAM);
        if (ptr && sz > 0) {
            const bool dirty = !onlyIfDirty ||
                               inst->lastFlushedSram.size() != sz ||
                               std::memcmp(inst->lastFlushedSram.data(), ptr, sz) != 0;
            if (dirty && AtomicWriteBuffer(inst->saveRamPath, ptr, sz)) {
                inst->lastFlushedSram.assign(static_cast<const uint8_t*>(ptr),
                                             static_cast<const uint8_t*>(ptr) + sz);
            }
        }
    }
    if (!inst->rtcPath.empty()) {
        const void* ptr = retro_get_memory_data(RETRO_MEMORY_RTC);
        const size_t sz = retro_get_memory_size(RETRO_MEMORY_RTC);
        if (ptr && sz > 0) {
            AtomicWriteBuffer(inst->rtcPath, ptr, sz);
        }
    }
}

static inline uint64_t NsToMachTicks(uint64_t ns, const mach_timebase_info_data_t& tb) {
    if (tb.numer == tb.denom || tb.numer == 0) return ns;
    return static_cast<uint64_t>((static_cast<unsigned __int128>(ns) * tb.denom) / tb.numer);
}

static inline double MachTicksToMs(uint64_t ticks, const mach_timebase_info_data_t& tb) {
    if (tb.denom == 0) return 0.0;
    return double(ticks) * (double(tb.numer) / double(tb.denom)) * 1e-6;
}

static void WaitUntilMachDeadline(uint64_t targetTicks,
                                  const mach_timebase_info_data_t& tb,
                                  const std::atomic<bool>& stopFlag) {
    const uint64_t coarseLead = NsToMachTicks(600000ull, tb); // 0.60 ms early wake absorbs Darwin timer coalescing
    const uint64_t fineLead   = NsToMachTicks(150000ull, tb); // 0.15 ms final low-power ARM64 yield tail
    uint64_t now = mach_absolute_time();
    if (now >= targetTicks) return;

    if (targetTicks - now > coarseLead) {
        mach_wait_until(targetTicks - coarseLead);
        now = mach_absolute_time();
    }
    while (now < targetTicks && !stopFlag.load(std::memory_order_relaxed)) {
        const uint64_t rem = targetTicks - now;
        if (rem > fineLead) {
            mach_wait_until(targetTicks - fineLead);
        } else {
#if defined(__aarch64__)
            asm volatile("yield" ::: "memory");
#else
            std::this_thread::yield();
#endif
        }
        now = mach_absolute_time();
    }
}

static void EmulationLoop(NeoBeetleMetalInstance* inst) {
    // Request Apple Silicon P-core scheduling for both Lightrec JIT and interpreter modes
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    /* TEMP PROBE Seg51 - remove after next capture */
    pthread_setname_np("BM.Emu");

    mach_timebase_info_data_t tb{ 1, 1 };
    mach_timebase_info(&tb);
    if (tb.numer == 0 || tb.denom == 0) {
        tb.numer = 1;
        tb.denom = 1;
    }
    uint64_t nextTickMach = mach_absolute_time();
    uint64_t lastFrameEndMach = nextTickMach;
    uint64_t coreFrameCount = 0;
    int lastLoggedJitStatus = -1;

    while (!inst->stopRequested.load(std::memory_order_acquire)) {
        if (inst->paused.load(std::memory_order_acquire)) {
            std::unique_lock<std::mutex> lk(inst->pauseMutex);
            inst->pauseCv.wait_for(lk, std::chrono::milliseconds(16), [&] {
                return !inst->paused.load(std::memory_order_acquire) ||
                       inst->stopRequested.load(std::memory_order_acquire);
            });
            nextTickMach = mach_absolute_time();
            lastFrameEndMach = nextTickMach;
            continue;
        }

        const uint64_t frameStartMach = mach_absolute_time();
        bool coreRan = false;
        int realJitStatus = 0;
        bool realJitExecuting = false;
        RhiMetalHostPhaseStats phaseStats{};
        {
            std::lock_guard<std::mutex> coreLock(inst->coreMutex);
            if (!inst->stopRequested.load(std::memory_order_acquire) && inst->gameLoaded) {
                @autoreleasepool {
                    retro_run();
                }
                coreRan = true;
                coreFrameCount++;
                realJitStatus = beetle_metal_cpu_get_jit_status();
                realJitExecuting = (beetle_metal_cpu_is_lightrec_executing() != 0);
                uint64_t lrNs = 0, interpNs = 0, cdNs = 0;
                uint32_t lrCalls = 0, interpCalls = 0, interpFb = 0, cdSectors = 0;
                beetle_metal_cpu_take_phase_stats(&lrNs, &interpNs, &lrCalls, &interpCalls, &interpFb);
                beetle_metal_cdc_take_phase_stats(&cdNs, &cdSectors);
                phaseStats.lightrec_ms = double(lrNs) * 1e-6;
                phaseStats.interp_ms = double(interpNs) * 1e-6;
                phaseStats.cd_read_ms = double(cdNs) * 1e-6;
                phaseStats.lightrec_calls = lrCalls;
                phaseStats.interp_calls = interpCalls;
                phaseStats.interp_fallbacks = interpFb;
                phaseStats.cd_sectors = cdSectors;
                phaseStats.jit_status = realJitStatus;
                /* TEMP PROBE Seg51 - remove after next capture */
                beetle_metal_cpu_take_lr_probe(
                    &phaseStats.lr_exec_ns, &phaseStats.lr_ev_ns, &phaseStats.lr_exec_calls,
                    &phaseStats.lr_dma_inv_cnt, &phaseStats.lr_dma_inv_bytes,
                    &phaseStats.lr_pgxp_modes, &phaseStats.lr_inv_mode);
                beetle_metal_lightrec_take_probe(
                    &phaseStats.lr_code_inv_ns, &phaseStats.lr_code_inv_cnt, &phaseStats.lr_code_inv_bytes,
                    &phaseStats.lr_first_pass_ns, &phaseStats.lr_first_pass_cnt,
                    &phaseStats.lr_precompile_cnt, &phaseStats.lr_emit_cnt, &phaseStats.lr_emit_bytes,
                    &phaseStats.lr_worker_compile_ns, &phaseStats.lr_install_cnt,
                    &phaseStats.lr_rw_cnt, &phaseStats.lr_rw_tag_cnt,
                    &phaseStats.lr_spgp_slow_cnt, &phaseStats.lr_inv_all_cnt);
                if ((coreFrameCount % 15u) == 1u) {
                    UpdateControllerTelemetrySummary(inst, true);
                }
                // Periodic dirty-only SRAM flush (~6s) protects PS1 memory cards against force-kill
                if ((coreFrameCount % 300u) == 0u) {
                    FlushRetroMemoryFilesLocked(inst, true);
                }
            }
        }
        const uint64_t frameEndMach = mach_absolute_time();
        const double cpuMs = MachTicksToMs(frameEndMach - frameStartMach, tb);

        if (coreRan) {
            rhi_metal_host_record_frame_phases(&phaseStats);
            inst->jitStatus.store(realJitStatus, std::memory_order_release);
            inst->jitActive.store(realJitExecuting, std::memory_order_release);
            if (realJitStatus != lastLoggedJitStatus) {
                const char* modeStr = (realJitStatus == 2)
                    ? "lightrec_arm64"
                    : (realJitStatus == 1 ? "lightrec_warmup_interp" : "interpreter");
                WriteSessionLogLine(
                    inst,
                    "[rb-jit] engine=BeetleMetalCore frame=%llu cpu_mode=%s requested=%d installed=%d",
                    (unsigned long long)coreFrameCount, modeStr,
                    inst->jitRequested ? 1 : 0,
                    gJitInstalled.load(std::memory_order_acquire) ? 1 : 0);
                lastLoggedJitStatus = realJitStatus;
            }
        }

        if (inst->stopRequested.load(std::memory_order_acquire)) {
            break;
        }

        const double fps = inst->targetFps.load(std::memory_order_acquire);
        const double effFps = (fps > 20.0 && fps < 120.0) ? fps : 59.94;
        const uint64_t periodNs = static_cast<uint64_t>(1e9 / effFps + 0.5);
        const uint64_t periodTicks = NsToMachTicks(periodNs, tb);
        nextTickMach += periodTicks;
        const uint64_t nowMach = mach_absolute_time();
        if (nextTickMach > nowMach) {
            WaitUntilMachDeadline(nextTickMach, tb, inst->stopRequested);
        } else if (nowMach - nextTickMach > periodTicks * 4ull) {
            nextTickMach = nowMach; // Re-sync cleanly after heavy spike/pause
        }

        const uint64_t pacingEndMach = mach_absolute_time();
        const double frameIntervalMs = MachTicksToMs(pacingEndMach - lastFrameEndMach, tb);
        lastFrameEndMach = pacingEndMach;
        rhi_metal_host_record_frame_timing(
            cpuMs, frameIntervalMs, realJitExecuting,
            (uint8_t)inst->graphics.renderer_mode, effFps, coreRan);
    }
    inst->running.store(false, std::memory_order_release);
}

// ============================================================================
// C ABI Entrypoints
// ============================================================================

static const char* ApiCoreVersion(void) {
    return rhi_metal_host_is_metal4_active()
        ? "BeetleMetalCore 2.0 (Beetle PSX 10e4b0c6 + Lot30 + Metal 4)"
        : "BeetleMetalCore 2.0 (Beetle PSX 10e4b0c6 + Lot30 + Metal 3.0)";
}

static const char* ApiSourceRevision(void) {
    return NEO_BEETLE_METAL_SOURCE_REVISION;
}

static int ApiInstallJit(const NeoBeetleMetalJitV1* jit) {
    if (!jit) {
        // Explicit uninstall before/after releasing the host 16 MiB RW/RX arena
        rewindbox_libretro_jit_install(nullptr);
        std::memset(&gHostJit, 0, sizeof(gHostJit));
        std::memset(&gLibretroJitAdapter, 0, sizeof(gLibretroJitAdapter));
        gJitInstalled.store(false, std::memory_order_release);
        return 0;
    }
    if (jit->version != 1 || jit->struct_size < sizeof(NeoBeetleMetalJitV1) ||
        !jit->allocate || !jit->flush || !jit->available || jit->page_bytes == 0) {
        return -1;
    }
    gHostJit = *jit;
    gLibretroJitAdapter.version = REWINDBOX_LIBRETRO_JIT_VERSION;
    gLibretroJitAdapter.structBytes = sizeof(RewindBoxLibretroJitV1);
    gLibretroJitAdapter.pageBytes = jit->page_bytes;
    gLibretroJitAdapter.capacity = jit->available();
    gLibretroJitAdapter.available = &JitAdapterAvailable;
    gLibretroJitAdapter.allocate = &JitAdapterAllocate;
    gLibretroJitAdapter.flush = &JitAdapterFlush;
    const int rc = rewindbox_libretro_jit_install(&gLibretroJitAdapter);
    gJitInstalled.store(rc == 0, std::memory_order_release);
    return rc;
}

static int ApiIsJitInstalled(void) {
    return gJitInstalled.load(std::memory_order_acquire) ? 1 : 0;
}

static NeoBeetleMetalInstance* ApiCreate(void) {
    auto* inst = new NeoBeetleMetalInstance();
    inst->graphics.struct_size = sizeof(inst->graphics);
    inst->graphics.renderer_mode = NEO_PS1_RENDERER_METAL;
    inst->graphics.resolution_scale_x100 = 400;
    inst->graphics.saturation = 1.0f;
    inst->graphics.contrast = 1.0f;
    inst->graphics.gamma = 1.0f;
    inst->graphics.bloom_radius = 1.5f;
    inst->graphics.vignette_radius = 0.75f;
    inst->graphics.smaa_edge_threshold = 0.10f;
    inst->graphics.hdr_peak_nits = 1000.0f;
    inst->graphics.hdr_paper_white_nits = 200.0f;
    inst->graphics.hd_textures_enabled = 1;
    inst->graphics.hd_ram_budget_mb = 512;
    inst->graphics.hd_vram_budget_mb = 512;
    inst->graphics.cpu_overclock_pct = 100;
    inst->graphics.cd_speedup = 1;
    return inst;
}

static void ApiUnloadGame(NeoBeetleMetalInstance* inst);
static void ApiReleaseRenderView(NeoBeetleMetalInstance* inst);

static void ApiDestroy(NeoBeetleMetalInstance* inst) {
    if (!inst) return;
    ApiUnloadGame(inst);
    ApiReleaseRenderView(inst);
    if (gActive == inst) gActive = nullptr;
    delete inst;
}

static void* ApiCreateRenderView(NeoBeetleMetalInstance* inst, float width, float height) {
    if (!inst) return nullptr;
    if (!inst->renderView) {
        CGRect rect = CGRectMake(0, 0, std::max(1.0f, width), std::max(1.0f, height));
        inst->renderView = [[BeetleMetalCoreRenderView alloc] initWithFrame:rect];
        __weak BeetleMetalCoreRenderView* weakView = inst->renderView;
        inst->renderView.onResize = ^(uint32_t w, uint32_t h) {
            BeetleMetalCoreRenderView* strongView = weakView;
            if (strongView) {
                rhi_metal_host_set_layer((__bridge void*)strongView.layer, w, h);
            }
        };
    }
    const CGFloat scale = [UIScreen mainScreen].nativeScale;
    const uint32_t pw = static_cast<uint32_t>(std::max(1.0, double(width) * scale));
    const uint32_t ph = static_cast<uint32_t>(std::max(1.0, double(height) * scale));
    rhi_metal_host_set_layer((__bridge void*)inst->renderView.layer, pw, ph);
    return (__bridge void*)inst->renderView;
}

static void ApiReleaseRenderView(NeoBeetleMetalInstance* inst) {
    if (!inst) return;
    if (inst->renderView) {
        inst->renderView.onResize = nil;
    }
    rhi_metal_host_set_layer(nullptr, 1, 1);
    inst->renderView = nil;
}

static void ApiResizeSurface(NeoBeetleMetalInstance* inst, uint32_t width, uint32_t height) {
    if (!inst || !inst->renderView) return;
    CAMetalLayer* ml = (CAMetalLayer*)inst->renderView.layer;
    ml.drawableSize = CGSizeMake(std::max(1u, width), std::max(1u, height));
    rhi_metal_host_set_layer((__bridge void*)ml, width, height);
}

static void ApiSetExternalDisplayLayer(NeoBeetleMetalInstance*, void* ca_metal_layer) {
    rhi_metal_host_set_external_layer(ca_metal_layer);
}

static void ApiSetSlangHook(NeoBeetleMetalInstance*, NeoBeetleMetalSlangHookFn fn, void* user_data) {
    rhi_metal_host_set_slang_hook(fn, user_data);
}

static int ApiLoadGame(NeoBeetleMetalInstance* inst, const NeoBeetleMetalLaunchConfig* cfg, char* err_buf, size_t err_cap) {
    auto fail = [&](const char* msg) -> int {
        if (err_buf && err_cap > 0) {
            std::snprintf(err_buf, err_cap, "%s", msg ? msg : "unknown error");
        }
        return -1;
    };
    if (!inst || !cfg || !cfg->rom_path || !cfg->rom_path[0]) {
        return fail("Missing ROM path");
    }

    ApiUnloadGame(inst);

    inst->romPath   = cfg->rom_path;
    inst->systemDir = cfg->system_dir ? cfg->system_dir : "";
    inst->savesDir  = cfg->saves_dir ? cfg->saves_dir : "";
    inst->statesDir = cfg->states_dir ? cfg->states_dir : "";
    inst->cacheDir  = cfg->cache_dir ? cfg->cache_dir : "";
    inst->logPath   = cfg->log_path ? cfg->log_path : "";
    inst->graphics  = cfg->graphics;
    inst->jitRequested = (cfg->enable_jit != 0);
    {
        struct timeval tv{};
        gettimeofday(&tv, nullptr);
        char sid[32];
        std::snprintf(sid, sizeof(sid), "bm%llx", (unsigned long long)(uint64_t(tv.tv_sec) * 1000ull + uint64_t(tv.tv_usec / 1000)));
        inst->sessionId = sid;
    }
    for (int p = 0; p < 8; ++p) {
        inst->pads[p].buttons.store(0, std::memory_order_relaxed);
        inst->pads[p].lx.store(0, std::memory_order_relaxed);
        inst->pads[p].ly.store(0, std::memory_order_relaxed);
        inst->pads[p].rx.store(0, std::memory_order_relaxed);
        inst->pads[p].ry.store(0, std::memory_order_relaxed);
        inst->pads[p].hostUpdates.store(0, std::memory_order_relaxed);
        inst->pads[p].coreReads.store(0, std::memory_order_relaxed);
        inst->pads[p].firstHostPressLogged.store(false, std::memory_order_relaxed);
        inst->pads[p].lastLoggedReplyId = 0;
        inst->pads[p].lastLoggedPolls = 0;
    }

    if (!inst->logPath.empty()) {
        std::lock_guard<std::mutex> lk(inst->logMutex);
        inst->logFile = std::fopen(inst->logPath.c_str(), "a");
    }

    rhi_metal_host_set_cache_dir(inst->cacheDir.c_str());
    rhi_metal_host_set_content_paths(inst->savesDir.c_str(), inst->romPath.c_str());
    rhi_metal_host_set_log_path(inst->logPath.c_str());
    rhi_metal_host_set_session_info(
        inst->sessionId.c_str(),
        rhi_metal_host_is_metal4_active() ? "2.0-metal4" : "2.0-metal3",
        "unknown", "", 0);
    rhi_metal_host_apply_config(&inst->graphics);

    gActive = inst;
    PopulateOptionsFromConfig(inst);

    retro_set_environment(&CoreEnvironmentCallback);
    retro_set_video_refresh(&CoreVideoRefreshCallback);
    retro_set_audio_sample(&CoreAudioSampleCallback);
    retro_set_audio_sample_batch(&CoreAudioSampleBatchCallback);
    retro_set_input_poll(&CoreInputPollCallback);
    retro_set_input_state(&CoreInputStateCallback);

    retro_init();
    inst->retroInited = true;

    struct retro_game_info info{};
    info.path = inst->romPath.c_str();
    if (!retro_load_game(&info)) {
        retro_deinit();
        inst->retroInited = false;
        return fail("Beetle PSX failed to load PlayStation disc image (verify BIOS scph5500/5501/5502 and disc format)");
    }

    struct retro_system_av_info av{};
    retro_get_system_av_info(&av);
    if (av.timing.fps > 20.0 && av.timing.fps < 120.0) {
        inst->targetFps.store(av.timing.fps, std::memory_order_release);
    }

    // Load Libretro-compatible PS1 Memory Card Slot 0 (.srm) and optional RTC
    // (reads canonical Saves/Beetle PSX HW/<stem>.srm, with read-only fallback to
    // legacy Saves/<stem>.srm and Saves/Beetle PSX/<stem>.srm so existing saves carry over)
    if (!inst->savesDir.empty()) {
        const std::string stem = ExtractFileStem(inst->romPath);
        if (!stem.empty()) {
            inst->saveRamPath = inst->savesDir + "/" + stem + ".srm";
            inst->rtcPath = inst->savesDir + "/" + stem + ".rtc";
            std::vector<std::string> srmFallbacks;
            std::vector<std::string> rtcFallbacks;
            const std::string parent = ParentDirectory(inst->savesDir);
            if (!parent.empty()) {
                srmFallbacks.push_back(parent + "/" + stem + ".srm");
                srmFallbacks.push_back(parent + "/Beetle PSX/" + stem + ".srm");
                rtcFallbacks.push_back(parent + "/" + stem + ".rtc");
                rtcFallbacks.push_back(parent + "/Beetle PSX/" + stem + ".rtc");
            }
            LoadRetroMemoryFileLocked(RETRO_MEMORY_SAVE_RAM, inst->saveRamPath, srmFallbacks, &inst->lastFlushedSram);
            LoadRetroMemoryFileLocked(RETRO_MEMORY_RTC, inst->rtcPath, rtcFallbacks, nullptr);
        }
    }

    RefreshDiscInfoAndSessionMetaLocked(inst);

    // Configure controller ports with per-port compatibility + digital-start DualShock support
    ApplyPortControllerTypeLocked(inst, 0, inst->pads[0].deviceType.load(std::memory_order_relaxed), true);
    ApplyPortControllerTypeLocked(inst, 1, inst->pads[1].deviceType.load(std::memory_order_relaxed), true);

    const bool isMetal4 = rhi_metal_host_is_metal4_active();
    WriteSessionLogLine(
        inst,
        "[beetle-metal] startup confirmed engine=BeetleMetalCore core_ver=%s backend=%s "
        "serial=%s title=\"%s\" compat=0x%x scale=%.2fx jit_requested=%d jit_installed=%d "
        "target_fps=%.3f ls_dpad=%u",
        isMetal4 ? "2.0-metal4" : "2.0-metal3",
        (inst->graphics.renderer_mode == NEO_PS1_RENDERER_METAL)
            ? (isMetal4 ? "metal4" : "metal3")
            : "software",
        inst->discSerial.c_str(),
        inst->discTitle.c_str(),
        inst->discCompatFlags,
        double(inst->graphics.resolution_scale_x100) / 100.0,
        inst->jitRequested ? 1 : 0,
        gJitInstalled.load(std::memory_order_acquire) ? 1 : 0,
        inst->targetFps.load(std::memory_order_acquire),
        (unsigned)inst->graphics.left_stick_to_dpad);

    inst->audioSink.Start(av.timing.sample_rate > 8000.0 ? av.timing.sample_rate : 44100.0);
    inst->gameLoaded = true;
    inst->jitActive.store(false, std::memory_order_release);
    inst->jitStatus.store(0, std::memory_order_release);
    inst->stopRequested.store(false, std::memory_order_release);
    inst->paused.store(false, std::memory_order_release);
    inst->running.store(true, std::memory_order_release);
    inst->emuThread = std::thread(&EmulationLoop, inst);
    return 0;
}

static void ApiUnloadGame(NeoBeetleMetalInstance* inst) {
    if (!inst) return;
    inst->stopRequested.store(true, std::memory_order_release);
    inst->paused.store(false, std::memory_order_release);
    inst->pauseCv.notify_all();
    if (inst->emuThread.joinable()) {
        inst->emuThread.join();
    }
    inst->running.store(false, std::memory_order_release);
    inst->audioSink.Stop();

    {
        std::lock_guard<std::mutex> lock(inst->coreMutex);
        if (inst->gameLoaded) {
            FlushRetroMemoryFilesLocked(inst, false);
            retro_unload_game();
            inst->gameLoaded = false;
        }
        if (inst->retroInited) {
            retro_deinit();
            inst->retroInited = false;
        }
    }
    inst->jitActive.store(false, std::memory_order_release);
    inst->jitStatus.store(0, std::memory_order_release);
    inst->saveRamPath.clear();
    inst->rtcPath.clear();
    inst->lastFlushedSram.clear();
    {
        std::lock_guard<std::mutex> lk(inst->logMutex);
        if (inst->logFile) {
            std::fclose(inst->logFile);
            inst->logFile = nullptr;
        }
    }
    inst->hasDisk = false;
    inst->hasDiskExt = false;
}

static void ApiReset(NeoBeetleMetalInstance* inst) {
    if (!inst || !inst->gameLoaded) return;
    std::lock_guard<std::mutex> lock(inst->coreMutex);
    retro_reset();
    rhi_metal_host_reset_metrics_window();
}

static void ApiSetPaused(NeoBeetleMetalInstance* inst, int paused) {
    if (!inst) return;
    if (!paused) {
        // Reset the 1 Hz metrics/LiveDebug window BEFORE waking the emulation thread
        // so pause-menu duration never divides pre-pause frames into false 1-18 FPS drops.
        rhi_metal_host_reset_metrics_window();
    }
    inst->paused.store(paused != 0, std::memory_order_release);
    inst->audioSink.SetMuted(paused != 0);
    rhi_metal_host_set_paused(paused);
    if (paused != 0 && inst->gameLoaded) {
        std::lock_guard<std::mutex> lock(inst->coreMutex);
        FlushRetroMemoryFilesLocked(inst, true);
    }
    if (!paused) {
        inst->pauseCv.notify_all();
    }
}

static int ApiIsRunning(NeoBeetleMetalInstance* inst) {
    return (inst && inst->running.load(std::memory_order_acquire)) ? 1 : 0;
}

static void ApiUpdateGraphicsConfig(NeoBeetleMetalInstance* inst, const NeoBeetleMetalGraphicsConfig* cfg) {
    if (!inst || !cfg) return;
    inst->graphics = *cfg;
    PopulateOptionsFromConfig(inst);
    rhi_metal_host_apply_config(cfg);
}

static void ApiReloadHdTextures(NeoBeetleMetalInstance*) {
    rhi_metal_host_reload_hd_textures();
}

static void ApiSetControllerType(NeoBeetleMetalInstance* inst, uint32_t port, uint32_t controller_type) {
    if (!inst || port >= 8) return;
    inst->pads[port].deviceType.store(controller_type, std::memory_order_relaxed);
    if (inst->gameLoaded) {
        std::lock_guard<std::mutex> lock(inst->coreMutex);
        ApplyPortControllerTypeLocked(inst, port, controller_type, true);
    }
}

static void ApiSetPadState(NeoBeetleMetalInstance* inst, uint32_t port, uint32_t buttons,
                           float lx, float ly, float rx, float ry) {
    if (!inst || port >= 8) return;
    auto toS16 = [](float v) -> int16_t {
        return static_cast<int16_t>(std::clamp(v, -1.0f, 1.0f) * 32767.0f);
    };
    auto& p = inst->pads[port];
    p.buttons.store(buttons, std::memory_order_relaxed);
    p.lx.store(toS16(lx), std::memory_order_relaxed);
    p.ly.store(toS16(ly), std::memory_order_relaxed);
    p.rx.store(toS16(rx), std::memory_order_relaxed);
    p.ry.store(toS16(ry), std::memory_order_relaxed);
    const uint32_t upd = p.hostUpdates.fetch_add(1u, std::memory_order_relaxed) + 1u;
    if (buttons != 0u && !p.firstHostPressLogged.exchange(true, std::memory_order_acq_rel)) {
        WriteSessionLogLine(
            inst,
            "[rb-input] event=host_first_press port=%u buttons=0x%x host_upd=%u core_rd=%u",
            port + 1u, buttons, upd, p.coreReads.load(std::memory_order_relaxed));
    }
}

static void ApiSetRumbleCallback(NeoBeetleMetalInstance* inst, NeoBeetleMetalRumbleFn fn, void* user_data) {
    if (!inst) return;
    inst->rumbleFn = fn;
    inst->rumbleUserData = user_data;
}

static void ApiSetAudioMuted(NeoBeetleMetalInstance* inst, int muted) {
    if (inst) inst->audioSink.SetMuted(muted != 0);
}

static void ApiSetAudioVolume(NeoBeetleMetalInstance* inst, float volume) {
    if (inst) inst->audioSink.SetVolume(volume);
}

static size_t ApiSerializeSize(NeoBeetleMetalInstance* inst) {
    if (!inst || !inst->gameLoaded) return 0;
    std::lock_guard<std::mutex> lock(inst->coreMutex);
    return retro_serialize_size();
}

static int ApiSerialize(NeoBeetleMetalInstance* inst, void* data, size_t size) {
    if (!inst || !inst->gameLoaded || !data || size == 0) return -1;
    std::lock_guard<std::mutex> lock(inst->coreMutex);
    return retro_serialize(data, size) ? 0 : -1;
}

static int ApiUnserialize(NeoBeetleMetalInstance* inst, const void* data, size_t size) {
    if (!inst || !inst->gameLoaded || !data || size == 0) return -1;
    std::lock_guard<std::mutex> lock(inst->coreMutex);
    const bool ok = retro_unserialize(data, size);
    if (ok) {
        rhi_metal_host_reset_metrics_window();
    }
    return ok ? 0 : -1;
}

static int ApiSaveStateFile(NeoBeetleMetalInstance* inst, const char* path) {
    if (!inst || !inst->gameLoaded || !path) return -1;
    std::vector<uint8_t> raw;
    {
        std::lock_guard<std::mutex> lock(inst->coreMutex);
        const size_t sz = retro_serialize_size();
        if (sz == 0) return -1;
        raw.resize(sz);
        if (!retro_serialize(raw.data(), sz)) return -1;
    }
    const std::vector<uint8_t> container = EncodeRastateContainer(raw);
    return AtomicWriteBuffer(path, container.data(), container.size()) ? 0 : -1;
}

static int ApiLoadStateFile(NeoBeetleMetalInstance* inst, const char* path) {
    if (!inst || !inst->gameLoaded || !path) return -1;
    FILE* f = std::fopen(path, "rb");
    if (!f) return -1;
    std::fseek(f, 0, SEEK_END);
    long len = std::ftell(f);
    std::fseek(f, 0, SEEK_SET);
    if (len <= 0 || len > 128 * 1024 * 1024) {
        std::fclose(f);
        return -1;
    }
    std::vector<uint8_t> fileBuf(static_cast<size_t>(len));
    const bool ok = (std::fread(fileBuf.data(), 1, static_cast<size_t>(len), f) == static_cast<size_t>(len));
    std::fclose(f);
    if (!ok) return -1;

    std::vector<uint8_t> coreState;
    if (!DecodeStateContainer(fileBuf, coreState) || coreState.empty()) return -1;

    std::lock_guard<std::mutex> lock(inst->coreMutex);
    const bool restored = retro_unserialize(coreState.data(), coreState.size());
    if (restored) {
        rhi_metal_host_reset_metrics_window();
    }
    return restored ? 0 : -1;
}

static void ApiFlushMemcards(NeoBeetleMetalInstance* inst) {
    if (!inst || !inst->gameLoaded) return;
    std::lock_guard<std::mutex> lock(inst->coreMutex);
    FlushRetroMemoryFilesLocked(inst, false);
}

static uint32_t ApiDiscGetCount(NeoBeetleMetalInstance* inst) {
    if (!inst) return 0;
    if (inst->hasDiskExt && inst->diskExtCb.get_num_images) return inst->diskExtCb.get_num_images();
    if (inst->hasDisk && inst->diskCb.get_num_images) return inst->diskCb.get_num_images();
    return inst->gameLoaded ? 1u : 0u;
}

static uint32_t ApiDiscGetIndex(NeoBeetleMetalInstance* inst) {
    if (!inst) return 0;
    if (inst->hasDiskExt && inst->diskExtCb.get_image_index) return inst->diskExtCb.get_image_index();
    if (inst->hasDisk && inst->diskCb.get_image_index) return inst->diskCb.get_image_index();
    return 0;
}

static int ApiDiscSetIndex(NeoBeetleMetalInstance* inst, uint32_t index) {
    if (!inst || !inst->gameLoaded) return -1;
    std::lock_guard<std::mutex> lock(inst->coreMutex);
    bool ok = false;
    if (inst->hasDiskExt && inst->diskExtCb.set_eject_state && inst->diskExtCb.set_image_index) {
        inst->diskExtCb.set_eject_state(true);
        ok = inst->diskExtCb.set_image_index(index);
        inst->diskExtCb.set_eject_state(false);
    } else if (inst->hasDisk && inst->diskCb.set_eject_state && inst->diskCb.set_image_index) {
        inst->diskCb.set_eject_state(true);
        ok = inst->diskCb.set_image_index(index);
        inst->diskCb.set_eject_state(false);
    } else {
        return -1;
    }
    if (ok) {
        RefreshDiscInfoAndSessionMetaLocked(inst);
        ApplyPortControllerTypeLocked(inst, 0, inst->pads[0].deviceType.load(std::memory_order_relaxed), false);
        ApplyPortControllerTypeLocked(inst, 1, inst->pads[1].deviceType.load(std::memory_order_relaxed), false);
        WriteSessionLogLine(inst, "[beetle-metal] disc_switched index=%u serial=%s",
                            index, inst->discSerial.c_str());
    }
    return ok ? 0 : -1;
}

static int ApiDiscGetLabel(NeoBeetleMetalInstance* inst, uint32_t index, char* buf, size_t cap) {
    if (!inst || !buf || cap == 0) return -1;
    if (inst->hasDiskExt && inst->diskExtCb.get_image_label) {
        return inst->diskExtCb.get_image_label(index, buf, cap) ? 0 : -1;
    }
    std::snprintf(buf, cap, "Disc %u", index + 1u);
    return 0;
}

static void ApiCheatReset(NeoBeetleMetalInstance* inst) {
    if (!inst || !inst->gameLoaded) return;
    std::lock_guard<std::mutex> lock(inst->coreMutex);
    retro_cheat_reset();
}

static void ApiCheatSet(NeoBeetleMetalInstance* inst, uint32_t index, int enabled, const char* code) {
    if (!inst || !inst->gameLoaded || !code) return;
    std::lock_guard<std::mutex> lock(inst->coreMutex);
    retro_cheat_set(index, enabled != 0, code);
}

static void* ApiGetMainRam(NeoBeetleMetalInstance* inst, size_t* out_size) {
    if (!inst || !inst->gameLoaded) return nullptr;
    if (out_size) *out_size = retro_get_memory_size(RETRO_MEMORY_SYSTEM_RAM);
    return retro_get_memory_data(RETRO_MEMORY_SYSTEM_RAM);
}

static int ApiCaptureScreenshot(NeoBeetleMetalInstance*, uint8_t** out_rgba, uint32_t* out_w, uint32_t* out_h) {
    return rhi_metal_host_capture_screenshot(out_rgba, out_w, out_h);
}

static void ApiFreeBuffer(void* ptr) {
    free(ptr);
}

static void ApiGetMetrics(NeoBeetleMetalInstance*, NeoBeetleMetalMetrics* out_metrics) {
    rhi_metal_host_get_metrics(out_metrics);
}

static void ApiNotifyMemoryPressure(NeoBeetleMetalInstance*, uint32_t level) {
    rhi_metal_host_notify_memory_pressure(level);
}

static int ApiGetPortInfo(NeoBeetleMetalInstance* inst, uint32_t port, NeoBeetleMetalPortInfo* out_info) {
    if (!inst || !out_info || port >= 8) return -1;
    FillPortInfo(inst, port, *out_info);
    return 0;
}

static int ApiGetDiscInfo(NeoBeetleMetalInstance* inst, char* serial_buf, size_t serial_cap,
                          char* title_buf, size_t title_cap, uint32_t* out_compat_flags) {
    if (!inst) return -1;
    if (serial_buf && serial_cap > 0) {
        std::snprintf(serial_buf, serial_cap, "%s", inst->discSerial.c_str());
    }
    if (title_buf && title_cap > 0) {
        std::snprintf(title_buf, title_cap, "%s", inst->discTitle.c_str());
    }
    if (out_compat_flags) {
        *out_compat_flags = inst->discCompatFlags;
    }
    return (!inst->discSerial.empty() && inst->discSerial != "unknown") ? 1 : 0;
}

static void ApiNoteHostEvent(NeoBeetleMetalInstance* inst, const char* tag, const char* detail) {
    if (!inst || !tag || !tag[0]) return;
    if (detail && detail[0]) {
        WriteSessionLogLine(inst, "[%s] %s", tag, detail);
    } else {
        WriteSessionLogLine(inst, "[%s]", tag);
    }
}

static const NeoBeetleMetalAPI gCoreAPI = {
    NEO_BEETLE_METAL_ABI_VERSION,
    sizeof(NeoBeetleMetalAPI),
    &ApiCoreVersion,
    &ApiSourceRevision,
    &ApiInstallJit,
    &ApiIsJitInstalled,
    &ApiCreate,
    &ApiDestroy,
    &ApiCreateRenderView,
    &ApiReleaseRenderView,
    &ApiResizeSurface,
    &ApiSetExternalDisplayLayer,
    &ApiSetSlangHook,
    &ApiLoadGame,
    &ApiUnloadGame,
    &ApiReset,
    &ApiSetPaused,
    &ApiIsRunning,
    &ApiUpdateGraphicsConfig,
    &ApiReloadHdTextures,
    &ApiSetControllerType,
    &ApiSetPadState,
    &ApiSetRumbleCallback,
    &ApiSetAudioMuted,
    &ApiSetAudioVolume,
    &ApiSaveStateFile,
    &ApiLoadStateFile,
    &ApiSerializeSize,
    &ApiSerialize,
    &ApiUnserialize,
    &ApiFlushMemcards,
    &ApiDiscGetCount,
    &ApiDiscGetIndex,
    &ApiDiscSetIndex,
    &ApiDiscGetLabel,
    &ApiCheatReset,
    &ApiCheatSet,
    &ApiGetMainRam,
    &ApiCaptureScreenshot,
    &ApiFreeBuffer,
    &ApiGetMetrics,
    &ApiNotifyMemoryPressure,
    &ApiGetPortInfo,
    &ApiGetDiscInfo,
    &ApiNoteHostEvent,
};

} // namespace

extern "C" __attribute__((visibility("default")))
const NeoBeetleMetalAPI* NeoBeetleMetal_GetAPI(uint32_t abi_version) {
    if (abi_version != NEO_BEETLE_METAL_ABI_VERSION) {
        return nullptr;
    }
    return &gCoreAPI;
}
