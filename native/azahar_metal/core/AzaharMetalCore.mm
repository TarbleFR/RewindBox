// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// Standalone iOS arm64 Native Metal Nintendo 3DS Core facade (AzaharMetalCore.framework).
// Exposes only `NeoAzaharMetal_GetAPI` (AzaharMetalCoreABI.h).

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <UIKit/UIKit.h>

#include <execinfo.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <pthread.h>
#include <signal.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstddef>
#include <cstdio>
#include <cstring>
#include <exception>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <map>
#include <memory>
#include <mutex>
#include <shared_mutex>
#include <span>
#include <string>
#include <thread>
#include <vector>
#include <zlib.h>

#include <oaknut/code_block.hpp>

#include "AzaharMetalCoreABI.h"
#include "audio_core/sink_details.h"
#include "common/file_util.h"
#include "common/logging/log.h"
#include "common/param_package.h"
#include "common/settings.h"
#include "core/cheats/cheats.h"
#include "core/cheats/gateway_cheat.h"
#include "core/core.h"
#include "core/frontend/applets/default_applets.h"
#include "core/frontend/emu_window.h"
#include "core/frontend/framebuffer_layout.h"
#include "core/frontend/image_interface.h"
#include "core/frontend/input.h"
#include "core/hle/kernel/kernel.h"
#include "core/hle/service/cfg/cfg.h"
#include "core/hle/service/service.h"
#include "core/loader/loader.h"
#include "core/savestate.h"
#include "video_core/custom_textures/custom_tex_manager.h"
#include "video_core/gpu.h"
#include "video_core/renderer_metal/renderer_metal.h"

#ifndef NEO_AZAHAR_METAL_SOURCE_REVISION
#define NEO_AZAHAR_METAL_SOURCE_REVISION "6f293a24daa292bd02b4ffee1a2adb5435e1ae00"
#endif

// ============================================================================
// UIView backed by CAMetalLayer (owned by Core until release_render_view)
// ============================================================================

@interface AzaharMetalCoreRenderView : UIView
@property(nonatomic, copy) void (^onResize)(uint32_t width, uint32_t height, uint8_t isPortrait);
@end

@implementation AzaharMetalCoreRenderView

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
        ml.device = MTLCreateSystemDefaultDevice();
        ml.contentsScale = self.contentScaleFactor;
        ml.pixelFormat = MTLPixelFormatBGRA8Unorm;
        ml.framebufferOnly = YES;
        ml.maximumDrawableCount = 3;
        ml.allowsNextDrawableTimeout = YES;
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
        self.onResize(w, h, h >= w ? 1 : 0);
    }
}

@end

namespace {

// Async-signal-safe crash / Critical-ASSERT breadcrumb directly into session.log
// so iOS Release assertions and fatal signals never exit silently without a trace.
std::atomic<int> g_crash_log_fd{-1};
std::once_flag g_crash_handlers_once;
std::terminate_handler g_prev_terminate{nullptr};
std::atomic<uint32_t> g_crash_breadcrumb_seq{0};
char g_crash_breadcrumb[256]{};

void WriteAllFd(int fd, const char* data, size_t len) noexcept {
    size_t off = 0;
    while (off < len) {
        const ssize_t n = ::write(fd, data + off, len - off);
        if (n <= 0) break;
        off += static_cast<size_t>(n);
    }
}

void AppendCStr(char* buf, size_t cap, size_t& pos, const char* s) noexcept {
    if (!s) return;
    while (*s != '\0' && pos < cap) {
        buf[pos++] = *s++;
    }
}

void AppendS64(char* buf, size_t cap, size_t& pos, long long v) noexcept {
    if (v < 0 && pos < cap) {
        buf[pos++] = '-';
        v = -v;
    }
    char tmp[24];
    size_t n = 0;
    unsigned long long uv = static_cast<unsigned long long>(v);
    do {
        tmp[n++] = static_cast<char>('0' + (uv % 10ULL));
        uv /= 10ULL;
    } while (uv != 0 && n < sizeof(tmp));
    while (n > 0 && pos < cap) {
        buf[pos++] = tmp[--n];
    }
}

void AppendHexU64(char* buf, size_t cap, size_t& pos, uintptr_t v) noexcept {
    static constexpr char kHex[] = "0123456789abcdef";
    AppendCStr(buf, cap, pos, "0x");
    bool started = false;
    for (int shift = (sizeof(uintptr_t) * 8) - 4; shift >= 0; shift -= 4) {
        const unsigned nib = static_cast<unsigned>((v >> shift) & 0xFu);
        if (nib != 0 || started || shift == 0) {
            started = true;
            if (pos < cap) {
                buf[pos++] = kHex[nib];
            }
        }
    }
}

const char* SignalName(int sig) noexcept {
    switch (sig) {
    case SIGABRT:
        return "SIGABRT";
    case SIGSEGV:
        return "SIGSEGV";
    case SIGBUS:
        return "SIGBUS";
    case SIGILL:
        return "SIGILL";
    case SIGTRAP:
        return "SIGTRAP";
    case SIGFPE:
        return "SIGFPE";
    default:
        return nullptr;
    }
}

void FatalSignalHandler(int sig, siginfo_t* info, void*) {
    const int fd = g_crash_log_fd.load(std::memory_order_acquire);
    if (fd >= 0) {
        char buf[256];
        size_t pos = 0;
        AppendCStr(buf, sizeof(buf) - 1, pos, "[rb-metal-crash] signal=");
        AppendS64(buf, sizeof(buf) - 1, pos, sig);
        if (const char* sname = SignalName(sig)) {
            AppendCStr(buf, sizeof(buf) - 1, pos, " (");
            AppendCStr(buf, sizeof(buf) - 1, pos, sname);
            AppendCStr(buf, sizeof(buf) - 1, pos, ")");
        }
        AppendCStr(buf, sizeof(buf) - 1, pos, " code=");
        AppendS64(buf, sizeof(buf) - 1, pos, info ? static_cast<long long>(info->si_code) : 0LL);
        AppendCStr(buf, sizeof(buf) - 1, pos, " addr=");
        AppendHexU64(buf, sizeof(buf) - 1, pos,
                     info ? reinterpret_cast<uintptr_t>(info->si_addr) : 0U);
        buf[pos++] = '\n';
        WriteAllFd(fd, buf, pos);
        if ((g_crash_breadcrumb_seq.load(std::memory_order_acquire) & 1u) == 0u &&
            g_crash_breadcrumb[0] != '\0') {
            char ctx_buf[300];
            size_t ctx_pos = 0;
            AppendCStr(ctx_buf, sizeof(ctx_buf) - 1, ctx_pos, "[rb-metal-crash] ctx=");
            for (size_t i = 0; i < sizeof(g_crash_breadcrumb) && g_crash_breadcrumb[i] != '\0' &&
                               ctx_pos < sizeof(ctx_buf) - 1;
                 ++i) {
                ctx_buf[ctx_pos++] = g_crash_breadcrumb[i];
            }
            ctx_buf[ctx_pos++] = '\n';
            WriteAllFd(fd, ctx_buf, ctx_pos);
        }
        void* frames[16]{};
        const int nframes = ::backtrace(frames, 16);
        if (nframes > 0) {
            ::backtrace_symbols_fd(frames, nframes, fd);
        }
        ::fsync(fd);
    }
    ::signal(sig, SIG_DFL);
    sigset_t mask;
    sigemptyset(&mask);
    sigaddset(&mask, sig);
    ::sigprocmask(SIG_UNBLOCK, &mask, nullptr);
    ::raise(sig);
}

void FatalTerminateHandler() {
    const int fd = g_crash_log_fd.load(std::memory_order_acquire);
    if (fd >= 0) {
        const char prefix[] = "[rb-metal-crash] std::terminate ";
        WriteAllFd(fd, prefix, sizeof(prefix) - 1);
        if (std::exception_ptr eptr = std::current_exception()) {
            try {
                std::rethrow_exception(eptr);
            } catch (const std::exception& e) {
                const char* w = e.what();
                if (w) {
                    WriteAllFd(fd, w, std::strlen(w));
                }
            } catch (...) {
                const char unk[] = "unknown_exception";
                WriteAllFd(fd, unk, sizeof(unk) - 1);
            }
        } else {
            const char none[] = "no_active_exception";
            WriteAllFd(fd, none, sizeof(none) - 1);
        }
        const char nl = '\n';
        WriteAllFd(fd, &nl, 1);
        ::fsync(fd);
    }
    if (g_prev_terminate) {
        g_prev_terminate();
    }
    std::abort();
}

void InstallCrashHandlersOnce() {
    std::call_once(g_crash_handlers_once, [] {
        struct sigaction sa{};
        sa.sa_sigaction = &FatalSignalHandler;
        sigemptyset(&sa.sa_mask);
        sa.sa_flags = SA_SIGINFO | SA_RESETHAND;
        for (int sig : {SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE}) {
            ::sigaction(sig, &sa, nullptr);
        }
        g_prev_terminate = std::set_terminate(&FatalTerminateHandler);
    });
}

void OpenCrashLogFd(const std::string& path) {
    const int old_fd = g_crash_log_fd.exchange(-1, std::memory_order_acq_rel);
    if (old_fd >= 0) {
        ::close(old_fd);
    }
    if (!path.empty()) {
        const int fd = ::open(path.c_str(), O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
        if (fd >= 0) {
            g_crash_log_fd.store(fd, std::memory_order_release);
        }
    }
}

void CloseCrashLogFd() {
    const int old_fd = g_crash_log_fd.exchange(-1, std::memory_order_acq_rel);
    if (old_fd >= 0) {
        ::fsync(old_fd);
        ::close(old_fd);
    }
}

// ============================================================================
// Dual-Mapped W^X JIT 2-Region Coalescing Sub-Allocator (oaknut::ExternalCodeAllocator)
// Mirrors src/citra_libretro/rewindbox_jit.cpp:
//  - Reserves the full host dual-mapped arena once at install_jit()
//  - Partitions into g_cpu (16 KiB aligned, Dynarmic caches) and g_shader (256 B aligned, PICA)
//  - Properly coalesces and recycles blocks in Release() across process switches, Core_Reset(),
//    and multi-session relaunches, while tracking live/total allocations and icache flushes.
// ============================================================================

namespace MetalJitAllocator {

constexpr std::size_t kMiB = std::size_t{1} << 20;
constexpr std::size_t kSmallAlign = 256;
constexpr std::size_t kMinCapacity = 16 * kMiB;

struct Region {
    std::map<std::size_t, std::size_t> free; // offset -> length (coalesced)

    void Reset(std::size_t begin, std::size_t end) {
        free.clear();
        if (end > begin) {
            free.emplace(begin, end - begin);
        }
    }
};

struct Plan {
    bool cpu_jit{false};
    bool shader_jit{false};
    std::size_t app_code_cache{0};
    std::size_t idle_code_cache{0};
    std::size_t shader_bytes{0};
};

std::mutex g_mutex;
NeoAzaharMetalJitV1 g_abi{};
std::uintptr_t g_rx{0};
std::uintptr_t g_rw{0};
std::size_t g_capacity{0};
std::size_t g_live{0};
std::size_t g_shader_region_start{0};
std::size_t g_shader_region_bytes{0};
bool g_installed{false};
Region g_cpu;
Region g_shader;

std::atomic<void (*)(uint64_t, uint64_t)> g_flush_fn{nullptr};
std::atomic<std::uintptr_t> g_shader_boundary_addr{0};
std::atomic<uint64_t> g_cpu_blocks_live{0};
std::atomic<uint64_t> g_cpu_blocks_total{0};
std::atomic<uint64_t> g_cpu_bytes_total{0};
std::atomic<uint64_t> g_cpu_flushes{0};
std::atomic<uint64_t> g_shader_blocks_live{0};
std::atomic<uint64_t> g_shader_blocks_total{0};
std::atomic<uint64_t> g_shader_flushes{0};
std::atomic<uint64_t> g_alloc_failures{0};

std::size_t AlignUp(std::size_t value, std::size_t align) {
    return (value + align - 1) / align * align;
}

std::size_t AlignFor(std::size_t size) {
    return size >= kMiB ? static_cast<std::size_t>(g_abi.page_bytes) : kSmallAlign;
}

Region& RegionFor(std::size_t size) {
    return size >= kMiB ? g_cpu : g_shader;
}

std::uint32_t* Allocate(std::size_t size, std::uint32_t** wptr) {
    std::lock_guard lock{g_mutex};
    if (!g_installed || size == 0) {
        g_alloc_failures.fetch_add(1, std::memory_order_relaxed);
        return nullptr;
    }
    const bool is_cpu = (size >= kMiB);
    const std::size_t align = AlignFor(size);
    const std::size_t want = AlignUp(size, align);
    Region& region = RegionFor(size);
    for (auto it = region.free.begin(); it != region.free.end(); ++it) {
        const auto [offset, length] = *it;
        const std::size_t start = AlignUp(offset, align);
        if (start + want > offset + length) {
            continue;
        }
        region.free.erase(it);
        if (start > offset) {
            region.free.emplace(offset, start - offset);
        }
        if (offset + length > start + want) {
            region.free.emplace(start + want, offset + length - start - want);
        }
        ++g_live;
        if (is_cpu) {
            g_cpu_blocks_live.fetch_add(1, std::memory_order_relaxed);
            g_cpu_blocks_total.fetch_add(1, std::memory_order_relaxed);
            g_cpu_bytes_total.fetch_add(want, std::memory_order_relaxed);
        } else {
            g_shader_blocks_live.fetch_add(1, std::memory_order_relaxed);
            g_shader_blocks_total.fetch_add(1, std::memory_order_relaxed);
        }
        if (wptr) {
            *wptr = reinterpret_cast<std::uint32_t*>(g_rw + start);
        }
        return reinterpret_cast<std::uint32_t*>(g_rx + start);
    }
    g_alloc_failures.fetch_add(1, std::memory_order_relaxed);
    LOG_WARNING(Frontend, "[rb-jit] arena full: {} bytes requested (region={})", size,
                is_cpu ? "cpu" : "shader");
    return nullptr;
}

void Release(std::uint32_t* xptr, std::size_t size) {
    std::lock_guard lock{g_mutex};
    if (!g_installed || !xptr || size == 0) {
        return;
    }
    const std::uintptr_t addr = reinterpret_cast<std::uintptr_t>(xptr);
    if (addr < g_rx || addr >= g_rx + g_capacity) {
        return;
    }
    const bool is_cpu = (size >= kMiB);
    std::size_t start = addr - g_rx;
    std::size_t length = AlignUp(size, AlignFor(size));
    Region& region = RegionFor(size);
    auto next = region.free.lower_bound(start);
    if (next != region.free.begin()) {
        const auto prev = std::prev(next);
        if (prev->first + prev->second == start) {
            start = prev->first;
            length += prev->second;
            region.free.erase(prev);
        }
    }
    if (next != region.free.end() && start + length == next->first) {
        length += next->second;
        region.free.erase(next);
    }
    region.free.emplace(start, length);
    if (g_live > 0) --g_live;
    if (is_cpu) {
        uint64_t cur = g_cpu_blocks_live.load(std::memory_order_relaxed);
        if (cur > 0) g_cpu_blocks_live.fetch_sub(1, std::memory_order_relaxed);
    } else {
        uint64_t cur = g_shader_blocks_live.load(std::memory_order_relaxed);
        if (cur > 0) g_shader_blocks_live.fetch_sub(1, std::memory_order_relaxed);
    }
}

void Flush(std::uint32_t* xptr, std::size_t size) {
    if (!xptr || size == 0) return;
    // Lock-free fast path: g_flush_fn and g_shader_boundary_addr are only mutated under
    // g_mutex in Install/MakePlan/Shutdown when g_live == 0 (zero live code blocks).
    auto flush_fn = g_flush_fn.load(std::memory_order_acquire);
    if (!flush_fn) return;
    const std::uintptr_t addr = reinterpret_cast<std::uintptr_t>(xptr);
    const std::uintptr_t shader_boundary = g_shader_boundary_addr.load(std::memory_order_relaxed);
    const bool in_shader_region = (shader_boundary != 0 && addr >= shader_boundary);
    flush_fn(static_cast<uint64_t>(addr), static_cast<uint64_t>(size));
    if (in_shader_region) {
        g_shader_flushes.fetch_add(1, std::memory_order_relaxed);
    } else {
        g_cpu_flushes.fetch_add(1, std::memory_order_relaxed);
    }
}

constexpr oaknut::ExternalCodeAllocator kAllocator = {
    &Allocate,
    &Release,
    &Flush,
};

void ResetCountersLocked() {
    g_cpu_blocks_live.store(0, std::memory_order_relaxed);
    g_cpu_blocks_total.store(0, std::memory_order_relaxed);
    g_cpu_bytes_total.store(0, std::memory_order_relaxed);
    g_cpu_flushes.store(0, std::memory_order_relaxed);
    g_shader_blocks_live.store(0, std::memory_order_relaxed);
    g_shader_blocks_total.store(0, std::memory_order_relaxed);
    g_shader_flushes.store(0, std::memory_order_relaxed);
    g_alloc_failures.store(0, std::memory_order_relaxed);
}

int Install(const NeoAzaharMetalJitV1* abi) {
    std::lock_guard lock{g_mutex};
    if (g_live != 0) {
        return -7; // Live code blocks still reference the active arena
    }
    oaknut::g_external_code_allocator = nullptr;
    g_flush_fn.store(nullptr, std::memory_order_release);
    g_shader_boundary_addr.store(0, std::memory_order_release);
    g_installed = false;
    g_abi = {};
    g_rx = 0;
    g_rw = 0;
    g_capacity = 0;
    g_shader_region_start = 0;
    g_shader_region_bytes = 0;
    g_cpu.Reset(0, 0);
    g_shader.Reset(0, 0);
    ResetCountersLocked();

    if (abi == nullptr) {
        return 0;
    }
    if (abi->version != 1u) return -2;
    if (abi->struct_bytes < sizeof(NeoAzaharMetalJitV1)) return -3;
    const uint64_t page = abi->page_bytes;
    if (page < 4096 || page > kMiB || (page & (page - 1)) != 0) return -4;
    if (abi->capacity < kMinCapacity || abi->capacity % page != 0 || abi->capacity > 1024 * kMiB) {
        return -5;
    }
    if (!abi->allocate || !abi->flush) return -1;

    uint64_t rx = 0;
    uint64_t rw = 0;
    if (abi->allocate(abi->capacity, &rx, &rw) != 0 || rx == 0 || rw == 0 || rx == rw ||
        rx % page != 0 || rw % page != 0) {
        return -6;
    }

    g_abi = *abi;
    g_rx = static_cast<std::uintptr_t>(rx);
    g_rw = static_cast<std::uintptr_t>(rw);
    g_capacity = static_cast<std::size_t>(abi->capacity);
    g_shader_region_start = g_capacity;
    g_shader_region_bytes = 0;
    g_shader_boundary_addr.store(g_rx + g_shader_region_start, std::memory_order_release);
    g_flush_fn.store(g_abi.flush, std::memory_order_release);
    g_cpu.Reset(0, g_capacity);
    g_shader.Reset(g_capacity, g_capacity);
    g_installed = true;
    oaknut::g_external_code_allocator = &kAllocator;
    return 0;
}

Plan MakePlan(bool want_cpu_jit, bool want_shader_jit, unsigned num_cores) {
    std::lock_guard lock{g_mutex};
    Plan plan{};
    if (!g_installed || g_live != 0 || num_cores == 0) {
        return plan;
    }
    ResetCountersLocked();
    constexpr std::size_t idle = 2 * kMiB;
    constexpr std::size_t slack = 8 * kMiB;
    std::size_t shader = want_shader_jit ? std::min(16 * kMiB, (g_capacity / 4 / kMiB) * kMiB) : 0;
    const auto app_for = [&](std::size_t shader_bytes) -> std::size_t {
        const std::size_t fixed = shader_bytes + num_cores * idle + slack;
        if (!want_cpu_jit || g_capacity <= fixed) {
            return 0;
        }
        return std::min(32 * kMiB, ((g_capacity - fixed) / num_cores / kMiB) * kMiB);
    };
    std::size_t app = app_for(shader);
    if (want_cpu_jit && app < 8 * kMiB && shader != 0 && app_for(0) >= 8 * kMiB) {
        shader = 0; // CPU JIT takes priority over Shader JIT under tight arena capacity
        app = app_for(0);
    }
    plan.cpu_jit = (app >= 8 * kMiB);
    plan.app_code_cache = plan.cpu_jit ? app : 0;
    plan.idle_code_cache = plan.cpu_jit ? idle : 0;
    plan.shader_jit = (shader != 0);
    plan.shader_bytes = shader;
    g_shader_region_start = g_capacity - shader;
    g_shader_region_bytes = shader;
    g_shader_boundary_addr.store(g_rx + g_shader_region_start, std::memory_order_release);
    g_cpu.Reset(0, g_shader_region_start);
    g_shader.Reset(g_shader_region_start, g_capacity);
    return plan;
}

void Shutdown() {
    std::lock_guard lock{g_mutex};
    if (g_live != 0) {
        LOG_ERROR(Frontend, "[rb-jit] {} code blocks still alive at AzaharMetal shutdown", g_live);
        return;
    }
    oaknut::g_external_code_allocator = nullptr;
    g_flush_fn.store(nullptr, std::memory_order_release);
    g_shader_boundary_addr.store(0, std::memory_order_release);
    g_installed = false;
    g_abi = {};
    g_rx = 0;
    g_rw = 0;
    g_capacity = 0;
    g_shader_region_start = 0;
    g_shader_region_bytes = 0;
    g_cpu.Reset(0, 0);
    g_shader.Reset(0, 0);
}

bool IsInstalled() {
    std::lock_guard lock{g_mutex};
    return g_installed;
}

std::size_t CapacityBytes() {
    std::lock_guard lock{g_mutex};
    return g_capacity;
}

std::size_t LiveBlocks() {
    std::lock_guard lock{g_mutex};
    return g_live;
}

std::size_t MaxAppCodeCacheForCores(unsigned num_cores) {
    std::lock_guard lock{g_mutex};
    if (!g_installed || num_cores == 0) {
        return 0;
    }
    constexpr std::size_t idle = 2 * kMiB;
    constexpr std::size_t slack = 8 * kMiB;
    const std::size_t fixed = num_cores * idle + slack;
    if (g_shader_region_start <= fixed) {
        return 0;
    }
    return std::min(32 * kMiB, ((g_shader_region_start - fixed) / num_cores / kMiB) * kMiB);
}

uint64_t CpuBlocksAllocated() { return g_cpu_blocks_total.load(std::memory_order_relaxed); }
uint64_t CpuBlocksLive() { return g_cpu_blocks_live.load(std::memory_order_relaxed); }
uint64_t CpuBytesAllocated() { return g_cpu_bytes_total.load(std::memory_order_relaxed); }
uint64_t CpuFlushes() { return g_cpu_flushes.load(std::memory_order_relaxed); }
uint64_t ShaderBlocksAllocated() { return g_shader_blocks_total.load(std::memory_order_relaxed); }
uint64_t ShaderFlushes() { return g_shader_flushes.load(std::memory_order_relaxed); }
uint64_t AllocFailures() { return g_alloc_failures.load(std::memory_order_relaxed); }

} // namespace MetalJitAllocator

// ============================================================================
// Lock-Free Input State & Azahar Input Factories
// ============================================================================

struct AtomicInputState {
    std::atomic<uint32_t> buttons{0};
    std::atomic<float> circle_x{0.0f};
    std::atomic<float> circle_y{0.0f};
    std::atomic<float> cstick_x{0.0f};
    std::atomic<float> cstick_y{0.0f};
    std::atomic<float> touch_x{0.0f};
    std::atomic<float> touch_y{0.0f};
    std::atomic<bool> touch_pressed{false};
    std::atomic<float> accel_x{0.0f};
    std::atomic<float> accel_y{0.0f};
    std::atomic<float> accel_z{-1.0f};
    std::atomic<float> gyro_x{0.0f};
    std::atomic<float> gyro_y{0.0f};
    std::atomic<float> gyro_z{0.0f};
};

AtomicInputState g_input;

class MetalButtonDevice final : public Input::ButtonDevice {
public:
    explicit MetalButtonDevice(uint32_t bit_) : bit(bit_) {}
    bool GetStatus() const override {
        return (g_input.buttons.load(std::memory_order_relaxed) & bit) != 0;
    }

private:
    uint32_t bit;
};

class MetalButtonFactory final : public Input::Factory<Input::ButtonDevice> {
public:
    std::unique_ptr<Input::ButtonDevice> Create(const Common::ParamPackage& params) override {
        const uint32_t bit = static_cast<uint32_t>(params.Get("bit", 0));
        return std::make_unique<MetalButtonDevice>(bit);
    }
};

class MetalAnalogDevice final : public Input::AnalogDevice {
public:
    explicit MetalAnalogDevice(bool cstick_) : is_cstick(cstick_) {}
    std::tuple<float, float> GetStatus() const override {
        if (is_cstick) {
            return {g_input.cstick_x.load(std::memory_order_relaxed),
                    g_input.cstick_y.load(std::memory_order_relaxed)};
        }
        return {g_input.circle_x.load(std::memory_order_relaxed),
                g_input.circle_y.load(std::memory_order_relaxed)};
    }

private:
    bool is_cstick;
};

class MetalAnalogFactory final : public Input::Factory<Input::AnalogDevice> {
public:
    std::unique_ptr<Input::AnalogDevice> Create(const Common::ParamPackage& params) override {
        const bool cstick = params.Get("stick", 0) != 0;
        return std::make_unique<MetalAnalogDevice>(cstick);
    }
};

class MetalTouchDevice final : public Input::TouchDevice {
public:
    std::tuple<float, float, bool> GetStatus() const override {
        return {g_input.touch_x.load(std::memory_order_relaxed),
                g_input.touch_y.load(std::memory_order_relaxed),
                g_input.touch_pressed.load(std::memory_order_relaxed)};
    }
};

class MetalTouchFactory final : public Input::Factory<Input::TouchDevice> {
public:
    std::unique_ptr<Input::TouchDevice> Create(const Common::ParamPackage&) override {
        return std::make_unique<MetalTouchDevice>();
    }
};

class MetalMotionDevice final : public Input::MotionDevice {
public:
    std::tuple<Common::Vec3f, Common::Vec3f> GetStatus() const override {
        return {
            Common::Vec3f{g_input.accel_x.load(std::memory_order_relaxed),
                          g_input.accel_y.load(std::memory_order_relaxed),
                          g_input.accel_z.load(std::memory_order_relaxed)},
            Common::Vec3f{g_input.gyro_x.load(std::memory_order_relaxed),
                          g_input.gyro_y.load(std::memory_order_relaxed),
                          g_input.gyro_z.load(std::memory_order_relaxed)},
        };
    }
};

class MetalMotionFactory final : public Input::Factory<Input::MotionDevice> {
public:
    std::unique_ptr<Input::MotionDevice> Create(const Common::ParamPackage&) override {
        return std::make_unique<MetalMotionDevice>();
    }
};

void RegisterInputFactoriesOnce() {
    static std::once_flag once;
    std::call_once(once, [] {
        Input::RegisterFactory<Input::ButtonDevice>("azahar_metal",
                                                    std::make_shared<MetalButtonFactory>());
        Input::RegisterFactory<Input::AnalogDevice>("azahar_metal",
                                                    std::make_shared<MetalAnalogFactory>());
        Input::RegisterFactory<Input::TouchDevice>("azahar_metal",
                                                   std::make_shared<MetalTouchFactory>());
        Input::RegisterFactory<Input::MotionDevice>("azahar_metal",
                                                    std::make_shared<MetalMotionFactory>());
    });
}

void ConfigureInputProfile() {
    RegisterInputFactoriesOnce();
    auto& profile = Settings::values.current_input_profile;
    auto bind_btn = [&](Settings::NativeButton::Values idx, uint32_t bit) {
        Common::ParamPackage pkg;
        pkg.Set("engine", "azahar_metal");
        pkg.Set("bit", static_cast<int>(bit));
        profile.buttons[idx] = pkg.Serialize();
    };
    bind_btn(Settings::NativeButton::A, NEO_N3DS_BTN_A);
    bind_btn(Settings::NativeButton::B, NEO_N3DS_BTN_B);
    bind_btn(Settings::NativeButton::X, NEO_N3DS_BTN_X);
    bind_btn(Settings::NativeButton::Y, NEO_N3DS_BTN_Y);
    bind_btn(Settings::NativeButton::Up, NEO_N3DS_BTN_UP);
    bind_btn(Settings::NativeButton::Down, NEO_N3DS_BTN_DOWN);
    bind_btn(Settings::NativeButton::Left, NEO_N3DS_BTN_LEFT);
    bind_btn(Settings::NativeButton::Right, NEO_N3DS_BTN_RIGHT);
    bind_btn(Settings::NativeButton::L, NEO_N3DS_BTN_L);
    bind_btn(Settings::NativeButton::R, NEO_N3DS_BTN_R);
    bind_btn(Settings::NativeButton::Start, NEO_N3DS_BTN_START);
    bind_btn(Settings::NativeButton::Select, NEO_N3DS_BTN_SELECT);
    bind_btn(Settings::NativeButton::ZL, NEO_N3DS_BTN_ZL);
    bind_btn(Settings::NativeButton::ZR, NEO_N3DS_BTN_ZR);
    bind_btn(Settings::NativeButton::Home, NEO_N3DS_BTN_HOME);

    Common::ParamPackage cp;
    cp.Set("engine", "azahar_metal");
    cp.Set("stick", 0);
    profile.analogs[Settings::NativeAnalog::CirclePad] = cp.Serialize();

    Common::ParamPackage cs;
    cs.Set("engine", "azahar_metal");
    cs.Set("stick", 1);
    profile.analogs[Settings::NativeAnalog::CStick] = cs.Serialize();

    Common::ParamPackage td;
    td.Set("engine", "azahar_metal");
    profile.touch_device = td.Serialize();

    Common::ParamPackage md;
    md.Set("engine", "azahar_metal");
    profile.motion_device = md.Serialize();
}

// ============================================================================
// Frontend::EmuWindow backed by CAMetalLayer
// ============================================================================

class AzaharMetalEmuWindow final : public Frontend::EmuWindow {
public:
    AzaharMetalEmuWindow(CAMetalLayer* layer, uint32_t width, uint32_t height, bool is_secondary_)
        : Frontend::EmuWindow(is_secondary_), win_width(std::max<uint32_t>(1u, width)),
          win_height(std::max<uint32_t>(1u, height)), secondary(is_secondary_) {
        window_info.type = Frontend::WindowSystemType::MacOS;
        window_info.render_surface = (__bridge void*)layer;
        Layout::FramebufferLayout init_layout{};
        {
            std::scoped_lock lock{layout_mutex};
            RebuildLayoutLocked();
            init_layout = cached_layout;
        }
        NotifyFramebufferLayoutChanged(init_layout);
        layout_dirty.store(false, std::memory_order_release);
    }

    void PollEvents() override {}

    void UpdateLayer(CAMetalLayer* layer, uint32_t width, uint32_t height) {
        Layout::FramebufferLayout layout{};
        {
            std::scoped_lock lock{layout_mutex};
            window_info.render_surface = (__bridge void*)layer;
            win_width = std::max<uint32_t>(1u, width);
            win_height = std::max<uint32_t>(1u, height);
            RebuildLayoutLocked();
            layout = cached_layout;
        }
        if (secondary) {
            NotifyFramebufferLayoutChanged(layout);
        } else {
            layout_dirty.store(true, std::memory_order_release);
        }
    }

    void UpdateSize(uint32_t width, uint32_t height, bool portrait) {
        {
            std::scoped_lock lock{layout_mutex};
            win_width = std::max<uint32_t>(1u, width);
            win_height = std::max<uint32_t>(1u, height);
            is_portrait = portrait;
            RebuildLayoutLocked();
        }
        layout_dirty.store(true, std::memory_order_release);
    }

    void SetLayoutMode(uint32_t mode, bool swap) {
        {
            std::scoped_lock lock{layout_mutex};
            layout_mode = mode;
            swap_screens = swap;
            RebuildLayoutLocked();
        }
        layout_dirty.store(true, std::memory_order_release);
    }

    void SetCustomScreenLayout(uint32_t top_x, uint32_t top_y, uint32_t top_w, uint32_t top_h,
                               uint32_t bot_x, uint32_t bot_y, uint32_t bot_w, uint32_t bot_h,
                               bool enabled) {
        {
            std::scoped_lock lock{layout_mutex};
            custom_layout_enabled = enabled;
            custom_top = {top_x, top_y, top_w, top_h};
            custom_bot = {bot_x, bot_y, bot_w, bot_h};
            RebuildLayoutLocked();
        }
        layout_dirty.store(true, std::memory_order_release);
    }

    void ApplyPendingLayout() {
        if (!layout_dirty.exchange(false, std::memory_order_acq_rel)) {
            return;
        }
        NotifyFramebufferLayoutChanged(CurrentLayout());
    }

    void ForceNotifyLayout() {
        layout_dirty.store(false, std::memory_order_release);
        NotifyFramebufferLayoutChanged(CurrentLayout());
    }

    Layout::FramebufferLayout CurrentLayout() const {
        std::scoped_lock lock{layout_mutex};
        return cached_layout;
    }

private:
    struct CustomRect {
        uint32_t x{0};
        uint32_t y{0};
        uint32_t w{0};
        uint32_t h{0};
    };

    void RebuildLayoutLocked() {
        Layout::FramebufferLayout layout{};
        if (custom_layout_enabled &&
            ((custom_top.w > 0u && custom_top.h > 0u) ||
             (custom_bot.w > 0u && custom_bot.h > 0u))) {
            layout.width = win_width;
            layout.height = win_height;
            layout.is_rotated = true;
            auto make_rect = [&](const CustomRect& r) -> Common::Rectangle<u32> {
                Common::Rectangle<u32> out{};
                const u32 x0 = std::min<u32>(r.x, win_width);
                const u32 y0 = std::min<u32>(r.y, win_height);
                const u32 x1 = std::min<u32>(x0 + r.w, win_width);
                const u32 y1 = std::min<u32>(y0 + r.h, win_height);
                out.left = x0;
                out.top = y0;
                out.right = x1;
                out.bottom = y1;
                return out;
            };
            Common::Rectangle<u32> top_r = make_rect(custom_top);
            Common::Rectangle<u32> bot_r = make_rect(custom_bot);
            const bool has_top = (top_r.right > top_r.left && top_r.bottom > top_r.top);
            const bool has_bot = (bot_r.right > bot_r.left && bot_r.bottom > bot_r.top);
            if (swap_screens && has_top && has_bot) {
                std::swap(top_r, bot_r);
            }
            layout.top_screen_enabled = has_top;
            layout.bottom_screen_enabled = has_bot;
            layout.top_screen = top_r;
            layout.bottom_screen = bot_r;
            cached_layout = layout;
            return;
        }
        switch (layout_mode) {
        case NEO_N3DS_LAYOUT_LARGE_TOP:
            layout = Layout::LargeFrameLayout(win_width, win_height, swap_screens, false, 4.0f,
                                              Settings::SmallScreenPosition::MiddleRight);
            break;
        case NEO_N3DS_LAYOUT_SIDE_BY_SIDE:
            layout = Layout::LargeFrameLayout(win_width, win_height, swap_screens, false, 1.0f,
                                              Settings::SmallScreenPosition::MiddleRight);
            break;
        case NEO_N3DS_LAYOUT_SINGLE_TOP:
            layout = Layout::SingleFrameLayout(win_width, win_height, false, false);
            break;
        case NEO_N3DS_LAYOUT_SINGLE_BOTTOM:
            layout = Layout::SingleFrameLayout(win_width, win_height, true, false);
            break;
        case NEO_N3DS_LAYOUT_DEFAULT:
        default:
            if (is_portrait || win_height >= win_width) {
                layout = Layout::PortraitTopFullFrameLayout(win_width, win_height, swap_screens,
                                                            false);
            } else {
                layout = Layout::LargeFrameLayout(win_width, win_height, swap_screens, false, 4.0f,
                                                  Settings::SmallScreenPosition::MiddleRight);
            }
            break;
        }
        cached_layout = layout;
    }

    mutable std::mutex layout_mutex;
    std::atomic<bool> layout_dirty{false};
    uint32_t win_width{1};
    uint32_t win_height{1};
    uint32_t layout_mode{NEO_N3DS_LAYOUT_DEFAULT};
    bool is_portrait{false};
    bool swap_screens{false};
    bool secondary{false};
    bool custom_layout_enabled{false};
    CustomRect custom_top{};
    CustomRect custom_bot{};
    Layout::FramebufferLayout cached_layout{};
};

// ============================================================================
// Core Session Singleton
// ============================================================================

struct CoreSession {
    std::mutex lifecycle_mutex;
    AzaharMetalCoreRenderView* render_view{nil};
    CAMetalLayer* metal_layer{nil};
    std::atomic<uint32_t> layer_width{800};
    std::atomic<uint32_t> layer_height{480};
    std::atomic<bool> layer_portrait{false};
    mutable std::mutex window_mutex;
    std::shared_ptr<AzaharMetalEmuWindow> main_window;
    std::unique_ptr<AzaharMetalEmuWindow> secondary_window;
    pthread_t emu_pthread{};
    bool emu_thread_active{false};

    mutable std::shared_mutex renderer_mutex;
    std::atomic<bool> renderer_ready{false};
    std::atomic<bool> running{false};
    std::atomic<bool> stop_requested{false};
    std::atomic<bool> paused{false};
    std::atomic<bool> emu_paused_ack{false};
    std::atomic<bool> memory_warning_pending{false};
    std::atomic<bool> external_surface_dirty{false};
    std::atomic<bool> layout_update_pending{false};
    std::atomic<bool> first_frame_sent{false};
    std::atomic<bool> reset_pending{false};

    int32_t requested_language{-1};
    int32_t requested_region{-1};
    uint64_t active_program_id{0};
    bool nand_config_existed_before_load{false};

    std::mutex pause_mutex;
    std::condition_variable pause_cv;
    std::thread::id emu_thread_id{};

    mutable std::mutex log_file_mutex;
    std::string log_path;

    mutable std::mutex event_mutex;
    uint64_t transaction{0};
    NeoAzaharMetalEventFn event_cb{nullptr};
    void* event_ctx{nullptr};
    std::string states_dir;
    std::string rom_stem;
    std::string cache_dir;
    bool memoryless_depth{true};
    bool bicubic_present{false};
    std::atomic<uint32_t> active_scale{1};
    std::atomic<bool> metalfx_spatial{true};
    std::atomic<bool> metalfx_spatial_dirty{false};
    std::atomic<uint32_t> fi_mode{0};
    std::atomic<uint32_t> fi_target_hz{120};
    std::atomic<uint32_t> max_display_hz{60};
    std::atomic<bool> fi_dirty{false};
    std::atomic<bool> dynarmic_active{false};
    std::atomic<bool> fastinterp_active{false};
    std::atomic<bool> shader_jit_active{false};
    std::atomic<bool> is_new_3ds{false};
    std::atomic<bool> shaders_accurate_mul{true};
    std::atomic<bool> custom_textures{true};
    std::atomic<bool> custom_textures_dirty{false};

    enum class StateOpKind : uint8_t { None = 0, Save = 1, Load = 2 };
    std::mutex state_op_mutex;
    std::condition_variable state_op_cv;
    std::atomic<bool> state_op_pending{false};
    StateOpKind pending_state_op{StateOpKind::None};
    uint32_t pending_state_slot{0};
    bool state_op_done{false};
    bool state_op_ok{false};
    std::string state_op_error;

    std::mutex cheats_reload_mutex;
    std::condition_variable cheats_reload_cv;
    std::atomic<bool> cheats_reload_pending{false};
    uint64_t cheats_reload_requested_seq{0};
    uint64_t cheats_reload_completed_seq{0};
    bool cheats_reload_ok{true};
    std::string cheats_reload_error;

    void AppendSessionLog(const char* tag, const std::string& line) const {
        std::scoped_lock lk{log_file_mutex};
        if (log_path.empty()) return;
        if (FILE* f = std::fopen(log_path.c_str(), "a")) {
            std::fprintf(f, "[%s] %s\n", tag ? tag : "rb-metal", line.c_str());
            std::fflush(f);
            std::fclose(f);
        }
    }

    void EmitEvent(const char* name, const char* detail = "") const {
        NeoAzaharMetalEventFn cb = nullptr;
        void* ctx = nullptr;
        uint64_t tx = 0;
        {
            std::scoped_lock lk{event_mutex};
            cb = event_cb;
            ctx = event_ctx;
            tx = transaction;
        }
        if (cb) {
            cb(ctx, tx, name, detail ? detail : "");
        }
    }

    std::shared_ptr<AzaharMetalEmuWindow> MainWindowSnapshot() const {
        std::scoped_lock lk{window_mutex};
        return main_window;
    }

    void SetMainWindow(std::shared_ptr<AzaharMetalEmuWindow> win) {
        std::scoped_lock lk{window_mutex};
        main_window = std::move(win);
    }

    Metal::RendererMetal* ActiveMetalRenderer() const {
        auto& sys = Core::System::GetInstance();
        if (!sys.IsPoweredOn()) return nullptr;
        return dynamic_cast<Metal::RendererMetal*>(&sys.GPU().Renderer());
    }
};

CoreSession g_session;

void WriteError(char* buf, size_t cap, const std::string& msg) {
    if (!buf || cap == 0) return;
    std::snprintf(buf, cap, "%s", msg.c_str());
}

// ============================================================================
// C ABI Functions
// ============================================================================

void* Core_CreateRenderView(char* error, size_t capacity) {
    std::scoped_lock lock{g_session.lifecycle_mutex};
    if (![NSThread isMainThread]) {
        WriteError(error, capacity, "create_render_view must be called on main thread");
        return nullptr;
    }
    @autoreleasepool {
        if (!g_session.render_view) {
            CGRect bounds = [UIScreen mainScreen].bounds;
            const CGFloat scale = [UIScreen mainScreen].nativeScale;
            g_session.render_view = [[AzaharMetalCoreRenderView alloc] initWithFrame:bounds];
            g_session.metal_layer = (CAMetalLayer*)g_session.render_view.layer;
            const uint32_t init_w = static_cast<uint32_t>(std::max(1.0, bounds.size.width * scale));
            const uint32_t init_h = static_cast<uint32_t>(std::max(1.0, bounds.size.height * scale));
            g_session.layer_width.store(init_w, std::memory_order_release);
            g_session.layer_height.store(init_h, std::memory_order_release);
            g_session.layer_portrait.store(init_h >= init_w, std::memory_order_release);
            g_session.render_view.onResize = ^(uint32_t w, uint32_t h, uint8_t isPortrait) {
                g_session.layer_width.store(std::max<uint32_t>(1u, w), std::memory_order_release);
                g_session.layer_height.store(std::max<uint32_t>(1u, h), std::memory_order_release);
                g_session.layer_portrait.store(isPortrait != 0, std::memory_order_release);
                if (auto win = g_session.MainWindowSnapshot()) {
                    win->UpdateSize(w, h, isPortrait != 0);
                    g_session.layout_update_pending.store(true, std::memory_order_release);
                }
            };
        }
        return (__bridge void*)g_session.render_view;
    }
}

void Core_ReleaseRenderView(void) {
    std::scoped_lock lock{g_session.lifecycle_mutex};
    @autoreleasepool {
        if (g_session.render_view) {
            g_session.render_view.onResize = nil;
            [g_session.render_view removeFromSuperview];
            g_session.render_view = nil;
        }
        g_session.metal_layer = nil;
    }
}

void Core_SetExternalLayer(void* ca_metal_layer, uint32_t width, uint32_t height) {
    std::scoped_lock lock{g_session.lifecycle_mutex};
    CAMetalLayer* layer = (__bridge CAMetalLayer*)ca_metal_layer;
    if (!layer) {
        g_session.secondary_window.reset();
        return;
    }
    if (!g_session.secondary_window) {
        g_session.secondary_window =
            std::make_unique<AzaharMetalEmuWindow>(layer, width, height, true);
    } else {
        g_session.secondary_window->UpdateLayer(layer, width, height);
    }
    if (g_session.running.load(std::memory_order_acquire)) {
        // Defer renderer surface reconfiguration onto AzaharMetal.Emu so the main thread never
        // races with active Metal command encoding or calls scheduler.Finish() cross-thread.
        g_session.external_surface_dirty.store(true, std::memory_order_release);
    }
}

void Core_Resize(uint32_t width, uint32_t height, uint8_t is_portrait) {
    g_session.layer_width.store(std::max<uint32_t>(1u, width), std::memory_order_release);
    g_session.layer_height.store(std::max<uint32_t>(1u, height), std::memory_order_release);
    g_session.layer_portrait.store(is_portrait != 0, std::memory_order_release);
    if (auto win = g_session.MainWindowSnapshot()) {
        win->UpdateSize(width, height, is_portrait != 0);
        g_session.layout_update_pending.store(true, std::memory_order_release);
    }
}

int Core_InstallJit(const NeoAzaharMetalJitV1* jit) {
    return MetalJitAllocator::Install(jit);
}

// ============================================================================
// Bidirectional Vulkan/Libretro (RASTATE\x01 / #RZIPv1#) <-> Metal Save States
// ============================================================================

constexpr size_t kRzipHeaderSize = 20;
constexpr uint32_t kRzipMaxChunkSize = 64u * 1024u * 1024u;
constexpr uint64_t kMaxStateFileBytes = 2ull * 1024ull * 1024ull * 1024ull;

uint32_t ReadLE32(const uint8_t* bytes) {
    return static_cast<uint32_t>(bytes[0]) | (static_cast<uint32_t>(bytes[1]) << 8) |
           (static_cast<uint32_t>(bytes[2]) << 16) | (static_cast<uint32_t>(bytes[3]) << 24);
}

uint64_t ReadLE64(const uint8_t* bytes) {
    return static_cast<uint64_t>(ReadLE32(bytes)) |
           (static_cast<uint64_t>(ReadLE32(bytes + 4)) << 32);
}

void WriteLE32(uint8_t* bytes, uint32_t value) {
    bytes[0] = static_cast<uint8_t>(value & 0xFFu);
    bytes[1] = static_cast<uint8_t>((value >> 8) & 0xFFu);
    bytes[2] = static_cast<uint8_t>((value >> 16) & 0xFFu);
    bytes[3] = static_cast<uint8_t>((value >> 24) & 0xFFu);
}

long InflateRzipChunk(const uint8_t* input, uint32_t input_size, uint8_t* output,
                      uint32_t output_size) {
    constexpr int kWindowBits[2] = {MAX_WBITS + 32, -MAX_WBITS};
    for (int wb : kWindowBits) {
        z_stream stream{};
        if (inflateInit2(&stream, wb) != Z_OK) {
            continue;
        }
        stream.next_in = const_cast<Bytef*>(input);
        stream.avail_in = input_size;
        stream.next_out = output;
        stream.avail_out = output_size;
        const int rc = inflate(&stream, Z_FINISH);
        const uLong produced = stream.total_out;
        inflateEnd(&stream);
        if (rc == Z_STREAM_END && produced > 0) {
            return static_cast<long>(produced);
        }
    }
    return -1;
}

bool ExtractCoreStateFromFileData(std::vector<uint8_t>&& raw, std::vector<uint8_t>& core_state,
                                  std::string& err) {
    std::vector<uint8_t> container;
    const uint8_t* data = raw.data();
    size_t length = raw.size();

    if (length >= kRzipHeaderSize && std::memcmp(data, "#RZIPv", 6) == 0 && data[7] == '#') {
        if (data[6] == 2) {
            err = "Format RZIP/ZSTD non pris en charge";
            return false;
        }
        if (data[6] != 1) {
            err = "Version RZIP inconnue";
            return false;
        }
        const uint32_t chunk_size = ReadLE32(data + 8);
        const uint64_t total_size = ReadLE64(data + 12);
        if (chunk_size == 0 || chunk_size > kRzipMaxChunkSize || total_size == 0 ||
            total_size > kMaxStateFileBytes) {
            err = "En-tête RZIP invalide";
            return false;
        }
        container.reserve(static_cast<size_t>(total_size));
        std::vector<uint8_t> chunk(chunk_size);
        size_t offset = kRzipHeaderSize;
        while (container.size() < total_size) {
            if (offset + 4 > length) {
                err = "Flux RZIP tronqué (bloc manquant)";
                return false;
            }
            const uint32_t comp_size = ReadLE32(data + offset);
            offset += 4;
            if (comp_size == 0 || comp_size > chunk_size * 2u || comp_size > length - offset) {
                err = "Taille de bloc RZIP invalide";
                return false;
            }
            const long produced =
                InflateRzipChunk(data + offset, comp_size, chunk.data(), chunk_size);
            if (produced < 0) {
                err = "Décompression RZIP échouée";
                return false;
            }
            const uint64_t remaining = total_size - container.size();
            const size_t copy_bytes =
                static_cast<size_t>(std::min<uint64_t>(static_cast<uint64_t>(produced), remaining));
            container.insert(container.end(), chunk.begin(), chunk.begin() + copy_bytes);
            offset += comp_size;
        }
        raw.clear();
        raw.shrink_to_fit();
        data = container.data();
        length = container.size();
    }

    if (length >= 8 && std::memcmp(data, "RASTATE", 7) == 0) {
        size_t offset = 8;
        while (offset + 8 <= length) {
            const uint8_t* block_id = data + offset;
            const uint32_t block_size = ReadLE32(data + offset + 4);
            offset += 8;
            if (std::memcmp(block_id, "END ", 4) == 0) {
                break;
            }
            if (block_size > length - offset) {
                err = "Bloc RASTATE tronqué";
                return false;
            }
            if (std::memcmp(block_id, "MEM ", 4) == 0) {
                core_state.assign(data + offset, data + offset + block_size);
                return true;
            }
            const size_t aligned = (static_cast<size_t>(block_size) + 7u) & ~size_t{7u};
            offset += std::min(aligned, length - offset);
        }
        err = "Bloc MEM absent du conteneur RASTATE";
        return false;
    }

    if (!container.empty()) {
        core_state = std::move(container);
    } else {
        core_state = std::move(raw);
    }
    return true;
}

std::vector<uint8_t> WrapCoreStateContainer(const std::vector<u8>& state) {
    const size_t aligned = (state.size() + 7u) & ~size_t{7u};
    std::vector<uint8_t> container(8 + 8 + aligned + 8, 0);
    uint8_t* bytes = container.data();
    std::memcpy(bytes, "RASTATE", 7);
    bytes[7] = 1;
    std::memcpy(bytes + 8, "MEM ", 4);
    WriteLE32(bytes + 12, static_cast<uint32_t>(state.size()));
    if (!state.empty()) {
        std::memcpy(bytes + 16, state.data(), state.size());
    }
    std::memcpy(bytes + 16 + aligned, "END ", 4);
    WriteLE32(bytes + 20 + aligned, 0);
    return container;
}

std::string NativeCstPathForSlot(uint64_t program_id, uint32_t slot) {
    std::string dir = FileUtil::GetUserPath(FileUtil::UserPath::StatesDir);
    if (!dir.empty() && dir.back() != '/') {
        dir.push_back('/');
    }
    char name[48] = {0};
    std::snprintf(name, sizeof(name), "%016llX.%02u.cst",
                  static_cast<unsigned long long>(program_id), slot);
    return dir + name;
}

std::string ResolvePrimarySaveStatePath(uint32_t slot, uint64_t program_id) {
    if (!g_session.states_dir.empty() && !g_session.rom_stem.empty()) {
        const std::string ext = (slot == 0) ? ".state" : (".state" + std::to_string(slot));
        return (std::filesystem::path(g_session.states_dir) / (g_session.rom_stem + ext)).string();
    }
    return NativeCstPathForSlot(program_id, slot);
}

std::string ResolveLoadSaveStatePath(uint32_t slot, uint64_t program_id) {
    std::error_code ec;
    const std::string primary = ResolvePrimarySaveStatePath(slot, program_id);
    if (!primary.empty() && std::filesystem::is_regular_file(primary, ec)) {
        return primary;
    }
    if (slot == 0 && !g_session.states_dir.empty() && !g_session.rom_stem.empty()) {
        const std::string alt0 =
            (std::filesystem::path(g_session.states_dir) / (g_session.rom_stem + ".state0")).string();
        if (std::filesystem::is_regular_file(alt0, ec)) {
            return alt0;
        }
    }
    const std::string cst = NativeCstPathForSlot(program_id, slot);
    if (!cst.empty() && std::filesystem::is_regular_file(cst, ec)) {
        return cst;
    }
    return {};
}

bool ValidateCSTHeaderQuick(const std::vector<uint8_t>& core_state, uint64_t expected_program_id,
                            std::string& err) {
    constexpr std::array<uint8_t, 4> kMagic{{'C', 'S', 'T', 0x1B}};
    if (core_state.size() < 256) {
        err = "Fichier d'état trop petit";
        return false;
    }
    if (std::memcmp(core_state.data(), kMagic.data(), kMagic.size()) != 0) {
        err = "Format d'état Azahar invalide";
        return false;
    }
    const uint64_t state_program_id = ReadLE64(core_state.data() + 4);
    if (expected_program_id != 0 && state_program_id != expected_program_id) {
        err = "Cet état appartient à un autre jeu 3DS";
        return false;
    }
    return true;
}

bool DrainAsyncOperations(Core::System& system, std::string& err) {
    if (!system.KernelRunning() || !system.Kernel().AreAsyncOperationsPending()) {
        return true;
    }
    const auto start = std::chrono::steady_clock::now();
    while (system.Kernel().AreAsyncOperationsPending()) {
        if (g_session.stop_requested.load(std::memory_order_acquire)) {
            err = "Session interrompue";
            return false;
        }
        if (std::chrono::steady_clock::now() - start > std::chrono::seconds(3)) {
            err = "Délai dépassé sur les opérations système";
            return false;
        }
        const auto st = system.RunLoop();
        if (st != Core::System::ResultStatus::Success) {
            err = "Exécution système interrompue";
            return false;
        }
    }
    return true;
}

void ApplySystemLanguageLocked(Core::System& system, const char* context_tag) {
    auto cfg_mod = Service::CFG::GetModule(system);
    if (!cfg_mod) {
        return;
    }
    const int before_lang = static_cast<int>(cfg_mod->GetSystemLanguage());
    const int32_t req_lang = g_session.requested_language;
    const int32_t region = g_session.requested_region;
    const bool region_allows_lang = (region == -1 || region == 1 || region == 2 || region == 3);
    if (req_lang >= 0 && req_lang <= 11 && region_allows_lang) {
        if (before_lang != req_lang || !g_session.nand_config_existed_before_load) {
            cfg_mod->SetSystemLanguage(static_cast<Service::CFG::SystemLanguage>(req_lang));
            cfg_mod->UpdateConfigNANDSavegame();
        }
    }
    const int effective_lang = static_cast<int>(cfg_mod->GetSystemLanguage());
    g_session.AppendSessionLog(
        "rb-metal-boot",
        std::string("lang ctx=") + (context_tag ? context_tag : "unknown") +
            " nand_existed=" + (g_session.nand_config_existed_before_load ? "1" : "0") +
            " req_lang=" + std::to_string(req_lang) + " req_region=" + std::to_string(region) +
            " before_lang=" + std::to_string(before_lang) +
            " effective_lang=" + std::to_string(effective_lang));
}

void ReconfigureMetalRendererLocked(Core::System& system, uint64_t program_id) {
    const bool n3ds_now = (system.GetNumCores() >= 4u);
    const bool dyn_ok =
        Settings::values.use_cpu_jit.GetValue() && MetalJitAllocator::CpuBlocksLive() > 0;
    const bool fi_ok = !dyn_ok && Settings::values.use_fastinterp.GetValue();
    const bool sh_ok = g_session.shader_jit_active.load(std::memory_order_acquire);
    const bool acc_mul = g_session.shaders_accurate_mul.load(std::memory_order_acquire);
    g_session.is_new_3ds.store(n3ds_now, std::memory_order_release);
    g_session.dynarmic_active.store(dyn_ok, std::memory_order_release);
    g_session.fastinterp_active.store(fi_ok, std::memory_order_release);

    std::string log_str;
    {
        std::scoped_lock lk{g_session.log_file_mutex};
        log_str = g_session.log_path;
    }
    if (program_id != 0) {
        system.GPU().ApplyPerProgramSettings(program_id);
    }
    if (auto* renderer = g_session.ActiveMetalRenderer()) {
        if (!g_session.cache_dir.empty()) {
            renderer->SetShaderCacheDirectory(g_session.cache_dir + "/shaders");
        }
        renderer->SetMemorylessDepthEnabled(g_session.memoryless_depth);
        renderer->SetBicubicPresentation(g_session.bicubic_present);
        g_session.metalfx_spatial_dirty.store(false, std::memory_order_release);
        renderer->SetMetalFXSpatialEnabled(g_session.metalfx_spatial.load(std::memory_order_acquire));
        g_session.fi_dirty.store(false, std::memory_order_release);
        renderer->SetFrameInterpolation(g_session.fi_mode.load(std::memory_order_acquire),
                                        g_session.fi_target_hz.load(std::memory_order_acquire),
                                        g_session.max_display_hz.load(std::memory_order_acquire));
        renderer->ConfigureLiveDebug(log_str,
                                     g_session.active_scale.load(std::memory_order_acquire),
                                     dyn_ok, fi_ok, sh_ok, n3ds_now, acc_mul);
        std::atomic_bool stop_load{false};
        renderer->Rasterizer()->LoadDefaultDiskResources(stop_load, {});
    }
    if (auto win = g_session.MainWindowSnapshot()) {
        win->ForceNotifyLayout();
    }
}

void ExecutePendingStateOp(Core::System& system) {
    CoreSession::StateOpKind op = CoreSession::StateOpKind::None;
    uint32_t slot = 0;
    {
        std::scoped_lock lk{g_session.state_op_mutex};
        if (g_session.pending_state_op == CoreSession::StateOpKind::None) {
            g_session.state_op_pending.store(false, std::memory_order_release);
            return;
        }
        op = g_session.pending_state_op;
        slot = g_session.pending_state_slot;
    }

    bool ok = false;
    std::string err;

    @autoreleasepool {
        u64 program_id = 0;
        system.GetAppLoader().ReadProgramId(program_id);

        if (op == CoreSession::StateOpKind::Save) {
            if (system.GetAppLoader().SupportsSaveStates() &&
                DrainAsyncOperations(system, err)) {
                try {
                    const std::string out_path = ResolvePrimarySaveStatePath(slot, program_id);
                    const std::filesystem::path fs_path(out_path);
                    std::error_code ec;
                    if (!fs_path.parent_path().empty()) {
                        std::filesystem::create_directories(fs_path.parent_path(), ec);
                    }
                    std::vector<u8> payload = system.SaveStateBuffer();
                    std::vector<uint8_t> container = WrapCoreStateContainer(payload);
                    payload.clear();
                    payload.shrink_to_fit();

                    const std::string tmp_path = out_path + ".tmp";
                    {
                        std::ofstream out(tmp_path, std::ios::binary | std::ios::trunc);
                        if (!out.is_open()) {
                            err = "Impossible d'ouvrir le fichier d'état en écriture";
                        } else {
                            out.write(reinterpret_cast<const char*>(container.data()),
                                      static_cast<std::streamsize>(container.size()));
                            out.flush();
                            if (!out.good()) {
                                err = "Échec d'écriture de l'état";
                            }
                        }
                    }
                    if (err.empty()) {
                        std::filesystem::rename(tmp_path, fs_path, ec);
                        if (ec) {
                            err = "Impossible de finaliser l'état : " + ec.message();
                            std::filesystem::remove(tmp_path, ec);
                        } else {
                            ok = true;
                            g_session.AppendSessionLog(
                                "rb-metal-state",
                                "save ok slot=" + std::to_string(slot) +
                                    " bytes=" + std::to_string(container.size()) +
                                    " path=" + out_path);
                        }
                    }
                } catch (const std::exception& e) {
                    err = std::string("Erreur sauvegarde : ") + e.what();
                } catch (...) {
                    err = "Erreur inconnue pendant la sauvegarde";
                }
            } else if (err.empty()) {
                err = "Ce jeu ne prend pas en charge les sauvegardes d'état";
            }
            if (!ok) {
                g_session.AppendSessionLog(
                    "rb-metal-state", "save fail slot=" + std::to_string(slot) + " err=" + err);
            }
        } else if (op == CoreSession::StateOpKind::Load) {
            const std::string in_path = ResolveLoadSaveStatePath(slot, program_id);
            if (in_path.empty()) {
                err = (slot == 0)
                          ? "Aucune sauvegarde rapide trouvée"
                          : ("Aucun état dans l'emplacement " + std::to_string(slot));
            } else {
                std::vector<uint8_t> raw;
                {
                    std::ifstream in(in_path, std::ios::binary | std::ios::ate);
                    if (!in.is_open()) {
                        err = "Impossible d'ouvrir le fichier d'état";
                    } else {
                        const auto size = in.tellg();
                        if (size <= 0 || static_cast<uint64_t>(size) > kMaxStateFileBytes) {
                            err = "Taille du fichier d'état invalide";
                        } else {
                            raw.resize(static_cast<size_t>(size));
                            in.seekg(0, std::ios::beg);
                            if (!in.read(reinterpret_cast<char*>(raw.data()),
                                         static_cast<std::streamsize>(raw.size()))) {
                                err = "Lecture du fichier d'état échouée";
                                raw.clear();
                            }
                        }
                    }
                }

                std::vector<uint8_t> core_state;
                if (err.empty() && ExtractCoreStateFromFileData(std::move(raw), core_state, err) &&
                    ValidateCSTHeaderQuick(core_state, program_id, err) &&
                    DrainAsyncOperations(system, err)) {
                    if (auto* renderer = g_session.ActiveMetalRenderer()) {
                        renderer->SavePipelineCache();
                    }
                    std::unique_lock rlk{g_session.renderer_mutex};
                    g_session.renderer_ready.store(false, std::memory_order_release);

                    const u64 prev_cache = Settings::values.dynarmic_code_cache_size;
                    if (Settings::values.use_cpu_jit.GetValue()) {
                        const size_t max_4c = MetalJitAllocator::MaxAppCodeCacheForCores(4u);
                        if (max_4c >= 8u * MetalJitAllocator::kMiB) {
                            Settings::values.dynarmic_code_cache_size =
                                std::min<u64>(prev_cache, static_cast<u64>(max_4c));
                        }
                    }

                    bool load_ok = false;
                    try {
                        load_ok = system.LoadStateBuffer(
                            std::span<const u8>{core_state.data(), core_state.size()});
                    } catch (const std::exception& e) {
                        err = std::string("Erreur chargement : ") + e.what();
                    } catch (...) {
                        err = "Erreur inconnue pendant le chargement";
                    }

                    Settings::values.dynarmic_code_cache_size = prev_cache;
                    ReconfigureMetalRendererLocked(system, program_id);
                    g_session.renderer_ready.store(g_session.ActiveMetalRenderer() != nullptr,
                                                   std::memory_order_release);
                    if (load_ok) {
                        ok = true;
                        g_session.AppendSessionLog(
                            "rb-metal-state",
                            "load ok slot=" + std::to_string(slot) +
                                " cores=" + std::to_string(system.GetNumCores()) +
                                " path=" + in_path);
                    } else if (err.empty()) {
                        err = "État incompatible ou corrompu";
                    }
                }
            }
            if (!ok) {
                g_session.AppendSessionLog(
                    "rb-metal-state", "load fail slot=" + std::to_string(slot) + " err=" + err);
            }
        }
    }

    {
        std::scoped_lock lk{g_session.state_op_mutex};
        g_session.pending_state_op = CoreSession::StateOpKind::None;
        g_session.state_op_pending.store(false, std::memory_order_release);
        g_session.state_op_ok = ok;
        g_session.state_op_error = std::move(err);
        g_session.state_op_done = true;
    }
    g_session.state_op_cv.notify_all();
}

bool ReloadActiveCheatsLocked(Core::System& system, const char* reason, std::string& err) {
    try {
        u64 title_id = g_session.active_program_id;
        if (title_id == 0 && system.IsPoweredOn()) {
            system.GetAppLoader().ReadProgramId(title_id);
            g_session.active_program_id = title_id;
        }
        auto& ce = system.CheatEngine();
        while (!ce.GetCheats().empty()) {
            ce.RemoveCheat(ce.GetCheats().size() - 1);
        }
        if (title_id == 0) {
            g_session.AppendSessionLog(
                "rb-metal-cheats",
                std::string("reload reason=") + (reason ? reason : "unknown") +
                    " title=0000000000000000 total=0 enabled=0");
            return true;
        }
        std::string cheat_dir = FileUtil::GetUserPath(FileUtil::UserPath::CheatsDir);
        if (!cheat_dir.empty() && cheat_dir.back() != '/') {
            cheat_dir.push_back('/');
        }
        char raw_name[32] = {0};
        std::snprintf(raw_name, sizeof(raw_name), "%016llX.txt",
                      static_cast<unsigned long long>(title_id));
        std::string filepath = cheat_dir + raw_name;
        const u32 cat = static_cast<u32>(title_id >> 32);
        if (!FileUtil::Exists(filepath) && (cat == 0x0004000Eu || cat == 0x0004008Cu)) {
            const u64 app_tid = (0x00040000ULL << 32) | (title_id & 0xFFFFFFFFULL);
            char app_name[32] = {0};
            std::snprintf(app_name, sizeof(app_name), "%016llX.txt",
                          static_cast<unsigned long long>(app_tid));
            const std::string app_path = cheat_dir + app_name;
            if (FileUtil::Exists(app_path)) {
                filepath = app_path;
            }
        }
        auto loaded = Cheats::GatewayCheat::LoadFile(filepath);
        size_t enabled_count = 0;
        for (auto& cheat : loaded) {
            if (!cheat) continue;
            if (cheat->IsEnabled()) {
                ++enabled_count;
            }
            ce.AddCheat(std::move(cheat));
        }
        const size_t total_count = ce.GetCheats().size();
        char buf[160] = {0};
        std::snprintf(buf, sizeof(buf),
                      "reload reason=%s title=%016llX total=%zu enabled=%zu",
                      reason ? reason : "unknown",
                      static_cast<unsigned long long>(title_id), total_count, enabled_count);
        g_session.AppendSessionLog("rb-metal-cheats", buf);
        return true;
    } catch (const std::exception& e) {
        err = std::string("Erreur rechargement cheats : ") + e.what();
        g_session.AppendSessionLog("rb-metal-cheats", "reload error: " + err);
        return false;
    } catch (...) {
        err = "Erreur inconnue pendant le rechargement des cheats";
        g_session.AppendSessionLog("rb-metal-cheats", "reload unknown error");
        return false;
    }
}

void ExecutePendingCheatsReload(Core::System& system) {
    uint64_t target_seq = 0;
    {
        std::scoped_lock lk{g_session.cheats_reload_mutex};
        if (g_session.cheats_reload_completed_seq >= g_session.cheats_reload_requested_seq) {
            g_session.cheats_reload_pending.store(false, std::memory_order_release);
            return;
        }
        target_seq = g_session.cheats_reload_requested_seq;
        g_session.cheats_reload_pending.store(false, std::memory_order_release);
    }

    std::string err;
    const bool ok = ReloadActiveCheatsLocked(system, "live", err);

    {
        std::scoped_lock lk{g_session.cheats_reload_mutex};
        g_session.cheats_reload_completed_seq = target_seq;
        g_session.cheats_reload_ok = ok;
        g_session.cheats_reload_error = std::move(err);
        if (g_session.cheats_reload_requested_seq > target_seq) {
            g_session.cheats_reload_pending.store(true, std::memory_order_release);
        }
    }
    g_session.cheats_reload_cv.notify_all();
}

bool ExecutePendingReset(Core::System& system) {
    if (!g_session.reset_pending.exchange(false, std::memory_order_acq_rel)) {
        return true;
    }
    if (auto* renderer = g_session.ActiveMetalRenderer()) {
        renderer->SavePipelineCache();
    }
    bool reset_ok = false;
    std::string reset_err;
    {
        std::unique_lock rlk{g_session.renderer_mutex};
        g_session.renderer_ready.store(false, std::memory_order_release);
        try {
            system.Reset();
            reset_ok = system.IsPoweredOn();
            if (reset_ok) {
                u64 pid = g_session.active_program_id;
                system.GetAppLoader().ReadProgramId(pid);
                g_session.active_program_id = pid;
                system.GPU().ApplyPerProgramSettings(pid);
                ApplySystemLanguageLocked(system, "reset");
                std::string cheat_err;
                ReloadActiveCheatsLocked(system, "reset", cheat_err);
                ReconfigureMetalRendererLocked(system, pid);
                g_session.renderer_ready.store(g_session.ActiveMetalRenderer() != nullptr,
                                               std::memory_order_release);
            } else {
                reset_err = "system.Reset left system powered off";
            }
        } catch (const std::exception& e) {
            reset_err = std::string("system.Reset exception: ") + e.what();
        } catch (...) {
            reset_err = "system.Reset unknown exception";
        }
    }
    if (reset_ok) {
        g_session.AppendSessionLog("rb-metal-emu", "lifecycle=reset_done");
        return true;
    }
    if (reset_err.empty()) {
        reset_err = "system.Reset failed";
    }
    g_session.AppendSessionLog("rb-metal-emu", reset_err);
    g_session.EmitEvent("error", reset_err.c_str());
    return false;
}

void* AzaharMetalEmuThreadEntry(void* arg) {
    auto& system = *static_cast<Core::System*>(arg);
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    pthread_setname_np("AzaharMetal.Emu");
    system.RegisterCoreLoopThreadId();
    {
        std::scoped_lock plock{g_session.pause_mutex};
        g_session.emu_thread_id = std::this_thread::get_id();
    }

    auto log_emu = [&](const std::string& line) {
        g_session.AppendSessionLog("rb-metal-emu", line);
    };

    std::string exit_reason = "stop_requested";
    @try {
        try {
            std::atomic_bool stop_load{false};
            system.GPU().Renderer().Rasterizer()->LoadDefaultDiskResources(stop_load, {});

            while (!g_session.stop_requested.load(std::memory_order_acquire)) {
                if (g_session.paused.load(std::memory_order_acquire)) {
                    if (auto* renderer = g_session.ActiveMetalRenderer()) {
                        renderer->OnEnterPause();
                    }
                    while (g_session.paused.load(std::memory_order_acquire) &&
                           !g_session.stop_requested.load(std::memory_order_acquire)) {
                        std::unique_lock plock{g_session.pause_mutex};
                        g_session.emu_paused_ack.store(true, std::memory_order_release);
                        g_session.pause_cv.notify_all();
                        g_session.pause_cv.wait(plock, [] {
                            return !g_session.paused.load(std::memory_order_acquire) ||
                                   g_session.stop_requested.load(std::memory_order_acquire) ||
                                   g_session.state_op_pending.load(std::memory_order_acquire) ||
                                   g_session.reset_pending.load(std::memory_order_acquire) ||
                                   g_session.cheats_reload_pending.load(std::memory_order_acquire) ||
                                   g_session.custom_textures_dirty.load(std::memory_order_acquire);
                        });
                        g_session.emu_paused_ack.store(false, std::memory_order_release);
                        plock.unlock();
                        if (g_session.stop_requested.load(std::memory_order_acquire)) {
                            break;
                        }
                        if (g_session.cheats_reload_pending.load(std::memory_order_acquire)) {
                            ExecutePendingCheatsReload(system);
                            continue;
                        }
                        if (g_session.custom_textures_dirty.exchange(false, std::memory_order_acq_rel)) {
                            const bool en = g_session.custom_textures.load(std::memory_order_acquire);
                            Settings::values.custom_textures.SetValue(en);
                            if (en && system.IsPoweredOn()) {
                                system.CustomTexManager().FindCustomTextures();
                            }
                            continue;
                        }
                        break;
                    }
                    if (!g_session.stop_requested.load(std::memory_order_acquire)) {
                        if (auto* renderer = g_session.ActiveMetalRenderer()) {
                            renderer->OnLeavePause();
                        }
                        if (g_session.cheats_reload_pending.load(std::memory_order_acquire)) {
                            ExecutePendingCheatsReload(system);
                        }
                        if (g_session.state_op_pending.load(std::memory_order_acquire)) {
                            ExecutePendingStateOp(system);
                        }
                        if (g_session.reset_pending.load(std::memory_order_acquire)) {
                            if (!ExecutePendingReset(system)) {
                                exit_reason = "reset_failed";
                                break;
                            }
                        }
                    }
                    continue;
                }

                if (g_session.cheats_reload_pending.load(std::memory_order_acquire)) {
                    ExecutePendingCheatsReload(system);
                }
                if (g_session.state_op_pending.load(std::memory_order_acquire)) {
                    ExecutePendingStateOp(system);
                }
                if (g_session.reset_pending.load(std::memory_order_acquire)) {
                    if (!ExecutePendingReset(system)) {
                        exit_reason = "reset_failed";
                        break;
                    }
                }

                // Consume main-thread layout, memory warning & external display requests strictly
                // on AzaharMetal.Emu between frames (never while an encoder/res_cache draw runs).
                if (g_session.layout_update_pending.load(std::memory_order_acquire)) [[unlikely]] {
                    g_session.layout_update_pending.store(false, std::memory_order_release);
                    if (auto win = g_session.MainWindowSnapshot()) {
                        win->ApplyPendingLayout();
                    }
                }
                if (g_session.memory_warning_pending.load(std::memory_order_acquire)) [[unlikely]] {
                    if (g_session.memory_warning_pending.exchange(false, std::memory_order_acq_rel)) {
                        if (auto* renderer = g_session.ActiveMetalRenderer()) {
                            renderer->HandleMemoryWarning();
                        }
                    }
                }
                if (g_session.external_surface_dirty.load(std::memory_order_acquire)) [[unlikely]] {
                    if (g_session.external_surface_dirty.exchange(false, std::memory_order_acq_rel)) {
                        if (auto* renderer = g_session.ActiveMetalRenderer()) {
                            renderer->NotifySurfaceChanged(true);
                        }
                    }
                }
                if (g_session.metalfx_spatial_dirty.load(std::memory_order_acquire)) [[unlikely]] {
                    if (g_session.metalfx_spatial_dirty.exchange(false, std::memory_order_acq_rel)) {
                        if (auto* renderer = g_session.ActiveMetalRenderer()) {
                            renderer->SetMetalFXSpatialEnabled(
                                g_session.metalfx_spatial.load(std::memory_order_acquire));
                        }
                    }
                }
                if (g_session.fi_dirty.load(std::memory_order_acquire)) [[unlikely]] {
                    if (g_session.fi_dirty.exchange(false, std::memory_order_acq_rel)) {
                        if (auto* renderer = g_session.ActiveMetalRenderer()) {
                            renderer->SetFrameInterpolation(
                                g_session.fi_mode.load(std::memory_order_acquire),
                                g_session.fi_target_hz.load(std::memory_order_acquire),
                                g_session.max_display_hz.load(std::memory_order_acquire));
                        }
                    }
                }
                if (g_session.custom_textures_dirty.load(std::memory_order_acquire)) [[unlikely]] {
                    if (g_session.custom_textures_dirty.exchange(false, std::memory_order_acq_rel)) {
                        const bool en = g_session.custom_textures.load(std::memory_order_acquire);
                        Settings::values.custom_textures.SetValue(en);
                        if (en && system.IsPoweredOn()) {
                            system.CustomTexManager().FindCustomTextures();
                        }
                    }
                }

                Core::System::ResultStatus status = Core::System::ResultStatus::Success;
                @autoreleasepool {
                    for (uint32_t slice = 0; slice < 64u; ++slice) {
                        status = system.RunLoop();
                        if (!g_session.first_frame_sent.load(std::memory_order_relaxed)) [[unlikely]] {
                            if (system.GPU().Renderer().GetCurrentFrame() > 0) {
                                if (!g_session.first_frame_sent.exchange(true,
                                                                         std::memory_order_acq_rel)) {
                                    log_emu("firstFrame rendered cpu_blocks=" +
                                            std::to_string(MetalJitAllocator::CpuBlocksLive()) +
                                            " cpu_flushes=" +
                                            std::to_string(MetalJitAllocator::CpuFlushes()) +
                                            " shader_blocks=" +
                                            std::to_string(
                                                MetalJitAllocator::ShaderBlocksAllocated()) +
                                            " shader_flushes=" +
                                            std::to_string(MetalJitAllocator::ShaderFlushes()));
                                    g_session.EmitEvent("firstFrame", "metal-native");
                                }
                            }
                            break;
                        }
                        if (status != Core::System::ResultStatus::Success ||
                            g_session.stop_requested.load(std::memory_order_acquire) ||
                            g_session.paused.load(std::memory_order_acquire) ||
                            g_session.state_op_pending.load(std::memory_order_acquire) ||
                            g_session.reset_pending.load(std::memory_order_acquire) ||
                            g_session.cheats_reload_pending.load(std::memory_order_acquire) ||
                            g_session.layout_update_pending.load(std::memory_order_acquire) ||
                            g_session.memory_warning_pending.load(std::memory_order_acquire) ||
                            g_session.external_surface_dirty.load(std::memory_order_acquire)) {
                            break;
                        }
                    }
                }

                if (status == Core::System::ResultStatus::ShutdownRequested) {
                    exit_reason = "shutdown_requested";
                    break;
                }
                if (status != Core::System::ResultStatus::Success) {
                    exit_reason =
                        "runloop_error_" + std::to_string(static_cast<uint32_t>(status));
                    const std::string msg =
                        "RunLoop error " + std::to_string(static_cast<uint32_t>(status));
                    log_emu(msg);
                    g_session.EmitEvent("error", msg.c_str());
                    break;
                }
            }
        } catch (const std::exception& e) {
            exit_reason = "exception";
            const std::string msg = std::string("emu_thread exception: ") + e.what();
            log_emu(msg);
            g_session.EmitEvent("error", msg.c_str());
        } catch (...) {
            exit_reason = "unknown_exception";
            log_emu("emu_thread unknown exception");
            g_session.EmitEvent("error", "emu_thread unknown exception");
        }
    } @catch (NSException* ex) {
        exit_reason = "nsexception";
        const std::string msg =
            std::string("emu_thread NSException ") +
            (ex.name ? ex.name.UTF8String : "unknown") + ": " +
            (ex.reason ? ex.reason.UTF8String : "unknown");
        log_emu(msg);
        g_session.EmitEvent("error", msg.c_str());
    }

    log_emu("lifecycle=loop_exit reason=" + exit_reason);
    {
        std::unique_lock rlk{g_session.renderer_mutex};
        g_session.renderer_ready.store(false, std::memory_order_release);
        system.Shutdown();
    }
    {
        std::scoped_lock plock{g_session.pause_mutex};
        g_session.running.store(false, std::memory_order_release);
        g_session.emu_paused_ack.store(false, std::memory_order_release);
        g_session.emu_thread_id = std::thread::id{};
    }
    g_session.pause_cv.notify_all();
    g_session.cheats_reload_cv.notify_all();
    log_emu("lifecycle=stopped clean=1");
    g_session.EmitEvent("stopped", "clean");
    return nullptr;
}

int Core_Boot(const char* rom_path, const NeoAzaharMetalConfig* cfg, char* error,
              size_t capacity) {
    const size_t min_cfg_size =
        offsetof(NeoAzaharMetalConfig, context) + sizeof(cfg->context);
    if (!rom_path || rom_path[0] == '\0' || !cfg || cfg->size < min_cfg_size) {
        WriteError(error, capacity, "invalid boot arguments");
        return -1;
    }

    std::scoped_lock lock{g_session.lifecycle_mutex};
    if (g_session.running.load(std::memory_order_acquire)) {
        WriteError(error, capacity, "AzaharMetalCore is already running");
        return -2;
    }
    if (!g_session.render_view) {
        WriteError(error, capacity, "render view not created before boot");
        return -3;
    }

    {
        std::scoped_lock elk{g_session.event_mutex};
        g_session.transaction = cfg->transaction;
        g_session.event_cb = cfg->event;
        g_session.event_ctx = cfg->context;
    }
    g_session.states_dir = cfg->states_dir ? cfg->states_dir : "";
    g_session.rom_stem = std::filesystem::path(rom_path).stem().string();
    g_session.cache_dir = cfg->cache_dir ? cfg->cache_dir : "";
    g_session.memoryless_depth = (cfg->memoryless_depth != 0);
    g_session.bicubic_present = (cfg->bicubic_present != 0);
    const bool has_mfx_cfg =
        cfg->size >= offsetof(NeoAzaharMetalConfig, metalfx_spatial) + sizeof(cfg->metalfx_spatial);
    const bool has_fi_cfg =
        cfg->size >= offsetof(NeoAzaharMetalConfig, max_display_hz) + sizeof(cfg->max_display_hz);
    g_session.metalfx_spatial.store(has_mfx_cfg ? (cfg->metalfx_spatial != 0) : true,
                                    std::memory_order_release);
    g_session.metalfx_spatial_dirty.store(false, std::memory_order_release);
    g_session.fi_mode.store(has_fi_cfg ? ((cfg->frame_interp_mode != 0) ? 1u : 0u) : 0u,
                            std::memory_order_release);
    g_session.fi_target_hz.store(
        (has_fi_cfg && cfg->frame_interp_target_hz >= 100u) ? 120u : (has_fi_cfg ? 60u : 120u),
        std::memory_order_release);
    g_session.max_display_hz.store(
        (has_fi_cfg && cfg->max_display_hz >= 60u) ? cfg->max_display_hz : 60u,
        std::memory_order_release);
    g_session.fi_dirty.store(false, std::memory_order_release);
    {
        std::scoped_lock slk{g_session.state_op_mutex};
        g_session.pending_state_op = CoreSession::StateOpKind::None;
        g_session.pending_state_slot = 0;
        g_session.state_op_done = false;
        g_session.state_op_ok = false;
        g_session.state_op_error.clear();
        g_session.state_op_pending.store(false, std::memory_order_release);
    }
    {
        std::scoped_lock clk{g_session.cheats_reload_mutex};
        g_session.cheats_reload_requested_seq = 0;
        g_session.cheats_reload_completed_seq = 0;
        g_session.cheats_reload_ok = true;
        g_session.cheats_reload_error.clear();
        g_session.cheats_reload_pending.store(false, std::memory_order_release);
    }
    g_session.stop_requested.store(false, std::memory_order_release);
    g_session.paused.store(false, std::memory_order_release);
    g_session.emu_paused_ack.store(false, std::memory_order_release);
    g_session.memory_warning_pending.store(false, std::memory_order_release);
    g_session.external_surface_dirty.store(false, std::memory_order_release);
    g_session.layout_update_pending.store(false, std::memory_order_release);
    g_session.first_frame_sent.store(false, std::memory_order_release);
    g_session.reset_pending.store(false, std::memory_order_release);
    g_session.dynarmic_active.store(false, std::memory_order_release);
    g_session.fastinterp_active.store(false, std::memory_order_release);
    g_session.shader_jit_active.store(false, std::memory_order_release);

    // Ensure shared 3DS user root (sdmc/nand/sysdata/cheats/load) matches RewindBox's canonical 3DS path
    g_session.nand_config_existed_before_load = false;
    if (cfg->user_dir && cfg->user_dir[0] != '\0') {
        std::string udir(cfg->user_dir);
        if (udir.back() != '/') udir.push_back('/');
        std::error_code ec;
        std::filesystem::create_directories(udir, ec);
        FileUtil::SetUserPath(udir);
        auto ensure_user_subdir = [&](FileUtil::UserPath key, const char* sub) {
            const std::string p = udir + sub + "/";
            std::filesystem::create_directories(p, ec);
            FileUtil::UpdateUserPath(key, p);
        };
        std::filesystem::create_directories(udir, ec);
        FileUtil::UpdateUserPath(FileUtil::UserPath::UserDir, udir);
        ensure_user_subdir(FileUtil::UserPath::ConfigDir, "config");
        ensure_user_subdir(FileUtil::UserPath::CacheDir, "cache");
        ensure_user_subdir(FileUtil::UserPath::SDMCDir, "sdmc");
        ensure_user_subdir(FileUtil::UserPath::NANDDir, "nand");
        ensure_user_subdir(FileUtil::UserPath::SysDataDir, "sysdata");
        ensure_user_subdir(FileUtil::UserPath::CheatsDir, "cheats");
        ensure_user_subdir(FileUtil::UserPath::LoadDir, "load");
        ensure_user_subdir(FileUtil::UserPath::StatesDir, "states");
        const std::string nand_cfg_path =
            udir + "nand/data/00000000000000000000000000000000/sysdata/00010017/00000000/config";
        g_session.nand_config_existed_before_load =
            std::filesystem::is_regular_file(nand_cfg_path, ec);
    }

    const std::string log_str = cfg->log_path ? cfg->log_path : "";
    {
        std::scoped_lock lk{g_session.log_file_mutex};
        g_session.log_path = log_str;
    }
    OpenCrashLogFd(log_str);
    InstallCrashHandlersOnce();
    auto append_log = [&](const char* tag, const std::string& line) {
        g_session.AppendSessionLog(tag, line);
    };
    auto append_boot_log = [&](const std::string& line) { append_log("rb-metal-boot", line); };

    const bool has_ext = (cfg->size >= sizeof(NeoAzaharMetalConfig));
    const int32_t region_value = has_ext ? cfg->region_value : -1;
    const uint32_t cpu_clock_pct =
        (has_ext && cfg->cpu_clock_pct >= 5 && cfg->cpu_clock_pct <= 400) ? cfg->cpu_clock_pct
                                                                          : 100u;
    const bool shaders_accurate_mul = has_ext ? (cfg->shaders_accurate_mul != 0) : true;
    const bool custom_textures = has_ext ? (cfg->custom_textures != 0) : true;
    g_session.custom_textures.store(custom_textures, std::memory_order_release);
    g_session.custom_textures_dirty.store(false, std::memory_order_release);

    const bool is_new_3ds = (cfg->is_new_3ds != 0);
    const uint32_t num_cores = is_new_3ds ? 4u : 2u;
    const bool want_cpu_jit = (cfg->use_cpu_jit != 0);
    const bool want_shader_jit = (cfg->use_shader_jit != 0);
    const bool want_fastinterp = (cfg->use_fastinterp != 0);

    const uint32_t initial_scale = std::clamp<uint32_t>(cfg->resolution_scale, 1u, 10u);
    g_session.active_scale.store(initial_scale, std::memory_order_release);
    g_session.is_new_3ds.store(is_new_3ds, std::memory_order_release);
    g_session.shaders_accurate_mul.store(shaders_accurate_mul, std::memory_order_release);

    // Partition host dual-mapped W^X JIT arena across all emulated ARM11 cores + shader JIT
    // via our 2-region coalescing sub-allocator (exact RewindBoxJit::MakePlan contract).
    const MetalJitAllocator::Plan plan =
        MetalJitAllocator::MakePlan(want_cpu_jit, want_shader_jit, num_cores);

    Settings::values.graphics_api.SetValue(Settings::GraphicsAPI::Metal);
    Settings::values.use_hw_shader.SetValue(true);
    Settings::values.shaders_accurate_mul.SetValue(shaders_accurate_mul);
    Settings::values.use_shader_jit.SetValue(plan.shader_jit);
    Settings::values.use_cpu_jit.SetValue(plan.cpu_jit);
    Settings::values.use_fastinterp.SetValue(!plan.cpu_jit && want_fastinterp);
    Settings::values.dynarmic_code_cache_size = plan.app_code_cache;
    Settings::values.dynarmic_idle_code_cache_size = plan.idle_code_cache;
    Settings::values.cpu_clock_percentage.SetValue(static_cast<s32>(cpu_clock_pct));
    Settings::values.resolution_factor.SetValue(
        static_cast<u32>(g_session.active_scale.load(std::memory_order_acquire)));
    Settings::values.async_shader_compilation.SetValue(cfg->async_shaders != 0);
    Settings::values.async_presentation.SetValue(false);
    Settings::values.use_vsync.SetValue(false);
    // Activate RendererMetal::LimitFramesAheadOfGpu() (LimitFramesInFlight(2)) in EndFrame() so
    // GPU command buffers never pile up unchecked until CAMetalLayer nextDrawable stalls.
    Settings::values.use_limit_frames_ahead_of_gpu.SetValue(true);
    Settings::values.is_new_3ds.SetValue(is_new_3ds);
    Settings::values.region_value.SetValue(static_cast<s32>(region_value));
    Settings::values.use_virtual_sd.SetValue(true);
    Settings::values.frame_limit.SetValue(
        cfg->frame_limit_pct > 0 ? static_cast<double>(cfg->frame_limit_pct) : 0.0);
    Settings::values.output_type.SetValue(AudioCore::SinkType::CoreAudio);
    // Parity with stable RewindBox azahar_libretro (IPA 906): disable SoundTouch audio stretching
    // on iOS CoreAudio's realtime AURemoteIO::IOThread so audio callbacks never allocate or throw.
    Settings::values.enable_audio_stretching.SetValue(false);
    Settings::values.filter_mode.SetValue(true);
    Settings::values.use_disk_shader_cache.SetValue(true);
    Settings::values.custom_textures.SetValue(custom_textures);
    Settings::values.preload_textures.SetValue(false);
    Settings::values.swap_screen.SetValue(cfg->swap_screens != 0);
    Settings::values.render_3d.SetValue(Settings::StereoRenderOption::Off);
    Settings::values.factor_3d.SetValue(0);
    Settings::values.mono_render_option.SetValue(Settings::MonoRenderOption::LeftEye);
    // RewindBox parity with citra_libretro: in 2D mono LeftEye mode, activate multi-list
    // RightEyeDisabler so unused stereoscopic right-eye draws/transfers are skipped cleanly.
    Settings::values.disable_right_eye_render.SetValue(true);

    ConfigureInputProfile();

    CAMetalLayer* layer = g_session.metal_layer;
    const uint32_t w = g_session.layer_width.load(std::memory_order_acquire);
    const uint32_t h = g_session.layer_height.load(std::memory_order_acquire);
    const bool is_port = g_session.layer_portrait.load(std::memory_order_acquire);
    if (!layer) {
        CloseCrashLogFd();
        WriteError(error, capacity, "CAMetalLayer missing on render view");
        return -3;
    }
    auto boot_window = std::make_shared<AzaharMetalEmuWindow>(layer, w, h, false);
    boot_window->UpdateSize(w, h, is_port);
    boot_window->SetLayoutMode(cfg->layout_mode, cfg->swap_screens != 0);
    boot_window->ApplyPendingLayout();
    g_session.SetMainWindow(boot_window);

    auto& system = Core::System::GetInstance();
    // Populate every HLE/LLE service module entry before Core::System::Load() calls
    // Service::Init() -> AttemptLLE() -> Settings::values.lle_modules.at(service_module.name).
    for (const auto& service_module : Service::service_module_map) {
        Settings::values.lle_modules.emplace(service_module.name, false);
    }
    Frontend::RegisterDefaultApplets(system);
    system.RegisterImageInterface(std::make_shared<Frontend::ImageInterface>());

    const std::string rom_str(rom_path);
    const std::string cache_str = cfg->cache_dir ? cfg->cache_dir : "";
    const bool memless = cfg->memoryless_depth != 0;
    const bool bicubic = cfg->bicubic_present != 0;
    const int32_t lang = cfg->language;
    g_session.requested_language = lang;
    g_session.requested_region = region_value;

    append_boot_log("engine=azahar_metal starting load scale=" +
                    std::to_string(g_session.active_scale.load(std::memory_order_acquire)) +
                    "x model=" + (is_new_3ds ? "N3DS(4c)" : "O3DS(2c)") + " region=" +
                    std::to_string(region_value) + " accurate_mul=" +
                    (shaders_accurate_mul ? "1" : "0") + " cpu_clock=" +
                    std::to_string(cpu_clock_pct) + "% arena_mb=" +
                    std::to_string(MetalJitAllocator::CapacityBytes() / (1024ULL * 1024ULL)) +
                    " app_cache_mb=" + std::to_string(plan.app_code_cache / (1024ULL * 1024ULL)) +
                    " idle_cache_mb=" +
                    std::to_string(plan.idle_code_cache / (1024ULL * 1024ULL)) +
                    " shader_mb=" + std::to_string(plan.shader_bytes / (1024ULL * 1024ULL)) +
                    " layer=" + std::to_string(w) + "x" + std::to_string(h));

    Core::System::ResultStatus load_res = Core::System::ResultStatus::ErrorUnknown;
    try {
        load_res = system.Load(*boot_window, rom_str, g_session.secondary_window.get());
    } catch (const std::exception& e) {
        const std::string msg = std::string("Core::System::Load exception: ") + e.what();
        append_boot_log(msg);
        WriteError(error, capacity, msg);
        {
            std::unique_lock rlk{g_session.renderer_mutex};
            g_session.renderer_ready.store(false, std::memory_order_release);
            system.Shutdown();
        }
        g_session.SetMainWindow(nullptr);
        MetalJitAllocator::Shutdown();
        CloseCrashLogFd();
        return -5;
    } catch (...) {
        append_boot_log("Core::System::Load unknown exception");
        WriteError(error, capacity, "Core::System::Load unknown exception");
        {
            std::unique_lock rlk{g_session.renderer_mutex};
            g_session.renderer_ready.store(false, std::memory_order_release);
            system.Shutdown();
        }
        g_session.SetMainWindow(nullptr);
        MetalJitAllocator::Shutdown();
        CloseCrashLogFd();
        return -5;
    }
    if (load_res != Core::System::ResultStatus::Success) {
        const std::string msg = "Core::System::Load failed with status " +
                                std::to_string(static_cast<uint32_t>(load_res));
        append_boot_log(msg);
        WriteError(error, capacity, msg);
        {
            std::unique_lock rlk{g_session.renderer_mutex};
            g_session.renderer_ready.store(false, std::memory_order_release);
            system.Shutdown();
        }
        g_session.SetMainWindow(nullptr);
        MetalJitAllocator::Shutdown();
        CloseCrashLogFd();
        return -4;
    }

    // Verify REAL Dynarmic / FastInterp / Shader JIT state after Core::System::Load() created CPUs
    const uint64_t cpu_blocks_after_load = MetalJitAllocator::CpuBlocksAllocated();
    const uint64_t cpu_bytes_after_load = MetalJitAllocator::CpuBytesAllocated();
    const uint64_t cpu_flushes_after_load = MetalJitAllocator::CpuFlushes();
    const uint64_t shader_blocks_after_load = MetalJitAllocator::ShaderBlocksAllocated();
    const uint64_t alloc_failures = MetalJitAllocator::AllocFailures();
    const bool dynarmic_verified = plan.cpu_jit && Settings::values.use_cpu_jit.GetValue() &&
                                   system.GetNumCores() == num_cores && cpu_blocks_after_load > 0;
    const bool fastinterp_verified =
        !dynarmic_verified && Settings::values.use_fastinterp.GetValue();
    const bool shader_jit_verified =
        plan.shader_jit && Settings::values.use_shader_jit.GetValue() && plan.shader_bytes > 0;

    g_session.dynarmic_active.store(dynarmic_verified, std::memory_order_release);
    g_session.fastinterp_active.store(fastinterp_verified, std::memory_order_release);
    g_session.shader_jit_active.store(shader_jit_verified, std::memory_order_release);

    append_log("rb-jit",
               std::string("engine=azahar_metal installed=") +
                   (MetalJitAllocator::IsInstalled() ? "1" : "0") +
                   " cpu=" + (dynarmic_verified ? "dynarmic"
                                                : (fastinterp_verified ? "fastinterp" : "dyncom")) +
                   " shader=" + (shader_jit_verified ? "jit" : "interpreter") +
                   " cores=" + std::to_string(system.GetNumCores()) +
                   " cpu_blocks=" + std::to_string(cpu_blocks_after_load) +
                   " cpu_bytes_mb=" + std::to_string(cpu_bytes_after_load / (1024ULL * 1024ULL)) +
                   " cpu_flushes=" + std::to_string(cpu_flushes_after_load) +
                   " shader_blocks=" + std::to_string(shader_blocks_after_load) +
                   " alloc_fail=" + std::to_string(alloc_failures));

    // Apply per-title GPU accuracy overrides matching citra_libretro.
    u64 program_id = 0;
    system.GetAppLoader().ReadProgramId(program_id);
    g_session.active_program_id = program_id;
    system.GPU().ApplyPerProgramSettings(program_id);

    // Always reload cheats fresh from <CheatsDir>/<TITLEID>.txt: upstream Azahar's
    // CheatEngine::LoadCheatFile() caches loaded_title_id on the process-wide System singleton
    // and would silently skip updated cheat files on a second launch of the same game.
    {
        std::string cheat_err;
        ReloadActiveCheatsLocked(system, "boot", cheat_err);
    }

    // Preserve imported 3DS NAND language (lang < 0) or persist chosen language across resets.
    ApplySystemLanguageLocked(system, "boot");

    if (auto* renderer = g_session.ActiveMetalRenderer()) {
        if (!cache_str.empty()) {
            renderer->SetShaderCacheDirectory(cache_str + "/shaders");
        }
        renderer->SetMemorylessDepthEnabled(memless);
        renderer->SetBicubicPresentation(bicubic);
        g_session.metalfx_spatial_dirty.store(false, std::memory_order_release);
        renderer->SetMetalFXSpatialEnabled(g_session.metalfx_spatial.load(std::memory_order_acquire));
        g_session.fi_dirty.store(false, std::memory_order_release);
        renderer->SetFrameInterpolation(g_session.fi_mode.load(std::memory_order_acquire),
                                        g_session.fi_target_hz.load(std::memory_order_acquire),
                                        g_session.max_display_hz.load(std::memory_order_acquire));
        renderer->ConfigureLiveDebug(log_str,
                                     g_session.active_scale.load(std::memory_order_acquire),
                                     dynarmic_verified, fastinterp_verified, shader_jit_verified,
                                     is_new_3ds, shaders_accurate_mul);
    }
    g_session.renderer_ready.store(true, std::memory_order_release);
    append_boot_log("system.Load succeeded; spawning AzaharMetal.Emu");

    g_session.running.store(true, std::memory_order_release);
    // Use an explicit 8 MiB pthread stack (matching ARMSX2Core & S2Arm on iOS): Darwin's default
    // std::thread secondary stack is only 512 KiB, which overflows inside Dynarmic + PICA + Apple
    // Metal's LLVM/AGX shader/PSO compiler on complex 3D frames!
    constexpr std::size_t kEmuThreadStackBytes = 8u * 1024u * 1024u;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, kEmuThreadStackBytes);
    const int create_rc =
        pthread_create(&g_session.emu_pthread, &attr, &AzaharMetalEmuThreadEntry, &system);
    pthread_attr_destroy(&attr);
    if (create_rc != 0) {
        g_session.running.store(false, std::memory_order_release);
        const std::string msg =
            "pthread_create(AzaharMetal.Emu) failed with rc=" + std::to_string(create_rc);
        append_boot_log(msg);
        WriteError(error, capacity, msg);
        {
            std::unique_lock rlk{g_session.renderer_mutex};
            g_session.renderer_ready.store(false, std::memory_order_release);
            system.Shutdown();
        }
        g_session.SetMainWindow(nullptr);
        MetalJitAllocator::Shutdown();
        return -6;
    }
    g_session.emu_thread_active = true;

    return 0;
}

void Core_SetPaused(int paused) {
    const bool p = (paused != 0);
    g_session.paused.store(p, std::memory_order_release);
    g_session.AppendSessionLog("rb-metal-emu",
                               p ? "lifecycle=pause_requested" : "lifecycle=resume_requested");
    {
        std::unique_lock lock{g_session.pause_mutex};
        g_session.pause_cv.notify_all();
        // When pausing (e.g. UIApplicationWillResignActive / DidEnterBackground), wait briefly
        // for AzaharMetal.Emu to finish its current frame and drain Metal GPU command buffers.
        if (p && g_session.running.load(std::memory_order_acquire) &&
            std::this_thread::get_id() != g_session.emu_thread_id) {
            g_session.pause_cv.wait_for(lock, std::chrono::milliseconds(1500), [] {
                return g_session.emu_paused_ack.load(std::memory_order_acquire) ||
                       !g_session.running.load(std::memory_order_acquire) ||
                       g_session.stop_requested.load(std::memory_order_acquire);
            });
        }
    }
    if (!g_session.stop_requested.load(std::memory_order_acquire)) {
        g_session.EmitEvent(p ? "paused" : "resumed", "");
    }
}

void Core_RequestStop(void) {
    g_session.AppendSessionLog("rb-metal-emu", "lifecycle=request_stop");
    g_session.stop_requested.store(true, std::memory_order_release);
    g_session.paused.store(false, std::memory_order_release);
    {
        std::scoped_lock lock{g_session.pause_mutex};
        g_session.pause_cv.notify_all();
    }
    g_session.state_op_cv.notify_all();
    g_session.cheats_reload_cv.notify_all();
    // Do NOT call Core::System::GetInstance().RequestShutdown(): Core::System is a process-wide
    // singleton whose `current_signal` is neither cleared by Shutdown() nor Load(). Calling
    // RequestShutdown() after AzaharMetal.Emu exits on `stop_requested` leaves a stale
    // Signal::Shutdown that immediately aborts the next launch's first RunLoop() call!
}

int Core_Shutdown(uint32_t, char*, size_t) {
    Core_RequestStop();
    std::scoped_lock lock{g_session.lifecycle_mutex};
    if (g_session.emu_thread_active) {
        pthread_join(g_session.emu_pthread, nullptr);
        g_session.emu_thread_active = false;
    }
    {
        std::unique_lock rlk{g_session.renderer_mutex};
        g_session.renderer_ready.store(false, std::memory_order_release);
        if (Core::System::GetInstance().IsPoweredOn()) {
            Core::System::GetInstance().Shutdown();
        }
    }
    g_session.SetMainWindow(nullptr);
    g_session.secondary_window.reset();
    g_session.dynarmic_active.store(false, std::memory_order_release);
    g_session.fastinterp_active.store(false, std::memory_order_release);
    g_session.shader_jit_active.store(false, std::memory_order_release);
    // All ARM_Dynarmic and JitShader oaknut::CodeBlock instances are now destroyed;
    // release the 2-region allocator cleanly so the host can unmap & re-prepare the arena.
    MetalJitAllocator::Shutdown();
    g_session.AppendSessionLog("rb-metal-emu", "lifecycle=shutdown_done");
    {
        std::scoped_lock elk{g_session.event_mutex};
        g_session.event_cb = nullptr;
        g_session.event_ctx = nullptr;
    }
    CloseCrashLogFd();
    return 0;
}

int Core_Reset(char* error, size_t capacity) {
    if (!Core::System::GetInstance().IsPoweredOn() ||
        !g_session.running.load(std::memory_order_acquire)) {
        WriteError(error, capacity, "system not powered on");
        return -1;
    }
    g_session.reset_pending.store(true, std::memory_order_release);
    {
        std::scoped_lock lock{g_session.pause_mutex};
        g_session.pause_cv.notify_all();
    }
    return 0;
}

int SubmitStateOp(CoreSession::StateOpKind kind, uint32_t slot, char* error, size_t capacity) {
    auto& sys = Core::System::GetInstance();
    if (!sys.IsPoweredOn() || !g_session.running.load(std::memory_order_acquire) ||
        g_session.stop_requested.load(std::memory_order_acquire)) {
        WriteError(error, capacity, "Session 3DS inactive");
        return -1;
    }
    if (std::this_thread::get_id() == g_session.emu_thread_id) {
        WriteError(error, capacity, "Opération d'état réentrante interdite");
        return -2;
    }

    std::unique_lock lk{g_session.state_op_mutex};
    if (g_session.pending_state_op != CoreSession::StateOpKind::None) {
        WriteError(error, capacity, "Une sauvegarde ou un chargement est déjà en cours");
        return -2;
    }
    g_session.pending_state_op = kind;
    g_session.pending_state_slot = slot;
    g_session.state_op_done = false;
    g_session.state_op_ok = false;
    g_session.state_op_error.clear();
    g_session.state_op_pending.store(true, std::memory_order_release);
    lk.unlock();

    {
        std::scoped_lock plk{g_session.pause_mutex};
        g_session.pause_cv.notify_all();
    }

    lk.lock();
    const bool finished = g_session.state_op_cv.wait_for(lk, std::chrono::seconds(15), [] {
        return g_session.state_op_done ||
               g_session.stop_requested.load(std::memory_order_acquire) ||
               !g_session.running.load(std::memory_order_acquire);
    });
    if (!finished) {
        if (g_session.pending_state_op == kind && g_session.pending_state_slot == slot) {
            g_session.pending_state_op = CoreSession::StateOpKind::None;
            g_session.state_op_pending.store(false, std::memory_order_release);
        }
        WriteError(error, capacity, "Délai dépassé pour l'état de sauvegarde");
        return -2;
    }
    if (!g_session.state_op_done) {
        WriteError(error, capacity, "Session arrêtée pendant l'opération d'état");
        return -2;
    }
    const bool ok = g_session.state_op_ok;
    const std::string err = g_session.state_op_error;
    lk.unlock();

    if (!ok) {
        WriteError(error, capacity, err.empty() ? "Échec de l'état de sauvegarde" : err);
        return -2;
    }
    return 0;
}

int Core_SaveStateSlot(uint32_t slot, char* error, size_t capacity) {
    return SubmitStateOp(CoreSession::StateOpKind::Save, slot, error, capacity);
}

int Core_LoadStateSlot(uint32_t slot, char* error, size_t capacity) {
    return SubmitStateOp(CoreSession::StateOpKind::Load, slot, error, capacity);
}

int Core_ReloadCheats(char* error, size_t capacity) {
    auto& sys = Core::System::GetInstance();
    if (!sys.IsPoweredOn() || !g_session.running.load(std::memory_order_acquire) ||
        g_session.stop_requested.load(std::memory_order_acquire)) {
        WriteError(error, capacity, "Session 3DS inactive");
        return -1;
    }
    if (std::this_thread::get_id() == g_session.emu_thread_id) {
        std::string err;
        if (!ReloadActiveCheatsLocked(sys, "live_direct", err)) {
            WriteError(error, capacity, err);
            return -2;
        }
        return 0;
    }

    uint64_t target_seq = 0;
    {
        std::scoped_lock lk{g_session.cheats_reload_mutex};
        target_seq = ++g_session.cheats_reload_requested_seq;
        g_session.cheats_reload_pending.store(true, std::memory_order_release);
    }
    {
        std::scoped_lock plk{g_session.pause_mutex};
        g_session.pause_cv.notify_all();
    }

    std::unique_lock lk{g_session.cheats_reload_mutex};
    const bool finished = g_session.cheats_reload_cv.wait_for(
        lk, std::chrono::seconds(5), [target_seq] {
            return g_session.cheats_reload_completed_seq >= target_seq ||
                   g_session.stop_requested.load(std::memory_order_acquire) ||
                   !g_session.running.load(std::memory_order_acquire);
        });
    if (!finished) {
        WriteError(error, capacity, "Délai dépassé pour le rechargement des cheats");
        return -2;
    }
    if (g_session.cheats_reload_completed_seq < target_seq) {
        WriteError(error, capacity, "Session arrêtée pendant le rechargement des cheats");
        return -2;
    }
    const bool ok = g_session.cheats_reload_ok;
    const std::string err = g_session.cheats_reload_error;
    lk.unlock();
    if (!ok) {
        WriteError(error, capacity, err.empty() ? "Échec du rechargement des cheats" : err);
        return -2;
    }
    return 0;
}

void Core_SetButtons(uint32_t mask) {
    g_input.buttons.store(mask, std::memory_order_relaxed);
}

void Core_SetCirclePad(float x, float y) {
    g_input.circle_x.store(std::clamp(x, -1.0f, 1.0f), std::memory_order_relaxed);
    g_input.circle_y.store(std::clamp(y, -1.0f, 1.0f), std::memory_order_relaxed);
}

void Core_SetCStick(float x, float y) {
    g_input.cstick_x.store(std::clamp(x, -1.0f, 1.0f), std::memory_order_relaxed);
    g_input.cstick_y.store(std::clamp(y, -1.0f, 1.0f), std::memory_order_relaxed);
}

void Core_SetTouch(float norm_x, float norm_y, int pressed) {
    g_input.touch_x.store(std::clamp(norm_x, 0.0f, 1.0f), std::memory_order_relaxed);
    g_input.touch_y.store(std::clamp(norm_y, 0.0f, 1.0f), std::memory_order_relaxed);
    g_input.touch_pressed.store(pressed != 0, std::memory_order_relaxed);
}

void Core_SetTouchViewPoint(float view_x, float view_y, float view_w, float view_h, int pressed) {
    auto win = g_session.MainWindowSnapshot();
    if (!pressed || !win || view_w <= 0.0f || view_h <= 0.0f) {
        g_input.touch_pressed.store(false, std::memory_order_relaxed);
        return;
    }
    const auto layout = win->CurrentLayout();
    if (!layout.bottom_screen_enabled || layout.width == 0 || layout.height == 0) {
        g_input.touch_pressed.store(false, std::memory_order_relaxed);
        return;
    }
    const float fx = (view_x / view_w) * static_cast<float>(layout.width);
    const float fy = (view_y / view_h) * static_cast<float>(layout.height);
    const auto& b = layout.bottom_screen;
    if (fx < static_cast<float>(b.left) || fx > static_cast<float>(b.right) ||
        fy < static_cast<float>(b.top) || fy > static_cast<float>(b.bottom)) {
        g_input.touch_pressed.store(false, std::memory_order_relaxed);
        return;
    }
    const float nx = (fx - static_cast<float>(b.left)) / std::max(1.0f, static_cast<float>(b.GetWidth()));
    const float ny = (fy - static_cast<float>(b.top)) / std::max(1.0f, static_cast<float>(b.GetHeight()));
    Core_SetTouch(nx, ny, 1);
}

void Core_SetMotion(float ax, float ay, float az, float gx, float gy, float gz) {
    g_input.accel_x.store(ax, std::memory_order_relaxed);
    g_input.accel_y.store(ay, std::memory_order_relaxed);
    g_input.accel_z.store(az, std::memory_order_relaxed);
    g_input.gyro_x.store(gx, std::memory_order_relaxed);
    g_input.gyro_y.store(gy, std::memory_order_relaxed);
    g_input.gyro_z.store(gz, std::memory_order_relaxed);
}

void Core_SetResolutionScale(uint32_t scale) {
    const uint32_t clamped = std::clamp<uint32_t>(scale, 1u, 10u);
    g_session.active_scale.store(clamped, std::memory_order_release);
    Settings::values.resolution_factor.SetValue(static_cast<u32>(clamped));
}

void Core_SetLayoutMode(uint32_t layout_mode, uint8_t swap_screens) {
    Settings::values.swap_screen.SetValue(swap_screens != 0);
    if (auto win = g_session.MainWindowSnapshot()) {
        win->SetLayoutMode(layout_mode, swap_screens != 0);
        g_session.layout_update_pending.store(true, std::memory_order_release);
    }
}

void Core_SetFrameLimit(uint32_t pct) {
    Settings::values.frame_limit.SetValue(pct > 0 ? static_cast<double>(pct) : 0.0);
}

void Core_SetMetalFXSpatial(uint8_t enabled) {
    g_session.metalfx_spatial.store(enabled != 0, std::memory_order_release);
    g_session.metalfx_spatial_dirty.store(true, std::memory_order_release);
}

void Core_SetFrameInterp(uint32_t mode, uint32_t target_hz, uint32_t max_display_hz) {
    g_session.fi_mode.store((mode != 0u) ? 1u : 0u, std::memory_order_release);
    g_session.fi_target_hz.store((target_hz >= 100u) ? 120u : 60u, std::memory_order_release);
    g_session.max_display_hz.store(std::max<uint32_t>(60u, max_display_hz),
                                   std::memory_order_release);
    g_session.fi_dirty.store(true, std::memory_order_release);
}

void Core_SetCustomTextures(uint8_t enabled) {
    g_session.custom_textures.store(enabled != 0, std::memory_order_release);
    g_session.custom_textures_dirty.store(true, std::memory_order_release);
    std::scoped_lock plk{g_session.pause_mutex};
    g_session.pause_cv.notify_all();
}

void Core_SetCustomLayout(uint32_t top_x, uint32_t top_y, uint32_t top_w, uint32_t top_h,
                          uint32_t bot_x, uint32_t bot_y, uint32_t bot_w, uint32_t bot_h,
                          uint8_t enabled) {
    if (auto win = g_session.MainWindowSnapshot()) {
        win->SetCustomScreenLayout(top_x, top_y, top_w, top_h, bot_x, bot_y, bot_w, bot_h,
                                   enabled != 0);
        g_session.layout_update_pending.store(true, std::memory_order_release);
    }
}

void Core_HandleMemoryWarning(void) {
    // UIApplicationDidReceiveMemoryWarningNotification runs on the UIKit main thread.
    // NEVER call res_cache.ClearAll() or scheduler.Finish() directly here while AzaharMetal.Emu
    // is mid-draw (fatal data race / use-after-free). Record footprint and defer trim to emu_thread.
    double ram_mb = 0.0;
    task_vm_info_data_t vm_info{};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, reinterpret_cast<task_info_t>(&vm_info),
                  &count) == KERN_SUCCESS) {
        ram_mb = static_cast<double>(vm_info.phys_footprint) / (1024.0 * 1024.0);
    }
    char buf[128] = {0};
    std::snprintf(buf, sizeof(buf), "memory_warning_received ram=%.1fMB deferred_to_emu=1", ram_mb);
    g_session.AppendSessionLog("rb-metal", buf);
    g_session.memory_warning_pending.store(true, std::memory_order_release);
}

int Core_GetStats(NeoAzaharMetalStats* out) {
    const size_t min_stats_size =
        offsetof(NeoAzaharMetalStats, binary_archive_hits) + sizeof(out->binary_archive_hits);
    if (!out || out->size < min_stats_size) {
        return 0;
    }
    const bool dyn_active = g_session.dynarmic_active.load(std::memory_order_acquire);
    const bool fi_active = g_session.fastinterp_active.load(std::memory_order_acquire);
    const bool sh_active = g_session.shader_jit_active.load(std::memory_order_acquire);
    const bool n3ds = g_session.is_new_3ds.load(std::memory_order_acquire);
    const bool acc_mul = g_session.shaders_accurate_mul.load(std::memory_order_acquire);
    const uint64_t cpu_blocks = MetalJitAllocator::CpuBlocksLive();
    const uint64_t cpu_flushes = MetalJitAllocator::CpuFlushes();
    const uint64_t shader_blocks = MetalJitAllocator::ShaderBlocksAllocated();

    uint32_t flags = 0;
    if (dyn_active) flags |= NEO_N3DS_STAT_DYNARMIC_ACTIVE;
    if (fi_active) flags |= NEO_N3DS_STAT_FASTINTERP_ACTIVE;
    if (sh_active) flags |= NEO_N3DS_STAT_SHADER_JIT_ACTIVE;
    if (dyn_active && cpu_flushes > 0) flags |= NEO_N3DS_STAT_DYNARMIC_FLUSHED;
    if (n3ds) flags |= NEO_N3DS_STAT_NEW_3DS;
    if (acc_mul) flags |= NEO_N3DS_STAT_SHADERS_ACCURATE_MUL;

    // Hold shared renderer_mutex across ActiveMetalRenderer() + LatestPerfSnapshot() so the
    // UIKit HUD timer can never dereference RendererMetal while AzaharMetal.Emu calls Shutdown().
    std::shared_lock rlk{g_session.renderer_mutex, std::try_to_lock};
    auto* renderer = (rlk.owns_lock() && g_session.renderer_ready.load(std::memory_order_acquire))
                         ? g_session.ActiveMetalRenderer()
                         : nullptr;
    if (!renderer) {
        out->resolution_scale = g_session.active_scale.load(std::memory_order_acquire);
        out->native_fps = 0.0;
        out->emu_speed_pct = 0.0;
        out->frame_p50_ms = 0.0;
        out->frame_p95_ms = 0.0;
        out->frame_p99_ms = 0.0;
        out->cpu_ms = 0.0;
        out->gpu_ms = 0.0;
        out->ram_mb = 0.0;
        out->thermal_state = 0;
        out->flags = flags;
        out->guest_frames = 0;
        out->presented_frames = 0;
        out->render_passes = 0;
        out->draw_calls = 0;
        out->sync_waits = 0;
        out->pso_hits = 0;
        out->pso_compiles = 0;
        out->binary_archive_hits = 0;
        if (out->size >= offsetof(NeoAzaharMetalStats, jit_shader_blocks) +
                             sizeof(out->jit_shader_blocks)) {
            out->system_fps = 0.0;
            out->presented_fps = 0.0;
            out->duplicate_frames = 0;
            out->jit_cpu_blocks = cpu_blocks;
            out->jit_cpu_flushes = cpu_flushes;
            out->jit_shader_blocks = shader_blocks;
        }
        if (out->size >= offsetof(NeoAzaharMetalStats, interpolated_fps) +
                             sizeof(out->interpolated_fps)) {
            out->interpolated_fps = 0.0;
        }
        if (out->size >= offsetof(NeoAzaharMetalStats, present_gpu_ms) +
                             sizeof(out->present_gpu_ms)) {
            out->present_gpu_ms = -1.0;
        }
        return g_session.running.load(std::memory_order_acquire) ? 1 : 0;
    }

    const auto snap = renderer->LatestPerfSnapshot();
    if (snap.memoryless_depth ||
        renderer->GetInstance().Metrics().memoryless_depth_active.load(std::memory_order_relaxed)) {
        flags |= NEO_N3DS_STAT_MEMORYLESS_DEPTH;
    }
    if (snap.metal4_active || renderer->GetInstance().IsMetal4Active()) {
        flags |= NEO_N3DS_STAT_METAL4_ACTIVE;
    }
    if (renderer->GetInstance().SupportsMetalFXSpatial()) {
        flags |= NEO_N3DS_STAT_METALFX_SPATIAL_SUPPORTED;
        if (snap.metalfx_spatial_active ||
            renderer->GetInstance().Metrics().metalfx_spatial_active.load(
                std::memory_order_relaxed)) {
            flags |= NEO_N3DS_STAT_METALFX_SPATIAL_ACTIVE;
        }
    }
    if (renderer->GetInstance().SupportsMetalFXFrameInterp()) {
        flags |= NEO_N3DS_STAT_FI_SUPPORTED;
        if (snap.fi_active ||
            renderer->GetInstance().Metrics().fi_active.load(std::memory_order_relaxed)) {
            flags |= NEO_N3DS_STAT_FI_ACTIVE;
        }
    }
    out->resolution_scale =
        snap.resolution_scale ? snap.resolution_scale
                              : g_session.active_scale.load(std::memory_order_acquire);
    out->native_fps = snap.native_fps;
    out->emu_speed_pct = snap.emu_speed_pct;
    out->frame_p50_ms = snap.frame_p50_ms;
    out->frame_p95_ms = snap.frame_p95_ms;
    out->frame_p99_ms = snap.frame_p99_ms;
    out->cpu_ms = snap.cpu_ms;
    out->gpu_ms = snap.gpu_ms;
    out->ram_mb = snap.ram_mb;
    out->thermal_state = snap.thermal_state;
    out->flags = flags;
    out->guest_frames = snap.guest_frames;
    out->presented_frames = snap.presented_frames;
    out->render_passes = snap.render_passes;
    out->draw_calls = snap.draw_calls;
    out->sync_waits = snap.sync_waits;
    out->pso_hits = snap.pso_hits;
    out->pso_compiles = snap.pso_compiles;
    out->binary_archive_hits = snap.binary_archive_hits;
    if (out->size >= offsetof(NeoAzaharMetalStats, jit_shader_blocks) +
                         sizeof(out->jit_shader_blocks)) {
        out->system_fps = snap.system_fps;
        out->presented_fps = snap.presented_fps;
        out->duplicate_frames = snap.duplicate_frames;
        out->jit_cpu_blocks = cpu_blocks;
        out->jit_cpu_flushes = cpu_flushes;
        out->jit_shader_blocks = shader_blocks;
    }
    if (out->size >= offsetof(NeoAzaharMetalStats, interpolated_fps) +
                         sizeof(out->interpolated_fps)) {
        out->interpolated_fps = snap.interpolated_fps;
    }
    if (out->size >= offsetof(NeoAzaharMetalStats, present_gpu_ms) +
                         sizeof(out->present_gpu_ms)) {
        out->present_gpu_ms =
            (snap.present_gpu_ms > 0.01 && snap.present_gpu_ms < 200.0) ? snap.present_gpu_ms : -1.0;
    }
    return 1;
}

const NeoAzaharMetalAPI g_api = {
    sizeof(NeoAzaharMetalAPI),
    NEO_AZAHAR_METAL_ABI_VERSION,
    NEO_AZAHAR_METAL_SOURCE_REVISION,
    "Azahar-Metal-2127.0-rc59",
    &Core_CreateRenderView,
    &Core_ReleaseRenderView,
    &Core_SetExternalLayer,
    &Core_Resize,
    &Core_InstallJit,
    &Core_Boot,
    &Core_SetPaused,
    &Core_RequestStop,
    &Core_Shutdown,
    &Core_Reset,
    &Core_SaveStateSlot,
    &Core_LoadStateSlot,
    &Core_SetButtons,
    &Core_SetCirclePad,
    &Core_SetCStick,
    &Core_SetTouch,
    &Core_SetTouchViewPoint,
    &Core_SetMotion,
    &Core_SetResolutionScale,
    &Core_SetLayoutMode,
    &Core_SetFrameLimit,
    &Core_HandleMemoryWarning,
    &Core_GetStats,
    &Core_SetMetalFXSpatial,
    &Core_SetFrameInterp,
    &Core_ReloadCheats,
    &Core_SetCustomTextures,
    &Core_SetCustomLayout,
};

} // namespace

namespace Metal {
void SetCrashBreadcrumb(const char* text) noexcept {
    g_crash_breadcrumb_seq.fetch_add(1, std::memory_order_release);
    if (!text || text[0] == '\0') {
        g_crash_breadcrumb[0] = '\0';
    } else {
        size_t i = 0;
        for (; i + 1 < sizeof(g_crash_breadcrumb) && text[i] != '\0'; ++i) {
            g_crash_breadcrumb[i] = text[i];
        }
        g_crash_breadcrumb[i] = '\0';
    }
    g_crash_breadcrumb_seq.fetch_add(1, std::memory_order_release);
}
} // namespace Metal

extern "C" void RewindBoxMetalLogCritical(const char* msg, size_t len) {
    const int fd = g_crash_log_fd.load(std::memory_order_acquire);
    if (fd < 0 || !msg || len == 0) {
        return;
    }
    const char prefix[] = "[rb-metal-crash] critical: ";
    WriteAllFd(fd, prefix, sizeof(prefix) - 1);
    WriteAllFd(fd, msg, len);
    if (msg[len - 1] != '\n') {
        const char nl = '\n';
        WriteAllFd(fd, &nl, 1);
    }
    ::fsync(fd);
}

extern "C" const NeoAzaharMetalAPI* NeoAzaharMetal_GetAPI(uint32_t version) {
    if (version != NEO_AZAHAR_METAL_ABI_VERSION) {
        return nullptr;
    }
    return &g_api;
}
