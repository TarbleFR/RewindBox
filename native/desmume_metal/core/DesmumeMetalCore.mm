// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Standalone iOS arm64 Native Apple Metal 4 Nintendo DS Engine (`DesmumeMetalCore.framework`).
// Exposes ONLY `_NeoDesmumeMetal_GetAPI` (DesmumeMetalCoreABI.h).
// Strictly zero OpenGL, zero Vulkan, zero MoltenVK, zero Libretro runtime dependency.
//
// Features:
//   - Native Apple Metal 4 Hardware 3D renderer (`gpu3DMetal`) with Metal 3 fallback on iOS 18..25
//   - Selectable Software Reference (`gpu3DRasterize`) for A/B visual verification
//   - Genuine Apple MetalFX Spatial Upscaling (`MTL4FXSpatialScaler` / `MTLFXSpatialScaler`)
//   - Genuine Apple MetalFX Frame Interpolation (`MTL4FXFrameInterpolator` / `MTLFXFrameInterpolator`, iOS 26+)
//   - Dual-mapped 64 MiB W^X AArch64 JIT (`jit_exact`) + Cached Interpreter + Interpreter fallback
//   - Lock-free CoreAudio RemoteIO 44.1 kHz stereo S16 sink
//   - Shared canonical DS saves (.dsv/.sav), savestates, and BIOS paths with DeSmuME Libretro backup

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <UIKit/UIKit.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdarg>
#include <cstddef>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <initializer_list>
#include <malloc/malloc.h>
#include <memory>
#include <mutex>
#include <new>
#include <pthread.h>
#include <pthread/qos.h>
#include <string>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <thread>
#include <vector>
#include <zlib.h>

#include "DesmumeMetalCoreABI.h"
#include "audio/core_audio_sink.h"
#include "presentation/mtl_presentation.h"
#include "rhi_metal/mtl4_context.h"

// DeSmuME C++ core headers (use OBJ_C / desmume_BOOL so DeSmuME's int BOOL
// matches libdesmume_core.a without clashing with Apple objc.h bool BOOL).
#include <libretro.h>
#ifndef OBJ_C
#define OBJ_C
#endif
#include "rhi_metal/metal_direct_2d3d.h"

extern "C" {
extern uint8_t (*gRbMetalMicReadSampleFn)(void);
}
#include "rhi_metal/metal_render_3d.h"
#define BOOL desmume_BOOL
#include "GPU.h"
#include "MMU.h"
#include "NDSSystem.h"
#include "SPU.h"
#include "cheatSystem.h"
#include "common.h"
#include "debug.h"
#include "emufile.h"
#include "firmware.h"
#include "path.h"
#include "rasterize.h"
#include "render3D.h"
#include "saves.h"

#if defined(HAVE_JIT) && defined(REWINDBOX_LIBRETRO_JIT)
#include "arm_jit.h"
#endif

#ifdef REWINDBOX_PERF
#include "utils/rb_perf.h"
#endif
#undef BOOL

#ifndef NEO_DESMUME_METAL_SOURCE_REVISION
#define NEO_DESMUME_METAL_SOURCE_REVISION "95b4d798731caa809125b6c3c11d17cc332ff6ef"
#endif

// ============================================================================
// UIView backed by CAMetalLayer (owned by Core until release_render_view)
// ============================================================================

@interface DesmumeMetalCoreRenderView : UIView
@property(nonatomic, copy) void (^onResize)(uint32_t width, uint32_t height, BOOL isPortrait);
@end

@implementation DesmumeMetalCoreRenderView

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
        ml.framebufferOnly = YES;
        ml.maximumDrawableCount = 3;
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
        self.onResize(w, h, h > w);
    }
}

@end

// ============================================================================
// DeSmuME Frontend Extern Globals (Zero Libretro Runtime Dependency)
// ============================================================================

volatile bool execute = false;
retro_log_printf_t log_cb = nullptr;
retro_environment_t environ_cb = nullptr;
#ifdef REWINDBOX_PERF
RbPerf rb_perf = {};
#endif

#define GPU3D_NULL           0
#define GPU3D_SOFTRASTERIZER 1
#define GPU3D_METAL          2

GPU3DInterface* core3DList[] = {
    &gpu3DNull,
    &gpu3DRasterize,
    &gpu3DMetal,
    nullptr
};

extern CHEATS* cheats;

namespace {

// ============================================================================
// Core Instance State
// ============================================================================

static constexpr double kNdsNativeFps = 59.8261;
static constexpr size_t kAudioBatchCapacity = 2048;

struct NeoDesmumeMetalInstance {
    DesmumeMetalCoreRenderView* renderView = nil;
    DesmumeMetal::MetalRuntime runtime;
    id<MTLLibrary> shaderLibrary = nil;
    id<MTLBinaryArchive> binaryArchive = nil;
    std::string archivePath;
    std::unique_ptr<DesmumeMetal::MetalPresenter> presenter;
    DesmumeMetal::CoreAudioSink audioSink;

    std::string romPath;
    std::string systemDir;
    std::string savesDir;
    std::string statesDir;
    std::string cacheDir;
    std::string logPath;
    std::string sessionId;
    std::string nickname;

    std::mutex logMutex;
    FILE* logFile = nullptr;
    std::atomic<bool> shutdownDone{false};

    std::mutex configMutex;
    NeoDesmumeMetalGraphicsConfig graphics{};
    std::atomic<bool> graphicsDirty{false};
    std::atomic<bool> presenterEvictPending{false};
    std::atomic<bool> customCpuPurgePending{false};
    std::atomic<uint32_t> activeScale{4};
    std::atomic<uint32_t> activeRenderer{NEO_NDS_RENDERER_METAL_HW};
    std::atomic<uint32_t> msaaSamples{1};
    std::atomic<uint32_t> shadowMode{0};
    std::atomic<uint32_t> smaaPreset{0};
    std::atomic<uint32_t> visualTheme{0};     // 0=Auto, 1..5=Manual override
    std::atomic<uint32_t> autoVisualTheme{3}; // Detected from ROM header/title (1..5)
    std::atomic<uint32_t> autoGameProfile{DesmumeMetal::METAL3D_GAME_PROFILE_DEFAULT};
    std::atomic<bool> hasLightingConfig{false};
    std::atomic<uint32_t> lightingAoMode{0};
    std::atomic<float> lightingAoDistance{1.2f};
    std::atomic<bool> lightingSmoothedModels{true};
    std::atomic<bool> lightingBillboardModels{true};
    std::atomic<bool> lightingSunShadows{true};
    std::atomic<bool> lightingRimLight{true};
    std::atomic<uint32_t> lightingTexFilterMode{NEO_NDS_TEX_FILTER_ANIME4K_HD};
    std::string romGameCode;

    // Emulation thread lifecycle
    std::thread emuThread;
    std::atomic<bool> running{false};
    std::atomic<bool> stopRequested{false};
    std::atomic<bool> paused{false};
    std::mutex coreMutex;
    std::mutex pauseMutex;
    std::condition_variable pauseCv;

    // Input state
    std::atomic<uint32_t> buttons{0};
    std::atomic<uint16_t> touchX{0};
    std::atomic<uint16_t> touchY{0};
    std::atomic<bool> touchDown{false};
    std::atomic<bool> lidClosed{false};
    std::atomic<bool> micPressed{false};
    std::atomic<bool> realMicMode{false};

    // Audio accumulation buffer (SPU emits ~2.8 stereo samples per scanline -> flush once/frame)
    int16_t audioBatch[kAudioBatchCapacity * 2] = {0};
    size_t audioBatchFrames = 0;

    // Telemetry
    std::mutex statsMutex;
    double nativeFps = 0.0;
    double presentedFps = 0.0;
    double duplicatedFps = 0.0;
    double interpolatedFps = 0.0;
    double cpuFrameMs = 0.0;
    double gpuFrameMs = 0.0;
    double presentGpuMs = 0.0;
    double p95FrameMs = 0.0;
    uint32_t outputW = 0;
    uint32_t outputH = 0;
    bool metalfxSpatialActive = false;
    bool fiActive = false;
    char fiStatus[64] = "off";
    std::atomic<uint32_t> totalFrames{0};
    std::vector<double> frameMsWindow;

    bool romLoaded = false;
    uint32_t jitMode = 0; // 0=interpreter, 1=cached, 2=jit_arm64
    std::string cpuEngineTag = "interpreter";
    std::string gpuDeviceName;
};

static std::mutex gLifecycleMutex;
static std::mutex gActivePtrMutex;
static std::shared_ptr<NeoDesmumeMetalInstance> gActive;
static bool gNdsEngineInited = false;
static NeoDesmumeMetalJitV1 gHostJit{};
static std::atomic<bool> gJitInstalled{false};

static std::shared_ptr<NeoDesmumeMetalInstance> AcquireActive() {
    std::lock_guard<std::mutex> lk(gActivePtrMutex);
    return gActive;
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

static void WriteSessionLog(NeoDesmumeMetalInstance* inst, const char* fmt, ...) {
    if (!inst || !fmt) return;
    std::lock_guard<std::mutex> lk(inst->logMutex);
    if (!inst->logFile) return;
    char isoBuf[40];
    FormatUtcIso(isoBuf, sizeof(isoBuf));
    std::fprintf(inst->logFile, "%s [session=%s] ",
                 isoBuf, inst->sessionId.empty() ? "dm0" : inst->sessionId.c_str());
    va_list args;
    va_start(args, fmt);
    std::vfprintf(inst->logFile, fmt, args);
    va_end(args);
    std::fputc('\n', inst->logFile);
    std::fflush(inst->logFile);
}

static void CopyErr(char* errBuf, size_t errCap, const char* msg) {
    if (!errBuf || errCap == 0) return;
    std::snprintf(errBuf, errCap, "%s", msg ? msg : "");
}

// ============================================================================
// Streaming Native ZIP ROM Extractor (.zip -> .nds/.dsi/.srl/.ids/.ds.gba/.bin)
// Uses system libz with 256 KiB streaming buffers and single-ROM reuse cache so
// large DS archives (128-512 MiB) extract in ~150 ms and reuse instantaneously.
// ============================================================================

static inline uint16_t ReadLe16(const uint8_t* p) {
    return uint16_t(p[0]) | (uint16_t(p[1]) << 8);
}

static inline uint32_t ReadLe32(const uint8_t* p) {
    return uint32_t(p[0]) | (uint32_t(p[1]) << 8) | (uint32_t(p[2]) << 16) | (uint32_t(p[3]) << 24);
}

static std::string ToLowerAscii(const std::string& s) {
    std::string out = s;
    for (char& c : out) {
        c = char(std::tolower(static_cast<unsigned char>(c)));
    }
    return out;
}

static bool EndsWithCI(const std::string& s, const char* suffix) {
    const std::string ls = ToLowerAscii(s);
    const std::string lf = ToLowerAscii(suffix ? suffix : "");
    return ls.size() >= lf.size() && ls.compare(ls.size() - lf.size(), lf.size(), lf) == 0;
}

static int ScoreDsRomEntry(const std::string& name) {
    if (name.empty() || name.back() == '/') return -1;
    const std::string lower = ToLowerAscii(name);
    if (lower.find("__macosx/") != std::string::npos) return -1;
    const size_t slash = lower.find_last_of("/\\");
    const std::string base = (slash == std::string::npos) ? lower : lower.substr(slash + 1);
    if (base.empty() || base.rfind("._", 0) == 0) return -1;
    if (EndsWithCI(base, ".nds")) return 40;
    if (EndsWithCI(base, ".dsi") || EndsWithCI(base, ".srl") || EndsWithCI(base, ".ids")) return 30;
    if (EndsWithCI(base, ".ds.gba")) return 20;
    if (EndsWithCI(base, ".bin")) return 10;
    return 1;
}

static std::string SafeEntryBasename(const std::string& entryName) {
    const size_t slash = entryName.find_last_of("/\\");
    std::string base = (slash == std::string::npos) ? entryName : entryName.substr(slash + 1);
    if (base.empty() || base == "." || base == "..") return "";
    for (char& c : base) {
        if (c == '/' || c == '\\' || c == '\0') c = '_';
    }
    return base;
}

static bool ExtractNdsFromZipIfNeeded(const std::string& inputPath,
                                      const std::string& cacheDir,
                                      NeoDesmumeMetalInstance* inst,
                                      std::string& outLoadPath,
                                      std::string& outErr) {
    FILE* fp = std::fopen(inputPath.c_str(), "rb");
    if (!fp) {
        outErr = "Unable to open Nintendo DS ROM file.";
        return false;
    }

    uint8_t magic[4] = {0};
    const size_t magicRead = std::fread(magic, 1, 4, fp);
    const bool hasZipMagic =
        (magicRead == 4 && magic[0] == 0x50 && magic[1] == 0x4B && magic[2] == 0x03 && magic[3] == 0x04);
    const bool isZip = hasZipMagic || EndsWithCI(inputPath, ".zip");
    if (!isZip) {
        std::fclose(fp);
        outLoadPath = inputPath;
        return true;
    }

    struct stat st{};
    if (fstat(fileno(fp), &st) != 0 || st.st_size < 22) {
        std::fclose(fp);
        outErr = "Nintendo DS ZIP archive is empty or unreadable.";
        return false;
    }
    const uint64_t fileSize = uint64_t(st.st_size);
    const uint64_t tailLen = std::min<uint64_t>(fileSize, 65535u + 22u);
    std::vector<uint8_t> tail(static_cast<size_t>(tailLen));
    if (fseeko(fp, off_t(fileSize - tailLen), SEEK_SET) != 0 ||
        std::fread(tail.data(), 1, tail.size(), fp) != tail.size()) {
        std::fclose(fp);
        outErr = "Failed to read Nintendo DS ZIP central directory footer.";
        return false;
    }

    int64_t eocdOff = -1;
    for (int64_t i = int64_t(tail.size()) - 22; i >= 0; --i) {
        if (ReadLe32(tail.data() + i) == 0x06054b50u) {
            eocdOff = i;
            break;
        }
    }
    if (eocdOff < 0) {
        std::fclose(fp);
        outErr = "Invalid Nintendo DS ZIP archive (missing central directory).";
        return false;
    }

    const uint8_t* eocd = tail.data() + eocdOff;
    const uint16_t totalEntries = ReadLe16(eocd + 10);
    const uint32_t cdSize = ReadLe32(eocd + 12);
    const uint32_t cdOffset = ReadLe32(eocd + 16);
    if (totalEntries == 0xFFFFu || cdSize == 0xFFFFFFFFu || cdOffset == 0xFFFFFFFFu) {
        std::fclose(fp);
        outErr = "ZIP64 archives are not supported; please decompress the .nds ROM.";
        return false;
    }
    if (uint64_t(cdOffset) + uint64_t(cdSize) > fileSize || cdSize > (16u << 20)) {
        std::fclose(fp);
        outErr = "Corrupt Nintendo DS ZIP central directory bounds.";
        return false;
    }

    std::vector<uint8_t> cd(cdSize);
    if (fseeko(fp, off_t(cdOffset), SEEK_SET) != 0 ||
        std::fread(cd.data(), 1, cd.size(), fp) != cd.size()) {
        std::fclose(fp);
        outErr = "Failed to read Nintendo DS ZIP central directory.";
        return false;
    }

    struct ZipPick {
        std::string name;
        uint16_t flags = 0;
        uint16_t method = 0;
        uint32_t crc = 0;
        uint32_t compSize = 0;
        uint32_t uncompSize = 0;
        uint32_t localOffset = 0;
        int score = -1;
    };
    ZipPick best{};

    size_t pos = 0;
    for (uint16_t idx = 0; idx < totalEntries; ++idx) {
        if (pos + 46 > cd.size() || ReadLe32(cd.data() + pos) != 0x02014b50u) {
            std::fclose(fp);
            outErr = "Corrupt entry in Nintendo DS ZIP archive.";
            return false;
        }
        const uint8_t* h = cd.data() + pos;
        const uint16_t flags = ReadLe16(h + 8);
        const uint16_t method = ReadLe16(h + 10);
        const uint32_t crc = ReadLe32(h + 16);
        const uint32_t compSize = ReadLe32(h + 20);
        const uint32_t uncompSize = ReadLe32(h + 24);
        const uint16_t nameLen = ReadLe16(h + 28);
        const uint16_t extraLen = ReadLe16(h + 30);
        const uint16_t commentLen = ReadLe16(h + 32);
        const uint32_t localOff = ReadLe32(h + 42);
        if (pos + 46u + nameLen > cd.size()) {
            std::fclose(fp);
            outErr = "Truncated entry name in Nintendo DS ZIP archive.";
            return false;
        }
        std::string entryName(reinterpret_cast<const char*>(h + 46), nameLen);
        pos += 46u + nameLen + extraLen + commentLen;

        const int score = ScoreDsRomEntry(entryName);
        if (score < 0) continue;
        if (score > best.score || (score == best.score && uncompSize > best.uncompSize)) {
            best.name = std::move(entryName);
            best.flags = flags;
            best.method = method;
            best.crc = crc;
            best.compSize = compSize;
            best.uncompSize = uncompSize;
            best.localOffset = localOff;
            best.score = score;
        }
    }

    if (best.score < 0 || best.uncompSize == 0) {
        std::fclose(fp);
        outErr = "No Nintendo DS ROM (.nds) found inside ZIP archive.";
        return false;
    }
    if ((best.flags & 0x1u) != 0 || (best.method != 0 && best.method != 8)) {
        std::fclose(fp);
        outErr = "Encrypted or unsupported compression method in Nintendo DS ZIP archive.";
        return false;
    }
    if (best.compSize == 0xFFFFFFFFu || best.uncompSize == 0xFFFFFFFFu || best.localOffset == 0xFFFFFFFFu) {
        std::fclose(fp);
        outErr = "ZIP64 entry is not supported; please decompress the .nds ROM.";
        return false;
    }

    const std::string safeBase = SafeEntryBasename(best.name);
    if (safeBase.empty()) {
        std::fclose(fp);
        outErr = "Unsafe ROM filename inside ZIP archive.";
        return false;
    }

    NSString* extractRoot = nil;
    if (!cacheDir.empty()) {
        extractRoot = [[NSString stringWithUTF8String:cacheDir.c_str()]
            stringByAppendingPathComponent:@"Extracted"];
    } else {
        extractRoot = [NSTemporaryDirectory() stringByAppendingPathComponent:@"DesmumeMetalExtracted"];
    }
    NSFileManager* fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:extractRoot withIntermediateDirectories:YES attributes:nil error:nil];

    NSString* targetNs = [extractRoot stringByAppendingPathComponent:
                              [NSString stringWithUTF8String:safeBase.c_str()]];
    NSString* metaNs = [extractRoot stringByAppendingPathComponent:@"cache.meta"];
    const std::string targetPath = targetNs.fileSystemRepresentation;
    const std::string metaPath = metaNs.fileSystemRepresentation;

    char metaKey[512];
    std::snprintf(metaKey, sizeof(metaKey), "%llu|%lld|%u|%u|%s",
                  static_cast<unsigned long long>(fileSize),
                  static_cast<long long>(st.st_mtime),
                  best.crc,
                  best.uncompSize,
                  safeBase.c_str());

    // Fast reuse if this exact archive entry was already extracted
    {
        FILE* mf = std::fopen(metaPath.c_str(), "rb");
        if (mf) {
            char existing[512] = {0};
            const size_t n = std::fread(existing, 1, sizeof(existing) - 1, mf);
            std::fclose(mf);
            existing[n] = '\0';
            struct stat tst{};
            if (std::strcmp(existing, metaKey) == 0 &&
                stat(targetPath.c_str(), &tst) == 0 &&
                uint64_t(tst.st_size) == uint64_t(best.uncompSize)) {
                std::fclose(fp);
                WriteSessionLog(inst, "zip_cached=%s bytes=%u", safeBase.c_str(), best.uncompSize);
                outLoadPath = targetPath;
                return true;
            }
        }
    }

    // Clear previous extracted ROM so cache stays bounded to 1 active DS ROM
    NSArray<NSString*>* oldItems = [fm contentsOfDirectoryAtPath:extractRoot error:nil];
    for (NSString* item in oldItems) {
        [fm removeItemAtPath:[extractRoot stringByAppendingPathComponent:item] error:nil];
    }

    // Locate compressed payload via Local File Header
    uint8_t lfh[30] = {0};
    if (fseeko(fp, off_t(best.localOffset), SEEK_SET) != 0 ||
        std::fread(lfh, 1, sizeof(lfh), fp) != sizeof(lfh) ||
        ReadLe32(lfh) != 0x04034b50u) {
        std::fclose(fp);
        outErr = "Corrupt local file header in Nintendo DS ZIP archive.";
        return false;
    }
    const uint64_t dataOffset =
        uint64_t(best.localOffset) + 30u + ReadLe16(lfh + 26) + ReadLe16(lfh + 28);
    if (dataOffset + uint64_t(best.compSize) > fileSize) {
        std::fclose(fp);
        outErr = "Truncated ROM payload in Nintendo DS ZIP archive.";
        return false;
    }
    if (fseeko(fp, off_t(dataOffset), SEEK_SET) != 0) {
        std::fclose(fp);
        outErr = "Failed to seek to ROM payload in ZIP archive.";
        return false;
    }

    FILE* outFp = std::fopen(targetPath.c_str(), "wb");
    if (!outFp) {
        std::fclose(fp);
        outErr = "Unable to create temporary extracted Nintendo DS ROM file.";
        return false;
    }

    const auto t0 = std::chrono::steady_clock::now();
    constexpr size_t kChunkBytes = 256u * 1024u;
    std::vector<uint8_t> inBuf(kChunkBytes);
    std::vector<uint8_t> outBuf(kChunkBytes);
    uLong crc = crc32(0L, Z_NULL, 0);
    uint64_t written = 0;
    bool ok = true;

    if (best.method == 0) {
        uint64_t remaining = best.compSize;
        while (remaining > 0) {
            const size_t want = static_cast<size_t>(std::min<uint64_t>(remaining, inBuf.size()));
            const size_t got = std::fread(inBuf.data(), 1, want, fp);
            if (got != want) {
                ok = false;
                outErr = "Short read extracting stored Nintendo DS ROM from ZIP.";
                break;
            }
            crc = crc32(crc, inBuf.data(), uInt(got));
            if (std::fwrite(inBuf.data(), 1, got, outFp) != got) {
                ok = false;
                outErr = "Disk write failed while extracting Nintendo DS ROM.";
                break;
            }
            written += got;
            remaining -= got;
        }
    } else {
        z_stream zs{};
        if (inflateInit2(&zs, -MAX_WBITS) != Z_OK) {
            ok = false;
            outErr = "Failed to initialize zlib inflater for Nintendo DS ZIP.";
        } else {
            uint64_t compRem = best.compSize;
            int zrc = Z_OK;
            while (zrc != Z_STREAM_END) {
                if (zs.avail_in == 0) {
                    if (compRem == 0) {
                        ok = false;
                        outErr = "Truncated deflate stream in Nintendo DS ZIP archive.";
                        break;
                    }
                    const size_t want = static_cast<size_t>(std::min<uint64_t>(compRem, inBuf.size()));
                    const size_t got = std::fread(inBuf.data(), 1, want, fp);
                    if (got != want) {
                        ok = false;
                        outErr = "Short read while inflating Nintendo DS ZIP archive.";
                        break;
                    }
                    compRem -= got;
                    zs.next_in = inBuf.data();
                    zs.avail_in = uInt(got);
                }
                zs.next_out = outBuf.data();
                zs.avail_out = uInt(outBuf.size());
                zrc = inflate(&zs, Z_NO_FLUSH);
                if (zrc != Z_OK && zrc != Z_STREAM_END) {
                    ok = false;
                    outErr = "Corrupt deflate stream in Nintendo DS ZIP archive.";
                    break;
                }
                const size_t produced = outBuf.size() - zs.avail_out;
                if (produced > 0) {
                    crc = crc32(crc, outBuf.data(), uInt(produced));
                    if (std::fwrite(outBuf.data(), 1, produced, outFp) != produced) {
                        ok = false;
                        outErr = "Disk write failed while extracting Nintendo DS ROM.";
                        break;
                    }
                    written += produced;
                }
            }
            inflateEnd(&zs);
        }
    }

    std::fclose(outFp);
    std::fclose(fp);

    if (ok && (written != uint64_t(best.uncompSize) || uint32_t(crc) != best.crc)) {
        ok = false;
        outErr = "Nintendo DS ZIP archive failed CRC/size verification.";
    }
    if (!ok) {
        std::remove(targetPath.c_str());
        return false;
    }

    if (FILE* mf = std::fopen(metaPath.c_str(), "wb")) {
        std::fwrite(metaKey, 1, std::strlen(metaKey), mf);
        std::fclose(mf);
    }
    const double ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
    WriteSessionLog(inst, "zip_extracted=%s bytes=%u ms=%.1f", safeBase.c_str(), best.uncompSize, ms);
    outLoadPath = targetPath;
    return true;
}

// ============================================================================
// Battery Save (.dsv / .sav / .srm) & Libretro/RetroArch Save-State Compatibility
// ============================================================================

static std::string FileStemFromPath(const std::string& p) {
    const size_t slash = p.find_last_of("/\\");
    const std::string base = (slash == std::string::npos) ? p : p.substr(slash + 1);
    const size_t dot = base.find_last_of('.');
    return (dot == std::string::npos || dot == 0) ? base : base.substr(0, dot);
}

static std::string ParentDirOf(const std::string& p) {
    if (p.empty()) return "";
    size_t end = p.size();
    while (end > 1 && (p[end - 1] == '/' || p[end - 1] == '\\')) --end;
    const size_t slash = p.find_last_of("/\\", end - 1);
    return (slash == std::string::npos) ? "" : p.substr(0, slash);
}

static bool FileExistsNonEmpty(const std::string& pathStr) {
    struct stat st{};
    return !pathStr.empty() && stat(pathStr.c_str(), &st) == 0 && S_ISREG(st.st_mode) && st.st_size > 0;
}

static bool CopyFileAtomic(const std::string& src, const std::string& dst) {
    FILE* in = std::fopen(src.c_str(), "rb");
    if (!in) return false;
    const std::string tmp = dst + ".tmp";
    FILE* out = std::fopen(tmp.c_str(), "wb");
    if (!out) {
        std::fclose(in);
        return false;
    }
    uint8_t buf[65536];
    bool ok = true;
    size_t n = 0;
    while ((n = std::fread(buf, 1, sizeof(buf), in)) > 0) {
        if (std::fwrite(buf, 1, n, out) != n) {
            ok = false;
            break;
        }
    }
    if (std::ferror(in)) ok = false;
    std::fclose(in);
    if (std::fclose(out) != 0) ok = false;
    if (!ok) {
        std::remove(tmp.c_str());
        return false;
    }
    if (std::rename(tmp.c_str(), dst.c_str()) != 0) {
        std::remove(tmp.c_str());
        return false;
    }
    return true;
}

// Ensures existing Nintendo DS saves (.dsv, .sav, or .srm) from Libretro DeSmuME or
// RetroArch imports are picked up even when a .zip archive stem differs from its inner
// .nds filename or when an imported save lives directly in Documents/Libretro/Saves/.
static void PrepareCompatibleBatterySaveIfNeeded(NeoDesmumeMetalInstance* inst,
                                                 const std::string& loadRomPath) {
    if (!inst || inst->savesDir.empty()) return;
    const std::string ndsStem = FileStemFromPath(loadRomPath);
    if (ndsStem.empty()) return;

    const std::string canonicalDsv = inst->savesDir + "/" + ndsStem + ".dsv";
    if (FileExistsNonEmpty(canonicalDsv)) return;

    NSString* nsSavesDir = [NSString stringWithUTF8String:inst->savesDir.c_str()];
    [NSFileManager.defaultManager createDirectoryAtPath:nsSavesDir
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];

    const std::string origStem = FileStemFromPath(inst->romPath);
    const std::string parentDir = ParentDirOf(inst->savesDir);

    std::vector<std::string> dsvCandidates;
    if (!origStem.empty() && origStem != ndsStem) {
        dsvCandidates.push_back(inst->savesDir + "/" + origStem + ".dsv");
    }
    if (!parentDir.empty() && parentDir != inst->savesDir) {
        dsvCandidates.push_back(parentDir + "/" + ndsStem + ".dsv");
        if (!origStem.empty() && origStem != ndsStem) {
            dsvCandidates.push_back(parentDir + "/" + origStem + ".dsv");
        }
    }
    for (const std::string& cand : dsvCandidates) {
        if (FileExistsNonEmpty(cand) && CopyFileAtomic(cand, canonicalDsv)) {
            WriteSessionLog(inst, "save_imported_dsv src=%s dst=%s", cand.c_str(), canonicalDsv.c_str());
            return;
        }
    }

    // No .dsv found: check raw .sav / .srm so DeSmuME's BackupDevice auto-converts it to .dsv.
    const std::string canonicalSav = inst->savesDir + "/" + ndsStem + ".sav";
    if (FileExistsNonEmpty(canonicalSav)) return;

    std::vector<std::string> rawCandidates;
    if (!origStem.empty() && origStem != ndsStem) {
        rawCandidates.push_back(inst->savesDir + "/" + origStem + ".sav");
    }
    rawCandidates.push_back(inst->savesDir + "/" + ndsStem + ".srm");
    if (!origStem.empty() && origStem != ndsStem) {
        rawCandidates.push_back(inst->savesDir + "/" + origStem + ".srm");
    }
    if (!parentDir.empty() && parentDir != inst->savesDir) {
        rawCandidates.push_back(parentDir + "/" + ndsStem + ".sav");
        rawCandidates.push_back(parentDir + "/" + ndsStem + ".srm");
        if (!origStem.empty() && origStem != ndsStem) {
            rawCandidates.push_back(parentDir + "/" + origStem + ".sav");
            rawCandidates.push_back(parentDir + "/" + origStem + ".srm");
        }
    }
    for (const std::string& cand : rawCandidates) {
        if (FileExistsNonEmpty(cand) && CopyFileAtomic(cand, canonicalSav)) {
            WriteSessionLog(inst, "save_imported_raw src=%s dst=%s", cand.c_str(), canonicalSav.c_str());
            return;
        }
    }
}

static inline uint64_t ReadLe64(const uint8_t* p) {
    return uint64_t(ReadLe32(p)) | (uint64_t(ReadLe32(p + 4)) << 32);
}

static inline void WriteLe32(uint8_t* p, uint32_t v) {
    p[0] = uint8_t(v & 0xFFu);
    p[1] = uint8_t((v >> 8) & 0xFFu);
    p[2] = uint8_t((v >> 16) & 0xFFu);
    p[3] = uint8_t((v >> 24) & 0xFFu);
}

static long InflateRzipChunk(const uint8_t* input, uint32_t inputSize,
                             uint8_t* output, uint32_t outputSize) {
    const int windowBits[2] = {MAX_WBITS + 32, -MAX_WBITS};
    for (int attempt = 0; attempt < 2; ++attempt) {
        z_stream zs{};
        if (inflateInit2(&zs, windowBits[attempt]) != Z_OK) continue;
        zs.next_in = const_cast<Bytef*>(input);
        zs.avail_in = inputSize;
        zs.next_out = output;
        zs.avail_out = outputSize;
        const int rc = inflate(&zs, Z_FINISH);
        const uLong produced = zs.total_out;
        inflateEnd(&zs);
        if (rc == Z_STREAM_END && produced > 0) return long(produced);
    }
    return -1;
}

// Unwraps RetroArch #RZIPv1# compression and/or RewindBox Libretro RASTATE\x01 containers
// so save states created by Libretro DeSmuME or RetroArch load directly in DesmumeMetalCore.
static bool UnwrapLibretroOrRzipState(const std::vector<uint8_t>& fileData,
                                      std::vector<uint8_t>& outCoreState,
                                      std::string& outErr) {
    constexpr size_t kMaxUnpackedBytes = 64u * 1024u * 1024u;
    std::vector<uint8_t> working;
    const uint8_t* curPtr = fileData.data();
    size_t curLen = fileData.size();

    if (curLen >= 20u && std::memcmp(curPtr, "#RZIPv", 6) == 0 && curPtr[7] == '#') {
        if (curPtr[6] != 1) {
            outErr = "Unsupported RZIP save-state compression version.";
            return false;
        }
        const uint32_t chunkSize = ReadLe32(curPtr + 8);
        const uint64_t totalSize = ReadLe64(curPtr + 12);
        if (chunkSize == 0 || chunkSize > kMaxUnpackedBytes ||
            totalSize == 0 || totalSize > kMaxUnpackedBytes) {
            outErr = "Corrupt RZIP save-state header.";
            return false;
        }
        working.reserve(size_t(totalSize));
        std::vector<uint8_t> chunkBuf(chunkSize);
        size_t off = 20u;
        while (working.size() < totalSize) {
            if (off + 4u > curLen) {
                outErr = "Truncated RZIP save-state chunk header.";
                return false;
            }
            const uint32_t compSize = ReadLe32(curPtr + off);
            off += 4u;
            if (compSize == 0 || compSize > uint64_t(chunkSize) * 2u || compSize > curLen - off) {
                outErr = "Invalid RZIP save-state chunk size.";
                return false;
            }
            const long produced = InflateRzipChunk(curPtr + off, compSize, chunkBuf.data(), chunkSize);
            if (produced < 0) {
                outErr = "Failed to decompress RZIP save-state chunk.";
                return false;
            }
            const size_t take = std::min<size_t>(size_t(produced), size_t(totalSize - working.size()));
            working.insert(working.end(), chunkBuf.begin(), chunkBuf.begin() + take);
            off += compSize;
        }
        curPtr = working.data();
        curLen = working.size();
    }

    if (curLen >= 8u && std::memcmp(curPtr, "RASTATE", 7) == 0) {
        size_t off = 8u;
        while (off + 8u <= curLen) {
            const uint8_t* ident = curPtr + off;
            const uint32_t blockSize = ReadLe32(curPtr + off + 4);
            off += 8u;
            if (std::memcmp(ident, "END ", 4) == 0) break;
            if (blockSize > curLen - off) {
                outErr = "Truncated RASTATE block in save state.";
                return false;
            }
            if (std::memcmp(ident, "MEM ", 4) == 0) {
                outCoreState.assign(curPtr + off, curPtr + off + blockSize);
                return !outCoreState.empty();
            }
            const size_t aligned = (size_t(blockSize) + 7u) & ~size_t(7u);
            off += std::min(aligned, curLen - off);
        }
        outErr = "RASTATE save-state container is missing MEM block.";
        return false;
    }

    outCoreState.assign(curPtr, curPtr + curLen);
    return !outCoreState.empty();
}

// Wraps raw DeSmuME state bytes in RewindBox's canonical RASTATE\x01 container so save states
// created in DesmumeMetalCore also load cleanly in the Libretro DeSmuME backup core.
static std::vector<uint8_t> WrapLibretroRastate(const uint8_t* raw, size_t rawLen) {
    const size_t aligned = (rawLen + 7u) & ~size_t(7u);
    std::vector<uint8_t> out(8u + 8u + aligned + 8u, 0);
    std::memcpy(out.data(), "RASTATE", 7);
    out[7] = 1;
    std::memcpy(out.data() + 8, "MEM ", 4);
    WriteLe32(out.data() + 12, uint32_t(rawLen));
    if (rawLen > 0) {
        std::memcpy(out.data() + 16, raw, rawLen);
    }
    std::memcpy(out.data() + 16 + aligned, "END ", 4);
    WriteLe32(out.data() + 20 + aligned, 0);
    return out;
}

// ============================================================================
// Path / Log Shims for DeSmuME's path.cpp (no Libretro runtime involved)
// ============================================================================

static void HostLogCallback(enum retro_log_level level, const char* fmt, ...) {
    auto inst = AcquireActive();
    if (!inst || !fmt) return;
    char msg[1024];
    va_list args;
    va_start(args, fmt);
    std::vsnprintf(msg, sizeof(msg), fmt, args);
    va_end(args);
    size_t len = std::strlen(msg);
    while (len > 0 && (msg[len - 1] == '\n' || msg[len - 1] == '\r')) {
        msg[--len] = '\0';
    }
    if (len > 0) {
        WriteSessionLog(inst.get(), "[core/%d] %s", int(level), msg);
    }
}

static bool HostEnvironCallback(unsigned cmd, void* data) {
    auto inst = AcquireActive();
    if (!inst || !data) return false;
    if (cmd == RETRO_ENVIRONMENT_GET_SAVE_DIRECTORY) {
        *static_cast<const char**>(data) =
            inst->savesDir.empty() ? nullptr : inst->savesDir.c_str();
        return !inst->savesDir.empty();
    }
    if (cmd == RETRO_ENVIRONMENT_GET_SYSTEM_DIRECTORY) {
        *static_cast<const char**>(data) =
            inst->systemDir.empty() ? nullptr : inst->systemDir.c_str();
        return !inst->systemDir.empty();
    }
    return false;
}

// ============================================================================
// DeSmuME Message Box & CoreAudio SoundInterface
// ============================================================================

static void DmMsgInfo(const char* fmt, ...) {
    auto inst = AcquireActive();
    if (!inst || !fmt) return;
    char buf[512];
    va_list a;
    va_start(a, fmt);
    std::vsnprintf(buf, sizeof(buf), fmt, a);
    va_end(a);
    WriteSessionLog(inst.get(), "[info] %s", buf);
}

static bool DmMsgConfirm(const char* fmt, ...) {
    auto inst = AcquireActive();
    if (!inst || !fmt) return true;
    char buf[512];
    va_list a;
    va_start(a, fmt);
    std::vsnprintf(buf, sizeof(buf), fmt, a);
    va_end(a);
    WriteSessionLog(inst.get(), "[confirm] %s", buf);
    return true;
}

static void DmMsgError(const char* fmt, ...) {
    auto inst = AcquireActive();
    if (!inst || !fmt) return;
    char buf[512];
    va_list a;
    va_start(a, fmt);
    std::vsnprintf(buf, sizeof(buf), fmt, a);
    va_end(a);
    WriteSessionLog(inst.get(), "[error] %s", buf);
}

static void DmMsgWarn(const char* fmt, ...) {
    auto inst = AcquireActive();
    if (!inst || !fmt) return;
    char buf[512];
    va_list a;
    va_start(a, fmt);
    std::vsnprintf(buf, sizeof(buf), fmt, a);
    va_end(a);
    WriteSessionLog(inst.get(), "[warn] %s", buf);
}

static msgBoxInterface gMsgBoxWnd = {
    DmMsgInfo,
    DmMsgConfirm,
    DmMsgError,
    DmMsgWarn,
};

static thread_local NeoDesmumeMetalInstance* gEmuAudioInst = nullptr;

static inline void FlushCoreAudioBatchFor(NeoDesmumeMetalInstance* inst) {
    if (!inst || inst->audioBatchFrames == 0) return;
    inst->audioSink.PushStereoFrames(inst->audioBatch, inst->audioBatchFrames);
    inst->audioBatchFrames = 0;
}

static int SndMetalInit(int /*buffersize*/) {
    if (auto inst = AcquireActive()) inst->audioBatchFrames = 0;
    return 0;
}
static void SndMetalDeInit() {
    if (auto inst = AcquireActive()) inst->audioBatchFrames = 0;
}
static u32 SndMetalGetAudioSpace() { return 0; }
static void SndMetalMuteAudio() {}
static void SndMetalUnMuteAudio() {}
static void SndMetalSetVolume(int /*volume*/) {}
static void SndMetalUpdateAudio(s16* /*buffer*/, u32 /*num_samples*/) {}
static void SndMetalClearBuffer() {
    if (auto inst = AcquireActive()) {
        inst->audioBatchFrames = 0;
        inst->audioSink.ClearBuffer();
    }
}
static void SndMetalFetchSamples(s16* sampleBuffer, size_t sampleCount,
                                 ESynchMode /*synchMode*/,
                                 ISynchronizingAudioBuffer* /*theSynchronizer*/) {
    if (!sampleBuffer || sampleCount == 0) return;
    NeoDesmumeMetalInstance* inst = gEmuAudioInst;
    std::shared_ptr<NeoDesmumeMetalInstance> fallbackHold;
    if (!inst) {
        fallbackHold = AcquireActive();
        inst = fallbackHold.get();
        if (!inst) return;
    }
    if (sampleCount > kAudioBatchCapacity) {
        FlushCoreAudioBatchFor(inst);
        inst->audioSink.PushStereoFrames(sampleBuffer, sampleCount);
        return;
    }
    if (inst->audioBatchFrames + sampleCount > kAudioBatchCapacity) {
        FlushCoreAudioBatchFor(inst);
    }
    std::memcpy(inst->audioBatch + inst->audioBatchFrames * 2u,
                sampleBuffer, sampleCount * 2u * sizeof(int16_t));
    inst->audioBatchFrames += sampleCount;
}

static SoundInterface_struct gSndCoreAudio = {
    0,
    "Apple CoreAudio RemoteIO",
    SndMetalInit,
    SndMetalDeInit,
    SndMetalUpdateAudio,
    SndMetalGetAudioSpace,
    SndMetalMuteAudio,
    SndMetalUnMuteAudio,
    SndMetalSetVolume,
    SndMetalClearBuffer,
    SndMetalFetchSamples,
    nullptr
};

static u8 RbMetalMicReadSample(void) {
    NeoDesmumeMetalInstance* inst = gEmuAudioInst;
    if (!inst) return 0x40u;
    const uint32_t b = inst->buttons.load(std::memory_order_relaxed);
    const bool manualMic = inst->micPressed.load(std::memory_order_relaxed) ||
                           ((b & NEO_NDS_BTN_MIC) != 0);
    if (manualMic) {
        // Manual mic hotkey (L2 / quick menu) always works even when real iPhone mic is selected.
        static constexpr u8 kNoise[32] = {
            0xFC, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
            0xFF, 0xF5, 0xFF, 0xFF, 0xFF, 0xFF, 0x8E, 0xFF,
            0xF4, 0xE1, 0xBF, 0x9A, 0x71, 0x58, 0x5B, 0x5F,
            0x62, 0xC2, 0x25, 0x05, 0x01, 0x01, 0x01, 0x01
        };
        static uint32_t sIdx = 0;
        sIdx = (sIdx + 1u) & 31u;
        return kNoise[sIdx];
    }
    if (inst->realMicMode.load(std::memory_order_acquire)) {
        return inst->audioSink.ReadMicSample();
    }
    return 0x40u;
}

// ============================================================================
// Shader Library Loader (bundled default.metallib inside DesmumeMetalCore.framework)
// ============================================================================

static id<MTLLibrary> LoadBundledMetallib(id<MTLDevice> dev, std::string& outMetallibPath, std::string& outErr) {
    outMetallibPath.clear();
    if (!dev) {
        outErr = "No Metal device available";
        return nil;
    }
    Dl_info info{};
    if (dladdr(reinterpret_cast<const void*>(&LoadBundledMetallib), &info) == 0 || !info.dli_fname) {
        outErr = "Unable to locate DesmumeMetalCore.framework bundle path";
        return nil;
    }
    NSString* binPath = [NSString stringWithUTF8String:info.dli_fname];
    NSString* fwDir = [binPath stringByDeletingLastPathComponent];
    NSString* mlPath = [fwDir stringByAppendingPathComponent:@"default.metallib"];
    if (mlPath.UTF8String) {
        outMetallibPath = mlPath.UTF8String;
    }
    NSURL* url = [NSURL fileURLWithPath:mlPath];
    NSError* err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithURL:url error:&err];
    if (!lib) {
        outErr = err ? std::string(err.localizedDescription.UTF8String) : "Failed to load default.metallib";
    }
    return lib;
}

static id<MTLBinaryArchive> OpenBinaryArchive(id<MTLDevice> dev, const std::string& cacheDir,
                                              const std::string& metallibPath,
                                              std::string& outPath) {
    if (!dev || cacheDir.empty()) return nil;
    NSString* dir = [NSString stringWithUTF8String:cacheDir.c_str()];
    [NSFileManager.defaultManager createDirectoryAtPath:dir
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
    NSString* path = [dir stringByAppendingPathComponent:@"desmume_metal_pso.metallib"];
    NSString* verPath = [dir stringByAppendingPathComponent:@"desmume_metal_pso.ver"];
    outPath = path.UTF8String;

    struct stat mlStat{};
    const bool hasMlStat = !metallibPath.empty() && stat(metallibPath.c_str(), &mlStat) == 0;
    char curVer[256];
    std::snprintf(curVer, sizeof(curVer), "%s|%llu|%lld",
                  NEO_DESMUME_METAL_SOURCE_REVISION,
                  static_cast<unsigned long long>(hasMlStat ? mlStat.st_size : 0),
                  static_cast<long long>(hasMlStat ? mlStat.st_mtime : 0));

    bool verMatches = false;
    if (FILE* vf = std::fopen(verPath.UTF8String, "rb")) {
        char oldVer[256] = {0};
        const size_t n = std::fread(oldVer, 1, sizeof(oldVer) - 1, vf);
        std::fclose(vf);
        oldVer[n] = '\0';
        verMatches = (std::strcmp(oldVer, curVer) == 0);
    }
    if (!verMatches) {
        std::remove(outPath.c_str());
        if (FILE* vf = std::fopen(verPath.UTF8String, "wb")) {
            std::fwrite(curVer, 1, std::strlen(curVer), vf);
            std::fclose(vf);
        }
    }

    MTLBinaryArchiveDescriptor* desc = [MTLBinaryArchiveDescriptor new];
    if (verMatches && [NSFileManager.defaultManager isReadableFileAtPath:path]) {
        desc.url = [NSURL fileURLWithPath:path];
    }
    NSError* err = nil;
    id<MTLBinaryArchive> arch = [dev newBinaryArchiveWithDescriptor:desc error:&err];
    if (!arch && desc.url != nil) {
        std::remove(outPath.c_str());
        desc.url = nil;
        arch = [dev newBinaryArchiveWithDescriptor:desc error:&err];
    }
    return arch;
}

static void SaveBinaryArchive(NeoDesmumeMetalInstance* inst, bool force = false) {
    if (!inst || !inst->binaryArchive || inst->archivePath.empty()) return;
    inst->runtime.SaveBinaryArchive(inst->binaryArchive, inst->archivePath, force);
}

// ============================================================================
// Apply Live Graphics & 3D Renderer Settings
// ============================================================================

static void ResetDirect2D3DState(bool keepEnabled, bool invalidateVram) {
    if (!keepEnabled) {
        gRbMetalDirect2D3D.enabled = 0u;
        gRbMetalDirect2D3D.rendererReady = 0u;
    }
    gRbMetalDirect2D3D.fallbackCooldown = 0u;
    gRbMetalDirect2D3D.captureActive = 0u;
    gRbMetalDirect2D3D.captureSrc3DOnly = 0u;
    gRbMetalDirect2D3D.captureWriteBlock = 0u;
    for (int i = 0; i < 2; ++i) {
        gRbMetalDirect2D3D.engine[i].eligible = 0u;
        gRbMetalDirect2D3D.engine[i].used = 0u;
        gRbMetalDirect2D3D.engine[i].aborted = 0u;
        gRbMetalDirect2D3D.engine[i].sourceBlock = -1;
        gRbMetalDirect2D3D.engine[i].isVramDisplayMode = 0u;
    }
    if (invalidateVram) {
        for (int b = 0; b < 4; ++b) {
            gRbMetalDirect2D3D.vramGpuValid[b] = 0u;
            gRbMetalDirect2D3D.vramNativeDirty[b] = 0u;
        }
    }
}

static int SyncMetalVramBankNativeBridge(int blockID, int blocking,
                                         void* dstNative16, void* dstCaptureCopy16) {
    auto inst = AcquireActive();
    if (!inst || !inst->presenter) return 0;
    return inst->presenter->SyncVramBankToNative(
        blockID, blocking != 0, dstNative16, dstCaptureCopy16);
}

static uint32_t ResolveEffectiveVisualTheme(const NeoDesmumeMetalInstance* inst) {
    if (!inst) return 3u;
    const uint32_t req = inst->visualTheme.load(std::memory_order_relaxed);
    if (req >= 1u && req <= 5u) return req;
    const uint32_t det = inst->autoVisualTheme.load(std::memory_order_relaxed);
    return (det >= 1u && det <= 5u) ? det : 3u;
}

static uint32_t DetectAutoVisualTheme(const std::string& ndsPath, std::string& outGameCode) {
    outGameCode.clear();
    std::string internalTitle;
    if (FILE* f = std::fopen(ndsPath.c_str(), "rb")) {
        uint8_t hdr[20] = {0};
        if (std::fread(hdr, 1, sizeof(hdr), f) == sizeof(hdr)) {
            for (int i = 0; i < 12; ++i) {
                const uint8_t ch = hdr[i];
                if (ch == 0) break;
                if (ch >= 0x20 && ch <= 0x7E) internalTitle.push_back(char(ch));
            }
            bool validCode = true;
            std::string code;
            code.reserve(4);
            for (int i = 12; i < 16; ++i) {
                const uint8_t ch = hdr[i];
                if ((ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9')) {
                    code.push_back(char(ch));
                } else {
                    validCode = false;
                    break;
                }
            }
            if (validCode && code.size() == 4) {
                outGameCode = code;
            }
        }
        std::fclose(f);
    }

    if (outGameCode.size() >= 3) {
        const std::string pfx = outGameCode.substr(0, 3);
        auto matchesAny = [&](std::initializer_list<const char*> list) -> bool {
            for (const char* item : list) {
                if (pfx == item) return true;
            }
            return false;
        };
        // 1: Racing & Arcade
        if (matchesAny({"AMC", "A8T", "ARR", "ASR", "A3Y", "CTM", "BT9", "ANF", "ANU", "A8C",
                        "BNS", "AAS", "AA2", "A3B", "AY9", "COL", "AMP", "B5B", "YM8"})) {
            return NEO_NDS_THEME_RACING_ARCADE;
        }
        // 2: Cozy & Pastel
        if (matchesAny({"ADM", "ADG", "AD2", "AD3", "AD5", "ADA", "APA", "CPU", "IPK", "IPG",
                        "IRB", "IRA", "IRE", "IRD", "Y4P", "C2S", "B3R", "ABC", "A4N", "BHR",
                        "YBI", "AYW", "A5K", "YKW", "B7K", "ASP", "YLZ", "A5F", "YLT", "C3J",
                        "BLF", "ACJ", "CCW", "AZL", "CCQ"})) {
            return NEO_NDS_THEME_COZY_PASTEL;
        }
        // 3: 3D Adventure & Action
        if (matchesAny({"ASM", "AZE", "BKI", "A2D", "YKG", "BK9", "AMH", "AFX", "BOK", "CDX",
                        "ANG", "YGX", "BXS", "YSC", "AL5", "AL7", "AC8", "YCM", "ASQ", "YSP",
                        "AR8", "ARY"})) {
            return NEO_NDS_THEME_ADVENTURE_3D;
        }
        // 4: RPG & Dark Worlds
        if (matchesAny({"YDQ", "YV4", "YV5", "YV6", "AJR", "CJR", "AFF", "YF4", "A7F", "CFQ",
                        "BFX", "A8F", "BO5", "BRJ", "BMJ", "CDV", "TDV", "AEO", "YEO", "BJ3",
                        "ACV", "ACB", "YR9", "ARJ", "CLJ", "YEE", "BEE", "BE8", "AWL", "YFE",
                        "BFE", "AWR", "AW2", "ABH", "ADW", "BD2", "YG4", "YKU", "C6P"})) {
            return NEO_NDS_THEME_RPG_DARK;
        }
        // 5: 2D & Hybrid (zero synthetic 3D shadows)
        if (matchesAny({"YQU", "AGY", "A2G", "A3G", "YGS", "C32", "AWH", "B4K", "BSK", "BGT",
                        "ATR", "AP9", "AND", "ANM", "ACL", "AZW", "UOR", "AOB", "AEE", "ARZ",
                        "YZX", "A7M", "YC4"})) {
            return NEO_NDS_THEME_2D_HYBRID;
        }
    }

    const std::string hay = ToLowerAscii(internalTitle + " " + ndsPath);
    auto hasAny = [&](std::initializer_list<const char*> needles) -> bool {
        for (const char* n : needles) {
            if (hay.find(n) != std::string::npos) return true;
        }
        return false;
    };
    if (hasAny({"mario kart", "ridge racer", "diddy kong", "trackmania", "asphalt", "need for speed", "sonic rush", "all-stars racing"})) {
        return NEO_NDS_THEME_RACING_ARCADE;
    }
    if (hasAny({"animal crossing", "nintendogs", "pokemon", "pok\xC3\xA9mon", "harvest moon", "rune factory", "yoshi", "kirby", "layton", "cooking mama", "tomodachi"})) {
        return NEO_NDS_THEME_COZY_PASTEL;
    }
    if (hasAny({"dragon quest", "final fantasy", "suikoden", "valkyrie", "luminous arc", "tales of", "ni no kuni", "castlevania", "resident evil", "golden sun", "etrian", "radiant historia", "shin megami", "dementium", "fire emblem", "advance wars", "inazuma", "mario & luigi", "world ends with you"})) {
        return NEO_NDS_THEME_RPG_DARK;
    }
    if (hasAny({"ace attorney", "phoenix wright", "apollo justice", "chrono trigger", "tetris", "picross", "warioware", "hotel dusk", "ghost trick", "brain age", "brain training", "mega man zx", "metal slug", "contra 4", "999"})) {
        return NEO_NDS_THEME_2D_HYBRID;
    }
    return NEO_NDS_THEME_ADVENTURE_3D;
}

static uint32_t DetectAutoGameProfile(const std::string& ndsPath, const std::string& gameCode) {
    if (gameCode.size() >= 3) {
        const std::string pfx = gameCode.substr(0, 3);
        if (pfx == "YG4") {
            return DesmumeMetal::METAL3D_GAME_PROFILE_SUIKODEN_TIERKREIS;
        }
        if (pfx == "AJR" || pfx == "CJR") {
            return DesmumeMetal::METAL3D_GAME_PROFILE_DQM_JOKER;
        }
        if (pfx == "AZE" || pfx == "BKI") {
            return DesmumeMetal::METAL3D_GAME_PROFILE_ZELDA_DS;
        }
        if (pfx == "ADA" || pfx == "APA" || pfx == "CPU" ||
            pfx == "IPK" || pfx == "IPG" ||
            pfx == "IRB" || pfx == "IRA" || pfx == "IRE" || pfx == "IRD") {
            return DesmumeMetal::METAL3D_GAME_PROFILE_POKEMON_DS;
        }
        if (pfx == "ARY") {
            return DesmumeMetal::METAL3D_GAME_PROFILE_RAYMAN_DS;
        }
    }
    std::string internalTitle;
    if (FILE* f = std::fopen(ndsPath.c_str(), "rb")) {
        uint8_t hdr[12] = {0};
        if (std::fread(hdr, 1, sizeof(hdr), f) == sizeof(hdr)) {
            for (int i = 0; i < 12; ++i) {
                const uint8_t ch = hdr[i];
                if (ch == 0) break;
                if (ch >= 0x20 && ch <= 0x7E) internalTitle.push_back(char(ch));
            }
        }
        std::fclose(f);
    }
    const std::string hay = ToLowerAscii(internalTitle + " " + ndsPath);
    if (hay.find("suikoden") != std::string::npos) {
        return DesmumeMetal::METAL3D_GAME_PROFILE_SUIKODEN_TIERKREIS;
    }
    if (hay.find("dragon quest monsters") != std::string::npos ||
        hay.find("dqm") != std::string::npos) {
        return DesmumeMetal::METAL3D_GAME_PROFILE_DQM_JOKER;
    }
    if (hay.find("phantom hourglass") != std::string::npos ||
        hay.find("spirit tracks") != std::string::npos) {
        return DesmumeMetal::METAL3D_GAME_PROFILE_ZELDA_DS;
    }
    if ((hay.find("pokemon") != std::string::npos || hay.find("pok\xC3\xA9mon") != std::string::npos) &&
        (hay.find("diamond") != std::string::npos || hay.find("diamant") != std::string::npos ||
         hay.find("pearl") != std::string::npos || hay.find("perle") != std::string::npos ||
         hay.find("platinum") != std::string::npos || hay.find("platine") != std::string::npos ||
         hay.find("heartgold") != std::string::npos || hay.find("soulsilver") != std::string::npos ||
         hay.find("coeur") != std::string::npos || hay.find("argent") != std::string::npos ||
         hay.find("black") != std::string::npos || hay.find("white") != std::string::npos ||
         hay.find("noir") != std::string::npos || hay.find("blanc") != std::string::npos)) {
        return DesmumeMetal::METAL3D_GAME_PROFILE_POKEMON_DS;
    }
    if (hay.find("rayman") != std::string::npos) {
        return DesmumeMetal::METAL3D_GAME_PROFILE_RAYMAN_DS;
    }
    return DesmumeMetal::METAL3D_GAME_PROFILE_DEFAULT;
}

static void ApplyCoreSettingsLocked(NeoDesmumeMetalInstance* inst, bool forceInitial) {
    NeoDesmumeMetalGraphicsConfig cfg{};
    {
        std::lock_guard<std::mutex> lk(inst->configMutex);
        cfg = inst->graphics;
    }

    const uint32_t scale = std::clamp<uint32_t>(cfg.resolutionScale, 1u, 10u);
    const uint32_t rendererMode = (cfg.rendererMode == NEO_NDS_RENDERER_SOFTWARE_REF)
                                      ? NEO_NDS_RENDERER_SOFTWARE_REF
                                      : NEO_NDS_RENDERER_METAL_HW;

    DesmumeMetal::Metal3DSettings m3d{};
    m3d.textureSmoothing = (cfg.textureSmoothing != 0);
    m3d.edgeMarking = (cfg.edgeMarking != 0);
    m3d.fogEnabled = (cfg.fogEnabled != 0);
    m3d.textureScaling = (cfg.textureScaling == 2 || cfg.textureScaling == 4) ? cfg.textureScaling : 1u;
    m3d.msaaSamples = inst->msaaSamples.load(std::memory_order_relaxed);
    m3d.shadowMode = inst->shadowMode.load(std::memory_order_relaxed);
    m3d.smaaPreset = inst->smaaPreset.load(std::memory_order_relaxed);
    m3d.visualTheme = ResolveEffectiveVisualTheme(inst);
    m3d.gameProfile = inst->autoGameProfile.load(std::memory_order_relaxed);
    m3d.textureFilterMode = inst->lightingTexFilterMode.load(std::memory_order_relaxed);
    m3d.hasExplicitLighting = inst->hasLightingConfig.load(std::memory_order_acquire);
    m3d.aoMode = inst->lightingAoMode.load(std::memory_order_relaxed);
    m3d.aoDistance = inst->lightingAoDistance.load(std::memory_order_relaxed);
    m3d.smoothedModels = inst->lightingSmoothedModels.load(std::memory_order_relaxed);
    m3d.billboardModels = inst->lightingBillboardModels.load(std::memory_order_relaxed);
    m3d.sunShadows = inst->lightingSunShadows.load(std::memory_order_relaxed);
    m3d.rimLight = inst->lightingRimLight.load(std::memory_order_relaxed);
    DesmumeMetal::ApplyMetal3DSettings(m3d);

    CommonSettings.GFX3D_EdgeMark = m3d.edgeMarking;
    CommonSettings.GFX3D_Fog = m3d.fogEnabled;
    CommonSettings.GFX3D_Renderer_TextureSmoothing = m3d.textureSmoothing;
    CommonSettings.GFX3D_Renderer_TextureScalingFactor = int(m3d.textureScaling);

    if (inst->presenter) {
        inst->presenter->ApplyConfig(cfg);
        inst->presenter->SetTextureFilterMode(m3d.textureFilterMode, m3d.visualTheme);
    }

    const bool wantDirect = (rendererMode == NEO_NDS_RENDERER_METAL_HW && scale >= 2u);
    bool invalidateVramTargets = !wantDirect;
    if (GPU) {
        const int wantedCoreId =
            (rendererMode == NEO_NDS_RENDERER_SOFTWARE_REF) ? GPU3D_SOFTRASTERIZER : GPU3D_METAL;
        const bool rendererChanged =
            forceInitial || inst->activeRenderer.load(std::memory_order_relaxed) != rendererMode;
        const size_t wantedW = size_t(GPU_FRAMEBUFFER_NATIVE_WIDTH) * scale;
        const size_t wantedH = size_t(GPU_FRAMEBUFFER_NATIVE_HEIGHT) * scale;
        const bool sizeChanged =
            forceInitial ||
            GPU->GetCustomFramebufferWidth() != wantedW ||
            GPU->GetCustomFramebufferHeight() != wantedH;
        if (rendererChanged || sizeChanged || !wantDirect) {
            invalidateVramTargets = true;
            GPUEngineA* engMain = GPU->GetEngineMain();
            if (engMain) {
                for (size_t b = 0; b < 4; ++b) {
                    if (gRbMetalDirect2D3D.vramGpuValid[b] != 0 ||
                        gRbMetalDirect2D3D.vramNativeDirty[b] != 0) {
                        engMain->RbFallbackGpuVramBankToNative(b);
                    }
                }
            }
        }
        if (rendererChanged) {
            GPU->Change3DRendererByID(wantedCoreId);
            inst->activeRenderer.store(rendererMode, std::memory_order_relaxed);
            WriteSessionLog(inst, "renderer_switched=%s",
                            rendererMode == NEO_NDS_RENDERER_METAL_HW ? "metal4_hw" : "softrasterizer_ref");
        }
        if (sizeChanged) {
            GPU->SetCustomFramebufferSize(wantedW, wantedH);
            inst->activeScale.store(scale, std::memory_order_relaxed);
            WriteSessionLog(inst, "internal_resolution=%zux%zu (scale=%ux)", wantedW, wantedH, scale);
        }
    }

    if (invalidateVramTargets) {
        ResetDirect2D3DState(true, true);
        if (inst->presenter) {
            inst->presenter->InvalidateVramCaptureTargets(true);
        }
    }

    const bool wantWarmupEnh = m3d.hasExplicitLighting
        ? (m3d.sunShadows || m3d.smoothedModels || m3d.billboardModels || m3d.rimLight)
        : (m3d.shadowMode > 0u && m3d.visualTheme != NEO_NDS_THEME_2D_HYBRID);
    if (wantWarmupEnh) {
        DesmumeMetal::WarmupMetal3DEnhancedPipelines();
    }

    gRbMetalDirect2D3D.enabled = wantDirect ? 1u : 0u;
    gRbMetalDirect2D3D.fallbackCooldown = 0u;
}

// ============================================================================
// Emulation Thread Mach Real-Time P-Core Policy & P-Core Occupancy Helper
// ============================================================================

#ifdef REWINDBOX_PERF
static size_t DetectEfficiencyCoreCount() {
    int32_t eCores = 0;
    size_t sz = sizeof(eCores);
    if (sysctlbyname("hw.perflevel1.logicalcpu", &eCores, &sz, nullptr, 0) == 0 &&
        eCores > 0 && size_t(eCores) < RB_PERF_CPU_SLOTS) {
        return size_t(eCores);
    }
    const int ncpu = int(NSProcessInfo.processInfo.activeProcessorCount);
    if (ncpu > 2 && size_t(ncpu) <= RB_PERF_CPU_SLOTS) {
        return size_t(ncpu - 2);
    }
    return 0;
}
#endif

// Temporary live CPU clock estimator (runs once every 120 frames, ~10 us total)
static double MeasureLiveCpuGhz(unsigned* outCoreId) {
#ifdef REWINDBOX_PERF
    if (outCoreId) *outCoreId = rb_perf_cpu();
#else
    if (outCoreId) *outCoreId = 0u;
#endif
#if defined(__aarch64__) || defined(__arm64__)
    uint64_t bestNs = UINT64_MAX;
    for (int trial = 0; trial < 3; ++trial) {
        uint64_t acc = 0;
        const uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        for (int i = 0; i < 1024; ++i) {
            __asm__ volatile(
                "add %0, %0, #1\n" "add %0, %0, #1\n" "add %0, %0, #1\n" "add %0, %0, #1\n"
                "add %0, %0, #1\n" "add %0, %0, #1\n" "add %0, %0, #1\n" "add %0, %0, #1\n"
                "add %0, %0, #1\n" "add %0, %0, #1\n" "add %0, %0, #1\n" "add %0, %0, #1\n"
                "add %0, %0, #1\n" "add %0, %0, #1\n" "add %0, %0, #1\n" "add %0, %0, #1\n"
                : "+r"(acc));
        }
        const uint64_t dt = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0;
        if (dt > 0 && dt < bestNs) {
            bestNs = dt;
        }
    }
    if (bestNs == UINT64_MAX || bestNs == 0) return 0.0;
    return 16384.0 / double(bestNs);
#else
    return 0.0;
#endif
}

// ============================================================================
// Emulation Thread (59.8261 Hz Paced DS Main Loop)
// Uses pure QOS_CLASS_USER_INTERACTIVE (TH_BUCKET_SHARE_FG) without Mach RT
// THREAD_TIME_CONSTRAINT_POLICY so XNU never strips QoS or demotes on overruns.
// ============================================================================

static void EmulationLoop(std::shared_ptr<NeoDesmumeMetalInstance> instPtr) {
    NeoDesmumeMetalInstance* inst = instPtr.get();
    pthread_setname_np("DesmumeMetal.Emu");
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);

    using Clock = std::chrono::steady_clock;
    const auto framePeriod = std::chrono::duration_cast<Clock::duration>(
        std::chrono::duration<double>(1.0 / kNdsNativeFps));

    auto nextDeadline = Clock::now();
    auto fpsWindowStart = Clock::now();
    uint32_t windowFrames = 0;
    uint32_t frameIdx = 0;
    uint32_t perfLogFrames = 0;
    uint32_t cpuCustomIdleFrames = 0;
    bool lastAudioFastForward = false;
    double sumEmuMs = 0.0, sumPresMs = 0.0, sumUpMs = 0.0, sumNd1Ms = 0.0, sumNd2Ms = 0.0;
    auto diag3DStart = DesmumeMetal::GetMetal3DDiagSnapshot();
    auto diagRtStart = inst->runtime.TakeDiagSnapshotAndResetMax();
    DesmumeMetal::MetalPresenter::DiagSnapshot diagPresStart =
        inst->presenter ? inst->presenter->GetDiagSnapshot() : DesmumeMetal::MetalPresenter::DiagSnapshot{};
#ifdef REWINDBOX_PERF
    const size_t eCoreCount = DetectEfficiencyCoreCount();
    RbPerf perfSnapStart = rb_perf_snapshot();
#else
    const size_t eCoreCount = 0;
#endif

    while (!inst->stopRequested.load(std::memory_order_acquire)) {
        if (inst->paused.load(std::memory_order_acquire)) {
            if (lastAudioFastForward) {
                inst->audioSink.SetFastForward(false);
                lastAudioFastForward = false;
            }
            std::unique_lock<std::mutex> lk(inst->pauseMutex);
            inst->pauseCv.wait_for(lk, std::chrono::milliseconds(25), [inst] {
                return !inst->paused.load(std::memory_order_acquire) ||
                       inst->stopRequested.load(std::memory_order_acquire);
            });
            nextDeadline = Clock::now();
            fpsWindowStart = Clock::now();
            windowFrames = 0;
            continue;
        }

        const auto frameStart = Clock::now();
        bool fastForward = false;
        {
            std::lock_guard<std::mutex> lk(inst->coreMutex);
            if (inst->graphicsDirty.exchange(false, std::memory_order_acq_rel)) {
                ApplyCoreSettingsLocked(inst, false);
            }
            {
                std::lock_guard<std::mutex> clk(inst->configMutex);
                fastForward = (inst->graphics.fastForward != 0);
            }
            if (fastForward != lastAudioFastForward) {
                inst->audioSink.SetFastForward(fastForward);
                lastAudioFastForward = fastForward;
            }

            // Apply digital buttons, touch, lid, and microphone
            const uint32_t b = inst->buttons.load(std::memory_order_relaxed);
            const int8_t padX = ((b & NEO_NDS_BTN_RIGHT) != 0 ? 1 : 0) - ((b & NEO_NDS_BTN_LEFT) != 0 ? 1 : 0);
            const int8_t padY = ((b & NEO_NDS_BTN_UP) != 0 ? 1 : 0) - ((b & NEO_NDS_BTN_DOWN) != 0 ? 1 : 0);
            DesmumeMetal::SetMetal3DPlayerPadInput(padX, padY);
            const bool lid = inst->lidClosed.load(std::memory_order_relaxed) ||
                             ((b & NEO_NDS_BTN_LID) != 0);
            const bool mic = inst->micPressed.load(std::memory_order_relaxed) ||
                             ((b & NEO_NDS_BTN_MIC) != 0);

            if (inst->touchDown.load(std::memory_order_relaxed)) {
                NDS_setTouchPos(inst->touchX.load(std::memory_order_relaxed),
                                inst->touchY.load(std::memory_order_relaxed));
            } else {
                NDS_releaseTouch();
            }

            NDS_setPad(
                (b & NEO_NDS_BTN_RIGHT) != 0,
                (b & NEO_NDS_BTN_LEFT) != 0,
                (b & NEO_NDS_BTN_DOWN) != 0,
                (b & NEO_NDS_BTN_UP) != 0,
                (b & NEO_NDS_BTN_SELECT) != 0,
                (b & NEO_NDS_BTN_START) != 0,
                (b & NEO_NDS_BTN_B) != 0,
                (b & NEO_NDS_BTN_A) != 0,
                (b & NEO_NDS_BTN_Y) != 0,
                (b & NEO_NDS_BTN_X) != 0,
                (b & NEO_NDS_BTN_L) != 0,
                (b & NEO_NDS_BTN_R) != 0,
                false,
                lid);
            NDS_setMic(mic);

            NDS_beginProcessingInput();
            NDS_endProcessingInput();

            if (inst->presenterEvictPending.exchange(false, std::memory_order_acq_rel) && inst->presenter) {
                if (GPU && GPU->GetEngineMain()) {
                    for (size_t b = 0; b < 4; ++b) {
                        if (gRbMetalDirect2D3D.vramGpuValid[b] != 0 ||
                            gRbMetalDirect2D3D.vramNativeDirty[b] != 0) {
                            GPU->GetEngineMain()->RbFallbackGpuVramBankToNative(b);
                        }
                    }
                }
                inst->presenter->EvictTransientTargets();
            }

            if (GPU && GPU->GetEngineMain()) {
                GPUEngineA* engMain = GPU->GetEngineMain();
                for (size_t b = 0; b < 4; ++b) {
                    if (gRbMetalDirect2D3D.vramNativeDirty[b] != 0) {
                        engMain->RbSyncGpuVramBankNativeIfReady(b);
                    }
                }
            }

            // Keep pure-2D screens at native 256x192 (GPU scales cleanly via Metal / MetalFX Spatial)
            GPU->SetWillAutoResolveToCustomBuffer(false);
            struct ScopedEmuAudioBind {
                explicit ScopedEmuAudioBind(NeoDesmumeMetalInstance* p) { gEmuAudioInst = p; }
                ~ScopedEmuAudioBind() { gEmuAudioInst = nullptr; }
            };
            {
                ScopedEmuAudioBind audioBind(inst);
                NDS_exec<false>();
            }

            FlushCoreAudioBatchFor(inst);
            SPU_Emulate_user();
            const auto afterEmu = Clock::now();

            // Do not submit a stray Metal 4 presentation frame onto a dismissing or paused layer.
            if (inst->stopRequested.load(std::memory_order_acquire) ||
                inst->paused.load(std::memory_order_acquire)) {
                continue;
            }

            // Grab display pointers (custom high-res buffer if 3D/custom ran, else compact 256x192 native)
            const NDSDisplayInfo& di = GPU->GetDisplayInfo();
            DesmumeMetal::DualScreenFrame dsf{};
            if (di.didPerformCustomRender[NDSDisplayID_Main]) {
                dsf.topRgba = di.customBuffer[NDSDisplayID_Main];
                dsf.topWidth = uint32_t(di.customWidth);
                dsf.topHeight = uint32_t(di.customHeight);
            } else {
                dsf.topRgba = di.nativeBuffer[NDSDisplayID_Main];
                dsf.topWidth = GPU_FRAMEBUFFER_NATIVE_WIDTH;
                dsf.topHeight = GPU_FRAMEBUFFER_NATIVE_HEIGHT;
            }
            if (di.didPerformCustomRender[NDSDisplayID_Touch]) {
                dsf.bottomRgba = di.customBuffer[NDSDisplayID_Touch];
                dsf.bottomWidth = uint32_t(di.customWidth);
                dsf.bottomHeight = uint32_t(di.customHeight);
            } else {
                dsf.bottomRgba = di.nativeBuffer[NDSDisplayID_Touch];
                dsf.bottomWidth = GPU_FRAMEBUFFER_NATIVE_WIDTH;
                dsf.bottomHeight = GPU_FRAMEBUFFER_NATIVE_HEIGHT;
            }
            dsf.frameIndex = frameIdx++;

            bool usedDirect3D = false;
            int8_t engine0BoundScreenSlot = -1;
            const bool capUsesSrcA = (gRbMetalDirect2D3D.captureActive != 0) &&
                                     (gRbMetalDirect2D3D.captureSrcMode != 1u);
            const bool needLive3D =
                (gRbMetalDirect2D3D.engine[0].eligible && gRbMetalDirect2D3D.engine[0].used &&
                 !gRbMetalDirect2D3D.engine[0].aborted && gRbMetalDirect2D3D.engine[0].sourceBlock < 0) ||
                (capUsesSrcA && !gRbMetalDirect2D3D.engine[0].aborted);
            const DesmumeMetal::Metal3DDirectOutput d3d =
                needLive3D ? DesmumeMetal::GetMetal3DDirectOutput() : DesmumeMetal::Metal3DDirectOutput{};
            const bool live3DValid = (d3d.colorTex != nil && d3d.width > 0 && d3d.height > 0 && d3d.slot >= 0);

            for (int eid = 0; eid < 2; ++eid) {
                const RbMetalDirectPlane& pl = gRbMetalDirect2D3D.engine[eid];
                if (!pl.eligible || !pl.used || pl.aborted) continue;
                const NDSDisplayID dID = (pl.targetDisplayID == NDSDisplayID_Touch)
                                             ? NDSDisplayID_Touch
                                             : NDSDisplayID_Main;
                if (!di.isDisplayEnabled[dID]) continue;
                const int targetIdx = (dID == NDSDisplayID_Touch) ? 1 : 0;
                if (pl.sourceBlock < 0) {
                    if (!live3DValid) continue;
                    auto& dst = dsf.direct3D[targetIdx];
                    dst.active = true;
                    dst.tex3D = d3d.colorTex;
                    dst.depthTex = d3d.depthTex;
                    dst.shadowTex = d3d.shadowTex;
                    dst.vramBlock = -1;
                    dst.width3D = d3d.width;
                    dst.height3D = d3d.height;
                    dst.shWidth = d3d.shWidth;
                    dst.shHeight = d3d.shHeight;
                    dst.useWBuffer = d3d.useWBuffer;
                    dst.shadowMode = d3d.shadowMode;
                    dst.aaPreset = d3d.aaPreset;
                    dst.clearDepth = d3d.clearDepth;
                    dst.fusedEnhance = d3d.fusedEnhance;
                    dst.superResActive = d3d.superResActive;
                    dst.slot3D = d3d.slot;
                    dst.readyEventVal3D = d3d.readyEventVal;
                    dst.underRgba = &pl.underRgba[0][0];
                    dst.overRgba = &pl.overRgba[0][0];
                    dst.line3D = pl.line;
                    if (targetIdx == 0) {
                        dsf.topWidth = d3d.width;
                        dsf.topHeight = d3d.height;
                    } else {
                        dsf.bottomWidth = d3d.width;
                        dsf.bottomHeight = d3d.height;
                    }
                    if (eid == 0) {
                        engine0BoundScreenSlot = int8_t(targetIdx);
                    }
                    usedDirect3D = true;
                } else if (pl.sourceBlock < 4 && inst->presenter) {
                    const uint32_t vw = uint32_t(di.customWidth);
                    const uint32_t vh = uint32_t(di.customHeight);
                    if (!inst->presenter->HasValidVramCaptureTex(pl.sourceBlock, vw, vh)) continue;
                    auto& dst = dsf.direct3D[targetIdx];
                    dst.active = true;
                    dst.tex3D = nil;
                    dst.vramBlock = pl.sourceBlock;
                    dst.width3D = vw;
                    dst.height3D = vh;
                    dst.slot3D = -1;
                    dst.readyEventVal3D = 0;
                    dst.underRgba = &pl.underRgba[0][0];
                    dst.overRgba = &pl.overRgba[0][0];
                    dst.line3D = pl.line;
                    if (targetIdx == 0) {
                        dsf.topWidth = vw;
                        dsf.topHeight = vh;
                    } else {
                        dsf.bottomWidth = vw;
                        dsf.bottomHeight = vh;
                    }
                    usedDirect3D = true;
                }
            }

            const bool capSrcReady =
                (gRbMetalDirect2D3D.captureSrcMode == 1u)
                    ? (di.customWidth > 0 && di.customHeight > 0)
                    : live3DValid;
            if (gRbMetalDirect2D3D.captureActive && !gRbMetalDirect2D3D.engine[0].aborted &&
                gRbMetalDirect2D3D.captureWriteBlock < 4u && capSrcReady) {
                auto& cap = dsf.directCapture;
                cap.active = true;
                cap.srcMode = gRbMetalDirect2D3D.captureSrcMode;
                cap.src3DOnly = (gRbMetalDirect2D3D.captureSrc3DOnly != 0);
                cap.writeBlock = gRbMetalDirect2D3D.captureWriteBlock;
                cap.readBlock = gRbMetalDirect2D3D.captureReadBlock;
                cap.readIsGpu = (gRbMetalDirect2D3D.captureReadIsGpu != 0);
                cap.readIsBlank = (gRbMetalDirect2D3D.captureReadIsBlank != 0);
                cap.eva = gRbMetalDirect2D3D.captureEva;
                cap.evb = gRbMetalDirect2D3D.captureEvb;
                cap.reuseScreenSlot = (cap.srcMode == 1u || cap.src3DOnly) ? int8_t(-1) : engine0BoundScreenSlot;
                if (cap.srcMode != 1u) {
                    cap.tex3D = d3d.colorTex;
                    cap.width = d3d.width;
                    cap.height = d3d.height;
                    cap.slot3D = d3d.slot;
                    cap.readyEventVal3D = d3d.readyEventVal;
                    if (!cap.src3DOnly) {
                        cap.underRgba = &gRbMetalDirect2D3D.engine[0].underRgba[0][0];
                        cap.overRgba = &gRbMetalDirect2D3D.engine[0].overRgba[0][0];
                        cap.line3D = gRbMetalDirect2D3D.engine[0].line;
                    }
                } else {
                    cap.width = uint32_t(di.customWidth);
                    cap.height = uint32_t(di.customHeight);
                }
                if (cap.srcMode != 0u && !cap.readIsBlank && !cap.readIsGpu &&
                    cap.readBlock < 4u && GPU && GPU->GetEngineMain()) {
                    cap.srcBNative16 = GPU->GetEngineMain()->RbGetNativeVRAMBlockPtr(cap.readBlock);
                }
            } else if (gRbMetalDirect2D3D.captureActive && gRbMetalDirect2D3D.captureWriteBlock < 4u) {
                // Defensive: if live3D was not ready, clear vramGpuValid so next frame uses native VRAM.
                const uint8_t wb = gRbMetalDirect2D3D.captureWriteBlock;
                gRbMetalDirect2D3D.vramGpuValid[wb] = 0u;
                gRbMetalDirect2D3D.vramNativeDirty[wb] = 0u;
                if (GPU && GPU->GetEngineMain()) {
                    GPU->GetEngineMain()->ResetCaptureLineStates(wb);
                }
            }

            DesmumeMetal::PresentMetrics pm{};
            if (inst->presenter) {
                inst->presenter->Present(dsf, pm);
            }
            if (dsf.directCapture.active && !pm.didRunDirectCapture) {
                const uint8_t wb = dsf.directCapture.writeBlock;
                gRbMetalDirect2D3D.vramGpuValid[wb] = 0u;
                gRbMetalDirect2D3D.vramNativeDirty[wb] = 0u;
                if (GPU && GPU->GetEngineMain()) {
                    GPU->GetEngineMain()->ResetCaptureLineStates(wb);
                }
            }

            // Reclaim any faulted high-res CPU custom GPU pages (up to ~270 MiB at 10x) once
            // running steady Metal 4 GPU-Direct for 180 frames (~3 s) or on memory pressure.
            const bool metalHwActive =
                (inst->activeRenderer.load(std::memory_order_relaxed) == NEO_NDS_RENDERER_METAL_HW);
            const bool anyCustomCpu =
                di.didPerformCustomRender[NDSDisplayID_Main] ||
                di.didPerformCustomRender[NDSDisplayID_Touch];
            if (GPU && metalHwActive && !anyCustomCpu) {
                if (cpuCustomIdleFrames < 181u) {
                    cpuCustomIdleFrames++;
                }
                const bool forcedPurge =
                    inst->customCpuPurgePending.exchange(false, std::memory_order_acq_rel);
                if (forcedPurge || cpuCustomIdleFrames == 180u) {
                    GPU->RbPurgeIdleCustomCpuBuffers(true);
                }
            } else {
                cpuCustomIdleFrames = 0u;
                inst->customCpuPurgePending.store(false, std::memory_order_relaxed);
            }

            const auto now = Clock::now();
            const double emuMs = std::chrono::duration<double, std::milli>(afterEmu - frameStart).count();
            const double presMs = std::chrono::duration<double, std::milli>(now - afterEmu).count();
            const double cpuMs = emuMs + presMs;
            const bool ran3D = usedDirect3D ||
                               dsf.directCapture.active ||
                               di.didPerformCustomRender[NDSDisplayID_Main] ||
                               di.didPerformCustomRender[NDSDisplayID_Touch];
            const double gpu3dMs = ran3D ? inst->runtime.Last3DGpuMs() : 0.0;
            const double gpuPresMs = inst->runtime.LastGpuMs();
            const double gpuPresRefMs = inst->runtime.LastPresentRefGpuMs();
            const double totalGpuMs = gpuPresMs + gpu3dMs;

            inst->totalFrames.fetch_add(1, std::memory_order_relaxed);
            windowFrames++;

            sumEmuMs += emuMs;
            sumPresMs += presMs;
            sumUpMs += pm.uploadMs;
            sumNd1Ms += pm.nextDrawable1Ms;
            sumNd2Ms += pm.nextDrawable2Ms;
            perfLogFrames++;
            if (perfLogFrames >= 120u) {
                const double inv = 1.0 / double(perfLogFrames);
#ifdef REWINDBOX_PERF
                const RbPerf perfSnapEnd = rb_perf_snapshot();
                const double nsToMs = 1e-6 * inv;
                const double w3dMs = double(perfSnapEnd.wait3d - perfSnapStart.wait3d) * nsToMs;
                const double gMainMs = double(perfSnapEnd.gpuMain - perfSnapStart.gpuMain) * nsToMs;
                const double gL3dMs = double(perfSnapEnd.gpuLayer3D - perfSnapStart.gpuLayer3D) * nsToMs;
                const double gBgMs = double(perfSnapEnd.gpuLayerBG - perfSnapStart.gpuLayerBG) * nsToMs;
                const double gObjMs = double(perfSnapEnd.gpuLayerOBJ - perfSnapStart.gpuLayerOBJ) * nsToMs;
                const double gEndMs = double(perfSnapEnd.gpuEnd - perfSnapStart.gpuEnd) * nsToMs;
                const uint64_t defFrames = perfSnapEnd.deferredFrames - perfSnapStart.deferredFrames;
                const uint64_t reusedLines = perfSnapEnd.layer3DReusedLines - perfSnapStart.layer3DReusedLines;
                uint64_t totalCpuLines = 0, pCoreLines = 0;
                for (size_t ci = 0; ci < RB_PERF_CPU_SLOTS; ++ci) {
                    const uint64_t d = perfSnapEnd.emuOnCpu[ci] - perfSnapStart.emuOnCpu[ci];
                    totalCpuLines += d;
                    if (ci >= eCoreCount) {
                        pCoreLines += d;
                    }
                }
                const unsigned pCorePct = totalCpuLines
                    ? unsigned((pCoreLines * 100ull + (totalCpuLines / 2ull)) / totalCpuLines)
                    : 0u;
                perfSnapStart = perfSnapEnd;
                WriteSessionLog(inst,
                                "[perf] fps=%.1f pres=%.1f emu=%.2f pres_cpu=%.2f up=%.2f nd1=%.2f nd2=%.2f gpu3d=%.2f gpupres=%.2f w3d=%.2f gmain=%.2f gl3d=%.2f gbg=%.2f gobj=%.2f gend=%.2f def=%llu reuse=%llu poly=%u top=%ux%u bot=%ux%u fi=%s pcore=%u%%",
                                inst->nativeFps, pm.presentedFps,
                                sumEmuMs * inv, sumPresMs * inv, sumUpMs * inv, sumNd1Ms * inv, sumNd2Ms * inv,
                                gpu3dMs, gpuPresMs,
                                w3dMs, gMainMs, gL3dMs, gBgMs, gObjMs, gEndMs,
                                static_cast<unsigned long long>(defFrames),
                                static_cast<unsigned long long>(reusedLines),
                                DesmumeMetal::GetMetal3DLastPolyCount(),
                                dsf.topWidth, dsf.topHeight, dsf.bottomWidth, dsf.bottomHeight,
                                pm.fiStatus, pCorePct);
#else
                WriteSessionLog(inst,
                                "[perf] fps=%.1f pres=%.1f emu=%.2f pres_cpu=%.2f up=%.2f nd1=%.2f nd2=%.2f gpu3d=%.2f gpupres=%.2f poly=%u top=%ux%u bot=%ux%u fi=%s",
                                inst->nativeFps, pm.presentedFps,
                                sumEmuMs * inv, sumPresMs * inv, sumUpMs * inv, sumNd1Ms * inv, sumNd2Ms * inv,
                                gpu3dMs, gpuPresMs, DesmumeMetal::GetMetal3DLastPolyCount(),
                                dsf.topWidth, dsf.topHeight, dsf.bottomWidth, dsf.bottomHeight, pm.fiStatus);
#endif
                sumEmuMs = sumPresMs = sumUpMs = sumNd1Ms = sumNd2Ms = 0.0;
                perfLogFrames = 0;
                {
                    const auto diag3DEnd = DesmumeMetal::GetMetal3DDiagSnapshot();
                    const auto diagRtEnd = inst->runtime.TakeDiagSnapshotAndResetMax();
                    const auto diagPresEnd =
                        inst->presenter ? inst->presenter->GetDiagSnapshot() : DesmumeMetal::MetalPresenter::DiagSnapshot{};
                    const uint64_t dFrames = diag3DEnd.frames - diag3DStart.frames;
                    const double dFramesInv = dFrames ? (1.0 / double(dFrames)) : 0.0;
                    const uint32_t avgVtx = uint32_t(double(diag3DEnd.sumVerts - diag3DStart.sumVerts) * dFramesInv);
                    const uint32_t avgNdVtx = uint32_t(double(diag3DEnd.sumNoDiscVerts - diag3DStart.sumNoDiscVerts) * dFramesInv);
                    const uint32_t avgBat = uint32_t(double(diag3DEnd.sumBatches - diag3DStart.sumBatches) * dFramesInv);
                    const uint64_t dTxr = diag3DEnd.texReloads - diag3DStart.texReloads;
                    const uint64_t dXbrz = diag3DEnd.xbrzJobs - diag3DStart.xbrzJobs;
                    const uint64_t dKuw = diag3DEnd.kuwJobs - diag3DStart.kuwJobs;
                    const uint64_t dA4k = diag3DEnd.a4kJobs - diag3DStart.a4kJobs;
                    const uint64_t dMip = diag3DEnd.mipJobs - diag3DStart.mipJobs;
                    const uint64_t dEv = diag3DEnd.texEvicts - diag3DStart.texEvicts;
                    const double txMb = double(diag3DEnd.lastScaledTexBytes) / (1024.0 * 1024.0);
                    const uint64_t dG3dCnt = diagRtEnd.gpu3dCount - diagRtStart.gpu3dCount;
                    const double g3dAvg = dG3dCnt ? double(diagRtEnd.gpu3dSumNs - diagRtStart.gpu3dSumNs) * 1e-6 / double(dG3dCnt) : 0.0;
                    const double g3dMax = double(diagRtEnd.gpu3dMaxNs) * 1e-6;
                    const uint64_t dQ4Cnt = diagRtEnd.q4Count - diagRtStart.q4Count;
                    const double q4Avg = dQ4Cnt ? double(diagRtEnd.q4SumNs - diagRtStart.q4SumNs) * 1e-6 / double(dQ4Cnt) : 0.0;
                    const double q4Max = double(diagRtEnd.q4MaxNs) * 1e-6;
                    const uint64_t dOvlCnt = diagRtEnd.overlapCount - diagRtStart.overlapCount;
                    const double ovlMs = dOvlCnt ? double(diagRtEnd.overlapSumNs - diagRtStart.overlapSumNs) * 1e-6 / double(dOvlCnt) : 0.0;
                    const uint64_t dTs3D = diagRtEnd.ts3DFrames - diagRtStart.ts3DFrames;
                    const double ts3DInv = dTs3D ? (1e-6 / double(dTs3D)) : 0.0;
                    double s3[size_t(DesmumeMetal::Gpu3DPassStage::Count)] = {};
                    for (size_t i = 0; i < size_t(DesmumeMetal::Gpu3DPassStage::Count); ++i) {
                        s3[i] = double(diagRtEnd.stage3DNs[i] - diagRtStart.stage3DNs[i]) * ts3DInv;
                    }
                    const uint64_t dTsPres = diagRtEnd.tsPresFrames - diagRtStart.tsPresFrames;
                    const double tsPresInv = dTsPres ? (1e-6 / double(dTsPres)) : 0.0;
                    double sp[size_t(DesmumeMetal::GpuPresPassStage::Count)] = {};
                    for (size_t i = 0; i < size_t(DesmumeMetal::GpuPresPassStage::Count); ++i) {
                        sp[i] = double(diagRtEnd.stagePresNs[i] - diagRtStart.stagePresNs[i]) * tsPresInv;
                    }
                    const uint32_t dVecJobs = diagPresEnd.vec2dJobs - diagPresStart.vec2dJobs;
                    unsigned coreId = 0;
                    const double ghz = MeasureLiveCpuGhz(&coreId);
                    const int th = int([NSProcessInfo processInfo].thermalState);
                    diag3DStart = diag3DEnd;
                    diagRtStart = diagRtEnd;
                    diagPresStart = diagPresEnd;
                    const uint32_t scd = diag3DEnd.lastShadowCatcherDiag;
                    const uint32_t scd2 = diag3DEnd.lastShadowCatcherDiag2;
                    const char upChar = (diag3DEnd.lastSuperResMode == 2u) ? 'T'
                                      : ((diag3DEnd.lastSuperResMode == 1u) ? 'S' : '0');
                    WriteSessionLog(inst,
                                    "[diag] ghz=%.2f@c%u(ec=%zu) th=%d | vtx=%u ndv=%u bat=%u enh=%u mrt=%u fus=%u sh=%u aa=%u up=%c(%ux%u) pf=%u txs=%u texf=%u txr=%llu xb=%llu kw=%llu a4=%llu mip=%llu ev=%llu txmb=%.1f | g3d=%.2f(max=%.2f x=%.2f s=%.2f g=%.2f f=%.2f m=%.2f p=%.2f u=%.2f) q4=%.2f(max=%.2f sp=%.2f vp=%.2f[%u] c=%.2f fl=%.2f fi=%.2f) ovl=%.2f ts=%llu/%llu fibox=%ux%u sc=ci%u/fl%u/cc%u/pc%u/sb%u/sv%u/wb%u/pf%u/bt%u/bc%u/tr%u/wr%u",
                                    ghz, coreId, eCoreCount, th,
                                    avgVtx, avgNdVtx, avgBat, diag3DEnd.lastUseEnh, diag3DEnd.lastUse1Mrt,
                                    diag3DEnd.lastFusedEnhance,
                                    diag3DEnd.lastShadowMode, diag3DEnd.lastAaPreset,
                                    upChar, diag3DEnd.lastRenderW, diag3DEnd.lastRenderH,
                                    diagPresEnd.postFilter, diag3DEnd.lastTexScale, diag3DEnd.lastTexFilter,
                                    static_cast<unsigned long long>(dTxr),
                                    static_cast<unsigned long long>(dXbrz),
                                    static_cast<unsigned long long>(dKuw),
                                    static_cast<unsigned long long>(dA4k),
                                    static_cast<unsigned long long>(dMip),
                                    static_cast<unsigned long long>(dEv),
                                    txMb,
                                    g3dAvg, g3dMax, s3[0], s3[1], s3[2], s3[3], s3[4], s3[5], s3[6],
                                    q4Avg, q4Max, sp[0], sp[1], dVecJobs, sp[2], sp[3], sp[4],
                                    ovlMs,
                                    static_cast<unsigned long long>(dTs3D),
                                    static_cast<unsigned long long>(dTsPres),
                                    diagPresEnd.fiBoxW, diagPresEnd.fiBoxH,
                                    scd & 1u, (scd >> 1u) & 1u, (scd >> 2u) & 1u,
                                    (scd >> 3u) & 15u, (scd >> 7u) & 15u, (scd >> 11u) & 3u,
                                    (scd >> 13u) & 1u, (scd >> 14u) & 1u, (scd >> 15u) & 255u,
                                    scd2 & 63u, (scd2 >> 6u) & 63u, (scd2 >> 12u) & 65535u);
                }
            }

            const double winSec = std::chrono::duration<double>(now - fpsWindowStart).count();
            {
                std::lock_guard<std::mutex> slk(inst->statsMutex);
                inst->cpuFrameMs = (inst->cpuFrameMs <= 0.0) ? cpuMs : (inst->cpuFrameMs * 0.90 + cpuMs * 0.10);
                inst->gpuFrameMs = totalGpuMs;
                inst->presentGpuMs = gpuPresRefMs;
                inst->presentedFps = pm.presentedFps;
                inst->interpolatedFps = pm.interpolatedFps;
                inst->outputW = pm.outputWidth;
                inst->outputH = pm.outputHeight;
                inst->metalfxSpatialActive = pm.metalfxSpatialActive;
                inst->fiActive = pm.fiActive;
                std::snprintf(inst->fiStatus, sizeof(inst->fiStatus), "%s", pm.fiStatus);
                inst->frameMsWindow.push_back(cpuMs);
                if (winSec >= 0.5) {
                    inst->nativeFps = double(windowFrames) / winSec;
                    if (!inst->frameMsWindow.empty()) {
                        std::sort(inst->frameMsWindow.begin(), inst->frameMsWindow.end());
                        const size_t p95Idx = std::min(inst->frameMsWindow.size() - 1u,
                                                       size_t(double(inst->frameMsWindow.size()) * 0.95));
                        inst->p95FrameMs = inst->frameMsWindow[p95Idx];
                        inst->frameMsWindow.clear();
                    }
                    fpsWindowStart = now;
                    windowFrames = 0;
                }
            }
        }

        // Frame pacing (59.8261 Hz native DS cadence unless Fast Forward is active).
        // Clamp catch-up to 1 framePeriod so a brief hitch never fires 3 back-to-back catch-up
        // bursts into the 3-drawable 120 Hz ProMotion swapchain.
        if (!fastForward) {
            nextDeadline += framePeriod;
            const auto now = Clock::now();
            if (nextDeadline > now) {
                std::this_thread::sleep_until(nextDeadline);
            } else if ((now - nextDeadline) > framePeriod) {
                nextDeadline = now;
            }
        } else {
            nextDeadline = Clock::now();
        }
    }

    if (lastAudioFastForward) {
        inst->audioSink.SetFastForward(false);
    }
    inst->running.store(false, std::memory_order_release);
}

// ============================================================================
// JIT Arena Adapter (64 MiB Dual-Mapped W^X -> arm_jit_set_code_arena)
// ============================================================================

#if defined(HAVE_JIT) && defined(REWINDBOX_LIBRETRO_JIT)
static void DesmumeJitFlush(void* rx, size_t bytes) {
    if (gHostJit.flush && rx && bytes) {
        gHostJit.flush(uint64_t(uintptr_t(rx)), uint64_t(bytes));
    }
}
#endif

static int Core_InstallJit(const NeoDesmumeMetalJitV1* jit) {
#if defined(HAVE_JIT) && defined(REWINDBOX_LIBRETRO_JIT)
    gJitInstalled.store(false, std::memory_order_release);
    std::memset(&gHostJit, 0, sizeof(gHostJit));
    arm_jit_set_code_arena(nullptr);

    if (!jit) {
        return 0;
    }
    if (jit->version != NEO_DESMUME_METAL_ABI_VERSION ||
        jit->structBytes < sizeof(NeoDesmumeMetalJitV1) ||
        !jit->available || !jit->allocate || !jit->flush ||
        !jit->pageBytes || (jit->pageBytes & (jit->pageBytes - 1u)) != 0) {
        return -1;
    }

    const uint64_t bytes = jit->available() & ~(jit->pageBytes - 1u);
    uint64_t rx = 0, rw = 0;
    if (bytes < (4u << 20) || jit->allocate(bytes, &rx, &rw) != 0 ||
        !rx || !rw || ((rx | rw) & (jit->pageBytes - 1u)) != 0) {
        return -1;
    }

    gHostJit = *jit;
    arm_jit_code_arena arena{};
    arena.rx = reinterpret_cast<void*>(uintptr_t(rx));
    arena.rw = reinterpret_cast<void*>(uintptr_t(rw));
    arena.bytes = size_t(bytes);
    arena.flush = &DesmumeJitFlush;
    arm_jit_set_code_arena(&arena);
    gJitInstalled.store(true, std::memory_order_release);
    return 0;
#else
    (void)jit;
    return -1;
#endif
}

static int Core_ProbeCapabilities(NeoDesmumeMetalCapabilities* outCaps) {
    if (!outCaps || outCaps->structSize < sizeof(NeoDesmumeMetalCapabilities)) return -1;
    std::memset(outCaps, 0, sizeof(*outCaps));
    outCaps->structSize = sizeof(*outCaps);
    outCaps->abiVersion = NEO_DESMUME_METAL_ABI_VERSION;
    std::snprintf(outCaps->sourceRevision, sizeof(outCaps->sourceRevision), "%s",
                  NEO_DESMUME_METAL_SOURCE_REVISION);
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (dev) {
            outCaps->metal4Supported = DesmumeMetal::MetalRuntime::DeviceSupportsMetal4(dev) ? 1u : 0u;
            outCaps->metalfxSpatialSupported = DesmumeMetal::MetalRuntime::DeviceSupportsMetalFXSpatial(dev) ? 1u : 0u;
            outCaps->metalfxFiSupported = DesmumeMetal::MetalRuntime::DeviceSupportsMetalFXFrameInterp(dev) ? 1u : 0u;
            outCaps->maxTextureSize = 16384u;
            if (dev.name.UTF8String) {
                std::snprintf(outCaps->metalDeviceName, sizeof(outCaps->metalDeviceName), "%s",
                              dev.name.UTF8String);
            }
        }
    }
    return 0;
}

static void CoreDestroyUnlocked(void);
static void Core_Destroy(void);

static int Core_Create(const NeoDesmumeMetalCreateParams* params, char* errBuf, size_t errCap) {
    if (!params || params->structSize < sizeof(NeoDesmumeMetalCreateParams) ||
        !params->romPath || params->romPath[0] == '\0') {
        CopyErr(errBuf, errCap, "Invalid create parameters (romPath missing).");
        return -1;
    }

    std::lock_guard<std::mutex> lifecycleLock(gLifecycleMutex);
    if (AcquireActive()) {
        CoreDestroyUnlocked();
    }

    auto instPtr = std::make_shared<NeoDesmumeMetalInstance>();
    NeoDesmumeMetalInstance* inst = instPtr.get();
    {
        std::lock_guard<std::mutex> lk(gActivePtrMutex);
        gActive = instPtr;
    }

    inst->romPath = params->romPath;
    if (params->systemDir) inst->systemDir = params->systemDir;
    if (params->savesDir) inst->savesDir = params->savesDir;
    if (params->statesDir) inst->statesDir = params->statesDir;
    if (params->cacheDir) inst->cacheDir = params->cacheDir;
    if (params->logPath) inst->logPath = params->logPath;
    if (params->sessionId) inst->sessionId = params->sessionId;
    if (params->nickname) inst->nickname = params->nickname;
    inst->graphics = params->graphics;

    if (!inst->logPath.empty()) {
        NSString* dir = [[NSString stringWithUTF8String:inst->logPath.c_str()] stringByDeletingLastPathComponent];
        [NSFileManager.defaultManager createDirectoryAtPath:dir
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:nil];
        inst->logFile = std::fopen(inst->logPath.c_str(), "a");
    }

    // 1. Initialize Metal 4 runtime (with automatic Metal 3 fallback on iOS 18..25)
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev || !inst->runtime.Init(dev)) {
        CopyErr(errBuf, errCap, "Failed to initialize Apple Metal device/runtime.");
        CoreDestroyUnlocked();
        return -2;
    }
    inst->gpuDeviceName = dev.name ? std::string(dev.name.UTF8String) : "Apple GPU";

    std::string mlPath;
    std::string mlErr;
    inst->shaderLibrary = LoadBundledMetallib(dev, mlPath, mlErr);
    if (!inst->shaderLibrary) {
        CopyErr(errBuf, errCap, mlErr.c_str());
        CoreDestroyUnlocked();
        return -3;
    }

    inst->binaryArchive = OpenBinaryArchive(dev, inst->cacheDir, mlPath, inst->archivePath);
    DesmumeMetal::SetMetal3DRuntime(&inst->runtime, inst->shaderLibrary, inst->binaryArchive);
    inst->presenter = std::make_unique<DesmumeMetal::MetalPresenter>(
        &inst->runtime, inst->shaderLibrary, inst->binaryArchive);
    inst->presenter->ApplyConfig(inst->graphics);
    inst->presenter->WarmupPipelines();
    gRbMetalSyncVramBankNativeFn = &SyncMetalVramBankNativeBridge;

    // 2. Wire path/log shims & DeSmuME settings before NDS_Init
    log_cb = &HostLogCallback;
    environ_cb = &HostEnvironCallback;
    msgbox = &gMsgBoxWnd;

    // CPU execution mode selection (JIT vs Cached Interpreter vs Interpreter)
    const uint32_t reqCpu = inst->graphics.cpuMode;
#if defined(HAVE_JIT) && defined(REWINDBOX_LIBRETRO_JIT)
    const bool hasArena = gJitInstalled.load(std::memory_order_acquire) && arm_jit_has_code_arena();
    CommonSettings.jit_max_block_size = std::clamp<uint32_t>(
        inst->graphics.jitBlockSize ? inst->graphics.jitBlockSize : 100u, 1u, 100u);
    if ((reqCpu == NEO_NDS_CPU_AUTO || reqCpu == NEO_NDS_CPU_JIT_EXACT) && hasArena) {
        // Use TASEmulators' verified AArch64 JIT (rb_jit_enabled = false, ~7.7x interpreter speed,
        // 4493/4493 test assertions + 45/45 homebrews verified) instead of rb_jit_exact (~0.89x
        // compatibility mode that interleaves per instruction and caused rt=overrun + 1.27 GHz CLPC drop).
        CommonSettings.use_jit = true;
        rb_jit_enabled = false;
        rb_jit_exact = false;
        jit_cached_interpreter = false;
        inst->jitMode = 2;
        inst->cpuEngineTag = "jit_arm64";
    } else if (reqCpu == NEO_NDS_CPU_INTERPRETER) {
        CommonSettings.use_jit = false;
        rb_jit_enabled = false;
        rb_jit_exact = false;
        jit_cached_interpreter = false;
        inst->jitMode = 0;
        inst->cpuEngineTag = "interpreter";
    } else {
        CommonSettings.use_jit = false;
        rb_jit_enabled = false;
        rb_jit_exact = false;
        jit_cached_interpreter = true;
        inst->jitMode = 1;
        inst->cpuEngineTag = "cached";
    }
#else
    CommonSettings.use_jit = false;
    inst->jitMode = 0;
    inst->cpuEngineTag = "interpreter";
#endif

    // External BIOS / Firmware support (shared with DeSmuME Libretro in Documents/Libretro/System)
    CommonSettings.UseExtBIOS = false;
    CommonSettings.UseExtFirmware = false;
    CommonSettings.BootFromFirmware = false;
    CommonSettings.SWIFromBIOS = false;
    if (inst->graphics.useExternalBios && !inst->systemDir.empty()) {
        const std::string bios7 = inst->systemDir + "/bios7.bin";
        const std::string bios9 = inst->systemDir + "/bios9.bin";
        const std::string fw    = inst->systemDir + "/firmware.bin";
        NSFileManager* fm = NSFileManager.defaultManager;
        if ([fm isReadableFileAtPath:[NSString stringWithUTF8String:bios7.c_str()]] &&
            [fm isReadableFileAtPath:[NSString stringWithUTF8String:bios9.c_str()]]) {
            std::snprintf(CommonSettings.ARM7BIOS, sizeof(CommonSettings.ARM7BIOS), "%s", bios7.c_str());
            std::snprintf(CommonSettings.ARM9BIOS, sizeof(CommonSettings.ARM9BIOS), "%s", bios9.c_str());
            CommonSettings.UseExtBIOS = true;
            CommonSettings.SWIFromBIOS = true;
            CommonSettings.PatchSWI3 = true;
            if ([fm isReadableFileAtPath:[NSString stringWithUTF8String:fw.c_str()]]) {
                std::snprintf(CommonSettings.ExtFirmwarePath, sizeof(CommonSettings.ExtFirmwarePath), "%s", fw.c_str());
                CommonSettings.UseExtFirmware = true;
            }
        }
    }

    // SoftRasterizer thread count (used if user switches to Software Reference A/B)
    const int ncpu = int(NSProcessInfo.processInfo.activeProcessorCount);
    const int softRasterCores = std::clamp(ncpu, 1, 8);
    CommonSettings.advanced_timing = true;
    CommonSettings.loadToMemory = false;
    CommonSettings.spuInterpolationMode = SPUInterpolation_Cosine;
    CommonSettings.spu_advanced = true;
    CommonSettings.micMode = TCommonSettings::InternalNoise;
    gRbMetalMicReadSampleFn = &RbMetalMicReadSample;
    CommonSettings.StylusPressure = 50;
    CommonSettings.GFX3D_HighResolutionInterpolateColor = true;
    CommonSettings.GFX3D_LineHack = true;

    NDS_SetupDefaultFirmware();
    static const u8 kFwLangMap[6] = {
        NDS_FW_LANG_JAP, NDS_FW_LANG_ENG, NDS_FW_LANG_FRE,
        NDS_FW_LANG_GER, NDS_FW_LANG_ITA, NDS_FW_LANG_SPA
    };
    CommonSettings.fwConfig.language = kFwLangMap[inst->graphics.firmwareLanguage < 6 ? inst->graphics.firmwareLanguage : 1];
    if (!inst->nickname.empty()) {
        const size_t len = std::min<size_t>(inst->nickname.size(), MAX_FW_NICKNAME_LENGTH);
        for (size_t i = 0; i < len; ++i) {
            CommonSettings.fwConfig.nickname[i] = uint16_t(uint8_t(inst->nickname[i]));
        }
        CommonSettings.fwConfig.nicknameLength = int(len);
    }

    // 3. Extract .zip archive if needed BEFORE initializing DeSmuME engine
    std::string loadRomPath;
    std::string zipErr;
    if (!ExtractNdsFromZipIfNeeded(inst->romPath, inst->cacheDir, inst, loadRomPath, zipErr)) {
        WriteSessionLog(inst, "zip_extract_failed error=%s", zipErr.c_str());
        CopyErr(errBuf, errCap, zipErr.c_str());
        CoreDestroyUnlocked();
        return -5;
    }

    // 4. Initialize DeSmuME engine ONCE per process.
    //    slot1_Init() and slot2_Init() guard initialization with function-local
    //    `static bool initialized` flags, whereas slot1_Shutdown()/slot2_Shutdown()
    //    delete slot1_List/slot2_List without resetting those flags. Calling NDS_DeInit()
    //    and NDS_Init() again in the same iOS process therefore leaves dangling/NULL
    //    slot1_device/slot2_device pointers and crashes with SIGSEGV inside NDS_LoadROM().
    if (!gNdsEngineInited) {
        // Keep GPUSubsystem / GPUEngineBase single-threaded during one-time NDS_Init() so
        // DeSmuME does not spawn 3 permanent QOS_CLASS_USER_INTERACTIVE helper threads
        // (_asyncEngineBufferSetupTask + Main/Sub _asyncClearTask) that wake 60x/s for <1 us
        // of native buffer setup under Metal 4 GPU-Direct and compete for A18 Pro P-cores.
        CommonSettings.num_cores = 1;
        if (BaseRenderer == nullptr) {
            CurrentRenderer = nullptr;
            gpu3D = &gpu3DNull;
            cur3DCore = RENDERID_NULL;
        }
        if (NDS_Init() != 0) {
            WriteSessionLog(inst, "nds_init_failed");
            CopyErr(errBuf, errCap, "DeSmuME NDS_Init() failed.");
            CoreDestroyUnlocked();
            return -4;
        }
        gNdsEngineInited = true;
    } else {
        // Re-initialize SPU (torn down in CoreDestroyUnlocked) for the new session.
        SPU_DeInit();
        if (SPU_Init(0, 740) != 0) {
            WriteSessionLog(inst, "spu_reinit_failed");
            CopyErr(errBuf, errCap, "DeSmuME SPU_Init() failed on relaunch.");
            CoreDestroyUnlocked();
            return -4;
        }
    }

    // Restore multi-core SoftRasterizer count before ApplyCoreSettingsLocked() so optional
    // Software Reference A/B rendering still scales across CPU cores if selected.
    CommonSettings.num_cores = softRasterCores;

    SPU_ChangeSoundCore(0, 0);
    SPU_SetSynchMode(ESynchMode_Synchronous, ESynchMethod_N);
    GPU->SetColorFormat(NDSColorFormat_BGR888_Rev);
    backup_setManualBackupType(MC_TYPE_AUTODETECT);

    inst->autoVisualTheme.store(DetectAutoVisualTheme(loadRomPath, inst->romGameCode),
                                std::memory_order_release);
    inst->autoGameProfile.store(DetectAutoGameProfile(loadRomPath, inst->romGameCode),
                                std::memory_order_release);
    ApplyCoreSettingsLocked(inst, true);

    // 5. Ensure compatible battery saves (.dsv/.sav/.srm) are ready and load DS ROM
    PrepareCompatibleBatterySaveIfNeeded(inst, loadRomPath);
    const int loadRc = NDS_LoadROM(loadRomPath.c_str());
    if (loadRc <= 0) {
        WriteSessionLog(inst, "load_rom_failed rc=%d path=%s", loadRc, loadRomPath.c_str());
        CopyErr(errBuf, errCap, "Failed to load Nintendo DS ROM.");
        CoreDestroyUnlocked();
        return -5;
    }
    inst->romLoaded = true;
    execute = true;

    WriteSessionLog(inst,
                    "created rom=%s code=%s visual_theme=%u->%u profile=%u gpu=%s metal4=%d mfx_spatial_req=%u fi_req=%u cpu=%s scale=%ux",
                    loadRomPath.c_str(),
                    inst->romGameCode.empty() ? "UNKNOWN" : inst->romGameCode.c_str(),
                    inst->visualTheme.load(std::memory_order_relaxed),
                    ResolveEffectiveVisualTheme(inst),
                    inst->autoGameProfile.load(std::memory_order_relaxed),
                    inst->gpuDeviceName.c_str(),
                    inst->runtime.IsMetal4Active() ? 1 : 0,
                    inst->graphics.metalfxSpatial, inst->graphics.frameInterpMode,
                    inst->cpuEngineTag.c_str(), inst->activeScale.load());
    return 0;
}

static void* Core_GetRenderView(void) {
    auto inst = AcquireActive();
    if (!inst) return nullptr;
    if (!inst->renderView) {
        std::weak_ptr<NeoDesmumeMetalInstance> weakInst = inst;
        auto createView = ^{
            auto s = weakInst.lock();
            if (!s) return;
            DesmumeMetalCoreRenderView* v =
                [[DesmumeMetalCoreRenderView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
            CAMetalLayer* ml = (CAMetalLayer*)v.layer;
            v.onResize = ^(uint32_t w, uint32_t h, BOOL isPortrait) {
                auto live = weakInst.lock();
                if (live && !live->stopRequested.load(std::memory_order_acquire) && live->presenter) {
                    live->presenter->SetMainLayer(ml, w, h, isPortrait != NO);
                }
            };
            s->renderView = v;
            if (s->presenter) {
                const CGFloat sc = UIScreen.mainScreen.nativeScale;
                const uint32_t maxHz = uint32_t(std::max<NSInteger>(60, UIScreen.mainScreen.maximumFramesPerSecond));
                s->presenter->SetMaxDisplayHz(maxHz);
                s->presenter->SetMainLayer(ml, uint32_t(320 * sc), uint32_t(480 * sc), true);
            }
        };
        if (NSThread.isMainThread) {
            createView();
        } else {
            dispatch_sync(dispatch_get_main_queue(), createView);
        }
    }
    return (__bridge void*)inst->renderView;
}

static void Core_ReleaseRenderView(void) {
    auto inst = AcquireActive();
    if (!inst) return;
    if (inst->renderView) {
        DesmumeMetalCoreRenderView* view = inst->renderView;
        inst->renderView = nil;
        auto releaseOnMain = ^{
            view.onResize = nil;
            [view removeFromSuperview];
        };
        if (NSThread.isMainThread) {
            releaseOnMain();
        } else {
            dispatch_sync(dispatch_get_main_queue(), releaseOnMain);
        }
    }
    if (inst->presenter) {
        inst->presenter->SetMainLayer(nil, 1, 1, false);
    }
}

static void Core_Resize(uint32_t pixelWidth, uint32_t pixelHeight, int isPortrait) {
    auto inst = AcquireActive();
    if (!inst || inst->stopRequested.load(std::memory_order_acquire) ||
        !inst->presenter || !inst->renderView) return;
    CAMetalLayer* ml = (CAMetalLayer*)inst->renderView.layer;
    inst->presenter->SetMainLayer(ml, std::max(1u, pixelWidth), std::max(1u, pixelHeight),
                                  isPortrait != 0);
}

static void Core_SetExternalLayer(void* caMetalLayer) {
    auto inst = AcquireActive();
    if (!inst || !inst->presenter) return;
    CAMetalLayer* layer = caMetalLayer ? (__bridge CAMetalLayer*)caMetalLayer : nil;
    inst->presenter->SetExternalLayer(layer);
}

static int Core_Boot(char* errBuf, size_t errCap) {
    auto inst = AcquireActive();
    if (!inst || !inst->romLoaded) {
        CopyErr(errBuf, errCap, "No Nintendo DS ROM loaded.");
        return -1;
    }
    if (inst->running.load(std::memory_order_acquire)) return 0;

    const bool wantWarmupEnh = inst->hasLightingConfig.load(std::memory_order_acquire)
        ? (inst->lightingSunShadows.load(std::memory_order_relaxed) ||
           inst->lightingSmoothedModels.load(std::memory_order_relaxed) ||
           inst->lightingBillboardModels.load(std::memory_order_relaxed) ||
           inst->lightingRimLight.load(std::memory_order_relaxed))
        : (inst->shadowMode.load(std::memory_order_acquire) > 0u &&
           ResolveEffectiveVisualTheme(inst.get()) != NEO_NDS_THEME_2D_HYBRID);
    if (wantWarmupEnh) {
        DesmumeMetal::WarmupMetal3DEnhancedPipelines();
    }
    SaveBinaryArchive(inst.get(), false);

    inst->audioSink.SetPaused(false);
    inst->audioSink.SetFastForward(false);
    inst->audioSink.Start(44100.0);
    inst->stopRequested.store(false, std::memory_order_release);
    inst->paused.store(false, std::memory_order_release);
    inst->running.store(true, std::memory_order_release);
    inst->emuThread = std::thread(&EmulationLoop, inst);
    WriteSessionLog(inst.get(), "booted");
    return 0;
}

static void Core_RequestStop(void) {
    auto inst = AcquireActive();
    if (!inst) return;
    inst->stopRequested.store(true, std::memory_order_release);
    inst->paused.store(false, std::memory_order_release);
    inst->pauseCv.notify_all();
    execute = false;
}

static int Core_Shutdown(uint32_t /*timeoutMs*/, char* /*errBuf*/, size_t /*errCap*/) {
    auto inst = AcquireActive();
    if (!inst) return 0;
    Core_RequestStop();
    if (inst->emuThread.joinable()) {
        inst->emuThread.join();
    }
    inst->audioSink.Stop();
    if (inst->presenter) {
        inst->presenter->SetPaused(true);
    }
    // Drain in-flight Metal 4 / 3D command buffers and Apple feedback callbacks while
    // CAMetalLayer is still alive (before UIViewController dismissal or teardown).
    inst->runtime.WaitIdle();
    SaveBinaryArchive(inst.get(), false);
    if (!inst->shutdownDone.exchange(true, std::memory_order_acq_rel)) {
        WriteSessionLog(inst.get(), "shutdown frames=%u", inst->totalFrames.load());
    }
    return 0;
}

static void CoreDestroyUnlocked(void) {
    auto inst = AcquireActive();
    if (!inst) return;
    Core_Shutdown(2000, nullptr, 0);
    Core_ReleaseRenderView();

    {
        std::lock_guard<std::mutex> lk(gActivePtrMutex);
        gActive.reset();
    }

    {
        std::lock_guard<std::mutex> lk(inst->coreMutex);
        if (inst->romLoaded) {
            NDS_FreeROM();
            // Flush & close the active .dsv file descriptor cleanly now that
            // gameInfo.romsize == 0, so BackupDevice resets fpMC to NULL until
            // the next NDS_LoadROM().
            MMU_new.backupDevice.~BackupDevice();
            new (&MMU_new.backupDevice) BackupDevice();
            inst->romLoaded = false;
        }
        if (gNdsEngineInited) {
            if (cheats) {
                cheats->clear();
            }
            // Tear down MetalRender3D while MetalRuntime is still live, release high-res
            // custom framebuffers back to native 256x192, and stop SPU — while preserving
            // the one-time NDS_Init() subsystems (MMU/slot1/slot2/GPU/wifi/cheats) so
            // subsequent launches in the same iOS process never crash in slot1/slot2.
            if (GPU) {
                GPU->Change3DRendererByID(GPU3D_NULL);
                GPU->RbPurgeIdleCustomCpuBuffers(true);
                GPU->SetCustomFramebufferSize(GPU_FRAMEBUFFER_NATIVE_WIDTH, GPU_FRAMEBUFFER_NATIVE_HEIGHT);
            }
            SPU_DeInit();
        }
        ResetDirect2D3DState(false, true);
        gRbMetalSyncVramBankNativeFn = nullptr;
        gRbMetalMicReadSampleFn = nullptr;
        CommonSettings.micMode = TCommonSettings::InternalNoise;
    }

#if defined(HAVE_JIT) && defined(REWINDBOX_LIBRETRO_JIT)
    if (CommonSettings.use_jit) {
        arm_jit_reset(true, true);
    }
    arm_jit_set_code_arena(nullptr);
#endif
    gJitInstalled.store(false, std::memory_order_release);
    std::memset(&gHostJit, 0, sizeof(gHostJit));

    inst->presenter.reset();
    DesmumeMetal::SetMetal3DRuntime(nullptr, nil, nil);
    inst->runtime.Shutdown();
    inst->binaryArchive = nil;
    inst->shaderLibrary = nil;
    malloc_zone_pressure_relief(NULL, 0);

    {
        std::lock_guard<std::mutex> llk(inst->logMutex);
        if (inst->logFile) {
            std::fclose(inst->logFile);
            inst->logFile = nullptr;
        }
    }
    log_cb = nullptr;
    environ_cb = nullptr;
}

static void Core_Destroy(void) {
    std::lock_guard<std::mutex> lifecycleLock(gLifecycleMutex);
    CoreDestroyUnlocked();
}

static void Core_SetPaused(int paused) {
    auto inst = AcquireActive();
    if (!inst) return;
    const bool p = (paused != 0);
    inst->paused.store(p, std::memory_order_release);
    inst->audioSink.SetPaused(p);
    if (inst->presenter) {
        inst->presenter->SetPaused(p);
    }
    if (p) {
        if (!inst->stopRequested.load(std::memory_order_acquire)) {
            SaveBinaryArchive(inst.get(), true);
        }
    } else {
        inst->pauseCv.notify_all();
    }
}

static void Core_Reset(void) {
    auto inst = AcquireActive();
    if (!inst || !inst->romLoaded) return;
    std::lock_guard<std::mutex> lk(inst->coreMutex);
    inst->audioBatchFrames = 0;
    inst->audioSink.ClearBuffer();
    ResetDirect2D3DState(true, true);
    if (inst->presenter) {
        inst->presenter->InvalidateVramCaptureTargets(false);
    }
    NDS_Reset();
    WriteSessionLog(inst.get(), "reset");
}

static void Core_ApplyGraphicsConfig(const NeoDesmumeMetalGraphicsConfig* cfg) {
    auto inst = AcquireActive();
    if (!inst || !cfg) return;
    {
        std::lock_guard<std::mutex> lk(inst->configMutex);
        inst->graphics = *cfg;
    }
    if (inst->presenter) {
        inst->presenter->ApplyConfig(*cfg);
    }
    inst->graphicsDirty.store(true, std::memory_order_release);
}

static void Core_SetButtons(uint32_t mask) {
    auto inst = AcquireActive();
    if (!inst) return;
    inst->buttons.store(mask, std::memory_order_relaxed);
}

static void Core_SetTouchViewPoint(float viewX, float viewY, float viewW, float viewH, int pressed) {
    auto inst = AcquireActive();
    if (!inst || !inst->presenter) return;
    if (!pressed) {
        inst->touchDown.store(false, std::memory_order_relaxed);
        return;
    }
    uint16_t dx = 0, dy = 0;
    if (inst->presenter->MapViewPointToTouch(viewX, viewY, viewW, viewH, dx, dy)) {
        inst->touchX.store(dx, std::memory_order_relaxed);
        inst->touchY.store(dy, std::memory_order_relaxed);
        inst->touchDown.store(true, std::memory_order_relaxed);
    } else {
        inst->touchDown.store(false, std::memory_order_relaxed);
    }
}

static void Core_SetTouchRaw(uint16_t dsX, uint16_t dsY, int pressed) {
    auto inst = AcquireActive();
    if (!inst) return;
    if (!pressed) {
        inst->touchDown.store(false, std::memory_order_relaxed);
        return;
    }
    inst->touchX.store(std::min<uint16_t>(dsX, 255), std::memory_order_relaxed);
    inst->touchY.store(std::min<uint16_t>(dsY, 191), std::memory_order_relaxed);
    inst->touchDown.store(true, std::memory_order_relaxed);
}

static void Core_SetLidClosed(int closed) {
    auto inst = AcquireActive();
    if (!inst) return;
    inst->lidClosed.store(closed != 0, std::memory_order_relaxed);
}

static void Core_SetMicPressed(int pressed) {
    auto inst = AcquireActive();
    if (!inst) return;
    inst->micPressed.store(pressed != 0, std::memory_order_relaxed);
}

static int Core_SaveState(const char* pathStr, char* errBuf, size_t errCap) {
    auto inst = AcquireActive();
    if (!inst || !inst->romLoaded || !pathStr || pathStr[0] == '\0') {
        CopyErr(errBuf, errCap, "Invalid savestate path or session inactive.");
        return -1;
    }
    std::lock_guard<std::mutex> lk(inst->coreMutex);
    if (GPU && GPU->GetEngineMain()) {
        GPU->GetEngineMain()->RbSyncAllGpuVramBanksNativeBlocking();
    }
    NSString* dir = [[NSString stringWithUTF8String:pathStr] stringByDeletingLastPathComponent];
    [NSFileManager.defaultManager createDirectoryAtPath:dir
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
#if defined(HAVE_JIT) && defined(REWINDBOX_LIBRETRO_JIT)
    if (CommonSettings.use_jit) {
        arm_jit_sync();
    }
#endif
    EMUFILE_MEMORY state;
    if (!savestate_save(state, 0)) {
        CopyErr(errBuf, errCap, "DeSmuME savestate_save failed.");
        return -2;
    }
    const std::vector<uint8_t> container =
        WrapLibretroRastate(static_cast<const uint8_t*>(state.buf()), size_t(state.size()));
    const std::string tmpPath = std::string(pathStr) + ".tmp";
    FILE* f = std::fopen(tmpPath.c_str(), "wb");
    if (!f) {
        CopyErr(errBuf, errCap, "Unable to open savestate file for writing.");
        return -3;
    }
    const size_t written = std::fwrite(container.data(), 1, container.size(), f);
    const int closeRc = std::fclose(f);
    if (written != container.size() || closeRc != 0) {
        std::remove(tmpPath.c_str());
        CopyErr(errBuf, errCap, "Short write while saving state.");
        return -4;
    }
    if (std::rename(tmpPath.c_str(), pathStr) != 0) {
        std::remove(tmpPath.c_str());
        CopyErr(errBuf, errCap, "Unable to commit savestate file.");
        return -5;
    }
    WriteSessionLog(inst.get(), "save_state path=%s raw_bytes=%zu container_bytes=%zu",
                    pathStr, size_t(state.size()), container.size());
    return 0;
}

static int Core_LoadState(const char* pathStr, char* errBuf, size_t errCap) {
    auto inst = AcquireActive();
    if (!inst || !inst->romLoaded || !pathStr || pathStr[0] == '\0') {
        CopyErr(errBuf, errCap, "Invalid savestate path or session inactive.");
        return -1;
    }
    FILE* f = std::fopen(pathStr, "rb");
    if (!f) {
        CopyErr(errBuf, errCap, "Savestate file not found.");
        return -2;
    }
    std::fseek(f, 0, SEEK_END);
    const long len = std::ftell(f);
    std::fseek(f, 0, SEEK_SET);
    if (len <= 0 || len > 64 * 1024 * 1024) {
        std::fclose(f);
        CopyErr(errBuf, errCap, "Savestate file size is invalid.");
        return -3;
    }
    std::vector<uint8_t> fileData(static_cast<size_t>(len));
    if (std::fread(fileData.data(), 1, fileData.size(), f) != fileData.size()) {
        std::fclose(f);
        CopyErr(errBuf, errCap, "Failed to read savestate file.");
        return -4;
    }
    std::fclose(f);

    std::vector<uint8_t> decoded;
    std::string unwrapErr;
    if (!UnwrapLibretroOrRzipState(fileData, decoded, unwrapErr)) {
        CopyErr(errBuf, errCap, unwrapErr.empty() ? "Invalid savestate container." : unwrapErr.c_str());
        return -5;
    }

    std::lock_guard<std::mutex> lk(inst->coreMutex);
    inst->audioBatchFrames = 0;
    inst->audioSink.ClearBuffer();
    EMUFILE_MEMORY state(&decoded);
    if (!savestate_load(state)) {
        CopyErr(errBuf, errCap, "DeSmuME savestate_load rejected this state.");
        return -6;
    }
#if defined(HAVE_JIT) && defined(REWINDBOX_LIBRETRO_JIT)
    arm_jit_reset(CommonSettings.use_jit, true);
#endif
    if (GPU) {
        GPU->SetColorFormat(NDSColorFormat_BGR888_Rev);
    }
    if (CurrentRenderer) {
        CurrentRenderer->VramReconfigureSignal();
    }
    ResetDirect2D3DState(true, true);
    if (inst->presenter) {
        inst->presenter->InvalidateVramCaptureTargets(false);
    }
    inst->customCpuPurgePending.store(true, std::memory_order_release);
    execute = true;
    WriteSessionLog(inst.get(), "load_state path=%s file_bytes=%zu state_bytes=%zu",
                    pathStr, fileData.size(), decoded.size());
    return 0;
}

static void Core_FlushSaves(void) {
    auto inst = AcquireActive();
    if (!inst || !inst->romLoaded) return;
    std::lock_guard<std::mutex> lk(inst->coreMutex);
    MMU_new.backupDevice.flushBackup();
}

static void Core_SetAudioMuted(int muted) {
    auto inst = AcquireActive();
    if (!inst) return;
    inst->audioSink.SetMuted(muted != 0);
}

static void Core_SetAudioVolume(float volume) {
    auto inst = AcquireActive();
    if (!inst) return;
    inst->audioSink.SetVolume(volume);
}

static void Core_ClearCheats(void) {
    auto inst = AcquireActive();
    if (!inst) return;
    std::lock_guard<std::mutex> lk(inst->coreMutex);
    if (cheats) cheats->clear();
}

static int Core_AddArCheat(const char* code, const char* description) {
    auto inst = AcquireActive();
    if (!inst || !code) return -1;
    std::lock_guard<std::mutex> lk(inst->coreMutex);
    if (!cheats) return -1;
    char dsCode[1024];
    char desc[256];
    std::snprintf(dsCode, sizeof(dsCode), "%s", code);
    std::snprintf(desc, sizeof(desc), "%s", (description && description[0]) ? description : "Cheat");
    return (cheats->add_AR(dsCode, desc, TRUE) == TRUE) ? 0 : -2;
}

static void* Core_GetMainRam(size_t* outBytes) {
    auto inst = AcquireActive();
    if (!inst || !inst->romLoaded) {
        if (outBytes) *outBytes = 0;
        return nullptr;
    }
    if (outBytes) {
        *outBytes = (CommonSettings.ConsoleType == NDS_CONSOLE_TYPE_DSI) ? 0x1000000u : 0x0400000u;
    }
    return MMU.MAIN_MEM;
}

static int Core_CaptureFrameRgba(uint8_t** outRgba, uint32_t* outWidth, uint32_t* outHeight) {
    auto inst = AcquireActive();
    if (!inst || !inst->presenter) return -1;
    return inst->presenter->CaptureLastRGBA(outRgba, outWidth, outHeight);
}

static void Core_FreeBuffer(void* ptr) {
    std::free(ptr);
}

static void Core_GetStats(NeoDesmumeMetalStats* outStats) {
    const uint32_t baseSize = static_cast<uint32_t>(
        offsetof(NeoDesmumeMetalStats, gpuDeviceName) + sizeof(outStats->gpuDeviceName));
    if (!outStats || outStats->structSize < baseSize) return;
    const uint32_t callerSize = outStats->structSize;
    const uint32_t writtenSize = std::min<uint32_t>(callerSize, static_cast<uint32_t>(sizeof(*outStats)));
    std::memset(outStats, 0, writtenSize);
    outStats->structSize = writtenSize;
    auto inst = AcquireActive();
    if (!inst) return;

    std::lock_guard<std::mutex> lk(inst->statsMutex);
    const uint32_t scale = inst->activeScale.load(std::memory_order_relaxed);
    const uint32_t rend = inst->activeRenderer.load(std::memory_order_relaxed);
    outStats->nativeFps = inst->nativeFps;
    outStats->presentedFps = inst->presentedFps;
    outStats->duplicatedFps = inst->duplicatedFps;
    outStats->interpolatedFps = inst->interpolatedFps;
    outStats->cpuFrameMs = inst->cpuFrameMs;
    outStats->gpuFrameMs = inst->gpuFrameMs;
    outStats->p95FrameMs = inst->p95FrameMs;
    outStats->internalWidth = GPU_FRAMEBUFFER_NATIVE_WIDTH * scale;
    outStats->internalHeight = GPU_FRAMEBUFFER_NATIVE_HEIGHT * scale;
    outStats->outputWidth = inst->outputW;
    outStats->outputHeight = inst->outputH;
    outStats->metal4Active = inst->runtime.IsMetal4Active() ? 1u : 0u;
    outStats->metalfxSpatialActive = inst->metalfxSpatialActive ? 1u : 0u;
    outStats->fiActive = inst->fiActive ? 1u : 0u;
    outStats->jitActive = (inst->jitMode == 2) ? 1u : 0u;
    outStats->jitMode = inst->jitMode;
    outStats->rendererMode = rend;
    outStats->polyCount = DesmumeMetal::GetMetal3DLastPolyCount();
    outStats->totalFrames = inst->totalFrames.load(std::memory_order_relaxed);
    std::snprintf(outStats->cpuEngineTag, sizeof(outStats->cpuEngineTag), "%s",
                  inst->cpuEngineTag.c_str());
    std::snprintf(outStats->rendererTag, sizeof(outStats->rendererTag), "%s",
                  (rend == NEO_NDS_RENDERER_METAL_HW)
                      ? (outStats->metal4Active ? "Metal 4" : "Metal 3")
                      : "Software");
    std::snprintf(outStats->fiStatus, sizeof(outStats->fiStatus), "%s", inst->fiStatus);
    std::snprintf(outStats->gpuDeviceName, sizeof(outStats->gpuDeviceName), "%s",
                  inst->gpuDeviceName.c_str());
    if (writtenSize >= offsetof(NeoDesmumeMetalStats, presentGpuMs) + sizeof(outStats->presentGpuMs)) {
        outStats->presentGpuMs = (inst->presentGpuMs > 0.01 && inst->presentGpuMs < 200.0)
            ? inst->presentGpuMs : -1.0;
    }
}

static void Core_NotifyMemoryPressure(int level) {
    auto inst = AcquireActive();
    if (!inst) return;
    DesmumeMetal::NotifyMetal3DMemoryPressure();
    inst->customCpuPurgePending.store(true, std::memory_order_release);
    if (level >= 1) {
        inst->presenterEvictPending.store(true, std::memory_order_release);
    }
    WriteSessionLog(inst.get(), "memory_pressure level=%d", level);
}

static void Core_SetCustomScreenRects(int enabled,
                                      float topX, float topY, float topW, float topH,
                                      float botX, float botY, float botW, float botH) {
    auto inst = AcquireActive();
    if (!inst || !inst->presenter) return;
    inst->presenter->SetCustomScreenRects(enabled != 0,
                                          topX, topY, topW, topH,
                                          botX, botY, botW, botH);
}

static void Core_SetMicMode(int mode) {
    auto inst = AcquireActive();
    if (!inst) return;
    const bool useRealMic = (mode != 0);
    inst->realMicMode.store(useRealMic, std::memory_order_release);
    gRbMetalMicReadSampleFn = &RbMetalMicReadSample;
    CommonSettings.micMode = useRealMic ? TCommonSettings::Physical : TCommonSettings::InternalNoise;
    inst->audioSink.SetRealMicEnabled(useRealMic);
    WriteSessionLog(inst.get(), "mic_mode=%s", useRealMic ? "iphone_real" : "internal_noise");
}

static void Core_SetMsaaSamples(uint32_t samples) {
    auto inst = AcquireActive();
    if (!inst) return;
    const uint32_t norm = (samples == 4u) ? 4u : ((samples == 2u) ? 2u : 1u);
    inst->msaaSamples.store(norm, std::memory_order_release);
    inst->graphicsDirty.store(true, std::memory_order_release);
    WriteSessionLog(inst.get(), "msaa_samples=%ux", norm);
}

static void Core_SetShadowMode(uint32_t mode) {
    auto inst = AcquireActive();
    if (!inst) return;
    const uint32_t norm = (mode >= 2u) ? 2u : mode;
    inst->shadowMode.store(norm, std::memory_order_release);
    inst->graphicsDirty.store(true, std::memory_order_release);
    WriteSessionLog(inst.get(), "shadow_mode=%u", norm);
}

static void Core_SetSmaaPreset(uint32_t preset) {
    auto inst = AcquireActive();
    if (!inst) return;
    const uint32_t norm = (preset >= 2u) ? 2u : preset;
    inst->smaaPreset.store(norm, std::memory_order_release);
    inst->graphicsDirty.store(true, std::memory_order_release);
    WriteSessionLog(inst.get(), "smaa_preset=%u", norm);
}

static void Core_SetVisualTheme(uint32_t theme) {
    auto inst = AcquireActive();
    if (!inst) return;
    const uint32_t norm = (theme <= 5u) ? theme : 0u;
    inst->visualTheme.store(norm, std::memory_order_release);
    inst->graphicsDirty.store(true, std::memory_order_release);
    WriteSessionLog(inst.get(), "visual_theme=%u->%u code=%s",
                    norm, ResolveEffectiveVisualTheme(inst.get()),
                    inst->romGameCode.empty() ? "UNKNOWN" : inst->romGameCode.c_str());
}

static uint32_t Core_GetResolvedVisualTheme(void) {
    auto inst = AcquireActive();
    if (!inst) return NEO_NDS_THEME_ADVENTURE_3D;
    return ResolveEffectiveVisualTheme(inst.get());
}

static void Core_SetLightingConfig(const NeoDesmumeMetalLightingConfig* cfg) {
    if (!cfg || cfg->structSize < sizeof(NeoDesmumeMetalLightingConfig)) return;
    auto inst = AcquireActive();
    if (!inst) return;
    const uint32_t aoMode = (cfg->aoMode <= NEO_NDS_AO_MXAO) ? cfg->aoMode : NEO_NDS_AO_OFF;
    const float aoDist = std::clamp(cfg->aoDistance, 0.4f, 3.0f);
    const bool smooth = (cfg->smoothedModels != 0u);
    const bool billboard = (cfg->billboardModels != 0u);
    const bool sun = (cfg->sunShadows != 0u);
    const bool rim = (cfg->rimLight != 0u);
    const uint32_t texf = (cfg->textureFilterMode == NEO_NDS_TEX_FILTER_NATIVE)
                              ? NEO_NDS_TEX_FILTER_NATIVE
                              : NEO_NDS_TEX_FILTER_ANIME4K_HD;
    inst->lightingAoMode.store(aoMode, std::memory_order_relaxed);
    inst->lightingAoDistance.store(aoDist, std::memory_order_relaxed);
    inst->lightingSmoothedModels.store(smooth, std::memory_order_relaxed);
    inst->lightingBillboardModels.store(billboard, std::memory_order_relaxed);
    inst->lightingSunShadows.store(sun, std::memory_order_relaxed);
    inst->lightingRimLight.store(rim, std::memory_order_relaxed);
    inst->lightingTexFilterMode.store(texf, std::memory_order_relaxed);
    inst->hasLightingConfig.store(true, std::memory_order_release);
    inst->graphicsDirty.store(true, std::memory_order_release);
    WriteSessionLog(inst.get(),
                    "lighting ao=%u dist=%.2f smooth=%u bb=%u sun=%u rim=%u texf=%u",
                    aoMode, aoDist, smooth ? 1u : 0u, billboard ? 1u : 0u,
                    sun ? 1u : 0u, rim ? 1u : 0u, texf);
}

static const NeoDesmumeMetalAPI gApiTable = {
    NEO_DESMUME_METAL_ABI_VERSION,
    sizeof(NeoDesmumeMetalAPI),
    &Core_InstallJit,
    &Core_ProbeCapabilities,
    &Core_Create,
    &Core_Destroy,
    &Core_Boot,
    &Core_RequestStop,
    &Core_Shutdown,
    &Core_SetPaused,
    &Core_Reset,
    &Core_GetRenderView,
    &Core_ReleaseRenderView,
    &Core_Resize,
    &Core_SetExternalLayer,
    &Core_ApplyGraphicsConfig,
    &Core_SetButtons,
    &Core_SetTouchViewPoint,
    &Core_SetTouchRaw,
    &Core_SetLidClosed,
    &Core_SetMicPressed,
    &Core_SaveState,
    &Core_LoadState,
    &Core_FlushSaves,
    &Core_SetAudioMuted,
    &Core_SetAudioVolume,
    &Core_ClearCheats,
    &Core_AddArCheat,
    &Core_GetMainRam,
    &Core_CaptureFrameRgba,
    &Core_FreeBuffer,
    &Core_GetStats,
    &Core_NotifyMemoryPressure,
    &Core_SetCustomScreenRects,
    &Core_SetMicMode,
    &Core_SetMsaaSamples,
    &Core_SetShadowMode,
    &Core_SetSmaaPreset,
    &Core_SetVisualTheme,
    &Core_GetResolvedVisualTheme,
    &Core_SetLightingConfig,
};

} // namespace

SoundInterface_struct* SNDCoreList[] = {
    &gSndCoreAudio,
    nullptr
};

extern "C" __attribute__((visibility("default")))
const NeoDesmumeMetalAPI* NeoDesmumeMetal_GetAPI(uint32_t requestedVersion) {
    if (requestedVersion != NEO_DESMUME_METAL_ABI_VERSION) {
        return nullptr;
    }
    return &gApiTable;
}
