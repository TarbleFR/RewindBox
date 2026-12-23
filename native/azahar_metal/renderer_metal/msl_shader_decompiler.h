// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// Direct PICA200 SHBIN bytecode -> Apple Metal Shading Language (MSL 3.0) decompiler.

#pragma once

#include <functional>
#include <string>

#include "video_core/pica/shader_setup.h"

namespace Metal::ShaderGen {

using RegGetter = std::function<std::string(u32)>;

/// Decompiles a PICA200 programmable vertex shader into pure MSL 3.0 helper functions
/// plus `void pica_exec_main(thread PicaVSState& st, constant VSPicaUniformData& uniforms, thread const float4* v_in)`.
/// Returns an empty string on unsupported/invalid bytecode so the rasterizer falls back cleanly.
std::string DecompileProgramMSL(const Pica::ProgramCode& program_code,
                                const Pica::SwizzleData& swizzle_data, u32 main_offset,
                                const RegGetter& inputreg_getter,
                                const RegGetter& outputreg_getter, bool sanitize_mul);

} // namespace Metal::ShaderGen
