// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// Standalone iOS arm64 Native Metal Nintendo 3DS Core facade (AzaharMetalCore.framework).
// Exposes only `NeoAzaharMetal_GetAPI` (AzaharMetalCoreABI.h).

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <UIKit/UIKit.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <memory>
#include <mutex>
#include <string>
#include <thread>

#include <oaknut/code_block.hpp>

#include "AzaharMetalCoreABI.h"
#include "audio_core/sink_details.h"
#include "common/file_util.h"
#include "common/logging/log.h"
#include "common/param_package.h"
#include "common/settings.h"
#include "core/core.h"
#include "core/frontend/applets/default_applets.h"
#include "core/frontend/emu_window.h"
#include "core/frontend/framebuffer_layout.h"
#include "core/frontend/input.h"
#include "core/hle/service/cfg/cfg.h"
#include "core/savestate.h"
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

// ============================================================================
// Dual-Mapped W^X JIT Allocator Adapter (oaknut::ExternalCodeAllocator)
// ============================================================================

NeoAzaharMetalJitV1 g_host_jit{};
std::atomic<bool> g_jit_installed{false};

std::uint32_t* HostJitAllocate(std::size_t size, std::uint32_t** wptr) {
    if (!g_jit_installed.load(std::memory_order_acquire) || !g_host_jit.allocate) {
        return nullptr;
    }
    uint64_t rx = 0;
    uint64_t rw = 0;
    if (g_host_jit.allocate(static_cast<uint64_t>(size), &rx, &rw) != 0 || rx == 0 || rw == 0) {
        return nullptr;
    }
    if (wptr) {
        *wptr = reinterpret_cast<std::uint32_t*>(static_cast<uintptr_t>(rw));
    }
    return reinterpret_cast<std::uint32_t*>(static_cast<uintptr_t>(rx));
}

void HostJitRelease(std::uint32_t*, std::size_t) {
    // Host arena is released atomically at session teardown.
}

void HostJitFlush(std::uint32_t* xptr, std::size_t size) {
    if (g_jit_installed.load(std::memory_order_acquire) && g_host_jit.flush && xptr && size > 0) {
        g_host_jit.flush(static_cast<uint64_t>(reinterpret_cast<uintptr_t>(xptr)),
                         static_cast<uint64_t>(size));
    }
}

const oaknut::ExternalCodeAllocator g_oaknut_allocator = {
    &HostJitAllocate,
    &HostJitRelease,
    &HostJitFlush,
};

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
          win_height(std::max<uint32_t>(1u, height)) {
        window_info.type = Frontend::WindowSystemType::MacOS;
        window_info.render_surface = (__bridge void*)layer;
        RebuildLayout();
    }

    void PollEvents() override {}

    void UpdateLayer(CAMetalLayer* layer, uint32_t width, uint32_t height) {
        std::scoped_lock lock{layout_mutex};
        window_info.render_surface = (__bridge void*)layer;
        win_width = std::max<uint32_t>(1u, width);
        win_height = std::max<uint32_t>(1u, height);
        RebuildLayoutLocked();
    }

    void UpdateSize(uint32_t width, uint32_t height, bool portrait) {
        std::scoped_lock lock{layout_mutex};
        win_width = std::max<uint32_t>(1u, width);
        win_height = std::max<uint32_t>(1u, height);
        is_portrait = portrait;
        RebuildLayoutLocked();
    }

    void SetLayoutMode(uint32_t mode, bool swap) {
        std::scoped_lock lock{layout_mutex};
        layout_mode = mode;
        swap_screens = swap;
        RebuildLayoutLocked();
    }

    Layout::FramebufferLayout CurrentLayout() const {
        std::scoped_lock lock{layout_mutex};
        return cached_layout;
    }

private:
    void RebuildLayout() {
        std::scoped_lock lock{layout_mutex};
        RebuildLayoutLocked();
    }

    void RebuildLayoutLocked() {
        Layout::FramebufferLayout layout{};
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
        NotifyFramebufferLayoutChanged(layout);
    }

    mutable std::mutex layout_mutex;
    uint32_t win_width{1};
    uint32_t win_height{1};
    uint32_t layout_mode{NEO_N3DS_LAYOUT_DEFAULT};
    bool is_portrait{false};
    bool swap_screens{false};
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
    std::unique_ptr<AzaharMetalEmuWindow> main_window;
    std::unique_ptr<AzaharMetalEmuWindow> secondary_window;
    std::thread emu_thread;

    std::atomic<bool> running{false};
    std::atomic<bool> stop_requested{false};
    std::atomic<bool> paused{false};
    std::atomic<bool> first_frame_sent{false};

    std::mutex pause_mutex;
    std::condition_variable pause_cv;

    uint64_t transaction{0};
    NeoAzaharMetalEventFn event_cb{nullptr};
    void* event_ctx{nullptr};
    std::string states_dir;
    uint32_t active_scale{1};
    bool active_jit{false};

    void EmitEvent(const char* name, const char* detail = "") const {
        if (event_cb) {
            event_cb(event_ctx, transaction, name, detail ? detail : "");
        }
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
                if (g_session.main_window) {
                    g_session.main_window->UpdateSize(w, h, isPortrait != 0);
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
    if (auto* renderer = g_session.ActiveMetalRenderer()) {
        renderer->NotifySurfaceChanged(true);
    }
}

void Core_Resize(uint32_t width, uint32_t height, uint8_t is_portrait) {
    g_session.layer_width.store(std::max<uint32_t>(1u, width), std::memory_order_release);
    g_session.layer_height.store(std::max<uint32_t>(1u, height), std::memory_order_release);
    g_session.layer_portrait.store(is_portrait != 0, std::memory_order_release);
    if (g_session.main_window) {
        g_session.main_window->UpdateSize(width, height, is_portrait != 0);
    }
}

int Core_InstallJit(const NeoAzaharMetalJitV1* jit) {
    if (!jit || jit->version != 1u || jit->struct_bytes < sizeof(NeoAzaharMetalJitV1) ||
        !jit->allocate || !jit->flush || jit->capacity < (16ULL * 1024ULL * 1024ULL)) {
        g_jit_installed.store(false, std::memory_order_release);
        oaknut::g_external_code_allocator = nullptr;
        return -1;
    }
    g_host_jit = *jit;
    g_jit_installed.store(true, std::memory_order_release);
    oaknut::g_external_code_allocator = &g_oaknut_allocator;
    return 0;
}

int Core_Boot(const char* rom_path, const NeoAzaharMetalConfig* cfg, char* error,
              size_t capacity) {
    if (!rom_path || rom_path[0] == '\0' || !cfg || cfg->size < sizeof(NeoAzaharMetalConfig)) {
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

    g_session.transaction = cfg->transaction;
    g_session.event_cb = cfg->event;
    g_session.event_ctx = cfg->context;
    g_session.states_dir = cfg->states_dir ? cfg->states_dir : "";
    g_session.stop_requested.store(false, std::memory_order_release);
    g_session.paused.store(false, std::memory_order_release);
    g_session.first_frame_sent.store(false, std::memory_order_release);

    // Ensure shared 3DS user root (sdmc/nand/sysdata/cheats/load) matches RewindBox's canonical 3DS path
    if (cfg->user_dir && cfg->user_dir[0] != '\0') {
        std::string udir(cfg->user_dir);
        if (udir.back() != '/') udir.push_back('/');
        std::error_code ec;
        std::filesystem::create_directories(udir, ec);
        FileUtil::SetUserPath(udir);
    }

    const std::string log_str = cfg->log_path ? cfg->log_path : "";
    auto append_boot_log = [&](const std::string& line) {
        if (log_str.empty()) return;
        if (FILE* f = std::fopen(log_str.c_str(), "a")) {
            std::fprintf(f, "[rb-metal-boot] %s\n", line.c_str());
            std::fflush(f);
            std::fclose(f);
        }
    };

    // Configure Azahar settings strictly for Native Metal + CoreAudio + JIT/FastInterp
    const bool jit_ok = g_jit_installed.load(std::memory_order_acquire) && (cfg->use_cpu_jit != 0);
    const bool is_new_3ds = (cfg->is_new_3ds != 0);
    const uint32_t num_cores = is_new_3ds ? 4u : 2u;
    g_session.active_jit = jit_ok;
    g_session.active_scale = std::clamp<uint32_t>(cfg->resolution_scale, 1u, 10u);

    // Partition host dual-mapped W^X JIT arena across all emulated ARM11 cores + shader JIT
    // (mirrors RewindBoxJit::MakePlan so 4 New3DS cores never overflow a 128 MiB arena).
    bool enable_cpu_jit = false;
    bool enable_shader_jit = false;
    std::size_t app_code_cache = 0;
    std::size_t idle_code_cache = 0;
    if (jit_ok && g_host_jit.capacity > 0) {
        constexpr std::size_t kMiB = 1024ULL * 1024ULL;
        constexpr std::size_t kIdle = 2 * kMiB;
        constexpr std::size_t kSlack = 8 * kMiB;
        const std::size_t cap = static_cast<std::size_t>(g_host_jit.capacity);
        const bool want_shader = (cfg->use_shader_jit != 0);
        std::size_t shader_bytes = want_shader ? std::min<std::size_t>(16 * kMiB, (cap / 4 / kMiB) * kMiB) : 0;
        auto app_for = [&](std::size_t sb) -> std::size_t {
            const std::size_t fixed = sb + num_cores * kIdle + kSlack;
            if (cap <= fixed) return 0;
            return std::min<std::size_t>(32 * kMiB, ((cap - fixed) / num_cores / kMiB) * kMiB);
        };
        app_code_cache = app_for(shader_bytes);
        if (app_code_cache < 8 * kMiB && shader_bytes != 0 && app_for(0) >= 8 * kMiB) {
            shader_bytes = 0;
            app_code_cache = app_for(0);
        }
        enable_cpu_jit = (app_code_cache >= 4 * kMiB);
        enable_shader_jit = enable_cpu_jit && (shader_bytes >= 4 * kMiB);
        idle_code_cache = enable_cpu_jit ? kIdle : 0;
    }
    g_session.active_jit = enable_cpu_jit;

    Settings::values.graphics_api.SetValue(Settings::GraphicsAPI::Metal);
    Settings::values.use_hw_shader.SetValue(true);
    Settings::values.shaders_accurate_mul.SetValue(false);
    Settings::values.use_shader_jit.SetValue(enable_shader_jit);
    Settings::values.use_cpu_jit.SetValue(enable_cpu_jit);
    Settings::values.use_fastinterp.SetValue(!enable_cpu_jit && cfg->use_fastinterp != 0);
    Settings::values.dynarmic_code_cache_size = app_code_cache;
    Settings::values.dynarmic_idle_code_cache_size = idle_code_cache;
    Settings::values.resolution_factor.SetValue(static_cast<u32>(g_session.active_scale));
    Settings::values.async_shader_compilation.SetValue(cfg->async_shaders != 0);
    Settings::values.async_presentation.SetValue(false);
    Settings::values.use_vsync.SetValue(false);
    Settings::values.is_new_3ds.SetValue(is_new_3ds);
    Settings::values.frame_limit.SetValue(
        cfg->frame_limit_pct > 0 ? static_cast<double>(cfg->frame_limit_pct) : 0.0);
    Settings::values.output_type.SetValue(AudioCore::SinkType::CoreAudio);
    Settings::values.enable_audio_stretching.SetValue(true);
    Settings::values.filter_mode.SetValue(true);
    Settings::values.use_disk_shader_cache.SetValue(true);
    Settings::values.custom_textures.SetValue(true);
    Settings::values.preload_textures.SetValue(false);
    Settings::values.swap_screen.SetValue(cfg->swap_screens != 0);

    ConfigureInputProfile();

    CAMetalLayer* layer = g_session.metal_layer;
    const uint32_t w = g_session.layer_width.load(std::memory_order_acquire);
    const uint32_t h = g_session.layer_height.load(std::memory_order_acquire);
    const bool is_port = g_session.layer_portrait.load(std::memory_order_acquire);
    if (!layer) {
        WriteError(error, capacity, "CAMetalLayer missing on render view");
        return -3;
    }
    g_session.main_window = std::make_unique<AzaharMetalEmuWindow>(layer, w, h, false);
    g_session.main_window->UpdateSize(w, h, is_port);
    g_session.main_window->SetLayoutMode(cfg->layout_mode, cfg->swap_screens != 0);

    auto& system = Core::System::GetInstance();
    Frontend::RegisterDefaultApplets(system);

    const std::string rom_str(rom_path);
    const std::string cache_str = cfg->cache_dir ? cfg->cache_dir : "";
    const bool memless = cfg->memoryless_depth != 0;
    const bool bicubic = cfg->bicubic_present != 0;
    const int32_t lang = cfg->language;

    append_boot_log("starting load scale=" + std::to_string(g_session.active_scale) + "x jit=" +
                    (enable_cpu_jit ? "dynarmic" : "fastinterp") +
                    " shader_jit=" + (enable_shader_jit ? "1" : "0") +
                    " app_cache_mb=" + std::to_string(app_code_cache / (1024ULL * 1024ULL)) +
                    " idle_cache_mb=" + std::to_string(idle_code_cache / (1024ULL * 1024ULL)) +
                    " layer=" + std::to_string(w) + "x" + std::to_string(h));

    Core::System::ResultStatus load_res = Core::System::ResultStatus::ErrorUnknown;
    try {
        load_res = system.Load(*g_session.main_window, rom_str, g_session.secondary_window.get());
    } catch (const std::exception& e) {
        const std::string msg = std::string("Core::System::Load exception: ") + e.what();
        append_boot_log(msg);
        WriteError(error, capacity, msg);
        g_session.main_window.reset();
        return -5;
    } catch (...) {
        append_boot_log("Core::System::Load unknown exception");
        WriteError(error, capacity, "Core::System::Load unknown exception");
        g_session.main_window.reset();
        return -5;
    }
    if (load_res != Core::System::ResultStatus::Success) {
        const std::string msg = "Core::System::Load failed with status " +
                                std::to_string(static_cast<uint32_t>(load_res));
        append_boot_log(msg);
        WriteError(error, capacity, msg);
        g_session.main_window.reset();
        return -4;
    }

    if (lang >= 0 && lang <= 11) {
        if (auto cfg_mod = Service::CFG::GetModule(system)) {
            cfg_mod->SetSystemLanguage(static_cast<Service::CFG::SystemLanguage>(lang));
        }
    }

    if (auto* renderer = g_session.ActiveMetalRenderer()) {
        if (!cache_str.empty()) {
            renderer->SetShaderCacheDirectory(cache_str + "/shaders");
        }
        renderer->SetMemorylessDepthEnabled(memless);
        renderer->SetBicubicPresentation(bicubic);
        renderer->ConfigureLiveDebug(log_str, g_session.active_scale, enable_cpu_jit);
    }
    append_boot_log("system.Load succeeded; spawning AzaharMetal.Emu");

    g_session.running.store(true, std::memory_order_release);
    g_session.emu_thread = std::thread([&system, log_str] {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        pthread_setname_np("AzaharMetal.Emu");

        auto log_emu = [&](const std::string& line) {
            if (log_str.empty()) return;
            if (FILE* f = std::fopen(log_str.c_str(), "a")) {
                std::fprintf(f, "[rb-metal-emu] %s\n", line.c_str());
                std::fflush(f);
                std::fclose(f);
            }
        };

        try {
            std::atomic_bool stop_load{false};
            system.GPU().Renderer().Rasterizer()->LoadDefaultDiskResources(stop_load, {});

            while (!g_session.stop_requested.load(std::memory_order_acquire)) {
                if (g_session.paused.load(std::memory_order_acquire)) {
                    std::unique_lock plock{g_session.pause_mutex};
                    g_session.pause_cv.wait(plock, [] {
                        return !g_session.paused.load(std::memory_order_acquire) ||
                               g_session.stop_requested.load(std::memory_order_acquire);
                    });
                    continue;
                }

                const auto status = system.RunLoop();
                if (!g_session.first_frame_sent.load(std::memory_order_relaxed)) {
                    if (system.GPU().Renderer().GetCurrentFrame() > 0) {
                        if (!g_session.first_frame_sent.exchange(true, std::memory_order_acq_rel)) {
                            log_emu("firstFrame rendered");
                            g_session.EmitEvent("firstFrame", "metal-native");
                        }
                    }
                }

                if (status == Core::System::ResultStatus::ShutdownRequested) {
                    break;
                }
                if (status != Core::System::ResultStatus::Success) {
                    const std::string msg =
                        "RunLoop error " + std::to_string(static_cast<uint32_t>(status));
                    log_emu(msg);
                    g_session.EmitEvent("error", msg.c_str());
                    break;
                }
            }
        } catch (const std::exception& e) {
            const std::string msg = std::string("emu_thread exception: ") + e.what();
            log_emu(msg);
            g_session.EmitEvent("error", msg.c_str());
        } catch (...) {
            log_emu("emu_thread unknown exception");
            g_session.EmitEvent("error", "emu_thread unknown exception");
        }

        system.Shutdown();
        g_session.running.store(false, std::memory_order_release);
        g_session.EmitEvent("stopped", "clean");
    });

    return 0;
}

void Core_SetPaused(int paused) {
    const bool p = (paused != 0);
    g_session.paused.store(p, std::memory_order_release);
    {
        std::scoped_lock lock{g_session.pause_mutex};
        g_session.pause_cv.notify_all();
    }
    g_session.EmitEvent(p ? "paused" : "resumed", "");
}

void Core_RequestStop(void) {
    g_session.stop_requested.store(true, std::memory_order_release);
    g_session.paused.store(false, std::memory_order_release);
    {
        std::scoped_lock lock{g_session.pause_mutex};
        g_session.pause_cv.notify_all();
    }
    if (Core::System::GetInstance().IsPoweredOn()) {
        Core::System::GetInstance().RequestShutdown();
    }
}

int Core_Shutdown(uint32_t, char*, size_t) {
    Core_RequestStop();
    std::scoped_lock lock{g_session.lifecycle_mutex};
    if (g_session.emu_thread.joinable()) {
        g_session.emu_thread.join();
    }
    g_session.main_window.reset();
    g_session.secondary_window.reset();
    g_jit_installed.store(false, std::memory_order_release);
    oaknut::g_external_code_allocator = nullptr;
    return 0;
}

int Core_Reset(char* error, size_t capacity) {
    if (!Core::System::GetInstance().IsPoweredOn()) {
        WriteError(error, capacity, "system not powered on");
        return -1;
    }
    Core::System::GetInstance().RequestReset();
    return 0;
}

int Core_SaveStateSlot(uint32_t slot, char* error, size_t capacity) {
    auto& sys = Core::System::GetInstance();
    if (!sys.IsPoweredOn()) {
        WriteError(error, capacity, "system not powered on");
        return -1;
    }
    const bool ok = sys.SendSignal(Core::System::Signal::Save, slot);
    if (!ok) {
        WriteError(error, capacity, "save state signal rejected");
        return -2;
    }
    return 0;
}

int Core_LoadStateSlot(uint32_t slot, char* error, size_t capacity) {
    auto& sys = Core::System::GetInstance();
    if (!sys.IsPoweredOn()) {
        WriteError(error, capacity, "system not powered on");
        return -1;
    }
    const bool ok = sys.SendSignal(Core::System::Signal::Load, slot);
    if (!ok) {
        WriteError(error, capacity, "load state signal rejected");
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
    if (!pressed || !g_session.main_window || view_w <= 0.0f || view_h <= 0.0f) {
        g_input.touch_pressed.store(false, std::memory_order_relaxed);
        return;
    }
    const auto layout = g_session.main_window->CurrentLayout();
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
    g_session.active_scale = clamped;
    Settings::values.resolution_factor.SetValue(static_cast<u32>(clamped));
}

void Core_SetLayoutMode(uint32_t layout_mode, uint8_t swap_screens) {
    Settings::values.swap_screen.SetValue(swap_screens != 0);
    if (g_session.main_window) {
        g_session.main_window->SetLayoutMode(layout_mode, swap_screens != 0);
    }
}

void Core_SetFrameLimit(uint32_t pct) {
    Settings::values.frame_limit.SetValue(pct > 0 ? static_cast<double>(pct) : 0.0);
}

void Core_HandleMemoryWarning(void) {
    if (auto* renderer = g_session.ActiveMetalRenderer()) {
        renderer->HandleMemoryWarning();
    }
}

int Core_GetStats(NeoAzaharMetalStats* out) {
    if (!out || out->size < sizeof(NeoAzaharMetalStats)) {
        return 0;
    }
    auto* renderer = g_session.ActiveMetalRenderer();
    if (!renderer) {
        return 0;
    }
    const auto snap = renderer->LatestPerfSnapshot();
    out->resolution_scale = snap.resolution_scale;
    out->native_fps = snap.native_fps;
    out->emu_speed_pct = snap.emu_speed_pct;
    out->frame_p50_ms = snap.frame_p50_ms;
    out->frame_p95_ms = snap.frame_p95_ms;
    out->frame_p99_ms = snap.frame_p99_ms;
    out->cpu_ms = snap.cpu_ms;
    out->gpu_ms = snap.gpu_ms;
    out->ram_mb = snap.ram_mb;
    out->thermal_state = snap.thermal_state;
    out->flags = (snap.jit_active ? 1u : 0u) | (snap.memoryless_depth ? 2u : 0u);
    out->guest_frames = snap.guest_frames;
    out->presented_frames = snap.presented_frames;
    out->render_passes = snap.render_passes;
    out->draw_calls = snap.draw_calls;
    out->sync_waits = snap.sync_waits;
    out->pso_hits = snap.pso_hits;
    out->pso_compiles = snap.pso_compiles;
    out->binary_archive_hits = snap.binary_archive_hits;
    return 1;
}

const NeoAzaharMetalAPI g_api = {
    sizeof(NeoAzaharMetalAPI),
    NEO_AZAHAR_METAL_ABI_VERSION,
    NEO_AZAHAR_METAL_SOURCE_REVISION,
    "Azahar-Metal-2127.0-rc5",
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
};

} // namespace

extern "C" const NeoAzaharMetalAPI* NeoAzaharMetal_GetAPI(uint32_t version) {
    if (version != NEO_AZAHAR_METAL_ABI_VERSION) {
        return nullptr;
    }
    return &g_api;
}
