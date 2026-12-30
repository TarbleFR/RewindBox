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

} // namespace neo_hinoki_apple
