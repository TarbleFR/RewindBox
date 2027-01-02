// Copyright 2026 RewindBox
// Licensed under GPL-2.0-or-later.
//
// Standalone Native Apple Metal 4 Nintendo 64 Core (MupenMetalCore.framework).
// Drives pinned mupen64plus-core (AArch64 32 MiB W^X new_dynarec JIT +
// cached/pure interpreter fallback) + RSP HLE/CXD4 + GLideN64 on a 100% native
// Apple Metal 4 / Metal 3 RHI + MetalFX Spatial & Frame Interpolation + CoreAudio.
//
// Single exported C symbol: _NeoMupenMetal_GetAPI (zero retro_* exports,
// zero OpenGL/glsm/Vulkan/MoltenVK/Libretro runtime).

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <mach/mach.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstddef>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <pthread.h>
#include <string>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

#include "MupenMetalCoreABI.h"
#include "audio/core_audio_sink.h"
#include "presentation/mtl_presentation.h"
#include "rhi_metal/metal_ContextImpl.h"
#include "rhi_metal/mtl4_context.h"

extern "C" {
#include <libretro.h>
#include <mupen64plus-next_common.h>
#include <libretro_memory.h>
#include "api/m64p_common.h"
#include "api/m64p_config.h"
#include "api/m64p_frontend.h"
#include "api/m64p_plugin.h"
#include "api/m64p_types.h"
#include "api/callbacks.h"
#include "device/device.h"
#include "device/memory/memory.h"
#include "device/pif/pif.h"
#include "device/r4300/r4300_core.h"
#include "device/rcp/ai/ai_controller.h"
#include "device/rcp/vi/vi_controller.h"
#include "main/cheat.h"
#include "main/main.h"
#include "main/mupen64plus.ini.h"
#include "main/rom.h"
#include "main/savestates.h"
#include "main/util.h"
#include "main/version.h"
#include "plugin/plugin.h"
#include "unzip.h"

#ifdef min
#undef min
#endif
#ifdef max
#undef max
#endif

#if defined(NEW_DYNAREC) && defined(REWINDBOX_LIBRETRO_JIT)
#include "RewindBoxLibretroJit.h"
int rewindbox_libretro_jit_install(const RewindBoxLibretroJitV1* jit);
int rb_jit_is_installed(void);
void rb_jit_session_reset(void);
#endif

extern struct device g_dev;
extern unsigned int r4300_emumode;
extern struct cheat_ctx g_cheat_ctx;
extern m64p_rom_header ROM_HEADER;
extern CONTROL Controls[4];
}

#include <Config.h>
#include <DisplayWindow.h>
#include <Graphics/Context.h>

namespace MupenMetal {
void SetMetalDisplayCallbacks(void (*swapCb)(id<MTLTexture>, uint32_t, uint32_t, uint64_t),
                              const char* dataDir, const char* cacheDir);
void SetMetalDisplayResolution(uint32_t width, uint32_t height);
}

// ============================================================================
// Globals Required by Linked mupen64plus-core + GLideN64 Objects (Hidden Visibility)
// ============================================================================

extern "C" {

save_memory_data saved_memory;

static void InternalNoopPollCb(void) {}

// Minimal internal callbacks consumed by mupen64plus-core (never exported)
retro_log_printf_t log_cb = nullptr;
retro_environment_t environ_cb = nullptr;
retro_environment_t environ_clear_thread_waits_cb = nullptr;
retro_audio_sample_batch_t audio_batch_cb = nullptr;
retro_input_poll_t poll_cb = InternalNoopPollCb;

bool libretro_swap_buffer = false;
bool retro_savestate_complete = false;
int  retro_savestate_result = 0;

char* retro_dd_path_img = nullptr;
char* retro_dd_path_rom = nullptr;
char* retro_transferpak_rom_path = nullptr;
char* retro_transferpak_ram_path = nullptr;

void* retro_thread = nullptr;
bool threaded_gl_safe_shutdown = false;

uint32_t CoreOptionCategoriesSupported = 0;
uint32_t CoreOptionUpdateDisplayCbSupported = 0;
uint32_t bilinearMode = 1;
uint32_t EnableHybridFilter = 1;
uint32_t EnableDitheringPattern = 1;
uint32_t RDRAMImageDitheringMode = 0;
uint32_t EnableDitheringQuantization = 1;
uint32_t EnableHWLighting = 0;
uint32_t CorrectTexrectCoords = 1;
uint32_t EnableTexCoordBounds = 1;
uint32_t EnableInaccurateTextureCoordinates = 0;
uint32_t enableNativeResTexrects = 1;
uint32_t enableLegacyBlending = 0;
uint32_t EnableCopyColorToRDRAM = 2;
uint32_t EnableCopyColorFromRDRAM = 0;
uint32_t EnableCopyDepthToRDRAM = 2;
uint32_t AspectRatio = 1;
uint32_t MaxTxCacheSize = 8000;
uint32_t MaxHiResTxVramLimit = 0;
uint32_t txFilterMode = 0;
uint32_t txEnhancementMode = 0;
uint32_t txHiresEnable = 0;
uint32_t txHiresFullAlphaChannel = 1;
uint32_t txFilterIgnoreBG = 0;
uint32_t EnableFXAA = 0;
uint32_t MultiSampling = 0;
uint32_t EnableFragmentDepthWrite = 1;
uint32_t EnableShadersStorage = 0;
uint32_t EnableTextureCache = 1;
uint32_t EnableFBEmulation = 1;
uint32_t EnableFrameDuping = 0;
uint32_t EnableLODEmulation = 1;
uint32_t BackgroundMode = 0;
uint32_t EnableEnhancedTextureStorage = 0;
uint32_t EnableHiResAltCRC = 0;
uint32_t EnableEnhancedHighResStorage = 0;
uint32_t EnableTxCacheCompression = 1;
uint32_t EnableNativeResFactor = 4;
uint32_t EnableN64DepthCompare = 0;
uint32_t EnableThreadedRenderer = 1; // Tells main.c not to invoke co_switch() on exit
uint32_t EnableCopyAuxToRDRAM = 0;
uint32_t GLideN64IniBehaviour = 0;

uint32_t EnableOverscan = 0;
uint32_t OverscanTop = 0;
uint32_t OverscanLeft = 0;
uint32_t OverscanRight = 0;
uint32_t OverscanBottom = 0;

uint32_t EnableFullspeed = 0;
uint32_t CountPerOp = 0;
uint32_t CountPerOpDenomPot = 0;
uint32_t CountPerScanlineOverride = 0;
uint32_t ForceDisableExtraMem = 0;
uint32_t IgnoreTLBExceptions = 0;

int pad_pak_types[4] = {PLUGIN_MEMPAK, PLUGIN_NONE, PLUGIN_NONE, PLUGIN_NONE};
int pad_present[4] = {1, 0, 0, 0};

struct {
    CONTROL* control;
    BUTTONS buttons;
} controller[4] = {};

static uint32_t gRetroScreenW = 1280;
static uint32_t gRetroScreenH = 960;
static int gGamesharkActive = 0;

uint32_t get_retro_screen_width(void) { return gRetroScreenW; }
uint32_t get_retro_screen_height(void) { return gRetroScreenH; }
int event_gameshark_active(void) { return gGamesharkActive; }
void event_set_gameshark(int active) {
    if (!active == !gGamesharkActive) return;
    gGamesharkActive = active ? 1 : 0;
    StateChanged(M64CORE_INPUT_GAMESHARK, gGamesharkActive);
}

// Unused coroutine stub (EnableThreadedRenderer == 1 bypasses co_switch in main.c)
void co_switch(void* /*co*/) {}
void gln64_thr_gl_invoke_command_loop(void) {}
void gln64DestroyGfxContext(void) {}
void gln64ReinitGfxContext(void) {}

} // extern "C"

// ============================================================================
// MupenMetal Session Engine State
// ============================================================================

namespace MupenMetal {

namespace {

struct PortInputState {
    std::atomic<uint32_t> buttons{0};
    std::atomic<int8_t> stickX{0};
    std::atomic<int8_t> stickY{0};
    std::atomic<int> connected{0};
    std::atomic<int> pakType{NEO_N64_PAK_NONE};
    uint8_t lastRumble = 0;
};

struct SavestateRequest {
    bool pending = false;
    bool isSave = false;
    bool done = false;
    bool ok = false;
    std::string path;
};

struct EngineState {
    std::mutex apiMutex;
    std::mutex stateMutex;
    std::condition_variable stateCv;

    bool created = false;
    bool running = false;
    std::atomic<bool> stopRequested{false};
    std::atomic<bool> paused{false};
    std::atomic<bool> fastForward{false};
    std::atomic<bool> configDirty{false};
    std::atomic<bool> pendingReset{false};

    std::string romPath;
    std::string extractedRomPath;
    std::string savesDir;
    std::string statesDir;
    std::string systemDir;
    std::string cacheDir;
    std::string logPath;
    std::string gameName;
    std::string srmPath;

    NeoMupenMetalGraphicsConfig graphicsCfg{};
    bool jitInstalled = false;
    bool jitActive = false;
    uint64_t jitCapacity = 0;
    const NeoMupenMetalJitV1* jitV1 = nullptr;

    std::unique_ptr<MetalRuntime> runtime;
    id<MTLLibrary> metallib = nil;
    id<MTLBinaryArchive> binaryArchive = nil;
    std::string binaryArchivePath;
    std::unique_ptr<MetalPresenter> presenter;
    std::unique_ptr<CoreAudioSink> audioSink;

    pthread_t emuThread{};
    bool emuThreadJoined = true;

    PortInputState ports[4];
    std::mutex rumbleMutex;
    NeoMupenMetalRumbleFn rumbleCb = nullptr;
    void* rumbleUserData = nullptr;

    // Savestate request processed safely on the emulation thread in retro_return()
    std::mutex ssMutex;
    std::condition_variable ssCv;
    SavestateRequest ssReq;

    // Telemetry
    std::atomic<uint64_t> totalNativeFrames{0};
    std::atomic<uint64_t> totalPresentedFrames{0};
    std::atomic<uint64_t> totalInterpolatedFrames{0};
    std::atomic<double> nativeFps{0.0};
    std::atomic<double> presentedFps{0.0};
    std::atomic<double> interpolatedFps{0.0};
    std::atomic<double> frameTimeMs{0.0};
    std::atomic<double> frameTimeP95Ms{0.0};
    std::atomic<uint32_t> internalW{1280};
    std::atomic<uint32_t> internalH{960};
    std::atomic<uint32_t> outputW{0};
    std::atomic<uint32_t> outputH{0};
    std::atomic<bool> metalfxSpatialActive{false};
    std::atomic<bool> fiActive{false};
    char fiStatus[64] = "off";
    char romInternalName[32] = {0};
    char romCrc[24] = {0};

    // Frame timing & pacing (emulation thread only)
    std::chrono::steady_clock::time_point lastViTime{};
    std::chrono::steady_clock::time_point nextFrameDeadline{};
    std::chrono::steady_clock::time_point fpsWindowStart{};
    uint64_t fpsWindowFrames = 0;
    double recentFrameMs[64] = {0};
    uint32_t recentFrameIdx = 0;
    uint32_t recentFrameCount = 0;
    uint32_t autosaveViCounter = 0;
    std::vector<uint8_t> lastSavedSrmHash;
    std::vector<uint8_t> savestateBuf;

    FILE* logFile = nullptr;
    std::mutex logMutex;
};

static EngineState* gEngine = nullptr;
static std::string gSystemDirForEnv = "./";

static void LogLine(const char* fmt, ...) {
    if (!gEngine) return;
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);

    std::lock_guard<std::mutex> lock(gEngine->logMutex);
    if (gEngine->logFile) {
        fprintf(gEngine->logFile, "%s\n", buf);
        fflush(gEngine->logFile);
    }
}

static void EnsureDirRecursive(const std::string& path) {
    if (path.empty()) return;
    @autoreleasepool {
        NSString* ns = [NSString stringWithUTF8String:path.c_str()];
        if (ns.length > 0) {
            [NSFileManager.defaultManager createDirectoryAtPath:ns
                                    withIntermediateDirectories:YES
                                                     attributes:nil
                                                          error:nil];
        }
    }
}

static uint32_t CurrentFootprintMB() {
    task_vm_info_data_t info{};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS) {
        return uint32_t(info.phys_footprint / (1024ull * 1024ull));
    }
    return 0;
}

static uint32_t CurrentThermalState() {
    switch (NSProcessInfo.processInfo.thermalState) {
        case NSProcessInfoThermalStateNominal:  return 0;
        case NSProcessInfoThermalStateFair:     return 1;
        case NSProcessInfoThermalStateSerious:  return 2;
        case NSProcessInfoThermalStateCritical: return 3;
        default:                                return 0;
    }
}

static int MapPakToMupen(uint32_t pak) {
    switch (pak) {
        case NEO_N64_PAK_MEMPAK:   return PLUGIN_MEMPAK;
        case NEO_N64_PAK_RUMBLE:   return PLUGIN_RAW;
        case NEO_N64_PAK_TRANSFER: return PLUGIN_TRANSFER_PAK;
        default:                   return PLUGIN_NONE;
    }
}

static void FormatDefaultSavedMemory() {
    format_sram(saved_memory.sram);
    format_eeprom(saved_memory.eeprom, EEPROM_MAX_SIZE);
    format_flashram(saved_memory.flashram);
    for (int i = 0; i < GAME_CONTROLLERS_COUNT; ++i) {
        uint32_t serial[6] = {
            uint32_t(0x52424E36 + i), 0x10203040u, 0x55AA1234u,
            0xCAFEBABEu, 0x01020304u, uint32_t(0x99887700 + i)
        };
        format_mempak(saved_memory.mempack + i * MEMPAK_SIZE,
                      serial, DEFAULT_MEMPAK_DEVICEID,
                      DEFAULT_MEMPAK_BANKS, DEFAULT_MEMPAK_VERSION);
    }
}

static void LoadCanonicalSrm(EngineState& st) {
    FormatDefaultSavedMemory();
    if (st.srmPath.empty()) return;
    FILE* f = fopen(st.srmPath.c_str(), "rb");
    if (!f) return;
    const size_t n = fread(&saved_memory, 1, sizeof(saved_memory), f);
    fclose(f);
    LogLine("[MupenMetal] Loaded canonical save (%zu / %zu bytes): %s",
            n, sizeof(saved_memory), st.srmPath.c_str());
}

static int FlushCanonicalSrm(EngineState& st) {
    if (st.srmPath.empty()) return -1;
    EnsureDirRecursive(st.savesDir);
    const std::string tmpPath = st.srmPath + ".tmp";
    FILE* f = fopen(tmpPath.c_str(), "wb");
    if (!f) return -2;
    const size_t written = fwrite(&saved_memory, 1, sizeof(saved_memory), f);
    fflush(f);
    fsync(fileno(f));
    fclose(f);
    if (written != sizeof(saved_memory)) {
        unlink(tmpPath.c_str());
        return -3;
    }
    if (rename(tmpPath.c_str(), st.srmPath.c_str()) != 0) {
        unlink(tmpPath.c_str());
        return -4;
    }
    return 0;
}

static bool ReadRomBytesFromFileOrZip(const std::string& path,
                                      const std::string& cacheDir,
                                      std::vector<uint8_t>& outBytes,
                                      std::string& outExtractedPath,
                                      std::string& outErr) {
    auto isZipExt = [](const std::string& p) {
        if (p.size() < 4) return false;
        std::string ext = p.substr(p.size() - 4);
        std::transform(ext.begin(), ext.end(), ext.begin(), ::tolower);
        return ext == ".zip";
    };
    auto isN64Ext = [](const std::string& name) {
        const size_t dot = name.rfind('.');
        if (dot == std::string::npos) return false;
        std::string ext = name.substr(dot + 1);
        std::transform(ext.begin(), ext.end(), ext.begin(), ::tolower);
        return ext == "z64" || ext == "n64" || ext == "v64" || ext == "rom" || ext == "u1" || ext == "bin" || ext == "ndd";
    };

    if (isZipExt(path)) {
        unzFile uf = unzOpen(path.c_str());
        if (!uf) {
            outErr = "Failed to open ZIP archive.";
            return false;
        }
        bool found = false;
        char entryName[512] = {0};
        unz_file_info info{};
        if (unzGoToFirstFile(uf) == UNZ_OK) {
            do {
                if (unzGetCurrentFileInfo(uf, &info, entryName, sizeof(entryName) - 1, nullptr, 0, nullptr, 0) == UNZ_OK) {
                    if (isN64Ext(entryName) && info.uncompressed_size > 0 && info.uncompressed_size <= 128u * 1024u * 1024u) {
                        found = true;
                        break;
                    }
                }
            } while (unzGoToNextFile(uf) == UNZ_OK);
        }
        if (!found || unzOpenCurrentFile(uf) != UNZ_OK) {
            unzClose(uf);
            outErr = "No valid N64 ROM (.z64/.n64/.v64) found inside ZIP archive.";
            return false;
        }
        outBytes.resize(info.uncompressed_size);
        const int rd = unzReadCurrentFile(uf, outBytes.data(), unsigned(outBytes.size()));
        unzCloseCurrentFile(uf);
        unzClose(uf);
        if (rd <= 0 || size_t(rd) != outBytes.size()) {
            outBytes.clear();
            outErr = "Failed to extract N64 ROM from ZIP archive.";
            return false;
        }
        // Cache extracted ROM for RetroAchievements / Cheats header hash lookup
        if (!cacheDir.empty()) {
            const std::string extDir = cacheDir + "/Extracted";
            EnsureDirRecursive(extDir);
            std::string baseName = entryName;
            const size_t slash = baseName.find_last_of("/\\");
            if (slash != std::string::npos) baseName = baseName.substr(slash + 1);
            outExtractedPath = extDir + "/" + baseName;
            FILE* ef = fopen(outExtractedPath.c_str(), "wb");
            if (ef) {
                fwrite(outBytes.data(), 1, outBytes.size(), ef);
                fclose(ef);
            }
        }
        return true;
    }

    FILE* f = fopen(path.c_str(), "rb");
    if (!f) {
        outErr = "Cannot open ROM file.";
        return false;
    }
    fseek(f, 0, SEEK_END);
    const long sz = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (sz <= 0 || sz > 128L * 1024L * 1024L) {
        fclose(f);
        outErr = "ROM file size is invalid or exceeds 128 MiB.";
        return false;
    }
    outBytes.resize(size_t(sz));
    const size_t rd = fread(outBytes.data(), 1, outBytes.size(), f);
    fclose(f);
    if (rd != outBytes.size()) {
        outBytes.clear();
        outErr = "Short read while loading ROM file.";
        return false;
    }
    return true;
}

static void SyncConfigGlobalsFromGraphics(const NeoMupenMetalGraphicsConfig& cfg) {
    const uint32_t scale = std::clamp<uint32_t>(cfg.resolution_scale, 1u, 12u);
    EnableNativeResFactor = scale;
    switch (cfg.aspect_mode) {
        case NEO_N64_ASPECT_16_9_ADJUSTED:
            AspectRatio = 3; // Config::aAdjust43
            gRetroScreenW = 426u * scale;
            gRetroScreenH = 240u * scale;
            break;
        case NEO_N64_ASPECT_16_9_STRETCH:
            AspectRatio = 0; // Config::aStretch
            gRetroScreenW = 426u * scale;
            gRetroScreenH = 240u * scale;
            break;
        default:
            AspectRatio = 1; // Config::a43
            gRetroScreenW = 320u * scale;
            gRetroScreenH = 240u * scale;
            break;
    }
    // Cap internal target to 3840x2880 (max safe iOS Apple GPU render target)
    gRetroScreenW = std::clamp<uint32_t>(gRetroScreenW, 320u, 3840u);
    gRetroScreenH = std::clamp<uint32_t>(gRetroScreenH, 240u, 2880u);
    SetMetalDisplayResolution(gRetroScreenW, gRetroScreenH);

    MultiSampling = (cfg.msaa_samples >= 4u) ? 4u : ((cfg.msaa_samples >= 2u) ? 2u : 0u);
    bilinearMode = (cfg.bilinear_mode == NEO_N64_BILINEAR_3POINT) ? 0u : 1u;
    EnableHybridFilter = cfg.hybrid_filter ? 1u : 0u;
    EnableDitheringPattern = cfg.dithering_pattern ? 1u : 0u;
    EnableDitheringQuantization = cfg.dithering_quantization ? 1u : 0u;
    EnableHWLighting = cfg.hw_lighting ? 1u : 0u;
    EnableLODEmulation = cfg.lod_emulation ? 1u : 0u;
    EnableFBEmulation = cfg.fb_emulation ? 1u : 0u;
    enableNativeResTexrects = std::min<uint32_t>(cfg.native_res_texrects, 2u);
    EnableCopyColorToRDRAM = std::min<uint32_t>(cfg.copy_color_to_rdram, 2u);
    EnableCopyColorFromRDRAM = cfg.copy_color_from_rdram ? 1u : 0u;
    EnableCopyDepthToRDRAM = std::min<uint32_t>(cfg.copy_depth_to_rdram, 2u);
    EnableCopyAuxToRDRAM = cfg.copy_aux_to_rdram ? 1u : 0u;
    enableLegacyBlending = cfg.legacy_blending ? 1u : 0u;
    EnableFragmentDepthWrite = cfg.fragment_depth_write ? 1u : 0u;
    EnableTexCoordBounds = cfg.tex_coord_bounds ? 1u : 0u;
    EnableOverscan = cfg.overscan_enabled ? 1u : 0u;
    OverscanTop = std::min<uint32_t>(cfg.overscan_top, 50u);
    OverscanBottom = std::min<uint32_t>(cfg.overscan_bottom, 50u);
    OverscanLeft = std::min<uint32_t>(cfg.overscan_left, 50u);
    OverscanRight = std::min<uint32_t>(cfg.overscan_right, 50u);
    EnableFullspeed = cfg.fullspeed_vi ? 1u : 0u;
    CountPerOp = cfg.fullspeed_vi ? 1u : std::min<uint32_t>(cfg.count_per_op, 4u);
    ForceDisableExtraMem = cfg.expansion_pak ? 0u : 1u;
    EnableFXAA = 0; // Handled cleanly in MetalPresenter post-filter stage
    EnableShadersStorage = 0; // Handled natively via Apple MTLBinaryArchive
    EnableN64DepthCompare = 0;

    for (int i = 0; i < 4; ++i) {
        pad_pak_types[i] = MapPakToMupen(cfg.pak_type[i]);
        if (controller[i].control) {
            controller[i].control->Plugin = pad_pak_types[i];
        }
    }
}

static void OnGLideN64SwapFrame(id<MTLTexture> tex, uint32_t width, uint32_t height, uint64_t syncValue) {
    EngineState* st = gEngine;
    if (!st || !st->presenter || !tex) return;
    st->internalW.store(width, std::memory_order_relaxed);
    st->internalH.store(height, std::memory_order_relaxed);

    PresentMetrics pm{};
    st->presenter->Present(tex, width, height, syncValue, pm);

    st->totalPresentedFrames.fetch_add(1, std::memory_order_relaxed);
    st->presentedFps.store(pm.presentedFps, std::memory_order_relaxed);
    st->interpolatedFps.store(pm.interpolatedFps, std::memory_order_relaxed);
    st->outputW.store(pm.outputWidth, std::memory_order_relaxed);
    st->outputH.store(pm.outputHeight, std::memory_order_relaxed);
    st->metalfxSpatialActive.store(pm.metalfxSpatialActive, std::memory_order_relaxed);
    st->fiActive.store(pm.fiActive, std::memory_order_relaxed);
    snprintf(st->fiStatus, sizeof(st->fiStatus), "%s", pm.fiStatus);
}

static void N64DebugCallback(void* /*ctx*/, int level, const char* msg) {
    if (!msg) return;
    if (level <= M64MSG_WARNING) {
        LogLine("[m64p:%d] %s", level, msg);
    }
}

static void N64StateCallback(void* /*ctx*/, m64p_core_param paramType, int newValue) {
    if (paramType == M64CORE_STATE_LOADCOMPLETE || paramType == M64CORE_STATE_SAVECOMPLETE) {
        retro_savestate_complete = true;
        retro_savestate_result = newValue;
    }
}

static bool InternalEnvironCb(unsigned cmd, void* data) {
    if (cmd == RETRO_ENVIRONMENT_GET_SYSTEM_DIRECTORY && data) {
        *static_cast<const char**>(data) = gSystemDirForEnv.c_str();
        return true;
    }
    return false;
}

static void InternalLogCb(enum retro_log_level level, const char* fmt, ...) {
    if (!fmt || level < RETRO_LOG_WARN) return;
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    LogLine("[core] %s", buf);
}

static void ProcessSavestateIfPending(EngineState& st) {
    SavestateRequest local;
    {
        std::lock_guard<std::mutex> lk(st.ssMutex);
        if (!st.ssReq.pending) return;
        local = st.ssReq;
    }

    const size_t stateSize = 16788288u + 1024u + 4u + 4096u;
    if (st.savestateBuf.size() < stateSize) {
        st.savestateBuf.resize(stateSize, 0);
    }

    bool ok = false;
    if (local.isSave) {
        std::memset(st.savestateBuf.data(), 0, stateSize);
        if (savestates_save_m64p(&g_dev, st.savestateBuf.data()) != 0) {
            EnsureDirRecursive(st.statesDir);
            const std::string tmp = local.path + ".tmp";
            FILE* f = fopen(tmp.c_str(), "wb");
            if (f) {
                const size_t w = fwrite(st.savestateBuf.data(), 1, stateSize, f);
                fflush(f);
                fclose(f);
                if (w == stateSize && rename(tmp.c_str(), local.path.c_str()) == 0) {
                    ok = true;
                } else {
                    unlink(tmp.c_str());
                }
            }
        }
    } else {
        FILE* f = fopen(local.path.c_str(), "rb");
        if (f) {
            fseek(f, 0, SEEK_END);
            const long sz = ftell(f);
            fseek(f, 0, SEEK_SET);
            if (sz > 0 && size_t(sz) <= stateSize) {
                std::memset(st.savestateBuf.data(), 0, stateSize);
                const size_t rd = fread(st.savestateBuf.data(), 1, size_t(sz), f);
                if (rd == size_t(sz)) {
                    ok = (savestates_load_m64p(&g_dev, st.savestateBuf.data()) != 0);
                }
            }
            fclose(f);
        }
    }

    {
        std::lock_guard<std::mutex> lk(st.ssMutex);
        st.ssReq.pending = false;
        st.ssReq.done = true;
        st.ssReq.ok = ok;
    }
    st.ssCv.notify_all();
}

static void* EmulationThreadMain(void* arg) {
    auto* st = static_cast<EngineState*>(arg);
    pthread_setname_np("MupenMetal.Emulation");
    @autoreleasepool {
        st->lastViTime = std::chrono::steady_clock::now();
        st->nextFrameDeadline = st->lastViTime;
        st->fpsWindowStart = st->lastViTime;

        LogLine("[MupenMetal] Emulation thread starting M64CMD_EXECUTE (cpu=%u rsp=%u jit=%d)",
                r4300_emumode, unsigned(current_rsp_type), st->jitActive ? 1 : 0);

        CoreDoCommand(M64CMD_EXECUTE, 0, nullptr);

        LogLine("[MupenMetal] M64CMD_EXECUTE returned cleanly");
        FlushCanonicalSrm(*st);
    }
    return nullptr;
}

} // namespace

} // namespace MupenMetal

// ============================================================================
// Native Mupen64Plus Hooks (VI Return, Direct Audio, Direct 4-Port Controller)
// ============================================================================

extern "C" {

// Called once per N64 Vertical Interrupt (VI) from mupen64plus-core/src/main/main.c
void retro_return(void) {
    auto* st = MupenMetal::gEngine;
    if (!st) return;

    // Handle pending savestate safely at VI boundary
    MupenMetal::ProcessSavestateIfPending(*st);

    // Handle reset request
    if (st->pendingReset.exchange(false, std::memory_order_acq_rel)) {
        CoreDoCommand(M64CMD_RESET, 0, nullptr);
        if (st->audioSink) st->audioSink->Flush();
    }

    // Handle live resolution / GLideN64 config updates safely on emu thread
    if (st->configDirty.exchange(false, std::memory_order_acq_rel)) {
        NeoMupenMetalGraphicsConfig copyCfg{};
        {
            std::lock_guard<std::mutex> lk(st->apiMutex);
            copyCfg = st->graphicsCfg;
        }
        const uint32_t oldW = gRetroScreenW;
        const uint32_t oldH = gRetroScreenH;
        const uint32_t oldFactor = EnableNativeResFactor;
        const uint32_t oldMsaa = MultiSampling;
        MupenMetal::SyncConfigGlobalsFromGraphics(copyCfg);
        if (oldW != gRetroScreenW || oldH != gRetroScreenH ||
            oldFactor != EnableNativeResFactor || oldMsaa != MultiSampling) {
            Config_LoadConfig();
            dwnd().setWindowSize(gRetroScreenW, gRetroScreenH);
            dwnd().resizeWindow();
        }
    }

    // Handle pause loop cleanly (releases CPU & stops audio)
    if (st->paused.load(std::memory_order_acquire) && !st->stopRequested.load(std::memory_order_acquire)) {
        std::unique_lock<std::mutex> lk(st->stateMutex);
        st->stateCv.wait(lk, [&] {
            return !st->paused.load(std::memory_order_acquire) ||
                   st->stopRequested.load(std::memory_order_acquire) ||
                   st->ssReq.pending;
        });
        st->lastViTime = std::chrono::steady_clock::now();
        st->nextFrameDeadline = st->lastViTime;
        if (st->ssReq.pending) {
            lk.unlock();
            MupenMetal::ProcessSavestateIfPending(*st);
        }
    }

    if (st->stopRequested.load(std::memory_order_acquire)) {
        return;
    }

    // Telemetry: measure native VI frametime & FPS
    const auto now = std::chrono::steady_clock::now();
    const double dtMs = std::chrono::duration<double, std::milli>(now - st->lastViTime).count();
    st->lastViTime = now;

    st->totalNativeFrames.fetch_add(1, std::memory_order_relaxed);
    ++st->fpsWindowFrames;
    if (dtMs > 0.1 && dtMs < 500.0) {
        st->frameTimeMs.store(dtMs, std::memory_order_relaxed);
        st->recentFrameMs[st->recentFrameIdx] = dtMs;
        st->recentFrameIdx = (st->recentFrameIdx + 1u) & 63u;
        if (st->recentFrameCount < 64u) ++st->recentFrameCount;
    }

    const double winSec = std::chrono::duration<double>(now - st->fpsWindowStart).count();
    if (winSec >= 0.5) {
        st->nativeFps.store(double(st->fpsWindowFrames) / winSec, std::memory_order_relaxed);
        st->fpsWindowStart = now;
        st->fpsWindowFrames = 0;

        if (st->recentFrameCount > 0) {
            double sorted[64];
            std::memcpy(sorted, st->recentFrameMs, st->recentFrameCount * sizeof(double));
            std::sort(sorted, sorted + st->recentFrameCount);
            const uint32_t idx95 = std::min(st->recentFrameCount - 1u, (st->recentFrameCount * 95u) / 100u);
            st->frameTimeP95Ms.store(sorted[idx95], std::memory_order_relaxed);
        }
    }

    // Periodic canonical save flush (~every 5 seconds at 60 Hz)
    if (++st->autosaveViCounter >= 300u) {
        st->autosaveViCounter = 0;
        MupenMetal::FlushCanonicalSrm(*st);
    }

    // Frame pacing at native console rate (NTSC 60 Hz / PAL 50 Hz), uncapped during Fast Forward
    if (!st->fastForward.load(std::memory_order_relaxed)) {
        const double targetHz = (ROM_PARAMS.systemtype == SYSTEM_PAL) ? 50.0 : 59.94;
        const auto framePeriod = std::chrono::microseconds(int64_t(1000000.0 / targetHz));
        st->nextFrameDeadline += framePeriod;
        const auto afterNow = std::chrono::steady_clock::now();
        if (st->nextFrameDeadline > afterNow) {
            const auto sleepDur = st->nextFrameDeadline - afterNow;
            if (sleepDur < std::chrono::milliseconds(50)) {
                struct timespec req{};
                const auto ns = std::chrono::duration_cast<std::chrono::nanoseconds>(sleepDur).count();
                req.tv_sec = time_t(ns / 1000000000LL);
                req.tv_nsec = long(ns % 1000000000LL);
                nanosleep(&req, nullptr);
            } else {
                st->nextFrameDeadline = afterNow;
            }
        } else if ((afterNow - st->nextFrameDeadline) > std::chrono::milliseconds(50)) {
            st->nextFrameDeadline = afterNow;
        }
    } else {
        st->nextFrameDeadline = std::chrono::steady_clock::now();
    }
}

// --- Direct Native CoreAudio Plugin Interface ---

void init_audio_libretro(unsigned /*max_frames*/) {}
void deinit_audio_libretro(void) {}

void set_audio_format_via_libretro(void* user_data, unsigned int frequency) {
    (void)user_data;
    if (MupenMetal::gEngine && MupenMetal::gEngine->audioSink) {
        MupenMetal::gEngine->audioSink->SetInputSampleRate(frequency);
    }
}

void push_audio_samples_via_libretro(void* user_data, const void* buffer, size_t size) {
    (void)user_data;
    if (MupenMetal::gEngine && MupenMetal::gEngine->audioSink) {
        MupenMetal::gEngine->audioSink->PushN64AiBuffer(buffer, size);
    }
}

// --- Direct Native 4-Port N64 Controller Plugin Interface ---

EXPORT m64p_error CALL inputPluginGetVersion(m64p_plugin_type* PluginType, int* PluginVersion,
                                             int* APIVersion, const char** PluginNamePtr, int* Capabilities) {
    if (PluginType) *PluginType = M64PLUGIN_INPUT;
    if (PluginVersion) *PluginVersion = 0x020000;
    if (APIVersion) *APIVersion = 0x020001;
    if (PluginNamePtr) *PluginNamePtr = "MupenMetal Native Input";
    if (Capabilities) *Capabilities = 0;
    return M64ERR_SUCCESS;
}

EXPORT void CALL inputInitiateControllers(CONTROL_INFO ControlInfo) {
    for (int i = 0; i < 4; ++i) {
        controller[i].control = ControlInfo.Controls + i;
        controller[i].control->Present = pad_present[i];
        controller[i].control->RawData = 0;
        controller[i].control->Plugin = pad_pak_types[i];
    }
}

EXPORT void CALL inputGetKeys_default(int Control, BUTTONS* Keys) {
    if (!Keys || Control < 0 || Control >= 4) return;
    Keys->Value = 0;
    auto* st = MupenMetal::gEngine;
    if (!st) return;

    const uint32_t mask = st->ports[Control].buttons.load(std::memory_order_relaxed);
    Keys->R_DPAD    = (mask & NEO_N64_BTN_RIGHT)   ? 1 : 0;
    Keys->L_DPAD    = (mask & NEO_N64_BTN_LEFT)    ? 1 : 0;
    Keys->D_DPAD    = (mask & NEO_N64_BTN_DOWN)    ? 1 : 0;
    Keys->U_DPAD    = (mask & NEO_N64_BTN_UP)      ? 1 : 0;
    Keys->START_BUTTON = (mask & NEO_N64_BTN_START)? 1 : 0;
    Keys->Z_TRIG    = (mask & NEO_N64_BTN_Z)       ? 1 : 0;
    Keys->B_BUTTON  = (mask & NEO_N64_BTN_B)       ? 1 : 0;
    Keys->A_BUTTON  = (mask & NEO_N64_BTN_A)       ? 1 : 0;
    Keys->R_CBUTTON = (mask & NEO_N64_BTN_C_RIGHT) ? 1 : 0;
    Keys->L_CBUTTON = (mask & NEO_N64_BTN_C_LEFT)  ? 1 : 0;
    Keys->D_CBUTTON = (mask & NEO_N64_BTN_C_DOWN)  ? 1 : 0;
    Keys->U_CBUTTON = (mask & NEO_N64_BTN_C_UP)    ? 1 : 0;
    Keys->R_TRIG    = (mask & NEO_N64_BTN_R)       ? 1 : 0;
    Keys->L_TRIG    = (mask & NEO_N64_BTN_L)       ? 1 : 0;
    Keys->X_AXIS    = st->ports[Control].stickX.load(std::memory_order_relaxed);
    Keys->Y_AXIS    = st->ports[Control].stickY.load(std::memory_order_relaxed);
}

EXPORT void CALL inputControllerCommand(int Control, unsigned char* Command) {
    if (Control < 0 || Control >= 4 || !Command) return;
    auto* st = MupenMetal::gEngine;
    if (!st) return;

    // Handle Rumble Pak write (0x03 = RD_WRITEPAK, addr 0xC000)
    if (Command[2] == 0x03) {
        const uint16_t addr = uint16_t((Command[3] << 8) | (Command[4] & 0xE0));
        if (addr == 0xC000) {
            const uint8_t active = (Command[5] != 0) ? 1u : 0u;
            if (st->ports[Control].lastRumble != active) {
                st->ports[Control].lastRumble = active;
                std::lock_guard<std::mutex> lk(st->rumbleMutex);
                if (st->rumbleCb) {
                    st->rumbleCb(st->rumbleUserData, uint32_t(Control), active);
                }
            }
        }
    }
}

EXPORT void CALL inputReadController(int Control, unsigned char* Command) {
    inputControllerCommand(Control, Command);
}

EXPORT int CALL inputRomOpen(void) { return 1; }
EXPORT void CALL inputRomClosed(void) {}

int egcvip_is_connected(void* opaque, int* /*pak*/) {
    const int ch = *static_cast<int*>(opaque);
    return (ch >= 0 && ch < 4) ? Controls[ch].Present : 0;
}

uint32_t egcvip_get_input(void* opaque) {
    BUTTONS keys{};
    const int ch = *static_cast<int*>(opaque);
    inputGetKeys_default(ch, &keys);
    return keys.Value;
}

} // extern "C"

// ============================================================================
// C ABI Implementation (_NeoMupenMetal_GetAPI)
// ============================================================================

namespace {

static id<MTLLibrary> LoadBundledMetallib(id<MTLDevice> dev) {
    if (!dev) return nil;
    NSBundle* bundle = [NSBundle bundleWithIdentifier:@"com.neogamelab.neostation.MupenMetalCore"];
    if (!bundle) {
        NSString* fwPath = [NSBundle.mainBundle.privateFrameworksPath
            stringByAppendingPathComponent:@"MupenMetalCore.framework"];
        bundle = [NSBundle bundleWithPath:fwPath];
    }
    NSURL* libUrl = [bundle URLForResource:@"default" withExtension:@"metallib"];
    if (!libUrl) return nil;
    NSError* err = nil;
    return [dev newLibraryWithURL:libUrl error:&err];
}

static id<MTLBinaryArchive> LoadOrCreateBinaryArchive(id<MTLDevice> dev, const std::string& cacheDir,
                                                      std::string& outPath) {
    if (!dev || cacheDir.empty()) return nil;
    MupenMetal::EnsureDirRecursive(cacheDir);
    outPath = cacheDir + "/mupen_metal_pso_v1.metallib.archive";
    MTLBinaryArchiveDescriptor* desc = [[MTLBinaryArchiveDescriptor alloc] init];
    NSString* nsPath = [NSString stringWithUTF8String:outPath.c_str()];
    if ([NSFileManager.defaultManager isReadableFileAtPath:nsPath]) {
        desc.url = [NSURL fileURLWithPath:nsPath];
    }
    NSError* err = nil;
    id<MTLBinaryArchive> arch = [dev newBinaryArchiveWithDescriptor:desc error:&err];
    if (!arch && desc.url != nil) {
        desc.url = nil;
        arch = [dev newBinaryArchiveWithDescriptor:desc error:&err];
    }
    return arch;
}

static int ApiQueryCapabilities(NeoMupenMetalCapabilities* outCaps) {
    if (!outCaps) return -1;
    std::memset(outCaps, 0, sizeof(*outCaps));
    outCaps->abi_version = NEO_MUPEN_METAL_ABI_VERSION;
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    auto info = MupenMetal::MetalRuntime::ProbeCapabilities(dev);
    outCaps->metal_family = info.metalFamily;
    outCaps->metal4_supported = info.metal4Supported ? 1 : 0;
    outCaps->metal4_active = info.metal4Supported ? 1 : 0;
    outCaps->metalfx_spatial_supported = info.metalfxSpatialSupported ? 1 : 0;
    outCaps->metalfx_fi_supported = info.metalfxFiSupported ? 1 : 0;
#if defined(NEW_DYNAREC) && defined(REWINDBOX_LIBRETRO_JIT)
    outCaps->jit_compiled = 1;
#else
    outCaps->jit_compiled = 0;
#endif
    outCaps->max_msaa_samples = info.maxMsaaSamples;
    snprintf(outCaps->metal_device_name, sizeof(outCaps->metal_device_name), "%s", info.deviceName);
    snprintf(outCaps->core_version, sizeof(outCaps->core_version), "MupenMetal-4.0-GLideN64");
    return 0;
}

static void ApiDestroy(void);

static int ApiCreate(const NeoMupenMetalSessionConfig* cfg, char* errBuf, size_t errBufLen) {
    auto setErr = [&](const char* msg) {
        if (errBuf && errBufLen > 0) snprintf(errBuf, errBufLen, "%s", msg ? msg : "unknown error");
    };
    if (!cfg || !cfg->rom_path || cfg->rom_path[0] == '\0') {
        setErr("Missing ROM path.");
        return -1;
    }

    if (MupenMetal::gEngine) {
        ApiDestroy();
    }

    auto* st = new MupenMetal::EngineState();
    MupenMetal::gEngine = st;

    st->romPath = cfg->rom_path;
    st->savesDir = cfg->saves_dir ? cfg->saves_dir : "";
    st->statesDir = cfg->states_dir ? cfg->states_dir : "";
    st->systemDir = cfg->system_dir ? cfg->system_dir : "";
    st->cacheDir = cfg->cache_dir ? cfg->cache_dir : "";
    st->logPath = cfg->log_path ? cfg->log_path : "";
    st->gameName = (cfg->game_name && cfg->game_name[0]) ? cfg->game_name : "n64_game";
    st->graphicsCfg = cfg->graphics;
    if (st->graphicsCfg.resolution_scale == 0) st->graphicsCfg.resolution_scale = 4;
    if (st->graphicsCfg.saturation <= 0.0f) st->graphicsCfg.saturation = 1.0f;
    if (st->graphicsCfg.contrast <= 0.0f) st->graphicsCfg.contrast = 1.0f;
    if (st->graphicsCfg.gamma <= 0.0f) st->graphicsCfg.gamma = 1.0f;

    if (!st->logPath.empty()) {
        const size_t sl = st->logPath.find_last_of('/');
        if (sl != std::string::npos) MupenMetal::EnsureDirRecursive(st->logPath.substr(0, sl));
        st->logFile = fopen(st->logPath.c_str(), "w");
    }

    MupenMetal::EnsureDirRecursive(st->savesDir);
    MupenMetal::EnsureDirRecursive(st->statesDir);
    MupenMetal::EnsureDirRecursive(st->systemDir);
    MupenMetal::EnsureDirRecursive(st->cacheDir);

    // Ensure Mupen64plus/ subfolder exists and write mupen64plus.ini for ROM database settings
    std::string mupenSysDir = st->systemDir;
    if (!mupenSysDir.empty() && mupenSysDir.back() != '/') mupenSysDir += '/';
    MupenMetal::gSystemDirForEnv = mupenSysDir;
    const std::string subIniDir = mupenSysDir + "Mupen64plus";
    MupenMetal::EnsureDirRecursive(subIniDir);
    {
        const std::string iniPath = subIniDir + "/mupen64plus.ini";
        FILE* iniF = fopen(iniPath.c_str(), "wb");
        if (iniF) {
            fputs(inifile, iniF);
            fclose(iniF);
        }
    }

    // Canonical shared .srm path (identical to Libretro Mupen64Plus-Next)
    st->srmPath = st->savesDir.empty() ? "" : (st->savesDir + "/" + st->gameName + ".srm");

    // 1. Initialize Apple Metal 4 / Metal 3 Runtime
    st->runtime = std::make_unique<MupenMetal::MetalRuntime>();
    if (!st->runtime->Init()) {
        setErr("Failed to initialize Apple Metal device.");
        ApiDestroy();
        return -2;
    }
    st->metallib = LoadBundledMetallib(st->runtime->Device());
    if (!st->metallib) {
        setErr("Failed to load bundled default.metallib from MupenMetalCore.framework.");
        ApiDestroy();
        return -3;
    }
    st->binaryArchive = LoadOrCreateBinaryArchive(st->runtime->Device(), st->cacheDir, st->binaryArchivePath);

    MupenMetal::MetalContextImpl::SetSharedRuntime(st->runtime.get(), st->metallib, st->binaryArchive);
    MupenMetal::SetMetalDisplayCallbacks(MupenMetal::OnGLideN64SwapFrame,
                                         subIniDir.c_str(),
                                         st->cacheDir.empty() ? subIniDir.c_str() : st->cacheDir.c_str());

    st->presenter = std::make_unique<MupenMetal::MetalPresenter>(st->runtime.get(), st->metallib, st->binaryArchive);
    if (cfg->metal_layer) {
        CAMetalLayer* layer = (__bridge CAMetalLayer*)cfg->metal_layer;
        st->presenter->SetMainLayer(layer, cfg->surface_width, cfg->surface_height,
                                    cfg->is_portrait != 0, cfg->max_display_hz);
    }
    st->presenter->ApplyConfig(st->graphicsCfg);

    st->audioSink = std::make_unique<MupenMetal::CoreAudioSink>();
    st->audioSink->Start(44100.0);

    // 2. Wire ARM64 32 MiB W^X JIT (with automatic Cached Interpreter fallback)
    st->jitV1 = cfg->jit;
    st->jitInstalled = false;
    st->jitActive = false;
#if defined(NEW_DYNAREC) && defined(REWINDBOX_LIBRETRO_JIT)
    rb_jit_session_reset();
    if (cfg->jit && cfg->jit->allocate && cfg->jit->flush && cfg->jit->available &&
        cfg->graphics.cpu_mode != NEO_N64_CPU_CACHED_INTERP &&
        cfg->graphics.cpu_mode != NEO_N64_CPU_PURE_INTERP) {
        RewindBoxLibretroJitV1 rb{};
        rb.version = REWINDBOX_LIBRETRO_JIT_VERSION;
        rb.structBytes = sizeof(RewindBoxLibretroJitV1);
        rb.pageBytes = cfg->jit->page_bytes;
        rb.capacity = cfg->jit->capacity;
        rb.allocate = cfg->jit->allocate;
        rb.flush = cfg->jit->flush;
        rb.available = cfg->jit->available;
        if (rewindbox_libretro_jit_install(&rb) == 0) {
            st->jitInstalled = true;
            st->jitCapacity = cfg->jit->capacity;
        }
    }
#endif

    if (cfg->graphics.cpu_mode == NEO_N64_CPU_PURE_INTERP) {
        r4300_emumode = EMUMODE_PURE_INTERPRETER;
    } else if (cfg->graphics.cpu_mode == NEO_N64_CPU_CACHED_INTERP) {
        r4300_emumode = EMUMODE_INTERPRETER;
    } else if (st->jitInstalled) {
        r4300_emumode = EMUMODE_DYNAREC;
        st->jitActive = true;
    } else {
        r4300_emumode = EMUMODE_INTERPRETER;
    }

    // 3. Configure Mupen64Plus core + GLideN64 Metal 4 + RSP plugin
    environ_cb = MupenMetal::InternalEnvironCb;
    log_cb = MupenMetal::InternalLogCb;

    st->ports[0].connected.store(1, std::memory_order_relaxed);
    pad_present[0] = 1;
    for (int i = 1; i < 4; ++i) {
        st->ports[i].connected.store(0, std::memory_order_relaxed);
        pad_present[i] = 0;
    }
    MupenMetal::SyncConfigGlobalsFromGraphics(st->graphicsCfg);

    const m64p_error startupErr = CoreStartup(FRONTEND_API_VERSION, ".", ".", nullptr,
                                              MupenMetal::N64DebugCallback, nullptr,
                                              MupenMetal::N64StateCallback);
    if (startupErr != M64ERR_SUCCESS && startupErr != M64ERR_ALREADY_INIT) {
        setErr("Mupen64Plus CoreStartup failed.");
        ApiDestroy();
        return -4;
    }

    // Load ROM bytes (plain or ZIP)
    std::vector<uint8_t> romBytes;
    std::string romErr;
    if (!MupenMetal::ReadRomBytesFromFileOrZip(st->romPath, st->cacheDir, romBytes,
                                               st->extractedRomPath, romErr)) {
        setErr(romErr.c_str());
        ApiDestroy();
        return -5;
    }

    MupenMetal::LoadCanonicalSrm(*st);

    if (CoreDoCommand(M64CMD_ROM_OPEN, int(romBytes.size()), romBytes.data()) != M64ERR_SUCCESS) {
        setErr("Mupen64Plus rejected the N64 ROM image.");
        ApiDestroy();
        return -6;
    }
    romBytes.clear();
    romBytes.shrink_to_fit();

    if (CoreDoCommand(M64CMD_ROM_GET_HEADER, sizeof(ROM_HEADER), &ROM_HEADER) == M64ERR_SUCCESS) {
        char nameBuf[21] = {0};
        std::memcpy(nameBuf, ROM_HEADER.Name, 20);
        for (int i = 19; i >= 0 && (nameBuf[i] == ' ' || nameBuf[i] == '\0'); --i) nameBuf[i] = '\0';
        snprintf(st->romInternalName, sizeof(st->romInternalName), "%s", nameBuf);
        snprintf(st->romCrc, sizeof(st->romCrc), "%08X-%08X",
                 uint32_t(ROM_HEADER.CRC1), uint32_t(ROM_HEADER.CRC2));
    }

    // Connect RDP (GLideN64 Metal 4) and RSP (HLE or CXD4 LLE)
    plugin_connect_rdp_api(RDP_PLUGIN_GLIDEN64);
#if defined(HAVE_LLE)
    if (st->graphicsCfg.rsp_mode == NEO_N64_RSP_CXD4) {
        plugin_connect_rsp_api(RSP_PLUGIN_CXD4);
    } else {
        plugin_connect_rsp_api(RSP_PLUGIN_HLE);
    }
#else
    plugin_connect_rsp_api(RSP_PLUGIN_HLE);
#endif
    plugin_connect_all();

    st->created = true;
    MupenMetal::LogLine(
        "[MupenMetal] Created session: rom=%s crc=%s metal4=%d cpu=%s rsp=%s res=%ux%u (%ux)",
        st->romInternalName, st->romCrc,
        st->runtime->IsMetal4Active() ? 1 : 0,
        st->jitActive ? "dynarec-arm64" : (r4300_emumode == EMUMODE_PURE_INTERPRETER ? "pure-interp" : "cached-interp"),
        (current_rsp_type == RSP_PLUGIN_CXD4) ? "cxd4" : "hle",
        gRetroScreenW, gRetroScreenH, EnableNativeResFactor);
    return 0;
}

static int ApiStart(char* errBuf, size_t errBufLen) {
    auto* st = MupenMetal::gEngine;
    if (!st || !st->created) {
        if (errBuf && errBufLen > 0) snprintf(errBuf, errBufLen, "Engine not created.");
        return -1;
    }
    if (st->running) return 0;

    st->stopRequested.store(false, std::memory_order_release);
    st->paused.store(false, std::memory_order_release);
    st->running = true;
    st->emuThreadJoined = false;

    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, 8u * 1024u * 1024u); // 8 MiB stack for GLideN64/dynarec
    const int rc = pthread_create(&st->emuThread, &attr, MupenMetal::EmulationThreadMain, st);
    pthread_attr_destroy(&attr);
    if (rc != 0) {
        st->running = false;
        st->emuThreadJoined = true;
        if (errBuf && errBufLen > 0) snprintf(errBuf, errBufLen, "Failed to start emulation thread.");
        return -2;
    }
    return 0;
}

static void ApiDestroy(void) {
    auto* st = MupenMetal::gEngine;
    if (!st) return;

    if (st->running) {
        st->stopRequested.store(true, std::memory_order_release);
        st->paused.store(false, std::memory_order_release);
        st->stateCv.notify_all();
        CoreDoCommand(M64CMD_STOP, 0, nullptr);
        if (!st->emuThreadJoined) {
            pthread_join(st->emuThread, nullptr);
            st->emuThreadJoined = true;
        }
        st->running = false;
    }

    if (st->created) {
        MupenMetal::FlushCanonicalSrm(*st);
        CoreDoCommand(M64CMD_ROM_CLOSE, 0, nullptr);
        CoreShutdown();
        st->created = false;
    }

#if defined(NEW_DYNAREC) && defined(REWINDBOX_LIBRETRO_JIT)
    rb_jit_session_reset();
#endif

    // Persist compiled Apple MTLBinaryArchive to disk for instant PSO startup next launch
    if (st->binaryArchive && !st->binaryArchivePath.empty()) {
        @autoreleasepool {
            NSURL* url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:st->binaryArchivePath.c_str()]];
            [st->binaryArchive serializeToURL:url error:nil];
        }
    }

    if (st->audioSink) {
        st->audioSink->Stop();
        st->audioSink.reset();
    }
    st->presenter.reset();
    MupenMetal::MetalContextImpl::SetSharedRuntime(nullptr, nil, nil);
    if (st->runtime) {
        st->runtime->Shutdown();
        st->runtime.reset();
    }
    st->binaryArchive = nil;
    st->metallib = nil;

    if (st->logFile) {
        fclose(st->logFile);
        st->logFile = nullptr;
    }

    MupenMetal::gEngine = nullptr;
    delete st;
}

static void ApiSetPaused(int paused) {
    auto* st = MupenMetal::gEngine;
    if (!st) return;
    const bool p = (paused != 0);
    st->paused.store(p, std::memory_order_release);
    if (st->audioSink) st->audioSink->SetPaused(p);
    if (st->presenter) st->presenter->SetPaused(p);
    if (!p) st->stateCv.notify_all();
}

static void ApiSetFastForward(int enabled) {
    auto* st = MupenMetal::gEngine;
    if (!st) return;
    const bool ff = (enabled != 0);
    st->fastForward.store(ff, std::memory_order_release);
    if (st->audioSink) st->audioSink->SetFastForward(ff);
}

static void ApiSetMuted(int muted) {
    auto* st = MupenMetal::gEngine;
    if (st && st->audioSink) st->audioSink->SetMuted(muted != 0);
}

static void ApiSetVolume(float volume) {
    auto* st = MupenMetal::gEngine;
    if (st && st->audioSink) st->audioSink->SetVolume(volume);
}

static int ApiReset(void) {
    auto* st = MupenMetal::gEngine;
    if (!st || !st->running) return -1;
    st->pendingReset.store(true, std::memory_order_release);
    return 0;
}

static void ApiResizeSurface(uint32_t pixelW, uint32_t pixelH, uint32_t isPortrait, uint32_t maxDisplayHz) {
    auto* st = MupenMetal::gEngine;
    if (!st || !st->presenter) return;
    st->presenter->SetMainLayer(nil, pixelW, pixelH, isPortrait != 0, maxDisplayHz);
}

static void ApiSetExternalLayer(void* metalLayer) {
    auto* st = MupenMetal::gEngine;
    if (!st || !st->presenter) return;
    CAMetalLayer* layer = metalLayer ? (__bridge CAMetalLayer*)metalLayer : nil;
    st->presenter->SetExternalLayer(layer);
}

static void ApiSetCustomViewportRect(int enabled, float x, float y, float w, float h) {
    auto* st = MupenMetal::gEngine;
    if (!st || !st->presenter) return;
    st->presenter->SetCustomViewportRect(enabled != 0, x, y, w, h);
}

static void ApiApplyGraphicsConfig(const NeoMupenMetalGraphicsConfig* cfg) {
    auto* st = MupenMetal::gEngine;
    if (!st || !cfg) return;
    {
        std::lock_guard<std::mutex> lk(st->apiMutex);
        st->graphicsCfg = *cfg;
    }
    if (st->presenter) st->presenter->ApplyConfig(*cfg);
    st->configDirty.store(true, std::memory_order_release);
}

static void ApiSetControllerState(uint32_t port, uint32_t buttonMask, int8_t stickX, int8_t stickY) {
    auto* st = MupenMetal::gEngine;
    if (!st || port >= 4u) return;
    st->ports[port].buttons.store(buttonMask, std::memory_order_relaxed);
    st->ports[port].stickX.store(stickX, std::memory_order_relaxed);
    st->ports[port].stickY.store(stickY, std::memory_order_relaxed);
}

static void ApiSetControllerConnected(uint32_t port, int connected) {
    auto* st = MupenMetal::gEngine;
    if (!st || port >= 4u) return;
    const int p = connected ? 1 : 0;
    st->ports[port].connected.store(p, std::memory_order_relaxed);
    pad_present[port] = p;
    if (controller[port].control) controller[port].control->Present = p;
}

static void ApiSetControllerPak(uint32_t port, uint32_t pakType) {
    auto* st = MupenMetal::gEngine;
    if (!st || port >= 4u) return;
    st->ports[port].pakType.store(int(pakType), std::memory_order_relaxed);
    pad_pak_types[port] = MupenMetal::MapPakToMupen(pakType);
    if (controller[port].control) controller[port].control->Plugin = pad_pak_types[port];
}

static void ApiSetRumbleCallback(NeoMupenMetalRumbleFn cb, void* userData) {
    auto* st = MupenMetal::gEngine;
    if (!st) return;
    std::lock_guard<std::mutex> lk(st->rumbleMutex);
    st->rumbleCb = cb;
    st->rumbleUserData = userData;
}

static int ApiFlushSave(void) {
    auto* st = MupenMetal::gEngine;
    if (!st || !st->created) return -1;
    return MupenMetal::FlushCanonicalSrm(*st);
}

static int RunSavestateOp(const char* path, bool isSave) {
    auto* st = MupenMetal::gEngine;
    if (!st || !st->running || !path || path[0] == '\0') return -1;
    {
        std::lock_guard<std::mutex> lk(st->ssMutex);
        st->ssReq.pending = true;
        st->ssReq.isSave = isSave;
        st->ssReq.done = false;
        st->ssReq.ok = false;
        st->ssReq.path = path;
    }
    st->stateCv.notify_all();
    std::unique_lock<std::mutex> lk(st->ssMutex);
    const bool finished = st->ssCv.wait_for(lk, std::chrono::seconds(5), [&] { return st->ssReq.done; });
    return (finished && st->ssReq.ok) ? 0 : -2;
}

static int ApiSaveStateToFile(const char* path) { return RunSavestateOp(path, true); }
static int ApiLoadStateFromFile(const char* path) { return RunSavestateOp(path, false); }

static void ApiClearCheats(void) {
    cheat_delete_all(&g_cheat_ctx);
}

static int ApiAddCheat(const char* name, const char* codeLine, int enabled) {
    if (!name || !codeLine || codeLine[0] == '\0') return -1;
    m64p_cheat_code codes[256];
    uint32_t parts[512];
    int partCount = 0;

    const char* p = codeLine;
    while (*p && partCount < 512) {
        while (*p && !((*p >= '0' && *p <= '9') || (*p >= 'a' && *p <= 'f') || (*p >= 'A' && *p <= 'F'))) ++p;
        if (!*p) break;
        char tok[16] = {0};
        int len = 0;
        while (*p && len < 15 && ((*p >= '0' && *p <= '9') || (*p >= 'a' && *p <= 'f') || (*p >= 'A' && *p <= 'F'))) {
            tok[len++] = *p++;
        }
        parts[partCount++] = uint32_t(strtoul(tok, nullptr, 16));
    }

    const int numPairs = partCount / 2;
    if (numPairs <= 0) return -2;
    for (int i = 0; i < numPairs; ++i) {
        codes[i].address = parts[i * 2];
        codes[i].value = parts[i * 2 + 1];
    }
    cheat_add_new(&g_cheat_ctx, name, codes, numPairs);
    cheat_set_enabled(&g_cheat_ctx, name, enabled != 0);
    return 0;
}

static const void* ApiGetMainRam(size_t* outSize) {
    auto* st = MupenMetal::gEngine;
    if (!st || !st->created || !g_dev.rdram.dram) {
        if (outSize) *outSize = 0;
        return nullptr;
    }
    if (outSize) *outSize = RDRAM_MAX_SIZE;
    return g_dev.rdram.dram;
}

static int ApiCaptureRGBA(uint8_t** outRgba, uint32_t* outW, uint32_t* outH) {
    auto* st = MupenMetal::gEngine;
    if (!st || !st->presenter) return -1;
    return st->presenter->CaptureLastRGBA(outRgba, outW, outH);
}

static void ApiFreeRGBA(uint8_t* ptr) {
    std::free(ptr);
}

static void ApiGetStats(NeoMupenMetalStats* outStats) {
    if (!outStats) return;
    const uint32_t baseSize = static_cast<uint32_t>(
        offsetof(NeoMupenMetalStats, fi_status) + sizeof(outStats->fi_status));
    const uint32_t callerSize = outStats->struct_size;
    const uint32_t writtenSize = (callerSize >= baseSize)
        ? std::min<uint32_t>(callerSize, static_cast<uint32_t>(sizeof(*outStats)))
        : baseSize;
    std::memset(outStats, 0, writtenSize);
    outStats->struct_size = writtenSize;
    auto* st = MupenMetal::gEngine;
    if (!st) return;

    outStats->native_fps = st->nativeFps.load(std::memory_order_relaxed);
    outStats->presented_fps = st->presentedFps.load(std::memory_order_relaxed);
    outStats->interpolated_fps = st->interpolatedFps.load(std::memory_order_relaxed);
    outStats->frame_time_ms = st->frameTimeMs.load(std::memory_order_relaxed);
    outStats->frame_time_p95_ms = st->frameTimeP95Ms.load(std::memory_order_relaxed);
    outStats->total_native_frames = st->totalNativeFrames.load(std::memory_order_relaxed);
    outStats->total_presented_frames = st->totalPresentedFrames.load(std::memory_order_relaxed);
    outStats->total_interpolated_frames = st->totalInterpolatedFrames.load(std::memory_order_relaxed);
    outStats->internal_width = st->internalW.load(std::memory_order_relaxed);
    outStats->internal_height = st->internalH.load(std::memory_order_relaxed);
    outStats->output_width = st->outputW.load(std::memory_order_relaxed);
    outStats->output_height = st->outputH.load(std::memory_order_relaxed);
    if (auto* ctx = MupenMetal::MetalContextImpl::ActiveInstance()) {
        outStats->shader_count = ctx->shaderCount();
        outStats->pipeline_count = ctx->pipelineCount();
        outStats->draw_calls_per_frame = ctx->lastFrameDrawCalls();
    }
    outStats->memory_footprint_mb = MupenMetal::CurrentFootprintMB();
    outStats->thermal_state = MupenMetal::CurrentThermalState();
    outStats->metal4_active = (st->runtime && st->runtime->IsMetal4Active()) ? 1 : 0;
    outStats->metalfx_spatial_active = st->metalfxSpatialActive.load(std::memory_order_relaxed) ? 1 : 0;
    outStats->fi_active = st->fiActive.load(std::memory_order_relaxed) ? 1 : 0;
    outStats->jit_active = st->jitActive ? 1 : 0;
    outStats->fast_forward_active = st->fastForward.load(std::memory_order_relaxed) ? 1 : 0;
    outStats->paused = st->paused.load(std::memory_order_relaxed) ? 1 : 0;
    outStats->is_pal = (ROM_PARAMS.systemtype == SYSTEM_PAL) ? 1 : 0;
    if (st->jitV1 && st->jitV1->available && st->jitCapacity > 0) {
        const uint64_t avail = st->jitV1->available();
        outStats->jit_used_bytes = (st->jitCapacity > avail) ? (st->jitCapacity - avail) : 0;
    }
    snprintf(outStats->cpu_mode_name, sizeof(outStats->cpu_mode_name), "%s",
             st->jitActive ? "AArch64 JIT"
                           : (r4300_emumode == EMUMODE_PURE_INTERPRETER ? "Pure Interpreter" : "Cached Interpreter"));
    snprintf(outStats->rsp_mode_name, sizeof(outStats->rsp_mode_name), "%s",
             (current_rsp_type == RSP_PLUGIN_CXD4) ? "CXD4 LLE" : "RSP HLE");
    snprintf(outStats->rom_internal_name, sizeof(outStats->rom_internal_name), "%s", st->romInternalName);
    snprintf(outStats->rom_crc, sizeof(outStats->rom_crc), "%s", st->romCrc);
    snprintf(outStats->fi_status, sizeof(outStats->fi_status), "%s", st->fiStatus);
    if (writtenSize >= offsetof(NeoMupenMetalStats, present_gpu_ms) + sizeof(outStats->present_gpu_ms)) {
        const double gMs = st->runtime ? st->runtime->LastGpuMs() : -1.0;
        const double pMs = st->runtime ? st->runtime->LastPresentGpuMs() : -1.0;
        outStats->gpu_ms = (gMs > 0.01 && gMs < 200.0) ? gMs : -1.0;
        outStats->present_gpu_ms = (pMs > 0.01 && pMs < 200.0) ? pMs : -1.0;
    }
}

static void ApiNotifyMemoryPressure(int level) {
    auto* st = MupenMetal::gEngine;
    if (!st) return;
    if (level >= 1 && st->presenter) {
        st->presenter->EvictTransientTargets();
    }
    MupenMetal::LogLine("[MupenMetal] Memory pressure level=%d handled", level);
}

static const NeoMupenMetalAPI kApiTable = {
    NEO_MUPEN_METAL_ABI_VERSION,
    sizeof(NeoMupenMetalAPI),
    ApiQueryCapabilities,
    ApiCreate,
    ApiStart,
    ApiDestroy,
    ApiSetPaused,
    ApiSetFastForward,
    ApiSetMuted,
    ApiSetVolume,
    ApiReset,
    ApiResizeSurface,
    ApiSetExternalLayer,
    ApiSetCustomViewportRect,
    ApiApplyGraphicsConfig,
    ApiSetControllerState,
    ApiSetControllerConnected,
    ApiSetControllerPak,
    ApiSetRumbleCallback,
    ApiFlushSave,
    ApiSaveStateToFile,
    ApiLoadStateFromFile,
    ApiClearCheats,
    ApiAddCheat,
    ApiGetMainRam,
    ApiCaptureRGBA,
    ApiFreeRGBA,
    ApiGetStats,
    ApiNotifyMemoryPressure,
};

} // namespace

extern "C" __attribute__((visibility("default")))
const NeoMupenMetalAPI* NeoMupenMetal_GetAPI(uint32_t abi_version) {
    if (abi_version != NEO_MUPEN_METAL_ABI_VERSION) return nullptr;
    return &kApiTable;
}
