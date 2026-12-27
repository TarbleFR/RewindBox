// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// Direct PICA200 SHBIN bytecode -> Metal Shading Language (MSL 3.0) decompiler.
// Adapted from Azahar's shader decompiler (GPLv2+/GPLv3+) for native Metal execution
// without globals, GLSL, SPIR-V, or MoltenVK.

#include <algorithm>
#include <array>
#include <map>
#include <set>
#include <stdexcept>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include <fmt/format.h>
#include <nihstro/shader_bytecode.h>

#include "common/assert.h"
#include "common/common_types.h"
#include "common/logging/log.h"
#include "video_core/renderer_metal/msl_shader_decompiler.h"

namespace Metal::ShaderGen {

using nihstro::DestRegister;
using nihstro::Instruction;
using nihstro::OpCode;
using nihstro::RegisterType;
using nihstro::SourceRegister;
using nihstro::SwizzlePattern;

namespace {

constexpr u32 MAX_PROGRAM_CODE_LENGTH = 4096;

class DecompileFail : public std::runtime_error {
public:
    using std::runtime_error::runtime_error;
};

enum class ExitMethod {
    Undetermined,
    AlwaysReturn,
    AlwaysEnd,
    Conditional,
};

struct Subroutine {
    Subroutine(u32 begin_, u32 end_) : begin(begin_), end(end_) {}
    ExitMethod exit_method{ExitMethod::Undetermined};
    std::set<u32> labels;
    u32 begin;
    u32 end;

    bool operator<(const Subroutine& rhs) const {
        return std::tie(begin, end) < std::tie(rhs.begin, rhs.end);
    }
    std::string GetName() const {
        return fmt::format("pica_sub_{}_{}", begin, end);
    }
};

class ControlFlowAnalyzer {
public:
    ControlFlowAnalyzer(const Pica::ProgramCode& code, u32 main_offset) : program_code(code) {
        AddSubroutine(main_offset, MAX_PROGRAM_CODE_LENGTH);
    }

    std::set<Subroutine> MoveSubroutines() {
        return std::move(subroutines);
    }

private:
    const Pica::ProgramCode& program_code;
    std::set<Subroutine> subroutines;
    std::map<std::pair<u32, u32>, ExitMethod> exit_method_map;

    const Subroutine& AddSubroutine(u32 begin, u32 end, u32 depth = 0) {
        if (depth > 256) {
            throw DecompileFail("Control flow recursion depth exceeded");
        }
        auto iter = subroutines.find(Subroutine{begin, end});
        if (iter != subroutines.end()) {
            return *iter;
        }
        Subroutine sub(begin, end);
        sub.exit_method = Scan(begin, end, sub.labels, depth + 1);
        if (sub.exit_method == ExitMethod::Undetermined) {
            throw DecompileFail("Undetermined subroutine exit");
        }
        return *subroutines.insert(std::move(sub)).first;
    }

    static ExitMethod ParallelExit(ExitMethod a, ExitMethod b) {
        if (a == ExitMethod::Undetermined) return b;
        if (b == ExitMethod::Undetermined) return a;
        return (a == b) ? a : ExitMethod::Conditional;
    }

    static ExitMethod SeriesExit(ExitMethod a, ExitMethod b) {
        if (a == ExitMethod::Undetermined) return ExitMethod::Undetermined;
        if (a == ExitMethod::AlwaysReturn) return b;
        if (b == ExitMethod::Undetermined || b == ExitMethod::AlwaysEnd) {
            return ExitMethod::AlwaysEnd;
        }
        return ExitMethod::Conditional;
    }

    ExitMethod Scan(u32 begin, u32 end, std::set<u32>& labels, u32 depth = 0) {
        if (depth > 256) {
            throw DecompileFail("Control flow scan recursion depth exceeded");
        }
        auto [iter, inserted] =
            exit_method_map.emplace(std::make_pair(begin, end), ExitMethod::Undetermined);
        ExitMethod& exit_method = iter->second;
        if (!inserted) return exit_method;

        for (u32 offset = begin; offset != end && offset < MAX_PROGRAM_CODE_LENGTH; ++offset) {
            const Instruction instr = {program_code[offset]};
            switch (instr.opcode.Value()) {
            case OpCode::Id::END:
                return exit_method = ExitMethod::AlwaysEnd;
            case OpCode::Id::JMPC:
            case OpCode::Id::JMPU: {
                labels.insert(instr.flow_control.dest_offset);
                ExitMethod no_jmp = Scan(offset + 1, end, labels, depth + 1);
                ExitMethod jmp = Scan(instr.flow_control.dest_offset, end, labels, depth + 1);
                return exit_method = ParallelExit(no_jmp, jmp);
            }
            case OpCode::Id::CALL: {
                auto& call = AddSubroutine(instr.flow_control.dest_offset,
                                           instr.flow_control.dest_offset +
                                               instr.flow_control.num_instructions,
                                           depth + 1);
                if (call.exit_method == ExitMethod::AlwaysEnd) {
                    return exit_method = ExitMethod::AlwaysEnd;
                }
                return exit_method = SeriesExit(call.exit_method,
                                                Scan(offset + 1, end, labels, depth + 1));
            }
            case OpCode::Id::LOOP: {
                auto& loop = AddSubroutine(offset + 1, instr.flow_control.dest_offset + 1,
                                           depth + 1);
                if (loop.exit_method == ExitMethod::AlwaysEnd) {
                    return exit_method = ExitMethod::AlwaysEnd;
                }
                return exit_method = SeriesExit(
                           loop.exit_method,
                           Scan(instr.flow_control.dest_offset + 1, end, labels, depth + 1));
            }
            case OpCode::Id::CALLC:
            case OpCode::Id::CALLU: {
                auto& call = AddSubroutine(instr.flow_control.dest_offset,
                                           instr.flow_control.dest_offset +
                                               instr.flow_control.num_instructions,
                                           depth + 1);
                return exit_method = SeriesExit(
                           ParallelExit(call.exit_method, ExitMethod::AlwaysReturn),
                           Scan(offset + 1, end, labels, depth + 1));
            }
            case OpCode::Id::IFU:
            case OpCode::Id::IFC: {
                auto& if_sub =
                    AddSubroutine(offset + 1, instr.flow_control.dest_offset, depth + 1);
                ExitMethod else_method = ExitMethod::AlwaysReturn;
                if (instr.flow_control.num_instructions != 0) {
                    auto& else_sub = AddSubroutine(instr.flow_control.dest_offset,
                                                   instr.flow_control.dest_offset +
                                                       instr.flow_control.num_instructions,
                                                   depth + 1);
                    else_method = else_sub.exit_method;
                }
                ExitMethod both = ParallelExit(if_sub.exit_method, else_method);
                if (both == ExitMethod::AlwaysEnd) {
                    return exit_method = ExitMethod::AlwaysEnd;
                }
                return exit_method = SeriesExit(
                           both, Scan(instr.flow_control.dest_offset +
                                          instr.flow_control.num_instructions,
                                      end, labels, depth + 1));
            }
            default:
                break;
            }
        }
        return exit_method = ExitMethod::AlwaysReturn;
    }
};

class ShaderWriter {
public:
    void AddLine(std::string_view text) {
        if (scope > 0) {
            shader_source.append(static_cast<std::size_t>(scope) * 4, ' ');
        }
        shader_source.append(text);
        shader_source.push_back('\n');
    }

    template <typename... Args>
    void AddLine(fmt::format_string<Args...> text, Args&&... args) {
        AddLine(fmt::format(text, std::forward<Args>(args)...));
    }

    void AddNewLine() { shader_source.push_back('\n'); }

    std::string MoveResult() { return std::move(shader_source); }

    int scope{0};

private:
    std::string shader_source;
};

template <SwizzlePattern::Selector (SwizzlePattern::*getter)(int) const>
std::string GetSelectorSrc(const SwizzlePattern& pattern) {
    std::string out;
    out.reserve(4);
    for (int i = 0; i < 4; ++i) {
        switch ((pattern.*getter)(i)) {
        case SwizzlePattern::Selector::x: out += 'x'; break;
        case SwizzlePattern::Selector::y: out += 'y'; break;
        case SwizzlePattern::Selector::z: out += 'z'; break;
        case SwizzlePattern::Selector::w: out += 'w'; break;
        default: out += 'x'; break;
        }
    }
    return out;
}

constexpr auto GetSelectorSrc1 = GetSelectorSrc<&SwizzlePattern::GetSelectorSrc1>;
constexpr auto GetSelectorSrc2 = GetSelectorSrc<&SwizzlePattern::GetSelectorSrc2>;
constexpr auto GetSelectorSrc3 = GetSelectorSrc<&SwizzlePattern::GetSelectorSrc3>;

class MSLGenerator {
public:
    MSLGenerator(const std::set<Subroutine>& subroutines_, const Pica::ProgramCode& code_,
                 const Pica::SwizzleData& swizzle_, u32 main_offset_,
                 const RegGetter& inputreg_getter_, const RegGetter& outputreg_getter_,
                 bool sanitize_mul_)
        : subroutines(subroutines_), program_code(code_), swizzle_data(swizzle_),
          main_offset(main_offset_), inputreg_getter(inputreg_getter_),
          outputreg_getter(outputreg_getter_), sanitize_mul(sanitize_mul_) {
        Generate();
    }

    DecompiledVSProgram MoveResult() {
        return DecompiledVSProgram{
            .source = shader.MoveResult(),
            .used_input_mask = used_input_mask,
            .used_tmp_mask = used_tmp_mask,
            .used_out_mask = used_out_mask,
            .uses_addr = uses_addr,
            .uses_cond = uses_cond,
        };
    }

private:
    const Subroutine& GetSubroutine(u32 begin, u32 end) const {
        auto iter = subroutines.find(Subroutine{begin, end});
        if (iter == subroutines.end()) {
            throw DecompileFail("Missing subroutine");
        }
        return *iter;
    }

    std::string EvaluateCondition(Instruction::FlowControlType fc) {
        uses_cond = true;
        using Op = Instruction::FlowControlType::Op;
        const std::string_view rx = fc.refx.Value() ? "st.cond.x" : "!st.cond.x";
        const std::string_view ry = fc.refy.Value() ? "st.cond.y" : "!st.cond.y";
        switch (fc.op) {
        case Op::JustX: return std::string(rx);
        case Op::JustY: return std::string(ry);
        case Op::Or: return fmt::format("({} || {})", rx, ry);
        case Op::And: return fmt::format("({} && {})", rx, ry);
        default: return "false";
        }
    }

    std::string GetSourceRegister(const SourceRegister& src_reg, u32 addr_idx) {
        const u32 idx = static_cast<u32>(src_reg.GetIndex()) & 0xFu;
        switch (src_reg.GetRegisterType()) {
        case RegisterType::Input:
            used_input_mask |= static_cast<u16>(1u << idx);
            return inputreg_getter(idx);
        case RegisterType::Temporary:
            used_tmp_mask |= static_cast<u16>(1u << idx);
            return fmt::format("st.tmp{}", idx);
        case RegisterType::FloatUniform:
            if (addr_idx != 0) {
                uses_addr = true;
                return fmt::format("pica_offset_reg(uniforms, {}, st.addr.{})",
                                   static_cast<u32>(src_reg.GetIndex()),
                                   "xyz"[addr_idx - 1]);
            }
            return fmt::format("uniforms.f[{}]", static_cast<u32>(src_reg.GetIndex()));
        default:
            return "float4(0.0f)";
        }
    }

    std::string GetDestRegister(const DestRegister& dest_reg) {
        const u32 idx = static_cast<u32>(dest_reg.GetIndex()) & 0xFu;
        switch (dest_reg.GetRegisterType()) {
        case RegisterType::Output:
            used_out_mask |= static_cast<u16>(1u << idx);
            return outputreg_getter(idx);
        case RegisterType::Temporary:
            used_tmp_mask |= static_cast<u16>(1u << idx);
            return fmt::format("st.tmp{}", idx);
        default:
            throw DecompileFail("Invalid destination register");
        }
    }

    static std::string GetUniformBool(u32 index, bool invert = false) {
        return fmt::format("((uniforms.b & {}u) {} 0u)", 1u << index, invert ? "==" : "!=");
    }

    void CallSubroutine(const Subroutine& sub) {
        ++sub_call_counts[std::make_pair(sub.begin, sub.end)];
        if (sub.exit_method == ExitMethod::Conditional) {
            shader.AddLine("if ({}(st, uniforms, v_in)) {{ return true; }}", sub.GetName());
        } else {
            shader.AddLine("{}(st, uniforms, v_in);", sub.GetName());
            if (sub.exit_method == ExitMethod::AlwaysEnd) {
                shader.AddLine("return true;");
            }
        }
    }

    void SetDest(const SwizzlePattern& swizzle, std::string_view reg, std::string_view value,
                 u32 dest_num_components, u32 value_num_components) {
        u32 dest_mask_num = 0;
        std::string dest_mask = ".";
        std::string value_mask = ".";
        for (u32 i = 0; i < dest_num_components; ++i) {
            if (swizzle.DestComponentEnabled(static_cast<int>(i))) {
                dest_mask += "xyzw"[i];
                if (value_num_components > 1) {
                    value_mask += "xyzw"[i];
                }
                ++dest_mask_num;
            }
        }
        if (reg.empty() || dest_mask_num == 0) {
            return;
        }
        if (value_num_components == 1) {
            if (dest_mask_num == 1) {
                shader.AddLine("{}{} = {};", reg, dest_mask, value);
            } else {
                shader.AddLine("{}{} = float{}({});", reg, dest_mask, dest_mask_num, value);
            }
        } else if (dest_mask_num == dest_num_components) {
            shader.AddLine("{} = {};", reg, value);
        } else {
            shader.AddLine("{}{} = ({}){};", reg, dest_mask, value, value_mask);
        }
    }

    static std::string ApplySwizzle(std::string_view expr, const std::string& swz, bool negate) {
        return fmt::format("{}({}).{}", negate ? "-" : "", expr, swz);
    }

    static std::string BuildMaskedSelector(std::string_view full_sel, const SwizzlePattern& swizzle,
                                           std::string& out_dest_mask) {
        std::string masked_sel;
        out_dest_mask.clear();
        for (u32 i = 0; i < 4; ++i) {
            if (swizzle.DestComponentEnabled(static_cast<int>(i))) {
                masked_sel += full_sel[i];
                out_dest_mask += "xyzw"[i];
            }
        }
        return masked_sel;
    }

    u32 CompileInstr(u32 offset) {
        const Instruction instr = {program_code[offset]};
        const std::size_t swizzle_idx = instr.opcode.Value().GetInfo().type == OpCode::Type::MultiplyAdd
                                            ? instr.mad.operand_desc_id
                                            : instr.common.operand_desc_id;
        const SwizzlePattern swizzle = {swizzle_data[swizzle_idx]};

        switch (instr.opcode.Value().GetInfo().type) {
        case OpCode::Type::Arithmetic: {
            const bool is_inverted =
                (0 != (instr.opcode.Value().GetInfo().subtype & OpCode::Info::SrcInversed));
            const std::string src1_base = GetSourceRegister(
                instr.common.GetSrc1(is_inverted),
                !is_inverted * instr.common.address_register_index);
            const std::string src1_sel = GetSelectorSrc1(swizzle);
            const std::string src1 = ApplySwizzle(src1_base, src1_sel, swizzle.negate_src1);
            const std::string src2_base = GetSourceRegister(
                instr.common.GetSrc2(is_inverted),
                is_inverted * instr.common.address_register_index);
            const std::string src2_sel = GetSelectorSrc2(swizzle);
            const std::string src2 = ApplySwizzle(src2_base, src2_sel, swizzle.negate_src2);
            const std::string dest_reg =
                (instr.opcode.Value().EffectiveOpCode() != OpCode::Id::CMP &&
                 instr.opcode.Value().EffectiveOpCode() != OpCode::Id::MOVA)
                    ? GetDestRegister(instr.common.dest.Value())
                    : std::string{};

            switch (instr.opcode.Value().EffectiveOpCode()) {
            case OpCode::Id::ADD:
                SetDest(swizzle, dest_reg, fmt::format("({} + {})", src1, src2), 4, 4);
                break;
            case OpCode::Id::MUL: {
                std::string dest_mask;
                const std::string sel1 = BuildMaskedSelector(src1_sel, swizzle, dest_mask);
                if (!dest_reg.empty() && !sel1.empty()) {
                    std::string mask2;
                    const std::string sel2 = BuildMaskedSelector(src2_sel, swizzle, mask2);
                    const std::string s1 = ApplySwizzle(src1_base, sel1, swizzle.negate_src1);
                    const std::string s2 = ApplySwizzle(src2_base, sel2, swizzle.negate_src2);
                    const bool same_op = (src1_base == src2_base && sel1 == sel2);
                    if (sanitize_mul && !same_op) {
                        shader.AddLine("{}.{} = pica_mul({}, {});", dest_reg, dest_mask, s1, s2);
                    } else {
                        shader.AddLine("{}.{} = ({}) * ({});", dest_reg, dest_mask, s1, s2);
                    }
                }
                break;
            }
            case OpCode::Id::FLR:
                SetDest(swizzle, dest_reg, fmt::format("floor({})", src1), 4, 4);
                break;
            case OpCode::Id::MAX: {
                std::string dest_mask;
                const std::string sel1 = BuildMaskedSelector(src1_sel, swizzle, dest_mask);
                if (!dest_reg.empty() && !sel1.empty()) {
                    std::string mask2;
                    const std::string sel2 = BuildMaskedSelector(src2_sel, swizzle, mask2);
                    const std::string s1 = ApplySwizzle(src1_base, sel1, swizzle.negate_src1);
                    const std::string s2 = ApplySwizzle(src2_base, sel2, swizzle.negate_src2);
                    if (sanitize_mul) {
                        // PICA MAX: if s1 > s2 select s1, else s2 (preserves NaN ordering).
                        if (sel1.size() == 1) {
                            shader.AddLine("{0}.{1} = (({2}) > ({3}) ? ({2}) : ({3}));", dest_reg,
                                           dest_mask, s1, s2);
                        } else {
                            shader.AddLine("{0}.{1} = select({3}, {2}, ({2}) > ({3}));", dest_reg,
                                           dest_mask, s1, s2);
                        }
                    } else {
                        shader.AddLine("{}.{} = max({}, {});", dest_reg, dest_mask, s1, s2);
                    }
                }
                break;
            }
            case OpCode::Id::MIN: {
                std::string dest_mask;
                const std::string sel1 = BuildMaskedSelector(src1_sel, swizzle, dest_mask);
                if (!dest_reg.empty() && !sel1.empty()) {
                    std::string mask2;
                    const std::string sel2 = BuildMaskedSelector(src2_sel, swizzle, mask2);
                    const std::string s1 = ApplySwizzle(src1_base, sel1, swizzle.negate_src1);
                    const std::string s2 = ApplySwizzle(src2_base, sel2, swizzle.negate_src2);
                    if (sanitize_mul) {
                        if (sel1.size() == 1) {
                            shader.AddLine("{0}.{1} = (({2}) < ({3}) ? ({2}) : ({3}));", dest_reg,
                                           dest_mask, s1, s2);
                        } else {
                            shader.AddLine("{0}.{1} = select({3}, {2}, ({2}) < ({3}));", dest_reg,
                                           dest_mask, s1, s2);
                        }
                    } else {
                        shader.AddLine("{}.{} = min({}, {});", dest_reg, dest_mask, s1, s2);
                    }
                }
                break;
            }
            case OpCode::Id::DP3:
            case OpCode::Id::DP4:
            case OpCode::Id::DPH:
            case OpCode::Id::DPHI: {
                const auto op = instr.opcode.Value().EffectiveOpCode();
                std::string dot;
                if (op == OpCode::Id::DP3) {
                    const std::string s1_3 =
                        ApplySwizzle(src1_base, src1_sel.substr(0, 3), swizzle.negate_src1);
                    const std::string s2_3 =
                        ApplySwizzle(src2_base, src2_sel.substr(0, 3), swizzle.negate_src2);
                    const bool same_op3 =
                        (src1_base == src2_base && src1_sel.compare(0, 3, src2_sel, 0, 3) == 0);
                    dot = (sanitize_mul && !same_op3)
                              ? fmt::format("dot(pica_mul({}, {}), float3(1.0f))", s1_3, s2_3)
                              : fmt::format("dot({}, {})", s1_3, s2_3);
                } else if (op == OpCode::Id::DPH || op == OpCode::Id::DPHI) {
                    const std::string s1_3 =
                        ApplySwizzle(src1_base, src1_sel.substr(0, 3), swizzle.negate_src1);
                    const std::string s2_3 =
                        ApplySwizzle(src2_base, src2_sel.substr(0, 3), swizzle.negate_src2);
                    const std::string s2_w =
                        ApplySwizzle(src2_base, src2_sel.substr(3, 1), swizzle.negate_src2);
                    const bool same_op3 =
                        (src1_base == src2_base && src1_sel.compare(0, 3, src2_sel, 0, 3) == 0);
                    // w component is constant 1.0f so 1.0f * src2.w can never produce 0 * inf!
                    dot = (sanitize_mul && !same_op3)
                              ? fmt::format("(dot(pica_mul({}, {}), float3(1.0f)) + {})", s1_3,
                                            s2_3, s2_w)
                              : fmt::format("(dot({}, {}) + {})", s1_3, s2_3, s2_w);
                } else {
                    const bool same_op4 = (src1_base == src2_base && src1_sel == src2_sel);
                    dot = (sanitize_mul && !same_op4)
                              ? fmt::format("dot(pica_mul({}, {}), float4(1.0f))", src1, src2)
                              : fmt::format("dot({}, {})", src1, src2);
                }
                SetDest(swizzle, dest_reg, dot, 4, 1);
                break;
            }
            case OpCode::Id::RCP:
                if (!sanitize_mul) {
                    shader.AddLine("if (({}).x != 0.0f) {{", src1);
                    ++shader.scope;
                    SetDest(swizzle, dest_reg, fmt::format("(1.0f / ({}).x)", src1), 4, 1);
                    --shader.scope;
                    shader.AddLine("}");
                } else {
                    SetDest(swizzle, dest_reg, fmt::format("(1.0f / ({}).x)", src1), 4, 1);
                }
                break;
            case OpCode::Id::RSQ:
                if (!sanitize_mul) {
                    shader.AddLine("if (({}).x > 0.0f) {{", src1);
                    ++shader.scope;
                    SetDest(swizzle, dest_reg, fmt::format("rsqrt(({}).x)", src1), 4, 1);
                    --shader.scope;
                    shader.AddLine("}");
                } else {
                    SetDest(swizzle, dest_reg, fmt::format("rsqrt(({}).x)", src1), 4, 1);
                }
                break;
            case OpCode::Id::MOVA: {
                uses_addr = true;
                // Emit direct component writes on st.addr (never chained swizzles like st.addr.xy.x)
                const bool ex = swizzle.DestComponentEnabled(0);
                const bool ey = swizzle.DestComponentEnabled(1);
                if (ex && ey) {
                    shader.AddLine("st.addr.xy = int2(({}).xy);", src1);
                } else if (ex) {
                    shader.AddLine("st.addr.x = int(({}).x);", src1);
                } else if (ey) {
                    shader.AddLine("st.addr.y = int(({}).y);", src1);
                }
                break;
            }
            case OpCode::Id::MOV:
                SetDest(swizzle, dest_reg, src1, 4, 4);
                break;
            case OpCode::Id::SGE:
            case OpCode::Id::SGEI:
                SetDest(swizzle, dest_reg,
                        fmt::format("select(float4(0.0f), float4(1.0f), ({}) >= ({}))", src1, src2),
                        4, 4);
                break;
            case OpCode::Id::SLT:
            case OpCode::Id::SLTI:
                SetDest(swizzle, dest_reg,
                        fmt::format("select(float4(0.0f), float4(1.0f), ({}) < ({}))", src1, src2),
                        4, 4);
                break;
            case OpCode::Id::CMP: {
                uses_cond = true;
                using CmpOp = Instruction::Common::CompareOpType::Op;
                auto op_str = [](CmpOp op) -> const char* {
                    switch (op) {
                    case CmpOp::Equal: return "==";
                    case CmpOp::NotEqual: return "!=";
                    case CmpOp::LessThan: return "<";
                    case CmpOp::LessEqual: return "<=";
                    case CmpOp::GreaterThan: return ">";
                    case CmpOp::GreaterEqual: return ">=";
                    default: return "==";
                    }
                };
                shader.AddLine("st.cond.x = (({}).x {} ({}).x);", src1,
                               op_str(instr.common.compare_op.x.Value()), src2);
                shader.AddLine("st.cond.y = (({}).y {} ({}).y);", src1,
                               op_str(instr.common.compare_op.y.Value()), src2);
                break;
            }
            case OpCode::Id::EX2:
                SetDest(swizzle, dest_reg, fmt::format("exp2(({}).x)", src1), 4, 1);
                break;
            case OpCode::Id::LG2:
                SetDest(swizzle, dest_reg, fmt::format("log2(({}).x)", src1), 4, 1);
                break;
            default:
                throw DecompileFail("Unhandled PICA arithmetic opcode");
            }
            break;
        }

        case OpCode::Type::MultiplyAdd: {
            const bool is_inverted = (instr.opcode.Value().EffectiveOpCode() == OpCode::Id::MADI);
            const std::string src1_base = GetSourceRegister(instr.mad.GetSrc1(is_inverted), 0);
            const std::string src1_sel = GetSelectorSrc1(swizzle);
            const std::string src2_base = GetSourceRegister(
                instr.mad.GetSrc2(is_inverted),
                !is_inverted * instr.mad.address_register_index);
            const std::string src2_sel = GetSelectorSrc2(swizzle);
            const std::string src3_base = GetSourceRegister(
                instr.mad.GetSrc3(is_inverted),
                is_inverted * instr.mad.address_register_index);
            const std::string src3_sel = GetSelectorSrc3(swizzle);
            const std::string dest_reg = GetDestRegister(instr.mad.dest.Value());

            std::string dest_mask;
            const std::string sel1 = BuildMaskedSelector(src1_sel, swizzle, dest_mask);
            if (!dest_reg.empty() && !sel1.empty()) {
                std::string mask2, mask3;
                const std::string sel2 = BuildMaskedSelector(src2_sel, swizzle, mask2);
                const std::string sel3 = BuildMaskedSelector(src3_sel, swizzle, mask3);
                const std::string s1 = ApplySwizzle(src1_base, sel1, swizzle.negate_src1);
                const std::string s2 = ApplySwizzle(src2_base, sel2, swizzle.negate_src2);
                const std::string s3 = ApplySwizzle(src3_base, sel3, swizzle.negate_src3);
                const bool same_op = (src1_base == src2_base && sel1 == sel2);
                if (sanitize_mul && !same_op) {
                    shader.AddLine("{}.{} = pica_mul({}, {}) + {};", dest_reg, dest_mask, s1, s2,
                                   s3);
                } else {
                    shader.AddLine("{}.{} = fma({}, {}, {});", dest_reg, dest_mask, s1, s2, s3);
                }
            }
            break;
        }

        default: {
            switch (instr.opcode.Value()) {
            case OpCode::Id::END:
                shader.AddLine("return true;");
                return MAX_PROGRAM_CODE_LENGTH;
            case OpCode::Id::NOP:
                break;
            case OpCode::Id::CALL: {
                const auto& sub = GetSubroutine(instr.flow_control.dest_offset,
                                                instr.flow_control.dest_offset +
                                                    instr.flow_control.num_instructions);
                CallSubroutine(sub);
                if (sub.exit_method == ExitMethod::AlwaysEnd) return MAX_PROGRAM_CODE_LENGTH;
                break;
            }
            case OpCode::Id::CALLC:
            case OpCode::Id::CALLU: {
                const std::string cond = (instr.opcode.Value() == OpCode::Id::CALLU)
                                             ? GetUniformBool(instr.flow_control.bool_uniform_id)
                                             : EvaluateCondition(instr.flow_control);
                shader.AddLine("if ({}) {{", cond);
                ++shader.scope;
                CallSubroutine(GetSubroutine(instr.flow_control.dest_offset,
                                             instr.flow_control.dest_offset +
                                                 instr.flow_control.num_instructions));
                --shader.scope;
                shader.AddLine("}");
                break;
            }
            case OpCode::Id::IFU:
            case OpCode::Id::IFC: {
                const std::string cond = (instr.opcode.Value() == OpCode::Id::IFU)
                                             ? GetUniformBool(instr.flow_control.bool_uniform_id)
                                             : EvaluateCondition(instr.flow_control);
                const auto& if_sub = GetSubroutine(offset + 1, instr.flow_control.dest_offset);
                shader.AddLine("if ({}) {{", cond);
                ++shader.scope;
                CallSubroutine(if_sub);
                --shader.scope;
                if (instr.flow_control.num_instructions != 0) {
                    const auto& else_sub = GetSubroutine(instr.flow_control.dest_offset,
                                                         instr.flow_control.dest_offset +
                                                             instr.flow_control.num_instructions);
                    shader.AddLine("} else {");
                    ++shader.scope;
                    CallSubroutine(else_sub);
                    --shader.scope;
                    shader.AddLine("}");
                    if (if_sub.exit_method == ExitMethod::AlwaysEnd &&
                        else_sub.exit_method == ExitMethod::AlwaysEnd) {
                        return MAX_PROGRAM_CODE_LENGTH;
                    }
                } else {
                    shader.AddLine("}");
                }
                const u32 next_off =
                    instr.flow_control.dest_offset + instr.flow_control.num_instructions;
                if (next_off <= offset) {
                    throw DecompileFail("Non-advancing IFU/IFC target");
                }
                offset = next_off - 1;
                break;
            }
            case OpCode::Id::LOOP: {
                uses_addr = true;
                const std::string iu = fmt::format("uniforms.i[{}]", instr.flow_control.int_uniform_id.Value());
                const auto& sub = GetSubroutine(offset + 1, instr.flow_control.dest_offset + 1);
                shader.AddLine("st.addr.z = int({}.y);", iu);
                shader.AddLine("for (uint _lc = 0u; _lc <= {}.x; ++_lc) {{", iu);
                ++shader.scope;
                CallSubroutine(sub);
                shader.AddLine("st.addr.z += int({}.z);", iu);
                --shader.scope;
                shader.AddLine("}");
                if (instr.flow_control.dest_offset < offset) {
                    throw DecompileFail("Non-advancing LOOP target");
                }
                offset = instr.flow_control.dest_offset;
                if (sub.exit_method == ExitMethod::AlwaysEnd) return MAX_PROGRAM_CODE_LENGTH;
                break;
            }
            case OpCode::Id::JMPC:
            case OpCode::Id::JMPU: {
                const std::string cond =
                    (instr.opcode.Value() == OpCode::Id::JMPU)
                        ? GetUniformBool(instr.flow_control.bool_uniform_id,
                                         (instr.flow_control.num_instructions & 1u) != 0u)
                        : EvaluateCondition(instr.flow_control);
                shader.AddLine("if ({}) {{ _pc = {}u; continue; }}", cond,
                               instr.flow_control.dest_offset.Value());
                break;
            }
            case OpCode::Id::BREAKC:
            case OpCode::Id::EMIT:
            case OpCode::Id::SETEMIT:
                throw DecompileFail("Unsupported flow-control/GS opcode in VS");
            default:
                throw DecompileFail("Unhandled PICA opcode");
            }
            break;
        }
        }
        return offset + 1;
    }

    void CompileRange(u32 begin, u32 end) {
        for (u32 offset = begin; offset < end && offset < MAX_PROGRAM_CODE_LENGTH;) {
            offset = CompileInstr(offset);
        }
    }

    void Generate() {
        // Emit subroutine bodies first so exact live input/tmp/out masks, addr/cond usage,
        // and call counts are known before declaring PicaVSState, PicaVSInputs, and inline tags.
        const auto& main_sub = GetSubroutine(main_offset, MAX_PROGRAM_CODE_LENGTH);
        ++sub_call_counts[std::make_pair(main_sub.begin, main_sub.end)];

        std::vector<std::pair<const Subroutine*, std::string>> sub_bodies;
        sub_bodies.reserve(subroutines.size());
        for (const auto& sub : subroutines) {
            ShaderWriter body_writer;
            std::swap(shader, body_writer);
            ++shader.scope;
            if (sub.labels.empty()) {
                CompileRange(sub.begin, sub.end);
            } else {
                // Jump table switch loop for subroutines containing JMPC/JMPU
                std::set<u32> blocks = sub.labels;
                blocks.insert(sub.begin);
                shader.AddLine("uint _pc = {}u;", sub.begin);
                shader.AddLine("for (uint _guard = 0u; _guard < 1024u; ++_guard) {");
                ++shader.scope;
                shader.AddLine("switch (_pc) {");
                for (auto it = blocks.begin(); it != blocks.end(); ++it) {
                    const u32 blk_begin = *it;
                    auto next_it = std::next(it);
                    const u32 blk_end = (next_it != blocks.end() && *next_it < sub.end)
                                            ? *next_it
                                            : sub.end;
                    if (blk_begin >= sub.end) continue;
                    shader.AddLine("case {}u: {{", blk_begin);
                    ++shader.scope;
                    CompileRange(blk_begin, blk_end);
                    if (blk_end < sub.end) {
                        shader.AddLine("_pc = {}u; continue;", blk_end);
                    } else {
                        shader.AddLine("return false;");
                    }
                    --shader.scope;
                    shader.AddLine("}");
                }
                shader.AddLine("default: return false;");
                shader.AddLine("}");
                --shader.scope;
                shader.AddLine("}");
            }
            shader.AddLine("return false;");
            --shader.scope;
            std::swap(shader, body_writer);
            sub_bodies.emplace_back(&sub, body_writer.MoveResult());
        }

        // Now emit minimal scalarized structs (only actually referenced registers & flags).
        shader.AddLine("struct PicaVSInputs {");
        ++shader.scope;
        if (used_input_mask == 0u) {
            shader.AddLine("uint _dummy;");
        } else {
            for (u32 k = 0; k < 16u; ++k) {
                if ((used_input_mask & static_cast<u16>(1u << k)) != 0u) {
                    shader.AddLine("float4 v{};", k);
                }
            }
        }
        --shader.scope;
        shader.AddLine("};");
        shader.AddNewLine();

        shader.AddLine("struct PicaVSState {");
        ++shader.scope;
        bool any_state_field = false;
        for (u32 k = 0; k < 16u; ++k) {
            if ((used_tmp_mask & static_cast<u16>(1u << k)) != 0u) {
                shader.AddLine("float4 tmp{};", k);
                any_state_field = true;
            }
        }
        for (u32 k = 0; k < 16u; ++k) {
            if ((used_out_mask & static_cast<u16>(1u << k)) != 0u) {
                shader.AddLine("float4 out{};", k);
                any_state_field = true;
            }
        }
        if (uses_addr) {
            shader.AddLine("int3 addr;");
            any_state_field = true;
        }
        if (uses_cond) {
            shader.AddLine("bool2 cond;");
            any_state_field = true;
        }
        if (!any_state_field) {
            shader.AddLine("uint _dummy;");
        }
        --shader.scope;
        shader.AddLine("};");
        shader.AddNewLine();

        if (uses_addr) {
            shader.AddLine(
                "static inline float4 pica_offset_reg(constant VSPicaUniformData& uniforms, "
                "int base, int off) {");
            ++shader.scope;
            shader.AddLine("int idx = base + off;");
            shader.AddLine("return (idx >= 0 && idx < 96) ? uniforms.f[idx] : float4(1.0f);");
            --shader.scope;
            shader.AddLine("}");
            shader.AddNewLine();
        }

        if (sanitize_mul) {
            shader.AddLine("static inline float pica_mul(float a, float b) {");
            ++shader.scope;
            shader.AddLine("float p = a * b;");
            shader.AddLine("return (a == 0.0f || b == 0.0f) ? 0.0f : p;");
            --shader.scope;
            shader.AddLine("}");
            shader.AddLine("static inline float2 pica_mul(float2 a, float2 b) {");
            ++shader.scope;
            shader.AddLine("float2 p = a * b;");
            shader.AddLine("return select(p, float2(0.0f), (a == 0.0f) || (b == 0.0f));");
            --shader.scope;
            shader.AddLine("}");
            shader.AddLine("static inline float3 pica_mul(float3 a, float3 b) {");
            ++shader.scope;
            shader.AddLine("float3 p = a * b;");
            shader.AddLine("return select(p, float3(0.0f), (a == 0.0f) || (b == 0.0f));");
            --shader.scope;
            shader.AddLine("}");
            shader.AddLine("static inline float4 pica_mul(float4 a, float4 b) {");
            ++shader.scope;
            shader.AddLine("float4 p = a * b;");
            shader.AddLine("return select(p, float4(0.0f), (a == 0.0f) || (b == 0.0f));");
            --shader.scope;
            shader.AddLine("}");
            shader.AddNewLine();
        }

        auto wants_inline = [&](const Subroutine& sub) -> bool {
            if (!sub.labels.empty()) {
                return false;
            }
            const auto cit = sub_call_counts.find(std::make_pair(sub.begin, sub.end));
            const u32 calls = (cit != sub_call_counts.end()) ? cit->second : 0u;
            const u32 len = (sub.end > sub.begin) ? (sub.end - sub.begin) : 0u;
            return calls <= 1u || len <= 32u;
        };

        // Forward declarations
        for (const auto& [sub_ptr, _] : sub_bodies) {
            const char* qual = wants_inline(*sub_ptr) ? "static inline bool" : "static bool";
            shader.AddLine(
                "{} {}(thread PicaVSState& st, constant VSPicaUniformData& uniforms, "
                "thread const PicaVSInputs& v_in);",
                qual, sub_ptr->GetName());
        }
        shader.AddNewLine();

        // Emit definitions
        for (const auto& [sub_ptr, body] : sub_bodies) {
            const char* qual = wants_inline(*sub_ptr) ? "static inline bool" : "static bool";
            shader.AddLine(
                "{} {}(thread PicaVSState& st, constant VSPicaUniformData& uniforms, "
                "thread const PicaVSInputs& v_in) {{",
                qual, sub_ptr->GetName());
            shader.AddLine("{}", body);
            shader.AddLine("}");
            shader.AddNewLine();
        }

        shader.AddLine(
            "static inline void pica_exec_main(thread PicaVSState& st, "
            "constant VSPicaUniformData& uniforms, thread const PicaVSInputs& v_in) {");
        ++shader.scope;
        shader.AddLine("{}(st, uniforms, v_in);", main_sub.GetName());
        --shader.scope;
        shader.AddLine("}");
    }

    const std::set<Subroutine>& subroutines;
    const Pica::ProgramCode& program_code;
    const Pica::SwizzleData& swizzle_data;
    u32 main_offset;
    const RegGetter& inputreg_getter;
    const RegGetter& outputreg_getter;
    bool sanitize_mul;
    u16 used_input_mask{0};
    u16 used_tmp_mask{0};
    u16 used_out_mask{0};
    bool uses_addr{false};
    bool uses_cond{false};
    std::map<std::pair<u32, u32>, u32> sub_call_counts;
    ShaderWriter shader;
};

} // namespace

DecompiledVSProgram DecompileProgramMSLEx(const Pica::ProgramCode& program_code,
                                          const Pica::SwizzleData& swizzle_data, u32 main_offset,
                                          const RegGetter& inputreg_getter,
                                          const RegGetter& outputreg_getter, bool sanitize_mul) {
    try {
        ControlFlowAnalyzer analyzer(program_code, main_offset);
        auto subroutines = analyzer.MoveSubroutines();
        MSLGenerator gen(subroutines, program_code, swizzle_data, main_offset, inputreg_getter,
                         outputreg_getter, sanitize_mul);
        return gen.MoveResult();
    } catch (const DecompileFail& err) {
        LOG_DEBUG(Render, "Metal PICA VS decompile fallback: {}", err.what());
        return {};
    }
}

std::string DecompileProgramMSL(const Pica::ProgramCode& program_code,
                                const Pica::SwizzleData& swizzle_data, u32 main_offset,
                                const RegGetter& inputreg_getter,
                                const RegGetter& outputreg_getter, bool sanitize_mul) {
    return DecompileProgramMSLEx(program_code, swizzle_data, main_offset, inputreg_getter,
                                 outputreg_getter, sanitize_mul)
        .source;
}

} // namespace Metal::ShaderGen
