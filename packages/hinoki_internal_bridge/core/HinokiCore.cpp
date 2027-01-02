// SPDX-License-Identifier: GPL-2.0-or-later
// RewindBox embedded facade for Hinoki (Vita3K) PS Vita Core.
// Pure C++23 so Apple's <MacTypes.h> (Ptr) never collides with Vita3K's Ptr<T>.
// Objective-C++ helpers live in HinokiCoreApple.mm and NeoHinokiFrameHost.mm.
//
// Excludes Hinoki's SwiftUI UI, Azahar 3DS core, Eden Switch core, and
// V3KRamHelper.appex. Never creates an SDL_Window or calls SDL_INIT_VIDEO.

#include "HinokiCoreABI.h"
#include "HinokiCoreApple.h"
#include "HinokiIrInterpreter.h"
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
#include <cpu/functions.h>
#include <ctrl/functions.h>
#include <ctrl/state.h>
#include <dialog/state.h>
#include <display/state.h>
#include <emuenv/app_launch_request.h>
#include <emuenv/state.h>
#include <ime/functions.h>
#include <ime/state.h>
#include <ime/types.h>
#include <lang/state.h>
#include <mem/functions.h>
#include <miniz.h>
#include <modules/module_parent.h>
#include <packages/functions.h>
#include <packages/license.h>
#include <packages/pkg.h>
#include <regmgr/functions.h>
#include <renderer/functions.h>
#include <renderer/state.h>
#include <savestate/savestate.h>
#include <touch/functions.h>
#include <touch/state.h>
#include <util/fs.h>
#include <util/log.h>
#include <util/string_utils.h>
#include <util/sysinfo.h>
#include <util/system.h>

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
#include <functional>
#include <iterator>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_set>
#include <utility>
#include <vector>

#ifndef NEO_HINOKI_SOURCE_REVISION
#error "NEO_HINOKI_SOURCE_REVISION must be defined by core/target.cmake"
#endif

// Weak frame-swap hook called from vita3k/renderer/src/metal/present.mm.
extern "C" void NeoHinokiNotifyGuestSwap(void);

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
std::string g_cpu_backend = "auto";

void flush_vita_log();

// Native iOS IME keyboard bridge state (main thread enqueues updates under
// g_ime_mutex; session loop applies them safely to EmuEnvState).
struct ImeBridgeState {
    enum class Action { None, Submit, Cancel };

    uint64_t next_token = 1;
    uint64_t active_token = 0;
    bool presented = false;
    bool present_in_flight = false;
    bool user_completed = false;
    bool has_pending_text = false;
    std::string pending_text;
    Action pending_action = Action::None;
    std::string final_text;

    // Session-thread-only tracking.
    bool awaiting_update_ack = false;
    std::chrono::steady_clock::time_point ack_deadline{};
    std::chrono::steady_clock::time_point retry_present_after{};
    bool was_dialog = false;
    uint32_t last_ime_buf_addr = 0;
};

std::mutex g_ime_mutex;
ImeBridgeState g_ime_bridge;

void on_ime_ui_text_changed(uint64_t token, const char *utf8_text) {
    std::lock_guard<std::mutex> lock(g_ime_mutex);
    if (token == 0 || token != g_ime_bridge.active_token)
        return;
    g_ime_bridge.pending_text = utf8_text ? utf8_text : "";
    g_ime_bridge.has_pending_text = true;
}

void on_ime_ui_submitted(uint64_t token, const char *utf8_text) {
    std::lock_guard<std::mutex> lock(g_ime_mutex);
    if (token == 0 || token != g_ime_bridge.active_token)
        return;
    g_ime_bridge.final_text = utf8_text ? utf8_text : "";
    g_ime_bridge.has_pending_text = false;
    g_ime_bridge.pending_action = ImeBridgeState::Action::Submit;
    g_ime_bridge.presented = false;
    g_ime_bridge.present_in_flight = false;
}

void on_ime_ui_canceled(uint64_t token) {
    std::lock_guard<std::mutex> lock(g_ime_mutex);
    if (token == 0 || token != g_ime_bridge.active_token)
        return;
    g_ime_bridge.has_pending_text = false;
    g_ime_bridge.pending_action = ImeBridgeState::Action::Cancel;
    g_ime_bridge.presented = false;
    g_ime_bridge.present_in_flight = false;
}

void on_ime_ui_presented(uint64_t token, bool shown) {
    std::lock_guard<std::mutex> lock(g_ime_mutex);
    if (token == 0 || token != g_ime_bridge.active_token)
        return;
    g_ime_bridge.present_in_flight = false;
    g_ime_bridge.presented = shown;
    if (!shown) {
        g_ime_bridge.active_token = 0;
        g_ime_bridge.retry_present_after =
            std::chrono::steady_clock::now() + std::chrono::milliseconds(150);
    }
}

std::u16string clamp_ime_utf16(const std::string &utf8, uint32_t max_len, bool allow_newlines) {
    std::string filtered;
    if (!allow_newlines) {
        filtered.reserve(utf8.size());
        for (char c : utf8) {
            if (c != '\r' && c != '\n')
                filtered.push_back(c);
        }
    } else {
        filtered = utf8;
    }
    std::u16string u16 = string_utils::utf8_to_utf16(filtered);
    const size_t cap = (max_len > 0)
        ? std::min<size_t>(max_len, SCE_IME_MAX_TEXT_LENGTH)
        : static_cast<size_t>(SCE_IME_MAX_TEXT_LENGTH);
    if (u16.size() > cap) {
        size_t cut = cap;
        if (cut > 0 && u16[cut - 1] >= 0xD800 && u16[cut - 1] <= 0xDBFF)
            --cut;
        u16.resize(cut);
    }
    return u16;
}

void apply_ime_text_update(EmuEnvState &emuenv, bool dialog_active, const std::u16string &next_u16) {
    if (dialog_active) {
        // Lock dialog.mutex before ime.mutex (same lock order as finish_ime_dialog).
        std::lock_guard<std::recursive_mutex> dialog_lock(emuenv.common_dialog.mutex);
        std::lock_guard<std::mutex> ime_lock(emuenv.ime.mutex);
        emuenv.ime.str = next_u16;
        const uint32_t len = static_cast<uint32_t>(emuenv.ime.str.length());
        emuenv.ime.caretIndex = len;
        emuenv.ime.edit_text.caretIndex = len;
        emuenv.ime.edit_text.preeditIndex = len;
        emuenv.ime.edit_text.preeditLength = 0;
        const std::string utf8 = string_utils::utf16_to_utf8(emuenv.ime.str);
        std::snprintf(emuenv.common_dialog.ime.text, sizeof(emuenv.common_dialog.ime.text),
                      "%s", utf8.c_str());
        return;
    }

    std::lock_guard<std::mutex> ime_lock(emuenv.ime.mutex);
    const std::u16string &prev = emuenv.ime.str;
    size_t prefix = 0;
    const size_t min_len = std::min(prev.size(), next_u16.size());
    while (prefix < min_len && prev[prefix] == next_u16[prefix])
        ++prefix;
    const int32_t delta = static_cast<int32_t>(next_u16.size()) - static_cast<int32_t>(prev.size());
    emuenv.ime.str = next_u16;
    const uint32_t new_len = static_cast<uint32_t>(emuenv.ime.str.size());
    emuenv.ime.edit_text.editIndex = static_cast<SceUInt32>(prefix);
    emuenv.ime.edit_text.editLengthChange = delta;
    emuenv.ime.edit_text.caretIndex = new_len;
    emuenv.ime.edit_text.preeditIndex = new_len;
    emuenv.ime.edit_text.preeditLength = 0;
    emuenv.ime.caretIndex = new_len;
    if (emuenv.ime.event_id == SCE_IME_EVENT_OPEN ||
        emuenv.ime.event_id == SCE_IME_EVENT_UPDATE_TEXT) {
        emuenv.ime.event_id = SCE_IME_EVENT_UPDATE_TEXT;
    }
}

void reset_ime_bridge(bool dismiss_ui) {
    uint64_t token_to_dismiss = 0;
    {
        std::lock_guard<std::mutex> lock(g_ime_mutex);
        token_to_dismiss = g_ime_bridge.active_token;
        g_ime_bridge.active_token = 0;
        g_ime_bridge.presented = false;
        g_ime_bridge.present_in_flight = false;
        g_ime_bridge.user_completed = false;
        g_ime_bridge.has_pending_text = false;
        g_ime_bridge.pending_text.clear();
        g_ime_bridge.pending_action = ImeBridgeState::Action::None;
        g_ime_bridge.final_text.clear();
        g_ime_bridge.awaiting_update_ack = false;
        g_ime_bridge.ack_deadline = {};
        g_ime_bridge.retry_present_after = {};
        g_ime_bridge.was_dialog = false;
        g_ime_bridge.last_ime_buf_addr = 0;
    }
    if (dismiss_ui)
        neo_hinoki_apple::dismiss_ime_input(token_to_dismiss);
}

void pump_ime_input(EmuEnvState &emuenv, app::AppSessionController &session) {
    const bool dialog_active = is_ime_dialog_active(emuenv);
    const bool sce_ime_active = !dialog_active && emuenv.ime.state.load(std::memory_order_acquire);
    const bool any_active = dialog_active || sce_ime_active;

    if (!any_active) {
        bool needs_reset = false;
        {
            std::lock_guard<std::mutex> lock(g_ime_mutex);
            needs_reset = (g_ime_bridge.active_token != 0 ||
                           g_ime_bridge.presented ||
                           g_ime_bridge.present_in_flight ||
                           g_ime_bridge.user_completed ||
                           g_ime_bridge.awaiting_update_ack);
        }
        if (needs_reset)
            reset_ime_bridge(true);
        return;
    }

    // Detect close + immediate reopen between 4 ms loop ticks.
    uint32_t cur_buf_addr = 0u;
    if (!dialog_active) {
        std::lock_guard<std::mutex> ime_lock(emuenv.ime.mutex);
        cur_buf_addr = emuenv.ime.param.inputTextBuffer.address();
    }
    {
        bool reopened = false;
        {
            std::lock_guard<std::mutex> lock(g_ime_mutex);
            if ((g_ime_bridge.active_token != 0 || g_ime_bridge.user_completed) &&
                (dialog_active != g_ime_bridge.was_dialog ||
                 (!dialog_active && cur_buf_addr != 0 && cur_buf_addr != g_ime_bridge.last_ime_buf_addr))) {
                reopened = true;
            }
        }
        if (reopened)
            reset_ime_bridge(true);
    }

    if (session.is_paused()) {
        uint64_t dismiss_tok = 0;
        {
            std::lock_guard<std::mutex> lock(g_ime_mutex);
            if (g_ime_bridge.presented || g_ime_bridge.present_in_flight) {
                dismiss_tok = g_ime_bridge.active_token;
                g_ime_bridge.active_token = 0;
                g_ime_bridge.presented = false;
                g_ime_bridge.present_in_flight = false;
                g_ime_bridge.has_pending_text = false;
                g_ime_bridge.pending_action = ImeBridgeState::Action::None;
            }
        }
        if (dismiss_tok != 0)
            neo_hinoki_apple::dismiss_ime_input(dismiss_tok);
        return;
    }

    // Drain any UIKit main-thread callbacks without holding g_ime_mutex across Vita3K locks.
    bool has_text = false;
    std::string live_text;
    ImeBridgeState::Action action = ImeBridgeState::Action::None;
    std::string final_text;
    bool awaiting_ack = false;
    std::chrono::steady_clock::time_point ack_deadline{};
    bool should_present = false;
    const auto now = std::chrono::steady_clock::now();

    {
        std::lock_guard<std::mutex> lock(g_ime_mutex);
        if (g_ime_bridge.has_pending_text) {
            has_text = true;
            live_text = std::move(g_ime_bridge.pending_text);
            g_ime_bridge.pending_text.clear();
            g_ime_bridge.has_pending_text = false;
        }
        if (g_ime_bridge.pending_action != ImeBridgeState::Action::None) {
            action = g_ime_bridge.pending_action;
            final_text = std::move(g_ime_bridge.final_text);
            g_ime_bridge.final_text.clear();
            g_ime_bridge.pending_action = ImeBridgeState::Action::None;
            g_ime_bridge.user_completed = true;
            g_ime_bridge.active_token = 0;
        }
        awaiting_ack = g_ime_bridge.awaiting_update_ack;
        ack_deadline = g_ime_bridge.ack_deadline;
        should_present = (!g_ime_bridge.presented &&
                          !g_ime_bridge.present_in_flight &&
                          !g_ime_bridge.user_completed &&
                          action == ImeBridgeState::Action::None &&
                          now >= g_ime_bridge.retry_present_after);
    }

    uint32_t max_len = 0;
    bool allow_newlines = false;
    if (dialog_active) {
        std::lock_guard<std::recursive_mutex> dialog_lock(emuenv.common_dialog.mutex);
        max_len = emuenv.common_dialog.ime.max_length;
        allow_newlines = emuenv.common_dialog.ime.multiline;
    } else {
        std::lock_guard<std::mutex> ime_lock(emuenv.ime.mutex);
        max_len = emuenv.ime.param.maxTextLength;
        allow_newlines = (emuenv.ime.param.option & SCE_IME_OPTION_MULTILINE) != 0;
    }

    if (has_text && action == ImeBridgeState::Action::None) {
        apply_ime_text_update(emuenv, dialog_active, clamp_ime_utf16(live_text, max_len, allow_newlines));
    }

    if (action == ImeBridgeState::Action::Submit) {
        const std::u16string final_u16 = clamp_ime_utf16(final_text, max_len, allow_newlines);
        apply_ime_text_update(emuenv, dialog_active, final_u16);
        if (dialog_active) {
            finish_ime_dialog(emuenv);
            LOG_INFO("PS Vita IME dialog submitted ({} UTF-16 chars)", final_u16.size());
        } else {
            // SceIme delivers one event per sceImeUpdate() call: wait for the guest
            // to consume SCE_IME_EVENT_UPDATE_TEXT before posting SCE_IME_EVENT_PRESS_ENTER.
            std::lock_guard<std::mutex> lock(g_ime_mutex);
            g_ime_bridge.awaiting_update_ack = true;
            g_ime_bridge.ack_deadline = now + std::chrono::milliseconds(250);
            awaiting_ack = true;
            ack_deadline = g_ime_bridge.ack_deadline;
            LOG_INFO("PS Vita SceIme text committed ({} UTF-16 chars), waiting for guest ack before PRESS_ENTER",
                     final_u16.size());
        }
        flush_vita_log();
    } else if (action == ImeBridgeState::Action::Cancel) {
        {
            std::lock_guard<std::mutex> lock(g_ime_mutex);
            g_ime_bridge.awaiting_update_ack = false;
        }
        awaiting_ack = false;
        dismiss_current_ime(emuenv);
        LOG_INFO("PS Vita IME dismissed by user (mode={})", dialog_active ? "ImeDialog" : "SceIme");
        flush_vita_log();
    }

    if (awaiting_ack && !dialog_active) {
        bool post_enter = false;
        bool clear_ack = false;
        {
            std::lock_guard<std::mutex> ime_lock(emuenv.ime.mutex);
            if (!emuenv.ime.state.load(std::memory_order_acquire)) {
                clear_ack = true;
            } else if (emuenv.ime.event_id == SCE_IME_EVENT_OPEN || now >= ack_deadline) {
                emuenv.ime.event_id = SCE_IME_EVENT_PRESS_ENTER;
                post_enter = true;
                clear_ack = true;
            }
        }
        if (clear_ack) {
            std::lock_guard<std::mutex> lock(g_ime_mutex);
            g_ime_bridge.awaiting_update_ack = false;
        }
        if (post_enter) {
            LOG_INFO("PS Vita SceIme posted SCE_IME_EVENT_PRESS_ENTER");
            flush_vita_log();
        }
    }

    if (should_present) {
        g_last_buttons.store(0, std::memory_order_release);
        v3k_pad_release_all();
        neo_hinoki_apple::ImeInputRequest req;
        if (dialog_active) {
            std::lock_guard<std::recursive_mutex> dialog_lock(emuenv.common_dialog.mutex);
            std::lock_guard<std::mutex> ime_lock(emuenv.ime.mutex);
            req.title = emuenv.common_dialog.ime.title;
            req.initial_text = string_utils::utf16_to_utf8(emuenv.ime.str);
            req.max_length = emuenv.common_dialog.ime.max_length;
            req.ime_type = SCE_IME_TYPE_DEFAULT;
            req.ime_option = emuenv.common_dialog.ime.multiline ? SCE_IME_OPTION_MULTILINE : 0;
            req.cancelable = emuenv.common_dialog.ime.cancelable;
        } else {
            std::lock_guard<std::mutex> ime_lock(emuenv.ime.mutex);
            req.title = emuenv.current_app_title;
            req.initial_text = string_utils::utf16_to_utf8(emuenv.ime.str);
            req.confirm_label = emuenv.ime.enter_label;
            req.max_length = emuenv.ime.param.maxTextLength;
            req.ime_type = emuenv.ime.param.type;
            req.ime_option = emuenv.ime.param.option;
            req.cancelable = true;
        }
        if (req.title.empty())
            req.title = "PS Vita";

        {
            std::lock_guard<std::mutex> lock(g_ime_mutex);
            req.token = g_ime_bridge.next_token++;
            g_ime_bridge.active_token = req.token;
            g_ime_bridge.present_in_flight = true;
            g_ime_bridge.was_dialog = dialog_active;
            g_ime_bridge.last_ime_buf_addr = cur_buf_addr;
        }

        neo_hinoki_apple::ImeInputCallbacks cbs;
        cbs.on_change = on_ime_ui_text_changed;
        cbs.on_submit = on_ime_ui_submitted;
        cbs.on_cancel = on_ime_ui_canceled;
        cbs.on_presented = on_ime_ui_presented;

        LOG_INFO("Presenting iOS IME keyboard (mode={}, max_len={}, type={}, cancelable={})",
                 dialog_active ? "ImeDialog" : "SceIme", req.max_length, req.ime_type, req.cancelable);
        flush_vita_log();
        neo_hinoki_apple::present_ime_input(req, cbs);
    }
}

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

std::string strip_whitespace(std::string s) {
    s.erase(std::remove_if(s.begin(), s.end(), [](unsigned char c) {
        return std::isspace(c) != 0;
    }), s.end());
    return s;
}

bool is_zrif_base64_char(unsigned char c) {
    return std::isalnum(c) != 0 || c == '+' || c == '/' || c == '=';
}

std::vector<std::string> extract_zrif_keys(const std::string &raw) {
    std::vector<std::string> keys;
    if (raw.empty())
        return keys;

    const std::string whole = strip_whitespace(raw);
    if (whole.size() >= 32 && whole.size() <= 1024 && validate_zrif(whole)) {
        keys.push_back(whole);
        return keys;
    }

    std::unordered_set<std::string> seen;
    auto try_candidate = [&](const std::string &cand) {
        if (cand.size() < 32 || cand.size() > 1024)
            return;
        if (!seen.count(cand) && validate_zrif(cand)) {
            seen.insert(cand);
            keys.push_back(cand);
        }
    };

    const size_t n = raw.size();
    size_t i = 0;
    while (i < n) {
        while (i < n && !is_zrif_base64_char(static_cast<unsigned char>(raw[i])))
            ++i;
        const size_t start = i;
        while (i < n && is_zrif_base64_char(static_cast<unsigned char>(raw[i])))
            ++i;
        const size_t len = i - start;
        if (len < 32)
            continue;
        std::string token = raw.substr(start, len);
        const size_t before = keys.size();
        try_candidate(token);
        if (keys.size() == before) {
            // Handle "KEY=KO5if..." assignments where '=' appears before the key.
            const size_t eq = token.find('=');
            if (eq != std::string::npos && eq + 32 <= token.size()) {
                try_candidate(token.substr(eq + 1));
            }
        }
    }
    return keys;
}

std::string read_zrif_sidecar(const fs::path &pkg_path) {
    fs::path zrif_path = pkg_path;
    zrif_path.replace_extension(".zrif");
    std::ifstream in(zrif_path, std::ios::binary);
    if (!in)
        return {};
    std::string content((std::istreambuf_iterator<char>(in)),
                        std::istreambuf_iterator<char>());
    const auto keys = extract_zrif_keys(content);
    return keys.empty() ? std::string() : keys.front();
}

bool is_valid_binary_license_file(const fs::path &license_path) {
    std::error_code ec;
    const auto size = fs::file_size(license_path, ec);
    if (ec || (size != sizeof(SceNpDrmLicense) && size != 1024))
        return false;
    std::ifstream in(license_path, std::ios::binary);
    if (!in)
        return false;
    SceNpDrmLicense lic{};
    if (!in.read(reinterpret_cast<char *>(&lic), sizeof(lic)))
        return false;
    const size_t cid_len = strnlen(lic.content_id, sizeof(lic.content_id));
    if (cid_len < 16 || cid_len >= sizeof(lic.content_id))
        return false;
    for (size_t i = 0; i < cid_len; ++i) {
        const unsigned char c = static_cast<unsigned char>(lic.content_id[i]);
        if (!(std::isalnum(c) || c == '-' || c == '_'))
            return false;
    }
    return true;
}

bool install_binary_license_file(EmuEnvState &emuenv, const fs::path &license_path,
                                 std::string &title_id_out) {
    if (!is_valid_binary_license_file(license_path))
        return false;
    emuenv.license_title_id.clear();
    emuenv.license_content_id.clear();
    if (!copy_license(emuenv, license_path) || emuenv.license_title_id.empty())
        return false;
    title_id_out = emuenv.license_title_id;
    return true;
}

int install_zrif_text(EmuEnvState &emuenv, const std::string &text,
                      std::string &last_title_id) {
    const auto keys = extract_zrif_keys(text);
    int installed = 0;
    for (const auto &key : keys) {
        emuenv.license_title_id.clear();
        emuenv.license_content_id.clear();
        if (create_license(emuenv, key) && !emuenv.license_title_id.empty()) {
            ++installed;
            last_title_id = emuenv.license_title_id;
            LOG_INFO("Installed PS Vita zRIF license: {} ({})",
                     emuenv.license_title_id, emuenv.license_content_id);
        }
    }
    return installed;
}

fs::path license_tsv_dir(const EmuEnvState &emuenv) {
    const fs::path base = !g_storage_root.empty()
        ? fs::path(g_storage_root)
        : emuenv.config_path;
    return base / "licenses";
}

std::string sanitize_tsv_filename(const std::string &raw_name) {
    std::string stem = fs::path(raw_name).stem().string();
    std::string clean;
    clean.reserve(stem.size());
    for (unsigned char c : stem) {
        if (std::isalnum(c) || c == '-' || c == '_' || c == '.') {
            clean.push_back(static_cast<char>(c));
        } else if (c == ' ') {
            clean.push_back('_');
        }
    }
    while (!clean.empty() && (clean.front() == '.' || clean.front() == '_'))
        clean.erase(clean.begin());
    if (clean.empty())
        clean = "catalog";
    if (clean.size() > 80)
        clean.resize(80);
    return clean + ".tsv";
}

std::string trim_tsv_cell(std::string cell) {
    size_t s = 0;
    while (s < cell.size() && std::isspace(static_cast<unsigned char>(cell[s])))
        ++s;
    size_t e = cell.size();
    while (e > s && std::isspace(static_cast<unsigned char>(cell[e - 1])))
        --e;
    if (e - s >= 2 && ((cell[s] == '"' && cell[e - 1] == '"') ||
                       (cell[s] == '\'' && cell[e - 1] == '\''))) {
        ++s;
        --e;
    }
    return cell.substr(s, e - s);
}

int count_valid_tsv_zrifs(const std::string &text) {
    int count = 0;
    size_t pos = 0;
    const size_t n = text.size();
    while (pos < n) {
        size_t nl = text.find('\n', pos);
        if (nl == std::string::npos)
            nl = n;
        const size_t line_len = nl - pos;
        if (line_len > 32 && text.find('\t', pos) < nl) {
            size_t col_start = pos;
            while (col_start < nl) {
                size_t tab = text.find('\t', col_start);
                if (tab == std::string::npos || tab > nl)
                    tab = nl;
                const size_t col_len = tab - col_start;
                if (col_len >= 32 && col_len <= 1024) {
                    const std::string cell = trim_tsv_cell(text.substr(col_start, col_len));
                    if (cell.size() >= 32 && cell.size() <= 1024 &&
                        cell.find("://") == std::string::npos &&
                        validate_zrif(cell)) {
                        ++count;
                        break;
                    }
                }
                col_start = (tab < nl) ? (tab + 1) : nl;
            }
        }
        pos = (nl < n) ? (nl + 1) : n;
    }
    return count;
}

int store_license_tsv(const EmuEnvState &emuenv, const std::string &text,
                      const std::string &source_name) {
    const int valid_entries = count_valid_tsv_zrifs(text);
    if (valid_entries <= 0)
        return 0;
    const fs::path dir = license_tsv_dir(emuenv);
    std::error_code ec;
    fs::create_directories(dir, ec);
    if (ec)
        return 0;
    const fs::path dest = dir / sanitize_tsv_filename(source_name);
    std::ofstream out(dest, std::ios::binary | std::ios::trunc);
    if (!out || !out.write(text.data(), static_cast<std::streamsize>(text.size())))
        return 0;
    LOG_INFO("Indexed PS Vita license TSV '{}' ({} valid zRIF entries)",
             dest.string(), valid_entries);
    return valid_entries;
}

std::string find_zrif_in_tsv_store(const EmuEnvState &emuenv,
                                   const std::string &title_id,
                                   const std::string &content_id,
                                   const std::string &kind) {
    if (content_id.empty() && title_id.empty())
        return {};
    const fs::path dir = license_tsv_dir(emuenv);
    std::error_code ec;
    if (!fs::is_directory(dir, ec))
        return {};

    const std::string want_cid = to_lower(content_id);
    const std::string want_tid = to_lower(title_id);
    const bool allow_title_fallback = (kind == "game" || kind == "update") && !want_tid.empty();
    std::string fallback_zrif;

    for (const auto &entry : fs::directory_iterator(dir, ec)) {
        if (!entry.is_regular_file(ec))
            continue;
        if (to_lower(entry.path().extension().string()) != ".tsv")
            continue;
        std::ifstream in(entry.path(), std::ios::binary);
        if (!in)
            continue;
        std::string line;
        while (std::getline(in, line)) {
            if (line.size() < 32 || line.find('\t') == std::string::npos)
                continue;
            bool cid_match = false;
            bool tid_match = false;
            std::vector<std::string> cells;
            size_t col_start = 0;
            while (col_start <= line.size()) {
                size_t tab = line.find('\t', col_start);
                if (tab == std::string::npos)
                    tab = line.size();
                std::string cell = trim_tsv_cell(line.substr(col_start, tab - col_start));
                const std::string lower_cell = to_lower(cell);
                if (!want_cid.empty() && lower_cell == want_cid)
                    cid_match = true;
                else if (allow_title_fallback && lower_cell == want_tid)
                    tid_match = true;
                if (cell.size() >= 32 && cell.size() <= 1024 &&
                    cell.find("://") == std::string::npos) {
                    cells.push_back(std::move(cell));
                }
                if (tab == line.size())
                    break;
                col_start = tab + 1;
            }
            if (!cid_match && !tid_match)
                continue;
            for (const auto &cand : cells) {
                if (validate_zrif(cand)) {
                    if (cid_match) {
                        LOG_INFO("Resolved zRIF for {} ({}) from TSV '{}'",
                                 title_id, content_id, entry.path().filename().string());
                        return cand;
                    }
                    if (fallback_zrif.empty()) {
                        fallback_zrif = cand;
                    }
                    break;
                }
            }
        }
    }
    if (!fallback_zrif.empty()) {
        LOG_INFO("Resolved fallback title zRIF for {} from TSV store", title_id);
    }
    return fallback_zrif;
}

bool is_text_license_ext(const std::string &ext) {
    return ext == ".zrif" || ext == ".txt" || ext == ".tsv";
}

bool is_binary_license_ext(const std::string &ext) {
    return ext == ".rif" || ext == ".bin";
}

int install_licenses_from_zip(EmuEnvState &emuenv, const fs::path &zip_path,
                              bool &has_vita_dump, bool &has_pkgs) {
    has_vita_dump = false;
    has_pkgs = false;
    mz_zip_archive zip{};
    if (!mz_zip_reader_init_file(&zip, zip_path.string().c_str(), 0))
        return 0;

    const mz_uint count = mz_zip_reader_get_num_files(&zip);
    for (mz_uint i = 0; i < count; ++i) {
        if (mz_zip_reader_is_file_a_directory(&zip, i))
            continue;
        char name_buf[1024] = {};
        mz_zip_reader_get_filename(&zip, i, name_buf, sizeof(name_buf));
        std::string lower = to_lower(name_buf);
        std::replace(lower.begin(), lower.end(), '\\', '/');
        if (lower.rfind("__macosx/", 0) == 0 || lower.find("/__macosx/") != std::string::npos)
            continue;
        const size_t slash = lower.find_last_of('/');
        const std::string base = (slash == std::string::npos) ? lower : lower.substr(slash + 1);
        if (base.rfind("._", 0) == 0)
            continue;
        if (base == "eboot.bin" || lower.find("sce_sys/param.sfo") != std::string::npos)
            has_vita_dump = true;
        if (lower.size() >= 4 && lower.compare(lower.size() - 4, 4, ".pkg") == 0)
            has_pkgs = true;
    }

    int installed = 0;
    std::string last_title;
    const fs::path temp_dir = emuenv.cache_path / "zip-license";
    std::error_code ec;
    bool created_temp = false;

    for (mz_uint i = 0; i < count; ++i) {
        if (mz_zip_reader_is_file_a_directory(&zip, i))
            continue;
        mz_zip_archive_file_stat st{};
        if (!mz_zip_reader_file_stat(&zip, i, &st) || st.m_uncomp_size == 0)
            continue;
        std::string lower = to_lower(st.m_filename);
        std::replace(lower.begin(), lower.end(), '\\', '/');
        if (lower.rfind("__macosx/", 0) == 0 || lower.find("/__macosx/") != std::string::npos)
            continue;
        const size_t slash = lower.find_last_of('/');
        const std::string base = (slash == std::string::npos) ? lower : lower.substr(slash + 1);
        if (base.rfind("._", 0) == 0)
            continue;
        if (lower.find("sce_sys/package/") != std::string::npos)
            continue;

        const std::string ext = to_lower(fs::path(base).extension().string());
        const bool want_text = (ext == ".zrif" && st.m_uncomp_size <= 2ULL * 1024ULL * 1024ULL) ||
                               (!has_vita_dump && (ext == ".txt" || ext == ".tsv") &&
                                st.m_uncomp_size <= 16ULL * 1024ULL * 1024ULL);
        if (want_text) {
            std::string text(static_cast<size_t>(st.m_uncomp_size), '\0');
            if (mz_zip_reader_extract_to_mem(&zip, i, text.data(), text.size(), 0)) {
                if (ext == ".tsv") {
                    installed += store_license_tsv(emuenv, text, base);
                } else {
                    const int tsv_n = (text.find('\t') != std::string::npos)
                        ? count_valid_tsv_zrifs(text)
                        : 0;
                    if (tsv_n >= 10) {
                        installed += store_license_tsv(emuenv, text, base);
                    } else {
                        installed += install_zrif_text(emuenv, text, last_title);
                    }
                }
            }
            continue;
        }
        if (is_binary_license_ext(ext) &&
            (st.m_uncomp_size == sizeof(SceNpDrmLicense) || st.m_uncomp_size == 1024)) {
            if (!created_temp) {
                fs::create_directories(temp_dir, ec);
                created_temp = true;
            }
            const fs::path temp_file = temp_dir / "license.rif";
            if (mz_zip_reader_extract_to_file(&zip, i, temp_file.string().c_str(), 0)) {
                std::string tid;
                if (install_binary_license_file(emuenv, temp_file, tid)) {
                    ++installed;
                    last_title = tid;
                }
                fs::remove(temp_file, ec);
            }
        }
    }

    mz_zip_reader_end(&zip);
    if (created_temp)
        fs::remove_all(temp_dir, ec);
    return installed;
}

int pkg_install_rank(const fs::path &pkg_path) {
    PkgInfo info;
    if (!read_pkg_info(pkg_path, info))
        return 3;
    if (info.kind == "game")
        return 0;
    if (info.kind == "update")
        return 1;
    if (info.kind == "dlc")
        return 2;
    return 3;
}

bool install_single_pkg(EmuEnvState &emuenv, const fs::path &pkg_path,
                        const fs::path &vita_root, const std::string &explicit_zrif,
                        const std::function<void(float)> &report_float,
                        std::string &out_msg) {
    PkgInfo info;
    const bool have_info = read_pkg_info(pkg_path, info);
    std::error_code ec;
    if (have_info && info.kind == "update" && !info.title_id.empty() &&
        !fs::exists(vita_root / "ux0/app" / info.title_id, ec)) {
        out_msg = fmt::format("Install the base game ({}) before its update", info.title_id);
        LOG_ERROR("PKG update '{}' requires installed base game {}", pkg_path.string(), info.title_id);
        return false;
    }

    std::string zrif_str;
    if (!explicit_zrif.empty()) {
        const int tsv_n = (explicit_zrif.find('\t') != std::string::npos)
            ? count_valid_tsv_zrifs(explicit_zrif)
            : 0;
        if (tsv_n >= 10) {
            store_license_tsv(emuenv, explicit_zrif, "pasted.tsv");
        } else {
            const auto keys = extract_zrif_keys(explicit_zrif);
            if (keys.empty()) {
                out_msg = "Invalid zRIF key (expected KO5i...)";
                LOG_ERROR("Invalid explicit zRIF provided for '{}'", pkg_path.string());
                return false;
            }
            if (keys.size() == 1) {
                zrif_str = keys.front();
            } else {
                std::string last_tid;
                install_zrif_text(emuenv, explicit_zrif, last_tid);
            }
        }
    }
    if (zrif_str.empty()) {
        zrif_str = read_zrif_sidecar(pkg_path);
        if (zrif_str.empty())
            zrif_str = find_pkg_zrif(pkg_path, vita_root);
        if (zrif_str.empty() && have_info)
            zrif_str = find_zrif_in_tsv_store(emuenv, info.title_id, info.content_id, info.kind);
        if (zrif_str.empty() && have_info &&
            (info.kind == "update" || info.kind == "game")) {
            zrif_str = find_title_zrif(vita_root, info.title_id, info.content_id);
        }
    }

    if (zrif_str.empty() && (!have_info || info.kind != "theme")) {
        out_msg = fmt::format("LICENSE_REQUIRED:{}|{}|{}",
                              info.title_id, info.content_id, info.kind);
        LOG_WARN("PKG '{}' requires license (title={} content={} kind={})",
                 pkg_path.string(), info.title_id, info.content_id, info.kind);
        return false;
    }
    if (!zrif_str.empty() && !validate_zrif(zrif_str)) {
        out_msg = "Invalid zRIF key (expected KO5i...)";
        LOG_ERROR("Invalid resolved zRIF for '{}'", pkg_path.string());
        return false;
    }

    const bool ok = install_pkg(pkg_path, emuenv, zrif_str, report_float);
    if (!ok) {
        out_msg = "PKG install failed (check license/zRIF)";
        LOG_ERROR("PKG install failed for '{}' (check license/zRIF)", pkg_path.string());
        return false;
    }
    // pkg.cpp returns early before create_license() for DLC packages; persist
    // the validated license so the installed title can authenticate the DLC.
    if (have_info && info.kind == "dlc" && !zrif_str.empty()) {
        create_license(emuenv, zrif_str);
    }
    out_msg = "Installed PKG";
    return true;
}

int install_pkgs_from_zip(EmuEnvState &emuenv, const fs::path &zip_path,
                          const fs::path &vita_root, const std::string &explicit_zrif,
                          const std::function<void(float)> &report_float,
                          int &failed_count, std::string &first_error) {
    failed_count = 0;
    first_error.clear();
    mz_zip_archive zip{};
    if (!mz_zip_reader_init_file(&zip, zip_path.string().c_str(), 0))
        return 0;

    std::vector<mz_uint> entries;
    const mz_uint count = mz_zip_reader_get_num_files(&zip);
    for (mz_uint i = 0; i < count; ++i) {
        if (mz_zip_reader_is_file_a_directory(&zip, i))
            continue;
        char name_buf[1024] = {};
        mz_zip_reader_get_filename(&zip, i, name_buf, sizeof(name_buf));
        std::string lower = to_lower(name_buf);
        std::replace(lower.begin(), lower.end(), '\\', '/');
        if (lower.rfind("__macosx/", 0) == 0 || lower.find("/__macosx/") != std::string::npos)
            continue;
        const size_t slash = lower.find_last_of('/');
        const std::string base = (slash == std::string::npos) ? lower : lower.substr(slash + 1);
        if (base.rfind("._", 0) == 0)
            continue;
        const std::string ext = to_lower(fs::path(base).extension().string());
        if (ext == ".pkg" || ext == ".zrif")
            entries.push_back(i);
    }

    const fs::path temp_dir = emuenv.cache_path / "zip-pkg";
    std::error_code ec;
    fs::remove_all(temp_dir, ec);
    fs::create_directories(temp_dir, ec);

    std::vector<fs::path> pkgs;
    for (const mz_uint i : entries) {
        char name_buf[1024] = {};
        mz_zip_reader_get_filename(&zip, i, name_buf, sizeof(name_buf));
        const fs::path base_name = fs::path(name_buf).filename();
        if (base_name.empty() || base_name == "." || base_name == "..")
            continue;
        const fs::path out = temp_dir / base_name;
        if (mz_zip_reader_extract_to_file(&zip, i, out.string().c_str(), 0) &&
            to_lower(out.extension().string()) == ".pkg") {
            pkgs.push_back(out);
        }
    }
    mz_zip_reader_end(&zip);

    std::stable_sort(pkgs.begin(), pkgs.end(), [](const fs::path &a, const fs::path &b) {
        return pkg_install_rank(a) < pkg_install_rank(b);
    });

    if (!explicit_zrif.empty()) {
        const int tsv_n = (explicit_zrif.find('\t') != std::string::npos)
            ? count_valid_tsv_zrifs(explicit_zrif)
            : 0;
        if (tsv_n >= 10) {
            store_license_tsv(emuenv, explicit_zrif, "pasted.tsv");
        } else {
            std::string last_tid;
            install_zrif_text(emuenv, explicit_zrif, last_tid);
        }
    }

    int installed = 0;
    for (const auto &pkg : pkgs) {
        std::string msg;
        LOG_INFO("Installing PKG '{}' from ZIP '{}'", pkg.filename().string(), zip_path.filename().string());
        const std::string pkg_zrif = (pkgs.size() == 1) ? explicit_zrif : std::string();
        if (install_single_pkg(emuenv, pkg, vita_root, pkg_zrif, report_float, msg)) {
            ++installed;
        } else {
            ++failed_count;
            if (first_error.empty())
                first_error = msg;
        }
    }
    fs::remove_all(temp_dir, ec);
    return installed;
}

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
    g_cpu_backend = "auto";
    for (const auto &[key, value] : g_session_settings) {
        if (key == "cpu-backend") {
            const std::string lower = to_lower(value);
            if (lower == "interpreter" || lower == "jit" || lower == "auto")
                g_cpu_backend = lower;
        }
    }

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
        target.sys_lang = static_cast<int>(SCE_SYSTEM_PARAM_LANG_ENGLISH_US);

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
            } else if (key == "sys-lang") {
                try {
                    target.sys_lang = std::clamp(
                        std::stoi(value),
                        static_cast<int>(SCE_SYSTEM_PARAM_LANG_JAPANESE),
                        static_cast<int>(SCE_SYSTEM_PARAM_LANG_TURKISH));
                } catch (...) {}
            }
        }
    };

    apply_fields(emuenv.cfg);
    apply_fields(emuenv.cfg.current_config);
    lang::set_locale(emuenv.cfg.current_config.sys_lang);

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
        set_cpu_interpreter_factory(&neo_hinoki::create_ir_interpreter_cpu);
        apply_session_settings(*g_emuenv);
        g_initialized = true;
        LOG_INFO("HinokiCore prepared. vita_fs_path='{}' log_path='{}' backend='{}' cpu_backend='{}'",
                 g_emuenv->vita_fs_path.string(), log_path.string(), g_emuenv->cfg.backend_renderer, g_cpu_backend);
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
        LOG_INFO("begin_launch ok for '{}' (cpu_mode={})",
                 request.app_path, is_cpu_interpreter_mode() ? "ir-interpreter" : "dynarmic-jit");
        emuenv->cfg.current_config.sys_lang = emuenv->cfg.sys_lang;
        lang::set_locale(emuenv->cfg.current_config.sys_lang);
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
        {
            bool has_reg_lang = false;
            {
                std::lock_guard<std::mutex> reg_lock(emuenv->regmgr.mutex);
                const auto cat_it = emuenv->regmgr.system_dreg.find("/CONFIG/SYSTEM/");
                if (cat_it != emuenv->regmgr.system_dreg.end()) {
                    const auto key_it = cat_it->second.find("language");
                    has_reg_lang = (key_it != cat_it->second.end() &&
                                    key_it->second.size() >= sizeof(int32_t));
                }
            }
            if (has_reg_lang) {
                regmgr::set_int_value(emuenv->regmgr, "/CONFIG/SYSTEM/", "language",
                                      emuenv->cfg.current_config.sys_lang);
            }
            LOG_INFO("PS Vita system language set: sys_lang={} (regmgr={})",
                     emuenv->cfg.current_config.sys_lang, has_reg_lang);
        }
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
            pump_ime_input(*emuenv, *session);
            if (!session->is_running())
                break;
            std::this_thread::sleep_for(std::chrono::milliseconds(4));
        }

        reset_ime_bridge(true);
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
    std::string cpu_backend;
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        cpu_backend = g_cpu_backend;
    }
    if (cpu_backend == "interpreter") {
        set_cpu_interpreter_mode(true);
        LOG_INFO("PS Vita CPU backend: IR interpreter (explicit; LocalDevVPN/JIT not required)");
        flush_vita_log();
    } else if (cpu_backend == "jit") {
        set_cpu_interpreter_mode(false);
        if (!ios::jit_available()) {
            copy_str(error, capacity, ios::jit_status_text());
            return 0;
        }
        LOG_INFO("PS Vita CPU backend: Dynarmic JIT (explicit)");
        flush_vita_log();
    } else {
        if (ios::jit_available()) {
            set_cpu_interpreter_mode(false);
            LOG_INFO("PS Vita CPU backend: Dynarmic JIT (auto)");
        } else {
            set_cpu_interpreter_mode(true);
            LOG_WARN("PS Vita JIT unavailable ({}); falling back to IR interpreter", ios::jit_status_text());
        }
        flush_vita_log();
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
        if (is_text_license_ext(ext)) {
            const auto file_size = fs::file_size(input, ec);
            if (ec || file_size == 0 || file_size > 16ULL * 1024ULL * 1024ULL) {
                LOG_ERROR("License text file invalid or too large: '{}'", input.string());
                flush_vita_log();
                copy_str(out_message, capacity, "License file is empty or too large");
                return 0;
            }
            std::ifstream in(input, std::ios::binary);
            std::string content((std::istreambuf_iterator<char>(in)),
                                std::istreambuf_iterator<char>());
            int n = 0;
            if (ext == ".tsv") {
                n = store_license_tsv(*g_emuenv, content, input.filename().string());
            } else {
                const int tsv_n = (content.find('\t') != std::string::npos)
                    ? count_valid_tsv_zrifs(content)
                    : 0;
                if (tsv_n >= 10) {
                    n = store_license_tsv(*g_emuenv, content, input.filename().string());
                } else {
                    std::string last_title;
                    n = install_zrif_text(*g_emuenv, content, last_title);
                }
            }
            flush_vita_log();
            if (n <= 0) {
                copy_str(out_message, capacity, "No valid zRIF key found in file");
                return 0;
            }
            copy_str(out_message, capacity, fmt::format("LICENSES_INSTALLED:{}", n));
            return 1;
        }
        if (is_binary_license_ext(ext)) {
            std::string tid;
            if (!install_binary_license_file(*g_emuenv, input, tid)) {
                LOG_ERROR("Invalid binary license file: '{}'", input.string());
                flush_vita_log();
                copy_str(out_message, capacity, "Invalid license file (expected 512-byte work.bin or .rif)");
                return 0;
            }
            LOG_INFO("Installed PS Vita binary license for {} from '{}'", tid, input.string());
            flush_vita_log();
            copy_str(out_message, capacity, "LICENSES_INSTALLED:1");
            return 1;
        }
        if (ext == ".vpk" || ext == ".zip") {
            LOG_INFO("Installing PS Vita archive: '{}'", input.string());
            flush_vita_log();
            int licenses_installed = 0;
            bool has_vita_dump = (ext == ".vpk");
            bool has_pkgs = false;
            if (ext == ".zip") {
                licenses_installed = install_licenses_from_zip(
                    *g_emuenv, input, has_vita_dump, has_pkgs);
                if (licenses_installed > 0) {
                    LOG_INFO("Installed {} license(s) from ZIP '{}'",
                             licenses_installed, input.string());
                }
            }

            int pkgs_installed = 0;
            int pkgs_failed = 0;
            std::string pkg_err;
            if (ext == ".zip" && has_pkgs) {
                const std::string explicit_zrif = (zrif && zrif[0]) ? std::string(zrif) : std::string();
                pkgs_installed = install_pkgs_from_zip(
                    *g_emuenv, input, vita_root, explicit_zrif, report_float,
                    pkgs_failed, pkg_err);
            }

            // Pure license ZIP (e.g. folder of .zrif / work.bin / .rif / .tsv).
            if (ext == ".zip" && licenses_installed > 0 && !has_vita_dump && !has_pkgs) {
                flush_vita_log();
                copy_str(out_message, capacity,
                         fmt::format("LICENSES_INSTALLED:{}", licenses_installed));
                return 1;
            }

            // Pure PKG ZIP (no NoNpDrm dump inside).
            if (ext == ".zip" && has_pkgs && !has_vita_dump) {
                if (pkgs_installed > 0) {
                    app::scan_apps(*g_emuenv);
                    LOG_INFO("Installed {} PKG(s) from ZIP '{}' (failed={})",
                             pkgs_installed, input.string(), pkgs_failed);
                    flush_vita_log();
                    copy_str(out_message, capacity,
                             fmt::format("Installed {} PKG(s)", pkgs_installed));
                    return 1;
                }
                const std::string err = pkg_err.empty()
                    ? "PKG install failed (check license/zRIF)"
                    : pkg_err;
                LOG_ERROR("ZIP PKG install failed for '{}': {}", input.string(), err);
                flush_vita_log();
                copy_str(out_message, capacity, err);
                return 0;
            }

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
            if (!any_ok && pkgs_installed == 0) {
                std::string err = !pkg_err.empty() ? pkg_err : "Archive install failed";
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
            const std::string explicit_zrif = (zrif && zrif[0]) ? std::string(zrif) : std::string();
            std::string pkg_msg;
            if (!install_single_pkg(*g_emuenv, input, vita_root, explicit_zrif,
                                    report_float, pkg_msg)) {
                flush_vita_log();
                copy_str(out_message, capacity, pkg_msg);
                return 0;
            }
            app::scan_apps(*g_emuenv);
            LOG_INFO("Installed PKG: '{}'", input.string());
            flush_vita_log();
            copy_str(out_message, capacity, pkg_msg);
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
    try {
        const std::string raw(zrif);
        int n = 0;
        const int tsv_n = (raw.find('\t') != std::string::npos)
            ? count_valid_tsv_zrifs(raw)
            : 0;
        if (tsv_n >= 10) {
            n = store_license_tsv(*g_emuenv, raw, "pasted.tsv");
        } else {
            std::string last_title;
            n = install_zrif_text(*g_emuenv, raw, last_title);
        }
        flush_vita_log();
        if (n <= 0) {
            LOG_ERROR("api_install_zrif: no valid zRIF key provided");
            copy_str(out_message, capacity, "Invalid zRIF key (expected KO5i...)");
            return 0;
        }
        copy_str(out_message, capacity, fmt::format("LICENSES_INSTALLED:{}", n));
        return 1;
    } catch (const std::exception &ex) {
        LOG_ERROR("api_install_zrif error: {}", ex.what());
        flush_vita_log();
        copy_str(out_message, capacity, std::string("zRIF install error: ") + ex.what());
        return 0;
    } catch (...) {
        LOG_ERROR("api_install_zrif error: unknown exception");
        flush_vita_log();
        copy_str(out_message, capacity, "zRIF install error: unknown exception");
        return 0;
    }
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
