// SPDX-License-Identifier: GPL-2.0-or-later
// RewindBox embedded facade for Hinoki (Vita3K) PS Vita Core.
// Pure C++23 so Apple's <MacTypes.h> (Ptr) never collides with Vita3K's Ptr<T>.
// Objective-C++ helpers live in HinokiCoreApple.mm and NeoHinokiFrameHost.mm.
//
// Excludes Hinoki's SwiftUI UI, Azahar 3DS core, Eden Switch core, and
// V3KRamHelper.appex. Never creates an SDL_Window or calls SDL_INIT_VIDEO.

#include "HinokiCoreABI.h"
#include "HinokiCoreApple.h"
#include "NeoHinokiFrameHost.h"

#include "archive.h"
#include "ios/controls/virtual_pad.h"
#include "ios/crash_report.h"
#include "ios/ios_platform.h"
#include "ios/jit/ios_jit.h"
#include "ios/ramhelper/ram_helpers.h"

#include <app/functions.h>
#include <app/session_controller.h>
#include <config/functions.h>
#include <config/settings.h>
#include <config/state.h>
#include <ctrl/functions.h>
#include <ctrl/state.h>
#include <display/state.h>
#include <emuenv/app_launch_request.h>
#include <emuenv/state.h>
#include <mem/functions.h>
#include <modules/module_parent.h>
#include <packages/functions.h>
#include <packages/pkg.h>
#include <renderer/functions.h>
#include <renderer/state.h>
#include <savestate/savestate.h>
#include <touch/functions.h>
#include <touch/state.h>
#include <util/fs.h>
#include <util/log.h>
#include <util/string_utils.h>
#include <util/sysinfo.h>

#define SDL_MAIN_HANDLED
#include <SDL3/SDL_main.h>
#include <SDL3/SDL.h>
#include <fmt/format.h>
#include <mach/mach.h>
#include <os/proc.h>
#include <signal.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <time.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <chrono>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#ifndef NEO_HINOKI_SOURCE_REVISION
#error "NEO_HINOKI_SOURCE_REVISION must be defined by core/target.cmake"
#endif

// Weak frame-swap hook called from vita3k/renderer/src/metal/present.mm.
extern "C" void NeoHinokiNotifyGuestSwap(void);

// TEMPORARY Seg 7 diagnostic probe — remove after IPA 1003 measurement.
namespace ios {
void diag_reset_save_space();
}

namespace {

std::mutex g_mutex;
std::unique_ptr<EmuEnvState> g_emuenv;
std::unique_ptr<app::AppSessionController> g_session;
neo_hinoki::NeoHinokiFrameHost g_frame_host;
Root g_root_paths;
std::string g_storage_root;
std::string g_vita_root;
std::string g_cache_root;
std::string g_resources_root;
bool g_initialized = false;
bool g_sdl_initialized = false;

std::atomic<uint64_t> g_transaction{0};
NeoHinokiEvent g_event = nullptr;
void *g_event_context = nullptr;

std::atomic<uint64_t> g_guest_frames{0};
std::atomic<bool> g_first_frame_reported{false};
std::atomic<bool> g_stop_requested{false};
std::atomic<bool> g_running{false};
std::atomic<bool> g_relaunch_requested{false};
std::string g_pending_restore_path;
std::atomic<uint32_t> g_last_buttons{0};
std::atomic<bool> g_rear_touch{false};
std::string g_active_title_id;

std::thread g_session_thread;
std::vector<std::pair<std::string, std::string>> g_session_settings;

// Saved Hinoki (Vita3K mem + Dynarmic fastmem) fault handlers. Both install
// their SIGSEGV/SIGBUS handlers once per process (static guard / call_once), so
// we swap them out on exit to keep RewindBox's host handlers intact and swap
// them back in on the next Vita launch in the same process.
struct sigaction g_hinoki_segv {};
struct sigaction g_hinoki_bus {};
bool g_hinoki_signals_captured = false;

void copy_str(char *out, size_t cap, const std::string &text) {
    if (!out || cap == 0)
        return;
    const size_t n = std::min(cap - 1, text.size());
    if (n > 0)
        std::memcpy(out, text.data(), n);
    out[n] = '\0';
}

uint64_t uptime_ns() {
    struct timespec ts {};
    if (clock_gettime(CLOCK_UPTIME_RAW, &ts) != 0)
        return 0;
    return static_cast<uint64_t>(ts.tv_sec) * 1000000000ULL + static_cast<uint64_t>(ts.tv_nsec);
}

void emit_event(const char *event, const std::string &message = {}) {
    NeoHinokiEvent cb = nullptr;
    void *ctx = nullptr;
    uint64_t tx = 0;
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        cb = g_event;
        ctx = g_event_context;
        tx = g_transaction.load(std::memory_order_acquire);
    }
    if (cb && tx)
        cb(ctx, tx, event, message.c_str());
}

std::string json_escape(const std::string &input) {
    std::string out;
    out.reserve(input.size() + 8);
    for (unsigned char c : input) {
        switch (c) {
        case '"': out += "\\\""; break;
        case '\\': out += "\\\\"; break;
        case '\b': out += "\\b"; break;
        case '\f': out += "\\f"; break;
        case '\n': out += "\\n"; break;
        case '\r': out += "\\r"; break;
        case '\t': out += "\\t"; break;
        default:
            if (c < 0x20)
                out += fmt::format("\\u{:04x}", c);
            else
                out.push_back(static_cast<char>(c));
        }
    }
    return out;
}

std::string to_lower(std::string s) {
    std::transform(s.begin(), s.end(), s.begin(), [](unsigned char c) {
        return static_cast<char>(std::tolower(c));
    });
    return s;
}

bool parse_bool(const std::string &v, bool fallback) {
    const std::string lower = to_lower(v);
    if (lower == "true" || lower == "1" || lower == "yes" || lower == "on")
        return true;
    if (lower == "false" || lower == "0" || lower == "no" || lower == "off")
        return false;
    return fallback;
}

std::string read_zrif_sidecar(const fs::path &pkg_path) {
    fs::path zrif_path = pkg_path;
    zrif_path.replace_extension(".zrif");
    std::ifstream in(zrif_path);
    if (!in)
        return {};
    std::string line;
    std::getline(in, line);
    while (!line.empty() && (line.back() == '\r' || line.back() == '\n' || line.back() == ' '))
        line.pop_back();
    return line;
}

void flush_vita_log();

void remove_stale_pref_path(const fs::path &config_dir) {
    const fs::path cfg_file = config_dir / "config.yml";
    std::error_code ec;
    if (!fs::is_regular_file(cfg_file, ec))
        return;
    std::ifstream in(cfg_file);
    if (!in)
        return;
    std::vector<std::string> lines;
    std::string line;
    bool removed = false;
    while (std::getline(in, line)) {
        std::string trimmed = line;
        const size_t first = trimmed.find_first_not_of(" \t");
        if (first != std::string::npos)
            trimmed = trimmed.substr(first);
        if (trimmed.rfind("pref-path:", 0) == 0) {
            std::string val = trimmed.substr(std::strlen("pref-path:"));
            const size_t vs = val.find_first_not_of(" \t\"'");
            const size_t ve = val.find_last_not_of(" \t\r\n\"'");
            if (vs != std::string::npos && ve != std::string::npos && ve >= vs)
                val = val.substr(vs, ve - vs + 1);
            else
                val.clear();
            if (!val.empty() && !fs::exists(fs::path(val), ec)) {
                removed = true;
                continue;
            }
        }
        lines.push_back(std::move(line));
    }
    in.close();
    if (!removed)
        return;
    std::ofstream out(cfg_file, std::ios::trunc);
    if (!out)
        return;
    for (const auto &l : lines)
        out << l << '\n';
}

bool ensure_sdl_headless(std::string *error_out = nullptr) {
    if (g_sdl_initialized)
        return true;
    struct InitCtx {
        bool ok = false;
        std::string err;
    } ctx;
    neo_hinoki_apple::run_on_main_sync(
        [](void *opaque) {
            auto *c = static_cast<InitCtx *>(opaque);
            // Embedded inside RewindBox's UIApplication: mark main ready so SDL3
            // permits subsystem initialization without SDL_main owning main().
            SDL_SetMainReady();
            SDL_SetHint(SDL_HINT_AUDIO_CATEGORY, "playback");
            // Never initialize SDL_INIT_VIDEO: RewindBox owns UIApplication,
            // UIWindow, and the CAMetalLayer rendered by Metal/MoltenVK.
            if (!SDL_InitSubSystem(SDL_INIT_EVENTS | SDL_INIT_AUDIO |
                                   SDL_INIT_JOYSTICK | SDL_INIT_GAMEPAD)) {
                c->err = std::string("[Hinoki] SDL_InitSubSystem failed: ") + SDL_GetError();
                c->ok = false;
                return;
            }
            c->ok = true;
        },
        &ctx);
    if (!ctx.ok) {
        LOG_ERROR("{}", ctx.err);
        flush_vita_log();
        neo_hinoki_apple::log_line(ctx.err.c_str());
        if (error_out)
            *error_out = ctx.err;
        return false;
    }
    g_sdl_initialized = true;
    return true;
}

void flush_vita_log() {
    if (auto logger = spdlog::default_logger())
        logger->flush();
}

void apply_session_settings(EmuEnvState &emuenv) {
    auto apply_fields = [&](auto &target) {
        // Safe defaults for iOS / Apple Silicon: native Metal backend.
        target.backend_renderer = "Metal";
        target.audio_backend = "SDL";
        target.audio_volume = 100;
        target.resolution_multiplier = 1.0f;
        target.anisotropic_filtering = 1;
        target.v_sync = true;
        target.high_accuracy = false;
        target.texture_cache = true;
        target.shader_cache = true;
        target.async_pipeline_compilation = true;
        target.stretch_the_display_area = false;
        target.ngs_enable = true;
        target.pstv_mode = false;
        target.cpu_opt = true;
        target.screen_filter = "Bilinear";
        target.memory_mapping = "double-buffer";

        for (const auto &[key, value] : g_session_settings) {
            if (key == "backend-renderer") {
                const std::string lower = to_lower(value);
                target.backend_renderer = (lower == "vulkan") ? "Vulkan" : "Metal";
            } else if (key == "resolution-multiplier") {
                try {
                    target.resolution_multiplier = std::clamp(std::stof(value), 0.5f, 3.0f);
                } catch (...) {}
            } else if (key == "anisotropic-filtering") {
                try {
                    target.anisotropic_filtering = std::clamp(std::stoi(value), 1, 16);
                } catch (...) {}
            } else if (key == "audio-volume") {
                try {
                    target.audio_volume = std::clamp(std::stoi(value), 0, 100);
                } catch (...) {}
            } else if (key == "screen-filter") {
                if (!value.empty())
                    target.screen_filter = value;
            } else if (key == "v-sync") {
                target.v_sync = parse_bool(value, target.v_sync);
            } else if (key == "cpu-opt") {
                target.cpu_opt = parse_bool(value, target.cpu_opt);
            } else if (key == "ngs-enable") {
                target.ngs_enable = parse_bool(value, target.ngs_enable);
            } else if (key == "high-accuracy") {
                target.high_accuracy = parse_bool(value, target.high_accuracy);
            } else if (key == "texture-cache") {
                target.texture_cache = parse_bool(value, target.texture_cache);
            } else if (key == "stretch-display") {
                target.stretch_the_display_area = parse_bool(value, target.stretch_the_display_area);
            } else if (key == "pstv-mode") {
                target.pstv_mode = parse_bool(value, target.pstv_mode);
            } else if (key == "async-pipeline-compilation") {
                target.async_pipeline_compilation = parse_bool(value, target.async_pipeline_compilation);
            } else if (key == "fps-hack") {
                target.fps_hack = parse_bool(value, target.fps_hack);
            }
        }
    };

    apply_fields(emuenv.cfg);
    apply_fields(emuenv.cfg.current_config);

    const bool use_vulkan = (to_lower(emuenv.cfg.backend_renderer) == "vulkan");
    setenv("V3K_RENDERER", use_vulkan ? "vulkan" : "metal", 1);
    emuenv.backend_renderer = use_vulkan ? renderer::Backend::Vulkan : renderer::Backend::Metal;

    // apply_renderer_config() dereferences *emuenv.renderer unconditionally,
    // which is still null during prepare / firmware import before a game boots.
    if (emuenv.renderer)
        app::apply_renderer_config(emuenv);
}

void map_button_bit(uint32_t old_mask, uint32_t new_mask, uint32_t bit, SDL_GamepadButton btn) {
    const bool was = (old_mask & bit) != 0;
    const bool now = (new_mask & bit) != 0;
    if (was != now)
        v3k_pad_set_button(static_cast<int>(btn), now);
}

// ------------------------------------------------------------------ ABI funcs

int api_set_render_layer(void *ca_metal_layer, uint32_t drawable_width,
                         uint32_t drawable_height, char *error, size_t capacity) {
    if (!ca_metal_layer) {
        copy_str(error, capacity, "CAMetalLayer is null");
        return 0;
    }
    std::string resources;
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        resources = g_resources_root.empty()
            ? neo_hinoki_apple::default_resources_root()
            : g_resources_root;
    }
    g_frame_host.set_layer(ca_metal_layer, drawable_width, drawable_height, std::move(resources));
    if (!g_frame_host.has_layer()) {
        copy_str(error, capacity, "Provided render object is not a CAMetalLayer");
        return 0;
    }
    return 1;
}

void api_release_render_layer(void) {
    g_frame_host.clear_layer();
}

int api_prepare(const NeoHinokiConfiguration *config, uint32_t /*timeout_ms*/,
                char *error, size_t capacity) {
    if (!config || config->size < sizeof(NeoHinokiConfiguration)) {
        copy_str(error, capacity, "Invalid NeoHinokiConfiguration");
        return 0;
    }
    if (!config->storage_root || !config->vita_root || !config->cache_root) {
        copy_str(error, capacity, "Storage, vita, or cache root is missing");
        return 0;
    }

    std::lock_guard<std::mutex> lock(g_mutex);
    g_transaction.store(config->transaction, std::memory_order_release);
    g_event = config->event;
    g_event_context = config->context;

    g_session_settings.clear();
    if (config->settings && config->settings_count > 0) {
        for (uint32_t i = 0; i < config->settings_count; ++i) {
            if (config->settings[i].key && config->settings[i].value) {
                g_session_settings.emplace_back(config->settings[i].key,
                                                config->settings[i].value);
            }
        }
    }

    if (g_initialized && g_emuenv) {
        apply_session_settings(*g_emuenv);
        return 1;
    }

    g_storage_root = config->storage_root;
    g_vita_root = config->vita_root;
    g_cache_root = config->cache_root;
    g_resources_root = (config->resources_root && config->resources_root[0])
        ? std::string(config->resources_root)
        : neo_hinoki_apple::default_resources_root();

    try {
        const fs::path storage_path(g_storage_root);
        const fs::path vita_path(g_vita_root);
        const fs::path cache_path(g_cache_root);
        const fs::path resources_path(g_resources_root);

        const std::string diag_log_dir = neo_hinoki_apple::diagnostics_log_root();
        const fs::path log_path = diag_log_dir.empty() ? storage_path : fs::path(diag_log_dir);

        g_root_paths = Root{};
        g_root_paths.set_static_assets_path(resources_path);
        g_root_paths.set_vita_fs_path(vita_path);
        g_root_paths.set_log_path(log_path);
        g_root_paths.set_config_path(storage_path);
        g_root_paths.set_shared_path(storage_path);
        g_root_paths.set_cache_path(cache_path);
        g_root_paths.set_patch_path(storage_path / "patch");

        fs::create_directories(vita_path);
        fs::create_directories(storage_path);
        fs::create_directories(log_path);
        fs::create_directories(cache_path);
        fs::create_directories(log_path / "shaderlog");
        fs::create_directories(log_path / "texturelog");
        fs::create_directories(storage_path / "patch");
        fs::create_directories(storage_path / "textures");

        ios::crash::init(g_storage_root);
        if (logging::init(g_root_paths, false) != Success) {
            copy_str(error, capacity, "Vita3K logging::init failed");
            return 0;
        }

        // Raise open-file limit above iOS's 256 default (games keep archives open).
        {
            rlimit limit{};
            if (getrlimit(RLIMIT_NOFILE, &limit) == 0) {
                const rlim_t wanted = std::min<rlim_t>(limit.rlim_max, 8192);
                if (limit.rlim_cur < wanted) {
                    const rlim_t before = limit.rlim_cur;
                    limit.rlim_cur = wanted;
                    if (setrlimit(RLIMIT_NOFILE, &limit) == 0)
                        LOG_INFO("Open file limit raised from {} to {}",
                                 static_cast<uint64_t>(before), static_cast<uint64_t>(wanted));
                }
            }
        }

        // Drop stale pref-path left by a previous container UUID across IPA reinstalls.
        remove_stale_pref_path(storage_path);

        auto emuenv = std::make_unique<EmuEnvState>();
        Config cfg{};
        char arg0[] = "hinoki";
        char *argv[] = { arg0, nullptr };
        if (config::init_config(cfg, 1, argv, g_root_paths, false) != Success) {
            copy_str(error, capacity, "Vita3K config::init_config failed");
            return 0;
        }
        cfg.set_vita_fs_path(vita_path);
        if (cfg.log_level < static_cast<int>(spdlog::level::info)) {
            cfg.log_level = static_cast<int>(spdlog::level::info);
            logging::set_level(spdlog::level::info);
        }

        if (!app::init(*emuenv, cfg, g_root_paths)) {
            copy_str(error, capacity, "Vita3K app::init failed");
            return 0;
        }

        try {
            emuenv->vulkan_device_info =
                std::make_unique<renderer::VulkanDeviceInfo>(renderer::enumerate_vulkan_devices());
        } catch (const std::exception &ex) {
            LOG_WARN("Vulkan device enumeration skipped: {}", ex.what());
            emuenv->vulkan_device_info = std::make_unique<renderer::VulkanDeviceInfo>();
        } catch (...) {
            LOG_WARN("Vulkan device enumeration skipped: unknown exception");
            emuenv->vulkan_device_info = std::make_unique<renderer::VulkanDeviceInfo>();
        }

        init_libraries(*emuenv);
        app::init_apps_list(*emuenv);
        app::load_users(*emuenv);
        if (!app::ensure_current_user(*emuenv)) {
            copy_str(error, capacity, "Vita3K app::ensure_current_user failed");
            return 0;
        }

        g_session = std::make_unique<app::AppSessionController>(*emuenv);
        g_emuenv = std::move(emuenv);
        apply_session_settings(*g_emuenv);
        g_initialized = true;
        LOG_INFO("HinokiCore prepared. vita_fs_path='{}' log_path='{}' backend='{}'",
                 g_emuenv->vita_fs_path.string(), log_path.string(), g_emuenv->cfg.backend_renderer);
        flush_vita_log();
        return 1;
    } catch (const std::exception &ex) {
        copy_str(error, capacity, std::string("Hinoki prepare exception: ") + ex.what());
        return 0;
    } catch (...) {
        copy_str(error, capacity, "Hinoki prepare unknown exception");
        return 0;
    }
}

uint32_t api_jit_state(void) {
    uint32_t bits = 0;
    int major = 0;
    char version[32]{};
    size_t size = sizeof(version);
    if (sysctlbyname("kern.osproductversion", version, &size, nullptr, 0) == 0)
        major = std::atoi(version);

    const bool attached = ios::debugger_attached();
    const bool debugged = ios::jit_capability_enabled();
    const bool pool_ready = ios::jit_pool_ready();
    const bool unanswered = ios::jit_request_unanswered();

    if (attached) bits |= NEO_HINOKI_JIT_TOOL_ATTACHED;
    if (debugged) bits |= NEO_HINOKI_JIT_CS_DEBUGGED;
    if (pool_ready) bits |= NEO_HINOKI_JIT_POOL_READY;
    if (unanswered) bits |= NEO_HINOKI_JIT_REQUEST_UNANSWERED;

    if (major >= 26) {
        if (!pool_ready)
            bits |= NEO_HINOKI_JIT_NEEDS_TOOL;
    } else if (!debugged) {
        bits |= NEO_HINOKI_JIT_NEEDS_TOOL;
    }
    return bits;
}

int api_prepare_jit_pool(char *error, size_t capacity) {
    if (ios::jit_pool_ready())
        return 1;
    // Do not call ios::install_fatal_signal_logger() globally so RewindBox's
    // own fault handlers remain intact.
    const bool ok = ios::prepare_jit_pool();
    if (!ok) {
        copy_str(error, capacity, ios::jit_status_text());
        return 0;
    }
    return 1;
}

void run_session_loop(std::string title_id) {
    EmuEnvState *emuenv = nullptr;
    app::AppSessionController *session = nullptr;
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        emuenv = g_emuenv.get();
        session = g_session.get();
    }
    if (!emuenv || !session) {
        emit_event("error", "HinokiCore not prepared");
        g_running.store(false, std::memory_order_release);
        return;
    }

    ::ios::diag_reset_save_space();
    LOG_INFO("Starting PS Vita session loop for title '{}'", title_id);
    flush_vita_log();
    v3k_pad_attach();
    refresh_controllers(emuenv->ctrl, *emuenv);

    struct sigaction prev_segv {};
    struct sigaction prev_bus {};
    sigaction(SIGSEGV, nullptr, &prev_segv);
    sigaction(SIGBUS, nullptr, &prev_bus);
    if (g_hinoki_signals_captured) {
        sigaction(SIGSEGV, &g_hinoki_segv, nullptr);
        sigaction(SIGBUS, &g_hinoki_bus, nullptr);
    }

    bool runtime_initialized_any = false;
    bool launch_failed = false;
    AppLaunchRequest next_request{};
    next_request.app_path = title_id;
    next_request.reason = AppLaunchReason::User;
    do {
        g_relaunch_requested.store(false, std::memory_order_release);
        g_stop_requested.store(false, std::memory_order_release);
        g_first_frame_reported.store(false, std::memory_order_release);
        g_guest_frames.store(0, std::memory_order_release);

        std::string restore_path;
        {
            std::lock_guard<std::mutex> lock(g_mutex);
            restore_path = std::move(g_pending_restore_path);
            g_pending_restore_path.clear();
        }
        if (!restore_path.empty()) {
            next_request.app_path = title_id;
            next_request.reason = AppLaunchReason::User;
            next_request.restore_state_path = restore_path;
        }

        // Reserve guest address range before renderer/runtime allocation (matches main_ios.cpp).
        if (!prereserve_guest_memory()) {
            LOG_WARN("prereserve_guest_memory() returned false");
            flush_vita_log();
        }

        AppLaunchRequest request = next_request;
        next_request = AppLaunchRequest{};
        next_request.app_path = title_id;
        next_request.reason = AppLaunchReason::User;

        if (!session->begin_launch(request)) {
            const std::string detail = "Failed to begin PS Vita launch for " + request.app_path;
            LOG_ERROR("{}", detail);
            flush_vita_log();
            emit_event("error", detail);
            launch_failed = true;
            break;
        }
        LOG_INFO("begin_launch ok for '{}'", request.app_path);
        flush_vita_log();

        if (!session->initialize_renderer(g_frame_host)) {
            session->stop(app::AppSessionStopReason::LaunchFailure);
            const std::string detail = "Failed to initialize PS Vita renderer";
            LOG_ERROR("{}", detail);
            flush_vita_log();
            emit_event("error", detail);
            launch_failed = true;
            break;
        }
        LOG_INFO("initialize_renderer ok");
        flush_vita_log();

        if (!session->initialize_runtime()) {
            session->stop(app::AppSessionStopReason::LaunchFailure);
            const std::string detail = "Failed to initialize PS Vita runtime";
            LOG_ERROR("{}", detail);
            flush_vita_log();
            emit_event("error", detail);
            launch_failed = true;
            break;
        }
        runtime_initialized_any = true;
        LOG_INFO("initialize_runtime ok");
        flush_vita_log();

        if (!session->load_and_run()) {
            const std::string detail = !session->last_restore_error.empty()
                ? session->last_restore_error
                : ("Failed to load or start PS Vita title " + request.app_path);
            session->stop(app::AppSessionStopReason::LaunchFailure);
            LOG_ERROR("{}", detail);
            flush_vita_log();
            emit_event("error", detail);
            launch_failed = true;
            break;
        }
        LOG_INFO("load_and_run ok for '{}'", request.app_path);
        flush_vita_log();

        {
            std::lock_guard<std::mutex> lock(g_mutex);
            g_active_title_id = request.app_path;
        }
        ios::crash::session_started(request.app_path, emuenv->current_app_title);

        while (!g_stop_requested.load(std::memory_order_acquire) && !session->stop_requested()) {
            SDL_Event event;
            while (SDL_PollEvent(&event)) {
                switch (event.type) {
                case SDL_EVENT_QUIT:
                    g_stop_requested.store(true, std::memory_order_release);
                    break;
                case SDL_EVENT_GAMEPAD_ADDED:
                case SDL_EVENT_GAMEPAD_REMOVED:
                    refresh_controllers(emuenv->ctrl, *emuenv);
                    break;
                case SDL_EVENT_WILL_ENTER_BACKGROUND:
                    session->set_pause_reason(app::AppSessionPauseReason::Background, true);
                    if (emuenv->renderer)
                        emuenv->renderer->save_caches();
                    break;
                case SDL_EVENT_DID_ENTER_FOREGROUND:
                    session->set_pause_reason(app::AppSessionPauseReason::Background, false);
                    break;
                default:
                    break;
                }
            }
            if (auto pending = emuenv->take_app_launch_request()) {
                if (pending->reason == AppLaunchReason::ProcessExit) {
                    LOG_INFO("PS Vita app requested process exit (code {})", pending->exit_code);
                    flush_vita_log();
                    g_stop_requested.store(true, std::memory_order_release);
                    break;
                }
                LOG_INFO("PS Vita app requested in-process relaunch: '{}'", pending->self_path);
                flush_vita_log();
                next_request = std::move(*pending);
                g_relaunch_requested.store(true, std::memory_order_release);
                break;
            }
            touch_vsync_update(*emuenv);
            if (!session->is_running())
                break;
            std::this_thread::sleep_for(std::chrono::milliseconds(4));
        }

        const bool relaunch = g_relaunch_requested.load(std::memory_order_acquire);
        LOG_INFO("Stopping PS Vita session for '{}' (relaunch={})", request.app_path, relaunch);
        flush_vita_log();
        session->stop(relaunch ? app::AppSessionStopReason::Relaunch
                               : app::AppSessionStopReason::UserRequest);
        ios::crash::session_ended_of(request.app_path);
        v3k_pad_release_all();
    } while (g_relaunch_requested.load(std::memory_order_acquire));

    v3k_pad_detach();
    emuenv->ctrl.overlay_mouse.pressed.store(false, std::memory_order_relaxed);
    if (runtime_initialized_any) {
        sigaction(SIGSEGV, nullptr, &g_hinoki_segv);
        sigaction(SIGBUS, nullptr, &g_hinoki_bus);
        g_hinoki_signals_captured = true;
    }
    sigaction(SIGSEGV, &prev_segv, nullptr);
    sigaction(SIGBUS, &prev_bus, nullptr);
    g_running.store(false, std::memory_order_release);
    if (!launch_failed)
        emit_event("stopped", "");
}

int api_boot_title(const char *title_id, uint32_t /*timeout_ms*/,
                   char *error, size_t capacity) {
    if (!title_id || !title_id[0]) {
        copy_str(error, capacity, "Empty PS Vita title ID");
        return 0;
    }
    if (!g_initialized || !g_emuenv || !g_session) {
        copy_str(error, capacity, "HinokiCore is not prepared");
        return 0;
    }
    if (!g_frame_host.has_layer()) {
        copy_str(error, capacity, "CAMetalLayer is not attached");
        return 0;
    }
    if (g_running.load(std::memory_order_acquire)) {
        copy_str(error, capacity, "A PS Vita session is already running");
        return 0;
    }
    if (!ios::jit_available()) {
        copy_str(error, capacity, ios::jit_status_text());
        return 0;
    }
    std::string sdl_err;
    if (!ensure_sdl_headless(&sdl_err)) {
        copy_str(error, capacity,
                 sdl_err.empty() ? "SDL audio/input subsystem initialization failed" : sdl_err);
        return 0;
    }
    if (g_session_thread.joinable())
        g_session_thread.join();

    // Fresh session controller per launch (matches main_ios.cpp).
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        g_session = std::make_unique<app::AppSessionController>(*g_emuenv);
    }

    g_running.store(true, std::memory_order_release);
    std::string tid(title_id);
    g_session_thread = std::thread([tid]() {
        run_session_loop(tid);
    });
    return 1;
}

void api_set_paused(int paused) {
    app::AppSessionController *session = nullptr;
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        session = g_session.get();
    }
    if (!session)
        return;
    const bool p = paused != 0;
    session->set_pause_reason(app::AppSessionPauseReason::Menu, p);
    emit_event(p ? "paused" : "resumed", "");
}

void api_request_stop(void) {
    g_relaunch_requested.store(false, std::memory_order_release);
    g_stop_requested.store(true, std::memory_order_release);
    app::AppSessionController *session = nullptr;
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        session = g_session.get();
    }
    if (session)
        session->request_stop();
}

int api_shutdown(uint32_t /*timeout_ms*/, char * /*error*/, size_t /*capacity*/) {
    api_request_stop();
    if (g_session_thread.joinable())
        g_session_thread.join();
    g_running.store(false, std::memory_order_release);
    return 1;
}

void api_set_buttons(uint32_t mask) {
    const uint32_t prev = g_last_buttons.exchange(mask, std::memory_order_acq_rel);
    if (prev == mask)
        return;
    map_button_bit(prev, mask, NEO_HINOKI_BTN_SELECT, SDL_GAMEPAD_BUTTON_BACK);
    map_button_bit(prev, mask, NEO_HINOKI_BTN_START, SDL_GAMEPAD_BUTTON_START);
    map_button_bit(prev, mask, NEO_HINOKI_BTN_UP, SDL_GAMEPAD_BUTTON_DPAD_UP);
    map_button_bit(prev, mask, NEO_HINOKI_BTN_DOWN, SDL_GAMEPAD_BUTTON_DPAD_DOWN);
    map_button_bit(prev, mask, NEO_HINOKI_BTN_LEFT, SDL_GAMEPAD_BUTTON_DPAD_LEFT);
    map_button_bit(prev, mask, NEO_HINOKI_BTN_RIGHT, SDL_GAMEPAD_BUTTON_DPAD_RIGHT);
    map_button_bit(prev, mask, NEO_HINOKI_BTN_L1, SDL_GAMEPAD_BUTTON_LEFT_SHOULDER);
    map_button_bit(prev, mask, NEO_HINOKI_BTN_R1, SDL_GAMEPAD_BUTTON_RIGHT_SHOULDER);
    map_button_bit(prev, mask, NEO_HINOKI_BTN_L3, SDL_GAMEPAD_BUTTON_LEFT_STICK);
    map_button_bit(prev, mask, NEO_HINOKI_BTN_R3, SDL_GAMEPAD_BUTTON_RIGHT_STICK);
    map_button_bit(prev, mask, NEO_HINOKI_BTN_CROSS, SDL_GAMEPAD_BUTTON_SOUTH);
    map_button_bit(prev, mask, NEO_HINOKI_BTN_CIRCLE, SDL_GAMEPAD_BUTTON_EAST);
    map_button_bit(prev, mask, NEO_HINOKI_BTN_SQUARE, SDL_GAMEPAD_BUTTON_WEST);
    map_button_bit(prev, mask, NEO_HINOKI_BTN_TRIANGLE, SDL_GAMEPAD_BUTTON_NORTH);
    map_button_bit(prev, mask, NEO_HINOKI_BTN_PS, SDL_GAMEPAD_BUTTON_GUIDE);
}

void api_set_axes(float lx, float ly, float rx, float ry) {
    v3k_pad_set_axis(static_cast<int>(SDL_GAMEPAD_AXIS_LEFTX), std::clamp(lx, -1.0f, 1.0f));
    v3k_pad_set_axis(static_cast<int>(SDL_GAMEPAD_AXIS_LEFTY), std::clamp(ly, -1.0f, 1.0f));
    v3k_pad_set_axis(static_cast<int>(SDL_GAMEPAD_AXIS_RIGHTX), std::clamp(rx, -1.0f, 1.0f));
    v3k_pad_set_axis(static_cast<int>(SDL_GAMEPAD_AXIS_RIGHTY), std::clamp(ry, -1.0f, 1.0f));
}

void api_inject_touch(int port, int phase, uint64_t finger_id, float x, float y) {
    if (!g_emuenv || !g_running.load(std::memory_order_acquire))
        return;
    set_rear_touchscreen(g_emuenv->touch, port == NEO_HINOKI_TOUCH_PORT_REAR);
    SDL_TouchFingerEvent ev{};
    switch (phase) {
    case NEO_HINOKI_TOUCH_DOWN: ev.type = SDL_EVENT_FINGER_DOWN; break;
    case NEO_HINOKI_TOUCH_MOVE: ev.type = SDL_EVENT_FINGER_MOTION; break;
    case NEO_HINOKI_TOUCH_UP: ev.type = SDL_EVENT_FINGER_UP; break;
    default: ev.type = SDL_EVENT_FINGER_CANCELED; break;
    }
    ev.touchID = 1;
    ev.fingerID = static_cast<SDL_FingerID>(finger_id);
    ev.x = std::clamp(x, 0.0f, 1.0f);
    ev.y = std::clamp(y, 0.0f, 1.0f);
    ev.pressure = (phase == NEO_HINOKI_TOUCH_UP || phase == NEO_HINOKI_TOUCH_CANCEL) ? 0.0f : 1.0f;
    handle_touch_event(g_emuenv->touch, ev);

    if (port == NEO_HINOKI_TOUCH_PORT_FRONT) {
        const auto &display = g_emuenv->display;
        auto &mouse = g_emuenv->ctrl.overlay_mouse;
        if (display.viewport_w > 0 && display.viewport_h > 0 &&
            display.viewport_drawable_w > 0 && display.viewport_drawable_h > 0) {
            const float dx = ev.x * display.viewport_drawable_w;
            const float dy = ev.y * display.viewport_drawable_h;
            mouse.x.store((dx - display.viewport_x) * 960.f / display.viewport_w,
                          std::memory_order_relaxed);
            mouse.y.store((dy - display.viewport_y) * 544.f / display.viewport_h,
                          std::memory_order_relaxed);
        } else {
            mouse.x.store(ev.x * 960.f, std::memory_order_relaxed);
            mouse.y.store(ev.y * 544.f, std::memory_order_relaxed);
        }
        mouse.pressed.store(phase == NEO_HINOKI_TOUCH_DOWN || phase == NEO_HINOKI_TOUCH_MOVE,
                            std::memory_order_relaxed);
    }
}

void api_set_rear_touch(int enabled) {
    g_rear_touch.store(enabled != 0, std::memory_order_release);
    if (g_emuenv)
        set_rear_touchscreen(g_emuenv->touch, enabled != 0);
}

int api_get_stats(NeoHinokiStats *out) {
    if (!out || out->size < sizeof(NeoHinokiStats))
        return 0;
    out->reserved = 0;
    const uint64_t metal_swaps = g_guest_frames.load(std::memory_order_relaxed);
    const uint64_t display_frames = g_emuenv
        ? g_emuenv->display.frames_set.load(std::memory_order_relaxed)
        : 0;
    out->guest_frames = (metal_swaps > 0) ? metal_swaps : display_frames;
    out->sample_ns = uptime_ns();
    return 1;
}

int api_firmware_installed(void) {
    if (!g_emuenv)
        return 0;
    return app::has_firmware_installed(*g_emuenv) ? 1 : 0;
}

int api_install_content(const char *path, const char *zrif,
                        NeoHinokiProgress progress, void *context,
                        char *out_message, size_t capacity) {
    if (!path || !path[0]) {
        copy_str(out_message, capacity, "Empty content path");
        return 0;
    }
    if (!g_emuenv) {
        copy_str(out_message, capacity, "HinokiCore is not prepared");
        return 0;
    }

    const fs::path input(path);
    const fs::path vita_root = g_emuenv->vita_fs_path.empty()
        ? g_emuenv->cfg.get_vita_fs_path()
        : g_emuenv->vita_fs_path;
    std::error_code ec;
    const bool is_dir = fs::is_directory(input, ec);
    const bool is_file = !is_dir && fs::is_regular_file(input, ec);
    if (!is_dir && !is_file) {
        LOG_ERROR("Content file not found or unreadable: '{}'", input.string());
        flush_vita_log();
        copy_str(out_message, capacity, "Content file not found or unreadable");
        return 0;
    }

    const std::string ext = to_lower(input.extension().string());

    auto report_float = [progress, context](float pct) {
        if (progress)
            progress(context, std::clamp(pct, 0.0f, 100.0f));
    };

    try {
        if (ext == ".pup") {
            const auto fw_before = app::get_firmware_state(*g_emuenv);
            LOG_INFO("Installing PS Vita firmware PUP: '{}' -> '{}'",
                     input.string(), vita_root.string());
            flush_vita_log();
            const auto res = install_pup(
                vita_root, input,
                [&report_float](uint32_t pct) { report_float(static_cast<float>(pct)); });
            const auto fw_after = app::get_firmware_state(*g_emuenv);
            const bool installed_font_pkg = fw_after.font_package;
            const bool installed_main_fw = !fw_before.main_firmware && fw_after.main_firmware;
            if (res.empty() && !installed_font_pkg && !installed_main_fw) {
                LOG_ERROR("PS Vita firmware installation failed for '{}' (main_fw={}, font_pkg={})",
                          input.string(), fw_after.main_firmware, fw_after.font_package);
                flush_vita_log();
                copy_str(out_message, capacity, "PS Vita firmware installation failed");
                return 0;
            }
            const std::string msg = !res.empty()
                ? ("Firmware installed: " + res)
                : (installed_font_pkg ? "PS Vita font package installed" : "Firmware installed");
            LOG_INFO("PS Vita PUP installed: version='{}' main_fw={} font_pkg={}",
                     res, fw_after.main_firmware, fw_after.font_package);
            flush_vita_log();
            copy_str(out_message, capacity, msg);
            return 1;
        }
        if (ext == ".vpk" || ext == ".zip") {
            LOG_INFO("Installing PS Vita archive: '{}'", input.string());
            flush_vita_log();
            const auto reinstall = [](const std::string &, const std::string &) { return true; };
            const auto contents = install_archive(
                *g_emuenv, input,
                [&report_float](const ArchiveContents &p) {
                    if (p.progress)
                        report_float(*p.progress);
                },
                reinstall);
            const bool any_ok = std::any_of(contents.begin(), contents.end(),
                                            [](const auto &c) { return c.state; });
            if (!any_ok) {
                std::string err = "Archive install failed";
                for (const auto &c : contents) {
                    if (!c.error.empty()) {
                        err = c.error;
                        break;
                    }
                }
                LOG_ERROR("Archive install failed for '{}': {}", input.string(), err);
                flush_vita_log();
                copy_str(out_message, capacity, err);
                return 0;
            }
            app::scan_apps(*g_emuenv);
            LOG_INFO("Installed archive: '{}'", input.string());
            flush_vita_log();
            copy_str(out_message, capacity, "Installed archive");
            return 1;
        }
        if (ext == ".pkg") {
            LOG_INFO("Installing PS Vita PKG: '{}'", input.string());
            flush_vita_log();
            std::string zrif_str = (zrif && zrif[0]) ? std::string(zrif) : read_zrif_sidecar(input);
            if (zrif_str.empty())
                zrif_str = find_pkg_zrif(input, vita_root);
            const bool ok = install_pkg(input, *g_emuenv, zrif_str, report_float);
            if (!ok) {
                LOG_ERROR("PKG install failed for '{}' (check license/zRIF)", input.string());
                flush_vita_log();
                copy_str(out_message, capacity, "PKG install failed (check license/zRIF)");
                return 0;
            }
            app::scan_apps(*g_emuenv);
            LOG_INFO("Installed PKG: '{}'", input.string());
            flush_vita_log();
            copy_str(out_message, capacity, "Installed PKG");
            return 1;
        }
        if (is_dir) {
            app::scan_apps(*g_emuenv);
            LOG_INFO("Scanned folder: '{}'", input.string());
            flush_vita_log();
            copy_str(out_message, capacity, "Scanned folder");
            return 1;
        }
        LOG_ERROR("Unsupported PS Vita content format: '{}'", ext);
        flush_vita_log();
        copy_str(out_message, capacity, "Unsupported PS Vita content format: " + ext);
        return 0;
    } catch (const std::exception &ex) {
        LOG_ERROR("Install error: {}", ex.what());
        flush_vita_log();
        copy_str(out_message, capacity, std::string("Install error: ") + ex.what());
        return 0;
    } catch (...) {
        LOG_ERROR("Install error: unknown C++ exception");
        flush_vita_log();
        copy_str(out_message, capacity, "Install error: unknown exception");
        return 0;
    }
}

int api_install_zrif(const char *zrif, char *out_message, size_t capacity) {
    if (!zrif || !zrif[0] || !g_emuenv) {
        copy_str(out_message, capacity, "Invalid zRIF or core not prepared");
        return 0;
    }
    copy_str(out_message, capacity, "zRIF registered for PKG installation");
    return 1;
}

int api_installed_apps_json(char *out_json, size_t capacity) {
    if (!out_json || capacity < 3)
        return 0;
    if (!g_emuenv) {
        copy_str(out_json, capacity, "[]");
        return 1;
    }
    app::scan_apps(*g_emuenv);
    const auto apps = app::get_apps(*g_emuenv);
    std::string json = "[";
    bool first = true;
    for (const auto &entry : apps) {
        if (entry.title_id.empty())
            continue;
        if (!first)
            json += ",";
        first = false;
        json += "{\"titleId\":\"" + json_escape(entry.title_id) +
                "\",\"title\":\"" + json_escape(entry.title) +
                "\",\"appVer\":\"" + json_escape(entry.app_ver) + "\"}";
    }
    json += "]";
    if (json.size() + 1 > capacity)
        return 0;
    copy_str(out_json, capacity, json);
    return 1;
}

int api_save_state(int slot, char *error, size_t capacity) {
    std::string title_id;
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        title_id = g_active_title_id;
    }
    if (!g_emuenv || !g_running.load(std::memory_order_acquire) || title_id.empty()) {
        copy_str(error, capacity, "No running PS Vita game");
        return 0;
    }
    const fs::path state_dir = fs::path(g_storage_root) / "savestates" / title_id;
    fs::create_directories(state_dir);
    const fs::path path = state_dir / fmt::format("slot-{}.vss", std::clamp(slot, 0, 9));
    const auto result = savestate::save(*g_emuenv, path, NEO_HINOKI_SOURCE_REVISION);
    if (!result.ok) {
        copy_str(error, capacity, result.error.empty() ? "Save state failed" : result.error);
        return 0;
    }
    return 1;
}

int api_load_state(int slot, char *error, size_t capacity) {
    std::string title_id;
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        title_id = g_active_title_id;
    }
    if (!g_emuenv || title_id.empty()) {
        copy_str(error, capacity, "No active PS Vita title");
        return 0;
    }
    const fs::path path = fs::path(g_storage_root) / "savestates" / title_id /
                          fmt::format("slot-{}.vss", std::clamp(slot, 0, 9));
    if (!fs::is_regular_file(path)) {
        copy_str(error, capacity, "Save state slot is empty");
        return 0;
    }
    if (!g_running.load(std::memory_order_acquire) || !g_session) {
        copy_str(error, capacity, "Start the game before restoring a save state");
        return 0;
    }
    // Hinoki's savestate::restore runs during load_and_run() after module load
    // and render-thread start, never against a live guest.
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        g_pending_restore_path = path.string();
    }
    g_relaunch_requested.store(true, std::memory_order_release);
    g_session->request_stop();
    return 1;
}

const NeoHinokiAPI g_api = {
    sizeof(NeoHinokiAPI),
    NEO_HINOKI_ABI_VERSION,
    NEO_HINOKI_SOURCE_REVISION,
    api_set_render_layer,
    api_release_render_layer,
    api_prepare,
    api_jit_state,
    api_prepare_jit_pool,
    api_boot_title,
    api_set_paused,
    api_request_stop,
    api_shutdown,
    api_set_buttons,
    api_set_axes,
    api_inject_touch,
    api_set_rear_touch,
    api_get_stats,
    api_firmware_installed,
    api_install_content,
    api_install_zrif,
    api_installed_apps_json,
    api_save_state,
    api_load_state,
};

} // namespace

// ------------------------------------------------------------------ Weak swap hook

extern "C" void NeoHinokiNotifyGuestSwap(void) {
    const uint64_t count = g_guest_frames.fetch_add(1, std::memory_order_relaxed) + 1;
    bool expected = false;
    if (count == 1 && g_first_frame_reported.compare_exchange_strong(expected, true)) {
        emit_event("firstFrame", "");
    }
}

// ------------------------------------------------------------------ Minimal C stubs
// Referenced unconditionally by Vita3K audio/iOS code; hidden by exports.txt.
extern "C" {

void v3k_recover_audio(void) {}
void v3k_audio_device_opened(void) {}
void v3k_audio_device_closed(void) {}
void v3k_pipeline_warmup_started(unsigned) {}
void v3k_trophy_unlocked(const char *, const char *, int, const uint8_t *, uint32_t) {}

bool v3k_ram_helpers_enabled(void) { return false; }
bool v3k_ram_helpers_bundled(void) { return false; }
bool v3k_ram_helpers_in_livecontainer(void) { return false; }
int v3k_ram_helpers_container_setup(void) { return V3K_RAM_SETUP_STANDALONE; }
const char *v3k_ram_helpers_container_hint(void) { return ""; }
const char *v3k_ram_helpers_reinstall_hint(void) { return ""; }
uint64_t v3k_ram_helpers_back(void *, uint64_t, bool) { return 0; }
bool v3k_ram_helpers_unbacked(size_t, void **, uint64_t *) { return false; }
bool v3k_ram_helpers_ready_for(uint64_t) { return false; }
bool v3k_ram_helpers_lend_more(void *, uint64_t) { return false; }
void v3k_ram_helpers_prepare(void) {}
bool v3k_ram_helpers_enabled_switch(void) { return false; }
uint64_t v3k_ram_helpers_back_switch(void *, uint64_t, bool) { return 0; }
void v3k_ram_helpers_game_ended_switch(void) {}
void v3k_ram_helpers_game_ended(void) {}
uint32_t v3k_ram_helpers_live(void) { return 0; }
uint64_t v3k_ram_helpers_backed(void) { return 0; }
uint64_t v3k_ram_helpers_in_use(void) { return 0; }
uint64_t v3k_ram_helpers_probe(void) { return 0; }
const char *v3k_ram_helpers_status(void) { return ""; }

uint64_t v3k_memory_footprint(void) {
    task_vm_info_data_t vm{};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, reinterpret_cast<task_info_t>(&vm), &count) == KERN_SUCCESS)
        return vm.phys_footprint;
    return 0;
}

uint64_t v3k_memory_available(void) {
    return static_cast<uint64_t>(os_proc_available_memory());
}

uint64_t v3k_memory_physical(void) {
    uint64_t mem = 0;
    size_t len = sizeof(mem);
    if (sysctlbyname("hw.memsize", &mem, &len, nullptr, 0) == 0)
        return mem;
    return 0;
}

bool v3k_extended_address_space(void) { return false; }
uint64_t v3k_largest_free_address_mib(void) { return 0; }

} // extern "C"

// ------------------------------------------------------------------ Minimal ios:: stubs
// Symbols normally implemented in Hinoki's SwiftUI app layer (ios_platform.mm)
// that core Vita3K translation units may reference.
namespace ios {

std::string get_documents_path() { return g_storage_root; }
std::string get_bundle_resources_path() {
    return g_resources_root.empty()
        ? neo_hinoki_apple::default_resources_root()
        : g_resources_root;
}
std::string get_os_version() { return neo_hinoki_apple::os_version_string(); }
std::string get_device_model() {
    char model[64]{};
    size_t len = sizeof(model);
    if (sysctlbyname("hw.machine", model, &len, nullptr, 0) == 0)
        return model;
    return "iPhone";
}
bool is_jit_enabled() { return jit_available(); }
std::string run_library_until_launch() { return {}; }
void set_pending_restore(const std::string &) {}
std::string take_pending_restore() { return {}; }
void set_pending_relaunch(const std::string &) {}
std::string resolve_custom_storage(std::string &) { return {}; }
void set_screen_always_on(bool on) { neo_hinoki_apple::set_screen_always_on(on); }
void retire_sdl_window(void *) {}
void set_vita_high_refresh(bool) {}
void observe_app_state() {}
bool app_in_background() { return false; }
unsigned memory_warning_count() { return 0; }
void set_activity_callback(void (*)(bool)) {}
void set_background_callback(void (*)(bool)) {}
bool trim_in_background_enabled() { return false; }
std::string configure_audio_session() { return "managed by RewindBox host"; }
std::string game_audio_started() { return "managed by RewindBox host"; }
void game_audio_ended() {}
void set_pending_launch(const std::string &) {}
bool download(const std::string &, std::string &, std::string &error) {
    error = "network downloads disabled inside embedded HinokiCore";
    return false;
}
ProcessStats process_stats() {
    ProcessStats s{};
    s.memory_available = v3k_memory_available();
    s.memory_used = v3k_memory_footprint();
    return s;
}
bool volume_capacity(const std::string &path, uint64_t &total, uint64_t &available) {
    return neo_hinoki_apple::volume_capacity(path, total, available);
}

// TEMPORARY Seg 7 diagnostic probe — remove after IPA 1003 measurement.
namespace {
struct SaveSpaceDiag {
    uint32_t get_quota_calls = 0;
    uint32_t last_quota_has_sfo = 0;
    uint32_t last_quota_null_mask = 0;
    uint32_t last_quota_kib = 0;
    uint32_t last_used_kib = 0;

    uint32_t get_devinfo_calls = 0;
    std::string last_devinfo_dev;
    int32_t last_devinfo_rc = 0;
    uint64_t last_devinfo_free = 0;
    uint64_t last_devinfo_max = 0;

    uint32_t devctl_calls = 0;
    std::string last_devctl_dev;
    int32_t last_devctl_cmd = 0;
    int32_t last_devctl_rc = 0;
    uint64_t last_devctl_free = 0;
    uint64_t last_devctl_max = 0;

    uint32_t slot_get_param_calls = 0;
    int32_t last_slot_get_param_rc = 0;
    uint32_t slot_search_calls = 0;
    int32_t last_slot_search_rc = 0;
    uint32_t last_slot_search_hits = 0;
    uint32_t data_save_calls = 0;
    int32_t last_data_save_rc = 0;
    uint32_t last_data_save_files = 0;
    uint32_t appmgr_save_calls = 0;
    int32_t last_appmgr_save_rc = 0;
    uint32_t last_appmgr_save_files = 0;
    uint32_t slot_create_calls = 0;
    int32_t last_slot_create_rc = 0;
};
std::mutex g_diag_mutex;
SaveSpaceDiag g_diag;
} // namespace

__attribute__((visibility("hidden"))) void diag_reset_save_space() {
    std::lock_guard<std::mutex> lock(g_diag_mutex);
    g_diag = SaveSpaceDiag{};
}

__attribute__((visibility("hidden"))) void diag_note_quota(
    uint32_t has_sfo, uint32_t null_mask, uint32_t quota_kib, uint32_t used_kib) {
    std::lock_guard<std::mutex> lock(g_diag_mutex);
    g_diag.get_quota_calls++;
    g_diag.last_quota_has_sfo = has_sfo;
    g_diag.last_quota_null_mask = null_mask;
    g_diag.last_quota_kib = quota_kib;
    g_diag.last_used_kib = used_kib;
}

__attribute__((visibility("hidden"))) void diag_note_devinfo(
    const char *dev, int32_t rc, uint64_t free_b, uint64_t max_b) {
    std::lock_guard<std::mutex> lock(g_diag_mutex);
    g_diag.get_devinfo_calls++;
    g_diag.last_devinfo_dev = dev ? std::string(dev).substr(0, 31) : std::string("<null>");
    g_diag.last_devinfo_rc = rc;
    g_diag.last_devinfo_free = free_b;
    g_diag.last_devinfo_max = max_b;
}

__attribute__((visibility("hidden"))) void diag_note_devctl(
    const char *dev, int32_t cmd, int32_t rc, uint64_t free_b, uint64_t max_b) {
    std::lock_guard<std::mutex> lock(g_diag_mutex);
    g_diag.devctl_calls++;
    g_diag.last_devctl_dev = dev ? std::string(dev).substr(0, 31) : std::string("<null>");
    g_diag.last_devctl_cmd = cmd;
    g_diag.last_devctl_rc = rc;
    g_diag.last_devctl_free = free_b;
    g_diag.last_devctl_max = max_b;
}

__attribute__((visibility("hidden"))) void diag_note_savedata_op(
    uint32_t op, int32_t rc, uint32_t aux) {
    std::lock_guard<std::mutex> lock(g_diag_mutex);
    switch (op) {
    case 1:
        g_diag.slot_get_param_calls++;
        g_diag.last_slot_get_param_rc = rc;
        break;
    case 2:
        g_diag.slot_search_calls++;
        g_diag.last_slot_search_rc = rc;
        g_diag.last_slot_search_hits = aux;
        break;
    case 3:
        g_diag.data_save_calls++;
        g_diag.last_data_save_rc = rc;
        g_diag.last_data_save_files = aux;
        break;
    case 4:
        g_diag.appmgr_save_calls++;
        g_diag.last_appmgr_save_rc = rc;
        g_diag.last_appmgr_save_files = aux;
        break;
    case 5:
        g_diag.slot_create_calls++;
        g_diag.last_slot_create_rc = rc;
        break;
    default:
        break;
    }
}

__attribute__((visibility("hidden"))) std::string diag_format_save_space() {
    SaveSpaceDiag snap;
    {
        std::lock_guard<std::mutex> lock(g_diag_mutex);
        snap = g_diag;
    }
    uint64_t vol_total = 0;
    uint64_t vol_avail = 0;
    const bool vol_ok = volume_capacity(g_vita_root, vol_total, vol_avail);
    return fmt::format(
        "quota(n={},sfo={},null={},q={}KiB,u={}KiB) "
        "devinfo(n={},dev='{}',rc=0x{:X},f={},m={}) "
        "devctl(n={},dev='{}',cmd={},rc=0x{:X},f={},m={}) "
        "ops(getParam={}/0x{:X},search={}/hits={}/0x{:X},save={}/f={}/0x{:X},mgrSave={}/f={}/0x{:X},create={}/0x{:X}) "
        "ios_vol(ok={},avail={},total={})",
        snap.get_quota_calls, snap.last_quota_has_sfo, snap.last_quota_null_mask, snap.last_quota_kib, snap.last_used_kib,
        snap.get_devinfo_calls, snap.last_devinfo_dev, static_cast<uint32_t>(snap.last_devinfo_rc), snap.last_devinfo_free, snap.last_devinfo_max,
        snap.devctl_calls, snap.last_devctl_dev, snap.last_devctl_cmd, static_cast<uint32_t>(snap.last_devctl_rc), snap.last_devctl_free, snap.last_devctl_max,
        snap.slot_get_param_calls, static_cast<uint32_t>(snap.last_slot_get_param_rc),
        snap.slot_search_calls, snap.last_slot_search_hits, static_cast<uint32_t>(snap.last_slot_search_rc),
        snap.data_save_calls, snap.last_data_save_files, static_cast<uint32_t>(snap.last_data_save_rc),
        snap.appmgr_save_calls, snap.last_appmgr_save_files, static_cast<uint32_t>(snap.last_appmgr_save_rc),
        snap.slot_create_calls, static_cast<uint32_t>(snap.last_slot_create_rc),
        vol_ok, vol_avail, vol_total);
}
int interface_rotation() { return -1; }
void save_image_to_photos(const std::string &) {}
bool portrait_mode_enabled() { return false; }
bool keep_cool_enabled() { return false; }
bool native_textures_enabled() { return true; }
void refresh_stick_zones() {}

} // namespace ios

extern "C" __attribute__((visibility("default"))) const NeoHinokiAPI *NeoHinoki_GetAPI(
    uint32_t version) {
    if (version != NEO_HINOKI_ABI_VERSION)
        return nullptr;
    return &g_api;
}
