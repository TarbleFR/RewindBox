// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <optional>
#include <span>
#include <vector>

#include <nihstro/shader_bytecode.h>

#include "common/alignment.h"
#include "common/literals.h"
#include "common/logging/log.h"
#include "common/settings.h"
#include "core/core.h"
#include "core/loader/loader.h"
#include "core/memory.h"
#include "video_core/pica/pica_core.h"
#include "video_core/pica/shader_setup.h"
#include "video_core/rasterizer_cache/utils.h"
#include "video_core/renderer_metal/msl_fs_shader_gen.h"
#include "video_core/renderer_metal/mtl_instance.h"
#include "video_core/renderer_metal/mtl_rasterizer.h"
#include "video_core/renderer_metal/mtl_render_manager.h"
#include "video_core/renderer_metal/mtl_scheduler.h"
#include "video_core/renderer_metal/pica_to_mtl.h"
#include "video_core/renderer_metal/renderer_metal.h"

namespace Metal {

namespace {

using namespace Common::Literals;
using Pica::PipelineRegs;
using Pica::Shader::Generator::FSUniformData;
using Pica::Shader::Generator::VSPicaUniformData;
using Pica::Shader::Generator::VSUniformData;
using TriangleTopology = Pica::PipelineRegs::TriangleTopology;
using VideoCore::SurfaceType;

constexpr u64 STREAM_BUFFER_SIZE = 16_MiB;
constexpr u64 INDEX_BUFFER_SIZE = 2_MiB;
constexpr u64 UNIFORM_BUFFER_SIZE = 4_MiB;
constexpr u64 LUT_BUFFER_SIZE = 1_MiB;
constexpr u64 LUT_LF_BUFFER_SIZE = 8_MiB;

struct RawVSPicaUniforms {
    u32 b;
    u32 pad[3];
    std::array<std::array<u32, 4>, 4> i;
    std::array<std::array<f32, 4>, 96> f;
};
static_assert(sizeof(RawVSPicaUniforms) == sizeof(VSPicaUniformData),
              "VSPicaUniformData layout mismatch");

struct RawVSUniformData {
    u32 enable_clip1;
    u32 flip_viewport;
    f32 depth_scale;
    f32 depth_offset;
    std::array<f32, 4> clip_coef;
    u32 depth_map;
    u32 pad[3];
};
static_assert(sizeof(RawVSUniformData) == sizeof(VSUniformData),
              "VSUniformData layout mismatch");

using Vec4f = std::array<f32, 4>;

inline Vec4f MakeVec4(f32 x, f32 y, f32 z, f32 w) noexcept {
    return Vec4f{x, y, z, w};
}

inline f32 SelectComp(const Vec4f& v, nihstro::SwizzlePattern::Selector sel) noexcept {
    using Sel = nihstro::SwizzlePattern::Selector;
    switch (sel) {
    case Sel::x: return v[0];
    case Sel::y: return v[1];
    case Sel::z: return v[2];
    case Sel::w: return v[3];
    default: return 0.0f;
    }
}

inline bool EvalFinite(const Vec4f& v) noexcept {
    return std::isfinite(v[0]) && std::isfinite(v[1]) && std::isfinite(v[2]) && std::isfinite(v[3]);
}

inline bool EvalPicaVS(const Pica::ProgramCode& code, const Pica::SwizzleData& swizzles,
                       u32 main_offset, const RawVSPicaUniforms& uniforms,
                       const std::array<Vec4f, 16>& v_in, std::array<Vec4f, 16>& out_regs) noexcept {
    using nihstro::Instruction;
    using nihstro::OpCode;
    using nihstro::RegisterType;
    using nihstro::SourceRegister;
    using nihstro::SwizzlePattern;

    std::array<Vec4f, 16> tmp{};
    out_regs.fill(MakeVec4(0.0f, 0.0f, 0.0f, 1.0f));
    std::array<s32, 3> addr{0, 0, 0};
    std::array<bool, 2> cond{false, false};

    u32 steps = 0;
    constexpr u32 kMaxSteps = 1024u;
    constexpr u32 kMaxDepth = 8u;

    auto pica_mul = [](f32 a, f32 b) noexcept -> f32 {
        return (a == 0.0f || b == 0.0f) ? 0.0f : (a * b);
    };

    auto read_src = [&](const SourceRegister& src_reg, u32 addr_idx) -> std::optional<Vec4f> {
        const u32 idx = static_cast<u32>(src_reg.GetIndex());
        switch (src_reg.GetRegisterType()) {
        case RegisterType::Input:
            return v_in[idx & 0xFu];
        case RegisterType::Temporary:
            return tmp[idx & 0xFu];
        case RegisterType::FloatUniform: {
            s32 fidx = static_cast<s32>(idx);
            if (addr_idx >= 1u && addr_idx <= 3u) {
                fidx += addr[addr_idx - 1u];
            } else if (addr_idx != 0u) {
                return std::nullopt;
            }
            return (fidx >= 0 && fidx < 96) ? uniforms.f[fidx]
                                            : MakeVec4(1.0f, 1.0f, 1.0f, 1.0f);
        }
        default:
            return MakeVec4(0.0f, 0.0f, 0.0f, 0.0f);
        }
    };

    auto eval_swz = [](const Vec4f& v, const SwizzlePattern& swz, u32 src_num, bool neg) -> Vec4f {
        Vec4f r{};
        const f32 s = neg ? -1.0f : 1.0f;
        for (int c = 0; c < 4; ++c) {
            SwizzlePattern::Selector sel = SwizzlePattern::Selector::x;
            if (src_num == 1u) sel = swz.GetSelectorSrc1(c);
            else if (src_num == 2u) sel = swz.GetSelectorSrc2(c);
            else sel = swz.GetSelectorSrc3(c);
            r[c] = s * SelectComp(v, sel);
        }
        return r;
    };

    auto write_dest = [&](const nihstro::DestRegister& dest_reg, const SwizzlePattern& swz,
                          const Vec4f& val) -> bool {
        const u32 idx = static_cast<u32>(dest_reg.GetIndex()) & 0xFu;
        Vec4f* dst = nullptr;
        switch (dest_reg.GetRegisterType()) {
        case RegisterType::Output:
            dst = &out_regs[idx];
            break;
        case RegisterType::Temporary:
            dst = &tmp[idx];
            break;
        default:
            return false;
        }
        for (int c = 0; c < 4; ++c) {
            if (swz.DestComponentEnabled(c)) {
                (*dst)[c] = val[c];
            }
        }
        return true;
    };

    auto eval_cmp = [](f32 a, f32 b, Instruction::Common::CompareOpType::Op op,
                       bool& out) noexcept -> bool {
        using CmpOp = Instruction::Common::CompareOpType::Op;
        switch (op) {
        case CmpOp::Equal: out = (a == b); return true;
        case CmpOp::NotEqual: out = (a != b); return true;
        case CmpOp::LessThan: out = (a < b); return true;
        case CmpOp::LessEqual: out = (a <= b); return true;
        case CmpOp::GreaterThan: out = (a > b); return true;
        case CmpOp::GreaterEqual: out = (a >= b); return true;
        default: return false;
        }
    };

    auto eval_cond = [&](Instruction::FlowControlType fc) noexcept -> bool {
        using Op = Instruction::FlowControlType::Op;
        const bool rx = fc.refx.Value() ? cond[0] : !cond[0];
        const bool ry = fc.refy.Value() ? cond[1] : !cond[1];
        switch (fc.op) {
        case Op::JustX: return rx;
        case Op::JustY: return ry;
        case Op::Or: return rx || ry;
        case Op::And: return rx && ry;
        default: return false;
        }
    };

    // Return codes: 0 = continue/return, 1 = END, -1 = unsupported/bail
    auto exec_range = [&](auto&& self, u32 begin, u32 end, u32 depth) -> int {
        if (depth > kMaxDepth || begin > end || end > code.size()) {
            return -1;
        }
        u32 pc = begin;
        while (pc < end) {
            if (++steps > kMaxSteps) {
                return -1;
            }
            const Instruction instr = {code[pc]};
            const auto op = instr.opcode.Value();
            const auto info = op.GetInfo();
            const u32 swz_idx = (info.type == OpCode::Type::MultiplyAdd)
                                    ? instr.mad.operand_desc_id
                                    : instr.common.operand_desc_id;
            if (info.type == OpCode::Type::Arithmetic || info.type == OpCode::Type::MultiplyAdd) {
                if (swz_idx >= swizzles.size()) {
                    return -1;
                }
            }
            const SwizzlePattern swz = (swz_idx < swizzles.size()) ? SwizzlePattern{swizzles[swz_idx]}
                                                                   : SwizzlePattern{};

            if (info.type == OpCode::Type::Arithmetic) {
                const bool inv = (info.subtype & OpCode::Info::SrcInversed) != 0;
                const auto eff = op.EffectiveOpCode();
                const auto s1_raw = read_src(instr.common.GetSrc1(inv),
                                             !inv ? instr.common.address_register_index : 0u);
                if (!s1_raw) return -1;
                const Vec4f s1 = eval_swz(*s1_raw, swz, 1u, swz.negate_src1);
                if (eff == OpCode::Id::MOVA) {
                    if (swz.DestComponentEnabled(0)) {
                        if (!std::isfinite(s1[0])) return -1;
                        addr[0] = static_cast<s32>(s1[0]);
                    }
                    if (swz.DestComponentEnabled(1)) {
                        if (!std::isfinite(s1[1])) return -1;
                        addr[1] = static_cast<s32>(s1[1]);
                    }
                    ++pc;
                    continue;
                }
                Vec4f s2{};
                if (eff != OpCode::Id::MOV && eff != OpCode::Id::FLR &&
                    eff != OpCode::Id::RCP && eff != OpCode::Id::RSQ &&
                    eff != OpCode::Id::EX2 && eff != OpCode::Id::LG2) {
                    const auto s2_raw = read_src(instr.common.GetSrc2(inv),
                                                 inv ? instr.common.address_register_index : 0u);
                    if (!s2_raw) return -1;
                    s2 = eval_swz(*s2_raw, swz, 2u, swz.negate_src2);
                }
                if (eff == OpCode::Id::CMP) {
                    bool cx = false;
                    bool cy = false;
                    if (!eval_cmp(s1[0], s2[0], instr.common.compare_op.x.Value(), cx) ||
                        !eval_cmp(s1[1], s2[1], instr.common.compare_op.y.Value(), cy)) {
                        return -1;
                    }
                    cond[0] = cx;
                    cond[1] = cy;
                    ++pc;
                    continue;
                }
                Vec4f res{};
                switch (eff) {
                case OpCode::Id::MOV: res = s1; break;
                case OpCode::Id::ADD:
                    for (int c = 0; c < 4; ++c) res[c] = s1[c] + s2[c];
                    break;
                case OpCode::Id::MUL:
                    for (int c = 0; c < 4; ++c) res[c] = pica_mul(s1[c], s2[c]);
                    break;
                case OpCode::Id::FLR:
                    for (int c = 0; c < 4; ++c) res[c] = std::floor(s1[c]);
                    break;
                case OpCode::Id::MAX:
                    for (int c = 0; c < 4; ++c) res[c] = (s1[c] > s2[c]) ? s1[c] : s2[c];
                    break;
                case OpCode::Id::MIN:
                    for (int c = 0; c < 4; ++c) res[c] = (s1[c] < s2[c]) ? s1[c] : s2[c];
                    break;
                case OpCode::Id::DP3: {
                    const f32 d = pica_mul(s1[0], s2[0]) + pica_mul(s1[1], s2[1]) +
                                  pica_mul(s1[2], s2[2]);
                    res = MakeVec4(d, d, d, d);
                    break;
                }
                case OpCode::Id::DP4: {
                    const f32 d = pica_mul(s1[0], s2[0]) + pica_mul(s1[1], s2[1]) +
                                  pica_mul(s1[2], s2[2]) + pica_mul(s1[3], s2[3]);
                    res = MakeVec4(d, d, d, d);
                    break;
                }
                case OpCode::Id::DPH:
                case OpCode::Id::DPHI: {
                    const f32 d = pica_mul(s1[0], s2[0]) + pica_mul(s1[1], s2[1]) +
                                  pica_mul(s1[2], s2[2]) + s2[3];
                    res = MakeVec4(d, d, d, d);
                    break;
                }
                case OpCode::Id::RCP:
                    if (s1[0] == 0.0f) {
                        ++pc;
                        continue;
                    }
                    res = MakeVec4(1.0f / s1[0], 1.0f / s1[0], 1.0f / s1[0], 1.0f / s1[0]);
                    break;
                case OpCode::Id::RSQ:
                    if (s1[0] <= 0.0f) {
                        ++pc;
                        continue;
                    }
                    {
                        const f32 r = 1.0f / std::sqrt(s1[0]);
                        res = MakeVec4(r, r, r, r);
                    }
                    break;
                case OpCode::Id::EX2: {
                    const f32 v = std::exp2(s1[0]);
                    res = MakeVec4(v, v, v, v);
                    break;
                }
                case OpCode::Id::LG2: {
                    if (s1[0] <= 0.0f) {
                        ++pc;
                        continue;
                    }
                    const f32 v = std::log2(s1[0]);
                    res = MakeVec4(v, v, v, v);
                    break;
                }
                case OpCode::Id::SGE:
                case OpCode::Id::SGEI:
                    for (int c = 0; c < 4; ++c) res[c] = (s1[c] >= s2[c]) ? 1.0f : 0.0f;
                    break;
                case OpCode::Id::SLT:
                case OpCode::Id::SLTI:
                    for (int c = 0; c < 4; ++c) res[c] = (s1[c] < s2[c]) ? 1.0f : 0.0f;
                    break;
                default:
                    return -1;
                }
                if (!write_dest(instr.common.dest.Value(), swz, res)) {
                    return -1;
                }
                ++pc;
                continue;
            }

            if (info.type == OpCode::Type::MultiplyAdd) {
                const bool inv = (op.EffectiveOpCode() == OpCode::Id::MADI);
                const auto s1_raw = read_src(instr.mad.GetSrc1(inv), 0u);
                const auto s2_raw = read_src(instr.mad.GetSrc2(inv),
                                             !inv ? instr.mad.address_register_index : 0u);
                const auto s3_raw = read_src(instr.mad.GetSrc3(inv),
                                             inv ? instr.mad.address_register_index : 0u);
                if (!s1_raw || !s2_raw || !s3_raw) return -1;
                const Vec4f s1 = eval_swz(*s1_raw, swz, 1u, swz.negate_src1);
                const Vec4f s2 = eval_swz(*s2_raw, swz, 2u, swz.negate_src2);
                const Vec4f s3 = eval_swz(*s3_raw, swz, 3u, swz.negate_src3);
                Vec4f res{};
                for (int c = 0; c < 4; ++c) {
                    res[c] = pica_mul(s1[c], s2[c]) + s3[c];
                }
                if (!write_dest(instr.mad.dest.Value(), swz, res)) {
                    return -1;
                }
                ++pc;
                continue;
            }

            switch (op) {
            case OpCode::Id::NOP:
                ++pc;
                break;
            case OpCode::Id::END:
                return 1;
            case OpCode::Id::CALL:
            case OpCode::Id::CALLU:
            case OpCode::Id::CALLC: {
                bool take = true;
                if (op == OpCode::Id::CALLU) {
                    const u32 b_id = instr.flow_control.bool_uniform_id;
                    if (b_id >= 32u) return -1;
                    take = (uniforms.b & (1u << b_id)) != 0u;
                } else if (op == OpCode::Id::CALLC) {
                    take = eval_cond(instr.flow_control);
                }
                if (take) {
                    const u32 b = instr.flow_control.dest_offset;
                    const u32 len = instr.flow_control.num_instructions;
                    if (b > code.size() || len > code.size() - b) return -1;
                    const int rc = self(self, b, b + len, depth + 1u);
                    if (rc != 0) return rc;
                }
                ++pc;
                break;
            }
            case OpCode::Id::IFU:
            case OpCode::Id::IFC: {
                bool take = false;
                if (op == OpCode::Id::IFU) {
                    const u32 b_id = instr.flow_control.bool_uniform_id;
                    if (b_id >= 32u) return -1;
                    take = (uniforms.b & (1u << b_id)) != 0u;
                } else {
                    take = eval_cond(instr.flow_control);
                }
                const u32 dest_off = instr.flow_control.dest_offset;
                const u32 else_len = instr.flow_control.num_instructions;
                if (dest_off <= pc || dest_off > code.size() || else_len > code.size() - dest_off) {
                    return -1;
                }
                int rc = 0;
                if (take) {
                    rc = self(self, pc + 1u, dest_off, depth + 1u);
                } else if (else_len != 0u) {
                    rc = self(self, dest_off, dest_off + else_len, depth + 1u);
                }
                if (rc != 0) return rc;
                pc = dest_off + else_len;
                break;
            }
            case OpCode::Id::LOOP: {
                const u32 iu_id = instr.flow_control.int_uniform_id.Value();
                const u32 loop_end = instr.flow_control.dest_offset;
                if (iu_id >= 4u || loop_end < pc || loop_end >= code.size()) {
                    return -1;
                }
                const u32 count = uniforms.i[iu_id][0];
                if (count > 255u) return -1;
                addr[2] = static_cast<s32>(uniforms.i[iu_id][1]);
                for (u32 lc = 0u; lc <= count; ++lc) {
                    const int rc = self(self, pc + 1u, loop_end + 1u, depth + 1u);
                    if (rc != 0) return rc;
                    addr[2] += static_cast<s32>(uniforms.i[iu_id][2]);
                }
                pc = loop_end + 1u;
                break;
            }
            case OpCode::Id::JMPU:
            case OpCode::Id::JMPC: {
                bool take = false;
                if (op == OpCode::Id::JMPU) {
                    const u32 b_id = instr.flow_control.bool_uniform_id;
                    if (b_id >= 32u) return -1;
                    take = (uniforms.b & (1u << b_id)) != 0u;
                    if ((instr.flow_control.num_instructions & 1u) != 0u) {
                        take = !take;
                    }
                } else {
                    take = eval_cond(instr.flow_control);
                }
                if (take) {
                    const u32 dst = instr.flow_control.dest_offset;
                    if (dst >= code.size() || (depth > 0u && (dst < begin || dst >= end))) {
                        return -1;
                    }
                    pc = dst;
                } else {
                    ++pc;
                }
                break;
            }
            default:
                return -1;
            }
        }
        return 0;
    };

    return exec_range(exec_range, main_offset, static_cast<u32>(code.size()), 0u) >= 0;
}

inline bool GetRequiredClearExtent(const Surface* surf, u32 level, u32& out_w, u32& out_h) noexcept {
    if (!surf || surf->IsCustom() || surf->texture_type != VideoCore::TextureType::Texture2D ||
        level != 0u || surf->levels != 1u) {
        return false;
    }
    if (surf->width == 256u && (surf->height == 512u || surf->height == 416u) &&
        !surf->has_upper_pad_write) {
        out_w = 240u * surf->res_scale;
        out_h = 400u * surf->res_scale;
        return out_w > 0u && out_h > 0u;
    }
    if (surf->width == 128u && surf->height == 256u && !surf->has_upper_pad_write) {
        out_w = 120u * surf->res_scale;
        out_h = 200u * surf->res_scale;
        return out_w > 0u && out_h > 0u;
    }
    out_w = surf->GetScaledWidth();
    out_h = surf->GetScaledHeight();
    return out_w > 0u && out_h > 0u;
}

struct Pt2f {
    f32 x{0.0f};
    f32 y{0.0f};
};

inline f32 EdgeCross(const Pt2f& a, const Pt2f& b, const Pt2f& p) noexcept {
    return (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x);
}

inline bool SamePt(const Pt2f& a, const Pt2f& b, f32 tol = 1e-2f) noexcept {
    return std::fabs(a.x - b.x) <= tol && std::fabs(a.y - b.y) <= tol;
}

inline bool TriSurvivesCulling(const Pt2f& a, const Pt2f& b, const Pt2f& c,
                               MTLCullMode cull_mode, MTLWinding front_face) noexcept {
    const f32 area2 = EdgeCross(a, b, c);
    if (std::fabs(area2) <= 1e-3f) {
        return false;
    }
    if (cull_mode == MTLCullModeNone) {
        return true;
    }
    // Screen coordinates have Y downward, so area2 > 0 is CW and area2 < 0 is CCW.
    const bool is_front = (front_face == MTLWindingClockwise) ? (area2 > 0.0f) : (area2 < 0.0f);
    return (cull_mode == MTLCullModeBack) ? is_front : !is_front;
}

inline bool PointInConvexPoly(const Pt2f* poly, std::size_t n, const Pt2f& p,
                              f32 tol = 1e-2f) noexcept {
    f32 sign = 0.0f;
    for (std::size_t i = 0; i < n; ++i) {
        const Pt2f& a = poly[i];
        const Pt2f& b = poly[(i + 1u) % n];
        const f32 edge_len = std::hypot(b.x - a.x, b.y - a.y);
        if (edge_len <= 1e-4f) {
            return false;
        }
        const f32 d = EdgeCross(a, b, p) / edge_len;
        if (sign == 0.0f) {
            const Pt2f& c = poly[(i + 2u) % n];
            const f32 turn = EdgeCross(a, b, c);
            if (std::fabs(turn) <= 1e-3f) return false;
            sign = (turn > 0.0f) ? 1.0f : -1.0f;
        }
        if (d * sign < -tol) {
            return false;
        }
    }
    return true;
}

inline bool ConvexQuadCoversSubRect(const std::array<Pt2f, 4>& q, f32 x0, f32 y0, f32 x1, f32 y1,
                                    f32 tol = 1e-2f) noexcept {
    f32 sign = 0.0f;
    for (std::size_t i = 0; i < 4u; ++i) {
        const f32 turn = EdgeCross(q[i], q[(i + 1u) % 4u], q[(i + 2u) % 4u]);
        if (std::fabs(turn) <= 1e-3f) {
            return false;
        }
        if (sign == 0.0f) {
            sign = (turn > 0.0f) ? 1.0f : -1.0f;
        } else if (turn * sign <= 0.0f) {
            return false;
        }
    }
    const std::array<Pt2f, 4> corners{Pt2f{x0, y0}, Pt2f{x1, y0}, Pt2f{x1, y1}, Pt2f{x0, y1}};
    for (const auto& c : corners) {
        if (!PointInConvexPoly(q.data(), 4u, c, tol)) {
            return false;
        }
    }
    return true;
}

inline bool TwoTrisCoverSubRect(const std::array<Pt2f, 3>& t0, const std::array<Pt2f, 3>& t1,
                                f32 x0, f32 y0, f32 x1, f32 y1, f32 tol = 1e-2f) noexcept {
    // Match the two vertices forming the shared diagonal between t0 and t1.
    for (int i0 = 0; i0 < 3; ++i0) {
        for (int j0 = i0 + 1; j0 < 3; ++j0) {
            const int k0 = 3 - i0 - j0;
            for (int i1 = 0; i1 < 3; ++i1) {
                for (int j1 = 0; j1 < 3; ++j1) {
                    if (i1 == j1) continue;
                    const int k1 = 3 - i1 - j1;
                    if (SamePt(t0[i0], t1[i1], tol) && SamePt(t0[j0], t1[j1], tol)) {
                        const Pt2f& a = t0[i0];
                        const Pt2f& b = t0[j0];
                        const Pt2f& c = t0[k0];
                        const Pt2f& d = t1[k1];
                        const f32 side_c = EdgeCross(a, b, c);
                        const f32 side_d = EdgeCross(a, b, d);
                        if (side_c * side_d >= -1e-3f) {
                            continue;
                        }
                        const std::array<Pt2f, 4> quad{a, c, b, d};
                        if (ConvexQuadCoversSubRect(quad, x0, y0, x1, y1, tol)) {
                            return true;
                        }
                    }
                }
            }
        }
    }
    return false;
}

struct Poly2D {
    std::array<Pt2f, 16> pts{};
    u8 count{0};
};

inline f32 PolySignedArea2(const Pt2f* pts, u32 n) noexcept {
    if (n < 3u) {
        return 0.0f;
    }
    f32 acc = 0.0f;
    for (u32 i = 1u; i + 1u < n; ++i) {
        acc += EdgeCross(pts[0], pts[i], pts[i + 1u]);
    }
    return acc;
}

template <typename EvalDist>
inline u32 ClipPoly4D(const Vec4f* in_pts, u32 in_n, Vec4f* out_pts, u32 max_out,
                      EvalDist&& dist_fn) noexcept {
    if (in_n < 3u) {
        return 0u;
    }
    u32 out_n = 0u;
    auto push_v = [&](const Vec4f& v) noexcept {
        if (out_n >= max_out) {
            return;
        }
        if (out_n > 0u) {
            const Vec4f& last = out_pts[out_n - 1u];
            if (std::fabs(v[0] - last[0]) <= 1e-6f && std::fabs(v[1] - last[1]) <= 1e-6f &&
                std::fabs(v[2] - last[2]) <= 1e-6f && std::fabs(v[3] - last[3]) <= 1e-6f) {
                return;
            }
        }
        out_pts[out_n++] = v;
    };
    Vec4f prev = in_pts[in_n - 1u];
    f32 prev_d = dist_fn(prev);
    for (u32 i = 0u; i < in_n; ++i) {
        const Vec4f cur = in_pts[i];
        const f32 cur_d = dist_fn(cur);
        const bool prev_in = (prev_d >= 0.0f);
        const bool cur_in = (cur_d >= 0.0f);
        if (prev_in != cur_in) {
            const f32 denom = prev_d - cur_d;
            if (std::fabs(denom) > 1e-12f) {
                const f32 t = std::clamp(prev_d / denom, 0.0f, 1.0f);
                push_v(MakeVec4(prev[0] + t * (cur[0] - prev[0]),
                                prev[1] + t * (cur[1] - prev[1]),
                                prev[2] + t * (cur[2] - prev[2]),
                                prev[3] + t * (cur[3] - prev[3])));
            }
        }
        if (cur_in) {
            push_v(cur);
        }
        prev = cur;
        prev_d = cur_d;
    }
    if (out_n > 1u &&
        std::fabs(out_pts[0][0] - out_pts[out_n - 1u][0]) <= 1e-6f &&
        std::fabs(out_pts[0][1] - out_pts[out_n - 1u][1]) <= 1e-6f &&
        std::fabs(out_pts[0][2] - out_pts[out_n - 1u][2]) <= 1e-6f &&
        std::fabs(out_pts[0][3] - out_pts[out_n - 1u][3]) <= 1e-6f) {
        --out_n;
    }
    return out_n;
}

inline Poly2D ClipPoly2D(const Poly2D& in, f32 nx, f32 ny, f32 c, bool& overflow) noexcept {
    Poly2D out{};
    if (in.count < 3u) {
        return out;
    }
    auto push_pt = [&](const Pt2f& p) noexcept {
        if (out.count > 0u) {
            const Pt2f& last = out.pts[out.count - 1u];
            if (std::fabs(p.x - last.x) <= 1e-4f && std::fabs(p.y - last.y) <= 1e-4f) {
                return;
            }
        }
        if (out.count >= out.pts.size()) {
            overflow = true;
            return;
        }
        out.pts[out.count++] = p;
    };
    Pt2f prev = in.pts[in.count - 1u];
    f32 prev_d = nx * prev.x + ny * prev.y + c;
    for (u32 i = 0u; i < in.count; ++i) {
        const Pt2f cur = in.pts[i];
        const f32 cur_d = nx * cur.x + ny * cur.y + c;
        const bool prev_in = (prev_d >= 0.0f);
        const bool cur_in = (cur_d >= 0.0f);
        if (prev_in != cur_in) {
            const f32 denom = prev_d - cur_d;
            if (std::fabs(denom) > 1e-12f) {
                const f32 t = std::clamp(prev_d / denom, 0.0f, 1.0f);
                push_pt(Pt2f{prev.x + t * (cur.x - prev.x), prev.y + t * (cur.y - prev.y)});
            }
        }
        if (cur_in) {
            push_pt(cur);
        }
        prev = cur;
        prev_d = cur_d;
    }
    if (out.count > 1u &&
        std::fabs(out.pts[0].x - out.pts[out.count - 1u].x) <= 1e-4f &&
        std::fabs(out.pts[0].y - out.pts[out.count - 1u].y) <= 1e-4f) {
        --out.count;
    }
    return out;
}

inline Poly2D ClipPoly2DToRect(const Poly2D& in, f32 x0, f32 y0, f32 x1, f32 y1,
                               bool& overflow) noexcept {
    Poly2D p = ClipPoly2D(in, 1.0f, 0.0f, -x0, overflow);
    if (p.count < 3u || overflow) return Poly2D{};
    p = ClipPoly2D(p, -1.0f, 0.0f, x1, overflow);
    if (p.count < 3u || overflow) return Poly2D{};
    p = ClipPoly2D(p, 0.0f, 1.0f, -y0, overflow);
    if (p.count < 3u || overflow) return Poly2D{};
    p = ClipPoly2D(p, 0.0f, -1.0f, y1, overflow);
    if (p.count < 3u || overflow) return Poly2D{};
    return p;
}

bool BlendFactorReadsSourceAlpha(Pica::FramebufferRegs::BlendFactor f) noexcept {
    using BF = Pica::FramebufferRegs::BlendFactor;
    return f == BF::SourceAlpha || f == BF::OneMinusSourceAlpha || f == BF::SourceAlphaSaturate;
}

u8 RoundUnitToU8(f32 v) noexcept {
    const f32 clamped = std::clamp(v, 0.0f, 1.0f);
    return static_cast<u8>(std::clamp<s32>(static_cast<s32>(std::rint(clamped * 255.0f)), 0, 255));
}

u8 FloorUnitToU8(f32 v) noexcept {
    const f32 clamped = std::clamp(v - 1e-4f, 0.0f, 1.0f);
    return static_cast<u8>(std::clamp<s32>(static_cast<s32>(std::floor(clamped * 255.0f)), 0, 255));
}

u8 CeilUnitToU8(f32 v) noexcept {
    const f32 clamped = std::clamp(v + 1e-4f, 0.0f, 1.0f);
    return static_cast<u8>(std::clamp<s32>(static_cast<s32>(std::ceil(clamped * 255.0f)), 0, 255));
}

struct AlphaRange {
    u8 lo{0};
    u8 hi{255};

    constexpr bool IsExact() const noexcept { return lo == hi; }
    static constexpr AlphaRange Exact(u8 v) noexcept { return AlphaRange{v, v}; }
    static constexpr AlphaRange Full() noexcept { return AlphaRange{0u, 255u}; }
};

enum class AlphaTestEval : u8 {
    Dynamic,
    AlwaysPass,
    AlwaysFail,
};

bool IsOpaquePicaTextureFormat(Pica::TexturingRegs::TextureFormat fmt) noexcept {
    using TexFmt = Pica::TexturingRegs::TextureFormat;
    return fmt == TexFmt::ETC1 || fmt == TexFmt::RG8 || fmt == TexFmt::RGB8 ||
           fmt == TexFmt::RGB565 || fmt == TexFmt::I8 || fmt == TexFmt::I4;
}

Pica::FramebufferRegs::BlendFactor SimplifyConstBlendFactor(
    Pica::FramebufferRegs::BlendFactor f, bool is_alpha_channel, std::optional<u8> const_src_a,
    bool dst_alpha_is_one, u32 blend_const_raw) noexcept {
    using BF = Pica::FramebufferRegs::BlendFactor;
    const u32 bc_r = blend_const_raw & 0xFFu;
    const u32 bc_g = (blend_const_raw >> 8u) & 0xFFu;
    const u32 bc_b = (blend_const_raw >> 16u) & 0xFFu;
    const u32 bc_a = (blend_const_raw >> 24u) & 0xFFu;
    switch (f) {
    case BF::SourceAlpha:
        if (const_src_a.has_value()) {
            if (*const_src_a == 255u) return BF::One;
            if (*const_src_a == 0u) return BF::Zero;
        }
        return f;
    case BF::OneMinusSourceAlpha:
        if (const_src_a.has_value()) {
            if (*const_src_a == 255u) return BF::Zero;
            if (*const_src_a == 0u) return BF::One;
        }
        return f;
    case BF::SourceAlphaSaturate:
        if (is_alpha_channel) return BF::One;
        if ((const_src_a.has_value() && *const_src_a == 0u) || dst_alpha_is_one) {
            return BF::Zero;
        }
        if (const_src_a.has_value() && *const_src_a == 255u) {
            return BF::OneMinusDestAlpha;
        }
        return f;
    case BF::DestAlpha:
        return dst_alpha_is_one ? BF::One : f;
    case BF::OneMinusDestAlpha:
        return dst_alpha_is_one ? BF::Zero : f;
    case BF::ConstantAlpha:
        if (bc_a == 255u) return BF::One;
        if (bc_a == 0u) return BF::Zero;
        return f;
    case BF::OneMinusConstantAlpha:
        if (bc_a == 255u) return BF::Zero;
        if (bc_a == 0u) return BF::One;
        return f;
    case BF::ConstantColor:
        if (is_alpha_channel) {
            if (bc_a == 255u) return BF::One;
            if (bc_a == 0u) return BF::Zero;
        } else {
            if (bc_r == 255u && bc_g == 255u && bc_b == 255u) return BF::One;
            if (bc_r == 0u && bc_g == 0u && bc_b == 0u) return BF::Zero;
        }
        return f;
    case BF::OneMinusConstantColor:
        if (is_alpha_channel) {
            if (bc_a == 255u) return BF::Zero;
            if (bc_a == 0u) return BF::One;
        } else {
            if (bc_r == 255u && bc_g == 255u && bc_b == 255u) return BF::Zero;
            if (bc_r == 0u && bc_g == 0u && bc_b == 0u) return BF::One;
        }
        return f;
    default:
        return f;
    }
}

void FoldConstantBlending(BlendingState& bl, std::optional<u8> const_src_a, bool dst_alpha_is_one,
                          u32 blend_const_raw) noexcept {
    if (bl.blend_enable == 0 || bl.rgb_blend_emulation != 0 || bl.alpha_blend_emulation != 0) {
        return;
    }
    using BF = Pica::FramebufferRegs::BlendFactor;
    using BE = Pica::FramebufferRegs::BlendEquation;
    const auto rgb_eq = bl.color_blend_eq.Value();
    const auto a_eq = bl.alpha_blend_eq.Value();
    const auto s_rgb = SimplifyConstBlendFactor(bl.src_color_blend_factor, false, const_src_a,
                                                dst_alpha_is_one, blend_const_raw);
    const auto d_rgb = SimplifyConstBlendFactor(bl.dst_color_blend_factor, false, const_src_a,
                                                dst_alpha_is_one, blend_const_raw);
    const auto s_a = SimplifyConstBlendFactor(bl.src_alpha_blend_factor, true, const_src_a,
                                              dst_alpha_is_one, blend_const_raw);
    const auto d_a = SimplifyConstBlendFactor(bl.dst_alpha_blend_factor, true, const_src_a,
                                              dst_alpha_is_one, blend_const_raw);

    // Preserve-dst mask clear (ONLY Add or ReverseSubtract, NEVER Subtract).
    if ((rgb_eq == BE::Add || rgb_eq == BE::ReverseSubtract) && s_rgb == BF::Zero &&
        d_rgb == BF::One) {
        bl.color_write_mask &= ~0x7u;
    }
    if ((a_eq == BE::Add || a_eq == BE::ReverseSubtract) && s_a == BF::Zero && d_a == BF::One) {
        bl.color_write_mask &= ~0x8u;
    }

    // Overwrite-src check (ONLY Add or Subtract, NEVER ReverseSubtract).
    const bool rgb_overwrite =
        (rgb_eq == BE::Add || rgb_eq == BE::Subtract) && s_rgb == BF::One && d_rgb == BF::Zero;
    const bool alpha_overwrite =
        (a_eq == BE::Add || a_eq == BE::Subtract) && s_a == BF::One && d_a == BF::Zero;

    const u16 mask = dst_alpha_is_one ? static_cast<u16>(bl.color_write_mask & 0x7u)
                                      : bl.color_write_mask;
    const bool rgb_written = (mask & 0x7u) != 0u;
    const bool alpha_written = (mask & 0x8u) != 0u;
    if (mask == 0u || ((!rgb_written || rgb_overwrite) && (!alpha_written || alpha_overwrite))) {
        bl.blend_enable = 0;
        // CRITICAL: reset logic_op so a stale LogicOp::NoOp from a prior draw cannot zero out
        // GetFinalColorWriteMask() once blend_enable becomes 0.
        bl.logic_op = Pica::FramebufferRegs::LogicOp::Copy;
    }
}

AlphaRange EvaluateTevAlphaInterval(const Pica::RegsInternal& regs,
                                    const std::array<AlphaRange, 3>& tex_alpha,
                                    AlphaRange primary_alpha = AlphaRange::Full()) noexcept {
    using TexturingRegs = Pica::TexturingRegs;
    using Op = TexturingRegs::TevStageConfig::Operation;
    using Src = TexturingRegs::TevStageConfig::Source;
    using AMod = TexturingRegs::TevStageConfig::AlphaModifier;

    const auto tev_stages = regs.texturing.GetTevStages();
    const bool light_on = (regs.lighting.disable == 0);
    const bool prim_a_dyn = light_on && (regs.lighting.config0.enable_primary_alpha != 0);
    const bool sec_a_dyn = light_on && (regs.lighting.config0.enable_secondary_alpha != 0);

    AlphaRange cur_a = AlphaRange::Exact(0u);
    AlphaRange buf_a = AlphaRange::Exact(0u);
    AlphaRange next_buf_a = AlphaRange::Exact(
        static_cast<u8>((regs.texturing.tev_combiner_buffer_color.raw >> 24u) & 0xFFu));

    const auto to_f = [](u8 x) noexcept -> f32 { return static_cast<f32>(x) / 255.0f; };
    const auto make_range = [](f32 flo, f32 fhi, bool exact) noexcept -> AlphaRange {
        if (exact) {
            const u8 v = RoundUnitToU8(flo);
            return AlphaRange::Exact(v);
        }
        const u8 lo = FloorUnitToU8(flo);
        const u8 hi = CeilUnitToU8(fhi);
        return AlphaRange{lo, std::max(lo, hi)};
    };

    for (u32 i = 0; i < 6 && i < tev_stages.size(); ++i) {
        const auto& stage = tev_stages[i];
        if (stage.color_op == Op::Dot3_RGBA) {
            cur_a = AlphaRange::Full();
        } else {
            const auto resolve_src = [&](Src raw, AMod mod) -> AlphaRange {
                if (mod != AMod::SourceAlpha && mod != AMod::OneMinusSourceAlpha) {
                    return AlphaRange::Full();
                }
                const Src eff = (i == 0 && raw == Src::Previous) ? stage.alpha_source3.Value() : raw;
                AlphaRange v = AlphaRange::Full();
                switch (eff) {
                case Src::Constant:
                    v = AlphaRange::Exact(static_cast<u8>(stage.const_a));
                    break;
                case Src::PrimaryColor:
                    v = primary_alpha;
                    break;
                case Src::PrimaryFragmentColor:
                    v = !light_on ? AlphaRange::Exact(0u)
                                  : (prim_a_dyn ? AlphaRange::Full() : AlphaRange::Exact(255u));
                    break;
                case Src::SecondaryFragmentColor:
                    v = !light_on ? AlphaRange::Exact(0u)
                                  : (sec_a_dyn ? AlphaRange::Full() : AlphaRange::Exact(255u));
                    break;
                case Src::Texture0:
                    v = tex_alpha[0];
                    break;
                case Src::Texture1:
                    v = tex_alpha[1];
                    break;
                case Src::Texture2:
                    v = tex_alpha[2];
                    break;
                case Src::Previous:
                    v = cur_a;
                    break;
                case Src::PreviousBuffer:
                    v = buf_a;
                    break;
                default:
                    v = AlphaRange::Full();
                    break;
                }
                if (mod == AMod::OneMinusSourceAlpha) {
                    return AlphaRange{static_cast<u8>(255u - v.hi),
                                      static_cast<u8>(255u - v.lo)};
                }
                return v;
            };

            const AlphaRange a1 = resolve_src(stage.alpha_source1, stage.alpha_modifier1);
            const AlphaRange a2 = resolve_src(stage.alpha_source2, stage.alpha_modifier2);
            const AlphaRange a3 = resolve_src(stage.alpha_source3, stage.alpha_modifier3);
            AlphaRange res = AlphaRange::Full();

            switch (stage.alpha_op) {
            case Op::Replace:
                res = a1;
                break;
            case Op::Modulate:
                if (a1.hi == 0u || a2.hi == 0u) {
                    res = AlphaRange::Exact(0u);
                } else if (a1.lo == 255u) {
                    res = a2;
                } else if (a2.lo == 255u) {
                    res = a1;
                } else {
                    const bool exact = a1.IsExact() && a2.IsExact();
                    res = make_range(to_f(a1.lo) * to_f(a2.lo), to_f(a1.hi) * to_f(a2.hi), exact);
                }
                break;
            case Op::Add:
                if (a1.lo == 255u || a2.lo == 255u) {
                    res = AlphaRange::Exact(255u);
                } else if (a1.hi == 0u) {
                    res = a2;
                } else if (a2.hi == 0u) {
                    res = a1;
                } else {
                    res = AlphaRange{
                        static_cast<u8>(std::min<u32>(255u, static_cast<u32>(a1.lo) + a2.lo)),
                        static_cast<u8>(std::min<u32>(255u, static_cast<u32>(a1.hi) + a2.hi)),
                    };
                }
                break;
            case Op::AddSigned: {
                const bool exact = a1.IsExact() && a2.IsExact();
                res = make_range(to_f(a1.lo) + to_f(a2.lo) - 0.5f,
                                 to_f(a1.hi) + to_f(a2.hi) - 0.5f, exact);
                break;
            }
            case Op::Subtract:
                if (a1.hi == 0u || a2.lo == 255u) {
                    res = AlphaRange::Exact(0u);
                } else if (a2.hi == 0u) {
                    res = a1;
                } else {
                    res = AlphaRange{
                        a1.lo > a2.hi ? static_cast<u8>(a1.lo - a2.hi) : u8{0},
                        a1.hi > a2.lo ? static_cast<u8>(a1.hi - a2.lo) : u8{0},
                    };
                }
                break;
            case Op::Lerp:
                if (a3.lo == 255u) {
                    res = a1;
                } else if (a3.hi == 0u) {
                    res = a2;
                } else if (a1.IsExact() && a2.IsExact() && a1.lo == a2.lo) {
                    res = a1;
                } else if (a3.IsExact()) {
                    const f32 f3 = to_f(a3.lo);
                    const f32 inv3 = 1.0f - f3;
                    const bool exact = a1.IsExact() && a2.IsExact();
                    res = make_range(to_f(a2.lo) * inv3 + to_f(a1.lo) * f3,
                                     to_f(a2.hi) * inv3 + to_f(a1.hi) * f3, exact);
                } else {
                    res = AlphaRange{std::min(a1.lo, a2.lo), std::max(a1.hi, a2.hi)};
                }
                break;
            case Op::MultiplyThenAdd:
                if (a3.lo == 255u) {
                    res = AlphaRange::Exact(255u);
                } else if (a1.hi == 0u || a2.hi == 0u) {
                    res = a3;
                } else if (a3.hi == 0u && a1.lo == 255u) {
                    res = a2;
                } else if (a3.hi == 0u && a2.lo == 255u) {
                    res = a1;
                } else {
                    const bool exact = a1.IsExact() && a2.IsExact() && a3.IsExact();
                    res = make_range(std::min(to_f(a1.lo) * to_f(a2.lo) + to_f(a3.lo), 1.0f),
                                     std::min(to_f(a1.hi) * to_f(a2.hi) + to_f(a3.hi), 1.0f),
                                     exact);
                }
                break;
            case Op::AddThenMultiply:
                if (a3.hi == 0u) {
                    res = AlphaRange::Exact(0u);
                } else if (a1.lo == 255u || a2.lo == 255u) {
                    res = a3;
                } else if (a3.lo == 255u) {
                    if (a1.hi == 0u) {
                        res = a2;
                    } else if (a2.hi == 0u) {
                        res = a1;
                    } else {
                        res = AlphaRange{
                            static_cast<u8>(std::min<u32>(255u, static_cast<u32>(a1.lo) + a2.lo)),
                            static_cast<u8>(std::min<u32>(255u, static_cast<u32>(a1.hi) + a2.hi)),
                        };
                    }
                } else {
                    const bool exact = a1.IsExact() && a2.IsExact() && a3.IsExact();
                    res = make_range(std::min(to_f(a1.lo) + to_f(a2.lo), 1.0f) * to_f(a3.lo),
                                     std::min(to_f(a1.hi) + to_f(a2.hi), 1.0f) * to_f(a3.hi),
                                     exact);
                }
                break;
            default:
                res = AlphaRange::Exact(0u);
                break;
            }

            const u32 amul = stage.GetAlphaMultiplier();
            cur_a = AlphaRange{
                static_cast<u8>(std::min<u32>(255u, static_cast<u32>(res.lo) * amul)),
                static_cast<u8>(std::min<u32>(255u, static_cast<u32>(res.hi) * amul)),
            };
        }

        buf_a = next_buf_a;
        if (i <= 3 &&
            regs.texturing.tev_combiner_buffer_input.TevStageUpdatesCombinerBufferAlpha(i)) {
            next_buf_a = cur_a;
        }
    }
    return cur_a;
}

AlphaTestEval EvaluateAlphaTestRange(AlphaRange r, Pica::FramebufferRegs::CompareFunc func,
                                     u32 ref) noexcept {
    using CF = Pica::FramebufferRegs::CompareFunc;
    const u32 lo = static_cast<u32>(r.lo);
    const u32 hi = static_cast<u32>(r.hi);
    switch (func) {
    case CF::Never:
        return AlphaTestEval::AlwaysFail;
    case CF::Always:
        return AlphaTestEval::AlwaysPass;
    case CF::Equal:
        if (lo == hi) return (lo == ref) ? AlphaTestEval::AlwaysPass : AlphaTestEval::AlwaysFail;
        if (ref < lo || ref > hi) return AlphaTestEval::AlwaysFail;
        return AlphaTestEval::Dynamic;
    case CF::NotEqual:
        if (lo == hi) return (lo != ref) ? AlphaTestEval::AlwaysPass : AlphaTestEval::AlwaysFail;
        if (ref < lo || ref > hi) return AlphaTestEval::AlwaysPass;
        return AlphaTestEval::Dynamic;
    case CF::LessThan:
        if (hi < ref) return AlphaTestEval::AlwaysPass;
        if (lo >= ref) return AlphaTestEval::AlwaysFail;
        return AlphaTestEval::Dynamic;
    case CF::LessThanOrEqual:
        if (hi <= ref) return AlphaTestEval::AlwaysPass;
        if (lo > ref) return AlphaTestEval::AlwaysFail;
        return AlphaTestEval::Dynamic;
    case CF::GreaterThan:
        if (lo > ref) return AlphaTestEval::AlwaysPass;
        if (hi <= ref) return AlphaTestEval::AlwaysFail;
        return AlphaTestEval::Dynamic;
    case CF::GreaterThanOrEqual:
        if (lo >= ref) return AlphaTestEval::AlwaysPass;
        if (hi < ref) return AlphaTestEval::AlwaysFail;
        return AlphaTestEval::Dynamic;
    default:
        return AlphaTestEval::AlwaysPass;
    }
}

bool EvaluateConstantTevColor(const Pica::RegsInternal& regs,
                              const std::optional<std::array<f32, 4>>& primary_color,
                              Pica::FramebufferRegs::LogicOp logic_op,
                              std::array<f32, 4>& out_rgba) noexcept {
    using TexturingRegs = Pica::TexturingRegs;
    using Op = TexturingRegs::TevStageConfig::Operation;
    using Src = TexturingRegs::TevStageConfig::Source;
    using CMod = TexturingRegs::TevStageConfig::ColorModifier;
    using AMod = TexturingRegs::TevStageConfig::AlphaModifier;
    using LO = Pica::FramebufferRegs::LogicOp;

    if (regs.texturing.fog_mode != TexturingRegs::FogMode::None) {
        return false;
    }
    if (logic_op != LO::Copy && logic_op != LO::Clear && logic_op != LO::Set &&
        logic_op != LO::CopyInverted) {
        return false;
    }

    const auto byteround = [](f32 x) noexcept -> f32 {
        return std::rint(x * 255.0f) * (1.0f / 255.0f);
    };
    const auto clamp01 = [](f32 x) noexcept -> f32 {
        return std::clamp(x, 0.0f, 1.0f);
    };
    const auto clamp01_v3 = [&](const std::array<f32, 3>& v) noexcept -> std::array<f32, 3> {
        return {clamp01(v[0]), clamp01(v[1]), clamp01(v[2])};
    };

    const bool light_on = (regs.lighting.disable == 0);
    const bool prim_a_dyn = light_on && (regs.lighting.config0.enable_primary_alpha != 0);
    const bool sec_a_dyn = light_on && (regs.lighting.config0.enable_secondary_alpha != 0);
    const u32 buf_raw = regs.texturing.tev_combiner_buffer_color.raw;

    std::array<f32, 4> cur{0.0f, 0.0f, 0.0f, 0.0f};
    std::array<f32, 4> buf{0.0f, 0.0f, 0.0f, 0.0f};
    std::array<f32, 4> next_buf{
        static_cast<f32>(buf_raw & 0xFFu) * (1.0f / 255.0f),
        static_cast<f32>((buf_raw >> 8u) & 0xFFu) * (1.0f / 255.0f),
        static_cast<f32>((buf_raw >> 16u) & 0xFFu) * (1.0f / 255.0f),
        static_cast<f32>((buf_raw >> 24u) & 0xFFu) * (1.0f / 255.0f),
    };

    const auto tev_stages = regs.texturing.GetTevStages();
    const auto op_operands = [](Op op) noexcept -> u32 {
        switch (op) {
        case Op::Replace:
            return 1u;
        case Op::Lerp:
        case Op::MultiplyThenAdd:
        case Op::AddThenMultiply:
            return 3u;
        default:
            return 2u;
        }
    };

    for (u32 i = 0; i < 6 && i < tev_stages.size(); ++i) {
        const auto& stage = tev_stages[i];
        const std::array<f32, 4> cconst{
            static_cast<f32>(stage.const_r) * (1.0f / 255.0f),
            static_cast<f32>(stage.const_g) * (1.0f / 255.0f),
            static_cast<f32>(stage.const_b) * (1.0f / 255.0f),
            static_cast<f32>(stage.const_a) * (1.0f / 255.0f),
        };
        auto read_src = [&](Src eff, bool alpha_only_const,
                            std::array<f32, 4>& dst) noexcept -> bool {
            switch (eff) {
            case Src::PrimaryColor:
                if (!primary_color.has_value()) {
                    return false;
                }
                dst = {
                    byteround(clamp01((*primary_color)[0])),
                    byteround(clamp01((*primary_color)[1])),
                    byteround(clamp01((*primary_color)[2])),
                    byteround(clamp01((*primary_color)[3])),
                };
                return true;
            case Src::PrimaryFragmentColor:
                if (!alpha_only_const) {
                    return false;
                }
                if (!light_on) {
                    dst = {0.0f, 0.0f, 0.0f, 0.0f};
                    return true;
                }
                if (!prim_a_dyn) {
                    dst = {0.0f, 0.0f, 0.0f, 1.0f};
                    return true;
                }
                return false;
            case Src::SecondaryFragmentColor:
                if (!alpha_only_const) {
                    return false;
                }
                if (!light_on) {
                    dst = {0.0f, 0.0f, 0.0f, 0.0f};
                    return true;
                }
                if (!sec_a_dyn) {
                    dst = {0.0f, 0.0f, 0.0f, 1.0f};
                    return true;
                }
                return false;
            case Src::Constant:
                dst = cconst;
                return true;
            case Src::Previous:
                dst = cur;
                return true;
            case Src::PreviousBuffer:
                dst = buf;
                return true;
            default:
                return false;
            }
        };

        auto eval_cmod = [&](Src raw, CMod mod, std::array<f32, 3>& out_c) noexcept -> bool {
            const Src eff = (i == 0 && raw == Src::Previous) ? stage.color_source3.Value() : raw;
            const bool a_only = (mod == CMod::SourceAlpha || mod == CMod::OneMinusSourceAlpha);
            std::array<f32, 4> s{};
            if (!read_src(eff, a_only, s)) {
                return false;
            }
            switch (mod) {
            case CMod::SourceColor: out_c = {s[0], s[1], s[2]}; break;
            case CMod::OneMinusSourceColor: out_c = {1.0f - s[0], 1.0f - s[1], 1.0f - s[2]}; break;
            case CMod::SourceAlpha: out_c = {s[3], s[3], s[3]}; break;
            case CMod::OneMinusSourceAlpha: out_c = {1.0f - s[3], 1.0f - s[3], 1.0f - s[3]}; break;
            case CMod::SourceRed: out_c = {s[0], s[0], s[0]}; break;
            case CMod::OneMinusSourceRed: out_c = {1.0f - s[0], 1.0f - s[0], 1.0f - s[0]}; break;
            case CMod::SourceGreen: out_c = {s[1], s[1], s[1]}; break;
            case CMod::OneMinusSourceGreen: out_c = {1.0f - s[1], 1.0f - s[1], 1.0f - s[1]}; break;
            case CMod::SourceBlue: out_c = {s[2], s[2], s[2]}; break;
            case CMod::OneMinusSourceBlue: out_c = {1.0f - s[2], 1.0f - s[2], 1.0f - s[2]}; break;
            default: return false;
            }
            return true;
        };

        auto eval_amod = [&](Src raw, AMod mod, f32& out_a) noexcept -> bool {
            const Src eff = (i == 0 && raw == Src::Previous) ? stage.alpha_source3.Value() : raw;
            const bool a_only = (mod == AMod::SourceAlpha || mod == AMod::OneMinusSourceAlpha);
            std::array<f32, 4> s{};
            if (!read_src(eff, a_only, s)) {
                return false;
            }
            switch (mod) {
            case AMod::SourceAlpha: out_a = s[3]; break;
            case AMod::OneMinusSourceAlpha: out_a = 1.0f - s[3]; break;
            case AMod::SourceRed: out_a = s[0]; break;
            case AMod::OneMinusSourceRed: out_a = 1.0f - s[0]; break;
            case AMod::SourceGreen: out_a = s[1]; break;
            case AMod::OneMinusSourceGreen: out_a = 1.0f - s[1]; break;
            case AMod::SourceBlue: out_a = s[2]; break;
            case AMod::OneMinusSourceBlue: out_a = 1.0f - s[2]; break;
            default: return false;
            }
            return true;
        };

        const u32 cn = op_operands(stage.color_op);
        std::array<f32, 3> c1{}, c2{}, c3{};
        if (!eval_cmod(stage.color_source1, stage.color_modifier1, c1)) return false;
        if (cn >= 2u && !eval_cmod(stage.color_source2, stage.color_modifier2, c2)) return false;
        if (cn >= 3u && !eval_cmod(stage.color_source3, stage.color_modifier3, c3)) return false;

        std::array<f32, 3> co{};
        switch (stage.color_op) {
        case Op::Replace: co = c1; break;
        case Op::Modulate: co = {c1[0] * c2[0], c1[1] * c2[1], c1[2] * c2[2]}; break;
        case Op::Add: co = {std::min(c1[0] + c2[0], 1.0f), std::min(c1[1] + c2[1], 1.0f), std::min(c1[2] + c2[2], 1.0f)}; break;
        case Op::AddSigned: co = clamp01_v3({c1[0] + c2[0] - 0.5f, c1[1] + c2[1] - 0.5f, c1[2] + c2[2] - 0.5f}); break;
        case Op::Lerp: co = {c2[0] + (c1[0] - c2[0]) * c3[0], c2[1] + (c1[1] - c2[1]) * c3[1], c2[2] + (c1[2] - c2[2]) * c3[2]}; break;
        case Op::Subtract: co = {std::max(c1[0] - c2[0], 0.0f), std::max(c1[1] - c2[1], 0.0f), std::max(c1[2] - c2[2], 0.0f)}; break;
        case Op::MultiplyThenAdd: co = {std::min(c1[0] * c2[0] + c3[0], 1.0f), std::min(c1[1] * c2[1] + c3[1], 1.0f), std::min(c1[2] * c2[2] + c3[2], 1.0f)}; break;
        case Op::AddThenMultiply: co = {std::min(c1[0] + c2[0], 1.0f) * c3[0], std::min(c1[1] + c2[1], 1.0f) * c3[1], std::min(c1[2] + c2[2], 1.0f) * c3[2]}; break;
        case Op::Dot3_RGB:
        case Op::Dot3_RGBA: {
            const f32 d = clamp01(((c1[0] - 0.5f) * (c2[0] - 0.5f) +
                                   (c1[1] - 0.5f) * (c2[1] - 0.5f) +
                                   (c1[2] - 0.5f) * (c2[2] - 0.5f)) * 4.0f);
            co = {d, d, d};
            break;
        }
        default:
            return false;
        }
        const f32 cmul = static_cast<f32>(stage.GetColorMultiplier());
        const f32 amul = static_cast<f32>(stage.GetAlphaMultiplier());
        const std::array<f32, 3> cr{byteround(co[0]), byteround(co[1]), byteround(co[2])};
        const std::array<f32, 3> new_rgb = clamp01_v3({cr[0] * cmul, cr[1] * cmul, cr[2] * cmul});

        f32 new_a = cur[3];
        if (stage.color_op == Op::Dot3_RGBA) {
            new_a = clamp01(cr[0] * amul);
        } else {
            const u32 an = op_operands(stage.alpha_op);
            f32 a1 = 0.0f, a2 = 0.0f, a3 = 0.0f;
            if (!eval_amod(stage.alpha_source1, stage.alpha_modifier1, a1)) return false;
            if (an >= 2u && !eval_amod(stage.alpha_source2, stage.alpha_modifier2, a2)) return false;
            if (an >= 3u && !eval_amod(stage.alpha_source3, stage.alpha_modifier3, a3)) return false;
            f32 ao = 0.0f;
            switch (stage.alpha_op) {
            case Op::Replace: ao = a1; break;
            case Op::Modulate: ao = a1 * a2; break;
            case Op::Add: ao = std::min(a1 + a2, 1.0f); break;
            case Op::AddSigned: ao = clamp01(a1 + a2 - 0.5f); break;
            case Op::Lerp: ao = a2 + (a1 - a2) * a3; break;
            case Op::Subtract: ao = std::max(a1 - a2, 0.0f); break;
            case Op::MultiplyThenAdd: ao = std::min(a1 * a2 + a3, 1.0f); break;
            case Op::AddThenMultiply: ao = std::min(a1 + a2, 1.0f) * a3; break;
            default: return false;
            }
            new_a = clamp01(byteround(ao) * amul);
        }

        cur = {new_rgb[0], new_rgb[1], new_rgb[2], new_a};
        buf = next_buf;
        if (i <= 3u) {
            if (regs.texturing.tev_combiner_buffer_input.TevStageUpdatesCombinerBufferColor(i)) {
                next_buf[0] = cur[0];
                next_buf[1] = cur[1];
                next_buf[2] = cur[2];
            }
            if (regs.texturing.tev_combiner_buffer_input.TevStageUpdatesCombinerBufferAlpha(i)) {
                next_buf[3] = cur[3];
            }
        }
    }

    switch (logic_op) {
    case LO::Clear: out_rgba = {0.0f, 0.0f, 0.0f, 0.0f}; break;
    case LO::Set: out_rgba = {1.0f, 1.0f, 1.0f, 1.0f}; break;
    case LO::CopyInverted:
        out_rgba = {1.0f - cur[0], 1.0f - cur[1], 1.0f - cur[2], 1.0f - cur[3]};
        break;
    case LO::Copy:
    default:
        out_rgba = cur;
        break;
    }
    return true;
}

bool EvaluateIdentityTex0Copy(const Pica::RegsInternal& regs,
                              const std::optional<std::array<f32, 4>>& primary_color,
                              Pica::FramebufferRegs::LogicOp logic_op,
                              bool alpha_unused) noexcept {
    using TexturingRegs = Pica::TexturingRegs;
    using Op = TexturingRegs::TevStageConfig::Operation;
    using Src = TexturingRegs::TevStageConfig::Source;
    using CMod = TexturingRegs::TevStageConfig::ColorModifier;
    using AMod = TexturingRegs::TevStageConfig::AlphaModifier;
    using LO = Pica::FramebufferRegs::LogicOp;

    if (regs.texturing.fog_mode != TexturingRegs::FogMode::None || logic_op != LO::Copy) {
        return false;
    }

    const bool light_on = (regs.lighting.disable == 0);
    const bool prim_a_dyn = light_on && (regs.lighting.config0.enable_primary_alpha != 0);
    const bool sec_a_dyn = light_on && (regs.lighting.config0.enable_secondary_alpha != 0);

    enum class Sym : u8 {
        Zero,
        One,
        Tex0R,
        Tex0G,
        Tex0B,
        Tex0A,
        Other,
    };
    using Sym4 = std::array<Sym, 4>;
    using Sym3 = std::array<Sym, 3>;

    const auto inv_sym = [](Sym s) noexcept -> Sym {
        if (s == Sym::Zero) return Sym::One;
        if (s == Sym::One) return Sym::Zero;
        return Sym::Other;
    };
    const auto const_sym = [](u32 v) noexcept -> Sym {
        if (v == 0u) return Sym::Zero;
        if (v == 255u) return Sym::One;
        return Sym::Other;
    };
    const auto float_sym = [](f32 x) noexcept -> Sym {
        const f32 c = std::rint(std::clamp(x, 0.0f, 1.0f) * 255.0f);
        if (c <= 0.5f) return Sym::Zero;
        if (c >= 254.5f) return Sym::One;
        return Sym::Other;
    };
    const auto mul_sym = [](Sym a, Sym b) noexcept -> Sym {
        if (a == Sym::Zero || b == Sym::Zero) return Sym::Zero;
        if (a == Sym::One) return b;
        if (b == Sym::One) return a;
        return Sym::Other;
    };
    const auto add_sym = [](Sym a, Sym b) noexcept -> Sym {
        if (a == Sym::Zero) return b;
        if (b == Sym::Zero) return a;
        if (a == Sym::One || b == Sym::One) return Sym::One;
        return Sym::Other;
    };
    const auto sub_sym = [](Sym a, Sym b) noexcept -> Sym {
        if (b == Sym::Zero) return a;
        if (a == Sym::Zero) return Sym::Zero;
        return Sym::Other;
    };
    const auto lerp_sym = [](Sym a, Sym b, Sym t) noexcept -> Sym {
        if (t == Sym::One) return a;
        if (t == Sym::Zero) return b;
        if (a == b && a != Sym::Other) return a;
        return Sym::Other;
    };
    const auto scale_sym = [](Sym s, u32 mult) noexcept -> Sym {
        if (mult == 1u) return s;
        if (s == Sym::Zero) return Sym::Zero;
        if (s == Sym::One) return Sym::One;
        return Sym::Other;
    };
    const auto op_operands = [](Op op) noexcept -> u32 {
        switch (op) {
        case Op::Replace:
            return 1u;
        case Op::Lerp:
        case Op::MultiplyThenAdd:
        case Op::AddThenMultiply:
            return 3u;
        default:
            return 2u;
        }
    };

    const u32 buf_raw = regs.texturing.tev_combiner_buffer_color.raw;
    Sym4 cur{Sym::Zero, Sym::Zero, Sym::Zero, Sym::Zero};
    Sym4 buf{Sym::Zero, Sym::Zero, Sym::Zero, Sym::Zero};
    Sym4 next_buf{
        const_sym(buf_raw & 0xFFu),
        const_sym((buf_raw >> 8u) & 0xFFu),
        const_sym((buf_raw >> 16u) & 0xFFu),
        const_sym((buf_raw >> 24u) & 0xFFu),
    };

    const auto tev_stages = regs.texturing.GetTevStages();
    for (u32 i = 0; i < 6 && i < tev_stages.size(); ++i) {
        const auto& stage = tev_stages[i];
        const Sym4 cconst{
            const_sym(stage.const_r),
            const_sym(stage.const_g),
            const_sym(stage.const_b),
            const_sym(stage.const_a),
        };
        const auto read_src = [&](Src eff, bool alpha_only_const) noexcept -> Sym4 {
            switch (eff) {
            case Src::Texture0:
                return {Sym::Tex0R, Sym::Tex0G, Sym::Tex0B, Sym::Tex0A};
            case Src::PrimaryColor:
                if (!primary_color.has_value()) {
                    return {Sym::Other, Sym::Other, Sym::Other, Sym::Other};
                }
                return {
                    float_sym((*primary_color)[0]),
                    float_sym((*primary_color)[1]),
                    float_sym((*primary_color)[2]),
                    float_sym((*primary_color)[3]),
                };
            case Src::PrimaryFragmentColor:
                if (!alpha_only_const) {
                    return {Sym::Other, Sym::Other, Sym::Other, Sym::Other};
                }
                return {Sym::Other, Sym::Other, Sym::Other,
                        !light_on ? Sym::Zero : (!prim_a_dyn ? Sym::One : Sym::Other)};
            case Src::SecondaryFragmentColor:
                if (!alpha_only_const) {
                    return {Sym::Other, Sym::Other, Sym::Other, Sym::Other};
                }
                return {Sym::Other, Sym::Other, Sym::Other,
                        !light_on ? Sym::Zero : (!sec_a_dyn ? Sym::One : Sym::Other)};
            case Src::Constant:
                return cconst;
            case Src::Previous:
                return cur;
            case Src::PreviousBuffer:
                return buf;
            default:
                return {Sym::Other, Sym::Other, Sym::Other, Sym::Other};
            }
        };
        const auto eval_cmod = [&](Src raw, CMod mod) noexcept -> Sym3 {
            const Src eff = (i == 0 && raw == Src::Previous) ? stage.color_source3.Value() : raw;
            const bool a_only = (mod == CMod::SourceAlpha || mod == CMod::OneMinusSourceAlpha);
            const Sym4 s = read_src(eff, a_only);
            switch (mod) {
            case CMod::SourceColor: return {s[0], s[1], s[2]};
            case CMod::OneMinusSourceColor: return {inv_sym(s[0]), inv_sym(s[1]), inv_sym(s[2])};
            case CMod::SourceAlpha: return {s[3], s[3], s[3]};
            case CMod::OneMinusSourceAlpha: {
                const Sym ia = inv_sym(s[3]);
                return {ia, ia, ia};
            }
            case CMod::SourceRed: return {s[0], s[0], s[0]};
            case CMod::OneMinusSourceRed: {
                const Sym ir = inv_sym(s[0]);
                return {ir, ir, ir};
            }
            case CMod::SourceGreen: return {s[1], s[1], s[1]};
            case CMod::OneMinusSourceGreen: {
                const Sym ig = inv_sym(s[1]);
                return {ig, ig, ig};
            }
            case CMod::SourceBlue: return {s[2], s[2], s[2]};
            case CMod::OneMinusSourceBlue: {
                const Sym ib = inv_sym(s[2]);
                return {ib, ib, ib};
            }
            default:
                return {Sym::Other, Sym::Other, Sym::Other};
            }
        };
        const auto eval_amod = [&](Src raw, AMod mod) noexcept -> Sym {
            const Src eff = (i == 0 && raw == Src::Previous) ? stage.alpha_source3.Value() : raw;
            const bool a_only = (mod == AMod::SourceAlpha || mod == AMod::OneMinusSourceAlpha);
            const Sym4 s = read_src(eff, a_only);
            switch (mod) {
            case AMod::SourceAlpha: return s[3];
            case AMod::OneMinusSourceAlpha: return inv_sym(s[3]);
            case AMod::SourceRed: return s[0];
            case AMod::OneMinusSourceRed: return inv_sym(s[0]);
            case AMod::SourceGreen: return s[1];
            case AMod::OneMinusSourceGreen: return inv_sym(s[1]);
            case AMod::SourceBlue: return s[2];
            case AMod::OneMinusSourceBlue: return inv_sym(s[2]);
            default:
                return Sym::Other;
            }
        };

        const u32 cn = op_operands(stage.color_op);
        const Sym3 c1 = eval_cmod(stage.color_source1, stage.color_modifier1);
        const Sym3 c2 = (cn >= 2u) ? eval_cmod(stage.color_source2, stage.color_modifier2)
                                   : Sym3{Sym::Zero, Sym::Zero, Sym::Zero};
        const Sym3 c3 = (cn >= 3u) ? eval_cmod(stage.color_source3, stage.color_modifier3)
                                   : Sym3{Sym::Zero, Sym::Zero, Sym::Zero};
        Sym3 co{Sym::Other, Sym::Other, Sym::Other};
        const auto combine = [&](Sym a, Sym b, Sym c, Op op) noexcept -> Sym {
            switch (op) {
            case Op::Replace: return a;
            case Op::Modulate: return mul_sym(a, b);
            case Op::Add: return add_sym(a, b);
            case Op::Subtract: return sub_sym(a, b);
            case Op::Lerp: return lerp_sym(a, b, c);
            case Op::MultiplyThenAdd: return add_sym(mul_sym(a, b), c);
            case Op::AddThenMultiply: return mul_sym(add_sym(a, b), c);
            default: return Sym::Other;
            }
        };
        for (int ch = 0; ch < 3; ++ch) {
            co[ch] = combine(c1[ch], c2[ch], c3[ch], stage.color_op);
        }
        const u32 cmul = static_cast<u32>(stage.GetColorMultiplier());
        const u32 amul = static_cast<u32>(stage.GetAlphaMultiplier());
        const Sym3 new_rgb{
            scale_sym(co[0], cmul),
            scale_sym(co[1], cmul),
            scale_sym(co[2], cmul),
        };

        Sym new_a = Sym::Other;
        if (stage.color_op != Op::Dot3_RGBA) {
            const u32 an = op_operands(stage.alpha_op);
            const Sym a1 = eval_amod(stage.alpha_source1, stage.alpha_modifier1);
            const Sym a2 = (an >= 2u) ? eval_amod(stage.alpha_source2, stage.alpha_modifier2)
                                      : Sym::Zero;
            const Sym a3 = (an >= 3u) ? eval_amod(stage.alpha_source3, stage.alpha_modifier3)
                                      : Sym::Zero;
            new_a = scale_sym(combine(a1, a2, a3, stage.alpha_op), amul);
        }

        cur = {new_rgb[0], new_rgb[1], new_rgb[2], new_a};
        buf = next_buf;
        if (i <= 3u) {
            if (regs.texturing.tev_combiner_buffer_input.TevStageUpdatesCombinerBufferColor(i)) {
                next_buf[0] = cur[0];
                next_buf[1] = cur[1];
                next_buf[2] = cur[2];
            }
            if (regs.texturing.tev_combiner_buffer_input.TevStageUpdatesCombinerBufferAlpha(i)) {
                next_buf[3] = cur[3];
            }
        }
    }

    if (cur[0] != Sym::Tex0R || cur[1] != Sym::Tex0G || cur[2] != Sym::Tex0B) {
        return false;
    }
    if (!alpha_unused && cur[3] != Sym::Tex0A) {
        return false;
    }
    return true;
}

} // namespace

RasterizerMetal::RasterizerMetal(Memory::MemorySystem& memory_, Pica::PicaCore& pica_,
                                 VideoCore::CustomTexManager& custom_tex_manager,
                                 VideoCore::RendererBase& renderer, Frontend::EmuWindow&,
                                 const Instance& instance_, Scheduler& scheduler_,
                                 RenderManager& renderpass_cache_)
    : RasterizerAccelerated{memory_, pica_}, instance{instance_}, scheduler{scheduler_},
      renderpass_cache{renderpass_cache_},
      pipeline_cache{instance_, scheduler_, renderpass_cache_},
      runtime{instance_, scheduler_, renderpass_cache_},
      res_cache{memory_, custom_tex_manager, runtime, regs, renderer},
      stream_buffer{instance_, scheduler_, STREAM_BUFFER_SIZE, BufferType::Stream,
                    StreamBufId::Vertex},
      index_buffer{instance_, scheduler_, INDEX_BUFFER_SIZE, BufferType::Stream,
                   StreamBufId::Index},
      uniform_buffer{instance_, scheduler_, UNIFORM_BUFFER_SIZE, BufferType::Stream,
                     StreamBufId::Uniform},
      texture_lf_buffer{instance_, scheduler_, LUT_LF_BUFFER_SIZE, BufferType::Stream,
                        StreamBufId::LutLF},
      texture_rg_buffer{instance_, scheduler_, LUT_BUFFER_SIZE, BufferType::Stream,
                        StreamBufId::LutRG},
      texture_rgba_buffer{instance_, scheduler_, LUT_BUFFER_SIZE, BufferType::Stream,
                          StreamBufId::LutRGBA},
      async_shaders{Settings::values.async_shader_compilation.GetValue()} {
    // Series 16 Lot 4: apply non-identity Z-buffer depth maps in the vertex shader so FS never
    // writes [[depth(any)]] and Apple Silicon Early-Z / TBDR HSR stays active!
    vertex_depth_map = true;

    uniform_buffer_alignment = instance.UniformMinAlignment();
    uniform_size_aligned_vs_pica =
        Common::AlignUp<u32>(sizeof(VSPicaUniformData), uniform_buffer_alignment);
    uniform_size_aligned_vs =
        Common::AlignUp<u32>(sizeof(VSUniformData), uniform_buffer_alignment);
    uniform_size_aligned_fs =
        Common::AlignUp<u32>(sizeof(MetalFSUniformData), uniform_buffer_alignment);

    pipeline_cache.SetAsyncShaders(async_shaders);
    MakeSoftwareVertexLayout();
    pipeline_info.state.vertex_layout = software_layout;

    scheduler.RegisterOnSubmit([&renderpass_cache = this->renderpass_cache] {
        renderpass_cache.EndRendering();
    });

    // Bind null fallback surfaces/samplers initially.
    // Request StorageView() before SampleView() because StorageView() upgrades
    // the backing handle to shader-storage (retiring the initial texture).
    Surface& null_2d = res_cache.GetSurface(VideoCore::NULL_SURFACE_ID);
    Surface& null_cube = res_cache.GetSurface(VideoCore::NULL_SURFACE_CUBE_ID);
    Sampler& null_smp = res_cache.GetSampler(VideoCore::NULL_SAMPLER_ID);
    bound_textures[TEXTURE_SLOT_SHADOW_2D] = null_2d.StorageView();
    bound_textures[TEXTURE_SLOT_SHADOW_CUBE] = null_cube.StorageView();
    bound_textures[TEXTURE_SLOT_TEX0] = null_2d.SampleView();
    bound_textures[TEXTURE_SLOT_TEX1] = null_2d.SampleView();
    bound_textures[TEXTURE_SLOT_TEX2] = null_2d.SampleView();
    bound_textures[TEXTURE_SLOT_TEX_CUBE] = null_cube.SampleView();
    bound_textures[TEXTURE_SLOT_NORMAL] = null_2d.SampleView();
    bound_samplers.fill(null_smp.Handle());

    @autoreleasepool {
        if (id<MTLDevice> dev = instance.GetDevice()) {
            MTLTextureDescriptor* desc =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint
                                                                   width:4
                                                                  height:4
                                                               mipmapped:NO];
            desc.usage = MTLTextureUsageShaderRead;
            desc.storageMode = MTLStorageModeShared;
            id<MTLTexture> tex = [dev newTextureWithDescriptor:desc];
            if (tex) {
                tex.label = @"AzaharMetal.ConstUnshadowed2D";
                std::array<u32, 16> white{};
                white.fill(0xFFFFFFFFu);
                [tex replaceRegion:MTLRegionMake2D(0, 0, 4, 4)
                       mipmapLevel:0
                         withBytes:white.data()
                       bytesPerRow:4 * sizeof(u32)];
                instance.RegisterAllocation(tex);
                const_unshadowed_2d_storage = tex;
            }
        }
    }
}

RasterizerMetal::~RasterizerMetal() {
    ResetFbfPostState();
    if (const_unshadowed_2d_storage) {
        instance.UnregisterAllocation(const_unshadowed_2d_storage);
        const_unshadowed_2d_storage = nil;
    }
}

void RasterizerMetal::SetShaderCacheDirectory(const std::string& dir) {
    pipeline_cache.SetCacheDirectory(dir);
}

void RasterizerMetal::SetMemorylessDepthEnabled(bool enabled) {
    runtime.SetMemorylessDepthEnabled(enabled);
}

void RasterizerMetal::SavePipelineCache() {
    pipeline_cache.SaveBinaryArchiveAsync();
}

void RasterizerMetal::HandleMemoryWarning() {
    FlushFbfPostChain();
    ResetFbfPostState();
    LOG_WARNING(Render, "Metal: memory warning received, trimming caches");
    instance.Metrics().memory_warning_trims.fetch_add(1, std::memory_order_relaxed);
    // ClearAll(true) flushes dirty surfaces, unregisters/destroys every cached Surface,
    // drains the GPU, and releases all retired textures back to iOS.
    // Never trigger binary archive serialization during a memory emergency.
    res_cache.ClearAll(true);
    ResetBoundTexturesToNull();
    res_cache.TickFrame();
    kept_targets = {};
    kept_depth_pixel_format = VideoCore::PixelFormat::Invalid;
    kept_pass_gen = 0;
    last_pass_targets = {};
    cz_target_count = 0;
    cz_target_cursor = 0;
    runtime.ReleaseRetired();
    runtime.PurgeRecycledTextures(true);
    instance.MaintainResidencySets(true);
    pipeline_cache.TrimTransientMemory();
}

bool RasterizerMetal::TickFrame() {
    FlushFbfPostChain();
    FinalizeObservedFbfChain();
    ++frame_counter;
    res_cache.TickFrame();
    runtime.TrimIdleResources(frame_counter);
    runtime.ReleaseRetired();
    instance.MaintainResidencySets(false);
    pipeline_cache.TickFrame();

    const u64 cur_passes = instance.Metrics().render_passes.load(std::memory_order_relaxed);
    const u64 cur_draws = instance.Metrics().draw_calls.load(std::memory_order_relaxed);
    if (cur_passes == last_tick_passes && cur_draws == last_tick_draws) {
        if (consecutive_zero_draw_frames < 1000u) {
            ++consecutive_zero_draw_frames;
        }
    } else {
        consecutive_zero_draw_frames = 0;
        last_tick_passes = cur_passes;
        last_tick_draws = cur_draws;
    }

    const u32 avail_mb = instance.Metrics().last_avail_ram_mb.load(std::memory_order_relaxed);
    const u32 ram_x10 = instance.Metrics().last_ram_mb_x10.load(std::memory_order_relaxed);
    const bool need_inter_scene_trim =
        (avail_mb > 0u) ? (avail_mb < 1800u || ram_x10 >= 32000u) : (ram_x10 >= 24000u);
    if (consecutive_zero_draw_frames == 45u && need_inter_scene_trim &&
        frame_counter >= last_inter_race_trim_frame + 600u) {
        last_inter_race_trim_frame = frame_counter;
        LOG_INFO(Render,
                 "Metal: proactive inter-scene RAM trim (footprint={:.1f} MiB, avail={} MiB)",
                 static_cast<double>(ram_x10) / 10.0, avail_mb);
        res_cache.ClearAll(true);
        ResetFbfPostState();
        ResetBoundTexturesToNull();
        res_cache.TickFrame();
        kept_targets = {};
        kept_depth_pixel_format = VideoCore::PixelFormat::Invalid;
        kept_pass_gen = 0;
        last_pass_targets = {};
        cz_target_count = 0;
        cz_target_cursor = 0;
        runtime.ReleaseRetired();
        runtime.PurgeRecycledTextures(true);
        instance.MaintainResidencySets(true);
        pipeline_cache.TrimTransientMemory();
        return true;
    }
    return false;
}

void RasterizerMetal::LoadDefaultDiskResources(
    const std::atomic_bool& stop_loading, const VideoCore::DiskResourceLoadCallback& callback) {
    u64 program_id = 0;
    if (Core::System::GetInstance().GetAppLoader().ReadProgramId(program_id) !=
        Loader::ResultStatus::Success) {
        program_id = 0;
    }
    pipeline_cache.SetAccurateMul(accurate_mul);
    pipeline_cache.SetProgramID(program_id);
    pipeline_cache.LoadCache(stop_loading, callback);
}

void RasterizerMetal::SwitchDiskResources(u64 title_id) {
    if (title_id == 0 || title_id == pipeline_cache.GetProgramID()) {
        return;
    }
    FlushFbfPostChain();
    ResetFbfPostState();
    pipeline_cache.SaveBinaryArchive();
    pipeline_cache.SetProgramID(title_id);
    std::atomic_bool stop{false};
    pipeline_cache.LoadCache(stop, {});
}

void RasterizerMetal::SyncDrawState() {
    SyncDrawUniforms();

    pipeline_info.state.rasterization.cull_mode.Assign(regs.rasterizer.cull_mode);
    const bool is_flipped = regs.framebuffer.framebuffer.IsFlipped();
    pipeline_info.state.rasterization.flip_viewport.Assign(is_flipped);

    pipeline_info.state.blending.blend_enable = regs.framebuffer.output_merger.alphablend_enable;
    pipeline_info.state.blending.color_blend_eq.Assign(
        regs.framebuffer.output_merger.alpha_blending.blend_equation_rgb);
    pipeline_info.state.blending.alpha_blend_eq.Assign(
        regs.framebuffer.output_merger.alpha_blending.blend_equation_a);
    pipeline_info.state.blending.src_color_blend_factor.Assign(
        regs.framebuffer.output_merger.alpha_blending.factor_source_rgb);
    pipeline_info.state.blending.dst_color_blend_factor.Assign(
        regs.framebuffer.output_merger.alpha_blending.factor_dest_rgb);
    pipeline_info.state.blending.src_alpha_blend_factor.Assign(
        regs.framebuffer.output_merger.alpha_blending.factor_source_a);
    pipeline_info.state.blending.dst_alpha_blend_factor.Assign(
        regs.framebuffer.output_merger.alpha_blending.factor_dest_a);

    const auto blend_color = PicaToMTL::ColorRGBA8(regs.framebuffer.output_merger.blend_const.raw);
    if (fs_data.blend_color != blend_color) {
        fs_data.blend_color = blend_color;
        fs_data_dirty = true;
    }
    pipeline_info.dynamic_info.blend_color = regs.framebuffer.output_merger.blend_const.raw;
    pipeline_info.state.blending.logic_op =
        (regs.framebuffer.output_merger.alphablend_enable != 0)
            ? Pica::FramebufferRegs::LogicOp::Copy
            : regs.framebuffer.output_merger.logic_op.Value();

    const auto fb_color_fmt = regs.framebuffer.framebuffer.color_format.Value();
    const bool is_no_alpha_fb =
        fb_color_fmt == Pica::FramebufferRegs::ColorFormat::RGB565 ||
        fb_color_fmt == Pica::FramebufferRegs::ColorFormat::RGB8;
    const u32 color_mask = regs.framebuffer.framebuffer.allow_color_write != 0
                               ? (((regs.framebuffer.output_merger.depth_color_mask >> 8) & 0xFu) &
                                  (is_no_alpha_fb ? 0x7u : 0xFu))
                               : 0u;
    pipeline_info.state.blending.color_write_mask = static_cast<u16>(color_mask);

    bool rgb_emul = false;
    bool alpha_emul = false;
    pipeline_cache.QueryBlendEmulation(regs, rgb_emul, alpha_emul);
    pipeline_info.state.blending.rgb_blend_emulation.Assign(rgb_emul);
    pipeline_info.state.blending.alpha_blend_emulation.Assign(alpha_emul);
    FoldConstantBlending(pipeline_info.state.blending, std::nullopt, is_no_alpha_fb,
                         pipeline_info.dynamic_info.blend_color);

    const auto& stencil = regs.framebuffer.output_merger.stencil_test;
    const u32 stencil_write_mask =
        (regs.framebuffer.framebuffer.allow_depth_stencil_write != 0)
            ? static_cast<u32>(stencil.write_mask)
            : 0u;
    const bool stencil_noop =
        stencil.func == Pica::FramebufferRegs::CompareFunc::Always &&
        (stencil_write_mask == 0 ||
         (stencil.action_depth_pass == Pica::FramebufferRegs::StencilAction::Keep &&
          stencil.action_depth_fail == Pica::FramebufferRegs::StencilAction::Keep));
    const bool stencil_enable =
        stencil.enable &&
        regs.framebuffer.framebuffer.depth_format == Pica::FramebufferRegs::DepthFormat::D24S8 &&
        !stencil_noop;
    pipeline_info.state.depth_stencil.stencil_test_enable.Assign(stencil_enable);
    if (stencil_enable) {
        pipeline_info.state.depth_stencil.stencil_fail_op.Assign(stencil.action_stencil_fail);
        pipeline_info.state.depth_stencil.stencil_pass_op.Assign(stencil.action_depth_pass);
        pipeline_info.state.depth_stencil.stencil_depth_fail_op.Assign(stencil.action_depth_fail);
        pipeline_info.state.depth_stencil.stencil_compare_op.Assign(stencil.func);
        pipeline_info.dynamic_info.stencil_reference = stencil.reference_value;
        pipeline_info.dynamic_info.stencil_compare_mask = stencil.input_mask;
        pipeline_info.dynamic_info.stencil_write_mask = stencil_write_mask;
    } else {
        pipeline_info.state.depth_stencil.stencil_fail_op.Assign(
            Pica::FramebufferRegs::StencilAction::Keep);
        pipeline_info.state.depth_stencil.stencil_pass_op.Assign(
            Pica::FramebufferRegs::StencilAction::Keep);
        pipeline_info.state.depth_stencil.stencil_depth_fail_op.Assign(
            Pica::FramebufferRegs::StencilAction::Keep);
        pipeline_info.state.depth_stencil.stencil_compare_op.Assign(
            Pica::FramebufferRegs::CompareFunc::Always);
        pipeline_info.dynamic_info.stencil_write_mask = 0u;
    }

    const bool depth_write = regs.framebuffer.framebuffer.allow_depth_stencil_write != 0 &&
                             regs.framebuffer.output_merger.depth_write_enable != 0;
    const bool depth_test_raw = regs.framebuffer.output_merger.depth_test_enable == 1;
    const auto depth_func_raw = depth_test_raw
                                    ? regs.framebuffer.output_merger.depth_test_func.Value()
                                    : Pica::FramebufferRegs::CompareFunc::Always;
    const bool depth_test =
        depth_write || (depth_test_raw && depth_func_raw != Pica::FramebufferRegs::CompareFunc::Always);
    const auto depth_op =
        depth_test ? depth_func_raw : Pica::FramebufferRegs::CompareFunc::Always;
    pipeline_info.state.depth_stencil.depth_test_enable.Assign(depth_test);
    pipeline_info.state.depth_stencil.depth_compare_op.Assign(depth_op);
    pipeline_info.state.depth_stencil.depth_write_enable.Assign(depth_write);
}

void RasterizerMetal::MakeSoftwareVertexLayout() {
    constexpr std::array<u32, 8> sizes = {4, 4, 2, 2, 2, 1, 4, 3};
    software_layout = VertexLayout{};
    software_layout.binding_count = 1;
    software_layout.attribute_count = 8;

    software_layout.bindings[0].binding.Assign(0);
    software_layout.bindings[0].fixed.Assign(0);
    software_layout.bindings[0].byte_count.Assign(sizeof(HardwareVertex));

    u32 offset = 0;
    for (u32 i = 0; i < 8; ++i) {
        auto& attr = software_layout.attributes[i];
        attr.binding.Assign(0);
        attr.location.Assign(i);
        attr.offset.Assign(offset);
        attr.type.Assign(PipelineRegs::VertexAttributeFormat::FLOAT);
        attr.size.Assign(sizes[i]);
        offset += sizes[i] * sizeof(f32);
    }
}

bool RasterizerMetal::SetupVertexArray() {
    const auto [vs_input_index_min, vs_input_index_max, vs_input_size] = vertex_info;
    (void)vs_input_size;
    if (vs_input_index_max < vs_input_index_min) {
        return false;
    }
    const auto& vertex_attributes = regs.pipeline.vertex_attributes;
    const PAddr base_address = vertex_attributes.GetPhysicalBaseAddress();
    const u32 stride_alignment = instance.GetMinVertexStrideAlignment();
    const u32 vertex_num = vs_input_index_max - vs_input_index_min + 1;

    // Flush any GPU-rendered vertex buffers and compute exact aligned reservation (including the
    // trailing fixed-attribute block) BEFORE mapping stream_buffer so FlushRegion can never run
    // inside an open Map(), fixed attributes never wrap away from vertex buffers, and every offset
    // stays strictly within STREAM_BUFFER_SIZE.
    constexpr u32 fixed_bytes = 16u * sizeof(Common::Vec4f);
    constexpr u32 max_binding_stride = 2044u; // Fits 11-bit VertexBinding::byte_count, 4-byte aligned.
    struct LoaderComponentPlan {
        u32 src_off{0};
        u32 dst_off{0};
        u32 attr_stride{0};
        u32 input_reg{0};
        PipelineRegs::VertexAttributeFormat format{};
        u32 size{0};
    };
    struct LoaderPlan {
        bool active{false};
        bool needs_repack{false};
        u32 dst_stride{0};
        u32 comp_count{0};
        std::array<LoaderComponentPlan, 12> comps{};
    };
    std::array<LoaderPlan, 12> loader_plans{};

    u64 exact_reserve = 0;
    for (std::size_t li = 0;
         li < std::size(vertex_attributes.attribute_loaders) && li < loader_plans.size(); ++li) {
        const auto& loader = vertex_attributes.attribute_loaders[li];
        if (loader.component_count == 0 || loader.byte_count == 0) {
            continue;
        }
        const PAddr data_addr =
            base_address + loader.data_offset + (vs_input_index_min * loader.byte_count);
        const u32 src_bytes = vertex_num * loader.byte_count;
        res_cache.FlushRegion(data_addr, src_bytes);

        auto& plan = loader_plans[li];
        plan.active = true;
        const u32 raw_aligned_stride = Common::AlignUp<u32>(loader.byte_count, stride_alignment);
        u32 src_off = 0;
        u32 dst_off = 0;
        u32 dst_end = 0;
        for (u32 comp = 0; comp < loader.component_count && comp < 12; ++comp) {
            const u32 attribute_index = loader.GetComponent(comp);
            if (attribute_index >= 12) {
                // Attribute ids 12..15 signify 4..16-byte paddings aligned to 4 bytes.
                src_off = Common::AlignUp(src_off, 4u) + (attribute_index - 11u) * 4u;
                dst_off = Common::AlignUp(dst_off, 4u) + (attribute_index - 11u) * 4u;
                continue;
            }
            const u32 size = vertex_attributes.GetNumElements(attribute_index);
            if (size == 0) {
                continue;
            }
            src_off = Common::AlignUp(src_off, vertex_attributes.GetElementSizeInBytes(attribute_index));
            // Apple Metal strictly requires MTLVertexAttributeDescriptor.offset to be 4-byte
            // aligned; misaligned PICA offsets (e.g. +2/+3 after SHORT3/BYTE3) trigger SIGABRT
            // inside MTLReportFailure. Repack only affected loaders into 4-byte-aligned slots.
            dst_off = Common::AlignUp(dst_off, 4u);
            const u32 attr_stride = vertex_attributes.GetStride(attribute_index);
            const u32 input_reg = regs.vs.GetRegisterForAttribute(attribute_index);
            if (input_reg < MAX_VERTEX_ATTRIBUTES && src_off + attr_stride <= raw_aligned_stride &&
                dst_off + attr_stride <= max_binding_stride && plan.comp_count < plan.comps.size()) {
                if (src_off != dst_off) {
                    plan.needs_repack = true;
                }
                plan.comps[plan.comp_count++] = LoaderComponentPlan{
                    .src_off = src_off,
                    .dst_off = dst_off,
                    .attr_stride = attr_stride,
                    .input_reg = input_reg,
                    .format = vertex_attributes.GetFormat(attribute_index),
                    .size = size,
                };
                dst_end = std::max(dst_end, dst_off + attr_stride);
            }
            src_off += attr_stride;
            dst_off += attr_stride;
        }

        const u32 base_stride = plan.needs_repack
                                    ? std::max<u32>(loader.byte_count, dst_end)
                                    : raw_aligned_stride;
        plan.dst_stride = std::min<u32>(max_binding_stride,
                                        Common::AlignUp<u32>(std::max<u32>(4u, base_stride),
                                                             std::max<u32>(4u, stride_alignment)));
        const u64 data_size = static_cast<u64>(vertex_num) * plan.dst_stride;
        exact_reserve += Common::AlignUp<u64>(data_size, 16u);
    }
    const u64 total_reserve = exact_reserve + fixed_bytes;
    if (total_reserve > STREAM_BUFFER_SIZE) {
        LOG_WARNING(Render, "Metal: vertex array reservation {} exceeds StreamBuffer capacity",
                    total_reserve);
        return false;
    }

    auto [array_ptr, array_offset, _] = stream_buffer.Map(static_cast<u32>(total_reserve), 16);
    if (!array_ptr) {
        return false;
    }

    VertexLayout& layout = pipeline_info.state.vertex_layout;
    layout = VertexLayout{};
    layout.binding_count = 0;
    layout.attribute_count = 16;
    enable_attributes.fill(false);

    u32 buffer_offset = 0;
    for (std::size_t li = 0;
         li < std::size(vertex_attributes.attribute_loaders) && li < loader_plans.size(); ++li) {
        const auto& loader = vertex_attributes.attribute_loaders[li];
        const auto& plan = loader_plans[li];
        if (!plan.active) {
            continue;
        }
        if (layout.binding_count >= MAX_VERTEX_BINDINGS - 1u) {
            break;
        }

        for (u32 c = 0; c < plan.comp_count; ++c) {
            const auto& comp = plan.comps[c];
            if (comp.dst_off + comp.attr_stride <= plan.dst_stride) {
                auto& attr = layout.attributes[comp.input_reg];
                attr.binding.Assign(layout.binding_count);
                attr.location.Assign(comp.input_reg);
                attr.offset.Assign(comp.dst_off);
                attr.type.Assign(comp.format);
                attr.size.Assign(comp.size);
                enable_attributes[comp.input_reg] = true;
            }
        }

        const u32 dst_stride = plan.dst_stride;
        const PAddr data_addr =
            base_address + loader.data_offset + (vs_input_index_min * loader.byte_count);
        const u32 data_size = vertex_num * dst_stride;

        const auto src_span = memory.GetPhysicalSpan(data_addr);
        const u8* src_ptr = src_span.data();
        const std::size_t avail = src_span.size();
        if (src_ptr && avail > 0) {
            if (!plan.needs_repack && dst_stride == loader.byte_count) {
                const std::size_t to_copy = std::min<std::size_t>(data_size, avail);
                std::memcpy(array_ptr + buffer_offset, src_ptr, to_copy);
                if (to_copy < data_size) {
                    std::memset(array_ptr + buffer_offset + to_copy, 0, data_size - to_copy);
                }
            } else if (!plan.needs_repack) {
                for (u32 v = 0; v < vertex_num; ++v) {
                    const std::size_t src_off = static_cast<std::size_t>(v) * loader.byte_count;
                    u8* dst_v =
                        array_ptr + buffer_offset + static_cast<std::size_t>(v) * dst_stride;
                    const std::size_t copy_len =
                        std::min<std::size_t>(loader.byte_count, dst_stride);
                    if (src_off + copy_len <= avail) {
                        std::memcpy(dst_v, src_ptr + src_off, copy_len);
                    } else if (src_off < avail) {
                        const std::size_t part = avail - src_off;
                        std::memcpy(dst_v, src_ptr + src_off, part);
                        std::memset(dst_v + part, 0, copy_len - part);
                    } else {
                        std::memset(dst_v, 0, copy_len);
                    }
                    if (copy_len < dst_stride) {
                        std::memset(dst_v + copy_len, 0, dst_stride - copy_len);
                    }
                }
            } else {
                std::memset(array_ptr + buffer_offset, 0, data_size);
                for (u32 v = 0; v < vertex_num; ++v) {
                    const std::size_t v_src_base = static_cast<std::size_t>(v) * loader.byte_count;
                    if (v_src_base >= avail) {
                        break;
                    }
                    u8* dst_v =
                        array_ptr + buffer_offset + static_cast<std::size_t>(v) * dst_stride;
                    for (u32 c = 0; c < plan.comp_count; ++c) {
                        const auto& comp = plan.comps[c];
                        const std::size_t src_off = v_src_base + comp.src_off;
                        if (src_off >= avail) {
                            continue;
                        }
                        const std::size_t to_copy =
                            std::min<std::size_t>(comp.attr_stride, avail - src_off);
                        std::memcpy(dst_v + comp.dst_off, src_ptr + src_off, to_copy);
                    }
                }
            }
        } else {
            std::memset(array_ptr + buffer_offset, 0, data_size);
        }

        auto& binding = layout.bindings[layout.binding_count];
        binding.binding.Assign(layout.binding_count);
        binding.fixed.Assign(0);
        binding.byte_count.Assign(dst_stride);
        binding_offsets[layout.binding_count] = array_offset + buffer_offset;
        ++layout.binding_count;

        buffer_offset += Common::AlignUp<u32>(data_size, 16);
    }

    // Prune vertex buffer bindings not referenced by any surviving attribute (padding-only
    // loaders, size==0, or out-of-range attributes), because Metal rejects any layout slot with
    // stride > 0 when no MTLVertexAttributeDescriptor sets bufferIndex to it.
    std::array<bool, MAX_VERTEX_BINDINGS> binding_used{};
    for (u32 reg = 0; reg < MAX_VERTEX_ATTRIBUTES; ++reg) {
        if (!enable_attributes[reg]) {
            continue;
        }
        const u32 b_idx = layout.attributes[reg].binding.Value();
        if (b_idx < layout.binding_count) {
            binding_used[b_idx] = true;
        } else {
            enable_attributes[reg] = false;
            layout.attributes[reg] = VertexAttribute{};
        }
    }
    std::array<u32, MAX_VERTEX_BINDINGS> binding_remap{};
    u8 compacted_bindings = 0;
    for (u32 old_b = 0; old_b < layout.binding_count; ++old_b) {
        if (!binding_used[old_b]) {
            continue;
        }
        binding_remap[old_b] = compacted_bindings;
        if (compacted_bindings != old_b) {
            layout.bindings[compacted_bindings] = layout.bindings[old_b];
            layout.bindings[compacted_bindings].binding.Assign(compacted_bindings);
            binding_offsets[compacted_bindings] = binding_offsets[old_b];
        }
        ++compacted_bindings;
    }
    for (u32 k = compacted_bindings; k < layout.binding_count; ++k) {
        layout.bindings[k] = VertexBinding{};
        binding_offsets[k] = 0;
    }
    layout.binding_count = compacted_bindings;
    for (u32 reg = 0; reg < MAX_VERTEX_ATTRIBUTES; ++reg) {
        if (enable_attributes[reg]) {
            const u32 old_b = layout.attributes[reg].binding.Value();
            layout.attributes[reg].binding.Assign(binding_remap[old_b]);
        }
    }

    varying_vs_attr_mask = 0u;
    for (u32 reg = 0; reg < 16u; ++reg) {
        if (enable_attributes[reg]) {
            varying_vs_attr_mask |= static_cast<u16>(1u << reg);
        }
    }

    const u32 fixed_used =
        SetupFixedAttribs(array_ptr + buffer_offset, array_offset + buffer_offset);
    stream_buffer.Commit(buffer_offset + fixed_used);
    return true;
}

u32 RasterizerMetal::SetupFixedAttribs(u8* fixed_ptr, u32 fixed_offset) {
    const auto& vertex_attributes = regs.pipeline.vertex_attributes;
    VertexLayout& layout = pipeline_info.state.vertex_layout;

    // Upload all 16 possible default/fixed attributes into the pre-reserved tail slice
    constexpr u32 fixed_bytes = 16u * sizeof(Common::Vec4f);
    auto* fixed_vecs = reinterpret_cast<Common::Vec4f*>(fixed_ptr);

    const u32 fixed_binding = layout.binding_count;
    bool any_fixed = false;

    for (u32 i = 0; i < 16; ++i) {
        if (vertex_attributes.IsDefaultAttribute(i)) {
            const u32 reg = regs.vs.GetRegisterForAttribute(i);
            if (!enable_attributes[reg]) {
                const auto& def = pica.input_default_attributes[i];
                const std::array<f32, 4> def_v{def.x.ToFloat32(), def.y.ToFloat32(),
                                               def.z.ToFloat32(), def.w.ToFloat32()};
                fixed_vecs[reg] = Common::Vec4f{def_v[0], def_v[1], def_v[2], def_v[3]};
                fixed_vs_attrs[reg] = def_v;
                auto& attr = layout.attributes[reg];
                attr.binding.Assign(fixed_binding);
                attr.location.Assign(reg);
                attr.offset.Assign(reg * sizeof(Common::Vec4f));
                attr.type.Assign(PipelineRegs::VertexAttributeFormat::FLOAT);
                attr.size.Assign(4);
                enable_attributes[reg] = true;
                any_fixed = true;
            }
        }
    }

    // Ensure every attribute slot 0..15 has a valid binding so MSL stage_in reads safely
    for (u32 reg = 0; reg < 16; ++reg) {
        if (!enable_attributes[reg]) {
            fixed_vecs[reg] = Common::Vec4f{0.0f, 0.0f, 0.0f, 1.0f};
            fixed_vs_attrs[reg] = {0.0f, 0.0f, 0.0f, 1.0f};
            auto& attr = layout.attributes[reg];
            attr.binding.Assign(fixed_binding);
            attr.location.Assign(reg);
            attr.offset.Assign(reg * sizeof(Common::Vec4f));
            attr.type.Assign(PipelineRegs::VertexAttributeFormat::FLOAT);
            attr.size.Assign(4);
            any_fixed = true;
        }
    }

    if (any_fixed && fixed_binding < MAX_VERTEX_BINDINGS) {
        auto& binding = layout.bindings[fixed_binding];
        binding.binding.Assign(fixed_binding);
        binding.fixed.Assign(1);
        binding.byte_count.Assign(fixed_bytes);
        binding_offsets[fixed_binding] = fixed_offset;
        ++layout.binding_count;
        return fixed_bytes;
    }
    return 0;
}

bool RasterizerMetal::SetupVertexShader() {
    return pipeline_cache.UseProgrammableVertexShader(regs, pica.vs_setup,
                                                      pipeline_info.state.vertex_layout);
}

void RasterizerMetal::SyncAndUploadLUTsLF() {
    if (luts_lf_initialized && !pica.lighting.lut_dirty && !pica.fog.lut_dirty) {
        return;
    }

    static_assert(sizeof(LutHalf2) == 4, "LUT half2 entry size mismatch");
    constexpr u32 kLightEntries = 256u;
    constexpr u32 kFogEntries = 128u;
    constexpr u32 kNumLights = Pica::LightingRegs::NumLightingSampler;
    constexpr u32 kLightBytes = kLightEntries * sizeof(LutHalf2);
    constexpr u32 kFogBytes = kFogEntries * sizeof(LutHalf2);
    constexpr u32 kTotalBytes = kNumLights * kLightBytes + kFogBytes;

    if (!cached_luts_lf) {
        cached_luts_lf = std::make_unique<CachedLutsLF>();
        luts_lf_initialized = false;
    }

    // Bind texture_lf_buffer at offset 0 and store absolute half2 indices in fs_data so
    // incremental updates never invalidate untouched LUTs; refresh all 25 entries before wrap.
    // Tightly packed buffer reads stay in Apple9's L1 data/constant cache instead of competing
    // for TMU bandwidth via a linear RG16Float texture view.
    auto upload_full = [&]() {
        auto [ptr, offset, _] = texture_lf_buffer.Map(kTotalBytes, 16);
        if (!ptr) {
            return;
        }
        auto* dst = reinterpret_cast<LutHalf2*>(ptr);
        const u32 base_elem = static_cast<u32>(offset / sizeof(LutHalf2));

        for (u32 idx = 0; idx < kNumLights; ++idx) {
            const auto& lut = pica.lighting.luts[idx];
            auto& cached = cached_luts_lf->lighting[idx];
            for (u32 i = 0; i < kLightEntries; ++i) {
                const LutHalf2 entry{static_cast<__fp16>(lut[i].ToFloat()),
                                     static_cast<__fp16>(lut[i].DiffToFloat())};
                cached[i] = entry;
                dst[idx * kLightEntries + i] = entry;
            }
            fs_data.lighting_lut_offset[idx >> 2][idx & 3] =
                static_cast<s32>(base_elem + idx * kLightEntries);
        }

        const u32 fog_local = kNumLights * kLightEntries;
        for (u32 i = 0; i < kFogEntries; ++i) {
            const LutHalf2 entry{static_cast<__fp16>(pica.fog.lut[i].ToFloat()),
                                 static_cast<__fp16>(pica.fog.lut[i].DiffToFloat())};
            cached_luts_lf->fog[i] = entry;
            dst[fog_local + i] = entry;
        }
        fs_data.fog_lut_offset = static_cast<s32>(base_elem + fog_local);

        texture_lf_buffer.Commit(kTotalBytes);
        lut_lf_offset = 0;
        luts_lf_initialized = true;
        pica.lighting.lut_dirty = false;
        pica.fog.lut_dirty = false;
        fs_data_dirty = true;
    };

    if (!luts_lf_initialized) {
        upload_full();
        return;
    }

    u32 dirty_light_mask = 0;
    u32 changed_lights = 0;
    if (pica.lighting.lut_dirty) {
        for (u32 idx = 0; idx < kNumLights; ++idx) {
            const auto& lut = pica.lighting.luts[idx];
            auto& cached = cached_luts_lf->lighting[idx];
            bool diff = false;
            for (u32 i = 0; i < kLightEntries; ++i) {
                const LutHalf2 entry{static_cast<__fp16>(lut[i].ToFloat()),
                                     static_cast<__fp16>(lut[i].DiffToFloat())};
                if (std::memcmp(&entry, &cached[i], sizeof(LutHalf2)) != 0) {
                    cached[i] = entry;
                    diff = true;
                }
            }
            if (diff) {
                dirty_light_mask |= (1u << idx);
                ++changed_lights;
            }
        }
    }

    bool fog_changed = false;
    if (pica.fog.lut_dirty) {
        for (u32 i = 0; i < kFogEntries; ++i) {
            const LutHalf2 entry{static_cast<__fp16>(pica.fog.lut[i].ToFloat()),
                                 static_cast<__fp16>(pica.fog.lut[i].DiffToFloat())};
            if (std::memcmp(&entry, &cached_luts_lf->fog[i], sizeof(LutHalf2)) != 0) {
                cached_luts_lf->fog[i] = entry;
                fog_changed = true;
            }
        }
    }

    if (changed_lights == 0 && !fog_changed) {
        pica.lighting.lut_dirty = false;
        pica.fog.lut_dirty = false;
        return;
    }

    const u32 needed_bytes = changed_lights * kLightBytes + (fog_changed ? kFogBytes : 0u);
    if (texture_lf_buffer.WillWrap(needed_bytes, 16)) {
        upload_full();
        return;
    }

    auto [ptr, offset, invalidated] = texture_lf_buffer.Map(needed_bytes, 16);
    if (!ptr) {
        luts_lf_initialized = false;
        return;
    }
    if (invalidated) {
        texture_lf_buffer.Commit(0);
        upload_full();
        return;
    }

    auto* dst = reinterpret_cast<LutHalf2*>(ptr);
    const u32 base_elem = static_cast<u32>(offset / sizeof(LutHalf2));
    u32 cur_elem = 0;

    u32 mask = dirty_light_mask;
    while (mask != 0) {
        const u32 idx = static_cast<u32>(__builtin_ctz(mask));
        mask &= (mask - 1u);
        std::memcpy(dst + cur_elem, cached_luts_lf->lighting[idx].data(), kLightBytes);
        fs_data.lighting_lut_offset[idx >> 2][idx & 3] =
            static_cast<s32>(base_elem + cur_elem);
        cur_elem += kLightEntries;
    }

    if (fog_changed) {
        std::memcpy(dst + cur_elem, cached_luts_lf->fog.data(), kFogBytes);
        fs_data.fog_lut_offset = static_cast<s32>(base_elem + cur_elem);
        cur_elem += kFogEntries;
    }

    texture_lf_buffer.Commit(needed_bytes);
    lut_lf_offset = 0;
    pica.lighting.lut_dirty = false;
    pica.fog.lut_dirty = false;
    fs_data_dirty = true;
}

void RasterizerMetal::SyncAndUploadLUTs() {
    if (!pica.proctex.table_dirty) {
        return;
    }

    constexpr u32 rg_count = 128 * 3;
    constexpr u32 rg_bytes = rg_count * sizeof(Common::Vec2f);
    {
        auto [ptr, offset, _] = texture_rg_buffer.Map(rg_bytes, 16);
        if (!ptr) {
            return;
        }
        auto* dst = reinterpret_cast<Common::Vec2f*>(ptr);
        for (u32 i = 0; i < 128; ++i) {
            dst[i] = {pica.proctex.noise_table[i].ToFloat(),
                      pica.proctex.noise_table[i].DiffToFloat()};
            dst[128 + i] = {pica.proctex.color_map_table[i].ToFloat(),
                            pica.proctex.color_map_table[i].DiffToFloat()};
            dst[256 + i] = {pica.proctex.alpha_map_table[i].ToFloat(),
                            pica.proctex.alpha_map_table[i].DiffToFloat()};
        }
        texture_rg_buffer.Commit(rg_bytes);
        lut_rg_offset = offset;
        fs_data.proctex_noise_lut_offset = 0;
        fs_data.proctex_color_map_offset = 128;
        fs_data.proctex_alpha_map_offset = 256;
    }

    constexpr u32 rgba_count = 256 * 2;
    constexpr u32 rgba_bytes = rgba_count * sizeof(Common::Vec4f);
    {
        auto [ptr, offset, _] = texture_rgba_buffer.Map(rgba_bytes, 16);
        if (!ptr) {
            return;
        }
        auto* dst = reinterpret_cast<Common::Vec4f*>(ptr);
        for (u32 i = 0; i < 256; ++i) {
            dst[i] = pica.proctex.color_table[i].ToVector() / 255.0f;
            dst[256 + i] = pica.proctex.color_diff_table[i].ToVector() / 255.0f;
        }
        texture_rgba_buffer.Commit(rgba_bytes);
        lut_rgba_offset = offset;
        fs_data.proctex_lut_offset = 0;
        fs_data.proctex_diff_lut_offset = 256;
    }

    pica.proctex.table_dirty = 0;
    fs_data_dirty = true;
}

void RasterizerMetal::SyncTextureUnits(VideoCore::SurfaceId fb_color_id, bool shadow_rendering,
                                       u8 used_tex_mask, bool& tex0_is_2d, u8& tex0_diag_kind,
                                       bool allow_feedback_swap, bool* feedback_swapped) {
    tex0_is_2d = false;
    tex0_diag_kind = 0;
    if (feedback_swapped) {
        *feedback_swapped = false;
    }
    id<MTLTexture> fb_feedback_view = nil;
    using TexType = Pica::TexturingRegs::TextureConfig::TextureType;
    // Snapshot ARC Metal handles up front instead of keeping Surface&/Sampler& references across
    // GetTextureSurface()/GetTextureCube()/GetSampler(), which can trigger SlotVector::Reserve()!
    id<MTLTexture> null_2d_storage = res_cache.GetSurface(VideoCore::NULL_SURFACE_ID).StorageView();
    id<MTLTexture> null_2d_view = res_cache.GetSurface(VideoCore::NULL_SURFACE_ID).SampleView();
    id<MTLTexture> null_cube_storage =
        res_cache.GetSurface(VideoCore::NULL_SURFACE_CUBE_ID).StorageView();
    id<MTLTexture> null_cube_view =
        res_cache.GetSurface(VideoCore::NULL_SURFACE_CUBE_ID).SampleView();
    id<MTLSamplerState> null_smp_handle = res_cache.GetSampler(VideoCore::NULL_SAMPLER_ID).Handle();

    user_config.use_custom_normal.Assign(0);
    const auto pica_textures = regs.texturing.GetTextures();

    // Always keep slot 0 valid for the precompiled async fallback shader even if the
    // specialized shader omits tex0; skip cache lookups for any unit unused by the FS.
    if ((used_tex_mask & 0x01u) == 0) {
        bound_textures[TEXTURE_SLOT_TEX0] = null_2d_view;
        bound_samplers[0] = null_smp_handle;
    }

    for (u32 i = 0; i < pica_textures.size(); ++i) {
        if ((used_tex_mask & static_cast<u8>(1u << i)) == 0) {
            continue;
        }
        const auto& tex = pica_textures[i];
        if (!tex.enabled) {
            bound_textures[i] = null_2d_view;
            bound_samplers[i] = null_smp_handle;
            if (i == 0) {
                bound_textures[TEXTURE_SLOT_TEX_CUBE] = null_cube_view;
                bound_textures[TEXTURE_SLOT_SHADOW_2D] = null_2d_storage;
                bound_textures[TEXTURE_SLOT_SHADOW_CUBE] = null_cube_storage;
            }
            continue;
        }

        if (i == 0 && tex.config.type.Value() == TexType::TextureCube) {
            using CubeFace = Pica::TexturingRegs::CubeFace;
            if (tex.config.width == 0) {
                bound_textures[TEXTURE_SLOT_TEX_CUBE] = null_cube_view;
                bound_textures[TEXTURE_SLOT_SHADOW_2D] = null_2d_storage;
                bound_textures[TEXTURE_SLOT_SHADOW_CUBE] = null_cube_storage;
                bound_textures[TEXTURE_SLOT_TEX0] = null_2d_view;
                bound_samplers[0] = null_smp_handle;
                continue;
            }
            {
                const u32 tf_idx = static_cast<u32>(tex.format);
                if (tf_idx < 32u) {
                    LiveMetrics::RecordPicaBit(instance.Metrics().pica_tex_fmt_mask, 1u << tf_idx);
                }
                tex0_diag_kind = 1u; // TexCube
            }
            const u32 clamped_levels = std::max<u32>(
                1u, VideoCore::MipLevels(tex.config.width, tex.config.width,
                                         tex.config.lod.max_level));
            const VideoCore::TextureCubeConfig cube_cfg{
                .px = regs.texturing.GetCubePhysicalAddress(CubeFace::PositiveX),
                .nx = regs.texturing.GetCubePhysicalAddress(CubeFace::NegativeX),
                .py = regs.texturing.GetCubePhysicalAddress(CubeFace::PositiveY),
                .ny = regs.texturing.GetCubePhysicalAddress(CubeFace::NegativeY),
                .pz = regs.texturing.GetCubePhysicalAddress(CubeFace::PositiveZ),
                .nz = regs.texturing.GetCubePhysicalAddress(CubeFace::NegativeZ),
                .width = tex.config.width,
                .levels = clamped_levels,
                .format = tex.format,
            };
            Surface& cube = res_cache.GetTextureCube(cube_cfg);
            Sampler& smp = res_cache.GetSampler(tex.config);
            id<MTLTexture> cview = cube.SampleView();
            bound_textures[TEXTURE_SLOT_TEX_CUBE] = cview ? cview : null_cube_view;
            bound_textures[TEXTURE_SLOT_SHADOW_2D] = null_2d_storage;
            bound_textures[TEXTURE_SLOT_SHADOW_CUBE] = null_cube_storage;
            bound_textures[TEXTURE_SLOT_TEX0] = null_2d_view;
            bound_samplers[0] = smp.Handle();
            continue;
        }

        if (i == 0 && tex.config.type.Value() == TexType::Shadow2D) {
            {
                const u32 tf_idx = static_cast<u32>(tex.format);
                if (tf_idx < 32u) {
                    LiveMetrics::RecordPicaBit(instance.Metrics().pica_tex_fmt_mask, 1u << tf_idx);
                }
                tex0_diag_kind = 2u; // Shadow2D
            }
            Surface& surf = res_cache.GetTextureSurface(tex);
            Sampler& smp = res_cache.GetSampler(tex.config);
            const bool uniform_unshadowed =
                const_unshadowed_2d_storage != nil &&
                fs_data.shadow_texture_bias > 0 &&
                surf.IsUniformClearWhite();
            id<MTLTexture> sview = nil;
            if (uniform_unshadowed) {
                sview = const_unshadowed_2d_storage;
            } else {
                surf.flags |= VideoCore::SurfaceFlagBits::ShadowSource;
                sview = surf.StorageView();
            }
            bound_textures[TEXTURE_SLOT_SHADOW_2D] = sview ? sview : null_2d_storage;
            bound_textures[TEXTURE_SLOT_SHADOW_CUBE] = null_cube_storage;
            bound_textures[TEXTURE_SLOT_TEX_CUBE] = null_cube_view;
            bound_textures[TEXTURE_SLOT_TEX0] = null_2d_view;
            bound_samplers[0] = smp.Handle();
            continue;
        }

        if (i == 0 && tex.config.type.Value() == TexType::ShadowCube) {
            using CubeFace = Pica::TexturingRegs::CubeFace;
            if (tex.config.width == 0) {
                bound_textures[TEXTURE_SLOT_SHADOW_CUBE] = null_cube_storage;
                bound_textures[TEXTURE_SLOT_TEX_CUBE] = null_cube_view;
                bound_textures[TEXTURE_SLOT_SHADOW_2D] = null_2d_storage;
                bound_textures[TEXTURE_SLOT_TEX0] = null_2d_view;
                bound_samplers[0] = null_smp_handle;
                continue;
            }
            {
                const u32 tf_idx = static_cast<u32>(tex.format);
                if (tf_idx < 32u) {
                    LiveMetrics::RecordPicaBit(instance.Metrics().pica_tex_fmt_mask, 1u << tf_idx);
                }
                tex0_diag_kind = 3u; // ShadowCube
            }
            const VideoCore::TextureCubeConfig cube_cfg{
                .px = regs.texturing.GetCubePhysicalAddress(CubeFace::PositiveX),
                .nx = regs.texturing.GetCubePhysicalAddress(CubeFace::NegativeX),
                .py = regs.texturing.GetCubePhysicalAddress(CubeFace::PositiveY),
                .ny = regs.texturing.GetCubePhysicalAddress(CubeFace::NegativeY),
                .pz = regs.texturing.GetCubePhysicalAddress(CubeFace::PositiveZ),
                .nz = regs.texturing.GetCubePhysicalAddress(CubeFace::NegativeZ),
                .width = tex.config.width,
                .levels = 1,
                .format = tex.format,
            };
            Surface& cube = res_cache.GetTextureCube(cube_cfg);
            cube.flags |= VideoCore::SurfaceFlagBits::ShadowSource;
            id<MTLTexture> scview = cube.StorageView();
            bound_textures[TEXTURE_SLOT_SHADOW_CUBE] =
                (scview && scview.textureType == MTLTextureType2DArray) ? scview : null_cube_storage;
            bound_textures[TEXTURE_SLOT_TEX_CUBE] = null_cube_view;
            bound_textures[TEXTURE_SLOT_SHADOW_2D] = null_2d_storage;
            bound_textures[TEXTURE_SLOT_TEX0] = null_2d_view;
            bound_samplers[0] = null_smp_handle;
            continue;
        }

        if (i == 0) {
            tex0_is_2d = true;
            bound_textures[TEXTURE_SLOT_TEX_CUBE] = null_cube_view;
            bound_textures[TEXTURE_SLOT_SHADOW_2D] = null_2d_storage;
            bound_textures[TEXTURE_SLOT_SHADOW_CUBE] = null_cube_storage;
        }

        {
            const u32 tf_idx = static_cast<u32>(tex.format);
            if (tf_idx < 32u) {
                LiveMetrics::RecordPicaBit(instance.Metrics().pica_tex_fmt_mask, 1u << tf_idx);
            }
        }
        Surface& surf = res_cache.GetTextureSurface(tex);
        Sampler& smp = res_cache.GetSampler(tex.config);
        const bool is_feedback =
            fb_color_id && (&res_cache.GetSurface(fb_color_id) == &surf);
        id<MTLTexture> view = nil;
        if (is_feedback) {
            if (!fb_feedback_view) {
                if (allow_feedback_swap && !shadow_rendering) {
                    bool swapped = false;
                    fb_feedback_view = surf.TrySwapFeedbackCopy(swapped);
                    if (feedback_swapped) {
                        *feedback_swapped = swapped;
                    }
                } else {
                    fb_feedback_view = surf.CopyImageView();
                }
            }
            view = fb_feedback_view;
        } else {
            view = surf.SampleView();
        }
        bound_textures[i] = view ? view : null_2d_view;
        bound_samplers[i] = smp.Handle();

        if (i == 0 && surf.CustomNormalView() != nil) {
            bound_textures[TEXTURE_SLOT_NORMAL] = surf.CustomNormalView();
            user_config.use_custom_normal.Assign(1);
        }
    }
}

void RasterizerMetal::RefreshCachedVSPica() {
    if (!vs_pica_uploaded) {
        cached_vs_pica.SetFromRegs(pica.vs_setup);
        pica.vs_setup.uniforms_bi_dirty = false;
        pica.vs_setup.uniforms_f_dirty_lo = 0;
        pica.vs_setup.uniforms_f_dirty_hi = 0;
        vs_pica_pending_upload = true;
    } else if (pica.vs_setup.uniforms_bi_dirty || pica.vs_setup.uniforms_f_dirty_lo != 0 ||
               pica.vs_setup.uniforms_f_dirty_hi != 0) {
        cached_vs_pica.UpdateFromRegs(pica.vs_setup);
        vs_pica_pending_upload = true;
    }
}

bool RasterizerMetal::ResolvePrimaryColorAlpha(bool accelerate, u8& out_lo, u8& out_hi) noexcept {
    out_lo = 0u;
    out_hi = 255u;
    if (!accelerate) {
        return false;
    }
    const auto cmap = pipeline_cache.CurrentVSColorAlphaMap();
    if (cmap.mode == VSColorAlphaMap::Mode::ConstOne) {
        out_lo = 255u;
        out_hi = 255u;
        return true;
    }
    if (cmap.mode == VSColorAlphaMap::Mode::ConstZero) {
        out_lo = 0u;
        out_hi = 0u;
        return true;
    }
    if (cmap.mode != VSColorAlphaMap::Mode::MappedOut || cmap.out_reg >= 16u ||
        cmap.out_comp >= 4u) {
        return false;
    }

    const u64 vs_hash = pipeline_cache.CurrentVSHash();
    if (vs_hash == 0u) {
        return false;
    }
    RefreshCachedVSPica();
    RawVSPicaUniforms raw_pica{};
    std::memcpy(&raw_pica, &cached_vs_pica, sizeof(raw_pica));
    const u32 b_mask = raw_pica.b;
    const u16 var_mask = varying_vs_attr_mask;

    u64 key = vs_hash ^ (static_cast<u64>(cmap.main_offset) * 0x9E3779B97F4A7C15ULL);
    key ^= static_cast<u64>(b_mask) << 16u;
    key ^= static_cast<u64>(var_mask);
    key ^= (static_cast<u64>(cmap.out_reg) << 8u) | static_cast<u64>(cmap.out_comp);
    key ^= key >> 33u;
    key *= 0xFF51AFD7ED558CCDULL;
    key ^= key >> 33u;
    VSAlphaCacheEntry& ce = vs_alpha_cache[static_cast<std::size_t>(key % VSAlphaCacheSize)];

    using nihstro::Instruction;
    using nihstro::OpCode;
    using nihstro::RegisterType;
    using nihstro::SourceRegister;
    using nihstro::SwizzlePattern;

    const auto& code = pica.vs_setup.GetProgramCode();
    const auto& swizzles = pica.vs_setup.GetSwizzleData();
    const u32 code_size = static_cast<u32>(code.size());

    auto sel_comp = [](u32 s_idx, const SwizzlePattern& swz, int c) noexcept -> u32 {
        SwizzlePattern::Selector sel = SwizzlePattern::Selector::x;
        if (s_idx == 1u) sel = swz.GetSelectorSrc1(c);
        else if (s_idx == 2u) sel = swz.GetSelectorSrc2(c);
        else sel = swz.GetSelectorSrc3(c);
        switch (sel) {
        case SwizzlePattern::Selector::x: return 0u;
        case SwizzlePattern::Selector::y: return 1u;
        case SwizzlePattern::Selector::z: return 2u;
        case SwizzlePattern::Selector::w: return 3u;
        default: return 0u;
        }
    };

    constexpr u32 kMaxSteps = 1024u;
    constexpr u32 kMaxDepth = 4u;

    auto walk_dynamic_range = [&](auto&& self, u32 begin, u32 end, u32 depth, u32& steps,
                                  auto&& invalidate_fn) noexcept -> bool {
        if (depth > kMaxDepth || begin > end || end > code_size) {
            return false;
        }
        u32 q = begin;
        while (q < end) {
            if (++steps > kMaxSteps) {
                return false;
            }
            const Instruction qi = {code[q]};
            const auto qop = qi.opcode.Value();
            const auto qinfo = qop.GetInfo();
            if (qinfo.type == OpCode::Type::Arithmetic) {
                const auto qeff = qop.EffectiveOpCode();
                if (qeff == OpCode::Id::CMP || qeff == OpCode::Id::MOVA) {
                    ++q;
                    continue;
                }
                const u32 swz_idx = qi.common.operand_desc_id;
                if (swz_idx >= swizzles.size()) return false;
                if (!invalidate_fn(qi.common.dest.Value(), SwizzlePattern{swizzles[swz_idx]})) {
                    return false;
                }
                ++q;
                continue;
            }
            if (qinfo.type == OpCode::Type::MultiplyAdd) {
                const u32 swz_idx = qi.mad.operand_desc_id;
                if (swz_idx >= swizzles.size()) return false;
                if (!invalidate_fn(qi.mad.dest.Value(), SwizzlePattern{swizzles[swz_idx]})) {
                    return false;
                }
                ++q;
                continue;
            }
            switch (qop) {
            case OpCode::Id::NOP:
                ++q;
                break;
            case OpCode::Id::CALL:
            case OpCode::Id::CALLU:
            case OpCode::Id::CALLC: {
                const u32 b = qi.flow_control.dest_offset;
                const u32 len = qi.flow_control.num_instructions;
                if (b > code_size || len > code_size - b) return false;
                if (!self(self, b, b + len, depth + 1u, steps, invalidate_fn)) return false;
                ++q;
                break;
            }
            case OpCode::Id::IFU:
            case OpCode::Id::IFC: {
                const u32 qd = qi.flow_control.dest_offset;
                const u32 qlen = qi.flow_control.num_instructions;
                if (qd <= q || qd > end || qlen > end - qd) return false;
                if (!self(self, q + 1u, qd, depth + 1u, steps, invalidate_fn)) return false;
                if (qlen != 0u &&
                    !self(self, qd, qd + qlen, depth + 1u, steps, invalidate_fn)) {
                    return false;
                }
                q = qd + qlen;
                break;
            }
            case OpCode::Id::LOOP: {
                const u32 qd = qi.flow_control.dest_offset;
                if (qd < q || qd >= end) return false;
                if (!self(self, q + 1u, qd + 1u, depth + 1u, steps, invalidate_fn)) return false;
                q = qd + 1u;
                break;
            }
            case OpCode::Id::JMPU:
            case OpCode::Id::JMPC: {
                const u32 qd = qi.flow_control.dest_offset;
                if (qd <= q || qd > end) return false;
                ++q;
                break;
            }
            default:
                return false;
            }
        }
        return true;
    };

    // Phase 1: taint analysis on cache miss
    if (ce.state == VSAlphaCacheEntry::State::Invalid || ce.vs_hash != vs_hash ||
        ce.main_offset != cmap.main_offset || ce.b_mask != b_mask ||
        ce.varying_mask != var_mask || ce.out_reg != cmap.out_reg ||
        ce.out_comp != cmap.out_comp) {
        struct Taint {
            bool unif{true};
            u64 f_lo{0};
            u32 f_hi{0};
            u16 fix{0};
        };
        auto merge_taint = [](const Taint& a, const Taint& b) noexcept -> Taint {
            if (!a.unif || !b.unif) {
                return Taint{false, 0u, 0u, 0u};
            }
            return Taint{true, a.f_lo | b.f_lo, a.f_hi | b.f_hi,
                         static_cast<u16>(a.fix | b.fix)};
        };

        std::array<std::array<Taint, 4>, 16> tmp{};
        std::array<std::array<Taint, 4>, 16> out_regs{};

        auto read_src_taint = [&](const SourceRegister& src_reg, u32 addr_idx,
                                  const SwizzlePattern& swz,
                                  u32 s_idx) noexcept -> std::array<Taint, 4> {
            std::array<Taint, 4> r{};
            if (addr_idx != 0u) {
                r.fill(Taint{false, 0u, 0u, 0u});
                return r;
            }
            const u32 idx = static_cast<u32>(src_reg.GetIndex());
            const auto rtype = src_reg.GetRegisterType();
            for (int c = 0; c < 4; ++c) {
                const u32 sc = sel_comp(s_idx, swz, c);
                switch (rtype) {
                case RegisterType::Input:
                    if (idx < 16u && (var_mask & static_cast<u16>(1u << idx)) == 0u) {
                        r[c] = Taint{true, 0u, 0u, static_cast<u16>(1u << idx)};
                    } else {
                        r[c] = Taint{false, 0u, 0u, 0u};
                    }
                    break;
                case RegisterType::FloatUniform:
                    if (idx < 64u) {
                        r[c] = Taint{true, 1ULL << idx, 0u, 0u};
                    } else if (idx < 96u) {
                        r[c] = Taint{true, 0u, 1u << (idx - 64u), 0u};
                    } else {
                        r[c] = Taint{false, 0u, 0u, 0u};
                    }
                    break;
                case RegisterType::Temporary:
                    r[c] = (idx < 16u) ? tmp[idx][sc] : Taint{false, 0u, 0u, 0u};
                    break;
                default:
                    r[c] = Taint{false, 0u, 0u, 0u};
                    break;
                }
            }
            return r;
        };

        auto write_dest_taint = [&](const nihstro::DestRegister& dest_reg,
                                    const SwizzlePattern& swz,
                                    const std::array<Taint, 4>& val) noexcept -> bool {
            const u32 idx = static_cast<u32>(dest_reg.GetIndex());
            std::array<Taint, 4>* dst = nullptr;
            switch (dest_reg.GetRegisterType()) {
            case RegisterType::Output:
                if (idx >= 16u) return false;
                dst = &out_regs[idx];
                break;
            case RegisterType::Temporary:
                if (idx >= 16u) return false;
                dst = &tmp[idx];
                break;
            default:
                return false;
            }
            for (int c = 0; c < 4; ++c) {
                if (swz.DestComponentEnabled(c)) {
                    (*dst)[c] = val[c];
                }
            }
            return true;
        };

        auto invalidate_taint = [&](const nihstro::DestRegister& dest_reg,
                                    const SwizzlePattern& swz) noexcept -> bool {
            std::array<Taint, 4> dyn{};
            dyn.fill(Taint{false, 0u, 0u, 0u});
            return write_dest_taint(dest_reg, swz, dyn);
        };

        u32 steps = 0;
        auto exec_taint = [&](auto&& self, u32 begin, u32 end, u32 depth) noexcept -> int {
            if (depth > kMaxDepth || begin > end || end > code_size) {
                return -1;
            }
            u32 pc = begin;
            while (pc < end) {
                if (++steps > kMaxSteps) {
                    return -1;
                }
                const Instruction instr = {code[pc]};
                const auto op = instr.opcode.Value();
                const auto info = op.GetInfo();

                if (info.type == OpCode::Type::Arithmetic) {
                    const u32 swz_idx = instr.common.operand_desc_id;
                    if (swz_idx >= swizzles.size()) return -1;
                    const SwizzlePattern swz = {swizzles[swz_idx]};
                    const auto eff = op.EffectiveOpCode();
                    if (eff == OpCode::Id::CMP || eff == OpCode::Id::MOVA) {
                        ++pc;
                        continue;
                    }
                    const bool inv = (info.subtype & OpCode::Info::SrcInversed) != 0;
                    std::array<Taint, 4> res{};
                    res.fill(Taint{false, 0u, 0u, 0u});
                    switch (eff) {
                    case OpCode::Id::MOV:
                    case OpCode::Id::FLR:
                        res = read_src_taint(instr.common.GetSrc1(inv),
                                             !inv ? instr.common.address_register_index : 0u, swz,
                                             1u);
                        break;
                    case OpCode::Id::RCP:
                    case OpCode::Id::RSQ:
                    case OpCode::Id::EX2:
                    case OpCode::Id::LG2: {
                        const auto s1 =
                            read_src_taint(instr.common.GetSrc1(inv),
                                           !inv ? instr.common.address_register_index : 0u, swz,
                                           1u);
                        res.fill(s1[0]);
                        break;
                    }
                    case OpCode::Id::ADD:
                    case OpCode::Id::MUL:
                    case OpCode::Id::MIN:
                    case OpCode::Id::MAX:
                    case OpCode::Id::SGE:
                    case OpCode::Id::SGEI:
                    case OpCode::Id::SLT:
                    case OpCode::Id::SLTI: {
                        const auto s1 =
                            read_src_taint(instr.common.GetSrc1(inv),
                                           !inv ? instr.common.address_register_index : 0u, swz,
                                           1u);
                        const auto s2 =
                            read_src_taint(instr.common.GetSrc2(inv),
                                           inv ? instr.common.address_register_index : 0u, swz,
                                           2u);
                        for (int c = 0; c < 4; ++c) {
                            res[c] = merge_taint(s1[c], s2[c]);
                        }
                        break;
                    }
                    case OpCode::Id::DP3:
                    case OpCode::Id::DP4:
                    case OpCode::Id::DPH:
                    case OpCode::Id::DPHI: {
                        const auto s1 =
                            read_src_taint(instr.common.GetSrc1(inv),
                                           !inv ? instr.common.address_register_index : 0u, swz,
                                           1u);
                        const auto s2 =
                            read_src_taint(instr.common.GetSrc2(inv),
                                           inv ? instr.common.address_register_index : 0u, swz,
                                           2u);
                        const int n1 = (eff == OpCode::Id::DP4) ? 4 : 3;
                        const int n2 = (eff == OpCode::Id::DP3) ? 3 : 4;
                        Taint acc{true, 0u, 0u, 0u};
                        for (int c = 0; c < n1; ++c) acc = merge_taint(acc, s1[c]);
                        for (int c = 0; c < n2; ++c) acc = merge_taint(acc, s2[c]);
                        res.fill(acc);
                        break;
                    }
                    default:
                        break;
                    }
                    if (!write_dest_taint(instr.common.dest.Value(), swz, res)) {
                        return -1;
                    }
                    ++pc;
                    continue;
                }

                if (info.type == OpCode::Type::MultiplyAdd) {
                    const u32 swz_idx = instr.mad.operand_desc_id;
                    if (swz_idx >= swizzles.size()) return -1;
                    const SwizzlePattern swz = {swizzles[swz_idx]};
                    const bool inv = (op.EffectiveOpCode() == OpCode::Id::MADI);
                    const auto s1 = read_src_taint(instr.mad.GetSrc1(inv), 0u, swz, 1u);
                    const auto s2 = read_src_taint(
                        instr.mad.GetSrc2(inv), !inv ? instr.mad.address_register_index : 0u, swz,
                        2u);
                    const auto s3 = read_src_taint(
                        instr.mad.GetSrc3(inv), inv ? instr.mad.address_register_index : 0u, swz,
                        3u);
                    std::array<Taint, 4> res{};
                    for (int c = 0; c < 4; ++c) {
                        res[c] = merge_taint(merge_taint(s1[c], s2[c]), s3[c]);
                    }
                    if (!write_dest_taint(instr.mad.dest.Value(), swz, res)) {
                        return -1;
                    }
                    ++pc;
                    continue;
                }

                switch (op) {
                case OpCode::Id::NOP:
                    ++pc;
                    break;
                case OpCode::Id::END:
                    return 1;
                case OpCode::Id::CALL: {
                    const u32 b = instr.flow_control.dest_offset;
                    const u32 len = instr.flow_control.num_instructions;
                    if (b > code_size || len > code_size - b) return -1;
                    const int rc = self(self, b, b + len, depth + 1u);
                    if (rc != 0) return rc;
                    ++pc;
                    break;
                }
                case OpCode::Id::CALLU: {
                    const u32 b_id = instr.flow_control.bool_uniform_id;
                    if (b_id >= 32u) return -1;
                    if ((b_mask & (1u << b_id)) != 0u) {
                        const u32 b = instr.flow_control.dest_offset;
                        const u32 len = instr.flow_control.num_instructions;
                        if (b > code_size || len > code_size - b) return -1;
                        const int rc = self(self, b, b + len, depth + 1u);
                        if (rc != 0) return rc;
                    }
                    ++pc;
                    break;
                }
                case OpCode::Id::CALLC: {
                    const u32 b = instr.flow_control.dest_offset;
                    const u32 len = instr.flow_control.num_instructions;
                    if (b > code_size || len > code_size - b) return -1;
                    if (!walk_dynamic_range(walk_dynamic_range, b, b + len, depth + 1u, steps,
                                            invalidate_taint)) {
                        return -1;
                    }
                    ++pc;
                    break;
                }
                case OpCode::Id::IFU: {
                    const u32 b_id = instr.flow_control.bool_uniform_id;
                    const u32 dest_off = instr.flow_control.dest_offset;
                    const u32 else_len = instr.flow_control.num_instructions;
                    if (b_id >= 32u || dest_off <= pc || dest_off > end ||
                        else_len > end - dest_off) {
                        return -1;
                    }
                    int rc = 0;
                    if ((b_mask & (1u << b_id)) != 0u) {
                        rc = self(self, pc + 1u, dest_off, depth + 1u);
                    } else if (else_len != 0u) {
                        rc = self(self, dest_off, dest_off + else_len, depth + 1u);
                    }
                    if (rc != 0) return rc;
                    pc = dest_off + else_len;
                    break;
                }
                case OpCode::Id::JMPU: {
                    const u32 b_id = instr.flow_control.bool_uniform_id;
                    if (b_id >= 32u) return -1;
                    const bool invert = (instr.flow_control.num_instructions & 1u) != 0u;
                    const bool taken = (((b_mask & (1u << b_id)) != 0u) != invert);
                    if (taken) {
                        const u32 dest_off = instr.flow_control.dest_offset;
                        if (dest_off < begin || dest_off >= end) return -1;
                        pc = dest_off;
                    } else {
                        ++pc;
                    }
                    break;
                }
                case OpCode::Id::JMPC: {
                    const u32 dest_off = instr.flow_control.dest_offset;
                    if (dest_off <= pc || dest_off > end) return -1;
                    if (!walk_dynamic_range(walk_dynamic_range, pc + 1u, dest_off, depth + 1u,
                                            steps, invalidate_taint)) {
                        return -1;
                    }
                    pc = dest_off;
                    break;
                }
                case OpCode::Id::IFC:
                case OpCode::Id::LOOP: {
                    u32 body_begin = pc + 1u;
                    u32 body_end = 0u;
                    if (op == OpCode::Id::IFC) {
                        const u32 dest_off = instr.flow_control.dest_offset;
                        const u32 else_len = instr.flow_control.num_instructions;
                        if (dest_off <= pc || dest_off > end || else_len > end - dest_off) {
                            return -1;
                        }
                        body_end = dest_off + else_len;
                    } else {
                        const u32 dest_off = instr.flow_control.dest_offset;
                        if (dest_off < pc || dest_off >= end) {
                            return -1;
                        }
                        body_end = dest_off + 1u;
                    }
                    if (!walk_dynamic_range(walk_dynamic_range, body_begin, body_end, depth + 1u,
                                            steps, invalidate_taint)) {
                        return -1;
                    }
                    pc = body_end;
                    break;
                }
                default:
                    return -1;
                }
            }
            return 0;
        };

        ce.vs_hash = vs_hash;
        ce.main_offset = cmap.main_offset;
        ce.b_mask = b_mask;
        ce.varying_mask = var_mask;
        ce.out_reg = cmap.out_reg;
        ce.out_comp = cmap.out_comp;
        ce.has_cached_val = false;
        ce.used_f_lo = 0u;
        ce.used_f_hi = 0u;
        ce.used_fix_mask = 0u;
        const int rc = exec_taint(exec_taint, cmap.main_offset, code_size, 0u);
        if (rc == 1 && out_regs[cmap.out_reg][cmap.out_comp].unif) {
            const Taint& t = out_regs[cmap.out_reg][cmap.out_comp];
            ce.state = VSAlphaCacheEntry::State::Uniform;
            ce.used_f_lo = t.f_lo;
            ce.used_f_hi = t.f_hi;
            ce.used_fix_mask = t.fix;
        } else {
            ce.state = VSAlphaCacheEntry::State::Dynamic;
        }
    }

    if (ce.state != VSAlphaCacheEntry::State::Uniform) {
        return false;
    }

    // Phase 2: hot-path value hash check over referenced uniforms / fixed attributes only
    u64 val_hash = 14695981039346656037ULL;
    auto mix_f4 = [&](const f32* v) noexcept {
        u32 bits[4];
        std::memcpy(bits, v, sizeof(bits));
        for (int c = 0; c < 4; ++c) {
            val_hash ^= static_cast<u64>(bits[c]);
            val_hash *= 1099511628211ULL;
        }
    };
    {
        u64 m_lo = ce.used_f_lo;
        while (m_lo != 0u) {
            const u32 r = static_cast<u32>(__builtin_ctzll(m_lo));
            m_lo &= (m_lo - 1ULL);
            mix_f4(raw_pica.f[r].data());
        }
        u32 m_hi = ce.used_f_hi;
        while (m_hi != 0u) {
            const u32 r = 64u + static_cast<u32>(__builtin_ctz(m_hi));
            m_hi &= (m_hi - 1u);
            mix_f4(raw_pica.f[r].data());
        }
        u32 m_fix = ce.used_fix_mask;
        while (m_fix != 0u) {
            const u32 r = static_cast<u32>(__builtin_ctz(m_fix));
            m_fix &= (m_fix - 1u);
            mix_f4(fixed_vs_attrs[r].data());
        }
    }
    if (ce.has_cached_val && ce.cached_val_hash == val_hash) {
        out_lo = ce.cached_lo;
        out_hi = ce.cached_hi;
        return true;
    }

    // Concrete evaluator for cache miss on referenced uniform values
    struct Val {
        f32 v{0.0f};
        bool ok{false};
    };
    std::array<std::array<Val, 4>, 16> val_tmp{};
    std::array<std::array<Val, 4>, 16> val_out{};
    for (u32 r = 0; r < 16u; ++r) {
        for (u32 c = 0; c < 4u; ++c) {
            val_tmp[r][c] = Val{0.0f, true};
            val_out[r][c] = Val{c == 3u ? 1.0f : 0.0f, true};
        }
    }

    auto read_src_val = [&](const SourceRegister& src_reg, u32 addr_idx,
                            const SwizzlePattern& swz, u32 s_idx,
                            bool neg) noexcept -> std::array<Val, 4> {
        std::array<Val, 4> r{};
        if (addr_idx != 0u) {
            return r;
        }
        const u32 idx = static_cast<u32>(src_reg.GetIndex());
        const auto rtype = src_reg.GetRegisterType();
        for (int c = 0; c < 4; ++c) {
            const u32 sc = sel_comp(s_idx, swz, c);
            Val e{};
            switch (rtype) {
            case RegisterType::Input:
                if (idx < 16u && (var_mask & static_cast<u16>(1u << idx)) == 0u) {
                    const f32 fv = fixed_vs_attrs[idx][sc];
                    e = Val{neg ? -fv : fv, std::isfinite(fv)};
                }
                break;
            case RegisterType::FloatUniform:
                if (idx < 96u) {
                    const f32 fv = raw_pica.f[idx][sc];
                    e = Val{neg ? -fv : fv, std::isfinite(fv)};
                }
                break;
            case RegisterType::Temporary:
                if (idx < 16u) {
                    e = val_tmp[idx][sc];
                    if (neg && e.ok) {
                        e.v = -e.v;
                    }
                }
                break;
            default:
                break;
            }
            r[c] = e;
        }
        return r;
    };

    auto write_dest_val = [&](const nihstro::DestRegister& dest_reg, const SwizzlePattern& swz,
                              const std::array<Val, 4>& v) noexcept -> bool {
        const u32 idx = static_cast<u32>(dest_reg.GetIndex());
        std::array<Val, 4>* dst = nullptr;
        switch (dest_reg.GetRegisterType()) {
        case RegisterType::Output:
            if (idx >= 16u) return false;
            dst = &val_out[idx];
            break;
        case RegisterType::Temporary:
            if (idx >= 16u) return false;
            dst = &val_tmp[idx];
            break;
        default:
            return false;
        }
        for (int c = 0; c < 4; ++c) {
            if (swz.DestComponentEnabled(c)) {
                (*dst)[c] = (v[c].ok && std::isfinite(v[c].v)) ? v[c] : Val{0.0f, false};
            }
        }
        return true;
    };

    auto invalidate_val = [&](const nihstro::DestRegister& dest_reg,
                              const SwizzlePattern& swz) noexcept -> bool {
        std::array<Val, 4> inv_v{};
        return write_dest_val(dest_reg, swz, inv_v);
    };

    auto pica_mul = [](const Val& a, const Val& b) noexcept -> Val {
        if (!a.ok || !b.ok) return Val{0.0f, false};
        const f32 p = a.v * b.v;
        return std::isfinite(p) ? Val{p, true} : Val{0.0f, false};
    };

    u32 eval_steps = 0;
    auto exec_eval = [&](auto&& self, u32 begin, u32 end, u32 depth) noexcept -> int {
        if (depth > kMaxDepth || begin > end || end > code_size) {
            return -1;
        }
        u32 pc = begin;
        while (pc < end) {
            if (++eval_steps > kMaxSteps) {
                return -1;
            }
            const Instruction instr = {code[pc]};
            const auto op = instr.opcode.Value();
            const auto info = op.GetInfo();

            if (info.type == OpCode::Type::Arithmetic) {
                const u32 swz_idx = instr.common.operand_desc_id;
                if (swz_idx >= swizzles.size()) return -1;
                const SwizzlePattern swz = {swizzles[swz_idx]};
                const auto eff = op.EffectiveOpCode();
                if (eff == OpCode::Id::CMP || eff == OpCode::Id::MOVA) {
                    ++pc;
                    continue;
                }
                const bool inv = (info.subtype & OpCode::Info::SrcInversed) != 0;
                const auto s1 = read_src_val(instr.common.GetSrc1(inv),
                                             !inv ? instr.common.address_register_index : 0u, swz,
                                             1u, swz.negate_src1);
                std::array<Val, 4> res{};
                switch (eff) {
                case OpCode::Id::MOV:
                    res = s1;
                    break;
                case OpCode::Id::FLR:
                    for (int c = 0; c < 4; ++c) {
                        if (s1[c].ok) res[c] = Val{std::floor(s1[c].v), true};
                    }
                    break;
                case OpCode::Id::RCP:
                    if (s1[0].ok && s1[0].v != 0.0f) {
                        const f32 rv = 1.0f / s1[0].v;
                        if (std::isfinite(rv)) res.fill(Val{rv, true});
                    }
                    break;
                case OpCode::Id::RSQ:
                    if (s1[0].ok && s1[0].v > 0.0f) {
                        const f32 rv = 1.0f / std::sqrt(s1[0].v);
                        if (std::isfinite(rv)) res.fill(Val{rv, true});
                    }
                    break;
                case OpCode::Id::EX2:
                    if (s1[0].ok) {
                        const f32 rv = std::exp2(s1[0].v);
                        if (std::isfinite(rv)) res.fill(Val{rv, true});
                    }
                    break;
                case OpCode::Id::LG2:
                    if (s1[0].ok && s1[0].v > 0.0f) {
                        const f32 rv = std::log2(s1[0].v);
                        if (std::isfinite(rv)) res.fill(Val{rv, true});
                    }
                    break;
                case OpCode::Id::ADD:
                case OpCode::Id::MUL:
                case OpCode::Id::MIN:
                case OpCode::Id::MAX:
                case OpCode::Id::SGE:
                case OpCode::Id::SGEI:
                case OpCode::Id::SLT:
                case OpCode::Id::SLTI: {
                    const auto s2 =
                        read_src_val(instr.common.GetSrc2(inv),
                                     inv ? instr.common.address_register_index : 0u, swz, 2u,
                                     swz.negate_src2);
                    for (int c = 0; c < 4; ++c) {
                        if (!swz.DestComponentEnabled(c)) continue;
                        if (!s1[c].ok || !s2[c].ok) continue;
                        f32 rv = 0.0f;
                        switch (eff) {
                        case OpCode::Id::ADD: rv = s1[c].v + s2[c].v; break;
                        case OpCode::Id::MUL: rv = s1[c].v * s2[c].v; break;
                        case OpCode::Id::MIN: rv = (s1[c].v < s2[c].v) ? s1[c].v : s2[c].v; break;
                        case OpCode::Id::MAX: rv = (s1[c].v > s2[c].v) ? s1[c].v : s2[c].v; break;
                        case OpCode::Id::SGE:
                        case OpCode::Id::SGEI: rv = (s1[c].v >= s2[c].v) ? 1.0f : 0.0f; break;
                        case OpCode::Id::SLT:
                        case OpCode::Id::SLTI: rv = (s1[c].v < s2[c].v) ? 1.0f : 0.0f; break;
                        default: break;
                        }
                        if (std::isfinite(rv)) res[c] = Val{rv, true};
                    }
                    break;
                }
                case OpCode::Id::DP3:
                case OpCode::Id::DP4:
                case OpCode::Id::DPH:
                case OpCode::Id::DPHI: {
                    const auto s2 =
                        read_src_val(instr.common.GetSrc2(inv),
                                     inv ? instr.common.address_register_index : 0u, swz, 2u,
                                     swz.negate_src2);
                    const Val p0 = pica_mul(s1[0], s2[0]);
                    const Val p1 = pica_mul(s1[1], s2[1]);
                    const Val p2 = pica_mul(s1[2], s2[2]);
                    if (p0.ok && p1.ok && p2.ok) {
                        f32 d = p0.v + p1.v + p2.v;
                        bool ok = true;
                        if (eff == OpCode::Id::DP4) {
                            const Val p3 = pica_mul(s1[3], s2[3]);
                            ok = p3.ok;
                            d += p3.v;
                        } else if (eff == OpCode::Id::DPH || eff == OpCode::Id::DPHI) {
                            ok = s2[3].ok;
                            d += s2[3].v;
                        }
                        if (ok && std::isfinite(d)) {
                            res.fill(Val{d, true});
                        }
                    }
                    break;
                }
                default:
                    break;
                }
                if (!write_dest_val(instr.common.dest.Value(), swz, res)) {
                    return -1;
                }
                ++pc;
                continue;
            }

            if (info.type == OpCode::Type::MultiplyAdd) {
                const u32 swz_idx = instr.mad.operand_desc_id;
                if (swz_idx >= swizzles.size()) return -1;
                const SwizzlePattern swz = {swizzles[swz_idx]};
                const bool inv = (op.EffectiveOpCode() == OpCode::Id::MADI);
                const auto s1 =
                    read_src_val(instr.mad.GetSrc1(inv), 0u, swz, 1u, swz.negate_src1);
                const auto s2 = read_src_val(
                    instr.mad.GetSrc2(inv), !inv ? instr.mad.address_register_index : 0u, swz, 2u,
                    swz.negate_src2);
                const auto s3 = read_src_val(
                    instr.mad.GetSrc3(inv), inv ? instr.mad.address_register_index : 0u, swz, 3u,
                    swz.negate_src3);
                std::array<Val, 4> res{};
                for (int c = 0; c < 4; ++c) {
                    if (!swz.DestComponentEnabled(c)) continue;
                    if (!s1[c].ok || !s2[c].ok || !s3[c].ok) continue;
                    const f32 rv = std::fma(s1[c].v, s2[c].v, s3[c].v);
                    if (std::isfinite(rv)) res[c] = Val{rv, true};
                }
                if (!write_dest_val(instr.mad.dest.Value(), swz, res)) {
                    return -1;
                }
                ++pc;
                continue;
            }

            switch (op) {
            case OpCode::Id::NOP:
                ++pc;
                break;
            case OpCode::Id::END:
                return 1;
            case OpCode::Id::CALL: {
                const u32 b = instr.flow_control.dest_offset;
                const u32 len = instr.flow_control.num_instructions;
                if (b > code_size || len > code_size - b) return -1;
                const int rc = self(self, b, b + len, depth + 1u);
                if (rc != 0) return rc;
                ++pc;
                break;
            }
            case OpCode::Id::CALLU: {
                const u32 b_id = instr.flow_control.bool_uniform_id;
                if (b_id >= 32u) return -1;
                if ((b_mask & (1u << b_id)) != 0u) {
                    const u32 b = instr.flow_control.dest_offset;
                    const u32 len = instr.flow_control.num_instructions;
                    if (b > code_size || len > code_size - b) return -1;
                    const int rc = self(self, b, b + len, depth + 1u);
                    if (rc != 0) return rc;
                }
                ++pc;
                break;
            }
            case OpCode::Id::CALLC: {
                const u32 b = instr.flow_control.dest_offset;
                const u32 len = instr.flow_control.num_instructions;
                if (b > code_size || len > code_size - b) return -1;
                if (!walk_dynamic_range(walk_dynamic_range, b, b + len, depth + 1u, eval_steps,
                                        invalidate_val)) {
                    return -1;
                }
                ++pc;
                break;
            }
            case OpCode::Id::IFU: {
                const u32 b_id = instr.flow_control.bool_uniform_id;
                const u32 dest_off = instr.flow_control.dest_offset;
                const u32 else_len = instr.flow_control.num_instructions;
                if (b_id >= 32u || dest_off <= pc || dest_off > end ||
                    else_len > end - dest_off) {
                    return -1;
                }
                int rc = 0;
                if ((b_mask & (1u << b_id)) != 0u) {
                    rc = self(self, pc + 1u, dest_off, depth + 1u);
                } else if (else_len != 0u) {
                    rc = self(self, dest_off, dest_off + else_len, depth + 1u);
                }
                if (rc != 0) return rc;
                pc = dest_off + else_len;
                break;
            }
            case OpCode::Id::JMPU: {
                const u32 b_id = instr.flow_control.bool_uniform_id;
                if (b_id >= 32u) return -1;
                const bool invert = (instr.flow_control.num_instructions & 1u) != 0u;
                const bool taken = (((b_mask & (1u << b_id)) != 0u) != invert);
                if (taken) {
                    const u32 dest_off = instr.flow_control.dest_offset;
                    if (dest_off < begin || dest_off >= end) return -1;
                    pc = dest_off;
                } else {
                    ++pc;
                }
                break;
            }
            case OpCode::Id::JMPC: {
                const u32 dest_off = instr.flow_control.dest_offset;
                if (dest_off <= pc || dest_off > end) return -1;
                if (!walk_dynamic_range(walk_dynamic_range, pc + 1u, dest_off, depth + 1u,
                                        eval_steps, invalidate_val)) {
                    return -1;
                }
                pc = dest_off;
                break;
            }
            case OpCode::Id::IFC:
            case OpCode::Id::LOOP: {
                u32 body_begin = pc + 1u;
                u32 body_end = 0u;
                if (op == OpCode::Id::IFC) {
                    const u32 dest_off = instr.flow_control.dest_offset;
                    const u32 else_len = instr.flow_control.num_instructions;
                    if (dest_off <= pc || dest_off > end || else_len > end - dest_off) {
                        return -1;
                    }
                    body_end = dest_off + else_len;
                } else {
                    const u32 dest_off = instr.flow_control.dest_offset;
                    if (dest_off < pc || dest_off >= end) {
                        return -1;
                    }
                    body_end = dest_off + 1u;
                }
                if (!walk_dynamic_range(walk_dynamic_range, body_begin, body_end, depth + 1u,
                                        eval_steps, invalidate_val)) {
                    return -1;
                }
                pc = body_end;
                break;
            }
            default:
                return -1;
            }
        }
        return 0;
    };

    if (exec_eval(exec_eval, cmap.main_offset, code_size, 0u) != 1) {
        return false;
    }
    const Val& res_val = val_out[cmap.out_reg][cmap.out_comp];
    if (!res_val.ok || !std::isfinite(res_val.v)) {
        return false;
    }
    const f32 c = std::min(std::fabs(res_val.v), 1.0f);
    const f32 scaled = c * 255.0f;
    const u8 rounded = RoundUnitToU8(c);
    if (std::fabs(scaled - std::round(scaled)) > 0.45f) {
        out_lo = (rounded > 0u) ? static_cast<u8>(rounded - 1u) : u8{0};
        out_hi = (rounded < 255u) ? static_cast<u8>(rounded + 1u) : u8{255};
    } else {
        out_lo = rounded;
        out_hi = rounded;
    }
    ce.cached_val_hash = val_hash;
    ce.cached_lo = out_lo;
    ce.cached_hi = out_hi;
    ce.has_cached_val = true;
    return true;
}

template <typename VertexFn>
bool RasterizerMetal::ReadAndEvalDrawVS(bool is_indexed, u32 num_vertices, u32 max_vertices,
                                        std::array<u16, kMaxCoverageVerts>& vert_to_unique,
                                        u32& out_unique_count,
                                        VertexFn&& on_unique_vertex) noexcept {
    out_unique_count = 0u;
    const u32 cap = std::min(max_vertices, kMaxCoverageVerts);
    if (num_vertices == 0u || num_vertices > cap) {
        return false;
    }
    const auto& vtx_attrs = regs.pipeline.vertex_attributes;
    const PAddr base_address = vtx_attrs.GetPhysicalBaseAddress();

    // Deduplicate vertex indices in O(N) so indexed meshes (e.g. MK7 288-vert / 96-tri skybox
    // clears) evaluate EvalPicaVS once per unique vertex without large stack arrays.
    constexpr u32 kHashSize = 1024u;
    std::array<u32, kHashSize> h_key{};
    std::array<u16, kHashSize> h_val{};
    h_val.fill(0xFFFFu);
    std::array<u32, kMaxCoverageVerts> unique_indices{};
    u32 unique_count = 0u;

    auto register_idx = [&](u32 k, u32 idx) noexcept {
        u32 slot = (idx * 2654435761u) & (kHashSize - 1u);
        while (h_val[slot] != 0xFFFFu && h_key[slot] != idx) {
            slot = (slot + 1u) & (kHashSize - 1u);
        }
        if (h_val[slot] == 0xFFFFu) {
            h_key[slot] = idx;
            h_val[slot] = static_cast<u16>(unique_count);
            unique_indices[unique_count++] = idx;
        }
        vert_to_unique[k] = h_val[slot];
    };

    if (is_indexed) {
        const bool index_u8 = (regs.pipeline.index_array.format == 0);
        const PAddr idx_addr = base_address + regs.pipeline.index_array.offset;
        const auto idx_span = memory.GetPhysicalSpan(idx_addr);
        const u8* raw_idx = idx_span.data();
        const std::size_t raw_size = idx_span.size();
        if (!raw_idx) return false;
        for (u32 k = 0; k < num_vertices; ++k) {
            if (index_u8) {
                if (static_cast<std::size_t>(k) >= raw_size) return false;
                register_idx(k, static_cast<u32>(raw_idx[k]));
            } else {
                const std::size_t off = static_cast<std::size_t>(k) * sizeof(u16);
                if (off + sizeof(u16) > raw_size) return false;
                u16 rv = 0;
                std::memcpy(&rv, raw_idx + off, sizeof(u16));
                register_idx(k, static_cast<u32>(rv));
            }
        }
    } else {
        for (u32 k = 0; k < num_vertices; ++k) {
            register_idx(k, vertex_info.vs_input_index_min + k);
        }
    }

    struct AttrSrc {
        const u8* data{nullptr};
        std::size_t span_size{0};
        u32 byte_count{0};
        u32 src_off{0};
        u32 size{0};
        u32 elem_bytes{0};
        PipelineRegs::VertexAttributeFormat fmt{};
    };
    std::array<AttrSrc, 16> attr_srcs{};
    std::array<bool, 16> reg_loaded{};
    for (std::size_t li = 0; li < std::size(vtx_attrs.attribute_loaders); ++li) {
        const auto& loader = vtx_attrs.attribute_loaders[li];
        if (loader.component_count == 0 || loader.byte_count == 0) {
            continue;
        }
        const PAddr loader_base = base_address + loader.data_offset;
        const auto loader_span = memory.GetPhysicalSpan(loader_base);
        const u8* raw_loader = loader_span.data();
        const std::size_t raw_loader_size = loader_span.size();
        u32 src_off = 0;
        for (u32 comp = 0; comp < loader.component_count && comp < 12; ++comp) {
            const u32 attr_idx = loader.GetComponent(comp);
            if (attr_idx >= 12) {
                src_off = Common::AlignUp(src_off, 4u) + (attr_idx - 11u) * 4u;
                continue;
            }
            const u32 size = vtx_attrs.GetNumElements(attr_idx);
            if (size == 0) {
                continue;
            }
            const u32 elem_bytes = vtx_attrs.GetElementSizeInBytes(attr_idx);
            src_off = Common::AlignUp(src_off, elem_bytes);
            const u32 attr_stride = vtx_attrs.GetStride(attr_idx);
            const u32 reg = regs.vs.GetRegisterForAttribute(attr_idx);
            if (reg < 16u && size <= 4u) {
                if (!raw_loader) return false;
                attr_srcs[reg] = AttrSrc{
                    .data = raw_loader,
                    .span_size = raw_loader_size,
                    .byte_count = loader.byte_count,
                    .src_off = src_off,
                    .size = size,
                    .elem_bytes = elem_bytes,
                    .fmt = vtx_attrs.GetFormat(attr_idx),
                };
                reg_loaded[reg] = true;
            }
            src_off += attr_stride;
        }
    }

    std::array<Vec4f, 16> base_v_in{};
    base_v_in.fill(MakeVec4(0.0f, 0.0f, 0.0f, 1.0f));
    for (u32 i = 0; i < 16u; ++i) {
        if (vtx_attrs.IsDefaultAttribute(i)) {
            const u32 reg = regs.vs.GetRegisterForAttribute(i);
            if (reg < 16u && !reg_loaded[reg]) {
                const auto& def = pica.input_default_attributes[i];
                const Vec4f val = MakeVec4(def.x.ToFloat32(), def.y.ToFloat32(),
                                           def.z.ToFloat32(), def.w.ToFloat32());
                if (!EvalFinite(val)) return false;
                base_v_in[reg] = val;
            }
        }
    }

    RefreshCachedVSPica();
    RawVSPicaUniforms raw_pica{};
    std::memcpy(&raw_pica, &cached_vs_pica, sizeof(raw_pica));

    const Pica::Shader::Generator::PicaVSConfig vs_cfg{regs, pica.vs_setup};
    const auto& code = pica.vs_setup.GetProgramCode();
    const auto& swizzles = pica.vs_setup.GetSwizzleData();
    const u32 num_outputs = std::min<u32>(vs_cfg.state.num_outputs, 16u);
    const auto semantic_maps = vs_cfg.state.gs_state.GetSemanticMaps();
    const u32 active_out_count =
        std::min<u32>(vs_cfg.state.gs_state.gs_output_attributes_count, 16u);

    auto read_sem = [&](const std::array<Vec4f, 16>& reg_out,
                        Pica::RasterizerRegs::VSOutputAttributes::Semantic sem) -> f32 {
        const auto& m = semantic_maps[static_cast<std::size_t>(sem)];
        if (m.attribute_index < active_out_count && m.attribute_index < 16u) {
            return reg_out[m.attribute_index][m.component_index & 3u];
        }
        return 1.0f;
    };

    out_unique_count = unique_count;
    for (u32 u = 0; u < unique_count; ++u) {
        std::array<Vec4f, 16> v_in = base_v_in;
        const std::size_t vidx = static_cast<std::size_t>(unique_indices[u]);
        for (u32 reg = 0; reg < 16u; ++reg) {
            if (!reg_loaded[reg]) continue;
            const auto& src = attr_srcs[reg];
            const std::size_t off = vidx * src.byte_count + src.src_off;
            if (off + static_cast<std::size_t>(src.size) * src.elem_bytes > src.span_size) {
                return false;
            }
            Vec4f val = MakeVec4(0.0f, 0.0f, 0.0f, 1.0f);
            for (u32 c = 0; c < src.size; ++c) {
                const u8* p = src.data + off + static_cast<std::size_t>(c) * src.elem_bytes;
                switch (src.fmt) {
                case PipelineRegs::VertexAttributeFormat::BYTE: {
                    s8 sv = 0;
                    std::memcpy(&sv, p, sizeof(sv));
                    val[c] = static_cast<f32>(sv);
                    break;
                }
                case PipelineRegs::VertexAttributeFormat::UBYTE:
                    val[c] = static_cast<f32>(*p);
                    break;
                case PipelineRegs::VertexAttributeFormat::SHORT: {
                    s16 sv = 0;
                    std::memcpy(&sv, p, sizeof(sv));
                    val[c] = static_cast<f32>(sv);
                    break;
                }
                case PipelineRegs::VertexAttributeFormat::FLOAT: {
                    f32 fv = 0.0f;
                    std::memcpy(&fv, p, sizeof(fv));
                    val[c] = fv;
                    break;
                }
                default:
                    return false;
                }
            }
            if (!EvalFinite(val)) return false;
            v_in[reg] = val;
        }

        std::array<Vec4f, 16> vs_out{};
        if (!EvalPicaVS(code, swizzles, vs_cfg.state.main_offset, raw_pica, v_in, vs_out)) {
            return false;
        }
        std::array<Vec4f, 16> reg_out{};
        reg_out.fill(MakeVec4(0.0f, 0.0f, 0.0f, 1.0f));
        for (u32 i = 0; i < 16u; ++i) {
            const u32 mapped = vs_cfg.state.output_map[i];
            if (mapped < num_outputs && mapped < 16u) {
                reg_out[mapped] = vs_out[i];
            }
        }
        if (!on_unique_vertex(u, reg_out, read_sem, semantic_maps, active_out_count)) {
            return false;
        }
    }
    return true;
}

bool RasterizerMetal::ResolveSmallDrawPrimaryColorAlpha(bool is_indexed, u8& out_lo,
                                                        u8& out_hi) noexcept {
    const u32 num_vertices = regs.pipeline.num_vertices;
    if (num_vertices == 0u || num_vertices > kMaxSmallDrawVerts) {
        return false;
    }
    u8 lo = 255u;
    u8 hi = 0u;
    std::array<u16, kMaxCoverageVerts> vert_to_unique{};
    u32 unique_count = 0u;
    const bool ok = ReadAndEvalDrawVS(
        is_indexed, num_vertices, kMaxSmallDrawVerts, vert_to_unique, unique_count,
        [&](u32, const std::array<Vec4f, 16>& reg_out, auto&& read_sem, const auto&,
            u32) noexcept -> bool {
            using Sem = Pica::RasterizerRegs::VSOutputAttributes::Semantic;
            const f32 ca = read_sem(reg_out, Sem::COLOR_A);
            if (!std::isfinite(ca)) {
                return false;
            }
            const f32 c = std::min(std::fabs(ca), 1.0f);
            const f32 scaled = c * 255.0f;
            const u8 rounded = RoundUnitToU8(c);
            u8 v_lo = rounded;
            u8 v_hi = rounded;
            if (std::fabs(scaled - std::round(scaled)) > 0.45f) {
                v_lo = (rounded > 0u) ? static_cast<u8>(rounded - 1u) : u8{0};
                v_hi = (rounded < 255u) ? static_cast<u8>(rounded + 1u) : u8{255};
            }
            lo = std::min(lo, v_lo);
            hi = std::max(hi, v_hi);
            return true;
        });
    if (!ok || lo > hi) {
        return false;
    }
    out_lo = lo;
    out_hi = hi;
    return true;
}

bool RasterizerMetal::EvaluateFullscreenQuadCoverage(bool is_indexed, u32 req_w, u32 req_h,
                                                     bool depth_clamp,
                                                     FullscreenClearInfo* out_clear,
                                                     Tex0IdentityQuery* out_tex0_id) noexcept {
    if (out_clear) {
        *out_clear = {};
    }
    if (out_tex0_id) {
        out_tex0_id->is_identity = false;
    }
    if (req_w == 0u || req_h == 0u) {
        return false;
    }
    const u32 num_vertices = regs.pipeline.num_vertices;
    const auto topo = regs.pipeline.triangle_topology.Value();
    const bool is_list_like =
        (topo == TriangleTopology::List ||
         (topo == TriangleTopology::Shader && regs.pipeline.use_gs == PipelineRegs::UseGS::No));
    const u32 max_verts = (out_tex0_id != nullptr) ? kMaxSmallDrawVerts : kMaxCoverageVerts;
    const u32 max_strip_fan = (out_tex0_id != nullptr) ? 18u : 130u;
    const bool valid_list_or_shader =
        is_list_like && num_vertices >= 3u && num_vertices <= max_verts &&
        (num_vertices % 3u) == 0u;
    const bool valid_strip =
        (topo == TriangleTopology::Strip && num_vertices >= 4u && num_vertices <= max_strip_fan);
    const bool valid_fan =
        (topo == TriangleTopology::Fan && num_vertices >= 3u && num_vertices <= max_strip_fan);
    if (!valid_list_or_shader && !valid_strip && !valid_fan) {
        return false;
    }

    const auto& vp = pipeline_info.dynamic_info.viewport;
    const s32 vp_w_i = std::abs(vp.right - vp.left);
    const s32 vp_h_i = std::abs(vp.bottom - vp.top);
    if (vp_w_i <= 0 || vp_h_i <= 0) {
        return false;
    }
    const f32 vp_x = static_cast<f32>(std::min(vp.left, vp.right));
    const f32 vp_y = static_cast<f32>(std::min(vp.top, vp.bottom));
    const f32 vp_w = static_cast<f32>(vp_w_i);
    const f32 vp_h = static_cast<f32>(vp_h_i);

    RawVSUniformData raw_vs{};
    std::memcpy(&raw_vs, &vs_data, sizeof(raw_vs));

    struct EvalVtx {
        Vec4f clip_pos{};
        Pt2f screen_pt{};
        f32 z_clamped{1.0f};
        std::array<f32, 4> color{1.0f, 1.0f, 1.0f, 1.0f};
    };
    std::array<EvalVtx, kMaxCoverageVerts> u_verts{};
    std::array<u16, kMaxCoverageVerts> vert_to_unique{};
    u32 unique_count = 0u;
    bool all_simple_valid = true;
    bool id_ok = (out_tex0_id != nullptr && out_tex0_id->tex_w > 0.0f && out_tex0_id->tex_h > 0.0f);
    f32 w0 = 0.0f;
    bool color_mapped = true;
    bool color_checked = false;

    const bool eval_ok = ReadAndEvalDrawVS(
        is_indexed, num_vertices, max_verts, vert_to_unique, unique_count,
        [&](u32 u, const std::array<Vec4f, 16>& reg_out, auto&& read_sem,
            const auto& semantic_maps, u32 active_out_count) noexcept -> bool {
            using Sem = Pica::RasterizerRegs::VSOutputAttributes::Semantic;
            if (out_clear && !color_checked) {
                color_checked = true;
                const Sem c_sems[4] = {Sem::COLOR_R, Sem::COLOR_G, Sem::COLOR_B, Sem::COLOR_A};
                for (Sem s : c_sems) {
                    const auto& m = semantic_maps[static_cast<std::size_t>(s)];
                    if (m.attribute_index >= active_out_count || m.attribute_index >= 16u) {
                        color_mapped = false;
                        break;
                    }
                }
            }
            Vec4f vtx_pos = MakeVec4(read_sem(reg_out, Sem::POSITION_X),
                                     read_sem(reg_out, Sem::POSITION_Y),
                                     read_sem(reg_out, Sem::POSITION_Z),
                                     read_sem(reg_out, Sem::POSITION_W));
            if (!EvalFinite(vtx_pos)) {
                return false;
            }
            if (std::fabs(vtx_pos[3]) > 1e-6f) {
                const f32 raw_ndc_z = vtx_pos[2] / vtx_pos[3];
                if (raw_ndc_z > 0.0f && raw_ndc_z < 0.000001f) {
                    vtx_pos[2] = 0.0f;
                }
                if (raw_ndc_z < -1.0f && raw_ndc_z > -1.00001f) {
                    vtx_pos[2] = -vtx_pos[3];
                }
            }
            EvalVtx& ev = u_verts[u];
            ev.clip_pos = vtx_pos;

            bool simple = (vtx_pos[3] > 1e-6f);
            f32 ndc_z = 0.0f;
            if (simple) {
                const f32 clip0 = -vtx_pos[2];
                const f32 clip1 =
                    raw_vs.enable_clip1
                        ? (raw_vs.clip_coef[0] * vtx_pos[0] + raw_vs.clip_coef[1] * vtx_pos[1] +
                           raw_vs.clip_coef[2] * vtx_pos[2] + raw_vs.clip_coef[3] * vtx_pos[3])
                        : 0.0f;
                const f32 clip2 = raw_vs.depth_map ? (vtx_pos[2] + vtx_pos[3]) : 1.0f;
                if (clip0 < -1e-5f || clip1 < -1e-5f || clip2 < -1e-5f) {
                    simple = false;
                }
            }
            if (simple) {
                const f32 out_y = raw_vs.flip_viewport ? vtx_pos[1] : -vtx_pos[1];
                const f32 out_z =
                    raw_vs.depth_map
                        ? (vtx_pos[2] * raw_vs.depth_scale + vtx_pos[3] * raw_vs.depth_offset)
                        : -vtx_pos[2];
                const f32 inv_w = 1.0f / vtx_pos[3];
                const f32 ndc_x = vtx_pos[0] * inv_w;
                const f32 ndc_y = out_y * inv_w;
                ndc_z = out_z * inv_w;
                if (!std::isfinite(ndc_x) || !std::isfinite(ndc_y) || !std::isfinite(ndc_z)) {
                    simple = false;
                } else if (!depth_clamp && (ndc_z < -1e-4f || ndc_z > 1.0f + 1e-4f)) {
                    simple = false;
                } else {
                    ev.screen_pt = Pt2f{vp_x + (ndc_x * 0.5f + 0.5f) * vp_w,
                                        vp_y + (0.5f - ndc_y * 0.5f) * vp_h};
                    ev.z_clamped = std::clamp(ndc_z, 0.0f, 1.0f);
                }
            }
            if (!simple) {
                all_simple_valid = false;
                if (out_tex0_id != nullptr) {
                    return false;
                }
            }
            if (id_ok) {
                if (u == 0u) {
                    w0 = vtx_pos[3];
                } else if (std::fabs(vtx_pos[3] - w0) > 1e-4f * w0) {
                    id_ok = false;
                }
                const f32 tu = read_sem(reg_out, Sem::TEXCOORD0_U);
                const f32 tv = read_sem(reg_out, Sem::TEXCOORD0_V);
                if (!std::isfinite(tu) || !std::isfinite(tv) || tu < -1e-4f || tu > 1.0001f ||
                    tv < -1e-4f || tv > 1.0001f ||
                    std::fabs(tu * out_tex0_id->tex_w - ev.screen_pt.x) > 1e-2f ||
                    std::fabs(tv * out_tex0_id->tex_h - ev.screen_pt.y) > 1e-2f) {
                    id_ok = false;
                }
            }
            if (out_clear && simple && color_mapped) {
                const std::array<f32, 4> vc{
                    read_sem(reg_out, Sem::COLOR_R),
                    read_sem(reg_out, Sem::COLOR_G),
                    read_sem(reg_out, Sem::COLOR_B),
                    read_sem(reg_out, Sem::COLOR_A),
                };
                if (EvalFinite(vc)) {
                    for (int c = 0; c < 4; ++c) {
                        ev.color[c] = std::min(std::fabs(vc[c]), 1.0f);
                    }
                } else {
                    color_mapped = false;
                }
            }
            return true;
        });
    if (!eval_ok || unique_count == 0u) {
        return false;
    }

    if (out_tex0_id) {
        out_tex0_id->is_identity = id_ok;
    }

    auto fill_clear_info = [&]() noexcept {
        if (!out_clear) {
            return;
        }
        if (!all_simple_valid) {
            out_clear->uniform_z = false;
            out_clear->uniform_primary_color = false;
            return;
        }
        bool uz = true;
        const f32 z0 = u_verts[0].z_clamped;
        for (u32 u = 1u; u < unique_count; ++u) {
            if (std::fabs(u_verts[u].z_clamped - z0) > 1e-6f) {
                uz = false;
                break;
            }
        }
        out_clear->uniform_z = uz;
        out_clear->z = z0;

        bool uc = color_mapped;
        if (uc) {
            for (u32 u = 1u; u < unique_count; ++u) {
                for (int c = 0; c < 4; ++c) {
                    if (std::fabs(u_verts[u].color[c] - u_verts[0].color[c]) > 1e-4f) {
                        uc = false;
                        break;
                    }
                }
                if (!uc) break;
            }
        }
        out_clear->uniform_primary_color = uc;
        if (uc) {
            out_clear->primary_color = u_verts[0].color;
        }
    };

    const MTLCullMode cull_mode =
        PicaToMTL::CullMode(pipeline_info.state.rasterization.cull_mode,
                            pipeline_info.state.rasterization.flip_viewport != 0);
    const MTLWinding front_face =
        PicaToMTL::FrontFace(pipeline_info.state.rasterization.cull_mode);

    const u32 raw_tri_count =
        valid_list_or_shader ? (num_vertices / 3u) : (num_vertices - 2u);
    constexpr u32 kMaxCoverageTris = 176u;
    if (raw_tri_count == 0u || raw_tri_count > kMaxCoverageTris) {
        return false;
    }

    auto get_tri_u = [&](u32 t, u32& ua, u32& ub, u32& uc) noexcept {
        if (valid_list_or_shader) {
            ua = vert_to_unique[t * 3u];
            ub = vert_to_unique[t * 3u + 1u];
            uc = vert_to_unique[t * 3u + 2u];
        } else if (valid_strip) {
            ua = vert_to_unique[(t & 1u) ? (t + 1u) : t];
            ub = vert_to_unique[(t & 1u) ? t : (t + 1u)];
            uc = vert_to_unique[t + 2u];
        } else {
            ua = vert_to_unique[0];
            ub = vert_to_unique[t + 1u];
            uc = vert_to_unique[t + 2u];
        }
    };

    const f32 fw = static_cast<f32>(req_w);
    const f32 fh = static_cast<f32>(req_h);
    // Tolerance of 0.25 px (< 0.5 px pixel-center offset) absorbs PICA200 f24 rounding at 10x
    // (1 ULP ~= 0.061 px at 4000 px) while guaranteeing 100% of Metal pixel centers are covered.
    constexpr f32 kCovEps = 0.25f;
    const f32 inset_x = (fw > 1.0f) ? kCovEps : 0.0f;
    const f32 inset_y = (fh > 1.0f) ? kCovEps : 0.0f;
    const f32 bx0 = inset_x;
    const f32 bx1 = fw - inset_x;
    const f32 by0 = inset_y;
    const f32 by1 = fh - inset_y;

    // Fast path for standard 1- or 2-triangle fullscreen quads with all vertices inside frustum.
    if (all_simple_valid && raw_tri_count <= 2u) {
        std::array<std::array<Pt2f, 3>, 2> tris{};
        u32 tri_count = 0u;
        for (u32 t = 0u; t < raw_tri_count; ++t) {
            u32 ua = 0u, ub = 0u, uc = 0u;
            get_tri_u(t, ua, ub, uc);
            const Pt2f& a = u_verts[ua].screen_pt;
            const Pt2f& b = u_verts[ub].screen_pt;
            const Pt2f& c = u_verts[uc].screen_pt;
            if (TriSurvivesCulling(a, b, c, cull_mode, front_face)) {
                tris[tri_count++] = {a, b, c};
            }
        }
        if (tri_count == 0u) {
            return false;
        }
        if (tri_count == 1u) {
            const std::array<Pt2f, 4> corners{Pt2f{bx0, by0}, Pt2f{bx1, by0}, Pt2f{bx1, by1},
                                              Pt2f{bx0, by1}};
            for (const auto& c : corners) {
                if (!PointInConvexPoly(tris[0].data(), 3u, c, kCovEps)) {
                    return false;
                }
            }
            fill_clear_info();
            return true;
        }
        if (!TwoTrisCoverSubRect(tris[0], tris[1], bx0, by0, bx1, by1, kCovEps)) {
            return false;
        }
        fill_clear_info();
        return true;
    }

    // General multi-triangle / 3D skybox coverage (e.g., MK7 288-vert / 96-tri Pass-0 clear/skybox
    // mesh): clip each triangle in homogeneous 4D PICA/Metal clip space, project, cull, clip to
    // [bx0..bx1]x[by0..by1], and prove 100% coverage via exact convex polygon subtraction.
    struct ClipPolyEntry {
        Poly2D poly{};
        f32 min_x{0.0f};
        f32 max_x{0.0f};
        f32 min_y{0.0f};
        f32 max_y{0.0f};
    };
    std::array<ClipPolyEntry, kMaxCoverageTris> polys{};
    u32 poly_count = 0u;
    f64 total_poly_area = 0.0;

    auto clip_and_add_tri = [&](u32 ua, u32 ub, u32 uc) noexcept -> bool {
        Poly2D screen_poly{};
        if (all_simple_valid) {
            const Pt2f& a = u_verts[ua].screen_pt;
            const Pt2f& b = u_verts[ub].screen_pt;
            const Pt2f& c = u_verts[uc].screen_pt;
            if (!TriSurvivesCulling(a, b, c, cull_mode, front_face)) {
                return true;
            }
            const f32 area2 = EdgeCross(a, b, c);
            if (area2 > 0.0f) {
                screen_poly.pts[0] = a;
                screen_poly.pts[1] = b;
                screen_poly.pts[2] = c;
            } else {
                screen_poly.pts[0] = a;
                screen_poly.pts[1] = c;
                screen_poly.pts[2] = b;
            }
            screen_poly.count = 3u;
        } else {
            std::array<Vec4f, 16> buf_a{};
            std::array<Vec4f, 16> buf_b{};
            buf_a[0] = u_verts[ua].clip_pos;
            buf_a[1] = u_verts[ub].clip_pos;
            buf_a[2] = u_verts[uc].clip_pos;
            u32 n = 3u;
            n = ClipPoly4D(buf_a.data(), n, buf_b.data(), 16u,
                           [](const Vec4f& v) noexcept { return v[3] - 1e-5f; });
            if (n < 3u) return true;
            n = ClipPoly4D(buf_b.data(), n, buf_a.data(), 16u,
                           [](const Vec4f& v) noexcept { return -v[2] + 1e-5f * v[3]; });
            if (n < 3u) return true;
            if (raw_vs.enable_clip1) {
                n = ClipPoly4D(buf_a.data(), n, buf_b.data(), 16u, [&](const Vec4f& v) noexcept {
                    return raw_vs.clip_coef[0] * v[0] + raw_vs.clip_coef[1] * v[1] +
                           raw_vs.clip_coef[2] * v[2] + raw_vs.clip_coef[3] * v[3] +
                           1e-5f * v[3];
                });
                if (n < 3u) return true;
                std::copy_n(buf_b.data(), n, buf_a.data());
            }
            if (raw_vs.depth_map) {
                n = ClipPoly4D(buf_a.data(), n, buf_b.data(), 16u,
                               [](const Vec4f& v) noexcept { return v[2] + v[3] + 1e-5f * v[3]; });
                if (n < 3u) return true;
                std::copy_n(buf_b.data(), n, buf_a.data());
            }
            n = ClipPoly4D(buf_a.data(), n, buf_b.data(), 16u,
                           [](const Vec4f& v) noexcept { return v[0] + v[3]; });
            if (n < 3u) return true;
            n = ClipPoly4D(buf_b.data(), n, buf_a.data(), 16u,
                           [](const Vec4f& v) noexcept { return v[3] - v[0]; });
            if (n < 3u) return true;
            const f32 y_sign = raw_vs.flip_viewport ? 1.0f : -1.0f;
            n = ClipPoly4D(buf_a.data(), n, buf_b.data(), 16u,
                           [y_sign](const Vec4f& v) noexcept { return y_sign * v[1] + v[3]; });
            if (n < 3u) return true;
            n = ClipPoly4D(buf_b.data(), n, buf_a.data(), 16u,
                           [y_sign](const Vec4f& v) noexcept { return v[3] - y_sign * v[1]; });
            if (n < 3u) return true;
            if (!depth_clamp) {
                if (raw_vs.depth_map) {
                    n = ClipPoly4D(buf_a.data(), n, buf_b.data(), 16u,
                                   [&](const Vec4f& v) noexcept {
                                       return v[2] * raw_vs.depth_scale +
                                              v[3] * (raw_vs.depth_offset + 1e-4f);
                                   });
                    if (n < 3u) return true;
                    n = ClipPoly4D(buf_b.data(), n, buf_a.data(), 16u,
                                   [&](const Vec4f& v) noexcept {
                                       return v[3] * (1.0f + 1e-4f - raw_vs.depth_offset) -
                                              v[2] * raw_vs.depth_scale;
                                   });
                    if (n < 3u) return true;
                } else {
                    n = ClipPoly4D(buf_a.data(), n, buf_b.data(), 16u,
                                   [](const Vec4f& v) noexcept { return -v[2] + 1e-4f * v[3]; });
                    if (n < 3u) return true;
                    n = ClipPoly4D(buf_b.data(), n, buf_a.data(), 16u,
                                   [](const Vec4f& v) noexcept {
                                       return v[3] * (1.0f + 1e-4f) + v[2];
                                   });
                    if (n < 3u) return true;
                }
            }
            if (n > screen_poly.pts.size()) {
                return false;
            }
            for (u32 i = 0u; i < n; ++i) {
                const Vec4f& p = buf_a[i];
                if (p[3] <= 1e-6f) return false;
                const f32 inv_w = 1.0f / p[3];
                const f32 ndc_x = p[0] * inv_w;
                const f32 ndc_y = (y_sign * p[1]) * inv_w;
                if (!std::isfinite(ndc_x) || !std::isfinite(ndc_y)) return false;
                screen_poly.pts[i] = Pt2f{vp_x + (ndc_x * 0.5f + 0.5f) * vp_w,
                                          vp_y + (0.5f - ndc_y * 0.5f) * vp_h};
            }
            screen_poly.count = static_cast<u8>(n);
            const f32 area2 = PolySignedArea2(screen_poly.pts.data(), screen_poly.count);
            if (std::fabs(area2) <= 1e-3f) {
                return true;
            }
            if (cull_mode != MTLCullModeNone) {
                const bool is_front =
                    (front_face == MTLWindingClockwise) ? (area2 > 0.0f) : (area2 < 0.0f);
                const bool survives = (cull_mode == MTLCullModeBack) ? is_front : !is_front;
                if (!survives) {
                    return true;
                }
            }
            if (area2 < 0.0f) {
                std::reverse(screen_poly.pts.data(), screen_poly.pts.data() + screen_poly.count);
            }
        }

        bool overflow = false;
        Poly2D clipped = ClipPoly2DToRect(screen_poly, bx0, by0, bx1, by1, overflow);
        if (overflow) {
            return false;
        }
        if (clipped.count < 3u) {
            return true;
        }
        const f32 clipped_area2 = PolySignedArea2(clipped.pts.data(), clipped.count);
        if (clipped_area2 <= 0.5f) {
            return true;
        }
        if (poly_count >= kMaxCoverageTris) {
            return false;
        }
        ClipPolyEntry& e = polys[poly_count++];
        e.poly = clipped;
        e.min_x = e.max_x = clipped.pts[0].x;
        e.min_y = e.max_y = clipped.pts[0].y;
        for (u32 i = 1u; i < clipped.count; ++i) {
            e.min_x = std::min(e.min_x, clipped.pts[i].x);
            e.max_x = std::max(e.max_x, clipped.pts[i].x);
            e.min_y = std::min(e.min_y, clipped.pts[i].y);
            e.max_y = std::max(e.max_y, clipped.pts[i].y);
        }
        total_poly_area += 0.5 * static_cast<f64>(clipped_area2);
        return true;
    };

    for (u32 t = 0u; t < raw_tri_count; ++t) {
        u32 ua = 0u, ub = 0u, uc = 0u;
        get_tri_u(t, ua, ub, uc);
        if (!clip_and_add_tri(ua, ub, uc)) {
            return false;
        }
    }

    if (poly_count == 0u) {
        return false;
    }
    const f64 target_area = static_cast<f64>(bx1 - bx0) * static_cast<f64>(by1 - by0);
    if (total_poly_area < target_area * 0.999) {
        return false;
    }

    // Partition [bx0..bx1]x[by0..by1] into cells and subtract every overlapping convex polygon.
    // Every cell's uncovered polygon list must become strictly empty to return true.
    constexpr f32 kEdgeGapEps = 0.08f; // < 0.1 px: absorbs f24 shared-edge ULP, catches >= 1 px holes
    constexpr u32 kMaxUncovered = 48u;
    const u32 grid_x = (poly_count > 16u) ? 4u : 2u;
    const u32 grid_y = (poly_count > 16u) ? 8u : 2u;
    const f32 cell_w = (bx1 - bx0) / static_cast<f32>(grid_x);
    const f32 cell_h = (by1 - by0) / static_cast<f32>(grid_y);

    std::array<Poly2D, kMaxUncovered> uncov_a{};
    std::array<Poly2D, kMaxUncovered> uncov_b{};
    std::array<u16, kMaxCoverageTris> cell_polys{};

    for (u32 gx = 0u; gx < grid_x; ++gx) {
        const f32 cx0 = bx0 + static_cast<f32>(gx) * cell_w;
        const f32 cx1 = (gx + 1u == grid_x) ? bx1 : (bx0 + static_cast<f32>(gx + 1u) * cell_w);
        for (u32 gy = 0u; gy < grid_y; ++gy) {
            const f32 cy0 = by0 + static_cast<f32>(gy) * cell_h;
            const f32 cy1 = (gy + 1u == grid_y) ? by1 : (by0 + static_cast<f32>(gy + 1u) * cell_h);

            u32 cp_count = 0u;
            bool cell_covered = false;
            const std::array<Pt2f, 4> corners{Pt2f{cx0, cy0}, Pt2f{cx1, cy0}, Pt2f{cx1, cy1},
                                              Pt2f{cx0, cy1}};
            for (u32 pi = 0u; pi < poly_count; ++pi) {
                const auto& pe = polys[pi];
                if (pe.max_x < cx0 - kCovEps || pe.min_x > cx1 + kCovEps ||
                    pe.max_y < cy0 - kCovEps || pe.min_y > cy1 + kCovEps) {
                    continue;
                }
                if (pe.min_x <= cx0 + kCovEps && pe.max_x >= cx1 - kCovEps &&
                    pe.min_y <= cy0 + kCovEps && pe.max_y >= cy1 - kCovEps) {
                    bool all4 = true;
                    for (const auto& c : corners) {
                        if (!PointInConvexPoly(pe.poly.pts.data(), pe.poly.count, c, kCovEps)) {
                            all4 = false;
                            break;
                        }
                    }
                    if (all4) {
                        cell_covered = true;
                        break;
                    }
                }
                cell_polys[cp_count++] = static_cast<u16>(pi);
            }
            if (cell_covered) {
                continue;
            }
            if (cp_count == 0u) {
                return false;
            }

            Poly2D* cur_list = uncov_a.data();
            Poly2D* next_list = uncov_b.data();
            u32 cur_count = 1u;
            cur_list[0].count = 4u;
            cur_list[0].pts[0] = corners[0];
            cur_list[0].pts[1] = corners[1];
            cur_list[0].pts[2] = corners[2];
            cur_list[0].pts[3] = corners[3];

            for (u32 ci = 0u; ci < cp_count && cur_count > 0u; ++ci) {
                const Poly2D& clip_p = polys[cell_polys[ci]].poly;
                u32 next_count = 0u;
                for (u32 ui = 0u; ui < cur_count; ++ui) {
                    Poly2D rem = cur_list[ui];
                    for (u32 ei = 0u; ei < clip_p.count && rem.count >= 3u; ++ei) {
                        const Pt2f& e0 = clip_p.pts[ei];
                        const Pt2f& e1 = clip_p.pts[(ei + 1u) % clip_p.count];
                        const f32 dx = e1.x - e0.x;
                        const f32 dy = e1.y - e0.y;
                        const f32 len = std::hypot(dx, dy);
                        if (len <= 1e-4f) {
                            continue;
                        }
                        const f32 inv_len = 1.0f / len;
                        const f32 nx = -dy * inv_len;
                        const f32 ny = dx * inv_len;
                        const f32 c_in = -(nx * e0.x + ny * e0.y);

                        bool ov_out = false;
                        const Poly2D outside =
                            ClipPoly2D(rem, -nx, -ny, -c_in - kEdgeGapEps, ov_out);
                        if (ov_out) {
                            return false;
                        }
                        if (outside.count >= 3u &&
                            PolySignedArea2(outside.pts.data(), outside.count) > 0.5f) {
                            if (next_count >= kMaxUncovered) {
                                return false;
                            }
                            next_list[next_count++] = outside;
                        }

                        bool ov_in = false;
                        rem = ClipPoly2D(rem, nx, ny, c_in + kEdgeGapEps, ov_in);
                        if (ov_in) {
                            return false;
                        }
                        if (rem.count < 3u || PolySignedArea2(rem.pts.data(), rem.count) <= 0.5f) {
                            rem.count = 0u;
                            break;
                        }
                    }
                }
                std::swap(cur_list, next_list);
                cur_count = next_count;
            }
            if (cur_count > 0u) {
                return false;
            }
        }
    }

    fill_clear_info();
    return true;
}

void RasterizerMetal::UploadUniforms(bool accelerate_draw) {
    bool need_vs = !vs_data_uploaded || vs_data_dirty;
    bool need_fs = !fs_data_uploaded || fs_data_dirty;

    // Dirty-bitmask VSPicaUniformData update: avoids converting all 96 vec4 f24 uniforms and
    // memcmp'ing 1616 bytes on every draw call!
    bool need_vs_pica = false;
    if (accelerate_draw) {
        RefreshCachedVSPica();
        need_vs_pica = vs_pica_pending_upload || !vs_pica_uploaded;
    }

    if (!need_vs && !need_fs && !need_vs_pica) {
        return;
    }

    // If mapping would wrap the uniform ring buffer, re-upload every live uniform block into
    // the fresh ring region so cached offsets never point into overwritten memory.
    const u32 max_total = uniform_size_aligned_vs + uniform_size_aligned_fs +
                          (accelerate_draw ? uniform_size_aligned_vs_pica : 0u);
    if (uniform_buffer.WillWrap(max_total, uniform_buffer_alignment)) {
        need_vs = true;
        need_fs = true;
        need_vs_pica = accelerate_draw;
        if (!accelerate_draw) {
            vs_pica_uploaded = false;
        }
    }

    const u32 total = (need_vs ? uniform_size_aligned_vs : 0u) +
                      (need_fs ? uniform_size_aligned_fs : 0u) +
                      (need_vs_pica ? uniform_size_aligned_vs_pica : 0u);

    auto [ptr, base_offset, _] = uniform_buffer.Map(total, uniform_buffer_alignment);
    if (!ptr) {
        return;
    }
    u32 cursor = 0;

    if (need_vs) {
        std::memcpy(ptr + cursor, &vs_data, sizeof(vs_data));
        vs_data_offset = base_offset + cursor;
        cursor += uniform_size_aligned_vs;
        vs_data_dirty = false;
        vs_data_uploaded = true;
    }

    if (need_fs) {
        auto pack_h4_3 = [](const auto& v) noexcept -> MetalHalf4 {
            return MetalHalf4{static_cast<__fp16>(v[0]), static_cast<__fp16>(v[1]),
                              static_cast<__fp16>(v[2]), static_cast<__fp16>(0.0f)};
        };
        auto pack_h4 = [](const auto& v) noexcept -> MetalHalf4 {
            return MetalHalf4{static_cast<__fp16>(v[0]), static_cast<__fp16>(v[1]),
                              static_cast<__fp16>(v[2]), static_cast<__fp16>(v[3])};
        };
        auto& dst = *reinterpret_cast<MetalFSUniformData*>(ptr + cursor);
        dst.framebuffer_scale = fs_data.framebuffer_scale;
        dst.alphatest_ref = fs_data.alphatest_ref;
        dst.depth_scale = fs_data.depth_scale;
        dst.depth_offset = fs_data.depth_offset;
        dst.shadow_bias_constant = fs_data.shadow_bias_constant;
        dst.shadow_bias_linear = fs_data.shadow_bias_linear;
        dst.scissor_x1 = fs_data.scissor_x1;
        dst.scissor_y1 = fs_data.scissor_y1;
        dst.scissor_x2 = fs_data.scissor_x2;
        dst.scissor_y2 = fs_data.scissor_y2;
        dst.fog_lut_offset = fs_data.fog_lut_offset;
        dst.proctex_noise_lut_offset = fs_data.proctex_noise_lut_offset;
        dst.proctex_color_map_offset = fs_data.proctex_color_map_offset;
        dst.proctex_alpha_map_offset = fs_data.proctex_alpha_map_offset;
        dst.proctex_lut_offset = fs_data.proctex_lut_offset;
        dst.proctex_diff_lut_offset = fs_data.proctex_diff_lut_offset;
        dst.proctex_bias = fs_data.proctex_bias;
        dst.shadow_texture_bias = fs_data.shadow_texture_bias;
        dst.tev_combiner_buffer_color_a_f = fs_data.tev_combiner_buffer_color[3];
        dst._pad0 = 0.0f;
        for (u32 i = 0; i < 6u; ++i) {
            dst.lighting_lut_offset[i] = MetalInt4{
                fs_data.lighting_lut_offset[i][0], fs_data.lighting_lut_offset[i][1],
                fs_data.lighting_lut_offset[i][2], fs_data.lighting_lut_offset[i][3]};
        }
        dst.proctex_noise_f = MetalFloat2{fs_data.proctex_noise_f[0], fs_data.proctex_noise_f[1]};
        dst.proctex_noise_a = MetalFloat2{fs_data.proctex_noise_a[0], fs_data.proctex_noise_a[1]};
        dst.proctex_noise_p = MetalFloat2{fs_data.proctex_noise_p[0], fs_data.proctex_noise_p[1]};
        dst.fog_color = pack_h4_3(fs_data.fog_color);
        dst.lighting_global_ambient = pack_h4_3(fs_data.lighting_global_ambient);
        dst.tev_combiner_buffer_color = pack_h4(fs_data.tev_combiner_buffer_color);
        dst.blend_color = pack_h4(fs_data.blend_color);
        for (u32 i = 0; i < 6u; ++i) {
            dst.const_color[i] = pack_h4(fs_data.const_color[i]);
        }
        for (u32 i = 0; i < 3u; ++i) {
            dst.tex_border_color[i] = pack_h4(fs_data.tex_border_color[i]);
        }
        dst.tex_lod_bias = MetalFloat4{fs_data.tex_lod_bias[0], fs_data.tex_lod_bias[1],
                                       fs_data.tex_lod_bias[2], 0.0f};
        for (u32 i = 0; i < 8u; ++i) {
            const auto& sl = fs_data.light_src[i];
            auto& dl = dst.light_src[i];
            dl.specular_0 = pack_h4_3(sl.specular_0);
            dl.specular_1 = pack_h4_3(sl.specular_1);
            dl.diffuse = pack_h4_3(sl.diffuse);
            dl.ambient = pack_h4_3(sl.ambient);
            dl.spot_direction = pack_h4_3(sl.spot_direction);
            dl.dist_atten_bias = sl.dist_atten_bias;
            dl.dist_atten_scale = sl.dist_atten_scale;
            dl.position = MetalFloat4{sl.position[0], sl.position[1], sl.position[2], 0.0f};
        }
        fs_data_offset = base_offset + cursor;
        cursor += uniform_size_aligned_fs;
        fs_data_dirty = false;
        fs_data_uploaded = true;
    }

    if (need_vs_pica) {
        std::memcpy(ptr + cursor, &cached_vs_pica, sizeof(cached_vs_pica));
        vs_pica_offset = base_offset + cursor;
        cursor += uniform_size_aligned_vs_pica;
        vs_pica_uploaded = true;
        vs_pica_pending_upload = false;
    }

    uniform_buffer.Commit(cursor);
}

void RasterizerMetal::BindDrawResources(bool accelerate_draw) {
    const bool is_m4 = instance.IsMetal4Active();
    id<MTLRenderCommandEncoder> enc = is_m4 ? nil : renderpass_cache.ActiveEncoder();
    id enc4_obj = is_m4 ? renderpass_cache.ActiveEncoder4() : nil;
    if (!enc && !enc4_obj) return;
    id any_enc = enc4_obj ? enc4_obj : static_cast<id>(enc);

    const u64 pass_gen = renderpass_cache.PassGeneration();
    const bool new_enc = (any_enc != last_bind_encoder) || (pass_gen != last_bind_pass_gen);
    if (new_enc) {
        last_bind_encoder = any_enc;
        last_bind_pass_gen = pass_gen;
        bound_vs_pica_off = 0xFFFFFFFFu;
        bound_vs_data_off = 0xFFFFFFFFu;
        bound_fs_data_off = 0xFFFFFFFFu;
        bound_lut_lf_off = 0xFFFFFFFFu;
        bound_lut_rg_off = 0xFFFFFFFFu;
        bound_lut_rgba_off = 0xFFFFFFFFu;
        bound_enc_textures.fill(nil);
        bound_enc_samplers.fill(nil);
    }

    id<MTLBuffer> ubuf = uniform_buffer.Handle();
    const u8 used_mask = pipeline_cache.CurrentFSUsedTexMask();

    if (is_m4) {
#if RB_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            id<MTL4ArgumentTable> vs_tbl = (id<MTL4ArgumentTable>)scheduler.VsArgTable();
            id<MTL4ArgumentTable> fs_tbl = (id<MTL4ArgumentTable>)scheduler.FsArgTable();
            if (!vs_tbl || !fs_tbl) return;

            const u64 u_gpu = ubuf ? ubuf.gpuAddress : 0ULL;
            if (accelerate_draw && bound_vs_pica_off != vs_pica_offset && ubuf) {
                [vs_tbl setAddress:(u_gpu + vs_pica_offset) atIndex:BUFFER_SLOT_VS_PICA];
                bound_vs_pica_off = vs_pica_offset;
            }
            if (bound_vs_data_off != vs_data_offset && ubuf) {
                [vs_tbl setAddress:(u_gpu + vs_data_offset) atIndex:BUFFER_SLOT_VS_DATA];
                bound_vs_data_off = vs_data_offset;
            }

            if (bound_fs_data_off != fs_data_offset && ubuf) {
                [fs_tbl setAddress:(u_gpu + fs_data_offset) atIndex:BUFFER_SLOT_FS_DATA];
                bound_fs_data_off = fs_data_offset;
            }
            if (bound_lut_lf_off != lut_lf_offset && texture_lf_buffer.Handle()) {
                [fs_tbl setAddress:(texture_lf_buffer.Handle().gpuAddress + lut_lf_offset)
                           atIndex:BUFFER_SLOT_LUT_LF];
                bound_lut_lf_off = lut_lf_offset;
            }
            if (bound_lut_rg_off != lut_rg_offset && texture_rg_buffer.Handle()) {
                [fs_tbl setAddress:(texture_rg_buffer.Handle().gpuAddress + lut_rg_offset)
                           atIndex:BUFFER_SLOT_LUT_RG];
                bound_lut_rg_off = lut_rg_offset;
            }
            if (bound_lut_rgba_off != lut_rgba_offset && texture_rgba_buffer.Handle()) {
                [fs_tbl setAddress:(texture_rgba_buffer.Handle().gpuAddress + lut_rgba_offset)
                           atIndex:BUFFER_SLOT_LUT_RGBA];
                bound_lut_rgba_off = lut_rgba_offset;
            }

            for (u32 i = 0; i < 3; ++i) {
                if (i != 0 && (used_mask & static_cast<u8>(1u << i)) == 0) {
                    continue;
                }
                if (bound_textures[i] && bound_enc_textures[i] != bound_textures[i]) {
                    scheduler.EnsureFragmentTextureReadable4(enc4_obj, bound_textures[i]);
                    [fs_tbl setTexture:bound_textures[i].gpuResourceID atIndex:i];
                    bound_enc_textures[i] = bound_textures[i];
                    scheduler.NoteTextureTouchedInCb4(bound_textures[i]);
                }
                if (bound_samplers[i] && bound_enc_samplers[i] != bound_samplers[i]) {
                    [fs_tbl setSamplerState:bound_samplers[i].gpuResourceID atIndex:i];
                    bound_enc_samplers[i] = bound_samplers[i];
                }
            }
            if ((used_mask & 0x01u) != 0) {
                for (u32 slot :
                     {TEXTURE_SLOT_TEX_CUBE, TEXTURE_SLOT_SHADOW_2D, TEXTURE_SLOT_SHADOW_CUBE}) {
                    if (bound_textures[slot] && bound_enc_textures[slot] != bound_textures[slot]) {
                        scheduler.EnsureFragmentTextureReadable4(enc4_obj, bound_textures[slot]);
                        [fs_tbl setTexture:bound_textures[slot].gpuResourceID atIndex:slot];
                        bound_enc_textures[slot] = bound_textures[slot];
                        scheduler.NoteTextureTouchedInCb4(bound_textures[slot]);
                    }
                }
            }
            if (user_config.use_custom_normal != 0 && bound_textures[TEXTURE_SLOT_NORMAL] &&
                bound_enc_textures[TEXTURE_SLOT_NORMAL] != bound_textures[TEXTURE_SLOT_NORMAL]) {
                scheduler.EnsureFragmentTextureReadable4(enc4_obj,
                                                         bound_textures[TEXTURE_SLOT_NORMAL]);
                [fs_tbl setTexture:bound_textures[TEXTURE_SLOT_NORMAL].gpuResourceID
                           atIndex:TEXTURE_SLOT_NORMAL];
                bound_enc_textures[TEXTURE_SLOT_NORMAL] = bound_textures[TEXTURE_SLOT_NORMAL];
                scheduler.NoteTextureTouchedInCb4(bound_textures[TEXTURE_SLOT_NORMAL]);
            }
        }
#endif
        return;
    }

    if (accelerate_draw && bound_vs_pica_off != vs_pica_offset) {
        [enc setVertexBuffer:ubuf offset:vs_pica_offset atIndex:BUFFER_SLOT_VS_PICA];
        bound_vs_pica_off = vs_pica_offset;
    }
    if (bound_vs_data_off != vs_data_offset) {
        [enc setVertexBuffer:ubuf offset:vs_data_offset atIndex:BUFFER_SLOT_VS_DATA];
        bound_vs_data_off = vs_data_offset;
    }

    if (bound_fs_data_off != fs_data_offset) {
        [enc setFragmentBuffer:ubuf offset:fs_data_offset atIndex:BUFFER_SLOT_FS_DATA];
        bound_fs_data_off = fs_data_offset;
    }
    if (bound_lut_lf_off != lut_lf_offset) {
        [enc setFragmentBuffer:texture_lf_buffer.Handle()
                        offset:lut_lf_offset
                       atIndex:BUFFER_SLOT_LUT_LF];
        bound_lut_lf_off = lut_lf_offset;
    }
    if (bound_lut_rg_off != lut_rg_offset) {
        [enc setFragmentBuffer:texture_rg_buffer.Handle()
                        offset:lut_rg_offset
                       atIndex:BUFFER_SLOT_LUT_RG];
        bound_lut_rg_off = lut_rg_offset;
    }
    if (bound_lut_rgba_off != lut_rgba_offset) {
        [enc setFragmentBuffer:texture_rgba_buffer.Handle()
                        offset:lut_rgba_offset
                       atIndex:BUFFER_SLOT_LUT_RGBA];
        bound_lut_rgba_off = lut_rgba_offset;
    }

    // Always bind slot 0 (fallback shader reads texture(0) & sampler(0)); bind 1..2 only if live
    for (u32 i = 0; i < 3; ++i) {
        if (i != 0 && (used_mask & static_cast<u8>(1u << i)) == 0) {
            continue;
        }
        if (bound_textures[i] && bound_enc_textures[i] != bound_textures[i]) {
            [enc setFragmentTexture:bound_textures[i] atIndex:i];
            bound_enc_textures[i] = bound_textures[i];
        }
        if (bound_samplers[i] && bound_enc_samplers[i] != bound_samplers[i]) {
            [enc setFragmentSamplerState:bound_samplers[i] atIndex:i];
            bound_enc_samplers[i] = bound_samplers[i];
        }
    }
    if ((used_mask & 0x01u) != 0) {
        for (u32 slot :
             {TEXTURE_SLOT_TEX_CUBE, TEXTURE_SLOT_SHADOW_2D, TEXTURE_SLOT_SHADOW_CUBE}) {
            if (bound_textures[slot] && bound_enc_textures[slot] != bound_textures[slot]) {
                [enc setFragmentTexture:bound_textures[slot] atIndex:slot];
                bound_enc_textures[slot] = bound_textures[slot];
            }
        }
    }
    if (user_config.use_custom_normal != 0 && bound_textures[TEXTURE_SLOT_NORMAL] &&
        bound_enc_textures[TEXTURE_SLOT_NORMAL] != bound_textures[TEXTURE_SLOT_NORMAL]) {
        [enc setFragmentTexture:bound_textures[TEXTURE_SLOT_NORMAL] atIndex:TEXTURE_SLOT_NORMAL];
        bound_enc_textures[TEXTURE_SLOT_NORMAL] = bound_textures[TEXTURE_SLOT_NORMAL];
    }
}

bool RasterizerMetal::Draw(bool accelerate, bool is_indexed) {
    // Fast CPU skip when alpha test rejects 100% of fragments unconditionally
    const auto& alpha_test = regs.framebuffer.output_merger.alpha_test;
    if (alpha_test.enable) {
        using CF = Pica::FramebufferRegs::CompareFunc;
        const auto afunc = alpha_test.func.Value();
        const u32 aref = alpha_test.ref.Value();
        if (afunc == CF::Never || (afunc == CF::LessThan && aref == 0) ||
            (afunc == CF::GreaterThan && aref == 255)) {
            vertex_batch.clear();
            return true;
        }
    }

    SyncDrawState();

    const bool shadow_rendering = regs.framebuffer.IsShadowRendering();
    const bool has_stencil = regs.framebuffer.HasStencil();
    bool write_color_fb = shadow_rendering || (pipeline_info.GetFinalColorWriteMask() != 0);
    const bool write_depth_fb = pipeline_info.IsDepthWriteEnabled();
    const bool write_stencil_fb =
        !shadow_rendering && has_stencil &&
        pipeline_info.state.depth_stencil.stencil_test_enable != 0 &&
        pipeline_info.dynamic_info.stencil_write_mask != 0;
    if (!write_color_fb && !write_depth_fb && !write_stencil_fb) {
        vertex_batch.clear();
        return true;
    }

    bool using_color_fb =
        regs.framebuffer.framebuffer.GetColorBufferPhysicalAddress() != 0 && write_color_fb;
    bool using_depth_fb =
        !shadow_rendering && regs.framebuffer.framebuffer.GetDepthBufferPhysicalAddress() != 0 &&
        (write_depth_fb || pipeline_info.state.depth_stencil.depth_test_enable != 0 ||
         (has_stencil && pipeline_info.state.depth_stencil.stencil_test_enable));

    const auto& fb_cfg = regs.framebuffer.framebuffer;
    const PAddr fb_color_addr = fb_cfg.GetColorBufferPhysicalAddress();
    const PAddr fb_depth_addr = fb_cfg.GetDepthBufferPhysicalAddress();
    const PassTargets cur_targets{
        .color_addr = fb_color_addr,
        .depth_addr = fb_depth_addr,
        .fb_w = fb_cfg.GetWidth(),
        .fb_h = fb_cfg.GetHeight(),
        .color_fmt = fb_cfg.color_format.Value(),
        .depth_fmt = fb_cfg.depth_format.Value(),
        .has_color = using_color_fb,
        .has_depth = using_depth_fb,
    };

    bool depth_sampled = false;
    bool color_sampled = false;
    bool kept_depth_sampled = false;
    {
        const auto& mc = regs.texturing.main_config;
        const PAddr t0 = mc.texture0_enable != 0 ? regs.texturing.texture0.GetPhysicalAddress() : 0;
        const PAddr t1 = mc.texture1_enable != 0 ? regs.texturing.texture1.GetPhysicalAddress() : 0;
        const PAddr t2 = mc.texture2_enable != 0 ? regs.texturing.texture2.GetPhysicalAddress() : 0;
        if (fb_depth_addr != 0) {
            depth_sampled = (t0 == fb_depth_addr) || (t1 == fb_depth_addr) || (t2 == fb_depth_addr);
        }
        if (fb_color_addr != 0) {
            color_sampled = (t0 == fb_color_addr) || (t1 == fb_color_addr) || (t2 == fb_color_addr);
        }
        if (kept_targets.has_depth && kept_targets.depth_addr != 0) {
            kept_depth_sampled = (t0 == kept_targets.depth_addr) ||
                                 (t1 == kept_targets.depth_addr) ||
                                 (t2 == kept_targets.depth_addr);
        }
    }

    if (fbf_pending.count > 0u) {
        const bool maybe_next_fbf =
            accelerate && !shadow_rendering && using_color_fb &&
            using_depth_fb == fbf_pending.using_depth_fb && !write_depth_fb &&
            !write_stencil_fb && color_sampled && regs.pipeline.num_vertices > 0u &&
            regs.pipeline.num_vertices <= 6u && cur_targets.SameFramebuffer(fbf_pending.targets);
        if (!maybe_next_fbf) {
            FlushFbfPostChain();
        }
    }

    const bool can_keep_targets =
        !shadow_rendering && !pipeline_info.state.blending.rgb_blend_emulation &&
        !pipeline_info.state.blending.alpha_blend_emulation;
    bool keeps_target = false;
    if (can_keep_targets && renderpass_cache.IsRendering() && !renderpass_cache.IsShadowPass() &&
        kept_pass_gen == renderpass_cache.PassGeneration() &&
        kept_targets.SameFramebuffer(cur_targets)) {
        if (!using_depth_fb && kept_targets.has_depth && fb_depth_addr != 0 && !depth_sampled &&
            fb_depth_addr != fb_color_addr) {
            using_depth_fb = true;
            keeps_target = true;
        }
        if (!using_color_fb && kept_targets.has_color && fb_color_addr != 0 && !color_sampled) {
            using_color_fb = true;
            keeps_target = true;
        }
    }

    bool proactive_depth = false;
    if (!keeps_target && can_keep_targets && using_color_fb && !using_depth_fb &&
        fb_depth_addr != 0 && fb_depth_addr != fb_color_addr && !depth_sampled) {
        const bool starting_new_pass = !renderpass_cache.IsRendering() ||
                                       renderpass_cache.IsShadowPass() ||
                                       kept_pass_gen != renderpass_cache.PassGeneration() ||
                                       !kept_targets.SameFramebuffer(cur_targets);
        if (starting_new_pass &&
            (runtime.HasPendingClearSurface(fb_color_addr, cur_targets.fb_w, cur_targets.fb_h) ||
             runtime.HasPendingClearSurface(fb_depth_addr, cur_targets.fb_w, cur_targets.fb_h))) {
            for (std::size_t i = 0; i < cz_target_count; ++i) {
                if (cz_target_history[i].SameFramebuffer(cur_targets)) {
                    using_depth_fb = true;
                    proactive_depth = true;
                    break;
                }
            }
        }
    }

    auto fb_helper = res_cache.GetFramebufferSurfaces(using_color_fb, using_depth_fb);
    Framebuffer* framebuffer = fb_helper.Framebuffer();
    if (!framebuffer || !framebuffer->IsValid()) {
        FlushFbfPostChain();
        vertex_batch.clear();
        return true;
    }

    const auto draw_rect = fb_helper.DrawRect();
    if (draw_rect.GetArea() == 0) {
        vertex_batch.clear();
        return true;
    }

    // Intersect hardware scissor rect with PICA ScissorMode::Include (eliminating software
    // discard_fragment() in the fragment shader to unlock Apple Silicon TBDR HSR & Early-Z).
    Common::Rectangle<u32> scissor = draw_rect;
    const auto scissor_mode = regs.rasterizer.scissor_test.mode.Value();
    if (scissor_mode == Pica::RasterizerRegs::ScissorMode::Include) {
        const auto [scissor_x1, scissor_y2, scissor_x2, scissor_y1] = fb_helper.Scissor();
        const auto clamp_to = [](s32 value, u32 low, u32 high) -> u32 {
            return static_cast<u32>(std::clamp<s64>(value, low, high));
        };
        scissor.left = clamp_to(scissor_x1, draw_rect.left, draw_rect.right);
        scissor.right = clamp_to(scissor_x2, scissor.left, draw_rect.right);
        scissor.bottom = clamp_to(scissor_y1, draw_rect.bottom, draw_rect.top);
        scissor.top = clamp_to(scissor_y2, scissor.bottom, draw_rect.top);
        if (scissor.GetArea() == 0) {
            vertex_batch.clear();
            return true;
        }
    } else if (scissor_mode == Pica::RasterizerRegs::ScissorMode::Exclude) {
        const auto [scissor_x1, scissor_y2, scissor_x2, scissor_y1] = fb_helper.Scissor();
        if (fs_data.scissor_x1 != scissor_x1 || fs_data.scissor_x2 != scissor_x2 ||
            fs_data.scissor_y1 != scissor_y1 || fs_data.scissor_y2 != scissor_y2) {
            fs_data.scissor_x1 = scissor_x1;
            fs_data.scissor_x2 = scissor_x2;
            fs_data.scissor_y1 = scissor_y1;
            fs_data.scissor_y2 = scissor_y2;
            fs_data_dirty = true;
        }
    }
    // Metal hardware strictly clips rasterized fragments to MTLViewport. Intersect `scissor`
    // with the active viewport so draws targeting e.g. 2400x4000 inside a 2560x5120 PoT target
    // do not poison has_upper_pad_write / outer_pad_clear_valid or disable 2400x4000 TBDR trim.
    if (!shadow_rendering) {
        const auto vp_clip = fb_helper.Viewport();
        const s64 vp_x0 = vp_clip.x;
        const s64 vp_y0 = vp_clip.y;
        const s64 vp_x1 = vp_x0 + vp_clip.width;
        const s64 vp_y1 = vp_y0 + vp_clip.height;
        const s64 vp_min_x = std::min(vp_x0, vp_x1);
        const s64 vp_max_x = std::max(vp_x0, vp_x1);
        const s64 vp_min_y = std::min(vp_y0, vp_y1);
        const s64 vp_max_y = std::max(vp_y0, vp_y1);
        if (vp_max_x > vp_min_x && vp_max_y > vp_min_y) {
            const auto clamp_vp = [](s64 value, u32 low, u32 high) -> u32 {
                return static_cast<u32>(std::clamp<s64>(value, low, high));
            };
            scissor.left = clamp_vp(vp_min_x, scissor.left, scissor.right);
            scissor.right = clamp_vp(vp_max_x, scissor.left, scissor.right);
            scissor.bottom = clamp_vp(vp_min_y, scissor.bottom, scissor.top);
            scissor.top = clamp_vp(vp_max_y, scissor.bottom, scissor.top);
            if (scissor.GetArea() == 0) {
                vertex_batch.clear();
                return true;
            }
        }
    }

    pipeline_info.state.attachments.color = framebuffer->Format(SurfaceType::Color);
    pipeline_info.state.attachments.depth = framebuffer->Format(SurfaceType::Depth);
    pipeline_info.state.attachments.sample_count = framebuffer->Samples();

    // Series 16 / rc68 + rc82: compute exact FSOverride flags (tautological alpha test, unused
    // color/alpha) via TEV alpha interval analysis using uploaded min_alpha tracking, and fold
    // constant-alpha blends (checking Surface::IsCustom() per live texture unit).
    struct QueriedTexUnit {
        bool queried{false};
        bool is_custom{false};
        bool is_uniform_white{false};
        u8 min_alpha{0};
        u32 levels{0};
    };
    std::array<QueriedTexUnit, 3> queried_units{};
    const auto pica_textures_all = regs.texturing.GetTextures();
    auto query_unit = [&](u32 u) -> const QueriedTexUnit& {
        auto& q = queried_units[u];
        if (q.queried || u >= pica_textures_all.size()) {
            return q;
        }
        q.queried = true;
        const auto& tex = pica_textures_all[u];
        if (!tex.enabled) {
            return q;
        }
        const PAddr t_addr = tex.config.GetPhysicalAddress();
        if (t_addr == 0 || t_addr == fb_color_addr || t_addr == fb_depth_addr) {
            return q;
        }
        const u32 eff_max_level =
            std::max<u32>(1u, VideoCore::MipLevels(tex.config.width, tex.config.height,
                                                   tex.config.lod.max_level)) -
            1u;
        Surface& s = res_cache.GetTextureSurface(tex);
        q.is_custom = s.IsCustom();
        q.is_uniform_white = s.IsUniformClearWhite();
        q.min_alpha = s.EffectiveMinAlpha(eff_max_level);
        q.levels = s.levels;
        return q;
    };

    u8 fs_overrides = Pica::Shader::FSOverride::None;
    {
        using CF = Pica::FramebufferRegs::CompareFunc;
        using TexType = Pica::TexturingRegs::TextureConfig::TextureType;
        using WrapMode = Pica::TexturingRegs::TextureConfig::WrapMode;
        const auto fb_color_fmt = regs.framebuffer.framebuffer.color_format.Value();
        const bool is_no_alpha_fb =
            fb_color_fmt == Pica::FramebufferRegs::ColorFormat::RGB565 ||
            fb_color_fmt == Pica::FramebufferRegs::ColorFormat::RGB8;
        const auto afunc = alpha_test.func.Value();
        const u32 aref = alpha_test.ref.Value();
        bool alpha_always = !alpha_test.enable || afunc == CF::Always ||
                            (afunc == CF::GreaterThanOrEqual && aref == 0) ||
                            (afunc == CF::LessThanOrEqual && aref == 255);
        const bool need_alpha_test_fold = !shadow_rendering && alpha_test.enable && !alpha_always;
        const auto& bl_cur = pipeline_info.state.blending;
        const bool blend_can_use_src_a =
            !shadow_rendering && regs.texturing.fog_mode != Pica::TexturingRegs::FogMode::Gas &&
            bl_cur.blend_enable != 0 && !bl_cur.rgb_blend_emulation && !bl_cur.alpha_blend_emulation;
        const bool blend_reads_src_a =
            blend_can_use_src_a &&
            (((bl_cur.color_write_mask & 0x7u) != 0u &&
              (BlendFactorReadsSourceAlpha(bl_cur.src_color_blend_factor) ||
               BlendFactorReadsSourceAlpha(bl_cur.dst_color_blend_factor))) ||
             ((bl_cur.color_write_mask & 0x8u) != 0u && !is_no_alpha_fb &&
              (BlendFactorReadsSourceAlpha(bl_cur.src_alpha_blend_factor) ||
               BlendFactorReadsSourceAlpha(bl_cur.dst_alpha_blend_factor))));

        if (need_alpha_test_fold || blend_reads_src_a) {
            const bool custom_tex_on = Settings::values.custom_textures.GetValue();
            auto border_alpha_of = [&](const auto& tex) -> std::pair<bool, u8> {
                const auto ws = tex.config.wrap_s.Value();
                const auto wt = tex.config.wrap_t.Value();
                const bool uses_border =
                    (ws == WrapMode::ClampToBorder || ws == WrapMode::ClampToBorder2 ||
                     wt == WrapMode::ClampToBorder || wt == WrapMode::ClampToBorder2);
                return {uses_border, static_cast<u8>(tex.config.border_color.a)};
            };

            // Pass 1: zero-lookup check from PICA format opacity only.
            std::array<AlphaRange, 3> tex_alpha{};
            tex_alpha.fill(AlphaRange::Full());
            if (!custom_tex_on) {
                for (u32 u = 0; u < 3 && u < pica_textures_all.size(); ++u) {
                    const auto& tex = pica_textures_all[u];
                    if (!tex.enabled) continue;
                    if (u == 0) {
                        const auto ttype = tex.config.type.Value();
                        if (ttype != TexType::Texture2D && ttype != TexType::Projection2D) {
                            continue;
                        }
                    }
                    if (!IsOpaquePicaTextureFormat(tex.format)) continue;
                    const auto [uses_border, border_a] = border_alpha_of(tex);
                    const u8 lo = uses_border ? border_a : 255u;
                    tex_alpha[u] = AlphaRange{lo, 255u};
                }
            }
            AlphaRange primary_alpha = AlphaRange::Full();
            {
                using Src = Pica::TexturingRegs::TevStageConfig::Source;
                using Op = Pica::TexturingRegs::TevStageConfig::Operation;
                const auto tev_stages = regs.texturing.GetTevStages();
                bool alpha_reads_primary = false;
                for (u32 i = 0; i < 6 && i < tev_stages.size(); ++i) {
                    const auto& st = tev_stages[i];
                    if (st.color_op == Op::Dot3_RGBA) continue;
                    const Src s1 = (i == 0 && st.alpha_source1 == Src::Previous)
                                       ? st.alpha_source3.Value()
                                       : st.alpha_source1.Value();
                    const Src s2 = (i == 0 && st.alpha_source2 == Src::Previous)
                                       ? st.alpha_source3.Value()
                                       : st.alpha_source2.Value();
                    const Src s3 = st.alpha_source3.Value();
                    if (s1 == Src::PrimaryColor || s2 == Src::PrimaryColor ||
                        s3 == Src::PrimaryColor) {
                        alpha_reads_primary = true;
                        break;
                    }
                }
                if (alpha_reads_primary) {
                    if (accelerate) {
                        u8 pa_lo = 0u;
                        u8 pa_hi = 255u;
                        if (ResolvePrimaryColorAlpha(accelerate, pa_lo, pa_hi) ||
                            ResolveSmallDrawPrimaryColorAlpha(is_indexed, pa_lo, pa_hi)) {
                            primary_alpha = AlphaRange{pa_lo, pa_hi};
                        }
                    } else if (!vertex_batch.empty() && vertex_batch.size() <= 256u) {
                        u8 lo = 255u;
                        u8 hi = 0u;
                        bool ok = true;
                        for (const auto& hv : vertex_batch) {
                            if (!std::isfinite(hv.color.w)) {
                                ok = false;
                                break;
                            }
                            const f32 c = std::clamp(hv.color.w, 0.0f, 1.0f);
                            const f32 scaled = c * 255.0f;
                            const u8 rounded = RoundUnitToU8(c);
                            u8 v_lo = rounded;
                            u8 v_hi = rounded;
                            if (std::fabs(scaled - std::round(scaled)) > 0.45f) {
                                v_lo = (rounded > 0u) ? static_cast<u8>(rounded - 1u) : u8{0};
                                v_hi = (rounded < 255u) ? static_cast<u8>(rounded + 1u) : u8{255};
                            }
                            lo = std::min(lo, v_lo);
                            hi = std::max(hi, v_hi);
                        }
                        if (ok && lo <= hi) {
                            primary_alpha = AlphaRange{lo, hi};
                        }
                    }
                }
            }
            AlphaRange a_range = EvaluateTevAlphaInterval(regs, tex_alpha, primary_alpha);
            AlphaTestEval at_eval = need_alpha_test_fold
                                        ? EvaluateAlphaTestRange(a_range, afunc, aref)
                                        : AlphaTestEval::AlwaysPass;

            // Pass 2: query uploaded Surface::EffectiveMinAlpha() when still unresolved.
            const bool need_pass2 =
                (need_alpha_test_fold && at_eval == AlphaTestEval::Dynamic) ||
                (blend_reads_src_a && !a_range.IsExact());
            if (need_pass2) {
                const u8 peek_overrides =
                    (!shadow_rendering && !write_color_fb)
                        ? static_cast<u8>(Pica::Shader::FSOverride::ColorOutUnused)
                        : Pica::Shader::FSOverride::None;
                const u8 peek_mask = pipeline_cache.PeekFSUsedTexMask(regs, peek_overrides);
                for (u32 u = 0; u < 3 && u < pica_textures_all.size(); ++u) {
                    if ((peek_mask & static_cast<u8>(1u << u)) == 0u) {
                        continue;
                    }
                    const auto& tex = pica_textures_all[u];
                    if (!tex.enabled) {
                        continue;
                    }
                    if (u == 0) {
                        const auto ttype = tex.config.type.Value();
                        if (ttype != TexType::Texture2D && ttype != TexType::Projection2D) {
                            continue;
                        }
                    }
                    const auto [uses_border, border_a] = border_alpha_of(tex);
                    if (IsOpaquePicaTextureFormat(tex.format)) {
                        if (custom_tex_on) {
                            const auto& q = query_unit(u);
                            if (q.queried && !q.is_custom) {
                                const u8 lo = uses_border ? border_a : 255u;
                                tex_alpha[u] = AlphaRange{lo, 255u};
                            }
                        }
                        continue;
                    }
                    const auto& q = query_unit(u);
                    if (q.queried && !q.is_custom && q.min_alpha > 0u) {
                        const u8 lo = uses_border ? std::min(q.min_alpha, border_a) : q.min_alpha;
                        tex_alpha[u] = AlphaRange{lo, 255u};
                    }
                }
                a_range = EvaluateTevAlphaInterval(regs, tex_alpha, primary_alpha);
                if (need_alpha_test_fold) {
                    at_eval = EvaluateAlphaTestRange(a_range, afunc, aref);
                }
            }

            if (need_alpha_test_fold) {
                if (at_eval == AlphaTestEval::AlwaysPass) {
                    alpha_always = true;
                } else if (at_eval == AlphaTestEval::AlwaysFail) {
                    vertex_batch.clear();
                    return true;
                }
            }
            if (blend_reads_src_a && a_range.IsExact()) {
                FoldConstantBlending(pipeline_info.state.blending, std::optional<u8>{a_range.lo},
                                     is_no_alpha_fb, pipeline_info.dynamic_info.blend_color);
                write_color_fb = shadow_rendering || (pipeline_info.GetFinalColorWriteMask() != 0);
                if (!write_color_fb && !write_depth_fb && !write_stencil_fb) {
                    vertex_batch.clear();
                    return true;
                }
            }
        }
        if (alpha_always) {
            fs_overrides |= Pica::Shader::FSOverride::AlphaTestAlways;
        }
        if (!shadow_rendering && !write_color_fb) {
            fs_overrides |= Pica::Shader::FSOverride::ColorOutUnused;
        } else if (!shadow_rendering && alpha_always) {
            const u32 color_mask = pipeline_info.GetFinalColorWriteMask();
            const bool no_alpha_storage = ((color_mask & 0x8u) == 0u);
            bool folded_blend_reads_src_alpha = false;
            const auto& bl_fold = pipeline_info.state.blending;
            if (bl_fold.blend_enable != 0) {
                folded_blend_reads_src_alpha =
                    BlendFactorReadsSourceAlpha(bl_fold.src_color_blend_factor) ||
                    BlendFactorReadsSourceAlpha(bl_fold.dst_color_blend_factor) ||
                    BlendFactorReadsSourceAlpha(bl_fold.src_alpha_blend_factor) ||
                    BlendFactorReadsSourceAlpha(bl_fold.dst_alpha_blend_factor);
            } else if (bl_fold.rgb_blend_emulation != 0 || bl_fold.alpha_blend_emulation != 0) {
                const auto& ab = regs.framebuffer.output_merger.alpha_blending;
                folded_blend_reads_src_alpha =
                    BlendFactorReadsSourceAlpha(ab.factor_source_rgb) ||
                    BlendFactorReadsSourceAlpha(ab.factor_dest_rgb) ||
                    BlendFactorReadsSourceAlpha(ab.factor_source_a) ||
                    BlendFactorReadsSourceAlpha(ab.factor_dest_a);
            }
            if (no_alpha_storage && !folded_blend_reads_src_alpha &&
                regs.texturing.fog_mode != Pica::TexturingRegs::FogMode::Gas) {
                fs_overrides |= Pica::Shader::FSOverride::AlphaOutUnused;
            }
        }
    }

    const auto vp_for_cov = fb_helper.Viewport();
    pipeline_info.dynamic_info.viewport = Common::Rectangle<s32>{
        vp_for_cov.x,
        vp_for_cov.y,
        vp_for_cov.x + vp_for_cov.width,
        vp_for_cov.y + vp_for_cov.height,
    };
    pipeline_info.dynamic_info.scissor = scissor;
    pipeline_info.dynamic_info.depth_clamp =
        !shadow_rendering && Pica::Shader::FramebufferConfig::IsCustomDepthMap(regs);

    // Select fragment shader first so SyncTextureUnits skips any texture unit unused by MSL!
    u8 metal_fs_flags = ShaderGen::MetalFSFlag::None;
    bool tex0_fb_fetch = false;
    bool tex0_fb_full_cov = false;
    FullscreenClearInfo tex0_fb_clear_info{};
    {
        using TexType = Pica::TexturingRegs::TextureConfig::TextureType;
        using WrapMode = Pica::TexturingRegs::TextureConfig::WrapMode;
        if (!shadow_rendering && regs.texturing.main_config.texture0_enable != 0 &&
            regs.texturing.texture0.type.Value() == TexType::Shadow2D &&
            fs_data.shadow_texture_bias > 0) {
            const auto& q0 = query_unit(0);
            if (q0.queried && q0.is_uniform_white) {
                metal_fs_flags |= ShaderGen::MetalFSFlag::Shadow2DUnshadowed;
            }
        }
        if (accelerate && !shadow_rendering && using_color_fb && color_sampled &&
            framebuffer->color_id && framebuffer->ColorLevel() == 0u &&
            regs.pipeline.num_vertices > 0u && regs.pipeline.num_vertices <= 6u &&
            regs.texturing.fog_mode != Pica::TexturingRegs::FogMode::Gas &&
            !pipeline_info.state.blending.rgb_blend_emulation &&
            !pipeline_info.state.blending.alpha_blend_emulation &&
            regs.texturing.main_config.texture0_enable != 0 &&
            regs.texturing.texture0.type.Value() == TexType::Texture2D &&
            pica_textures_all[0].enabled &&
            pica_textures_all[0].config.GetPhysicalAddress() == fb_color_addr &&
            pica_textures_all[0].format == Pica::TexturingRegs::TextureFormat::RGBA8 &&
            (!pica_textures_all[1].enabled ||
             pica_textures_all[1].config.GetPhysicalAddress() != fb_color_addr) &&
            (!pica_textures_all[2].enabled ||
             pica_textures_all[2].config.GetPhysicalAddress() != fb_color_addr)) {
            const auto ws0 = pica_textures_all[0].config.wrap_s.Value();
            const auto wt0 = pica_textures_all[0].config.wrap_t.Value();
            const bool uses_border0 =
                (ws0 == WrapMode::ClampToBorder || ws0 == WrapMode::ClampToBorder2 ||
                 wt0 == WrapMode::ClampToBorder || wt0 == WrapMode::ClampToBorder2);
            const Surface& fb_s = res_cache.GetSurface(framebuffer->color_id);
            if (!uses_border0 && fb_s.pixel_format == VideoCore::PixelFormat::RGBA8 &&
                !fb_s.IsCustom() && !fb_s.HasPendingClear() && !fb_s.HasDeferredBlit() &&
                fb_s.levels == 1u &&
                pica_textures_all[0].config.width == fb_s.width &&
                pica_textures_all[0].config.height == fb_s.height &&
                (pipeline_cache.PeekFSUsedTexMask(regs, fs_overrides) & 0x01u) != 0u) {
                const bool scissor_origin =
                    (scissor.left == 0u && scissor.bottom == 0u && scissor.right > 0u &&
                     scissor.top > 0u);
                const u32 cov_w = scissor_origin ? scissor.right : 1u;
                const u32 cov_h = scissor_origin ? scissor.top : 1u;
                Tex0IdentityQuery id_q{static_cast<f32>(fb_s.GetScaledWidth()),
                                       static_cast<f32>(fb_s.GetScaledHeight()), false};
                const bool cov = EvaluateFullscreenQuadCoverage(
                    is_indexed, cov_w, cov_h, pipeline_info.dynamic_info.depth_clamp,
                    &tex0_fb_clear_info, &id_q);
                if (id_q.is_identity) {
                    tex0_fb_fetch = true;
                    metal_fs_flags |= ShaderGen::MetalFSFlag::Tex0FbFetch;
                    tex0_fb_full_cov = scissor_origin && cov;
                }
            }
        }
        const u8 pica_lod_free = Pica::Shader::TextureConfig::LodUnitsMask(regs.texturing) & 0x7u;
        const bool check_lod_units = !shadow_rendering;
        if (check_lod_units) {
            std::optional<u8> peek_mask_opt;
            for (u32 u = 0; u < 3 && u < pica_textures_all.size(); ++u) {
                if ((pica_lod_free & static_cast<u8>(1u << u)) != 0u) {
                    continue;
                }
                const auto& tex = pica_textures_all[u];
                if (!tex.enabled || tex.config.min_filter != tex.config.mag_filter) {
                    continue;
                }
                if (u == 0) {
                    const auto ttype = tex.config.type.Value();
                    if (ttype != TexType::Texture2D && ttype != TexType::Projection2D) {
                        continue;
                    }
                }
                if (!peek_mask_opt.has_value()) {
                    peek_mask_opt = pipeline_cache.PeekFSUsedTexMask(regs, fs_overrides);
                }
                if ((*peek_mask_opt & static_cast<u8>(1u << u)) == 0u) {
                    continue;
                }
                const PAddr t_addr = tex.config.GetPhysicalAddress();
                if (t_addr == fb_color_addr && framebuffer->color_id &&
                    framebuffer->ColorLevel() == 0u) {
                    const Surface& fb_s = res_cache.GetSurface(framebuffer->color_id);
                    if (!fb_s.IsCustom() && fb_s.levels == 1u) {
                        metal_fs_flags |= static_cast<u8>(ShaderGen::MetalFSFlag::LodFreeTex0 << u);
                    }
                    continue;
                }
                const auto& q = query_unit(u);
                if (q.queried && !q.is_custom && q.levels == 1u) {
                    metal_fs_flags |= static_cast<u8>(ShaderGen::MetalFSFlag::LodFreeTex0 << u);
                }
            }
        }
    }
    user_config.use_custom_normal.Assign(0);
    pipeline_cache.UseFragmentShader(regs, user_config, fs_overrides, metal_fs_flags);
    if (pipeline_cache.CurrentFSAlphaTestNever()) {
        vertex_batch.clear();
        return true;
    }
    const bool fallback_alpha_test =
        (fs_overrides & Pica::Shader::FSOverride::AlphaTestAlways) == 0;
    const bool alpha_always_draw = !fallback_alpha_test;

    const auto check_full_target_coverage =
        [&](const Surface* surf, u32 level, FullscreenClearInfo* out_clear = nullptr) -> bool {
        if (!accelerate || !surf || scissor_mode == Pica::RasterizerRegs::ScissorMode::Exclude ||
            !alpha_always_draw || regs.texturing.fog_mode == Pica::TexturingRegs::FogMode::Gas ||
            pipeline_info.state.blending.rgb_blend_emulation != 0 ||
            pipeline_info.state.blending.alpha_blend_emulation != 0) {
            return false;
        }
        u32 req_w = 0u;
        u32 req_h = 0u;
        if (!GetRequiredClearExtent(surf, level, req_w, req_h)) {
            return false;
        }
        if (scissor.left != 0u || scissor.bottom != 0u || scissor.right < req_w ||
            scissor.top < req_h) {
            return false;
        }
        return EvaluateFullscreenQuadCoverage(is_indexed, req_w, req_h,
                                              pipeline_info.dynamic_info.depth_clamp, out_clear);
    };

    const u32 full_color_mask =
        (cur_targets.color_fmt == Pica::FramebufferRegs::ColorFormat::RGB565 ||
         cur_targets.color_fmt == Pica::FramebufferRegs::ColorFormat::RGB8)
            ? 0x7u
            : 0xFu;
    bool color_overwrite_eligible = false;
    {
        using LO = Pica::FramebufferRegs::LogicOp;
        using CF = Pica::FramebufferRegs::CompareFunc;
        const auto& ds = pipeline_info.state.depth_stencil;
        const auto& bl = pipeline_info.state.blending;
        const bool logic_op_overwrite =
            (bl.logic_op == LO::Copy || bl.logic_op == LO::Clear ||
             bl.logic_op == LO::Set || bl.logic_op == LO::CopyInverted);
        const bool depth_always = (!ds.depth_test_enable || ds.depth_compare_op == CF::Always);
        const bool stencil_always =
            (!ds.stencil_test_enable || ds.stencil_compare_op == CF::Always);
        color_overwrite_eligible =
            write_color_fb && bl.blend_enable == 0 && logic_op_overwrite &&
            (bl.color_write_mask & full_color_mask) == full_color_mask &&
            depth_always && stencil_always;
    }

    // Fuse consecutive pure fullscreen Tex0FbFetch post-processing quads (e.g. RE:R tone-map +
    // color-grade chains) into a single fullscreen triangle draw with zero inter-draw ROG waits.
    bool fbf_post_handled = false;
    {
        const bool is_pure_fbf_post =
            tex0_fb_fetch && tex0_fb_full_cov && color_overwrite_eligible &&
            pipeline_info.state.blending.logic_op == Pica::FramebufferRegs::LogicOp::Copy &&
            pipeline_info.state.blending.color_write_mask == 0xFu &&
            !write_depth_fb && !write_stencil_fb && alpha_always_draw &&
            scissor_mode != Pica::RasterizerRegs::ScissorMode::Exclude &&
            regs.texturing.fog_mode == Pica::TexturingRegs::FogMode::None &&
            !pipeline_cache.CurrentFSUsesLighting() &&
            (pipeline_cache.CurrentFSDiagBits() & PicaFsDiagBit::ProcTex) == 0u &&
            pipeline_cache.CurrentFSUsedTexMask() == 0u &&
            !Pica::Shader::FramebufferConfig::IsCustomDepthMap(regs);

        bool prim_ok = false;
        std::optional<Pica::Shader::FSConfig> link_cfg;
        u64 link_hash = 0u;
        if (is_pure_fbf_post) {
            u8 tmp_tm = Pica::Shader::FSResource::AllTex;
            link_cfg.emplace(regs, fs_overrides, &tmp_tm);
            link_cfg->framebuffer.scissor_test_mode.Assign(
                Pica::RasterizerRegs::ScissorMode::Disabled);
            link_cfg->framebuffer.custom_depth_map.Assign(0);
            link_cfg->texture.lod_single_level.Assign(0);
            link_hash = link_cfg->Hash();
            bool link_uses_prim = false;
            using Src = Pica::TexturingRegs::TevStageConfig::Source;
            using Op = Pica::TexturingRegs::TevStageConfig::Operation;
            for (u32 i = 0u; i < link_cfg->texture.tev_stages.size(); ++i) {
                const Pica::TexturingRegs::TevStageConfig st = link_cfg->texture.tev_stages[i];
                const Src csrcs[3] = {st.color_source1, st.color_source2, st.color_source3};
                for (u32 k = 0u; k < 3u; ++k) {
                    const Src eff = (i == 0u && csrcs[k] == Src::Previous) ? st.color_source3.Value()
                                                                           : csrcs[k];
                    if (eff == Src::PrimaryColor) link_uses_prim = true;
                }
                if (st.color_op != Op::Dot3_RGBA) {
                    const Src asrcs[3] = {st.alpha_source1, st.alpha_source2, st.alpha_source3};
                    for (u32 k = 0u; k < 3u; ++k) {
                        const Src eff =
                            (i == 0u && asrcs[k] == Src::Previous) ? st.alpha_source3.Value()
                                                                   : asrcs[k];
                        if (eff == Src::PrimaryColor) link_uses_prim = true;
                    }
                }
            }
            prim_ok = !link_uses_prim || tex0_fb_clear_info.uniform_primary_color;
        }

        if (is_pure_fbf_post && prim_ok) {
            const Surface& c_surf_chk = res_cache.GetSurface(framebuffer->color_id);
            const Surface* d_surf_chk =
                framebuffer->depth_id ? &res_cache.GetSurface(framebuffer->depth_id) : nullptr;
            const bool surf_clean =
                !c_surf_chk.HasPendingClear() && !c_surf_chk.HasDeferredBlit() &&
                !c_surf_chk.HasPartialFallback();
            const u32 c_fmt = static_cast<u32>(c_surf_chk.traits.native);
            const u32 d_fmt = d_surf_chk ? static_cast<u32>(d_surf_chk->traits.native)
                                         : static_cast<u32>(MTLPixelFormatInvalid);
            const u32 s_fmt =
                (d_surf_chk && d_surf_chk->traits.native == MTLPixelFormatDepth32Float_Stencil8)
                    ? d_fmt
                    : static_cast<u32>(MTLPixelFormatInvalid);
            const u32 samples = std::max<u32>(1u, static_cast<u32>(c_surf_chk.sample_count));

            auto pack_link_u = [&]() noexcept -> MetalFusedFbfLinkUniforms {
                auto pack_h4 = [](const auto& v) noexcept -> MetalHalf4 {
                    return MetalHalf4{static_cast<__fp16>(v[0]), static_cast<__fp16>(v[1]),
                                      static_cast<__fp16>(v[2]), static_cast<__fp16>(v[3])};
                };
                MetalFusedFbfLinkUniforms lu{};
                for (u32 i = 0u; i < 6u; ++i) {
                    lu.const_color[i] = pack_h4(fs_data.const_color[i]);
                }
                lu.tev_combiner_buffer_color = pack_h4(fs_data.tev_combiner_buffer_color);
                if (tex0_fb_clear_info.uniform_primary_color) {
                    lu.primary_color = pack_h4(tex0_fb_clear_info.primary_color);
                } else {
                    lu.primary_color = MetalHalf4{static_cast<__fp16>(1.0f), static_cast<__fp16>(1.0f),
                                                  static_cast<__fp16>(1.0f), static_cast<__fp16>(1.0f)};
                }
                return lu;
            };

            // 1. Continue an active pending fused chain if this draw matches its next expected link.
            if (fbf_pending.count > 0u) {
                if (surf_clean && fbf_pending.color_id == framebuffer->color_id &&
                    fbf_pending.depth_id == framebuffer->depth_id &&
                    fbf_pending.color_level == framebuffer->ColorLevel() &&
                    fbf_pending.depth_level == framebuffer->DepthLevel() &&
                    fbf_pending.scissor == scissor &&
                    fbf_pending.count < fbf_pending.expected_count &&
                    fbf_pending.expected_hashes[fbf_pending.count] == link_hash) {
                    fbf_pending.uniforms.links[fbf_pending.count] = pack_link_u();
                    ++fbf_pending.count;
                    if (fbf_pending.count == fbf_pending.expected_count) {
                        FlushFbfPostChain();
                    }
                    vertex_batch.clear();
                    return true;
                }
                FlushFbfPostChain();
            }

            // 2. Start a new pending fused chain if this head is known and ALL prefix PSOs are ready.
            const bool is_m4 = instance.IsMetal4Active();
            const u32 key_d_fmt = is_m4 ? static_cast<u32>(MTLPixelFormatInvalid) : d_fmt;
            const u32 key_s_fmt = is_m4 ? static_cast<u32>(MTLPixelFormatInvalid) : s_fmt;
            const u64 head_sig =
                link_hash ^ (static_cast<u64>(c_fmt) << 32) ^ (static_cast<u64>(key_d_fmt) << 16) ^
                static_cast<u64>(key_s_fmt) ^ (static_cast<u64>(samples) << 48);

            const FbfKnownChain* armed = nullptr;
            std::size_t armed_idx = kMaxKnownFbfChains;
            if (surf_clean) {
                for (std::size_t i = 0u; i < fbf_known_count; ++i) {
                    auto& kc = fbf_known_chains[i];
                    if (kc.head_sig == head_sig && kc.expected_count >= 2u &&
                        kc.link_hashes[0] == link_hash) {
                        if (kc.reobserve_once) {
                            kc.reobserve_once = false;
                            break;
                        }
                        bool all_ready = true;
                        for (u32 pi = 0u; pi < kc.expected_count; ++pi) {
                            if (!pipeline_cache.IsFusedFbfPostReady(kc.prefix_keys[pi])) {
                                all_ready = false;
                                break;
                            }
                        }
                        if (all_ready) {
                            armed = &kc;
                            armed_idx = i;
                        }
                        break;
                    }
                }
            }

            if (armed) {
                FinalizeObservedFbfChain();
                fbf_pending.fb_params = static_cast<const VideoCore::FramebufferParams&>(*framebuffer);
                fbf_pending.color_id = framebuffer->color_id;
                fbf_pending.depth_id = framebuffer->depth_id;
                fbf_pending.color_level = framebuffer->ColorLevel();
                fbf_pending.depth_level = framebuffer->DepthLevel();
                fbf_pending.targets = cur_targets;
                fbf_pending.using_depth_fb = using_depth_fb;
                fbf_pending.scissor = scissor;
                fbf_pending.expected_count = armed->expected_count;
                fbf_pending.known_index = armed_idx;
                fbf_pending.expected_hashes = armed->link_hashes;
                fbf_pending.prefix_keys = armed->prefix_keys;
                fbf_pending.uniforms = {};
                fbf_pending.uniforms.links[0] = pack_link_u();
                fbf_pending.count = 1u;
                vertex_batch.clear();
                return true;
            }

            // 3. Passive chain observation (Frame 1): record consecutive pure FBF quads and
            // asynchronously precompile their fused PSO once the chain finishes.
            const bool continues_obs =
                fbf_obs.count > 0u && fbf_obs.count < kMaxFusedFbfLinks &&
                fbf_obs.color_id == framebuffer->color_id &&
                fbf_obs.depth_id == framebuffer->depth_id &&
                fbf_obs.color_level == framebuffer->ColorLevel() &&
                fbf_obs.depth_level == framebuffer->DepthLevel() &&
                fbf_obs.scissor == scissor && fbf_obs.color_fmt == c_fmt &&
                fbf_obs.depth_fmt == d_fmt && fbf_obs.stencil_fmt == s_fmt &&
                fbf_obs.sample_count == samples;
            if (!continues_obs) {
                FinalizeObservedFbfChain();
                fbf_obs.color_id = framebuffer->color_id;
                fbf_obs.depth_id = framebuffer->depth_id;
                fbf_obs.color_level = framebuffer->ColorLevel();
                fbf_obs.depth_level = framebuffer->DepthLevel();
                fbf_obs.color_fmt = c_fmt;
                fbf_obs.depth_fmt = d_fmt;
                fbf_obs.stencil_fmt = s_fmt;
                fbf_obs.sample_count = samples;
                fbf_obs.scissor = scissor;
                fbf_obs.count = 0u;
            }
            fbf_obs.cfgs[fbf_obs.count].emplace(*link_cfg);
            fbf_obs.hashes[fbf_obs.count] = link_hash;
            ++fbf_obs.count;
            fbf_post_handled = true;
        } else {
            if (fbf_pending.count > 0u) {
                FlushFbfPostChain();
            }
            if (fbf_obs.count > 0u) {
                FinalizeObservedFbfChain();
            }
        }
    }
    (void)fbf_post_handled;

    if (accelerate && !shadow_rendering && using_color_fb && !write_depth_fb &&
        !write_stencil_fb && color_overwrite_eligible && !tex0_fb_fetch &&
        framebuffer->color_id && framebuffer->ColorLevel() == 0u &&
        regs.pipeline.num_vertices > 0u && regs.pipeline.num_vertices <= 6u &&
        !Pica::Shader::FramebufferConfig::IsCustomDepthMap(regs) &&
        alpha_always_draw &&
        regs.texturing.fog_mode == Pica::TexturingRegs::FogMode::None &&
        (pipeline_cache.CurrentFSDiagBits() & PicaFsDiagBit::ProcTex) == 0u &&
        !pipeline_cache.CurrentFSUsesFramebufferFetch() &&
        pipeline_cache.CurrentFSUsedTexMask() == 0x01u &&
        pipeline_info.state.blending.logic_op == Pica::FramebufferRegs::LogicOp::Copy &&
        pipeline_info.state.blending.rgb_blend_emulation == 0 &&
        pipeline_info.state.blending.alpha_blend_emulation == 0 &&
        scissor_mode != Pica::RasterizerRegs::ScissorMode::Exclude &&
        regs.texturing.main_config.texture0_enable != 0 &&
        pica_textures_all[0].enabled &&
        regs.texturing.texture0.type.Value() ==
            Pica::TexturingRegs::TextureConfig::TextureType::Texture2D) {
        using WrapMode = Pica::TexturingRegs::TextureConfig::WrapMode;
        const PAddr t0_addr = pica_textures_all[0].config.GetPhysicalAddress();
        const auto ws0 = pica_textures_all[0].config.wrap_s.Value();
        const auto wt0 = pica_textures_all[0].config.wrap_t.Value();
        const bool uses_border0 =
            (ws0 == WrapMode::ClampToBorder || ws0 == WrapMode::ClampToBorder2 ||
             wt0 == WrapMode::ClampToBorder || wt0 == WrapMode::ClampToBorder2);
        const bool alpha_unused =
            (fs_overrides & Pica::Shader::FSOverride::AlphaOutUnused) != 0u;
        if (!uses_border0 && t0_addr != 0u && t0_addr != fb_color_addr &&
            t0_addr != fb_depth_addr) {
            const VideoCore::SurfaceId dst_color_id = framebuffer->color_id;
            const Surface& pre_dst = res_cache.GetSurface(dst_color_id);
            const u32 pre_sw = pre_dst.GetScaledWidth();
            const u32 pre_sh = pre_dst.GetScaledHeight();
            u32 req_w = 0u;
            u32 req_h = 0u;
            const bool pre_compat =
                pre_dst.sample_count == 1u && !pre_dst.IsCustom() &&
                pre_dst.type == VideoCore::SurfaceType::Color &&
                pre_dst.current == Type::Scaled && pre_dst.levels == 1u &&
                pre_dst.texture_type == VideoCore::TextureType::Texture2D &&
                pica_textures_all[0].config.width == pre_dst.width &&
                pica_textures_all[0].config.height == pre_dst.height &&
                (static_cast<u64>(pre_sw) * static_cast<u64>(pre_sh) >= 1'500'000ULL) &&
                GetRequiredClearExtent(&pre_dst, 0u, req_w, req_h) &&
                scissor.left == 0u && scissor.bottom == 0u &&
                scissor.right >= req_w && scissor.top >= req_h;
            if (pre_compat) {
                FullscreenClearInfo id_clear_info{};
                Tex0IdentityQuery id_q{static_cast<f32>(pre_sw), static_cast<f32>(pre_sh), false};
                const bool cov = EvaluateFullscreenQuadCoverage(
                    is_indexed, req_w, req_h, pipeline_info.dynamic_info.depth_clamp,
                    &id_clear_info, &id_q);
                if (cov && id_q.is_identity) {
                    const std::optional<std::array<f32, 4>> prim =
                        id_clear_info.uniform_primary_color
                            ? std::optional<std::array<f32, 4>>{id_clear_info.primary_color}
                            : std::nullopt;
                    if (EvaluateIdentityTex0Copy(regs, prim, pipeline_info.state.blending.logic_op,
                                                 alpha_unused)) {
                        // Look up source texture FIRST so SlotVector::Reserve() cannot dangle dst_surf.
                        Surface& src_surf = res_cache.GetTextureSurface(pica_textures_all[0]);
                        Surface& dst_surf = res_cache.GetSurface(dst_color_id);
                        const bool compat =
                            &src_surf != &dst_surf && src_surf.addr != 0u &&
                            src_surf.sample_count == 1u && dst_surf.sample_count == 1u &&
                            !src_surf.IsCustom() && !dst_surf.IsCustom() &&
                            (src_surf.type == VideoCore::SurfaceType::Color ||
                             src_surf.type == VideoCore::SurfaceType::Texture) &&
                            dst_surf.type == VideoCore::SurfaceType::Color &&
                            src_surf.pixel_format == dst_surf.pixel_format &&
                            src_surf.traits.native == dst_surf.traits.native &&
                            src_surf.width == dst_surf.width &&
                            src_surf.height == dst_surf.height &&
                            src_surf.res_scale == dst_surf.res_scale &&
                            src_surf.GetScaledWidth() == dst_surf.GetScaledWidth() &&
                            src_surf.GetScaledHeight() == dst_surf.GetScaledHeight() &&
                            pica_textures_all[0].config.width == src_surf.width &&
                            pica_textures_all[0].config.height == src_surf.height &&
                            src_surf.current == Type::Scaled && dst_surf.current == Type::Scaled &&
                            src_surf.levels == 1u && dst_surf.levels == 1u &&
                            src_surf.texture_type == VideoCore::TextureType::Texture2D &&
                            dst_surf.texture_type == VideoCore::TextureType::Texture2D &&
                            !src_surf.HasPendingClear() && !src_surf.HasDeferredBlit() &&
                            src_surf.identity_pin_detach_streak < 2u;
                        if (compat && runtime.TryZeroCopyIdentityPin(src_surf, dst_surf)) {
                            vertex_batch.clear();
                            return true;
                        }
                    }
                }
            }
        }
    }

    bool allow_feedback_swap = false;
    if (accelerate && !tex0_fb_fetch && color_sampled && using_color_fb && !shadow_rendering &&
        framebuffer->ColorLevel() == 0u && framebuffer->color_id && color_overwrite_eligible &&
        regs.pipeline.num_vertices > 0u) {
        const Surface* pre_color_surf = &res_cache.GetSurface(framebuffer->color_id);
        if (!pre_color_surf->HasPendingClear() &&
            check_full_target_coverage(pre_color_surf, 0u)) {
            allow_feedback_swap = true;
        }
    }

    bool tex0_is_2d = false;
    u8 tex0_diag_kind = 0;
    bool feedback_swapped = false;
    SyncTextureUnits(framebuffer->color_id, shadow_rendering,
                     pipeline_cache.CurrentFSUsedTexMask(), tex0_is_2d, tex0_diag_kind,
                     allow_feedback_swap, &feedback_swapped);
    const VideoCore::SurfaceId feedback_swap_id =
        feedback_swapped ? framebuffer->color_id : VideoCore::SurfaceId{};
    bool drew = false;
    struct FeedbackSwapRollback {
        RasterizerCache& cache;
        VideoCore::SurfaceId id;
        bool& drew_ref;
        ~FeedbackSwapRollback() {
            if (id && !drew_ref) {
                cache.GetSurface(id).UndoSwapFeedbackCopy();
            }
        }
    } feedback_swap_guard{res_cache, feedback_swap_id, drew};
    if (user_config.use_custom_normal != 0) {
        pipeline_cache.UseFragmentShader(regs, user_config, fs_overrides, metal_fs_flags);
    }
    // Resolve live Surface* strictly AFTER SyncTextureUnits() so SlotVector::Reserve() during
    // texture cache insertions can never leave dangling color_surf / depth_surf pointers!
    Surface* color_surf =
        framebuffer->color_id ? &res_cache.GetSurface(framebuffer->color_id) : nullptr;
    Surface* depth_surf =
        framebuffer->depth_id ? &res_cache.GetSurface(framebuffer->depth_id) : nullptr;
    // Refresh framebuffer if SyncTextureUnits upgraded a surface's backing handle (view_generation)
    if ((color_surf && color_surf->view_generation != framebuffer->color_generation) ||
        (depth_surf && depth_surf->view_generation != framebuffer->depth_generation)) {
        framebuffer = res_cache.RefreshFramebuffer(*framebuffer);
        if (framebuffer) {
            fb_helper.SetFramebuffer(framebuffer);
        }
        if (!framebuffer || !framebuffer->IsValid()) {
            vertex_batch.clear();
            return true;
        }
        color_surf =
            framebuffer->color_id ? &res_cache.GetSurface(framebuffer->color_id) : nullptr;
        depth_surf =
            framebuffer->depth_id ? &res_cache.GetSurface(framebuffer->depth_id) : nullptr;
    }

    PassLoadOverrides load_overrides{};
    bool subrect_pinned_discard = false;
    bool subrect_clean_overwrite = false;
    if (!shadow_rendering && (color_surf || depth_surf)) {
        const auto& ds = pipeline_info.state.depth_stencil;
        using CF = Pica::FramebufferRegs::CompareFunc;
        using SA = Pica::FramebufferRegs::StencilAction;
        const bool depth_always = (!ds.depth_test_enable || ds.depth_compare_op == CF::Always);
        const bool stencil_always =
            (!ds.stencil_test_enable || ds.stencil_compare_op == CF::Always);
        load_overrides.depth_overwrite_only =
            (depth_surf != nullptr && ds.depth_write_enable && depth_always && stencil_always);
        const bool can_fuse_color = color_surf && color_overwrite_eligible;
        const bool can_fuse_depth =
            depth_surf && ds.depth_write_enable && depth_always && stencil_always;
        const bool can_discard_color =
            can_fuse_color && !color_surf->HasPendingClear() &&
            !pipeline_cache.CurrentFSUsesFramebufferFetch();
        const bool can_discard_depth = can_fuse_depth && !depth_surf->HasPendingClear();
        const bool can_discard_stencil =
            can_fuse_depth && depth_surf->pixel_format == VideoCore::PixelFormat::D24S8 &&
            ds.stencil_test_enable && ds.stencil_compare_op == CF::Always &&
            (ds.stencil_pass_op == SA::Replace || ds.stencil_pass_op == SA::Zero) &&
            pipeline_info.dynamic_info.stencil_write_mask == 0xFFu;

        const bool pure_clear_candidate =
            accelerate && !feedback_swapped && !color_sampled && !depth_sampled &&
            pipeline_cache.CurrentFSUsedTexMask() == 0u &&
            !pipeline_cache.CurrentFSUsesFramebufferFetch() &&
            !Pica::Shader::FramebufferConfig::IsCustomDepthMap(regs) &&
            regs.texturing.fog_mode == Pica::TexturingRegs::FogMode::None &&
            (pipeline_cache.CurrentFSDiagBits() & PicaFsDiagBit::ProcTex) == 0u &&
            (write_color_fb || write_depth_fb || write_stencil_fb);

        if (can_discard_color || can_discard_depth || pure_clear_candidate) {
            const u32 color_lvl = framebuffer->ColorLevel();
            const u32 depth_lvl = framebuffer->DepthLevel();
            const bool color_tex_pending =
                color_surf && color_surf->Texture() != renderpass_cache.ActiveColorTexture();
            const bool depth_tex_pending =
                depth_surf && depth_surf->Texture() != renderpass_cache.ActiveDepthTexture();
            const bool starting_new_pass =
                !renderpass_cache.IsRendering() || renderpass_cache.IsShadowPass() ||
                (color_surf && (color_tex_pending || color_lvl != renderpass_cache.ActiveColorLevel())) ||
                (depth_surf && (depth_tex_pending || depth_lvl != renderpass_cache.ActiveDepthLevel())) ||
                (color_surf && color_surf->HasPendingClear()) ||
                (depth_surf && depth_surf->HasPendingClear());
            if (starting_new_pass || pure_clear_candidate) {
                std::optional<bool> cached_cov;
                FullscreenClearInfo cached_clear_info{};
                u32 cached_w = 0u;
                u32 cached_h = 0u;
                if (feedback_swapped && color_surf) {
                    cached_cov = true;
                    GetRequiredClearExtent(color_surf, 0u, cached_w, cached_h);
                }
                auto check_cov_cached = [&](const Surface* surf, u32 lvl) -> bool {
                    u32 rw = 0u;
                    u32 rh = 0u;
                    if (!GetRequiredClearExtent(surf, lvl, rw, rh)) {
                        return false;
                    }
                    if (cached_cov.has_value() && cached_w == rw && cached_h == rh) {
                        return *cached_cov;
                    }
                    FullscreenClearInfo info{};
                    const bool ok = check_full_target_coverage(
                        surf, lvl, pure_clear_candidate ? &info : nullptr);
                    cached_cov = ok;
                    cached_clear_info = info;
                    cached_w = rw;
                    cached_h = rh;
                    return ok;
                };
                if (starting_new_pass) {
                    if (can_discard_color && check_cov_cached(color_surf, color_lvl)) {
                        load_overrides.discard_color_load = true;
                    } else if (can_discard_color && color_surf &&
                               color_lvl == 0u && color_surf->levels == 1u &&
                               !color_surf->IsCustom() &&
                               color_surf->texture_type == VideoCore::TextureType::Texture2D &&
                               !color_surf->HasDeferredBlit() &&
                               !color_surf->HasPartialFallback() &&
                               accelerate &&
                               scissor_mode != Pica::RasterizerRegs::ScissorMode::Exclude &&
                               alpha_always_draw &&
                               regs.texturing.fog_mode != Pica::TexturingRegs::FogMode::Gas &&
                               pipeline_info.state.blending.rgb_blend_emulation == 0 &&
                               pipeline_info.state.blending.alpha_blend_emulation == 0 &&
                               scissor.left == 0u && scissor.bottom == 0u &&
                               scissor.right >= 240u * color_surf->res_scale &&
                               scissor.top >= 320u * color_surf->res_scale &&
                               scissor.right <= color_surf->GetScaledWidth() &&
                               scissor.top <= color_surf->GetScaledHeight() &&
                               EvaluateFullscreenQuadCoverage(
                                   is_indexed, scissor.right, scissor.top,
                                   pipeline_info.dynamic_info.depth_clamp)) {
                        if (color_surf->IsPinned()) {
                            load_overrides.discard_color_load = true;
                            subrect_pinned_discard = true;
                        } else {
                            subrect_clean_overwrite = true;
                        }
                    }
                    if (can_discard_depth && check_cov_cached(depth_surf, depth_lvl)) {
                        load_overrides.discard_depth_load = true;
                        if (can_discard_stencil) {
                            load_overrides.discard_stencil_load = true;
                        }
                    }
                }
                if (pure_clear_candidate) {
                    const bool color_ok =
                        !write_color_fb ||
                        (can_fuse_color && color_lvl == 0u && color_surf->levels == 1u &&
                         check_cov_cached(color_surf, 0u));
                    const bool depth_needed = write_depth_fb || write_stencil_fb;
                    const bool depth_ok =
                        !depth_needed ||
                        (can_fuse_depth && depth_lvl == 0u && depth_surf->levels == 1u &&
                         check_cov_cached(depth_surf, 0u) && cached_clear_info.uniform_z &&
                         (depth_surf->pixel_format != VideoCore::PixelFormat::D24S8 ||
                          can_discard_stencil));
                    std::array<f32, 4> clear_rgba{0.0f, 0.0f, 0.0f, 1.0f};
                    if (color_ok && depth_ok) {
                        bool tev_ok = true;
                        if (write_color_fb) {
                            const std::optional<std::array<f32, 4>> prim =
                                cached_clear_info.uniform_primary_color
                                    ? std::optional<std::array<f32, 4>>{cached_clear_info.primary_color}
                                    : std::nullopt;
                            tev_ok = EvaluateConstantTevColor(
                                regs, prim, pipeline_info.state.blending.logic_op,
                                clear_rgba);
                        }
                        if (tev_ok) {
                            if (write_color_fb && color_surf) {
                                color_surf->ClearDeferredBlit();
                                color_surf->ClearPartialFallback();
                                if (id<MTLTexture> ctex = color_surf->Texture();
                                    ctex && renderpass_cache.UsesTexture(ctex)) {
                                    renderpass_cache.EndRenderingAndFlushIfMajor();
                                }
                                if (color_surf->IsPinned()) {
                                    color_surf->RotateSlot();
                                }
                                VideoCore::ClearValue cv{};
                                cv.color = {clear_rgba[0], clear_rgba[1], clear_rgba[2],
                                            clear_rgba[3]};
                                if (color_surf->pixel_format == VideoCore::PixelFormat::RGB565 ||
                                    color_surf->pixel_format == VideoCore::PixelFormat::RGB8) {
                                    cv.color[3] = 1.0f;
                                }
                                u32 cw = 0u;
                                u32 ch = 0u;
                                if (!GetRequiredClearExtent(color_surf, 0u, cw, ch)) {
                                    cw = 0u;
                                    ch = 0u;
                                }
                                if (scissor.left == 0u && scissor.bottom == 0u &&
                                    scissor.right >= color_surf->GetScaledWidth() &&
                                    scissor.top >= color_surf->GetScaledHeight()) {
                                    color_surf->has_upper_pad_write = false;
                                }
                                color_surf->SetPendingClear(cv, cw, ch);
                                color_surf->NoteFullClearWrite();
                                color_surf->NoteRenderFrame(runtime.CurrentFrame());
                                color_surf->last_used_frame = runtime.CurrentFrame();
                            }
                            if (depth_needed && depth_surf) {
                                if (id<MTLTexture> dtex = depth_surf->Texture()) {
                                    runtime.DiscardDeferredDepthCopiesForDest(dtex);
                                    if (runtime.IsDeferredDepthCopySource(dtex)) {
                                        runtime.FlushDeferredDepthCopies();
                                    }
                                    if (renderpass_cache.UsesTexture(dtex)) {
                                        renderpass_cache.EndRenderingAndFlushIfMajor();
                                    }
                                }
                                depth_surf->ClearPreStagedDepth();
                                depth_surf->populated_by_copy = false;
                                VideoCore::ClearValue dv{};
                                dv.depth = cached_clear_info.z;
                                dv.stencil =
                                    (ds.stencil_pass_op == SA::Zero)
                                        ? u8{0}
                                        : static_cast<u8>(
                                              pipeline_info.dynamic_info.stencil_reference & 0xFFu);
                                u32 dw = 0u;
                                u32 dh = 0u;
                                if (!GetRequiredClearExtent(depth_surf, 0u, dw, dh)) {
                                    dw = 0u;
                                    dh = 0u;
                                }
                                if (scissor.left == 0u && scissor.bottom == 0u &&
                                    scissor.right >= depth_surf->GetScaledWidth() &&
                                    scissor.top >= depth_surf->GetScaledHeight()) {
                                    depth_surf->has_upper_pad_write = false;
                                }
                                depth_surf->SetPendingClear(dv, dw, dh);
                                if (depth_surf->pixel_format == VideoCore::PixelFormat::D24S8) {
                                    depth_surf->stencil_virtual = true;
                                    depth_surf->stencil_value = dv.stencil;
                                }
                                depth_surf->last_used_frame = runtime.CurrentFrame();
                            }
                            vertex_batch.clear();
                            return true;
                        }
                    }
                }
            }
        }
    }

    if (color_surf) {
        if (!shadow_rendering && color_surf->HasDeferredBlit() &&
            !color_surf->HasPendingClear()) {
            if (!async_shaders && load_overrides.discard_color_load) {
                color_surf->ClearDeferredBlit();
            } else {
                color_surf->MaterializeDeferredBlit();
            }
        }
        if (subrect_pinned_discard && color_surf->IsPinned()) {
            auto old_pin = color_surf->current_pin;
            color_surf->NoteFullClearWrite();
            color_surf->RotateSlot();
            color_surf->partial_fallback_pin = std::move(old_pin);
            color_surf->partial_valid_w = scissor.right;
            color_surf->partial_valid_h = scissor.top;
        } else {
            if (!shadow_rendering &&
                (color_surf->HasPendingClear() || load_overrides.discard_color_load)) {
                color_surf->ClearPartialFallback();
                color_surf->NoteFullClearWrite();
            } else if (!shadow_rendering && subrect_clean_overwrite) {
                color_surf->NoteFullClearWrite();
            } else {
                if (color_surf->HasPartialFallback() &&
                    !color_surf->PartialFallbackCoversRead(scissor.right, scissor.top)) {
                    color_surf->MaterializePartialFallback();
                }
                color_surf->NotePartialWrite();
            }
            if (color_surf->IsPinned()) {
                if (!shadow_rendering &&
                    (color_surf->HasPendingClear() || load_overrides.discard_color_load)) {
                    color_surf->RotateSlot();
                } else {
                    runtime.DetachAndCopyForPartialWrite(*color_surf);
                }
            }
        }
        if (color_surf->view_generation != framebuffer->color_generation) {
            framebuffer = res_cache.RefreshFramebuffer(*framebuffer);
            if (framebuffer) {
                fb_helper.SetFramebuffer(framebuffer);
            }
            if (!framebuffer || !framebuffer->IsValid()) {
                vertex_batch.clear();
                return true;
            }
            color_surf =
                framebuffer->color_id ? &res_cache.GetSurface(framebuffer->color_id) : nullptr;
            depth_surf =
                framebuffer->depth_id ? &res_cache.GetSurface(framebuffer->depth_id) : nullptr;
        }
    }
    SyncAndUploadLUTs();
    SyncAndUploadLUTsLF();
    UploadUniforms(accelerate);

    // Upload any software vertex batch or hardware index buffer BEFORE BeginRendering so a
    // ring-buffer wrap can NEVER call scheduler.Flush() and end the active encoder mid-draw!
    u32 sw_vertex_count = 0;
    u32 sw_vertex_offset = 0;
    u32 hw_index_count = 0;
    u32 hw_index_offset = 0;
    bool hw_use_indices = false;

    if (!accelerate) {
        sw_vertex_count = static_cast<u32>(vertex_batch.size());
        if (sw_vertex_count == 0) {
            return true;
        }
        const u64 vertex_size_u64 = static_cast<u64>(sw_vertex_count) * sizeof(HardwareVertex);
        if (vertex_size_u64 > STREAM_BUFFER_SIZE) {
            LOG_WARNING(Render,
                        "Metal: software vertex batch {} bytes exceeds StreamBuffer capacity",
                        vertex_size_u64);
            vertex_batch.clear();
            return true;
        }
        const u32 vertex_size = static_cast<u32>(vertex_size_u64);
        auto [buf, offset, _] = stream_buffer.Map(vertex_size, 16);
        if (!buf) {
            vertex_batch.clear();
            return true;
        }
        std::memcpy(buf, vertex_batch.data(), vertex_size);
        stream_buffer.Commit(vertex_size);
        sw_vertex_offset = offset;
    } else {
        const u32 num_vertices = regs.pipeline.num_vertices;
        if (num_vertices == 0) {
            vertex_batch.clear();
            return true;
        }
        const auto topo = regs.pipeline.triangle_topology.Value();
        const bool is_fan = (topo == TriangleTopology::Fan);
        if (is_indexed || is_fan) {
            if (is_fan && num_vertices < 3) {
                vertex_batch.clear();
                return true;
            }
            const u64 out_count_u64 = is_fan ? (static_cast<u64>(num_vertices - 2) * 3ULL)
                                             : static_cast<u64>(num_vertices);
            const u64 idx_bytes_u64 = out_count_u64 * sizeof(u16);
            if (idx_bytes_u64 == 0 || idx_bytes_u64 > INDEX_BUFFER_SIZE) {
                LOG_WARNING(Render, "Metal: index buffer {} bytes exceeds index StreamBuffer capacity",
                            idx_bytes_u64);
                vertex_batch.clear();
                return true;
            }
            const bool index_u8 = (regs.pipeline.index_array.format == 0);
            const PAddr idx_addr =
                is_indexed ? (regs.pipeline.vertex_attributes.GetPhysicalBaseAddress() +
                              regs.pipeline.index_array.offset)
                           : 0;
            const auto idx_span = is_indexed ? memory.GetPhysicalSpan(idx_addr) : std::span<u8>{};
            const u8* raw_idx = idx_span.data();
            const std::size_t raw_idx_size = idx_span.size();
            const u32 min_v = vertex_info.vs_input_index_min;
            const u32 max_rel =
                (vertex_info.vs_input_index_max >= min_v)
                    ? (vertex_info.vs_input_index_max - min_v)
                    : 0u;

            auto read_idx = [&](u32 i) -> u16 {
                if (!is_indexed) return static_cast<u16>(std::min<u32>(i, max_rel));
                if (!raw_idx) return 0;
                u32 v = 0;
                if (index_u8) {
                    if (static_cast<std::size_t>(i) >= raw_idx_size) return 0;
                    v = static_cast<u32>(raw_idx[i]);
                } else {
                    const std::size_t byte_off = static_cast<std::size_t>(i) * sizeof(u16);
                    if (byte_off + sizeof(u16) > raw_idx_size) return 0;
                    u16 raw_v = 0;
                    std::memcpy(&raw_v, raw_idx + byte_off, sizeof(u16));
                    v = static_cast<u32>(raw_v);
                }
                return static_cast<u16>(v >= min_v ? std::min<u32>(v - min_v, max_rel) : 0u);
            };

            const u32 out_count = static_cast<u32>(out_count_u64);
            const u32 idx_bytes = static_cast<u32>(idx_bytes_u64);
            auto [ptr, idx_offset, _] = index_buffer.Map(idx_bytes, 4);
            if (!ptr) {
                vertex_batch.clear();
                return true;
            }
            auto* dst = reinterpret_cast<u16*>(ptr);
            if (is_fan) {
                const u16 v0 = read_idx(0);
                for (u32 i = 1; i + 1 < num_vertices; ++i) {
                    dst[(i - 1) * 3 + 0] = v0;
                    dst[(i - 1) * 3 + 1] = read_idx(i);
                    dst[(i - 1) * 3 + 2] = read_idx(i + 1);
                }
            } else {
                for (u32 i = 0; i < num_vertices; ++i) {
                    dst[i] = read_idx(i);
                }
            }
            index_buffer.Commit(idx_bytes);
            hw_index_count = out_count;
            hw_index_offset = idx_offset;
            hw_use_indices = true;
        }
    }

    // Flush any deferred mid-pass D24S8 CopyTextures before a draw that writes depth/stencil into
    // an overlapping source patch, or binds its destination as a render target or sampled texture.
    if (runtime.HasPendingDeferredDepthCopy()) {
        bool need_flush = false;
        if (!shadow_rendering && depth_surf) {
            if (id<MTLTexture> depth_tex = depth_surf->Texture()) {
                if (runtime.IsDeferredDepthCopyDest(depth_tex)) {
                    need_flush = true;
                } else if (runtime.IsDeferredDepthCopySourceOverlapping(depth_tex, scissor)) {
                    const auto& ds_state = pipeline_info.state.depth_stencil;
                    using CF = Pica::FramebufferRegs::CompareFunc;
                    using SA = Pica::FramebufferRegs::StencilAction;
                    const bool depth_writes =
                        ds_state.depth_write_enable &&
                        (!ds_state.depth_test_enable || ds_state.depth_compare_op != CF::Never);
                    const bool stencil_ops_modify =
                        (ds_state.stencil_compare_op != CF::Always &&
                         ds_state.stencil_fail_op != SA::Keep) ||
                        (ds_state.stencil_compare_op != CF::Never &&
                         (((!ds_state.depth_test_enable ||
                            ds_state.depth_compare_op != CF::Never) &&
                           ds_state.stencil_pass_op != SA::Keep) ||
                          (ds_state.depth_test_enable &&
                           ds_state.depth_compare_op != CF::Always &&
                           ds_state.stencil_depth_fail_op != SA::Keep)));
                    const bool stencil_writes =
                        has_stencil && ds_state.stencil_test_enable &&
                        pipeline_info.dynamic_info.stencil_write_mask != 0 && stencil_ops_modify;
                    if (depth_writes || stencil_writes) {
                        need_flush = true;
                    }
                }
            }
        }
        if (!need_flush && !shadow_rendering && color_surf) {
            if (runtime.IsDeferredDepthCopyDest(color_surf->Texture())) {
                need_flush = true;
            }
        }
        if (!need_flush) {
            for (u32 slot = 0; slot <= TEXTURE_SLOT_NORMAL; ++slot) {
                if (bound_textures[slot] && runtime.IsDeferredDepthCopyDest(bound_textures[slot])) {
                    need_flush = true;
                    break;
                }
            }
        }
        if (need_flush) {
            runtime.FlushDeferredDepthCopies();
        }
    }

    // Virtual stencil & Series 13 pre-staged depth invalidation on depth/stencil writes
    StencilPlan stencil_plan{};
    if (depth_surf && !shadow_rendering) {
        if (write_depth_fb || write_stencil_fb) {
            depth_surf->ClearPreStagedDepth();
            depth_surf->populated_by_copy = false;
        }
        if (depth_surf->pixel_format == VideoCore::PixelFormat::D24S8) {
            using SA = Pica::FramebufferRegs::StencilAction;
            const auto& ds = pipeline_info.state.depth_stencil;
            const bool writes_stencil_ops =
                write_stencil_fb && (ds.stencil_fail_op != SA::Keep ||
                                     ds.stencil_pass_op != SA::Keep ||
                                     ds.stencil_depth_fail_op != SA::Keep);
            if (writes_stencil_ops) {
                depth_surf->stencil_write_frame = frame_counter;
            }
            const bool recent_stencil_write =
                depth_surf->stencil_write_frame != 0 &&
                (frame_counter - depth_surf->stencil_write_frame) <= 4;
            stencil_plan.virtual_plane = depth_surf->stencil_virtual;
            stencil_plan.value = depth_surf->stencil_value;
            stencil_plan.store =
                !depth_surf->stencil_virtual || writes_stencil_ops || recent_stencil_write;
            if (stencil_plan.virtual_plane && stencil_plan.store) {
                depth_surf->stencil_virtual = false;
            }
        }
    }

    // Keep the open TBDR pass's depth attachment bound untouched when a depthless draw targets
    // the exact same color framebuffer (even if the guest cleared/changed fb_depth_addr/fmt while
    // depth & stencil test/write are all OFF). Avoids splitting 2560x5120 passes mid-frame!
    bool keep_open_depth = false;
    if (can_keep_targets && !shadow_rendering && !using_depth_fb && !write_depth_fb &&
        !write_stencil_fb && pipeline_info.state.depth_stencil.depth_test_enable == 0 &&
        pipeline_info.state.depth_stencil.stencil_test_enable == 0 && color_surf != nullptr &&
        depth_surf == nullptr && renderpass_cache.IsRendering() &&
        !renderpass_cache.IsShadowPass() && kept_pass_gen == renderpass_cache.PassGeneration() &&
        kept_targets.has_depth && kept_depth_pixel_format != VideoCore::PixelFormat::Invalid &&
        kept_targets.SameColorTarget(cur_targets) && kept_targets.depth_addr != 0 &&
        kept_targets.depth_addr != fb_color_addr && !kept_depth_sampled &&
        !color_surf->HasPendingClear()) {
        id<MTLTexture> active_color = renderpass_cache.ActiveColorTexture();
        id<MTLTexture> active_depth = renderpass_cache.ActiveDepthTexture();
        const u32 sc_r = std::max(scissor.left, scissor.right);
        const u32 sc_t = std::max(scissor.bottom, scissor.top);
        if (active_color != nil && active_depth != nil &&
            color_surf->Texture() == active_color &&
            framebuffer->ColorLevel() == renderpass_cache.ActiveColorLevel() &&
            renderpass_cache.CurrentWidth() >= sc_r && renderpass_cache.CurrentHeight() >= sc_t) {
            bool active_depth_bound = false;
            for (u32 slot = 0; slot <= TEXTURE_SLOT_NORMAL; ++slot) {
                if (bound_textures[slot] == active_depth) {
                    active_depth_bound = true;
                    break;
                }
            }
            if (!active_depth_bound) {
                keep_open_depth = true;
                pipeline_info.state.attachments.depth = kept_depth_pixel_format;
            }
        }
    }

    std::array<id<MTLTexture>, 8> initial_reads{};
    u32 initial_read_count = 0;
    if (instance.IsMetal4Active()) {
        const u8 used_mask = pipeline_cache.CurrentFSUsedTexMask();
        for (u32 i = 0; i < 3; ++i) {
            if (i != 0 && (used_mask & static_cast<u8>(1u << i)) == 0) {
                continue;
            }
            if (bound_textures[i]) {
                initial_reads[initial_read_count++] = bound_textures[i];
            }
        }
        if ((used_mask & 0x01u) != 0) {
            for (u32 slot :
                 {TEXTURE_SLOT_TEX_CUBE, TEXTURE_SLOT_SHADOW_2D, TEXTURE_SLOT_SHADOW_CUBE}) {
                if (bound_textures[slot]) {
                    initial_reads[initial_read_count++] = bound_textures[slot];
                }
            }
        }
        if (user_config.use_custom_normal != 0 && bound_textures[TEXTURE_SLOT_NORMAL]) {
            initial_reads[initial_read_count++] = bound_textures[TEXTURE_SLOT_NORMAL];
        }
    }

    renderpass_cache.BeginRendering(framebuffer, color_surf, depth_surf, scissor, shadow_rendering,
                                    stencil_plan, keep_open_depth, load_overrides,
                                    initial_reads.data(), initial_read_count);
    if (keep_open_depth && renderpass_cache.PassGeneration() != kept_pass_gen) {
        keep_open_depth = false;
        pipeline_info.state.attachments.depth = framebuffer->Format(SurfaceType::Depth);
    }
    const bool is_m4 = instance.IsMetal4Active();
    id<MTLRenderCommandEncoder> enc = is_m4 ? nil : renderpass_cache.ActiveEncoder();
    id enc4_obj = is_m4 ? renderpass_cache.ActiveEncoder4() : nil;
    if (!enc && !enc4_obj) {
        vertex_batch.clear();
        return true;
    }

    if (!shadow_rendering) {
        if (keep_open_depth) {
            kept_pass_gen = renderpass_cache.PassGeneration();
            last_pass_targets = kept_targets;
        } else {
            kept_targets = PassTargets{
                .color_addr = fb_color_addr,
                .depth_addr = fb_depth_addr,
                .fb_w = cur_targets.fb_w,
                .fb_h = cur_targets.fb_h,
                .color_fmt = cur_targets.color_fmt,
                .depth_fmt = cur_targets.depth_fmt,
                .has_color = color_surf != nullptr,
                .has_depth = depth_surf != nullptr,
            };
            kept_depth_pixel_format =
                depth_surf ? framebuffer->Format(SurfaceType::Depth) : VideoCore::PixelFormat::Invalid;
            kept_pass_gen = renderpass_cache.PassGeneration();
            last_pass_targets = kept_targets;
        }
        if (!keep_open_depth && !proactive_depth && color_surf != nullptr &&
            depth_surf != nullptr && fb_color_addr != 0 && fb_depth_addr != 0 &&
            fb_depth_addr != fb_color_addr) {
            bool found = false;
            for (std::size_t i = 0; i < cz_target_count; ++i) {
                if (cz_target_history[i].SameFramebuffer(kept_targets)) {
                    found = true;
                    break;
                }
            }
            if (!found) {
                if (cz_target_count < MaxCZTargets) {
                    cz_target_history[cz_target_count++] = kept_targets;
                } else {
                    cz_target_history[cz_target_cursor] = kept_targets;
                    cz_target_cursor = (cz_target_cursor + 1u) % MaxCZTargets;
                }
            }
        }
    }

    const auto vp = fb_helper.Viewport();
    pipeline_info.dynamic_info.viewport = Common::Rectangle<s32>{
        vp.x,
        vp.y,
        vp.x + vp.width,
        vp.y + vp.height,
    };
    pipeline_info.dynamic_info.scissor = scissor;
    pipeline_info.dynamic_info.depth_clamp =
        !shadow_rendering && Pica::Shader::FramebufferConfig::IsCustomDepthMap(regs);

    bool is_display_fb = false;
    if (!shadow_rendering && color_surf) {
        const u32 cw = color_surf->width;
        const u32 ch = color_surf->height;
        const auto match_fb = [](u32 short_side, u32 long_side) noexcept {
            return (short_side == 240u || short_side == 256u) &&
                   (long_side == 320u || long_side == 336u || long_side == 400u ||
                    long_side == 416u || long_side == 480u || long_side == 512u ||
                    long_side == 800u || long_side == 832u);
        };
        is_display_fb = match_fb(cw, ch) || match_fb(ch, cw);
    }
    const bool recurring_rt =
        !shadow_rendering && color_surf != nullptr && color_surf->render_frame_count >= 2u;

    const auto& ds_state = pipeline_info.state.depth_stencil;
    const auto& bl = pipeline_info.state.blending;
    const bool is_depth_only_clear =
        !shadow_rendering && depth_surf != nullptr && ds_state.depth_test_enable &&
        ds_state.depth_write_enable &&
        ds_state.depth_compare_op == Pica::FramebufferRegs::CompareFunc::Always &&
        bl.color_write_mask == 0u;

    bool succeeded = true;
    if (accelerate) {
        const u32 num_vertices = regs.pipeline.num_vertices;
        const bool wait_built =
            !async_shaders || tex0_fb_fetch || subrect_pinned_discard ||
            (num_vertices <= 6u && ((!is_display_fb && !recurring_rt) || is_depth_only_clear));
        if (pipeline_cache.BindPipeline(pipeline_info, wait_built, tex0_is_2d,
                                        fallback_alpha_test)) {
            BindDrawResources(true);
            const u32 binding_count = pipeline_info.state.vertex_layout.binding_count;
            const MTLPrimitiveType mtl_topo =
                PicaToMTL::PrimitiveTopology(regs.pipeline.triangle_topology.Value());
            id<MTLBuffer> sbuf = stream_buffer.Handle();
            id<MTLBuffer> ibuf = hw_use_indices ? index_buffer.Handle() : nil;
            if (is_m4) {
#if RB_HAS_METAL4_SDK
                if (@available(iOS 26.0, *)) {
                    id<MTL4RenderCommandEncoder> enc4 = (id<MTL4RenderCommandEncoder>)enc4_obj;
                    id<MTL4ArgumentTable> vs_tbl = (id<MTL4ArgumentTable>)scheduler.VsArgTable();
                    const u64 s_gpu = sbuf.gpuAddress;
                    for (u32 i = 0; i < binding_count; ++i) {
                        [vs_tbl setAddress:(s_gpu + binding_offsets[i])
                                   atIndex:(VERTEX_BUFFER_BASE_SLOT + i)];
                    }
                    if (hw_use_indices && ibuf) {
                        [enc4 drawIndexedPrimitives:mtl_topo
                                         indexCount:hw_index_count
                                          indexType:MTLIndexTypeUInt16
                                        indexBuffer:(ibuf.gpuAddress + hw_index_offset)
                                  indexBufferLength:(static_cast<NSUInteger>(hw_index_count) *
                                                     sizeof(u16))
                                      instanceCount:1];
                    } else if (!hw_use_indices) {
                        [enc4 drawPrimitives:mtl_topo
                                 vertexStart:0
                                 vertexCount:num_vertices
                               instanceCount:1];
                    }
                }
#endif
            } else {
                for (u32 i = 0; i < binding_count; ++i) {
                    [enc setVertexBuffer:sbuf
                                  offset:binding_offsets[i]
                                 atIndex:VERTEX_BUFFER_BASE_SLOT + i];
                }
                if (hw_use_indices && ibuf) {
                    [enc drawIndexedPrimitives:mtl_topo
                                    indexCount:hw_index_count
                                     indexType:MTLIndexTypeUInt16
                                   indexBuffer:ibuf
                             indexBufferOffset:hw_index_offset];
                } else if (!hw_use_indices) {
                    [enc drawPrimitives:mtl_topo vertexStart:0 vertexCount:num_vertices];
                }
            }
            renderpass_cache.NoteDrawCall();
            drew = true;
        }
    } else {
        const bool wait_built =
            !async_shaders ||
            (sw_vertex_count <= 6u && ((!is_display_fb && !recurring_rt) || is_depth_only_clear));
        if (pipeline_cache.BindPipeline(pipeline_info, wait_built, tex0_is_2d,
                                        fallback_alpha_test)) {
            BindDrawResources(false);
            id<MTLBuffer> sbuf = stream_buffer.Handle();
            if (is_m4) {
#if RB_HAS_METAL4_SDK
                if (@available(iOS 26.0, *)) {
                    id<MTL4RenderCommandEncoder> enc4 = (id<MTL4RenderCommandEncoder>)enc4_obj;
                    id<MTL4ArgumentTable> vs_tbl = (id<MTL4ArgumentTable>)scheduler.VsArgTable();
                    [vs_tbl setAddress:(sbuf.gpuAddress + sw_vertex_offset)
                               atIndex:VERTEX_BUFFER_BASE_SLOT];
                    [enc4 drawPrimitives:MTLPrimitiveTypeTriangle
                             vertexStart:0
                             vertexCount:sw_vertex_count
                           instanceCount:1];
                }
#endif
            } else {
                [enc setVertexBuffer:sbuf
                              offset:sw_vertex_offset
                             atIndex:VERTEX_BUFFER_BASE_SLOT];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle
                        vertexStart:0
                        vertexCount:sw_vertex_count];
            }
            renderpass_cache.NoteDrawCall();
            drew = true;
        }
    }

    if (drew) {
        if (color_surf && write_color_fb) {
            if (!shadow_rendering && framebuffer->ColorLevel() == 0) {
                color_surf->MarkCopyViewDirtyRect(scissor);
            } else {
                color_surf->MarkCopyViewDirty();
            }
            color_surf->NoteWriteRect(scissor.top, true);
            color_surf->NoteRenderFrame(runtime.CurrentFrame());
        }
        if (depth_surf && (write_depth_fb || write_stencil_fb)) {
            depth_surf->MarkCopyViewDirty();
            depth_surf->NoteWriteRect(scissor.top, true);
        }
        auto& metrics = instance.Metrics();
        metrics.draw_calls.fetch_add(1, std::memory_order_relaxed);
        if (tex0_diag_kind == 1u) {
            metrics.RecordPicaStat(PicaDiagStat::TexCube);
        } else if (tex0_diag_kind == 2u) {
            metrics.RecordPicaStat(PicaDiagStat::Shadow2D);
        } else if (tex0_diag_kind == 3u) {
            metrics.RecordPicaStat(PicaDiagStat::ShadowCube);
        }
        if (shadow_rendering) {
            metrics.RecordPicaStat(PicaDiagStat::ShadowWr);
        } else {
            using CFmt = Pica::FramebufferRegs::ColorFormat;
            if (using_color_fb && write_color_fb) {
                const auto fb_cfmt = cur_targets.color_fmt;
                const u32 cf_idx = static_cast<u32>(fb_cfmt);
                if (cf_idx < 32u) {
                    LiveMetrics::RecordPicaBit(metrics.pica_rt_fmt_mask, 1u << cf_idx);
                }
                if (fb_cfmt == CFmt::RGB8) {
                    metrics.RecordPicaStat(PicaDiagStat::RtRgb8);
                } else if (fb_cfmt == CFmt::RGB565 || fb_cfmt == CFmt::RGB5A1 ||
                           fb_cfmt == CFmt::RGBA4) {
                    metrics.RecordPicaStat(PicaDiagStat::Rt16b);
                }
            }
            if (bl.rgb_blend_emulation != 0 || bl.alpha_blend_emulation != 0) {
                metrics.RecordPicaStat(PicaDiagStat::MinMaxFb);
            } else if (bl.blend_enable != 0) {
                using Eq = Pica::FramebufferRegs::BlendEquation;
                const u32 cm = bl.color_write_mask;
                const auto rgb_eq = bl.color_blend_eq.Value();
                const auto a_eq = bl.alpha_blend_eq.Value();
                if (((cm & 0x7u) != 0u && (rgb_eq == Eq::Min || rgb_eq == Eq::Max)) ||
                    ((cm & 0x8u) != 0u && (a_eq == Eq::Min || a_eq == Eq::Max))) {
                    metrics.RecordPicaStat(PicaDiagStat::MinMaxHw);
                }
            } else if (write_color_fb &&
                       bl.logic_op != Pica::FramebufferRegs::LogicOp::Copy) {
                metrics.RecordPicaStat(PicaDiagStat::LogicOp);
                const u32 lop_idx = static_cast<u32>(bl.logic_op);
                if (lop_idx < 32u) {
                    LiveMetrics::RecordPicaBit(metrics.pica_logic_op_mask, 1u << lop_idx);
                }
            }
            const u32 full_mask =
                (cur_targets.color_fmt == CFmt::RGB565 || cur_targets.color_fmt == CFmt::RGB8)
                    ? 0x7u
                    : 0xFu;
            if (write_color_fb && bl.color_write_mask != full_mask) {
                metrics.RecordPicaStat(PicaDiagStat::PartialMask);
            }
            if (pipeline_info.dynamic_info.depth_clamp) {
                metrics.RecordPicaStat(PicaDiagStat::DepthMap);
            }
        }
        const u16 fs_diag = pipeline_cache.CurrentFSDiagBits();
        if (fs_diag != 0u) {
            if ((fs_diag & PicaFsDiagBit::ProcTex) != 0u) {
                metrics.RecordPicaStat(PicaDiagStat::ProcTex);
            }
            if ((fs_diag & PicaFsDiagBit::Fog) != 0u) {
                metrics.RecordPicaStat(PicaDiagStat::Fog);
            }
            if ((fs_diag & PicaFsDiagBit::Gas) != 0u) {
                metrics.RecordPicaStat(PicaDiagStat::Gas);
            }
            if ((fs_diag & PicaFsDiagBit::WBuf) != 0u) {
                metrics.RecordPicaStat(PicaDiagStat::WBuf);
            }
            if ((fs_diag & PicaFsDiagBit::TevPrevRgbToA) != 0u) {
                metrics.RecordPicaStat(PicaDiagStat::TevPrevRgbToA);
            }
            if ((fs_diag & PicaFsDiagBit::TwoSidedLit) != 0u) {
                metrics.RecordPicaStat(PicaDiagStat::TwoSidedLit);
            }
        }
    }

    vertex_batch.clear();
    return succeeded;
}

bool RasterizerMetal::AccelerateDrawBatch(bool is_indexed) {
    if (regs.pipeline.use_gs != PipelineRegs::UseGS::No) {
        return false;
    }

    // Flush any GPU-written guest index buffer BEFORE AnalyzeVertexArray reads it so
    // vs_input_index_min/max reflect up-to-date indices and Draw() never calls FlushRegion while
    // holding a Framebuffer pointer!
    if (is_indexed) {
        const u32 num_vertices = regs.pipeline.num_vertices;
        const bool index_u8 = (regs.pipeline.index_array.format == 0);
        const PAddr idx_addr =
            regs.pipeline.vertex_attributes.GetPhysicalBaseAddress() +
            regs.pipeline.index_array.offset;
        if (idx_addr != 0 && num_vertices > 0) {
            res_cache.FlushRegion(idx_addr, num_vertices * (index_u8 ? 1u : 2u));
        }
    }

    pipeline_info.state.rasterization.topology.Assign(regs.pipeline.triangle_topology);
    vertex_info = AnalyzeVertexArray(is_indexed, instance.GetMinVertexStrideAlignment());
    if (vertex_info.Invalid()) {
        return true;
    }

    if (!SetupVertexArray()) {
        return false;
    }
    if (!SetupVertexShader()) {
        return false;
    }

    return Draw(true, is_indexed);
}

void RasterizerMetal::DrawTriangles() {
    if (vertex_batch.empty()) return;

    pipeline_info.state.rasterization.topology.Assign(TriangleTopology::List);
    pipeline_info.state.vertex_layout = software_layout;
    pipeline_cache.UseTrivialVertexShader();
    Draw(false, false);
}

void RasterizerMetal::FinalizeObservedFbfChain() {
    if (fbf_obs.count < 2u) {
        fbf_obs.Reset();
        return;
    }
    const bool is_m4 = instance.IsMetal4Active();
    const u32 key_d_fmt =
        is_m4 ? static_cast<u32>(MTLPixelFormatInvalid) : fbf_obs.depth_fmt;
    const u32 key_s_fmt =
        is_m4 ? static_cast<u32>(MTLPixelFormatInvalid) : fbf_obs.stencil_fmt;
    const u64 head_sig =
        fbf_obs.hashes[0] ^ (static_cast<u64>(fbf_obs.color_fmt) << 32) ^
        (static_cast<u64>(key_d_fmt) << 16) ^ static_cast<u64>(key_s_fmt) ^
        (static_cast<u64>(fbf_obs.sample_count) << 48);

    std::size_t slot = fbf_known_count;
    for (std::size_t i = 0u; i < fbf_known_count; ++i) {
        if (fbf_known_chains[i].head_sig == head_sig) {
            bool same_chain = (fbf_known_chains[i].expected_count == fbf_obs.count);
            for (u32 k = 0u; same_chain && k < fbf_obs.count; ++k) {
                if (fbf_known_chains[i].link_hashes[k] != fbf_obs.hashes[k]) {
                    same_chain = false;
                }
            }
            if (same_chain) {
                fbf_known_chains[i].mismatch_streak = 0u;
                fbf_known_chains[i].reobserve_once = false;
                fbf_obs.Reset();
                return;
            }
            slot = i;
            break;
        }
    }
    if (slot >= kMaxKnownFbfChains) {
        fbf_obs.Reset();
        return;
    }

    std::vector<Pica::Shader::FSConfig> cfg_vec;
    cfg_vec.reserve(fbf_obs.count);
    for (u32 i = 0u; i < fbf_obs.count; ++i) {
        if (!fbf_obs.cfgs[i].has_value()) {
            fbf_obs.Reset();
            return;
        }
        cfg_vec.push_back(*fbf_obs.cfgs[i]);
    }

    FbfKnownChain kc{};
    kc.head_sig = head_sig;
    kc.expected_count = fbf_obs.count;
    kc.link_hashes = fbf_obs.hashes;
    bool all_queued = true;
    for (u32 len = 1u; len <= fbf_obs.count; ++len) {
        const u64 key = pipeline_cache.PrecompileFusedFbfPost(
            cfg_vec.data(), len, fbf_obs.hashes.data(), fbf_obs.color_fmt, fbf_obs.depth_fmt,
            fbf_obs.stencil_fmt, fbf_obs.sample_count);
        if (key == 0u) {
            all_queued = false;
            break;
        }
        kc.prefix_keys[len - 1u] = key;
    }
    if (all_queued) {
        fbf_known_chains[slot] = kc;
        if (slot == fbf_known_count) {
            ++fbf_known_count;
        }
    }
    fbf_obs.Reset();
}

void RasterizerMetal::ResetFbfPostState() noexcept {
    fbf_pending.Reset();
    fbf_obs.Reset();
    fbf_known_count = 0u;
}

void RasterizerMetal::FlushFbfPostChain() {
    if (fbf_pending.count == 0u) {
        return;
    }
    const FbfPendingChain pending = fbf_pending;
    fbf_pending.Reset();

    if (pending.known_index < fbf_known_count) {
        auto& kc = fbf_known_chains[pending.known_index];
        if (pending.count < pending.expected_count) {
            if (++kc.mismatch_streak >= 2u) {
                kc.reobserve_once = true;
                kc.mismatch_streak = 0u;
            }
        } else {
            kc.mismatch_streak = 0u;
        }
    }

    const u64 pso_key = pending.prefix_keys[pending.count - 1u];
    if (pso_key == 0u) {
        return;
    }

    auto [u_ptr, u_off, invalidated] =
        uniform_buffer.Map(sizeof(MetalFusedFbfPostUniforms), uniform_buffer_alignment);
    if (!u_ptr) {
        return;
    }
    if (invalidated) {
        vs_data_uploaded = false;
        fs_data_uploaded = false;
        vs_pica_uploaded = false;
    }
    std::memcpy(u_ptr, &pending.uniforms, sizeof(MetalFusedFbfPostUniforms));
    uniform_buffer.Commit(sizeof(MetalFusedFbfPostUniforms));

    Surface* color_surf =
        pending.color_id ? &res_cache.GetSurface(pending.color_id) : nullptr;
    Surface* depth_surf =
        pending.depth_id ? &res_cache.GetSurface(pending.depth_id) : nullptr;
    if (!color_surf) {
        return;
    }

    if (runtime.HasPendingDeferredDepthCopy()) {
        if (runtime.IsDeferredDepthCopyDest(color_surf->Texture()) ||
            (depth_surf && runtime.IsDeferredDepthCopyDest(depth_surf->Texture()))) {
            runtime.FlushDeferredDepthCopies();
        }
    }

    if (color_surf->HasDeferredBlit() && !color_surf->HasPendingClear()) {
        color_surf->MaterializeDeferredBlit();
    }
    if (color_surf->HasPartialFallback() &&
        !color_surf->PartialFallbackCoversRead(pending.scissor.right, pending.scissor.top)) {
        color_surf->MaterializePartialFallback();
    }
    color_surf->NotePartialWrite();
    if (color_surf->IsPinned()) {
        runtime.DetachAndCopyForPartialWrite(*color_surf);
    }

    StencilPlan stencil_plan{};
    if (depth_surf && depth_surf->pixel_format == VideoCore::PixelFormat::D24S8) {
        const bool recent_stencil_write =
            depth_surf->stencil_write_frame != 0u &&
            (frame_counter - depth_surf->stencil_write_frame) <= 4u;
        stencil_plan.virtual_plane = depth_surf->stencil_virtual;
        stencil_plan.value = depth_surf->stencil_value;
        stencil_plan.store = !depth_surf->stencil_virtual || recent_stencil_write;
        if (stencil_plan.virtual_plane && stencil_plan.store) {
            depth_surf->stencil_virtual = false;
        }
    }

    Framebuffer fb{runtime, pending.fb_params, color_surf, depth_surf};
    renderpass_cache.BeginRendering(&fb, color_surf, depth_surf, pending.scissor, false,
                                    stencil_plan, false, PassLoadOverrides{}, nullptr, 0u);

    const bool is_m4 = instance.IsMetal4Active();
    id<MTLRenderCommandEncoder> enc = is_m4 ? nil : renderpass_cache.ActiveEncoder();
    id enc4_obj = is_m4 ? renderpass_cache.ActiveEncoder4() : nil;
    if (!enc && !enc4_obj) {
        return;
    }

    if (!pipeline_cache.BindFusedFbfPostPipeline(pso_key, pending.scissor)) {
        return;
    }

    id<MTLBuffer> ubuf = uniform_buffer.Handle();
    if (!ubuf) {
        return;
    }

    if (is_m4) {
#if RB_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            id<MTL4RenderCommandEncoder> enc4 = (id<MTL4RenderCommandEncoder>)enc4_obj;
            id<MTL4ArgumentTable> fs_tbl = (id<MTL4ArgumentTable>)scheduler.FsArgTable();
            if (!fs_tbl) {
                return;
            }
            [fs_tbl setAddress:(ubuf.gpuAddress + u_off) atIndex:BUFFER_SLOT_FS_DATA];
            [enc4 drawPrimitives:MTLPrimitiveTypeTriangle
                     vertexStart:0
                     vertexCount:3
                   instanceCount:1];
        }
#endif
    } else {
        [enc setFragmentBuffer:ubuf offset:u_off atIndex:BUFFER_SLOT_FS_DATA];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    }

    last_bind_encoder = nil;
    bound_fs_data_off = 0xFFFFFFFFu;
    renderpass_cache.NoteDrawCall();

    if (pending.color_level == 0u) {
        color_surf->MarkCopyViewDirtyRect(pending.scissor);
    } else {
        color_surf->MarkCopyViewDirty();
    }
    color_surf->NoteWriteRect(pending.scissor.top, true);
    color_surf->NoteRenderFrame(runtime.CurrentFrame());
    instance.Metrics().draw_calls.fetch_add(1, std::memory_order_relaxed);

    kept_targets = PassTargets{
        .color_addr = pending.targets.color_addr,
        .depth_addr = pending.targets.depth_addr,
        .fb_w = pending.targets.fb_w,
        .fb_h = pending.targets.fb_h,
        .color_fmt = pending.targets.color_fmt,
        .depth_fmt = pending.targets.depth_fmt,
        .has_color = true,
        .has_depth = depth_surf != nullptr,
    };
    kept_depth_pixel_format =
        depth_surf ? fb.Format(VideoCore::SurfaceType::Depth) : VideoCore::PixelFormat::Invalid;
    kept_pass_gen = renderpass_cache.PassGeneration();
    last_pass_targets = kept_targets;
}

void RasterizerMetal::FlushAll() {
    FlushFbfPostChain();
    FinalizeObservedFbfChain();
    res_cache.FlushAll();
}

void RasterizerMetal::FlushRegion(PAddr addr, u32 size) {
    FlushFbfPostChain();
    FinalizeObservedFbfChain();
    res_cache.FlushRegion(addr, size);
}

void RasterizerMetal::InvalidateRegion(PAddr addr, u32 size) {
    FlushFbfPostChain();
    FinalizeObservedFbfChain();
    res_cache.InvalidateRegion(addr, size);
}

void RasterizerMetal::FlushAndInvalidateRegion(PAddr addr, u32 size) {
    FlushFbfPostChain();
    FinalizeObservedFbfChain();
    res_cache.FlushRegion(addr, size);
    res_cache.InvalidateRegion(addr, size);
}

void RasterizerMetal::ResetBoundTexturesToNull() {
    Surface& null_2d = res_cache.GetSurface(VideoCore::NULL_SURFACE_ID);
    Surface& null_cube = res_cache.GetSurface(VideoCore::NULL_SURFACE_CUBE_ID);
    Sampler& null_smp = res_cache.GetSampler(VideoCore::NULL_SAMPLER_ID);
    bound_textures[TEXTURE_SLOT_SHADOW_2D] = null_2d.StorageView();
    bound_textures[TEXTURE_SLOT_SHADOW_CUBE] = null_cube.StorageView();
    bound_textures[TEXTURE_SLOT_TEX0] = null_2d.SampleView();
    bound_textures[TEXTURE_SLOT_TEX1] = null_2d.SampleView();
    bound_textures[TEXTURE_SLOT_TEX2] = null_2d.SampleView();
    bound_textures[TEXTURE_SLOT_TEX_CUBE] = null_cube.SampleView();
    bound_textures[TEXTURE_SLOT_NORMAL] = null_2d.SampleView();
    bound_samplers.fill(null_smp.Handle());
    bound_enc_textures.fill(nil);
    bound_enc_samplers.fill(nil);
}

void RasterizerMetal::ClearAll(bool flush) {
    FlushFbfPostChain();
    ResetFbfPostState();
    res_cache.ClearAll(flush);
    runtime.ClearPipelinedD24S8Probes();
    ResetBoundTexturesToNull();
}

bool RasterizerMetal::AccelerateDisplayTransfer(const Pica::DisplayTransferConfig& config) {
    FlushFbfPostChain();
    FinalizeObservedFbfChain();
    return res_cache.AccelerateDisplayTransfer(config);
}

bool RasterizerMetal::AccelerateTextureCopy(const Pica::DisplayTransferConfig& config) {
    FlushFbfPostChain();
    FinalizeObservedFbfChain();
    return res_cache.AccelerateTextureCopy(config);
}

bool RasterizerMetal::AccelerateFill(const Pica::MemoryFillConfig& config) {
    FlushFbfPostChain();
    FinalizeObservedFbfChain();
    return res_cache.AccelerateFill(config);
}

bool RasterizerMetal::AccelerateDisplay(const Pica::FramebufferConfig& config,
                                        PAddr framebuffer_addr, u32 pixel_stride,
                                        ScreenInfo& screen_info) {
    FlushFbfPostChain();
    FinalizeObservedFbfChain();
    if (framebuffer_addr == 0) return false;

    VideoCore::SurfaceParams src_params;
    src_params.addr = framebuffer_addr;
    src_params.width = std::min(config.width.Value(), pixel_stride);
    src_params.height = config.height;
    src_params.stride = pixel_stride;
    src_params.is_tiled = false;
    src_params.pixel_format = VideoCore::PixelFormatFromGPUPixelFormat(config.color_format);
    src_params.UpdateParams();

    const auto [src_id, src_rect] =
        res_cache.GetSurfaceSubRect(src_params, VideoCore::ScaleMatch::Ignore, true);
    if (!src_id) {
        return false;
    }

    Surface& src = res_cache.GetSurface(src_id);
    src.last_used_frame = runtime.CurrentFrame();
    if (src.HasDeferredBlit()) {
        if (Settings::values.render_3d.GetValue() == Settings::StereoRenderOption::Off) {
            const auto& db = src.deferred_blit;
            if (db.pin && db.pin->texture) {
                const u32 u_left = (db.src_rect.left <= db.src_rect.right)
                                       ? (db.src_rect.left + src_rect.left)
                                       : (db.src_rect.left - src_rect.left);
                const u32 u_right = (db.src_rect.left <= db.src_rect.right)
                                        ? (db.src_rect.left + src_rect.right)
                                        : (db.src_rect.left - src_rect.right);
                const u32 v_bottom = (db.src_rect.bottom <= db.src_rect.top)
                                         ? (db.src_rect.bottom + src_rect.bottom)
                                         : (db.src_rect.bottom - src_rect.bottom);
                const u32 v_top = (db.src_rect.bottom <= db.src_rect.top)
                                      ? (db.src_rect.bottom + src_rect.top)
                                      : (db.src_rect.bottom - src_rect.top);
                const f32 pw = static_cast<f32>(std::max<u32>(1u, db.pin->width));
                const f32 ph = static_cast<f32>(std::max<u32>(1u, db.pin->height));
                screen_info.texcoords = Common::Rectangle<f32>{
                    static_cast<f32>(v_bottom) / ph,
                    static_cast<f32>(u_left) / pw,
                    static_cast<f32>(v_top) / ph,
                    static_cast<f32>(u_right) / pw,
                };
                screen_info.display_texture = db.pin->texture;
                screen_info.active_pin = db.pin;
                // Do not stamp db.pin->last_read_tick here: AccelerateDisplay() only binds the
                // texture for a prospective present; RenderToLayer() tags last_read_tick and
                // last_present_tick when a real Present/FI command buffer actually reads it.
                // Stamping CurrentTick() here poisoned pins with an unsubmitted future tick on
                // skipped duplicate VBlanks (30 FPS games with FI), triggering mid-frame Flush()
                // + lockstep w_slot_reuse stalls in Surface::RotateSlot().
                return true;
            }
        }
        src.MaterializeDeferredBlit();
    }

    if (src.HasPendingClear() && src.type == VideoCore::SurfaceType::Color) {
        const u32 idx = screen_info.solid_ring_index % TextureInfo::RING_SIZE;
        screen_info.solid_ring_index = (screen_info.solid_ring_index + 1u) % TextureInfo::RING_SIZE;
        id<MTLTexture> solid = screen_info.solid_textures[idx];
        if (!solid) {
            MTLTextureDescriptor* desc =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                   width:1
                                                                  height:1
                                                               mipmapped:NO];
            desc.storageMode = MTLStorageModeShared;
            desc.usage = MTLTextureUsageShaderRead;
            desc.allowGPUOptimizedContents = NO;
            solid = [instance.GetDevice() newTextureWithDescriptor:desc];
            screen_info.solid_textures[idx] = solid;
            screen_info.solid_gpu_ticks[idx] = 0;
            screen_info.solid_present_ticks[idx] = 0;
            instance.RegisterAllocation(solid);
        }
        if (solid) {
            const u64 prev_gpu_tick = screen_info.solid_gpu_ticks[idx];
            if (prev_gpu_tick != 0 && !scheduler.IsFree(prev_gpu_tick)) {
                scheduler.Wait(prev_gpu_tick, WaitReason::PresentRing);
            }
            const u64 prev_present_tick = screen_info.solid_present_ticks[idx];
            if (prev_present_tick != 0 && !scheduler.IsPresentFree(prev_present_tick)) {
                scheduler.WaitPresent4(prev_present_tick, WaitReason::PresentRing);
            }
            const auto& c = src.PendingClearValue().color;
            const auto to_u8 = [](f32 v) -> u8 {
                return static_cast<u8>(std::clamp<s32>(
                    static_cast<s32>(std::lround(std::clamp(v, 0.0f, 1.0f) * 255.0f)), 0, 255));
            };
            const std::array<u8, 4> px{to_u8(c[0]), to_u8(c[1]), to_u8(c[2]), to_u8(c[3])};
            [solid replaceRegion:MTLRegionMake2D(0, 0, 1, 1)
                     mipmapLevel:0
                       withBytes:px.data()
                     bytesPerRow:4u];
            screen_info.texcoords = Common::Rectangle<f32>{0.0f, 0.0f, 1.0f, 1.0f};
            screen_info.active_pin.reset();
            screen_info.display_texture = solid;
            return true;
        }
    }

    const u32 sw = src.GetScaledWidth();
    const u32 sh = src.GetScaledHeight();

    screen_info.texcoords = Common::Rectangle<f32>{
        static_cast<f32>(src_rect.bottom) / static_cast<f32>(sh),
        static_cast<f32>(src_rect.left) / static_cast<f32>(sw),
        static_cast<f32>(src_rect.top) / static_cast<f32>(sh),
        static_cast<f32>(src_rect.right) / static_cast<f32>(sw),
    };
    screen_info.active_pin.reset();
    screen_info.display_texture = src.SampleView();
    return screen_info.display_texture != nil;
}

} // namespace Metal
