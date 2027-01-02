// SPDX-License-Identifier: GPL-2.0-or-later
// Pure-C++ Dynarmic A32 IR interpreter backend for HinokiCore on iOS.
// Uses Dynarmic::A32::Translate() + IR optimization passes to decode ARMv7,
// Thumb-2, VFPv3-D32, NEON, exclusives, CP15, and SVC into cached flat IR
// bytecode blocks executed without any executable JIT mappings or LocalDevVPN.

#include "HinokiIrInterpreter.h"

#include <cpu/common.h>
#include <cpu/disasm/functions.h>
#include <cpu/state.h>
#include <mem/functions.h>
#include <mem/ptr.h>
#include <util/log.h>

#include <dynarmic/backend/arm64/a32_jitstate.h>
#include <dynarmic/common/fp/fpcr.h>
#include <dynarmic/common/fp/fpsr.h>
#include <dynarmic/common/fp/op.h>
#include <dynarmic/common/fp/rounding_mode.h>
#include <dynarmic/common/u128.h>
#include <dynarmic/frontend/A32/a32_location_descriptor.h>
#include <dynarmic/frontend/A32/a32_types.h>
#include <dynarmic/frontend/A32/translate/a32_translate.h>
#include <dynarmic/interface/A32/a32.h>
#include <dynarmic/interface/A32/config.h>
#include <dynarmic/interface/A32/coprocessor.h>
#include <dynarmic/interface/exclusive_monitor.h>
#include <dynarmic/ir/basic_block.h>
#include <dynarmic/ir/cond.h>
#include <dynarmic/ir/microinstruction.h>
#include <dynarmic/ir/opcodes.h>
#include <dynarmic/ir/opt/passes.h>
#include <dynarmic/ir/terminal.h>
#include <dynarmic/ir/value.h>
#include <mcl/bit/bit_field.hpp>

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <cfenv>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <limits>
#include <memory>
#include <mutex>
#include <optional>
#include <thread>
#include <type_traits>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

#if defined(__aarch64__)
#include <arm_neon.h>
#endif

namespace neo_hinoki {

namespace {

using u8 = std::uint8_t;
using u16 = std::uint16_t;
using u32 = std::uint32_t;
using u64 = std::uint64_t;
using s8 = std::int8_t;
using s16 = std::int16_t;
using s32 = std::int32_t;
using s64 = std::int64_t;

namespace A32 = Dynarmic::A32;
namespace IR = Dynarmic::IR;
namespace FP = Dynarmic::FP;
namespace Opt = Dynarmic::Optimization;

// ------------------------------------------------------------------ 128-bit value container

struct alignas(16) Vec128 {
    u64 lo = 0;
    u64 hi = 0;

    static Vec128 zero() { return {0, 0}; }
    static Vec128 from_u64(u64 l, u64 h = 0) { return {l, h}; }

    template <typename T>
    inline T lane(size_t idx) const {
        static_assert(sizeof(T) <= 8);
        T out{};
        std::memcpy(&out, reinterpret_cast<const u8 *>(this) + idx * sizeof(T), sizeof(T));
        return out;
    }

    template <typename T>
    inline void set_lane(size_t idx, T val) {
        static_assert(sizeof(T) <= 8);
        std::memcpy(reinterpret_cast<u8 *>(this) + idx * sizeof(T), &val, sizeof(T));
    }

    std::array<u8, 16> bytes() const {
        std::array<u8, 16> out{};
        std::memcpy(out.data(), this, 16);
        return out;
    }

    static Vec128 from_bytes(const std::array<u8, 16> &b) {
        Vec128 v{};
        std::memcpy(&v, b.data(), 16);
        return v;
    }
};

// ------------------------------------------------------------------ Condition codes

inline bool eval_cond(IR::Cond cond, u32 cpsr_nzcv) {
    const bool N = (cpsr_nzcv & 0x80000000u) != 0;
    const bool Z = (cpsr_nzcv & 0x40000000u) != 0;
    const bool C = (cpsr_nzcv & 0x20000000u) != 0;
    const bool V = (cpsr_nzcv & 0x10000000u) != 0;
    switch (cond) {
    case IR::Cond::EQ: return Z;
    case IR::Cond::NE: return !Z;
    case IR::Cond::CS: return C;
    case IR::Cond::CC: return !C;
    case IR::Cond::MI: return N;
    case IR::Cond::PL: return !N;
    case IR::Cond::VS: return V;
    case IR::Cond::VC: return !V;
    case IR::Cond::HI: return C && !Z;
    case IR::Cond::LS: return !C || Z;
    case IR::Cond::GE: return N == V;
    case IR::Cond::LT: return N != V;
    case IR::Cond::GT: return !Z && (N == V);
    case IR::Cond::LE: return Z || (N != V);
    case IR::Cond::AL:
    case IR::Cond::NV:
        return true;
    }
    return true;
}

// ------------------------------------------------------------------ Scalar & saturation helpers

inline u32 nz_flags32(u32 r) {
    return (r & 0x80000000u) | (r == 0 ? 0x40000000u : 0u);
}

inline u32 nz_flags64(u64 r) {
    return ((r >> 32) & 0x80000000u) | (r == 0 ? 0x40000000u : 0u);
}

inline u32 pack_nzcv(bool n, bool z, bool c, bool v) {
    return (n ? 0x80000000u : 0u) | (z ? 0x40000000u : 0u) |
           (c ? 0x20000000u : 0u) | (v ? 0x10000000u : 0u);
}

inline u32 add32_flags(u32 a, u32 b, bool cin, u32 &flags_out) {
    const u64 full = static_cast<u64>(a) + static_cast<u64>(b) + (cin ? 1ull : 0ull);
    const u32 res = static_cast<u32>(full);
    const bool carry = (full >> 32) != 0;
    const bool overflow = (((~(a ^ b)) & (a ^ res)) >> 31) != 0;
    flags_out = pack_nzcv((res >> 31) != 0, res == 0, carry, overflow) |
                (carry ? 2u : 0u) | (overflow ? 1u : 0u);
    return res;
}

inline u64 add64_flags(u64 a, u64 b, bool cin, u32 &flags_out) {
    const __uint128_t full = static_cast<__uint128_t>(a) + static_cast<__uint128_t>(b) + (cin ? 1u : 0u);
    const u64 res = static_cast<u64>(full);
    const bool carry = (full >> 64) != 0;
    const bool overflow = (((~(a ^ b)) & (a ^ res)) >> 63) != 0;
    flags_out = pack_nzcv((res >> 63) != 0, res == 0, carry, overflow) |
                (carry ? 2u : 0u) | (overflow ? 1u : 0u);
    return res;
}

inline u32 sub32_flags(u32 a, u32 b, bool cin, u32 &flags_out) {
    // Dynarmic Sub32(a, b, carry_in) = a + ~b + carry_in (ARM SUB/SBC convention).
    return add32_flags(a, ~b, cin, flags_out);
}

inline u64 sub64_flags(u64 a, u64 b, bool cin, u32 &flags_out) {
    return add64_flags(a, ~b, cin, flags_out);
}

template <typename T>
inline T sat_add_s(T a, T b, bool &sat) {
    using W = std::conditional_t<sizeof(T) == 8, __int128, s64>;
    const W sum = static_cast<W>(a) + static_cast<W>(b);
    if (sum > static_cast<W>(std::numeric_limits<T>::max())) {
        sat = true;
        return std::numeric_limits<T>::max();
    }
    if (sum < static_cast<W>(std::numeric_limits<T>::min())) {
        sat = true;
        return std::numeric_limits<T>::min();
    }
    return static_cast<T>(sum);
}

template <typename T>
inline T sat_sub_s(T a, T b, bool &sat) {
    using W = std::conditional_t<sizeof(T) == 8, __int128, s64>;
    const W diff = static_cast<W>(a) - static_cast<W>(b);
    if (diff > static_cast<W>(std::numeric_limits<T>::max())) {
        sat = true;
        return std::numeric_limits<T>::max();
    }
    if (diff < static_cast<W>(std::numeric_limits<T>::min())) {
        sat = true;
        return std::numeric_limits<T>::min();
    }
    return static_cast<T>(diff);
}

template <typename T>
inline T sat_add_u(T a, T b, bool &sat) {
    using W = std::conditional_t<sizeof(T) == 8, unsigned __int128, u64>;
    const W sum = static_cast<W>(a) + static_cast<W>(b);
    if (sum > static_cast<W>(std::numeric_limits<T>::max())) {
        sat = true;
        return std::numeric_limits<T>::max();
    }
    return static_cast<T>(sum);
}

template <typename T>
inline T sat_sub_u(T a, T b, bool &sat) {
    if (a < b) {
        sat = true;
        return 0;
    }
    return static_cast<T>(a - b);
}

template <typename T>
inline T sqdmulh(T a, T b, bool round, bool &sat) {
    constexpr int bits = static_cast<int>(sizeof(T) * 8);
    const s64 prod = static_cast<s64>(a) * static_cast<s64>(b);
    const s64 min_val = std::numeric_limits<T>::min();
    if (a == min_val && b == min_val) {
        sat = true;
        return std::numeric_limits<T>::max();
    }
    const s64 doubled = prod * 2 + (round ? (1ll << (bits - 1)) : 0ll);
    return static_cast<T>(doubled >> bits);
}

inline u32 arm_ge_expand_bytes(bool g0, bool g1, bool g2, bool g3) {
    return (g0 ? 0x000000FFu : 0u) | (g1 ? 0x0000FF00u : 0u) |
           (g2 ? 0x00FF0000u : 0u) | (g3 ? 0xFF000000u : 0u);
}

inline u32 arm_ge_expand_halves(bool g0, bool g1) {
    return (g0 ? 0x0000FFFFu : 0u) | (g1 ? 0xFFFF0000u : 0u);
}

// ------------------------------------------------------------------ Floating-point helpers

template <typename F>
struct FpTraits;

template <>
struct FpTraits<float> {
    using Bits = u32;
    static constexpr u32 sign_mask = 0x80000000u;
    static constexpr u32 exp_mask = 0x7F800000u;
    static constexpr u32 frac_mask = 0x007FFFFFu;
    static constexpr u32 qnan_bit = 0x00400000u;
    static constexpr u32 default_nan = 0x7FC00000u;
};

template <>
struct FpTraits<double> {
    using Bits = u64;
    static constexpr u64 sign_mask = 0x8000000000000000ull;
    static constexpr u64 exp_mask = 0x7FF0000000000000ull;
    static constexpr u64 frac_mask = 0x000FFFFFFFFFFFFFull;
    static constexpr u64 qnan_bit = 0x0008000000000000ull;
    static constexpr u64 default_nan = 0x7FF8000000000000ull;
};

template <typename F>
inline typename FpTraits<F>::Bits fp_flush_in(typename FpTraits<F>::Bits bits, FP::FPCR fpcr, FP::FPSR &fpsr) {
    using T = FpTraits<F>;
    if (fpcr.FZ() && (bits & T::exp_mask) == 0 && (bits & T::frac_mask) != 0) {
        fpsr.IDC(true);
        return bits & T::sign_mask;
    }
    return bits;
}

template <typename F>
inline typename FpTraits<F>::Bits fp_flush_out(typename FpTraits<F>::Bits bits, FP::FPCR fpcr, FP::FPSR &fpsr) {
    using T = FpTraits<F>;
    if (fpcr.FZ() && (bits & T::exp_mask) == 0 && (bits & T::frac_mask) != 0) {
        fpsr.UFC(true);
        return bits & T::sign_mask;
    }
    return bits;
}

template <typename F>
inline bool fp_is_nan(typename FpTraits<F>::Bits b) {
    using T = FpTraits<F>;
    return (b & T::exp_mask) == T::exp_mask && (b & T::frac_mask) != 0;
}

template <typename F>
inline bool fp_is_snan(typename FpTraits<F>::Bits b) {
    using T = FpTraits<F>;
    return fp_is_nan<F>(b) && (b & T::qnan_bit) == 0;
}

template <typename F>
inline typename FpTraits<F>::Bits fp_process_nan(typename FpTraits<F>::Bits b, FP::FPCR fpcr, FP::FPSR &fpsr) {
    using T = FpTraits<F>;
    if (fp_is_snan<F>(b))
        fpsr.IOC(true);
    if (fpcr.DN())
        return T::default_nan;
    return b | T::qnan_bit;
}

template <typename F>
inline std::optional<typename FpTraits<F>::Bits> fp_process_nans(
    typename FpTraits<F>::Bits a, typename FpTraits<F>::Bits b, FP::FPCR fpcr, FP::FPSR &fpsr) {
    const bool a_nan = fp_is_nan<F>(a);
    const bool b_nan = fp_is_nan<F>(b);
    if (!a_nan && !b_nan)
        return std::nullopt;
    if (fp_is_snan<F>(a))
        return fp_process_nan<F>(a, fpcr, fpsr);
    if (fp_is_snan<F>(b))
        return fp_process_nan<F>(b, fpcr, fpsr);
    if (a_nan)
        return fp_process_nan<F>(a, fpcr, fpsr);
    return fp_process_nan<F>(b, fpcr, fpsr);
}

inline int host_fenv_mode(FP::RoundingMode rm) {
    switch (rm) {
    case FP::RoundingMode::ToNearest_TieEven: return FE_TONEAREST;
    case FP::RoundingMode::TowardsPlusInfinity: return FE_UPWARD;
    case FP::RoundingMode::TowardsMinusInfinity: return FE_DOWNWARD;
    case FP::RoundingMode::TowardsZero: return FE_TOWARDZERO;
    default: return FE_TONEAREST;
    }
}

struct ScopedRoundMode {
    int prev;
    bool changed;
    explicit ScopedRoundMode(FP::RoundingMode rm)
        : prev(FE_TONEAREST), changed(false) {
        const int want = host_fenv_mode(rm);
        if (want != FE_TONEAREST) {
            prev = std::fegetround();
            if (prev != want) {
                std::fesetround(want);
                changed = true;
            }
        }
    }
    ~ScopedRoundMode() {
        if (changed)
            std::fesetround(prev);
    }
};

template <typename F>
inline bool fp_fast_ok(typename FpTraits<F>::Bits b) {
    using T = FpTraits<F>;
    const auto exp = b & T::exp_mask;
    return exp != T::exp_mask && (exp != 0 || (b & T::frac_mask) == 0);
}

template <typename F, typename Op>
[[gnu::noinline]] typename FpTraits<F>::Bits fp_binop_slow(
    typename FpTraits<F>::Bits a_raw, typename FpTraits<F>::Bits b_raw,
    FP::FPCR fpcr, FP::FPSR &fpsr, Op op) {
    using Bits = typename FpTraits<F>::Bits;
    const Bits a = fp_flush_in<F>(a_raw, fpcr, fpsr);
    const Bits b = fp_flush_in<F>(b_raw, fpcr, fpsr);
    if (auto nan = fp_process_nans<F>(a, b, fpcr, fpsr))
        return *nan;
    ScopedRoundMode guard(fpcr.RMode());
    const F res = op(std::bit_cast<F>(a), std::bit_cast<F>(b));
    Bits r = std::bit_cast<Bits>(res);
    if (fp_is_nan<F>(r)) {
        fpsr.IOC(true);
        return FpTraits<F>::default_nan;
    }
    return fp_flush_out<F>(r, fpcr, fpsr);
}

template <typename F, bool CanUnderflowToZero = true, typename Op>
inline typename FpTraits<F>::Bits fp_binop(
    typename FpTraits<F>::Bits a_raw, typename FpTraits<F>::Bits b_raw,
    FP::FPCR fpcr, FP::FPSR &fpsr, Op op) {
    using Bits = typename FpTraits<F>::Bits;
    using T = FpTraits<F>;
    if (fpcr.RMode() == FP::RoundingMode::ToNearest_TieEven &&
        fp_fast_ok<F>(a_raw) && fp_fast_ok<F>(b_raw)) [[likely]] {
        const F res = op(std::bit_cast<F>(a_raw), std::bit_cast<F>(b_raw));
        const Bits r = std::bit_cast<Bits>(res);
        if (fp_fast_ok<F>(r)) [[likely]] {
            if constexpr (!CanUnderflowToZero) {
                return r;
            } else {
                if ((r & ~T::sign_mask) != 0 || (a_raw & ~T::sign_mask) == 0 || (b_raw & ~T::sign_mask) == 0) [[likely]]
                    return r;
            }
        }
    }
    return fp_binop_slow<F>(a_raw, b_raw, fpcr, fpsr, op);
}

template <typename F, bool NegOp1>
[[gnu::noinline]] typename FpTraits<F>::Bits fp_fma_slow(
    typename FpTraits<F>::Bits addend, typename FpTraits<F>::Bits op1, typename FpTraits<F>::Bits op2,
    FP::FPCR fpcr, FP::FPSR &fpsr) {
    using Bits = typename FpTraits<F>::Bits;
    if constexpr (NegOp1)
        return FP::FPMulSub<Bits>(addend, op1, op2, fpcr, fpsr);
    else
        return FP::FPMulAdd<Bits>(addend, op1, op2, fpcr, fpsr);
}

template <typename F, bool NegOp1>
inline typename FpTraits<F>::Bits fp_fma_fast(
    typename FpTraits<F>::Bits addend, typename FpTraits<F>::Bits op1, typename FpTraits<F>::Bits op2,
    FP::FPCR fpcr, FP::FPSR &fpsr) {
    using Bits = typename FpTraits<F>::Bits;
    using T = FpTraits<F>;
    if (fpcr.RMode() == FP::RoundingMode::ToNearest_TieEven &&
        fp_fast_ok<F>(addend) && fp_fast_ok<F>(op1) && fp_fast_ok<F>(op2)) [[likely]] {
        const Bits eff_op1 = NegOp1 ? (op1 ^ T::sign_mask) : op1;
        const F res = std::fma(std::bit_cast<F>(eff_op1), std::bit_cast<F>(op2), std::bit_cast<F>(addend));
        const Bits r = std::bit_cast<Bits>(res);
        if (fp_fast_ok<F>(r) && (r & ~T::sign_mask) != 0) [[likely]]
            return r;
    }
    return fp_fma_slow<F, NegOp1>(addend, op1, op2, fpcr, fpsr);
}

inline u32 fp_single_to_s32_fast(u32 a_raw, u8 fbits, FP::RoundingMode rm, FP::FPCR fpcr, FP::FPSR &fpsr) {
    if (fbits == 0 && rm == FP::RoundingMode::TowardsZero && fp_fast_ok<float>(a_raw)) [[likely]] {
        const float fa = std::bit_cast<float>(a_raw);
        if (fa >= -2147483648.0f && fa < 2147483648.0f) [[likely]]
            return static_cast<u32>(static_cast<s32>(fa));
    }
    return static_cast<u32>(FP::FPToFixed<u32>(32, a_raw, fbits, false, fpcr, rm, fpsr));
}

inline u32 fp_single_to_u32_fast(u32 a_raw, u8 fbits, FP::RoundingMode rm, FP::FPCR fpcr, FP::FPSR &fpsr) {
    if (fbits == 0 && rm == FP::RoundingMode::TowardsZero && fp_fast_ok<float>(a_raw)) [[likely]] {
        const float fa = std::bit_cast<float>(a_raw);
        if (fa >= 0.0f && fa < 4294967296.0f) [[likely]]
            return static_cast<u32>(fa);
    }
    return static_cast<u32>(FP::FPToFixed<u32>(32, a_raw, fbits, true, fpcr, rm, fpsr));
}

template <typename F>
inline typename FpTraits<F>::Bits fp_sqrt(typename FpTraits<F>::Bits a_raw, FP::FPCR fpcr, FP::FPSR &fpsr) {
    using Bits = typename FpTraits<F>::Bits;
    using T = FpTraits<F>;
    if (fpcr.RMode() == FP::RoundingMode::ToNearest_TieEven && fp_fast_ok<F>(a_raw) && (a_raw & T::sign_mask) == 0) [[likely]] {
        const Bits r = std::bit_cast<Bits>(std::sqrt(std::bit_cast<F>(a_raw)));
        if (fp_fast_ok<F>(r)) [[likely]]
            return r;
    }
    const Bits a = fp_flush_in<F>(a_raw, fpcr, fpsr);
    if (fp_is_nan<F>(a))
        return fp_process_nan<F>(a, fpcr, fpsr);
    const F fa = std::bit_cast<F>(a);
    if (fa < F(0)) {
        fpsr.IOC(true);
        return FpTraits<F>::default_nan;
    }
    ScopedRoundMode guard(fpcr.RMode());
    Bits r = std::bit_cast<Bits>(std::sqrt(fa));
    return fp_flush_out<F>(r, fpcr, fpsr);
}

template <typename F>
inline typename FpTraits<F>::Bits fp_minmax(
    typename FpTraits<F>::Bits a_raw, typename FpTraits<F>::Bits b_raw,
    bool is_max, bool numeric, FP::FPCR fpcr, FP::FPSR &fpsr) {
    using Bits = typename FpTraits<F>::Bits;
    using T = FpTraits<F>;
    const Bits a = fp_flush_in<F>(a_raw, fpcr, fpsr);
    const Bits b = fp_flush_in<F>(b_raw, fpcr, fpsr);
    const bool a_nan = fp_is_nan<F>(a);
    const bool b_nan = fp_is_nan<F>(b);
    if (numeric) {
        if (a_nan && !fp_is_snan<F>(a) && !b_nan) return b;
        if (b_nan && !fp_is_snan<F>(b) && !a_nan) return a;
    }
    if (auto nan = fp_process_nans<F>(a, b, fpcr, fpsr))
        return *nan;
    const F fa = std::bit_cast<F>(a);
    const F fb = std::bit_cast<F>(b);
    if (fa == fb) {
        // Distinguish +0.0 vs -0.0
        const bool a_neg = (a & T::sign_mask) != 0;
        const bool b_neg = (b & T::sign_mask) != 0;
        if (a_neg != b_neg)
            return is_max ? (a_neg ? b : a) : (a_neg ? a : b);
        return a;
    }
    return (is_max ? (fa > fb) : (fa < fb)) ? a : b;
}

template <typename F>
inline typename FpTraits<F>::Bits fp_mulx(
    typename FpTraits<F>::Bits a_raw, typename FpTraits<F>::Bits b_raw,
    FP::FPCR fpcr, FP::FPSR &fpsr) {
    using Bits = typename FpTraits<F>::Bits;
    using T = FpTraits<F>;
    const Bits a = fp_flush_in<F>(a_raw, fpcr, fpsr);
    const Bits b = fp_flush_in<F>(b_raw, fpcr, fpsr);
    if (auto nan = fp_process_nans<F>(a, b, fpcr, fpsr))
        return *nan;
    const F fa = std::bit_cast<F>(a);
    const F fb = std::bit_cast<F>(b);
    if ((std::isinf(fa) && fb == F(0)) || (std::isinf(fb) && fa == F(0))) {
        const Bits sign = (a ^ b) & T::sign_mask;
        return std::bit_cast<Bits>(F(2)) | sign;
    }
    ScopedRoundMode guard(fpcr.RMode());
    return fp_flush_out<F>(std::bit_cast<Bits>(fa * fb), fpcr, fpsr);
}

template <typename F>
inline u32 fp_compare_nzcv(
    typename FpTraits<F>::Bits a_raw, typename FpTraits<F>::Bits b_raw,
    bool exc_on_qnan, FP::FPCR fpcr, FP::FPSR &fpsr) {
    using Bits = typename FpTraits<F>::Bits;
    const Bits a = fp_flush_in<F>(a_raw, fpcr, fpsr);
    const Bits b = fp_flush_in<F>(b_raw, fpcr, fpsr);
    if (fp_is_nan<F>(a) || fp_is_nan<F>(b)) {
        if (exc_on_qnan || fp_is_snan<F>(a) || fp_is_snan<F>(b))
            fpsr.IOC(true);
        return 0x30000000u; // C=1, V=1 (unordered)
    }
    const F fa = std::bit_cast<F>(a);
    const F fb = std::bit_cast<F>(b);
    if (fa == fb) return 0x60000000u; // Z=1, C=1
    if (fa < fb)  return 0x80000000u; // N=1
    return 0x20000000u;               // C=1
}

template <typename F, typename IntT>
inline typename FpTraits<F>::Bits fp_fixed_to_fp(
    IntT val, u8 fbits, FP::RoundingMode rm, FP::FPCR fpcr, FP::FPSR &fpsr) {
    using Bits = typename FpTraits<F>::Bits;
    if (fbits == 0 && rm == FP::RoundingMode::ToNearest_TieEven) [[likely]] {
        return std::bit_cast<Bits>(static_cast<F>(val));
    }
    ScopedRoundMode guard(rm);
    const double scaled = std::ldexp(static_cast<double>(val), -static_cast<int>(fbits));
    const F res = static_cast<F>(scaled);
    return fp_flush_out<F>(std::bit_cast<Bits>(res), fpcr, fpsr);
}

#if defined(__aarch64__)
namespace neon {

inline uint8x16_t as_u8(const Vec128 &v) { return std::bit_cast<uint8x16_t>(v); }
inline int8x16_t  as_s8(const Vec128 &v) { return std::bit_cast<int8x16_t>(v); }
inline uint16x8_t as_u16(const Vec128 &v) { return std::bit_cast<uint16x8_t>(v); }
inline int16x8_t  as_s16(const Vec128 &v) { return std::bit_cast<int16x8_t>(v); }
inline uint32x4_t as_u32(const Vec128 &v) { return std::bit_cast<uint32x4_t>(v); }
inline int32x4_t  as_s32(const Vec128 &v) { return std::bit_cast<int32x4_t>(v); }
inline uint64x2_t as_u64(const Vec128 &v) { return std::bit_cast<uint64x2_t>(v); }
inline int64x2_t  as_s64(const Vec128 &v) { return std::bit_cast<int64x2_t>(v); }
inline float32x4_t as_f32(const Vec128 &v) { return std::bit_cast<float32x4_t>(v); }
inline float64x2_t as_f64(const Vec128 &v) { return std::bit_cast<float64x2_t>(v); }

template <typename T>
inline Vec128 from(T v) { return std::bit_cast<Vec128>(v); }

inline bool diff_any_u8(uint8x16_t a, uint8x16_t b) {
    return vmaxvq_u32(vreinterpretq_u32_u8(veorq_u8(a, b))) != 0;
}

inline bool fp32x4_all_fast_ok(uint32x4_t b) {
    const uint32x4_t exp = vandq_u32(b, vdupq_n_u32(0x7F800000u));
    const uint32x4_t is_inf_nan = vceqq_u32(exp, vdupq_n_u32(0x7F800000u));
    const uint32x4_t is_zero_exp = vceqq_u32(exp, vdupq_n_u32(0u));
    const uint32x4_t has_frac = vcgtq_u32(vandq_u32(b, vdupq_n_u32(0x007FFFFFu)), vdupq_n_u32(0u));
    return vmaxvq_u32(vorrq_u32(is_inf_nan, vandq_u32(is_zero_exp, has_frac))) == 0;
}

template <bool CanUnderflowToZero, typename ScalarOp>
[[gnu::noinline]] Vec128 fp32x4_binop_slow(const Vec128 &a, const Vec128 &b, FP::FPCR fpcr, FP::FPSR &fpsr, ScalarOp fb) {
    Vec128 out{};
    for (size_t i = 0; i < 4; ++i)
        out.set_lane<u32>(i, fp_binop<float, CanUnderflowToZero>(a.lane<u32>(i), b.lane<u32>(i), fpcr, fpsr, fb));
    return out;
}

template <bool CanUnderflowToZero, typename SimdOp, typename ScalarOp>
inline Vec128 fp32x4_binop(const Vec128 &a, const Vec128 &b, FP::FPCR fpcr, FP::FPSR &fpsr, SimdOp sop, ScalarOp fb) {
    const uint32x4_t ua = as_u32(a), ub = as_u32(b);
    if (fpcr.RMode() == FP::RoundingMode::ToNearest_TieEven &&
        fp32x4_all_fast_ok(ua) && fp32x4_all_fast_ok(ub)) [[likely]] {
        const float32x4_t rf = sop(vreinterpretq_f32_u32(ua), vreinterpretq_f32_u32(ub));
        const uint32x4_t ur = vreinterpretq_u32_f32(rf);
        if (fp32x4_all_fast_ok(ur)) [[likely]] {
            if constexpr (!CanUnderflowToZero) {
                return from(ur);
            } else {
                const uint32x4_t mag_mask = vdupq_n_u32(0x7FFFFFFFu);
                const uint32x4_t rz = vceqq_u32(vandq_u32(ur, mag_mask), vdupq_n_u32(0u));
                const uint32x4_t az = vceqq_u32(vandq_u32(ua, mag_mask), vdupq_n_u32(0u));
                const uint32x4_t bz = vceqq_u32(vandq_u32(ub, mag_mask), vdupq_n_u32(0u));
                if (vmaxvq_u32(vbicq_u32(rz, vorrq_u32(az, bz))) == 0) [[likely]]
                    return from(ur);
            }
        }
    }
    return fp32x4_binop_slow<CanUnderflowToZero>(a, b, fpcr, fpsr, fb);
}

inline Vec128 fp32x4_fma(const Vec128 &a, const Vec128 &b, const Vec128 &c, FP::FPCR fpcr, FP::FPSR &fpsr) {
    const uint32x4_t ua = as_u32(a), ub = as_u32(b), uc = as_u32(c);
    if (fpcr.RMode() == FP::RoundingMode::ToNearest_TieEven &&
        fp32x4_all_fast_ok(ua) && fp32x4_all_fast_ok(ub) && fp32x4_all_fast_ok(uc)) [[likely]] {
        const uint32x4_t ur = vreinterpretq_u32_f32(
            vfmaq_f32(vreinterpretq_f32_u32(ua), vreinterpretq_f32_u32(ub), vreinterpretq_f32_u32(uc)));
        const uint32x4_t rz = vceqq_u32(vandq_u32(ur, vdupq_n_u32(0x7FFFFFFFu)), vdupq_n_u32(0u));
        if (fp32x4_all_fast_ok(ur) && vmaxvq_u32(rz) == 0) [[likely]]
            return from(ur);
    }
    Vec128 out{};
    for (size_t i = 0; i < 4; ++i)
        out.set_lane<u32>(i, fp_fma_fast<float, false>(a.lane<u32>(i), b.lane<u32>(i), c.lane<u32>(i), fpcr, fpsr));
    return out;
}

} // namespace neon
#endif

// ------------------------------------------------------------------ Vector (NEON) helpers

template <typename T, typename Fn>
inline Vec128 vec_unary(const Vec128 &a, Fn fn) {
    constexpr size_t N = 16 / sizeof(T);
    Vec128 out{};
    for (size_t i = 0; i < N; ++i)
        out.set_lane<T>(i, static_cast<T>(fn(a.lane<T>(i))));
    return out;
}

template <typename T, typename Fn>
inline Vec128 vec_binary(const Vec128 &a, const Vec128 &b, Fn fn) {
    constexpr size_t N = 16 / sizeof(T);
    Vec128 out{};
    for (size_t i = 0; i < N; ++i)
        out.set_lane<T>(i, static_cast<T>(fn(a.lane<T>(i), b.lane<T>(i))));
    return out;
}

template <typename T, typename Fn>
inline Vec128 vec_ternary(const Vec128 &a, const Vec128 &b, const Vec128 &c, Fn fn) {
    constexpr size_t N = 16 / sizeof(T);
    Vec128 out{};
    for (size_t i = 0; i < N; ++i)
        out.set_lane<T>(i, static_cast<T>(fn(a.lane<T>(i), b.lane<T>(i), c.lane<T>(i))));
    return out;
}

template <typename T>
inline Vec128 vec_broadcast(T val, bool lower_only) {
#if defined(__aarch64__)
    if constexpr (sizeof(T) == 1)
        return lower_only ? neon::from(vcombine_u8(vdup_n_u8(static_cast<u8>(val)), vdup_n_u8(0)))
                          : neon::from(vdupq_n_u8(static_cast<u8>(val)));
    else if constexpr (sizeof(T) == 2)
        return lower_only ? neon::from(vcombine_u16(vdup_n_u16(static_cast<u16>(val)), vdup_n_u16(0)))
                          : neon::from(vdupq_n_u16(static_cast<u16>(val)));
    else if constexpr (sizeof(T) == 4)
        return lower_only ? neon::from(vcombine_u32(vdup_n_u32(static_cast<u32>(val)), vdup_n_u32(0)))
                          : neon::from(vdupq_n_u32(static_cast<u32>(val)));
    else
        return lower_only ? Vec128::from_u64(static_cast<u64>(val), 0)
                          : Vec128::from_u64(static_cast<u64>(val), static_cast<u64>(val));
#else
    const size_t N = (lower_only ? 8 : 16) / sizeof(T);
    Vec128 out{};
    for (size_t i = 0; i < N; ++i)
        out.set_lane<T>(i, val);
    return out;
#endif
}

template <typename T>
inline Vec128 vec_deinterleave(const Vec128 &a, const Vec128 &b, bool odd, bool lower_only) {
#if defined(__aarch64__)
    if constexpr (sizeof(T) == 1) {
        if (lower_only) {
            uint8x8_t lo = odd ? vuzp2_u8(vget_low_u8(neon::as_u8(a)), vget_low_u8(neon::as_u8(b)))
                               : vuzp1_u8(vget_low_u8(neon::as_u8(a)), vget_low_u8(neon::as_u8(b)));
            return neon::from(vcombine_u8(lo, vdup_n_u8(0)));
        }
        return neon::from(odd ? vuzp2q_u8(neon::as_u8(a), neon::as_u8(b))
                              : vuzp1q_u8(neon::as_u8(a), neon::as_u8(b)));
    } else if constexpr (sizeof(T) == 2) {
        if (lower_only) {
            uint16x4_t lo = odd ? vuzp2_u16(vget_low_u16(neon::as_u16(a)), vget_low_u16(neon::as_u16(b)))
                                : vuzp1_u16(vget_low_u16(neon::as_u16(a)), vget_low_u16(neon::as_u16(b)));
            return neon::from(vcombine_u16(lo, vdup_n_u16(0)));
        }
        return neon::from(odd ? vuzp2q_u16(neon::as_u16(a), neon::as_u16(b))
                              : vuzp1q_u16(neon::as_u16(a), neon::as_u16(b)));
    } else if constexpr (sizeof(T) == 4) {
        if (lower_only) {
            uint32x2_t lo = odd ? vuzp2_u32(vget_low_u32(neon::as_u32(a)), vget_low_u32(neon::as_u32(b)))
                                : vuzp1_u32(vget_low_u32(neon::as_u32(a)), vget_low_u32(neon::as_u32(b)));
            return neon::from(vcombine_u32(lo, vdup_n_u32(0)));
        }
        return neon::from(odd ? vuzp2q_u32(neon::as_u32(a), neon::as_u32(b))
                              : vuzp1q_u32(neon::as_u32(a), neon::as_u32(b)));
    } else {
        return odd ? Vec128::from_u64(a.hi, b.hi) : Vec128::from_u64(a.lo, b.lo);
    }
#else
    const size_t half = (lower_only ? 8 : 16) / sizeof(T);
    Vec128 out{};
    for (size_t i = 0; i < half; ++i) {
        const size_t src_idx = i * 2 + (odd ? 1 : 0);
        const T val = (src_idx < half) ? a.lane<T>(src_idx) : b.lane<T>(src_idx - half);
        out.set_lane<T>(i, val);
    }
    return out;
#endif
}

template <typename T>
inline Vec128 vec_interleave(const Vec128 &a, const Vec128 &b, bool upper) {
#if defined(__aarch64__)
    if constexpr (sizeof(T) == 1)
        return neon::from(upper ? vzip2q_u8(neon::as_u8(a), neon::as_u8(b)) : vzip1q_u8(neon::as_u8(a), neon::as_u8(b)));
    else if constexpr (sizeof(T) == 2)
        return neon::from(upper ? vzip2q_u16(neon::as_u16(a), neon::as_u16(b)) : vzip1q_u16(neon::as_u16(a), neon::as_u16(b)));
    else if constexpr (sizeof(T) == 4)
        return neon::from(upper ? vzip2q_u32(neon::as_u32(a), neon::as_u32(b)) : vzip1q_u32(neon::as_u32(a), neon::as_u32(b)));
    else
        return upper ? Vec128::from_u64(a.hi, b.hi) : Vec128::from_u64(a.lo, b.lo);
#else
    constexpr size_t N = 16 / sizeof(T);
    constexpr size_t half = N / 2;
    const size_t base = upper ? half : 0;
    Vec128 out{};
    for (size_t i = 0; i < half; ++i) {
        out.set_lane<T>(i * 2, a.lane<T>(base + i));
        out.set_lane<T>(i * 2 + 1, b.lane<T>(base + i));
    }
    return out;
#endif
}

template <typename T>
inline Vec128 vec_transpose(const Vec128 &a, const Vec128 &b, bool part) {
#if defined(__aarch64__)
    if constexpr (sizeof(T) == 1)
        return neon::from(part ? vtrn2q_u8(neon::as_u8(a), neon::as_u8(b)) : vtrn1q_u8(neon::as_u8(a), neon::as_u8(b)));
    else if constexpr (sizeof(T) == 2)
        return neon::from(part ? vtrn2q_u16(neon::as_u16(a), neon::as_u16(b)) : vtrn1q_u16(neon::as_u16(a), neon::as_u16(b)));
    else if constexpr (sizeof(T) == 4)
        return neon::from(part ? vtrn2q_u32(neon::as_u32(a), neon::as_u32(b)) : vtrn1q_u32(neon::as_u32(a), neon::as_u32(b)));
    else
        return part ? Vec128::from_u64(a.hi, b.hi) : Vec128::from_u64(a.lo, b.lo);
#else
    constexpr size_t N = 16 / sizeof(T);
    Vec128 out{};
    for (size_t i = 0; i < N; i += 2) {
        out.set_lane<T>(i, a.lane<T>(i + (part ? 1 : 0)));
        out.set_lane<T>(i + 1, b.lane<T>(i + (part ? 1 : 0)));
    }
    return out;
#endif
}

template <typename T, typename Fn>
inline Vec128 vec_paired(const Vec128 &a, const Vec128 &b, bool lower_only, Fn fn) {
    const size_t half = (lower_only ? 8 : 16) / sizeof(T);
    Vec128 out{};
    for (size_t i = 0; i < half / 2; ++i)
        out.set_lane<T>(i, fn(a.lane<T>(i * 2), a.lane<T>(i * 2 + 1)));
    for (size_t i = 0; i < half / 2; ++i)
        out.set_lane<T>(half / 2 + i, fn(b.lane<T>(i * 2), b.lane<T>(i * 2 + 1)));
    return out;
}

template <typename NarrowT, typename WideT>
inline Vec128 vec_paired_add_widen(const Vec128 &a) {
#if defined(__aarch64__)
    if constexpr (std::is_same_v<NarrowT, s8>)  return neon::from(vpaddlq_s8(neon::as_s8(a)));
    else if constexpr (std::is_same_v<NarrowT, s16>) return neon::from(vpaddlq_s16(neon::as_s16(a)));
    else if constexpr (std::is_same_v<NarrowT, s32>) return neon::from(vpaddlq_s32(neon::as_s32(a)));
    else if constexpr (std::is_same_v<NarrowT, u8>)  return neon::from(vpaddlq_u8(neon::as_u8(a)));
    else if constexpr (std::is_same_v<NarrowT, u16>) return neon::from(vpaddlq_u16(neon::as_u16(a)));
    else return neon::from(vpaddlq_u32(neon::as_u32(a)));
#else
    constexpr size_t N = 16 / sizeof(WideT);
    Vec128 out{};
    for (size_t i = 0; i < N; ++i) {
        const WideT x = static_cast<WideT>(a.lane<NarrowT>(i * 2));
        const WideT y = static_cast<WideT>(a.lane<NarrowT>(i * 2 + 1));
        out.set_lane<WideT>(i, static_cast<WideT>(x + y));
    }
    return out;
#endif
}

template <typename SrcT, typename DstT>
inline Vec128 vec_widen_lower(const Vec128 &a) {
#if defined(__aarch64__)
    if constexpr (std::is_same_v<SrcT, s8>)  return neon::from(vmovl_s8(vget_low_s8(neon::as_s8(a))));
    else if constexpr (std::is_same_v<SrcT, s16>) return neon::from(vmovl_s16(vget_low_s16(neon::as_s16(a))));
    else if constexpr (std::is_same_v<SrcT, s32>) return neon::from(vmovl_s32(vget_low_s32(neon::as_s32(a))));
    else if constexpr (std::is_same_v<SrcT, u8>)  return neon::from(vmovl_u8(vget_low_u8(neon::as_u8(a))));
    else if constexpr (std::is_same_v<SrcT, u16>) return neon::from(vmovl_u16(vget_low_u16(neon::as_u16(a))));
    else return neon::from(vmovl_u32(vget_low_u32(neon::as_u32(a))));
#else
    constexpr size_t N = 16 / sizeof(DstT);
    Vec128 out{};
    for (size_t i = 0; i < N; ++i)
        out.set_lane<DstT>(i, static_cast<DstT>(a.lane<SrcT>(i)));
    return out;
#endif
}

template <typename SrcT, typename DstT>
inline Vec128 vec_mul_widen_lower(const Vec128 &a, const Vec128 &b) {
#if defined(__aarch64__)
    if constexpr (std::is_same_v<SrcT, s8>)  return neon::from(vmull_s8(vget_low_s8(neon::as_s8(a)), vget_low_s8(neon::as_s8(b))));
    else if constexpr (std::is_same_v<SrcT, s16>) return neon::from(vmull_s16(vget_low_s16(neon::as_s16(a)), vget_low_s16(neon::as_s16(b))));
    else if constexpr (std::is_same_v<SrcT, s32>) return neon::from(vmull_s32(vget_low_s32(neon::as_s32(a)), vget_low_s32(neon::as_s32(b))));
    else if constexpr (std::is_same_v<SrcT, u8>)  return neon::from(vmull_u8(vget_low_u8(neon::as_u8(a)), vget_low_u8(neon::as_u8(b))));
    else if constexpr (std::is_same_v<SrcT, u16>) return neon::from(vmull_u16(vget_low_u16(neon::as_u16(a)), vget_low_u16(neon::as_u16(b))));
    else return neon::from(vmull_u32(vget_low_u32(neon::as_u32(a)), vget_low_u32(neon::as_u32(b))));
#else
    constexpr size_t N = 16 / sizeof(DstT);
    Vec128 out{};
    for (size_t i = 0; i < N; ++i)
        out.set_lane<DstT>(i, static_cast<DstT>(static_cast<DstT>(a.lane<SrcT>(i)) * static_cast<DstT>(b.lane<SrcT>(i))));
    return out;
#endif
}

template <typename SrcT, typename DstT>
inline Vec128 vec_narrow_lower(const Vec128 &a) {
#if defined(__aarch64__)
    if constexpr (sizeof(SrcT) == 2) return neon::from(vcombine_u8(vmovn_u16(neon::as_u16(a)), vdup_n_u8(0)));
    else if constexpr (sizeof(SrcT) == 4) return neon::from(vcombine_u16(vmovn_u32(neon::as_u32(a)), vdup_n_u16(0)));
    else return neon::from(vcombine_u32(vmovn_u64(neon::as_u64(a)), vdup_n_u32(0)));
#else
    constexpr size_t N = 16 / sizeof(SrcT);
    Vec128 out{};
    for (size_t i = 0; i < N; ++i)
        out.set_lane<DstT>(i, static_cast<DstT>(a.lane<SrcT>(i)));
    return out;
#endif
}

template <typename SrcT, typename DstT>
inline Vec128 vec_sat_narrow_lower(const Vec128 &a, bool &sat) {
#if defined(__aarch64__)
    if constexpr (std::is_same_v<SrcT, s16> && std::is_same_v<DstT, s8>) {
        const int16x8_t va = neon::as_s16(a);
        const int8x8_t nar = vqmovn_s16(va);
        if (neon::diff_any_u8(vreinterpretq_u8_s16(vmovl_s8(nar)), vreinterpretq_u8_s16(va))) sat = true;
        return neon::from(vcombine_s8(nar, vdup_n_s8(0)));
    } else if constexpr (std::is_same_v<SrcT, s32> && std::is_same_v<DstT, s16>) {
        const int32x4_t va = neon::as_s32(a);
        const int16x4_t nar = vqmovn_s32(va);
        if (neon::diff_any_u8(vreinterpretq_u8_s32(vmovl_s16(nar)), vreinterpretq_u8_s32(va))) sat = true;
        return neon::from(vcombine_s16(nar, vdup_n_s16(0)));
    } else if constexpr (std::is_same_v<SrcT, s64> && std::is_same_v<DstT, s32>) {
        const int64x2_t va = neon::as_s64(a);
        const int32x2_t nar = vqmovn_s64(va);
        if (neon::diff_any_u8(vreinterpretq_u8_s64(vmovl_s32(nar)), vreinterpretq_u8_s64(va))) sat = true;
        return neon::from(vcombine_s32(nar, vdup_n_s32(0)));
    } else if constexpr (std::is_same_v<SrcT, s16> && std::is_same_v<DstT, u8>) {
        const int16x8_t va = neon::as_s16(a);
        const uint8x8_t nar = vqmovun_s16(va);
        if (neon::diff_any_u8(vreinterpretq_u8_u16(vmovl_u8(nar)), vreinterpretq_u8_s16(va))) sat = true;
        return neon::from(vcombine_u8(nar, vdup_n_u8(0)));
    } else if constexpr (std::is_same_v<SrcT, s32> && std::is_same_v<DstT, u16>) {
        const int32x4_t va = neon::as_s32(a);
        const uint16x4_t nar = vqmovun_s32(va);
        if (neon::diff_any_u8(vreinterpretq_u8_u32(vmovl_u16(nar)), vreinterpretq_u8_s32(va))) sat = true;
        return neon::from(vcombine_u16(nar, vdup_n_u16(0)));
    } else if constexpr (std::is_same_v<SrcT, s64> && std::is_same_v<DstT, u32>) {
        const int64x2_t va = neon::as_s64(a);
        const uint32x2_t nar = vqmovun_s64(va);
        if (neon::diff_any_u8(vreinterpretq_u8_u64(vmovl_u32(nar)), vreinterpretq_u8_s64(va))) sat = true;
        return neon::from(vcombine_u32(nar, vdup_n_u32(0)));
    } else if constexpr (std::is_same_v<SrcT, u16> && std::is_same_v<DstT, u8>) {
        const uint16x8_t va = neon::as_u16(a);
        const uint8x8_t nar = vqmovn_u16(va);
        if (neon::diff_any_u8(vreinterpretq_u8_u16(vmovl_u8(nar)), vreinterpretq_u8_u16(va))) sat = true;
        return neon::from(vcombine_u8(nar, vdup_n_u8(0)));
    } else if constexpr (std::is_same_v<SrcT, u32> && std::is_same_v<DstT, u16>) {
        const uint32x4_t va = neon::as_u32(a);
        const uint16x4_t nar = vqmovn_u32(va);
        if (neon::diff_any_u8(vreinterpretq_u8_u32(vmovl_u16(nar)), vreinterpretq_u8_u32(va))) sat = true;
        return neon::from(vcombine_u16(nar, vdup_n_u16(0)));
    } else {
        const uint64x2_t va = neon::as_u64(a);
        const uint32x2_t nar = vqmovn_u64(va);
        if (neon::diff_any_u8(vreinterpretq_u8_u64(vmovl_u32(nar)), vreinterpretq_u8_u64(va))) sat = true;
        return neon::from(vcombine_u32(nar, vdup_n_u32(0)));
    }
#else
    constexpr size_t N = 16 / sizeof(SrcT);
    Vec128 out{};
    for (size_t i = 0; i < N; ++i) {
        const SrcT v = a.lane<SrcT>(i);
        if constexpr (std::is_signed_v<SrcT> && std::is_unsigned_v<DstT>) {
            if (v < 0) {
                sat = true;
                out.set_lane<DstT>(i, 0);
            } else if (static_cast<u64>(v) > static_cast<u64>(std::numeric_limits<DstT>::max())) {
                sat = true;
                out.set_lane<DstT>(i, std::numeric_limits<DstT>::max());
            } else {
                out.set_lane<DstT>(i, static_cast<DstT>(v));
            }
        } else if constexpr (std::is_signed_v<SrcT>) {
            if (v > static_cast<SrcT>(std::numeric_limits<DstT>::max())) {
                sat = true;
                out.set_lane<DstT>(i, std::numeric_limits<DstT>::max());
            } else if (v < static_cast<SrcT>(std::numeric_limits<DstT>::min())) {
                sat = true;
                out.set_lane<DstT>(i, std::numeric_limits<DstT>::min());
            } else {
                out.set_lane<DstT>(i, static_cast<DstT>(v));
            }
        } else {
            if (v > static_cast<SrcT>(std::numeric_limits<DstT>::max())) {
                sat = true;
                out.set_lane<DstT>(i, std::numeric_limits<DstT>::max());
            } else {
                out.set_lane<DstT>(i, static_cast<DstT>(v));
            }
        }
    }
    return out;
#endif
}

template <typename T>
inline Vec128 vec_vshift(const Vec128 &a, const Vec128 &b, bool rounding, bool saturating, bool &sat) {
    constexpr size_t N = 16 / sizeof(T);
    constexpr int bits = static_cast<int>(sizeof(T) * 8);
    Vec128 out{};
    for (size_t i = 0; i < N; ++i) {
        const T val = a.lane<T>(i);
        const int shift = static_cast<int>(static_cast<s8>(b.lane<u8>(i * sizeof(T))));
        if (shift == 0) {
            out.set_lane<T>(i, val);
            continue;
        }
        if (shift > 0) {
            if (saturating) {
                if constexpr (std::is_signed_v<T>) {
                    const __int128 wide = static_cast<__int128>(val) << std::min(shift, 64);
                    const __int128 maxv = std::numeric_limits<T>::max();
                    const __int128 minv = std::numeric_limits<T>::min();
                    if (shift >= bits) {
                        if (val > 0) { sat = true; out.set_lane<T>(i, std::numeric_limits<T>::max()); }
                        else if (val < 0) { sat = true; out.set_lane<T>(i, std::numeric_limits<T>::min()); }
                        else out.set_lane<T>(i, 0);
                    } else if (wide > maxv) { sat = true; out.set_lane<T>(i, std::numeric_limits<T>::max()); }
                    else if (wide < minv) { sat = true; out.set_lane<T>(i, std::numeric_limits<T>::min()); }
                    else out.set_lane<T>(i, static_cast<T>(wide));
                } else {
                    const unsigned __int128 wide = static_cast<unsigned __int128>(val) << std::min(shift, 64);
                    const unsigned __int128 maxv = std::numeric_limits<T>::max();
                    if (shift >= bits) {
                        if (val != 0) { sat = true; out.set_lane<T>(i, std::numeric_limits<T>::max()); }
                        else out.set_lane<T>(i, 0);
                    } else if (wide > maxv) { sat = true; out.set_lane<T>(i, std::numeric_limits<T>::max()); }
                    else out.set_lane<T>(i, static_cast<T>(wide));
                }
            } else {
                out.set_lane<T>(i, (shift >= bits) ? T(0) : static_cast<T>(static_cast<std::make_unsigned_t<T>>(val) << shift));
            }
        } else {
            const int rsh = -shift;
            if (rsh >= bits) {
                if constexpr (std::is_signed_v<T>) {
                    if (rounding && rsh == bits) {
                        const bool round_bit = (val < 0);
                        out.set_lane<T>(i, static_cast<T>((val < 0 ? -1 : 0) + (round_bit ? 1 : 0)));
                    } else {
                        out.set_lane<T>(i, (val < 0 && !rounding) ? T(-1) : T(0));
                    }
                } else {
                    if (rounding && rsh == bits) {
                        const bool round_bit = (val >> (bits - 1)) != 0;
                        out.set_lane<T>(i, round_bit ? T(1) : T(0));
                    } else {
                        out.set_lane<T>(i, 0);
                    }
                }
            } else {
                const T shifted = static_cast<T>(val >> rsh);
                const bool round_bit = rounding && (((static_cast<std::make_unsigned_t<T>>(val) >> (rsh - 1)) & 1u) != 0);
                out.set_lane<T>(i, static_cast<T>(shifted + (round_bit ? 1 : 0)));
            }
        }
    }
    return out;
}

template <typename T>
inline Vec128 vec_sqshlu(const Vec128 &a, u8 shift, bool &sat) {
    using UT = std::make_unsigned_t<T>;
    constexpr size_t N = 16 / sizeof(T);
    constexpr int bits = static_cast<int>(sizeof(T) * 8);
    Vec128 out{};
    for (size_t i = 0; i < N; ++i) {
        const T val = a.lane<T>(i);
        if (val < 0) {
            sat = true;
            out.set_lane<UT>(i, 0);
        } else {
            const unsigned __int128 wide = static_cast<unsigned __int128>(static_cast<UT>(val)) << std::min<int>(shift, bits);
            if (shift >= bits && val > 0) {
                sat = true;
                out.set_lane<UT>(i, std::numeric_limits<UT>::max());
            } else if (wide > std::numeric_limits<UT>::max()) {
                sat = true;
                out.set_lane<UT>(i, std::numeric_limits<UT>::max());
            } else {
                out.set_lane<UT>(i, static_cast<UT>(wide));
            }
        }
    }
    return out;
}

inline u32 arm_urecpe_u32(u32 val) {
    if ((val & 0x80000000u) == 0)
        return 0xFFFFFFFFu;
    const u32 idx = (val >> 23) & 0xFFu;
    const u64 est = (0x80000000ull + (idx << 23)) + 0x400000ull;
    u64 q = (1ull << 62) / est;
    // Standard ARMv7 URECPE 8-bit table approximation:
    const u32 a = (val >> 23) & 0xFFu;
    const u32 b = (1u << 16) / (a * 2u + 1u);
    (void)q;
    return (b << 23) | 0x80000000u;
}

inline u32 arm_ursqrte_u32(u32 val) {
    if ((val & 0xC0000000u) == 0)
        return 0xFFFFFFFFu;
    const double x = static_cast<double>(val) / static_cast<double>(1ull << 32);
    const double inv_sqrt = 1.0 / std::sqrt(x);
    const u64 scaled = static_cast<u64>(inv_sqrt * static_cast<double>(1ull << 31));
    return static_cast<u32>(std::min<u64>(scaled, 0xFFFFFFFFull));
}

inline u8 poly_mul_8(u8 a, u8 b) {
    u8 r = 0;
    for (int i = 0; i < 8; ++i) {
        if (b & (1u << i))
            r ^= static_cast<u8>(a << i);
    }
    return r;
}

inline u16 poly_mul_long_8(u8 a, u8 b) {
    u16 r = 0;
    for (int i = 0; i < 8; ++i) {
        if (b & (1u << i))
            r ^= static_cast<u16>(static_cast<u16>(a) << i);
    }
    return r;
}

// ------------------------------------------------------------------ Compiled IR representation

enum class ArgKind : u8 {
    None = 0,
    Slot,
    ImmU64,
    A32Reg,
    A32ExtReg,
    Cond,
    CoprocInfo,
    TableSlots,
};

struct CompiledArg {
    union {
        u64 imm;
        std::array<u8, 8> coproc;
        std::array<u16, 4> table_slots;
    };
    u16 slot = 0;
    ArgKind kind = ArgKind::None;
    u8 table_count = 0;

    CompiledArg() : imm(0) {}
};
static_assert(sizeof(CompiledArg) == 16);

#if defined(__GNUC__) || defined(__clang__)
#define HINOKI_THREADED_DISPATCH 1
#else
#define HINOKI_THREADED_DISPATCH 0
#endif

enum class FastKind : u16 {
    Terminal = 0,
    Cold,

    // Context & Registers
    GetReg,
    SetReg,
    SetRegImm,
    GetExt32,
    SetExt32,
    SetExt32Imm,
    GetExt64,
    SetExt64,
    GetVecD,
    GetVecQ,
    SetVecD,
    SetVecQ,
    GetCFlag,
    SetCpsrNZCV,
    SetCpsrNZ,
    SetCpsrNZ_32,
    SetCheckBit,
    BXWritePC,
    UpdateUpper,
    PushRSB,

    // Pseudo-ops (unfused)
    GetCarry,
    GetOverflow,
    GetNZ32,
    GetNZCVAddSub,

    // Flag-free 32-bit & 64-bit ALU
    Add32_RR,
    Add32_RI,
    Sub32_RR,
    Sub32_RI,
    Sub32_IR,
    Mul32_RR,
    Mul32_RI,
    And32_RR,
    And32_RI,
    AndNot32_RR,
    AndNot32_RI,
    Or32_RR,
    Or32_RI,
    Eor32_RR,
    Eor32_RI,
    Not32_R,
    Add64_RR,
    Sub64_RR,
    Mul64_RR,

    // Flag-producing & Fused CPSR ALU
    Add32_Flags_RR,
    Add32_Flags_RI,
    Sub32_Flags_RR,
    Sub32_Flags_RI,
    Add32_SetNZCV_RR,
    Add32_SetNZCV_RI,
    Sub32_SetNZCV_RR,
    Sub32_SetNZCV_RI,
    Sub32_SetNZCV_IR,
    And32_SetNZ_RR,
    And32_SetNZ_RI,

    // Flag-free Shifts
    Lsl32_RI,
    Lsr32_RI,
    Asr32_RI,
    Ror32_RI,
    Lsl32_RR,
    Lsr32_RR,
    Asr32_RR,

    // Extends, Bit/Pack, CondSel
    ZeroExtB32,
    ZeroExtH32,
    SignExtB32,
    SignExtH32,
    SignExtW64,
    ZeroExtW64,
    Pack2x32To64,
    Lsw,
    Msw,
    IsZero32,
    Clz32,
    CondSel32_RR,

    // Memory Loads & Stores (direct, fused [base + imm32], or const addr)
    Load8_Off,
    Load16_Off,
    Load32_Off,
    Load64_Off,
    Store8_Off,
    Store16_Off,
    Store32_Off,
    Store64_Off,
    Store32_Imm,

    // Hot Scalar VFP32
    FPAdd32,
    FPSub32,
    FPMul32,
    FPMulAdd32,
    FPAbs32,
    FPNeg32,

    // Hot NEON 128-bit Vector
    VecZero,
    VecZeroUpper,
    VecAdd8,
    VecAdd16,
    VecAdd32,
    VecSub8,
    VecSub16,
    VecSub32,
    VecMul16,
    VecMul32,
    VecAnd,
    VecOr,
    VecEor,
    VecAndNot,
    VecFPAdd32,
    VecFPSub32,
    VecFPMul32,

    Count
};

struct FastOp {
#if HINOKI_THREADED_DISPATCH
    const void *handler;
#else
    u64 kind_pad;
#endif
    u16 dst;
    u16 a;
    union {
        u32 imm;
        struct {
            u16 b;
            u16 c;
        };
    };

    FastOp()
#if HINOKI_THREADED_DISPATCH
        : handler(nullptr)
#else
        : kind_pad(0)
#endif
        , dst(0)
        , a(0)
        , imm(0) {}
};
static_assert(sizeof(FastOp) == 16);

struct CompiledOp {
    IR::Opcode op = IR::Opcode::Void;
    u16 dst = 0;
    u8 argc = 0;
    u8 aux = 0; // Op-specific compile-time metadata (e.g. GetNZ/GetNZCV source width & producer)
    std::array<CompiledArg, 4> args{};
};

enum class TermKind : u8 {
    Invalid = 0,
    ReturnToDispatch,
    LinkBlock,
    LinkBlockFast,
    PopRSBHint,
    FastDispatchHint,
    If,
    CheckBit,
    CheckHalt,
    Interpret,
};

struct CompiledBlock;

struct RsbTarget {
    u64 loc = 0;
    mutable const CompiledBlock *linked = nullptr;
    mutable u32 linked_epoch = 0;
};

struct CompiledTerm {
    TermKind kind = TermKind::ReturnToDispatch;
    IR::Cond cond = IR::Cond::AL;
    bool upper_changed = false;
    u32 next_pc = 0;
    u32 next_upper = 0;
    u64 next_location = 0;
    u16 then_idx = 0;
    u16 else_idx = 0;
    mutable const CompiledBlock *linked = nullptr;
    mutable u32 linked_epoch = 0;
};

struct CompiledBlock {
    u64 location = 0;
    u64 end_location = 0;
    u32 pc_start = 0;
    u32 pc_end = 0;
    FP::FPCR fpcr{};
    FP::FPCR asimd_fpcr{};
    u32 end_upper = 0;
    u32 bx_upper_without_t = 0;
    bool end_upper_changed = false;
    IR::Cond entry_cond = IR::Cond::AL;
    bool has_cond_failed = false;
    bool cond_failed_upper_changed = false;
    u32 cond_failed_pc = 0;
    u32 cond_failed_upper = 0;
    u64 cond_failed_location = 0;
    mutable const CompiledBlock *cond_failed_linked = nullptr;
    mutable u32 cond_failed_epoch = 0;
    bool has_bx_write_pc = false;
    u16 num_slots = 1;
    std::vector<FastOp> fast_ops;
    std::vector<CompiledOp> cold_ops;
    std::vector<RsbTarget> rsb_targets;
    std::vector<CompiledTerm> terms;
    u16 root_term = 0;
};

// ------------------------------------------------------------------ Shared exclusive monitor & CP15

Dynarmic::ExclusiveMonitor &shared_interp_monitor() {
    static Dynarmic::ExclusiveMonitor monitor(MAX_CORE_COUNT);
    return monitor;
}

struct InterpCP15 {
    u32 tpidruro = 0;
    u32 tpidrurw = 0;
    u32 sctlr = 0;
    u32 dacr = 0;

    u32 *resolve_word(bool two, unsigned opc1, A32::CoprocReg crn, A32::CoprocReg crm, unsigned opc2) {
        if (opc1 == 0 && crm == A32::CoprocReg::C0) {
            if (crn == A32::CoprocReg::C13 && opc2 == 3) return &tpidruro;
            if (!two && crn == A32::CoprocReg::C13 && opc2 == 2) return &tpidrurw;
            if (!two && crn == A32::CoprocReg::C1 && opc2 == 0) return &sctlr;
            if (!two && crn == A32::CoprocReg::C3 && opc2 == 0) return &dacr;
        }
        return nullptr;
    }
};

// ------------------------------------------------------------------ Interpreter CPU class

class HinokiIrInterpreterCPU final : public CPUInterface {
    CPUState *parent;
    std::size_t core_id;
    std::size_t monitor_core_id;
    bool cpu_opt;

    Dynarmic::Backend::Arm64::A32JitState state{};
    InterpCP15 cp15{};
    bool check_bit = false;

    static constexpr u32 HALT_EXTERNAL = 1u;
    static constexpr u32 HALT_INTERNAL = 2u;
    static constexpr u32 HALT_INVALIDATE = 4u;

    std::atomic<u32> halt_flags{0};
    bool halted = false;
    bool break_ = false;
    bool svc_called = false;
    bool log_code = false;
    bool log_mem = false;
    bool wild_jump_logged = false;

    std::mutex invalidation_mutex;
    bool invalidate_all_pending = false;
    std::vector<std::pair<u32, u64>> invalid_ranges_pending;

    // Split SSA slot arrays: 8B scalars (4x L1D density), 4B flags, 16B NEON vectors.
    // Slot 0 is permanently reserved as zero across all three arrays.
    std::vector<u64> s_slots;
    std::vector<u32> f_slots;
    std::vector<Vec128> v_slots;

    static constexpr size_t RSB_SIZE = 16;
    static constexpr size_t RSB_MASK = RSB_SIZE - 1;
    std::array<u64, RSB_SIZE> rsb_loc{};
    std::array<const CompiledBlock *, RSB_SIZE> rsb_blk{};
    std::array<const RsbTarget *, RSB_SIZE> rsb_src{};
    std::array<u32, RSB_SIZE> rsb_epoch{};
    u32 rsb_ptr = 0;

    static constexpr size_t L1_SIZE = 2048;
    static constexpr size_t L1_MASK = L1_SIZE - 1;
    struct L1Entry {
        u64 key = 0;
        const CompiledBlock *blk = nullptr;
    };
    std::array<L1Entry, L1_SIZE> l1_cache{};
    std::unordered_map<u64, std::unique_ptr<CompiledBlock>> block_cache;
    u32 cache_epoch = 1;
    const void *const *dispatch_table = nullptr;

    static constexpr size_t MAX_CACHED_BLOCKS = 65536;

    struct TranslateCB final : A32::UserCallbacks {
        HinokiIrInterpreterCPU *self;
        explicit TranslateCB(HinokiIrInterpreterCPU *s) : self(s) {}

        std::optional<u32> MemoryReadCode(A32::VAddr addr) override {
            return self->read_code(addr);
        }
        u8 MemoryRead8(A32::VAddr addr) override { return self->mem_read<u8>(addr); }
        u16 MemoryRead16(A32::VAddr addr) override { return self->mem_read<u16>(addr); }
        u32 MemoryRead32(A32::VAddr addr) override { return self->mem_read<u32>(addr); }
        u64 MemoryRead64(A32::VAddr addr) override { return self->mem_read<u64>(addr); }
        void MemoryWrite8(A32::VAddr addr, u8 v) override { self->mem_write<u8>(addr, v); }
        void MemoryWrite16(A32::VAddr addr, u16 v) override { self->mem_write<u16>(addr, v); }
        void MemoryWrite32(A32::VAddr addr, u32 v) override { self->mem_write<u32>(addr, v); }
        void MemoryWrite64(A32::VAddr addr, u64 v) override { self->mem_write<u64>(addr, v); }
        bool MemoryWriteExclusive8(A32::VAddr a, u8 v, u8 e) override { return self->mem_write_excl<u8>(a, v, e); }
        bool MemoryWriteExclusive16(A32::VAddr a, u16 v, u16 e) override { return self->mem_write_excl<u16>(a, v, e); }
        bool MemoryWriteExclusive32(A32::VAddr a, u32 v, u32 e) override { return self->mem_write_excl<u32>(a, v, e); }
        bool MemoryWriteExclusive64(A32::VAddr a, u64 v, u64 e) override { return self->mem_write_excl<u64>(a, v, e); }
        void InterpreterFallback(A32::VAddr, size_t) override {}
        void CallSVC(u32 swi) override { self->handle_svc(swi); }
        void ExceptionRaised(u32 pc, A32::Exception ex) override { self->handle_exception(pc, ex); }
        void AddTicks(u64) override {}
        u64 GetTicksRemaining() override { return 1ull << 60; }
    };
    TranslateCB translate_cb;

    static void spin_hint() {
        thread_local u32 streak = 0;
        if ((++streak & 31u) == 0)
            std::this_thread::sleep_for(std::chrono::microseconds(20));
        else
            std::this_thread::yield();
    }

    [[gnu::noinline]] bool invalid_access(const char *access, u32 addr) {
        MemState &mem = *parent->mem;
        if (addr >= mem.host_page_size && is_valid_addr(mem, addr))
            return false;
        const u32 pc = get_pc();
        if (!mem.invalid_access_logged.test_and_set()) {
            LOG_ERROR("[Interpreter] Invalid {} at 0x{:x} by thread {} (pc 0x{:x})", access, addr, parent->thread_id, pc);
        }
        return true;
    }

    std::optional<u32> read_code(u32 addr) {
        if (addr < KiB(4)) {
            if (!wild_jump_logged) {
                wild_jump_logged = true;
                LOG_CRITICAL("[Interpreter] Thread {} jumped to null page 0x{:08X}; LR 0x{:08X}\n{}",
                             parent->thread_id, addr, get_lr(), save_context().description());
            }
            return std::nullopt;
        }
        MemState &mem = *parent->mem;
        if (addr >= mem.host_page_size && !is_valid_addr(mem, addr)) {
            if (!wild_jump_logged) {
                wild_jump_logged = true;
                LOG_CRITICAL("[Interpreter] Thread {} jumped to unmapped 0x{:08X}; LR 0x{:08X}\n{}",
                             parent->thread_id, addr, get_lr(), save_context().description());
            }
            return std::nullopt;
        }
        u32 insn = 0;
        std::memcpy(&insn, Ptr<u32>(addr).get(mem), sizeof(u32));
        return insn;
    }

    inline bool is_addr_valid_fast(const MemState &mem, u32 addr) const {
        if (addr < mem.host_page_size)
            return false;
        const u32 page_num = addr >> 12;
        const u32 word_idx = page_num >> 5;
        const auto &words = mem.allocator.words;
        if (word_idx >= words.size())
            return false;
        const u32 word = std::atomic_ref(const_cast<u32 &>(words[word_idx])).load(std::memory_order_relaxed);
        return (word & (0x80000000u >> (page_num & 31u))) == 0;
    }

    inline uint8_t *host_ptr_fast(const MemState &mem, u32 addr) const {
        return mem.use_page_table ? (mem.page_table[addr >> 12] + addr) : (mem.memory.get() + addr);
    }

    template <typename T>
    inline T mem_read(u32 addr) {
        const MemState &mem = *parent->mem;
        if (!is_addr_valid_fast(mem, addr)) [[unlikely]] {
            invalid_access("read", addr);
            return 0;
        }
        T val{};
        std::memcpy(&val, host_ptr_fast(mem, addr), sizeof(T));
        return val;
    }

    template <typename T>
    inline void mem_write(u32 addr, T val) {
        const MemState &mem = *parent->mem;
        if (!is_addr_valid_fast(mem, addr)) [[unlikely]] {
            invalid_access("write", addr);
            return;
        }
        std::memcpy(host_ptr_fast(mem, addr), &val, sizeof(T));
    }

    template <typename T>
    T mem_read_excl(u32 addr) {
        state.exclusive_state = 1;
        return shared_interp_monitor().ReadAndMark<T>(monitor_core_id, addr, [&]() -> T {
            return mem_read<T>(addr);
        });
    }

    template <typename T>
    bool mem_write_excl(u32 addr, T val, T expected) {
        if (invalid_access("exclusive write", addr))
            return false;
        return Ptr<T>(addr).atomic_compare_and_swap(*parent->mem, val, expected);
    }

    template <typename T>
    u32 do_excl_write(u32 addr, T val) {
        if (!state.exclusive_state)
            return 1u;
        state.exclusive_state = 0;
        const bool ok = shared_interp_monitor().DoExclusiveOperation<T>(
            monitor_core_id, addr, [&](T expected) -> bool {
                return mem_write_excl<T>(addr, val, expected);
            });
        return ok ? 0u : 1u;
    }

    void handle_svc(u32) {
        svc_called = true;
        halt_flags.fetch_or(HALT_INTERNAL, std::memory_order_release);
    }

    void handle_exception(u32 pc, A32::Exception exception) {
        switch (exception) {
        case A32::Exception::Breakpoint:
            break_ = true;
            halt_flags.fetch_or(HALT_INTERNAL, std::memory_order_release);
            set_pc(is_thumb_mode() ? (pc | 1u) : pc);
            break;
        case A32::Exception::NoExecuteFault:
            LOG_CRITICAL("[Interpreter] PC is 0x{:x}, stopping thread {}\n{}",
                         pc, parent->thread_id, save_context().description());
            [[fallthrough]];
        case A32::Exception::WaitForInterrupt:
            halted = true;
            halt_flags.fetch_or(HALT_INTERNAL, std::memory_order_release);
            break;
        case A32::Exception::WaitForEvent:
        case A32::Exception::Yield:
            spin_hint();
            break;
        case A32::Exception::PreloadDataWithIntentToWrite:
        case A32::Exception::PreloadData:
        case A32::Exception::PreloadInstruction:
        case A32::Exception::SendEvent:
        case A32::Exception::SendEventLocal:
            break;
        default: {
            static std::atomic<int> logged{0};
            if (logged.fetch_add(1, std::memory_order_relaxed) < 16) {
                LOG_WARN("[Interpreter] Exception {} at pc=0x{:X}",
                         static_cast<size_t>(exception), pc);
            }
            break;
        }
        }
    }

    void clear_l1() {
        for (auto &e : l1_cache) {
            e.key = 0;
            e.blk = nullptr;
        }
    }

    void bump_cache_epoch() {
        ++cache_epoch;
        if (cache_epoch == 0) {
            block_cache.clear();
            clear_l1();
            rsb_epoch.fill(0);
            cache_epoch = 1;
        }
    }

    [[gnu::noinline]] void perform_pending_invalidations() {
        if ((halt_flags.fetch_and(~HALT_INVALIDATE, std::memory_order_acq_rel) & HALT_INVALIDATE) == 0)
            return;
        bool clear_all = false;
        std::vector<std::pair<u32, u64>> ranges;
        {
            const std::lock_guard<std::mutex> lock(invalidation_mutex);
            clear_all = invalidate_all_pending;
            invalidate_all_pending = false;
            ranges.swap(invalid_ranges_pending);
        }
        if (clear_all) {
            block_cache.clear();
            clear_l1();
            bump_cache_epoch();
            return;
        }
        if (ranges.empty())
            return;
        bool erased_any = false;
        for (auto it = block_cache.begin(); it != block_cache.end();) {
            const CompiledBlock &b = *it->second;
            bool hit = false;
            for (const auto &[start, end] : ranges) {
                if (static_cast<u64>(b.pc_end) > start && static_cast<u64>(b.pc_start) < end) {
                    hit = true;
                    break;
                }
            }
            if (hit) {
                it = block_cache.erase(it);
                erased_any = true;
            } else {
                ++it;
            }
        }
        clear_l1();
        if (erased_any)
            bump_cache_epoch();
    }

    u16 lower_terminal(const IR::Terminal &term, u32 block_old_upper, std::vector<CompiledTerm> &out) {
        const u16 idx = static_cast<u16>(out.size());
        out.emplace_back();
        auto fill_next = [&](u64 next_loc) {
            const A32::LocationDescriptor next_desc{IR::LocationDescriptor{next_loc}};
            const u32 next_upper = static_cast<u32>(next_desc.SetSingleStepping(false).UniqueHash() >> 32) & ~2u;
            out[idx].next_location = next_loc;
            out[idx].next_pc = next_desc.PC();
            out[idx].next_upper = next_upper;
            out[idx].upper_changed = (next_upper != block_old_upper);
        };
        if (boost::get<IR::Term::Invalid>(&term)) {
            out[idx].kind = TermKind::Invalid;
        } else if (boost::get<IR::Term::ReturnToDispatch>(&term)) {
            out[idx].kind = TermKind::ReturnToDispatch;
        } else if (auto *lb = boost::get<IR::Term::LinkBlock>(&term)) {
            out[idx].kind = TermKind::LinkBlock;
            fill_next(lb->next.Value());
        } else if (auto *lbf = boost::get<IR::Term::LinkBlockFast>(&term)) {
            out[idx].kind = TermKind::LinkBlockFast;
            fill_next(lbf->next.Value());
        } else if (boost::get<IR::Term::PopRSBHint>(&term)) {
            out[idx].kind = TermKind::PopRSBHint;
        } else if (boost::get<IR::Term::FastDispatchHint>(&term)) {
            out[idx].kind = TermKind::FastDispatchHint;
        } else if (auto *interp = boost::get<IR::Term::Interpret>(&term)) {
            out[idx].kind = TermKind::Interpret;
            fill_next(interp->next.Value());
        } else if (auto *it = boost::get<IR::Term::If>(&term)) {
            const u16 t = lower_terminal(it->then_, block_old_upper, out);
            const u16 e = lower_terminal(it->else_, block_old_upper, out);
            out[idx].kind = TermKind::If;
            out[idx].cond = it->if_;
            out[idx].then_idx = t;
            out[idx].else_idx = e;
        } else if (auto *cb = boost::get<IR::Term::CheckBit>(&term)) {
            const u16 t = lower_terminal(cb->then_, block_old_upper, out);
            const u16 e = lower_terminal(cb->else_, block_old_upper, out);
            out[idx].kind = TermKind::CheckBit;
            out[idx].then_idx = t;
            out[idx].else_idx = e;
        } else if (auto *ch = boost::get<IR::Term::CheckHalt>(&term)) {
            const u16 e = lower_terminal(ch->else_, block_old_upper, out);
            out[idx].kind = TermKind::CheckHalt;
            out[idx].else_idx = e;
        }
        return idx;
    }

    CompiledArg lower_arg(const IR::Value &val,
                          const std::unordered_map<const IR::Inst *, u16> &inst_slot) {
        CompiledArg a{};
        if (val.IsEmpty())
            return a;
        if (!val.IsImmediate()) {
            const IR::Inst *inst = val.GetInstRecursive();
            if (inst && inst->GetOpcode() == IR::Opcode::VectorTable) {
                a.kind = ArgKind::TableSlots;
                a.table_slots = {};
                u8 cnt = 0;
                for (size_t i = 0; i < 4; ++i) {
                    const IR::Value tv = inst->GetArg(i);
                    if (tv.IsEmpty() || tv.GetType() == IR::Type::Void)
                        break;
                    if (!tv.IsImmediate()) {
                        auto it = inst_slot.find(tv.GetInstRecursive());
                        if (it != inst_slot.end())
                            a.table_slots[cnt++] = it->second;
                    }
                }
                a.table_count = cnt;
                return a;
            }
            a.kind = ArgKind::Slot;
            auto it = inst_slot.find(inst);
            a.slot = (it != inst_slot.end()) ? it->second : 0;
            return a;
        }
        switch (val.GetType()) {
        case IR::Type::U1:
            a.kind = ArgKind::ImmU64;
            a.imm = val.GetU1() ? 1ull : 0ull;
            break;
        case IR::Type::U8:
            a.kind = ArgKind::ImmU64;
            a.imm = val.GetU8();
            break;
        case IR::Type::U16:
            a.kind = ArgKind::ImmU64;
            a.imm = val.GetU16();
            break;
        case IR::Type::U32:
            a.kind = ArgKind::ImmU64;
            a.imm = val.GetU32();
            break;
        case IR::Type::U64:
            a.kind = ArgKind::ImmU64;
            a.imm = val.GetU64();
            break;
        case IR::Type::A32Reg:
            a.kind = ArgKind::A32Reg;
            a.imm = static_cast<u64>(val.GetA32RegRef());
            break;
        case IR::Type::A32ExtReg:
            a.kind = ArgKind::A32ExtReg;
            a.imm = static_cast<u64>(val.GetA32ExtRegRef());
            break;
        case IR::Type::Cond:
            a.kind = ArgKind::Cond;
            a.imm = static_cast<u64>(val.GetCond());
            break;
        case IR::Type::CoprocInfo:
            a.kind = ArgKind::CoprocInfo;
            a.coproc = val.GetCoprocInfo();
            break;
        case IR::Type::NZCVFlags:
        case IR::Type::AccType:
        default:
            a.kind = ArgKind::ImmU64;
            a.imm = 0;
            break;
        }
        return a;
    }

    inline FastOp make_fast_op(FastKind kind, u16 dst = 0, u16 a = 0, u32 imm = 0) const {
        FastOp f{};
#if HINOKI_THREADED_DISPATCH
        f.handler = dispatch_table[static_cast<size_t>(kind)];
#else
        f.kind_pad = static_cast<u64>(kind);
#endif
        f.dst = dst;
        f.a = a;
        f.imm = imm;
        return f;
    }

    inline FastOp make_fast_op_abc(FastKind kind, u16 dst, u16 a, u16 b, u16 c = 0) const {
        FastOp f{};
#if HINOKI_THREADED_DISPATCH
        f.handler = dispatch_table[static_cast<size_t>(kind)];
#else
        f.kind_pad = static_cast<u64>(kind);
#endif
        f.dst = dst;
        f.a = a;
        f.b = b;
        f.c = c;
        return f;
    }

    [[gnu::noinline]] const CompiledBlock *get_or_compile(u64 loc_hash) {
        const size_t l1_idx = (static_cast<size_t>(loc_hash >> 1) ^ static_cast<size_t>(loc_hash >> 13)) & L1_MASK;
        if (l1_cache[l1_idx].blk && l1_cache[l1_idx].key == loc_hash)
            return l1_cache[l1_idx].blk;

        auto it = block_cache.find(loc_hash);
        if (it != block_cache.end()) {
            l1_cache[l1_idx] = {loc_hash, it->second.get()};
            return it->second.get();
        }

        if (block_cache.size() >= MAX_CACHED_BLOCKS) {
            block_cache.clear();
            clear_l1();
            bump_cache_epoch();
        }

        const A32::LocationDescriptor desc{IR::LocationDescriptor{loc_hash}};
        const A32::TranslationOptions opts{A32::ArchVersion::v7, false, true};
        IR::Block ir_block = A32::Translate(desc, &translate_cb, opts);

        Opt::PolyfillPass(ir_block, {.sha256 = true, .vector_multiply_widen = false});
        if (cpu_opt) {
            Opt::A32GetSetElimination(ir_block, {.convert_nzc_to_nz = true});
            Opt::DeadCodeElimination(ir_block);
            Opt::A32ConstantMemoryReads(ir_block, &translate_cb);
            Opt::ConstantPropagation(ir_block);
            Opt::DeadCodeElimination(ir_block);
        }
        Opt::IdentityRemovalPass(ir_block);

        auto cb = std::make_unique<CompiledBlock>();
        const A32::LocationDescriptor start_desc{ir_block.Location()};
        const A32::LocationDescriptor end_desc{ir_block.EndLocation()};
        const u32 old_upper = static_cast<u32>(start_desc.SetSingleStepping(false).UniqueHash() >> 32);
        const u32 end_upper_raw = static_cast<u32>(end_desc.SetSingleStepping(false).UniqueHash() >> 32);

        cb->location = ir_block.Location().Value();
        cb->end_location = ir_block.EndLocation().Value();
        cb->pc_start = start_desc.PC();
        cb->pc_end = end_desc.PC();
        cb->fpcr = FP::FPCR{start_desc.FPSCR().Value()};
        cb->asimd_fpcr = cb->fpcr.ASIMDStandardValue();
        cb->end_upper = end_upper_raw & ~2u;
        cb->end_upper_changed = (cb->end_upper != old_upper);
        cb->bx_upper_without_t = end_upper_raw & 0xFFFFFFFCu;
        cb->entry_cond = ir_block.GetCondition();
        cb->has_cond_failed = ir_block.HasConditionFailedLocation();
        if (cb->has_cond_failed) {
            const A32::LocationDescriptor cf_desc{ir_block.ConditionFailedLocation()};
            cb->cond_failed_location = ir_block.ConditionFailedLocation().Value();
            cb->cond_failed_pc = cf_desc.PC();
            cb->cond_failed_upper = static_cast<u32>(cf_desc.SetSingleStepping(false).UniqueHash() >> 32) & ~2u;
            cb->cond_failed_upper_changed = (cb->cond_failed_upper != old_upper);
        }

        // Flatten active instructions so pre-scans and adjacent fusions can index directly.
        std::vector<const IR::Inst *> insts;
        insts.reserve(ir_block.size());
        for (const IR::Inst &inst : ir_block) {
            const IR::Opcode op = inst.GetOpcode();
            if (op == IR::Opcode::Void || op == IR::Opcode::VectorTable)
                continue;
            if (op == IR::Opcode::A32BXWritePC)
                cb->has_bx_write_pc = true;
            insts.push_back(&inst);
        }

        auto try_imm32 = [](const IR::Value &val, u32 &out_imm) -> bool {
            if (!val.IsImmediate())
                return false;
            switch (val.GetType()) {
            case IR::Type::U1:  out_imm = val.GetU1() ? 1u : 0u; return true;
            case IR::Type::U8:  out_imm = val.GetU8(); return true;
            case IR::Type::U16: out_imm = val.GetU16(); return true;
            case IR::Type::U32: out_imm = val.GetU32(); return true;
            default: return false;
            }
        };

        // Pre-scan 1: identify instructions whose f_slots[] flags are actually consumed.
        std::unordered_set<const IR::Inst *> needs_flags;
        for (const IR::Inst *inst : insts) {
            const IR::Opcode op = inst->GetOpcode();
            if (op == IR::Opcode::GetCarryFromOp || op == IR::Opcode::GetOverflowFromOp ||
                op == IR::Opcode::GetGEFromOp || op == IR::Opcode::GetNZCVFromOp) {
                const IR::Value a0 = inst->GetArg(0);
                if (!a0.IsImmediate() && !a0.IsEmpty())
                    needs_flags.insert(a0.GetInstRecursive());
            }
        }

        // Pre-scan 2: fuse single-use flag-free Add32(base, imm32, 0) into Load/Store_Off.
        struct FusedAddr {
            const IR::Inst *base = nullptr;
            u32 offset = 0;
        };
        std::unordered_set<const IR::Inst *> fused_skip;
        std::unordered_map<const IR::Inst *, FusedAddr> fused_mem_addr;
        for (const IR::Inst *inst : insts) {
            const IR::Opcode op = inst->GetOpcode();
            const bool is_read = (op == IR::Opcode::A32ReadMemory8 || op == IR::Opcode::A32ReadMemory16 ||
                                  op == IR::Opcode::A32ReadMemory32 || op == IR::Opcode::A32ReadMemory64);
            const bool is_write = (op == IR::Opcode::A32WriteMemory8 || op == IR::Opcode::A32WriteMemory16 ||
                                   op == IR::Opcode::A32WriteMemory32 || op == IR::Opcode::A32WriteMemory64);
            if (!is_read && !is_write)
                continue;
            if (is_write) {
                const IR::Value v = inst->GetArg(2);
                if (v.IsImmediate()) {
                    u64 iv = 1;
                    switch (v.GetType()) {
                    case IR::Type::U8:  iv = v.GetU8(); break;
                    case IR::Type::U16: iv = v.GetU16(); break;
                    case IR::Type::U32: iv = v.GetU32(); break;
                    case IR::Type::U64: iv = v.GetU64(); break;
                    default: iv = 1; break;
                    }
                    if (iv != 0)
                        continue;
                }
            }
            const IR::Value va = inst->GetArg(1);
            if (va.IsImmediate() || va.IsEmpty())
                continue;
            const IR::Inst *add = va.GetInstRecursive();
            if (!add || add->GetOpcode() != IR::Opcode::Add32)
                continue;
            if (add->UseCount() != 1 || add->HasAssociatedPseudoOperation() || needs_flags.contains(add))
                continue;
            if (is_write) {
                const IR::Value v = inst->GetArg(2);
                if (!v.IsImmediate() && !v.IsEmpty() && v.GetInstRecursive() == add)
                    continue;
            }
            const IR::Value c = add->GetArg(2);
            if (!c.IsImmediate() || c.GetType() != IR::Type::U1 || c.GetU1())
                continue;
            const IR::Value a0 = add->GetArg(0);
            const IR::Value a1 = add->GetArg(1);
            u32 off = 0;
            const IR::Inst *base = nullptr;
            if (!a0.IsImmediate() && !a0.IsEmpty() && try_imm32(a1, off)) {
                base = a0.GetInstRecursive();
            } else if (!a1.IsImmediate() && !a1.IsEmpty() && try_imm32(a0, off)) {
                base = a1.GetInstRecursive();
            } else {
                continue;
            }
            if (!base || base->GetOpcode() == IR::Opcode::Void || base->GetOpcode() == IR::Opcode::VectorTable)
                continue;
            fused_skip.insert(add);
            fused_mem_addr.emplace(inst, FusedAddr{base, off});
        }

        std::unordered_map<const IR::Inst *, u16> inst_slot;
        inst_slot.reserve(insts.size() + 4);
        cb->fast_ops.reserve(insts.size() + 1);
        u16 next_slot = 1; // slot 0 reserved as zero

        auto alloc_slot = [&](const IR::Inst *inst) -> u16 {
            if (inst->GetType() != IR::Type::Void || inst->HasAssociatedPseudoOperation()) {
                const u16 s = next_slot++;
                inst_slot[inst] = s;
                return s;
            }
            return 0;
        };

        auto try_real_slot = [&](const IR::Value &val, u16 &out_slot) -> bool {
            if (val.IsEmpty() || val.IsImmediate())
                return false;
            auto sit = inst_slot.find(val.GetInstRecursive());
            if (sit == inst_slot.end())
                return false;
            out_slot = sit->second;
            return true;
        };

        auto try_slot = [&](const IR::Value &val, u16 &out_slot) -> bool {
            if (val.IsEmpty())
                return false;
            if (!val.IsImmediate()) {
                auto sit = inst_slot.find(val.GetInstRecursive());
                if (sit == inst_slot.end())
                    return false;
                out_slot = sit->second;
                return true;
            }
            switch (val.GetType()) {
            case IR::Type::U1:  if (!val.GetU1())      { out_slot = 0; return true; } break;
            case IR::Type::U8:  if (val.GetU8() == 0)  { out_slot = 0; return true; } break;
            case IR::Type::U16: if (val.GetU16() == 0) { out_slot = 0; return true; } break;
            case IR::Type::U32: if (val.GetU32() == 0) { out_slot = 0; return true; } break;
            case IR::Type::U64: if (val.GetU64() == 0) { out_slot = 0; return true; } break;
            default: break;
            }
            return false;
        };

        auto emit_cold = [&](const IR::Inst *inst, u16 dst) {
            const IR::Opcode op = inst->GetOpcode();
            CompiledOp cop{};
            cop.op = op;
            cop.dst = dst;
            if (op == IR::Opcode::GetNZFromOp) {
                cop.aux = (inst->GetArg(0).GetType() == IR::Type::U64) ? 1u : 0u;
            } else if (op == IR::Opcode::GetNZCVFromOp) {
                const IR::Value a0 = inst->GetArg(0);
                if (!a0.IsImmediate() && !a0.IsEmpty()) {
                    const IR::Inst *prod_inst = a0.GetInstRecursive();
                    const IR::Opcode prod = prod_inst ? prod_inst->GetOpcode() : IR::Opcode::Void;
                    if (prod == IR::Opcode::Add32 || prod == IR::Opcode::Sub32 ||
                        prod == IR::Opcode::Add64 || prod == IR::Opcode::Sub64) {
                        cop.aux = 2u;
                    } else {
                        cop.aux = (a0.GetType() == IR::Type::U64) ? 1u : 0u;
                    }
                } else {
                    cop.aux = (a0.GetType() == IR::Type::U64) ? 1u : 0u;
                }
            }
            const size_t nargs = std::min<size_t>(inst->NumArgs(), cop.args.size());
            cop.argc = static_cast<u8>(nargs);
            for (size_t k = 0; k < nargs; ++k)
                cop.args[k] = lower_arg(inst->GetArg(k), inst_slot);
            const u32 cold_idx = static_cast<u32>(cb->cold_ops.size());
            cb->cold_ops.push_back(cop);
            cb->fast_ops.push_back(make_fast_op(FastKind::Cold, 0, 0, cold_idx));
        };

        for (size_t i = 0; i < insts.size(); ++i) {
            const IR::Inst *inst = insts[i];
            const IR::Opcode op = inst->GetOpcode();

            if (op == IR::Opcode::Identity) {
                const IR::Value inner = inst->GetArg(0);
                if (!inner.IsImmediate() && !inner.IsEmpty()) {
                    auto sit = inst_slot.find(inner.GetInstRecursive());
                    if (sit != inst_slot.end())
                        inst_slot[inst] = sit->second;
                }
                continue;
            }
            if (fused_skip.contains(inst))
                continue;

            if (op == IR::Opcode::PushRSB) {
                const IR::Value a0 = inst->GetArg(0);
                if (a0.IsImmediate() && a0.GetType() == IR::Type::U64) {
                    const u32 rsb_idx = static_cast<u32>(cb->rsb_targets.size());
                    cb->rsb_targets.push_back(RsbTarget{a0.GetU64(), nullptr, 0});
                    cb->fast_ops.push_back(make_fast_op(FastKind::PushRSB, 0, 0, rsb_idx));
                }
                continue;
            }
            if (op == IR::Opcode::A32UpdateUpperLocationDescriptor) {
                if (!cb->has_bx_write_pc && cb->end_upper_changed)
                    cb->fast_ops.push_back(make_fast_op(FastKind::UpdateUpper));
                continue;
            }

            // Fused GetNZFromOp(U32) + A32SetCpsrNZ
            if (op == IR::Opcode::GetNZFromOp && i + 1 < insts.size() && inst->UseCount() == 1 &&
                inst->GetArg(0).GetType() == IR::Type::U32) {
                const IR::Inst *nxt = insts[i + 1];
                u16 sa = 0;
                if (nxt->GetOpcode() == IR::Opcode::A32SetCpsrNZ &&
                    !nxt->GetArg(0).IsImmediate() && !nxt->GetArg(0).IsEmpty() &&
                    nxt->GetArg(0).GetInstRecursive() == inst &&
                    try_slot(inst->GetArg(0), sa)) {
                    cb->fast_ops.push_back(make_fast_op(FastKind::SetCpsrNZ_32, 0, sa));
                    ++i;
                    continue;
                }
            }

            const u16 dst = alloc_slot(inst);
            const bool op_needs_flags = needs_flags.contains(inst);
            u16 sa = 0, sb = 0, sc = 0;
            u32 imm = 0;
            bool emitted = true;

            switch (op) {
            // Context & Registers
            case IR::Opcode::A32GetRegister:
                cb->fast_ops.push_back(make_fast_op(FastKind::GetReg, dst, static_cast<u16>(inst->GetArg(0).GetA32RegRef())));
                break;
            case IR::Opcode::A32SetRegister: {
                const u16 reg = static_cast<u16>(inst->GetArg(0).GetA32RegRef());
                if (try_imm32(inst->GetArg(1), imm))
                    cb->fast_ops.push_back(make_fast_op(FastKind::SetRegImm, reg, 0, imm));
                else if (try_slot(inst->GetArg(1), sa))
                    cb->fast_ops.push_back(make_fast_op(FastKind::SetReg, reg, sa));
                else
                    emitted = false;
                break;
            }
            case IR::Opcode::A32GetExtendedRegister32: {
                const u16 idx = static_cast<u16>(static_cast<size_t>(inst->GetArg(0).GetA32ExtRegRef()) - static_cast<size_t>(A32::ExtReg::S0));
                cb->fast_ops.push_back(make_fast_op(FastKind::GetExt32, dst, idx));
                break;
            }
            case IR::Opcode::A32SetExtendedRegister32: {
                const u16 idx = static_cast<u16>(static_cast<size_t>(inst->GetArg(0).GetA32ExtRegRef()) - static_cast<size_t>(A32::ExtReg::S0));
                if (try_imm32(inst->GetArg(1), imm))
                    cb->fast_ops.push_back(make_fast_op(FastKind::SetExt32Imm, idx, 0, imm));
                else if (try_slot(inst->GetArg(1), sa))
                    cb->fast_ops.push_back(make_fast_op(FastKind::SetExt32, idx, sa));
                else
                    emitted = false;
                break;
            }
            case IR::Opcode::A32GetExtendedRegister64: {
                const u16 idx = static_cast<u16>((static_cast<size_t>(inst->GetArg(0).GetA32ExtRegRef()) - static_cast<size_t>(A32::ExtReg::D0)) * 2);
                cb->fast_ops.push_back(make_fast_op(FastKind::GetExt64, dst, idx));
                break;
            }
            case IR::Opcode::A32SetExtendedRegister64: {
                const u16 idx = static_cast<u16>((static_cast<size_t>(inst->GetArg(0).GetA32ExtRegRef()) - static_cast<size_t>(A32::ExtReg::D0)) * 2);
                if (try_slot(inst->GetArg(1), sa))
                    cb->fast_ops.push_back(make_fast_op(FastKind::SetExt64, idx, sa));
                else
                    emitted = false;
                break;
            }
            case IR::Opcode::A32GetVector: {
                const A32::ExtReg r = inst->GetArg(0).GetA32ExtRegRef();
                if (A32::IsDoubleExtReg(r)) {
                    const u16 idx = static_cast<u16>((static_cast<size_t>(r) - static_cast<size_t>(A32::ExtReg::D0)) * 2);
                    cb->fast_ops.push_back(make_fast_op(FastKind::GetVecD, dst, idx));
                } else {
                    const u16 idx = static_cast<u16>((static_cast<size_t>(r) - static_cast<size_t>(A32::ExtReg::Q0)) * 4);
                    cb->fast_ops.push_back(make_fast_op(FastKind::GetVecQ, dst, idx));
                }
                break;
            }
            case IR::Opcode::A32SetVector: {
                const A32::ExtReg r = inst->GetArg(0).GetA32ExtRegRef();
                if (try_real_slot(inst->GetArg(1), sa)) {
                    if (A32::IsDoubleExtReg(r)) {
                        const u16 idx = static_cast<u16>((static_cast<size_t>(r) - static_cast<size_t>(A32::ExtReg::D0)) * 2);
                        cb->fast_ops.push_back(make_fast_op(FastKind::SetVecD, idx, sa));
                    } else {
                        const u16 idx = static_cast<u16>((static_cast<size_t>(r) - static_cast<size_t>(A32::ExtReg::Q0)) * 4);
                        cb->fast_ops.push_back(make_fast_op(FastKind::SetVecQ, idx, sa));
                    }
                } else {
                    emitted = false;
                }
                break;
            }
            case IR::Opcode::A32GetCFlag:
                cb->fast_ops.push_back(make_fast_op(FastKind::GetCFlag, dst));
                break;
            case IR::Opcode::A32SetCpsrNZCV:
            case IR::Opcode::A32SetCpsrNZCVRaw:
                if (try_slot(inst->GetArg(0), sa))
                    cb->fast_ops.push_back(make_fast_op(FastKind::SetCpsrNZCV, 0, sa));
                else
                    emitted = false;
                break;
            case IR::Opcode::A32SetCpsrNZ:
                if (try_slot(inst->GetArg(0), sa))
                    cb->fast_ops.push_back(make_fast_op(FastKind::SetCpsrNZ, 0, sa));
                else
                    emitted = false;
                break;
            case IR::Opcode::A32SetCheckBit:
                if (try_slot(inst->GetArg(0), sa))
                    cb->fast_ops.push_back(make_fast_op(FastKind::SetCheckBit, 0, sa));
                else
                    emitted = false;
                break;
            case IR::Opcode::A32BXWritePC:
                if (try_slot(inst->GetArg(0), sa))
                    cb->fast_ops.push_back(make_fast_op(FastKind::BXWritePC, 0, sa));
                else
                    emitted = false;
                break;

            // Unfused Pseudo-ops
            case IR::Opcode::GetCarryFromOp:
                if (try_real_slot(inst->GetArg(0), sa))
                    cb->fast_ops.push_back(make_fast_op(FastKind::GetCarry, dst, sa));
                else
                    emitted = false;
                break;
            case IR::Opcode::GetOverflowFromOp:
                if (try_real_slot(inst->GetArg(0), sa))
                    cb->fast_ops.push_back(make_fast_op(FastKind::GetOverflow, dst, sa));
                else
                    emitted = false;
                break;
            case IR::Opcode::GetNZFromOp:
                if (inst->GetArg(0).GetType() == IR::Type::U32 && try_slot(inst->GetArg(0), sa))
                    cb->fast_ops.push_back(make_fast_op(FastKind::GetNZ32, dst, sa));
                else
                    emitted = false;
                break;
            case IR::Opcode::GetNZCVFromOp: {
                const IR::Value a0 = inst->GetArg(0);
                if (try_real_slot(a0, sa)) {
                    const IR::Inst *p = a0.GetInstRecursive();
                    const IR::Opcode pop = p ? p->GetOpcode() : IR::Opcode::Void;
                    if (pop == IR::Opcode::Add32 || pop == IR::Opcode::Sub32 ||
                        pop == IR::Opcode::Add64 || pop == IR::Opcode::Sub64) {
                        cb->fast_ops.push_back(make_fast_op(FastKind::GetNZCVAddSub, dst, sa));
                    } else if (a0.GetType() == IR::Type::U32) {
                        cb->fast_ops.push_back(make_fast_op(FastKind::GetNZ32, dst, sa));
                    } else {
                        emitted = false;
                    }
                } else {
                    emitted = false;
                }
                break;
            }

            // 32-bit & 64-bit ALU (with fused CPSR variants)
            case IR::Opcode::Add32: {
                const IR::Value c = inst->GetArg(2);
                if (!c.IsImmediate() || c.GetType() != IR::Type::U1 || c.GetU1()) {
                    emitted = false;
                    break;
                }
                bool fuse_nzcv = false;
                if (i + 2 < insts.size()) {
                    const IR::Inst *n1 = insts[i + 1];
                    const IR::Inst *n2 = insts[i + 2];
                    if (n1->GetOpcode() == IR::Opcode::GetNZCVFromOp && n1->UseCount() == 1 &&
                        !n1->GetArg(0).IsImmediate() && !n1->GetArg(0).IsEmpty() &&
                        n1->GetArg(0).GetInstRecursive() == inst &&
                        (n2->GetOpcode() == IR::Opcode::A32SetCpsrNZCV || n2->GetOpcode() == IR::Opcode::A32SetCpsrNZCVRaw) &&
                        !n2->GetArg(0).IsImmediate() && !n2->GetArg(0).IsEmpty() &&
                        n2->GetArg(0).GetInstRecursive() == n1) {
                        fuse_nzcv = true;
                    }
                }
                const IR::Value a0 = inst->GetArg(0), a1 = inst->GetArg(1);
                if (try_real_slot(a0, sa) && try_imm32(a1, imm)) {
                    cb->fast_ops.push_back(make_fast_op(
                        fuse_nzcv ? FastKind::Add32_SetNZCV_RI : (op_needs_flags ? FastKind::Add32_Flags_RI : FastKind::Add32_RI),
                        dst, sa, imm));
                    if (fuse_nzcv) i += 2;
                } else if (try_real_slot(a1, sa) && try_imm32(a0, imm)) {
                    cb->fast_ops.push_back(make_fast_op(
                        fuse_nzcv ? FastKind::Add32_SetNZCV_RI : (op_needs_flags ? FastKind::Add32_Flags_RI : FastKind::Add32_RI),
                        dst, sa, imm));
                    if (fuse_nzcv) i += 2;
                } else if (try_slot(a0, sa) && try_slot(a1, sb)) {
                    cb->fast_ops.push_back(make_fast_op_abc(
                        fuse_nzcv ? FastKind::Add32_SetNZCV_RR : (op_needs_flags ? FastKind::Add32_Flags_RR : FastKind::Add32_RR),
                        dst, sa, sb));
                    if (fuse_nzcv) i += 2;
                } else {
                    emitted = false;
                }
                break;
            }
            case IR::Opcode::Sub32: {
                const IR::Value c = inst->GetArg(2);
                if (!c.IsImmediate() || c.GetType() != IR::Type::U1 || !c.GetU1()) {
                    emitted = false;
                    break;
                }
                bool fuse_nzcv = false;
                if (i + 2 < insts.size()) {
                    const IR::Inst *n1 = insts[i + 1];
                    const IR::Inst *n2 = insts[i + 2];
                    if (n1->GetOpcode() == IR::Opcode::GetNZCVFromOp && n1->UseCount() == 1 &&
                        !n1->GetArg(0).IsImmediate() && !n1->GetArg(0).IsEmpty() &&
                        n1->GetArg(0).GetInstRecursive() == inst &&
                        (n2->GetOpcode() == IR::Opcode::A32SetCpsrNZCV || n2->GetOpcode() == IR::Opcode::A32SetCpsrNZCVRaw) &&
                        !n2->GetArg(0).IsImmediate() && !n2->GetArg(0).IsEmpty() &&
                        n2->GetArg(0).GetInstRecursive() == n1) {
                        fuse_nzcv = true;
                    }
                }
                const IR::Value a0 = inst->GetArg(0), a1 = inst->GetArg(1);
                if (try_real_slot(a0, sa) && try_imm32(a1, imm)) {
                    cb->fast_ops.push_back(make_fast_op(
                        fuse_nzcv ? FastKind::Sub32_SetNZCV_RI : (op_needs_flags ? FastKind::Sub32_Flags_RI : FastKind::Sub32_RI),
                        dst, sa, imm));
                    if (fuse_nzcv) i += 2;
                } else if (try_imm32(a0, imm) && try_real_slot(a1, sb) && (fuse_nzcv || !op_needs_flags)) {
                    cb->fast_ops.push_back(make_fast_op(
                        fuse_nzcv ? FastKind::Sub32_SetNZCV_IR : FastKind::Sub32_IR,
                        dst, sb, imm));
                    if (fuse_nzcv) i += 2;
                } else if (try_slot(a0, sa) && try_slot(a1, sb)) {
                    cb->fast_ops.push_back(make_fast_op_abc(
                        fuse_nzcv ? FastKind::Sub32_SetNZCV_RR : (op_needs_flags ? FastKind::Sub32_Flags_RR : FastKind::Sub32_RR),
                        dst, sa, sb));
                    if (fuse_nzcv) i += 2;
                } else {
                    emitted = false;
                }
                break;
            }
            case IR::Opcode::Mul32: {
                const IR::Value a0 = inst->GetArg(0), a1 = inst->GetArg(1);
                if (try_real_slot(a0, sa) && try_imm32(a1, imm))
                    cb->fast_ops.push_back(make_fast_op(FastKind::Mul32_RI, dst, sa, imm));
                else if (try_real_slot(a1, sa) && try_imm32(a0, imm))
                    cb->fast_ops.push_back(make_fast_op(FastKind::Mul32_RI, dst, sa, imm));
                else if (try_slot(a0, sa) && try_slot(a1, sb))
                    cb->fast_ops.push_back(make_fast_op_abc(FastKind::Mul32_RR, dst, sa, sb));
                else
                    emitted = false;
                break;
            }
            case IR::Opcode::And32: {
                bool fuse_nz = false;
                if (i + 2 < insts.size()) {
                    const IR::Inst *n1 = insts[i + 1];
                    const IR::Inst *n2 = insts[i + 2];
                    if (n1->GetOpcode() == IR::Opcode::GetNZFromOp && n1->UseCount() == 1 &&
                        n1->GetArg(0).GetType() == IR::Type::U32 &&
                        !n1->GetArg(0).IsImmediate() && !n1->GetArg(0).IsEmpty() &&
                        n1->GetArg(0).GetInstRecursive() == inst &&
                        n2->GetOpcode() == IR::Opcode::A32SetCpsrNZ &&
                        !n2->GetArg(0).IsImmediate() && !n2->GetArg(0).IsEmpty() &&
                        n2->GetArg(0).GetInstRecursive() == n1) {
                        fuse_nz = true;
                    }
                }
                const IR::Value a0 = inst->GetArg(0), a1 = inst->GetArg(1);
                if (try_real_slot(a0, sa) && try_imm32(a1, imm)) {
                    cb->fast_ops.push_back(make_fast_op(fuse_nz ? FastKind::And32_SetNZ_RI : FastKind::And32_RI, dst, sa, imm));
                    if (fuse_nz) i += 2;
                } else if (try_real_slot(a1, sa) && try_imm32(a0, imm)) {
                    cb->fast_ops.push_back(make_fast_op(fuse_nz ? FastKind::And32_SetNZ_RI : FastKind::And32_RI, dst, sa, imm));
                    if (fuse_nz) i += 2;
                } else if (try_slot(a0, sa) && try_slot(a1, sb)) {
                    cb->fast_ops.push_back(make_fast_op_abc(fuse_nz ? FastKind::And32_SetNZ_RR : FastKind::And32_RR, dst, sa, sb));
                    if (fuse_nz) i += 2;
                } else {
                    emitted = false;
                }
                break;
            }
            case IR::Opcode::AndNot32: {
                const IR::Value a0 = inst->GetArg(0), a1 = inst->GetArg(1);
                if (try_real_slot(a0, sa) && try_imm32(a1, imm))
                    cb->fast_ops.push_back(make_fast_op(FastKind::AndNot32_RI, dst, sa, imm));
                else if (try_slot(a0, sa) && try_slot(a1, sb))
                    cb->fast_ops.push_back(make_fast_op_abc(FastKind::AndNot32_RR, dst, sa, sb));
                else
                    emitted = false;
                break;
            }
            case IR::Opcode::Or32: {
                const IR::Value a0 = inst->GetArg(0), a1 = inst->GetArg(1);
                if (try_real_slot(a0, sa) && try_imm32(a1, imm))
                    cb->fast_ops.push_back(make_fast_op(FastKind::Or32_RI, dst, sa, imm));
                else if (try_real_slot(a1, sa) && try_imm32(a0, imm))
                    cb->fast_ops.push_back(make_fast_op(FastKind::Or32_RI, dst, sa, imm));
                else if (try_slot(a0, sa) && try_slot(a1, sb))
                    cb->fast_ops.push_back(make_fast_op_abc(FastKind::Or32_RR, dst, sa, sb));
                else
                    emitted = false;
                break;
            }
            case IR::Opcode::Eor32: {
                const IR::Value a0 = inst->GetArg(0), a1 = inst->GetArg(1);
                if (try_real_slot(a0, sa) && try_imm32(a1, imm))
                    cb->fast_ops.push_back(make_fast_op(FastKind::Eor32_RI, dst, sa, imm));
                else if (try_real_slot(a1, sa) && try_imm32(a0, imm))
                    cb->fast_ops.push_back(make_fast_op(FastKind::Eor32_RI, dst, sa, imm));
                else if (try_slot(a0, sa) && try_slot(a1, sb))
                    cb->fast_ops.push_back(make_fast_op_abc(FastKind::Eor32_RR, dst, sa, sb));
                else
                    emitted = false;
                break;
            }
            case IR::Opcode::Not32:
                if (try_slot(inst->GetArg(0), sa))
                    cb->fast_ops.push_back(make_fast_op(FastKind::Not32_R, dst, sa));
                else
                    emitted = false;
                break;
            case IR::Opcode::Add64: {
                const IR::Value c = inst->GetArg(2);
                if (!op_needs_flags && c.IsImmediate() && c.GetType() == IR::Type::U1 && !c.GetU1() &&
                    try_slot(inst->GetArg(0), sa) && try_slot(inst->GetArg(1), sb))
                    cb->fast_ops.push_back(make_fast_op_abc(FastKind::Add64_RR, dst, sa, sb));
                else
                    emitted = false;
                break;
            }
            case IR::Opcode::Sub64: {
                const IR::Value c = inst->GetArg(2);
                if (!op_needs_flags && c.IsImmediate() && c.GetType() == IR::Type::U1 && c.GetU1() &&
                    try_slot(inst->GetArg(0), sa) && try_slot(inst->GetArg(1), sb))
                    cb->fast_ops.push_back(make_fast_op_abc(FastKind::Sub64_RR, dst, sa, sb));
                else
                    emitted = false;
                break;
            }
            case IR::Opcode::Mul64:
                if (try_slot(inst->GetArg(0), sa) && try_slot(inst->GetArg(1), sb))
                    cb->fast_ops.push_back(make_fast_op_abc(FastKind::Mul64_RR, dst, sa, sb));
                else
                    emitted = false;
                break;

            // Flag-free Shifts
            case IR::Opcode::LogicalShiftLeft32:
                if (!op_needs_flags && try_slot(inst->GetArg(0), sa)) {
                    if (try_imm32(inst->GetArg(1), imm) && imm < 32u)
                        cb->fast_ops.push_back(make_fast_op(FastKind::Lsl32_RI, dst, sa, imm));
                    else if (try_real_slot(inst->GetArg(1), sb))
                        cb->fast_ops.push_back(make_fast_op_abc(FastKind::Lsl32_RR, dst, sa, sb));
                    else
                        emitted = false;
                } else {
                    emitted = false;
                }
                break;
            case IR::Opcode::LogicalShiftRight32:
                if (!op_needs_flags && try_slot(inst->GetArg(0), sa)) {
                    if (try_imm32(inst->GetArg(1), imm) && imm < 32u)
                        cb->fast_ops.push_back(make_fast_op(FastKind::Lsr32_RI, dst, sa, imm));
                    else if (try_real_slot(inst->GetArg(1), sb))
                        cb->fast_ops.push_back(make_fast_op_abc(FastKind::Lsr32_RR, dst, sa, sb));
                    else
                        emitted = false;
                } else {
                    emitted = false;
                }
                break;
            case IR::Opcode::ArithmeticShiftRight32:
                if (!op_needs_flags && try_slot(inst->GetArg(0), sa)) {
                    if (try_imm32(inst->GetArg(1), imm))
                        cb->fast_ops.push_back(make_fast_op(FastKind::Asr32_RI, dst, sa, std::min<u32>(imm, 31u)));
                    else if (try_real_slot(inst->GetArg(1), sb))
                        cb->fast_ops.push_back(make_fast_op_abc(FastKind::Asr32_RR, dst, sa, sb));
                    else
                        emitted = false;
                } else {
                    emitted = false;
                }
                break;
            case IR::Opcode::RotateRight32:
                if (!op_needs_flags && try_slot(inst->GetArg(0), sa) && try_imm32(inst->GetArg(1), imm))
                    cb->fast_ops.push_back(make_fast_op(FastKind::Ror32_RI, dst, sa, imm & 31u));
                else
                    emitted = false;
                break;

            // Extends, Pack, Bit, CondSel
            case IR::Opcode::ZeroExtendByteToWord:
            case IR::Opcode::ZeroExtendByteToLong:
            case IR::Opcode::LeastSignificantByte:
                if (try_slot(inst->GetArg(0), sa))
                    cb->fast_ops.push_back(make_fast_op(FastKind::ZeroExtB32, dst, sa));
                else
                    emitted = false;
                break;
            case IR::Opcode::ZeroExtendHalfToWord:
            case IR::Opcode::ZeroExtendHalfToLong:
            case IR::Opcode::LeastSignificantHalf:
                if (try_slot(inst->GetArg(0), sa))
                    cb->fast_ops.push_back(make_fast_op(FastKind::ZeroExtH32, dst, sa));
                else
                    emitted = false;
                break;
            case IR::Opcode::SignExtendByteToWord:
                if (try_slot(inst->GetArg(0), sa))
                    cb->fast_ops.push_back(make_fast_op(FastKind::SignExtB32, dst, sa));
                else
                    emitted = false;
                break;
            case IR::Opcode::SignExtendHalfToWord:
                if (try_slot(inst->GetArg(0), sa))
                    cb->fast_ops.push_back(make_fast_op(FastKind::SignExtH32, dst, sa));
                else
                    emitted = false;
                break;
            case IR::Opcode::SignExtendWordToLong:
                if (try_slot(inst->GetArg(0), sa))
                    cb->fast_ops.push_back(make_fast_op(FastKind::SignExtW64, dst, sa));
                else
                    emitted = false;
                break;
            case IR::Opcode::ZeroExtendWordToLong:
                if (try_slot(inst->GetArg(0), sa))
                    cb->fast_ops.push_back(make_fast_op(FastKind::ZeroExtW64, dst, sa));
                else
                    emitted = false;
                break;
            case IR::Opcode::Pack2x32To1x64:
                if (try_slot(inst->GetArg(0), sa) && try_slot(inst->GetArg(1), sb))
                    cb->fast_ops.push_back(make_fast_op_abc(FastKind::Pack2x32To64, dst, sa, sb));
                else
                    emitted = false;
                break;
            case IR::Opcode::LeastSignificantWord:
                if (try_slot(inst->GetArg(0), sa))
                    cb->fast_ops.push_back(make_fast_op(FastKind::Lsw, dst, sa));
                else
                    emitted = false;
                break;
            case IR::Opcode::MostSignificantWord:
                if (!op_needs_flags && try_slot(inst->GetArg(0), sa))
                    cb->fast_ops.push_back(make_fast_op(FastKind::Msw, dst, sa));
                else
                    emitted = false;
                break;
            case IR::Opcode::IsZero32:
                if (try_slot(inst->GetArg(0), sa))
                    cb->fast_ops.push_back(make_fast_op(FastKind::IsZero32, dst, sa));
                else
                    emitted = false;
                break;
            case IR::Opcode::CountLeadingZeros32:
                if (try_slot(inst->GetArg(0), sa))
                    cb->fast_ops.push_back(make_fast_op(FastKind::Clz32, dst, sa));
                else
                    emitted = false;
                break;
            case IR::Opcode::ConditionalSelect32:
                if (try_slot(inst->GetArg(1), sa) && try_slot(inst->GetArg(2), sb))
                    cb->fast_ops.push_back(make_fast_op_abc(FastKind::CondSel32_RR, dst, sa, sb, static_cast<u16>(inst->GetArg(0).GetCond())));
                else
                    emitted = false;
                break;

            // Memory Loads & Stores (direct & fused [base + imm32])
            case IR::Opcode::A32ReadMemory8:
            case IR::Opcode::A32ReadMemory16:
            case IR::Opcode::A32ReadMemory32:
            case IR::Opcode::A32ReadMemory64: {
                const FastKind fk =
                    (op == IR::Opcode::A32ReadMemory8)  ? FastKind::Load8_Off  :
                    (op == IR::Opcode::A32ReadMemory16) ? FastKind::Load16_Off :
                    (op == IR::Opcode::A32ReadMemory32) ? FastKind::Load32_Off :
                                                          FastKind::Load64_Off;
                auto fit = fused_mem_addr.find(inst);
                if (fit != fused_mem_addr.end()) {
                    auto bit = inst_slot.find(fit->second.base);
                    if (bit != inst_slot.end())
                        cb->fast_ops.push_back(make_fast_op(fk, dst, bit->second, fit->second.offset));
                    else
                        emitted = false;
                } else if (try_slot(inst->GetArg(1), sa)) {
                    cb->fast_ops.push_back(make_fast_op(fk, dst, sa, 0));
                } else if (try_imm32(inst->GetArg(1), imm)) {
                    cb->fast_ops.push_back(make_fast_op(fk, dst, 0, imm));
                } else {
                    emitted = false;
                }
                break;
            }
            case IR::Opcode::A32WriteMemory8:
            case IR::Opcode::A32WriteMemory16:
            case IR::Opcode::A32WriteMemory32:
            case IR::Opcode::A32WriteMemory64: {
                const FastKind fk =
                    (op == IR::Opcode::A32WriteMemory8)  ? FastKind::Store8_Off  :
                    (op == IR::Opcode::A32WriteMemory16) ? FastKind::Store16_Off :
                    (op == IR::Opcode::A32WriteMemory32) ? FastKind::Store32_Off :
                                                           FastKind::Store64_Off;
                auto fit = fused_mem_addr.find(inst);
                if (fit != fused_mem_addr.end()) {
                    auto bit = inst_slot.find(fit->second.base);
                    if (bit != inst_slot.end() && try_slot(inst->GetArg(2), sb))
                        cb->fast_ops.push_back(make_fast_op(fk, sb, bit->second, fit->second.offset));
                    else
                        emitted = false;
                } else if (op == IR::Opcode::A32WriteMemory32 && try_slot(inst->GetArg(1), sa) && try_imm32(inst->GetArg(2), imm)) {
                    cb->fast_ops.push_back(make_fast_op(FastKind::Store32_Imm, 0, sa, imm));
                } else if (try_slot(inst->GetArg(1), sa) && try_slot(inst->GetArg(2), sb)) {
                    cb->fast_ops.push_back(make_fast_op(fk, sb, sa, 0));
                } else if (try_imm32(inst->GetArg(1), imm) && try_slot(inst->GetArg(2), sb)) {
                    cb->fast_ops.push_back(make_fast_op(fk, sb, 0, imm));
                } else {
                    emitted = false;
                }
                break;
            }

            // Hot Scalar VFP32
            case IR::Opcode::FPAdd32:
                if (try_slot(inst->GetArg(0), sa) && try_slot(inst->GetArg(1), sb))
                    cb->fast_ops.push_back(make_fast_op_abc(FastKind::FPAdd32, dst, sa, sb));
                else
                    emitted = false;
                break;
            case IR::Opcode::FPSub32:
                if (try_slot(inst->GetArg(0), sa) && try_slot(inst->GetArg(1), sb))
                    cb->fast_ops.push_back(make_fast_op_abc(FastKind::FPSub32, dst, sa, sb));
                else
                    emitted = false;
                break;
            case IR::Opcode::FPMul32:
                if (try_slot(inst->GetArg(0), sa) && try_slot(inst->GetArg(1), sb))
                    cb->fast_ops.push_back(make_fast_op_abc(FastKind::FPMul32, dst, sa, sb));
                else
                    emitted = false;
                break;
            case IR::Opcode::FPMulAdd32:
                if (try_slot(inst->GetArg(0), sa) && try_slot(inst->GetArg(1), sb) && try_slot(inst->GetArg(2), sc))
                    cb->fast_ops.push_back(make_fast_op_abc(FastKind::FPMulAdd32, dst, sa, sb, sc));
                else
                    emitted = false;
                break;
            case IR::Opcode::FPAbs32:
                if (try_slot(inst->GetArg(0), sa))
                    cb->fast_ops.push_back(make_fast_op(FastKind::FPAbs32, dst, sa));
                else
                    emitted = false;
                break;
            case IR::Opcode::FPNeg32:
                if (try_slot(inst->GetArg(0), sa))
                    cb->fast_ops.push_back(make_fast_op(FastKind::FPNeg32, dst, sa));
                else
                    emitted = false;
                break;

            // Hot NEON 128-bit Vector
            case IR::Opcode::ZeroVector:
                cb->fast_ops.push_back(make_fast_op(FastKind::VecZero, dst));
                break;
            case IR::Opcode::VectorZeroUpper:
                if (try_real_slot(inst->GetArg(0), sa))
                    cb->fast_ops.push_back(make_fast_op(FastKind::VecZeroUpper, dst, sa));
                else
                    emitted = false;
                break;
            case IR::Opcode::VectorAdd8:
                if (try_real_slot(inst->GetArg(0), sa) && try_real_slot(inst->GetArg(1), sb))
                    cb->fast_ops.push_back(make_fast_op_abc(FastKind::VecAdd8, dst, sa, sb));
                else emitted = false;
                break;
            case IR::Opcode::VectorAdd16:
                if (try_real_slot(inst->GetArg(0), sa) && try_real_slot(inst->GetArg(1), sb))
                    cb->fast_ops.push_back(make_fast_op_abc(FastKind::VecAdd16, dst, sa, sb));
                else emitted = false;
                break;
            case IR::Opcode::VectorAdd32:
                if (try_real_slot(inst->GetArg(0), sa) && try_real_slot(inst->GetArg(1), sb))
                    cb->fast_ops.push_back(make_fast_op_abc(FastKind::VecAdd32, dst, sa, sb));
                else emitted = false;
                break;
            case IR::Opcode::VectorSub8:
                if (try_real_slot(inst->GetArg(0), sa) && try_real_slot(inst->GetArg(1), sb))
                    cb->fast_ops.push_back(make_fast_op_abc(FastKind::VecSub8, dst, sa, sb));
                else emitted = false;
                break;
            case IR::Opcode::VectorSub16:
                if (try_real_slot(inst->GetArg(0), sa) && try_real_slot(inst->GetArg(1), sb))
                    cb->fast_ops.push_back(make_fast_op_abc(FastKind::VecSub16, dst, sa, sb));
                else emitted = false;
                break;
            case IR::Opcode::VectorSub32:
                if (try_real_slot(inst->GetArg(0), sa) && try_real_slot(inst->GetArg(1), sb))
                    cb->fast_ops.push_back(make_fast_op_abc(FastKind::VecSub32, dst, sa, sb));
                else emitted = false;
                break;
            case IR::Opcode::VectorMultiply16:
                if (try_real_slot(inst->GetArg(0), sa) && try_real_slot(inst->GetArg(1), sb))
                    cb->fast_ops.push_back(make_fast_op_abc(FastKind::VecMul16, dst, sa, sb));
                else emitted = false;
                break;
            case IR::Opcode::VectorMultiply32:
                if (try_real_slot(inst->GetArg(0), sa) && try_real_slot(inst->GetArg(1), sb))
                    cb->fast_ops.push_back(make_fast_op_abc(FastKind::VecMul32, dst, sa, sb));
                else emitted = false;
                break;
            case IR::Opcode::VectorAnd:
                if (try_real_slot(inst->GetArg(0), sa) && try_real_slot(inst->GetArg(1), sb))
                    cb->fast_ops.push_back(make_fast_op_abc(FastKind::VecAnd, dst, sa, sb));
                else emitted = false;
                break;
            case IR::Opcode::VectorOr:
                if (try_real_slot(inst->GetArg(0), sa) && try_real_slot(inst->GetArg(1), sb))
                    cb->fast_ops.push_back(make_fast_op_abc(FastKind::VecOr, dst, sa, sb));
                else emitted = false;
                break;
            case IR::Opcode::VectorEor:
                if (try_real_slot(inst->GetArg(0), sa) && try_real_slot(inst->GetArg(1), sb))
                    cb->fast_ops.push_back(make_fast_op_abc(FastKind::VecEor, dst, sa, sb));
                else emitted = false;
                break;
            case IR::Opcode::VectorAndNot:
                if (try_real_slot(inst->GetArg(0), sa) && try_real_slot(inst->GetArg(1), sb))
                    cb->fast_ops.push_back(make_fast_op_abc(FastKind::VecAndNot, dst, sa, sb));
                else emitted = false;
                break;
            case IR::Opcode::FPVectorAdd32:
                if (try_real_slot(inst->GetArg(0), sa) && try_real_slot(inst->GetArg(1), sb) && inst->GetArg(2).IsImmediate())
                    cb->fast_ops.push_back(make_fast_op_abc(FastKind::VecFPAdd32, dst, sa, sb, inst->GetArg(2).GetU1() ? 1u : 0u));
                else emitted = false;
                break;
            case IR::Opcode::FPVectorSub32:
                if (try_real_slot(inst->GetArg(0), sa) && try_real_slot(inst->GetArg(1), sb) && inst->GetArg(2).IsImmediate())
                    cb->fast_ops.push_back(make_fast_op_abc(FastKind::VecFPSub32, dst, sa, sb, inst->GetArg(2).GetU1() ? 1u : 0u));
                else emitted = false;
                break;
            case IR::Opcode::FPVectorMul32:
                if (try_real_slot(inst->GetArg(0), sa) && try_real_slot(inst->GetArg(1), sb) && inst->GetArg(2).IsImmediate())
                    cb->fast_ops.push_back(make_fast_op_abc(FastKind::VecFPMul32, dst, sa, sb, inst->GetArg(2).GetU1() ? 1u : 0u));
                else emitted = false;
                break;

            default:
                emitted = false;
                break;
            }

            if (!emitted)
                emit_cold(inst, dst);
        }

        // Trailing sentinel eliminates loop bounds checks in the direct-threaded hot loop.
        cb->fast_ops.push_back(make_fast_op(FastKind::Terminal));
        cb->num_slots = next_slot;
        cb->root_term = lower_terminal(ir_block.GetTerminal(), old_upper, cb->terms);

        const CompiledBlock *raw = cb.get();
        block_cache.emplace(loc_hash, std::move(cb));
        l1_cache[l1_idx] = {loc_hash, raw};
        return raw;
    }

    // Argument readers during cold-op execution
    inline u64 arg_u64(const CompiledArg &a) const {
        return (a.kind == ArgKind::Slot) ? s_slots[a.slot] : a.imm;
    }
    inline u32 arg_u32(const CompiledArg &a) const { return static_cast<u32>(arg_u64(a)); }
    inline u16 arg_u16(const CompiledArg &a) const { return static_cast<u16>(arg_u64(a)); }
    inline u8 arg_u8(const CompiledArg &a) const { return static_cast<u8>(arg_u64(a)); }
    inline bool arg_u1(const CompiledArg &a) const { return (arg_u64(a) & 1ull) != 0; }
    inline const Vec128 &arg_vec(const CompiledArg &a) const { return v_slots[a.slot]; }

    inline FP::FPCR block_fpcr(const CompiledBlock &blk, bool fpcr_controlled) const {
        return fpcr_controlled ? blk.fpcr : blk.asimd_fpcr;
    }

    inline void merge_fpsr(const FP::FPSR &delta) {
        state.fpsr |= (delta.Value() & 0x0800009Fu);
    }

    // Out-of-line cold opcode fallback: keeps run_threaded_impl compact in L1I with zero spills.
    [[gnu::noinline]] void execute_cold_op(const CompiledBlock &blk, const CompiledOp &op) {
        const FP::FPCR cur_fpcr = blk.fpcr;
        u64 &dst_s = s_slots[op.dst];
        u32 &dst_f = f_slots[op.dst];
        Vec128 &dst_v = v_slots[op.dst];
        (void)dst_s;
        (void)dst_f;
        (void)dst_v;
        switch (op.op) {
            case IR::Opcode::Void:
            case IR::Opcode::Identity:
            case IR::Opcode::PushRSB:
            case IR::Opcode::VectorTable:
                break;

            case IR::Opcode::Breakpoint:
                break_ = true;
                halt_flags.fetch_or(HALT_INTERNAL, std::memory_order_release);
                break;

            case IR::Opcode::CallHostFunction: {
                using Fn = void (*)(u64, u64, u64);
                auto fn = reinterpret_cast<Fn>(static_cast<uintptr_t>(arg_u64(op.args[0])));
                if (fn)
                    fn(arg_u64(op.args[1]), arg_u64(op.args[2]), arg_u64(op.args[3]));
                break;
            }

            // -------- A32 Context --------
            case IR::Opcode::A32SetCheckBit:
                check_bit = arg_u1(op.args[0]);
                break;
            case IR::Opcode::A32GetRegister:
                dst_s = state.regs[static_cast<size_t>(op.args[0].imm)];
                break;
            case IR::Opcode::A32SetRegister:
                state.regs[static_cast<size_t>(op.args[0].imm)] = arg_u32(op.args[1]);
                break;
            case IR::Opcode::A32GetExtendedRegister32: {
                const auto r = static_cast<A32::ExtReg>(op.args[0].imm);
                const size_t idx = static_cast<size_t>(r) - static_cast<size_t>(A32::ExtReg::S0);
                dst_s = state.ext_regs[idx];
                break;
            }
            case IR::Opcode::A32SetExtendedRegister32: {
                const auto r = static_cast<A32::ExtReg>(op.args[0].imm);
                const size_t idx = static_cast<size_t>(r) - static_cast<size_t>(A32::ExtReg::S0);
                state.ext_regs[idx] = arg_u32(op.args[1]);
                break;
            }
            case IR::Opcode::A32GetExtendedRegister64: {
                const auto r = static_cast<A32::ExtReg>(op.args[0].imm);
                const size_t idx = static_cast<size_t>(r) - static_cast<size_t>(A32::ExtReg::D0);
                u64 val = 0;
                std::memcpy(&val, &state.ext_regs[idx * 2], 8);
                dst_s = val;
                break;
            }
            case IR::Opcode::A32SetExtendedRegister64: {
                const auto r = static_cast<A32::ExtReg>(op.args[0].imm);
                const size_t idx = static_cast<size_t>(r) - static_cast<size_t>(A32::ExtReg::D0);
                const u64 val = arg_u64(op.args[1]);
                std::memcpy(&state.ext_regs[idx * 2], &val, 8);
                break;
            }
            case IR::Opcode::A32GetVector: {
                const auto r = static_cast<A32::ExtReg>(op.args[0].imm);
                if (A32::IsDoubleExtReg(r)) {
                    const size_t idx = static_cast<size_t>(r) - static_cast<size_t>(A32::ExtReg::D0);
                    u64 lo = 0;
                    std::memcpy(&lo, &state.ext_regs[idx * 2], 8);
                    dst_v = Vec128::from_u64(lo, 0);
                } else {
                    const size_t idx = static_cast<size_t>(r) - static_cast<size_t>(A32::ExtReg::Q0);
                    std::memcpy(&dst_v, &state.ext_regs[idx * 4], 16);
                }
                break;
            }
            case IR::Opcode::A32SetVector: {
                const auto r = static_cast<A32::ExtReg>(op.args[0].imm);
                const Vec128 &v = arg_vec(op.args[1]);
                if (A32::IsDoubleExtReg(r)) {
                    const size_t idx = static_cast<size_t>(r) - static_cast<size_t>(A32::ExtReg::D0);
                    std::memcpy(&state.ext_regs[idx * 2], &v.lo, 8);
                } else {
                    const size_t idx = static_cast<size_t>(r) - static_cast<size_t>(A32::ExtReg::Q0);
                    std::memcpy(&state.ext_regs[idx * 4], &v, 16);
                }
                break;
            }
            case IR::Opcode::A32GetCpsr:
                dst_s = state.Cpsr();
                break;
            case IR::Opcode::A32SetCpsr:
                state.SetCpsr(arg_u32(op.args[0]));
                break;
            case IR::Opcode::A32SetCpsrNZCV:
            case IR::Opcode::A32SetCpsrNZCVRaw:
                state.cpsr_nzcv = arg_u32(op.args[0]) & 0xF0000000u;
                break;
            case IR::Opcode::A32SetCpsrNZCVQ: {
                const u32 v = arg_u32(op.args[0]);
                state.cpsr_nzcv = v & 0xF0000000u;
                state.cpsr_q = v & 0x08000000u;
                break;
            }
            case IR::Opcode::A32SetCpsrNZ:
                state.cpsr_nzcv = (state.cpsr_nzcv & 0x30000000u) | (arg_u32(op.args[0]) & 0xC0000000u);
                break;
            case IR::Opcode::A32SetCpsrNZC: {
                const u32 nz = (op.args[0].kind == ArgKind::Slot) ? (arg_u32(op.args[0]) & 0xC0000000u) : 0u;
                const u32 c = arg_u1(op.args[1]) ? 0x20000000u : 0u;
                state.cpsr_nzcv = (state.cpsr_nzcv & 0x10000000u) | nz | c;
                break;
            }
            case IR::Opcode::A32GetCFlag:
                dst_s = (state.cpsr_nzcv & 0x20000000u) ? 1ull : 0ull;
                break;
            case IR::Opcode::A32OrQFlag:
                if (arg_u1(op.args[0]))
                    state.cpsr_q |= 0x08000000u;
                break;
            case IR::Opcode::A32GetGEFlags:
                dst_s = state.cpsr_ge;
                break;
            case IR::Opcode::A32SetGEFlags:
                state.cpsr_ge = arg_u32(op.args[0]);
                break;
            case IR::Opcode::A32SetGEFlagsCompressed: {
                const u32 ge = arg_u32(op.args[0]);
                state.cpsr_ge = arm_ge_expand_bytes(
                    (ge & (1u << 16)) != 0, (ge & (1u << 17)) != 0,
                    (ge & (1u << 18)) != 0, (ge & (1u << 19)) != 0);
                break;
            }
            case IR::Opcode::A32BXWritePC: {
                const u32 new_pc = arg_u32(op.args[0]);
                const bool thumb = (new_pc & 1u) != 0;
                state.regs[15] = new_pc & (thumb ? 0xFFFFFFFEu : 0xFFFFFFFCu);
                state.upper_location_descriptor = blk.bx_upper_without_t | (thumb ? 1u : 0u);
                break;
            }
            case IR::Opcode::A32UpdateUpperLocationDescriptor:
                if (!blk.has_bx_write_pc && blk.end_upper_changed)
                    state.upper_location_descriptor = blk.end_upper;
                break;
            case IR::Opcode::A32CallSupervisor:
                handle_svc(arg_u32(op.args[0]));
                break;
            case IR::Opcode::A32ExceptionRaised:
                handle_exception(arg_u32(op.args[0]), static_cast<A32::Exception>(arg_u64(op.args[1])));
                break;
            case IR::Opcode::A32DataSynchronizationBarrier:
            case IR::Opcode::A32DataMemoryBarrier:
            case IR::Opcode::A32InstructionSynchronizationBarrier:
                std::atomic_thread_fence(std::memory_order_seq_cst);
                break;
            case IR::Opcode::A32GetFpscr:
                dst_s = state.Fpscr();
                break;
            case IR::Opcode::A32SetFpscr:
                state.SetFpscr(arg_u32(op.args[0]));
                break;
            case IR::Opcode::A32GetFpscrNZCV:
                dst_s = state.fpsr_nzcv;
                break;
            case IR::Opcode::A32SetFpscrNZCV:
                state.fpsr_nzcv = arg_u32(op.args[0]) & 0xF0000000u;
                break;

            // -------- Pseudo-ops --------
            case IR::Opcode::GetCarryFromOp:
                dst_s = (f_slots[op.args[0].slot] & 2u) ? 1ull : 0ull;
                break;
            case IR::Opcode::GetOverflowFromOp:
                dst_s = (f_slots[op.args[0].slot] & 1u) ? 1ull : 0ull;
                break;
            case IR::Opcode::GetGEFromOp:
                dst_s = f_slots[op.args[0].slot];
                break;
            case IR::Opcode::GetNZCVFromOp:
                if (op.aux == 2u) {
                    dst_s = f_slots[op.args[0].slot] & 0xF0000000u;
                } else {
                    dst_s = (op.aux == 1u) ? nz_flags64(arg_u64(op.args[0])) : nz_flags32(arg_u32(op.args[0]));
                }
                break;
            case IR::Opcode::GetNZFromOp:
                dst_s = op.aux ? nz_flags64(arg_u64(op.args[0])) : nz_flags32(arg_u32(op.args[0]));
                break;
            case IR::Opcode::GetUpperFromOp:
                dst_v = Vec128::zero(); dst_s = 0;
                break;
            case IR::Opcode::GetLowerFromOp:
                dst_v = v_slots[op.args[0].slot]; dst_s = s_slots[op.args[0].slot];
                break;
            case IR::Opcode::GetCFlagFromNZCV:
                dst_s = (arg_u32(op.args[0]) & 0x20000000u) ? 1ull : 0ull;
                break;
            case IR::Opcode::NZCVFromPackedFlags:
                dst_s = arg_u32(op.args[0]) & 0xF0000000u;
                break;

            // -------- Packing / Bit ops / Conditionals --------
            case IR::Opcode::Pack2x32To1x64:
                dst_s = static_cast<u64>(arg_u32(op.args[0])) | (static_cast<u64>(arg_u32(op.args[1])) << 32);
                break;
            case IR::Opcode::Pack2x64To1x128:
                dst_v = Vec128::from_u64(arg_u64(op.args[0]), arg_u64(op.args[1]));
                break;
            case IR::Opcode::LeastSignificantWord: {
                const u32 r = static_cast<u32>(arg_u64(op.args[0]));
                dst_s = r;
                dst_f = nz_flags32(r);
                break;
            }
            case IR::Opcode::LeastSignificantHalf:
                dst_s = arg_u16(op.args[0]);
                break;
            case IR::Opcode::LeastSignificantByte:
                dst_s = arg_u8(op.args[0]);
                break;
            case IR::Opcode::MostSignificantWord: {
                const u64 x = arg_u64(op.args[0]);
                const u32 r = static_cast<u32>(x >> 32);
                const bool carry = ((x >> 31) & 1u) != 0;
                dst_s = r;
                dst_f = nz_flags32(r) | (carry ? 2u : 0u);
                break;
            }
            case IR::Opcode::MostSignificantBit: {
                const bool b = (arg_u32(op.args[0]) >> 31) != 0;
                dst_s = b ? 1ull : 0ull;
                break;
            }
            case IR::Opcode::IsZero32:
                dst_s = (arg_u32(op.args[0]) == 0) ? 1ull : 0ull;
                break;
            case IR::Opcode::IsZero64:
                dst_s = (arg_u64(op.args[0]) == 0) ? 1ull : 0ull;
                break;
            case IR::Opcode::TestBit:
                dst_s = ((arg_u64(op.args[0]) >> (arg_u8(op.args[1]) & 63u)) & 1ull);
                break;
            case IR::Opcode::ConditionalSelect32: {
                const bool ok = eval_cond(static_cast<IR::Cond>(op.args[0].imm), state.cpsr_nzcv);
                dst_s = ok ? arg_u32(op.args[1]) : arg_u32(op.args[2]);
                break;
            }
            case IR::Opcode::ConditionalSelect64: {
                const bool ok = eval_cond(static_cast<IR::Cond>(op.args[0].imm), state.cpsr_nzcv);
                dst_s = ok ? arg_u64(op.args[1]) : arg_u64(op.args[2]);
                break;
            }
            case IR::Opcode::ConditionalSelectNZCV: {
                const bool ok = eval_cond(static_cast<IR::Cond>(op.args[0].imm), state.cpsr_nzcv);
                dst_s = (ok ? arg_u32(op.args[1]) : arg_u32(op.args[2])) & 0xF0000000u;
                break;
            }

            // -------- Shifts & Rotates --------
            case IR::Opcode::LogicalShiftLeft32: {
                const u32 x = arg_u32(op.args[0]);
                const u8 sh = arg_u8(op.args[1]);
                bool c = arg_u1(op.args[2]);
                u32 r = 0;
                if (sh == 0) {
                    r = x;
                } else if (sh < 32) {
                    c = ((x >> (32 - sh)) & 1u) != 0;
                    r = x << sh;
                } else if (sh == 32) {
                    c = (x & 1u) != 0;
                    r = 0;
                } else {
                    c = false;
                    r = 0;
                }
                dst_s = r;
                dst_f = nz_flags32(r) | (c ? 2u : 0u);
                break;
            }
            case IR::Opcode::LogicalShiftLeft64: {
                const u64 x = arg_u64(op.args[0]);
                const u8 sh = arg_u8(op.args[1]);
                const u64 r = (sh >= 64) ? 0ull : (x << sh);
                dst_s = r;
                dst_f = nz_flags64(r);
                break;
            }
            case IR::Opcode::LogicalShiftRight32: {
                const u32 x = arg_u32(op.args[0]);
                const u8 sh = arg_u8(op.args[1]);
                bool c = arg_u1(op.args[2]);
                u32 r = 0;
                if (sh == 0) {
                    r = x;
                } else if (sh < 32) {
                    c = ((x >> (sh - 1)) & 1u) != 0;
                    r = x >> sh;
                } else if (sh == 32) {
                    c = (x >> 31) != 0;
                    r = 0;
                } else {
                    c = false;
                    r = 0;
                }
                dst_s = r;
                dst_f = nz_flags32(r) | (c ? 2u : 0u);
                break;
            }
            case IR::Opcode::LogicalShiftRight64: {
                const u64 x = arg_u64(op.args[0]);
                const u8 sh = arg_u8(op.args[1]);
                const u64 r = (sh >= 64) ? 0ull : (x >> sh);
                dst_s = r;
                dst_f = nz_flags64(r);
                break;
            }
            case IR::Opcode::ArithmeticShiftRight32: {
                const u32 x = arg_u32(op.args[0]);
                const u8 sh = arg_u8(op.args[1]);
                bool c = arg_u1(op.args[2]);
                u32 r = 0;
                if (sh == 0) {
                    r = x;
                } else if (sh < 32) {
                    c = ((x >> (sh - 1)) & 1u) != 0;
                    r = static_cast<u32>(static_cast<s32>(x) >> sh);
                } else {
                    c = (x >> 31) != 0;
                    r = c ? 0xFFFFFFFFu : 0u;
                }
                dst_s = r;
                dst_f = nz_flags32(r) | (c ? 2u : 0u);
                break;
            }
            case IR::Opcode::ArithmeticShiftRight64: {
                const u64 x = arg_u64(op.args[0]);
                const u8 sh = arg_u8(op.args[1]);
                const u64 r = (sh >= 64) ? ((x >> 63) ? ~0ull : 0ull)
                                         : static_cast<u64>(static_cast<s64>(x) >> sh);
                dst_s = r;
                dst_f = nz_flags64(r);
                break;
            }
            case IR::Opcode::RotateRight32: {
                const u32 x = arg_u32(op.args[0]);
                const u8 sh = arg_u8(op.args[1]);
                bool c = arg_u1(op.args[2]);
                u32 r = x;
                if (sh != 0) {
                    const u8 m = sh & 31u;
                    r = m ? std::rotr(x, m) : x;
                    c = (r >> 31) != 0;
                }
                dst_s = r;
                dst_f = nz_flags32(r) | (c ? 2u : 0u);
                break;
            }
            case IR::Opcode::RotateRight64: {
                const u64 x = arg_u64(op.args[0]);
                const u8 sh = arg_u8(op.args[1]) & 63u;
                dst_s = sh ? std::rotr(x, sh) : x;
                break;
            }
            case IR::Opcode::RotateRightExtended: {
                const u32 x = arg_u32(op.args[0]);
                const bool cin = arg_u1(op.args[1]);
                const bool cout = (x & 1u) != 0;
                const u32 r = (x >> 1) | (cin ? 0x80000000u : 0u);
                dst_s = r;
                dst_f = nz_flags32(r) | (cout ? 2u : 0u);
                break;
            }
            case IR::Opcode::LogicalShiftLeftMasked32:
                dst_s = arg_u32(op.args[0]) << (arg_u32(op.args[1]) & 31u);
                break;
            case IR::Opcode::LogicalShiftLeftMasked64:
                dst_s = arg_u64(op.args[0]) << (arg_u64(op.args[1]) & 63u);
                break;
            case IR::Opcode::LogicalShiftRightMasked32:
                dst_s = arg_u32(op.args[0]) >> (arg_u32(op.args[1]) & 31u);
                break;
            case IR::Opcode::LogicalShiftRightMasked64:
                dst_s = arg_u64(op.args[0]) >> (arg_u64(op.args[1]) & 63u);
                break;
            case IR::Opcode::ArithmeticShiftRightMasked32:
                dst_s = static_cast<u32>(static_cast<s32>(arg_u32(op.args[0])) >> (arg_u32(op.args[1]) & 31u));
                break;
            case IR::Opcode::ArithmeticShiftRightMasked64:
                dst_s = static_cast<u64>(static_cast<s64>(arg_u64(op.args[0])) >> (arg_u64(op.args[1]) & 63u));
                break;
            case IR::Opcode::RotateRightMasked32:
                dst_s = std::rotr(arg_u32(op.args[0]), static_cast<int>(arg_u32(op.args[1]) & 31u));
                break;
            case IR::Opcode::RotateRightMasked64:
                dst_s = std::rotr(arg_u64(op.args[0]), static_cast<int>(arg_u64(op.args[1]) & 63u));
                break;

            // -------- Integer Arithmetic & Logic --------
            case IR::Opcode::Add32:
                dst_s = add32_flags(arg_u32(op.args[0]), arg_u32(op.args[1]), arg_u1(op.args[2]), dst_f);
                break;
            case IR::Opcode::Add64:
                dst_s = add64_flags(arg_u64(op.args[0]), arg_u64(op.args[1]), arg_u1(op.args[2]), dst_f);
                break;
            case IR::Opcode::Sub32:
                dst_s = sub32_flags(arg_u32(op.args[0]), arg_u32(op.args[1]), arg_u1(op.args[2]), dst_f);
                break;
            case IR::Opcode::Sub64:
                dst_s = sub64_flags(arg_u64(op.args[0]), arg_u64(op.args[1]), arg_u1(op.args[2]), dst_f);
                break;
            case IR::Opcode::Mul32: {
                const u32 r = arg_u32(op.args[0]) * arg_u32(op.args[1]);
                dst_s = r;
                dst_f = nz_flags32(r);
                break;
            }
            case IR::Opcode::Mul64: {
                const u64 r = arg_u64(op.args[0]) * arg_u64(op.args[1]);
                dst_s = r;
                dst_f = nz_flags64(r);
                break;
            }
            case IR::Opcode::SignedMultiplyHigh64: {
                const __int128 p = static_cast<__int128>(static_cast<s64>(arg_u64(op.args[0]))) *
                                   static_cast<__int128>(static_cast<s64>(arg_u64(op.args[1])));
                dst_s = static_cast<u64>(static_cast<unsigned __int128>(p) >> 64);
                break;
            }
            case IR::Opcode::UnsignedMultiplyHigh64: {
                const unsigned __int128 p = static_cast<unsigned __int128>(arg_u64(op.args[0])) *
                                            static_cast<unsigned __int128>(arg_u64(op.args[1]));
                dst_s = static_cast<u64>(p >> 64);
                break;
            }
            case IR::Opcode::UnsignedDiv32: {
                const u32 b = arg_u32(op.args[1]);
                dst_s = b ? (arg_u32(op.args[0]) / b) : 0u;
                break;
            }
            case IR::Opcode::UnsignedDiv64: {
                const u64 b = arg_u64(op.args[1]);
                dst_s = b ? (arg_u64(op.args[0]) / b) : 0ull;
                break;
            }
            case IR::Opcode::SignedDiv32: {
                const s32 a = static_cast<s32>(arg_u32(op.args[0]));
                const s32 b = static_cast<s32>(arg_u32(op.args[1]));
                if (b == 0) dst_s = 0;
                else if (a == std::numeric_limits<s32>::min() && b == -1) dst_s = static_cast<u32>(a);
                else dst_s = static_cast<u32>(a / b);
                break;
            }
            case IR::Opcode::SignedDiv64: {
                const s64 a = static_cast<s64>(arg_u64(op.args[0]));
                const s64 b = static_cast<s64>(arg_u64(op.args[1]));
                if (b == 0) dst_s = 0;
                else if (a == std::numeric_limits<s64>::min() && b == -1) dst_s = static_cast<u64>(a);
                else dst_s = static_cast<u64>(a / b);
                break;
            }
            case IR::Opcode::And32: {
                const u32 r = arg_u32(op.args[0]) & arg_u32(op.args[1]);
                dst_s = r;
                dst_f = nz_flags32(r);
                break;
            }
            case IR::Opcode::And64: {
                const u64 r = arg_u64(op.args[0]) & arg_u64(op.args[1]);
                dst_s = r;
                dst_f = nz_flags64(r);
                break;
            }
            case IR::Opcode::AndNot32: {
                const u32 r = arg_u32(op.args[0]) & ~arg_u32(op.args[1]);
                dst_s = r;
                dst_f = nz_flags32(r);
                break;
            }
            case IR::Opcode::AndNot64: {
                const u64 r = arg_u64(op.args[0]) & ~arg_u64(op.args[1]);
                dst_s = r;
                dst_f = nz_flags64(r);
                break;
            }
            case IR::Opcode::Eor32: {
                const u32 r = arg_u32(op.args[0]) ^ arg_u32(op.args[1]);
                dst_s = r;
                dst_f = nz_flags32(r);
                break;
            }
            case IR::Opcode::Eor64: {
                const u64 r = arg_u64(op.args[0]) ^ arg_u64(op.args[1]);
                dst_s = r;
                dst_f = nz_flags64(r);
                break;
            }
            case IR::Opcode::Or32: {
                const u32 r = arg_u32(op.args[0]) | arg_u32(op.args[1]);
                dst_s = r;
                dst_f = nz_flags32(r);
                break;
            }
            case IR::Opcode::Or64: {
                const u64 r = arg_u64(op.args[0]) | arg_u64(op.args[1]);
                dst_s = r;
                dst_f = nz_flags64(r);
                break;
            }
            case IR::Opcode::Not32: {
                const u32 r = ~arg_u32(op.args[0]);
                dst_s = r;
                dst_f = nz_flags32(r);
                break;
            }
            case IR::Opcode::Not64: {
                const u64 r = ~arg_u64(op.args[0]);
                dst_s = r;
                dst_f = nz_flags64(r);
                break;
            }
            case IR::Opcode::SignExtendByteToWord:
                dst_s = static_cast<u32>(static_cast<s32>(static_cast<s8>(arg_u8(op.args[0]))));
                break;
            case IR::Opcode::SignExtendHalfToWord:
                dst_s = static_cast<u32>(static_cast<s32>(static_cast<s16>(arg_u16(op.args[0]))));
                break;
            case IR::Opcode::SignExtendByteToLong:
                dst_s = static_cast<u64>(static_cast<s64>(static_cast<s8>(arg_u8(op.args[0]))));
                break;
            case IR::Opcode::SignExtendHalfToLong:
                dst_s = static_cast<u64>(static_cast<s64>(static_cast<s16>(arg_u16(op.args[0]))));
                break;
            case IR::Opcode::SignExtendWordToLong:
                dst_s = static_cast<u64>(static_cast<s64>(static_cast<s32>(arg_u32(op.args[0]))));
                break;
            case IR::Opcode::ZeroExtendByteToWord:
                dst_s = arg_u8(op.args[0]);
                break;
            case IR::Opcode::ZeroExtendHalfToWord:
                dst_s = arg_u16(op.args[0]);
                break;
            case IR::Opcode::ZeroExtendByteToLong:
                dst_s = arg_u8(op.args[0]);
                break;
            case IR::Opcode::ZeroExtendHalfToLong:
                dst_s = arg_u16(op.args[0]);
                break;
            case IR::Opcode::ZeroExtendWordToLong:
                dst_s = arg_u32(op.args[0]);
                break;
            case IR::Opcode::ZeroExtendLongToQuad:
                dst_v = Vec128::from_u64(arg_u64(op.args[0]), 0);
                break;
            case IR::Opcode::ByteReverseWord:
                dst_s = std::byteswap(arg_u32(op.args[0]));
                break;
            case IR::Opcode::ByteReverseHalf:
                dst_s = std::byteswap(arg_u16(op.args[0]));
                break;
            case IR::Opcode::ByteReverseDual:
                dst_s = std::byteswap(arg_u64(op.args[0]));
                break;
            case IR::Opcode::CountLeadingZeros32:
                dst_s = static_cast<u32>(std::countl_zero(arg_u32(op.args[0])));
                break;
            case IR::Opcode::CountLeadingZeros64:
                dst_s = static_cast<u64>(std::countl_zero(arg_u64(op.args[0])));
                break;
            case IR::Opcode::ExtractRegister32: {
                // Dynarmic convention (emit_arm64_data_processing.cpp): EXTR(op2, op1, lsb)
                const u64 op1 = arg_u32(op.args[0]);
                const u64 op2 = arg_u32(op.args[1]);
                const u8 lsb = arg_u8(op.args[2]) & 31u;
                dst_s = static_cast<u32>(((op2 << 32) | op1) >> lsb);
                break;
            }
            case IR::Opcode::ExtractRegister64: {
                const unsigned __int128 op1 = arg_u64(op.args[0]);
                const unsigned __int128 op2 = arg_u64(op.args[1]);
                const u8 lsb = arg_u8(op.args[2]) & 63u;
                dst_s = static_cast<u64>(((op2 << 64) | op1) >> lsb);
                break;
            }
            case IR::Opcode::ReplicateBit32: {
                const u32 v = arg_u32(op.args[0]);
                const u8 bit = arg_u8(op.args[1]) & 31u;
                dst_s = ((v >> bit) & 1u) ? 0xFFFFFFFFu : 0u;
                break;
            }
            case IR::Opcode::ReplicateBit64: {
                const u64 v = arg_u64(op.args[0]);
                const u8 bit = arg_u8(op.args[1]) & 63u;
                dst_s = ((v >> bit) & 1ull) ? ~0ull : 0ull;
                break;
            }
            case IR::Opcode::MaxSigned32:
                dst_s = static_cast<u32>(std::max(static_cast<s32>(arg_u32(op.args[0])), static_cast<s32>(arg_u32(op.args[1]))));
                break;
            case IR::Opcode::MaxSigned64:
                dst_s = static_cast<u64>(std::max(static_cast<s64>(arg_u64(op.args[0])), static_cast<s64>(arg_u64(op.args[1]))));
                break;
            case IR::Opcode::MaxUnsigned32:
                dst_s = std::max(arg_u32(op.args[0]), arg_u32(op.args[1]));
                break;
            case IR::Opcode::MaxUnsigned64:
                dst_s = std::max(arg_u64(op.args[0]), arg_u64(op.args[1]));
                break;
            case IR::Opcode::MinSigned32:
                dst_s = static_cast<u32>(std::min(static_cast<s32>(arg_u32(op.args[0])), static_cast<s32>(arg_u32(op.args[1]))));
                break;
            case IR::Opcode::MinSigned64:
                dst_s = static_cast<u64>(std::min(static_cast<s64>(arg_u64(op.args[0])), static_cast<s64>(arg_u64(op.args[1]))));
                break;
            case IR::Opcode::MinUnsigned32:
                dst_s = std::min(arg_u32(op.args[0]), arg_u32(op.args[1]));
                break;
            case IR::Opcode::MinUnsigned64:
                dst_s = std::min(arg_u64(op.args[0]), arg_u64(op.args[1]));
                break;

            // -------- Scalar Saturation --------
            case IR::Opcode::SignedSaturatedAddWithFlag32: {
                bool ov = false;
                dst_s = static_cast<u32>(sat_add_s<s32>(static_cast<s32>(arg_u32(op.args[0])), static_cast<s32>(arg_u32(op.args[1])), ov));
                dst_f = ov ? 1u : 0u;
                break;
            }
            case IR::Opcode::SignedSaturatedSubWithFlag32: {
                bool ov = false;
                dst_s = static_cast<u32>(sat_sub_s<s32>(static_cast<s32>(arg_u32(op.args[0])), static_cast<s32>(arg_u32(op.args[1])), ov));
                dst_f = ov ? 1u : 0u;
                break;
            }
            case IR::Opcode::SignedSaturation: {
                const s32 v = static_cast<s32>(arg_u32(op.args[0]));
                const u8 n = arg_u8(op.args[1]);
                if (n >= 32) {
                    dst_s = static_cast<u32>(v);
                    dst_f = 0;
                } else {
                    const s32 maxv = (1 << (n - 1)) - 1;
                    const s32 minv = -(1 << (n - 1));
                    bool ov = false;
                    s32 r = v;
                    if (v > maxv) { r = maxv; ov = true; }
                    else if (v < minv) { r = minv; ov = true; }
                    dst_s = static_cast<u32>(r);
                    dst_f = ov ? 1u : 0u;
                }
                break;
            }
            case IR::Opcode::UnsignedSaturation: {
                const s32 v = static_cast<s32>(arg_u32(op.args[0]));
                const u8 n = arg_u8(op.args[1]);
                const u32 maxv = (n >= 32) ? 0xFFFFFFFFu : ((1u << n) - 1u);
                bool ov = false;
                u32 r = 0;
                if (v < 0) { r = 0; ov = true; }
                else if (static_cast<u32>(v) > maxv) { r = maxv; ov = true; }
                else r = static_cast<u32>(v);
                dst_s = r;
                dst_f = ov ? 1u : 0u;
                break;
            }
            case IR::Opcode::SignedSaturatedAdd8:  { bool s = false; dst_s = static_cast<u8>(sat_add_s<s8>(static_cast<s8>(arg_u8(op.args[0])), static_cast<s8>(arg_u8(op.args[1])), s)); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::SignedSaturatedAdd16: { bool s = false; dst_s = static_cast<u16>(sat_add_s<s16>(static_cast<s16>(arg_u16(op.args[0])), static_cast<s16>(arg_u16(op.args[1])), s)); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::SignedSaturatedAdd32: { bool s = false; dst_s = static_cast<u32>(sat_add_s<s32>(static_cast<s32>(arg_u32(op.args[0])), static_cast<s32>(arg_u32(op.args[1])), s)); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::SignedSaturatedAdd64: { bool s = false; dst_s = static_cast<u64>(sat_add_s<s64>(static_cast<s64>(arg_u64(op.args[0])), static_cast<s64>(arg_u64(op.args[1])), s)); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::SignedSaturatedSub8:  { bool s = false; dst_s = static_cast<u8>(sat_sub_s<s8>(static_cast<s8>(arg_u8(op.args[0])), static_cast<s8>(arg_u8(op.args[1])), s)); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::SignedSaturatedSub16: { bool s = false; dst_s = static_cast<u16>(sat_sub_s<s16>(static_cast<s16>(arg_u16(op.args[0])), static_cast<s16>(arg_u16(op.args[1])), s)); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::SignedSaturatedSub32: { bool s = false; dst_s = static_cast<u32>(sat_sub_s<s32>(static_cast<s32>(arg_u32(op.args[0])), static_cast<s32>(arg_u32(op.args[1])), s)); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::SignedSaturatedSub64: { bool s = false; dst_s = static_cast<u64>(sat_sub_s<s64>(static_cast<s64>(arg_u64(op.args[0])), static_cast<s64>(arg_u64(op.args[1])), s)); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::UnsignedSaturatedAdd8:  { bool s = false; dst_s = sat_add_u<u8>(arg_u8(op.args[0]), arg_u8(op.args[1]), s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::UnsignedSaturatedAdd16: { bool s = false; dst_s = sat_add_u<u16>(arg_u16(op.args[0]), arg_u16(op.args[1]), s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::UnsignedSaturatedAdd32: { bool s = false; dst_s = sat_add_u<u32>(arg_u32(op.args[0]), arg_u32(op.args[1]), s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::UnsignedSaturatedAdd64: { bool s = false; dst_s = sat_add_u<u64>(arg_u64(op.args[0]), arg_u64(op.args[1]), s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::UnsignedSaturatedSub8:  { bool s = false; dst_s = sat_sub_u<u8>(arg_u8(op.args[0]), arg_u8(op.args[1]), s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::UnsignedSaturatedSub16: { bool s = false; dst_s = sat_sub_u<u16>(arg_u16(op.args[0]), arg_u16(op.args[1]), s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::UnsignedSaturatedSub32: { bool s = false; dst_s = sat_sub_u<u32>(arg_u32(op.args[0]), arg_u32(op.args[1]), s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::UnsignedSaturatedSub64: { bool s = false; dst_s = sat_sub_u<u64>(arg_u64(op.args[0]), arg_u64(op.args[1]), s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::SignedSaturatedDoublingMultiplyReturnHigh16: {
                bool s = false;
                dst_s = static_cast<u16>(sqdmulh<s16>(static_cast<s16>(arg_u16(op.args[0])), static_cast<s16>(arg_u16(op.args[1])), false, s));
                if (s) state.fpsr |= 0x08000000u;
                break;
            }
            case IR::Opcode::SignedSaturatedDoublingMultiplyReturnHigh32: {
                bool s = false;
                dst_s = static_cast<u32>(sqdmulh<s32>(static_cast<s32>(arg_u32(op.args[0])), static_cast<s32>(arg_u32(op.args[1])), false, s));
                if (s) state.fpsr |= 0x08000000u;
                break;
            }

            // -------- Packed SIMD32 --------
            case IR::Opcode::PackedAddU8: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                u32 r = 0, ge = 0;
                for (int i = 0; i < 4; ++i) {
                    const u32 sum = ((a >> (i * 8)) & 0xFFu) + ((b >> (i * 8)) & 0xFFu);
                    r |= (sum & 0xFFu) << (i * 8);
                    if (sum >= 0x100u) ge |= 0xFFu << (i * 8);
                }
                dst_s = r; dst_f = ge;
                break;
            }
            case IR::Opcode::PackedAddS8: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                u32 r = 0, ge = 0;
                for (int i = 0; i < 4; ++i) {
                    const s32 sum = static_cast<s8>((a >> (i * 8)) & 0xFFu) + static_cast<s8>((b >> (i * 8)) & 0xFFu);
                    r |= (static_cast<u32>(sum) & 0xFFu) << (i * 8);
                    if (sum >= 0) ge |= 0xFFu << (i * 8);
                }
                dst_s = r; dst_f = ge;
                break;
            }
            case IR::Opcode::PackedSubU8: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                u32 r = 0, ge = 0;
                for (int i = 0; i < 4; ++i) {
                    const s32 diff = static_cast<s32>((a >> (i * 8)) & 0xFFu) - static_cast<s32>((b >> (i * 8)) & 0xFFu);
                    r |= (static_cast<u32>(diff) & 0xFFu) << (i * 8);
                    if (diff >= 0) ge |= 0xFFu << (i * 8);
                }
                dst_s = r; dst_f = ge;
                break;
            }
            case IR::Opcode::PackedSubS8: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                u32 r = 0, ge = 0;
                for (int i = 0; i < 4; ++i) {
                    const s32 diff = static_cast<s8>((a >> (i * 8)) & 0xFFu) - static_cast<s8>((b >> (i * 8)) & 0xFFu);
                    r |= (static_cast<u32>(diff) & 0xFFu) << (i * 8);
                    if (diff >= 0) ge |= 0xFFu << (i * 8);
                }
                dst_s = r; dst_f = ge;
                break;
            }
            case IR::Opcode::PackedAddU16: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                const u32 s0 = (a & 0xFFFFu) + (b & 0xFFFFu);
                const u32 s1 = (a >> 16) + (b >> 16);
                dst_s = (s0 & 0xFFFFu) | ((s1 & 0xFFFFu) << 16);
                dst_f = arm_ge_expand_halves(s0 >= 0x10000u, s1 >= 0x10000u);
                break;
            }
            case IR::Opcode::PackedAddS16: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                const s32 s0 = static_cast<s16>(a & 0xFFFFu) + static_cast<s16>(b & 0xFFFFu);
                const s32 s1 = static_cast<s16>(a >> 16) + static_cast<s16>(b >> 16);
                dst_s = (static_cast<u32>(s0) & 0xFFFFu) | ((static_cast<u32>(s1) & 0xFFFFu) << 16);
                dst_f = arm_ge_expand_halves(s0 >= 0, s1 >= 0);
                break;
            }
            case IR::Opcode::PackedSubU16: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                const s32 d0 = static_cast<s32>(a & 0xFFFFu) - static_cast<s32>(b & 0xFFFFu);
                const s32 d1 = static_cast<s32>(a >> 16) - static_cast<s32>(b >> 16);
                dst_s = (static_cast<u32>(d0) & 0xFFFFu) | ((static_cast<u32>(d1) & 0xFFFFu) << 16);
                dst_f = arm_ge_expand_halves(d0 >= 0, d1 >= 0);
                break;
            }
            case IR::Opcode::PackedSubS16: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                const s32 d0 = static_cast<s16>(a & 0xFFFFu) - static_cast<s16>(b & 0xFFFFu);
                const s32 d1 = static_cast<s16>(a >> 16) - static_cast<s16>(b >> 16);
                dst_s = (static_cast<u32>(d0) & 0xFFFFu) | ((static_cast<u32>(d1) & 0xFFFFu) << 16);
                dst_f = arm_ge_expand_halves(d0 >= 0, d1 >= 0);
                break;
            }
            case IR::Opcode::PackedAddSubU16: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                const s32 d0 = static_cast<s32>(a & 0xFFFFu) - static_cast<s32>(b >> 16);
                const u32 s1 = (a >> 16) + (b & 0xFFFFu);
                dst_s = (static_cast<u32>(d0) & 0xFFFFu) | ((s1 & 0xFFFFu) << 16);
                dst_f = arm_ge_expand_halves(d0 >= 0, s1 >= 0x10000u);
                break;
            }
            case IR::Opcode::PackedAddSubS16: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                const s32 d0 = static_cast<s16>(a & 0xFFFFu) - static_cast<s16>(b >> 16);
                const s32 s1 = static_cast<s16>(a >> 16) + static_cast<s16>(b & 0xFFFFu);
                dst_s = (static_cast<u32>(d0) & 0xFFFFu) | ((static_cast<u32>(s1) & 0xFFFFu) << 16);
                dst_f = arm_ge_expand_halves(d0 >= 0, s1 >= 0);
                break;
            }
            case IR::Opcode::PackedSubAddU16: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                const u32 s0 = (a & 0xFFFFu) + (b >> 16);
                const s32 d1 = static_cast<s32>(a >> 16) - static_cast<s32>(b & 0xFFFFu);
                dst_s = (s0 & 0xFFFFu) | ((static_cast<u32>(d1) & 0xFFFFu) << 16);
                dst_f = arm_ge_expand_halves(s0 >= 0x10000u, d1 >= 0);
                break;
            }
            case IR::Opcode::PackedSubAddS16: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                const s32 s0 = static_cast<s16>(a & 0xFFFFu) + static_cast<s16>(b >> 16);
                const s32 d1 = static_cast<s16>(a >> 16) - static_cast<s16>(b & 0xFFFFu);
                dst_s = (static_cast<u32>(s0) & 0xFFFFu) | ((static_cast<u32>(d1) & 0xFFFFu) << 16);
                dst_f = arm_ge_expand_halves(s0 >= 0, d1 >= 0);
                break;
            }
            case IR::Opcode::PackedHalvingAddU8: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                u32 r = 0;
                for (int i = 0; i < 4; ++i) r |= ((((a >> (i * 8)) & 0xFFu) + ((b >> (i * 8)) & 0xFFu)) >> 1) << (i * 8);
                dst_s = r;
                break;
            }
            case IR::Opcode::PackedHalvingAddS8: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                u32 r = 0;
                for (int i = 0; i < 4; ++i) r |= (static_cast<u32>((static_cast<s8>((a >> (i * 8)) & 0xFFu) + static_cast<s8>((b >> (i * 8)) & 0xFFu)) >> 1) & 0xFFu) << (i * 8);
                dst_s = r;
                break;
            }
            case IR::Opcode::PackedHalvingSubU8: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                u32 r = 0;
                for (int i = 0; i < 4; ++i) r |= (static_cast<u32>((static_cast<s32>((a >> (i * 8)) & 0xFFu) - static_cast<s32>((b >> (i * 8)) & 0xFFu)) >> 1) & 0xFFu) << (i * 8);
                dst_s = r;
                break;
            }
            case IR::Opcode::PackedHalvingSubS8: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                u32 r = 0;
                for (int i = 0; i < 4; ++i) r |= (static_cast<u32>((static_cast<s8>((a >> (i * 8)) & 0xFFu) - static_cast<s8>((b >> (i * 8)) & 0xFFu)) >> 1) & 0xFFu) << (i * 8);
                dst_s = r;
                break;
            }
            case IR::Opcode::PackedHalvingAddU16: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                dst_s = (((a & 0xFFFFu) + (b & 0xFFFFu)) >> 1) | ((((a >> 16) + (b >> 16)) >> 1) << 16);
                break;
            }
            case IR::Opcode::PackedHalvingAddS16: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                const u32 lo = static_cast<u32>((static_cast<s16>(a) + static_cast<s16>(b)) >> 1) & 0xFFFFu;
                const u32 hi = static_cast<u32>((static_cast<s16>(a >> 16) + static_cast<s16>(b >> 16)) >> 1) & 0xFFFFu;
                dst_s = lo | (hi << 16);
                break;
            }
            case IR::Opcode::PackedHalvingSubU16: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                const u32 lo = static_cast<u32>((static_cast<s32>(a & 0xFFFFu) - static_cast<s32>(b & 0xFFFFu)) >> 1) & 0xFFFFu;
                const u32 hi = static_cast<u32>((static_cast<s32>(a >> 16) - static_cast<s32>(b >> 16)) >> 1) & 0xFFFFu;
                dst_s = lo | (hi << 16);
                break;
            }
            case IR::Opcode::PackedHalvingSubS16: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                const u32 lo = static_cast<u32>((static_cast<s16>(a) - static_cast<s16>(b)) >> 1) & 0xFFFFu;
                const u32 hi = static_cast<u32>((static_cast<s16>(a >> 16) - static_cast<s16>(b >> 16)) >> 1) & 0xFFFFu;
                dst_s = lo | (hi << 16);
                break;
            }
            case IR::Opcode::PackedHalvingAddSubU16: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                const u32 lo = static_cast<u32>((static_cast<s32>(a & 0xFFFFu) - static_cast<s32>(b >> 16)) >> 1) & 0xFFFFu;
                const u32 hi = (((a >> 16) + (b & 0xFFFFu)) >> 1) & 0xFFFFu;
                dst_s = lo | (hi << 16);
                break;
            }
            case IR::Opcode::PackedHalvingAddSubS16: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                const u32 lo = static_cast<u32>((static_cast<s16>(a) - static_cast<s16>(b >> 16)) >> 1) & 0xFFFFu;
                const u32 hi = static_cast<u32>((static_cast<s16>(a >> 16) + static_cast<s16>(b)) >> 1) & 0xFFFFu;
                dst_s = lo | (hi << 16);
                break;
            }
            case IR::Opcode::PackedHalvingSubAddU16: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                const u32 lo = (((a & 0xFFFFu) + (b >> 16)) >> 1) & 0xFFFFu;
                const u32 hi = static_cast<u32>((static_cast<s32>(a >> 16) - static_cast<s32>(b & 0xFFFFu)) >> 1) & 0xFFFFu;
                dst_s = lo | (hi << 16);
                break;
            }
            case IR::Opcode::PackedHalvingSubAddS16: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                const u32 lo = static_cast<u32>((static_cast<s16>(a) + static_cast<s16>(b >> 16)) >> 1) & 0xFFFFu;
                const u32 hi = static_cast<u32>((static_cast<s16>(a >> 16) - static_cast<s16>(b)) >> 1) & 0xFFFFu;
                dst_s = lo | (hi << 16);
                break;
            }
            case IR::Opcode::PackedSaturatedAddU8: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                u32 r = 0; bool s = false;
                for (int i = 0; i < 4; ++i) r |= static_cast<u32>(sat_add_u<u8>(static_cast<u8>(a >> (i * 8)), static_cast<u8>(b >> (i * 8)), s)) << (i * 8);
                dst_s = r;
                break;
            }
            case IR::Opcode::PackedSaturatedAddS8: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                u32 r = 0; bool s = false;
                for (int i = 0; i < 4; ++i) r |= static_cast<u32>(static_cast<u8>(sat_add_s<s8>(static_cast<s8>(a >> (i * 8)), static_cast<s8>(b >> (i * 8)), s))) << (i * 8);
                dst_s = r;
                break;
            }
            case IR::Opcode::PackedSaturatedSubU8: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                u32 r = 0; bool s = false;
                for (int i = 0; i < 4; ++i) r |= static_cast<u32>(sat_sub_u<u8>(static_cast<u8>(a >> (i * 8)), static_cast<u8>(b >> (i * 8)), s)) << (i * 8);
                dst_s = r;
                break;
            }
            case IR::Opcode::PackedSaturatedSubS8: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                u32 r = 0; bool s = false;
                for (int i = 0; i < 4; ++i) r |= static_cast<u32>(static_cast<u8>(sat_sub_s<s8>(static_cast<s8>(a >> (i * 8)), static_cast<s8>(b >> (i * 8)), s))) << (i * 8);
                dst_s = r;
                break;
            }
            case IR::Opcode::PackedSaturatedAddU16: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                bool s = false;
                dst_s = sat_add_u<u16>(static_cast<u16>(a), static_cast<u16>(b), s) |
                           (static_cast<u32>(sat_add_u<u16>(static_cast<u16>(a >> 16), static_cast<u16>(b >> 16), s)) << 16);
                break;
            }
            case IR::Opcode::PackedSaturatedAddS16: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                bool s = false;
                dst_s = static_cast<u16>(sat_add_s<s16>(static_cast<s16>(a), static_cast<s16>(b), s)) |
                           (static_cast<u32>(static_cast<u16>(sat_add_s<s16>(static_cast<s16>(a >> 16), static_cast<s16>(b >> 16), s))) << 16);
                break;
            }
            case IR::Opcode::PackedSaturatedSubU16: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                bool s = false;
                dst_s = sat_sub_u<u16>(static_cast<u16>(a), static_cast<u16>(b), s) |
                           (static_cast<u32>(sat_sub_u<u16>(static_cast<u16>(a >> 16), static_cast<u16>(b >> 16), s)) << 16);
                break;
            }
            case IR::Opcode::PackedSaturatedSubS16: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                bool s = false;
                dst_s = static_cast<u16>(sat_sub_s<s16>(static_cast<s16>(a), static_cast<s16>(b), s)) |
                           (static_cast<u32>(static_cast<u16>(sat_sub_s<s16>(static_cast<s16>(a >> 16), static_cast<s16>(b >> 16), s))) << 16);
                break;
            }
            case IR::Opcode::PackedAbsDiffSumU8: {
                const u32 a = arg_u32(op.args[0]), b = arg_u32(op.args[1]);
                u32 sum = 0;
                for (int i = 0; i < 4; ++i) {
                    const int x = static_cast<int>((a >> (i * 8)) & 0xFFu);
                    const int y = static_cast<int>((b >> (i * 8)) & 0xFFu);
                    sum += static_cast<u32>(x > y ? x - y : y - x);
                }
                dst_s = sum;
                break;
            }
            case IR::Opcode::PackedSelect: {
                // Dynarmic emit_arm64_packed.cpp: BSL(ge, b, a) -> (b & ge) | (a & ~ge)
                const u32 ge = arg_u32(op.args[0]), a = arg_u32(op.args[1]), b = arg_u32(op.args[2]);
                dst_s = (b & ge) | (a & ~ge);
                break;
            }

            // -------- Vector Saturated --------
#if defined(__aarch64__)
            case IR::Opcode::VectorSignedSaturatedAdd8:    { auto a = neon::as_s8(arg_vec(op.args[0])),  b = neon::as_s8(arg_vec(op.args[1]));  auto r = vqaddq_s8(a, b);  if (neon::diff_any_u8(vreinterpretq_u8_s8(r),  vreinterpretq_u8_s8(vaddq_s8(a, b))))   state.fpsr |= 0x08000000u; dst_v = neon::from(r); break; }
            case IR::Opcode::VectorSignedSaturatedAdd16:   { auto a = neon::as_s16(arg_vec(op.args[0])), b = neon::as_s16(arg_vec(op.args[1])); auto r = vqaddq_s16(a, b); if (neon::diff_any_u8(vreinterpretq_u8_s16(r), vreinterpretq_u8_s16(vaddq_s16(a, b)))) state.fpsr |= 0x08000000u; dst_v = neon::from(r); break; }
            case IR::Opcode::VectorSignedSaturatedAdd32:   { auto a = neon::as_s32(arg_vec(op.args[0])), b = neon::as_s32(arg_vec(op.args[1])); auto r = vqaddq_s32(a, b); if (neon::diff_any_u8(vreinterpretq_u8_s32(r), vreinterpretq_u8_s32(vaddq_s32(a, b)))) state.fpsr |= 0x08000000u; dst_v = neon::from(r); break; }
            case IR::Opcode::VectorSignedSaturatedAdd64:   { auto a = neon::as_s64(arg_vec(op.args[0])), b = neon::as_s64(arg_vec(op.args[1])); auto r = vqaddq_s64(a, b); if (neon::diff_any_u8(vreinterpretq_u8_s64(r), vreinterpretq_u8_s64(vaddq_s64(a, b)))) state.fpsr |= 0x08000000u; dst_v = neon::from(r); break; }
            case IR::Opcode::VectorSignedSaturatedSub8:    { auto a = neon::as_s8(arg_vec(op.args[0])),  b = neon::as_s8(arg_vec(op.args[1]));  auto r = vqsubq_s8(a, b);  if (neon::diff_any_u8(vreinterpretq_u8_s8(r),  vreinterpretq_u8_s8(vsubq_s8(a, b))))   state.fpsr |= 0x08000000u; dst_v = neon::from(r); break; }
            case IR::Opcode::VectorSignedSaturatedSub16:   { auto a = neon::as_s16(arg_vec(op.args[0])), b = neon::as_s16(arg_vec(op.args[1])); auto r = vqsubq_s16(a, b); if (neon::diff_any_u8(vreinterpretq_u8_s16(r), vreinterpretq_u8_s16(vsubq_s16(a, b)))) state.fpsr |= 0x08000000u; dst_v = neon::from(r); break; }
            case IR::Opcode::VectorSignedSaturatedSub32:   { auto a = neon::as_s32(arg_vec(op.args[0])), b = neon::as_s32(arg_vec(op.args[1])); auto r = vqsubq_s32(a, b); if (neon::diff_any_u8(vreinterpretq_u8_s32(r), vreinterpretq_u8_s32(vsubq_s32(a, b)))) state.fpsr |= 0x08000000u; dst_v = neon::from(r); break; }
            case IR::Opcode::VectorSignedSaturatedSub64:   { auto a = neon::as_s64(arg_vec(op.args[0])), b = neon::as_s64(arg_vec(op.args[1])); auto r = vqsubq_s64(a, b); if (neon::diff_any_u8(vreinterpretq_u8_s64(r), vreinterpretq_u8_s64(vsubq_s64(a, b)))) state.fpsr |= 0x08000000u; dst_v = neon::from(r); break; }
            case IR::Opcode::VectorUnsignedSaturatedAdd8:  { auto a = neon::as_u8(arg_vec(op.args[0])),  b = neon::as_u8(arg_vec(op.args[1]));  auto r = vqaddq_u8(a, b);  if (neon::diff_any_u8(r, vaddq_u8(a, b))) state.fpsr |= 0x08000000u; dst_v = neon::from(r); break; }
            case IR::Opcode::VectorUnsignedSaturatedAdd16: { auto a = neon::as_u16(arg_vec(op.args[0])), b = neon::as_u16(arg_vec(op.args[1])); auto r = vqaddq_u16(a, b); if (neon::diff_any_u8(vreinterpretq_u8_u16(r), vreinterpretq_u8_u16(vaddq_u16(a, b)))) state.fpsr |= 0x08000000u; dst_v = neon::from(r); break; }
            case IR::Opcode::VectorUnsignedSaturatedAdd32: { auto a = neon::as_u32(arg_vec(op.args[0])), b = neon::as_u32(arg_vec(op.args[1])); auto r = vqaddq_u32(a, b); if (neon::diff_any_u8(vreinterpretq_u8_u32(r), vreinterpretq_u8_u32(vaddq_u32(a, b)))) state.fpsr |= 0x08000000u; dst_v = neon::from(r); break; }
            case IR::Opcode::VectorUnsignedSaturatedAdd64: { auto a = neon::as_u64(arg_vec(op.args[0])), b = neon::as_u64(arg_vec(op.args[1])); auto r = vqaddq_u64(a, b); if (neon::diff_any_u8(vreinterpretq_u8_u64(r), vreinterpretq_u8_u64(vaddq_u64(a, b)))) state.fpsr |= 0x08000000u; dst_v = neon::from(r); break; }
            case IR::Opcode::VectorUnsignedSaturatedSub8:  { auto a = neon::as_u8(arg_vec(op.args[0])),  b = neon::as_u8(arg_vec(op.args[1]));  auto r = vqsubq_u8(a, b);  if (neon::diff_any_u8(r, vsubq_u8(a, b))) state.fpsr |= 0x08000000u; dst_v = neon::from(r); break; }
            case IR::Opcode::VectorUnsignedSaturatedSub16: { auto a = neon::as_u16(arg_vec(op.args[0])), b = neon::as_u16(arg_vec(op.args[1])); auto r = vqsubq_u16(a, b); if (neon::diff_any_u8(vreinterpretq_u8_u16(r), vreinterpretq_u8_u16(vsubq_u16(a, b)))) state.fpsr |= 0x08000000u; dst_v = neon::from(r); break; }
            case IR::Opcode::VectorUnsignedSaturatedSub32: { auto a = neon::as_u32(arg_vec(op.args[0])), b = neon::as_u32(arg_vec(op.args[1])); auto r = vqsubq_u32(a, b); if (neon::diff_any_u8(vreinterpretq_u8_u32(r), vreinterpretq_u8_u32(vsubq_u32(a, b)))) state.fpsr |= 0x08000000u; dst_v = neon::from(r); break; }
            case IR::Opcode::VectorUnsignedSaturatedSub64: { auto a = neon::as_u64(arg_vec(op.args[0])), b = neon::as_u64(arg_vec(op.args[1])); auto r = vqsubq_u64(a, b); if (neon::diff_any_u8(vreinterpretq_u8_u64(r), vreinterpretq_u8_u64(vsubq_u64(a, b)))) state.fpsr |= 0x08000000u; dst_v = neon::from(r); break; }
#else
            case IR::Opcode::VectorSignedSaturatedAdd8:    { bool s = false; dst_v = vec_binary<s8>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](s8 x, s8 y) { return sat_add_s(x, y, s); }); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedAdd16:   { bool s = false; dst_v = vec_binary<s16>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](s16 x, s16 y) { return sat_add_s(x, y, s); }); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedAdd32:   { bool s = false; dst_v = vec_binary<s32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](s32 x, s32 y) { return sat_add_s(x, y, s); }); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedAdd64:   { bool s = false; dst_v = vec_binary<s64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](s64 x, s64 y) { return sat_add_s(x, y, s); }); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedSub8:    { bool s = false; dst_v = vec_binary<s8>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](s8 x, s8 y) { return sat_sub_s(x, y, s); }); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedSub16:   { bool s = false; dst_v = vec_binary<s16>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](s16 x, s16 y) { return sat_sub_s(x, y, s); }); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedSub32:   { bool s = false; dst_v = vec_binary<s32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](s32 x, s32 y) { return sat_sub_s(x, y, s); }); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedSub64:   { bool s = false; dst_v = vec_binary<s64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](s64 x, s64 y) { return sat_sub_s(x, y, s); }); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorUnsignedSaturatedAdd8:  { bool s = false; dst_v = vec_binary<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u8 x, u8 y) { return sat_add_u(x, y, s); }); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorUnsignedSaturatedAdd16: { bool s = false; dst_v = vec_binary<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u16 x, u16 y) { return sat_add_u(x, y, s); }); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorUnsignedSaturatedAdd32: { bool s = false; dst_v = vec_binary<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u32 x, u32 y) { return sat_add_u(x, y, s); }); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorUnsignedSaturatedAdd64: { bool s = false; dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u64 x, u64 y) { return sat_add_u(x, y, s); }); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorUnsignedSaturatedSub8:  { bool s = false; dst_v = vec_binary<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u8 x, u8 y) { return sat_sub_u(x, y, s); }); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorUnsignedSaturatedSub16: { bool s = false; dst_v = vec_binary<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u16 x, u16 y) { return sat_sub_u(x, y, s); }); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorUnsignedSaturatedSub32: { bool s = false; dst_v = vec_binary<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u32 x, u32 y) { return sat_sub_u(x, y, s); }); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorUnsignedSaturatedSub64: { bool s = false; dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u64 x, u64 y) { return sat_sub_u(x, y, s); }); if (s) state.fpsr |= 0x08000000u; break; }
#endif

            // -------- Vector (NEON) Core --------
            case IR::Opcode::ZeroVector: dst_v = Vec128::zero(); break;
            case IR::Opcode::VectorZeroUpper: dst_v = Vec128::from_u64(arg_vec(op.args[0]).lo, 0); break;
            case IR::Opcode::VectorGetElement8:  dst_s = arg_vec(op.args[0]).lane<u8>(arg_u8(op.args[1]) & 15u); break;
            case IR::Opcode::VectorGetElement16: dst_s = arg_vec(op.args[0]).lane<u16>(arg_u8(op.args[1]) & 7u); break;
            case IR::Opcode::VectorGetElement32: dst_s = arg_vec(op.args[0]).lane<u32>(arg_u8(op.args[1]) & 3u); break;
            case IR::Opcode::VectorGetElement64: dst_s = arg_vec(op.args[0]).lane<u64>(arg_u8(op.args[1]) & 1u); break;
            case IR::Opcode::VectorSetElement8:  dst_v = arg_vec(op.args[0]); dst_v.set_lane<u8>(arg_u8(op.args[1]) & 15u, arg_u8(op.args[2])); break;
            case IR::Opcode::VectorSetElement16: dst_v = arg_vec(op.args[0]); dst_v.set_lane<u16>(arg_u8(op.args[1]) & 7u, arg_u16(op.args[2])); break;
            case IR::Opcode::VectorSetElement32: dst_v = arg_vec(op.args[0]); dst_v.set_lane<u32>(arg_u8(op.args[1]) & 3u, arg_u32(op.args[2])); break;
            case IR::Opcode::VectorSetElement64: dst_v = arg_vec(op.args[0]); dst_v.set_lane<u64>(arg_u8(op.args[1]) & 1u, arg_u64(op.args[2])); break;
#if defined(__aarch64__)
            case IR::Opcode::VectorAbs8:  dst_v = neon::from(vabsq_s8(neon::as_s8(arg_vec(op.args[0])))); break;
            case IR::Opcode::VectorAbs16: dst_v = neon::from(vabsq_s16(neon::as_s16(arg_vec(op.args[0])))); break;
            case IR::Opcode::VectorAbs32: dst_v = neon::from(vabsq_s32(neon::as_s32(arg_vec(op.args[0])))); break;
            case IR::Opcode::VectorAbs64: dst_v = neon::from(vabsq_s64(neon::as_s64(arg_vec(op.args[0])))); break;
            case IR::Opcode::VectorAdd8:  dst_v = neon::from(vaddq_u8(neon::as_u8(arg_vec(op.args[0])), neon::as_u8(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorAdd16: dst_v = neon::from(vaddq_u16(neon::as_u16(arg_vec(op.args[0])), neon::as_u16(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorAdd32: dst_v = neon::from(vaddq_u32(neon::as_u32(arg_vec(op.args[0])), neon::as_u32(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorAdd64: dst_v = neon::from(vaddq_u64(neon::as_u64(arg_vec(op.args[0])), neon::as_u64(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorSub8:  dst_v = neon::from(vsubq_u8(neon::as_u8(arg_vec(op.args[0])), neon::as_u8(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorSub16: dst_v = neon::from(vsubq_u16(neon::as_u16(arg_vec(op.args[0])), neon::as_u16(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorSub32: dst_v = neon::from(vsubq_u32(neon::as_u32(arg_vec(op.args[0])), neon::as_u32(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorSub64: dst_v = neon::from(vsubq_u64(neon::as_u64(arg_vec(op.args[0])), neon::as_u64(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorAnd:    dst_v = neon::from(vandq_u64(neon::as_u64(arg_vec(op.args[0])), neon::as_u64(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorAndNot: dst_v = neon::from(vbicq_u64(neon::as_u64(arg_vec(op.args[0])), neon::as_u64(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorEor:    dst_v = neon::from(veorq_u64(neon::as_u64(arg_vec(op.args[0])), neon::as_u64(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorOr:     dst_v = neon::from(vorrq_u64(neon::as_u64(arg_vec(op.args[0])), neon::as_u64(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorNot:    dst_v = neon::from(vmvnq_u32(neon::as_u32(arg_vec(op.args[0])))); break;
            case IR::Opcode::VectorArithmeticShiftRight8:  { const u8 sh = arg_u8(op.args[1]); dst_v = neon::from(vshlq_s8(neon::as_s8(arg_vec(op.args[0])),  vdupq_n_s8(-static_cast<s8>(std::min<u8>(sh, 7))))); break; }
            case IR::Opcode::VectorArithmeticShiftRight16: { const u8 sh = arg_u8(op.args[1]); dst_v = neon::from(vshlq_s16(neon::as_s16(arg_vec(op.args[0])), vdupq_n_s16(-static_cast<s16>(std::min<u8>(sh, 15))))); break; }
            case IR::Opcode::VectorArithmeticShiftRight32: { const u8 sh = arg_u8(op.args[1]); dst_v = neon::from(vshlq_s32(neon::as_s32(arg_vec(op.args[0])), vdupq_n_s32(-static_cast<s32>(std::min<u8>(sh, 31))))); break; }
            case IR::Opcode::VectorArithmeticShiftRight64: { const u8 sh = arg_u8(op.args[1]); dst_v = neon::from(vshlq_s64(neon::as_s64(arg_vec(op.args[0])), vdupq_n_s64(-static_cast<s64>(std::min<u8>(sh, 63))))); break; }
            case IR::Opcode::VectorLogicalShiftRight8:  { const u8 sh = arg_u8(op.args[1]); dst_v = (sh >= 8)  ? Vec128::zero() : neon::from(vshlq_u8(neon::as_u8(arg_vec(op.args[0])),   vdupq_n_s8(-static_cast<s8>(sh)))); break; }
            case IR::Opcode::VectorLogicalShiftRight16: { const u8 sh = arg_u8(op.args[1]); dst_v = (sh >= 16) ? Vec128::zero() : neon::from(vshlq_u16(neon::as_u16(arg_vec(op.args[0])), vdupq_n_s16(-static_cast<s16>(sh)))); break; }
            case IR::Opcode::VectorLogicalShiftRight32: { const u8 sh = arg_u8(op.args[1]); dst_v = (sh >= 32) ? Vec128::zero() : neon::from(vshlq_u32(neon::as_u32(arg_vec(op.args[0])), vdupq_n_s32(-static_cast<s32>(sh)))); break; }
            case IR::Opcode::VectorLogicalShiftRight64: { const u8 sh = arg_u8(op.args[1]); dst_v = (sh >= 64) ? Vec128::zero() : neon::from(vshlq_u64(neon::as_u64(arg_vec(op.args[0])), vdupq_n_s64(-static_cast<s64>(sh)))); break; }
            case IR::Opcode::VectorLogicalShiftLeft8:   { const u8 sh = arg_u8(op.args[1]); dst_v = (sh >= 8)  ? Vec128::zero() : neon::from(vshlq_u8(neon::as_u8(arg_vec(op.args[0])),   vdupq_n_s8(static_cast<s8>(sh)))); break; }
            case IR::Opcode::VectorLogicalShiftLeft16:  { const u8 sh = arg_u8(op.args[1]); dst_v = (sh >= 16) ? Vec128::zero() : neon::from(vshlq_u16(neon::as_u16(arg_vec(op.args[0])), vdupq_n_s16(static_cast<s16>(sh)))); break; }
            case IR::Opcode::VectorLogicalShiftLeft32:  { const u8 sh = arg_u8(op.args[1]); dst_v = (sh >= 32) ? Vec128::zero() : neon::from(vshlq_u32(neon::as_u32(arg_vec(op.args[0])), vdupq_n_s32(static_cast<s32>(sh)))); break; }
            case IR::Opcode::VectorLogicalShiftLeft64:  { const u8 sh = arg_u8(op.args[1]); dst_v = (sh >= 64) ? Vec128::zero() : neon::from(vshlq_u64(neon::as_u64(arg_vec(op.args[0])), vdupq_n_s64(static_cast<s64>(sh)))); break; }
#else
            case IR::Opcode::VectorAbs8:  dst_v = vec_unary<s8>(arg_vec(op.args[0]), [](s8 x) { return x < 0 ? static_cast<s8>(-static_cast<int>(x)) : x; }); break;
            case IR::Opcode::VectorAbs16: dst_v = vec_unary<s16>(arg_vec(op.args[0]), [](s16 x) { return x < 0 ? static_cast<s16>(-static_cast<int>(x)) : x; }); break;
            case IR::Opcode::VectorAbs32: dst_v = vec_unary<s32>(arg_vec(op.args[0]), [](s32 x) { return x == std::numeric_limits<s32>::min() ? x : (x < 0 ? -x : x); }); break;
            case IR::Opcode::VectorAbs64: dst_v = vec_unary<s64>(arg_vec(op.args[0]), [](s64 x) { return x == std::numeric_limits<s64>::min() ? x : (x < 0 ? -x : x); }); break;
            case IR::Opcode::VectorAdd8:  dst_v = vec_binary<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u8 x, u8 y) { return static_cast<u8>(x + y); }); break;
            case IR::Opcode::VectorAdd16: dst_v = vec_binary<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u16 x, u16 y) { return static_cast<u16>(x + y); }); break;
            case IR::Opcode::VectorAdd32: dst_v = vec_binary<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u32 x, u32 y) { return x + y; }); break;
            case IR::Opcode::VectorAdd64: dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u64 x, u64 y) { return x + y; }); break;
            case IR::Opcode::VectorSub8:  dst_v = vec_binary<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u8 x, u8 y) { return static_cast<u8>(x - y); }); break;
            case IR::Opcode::VectorSub16: dst_v = vec_binary<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u16 x, u16 y) { return static_cast<u16>(x - y); }); break;
            case IR::Opcode::VectorSub32: dst_v = vec_binary<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u32 x, u32 y) { return x - y; }); break;
            case IR::Opcode::VectorSub64: dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u64 x, u64 y) { return x - y; }); break;
            case IR::Opcode::VectorAnd:    dst_v = Vec128::from_u64(arg_vec(op.args[0]).lo & arg_vec(op.args[1]).lo, arg_vec(op.args[0]).hi & arg_vec(op.args[1]).hi); break;
            case IR::Opcode::VectorAndNot: dst_v = Vec128::from_u64(arg_vec(op.args[0]).lo & ~arg_vec(op.args[1]).lo, arg_vec(op.args[0]).hi & ~arg_vec(op.args[1]).hi); break;
            case IR::Opcode::VectorEor:    dst_v = Vec128::from_u64(arg_vec(op.args[0]).lo ^ arg_vec(op.args[1]).lo, arg_vec(op.args[0]).hi ^ arg_vec(op.args[1]).hi); break;
            case IR::Opcode::VectorOr:     dst_v = Vec128::from_u64(arg_vec(op.args[0]).lo | arg_vec(op.args[1]).lo, arg_vec(op.args[0]).hi | arg_vec(op.args[1]).hi); break;
            case IR::Opcode::VectorNot:    dst_v = Vec128::from_u64(~arg_vec(op.args[0]).lo, ~arg_vec(op.args[0]).hi); break;
            case IR::Opcode::VectorArithmeticShiftRight8:  { const u8 sh = arg_u8(op.args[1]); dst_v = vec_unary<s8>(arg_vec(op.args[0]), [=](s8 x) { return sh >= 8 ? (x < 0 ? s8(-1) : s8(0)) : static_cast<s8>(x >> sh); }); break; }
            case IR::Opcode::VectorArithmeticShiftRight16: { const u8 sh = arg_u8(op.args[1]); dst_v = vec_unary<s16>(arg_vec(op.args[0]), [=](s16 x) { return sh >= 16 ? (x < 0 ? s16(-1) : s16(0)) : static_cast<s16>(x >> sh); }); break; }
            case IR::Opcode::VectorArithmeticShiftRight32: { const u8 sh = arg_u8(op.args[1]); dst_v = vec_unary<s32>(arg_vec(op.args[0]), [=](s32 x) { return sh >= 32 ? (x < 0 ? s32(-1) : s32(0)) : (x >> sh); }); break; }
            case IR::Opcode::VectorArithmeticShiftRight64: { const u8 sh = arg_u8(op.args[1]); dst_v = vec_unary<s64>(arg_vec(op.args[0]), [=](s64 x) { return sh >= 64 ? (x < 0 ? s64(-1) : s64(0)) : (x >> sh); }); break; }
            case IR::Opcode::VectorLogicalShiftRight8:  { const u8 sh = arg_u8(op.args[1]); dst_v = vec_unary<u8>(arg_vec(op.args[0]), [=](u8 x) { return sh >= 8 ? u8(0) : static_cast<u8>(x >> sh); }); break; }
            case IR::Opcode::VectorLogicalShiftRight16: { const u8 sh = arg_u8(op.args[1]); dst_v = vec_unary<u16>(arg_vec(op.args[0]), [=](u16 x) { return sh >= 16 ? u16(0) : static_cast<u16>(x >> sh); }); break; }
            case IR::Opcode::VectorLogicalShiftRight32: { const u8 sh = arg_u8(op.args[1]); dst_v = vec_unary<u32>(arg_vec(op.args[0]), [=](u32 x) { return sh >= 32 ? u32(0) : (x >> sh); }); break; }
            case IR::Opcode::VectorLogicalShiftRight64: { const u8 sh = arg_u8(op.args[1]); dst_v = vec_unary<u64>(arg_vec(op.args[0]), [=](u64 x) { return sh >= 64 ? u64(0) : (x >> sh); }); break; }
            case IR::Opcode::VectorLogicalShiftLeft8:   { const u8 sh = arg_u8(op.args[1]); dst_v = vec_unary<u8>(arg_vec(op.args[0]), [=](u8 x) { return sh >= 8 ? u8(0) : static_cast<u8>(x << sh); }); break; }
            case IR::Opcode::VectorLogicalShiftLeft16:  { const u8 sh = arg_u8(op.args[1]); dst_v = vec_unary<u16>(arg_vec(op.args[0]), [=](u16 x) { return sh >= 16 ? u16(0) : static_cast<u16>(x << sh); }); break; }
            case IR::Opcode::VectorLogicalShiftLeft32:  { const u8 sh = arg_u8(op.args[1]); dst_v = vec_unary<u32>(arg_vec(op.args[0]), [=](u32 x) { return sh >= 32 ? u32(0) : (x << sh); }); break; }
            case IR::Opcode::VectorLogicalShiftLeft64:  { const u8 sh = arg_u8(op.args[1]); dst_v = vec_unary<u64>(arg_vec(op.args[0]), [=](u64 x) { return sh >= 64 ? u64(0) : (x << sh); }); break; }
#endif
            case IR::Opcode::VectorArithmeticVShift8:  { bool s = false; dst_v = vec_vshift<s8>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, false, s); break; }
            case IR::Opcode::VectorArithmeticVShift16: { bool s = false; dst_v = vec_vshift<s16>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, false, s); break; }
            case IR::Opcode::VectorArithmeticVShift32: { bool s = false; dst_v = vec_vshift<s32>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, false, s); break; }
            case IR::Opcode::VectorArithmeticVShift64: { bool s = false; dst_v = vec_vshift<s64>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, false, s); break; }
            case IR::Opcode::VectorLogicalVShift8:     { bool s = false; dst_v = vec_vshift<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, false, s); break; }
            case IR::Opcode::VectorLogicalVShift16:    { bool s = false; dst_v = vec_vshift<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, false, s); break; }
            case IR::Opcode::VectorLogicalVShift32:    { bool s = false; dst_v = vec_vshift<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, false, s); break; }
            case IR::Opcode::VectorLogicalVShift64:    { bool s = false; dst_v = vec_vshift<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, false, s); break; }
            case IR::Opcode::VectorRoundingShiftLeftS8:  { bool s = false; dst_v = vec_vshift<s8>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, false, s); break; }
            case IR::Opcode::VectorRoundingShiftLeftS16: { bool s = false; dst_v = vec_vshift<s16>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, false, s); break; }
            case IR::Opcode::VectorRoundingShiftLeftS32: { bool s = false; dst_v = vec_vshift<s32>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, false, s); break; }
            case IR::Opcode::VectorRoundingShiftLeftS64: { bool s = false; dst_v = vec_vshift<s64>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, false, s); break; }
            case IR::Opcode::VectorRoundingShiftLeftU8:  { bool s = false; dst_v = vec_vshift<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, false, s); break; }
            case IR::Opcode::VectorRoundingShiftLeftU16: { bool s = false; dst_v = vec_vshift<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, false, s); break; }
            case IR::Opcode::VectorRoundingShiftLeftU32: { bool s = false; dst_v = vec_vshift<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, false, s); break; }
            case IR::Opcode::VectorRoundingShiftLeftU64: { bool s = false; dst_v = vec_vshift<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, false, s); break; }
            case IR::Opcode::VectorSignedSaturatedShiftLeft8:    { bool s = false; dst_v = vec_vshift<s8>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, true, s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedShiftLeft16:   { bool s = false; dst_v = vec_vshift<s16>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, true, s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedShiftLeft32:   { bool s = false; dst_v = vec_vshift<s32>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, true, s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedShiftLeft64:   { bool s = false; dst_v = vec_vshift<s64>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, true, s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorUnsignedSaturatedShiftLeft8:  { bool s = false; dst_v = vec_vshift<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, true, s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorUnsignedSaturatedShiftLeft16: { bool s = false; dst_v = vec_vshift<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, true, s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorUnsignedSaturatedShiftLeft32: { bool s = false; dst_v = vec_vshift<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, true, s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorUnsignedSaturatedShiftLeft64: { bool s = false; dst_v = vec_vshift<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, true, s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedShiftLeftUnsigned8:  { bool s = false; dst_v = vec_sqshlu<s8>(arg_vec(op.args[0]), arg_u8(op.args[1]), s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedShiftLeftUnsigned16: { bool s = false; dst_v = vec_sqshlu<s16>(arg_vec(op.args[0]), arg_u8(op.args[1]), s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedShiftLeftUnsigned32: { bool s = false; dst_v = vec_sqshlu<s32>(arg_vec(op.args[0]), arg_u8(op.args[1]), s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedShiftLeftUnsigned64: { bool s = false; dst_v = vec_sqshlu<s64>(arg_vec(op.args[0]), arg_u8(op.args[1]), s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorBroadcastLower8:  dst_v = vec_broadcast<u8>(arg_u8(op.args[0]), true); break;
            case IR::Opcode::VectorBroadcastLower16: dst_v = vec_broadcast<u16>(arg_u16(op.args[0]), true); break;
            case IR::Opcode::VectorBroadcastLower32: dst_v = vec_broadcast<u32>(arg_u32(op.args[0]), true); break;
            case IR::Opcode::VectorBroadcast8:       dst_v = vec_broadcast<u8>(arg_u8(op.args[0]), false); break;
            case IR::Opcode::VectorBroadcast16:      dst_v = vec_broadcast<u16>(arg_u16(op.args[0]), false); break;
            case IR::Opcode::VectorBroadcast32:      dst_v = vec_broadcast<u32>(arg_u32(op.args[0]), false); break;
            case IR::Opcode::VectorBroadcast64:      dst_v = vec_broadcast<u64>(arg_u64(op.args[0]), false); break;
            case IR::Opcode::VectorBroadcastElementLower8:  dst_v = vec_broadcast<u8>(arg_vec(op.args[0]).lane<u8>(arg_u8(op.args[1]) & 15u), true); break;
            case IR::Opcode::VectorBroadcastElementLower16: dst_v = vec_broadcast<u16>(arg_vec(op.args[0]).lane<u16>(arg_u8(op.args[1]) & 7u), true); break;
            case IR::Opcode::VectorBroadcastElementLower32: dst_v = vec_broadcast<u32>(arg_vec(op.args[0]).lane<u32>(arg_u8(op.args[1]) & 3u), true); break;
            case IR::Opcode::VectorBroadcastElement8:       dst_v = vec_broadcast<u8>(arg_vec(op.args[0]).lane<u8>(arg_u8(op.args[1]) & 15u), false); break;
            case IR::Opcode::VectorBroadcastElement16:      dst_v = vec_broadcast<u16>(arg_vec(op.args[0]).lane<u16>(arg_u8(op.args[1]) & 7u), false); break;
            case IR::Opcode::VectorBroadcastElement32:      dst_v = vec_broadcast<u32>(arg_vec(op.args[0]).lane<u32>(arg_u8(op.args[1]) & 3u), false); break;
            case IR::Opcode::VectorBroadcastElement64:      dst_v = vec_broadcast<u64>(arg_vec(op.args[0]).lane<u64>(arg_u8(op.args[1]) & 1u), false); break;
#if defined(__aarch64__)
            case IR::Opcode::VectorCountLeadingZeros8:  dst_v = neon::from(vclzq_u8(neon::as_u8(arg_vec(op.args[0])))); break;
            case IR::Opcode::VectorCountLeadingZeros16: dst_v = neon::from(vclzq_u16(neon::as_u16(arg_vec(op.args[0])))); break;
            case IR::Opcode::VectorCountLeadingZeros32: dst_v = neon::from(vclzq_u32(neon::as_u32(arg_vec(op.args[0])))); break;
#else
            case IR::Opcode::VectorCountLeadingZeros8:  dst_v = vec_unary<u8>(arg_vec(op.args[0]), [](u8 x) { return static_cast<u8>(std::countl_zero(x)); }); break;
            case IR::Opcode::VectorCountLeadingZeros16: dst_v = vec_unary<u16>(arg_vec(op.args[0]), [](u16 x) { return static_cast<u16>(std::countl_zero(x)); }); break;
            case IR::Opcode::VectorCountLeadingZeros32: dst_v = vec_unary<u32>(arg_vec(op.args[0]), [](u32 x) { return static_cast<u32>(std::countl_zero(x)); }); break;
#endif
            case IR::Opcode::VectorDeinterleaveEven8:       dst_v = vec_deinterleave<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, false); break;
            case IR::Opcode::VectorDeinterleaveEven16:      dst_v = vec_deinterleave<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, false); break;
            case IR::Opcode::VectorDeinterleaveEven32:      dst_v = vec_deinterleave<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, false); break;
            case IR::Opcode::VectorDeinterleaveEven64:      dst_v = vec_deinterleave<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, false); break;
            case IR::Opcode::VectorDeinterleaveEvenLower8:  dst_v = vec_deinterleave<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, true); break;
            case IR::Opcode::VectorDeinterleaveEvenLower16: dst_v = vec_deinterleave<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, true); break;
            case IR::Opcode::VectorDeinterleaveEvenLower32: dst_v = vec_deinterleave<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, true); break;
            case IR::Opcode::VectorDeinterleaveOdd8:        dst_v = vec_deinterleave<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, false); break;
            case IR::Opcode::VectorDeinterleaveOdd16:       dst_v = vec_deinterleave<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, false); break;
            case IR::Opcode::VectorDeinterleaveOdd32:       dst_v = vec_deinterleave<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, false); break;
            case IR::Opcode::VectorDeinterleaveOdd64:       dst_v = vec_deinterleave<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, false); break;
            case IR::Opcode::VectorDeinterleaveOddLower8:   dst_v = vec_deinterleave<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, true); break;
            case IR::Opcode::VectorDeinterleaveOddLower16:  dst_v = vec_deinterleave<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, true); break;
            case IR::Opcode::VectorDeinterleaveOddLower32:  dst_v = vec_deinterleave<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, true); break;
            case IR::Opcode::VectorInterleaveLower8:  dst_v = vec_interleave<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), false); break;
            case IR::Opcode::VectorInterleaveLower16: dst_v = vec_interleave<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), false); break;
            case IR::Opcode::VectorInterleaveLower32: dst_v = vec_interleave<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), false); break;
            case IR::Opcode::VectorInterleaveLower64: dst_v = vec_interleave<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), false); break;
            case IR::Opcode::VectorInterleaveUpper8:  dst_v = vec_interleave<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), true); break;
            case IR::Opcode::VectorInterleaveUpper16: dst_v = vec_interleave<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), true); break;
            case IR::Opcode::VectorInterleaveUpper32: dst_v = vec_interleave<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), true); break;
            case IR::Opcode::VectorInterleaveUpper64: dst_v = vec_interleave<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), true); break;
            case IR::Opcode::VectorTranspose8:  dst_v = vec_transpose<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), arg_u1(op.args[2])); break;
            case IR::Opcode::VectorTranspose16: dst_v = vec_transpose<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), arg_u1(op.args[2])); break;
            case IR::Opcode::VectorTranspose32: dst_v = vec_transpose<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), arg_u1(op.args[2])); break;
            case IR::Opcode::VectorTranspose64: dst_v = vec_transpose<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), arg_u1(op.args[2])); break;
#if defined(__aarch64__)
            case IR::Opcode::VectorEqual8:   dst_v = neon::from(vceqq_u8(neon::as_u8(arg_vec(op.args[0])), neon::as_u8(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorEqual16:  dst_v = neon::from(vceqq_u16(neon::as_u16(arg_vec(op.args[0])), neon::as_u16(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorEqual32:  dst_v = neon::from(vceqq_u32(neon::as_u32(arg_vec(op.args[0])), neon::as_u32(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorEqual64:  dst_v = neon::from(vceqq_u64(neon::as_u64(arg_vec(op.args[0])), neon::as_u64(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorEqual128: { const bool eq = arg_vec(op.args[0]).lo == arg_vec(op.args[1]).lo && arg_vec(op.args[0]).hi == arg_vec(op.args[1]).hi; dst_v = eq ? Vec128::from_u64(~0ull, ~0ull) : Vec128::zero(); break; }
            case IR::Opcode::VectorGreaterS8:  dst_v = neon::from(vcgtq_s8(neon::as_s8(arg_vec(op.args[0])), neon::as_s8(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorGreaterS16: dst_v = neon::from(vcgtq_s16(neon::as_s16(arg_vec(op.args[0])), neon::as_s16(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorGreaterS32: dst_v = neon::from(vcgtq_s32(neon::as_s32(arg_vec(op.args[0])), neon::as_s32(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorGreaterS64: dst_v = neon::from(vcgtq_s64(neon::as_s64(arg_vec(op.args[0])), neon::as_s64(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorHalvingAddS8:  dst_v = neon::from(vhaddq_s8(neon::as_s8(arg_vec(op.args[0])), neon::as_s8(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorHalvingAddS16: dst_v = neon::from(vhaddq_s16(neon::as_s16(arg_vec(op.args[0])), neon::as_s16(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorHalvingAddS32: dst_v = neon::from(vhaddq_s32(neon::as_s32(arg_vec(op.args[0])), neon::as_s32(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorHalvingAddU8:  dst_v = neon::from(vhaddq_u8(neon::as_u8(arg_vec(op.args[0])), neon::as_u8(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorHalvingAddU16: dst_v = neon::from(vhaddq_u16(neon::as_u16(arg_vec(op.args[0])), neon::as_u16(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorHalvingAddU32: dst_v = neon::from(vhaddq_u32(neon::as_u32(arg_vec(op.args[0])), neon::as_u32(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorHalvingSubS8:  dst_v = neon::from(vhsubq_s8(neon::as_s8(arg_vec(op.args[0])), neon::as_s8(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorHalvingSubS16: dst_v = neon::from(vhsubq_s16(neon::as_s16(arg_vec(op.args[0])), neon::as_s16(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorHalvingSubS32: dst_v = neon::from(vhsubq_s32(neon::as_s32(arg_vec(op.args[0])), neon::as_s32(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorHalvingSubU8:  dst_v = neon::from(vhsubq_u8(neon::as_u8(arg_vec(op.args[0])), neon::as_u8(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorHalvingSubU16: dst_v = neon::from(vhsubq_u16(neon::as_u16(arg_vec(op.args[0])), neon::as_u16(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorHalvingSubU32: dst_v = neon::from(vhsubq_u32(neon::as_u32(arg_vec(op.args[0])), neon::as_u32(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorRoundingHalvingAddS8:  dst_v = neon::from(vrhaddq_s8(neon::as_s8(arg_vec(op.args[0])), neon::as_s8(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorRoundingHalvingAddS16: dst_v = neon::from(vrhaddq_s16(neon::as_s16(arg_vec(op.args[0])), neon::as_s16(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorRoundingHalvingAddS32: dst_v = neon::from(vrhaddq_s32(neon::as_s32(arg_vec(op.args[0])), neon::as_s32(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorRoundingHalvingAddU8:  dst_v = neon::from(vrhaddq_u8(neon::as_u8(arg_vec(op.args[0])), neon::as_u8(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorRoundingHalvingAddU16: dst_v = neon::from(vrhaddq_u16(neon::as_u16(arg_vec(op.args[0])), neon::as_u16(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorRoundingHalvingAddU32: dst_v = neon::from(vrhaddq_u32(neon::as_u32(arg_vec(op.args[0])), neon::as_u32(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorMaxS8:  dst_v = neon::from(vmaxq_s8(neon::as_s8(arg_vec(op.args[0])), neon::as_s8(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorMaxS16: dst_v = neon::from(vmaxq_s16(neon::as_s16(arg_vec(op.args[0])), neon::as_s16(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorMaxS32: dst_v = neon::from(vmaxq_s32(neon::as_s32(arg_vec(op.args[0])), neon::as_s32(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorMaxS64: dst_v = vec_binary<s64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](s64 x, s64 y) { return std::max(x, y); }); break;
            case IR::Opcode::VectorMaxU8:  dst_v = neon::from(vmaxq_u8(neon::as_u8(arg_vec(op.args[0])), neon::as_u8(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorMaxU16: dst_v = neon::from(vmaxq_u16(neon::as_u16(arg_vec(op.args[0])), neon::as_u16(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorMaxU32: dst_v = neon::from(vmaxq_u32(neon::as_u32(arg_vec(op.args[0])), neon::as_u32(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorMaxU64: dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u64 x, u64 y) { return std::max(x, y); }); break;
            case IR::Opcode::VectorMinS8:  dst_v = neon::from(vminq_s8(neon::as_s8(arg_vec(op.args[0])), neon::as_s8(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorMinS16: dst_v = neon::from(vminq_s16(neon::as_s16(arg_vec(op.args[0])), neon::as_s16(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorMinS32: dst_v = neon::from(vminq_s32(neon::as_s32(arg_vec(op.args[0])), neon::as_s32(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorMinS64: dst_v = vec_binary<s64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](s64 x, s64 y) { return std::min(x, y); }); break;
            case IR::Opcode::VectorMinU8:  dst_v = neon::from(vminq_u8(neon::as_u8(arg_vec(op.args[0])), neon::as_u8(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorMinU16: dst_v = neon::from(vminq_u16(neon::as_u16(arg_vec(op.args[0])), neon::as_u16(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorMinU32: dst_v = neon::from(vminq_u32(neon::as_u32(arg_vec(op.args[0])), neon::as_u32(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorMinU64: dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u64 x, u64 y) { return std::min(x, y); }); break;
            case IR::Opcode::VectorMultiply8:  dst_v = neon::from(vmulq_u8(neon::as_u8(arg_vec(op.args[0])), neon::as_u8(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorMultiply16: dst_v = neon::from(vmulq_u16(neon::as_u16(arg_vec(op.args[0])), neon::as_u16(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorMultiply32: dst_v = neon::from(vmulq_u32(neon::as_u32(arg_vec(op.args[0])), neon::as_u32(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorMultiply64: dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u64 x, u64 y) { return x * y; }); break;
#else
            case IR::Opcode::VectorEqual8:   dst_v = vec_binary<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u8 x, u8 y) { return x == y ? u8(0xFF) : u8(0); }); break;
            case IR::Opcode::VectorEqual16:  dst_v = vec_binary<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u16 x, u16 y) { return x == y ? u16(0xFFFF) : u16(0); }); break;
            case IR::Opcode::VectorEqual32:  dst_v = vec_binary<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u32 x, u32 y) { return x == y ? 0xFFFFFFFFu : 0u; }); break;
            case IR::Opcode::VectorEqual64:  dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u64 x, u64 y) { return x == y ? ~0ull : 0ull; }); break;
            case IR::Opcode::VectorEqual128: { const bool eq = arg_vec(op.args[0]).lo == arg_vec(op.args[1]).lo && arg_vec(op.args[0]).hi == arg_vec(op.args[1]).hi; dst_v = eq ? Vec128::from_u64(~0ull, ~0ull) : Vec128::zero(); break; }
            case IR::Opcode::VectorGreaterS8:  dst_v = vec_binary<s8>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](s8 x, s8 y) { return x > y ? s8(-1) : s8(0); }); break;
            case IR::Opcode::VectorGreaterS16: dst_v = vec_binary<s16>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](s16 x, s16 y) { return x > y ? s16(-1) : s16(0); }); break;
            case IR::Opcode::VectorGreaterS32: dst_v = vec_binary<s32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](s32 x, s32 y) { return x > y ? s32(-1) : s32(0); }); break;
            case IR::Opcode::VectorGreaterS64: dst_v = vec_binary<s64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](s64 x, s64 y) { return x > y ? s64(-1) : s64(0); }); break;
            case IR::Opcode::VectorHalvingAddS8:  dst_v = vec_binary<s8>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](s8 x, s8 y) { return static_cast<s8>((static_cast<int>(x) + static_cast<int>(y)) >> 1); }); break;
            case IR::Opcode::VectorHalvingAddS16: dst_v = vec_binary<s16>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](s16 x, s16 y) { return static_cast<s16>((static_cast<int>(x) + static_cast<int>(y)) >> 1); }); break;
            case IR::Opcode::VectorHalvingAddS32: dst_v = vec_binary<s32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](s32 x, s32 y) { return static_cast<s32>((static_cast<s64>(x) + static_cast<s64>(y)) >> 1); }); break;
            case IR::Opcode::VectorHalvingAddU8:  dst_v = vec_binary<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u8 x, u8 y) { return static_cast<u8>((static_cast<u32>(x) + static_cast<u32>(y)) >> 1); }); break;
            case IR::Opcode::VectorHalvingAddU16: dst_v = vec_binary<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u16 x, u16 y) { return static_cast<u16>((static_cast<u32>(x) + static_cast<u32>(y)) >> 1); }); break;
            case IR::Opcode::VectorHalvingAddU32: dst_v = vec_binary<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u32 x, u32 y) { return static_cast<u32>((static_cast<u64>(x) + static_cast<u64>(y)) >> 1); }); break;
            case IR::Opcode::VectorHalvingSubS8:  dst_v = vec_binary<s8>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](s8 x, s8 y) { return static_cast<s8>((static_cast<int>(x) - static_cast<int>(y)) >> 1); }); break;
            case IR::Opcode::VectorHalvingSubS16: dst_v = vec_binary<s16>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](s16 x, s16 y) { return static_cast<s16>((static_cast<int>(x) - static_cast<int>(y)) >> 1); }); break;
            case IR::Opcode::VectorHalvingSubS32: dst_v = vec_binary<s32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](s32 x, s32 y) { return static_cast<s32>((static_cast<s64>(x) - static_cast<s64>(y)) >> 1); }); break;
            case IR::Opcode::VectorHalvingSubU8:  dst_v = vec_binary<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u8 x, u8 y) { return static_cast<u8>((static_cast<int>(x) - static_cast<int>(y)) >> 1); }); break;
            case IR::Opcode::VectorHalvingSubU16: dst_v = vec_binary<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u16 x, u16 y) { return static_cast<u16>((static_cast<int>(x) - static_cast<int>(y)) >> 1); }); break;
            case IR::Opcode::VectorHalvingSubU32: dst_v = vec_binary<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u32 x, u32 y) { return static_cast<u32>((static_cast<s64>(x) - static_cast<s64>(y)) >> 1); }); break;
            case IR::Opcode::VectorRoundingHalvingAddS8:  dst_v = vec_binary<s8>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](s8 x, s8 y) { return static_cast<s8>((static_cast<int>(x) + static_cast<int>(y) + 1) >> 1); }); break;
            case IR::Opcode::VectorRoundingHalvingAddS16: dst_v = vec_binary<s16>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](s16 x, s16 y) { return static_cast<s16>((static_cast<int>(x) + static_cast<int>(y) + 1) >> 1); }); break;
            case IR::Opcode::VectorRoundingHalvingAddS32: dst_v = vec_binary<s32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](s32 x, s32 y) { return static_cast<s32>((static_cast<s64>(x) + static_cast<s64>(y) + 1) >> 1); }); break;
            case IR::Opcode::VectorRoundingHalvingAddU8:  dst_v = vec_binary<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u8 x, u8 y) { return static_cast<u8>((static_cast<u32>(x) + static_cast<u32>(y) + 1u) >> 1); }); break;
            case IR::Opcode::VectorRoundingHalvingAddU16: dst_v = vec_binary<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u16 x, u16 y) { return static_cast<u16>((static_cast<u32>(x) + static_cast<u32>(y) + 1u) >> 1); }); break;
            case IR::Opcode::VectorRoundingHalvingAddU32: dst_v = vec_binary<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u32 x, u32 y) { return static_cast<u32>((static_cast<u64>(x) + static_cast<u64>(y) + 1ull) >> 1); }); break;
            case IR::Opcode::VectorMaxS8:  dst_v = vec_binary<s8>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](s8 x, s8 y) { return std::max(x, y); }); break;
            case IR::Opcode::VectorMaxS16: dst_v = vec_binary<s16>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](s16 x, s16 y) { return std::max(x, y); }); break;
            case IR::Opcode::VectorMaxS32: dst_v = vec_binary<s32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](s32 x, s32 y) { return std::max(x, y); }); break;
            case IR::Opcode::VectorMaxS64: dst_v = vec_binary<s64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](s64 x, s64 y) { return std::max(x, y); }); break;
            case IR::Opcode::VectorMaxU8:  dst_v = vec_binary<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u8 x, u8 y) { return std::max(x, y); }); break;
            case IR::Opcode::VectorMaxU16: dst_v = vec_binary<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u16 x, u16 y) { return std::max(x, y); }); break;
            case IR::Opcode::VectorMaxU32: dst_v = vec_binary<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u32 x, u32 y) { return std::max(x, y); }); break;
            case IR::Opcode::VectorMaxU64: dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u64 x, u64 y) { return std::max(x, y); }); break;
            case IR::Opcode::VectorMinS8:  dst_v = vec_binary<s8>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](s8 x, s8 y) { return std::min(x, y); }); break;
            case IR::Opcode::VectorMinS16: dst_v = vec_binary<s16>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](s16 x, s16 y) { return std::min(x, y); }); break;
            case IR::Opcode::VectorMinS32: dst_v = vec_binary<s32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](s32 x, s32 y) { return std::min(x, y); }); break;
            case IR::Opcode::VectorMinS64: dst_v = vec_binary<s64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](s64 x, s64 y) { return std::min(x, y); }); break;
            case IR::Opcode::VectorMinU8:  dst_v = vec_binary<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u8 x, u8 y) { return std::min(x, y); }); break;
            case IR::Opcode::VectorMinU16: dst_v = vec_binary<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u16 x, u16 y) { return std::min(x, y); }); break;
            case IR::Opcode::VectorMinU32: dst_v = vec_binary<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u32 x, u32 y) { return std::min(x, y); }); break;
            case IR::Opcode::VectorMinU64: dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u64 x, u64 y) { return std::min(x, y); }); break;
            case IR::Opcode::VectorMultiply8:  dst_v = vec_binary<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u8 x, u8 y) { return static_cast<u8>(x * y); }); break;
            case IR::Opcode::VectorMultiply16: dst_v = vec_binary<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u16 x, u16 y) { return static_cast<u16>(x * y); }); break;
            case IR::Opcode::VectorMultiply32: dst_v = vec_binary<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u32 x, u32 y) { return x * y; }); break;
            case IR::Opcode::VectorMultiply64: dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u64 x, u64 y) { return x * y; }); break;
#endif
            case IR::Opcode::VectorMultiplySignedWiden8:    dst_v = vec_mul_widen_lower<s8, s16>(arg_vec(op.args[0]), arg_vec(op.args[1])); break;
            case IR::Opcode::VectorMultiplySignedWiden16:   dst_v = vec_mul_widen_lower<s16, s32>(arg_vec(op.args[0]), arg_vec(op.args[1])); break;
            case IR::Opcode::VectorMultiplySignedWiden32:   dst_v = vec_mul_widen_lower<s32, s64>(arg_vec(op.args[0]), arg_vec(op.args[1])); break;
            case IR::Opcode::VectorMultiplyUnsignedWiden8:  dst_v = vec_mul_widen_lower<u8, u16>(arg_vec(op.args[0]), arg_vec(op.args[1])); break;
            case IR::Opcode::VectorMultiplyUnsignedWiden16: dst_v = vec_mul_widen_lower<u16, u32>(arg_vec(op.args[0]), arg_vec(op.args[1])); break;
            case IR::Opcode::VectorMultiplyUnsignedWiden32: dst_v = vec_mul_widen_lower<u32, u64>(arg_vec(op.args[0]), arg_vec(op.args[1])); break;
            case IR::Opcode::VectorNarrow16: dst_v = vec_narrow_lower<u16, u8>(arg_vec(op.args[0])); break;
            case IR::Opcode::VectorNarrow32: dst_v = vec_narrow_lower<u32, u16>(arg_vec(op.args[0])); break;
            case IR::Opcode::VectorNarrow64: dst_v = vec_narrow_lower<u64, u32>(arg_vec(op.args[0])); break;
            case IR::Opcode::VectorSignExtend8:  dst_v = vec_widen_lower<s8, s16>(arg_vec(op.args[0])); break;
            case IR::Opcode::VectorSignExtend16: dst_v = vec_widen_lower<s16, s32>(arg_vec(op.args[0])); break;
            case IR::Opcode::VectorSignExtend32: dst_v = vec_widen_lower<s32, s64>(arg_vec(op.args[0])); break;
            case IR::Opcode::VectorSignExtend64: dst_v = Vec128::from_u64(arg_vec(op.args[0]).lo, (static_cast<s64>(arg_vec(op.args[0]).lo) < 0) ? ~0ull : 0ull); break;
            case IR::Opcode::VectorZeroExtend8:  dst_v = vec_widen_lower<u8, u16>(arg_vec(op.args[0])); break;
            case IR::Opcode::VectorZeroExtend16: dst_v = vec_widen_lower<u16, u32>(arg_vec(op.args[0])); break;
            case IR::Opcode::VectorZeroExtend32: dst_v = vec_widen_lower<u32, u64>(arg_vec(op.args[0])); break;
            case IR::Opcode::VectorZeroExtend64: dst_v = Vec128::from_u64(arg_vec(op.args[0]).lo, 0); break;
#if defined(__aarch64__)
            case IR::Opcode::VectorPairedAdd8:  dst_v = neon::from(vpaddq_u8(neon::as_u8(arg_vec(op.args[0])), neon::as_u8(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorPairedAdd16: dst_v = neon::from(vpaddq_u16(neon::as_u16(arg_vec(op.args[0])), neon::as_u16(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorPairedAdd32: dst_v = neon::from(vpaddq_u32(neon::as_u32(arg_vec(op.args[0])), neon::as_u32(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorPairedAdd64: dst_v = neon::from(vpaddq_u64(neon::as_u64(arg_vec(op.args[0])), neon::as_u64(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorPairedAddLower8:  dst_v = neon::from(vcombine_u8(vpadd_u8(vget_low_u8(neon::as_u8(arg_vec(op.args[0]))), vget_low_u8(neon::as_u8(arg_vec(op.args[1])))), vdup_n_u8(0))); break;
            case IR::Opcode::VectorPairedAddLower16: dst_v = neon::from(vcombine_u16(vpadd_u16(vget_low_u16(neon::as_u16(arg_vec(op.args[0]))), vget_low_u16(neon::as_u16(arg_vec(op.args[1])))), vdup_n_u16(0))); break;
            case IR::Opcode::VectorPairedAddLower32: dst_v = neon::from(vcombine_u32(vpadd_u32(vget_low_u32(neon::as_u32(arg_vec(op.args[0]))), vget_low_u32(neon::as_u32(arg_vec(op.args[1])))), vdup_n_u32(0))); break;
#else
            case IR::Opcode::VectorPairedAdd8:  dst_v = vec_paired<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, [](u8 x, u8 y) { return static_cast<u8>(x + y); }); break;
            case IR::Opcode::VectorPairedAdd16: dst_v = vec_paired<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, [](u16 x, u16 y) { return static_cast<u16>(x + y); }); break;
            case IR::Opcode::VectorPairedAdd32: dst_v = vec_paired<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, [](u32 x, u32 y) { return x + y; }); break;
            case IR::Opcode::VectorPairedAdd64: dst_v = vec_paired<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, [](u64 x, u64 y) { return x + y; }); break;
            case IR::Opcode::VectorPairedAddLower8:  dst_v = vec_paired<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, [](u8 x, u8 y) { return static_cast<u8>(x + y); }); break;
            case IR::Opcode::VectorPairedAddLower16: dst_v = vec_paired<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, [](u16 x, u16 y) { return static_cast<u16>(x + y); }); break;
            case IR::Opcode::VectorPairedAddLower32: dst_v = vec_paired<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, [](u32 x, u32 y) { return x + y; }); break;
#endif
            case IR::Opcode::VectorPairedAddSignedWiden8:    dst_v = vec_paired_add_widen<s8, s16>(arg_vec(op.args[0])); break;
            case IR::Opcode::VectorPairedAddSignedWiden16:   dst_v = vec_paired_add_widen<s16, s32>(arg_vec(op.args[0])); break;
            case IR::Opcode::VectorPairedAddSignedWiden32:   dst_v = vec_paired_add_widen<s32, s64>(arg_vec(op.args[0])); break;
            case IR::Opcode::VectorPairedAddUnsignedWiden8:  dst_v = vec_paired_add_widen<u8, u16>(arg_vec(op.args[0])); break;
            case IR::Opcode::VectorPairedAddUnsignedWiden16: dst_v = vec_paired_add_widen<u16, u32>(arg_vec(op.args[0])); break;
            case IR::Opcode::VectorPairedAddUnsignedWiden32: dst_v = vec_paired_add_widen<u32, u64>(arg_vec(op.args[0])); break;
            case IR::Opcode::VectorPairedMaxS8:       dst_v = vec_paired<s8>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, [](s8 x, s8 y) { return std::max(x, y); }); break;
            case IR::Opcode::VectorPairedMaxS16:      dst_v = vec_paired<s16>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, [](s16 x, s16 y) { return std::max(x, y); }); break;
            case IR::Opcode::VectorPairedMaxS32:      dst_v = vec_paired<s32>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, [](s32 x, s32 y) { return std::max(x, y); }); break;
            case IR::Opcode::VectorPairedMaxU8:       dst_v = vec_paired<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, [](u8 x, u8 y) { return std::max(x, y); }); break;
            case IR::Opcode::VectorPairedMaxU16:      dst_v = vec_paired<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, [](u16 x, u16 y) { return std::max(x, y); }); break;
            case IR::Opcode::VectorPairedMaxU32:      dst_v = vec_paired<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, [](u32 x, u32 y) { return std::max(x, y); }); break;
            case IR::Opcode::VectorPairedMinS8:       dst_v = vec_paired<s8>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, [](s8 x, s8 y) { return std::min(x, y); }); break;
            case IR::Opcode::VectorPairedMinS16:      dst_v = vec_paired<s16>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, [](s16 x, s16 y) { return std::min(x, y); }); break;
            case IR::Opcode::VectorPairedMinS32:      dst_v = vec_paired<s32>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, [](s32 x, s32 y) { return std::min(x, y); }); break;
            case IR::Opcode::VectorPairedMinU8:       dst_v = vec_paired<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, [](u8 x, u8 y) { return std::min(x, y); }); break;
            case IR::Opcode::VectorPairedMinU16:      dst_v = vec_paired<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, [](u16 x, u16 y) { return std::min(x, y); }); break;
            case IR::Opcode::VectorPairedMinU32:      dst_v = vec_paired<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, [](u32 x, u32 y) { return std::min(x, y); }); break;
            case IR::Opcode::VectorPairedMaxLowerS8:  dst_v = vec_paired<s8>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, [](s8 x, s8 y) { return std::max(x, y); }); break;
            case IR::Opcode::VectorPairedMaxLowerS16: dst_v = vec_paired<s16>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, [](s16 x, s16 y) { return std::max(x, y); }); break;
            case IR::Opcode::VectorPairedMaxLowerS32: dst_v = vec_paired<s32>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, [](s32 x, s32 y) { return std::max(x, y); }); break;
            case IR::Opcode::VectorPairedMaxLowerU8:  dst_v = vec_paired<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, [](u8 x, u8 y) { return std::max(x, y); }); break;
            case IR::Opcode::VectorPairedMaxLowerU16: dst_v = vec_paired<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, [](u16 x, u16 y) { return std::max(x, y); }); break;
            case IR::Opcode::VectorPairedMaxLowerU32: dst_v = vec_paired<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, [](u32 x, u32 y) { return std::max(x, y); }); break;
            case IR::Opcode::VectorPairedMinLowerS8:  dst_v = vec_paired<s8>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, [](s8 x, s8 y) { return std::min(x, y); }); break;
            case IR::Opcode::VectorPairedMinLowerS16: dst_v = vec_paired<s16>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, [](s16 x, s16 y) { return std::min(x, y); }); break;
            case IR::Opcode::VectorPairedMinLowerS32: dst_v = vec_paired<s32>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, [](s32 x, s32 y) { return std::min(x, y); }); break;
            case IR::Opcode::VectorPairedMinLowerU8:  dst_v = vec_paired<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, [](u8 x, u8 y) { return std::min(x, y); }); break;
            case IR::Opcode::VectorPairedMinLowerU16: dst_v = vec_paired<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, [](u16 x, u16 y) { return std::min(x, y); }); break;
            case IR::Opcode::VectorPairedMinLowerU32: dst_v = vec_paired<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), true, [](u32 x, u32 y) { return std::min(x, y); }); break;
            case IR::Opcode::VectorExtract: {
                const auto a = arg_vec(op.args[0]).bytes();
                const auto b = arg_vec(op.args[1]).bytes();
                const size_t pos = (arg_u8(op.args[2]) / 8u) & 15u;
                std::array<u8, 16> out{};
                for (size_t i = 0; i < 16; ++i)
                    out[i] = (pos + i < 16) ? a[pos + i] : b[pos + i - 16];
                dst_v = Vec128::from_bytes(out);
                break;
            }
            case IR::Opcode::VectorExtractLower: {
                const auto a = arg_vec(op.args[0]).bytes();
                const auto b = arg_vec(op.args[1]).bytes();
                const size_t pos = (arg_u8(op.args[2]) / 8u) & 7u;
                std::array<u8, 16> out{};
                for (size_t i = 0; i < 8; ++i)
                    out[i] = (pos + i < 8) ? a[pos + i] : b[pos + i - 8];
                dst_v = Vec128::from_bytes(out);
                break;
            }
            case IR::Opcode::VectorRotateWholeVectorRight: {
                const auto a = arg_vec(op.args[0]).bytes();
                const size_t pos = ((arg_u8(op.args[1]) % 128u) / 8u) & 15u;
                std::array<u8, 16> out{};
                for (size_t i = 0; i < 16; ++i)
                    out[i] = a[(pos + i) & 15u];
                dst_v = Vec128::from_bytes(out);
                break;
            }
            case IR::Opcode::VectorPolynomialMultiply8:
                dst_v = vec_binary<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), poly_mul_8);
                break;
            case IR::Opcode::VectorPolynomialMultiplyLong8: {
                Vec128 out{};
                for (size_t i = 0; i < 8; ++i)
                    out.set_lane<u16>(i, poly_mul_long_8(arg_vec(op.args[0]).lane<u8>(i), arg_vec(op.args[1]).lane<u8>(i)));
                dst_v = out;
                break;
            }
#if defined(__aarch64__)
            case IR::Opcode::VectorPopulationCount:
                dst_v = neon::from(vcntq_u8(neon::as_u8(arg_vec(op.args[0]))));
                break;
            case IR::Opcode::VectorReverseBits:
                dst_v = neon::from(vrbitq_u8(neon::as_u8(arg_vec(op.args[0]))));
                break;
            case IR::Opcode::VectorReverseElementsInHalfGroups8:
                dst_v = neon::from(vrev16q_u8(neon::as_u8(arg_vec(op.args[0]))));
                break;
            case IR::Opcode::VectorReverseElementsInWordGroups8:
                dst_v = neon::from(vrev32q_u8(neon::as_u8(arg_vec(op.args[0]))));
                break;
            case IR::Opcode::VectorReverseElementsInWordGroups16:
                dst_v = neon::from(vrev32q_u16(neon::as_u16(arg_vec(op.args[0]))));
                break;
            case IR::Opcode::VectorReverseElementsInLongGroups8:
                dst_v = neon::from(vrev64q_u8(neon::as_u8(arg_vec(op.args[0]))));
                break;
            case IR::Opcode::VectorReverseElementsInLongGroups16:
                dst_v = neon::from(vrev64q_u16(neon::as_u16(arg_vec(op.args[0]))));
                break;
            case IR::Opcode::VectorReverseElementsInLongGroups32:
                dst_v = neon::from(vrev64q_u32(neon::as_u32(arg_vec(op.args[0]))));
                break;
            case IR::Opcode::VectorReduceAdd8:  { const u64 sum = vaddvq_u8(neon::as_u8(arg_vec(op.args[0]))); dst_s = sum; dst_v = Vec128::from_u64(sum, 0); break; }
            case IR::Opcode::VectorReduceAdd16: { const u64 sum = vaddvq_u16(neon::as_u16(arg_vec(op.args[0]))); dst_s = sum; dst_v = Vec128::from_u64(sum, 0); break; }
            case IR::Opcode::VectorReduceAdd32: { const u64 sum = vaddvq_u32(neon::as_u32(arg_vec(op.args[0]))); dst_s = sum; dst_v = Vec128::from_u64(sum, 0); break; }
            case IR::Opcode::VectorReduceAdd64: { const u64 sum = arg_vec(op.args[0]).lo + arg_vec(op.args[0]).hi; dst_s = sum; dst_v = Vec128::from_u64(sum, 0); break; }
            case IR::Opcode::VectorSignedAbsoluteDifference8:    dst_v = neon::from(vabdq_s8(neon::as_s8(arg_vec(op.args[0])), neon::as_s8(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorSignedAbsoluteDifference16:   dst_v = neon::from(vabdq_s16(neon::as_s16(arg_vec(op.args[0])), neon::as_s16(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorSignedAbsoluteDifference32:   dst_v = neon::from(vabdq_s32(neon::as_s32(arg_vec(op.args[0])), neon::as_s32(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorUnsignedAbsoluteDifference8:  dst_v = neon::from(vabdq_u8(neon::as_u8(arg_vec(op.args[0])), neon::as_u8(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorUnsignedAbsoluteDifference16: dst_v = neon::from(vabdq_u16(neon::as_u16(arg_vec(op.args[0])), neon::as_u16(arg_vec(op.args[1])))); break;
            case IR::Opcode::VectorUnsignedAbsoluteDifference32: dst_v = neon::from(vabdq_u32(neon::as_u32(arg_vec(op.args[0])), neon::as_u32(arg_vec(op.args[1])))); break;
#else
            case IR::Opcode::VectorPopulationCount:
                dst_v = vec_unary<u8>(arg_vec(op.args[0]), [](u8 x) { return static_cast<u8>(std::popcount(x)); });
                break;
            case IR::Opcode::VectorReverseBits:
                dst_v = vec_unary<u8>(arg_vec(op.args[0]), [](u8 x) {
                    x = static_cast<u8>(((x & 0xF0u) >> 4) | ((x & 0x0Fu) << 4));
                    x = static_cast<u8>(((x & 0xCCu) >> 2) | ((x & 0x33u) << 2));
                    return static_cast<u8>(((x & 0xAAu) >> 1) | ((x & 0x55u) << 1));
                });
                break;
            case IR::Opcode::VectorReverseElementsInHalfGroups8: {
                const auto a = arg_vec(op.args[0]).bytes();
                std::array<u8, 16> out{};
                for (size_t i = 0; i < 16; i += 2) { out[i] = a[i + 1]; out[i + 1] = a[i]; }
                dst_v = Vec128::from_bytes(out);
                break;
            }
            case IR::Opcode::VectorReverseElementsInWordGroups8: {
                const auto a = arg_vec(op.args[0]).bytes();
                std::array<u8, 16> out{};
                for (size_t i = 0; i < 16; i += 4) for (size_t j = 0; j < 4; ++j) out[i + j] = a[i + 3 - j];
                dst_v = Vec128::from_bytes(out);
                break;
            }
            case IR::Opcode::VectorReverseElementsInWordGroups16: {
                Vec128 out{};
                for (size_t i = 0; i < 8; i += 2) {
                    out.set_lane<u16>(i, arg_vec(op.args[0]).lane<u16>(i + 1));
                    out.set_lane<u16>(i + 1, arg_vec(op.args[0]).lane<u16>(i));
                }
                dst_v = out;
                break;
            }
            case IR::Opcode::VectorReverseElementsInLongGroups8: {
                const auto a = arg_vec(op.args[0]).bytes();
                std::array<u8, 16> out{};
                for (size_t i = 0; i < 16; i += 8) for (size_t j = 0; j < 8; ++j) out[i + j] = a[i + 7 - j];
                dst_v = Vec128::from_bytes(out);
                break;
            }
            case IR::Opcode::VectorReverseElementsInLongGroups16: {
                Vec128 out{};
                for (size_t i = 0; i < 8; i += 4) for (size_t j = 0; j < 4; ++j) out.set_lane<u16>(i + j, arg_vec(op.args[0]).lane<u16>(i + 3 - j));
                dst_v = out;
                break;
            }
            case IR::Opcode::VectorReverseElementsInLongGroups32: {
                Vec128 out{};
                for (size_t i = 0; i < 4; i += 2) {
                    out.set_lane<u32>(i, arg_vec(op.args[0]).lane<u32>(i + 1));
                    out.set_lane<u32>(i + 1, arg_vec(op.args[0]).lane<u32>(i));
                }
                dst_v = out;
                break;
            }
            case IR::Opcode::VectorReduceAdd8:  { u8 s = 0; for (size_t i = 0; i < 16; ++i) s = static_cast<u8>(s + arg_vec(op.args[0]).lane<u8>(i)); dst_s = s; dst_v = Vec128::from_u64(s, 0); break; }
            case IR::Opcode::VectorReduceAdd16: { u16 s = 0; for (size_t i = 0; i < 8; ++i) s = static_cast<u16>(s + arg_vec(op.args[0]).lane<u16>(i)); dst_s = s; dst_v = Vec128::from_u64(s, 0); break; }
            case IR::Opcode::VectorReduceAdd32: { u32 s = 0; for (size_t i = 0; i < 4; ++i) s += arg_vec(op.args[0]).lane<u32>(i); dst_s = s; dst_v = Vec128::from_u64(s, 0); break; }
            case IR::Opcode::VectorReduceAdd64: { const u64 sum = arg_vec(op.args[0]).lo + arg_vec(op.args[0]).hi; dst_s = sum; dst_v = Vec128::from_u64(sum, 0); break; }
            case IR::Opcode::VectorSignedAbsoluteDifference8:    dst_v = vec_binary<s8>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](s8 x, s8 y) { return static_cast<s8>(std::abs(static_cast<int>(x) - static_cast<int>(y))); }); break;
            case IR::Opcode::VectorSignedAbsoluteDifference16:   dst_v = vec_binary<s16>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](s16 x, s16 y) { return static_cast<s16>(std::abs(static_cast<int>(x) - static_cast<int>(y))); }); break;
            case IR::Opcode::VectorSignedAbsoluteDifference32:   dst_v = vec_binary<s32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](s32 x, s32 y) { return static_cast<s32>(std::abs(static_cast<s64>(x) - static_cast<s64>(y))); }); break;
            case IR::Opcode::VectorUnsignedAbsoluteDifference8:  dst_v = vec_binary<u8>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u8 x, u8 y) { return static_cast<u8>(x > y ? x - y : y - x); }); break;
            case IR::Opcode::VectorUnsignedAbsoluteDifference16: dst_v = vec_binary<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u16 x, u16 y) { return static_cast<u16>(x > y ? x - y : y - x); }); break;
            case IR::Opcode::VectorUnsignedAbsoluteDifference32: dst_v = vec_binary<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [](u32 x, u32 y) { return x > y ? x - y : y - x; }); break;
#endif
            case IR::Opcode::VectorSignedSaturatedAbs8:  { bool s = false; dst_v = vec_unary<s8>(arg_vec(op.args[0]), [&](s8 x) { if (x == std::numeric_limits<s8>::min()) { s = true; return std::numeric_limits<s8>::max(); } return x < 0 ? static_cast<s8>(-x) : x; }); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedAbs16: { bool s = false; dst_v = vec_unary<s16>(arg_vec(op.args[0]), [&](s16 x) { if (x == std::numeric_limits<s16>::min()) { s = true; return std::numeric_limits<s16>::max(); } return x < 0 ? static_cast<s16>(-x) : x; }); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedAbs32: { bool s = false; dst_v = vec_unary<s32>(arg_vec(op.args[0]), [&](s32 x) { if (x == std::numeric_limits<s32>::min()) { s = true; return std::numeric_limits<s32>::max(); } return x < 0 ? -x : x; }); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedAbs64: { bool s = false; dst_v = vec_unary<s64>(arg_vec(op.args[0]), [&](s64 x) { if (x == std::numeric_limits<s64>::min()) { s = true; return std::numeric_limits<s64>::max(); } return x < 0 ? -x : x; }); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedNeg8:  { bool s = false; dst_v = vec_unary<s8>(arg_vec(op.args[0]), [&](s8 x) { if (x == std::numeric_limits<s8>::min()) { s = true; return std::numeric_limits<s8>::max(); } return static_cast<s8>(-x); }); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedNeg16: { bool s = false; dst_v = vec_unary<s16>(arg_vec(op.args[0]), [&](s16 x) { if (x == std::numeric_limits<s16>::min()) { s = true; return std::numeric_limits<s16>::max(); } return static_cast<s16>(-x); }); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedNeg32: { bool s = false; dst_v = vec_unary<s32>(arg_vec(op.args[0]), [&](s32 x) { if (x == std::numeric_limits<s32>::min()) { s = true; return std::numeric_limits<s32>::max(); } return -x; }); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedNeg64: { bool s = false; dst_v = vec_unary<s64>(arg_vec(op.args[0]), [&](s64 x) { if (x == std::numeric_limits<s64>::min()) { s = true; return std::numeric_limits<s64>::max(); } return -x; }); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedDoublingMultiplyHigh16:         { bool s = false; dst_v = vec_binary<s16>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](s16 x, s16 y) { return sqdmulh(x, y, false, s); }); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedDoublingMultiplyHigh32:         { bool s = false; dst_v = vec_binary<s32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](s32 x, s32 y) { return sqdmulh(x, y, false, s); }); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedDoublingMultiplyHighRounding16: { bool s = false; dst_v = vec_binary<s16>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](s16 x, s16 y) { return sqdmulh(x, y, true, s); }); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedDoublingMultiplyHighRounding32: { bool s = false; dst_v = vec_binary<s32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](s32 x, s32 y) { return sqdmulh(x, y, true, s); }); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedDoublingMultiplyLong16: {
                bool s = false; Vec128 out{};
                for (size_t i = 0; i < 4; ++i) {
                    const s16 x = arg_vec(op.args[0]).lane<s16>(i), y = arg_vec(op.args[1]).lane<s16>(i);
                    if (x == std::numeric_limits<s16>::min() && y == std::numeric_limits<s16>::min()) { s = true; out.set_lane<s32>(i, std::numeric_limits<s32>::max()); }
                    else out.set_lane<s32>(i, static_cast<s32>(x) * static_cast<s32>(y) * 2);
                }
                if (s) state.fpsr |= 0x08000000u;
                dst_v = out;
                break;
            }
            case IR::Opcode::VectorSignedSaturatedDoublingMultiplyLong32: {
                bool s = false; Vec128 out{};
                for (size_t i = 0; i < 2; ++i) {
                    const s32 x = arg_vec(op.args[0]).lane<s32>(i), y = arg_vec(op.args[1]).lane<s32>(i);
                    if (x == std::numeric_limits<s32>::min() && y == std::numeric_limits<s32>::min()) { s = true; out.set_lane<s64>(i, std::numeric_limits<s64>::max()); }
                    else out.set_lane<s64>(i, static_cast<s64>(x) * static_cast<s64>(y) * 2);
                }
                if (s) state.fpsr |= 0x08000000u;
                dst_v = out;
                break;
            }
            case IR::Opcode::VectorSignedSaturatedNarrowToSigned16:   { bool s = false; dst_v = vec_sat_narrow_lower<s16, s8>(arg_vec(op.args[0]), s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedNarrowToSigned32:   { bool s = false; dst_v = vec_sat_narrow_lower<s32, s16>(arg_vec(op.args[0]), s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedNarrowToSigned64:   { bool s = false; dst_v = vec_sat_narrow_lower<s64, s32>(arg_vec(op.args[0]), s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedNarrowToUnsigned16: { bool s = false; dst_v = vec_sat_narrow_lower<s16, u8>(arg_vec(op.args[0]), s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedNarrowToUnsigned32: { bool s = false; dst_v = vec_sat_narrow_lower<s32, u16>(arg_vec(op.args[0]), s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedNarrowToUnsigned64: { bool s = false; dst_v = vec_sat_narrow_lower<s64, u32>(arg_vec(op.args[0]), s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorUnsignedSaturatedNarrow16:         { bool s = false; dst_v = vec_sat_narrow_lower<u16, u8>(arg_vec(op.args[0]), s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorUnsignedSaturatedNarrow32:         { bool s = false; dst_v = vec_sat_narrow_lower<u32, u16>(arg_vec(op.args[0]), s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorUnsignedSaturatedNarrow64:         { bool s = false; dst_v = vec_sat_narrow_lower<u64, u32>(arg_vec(op.args[0]), s); if (s) state.fpsr |= 0x08000000u; break; }
            case IR::Opcode::VectorSignedSaturatedAccumulateUnsigned8: {
                bool s = false; Vec128 out{};
                for (size_t i = 0; i < 16; ++i) {
                    const int sum = static_cast<int>(arg_vec(op.args[0]).lane<s8>(i)) + static_cast<int>(arg_vec(op.args[1]).lane<u8>(i));
                    if (sum > 127) { s = true; out.set_lane<s8>(i, 127); }
                    else if (sum < -128) { s = true; out.set_lane<s8>(i, -128); }
                    else out.set_lane<s8>(i, static_cast<s8>(sum));
                }
                if (s) state.fpsr |= 0x08000000u;
                dst_v = out;
                break;
            }
            case IR::Opcode::VectorSignedSaturatedAccumulateUnsigned16: {
                bool s = false; Vec128 out{};
                for (size_t i = 0; i < 8; ++i) {
                    const s64 sum = static_cast<s64>(arg_vec(op.args[0]).lane<s16>(i)) + static_cast<s64>(arg_vec(op.args[1]).lane<u16>(i));
                    if (sum > 32767) { s = true; out.set_lane<s16>(i, 32767); }
                    else if (sum < -32768) { s = true; out.set_lane<s16>(i, -32768); }
                    else out.set_lane<s16>(i, static_cast<s16>(sum));
                }
                if (s) state.fpsr |= 0x08000000u;
                dst_v = out;
                break;
            }
            case IR::Opcode::VectorSignedSaturatedAccumulateUnsigned32: {
                bool s = false; Vec128 out{};
                for (size_t i = 0; i < 4; ++i) {
                    const s64 sum = static_cast<s64>(arg_vec(op.args[0]).lane<s32>(i)) + static_cast<s64>(arg_vec(op.args[1]).lane<u32>(i));
                    if (sum > std::numeric_limits<s32>::max()) { s = true; out.set_lane<s32>(i, std::numeric_limits<s32>::max()); }
                    else if (sum < std::numeric_limits<s32>::min()) { s = true; out.set_lane<s32>(i, std::numeric_limits<s32>::min()); }
                    else out.set_lane<s32>(i, static_cast<s32>(sum));
                }
                if (s) state.fpsr |= 0x08000000u;
                dst_v = out;
                break;
            }
            case IR::Opcode::VectorSignedSaturatedAccumulateUnsigned64: {
                bool s = false; Vec128 out{};
                for (size_t i = 0; i < 2; ++i) {
                    const __int128 sum = static_cast<__int128>(arg_vec(op.args[0]).lane<s64>(i)) + static_cast<__int128>(arg_vec(op.args[1]).lane<u64>(i));
                    if (sum > std::numeric_limits<s64>::max()) { s = true; out.set_lane<s64>(i, std::numeric_limits<s64>::max()); }
                    else if (sum < std::numeric_limits<s64>::min()) { s = true; out.set_lane<s64>(i, std::numeric_limits<s64>::min()); }
                    else out.set_lane<s64>(i, static_cast<s64>(sum));
                }
                if (s) state.fpsr |= 0x08000000u;
                dst_v = out;
                break;
            }
            case IR::Opcode::VectorUnsignedSaturatedAccumulateSigned8: {
                bool s = false; Vec128 out{};
                for (size_t i = 0; i < 16; ++i) {
                    const int sum = static_cast<int>(arg_vec(op.args[0]).lane<u8>(i)) + static_cast<int>(arg_vec(op.args[1]).lane<s8>(i));
                    if (sum > 255) { s = true; out.set_lane<u8>(i, 255); }
                    else if (sum < 0) { s = true; out.set_lane<u8>(i, 0); }
                    else out.set_lane<u8>(i, static_cast<u8>(sum));
                }
                if (s) state.fpsr |= 0x08000000u;
                dst_v = out;
                break;
            }
            case IR::Opcode::VectorUnsignedSaturatedAccumulateSigned16: {
                bool s = false; Vec128 out{};
                for (size_t i = 0; i < 8; ++i) {
                    const s64 sum = static_cast<s64>(arg_vec(op.args[0]).lane<u16>(i)) + static_cast<s64>(arg_vec(op.args[1]).lane<s16>(i));
                    if (sum > 65535) { s = true; out.set_lane<u16>(i, 65535); }
                    else if (sum < 0) { s = true; out.set_lane<u16>(i, 0); }
                    else out.set_lane<u16>(i, static_cast<u16>(sum));
                }
                if (s) state.fpsr |= 0x08000000u;
                dst_v = out;
                break;
            }
            case IR::Opcode::VectorUnsignedSaturatedAccumulateSigned32: {
                bool s = false; Vec128 out{};
                for (size_t i = 0; i < 4; ++i) {
                    const s64 sum = static_cast<s64>(arg_vec(op.args[0]).lane<u32>(i)) + static_cast<s64>(arg_vec(op.args[1]).lane<s32>(i));
                    if (sum > 0xFFFFFFFFll) { s = true; out.set_lane<u32>(i, 0xFFFFFFFFu); }
                    else if (sum < 0) { s = true; out.set_lane<u32>(i, 0); }
                    else out.set_lane<u32>(i, static_cast<u32>(sum));
                }
                if (s) state.fpsr |= 0x08000000u;
                dst_v = out;
                break;
            }
            case IR::Opcode::VectorUnsignedSaturatedAccumulateSigned64: {
                bool s = false; Vec128 out{};
                for (size_t i = 0; i < 2; ++i) {
                    const __int128 sum = static_cast<__int128>(arg_vec(op.args[0]).lane<u64>(i)) + static_cast<__int128>(arg_vec(op.args[1]).lane<s64>(i));
                    if (sum > static_cast<__int128>(std::numeric_limits<u64>::max())) { s = true; out.set_lane<u64>(i, std::numeric_limits<u64>::max()); }
                    else if (sum < 0) { s = true; out.set_lane<u64>(i, 0); }
                    else out.set_lane<u64>(i, static_cast<u64>(sum));
                }
                if (s) state.fpsr |= 0x08000000u;
                dst_v = out;
                break;
            }
            case IR::Opcode::VectorTableLookup64: {
                const u64 def = arg_u64(op.args[0]);
                const CompiledArg &tbl = op.args[1];
                const u64 idxs = arg_u64(op.args[2]);
                std::array<u8, 32> bytes{};
                const size_t limit = static_cast<size_t>(tbl.table_count) * 8u;
                for (u8 t = 0; t < tbl.table_count; ++t) {
                    std::memcpy(bytes.data() + t * 8u, &s_slots[tbl.table_slots[t]], 8);
                }
                u64 out = 0;
                for (size_t i = 0; i < 8; ++i) {
                    const u8 idx = static_cast<u8>((idxs >> (i * 8)) & 0xFFu);
                    const u8 val = (idx < limit) ? bytes[idx] : static_cast<u8>((def >> (i * 8)) & 0xFFu);
                    out |= static_cast<u64>(val) << (i * 8);
                }
                dst_s = out; dst_v = Vec128::from_u64(out, 0);
                break;
            }
            case IR::Opcode::VectorTableLookup128: {
                const auto def = arg_vec(op.args[0]).bytes();
                const CompiledArg &tbl = op.args[1];
                const auto idxs = arg_vec(op.args[2]).bytes();
                std::array<u8, 64> bytes{};
                const size_t limit = static_cast<size_t>(tbl.table_count) * 16u;
                for (u8 t = 0; t < tbl.table_count; ++t) {
                    std::memcpy(bytes.data() + t * 16u, &v_slots[tbl.table_slots[t]], 16);
                }
                std::array<u8, 16> out{};
                for (size_t i = 0; i < 16; ++i)
                    out[i] = (idxs[i] < limit) ? bytes[idxs[i]] : def[i];
                dst_v = Vec128::from_bytes(out);
                break;
            }
            case IR::Opcode::VectorUnsignedRecipEstimate:
                dst_v = vec_unary<u32>(arg_vec(op.args[0]), arm_urecpe_u32);
                break;
            case IR::Opcode::VectorUnsignedRecipSqrtEstimate:
                dst_v = vec_unary<u32>(arg_vec(op.args[0]), arm_ursqrte_u32);
                break;

            // -------- Scalar Floating-Point --------
            case IR::Opcode::FPAbs16: dst_s = arg_u16(op.args[0]) & 0x7FFFu; break;
            case IR::Opcode::FPAbs32: dst_s = arg_u32(op.args[0]) & 0x7FFFFFFFu; break;
            case IR::Opcode::FPAbs64: dst_s = arg_u64(op.args[0]) & 0x7FFFFFFFFFFFFFFFull; break;
            case IR::Opcode::FPNeg16: dst_s = arg_u16(op.args[0]) ^ 0x8000u; break;
            case IR::Opcode::FPNeg32: dst_s = arg_u32(op.args[0]) ^ 0x80000000u; break;
            case IR::Opcode::FPNeg64: dst_s = arg_u64(op.args[0]) ^ 0x8000000000000000ull; break;
            case IR::Opcode::FPAdd32: { FP::FPSR fs{}; dst_s = fp_binop<float, false>(arg_u32(op.args[0]), arg_u32(op.args[1]), cur_fpcr, fs, [](float a, float b) { return a + b; }); merge_fpsr(fs); break; }
            case IR::Opcode::FPAdd64: { FP::FPSR fs{}; dst_s = fp_binop<double, false>(arg_u64(op.args[0]), arg_u64(op.args[1]), cur_fpcr, fs, [](double a, double b) { return a + b; }); merge_fpsr(fs); break; }
            case IR::Opcode::FPSub32: { FP::FPSR fs{}; dst_s = fp_binop<float, false>(arg_u32(op.args[0]), arg_u32(op.args[1]), cur_fpcr, fs, [](float a, float b) { return a - b; }); merge_fpsr(fs); break; }
            case IR::Opcode::FPSub64: { FP::FPSR fs{}; dst_s = fp_binop<double, false>(arg_u64(op.args[0]), arg_u64(op.args[1]), cur_fpcr, fs, [](double a, double b) { return a - b; }); merge_fpsr(fs); break; }
            case IR::Opcode::FPMul32: { FP::FPSR fs{}; dst_s = fp_binop<float, true>(arg_u32(op.args[0]), arg_u32(op.args[1]), cur_fpcr, fs, [](float a, float b) { return a * b; }); merge_fpsr(fs); break; }
            case IR::Opcode::FPMul64: { FP::FPSR fs{}; dst_s = fp_binop<double, true>(arg_u64(op.args[0]), arg_u64(op.args[1]), cur_fpcr, fs, [](double a, double b) { return a * b; }); merge_fpsr(fs); break; }
            case IR::Opcode::FPDiv32: { FP::FPSR fs{}; dst_s = fp_binop<float, true>(arg_u32(op.args[0]), arg_u32(op.args[1]), cur_fpcr, fs, [](float a, float b) { return a / b; }); merge_fpsr(fs); break; }
            case IR::Opcode::FPDiv64: { FP::FPSR fs{}; dst_s = fp_binop<double, true>(arg_u64(op.args[0]), arg_u64(op.args[1]), cur_fpcr, fs, [](double a, double b) { return a / b; }); merge_fpsr(fs); break; }
            case IR::Opcode::FPSqrt32: { FP::FPSR fs{}; dst_s = fp_sqrt<float>(arg_u32(op.args[0]), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPSqrt64: { FP::FPSR fs{}; dst_s = fp_sqrt<double>(arg_u64(op.args[0]), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPMax32:        { FP::FPSR fs{}; dst_s = fp_minmax<float>(arg_u32(op.args[0]), arg_u32(op.args[1]), true, false, cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPMax64:        { FP::FPSR fs{}; dst_s = fp_minmax<double>(arg_u64(op.args[0]), arg_u64(op.args[1]), true, false, cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPMaxNumeric32: { FP::FPSR fs{}; dst_s = fp_minmax<float>(arg_u32(op.args[0]), arg_u32(op.args[1]), true, true, cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPMaxNumeric64: { FP::FPSR fs{}; dst_s = fp_minmax<double>(arg_u64(op.args[0]), arg_u64(op.args[1]), true, true, cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPMin32:        { FP::FPSR fs{}; dst_s = fp_minmax<float>(arg_u32(op.args[0]), arg_u32(op.args[1]), false, false, cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPMin64:        { FP::FPSR fs{}; dst_s = fp_minmax<double>(arg_u64(op.args[0]), arg_u64(op.args[1]), false, false, cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPMinNumeric32: { FP::FPSR fs{}; dst_s = fp_minmax<float>(arg_u32(op.args[0]), arg_u32(op.args[1]), false, true, cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPMinNumeric64: { FP::FPSR fs{}; dst_s = fp_minmax<double>(arg_u64(op.args[0]), arg_u64(op.args[1]), false, true, cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPMulX32:       { FP::FPSR fs{}; dst_s = fp_mulx<float>(arg_u32(op.args[0]), arg_u32(op.args[1]), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPMulX64:       { FP::FPSR fs{}; dst_s = fp_mulx<double>(arg_u64(op.args[0]), arg_u64(op.args[1]), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPCompare32:    { FP::FPSR fs{}; dst_s = fp_compare_nzcv<float>(arg_u32(op.args[0]), arg_u32(op.args[1]), arg_u1(op.args[2]), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPCompare64:    { FP::FPSR fs{}; dst_s = fp_compare_nzcv<double>(arg_u64(op.args[0]), arg_u64(op.args[1]), arg_u1(op.args[2]), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPMulAdd16:     { FP::FPSR fs{}; dst_s = FP::FPMulAdd<u16>(arg_u16(op.args[0]), arg_u16(op.args[1]), arg_u16(op.args[2]), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPMulAdd32:     { FP::FPSR fs{}; dst_s = fp_fma_fast<float, false>(arg_u32(op.args[0]), arg_u32(op.args[1]), arg_u32(op.args[2]), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPMulAdd64:     { FP::FPSR fs{}; dst_s = fp_fma_fast<double, false>(arg_u64(op.args[0]), arg_u64(op.args[1]), arg_u64(op.args[2]), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPMulSub16:     { FP::FPSR fs{}; dst_s = FP::FPMulSub<u16>(arg_u16(op.args[0]), arg_u16(op.args[1]), arg_u16(op.args[2]), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPMulSub32:     { FP::FPSR fs{}; dst_s = fp_fma_fast<float, true>(arg_u32(op.args[0]), arg_u32(op.args[1]), arg_u32(op.args[2]), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPMulSub64:     { FP::FPSR fs{}; dst_s = fp_fma_fast<double, true>(arg_u64(op.args[0]), arg_u64(op.args[1]), arg_u64(op.args[2]), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPRecipEstimate16:  { FP::FPSR fs{}; dst_s = FP::FPRecipEstimate<u16>(arg_u16(op.args[0]), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPRecipEstimate32:  { FP::FPSR fs{}; dst_s = FP::FPRecipEstimate<u32>(arg_u32(op.args[0]), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPRecipEstimate64:  { FP::FPSR fs{}; dst_s = FP::FPRecipEstimate<u64>(arg_u64(op.args[0]), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPRecipExponent16:  { FP::FPSR fs{}; dst_s = FP::FPRecipExponent<u16>(arg_u16(op.args[0]), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPRecipExponent32:  { FP::FPSR fs{}; dst_s = FP::FPRecipExponent<u32>(arg_u32(op.args[0]), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPRecipExponent64:  { FP::FPSR fs{}; dst_s = FP::FPRecipExponent<u64>(arg_u64(op.args[0]), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPRecipStepFused16: { FP::FPSR fs{}; dst_s = FP::FPRecipStepFused<u16>(arg_u16(op.args[0]), arg_u16(op.args[1]), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPRecipStepFused32: { FP::FPSR fs{}; dst_s = FP::FPRecipStepFused<u32>(arg_u32(op.args[0]), arg_u32(op.args[1]), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPRecipStepFused64: { FP::FPSR fs{}; dst_s = FP::FPRecipStepFused<u64>(arg_u64(op.args[0]), arg_u64(op.args[1]), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPRSqrtEstimate16:  { FP::FPSR fs{}; dst_s = FP::FPRSqrtEstimate<u16>(arg_u16(op.args[0]), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPRSqrtEstimate32:  { FP::FPSR fs{}; dst_s = FP::FPRSqrtEstimate<u32>(arg_u32(op.args[0]), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPRSqrtEstimate64:  { FP::FPSR fs{}; dst_s = FP::FPRSqrtEstimate<u64>(arg_u64(op.args[0]), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPRSqrtStepFused16: { FP::FPSR fs{}; dst_s = FP::FPRSqrtStepFused<u16>(arg_u16(op.args[0]), arg_u16(op.args[1]), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPRSqrtStepFused32: { FP::FPSR fs{}; dst_s = FP::FPRSqrtStepFused<u32>(arg_u32(op.args[0]), arg_u32(op.args[1]), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPRSqrtStepFused64: { FP::FPSR fs{}; dst_s = FP::FPRSqrtStepFused<u64>(arg_u64(op.args[0]), arg_u64(op.args[1]), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPRoundInt16:       { FP::FPSR fs{}; dst_s = FP::FPRoundInt<u16>(arg_u16(op.args[0]), cur_fpcr, static_cast<FP::RoundingMode>(arg_u8(op.args[1])), arg_u1(op.args[2]), fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPRoundInt32:       { FP::FPSR fs{}; dst_s = FP::FPRoundInt<u32>(arg_u32(op.args[0]), cur_fpcr, static_cast<FP::RoundingMode>(arg_u8(op.args[1])), arg_u1(op.args[2]), fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPRoundInt64:       { FP::FPSR fs{}; dst_s = FP::FPRoundInt<u64>(arg_u64(op.args[0]), cur_fpcr, static_cast<FP::RoundingMode>(arg_u8(op.args[1])), arg_u1(op.args[2]), fs); merge_fpsr(fs); break; }

            // -------- Scalar FP Conversions --------
            case IR::Opcode::FPHalfToDouble:   { FP::FPSR fs{}; dst_s = FP::FPConvert<u64, u16>(arg_u16(op.args[0]), cur_fpcr, static_cast<FP::RoundingMode>(arg_u8(op.args[1])), fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPHalfToSingle:   { FP::FPSR fs{}; dst_s = FP::FPConvert<u32, u16>(arg_u16(op.args[0]), cur_fpcr, static_cast<FP::RoundingMode>(arg_u8(op.args[1])), fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPSingleToDouble: { FP::FPSR fs{}; dst_s = FP::FPConvert<u64, u32>(arg_u32(op.args[0]), cur_fpcr, static_cast<FP::RoundingMode>(arg_u8(op.args[1])), fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPSingleToHalf:   { FP::FPSR fs{}; dst_s = FP::FPConvert<u16, u32>(arg_u32(op.args[0]), cur_fpcr, static_cast<FP::RoundingMode>(arg_u8(op.args[1])), fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPDoubleToHalf:   { FP::FPSR fs{}; dst_s = FP::FPConvert<u16, u64>(arg_u64(op.args[0]), cur_fpcr, static_cast<FP::RoundingMode>(arg_u8(op.args[1])), fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPDoubleToSingle: { FP::FPSR fs{}; dst_s = FP::FPConvert<u32, u64>(arg_u64(op.args[0]), cur_fpcr, static_cast<FP::RoundingMode>(arg_u8(op.args[1])), fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPDoubleToFixedS16: { FP::FPSR fs{}; dst_s = FP::FPToFixed<u64>(16, arg_u64(op.args[0]), arg_u8(op.args[1]), false, cur_fpcr, static_cast<FP::RoundingMode>(arg_u8(op.args[2])), fs) & 0xFFFFu; merge_fpsr(fs); break; }
            case IR::Opcode::FPDoubleToFixedS32: { FP::FPSR fs{}; dst_s = FP::FPToFixed<u64>(32, arg_u64(op.args[0]), arg_u8(op.args[1]), false, cur_fpcr, static_cast<FP::RoundingMode>(arg_u8(op.args[2])), fs) & 0xFFFFFFFFu; merge_fpsr(fs); break; }
            case IR::Opcode::FPDoubleToFixedS64: { FP::FPSR fs{}; dst_s = FP::FPToFixed<u64>(64, arg_u64(op.args[0]), arg_u8(op.args[1]), false, cur_fpcr, static_cast<FP::RoundingMode>(arg_u8(op.args[2])), fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPDoubleToFixedU16: { FP::FPSR fs{}; dst_s = FP::FPToFixed<u64>(16, arg_u64(op.args[0]), arg_u8(op.args[1]), true,  cur_fpcr, static_cast<FP::RoundingMode>(arg_u8(op.args[2])), fs) & 0xFFFFu; merge_fpsr(fs); break; }
            case IR::Opcode::FPDoubleToFixedU32: { FP::FPSR fs{}; dst_s = FP::FPToFixed<u64>(32, arg_u64(op.args[0]), arg_u8(op.args[1]), true,  cur_fpcr, static_cast<FP::RoundingMode>(arg_u8(op.args[2])), fs) & 0xFFFFFFFFu; merge_fpsr(fs); break; }
            case IR::Opcode::FPDoubleToFixedU64: { FP::FPSR fs{}; dst_s = FP::FPToFixed<u64>(64, arg_u64(op.args[0]), arg_u8(op.args[1]), true,  cur_fpcr, static_cast<FP::RoundingMode>(arg_u8(op.args[2])), fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPHalfToFixedS16:   { FP::FPSR fs{}; dst_s = FP::FPToFixed<u16>(16, arg_u16(op.args[0]), arg_u8(op.args[1]), false, cur_fpcr, static_cast<FP::RoundingMode>(arg_u8(op.args[2])), fs) & 0xFFFFu; merge_fpsr(fs); break; }
            case IR::Opcode::FPHalfToFixedS32:   { FP::FPSR fs{}; dst_s = FP::FPToFixed<u16>(32, arg_u16(op.args[0]), arg_u8(op.args[1]), false, cur_fpcr, static_cast<FP::RoundingMode>(arg_u8(op.args[2])), fs) & 0xFFFFFFFFu; merge_fpsr(fs); break; }
            case IR::Opcode::FPHalfToFixedS64:   { FP::FPSR fs{}; dst_s = FP::FPToFixed<u16>(64, arg_u16(op.args[0]), arg_u8(op.args[1]), false, cur_fpcr, static_cast<FP::RoundingMode>(arg_u8(op.args[2])), fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPHalfToFixedU16:   { FP::FPSR fs{}; dst_s = FP::FPToFixed<u16>(16, arg_u16(op.args[0]), arg_u8(op.args[1]), true,  cur_fpcr, static_cast<FP::RoundingMode>(arg_u8(op.args[2])), fs) & 0xFFFFu; merge_fpsr(fs); break; }
            case IR::Opcode::FPHalfToFixedU32:   { FP::FPSR fs{}; dst_s = FP::FPToFixed<u16>(32, arg_u16(op.args[0]), arg_u8(op.args[1]), true,  cur_fpcr, static_cast<FP::RoundingMode>(arg_u8(op.args[2])), fs) & 0xFFFFFFFFu; merge_fpsr(fs); break; }
            case IR::Opcode::FPHalfToFixedU64:   { FP::FPSR fs{}; dst_s = FP::FPToFixed<u16>(64, arg_u16(op.args[0]), arg_u8(op.args[1]), true,  cur_fpcr, static_cast<FP::RoundingMode>(arg_u8(op.args[2])), fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPSingleToFixedS16: { FP::FPSR fs{}; dst_s = FP::FPToFixed<u32>(16, arg_u32(op.args[0]), arg_u8(op.args[1]), false, cur_fpcr, static_cast<FP::RoundingMode>(arg_u8(op.args[2])), fs) & 0xFFFFu; merge_fpsr(fs); break; }
            case IR::Opcode::FPSingleToFixedS32: { FP::FPSR fs{}; dst_s = fp_single_to_s32_fast(arg_u32(op.args[0]), arg_u8(op.args[1]), static_cast<FP::RoundingMode>(arg_u8(op.args[2])), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPSingleToFixedS64: { FP::FPSR fs{}; dst_s = FP::FPToFixed<u32>(64, arg_u32(op.args[0]), arg_u8(op.args[1]), false, cur_fpcr, static_cast<FP::RoundingMode>(arg_u8(op.args[2])), fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPSingleToFixedU16: { FP::FPSR fs{}; dst_s = FP::FPToFixed<u32>(16, arg_u32(op.args[0]), arg_u8(op.args[1]), true,  cur_fpcr, static_cast<FP::RoundingMode>(arg_u8(op.args[2])), fs) & 0xFFFFu; merge_fpsr(fs); break; }
            case IR::Opcode::FPSingleToFixedU32: { FP::FPSR fs{}; dst_s = fp_single_to_u32_fast(arg_u32(op.args[0]), arg_u8(op.args[1]), static_cast<FP::RoundingMode>(arg_u8(op.args[2])), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPSingleToFixedU64: { FP::FPSR fs{}; dst_s = FP::FPToFixed<u32>(64, arg_u32(op.args[0]), arg_u8(op.args[1]), true,  cur_fpcr, static_cast<FP::RoundingMode>(arg_u8(op.args[2])), fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPFixedU16ToSingle: { FP::FPSR fs{}; dst_s = fp_fixed_to_fp<float, u16>(arg_u16(op.args[0]), arg_u8(op.args[1]), static_cast<FP::RoundingMode>(arg_u8(op.args[2])), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPFixedS16ToSingle: { FP::FPSR fs{}; dst_s = fp_fixed_to_fp<float, s16>(static_cast<s16>(arg_u16(op.args[0])), arg_u8(op.args[1]), static_cast<FP::RoundingMode>(arg_u8(op.args[2])), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPFixedU16ToDouble: { FP::FPSR fs{}; dst_s = fp_fixed_to_fp<double, u16>(arg_u16(op.args[0]), arg_u8(op.args[1]), static_cast<FP::RoundingMode>(arg_u8(op.args[2])), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPFixedS16ToDouble: { FP::FPSR fs{}; dst_s = fp_fixed_to_fp<double, s16>(static_cast<s16>(arg_u16(op.args[0])), arg_u8(op.args[1]), static_cast<FP::RoundingMode>(arg_u8(op.args[2])), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPFixedU32ToSingle: { FP::FPSR fs{}; dst_s = fp_fixed_to_fp<float, u32>(arg_u32(op.args[0]), arg_u8(op.args[1]), static_cast<FP::RoundingMode>(arg_u8(op.args[2])), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPFixedS32ToSingle: { FP::FPSR fs{}; dst_s = fp_fixed_to_fp<float, s32>(static_cast<s32>(arg_u32(op.args[0])), arg_u8(op.args[1]), static_cast<FP::RoundingMode>(arg_u8(op.args[2])), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPFixedU32ToDouble: { FP::FPSR fs{}; dst_s = fp_fixed_to_fp<double, u32>(arg_u32(op.args[0]), arg_u8(op.args[1]), static_cast<FP::RoundingMode>(arg_u8(op.args[2])), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPFixedS32ToDouble: { FP::FPSR fs{}; dst_s = fp_fixed_to_fp<double, s32>(static_cast<s32>(arg_u32(op.args[0])), arg_u8(op.args[1]), static_cast<FP::RoundingMode>(arg_u8(op.args[2])), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPFixedU64ToSingle: { FP::FPSR fs{}; dst_s = fp_fixed_to_fp<float, u64>(arg_u64(op.args[0]), arg_u8(op.args[1]), static_cast<FP::RoundingMode>(arg_u8(op.args[2])), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPFixedS64ToSingle: { FP::FPSR fs{}; dst_s = fp_fixed_to_fp<float, s64>(static_cast<s64>(arg_u64(op.args[0])), arg_u8(op.args[1]), static_cast<FP::RoundingMode>(arg_u8(op.args[2])), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPFixedU64ToDouble: { FP::FPSR fs{}; dst_s = fp_fixed_to_fp<double, u64>(arg_u64(op.args[0]), arg_u8(op.args[1]), static_cast<FP::RoundingMode>(arg_u8(op.args[2])), cur_fpcr, fs); merge_fpsr(fs); break; }
            case IR::Opcode::FPFixedS64ToDouble: { FP::FPSR fs{}; dst_s = fp_fixed_to_fp<double, s64>(static_cast<s64>(arg_u64(op.args[0])), arg_u8(op.args[1]), static_cast<FP::RoundingMode>(arg_u8(op.args[2])), cur_fpcr, fs); merge_fpsr(fs); break; }

            // -------- Vector Floating-Point --------
            case IR::Opcode::FPVectorAbs16: dst_v = vec_unary<u16>(arg_vec(op.args[0]), [](u16 x) { return static_cast<u16>(x & 0x7FFFu); }); break;
            case IR::Opcode::FPVectorAbs32: dst_v = vec_unary<u32>(arg_vec(op.args[0]), [](u32 x) { return x & 0x7FFFFFFFu; }); break;
            case IR::Opcode::FPVectorAbs64: dst_v = vec_unary<u64>(arg_vec(op.args[0]), [](u64 x) { return x & 0x7FFFFFFFFFFFFFFFull; }); break;
            case IR::Opcode::FPVectorNeg16: dst_v = vec_unary<u16>(arg_vec(op.args[0]), [](u16 x) { return static_cast<u16>(x ^ 0x8000u); }); break;
            case IR::Opcode::FPVectorNeg32: dst_v = vec_unary<u32>(arg_vec(op.args[0]), [](u32 x) { return x ^ 0x80000000u; }); break;
            case IR::Opcode::FPVectorNeg64: dst_v = vec_unary<u64>(arg_vec(op.args[0]), [](u64 x) { return x ^ 0x8000000000000000ull; }); break;
#if defined(__aarch64__)
            case IR::Opcode::FPVectorAdd32: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = neon::fp32x4_binop<false>(arg_vec(op.args[0]), arg_vec(op.args[1]), fpcr, fs, [](float32x4_t x, float32x4_t y) { return vaddq_f32(x, y); }, [](float x, float y) { return x + y; }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorAdd64: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u64 a, u64 b) { return fp_binop<double, false>(a, b, fpcr, fs, [](double x, double y) { return x + y; }); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorSub32: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = neon::fp32x4_binop<false>(arg_vec(op.args[0]), arg_vec(op.args[1]), fpcr, fs, [](float32x4_t x, float32x4_t y) { return vsubq_f32(x, y); }, [](float x, float y) { return x - y; }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorSub64: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u64 a, u64 b) { return fp_binop<double, false>(a, b, fpcr, fs, [](double x, double y) { return x - y; }); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorMul32: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = neon::fp32x4_binop<true>(arg_vec(op.args[0]), arg_vec(op.args[1]), fpcr, fs, [](float32x4_t x, float32x4_t y) { return vmulq_f32(x, y); }, [](float x, float y) { return x * y; }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorMul64: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u64 a, u64 b) { return fp_binop<double, true>(a, b, fpcr, fs, [](double x, double y) { return x * y; }); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorDiv32: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = neon::fp32x4_binop<true>(arg_vec(op.args[0]), arg_vec(op.args[1]), fpcr, fs, [](float32x4_t x, float32x4_t y) { return vdivq_f32(x, y); }, [](float x, float y) { return x / y; }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorDiv64: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u64 a, u64 b) { return fp_binop<double, true>(a, b, fpcr, fs, [](double x, double y) { return x / y; }); }); merge_fpsr(fs); break; }
#else
            case IR::Opcode::FPVectorAdd32: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u32 a, u32 b) { return fp_binop<float, false>(a, b, fpcr, fs, [](float x, float y) { return x + y; }); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorAdd64: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u64 a, u64 b) { return fp_binop<double, false>(a, b, fpcr, fs, [](double x, double y) { return x + y; }); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorSub32: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u32 a, u32 b) { return fp_binop<float, false>(a, b, fpcr, fs, [](float x, float y) { return x - y; }); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorSub64: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u64 a, u64 b) { return fp_binop<double, false>(a, b, fpcr, fs, [](double x, double y) { return x - y; }); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorMul32: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u32 a, u32 b) { return fp_binop<float, true>(a, b, fpcr, fs, [](float x, float y) { return x * y; }); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorMul64: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u64 a, u64 b) { return fp_binop<double, true>(a, b, fpcr, fs, [](double x, double y) { return x * y; }); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorDiv32: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u32 a, u32 b) { return fp_binop<float, true>(a, b, fpcr, fs, [](float x, float y) { return x / y; }); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorDiv64: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u64 a, u64 b) { return fp_binop<double, true>(a, b, fpcr, fs, [](double x, double y) { return x / y; }); }); merge_fpsr(fs); break; }
#endif
            case IR::Opcode::FPVectorSqrt32: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[1])); FP::FPSR fs{}; dst_v = vec_unary<u32>(arg_vec(op.args[0]), [&](u32 a) { return fp_sqrt<float>(a, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorSqrt64: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[1])); FP::FPSR fs{}; dst_v = vec_unary<u64>(arg_vec(op.args[0]), [&](u64 a) { return fp_sqrt<double>(a, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorMax32:        { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u32 a, u32 b) { return fp_minmax<float>(a, b, true, false, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorMax64:        { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u64 a, u64 b) { return fp_minmax<double>(a, b, true, false, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorMaxNumeric32: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u32 a, u32 b) { return fp_minmax<float>(a, b, true, true, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorMaxNumeric64: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u64 a, u64 b) { return fp_minmax<double>(a, b, true, true, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorMin32:        { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u32 a, u32 b) { return fp_minmax<float>(a, b, false, false, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorMin64:        { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u64 a, u64 b) { return fp_minmax<double>(a, b, false, false, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorMinNumeric32: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u32 a, u32 b) { return fp_minmax<float>(a, b, false, true, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorMinNumeric64: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u64 a, u64 b) { return fp_minmax<double>(a, b, false, true, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorMulX32:       { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u32 a, u32 b) { return fp_mulx<float>(a, b, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorMulX64:       { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u64 a, u64 b) { return fp_mulx<double>(a, b, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorEqual16: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u16 a, u16 b) { return FP::FPCompareEQ<u16>(a, b, fpcr, fs) ? u16(0xFFFF) : u16(0); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorEqual32: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u32 a, u32 b) { return FP::FPCompareEQ<u32>(a, b, fpcr, fs) ? 0xFFFFFFFFu : 0u; }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorEqual64: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u64 a, u64 b) { return FP::FPCompareEQ<u64>(a, b, fpcr, fs) ? ~0ull : 0ull; }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorGreater32:      { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u32 a, u32 b) { return fp_compare_nzcv<float>(a, b, true, fpcr, fs) == 0x20000000u ? 0xFFFFFFFFu : 0u; }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorGreater64:      { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u64 a, u64 b) { return fp_compare_nzcv<double>(a, b, true, fpcr, fs) == 0x20000000u ? ~0ull : 0ull; }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorGreaterEqual32: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u32 a, u32 b) { const u32 c = fp_compare_nzcv<float>(a, b, true, fpcr, fs); return (c == 0x20000000u || c == 0x60000000u) ? 0xFFFFFFFFu : 0u; }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorGreaterEqual64: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u64 a, u64 b) { const u32 c = fp_compare_nzcv<double>(a, b, true, fpcr, fs); return (c == 0x20000000u || c == 0x60000000u) ? ~0ull : 0ull; }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorMulAdd16: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[3])); FP::FPSR fs{}; dst_v = vec_ternary<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), arg_vec(op.args[2]), [&](u16 a, u16 b, u16 c) { return FP::FPMulAdd<u16>(a, b, c, fpcr, fs); }); merge_fpsr(fs); break; }
#if defined(__aarch64__)
            case IR::Opcode::FPVectorMulAdd32: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[3])); FP::FPSR fs{}; dst_v = neon::fp32x4_fma(arg_vec(op.args[0]), arg_vec(op.args[1]), arg_vec(op.args[2]), fpcr, fs); merge_fpsr(fs); break; }
#else
            case IR::Opcode::FPVectorMulAdd32: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[3])); FP::FPSR fs{}; dst_v = vec_ternary<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), arg_vec(op.args[2]), [&](u32 a, u32 b, u32 c) { return fp_fma_fast<float, false>(a, b, c, fpcr, fs); }); merge_fpsr(fs); break; }
#endif
            case IR::Opcode::FPVectorMulAdd64: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[3])); FP::FPSR fs{}; dst_v = vec_ternary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), arg_vec(op.args[2]), [&](u64 a, u64 b, u64 c) { return fp_fma_fast<double, false>(a, b, c, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorPairedAdd32:      { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_paired<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, [&](u32 a, u32 b) { return fp_binop<float>(a, b, fpcr, fs, [](float x, float y) { return x + y; }); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorPairedAdd64:      { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_paired<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), false, [&](u64 a, u64 b) { return fp_binop<double>(a, b, fpcr, fs, [](double x, double y) { return x + y; }); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorPairedAddLower32: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_paired<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), true,  [&](u32 a, u32 b) { return fp_binop<float>(a, b, fpcr, fs, [](float x, float y) { return x + y; }); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorPairedAddLower64: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_paired<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), true,  [&](u64 a, u64 b) { return fp_binop<double>(a, b, fpcr, fs, [](double x, double y) { return x + y; }); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorRecipEstimate16:  { const auto fpcr = block_fpcr(blk, arg_u1(op.args[1])); FP::FPSR fs{}; dst_v = vec_unary<u16>(arg_vec(op.args[0]), [&](u16 a) { return FP::FPRecipEstimate<u16>(a, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorRecipEstimate32:  { const auto fpcr = block_fpcr(blk, arg_u1(op.args[1])); FP::FPSR fs{}; dst_v = vec_unary<u32>(arg_vec(op.args[0]), [&](u32 a) { return FP::FPRecipEstimate<u32>(a, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorRecipEstimate64:  { const auto fpcr = block_fpcr(blk, arg_u1(op.args[1])); FP::FPSR fs{}; dst_v = vec_unary<u64>(arg_vec(op.args[0]), [&](u64 a) { return FP::FPRecipEstimate<u64>(a, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorRecipStepFused16: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u16 a, u16 b) { return FP::FPRecipStepFused<u16>(a, b, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorRecipStepFused32: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u32 a, u32 b) { return FP::FPRecipStepFused<u32>(a, b, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorRecipStepFused64: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u64 a, u64 b) { return FP::FPRecipStepFused<u64>(a, b, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorRSqrtEstimate16:  { const auto fpcr = block_fpcr(blk, arg_u1(op.args[1])); FP::FPSR fs{}; dst_v = vec_unary<u16>(arg_vec(op.args[0]), [&](u16 a) { return FP::FPRSqrtEstimate<u16>(a, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorRSqrtEstimate32:  { const auto fpcr = block_fpcr(blk, arg_u1(op.args[1])); FP::FPSR fs{}; dst_v = vec_unary<u32>(arg_vec(op.args[0]), [&](u32 a) { return FP::FPRSqrtEstimate<u32>(a, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorRSqrtEstimate64:  { const auto fpcr = block_fpcr(blk, arg_u1(op.args[1])); FP::FPSR fs{}; dst_v = vec_unary<u64>(arg_vec(op.args[0]), [&](u64 a) { return FP::FPRSqrtEstimate<u64>(a, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorRSqrtStepFused16: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u16>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u16 a, u16 b) { return FP::FPRSqrtStepFused<u16>(a, b, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorRSqrtStepFused32: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u32>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u32 a, u32 b) { return FP::FPRSqrtStepFused<u32>(a, b, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorRSqrtStepFused64: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[2])); FP::FPSR fs{}; dst_v = vec_binary<u64>(arg_vec(op.args[0]), arg_vec(op.args[1]), [&](u64 a, u64 b) { return FP::FPRSqrtStepFused<u64>(a, b, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorRoundInt16: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[3])); const auto rm = static_cast<FP::RoundingMode>(arg_u8(op.args[1])); const bool ex = arg_u1(op.args[2]); FP::FPSR fs{}; dst_v = vec_unary<u16>(arg_vec(op.args[0]), [&](u16 a) { return static_cast<u16>(FP::FPRoundInt<u16>(a, fpcr, rm, ex, fs)); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorRoundInt32: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[3])); const auto rm = static_cast<FP::RoundingMode>(arg_u8(op.args[1])); const bool ex = arg_u1(op.args[2]); FP::FPSR fs{}; dst_v = vec_unary<u32>(arg_vec(op.args[0]), [&](u32 a) { return static_cast<u32>(FP::FPRoundInt<u32>(a, fpcr, rm, ex, fs)); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorRoundInt64: { const auto fpcr = block_fpcr(blk, arg_u1(op.args[3])); const auto rm = static_cast<FP::RoundingMode>(arg_u8(op.args[1])); const bool ex = arg_u1(op.args[2]); FP::FPSR fs{}; dst_v = vec_unary<u64>(arg_vec(op.args[0]), [&](u64 a) { return FP::FPRoundInt<u64>(a, fpcr, rm, ex, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorFromHalf32: {
                const auto rm = static_cast<FP::RoundingMode>(arg_u8(op.args[1]));
                const auto fpcr = block_fpcr(blk, arg_u1(op.args[2]));
                FP::FPSR fs{}; Vec128 out{};
                for (size_t i = 0; i < 4; ++i)
                    out.set_lane<u32>(i, FP::FPConvert<u32, u16>(arg_vec(op.args[0]).lane<u16>(i), fpcr, rm, fs));
                merge_fpsr(fs);
                dst_v = out;
                break;
            }
            case IR::Opcode::FPVectorToHalf32: {
                const auto rm = static_cast<FP::RoundingMode>(arg_u8(op.args[1]));
                const auto fpcr = block_fpcr(blk, arg_u1(op.args[2]));
                FP::FPSR fs{}; Vec128 out{};
                for (size_t i = 0; i < 4; ++i)
                    out.set_lane<u16>(i, FP::FPConvert<u16, u32>(arg_vec(op.args[0]).lane<u32>(i), fpcr, rm, fs));
                merge_fpsr(fs);
                dst_v = out;
                break;
            }
            case IR::Opcode::FPVectorFromSignedFixed32:   { const u8 fb = arg_u8(op.args[1]); const auto rm = static_cast<FP::RoundingMode>(arg_u8(op.args[2])); const auto fpcr = block_fpcr(blk, arg_u1(op.args[3])); FP::FPSR fs{}; dst_v = vec_unary<u32>(arg_vec(op.args[0]), [&](u32 a) { return fp_fixed_to_fp<float, s32>(static_cast<s32>(a), fb, rm, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorFromUnsignedFixed32: { const u8 fb = arg_u8(op.args[1]); const auto rm = static_cast<FP::RoundingMode>(arg_u8(op.args[2])); const auto fpcr = block_fpcr(blk, arg_u1(op.args[3])); FP::FPSR fs{}; dst_v = vec_unary<u32>(arg_vec(op.args[0]), [&](u32 a) { return fp_fixed_to_fp<float, u32>(a, fb, rm, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorFromSignedFixed64:   { const u8 fb = arg_u8(op.args[1]); const auto rm = static_cast<FP::RoundingMode>(arg_u8(op.args[2])); const auto fpcr = block_fpcr(blk, arg_u1(op.args[3])); FP::FPSR fs{}; dst_v = vec_unary<u64>(arg_vec(op.args[0]), [&](u64 a) { return fp_fixed_to_fp<double, s64>(static_cast<s64>(a), fb, rm, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorFromUnsignedFixed64: { const u8 fb = arg_u8(op.args[1]); const auto rm = static_cast<FP::RoundingMode>(arg_u8(op.args[2])); const auto fpcr = block_fpcr(blk, arg_u1(op.args[3])); FP::FPSR fs{}; dst_v = vec_unary<u64>(arg_vec(op.args[0]), [&](u64 a) { return fp_fixed_to_fp<double, u64>(a, fb, rm, fpcr, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorToSignedFixed16:   { const u8 fb = arg_u8(op.args[1]); const auto rm = static_cast<FP::RoundingMode>(arg_u8(op.args[2])); const auto fpcr = block_fpcr(blk, arg_u1(op.args[3])); FP::FPSR fs{}; dst_v = vec_unary<u16>(arg_vec(op.args[0]), [&](u16 a) { return static_cast<u16>(FP::FPToFixed<u16>(16, a, fb, false, fpcr, rm, fs)); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorToSignedFixed32:   { const u8 fb = arg_u8(op.args[1]); const auto rm = static_cast<FP::RoundingMode>(arg_u8(op.args[2])); const auto fpcr = block_fpcr(blk, arg_u1(op.args[3])); FP::FPSR fs{}; dst_v = vec_unary<u32>(arg_vec(op.args[0]), [&](u32 a) { return static_cast<u32>(FP::FPToFixed<u32>(32, a, fb, false, fpcr, rm, fs)); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorToSignedFixed64:   { const u8 fb = arg_u8(op.args[1]); const auto rm = static_cast<FP::RoundingMode>(arg_u8(op.args[2])); const auto fpcr = block_fpcr(blk, arg_u1(op.args[3])); FP::FPSR fs{}; dst_v = vec_unary<u64>(arg_vec(op.args[0]), [&](u64 a) { return FP::FPToFixed<u64>(64, a, fb, false, fpcr, rm, fs); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorToUnsignedFixed16: { const u8 fb = arg_u8(op.args[1]); const auto rm = static_cast<FP::RoundingMode>(arg_u8(op.args[2])); const auto fpcr = block_fpcr(blk, arg_u1(op.args[3])); FP::FPSR fs{}; dst_v = vec_unary<u16>(arg_vec(op.args[0]), [&](u16 a) { return static_cast<u16>(FP::FPToFixed<u16>(16, a, fb, true, fpcr, rm, fs)); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorToUnsignedFixed32: { const u8 fb = arg_u8(op.args[1]); const auto rm = static_cast<FP::RoundingMode>(arg_u8(op.args[2])); const auto fpcr = block_fpcr(blk, arg_u1(op.args[3])); FP::FPSR fs{}; dst_v = vec_unary<u32>(arg_vec(op.args[0]), [&](u32 a) { return static_cast<u32>(FP::FPToFixed<u32>(32, a, fb, true, fpcr, rm, fs)); }); merge_fpsr(fs); break; }
            case IR::Opcode::FPVectorToUnsignedFixed64: { const u8 fb = arg_u8(op.args[1]); const auto rm = static_cast<FP::RoundingMode>(arg_u8(op.args[2])); const auto fpcr = block_fpcr(blk, arg_u1(op.args[3])); FP::FPSR fs{}; dst_v = vec_unary<u64>(arg_vec(op.args[0]), [&](u64 a) { return FP::FPToFixed<u64>(64, a, fb, true, fpcr, rm, fs); }); merge_fpsr(fs); break; }

            // -------- A32 Memory & Exclusives --------
            case IR::Opcode::A32ClearExclusive:
                state.exclusive_state = 0;
                shared_interp_monitor().ClearProcessor(monitor_core_id);
                break;
            case IR::Opcode::A32ReadMemory8:  dst_s = mem_read<u8>(arg_u32(op.args[1])); break;
            case IR::Opcode::A32ReadMemory16: dst_s = mem_read<u16>(arg_u32(op.args[1])); break;
            case IR::Opcode::A32ReadMemory32: dst_s = mem_read<u32>(arg_u32(op.args[1])); break;
            case IR::Opcode::A32ReadMemory64: dst_s = mem_read<u64>(arg_u32(op.args[1])); break;
            case IR::Opcode::A32ExclusiveReadMemory8:  dst_s = mem_read_excl<u8>(arg_u32(op.args[1])); break;
            case IR::Opcode::A32ExclusiveReadMemory16: dst_s = mem_read_excl<u16>(arg_u32(op.args[1])); break;
            case IR::Opcode::A32ExclusiveReadMemory32: dst_s = mem_read_excl<u32>(arg_u32(op.args[1])); break;
            case IR::Opcode::A32ExclusiveReadMemory64: dst_s = mem_read_excl<u64>(arg_u32(op.args[1])); break;
            case IR::Opcode::A32WriteMemory8:  mem_write<u8>(arg_u32(op.args[1]), arg_u8(op.args[2])); break;
            case IR::Opcode::A32WriteMemory16: mem_write<u16>(arg_u32(op.args[1]), arg_u16(op.args[2])); break;
            case IR::Opcode::A32WriteMemory32: mem_write<u32>(arg_u32(op.args[1]), arg_u32(op.args[2])); break;
            case IR::Opcode::A32WriteMemory64: mem_write<u64>(arg_u32(op.args[1]), arg_u64(op.args[2])); break;
            case IR::Opcode::A32ExclusiveWriteMemory8:  dst_s = do_excl_write<u8>(arg_u32(op.args[1]), arg_u8(op.args[2])); break;
            case IR::Opcode::A32ExclusiveWriteMemory16: dst_s = do_excl_write<u16>(arg_u32(op.args[1]), arg_u16(op.args[2])); break;
            case IR::Opcode::A32ExclusiveWriteMemory32: dst_s = do_excl_write<u32>(arg_u32(op.args[1]), arg_u32(op.args[2])); break;
            case IR::Opcode::A32ExclusiveWriteMemory64: dst_s = do_excl_write<u64>(arg_u32(op.args[1]), arg_u64(op.args[2])); break;

            // -------- Coprocessors (CP15 + ignored unknown) --------
            case IR::Opcode::A32CoprocSendOneWord: {
                const auto &ci = op.args[0].coproc;
                if (ci[0] == 15) {
                    if (u32 *reg = cp15.resolve_word(ci[1] != 0, ci[2], static_cast<A32::CoprocReg>(ci[3]), static_cast<A32::CoprocReg>(ci[4]), ci[5]))
                        *reg = arg_u32(op.args[1]);
                }
                break;
            }
            case IR::Opcode::A32CoprocGetOneWord: {
                const auto &ci = op.args[0].coproc;
                u32 val = 0;
                if (ci[0] == 15) {
                    if (u32 *reg = cp15.resolve_word(ci[1] != 0, ci[2], static_cast<A32::CoprocReg>(ci[3]), static_cast<A32::CoprocReg>(ci[4]), ci[5]))
                        val = *reg;
                }
                dst_s = val;
                break;
            }
            case IR::Opcode::A32CoprocGetTwoWords:
                dst_s = 0;
                break;
            case IR::Opcode::A32CoprocInternalOperation:
            case IR::Opcode::A32CoprocSendTwoWords:
            case IR::Opcode::A32CoprocLoadWords:
            case IR::Opcode::A32CoprocStoreWords:
                break;

            default: {
                static std::atomic<int> logged{0};
                if (logged.fetch_add(1, std::memory_order_relaxed) < 16) {
                    LOG_WARN("[Interpreter] Unhandled IR opcode {} at pc=0x{:08X}",
                             static_cast<int>(op.op), state.regs[15]);
                }
                break;
            }
            }
    }

    // Direct-threaded hot interpreter loop + block chaining + 16-entry circular RSB.
    // Calling with blk == nullptr returns the static computed-goto dispatch table.
#if defined(__clang__)
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wgnu-label-as-value"
#endif
    const void *const *run_threaded_impl(const CompiledBlock *blk, bool single_step) {
#if HINOKI_THREADED_DISPATCH
        static const void *const kDispatch[] = {
            &&op_Terminal,
            &&op_Cold,
            &&op_GetReg,
            &&op_SetReg,
            &&op_SetRegImm,
            &&op_GetExt32,
            &&op_SetExt32,
            &&op_SetExt32Imm,
            &&op_GetExt64,
            &&op_SetExt64,
            &&op_GetVecD,
            &&op_GetVecQ,
            &&op_SetVecD,
            &&op_SetVecQ,
            &&op_GetCFlag,
            &&op_SetCpsrNZCV,
            &&op_SetCpsrNZ,
            &&op_SetCpsrNZ_32,
            &&op_SetCheckBit,
            &&op_BXWritePC,
            &&op_UpdateUpper,
            &&op_PushRSB,
            &&op_GetCarry,
            &&op_GetOverflow,
            &&op_GetNZ32,
            &&op_GetNZCVAddSub,
            &&op_Add32_RR,
            &&op_Add32_RI,
            &&op_Sub32_RR,
            &&op_Sub32_RI,
            &&op_Sub32_IR,
            &&op_Mul32_RR,
            &&op_Mul32_RI,
            &&op_And32_RR,
            &&op_And32_RI,
            &&op_AndNot32_RR,
            &&op_AndNot32_RI,
            &&op_Or32_RR,
            &&op_Or32_RI,
            &&op_Eor32_RR,
            &&op_Eor32_RI,
            &&op_Not32_R,
            &&op_Add64_RR,
            &&op_Sub64_RR,
            &&op_Mul64_RR,
            &&op_Add32_Flags_RR,
            &&op_Add32_Flags_RI,
            &&op_Sub32_Flags_RR,
            &&op_Sub32_Flags_RI,
            &&op_Add32_SetNZCV_RR,
            &&op_Add32_SetNZCV_RI,
            &&op_Sub32_SetNZCV_RR,
            &&op_Sub32_SetNZCV_RI,
            &&op_Sub32_SetNZCV_IR,
            &&op_And32_SetNZ_RR,
            &&op_And32_SetNZ_RI,
            &&op_Lsl32_RI,
            &&op_Lsr32_RI,
            &&op_Asr32_RI,
            &&op_Ror32_RI,
            &&op_Lsl32_RR,
            &&op_Lsr32_RR,
            &&op_Asr32_RR,
            &&op_ZeroExtB32,
            &&op_ZeroExtH32,
            &&op_SignExtB32,
            &&op_SignExtH32,
            &&op_SignExtW64,
            &&op_ZeroExtW64,
            &&op_Pack2x32To64,
            &&op_Lsw,
            &&op_Msw,
            &&op_IsZero32,
            &&op_Clz32,
            &&op_CondSel32_RR,
            &&op_Load8_Off,
            &&op_Load16_Off,
            &&op_Load32_Off,
            &&op_Load64_Off,
            &&op_Store8_Off,
            &&op_Store16_Off,
            &&op_Store32_Off,
            &&op_Store64_Off,
            &&op_Store32_Imm,
            &&op_FPAdd32,
            &&op_FPSub32,
            &&op_FPMul32,
            &&op_FPMulAdd32,
            &&op_FPAbs32,
            &&op_FPNeg32,
            &&op_VecZero,
            &&op_VecZeroUpper,
            &&op_VecAdd8,
            &&op_VecAdd16,
            &&op_VecAdd32,
            &&op_VecSub8,
            &&op_VecSub16,
            &&op_VecSub32,
            &&op_VecMul16,
            &&op_VecMul32,
            &&op_VecAnd,
            &&op_VecOr,
            &&op_VecEor,
            &&op_VecAndNot,
            &&op_VecFPAdd32,
            &&op_VecFPSub32,
            &&op_VecFPMul32,
        };
        static_assert(std::size(kDispatch) == static_cast<size_t>(FastKind::Count),
                      "kDispatch table must match FastKind enum");
        if (!blk) [[unlikely]]
            return kDispatch;
#else
        if (!blk) [[unlikely]]
            return nullptr;
#endif

        // Pin invariant memory translation & slot pointers in host registers across blocks.
        const MemState &mem = *parent->mem;
        const u32 host_page_size = mem.host_page_size;
        const bool use_page_table = mem.use_page_table;
        uint8_t *const *const page_table = use_page_table ? &mem.page_table[0] : nullptr;
        uint8_t *const mem_base = mem.memory.get();
        const u32 *const alloc_words = mem.allocator.words.data();
        const u32 alloc_words_size = static_cast<u32>(mem.allocator.words.size());

        u64 *s = s_slots.data();
        u32 *f = f_slots.data();
        Vec128 *v = v_slots.data();
        size_t slot_cap = s_slots.size();
        u32 *const regs = state.regs.data();
        u32 *const ext_regs = state.ext_regs.data();

        auto fast_host_ptr = [&](u32 addr) -> uint8_t * {
            if (addr < host_page_size) [[unlikely]]
                return nullptr;
            const u32 page_num = addr >> 12;
            const u32 word_idx = page_num >> 5;
            if (word_idx >= alloc_words_size) [[unlikely]]
                return nullptr;
            const u32 word = std::atomic_ref(const_cast<u32 &>(alloc_words[word_idx])).load(std::memory_order_relaxed);
            if ((word & (0x80000000u >> (page_num & 31u))) != 0) [[unlikely]]
                return nullptr;
            return use_page_table ? (page_table[page_num] + addr) : (mem_base + addr);
        };

        auto probe_or_compile = [&](u64 loc) -> const CompiledBlock * {
            const size_t l1_idx = (static_cast<size_t>(loc >> 1) ^ static_cast<size_t>(loc >> 13)) & L1_MASK;
            const L1Entry &e = l1_cache[l1_idx];
            if (e.blk && e.key == loc) [[likely]]
                return e.blk;
            return get_or_compile(loc);
        };

        const FastOp *ip = nullptr;

    enter_block:
        if (blk->entry_cond != IR::Cond::AL && !eval_cond(blk->entry_cond, state.cpsr_nzcv)) {
            if (!blk->has_cond_failed)
                return nullptr;
            if (blk->cond_failed_upper_changed)
                state.upper_location_descriptor = blk->cond_failed_upper;
            regs[15] = blk->cond_failed_pc;
            if (single_step) [[unlikely]]
                return nullptr;
            const u64 next_loc = blk->cond_failed_location;
            const u32 hf = halt_flags.load(std::memory_order_relaxed);
            if (hf != 0) [[unlikely]] {
                std::atomic_thread_fence(std::memory_order_acquire);
                if (hf & (HALT_EXTERNAL | HALT_INTERNAL))
                    return nullptr;
                perform_pending_invalidations();
                blk = get_or_compile(next_loc);
                goto enter_block;
            }
            if (blk->cond_failed_epoch == cache_epoch && blk->cond_failed_linked) [[likely]] {
                blk = blk->cond_failed_linked;
                goto enter_block;
            }
            const u32 ep_before = cache_epoch;
            const CompiledBlock *next_blk = probe_or_compile(next_loc);
            if (cache_epoch == ep_before) {
                blk->cond_failed_linked = next_blk;
                blk->cond_failed_epoch = ep_before;
            }
            blk = next_blk;
            goto enter_block;
        }

        if (blk->num_slots > slot_cap) [[unlikely]] {
            const size_t new_cap = static_cast<size_t>(blk->num_slots) + 128u;
            s_slots.resize(new_cap, 0);
            f_slots.resize(new_cap, 0);
            v_slots.resize(new_cap, Vec128::zero());
            s = s_slots.data();
            f = f_slots.data();
            v = v_slots.data();
            slot_cap = new_cap;
        }

        ip = blk->fast_ops.data();

#if HINOKI_THREADED_DISPATCH
#define HINOKI_OP(name) op_##name
#define HINOKI_NEXT() goto *((++ip)->handler)
        goto *(ip->handler);
#else
#define HINOKI_OP(name) case FastKind::name
#define HINOKI_NEXT() do { ++ip; continue; } while (0)
        for (;;) {
            switch (static_cast<FastKind>(ip->kind_pad)) {
#endif

        HINOKI_OP(Cold):
            execute_cold_op(*blk, blk->cold_ops[ip->imm]);
            HINOKI_NEXT();

        // -------- Context & Registers --------
        HINOKI_OP(GetReg):
            s[ip->dst] = regs[ip->a];
            HINOKI_NEXT();
        HINOKI_OP(SetReg):
            regs[ip->dst] = static_cast<u32>(s[ip->a]);
            HINOKI_NEXT();
        HINOKI_OP(SetRegImm):
            regs[ip->dst] = ip->imm;
            HINOKI_NEXT();
        HINOKI_OP(GetExt32):
            s[ip->dst] = ext_regs[ip->a];
            HINOKI_NEXT();
        HINOKI_OP(SetExt32):
            ext_regs[ip->dst] = static_cast<u32>(s[ip->a]);
            HINOKI_NEXT();
        HINOKI_OP(SetExt32Imm):
            ext_regs[ip->dst] = ip->imm;
            HINOKI_NEXT();
        HINOKI_OP(GetExt64): {
            u64 val = 0;
            std::memcpy(&val, &ext_regs[ip->a], 8);
            s[ip->dst] = val;
            HINOKI_NEXT();
        }
        HINOKI_OP(SetExt64): {
            const u64 val = s[ip->a];
            std::memcpy(&ext_regs[ip->dst], &val, 8);
            HINOKI_NEXT();
        }
        HINOKI_OP(GetVecD): {
            u64 lo = 0;
            std::memcpy(&lo, &ext_regs[ip->a], 8);
            v[ip->dst] = Vec128::from_u64(lo, 0);
            HINOKI_NEXT();
        }
        HINOKI_OP(GetVecQ):
            std::memcpy(&v[ip->dst], &ext_regs[ip->a], 16);
            HINOKI_NEXT();
        HINOKI_OP(SetVecD):
            std::memcpy(&ext_regs[ip->dst], &v[ip->a].lo, 8);
            HINOKI_NEXT();
        HINOKI_OP(SetVecQ):
            std::memcpy(&ext_regs[ip->dst], &v[ip->a], 16);
            HINOKI_NEXT();
        HINOKI_OP(GetCFlag):
            s[ip->dst] = (state.cpsr_nzcv >> 29) & 1u;
            HINOKI_NEXT();
        HINOKI_OP(SetCpsrNZCV):
            state.cpsr_nzcv = static_cast<u32>(s[ip->a]) & 0xF0000000u;
            HINOKI_NEXT();
        HINOKI_OP(SetCpsrNZ):
            state.cpsr_nzcv = (state.cpsr_nzcv & 0x30000000u) | (static_cast<u32>(s[ip->a]) & 0xC0000000u);
            HINOKI_NEXT();
        HINOKI_OP(SetCpsrNZ_32):
            state.cpsr_nzcv = (state.cpsr_nzcv & 0x30000000u) | nz_flags32(static_cast<u32>(s[ip->a]));
            HINOKI_NEXT();
        HINOKI_OP(SetCheckBit):
            check_bit = (s[ip->a] & 1ull) != 0;
            HINOKI_NEXT();
        HINOKI_OP(BXWritePC): {
            const u32 new_pc = static_cast<u32>(s[ip->a]);
            const bool thumb = (new_pc & 1u) != 0;
            regs[15] = new_pc & (thumb ? 0xFFFFFFFEu : 0xFFFFFFFCu);
            state.upper_location_descriptor = blk->bx_upper_without_t | (thumb ? 1u : 0u);
            HINOKI_NEXT();
        }
        HINOKI_OP(UpdateUpper):
            state.upper_location_descriptor = blk->end_upper;
            HINOKI_NEXT();
        HINOKI_OP(PushRSB): {
            const RsbTarget &rt = blk->rsb_targets[ip->imm];
            rsb_ptr = (rsb_ptr + 1u) & RSB_MASK;
            rsb_loc[rsb_ptr] = rt.loc;
            rsb_blk[rsb_ptr] = (rt.linked_epoch == cache_epoch) ? rt.linked : nullptr;
            rsb_src[rsb_ptr] = &rt;
            rsb_epoch[rsb_ptr] = cache_epoch;
            HINOKI_NEXT();
        }

        // -------- Pseudo-ops --------
        HINOKI_OP(GetCarry):
            s[ip->dst] = (f[ip->a] >> 1) & 1u;
            HINOKI_NEXT();
        HINOKI_OP(GetOverflow):
            s[ip->dst] = f[ip->a] & 1u;
            HINOKI_NEXT();
        HINOKI_OP(GetNZ32):
            s[ip->dst] = nz_flags32(static_cast<u32>(s[ip->a]));
            HINOKI_NEXT();
        HINOKI_OP(GetNZCVAddSub):
            s[ip->dst] = f[ip->a] & 0xF0000000u;
            HINOKI_NEXT();

        // -------- Flag-free 32-bit & 64-bit ALU --------
        HINOKI_OP(Add32_RR):
            s[ip->dst] = static_cast<u32>(s[ip->a]) + static_cast<u32>(s[ip->b]);
            HINOKI_NEXT();
        HINOKI_OP(Add32_RI):
            s[ip->dst] = static_cast<u32>(s[ip->a]) + ip->imm;
            HINOKI_NEXT();
        HINOKI_OP(Sub32_RR):
            s[ip->dst] = static_cast<u32>(s[ip->a]) - static_cast<u32>(s[ip->b]);
            HINOKI_NEXT();
        HINOKI_OP(Sub32_RI):
            s[ip->dst] = static_cast<u32>(s[ip->a]) - ip->imm;
            HINOKI_NEXT();
        HINOKI_OP(Sub32_IR):
            s[ip->dst] = ip->imm - static_cast<u32>(s[ip->a]);
            HINOKI_NEXT();
        HINOKI_OP(Mul32_RR):
            s[ip->dst] = static_cast<u32>(s[ip->a]) * static_cast<u32>(s[ip->b]);
            HINOKI_NEXT();
        HINOKI_OP(Mul32_RI):
            s[ip->dst] = static_cast<u32>(s[ip->a]) * ip->imm;
            HINOKI_NEXT();
        HINOKI_OP(And32_RR):
            s[ip->dst] = static_cast<u32>(s[ip->a]) & static_cast<u32>(s[ip->b]);
            HINOKI_NEXT();
        HINOKI_OP(And32_RI):
            s[ip->dst] = static_cast<u32>(s[ip->a]) & ip->imm;
            HINOKI_NEXT();
        HINOKI_OP(AndNot32_RR):
            s[ip->dst] = static_cast<u32>(s[ip->a]) & ~static_cast<u32>(s[ip->b]);
            HINOKI_NEXT();
        HINOKI_OP(AndNot32_RI):
            s[ip->dst] = static_cast<u32>(s[ip->a]) & ~ip->imm;
            HINOKI_NEXT();
        HINOKI_OP(Or32_RR):
            s[ip->dst] = static_cast<u32>(s[ip->a]) | static_cast<u32>(s[ip->b]);
            HINOKI_NEXT();
        HINOKI_OP(Or32_RI):
            s[ip->dst] = static_cast<u32>(s[ip->a]) | ip->imm;
            HINOKI_NEXT();
        HINOKI_OP(Eor32_RR):
            s[ip->dst] = static_cast<u32>(s[ip->a]) ^ static_cast<u32>(s[ip->b]);
            HINOKI_NEXT();
        HINOKI_OP(Eor32_RI):
            s[ip->dst] = static_cast<u32>(s[ip->a]) ^ ip->imm;
            HINOKI_NEXT();
        HINOKI_OP(Not32_R):
            s[ip->dst] = ~static_cast<u32>(s[ip->a]);
            HINOKI_NEXT();
        HINOKI_OP(Add64_RR):
            s[ip->dst] = s[ip->a] + s[ip->b];
            HINOKI_NEXT();
        HINOKI_OP(Sub64_RR):
            s[ip->dst] = s[ip->a] - s[ip->b];
            HINOKI_NEXT();
        HINOKI_OP(Mul64_RR):
            s[ip->dst] = s[ip->a] * s[ip->b];
            HINOKI_NEXT();

        // -------- Flag-producing & Fused CPSR ALU --------
        HINOKI_OP(Add32_Flags_RR):
            s[ip->dst] = add32_flags(static_cast<u32>(s[ip->a]), static_cast<u32>(s[ip->b]), false, f[ip->dst]);
            HINOKI_NEXT();
        HINOKI_OP(Add32_Flags_RI):
            s[ip->dst] = add32_flags(static_cast<u32>(s[ip->a]), ip->imm, false, f[ip->dst]);
            HINOKI_NEXT();
        HINOKI_OP(Sub32_Flags_RR):
            s[ip->dst] = sub32_flags(static_cast<u32>(s[ip->a]), static_cast<u32>(s[ip->b]), true, f[ip->dst]);
            HINOKI_NEXT();
        HINOKI_OP(Sub32_Flags_RI):
            s[ip->dst] = sub32_flags(static_cast<u32>(s[ip->a]), ip->imm, true, f[ip->dst]);
            HINOKI_NEXT();
        HINOKI_OP(Add32_SetNZCV_RR): {
            u32 fl = 0;
            s[ip->dst] = add32_flags(static_cast<u32>(s[ip->a]), static_cast<u32>(s[ip->b]), false, fl);
            f[ip->dst] = fl;
            state.cpsr_nzcv = fl & 0xF0000000u;
            HINOKI_NEXT();
        }
        HINOKI_OP(Add32_SetNZCV_RI): {
            u32 fl = 0;
            s[ip->dst] = add32_flags(static_cast<u32>(s[ip->a]), ip->imm, false, fl);
            f[ip->dst] = fl;
            state.cpsr_nzcv = fl & 0xF0000000u;
            HINOKI_NEXT();
        }
        HINOKI_OP(Sub32_SetNZCV_RR): {
            u32 fl = 0;
            s[ip->dst] = sub32_flags(static_cast<u32>(s[ip->a]), static_cast<u32>(s[ip->b]), true, fl);
            f[ip->dst] = fl;
            state.cpsr_nzcv = fl & 0xF0000000u;
            HINOKI_NEXT();
        }
        HINOKI_OP(Sub32_SetNZCV_RI): {
            u32 fl = 0;
            s[ip->dst] = sub32_flags(static_cast<u32>(s[ip->a]), ip->imm, true, fl);
            f[ip->dst] = fl;
            state.cpsr_nzcv = fl & 0xF0000000u;
            HINOKI_NEXT();
        }
        HINOKI_OP(Sub32_SetNZCV_IR): {
            u32 fl = 0;
            s[ip->dst] = sub32_flags(ip->imm, static_cast<u32>(s[ip->a]), true, fl);
            f[ip->dst] = fl;
            state.cpsr_nzcv = fl & 0xF0000000u;
            HINOKI_NEXT();
        }
        HINOKI_OP(And32_SetNZ_RR): {
            const u32 r = static_cast<u32>(s[ip->a]) & static_cast<u32>(s[ip->b]);
            s[ip->dst] = r;
            state.cpsr_nzcv = (state.cpsr_nzcv & 0x30000000u) | nz_flags32(r);
            HINOKI_NEXT();
        }
        HINOKI_OP(And32_SetNZ_RI): {
            const u32 r = static_cast<u32>(s[ip->a]) & ip->imm;
            s[ip->dst] = r;
            state.cpsr_nzcv = (state.cpsr_nzcv & 0x30000000u) | nz_flags32(r);
            HINOKI_NEXT();
        }

        // -------- Flag-free Shifts --------
        HINOKI_OP(Lsl32_RI):
            s[ip->dst] = static_cast<u32>(s[ip->a]) << ip->imm;
            HINOKI_NEXT();
        HINOKI_OP(Lsr32_RI):
            s[ip->dst] = static_cast<u32>(s[ip->a]) >> ip->imm;
            HINOKI_NEXT();
        HINOKI_OP(Asr32_RI):
            s[ip->dst] = static_cast<u32>(static_cast<s32>(s[ip->a]) >> ip->imm);
            HINOKI_NEXT();
        HINOKI_OP(Ror32_RI):
            s[ip->dst] = std::rotr(static_cast<u32>(s[ip->a]), static_cast<int>(ip->imm));
            HINOKI_NEXT();
        HINOKI_OP(Lsl32_RR): {
            const u8 sh = static_cast<u8>(s[ip->b]);
            s[ip->dst] = (sh < 32u) ? (static_cast<u32>(s[ip->a]) << sh) : 0u;
            HINOKI_NEXT();
        }
        HINOKI_OP(Lsr32_RR): {
            const u8 sh = static_cast<u8>(s[ip->b]);
            s[ip->dst] = (sh < 32u) ? (static_cast<u32>(s[ip->a]) >> sh) : 0u;
            HINOKI_NEXT();
        }
        HINOKI_OP(Asr32_RR): {
            const u8 sh = static_cast<u8>(s[ip->b]);
            s[ip->dst] = static_cast<u32>(static_cast<s32>(s[ip->a]) >> (sh < 32u ? sh : 31u));
            HINOKI_NEXT();
        }

        // -------- Extends, Pack, Bit, CondSel --------
        HINOKI_OP(ZeroExtB32):
            s[ip->dst] = static_cast<u8>(s[ip->a]);
            HINOKI_NEXT();
        HINOKI_OP(ZeroExtH32):
            s[ip->dst] = static_cast<u16>(s[ip->a]);
            HINOKI_NEXT();
        HINOKI_OP(SignExtB32):
            s[ip->dst] = static_cast<u32>(static_cast<s32>(static_cast<s8>(s[ip->a])));
            HINOKI_NEXT();
        HINOKI_OP(SignExtH32):
            s[ip->dst] = static_cast<u32>(static_cast<s32>(static_cast<s16>(s[ip->a])));
            HINOKI_NEXT();
        HINOKI_OP(SignExtW64):
            s[ip->dst] = static_cast<u64>(static_cast<s64>(static_cast<s32>(s[ip->a])));
            HINOKI_NEXT();
        HINOKI_OP(ZeroExtW64):
            s[ip->dst] = static_cast<u32>(s[ip->a]);
            HINOKI_NEXT();
        HINOKI_OP(Pack2x32To64):
            s[ip->dst] = static_cast<u64>(static_cast<u32>(s[ip->a])) | (static_cast<u64>(static_cast<u32>(s[ip->b])) << 32);
            HINOKI_NEXT();
        HINOKI_OP(Lsw):
            s[ip->dst] = static_cast<u32>(s[ip->a]);
            HINOKI_NEXT();
        HINOKI_OP(Msw):
            s[ip->dst] = static_cast<u32>(s[ip->a] >> 32);
            HINOKI_NEXT();
        HINOKI_OP(IsZero32):
            s[ip->dst] = (static_cast<u32>(s[ip->a]) == 0) ? 1ull : 0ull;
            HINOKI_NEXT();
        HINOKI_OP(Clz32):
            s[ip->dst] = static_cast<u32>(std::countl_zero(static_cast<u32>(s[ip->a])));
            HINOKI_NEXT();
        HINOKI_OP(CondSel32_RR):
            s[ip->dst] = eval_cond(static_cast<IR::Cond>(ip->c), state.cpsr_nzcv)
                             ? static_cast<u32>(s[ip->a])
                             : static_cast<u32>(s[ip->b]);
            HINOKI_NEXT();

        // -------- Memory Loads & Stores (register-cached translation + fused [base + imm]) --------
        HINOKI_OP(Load8_Off): {
            const u32 addr = static_cast<u32>(s[ip->a]) + ip->imm;
            uint8_t *p = fast_host_ptr(addr);
            if (!p) [[unlikely]] { invalid_access("read", addr); s[ip->dst] = 0; HINOKI_NEXT(); }
            u8 val = 0;
            std::memcpy(&val, p, 1);
            s[ip->dst] = val;
            HINOKI_NEXT();
        }
        HINOKI_OP(Load16_Off): {
            const u32 addr = static_cast<u32>(s[ip->a]) + ip->imm;
            uint8_t *p = fast_host_ptr(addr);
            if (!p) [[unlikely]] { invalid_access("read", addr); s[ip->dst] = 0; HINOKI_NEXT(); }
            u16 val = 0;
            std::memcpy(&val, p, 2);
            s[ip->dst] = val;
            HINOKI_NEXT();
        }
        HINOKI_OP(Load32_Off): {
            const u32 addr = static_cast<u32>(s[ip->a]) + ip->imm;
            uint8_t *p = fast_host_ptr(addr);
            if (!p) [[unlikely]] { invalid_access("read", addr); s[ip->dst] = 0; HINOKI_NEXT(); }
            u32 val = 0;
            std::memcpy(&val, p, 4);
            s[ip->dst] = val;
            HINOKI_NEXT();
        }
        HINOKI_OP(Load64_Off): {
            const u32 addr = static_cast<u32>(s[ip->a]) + ip->imm;
            uint8_t *p = fast_host_ptr(addr);
            if (!p) [[unlikely]] { invalid_access("read", addr); s[ip->dst] = 0; HINOKI_NEXT(); }
            u64 val = 0;
            std::memcpy(&val, p, 8);
            s[ip->dst] = val;
            HINOKI_NEXT();
        }
        HINOKI_OP(Store8_Off): {
            const u32 addr = static_cast<u32>(s[ip->a]) + ip->imm;
            uint8_t *p = fast_host_ptr(addr);
            if (!p) [[unlikely]] { invalid_access("write", addr); HINOKI_NEXT(); }
            const u8 val = static_cast<u8>(s[ip->dst]);
            std::memcpy(p, &val, 1);
            HINOKI_NEXT();
        }
        HINOKI_OP(Store16_Off): {
            const u32 addr = static_cast<u32>(s[ip->a]) + ip->imm;
            uint8_t *p = fast_host_ptr(addr);
            if (!p) [[unlikely]] { invalid_access("write", addr); HINOKI_NEXT(); }
            const u16 val = static_cast<u16>(s[ip->dst]);
            std::memcpy(p, &val, 2);
            HINOKI_NEXT();
        }
        HINOKI_OP(Store32_Off): {
            const u32 addr = static_cast<u32>(s[ip->a]) + ip->imm;
            uint8_t *p = fast_host_ptr(addr);
            if (!p) [[unlikely]] { invalid_access("write", addr); HINOKI_NEXT(); }
            const u32 val = static_cast<u32>(s[ip->dst]);
            std::memcpy(p, &val, 4);
            HINOKI_NEXT();
        }
        HINOKI_OP(Store64_Off): {
            const u32 addr = static_cast<u32>(s[ip->a]) + ip->imm;
            uint8_t *p = fast_host_ptr(addr);
            if (!p) [[unlikely]] { invalid_access("write", addr); HINOKI_NEXT(); }
            const u64 val = s[ip->dst];
            std::memcpy(p, &val, 8);
            HINOKI_NEXT();
        }
        HINOKI_OP(Store32_Imm): {
            const u32 addr = static_cast<u32>(s[ip->a]);
            uint8_t *p = fast_host_ptr(addr);
            if (!p) [[unlikely]] { invalid_access("write", addr); HINOKI_NEXT(); }
            const u32 val = ip->imm;
            std::memcpy(p, &val, 4);
            HINOKI_NEXT();
        }

        // -------- Hot Scalar VFP32 --------
        HINOKI_OP(FPAdd32): {
            FP::FPSR fs{};
            s[ip->dst] = fp_binop<float, false>(static_cast<u32>(s[ip->a]), static_cast<u32>(s[ip->b]), blk->fpcr, fs, [](float x, float y) { return x + y; });
            if (fs.Value()) [[unlikely]] merge_fpsr(fs);
            HINOKI_NEXT();
        }
        HINOKI_OP(FPSub32): {
            FP::FPSR fs{};
            s[ip->dst] = fp_binop<float, false>(static_cast<u32>(s[ip->a]), static_cast<u32>(s[ip->b]), blk->fpcr, fs, [](float x, float y) { return x - y; });
            if (fs.Value()) [[unlikely]] merge_fpsr(fs);
            HINOKI_NEXT();
        }
        HINOKI_OP(FPMul32): {
            FP::FPSR fs{};
            s[ip->dst] = fp_binop<float, true>(static_cast<u32>(s[ip->a]), static_cast<u32>(s[ip->b]), blk->fpcr, fs, [](float x, float y) { return x * y; });
            if (fs.Value()) [[unlikely]] merge_fpsr(fs);
            HINOKI_NEXT();
        }
        HINOKI_OP(FPMulAdd32): {
            FP::FPSR fs{};
            s[ip->dst] = fp_fma_fast<float, false>(static_cast<u32>(s[ip->a]), static_cast<u32>(s[ip->b]), static_cast<u32>(s[ip->c]), blk->fpcr, fs);
            if (fs.Value()) [[unlikely]] merge_fpsr(fs);
            HINOKI_NEXT();
        }
        HINOKI_OP(FPAbs32):
            s[ip->dst] = static_cast<u32>(s[ip->a]) & 0x7FFFFFFFu;
            HINOKI_NEXT();
        HINOKI_OP(FPNeg32):
            s[ip->dst] = static_cast<u32>(s[ip->a]) ^ 0x80000000u;
            HINOKI_NEXT();

        // -------- Hot NEON 128-bit Vector --------
        HINOKI_OP(VecZero):
            v[ip->dst] = Vec128::zero();
            HINOKI_NEXT();
        HINOKI_OP(VecZeroUpper):
            v[ip->dst] = Vec128::from_u64(v[ip->a].lo, 0);
            HINOKI_NEXT();
#if defined(__aarch64__)
        HINOKI_OP(VecAdd8):   v[ip->dst] = neon::from(vaddq_u8(neon::as_u8(v[ip->a]), neon::as_u8(v[ip->b]))); HINOKI_NEXT();
        HINOKI_OP(VecAdd16):  v[ip->dst] = neon::from(vaddq_u16(neon::as_u16(v[ip->a]), neon::as_u16(v[ip->b]))); HINOKI_NEXT();
        HINOKI_OP(VecAdd32):  v[ip->dst] = neon::from(vaddq_u32(neon::as_u32(v[ip->a]), neon::as_u32(v[ip->b]))); HINOKI_NEXT();
        HINOKI_OP(VecSub8):   v[ip->dst] = neon::from(vsubq_u8(neon::as_u8(v[ip->a]), neon::as_u8(v[ip->b]))); HINOKI_NEXT();
        HINOKI_OP(VecSub16):  v[ip->dst] = neon::from(vsubq_u16(neon::as_u16(v[ip->a]), neon::as_u16(v[ip->b]))); HINOKI_NEXT();
        HINOKI_OP(VecSub32):  v[ip->dst] = neon::from(vsubq_u32(neon::as_u32(v[ip->a]), neon::as_u32(v[ip->b]))); HINOKI_NEXT();
        HINOKI_OP(VecMul16):  v[ip->dst] = neon::from(vmulq_u16(neon::as_u16(v[ip->a]), neon::as_u16(v[ip->b]))); HINOKI_NEXT();
        HINOKI_OP(VecMul32):  v[ip->dst] = neon::from(vmulq_u32(neon::as_u32(v[ip->a]), neon::as_u32(v[ip->b]))); HINOKI_NEXT();
        HINOKI_OP(VecAnd):    v[ip->dst] = neon::from(vandq_u64(neon::as_u64(v[ip->a]), neon::as_u64(v[ip->b]))); HINOKI_NEXT();
        HINOKI_OP(VecOr):     v[ip->dst] = neon::from(vorrq_u64(neon::as_u64(v[ip->a]), neon::as_u64(v[ip->b]))); HINOKI_NEXT();
        HINOKI_OP(VecEor):    v[ip->dst] = neon::from(veorq_u64(neon::as_u64(v[ip->a]), neon::as_u64(v[ip->b]))); HINOKI_NEXT();
        HINOKI_OP(VecAndNot): v[ip->dst] = neon::from(vbicq_u64(neon::as_u64(v[ip->a]), neon::as_u64(v[ip->b]))); HINOKI_NEXT();
        HINOKI_OP(VecFPAdd32): {
            const FP::FPCR fpcr = ip->c ? blk->fpcr : blk->asimd_fpcr;
            FP::FPSR fs{};
            v[ip->dst] = neon::fp32x4_binop<false>(v[ip->a], v[ip->b], fpcr, fs, [](float32x4_t x, float32x4_t y) { return vaddq_f32(x, y); }, [](float x, float y) { return x + y; });
            if (fs.Value()) [[unlikely]] merge_fpsr(fs);
            HINOKI_NEXT();
        }
        HINOKI_OP(VecFPSub32): {
            const FP::FPCR fpcr = ip->c ? blk->fpcr : blk->asimd_fpcr;
            FP::FPSR fs{};
            v[ip->dst] = neon::fp32x4_binop<false>(v[ip->a], v[ip->b], fpcr, fs, [](float32x4_t x, float32x4_t y) { return vsubq_f32(x, y); }, [](float x, float y) { return x - y; });
            if (fs.Value()) [[unlikely]] merge_fpsr(fs);
            HINOKI_NEXT();
        }
        HINOKI_OP(VecFPMul32): {
            const FP::FPCR fpcr = ip->c ? blk->fpcr : blk->asimd_fpcr;
            FP::FPSR fs{};
            v[ip->dst] = neon::fp32x4_binop<true>(v[ip->a], v[ip->b], fpcr, fs, [](float32x4_t x, float32x4_t y) { return vmulq_f32(x, y); }, [](float x, float y) { return x * y; });
            if (fs.Value()) [[unlikely]] merge_fpsr(fs);
            HINOKI_NEXT();
        }
#else
        HINOKI_OP(VecAdd8):   v[ip->dst] = vec_binary<u8>(v[ip->a], v[ip->b], [](u8 x, u8 y) { return static_cast<u8>(x + y); }); HINOKI_NEXT();
        HINOKI_OP(VecAdd16):  v[ip->dst] = vec_binary<u16>(v[ip->a], v[ip->b], [](u16 x, u16 y) { return static_cast<u16>(x + y); }); HINOKI_NEXT();
        HINOKI_OP(VecAdd32):  v[ip->dst] = vec_binary<u32>(v[ip->a], v[ip->b], [](u32 x, u32 y) { return x + y; }); HINOKI_NEXT();
        HINOKI_OP(VecSub8):   v[ip->dst] = vec_binary<u8>(v[ip->a], v[ip->b], [](u8 x, u8 y) { return static_cast<u8>(x - y); }); HINOKI_NEXT();
        HINOKI_OP(VecSub16):  v[ip->dst] = vec_binary<u16>(v[ip->a], v[ip->b], [](u16 x, u16 y) { return static_cast<u16>(x - y); }); HINOKI_NEXT();
        HINOKI_OP(VecSub32):  v[ip->dst] = vec_binary<u32>(v[ip->a], v[ip->b], [](u32 x, u32 y) { return x - y; }); HINOKI_NEXT();
        HINOKI_OP(VecMul16):  v[ip->dst] = vec_binary<u16>(v[ip->a], v[ip->b], [](u16 x, u16 y) { return static_cast<u16>(x * y); }); HINOKI_NEXT();
        HINOKI_OP(VecMul32):  v[ip->dst] = vec_binary<u32>(v[ip->a], v[ip->b], [](u32 x, u32 y) { return x * y; }); HINOKI_NEXT();
        HINOKI_OP(VecAnd):    v[ip->dst] = Vec128::from_u64(v[ip->a].lo & v[ip->b].lo, v[ip->a].hi & v[ip->b].hi); HINOKI_NEXT();
        HINOKI_OP(VecOr):     v[ip->dst] = Vec128::from_u64(v[ip->a].lo | v[ip->b].lo, v[ip->a].hi | v[ip->b].hi); HINOKI_NEXT();
        HINOKI_OP(VecEor):    v[ip->dst] = Vec128::from_u64(v[ip->a].lo ^ v[ip->b].lo, v[ip->a].hi ^ v[ip->b].hi); HINOKI_NEXT();
        HINOKI_OP(VecAndNot): v[ip->dst] = Vec128::from_u64(v[ip->a].lo & ~v[ip->b].lo, v[ip->a].hi & ~v[ip->b].hi); HINOKI_NEXT();
        HINOKI_OP(VecFPAdd32): {
            const FP::FPCR fpcr = ip->c ? blk->fpcr : blk->asimd_fpcr;
            FP::FPSR fs{};
            v[ip->dst] = vec_binary<u32>(v[ip->a], v[ip->b], [&](u32 a, u32 b) { return fp_binop<float, false>(a, b, fpcr, fs, [](float x, float y) { return x + y; }); });
            if (fs.Value()) [[unlikely]] merge_fpsr(fs);
            HINOKI_NEXT();
        }
        HINOKI_OP(VecFPSub32): {
            const FP::FPCR fpcr = ip->c ? blk->fpcr : blk->asimd_fpcr;
            FP::FPSR fs{};
            v[ip->dst] = vec_binary<u32>(v[ip->a], v[ip->b], [&](u32 a, u32 b) { return fp_binop<float, false>(a, b, fpcr, fs, [](float x, float y) { return x - y; }); });
            if (fs.Value()) [[unlikely]] merge_fpsr(fs);
            HINOKI_NEXT();
        }
        HINOKI_OP(VecFPMul32): {
            const FP::FPCR fpcr = ip->c ? blk->fpcr : blk->asimd_fpcr;
            FP::FPSR fs{};
            v[ip->dst] = vec_binary<u32>(v[ip->a], v[ip->b], [&](u32 a, u32 b) { return fp_binop<float, true>(a, b, fpcr, fs, [](float x, float y) { return x * y; }); });
            if (fs.Value()) [[unlikely]] merge_fpsr(fs);
            HINOKI_NEXT();
        }
#endif

        // -------- Block Terminal + Chaining + Relaxed Halt + RSB --------
        HINOKI_OP(Terminal): {
            u16 tidx = blk->root_term;
            for (;;) {
                const CompiledTerm &t = blk->terms[tidx];
                switch (t.kind) {
                case TermKind::If:
                    tidx = eval_cond(t.cond, state.cpsr_nzcv) ? t.then_idx : t.else_idx;
                    continue;
                case TermKind::CheckBit:
                    tidx = check_bit ? t.then_idx : t.else_idx;
                    continue;
                case TermKind::CheckHalt:
                    if ((halt_flags.load(std::memory_order_relaxed) & (HALT_EXTERNAL | HALT_INTERNAL)) != 0) [[unlikely]] {
                        std::atomic_thread_fence(std::memory_order_acquire);
                        return nullptr;
                    }
                    tidx = t.else_idx;
                    continue;
                case TermKind::LinkBlock:
                case TermKind::LinkBlockFast: {
                    if (t.upper_changed)
                        state.upper_location_descriptor = t.next_upper;
                    regs[15] = t.next_pc;
                    if (single_step) [[unlikely]]
                        return nullptr;
                    const u64 next_loc = t.next_location;
                    const u32 hf = halt_flags.load(std::memory_order_relaxed);
                    if (hf != 0) [[unlikely]] {
                        std::atomic_thread_fence(std::memory_order_acquire);
                        if (hf & (HALT_EXTERNAL | HALT_INTERNAL))
                            return nullptr;
                        perform_pending_invalidations();
                        blk = get_or_compile(next_loc);
                        goto enter_block;
                    }
                    if (t.linked_epoch == cache_epoch && t.linked) [[likely]] {
                        blk = t.linked;
                        goto enter_block;
                    }
                    const u32 ep_before = cache_epoch;
                    const CompiledBlock *next_blk = probe_or_compile(next_loc);
                    if (cache_epoch == ep_before) {
                        t.linked = next_blk;
                        t.linked_epoch = ep_before;
                    }
                    blk = next_blk;
                    goto enter_block;
                }
                case TermKind::PopRSBHint: {
                    if (single_step) [[unlikely]]
                        return nullptr;
                    const u64 next_loc = state.GetLocationDescriptor().Value();
                    const u32 hf = halt_flags.load(std::memory_order_relaxed);
                    if (hf != 0) [[unlikely]] {
                        std::atomic_thread_fence(std::memory_order_acquire);
                        if (hf & (HALT_EXTERNAL | HALT_INTERNAL))
                            return nullptr;
                        perform_pending_invalidations();
                        blk = get_or_compile(next_loc);
                        goto enter_block;
                    }
                    if (rsb_loc[rsb_ptr] == next_loc && rsb_epoch[rsb_ptr] == cache_epoch) [[likely]] {
                        const CompiledBlock *target = rsb_blk[rsb_ptr];
                        const RsbTarget *src = rsb_src[rsb_ptr];
                        rsb_ptr = (rsb_ptr - 1u) & RSB_MASK;
                        if (target) [[likely]] {
                            blk = target;
                            goto enter_block;
                        }
                        const u32 ep_before = cache_epoch;
                        blk = probe_or_compile(next_loc);
                        if (src && cache_epoch == ep_before) {
                            src->linked = blk;
                            src->linked_epoch = ep_before;
                        }
                        goto enter_block;
                    }
                    blk = probe_or_compile(next_loc);
                    goto enter_block;
                }
                case TermKind::ReturnToDispatch:
                case TermKind::FastDispatchHint: {
                    if (single_step) [[unlikely]]
                        return nullptr;
                    const u64 next_loc = state.GetLocationDescriptor().Value();
                    const u32 hf = halt_flags.load(std::memory_order_relaxed);
                    if (hf != 0) [[unlikely]] {
                        std::atomic_thread_fence(std::memory_order_acquire);
                        if (hf & (HALT_EXTERNAL | HALT_INTERNAL))
                            return nullptr;
                        perform_pending_invalidations();
                        blk = get_or_compile(next_loc);
                        goto enter_block;
                    }
                    blk = probe_or_compile(next_loc);
                    goto enter_block;
                }
                case TermKind::Interpret:
                    if (t.upper_changed)
                        state.upper_location_descriptor = t.next_upper;
                    regs[15] = t.next_pc;
                    halted = true;
                    return nullptr;
                case TermKind::Invalid:
                default:
                    return nullptr;
                }
            }
        }

#if !HINOKI_THREADED_DISPATCH
            default:
                return nullptr;
            }
        }
#endif
#undef HINOKI_OP
#undef HINOKI_NEXT
    }
#if defined(__clang__)
#pragma clang diagnostic pop
#endif

public:
    HinokiIrInterpreterCPU(CPUState *state_in, std::size_t processor_id, bool cpu_opt_in)
        : parent(state_in)
        , core_id(processor_id)
        , monitor_core_id(std::min<std::size_t>(processor_id, MAX_CORE_COUNT - 1))
        , cpu_opt(cpu_opt_in)
        , translate_cb(this) {
        s_slots.assign(1024, 0);
        f_slots.assign(1024, 0);
        v_slots.assign(1024, Vec128::zero());
        dispatch_table = run_threaded_impl(nullptr, false);
    }

    ~HinokiIrInterpreterCPU() override = default;

    CPUStop run() override {
        halted = false;
        break_ = false;
        svc_called = false;

        perform_pending_invalidations();
        if ((halt_flags.load(std::memory_order_acquire) & (HALT_EXTERNAL | HALT_INTERNAL)) == 0) {
            const u64 loc = state.GetLocationDescriptor().Value();
            const CompiledBlock *blk = get_or_compile(loc);
            run_threaded_impl(blk, false);
        }
        halt_flags.fetch_and(~(HALT_EXTERNAL | HALT_INTERNAL), std::memory_order_acq_rel);
        perform_pending_invalidations();

        const u32 nid = svc_called ? mem_read<u32>(get_pc() + 4) : 0;
        return {.kernel_call = svc_called, .nid = nid, .returned = halted};
    }

    CPUStop step() override {
        svc_called = false;
        halt_flags.fetch_and(~HALT_INTERNAL, std::memory_order_acq_rel);
        perform_pending_invalidations();

        const A32::LocationDescriptor step_desc =
            A32::LocationDescriptor{state.GetLocationDescriptor()}.SetSingleStepping(true);
        const CompiledBlock *blk = get_or_compile(step_desc.UniqueHash());
        run_threaded_impl(blk, true);
        halt_flags.fetch_and(~HALT_INTERNAL, std::memory_order_acq_rel);

        const u32 nid = svc_called ? mem_read<u32>(get_pc() + 4) : 0;
        return {.kernel_call = svc_called, .nid = nid, .returned = halted};
    }

    void stop() override {
        halt_flags.fetch_or(HALT_EXTERNAL, std::memory_order_release);
    }

    u32 get_reg(u8 idx) override { return state.regs[idx]; }
    void set_reg(u8 idx, u32 val) override { state.regs[idx] = val; }
    u32 get_sp() override { return state.regs[13]; }
    void set_sp(u32 val) override { state.regs[13] = val; }
    u32 get_pc() override { return state.regs[15]; }
    void set_pc(u32 val) override {
        if (val & 1u) {
            set_cpsr(get_cpsr() | 0x20u);
            val &= 0xFFFFFFFEu;
        } else {
            set_cpsr(get_cpsr() & 0xFFFFFFDFu);
            val &= 0xFFFFFFFCu;
        }
        state.regs[15] = val;
    }
    u32 get_lr() override { return state.regs[14]; }
    void set_lr(u32 val) override { state.regs[14] = val; }

    u32 get_cpsr() override { return state.Cpsr(); }
    void set_cpsr(u32 val) override { state.SetCpsr(val); }
    u32 get_tpidruro() override { return cp15.tpidruro; }
    void set_tpidruro(u32 val) override { cp15.tpidruro = val; }
    u32 get_tpidrurw() override { return cp15.tpidrurw; }
    void set_tpidrurw(u32 val) override { cp15.tpidrurw = val; }

    float get_float_reg(u8 idx) override { return std::bit_cast<float>(state.ext_regs[idx]); }
    void set_float_reg(u8 idx, float val) override { state.ext_regs[idx] = std::bit_cast<u32>(val); }
    u32 get_fpscr() override { return state.Fpscr(); }
    void set_fpscr(u32 val) override { state.SetFpscr(val); }

    CPUContext save_context() override {
        CPUContext ctx;
        ctx.cpu_registers = state.regs;
        ctx.fpu_registers = std::bit_cast<std::array<float, 64>>(state.ext_regs);
        ctx.fpscr = state.Fpscr();
        ctx.cpsr = state.Cpsr();
        return ctx;
    }

    void load_context(const CPUContext &ctx) override {
        state.regs = ctx.cpu_registers;
        state.ext_regs = std::bit_cast<std::array<u32, 64>>(ctx.fpu_registers);
        state.SetCpsr(ctx.cpsr);
        state.SetFpscr(ctx.fpscr);
    }

    void invalidate_jit_cache(Address start, size_t length) override {
        {
            const std::lock_guard<std::mutex> lock(invalidation_mutex);
            if (length == 0 || (start == 0 && length >= 0xFFFFFFFFu)) {
                invalidate_all_pending = true;
                invalid_ranges_pending.clear();
            } else if (!invalidate_all_pending) {
                invalid_ranges_pending.emplace_back(start, static_cast<u64>(start) + static_cast<u64>(length));
            }
        }
        halt_flags.fetch_or(HALT_INVALIDATE, std::memory_order_release);
    }

    bool is_thumb_mode() override { return (state.Cpsr() & 0x20u) != 0; }
    bool hit_breakpoint() override { return break_; }
    void trigger_breakpoint() override {
        break_ = true;
        stop();
    }
    void set_log_code(bool log) override { log_code = log; }
    void set_log_mem(bool log) override { log_mem = log; }
    bool get_log_mem() override { return log_mem; }

    void clear_exclusive() override {
        state.exclusive_state = 0;
        shared_interp_monitor().ClearProcessor(monitor_core_id);
    }

    std::size_t processor_id() const override { return core_id; }

    void reset_for_reuse() override {
        halt_flags.fetch_and(~(HALT_EXTERNAL | HALT_INTERNAL), std::memory_order_acq_rel);
        perform_pending_invalidations();
        halted = false;
        break_ = false;
        svc_called = false;
        wild_jump_logged = false;
        rsb_ptr = 0;
        rsb_epoch.fill(0);
        state.exclusive_state = 0;
        shared_interp_monitor().ClearProcessor(monitor_core_id);
    }
};

} // namespace

std::unique_ptr<CPUInterface> create_ir_interpreter_cpu(
    CPUState *state, std::size_t processor_id, bool cpu_opt) {
    return std::make_unique<HinokiIrInterpreterCPU>(state, processor_id, cpu_opt);
}

} // namespace neo_hinoki
