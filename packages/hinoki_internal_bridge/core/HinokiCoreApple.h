// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <cstdint>
#include <string>

namespace neo_hinoki_apple {

std::string default_resources_root();
std::string diagnostics_log_root();
std::string os_version_string();
bool volume_capacity(const std::string &path, uint64_t &total, uint64_t &available);
void set_screen_always_on(bool on);
void run_on_main_sync(void (*fn)(void *), void *ctx);
void log_line(const char *msg);

struct ImeInputRequest {
    uint64_t token = 0;
    std::string title;
    std::string initial_text;
    std::string confirm_label;
    uint32_t max_length = 0;
    uint32_t ime_type = 0;
    uint32_t ime_option = 0;
    bool cancelable = true;
};

struct ImeInputCallbacks {
    void (*on_change)(uint64_t token, const char *utf8_text) = nullptr;
    void (*on_submit)(uint64_t token, const char *utf8_text) = nullptr;
    void (*on_cancel)(uint64_t token) = nullptr;
    void (*on_presented)(uint64_t token, bool shown) = nullptr;
};

void present_ime_input(const ImeInputRequest &request, const ImeInputCallbacks &callbacks);
void dismiss_ime_input(uint64_t token);

} // namespace neo_hinoki_apple
