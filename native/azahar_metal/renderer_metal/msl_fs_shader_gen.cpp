// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// Direct PICA200 -> Apple Metal Shading Language (MSL 3.0) fragment shader generator.
// Full TEV 6-stage combiner, 8-light PICA lighting + LUTs, Fog, ProcTex, Shadow 2D/Cube,
// Alpha test, Scissor test, Framebuffer Fetch LogicOp/Min-Max blend emulation, and
// Apple Silicon Early-Z/HSR preservation.

#include <algorithm>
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

bool IsPassThroughTevStage(const TexturingRegs::TevStageConfig& stage) {
    using Op = TexturingRegs::TevStageConfig::Operation;
    using Src = TexturingRegs::TevStageConfig::Source;
    using CMod = TexturingRegs::TevStageConfig::ColorModifier;
    using AMod = TexturingRegs::TevStageConfig::AlphaModifier;
    return stage.color_op == Op::Replace && stage.alpha_op == Op::Replace &&
           stage.color_source1 == Src::Previous && stage.alpha_source1 == Src::Previous &&
           stage.color_modifier1 == CMod::SourceColor &&
           stage.alpha_modifier1 == AMod::SourceAlpha && stage.GetColorMultiplier() == 1 &&
           stage.GetAlphaMultiplier() == 1;
}

constexpr std::string_view MSLFragmentPreamble = R"(#include <metal_stdlib>
using namespace metal;

#define NUM_TEV_STAGES 6
#define NUM_LIGHTS 8
#define NUM_LIGHTING_SAMPLERS 24

struct LightSrc {
    float3 specular_0;
    float3 specular_1;
    float3 diffuse;
    float3 ambient;
    float3 position;
    packed_float3 spot_direction;
    float dist_atten_bias;
    float dist_atten_scale;
    float _pad0;
    float _pad1;
    float _pad2;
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
    int4 lighting_lut_offset[NUM_LIGHTING_SAMPLERS / 4];
    float3 fog_color;
    float2 proctex_noise_f;
    float2 proctex_noise_a;
    float2 proctex_noise_p;
    float3 lighting_global_ambient;
    LightSrc light_src[NUM_LIGHTS];
    float4 const_color[NUM_TEV_STAGES];
    float4 tev_combiner_buffer_color;
    float3 tex_lod_bias;
    float4 tex_border_color[3];
    float4 blend_color;
};

struct GuestStageIn {
    float4 position [[position]];
    float4 primary_color [[user(locn0)]];
    float2 texcoord0 [[user(locn1)]];
    float2 texcoord1 [[user(locn2)]];
    float2 texcoord2 [[user(locn3)]];
    float texcoord0_w [[user(locn4)]];
    float4 normquat [[user(locn5)]];
    float3 view [[user(locn6)]];
};

static inline float4 byteround(float4 x) {
    return round(x * 255.0f) * (1.0f / 255.0f);
}

static inline float3 byteround(float3 x) {
    return round(x * 255.0f) * (1.0f / 255.0f);
}

static inline float byteround(float x) {
    return round(x * 255.0f) * (1.0f / 255.0f);
}

static inline float3 quaternion_rotate(float4 q, float3 v) {
    return v + 2.0f * cross(q.xyz, cross(q.xyz, v) + q.w * v);
}

)";

class MSLFragmentModule {
public:
    MSLFragmentModule(const FSConfig& cfg_, const UserConfig& usr_, const Profile& prof_)
        : config(cfg_), user(usr_), profile(prof_) {
        config.ApplyProfile(profile);
        out.reserve(64 * 1024);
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

        const bool use_fb_fetch = !is_shadow && (needs_logic_op || needs_minmax_blend);
        const bool write_frag_depth = !is_shadow && is_wbuf;

        result.writes_depth = write_frag_depth;
        result.uses_framebuffer_fetch = use_fb_fetch;
        result.is_shadow_rendering = is_shadow;

        out += MSLFragmentPreamble;
        DefineLightingHelpers();
        DefineShadowHelpers();
        DefineProcTexHelpers();

        if (write_frag_depth) {
            out += "struct GuestFragOut {\n"
                   "    float4 color [[color(0)]];\n"
                   "    float depth [[depth(any)]];\n"
                   "};\n\n";
        }

        // Function signature
        if (is_shadow) {
            out += "fragment void guest_fs_main(\n";
        } else if (write_frag_depth) {
            out += "fragment GuestFragOut guest_fs_main(\n";
        } else {
            out += "fragment float4 guest_fs_main(\n";
        }

        out += "    GuestStageIn in [[stage_in]],\n"
               "    constant FSUniformData& fs [[buffer(2)]],\n"
               "    device const float2* lut_lf [[buffer(3)]],\n"
               "    device const float2* lut_rg [[buffer(4)]],\n"
               "    device const float4* lut_rgba [[buffer(5)]],\n"
               "    texture2d<float> tex0 [[texture(0)]],\n"
               "    texture2d<float> tex1 [[texture(1)]],\n"
               "    texture2d<float> tex2 [[texture(2)]],\n"
               "    texturecube<float> tex_cube [[texture(3)]],\n"
               "    texture2d<uint> shadow_tex_2d [[texture(4)]],\n"
               "    texturecube<uint> shadow_tex_cube [[texture(5)]],\n"
               "    texture2d<float> tex_normal [[texture(6)]],\n";

        if (is_shadow) {
            out += "    texture2d<uint, access::read_write> shadow_buffer [[texture(7), "
                   "raster_order_group(0)]],\n";
        }
        if (use_fb_fetch) {
            out += "    float4 fb_dst_color [[color(0)]],\n";
        }

        out += "    sampler smp0 [[sampler(0)]],\n"
               "    sampler smp1 [[sampler(1)]],\n"
               "    sampler smp2 [[sampler(2)]]) {\n";

        // Early exit if alpha test is Never
        if (config.framebuffer.alpha_test_func == FramebufferRegs::CompareFunc::Never) {
            out += "    discard_fragment();\n";
            if (write_frag_depth) {
                out += "    return GuestFragOut{float4(0.0f), 0.0f};\n}\n";
            } else if (!is_shadow) {
                out += "    return float4(0.0f);\n}\n";
            } else {
                out += "}\n";
            }
            result.source = std::move(out);
            return result;
        }

        // Scissor test (Include is also clipped by hardware setScissorRect, Exclude requires discard)
        WriteScissor();

        // Compute depth when needed by W-buffering, fog, or shadow rendering
        const bool needs_depth_var =
            is_wbuf || is_shadow || (config.texture.fog_mode == TexturingRegs::FogMode::Fog);
        if (needs_depth_var) {
            if (is_wbuf) {
                // VS wrote -vtx_pos.z when WBuffering -> in.position.z = -z/w -> z_over_w = -in.position.z
                // Note: Metal's in.position.w is 1/clip_w, so dividing by (1/w) multiplies by w
                out += "    float z_over_w = -in.position.z;\n"
                       "    float depth = (z_over_w * fs.depth_scale + fs.depth_offset) * in.position.w;\n";
            } else if (is_shadow) {
                out += "    float depth = (-in.position.z) * fs.depth_scale + fs.depth_offset;\n";
            } else {
                // VS already mapped Z into [0,1] depth when Z-buffering
                out += "    float depth = in.position.z;\n";
            }
        }

        out += "    float4 rounded_primary_color = byteround(in.primary_color);\n"
               "    float4 primary_fragment_color = float4(0.0f);\n"
               "    float4 secondary_fragment_color = float4(0.0f);\n";

        // Lazy-cached texture unit sampling inside main
        WriteTexSamplers();

        // Lighting
        WriteLighting();

        // TEV combiner stages
        out += "    float4 combiner_buffer = float4(0.0f);\n"
               "    float4 next_combiner_buffer = fs.tev_combiner_buffer_color;\n"
               "    float4 combiner_output = float4(0.0f);\n"
               "    float3 color_results_1 = float3(0.0f);\n"
               "    float3 color_results_2 = float3(0.0f);\n"
               "    float3 color_results_3 = float3(0.0f);\n"
               "    float alpha_results_1 = 0.0f;\n"
               "    float alpha_results_2 = 0.0f;\n"
               "    float alpha_results_3 = 0.0f;\n";

        for (u32 i = 0; i < config.texture.tev_stages.size(); ++i) {
            WriteTevStage(i);
        }

        // Alpha test
        WriteAlphaTest();

        // Fog / Gas
        if (config.texture.fog_mode == TexturingRegs::FogMode::Fog) {
            WriteFog();
        } else if (config.texture.fog_mode == TexturingRegs::FogMode::Gas) {
            if (write_frag_depth) {
                out += "    return GuestFragOut{float4(0.0f), depth};\n}\n";
            } else if (!is_shadow) {
                out += "    return float4(0.0f);\n}\n";
            } else {
                out += "}\n";
            }
            result.source = std::move(out);
            return result;
        }

        if (is_shadow) {
            WriteShadowStore();
            out += "}\n";
        } else {
            out += "    float4 final_color = byteround(saturate(combiner_output));\n";
            if (needs_minmax_blend) {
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
    void DefineLightingHelpers() {
        if (!config.lighting.enable) return;
        out += R"(
static inline float LookupLightingLUT(device const float2* lut_lf, constant FSUniformData& fs,
                                      int lut_index, int index, float delta) {
    int lut_off = fs.lighting_lut_offset[lut_index >> 2][lut_index & 3];
    float2 entry = lut_lf[lut_off + index];
    return entry.x + entry.y * delta;
}

static inline float LookupLightingLUTUnsigned(device const float2* lut_lf, constant FSUniformData& fs,
                                              int lut_index, float pos) {
    float scaled = clamp(pos, 0.0f, 1.0f) * 256.0f;
    int idx = clamp(int(floor(scaled)), 0, 255);
    float delta = scaled - float(idx);
    return LookupLightingLUT(lut_lf, fs, lut_index, idx, delta);
}

static inline float LookupLightingLUTSigned(device const float2* lut_lf, constant FSUniformData& fs,
                                            int lut_index, float pos) {
    float scaled = clamp(pos, -1.0f, 1.0f) * 128.0f;
    int idx = clamp(int(floor(scaled)), -128, 127);
    float delta = scaled - float(idx);
    if (idx < 0) idx += 256;
    return LookupLightingLUT(lut_lf, fs, lut_index, idx, delta);
}
)";
    }

    void DefineShadowHelpers() {
        if (!config.framebuffer.shadow_rendering &&
            config.texture.texture0_type != TextureType::Shadow2D &&
            config.texture.texture0_type != TextureType::ShadowCube) {
            return;
        }
        out += R"(
static inline uint UpdateShadow(uint old_val, uint d, uint s) {
    uint old_d = old_val >> 8u;
    uint old_s = old_val & 0xFFu;
    if (d < old_d) {
        return (d << 8u) | s;
    }
    return old_val;
}

static inline float CompareShadow(uint pixel, uint z) {
    uint d = pixel >> 8u;
    uint s = pixel & 0xFFu;
    if (d == 0u) return 1.0f;
    if (d >= z) return 1.0f;
    return float(s) * (1.0f / 255.0f);
}

static inline float SampleShadow2D(texture2d<uint> shadow_tex, float2 uv, float z_ref,
                                   float bias_const, float bias_lin) {
    float2 dims = float2(shadow_tex.get_width(), shadow_tex.get_height());
    float2 coord = clamp(uv, 0.0f, 0.999999f) * dims;
    uint2 ic = uint2(coord);
    uint z = uint(clamp(z_ref - bias_const, 0.0f, 1.0f) * float(0xFFFFFF));
    uint p = shadow_tex.read(ic).x;
    return CompareShadow(p, z);
}
)";
    }

    void DefineProcTexHelpers() {
        if (!config.proctex.enable) return;
        out += R"(
static inline float ProcTexLookupLUT(device const float2* lut_rg, int offset, float coord) {
    float c = coord * 128.0f;
    float idx_i = clamp(floor(c), 0.0f, 127.0f);
    float idx_f = c - idx_i;
    float2 entry = lut_rg[int(idx_i) + offset];
    return clamp(entry.x + entry.y * idx_f, 0.0f, 1.0f);
}
)";
        if (config.proctex.noise_enable) {
            out += R"(
static inline int ProcTexNoiseRand1D(int v) {
    constant int table[16] = {0,4,10,8,4,9,7,12,5,15,13,14,11,15,2,11};
    return ((v % 9 + 2) * 3 & 0xF) ^ table[(v / 9) & 0xF];
}

static inline float ProcTexNoiseRand2D(float2 pt) {
    constant int table[16] = {10,2,15,8,0,7,4,5,5,13,2,6,13,9,3,14};
    int u2 = ProcTexNoiseRand1D(int(pt.x));
    int v2 = ProcTexNoiseRand1D(int(pt.y));
    v2 += ((u2 & 3) == 1) ? 4 : 0;
    v2 ^= (u2 & 1) * 6;
    v2 += 10 + u2;
    v2 &= 0xF;
    v2 ^= table[u2];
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
               "    float c = clamp(lut_coord, 0.0f, 1.0f) * float(max(lut_width - 1, 0));\n";
        switch (config.proctex.lut_filter) {
        case ProcTexFilter::Linear:
        case ProcTexFilter::LinearMipmapLinear:
        case ProcTexFilter::LinearMipmapNearest:
            out += "    int li = int(c) + lut_offset;\n"
                   "    float lf = fract(c);\n"
                   "    return lut_rgba[li + fs.proctex_lut_offset] + lf * "
                   "lut_rgba[li + fs.proctex_diff_lut_offset];\n";
            break;
        default:
            out += "    return lut_rgba[int(round(c)) + lut_offset + fs.proctex_lut_offset];\n";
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

    void WriteTexSamplers() {
        // Precompute any referenced texture samples once to avoid duplicate texture fetches
        auto sample_2d = [&](u32 unit, std::string_view uv_expr) {
            const auto border = config.texture.texture_border_color[unit];
            if (border.enable_s || border.enable_t) {
                std::string cond;
                if (border.enable_s) cond += fmt::format("(_uv{0}.x < 0.0f || _uv{0}.x > 1.0f)", unit);
                if (border.enable_t) {
                    if (!cond.empty()) cond += " || ";
                    cond += fmt::format("(_uv{0}.y < 0.0f || _uv{0}.y > 1.0f)", unit);
                }
                out += fmt::format("    float2 _uv{0} = {1};\n", unit, uv_expr);
                out += fmt::format(
                    "    float4 tex_val{0} = ({1}) ? fs.tex_border_color[{0}] : "
                    "tex{0}.sample(smp{0}, _uv{0}, bias(fs.tex_lod_bias[{0}]));\n",
                    unit, cond);
            } else {
                out += fmt::format(
                    "    float4 tex_val{0} = tex{0}.sample(smp{0}, {1}, bias(fs.tex_lod_bias[{0}]));\n",
                    unit, uv_expr);
            }
        };

        // Unit 0
        switch (config.texture.texture0_type.Value()) {
        case TextureType::Texture2D:
            sample_2d(0, "in.texcoord0");
            break;
        case TextureType::Projection2D:
            sample_2d(0, "(in.texcoord0 / in.texcoord0_w)");
            break;
        case TextureType::TextureCube:
            out += "    float4 tex_val0 = tex_cube.sample(smp0, float3(in.texcoord0, in.texcoord0_w));\n";
            break;
        case TextureType::Shadow2D:
            out += "    float4 tex_val0 = float4(SampleShadow2D(shadow_tex_2d, in.texcoord0, "
                   "in.texcoord0_w, fs.shadow_bias_constant, fs.shadow_bias_linear));\n";
            break;
        case TextureType::ShadowCube:
            out += "    float4 tex_val0 = float4(1.0f);\n";
            break;
        case TextureType::Disabled:
        default:
            out += "    float4 tex_val0 = float4(0.0f);\n";
            break;
        }

        // Unit 1
        sample_2d(1, "in.texcoord1");

        // Unit 2
        if (config.texture.texture2_use_coord1) {
            sample_2d(2, "in.texcoord1");
        } else {
            sample_2d(2, "in.texcoord2");
        }

        // Unit 3 (ProcTex)
        if (config.proctex.enable) {
            const u32 coord_idx = std::min<u32>(config.proctex.coord.Value(), 2u);
            out += fmt::format("    float2 pt_uv = abs(in.texcoord{});\n", coord_idx);
            out += "    float2 pt_duv = max(abs(dfdx(pt_uv)), abs(dfdy(pt_uv)));\n";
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
                out += "    float4 tex_val3 = SampleProcTexColor(lut_rgba, fs, pt_coord, "
                       "int(round(pt_lod)));\n";
                break;
            case ProcTexFilter::NearestMipmapLinear:
            case ProcTexFilter::LinearMipmapLinear:
                out += "    int pt_li = int(pt_lod);\n"
                       "    float4 tex_val3 = mix(SampleProcTexColor(lut_rgba, fs, pt_coord, pt_li), "
                       "SampleProcTexColor(lut_rgba, fs, pt_coord, pt_li + 1), fract(pt_lod));\n";
                break;
            default:
                out += "    float4 tex_val3 = SampleProcTexColor(lut_rgba, fs, pt_coord, 0);\n";
                break;
            }
            if (config.proctex.separate_alpha) {
                out += "    tex_val3.a = ";
                AppendProcTexCombine(config.proctex.alpha_combiner, "proctex_alpha_map_offset");
                out += ";\n";
            }
        } else {
            out += "    float4 tex_val3 = float4(0.0f);\n";
        }
    }

    void WriteScissor() {
        const auto mode = config.framebuffer.scissor_test_mode.Value();
        if (mode == RasterizerRegs::ScissorMode::Disabled) return;
        const char* neg = (mode == RasterizerRegs::ScissorMode::Include) ? "!" : "";
        out += fmt::format(
            "    if ({}(in.position.x >= float(fs.scissor_x1) && in.position.y >= float(fs.scissor_y1) && "
            "in.position.x < float(fs.scissor_x2) && in.position.y < float(fs.scissor_y2))) "
            "discard_fragment();\n",
            neg);
    }

    void WriteLighting() {
        if (!config.lighting.enable) return;
        const auto& lighting = config.lighting;

        out += "    float4 diffuse_sum = float4(0.0f, 0.0f, 0.0f, 1.0f);\n"
               "    float4 specular_sum = float4(0.0f, 0.0f, 0.0f, 1.0f);\n"
               "    float3 light_vector = float3(0.0f);\n"
               "    float3 refl_value = float3(0.0f);\n"
               "    float3 spot_dir = float3(0.0f);\n"
               "    float3 half_vector = float3(0.0f);\n"
               "    float dot_product = 0.0f;\n"
               "    float clamp_highlights = 1.0f;\n"
               "    float geo_factor = 1.0f;\n";

        if (user.use_custom_normal) {
            out += "    float3 surface_normal = 2.0f * tex_normal.sample(smp0, in.texcoord0).rgb - 1.0f;\n"
                   "    float3 surface_tangent = float3(1.0f, 0.0f, 0.0f);\n";
        } else {
            const std::string bump =
                fmt::format("2.0f * tex_val{}.rgb - 1.0f", lighting.bump_selector.Value());
            switch (lighting.bump_mode) {
            case LightingRegs::LightingBumpMode::NormalMap:
                out += fmt::format("    float3 surface_normal = {};\n", bump);
                if (lighting.bump_renorm) {
                    out += "    surface_normal.z = sqrt(max(1.0f - (surface_normal.x * "
                           "surface_normal.x + surface_normal.y * surface_normal.y), 0.0f));\n";
                }
                out += "    float3 surface_tangent = float3(1.0f, 0.0f, 0.0f);\n";
                break;
            case LightingRegs::LightingBumpMode::TangentMap:
                out += fmt::format("    float3 surface_tangent = {};\n", bump);
                out += "    float3 surface_normal = float3(0.0f, 0.0f, 1.0f);\n";
                break;
            default:
                out += "    float3 surface_normal = float3(0.0f, 0.0f, 1.0f);\n"
                       "    float3 surface_tangent = float3(1.0f, 0.0f, 0.0f);\n";
                break;
            }
        }

        out += "    float4 norm_q = normalize(in.normquat);\n"
               "    float3 normal = quaternion_rotate(norm_q, surface_normal);\n"
               "    float3 tangent = quaternion_rotate(norm_q, surface_tangent);\n"
               "    float3 view_norm = normalize(in.view);\n";

        if (lighting.enable_shadow) {
            const std::string stex = fmt::format("tex_val{}", lighting.shadow_selector.Value());
            out += lighting.shadow_invert
                       ? fmt::format("    float4 shadow = float4(1.0f) - {};\n", stex)
                       : fmt::format("    float4 shadow = {};\n", stex);
        } else {
            out += "    float4 shadow = float4(1.0f);\n";
        }

        auto get_lut_val = [&](LightingRegs::LightingSampler smp, u32 light_num,
                               LightingRegs::LightingLutInput input, bool abs_in) -> std::string {
            std::string idx;
            switch (input) {
            case LightingRegs::LightingLutInput::NH:
                idx = "dot(normal, normalize(half_vector))";
                break;
            case LightingRegs::LightingLutInput::VH:
                idx = "dot(view_norm, normalize(half_vector))";
                break;
            case LightingRegs::LightingLutInput::NV:
                idx = "dot(normal, view_norm)";
                break;
            case LightingRegs::LightingLutInput::LN:
                idx = "dot(light_vector, normal)";
                break;
            case LightingRegs::LightingLutInput::SP:
                idx = "dot(light_vector, spot_dir)";
                break;
            case LightingRegs::LightingLutInput::CP:
                if (lighting.config == LightingRegs::LightingConfig::Config7) {
                    idx = "dot(normalize(half_vector) - normal * dot(normal, "
                          "normalize(half_vector)), tangent)";
                } else {
                    idx = "0.0f";
                }
                break;
            default:
                idx = "0.0f";
                break;
            }
            const u32 smp_idx = static_cast<u32>(smp);
            if (abs_in) {
                idx = lighting.lights[light_num].two_sided_diffuse
                          ? fmt::format("abs({})", idx)
                          : fmt::format("max({}, 0.0f)", idx);
                return fmt::format("LookupLightingLUTUnsigned(lut_lf, fs, {}, {})", smp_idx, idx);
            }
            return fmt::format("LookupLightingLUTSigned(lut_lf, fs, {}, {})", smp_idx, idx);
        };

        for (u32 li = 0; li < lighting.src_num; ++li) {
            const auto& lc = lighting.lights[li];
            const std::string lsrc = fmt::format("fs.light_src[{}]", lc.num.Value());

            out += lc.directional
                       ? fmt::format("    light_vector = {}.position;\n", lsrc)
                       : fmt::format("    light_vector = {}.position + in.view;\n", lsrc);
            out += "    float light_distance = length(light_vector);\n"
                   "    light_vector = normalize(light_vector);\n";
            out += fmt::format("    spot_dir = float3({}.spot_direction);\n", lsrc);
            out += "    half_vector = view_norm + light_vector;\n";
            out += lc.two_sided_diffuse
                       ? "    dot_product = abs(dot(light_vector, normal));\n"
                       : "    dot_product = max(dot(light_vector, normal), 0.0f);\n";
            if (lighting.clamp_highlights) {
                out += "    clamp_highlights = sign(dot_product);\n";
            }

            std::string spot_atten = "1.0f";
            if (lc.spot_atten_enable &&
                LightingRegs::IsLightingSamplerSupported(
                    lighting.config, LightingRegs::LightingSampler::SpotlightAttenuation)) {
                spot_atten = fmt::format(
                    "({:.6f}f * {})", lighting.lut_sp.GetScale(),
                    get_lut_val(LightingRegs::SpotlightAttenuationSampler(lc.num), lc.num,
                                lighting.lut_sp.type, lighting.lut_sp.abs_input));
            }

            std::string dist_atten = "1.0f";
            if (lc.dist_atten_enable) {
                const auto dsmp =
                    static_cast<u32>(LightingRegs::DistanceAttenuationSampler(lc.num));
                dist_atten = fmt::format(
                    "LookupLightingLUTUnsigned(lut_lf, fs, {}, clamp({}.dist_atten_scale * "
                    "light_distance + {}.dist_atten_bias, 0.0f, 1.0f))",
                    dsmp, lsrc, lsrc);
            }

            if (lc.geometric_factor_0 || lc.geometric_factor_1) {
                out += "    geo_factor = dot(half_vector, half_vector);\n"
                       "    geo_factor = (geo_factor == 0.0f) ? 0.0f : min(dot_product / "
                       "geo_factor, 1.0f);\n";
            }

            std::string d0 = "1.0f";
            if (lighting.lut_d0.enable &&
                LightingRegs::IsLightingSamplerSupported(
                    lighting.config, LightingRegs::LightingSampler::Distribution0)) {
                d0 = fmt::format("({:.6f}f * {})", lighting.lut_d0.GetScale(),
                                 get_lut_val(LightingRegs::LightingSampler::Distribution0, lc.num,
                                             lighting.lut_d0.type, lighting.lut_d0.abs_input));
            }
            std::string spec0 = fmt::format("({} * {}.specular_0)", d0, lsrc);
            if (lc.geometric_factor_0) {
                spec0 = fmt::format("({} * geo_factor)", spec0);
            }

            std::string d1 = "1.0f";
            if (lighting.lut_d1.enable &&
                LightingRegs::IsLightingSamplerSupported(
                    lighting.config, LightingRegs::LightingSampler::Distribution1)) {
                d1 = fmt::format("({:.6f}f * {})", lighting.lut_d1.GetScale(),
                                 get_lut_val(LightingRegs::LightingSampler::Distribution1, lc.num,
                                             lighting.lut_d1.type, lighting.lut_d1.abs_input));
            }

            std::string rr = "1.0f", rg = "1.0f", rb = "1.0f";
            if (lighting.lut_rr.enable &&
                LightingRegs::IsLightingSamplerSupported(
                    lighting.config, LightingRegs::LightingSampler::ReflectRed)) {
                rr = fmt::format("({:.6f}f * {})", lighting.lut_rr.GetScale(),
                                 get_lut_val(LightingRegs::LightingSampler::ReflectRed, lc.num,
                                             lighting.lut_rr.type, lighting.lut_rr.abs_input));
            }
            if (lighting.lut_rg.enable &&
                LightingRegs::IsLightingSamplerSupported(
                    lighting.config, LightingRegs::LightingSampler::ReflectGreen)) {
                rg = fmt::format("({:.6f}f * {})", lighting.lut_rg.GetScale(),
                                 get_lut_val(LightingRegs::LightingSampler::ReflectGreen, lc.num,
                                             lighting.lut_rg.type, lighting.lut_rg.abs_input));
            } else {
                rg = rr;
            }
            if (lighting.lut_rb.enable &&
                LightingRegs::IsLightingSamplerSupported(
                    lighting.config, LightingRegs::LightingSampler::ReflectBlue)) {
                rb = fmt::format("({:.6f}f * {})", lighting.lut_rb.GetScale(),
                                 get_lut_val(LightingRegs::LightingSampler::ReflectBlue, lc.num,
                                             lighting.lut_rb.type, lighting.lut_rb.abs_input));
            } else {
                rb = rr;
            }
            out += fmt::format("    refl_value = float3({}, {}, {});\n", rr, rg, rb);
            std::string spec1 = fmt::format("({} * refl_value * {}.specular_1)", d1, lsrc);
            if (lc.geometric_factor_1) {
                spec1 = fmt::format("({} * geo_factor)", spec1);
            }

            if (li == lighting.src_num - 1 && lighting.lut_fr.enable &&
                LightingRegs::IsLightingSamplerSupported(lighting.config,
                                                         LightingRegs::LightingSampler::Fresnel)) {
                const std::string fr = fmt::format(
                    "({:.6f}f * {})", lighting.lut_fr.GetScale(),
                    get_lut_val(LightingRegs::LightingSampler::Fresnel, lc.num,
                                lighting.lut_fr.type, lighting.lut_fr.abs_input));
                if (lighting.enable_primary_alpha) {
                    out += fmt::format("    diffuse_sum.a = {};\n", fr);
                }
                if (lighting.enable_secondary_alpha) {
                    out += fmt::format("    specular_sum.a = {};\n", fr);
                }
            }

            const char* sp = (lighting.shadow_primary && lc.shadow_enable) ? " * shadow.rgb" : "";
            const char* ss = (lighting.shadow_secondary && lc.shadow_enable) ? " * shadow.rgb" : "";

            out += fmt::format(
                "    diffuse_sum.rgb += (({}.diffuse * dot_product{}) + {}.ambient) * {} * {};\n",
                lsrc, sp, lsrc, dist_atten, spot_atten);
            out += fmt::format(
                "    specular_sum.rgb += ({} + {}) * clamp_highlights * {} * {}{};\n", spec0, spec1,
                dist_atten, spot_atten, ss);
        }

        if (lighting.shadow_alpha) {
            if (lighting.enable_primary_alpha) out += "    diffuse_sum.a *= shadow.a;\n";
            if (lighting.enable_secondary_alpha) out += "    specular_sum.a *= shadow.a;\n";
        }

        out += "    diffuse_sum.rgb += fs.lighting_global_ambient;\n"
               "    primary_fragment_color = saturate(diffuse_sum);\n"
               "    secondary_fragment_color = saturate(specular_sum);\n";
    }

    std::string GetSource(TexturingRegs::TevStageConfig::Source source, u32 tev_idx) {
        using Src = TexturingRegs::TevStageConfig::Source;
        switch (source) {
        case Src::PrimaryColor: return "rounded_primary_color";
        case Src::PrimaryFragmentColor: return "primary_fragment_color";
        case Src::SecondaryFragmentColor: return "secondary_fragment_color";
        case Src::Texture0: return "tex_val0";
        case Src::Texture1: return "tex_val1";
        case Src::Texture2: return "tex_val2";
        case Src::Texture3: return "tex_val3";
        case Src::PreviousBuffer: return "combiner_buffer";
        case Src::Constant: return fmt::format("fs.const_color[{}]", tev_idx);
        case Src::Previous: return "combiner_output";
        default: return "float4(0.0f)";
        }
    }

    void AppendColorModifier(TexturingRegs::TevStageConfig::ColorModifier mod,
                             TexturingRegs::TevStageConfig::Source src, u32 tev_idx) {
        using Src = TexturingRegs::TevStageConfig::Source;
        using Mod = TexturingRegs::TevStageConfig::ColorModifier;
        const TexturingRegs::TevStageConfig st = config.texture.tev_stages[tev_idx];
        const bool force3 = (tev_idx == 0 && src == Src::Previous);
        const std::string s = GetSource(force3 ? st.color_source3.Value() : src, tev_idx);
        switch (mod) {
        case Mod::SourceColor: out += fmt::format("{}.rgb", s); break;
        case Mod::OneMinusSourceColor: out += fmt::format("(1.0f - {}.rgb)", s); break;
        case Mod::SourceAlpha: out += fmt::format("{}.aaa", s); break;
        case Mod::OneMinusSourceAlpha: out += fmt::format("(1.0f - {}.aaa)", s); break;
        case Mod::SourceRed: out += fmt::format("{}.rrr", s); break;
        case Mod::OneMinusSourceRed: out += fmt::format("(1.0f - {}.rrr)", s); break;
        case Mod::SourceGreen: out += fmt::format("{}.ggg", s); break;
        case Mod::OneMinusSourceGreen: out += fmt::format("(1.0f - {}.ggg)", s); break;
        case Mod::SourceBlue: out += fmt::format("{}.bbb", s); break;
        case Mod::OneMinusSourceBlue: out += fmt::format("(1.0f - {}.bbb)", s); break;
        default: out += "float3(0.0f)"; break;
        }
    }

    void AppendAlphaModifier(TexturingRegs::TevStageConfig::AlphaModifier mod,
                             TexturingRegs::TevStageConfig::Source src, u32 tev_idx) {
        using Src = TexturingRegs::TevStageConfig::Source;
        using Mod = TexturingRegs::TevStageConfig::AlphaModifier;
        const TexturingRegs::TevStageConfig st = config.texture.tev_stages[tev_idx];
        const bool force3 = (tev_idx == 0 && src == Src::Previous);
        const std::string s = GetSource(force3 ? st.alpha_source3.Value() : src, tev_idx);
        switch (mod) {
        case Mod::SourceAlpha: out += fmt::format("{}.a", s); break;
        case Mod::OneMinusSourceAlpha: out += fmt::format("(1.0f - {}.a)", s); break;
        case Mod::SourceRed: out += fmt::format("{}.r", s); break;
        case Mod::OneMinusSourceRed: out += fmt::format("(1.0f - {}.r)", s); break;
        case Mod::SourceGreen: out += fmt::format("{}.g", s); break;
        case Mod::OneMinusSourceGreen: out += fmt::format("(1.0f - {}.g)", s); break;
        case Mod::SourceBlue: out += fmt::format("{}.b", s); break;
        case Mod::OneMinusSourceBlue: out += fmt::format("(1.0f - {}.b)", s); break;
        default: out += "0.0f"; break;
        }
    }

    void AppendColorCombiner(TexturingRegs::TevStageConfig::Operation op) {
        using Op = TexturingRegs::TevStageConfig::Operation;
        switch (op) {
        case Op::Replace: out += "color_results_1"; break;
        case Op::Modulate: out += "(color_results_1 * color_results_2)"; break;
        case Op::Add: out += "min(color_results_1 + color_results_2, float3(1.0f))"; break;
        case Op::AddSigned:
            out += "saturate(color_results_1 + color_results_2 - float3(0.5f))";
            break;
        case Op::Lerp: out += "mix(color_results_2, color_results_1, color_results_3)"; break;
        case Op::Subtract: out += "max(color_results_1 - color_results_2, float3(0.0f))"; break;
        case Op::MultiplyThenAdd:
            out += "min(fma(color_results_1, color_results_2, color_results_3), float3(1.0f))";
            break;
        case Op::AddThenMultiply:
            out += "(min(color_results_1 + color_results_2, float3(1.0f)) * color_results_3)";
            break;
        case Op::Dot3_RGB:
        case Op::Dot3_RGBA:
            out += "float3(saturate(dot(color_results_1 - 0.5f, color_results_2 - 0.5f) * 4.0f))";
            break;
        default: out += "float3(0.0f)"; break;
        }
    }

    void AppendAlphaCombiner(TexturingRegs::TevStageConfig::Operation op) {
        using Op = TexturingRegs::TevStageConfig::Operation;
        switch (op) {
        case Op::Replace: out += "alpha_results_1"; break;
        case Op::Modulate: out += "(alpha_results_1 * alpha_results_2)"; break;
        case Op::Add: out += "min(alpha_results_1 + alpha_results_2, 1.0f)"; break;
        case Op::AddSigned: out += "saturate(alpha_results_1 + alpha_results_2 - 0.5f)"; break;
        case Op::Lerp: out += "mix(alpha_results_2, alpha_results_1, alpha_results_3)"; break;
        case Op::Subtract: out += "max(alpha_results_1 - alpha_results_2, 0.0f)"; break;
        case Op::MultiplyThenAdd:
            out += "min(fma(alpha_results_1, alpha_results_2, alpha_results_3), 1.0f)";
            break;
        case Op::AddThenMultiply:
            out += "(min(alpha_results_1 + alpha_results_2, 1.0f) * alpha_results_3)";
            break;
        default: out += "0.0f"; break;
        }
    }

    void WriteTevStage(u32 index) {
        const TexturingRegs::TevStageConfig stage = config.texture.tev_stages[index];
        if (!IsPassThroughTevStage(stage)) {
            out += "    color_results_1 = ";
            AppendColorModifier(stage.color_modifier1, stage.color_source1, index);
            out += ";\n    color_results_2 = ";
            AppendColorModifier(stage.color_modifier2, stage.color_source2, index);
            out += ";\n    color_results_3 = ";
            AppendColorModifier(stage.color_modifier3, stage.color_source3, index);
            out += ";\n    float3 color_output = byteround(";
            AppendColorCombiner(stage.color_op);
            out += ");\n";

            if (stage.color_op == TexturingRegs::TevStageConfig::Operation::Dot3_RGBA) {
                out += "    float alpha_output = color_output.r;\n";
            } else {
                out += "    alpha_results_1 = ";
                AppendAlphaModifier(stage.alpha_modifier1, stage.alpha_source1, index);
                out += ";\n    alpha_results_2 = ";
                AppendAlphaModifier(stage.alpha_modifier2, stage.alpha_source2, index);
                out += ";\n    alpha_results_3 = ";
                AppendAlphaModifier(stage.alpha_modifier3, stage.alpha_source3, index);
                out += ";\n    float alpha_output = byteround(";
                AppendAlphaCombiner(stage.alpha_op);
                out += ");\n";
            }

            out += fmt::format(
                "    combiner_output = saturate(float4(color_output * {:.1f}f, alpha_output * {:.1f}f));\n",
                static_cast<f32>(stage.GetColorMultiplier()),
                static_cast<f32>(stage.GetAlphaMultiplier()));
        }

        out += "    combiner_buffer = next_combiner_buffer;\n";
        if (config.TevStageUpdatesCombinerBufferColor(index)) {
            out += "    next_combiner_buffer.rgb = combiner_output.rgb;\n";
        }
        if (config.TevStageUpdatesCombinerBufferAlpha(index)) {
            out += "    next_combiner_buffer.a = combiner_output.a;\n";
        }
    }

    void WriteAlphaTest() {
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
        out += fmt::format("    if (!(int(combiner_output.a * 255.0f) {} fs.alphatest_ref)) "
                           "discard_fragment();\n",
                           cmp);
    }

    void WriteFog() {
        out += config.texture.fog_flip ? "    float fog_index = (1.0f - depth) * 128.0f;\n"
                                       : "    float fog_index = depth * 128.0f;\n";
        out += "    float fog_i = clamp(floor(fog_index), 0.0f, 127.0f);\n"
               "    float fog_f = fog_index - fog_i;\n"
               "    float2 fog_entry = lut_lf[int(fog_i) + fs.fog_lut_offset];\n"
               "    float fog_factor = saturate(fog_entry.x + fog_entry.y * fog_f);\n"
               "    combiner_output.rgb = mix(fs.fog_color, combiner_output.rgb, fog_factor);\n";
    }

    void WriteShadowStore() {
        out += "    uint sh_d = uint(saturate(depth) * float(0xFFFFFF));\n"
               "    uint sh_s = uint(saturate(combiner_output.g) * 255.0f);\n"
               "    uint2 sh_coord = uint2(in.position.xy);\n"
               "    uint old_sh = shadow_buffer.read(sh_coord).x;\n"
               "    shadow_buffer.write(uint4(UpdateShadow(old_sh, sh_d, sh_s), 0u, 0u, 0u), sh_coord);\n";
    }

    std::string BlendFactorExpr(FramebufferRegs::BlendFactor f, bool is_alpha) {
        using BF = FramebufferRegs::BlendFactor;
        auto sel = [&](const char* rgb, const char* a) -> std::string {
            return is_alpha ? a : rgb;
        };
        switch (f) {
        case BF::Zero: return sel("float3(0.0f)", "0.0f");
        case BF::One: return sel("float3(1.0f)", "1.0f");
        case BF::SourceColor: return sel("final_color.rgb", "final_color.a");
        case BF::OneMinusSourceColor: return sel("(1.0f - final_color.rgb)", "(1.0f - final_color.a)");
        case BF::DestColor: return sel("fb_dst_color.rgb", "fb_dst_color.a");
        case BF::OneMinusDestColor: return sel("(1.0f - fb_dst_color.rgb)", "(1.0f - fb_dst_color.a)");
        case BF::SourceAlpha: return sel("final_color.aaa", "final_color.a");
        case BF::OneMinusSourceAlpha: return sel("(1.0f - final_color.aaa)", "(1.0f - final_color.a)");
        case BF::DestAlpha: return sel("fb_dst_color.aaa", "fb_dst_color.a");
        case BF::OneMinusDestAlpha: return sel("(1.0f - fb_dst_color.aaa)", "(1.0f - fb_dst_color.a)");
        case BF::ConstantColor: return sel("fs.blend_color.rgb", "fs.blend_color.a");
        case BF::OneMinusConstantColor: return sel("(1.0f - fs.blend_color.rgb)", "(1.0f - fs.blend_color.a)");
        case BF::ConstantAlpha: return sel("fs.blend_color.aaa", "fs.blend_color.a");
        case BF::OneMinusConstantAlpha: return sel("(1.0f - fs.blend_color.aaa)", "(1.0f - fs.blend_color.a)");
        case BF::SourceAlphaSaturate:
            return sel("float3(min(final_color.a, 1.0f - fb_dst_color.a))", "1.0f");
        default: return sel("float3(1.0f)", "1.0f");
        }
    }

    void WriteMinMaxBlend() {
        const auto& rgb = config.framebuffer.requested_rgb_blend;
        if (rgb.RequiresMinMaxEmulation()) {
            const char* fn =
                (rgb.eq == FramebufferRegs::BlendEquation::Min) ? "min" : "max";
            out += fmt::format("    final_color.rgb = {}(final_color.rgb * {}, fb_dst_color.rgb * {});\n",
                               fn, BlendFactorExpr(rgb.src_factor, false),
                               BlendFactorExpr(rgb.dst_factor, false));
        }
        const auto& a = config.framebuffer.requested_alpha_blend;
        if (a.RequiresMinMaxEmulation()) {
            const char* fn =
                (a.eq == FramebufferRegs::BlendEquation::Min) ? "min" : "max";
            out += fmt::format("    final_color.a = {}(final_color.a * {}, fb_dst_color.a * {});\n",
                               fn, BlendFactorExpr(a.src_factor, true),
                               BlendFactorExpr(a.dst_factor, true));
        }
    }

    void WriteLogicOp(bool has_fb_fetch) {
        if (config.framebuffer.alphablend_enable) return;
        using LO = FramebufferRegs::LogicOp;
        const auto op = config.framebuffer.logic_op.Value();
        if (op == LO::Copy) return;
        if (op == LO::Clear) {
            out += "    final_color = float4(0.0f);\n";
            return;
        }
        if (op == LO::Set) {
            out += "    final_color = float4(1.0f);\n";
            return;
        }
        if (op == LO::CopyInverted) {
            out += "    final_color = 1.0f - final_color;\n";
            return;
        }
        if (!has_fb_fetch) return;

        out += "    uint4 _s = uint4(round(saturate(final_color) * 255.0f));\n"
               "    uint4 _d = uint4(round(saturate(fb_dst_color) * 255.0f));\n"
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
        out += "    final_color = float4(_r) * (1.0f / 255.0f);\n";
    }

    FSConfig config;
    const UserConfig& user;
    const Profile& profile;
    std::string out;
};

} // namespace

GeneratedFragmentMSL GenerateFragmentShaderMSL(const FSConfig& config, const UserConfig& user,
                                               const Profile& profile) {
    MSLFragmentModule mod(config, user, profile);
    return mod.Generate();
}

} // namespace Metal::ShaderGen
