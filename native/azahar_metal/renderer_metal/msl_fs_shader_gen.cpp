// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// Direct PICA200 -> Apple Metal Shading Language (MSL 3.0) fragment shader generator.
// Full TEV 6-stage combiner, 8-light PICA lighting + LUTs, Fog, ProcTex, Shadow 2D/Cube,
// Alpha test (with Early Alpha Test + pre-captured gradients), hardware Scissor Include,
// Framebuffer Fetch LogicOp/Min-Max blend emulation, dead texture/lighting/operand pruning,
// and native Apple Silicon FP16 (half) color/TEV arithmetic preserving strict FP32 geometry.

#include <algorithm>
#include <optional>
#include <string>
#include <string_view>

#include <fmt/format.h>

#include "common/logging/log.h"
#include "video_core/renderer_metal/msl_fs_shader_gen.h"

namespace Metal::ShaderGen {

using Pica::FramebufferRegs;
using Pica::LightingRegs;
using Pica::RasterizerRegs;
using Pica::TexturingRegs;
using Pica::Shader::FSConfig;
using Pica::Shader::Profile;
using Pica::Shader::UserConfig;
using ProcTexClamp = TexturingRegs::ProcTexClamp;
using ProcTexCombiner = TexturingRegs::ProcTexCombiner;
using ProcTexFilter = TexturingRegs::ProcTexFilter;
using ProcTexShift = TexturingRegs::ProcTexShift;
using TextureType = TexturingRegs::TextureConfig::TextureType;

namespace {

u32 TevOpOperandCount(TexturingRegs::TevStageConfig::Operation op) noexcept {
    using Op = TexturingRegs::TevStageConfig::Operation;
    switch (op) {
    case Op::Replace:
        return 1;
    case Op::Modulate:
    case Op::Add:
    case Op::AddSigned:
    case Op::Subtract:
    case Op::Dot3_RGB:
    case Op::Dot3_RGBA:
        return 2;
    case Op::Lerp:
    case Op::MultiplyThenAdd:
    case Op::AddThenMultiply:
        return 3;
    default:
        return 1;
    }
}

bool IsPassThroughColorStage(const TexturingRegs::TevStageConfig& stage, u32 index) noexcept {
    using Op = TexturingRegs::TevStageConfig::Operation;
    using Src = TexturingRegs::TevStageConfig::Source;
    using CMod = TexturingRegs::TevStageConfig::ColorModifier;
    return index > 0 && stage.color_op == Op::Replace && stage.color_source1 == Src::Previous &&
           stage.color_modifier1 == CMod::SourceColor && stage.GetColorMultiplier() == 1;
}

bool IsPassThroughAlphaStage(const TexturingRegs::TevStageConfig& stage, u32 index) noexcept {
    using Op = TexturingRegs::TevStageConfig::Operation;
    using Src = TexturingRegs::TevStageConfig::Source;
    using AMod = TexturingRegs::TevStageConfig::AlphaModifier;
    return index > 0 && stage.color_op != Op::Dot3_RGBA && stage.alpha_op == Op::Replace &&
           stage.alpha_source1 == Src::Previous && stage.alpha_modifier1 == AMod::SourceAlpha &&
           stage.GetAlphaMultiplier() == 1;
}

bool ColorModReadsAlpha(TexturingRegs::TevStageConfig::ColorModifier mod) noexcept {
    using Mod = TexturingRegs::TevStageConfig::ColorModifier;
    return mod == Mod::SourceAlpha || mod == Mod::OneMinusSourceAlpha;
}

bool AlphaModReadsRGB(TexturingRegs::TevStageConfig::AlphaModifier mod) noexcept {
    using Mod = TexturingRegs::TevStageConfig::AlphaModifier;
    return mod != Mod::SourceAlpha && mod != Mod::OneMinusSourceAlpha;
}

constexpr std::string_view MSLFragmentPreamble = R"(#include <metal_stdlib>
using namespace metal;

#define NUM_TEV_STAGES 6
#define NUM_LIGHTS 8
#define NUM_LIGHTING_SAMPLERS 24

struct LightSrc {
    half4 specular_0;
    half4 specular_1;
    half4 diffuse;
    half4 ambient;
    half4 spot_direction;
    float dist_atten_bias;
    float dist_atten_scale;
    float4 position;
};

struct FSUniformData {
    int framebuffer_scale;
    int alphatest_ref;
    float depth_scale;
    float depth_offset;
    float shadow_bias_constant;
    float shadow_bias_linear;
    int scissor_x1;
    int scissor_y1;
    int scissor_x2;
    int scissor_y2;
    int fog_lut_offset;
    int proctex_noise_lut_offset;
    int proctex_color_map_offset;
    int proctex_alpha_map_offset;
    int proctex_lut_offset;
    int proctex_diff_lut_offset;
    float proctex_bias;
    int shadow_texture_bias;
    float tev_combiner_buffer_color_a_f;
    float _pad0;
    int4 lighting_lut_offset[NUM_LIGHTING_SAMPLERS / 4];
    float2 proctex_noise_f;
    float2 proctex_noise_a;
    float2 proctex_noise_p;
    half4 fog_color;
    half4 lighting_global_ambient;
    half4 tev_combiner_buffer_color;
    half4 blend_color;
    half4 const_color[NUM_TEV_STAGES];
    half4 tex_border_color[3];
    float4 tex_lod_bias;
    LightSrc light_src[NUM_LIGHTS];
};

static inline half4 byteround_h(half4 x) {
    return rint(x * 255.0h) * half(1.0h / 255.0h);
}

static inline half3 byteround_h(half3 x) {
    return rint(x * 255.0h) * half(1.0h / 255.0h);
}

static inline half byteround_h(half x) {
    return rint(x * 255.0h) * half(1.0h / 255.0h);
}

static inline float byteround_f(float x) {
    return rint(x * 255.0f) * (1.0f / 255.0f);
}

static inline half3 quaternion_rotate_unit_h(half4 q, half3 v) {
    return v + 2.0h * cross(q.xyz, cross(q.xyz, v) + q.w * v);
}

static inline half3 quaternion_rotate_unit_z_h(half4 q) {
    half3 q2 = q.xyz * 2.0h;
    return half3(fma(q2.x, q.z, q2.y * q.w),
                 fma(q2.y, q.z, -q2.x * q.w),
                 1.0h - fma(q2.x, q.x, q2.y * q.y));
}

)";

class MSLFragmentModule {
public:
    MSLFragmentModule(const FSConfig& cfg_, const UserConfig& usr_, const Profile& prof_,
                      u8 metal_fs_flags_)
        : config(cfg_), user(usr_), profile(prof_), metal_fs_flags(metal_fs_flags_) {
        // Caller (PipelineCache::UseFragmentShader) has already applied `profile` and populated
        // any companion non-Min/Max blend channel; do not re-run ApplyProfile() here.
        shadow2d_const_one = ((metal_fs_flags & MetalFSFlag::Shadow2DUnshadowed) != 0u) &&
                             (config.texture.texture0_type.Value() == TextureType::Shadow2D);
        tex0_fb_fetch = ((metal_fs_flags & MetalFSFlag::Tex0FbFetch) != 0u) &&
                        (config.texture.texture0_type.Value() == TextureType::Texture2D);
        out.reserve(32 * 1024);
    }

    GeneratedFragmentMSL Generate() {
        GeneratedFragmentMSL result{};
        const bool is_shadow = config.framebuffer.shadow_rendering != 0;
        const bool is_wbuf =
            config.framebuffer.depthmap_enable == RasterizerRegs::DepthBuffering::WBuffering;
        const bool needs_logic_op =
            !config.framebuffer.alphablend_enable &&
            config.framebuffer.logic_op != FramebufferRegs::LogicOp::Copy &&
            config.framebuffer.logic_op != FramebufferRegs::LogicOp::Clear &&
            config.framebuffer.logic_op != FramebufferRegs::LogicOp::Set &&
            config.framebuffer.logic_op != FramebufferRegs::LogicOp::CopyInverted;
        const bool needs_minmax_blend =
            config.framebuffer.alphablend_enable &&
            (config.framebuffer.requested_rgb_blend.RequiresMinMaxEmulation() ||
             config.framebuffer.requested_alpha_blend.RequiresMinMaxEmulation());

        const bool blend_logic_fb_fetch = !is_shadow &&
                                          config.framebuffer.color_out_unused.Value() == 0 &&
                                          (needs_logic_op || needs_minmax_blend);
        const bool write_frag_depth = config.framebuffer.ReplacesDepth(
            profile.has_minus_one_to_one_range, profile.vk_depth_map_in_vs);
        const bool alpha_never =
            config.framebuffer.alpha_test_func == FramebufferRegs::CompareFunc::Never;
        const bool depth_only_noop =
            !is_shadow && !alpha_never && config.framebuffer.color_out_unused.Value() != 0 &&
            config.framebuffer.alpha_test_func == FramebufferRegs::CompareFunc::Always &&
            config.framebuffer.scissor_test_mode.Value() != RasterizerRegs::ScissorMode::Exclude &&
            config.texture.fog_mode != TexturingRegs::FogMode::Gas;
        strict_alpha_fp32 =
            config.framebuffer.alpha_test_func == FramebufferRegs::CompareFunc::Equal ||
            config.framebuffer.alpha_test_func == FramebufferRegs::CompareFunc::NotEqual;

        if (!alpha_never && !depth_only_noop) {
            AnalyzeUsage(is_shadow);
        }
        const bool use_fb_fetch =
            blend_logic_fb_fetch ||
            (!is_shadow && !alpha_never && !depth_only_noop && tex0_fb_fetch_used);

        result.writes_depth = write_frag_depth && !is_shadow;
        result.uses_framebuffer_fetch =
            (use_fb_fetch || (is_shadow && !alpha_never)) && !depth_only_noop;
        result.is_shadow_rendering = is_shadow;
        result.alpha_test_never = alpha_never;
        result.depth_only_noop = depth_only_noop;
        result.gas_mode = (config.texture.fog_mode == TexturingRegs::FogMode::Gas);

        cur_is_shadow = is_shadow;
        cur_write_frag_depth = write_frag_depth;
        cur_need_final_round =
            needs_minmax_blend || blend_logic_fb_fetch ||
            (!config.framebuffer.alphablend_enable &&
             config.framebuffer.logic_op.Value() != FramebufferRegs::LogicOp::Copy);

        result.used_tex_mask = used_tex_mask;
        result.uses_lighting = emit_lighting;

        out += MSLFragmentPreamble;
        // Dead varying elimination: only declare stage_in attributes actually consumed by this FS
        // (Metal matches [[user(locnN)]] strictly by location index, zero VS changes required).
        out += "struct GuestStageIn {\n"
               "    float4 position [[position]];\n";
        if (!alpha_never && !depth_only_noop) {
            const auto tex0_type = config.texture.texture0_type.Value();
            const bool need_tc0 =
                ((used_tex_mask & 0x01u) != 0) ||
                (emit_lighting && user.use_custom_normal) ||
                (emit_proctex && config.proctex.coord.Value() == 0);
            const bool need_tc1 =
                ((used_tex_mask & 0x02u) != 0) ||
                (((used_tex_mask & 0x04u) != 0) && config.texture.texture2_use_coord1) ||
                (emit_proctex && config.proctex.coord.Value() == 1);
            const bool need_tc2 =
                (((used_tex_mask & 0x04u) != 0) && !config.texture.texture2_use_coord1) ||
                (emit_proctex && config.proctex.coord.Value() >= 2);
            const bool need_tc0w =
                ((used_tex_mask & 0x01u) != 0) &&
                (tex0_type == TextureType::Projection2D || tex0_type == TextureType::TextureCube ||
                 tex0_type == TextureType::Shadow2D || tex0_type == TextureType::ShadowCube);
            if (uses_primary_color) {
                out += "    half4 primary_color [[user(locn0)]];\n";
            }
            if (need_tc0) {
                out += "    float2 texcoord0 [[user(locn1)]];\n";
            }
            if (need_tc1) {
                out += "    float2 texcoord1 [[user(locn2)]];\n";
            }
            if (need_tc2) {
                out += "    float2 texcoord2 [[user(locn3)]];\n";
            }
            if (need_tc0w) {
                out += "    float texcoord0_w [[user(locn4)]];\n";
            }
            if (emit_lighting && config.lighting.src_num > 0) {
                out += "    float4 normquat [[user(locn5)]];\n";
                if (lighting_needs_in_view) {
                    out += "    float3 view [[user(locn6)]];\n";
                }
            }
        }
        out += "};\n\n";

        if (!alpha_never && !depth_only_noop) {
            if (emit_lighting) {
                DefineLightingHelpers();
            }
            DefineShadowHelpers(is_shadow);
            if (emit_proctex) {
                DefineProcTexHelpers();
            }
        }

        if (!is_shadow && write_frag_depth) {
            out += "struct GuestFragOut {\n"
                   "    half4 color [[color(0)]];\n"
                   "    float depth [[depth(any)]];\n"
                   "};\n\n";
        }

        // Function signature (only bind textures/buffers/samplers actually referenced)
        if (is_shadow) {
            out += "fragment uint4 guest_fs_main(\n";
        } else if (write_frag_depth) {
            out += "fragment GuestFragOut guest_fs_main(\n";
        } else {
            out += "fragment half4 guest_fs_main(\n";
        }

        out += "    GuestStageIn in [[stage_in]],\n"
               "    constant FSUniformData& fs [[buffer(2)]]";

        if (!alpha_never && !depth_only_noop) {
            const bool need_lut_lf =
                emit_lighting || (config.texture.fog_mode == TexturingRegs::FogMode::Fog);
            if (need_lut_lf) {
                out += ",\n    device const half2* lut_lf [[buffer(3)]]";
            }
            if (emit_proctex) {
                out += ",\n    device const float2* lut_rg [[buffer(4)]]"
                       ",\n    device const float4* lut_rgba [[buffer(5)]]";
            }

            const auto tex0_type = config.texture.texture0_type.Value();
            bool need_smp0 = false;
            if ((used_tex_mask & 0x01u) != 0) {
                switch (tex0_type) {
                case TextureType::Texture2D:
                case TextureType::Projection2D:
                    out += ",\n    texture2d<half> tex0 [[texture(0)]]";
                    need_smp0 = true;
                    break;
                case TextureType::TextureCube:
                    out += ",\n    texturecube<half> tex_cube [[texture(3)]]";
                    need_smp0 = true;
                    break;
                case TextureType::Shadow2D:
                    out += ",\n    texture2d<uint> shadow_tex_2d [[texture(4)]]";
                    break;
                case TextureType::ShadowCube:
                    out += ",\n    texture2d_array<uint> shadow_tex_cube [[texture(5)]]";
                    break;
                default:
                    break;
                }
            }
            if ((used_tex_mask & 0x02u) != 0) {
                out += ",\n    texture2d<half> tex1 [[texture(1)]]";
            }
            if ((used_tex_mask & 0x04u) != 0) {
                out += ",\n    texture2d<half> tex2 [[texture(2)]]";
            }
            if (emit_lighting && user.use_custom_normal) {
                out += ",\n    texture2d<float> tex_normal [[texture(6)]]";
                need_smp0 = true;
            }
            if (is_shadow) {
                out += ",\n    uint4 fb_shadow [[color(0)]]";
            } else if (use_fb_fetch) {
                out += ",\n    half4 fb_dst_color [[color(0)]]";
            }
            if (need_smp0) {
                out += ",\n    sampler smp0 [[sampler(0)]]";
            }
            if ((used_tex_mask & 0x02u) != 0) {
                out += ",\n    sampler smp1 [[sampler(1)]]";
            }
            if ((used_tex_mask & 0x04u) != 0) {
                out += ",\n    sampler smp2 [[sampler(2)]]";
            }
        }
        out += ") {\n";

        // Early exit if alpha test is Never
        if (alpha_never) {
            out += "    discard_fragment();\n";
            if (is_shadow) {
                out += "    return uint4(0u);\n}\n";
            } else if (write_frag_depth) {
                out += "    return GuestFragOut{half4(0.0h), 0.0f};\n}\n";
            } else {
                out += "    return half4(0.0h);\n}\n";
            }
            result.source = std::move(out);
            return result;
        }

        // Fast exit for depth/stencil-only draws whose color output is completely unobserved.
        if (depth_only_noop) {
            if (write_frag_depth) {
                if (is_wbuf) {
                    out += "    float z_over_w = -in.position.z;\n"
                           "    float depth = (z_over_w * fs.depth_scale + fs.depth_offset) / in.position.w;\n";
                } else {
                    out += "    float depth = (-in.position.z) * fs.depth_scale + fs.depth_offset;\n";
                }
                out += "    return GuestFragOut{half4(0.0h), depth};\n}\n";
            } else {
                out += "    return half4(0.0h);\n}\n";
            }
            result.source = std::move(out);
            return result;
        }

        // Scissor test: Include is enforced in hardware by MTLScissorRect (unlocks Apple Silicon
        // TBDR HSR & Early-Z). Only Exclude requires software discard_fragment().
        WriteScissor();

        // Compute depth when needed by W-buffering, custom FS depth, fog, or shadow rendering
        const bool needs_depth_var =
            write_frag_depth || is_shadow || (config.texture.fog_mode == TexturingRegs::FogMode::Fog);
        if (needs_depth_var) {
            if (is_wbuf) {
                out += "    float z_over_w = -in.position.z;\n"
                       "    float depth = (z_over_w * fs.depth_scale + fs.depth_offset) / in.position.w;\n";
            } else if (is_shadow || write_frag_depth) {
                out += "    float depth = (-in.position.z) * fs.depth_scale + fs.depth_offset;\n";
            } else {
                out += "    float depth = in.position.z;\n";
            }
        }

        if (uses_primary_color) {
            out += "    half4 rounded_primary_color = byteround_h(in.primary_color);\n";
        }

        if (alpha_is_early_compatible) {
            // Pre-capture quad derivatives for any late 2D textures / ProcTex / normal map BEFORE
            // discard_fragment() so 2x2 helper-lane mip gradients remain 100% exact!
            WriteLateTextureGradients();
            // Sample only the textures needed for the alpha chain
            WriteTexSamplers(early_alpha_tex_mask, false);
            // Evaluate the exact alpha TEV chain and discard failing fragments BEFORE lighting,
            // ProcTex, late texture fetches, RGB TEV, and Fog!
            WriteEarlyAlphaChainAndTest();
            // Sample remaining textures using pre-captured gradients (or direct reads for Shadow2D)
            WriteTexSamplers(late_tex_mask, true);
            if (emit_proctex) {
                WriteProcTex(true);
            }
        } else {
            WriteTexSamplers(used_tex_mask & 0x07u, false);
            if (emit_proctex) {
                WriteProcTex(false);
            }
        }

        // Lighting (only emitted when enabled AND referenced by a live TEV stage)
        if (emit_lighting) {
            WriteLighting(alpha_is_early_compatible);
        }

        // TEV combiner stages
        if (uses_combiner_buffer) {
            out += "    half4 combiner_buffer = half4(0.0h);\n"
                   "    half4 next_combiner_buffer = fs.tev_combiner_buffer_color;\n";
            if (strict_alpha_fp32 && !alpha_is_early_compatible) {
                out += "    float combiner_buffer_a_f = 0.0f;\n"
                       "    float next_combiner_buffer_a_f = fs.tev_combiner_buffer_color_a_f;\n";
            }
        }
        out += "    half4 combiner_output = half4(0.0h);\n";
        if (strict_alpha_fp32 && !alpha_is_early_compatible) {
            out += "    float combiner_output_a_f = 0.0f;\n";
        }
        if (alpha_is_early_compatible) {
            out += strict_alpha_fp32 ? "    combiner_output.a = half(early_alpha_out);\n"
                                     : "    combiner_output.a = early_alpha_out;\n";
        }

        last_color_stage = -1;
        for (u32 i = 0; i < config.texture.tev_stages.size(); ++i) {
            if (!IsPassThroughColorStage(config.texture.tev_stages[i], i)) {
                last_color_stage = static_cast<int>(i);
            }
        }
        skip_last_color_byteround = false;
        if (last_color_stage >= 0 && !is_shadow && !cur_need_final_round &&
            config.texture.fog_mode == TexturingRegs::FogMode::None) {
            const TexturingRegs::TevStageConfig last_st =
                config.texture.tev_stages[last_color_stage];
            if (last_st.GetColorMultiplier() == 1 &&
                last_st.color_op != TexturingRegs::TevStageConfig::Operation::Dot3_RGBA) {
                bool later_alpha_reads_prev_rgb = false;
                if (!alpha_is_early_compatible) {
                    using Op = TexturingRegs::TevStageConfig::Operation;
                    using Src = TexturingRegs::TevStageConfig::Source;
                    using AMod = TexturingRegs::TevStageConfig::AlphaModifier;
                    for (u32 j = static_cast<u32>(last_color_stage) + 1u;
                         j < config.texture.tev_stages.size(); ++j) {
                        const TexturingRegs::TevStageConfig st = config.texture.tev_stages[j];
                        if (st.color_op == Op::Dot3_RGBA || IsPassThroughAlphaStage(st, j)) {
                            continue;
                        }
                        const u32 an = TevOpOperandCount(st.alpha_op);
                        const Src asrcs[3] = {st.alpha_source1, st.alpha_source2,
                                              st.alpha_source3};
                        const AMod amods[3] = {st.alpha_modifier1, st.alpha_modifier2,
                                               st.alpha_modifier3};
                        for (u32 k = 0; k < an; ++k) {
                            const Src raw = asrcs[k];
                            const Src eff =
                                (j == 0 && raw == Src::Previous) ? st.alpha_source3.Value() : raw;
                            if ((eff == Src::Previous || eff == Src::PreviousBuffer) &&
                                AlphaModReadsRGB(amods[k])) {
                                later_alpha_reads_prev_rgb = true;
                                break;
                            }
                        }
                        if (later_alpha_reads_prev_rgb) {
                            break;
                        }
                    }
                }
                skip_last_color_byteround = !later_alpha_reads_prev_rgb;
            }
        }

        last_alpha_stage = -1;
        for (u32 i = 0; i < config.texture.tev_stages.size(); ++i) {
            const TexturingRegs::TevStageConfig st = config.texture.tev_stages[i];
            if (st.color_op == TexturingRegs::TevStageConfig::Operation::Dot3_RGBA ||
                !IsPassThroughAlphaStage(st, i)) {
                last_alpha_stage = static_cast<int>(i);
            }
        }
        skip_last_alpha_byteround = false;
        if (last_alpha_stage >= 0 && !is_shadow && !strict_alpha_fp32 && !cur_need_final_round &&
            !alpha_is_early_compatible &&
            config.framebuffer.alpha_test_func == FramebufferRegs::CompareFunc::Always) {
            const TexturingRegs::TevStageConfig last_st =
                config.texture.tev_stages[last_alpha_stage];
            const bool updates_buf_a =
                uses_combiner_buffer && last_alpha_stage <= 3 &&
                config.TevStageUpdatesCombinerBufferAlpha(static_cast<u32>(last_alpha_stage));
            if (!updates_buf_a && last_st.GetAlphaMultiplier() == 1 &&
                last_st.color_op != TexturingRegs::TevStageConfig::Operation::Dot3_RGBA) {
                bool later_color_reads_prev_a = false;
                using Src = TexturingRegs::TevStageConfig::Source;
                using CMod = TexturingRegs::TevStageConfig::ColorModifier;
                for (u32 j = static_cast<u32>(last_alpha_stage) + 1u;
                     j < config.texture.tev_stages.size(); ++j) {
                    const TexturingRegs::TevStageConfig st = config.texture.tev_stages[j];
                    if (IsPassThroughColorStage(st, j)) {
                        continue;
                    }
                    const u32 cn = TevOpOperandCount(st.color_op);
                    const Src csrcs[3] = {st.color_source1, st.color_source2, st.color_source3};
                    const CMod cmods[3] = {st.color_modifier1, st.color_modifier2,
                                           st.color_modifier3};
                    for (u32 k = 0; k < cn; ++k) {
                        const Src raw = csrcs[k];
                        const Src eff =
                            (j == 0 && raw == Src::Previous) ? st.color_source3.Value() : raw;
                        if (eff == Src::Previous && ColorModReadsAlpha(cmods[k])) {
                            later_color_reads_prev_a = true;
                            break;
                        }
                    }
                    if (later_color_reads_prev_a) {
                        break;
                    }
                }
                skip_last_alpha_byteround = !later_color_reads_prev_a;
            }
        }

        for (u32 i = 0; i < config.texture.tev_stages.size(); ++i) {
            WriteTevStage(i, alpha_is_early_compatible);
        }

        if (!alpha_is_early_compatible) {
            if (strict_alpha_fp32) {
                WriteAlphaTest("combiner_output_a_f");
                out += "    combiner_output.a = half(combiner_output_a_f);\n";
            } else {
                WriteAlphaTest("combiner_output.a");
            }
        }

        // Fog / Gas
        if (config.texture.fog_mode == TexturingRegs::FogMode::Fog) {
            WriteFog();
        } else if (config.texture.fog_mode == TexturingRegs::FogMode::Gas) {
            if (is_shadow) {
                out += "    discard_fragment();\n"
                       "    return uint4(0u);\n}\n";
            } else if (write_frag_depth) {
                out += "    return GuestFragOut{half4(0.0h), depth};\n}\n";
            } else {
                out += "    return half4(0.0h);\n}\n";
            }
            result.source = std::move(out);
            return result;
        }

        if (is_shadow) {
            WriteShadowStore();
            out += "}\n";
        } else {
            // Series 16: omit redundant final byteround before UNORM8 ROP when neither software
            // MinMax blend nor LogicOp inspects the quantized value (ROP rounds natively).
            if (cur_need_final_round) {
                out += "    half4 final_color = byteround_h(saturate(combiner_output));\n";
            } else {
                out += "    half4 final_color = saturate(combiner_output);\n";
            }
            if (needs_minmax_blend && use_fb_fetch) {
                WriteMinMaxBlend();
            }
            WriteLogicOp(use_fb_fetch);

            if (write_frag_depth) {
                out += "    GuestFragOut frag_out;\n"
                       "    frag_out.color = final_color;\n"
                       "    frag_out.depth = depth;\n"
                       "    return frag_out;\n}\n";
            } else {
                out += "    return final_color;\n}\n";
            }
        }

        result.source = std::move(out);
        return result;
    }

private:
    bool IsUnitLodFree(u32 unit) const noexcept {
        if (unit > 2) return false;
        if (unit == 0) {
            const auto t0 = config.texture.texture0_type.Value();
            if (t0 != TextureType::Texture2D && t0 != TextureType::Projection2D) {
                return false;
            }
        }
        return ((config.texture.lod_free.Value() >> unit) & 1u) != 0;
    }

    // Series 16: PrimaryFragmentColor.a and SecondaryFragmentColor.a are compile-time constants
    // (1.0 when lighting is enabled without primary/secondary alpha, 0.0 when lighting is off).
    // Recognizing this unlocks Early Alpha Test on lit alpha-tested materials (e.g. MK7 foliage)!
    std::optional<f32> ConstantLightingAlpha(TexturingRegs::TevStageConfig::Source src) const noexcept {
        using Src = TexturingRegs::TevStageConfig::Source;
        if (src == Src::PrimaryFragmentColor) {
            if (!config.lighting.enable) return 0.0f;
            if (!config.lighting.enable_primary_alpha) return 1.0f;
        } else if (src == Src::SecondaryFragmentColor) {
            if (!config.lighting.enable) return 0.0f;
            if (!config.lighting.enable_secondary_alpha) return 1.0f;
        }
        return std::nullopt;
    }

    void RecordSourceUsage(TexturingRegs::TevStageConfig::Source src, bool is_alpha_chain,
                           u8& alpha_tex_mask, bool& early_ok) {
        using Src = TexturingRegs::TevStageConfig::Source;
        switch (src) {
        case Src::PrimaryColor:
            uses_primary_color = true;
            break;
        case Src::PrimaryFragmentColor:
            uses_primary_frag = true;
            if (is_alpha_chain) early_ok = false;
            break;
        case Src::SecondaryFragmentColor:
            uses_secondary_frag = true;
            if (is_alpha_chain) early_ok = false;
            break;
        case Src::Texture0:
            if (config.texture.texture0_type.Value() != TextureType::Disabled &&
                !shadow2d_const_one) {
                if (tex0_fb_fetch) {
                    tex0_fb_fetch_used = true;
                } else {
                    used_tex_mask |= 0x01u;
                    if (is_alpha_chain) alpha_tex_mask |= 0x01u;
                }
            }
            break;
        case Src::Texture1:
            used_tex_mask |= 0x02u;
            if (is_alpha_chain) alpha_tex_mask |= 0x02u;
            break;
        case Src::Texture2:
            used_tex_mask |= 0x04u;
            if (is_alpha_chain) alpha_tex_mask |= 0x04u;
            break;
        case Src::Texture3:
            if (config.proctex.enable) {
                used_tex_mask |= 0x08u;
                emit_proctex = true;
                if (is_alpha_chain) early_ok = false;
            }
            break;
        case Src::PreviousBuffer:
            uses_combiner_buffer = true;
            break;
        default:
            break;
        }
    }

    void AnalyzeUsage(bool is_shadow) {
        using Src = TexturingRegs::TevStageConfig::Source;
        using Op = TexturingRegs::TevStageConfig::Operation;

        const bool has_alpha_test =
            !is_shadow &&
            config.framebuffer.alpha_test_func != FramebufferRegs::CompareFunc::Always &&
            config.framebuffer.alpha_test_func != FramebufferRegs::CompareFunc::Never;

        bool early_ok = has_alpha_test;
        u8 alpha_tex_mask = 0;

        for (u32 i = 0; i < config.texture.tev_stages.size(); ++i) {
            const TexturingRegs::TevStageConfig stage = config.texture.tev_stages[i];
            if (stage.color_op == Op::Dot3_RGBA) {
                early_ok = false;
            }

            if (!IsPassThroughColorStage(stage, i)) {
                const u32 n = TevOpOperandCount(stage.color_op);
                const Src csrcs[3] = {stage.color_source1, stage.color_source2,
                                      stage.color_source3};
                const TexturingRegs::TevStageConfig::ColorModifier cmods[3] = {
                    stage.color_modifier1, stage.color_modifier2, stage.color_modifier3};
                for (u32 k = 0; k < n; ++k) {
                    const Src raw = csrcs[k];
                    const Src eff = (i == 0 && raw == Src::Previous) ? stage.color_source3.Value()
                                                                     : raw;
                    if ((eff == Src::Previous || eff == Src::PreviousBuffer) &&
                        ColorModReadsAlpha(cmods[k])) {
                        if (eff == Src::Previous && i > 0) {
                            early_prev_a_mask |= static_cast<u8>(1u << (i - 1u));
                        } else if (eff == Src::PreviousBuffer) {
                            early_buf_a_mask |= static_cast<u8>(1u << i);
                        }
                    }
                    if (ColorModReadsAlpha(cmods[k]) && ConstantLightingAlpha(eff).has_value()) {
                        continue;
                    }
                    RecordSourceUsage(eff, false, alpha_tex_mask, early_ok);
                }
            }

            if (stage.color_op != Op::Dot3_RGBA && !IsPassThroughAlphaStage(stage, i)) {
                const u32 n = TevOpOperandCount(stage.alpha_op);
                const Src asrcs[3] = {stage.alpha_source1, stage.alpha_source2,
                                      stage.alpha_source3};
                const TexturingRegs::TevStageConfig::AlphaModifier amods[3] = {
                    stage.alpha_modifier1, stage.alpha_modifier2, stage.alpha_modifier3};
                for (u32 k = 0; k < n; ++k) {
                    const Src raw = asrcs[k];
                    const Src eff = (i == 0 && raw == Src::Previous) ? stage.alpha_source3.Value()
                                                                     : raw;
                    if ((eff == Src::Previous || eff == Src::PreviousBuffer) &&
                        AlphaModReadsRGB(amods[k])) {
                        early_ok = false;
                    }
                    if (!AlphaModReadsRGB(amods[k]) && ConstantLightingAlpha(eff).has_value()) {
                        continue;
                    }
                    RecordSourceUsage(eff, true, alpha_tex_mask, early_ok);
                }
            }
        }

        emit_lighting = config.lighting.enable && (uses_primary_frag || uses_secondary_frag);
        if (emit_lighting) {
            const auto& lighting = config.lighting;
            if (!user.use_custom_normal &&
                (lighting.bump_mode == LightingRegs::LightingBumpMode::NormalMap ||
                 lighting.bump_mode == LightingRegs::LightingBumpMode::TangentMap)) {
                const u32 sel = lighting.bump_selector.Value();
                if (sel == 0 && config.texture.texture0_type.Value() != TextureType::Disabled) {
                    if (tex0_fb_fetch) {
                        tex0_fb_fetch_used = true;
                    } else if (!shadow2d_const_one) {
                        used_tex_mask |= 0x01u;
                    }
                } else if (sel == 1 || sel == 2) {
                    used_tex_mask |= static_cast<u8>(1u << sel);
                } else if (sel == 3 && config.proctex.enable) {
                    used_tex_mask |= 0x08u;
                    emit_proctex = true;
                }
            }
            if (lighting.enable_shadow) {
                const u32 sel = lighting.shadow_selector.Value();
                if (sel == 0 && config.texture.texture0_type.Value() != TextureType::Disabled) {
                    if (tex0_fb_fetch) {
                        tex0_fb_fetch_used = true;
                    } else if (!shadow2d_const_one) {
                        used_tex_mask |= 0x01u;
                    }
                } else if (sel == 1 || sel == 2) {
                    used_tex_mask |= static_cast<u8>(1u << sel);
                } else if (sel == 3 && config.proctex.enable) {
                    used_tex_mask |= 0x08u;
                    emit_proctex = true;
                }
            }
            if (lighting.src_num > 0) {
                const bool sup_spot = LightingRegs::IsLightingSamplerSupported(
                    lighting.config, LightingRegs::LightingSampler::SpotlightAttenuation);
                const bool use_d0 = uses_secondary_frag && lighting.lut_d0.enable &&
                                    LightingRegs::IsLightingSamplerSupported(
                                        lighting.config,
                                        LightingRegs::LightingSampler::Distribution0);
                const bool use_d1 = uses_secondary_frag && lighting.lut_d1.enable &&
                                    LightingRegs::IsLightingSamplerSupported(
                                        lighting.config,
                                        LightingRegs::LightingSampler::Distribution1);
                const bool use_rr = uses_secondary_frag && lighting.lut_rr.enable &&
                                    LightingRegs::IsLightingSamplerSupported(
                                        lighting.config,
                                        LightingRegs::LightingSampler::ReflectRed);
                const bool use_rg = uses_secondary_frag && lighting.lut_rg.enable &&
                                    LightingRegs::IsLightingSamplerSupported(
                                        lighting.config,
                                        LightingRegs::LightingSampler::ReflectGreen);
                const bool use_rb = uses_secondary_frag && lighting.lut_rb.enable &&
                                    LightingRegs::IsLightingSamplerSupported(
                                        lighting.config,
                                        LightingRegs::LightingSampler::ReflectBlue);
                const bool any_fr = lighting.lut_fr.enable &&
                                    LightingRegs::IsLightingSamplerSupported(
                                        lighting.config, LightingRegs::LightingSampler::Fresnel) &&
                                    ((uses_primary_frag && lighting.enable_primary_alpha) ||
                                     (uses_secondary_frag && lighting.enable_secondary_alpha));
                const bool need_tangent = (lighting.config == LightingRegs::LightingConfig::Config7);
                auto is_half_in = [](LightingRegs::LightingLutInput in_t) noexcept -> bool {
                    return in_t == LightingRegs::LightingLutInput::NH ||
                           in_t == LightingRegs::LightingLutInput::VH ||
                           in_t == LightingRegs::LightingLutInput::CP;
                };
                bool any_positional = false;
                bool any_nv = false;
                bool any_half_vec = false;
                for (u32 li = 0; li < lighting.src_num; ++li) {
                    const auto& lc = lighting.lights[li];
                    if (!lc.directional) {
                        any_positional = true;
                    }
                    const bool use_spot = lc.spot_atten_enable && sup_spot;
                    const bool use_fr = (li == lighting.src_num - 1) && any_fr;
                    auto uses_in = [&](LightingRegs::LightingLutInput in_t) noexcept -> bool {
                        return (use_spot && lighting.lut_sp.type == in_t) ||
                               (use_d0 && lighting.lut_d0.type == in_t) ||
                               (use_d1 && lighting.lut_d1.type == in_t) ||
                               (use_rr && lighting.lut_rr.type == in_t) ||
                               (use_rg && lighting.lut_rg.type == in_t) ||
                               (use_rb && lighting.lut_rb.type == in_t) ||
                               (use_fr && lighting.lut_fr.type == in_t);
                    };
                    if (uses_in(LightingRegs::LightingLutInput::NV)) {
                        any_nv = true;
                    }
                    const bool need_cp =
                        need_tangent && uses_in(LightingRegs::LightingLutInput::CP);
                    const bool need_nh = need_cp || uses_in(LightingRegs::LightingLutInput::NH);
                    const bool need_vh = uses_in(LightingRegs::LightingLutInput::VH);
                    const bool need_geo =
                        uses_secondary_frag && (lc.geometric_factor_0 || lc.geometric_factor_1);
                    if (need_nh || need_vh || need_cp || need_geo ||
                        (use_spot && is_half_in(lighting.lut_sp.type)) ||
                        (use_fr && is_half_in(lighting.lut_fr.type))) {
                        any_half_vec = true;
                    }
                }
                lighting_needs_view_norm = any_nv || any_half_vec;
                lighting_needs_in_view = lighting_needs_view_norm || any_positional;
            }
        }

        if (early_ok) {
            u8 late = static_cast<u8>((used_tex_mask & 0x07u) & ~alpha_tex_mask);
            // Keep CubeMap sampling pre-discard so we never need gradientcube on a discarded quad.
            if ((late & 0x01u) != 0 &&
                config.texture.texture0_type.Value() == TextureType::TextureCube) {
                alpha_tex_mask |= 0x01u;
                late &= static_cast<u8>(~0x01u);
            }
            // Only pay for split early-alpha codegen when something non-trivial actually gets
            // skipped by early discard (lighting, ProcTex, late texture, fog, or multi-stage RGB).
            const bool skips_work =
                emit_lighting || emit_proctex || (late != 0) ||
                (config.texture.fog_mode == TexturingRegs::FogMode::Fog);
            if (skips_work) {
                alpha_is_early_compatible = true;
                early_alpha_tex_mask = alpha_tex_mask;
                late_tex_mask = late;
            }
        }
    }

    std::string TexValExpr(u32 idx) const {
        if (idx == 0 && shadow2d_const_one) {
            return "half4(1.0h)";
        }
        if (idx == 0 && tex0_fb_fetch) {
            return "fb_dst_color";
        }
        if ((used_tex_mask & static_cast<u8>(1u << idx)) != 0) {
            return fmt::format("tex_val{}", idx);
        }
        return "half4(0.0h)";
    }

    void DefineLightingHelpers() {
        out += R"(
static inline half LookupLightingLUT(device const half2* lut_lf, constant FSUniformData& fs,
                                     int lut_index, int index, half delta) {
    int lut_off = fs.lighting_lut_offset[lut_index >> 2][lut_index & 3];
    half2 entry = lut_lf[lut_off + index];
    return fma(entry.y, delta, entry.x);
}

static inline half LookupLightingLUTUnsigned(device const half2* lut_lf, constant FSUniformData& fs,
                                             int lut_index, half pos) {
    half scaled = saturate(pos) * 256.0h;
    half idx_h = min(floor(scaled), 255.0h);
    return LookupLightingLUT(lut_lf, fs, lut_index, int(idx_h), scaled - idx_h);
}

static inline half LookupLightingLUTSigned(device const half2* lut_lf, constant FSUniformData& fs,
                                           int lut_index, half pos) {
    half scaled = clamp(pos, -1.0h, 1.0h) * 128.0h;
    half idx_h = clamp(floor(scaled), -128.0h, 127.0h);
    int idx = int(idx_h) & 255;
    return LookupLightingLUT(lut_lf, fs, lut_index, idx, scaled - idx_h);
}
)";
    }

    void DefineShadowHelpers(bool is_shadow) {
        const bool uses_shadow_2d =
            (used_tex_mask & 0x01u) != 0 &&
            config.texture.texture0_type.Value() == TextureType::Shadow2D;
        const bool uses_shadow_cube =
            (used_tex_mask & 0x01u) != 0 &&
            config.texture.texture0_type.Value() == TextureType::ShadowCube;
        if (!is_shadow && !uses_shadow_2d && !uses_shadow_cube) {
            return;
        }
        if (is_shadow) {
            out += R"(
static inline uint UpdateShadow(uint old_val, uint d, uint s, float bias_const, float bias_lin) {
    uint ref_d = old_val >> 8u;
    uint ref_s = old_val & 0xFFu;
    if (d < ref_d) {
        if (s == 0u) {
            ref_d = d;
        } else {
            float denom = bias_const + bias_lin * (float(d) / float(ref_d));
            uint atten_s = (denom > 0.0f) ? uint(float(s) / denom) : 0u;
            ref_s = min(atten_s, ref_s);
        }
    }
    return (ref_d << 8u) | (ref_s & 0xFFu);
}
)";
        }
        if (uses_shadow_2d || uses_shadow_cube) {
            out += R"(
static inline half CompareShadow(uint pixel, uint z) {
    uint d = pixel >> 8u;
    uint s = pixel & 0xFFu;
    return (d <= z) ? 0.0h : (half(s) * half(1.0h / 255.0h));
}

static inline half4 CompareShadow4(uint4 pixels, uint z) {
    uint4 d = pixels >> 8u;
    uint4 s = pixels & 0xFFu;
    return select(half4(s) * half(1.0h / 255.0h), half4(0.0h), d <= z);
}

static inline half MixShadow2(half4 s, half2 a) {
    half2 t = mix(s.xy, s.zw, a.yy);
    return mix(t.x, t.y, a.x);
}
)";
        }
        if (uses_shadow_2d) {
            out += R"(
static inline half SampleShadow2DTexel(texture2d<uint> shadow_tex, int2 uv, int2 dims, uint z) {
    if (uint(uv.x) >= uint(dims.x) || uint(uv.y) >= uint(dims.y)) {
        return 1.0h;
    }
    return CompareShadow(shadow_tex.read(uint2(uv)).x, z);
}

static inline half SampleShadow2D(texture2d<uint> shadow_tex, float2 uv, float w,
                                  int shadow_texture_bias) {
)";
            if (!config.texture.shadow_texture_orthographic) {
                out += "    uv /= w;\n";
                out += "    if (!isfinite(uv.x) || !isfinite(uv.y)) return 1.0h;\n";
            }
            out += R"(    int2 dims = int2(int(shadow_tex.get_width()), int(shadow_tex.get_height()));
    float2 coord = float2(dims) * uv - float2(0.5f);
    float2 coord_floor = floor(coord);
    int2 i = int2(coord_floor);
    if (i.x < -1 || i.y < -1 || i.x >= dims.x || i.y >= dims.y) {
        return 1.0h;
    }
    uint z = uint(max(0, int(min(abs(w), 1.0f) * float(0xFFFFFF)) - shadow_texture_bias));
    half2 f = half2(coord - coord_floor);
    if (i.x >= 0 && i.y >= 0 && i.x + 1 < dims.x && i.y + 1 < dims.y) {
        constexpr sampler sh_gather_smp(coord::normalized, address::clamp_to_edge, filter::nearest);
        uint4 px = shadow_tex.gather(sh_gather_smp, (coord_floor + float2(1.0f)) / float2(dims));
        return MixShadow2(CompareShadow4(uint4(px.w, px.z, px.x, px.y), z), f);
    }
    half4 s = half4(
        SampleShadow2DTexel(shadow_tex, i, dims, z),
        SampleShadow2DTexel(shadow_tex, i + int2(1, 0), dims, z),
        SampleShadow2DTexel(shadow_tex, i + int2(0, 1), dims, z),
        SampleShadow2DTexel(shadow_tex, i + int2(1, 1), dims, z));
    return MixShadow2(s, f);
}
)";
        }
        if (uses_shadow_cube) {
            out += R"(
static inline half SampleShadowCube(texture2d_array<uint> shadow_cube, float2 uv, float w,
                                    int shadow_texture_bias) {
    int2 size = int2(int(shadow_cube.get_width()), int(shadow_cube.get_height()));
    float3 c = float3(uv, w);
    float3 a = abs(c);
    uint face = 0u;
    if (a.x > a.y && a.x > a.z) {
        w = a.x;
        uv = -c.zy;
        if (c.x < 0.0f) {
            uv.x = -uv.x;
            face = 1u;
        } else {
            face = 0u;
        }
    } else if (a.y > a.z) {
        w = a.y;
        uv = c.xz;
        if (c.y < 0.0f) {
            uv.y = -uv.y;
            face = 3u;
        } else {
            face = 2u;
        }
    } else {
        w = a.z;
        uv = -c.xy;
        if (c.z > 0.0f) {
            uv.x = -uv.x;
            face = 4u;
        } else {
            face = 5u;
        }
    }
    uint z = uint(max(0, int(min(w, 1.0f) * float(0xFFFFFF)) - shadow_texture_bias));
    float2 coord = float2(size) * (uv / max(w, 1e-12f) * float2(0.5f) + float2(0.5f)) - float2(0.5f);
    float2 coord_floor = floor(coord);
    half2 f = half2(coord - coord_floor);
    int2 i = int2(coord_floor);
    if (i.x >= 0 && i.y >= 0 && i.x + 1 < size.x && i.y + 1 < size.y) {
        constexpr sampler sh_gather_smp(coord::normalized, address::clamp_to_edge, filter::nearest);
        uint4 px = shadow_cube.gather(sh_gather_smp, (coord_floor + float2(1.0f)) / float2(size), face);
        return MixShadow2(CompareShadow4(uint4(px.w, px.z, px.x, px.y), z), f);
    }
    int2 cmin = int2(0);
    int2 cmax = max(size - int2(1, 1), int2(0));
    int2 i00 = clamp(i, cmin, cmax);
    int2 i10 = clamp(i + int2(1, 0), cmin, cmax);
    int2 i01 = clamp(i + int2(0, 1), cmin, cmax);
    int2 i11 = clamp(i + int2(1, 1), cmin, cmax);
    half4 s = half4(
        CompareShadow(shadow_cube.read(uint2(i00), face).x, z),
        CompareShadow(shadow_cube.read(uint2(i10), face).x, z),
        CompareShadow(shadow_cube.read(uint2(i01), face).x, z),
        CompareShadow(shadow_cube.read(uint2(i11), face).x, z));
    return MixShadow2(s, f);
}
)";
        }
    }

    void DefineProcTexHelpers() {
        out += R"(
static inline float ProcTexLookupLUT(device const float2* lut_rg, int offset, float coord) {
    float c = coord * 128.0f;
    float idx_i = clamp(floor(c), 0.0f, 127.0f);
    float idx_f = c - idx_i;
    float2 entry = lut_rg[int(idx_i) + offset];
    return saturate(fma(entry.y, idx_f, entry.x));
}
)";
        if (config.proctex.noise_enable) {
            out += R"(
static inline int ProcTexNoiseRand1D(int v) {
    // Series 16: 16x4-bit table packed in two 32-bit constants (zero indexed constant loads).
    int idx = (v / 9) & 0xF;
    uint packed = (idx < 8) ? 0xC7948A40u : 0xB2FBEDF5u;
    int t = int((packed >> uint((idx & 7) * 4)) & 0xFu);
    return ((v % 9 + 2) * 3 & 0xF) ^ t;
}

static inline float ProcTexNoiseRand2D(float2 pt) {
    int u2 = ProcTexNoiseRand1D(int(pt.x));
    int v2 = ProcTexNoiseRand1D(int(pt.y));
    v2 += ((u2 & 3) == 1) ? 4 : 0;
    v2 ^= (u2 & 1) * 6;
    v2 += 10 + u2;
    v2 &= 0xF;
    uint packed = (u2 < 8) ? 0x54708F2Au : 0xE39D62D5u;
    v2 ^= int((packed >> uint((u2 & 7) * 4)) & 0xFu);
    return -1.0f + float(v2) * (2.0f / 15.0f);
}

static inline float ProcTexNoiseCoef(device const float2* lut_rg, constant FSUniformData& fs, float2 x) {
    float2 grid = 9.0f * fs.proctex_noise_f * abs(x + fs.proctex_noise_p);
    float2 pt = floor(grid);
    float2 f = grid - pt;
    float g0 = ProcTexNoiseRand2D(pt) * (f.x + f.y);
    float g1 = ProcTexNoiseRand2D(pt + float2(1.0f, 0.0f)) * (f.x + f.y - 1.0f);
    float g2 = ProcTexNoiseRand2D(pt + float2(0.0f, 1.0f)) * (f.x + f.y - 1.0f);
    float g3 = ProcTexNoiseRand2D(pt + float2(1.0f, 1.0f)) * (f.x + f.y - 2.0f);
    float xn = ProcTexLookupLUT(lut_rg, fs.proctex_noise_lut_offset, f.x);
    float yn = ProcTexLookupLUT(lut_rg, fs.proctex_noise_lut_offset, f.y);
    return mix(mix(g0, g1, xn), mix(g2, g3, xn), yn);
}
)";
        }

        out += "static inline float4 SampleProcTexColor(device const float4* lut_rgba, "
               "constant FSUniformData& fs, float lut_coord, int level) {\n";
        out += fmt::format("    int lut_width = {} >> level;\n", config.proctex.lut_width);
        out += fmt::format(
            "    int lut_offsets[8] = {{{}, {}, {}, {}, 0xF0, 0xF8, 0xFC, 0xFE}};\n",
            config.proctex.lut_offset0, config.proctex.lut_offset1, config.proctex.lut_offset2,
            config.proctex.lut_offset3);
        out += "    int lut_offset = lut_offsets[clamp(level, 0, 7)];\n"
               "    float c = saturate(lut_coord) * float(max(lut_width - 1, 0));\n";
        switch (config.proctex.lut_filter) {
        case ProcTexFilter::Linear:
        case ProcTexFilter::LinearMipmapLinear:
        case ProcTexFilter::LinearMipmapNearest:
            out += "    int li = int(c) + lut_offset;\n"
                   "    float lf = fract(c);\n"
                   "    return fma(float4(lf), lut_rgba[li + fs.proctex_diff_lut_offset], "
                   "lut_rgba[li + fs.proctex_lut_offset]);\n";
            break;
        default:
            out += "    return lut_rgba[int(rint(c)) + lut_offset + fs.proctex_lut_offset];\n";
            break;
        }
        out += "}\n\n";
    }

    void AppendProcTexClamp(std::string_view var, ProcTexClamp mode) {
        switch (mode) {
        case ProcTexClamp::ToZero:
            out += fmt::format("    {0} = {0} > 1.0f ? 0.0f : {0};\n", var);
            break;
        case ProcTexClamp::ToEdge:
            out += fmt::format("    {0} = min({0}, 1.0f);\n", var);
            break;
        case ProcTexClamp::SymmetricalRepeat:
            out += fmt::format("    {0} = fract({0});\n", var);
            break;
        case ProcTexClamp::MirroredRepeat:
            out += fmt::format("    {0} = (int({0}) & 1) == 0 ? fract({0}) : 1.0f - fract({0});\n",
                               var);
            break;
        case ProcTexClamp::Pulse:
            out += fmt::format("    {0} = {0} > 0.5f ? 1.0f : 0.0f;\n", var);
            break;
        default:
            break;
        }
    }

    void AppendProcTexShift(std::string_view v, ProcTexShift mode, ProcTexClamp clamp_mode) {
        std::string offset = (clamp_mode == ProcTexClamp::MirroredRepeat) ? "1.0f" : "0.5f";
        switch (mode) {
        case ProcTexShift::None: out += "0.0f"; break;
        case ProcTexShift::Odd:
            out += fmt::format("{} * float((int({}) / 2) % 2)", offset, v);
            break;
        case ProcTexShift::Even:
            out += fmt::format("{} * float(((int({}) + 1) / 2) % 2)", offset, v);
            break;
        default: out += "0.0f"; break;
        }
    }

    void AppendProcTexCombine(ProcTexCombiner combiner, std::string_view offset) {
        std::string expr = "0.0f";
        switch (combiner) {
        case ProcTexCombiner::U: expr = "pt_u"; break;
        case ProcTexCombiner::U2: expr = "(pt_u * pt_u)"; break;
        case ProcTexCombiner::V: expr = "pt_v"; break;
        case ProcTexCombiner::V2: expr = "(pt_v * pt_v)"; break;
        case ProcTexCombiner::Add: expr = "((pt_u + pt_v) * 0.5f)"; break;
        case ProcTexCombiner::Add2: expr = "((pt_u * pt_u + pt_v * pt_v) * 0.5f)"; break;
        case ProcTexCombiner::SqrtAdd2: expr = "min(sqrt(pt_u * pt_u + pt_v * pt_v), 1.0f)"; break;
        case ProcTexCombiner::Min: expr = "min(pt_u, pt_v)"; break;
        case ProcTexCombiner::Max: expr = "max(pt_u, pt_v)"; break;
        case ProcTexCombiner::RMax:
            expr = "min(((pt_u + pt_v) * 0.5f + sqrt(pt_u * pt_u + pt_v * pt_v)) * 0.5f, 1.0f)";
            break;
        }
        out += fmt::format("ProcTexLookupLUT(lut_rg, fs.{}, {})", offset, expr);
    }

    std::string GetTex2DUVExpr(u32 unit) const {
        if (unit == 0) {
            return (config.texture.texture0_type.Value() == TextureType::Projection2D)
                       ? "(in.texcoord0 / in.texcoord0_w)"
                       : "in.texcoord0";
        }
        if (unit == 1) {
            return "in.texcoord1";
        }
        return config.texture.texture2_use_coord1 ? "in.texcoord1" : "in.texcoord2";
    }

    void WriteLateTextureGradients() {
        auto emit_grad = [&](u32 unit) {
            // Series 16: lod_free units sample at fixed level(0.0f) and need no dfdx/dfdy/exp2!
            if (IsUnitLodFree(unit)) {
                return;
            }
            out += fmt::format("    float2 _uv{0} = {1};\n", unit, GetTex2DUVExpr(unit));
            out += fmt::format("    float _ls{0} = exp2(fs.tex_lod_bias[{0}]);\n", unit);
            out += fmt::format("    float2 _ddx{0} = dfdx(_uv{0}) * _ls{0};\n", unit);
            out += fmt::format("    float2 _ddy{0} = dfdy(_uv{0}) * _ls{0};\n", unit);
        };
        if ((late_tex_mask & 0x01u) != 0) {
            const auto t0 = config.texture.texture0_type.Value();
            if (t0 == TextureType::Texture2D || t0 == TextureType::Projection2D) {
                emit_grad(0);
            }
        }
        if ((late_tex_mask & 0x02u) != 0) {
            emit_grad(1);
        }
        if ((late_tex_mask & 0x04u) != 0) {
            emit_grad(2);
        }
        if (emit_proctex) {
            const u32 coord_idx = std::min<u32>(config.proctex.coord.Value(), 2u);
            out += fmt::format("    float2 pt_uv = abs(in.texcoord{});\n", coord_idx);
            out += "    float2 pt_duv = max(abs(dfdx(pt_uv)), abs(dfdy(pt_uv)));\n";
        }
        if (emit_lighting && user.use_custom_normal) {
            out += "    float2 _n_ddx = dfdx(in.texcoord0);\n"
                   "    float2 _n_ddy = dfdy(in.texcoord0);\n";
        }
    }

    void WriteTexSamplers(u8 mask, bool use_precomputed_grad) {
        auto sample_2d = [&](u32 unit) {
            const auto border = config.texture.texture_border_color[unit];
            const bool lod_free = IsUnitLodFree(unit);
            const bool has_pregrad = use_precomputed_grad && !lod_free;
            const std::string uv_var =
                has_pregrad ? fmt::format("_uv{}", unit) : GetTex2DUVExpr(unit);
            const std::string uv_arg =
                (has_pregrad || border.enable_s || border.enable_t) ? fmt::format("_uv{}", unit)
                                                                    : uv_var;
            std::string sample_call;
            if (lod_free) {
                // Series 16: single-level equal-filter sampler -> zero quad-derivative overhead!
                sample_call = fmt::format("tex{0}.sample(smp{0}, {1}, level(0.0f))", unit, uv_arg);
            } else if (has_pregrad) {
                sample_call =
                    fmt::format("tex{0}.sample(smp{0}, _uv{0}, gradient2d(_ddx{0}, _ddy{0}))",
                                unit);
            } else {
                sample_call = fmt::format("tex{0}.sample(smp{0}, {1}, bias(fs.tex_lod_bias[{0}]))",
                                          unit, uv_arg);
            }
            if (border.enable_s || border.enable_t) {
                if (!has_pregrad) {
                    out += fmt::format("    float2 _uv{0} = {1};\n", unit, uv_var);
                }
                std::string cond;
                if (border.enable_s) {
                    cond += fmt::format("(_uv{0}.x < 0.0f || _uv{0}.x > 1.0f)", unit);
                }
                if (border.enable_t) {
                    if (!cond.empty()) cond += " || ";
                    cond += fmt::format("(_uv{0}.y < 0.0f || _uv{0}.y > 1.0f)", unit);
                }
                out += fmt::format("    half4 _ts{0} = {1};\n", unit, sample_call);
                out += fmt::format("    half4 tex_val{0} = ({1}) ? fs.tex_border_color[{0}] : _ts{0};\n",
                                   unit, cond);
            } else {
                out += fmt::format("    half4 tex_val{0} = {1};\n", unit, sample_call);
            }
        };

        if ((mask & 0x01u) != 0) {
            switch (config.texture.texture0_type.Value()) {
            case TextureType::Texture2D:
            case TextureType::Projection2D:
                sample_2d(0);
                break;
            case TextureType::TextureCube:
                out += "    half4 tex_val0 = tex_cube.sample(smp0, float3(in.texcoord0, in.texcoord0_w));\n";
                break;
            case TextureType::Shadow2D:
                out += "    half4 tex_val0 = half4(SampleShadow2D(shadow_tex_2d, in.texcoord0, "
                       "in.texcoord0_w, fs.shadow_texture_bias));\n";
                break;
            case TextureType::ShadowCube:
                out += "    half4 tex_val0 = half4(SampleShadowCube(shadow_tex_cube, "
                       "in.texcoord0, in.texcoord0_w, fs.shadow_texture_bias));\n";
                break;
            default:
                out += "    half4 tex_val0 = half4(0.0h);\n";
                break;
            }
        }
        if ((mask & 0x02u) != 0) {
            sample_2d(1);
        }
        if ((mask & 0x04u) != 0) {
            sample_2d(2);
        }
    }

    void WriteProcTex(bool precomputed_duv) {
        if (!precomputed_duv) {
            const u32 coord_idx = std::min<u32>(config.proctex.coord.Value(), 2u);
            out += fmt::format("    float2 pt_uv = abs(in.texcoord{});\n", coord_idx);
            out += "    float2 pt_duv = max(abs(dfdx(pt_uv)), abs(dfdy(pt_uv)));\n";
        }
        out += fmt::format(
            "    float pt_lod = (fs.proctex_bias == 0.0f) ? 0.0f : "
            "log2(abs(float({}) * fs.proctex_bias) * (pt_duv.x + pt_duv.y));\n",
            config.proctex.lut_width);
        out += fmt::format("    pt_lod = clamp(pt_lod, {:.4f}f, {:.4f}f);\n",
                           std::max(0.0f, static_cast<f32>(config.proctex.lod_min)),
                           std::min(7.0f, static_cast<f32>(config.proctex.lod_max)));
        out += "    float pt_u_shift = ";
        AppendProcTexShift("pt_uv.y", config.proctex.u_shift, config.proctex.u_clamp);
        out += ";\n    float pt_v_shift = ";
        AppendProcTexShift("pt_uv.x", config.proctex.v_shift, config.proctex.v_clamp);
        out += ";\n";
        if (config.proctex.noise_enable) {
            out += "    pt_uv = abs(pt_uv + fs.proctex_noise_a * "
                   "ProcTexNoiseCoef(lut_rg, fs, pt_uv));\n";
        }
        out += "    float pt_u = pt_uv.x + pt_u_shift;\n"
               "    float pt_v = pt_uv.y + pt_v_shift;\n";
        AppendProcTexClamp("pt_u", config.proctex.u_clamp);
        AppendProcTexClamp("pt_v", config.proctex.v_clamp);
        out += "    float pt_coord = ";
        AppendProcTexCombine(config.proctex.color_combiner, "proctex_color_map_offset");
        out += ";\n";
        switch (config.proctex.lut_filter) {
        case ProcTexFilter::NearestMipmapNearest:
        case ProcTexFilter::LinearMipmapNearest:
            out += "    half4 tex_val3 = half4(SampleProcTexColor(lut_rgba, fs, pt_coord, "
                   "int(rint(pt_lod))));\n";
            break;
        case ProcTexFilter::NearestMipmapLinear:
        case ProcTexFilter::LinearMipmapLinear:
            out += "    int pt_li = int(pt_lod);\n"
                   "    half4 tex_val3 = half4(mix(SampleProcTexColor(lut_rgba, fs, pt_coord, pt_li), "
                   "SampleProcTexColor(lut_rgba, fs, pt_coord, pt_li + 1), fract(pt_lod)));\n";
            break;
        default:
            out += "    half4 tex_val3 = half4(SampleProcTexColor(lut_rgba, fs, pt_coord, 0));\n";
            break;
        }
        if (config.proctex.separate_alpha) {
            out += "    tex_val3.a = half(";
            AppendProcTexCombine(config.proctex.alpha_combiner, "proctex_alpha_map_offset");
            out += ");\n";
        }
    }

    void WriteScissor() {
        const auto mode = config.framebuffer.scissor_test_mode.Value();
        // ScissorMode::Include is intersected with draw_rect into hardware MTLScissorRect,
        // preserving Apple Silicon TBDR HSR & Early-Z. Only Exclude needs software discard.
        if (mode != RasterizerRegs::ScissorMode::Exclude) return;
        out += "    if (in.position.x >= float(fs.scissor_x1) && in.position.y >= float(fs.scissor_y1) && "
               "in.position.x < float(fs.scissor_x2) && in.position.y < float(fs.scissor_y2)) "
               "discard_fragment();\n";
    }

    void WriteLighting(bool use_precomputed_normal_grad) {
        const auto& lighting = config.lighting;
        if (uses_primary_frag) {
            out += "    half4 primary_fragment_color = half4(fs.lighting_global_ambient.xyz, 1.0h);\n";
        }
        if (uses_secondary_frag) {
            out += "    half4 secondary_fragment_color = half4(0.0h, 0.0h, 0.0h, 1.0h);\n";
        }
        if (lighting.src_num == 0) {
            if (uses_primary_frag) {
                out += "    primary_fragment_color = saturate(primary_fragment_color);\n";
            }
            return;
        }

        const bool sup_spot = LightingRegs::IsLightingSamplerSupported(
            lighting.config, LightingRegs::LightingSampler::SpotlightAttenuation);
        const bool use_d0 = uses_secondary_frag && lighting.lut_d0.enable &&
                            LightingRegs::IsLightingSamplerSupported(
                                lighting.config, LightingRegs::LightingSampler::Distribution0);
        const bool use_d1 = uses_secondary_frag && lighting.lut_d1.enable &&
                            LightingRegs::IsLightingSamplerSupported(
                                lighting.config, LightingRegs::LightingSampler::Distribution1);
        const bool use_rr = uses_secondary_frag && lighting.lut_rr.enable &&
                            LightingRegs::IsLightingSamplerSupported(
                                lighting.config, LightingRegs::LightingSampler::ReflectRed);
        const bool use_rg = uses_secondary_frag && lighting.lut_rg.enable &&
                            LightingRegs::IsLightingSamplerSupported(
                                lighting.config, LightingRegs::LightingSampler::ReflectGreen);
        const bool use_rb = uses_secondary_frag && lighting.lut_rb.enable &&
                            LightingRegs::IsLightingSamplerSupported(
                                lighting.config, LightingRegs::LightingSampler::ReflectBlue);
        const bool any_fr = lighting.lut_fr.enable &&
                            LightingRegs::IsLightingSamplerSupported(
                                lighting.config, LightingRegs::LightingSampler::Fresnel) &&
                            ((uses_primary_frag && lighting.enable_primary_alpha) ||
                             (uses_secondary_frag && lighting.enable_secondary_alpha));
        bool any_spot = false;
        for (u32 li = 0; li < lighting.src_num; ++li) {
            if (lighting.lights[li].spot_atten_enable && sup_spot) {
                any_spot = true;
                break;
            }
        }
        const bool need_tangent = (lighting.config == LightingRegs::LightingConfig::Config7);

        if (uses_primary_frag) {
            out += "    half4 diffuse_sum = half4(0.0h, 0.0h, 0.0h, 1.0h);\n";
        }
        if (uses_secondary_frag) {
            out += "    half4 specular_sum = half4(0.0h, 0.0h, 0.0h, 1.0h);\n";
        }

        out += "    half4 qh = half4(in.normquat * rsqrt(max(dot(in.normquat, in.normquat), 1e-12f)));\n";
        if (user.use_custom_normal) {
            if (use_precomputed_normal_grad) {
                out += "    half3 surface_normal = fma(half3(2.0h), half3(tex_normal.sample(smp0, in.texcoord0, "
                       "gradient2d(_n_ddx, _n_ddy)).rgb), half3(-1.0h));\n";
            } else {
                out += "    half3 surface_normal = fma(half3(2.0h), half3(tex_normal.sample(smp0, in.texcoord0).rgb), half3(-1.0h));\n";
            }
            out += "    half3 normal = quaternion_rotate_unit_h(qh, surface_normal);\n";
            if (need_tangent) {
                out += "    half3 tangent = quaternion_rotate_unit_h(qh, half3(1.0h, 0.0h, 0.0h));\n";
            }
        } else {
            const std::string btex = TexValExpr(lighting.bump_selector.Value());
            switch (lighting.bump_mode) {
            case LightingRegs::LightingBumpMode::NormalMap:
                out += fmt::format("    half3 surface_normal = fma(half3(2.0h), {}.rgb, half3(-1.0h));\n", btex);
                if (lighting.bump_renorm) {
                    out += "    surface_normal.z = sqrt(max(1.0h - fma(surface_normal.x, "
                           "surface_normal.x, surface_normal.y * surface_normal.y), 0.0h));\n";
                }
                out += "    half3 normal = quaternion_rotate_unit_h(qh, surface_normal);\n";
                if (need_tangent) {
                    out += "    half3 tangent = quaternion_rotate_unit_h(qh, half3(1.0h, 0.0h, 0.0h));\n";
                }
                break;
            case LightingRegs::LightingBumpMode::TangentMap:
                out += "    half3 normal = quaternion_rotate_unit_z_h(qh);\n";
                if (need_tangent) {
                    out += fmt::format("    half3 surface_tangent = fma(half3(2.0h), {}.rgb, half3(-1.0h));\n",
                                       btex);
                    out += "    half3 tangent = quaternion_rotate_unit_h(qh, surface_tangent);\n";
                }
                break;
            default:
                out += "    half3 normal = quaternion_rotate_unit_z_h(qh);\n";
                if (need_tangent) {
                    out += "    half3 tangent = quaternion_rotate_unit_h(qh, half3(1.0h, 0.0h, 0.0h));\n";
                }
                break;
            }
        }
        if (lighting_needs_view_norm) {
            out += "    half3 view_norm = half3(in.view * rsqrt(max(dot(in.view, in.view), 1e-12f)));\n";
        }

        const bool shadow_from_const_2d =
            lighting.enable_shadow && shadow2d_const_one && (lighting.shadow_selector.Value() == 0u);
        const bool shadow_const_one = shadow_from_const_2d && !lighting.shadow_invert;
        const bool shadow_const_zero = shadow_from_const_2d && lighting.shadow_invert;
        if (lighting.enable_shadow && !shadow_from_const_2d) {
            const std::string stex = TexValExpr(lighting.shadow_selector.Value());
            out += lighting.shadow_invert
                       ? fmt::format("    half4 shadow = half4(1.0h) - {};\n", stex)
                       : fmt::format("    half4 shadow = {};\n", stex);
        }

        const bool any_nv =
            (any_spot && lighting.lut_sp.type == LightingRegs::LightingLutInput::NV) ||
            (use_d0 && lighting.lut_d0.type == LightingRegs::LightingLutInput::NV) ||
            (use_d1 && lighting.lut_d1.type == LightingRegs::LightingLutInput::NV) ||
            (use_rr && lighting.lut_rr.type == LightingRegs::LightingLutInput::NV) ||
            (use_rg && lighting.lut_rg.type == LightingRegs::LightingLutInput::NV) ||
            (use_rb && lighting.lut_rb.type == LightingRegs::LightingLutInput::NV) ||
            (any_fr && lighting.lut_fr.type == LightingRegs::LightingLutInput::NV);
        if (any_nv) {
            out += "    half nv_dot = dot(normal, view_norm);\n";
        }
        bool all_same_two_sided = true;
        for (u32 li = 1; li < lighting.src_num; ++li) {
            if (lighting.lights[li].two_sided_diffuse != lighting.lights[0].two_sided_diffuse) {
                all_same_two_sided = false;
                break;
            }
        }
        auto can_hoist_nv = [&](bool flag, const auto& lut_cfg) -> bool {
            return lighting.src_num >= 2 && flag &&
                   lut_cfg.type == LightingRegs::LightingLutInput::NV &&
                   (!lut_cfg.abs_input || all_same_two_sided);
        };
        const bool hoist_d0 = can_hoist_nv(use_d0, lighting.lut_d0);
        const bool hoist_d1 = can_hoist_nv(use_d1, lighting.lut_d1);
        const bool hoist_rr = can_hoist_nv(use_rr, lighting.lut_rr);
        const bool hoist_rg = can_hoist_nv(use_rg, lighting.lut_rg);
        const bool hoist_rb = can_hoist_nv(use_rb, lighting.lut_rb);

        auto scale_lut = [](f32 scale, const std::string& expr) -> std::string {
            return (scale == 1.0f) ? expr : fmt::format("({:.6f}h * {})", scale, expr);
        };

        auto get_lut_val = [&](LightingRegs::LightingSampler smp, bool two_sided_diffuse,
                               LightingRegs::LightingLutInput input, bool abs_in) -> std::string {
            const u32 smp_idx = static_cast<u32>(smp);
            if (input == LightingRegs::LightingLutInput::LN && abs_in) {
                return fmt::format("LookupLightingLUTUnsigned(lut_lf, fs, {}, dot_product)",
                                   smp_idx);
            }
            std::string idx;
            switch (input) {
            case LightingRegs::LightingLutInput::NH:
                idx = "nh_dot";
                break;
            case LightingRegs::LightingLutInput::VH:
                idx = "vh_dot";
                break;
            case LightingRegs::LightingLutInput::NV:
                idx = "nv_dot";
                break;
            case LightingRegs::LightingLutInput::LN:
                idx = "ln_dot";
                break;
            case LightingRegs::LightingLutInput::SP:
                idx = "sp_dot";
                break;
            case LightingRegs::LightingLutInput::CP:
                idx = need_tangent ? "cp_dot" : "0.0h";
                break;
            default:
                idx = "0.0h";
                break;
            }
            if (abs_in) {
                idx = two_sided_diffuse ? fmt::format("abs({})", idx)
                                        : fmt::format("max({}, 0.0h)", idx);
                return fmt::format("LookupLightingLUTUnsigned(lut_lf, fs, {}, {})", smp_idx, idx);
            }
            return fmt::format("LookupLightingLUTSigned(lut_lf, fs, {}, {})", smp_idx, idx);
        };

        auto is_half_input = [](LightingRegs::LightingLutInput in_type) noexcept -> bool {
            return in_type == LightingRegs::LightingLutInput::NH ||
                   in_type == LightingRegs::LightingLutInput::VH ||
                   in_type == LightingRegs::LightingLutInput::CP;
        };

        if (lighting.src_num >= 2) {
            const bool ts0 = lighting.lights[0].two_sided_diffuse != 0;
            if (hoist_d0) {
                out += fmt::format(
                    "    half _hoist_d0 = {};\n",
                    scale_lut(lighting.lut_d0.GetScale(),
                              get_lut_val(LightingRegs::LightingSampler::Distribution0, ts0,
                                          lighting.lut_d0.type, lighting.lut_d0.abs_input)));
            }
            if (hoist_d1) {
                out += fmt::format(
                    "    half _hoist_d1 = {};\n",
                    scale_lut(lighting.lut_d1.GetScale(),
                              get_lut_val(LightingRegs::LightingSampler::Distribution1, ts0,
                                          lighting.lut_d1.type, lighting.lut_d1.abs_input)));
            }
            if (hoist_rr) {
                out += fmt::format(
                    "    half _hoist_rr = {};\n",
                    scale_lut(lighting.lut_rr.GetScale(),
                              get_lut_val(LightingRegs::LightingSampler::ReflectRed, ts0,
                                          lighting.lut_rr.type, lighting.lut_rr.abs_input)));
            }
            if (hoist_rg) {
                out += fmt::format(
                    "    half _hoist_rg = {};\n",
                    scale_lut(lighting.lut_rg.GetScale(),
                              get_lut_val(LightingRegs::LightingSampler::ReflectGreen, ts0,
                                          lighting.lut_rg.type, lighting.lut_rg.abs_input)));
            }
            if (hoist_rb) {
                out += fmt::format(
                    "    half _hoist_rb = {};\n",
                    scale_lut(lighting.lut_rb.GetScale(),
                              get_lut_val(LightingRegs::LightingSampler::ReflectBlue, ts0,
                                          lighting.lut_rb.type, lighting.lut_rb.abs_input)));
            }
        }

        for (u32 li = 0; li < lighting.src_num; ++li) {
            const auto& lc = lighting.lights[li];
            const std::string lsrc = fmt::format("fs.light_src[{}]", lc.num.Value());

            const bool use_spot = lc.spot_atten_enable && sup_spot;
            const bool use_fr = (li == lighting.src_num - 1) && any_fr;

            auto light_uses_input = [&](LightingRegs::LightingLutInput in_type) noexcept -> bool {
                return (use_spot && lighting.lut_sp.type == in_type) ||
                       (use_d0 && lighting.lut_d0.type == in_type) ||
                       (use_d1 && lighting.lut_d1.type == in_type) ||
                       (use_rr && lighting.lut_rr.type == in_type) ||
                       (use_rg && lighting.lut_rg.type == in_type) ||
                       (use_rb && lighting.lut_rb.type == in_type) ||
                       (use_fr && lighting.lut_fr.type == in_type);
            };

            const bool need_cp_dot =
                need_tangent && light_uses_input(LightingRegs::LightingLutInput::CP);
            const bool need_nh_dot =
                need_cp_dot || light_uses_input(LightingRegs::LightingLutInput::NH);
            const bool need_vh_dot = light_uses_input(LightingRegs::LightingLutInput::VH);
            const bool need_sp_dot = light_uses_input(LightingRegs::LightingLutInput::SP);
            const bool needs_half_norm = need_nh_dot || need_vh_dot || need_cp_dot;
            const bool needs_geo =
                uses_secondary_frag && (lc.geometric_factor_0 || lc.geometric_factor_1);
            const bool spot_needs_half = use_spot && is_half_input(lighting.lut_sp.type);
            const bool fr_needs_half = use_fr && is_half_input(lighting.lut_fr.type);
            const bool has_atten = lc.dist_atten_enable || use_spot;
            const bool has_early_atten = lc.dist_atten_enable || (use_spot && !spot_needs_half);
            // When attenuation evaluates to 0, diffuse + ambient + specular contributions for this
            // light are mathematically 0. Skip half_vector/half_norm and all specular LUT loads.
            const bool gate_on_atten = has_early_atten && !fr_needs_half;
            const bool spec_uses_lut = use_d0 || use_d1 || use_rr || use_rg || use_rb;
            // When clamp_highlights is enabled, sign(dot_product) == 0 for back-facing surfaces
            // (dot_product == 0), so skipping specular LUT loads & half_norm is mathematically exact.
            const bool gate_spec_on_dot =
                uses_secondary_frag && lighting.clamp_highlights && (spec_uses_lut || needs_geo) &&
                !spot_needs_half && !fr_needs_half;

            auto emit_half_vectors = [&](const char* ind) {
                if (needs_half_norm || needs_geo) {
                    out += fmt::format("{}half3 half_vector = view_norm + light_vector;\n", ind);
                }
                if (needs_half_norm) {
                    out += fmt::format(
                        "{0}half _hv_len_sq = dot(half_vector, half_vector);\n"
                        "{0}half3 half_norm = half_vector * rsqrt(max(_hv_len_sq, 1e-4h));\n",
                        ind);
                }
                if (need_nh_dot) {
                    out += fmt::format("{}half nh_dot = dot(normal, half_norm);\n", ind);
                }
                if (need_vh_dot) {
                    out += fmt::format("{}half vh_dot = dot(view_norm, half_norm);\n", ind);
                }
                if (need_cp_dot) {
                    out += fmt::format("{}half cp_dot = dot(half_norm - normal * nh_dot, tangent);\n",
                                       ind);
                }
            };

            const bool fr_needs_light =
                use_fr && (lighting.lut_fr.type != LightingRegs::LightingLutInput::NV);
            const bool defer_light_vec = lc.dist_atten_enable && gate_on_atten && !fr_needs_light;
            const bool spot_after_dist = defer_light_vec && use_spot && !spot_needs_half;

            out += "    {\n";
            if (defer_light_vec) {
                out += lc.directional
                           ? fmt::format("        float3 lv_f = {}.position.xyz;\n", lsrc)
                           : fmt::format("        float3 lv_f = {}.position.xyz + in.view;\n", lsrc);
                out += "        float lv_len_sq = dot(lv_f, lv_f);\n"
                       "        float lv_inv_len = rsqrt(max(lv_len_sq, 1e-12f));\n"
                       "        float light_distance = lv_len_sq * lv_inv_len;\n";
                const auto dsmp =
                    static_cast<u32>(LightingRegs::DistanceAttenuationSampler(lc.num));
                out += fmt::format(
                    "        half _atten = LookupLightingLUTUnsigned(lut_lf, fs, {}, "
                    "half(saturate(fma({}.dist_atten_scale, light_distance, {}.dist_atten_bias))));\n",
                    dsmp, lsrc, lsrc);
                out += "        if (_atten != 0.0h) {\n";
                out += "            half3 light_vector = half3(lv_f * lv_inv_len);\n";
                if (need_sp_dot) {
                    out += fmt::format(
                        "            half sp_dot = dot(light_vector, {}.spot_direction.xyz);\n",
                        lsrc);
                }
                if (spot_after_dist) {
                    const bool spot_needs_ln =
                        (lighting.lut_sp.type == LightingRegs::LightingLutInput::LN);
                    if (spot_needs_ln) {
                        out += "            half ln_dot = dot(light_vector, normal);\n";
                        out += lc.two_sided_diffuse
                                   ? "            half dot_product = abs(ln_dot);\n"
                                   : "            half dot_product = max(ln_dot, 0.0h);\n";
                    }
                    const std::string spot_expr = scale_lut(
                        lighting.lut_sp.GetScale(),
                        get_lut_val(LightingRegs::SpotlightAttenuationSampler(lc.num),
                                    lc.two_sided_diffuse != 0, lighting.lut_sp.type,
                                    lighting.lut_sp.abs_input));
                    out += fmt::format("            _atten *= {};\n", spot_expr);
                    out += "            if (_atten != 0.0h) {\n";
                    if (!spot_needs_ln) {
                        out += "                half ln_dot = dot(light_vector, normal);\n";
                        out += lc.two_sided_diffuse
                                   ? "                half dot_product = abs(ln_dot);\n"
                                   : "                half dot_product = max(ln_dot, 0.0h);\n";
                    }
                    if (!gate_spec_on_dot) {
                        emit_half_vectors("                ");
                    }
                } else {
                    out += "            half ln_dot = dot(light_vector, normal);\n";
                    out += lc.two_sided_diffuse
                               ? "            half dot_product = abs(ln_dot);\n"
                               : "            half dot_product = max(ln_dot, 0.0h);\n";
                    if (!gate_spec_on_dot) {
                        emit_half_vectors("            ");
                    }
                    if (use_spot && spot_needs_half) {
                        const std::string spot_expr = scale_lut(
                            lighting.lut_sp.GetScale(),
                            get_lut_val(LightingRegs::SpotlightAttenuationSampler(lc.num),
                                        lc.two_sided_diffuse != 0, lighting.lut_sp.type,
                                        lighting.lut_sp.abs_input));
                        out += fmt::format("            _atten *= {};\n", spot_expr);
                    }
                }
            } else {
                // Directional lights without distance attenuation are pre-normalized on CPU in
                // RasterizerAccelerated::SyncDrawUniforms, saving per-fragment normalize() ALU!
                if (lc.directional && !lc.dist_atten_enable) {
                    out += fmt::format("        half3 light_vector = half3({}.position.xyz);\n", lsrc);
                } else {
                    out += lc.directional
                               ? fmt::format("        float3 lv_f = {}.position.xyz;\n", lsrc)
                               : fmt::format("        float3 lv_f = {}.position.xyz + in.view;\n", lsrc);
                    if (lc.dist_atten_enable) {
                        out += "        float lv_len_sq = dot(lv_f, lv_f);\n"
                               "        float lv_inv_len = rsqrt(max(lv_len_sq, 1e-12f));\n"
                               "        float light_distance = lv_len_sq * lv_inv_len;\n"
                               "        half3 light_vector = half3(lv_f * lv_inv_len);\n";
                    } else {
                        out += "        half3 light_vector = half3(lv_f * rsqrt(max(dot(lv_f, lv_f), 1e-12f)));\n";
                    }
                }

                if (need_sp_dot) {
                    out += fmt::format("        half sp_dot = dot(light_vector, {}.spot_direction.xyz);\n",
                                       lsrc);
                }
                out += "        half ln_dot = dot(light_vector, normal);\n";
                out += lc.two_sided_diffuse
                           ? "        half dot_product = abs(ln_dot);\n"
                           : "        half dot_product = max(ln_dot, 0.0h);\n";

                if (!gate_on_atten && !gate_spec_on_dot) {
                    emit_half_vectors("        ");
                }

                if (has_atten) {
                    std::string dist_expr;
                    if (lc.dist_atten_enable) {
                        const auto dsmp =
                            static_cast<u32>(LightingRegs::DistanceAttenuationSampler(lc.num));
                        dist_expr = fmt::format(
                            "LookupLightingLUTUnsigned(lut_lf, fs, {}, half(saturate(fma({}.dist_atten_scale, "
                            "light_distance, {}.dist_atten_bias))))",
                            dsmp, lsrc, lsrc);
                    }
                    std::string spot_expr;
                    if (use_spot) {
                        spot_expr = scale_lut(
                            lighting.lut_sp.GetScale(),
                            get_lut_val(LightingRegs::SpotlightAttenuationSampler(lc.num),
                                        lc.two_sided_diffuse != 0, lighting.lut_sp.type,
                                        lighting.lut_sp.abs_input));
                    }
                    if (lc.dist_atten_enable && use_spot && !spot_needs_half) {
                        out += fmt::format("        half _atten = {};\n", dist_expr);
                        out += fmt::format("        if (_atten != 0.0h) {{ _atten *= {}; }}\n", spot_expr);
                    } else if (lc.dist_atten_enable && use_spot) {
                        // spot_needs_half: half_vector is computed below if gate_on_atten is true
                        out += fmt::format("        half _atten = {};\n", dist_expr);
                    } else if (lc.dist_atten_enable) {
                        out += fmt::format("        half _atten = {};\n", dist_expr);
                    } else {
                        out += fmt::format("        half _atten = {};\n", spot_expr);
                    }
                }

                if (gate_on_atten) {
                    out += "        if (_atten != 0.0h) {\n";
                    if (!gate_spec_on_dot) {
                        emit_half_vectors("            ");
                    }
                    if (lc.dist_atten_enable && use_spot && spot_needs_half) {
                        const std::string spot_expr = scale_lut(
                            lighting.lut_sp.GetScale(),
                            get_lut_val(LightingRegs::SpotlightAttenuationSampler(lc.num),
                                        lc.two_sided_diffuse != 0, lighting.lut_sp.type,
                                        lighting.lut_sp.abs_input));
                        out += fmt::format("            _atten *= {};\n", spot_expr);
                    }
                } else if (lc.dist_atten_enable && use_spot && spot_needs_half) {
                    const std::string spot_expr = scale_lut(
                        lighting.lut_sp.GetScale(),
                        get_lut_val(LightingRegs::SpotlightAttenuationSampler(lc.num),
                                    lc.two_sided_diffuse != 0, lighting.lut_sp.type,
                                    lighting.lut_sp.abs_input));
                    out += fmt::format("        _atten *= {};\n", spot_expr);
                }
            }

            const char* ind =
                spot_after_dist ? "                " : (gate_on_atten ? "            " : "        ");

            if (uses_primary_frag) {
                const bool apply_sh_prim = lighting.enable_shadow && lighting.shadow_primary &&
                                           lc.shadow_enable && !shadow_const_one;
                if (shadow_const_zero && lighting.shadow_primary && lc.shadow_enable) {
                    if (has_atten) {
                        out += fmt::format(
                            "{0}diffuse_sum.rgb = fma({1}.ambient.xyz, half3(_atten), "
                            "diffuse_sum.rgb);\n",
                            ind, lsrc);
                    } else {
                        out += fmt::format("{0}diffuse_sum.rgb += {1}.ambient.xyz;\n", ind,
                                           lsrc);
                    }
                } else {
                    const char* sp = apply_sh_prim ? " * shadow.rgb" : "";
                    if (has_atten) {
                        out += fmt::format(
                            "{0}diffuse_sum.rgb = fma(fma({1}.diffuse.xyz, "
                            "half3(dot_product){2}, {1}.ambient.xyz), half3(_atten), "
                            "diffuse_sum.rgb);\n",
                            ind, lsrc, sp);
                    } else {
                        out += fmt::format(
                            "{0}diffuse_sum.rgb += fma({1}.diffuse.xyz, "
                            "half3(dot_product){2}, {1}.ambient.xyz);\n",
                            ind, lsrc, sp);
                    }
                }
            }

            const bool spec_shadow_zeroed =
                shadow_const_zero && lighting.shadow_secondary && lc.shadow_enable;
            if (uses_secondary_frag && !spec_shadow_zeroed) {
                if (gate_spec_on_dot) {
                    out += fmt::format("{}if (dot_product > 0.0h) {{\n", ind);
                }
                const std::string sind = gate_spec_on_dot ? (std::string(ind) + "    ") : std::string(ind);
                if (gate_spec_on_dot) {
                    emit_half_vectors(sind.c_str());
                }
                if (needs_geo) {
                    out += fmt::format(
                        "{0}half geo_factor = {1};\n"
                        "{0}geo_factor = (geo_factor == 0.0h) ? 0.0h : min(dot_product / "
                        "geo_factor, 1.0h);\n",
                        sind, needs_half_norm ? "_hv_len_sq" : "dot(half_vector, half_vector)");
                }
                std::string d0 = "1.0h";
                if (use_d0) {
                    d0 = hoist_d0 ? "_hoist_d0"
                                  : scale_lut(
                                        lighting.lut_d0.GetScale(),
                                        get_lut_val(LightingRegs::LightingSampler::Distribution0,
                                                    lc.two_sided_diffuse != 0, lighting.lut_d0.type,
                                                    lighting.lut_d0.abs_input));
                }
                if (lc.geometric_factor_0) {
                    d0 = (d0 == "1.0h") ? "geo_factor" : fmt::format("({} * geo_factor)", d0);
                }

                std::string d1 = "1.0h";
                if (use_d1) {
                    d1 = hoist_d1 ? "_hoist_d1"
                                  : scale_lut(
                                        lighting.lut_d1.GetScale(),
                                        get_lut_val(LightingRegs::LightingSampler::Distribution1,
                                                    lc.two_sided_diffuse != 0, lighting.lut_d1.type,
                                                    lighting.lut_d1.abs_input));
                }
                if (lc.geometric_factor_1) {
                    d1 = (d1 == "1.0h") ? "geo_factor" : fmt::format("({} * geo_factor)", d1);
                }

                std::string refl_expr = "half3(1.0h)";
                if (use_rr || use_rg || use_rb) {
                    std::string rr_var = "_rr";
                    if (use_rr && hoist_rr) {
                        rr_var = "_hoist_rr";
                    } else {
                        std::string rr = "1.0h";
                        if (use_rr) {
                            rr = scale_lut(
                                lighting.lut_rr.GetScale(),
                                get_lut_val(LightingRegs::LightingSampler::ReflectRed,
                                            lc.two_sided_diffuse != 0, lighting.lut_rr.type,
                                            lighting.lut_rr.abs_input));
                        }
                        out += fmt::format("{}half _rr = {};\n", sind, rr);
                    }
                    std::string rg = rr_var;
                    if (use_rg) {
                        if (hoist_rg) {
                            rg = "_hoist_rg";
                        } else {
                            out += fmt::format(
                                "{}half _rg = {};\n", sind,
                                scale_lut(lighting.lut_rg.GetScale(),
                                          get_lut_val(LightingRegs::LightingSampler::ReflectGreen,
                                                      lc.two_sided_diffuse != 0,
                                                      lighting.lut_rg.type,
                                                      lighting.lut_rg.abs_input)));
                            rg = "_rg";
                        }
                    }
                    std::string rb = rr_var;
                    if (use_rb) {
                        if (hoist_rb) {
                            rb = "_hoist_rb";
                        } else {
                            out += fmt::format(
                                "{}half _rb = {};\n", sind,
                                scale_lut(lighting.lut_rb.GetScale(),
                                          get_lut_val(LightingRegs::LightingSampler::ReflectBlue,
                                                      lc.two_sided_diffuse != 0,
                                                      lighting.lut_rb.type,
                                                      lighting.lut_rb.abs_input)));
                            rb = "_rb";
                        }
                    }
                    refl_expr = fmt::format("half3({}, {}, {})", rr_var, rg, rb);
                }

                out += fmt::format(
                    "{0}half3 _spec = ({1}) * {2}.specular_0.xyz + "
                    "(({3}) * {4}) * {2}.specular_1.xyz;\n",
                    sind, d0, lsrc, d1, refl_expr);

                std::string spec_mul;
                if (lighting.clamp_highlights && !gate_spec_on_dot) {
                    spec_mul = "sign(dot_product)";
                }
                if (has_atten) {
                    spec_mul = spec_mul.empty() ? "_atten" : fmt::format("({} * _atten)", spec_mul);
                }
                if (lighting.enable_shadow && lighting.shadow_secondary && lc.shadow_enable &&
                    !shadow_const_one) {
                    if (spec_mul.empty()) {
                        out += fmt::format(
                            "{}specular_sum.rgb = fma(_spec, shadow.rgb, specular_sum.rgb);\n",
                            sind);
                    } else {
                        out += fmt::format(
                            "{}specular_sum.rgb = fma(_spec * half3({}), shadow.rgb, "
                            "specular_sum.rgb);\n",
                            sind, spec_mul);
                    }
                } else if (!spec_mul.empty()) {
                    out += fmt::format(
                        "{}specular_sum.rgb = fma(_spec, half3({}), specular_sum.rgb);\n", sind,
                        spec_mul);
                } else {
                    out += fmt::format("{}specular_sum.rgb += _spec;\n", sind);
                }
                if (gate_spec_on_dot) {
                    out += fmt::format("{}}}\n", ind);
                }
            }

            if (spot_after_dist) {
                out += "            }\n";
            }
            if (gate_on_atten) {
                out += "        }\n";
            }

            if (use_fr) {
                out += fmt::format(
                    "        half _fr = {};\n",
                    scale_lut(lighting.lut_fr.GetScale(),
                              get_lut_val(LightingRegs::LightingSampler::Fresnel,
                                          lc.two_sided_diffuse != 0, lighting.lut_fr.type,
                                          lighting.lut_fr.abs_input)));
                if (uses_primary_frag && lighting.enable_primary_alpha) {
                    out += "        diffuse_sum.a = _fr;\n";
                }
                if (uses_secondary_frag && lighting.enable_secondary_alpha) {
                    out += "        specular_sum.a = _fr;\n";
                }
            }

            out += "    }\n";
        }

        if (lighting.enable_shadow && lighting.shadow_alpha && !shadow_const_one) {
            if (shadow_const_zero) {
                if (uses_primary_frag && lighting.enable_primary_alpha) {
                    out += "    diffuse_sum.a = 0.0h;\n";
                }
                if (uses_secondary_frag && lighting.enable_secondary_alpha) {
                    out += "    specular_sum.a = 0.0h;\n";
                }
            } else {
                if (uses_primary_frag && lighting.enable_primary_alpha) {
                    out += "    diffuse_sum.a *= shadow.a;\n";
                }
                if (uses_secondary_frag && lighting.enable_secondary_alpha) {
                    out += "    specular_sum.a *= shadow.a;\n";
                }
            }
        }

        if (uses_primary_frag) {
            out += "    diffuse_sum.rgb += fs.lighting_global_ambient.xyz;\n"
                   "    primary_fragment_color = saturate(diffuse_sum);\n";
        }
        if (uses_secondary_frag) {
            out += "    secondary_fragment_color = saturate(specular_sum);\n";
        }
    }

    static bool IsExactByteSource(TexturingRegs::TevStageConfig::Source src,
                                  TexturingRegs::TevStageConfig::Source src3, u32 tev_idx) noexcept {
        using Src = TexturingRegs::TevStageConfig::Source;
        const Src eff = (tev_idx == 0 && src == Src::Previous) ? src3 : src;
        switch (eff) {
        case Src::PrimaryColor:
        case Src::Constant:
        case Src::Previous:
        case Src::PreviousBuffer:
            return true;
        default:
            return false;
        }
    }

    std::string GetSource(TexturingRegs::TevStageConfig::Source source, u32 tev_idx) const {
        using Src = TexturingRegs::TevStageConfig::Source;
        switch (source) {
        case Src::PrimaryColor: return "rounded_primary_color";
        case Src::PrimaryFragmentColor:
            return emit_lighting ? "primary_fragment_color" : "half4(0.0h)";
        case Src::SecondaryFragmentColor:
            return emit_lighting ? "secondary_fragment_color" : "half4(0.0h)";
        case Src::Texture0: return TexValExpr(0);
        case Src::Texture1: return TexValExpr(1);
        case Src::Texture2: return TexValExpr(2);
        case Src::Texture3: return TexValExpr(3);
        case Src::PreviousBuffer: return "combiner_buffer";
        case Src::Constant: return fmt::format("fs.const_color[{}]", tev_idx);
        case Src::Previous: return "combiner_output";
        default: return "half4(0.0h)";
        }
    }

    void AppendColorModifier(TexturingRegs::TevStageConfig::ColorModifier mod,
                             TexturingRegs::TevStageConfig::Source src, u32 tev_idx) {
        using Src = TexturingRegs::TevStageConfig::Source;
        using Mod = TexturingRegs::TevStageConfig::ColorModifier;
        const TexturingRegs::TevStageConfig st = config.texture.tev_stages[tev_idx];
        const bool force3 = (tev_idx == 0 && src == Src::Previous);
        const Src eff = force3 ? st.color_source3.Value() : src;
        if (ColorModReadsAlpha(mod)) {
            if (const auto c = ConstantLightingAlpha(eff)) {
                const f32 v = (mod == Mod::OneMinusSourceAlpha) ? (1.0f - *c) : *c;
                out += (v == 0.0f) ? "half3(0.0h)" : "half3(1.0h)";
                return;
            }
            if (alpha_is_early_compatible) {
                if (eff == Src::Previous) {
                    if (tev_idx == 0) {
                        out += (mod == Mod::OneMinusSourceAlpha) ? "half3(1.0h)" : "half3(0.0h)";
                    } else {
                        out += (mod == Mod::OneMinusSourceAlpha)
                                   ? fmt::format("half3(1.0h - _ea_prev_{})", tev_idx - 1u)
                                   : fmt::format("half3(_ea_prev_{})", tev_idx - 1u);
                    }
                    return;
                }
                if (eff == Src::PreviousBuffer) {
                    out += (mod == Mod::OneMinusSourceAlpha)
                               ? fmt::format("half3(1.0h - _ea_buf_{})", tev_idx)
                               : fmt::format("half3(_ea_buf_{})", tev_idx);
                    return;
                }
            }
        }
        const std::string s = GetSource(eff, tev_idx);
        switch (mod) {
        case Mod::SourceColor: out += fmt::format("{}.rgb", s); break;
        case Mod::OneMinusSourceColor: out += fmt::format("(1.0h - {}.rgb)", s); break;
        case Mod::SourceAlpha: out += fmt::format("{}.aaa", s); break;
        case Mod::OneMinusSourceAlpha: out += fmt::format("(1.0h - {}.aaa)", s); break;
        case Mod::SourceRed: out += fmt::format("{}.rrr", s); break;
        case Mod::OneMinusSourceRed: out += fmt::format("(1.0h - {}.rrr)", s); break;
        case Mod::SourceGreen: out += fmt::format("{}.ggg", s); break;
        case Mod::OneMinusSourceGreen: out += fmt::format("(1.0h - {}.ggg)", s); break;
        case Mod::SourceBlue: out += fmt::format("{}.bbb", s); break;
        case Mod::OneMinusSourceBlue: out += fmt::format("(1.0h - {}.bbb)", s); break;
        default: out += "half3(0.0h)"; break;
        }
    }

    void AppendAlphaModifier(TexturingRegs::TevStageConfig::AlphaModifier mod,
                             TexturingRegs::TevStageConfig::Source src, u32 tev_idx,
                             bool early_alpha_pass, bool use_fp32) {
        using Src = TexturingRegs::TevStageConfig::Source;
        using Mod = TexturingRegs::TevStageConfig::AlphaModifier;
        const TexturingRegs::TevStageConfig st = config.texture.tev_stages[tev_idx];
        const bool force3 = (tev_idx == 0 && src == Src::Previous);
        const Src eff = force3 ? st.alpha_source3.Value() : src;
        const char* one = use_fp32 ? "1.0f" : "1.0h";
        const char* zero = use_fp32 ? "0.0f" : "0.0h";

        if (!AlphaModReadsRGB(mod)) {
            if (const auto c = ConstantLightingAlpha(eff)) {
                const f32 v = (mod == Mod::OneMinusSourceAlpha) ? (1.0f - *c) : *c;
                out += (v == 0.0f) ? zero : one;
                return;
            }
        }
        if (early_alpha_pass) {
            if (eff == Src::Previous) {
                out += (mod == Mod::OneMinusSourceAlpha)
                           ? fmt::format("({} - early_alpha_out)", one)
                           : std::string("early_alpha_out");
                return;
            }
            if (eff == Src::PreviousBuffer) {
                out += (mod == Mod::OneMinusSourceAlpha)
                           ? fmt::format("({} - early_alpha_buf)", one)
                           : std::string("early_alpha_buf");
                return;
            }
        } else if (use_fp32) {
            if (eff == Src::Previous && !AlphaModReadsRGB(mod)) {
                out += (mod == Mod::OneMinusSourceAlpha)
                           ? "(1.0f - combiner_output_a_f)"
                           : "combiner_output_a_f";
                return;
            }
            if (eff == Src::PreviousBuffer && !AlphaModReadsRGB(mod)) {
                out += (mod == Mod::OneMinusSourceAlpha)
                           ? "(1.0f - combiner_buffer_a_f)"
                           : "combiner_buffer_a_f";
                return;
            }
        }

        const std::string s = GetSource(eff, tev_idx);
        auto wrap = [&](std::string_view expr) -> std::string {
            return use_fp32 ? fmt::format("float({})", expr) : std::string(expr);
        };
        switch (mod) {
        case Mod::SourceAlpha: out += wrap(fmt::format("{}.a", s)); break;
        case Mod::OneMinusSourceAlpha: out += fmt::format("({} - {})", one, wrap(fmt::format("{}.a", s))); break;
        case Mod::SourceRed: out += wrap(fmt::format("{}.r", s)); break;
        case Mod::OneMinusSourceRed: out += fmt::format("({} - {})", one, wrap(fmt::format("{}.r", s))); break;
        case Mod::SourceGreen: out += wrap(fmt::format("{}.g", s)); break;
        case Mod::OneMinusSourceGreen: out += fmt::format("({} - {})", one, wrap(fmt::format("{}.g", s))); break;
        case Mod::SourceBlue: out += wrap(fmt::format("{}.b", s)); break;
        case Mod::OneMinusSourceBlue: out += fmt::format("({} - {})", one, wrap(fmt::format("{}.b", s))); break;
        default: out += zero; break;
        }
    }

    void AppendColorCombiner(TexturingRegs::TevStageConfig::Operation op) {
        using Op = TexturingRegs::TevStageConfig::Operation;
        switch (op) {
        case Op::Replace: out += "_c1"; break;
        case Op::Modulate: out += "(_c1 * _c2)"; break;
        case Op::Add: out += "min(_c1 + _c2, half3(1.0h))"; break;
        case Op::AddSigned: out += "saturate(_c1 + _c2 - half3(0.5h))"; break;
        case Op::Lerp: out += "mix(_c2, _c1, _c3)"; break;
        case Op::Subtract: out += "max(_c1 - _c2, half3(0.0h))"; break;
        case Op::MultiplyThenAdd: out += "min(fma(_c1, _c2, _c3), half3(1.0h))"; break;
        case Op::AddThenMultiply: out += "(min(_c1 + _c2, half3(1.0h)) * _c3)"; break;
        case Op::Dot3_RGB:
        case Op::Dot3_RGBA:
            out += "half3(saturate(dot(_c1 - 0.5h, _c2 - 0.5h) * 4.0h))";
            break;
        default: out += "half3(0.0h)"; break;
        }
    }

    void AppendAlphaCombiner(TexturingRegs::TevStageConfig::Operation op, bool use_fp32) {
        using Op = TexturingRegs::TevStageConfig::Operation;
        const char* one = use_fp32 ? "1.0f" : "1.0h";
        const char* half_v = use_fp32 ? "0.5f" : "0.5h";
        const char* zero = use_fp32 ? "0.0f" : "0.0h";
        switch (op) {
        case Op::Replace: out += "_a1"; break;
        case Op::Modulate: out += "(_a1 * _a2)"; break;
        case Op::Add: out += fmt::format("min(_a1 + _a2, {})", one); break;
        case Op::AddSigned: out += fmt::format("saturate(_a1 + _a2 - {})", half_v); break;
        case Op::Lerp: out += "mix(_a2, _a1, _a3)"; break;
        case Op::Subtract: out += fmt::format("max(_a1 - _a2, {})", zero); break;
        case Op::MultiplyThenAdd: out += fmt::format("min(fma(_a1, _a2, _a3), {})", one); break;
        case Op::AddThenMultiply: out += fmt::format("(min(_a1 + _a2, {}) * _a3)", one); break;
        default: out += zero; break;
        }
    }

    void WriteEarlyAlphaChainAndTest() {
        const bool fp32 = strict_alpha_fp32;
        const char* ty = fp32 ? "float" : "half";
        const char* sfx = fp32 ? "f" : "h";
        const char* br = fp32 ? "byteround_f" : "byteround_h";

        out += fmt::format("    {} early_alpha_out = 0.0{};\n", ty, sfx);
        if (uses_combiner_buffer) {
            out += fp32
                       ? "    float early_alpha_buf = 0.0f;\n"
                         "    float early_alpha_next_buf = fs.tev_combiner_buffer_color_a_f;\n"
                       : "    half early_alpha_buf = 0.0h;\n"
                         "    half early_alpha_next_buf = fs.tev_combiner_buffer_color.a;\n";
        }
        for (u32 i = 0; i < config.texture.tev_stages.size(); ++i) {
            if ((early_buf_a_mask & static_cast<u8>(1u << i)) != 0) {
                out += uses_combiner_buffer
                           ? fmt::format("    half _ea_buf_{} = half(early_alpha_buf);\n", i)
                           : fmt::format("    half _ea_buf_{} = 0.0h;\n", i);
            }
            const TexturingRegs::TevStageConfig stage = config.texture.tev_stages[i];
            if (!IsPassThroughAlphaStage(stage, i)) {
                const u32 n = TevOpOperandCount(stage.alpha_op);
                out += fmt::format("    {{\n        {} _a1 = ", ty);
                AppendAlphaModifier(stage.alpha_modifier1, stage.alpha_source1, i, true, fp32);
                out += ";\n";
                if (n >= 2) {
                    out += fmt::format("        {} _a2 = ", ty);
                    AppendAlphaModifier(stage.alpha_modifier2, stage.alpha_source2, i, true, fp32);
                    out += ";\n";
                }
                if (n >= 3) {
                    out += fmt::format("        {} _a3 = ", ty);
                    AppendAlphaModifier(stage.alpha_modifier3, stage.alpha_source3, i, true, fp32);
                    out += ";\n";
                }
                const bool skip_round =
                    (stage.alpha_op == TexturingRegs::TevStageConfig::Operation::Replace &&
                     IsExactByteSource(stage.alpha_source1, stage.alpha_source3, i));
                if (skip_round) {
                    out += fmt::format("        {} _ao = ", ty);
                    AppendAlphaCombiner(stage.alpha_op, fp32);
                    out += ";\n";
                } else {
                    out += fmt::format("        {} _ao = {}(", ty, br);
                    AppendAlphaCombiner(stage.alpha_op, fp32);
                    out += ");\n";
                }
                const f32 amul = static_cast<f32>(stage.GetAlphaMultiplier());
                if (amul == 1.0f) {
                    out += "        early_alpha_out = saturate(_ao);\n    }\n";
                } else {
                    out += fmt::format("        early_alpha_out = saturate(_ao * {:.1f}{});\n    }}\n",
                                       amul, sfx);
                }
            }
            if ((early_prev_a_mask & static_cast<u8>(1u << i)) != 0) {
                out += fmt::format("    half _ea_prev_{} = half(early_alpha_out);\n", i);
            }
            if (uses_combiner_buffer) {
                out += "    early_alpha_buf = early_alpha_next_buf;\n";
                if (config.TevStageUpdatesCombinerBufferAlpha(i)) {
                    out += "    early_alpha_next_buf = early_alpha_out;\n";
                }
            }
        }
        WriteAlphaTest("early_alpha_out");
    }

    void WriteTevStage(u32 index, bool skip_alpha) {
        const TexturingRegs::TevStageConfig stage = config.texture.tev_stages[index];
        const bool skip_color = IsPassThroughColorStage(stage, index);
        const bool do_alpha = !skip_alpha && !IsPassThroughAlphaStage(stage, index);
        const bool fp32 = strict_alpha_fp32;
        const char* ty = fp32 ? "float" : "half";
        const char* sfx = fp32 ? "f" : "h";
        const char* br = fp32 ? "byteround_f" : "byteround_h";

        if (!skip_color || do_alpha) {
            const bool is_dot3_rgba =
                !skip_color &&
                (stage.color_op == TexturingRegs::TevStageConfig::Operation::Dot3_RGBA);
            out += "    {\n";
            if (!skip_color) {
                const u32 cn = TevOpOperandCount(stage.color_op);
                out += "        half3 _c1 = ";
                AppendColorModifier(stage.color_modifier1, stage.color_source1, index);
                out += ";\n";
                if (cn >= 2) {
                    out += "        half3 _c2 = ";
                    AppendColorModifier(stage.color_modifier2, stage.color_source2, index);
                    out += ";\n";
                }
                if (cn >= 3) {
                    out += "        half3 _c3 = ";
                    AppendColorModifier(stage.color_modifier3, stage.color_source3, index);
                    out += ";\n";
                }
                const bool skip_color_round =
                    (skip_last_color_byteround && static_cast<int>(index) == last_color_stage) ||
                    (stage.color_op == TexturingRegs::TevStageConfig::Operation::Replace &&
                     IsExactByteSource(stage.color_source1, stage.color_source3, index));
                if (skip_color_round) {
                    out += "        half3 _co = ";
                    AppendColorCombiner(stage.color_op);
                    out += ";\n";
                } else {
                    out += "        half3 _co = byteround_h(";
                    AppendColorCombiner(stage.color_op);
                    out += ");\n";
                }
                const f32 cmul = static_cast<f32>(stage.GetColorMultiplier());
                if (cmul == 1.0f) {
                    out += "        half3 _new_rgb = saturate(_co);\n";
                } else {
                    out += fmt::format("        half3 _new_rgb = saturate(_co * {:.1f}h);\n", cmul);
                }
            }

            // Evaluate alpha BEFORE committing _new_rgb to combiner_output.rgb so alpha modifiers
            // reading Previous.{r,g,b} observe stage (index - 1), matching PICA200 hardware.
            if (do_alpha && !is_dot3_rgba) {
                const u32 an = TevOpOperandCount(stage.alpha_op);
                out += fmt::format("        {} _a1 = ", ty);
                AppendAlphaModifier(stage.alpha_modifier1, stage.alpha_source1, index, false, fp32);
                out += ";\n";
                if (an >= 2) {
                    out += fmt::format("        {} _a2 = ", ty);
                    AppendAlphaModifier(stage.alpha_modifier2, stage.alpha_source2, index, false,
                                        fp32);
                    out += ";\n";
                }
                if (an >= 3) {
                    out += fmt::format("        {} _a3 = ", ty);
                    AppendAlphaModifier(stage.alpha_modifier3, stage.alpha_source3, index, false,
                                        fp32);
                    out += ";\n";
                }
                const bool skip_alpha_round =
                    (skip_last_alpha_byteround && static_cast<int>(index) == last_alpha_stage) ||
                    (stage.alpha_op == TexturingRegs::TevStageConfig::Operation::Replace &&
                     IsExactByteSource(stage.alpha_source1, stage.alpha_source3, index));
                if (skip_alpha_round) {
                    out += fmt::format("        {} _ao = ", ty);
                    AppendAlphaCombiner(stage.alpha_op, fp32);
                    out += ";\n";
                } else {
                    out += fmt::format("        {} _ao = {}(", ty, br);
                    AppendAlphaCombiner(stage.alpha_op, fp32);
                    out += ");\n";
                }
                const f32 amul = static_cast<f32>(stage.GetAlphaMultiplier());
                if (amul == 1.0f) {
                    out += fmt::format("        {} _new_a = saturate(_ao);\n", ty);
                } else {
                    out += fmt::format("        {} _new_a = saturate(_ao * {:.1f}{});\n", ty, amul,
                                       sfx);
                }
            }

            if (!skip_color) {
                out += "        combiner_output.rgb = _new_rgb;\n";
                if (!skip_alpha && is_dot3_rgba) {
                    const f32 amul = static_cast<f32>(stage.GetAlphaMultiplier());
                    if (amul == 1.0f) {
                        out += "        combiner_output.a = saturate(_co.r);\n";
                    } else {
                        out += fmt::format(
                            "        combiner_output.a = saturate(_co.r * {:.1f}h);\n", amul);
                    }
                    if (fp32) {
                        out += "        combiner_output_a_f = float(combiner_output.a);\n";
                    }
                }
            }
            if (do_alpha && !is_dot3_rgba) {
                if (fp32) {
                    out += "        combiner_output_a_f = _new_a;\n"
                           "        combiner_output.a = half(_new_a);\n";
                } else {
                    out += "        combiner_output.a = _new_a;\n";
                }
            }
            out += "    }\n";
        }

        if (uses_combiner_buffer) {
            out += "    combiner_buffer = next_combiner_buffer;\n";
            if (fp32 && !skip_alpha) {
                out += "    combiner_buffer_a_f = next_combiner_buffer_a_f;\n";
            }
            if (config.TevStageUpdatesCombinerBufferColor(index)) {
                out += "    next_combiner_buffer.rgb = combiner_output.rgb;\n";
            }
            if (!skip_alpha && config.TevStageUpdatesCombinerBufferAlpha(index)) {
                out += "    next_combiner_buffer.a = combiner_output.a;\n";
                if (fp32) {
                    out += "    next_combiner_buffer_a_f = combiner_output_a_f;\n";
                }
            }
        }
    }

    void WriteAlphaTest(std::string_view alpha_expr) {
        using CF = FramebufferRegs::CompareFunc;
        const auto func = config.framebuffer.alpha_test_func.Value();
        if (func == CF::Always) return;
        const char* cmp = nullptr;
        switch (func) {
        case CF::Equal: cmp = "=="; break;
        case CF::NotEqual: cmp = "!="; break;
        case CF::LessThan: cmp = "<"; break;
        case CF::LessThanOrEqual: cmp = "<="; break;
        case CF::GreaterThan: cmp = ">"; break;
        case CF::GreaterThanOrEqual: cmp = ">="; break;
        default: return;
        }
        const char* ret_stmt = cur_is_shadow
                                   ? "return uint4(0u);"
                                   : (cur_write_frag_depth ? "return GuestFragOut{half4(0.0h), 0.0f};"
                                                           : "return half4(0.0h);");
        out += fmt::format("    if (!(int(rint(float({}) * 255.0f)) {} fs.alphatest_ref)) "
                           "{{ discard_fragment(); {} }}\n",
                           alpha_expr, cmp, ret_stmt);
    }

    void WriteFog() {
        out += config.texture.fog_flip ? "    float fog_index = (1.0f - depth) * 128.0f;\n"
                                       : "    float fog_index = depth * 128.0f;\n";
        out += "    float fog_i = clamp(floor(fog_index), 0.0f, 127.0f);\n"
               "    half fog_f = half(fog_index - fog_i);\n"
               "    half2 fog_entry = lut_lf[int(fog_i) + fs.fog_lut_offset];\n"
               "    half fog_factor = saturate(fma(fog_entry.y, fog_f, fog_entry.x));\n"
               "    combiner_output.rgb = mix(fs.fog_color.xyz, combiner_output.rgb, fog_factor);\n";
    }

    void WriteShadowStore() {
        out += "    uint sh_d = uint(saturate(depth) * float(0xFFFFFF));\n"
               "    uint sh_s = uint(float(saturate(combiner_output.g)) * 255.0f);\n"
               "    uint old_sh = fb_shadow.x;\n"
               "    uint new_sh = UpdateShadow(old_sh, sh_d, sh_s, "
               "fs.shadow_bias_constant, fs.shadow_bias_linear);\n"
               "    return uint4(new_sh, 0u, 0u, 0u);\n";
    }

    std::string BlendFactorExpr(FramebufferRegs::BlendFactor f, bool is_alpha) {
        using BF = FramebufferRegs::BlendFactor;
        auto sel = [&](const char* rgb, const char* a) -> std::string {
            return is_alpha ? a : rgb;
        };
        switch (f) {
        case BF::Zero: return sel("half3(0.0h)", "0.0h");
        case BF::One: return sel("half3(1.0h)", "1.0h");
        case BF::SourceColor: return sel("_bs.rgb", "_bs.a");
        case BF::OneMinusSourceColor: return sel("(1.0h - _bs.rgb)", "(1.0h - _bs.a)");
        case BF::DestColor: return sel("fb_dst_color.rgb", "fb_dst_color.a");
        case BF::OneMinusDestColor: return sel("(1.0h - fb_dst_color.rgb)", "(1.0h - fb_dst_color.a)");
        case BF::SourceAlpha: return sel("_bs.aaa", "_bs.a");
        case BF::OneMinusSourceAlpha: return sel("(1.0h - _bs.aaa)", "(1.0h - _bs.a)");
        case BF::DestAlpha: return sel("fb_dst_color.aaa", "fb_dst_color.a");
        case BF::OneMinusDestAlpha: return sel("(1.0h - fb_dst_color.aaa)", "(1.0h - fb_dst_color.a)");
        case BF::ConstantColor: return sel("fs.blend_color.rgb", "fs.blend_color.a");
        case BF::OneMinusConstantColor:
            return sel("(1.0h - fs.blend_color.rgb)", "(1.0h - fs.blend_color.a)");
        case BF::ConstantAlpha: return sel("fs.blend_color.aaa", "fs.blend_color.a");
        case BF::OneMinusConstantAlpha:
            return sel("(1.0h - fs.blend_color.aaa)", "(1.0h - fs.blend_color.a)");
        case BF::SourceAlphaSaturate:
            return sel("half3(min(_bs.a, 1.0h - fb_dst_color.a))", "1.0h");
        default: return sel("half3(1.0h)", "1.0h");
        }
    }

    void WriteMinMaxBlend() {
        out += "    const half4 _bs = final_color;\n";
        auto emit_channel = [&](const auto& ch, bool is_alpha, const char* comp) {
            using BE = FramebufferRegs::BlendEquation;
            if (static_cast<u32>(ch.eq) == UINT32_MAX) {
                return;
            }
            const std::string src_f = BlendFactorExpr(ch.src_factor, is_alpha);
            const std::string dst_f = BlendFactorExpr(ch.dst_factor, is_alpha);
            const std::string s_term = fmt::format("_bs.{} * {}", comp, src_f);
            const std::string d_term = fmt::format("fb_dst_color.{} * {}", comp, dst_f);
            switch (ch.eq) {
            case BE::Min:
                out += fmt::format("    final_color.{} = saturate(min({}, {}));\n", comp, s_term,
                                   d_term);
                break;
            case BE::Max:
                out += fmt::format("    final_color.{} = saturate(max({}, {}));\n", comp, s_term,
                                   d_term);
                break;
            case BE::Subtract:
                out += fmt::format("    final_color.{} = saturate({} - {});\n", comp, s_term,
                                   d_term);
                break;
            case BE::ReverseSubtract:
                out += fmt::format("    final_color.{} = saturate({} - {});\n", comp, d_term,
                                   s_term);
                break;
            case BE::Add:
            default:
                out += fmt::format("    final_color.{} = saturate({} + {});\n", comp, s_term,
                                   d_term);
                break;
            }
        };
        const auto& rgb = config.framebuffer.requested_rgb_blend;
        const auto& a = config.framebuffer.requested_alpha_blend;
        if (config.framebuffer.color_out_unused.Value() == 0) {
            emit_channel(rgb, false, "rgb");
        }
        if (a.RequiresMinMaxEmulation() || config.framebuffer.alpha_out_unused.Value() == 0) {
            emit_channel(a, true, "a");
        }
    }

    void WriteLogicOp(bool has_fb_fetch) {
        if (config.framebuffer.alphablend_enable) return;
        using LO = FramebufferRegs::LogicOp;
        const auto op = config.framebuffer.logic_op.Value();
        if (op == LO::Copy) return;
        if (op == LO::Clear) {
            out += "    final_color = half4(0.0h);\n";
            return;
        }
        if (op == LO::Set) {
            out += "    final_color = half4(1.0h);\n";
            return;
        }
        if (op == LO::CopyInverted) {
            out += "    final_color = 1.0h - final_color;\n";
            return;
        }
        if (!has_fb_fetch) return;

        out += "    uint4 _s = uint4(rint(float4(saturate(final_color)) * 255.0f));\n"
               "    uint4 _d = uint4(rint(float4(saturate(fb_dst_color)) * 255.0f));\n"
               "    uint4 _r = _s;\n";
        switch (op) {
        case LO::And: out += "    _r = _s & _d;\n"; break;
        case LO::AndReverse: out += "    _r = _s & (~_d & 0xFFu);\n"; break;
        case LO::NoOp: out += "    _r = _d;\n"; break;
        case LO::Invert: out += "    _r = (~_d) & 0xFFu;\n"; break;
        case LO::Nand: out += "    _r = (~(_s & _d)) & 0xFFu;\n"; break;
        case LO::Or: out += "    _r = _s | _d;\n"; break;
        case LO::Nor: out += "    _r = (~(_s | _d)) & 0xFFu;\n"; break;
        case LO::Xor: out += "    _r = _s ^ _d;\n"; break;
        case LO::Equiv: out += "    _r = (~(_s ^ _d)) & 0xFFu;\n"; break;
        case LO::AndInverted: out += "    _r = (~_s & 0xFFu) & _d;\n"; break;
        case LO::OrReverse: out += "    _r = _s | (~_d & 0xFFu);\n"; break;
        case LO::OrInverted: out += "    _r = (~_s & 0xFFu) | _d;\n"; break;
        default: break;
        }
        out += "    final_color = half4(_r) * half(1.0h / 255.0h);\n";
    }

    FSConfig config;
    const UserConfig& user;
    const Profile& profile;
    u8 metal_fs_flags{0};
    bool shadow2d_const_one{false};
    bool tex0_fb_fetch{false};
    bool tex0_fb_fetch_used{false};
    std::string out;

    u8 used_tex_mask{0};
    u8 early_alpha_tex_mask{0};
    u8 late_tex_mask{0};
    u8 early_prev_a_mask{0};
    u8 early_buf_a_mask{0};
    bool emit_lighting{false};
    bool emit_proctex{false};
    bool uses_primary_color{false};
    bool uses_primary_frag{false};
    bool uses_secondary_frag{false};
    bool uses_combiner_buffer{false};
    bool alpha_is_early_compatible{false};
    bool strict_alpha_fp32{false};
    bool cur_is_shadow{false};
    bool cur_write_frag_depth{false};
    bool cur_need_final_round{false};
    bool skip_last_color_byteround{false};
    int last_color_stage{-1};
    bool skip_last_alpha_byteround{false};
    int last_alpha_stage{-1};
    bool lighting_needs_view_norm{false};
    bool lighting_needs_in_view{false};
};

} // namespace

GeneratedFragmentMSL GenerateFragmentShaderMSL(const FSConfig& config, const UserConfig& user,
                                               const Profile& profile, u8 metal_fs_flags) {
    MSLFragmentModule mod(config, user, profile, metal_fs_flags);
    return mod.Generate();
}

std::string GenerateFusedFbfPostMSL(const FSConfig* configs, u32 count) {
    using Op = TexturingRegs::TevStageConfig::Operation;
    using Src = TexturingRegs::TevStageConfig::Source;
    using CMod = TexturingRegs::TevStageConfig::ColorModifier;
    using AMod = TexturingRegs::TevStageConfig::AlphaModifier;

    if (!configs || count == 0u || count > 4u) {
        return {};
    }

    std::string out;
    out.reserve(8192);
    out += R"(#include <metal_stdlib>
using namespace metal;

struct FusedFbfLinkUniforms {
    half4 const_color[6];
    half4 tev_combiner_buffer_color;
    half4 primary_color;
};

struct FusedFbfPostUniforms {
    FusedFbfLinkUniforms links[4];
};

static inline half4 byteround_h(half4 x) {
    return rint(x * 255.0h) * half(1.0h / 255.0h);
}

static inline half3 byteround_h(half3 x) {
    return rint(x * 255.0h) * half(1.0h / 255.0h);
}

static inline half byteround_h(half x) {
    return rint(x * 255.0h) * half(1.0h / 255.0h);
}

vertex float4 fused_fbf_post_vert(uint vid [[vertex_id]]) {
    float x = float((vid & 1u) << 2);
    float y = float((vid & 2u) << 1);
    return float4(x - 1.0f, 1.0f - y, 0.0f, 1.0f);
}

fragment half4 fused_fbf_post_frag(
    float4 position [[position]],
    constant FusedFbfPostUniforms& u [[buffer(2)]],
    half4 fb_dst_color [[color(0)]]) {
    half4 cur_fb = fb_dst_color;
)";

    auto is_exact_byte_src = [](Src src, Src src3, u32 tev_idx) noexcept -> bool {
        const Src eff = (tev_idx == 0 && src == Src::Previous) ? src3 : src;
        switch (eff) {
        case Src::PrimaryColor:
        case Src::Constant:
        case Src::Previous:
        case Src::PreviousBuffer:
        case Src::Texture0:
            return true;
        default:
            return false;
        }
    };

    auto append_color_op = [&](Op op) {
        switch (op) {
        case Op::Replace: out += "_c1"; break;
        case Op::Modulate: out += "(_c1 * _c2)"; break;
        case Op::Add: out += "min(_c1 + _c2, half3(1.0h))"; break;
        case Op::AddSigned: out += "saturate(_c1 + _c2 - half3(0.5h))"; break;
        case Op::Lerp: out += "mix(_c2, _c1, _c3)"; break;
        case Op::Subtract: out += "max(_c1 - _c2, half3(0.0h))"; break;
        case Op::MultiplyThenAdd: out += "min(fma(_c1, _c2, _c3), half3(1.0h))"; break;
        case Op::AddThenMultiply: out += "(min(_c1 + _c2, half3(1.0h)) * _c3)"; break;
        case Op::Dot3_RGB:
        case Op::Dot3_RGBA:
            out += "half3(saturate(dot(_c1 - 0.5h, _c2 - 0.5h) * 4.0h))";
            break;
        default: out += "half3(0.0h)"; break;
        }
    };

    auto append_alpha_op = [&](Op op) {
        switch (op) {
        case Op::Replace: out += "_a1"; break;
        case Op::Modulate: out += "(_a1 * _a2)"; break;
        case Op::Add: out += "min(_a1 + _a2, 1.0h)"; break;
        case Op::AddSigned: out += "saturate(_a1 + _a2 - 0.5h)"; break;
        case Op::Lerp: out += "mix(_a2, _a1, _a3)"; break;
        case Op::Subtract: out += "max(_a1 - _a2, 0.0h)"; break;
        case Op::MultiplyThenAdd: out += "min(fma(_a1, _a2, _a3), 1.0h)"; break;
        case Op::AddThenMultiply: out += "(min(_a1 + _a2, 1.0h) * _a3)"; break;
        default: out += "0.0h"; break;
        }
    };

    for (u32 link = 0u; link < count; ++link) {
        const FSConfig& cfg = configs[link];
        const bool is_last_link = (link + 1u == count);

        bool uses_prim = false;
        bool uses_buf = false;
        int last_c_stage = -1;
        int last_a_stage = -1;
        for (u32 i = 0u; i < cfg.texture.tev_stages.size(); ++i) {
            const TexturingRegs::TevStageConfig st = cfg.texture.tev_stages[i];
            if (!IsPassThroughColorStage(st, i)) {
                last_c_stage = static_cast<int>(i);
                const u32 cn = TevOpOperandCount(st.color_op);
                const Src csrcs[3] = {st.color_source1, st.color_source2, st.color_source3};
                for (u32 k = 0u; k < cn; ++k) {
                    const Src eff = (i == 0u && csrcs[k] == Src::Previous) ? st.color_source3.Value()
                                                                           : csrcs[k];
                    if (eff == Src::PrimaryColor) uses_prim = true;
                    if (eff == Src::PreviousBuffer) uses_buf = true;
                }
            }
            if (st.color_op == Op::Dot3_RGBA || !IsPassThroughAlphaStage(st, i)) {
                last_a_stage = static_cast<int>(i);
                if (st.color_op != Op::Dot3_RGBA) {
                    const u32 an = TevOpOperandCount(st.alpha_op);
                    const Src asrcs[3] = {st.alpha_source1, st.alpha_source2, st.alpha_source3};
                    for (u32 k = 0u; k < an; ++k) {
                        const Src eff =
                            (i == 0u && asrcs[k] == Src::Previous) ? st.alpha_source3.Value()
                                                                   : asrcs[k];
                        if (eff == Src::PrimaryColor) uses_prim = true;
                        if (eff == Src::PreviousBuffer) uses_buf = true;
                    }
                }
            }
        }

        // Skip redundant final byteround on the very last link before UNORM8 ROP (ROP rounds natively).
        bool skip_last_c_br = false;
        if (is_last_link && last_c_stage >= 0) {
            const TexturingRegs::TevStageConfig lst = cfg.texture.tev_stages[last_c_stage];
            if (lst.GetColorMultiplier() == 1 && lst.color_op != Op::Dot3_RGBA) {
                bool later_a_reads_rgb = false;
                for (u32 j = static_cast<u32>(last_c_stage) + 1u; j < cfg.texture.tev_stages.size(); ++j) {
                    const TexturingRegs::TevStageConfig st = cfg.texture.tev_stages[j];
                    if (st.color_op == Op::Dot3_RGBA || IsPassThroughAlphaStage(st, j)) continue;
                    const u32 an = TevOpOperandCount(st.alpha_op);
                    const Src asrcs[3] = {st.alpha_source1, st.alpha_source2, st.alpha_source3};
                    const AMod amods[3] = {st.alpha_modifier1, st.alpha_modifier2, st.alpha_modifier3};
                    for (u32 k = 0u; k < an; ++k) {
                        const Src eff = (j == 0u && asrcs[k] == Src::Previous) ? st.alpha_source3.Value()
                                                                               : asrcs[k];
                        if ((eff == Src::Previous || eff == Src::PreviousBuffer) &&
                            AlphaModReadsRGB(amods[k])) {
                            later_a_reads_rgb = true;
                            break;
                        }
                    }
                    if (later_a_reads_rgb) break;
                }
                skip_last_c_br = !later_a_reads_rgb;
            }
        }

        bool skip_last_a_br = false;
        if (is_last_link && last_a_stage >= 0) {
            const TexturingRegs::TevStageConfig lst = cfg.texture.tev_stages[last_a_stage];
            const bool upd_buf_a =
                uses_buf && last_a_stage <= 3 &&
                cfg.TevStageUpdatesCombinerBufferAlpha(static_cast<u32>(last_a_stage));
            if (!upd_buf_a && lst.GetAlphaMultiplier() == 1 && lst.color_op != Op::Dot3_RGBA) {
                bool later_c_reads_a = false;
                for (u32 j = static_cast<u32>(last_a_stage) + 1u; j < cfg.texture.tev_stages.size(); ++j) {
                    const TexturingRegs::TevStageConfig st = cfg.texture.tev_stages[j];
                    if (IsPassThroughColorStage(st, j)) continue;
                    const u32 cn = TevOpOperandCount(st.color_op);
                    const Src csrcs[3] = {st.color_source1, st.color_source2, st.color_source3};
                    const CMod cmods[3] = {st.color_modifier1, st.color_modifier2, st.color_modifier3};
                    for (u32 k = 0u; k < cn; ++k) {
                        const Src eff = (j == 0u && csrcs[k] == Src::Previous) ? st.color_source3.Value()
                                                                               : csrcs[k];
                        if (eff == Src::Previous && ColorModReadsAlpha(cmods[k])) {
                            later_c_reads_a = true;
                            break;
                        }
                    }
                    if (later_c_reads_a) break;
                }
                skip_last_a_br = !later_c_reads_a;
            }
        }

        auto const_light_alpha = [&](Src s) noexcept -> std::optional<f32> {
            if (s == Src::PrimaryFragmentColor) {
                if (!cfg.lighting.enable) return 0.0f;
                if (!cfg.lighting.enable_primary_alpha) return 1.0f;
            } else if (s == Src::SecondaryFragmentColor) {
                if (!cfg.lighting.enable) return 0.0f;
                if (!cfg.lighting.enable_secondary_alpha) return 1.0f;
            }
            return std::nullopt;
        };

        auto get_src = [&](Src s, u32 tev_idx) -> std::string {
            switch (s) {
            case Src::PrimaryColor: return "rounded_primary_color";
            case Src::Texture0:
                return (cfg.texture.texture0_type.Value() != TextureType::Disabled)
                           ? "cur_fb"
                           : "half4(0.0h)";
            case Src::PreviousBuffer: return "combiner_buffer";
            case Src::Constant: return fmt::format("u.links[{}].const_color[{}]", link, tev_idx);
            case Src::Previous: return "combiner_output";
            default: return "half4(0.0h)";
            }
        };

        auto append_cmod = [&](CMod mod, Src raw, u32 tev_idx) {
            const TexturingRegs::TevStageConfig st = cfg.texture.tev_stages[tev_idx];
            const Src eff = (tev_idx == 0u && raw == Src::Previous) ? st.color_source3.Value() : raw;
            if (ColorModReadsAlpha(mod)) {
                if (const auto c = const_light_alpha(eff)) {
                    const f32 v = (mod == CMod::OneMinusSourceAlpha) ? (1.0f - *c) : *c;
                    out += (v == 0.0f) ? "half3(0.0h)" : "half3(1.0h)";
                    return;
                }
            }
            const std::string s = get_src(eff, tev_idx);
            switch (mod) {
            case CMod::SourceColor: out += fmt::format("{}.rgb", s); break;
            case CMod::OneMinusSourceColor: out += fmt::format("(1.0h - {}.rgb)", s); break;
            case CMod::SourceAlpha: out += fmt::format("{}.aaa", s); break;
            case CMod::OneMinusSourceAlpha: out += fmt::format("(1.0h - {}.aaa)", s); break;
            case CMod::SourceRed: out += fmt::format("{}.rrr", s); break;
            case CMod::OneMinusSourceRed: out += fmt::format("(1.0h - {}.rrr)", s); break;
            case CMod::SourceGreen: out += fmt::format("{}.ggg", s); break;
            case CMod::OneMinusSourceGreen: out += fmt::format("(1.0h - {}.ggg)", s); break;
            case CMod::SourceBlue: out += fmt::format("{}.bbb", s); break;
            case CMod::OneMinusSourceBlue: out += fmt::format("(1.0h - {}.bbb)", s); break;
            default: out += "half3(0.0h)"; break;
            }
        };

        auto append_amod = [&](AMod mod, Src raw, u32 tev_idx) {
            const TexturingRegs::TevStageConfig st = cfg.texture.tev_stages[tev_idx];
            const Src eff = (tev_idx == 0u && raw == Src::Previous) ? st.alpha_source3.Value() : raw;
            if (!AlphaModReadsRGB(mod)) {
                if (const auto c = const_light_alpha(eff)) {
                    const f32 v = (mod == AMod::OneMinusSourceAlpha) ? (1.0f - *c) : *c;
                    out += (v == 0.0f) ? "0.0h" : "1.0h";
                    return;
                }
            }
            const std::string s = get_src(eff, tev_idx);
            switch (mod) {
            case AMod::SourceAlpha: out += fmt::format("{}.a", s); break;
            case AMod::OneMinusSourceAlpha: out += fmt::format("(1.0h - {}.a)", s); break;
            case AMod::SourceRed: out += fmt::format("{}.r", s); break;
            case AMod::OneMinusSourceRed: out += fmt::format("(1.0h - {}.r)", s); break;
            case AMod::SourceGreen: out += fmt::format("{}.g", s); break;
            case AMod::OneMinusSourceGreen: out += fmt::format("(1.0h - {}.g)", s); break;
            case AMod::SourceBlue: out += fmt::format("{}.b", s); break;
            case AMod::OneMinusSourceBlue: out += fmt::format("(1.0h - {}.b)", s); break;
            default: out += "0.0h"; break;
            }
        };

        out += "    {\n";
        if (uses_prim) {
            out += fmt::format(
                "        half4 rounded_primary_color = byteround_h(u.links[{}].primary_color);\n",
                link);
        }
        if (uses_buf) {
            out += fmt::format(
                "        half4 combiner_buffer = half4(0.0h);\n"
                "        half4 next_combiner_buffer = u.links[{}].tev_combiner_buffer_color;\n",
                link);
        }
        out += "        half4 combiner_output = half4(0.0h);\n";

        for (u32 i = 0u; i < cfg.texture.tev_stages.size(); ++i) {
            const TexturingRegs::TevStageConfig st = cfg.texture.tev_stages[i];
            const bool skip_c = IsPassThroughColorStage(st, i);
            const bool do_a = !IsPassThroughAlphaStage(st, i);
            if (!skip_c || do_a) {
                const bool is_dot3_rgba = !skip_c && (st.color_op == Op::Dot3_RGBA);
                out += "        {\n";
                if (!skip_c) {
                    const u32 cn = TevOpOperandCount(st.color_op);
                    out += "            half3 _c1 = ";
                    append_cmod(st.color_modifier1, st.color_source1, i);
                    out += ";\n";
                    if (cn >= 2u) {
                        out += "            half3 _c2 = ";
                        append_cmod(st.color_modifier2, st.color_source2, i);
                        out += ";\n";
                    }
                    if (cn >= 3u) {
                        out += "            half3 _c3 = ";
                        append_cmod(st.color_modifier3, st.color_source3, i);
                        out += ";\n";
                    }
                    const bool skip_c_br =
                        (skip_last_c_br && static_cast<int>(i) == last_c_stage) ||
                        (st.color_op == Op::Replace &&
                         is_exact_byte_src(st.color_source1, st.color_source3, i));
                    if (skip_c_br) {
                        out += "            half3 _co = ";
                        append_color_op(st.color_op);
                        out += ";\n";
                    } else {
                        out += "            half3 _co = byteround_h(";
                        append_color_op(st.color_op);
                        out += ");\n";
                    }
                    const f32 cmul = static_cast<f32>(st.GetColorMultiplier());
                    if (cmul == 1.0f) {
                        out += "            half3 _new_rgb = saturate(_co);\n";
                    } else {
                        out += fmt::format("            half3 _new_rgb = saturate(_co * {:.1f}h);\n",
                                           cmul);
                    }
                }
                if (do_a && !is_dot3_rgba) {
                    const u32 an = TevOpOperandCount(st.alpha_op);
                    out += "            half _a1 = ";
                    append_amod(st.alpha_modifier1, st.alpha_source1, i);
                    out += ";\n";
                    if (an >= 2u) {
                        out += "            half _a2 = ";
                        append_amod(st.alpha_modifier2, st.alpha_source2, i);
                        out += ";\n";
                    }
                    if (an >= 3u) {
                        out += "            half _a3 = ";
                        append_amod(st.alpha_modifier3, st.alpha_source3, i);
                        out += ";\n";
                    }
                    const bool skip_a_br =
                        (skip_last_a_br && static_cast<int>(i) == last_a_stage) ||
                        (st.alpha_op == Op::Replace &&
                         is_exact_byte_src(st.alpha_source1, st.alpha_source3, i));
                    if (skip_a_br) {
                        out += "            half _ao = ";
                        append_alpha_op(st.alpha_op);
                        out += ";\n";
                    } else {
                        out += "            half _ao = byteround_h(";
                        append_alpha_op(st.alpha_op);
                        out += ");\n";
                    }
                    const f32 amul = static_cast<f32>(st.GetAlphaMultiplier());
                    if (amul == 1.0f) {
                        out += "            half _new_a = saturate(_ao);\n";
                    } else {
                        out += fmt::format("            half _new_a = saturate(_ao * {:.1f}h);\n",
                                           amul);
                    }
                }
                if (!skip_c) {
                    out += "            combiner_output.rgb = _new_rgb;\n";
                    if (is_dot3_rgba) {
                        const f32 amul = static_cast<f32>(st.GetAlphaMultiplier());
                        if (amul == 1.0f) {
                            out += "            combiner_output.a = saturate(_co.r);\n";
                        } else {
                            out += fmt::format(
                                "            combiner_output.a = saturate(_co.r * {:.1f}h);\n", amul);
                        }
                    }
                }
                if (do_a && !is_dot3_rgba) {
                    out += "            combiner_output.a = _new_a;\n";
                }
                out += "        }\n";
            }
            if (uses_buf) {
                out += "        combiner_buffer = next_combiner_buffer;\n";
                if (cfg.TevStageUpdatesCombinerBufferColor(i)) {
                    out += "        next_combiner_buffer.rgb = combiner_output.rgb;\n";
                }
                if (cfg.TevStageUpdatesCombinerBufferAlpha(i)) {
                    out += "        next_combiner_buffer.a = combiner_output.a;\n";
                }
            }
        }

        if (is_last_link) {
            out += "        cur_fb = saturate(combiner_output);\n";
        } else {
            out += "        cur_fb = byteround_h(saturate(combiner_output));\n";
        }
        out += "    }\n";
    }

    out += "    return cur_fb;\n}\n";
    return out;
}

} // namespace Metal::ShaderGen
