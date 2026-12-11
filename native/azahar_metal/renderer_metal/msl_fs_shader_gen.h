// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// Direct PICA200 -> Metal Shading Language (MSL 3.0) fragment shader generator.
// Preserves Apple Silicon Early-Z/HSR on standard Z-buffer draws and uses native
// Apple Silicon Framebuffer Fetch [[color(0)]] for LogicOp and Min/Max blend emulation.

#pragma once

#include <string>

#include "video_core/shader/generator/pica_fs_config.h"

namespace Metal::ShaderGen {

struct GeneratedFragmentMSL {
    std::string source;
    bool writes_depth{false};
    bool uses_framebuffer_fetch{false};
    bool is_shadow_rendering{false};
};

GeneratedFragmentMSL GenerateFragmentShaderMSL(const Pica::Shader::FSConfig& config,
                                               const Pica::Shader::UserConfig& user,
                                               const Pica::Shader::Profile& profile);

} // namespace Metal::ShaderGen
