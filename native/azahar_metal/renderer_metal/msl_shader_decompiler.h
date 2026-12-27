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

struct DecompiledVSProgram {
    std::string source;
    u16 used_input_mask{0};
    u16 used_tmp_mask{0};
    u16 used_out_mask{0};
    bool uses_addr{false};
    bool uses_cond{false};
};

/// Decompiles a PICA200 programmable vertex shader into pure MSL 3.0 helper functions
/// plus `void pica_exec_main(thread PicaVSState& st, constant VSPicaUniformData& uniforms, thread const PicaVSInputs& v_in)`.
/// Tracks exact live input/temp/output registers, address/condition usage, and scalarizes state.
/// Returns an empty `source` on unsupported/invalid bytecode so the rasterizer falls back cleanly.
DecompiledVSProgram DecompileProgramMSLEx(const Pica::ProgramCode& program_code,
                                          const Pica::SwizzleData& swizzle_data, u32 main_offset,
                                          const RegGetter& inputreg_getter,
                                          const RegGetter& outputreg_getter, bool sanitize_mul);

std::string DecompileProgramMSL(const Pica::ProgramCode& program_code,
                                const Pica::SwizzleData& swizzle_data, u32 main_offset,
                                const RegGetter& inputreg_getter,
                                const RegGetter& outputreg_getter, bool sanitize_mul);

} // namespace Metal::ShaderGen
