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
    float ndc_z = vtx_pos.z / vtx_pos.w;
    if (ndc_z > 0.0f && ndc_z < 0.000001f) {
        vtx_pos.z = 0.0f;
    }
    if (ndc_z < -1.0f && ndc_z > -1.00001f) {
        vtx_pos.z = -vtx_pos.w;
    }
    return vtx_pos;
}

)";

} // namespace

std::string GenerateVertexShaderMSL(const Pica::ShaderSetup& setup, const PicaVSConfig& config,
                                    const ExtraVSConfig& extra, bool rt_capture) {
    std::string out;
    out.reserve(32 * 1024);
    out += MSLVertexHeader;

    if (rt_capture) {
        out += "struct MetalRtVertexCapture {\n"
               "    uint capture_enable;\n"
               "    uint vtx_base;\n"
               "    uint vtx_limit;\n"
               "    uint pad0;\n"
               "};\n\n";
    }

    // Series 16: omit normquat (16 B) + view (12 B) from TBDR parameter buffer when lighting is
    // disabled; matches GuestStageIn in msl_fs_shader_gen.cpp!
    const bool emit_lighting_outputs = rt_capture || (config.state.lighting_disable == 0);
    out += "struct GuestStageOut {\n"
           "    float4 position [[position]];\n"
           "    float clip_distance [[clip_distance]][3];\n"
           "    float4 primary_color [[user(locn0)]];\n"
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
        return fmt::format("v_in[{}]", index & 0xFu);
    };
    const auto outputreg_getter = [](u32 index) -> std::string {
        return fmt::format("st.out[{}]", index & 0xFu);
    };

    const std::string program_msl =
        DecompileProgramMSL(setup.GetProgramCode(), setup.GetSwizzleData(), config.state.main_offset,
                            inputreg_getter, outputreg_getter, extra.sanitize_mul);
    if (program_msl.empty()) {
        return {};
    }

    out += program_msl;
    out += "\n";

    // Declare vertex input struct matching Metal MTLVertexDescriptor attribute indices 0..15.
    out += "struct GuestVertexIn {\n";
    for (u32 i = 0; i < 16; ++i) {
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

    if (rt_capture) {
        out += R"(vertex GuestStageOut guest_vs_main(
    GuestVertexIn in [[stage_in]],
    constant VSPicaUniformData& uniforms [[buffer(0)]],
    constant MetalVSUniformData& vs_data [[buffer(1)]],
    uint vid [[vertex_id]],
    device float4* rt_vtx_out [[buffer(17)]],
    constant MetalRtVertexCapture& rt_cap [[buffer(18)]]) {
    float4 v_in[16];
)";
    } else {
        out += R"(vertex GuestStageOut guest_vs_main(
    GuestVertexIn in [[stage_in]],
    constant VSPicaUniformData& uniforms [[buffer(0)]],
    constant MetalVSUniformData& vs_data [[buffer(1)]]) {
    float4 v_in[16];
)";
    }

    for (u32 i = 0; i < 16; ++i) {
        const auto flags = extra.load_flags[i];
        if (True(flags & AttribLoadFlags::ZeroW)) {
            out += fmt::format("    v_in[{}] = float4(float3(in.attr{}.xyz), 0.0f);\n", i, i);
        } else {
            out += fmt::format("    v_in[{}] = float4(in.attr{});\n", i, i);
        }
    }

    out += R"(
    PicaVSState st{};
    for (uint k = 0u; k < 16u; ++k) {
        st.tmp[k] = float4(0.0f);
        st.out[k] = float4(0.0f, 0.0f, 0.0f, 1.0f);
    }
    st.addr = int3(0);
    st.cond = bool2(false);

    pica_exec_main(st, uniforms, v_in);

    // Map PICA output registers through the output semantic table
    float4 reg_out[16];
    for (uint k = 0u; k < 16u; ++k) {
        reg_out[k] = float4(0.0f, 0.0f, 0.0f, 1.0f);
    }
)";

    const u32 num_outputs = std::min<u32>(config.state.num_outputs, 16u);
    for (u32 i = 0; i < 16; ++i) {
        const u32 mapped = config.state.output_map[i];
        if (mapped < num_outputs) {
            out += fmt::format("    reg_out[{}] = st.out[{}];\n", mapped, i);
        }
    }

    const auto semantic_maps = config.state.gs_state.GetSemanticMaps();
    const u32 active_out_count =
        std::min<u32>(config.state.gs_state.gs_output_attributes_count, 16u);
    const auto semantic = [&](VSOutputAttributes::Semantic sem) -> std::string {
        const auto idx = static_cast<std::size_t>(sem);
        const auto& m = semantic_maps[idx];
        if (m.attribute_index < active_out_count) {
            return fmt::format("reg_out[{}].{}", m.attribute_index, "xyzw"[m.component_index & 3u]);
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
    // Series 16 Lot 4: only remap Z in VS when custom depth map is active (depth_map != 0);
    // identity map (-vtx_pos.z) pays zero FMA, and clip_distance[2] preserves PICA's z >= -w
    // plane while MTLDepthClipModeClamp clamps mapped depth to [0, 1] without [[depth(any)]] in FS!
    out += "    float out_z = vs_data.depth_map ? "
           "(vtx_pos.z * vs_data.depth_scale + vtx_pos.w * vs_data.depth_offset) : -vtx_pos.z;\n";
    out += "    out.position = float4(vtx_pos.x, out_y, out_z, vtx_pos.w);\n";
    out += "    float4 clip_pos = vs_data.flip_viewport ? "
           "float4(vtx_pos.x, -vtx_pos.y, vtx_pos.z, vtx_pos.w) : vtx_pos;\n";
    out += "    out.clip_distance[0] = -vtx_pos.z;\n";
    out += "    out.clip_distance[1] = vs_data.enable_clip1 ? dot(vs_data.clip_coef, clip_pos) : 0.0f;\n";
    out += "    out.clip_distance[2] = vs_data.depth_map ? (vtx_pos.z + vtx_pos.w) : 1.0f;\n";

    out += fmt::format("    float4 vtx_color = float4({}, {}, {}, {});\n",
                       semantic(VSOutputAttributes::COLOR_R), semantic(VSOutputAttributes::COLOR_G),
                       semantic(VSOutputAttributes::COLOR_B),
                       semantic(VSOutputAttributes::COLOR_A));
    out += "    out.primary_color = min(abs(vtx_color), float4(1.0f));\n";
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
        const auto has_sem = [&](VSOutputAttributes::Semantic sem) -> bool {
            return semantic_maps[static_cast<std::size_t>(sem)].attribute_index < active_out_count;
        };
        const bool has_quat_sem =
            has_sem(VSOutputAttributes::QUATERNION_X) ||
            has_sem(VSOutputAttributes::QUATERNION_Y) ||
            has_sem(VSOutputAttributes::QUATERNION_Z) ||
            has_sem(VSOutputAttributes::QUATERNION_W);
        const bool has_view_sem =
            has_sem(VSOutputAttributes::VIEW_X) ||
            has_sem(VSOutputAttributes::VIEW_Y) ||
            has_sem(VSOutputAttributes::VIEW_Z);
        if (rt_capture && !has_quat_sem) {
            out += "    out.normquat = float4(0.0f);\n";
        } else {
            out += fmt::format("    out.normquat = float4({}, {}, {}, {});\n",
                               semantic(VSOutputAttributes::QUATERNION_X),
                               semantic(VSOutputAttributes::QUATERNION_Y),
                               semantic(VSOutputAttributes::QUATERNION_Z),
                               semantic(VSOutputAttributes::QUATERNION_W));
        }
        if (rt_capture) {
            if (has_view_sem) {
                out += fmt::format("    out.view = float3({}, {}, {});\n",
                                   semantic(VSOutputAttributes::VIEW_X),
                                   semantic(VSOutputAttributes::VIEW_Y),
                                   semantic(VSOutputAttributes::VIEW_Z));
                out += "    float rt_valid = (isfinite(out.view.x) && isfinite(out.view.y) && "
                       "isfinite(out.view.z) && dot(out.view, out.view) > 1e-6f && "
                       "dot(out.view, out.view) < 1e10f) ? 1.0f : 0.0f;\n";
            } else {
                out += "    float rt_valid = 0.0f;\n"
                       "    if (abs(vtx_pos.w - 1.0f) > 0.01f && vtx_pos.w > 0.05f && "
                       "vtx_pos.w < 1e5f) {\n"
                       "        float2 rt_ndc = vtx_pos.xy / vtx_pos.w;\n"
                       "        float3 rt_vp = float3(-rt_ndc.y * vtx_pos.w * 0.70f, "
                       "rt_ndc.x * vtx_pos.w * 0.42f, -vtx_pos.w);\n"
                       "        out.view = -rt_vp;\n"
                       "        rt_valid = 0.5f;\n"
                       "    } else {\n"
                       "        out.view = float3(0.0f);\n"
                       "    }\n";
            }
            out += "    if (rt_cap.capture_enable != 0u && vid < rt_cap.vtx_limit) {\n"
                   "        rt_vtx_out[rt_cap.vtx_base + vid] = float4(-out.view, rt_valid);\n"
                   "    }\n";
        } else {
            out += fmt::format("    out.view = float3({}, {}, {});\n",
                               semantic(VSOutputAttributes::VIEW_X),
                               semantic(VSOutputAttributes::VIEW_Y),
                               semantic(VSOutputAttributes::VIEW_Z));
        }
    }
    out += "    return out;\n}\n";

    return out;
}

} // namespace Metal::ShaderGen
