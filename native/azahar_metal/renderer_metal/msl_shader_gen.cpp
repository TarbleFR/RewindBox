// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#include <array>
#include <string>
#include <string_view>

#include <fmt/format.h>

#include "video_core/pica/regs_rasterizer.h"
#include "video_core/renderer_metal/msl_shader_decompiler.h"
#include "video_core/renderer_metal/msl_shader_gen.h"

namespace Metal::ShaderGen {

using Pica::Shader::Generator::AttribLoadFlags;
using Pica::Shader::Generator::ExtraVSConfig;
using Pica::Shader::Generator::PicaVSConfig;
using VSOutputAttributes = Pica::RasterizerRegs::VSOutputAttributes;

namespace {

constexpr std::string_view MSLVertexHeader = R"(#include <metal_stdlib>
using namespace metal;

struct VSPicaUniformData {
    uint b;
    uint4 i[4];
    float4 f[96];
};

struct MetalVSUniformData {
    uint enable_clip1;
    uint flip_viewport;
    float depth_scale;
    float depth_offset;
    float4 clip_coef;
    uint depth_map;
    uint pad0;
    uint pad1;
    uint pad2;
};

static inline float4 SanitizePicaVertex(float4 vtx_pos) {
    float z = vtx_pos.z;
    float w = vtx_pos.w;
    if (w > 0.0f) {
        if (z > 0.0f && z < 1e-6f * w) {
            vtx_pos.z = 0.0f;
        } else if (z < -w && z > -1.00001f * w) {
            vtx_pos.z = -w;
        }
    } else if (w < 0.0f) {
        if (z < 0.0f && z > 1e-6f * w) {
            vtx_pos.z = 0.0f;
        } else if (z > -w && z < -1.00001f * w) {
            vtx_pos.z = -w;
        }
    }
    return vtx_pos;
}

)";

} // namespace

std::string GenerateVertexShaderMSL(const Pica::ShaderSetup& setup, const PicaVSConfig& config,
                                    const ExtraVSConfig& extra) {
    std::string out;
    out.reserve(32 * 1024);
    out += MSLVertexHeader;

    // Series 16: omit normquat (16 B) + view (12 B) from TBDR parameter buffer when lighting is
    // disabled; matches GuestStageIn in msl_fs_shader_gen.cpp!
    const bool emit_lighting_outputs = (config.state.lighting_disable == 0);
    const bool use_clip_planes = extra.use_clip_planes;
    out += "struct GuestStageOut {\n"
           "    float4 position [[position, invariant]];\n";
    out += use_clip_planes ? "    float clip_distance [[clip_distance]][3];\n"
                           : "    float clip_distance [[clip_distance]][1];\n";
    out += "    half4 primary_color [[user(locn0)]];\n"
           "    float2 texcoord0 [[user(locn1)]];\n"
           "    float2 texcoord1 [[user(locn2)]];\n"
           "    float2 texcoord2 [[user(locn3)]];\n"
           "    float texcoord0_w [[user(locn4)]];\n";
    if (emit_lighting_outputs) {
        out += "    float4 normquat [[user(locn5)]];\n"
               "    float3 view [[user(locn6)]];\n";
    }
    out += "};\n\n";

    const auto inputreg_getter = [](u32 index) -> std::string {
        return fmt::format("v_in.v{}", index & 0xFu);
    };
    const auto outputreg_getter = [](u32 index) -> std::string {
        return fmt::format("st.out{}", index & 0xFu);
    };

    const DecompiledVSProgram decompiled =
        DecompileProgramMSLEx(setup.GetProgramCode(), setup.GetSwizzleData(),
                              config.state.main_offset, inputreg_getter, outputreg_getter,
                              extra.sanitize_mul);
    if (decompiled.source.empty()) {
        return {};
    }

    out += decompiled.source;
    out += "\n";

    // Declare only vertex inputs actually read by the PICA program (non-empty struct guaranteed).
    const u16 attr_mask = decompiled.used_input_mask ? decompiled.used_input_mask : u16{1u};
    out += "struct GuestVertexIn {\n";
    for (u32 i = 0; i < 16; ++i) {
        if ((attr_mask & static_cast<u16>(1u << i)) == 0u) {
            continue;
        }
        const auto flags = extra.load_flags[i];
        std::string type = "float4";
        if (True(flags & AttribLoadFlags::Sint)) {
            type = "int4";
        } else if (True(flags & AttribLoadFlags::Uint)) {
            type = "uint4";
        }
        out += fmt::format("    {} attr{} [[attribute({})]];\n", type, i, i);
    }
    out += "};\n\n";

    out += R"(vertex GuestStageOut guest_vs_main(
    GuestVertexIn in [[stage_in]],
    constant VSPicaUniformData& uniforms [[buffer(0)]],
    constant MetalVSUniformData& vs_data [[buffer(1)]]) {
    PicaVSInputs v_in{};
)";

    for (u32 i = 0; i < 16; ++i) {
        if ((decompiled.used_input_mask & static_cast<u16>(1u << i)) == 0u) {
            continue;
        }
        const auto flags = extra.load_flags[i];
        if (True(flags & AttribLoadFlags::ZeroW)) {
            out += fmt::format("    v_in.v{} = float4(float3(in.attr{}.xyz), 0.0f);\n", i, i);
        } else {
            out += fmt::format("    v_in.v{} = float4(in.attr{});\n", i, i);
        }
    }

    out += "\n    PicaVSState st{};\n";
    for (u32 k = 0; k < 16u; ++k) {
        if ((decompiled.used_tmp_mask & static_cast<u16>(1u << k)) != 0u) {
            out += fmt::format("    st.tmp{} = float4(0.0f);\n", k);
        }
    }
    for (u32 k = 0; k < 16u; ++k) {
        if ((decompiled.used_out_mask & static_cast<u16>(1u << k)) != 0u) {
            out += fmt::format("    st.out{} = float4(0.0f, 0.0f, 0.0f, 1.0f);\n", k);
        }
    }
    if (decompiled.uses_addr) {
        out += "    st.addr = int3(0);\n";
    }
    if (decompiled.uses_cond) {
        out += "    st.cond = bool2(false);\n";
    }

    out += "\n    pica_exec_main(st, uniforms, v_in);\n";

    // Map PICA output registers directly at codegen time (eliminates reg_out[16] array).
    const u32 num_outputs = std::min<u32>(config.state.num_outputs, 16u);
    std::array<int, 16> mapped_to_src{};
    mapped_to_src.fill(-1);
    for (u32 i = 0; i < 16; ++i) {
        const u32 mapped = config.state.output_map[i];
        if (mapped < num_outputs) {
            mapped_to_src[mapped] = static_cast<int>(i);
        }
    }

    const auto semantic_maps = config.state.gs_state.GetSemanticMaps();
    const u32 active_out_count =
        std::min<u32>(config.state.gs_state.gs_output_attributes_count, 16u);
    const auto semantic = [&](VSOutputAttributes::Semantic sem) -> std::string {
        const auto idx = static_cast<std::size_t>(sem);
        const auto& m = semantic_maps[idx];
        if (m.attribute_index < active_out_count) {
            const u32 comp = m.component_index & 3u;
            const int src_idx = mapped_to_src[m.attribute_index];
            if (src_idx >= 0 &&
                (decompiled.used_out_mask & static_cast<u16>(1u << src_idx)) != 0u) {
                return fmt::format("st.out{}.{}", src_idx, "xyzw"[comp]);
            }
            return (comp == 3u) ? "1.0f" : "0.0f";
        }
        // PICA200 & Azahar glsl_shader_gen.cpp: unmapped VS output semantics default to 1.0f
        // (crucial for 2D UI / sprites that omit vertex color and modulate Texture0 * PrimaryColor).
        return "1.0f";
    };

    out += "\n    GuestStageOut out;\n";
    out += fmt::format("    float4 vtx_pos = float4({}, {}, {}, {});\n",
                       semantic(VSOutputAttributes::POSITION_X),
                       semantic(VSOutputAttributes::POSITION_Y),
                       semantic(VSOutputAttributes::POSITION_Z),
                       semantic(VSOutputAttributes::POSITION_W));
    out += "    vtx_pos = SanitizePicaVertex(vtx_pos);\n";
    // Metal NDC Y is +1 at row 0 (top), opposite of Vulkan; negate Y when !flip_viewport
    out += "    float out_y = vs_data.flip_viewport ? vtx_pos.y : -vtx_pos.y;\n";
    if (use_clip_planes) {
        // Series 16 Lot 4: only remap Z in VS when custom depth map is active (depth_map != 0);
        // identity map (-vtx_pos.z) pays zero FMA, and clip_distance[2] preserves PICA's z >= -w
        // plane while MTLDepthClipModeClamp clamps mapped depth to [0, 1] without [[depth(any)]] in FS!
        out += "    float out_z = vs_data.depth_map ? "
               "(vtx_pos.z * vs_data.depth_scale + vtx_pos.w * vs_data.depth_offset) : -vtx_pos.z;\n";
        out += "    out.position = float4(vtx_pos.x, out_y, out_z, vtx_pos.w);\n";
        out += "    out.clip_distance[0] = -vtx_pos.z;\n";
        out += "    out.clip_distance[1] = vs_data.enable_clip1 ? dot(vs_data.clip_coef, vtx_pos) : 0.0f;\n";
        out += "    out.clip_distance[2] = vs_data.depth_map ? (vtx_pos.z + vtx_pos.w) : 1.0f;\n";
    } else {
        out += "    out.position = float4(vtx_pos.x, out_y, -vtx_pos.z, vtx_pos.w);\n";
        out += "    out.clip_distance[0] = -vtx_pos.z;\n";
    }

    out += fmt::format("    float4 vtx_color = float4({}, {}, {}, {});\n",
                       semantic(VSOutputAttributes::COLOR_R), semantic(VSOutputAttributes::COLOR_G),
                       semantic(VSOutputAttributes::COLOR_B),
                       semantic(VSOutputAttributes::COLOR_A));
    out += "    out.primary_color = half4(min(abs(vtx_color), float4(1.0f)));\n";
    out += fmt::format("    out.texcoord0 = float2({}, {});\n",
                       semantic(VSOutputAttributes::TEXCOORD0_U),
                       semantic(VSOutputAttributes::TEXCOORD0_V));
    out += fmt::format("    out.texcoord1 = float2({}, {});\n",
                       semantic(VSOutputAttributes::TEXCOORD1_U),
                       semantic(VSOutputAttributes::TEXCOORD1_V));
    out += fmt::format("    out.texcoord2 = float2({}, {});\n",
                       semantic(VSOutputAttributes::TEXCOORD2_U),
                       semantic(VSOutputAttributes::TEXCOORD2_V));
    out += fmt::format("    out.texcoord0_w = {};\n", semantic(VSOutputAttributes::TEXCOORD0_W));
    if (emit_lighting_outputs) {
        out += fmt::format("    out.normquat = float4({}, {}, {}, {});\n",
                           semantic(VSOutputAttributes::QUATERNION_X),
                           semantic(VSOutputAttributes::QUATERNION_Y),
                           semantic(VSOutputAttributes::QUATERNION_Z),
                           semantic(VSOutputAttributes::QUATERNION_W));
        out += fmt::format("    out.view = float3({}, {}, {});\n",
                           semantic(VSOutputAttributes::VIEW_X),
                           semantic(VSOutputAttributes::VIEW_Y),
                           semantic(VSOutputAttributes::VIEW_Z));
    }
    out += "    return out;\n}\n";

    return out;
}

} // namespace Metal::ShaderGen
