// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// Direct PICA200 -> Metal Shading Language (MSL 3.0) vertex shader generator.

#pragma once

#include <string>

#include "video_core/pica/shader_setup.h"
#include "video_core/shader/generator/shader_gen.h"

namespace Metal::ShaderGen {

/// Generates a complete MSL 3.0 programmable vertex shader (`guest_vs_main`)
/// for the given PICA shader setup and vertex configuration.
/// Returns an empty string if decompilation fails (triggers software VS fallback).
std::string GenerateVertexShaderMSL(const Pica::ShaderSetup& setup,
                                    const Pica::Shader::Generator::PicaVSConfig& config,
                                    const Pica::Shader::Generator::ExtraVSConfig& extra,
                                    bool rt_capture = false);

} // namespace Metal::ShaderGen
