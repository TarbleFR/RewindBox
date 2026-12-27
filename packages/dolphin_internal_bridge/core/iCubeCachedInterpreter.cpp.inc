// Copyright 2014 Dolphin Emulator Project
// SPDX-License-Identifier: GPL-2.0-or-later
// Adapted from Provenance-Emu/iCube (commit 13cb37e214e45c55b57bff1a7c40be30e5218716),
// Copyright Provenance-Emu / iCube contributors (Joseph Mattiello et al.), GPL-2.0-or-later.

#include "Core/PowerPC/CachedInterpreter/CachedInterpreter.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <limits>
#if defined(_M_ARM_64) || defined(__aarch64__)
#include <arm_neon.h>
#endif
#include <memory>
#include <optional>
#include <span>
#include <sstream>
#include <type_traits>
#include <utility>
#include <vector>

#include <fmt/ostream.h>

#include "Common/Assert.h"
#include "Common/CommonTypes.h"
#include "Common/GekkoDisassembler.h"
#include "Common/Config/Config.h"
#include "Common/Logging/Log.h"
#include "Common/Swap.h"
#include "Core/Config/MainSettings.h"
#include "Core/ConfigManager.h"
#include "Core/Core.h"
#include "Core/CoreTiming.h"
#include "Core/HLE/HLE.h"
#include "Core/HW/CPU.h"
#include "Core/HW/GPFifo.h"
#include "Core/HW/Memmap.h"
#include "Core/Host.h"
#include "Core/PowerPC/Gekko.h"
#include "Core/PowerPC/Interpreter/Interpreter.h"
#include "Core/PowerPC/Interpreter/Interpreter_FPUtils.h"
#include "Core/PowerPC/Jit64Common/Jit64Constants.h"
#include "Core/PowerPC/JitInterface.h"
#include "Core/PowerPC/MMU.h"
#include "Core/PowerPC/PPCAnalyst.h"
#include "Core/PowerPC/PowerPC.h"
#include "Core/System.h"

CachedInterpreter::CachedInterpreter(Core::System& system) : JitBase(system), m_block_cache(*this)
{
}

CachedInterpreter::~CachedInterpreter() = default;

// iCube: direct-pointer load/store page lookup. Memory keeps one host pointer per 128 KiB BAT page
// (null = MMIO / unmapped / page-table-mapped), rebuilt on every DBAT change, for the logical and the
// physical address space; these are the same tables the JITs use when there is no fastmem arena. One
// load resolves an effective address to host memory under ANY BAT layout, real mode included, where the
// old compare chain hardcoded the default 0x80/0x90/0xC0/0xD0 windows. Set in Init.
namespace
{
constexpr u32 CI_PAGE_OFFSET_MASK = PowerPC::BAT_PAGE_SIZE - 1;

static const void* const* s_logical_pages = nullptr;
// Cache-inhibited (uncached mirror) BATs: a sub-word store through one has data-duplication and
// PI-interrupt side effects in the generic path, so byte/half stores consult the WI bit first.
static const PowerPC::BatTable* s_dbat_table = nullptr;
static GPFifo::GPFifoManager* s_gpfifo = nullptr;
static bool s_low_dcbz_hack = false;
// MAIN_CIR_MEM_MICROOPS: pack integer load/stores into fused micro-op runs (A/B switch).
static bool s_mem_microops = true;
// MAIN_CIR_LONG_BLOCKS: analyzer conditional-continue + branch-follow (see ContinueIfNpc).
static bool s_long_blocks = true;
// MAIN_CIR_MICRO_PAIRS: fused micro-op pairs (see MicroOpHandlers::GetPair).
static bool s_micro_pairs = true;
// MAIN_CIR_GP_COPY_FUSION: fuse a run of lbz/stb-to-the-write-gather-pipe pairs (see
// ExecuteFusedGpCopy). Read once at codegen time; when off the recognizer never runs.
static bool s_gp_copy_fusion = true;
// RewindBox CIR+: emit direct 16-byte leaf NEON PS handlers when PS_NEON is on and neither
// PS_NEON_VALIDATE nor CIR_PROFILE needs the per-op counters in Interpreter_Paired.cpp.
static bool s_ps_neon_direct = true;
// RewindBox CIR+: mirror JitArm64 (!m_accurate_nans) fast FP/PS mode. When true, FastFpHandlers
// arithmetic, RunPair, and QuadMem<2/6> fall back to the exact Interpreter:: handlers.
static bool s_accurate_nans = false;
// RewindBox CIR+: mirror JitArm64 (!m_fprf) fast FP/PS mode. When false (default, matching
// JitBase.h m_fprf=false and RMC.ini), FastFpHandlers and ClassifyPairOp skip FPRF updates
// and emit a single instantiation per FP/PS op (saving ~7 KiB in Cluster 1 L1I).
static bool s_accurate_fprf = false;

// Blocks are compiled per MSR.DR state (it is one of the block-cache feature flags, and every link
// re-checks the flags), so DR is an emit-time constant: the direct-pointer path is only emitted into
// DR = 1 blocks and its handlers go straight to the logical table. DR = 0 (real-mode) blocks keep the
// generic records. ppc_state is unused but kept so call sites read the same.
static inline u8* CI_PagePtr(const void* const* ci_pages, u32 ea)
{
  return const_cast<u8*>(static_cast<const u8*>(ci_pages[ea >> PowerPC::BAT_INDEX_SHIFT]));
}

static inline bool CI_IsWriteInhibitedPage(const u32* ci_dbat, u32 ea)
{
  return (ci_dbat[ea >> PowerPC::BAT_INDEX_SHIFT] & PowerPC::BAT_WI_BIT) != 0;
}

// The gather-pipe test on an already-translated PHYSICAL address, spelled exactly as
// MMU::WriteToHardware spells it. The 0xFFFFF000 mask is deliberate and load-bearing: the 750CL
// manual (9.4.2, page 327) says a noncacheable store matching WPAR[GB_ADDR] in bits 0-26 but with a
// nonzero low tail still reaches the buffer, and Pac-Man World 3 depends on that (bug 8386). Shared
// with the self-test so the two can never drift apart.
constexpr bool CI_GatherPipePhysicalMatch(u32 physical)
{
  return (physical & 0xFFFFF000) == GPFifo::GATHER_PIPE_PHYSICAL_ADDRESS;
}

// True when a store to `ea` is a gather-pipe write exactly as MMU::WriteToHardware would classify it
// (BAT-translate under MSR.DR, then match the masked physical address).
static inline bool CI_IsGatherPipeWrite(const u32* ci_dbat, u32 ea)
{
  // DR = 1 (see CI_PagePtr): always BAT-translated.
  const u32 bat = ci_dbat[ea >> PowerPC::BAT_INDEX_SHIFT];
  if ((bat & PowerPC::BAT_MAPPED_BIT) == 0)
    return false;
  const u32 physical = (bat & PowerPC::BAT_RESULT_MASK) | (ea & CI_PAGE_OFFSET_MASK);
  return CI_GatherPipePhysicalMatch(physical);
}

// iCube: GX command streams are runs of stores to the write-gather pipe, far too frequent for the cold
// path. This is GPFifoManager::FastWriteN inlined (big-endian bytes at ppc_state.gather_pipe_ptr);
// the burst check GPFifoManager::WriteN does after it stays out of line and is only needed when the
// pipe reaches GATHER_PIPE_SIZE. Returns 0 = not a (plain, aligned, in-page) pipe store, nothing done;
// 1 = stored; 2 = stored and the caller must run CheckGatherPipe().
template <typename T>
inline int CI_GatherPipeFastStore(PowerPC::PowerPCState& ppc_state, const u32* ci_dbat, u32 ea, T value)
{
  constexpr u32 gather_pipe_page_size = 0x1000;
  constexpr u32 align_mask = sizeof(T) >= 4 ? 3 : sizeof(T) - 1;
  if ((ea & (gather_pipe_page_size - 1)) + sizeof(T) > gather_pipe_page_size ||
      (ea & align_mask) != 0 || !CI_IsGatherPipeWrite(ci_dbat, ea))
  {
    return 0;
  }
  if constexpr (sizeof(T) == 8)
    value = Common::swap64(value);
  else if constexpr (sizeof(T) == 4)
    value = Common::swap32(value);
  else if constexpr (sizeof(T) == 2)
    value = Common::swap16(value);
  std::memcpy(ppc_state.gather_pipe_ptr, &value, sizeof(T));
  ppc_state.gather_pipe_ptr += sizeof(T);
  const auto pending = static_cast<std::size_t>(ppc_state.gather_pipe_ptr -
                                                ppc_state.gather_pipe_base_ptr);
  return pending >= GPFifo::GATHER_PIPE_SIZE ? 2 : 1;
}

// iCube: what a FLOAT-typed psq_st / psq_stx appends to the write-gather pipe: ps0 (and ps1 unless
// W is set) converted exactly as the interpreter's QUANTIZE_FLOAT branch converts them
// (ConvertToSingleFTZ, no scale), big-endian. This is the generic path's two Write32 calls with
// GPFifoManager::FastWrite32 inlined; the burst check stays with the caller, once per instruction,
// the same way the stfd fast path runs it once after its eight bytes (the pipe has
// GATHER_PIPE_EXTRA_SIZE of headroom, and UpdateGatherPipe bursts whole 32-byte chunks either way).
// Returns true when the pipe reached GATHER_PIPE_SIZE and the caller must run the check. Driven by
// the self-test as well, so test and ship cannot diverge.
inline bool CI_GatherPipeAppendPsqFloat(PowerPC::PowerPCState& ppc_state, u64 ps0_bits,
                                        u64 ps1_bits, bool single)
{
  u8* gp = ppc_state.gather_pipe_ptr;
  const u32 word0 = Common::swap32(ConvertToSingleFTZ(ps0_bits));
  std::memcpy(gp, &word0, sizeof(u32));
  gp += sizeof(u32);
  if (!single)
  {
    const u32 word1 = Common::swap32(ConvertToSingleFTZ(ps1_bits));
    std::memcpy(gp, &word1, sizeof(u32));
    gp += sizeof(u32);
  }
  ppc_state.gather_pipe_ptr = gp;
  return static_cast<std::size_t>(gp - ppc_state.gather_pipe_base_ptr) >= GPFifo::GATHER_PIPE_SIZE;
}

// iCube: the byte kernel behind the fused gather-pipe copy (see ExecuteFusedGpCopy) — and the single
// piece of it the self-test drives, so test and ship can never diverge. Appends `count` bytes to the
// pipe ONE AT A TIME in program order; each byte is loaded from `src_page` immediately before it is
// appended and written to its destination GPR, exactly where the unfused `lbz rD,k(rA)` would, so a
// burst that rewrote the source region is observed by the following loads just as it would be
// unfused. `flush` runs at EXACTLY the points GPFifoManager::WriteN's gather-pipe check would find
// the pipe full — immediately after the byte that brings the pipe to GATHER_PIPE_SIZE, before the
// next load — and ppc_state.gather_pipe_ptr is published before and re-read after it, because the
// flush both consumes and rewinds the pipe. Nothing is batched and no check is deferred: all the
// fusion removes is the per-store address translation and record dispatch.
template <typename Flush>
inline void CI_GatherPipeCopyBytes(PowerPC::PowerPCState& ppc_state, const u8* src_page,
                                   u32 load_base, const s16* load_off, const u8* dest, u32 count,
                                   Flush&& flush)
{
  u8* gp = ppc_state.gather_pipe_ptr;
  for (u32 k = 0; k < count; ++k)
  {
    const u32 ea = load_base + static_cast<u32>(s32{load_off[k]});
    const u8 value = src_page[ea & CI_PAGE_OFFSET_MASK];
    ppc_state.gpr[dest[k]] = value;
    *gp++ = value;
    if (static_cast<std::size_t>(gp - ppc_state.gather_pipe_base_ptr) >= GPFifo::GATHER_PIPE_SIZE)
        [[unlikely]]
    {
      ppc_state.gather_pipe_ptr = gp;
      flush();
      gp = ppc_state.gather_pipe_ptr;
    }
  }
  ppc_state.gather_pipe_ptr = gp;
}

// D-form instruction word, so the fused copy's fall-back path can hand the unchanged micro-op
// handlers the exact `lbz`/`stb` they would have seen unfused (CI_SlowMem re-decodes from it).
constexpr u32 CI_MakeDForm(u32 opcd, u32 rd, u32 ra, s16 displacement)
{
  return (opcd << 26) | (rd << 21) | (ra << 16) | (static_cast<u32>(displacement) & 0xFFFF);
}

constexpr u32 CI_MakePsqDForm(u32 opcd, u32 rd, u32 ra, u32 w, u32 i_gqr, s16 displacement)
{
  return (opcd << 26) | (rd << 21) | (ra << 16) | ((w & 1u) << 15) | ((i_gqr & 7u) << 12) |
         (static_cast<u32>(displacement) & 0xFFFu);
}

}  // namespace

// iCube: record chaining (see CachedInterpreterEmitter::WriteChainable). A chain-capable record leaves
// through CI_CHAIN_EXIT: the `chain` variant tail-calls the record that follows it on the tape (the
// emitter only selects that variant when the successor is chain-capable too, so its slot is tagged);
// the other variant returns to ExecuteOneBlock the distance from the HEAD of the chain, which the
// executor published in s_chain_base before entering it. CPU thread only.
#if defined(__clang__)
#define CI_MUSTTAIL [[clang::musttail]]
#else
#define CI_MUSTTAIL
#endif
#if defined(__clang__) || defined(__GNUC__)
#define CI_SPLIT_BR_BARRIER() __asm__ volatile("")
#else
#define CI_SPLIT_BR_BARRIER() ((void)0)
#endif
static const u8* s_chain_base = nullptr;
// MAIN_CIR_RECORD_CHAINING, for the one chain hop decided at run time (LinkBlock -> successor block).
static bool s_chain_links = true;
// Per-dispatcher-entry link guards, owned by ExecuteOneBlock and consumed by LinkBlock (which may
// follow many links without the executor seeing any of them).
static u32 s_linked_hops = 0;
// MAIN_CIR_PROFILE || MAIN_CIR_BLOCK_LINKING_VALIDATE, folded so LinkBlock tests one flag.
static bool s_link_instrumented = false;
// The one Interpreter of this System, for cold paths that have no record field to carry it.
static Interpreter* s_interpreter = nullptr;

#define CI_CHAIN_EXIT(PAYLOAD, PAYLOAD_SIZE)                                                       \
  do                                                                                               \
  {                                                                                                \
    const u8* const ci_next = static_cast<const u8*>(PAYLOAD) + (PAYLOAD_SIZE);                    \
    AnyCallback ci_fn;                                                                             \
    std::memcpy(&ci_fn, ci_next, sizeof(ci_fn));                                                   \
    CI_MUSTTAIL return ci_fn(ppc_state, ci_next + sizeof(AnyCallback), ci_pages, ci_dbat);         \
  } while (false)

namespace
{
// iCube WIN#2: CR0/XER side-effect helpers for the micro-op handlers. Byte-exact mirrors of the
// rebaseline interpreter's Interpreter::Helper_UpdateCR0 / Helper_IntCompare SO behavior /
// Helper_Carry / Helper_HasAddOverflowed — ported verbatim from the good branch so a fused op's
// CR/XER write is indistinguishable from the generic interpreter op it replaces. CRITICAL: do not
// paraphrase; these reproduce the exact SO/GT-on-zero and carry-chain semantics.
static inline void CI_UpdateCR0(PowerPC::PowerPCState& ppc_state, u32 value)
{
  const s64 sign_extended = s64{s32(value)};
  u64 cr_val = u64(sign_extended);

  if (value == 0)
  {
    // Preserve GT semantics when setting SO on zero -> non-zero transition.
    cr_val |= 1ULL << 63;
  }

  cr_val = (cr_val & ~(1ULL << PowerPC::CR_EMU_SO_BIT)) |
           (u64{ppc_state.GetXER_SO()} << PowerPC::CR_EMU_SO_BIT);

  ppc_state.cr.fields[0] = cr_val;
}

// Integer compare result, written in the CR's internal format without the PPC-format round trip
// (three csets, an SO branch and a table load). Bit-identical to Helper_IntCompare + SetField: the
// table SetField indexes IS PPCToInternal, and SO is just CR_EMU_SO_BIT OR-ed in.
static inline void CI_WriteCompare(PowerPC::PowerPCState& ppc_state, u32 crfd, bool less, bool greater)
{
  using CR = PowerPC::ConditionRegister;
  constexpr u64 lt = CR::PPCToInternal(PowerPC::CR_LT);
  constexpr u64 gt = CR::PPCToInternal(PowerPC::CR_GT);
  constexpr u64 eq = CR::PPCToInternal(PowerPC::CR_EQ);
  const u64 value = less ? lt : (greater ? gt : eq);
  ppc_state.cr.fields[crfd] = value | (u64{ppc_state.GetXER_SO()} << PowerPC::CR_EMU_SO_BIT);
}

// Carry/overflow helpers matching Interpreter semantics.
static inline bool CI_Helper_Carry(u32 value1, u32 value2)
{
  return value2 > (~value1);
}

static inline bool CI_HasAddOverflowed(u32 x, u32 y, u32 result)
{
  // If x and y have the same sign, but the result is different then an overflow has occurred.
  return (((x ^ result) & (y ^ result)) >> 31) != 0;
}
}  // anonymous namespace

// iCube WIN#1: route integer D-form/X-form load/stores through the PIC direct-pointer fast path
// (MAIN_CIR_PIC_LOADSTORE). Read once in Init. The !jo.memcheck and !FL_USE_FPU gates are ALWAYS
// enforced at the emission site regardless of this flag; the flag only opts the fast path in/out for
// on-device A/B. Default ON (see MainSettings.cpp). UNVALIDATED on-device — needs bit-exact dual-run.
static bool s_pic_loadstore = false;

// iCube WIN#3: the per-block PowerPC performance-monitor (PMC) update is now gated at the call
// sites on PowerPC::PerformanceMonitorActive(ppc_state) (MMCR0/MMCR1 non-zero). This replaces the
// old default-off MAIN_CIR_SKIP_PERF_MONITOR skip flag: it skips the update for the common case
// (game never configured the PMC) while staying bit-accurate for titles that do, so no opt-in flag
// is needed. The MAIN_CIR_SKIP_PERF_MONITOR config entry is left defined (harmless, now unread).

// iCube: when true, the emission site routes whitelisted hot integer-ALU ops to a specialized,
// directly-dispatched callback (see InterpretSpecialized) instead of the generic Interpret
// trampoline. Read once in Init (cheap per-op bool check at compile time). Default OFF.
static bool s_specialized_ops = false;
// iCube: when true, each specialized callback re-derives and asserts the dispatch bookkeeping
// against the generic Interpret<write_pc> contract before committing the real handler.
static bool s_specialized_ops_validate = false;
// iCube: when true, the emission site ALSO routes whitelisted hot FP load/store ops (the
// CIR_SPECIALIZED_FP_LS_OPS set) through the specialized direct-dispatch. SEPARATE from s_specialized_ops
// so FP-LS can be A/B-tested independently of the (default-ON) integer specialization. Default OFF: when
// false, FP-LS fall through to the unchanged generic Interpret<false> emit — no marker callback is ever
// written for them, so the callback stream is byte-identical to the flag-off baseline. Read once in Init.
static bool s_specialized_fp_ls = false;
// iCube: when true, the emission site ALSO routes the hot paired-single quantized load/store ops (the
// CIR_SPECIALIZED_PSQ_OPS set) through the specialized direct-dispatch. SEPARATE from both s_specialized_ops
// and s_specialized_fp_ls so psq can be A/B-tested independently. ORTHOGONAL to MAIN_CIR_PSQ_FASTPATH (a
// compute opt inside the handler) — this only changes how the handler is CALLED. Default OFF: when false,
// psq ops fall through to the unchanged generic Interpret<false> emit — no marker callback is ever written
// for them, so the callback stream is byte-identical to the flag-off baseline. Read once in Init.
static bool s_specialized_psq = false;
// iCube: when true, the emission site ALSO routes the hot FP + paired-single ARITHMETIC ops (the
// CIR_SPECIALIZED_FP_ARITH_OPS + CIR_SPECIALIZED_PS_ARITH_OPS sets) through the specialized direct-dispatch.
// SEPARATE from s_specialized_ops / s_specialized_fp_ls / s_specialized_psq so FP/PS arith can be A/B-tested
// independently. Unlike the load/store sets these handlers are register-file/FPSCR-only and idempotent =>
// double-run-validate-safe (NOT in IsLoadStoreSpecOp). Default OFF: when false these ops fall through to the
// unchanged generic Interpret<false> emit — no marker callback is ever written for them, so the callback
// stream is byte-identical to the flag-off baseline. Read once in Init.
static bool s_specialized_fp_arith = false;

// iCube: software-prefetch hints (MAIN_CACHED_INTERPRETER_PREFETCH). When OFF (the default on this
// Apple-only fork) NO __builtin_prefetch is ever emitted, so the CIR hot loop is byte-for-byte
// identical to the current no-hints state. (The load/store handlers no longer test this flag: a
// per-access branch on a default-off debug knob cost more than the hint could return.) INVERTED DEFAULT vs the upstream
// fork: the iFly fork measured "remove prefetch on Apple Silicon = +33%" — the manual hints fight the
// Apple Silicon hardware prefetcher, so the fast state is NO hints. This flag exists only so the hints
// can be re-added on-device for A/B confirmation (flip ON => hints emitted => expected SLOWER on Apple).
// Read once in Init.
static bool s_prefetch_enabled = false;

// iCube Phase-0 gate-0 SECONDARY/confirmatory discriminators (DEBUG; default 0 = inert, byte-identical).
// The DECISIVE stride test is the compile-time CIR_TAPE_PAD_BYTES pad on the operand structs; these two
// runtime knobs corroborate cheaply. Read once in Init. Distinct from s_prefetch_enabled above (which
// prefetches the register file, not the tape).
//  - s_tape_prefetch_dist: __builtin_prefetch the tape this many bytes ahead in ExecuteOneBlock.
//  - s_tape_thrash_stride: touch one cold scratch line per op (lazily-allocated scratch) to probe
//    memory-subsystem sensitivity. Confirmatory only; the volatile sink defeats dead-load elimination.
static int s_tape_prefetch_dist = 0;
static int s_tape_thrash_stride = 0;
static u8* s_tape_thrash_scratch = nullptr;
static u32 s_tape_thrash_idx = 0;
static constexpr u32 CIR_THRASH_SCRATCH_SIZE = 16u * 1024u * 1024u;  // power of two; exceeds L1/L2
static volatile u8 s_tape_thrash_sink = 0;

// iCube WIN#2: when true, DoJit fuses runs of pure-register integer/immediate ops into a single
// ExecuteMicroOps callback and folds the addis/ori CONST32 idiom. Read once in Init. Default OFF: with
// the flag off NO ExecuteMicroOps callback is ever emitted and the DoJit fusion block is skipped
// entirely, so the callback stream is byte-identical to upstream. RISKIEST CIR win — UNVALIDATED.
static bool s_microop_fusion = false;

// iCube WIN#2 validate: when true, the fusion packer emits an ExecuteMicroOpsValidate callback (which
// carries the ORIGINAL consumed instructions too) instead of the lean ExecuteMicroOps. At run time the
// validate callback first runs the real generic Interpreter:: handlers on the live state, snapshots the
// architectural result, restores, runs the fused MicroOp dispatch, and asserts the two match. Read once
// in Init at codegen time. Default OFF. See ExecuteMicroOpsValidate / MAIN_CIR_MICROOP_FUSION_VALIDATE.
static bool s_microop_fusion_validate = false;

// iCube: when true, blocks ending at a STATIC direct branch emit a LinkBlock trampoline (instead of
// EndBlock) and jo.enableBlocklink is turned on so the upstream JitBaseBlockCache machinery records
// links and patches/unpatches them through CachedInterpreterBlockCache::WriteLinkBlock. Read once in
// Init. Default OFF (plain EndBlock, identical to stock 2509). See LinkBlock / WriteLinkBlock.
static bool s_block_linking = false;
// iCube: when true, LinkBlock re-resolves the dispatcher's would-be next block and asserts the
// patched link is non-stale, points at the right block, and that feature_flags + downcount agree
// before following it. Slow (map lookup per linked exit); correctness passes only. Default OFF.
static bool s_block_linking_validate = false;
// iCube: singleton instance pointer used ONLY by LinkBlock's validate path (a static callback has no
// `this`, but needs the block cache to re-resolve the dispatcher target). Set in Init while validate
// is on; never dereferenced on the fast path. The CIR is one-per-System, so this is unambiguous.
static CachedInterpreter* s_validate_instance = nullptr;
// iCube 2026-09-17: dynamic-link inline cache (MAIN_CIR_DYN_LINKING, default ON; needs block
// linking). Static linking covers bx and bcx-taken only; blr/bctr returns and bcx fallthrough
// round-tripped the dispatcher every time (Wind Waker's process-list search: 6 of the 9 block
// transitions per list node). Each LinkBlock trampoline now also remembers the LAST dynamic
// successor (pc, feature_flags, rel) plus the generation it was recorded under; a repeat hops
// straight into that block under the same guards as a static link. s_dyn_generation is bumped on
// every DestroyBlock (CachedInterpreterBlockCache), so an entry that could point into freed or
// reused tape is dead by construction. s_dyn_fill_slot is the miss protocol: LinkBlock publishes
// its own operands slot, ExecuteOneBlock fills it right after the dispatcher resolves the real
// successor. All CPU-thread only (void* because LinkBlockOperands is a private nested type).
static bool s_dyn_linking = false;
static u32 s_dyn_generation = 1;
static void* s_dyn_fill_slot = nullptr;
static u64 s_dyn_hits = 0;    // profiler-gated (MAIN_CIR_PROFILE)
static u64 s_dyn_misses = 0;  // profiler-gated

// iCube: dyn-link MISS CENSUS (profiler-gated, like s_dyn_hits — the speed legs of an A/B pay
// nothing). The aggregate hit rate says the cache misses a quarter of the time; it does not say WHY,
// and the why picks the fix. Broken out two ways:
//
//   exit kind  0 bx   1 bcx-taken   2 bcx-fallthrough   3 blr   4 bctr   5 other/idle
//   reason     0 cold (slot empty, unavoidable first time)
//              1 pc   (the successor CHANGED — the cache is monomorphic, so a multi-caller `blr`
//                      or a polymorphic `bctr` thrashes here; this is the only bucket a better
//                      cache structure can win)
//              2 generation (a DestroyBlock invalidated every entry — churn, not polymorphism)
//              3 flags (feature_flags diverged; expected to be ~0)
//
// A return-address stack only pays off if bucket [blr][pc] dominates; an N-way cache only if
// [bctr][pc] does; and if [*][generation] dominates, neither helps and the generation bump is the bug.
enum class CIRDynExitKind
{
  Bx,
  BcxTaken,
  BcxFallthrough,
  Blr,
  Bctr,
  Other,
  COUNT
};
static const char* CIR_DynExitKindName(u32 k)
{
  switch (k)
  {
  case 0:  return "bx";
  case 1:  return "bcx-taken";
  case 2:  return "bcx-fallthru";
  case 3:  return "blr";
  case 4:  return "bctr";
  default: return "other/idle";
  }
}
static constexpr u32 kCIRDynKinds = static_cast<u32>(CIRDynExitKind::COUNT);
static u64 s_dyn_hits_by_kind[kCIRDynKinds] = {};
static u64 s_dyn_miss_by_kind_reason[kCIRDynKinds][4] = {};

// iCube 2026-09-23: GLOBAL INDIRECT-TARGET CACHE (MAIN_CIR_DYN_TARGET_CACHE, default OFF).
//
// Measured on NFS: Underground with the census above: 100% of dyn-link misses are `pc-changed` (0%
// cold, 0% generation), and `blr` alone is 97.3M of the 98.5M misses — a 73.4% hit rate on returns
// while `bctr` already sits at 93.1%. That is the signature of a MONOMORPHIC cache on a RETURN site:
// the per-site slot remembers one caller, and any function reached from more than one call site
// thrashes it forever. No amount of tuning the per-site entry fixes that, because the successor is a
// property of the CALLER, not of the exit.
//
// The fix is to key the cache on the TARGET instead of on the site: a small direct-mapped table from
// (guest pc, feature_flags) -> the block's absolute normalEntry, consulted when the per-site slot
// misses. A return to any previously-seen address then hits regardless of which call site it came
// from. This is the same structure QEMU uses for its indirect-branch dispatch, and it subsumes
// `bctr` polymorphism for free.
//
// Chosen over a return-address stack deliberately: a RAS must be pushed on every `bl` and stays
// correct only while calls and returns nest, so tail calls, setjmp/longjmp and exception unwinds all
// need handling or it silently mispredicts. This table has no such coupling — it is pure memoization
// of "which host code implements this guest pc", so a stale or wrong entry is impossible rather than
// merely unlikely.
//
// SAFETY — identical guards to the per-site slot, which is why this cannot execute a wrong stream:
//   * `pc` and `flags` must both match the live state, so a collision in the direct-mapped index
//     fails the tag check and falls through to the dispatcher.
//   * `generation` must equal s_dyn_generation, which BumpDynLinkGeneration increments on every
//     DestroyBlock, so an entry that could point into freed or reused tape is dead by construction.
//     That is the same mechanism the per-site slot already relies on.
//   * On any mismatch the cost is exactly one dispatcher round-trip — the unlinked behaviour.
// CPU-thread only, like everything else on this path.
using CIRAnyCallback = s32 (*)(PowerPC::PowerPCState&, const void*, const void* const*, const u32*);

struct CIRTargetCacheEntry
{
  u32 pc;
  u32 flags;
  u32 generation;
  u32 pad;
  CIRAnyCallback cb;      // direct entry callback, or ChainToNonChainEntry for NONCHAIN_TAG entries
  const void* payload;    // entry + sizeof(AnyCallback), or entry itself for ChainToNonChainEntry
};
static_assert(sizeof(CIRTargetCacheEntry) == 32);
// 2-way set-associative target cache: 2048 sets * 2 ways = 4096 entries = 128 KiB (L2-hot).
// Each 2-way set is exactly 64 bytes and 64-byte aligned, so no set ever straddles a 128-byte
// Apple Silicon cache line.
struct alignas(64) CIRTargetCacheSet
{
  CIRTargetCacheEntry ways[2];
};
static_assert(sizeof(CIRTargetCacheSet) == 64);
static constexpr u32 kCIRTargetCacheBits = 11;  // 2048 sets * 2 ways = 4096 entries
static constexpr u32 kCIRTargetCacheMask = (1u << kCIRTargetCacheBits) - 1;
static bool s_dyn_target_cache = false;
static CIRTargetCacheSet s_target_cache[1u << kCIRTargetCacheBits] = {};
static u64 s_dyn_global_hits = 0;  // profiler-gated
// Guest PCs are 4-byte aligned, so the low two bits carry nothing; mix a little so that blocks a
// constant stride apart do not all collide.
static inline u32 CIR_TargetCacheIndex(u32 pc)
{
  const u32 h = pc >> 2;
  return (h ^ (h >> kCIRTargetCacheBits)) & kCIRTargetCacheMask;
}

// RewindBox CIR+: 16-entry L1D-hot Return Address Stack (768 B = 6 L1D lines). Pushed on BOTH
// block-ending bl (LinkBlock terminal==3) AND mid-block followed bl (BlMidPushRas), checked FIRST
// on blr (LinkBlock terminal==1) and taken conditional bclr (BranchCondLink to_lr==true) before
// per-site dyn and the L2 s_target_cache. Stores pre-resolved {cb, payload} for 1-LDP tail-call
// returns without dependent memory chase or NONCHAIN_TAG check. Invalidated on BumpDynLinkGeneration().
struct CIRRasEntry
{
  u32 pc;
  u32 flags;
  u32 generation;
  u32 bl_gen;
  CIRAnyCallback cb;
  const void* payload;
  CIRDirectTarget* fill_slot;
};
static constexpr u32 kCIRRasSize = 32;
static constexpr u32 kCIRRasMask = kCIRRasSize - 1;
static CIRRasEntry s_ras[kCIRRasSize] = {};
static u32 s_ras_sp = 0;
static CIRDirectTarget* s_ras_fill_slot = nullptr;
static u32 s_ras_fill_pc = 0;
static u32 s_ras_fill_flags = 0;

static inline bool CIR_TryPopRas(u32 pc, u32 cur_flags, CIRAnyCallback* out_cb,
                                 const void** out_payload, CIRDirectTarget** out_fill_slot)
{
  if (s_ras_sp == 0)
    return false;
  const u32 top_idx = (s_ras_sp - 1) & kCIRRasMask;
  const CIRRasEntry& top = s_ras[top_idx];
  if (top.pc == pc && top.flags == cur_flags) [[likely]]
  {
    if (top.generation == s_dyn_generation && top.cb != nullptr) [[likely]]
    {
      --s_ras_sp;
      *out_cb = top.cb;
      *out_payload = top.payload;
      return true;
    }
    if (top.bl_gen == s_dyn_generation && top.fill_slot != nullptr)
    {
      --s_ras_sp;
      *out_fill_slot = top.fill_slot;
      return false;
    }
  }
  else if (s_ras_sp >= 2)
  {
    const u32 prev_idx = (s_ras_sp - 2) & kCIRRasMask;
    const CIRRasEntry& prev = s_ras[prev_idx];
    if (prev.pc == pc && prev.flags == cur_flags && prev.generation == s_dyn_generation &&
        prev.cb != nullptr)
    {
      s_ras_sp -= 2;
      *out_cb = prev.cb;
      *out_payload = prev.payload;
      return true;
    }
  }
  return false;
}

static inline void CIR_DecodeDirectEntry(const u8* entry, CIRAnyCallback* out_cb,
                                         const void** out_payload)
{
  std::uintptr_t slot;
  std::memcpy(&slot, entry, sizeof(slot));
  if ((slot & CachedInterpreterEmitter::NONCHAIN_TAG) == 0) [[likely]]
  {
    *out_cb = reinterpret_cast<CIRAnyCallback>(slot);
    *out_payload = entry + sizeof(CIRAnyCallback);
  }
  else
  {
    *out_cb = nullptr;
    *out_payload = nullptr;
  }
}

static inline const u8* CIR_TargetEntryPtr(const CIRTargetCacheEntry& e,
                                           CIRAnyCallback nonchain_adapter)
{
  if (e.cb == nullptr)
    return nullptr;
  if (e.cb == nonchain_adapter)
    return static_cast<const u8*>(e.payload);
  return static_cast<const u8*>(e.payload) - sizeof(CIRAnyCallback);
}

// iCube: gather-pipe copy fusion observability (MAIN_CIR_GP_COPY_FUSION). All four are profiler-gated
// (MAIN_CIR_PROFILE) exactly like s_dyn_hits, so the profiler-OFF speed legs of an A/B pay nothing —
// the fused record IS the hot path being measured, and an ungated counter would tax the measurement.
// Why these exist: the hot-blocks report charges each block its ANALYZER-STATIC guest-cycle sum
// (EndBlock records operands.downcount), so record-level fusion changes neither block boundaries, run
// counts, nor %cyc. The report is therefore IDENTICAL with the flag on and off and cannot show whether
// the fusion engaged. These counters are the only engine-level proof that it did.
static u64 s_gp_fused_emitted = 0;    // codegen: fused-copy records emitted into blocks
static u64 s_gp_fused_runs = 0;       // runtime: fused-copy records executed
static u64 s_gp_fused_pairs = 0;      // runtime: lbz/stb pairs covered by those executions
static u64 s_gp_fused_fallbacks = 0;  // runtime: executions whose guards failed -> per-pair path

// iCube: whitelist of hot ops eligible for specialized dispatch. Defined once as X-macros so the
// emission site, the ExecuteOneBlock dispatch switch, the op-id enum, and the eligibility check all
// stay in lockstep — adding an op is a single line in the right list.
//
// The list is split by VALIDATE REGIME (Tier-1 ALU vs Tier-3 load/store), because the two need
// different correctness checks (see InterpretSpecialized): ALU is safe to double-run, load/stores
// are NOT (a store would double-write memory, a load would double-read MMIO). Both lists feed every
// derived construct (enum, emit, dispatch, IsSpecializedOp) through CIR_SPECIALIZED_OP_LIST below, so
// the X-macro stays the single source of truth regardless of regime.
//
// CIR_SPECIALIZED_ALU_OPS — Tier-1 pure-register integer ALU. Membership (ALL must hold; verified
// against the 2509 Interpreter_Integer.cpp bodies):
//   - NOT FL_LOADSTORE and NOT FL_USE_FPU => emission always routes via Interpret<write_pc> (never
//     InterpretAndCheckExceptions), never via CheckFPU.
//   - Side effects confined to the register file (GPR/CR/XER); never raises an exception, never
//     touches the MMU, never sets m_end_block, never calls CheckExceptions. => safe to double-run.
#define CIR_SPECIALIZED_ALU_OPS(X)                                                                 \
  X(addi)    /* D-form: gpr[RD] = (RA?gpr[RA]:0) + SIMM_16; pure GPR write */                       \
  X(addis)   /* D-form: gpr[RD] = (RA?gpr[RA]:0) + (SIMM_16<<16); pure GPR write */                 \
  X(ori)     /* D-form: gpr[RA] = gpr[RS] | UIMM; pure GPR write */                                 \
  X(oris)    /* D-form: gpr[RA] = gpr[RS] | (UIMM<<16); pure GPR write */                           \
  X(orx)     /* X-form: gpr[RA] = gpr[RS] | gpr[RB]; +CR0 if Rc; no XER, no exceptions */           \
  X(rlwinmx) /* M-form: gpr[RA] = rotl(gpr[RS],SH) & mask; +CR0 if Rc; no XER, no exceptions */ \
  X(addx)    /* X-form: gpr[RD] = gpr[RA] + gpr[RB]; +CR0 if Rc, +XER_OV if OE; no exceptions */ \
  X(subfx)   /* X-form: gpr[RD] = ~gpr[RA] + gpr[RB] + 1; +CR0 if Rc, +XER_OV if OE */ \
  X(andx)    /* X-form: gpr[RA] = gpr[RS] & gpr[RB]; +CR0 if Rc; no XER, no exceptions */ \
  X(andi_rc) /* D-form: gpr[RA] = gpr[RS] & UIMM; always +CR0; no XER, no exceptions */ \
  X(xorx)    /* X-form: gpr[RA] = gpr[RS] ^ gpr[RB]; +CR0 if Rc; no XER, no exceptions */ \
  X(slwx)    /* X-form: gpr[RA] = gpr[RS] << (gpr[RB]&0x3f); +CR0 if Rc; no exceptions */ \
  X(srwx)    /* X-form: gpr[RA] = gpr[RS] >> (gpr[RB]&0x3f); +CR0 if Rc; no exceptions */ \
  X(cmp)     /* X-form: CR[CRFD] = cmp(s32 RA, s32 RB); CR-only, reads XER_SO; no GPR write */ \
  X(rlwimix) /* M-form: gpr[RA] = (gpr[RA]&~m)|(rotl(RS,SH)&m); +CR0 if Rc; no exceptions */

// CIR_SPECIALIZED_LS_OPS — Tier-3 D-form integer load/store. Membership (ALL must hold; verified
// against PPCTables.cpp + Interpreter_LoadStore.cpp):
//   - FL_LOADSTORE, NOT FL_USE_FPU, NOT FL_FLOAT_*, primary-opcode D-form (canEndBlock == false, so
//     write_pc is ALWAYS false for these).
//   - Eligible ONLY because jo.memcheck is OFF on the App-Store jitless config: with memcheck off the
//     DoJit guard `(jo.memcheck && FL_LOADSTORE)` is false and ShouldHandleFPExceptionForInstruction
//     is false (integer LS), so the GENERIC path ALSO routes them through the plain Interpret<false>
//     trampoline — NOT InterpretAndCheckExceptions. Specialized-vs-generic is therefore identical BY
//     CONSTRUCTION (same GetInterpreterOp handler, same trampoline contract): a DSI raised inside the
//     MMU access sits in ppc_state.Exceptions identically either way, since neither path calls
//     CheckExceptions (it is serviced at the next block boundary). NOT safe to double-run (stores
//     write memory, loads can read MMIO) => single-run validation only. Excludes lmw/stmw (System,
//     11 cycles), string ops, lwarx/stwcx (reservation), eciwx/ecowx, and all FP load/stores.
#define CIR_SPECIALIZED_LS_OPS(X)                                                                  \
  X(lwz)  /* D-form: gpr[RD] = Read_U32(EA); RA-base */                                            \
  X(lwzu) /* D-form update: gpr[RD] = Read_U32(EA_U); gpr[RA] = EA on no-DSI */                    \
  X(lhz)  /* D-form: gpr[RD] = Read_U16(EA) */                                                     \
  X(lhzu) /* D-form update: gpr[RD] = Read_U16(EA_U); gpr[RA] = EA on no-DSI */                    \
  X(lha)  /* D-form: gpr[RD] = sext16(Read_U16(EA)) */                                             \
  X(lhau) /* D-form update: gpr[RD] = sext16(Read_U16(EA_U)); gpr[RA] = EA on no-DSI */            \
  X(lbz)  /* D-form: gpr[RD] = Read_U8(EA) */                                                      \
  X(lbzu) /* D-form update: gpr[RD] = Read_U8(EA_U); gpr[RA] = EA on no-DSI */                     \
  X(stw)  /* D-form: Write_U32(gpr[RS], EA) */                                                     \
  X(stwu) /* D-form update: Write_U32(gpr[RS], EA_U); gpr[RA] = EA on no-DSI */                    \
  X(sth)  /* D-form: Write_U16(gpr[RS], EA) */                                                     \
  X(sthu) /* D-form update: Write_U16(gpr[RS], EA_U); gpr[RA] = EA on no-DSI */                    \
  X(stb)  /* D-form: Write_U8(gpr[RS], EA) */                                                      \
  X(stbu) /* D-form update: Write_U8(gpr[RS], EA_U); gpr[RA] = EA on no-DSI */

// CIR_SPECIALIZED_FP_LS_OPS — Tier-3 FP load/store (D-form + X-form indexed). The FP analogue of
// CIR_SPECIALIZED_LS_OPS, broken out as a SEPARATE list because it is gated on its own default-OFF flag
// (s_specialized_fp_ls / MAIN_CIR_SPECIALIZED_FP_LS) so it can be A/B-tested independently of the
// default-ON integer specialization. Membership (ALL must hold; verified against Interpreter.h handler
// declarations — every name below is a real `static void Interpreter::<name>(Interpreter&,
// UGeckoInstruction)`):
//   - FL_LOADSTORE + FL_USE_FPU + FL_FLOAT_* (an FPR load/store), canEndBlock == false (so write_pc is
//     ALWAYS false for these).
//   - Eligible ONLY because on the App-Store jitless config jo.memcheck is OFF and BOTH jo.fp_exceptions
//     and jo.div_by_zero_exceptions are OFF, so ShouldHandleFPExceptionForInstruction returns false. With
//     all three off the DoJit guard `(jo.memcheck && FL_LOADSTORE) || (!canEndBlock &&
//     ShouldHandleFPExceptionForInstruction)` is false, so the GENERIC path ALSO routes these through the
//     plain Interpret<false> trampoline — NOT InterpretAndCheckExceptions. Specialized-vs-generic is
//     therefore identical BY CONSTRUCTION (same GetInterpreterOp handler, same trampoline contract): a DSI
//     raised inside the MMU access sits in ppc_state.Exceptions identically either way, deferred to the
//     next block boundary (neither path calls CheckExceptions). CheckFPU is still emitted ONCE per block
//     at the first FP instruction, independent of specialization. When fp-exceptions or memcheck are ON
//     these take the DoJit `if` branch and are never specialized — so specialization only ever happens in
//     the else branch where the generic path uses Interpret. NOT safe to double-run (stores write memory,
//     loads can read MMIO) => single-run validation only (IsLoadStoreSpecOp returns true for these).
//   - Excludes paired-single quantized loads/stores (psq_l/psq_st: a different GQR/quantization handler
//     family) — deliberately out of scope for this change.
#define CIR_SPECIALIZED_FP_LS_OPS(X)                                                                \
  X(lfs)    /* D-form: ps0(FD) = double(Read_U32(EA)) (single->double widen); RA-base */            \
  X(lfsu)   /* D-form update: ps0(FD) = double(Read_U32(EA_U)); gpr[RA] = EA on no-DSI */           \
  X(lfd)    /* D-form: riPS0(FD) = Read_U64(EA) (raw double load) */                                \
  X(lfdu)   /* D-form update: riPS0(FD) = Read_U64(EA_U); gpr[RA] = EA on no-DSI */                 \
  X(stfs)   /* D-form: Write_U32(ConvertToSingle(riPS0(FS)), EA) */                                 \
  X(stfsu)  /* D-form update: Write_U32(single(FS), EA_U); gpr[RA] = EA on no-DSI */                \
  X(stfd)   /* D-form: Write_U64(riPS0(FS), EA) (raw double store) */                               \
  X(stfdu)  /* D-form update: Write_U64(riPS0(FS), EA_U); gpr[RA] = EA on no-DSI */                 \
  X(lfsx)   /* X-form indexed: ps0(FD) = double(Read_U32(EA)); EA = (RA?gpr[RA]:0)+gpr[RB] */       \
  X(lfsux)  /* X-form indexed update: ps0(FD) = double(Read_U32(EA_U)); gpr[RA] = EA on no-DSI */   \
  X(lfdx)   /* X-form indexed: riPS0(FD) = Read_U64(EA) */                                          \
  X(lfdux)  /* X-form indexed update: riPS0(FD) = Read_U64(EA_U); gpr[RA] = EA on no-DSI */         \
  X(stfsx)  /* X-form indexed: Write_U32(single(FS), EA) */                                         \
  X(stfsux) /* X-form indexed update: Write_U32(single(FS), EA_U); gpr[RA] = EA on no-DSI */        \
  X(stfdx)  /* X-form indexed: Write_U64(riPS0(FS), EA) */                                          \
  X(stfdux) /* X-form indexed update: Write_U64(riPS0(FS), EA_U); gpr[RA] = EA on no-DSI */         \
  X(stfiwx) /* X-form indexed: Write_U32(low 32 bits of riPS0(FS), EA) (store-int-from-FPR) */

// CIR_SPECIALIZED_PSQ_OPS — Tier-3 paired-single QUANTIZED load/store (D-form + primary-4 indexed). The psq
// analogue of CIR_SPECIALIZED_FP_LS_OPS, broken out as a SEPARATE list because it is gated on its own
// default-OFF flag (s_specialized_psq / MAIN_CIR_SPECIALIZED_PSQ) so it can be A/B-tested independently of
// both the default-ON integer specialization and the FP-LS flag. Membership (ALL must hold; verified against
// Interpreter.h handler declarations — every name below is a real `static void Interpreter::<name>(
// Interpreter&, UGeckoInstruction)`; all 8 candidates have real handlers, none dropped):
//   - FL_LOADSTORE + FL_USE_FPU (a quantized paired-single FPR load/store), canEndBlock == false (so
//     write_pc is ALWAYS false for these).
//   - Eligible ONLY because on the App-Store jitless config jo.memcheck is OFF and BOTH jo.fp_exceptions and
//     jo.div_by_zero_exceptions are OFF, so ShouldHandleFPExceptionForInstruction returns false. With all
//     three off the DoJit guard `(jo.memcheck && FL_LOADSTORE) || (!canEndBlock &&
//     ShouldHandleFPExceptionForInstruction)` is false, so the GENERIC path ALSO routes these through the
//     plain Interpret<false> trampoline — NOT InterpretAndCheckExceptions. The HID2.LSQE privilege check and
//     the GQR dequantize/quantize both live INSIDE the handler (Interpreter::psq_l etc.); specialization
//     just calls that SAME handler by a direct, inlinable pointer instead of via the indirect operands.func.
//     Specialized-vs-generic is therefore identical BY CONSTRUCTION (same GetInterpreterOp handler, same
//     trampoline contract): a DSI raised inside the MMU access sits in ppc_state.Exceptions identically
//     either way, deferred to the next block boundary (neither path calls CheckExceptions). CheckFPU is
//     still emitted ONCE per block at the first FP instruction, independent of specialization. When
//     fp-exceptions or memcheck are ON these take the DoJit `if` branch and are never specialized — so
//     specialization only ever happens in the else branch where the generic path uses Interpret. NOT safe to
//     double-run (psq_st writes memory, psq_l can read MMIO) => single-run validation only (IsLoadStoreSpecOp
//     returns true for these).
//   - ORTHOGONAL to the MAIN_CIR_PSQ_FASTPATH compute opt inside the handler body (and to PS_NEON): this
//     list only governs how the handler is CALLED, so all three compose.
#define CIR_SPECIALIZED_PSQ_OPS(X)                                                                 \
  X(psq_l)    /* D-form: dequantize 1-2 paired singles from EA into ps0/ps1(FD) via GQR[I]; RA-base */ \
  X(psq_lu)   /* D-form update: dequantize from EA_U into ps(FD); gpr[RA] = EA on no-DSI */         \
  X(psq_st)   /* D-form: quantize ps0/ps1(FS) to EA via GQR[I]; RA-base */                          \
  X(psq_stu)  /* D-form update: quantize ps(FS) to EA_U; gpr[RA] = EA on no-DSI */                  \
  X(psq_lx)   /* primary-4 indexed: dequantize from EA = (RA?gpr[RA]:0)+gpr[RB] into ps(FD) */      \
  X(psq_lux)  /* primary-4 indexed update: dequantize from EA_U into ps(FD); gpr[RA] = EA on no-DSI */ \
  X(psq_stx)  /* primary-4 indexed: quantize ps(FS) to EA = (RA?gpr[RA]:0)+gpr[RB] */               \
  X(psq_stux) /* primary-4 indexed update: quantize ps(FS) to EA_U; gpr[RA] = EA on no-DSI */

// CIR_SPECIALIZED_FP_ARITH_OPS — FP arithmetic / compare / FPSCR ops (NON load/store). The arithmetic
// analogue of CIR_SPECIALIZED_FP_LS_OPS, gated on its own default-OFF flag (s_specialized_fp_arith /
// MAIN_CIR_SPECIALIZED_FP_ARITH) so it can be A/B-tested independently. Membership (ALL must hold; verified
// against Interpreter.h handler declarations — every name below is a real `static void Interpreter::<name>(
// Interpreter&, UGeckoInstruction)`):
//   - FL_USE_FPU but NOT FL_LOADSTORE: side effects confined to the FPR file + FPSCR + (for compares/mffsx/
//     mcrfs) CR/GPR. canEndBlock == false (so write_pc is ALWAYS false for these).
//   - Eligible because with both jo.fp_exceptions and jo.div_by_zero_exceptions off (the App-Store jitless
//     default) ShouldHandleFPExceptionForInstruction returns false, so the DoJit guard `(!canEndBlock &&
//     ShouldHandleFPExceptionForInstruction)` is false and the generic path ALSO routes these through plain
//     Interpret<false> (NOT InterpretAndCheckExceptions). Specialized-vs-generic is identical BY CONSTRUCTION
//     (same Interpreter::name handler, same trampoline contract). When fp-exceptions are ON these are lowered
//     as InterpretChk and the pass auto-skips them (over-inclusion is safe). CheckFPU is still emitted once
//     per block, untouched.
//   - SAFE TO DOUBLE-RUN in validate (register/FPSCR-only, idempotent, no memory write, no MMIO read), so
//     these are deliberately NOT added to IsLoadStoreSpecOp — they take the ALU double-run validate path.
#define CIR_SPECIALIZED_FP_ARITH_OPS(X)                                                            \
  X(faddx)    X(faddsx)  X(fsubx)   X(fsubsx)                                                       \
  X(fmulx)    X(fmulsx)  X(fdivx)   X(fdivsx)                                                       \
  X(fmaddx)   X(fmaddsx) X(fmsubx)  X(fmsubsx)                                                      \
  X(fnmaddx)  X(fnmaddsx) X(fnmsubx) X(fnmsubsx)                                                    \
  X(fresx)    X(frsqrtex) X(fselx)  X(fmrx)                                                         \
  X(fnegx)    X(fabsx)   X(fnabsx)  X(frspx)                                                        \
  X(fctiwx)   X(fctiwzx) X(fcmpu)   X(fcmpo)                                                        \
  X(mtfsb0x)  X(mtfsb1x) X(mtfsfix) X(mtfsfx)                                                       \
  X(mffsx)    X(mcrfs)

// CIR_SPECIALIZED_PS_ARITH_OPS — paired-single ARITHMETIC ops (NON load/store; psq_l/psq_st live in the PSQ
// list). Same regime/flag (s_specialized_fp_arith) and same double-run-safe rationale as
// CIR_SPECIALIZED_FP_ARITH_OPS. All FL_USE_FPU + NOT FL_LOADSTORE, canEndBlock == false. Membership verified
// against Interpreter.h (every name is a real `static void Interpreter::<name>(Interpreter&,
// UGeckoInstruction)`).
#define CIR_SPECIALIZED_PS_ARITH_OPS(X)                                                            \
  X(ps_add)     X(ps_sub)     X(ps_mul)     X(ps_div)                                               \
  X(ps_madd)    X(ps_msub)    X(ps_nmadd)   X(ps_nmsub)                                             \
  X(ps_sum0)    X(ps_sum1)    X(ps_muls0)   X(ps_muls1)                                             \
  X(ps_madds0)  X(ps_madds1)  X(ps_merge00) X(ps_merge01)                                           \
  X(ps_merge10) X(ps_merge11) X(ps_res)     X(ps_rsqrte)                                            \
  X(ps_sel)     X(ps_neg)     X(ps_abs)     X(ps_nabs)                                              \
  X(ps_mr)      X(ps_cmpu0)   X(ps_cmpo0)   X(ps_cmpu1)                                             \
  X(ps_cmpo1)

// Combined list driving the op-id enum, the emit site, the dispatch switch, and IsSpecializedOp.
// ALU entries first so their enum ids stay stable across LS additions; integer LS next, then FP LS, then
// psq LS, then FP arith, then PS arith (each appended last so all existing enum ids are unchanged).
#define CIR_SPECIALIZED_OP_LIST(X)                                                                 \
  CIR_SPECIALIZED_ALU_OPS(X)                                                                       \
  CIR_SPECIALIZED_LS_OPS(X)                                                                        \
  CIR_SPECIALIZED_FP_LS_OPS(X)                                                                     \
  CIR_SPECIALIZED_PSQ_OPS(X)                                                                       \
  CIR_SPECIALIZED_FP_ARITH_OPS(X)                                                                  \
  CIR_SPECIALIZED_PS_ARITH_OPS(X)

// iCube: compact op-id stored in the specialized-only operand payload (SpecializedInterpretOperands)
// so ExecuteOneBlock can dispatch via a switch/jump-table keyed on the id instead of a linear chain
// of callback-pointer compares. The enum is X-macro-generated from the same combined list, so it can
// never drift from the emit/dispatch sites. CIR_SPEC_OP_COUNT bounds the table.
enum class CirSpecOp : u16
{
#define CIR_ENUM(name) name,
  CIR_SPECIALIZED_OP_LIST(CIR_ENUM)
#undef CIR_ENUM
      CIR_SPEC_OP_COUNT
};

// True if this opcode's chosen interpreter handler is on the specialized whitelist.
static bool IsSpecializedOp(Interpreter::Instruction func)
{
#define CIR_CHECK(name)                                                                            \
  if (func == &Interpreter::name)                                                                  \
    return true;
  CIR_SPECIALIZED_OP_LIST(CIR_CHECK)
#undef CIR_CHECK
  return false;
}

// Map a whitelisted handler pointer to its compact op-id (emit-time only; not on the hot path).
static CirSpecOp SpecOpId(Interpreter::Instruction func)
{
#define CIR_ID(name)                                                                               \
  if (func == &Interpreter::name)                                                                  \
    return CirSpecOp::name;
  CIR_SPECIALIZED_OP_LIST(CIR_ID)
#undef CIR_ID
  return CirSpecOp::CIR_SPEC_OP_COUNT;  // unreachable: callers gate on IsSpecializedOp first
}

// iCube: true IFF this opcode's chosen interpreter handler is an FP load/store on the FP-LS whitelist
// (CIR_SPECIALIZED_FP_LS_OPS). The emit site uses this to pick WHICH flag gates specialization: FP-LS on
// the default-OFF s_specialized_fp_ls, every other specialized op (ALU + integer LS) on the default-ON
// s_specialized_ops. Generated from the same X-macro so it can never drift from the list. Emit-time only.
static bool IsFpLsSpecializedOp(Interpreter::Instruction func)
{
#define CIR_FP_CHECK(name)                                                                         \
  if (func == &Interpreter::name)                                                                  \
    return true;
  CIR_SPECIALIZED_FP_LS_OPS(CIR_FP_CHECK)
#undef CIR_FP_CHECK
  return false;
}

// iCube: true IFF this opcode's chosen interpreter handler is a paired-single quantized load/store on the
// psq whitelist (CIR_SPECIALIZED_PSQ_OPS). The emit site uses this to pick WHICH flag gates specialization:
// psq on the default-OFF s_specialized_psq, every other specialized op (ALU + integer LS) on the default-ON
// s_specialized_ops, FP-LS on s_specialized_fp_ls. The three whitelists are DISJOINT (distinct mnemonics),
// so the nested gate ternary is unambiguous. Generated from the same X-macro so it can never drift from the
// list. Emit-time only.
static bool IsPsqSpecializedOp(Interpreter::Instruction func)
{
#define CIR_PSQ_CHECK(name)                                                                        \
  if (func == &Interpreter::name)                                                                  \
    return true;
  CIR_SPECIALIZED_PSQ_OPS(CIR_PSQ_CHECK)
#undef CIR_PSQ_CHECK
  return false;
}

// iCube: true IFF this opcode's chosen interpreter handler is an FP or paired-single ARITHMETIC op on the
// arith whitelists (CIR_SPECIALIZED_FP_ARITH_OPS / CIR_SPECIALIZED_PS_ARITH_OPS). The emit site uses this to
// pick WHICH flag gates specialization: FP/PS arith on the default-OFF s_specialized_fp_arith, every other
// specialized op on its own flag. The four whitelists are DISJOINT (distinct mnemonics), so the nested gate
// ternary is unambiguous. Generated from the same X-macros so it can never drift. Emit-time only.
static bool IsFpArithSpecializedOp(Interpreter::Instruction func)
{
#define CIR_FP_ARITH_CHECK(name)                                                                   \
  if (func == &Interpreter::name)                                                                  \
    return true;
  CIR_SPECIALIZED_FP_ARITH_OPS(CIR_FP_ARITH_CHECK)
  CIR_SPECIALIZED_PS_ARITH_OPS(CIR_FP_ARITH_CHECK)
#undef CIR_FP_ARITH_CHECK
  return false;
}

// iCube: dead CR-flag elimination predicate. True IFF this op writes CR fields that are ALL discardable
// AND the Rc bit is the genuine mechanism that controls that CR write — so clearing the Rc bit in a copy
// of the instruction word skips the dead CR computation while leaving the GPR/XER result identical.
//
// The FL_RC_BIT/FL_RC_BIT_F guard is LOAD-BEARING, not cosmetic (PPCAnalyst.cpp:616-619): only ops
// carrying one of those flags have their CR0/CR1 gated on inst.Rc, and only for those ops is instruction
// bit 0 actually the Rc bit. The always-record ops (andi./andis. -> FL_SET_CR0, compares -> FL_SET_CRn)
// would (a) still compute CR0/CRn regardless of bit 0 AND (b) have their immediate's LSB silently
// corrupted if we cleared "Rc". For those, crOut can be fully discardable, so deadCR alone would
// wrongly fire — the flag check is what excludes them. We also require inst.Rc == 1 (clearing an already-
// 0 bit is a no-op the validate harness would needlessly double-run) and a non-empty crOut.
static bool DeadFlagElimApplies(const PPCAnalyst::CodeOp& op)
{
  const auto cr_out = op.crOut;
  if (cr_out.Count() == 0)
    return false;  // op writes no CR field; nothing to eliminate
  if ((cr_out & ~op.crDiscardable) != BitSet8{})
    return false;  // some written CR field is LIVE downstream — must keep computing it
  if (op.inst.Rc == 0)
    return false;  // record bit already clear: CR not being written via Rc anyway
  // Only ops whose CR write is gated on the Rc bit (and whose bit 0 IS the Rc bit) are safe to rewrite.
  const u64 flags = op.opinfo->flags;
  return (flags & (FL_RC_BIT | FL_RC_BIT_F)) != 0;
}

// iCube: dead-FPRF elimination predicate. True IFF this op PRODUCES an FPRF (op.outputFPRF, from
// FL_SET_FPRF) that PPCAnalyst's back-to-front pass proved DEAD (op.wantsFPRF == false — overwritten
// before any read, and the analyzer forces it LIVE across every exception/block-exit boundary via
// may_exit_block, so a dead FPRF can never be observed). This is the exact FP analogue of the JIT's own
// wantsFPRF optimization. Compares (fcmpo/fcmpu, ps_cmp*) are EXCLUDED via FL_READ_FPRF: they (a) write
// the FPCC subfield DIRECTLY (bypassing UpdateFPRF*, so the hint could not skip them anyway) and (b)
// also write CR — excluding them keeps every wrapped op pure-arithmetic (touches only FPRs + FPSCR),
// which keeps the validate harness's "everything except FPRF matches" scope clean. The FL_READ_FPRF
// gate is also what makes the partial-FPCC-overwrite hazard safe: a compare carries FL_READ_FPRF, so it
// never kills upstream FPRF liveness in the analyzer — only a full-FPRF-overwriting helper op does — so
// outputFPRF && !wantsFPRF is never true for an op whose FPRF partially survives.
static bool FPRFElimApplies(const PPCAnalyst::CodeOp& op)
{
  if (!op.outputFPRF)
    return false;  // op produces no FPRF; nothing to eliminate
  if (op.wantsFPRF)
    return false;  // the FPRF this op produces is LIVE downstream — must keep computing it
  return (op.opinfo->flags & FL_READ_FPRF) == 0;  // exclude compares (write FPCC directly + write CR)
}

// iCube: hot-block profiler (MAIN_CIR_PROFILE, default OFF). Read once in Init. When false the
// once-per-block hook in EndBlock/LinkBlock is a single predicted-not-taken bool test and the
// per-INSTRUCTION dispatch in ExecuteOneBlock is byte-for-byte untouched.
static bool s_cir_profile = false;
// iCube: MemoryManager handle used ONLY at report-build time (BuildHotBlocksReport, which runs when
// the user taps Copy State — never on the hot path) to read guest instruction words for disassembling
// the top hot blocks. Captured in Init from m_system.GetMemory() (the manager OBJECT is stable for the
// session; we re-check GetRamSizeReal() each read rather than caching the raw m_ram pointer, which can
// go null). Mirrors the s_validate_instance pattern: a static free function has no `this`, so it needs
// a file-static handle to reach emulator state. NEVER touched on the per-block accumulation path.
static std::atomic<Memory::MemoryManager*> s_profile_memory{nullptr};
// RewindBox CIR+: zero-overhead Run()-slice PC statistical sampler + bulk-loop/GP-fusion counters.
static std::atomic<u64> s_store_ff_hits{0};
static std::atomic<u64> s_store_ff_iters{0};
static std::atomic<u64> s_copy_ff_hits{0};
static std::atomic<u64> s_copy_ff_iters{0};
static std::atomic<u64> s_gp_fuse_hits{0};
static std::atomic<u64> s_gp_fuse_pairs{0};
static std::atomic<u64> s_gp_fuse_fallbacks{0};

// iCube: dead CR-flag elimination (MAIN_CIR_DEAD_FLAG_ELIM). Read once in Init. When true, DoJit skips
// the CR computation for an Rc-form op whose ENTIRE crOut is discardable (proven dead by PPCAnalyst) by
// emitting the op with the Rc bit cleared in a LOCAL copy of its instruction word — the same handler then
// computes the identical GPR result minus the dead flag. Default OFF: when false NO instruction word is
// ever rewritten and the emitted callback stream is byte-identical to the flag-off baseline.
static bool s_dead_flag_elim = false;
// iCube: when true, every eliminated op double-runs (reference Rc-set vs eliminated Rc-cleared) and asserts
// every LIVE (non-crOut) CR field matches. Default OFF; correctness passes only. See InterpretDeadFlagValidate.
static bool s_dead_flag_elim_validate = false;
// iCube: dead-FPRF elimination (MAIN_CIR_DEAD_FPRF_ELIM). Read once in Init. When true, DoJit wraps an
// arithmetic FP/PS op whose FPRF is proven dead (FPRFElimApplies) in InterpretFPRFElim, which suppresses
// the UpdateFPRF* classify for that one handler call. Default OFF: when false NO op is wrapped and the
// emitted callback stream is byte-identical to the flag-off baseline (the hint is never set true).
static bool s_dead_fprf_elim = false;
// iCube: when true, every FPRF-eliminated op double-runs (FPRF computed vs skipped) and asserts the FPRs
// and all non-FPRF FPSCR bits match. Default OFF; correctness passes only. See InterpretFPRFElimValidate.
static bool s_dead_fprf_elim_validate = false;

// iCube: counted-store-loop (memset) fast-path (MAIN_CIR_STORE_LOOP_FF). Read once in Init. When OFF
// (default) the DoJit recognizer never runs and NO StoreLoopFill callback is emitted, so the callback
// stream is byte-for-byte identical to the flag-off baseline. When ON, a recognized "M*stb + addi +
// bdnz" memset loop emits a StoreLoopFill callback alongside the unchanged store records. UNVALIDATED
// on-device — gated for A/B.
static bool s_store_loop_ff = false;
// iCube: validate twin (MAIN_CIR_STORE_LOOP_FF_VALIDATE). When ON, StoreLoopFill sequences a real
// per-store reference run against the bulk fill on a snapshot and asserts equivalence. Default OFF;
// correctness passes only.
static bool s_store_loop_ff_validate = false;
// iCube: emulator handles for the StoreLoopFill static callback (a free function has no `this`). Set in
// Init ONLY when the store-loop fast-path is on; left null otherwise so the flag-off path can never
// touch them. Mirrors the s_profile_memory pattern (one-per-System, stable for the session). The MMU is
// the translation/reference-store engine; Memory resolves the host RAM pointer for the bulk range; the
// JitInterface invalidates the icache over the filled range (SMC coherency).
static PowerPC::MMU* s_store_loop_mmu = nullptr;
static Memory::MemoryManager* s_store_loop_memory = nullptr;
static JitInterface* s_store_loop_jit = nullptr;

// iCube: cache-management loop fast-forward (MAIN_CIR_CACHE_LOOP_FF). Read once in Init. When OFF
// (default) the DoJit recognizer never runs and NO CacheLoopFlush callback is emitted, so the callback
// stream is byte-for-byte identical to the flag-off baseline. When ON, a recognized "dcbX 0,rB + addi
// rB,rB,STRIDE + bdnz" per-line cache-invalidation loop emits a CacheLoopFlush callback alongside the
// unchanged dcbX records. Targets the hot Chibi-Robo dcbf/dcbi CTR loops (block 0x80162fc4 runs 14.6M
// times) that, on the App-Store jitless config (!m_enable_dcache), do nothing but per-line
// JitInterface::InvalidateICacheLine. UNVALIDATED on-device — gated for A/B.
static bool s_cache_loop_ff = false;
// iCube: validate twin (MAIN_CIR_CACHE_LOOP_FF_VALIDATE). When ON, CacheLoopFlush runs a real per-line
// reference loop against the fast-forward on a snapshot and asserts equivalence. Default OFF;
// correctness passes only.
static bool s_cache_loop_ff_validate = false;
// iCube: JitInterface handle for the CacheLoopFlush static callback (a free function has no `this`).
// Set in Init ONLY when the cache-loop fast-path is on; left null otherwise so the flag-off path can
// never touch it. Unlike StoreLoopFill, this path touches NO guest memory (it only invalidates ICache
// lines), so it needs no MMU/Memory handle — InvalidateICacheLine is the entire fast-forwarded effect.
static JitInterface* s_cache_loop_jit = nullptr;

namespace
{
// Flycast/PPSSPP-style fixed open-addressing hot-block table. Sized once at first use for a game's
// working set (a few thousand blocks; we reserve 16384 slots, a power of two for mask-indexing).
// NEVER rehashes/reallocates, so the CPU thread writing and the report thread reading can coexist
// lock-free without UB (a torn read of a u64 counter is harmless for a perf report). Keyed by block
// ENTRY guest PC. O(1) amortized insert: a linear probe in a slot array that is never resized.
struct CIRBlockProfile
{
  static constexpr u32 kSlots = 1u << 14;  // 16384
  static constexpr u32 kMask = kSlots - 1;
  static constexpr u32 kEmpty = 0xFFFFFFFFu;  // sentinel; guest PC 0xFFFFFFFF is not a real entry

  struct Slot
  {
    u32 pc;            // entry guest PC, or kEmpty
    u32 _pad;
    u64 run_count;
    u64 total_cycles;
  };

  std::vector<Slot> slots;
  u64 grand_total_cycles = 0;
  u64 grand_total_runs = 0;

  void EnsureAllocated()
  {
    if (slots.empty())
      slots.assign(kSlots, Slot{kEmpty, 0, 0, 0});
  }

  // Per-block O(1) record. Called at most once per block execution from the terminal callback,
  // guarded by s_cir_profile, on the CPU emulation thread only.
  [[gnu::cold, gnu::noinline]] void Record(u32 entry_pc, u32 cycles)
  {
    EnsureAllocated();
    u32 idx = (entry_pc * 2654435761u) & kMask;  // Knuth multiplicative hash
    // Linear probe. The table is pre-sized far above a typical working set, so probes stay short;
    // if the table is pathologically full we just charge the grand totals and skip the per-block
    // slot (the report degrades gracefully rather than spinning or reallocating).
    for (u32 i = 0; i <= kMask; ++i)
    {
      Slot& s = slots[idx];
      if (s.pc == entry_pc)
      {
        s.run_count += 1;
        s.total_cycles += cycles;
        break;
      }
      if (s.pc == kEmpty)
      {
        s.pc = entry_pc;
        s.run_count = 1;
        s.total_cycles = cycles;
        break;
      }
      idx = (idx + 1) & kMask;
    }
    grand_total_cycles += cycles;
    grand_total_runs += 1;
  }

  void Clear()
  {
    if (!slots.empty())
      std::fill(slots.begin(), slots.end(), Slot{kEmpty, 0, 0, 0});
    grand_total_cycles = 0;
    grand_total_runs = 0;
  }
};

// File-static instance. Default-constructed empty; only allocated when profiling actually records.
CIRBlockProfile s_block_profile;

// RewindBox CIR+: fixed lock-free wall-clock PC sampler sampled once per CoreTiming slice in
// CachedInterpreter::Run(). Uses ARM64 cntvct_el0 (1-cycle user-space counter, zero syscalls) to
// weight non-idle active blocks by actual host milliseconds while tracking CheckIdle wall time
// separately so OSIdle slices never drown out the real gameplay hot loops.
static inline u64 CIR_ReadHostCounter()
{
#if defined(__aarch64__)
  u64 ticks = 0;
  asm volatile("mrs %0, cntvct_el0" : "=r"(ticks));
  return ticks;
#else
  return static_cast<u64>(
      std::chrono::duration_cast<std::chrono::nanoseconds>(
          std::chrono::steady_clock::now().time_since_epoch())
          .count());
#endif
}

static inline double CIR_HostCounterTicksPerMs()
{
#if defined(__aarch64__)
  u64 freq = 0;
  asm volatile("mrs %0, cntfrq_el0" : "=r"(freq));
  return freq > 0 ? static_cast<double>(freq) / 1000.0 : 24000.0;
#else
  return 1000000.0;
#endif
}

static constexpr u32 kCIRSliceSampleStride = 64;
static u32 s_slice_sample_counter = 0;
static bool s_slice_idled = false;  // CPU-thread only, cleared per sampled slice in Run()

struct CIRSliceSampler
{
  static constexpr u32 kSlots = 1u << 13;  // 8192 slots (~128 KiB static .bss)
  static constexpr u32 kMask = kSlots - 1;
  static constexpr u32 kEmpty = 0xFFFFFFFFu;

  struct Slot
  {
    std::atomic<u32> pc{kEmpty};
    std::atomic<u64> ticks{0};
  };

  Slot slots[kSlots];
  std::atomic<u64> total_samples{0};
  std::atomic<u64> active_ticks{0};
  std::atomic<u64> idle_samples{0};
  std::atomic<u64> idle_ticks{0};
  std::atomic<bool> reset_requested{false};

  void Clear()
  {
    for (u32 i = 0; i < kSlots; ++i)
    {
      slots[i].pc.store(kEmpty, std::memory_order_relaxed);
      slots[i].ticks.store(0, std::memory_order_relaxed);
    }
    total_samples.store(0, std::memory_order_relaxed);
    active_ticks.store(0, std::memory_order_relaxed);
    idle_samples.store(0, std::memory_order_relaxed);
    idle_ticks.store(0, std::memory_order_relaxed);
  }

  [[gnu::cold]] void RecordIdle(u64 dt)
  {
    idle_samples.store(idle_samples.load(std::memory_order_relaxed) + 1, std::memory_order_relaxed);
    idle_ticks.store(idle_ticks.load(std::memory_order_relaxed) + dt, std::memory_order_relaxed);
  }

  [[gnu::cold, gnu::noinline]] void RecordActive(u32 pc, u64 dt)
  {
    const u64 w = dt > 0 ? dt : 1u;
    u32 idx = (pc * 2654435761u) & kMask;
    for (u32 probe = 0; probe < 32; ++probe)
    {
      const u32 cur = slots[idx].pc.load(std::memory_order_relaxed);
      if (cur == pc)
      {
        slots[idx].ticks.store(slots[idx].ticks.load(std::memory_order_relaxed) + w,
                               std::memory_order_relaxed);
        break;
      }
      if (cur == kEmpty)
      {
        slots[idx].ticks.store(w, std::memory_order_relaxed);
        slots[idx].pc.store(pc, std::memory_order_release);
        break;
      }
      idx = (idx + 1) & kMask;
    }
    total_samples.store(total_samples.load(std::memory_order_relaxed) + 1,
                        std::memory_order_relaxed);
    active_ticks.store(active_ticks.load(std::memory_order_relaxed) + w, std::memory_order_relaxed);
  }
};

CIRSliceSampler s_slice_sampler;

// iCube: report-time guest-code reader. Bounds-checks `addr` against the live MEM1/EXRAM sizes BEFORE
// reading so we never trip a PanicAlert (GetSpanForAddress/GetPointerForRange/Read_U32 all panic on a
// bad address). Returns false (and leaves *out untouched) when the address is unreadable — game not
// running (GetRamSizeReal()==0), unmapped, or a partial word at a region's tail. On success *out holds
// the instruction word in NATIVE order (Read_U32 does the big-endian swap32), exactly what
// GekkoDisassembler::Disassemble expects. Read-only; called only from BuildHotBlocksReport.
static bool CIR_TryReadGuestU32(u32 addr, u32* out)
{
  Memory::MemoryManager* mem = s_profile_memory.load(std::memory_order_acquire);
  if (!mem)
    return false;
  // Mirror GetSpanForAddress's region math (MEM1 then EXRAM) but WITHOUT its panic-on-miss, and
  // require a full 4-byte word inside one region (no straddle past the tail).
  const u32 masked = addr & 0x3FFFFFFFu;
  const u32 ram_real = mem->GetRamSizeReal();
  if (ram_real >= 4 && masked <= ram_real - 4)
  {
    *out = mem->Read_U32(addr);  // panic path unreachable: range pre-validated above
    return true;
  }
  if ((masked >> 28) == 0x1u)
  {
    const u32 exram_real = mem->GetExRamSizeReal();
    const u32 exoff = masked & mem->GetExRamMask();
    if (exram_real >= 4 && exoff <= exram_real - 4)
    {
      *out = mem->Read_U32(addr);  // panic path unreachable: range pre-validated above
      return true;
    }
  }
  return false;
}

// iCube: true if `op`'s primary opcode is a control-flow instruction that terminates a CIR block, so
// the disassembler can stop right after emitting it (a block is a straight run ending at its first
// taken/considered branch). Primary 16 = bc/bcx, 18 = b/bx, 19 = bclr/bcctr (and other CR-logical/
// branch-to-register forms). Over-continuing past a rare primary-19 CR op would just print one extra
// line; under-stopping never happens for the real branch encodings, which is what we care about.
static bool CIR_IsBlockTerminator(u32 op)
{
  const u32 primary = (op >> 26) & 0x3Fu;
  return primary == 16 || primary == 18 || primary == 19;
}

// iCube: dispatch-class taxonomy for the profiler's DISPATCH CLASS DENSITY summary. Report-time ONLY.
// Buckets a guest instruction by primary (and, for X-form, sub-) opcode into the classes that matter for
// the CIR's per-op dispatch cost: integer ALU/LS take the specialized direct jump-table (one direct,
// inlinable call), while FP load/store, FP arithmetic, and paired-single ops are NOT on the specialized
// whitelist and go through the generic Interpret<> trampoline — an EXTRA indirect operands.func call per
// op (the "2-call tax" this profile is meant to size). Coarse family classification (no dependency on the
// handler-table internals); the FP/PS buckets are exact by opcode.
enum class CIRDispClass
{
  IntAluOrOther,  // integer ALU / system / misc — hot ones are specialized (direct dispatch)
  IntLoadStore,   // integer D-form load/store — specialized (direct dispatch)
  FpLoadStore,    // lfs/lfd/stfs/stfd (+ u / indexed forms) — GENERIC (2-call tax)
  FpArith,        // primary 59/63 FP arithmetic + compare — GENERIC (2-call tax + CheckFPU)
  PairedSingle,   // primary 4 ps_*, 56/57/60/61 psq_l/st — GENERIC (2-call tax)
  Branch,         // 16/18/19 control flow (block terminators)
  COUNT
};
static const char* CIR_DispClassName(CIRDispClass c)
{
  switch (c)
  {
  case CIRDispClass::IntAluOrOther: return "int ALU/other  (specialized)";
  case CIRDispClass::IntLoadStore:  return "int load/store (specialized)";
  case CIRDispClass::FpLoadStore:   return "FP load/store  (GENERIC 2-call)";
  case CIRDispClass::FpArith:       return "FP arithmetic  (GENERIC 2-call)";
  case CIRDispClass::PairedSingle:  return "paired-single  (GENERIC 2-call)";
  case CIRDispClass::Branch:        return "branch/terminal";
  default:                          return "?";
  }
}
static CIRDispClass CIR_ClassifyOp(u32 op)
{
  const u32 primary = (op >> 26) & 0x3Fu;
  switch (primary)
  {
  case 16: case 18: case 19:
    return CIRDispClass::Branch;
  case 4: case 56: case 57: case 60: case 61:  // ps_* and psq_l/lu/st/stu
    return CIRDispClass::PairedSingle;
  case 48: case 49: case 50: case 51:          // lfs/lfsu/lfd/lfdu
  case 52: case 53: case 54: case 55:          // stfs/stfsu/stfd/stfdu
    return CIRDispClass::FpLoadStore;
  case 59: case 63:                            // FP single / double arith + compare
    return CIRDispClass::FpArith;
  case 32: case 33: case 34: case 35: case 36: case 37: case 38: case 39:
  case 40: case 41: case 42: case 43: case 44: case 45: case 46: case 47:  // integer D-form LS
    return CIRDispClass::IntLoadStore;
  case 31:
  {
    // X-form: split out the FP load/store indexed ops (exact); everything else -> int ALU/other.
    switch ((op >> 1) & 0x3FFu)
    {
    case 535: case 567: case 599: case 631:            // lfsx/lfsux/lfdx/lfdux
    case 663: case 695: case 727: case 759: case 983:  // stfsx/stfsux/stfdx/stfdux/stfiwx
      return CIRDispClass::FpLoadStore;
    default:
      return CIRDispClass::IntAluOrOther;
    }
  }
  default:
    return CIRDispClass::IntAluOrOther;
  }
}

// iCube: PER-OPCODE FP/PS CENSUS (Target B). The DISPATCH CLASS DENSITY table above buckets by the raw
// opcode word and calls every FP/PS op "GENERIC (2-call)". That label is WRONG on the shipping config and
// the error is large: the direct-pointer load/store path (MAIN_CIR_PIC_LOADSTORE, default **true**) is
// emitted FIRST at the emit site and supersedes specialization, and CI_ClassifyLoadStore covers primary
// 48-55 (lfs/lfd/stfs/stfd +u) and 56/57/60/61 + primary-4 indexed (psq_l/psq_st +u/+x). So FP and psq
// LOAD/STORES already take a single direct call, not the generic trampoline. Only FP arithmetic
// (primary 59/63) and paired-single ARITHMETIC (primary 4 non-psq) are genuinely generic, and only while
// s_specialized_fp_arith is off.
//
// This census resolves each walked instruction to the SAME handler the emit site uses
// (Interpreter::GetInterpreterOp) and mirrors the emit-site precedence exactly:
//   1. PIC   — direct-pointer load/store fast path wins first (needs !canEndBlock)
//   2. SPEC  — IsSpecializedOp + that op's own gating flag (the four whitelists are disjoint)
//   3. GEN   — the generic Interpret<> trampoline, i.e. the real 2-call tax
// so the output says what the emitter ACTUALLY did, per opcode, weighted by dynamic run count.
//
// ASSUMPTION, stated in the report: the PIC verdict uses the load_store_fast value captured from the last
// DoJit (s_report_ls_fast). That already folds in !jo.memcheck / !m_enable_dcache / msr.DR, so it is the
// real value rather than an inference, but it is the LAST block compiled, not a per-block record.
enum class CIRDispatchPath
{
  Pic,
  Specialized,
  Generic
};
static const char* CIR_DispatchPathName(CIRDispatchPath p)
{
  switch (p)
  {
  case CIRDispatchPath::Pic:         return "PIC-direct";
  case CIRDispatchPath::Specialized: return "specialized";
  default:                           return "GENERIC-2call";
  }
}

// Captured in DoJit (compile-time, cold) so the report can tell PIC-eligible from not without guessing.
static bool s_report_ls_fast = false;

// Hoisted above the census (definition of CI_ClassifyLoadStore stays at its original site, further
// down): the census must ask the SAME question the emit site asks, so it calls that function rather
// than re-deriving PIC coverage from primary opcodes, which would silently drift from it.
struct CI_LoadStoreForm
{
  CIMemKind kind;
  bool indexed;
  bool update;
};
[[gnu::cold, gnu::noinline]] std::optional<CI_LoadStoreForm> CI_ClassifyLoadStore(UGeckoInstruction inst);

struct CIRCensusRow
{
  const char* name;
  CIRDispatchPath path;
  CIRDispClass cls;
  u64 runs;
};
// Small fixed table keyed by (primary, subop) — FP/PS opcode space is tiny and this is report-time only.
struct CIRCensus
{
  static constexpr u32 kMax = 96;
  CIRCensusRow rows[kMax];
  u32 count = 0;
  u64 total_fp_ps = 0;
  void Add(const char* name, CIRDispatchPath path, CIRDispClass cls, u64 runs)
  {
    total_fp_ps += runs;
    for (u32 i = 0; i < count; ++i)
    {
      if (rows[i].name == name || (rows[i].name && name && std::strcmp(rows[i].name, name) == 0))
      {
        rows[i].runs += runs;
        return;
      }
    }
    if (count < kMax)
      rows[count++] = CIRCensusRow{name, path, cls, runs};
  }
};

// Resolve one instruction word to the path the emit site would have chosen for it.
static CIRDispatchPath CIR_ResolveDispatchPath(UGeckoInstruction inst, u32 pc)
{
  const GekkoOPInfo* info = PPCTables::GetOpInfo(inst, pc);
  const bool can_end_block = info != nullptr && (info->type == OpType::Branch ||
                                                 (info->flags & FL_ENDBLOCK) != 0);
  if (s_report_ls_fast && !can_end_block && CI_ClassifyLoadStore(inst).has_value())
    return CIRDispatchPath::Pic;
  const auto func = Interpreter::GetInterpreterOp(inst);
  if (IsSpecializedOp(func))
  {
    const bool gated_on = IsFpLsSpecializedOp(func) ?
                              s_specialized_fp_ls :
                              (IsPsqSpecializedOp(func) ?
                                   s_specialized_psq :
                                   (IsFpArithSpecializedOp(func) ? s_specialized_fp_arith :
                                                                   s_specialized_ops));
    if (gated_on)
      return CIRDispatchPath::Specialized;
  }
  return CIRDispatchPath::Generic;
}

// iCube: walk one profiled block from entry_pc (stopping after the first block-terminator, same shape as
// CIR_AppendBlockDisasm) and add `runs` to the per-class instruction-execution tally for each instruction.
// Report-time only; bounded by kMaxInsts. Unreadable words end the walk (rest of the block is gone).
// `census`, when non-null, additionally tallies every FP/PS instruction by exact opcode and actual path.
static void CIR_AccumulateBlockClasses(u32 entry_pc, u64 runs, u64* class_runs, u64* total_runs,
                                       CIRCensus* census = nullptr)
{
  constexpr u32 kMaxInsts = 32;
  u32 addr = entry_pc;
  for (u32 i = 0; i < kMaxInsts; ++i, addr += 4)
  {
    u32 op = 0;
    if (!CIR_TryReadGuestU32(addr, &op))
      break;
    const CIRDispClass c = CIR_ClassifyOp(op);
    class_runs[static_cast<int>(c)] += runs;
    *total_runs += runs;
    if (census != nullptr &&
        (c == CIRDispClass::FpLoadStore || c == CIRDispClass::FpArith ||
         c == CIRDispClass::PairedSingle))
    {
      const UGeckoInstruction inst{op};
      const GekkoOPInfo* info = PPCTables::GetOpInfo(inst, addr);
      const char* name = (info != nullptr && info->opname != nullptr) ? info->opname : "<unknown>";
      census->Add(name, CIR_ResolveDispatchPath(inst, addr), c, runs);
    }
    if (CIR_IsBlockTerminator(op))
      break;
  }
}

// iCube: append the PPC disassembly of a block to the report. Report-time ONLY (Copy State); never on
// the accumulation hot path. Walks up to kMaxInsts words from entry_pc, stopping after the first
// block-terminating branch. Each readable word is rendered "    0xADDR: 0xOPCODE  mnemonic operands";
// an unreadable word prints "    0xADDR: <unreadable>" and ends the walk (the rest of the block lives in
// the same region, so one miss means the block is gone/invalid). The short lwz/cmpw/bne-to-self shape of
// an idle poll the idle-detector missed is meant to be obvious at a glance here.
[[gnu::cold, gnu::noinline]] static void CIR_AppendBlockDisasm(std::ostringstream& out, u32 entry_pc)
{
  constexpr u32 kMaxInsts = 12;
  if (!s_profile_memory)
  {
    out << "        <disasm unavailable: profiler memory handle not set>\n";
    return;
  }
  u32 addr = entry_pc;
  for (u32 i = 0; i < kMaxInsts; ++i, addr += 4)
  {
    u32 op = 0;
    if (!CIR_TryReadGuestU32(addr, &op))
    {
      char miss[64];
      snprintf(miss, sizeof(miss), "        0x%08x: <unreadable>\n", addr);
      out << miss;
      break;
    }
    const std::string text = Common::GekkoDisassembler::Disassemble(op, addr);
    char line[160];
    snprintf(line, sizeof(line), "        0x%08x: 0x%08x  %s\n", addr, op, text.c_str());
    out << line;
    if (CIR_IsBlockTerminator(op))
      break;
  }
}
}  // namespace

namespace CIRProfiler
{
[[gnu::cold]] void Reset()
{
  s_block_profile.Clear();
}

[[gnu::cold, gnu::noinline]] std::string BuildHotBlocksReport(u32 top_n)
{
  if (!s_cir_profile)
    return "(CIR profiler off — set Main.Core.CIRProfile=true / icube.cirProfile and reboot game)\n";

  // Snapshot non-empty slots. The table never reallocates, so this read is safe even while the CPU
  // thread keeps writing; we tolerate a slightly inconsistent instant (a perf report, not ledger).
  struct Entry
  {
    u32 pc;
    u64 runs;
    u64 cycles;
  };
  std::vector<Entry> entries;
  const u64 grand_cycles = s_block_profile.grand_total_cycles;
  if (s_block_profile.slots.empty() || grand_cycles == 0)
    return "(CIR profiler on, no blocks recorded yet)\n";

  entries.reserve(1024);
  for (const auto& s : s_block_profile.slots)
  {
    if (s.pc != CIRBlockProfile::kEmpty && s.run_count != 0)
      entries.push_back({s.pc, s.run_count, s.total_cycles});
  }
  if (entries.empty())
    return "(CIR profiler on, no blocks recorded yet)\n";

  std::sort(entries.begin(), entries.end(),
            [](const Entry& a, const Entry& b) { return a.cycles > b.cycles; });

  const u32 n = std::min<u32>(top_n, static_cast<u32>(entries.size()));
  std::ostringstream out;
  out << "  unique_blocks=" << entries.size() << " total_block_runs="
      << s_block_profile.grand_total_runs << " total_cycles=" << grand_cycles << "\n";
  out << "  dyn_link_hits=" << s_dyn_hits << " dyn_link_misses=" << s_dyn_misses
      << " (blr/bctr/bcx-fallthrough exits served from the inline cache vs dispatcher)\n";
  // iCube: dyn-link MISS CENSUS. The aggregate rate above does not say WHY the cache misses, and the
  // why picks the fix — see the counter declarations. Only the `pc` column is addressable by a better
  // cache structure.
  if (s_dyn_hits != 0 || s_dyn_misses != 0)
  {
    out << "  -- DYN-LINK MISS CENSUS (profiler-gated) --\n";
    out << "     exit          hits           miss:cold      miss:pc        miss:gen       "
           "miss:flags     hit%\n";
    for (u32 k = 0; k < kCIRDynKinds; ++k)
    {
      const u64 h = s_dyn_hits_by_kind[k];
      const u64* m = s_dyn_miss_by_kind_reason[k];
      const u64 tot = h + m[0] + m[1] + m[2] + m[3];
      if (tot == 0)
        continue;
      char line[224];
      snprintf(line, sizeof(line),
               "     %-12s %14llu %14llu %14llu %14llu %14llu  %5.1f%%\n", CIR_DynExitKindName(k),
               static_cast<unsigned long long>(h), static_cast<unsigned long long>(m[0]),
               static_cast<unsigned long long>(m[1]), static_cast<unsigned long long>(m[2]),
               static_cast<unsigned long long>(m[3]),
               100.0 * static_cast<double>(h) / static_cast<double>(tot));
      out << line;
    }
    u64 pc_total = 0, gen_total = 0, cold_total = 0;
    for (u32 k = 0; k < kCIRDynKinds; ++k)
    {
      cold_total += s_dyn_miss_by_kind_reason[k][0];
      pc_total += s_dyn_miss_by_kind_reason[k][1];
      gen_total += s_dyn_miss_by_kind_reason[k][2];
    }
    if (s_dyn_target_cache)
    {
      char gl[176];
      snprintf(gl, sizeof(gl),
               "     global target cache: %llu hits (%.1f%% of all hits) - keyed by target pc, not by "
               "exit site\n",
               static_cast<unsigned long long>(s_dyn_global_hits),
               100.0 * static_cast<double>(s_dyn_global_hits) /
                   static_cast<double>(s_dyn_hits != 0 ? s_dyn_hits : 1));
      out << gl;
    }
    const double dm = static_cast<double>(s_dyn_misses != 0 ? s_dyn_misses : 1);
    char sum[256];
    snprintf(sum, sizeof(sum),
             "     of all misses: cold %.1f%%  pc-changed %.1f%%  generation %.1f%%  "
             "(only pc-changed is fixable by a better cache)\n",
             100.0 * static_cast<double>(cold_total) / dm,
             100.0 * static_cast<double>(pc_total) / dm,
             100.0 * static_cast<double>(gen_total) / dm);
    out << sum;
  }
  out << "  gp_fused_emitted=" << s_gp_fused_emitted << " gp_fused_runs=" << s_gp_fused_runs
      << " gp_fused_pairs=" << s_gp_fused_pairs << " gp_fused_fallbacks=" << s_gp_fused_fallbacks
      << " (gather-pipe copy fusion; the %cyc column CANNOT show this — it is static guest cycles)\n";
  out << Interpreter::BuildPsNeonReport();

  // iCube: DISPATCH CLASS DENSITY — the dynamic instruction mix, weighted by each block's run-count, so
  // it reflects what the CPU actually EXECUTES (not static code size). The FP load/store, FP arithmetic,
  // and paired-single classes go through the generic Interpret<> trampoline (an extra indirect call per
  // op vs the specialized direct jump-table); their combined % is the headroom a FP specialization /
  // fusion pass could remove from the per-op dispatch cost. Pair this with the Instruments self-time of
  // ExecuteOneBlock: if FP+PS is a large share AND self-time is high, the per-op call tax is the sink.
  {
    u64 class_runs[static_cast<int>(CIRDispClass::COUNT)] = {};
    u64 total_runs = 0;
    static CIRCensus census;  // report-time only; reset per report
    census = CIRCensus{};
    for (const auto& e : entries)
      CIR_AccumulateBlockClasses(e.pc, e.runs, class_runs, &total_runs, &census);
    if (total_runs != 0)
    {
      out << "  -- DISPATCH CLASS DENSITY (dynamic, run-count weighted) --\n";
      for (int c = 0; c < static_cast<int>(CIRDispClass::COUNT); ++c)
      {
        const double pct = 100.0 * static_cast<double>(class_runs[c]) / static_cast<double>(total_runs);
        char line[96];
        snprintf(line, sizeof(line), "     %-30s %14llu  %5.1f%%\n", CIR_DispClassName(CIRDispClass(c)),
                 static_cast<unsigned long long>(class_runs[c]), pct);
        out << line;
      }
      const u64 generic_fp_ps = class_runs[static_cast<int>(CIRDispClass::FpLoadStore)] +
                                class_runs[static_cast<int>(CIRDispClass::FpArith)] +
                                class_runs[static_cast<int>(CIRDispClass::PairedSingle)];
      const double generic_pct =
          100.0 * static_cast<double>(generic_fp_ps) / static_cast<double>(total_runs);
      char sum[128];
      snprintf(sum, sizeof(sum),
               "     GENERIC FP+PS (2-call tax, specialization/fusion candidates): %.1f%%\n",
               generic_pct);
      out << sum;

      // iCube: PER-OPCODE FP/PS CENSUS (Target B). The line above is a STATIC bucket and overstates the
      // real 2-call tax — see CIR_ResolveDispatchPath. This table is the authoritative version: every
      // FP/PS opcode the game actually executed, with the path the emitter actually chose for it.
      out << "  -- FP/PS PER-OPCODE CENSUS (dynamic, run-count weighted) --\n";
      {
        char fl[192];
        snprintf(fl, sizeof(fl),
                 "     flags: pic_loadstore=%d spec_ops=%d spec_fp_ls=%d spec_psq=%d "
                 "spec_fp_arith=%d (ls_fast=%d)\n",
                 s_pic_loadstore ? 1 : 0, s_specialized_ops ? 1 : 0, s_specialized_fp_ls ? 1 : 0,
                 s_specialized_psq ? 1 : 0, s_specialized_fp_arith ? 1 : 0, s_report_ls_fast ? 1 : 0);
        out << fl;
      }
      // Sort by runs, descending (insertion sort; the table is tiny).
      for (u32 i = 1; i < census.count; ++i)
      {
        CIRCensusRow key = census.rows[i];
        int j = static_cast<int>(i) - 1;
        while (j >= 0 && census.rows[j].runs < key.runs)
        {
          census.rows[j + 1] = census.rows[j];
          --j;
        }
        census.rows[j + 1] = key;
      }
      u64 path_runs[3] = {};
      out << "     opcode           path            runs           %all   class\n";
      for (u32 i = 0; i < census.count; ++i)
      {
        const CIRCensusRow& r = census.rows[i];
        path_runs[static_cast<int>(r.path)] += r.runs;
        char line[160];
        snprintf(line, sizeof(line), "     %-16s %-14s %14llu  %5.2f%%  %s\n", r.name,
                 CIR_DispatchPathName(r.path), static_cast<unsigned long long>(r.runs),
                 100.0 * static_cast<double>(r.runs) / static_cast<double>(total_runs),
                 CIR_DispClassName(r.cls));
        out << line;
      }
      char tot[224];
      snprintf(tot, sizeof(tot),
               "     TOTALS  PIC-direct %.2f%%  specialized %.2f%%  GENERIC-2call %.2f%%  "
               "(of all executed instructions)\n",
               100.0 * static_cast<double>(path_runs[0]) / static_cast<double>(total_runs),
               100.0 * static_cast<double>(path_runs[1]) / static_cast<double>(total_runs),
               100.0 * static_cast<double>(path_runs[2]) / static_cast<double>(total_runs));
      out << tot;
      out << "     ^ GENERIC-2call is the ONLY bucket specialization can still remove. An opcode that is\n"
             "       GENERIC while its whitelist flag is off is a FLAG FLIP, not new code; one that is\n"
             "       GENERIC with the flag ON is genuinely missing from the whitelists.\n";
    }
  }

  out << "  rank  entry_pc    runs         cycles        cyc/run   %cyc  hint\n";
  for (u32 i = 0; i < n; ++i)
  {
    const Entry& e = entries[i];
    const double pct = 100.0 * static_cast<double>(e.cycles) / static_cast<double>(grand_cycles);
    const double cyc_per_run =
        e.runs ? static_cast<double>(e.cycles) / static_cast<double>(e.runs) : 0.0;
    // Spin/idle-loop hint the idle detector may have missed: a block that runs a huge number of
    // times for a tiny per-run cycle cost is almost certainly a wait/poll loop. Thresholds are
    // heuristic (Flycast-style): >=50k runs AND <=8 cycles/run.
    const bool is_spin = (e.runs >= 50000 && cyc_per_run <= 8.0);
    const char* hint = is_spin ? "SPIN?" : "";
    char line[160];
    snprintf(line, sizeof(line), "  %4u  0x%08x  %10llu  %12llu  %8.2f  %5.1f  %s\n", i + 1, e.pc,
             static_cast<unsigned long long>(e.runs),
             static_cast<unsigned long long>(e.cycles), cyc_per_run, pct, hint);
    out << line;
    // iCube: for the top 10 ranked blocks (and any flagged SPIN?), append the PPC disassembly of the
    // block so we can classify what the hot/spin code actually does (idle-wait vs memory-heavy vs
    // compute vs dispatch-bound). Report-time only — runs when the user taps Copy State, NOT on the
    // per-block accumulation hot path (which is byte-identical to before this change). Read-only guest
    // memory with full bounds-checking; unreadable words print <unreadable> and never crash the report.
    if (i < 10 || is_spin)
      CIR_AppendBlockDisasm(out, e.pc);
  }
  return std::move(out).str();
}

[[gnu::cold, gnu::noinline]] std::string BuildSliceSampleReport(u32 top_n, u64 min_samples)
{
  const u64 active_n = s_slice_sampler.total_samples.load(std::memory_order_relaxed);
  const u64 idle_n = s_slice_sampler.idle_samples.load(std::memory_order_relaxed);
  if ((active_n + idle_n) * kCIRSliceSampleStride < min_samples)
    return {};

  const u64 active_t = s_slice_sampler.active_ticks.load(std::memory_order_relaxed);
  const u64 idle_t = s_slice_sampler.idle_ticks.load(std::memory_order_relaxed);
  const double ticks_per_ms = CIR_HostCounterTicksPerMs();

  struct SampleEntry
  {
    u32 pc;
    u64 ticks;
  };
  std::vector<SampleEntry> entries;
  entries.reserve(512);
  for (u32 i = 0; i < CIRSliceSampler::kSlots; ++i)
  {
    const u32 pc = s_slice_sampler.slots[i].pc.load(std::memory_order_acquire);
    if (pc == CIRSliceSampler::kEmpty)
      continue;
    const u64 ticks = s_slice_sampler.slots[i].ticks.load(std::memory_order_relaxed);
    if (ticks > 0)
      entries.push_back(SampleEntry{pc, ticks});
  }
  if (entries.empty() && idle_n == 0)
    return {};

  std::sort(entries.begin(), entries.end(),
            [](const SampleEntry& a, const SampleEntry& b) { return a.ticks > b.ticks; });

  const u64 st_hits = s_store_ff_hits.exchange(0, std::memory_order_relaxed);
  const u64 st_iters = s_store_ff_iters.exchange(0, std::memory_order_relaxed);
  const u64 cp_hits = s_copy_ff_hits.exchange(0, std::memory_order_relaxed);
  const u64 cp_iters = s_copy_ff_iters.exchange(0, std::memory_order_relaxed);
  const u64 gp_hits = s_gp_fuse_hits.exchange(0, std::memory_order_relaxed);
  const u64 gp_pairs = s_gp_fuse_pairs.exchange(0, std::memory_order_relaxed);
  const u64 gp_fb = s_gp_fuse_fallbacks.exchange(0, std::memory_order_relaxed);

  u64 class_runs[static_cast<int>(CIRDispClass::COUNT)] = {};
  u64 class_total = 0;
  const u32 mix_n = std::min<u32>(static_cast<u32>(entries.size()), 32u);
  for (u32 i = 0; i < mix_n; ++i)
    CIR_AccumulateBlockClasses(entries[i].pc, entries[i].ticks, class_runs, &class_total, nullptr);

  std::ostringstream out;
  char hdr[384];
  snprintf(hdr, sizeof(hdr),
           "active_ms=%.1f(n=%llu) idle_ms=%.1f(n=%llu) uniq=%zu store_ff=%llu/%llu "
           "copy_ff=%llu/%llu gp_fuse=%llu/%llu(fb=%llu)",
           static_cast<double>(active_t) / ticks_per_ms, static_cast<unsigned long long>(active_n),
           static_cast<double>(idle_t) / ticks_per_ms, static_cast<unsigned long long>(idle_n),
           entries.size(), static_cast<unsigned long long>(st_hits),
           static_cast<unsigned long long>(st_iters), static_cast<unsigned long long>(cp_hits),
           static_cast<unsigned long long>(cp_iters), static_cast<unsigned long long>(gp_hits),
           static_cast<unsigned long long>(gp_pairs), static_cast<unsigned long long>(gp_fb));
  out << hdr;
  if (class_total > 0)
  {
    const double d = static_cast<double>(class_total);
    char mix[192];
    snprintf(mix, sizeof(mix),
             " mix[iALU=%.1f%% iLS=%.1f%% fLS=%.1f%% fAr=%.1f%% PS=%.1f%% br=%.1f%%]",
             100.0 * class_runs[0] / d, 100.0 * class_runs[1] / d, 100.0 * class_runs[2] / d,
             100.0 * class_runs[3] / d, 100.0 * class_runs[4] / d, 100.0 * class_runs[5] / d);
    out << mix;
  }

  const double denom_ticks = active_t > 0 ? static_cast<double>(active_t) : 1.0;
  const u32 show_n = std::min<u32>(static_cast<u32>(entries.size()), top_n);
  for (u32 i = 0; i < show_n; ++i)
  {
    const auto& e = entries[i];
    char item[96];
    snprintf(item, sizeof(item), " | #%u 0x%08x=%.1f%%(%.1fms):", i + 1, e.pc,
             100.0 * static_cast<double>(e.ticks) / denom_ticks,
             static_cast<double>(e.ticks) / ticks_per_ms);
    out << item;
    u32 addr = e.pc;
    for (u32 k = 0; k < 5; ++k, addr += 4)
    {
      u32 word = 0;
      if (!CIR_TryReadGuestU32(addr, &word))
        break;
      std::string dis = Common::GekkoDisassembler::Disassemble(word, addr);
      for (char& ch : dis)
      {
        if (ch == '\t' || ch == '\n' || ch == '\r')
          ch = ' ';
      }
      if (k > 0)
        out << ';';
      out << dis;
      if (CIR_IsBlockTerminator(word))
        break;
    }
  }
  s_slice_sampler.reset_requested.store(true, std::memory_order_release);
  return std::move(out).str();
}
}  // namespace CIRProfiler

// iCube: counted-store-loop (memset) recognizer (MAIN_CIR_STORE_LOOP_FF). Result of scanning a built
// CIR block for the EXACT memset shape. matched==false leaves the block untouched (normal per-store).
namespace
{
struct StoreLoopMatch
{
  bool matched = false;
  u32 reg_s = 0;       // value-source GPR (stb/stbu/stw/stwu rS)
  u32 reg_b = 0;       // base GPR (store base + addi/update target); rB != 0, rB != rS
  u32 stride = 0;      // bytes per iteration == M * elem_size
  u16 elem_size = 1;   // 1 (stb/stbu) or 4 (stw/stwu)
  s16 first_offset = 0;  // 0 for addi form, elem_size for pre-decremented update form
};

// RewindBox CIR+: recognize counted memset/word-fill self-loops (both iCube's M*stb+addi+bdnz AND
// Metrowerks/Wii-SDK __fill_mem shapes: M*stw+addi+bdnz, stbu/stwu+bdnz, and unrolled stw+stwu+bdnz).
static StoreLoopMatch RecognizeStoreLoop(const PPCAnalyst::CodeOp* code, u32 num_insts, u32 block_start)
{
  StoreLoopMatch m;
  // Minimum is 2 instructions (stbu/stwu + bdnz) or 3 (stb/stw + addi + bdnz).
  if (num_insts < 2)
    return m;

  // --- Terminator must be a plain bdnz self-loop (decrement CTR, branch if CTR!=0, NO condition). ---
  const PPCAnalyst::CodeOp& br_op = code[num_insts - 1];
  const UGeckoInstruction br = br_op.inst;
  if (br.OPCD != 16 || br.LK != 0)
    return m;
  if ((br.BO & BO_DONT_DECREMENT_FLAG) != 0 || (br.BO & BO_BRANCH_IF_CTR_0) != 0 ||
      (br.BO & BO_DONT_CHECK_CONDITION) == 0)
    return m;
  if (br_op.branchTo != block_start || br_op.regsOut != BitSet32{})
    return m;

  // Determine whether the loop advances rB via a trailing addi or via an update-form last store.
  bool has_addi = false;
  u32 reg_b = 0;
  u32 addi_stride = 0;
  u32 store_count = 0;
  if (num_insts >= 3 && code[num_insts - 2].inst.OPCD == 14)
  {
    const PPCAnalyst::CodeOp& addi_op = code[num_insts - 2];
    const UGeckoInstruction ai = addi_op.inst;
    reg_b = ai.RD;
    if (reg_b == 0 || ai.RA != reg_b || addi_op.regsOut != BitSet32{static_cast<int>(reg_b)})
      return m;
    const s32 s = static_cast<s32>(ai.SIMM_16);
    if (s <= 0)
      return m;
    has_addi = true;
    addi_stride = static_cast<u32>(s);
    store_count = num_insts - 2;
  }
  else
  {
    store_count = num_insts - 1;
  }

  if (store_count == 0 || store_count > 60)
    return m;

  const UGeckoInstruction first_st = code[0].inst;
  u16 elem_size = 0;
  u32 plain_opcd = 0;
  u32 update_opcd = 0;
  if (first_st.OPCD == 38 || first_st.OPCD == 39)
  {
    elem_size = 1;
    plain_opcd = 38;
    update_opcd = 39;
  }
  else if (first_st.OPCD == 36 || first_st.OPCD == 37)
  {
    elem_size = 4;
    plain_opcd = 36;
    update_opcd = 37;
  }
  else
  {
    return m;
  }

  const u32 stride = store_count * elem_size;
  if (has_addi && addi_stride != stride)
    return m;

  const s16 first_offset = has_addi ? 0 : static_cast<s16>(elem_size);
  if (!has_addi)
  {
    reg_b = first_st.RA;
    if (reg_b == 0)
      return m;
  }

  const u32 reg_s = first_st.RS;
  if (reg_s == reg_b)
    return m;

  u64 seen_slots = 0;
  for (u32 i = 0; i < store_count; ++i)
  {
    const UGeckoInstruction st = code[i].inst;
    const bool is_last = (i + 1 == store_count);
    const bool expect_update = !has_addi && is_last;
    if (st.OPCD != (expect_update ? update_opcd : plain_opcd))
      return m;
    if (st.RA != reg_b || st.RS != reg_s)
      return m;
    const s32 off = static_cast<s32>(st.SIMM_16);
    if (expect_update)
    {
      if (off != static_cast<s32>(stride))
        return m;
      if (code[i].regsOut != BitSet32{static_cast<int>(reg_b)})
        return m;
    }
    else
    {
      if (code[i].regsOut != BitSet32{})
        return m;
    }
    const s32 rel = off - first_offset;
    if (rel < 0 || (rel % elem_size) != 0)
      return m;
    const u32 slot = static_cast<u32>(rel / elem_size);
    if (slot >= store_count)
      return m;
    const u64 bit = 1ull << slot;
    if ((seen_slots & bit) != 0)
      return m;
    seen_slots |= bit;
  }
  if (seen_slots != ((store_count >= 64) ? ~0ull : ((1ull << store_count) - 1)))
    return m;

  m.matched = true;
  m.reg_s = reg_s;
  m.reg_b = reg_b;
  m.stride = stride;
  m.elem_size = elem_size;
  m.first_offset = first_offset;
  return m;
}

struct CopyLoopMatch
{
  bool matched = false;
  u32 reg_src = 0;
  u32 reg_dst = 0;
  u32 stride = 0;
  u16 elem_size = 0;     // 1 (lbz/stb), 2 (lhz/sth), 4 (lwz/stw), 8 (lfd/stfd)
  s16 first_offset = 0;  // 0 for addi form, elem_size for pre-decremented update form
  u8 counter_reg = 0xFF;  // 0xFF = CTR (bdnz), 1..31 = GPR (subic. rC, rC, 1; bne)
};

// RewindBox CIR+: recognize counted RAM-to-RAM memcpy loops (Metrowerks __copy_longs_aligned /
// lwzu+stwu+bdnz / lbzu+stbu+bdnz / lhzu+sthu+bdnz / lfdu+stfdu+bdnz / subic.+bne byte/word copies).
static CopyLoopMatch RecognizeCopyLoop(const PPCAnalyst::CodeOp* code, u32 num_insts, u32 block_start)
{
  CopyLoopMatch m;
  if (num_insts < 3)
    return m;

  const PPCAnalyst::CodeOp& br_op = code[num_insts - 1];
  const UGeckoInstruction br = br_op.inst;
  if (br.OPCD != 16 || br.LK != 0)
    return m;
  if (br_op.branchTo != block_start || br_op.regsOut != BitSet32{})
    return m;

  u8 counter_reg = 0xFF;
  u32 tail_end = num_insts - 1;
  const bool is_bdnz = (br.BO & BO_DONT_DECREMENT_FLAG) == 0 &&
                       (br.BO & BO_BRANCH_IF_CTR_0) == 0 &&
                       (br.BO & BO_DONT_CHECK_CONDITION) != 0;
  if (!is_bdnz)
  {
    // Accept `subic. rC, rC, 1; bne cr0 -> block_start` (e.g. MKW 0x80005f4c byte copy loop).
    const bool is_bne_cr0 = (br.BO & BO_DONT_DECREMENT_FLAG) != 0 &&
                            (br.BO & BO_DONT_CHECK_CONDITION) == 0 && (br.BO & 0x08) == 0 &&
                            br.BI == 2;
    if (!is_bne_cr0 || num_insts < 4)
      return m;
    const PPCAnalyst::CodeOp& dec_op = code[num_insts - 2];
    const UGeckoInstruction dec = dec_op.inst;
    if (dec.OPCD != 13 || dec.RD == 0 || dec.RA != dec.RD ||
        static_cast<s16>(dec.SIMM_16) != -1 ||
        dec_op.regsOut != BitSet32{static_cast<int>(dec.RD)})
    {
      return m;
    }
    counter_reg = static_cast<u8>(dec.RD);
    tail_end = num_insts - 2;
  }

  bool has_addis = false;
  u32 addi_r0 = 0;
  u32 addi_r1 = 0;
  u32 addi_stride = 0;
  u32 body_end = tail_end;
  if (tail_end >= 4 && code[tail_end - 1].inst.OPCD == 14 && code[tail_end - 2].inst.OPCD == 14)
  {
    const auto& a0 = code[tail_end - 2];
    const auto& a1 = code[tail_end - 1];
    const s32 s0 = static_cast<s32>(a0.inst.SIMM_16);
    const s32 s1 = static_cast<s32>(a1.inst.SIMM_16);
    if (a0.inst.RD == 0 || a0.inst.RA != a0.inst.RD || a1.inst.RD == 0 || a1.inst.RA != a1.inst.RD ||
        a0.inst.RD == a1.inst.RD || s0 <= 0 || s0 != s1 ||
        (counter_reg != 0xFF && (a0.inst.RD == counter_reg || a1.inst.RD == counter_reg)) ||
        a0.regsOut != BitSet32{static_cast<int>(a0.inst.RD)} ||
        a1.regsOut != BitSet32{static_cast<int>(a1.inst.RD)})
      return m;
    has_addis = true;
    addi_r0 = a0.inst.RD;
    addi_r1 = a1.inst.RD;
    addi_stride = static_cast<u32>(s0);
    body_end = tail_end - 2;
  }

  if (body_end < 2 || (body_end & 1u) != 0)
    return m;
  const u32 pairs = body_end / 2;
  if (pairs == 0 || pairs > 16)
    return m;

  // Classify element width from the first load instruction.
  const UGeckoInstruction first = code[0].inst;
  u16 elem_size = 0;
  u32 ld_plain = 0, ld_upd = 0, st_plain = 0, st_upd = 0;
  switch (first.OPCD)
  {
  case 34: case 35: elem_size = 1; ld_plain = 34; ld_upd = 35; st_plain = 38; st_upd = 39; break;
  case 40: case 41: elem_size = 2; ld_plain = 40; ld_upd = 41; st_plain = 44; st_upd = 45; break;
  case 32: case 33: elem_size = 4; ld_plain = 32; ld_upd = 33; st_plain = 36; st_upd = 37; break;
  case 50: case 51: elem_size = 8; ld_plain = 50; ld_upd = 51; st_plain = 54; st_upd = 55; break;
  default: return m;
  }
  const bool is_fp = (elem_size == 8);
  const u32 stride = pairs * elem_size;
  if (has_addis && addi_stride != stride)
    return m;
  const s16 first_offset = has_addis ? 0 : static_cast<s16>(elem_size);

  u32 reg_src = 0;
  u32 reg_dst = 0;
  bool src_updated = false;
  bool dst_updated = false;
  u32 seen_loads = 0;
  u32 seen_stores = 0;
  s32 reg_slot[32];
  for (int r = 0; r < 32; ++r)
    reg_slot[r] = -1;

  for (u32 i = 0; i < body_end; ++i)
  {
    const UGeckoInstruction ins = code[i].inst;
    const bool is_load = (ins.OPCD == ld_plain || ins.OPCD == ld_upd);
    const bool is_store = (ins.OPCD == st_plain || ins.OPCD == st_upd);
    if (!is_load && !is_store)
      return m;
    const bool is_upd = (ins.OPCD == ld_upd || ins.OPCD == st_upd);
    if (has_addis && is_upd)
      return m;

    const u32 base_reg = ins.RA;
    if (base_reg == 0)
      return m;
    const s32 off = static_cast<s32>(ins.SIMM_16);
    const s32 rel = off - first_offset;
    if (rel < 0 || (rel % elem_size) != 0)
      return m;
    const u32 slot = static_cast<u32>(rel / elem_size);
    if (slot >= pairs)
      return m;

    if (is_load)
    {
      if (reg_src == 0)
        reg_src = base_reg;
      else if (base_reg != reg_src)
        return m;
      if (src_updated)
        return m;
      if (is_upd)
      {
        if (off != static_cast<s32>(stride))
          return m;
        src_updated = true;
      }
      const u32 rt = ins.RD;
      if (!is_fp &&
          (rt == reg_src || (reg_dst != 0 && rt == reg_dst) ||
           (counter_reg != 0xFF && rt == counter_reg)))
        return m;
      const u32 bit = 1u << slot;
      if ((seen_loads & bit) != 0)
        return m;
      seen_loads |= bit;
      reg_slot[rt] = static_cast<s32>(slot);
    }
    else
    {
      if (reg_dst == 0)
      {
        reg_dst = base_reg;
        if (reg_dst == reg_src)
          return m;
        // Reject if any earlier integer load already clobbered reg_dst.
        if (!is_fp && reg_slot[reg_dst] >= 0)
          return m;
      }
      else if (base_reg != reg_dst)
      {
        return m;
      }
      if (dst_updated)
        return m;
      if (is_upd)
      {
        if (off != static_cast<s32>(stride))
          return m;
        dst_updated = true;
      }
      const u32 rs = ins.RS;
      if (reg_slot[rs] != static_cast<s32>(slot))
        return m;
      const u32 bit = 1u << slot;
      if ((seen_stores & bit) != 0)
        return m;
      seen_stores |= bit;
    }
  }

  const u32 full_mask = (1u << pairs) - 1u;
  if (reg_src == 0 || reg_dst == 0 || reg_src == reg_dst)
    return m;
  if (counter_reg != 0xFF && (reg_src == counter_reg || reg_dst == counter_reg))
    return m;
  if (seen_loads != full_mask || seen_stores != full_mask)
    return m;
  if (has_addis)
  {
    if (!((addi_r0 == reg_src && addi_r1 == reg_dst) ||
          (addi_r0 == reg_dst && addi_r1 == reg_src)))
      return m;
  }
  else
  {
    if (!src_updated || !dst_updated)
      return m;
  }

  m.matched = true;
  m.reg_src = reg_src;
  m.reg_dst = reg_dst;
  m.stride = stride;
  m.elem_size = elem_size;
  m.first_offset = first_offset;
  m.counter_reg = counter_reg;
  return m;
}
}  // namespace

// iCube: cache-management loop fast-forward recognizer (MAIN_CIR_CACHE_LOOP_FF). Result of scanning a
// built CIR block for the EXACT per-line cache-invalidation shape. matched==false leaves the block
// untouched (normal per-op dispatch).
namespace
{
struct CacheLoopMatch
{
  bool matched = false;
  // X-form subopcode of the cache op (dcbst=54, dcbf=86, dcbi=470). Kept as a plain u32 here (this free
  // function has no access to the private nested CacheLoopFlushOperands::CacheOp); DoJit converts it to
  // the enum at the emission site. The subopcode VALUES are the enum values (see CacheLoopFlushOperands).
  u32 sub = 0;
  u32 reg_b = 0;   // EA-base GPR (dcbX rB + addi target); rB != 0
  u32 stride = 0;  // bytes per iteration == addi immediate (STRIDE > 0)
};

// X-form subopcodes recognized as cache-management ops. Local copies of the
// CacheLoopFlushOperands::CacheOp values (which are private to CachedInterpreter); the values are the
// architectural subopcodes, so they are stable.
static constexpr u32 kSubDcbst = 54;
static constexpr u32 kSubDcbf = 86;
static constexpr u32 kSubDcbi = 470;

// Recognize EXACTLY a 3-instruction CTR self-loop: `dcbX 0,rB` (one of dcbf/dcbi/dcbst, rA==0 form),
// then `addi rB,rB,STRIDE` (STRIDE > 0), then a `bdnz` self-loop back to block start. rB loop-invariant
// except for that one addi; the dcbX writes no GPR/CR, the bdnz writes only CTR. Anything not matching =>
// matched=false. As conservative as RecognizeStoreLoop: every deviation bails.
//
// We require the dcbX's rA==0 form (the common `dcbX 0,rB` the hot Chibi-Robo blocks use), so the
// effective address is exactly gpr[rB] (Helper_Get_EA_X with RA==0) and the per-line addresses are
// gpr[rB] + i*STRIDE. Bailing on rA!=0 keeps the EA single-register and the advance unambiguous.
static CacheLoopMatch RecognizeCacheLoop(const PPCAnalyst::CodeOp* code, u32 num_insts, u32 block_start)
{
  CacheLoopMatch m;
  // Exactly dcbX + addi + bdnz = 3 instructions, no more, no fewer.
  if (num_insts != 3)
    return m;

  const PPCAnalyst::CodeOp& cache_op = code[0];
  const PPCAnalyst::CodeOp& addi_op = code[1];
  const PPCAnalyst::CodeOp& br_op = code[2];

  // --- Cache op must be dcbf/dcbi/dcbst: X-form, primary opcode 31, subopcode {54,86,470}. ---
  const UGeckoInstruction ci = cache_op.inst;
  if (ci.OPCD != 31)
    return m;
  const u32 sub = ci.SUBOP10;  // bits 1..10
  if (sub != kSubDcbst && sub != kSubDcbf && sub != kSubDcbi)
    return m;
  // Require the rA==0 form so EA == gpr[rB] exactly (Helper_Get_EA_X). The RA field of an X-form dcbX
  // is the high half of the 5-bit register pair; for dcbX the architectural EA base is (rA?gpr[rA]:0)+
  // gpr[rB]. rA!=0 would mean a two-register EA — bail (conservative; the hot blocks are all dcbX 0,rB).
  if (ci.RA != 0)
    return m;
  const u32 reg_b = ci.RB;
  if (reg_b == 0)  // rB==0 would make EA constant (no advancing base) — not the loop shape we fuse
    return m;

  // --- Terminator must be a plain bdnz self-loop (decrement CTR, branch if CTR!=0, NO condition). ---
  const UGeckoInstruction br = br_op.inst;
  if (br.OPCD != 16)  // bcx
    return m;
  if (br.LK != 0)  // bdnzl writes LR — not loop-invariant
    return m;
  // BO = decrement (clear DONT_DECREMENT), branch-if-CTR!=0 (clear BRANCH_IF_CTR_0), don't-check-cond
  // (set DONT_CHECK_CONDITION). Excludes bdz / bdnzt / bdnzf / plain conditional branches.
  if ((br.BO & BO_DONT_DECREMENT_FLAG) != 0)
    return m;
  if ((br.BO & BO_BRANCH_IF_CTR_0) != 0)
    return m;
  if ((br.BO & BO_DONT_CHECK_CONDITION) == 0)
    return m;
  if (br_op.branchTo != block_start)  // must loop back to the dcbX
    return m;

  // --- addi rB,rB,STRIDE : OPCD 14, RA==RD==reg_b (in-place increment of the EA base), STRIDE > 0. ---
  const UGeckoInstruction ai = addi_op.inst;
  if (ai.OPCD != 14)  // addi/li
    return m;
  if (ai.RD != reg_b)  // addi target must be the EA base register
    return m;
  if (ai.RA != reg_b)  // must read+write the SAME base register (RA==0 would be "li", not an increment)
    return m;
  const s32 stride = static_cast<s32>(ai.SIMM_16);
  if (stride <= 0)  // stride must be a positive forward step
    return m;

  // Loop-invariance: the ONLY GPR written anywhere in the block is rB, and only by that one addi. The
  // dcbX writes no GPR (FL_IN_A0B|FL_LOADSTORE, no FL_OUT, no FL_SET_CR) and no CR; the bdnz writes only
  // CTR. Verify via regsOut/crOut (the analyzer's per-op write sets).
  if (cache_op.regsOut != BitSet32{})  // dcbX writes no GPR
    return m;
  if (cache_op.crOut != BitSet8{})  // dcbX writes no CR
    return m;
  if (addi_op.regsOut != BitSet32{static_cast<int>(reg_b)})  // addi writes exactly rB
    return m;
  if (br_op.regsOut != BitSet32{})  // bdnz writes no GPR
    return m;

  m.matched = true;
  m.sub = sub;
  m.reg_b = reg_b;
  m.stride = static_cast<u32>(stride);
  return m;
}
}  // namespace

// iCube: emit-time mapping from an instruction to its direct-pointer handler. nullopt = not covered
// (stays on the generic / specialized paths). rA == 0 forms are left out so the handlers never test
// for it (dcbz excepted, see LoadStoreFast).
namespace
{
[[gnu::cold, gnu::noinline]] std::optional<CI_LoadStoreForm> CI_ClassifyLoadStore(UGeckoInstruction inst)
{
  std::optional<CI_LoadStoreForm> form;
  // clang-format off
  switch (inst.OPCD)
  {
  case 32: form = {CIMemKind::LWZ, false, false}; break;
  case 33: form = {CIMemKind::LWZ, false, true}; break;
  case 34: form = {CIMemKind::LBZ, false, false}; break;
  case 35: form = {CIMemKind::LBZ, false, true}; break;
  case 36: form = {CIMemKind::STW, false, false}; break;
  case 37: form = {CIMemKind::STW, false, true}; break;
  case 38: form = {CIMemKind::STB, false, false}; break;
  case 39: form = {CIMemKind::STB, false, true}; break;
  case 40: form = {CIMemKind::LHZ, false, false}; break;
  case 41: form = {CIMemKind::LHZ, false, true}; break;
  case 42: form = {CIMemKind::LHA, false, false}; break;
  case 43: form = {CIMemKind::LHA, false, true}; break;
  case 44: form = {CIMemKind::STH, false, false}; break;
  case 45: form = {CIMemKind::STH, false, true}; break;
  case 46: form = {CIMemKind::LMW, false, false}; break;
  case 47: form = {CIMemKind::STMW, false, false}; break;
  case 48: form = {CIMemKind::LFS, false, false}; break;
  case 49: form = {CIMemKind::LFS, false, true}; break;
  case 50: form = {CIMemKind::LFD, false, false}; break;
  case 51: form = {CIMemKind::LFD, false, true}; break;
  case 52: form = {CIMemKind::STFS, false, false}; break;
  case 53: form = {CIMemKind::STFS, false, true}; break;
  case 54: form = {CIMemKind::STFD, false, false}; break;
  case 55: form = {CIMemKind::STFD, false, true}; break;
  case 56: form = {CIMemKind::PSQL, false, false}; break;
  case 57: form = {CIMemKind::PSQL, false, true}; break;
  case 60: form = {CIMemKind::PSQST, false, false}; break;
  case 61: form = {CIMemKind::PSQST, false, true}; break;
  case 4:
  {
    // The indexed psq forms decode on a 6-bit sub-opcode; ask the interpreter's own table.
    const auto func = Interpreter::GetInterpreterOp(inst);
    if (func == Interpreter::psq_lx) form = {CIMemKind::PSQL, true, false};
    else if (func == Interpreter::psq_lux) form = {CIMemKind::PSQL, true, true};
    else if (func == Interpreter::psq_stx) form = {CIMemKind::PSQST, true, false};
    else if (func == Interpreter::psq_stux) form = {CIMemKind::PSQST, true, true};
    break;
  }
  case 31:
    switch (inst.SUBOP10)
    {
    case 23: form = {CIMemKind::LWZ, true, false}; break;
    case 55: form = {CIMemKind::LWZ, true, true}; break;
    case 87: form = {CIMemKind::LBZ, true, false}; break;
    case 119: form = {CIMemKind::LBZ, true, true}; break;
    case 279: form = {CIMemKind::LHZ, true, false}; break;
    case 311: form = {CIMemKind::LHZ, true, true}; break;
    case 343: form = {CIMemKind::LHA, true, false}; break;
    case 375: form = {CIMemKind::LHA, true, true}; break;
    case 151: form = {CIMemKind::STW, true, false}; break;
    case 183: form = {CIMemKind::STW, true, true}; break;
    case 215: form = {CIMemKind::STB, true, false}; break;
    case 247: form = {CIMemKind::STB, true, true}; break;
    case 407: form = {CIMemKind::STH, true, false}; break;
    case 439: form = {CIMemKind::STH, true, true}; break;
    case 534: form = {CIMemKind::LWBR, true, false}; break;
    case 790: form = {CIMemKind::LHBR, true, false}; break;
    case 662: form = {CIMemKind::STWBR, true, false}; break;
    case 918: form = {CIMemKind::STHBR, true, false}; break;
    case 535: form = {CIMemKind::LFS, true, false}; break;
    case 567: form = {CIMemKind::LFS, true, true}; break;
    case 599: form = {CIMemKind::LFD, true, false}; break;
    case 631: form = {CIMemKind::LFD, true, true}; break;
    case 663: form = {CIMemKind::STFS, true, false}; break;
    case 695: form = {CIMemKind::STFS, true, true}; break;
    case 727: form = {CIMemKind::STFD, true, false}; break;
    case 759: form = {CIMemKind::STFD, true, true}; break;
    case 983: form = {CIMemKind::STFIW, true, false}; break;
    case 1014: form = {CIMemKind::DCBZ, true, false}; break;
    default: break;
    }
    break;
  default:
    break;
  }
  // clang-format on
  if (form && inst.RA == 0 && form->kind != CIMemKind::DCBZ)
    return std::nullopt;
  return form;
}
}  // namespace

[[gnu::cold]] bool CachedInterpreter::Init()
{
  if (!CheckValidity())
    return false;

  // RewindBox iOS: CIR direct-pointer load/store resolves guest pages via Memory's 128 KiB
  // BAT page tables (GetLogicalPageMappingsBase()), not the 4 GiB fastmem virtual arena.
  // Skipping InitFastmemArena() avoids unnecessary virtual reservation on stock iOS without JIT.
  RefreshConfig();
  s_pic_loadstore = Config::Get(Config::MAIN_CIR_PIC_LOADSTORE);
  {
    auto& memory = m_system.GetMemory();
    s_logical_pages = reinterpret_cast<const void* const*>(memory.GetLogicalPageMappingsBase());
    s_dbat_table = &m_system.GetMMU().GetDBATTable();
    s_gpfifo = &m_system.GetGPFifo();
    s_low_dcbz_hack = Config::Get(Config::MAIN_LOW_DCBZ_HACK);
    s_interpreter = &m_system.GetInterpreter();
  }
  s_mem_microops = Config::Get(Config::MAIN_CIR_MEM_MICROOPS);
  s_long_blocks = Config::Get(Config::MAIN_CIR_LONG_BLOCKS);
  s_micro_pairs = Config::Get(Config::MAIN_CIR_MICRO_PAIRS);
  s_gp_copy_fusion = Config::Get(Config::MAIN_CIR_GP_COPY_FUSION);
  s_chain_links = Config::Get(Config::MAIN_CIR_RECORD_CHAINING);
  SetChainingEnabled(s_chain_links);
  SetChainBreakCallback(AnyCallback{ChainBreak});
  s_specialized_ops = Config::Get(Config::MAIN_CIR_SPECIALIZED_OPS);
  s_specialized_ops_validate = Config::Get(Config::MAIN_CIR_SPECIALIZED_OPS_VALIDATE);
  // iCube: FP load/store specialization (default OFF; independent A/B toggle). Read once at codegen time.
  // When off the FP-LS emit branch is never taken, so the callback stream is byte-identical to baseline.
  // Reuses s_specialized_ops_validate for its single-run validation (no separate FP-LS validate flag).
  s_specialized_fp_ls = Config::Get(Config::MAIN_CIR_SPECIALIZED_FP_LS);
  // iCube: psq load/store DISPATCH specialization (default OFF; independent A/B toggle). Read once at codegen
  // time. When off the psq emit branch is never taken, so the callback stream is byte-identical to baseline.
  // Reuses s_specialized_ops_validate for its single-run validation (no separate psq validate flag).
  // ORTHOGONAL to MAIN_CIR_PSQ_FASTPATH (a compute opt inside the handler) — this only changes the call.
  s_specialized_psq = Config::Get(Config::MAIN_CIR_SPECIALIZED_PSQ);
  // iCube: FP + paired-single ARITHMETIC dispatch specialization (default OFF; independent A/B toggle). Read
  // once at codegen time. When off the FP/PS-arith emit branch is never taken, so the callback stream is
  // byte-identical to baseline. Register/FPSCR-only + idempotent => double-run-validate-safe (NOT in
  // IsLoadStoreSpecOp); the double-run check reuses s_specialized_ops_validate (no separate validate read).
  s_specialized_fp_arith = Config::Get(Config::MAIN_CIR_SPECIALIZED_FP_ARITH);
  s_microop_fusion = Config::Get(Config::MAIN_CIR_MICROOP_FUSION);
  s_microop_fusion_validate = Config::Get(Config::MAIN_CIR_MICROOP_FUSION_VALIDATE);
  s_block_linking = Config::Get(Config::MAIN_CIR_BLOCK_LINKING);
  s_block_linking_validate = Config::Get(Config::MAIN_CIR_BLOCK_LINKING_VALIDATE);
  s_validate_instance = s_block_linking_validate ? this : nullptr;
  s_dyn_linking = s_block_linking && Config::Get(Config::MAIN_CIR_DYN_LINKING);
  s_dyn_fill_slot = nullptr;
  s_ras_fill_slot = nullptr;
  s_ras_fill_pc = 0;
  s_ras_fill_flags = 0;
  s_ras_sp = 0;
  std::memset(s_ras, 0, sizeof(s_ras));
  ++s_dyn_generation;
  s_dyn_target_cache = Config::Get(Config::MAIN_CIR_DYN_TARGET_CACHE);
  std::memset(s_target_cache, 0, sizeof(s_target_cache));
  s_dyn_global_hits = 0;
  s_dyn_hits = 0;
  s_dyn_misses = 0;
  std::memset(s_dyn_hits_by_kind, 0, sizeof(s_dyn_hits_by_kind));
  std::memset(s_dyn_miss_by_kind_reason, 0, sizeof(s_dyn_miss_by_kind_reason));
  s_gp_fused_emitted = 0;
  s_gp_fused_runs = 0;
  s_gp_fused_pairs = 0;
  s_gp_fused_fallbacks = 0;
  // iCube: default false (no hints; the fast state). Flip ON only to A/B the +33%-by-removal finding.
  s_prefetch_enabled = Config::Get(Config::MAIN_CACHED_INTERPRETER_PREFETCH);
  // iCube Phase-0 gate-0 secondary knobs (default 0 = inert). Lazily allocate the thrash scratch only
  // when the knob is on, so the off path adds zero footprint. Process-lifetime; intentionally not freed.
  s_tape_prefetch_dist = Config::Get(Config::MAIN_CIR_TAPE_PREFETCH_DIST);
  s_tape_thrash_stride = Config::Get(Config::MAIN_CIR_TAPE_THRASH_STRIDE);
  if (s_tape_thrash_stride > 0 && s_tape_thrash_scratch == nullptr)
    s_tape_thrash_scratch = new u8[CIR_THRASH_SCRATCH_SIZE]();
  // iCube: hot-block profiler (default OFF). Read once; clear counters so each game boot starts fresh.
  // When ON, allocate the slot table HERE (before emulation starts, before any cross-thread report
  // read can fire) rather than lazily on the first Record() on the CPU thread — closes the (tiny)
  // race window between the first-block allocation and a Copy-State reader.
  s_cir_profile = Config::Get(Config::MAIN_CIR_PROFILE);
  s_link_instrumented = s_cir_profile || s_block_linking_validate;
  // iCube: dead CR-flag elimination (default OFF). Read once at codegen time. When off DoJit never clears
  // an Rc bit, so the emitted stream is byte-identical to the flag-off baseline.
  s_dead_flag_elim = Config::Get(Config::MAIN_CIR_DEAD_FLAG_ELIM);
  s_dead_flag_elim_validate = Config::Get(Config::MAIN_CIR_DEAD_FLAG_ELIM_VALIDATE);
  // iCube: dead-FPRF elimination (default OFF). Read once at codegen time. When off DoJit never wraps an
  // FP op, so the emitted stream is byte-identical to the flag-off baseline and the hint is never set.
  s_dead_fprf_elim = Config::Get(Config::MAIN_CIR_DEAD_FPRF_ELIM);
  s_dead_fprf_elim_validate = Config::Get(Config::MAIN_CIR_DEAD_FPRF_ELIM_VALIDATE);
  // iCube: psq FLOAT fast-path (default OFF). Read once here and stashed via the PowerPC accessors so the
  // generic psq Helper_Dequantize/Helper_Quantize handlers can consult them per-execution without a
  // Config::Get on the hot path. When off the handlers run only the unchanged generic switch.
  PowerPC::SetPsqFastpathEnabled(Config::Get(Config::MAIN_CIR_PSQ_FASTPATH));
  PowerPC::SetPsqFastpathValidate(Config::Get(Config::MAIN_CIR_PSQ_FASTPATH_VALIDATE));
  // iCube: refresh the shared NEON paired-single fast-path flags per game-boot (the handlers live in
  // Interpreter_Paired.cpp and are reached from the CIR's Interpret dispatch). Previously read once per
  // app process via a function-local static, so the toggle appeared inert until a full app restart.
  Interpreter::RefreshNeonPairedConfig();
  s_ps_neon_direct = Config::Get(Config::MAIN_CIR_PS_NEON) &&
                     !Config::Get(Config::MAIN_CIR_PS_NEON_VALIDATE) && !s_cir_profile;
  s_accurate_nans = m_accurate_nans || Config::Get(Config::MAIN_ACCURATE_NANS) ||
                    jo.fp_exceptions || jo.div_by_zero_exceptions ||
                    Config::Get(Config::MAIN_CIR_PS_NEON_VALIDATE) ||
                    Config::Get(Config::MAIN_CIR_SPECIALIZED_FP_ARITH_VALIDATE);
  s_accurate_fprf = m_fprf || Config::Get(Config::MAIN_FPRF) || s_dead_fprf_elim_validate ||
                    jo.fp_exceptions;
  // iCube: counted-store-loop (memset) fast-path (default OFF). Read once. Capture the MMU/Memory/
  // JitInterface handles for the StoreLoopFill static callback ONLY when the feature is on, so the
  // flag-off path leaves them null and is byte-identical to baseline. One-per-System, set at boot.
  s_store_loop_ff = Config::Get(Config::MAIN_CIR_STORE_LOOP_FF);
  s_store_loop_ff_validate = Config::Get(Config::MAIN_CIR_STORE_LOOP_FF_VALIDATE);
  s_store_loop_mmu = s_store_loop_ff ? &m_system.GetMMU() : nullptr;
  s_store_loop_memory = s_store_loop_ff ? &m_system.GetMemory() : nullptr;
  s_store_loop_jit = s_store_loop_ff ? &m_system.GetJitInterface() : nullptr;
  // iCube: cache-management loop fast-forward (default OFF). Read once. Capture the JitInterface handle
  // for the CacheLoopFlush static callback ONLY when the feature is on, so the flag-off path leaves it
  // null and is byte-identical to baseline. This path touches no guest memory (only ICache lines), so
  // it needs no MMU/Memory handle. One-per-System, set at boot.
  s_cache_loop_ff = Config::Get(Config::MAIN_CIR_CACHE_LOOP_FF);
  s_cache_loop_ff_validate = Config::Get(Config::MAIN_CIR_CACHE_LOOP_FF_VALIDATE);
  s_cache_loop_jit = s_cache_loop_ff ? &m_system.GetJitInterface() : nullptr;
  s_block_profile.Clear();
  if (s_cir_profile)
    s_block_profile.EnsureAllocated();
  s_slice_sampler.Clear();
  s_slice_sampler.reset_requested.store(false, std::memory_order_relaxed);
  s_slice_sample_counter = 0;
  s_store_ff_hits.store(0, std::memory_order_relaxed);
  s_store_ff_iters.store(0, std::memory_order_relaxed);
  s_copy_ff_hits.store(0, std::memory_order_relaxed);
  s_copy_ff_iters.store(0, std::memory_order_relaxed);
  s_gp_fuse_hits.store(0, std::memory_order_relaxed);
  s_gp_fuse_pairs.store(0, std::memory_order_relaxed);
  s_gp_fuse_fallbacks.store(0, std::memory_order_relaxed);
  // Capture MemoryManager for report-time disassembly (both Copy-State and zero-cost slice sampler).
  s_profile_memory.store(&m_system.GetMemory(), std::memory_order_release);

  AllocCodeSpace(CODE_SIZE);
  ResetFreeMemoryRanges();

  // iCube: drive upstream link bookkeeping from the flag. When OFF this stays false and the CIR is
  // byte-for-byte the stock 2509 path (no LinkBlock trampolines emitted, FinalizeBlock(block_link=
  // false) records no links). When ON, FinalizeBlock populates links_to/linkData and calls LinkBlock/
  // UnlinkBlock; DestroyBlock unlinks on every block-freeing path (Clear/ErasePhysicalRange/
  // EraseSingleBlock all funnel through it), so a stale rel can never survive a block destruction.
  jo.enableBlocklink = s_block_linking;

  // RewindBox CIR+: track MSR.FP in feature_flags before initializing the block cache so blocks
  // compiled with MSR.FP==1 omit CheckFPUChained completely while MSR.FP==0 blocks stay isolated.
  PowerPC::SetTrackMsrFpFeatureFlag(true);
  PowerPC::RecalculateAllFeatureFlags(m_ppc_state);

  if (!m_block_cache.Init())
  {
    PowerPC::SetTrackMsrFpFeatureFlag(false);
    m_ppc_state.feature_flags =
        static_cast<CPUEmuFeatureFlags>(m_ppc_state.feature_flags & ~FEATURE_FLAG_MSR_FP);
    return false;
  }

  code_block.m_stats = &js.st;
  code_block.m_gpa = &js.gpa;
  code_block.m_fpa = &js.fpa;

  return true;
}

[[gnu::cold]] void CachedInterpreter::Shutdown()
{
  m_block_cache.Shutdown();
  s_logical_pages = nullptr;
  s_dbat_table = nullptr;
  s_gpfifo = nullptr;
  s_interpreter = nullptr;
  s_validate_instance = nullptr;
  s_store_loop_mmu = nullptr;
  s_store_loop_memory = nullptr;
  s_store_loop_jit = nullptr;
  s_cache_loop_jit = nullptr;
  s_profile_memory.store(nullptr, std::memory_order_release);
  PowerPC::SetTrackMsrFpFeatureFlag(false);
  m_ppc_state.feature_flags =
      static_cast<CPUEmuFeatureFlags>(m_ppc_state.feature_flags & ~FEATURE_FLAG_MSR_FP);
  PowerPC::SetPsqFastpathEnabled(false);
  PowerPC::SetPsqFastpathValidate(false);
  PowerPC::SetDeadFPRFElimHint(false);
}

// iCube: the single source of dispatch for specialized ops. Given an already-decoded CirSpecOp `id`,
// the live `ppc_state`, and a SpecializedInterpretOperands `ops`, runs the same per-op handler the
// generic path would have run — but by its compile-time-constant pointer Interpreter::name(...), so
// the call is DIRECT and inlinable (ZERO indirect calls, exactly the property of the prior per-op
// compare-chain). The `switch` lowers to a jump-table: one indirect *branch* (not an indirect call),
// replacing the old chain's 2*N pointer compares. The caller does the write_pc pc/npc writes and the
// return-distance/advancement, so this macro is identical whether invoked inline in ExecuteOneBlock
// or inside the InterpretSpecialized callback — they can never diverge.
#define CIR_SPEC_CASE(name)                                                                        \
  case CirSpecOp::name:                                                                            \
    Interpreter::name(cir_spec_ops.interpreter, cir_spec_ops.inst);                                \
    break;
#define CIR_SPEC_SWITCH(id_expr, ops_expr)                                                         \
  do                                                                                               \
  {                                                                                                \
    const SpecializedInterpretOperands& cir_spec_ops = (ops_expr);                                 \
    switch (id_expr)                                                                                \
    {                                                                                              \
      CIR_SPECIALIZED_OP_LIST(CIR_SPEC_CASE)                                                        \
    default:                                                                                       \
      break;                                                                                       \
    }                                                                                              \
  } while (0)

// iCube: block-linking safety guard. Caps consecutive linked hops per dispatcher entry so an opt-in
// linked chain can never spin unbounded between CoreTiming::Advance() round-trips (the wake-race at a
// high emulated clock). 256 is well above any real static-branch chain length, so the common case
// never trips it; it only bounds the pathological case. Reset point is implicit: linked_hops is a
// local in ExecuteOneBlock, which IS the dispatcher entry, so it is zeroed on every (re-)entry.
// RewindBox CIR+: LinkBlock already exits at every CoreTiming slice boundary (downcount <= 0).
// Raising the hop cap from 256 to 4096 avoids premature mid-slice dispatcher round-trips on tight
// short-block loops while still bounding pathological 1-cycle chains to tens of microseconds.
static constexpr u32 CIR_MAX_LINKED_HOPS = 4096;

void CachedInterpreter::ExecuteOneBlock(const CPU::State* state_ptr)
{
  auto& ppc_state = m_ppc_state;
  const u32 cur_flags = static_cast<u32>(ppc_state.feature_flags);
  const u8* normal_entry = nullptr;
  bool from_target_cache = false;
  // RewindBox CIR+: probe the generation-guarded 2-way target cache inline before calling
  // out-of-line m_block_cache.Dispatch(), eliminating cross-TU dispatch + fast_block_map chases
  // and duplicate s_target_cache lookups on ~99% of CoreTiming slice entries.
  if (s_dyn_target_cache && !IsDebuggingEnabled() && !s_block_linking_validate) [[likely]]
  {
    CIRTargetCacheSet& set = s_target_cache[CIR_TargetCacheIndex(ppc_state.pc)];
    auto& w0 = set.ways[0];
    if (w0.cb != nullptr && w0.pc == ppc_state.pc && w0.generation == s_dyn_generation &&
        w0.flags == cur_flags) [[likely]]
    {
      normal_entry = CIR_TargetEntryPtr(w0, AnyCallback{ChainToNonChainEntry});
      from_target_cache = true;
    }
    else
    {
      auto& w1 = set.ways[1];
      if (w1.cb != nullptr && w1.pc == ppc_state.pc && w1.generation == s_dyn_generation &&
          w1.flags == cur_flags)
      {
        std::swap(w0, w1);
        normal_entry = CIR_TargetEntryPtr(w0, AnyCallback{ChainToNonChainEntry});
        from_target_cache = true;
      }
    }
  }
  if (normal_entry == nullptr)
  {
    normal_entry = m_block_cache.Dispatch();
    if (!normal_entry)
    {
      Jit(ppc_state.pc);
      return;
    }
  }
  // iCube: dynamic-link fill. If the previous block's LinkBlock missed its inline cache it published
  // its slot; the dispatcher has just resolved the successor for the CURRENT pc/feature_flags, so
  // record exactly that pairing. Self-consistent even if an exception moved pc in between: a wrong
  // guess costs one future miss, never a wrong stream. Any DestroyBlock since the miss cleared the
  // slot (BumpDynLinkGeneration), so this can never write into freed tape.
  if (s_dyn_fill_slot != nullptr || s_ras_fill_slot != nullptr ||
      (s_dyn_target_cache && !from_target_cache))
  {
    CIRAnyCallback normal_cb = nullptr;
    const void* normal_payload = nullptr;
    CIR_DecodeDirectEntry(normal_entry, &normal_cb, &normal_payload);

    if (s_dyn_fill_slot != nullptr) [[unlikely]]
    {
      auto* slot = static_cast<LinkBlockOperands*>(s_dyn_fill_slot);
      s_dyn_fill_slot = nullptr;
      const u8* site = reinterpret_cast<const u8*>(slot) - sizeof(AnyCallback);
      slot->dyn.cb = normal_cb;
      slot->dyn.payload = normal_payload;
      slot->dyn.pc = ppc_state.pc;
      slot->dyn.flags = cur_flags;
      slot->dyn.generation = s_dyn_generation;
      slot->dyn.rel = static_cast<s32>(normal_entry - site);
    }
    if (s_ras_fill_slot != nullptr) [[unlikely]]
    {
      CIRDirectTarget* const fill = s_ras_fill_slot;
      s_ras_fill_slot = nullptr;
      if (s_ras_fill_pc == ppc_state.pc && s_ras_fill_flags == cur_flags && normal_cb != nullptr)
      {
        fill->cb = normal_cb;
        fill->payload = normal_payload;
        fill->pc = ppc_state.pc;
        fill->flags = cur_flags;
        fill->generation = s_dyn_generation;
        fill->rel = 0;
      }
    }
    // iCube: fill the GLOBAL indirect-target cache (MAIN_CIR_DYN_TARGET_CACHE) on misses.
    if (s_dyn_target_cache && !from_target_cache)
    {
      const CIRAnyCallback cache_cb =
          (normal_cb != nullptr) ? normal_cb : AnyCallback{ChainToNonChainEntry};
      const void* const cache_payload = (normal_cb != nullptr) ? normal_payload : normal_entry;
      CIRTargetCacheSet& set = s_target_cache[CIR_TargetCacheIndex(ppc_state.pc)];
      auto& w0 = set.ways[0];
      if (w0.cb == cache_cb && w0.payload == cache_payload && w0.pc == ppc_state.pc &&
          w0.generation == s_dyn_generation && w0.flags == cur_flags) [[likely]]
      {
        // Already MRU in way 0 — skip dirtying the cache line.
      }
      else
      {
        auto& w1 = set.ways[1];
        if (w1.cb == cache_cb && w1.payload == cache_payload && w1.pc == ppc_state.pc &&
            w1.generation == s_dyn_generation && w1.flags == cur_flags)
        {
          std::swap(w0, w1);
        }
        else
        {
          w1 = w0;
          w0.pc = ppc_state.pc;
          w0.flags = cur_flags;
          w0.generation = s_dyn_generation;
          w0.cb = cache_cb;
          w0.payload = cache_payload;
        }
      }
    }
  }
  // iCube: block-linking safety guards, reset on each dispatcher entry (this function) and consumed by
  // LinkBlock, which follows links with tail calls the loop below never sees.
  s_linked_hops = 0;
  // iCube: optional register-file prefetch hints (MAIN_CACHED_INTERPRETER_PREFETCH, default OFF). When
  // the flag is off NOTHING is emitted here and the loop is byte-identical to the current fast state.
  // ON re-adds the hints to A/B the "remove-prefetch = +33% on Apple Silicon" finding (expected slower).
#if defined(__GNUC__) || defined(__clang__)
  if (s_prefetch_enabled)
  {
    __builtin_prefetch(&ppc_state.gpr[0], 0, 3);
    __builtin_prefetch(&ppc_state.ps[0], 0, 3);
  }
#endif
  // iCube Phase-0 gate-0 SECONDARY discriminators (default-off; hoisted so the off path pays one
  // predicted-not-taken branch per op and nothing else). Does NOT touch normal_entry/payload advance
  // math, so dispatch correctness and block-linking are untouched.
  const bool tape_instrument = (s_tape_prefetch_dist != 0) || (s_tape_thrash_stride != 0);
  while (true)
  {
    if (tape_instrument) [[unlikely]]
    {
      if (s_tape_prefetch_dist != 0)
        __builtin_prefetch(normal_entry + s_tape_prefetch_dist, 0 /*read*/, 1 /*low temporal*/);
      if (s_tape_thrash_stride != 0 && s_tape_thrash_scratch != nullptr)
      {
        s_tape_thrash_idx = (s_tape_thrash_idx + static_cast<u32>(s_tape_thrash_stride)) &
                            (CIR_THRASH_SCRATCH_SIZE - 1);
        s_tape_thrash_sink = s_tape_thrash_scratch[s_tape_thrash_idx];
      }
    }
    // iCube / RewindBox CIR+: chain-capable records (untagged slot, bit 0 == 0) are by far the
    // most common. Enter the chain and let its records tail-call each other directly; the last one
    // returns the distance from this head record.
    const auto slot = *reinterpret_cast<const std::uintptr_t*>(normal_entry);
    if ((slot & NONCHAIN_TAG) == 0) [[likely]]
    {
      s_chain_base = normal_entry;
      const s32 distance = reinterpret_cast<AnyCallback>(slot)(
          ppc_state, normal_entry + sizeof(AnyCallback), s_logical_pages,
          s_dbat_table ? s_dbat_table->data() : nullptr);
      // 0: the chain reached a LinkBlock that did not follow (slice over, unlinked, guard tripped).
      if (distance == 0)
        break;
      normal_entry += distance;
      continue;
    }
    const auto callback = reinterpret_cast<NonChainCallback>(slot - NONCHAIN_TAG);
    const u8* payload = normal_entry + sizeof(callback);
    // Direct dispatch to the most commonly used callbacks for better performance
    // (Non-terminal generic records are chain-capable now, see InterpretChained; Interpret<false> is
    // no longer emitted.)
    if (callback == std::bit_cast<NonChainCallback>(CallbackCast(Interpret<true>)))
    {
      Interpret<true>(ppc_state, *reinterpret_cast<const InterpretOperands*>(payload));
      normal_entry = payload + sizeof(InterpretOperands);
    }
    else
    {
      // Rare InterpretSpecialized<false/true> fallbacks dispatch directly through their cold
      // standalone callbacks here instead of duplicating a 5.5 KiB CIR_SPEC_SWITCH inline in
      // ExecuteOneBlock, keeping ExecuteOneBlock compact (~0.9 KiB) inside L1I.
      if (const auto distance = callback(ppc_state, payload))
        normal_entry += distance;
      else
        break;
    }
  }
}

void CachedInterpreter::Run()
{
  auto& core_timing = m_system.GetCoreTiming();

  const CPU::State* state_ptr = m_system.GetCPU().GetStatePtr();
  while (*state_ptr == CPU::State::Running)
  {
    // Start new timing slice
    // NOTE: Exceptions may change PC
    core_timing.Advance();

    // Sample 1-in-64 CoreTiming slices (~835 samples/s) to eliminate 98.4% of per-slice
    // cntvct_el0 reads and 128 KiB atomic hash-table probes while preserving unbiased hot blocks.
    const bool sample_slice = ((++s_slice_sample_counter) & (kCIRSliceSampleStride - 1)) == 0;
    u64 slice_t0 = 0;
    if (sample_slice) [[unlikely]]
    {
      if (s_slice_sampler.reset_requested.load(std::memory_order_relaxed) &&
          s_slice_sampler.reset_requested.exchange(false, std::memory_order_acq_rel)) [[unlikely]]
      {
        s_slice_sampler.Clear();
      }
      s_slice_idled = false;
      slice_t0 = CIR_ReadHostCounter();
    }

    do
    {
      ExecuteOneBlock(state_ptr);
    } while (m_ppc_state.downcount > 0 && *state_ptr == CPU::State::Running);

    if (sample_slice) [[unlikely]]
    {
      const u64 slice_dt = (CIR_ReadHostCounter() - slice_t0) * kCIRSliceSampleStride;
      if (s_slice_idled)
        s_slice_sampler.RecordIdle(slice_dt);
      else
        s_slice_sampler.RecordActive(m_ppc_state.pc, slice_dt);
    }
  }
}

void CachedInterpreter::SingleStep()
{
  // Enter new timing slice
  m_system.GetCoreTiming().Advance();
  // iCube: thread the run-state pointer through for the block-linking safety guard (same source Run()
  // uses). On a single step a linked chain cannot form across the one block, so the guard is inert here.
  ExecuteOneBlock(m_system.GetCPU().GetStatePtr());
}

s32 CachedInterpreter::StartProfiledBlock(PowerPC::PowerPCState& ppc_state,
                                          const StartProfiledBlockOperands& operands)
{
  JitBlock::ProfileData::BeginProfiling(operands.profile_data);
  return sizeof(AnyCallback) + sizeof(operands);
}

template <bool profiled>
s32 CachedInterpreter::EndBlock(PowerPC::PowerPCState& ppc_state,
                                const EndBlockOperands<profiled>& operands)
{
  ppc_state.pc = ppc_state.npc;
  ppc_state.downcount -= operands.downcount;
  // iCube WIN#3: only touch the PMC when the game actually configured it (MMCR0/MMCR1 non-zero).
  // Most titles never enable the performance monitor, so this skips the update entirely while
  // staying bit-accurate for the titles that do — strictly better than the old default-off skip flag.
  if (PowerPC::PerformanceMonitorActive(ppc_state))
    PowerPC::UpdatePerformanceMonitor(operands.downcount, operands.num_load_stores,
                                      operands.num_fp_inst, ppc_state);
  // iCube: hot-block profiler (MAIN_CIR_PROFILE, default OFF). Once-per-block, gated on a single
  // predicted-not-taken bool — the per-instruction Interpret<> path is untouched. operands.downcount
  // is the SAME emulated-cycle count already charged to ppc_state.downcount; no new timing.
  if (s_cir_profile) [[unlikely]]
    s_block_profile.Record(operands.entry_pc, operands.downcount);
  if constexpr (profiled)
    JitBlock::ProfileData::EndProfiling(operands.profile_data, operands.downcount);
  return 0;
}

template <>
[[gnu::cold]] s32 CachedInterpreter::EndBlock<true>(PowerPC::PowerPCState& ppc_state,
                                                    const EndBlockOperands<true>& operands)
{
  ppc_state.pc = ppc_state.npc;
  ppc_state.downcount -= operands.downcount;
  if (PowerPC::PerformanceMonitorActive(ppc_state))
    PowerPC::UpdatePerformanceMonitor(operands.downcount, operands.num_load_stores,
                                      operands.num_fp_inst, ppc_state);
  if (s_cir_profile) [[unlikely]]
    s_block_profile.Record(operands.entry_pc, operands.downcount);
  JitBlock::ProfileData::EndProfiling(operands.profile_data, operands.downcount);
  return 0;
}

// iCube: block-linking trampoline. See header. Composes with the specialized-op prototype: those
// flags only change which per-INSTRUCTION callback is emitted; this changes only the block TERMINAL.
// They never touch the same operand and ExecuteOneBlock dispatches LinkBlock through the unchanged
// generic indirect tail, so the two features are orthogonal and may be enabled together.
// RewindBox CIR+: recover a block's normalEntry from a patched CIRStaticEdge (used only on
// LinkBlock's cold/instrumented/unchained path).
static inline const u8* CIR_StaticEdgeEntry(const CIRStaticEdge& edge,
                                            CIRAnyCallback nonchain_adapter)
{
  if (edge.cb == nullptr)
    return nullptr;
  if (edge.cb == nonchain_adapter)
    return static_cast<const u8*>(edge.payload);
  return static_cast<const u8*>(edge.payload) - sizeof(CIRAnyCallback);
}

template <int edge, int terminal>
s32 CachedInterpreter::LinkBlock(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  const auto& operands = *static_cast<const LinkBlockOperands*>(payload);
  // Hot uninstrumented chained path (6 forms only): pre-resolved CIRStaticEdge {cb, payload}
  // eliminates rel arithmetic, dependent target slot loads, NONCHAIN_TAG checks, and global
  // s_linked_hops RMW (emitter guarantees operands.downcount >= 1).
  {
    u32 next_pc;
    if constexpr (terminal == 1)
    {
      next_pc = LR(ppc_state) & ~u32{3};
    }
    else if constexpr (terminal >= 2)
    {
      if constexpr (terminal == 3)
      {
        LR(ppc_state) = operands.lr_value;
        if (s_dyn_linking && operands.static_edge.cb != nullptr &&
            operands.expected_pc != operands.lr_value) [[likely]]
        {
          CIRRasEntry& ras = s_ras[s_ras_sp & kCIRRasMask];
          ++s_ras_sp;
          const u32 cur_flags = static_cast<u32>(ppc_state.feature_flags);
          ras.pc = operands.lr_value;
          ras.flags = cur_flags;
          if (operands.dyn.generation == s_dyn_generation &&
              operands.dyn.pc == operands.lr_value && operands.dyn.flags == cur_flags &&
              operands.dyn.cb != nullptr) [[likely]]
          {
            ras.generation = s_dyn_generation;
            ras.bl_gen = 0;
            ras.cb = operands.dyn.cb;
            ras.payload = operands.dyn.payload;
            ras.fill_slot = nullptr;
          }
          else
          {
            ras.generation = 0;
            ras.bl_gen = s_dyn_generation;
            ras.cb = nullptr;
            ras.payload = nullptr;
            ras.fill_slot = const_cast<CIRDirectTarget*>(&operands.dyn);
          }
        }
      }
      next_pc = operands.expected_pc;
    }
    else
    {
      next_pc = ppc_state.npc;
    }

    ppc_state.pc = next_pc;
    ppc_state.downcount -= operands.downcount;
    if (ppc_state.downcount <= 0) [[unlikely]]
    {
      ppc_state.npc = next_pc;
      return 0;
    }

    if constexpr (edge == 1)
    {
      if (operands.static_edge.cb != nullptr) [[likely]]
        CI_MUSTTAIL return operands.static_edge.cb(ppc_state, operands.static_edge.payload, ci_pages, ci_dbat);
      ppc_state.npc = next_pc;
      return 0;
    }
    else if constexpr (edge == 0)
    {
      if (next_pc == operands.expected_pc && operands.static_edge.cb != nullptr) [[likely]]
        CI_MUSTTAIL return operands.static_edge.cb(ppc_state, operands.static_edge.payload, ci_pages, ci_dbat);
    }

    const u32 cur_flags = static_cast<u32>(ppc_state.feature_flags);
    CIRDirectTarget* ras_fill = nullptr;
    if constexpr (terminal == 1)
    {
      CIRAnyCallback ras_cb = nullptr;
      const void* ras_payload = nullptr;
      if (CIR_TryPopRas(next_pc, cur_flags, &ras_cb, &ras_payload, &ras_fill)) [[likely]]
        CI_MUSTTAIL return ras_cb(ppc_state, ras_payload, ci_pages, ci_dbat);
    }

    if (operands.dyn.cb != nullptr && operands.dyn.pc == next_pc &&
        operands.dyn.generation == s_dyn_generation && operands.dyn.flags == cur_flags) [[likely]]
    {
      if constexpr (terminal == 1)
      {
        if (ras_fill != nullptr) [[unlikely]]
        {
          ras_fill->cb = operands.dyn.cb;
          ras_fill->payload = operands.dyn.payload;
          ras_fill->pc = next_pc;
          ras_fill->flags = cur_flags;
          ras_fill->generation = s_dyn_generation;
          ras_fill->rel = 0;
        }
      }
      CI_MUSTTAIL return operands.dyn.cb(ppc_state, operands.dyn.payload, ci_pages, ci_dbat);
    }

    if constexpr (terminal == 1)
    {
      if (ras_fill != nullptr) [[unlikely]]
      {
        s_ras_fill_slot = ras_fill;
        s_ras_fill_pc = next_pc;
        s_ras_fill_flags = cur_flags;
      }
    }
    ppc_state.npc = next_pc;
    CI_MUSTTAIL return LinkBlockDynMiss(ppc_state, payload, ci_pages, ci_dbat);
  }
}

template <bool instrumented, int edge, bool tail, int terminal>
[[gnu::cold]] s32 CachedInterpreter::LinkBlockCold(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  const auto& operands = *static_cast<const LinkBlockOperands*>(payload);
  const u8* const callback_site = static_cast<const u8*>(payload) - sizeof(AnyCallback);
  // (0) The folded terminal: exactly what InterpretBclr / InterpretBx leave in npc and LR for an
  // unconditional blr / b / bl (their pc write is dead: step (1) overwrites it).
  if constexpr (terminal == 1)
  {
    ppc_state.npc = LR(ppc_state) & ~u32{3};
  }
  else if constexpr (terminal >= 2)
  {
    if constexpr (terminal == 3)
    {
      LR(ppc_state) = operands.lr_value;
      if (s_dyn_linking && operands.static_edge.cb != nullptr &&
          operands.expected_pc != operands.lr_value) [[likely]]
      {
        CIRRasEntry& ras = s_ras[s_ras_sp & kCIRRasMask];
        ++s_ras_sp;
        const u32 cur_flags = static_cast<u32>(ppc_state.feature_flags);
        ras.pc = operands.lr_value;
        ras.flags = cur_flags;
        if (operands.dyn.generation == s_dyn_generation && operands.dyn.pc == operands.lr_value &&
            operands.dyn.flags == cur_flags && operands.dyn.cb != nullptr) [[likely]]
        {
          ras.generation = s_dyn_generation;
          ras.bl_gen = 0;
          ras.cb = operands.dyn.cb;
          ras.payload = operands.dyn.payload;
          ras.fill_slot = nullptr;
        }
        else
        {
          ras.generation = 0;
          ras.bl_gen = s_dyn_generation;
          ras.cb = nullptr;
          ras.payload = nullptr;
          ras.fill_slot = const_cast<CIRDirectTarget*>(&operands.dyn);
        }
      }
    }
    ppc_state.npc = operands.expected_pc;
  }
  // (1) End-of-block accounting — IDENTICAL to EndBlock<false>.
  ppc_state.pc = ppc_state.npc;
  ppc_state.downcount -= operands.downcount;
  if constexpr (instrumented)
  {
    if (PowerPC::PerformanceMonitorActive(ppc_state))
      PowerPC::UpdatePerformanceMonitor(operands.downcount, operands.num_load_stores,
                                        operands.num_fp_inst, ppc_state);
    if (s_cir_profile) [[unlikely]]
      s_block_profile.Record(operands.entry_pc, operands.downcount);
  }
  if (ppc_state.downcount <= 0) [[unlikely]]
    return 0;

  const u8* target = (edge == 2) ?
                         nullptr :
                         CIR_StaticEdgeEntry(operands.static_edge, AnyCallback{ChainToNonChainEntry});
  if (edge == 2 || target == nullptr || (edge == 0 && ppc_state.pc != operands.expected_pc))
  {
    const u32 cur_flags = static_cast<u32>(ppc_state.feature_flags);
    CIRDirectTarget* ras_fill = nullptr;
    if constexpr (terminal == 1)
    {
      CIRAnyCallback ras_cb = nullptr;
      const void* ras_payload = nullptr;
      if (CIR_TryPopRas(ppc_state.pc, cur_flags, &ras_cb, &ras_payload, &ras_fill)) [[likely]]
      {
        if constexpr (instrumented)
        {
          if (s_cir_profile) [[unlikely]]
          {
            ++s_dyn_hits;
            ++s_dyn_hits_by_kind[operands.exit_kind < kCIRDynKinds ? operands.exit_kind :
                                                                     kCIRDynKinds - 1];
          }
        }
        target = static_cast<const u8*>(ras_payload) - sizeof(AnyCallback);
        goto cir_follow_link;
      }
    }
    if (operands.dyn.rel == 0 || operands.dyn.pc != ppc_state.pc ||
        operands.dyn.generation != s_dyn_generation || operands.dyn.flags != cur_flags)
    {
      if (s_dyn_target_cache)
      {
        const CIRTargetCacheSet& set = s_target_cache[CIR_TargetCacheIndex(ppc_state.pc)];
        const CIRTargetCacheEntry* hit = nullptr;
        if (set.ways[0].cb != nullptr && set.ways[0].pc == ppc_state.pc &&
            set.ways[0].generation == s_dyn_generation && set.ways[0].flags == cur_flags)
        {
          hit = &set.ways[0];
        }
        else if (set.ways[1].cb != nullptr && set.ways[1].pc == ppc_state.pc &&
                 set.ways[1].generation == s_dyn_generation && set.ways[1].flags == cur_flags)
        {
          hit = &set.ways[1];
        }
        if (hit != nullptr)
        {
          if constexpr (terminal == 1)
          {
            if (ras_fill != nullptr && hit->cb != AnyCallback{ChainToNonChainEntry}) [[unlikely]]
            {
              ras_fill->cb = hit->cb;
              ras_fill->payload = hit->payload;
              ras_fill->pc = ppc_state.pc;
              ras_fill->flags = cur_flags;
              ras_fill->generation = s_dyn_generation;
              ras_fill->rel = 0;
            }
          }
          if constexpr (instrumented)
          {
            if (s_cir_profile) [[unlikely]]
            {
              ++s_dyn_hits;
              ++s_dyn_global_hits;
              ++s_dyn_hits_by_kind[operands.exit_kind < kCIRDynKinds ? operands.exit_kind :
                                                                       kCIRDynKinds - 1];
            }
          }
          target = CIR_TargetEntryPtr(*hit, AnyCallback{ChainToNonChainEntry});
          goto cir_follow_link;
        }
      }
      if constexpr (terminal == 1)
      {
        if (ras_fill != nullptr) [[unlikely]]
        {
          s_ras_fill_slot = ras_fill;
          s_ras_fill_pc = ppc_state.pc;
          s_ras_fill_flags = cur_flags;
        }
      }
      if (s_dyn_linking)
      {
        if constexpr (instrumented)
        {
          if (s_cir_profile) [[unlikely]]
          {
            ++s_dyn_misses;
            const u32 reason = operands.dyn.rel == 0                              ? 0u :
                               operands.dyn.generation != s_dyn_generation        ? 2u :
                               operands.dyn.pc != ppc_state.pc                    ? 1u :
                                                                                    3u;
            const u32 kind = operands.exit_kind < kCIRDynKinds ? operands.exit_kind :
                                                                 kCIRDynKinds - 1;
            ++s_dyn_miss_by_kind_reason[kind][reason];
          }
        }
        s_dyn_fill_slot = const_cast<LinkBlockOperands*>(&operands);
      }
      return 0;
    }
    if constexpr (terminal == 1)
    {
      if (ras_fill != nullptr && operands.dyn.cb != nullptr) [[unlikely]]
      {
        ras_fill->cb = operands.dyn.cb;
        ras_fill->payload = operands.dyn.payload;
        ras_fill->pc = ppc_state.pc;
        ras_fill->flags = cur_flags;
        ras_fill->generation = s_dyn_generation;
        ras_fill->rel = 0;
      }
    }
    if constexpr (instrumented)
    {
      if (s_cir_profile) [[unlikely]]
      {
        ++s_dyn_hits;
        ++s_dyn_hits_by_kind[operands.exit_kind < kCIRDynKinds ? operands.exit_kind :
                                                                 kCIRDynKinds - 1];
      }
    }
    target = callback_site + operands.dyn.rel;
  }

cir_follow_link:

  if constexpr (instrumented)
  {
    if (s_block_linking_validate && s_validate_instance) [[unlikely]]
      ValidateLinkTarget(ppc_state, target);
  }

  if (++s_linked_hops >= CIR_MAX_LINKED_HOPS) [[unlikely]]
    return 0;

  std::uintptr_t slot;
  std::memcpy(&slot, target, sizeof(slot));
  if constexpr (tail)
  {
    if ((slot & NONCHAIN_TAG) == 0) [[likely]]
    {
      CI_MUSTTAIL return reinterpret_cast<AnyCallback>(slot)(
          ppc_state, target + sizeof(AnyCallback), ci_pages, ci_dbat);
    }
  }
  return static_cast<s32>(target - s_chain_base);
}

[[gnu::cold]] CachedInterpreter::AnyCallback CachedInterpreter::GetLinkBlockCallback(
    int edge, bool tail, bool instrumented, int terminal)
{
#define CI_LINK_FORM(EDGE, TERMINAL)                                                               \
  ((!instrumented && tail)                                                                         \
       ? AnyCallback{LinkBlock<EDGE, TERMINAL>}                                                    \
       : (instrumented ? (tail ? AnyCallback{LinkBlockCold<true, EDGE, true, TERMINAL>} :          \
                                 AnyCallback{LinkBlockCold<true, EDGE, false, TERMINAL>}) :        \
                         AnyCallback{LinkBlockCold<false, EDGE, false, TERMINAL>}))
  if (edge == 0 && terminal == 0)
    return CI_LINK_FORM(0, 0);
  if (edge == 1 && terminal == 0)
    return CI_LINK_FORM(1, 0);
  if (edge == 1 && terminal == 2)
    return CI_LINK_FORM(1, 2);
  if (edge == 1 && terminal == 3)
    return CI_LINK_FORM(1, 3);
  if (edge == 2 && terminal == 0)
    return CI_LINK_FORM(2, 0);
  if (edge == 2 && terminal == 1)
    return CI_LINK_FORM(2, 1);
#undef CI_LINK_FORM
  return nullptr;
}

[[gnu::cold]] bool CachedInterpreter::ExitIsLinkBlock(u32 link_target, bool dyn_linkable) const
{
  const bool link_ok = s_block_linking && !IsProfilingEnabled() && !IsDebuggingEnabled();
  return link_ok && (link_target != 0xFFFFFFFF || (s_dyn_linking && dyn_linkable));
}

[[gnu::cold]] void CachedInterpreter::ValidateLinkTarget(const PowerPC::PowerPCState& ppc_state,
                                           const u8* target_entry)
{
  JitBlock* expected = s_validate_instance->m_block_cache.GetBlockFromStartAddress(
      ppc_state.pc, ppc_state.feature_flags);
  ASSERT_MSG(DYNA_REC, expected != nullptr,
             "CIR link: dispatcher would NOT have resolved a block at pc {:#010x}", ppc_state.pc);
  if (expected)
  {
    ASSERT_MSG(DYNA_REC, expected->normalEntry == target_entry,
               "CIR link: stale/wrong target at pc {:#010x} (target entry {} != {})", ppc_state.pc,
               fmt::ptr(expected->normalEntry), fmt::ptr(target_entry));
    ASSERT_MSG(DYNA_REC, expected->feature_flags == ppc_state.feature_flags,
               "CIR link: feature_flags divergence at pc {:#010x} (block {:#x} vs ctx {:#x})",
               ppc_state.pc, static_cast<u32>(expected->feature_flags),
               static_cast<u32>(ppc_state.feature_flags));
  }
}

void CachedInterpreter::BumpDynLinkGeneration()
{
  ++s_dyn_generation;
  s_dyn_fill_slot = nullptr;
  s_ras_fill_slot = nullptr;
  s_ras_fill_pc = 0;
  s_ras_fill_flags = 0;
  s_ras_sp = 0;
}

[[gnu::cold]] s32 CachedInterpreter::LinkBlock(std::ostream& stream, const void* payload)
{
  const auto& operands = *static_cast<const LinkBlockOperands*>(payload);
  fmt::print(stream, "LinkBlock(downcount={}, expected_pc={:#010x}, linked={})\n",
             operands.downcount, operands.expected_pc, operands.static_edge.cb != nullptr);
  return sizeof(AnyCallback) + sizeof(operands);
}

s32 CachedInterpreter::ChainBreak(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  return static_cast<s32>(static_cast<const u8*>(payload) - s_chain_base);
}

[[gnu::cold]] s32 CachedInterpreter::ChainBreakDisasm(std::ostream& stream, const void* payload)
{
  stream << "ChainBreak()\n";
  return sizeof(AnyCallback);
}

[[gnu::cold, gnu::noinline]] s32 CachedInterpreter::ChainToNonChainEntry(PowerPC::PowerPCState& ppc_state, const void* target_entry, const void* const* ci_pages, const u32* ci_dbat)
{
  return static_cast<s32>(static_cast<const u8*>(target_entry) - s_chain_base);
}

void CachedInterpreter::PatchStaticEdge(u8* edge_ptr, const u8* dest_entry)
{
  auto* const edge = reinterpret_cast<CIRStaticEdge*>(edge_ptr);
  if (dest_entry == nullptr)
  {
    edge->cb = nullptr;
    edge->payload = nullptr;
    return;
  }
  std::uintptr_t slot;
  std::memcpy(&slot, dest_entry, sizeof(slot));
  if ((slot & NONCHAIN_TAG) == 0)
  {
    edge->cb = reinterpret_cast<AnyCallback>(slot);
    edge->payload = dest_entry + sizeof(AnyCallback);
  }
  else
  {
    edge->cb = AnyCallback{ChainToNonChainEntry};
    edge->payload = dest_entry;
  }
}

// iCube 2026-09-17: conditional branch terminal. Chibi-Robo (core 5, Time Profiler) spent 8.2 % of the
// emulation thread inside Interpreter::bcx reached through the generic Interpret<true> record's
// indirect call. Same math as Interpreter::bcx (CTR decrement per BO, counter/condition tests, LK,
// AA/relative target) with the branch-watch hooks omitted — only emitted when debugging is off, so
// branch watch can never be recording. Payload and return are identical to Interpret<true>.
s32 CachedInterpreter::InterpretBcx(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  const auto& operands = *static_cast<const InterpretOperands*>(payload);
  const UGeckoInstruction inst = operands.inst;
  ppc_state.pc = operands.current_pc;
  ppc_state.npc = operands.current_pc + 4;
  if ((inst.BO & BO_DONT_DECREMENT_FLAG) == 0)
    CTR(ppc_state)--;
  const bool true_false = ((inst.BO >> 3) & 1) != 0;
  const bool only_counter_check = ((inst.BO >> 4) & 1) != 0;
  const bool only_condition_check = ((inst.BO >> 2) & 1) != 0;
  const u32 ctr_check = ((CTR(ppc_state) != 0) ^ (inst.BO >> 1)) & 1;
  const bool counter = only_condition_check || ctr_check != 0;
  const bool condition = only_counter_check || (ppc_state.cr.GetBit(inst.BI) == u32(true_false));
  if (counter && condition)
  {
    if (inst.LK)
      LR(ppc_state) = ppc_state.pc + 4;
    u32 destination_addr = static_cast<u32>(static_cast<s32>(static_cast<s16>(inst.BD << 2)));
    if (!inst.AA)
      destination_addr += ppc_state.pc;
    ppc_state.npc = destination_addr;
  }
  CI_CHAIN_EXIT(payload, sizeof(InterpretOperands));
}

[[gnu::cold]] s32 CachedInterpreter::InterpretBcx(std::ostream& stream, const void* payload)
{
  const auto& operands = *static_cast<const InterpretOperands*>(payload);
  stream << "InterpretBcx(pc=0x" << std::hex << operands.current_pc << ", inst=0x"
         << operands.inst.hex << std::dec << ")\n";
  return sizeof(AnyCallback) + sizeof(operands);
}

// iCube 2026-09-17: unconditional branch terminal (bx). Same as Interpreter::bx minus branch watch;
// Interpreter::m_end_block is the plain interpreter's loop flag and is never read by this tier.
s32 CachedInterpreter::InterpretBx(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  const auto& operands = *static_cast<const InterpretOperands*>(payload);
  const UGeckoInstruction inst = operands.inst;
  ppc_state.pc = operands.current_pc;
  ppc_state.npc = operands.current_pc + 4;
  if (inst.LK)
    LR(ppc_state) = ppc_state.pc + 4;
  // LI is 24 bits; (LI << 2) sign-extended from 26 bits.
  u32 destination_addr = static_cast<u32>(static_cast<s32>(inst.LI << 8) >> 6);
  if (!inst.AA)
    destination_addr += ppc_state.pc;
  ppc_state.npc = destination_addr;
  CI_CHAIN_EXIT(payload, sizeof(InterpretOperands));
}

[[gnu::cold]] s32 CachedInterpreter::InterpretBx(std::ostream& stream, const void* payload)
{
  const auto& operands = *static_cast<const InterpretOperands*>(payload);
  stream << "InterpretBx(pc=0x" << std::hex << operands.current_pc << ", inst=0x" << operands.inst.hex
         << std::dec << ")\n";
  return sizeof(AnyCallback) + sizeof(operands);
}

// iCube 2026-09-17: branch-to-link-register terminal (bclr/bclrl). Same as Interpreter::bclrx minus
// branch watch: XL-form BO_2/BI_2/LK_3 fields, CTR decrement per BO, counter/condition tests.
s32 CachedInterpreter::InterpretBclr(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  const auto& operands = *static_cast<const InterpretOperands*>(payload);
  const UGeckoInstruction inst = operands.inst;
  ppc_state.pc = operands.current_pc;
  ppc_state.npc = operands.current_pc + 4;
  if ((inst.BO_2 & BO_DONT_DECREMENT_FLAG) == 0)
    CTR(ppc_state)--;
  const u32 counter = ((inst.BO_2 >> 2) | ((CTR(ppc_state) != 0) ^ (inst.BO_2 >> 1))) & 1;
  const u32 condition =
      ((inst.BO_2 >> 4) | (ppc_state.cr.GetBit(inst.BI_2) == ((inst.BO_2 >> 3) & 1))) & 1;
  if ((counter & condition) != 0)
  {
    const u32 destination_addr = LR(ppc_state) & (~3);
    ppc_state.npc = destination_addr;
    if (inst.LK_3)
      LR(ppc_state) = ppc_state.pc + 4;
  }
  CI_CHAIN_EXIT(payload, sizeof(InterpretOperands));
}

// iCube 2026-09-17: bcctr terminal (bctr/bctrl: virtual calls, switch tables). Same math as
// Interpreter::bcctrx minus the branch-watch hooks; only emitted when debugging is off. bcctr with
// the decrement-CTR BO form is architecturally invalid and the generic handler only asserts on it,
// so no CTR update here either.
s32 CachedInterpreter::InterpretBcctr(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  const auto& operands = *static_cast<const InterpretOperands*>(payload);
  const UGeckoInstruction inst = operands.inst;
  ppc_state.pc = operands.current_pc;
  ppc_state.npc = operands.current_pc + 4;
  const u32 condition =
      ((inst.BO_2 >> 4) | (ppc_state.cr.GetBit(inst.BI_2) == ((inst.BO_2 >> 3) & 1))) & 1;
  if (condition != 0)
  {
    ppc_state.npc = CTR(ppc_state) & (~3);
    if (inst.LK_3)
      LR(ppc_state) = ppc_state.pc + 4;
  }
  CI_CHAIN_EXIT(payload, sizeof(InterpretOperands));
}

[[gnu::cold]] s32 CachedInterpreter::InterpretBcctr(std::ostream& stream, const void* payload)
{
  const auto& operands = *static_cast<const InterpretOperands*>(payload);
  stream << "InterpretBcctr(pc=0x" << std::hex << operands.current_pc << ", inst=0x"
         << operands.inst.hex << std::dec << ")\n";
  return sizeof(AnyCallback) + sizeof(operands);
}

[[gnu::cold]] s32 CachedInterpreter::InterpretBclr(std::ostream& stream, const void* payload)
{
  const auto& operands = *static_cast<const InterpretOperands*>(payload);
  stream << "InterpretBclr(pc=0x" << std::hex << operands.current_pc << ", inst=0x"
         << operands.inst.hex << std::dec << ")\n";
  return sizeof(AnyCallback) + sizeof(operands);
}

template <bool write_pc>
s32 CachedInterpreter::Interpret(PowerPC::PowerPCState& ppc_state,
                                 const InterpretOperands& operands)
{
  if constexpr (write_pc)
  {
    ppc_state.pc = operands.current_pc;
    ppc_state.npc = operands.current_pc + 4;
  }
  operands.func(operands.interpreter, operands.inst);
  return sizeof(AnyCallback) + sizeof(operands);
}

// True if the op-id is a Tier-3 load/store (vs a Tier-1 ALU op). LS ops are NOT safe to double-run
// (a store would double-write memory, a load could double-read MMIO), so the validate path uses
// single-run validation for them. Generated from CIR_SPECIALIZED_LS_OPS (integer), CIR_SPECIALIZED_FP_LS_OPS
// (FP), AND CIR_SPECIALIZED_PSQ_OPS (paired-single quantized) so it can't drift — CRITICAL: the FP-LS and
// psq ops MUST be here so they take the single-run validate path (psq_st double-writes memory, psq_l could
// double-read MMIO, exactly like the integer LS), and are NEVER routed to the double-run ALU path.
static bool IsLoadStoreSpecOp(CirSpecOp id)
{
  switch (id)
  {
#define CIR_LS_CASE(name)                                                                          \
  case CirSpecOp::name:                                                                            \
    return true;
    CIR_SPECIALIZED_LS_OPS(CIR_LS_CASE)
    CIR_SPECIALIZED_FP_LS_OPS(CIR_LS_CASE)
    CIR_SPECIALIZED_PSQ_OPS(CIR_LS_CASE)
#undef CIR_LS_CASE
  default:
    return false;
  }
}

// iCube: specialized dispatch callback. Two instantiations (write_pc false/true). On the fast path
// this is NOT called indirectly — ExecuteOneBlock recognizes the marker and inlines the same
// CIR_SPEC_SWITCH jump-table. This body exists as a correct STANDALONE callback (identical switch),
// so it is safe if ever reached through the generic indirect tail, and as the value the dispatch
// compares against. The ONLY behavioral difference from Interpret<write_pc> is that the per-op
// handler is invoked by its compile-time-constant pointer (direct/inlinable) via the switch instead
// of operands.func (indirect). write_pc pc/npc writes and the return distance are reproduced exactly.
template <bool write_pc>
[[gnu::cold, gnu::noinline]] s32 CachedInterpreter::InterpretSpecialized(PowerPC::PowerPCState& ppc_state,
                                            const SpecializedInterpretOperands& operands)
{
  const auto id = static_cast<CirSpecOp>(operands.op_id);
  const s32 specialized_distance = sizeof(AnyCallback) + sizeof(operands);

  if (s_specialized_ops_validate) [[unlikely]]
  {
    // Two validate regimes, keyed on the op category (the X-macro is still the single source of
    // truth — IsLoadStoreSpecOp is generated from CIR_SPECIALIZED_LS_OPS).
    if (IsLoadStoreSpecOp(id))
    {
      // SINGLE-RUN validation. A second/reference run is UNSAFE for load/stores: a store would
      // double-write memory and a load could double-read MMIO. Handler math is identical by
      // construction (the switch calls the SAME Interpreter::name GetInterpreterOp returned, and the
      // generic path also routes these through plain Interpret since memcheck is off), so there is
      // nothing to diff — we validate only the BOOKKEEPING contract: pc/npc behavior and the return
      // distance. write_pc is always false for these (D-form, canEndBlock == false), so pc/npc must
      // be UNCHANGED by the dispatch. We snapshot pc/npc AND Exceptions before the single live run
      // and assert pc/npc are untouched afterward; Exceptions is captured so a DSI raised inside the
      // MMU access is observed but explicitly NOT required to be clear (deferred to the block
      // boundary exactly as the generic path leaves it).
      // NOTE: write_pc is always false for these at emit time (D-form, canEndBlock == false). Both
      // if constexpr branches are kept for completeness/robustness, but only the !write_pc path runs.
      // saved_pc/saved_npc are read only in the !write_pc instantiation's assert; tag maybe_unused so
      // the write_pc==true instantiation (where the else-branch uses operands.current_pc) is clean.
      [[maybe_unused]] const u32 saved_pc = ppc_state.pc;
      [[maybe_unused]] const u32 saved_npc = ppc_state.npc;
      const u32 saved_exceptions = ppc_state.Exceptions;

      if constexpr (write_pc)
      {
        ppc_state.pc = operands.current_pc;
        ppc_state.npc = operands.current_pc + 4;
      }
      CIR_SPEC_SWITCH(id, operands);

      if constexpr (!write_pc)
      {
        ASSERT_MSG(DYNA_REC, ppc_state.pc == saved_pc && ppc_state.npc == saved_npc,
                   "CIR specialized LS op unexpectedly wrote pc/npc at pc {:#x} (pc {:#x}->{:#x}, "
                   "npc {:#x}->{:#x})",
                   operands.current_pc, saved_pc, ppc_state.pc, saved_npc, ppc_state.npc);
      }
      else
      {
        ASSERT_MSG(DYNA_REC,
                   ppc_state.pc == operands.current_pc && ppc_state.npc == operands.current_pc + 4,
                   "CIR specialized LS op pc/npc contract violated at pc {:#x}",
                   operands.current_pc);
      }
      // Exceptions is part of the validated state set: assert the dispatch only ever ADDS bits
      // (never clears a pending exception), matching the generic trampoline which never touches it.
      ASSERT_MSG(DYNA_REC, (ppc_state.Exceptions & saved_exceptions) == saved_exceptions,
                 "CIR specialized LS op cleared a pending exception at pc {:#x} ({:#x}->{:#x})",
                 operands.current_pc, saved_exceptions, ppc_state.Exceptions);
      return specialized_distance;
    }

    // DOUBLE-RUN validation for Tier-1 ALU ops (safe: side effects confined to the register file).
    // Run the generic Interpret<write_pc> on the live state, snapshot the result, restore, run the
    // specialized switch, and assert architectural state + return distance match. gpr/cr.fields are
    // C arrays; snapshot via std::array copies so we can compare with ==.
    std::array<u32, 32> saved_gpr;
    std::array<u64, 8> saved_cr;
    std::copy(std::begin(ppc_state.gpr), std::end(ppc_state.gpr), saved_gpr.begin());
    std::copy(std::begin(ppc_state.cr.fields), std::end(ppc_state.cr.fields), saved_cr.begin());
    // XER lives in the split fields xer_ca / xer_so_ov, NOT spr[SPR_XER] (only reconstructed on
    // mfspr). Watch the live fields so this is correct for ops that affect carry/overflow.
    const u8 saved_xer_ca = ppc_state.xer_ca;
    const u8 saved_xer_so_ov = ppc_state.xer_so_ov;
    const u32 saved_pc = ppc_state.pc;
    const u32 saved_npc = ppc_state.npc;
    // Snapshot Exceptions too so a stray bit from the reference run can neither leak into the
    // specialized run nor falsify the diff (ALU ops should never touch it, which the compare proves).
    const u32 saved_exceptions = ppc_state.Exceptions;

    // Generic reference run on the live state (exactly what the unspecialized block would have done,
    // using the same operands.func the emission site captured into the InterpretOperands prefix).
    const InterpretOperands& generic_operands = operands;
    const s32 generic_distance = Interpret<write_pc>(ppc_state, generic_operands);

    std::array<u32, 32> generic_gpr;
    std::array<u64, 8> generic_cr;
    std::copy(std::begin(ppc_state.gpr), std::end(ppc_state.gpr), generic_gpr.begin());
    std::copy(std::begin(ppc_state.cr.fields), std::end(ppc_state.cr.fields), generic_cr.begin());
    const u8 generic_xer_ca = ppc_state.xer_ca;
    const u8 generic_xer_so_ov = ppc_state.xer_so_ov;
    const u32 generic_pc = ppc_state.pc;
    const u32 generic_npc = ppc_state.npc;
    const u32 generic_exceptions = ppc_state.Exceptions;

    // Restore (including Exceptions) and run the specialized switch.
    std::copy(saved_gpr.begin(), saved_gpr.end(), std::begin(ppc_state.gpr));
    std::copy(saved_cr.begin(), saved_cr.end(), std::begin(ppc_state.cr.fields));
    ppc_state.xer_ca = saved_xer_ca;
    ppc_state.xer_so_ov = saved_xer_so_ov;
    ppc_state.pc = saved_pc;
    ppc_state.npc = saved_npc;
    ppc_state.Exceptions = saved_exceptions;

    if constexpr (write_pc)
    {
      ppc_state.pc = operands.current_pc;
      ppc_state.npc = operands.current_pc + 4;
    }
    CIR_SPEC_SWITCH(id, operands);

    std::array<u32, 32> spec_gpr;
    std::array<u64, 8> spec_cr;
    std::copy(std::begin(ppc_state.gpr), std::end(ppc_state.gpr), spec_gpr.begin());
    std::copy(std::begin(ppc_state.cr.fields), std::end(ppc_state.cr.fields), spec_cr.begin());

    // Distance is checked against its own analytic constant (NOT generic_distance): the specialized
    // payload is SpecializedInterpretOperands (larger than the generic InterpretOperands), so the two
    // distances legitimately differ — equating them would spuriously fire. Architectural-state
    // compares below are layout-independent and ARE compared against the generic run.
    ASSERT_MSG(DYNA_REC,
               specialized_distance ==
                   static_cast<s32>(sizeof(AnyCallback) + sizeof(SpecializedInterpretOperands)),
               "CIR specialized op return distance constant mismatch: {}", specialized_distance);
    // The generic distance is checked against ITS OWN base-payload constant — the two distances
    // legitimately differ (SpecializedInterpretOperands is larger than InterpretOperands), which is
    // exactly why specialized_distance is NOT compared to generic_distance. This also consumes
    // generic_distance (the reference run's return) so it is not a set-but-unused value.
    ASSERT_MSG(DYNA_REC,
               generic_distance ==
                   static_cast<s32>(sizeof(AnyCallback) + sizeof(InterpretOperands)),
               "CIR generic op return distance constant mismatch: {}", generic_distance);
    ASSERT_MSG(DYNA_REC, spec_gpr == generic_gpr, "CIR specialized op GPR mismatch at pc {:#x}",
               operands.current_pc);
    ASSERT_MSG(DYNA_REC, spec_cr == generic_cr, "CIR specialized op CR mismatch at pc {:#x}",
               operands.current_pc);
    ASSERT_MSG(DYNA_REC,
               ppc_state.xer_ca == generic_xer_ca && ppc_state.xer_so_ov == generic_xer_so_ov,
               "CIR specialized op XER mismatch at pc {:#x}", operands.current_pc);
    ASSERT_MSG(DYNA_REC, ppc_state.pc == generic_pc && ppc_state.npc == generic_npc,
               "CIR specialized op PC/NPC mismatch at pc {:#x}", operands.current_pc);
    ASSERT_MSG(DYNA_REC, ppc_state.Exceptions == generic_exceptions,
               "CIR specialized op Exceptions mismatch at pc {:#x} ({:#x} vs generic {:#x})",
               operands.current_pc, ppc_state.Exceptions, generic_exceptions);
    return specialized_distance;
  }

  if constexpr (write_pc)
  {
    ppc_state.pc = operands.current_pc;
    ppc_state.npc = operands.current_pc + 4;
  }
  CIR_SPEC_SWITCH(id, operands);
  return specialized_distance;
}

// iCube: direct records. See the declaration. The list is every op the specialized switch covered
// plus the common non-terminal leftovers (CR logic, mfcr/mtcrf, cache hints, ...); anything else keeps
// the generic InterpretChained record and its indirect call.
#define CIR_DIRECT_EXTRA_OPS(X)                                                                    \
  X(mfcr) X(mtcrf) X(mcrf) X(mcrxr) X(crand) X(crandc) X(creqv) X(crnand) X(crnor) X(cror)         \
  X(crorc) X(crxor) X(mftb) X(mfsr) X(mfsrin) X(dcbt) X(dcbtst) X(dcbf) X(dcbst) X(dcbi) X(icbi)   \
  X(eieio) X(sync)
// Cold FP/PS arithmetic ops that stay on the generic InterpretDirect / InterpretDirectNoFPRF
// trampolines while hot scalar FP & NEON PS ops use leaf FastFpHandlers directly (zero duplicate
// instantiations in .text).
#define CIR_DIRECT_COLD_FP_OPS(X)                                                                  \
  X(fresx) X(frsqrtex) X(fctiwx) X(mtfsb0x) X(mtfsb1x) X(mtfsfix) X(mtfsfx) X(mffsx) X(mcrfs)
#define CIR_DIRECT_COLD_PS_OPS(X) X(ps_div) X(ps_res) X(ps_rsqrte)
#define CIR_DIRECT_NON_FASTFP_OP_LIST(X)                                                           \
  CIR_SPECIALIZED_ALU_OPS(X)                                                                       \
  CIR_SPECIALIZED_LS_OPS(X)                                                                        \
  CIR_SPECIALIZED_FP_LS_OPS(X)                                                                     \
  CIR_SPECIALIZED_PSQ_OPS(X)                                                                       \
  CIR_DIRECT_COLD_FP_OPS(X)                                                                        \
  CIR_DIRECT_COLD_PS_OPS(X)                                                                        \
  CIR_DIRECT_EXTRA_OPS(X)

template <void (*Handler)(Interpreter&, UGeckoInstruction)>
[[gnu::cold]] s32 CachedInterpreter::InterpretDirect(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  static_assert(sizeof(CompactInstOperands) == 8 &&
                sizeof(CompactInstOperands) % alignof(AnyCallback) == 0);
  const auto& operands = *static_cast<const CompactInstOperands*>(payload);
  Handler(*s_interpreter, operands.inst);
  CI_CHAIN_EXIT(payload, sizeof(CompactInstOperands));
}

[[gnu::cold]] s32 CachedInterpreter::InterpretDirectDisasm(std::ostream& stream, const void* payload)
{
  const auto& operands = *static_cast<const CompactInstOperands*>(payload);
  fmt::println(stream, "InterpretDirect(inst=0x{:08x})", operands.inst.hex);
  return sizeof(AnyCallback) + sizeof(CompactInstOperands);
}

template <bool write_pc>
s32 CachedInterpreter::InterpretAndCheckExceptions(
    PowerPC::PowerPCState& ppc_state, const InterpretAndCheckExceptionsOperands& operands)
{
  if constexpr (write_pc)
  {
    ppc_state.pc = operands.current_pc;
    ppc_state.npc = operands.current_pc + 4;
  }
  operands.func(operands.interpreter, operands.inst);

  if ((ppc_state.Exceptions & (EXCEPTION_DSI | EXCEPTION_PROGRAM)) != 0)
  {
    ppc_state.pc = operands.current_pc;
    ppc_state.downcount -= operands.downcount;
    operands.power_pc.CheckExceptions();
    return 0;
  }
  return sizeof(AnyCallback) + sizeof(operands);
}

// iCube: direct-pointer load/store handlers. See the declaration in CachedInterpreter.h for the contract.
// Every access the fast path serves is 1/2/4-byte aligned (or a whole 32-byte cache line), so it can
// never straddle a 128 KiB BAT page; the 8-byte and multi-word kinds check their span explicitly. FP
// kinds are bit-identical to Interpreter_LoadStore.cpp (lfs fills both halves with ConvertToDouble, lfd
// sets PS0 only, stfs stores ConvertToSingle(PS0), stfd/stfiwx store PS0 bits); FPU availability is the
// block-level CheckFPU's job, exactly as for the generic Interpret path these replace.
namespace
{
// Alignment the fast path requires of the effective address (mask of bits that must be clear).
constexpr u32 CI_AlignMask(CIMemKind kind)
{
  switch (kind)
  {
  case CIMemKind::LBZ:
  case CIMemKind::STB:
  case CIMemKind::DCBZ:
  case CIMemKind::PSQL:
  case CIMemKind::PSQST:
    return 0;
  case CIMemKind::LHZ:
  case CIMemKind::LHA:
  case CIMemKind::STH:
  case CIMemKind::LHBR:
  case CIMemKind::STHBR:
    return 0b1;
  default:
    return 0b11;
  }
}

// Byte and half stores are the ones a cache-inhibited BAT treats specially (MMU::WriteToHardware).
constexpr bool CI_IsSubWordStore(CIMemKind kind)
{
  return kind == CIMemKind::STB || kind == CIMemKind::STH || kind == CIMemKind::STHBR;
}

template <typename T>
inline T CI_ReadHost(const u8* p)
{
  T value;
  std::memcpy(&value, p, sizeof(T));
  return value;
}

template <typename T>
inline void CI_WriteHost(u8* p, T value)
{
  std::memcpy(p, &value, sizeof(T));
}
}  // namespace

namespace
{
// GX command streams are stores to the write-gather pipe: serve them without the generic handler's MMU
// walk. Returns false (nothing done) for anything that is not a plain, aligned, in-page pipe store.
// Callers only try this for non-update forms, which are the only ones that ever target the pipe.
template <CIMemKind kind>
inline bool CI_TryGatherPipeStore(PowerPC::PowerPCState& ppc_state, const u32* ci_dbat,
                                  UGeckoInstruction inst, u32 ea)
{
  if constexpr (kind == CIMemKind::STW || kind == CIMemKind::STB || kind == CIMemKind::STH ||
                kind == CIMemKind::STFS || kind == CIMemKind::STFD)
  {
    constexpr u32 size = kind == CIMemKind::STB ? 1 :
                         kind == CIMemKind::STH ? 2 :
                         kind == CIMemKind::STFD ? 8 :
                                                   4;
    constexpr u32 gather_pipe_page_size = 0x1000;
    if ((ea & (gather_pipe_page_size - 1)) + size > gather_pipe_page_size ||
        (ea & CI_AlignMask(kind)) != 0 || !CI_IsGatherPipeWrite(ci_dbat, ea))
    {
      return false;
    }
    // FastWriteN + FastCheckGatherPipe rather than WriteN: same append, same burst threshold, minus
    // WriteN's CompileExceptionCheck(FIFOWrite) probe, which only feeds a JIT-only recompile hint the
    // CachedInterpreter never reads (see the note in CI_SlowMem).
    if constexpr (kind == CIMemKind::STW)
      s_gpfifo->FastWrite32(ppc_state.gpr[inst.RS]);
    else if constexpr (kind == CIMemKind::STH)
      s_gpfifo->FastWrite16(static_cast<u16>(ppc_state.gpr[inst.RS]));
    else if constexpr (kind == CIMemKind::STB)
      s_gpfifo->FastWrite8(static_cast<u8>(ppc_state.gpr[inst.RS]));
    else if constexpr (kind == CIMemKind::STFS)
      s_gpfifo->FastWrite32(ConvertToSingle(ppc_state.ps[inst.FS].PS0AsU64()));
    else
      s_gpfifo->FastWrite64(ppc_state.ps[inst.FS].PS0AsU64());
    s_gpfifo->FastCheckGatherPipe();
    return true;
  }
  else
  {
    return false;
  }
}

// Exact copies of Interpreter_LoadStorePaired.cpp tables (256 B each in .rodata) so
// LoadStoreFast<PSQL/PSQST> and ExecuteFusedPsOps can handle U8/S8/U16/S16 quantized accesses
// inline without calling into the generic Interpreter::psq_l / psq_st MMU path.
constexpr float kCIR_DequantizeTable[64] = {
    1.0f / (1ULL << 0),  1.0f / (1ULL << 1),  1.0f / (1ULL << 2),  1.0f / (1ULL << 3),
    1.0f / (1ULL << 4),  1.0f / (1ULL << 5),  1.0f / (1ULL << 6),  1.0f / (1ULL << 7),
    1.0f / (1ULL << 8),  1.0f / (1ULL << 9),  1.0f / (1ULL << 10), 1.0f / (1ULL << 11),
    1.0f / (1ULL << 12), 1.0f / (1ULL << 13), 1.0f / (1ULL << 14), 1.0f / (1ULL << 15),
    1.0f / (1ULL << 16), 1.0f / (1ULL << 17), 1.0f / (1ULL << 18), 1.0f / (1ULL << 19),
    1.0f / (1ULL << 20), 1.0f / (1ULL << 21), 1.0f / (1ULL << 22), 1.0f / (1ULL << 23),
    1.0f / (1ULL << 24), 1.0f / (1ULL << 25), 1.0f / (1ULL << 26), 1.0f / (1ULL << 27),
    1.0f / (1ULL << 28), 1.0f / (1ULL << 29), 1.0f / (1ULL << 30), 1.0f / (1ULL << 31),
    float(1ULL << 32),   float(1ULL << 31),   float(1ULL << 30),   float(1ULL << 29),
    float(1ULL << 28),   float(1ULL << 27),   float(1ULL << 26),   float(1ULL << 25),
    float(1ULL << 24),   float(1ULL << 23),   float(1ULL << 22),   float(1ULL << 21),
    float(1ULL << 20),   float(1ULL << 19),   float(1ULL << 18),   float(1ULL << 17),
    float(1ULL << 16),   float(1ULL << 15),   float(1ULL << 14),   float(1ULL << 13),
    float(1ULL << 12),   float(1ULL << 11),   float(1ULL << 10),   float(1ULL << 9),
    float(1ULL << 8),    float(1ULL << 7),    float(1ULL << 6),    float(1ULL << 5),
    float(1ULL << 4),    float(1ULL << 3),    float(1ULL << 2),    float(1ULL << 1),
};

constexpr float kCIR_QuantizeTable[64] = {
    float(1ULL << 0),    float(1ULL << 1),    float(1ULL << 2),    float(1ULL << 3),
    float(1ULL << 4),    float(1ULL << 5),    float(1ULL << 6),    float(1ULL << 7),
    float(1ULL << 8),    float(1ULL << 9),    float(1ULL << 10),   float(1ULL << 11),
    float(1ULL << 12),   float(1ULL << 13),   float(1ULL << 14),   float(1ULL << 15),
    float(1ULL << 16),   float(1ULL << 17),   float(1ULL << 18),   float(1ULL << 19),
    float(1ULL << 20),   float(1ULL << 21),   float(1ULL << 22),   float(1ULL << 23),
    float(1ULL << 24),   float(1ULL << 25),   float(1ULL << 26),   float(1ULL << 27),
    float(1ULL << 28),   float(1ULL << 29),   float(1ULL << 30),   float(1ULL << 31),
    1.0f / (1ULL << 32), 1.0f / (1ULL << 31), 1.0f / (1ULL << 30), 1.0f / (1ULL << 29),
    1.0f / (1ULL << 28), 1.0f / (1ULL << 27), 1.0f / (1ULL << 26), 1.0f / (1ULL << 25),
    1.0f / (1ULL << 24), 1.0f / (1ULL << 23), 1.0f / (1ULL << 22), 1.0f / (1ULL << 21),
    1.0f / (1ULL << 20), 1.0f / (1ULL << 19), 1.0f / (1ULL << 18), 1.0f / (1ULL << 17),
    1.0f / (1ULL << 16), 1.0f / (1ULL << 15), 1.0f / (1ULL << 14), 1.0f / (1ULL << 13),
    1.0f / (1ULL << 12), 1.0f / (1ULL << 11), 1.0f / (1ULL << 10), 1.0f / (1ULL << 9),
    1.0f / (1ULL << 8),  1.0f / (1ULL << 7),  1.0f / (1ULL << 6),  1.0f / (1ULL << 5),
    1.0f / (1ULL << 4),  1.0f / (1ULL << 3),  1.0f / (1ULL << 2),  1.0f / (1ULL << 1),
};

template <typename SType>
inline SType CI_ScaleAndClamp(double ps, u32 st_scale)
{
  const float conv_ps = static_cast<float>(ps) * kCIR_QuantizeTable[st_scale];
  constexpr float lo = static_cast<float>(std::numeric_limits<SType>::min());
  constexpr float hi = static_cast<float>(std::numeric_limits<SType>::max());
  return static_cast<SType>(std::clamp(conv_ps, lo, hi));
}

// RewindBox CIR+: hardware fcvt fast-path for ConvertToDouble. Bit-identical to PowerPC
// ConvertToDouble for all normal finite floats and +/-0 (preserving -0.0 sign bit and immune to
// host FPCR.FZ); falls back to exact software ConvertToDouble on subnormals, Inf, and sNaN/qNaN.
static inline u64 CI_FastConvertToDouble(u32 raw)
{
  const u32 mag = raw & 0x7FFFFFFFu;
  if ((u32{mag == 0} | u32{(mag - 0x00800000u) < 0x7F000000u}) != 0) [[likely]]
    return std::bit_cast<u64>(static_cast<double>(std::bit_cast<float>(raw)));
  return ConvertToDouble(raw);
}

static inline u64 CI_LoadLfsFastBits(const u8* host)
{
  const u32 r = Common::swap32(CI_ReadHost<u32>(host));
  return std::bit_cast<u64>(static_cast<double>(std::bit_cast<float>(r)));
}

static inline void CI_LoadPsqFloatFastHost(PowerPC::PowerPCState& ppc_state, u32 rd,
                                           const u8* host, bool single)
{
  if (single)
  {
    ppc_state.ps[rd].SetBoth(CI_LoadLfsFastBits(host), std::bit_cast<u64>(1.0));
    return;
  }
#if defined(_M_ARM_64) || defined(__aarch64__)
  const uint32x2_t pair_u32 = vreinterpret_u32_u8(vrev32_u8(vld1_u8(host)));
  const float64x2_t pair_f64 = vcvt_f64_f32(vreinterpret_f32_u32(pair_u32));
  vst1q_u64(&ppc_state.ps[rd].ps0, vreinterpretq_u64_f64(pair_f64));
#else
  const u64 ps0 = CI_LoadLfsFastBits(host);
  const u64 ps1 = CI_LoadLfsFastBits(host + sizeof(u32));
  ppc_state.ps[rd].SetBoth(ps0, ps1);
#endif
}

static inline void CI_LoadPsqFloatPairHost(PowerPC::PowerPCState& ppc_state, u32 rd,
                                           const u8* host, bool single)
{
  const u32 r0 = Common::swap32(CI_ReadHost<u32>(host));
  if (single)
  {
    ppc_state.ps[rd].SetBoth(CI_FastConvertToDouble(r0), std::bit_cast<u64>(1.0));
    return;
  }
  const u32 r1 = Common::swap32(CI_ReadHost<u32>(host + sizeof(u32)));
#if defined(_M_ARM_64) || defined(__aarch64__)
  const u32 m0 = r0 & 0x7FFFFFFFu;
  const u32 m1 = r1 & 0x7FFFFFFFu;
  const u32 ok0 = u32{m0 == 0} | u32{(m0 - 0x00800000u) < 0x7F000000u};
  const u32 ok1 = u32{m1 == 0} | u32{(m1 - 0x00800000u) < 0x7F000000u};
  if ((ok0 & ok1) != 0) [[likely]]
  {
    const uint32x2_t pair_u32 = vcreate_u32(u64{r0} | (u64{r1} << 32));
    const float64x2_t pair_f64 = vcvt_f64_f32(vreinterpret_f32_u32(pair_u32));
    vst1q_u64(&ppc_state.ps[rd].ps0, vreinterpretq_u64_f64(pair_f64));
    return;
  }
#endif
  ppc_state.ps[rd].SetBoth(CI_FastConvertToDouble(r0), CI_FastConvertToDouble(r1));
}

// Inline host-RAM QUANTIZE_S16 paired-single load (shared by LoadStoreFast and CI_PsqLoadHost).
static inline void CI_LoadPsqS16Host(PowerPC::PowerPCState& ppc_state, u32 rd, const u8* host,
                                     bool single, float scale)
{
#if defined(_M_ARM_64) || defined(__aarch64__)
  if (!single) [[likely]]
  {
    const u32 raw32 = CI_ReadHost<u32>(host);
    const int16x4_t s16 = vreinterpret_s16_u8(vrev16_u8(vreinterpret_u8_u32(vdup_n_u32(raw32))));
    const float32x2_t f32 =
        vmul_f32(vcvt_f32_s32(vget_low_s32(vmovl_s16(s16))), vdup_n_f32(scale));
    const float64x2_t f64 = vcvt_f64_f32(f32);
    vst1q_u64(&ppc_state.ps[rd].ps0, vreinterpretq_u64_f64(f64));
    return;
  }
#endif
  const s16 v0 = static_cast<s16>(Common::swap16(CI_ReadHost<u16>(host)));
  const double ps0 = static_cast<double>(static_cast<float>(v0) * scale);
  const double ps1 =
      single ? 1.0 :
               static_cast<double>(
                   static_cast<float>(static_cast<s16>(Common::swap16(CI_ReadHost<u16>(host + 2)))) *
                   scale);
  ppc_state.ps[rd].SetBoth(std::bit_cast<u64>(ps0), std::bit_cast<u64>(ps1));
}

// Direct host-RAM paired-single load for all 5 valid GQR types (FLOAT/U8/U16/S8/S16).
// Returns false without touching ppc_state on LSQE==0, LE mode, invalid type, or page straddle.
inline bool CI_PsqLoadHost(PowerPC::PowerPCState& ppc_state, u32 rd, const u8* host, u32 offset,
                           bool single, UGQR gqr)
{
  if (HID2(ppc_state).LSQE == 0 || ppc_state.msr.LE) [[unlikely]]
    return false;
  const EQuantizeType type = gqr.ld_type;
  if (type == QUANTIZE_FLOAT) [[likely]]
  {
    const u32 bytes = single ? 4u : 8u;
    if (offset > PowerPC::BAT_PAGE_SIZE - bytes) [[unlikely]]
      return false;
    CI_LoadPsqFloatPairHost(ppc_state, rd, host, single);
    return true;
  }
  const float scale = kCIR_DequantizeTable[gqr.ld_scale];
  switch (type)
  {
  case QUANTIZE_S16:
  {
    const u32 bytes = single ? 2u : 4u;
    if (offset > PowerPC::BAT_PAGE_SIZE - bytes) [[unlikely]]
      return false;
    CI_LoadPsqS16Host(ppc_state, rd, host, single, scale);
    return true;
  }
  case QUANTIZE_U16:
  {
    const u32 bytes = single ? 2u : 4u;
    if (offset > PowerPC::BAT_PAGE_SIZE - bytes) [[unlikely]]
      return false;
    const u16 v0 = Common::swap16(CI_ReadHost<u16>(host));
    const double ps0 = static_cast<double>(static_cast<float>(v0) * scale);
    const double ps1 =
        single ? 1.0 :
                 static_cast<double>(
                     static_cast<float>(Common::swap16(CI_ReadHost<u16>(host + 2))) * scale);
    ppc_state.ps[rd].SetBoth(std::bit_cast<u64>(ps0), std::bit_cast<u64>(ps1));
    return true;
  }
  case QUANTIZE_U8:
  {
    const u32 bytes = single ? 1u : 2u;
    if (offset > PowerPC::BAT_PAGE_SIZE - bytes) [[unlikely]]
      return false;
    const double ps0 = static_cast<double>(static_cast<float>(host[0]) * scale);
    const double ps1 = single ? 1.0 : static_cast<double>(static_cast<float>(host[1]) * scale);
    ppc_state.ps[rd].SetBoth(std::bit_cast<u64>(ps0), std::bit_cast<u64>(ps1));
    return true;
  }
  case QUANTIZE_S8:
  {
    const u32 bytes = single ? 1u : 2u;
    if (offset > PowerPC::BAT_PAGE_SIZE - bytes) [[unlikely]]
      return false;
    const double ps0 = static_cast<double>(static_cast<float>(static_cast<s8>(host[0])) * scale);
    const double ps1 =
        single ? 1.0 : static_cast<double>(static_cast<float>(static_cast<s8>(host[1])) * scale);
    ppc_state.ps[rd].SetBoth(std::bit_cast<u64>(ps0), std::bit_cast<u64>(ps1));
    return true;
  }
  default:
    return false;
  }
}

// Direct host-RAM paired-single store for all 5 valid GQR types (FLOAT/U8/U16/S8/S16).
inline bool CI_PsqStoreHost(PowerPC::PowerPCState& ppc_state, const u32* ci_dbat, u32 rs, u32 ea,
                            u8* host, u32 offset, bool single, UGQR gqr)
{
  if (HID2(ppc_state).LSQE == 0 || ppc_state.msr.LE) [[unlikely]]
    return false;
  const EQuantizeType type = gqr.st_type;
  if (type == QUANTIZE_FLOAT) [[likely]]
  {
    const u32 bytes = single ? 4u : 8u;
    if (offset > PowerPC::BAT_PAGE_SIZE - bytes) [[unlikely]]
      return false;
    CI_WriteHost<u32>(host, Common::swap32(ConvertToSingleFTZ(ppc_state.ps[rs].PS0AsU64())));
    if (!single)
      CI_WriteHost<u32>(host + sizeof(u32),
                        Common::swap32(ConvertToSingleFTZ(ppc_state.ps[rs].PS1AsU64())));
    return true;
  }
  if (CI_IsWriteInhibitedPage(ci_dbat, ea)) [[unlikely]]
    return false;
  const u32 st_scale = gqr.st_scale;
  const double ps0 = ppc_state.ps[rs].PS0AsDouble();
  const double ps1 = ppc_state.ps[rs].PS1AsDouble();
  switch (type)
  {
  case QUANTIZE_S16:
  {
    const u32 bytes = single ? 2u : 4u;
    if (offset > PowerPC::BAT_PAGE_SIZE - bytes) [[unlikely]]
      return false;
    CI_WriteHost<u16>(host, Common::swap16(static_cast<u16>(CI_ScaleAndClamp<s16>(ps0, st_scale))));
    if (!single)
      CI_WriteHost<u16>(host + 2,
                        Common::swap16(static_cast<u16>(CI_ScaleAndClamp<s16>(ps1, st_scale))));
    return true;
  }
  case QUANTIZE_U16:
  {
    const u32 bytes = single ? 2u : 4u;
    if (offset > PowerPC::BAT_PAGE_SIZE - bytes) [[unlikely]]
      return false;
    CI_WriteHost<u16>(host, Common::swap16(CI_ScaleAndClamp<u16>(ps0, st_scale)));
    if (!single)
      CI_WriteHost<u16>(host + 2, Common::swap16(CI_ScaleAndClamp<u16>(ps1, st_scale)));
    return true;
  }
  case QUANTIZE_U8:
  {
    const u32 bytes = single ? 1u : 2u;
    if (offset > PowerPC::BAT_PAGE_SIZE - bytes) [[unlikely]]
      return false;
    host[0] = CI_ScaleAndClamp<u8>(ps0, st_scale);
    if (!single)
      host[1] = CI_ScaleAndClamp<u8>(ps1, st_scale);
    return true;
  }
  case QUANTIZE_S8:
  {
    const u32 bytes = single ? 1u : 2u;
    if (offset > PowerPC::BAT_PAGE_SIZE - bytes) [[unlikely]]
      return false;
    host[0] = static_cast<u8>(CI_ScaleAndClamp<s8>(ps0, st_scale));
    if (!single)
      host[1] = static_cast<u8>(CI_ScaleAndClamp<s8>(ps1, st_scale));
    return true;
  }
  default:
    return false;
  }
}

// The same for the paired-single stores (psq_st / psq_stx): GX matrix and vertex data that games
// push through the pipe two floats at a time. Float store type only, with LSQE on; every other
// quantization type, a misaligned or page-straddling address, and anything that is not the pipe
// returns false and takes the generic handler. Callers only try this for the non-update forms.
inline bool CI_TryGatherPipePsqStore(PowerPC::PowerPCState& ppc_state, const u32* ci_dbat,
                                     UGeckoInstruction inst, bool indexed, u32 ea)
{
  const bool single = (indexed ? inst.Wx : inst.W) != 0;
  const u32 size = single ? sizeof(u32) : 2 * sizeof(u32);
  constexpr u32 gather_pipe_page_size = 0x1000;
  if ((ea & (gather_pipe_page_size - 1)) + size > gather_pipe_page_size || (ea & 3u) != 0 ||
      HID2(ppc_state).LSQE == 0)
  {
    return false;
  }
  const UGQR gqr(ppc_state.spr[SPR_GQR0 + (indexed ? inst.Ix : inst.I)]);
  if (gqr.st_type != QUANTIZE_FLOAT || !CI_IsGatherPipeWrite(ci_dbat, ea))
    return false;
  const auto& fs = ppc_state.ps[inst.RS];
  if (CI_GatherPipeAppendPsqFloat(ppc_state, fs.PS0AsU64(), fs.PS1AsU64(), single)) [[unlikely]]
    s_gpfifo->FastCheckGatherPipe();
  return true;
}
}  // namespace

// Everything the direct path declines. Takes only the record (so it can carry the chain on) and
// re-derives the effective address from the instruction word; split into hot unchecked vs cold MMU.
template <CIMemKind kind, bool checked>
inline s32 CachedInterpreter::LoadStoreFastColdBody(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  using Record =
      std::conditional_t<checked, InterpretAndCheckExceptionsOperands, CompactInstOperands>;
  const Record& operands = *static_cast<const Record*>(payload);
  if constexpr (kind == CIMemKind::STW || kind == CIMemKind::STB || kind == CIMemKind::STH ||
                kind == CIMemKind::STFS || kind == CIMemKind::STFD)
  {
    // Only the plain (non-update) forms ever target the gather pipe. rA != 0 (emitter).
    const UGeckoInstruction inst = operands.inst;
    const bool indexed = inst.OPCD == 31;
    const bool update = indexed ? ((inst.SUBOP10 >> 5) & 1) != 0 : (inst.OPCD & 1) != 0;
    const u32 ea = ppc_state.gpr[inst.RA] +
                   (indexed ? ppc_state.gpr[inst.RB] : static_cast<u32>(s32{inst.SIMM_16}));
    if (!update && CI_TryGatherPipeStore<kind>(ppc_state, ci_dbat, inst, ea))
      CI_CHAIN_EXIT(payload, sizeof(Record));
  }
  else if constexpr (kind == CIMemKind::PSQST)
  {
    // psq_st (60) / psq_stx (primary 4): the pipe has no host page, so these always land here.
    // The update forms (61, and psq_stux = sub-opcode 39 against psq_stx = 7) never target it.
    const UGeckoInstruction inst = operands.inst;
    const bool indexed = inst.OPCD == 4;
    const bool update = indexed ? (inst.SUBOP6 & 0x20) != 0 : (inst.OPCD & 1) != 0;
    const u32 ea = ppc_state.gpr[inst.RA] +
                   (indexed ? ppc_state.gpr[inst.RB] : static_cast<u32>(s32{inst.SIMM_12}));
    if (!update && CI_TryGatherPipePsqStore(ppc_state, ci_dbat, inst, indexed, ea))
      CI_CHAIN_EXIT(payload, sizeof(Record));
  }
  // Exact generic interpreter semantics for DSI/alignment/MMIO/non-fast-path cases.
  if constexpr (checked)
  {
    operands.func(operands.interpreter, operands.inst);
    // InterpretAndCheckExceptions<false>: deliver the exception and end the block (a chain member
    // returning 0 ends the chain and the block, see ExecuteOneBlock).
    if ((ppc_state.Exceptions & (EXCEPTION_DSI | EXCEPTION_PROGRAM)) != 0)
    {
      ppc_state.pc = operands.current_pc;
      ppc_state.downcount -= operands.downcount;
      operands.power_pc.CheckExceptions();
      return 0;
    }
  }
  else
  {
    if constexpr (kind == CIMemKind::LWZ || kind == CIMemKind::LHZ || kind == CIMemKind::LHA ||
                  kind == CIMemKind::STW || kind == CIMemKind::STH || kind == CIMemKind::LFS ||
                  kind == CIMemKind::STFS || kind == CIMemKind::LFD || kind == CIMemKind::STFD)
    {
      const UGeckoInstruction inst = operands.inst;
      const bool indexed = inst.OPCD == 31;
      const bool update = indexed ? ((inst.SUBOP10 >> 5) & 1) != 0 : (inst.OPCD & 1) != 0;
      const u32 base = (inst.RA == 0) ? 0u : ppc_state.gpr[inst.RA];
      const u32 ea = base + (indexed ? ppc_state.gpr[inst.RB] : static_cast<u32>(s32{inst.SIMM_16}));
      constexpr u32 size = (kind == CIMemKind::LFD || kind == CIMemKind::STFD) ? 8u :
                           (kind == CIMemKind::LHZ || kind == CIMemKind::LHA || kind == CIMemKind::STH) ? 2u : 4u;
      constexpr bool is_store = (kind == CIMemKind::STW || kind == CIMemKind::STH ||
                                 kind == CIMemKind::STFS || kind == CIMemKind::STFD);
      u8* const page = CI_PagePtr(ci_pages, ea);
      const u32 offset = ea & CI_PAGE_OFFSET_MASK;
      if (page != nullptr && !ppc_state.msr.LE && offset <= PowerPC::BAT_PAGE_SIZE - size &&
          (!is_store || !CI_IsWriteInhibitedPage(ci_dbat, ea)))
      {
        u8* const host = page + offset;
        if constexpr (kind == CIMemKind::LWZ)
          ppc_state.gpr[inst.RD] = Common::swap32(CI_ReadHost<u32>(host));
        else if constexpr (kind == CIMemKind::LHZ)
          ppc_state.gpr[inst.RD] = static_cast<u32>(Common::swap16(CI_ReadHost<u16>(host)));
        else if constexpr (kind == CIMemKind::LHA)
          ppc_state.gpr[inst.RD] = static_cast<u32>(static_cast<s32>(static_cast<s16>(Common::swap16(CI_ReadHost<u16>(host)))));
        else if constexpr (kind == CIMemKind::STW)
          CI_WriteHost<u32>(host, Common::swap32(ppc_state.gpr[inst.RS]));
        else if constexpr (kind == CIMemKind::STH)
          CI_WriteHost<u16>(host, Common::swap16(static_cast<u16>(ppc_state.gpr[inst.RS])));
        else if constexpr (kind == CIMemKind::LFS)
          ppc_state.ps[inst.FD].Fill(CI_FastConvertToDouble(Common::swap32(CI_ReadHost<u32>(host))));
        else if constexpr (kind == CIMemKind::STFS)
          CI_WriteHost<u32>(host, Common::swap32(ConvertToSingle(ppc_state.ps[inst.FS].PS0AsU64())));
        else if constexpr (kind == CIMemKind::LFD)
          ppc_state.ps[inst.FD].SetPS0(Common::swap64(CI_ReadHost<u64>(host)));
        else if constexpr (kind == CIMemKind::STFD)
          CI_WriteHost<u64>(host, Common::swap64(ppc_state.ps[inst.FS].PS0AsU64()));
        if (update)
          ppc_state.gpr[inst.RA] = ea;
        CI_CHAIN_EXIT(payload, sizeof(Record));
      }
    }
    Interpreter::GetInterpreterOp(operands.inst)(*s_interpreter, operands.inst);
  }
  CI_CHAIN_EXIT(payload, sizeof(Record));
}

template <CIMemKind kind>
[[gnu::noinline]] s32 CachedInterpreter::LoadStoreFastCold(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  return LoadStoreFastColdBody<kind, false>(ppc_state, payload, ci_pages, ci_dbat);
}

template <CIMemKind kind>
[[gnu::cold, gnu::noinline]] s32
CachedInterpreter::LoadStoreFastColdChecked(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  return LoadStoreFastColdBody<kind, true>(ppc_state, payload, ci_pages, ci_dbat);
}

// RewindBox CIR+: out-of-line quantized U8/S8/U16/S16 PSQ host-RAM path so LoadStoreFast<PSQL/PSQST>
// stays a compact leaf handler on the hot QUANTIZE_FLOAT path without spilling registers.
template <CIMemKind kind, bool indexed, bool update, bool checked>
inline s32 CachedInterpreter::LoadStoreFastPsqQuantizedBody(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  using Record =
      std::conditional_t<checked, InterpretAndCheckExceptionsOperands, CompactInstOperands>;
  const UGeckoInstruction inst = static_cast<const Record*>(payload)->inst;
  const u32 ea =
      ppc_state.gpr[inst.RA] + (indexed ? ppc_state.gpr[inst.RB] : static_cast<u32>(s32{inst.SIMM_12}));
  u8* const page = CI_PagePtr(ci_pages, ea);
  if (page == nullptr) [[unlikely]]
  {
    if constexpr (checked)
      CI_MUSTTAIL return LoadStoreFastColdChecked<kind>(ppc_state, payload, ci_pages, ci_dbat);
    else
      CI_MUSTTAIL return LoadStoreFastCold<kind>(ppc_state, payload, ci_pages, ci_dbat);
  }
  const u32 offset = ea & CI_PAGE_OFFSET_MASK;
  u8* const host = page + offset;
  const bool single = (indexed ? inst.Wx : inst.W) != 0;
  const UGQR gqr(ppc_state.spr[SPR_GQR0 + (indexed ? inst.Ix : inst.I)]);
  bool ok = false;
  if constexpr (kind == CIMemKind::PSQL)
    ok = CI_PsqLoadHost(ppc_state, inst.RD, host, offset, single, gqr);
  else
    ok = CI_PsqStoreHost(ppc_state, ci_dbat, inst.RS, ea, host, offset, single, gqr);
  if (!ok) [[unlikely]]
  {
    if constexpr (checked)
      CI_MUSTTAIL return LoadStoreFastColdChecked<kind>(ppc_state, payload, ci_pages, ci_dbat);
    else
      CI_MUSTTAIL return LoadStoreFastCold<kind>(ppc_state, payload, ci_pages, ci_dbat);
  }
  if constexpr (update)
    ppc_state.gpr[inst.RA] = ea;
  CI_CHAIN_EXIT(payload, sizeof(Record));
}

template <CIMemKind kind, bool indexed, bool update>
[[gnu::noinline]] s32 CachedInterpreter::LoadStoreFastPsqQuantized(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  return LoadStoreFastPsqQuantizedBody<kind, indexed, update, false>(ppc_state, payload, ci_pages, ci_dbat);
}

template <CIMemKind kind, bool indexed, bool update>
[[gnu::cold, gnu::noinline]] s32
CachedInterpreter::LoadStoreFastPsqQuantizedChecked(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  return LoadStoreFastPsqQuantizedBody<kind, indexed, update, true>(ppc_state, payload, ci_pages, ci_dbat);
}

template <CIMemKind kind, bool indexed, bool update, bool checked>
inline s32 CachedInterpreter::LoadStoreFastBody(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  using Record =
      std::conditional_t<checked, InterpretAndCheckExceptionsOperands, CompactInstOperands>;
  const UGeckoInstruction inst = static_cast<const Record*>(payload)->inst;

  // rA != 0 is guaranteed by the emitter (rA == 0 forms stay on the generic handler), except for dcbz,
  // whose usual spelling is `dcbz 0, rB`.
  constexpr bool is_psq = kind == CIMemKind::PSQL || kind == CIMemKind::PSQST;
  u32 ea = indexed ? ppc_state.gpr[inst.RB] :
                     static_cast<u32>(is_psq ? s32{inst.SIMM_12} : s32{inst.SIMM_16});
  if constexpr (kind == CIMemKind::DCBZ)
    ea += inst.RA != 0 ? ppc_state.gpr[inst.RA] : 0;
  else
    ea += ppc_state.gpr[inst.RA];
  u8* const page = CI_PagePtr(ci_pages, ea);
  if (page == nullptr || (ea & CI_AlignMask(kind)) != 0) [[unlikely]]
  {
    if constexpr (checked)
      CI_MUSTTAIL return LoadStoreFastColdChecked<kind>(ppc_state, payload, ci_pages, ci_dbat);
    else
      CI_MUSTTAIL return LoadStoreFastCold<kind>(ppc_state, payload, ci_pages, ci_dbat);
  }
  const u32 offset = ea & CI_PAGE_OFFSET_MASK;
  u8* const host = page + offset;

  if constexpr (CI_IsSubWordStore(kind))
  {
    if (CI_IsWriteInhibitedPage(ci_dbat, ea)) [[unlikely]]
    {
      if constexpr (checked)
        CI_MUSTTAIL return LoadStoreFastColdChecked<kind>(ppc_state, payload, ci_pages, ci_dbat);
      else
        CI_MUSTTAIL return LoadStoreFastCold<kind>(ppc_state, payload, ci_pages, ci_dbat);
    }
  }

  switch (kind)
  {
  case CIMemKind::LWZ:
    ppc_state.gpr[inst.RD] = Common::swap32(CI_ReadHost<u32>(host));
    break;
  case CIMemKind::LBZ:
    ppc_state.gpr[inst.RD] = *host;
    break;
  case CIMemKind::LHZ:
    ppc_state.gpr[inst.RD] = Common::swap16(CI_ReadHost<u16>(host));
    break;
  case CIMemKind::LHA:
    ppc_state.gpr[inst.RD] =
        static_cast<u32>(s32{static_cast<s16>(Common::swap16(CI_ReadHost<u16>(host)))});
    break;
  case CIMemKind::LWBR:
    ppc_state.gpr[inst.RD] = CI_ReadHost<u32>(host);
    break;
  case CIMemKind::LHBR:
    ppc_state.gpr[inst.RD] = CI_ReadHost<u16>(host);
    break;
  case CIMemKind::STW:
    CI_WriteHost<u32>(host, Common::swap32(ppc_state.gpr[inst.RS]));
    break;
  case CIMemKind::STB:
    *host = static_cast<u8>(ppc_state.gpr[inst.RS]);
    break;
  case CIMemKind::STH:
    CI_WriteHost<u16>(host, Common::swap16(static_cast<u16>(ppc_state.gpr[inst.RS])));
    break;
  case CIMemKind::STWBR:
    CI_WriteHost<u32>(host, ppc_state.gpr[inst.RS]);
    break;
  case CIMemKind::STHBR:
    CI_WriteHost<u16>(host, static_cast<u16>(ppc_state.gpr[inst.RS]));
    break;
  case CIMemKind::LFS:
    ppc_state.ps[inst.FD].Fill(CI_FastConvertToDouble(Common::swap32(CI_ReadHost<u32>(host))));
    break;
  case CIMemKind::STFS:
    CI_WriteHost<u32>(host, Common::swap32(ConvertToSingle(ppc_state.ps[inst.FS].PS0AsU64())));
    break;
  case CIMemKind::STFIW:
    CI_WriteHost<u32>(host, Common::swap32(static_cast<u32>(ppc_state.ps[inst.FS].PS0AsU64())));
    break;
  case CIMemKind::LFD:
  case CIMemKind::STFD:
    // The second word may sit on the next BAT page, which need not be host-contiguous.
    if (offset > PowerPC::BAT_PAGE_SIZE - sizeof(u64)) [[unlikely]]
    {
      if constexpr (checked)
        CI_MUSTTAIL return LoadStoreFastColdChecked<kind>(ppc_state, payload, ci_pages, ci_dbat);
      else
        CI_MUSTTAIL return LoadStoreFastCold<kind>(ppc_state, payload, ci_pages, ci_dbat);
    }
    if constexpr (kind == CIMemKind::LFD)
      ppc_state.ps[inst.FD].SetPS0(Common::swap64(CI_ReadHost<u64>(host)));
    else
      CI_WriteHost<u64>(host, Common::swap64(ppc_state.ps[inst.FS].PS0AsU64()));
    break;
  case CIMemKind::LMW:
  case CIMemKind::STMW:
  {
    // inst.RD and inst.RS are the same field: the first register of the run r..r31.
    const u32 first = inst.RD;
    const u32 bytes = (32 - first) * sizeof(u32);
    if (offset + bytes > PowerPC::BAT_PAGE_SIZE || ppc_state.msr.LE) [[unlikely]]
    {
      if constexpr (checked)
        CI_MUSTTAIL return LoadStoreFastColdChecked<kind>(ppc_state, payload, ci_pages, ci_dbat);
      else
        CI_MUSTTAIL return LoadStoreFastCold<kind>(ppc_state, payload, ci_pages, ci_dbat);
    }
    u8* p = host;
    for (u32 r = first; r < 32; ++r, p += sizeof(u32))
    {
      if constexpr (kind == CIMemKind::LMW)
        ppc_state.gpr[r] = Common::swap32(CI_ReadHost<u32>(p));
      else
        CI_WriteHost<u32>(p, Common::swap32(ppc_state.gpr[r]));
    }
    break;
  }
  case CIMemKind::PSQL:
  case CIMemKind::PSQST:
  {
    const bool single = (indexed ? inst.Wx : inst.W) != 0;
    const UGQR gqr(ppc_state.spr[SPR_GQR0 + (indexed ? inst.Ix : inst.I)]);
    const EQuantizeType type =
        (kind == CIMemKind::PSQL) ? gqr.ld_type.Value() : gqr.st_type.Value();
    if (HID2(ppc_state).LSQE == 0 || ppc_state.msr.LE) [[unlikely]]
    {
      if constexpr (checked)
        CI_MUSTTAIL return LoadStoreFastColdChecked<kind>(ppc_state, payload, ci_pages, ci_dbat);
      else
        CI_MUSTTAIL return LoadStoreFastCold<kind>(ppc_state, payload, ci_pages, ci_dbat);
    }
    if (type != QUANTIZE_FLOAT) [[unlikely]]
    {
      if constexpr (kind == CIMemKind::PSQL && !indexed && !update && !checked)
      {
        if (type == QUANTIZE_S16) [[likely]]
        {
          const u32 bytes = single ? 2u : 4u;
          if (offset <= PowerPC::BAT_PAGE_SIZE - bytes) [[likely]]
          {
            CI_LoadPsqS16Host(ppc_state, inst.RD, host, single,
                              kCIR_DequantizeTable[gqr.ld_scale]);
            CI_CHAIN_EXIT(payload, sizeof(Record));
          }
        }
      }
      if constexpr (checked)
        CI_MUSTTAIL return LoadStoreFastPsqQuantizedChecked<kind, indexed, update>(ppc_state,
                                                                                   payload, ci_pages, ci_dbat);
      else
        CI_MUSTTAIL return LoadStoreFastPsqQuantized<kind, indexed, update>(ppc_state, payload, ci_pages, ci_dbat);
    }
    if ((ea & 3u) != 0 || (!single && offset > PowerPC::BAT_PAGE_SIZE - 2 * sizeof(u32)))
        [[unlikely]]
    {
      if constexpr (checked)
        CI_MUSTTAIL return LoadStoreFastColdChecked<kind>(ppc_state, payload, ci_pages, ci_dbat);
      else
        CI_MUSTTAIL return LoadStoreFastCold<kind>(ppc_state, payload, ci_pages, ci_dbat);
    }
    if constexpr (kind == CIMemKind::PSQL)
    {
      CI_LoadPsqFloatPairHost(ppc_state, inst.RD, host, single);
    }
    else
    {
      CI_WriteHost<u32>(host, Common::swap32(ConvertToSingleFTZ(ppc_state.ps[inst.RS].PS0AsU64())));
      if (!single)
      {
        CI_WriteHost<u32>(host + sizeof(u32),
                          Common::swap32(ConvertToSingleFTZ(ppc_state.ps[inst.RS].PS1AsU64())));
      }
    }
    break;
  }
  case CIMemKind::DCBZ:
    // Interpreter::dcbz: alignment exception without HID0.DCE, and the low-MEM1 hack skips the clear.
    if (!HID0(ppc_state).DCE ||
        (s_low_dcbz_hack && ea >= 0x80000000 && ea < 0x80008000)) [[unlikely]]
    {
      if constexpr (checked)
        CI_MUSTTAIL return LoadStoreFastColdChecked<kind>(ppc_state, payload, ci_pages, ci_dbat);
      else
        CI_MUSTTAIL return LoadStoreFastCold<kind>(ppc_state, payload, ci_pages, ci_dbat);
    }
    std::memset(page + (offset & ~u32{31}), 0, 32);
    break;
  }

  if constexpr (update)
    ppc_state.gpr[inst.RA] = ea;
  CI_CHAIN_EXIT(payload, sizeof(Record));
}

template <CIMemKind kind, bool indexed, bool update>
s32 CachedInterpreter::LoadStoreFast(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  return LoadStoreFastBody<kind, indexed, update, false>(ppc_state, payload, ci_pages, ci_dbat);
}

template <CIMemKind kind, bool indexed, bool update>
[[gnu::cold]] s32 CachedInterpreter::LoadStoreFastCheckedImpl(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  return LoadStoreFastBody<kind, indexed, update, true>(ppc_state, payload, ci_pages, ci_dbat);
}

[[gnu::cold]] s32 CachedInterpreter::LoadStoreFast(std::ostream& stream, const void* payload)
{
  const auto& operands = *static_cast<const CompactInstOperands*>(payload);
  fmt::println(stream, "LoadStoreFast(inst={:#010x})", operands.inst.hex);
  return sizeof(AnyCallback) + sizeof(CompactInstOperands);
}

[[gnu::cold]] s32 CachedInterpreter::LoadStoreFastChecked(std::ostream& stream, const void* payload)
{
  const auto& operands = *static_cast<const InterpretAndCheckExceptionsOperands*>(payload);
  fmt::println(stream, "LoadStoreFastChecked(pc={:#010x}, inst={:#010x}, downcount={})",
               operands.current_pc, operands.inst.hex, operands.downcount);
  return sizeof(AnyCallback) + sizeof(operands);
}

// Shared tail of BranchCond / CmpBranch: pick the successor record. Mid-block, taken falls into the
// exit records that follow and not-taken hops over them; as the last op it is a plain chain exit.
// Expects `taken`, `operands`, `payload`, and the template parameter mid_block in scope.
#define CI_BRANCH_SUCCESSOR(OPERANDS)                                                              \
  do                                                                                               \
  {                                                                                                \
    if constexpr (mid_block)                                                                       \
    {                                                                                              \
      const u8* const ci_exits = static_cast<const u8*>(payload) + sizeof(OPERANDS);               \
      if (taken)                                                                                   \
      {                                                                                            \
        std::uintptr_t ci_slot;                                                                    \
        std::memcpy(&ci_slot, ci_exits, sizeof(ci_slot));                                          \
        if (s_chain_links && (ci_slot & NONCHAIN_TAG) == 0) [[likely]]                             \
        {                                                                                          \
          CI_SPLIT_BR_BARRIER();                                                                    \
          CI_MUSTTAIL return reinterpret_cast<AnyCallback>(ci_slot)(                               \
              ppc_state, ci_exits + sizeof(AnyCallback), ci_pages, ci_dbat);                                          \
        }                                                                                          \
        return static_cast<s32>(ci_exits - s_chain_base);                                          \
      }                                                                                            \
      const u8* const ci_cont = ci_exits + operands.skip;                                          \
      std::uintptr_t ci_slot;                                                                      \
      std::memcpy(&ci_slot, ci_cont, sizeof(ci_slot));                                             \
      if (s_chain_links && (ci_slot & NONCHAIN_TAG) == 0) [[likely]]                               \
      {                                                                                            \
        CI_SPLIT_BR_BARRIER();                                                                      \
        CI_MUSTTAIL return reinterpret_cast<AnyCallback>(ci_slot)(                                 \
            ppc_state, ci_cont + sizeof(AnyCallback), ci_pages, ci_dbat);                                             \
      }                                                                                            \
      return static_cast<s32>(ci_cont - s_chain_base);                                             \
    }                                                                                              \
    else                                                                                           \
    {                                                                                              \
      CI_CHAIN_EXIT(payload, sizeof(OPERANDS));                                                    \
    }                                                                                              \
  } while (false)

// iCube: specialized conditional branch. See the declaration. State written is exactly what
// InterpretBcx / InterpretBclr write for the same instruction (pc, npc, CTR); LK forms and the
// CTR-and-condition forms stay on those handlers.
template <u32 cr_bit, bool dec_ctr, bool to_lr, bool mid_block>
s32 CachedInterpreter::BranchCond(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  const auto& operands = *static_cast<const CondBranchOperands*>(payload);
  const UGeckoInstruction inst = operands.inst;
  const u32 pc = operands.current_pc;
  // BO / BI sit in the same instruction bits for bc and bclr.
  const u32 bo = inst.BO;
  ppc_state.pc = pc;

  bool taken;
  if constexpr (dec_ctr)
  {
    const u32 ctr = --CTR(ppc_state);
    taken = (((ctr != 0) ^ (bo >> 1)) & 1) != 0;
  }
  else
  {
    const u64 cr = ppc_state.cr.fields[inst.BI >> 2];
    bool bit;
    if constexpr (cr_bit == 0)  // LT
      bit = ((cr >> PowerPC::CR_EMU_LT_BIT) & 1) != 0;
    else if constexpr (cr_bit == 1)  // GT
      bit = static_cast<s64>(cr) > 0;
    else if constexpr (cr_bit == 2)  // EQ
      bit = (cr & 0xFFFFFFFF) == 0;
    else  // SO
      bit = ((cr >> PowerPC::CR_EMU_SO_BIT) & 1) != 0;
    taken = bit == (((bo >> 3) & 1) != 0);
  }

  u32 destination;
  if constexpr (to_lr)
  {
    destination = LR(ppc_state) & ~u32{3};
  }
  else
  {
    destination = static_cast<u32>(s32{static_cast<s16>(inst.BD << 2)});
    if (!inst.AA)
      destination += pc;
  }
  ppc_state.npc = taken ? destination : pc + 4;
  CI_BRANCH_SUCCESSOR(CondBranchOperands);
}

template <int cmp, u32 cr_bit, bool mid_block>
s32 CachedInterpreter::CmpBranch(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  const auto& operands = *static_cast<const CmpBranchOperands*>(payload);
  const UGeckoInstruction inst = operands.inst;
  const u32 pc = operands.current_pc;

  // The compare, exactly as the CMP_* micro-ops do it.
  bool less;
  bool greater;
  if constexpr (cmp == 0 || cmp == 2)
  {
    const s32 a = static_cast<s32>(ppc_state.gpr[operands.ra]);
    const s32 b = cmp == 0 ? static_cast<s32>(ppc_state.gpr[operands.rb]) :
                             s32{static_cast<s16>(operands.imm & 0xFFFF)};
    less = a < b;
    greater = a > b;
  }
  else
  {
    const u32 a = ppc_state.gpr[operands.ra];
    const u32 b = cmp == 1 ? ppc_state.gpr[operands.rb] : (operands.imm & 0xFFFFu);
    less = a < b;
    greater = a > b;
  }
  CI_WriteCompare(ppc_state, operands.crfd, less, greater);

  // The branch, exactly as BranchCond does it, from the comparison just made.
  ppc_state.pc = pc;
  bool bit;
  if constexpr (cr_bit == 0)
    bit = less;
  else if constexpr (cr_bit == 1)
    bit = greater;
  else if constexpr (cr_bit == 2)
    bit = !less && !greater;
  else
    bit = ppc_state.GetXER_SO() != 0;
  const bool taken = bit == (((inst.BO >> 3) & 1) != 0);
  u32 destination = static_cast<u32>(s32{static_cast<s16>(inst.BD << 2)});
  if (!inst.AA)
    destination += pc;
  ppc_state.npc = taken ? destination : pc + 4;
  CI_BRANCH_SUCCESSOR(CmpBranchOperands);
}

[[gnu::cold]] s32 CachedInterpreter::CmpBranch(std::ostream& stream, const void* payload)
{
  const auto& operands = *static_cast<const CmpBranchOperands*>(payload);
  fmt::println(stream, "CmpBranch(pc={:#010x}, inst={:#010x}, ra={}, rb={}, crfd={}, imm={:#x})",
               operands.current_pc, operands.inst.hex, operands.ra, operands.rb, operands.crfd,
               operands.imm);
  return sizeof(AnyCallback) + sizeof(operands);
}

[[gnu::cold]] CachedInterpreter::AnyCallback CachedInterpreter::GetCmpBranchCallback(int cmp, u32 cr_bit,
                                                                       bool mid_block)
{
#define CI_CB_FORM(CMP, BIT)                                                                       \
  (mid_block ? AnyCallback{CmpBranch<CMP, BIT, true>} : AnyCallback{CmpBranch<CMP, BIT, false>})
#define CI_CB_BITS(CMP)                                                                            \
  switch (cr_bit & 3)                                                                              \
  {                                                                                                \
  case 0:                                                                                          \
    return CI_CB_FORM(CMP, 0);                                                                     \
  case 1:                                                                                          \
    return CI_CB_FORM(CMP, 1);                                                                     \
  case 2:                                                                                          \
    return CI_CB_FORM(CMP, 2);                                                                     \
  default:                                                                                         \
    return CI_CB_FORM(CMP, 3);                                                                     \
  }
  switch (cmp)
  {
  case 0:
    CI_CB_BITS(0)
  case 1:
    CI_CB_BITS(1)
  case 2:
    CI_CB_BITS(2)
  default:
    CI_CB_BITS(3)
  }
#undef CI_CB_BITS
#undef CI_CB_FORM
}

[[gnu::cold]] s32 CachedInterpreter::BranchCond(std::ostream& stream, const void* payload)
{
  const auto& operands = *static_cast<const CondBranchOperands*>(payload);
  fmt::println(stream, "BranchCond(pc={:#010x}, inst={:#010x}, skip={})", operands.current_pc,
               operands.inst.hex, operands.skip);
  return sizeof(AnyCallback) + sizeof(operands);
}

[[gnu::cold]] CachedInterpreter::AnyCallback CachedInterpreter::GetBranchCondCallback(u32 cr_bit, bool dec_ctr,
                                                                        bool to_lr, bool mid_block)
{
#define CI_BC_FORM(BIT, CTRF, LRF)                                                                 \
  (mid_block ? AnyCallback{BranchCond<BIT, CTRF, LRF, true>} :                                     \
               AnyCallback{BranchCond<BIT, CTRF, LRF, false>})
#define CI_BC_TARGET(BIT, CTRF) (to_lr ? CI_BC_FORM(BIT, CTRF, true) : CI_BC_FORM(BIT, CTRF, false))
  if (dec_ctr)
    return CI_BC_TARGET(0, true);
  switch (cr_bit & 3)
  {
  case 0:
    return CI_BC_TARGET(0, false);
  case 1:
    return CI_BC_TARGET(1, false);
  case 2:
    return CI_BC_TARGET(2, false);
  default:
    return CI_BC_TARGET(3, false);
  }
#undef CI_BC_TARGET
#undef CI_BC_FORM
}

// RewindBox CIR+: shared out-of-line miss handler for folded LinkBlock trampolines. Because
// LinkBlockOperands sits at offset 0 of every folded payload, the 2-way global target cache and
// s_dyn_fill_slot protocol work identically to LinkBlock while keeping every hot branch-link
// handler a zero-frame ARM64 leaf function.
[[gnu::noinline]] s32 CachedInterpreter::LinkBlockDynMiss(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  const auto& link = *static_cast<const LinkBlockOperands*>(payload);
  if (s_dyn_target_cache)
  {
    const CIRTargetCacheSet& set = s_target_cache[CIR_TargetCacheIndex(ppc_state.pc)];
    const u32 cur_flags = static_cast<u32>(ppc_state.feature_flags);
    const CIRTargetCacheEntry* hit = nullptr;
    if (set.ways[0].cb != nullptr && set.ways[0].pc == ppc_state.pc &&
        set.ways[0].generation == s_dyn_generation && set.ways[0].flags == cur_flags)
    {
      hit = &set.ways[0];
    }
    else if (set.ways[1].cb != nullptr && set.ways[1].pc == ppc_state.pc &&
             set.ways[1].generation == s_dyn_generation && set.ways[1].flags == cur_flags)
    {
      hit = &set.ways[1];
    }
    if (hit != nullptr)
    {
      if (s_ras_fill_slot != nullptr) [[unlikely]]
      {
        CIRDirectTarget* const fill = s_ras_fill_slot;
        s_ras_fill_slot = nullptr;
        if (s_ras_fill_pc == ppc_state.pc && s_ras_fill_flags == cur_flags &&
            hit->cb != AnyCallback{ChainToNonChainEntry})
        {
          fill->cb = hit->cb;
          fill->payload = hit->payload;
          fill->pc = ppc_state.pc;
          fill->flags = cur_flags;
          fill->generation = s_dyn_generation;
          fill->rel = 0;
        }
      }
      if (++s_linked_hops >= CIR_MAX_LINKED_HOPS) [[unlikely]]
        return 0;
      CI_MUSTTAIL return hit->cb(ppc_state, hit->payload, ci_pages, ci_dbat);
    }
  }
  if (s_dyn_linking)
    s_dyn_fill_slot = const_cast<LinkBlockOperands*>(&link);
  return 0;
}

// Shared dual-edge tail for conditional static branches (BranchCondLink, CmpBranchLink,
// AddiCmpBranchLink). Both edges[0] (fallthrough) and edges[1] (taken) are statically patched by
// WriteLinkBlock -> PatchStaticEdge (zero dyn/generation/flags traffic, compact 48-56 B records),
// while two explicit conditional arms keep Apple Silicon's conditional TAGE predictor, GHR bit,
// and separate non-aliasing ITTAGE BR sites active for taken vs fallthrough.
#define CI_FOLLOW_COND_STATIC(OPS, TAKEN)                                                          \
  do                                                                                               \
  {                                                                                                \
    ppc_state.downcount -= (OPS).downcount;                                                        \
    if (TAKEN)                                                                                     \
    {                                                                                              \
      const u32 ci_pc = (OPS).taken_pc;                                                            \
      ppc_state.pc = ci_pc;                                                                        \
      if (ppc_state.downcount <= 0) [[unlikely]]                                                   \
      {                                                                                            \
        ppc_state.npc = ci_pc;                                                                     \
        return 0;                                                                                  \
      }                                                                                            \
      if ((OPS).edges[1].cb != nullptr) [[likely]]                                                 \
      {                                                                                            \
        CI_SPLIT_BR_BARRIER();                                                                      \
        CI_MUSTTAIL return (OPS).edges[1].cb(ppc_state, (OPS).edges[1].payload, ci_pages, ci_dbat);                   \
      }                                                                                            \
      ppc_state.npc = ci_pc;                                                                       \
      return 0;                                                                                    \
    }                                                                                              \
    const u32 ci_pc = (OPS).fallthrough_pc;                                                        \
    ppc_state.pc = ci_pc;                                                                          \
    if (ppc_state.downcount <= 0) [[unlikely]]                                                     \
    {                                                                                              \
      ppc_state.npc = ci_pc;                                                                       \
      return 0;                                                                                    \
    }                                                                                              \
    if ((OPS).edges[0].cb != nullptr) [[likely]]                                                   \
    {                                                                                              \
      CI_SPLIT_BR_BARRIER();                                                                        \
      CI_MUSTTAIL return (OPS).edges[0].cb(ppc_state, (OPS).edges[0].payload, ci_pages, ci_dbat);                     \
    }                                                                                              \
    ppc_state.npc = ci_pc;                                                                         \
    return 0;                                                                                      \
  } while (false)

// Shared tail for mid-block conditional static links (BranchCondMidLink, CmpBranchMidLink):
// taken exits directly through its statically patched CIRStaticEdge (eliminating the trailing
// 104 B LinkBlock record and second indirect hop); not-taken chains linearly into the immediately
// following continuation record with zero skip/tag check and a separate BR site.
#define CI_FOLLOW_MID_COND_STATIC(OPS, TAKEN, OPS_SIZE)                                            \
  do                                                                                               \
  {                                                                                                \
    if (TAKEN)                                                                                     \
    {                                                                                              \
      const u32 ci_pc = (OPS).taken_pc;                                                            \
      ppc_state.pc = ci_pc;                                                                        \
      ppc_state.downcount -= (OPS).downcount;                                                      \
      if (ppc_state.downcount <= 0) [[unlikely]]                                                   \
      {                                                                                            \
        ppc_state.npc = ci_pc;                                                                     \
        return 0;                                                                                  \
      }                                                                                            \
      if ((OPS).taken_edge.cb != nullptr) [[likely]]                                               \
      {                                                                                            \
        CI_SPLIT_BR_BARRIER();                                                                      \
        CI_MUSTTAIL return (OPS).taken_edge.cb(ppc_state, (OPS).taken_edge.payload, ci_pages, ci_dbat);               \
      }                                                                                            \
      ppc_state.npc = ci_pc;                                                                       \
      return 0;                                                                                    \
    }                                                                                              \
    CI_SPLIT_BR_BARRIER();                                                                          \
    CI_CHAIN_EXIT(payload, (OPS_SIZE));                                                            \
  } while (false)

// Shared fast-return tail for blr-folded LinkBlock trampolines (CondBlrLink, EpilogueBlrLink,
// OpBlrLink). Checks L1D RAS first, then per-site dyn, then LinkBlockDynMiss.
#define CI_FOLLOW_BLR_EXIT(LINK_REF, NEXT_PC)                                                      \
  do                                                                                               \
  {                                                                                                \
    ppc_state.pc = (NEXT_PC);                                                                      \
    ppc_state.downcount -= (LINK_REF).downcount;                                                   \
    if (ppc_state.downcount <= 0) [[unlikely]]                                                     \
    {                                                                                              \
      ppc_state.npc = (NEXT_PC);                                                                   \
      return 0;                                                                                    \
    }                                                                                              \
    const u32 ci_flags = static_cast<u32>(ppc_state.feature_flags);                                \
    CIRAnyCallback ci_ras_cb = nullptr;                                                            \
    const void* ci_ras_payload = nullptr;                                                          \
    CIRDirectTarget* ci_ras_fill = nullptr;                                                        \
    if (CIR_TryPopRas((NEXT_PC), ci_flags, &ci_ras_cb, &ci_ras_payload, &ci_ras_fill)) [[likely]]  \
    {                                                                                              \
      CI_MUSTTAIL return ci_ras_cb(ppc_state, ci_ras_payload, ci_pages, ci_dbat);                                     \
    }                                                                                              \
    if ((LINK_REF).dyn.cb != nullptr && (LINK_REF).dyn.pc == (NEXT_PC) &&                          \
        (LINK_REF).dyn.generation == s_dyn_generation && (LINK_REF).dyn.flags == ci_flags)         \
    {                                                                                              \
      if (ci_ras_fill != nullptr) [[unlikely]]                                                     \
      {                                                                                            \
        ci_ras_fill->cb = (LINK_REF).dyn.cb;                                                       \
        ci_ras_fill->payload = (LINK_REF).dyn.payload;                                             \
        ci_ras_fill->pc = (NEXT_PC);                                                               \
        ci_ras_fill->flags = ci_flags;                                                             \
        ci_ras_fill->generation = s_dyn_generation;                                                \
        ci_ras_fill->rel = 0;                                                                      \
      }                                                                                            \
      CI_MUSTTAIL return (LINK_REF).dyn.cb(ppc_state, (LINK_REF).dyn.payload, ci_pages, ci_dbat);                     \
    }                                                                                              \
    if (ci_ras_fill != nullptr) [[unlikely]]                                                       \
    {                                                                                              \
      s_ras_fill_slot = ci_ras_fill;                                                               \
      s_ras_fill_pc = (NEXT_PC);                                                                   \
      s_ras_fill_flags = ci_flags;                                                                 \
    }                                                                                              \
    ppc_state.npc = (NEXT_PC);                                                                     \
    CI_MUSTTAIL return LinkBlockDynMiss(ppc_state, payload, ci_pages, ci_dbat);                                       \
  } while (false)

template <u32 cr_bit, bool dec_ctr>
s32 CachedInterpreter::BranchCondLink(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  static_assert(offsetof(CondBranchLinkOperands, edges) == 0);
  static_assert(sizeof(CondBranchLinkOperands) == 48 &&
                sizeof(CondBranchLinkOperands) % alignof(AnyCallback) == 0);
  const auto& operands = *static_cast<const CondBranchLinkOperands*>(payload);

  bool taken;
  if constexpr (dec_ctr)
  {
    const u32 ctr = --CTR(ppc_state);
    taken = (ctr != 0) != (operands.bo_val != 0);
  }
  else
  {
    const u64 cr = ppc_state.cr.fields[operands.crfd];
    bool bit;
    if constexpr (cr_bit == 0)  // LT
      bit = ((cr >> PowerPC::CR_EMU_LT_BIT) & 1) != 0;
    else if constexpr (cr_bit == 1)  // GT
      bit = static_cast<s64>(cr) > 0;
    else  // EQ
      bit = (cr & 0xFFFFFFFF) == 0;
    taken = static_cast<u8>(bit) == operands.bo_val;
  }

  CI_FOLLOW_COND_STATIC(operands, taken);
}

[[gnu::cold]] s32 CachedInterpreter::BranchCondLink(std::ostream& stream, const void* payload)
{
  const auto& operands = *static_cast<const CondBranchLinkOperands*>(payload);
  fmt::println(stream,
               "BranchCondLink(downcount={}, taken={:#010x} [{}], fall={:#010x} [{}])",
               operands.downcount, operands.taken_pc, operands.edges[1].cb != nullptr,
               operands.fallthrough_pc, operands.edges[0].cb != nullptr);
  return sizeof(AnyCallback) + sizeof(operands);
}

[[gnu::cold]] CachedInterpreter::AnyCallback CachedInterpreter::GetBranchCondLinkCallback(u32 cr_bit,
                                                                            bool dec_ctr)
{
  if (dec_ctr)
    return AnyCallback{BranchCondLink<0, true>};
  switch (cr_bit & 3)
  {
  case 0:
    return AnyCallback{BranchCondLink<0, false>};
  case 1:
    return AnyCallback{BranchCondLink<1, false>};
  case 2:
    return AnyCallback{BranchCondLink<2, false>};
  default:
    return nullptr;
  }
}

[[gnu::cold]] std::vector<CachedInterpreter::AnyCallback> CachedInterpreter::GetBranchCondLinkCallbacks()
{
  return {
      AnyCallback{BranchCondLink<0, true>},
      AnyCallback{BranchCondLink<0, false>},
      AnyCallback{BranchCondLink<1, false>},
      AnyCallback{BranchCondLink<2, false>},
  };
}

template <u32 cr_bit, bool dec_ctr>
s32 CachedInterpreter::BranchCondMidLink(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  static_assert(offsetof(CondBranchMidLinkOperands, taken_edge) == 0);
  static_assert(sizeof(CondBranchMidLinkOperands) == 32 &&
                sizeof(CondBranchMidLinkOperands) % alignof(AnyCallback) == 0);
  const auto& operands = *static_cast<const CondBranchMidLinkOperands*>(payload);

  bool taken;
  if constexpr (dec_ctr)
  {
    const u32 ctr = --CTR(ppc_state);
    taken = (ctr != 0) != (operands.bo_val != 0);
  }
  else
  {
    const u64 cr = ppc_state.cr.fields[operands.crfd];
    bool bit;
    if constexpr (cr_bit == 0)  // LT
      bit = ((cr >> PowerPC::CR_EMU_LT_BIT) & 1) != 0;
    else if constexpr (cr_bit == 1)  // GT
      bit = static_cast<s64>(cr) > 0;
    else  // EQ
      bit = (cr & 0xFFFFFFFF) == 0;
    taken = static_cast<u8>(bit) == operands.bo_val;
  }

  CI_FOLLOW_MID_COND_STATIC(operands, taken, sizeof(CondBranchMidLinkOperands));
}

[[gnu::cold]] s32 CachedInterpreter::BranchCondMidLinkDisasm(std::ostream& stream, const void* payload)
{
  const auto& operands = *static_cast<const CondBranchMidLinkOperands*>(payload);
  fmt::println(stream, "BranchCondMidLink(downcount={}, taken={:#010x} [{}])", operands.downcount,
               operands.taken_pc, operands.taken_edge.cb != nullptr);
  return sizeof(AnyCallback) + sizeof(operands);
}

[[gnu::cold]] CachedInterpreter::AnyCallback CachedInterpreter::GetBranchCondMidLinkCallback(u32 cr_bit,
                                                                               bool dec_ctr)
{
  if (dec_ctr)
    return AnyCallback{BranchCondMidLink<0, true>};
  switch (cr_bit & 3)
  {
  case 0:
    return AnyCallback{BranchCondMidLink<0, false>};
  case 1:
    return AnyCallback{BranchCondMidLink<1, false>};
  case 2:
    return AnyCallback{BranchCondMidLink<2, false>};
  default:
    return nullptr;
  }
}

[[gnu::cold]] std::vector<CachedInterpreter::AnyCallback> CachedInterpreter::GetBranchCondMidLinkCallbacks()
{
  return {
      AnyCallback{BranchCondMidLink<0, true>},
      AnyCallback{BranchCondMidLink<0, false>},
      AnyCallback{BranchCondMidLink<1, false>},
      AnyCallback{BranchCondMidLink<2, false>},
  };
}

template <u32 cr_bit>
s32 CachedInterpreter::CondBlrLink(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  static_assert(offsetof(CondBlrLinkOperands, link) == 0);
  static_assert(sizeof(CondBlrLinkOperands) % alignof(AnyCallback) == 0);
  const auto& operands = *static_cast<const CondBlrLinkOperands*>(payload);
  const u64 cr = ppc_state.cr.fields[operands.crfd];
  bool bit;
  if constexpr (cr_bit == 0)  // LT
    bit = ((cr >> PowerPC::CR_EMU_LT_BIT) & 1) != 0;
  else if constexpr (cr_bit == 1)  // GT
    bit = static_cast<s64>(cr) > 0;
  else  // EQ
    bit = (cr & 0xFFFFFFFF) == 0;
  if (static_cast<u8>(bit) == operands.bo_val)
  {
    const u32 next_pc = LR(ppc_state) & ~u32{3};
    CI_FOLLOW_BLR_EXIT(operands.link, next_pc);
  }
  const u32 next_pc = operands.fallthrough_pc;
  ppc_state.pc = next_pc;
  ppc_state.downcount -= operands.link.downcount;
  if (ppc_state.downcount <= 0) [[unlikely]]
  {
    ppc_state.npc = next_pc;
    return 0;
  }
  if (operands.link.static_edge.cb != nullptr) [[likely]]
    CI_MUSTTAIL return operands.link.static_edge.cb(ppc_state, operands.link.static_edge.payload, ci_pages, ci_dbat);
  ppc_state.npc = next_pc;
  return 0;
}

[[gnu::cold]] s32 CachedInterpreter::CondBlrLinkDisasm(std::ostream& stream, const void* payload)
{
  const auto& operands = *static_cast<const CondBlrLinkOperands*>(payload);
  fmt::println(stream, "CondBlrLink(downcount={}, fall={:#010x} [{}])", operands.link.downcount,
               operands.fallthrough_pc, operands.link.static_edge.cb != nullptr);
  return sizeof(AnyCallback) + sizeof(operands);
}

[[gnu::cold]] CachedInterpreter::AnyCallback CachedInterpreter::GetCondBlrLinkCallback(u32 cr_bit)
{
  switch (cr_bit & 3)
  {
  case 0:
    return AnyCallback{CondBlrLink<0>};
  case 1:
    return AnyCallback{CondBlrLink<1>};
  case 2:
    return AnyCallback{CondBlrLink<2>};
  default:
    return nullptr;
  }
}

[[gnu::cold]] std::vector<CachedInterpreter::AnyCallback> CachedInterpreter::GetCondBlrLinkCallbacks()
{
  return {
      AnyCallback{CondBlrLink<0>},
      AnyCallback{CondBlrLink<1>},
      AnyCallback{CondBlrLink<2>},
  };
}

template <int cmp, u32 cr_bit>
s32 CachedInterpreter::CmpBranchLink(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  static_assert(offsetof(CmpBranchLinkOperands, edges) == 0);
  static_assert(sizeof(CmpBranchLinkOperands) == 56 &&
                sizeof(CmpBranchLinkOperands) % alignof(AnyCallback) == 0);
  const auto& operands = *static_cast<const CmpBranchLinkOperands*>(payload);

  bool less;
  bool greater;
  if constexpr (cmp == 0 || cmp == 2)
  {
    const s32 a = static_cast<s32>(ppc_state.gpr[operands.ra]);
    const s32 b = cmp == 0 ? static_cast<s32>(ppc_state.gpr[operands.rb]) :
                             s32{static_cast<s16>(operands.imm & 0xFFFF)};
    less = a < b;
    greater = a > b;
  }
  else
  {
    const u32 a = ppc_state.gpr[operands.ra];
    const u32 b = cmp == 1 ? ppc_state.gpr[operands.rb] : (operands.imm & 0xFFFFu);
    less = a < b;
    greater = a > b;
  }
  CI_WriteCompare(ppc_state, operands.crfd, less, greater);

  bool bit;
  if constexpr (cr_bit == 0)
    bit = less;
  else if constexpr (cr_bit == 1)
    bit = greater;
  else
    bit = !less && !greater;
  const bool taken = static_cast<u8>(bit) == operands.bo_true;
  CI_FOLLOW_COND_STATIC(operands, taken);
}

[[gnu::cold]] s32 CachedInterpreter::CmpBranchLink(std::ostream& stream, const void* payload)
{
  const auto& operands = *static_cast<const CmpBranchLinkOperands*>(payload);
  fmt::println(
      stream,
      "CmpBranchLink(downcount={}, taken={:#010x} [{}], fall={:#010x} [{}], ra={}, rb={}, "
      "crfd={}, imm={:#x})",
      operands.downcount, operands.taken_pc, operands.edges[1].cb != nullptr,
      operands.fallthrough_pc, operands.edges[0].cb != nullptr, operands.ra, operands.rb,
      operands.crfd, operands.imm);
  return sizeof(AnyCallback) + sizeof(operands);
}

[[gnu::cold]] CachedInterpreter::AnyCallback CachedInterpreter::GetCmpBranchLinkCallback(int cmp, u32 cr_bit)
{
#define CI_CBL_BITS(CMP)                                                                           \
  switch (cr_bit & 3)                                                                              \
  {                                                                                                \
  case 0:                                                                                          \
    return AnyCallback{CmpBranchLink<CMP, 0>};                                                     \
  case 1:                                                                                          \
    return AnyCallback{CmpBranchLink<CMP, 1>};                                                     \
  case 2:                                                                                          \
    return AnyCallback{CmpBranchLink<CMP, 2>};                                                     \
  default:                                                                                         \
    return nullptr;                                                                                \
  }
  switch (cmp)
  {
  case 0:
    CI_CBL_BITS(0)
  case 1:
    CI_CBL_BITS(1)
  case 2:
    CI_CBL_BITS(2)
  case 3:
    CI_CBL_BITS(3)
  default:
    return nullptr;
  }
#undef CI_CBL_BITS
}

[[gnu::cold]] std::vector<CachedInterpreter::AnyCallback> CachedInterpreter::GetCmpBranchLinkCallbacks()
{
  return {
      AnyCallback{CmpBranchLink<0, 0>}, AnyCallback{CmpBranchLink<0, 1>},
      AnyCallback{CmpBranchLink<0, 2>}, AnyCallback{CmpBranchLink<1, 0>},
      AnyCallback{CmpBranchLink<1, 1>}, AnyCallback{CmpBranchLink<1, 2>},
      AnyCallback{CmpBranchLink<2, 0>}, AnyCallback{CmpBranchLink<2, 1>},
      AnyCallback{CmpBranchLink<2, 2>}, AnyCallback{CmpBranchLink<3, 0>},
      AnyCallback{CmpBranchLink<3, 1>}, AnyCallback{CmpBranchLink<3, 2>},
  };
}

template <int cmp, u32 cr_bit>
s32 CachedInterpreter::CmpBranchMidLink(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  static_assert(offsetof(CmpBranchMidLinkOperands, taken_edge) == 0);
  static_assert(sizeof(CmpBranchMidLinkOperands) == 32 &&
                sizeof(CmpBranchMidLinkOperands) % alignof(AnyCallback) == 0);
  const auto& operands = *static_cast<const CmpBranchMidLinkOperands*>(payload);

  bool less;
  bool greater;
  if constexpr (cmp == 0 || cmp == 2)
  {
    const s32 a = static_cast<s32>(ppc_state.gpr[operands.ra]);
    const s32 b = cmp == 0 ? static_cast<s32>(ppc_state.gpr[operands.rb]) :
                             s32{static_cast<s16>(operands.imm & 0xFFFF)};
    less = a < b;
    greater = a > b;
  }
  else
  {
    const u32 a = ppc_state.gpr[operands.ra];
    const u32 b = cmp == 1 ? ppc_state.gpr[operands.rb] : (operands.imm & 0xFFFFu);
    less = a < b;
    greater = a > b;
  }
  CI_WriteCompare(ppc_state, operands.crfd, less, greater);

  bool bit;
  if constexpr (cr_bit == 0)
    bit = less;
  else if constexpr (cr_bit == 1)
    bit = greater;
  else
    bit = !less && !greater;
  const bool taken = static_cast<u8>(bit) == operands.bo_true;
  CI_FOLLOW_MID_COND_STATIC(operands, taken, sizeof(CmpBranchMidLinkOperands));
}

[[gnu::cold]] s32 CachedInterpreter::CmpBranchMidLinkDisasm(std::ostream& stream, const void* payload)
{
  const auto& operands = *static_cast<const CmpBranchMidLinkOperands*>(payload);
  fmt::println(stream,
               "CmpBranchMidLink(downcount={}, taken={:#010x} [{}], ra={}, rb={}, crfd={}, "
               "imm={:#x})",
               operands.downcount, operands.taken_pc, operands.taken_edge.cb != nullptr,
               operands.ra, operands.rb, operands.crfd, operands.imm);
  return sizeof(AnyCallback) + sizeof(operands);
}

[[gnu::cold]] CachedInterpreter::AnyCallback CachedInterpreter::GetCmpBranchMidLinkCallback(int cmp, u32 cr_bit)
{
#define CI_CBML_BITS(CMP)                                                                          \
  switch (cr_bit & 3)                                                                              \
  {                                                                                                \
  case 0:                                                                                          \
    return AnyCallback{CmpBranchMidLink<CMP, 0>};                                                  \
  case 1:                                                                                          \
    return AnyCallback{CmpBranchMidLink<CMP, 1>};                                                  \
  case 2:                                                                                          \
    return AnyCallback{CmpBranchMidLink<CMP, 2>};                                                  \
  default:                                                                                         \
    return nullptr;                                                                                \
  }
  switch (cmp)
  {
  case 0:
    CI_CBML_BITS(0)
  case 1:
    CI_CBML_BITS(1)
  case 2:
    CI_CBML_BITS(2)
  case 3:
    CI_CBML_BITS(3)
  default:
    return nullptr;
  }
#undef CI_CBML_BITS
}

[[gnu::cold]] std::vector<CachedInterpreter::AnyCallback> CachedInterpreter::GetCmpBranchMidLinkCallbacks()
{
  return {
      AnyCallback{CmpBranchMidLink<0, 0>}, AnyCallback{CmpBranchMidLink<0, 1>},
      AnyCallback{CmpBranchMidLink<0, 2>}, AnyCallback{CmpBranchMidLink<1, 0>},
      AnyCallback{CmpBranchMidLink<1, 1>}, AnyCallback{CmpBranchMidLink<1, 2>},
      AnyCallback{CmpBranchMidLink<2, 0>}, AnyCallback{CmpBranchMidLink<2, 1>},
      AnyCallback{CmpBranchMidLink<2, 2>}, AnyCallback{CmpBranchMidLink<3, 0>},
      AnyCallback{CmpBranchMidLink<3, 1>}, AnyCallback{CmpBranchMidLink<3, 2>},
  };
}

// RewindBox CIR+: 3-op loop backedge super-record (addi/mr + cmpwi/cmplwi + bcc -> dual static edge).
template <bool is_unsigned, u32 cr_bit>
s32 CachedInterpreter::AddiCmpBranchLink(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  static_assert(offsetof(AddiCmpBranchLinkOperands, edges) == 0);
  static_assert(sizeof(AddiCmpBranchLinkOperands) == 56 &&
                sizeof(AddiCmpBranchLinkOperands) % alignof(AnyCallback) == 0);
  const auto& ops = *static_cast<const AddiCmpBranchLinkOperands*>(payload);
  ppc_state.gpr[ops.add_rd] = ppc_state.gpr[ops.add_ra] + ops.add_imm;
  bool less;
  bool greater;
  if constexpr (!is_unsigned)
  {
    const s32 a = static_cast<s32>(ppc_state.gpr[ops.cmp_ra]);
    const s32 b = s32{static_cast<s16>(ops.cmp_imm & 0xFFFF)};
    less = a < b;
    greater = a > b;
  }
  else
  {
    const u32 a = ppc_state.gpr[ops.cmp_ra];
    const u32 b = ops.cmp_imm & 0xFFFFu;
    less = a < b;
    greater = a > b;
  }
  CI_WriteCompare(ppc_state, ops.crfd_bo & 7u, less, greater);
  bool bit;
  if constexpr (cr_bit == 0)
    bit = less;
  else if constexpr (cr_bit == 1)
    bit = greater;
  else
    bit = !less && !greater;
  const bool taken = static_cast<u8>(bit) == ((ops.crfd_bo >> 3) & 1u);
  CI_FOLLOW_COND_STATIC(ops, taken);
}

[[gnu::cold]] s32 CachedInterpreter::AddiCmpBranchLinkDisasm(std::ostream& stream, const void* payload)
{
  const auto& ops = *static_cast<const AddiCmpBranchLinkOperands*>(payload);
  fmt::println(stream,
               "AddiCmpBranchLink(r{}=r{}+{:#x}; cmp r{},{:#x}; taken={:#010x}, fall={:#010x})",
               ops.add_rd, ops.add_ra, ops.add_imm, ops.cmp_ra, ops.cmp_imm, ops.taken_pc,
               ops.fallthrough_pc);
  return sizeof(AnyCallback) + sizeof(ops);
}

[[gnu::cold]] CachedInterpreter::AnyCallback CachedInterpreter::GetAddiCmpBranchLinkCallback(bool is_unsigned,
                                                                               u32 cr_bit)
{
  switch (cr_bit & 3)
  {
  case 0:
    return is_unsigned ? AnyCallback{AddiCmpBranchLink<true, 0>} :
                         AnyCallback{AddiCmpBranchLink<false, 0>};
  case 1:
    return is_unsigned ? AnyCallback{AddiCmpBranchLink<true, 1>} :
                         AnyCallback{AddiCmpBranchLink<false, 1>};
  case 2:
    return is_unsigned ? AnyCallback{AddiCmpBranchLink<true, 2>} :
                         AnyCallback{AddiCmpBranchLink<false, 2>};
  default:
    return nullptr;
  }
}

[[gnu::cold]] std::vector<CachedInterpreter::AnyCallback> CachedInterpreter::GetAddiCmpBranchLinkCallbacks()
{
  return {
      AnyCallback{AddiCmpBranchLink<false, 0>}, AnyCallback{AddiCmpBranchLink<false, 1>},
      AnyCallback{AddiCmpBranchLink<false, 2>}, AnyCallback{AddiCmpBranchLink<true, 0>},
      AnyCallback{AddiCmpBranchLink<true, 1>},  AnyCallback{AddiCmpBranchLink<true, 2>},
  };
}

s32 CachedInterpreter::BlMidPushRas(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  static_assert(sizeof(LinkBlockOperands) % alignof(AnyCallback) == 0);
  static_assert(sizeof(BlMidPushRasOperands) == 32);
  auto& ops = *const_cast<BlMidPushRasOperands*>(static_cast<const BlMidPushRasOperands*>(payload));
  LR(ppc_state) = ops.ret.pc;
  CIRRasEntry& ras = s_ras[s_ras_sp & kCIRRasMask];
  ++s_ras_sp;
  ras.pc = ops.ret.pc;
  ras.flags = ops.ret.flags;
  if (ops.ret.generation == s_dyn_generation && ops.ret.cb != nullptr) [[likely]]
  {
    ras.generation = s_dyn_generation;
    ras.bl_gen = 0;
    ras.cb = ops.ret.cb;
    ras.payload = ops.ret.payload;
    ras.fill_slot = nullptr;
  }
  else
  {
    ras.generation = 0;
    ras.bl_gen = s_dyn_generation;
    ras.cb = nullptr;
    ras.payload = nullptr;
    ras.fill_slot = &ops.ret;
  }
  CI_CHAIN_EXIT(payload, sizeof(BlMidPushRasOperands));
}

[[gnu::cold]] s32 CachedInterpreter::BlMidPushRasDisasm(std::ostream& stream, const void* payload)
{
  const auto& ops = *static_cast<const BlMidPushRasOperands*>(payload);
  fmt::println(stream, "BlMidPushRas(lr={:#010x})", ops.ret.pc);
  return sizeof(AnyCallback) + sizeof(BlMidPushRasOperands);
}

[[gnu::cold, gnu::noinline]] s32 CachedInterpreter::MfmsrCold(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  const UGeckoInstruction inst = static_cast<const CompactInstOperands*>(payload)->inst;
  Interpreter::mfmsr(*s_interpreter, inst);
  CI_CHAIN_EXIT(payload, sizeof(CompactInstOperands));
}

s32 CachedInterpreter::MfmsrFast(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  const UGeckoInstruction inst = static_cast<const CompactInstOperands*>(payload)->inst;
  if (ppc_state.msr.PR) [[unlikely]]
    CI_MUSTTAIL return MfmsrCold(ppc_state, payload, ci_pages, ci_dbat);
  ppc_state.gpr[inst.RD] = ppc_state.msr.Hex;
  CI_CHAIN_EXIT(payload, sizeof(CompactInstOperands));
}

[[gnu::cold, gnu::noinline]] s32 CachedInterpreter::MtmsrCold(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  const auto& operands = *static_cast<const MtmsrLinkOperands*>(payload);
  ppc_state.pc = operands.current_pc;
  ppc_state.npc = operands.current_pc + 4;
  Interpreter::mtmsr(*s_interpreter, operands.inst);
  ppc_state.pc = ppc_state.npc;
  ppc_state.downcount -= operands.downcount;
  return 0;
}

s32 CachedInterpreter::MtmsrLink(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  static_assert(offsetof(MtmsrLinkOperands, static_edge) == 0);
  static_assert(sizeof(MtmsrLinkOperands) == 32 &&
                sizeof(MtmsrLinkOperands) % alignof(AnyCallback) == 0);
  const auto& operands = *static_cast<const MtmsrLinkOperands*>(payload);
  const UReg_MSR old_msr{ppc_state.msr.Hex};
  const UReg_MSR new_msr{ppc_state.gpr[operands.inst.RS]};
  UReg_MSR diff{old_msr.Hex ^ new_msr.Hex};
  diff.EE = 0;
  if (old_msr.PR || diff.Hex != 0 || ppc_state.Exceptions != 0 ||
      ppc_state.pagetable_update_pending ||
      (ppc_state.fpscr.FEX && (new_msr.FE0 || new_msr.FE1))) [[unlikely]]
  {
    CI_MUSTTAIL return MtmsrCold(ppc_state, payload, ci_pages, ci_dbat);
  }
  ppc_state.msr.Hex = new_msr.Hex;
  const u32 next_pc = operands.next_pc;
  ppc_state.pc = next_pc;
  ppc_state.downcount -= operands.downcount;
  if (ppc_state.downcount <= 0) [[unlikely]]
  {
    ppc_state.npc = next_pc;
    return 0;
  }
  if (operands.static_edge.cb != nullptr) [[likely]]
    CI_MUSTTAIL return operands.static_edge.cb(ppc_state, operands.static_edge.payload, ci_pages, ci_dbat);
  ppc_state.npc = next_pc;
  return 0;
}

[[gnu::cold]] s32 CachedInterpreter::MtmsrLink(std::ostream& stream, const void* payload)
{
  const auto& operands = *static_cast<const MtmsrLinkOperands*>(payload);
  fmt::println(stream, "MtmsrLink(pc={:#010x}, inst={:#010x}, downcount={}, next={:#010x} [{}])",
               operands.current_pc, operands.inst.hex, operands.downcount, operands.next_pc,
               operands.static_edge.cb != nullptr);
  return sizeof(AnyCallback) + sizeof(operands);
}

// iCube: long blocks. See the declaration. The continue target is chosen at run time, so like
// LinkBlock it tests the target's tag itself instead of relying on an emit-time patch; the fall-in
// path (the block ends here) is the ordinary chain exit into the exit records.
s32 CachedInterpreter::ContinueIfNpc(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  const auto& operands = *static_cast<const ContinueIfNpcOperands*>(payload);
  if (ppc_state.npc == operands.continue_pc)
  {
    const u8* const target =
        static_cast<const u8*>(payload) + sizeof(ContinueIfNpcOperands) + operands.skip;
    std::uintptr_t slot;
    std::memcpy(&slot, target, sizeof(slot));
    if (s_chain_links && (slot & NONCHAIN_TAG) == 0) [[likely]]
    {
      CI_MUSTTAIL return reinterpret_cast<AnyCallback>(slot)(
          ppc_state, target + sizeof(AnyCallback), ci_pages, ci_dbat);
    }
    return static_cast<s32>(target - s_chain_base);
  }
  CI_CHAIN_EXIT(payload, sizeof(ContinueIfNpcOperands));
}

[[gnu::cold]] s32 CachedInterpreter::ContinueIfNpc(std::ostream& stream, const void* payload)
{
  const auto& operands = *static_cast<const ContinueIfNpcOperands*>(payload);
  fmt::println(stream, "ContinueIfNpc(continue_pc={:#010x}, skip={})", operands.continue_pc,
               operands.skip);
  return sizeof(AnyCallback) + sizeof(operands);
}

// iCube: chain-capable CheckFPU (first FP instruction of a block) and non-profiled EndBlock, so an FP
// block is one chain and a terminal can fall into its EndBlock without the executor.
s32 CachedInterpreter::CheckFPUChained(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  if (CheckFPU(ppc_state, *static_cast<const CheckHaltOperands*>(payload)) == 0) [[unlikely]]
    return 0;
  CI_CHAIN_EXIT(payload, sizeof(CheckHaltOperands));
}

s32 CachedInterpreter::EndBlockChained(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  return EndBlock<false>(ppc_state, *static_cast<const EndBlockOperands<false>*>(payload));
}

[[gnu::cold]] s32 CachedInterpreter::ExecuteFusedPsqSeqChained(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  ExecuteFusedPsqSeq<false>(ppc_state, *static_cast<const ExecuteFusedPsqSeqOperands*>(payload));
  CI_CHAIN_EXIT(payload, sizeof(ExecuteFusedPsqSeqOperands));
}

s32 CachedInterpreter::ExecuteFusedGpCopyChained(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  ExecuteFusedGpCopy<false>(ppc_state, *static_cast<const ExecuteFusedGpCopyOperands*>(payload),
                            ci_pages, ci_dbat);
  CI_CHAIN_EXIT(payload, sizeof(ExecuteFusedGpCopyOperands));
}

s32 CachedInterpreter::StoreLoopFillChained(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  static_assert(sizeof(StoreLoopFillOperands) % alignof(AnyCallback) == 0);
  StoreLoopFill(ppc_state, *static_cast<const StoreLoopFillOperands*>(payload));
  CI_CHAIN_EXIT(payload, sizeof(StoreLoopFillOperands));
}

s32 CachedInterpreter::CopyLoopFastChained(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  static_assert(sizeof(CopyLoopFastOperands) % alignof(AnyCallback) == 0);
  CopyLoopFast(ppc_state, *static_cast<const CopyLoopFastOperands*>(payload));
  CI_CHAIN_EXIT(payload, sizeof(CopyLoopFastOperands));
}

s32 CachedInterpreter::CacheLoopFlushChained(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  static_assert(sizeof(CacheLoopFlushOperands) % alignof(AnyCallback) == 0);
  CacheLoopFlush(ppc_state, *static_cast<const CacheLoopFlushOperands*>(payload));
  CI_CHAIN_EXIT(payload, sizeof(CacheLoopFlushOperands));
}

s32 CachedInterpreter::CheckIdleChained(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  static_assert(sizeof(CheckIdleOperands) % alignof(AnyCallback) == 0);
  CheckIdle(ppc_state, *static_cast<const CheckIdleOperands*>(payload));
  CI_CHAIN_EXIT(payload, sizeof(CheckIdleOperands));
}

s32 CachedInterpreter::FastForwardCtrIdleChained(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  static_assert(sizeof(CheckCtrIdleOperands) % alignof(AnyCallback) == 0);
  FastForwardCtrIdle(ppc_state, *static_cast<const CheckCtrIdleOperands*>(payload));
  CI_CHAIN_EXIT(payload, sizeof(CheckCtrIdleOperands));
}

s32 CachedInterpreter::InterpretWritePcChained(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  static_assert(sizeof(InterpretOperands) % alignof(AnyCallback) == 0);
  const auto& operands = *static_cast<const InterpretOperands*>(payload);
  ppc_state.pc = operands.current_pc;
  ppc_state.npc = operands.current_pc + 4;
  operands.func(operands.interpreter, operands.inst);
  CI_CHAIN_EXIT(payload, sizeof(InterpretOperands));
}

// iCube: chain-capable form of the generic non-terminal record (Interpret<false>).
s32 CachedInterpreter::InterpretChained(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  const auto& operands = *static_cast<const InterpretOperands*>(payload);
  operands.func(operands.interpreter, operands.inst);
  CI_CHAIN_EXIT(payload, sizeof(InterpretOperands));
}


[[gnu::cold]] CachedInterpreter::AnyCallback CachedInterpreter::GetLoadStoreFastCallback(CIMemKind kind,
                                                                           bool indexed, bool update,
                                                                           bool checked)
{
#define CI_LS_PICK(K, X, U)                                                                        \
  return checked ? AnyCallback{LoadStoreFastCheckedImpl<CIMemKind::K, X, U>} :                     \
                   AnyCallback{LoadStoreFast<CIMemKind::K, X, U>}
#define CI_LS_FORMS(K)                                                                             \
  case CIMemKind::K:                                                                               \
    if (indexed)                                                                                   \
    {                                                                                              \
      if (update)                                                                                  \
        CI_LS_PICK(K, true, true);                                                                 \
      CI_LS_PICK(K, true, false);                                                                  \
    }                                                                                              \
    if (update)                                                                                    \
      CI_LS_PICK(K, false, true);                                                                  \
    CI_LS_PICK(K, false, false)
  switch (kind)
  {
    CI_LS_FORMS(LWZ);
    CI_LS_FORMS(LBZ);
    CI_LS_FORMS(LHZ);
    CI_LS_FORMS(LHA);
    CI_LS_FORMS(STW);
    CI_LS_FORMS(STB);
    CI_LS_FORMS(STH);
    CI_LS_FORMS(LFS);
    CI_LS_FORMS(LFD);
    CI_LS_FORMS(STFS);
    CI_LS_FORMS(STFD);
    CI_LS_FORMS(PSQL);
    CI_LS_FORMS(PSQST);
  case CIMemKind::LWBR:
    if (!indexed || update)
      return nullptr;
    CI_LS_PICK(LWBR, true, false);
  case CIMemKind::LHBR:
    if (!indexed || update)
      return nullptr;
    CI_LS_PICK(LHBR, true, false);
  case CIMemKind::STWBR:
    if (!indexed || update)
      return nullptr;
    CI_LS_PICK(STWBR, true, false);
  case CIMemKind::STHBR:
    if (!indexed || update)
      return nullptr;
    CI_LS_PICK(STHBR, true, false);
  case CIMemKind::STFIW:
    if (!indexed || update)
      return nullptr;
    CI_LS_PICK(STFIW, true, false);
  case CIMemKind::DCBZ:
    if (!indexed || update)
      return nullptr;
    CI_LS_PICK(DCBZ, true, false);
  case CIMemKind::LMW:
    if (indexed || update)
      return nullptr;
    CI_LS_PICK(LMW, false, false);
  case CIMemKind::STMW:
    if (indexed || update)
      return nullptr;
    CI_LS_PICK(STMW, false, false);
  }
#undef CI_LS_FORMS
#undef CI_LS_PICK
  return nullptr;
}

// iCube: integer load/stores as micro-ops, so a load or store no longer ends a fused run. Same page
// lookup and the same fall-back rules as LoadStoreFast.
namespace
{
template <bool indexed>
inline u32 CI_MicroMemEA(const PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
{
  return ppc_state.gpr[m.ra] + (indexed ? ppc_state.gpr[m.rb] :
                                          static_cast<u32>(s32{static_cast<s16>(m.imm)}));
}

// Returns false, with no side effect, when the access cannot take the direct path (MMIO, gather pipe,
// unaligned, ...): the caller then leaves through a tail call to CI_SlowMem. The handler itself makes
// no call, so it has no stack frame.
template <CIMemKind kind, bool indexed, bool update>
inline bool CI_MicroMemAccess(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m,
                              const void* const* ci_pages, const u32* ci_dbat)
{
  const u32 ea = CI_MicroMemEA<indexed>(ppc_state, m);
  u8* const page = CI_PagePtr(ci_pages, ea);
  if (page == nullptr || (ea & CI_AlignMask(kind)) != 0) [[unlikely]]
    return false;
  if constexpr (CI_IsSubWordStore(kind))
  {
    if (CI_IsWriteInhibitedPage(ci_dbat, ea)) [[unlikely]]
      return false;
  }
  u8* const host = page + (ea & CI_PAGE_OFFSET_MASK);
  switch (kind)
  {
  case CIMemKind::LWZ:
    ppc_state.gpr[m.rd] = Common::swap32(CI_ReadHost<u32>(host));
    break;
  case CIMemKind::LBZ:
    ppc_state.gpr[m.rd] = *host;
    break;
  case CIMemKind::LHZ:
    ppc_state.gpr[m.rd] = Common::swap16(CI_ReadHost<u16>(host));
    break;
  case CIMemKind::LHA:
    ppc_state.gpr[m.rd] =
        static_cast<u32>(s32{static_cast<s16>(Common::swap16(CI_ReadHost<u16>(host)))});
    break;
  case CIMemKind::STW:
    CI_WriteHost<u32>(host, Common::swap32(ppc_state.gpr[m.rd]));
    break;
  case CIMemKind::STB:
    *host = static_cast<u8>(ppc_state.gpr[m.rd]);
    break;
  case CIMemKind::STH:
    CI_WriteHost<u16>(host, Common::swap16(static_cast<u16>(ppc_state.gpr[m.rd])));
    break;
  default:
    break;
  }
  if constexpr (update)
    ppc_state.gpr[m.ra] = ea;
  return true;
}

// The slow side of a memory micro-op. Gather-pipe stores (GX command streams, so not rare) are served
// right here with the inlined fast write; everything else runs the generic interpreter handler, which
// is always correct. Out of line on purpose: this is where the calls live.
template <CIMemKind kind, bool indexed, bool update>
[[gnu::noinline]] void CI_SlowMem(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m,
                                  const void* const* ci_pages, const u32* ci_dbat)
{
  const u32 ea = CI_MicroMemEA<indexed>(ppc_state, m);
  if constexpr (!update &&
                (kind == CIMemKind::STW || kind == CIMemKind::STH || kind == CIMemKind::STB))
  {
    int stored;
    if constexpr (kind == CIMemKind::STW)
      stored = CI_GatherPipeFastStore<u32>(ppc_state, ci_dbat, ea, ppc_state.gpr[m.rd]);
    else if constexpr (kind == CIMemKind::STH)
      stored = CI_GatherPipeFastStore<u16>(ppc_state, ci_dbat, ea, static_cast<u16>(ppc_state.gpr[m.rd]));
    else
      stored = CI_GatherPipeFastStore<u8>(ppc_state, ci_dbat, ea, static_cast<u8>(ppc_state.gpr[m.rd]));
    // FastCheckGatherPipe, not CheckGatherPipe: the only thing the latter adds is
    // JitInterface::CompileExceptionCheck(FIFOWrite), which exists so a JIT can recompile the
    // storing block with an external-exception check after the FIFO write. It is pure overhead here
    // — the CachedInterpreter never reads js.fifoWriteAddresses, and inside a fused micro-op run
    // ppc_state.pc is the RUN's first instruction, not the store, so the probe's opcode test
    // rejects it and it re-runs its CPUThreadGuard + HostRead<u32> + GetOpInfo on EVERY 32-byte
    // burst, forever. Jit64/JitArm64 call FastCheckGatherPipe for the same reason. The pipe's own
    // semantics (UpdateGatherPipe at the 32-byte threshold) are identical either way.
    if (stored == 2)
      s_gpfifo->FastCheckGatherPipe();
    if (stored != 0)
      return;
  }
  // RewindBox CIR+: handle unaligned intra-page RAM accesses on the cold path (0 hot-path tax).
  if constexpr (kind == CIMemKind::LWZ || kind == CIMemKind::LHZ || kind == CIMemKind::LHA ||
                kind == CIMemKind::STW || kind == CIMemKind::STH)
  {
    constexpr u32 size = (kind == CIMemKind::LWZ || kind == CIMemKind::STW) ? 4u : 2u;
    u8* const page = CI_PagePtr(ci_pages, ea);
    const u32 offset = ea & CI_PAGE_OFFSET_MASK;
    if (page != nullptr && !ppc_state.msr.LE && offset <= PowerPC::BAT_PAGE_SIZE - size)
    {
      constexpr bool is_store = (kind == CIMemKind::STW || kind == CIMemKind::STH);
      if (!is_store || !CI_IsWriteInhibitedPage(ci_dbat, ea))
      {
        u8* const host = page + offset;
        if constexpr (kind == CIMemKind::LWZ)
          ppc_state.gpr[m.rd] = Common::swap32(CI_ReadHost<u32>(host));
        else if constexpr (kind == CIMemKind::LHZ)
          ppc_state.gpr[m.rd] = static_cast<u32>(Common::swap16(CI_ReadHost<u16>(host)));
        else if constexpr (kind == CIMemKind::LHA)
          ppc_state.gpr[m.rd] = static_cast<u32>(static_cast<s32>(static_cast<s16>(Common::swap16(CI_ReadHost<u16>(host)))));
        else if constexpr (kind == CIMemKind::STW)
          CI_WriteHost<u32>(host, Common::swap32(ppc_state.gpr[m.rd]));
        else
          CI_WriteHost<u16>(host, Common::swap16(static_cast<u16>(ppc_state.gpr[m.rd])));
        if constexpr (update)
          ppc_state.gpr[m.ra] = ea;
        return;
      }
    }
  }
  const UGeckoInstruction inst{m.imm};
  // RewindBox CIR+: compile-time direct Interpreter::* dispatch avoids GetInterpreterOp table
  // decode + indirect call on every MMIO poll (e.g. MKW 0x8015d3fc DSPCheckMailToDSP lhz 0xCC005000).
#define CI_SLOW_DISPATCH(BASE)                                                                     \
  do                                                                                               \
  {                                                                                                \
    if constexpr (indexed && update)                                                               \
      Interpreter::BASE##ux(*s_interpreter, inst);                                                 \
    else if constexpr (indexed)                                                                    \
      Interpreter::BASE##x(*s_interpreter, inst);                                                  \
    else if constexpr (update)                                                                     \
      Interpreter::BASE##u(*s_interpreter, inst);                                                  \
    else                                                                                           \
      Interpreter::BASE(*s_interpreter, inst);                                                     \
  } while (false)
  if constexpr (kind == CIMemKind::LWZ)
    CI_SLOW_DISPATCH(lwz);
  else if constexpr (kind == CIMemKind::LBZ)
    CI_SLOW_DISPATCH(lbz);
  else if constexpr (kind == CIMemKind::LHZ)
    CI_SLOW_DISPATCH(lhz);
  else if constexpr (kind == CIMemKind::LHA)
    CI_SLOW_DISPATCH(lha);
  else if constexpr (kind == CIMemKind::STW)
    CI_SLOW_DISPATCH(stw);
  else if constexpr (kind == CIMemKind::STB)
    CI_SLOW_DISPATCH(stb);
  else if constexpr (kind == CIMemKind::STH)
    CI_SLOW_DISPATCH(sth);
  else
    Interpreter::GetInterpreterOp(inst)(*s_interpreter, inst);
#undef CI_SLOW_DISPATCH
}

}  // namespace

// iCube WIN#2: micro-op fusion engine (MAIN_CIR_MICROOP_FUSION). CI_SetPCForMicroOps mirrors the
// Interpret<write_pc> pc/npc contract; ExecuteMicroOps enters the tail-call threaded handlers below.
// Only reached when the flag emitted an ExecuteMicroOps callback (flag-off: never).
template <bool write_pc>
static inline void CI_SetPCForMicroOps(PowerPC::PowerPCState& ppc_state, u32 pc)
{
  if constexpr (write_pc)
  {
    ppc_state.pc = pc;
    ppc_state.npc = pc + 4;
  }
}

// iCube: micro-ops are DIRECT-THREADED tape records: one small function per micro-op whose address sits
// in the record's own callback slot, followed by an 8-byte MicroOpPayload, each ending in a guaranteed
// tail call to the next record (CI_CHAIN_EXIT). A fused run is therefore just consecutive records: no
// run entry, no END sentinel, no opcode table lookup on the hot path. This is the shape a computed
// goto is supposed to compile to, but LLVM only splits a shared indirect branch back into its
// predecessors below 16 of them (tail-dup-pred-size); with 57 handlers every op funnelled through ONE
// `br`, i.e. one branch-predictor entry for the whole micro-op mix. ppc_state / mp / operands stay in
// x0-x2 for the whole run and no handler has a prologue. Each handler reproduces its interpreter op's
// GPR/CR0/XER side effects byte-exactly (see the CI_* helpers). A nested struct so the handlers can
// name CachedInterpreter's private record types.
#define CI_MICRO_NEXT() CI_CHAIN_EXIT(payload, sizeof(MicroOpPayload))
#define CI_MICRO_MEM(NAME, KIND, INDEXED, UPDATE)                                                  \
  static s32 NAME(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)                           \
  {                                                                                                \
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);                        \
    if (!CI_MicroMemAccess<CIMemKind::KIND, INDEXED, UPDATE>(ppc_state, m, ci_pages, ci_dbat)) [[unlikely]]           \
      CI_MUSTTAIL return MemSlow<CIMemKind::KIND, INDEXED, UPDATE>(ppc_state, payload, ci_pages, ci_dbat);            \
    CI_MICRO_NEXT();                                                                               \
  }

struct CachedInterpreter::MicroOpHandlers
{
  // [MicroOpCode]; defined below in enum order (always-chained; ChainBreak exits when needed).
  static const AnyCallback table[static_cast<size_t>(MicroOpCode::COUNT)];

  static inline void CONST32_body(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
  {
    ppc_state.gpr[m.rd] = m.imm;
  }
  static s32 CONST32(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    CONST32_body(ppc_state, *static_cast<const MicroOpPayload*>(payload));
    CI_MICRO_NEXT();
  }

  static s32 CMP_S_RR(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const s32 a = s32(ppc_state.gpr[m.ra]);
    const s32 b = s32(ppc_state.gpr[m.rb]);
    CI_WriteCompare(ppc_state, m.rd, a < b, a > b);
    CI_MICRO_NEXT();
  }

  static s32 CMPL_U_RR(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 a = ppc_state.gpr[m.ra];
    const u32 b = ppc_state.gpr[m.rb];
    CI_WriteCompare(ppc_state, m.rd, a < b, a > b);
    CI_MICRO_NEXT();
  }

  static s32 CMP_S_IMM(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const s32 a = s32(ppc_state.gpr[m.ra]);
    const s32 b = s32(s16(m.imm & 0xFFFF));
    CI_WriteCompare(ppc_state, m.rd, a < b, a > b);
    CI_MICRO_NEXT();
  }

  static s32 CMPL_U_IMM(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 a = ppc_state.gpr[m.ra];
    const u32 b = m.imm & 0xFFFFu;
    CI_WriteCompare(ppc_state, m.rd, a < b, a > b);
    CI_MICRO_NEXT();
  }

  static s32 CONST32_ADDRA(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 ra_val = ppc_state.gpr[m.ra];
    const s32 hi = static_cast<s16>(static_cast<u32>(m.imm) >> 16);
    const u32 lo = m.imm & 0xFFFFu;
    const u32 upper_add = ra_val + (static_cast<u32>(hi) << 16);
    ppc_state.gpr[m.rd] = upper_add | lo;
    CI_MICRO_NEXT();
  }

  static s32 ADDI(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 ra_val = (m.ra == 0) ? 0u : ppc_state.gpr[m.ra];
    const s32 simm = static_cast<s32>(static_cast<s16>(m.imm & 0xFFFF));
    ppc_state.gpr[m.rd] = ra_val + static_cast<u32>(simm);
    CI_MICRO_NEXT();
  }

  static s32 ADDIS(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 ra_val = (m.ra == 0) ? 0u : ppc_state.gpr[m.ra];
    const s32 simm = static_cast<s32>(static_cast<s16>(m.imm & 0xFFFF));
    ppc_state.gpr[m.rd] = ra_val + (static_cast<u32>(simm) << 16);
    CI_MICRO_NEXT();
  }

  static inline void ORI_body(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
  {
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 ui = m.imm & 0xFFFFu;
    ppc_state.gpr[m.rd] = rs_val | ui;
  }
  static s32 ORI(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    ORI_body(ppc_state, *static_cast<const MicroOpPayload*>(payload));
    CI_MICRO_NEXT();
  }

  static s32 ORIS(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 ui = (m.imm & 0xFFFFu) << 16;
    ppc_state.gpr[m.rd] = rs_val | ui;
    CI_MICRO_NEXT();
  }

  static s32 XORI(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 ui = m.imm & 0xFFFFu;
    ppc_state.gpr[m.rd] = rs_val ^ ui;
    CI_MICRO_NEXT();
  }

  static s32 XORIS(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 ui = (m.imm & 0xFFFFu) << 16;
    ppc_state.gpr[m.rd] = rs_val ^ ui;
    CI_MICRO_NEXT();
  }

  static inline void ANDI_body(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
  {
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 ui = m.imm & 0xFFFFu;
    ppc_state.gpr[m.rd] = rs_val & ui;
    CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
  }
  static s32 ANDI(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    ANDI_body(ppc_state, *static_cast<const MicroOpPayload*>(payload));
    CI_MICRO_NEXT();
  }

  static s32 ANDIS(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 ui = (m.imm & 0xFFFFu) << 16;
    ppc_state.gpr[m.rd] = rs_val & ui;
    CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
    CI_MICRO_NEXT();
  }

  static inline void RLWINM_IMM_body(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
  {
    // rb = SH, imm = the MB..ME mask, both decoded by the packer.
    const u32 result = std::rotl(ppc_state.gpr[m.ra], m.rb) & m.imm;
    ppc_state.gpr[m.rd] = result;
    if (m.rc) [[unlikely]]
      CI_UpdateCR0(ppc_state, result);
  }
  static s32 RLWINM_IMM(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    RLWINM_IMM_body(ppc_state, *static_cast<const MicroOpPayload*>(payload));
    CI_MICRO_NEXT();
  }

  static inline void AND_RR_body(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
  {
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 rb_val = ppc_state.gpr[m.rb];
    ppc_state.gpr[m.rd] = rs_val & rb_val;
    if (m.rc) [[unlikely]]
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
  }
  static s32 AND_RR(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    AND_RR_body(ppc_state, *static_cast<const MicroOpPayload*>(payload));
    CI_MICRO_NEXT();
  }

  static inline void OR_RR_body(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
  {
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 rb_val = ppc_state.gpr[m.rb];
    ppc_state.gpr[m.rd] = rs_val | rb_val;
    if (m.rc) [[unlikely]]
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
  }
  static s32 OR_RR(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    OR_RR_body(ppc_state, *static_cast<const MicroOpPayload*>(payload));
    CI_MICRO_NEXT();
  }

  static s32 XOR_RR(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 rb_val = ppc_state.gpr[m.rb];
    ppc_state.gpr[m.rd] = rs_val ^ rb_val;
    if (m.rc)
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
    CI_MICRO_NEXT();
  }

  static s32 RLWIMI_IMM(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    // rb = SH, imm = the MB..ME mask, both decoded by the packer.
    const u32 mask = m.imm;
    const u32 result = (ppc_state.gpr[m.rd] & ~mask) | (std::rotl(ppc_state.gpr[m.ra], m.rb) & mask);
    ppc_state.gpr[m.rd] = result;
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  static inline void RLWNM_VAR_body(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
  {
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 rb_val = ppc_state.gpr[m.rb] & 31u;  // shift is low 5 bits of RB
    // imm holds the compile-time precomputed MakeRotationMask(MB, ME), matching RLWINM_IMM.
    const u32 result = std::rotl(rs_val, rb_val) & m.imm;
    ppc_state.gpr[m.rd] = result;
    if (m.rc) [[unlikely]]
      CI_UpdateCR0(ppc_state, result);
  }
  static s32 RLWNM_VAR(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    RLWNM_VAR_body(ppc_state, *static_cast<const MicroOpPayload*>(payload));
    CI_MICRO_NEXT();
  }

  static s32 ANDC_RR(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 rb_val = ppc_state.gpr[m.rb];
    ppc_state.gpr[m.rd] = rs_val & ~rb_val;
    if (m.rc)
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
    CI_MICRO_NEXT();
  }

  static s32 ORC_RR(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 rb_val = ppc_state.gpr[m.rb];
    ppc_state.gpr[m.rd] = rs_val | ~rb_val;
    if (m.rc)
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
    CI_MICRO_NEXT();
  }

  static s32 NAND_RR(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 rb_val = ppc_state.gpr[m.rb];
    ppc_state.gpr[m.rd] = ~(rs_val & rb_val);
    if (m.rc)
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
    CI_MICRO_NEXT();
  }

  static s32 NOR_RR(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 rb_val = ppc_state.gpr[m.rb];
    ppc_state.gpr[m.rd] = ~(rs_val | rb_val);
    if (m.rc)
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
    CI_MICRO_NEXT();
  }

  static s32 EQV_RR(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 rb_val = ppc_state.gpr[m.rb];
    ppc_state.gpr[m.rd] = ~(rs_val ^ rb_val);
    if (m.rc)
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
    CI_MICRO_NEXT();
  }

  static inline void CNTLZW_body(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
  {
    ppc_state.gpr[m.rd] = static_cast<u32>(std::countl_zero(ppc_state.gpr[m.ra]));
    if (m.rc)
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
  }
  static s32 CNTLZW(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    CNTLZW_body(ppc_state, *static_cast<const MicroOpPayload*>(payload));
    CI_MICRO_NEXT();
  }

  static s32 EXTSB(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    ppc_state.gpr[m.rd] = static_cast<u32>(static_cast<s32>(static_cast<s8>(ppc_state.gpr[m.ra])));
    if (m.rc)
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
    CI_MICRO_NEXT();
  }

  static inline void EXTSH_body(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
  {
    ppc_state.gpr[m.rd] = static_cast<u32>(static_cast<s32>(static_cast<s16>(ppc_state.gpr[m.ra])));
    if (m.rc)
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
  }
  static s32 EXTSH(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    EXTSH_body(ppc_state, *static_cast<const MicroOpPayload*>(payload));
    CI_MICRO_NEXT();
  }

  static inline void SLW_VAR_body(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
  {
    const u32 amount = ppc_state.gpr[m.rb];
    ppc_state.gpr[m.rd] = (amount & 0x20u) ? 0u : (ppc_state.gpr[m.ra] << (amount & 0x1fu));
    if (m.rc) [[unlikely]]
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
  }
  static s32 SLW_VAR(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    SLW_VAR_body(ppc_state, *static_cast<const MicroOpPayload*>(payload));
    CI_MICRO_NEXT();
  }

  static inline void SRW_VAR_body(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
  {
    const u32 amount = ppc_state.gpr[m.rb];
    ppc_state.gpr[m.rd] = (amount & 0x20u) ? 0u : (ppc_state.gpr[m.ra] >> (amount & 0x1fu));
    if (m.rc) [[unlikely]]
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
  }
  static s32 SRW_VAR(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    SRW_VAR_body(ppc_state, *static_cast<const MicroOpPayload*>(payload));
    CI_MICRO_NEXT();
  }

  static s32 SRAW_VAR(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 rb_val = ppc_state.gpr[m.rb];
    if (rb_val & 0x20u)
    {
      if (ppc_state.gpr[m.ra] & 0x80000000u)
      {
        ppc_state.gpr[m.rd] = 0xFFFFFFFFu;
        ppc_state.SetCarry(1);
      }
      else
      {
        ppc_state.gpr[m.rd] = 0x00000000u;
        ppc_state.SetCarry(0);
      }
    }
    else
    {
      const u32 amount = rb_val & 0x1fu;
      const s32 rrs = static_cast<s32>(ppc_state.gpr[m.ra]);
      ppc_state.gpr[m.rd] = static_cast<u32>(rrs >> amount);
      ppc_state.SetCarry(rrs < 0 && amount > 0 && (static_cast<u32>(rrs) << (32 - amount)) != 0);
    }
    if (m.rc)
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
    CI_MICRO_NEXT();
  }

  static inline void SRAWI_IMM_body(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
  {
    const u32 amount = m.imm & 31u;
    const s32 rrs = static_cast<s32>(ppc_state.gpr[m.ra]);
    ppc_state.gpr[m.rd] = static_cast<u32>(rrs >> amount);
    ppc_state.SetCarry(rrs < 0 && amount > 0 && (static_cast<u32>(rrs) << (32 - amount)) != 0);
    if (m.rc) [[unlikely]]
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
  }
  static s32 SRAWI_IMM(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    SRAWI_IMM_body(ppc_state, *static_cast<const MicroOpPayload*>(payload));
    CI_MICRO_NEXT();
  }

  static inline void ADD_RR_body(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
  {
    const u32 a = ppc_state.gpr[m.ra];
    const u32 b = ppc_state.gpr[m.rb];
    const u32 result = a + b;
    ppc_state.gpr[m.rd] = result;
    if ((m.imm & 1u) != 0) [[unlikely]]
      ppc_state.SetXER_OV(CI_HasAddOverflowed(a, b, result));
    if (m.rc) [[unlikely]]
      CI_UpdateCR0(ppc_state, result);
  }
  static s32 ADD_RR(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    ADD_RR_body(ppc_state, *static_cast<const MicroOpPayload*>(payload));
    CI_MICRO_NEXT();
  }

  static s32 ADDC_RR(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 a = ppc_state.gpr[m.ra];
    const u32 b = ppc_state.gpr[m.rb];
    const u32 result = a + b;
    ppc_state.gpr[m.rd] = result;
    ppc_state.SetCarry(CI_Helper_Carry(a, b));
    if ((m.imm & 1u) != 0)
      ppc_state.SetXER_OV(CI_HasAddOverflowed(a, b, result));
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  static s32 ADDE_RR(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 carry = ppc_state.GetCarry();
    const u32 a = ppc_state.gpr[m.ra];
    const u32 b = ppc_state.gpr[m.rb];
    const u32 result = a + b + carry;
    ppc_state.gpr[m.rd] = result;
    ppc_state.SetCarry(CI_Helper_Carry(a, b) || (carry != 0 && CI_Helper_Carry(a + b, carry)));
    if ((m.imm & 1u) != 0)
      ppc_state.SetXER_OV(CI_HasAddOverflowed(a, b, result));
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  static s32 ADDME(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 carry = ppc_state.GetCarry();
    const u32 a = ppc_state.gpr[m.ra];
    const u32 b = 0xFFFFFFFFu;
    const u32 result = a + b + carry;
    ppc_state.gpr[m.rd] = result;
    // a + 0xFFFFFFFF + carry carries iff carry != 0 || a != 0 (when carry == 1, carry - 1 == 0
    // caused CI_Helper_Carry(a, 0) to return false instead of true).
    ppc_state.SetCarry(carry != 0 || a != 0);
    if ((m.imm & 1u) != 0)
      ppc_state.SetXER_OV(CI_HasAddOverflowed(a, b, result));
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  static s32 ADDZE(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 carry = ppc_state.GetCarry();
    const u32 a = ppc_state.gpr[m.ra];
    const u32 result = a + carry;
    ppc_state.gpr[m.rd] = result;
    ppc_state.SetCarry(CI_Helper_Carry(a, carry));
    if ((m.imm & 1u) != 0)
      ppc_state.SetXER_OV(CI_HasAddOverflowed(a, 0, result));
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  static inline void SUBF_RR_body(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
  {
    const u32 a = ~ppc_state.gpr[m.ra];
    const u32 b = ppc_state.gpr[m.rb];
    const u32 result = a + b + 1u;
    ppc_state.gpr[m.rd] = result;
    if ((m.imm & 1u) != 0) [[unlikely]]
      ppc_state.SetXER_OV(CI_HasAddOverflowed(a, b, result));
    if (m.rc) [[unlikely]]
      CI_UpdateCR0(ppc_state, result);
  }
  static s32 SUBF_RR(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    SUBF_RR_body(ppc_state, *static_cast<const MicroOpPayload*>(payload));
    CI_MICRO_NEXT();
  }

  static s32 SUBFC_RR(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 a = ~ppc_state.gpr[m.ra];
    const u32 b = ppc_state.gpr[m.rb];
    const u32 result = a + b + 1u;
    ppc_state.gpr[m.rd] = result;
    ppc_state.SetCarry(a == 0xFFFFFFFFu || CI_Helper_Carry(b, a + 1u));
    if ((m.imm & 1u) != 0)
      ppc_state.SetXER_OV(CI_HasAddOverflowed(a, b, result));
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  static s32 SUBFE_RR(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 a = ~ppc_state.gpr[m.ra];
    const u32 b = ppc_state.gpr[m.rb];
    const u32 carry = ppc_state.GetCarry();
    const u32 result = a + b + carry;
    ppc_state.gpr[m.rd] = result;
    ppc_state.SetCarry(CI_Helper_Carry(a, b) || CI_Helper_Carry(a + b, carry));
    if ((m.imm & 1u) != 0)
      ppc_state.SetXER_OV(CI_HasAddOverflowed(a, b, result));
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  static s32 SUBFME(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 a = ~ppc_state.gpr[m.ra];
    const u32 b = 0xFFFFFFFFu;
    const u32 carry = ppc_state.GetCarry();
    const u32 result = a + b + carry;
    ppc_state.gpr[m.rd] = result;
    // a + 0xFFFFFFFF + carry carries iff carry != 0 || a != 0 (when carry == 1, carry - 1 == 0
    // caused CI_Helper_Carry(a, 0) to return false instead of true).
    ppc_state.SetCarry(carry != 0 || a != 0);
    if ((m.imm & 1u) != 0)
      ppc_state.SetXER_OV(CI_HasAddOverflowed(a, b, result));
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  static s32 SUBFZE(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 a = ~ppc_state.gpr[m.ra];
    const u32 carry = ppc_state.GetCarry();
    const u32 result = a + carry;
    ppc_state.gpr[m.rd] = result;
    ppc_state.SetCarry(CI_Helper_Carry(a, carry));
    if ((m.imm & 1u) != 0)
      ppc_state.SetXER_OV(CI_HasAddOverflowed(a, 0, result));
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  static s32 NOP(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    CI_MICRO_NEXT();
  }

  static s32 MULLI(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    // Wrapping multiply: same low 32 bits as the interpreter's s32 * s32.
    ppc_state.gpr[m.rd] = ppc_state.gpr[m.ra] * m.imm;
    CI_MICRO_NEXT();
  }

  static inline void SUBFIC_body(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
  {
    const u32 a = ppc_state.gpr[m.ra];
    ppc_state.gpr[m.rd] = m.imm - a;
    ppc_state.SetCarry(a == 0 || CI_Helper_Carry(0 - a, m.imm));
  }
  static s32 SUBFIC(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    SUBFIC_body(ppc_state, *static_cast<const MicroOpPayload*>(payload));
    CI_MICRO_NEXT();
  }

  static s32 ADDIC(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 a = ppc_state.gpr[m.ra];
    const u32 result = a + m.imm;
    ppc_state.gpr[m.rd] = result;
    ppc_state.SetCarry(CI_Helper_Carry(a, m.imm));
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  static s32 NEG(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 a = ppc_state.gpr[m.ra];
    const u32 result = ~a + 1;
    ppc_state.gpr[m.rd] = result;
    if ((m.imm & 1u) != 0)
      ppc_state.SetXER_OV(a == 0x80000000);
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  static s32 MULLW(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const s64 product = s64{static_cast<s32>(ppc_state.gpr[m.ra])} *
                        s64{static_cast<s32>(ppc_state.gpr[m.rb])};
    const u32 result = static_cast<u32>(product);
    ppc_state.gpr[m.rd] = result;
    if ((m.imm & 1u) != 0)
      ppc_state.SetXER_OV(product < -0x80000000LL || product > 0x7FFFFFFFLL);
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  static s32 MULHW(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const s64 product = s64{static_cast<s32>(ppc_state.gpr[m.ra])} *
                        s64{static_cast<s32>(ppc_state.gpr[m.rb])};
    const u32 result = static_cast<u32>(product >> 32);
    ppc_state.gpr[m.rd] = result;
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  static s32 MULHWU(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u64 product = u64{ppc_state.gpr[m.ra]} * u64{ppc_state.gpr[m.rb]};
    const u32 result = static_cast<u32>(product >> 32);
    ppc_state.gpr[m.rd] = result;
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  static s32 DIVW(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const s32 a = static_cast<s32>(ppc_state.gpr[m.ra]);
    const s32 b = static_cast<s32>(ppc_state.gpr[m.rb]);
    const bool overflow = b == 0 || (static_cast<u32>(a) == 0x80000000 && b == -1);
    const u32 result = overflow ? (a < 0 ? UINT32_MAX : 0) : static_cast<u32>(a / b);
    ppc_state.gpr[m.rd] = result;
    if ((m.imm & 1u) != 0)
      ppc_state.SetXER_OV(overflow);
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  static s32 DIVWU(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 a = ppc_state.gpr[m.ra];
    const u32 b = ppc_state.gpr[m.rb];
    const bool overflow = b == 0;
    const u32 result = overflow ? 0 : a / b;
    ppc_state.gpr[m.rd] = result;
    if ((m.imm & 1u) != 0)
      ppc_state.SetXER_OV(overflow);
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  static inline void MFSPR_RAW_body(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
  {
    ppc_state.gpr[m.rd] = ppc_state.spr[m.imm];
  }
  static s32 MFSPR_RAW(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    MFSPR_RAW_body(ppc_state, *static_cast<const MicroOpPayload*>(payload));
    CI_MICRO_NEXT();
  }

  static inline void MTSPR_RAW_body(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
  {
    ppc_state.spr[m.imm] = ppc_state.gpr[m.rd];
  }
  static s32 MTSPR_RAW(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    MTSPR_RAW_body(ppc_state, *static_cast<const MicroOpPayload*>(payload));
    CI_MICRO_NEXT();
  }

  static inline void CONST_SPR_body(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
  {
    ppc_state.spr[m.rd] = m.imm;
  }
  static s32 CONST_SPR(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    CONST_SPR_body(ppc_state, *static_cast<const MicroOpPayload*>(payload));
    CI_MICRO_NEXT();
  }

  static inline void ADD_IMM32_body(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
  {
    ppc_state.gpr[m.rd] = ppc_state.gpr[m.ra] + m.imm;
  }
  static s32 ADD_IMM32(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    ADD_IMM32_body(ppc_state, *static_cast<const MicroOpPayload*>(payload));
    CI_MICRO_NEXT();
  }

  CI_MICRO_MEM(MEM_LWZ, LWZ, false, false)
  CI_MICRO_MEM(MEM_LBZ, LBZ, false, false)
  CI_MICRO_MEM(MEM_LHZ, LHZ, false, false)
  CI_MICRO_MEM(MEM_LHA, LHA, false, false)
  CI_MICRO_MEM(MEM_STW, STW, false, false)
  CI_MICRO_MEM(MEM_STB, STB, false, false)
  CI_MICRO_MEM(MEM_STH, STH, false, false)
  CI_MICRO_MEM(MEM_LWZX, LWZ, true, false)
  CI_MICRO_MEM(MEM_LBZX, LBZ, true, false)
  CI_MICRO_MEM(MEM_LHZX, LHZ, true, false)
  CI_MICRO_MEM(MEM_LHAX, LHA, true, false)
  CI_MICRO_MEM(MEM_STWX, STW, true, false)
  CI_MICRO_MEM(MEM_STBX, STB, true, false)
  CI_MICRO_MEM(MEM_STHX, STH, true, false)
  CI_MICRO_MEM(MEM_LWZU, LWZ, false, true)
  CI_MICRO_MEM(MEM_LBZU, LBZ, false, true)
  CI_MICRO_MEM(MEM_LHZU, LHZ, false, true)
  CI_MICRO_MEM(MEM_LHAU, LHA, false, true)
  CI_MICRO_MEM(MEM_STWU, STW, false, true)
  CI_MICRO_MEM(MEM_STBU, STB, false, true)
  CI_MICRO_MEM(MEM_STHU, STH, false, true)
  CI_MICRO_MEM(MEM_LWZUX, LWZ, true, true)
  CI_MICRO_MEM(MEM_LBZUX, LBZ, true, true)
  CI_MICRO_MEM(MEM_LHZUX, LHZ, true, true)
  CI_MICRO_MEM(MEM_LHAUX, LHA, true, true)
  CI_MICRO_MEM(MEM_STWUX, STW, true, true)
  CI_MICRO_MEM(MEM_STBUX, STB, true, true)
  CI_MICRO_MEM(MEM_STHUX, STH, true, true)

  // iCube: fused pairs. Two adjacent micro-ops in ONE record (two 8-byte payloads), so the pair costs
  // one dispatch instead of two; in a flat profile of tiny handlers the dispatch IS most of the cost.
  // Bodies are the very same inline functions the single handlers run. A memory op that cannot take
  // the direct path leaves through a tail call that finishes the pair via CI_SlowMem.
  using Body = void (*)(PowerPC::PowerPCState&, const MicroOpPayload&);
  static constexpr std::size_t kPairSize = 2 * sizeof(MicroOpPayload);
  template <CIMemKind second, bool indexed = false>
  [[gnu::noinline]] static s32 PairSlowSecond(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    CI_SlowMem<second, indexed, false>(ppc_state, static_cast<const MicroOpPayload*>(payload)[1], ci_pages, ci_dbat);
    CI_CHAIN_EXIT(payload, kPairSize);
  }
  template <CIMemKind first, Body second, bool indexed = false>
  [[gnu::noinline]] static s32 PairSlowFirstThen(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const auto* const p = static_cast<const MicroOpPayload*>(payload);
    CI_SlowMem<first, indexed, false>(ppc_state, p[0], ci_pages, ci_dbat);
    second(ppc_state, p[1]);
    CI_CHAIN_EXIT(payload, kPairSize);
  }
  // Nothing of the pair has run yet. The second access gets the direct path again if it can.
  template <CIMemKind first, CIMemKind second>
  [[gnu::noinline]] static s32 PairSlowFirstThenMem(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const auto* const p = static_cast<const MicroOpPayload*>(payload);
    CI_SlowMem<first, false, false>(ppc_state, p[0], ci_pages, ci_dbat);
    if (!CI_MicroMemAccess<second, false, false>(ppc_state, p[1], ci_pages, ci_dbat))
      CI_SlowMem<second, false, false>(ppc_state, p[1], ci_pages, ci_dbat);
    CI_CHAIN_EXIT(payload, kPairSize);
  }

  template <Body first, Body second>
  static s32 PairAA(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const auto* const p = static_cast<const MicroOpPayload*>(payload);
    first(ppc_state, p[0]);
    second(ppc_state, p[1]);
    CI_CHAIN_EXIT(payload, kPairSize);
  }
  template <Body first, CIMemKind second, bool indexed = false>
  static s32 PairAM(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const auto* const p = static_cast<const MicroOpPayload*>(payload);
    first(ppc_state, p[0]);
    if (!CI_MicroMemAccess<second, indexed, false>(ppc_state, p[1], ci_pages, ci_dbat)) [[unlikely]]
      CI_MUSTTAIL return PairSlowSecond<second, indexed>(ppc_state, payload, ci_pages, ci_dbat);
    CI_CHAIN_EXIT(payload, kPairSize);
  }
  template <CIMemKind first, Body second, bool indexed = false>
  static s32 PairMA(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const auto* const p = static_cast<const MicroOpPayload*>(payload);
    if (!CI_MicroMemAccess<first, indexed, false>(ppc_state, p[0], ci_pages, ci_dbat)) [[unlikely]]
      CI_MUSTTAIL return PairSlowFirstThen<first, second, indexed>(ppc_state, payload, ci_pages, ci_dbat);
    second(ppc_state, p[1]);
    CI_CHAIN_EXIT(payload, kPairSize);
  }
  template <CIMemKind first, CIMemKind second>
  static s32 PairMM(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const auto* const p = static_cast<const MicroOpPayload*>(payload);
    if (!CI_MicroMemAccess<first, false, false>(ppc_state, p[0], ci_pages, ci_dbat)) [[unlikely]]
      CI_MUSTTAIL return PairSlowFirstThenMem<first, second>(ppc_state, payload, ci_pages, ci_dbat);
    if (!CI_MicroMemAccess<second, false, false>(ppc_state, p[1], ci_pages, ci_dbat)) [[unlikely]]
      CI_MUSTTAIL return PairSlowSecond<second>(ppc_state, payload, ci_pages, ci_dbat);
    CI_CHAIN_EXIT(payload, kPairSize);
  }
  // Null when (a, b) is not a fused pair.
  static AnyCallback GetPair(MicroOpCode a, MicroOpCode b);

  // The memory micro-op cannot take the direct path: CI_SlowMem, then carry on. Same signature, so
  // both hops are tail calls and the hot handlers never make a call.
  template <CIMemKind kind, bool indexed, bool update>
  [[gnu::noinline]] static s32 MemSlow(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    CI_SlowMem<kind, indexed, update>(ppc_state, *static_cast<const MicroOpPayload*>(payload), ci_pages, ci_dbat);
    CI_MICRO_NEXT();
  }
};

#undef CI_MICRO_MEM
#undef CI_MICRO_NEXT

const CachedInterpreter::AnyCallback
    CachedInterpreter::MicroOpHandlers::table[static_cast<size_t>(MicroOpCode::COUNT)] = {
        &MicroOpHandlers::CONST32,
        &MicroOpHandlers::CONST32_ADDRA,
        &MicroOpHandlers::ADDI,
        &MicroOpHandlers::ADDIS,
        &MicroOpHandlers::ORI,
        &MicroOpHandlers::ORIS,
        &MicroOpHandlers::XORI,
        &MicroOpHandlers::XORIS,
        &MicroOpHandlers::ANDI,
        &MicroOpHandlers::ANDIS,
        &MicroOpHandlers::RLWINM_IMM,
        &MicroOpHandlers::AND_RR,
        &MicroOpHandlers::OR_RR,
        &MicroOpHandlers::XOR_RR,
        &MicroOpHandlers::RLWIMI_IMM,
        &MicroOpHandlers::RLWNM_VAR,
        &MicroOpHandlers::ANDC_RR,
        &MicroOpHandlers::ORC_RR,
        &MicroOpHandlers::NAND_RR,
        &MicroOpHandlers::NOR_RR,
        &MicroOpHandlers::EQV_RR,
        &MicroOpHandlers::CNTLZW,
        &MicroOpHandlers::EXTSB,
        &MicroOpHandlers::EXTSH,
        &MicroOpHandlers::SLW_VAR,
        &MicroOpHandlers::SRW_VAR,
        &MicroOpHandlers::SRAW_VAR,
        &MicroOpHandlers::SRAWI_IMM,
        &MicroOpHandlers::ADD_RR,
        &MicroOpHandlers::ADDC_RR,
        &MicroOpHandlers::ADDE_RR,
        &MicroOpHandlers::ADDME,
        &MicroOpHandlers::ADDZE,
        &MicroOpHandlers::SUBF_RR,
        &MicroOpHandlers::SUBFC_RR,
        &MicroOpHandlers::SUBFE_RR,
        &MicroOpHandlers::SUBFME,
        &MicroOpHandlers::SUBFZE,
        &MicroOpHandlers::CMP_S_RR,
        &MicroOpHandlers::CMPL_U_RR,
        &MicroOpHandlers::CMP_S_IMM,
        &MicroOpHandlers::CMPL_U_IMM,
        &MicroOpHandlers::MULLI,
        &MicroOpHandlers::SUBFIC,
        &MicroOpHandlers::ADDIC,
        &MicroOpHandlers::NEG,
        &MicroOpHandlers::MULLW,
        &MicroOpHandlers::MULHW,
        &MicroOpHandlers::MULHWU,
        &MicroOpHandlers::DIVW,
        &MicroOpHandlers::DIVWU,
        &MicroOpHandlers::MFSPR_RAW,
        &MicroOpHandlers::MTSPR_RAW,
        &MicroOpHandlers::ADD_IMM32,
        &MicroOpHandlers::CONST_SPR,
        &MicroOpHandlers::MEM_LWZ,
        &MicroOpHandlers::MEM_LBZ,
        &MicroOpHandlers::MEM_LHZ,
        &MicroOpHandlers::MEM_LHA,
        &MicroOpHandlers::MEM_STW,
        &MicroOpHandlers::MEM_STB,
        &MicroOpHandlers::MEM_STH,
        &MicroOpHandlers::MEM_LWZX,
        &MicroOpHandlers::MEM_LBZX,
        &MicroOpHandlers::MEM_LHZX,
        &MicroOpHandlers::MEM_LHAX,
        &MicroOpHandlers::MEM_STWX,
        &MicroOpHandlers::MEM_STBX,
        &MicroOpHandlers::MEM_STHX,
        &MicroOpHandlers::MEM_LWZU,
        &MicroOpHandlers::MEM_LBZU,
        &MicroOpHandlers::MEM_LHZU,
        &MicroOpHandlers::MEM_LHAU,
        &MicroOpHandlers::MEM_STWU,
        &MicroOpHandlers::MEM_STBU,
        &MicroOpHandlers::MEM_STHU,
        &MicroOpHandlers::MEM_LWZUX,
        &MicroOpHandlers::MEM_LBZUX,
        &MicroOpHandlers::MEM_LHZUX,
        &MicroOpHandlers::MEM_LHAUX,
        &MicroOpHandlers::MEM_STWUX,
        &MicroOpHandlers::MEM_STBUX,
        &MicroOpHandlers::MEM_STHUX,
        &MicroOpHandlers::NOP,
};

// The ops that take part in fused pairs: the hottest simple ops and the plain D-form loads/stores.
// (Two copies of each list: the preprocessor will not expand a macro inside itself.)
#define CI_PAIR_ALU_1(X, ...)                                                                      \
  X(CONST32, __VA_ARGS__) X(ADD_IMM32, __VA_ARGS__) X(RLWINM_IMM, __VA_ARGS__)                     \
  X(OR_RR, __VA_ARGS__) X(ADD_RR, __VA_ARGS__) X(MFSPR_RAW, __VA_ARGS__)                           \
  X(MTSPR_RAW, __VA_ARGS__) X(CONST_SPR, __VA_ARGS__)
#define CI_PAIR_ALU_2(X, ...)                                                                      \
  X(CONST32, __VA_ARGS__) X(ADD_IMM32, __VA_ARGS__) X(RLWINM_IMM, __VA_ARGS__)                     \
  X(OR_RR, __VA_ARGS__) X(ADD_RR, __VA_ARGS__) X(MFSPR_RAW, __VA_ARGS__)                           \
  X(MTSPR_RAW, __VA_ARGS__) X(CONST_SPR, __VA_ARGS__)
#define CI_PAIR_MEM_1(X, ...)                                                                      \
  X(LWZ, __VA_ARGS__) X(STW, __VA_ARGS__) X(LBZ, __VA_ARGS__) X(STB, __VA_ARGS__)
#define CI_PAIR_MEM_2(X, ...)                                                                      \
  X(LWZ, __VA_ARGS__) X(STW, __VA_ARGS__) X(LBZ, __VA_ARGS__) X(STB, __VA_ARGS__)

[[gnu::cold]] CachedInterpreter::AnyCallback CachedInterpreter::MicroOpHandlers::GetPair(MicroOpCode a,
                                                                           MicroOpCode b)
{
#define CI_PICK(FORM, ...) return AnyCallback{FORM<__VA_ARGS__>};
#define CI_CELL_AA(B, A)                                                                           \
  if (a == MicroOpCode::A && b == MicroOpCode::B)                                                  \
    CI_PICK(PairAA, &A##_body, &B##_body)
#define CI_ROW_AA(A, ...) CI_PAIR_ALU_2(CI_CELL_AA, A)
  CI_PAIR_ALU_1(CI_ROW_AA)
#define CI_CELL_AM(B, A)                                                                           \
  if (a == MicroOpCode::A && b == MicroOpCode::MEM_##B)                                            \
    CI_PICK(PairAM, &A##_body, CIMemKind::B)
#define CI_ROW_AM(A, ...) CI_PAIR_MEM_2(CI_CELL_AM, A)
  CI_PAIR_ALU_1(CI_ROW_AM)
#define CI_CELL_MA(B, A)                                                                           \
  if (a == MicroOpCode::MEM_##A && b == MicroOpCode::B)                                            \
    CI_PICK(PairMA, CIMemKind::A, &B##_body)
#define CI_ROW_MA(A, ...) CI_PAIR_ALU_2(CI_CELL_MA, A)
  CI_PAIR_MEM_1(CI_ROW_MA)
#define CI_CELL_MM(B, A)                                                                           \
  if (a == MicroOpCode::MEM_##A && b == MicroOpCode::MEM_##B)                                      \
    CI_PICK(PairMM, CIMemKind::A, CIMemKind::B)
#define CI_ROW_MM(A, ...) CI_PAIR_MEM_2(CI_CELL_MM, A)
  CI_PAIR_MEM_1(CI_ROW_MM)
  // RewindBox CIR+: surgical hot pairs (zero N^2 matrix bloat) targeting Segment 58/59 top blocks
  // (MKW race #1 0x8015d3fc, #4 0x807c0e9c, THP #2 0x801b6188, #3 0x801b5edc, halfword/bitops).
  if (a == MicroOpCode::MEM_STW && b == MicroOpCode::MEM_LHZ)
    CI_PICK(PairMM, CIMemKind::STW, CIMemKind::LHZ)
  if (a == MicroOpCode::MEM_LHZ && b == MicroOpCode::RLWINM_IMM)
    CI_PICK(PairMA, CIMemKind::LHZ, &RLWINM_IMM_body)
  if (a == MicroOpCode::ADD_IMM32 && b == MicroOpCode::MEM_LHZ)
    CI_PICK(PairAM, &ADD_IMM32_body, CIMemKind::LHZ)
  if (a == MicroOpCode::MEM_LBZX && b == MicroOpCode::RLWINM_IMM)
    return AnyCallback{PairMA<CIMemKind::LBZ, &RLWINM_IMM_body, true>};
  if (a == MicroOpCode::ADD_IMM32 && b == MicroOpCode::RLWNM_VAR)
    CI_PICK(PairAA, &ADD_IMM32_body, &RLWNM_VAR_body)
  if (a == MicroOpCode::RLWINM_IMM && b == MicroOpCode::MEM_STHX)
    return AnyCallback{PairAM<&RLWINM_IMM_body, CIMemKind::STH, true>};
  if (a == MicroOpCode::CNTLZW && b == MicroOpCode::SUBFIC)
    CI_PICK(PairAA, &CNTLZW_body, &SUBFIC_body)
  if (a == MicroOpCode::EXTSH && b == MicroOpCode::SUBFIC)
    CI_PICK(PairAA, &EXTSH_body, &SUBFIC_body)
  if (a == MicroOpCode::ADD_IMM32 && b == MicroOpCode::MEM_STWX)
    return AnyCallback{PairAM<&ADD_IMM32_body, CIMemKind::STW, true>};
  if (a == MicroOpCode::MEM_LWZX && b == MicroOpCode::ADD_RR)
    return AnyCallback{PairMA<CIMemKind::LWZ, &ADD_RR_body, true>};
  if (a == MicroOpCode::MEM_LWZX && b == MicroOpCode::ADD_IMM32)
    return AnyCallback{PairMA<CIMemKind::LWZ, &ADD_IMM32_body, true>};
  if (a == MicroOpCode::MEM_LWZX && b == MicroOpCode::RLWINM_IMM)
    return AnyCallback{PairMA<CIMemKind::LWZ, &RLWINM_IMM_body, true>};
  if (a == MicroOpCode::SUBF_RR && b == MicroOpCode::ADD_IMM32)
    CI_PICK(PairAA, &SUBF_RR_body, &ADD_IMM32_body)
  if (a == MicroOpCode::ADD_IMM32 && b == MicroOpCode::SUBF_RR)
    CI_PICK(PairAA, &ADD_IMM32_body, &SUBF_RR_body)
  if (a == MicroOpCode::MEM_LWZ && b == MicroOpCode::SUBF_RR)
    CI_PICK(PairMA, CIMemKind::LWZ, &SUBF_RR_body)
  if (a == MicroOpCode::SUBF_RR && b == MicroOpCode::MEM_STW)
    CI_PICK(PairAM, &SUBF_RR_body, CIMemKind::STW)
  if (a == MicroOpCode::SUBF_RR && b == MicroOpCode::RLWINM_IMM)
    CI_PICK(PairAA, &SUBF_RR_body, &RLWINM_IMM_body)
  if (a == MicroOpCode::AND_RR && b == MicroOpCode::OR_RR)
    CI_PICK(PairAA, &AND_RR_body, &OR_RR_body)
  if (a == MicroOpCode::MEM_LWZ && b == MicroOpCode::ANDI)
    CI_PICK(PairMA, CIMemKind::LWZ, &ANDI_body)
  if (a == MicroOpCode::ANDI && b == MicroOpCode::OR_RR)
    CI_PICK(PairAA, &ANDI_body, &OR_RR_body)
  if (a == MicroOpCode::MEM_LWZ && b == MicroOpCode::ORI)
    CI_PICK(PairMA, CIMemKind::LWZ, &ORI_body)
  if (a == MicroOpCode::ORI && b == MicroOpCode::MEM_STW)
    CI_PICK(PairAM, &ORI_body, CIMemKind::STW)
  if (a == MicroOpCode::MEM_LWZ && b == MicroOpCode::SLW_VAR)
    CI_PICK(PairMA, CIMemKind::LWZ, &SLW_VAR_body)
  if (a == MicroOpCode::MEM_LWZ && b == MicroOpCode::SRW_VAR)
    CI_PICK(PairMA, CIMemKind::LWZ, &SRW_VAR_body)
  if (a == MicroOpCode::SLW_VAR && b == MicroOpCode::ADD_RR)
    CI_PICK(PairAA, &SLW_VAR_body, &ADD_RR_body)
  if (a == MicroOpCode::SRAWI_IMM && b == MicroOpCode::ADD_RR)
    CI_PICK(PairAA, &SRAWI_IMM_body, &ADD_RR_body)
  if (a == MicroOpCode::MEM_LHZ && b == MicroOpCode::ADD_IMM32)
    CI_PICK(PairMA, CIMemKind::LHZ, &ADD_IMM32_body)
  if (a == MicroOpCode::MEM_LHZ && b == MicroOpCode::MEM_STH)
    CI_PICK(PairMM, CIMemKind::LHZ, CIMemKind::STH)
  if (a == MicroOpCode::MEM_LHA && b == MicroOpCode::ADD_IMM32)
    CI_PICK(PairMA, CIMemKind::LHA, &ADD_IMM32_body)
  if (a == MicroOpCode::ADD_IMM32 && b == MicroOpCode::MEM_STH)
    CI_PICK(PairAM, &ADD_IMM32_body, CIMemKind::STH)
  if (a == MicroOpCode::RLWINM_IMM && b == MicroOpCode::MEM_STH)
    CI_PICK(PairAM, &RLWINM_IMM_body, CIMemKind::STH)
  if (a == MicroOpCode::CONST32 && b == MicroOpCode::MEM_STH)
    CI_PICK(PairAM, &CONST32_body, CIMemKind::STH)
#undef CI_ROW_MM
#undef CI_CELL_MM
#undef CI_ROW_MA
#undef CI_CELL_MA
#undef CI_ROW_AM
#undef CI_CELL_AM
#undef CI_ROW_AA
#undef CI_CELL_AA
#undef CI_PICK
  return nullptr;
}

[[gnu::cold]] std::vector<CachedInterpreter::AnyCallback> CachedInterpreter::GetMicroOpPairCallbacks()
{
  std::vector<AnyCallback> callbacks;
  for (u32 a = 0; a < static_cast<u32>(MicroOpCode::COUNT); ++a)
  {
    for (u32 b = 0; b < static_cast<u32>(MicroOpCode::COUNT); ++b)
    {
      if (const AnyCallback pair = MicroOpHandlers::GetPair(static_cast<MicroOpCode>(a),
                                                            static_cast<MicroOpCode>(b)))
      {
        callbacks.push_back(pair);
      }
    }
  }
  return callbacks;
}

std::span<const CachedInterpreter::AnyCallback> CachedInterpreter::GetMicroOpCallbacks()
{
  return {MicroOpHandlers::table, static_cast<size_t>(MicroOpCode::COUNT)};
}

// RewindBox CIR+: fused 3-op PowerPC function prologue & epilogue (4 leaf handlers, ~400 B .text).
[[gnu::cold, gnu::noinline]] s32 CachedInterpreter::PrologueStwuMflrStwCold(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  const auto& ops = *static_cast<const StackFrameOpOperands*>(payload);
  const MicroOpPayload m0 = {ops.ra, ops.ra, 0, 0, CI_MakeDForm(37, ops.ra, ops.ra, ops.d0)};
  CI_SlowMem<CIMemKind::STW, false, true>(ppc_state, m0, ci_pages, ci_dbat);
  ppc_state.gpr[ops.rt] = LR(ppc_state);
  const MicroOpPayload m2 = {ops.rt, ops.ra, 0, 0, CI_MakeDForm(36, ops.rt, ops.ra, ops.d1)};
  CI_SlowMem<CIMemKind::STW, false, false>(ppc_state, m2, ci_pages, ci_dbat);
  CI_CHAIN_EXIT(payload, sizeof(StackFrameOpOperands));
}

s32 CachedInterpreter::PrologueStwuMflrStw(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  static_assert(sizeof(StackFrameOpOperands) == 8 &&
                sizeof(StackFrameOpOperands) % alignof(AnyCallback) == 0);
  const auto& ops = *static_cast<const StackFrameOpOperands*>(payload);
  const u32 old_sp = ppc_state.gpr[ops.ra];
  const u32 ea0 = old_sp + static_cast<u32>(s32{ops.d0});
  const u32 ea1 = ea0 + static_cast<u32>(s32{ops.d1});
  u8* const page = CI_PagePtr(ci_pages, ea0);
  if (page == nullptr || ((ea0 | ea1) & 3u) != 0 ||
      ((ea0 ^ ea1) >> PowerPC::BAT_INDEX_SHIFT) != 0) [[unlikely]]
  {
    CI_MUSTTAIL return PrologueStwuMflrStwCold(ppc_state, payload, ci_pages, ci_dbat);
  }
  const u32 lr = LR(ppc_state);
  CI_WriteHost<u32>(page + (ea0 & CI_PAGE_OFFSET_MASK), Common::swap32(old_sp));
  CI_WriteHost<u32>(page + (ea1 & CI_PAGE_OFFSET_MASK), Common::swap32(lr));
  ppc_state.gpr[ops.rt] = lr;
  ppc_state.gpr[ops.ra] = ea0;
  CI_CHAIN_EXIT(payload, sizeof(StackFrameOpOperands));
}

[[gnu::cold, gnu::noinline]] s32 CachedInterpreter::EpilogueLwzMtlrAddiCold(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  const auto& ops = *static_cast<const StackFrameOpOperands*>(payload);
  const MicroOpPayload m0 = {ops.rt, ops.ra, 0, 0, CI_MakeDForm(32, ops.rt, ops.ra, ops.d0)};
  CI_SlowMem<CIMemKind::LWZ, false, false>(ppc_state, m0, ci_pages, ci_dbat);
  LR(ppc_state) = ppc_state.gpr[ops.rt];
  ppc_state.gpr[ops.ra] += static_cast<u32>(s32{ops.d1});
  CI_CHAIN_EXIT(payload, sizeof(StackFrameOpOperands));
}

s32 CachedInterpreter::EpilogueLwzMtlrAddi(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  static_assert(sizeof(StackFrameOpOperands) == 8 &&
                sizeof(StackFrameOpOperands) % alignof(AnyCallback) == 0);
  const auto& ops = *static_cast<const StackFrameOpOperands*>(payload);
  const u32 sp = ppc_state.gpr[ops.ra];
  const u32 ea0 = sp + static_cast<u32>(s32{ops.d0});
  u8* const page = CI_PagePtr(ci_pages, ea0);
  if (page == nullptr || (ea0 & 3u) != 0) [[unlikely]]
    CI_MUSTTAIL return EpilogueLwzMtlrAddiCold(ppc_state, payload, ci_pages, ci_dbat);
  const u32 val = Common::swap32(CI_ReadHost<u32>(page + (ea0 & CI_PAGE_OFFSET_MASK)));
  ppc_state.gpr[ops.rt] = val;
  LR(ppc_state) = val;
  ppc_state.gpr[ops.ra] = sp + static_cast<u32>(s32{ops.d1});
  CI_CHAIN_EXIT(payload, sizeof(StackFrameOpOperands));
}

[[gnu::cold]] std::vector<CachedInterpreter::AnyCallback> CachedInterpreter::GetStackFrameOpCallbacks()
{
  return {
      AnyCallback{PrologueStwuMflrStw},
      AnyCallback{EpilogueLwzMtlrAddi},
  };
}

[[gnu::cold]] s32 CachedInterpreter::StackFrameOpDisasm(std::ostream& stream, const void* payload)
{
  const auto& ops = *static_cast<const StackFrameOpOperands*>(payload);
  fmt::println(stream, "StackFrameOp(rA=r{}, rT=r{}, d0={}, d1={})", ops.ra, ops.rt, ops.d0, ops.d1);
  return sizeof(AnyCallback) + sizeof(StackFrameOpOperands);
}

// RewindBox CIR+: 4-op function epilogue + RAS return (lwz rT,d0(sp); mtlr rT; addi sp,sp,d1; blr).
[[gnu::cold, gnu::noinline]] s32 CachedInterpreter::EpilogueBlrLinkCold(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  const auto& ops = *static_cast<const EpilogueBlrLinkOperands*>(payload);
  const MicroOpPayload m0 = {ops.frame.rt, ops.frame.ra, 0, 0,
                             CI_MakeDForm(32, ops.frame.rt, ops.frame.ra, ops.frame.d0)};
  CI_SlowMem<CIMemKind::LWZ, false, false>(ppc_state, m0, ci_pages, ci_dbat);
  const u32 val = ppc_state.gpr[ops.frame.rt];
  LR(ppc_state) = val;
  ppc_state.gpr[ops.frame.ra] += static_cast<u32>(s32{ops.frame.d1});
  const u32 next_pc = val & ~u32{3};
  CI_FOLLOW_BLR_EXIT(ops.link, next_pc);
}

s32 CachedInterpreter::EpilogueBlrLink(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  static_assert(offsetof(EpilogueBlrLinkOperands, link) == 0);
  static_assert(sizeof(EpilogueBlrLinkOperands) % alignof(AnyCallback) == 0);
  const auto& ops = *static_cast<const EpilogueBlrLinkOperands*>(payload);
  const u32 sp = ppc_state.gpr[ops.frame.ra];
  const u32 ea0 = sp + static_cast<u32>(s32{ops.frame.d0});
  u8* const page = CI_PagePtr(ci_pages, ea0);
  if (page == nullptr || (ea0 & 3u) != 0) [[unlikely]]
    CI_MUSTTAIL return EpilogueBlrLinkCold(ppc_state, payload, ci_pages, ci_dbat);
  const u32 val = Common::swap32(CI_ReadHost<u32>(page + (ea0 & CI_PAGE_OFFSET_MASK)));
  ppc_state.gpr[ops.frame.rt] = val;
  LR(ppc_state) = val;
  ppc_state.gpr[ops.frame.ra] = sp + static_cast<u32>(s32{ops.frame.d1});
  const u32 next_pc = val & ~u32{3};
  CI_FOLLOW_BLR_EXIT(ops.link, next_pc);
}

[[gnu::cold]] s32 CachedInterpreter::EpilogueBlrLinkDisasm(std::ostream& stream, const void* payload)
{
  const auto& ops = *static_cast<const EpilogueBlrLinkOperands*>(payload);
  fmt::println(stream, "EpilogueBlrLink(rA=r{}, rT=r{}, d0={}, d1={}, downcount={})", ops.frame.ra,
               ops.frame.rt, ops.frame.d0, ops.frame.d1, ops.link.downcount);
  return sizeof(AnyCallback) + sizeof(ops);
}

// RewindBox CIR+: 2-op leaf function tail (ADD_IMM32 / RLWINM_IMM / CONST32 / MEM_LWZ + blr).
[[gnu::cold, gnu::noinline]] s32 CachedInterpreter::OpBlrLinkLwzCold(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  const auto& ops = *static_cast<const OpBlrLinkOperands*>(payload);
  CI_SlowMem<CIMemKind::LWZ, false, false>(ppc_state, ops.op, ci_pages, ci_dbat);
  const u32 next_pc = LR(ppc_state) & ~u32{3};
  CI_FOLLOW_BLR_EXIT(ops.link, next_pc);
}

template <int kind>
s32 CachedInterpreter::OpBlrLink(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  static_assert(offsetof(OpBlrLinkOperands, link) == 0);
  static_assert(sizeof(OpBlrLinkOperands) % alignof(AnyCallback) == 0);
  const auto& ops = *static_cast<const OpBlrLinkOperands*>(payload);
  if constexpr (kind == 0)
  {
    ppc_state.gpr[ops.op.rd] = ppc_state.gpr[ops.op.ra] + ops.op.imm;
  }
  else if constexpr (kind == 1)
  {
    const u32 result = std::rotl(ppc_state.gpr[ops.op.ra], ops.op.rb) & ops.op.imm;
    ppc_state.gpr[ops.op.rd] = result;
    if (ops.op.rc) [[unlikely]]
      CI_UpdateCR0(ppc_state, result);
  }
  else if constexpr (kind == 2)
  {
    ppc_state.gpr[ops.op.rd] = ops.op.imm;
  }
  else
  {
    if (!CI_MicroMemAccess<CIMemKind::LWZ, false, false>(ppc_state, ops.op, ci_pages, ci_dbat)) [[unlikely]]
      CI_MUSTTAIL return OpBlrLinkLwzCold(ppc_state, payload, ci_pages, ci_dbat);
  }
  const u32 next_pc = LR(ppc_state) & ~u32{3};
  CI_FOLLOW_BLR_EXIT(ops.link, next_pc);
}

[[gnu::cold]] s32 CachedInterpreter::OpBlrLinkDisasm(std::ostream& stream, const void* payload)
{
  const auto& ops = *static_cast<const OpBlrLinkOperands*>(payload);
  fmt::println(stream, "OpBlrLink(rd={}, ra={}, imm={:#010x}, downcount={})", ops.op.rd, ops.op.ra,
               ops.op.imm, ops.link.downcount);
  return sizeof(AnyCallback) + sizeof(ops);
}

[[gnu::cold]] CachedInterpreter::AnyCallback CachedInterpreter::GetOpBlrLinkCallback(MicroOpCode code)
{
  switch (code)
  {
  case MicroOpCode::ADD_IMM32:
    return AnyCallback{OpBlrLink<0>};
  case MicroOpCode::RLWINM_IMM:
    return AnyCallback{OpBlrLink<1>};
  case MicroOpCode::CONST32:
    return AnyCallback{OpBlrLink<2>};
  case MicroOpCode::MEM_LWZ:
    return AnyCallback{OpBlrLink<3>};
  default:
    return nullptr;
  }
}

// RewindBox CIR+: fused unconditional bctr/bctrl with static-edge RAS push (zero runtime writes
// to s_code_buffer on polymorphic misses).
template <bool lk>
s32 CachedInterpreter::BctrLink(PowerPC::PowerPCState& ppc_state, const void* payload,
                                const void* const* ci_pages, const u32* ci_dbat)
{
  static_assert(offsetof(BctrLinkOperands, link) == 0);
  static_assert(sizeof(BctrLinkOperands) % alignof(AnyCallback) == 0);
  const auto& ops = *static_cast<const BctrLinkOperands*>(payload);
  const u32 next_pc = CTR(ppc_state) & ~u32{3};
  const u32 cur_flags = static_cast<u32>(ppc_state.feature_flags);
  if constexpr (lk)
  {
    LR(ppc_state) = ops.lr_value;
    if (ops.ret_edge.cb != nullptr && ops.ret_edge.cb != AnyCallback{ChainToNonChainEntry})
        [[likely]]
    {
      CIRRasEntry& ras = s_ras[s_ras_sp & kCIRRasMask];
      ++s_ras_sp;
      ras.pc = ops.lr_value;
      ras.flags = cur_flags;
      ras.generation = s_dyn_generation;
      ras.bl_gen = 0;
      ras.cb = ops.ret_edge.cb;
      ras.payload = ops.ret_edge.payload;
      ras.fill_slot = nullptr;
    }
  }
  ppc_state.pc = next_pc;
  ppc_state.downcount -= ops.link.downcount;
  if (ppc_state.downcount <= 0) [[unlikely]]
  {
    ppc_state.npc = next_pc;
    return 0;
  }
  if (ops.link.dyn.cb != nullptr && ops.link.dyn.pc == next_pc &&
      ops.link.dyn.generation == s_dyn_generation && ops.link.dyn.flags == cur_flags) [[likely]]
  {
    CI_MUSTTAIL return ops.link.dyn.cb(ppc_state, ops.link.dyn.payload, ci_pages, ci_dbat);
  }
  ppc_state.npc = next_pc;
  CI_MUSTTAIL return LinkBlockDynMiss(ppc_state, payload, ci_pages, ci_dbat);
}

[[gnu::cold]] s32 CachedInterpreter::BctrLinkDisasm(std::ostream& stream, const void* payload)
{
  const auto& ops = *static_cast<const BctrLinkOperands*>(payload);
  fmt::println(stream, "BctrLink(lr={:#010x}, downcount={})", ops.lr_value, ops.link.downcount);
  return sizeof(AnyCallback) + sizeof(ops);
}

[[gnu::cold]] std::vector<CachedInterpreter::AnyCallback> CachedInterpreter::GetOpBlrLinkCallbacks()
{
  return {
      AnyCallback{OpBlrLink<0>},
      AnyCallback{OpBlrLink<1>},
      AnyCallback{OpBlrLink<2>},
      AnyCallback{OpBlrLink<3>},
  };
}

// RewindBox CIR+: 24-byte same-base quad load/store bursts (3-4 ops, single BAT page check).
// kind: 0=LWZ, 1=STW, 2=LFS, 3=STFS, 4=LFD, 5=STFD, 6=PSQL, 7=PSQST.
template <int kind>
[[gnu::cold, gnu::noinline]] s32 CachedInterpreter::QuadMemCold(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  const auto& ops = *static_cast<const QuadMemOperands*>(payload);
  // RewindBox CIR+: same-address gather-pipe burst (STW/STFS/STFD) in one check.
  if constexpr (kind == 1 || kind == 3 || kind == 5)
  {
    constexpr u32 gp_size = (kind == 5) ? 8u : 4u;
    const u32 ea0 = ppc_state.gpr[ops.ra] + static_cast<u32>(s32{ops.off[0]});
    const bool same_off = (ops.off[1] == ops.off[0]) && (ops.off[2] == ops.off[0]) &&
                          (ops.count < 4 || ops.off[3] == ops.off[0]);
    if (same_off && !ppc_state.msr.LE && (ea0 & 3u) == 0 &&
        (ea0 & 0xFFFu) + gp_size <= 0x1000u && CI_IsGatherPipeWrite(ci_dbat, ea0))
    {
      u8* gp = ppc_state.gather_pipe_ptr;
      for (u32 k = 0; k < ops.count; ++k)
      {
        if constexpr (kind == 1)
        {
          const u32 v = Common::swap32(ppc_state.gpr[ops.regs[k]]);
          std::memcpy(gp, &v, sizeof(v));
          gp += sizeof(v);
        }
        else if constexpr (kind == 3)
        {
          const u32 v = Common::swap32(ConvertToSingle(ppc_state.ps[ops.regs[k]].PS0AsU64()));
          std::memcpy(gp, &v, sizeof(v));
          gp += sizeof(v);
        }
        else
        {
          const u64 v = Common::swap64(ppc_state.ps[ops.regs[k]].PS0AsU64());
          std::memcpy(gp, &v, sizeof(v));
          gp += sizeof(v);
        }
        if (static_cast<std::size_t>(gp - ppc_state.gather_pipe_base_ptr) >= GPFifo::GATHER_PIPE_SIZE)
        {
          ppc_state.gather_pipe_ptr = gp;
          s_gpfifo->FastCheckGatherPipe();
          gp = ppc_state.gather_pipe_ptr;
        }
      }
      ppc_state.gather_pipe_ptr = gp;
      CI_CHAIN_EXIT(payload, sizeof(QuadMemOperands));
    }
  }
  for (u32 k = 0; k < ops.count; ++k)
  {
    if constexpr (kind == 0)
    {
      const u32 ea = ppc_state.gpr[ops.ra] + static_cast<u32>(s32{ops.off[k]});
      u8* const page = CI_PagePtr(ci_pages, ea);
      const u32 offset = ea & CI_PAGE_OFFSET_MASK;
      if (page != nullptr && !ppc_state.msr.LE && offset <= PowerPC::BAT_PAGE_SIZE - 4)
      {
        ppc_state.gpr[ops.regs[k]] = Common::swap32(CI_ReadHost<u32>(page + offset));
        continue;
      }
      const UGeckoInstruction inst{CI_MakeDForm(32, ops.regs[k], ops.ra, ops.off[k])};
      Interpreter::lwz(*s_interpreter, inst);
    }
    else if constexpr (kind == 1)
    {
      const UGeckoInstruction inst{CI_MakeDForm(36, ops.regs[k], ops.ra, ops.off[k])};
      const u32 ea = ppc_state.gpr[ops.ra] + static_cast<u32>(s32{ops.off[k]});
      if (CI_TryGatherPipeStore<CIMemKind::STW>(ppc_state, ci_dbat, inst, ea))
        continue;
      u8* const page = CI_PagePtr(ci_pages, ea);
      const u32 offset = ea & CI_PAGE_OFFSET_MASK;
      if (page != nullptr && !ppc_state.msr.LE && offset <= PowerPC::BAT_PAGE_SIZE - 4 &&
          !CI_IsWriteInhibitedPage(ci_dbat, ea))
      {
        CI_WriteHost<u32>(page + offset, Common::swap32(ppc_state.gpr[ops.regs[k]]));
        continue;
      }
      Interpreter::stw(*s_interpreter, inst);
    }
    else if constexpr (kind == 2)
    {
      const u32 ea = ppc_state.gpr[ops.ra] + static_cast<u32>(s32{ops.off[k]});
      u8* const page = CI_PagePtr(ci_pages, ea);
      const u32 offset = ea & CI_PAGE_OFFSET_MASK;
      if (page != nullptr && !ppc_state.msr.LE && offset <= PowerPC::BAT_PAGE_SIZE - 4)
      {
        ppc_state.ps[ops.regs[k]].Fill(CI_FastConvertToDouble(Common::swap32(CI_ReadHost<u32>(page + offset))));
        continue;
      }
      const UGeckoInstruction inst{CI_MakeDForm(48, ops.regs[k], ops.ra, ops.off[k])};
      Interpreter::lfs(*s_interpreter, inst);
    }
    else if constexpr (kind == 3)
    {
      const UGeckoInstruction inst{CI_MakeDForm(52, ops.regs[k], ops.ra, ops.off[k])};
      const u32 ea = ppc_state.gpr[ops.ra] + static_cast<u32>(s32{ops.off[k]});
      if (CI_TryGatherPipeStore<CIMemKind::STFS>(ppc_state, ci_dbat, inst, ea))
        continue;
      u8* const page = CI_PagePtr(ci_pages, ea);
      const u32 offset = ea & CI_PAGE_OFFSET_MASK;
      if (page != nullptr && !ppc_state.msr.LE && offset <= PowerPC::BAT_PAGE_SIZE - 4 &&
          !CI_IsWriteInhibitedPage(ci_dbat, ea))
      {
        CI_WriteHost<u32>(page + offset, Common::swap32(ConvertToSingle(ppc_state.ps[ops.regs[k]].PS0AsU64())));
        continue;
      }
      Interpreter::stfs(*s_interpreter, inst);
    }
    else if constexpr (kind == 4)
    {
      const u32 ea = ppc_state.gpr[ops.ra] + static_cast<u32>(s32{ops.off[k]});
      u8* const page = CI_PagePtr(ci_pages, ea);
      const u32 offset = ea & CI_PAGE_OFFSET_MASK;
      if (page != nullptr && !ppc_state.msr.LE && offset <= PowerPC::BAT_PAGE_SIZE - 8)
      {
        ppc_state.ps[ops.regs[k]].SetPS0(Common::swap64(CI_ReadHost<u64>(page + offset)));
        continue;
      }
      const UGeckoInstruction inst{CI_MakeDForm(50, ops.regs[k], ops.ra, ops.off[k])};
      Interpreter::lfd(*s_interpreter, inst);
    }
    else if constexpr (kind == 5)
    {
      const UGeckoInstruction inst{CI_MakeDForm(54, ops.regs[k], ops.ra, ops.off[k])};
      const u32 ea = ppc_state.gpr[ops.ra] + static_cast<u32>(s32{ops.off[k]});
      if (CI_TryGatherPipeStore<CIMemKind::STFD>(ppc_state, ci_dbat, inst, ea))
        continue;
      u8* const page = CI_PagePtr(ci_pages, ea);
      const u32 offset = ea & CI_PAGE_OFFSET_MASK;
      if (page != nullptr && !ppc_state.msr.LE && offset <= PowerPC::BAT_PAGE_SIZE - 8 &&
          !CI_IsWriteInhibitedPage(ci_dbat, ea))
      {
        CI_WriteHost<u64>(page + offset, Common::swap64(ppc_state.ps[ops.regs[k]].PS0AsU64()));
        continue;
      }
      Interpreter::stfd(*s_interpreter, inst);
    }
    else if constexpr (kind == 6)
    {
      const u32 wi = (ops.psq_wi_packed >> (k * 4)) & 0xFu;
      const u32 w = wi >> 3;
      const u32 i_gqr = wi & 7u;
      const u32 ea = ppc_state.gpr[ops.ra] + static_cast<u32>(s32{ops.off[k]});
      u8* const page = CI_PagePtr(ci_pages, ea);
      if (page != nullptr)
      {
        const u32 offset = ea & CI_PAGE_OFFSET_MASK;
        const UGQR gqr(ppc_state.spr[SPR_GQR0 + i_gqr]);
        if (CI_PsqLoadHost(ppc_state, ops.regs[k], page + offset, offset, w != 0, gqr))
          continue;
      }
      const UGeckoInstruction inst{CI_MakePsqDForm(56, ops.regs[k], ops.ra, w, i_gqr, ops.off[k])};
      Interpreter::psq_l(*s_interpreter, inst);
    }
    else
    {
      const u32 wi = (ops.psq_wi_packed >> (k * 4)) & 0xFu;
      const u32 w = wi >> 3;
      const u32 i_gqr = wi & 7u;
      const UGeckoInstruction inst{CI_MakePsqDForm(60, ops.regs[k], ops.ra, w, i_gqr, ops.off[k])};
      const u32 ea = ppc_state.gpr[ops.ra] + static_cast<u32>(s32{ops.off[k]});
      if (CI_TryGatherPipePsqStore(ppc_state, ci_dbat, inst, false, ea))
        continue;
      u8* const page = CI_PagePtr(ci_pages, ea);
      if (page != nullptr)
      {
        const u32 offset = ea & CI_PAGE_OFFSET_MASK;
        const UGQR gqr(ppc_state.spr[SPR_GQR0 + i_gqr]);
        if (CI_PsqStoreHost(ppc_state, ci_dbat, ops.regs[k], ea, page + offset, offset, w != 0, gqr))
          continue;
      }
      Interpreter::psq_st(*s_interpreter, inst);
    }
  }
  CI_CHAIN_EXIT(payload, sizeof(QuadMemOperands));
}

template <int kind>
s32 CachedInterpreter::QuadMem(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  static_assert(sizeof(QuadMemOperands) == 16);
  const auto& ops = *static_cast<const QuadMemOperands*>(payload);
  const u32 base = ppc_state.gpr[ops.ra];
  const u32 ea0 = base + static_cast<u32>(s32{ops.off[0]});
  const u32 ea1 = base + static_cast<u32>(s32{ops.off[1]});
  const u32 ea2 = base + static_cast<u32>(s32{ops.off[2]});
  const bool has4 = ops.count == 4;
  const u32 ea3 = has4 ? (base + static_cast<u32>(s32{ops.off[3]})) : ea0;
  u8* const page = CI_PagePtr(ci_pages, ea0);
  const u32 diff = (ea0 ^ ea1) | (ea0 ^ ea2) | (ea0 ^ ea3);
  if (page == nullptr || ((ea0 | ea1 | ea2 | ea3) & 3u) != 0 ||
      (diff >> PowerPC::BAT_INDEX_SHIFT) != 0) [[unlikely]]
  {
    CI_MUSTTAIL return QuadMemCold<kind>(ppc_state, payload, ci_pages, ci_dbat);
  }
  const u32 o0 = ea0 & CI_PAGE_OFFSET_MASK;
  const u32 o1 = ea1 & CI_PAGE_OFFSET_MASK;
  const u32 o2 = ea2 & CI_PAGE_OFFSET_MASK;
  const u32 o3 = ea3 & CI_PAGE_OFFSET_MASK;
  if constexpr (kind >= 4)
  {
    const u32 max_off = std::max(std::max(o0, o1), std::max(o2, o3));
    if (max_off > PowerPC::BAT_PAGE_SIZE - 8) [[unlikely]]
      CI_MUSTTAIL return QuadMemCold<kind>(ppc_state, payload, ci_pages, ci_dbat);
  }
  if constexpr (kind == 6 || kind == 7)
  {
    const UGQR gqr(ppc_state.spr[SPR_GQR0 + (ops.psq_wi_packed & 7u)]);
    const EQuantizeType qtype = (kind == 6) ? gqr.ld_type.Value() : gqr.st_type.Value();
    if (HID2(ppc_state).LSQE == 0 || ppc_state.msr.LE || qtype != QUANTIZE_FLOAT) [[unlikely]]
      CI_MUSTTAIL return QuadMemCold<kind>(ppc_state, payload, ci_pages, ci_dbat);
  }

  auto do_one = [&](u32 k, u32 off) {
    u8* const host = page + off;
    if constexpr (kind == 0)
      ppc_state.gpr[ops.regs[k]] = Common::swap32(CI_ReadHost<u32>(host));
    else if constexpr (kind == 1)
      CI_WriteHost<u32>(host, Common::swap32(ppc_state.gpr[ops.regs[k]]));
    else if constexpr (kind == 2)
      ppc_state.ps[ops.regs[k]].Fill(CI_LoadLfsFastBits(host));
    else if constexpr (kind == 3)
      CI_WriteHost<u32>(host, Common::swap32(ConvertToSingle(ppc_state.ps[ops.regs[k]].PS0AsU64())));
    else if constexpr (kind == 4)
      ppc_state.ps[ops.regs[k]].SetPS0(Common::swap64(CI_ReadHost<u64>(host)));
    else if constexpr (kind == 5)
      CI_WriteHost<u64>(host, Common::swap64(ppc_state.ps[ops.regs[k]].PS0AsU64()));
    else if constexpr (kind == 6)
    {
      const bool single = ((ops.psq_wi_packed >> (k * 4 + 3)) & 1u) != 0;
      CI_LoadPsqFloatFastHost(ppc_state, ops.regs[k], host, single);
    }
    else
    {
      const bool single = ((ops.psq_wi_packed >> (k * 4 + 3)) & 1u) != 0;
      CI_WriteHost<u32>(host,
                        Common::swap32(ConvertToSingleFTZ(ppc_state.ps[ops.regs[k]].PS0AsU64())));
      if (!single)
      {
        CI_WriteHost<u32>(host + sizeof(u32),
                          Common::swap32(ConvertToSingleFTZ(ppc_state.ps[ops.regs[k]].PS1AsU64())));
      }
    }
  };
  do_one(0, o0);
  do_one(1, o1);
  do_one(2, o2);
  if (has4)
    do_one(3, o3);
  CI_CHAIN_EXIT(payload, sizeof(QuadMemOperands));
}

[[gnu::cold]] CachedInterpreter::AnyCallback CachedInterpreter::GetQuadMemCallback(int kind)
{
  switch (kind)
  {
  case 0: return AnyCallback{QuadMem<0>};
  case 1: return AnyCallback{QuadMem<1>};
  case 2: return AnyCallback{QuadMem<2>};
  case 3: return AnyCallback{QuadMem<3>};
  case 4: return AnyCallback{QuadMem<4>};
  case 5: return AnyCallback{QuadMem<5>};
  case 6: return AnyCallback{QuadMem<6>};
  case 7: return AnyCallback{QuadMem<7>};
  default: return nullptr;
  }
}

[[gnu::cold]] std::vector<CachedInterpreter::AnyCallback> CachedInterpreter::GetQuadMemCallbacks()
{
  std::vector<AnyCallback> out;
  for (int k = 0; k < 8; ++k)
    out.push_back(GetQuadMemCallback(k));
  return out;
}

[[gnu::cold]] s32 CachedInterpreter::QuadMemDisasm(std::ostream& stream, const void* payload)
{
  const auto& ops = *static_cast<const QuadMemOperands*>(payload);
  fmt::println(stream, "QuadMem(ra=r{}, count={}, r=[{},{},{},{}], off=[{},{},{},{}])", ops.ra,
               ops.count, ops.regs[0], ops.regs[1], ops.regs[2], ops.regs[3], ops.off[0],
               ops.off[1], ops.off[2], ops.off[3]);
  return sizeof(AnyCallback) + sizeof(QuadMemOperands);
}

s32 CachedInterpreter::QuadAddImm(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  static_assert(sizeof(QuadAddImmOperands) == 16);
  const auto& ops = *static_cast<const QuadAddImmOperands*>(payload);
  ppc_state.gpr[ops.rd[0]] = ppc_state.gpr[ops.ra[0]] + static_cast<u32>(s32{ops.imm[0]});
  ppc_state.gpr[ops.rd[1]] = ppc_state.gpr[ops.ra[1]] + static_cast<u32>(s32{ops.imm[1]});
  ppc_state.gpr[ops.rd[2]] = ppc_state.gpr[ops.ra[2]] + static_cast<u32>(s32{ops.imm[2]});
  ppc_state.gpr[ops.rd[3]] = ppc_state.gpr[ops.ra[3]] + static_cast<u32>(s32{ops.imm[3]});
  CI_CHAIN_EXIT(payload, sizeof(QuadAddImmOperands));
}

[[gnu::cold]] s32 CachedInterpreter::QuadAddImmDisasm(std::ostream& stream, const void* payload)
{
  const auto& ops = *static_cast<const QuadAddImmOperands*>(payload);
  fmt::println(stream, "QuadAddImm(r{}=r{}+{}, r{}=r{}+{}, r{}=r{}+{}, r{}=r{}+{})", ops.rd[0],
               ops.ra[0], ops.imm[0], ops.rd[1], ops.ra[1], ops.imm[1], ops.rd[2], ops.ra[2],
               ops.imm[2], ops.rd[3], ops.ra[3], ops.imm[3]);
  return sizeof(AnyCallback) + sizeof(QuadAddImmOperands);
}

[[gnu::cold, gnu::noinline]] s32 CachedInterpreter::FctiwzStfdLwzCold(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  const auto& ops = *static_cast<const FctiwzStfdLwzOperands*>(payload);
  const UGeckoInstruction i0{(63u << 26) | (u32{ops.ft} << 21) | (u32{ops.fs} << 11) | (15u << 1)};
  const UGeckoInstruction i1{CI_MakeDForm(54, ops.ft, ops.ra, ops.d)};
  const UGeckoInstruction i2{CI_MakeDForm(32, ops.rd, ops.ra, static_cast<s16>(ops.d + 4))};
  Interpreter::fctiwzx(*s_interpreter, i0);
  Interpreter::stfd(*s_interpreter, i1);
  Interpreter::lwz(*s_interpreter, i2);
  CI_CHAIN_EXIT(payload, sizeof(FctiwzStfdLwzOperands));
}

s32 CachedInterpreter::FctiwzStfdLwz(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  static_assert(sizeof(FctiwzStfdLwzOperands) == 8);
  const auto& ops = *static_cast<const FctiwzStfdLwzOperands*>(payload);
  const double b = ppc_state.ps[ops.fs].PS0AsDouble();
  const u32 ea = ppc_state.gpr[ops.ra] + static_cast<u32>(s32{ops.d});
  u8* const page = CI_PagePtr(ci_pages, ea);
  const u32 offset = ea & CI_PAGE_OFFSET_MASK;
  if (!(b >= -2147483648.0 && b < 2147483648.0) || page == nullptr || (ea & 3u) != 0 ||
      offset > PowerPC::BAT_PAGE_SIZE - sizeof(u64)) [[unlikely]]
  {
    CI_MUSTTAIL return FctiwzStfdLwzCold(ppc_state, payload, ci_pages, ci_dbat);
  }
  const s32 iv = static_cast<s32>(b);
  const double di = static_cast<double>(iv);
  if (di == b)
  {
    ppc_state.fpscr.ClearFIFR();
  }
  else if (ppc_state.fpscr.XE == 0 && ppc_state.fpscr.FEX == 0 && ppc_state.fpscr.XX != 0)
      [[likely]]
  {
    ppc_state.fpscr.FI = 1;
    ppc_state.fpscr.FR = 0;
  }
  else
  {
    CI_MUSTTAIL return FctiwzStfdLwzCold(ppc_state, payload, ci_pages, ci_dbat);
  }
  u64 result = 0xfff8000000000000ull | static_cast<u32>(iv);
  if (iv == 0 && std::signbit(b))
    result |= 0x100000000ull;
  ppc_state.ps[ops.ft].SetPS0(result);
  CI_WriteHost<u64>(page + offset, Common::swap64(result));
  ppc_state.gpr[ops.rd] = static_cast<u32>(iv);
  CI_CHAIN_EXIT(payload, sizeof(FctiwzStfdLwzOperands));
}

[[gnu::cold]] s32 CachedInterpreter::FctiwzStfdLwzDisasm(std::ostream& stream, const void* payload)
{
  const auto& ops = *static_cast<const FctiwzStfdLwzOperands*>(payload);
  fmt::println(stream, "FctiwzStfdLwz(f{}->f{}, d={}(r{})->r{})", ops.fs, ops.ft, ops.d, ops.ra,
               ops.rd);
  return sizeof(AnyCallback) + sizeof(FctiwzStfdLwzOperands);
}

// RewindBox CIR+: 3-op integer read-modify-write (lwz; addi; stw) with single BAT lookup.
[[gnu::cold, gnu::noinline]] s32 CachedInterpreter::LwzAddiStwCold(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  const auto& ops = *static_cast<const LwzAddiStwOperands*>(payload);
  const MicroOpPayload m0 = {ops.rd, ops.ra, 0, 0, CI_MakeDForm(32, ops.rd, ops.ra, ops.off)};
  CI_SlowMem<CIMemKind::LWZ, false, false>(ppc_state, m0, ci_pages, ci_dbat);
  ppc_state.gpr[ops.rd] += ops.add_imm;
  const MicroOpPayload m2 = {ops.rd, ops.ra, 0, 0, CI_MakeDForm(36, ops.rd, ops.ra, ops.off)};
  CI_SlowMem<CIMemKind::STW, false, false>(ppc_state, m2, ci_pages, ci_dbat);
  CI_CHAIN_EXIT(payload, sizeof(LwzAddiStwOperands));
}

s32 CachedInterpreter::LwzAddiStw(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  static_assert(sizeof(LwzAddiStwOperands) == 8 &&
                sizeof(LwzAddiStwOperands) % alignof(AnyCallback) == 0);
  const auto& ops = *static_cast<const LwzAddiStwOperands*>(payload);
  const u32 ea = ppc_state.gpr[ops.ra] + static_cast<u32>(s32{ops.off});
  u8* const page = CI_PagePtr(ci_pages, ea);
  if (page == nullptr || (ea & 3u) != 0) [[unlikely]]
    CI_MUSTTAIL return LwzAddiStwCold(ppc_state, payload, ci_pages, ci_dbat);
  u8* const host = page + (ea & CI_PAGE_OFFSET_MASK);
  const u32 val = Common::swap32(CI_ReadHost<u32>(host)) + ops.add_imm;
  ppc_state.gpr[ops.rd] = val;
  CI_WriteHost<u32>(host, Common::swap32(val));
  CI_CHAIN_EXIT(payload, sizeof(LwzAddiStwOperands));
}

[[gnu::cold]] s32 CachedInterpreter::LwzAddiStwDisasm(std::ostream& stream, const void* payload)
{
  const auto& ops = *static_cast<const LwzAddiStwOperands*>(payload);
  fmt::println(stream, "LwzAddiStw(r{}, {}(r{}), +{:#x})", ops.rd, ops.off, ops.ra, ops.add_imm);
  return sizeof(AnyCallback) + sizeof(LwzAddiStwOperands);
}

// RewindBox CIR+: 3-op array-index load (rlwinm; add; lwz).
[[gnu::cold, gnu::noinline]] s32 CachedInterpreter::RlwinmAddLwzCold(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  const auto& ops = *static_cast<const RlwinmAddLwzOperands*>(payload);
  const MicroOpPayload m2 = {ops.dst_rd, ops.ptr_rd, 0, 0,
                             CI_MakeDForm(32, ops.dst_rd, ops.ptr_rd, ops.off)};
  CI_SlowMem<CIMemKind::LWZ, false, false>(ppc_state, m2, ci_pages, ci_dbat);
  CI_CHAIN_EXIT(payload, sizeof(RlwinmAddLwzOperands));
}

s32 CachedInterpreter::RlwinmAddLwz(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  static_assert(sizeof(RlwinmAddLwzOperands) == 16 &&
                sizeof(RlwinmAddLwzOperands) % alignof(AnyCallback) == 0);
  const auto& ops = *static_cast<const RlwinmAddLwzOperands*>(payload);
  const u32 t = std::rotl(ppc_state.gpr[ops.idx_ra], ops.shift) & ops.mask;
  ppc_state.gpr[ops.tmp_rd] = t;
  const u32 p = ppc_state.gpr[ops.base_ra] + t;
  ppc_state.gpr[ops.ptr_rd] = p;
  const u32 ea = p + static_cast<u32>(s32{ops.off});
  u8* const page = CI_PagePtr(ci_pages, ea);
  if (page == nullptr || (ea & 3u) != 0) [[unlikely]]
    CI_MUSTTAIL return RlwinmAddLwzCold(ppc_state, payload, ci_pages, ci_dbat);
  ppc_state.gpr[ops.dst_rd] = Common::swap32(CI_ReadHost<u32>(page + (ea & CI_PAGE_OFFSET_MASK)));
  CI_CHAIN_EXIT(payload, sizeof(RlwinmAddLwzOperands));
}

[[gnu::cold]] s32 CachedInterpreter::RlwinmAddLwzDisasm(std::ostream& stream, const void* payload)
{
  const auto& ops = *static_cast<const RlwinmAddLwzOperands*>(payload);
  fmt::println(stream, "RlwinmAddLwz(r{}=(r{}<<{}&{:#x}), r{}=r{}+r{}, r{}={}(r{}))", ops.tmp_rd,
               ops.idx_ra, ops.shift, ops.mask, ops.ptr_rd, ops.base_ra, ops.tmp_rd, ops.dst_rd,
               ops.off, ops.ptr_rd);
  return sizeof(AnyCallback) + sizeof(RlwinmAddLwzOperands);
}

// RewindBox CIR+: 3-op load+cmpi/cmpli+bc static dual-edge super-record (2 separate BR x16 sites).
// Placed after CI_SlowMem so template lookup finds CI_SlowMem directly.
template <int kind, bool is_unsigned, u32 cr_bit>
[[gnu::cold, gnu::noinline]] s32 CachedInterpreter::MemCmpBranchLinkCold(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  constexpr CIMemKind mem_kind = (kind == 0) ? CIMemKind::LWZ :
                                 (kind == 1) ? CIMemKind::LBZ :
                                               CIMemKind::LHZ;
  const auto& ops = *static_cast<const MemCmpBranchLinkOperands*>(payload);
  const MicroOpPayload m = {ops.mem_rd, ops.mem_ra, 0, 0, ops.mem_inst};
  CI_SlowMem<mem_kind, false, false>(ppc_state, m, ci_pages, ci_dbat);
  bool less;
  bool greater;
  if constexpr (!is_unsigned)
  {
    const s32 a = static_cast<s32>(ppc_state.gpr[ops.cmp_ra]);
    const s32 b = s32{static_cast<s16>(ops.cmp_imm & 0xFFFF)};
    less = a < b;
    greater = a > b;
  }
  else
  {
    const u32 a = ppc_state.gpr[ops.cmp_ra];
    const u32 b = ops.cmp_imm & 0xFFFFu;
    less = a < b;
    greater = a > b;
  }
  CI_WriteCompare(ppc_state, ops.crfd_bo & 7u, less, greater);
  bool bit;
  if constexpr (cr_bit == 0)
    bit = less;
  else if constexpr (cr_bit == 1)
    bit = greater;
  else
    bit = !less && !greater;
  const bool taken = static_cast<u8>(bit) == ((ops.crfd_bo >> 3) & 1u);
  CI_FOLLOW_COND_STATIC(ops, taken);
}

template <int kind, bool is_unsigned, u32 cr_bit>
s32 CachedInterpreter::MemCmpBranchLink(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  static_assert(offsetof(MemCmpBranchLinkOperands, edges) == 0);
  static_assert(sizeof(MemCmpBranchLinkOperands) == 64 &&
                sizeof(MemCmpBranchLinkOperands) % alignof(AnyCallback) == 0);
  constexpr u32 align_mask = (kind == 0) ? 3u : (kind == 2 ? 1u : 0u);
  const auto& ops = *static_cast<const MemCmpBranchLinkOperands*>(payload);
  const u32 ea = ppc_state.gpr[ops.mem_ra] +
                 static_cast<u32>(s32{static_cast<s16>(ops.mem_inst & 0xFFFFu)});
  u8* const page = CI_PagePtr(ci_pages, ea);
  if (page == nullptr || (align_mask != 0 && (ea & align_mask) != 0)) [[unlikely]]
    CI_MUSTTAIL return MemCmpBranchLinkCold<kind, is_unsigned, cr_bit>(ppc_state, payload, ci_pages, ci_dbat);
  u8* const host = page + (ea & CI_PAGE_OFFSET_MASK);
  u32 val;
  if constexpr (kind == 0)
    val = Common::swap32(CI_ReadHost<u32>(host));
  else if constexpr (kind == 1)
    val = *host;
  else
    val = static_cast<u32>(Common::swap16(CI_ReadHost<u16>(host)));
  ppc_state.gpr[ops.mem_rd] = val;
  bool less;
  bool greater;
  if constexpr (!is_unsigned)
  {
    const s32 a = static_cast<s32>(ppc_state.gpr[ops.cmp_ra]);
    const s32 b = s32{static_cast<s16>(ops.cmp_imm & 0xFFFF)};
    less = a < b;
    greater = a > b;
  }
  else
  {
    const u32 a = ppc_state.gpr[ops.cmp_ra];
    const u32 b = ops.cmp_imm & 0xFFFFu;
    less = a < b;
    greater = a > b;
  }
  CI_WriteCompare(ppc_state, ops.crfd_bo & 7u, less, greater);
  bool bit;
  if constexpr (cr_bit == 0)
    bit = less;
  else if constexpr (cr_bit == 1)
    bit = greater;
  else
    bit = !less && !greater;
  const bool taken = static_cast<u8>(bit) == ((ops.crfd_bo >> 3) & 1u);
  CI_FOLLOW_COND_STATIC(ops, taken);
}

[[gnu::cold]] s32 CachedInterpreter::MemCmpBranchLinkDisasm(std::ostream& stream, const void* payload)
{
  const auto& ops = *static_cast<const MemCmpBranchLinkOperands*>(payload);
  fmt::println(stream,
               "MemCmpBranchLink(r{}=mem[{:#x}+r{}]; cmp r{},{:#x}; taken={:#010x}, fall={:#010x})",
               ops.mem_rd, static_cast<s16>(ops.mem_inst & 0xFFFFu), ops.mem_ra, ops.cmp_ra,
               ops.cmp_imm, ops.taken_pc, ops.fallthrough_pc);
  return sizeof(AnyCallback) + sizeof(ops);
}

[[gnu::cold]] CachedInterpreter::AnyCallback
CachedInterpreter::GetMemCmpBranchLinkCallback(int kind, bool is_unsigned, u32 cr_bit)
{
#define CI_MCBL_BITS(K)                                                                            \
  switch (cr_bit & 3)                                                                              \
  {                                                                                                \
  case 0:                                                                                          \
    return is_unsigned ? AnyCallback{MemCmpBranchLink<K, true, 0>} :                               \
                         AnyCallback{MemCmpBranchLink<K, false, 0>};                               \
  case 1:                                                                                          \
    return is_unsigned ? AnyCallback{MemCmpBranchLink<K, true, 1>} :                               \
                         AnyCallback{MemCmpBranchLink<K, false, 1>};                               \
  case 2:                                                                                          \
    return is_unsigned ? AnyCallback{MemCmpBranchLink<K, true, 2>} :                               \
                         AnyCallback{MemCmpBranchLink<K, false, 2>};                               \
  default:                                                                                         \
    return nullptr;                                                                                \
  }
  switch (kind)
  {
  case 0: CI_MCBL_BITS(0)
  case 1: CI_MCBL_BITS(1)
  case 2: CI_MCBL_BITS(2)
  default: return nullptr;
  }
#undef CI_MCBL_BITS
}

[[gnu::cold]] std::vector<CachedInterpreter::AnyCallback> CachedInterpreter::GetMemCmpBranchLinkCallbacks()
{
  return {
      AnyCallback{MemCmpBranchLink<0, false, 0>}, AnyCallback{MemCmpBranchLink<0, false, 1>},
      AnyCallback{MemCmpBranchLink<0, false, 2>}, AnyCallback{MemCmpBranchLink<0, true, 0>},
      AnyCallback{MemCmpBranchLink<0, true, 1>},  AnyCallback{MemCmpBranchLink<0, true, 2>},
      AnyCallback{MemCmpBranchLink<1, false, 0>}, AnyCallback{MemCmpBranchLink<1, false, 1>},
      AnyCallback{MemCmpBranchLink<1, false, 2>}, AnyCallback{MemCmpBranchLink<1, true, 0>},
      AnyCallback{MemCmpBranchLink<1, true, 1>},  AnyCallback{MemCmpBranchLink<1, true, 2>},
      AnyCallback{MemCmpBranchLink<2, false, 0>}, AnyCallback{MemCmpBranchLink<2, false, 1>},
      AnyCallback{MemCmpBranchLink<2, false, 2>}, AnyCallback{MemCmpBranchLink<2, true, 0>},
      AnyCallback{MemCmpBranchLink<2, true, 1>},  AnyCallback{MemCmpBranchLink<2, true, 2>},
  };
}

// Runs a packed run outside the tape (the fusion validate harness): the same handlers, unchained, one
// after the other. Their return value (a tape distance) is meaningless here and ignored.
void CachedInterpreter::RunMicroOps(PowerPC::PowerPCState& ppc_state,
                                    const ExecuteMicroOpsOperands& operands)
{
  struct StackRecord
  {
    MicroOpPayload payload;
    AnyCallback next;
  };
  static_assert(sizeof(StackRecord) == sizeof(MicroOpPayload) + sizeof(AnyCallback));
  const u8* const saved_chain_base = s_chain_base;
  for (u32 i = 0; i < operands.count; ++i)
  {
    const MicroOp& op = operands.ops[i];
    const StackRecord rec = {{op.rd, op.ra, op.rb, op.rc, op.imm}, AnyCallback{ChainBreak}};
    s_chain_base = reinterpret_cast<const u8*>(&rec);
    MicroOpHandlers::table[static_cast<size_t>(op.op)](
        ppc_state, &rec.payload, s_logical_pages, s_dbat_table ? s_dbat_table->data() : nullptr);
  }
  s_chain_base = saved_chain_base;
}

// iCube: paired-single sequence fusion (MAIN_CIR_MICROOP_FUSION extension). Invokes the same
// Interpreter:: handlers the generic path would, in program order, with one callback overhead.
template <bool write_pc>
s32 CachedInterpreter::ExecuteFusedPsqSeq(PowerPC::PowerPCState& ppc_state,
                                          const ExecuteFusedPsqSeqOperands& operands)
{
  if constexpr (write_pc)
  {
    ppc_state.pc = operands.current_pc;
    ppc_state.npc = operands.current_pc + 4;
  }

  // Every instruction of the run executes, unconditionally. These runs are only emitted in DoJit's
  // memcheck-off / fp-exceptions-off branch, where the unfused form of each instruction is a plain
  // Interpret record that checks nothing, so none of them can raise a DSI or program exception that
  // would have to stop the run. This loop used to `break` on `ppc_state.Exceptions != 0`, which is
  // also true while a decrementer or external interrupt is merely PENDING (raised asynchronously,
  // and left set until the next block boundary or until the guest re-enables MSR.EE). A run that
  // started in that window executed its first instruction and silently skipped the ps_mul / ps_madd
  // behind it: a matrix-vector product with terms missing. That was the single-frame background
  // dropouts in New Super Mario Bros. Wii and Paper Mario TTYD, and Kirby Air Ride's
  // `vlAbs(&param->up)>Epsilon` camera assertion.
  for (u32 k = 0; k < operands.count; ++k)
  {
    const UGeckoInstruction inst = operands.inst[k];
    const auto func = Interpreter::GetInterpreterOp(inst);
    func(operands.interpreter, inst);
  }

  return sizeof(AnyCallback) + sizeof(operands);
}

// iCube: gather-pipe copy fusion (MAIN_CIR_GP_COPY_FUSION). See the payload contract in the header.
//
// Correctness, in the order the guards are written:
//   * The store address is classified ONCE, by the same CI_IsGatherPipeWrite the unfused store uses,
//     which is MMU::WriteToHardware's own test (BAT-translate under MSR.DR — an emit-time constant
//     for this path — then the masked physical compare). rb is not written by the run, so the store
//     EA is the same for all `count` stores: one classification is all of them.
//   * The whole load span [load_min, load_max] must resolve inside ONE mapped BAT page. ra is not
//     written by the run either, so every load in the run is inside that page.
//   * Once both hold, no instruction in the run can fault: a gather-pipe store never raises a DSI
//     (it does not reach the MMIO/unmapped path at all) and every load is inside a mapped page. That
//     is what makes it safe to run the whole record without a per-instruction exception check —
//     exactly the property the guards are there to establish. If either guard fails, NOTHING has
//     happened yet and the pairs run one at a time through the unchanged micro-op handlers, so a
//     faulting store faults at its own instruction with the same state as unfused.
//   * The pipe's side effects are NOT batched: CI_GatherPipeCopyBytes appends one byte at a time and
//     runs the burst check at the identical store boundaries (see its comment).
template <bool write_pc>
s32 CachedInterpreter::ExecuteFusedGpCopy(PowerPC::PowerPCState& ppc_state,
                                          const ExecuteFusedGpCopyOperands& operands,
                                          const void* const* ci_pages, const u32* ci_dbat)
{
  static_assert(sizeof(ExecuteFusedGpCopyOperands) % alignof(AnyCallback) == 0,
                "a record payload must keep the tape callback-aligned");
  static_assert(std::is_trivially_copyable_v<ExecuteFusedGpCopyOperands>);
  if constexpr (write_pc)
  {
    ppc_state.pc = operands.current_pc;
    ppc_state.npc = operands.current_pc + 4;
  }

  const u32 store_ea = ppc_state.gpr[operands.rb] + static_cast<u32>(s32{operands.store_off});
  const u32 load_base = ppc_state.gpr[operands.ra];
  const u8 kind = operands.kind;
  const bool psq_single = (operands.psq_wi >> 3) != 0;
  const u32 elem_size = (kind == 0) ? 1u :
                        (kind == 1 || kind == 2) ? 4u :
                        (kind == 3) ? 8u :
                                      (psq_single ? 4u : 8u);
  const u32 align_mask = (kind == 0) ? 0u : 3u;
  const u32 span_first = load_base + static_cast<u32>(s32{operands.load_min});
  const u32 span_last = load_base + static_cast<u32>(s32{operands.load_max}) + (elem_size - 1u);
  const u8* const page = CI_PagePtr(ci_pages, span_first);
  bool psq_ok = true;
  if (kind == 4)
  {
    const UGQR gqr(ppc_state.spr[SPR_GQR0 + (operands.psq_wi & 7u)]);
    psq_ok = HID2(ppc_state).LSQE != 0 && gqr.ld_type == QUANTIZE_FLOAT &&
             gqr.st_type == QUANTIZE_FLOAT;
  }
  if (page == nullptr || span_last < span_first ||
      (span_first >> PowerPC::BAT_INDEX_SHIFT) != (span_last >> PowerPC::BAT_INDEX_SHIFT) ||
      ((load_base | store_ea) & align_mask) != 0 ||
      ((store_ea & 0xFFFu) + elem_size) > 0x1000u || (kind != 0 && ppc_state.msr.LE) ||
      !psq_ok || !CI_IsGatherPipeWrite(ci_dbat, store_ea)) [[unlikely]]
  {
    s_gp_fuse_fallbacks.fetch_add(1, std::memory_order_relaxed);
    if (s_cir_profile) [[unlikely]]
      ++s_gp_fused_fallbacks;
    for (u32 k = 0; k < operands.count; ++k)
    {
      u32 l_word = 0;
      u32 s_word = 0;
      switch (kind)
      {
      case 0:
        l_word = CI_MakeDForm(34, operands.dest[k], operands.ra, operands.load_off[k]);
        s_word = CI_MakeDForm(38, operands.dest[k], operands.rb, operands.store_off);
        break;
      case 1:
        l_word = CI_MakeDForm(32, operands.dest[k], operands.ra, operands.load_off[k]);
        s_word = CI_MakeDForm(36, operands.dest[k], operands.rb, operands.store_off);
        break;
      case 2:
        l_word = CI_MakeDForm(48, operands.dest[k], operands.ra, operands.load_off[k]);
        s_word = CI_MakeDForm(52, operands.dest[k], operands.rb, operands.store_off);
        break;
      case 3:
        l_word = CI_MakeDForm(50, operands.dest[k], operands.ra, operands.load_off[k]);
        s_word = CI_MakeDForm(54, operands.dest[k], operands.rb, operands.store_off);
        break;
      default:
      {
        const u32 w = (operands.psq_wi >> 3) & 1u;
        const u32 i_gqr = operands.psq_wi & 7u;
        l_word = CI_MakePsqDForm(56, operands.dest[k], operands.ra, w, i_gqr, operands.load_off[k]);
        s_word = CI_MakePsqDForm(60, operands.dest[k], operands.rb, w, i_gqr, operands.store_off);
        break;
      }
      }
      const UGeckoInstruction l_inst{l_word};
      Interpreter::GetInterpreterOp(l_inst)(*s_interpreter, l_inst);
      const UGeckoInstruction s_inst{s_word};
      Interpreter::GetInterpreterOp(s_inst)(*s_interpreter, s_inst);
    }
    return sizeof(AnyCallback) + sizeof(operands);
  }

  s_gp_fuse_hits.fetch_add(1, std::memory_order_relaxed);
  s_gp_fuse_pairs.fetch_add(operands.count, std::memory_order_relaxed);
  if (s_cir_profile) [[unlikely]]
  {
    ++s_gp_fused_runs;
    s_gp_fused_pairs += operands.count;
  }
  if (kind == 0)
  {
    CI_GatherPipeCopyBytes(ppc_state, page, load_base, operands.load_off, operands.dest,
                           operands.count, [] { s_gpfifo->FastCheckGatherPipe(); });
  }
  else
  {
    u8* gp = ppc_state.gather_pipe_ptr;
    auto flush_if_full = [&]() {
      if (static_cast<std::size_t>(gp - ppc_state.gather_pipe_base_ptr) >=
          GPFifo::GATHER_PIPE_SIZE) [[unlikely]]
      {
        ppc_state.gather_pipe_ptr = gp;
        s_gpfifo->FastCheckGatherPipe();
        gp = ppc_state.gather_pipe_ptr;
      }
    };
    if (kind == 1)
    {
      for (u32 k = 0; k < operands.count; ++k)
      {
        const u32 ea = load_base + static_cast<u32>(s32{operands.load_off[k]});
        const u32 raw = CI_ReadHost<u32>(page + (ea & CI_PAGE_OFFSET_MASK));
        ppc_state.gpr[operands.dest[k]] = Common::swap32(raw);
        std::memcpy(gp, &raw, sizeof(u32));
        gp += sizeof(u32);
        flush_if_full();
      }
    }
    else if (kind == 2)
    {
      for (u32 k = 0; k < operands.count; ++k)
      {
        const u32 ea = load_base + static_cast<u32>(s32{operands.load_off[k]});
        const u32 raw = CI_ReadHost<u32>(page + (ea & CI_PAGE_OFFSET_MASK));
        const u64 widened = CI_FastConvertToDouble(Common::swap32(raw));
        ppc_state.ps[operands.dest[k]].Fill(widened);
        const u32 out_be = Common::swap32(ConvertToSingle(widened));
        std::memcpy(gp, &out_be, sizeof(u32));
        gp += sizeof(u32);
        flush_if_full();
      }
    }
    else if (kind == 3)
    {
      for (u32 k = 0; k < operands.count; ++k)
      {
        const u32 ea = load_base + static_cast<u32>(s32{operands.load_off[k]});
        const u64 raw = CI_ReadHost<u64>(page + (ea & CI_PAGE_OFFSET_MASK));
        ppc_state.ps[operands.dest[k]].SetPS0(Common::swap64(raw));
        std::memcpy(gp, &raw, sizeof(u64));
        gp += sizeof(u64);
        flush_if_full();
      }
    }
    else  // kind == 4: psq_l / psq_st FLOAT
    {
      for (u32 k = 0; k < operands.count; ++k)
      {
        const u32 ea = load_base + static_cast<u32>(s32{operands.load_off[k]});
        const u8* const src = page + (ea & CI_PAGE_OFFSET_MASK);
        const u64 ps0 = CI_FastConvertToDouble(Common::swap32(CI_ReadHost<u32>(src)));
        const u64 ps1 =
            psq_single ? std::bit_cast<u64>(1.0) :
                         CI_FastConvertToDouble(Common::swap32(CI_ReadHost<u32>(src + sizeof(u32))));
        ppc_state.ps[operands.dest[k]].SetBoth(ps0, ps1);
        const u32 w0 = Common::swap32(ConvertToSingleFTZ(ps0));
        std::memcpy(gp, &w0, sizeof(u32));
        gp += sizeof(u32);
        if (!psq_single)
        {
          const u32 w1 = Common::swap32(ConvertToSingleFTZ(ps1));
          std::memcpy(gp, &w1, sizeof(u32));
          gp += sizeof(u32);
        }
        flush_if_full();
      }
    }
    ppc_state.gather_pipe_ptr = gp;
  }
  return sizeof(AnyCallback) + sizeof(operands);
}

// iCube WIN#2 validate (MAIN_CIR_MICROOP_FUSION_VALIDATE). Direct analogue of InterpretSpecialized's
// double-run ALU validate (see ~line 680): the reference here is the REAL generic Interpreter:: handlers
// for the ORIGINAL consumed instructions — NOT the MicroOps — so it catches the case where the fused
// handler's hand-rolled CR0/XER/GPR math diverges from the true interpreter (the Luigi's-Mansion class).
// All packed ops are pure-register (is_simple_mop excludes FL_LOADSTORE/FL_USE_FPU), so double-running
// is side-effect-safe. Run order mirrors specialized: snapshot -> generic reference on live -> capture
// -> restore -> fused dispatch (the SHIPPING path, committed last) -> capture -> assert-compare.
template <bool write_pc>
[[gnu::cold, gnu::noinline]] s32 CachedInterpreter::ExecuteMicroOpsValidate(PowerPC::PowerPCState& ppc_state,
                                               const ExecuteMicroOpsValidateOperands& operands)
{
  const s32 validate_distance = sizeof(AnyCallback) + sizeof(operands);

  // Snapshot the full validated state set (same set the specialized ALU validate uses).
  std::array<u32, 32> saved_gpr;
  std::array<u64, 8> saved_cr;
  std::copy(std::begin(ppc_state.gpr), std::end(ppc_state.gpr), saved_gpr.begin());
  std::copy(std::begin(ppc_state.cr.fields), std::end(ppc_state.cr.fields), saved_cr.begin());
  const u8 saved_xer_ca = ppc_state.xer_ca;
  const u8 saved_xer_so_ov = ppc_state.xer_so_ov;
  const u32 saved_pc = ppc_state.pc;
  const u32 saved_npc = ppc_state.npc;
  const u32 saved_exceptions = ppc_state.Exceptions;

  // GENERIC REFERENCE RUN on the live state: the actual Interpreter:: handlers for the original
  // consumed instructions, in program order. write_pc mirrors Interpret<write_pc> (pc/npc set ONCE at
  // the block-start contract, exactly as the fused CI_SetPCForMicroOps does — not per sub-op).
  if constexpr (write_pc)
  {
    ppc_state.pc = operands.current_pc;
    ppc_state.npc = operands.current_pc + 4;
  }
  for (u32 k = 0; k < operands.generic_count; ++k)
    operands.generic_func[k](*operands.interpreter, operands.generic_inst[k]);

  std::array<u32, 32> generic_gpr;
  std::array<u64, 8> generic_cr;
  std::copy(std::begin(ppc_state.gpr), std::end(ppc_state.gpr), generic_gpr.begin());
  std::copy(std::begin(ppc_state.cr.fields), std::end(ppc_state.cr.fields), generic_cr.begin());
  const u8 generic_xer_ca = ppc_state.xer_ca;
  const u8 generic_xer_so_ov = ppc_state.xer_so_ov;
  const u32 generic_pc = ppc_state.pc;
  const u32 generic_npc = ppc_state.npc;
  const u32 generic_exceptions = ppc_state.Exceptions;

  // Restore the pre-run state (including Exceptions) so the fused run starts from identical inputs.
  std::copy(saved_gpr.begin(), saved_gpr.end(), std::begin(ppc_state.gpr));
  std::copy(saved_cr.begin(), saved_cr.end(), std::begin(ppc_state.cr.fields));
  ppc_state.xer_ca = saved_xer_ca;
  ppc_state.xer_so_ov = saved_xer_so_ov;
  ppc_state.pc = saved_pc;
  ppc_state.npc = saved_npc;
  ppc_state.Exceptions = saved_exceptions;

  // FUSED RUN — the SHIPPING path, run LAST so its result is what stays committed (exactly as the
  // specialized validate leaves the specialized result committed). Reuse the real ExecuteMicroOps by
  // forwarding the fused half of the payload, so the dispatch under test is byte-identical to ship.
  ExecuteMicroOpsOperands fused{};
  fused.count = operands.count;
  fused.current_pc = operands.current_pc;
  std::copy(std::begin(operands.ops), std::begin(operands.ops) + operands.count, std::begin(fused.ops));
  CI_SetPCForMicroOps<write_pc>(ppc_state, fused.current_pc);
  RunMicroOps(ppc_state, fused);

  std::array<u32, 32> fused_gpr;
  std::array<u64, 8> fused_cr;
  std::copy(std::begin(ppc_state.gpr), std::end(ppc_state.gpr), fused_gpr.begin());
  std::copy(std::begin(ppc_state.cr.fields), std::end(ppc_state.cr.fields), fused_cr.begin());

  ASSERT_MSG(DYNA_REC, fused_gpr == generic_gpr,
             "CIR micro-op fusion GPR mismatch at pc {:#x} (count={}, generic_count={})",
             operands.current_pc, operands.count, operands.generic_count);
  // iCube: compare CR field-by-field, EXCLUDING any fields the packer dead-flag-eliminated
  // (MAIN_CIR_DEAD_FLAG_ELIM). Those fields are computed by the generic reference (original Rc-set
  // instructions) but deliberately skipped by the fused run, and PPCAnalyst proved them dead — so a
  // difference there is expected. elim_cr_mask is zero when dead-flag-elim is off, making this the
  // identical all-8-field compare as before. A divergence in any NON-eliminated (live) field still fires.
  const u8 elim_cr_mask = static_cast<u8>(operands.elim_cr_mask);
  for (u32 k = 0; k < 8; ++k)
  {
    if ((elim_cr_mask >> k) & 1u)
      continue;
    ASSERT_MSG(DYNA_REC, fused_cr[k] == generic_cr[k],
               "CIR micro-op fusion CR{} mismatch at pc {:#x} (fused={:#x} vs generic={:#x}, "
               "elim_mask={:#04x})",
               k, operands.current_pc, fused_cr[k], generic_cr[k], elim_cr_mask);
  }
  ASSERT_MSG(DYNA_REC,
             ppc_state.xer_ca == generic_xer_ca && ppc_state.xer_so_ov == generic_xer_so_ov,
             "CIR micro-op fusion XER mismatch at pc {:#x}", operands.current_pc);
  ASSERT_MSG(DYNA_REC, ppc_state.pc == generic_pc && ppc_state.npc == generic_npc,
             "CIR micro-op fusion PC/NPC mismatch at pc {:#x}", operands.current_pc);
  ASSERT_MSG(DYNA_REC, ppc_state.Exceptions == generic_exceptions,
             "CIR micro-op fusion Exceptions mismatch at pc {:#x} ({:#x} vs generic {:#x})",
             operands.current_pc, ppc_state.Exceptions, generic_exceptions);

  return validate_distance;
}

template <bool write_pc>
[[gnu::cold]] s32 CachedInterpreter::ExecuteMicroOpsValidate(std::ostream& stream,
                                               const ExecuteMicroOpsValidateOperands& operands)
{
  fmt::print(stream, "MicroOpsValidate (count={}, generic_count={}) at PC={:#010x}\n", operands.count,
             operands.generic_count, operands.current_pc);
  return sizeof(AnyCallback) + sizeof(operands);
}

// iCube: dead CR-flag elimination validate (MAIN_CIR_DEAD_FLAG_ELIM_VALIDATE). Direct analogue of the
// micro-op fusion / specialized-ops double-run, specialized to the single-op flag-skip transform. The
// transform only ever clears the Rc bit on an op whose ENTIRE crOut PPCAnalyst proved discardable; this
// harness double-runs the op (reference Rc-set CR vs eliminated Rc-cleared) and asserts every CR field
// OUTSIDE that crOut mask — i.e. every LIVE field read by the block continuation — is byte-identical.
// Run order mirrors the other validates: snapshot -> reference on live -> capture -> restore -> eliminated
// (the SHIPPING path, committed last) -> capture -> assert. GPR/XER/pc/npc/Exceptions are identical by
// construction (Rc 0/1 select the same opcode-keyed handler and the same GPR/XER math), so the diff is
// scoped to CR — the only field the transform touches. write_pc mirrors Interpret<write_pc>.
template <bool write_pc>
[[gnu::cold, gnu::noinline]] s32 CachedInterpreter::InterpretDeadFlagValidate(PowerPC::PowerPCState& ppc_state,
                                                 const InterpretDeadFlagValidateOperands& operands)
{
  const s32 validate_distance = sizeof(AnyCallback) + sizeof(operands);

  if constexpr (write_pc)
  {
    ppc_state.pc = operands.current_pc;
    ppc_state.npc = operands.current_pc + 4;
  }

  // Snapshot the CR (the only field the transform can perturb) plus the bookkeeping the reference run
  // mutates, so the eliminated run starts from byte-identical inputs.
  std::array<u64, 8> saved_cr;
  std::copy(std::begin(ppc_state.cr.fields), std::end(ppc_state.cr.fields), saved_cr.begin());
  std::array<u32, 32> saved_gpr;
  std::copy(std::begin(ppc_state.gpr), std::end(ppc_state.gpr), saved_gpr.begin());
  const u8 saved_xer_ca = ppc_state.xer_ca;
  const u8 saved_xer_so_ov = ppc_state.xer_so_ov;
  const u32 saved_pc = ppc_state.pc;
  const u32 saved_npc = ppc_state.npc;
  const u32 saved_exceptions = ppc_state.Exceptions;

  // REFERENCE RUN: the ORIGINAL (Rc-set) instruction, so the genuine CR result is computed.
  operands.func(operands.interpreter, operands.ref_inst);
  std::array<u64, 8> ref_cr;
  std::copy(std::begin(ppc_state.cr.fields), std::end(ppc_state.cr.fields), ref_cr.begin());

  // Restore to the pre-run state so the eliminated run sees identical inputs.
  std::copy(saved_cr.begin(), saved_cr.end(), std::begin(ppc_state.cr.fields));
  std::copy(saved_gpr.begin(), saved_gpr.end(), std::begin(ppc_state.gpr));
  ppc_state.xer_ca = saved_xer_ca;
  ppc_state.xer_so_ov = saved_xer_so_ov;
  ppc_state.pc = saved_pc;
  ppc_state.npc = saved_npc;
  ppc_state.Exceptions = saved_exceptions;

  // ELIMINATED RUN — the SHIPPING path, run LAST so its result stays committed. operands.inst already has
  // the Rc bit cleared, so the dead CR field(s) are NOT computed.
  operands.func(operands.interpreter, operands.inst);

  // Assert every CR field OUTSIDE the eliminated mask (the live/continuation-read fields) matches the
  // reference. The masked fields are exactly op.crOut, all proven discardable, so a divergence there is
  // expected and ignored; a divergence ANYWHERE else means a live flag was wrongly eliminated.
  const u8 elim_mask = operands.elim_cr_mask;
  for (u32 k = 0; k < 8; ++k)
  {
    if ((elim_mask >> k) & 1u)
      continue;  // this field was eliminated on purpose (proven dead) — allowed to differ
    ASSERT_MSG(DYNA_REC, ppc_state.cr.fields[k] == ref_cr[k],
               "CIR dead-flag-elim LIVE CR{} divergence at pc {:#010x} (elim={:#x} vs ref={:#x}, "
               "elim_mask={:#04x})",
               k, operands.current_pc, ppc_state.cr.fields[k], ref_cr[k], elim_mask);
  }

  return validate_distance;
}

template <bool write_pc>
[[gnu::cold]] s32 CachedInterpreter::InterpretDeadFlagValidate(std::ostream& stream,
                                                 const InterpretDeadFlagValidateOperands& operands)
{
  fmt::print(stream, "InterpretDeadFlagValidate(elim_mask={:#04x}) at PC={:#010x}\n",
             operands.elim_cr_mask, operands.current_pc);
  return sizeof(AnyCallback) + sizeof(operands);
}

// iCube: RAII guard for the dead-FPRF elimination hint. Sets PowerPC::SetDeadFPRFElimHint(true) on entry
// and unconditionally restores it to false on scope exit, so even if the handler throws/early-returns
// through a CheckExceptions path the hint can never be stranded true into the next op. Single CPU thread,
// so no re-entrancy; this is cheap insurance against a stuck-true corrupting every subsequent FP op.
namespace
{
struct DeadFPRFHintGuard
{
  DeadFPRFHintGuard() { PowerPC::SetDeadFPRFElimHint(true); }
  ~DeadFPRFHintGuard() { PowerPC::SetDeadFPRFElimHint(false); }
  DeadFPRFHintGuard(const DeadFPRFHintGuard&) = delete;
  DeadFPRFHintGuard& operator=(const DeadFPRFHintGuard&) = delete;
};
}  // namespace

// iCube: dead-FPRF elimination (MAIN_CIR_DEAD_FPRF_ELIM). Identical to Interpret<write_pc> except the
// handler runs inside the DeadFPRFHintGuard window, so UpdateFPRFSingle/Double early-return and the dead
// FPRF classify is skipped. func is the SAME opcode-keyed handler the generic path would call; the only
// difference is the FPRF write is suppressed. Numeric result / rounding / exceptions / all other FPSCR
// bits are untouched (the helpers do nothing but write FPRF). Off-path never emits this callback.
template <bool write_pc>
s32 CachedInterpreter::InterpretFPRFElim(PowerPC::PowerPCState& ppc_state,
                                         const InterpretOperands& operands)
{
  if constexpr (write_pc)
  {
    ppc_state.pc = operands.current_pc;
    ppc_state.npc = operands.current_pc + 4;
  }
  {
    const DeadFPRFHintGuard guard;
    operands.func(operands.interpreter, operands.inst);
  }
  return sizeof(AnyCallback) + sizeof(operands);
}

// iCube: direct, chain-capable form of InterpretFPRFElim. The old record was written with a plain
// Write, so with dead-FPRF elimination on EVERY qualifying FP op ended the chain and went back through
// the executor, and it called the handler through a pointer.
template <void (*Handler)(Interpreter&, UGeckoInstruction)>
[[gnu::cold]] s32 CachedInterpreter::InterpretDirectNoFPRF(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  const auto& operands = *static_cast<const CompactInstOperands*>(payload);
  {
    const DeadFPRFHintGuard guard;
    Handler(*s_interpreter, operands.inst);
  }
  CI_CHAIN_EXIT(payload, sizeof(CompactInstOperands));
}

s32 CachedInterpreter::InterpretFPRFElimChained(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
{
  static_assert(sizeof(InterpretOperands) % alignof(AnyCallback) == 0);
  const auto& operands = *static_cast<const InterpretOperands*>(payload);
  {
    const DeadFPRFHintGuard guard;
    operands.func(operands.interpreter, operands.inst);
  }
  CI_CHAIN_EXIT(payload, sizeof(InterpretOperands));
}

[[gnu::cold]] s32 CachedInterpreter::InterpretFPRFElimChainedDisasm(std::ostream& stream, const void* payload)
{
  const auto& operands = *static_cast<const InterpretOperands*>(payload);
  fmt::print(stream, "InterpretFPRFElimChained at PC={:#010x}\n", operands.current_pc);
  return sizeof(AnyCallback) + sizeof(InterpretOperands);
}

namespace
{
inline double CI_FastFma(double a, double b, double c)
{
#if defined(__clang__) || defined(__GNUC__)
  return __builtin_fma(a, b, c);
#else
  return std::fma(a, b, c);
#endif
}

inline double CI_FastFabs(double x)
{
#if defined(__clang__) || defined(__GNUC__)
  return __builtin_fabs(x);
#else
  return std::fabs(x);
#endif
}

inline u32 CI_ScalarBitsZeroOrAtLeast(u64 bits, u64 lo)
{
  const u64 mag = bits & (Common::DOUBLE_EXP | Common::DOUBLE_FRAC);
  return u32{mag == 0} | u32{(mag - lo) < (Common::DOUBLE_EXP - lo)};
}

inline u32 CI_ScalarBitsStrictNormalOk(u64 bits)
{
  const u64 mag = bits & (Common::DOUBLE_EXP | Common::DOUBLE_FRAC);
  return u32{(mag - 0x0010000000000000ULL) < (Common::DOUBLE_EXP - 0x0010000000000000ULL)};
}

inline double CI_Force25BitNormalBits(u64 bits)
{
  return std::bit_cast<double>((bits & 0xFFFFFFFFF8000000ULL) + (bits & 0x0000000008000000ULL));
}

inline bool CI_ScalarSingleResultOk(double d)
{
  return CI_ScalarBitsZeroOrAtLeast(std::bit_cast<u64>(d), 0x3810000000000000ULL) != 0;
}

#if defined(_M_ARM_64) || defined(__aarch64__)
inline float64x2_t CI_VecForce25(float64x2_t v)
{
  const uint64x2_t bits = vreinterpretq_u64_f64(v);
  return vreinterpretq_f64_u64(vaddq_u64(vandq_u64(bits, vdupq_n_u64(0xFFFFFFFFF8000000ULL)),
                                         vandq_u64(bits, vdupq_n_u64(0x0000000008000000ULL))));
}

inline float64x2_t CI_LoadPSVec(const PowerPC::PairedSingle& p)
{
  return vreinterpretq_f64_u64(vld1q_u64(&p.ps0));
}

inline void CI_StorePSVec(PowerPC::PairedSingle& dst, float32x2_t s)
{
  vst1q_u64(&dst.ps0, vreinterpretq_u64_f64(vcvt_f64_f32(s)));
}
#endif
}  // namespace

// RewindBox CIR+: 16-byte direct-threaded leaf fast handlers replacing InterpretDirect and
// InterpretDirectNoFPRF for the hottest scalar FP (22.4% of MKW race) and NEON PS (11.3% race /
// 61.8% THP) ops. Zero switch loop, zero stack frame on fast path, zero g_dead_fprf_elim_hint
// memory traffic, exact bit-identical tail-call fallback on NaN/subnormal/non-RNE/Rc/even-tie.
struct CachedInterpreter::FastFpHandlers
{
  template <void (*Handler)(Interpreter&, UGeckoInstruction), bool no_fprf>
  [[gnu::cold, gnu::noinline]] static s32 Cold(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const auto& operands = *static_cast<const CompactInstOperands*>(payload);
    if constexpr (no_fprf)
    {
      const DeadFPRFHintGuard guard;
      Handler(*s_interpreter, operands.inst);
    }
    else
    {
      Handler(*s_interpreter, operands.inst);
    }
    CI_CHAIN_EXIT(payload, sizeof(CompactInstOperands));
  }

  // --- Pure moves / signs / selects / shuffles (never touch FPSCR; Rc==0 guaranteed at emit) ---
  template <int kind, void (*Handler)(Interpreter&, UGeckoInstruction)>
  static s32 ScalarMove(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const UGeckoInstruction inst = static_cast<const CompactInstOperands*>(payload)->inst;
    const u64 b = ppc_state.ps[inst.FB].PS0AsU64();
    if constexpr (kind == 0)  // fmr
      ppc_state.ps[inst.FD].SetPS0(b);
    else if constexpr (kind == 1)  // fneg
      ppc_state.ps[inst.FD].SetPS0(b ^ (UINT64_C(1) << 63));
    else if constexpr (kind == 2)  // fabs
      ppc_state.ps[inst.FD].SetPS0(b & ~(UINT64_C(1) << 63));
    else  // fnabs
      ppc_state.ps[inst.FD].SetPS0(b | (UINT64_C(1) << 63));
    CI_CHAIN_EXIT(payload, sizeof(CompactInstOperands));
  }

    static s32 Fsel(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const UGeckoInstruction inst = static_cast<const CompactInstOperands*>(payload)->inst;
    const double a0 = ppc_state.ps[inst.FA].PS0AsDouble();
    ppc_state.ps[inst.FD].SetPS0((a0 >= -0.0) ? ppc_state.ps[inst.FC].PS0AsU64() :
                                                ppc_state.ps[inst.FB].PS0AsU64());
    CI_CHAIN_EXIT(payload, sizeof(CompactInstOperands));
  }

  template <int kind, void (*Handler)(Interpreter&, UGeckoInstruction)>
  static s32 PsMove(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const UGeckoInstruction inst = static_cast<const CompactInstOperands*>(payload)->inst;
    const auto b = ppc_state.ps[inst.FB];
    if constexpr (kind == 0)  // ps_mr
      ppc_state.ps[inst.FD] = b;
    else if constexpr (kind == 1)  // ps_neg
      ppc_state.ps[inst.FD].SetBoth(b.PS0AsU64() ^ (UINT64_C(1) << 63),
                                    b.PS1AsU64() ^ (UINT64_C(1) << 63));
    else if constexpr (kind == 2)  // ps_abs
      ppc_state.ps[inst.FD].SetBoth(b.PS0AsU64() & ~(UINT64_C(1) << 63),
                                    b.PS1AsU64() & ~(UINT64_C(1) << 63));
    else  // ps_nabs
      ppc_state.ps[inst.FD].SetBoth(b.PS0AsU64() | (UINT64_C(1) << 63),
                                    b.PS1AsU64() | (UINT64_C(1) << 63));
    CI_CHAIN_EXIT(payload, sizeof(CompactInstOperands));
  }

    static s32 PsSel(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const UGeckoInstruction inst = static_cast<const CompactInstOperands*>(payload)->inst;
    const auto a = ppc_state.ps[inst.FA];
    const auto b = ppc_state.ps[inst.FB];
    const auto c = ppc_state.ps[inst.FC];
    ppc_state.ps[inst.FD].SetBoth(a.PS0AsDouble() >= -0.0 ? c.PS0AsU64() : b.PS0AsU64(),
                                  a.PS1AsDouble() >= -0.0 ? c.PS1AsU64() : b.PS1AsU64());
    CI_CHAIN_EXIT(payload, sizeof(CompactInstOperands));
  }

  template <int a_lane, int b_lane, void (*Handler)(Interpreter&, UGeckoInstruction)>
  static s32 PsMerge(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const UGeckoInstruction inst = static_cast<const CompactInstOperands*>(payload)->inst;
    const u64 lo =
        (a_lane == 0) ? ppc_state.ps[inst.FA].PS0AsU64() : ppc_state.ps[inst.FA].PS1AsU64();
    const u64 hi =
        (b_lane == 0) ? ppc_state.ps[inst.FB].PS0AsU64() : ppc_state.ps[inst.FB].PS1AsU64();
    ppc_state.ps[inst.FD].SetBoth(lo, hi);
    CI_CHAIN_EXIT(payload, sizeof(CompactInstOperands));
  }

  // --- Floating-point compares (ordered/unordered, lane 0 or lane 1) ---
  template <int lane, void (*Handler)(Interpreter&, UGeckoInstruction)>
  static s32 FpCmp(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const UGeckoInstruction inst = static_cast<const CompactInstOperands*>(payload)->inst;
    const double fa =
        (lane == 0) ? ppc_state.ps[inst.FA].PS0AsDouble() : ppc_state.ps[inst.FA].PS1AsDouble();
    const double fb =
        (lane == 0) ? ppc_state.ps[inst.FB].PS0AsDouble() : ppc_state.ps[inst.FB].PS1AsDouble();
    if (std::isnan(fa) || std::isnan(fb)) [[unlikely]]
      CI_MUSTTAIL return Cold<Handler, false>(ppc_state, payload, ci_pages, ci_dbat);
    const bool less = fa < fb;
    const bool greater = fa > fb;
    const u32 cmp = less ? 8u : (greater ? 4u : 2u);
    ppc_state.fpscr.FPRF = (ppc_state.fpscr.FPRF & ~FPCC_MASK) | cmp;
    using CR = PowerPC::ConditionRegister;
    constexpr u64 cr_lt = CR::PPCToInternal(PowerPC::CR_LT);
    constexpr u64 cr_gt = CR::PPCToInternal(PowerPC::CR_GT);
    constexpr u64 cr_eq = CR::PPCToInternal(PowerPC::CR_EQ);
    ppc_state.cr.fields[inst.CRFD] = less ? cr_lt : (greater ? cr_gt : cr_eq);
    CI_CHAIN_EXIT(payload, sizeof(CompactInstOperands));
  }

  // --- frspx / fctiwzx (Rc==0 guaranteed at emit) ---
  static s32 Frsp(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const UGeckoInstruction inst = static_cast<const CompactInstOperands*>(payload)->inst;
    if (ppc_state.fpscr.RN != Common::FPU::ROUND_NEAR) [[unlikely]]
      CI_MUSTTAIL return Cold<&Interpreter::frspx, true>(ppc_state, payload, ci_pages, ci_dbat);
    const double b = ppc_state.ps[inst.FB].PS0AsDouble();
    if (!CI_ScalarSingleResultOk(b)) [[unlikely]]
      CI_MUSTTAIL return Cold<&Interpreter::frspx, true>(ppc_state, payload, ci_pages, ci_dbat);
    const float rounded = static_cast<float>(b);
    const double rd = static_cast<double>(rounded);
    if (rd == b)
    {
      ppc_state.fpscr.ClearFIFR();
    }
    else if (ppc_state.fpscr.XE == 0 && ppc_state.fpscr.FEX == 0 && ppc_state.fpscr.XX != 0)
        [[likely]]
    {
      ppc_state.fpscr.FI = 1;
      ppc_state.fpscr.FR = CI_FastFabs(rd) > CI_FastFabs(b);
    }
    else
    {
      CI_MUSTTAIL return Cold<&Interpreter::frspx, true>(ppc_state, payload, ci_pages, ci_dbat);
    }
    ppc_state.ps[inst.FD].Fill(rounded);
    CI_CHAIN_EXIT(payload, sizeof(CompactInstOperands));
  }

    static s32 Fctiwz(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const UGeckoInstruction inst = static_cast<const CompactInstOperands*>(payload)->inst;
    const double b = ppc_state.ps[inst.FB].PS0AsDouble();
    if (!(b >= -2147483648.0 && b < 2147483648.0)) [[unlikely]]
      CI_MUSTTAIL return Cold<&Interpreter::fctiwzx, false>(ppc_state, payload, ci_pages, ci_dbat);
    const s32 iv = static_cast<s32>(b);
    const double di = static_cast<double>(iv);
    if (di == b)
    {
      ppc_state.fpscr.ClearFIFR();
    }
    else if (ppc_state.fpscr.XE == 0 && ppc_state.fpscr.FEX == 0 && ppc_state.fpscr.XX != 0)
        [[likely]]
    {
      ppc_state.fpscr.FI = 1;
      ppc_state.fpscr.FR = 0;
    }
    else
    {
      CI_MUSTTAIL return Cold<&Interpreter::fctiwzx, false>(ppc_state, payload, ci_pages, ci_dbat);
    }
    u64 result = 0xfff8000000000000ull | static_cast<u32>(iv);
    if (iv == 0 && std::signbit(b))
      result |= 0x100000000ull;
    ppc_state.ps[inst.FD].SetPS0(result);
    CI_CHAIN_EXIT(payload, sizeof(CompactInstOperands));
  }

  // --- Scalar single arithmetic (op: 0=add, 1=sub, 2=mul, 3=div; Rc==0 guaranteed at emit) ---
  // Matches JitArm64 (!m_accurate_nans): no NaN/subnormal/FI/FR traps on add/sub/mul; div keeps
  // strict normal divisor check. Gated by !s_accurate_nans in Pick().
  // When force25==false, DoJit proved inst.FC holds a single-precision double(float) (bits 0..28==0).
  template <int op, void (*Handler)(Interpreter&, UGeckoInstruction), bool force25 = true>
  static s32 ScalarSingleBin(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const UGeckoInstruction inst = static_cast<const CompactInstOperands*>(payload)->inst;
    if (ppc_state.fpscr.RN != Common::FPU::ROUND_NEAR) [[unlikely]]
      CI_MUSTTAIL return Cold<Handler, true>(ppc_state, payload, ci_pages, ci_dbat);
    const double a = ppc_state.ps[inst.FA].PS0AsDouble();
    double vr;
    if constexpr (op == 0)
    {
      vr = a + ppc_state.ps[inst.FB].PS0AsDouble();
    }
    else if constexpr (op == 1)
    {
      vr = a - ppc_state.ps[inst.FB].PS0AsDouble();
    }
    else if constexpr (op == 2)
    {
      if constexpr (force25)
      {
        const u64 cb = ppc_state.ps[inst.FC].PS0AsU64();
        vr = a * CI_Force25BitNormalBits(cb);
      }
      else
      {
        vr = a * ppc_state.ps[inst.FC].PS0AsDouble();
      }
    }
    else
    {
      const u64 bb = ppc_state.ps[inst.FB].PS0AsU64();
      if (CI_ScalarBitsStrictNormalOk(bb) == 0) [[unlikely]]
        CI_MUSTTAIL return Cold<Handler, true>(ppc_state, payload, ci_pages, ci_dbat);
      vr = a / std::bit_cast<double>(bb);
    }
    const float res = static_cast<float>(vr);
    ppc_state.ps[inst.FD].Fill(res);
    CI_CHAIN_EXIT(payload, sizeof(CompactInstOperands));
  }

  // --- Scalar single FMA (op: 0=fmaddsx, 1=fmsubsx, 2=fnmaddsx, 3=fnmsubsx; Rc==0 at emit) ---
  template <int op, void (*Handler)(Interpreter&, UGeckoInstruction), bool force25 = true>
  static s32 ScalarSingleFma(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const UGeckoInstruction inst = static_cast<const CompactInstOperands*>(payload)->inst;
    if (ppc_state.fpscr.RN != Common::FPU::ROUND_NEAR) [[unlikely]]
      CI_MUSTTAIL return Cold<Handler, true>(ppc_state, payload, ci_pages, ci_dbat);
    constexpr bool sub = (op == 1 || op == 3);
    const double a = ppc_state.ps[inst.FA].PS0AsDouble();
    const double b = ppc_state.ps[inst.FB].PS0AsDouble();
    double vr;
    if constexpr (force25)
    {
      const u64 cb = ppc_state.ps[inst.FC].PS0AsU64();
      vr = CI_FastFma(a, CI_Force25BitNormalBits(cb), sub ? -b : b);
    }
    else
    {
      vr = CI_FastFma(a, ppc_state.ps[inst.FC].PS0AsDouble(), sub ? -b : b);
    }
    float res = static_cast<float>(vr);
    if constexpr (op == 2 || op == 3)
      res = -res;
    ppc_state.ps[inst.FD].Fill(res);
    CI_CHAIN_EXIT(payload, sizeof(CompactInstOperands));
  }

  // --- Scalar double arithmetic (op: 0=add, 1=sub, 2=mul, 3=div; Rc==0 at emit) ---
  template <int op, void (*Handler)(Interpreter&, UGeckoInstruction)>
  static s32 ScalarDoubleBin(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const UGeckoInstruction inst = static_cast<const CompactInstOperands*>(payload)->inst;
    if (ppc_state.fpscr.RN != Common::FPU::ROUND_NEAR) [[unlikely]]
      CI_MUSTTAIL return Cold<Handler, true>(ppc_state, payload, ci_pages, ci_dbat);
    const double a = ppc_state.ps[inst.FA].PS0AsDouble();
    double vr;
    if constexpr (op == 0)
    {
      vr = a + ppc_state.ps[inst.FB].PS0AsDouble();
    }
    else if constexpr (op == 1)
    {
      vr = a - ppc_state.ps[inst.FB].PS0AsDouble();
    }
    else if constexpr (op == 2)
    {
      vr = a * ppc_state.ps[inst.FC].PS0AsDouble();
    }
    else
    {
      const u64 bb = ppc_state.ps[inst.FB].PS0AsU64();
      if (CI_ScalarBitsStrictNormalOk(bb) == 0) [[unlikely]]
        CI_MUSTTAIL return Cold<Handler, true>(ppc_state, payload, ci_pages, ci_dbat);
      vr = a / std::bit_cast<double>(bb);
    }
    ppc_state.ps[inst.FD].SetPS0(vr);
    CI_CHAIN_EXIT(payload, sizeof(CompactInstOperands));
  }

  // --- Scalar double FMA (op: 0=fmaddx, 1=fmsubx, 2=fnmaddx, 3=fnmsubx; Rc==0 at emit) ---
  template <int op, void (*Handler)(Interpreter&, UGeckoInstruction)>
  static s32 ScalarDoubleFma(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const UGeckoInstruction inst = static_cast<const CompactInstOperands*>(payload)->inst;
    if (ppc_state.fpscr.RN != Common::FPU::ROUND_NEAR) [[unlikely]]
      CI_MUSTTAIL return Cold<Handler, true>(ppc_state, payload, ci_pages, ci_dbat);
    constexpr bool sub = (op == 1 || op == 3);
    const double a = ppc_state.ps[inst.FA].PS0AsDouble();
    const double b = ppc_state.ps[inst.FB].PS0AsDouble();
    const double c = ppc_state.ps[inst.FC].PS0AsDouble();
    double vr = CI_FastFma(a, c, sub ? -b : b);
    if constexpr (op == 2 || op == 3)
      vr = -vr;
    ppc_state.ps[inst.FD].SetPS0(vr);
    CI_CHAIN_EXIT(payload, sizeof(CompactInstOperands));
  }

  // --- ps_sum0 / ps_sum1 (Rc==0 at emit) ---
  template <int lane, void (*Handler)(Interpreter&, UGeckoInstruction)>
  static s32 PsSum(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const UGeckoInstruction inst = static_cast<const CompactInstOperands*>(payload)->inst;
    if (ppc_state.fpscr.RN != Common::FPU::ROUND_NEAR) [[unlikely]]
      CI_MUSTTAIL return Cold<Handler, true>(ppc_state, payload, ci_pages, ci_dbat);
    const double sum = ppc_state.ps[inst.FA].PS0AsDouble() + ppc_state.ps[inst.FB].PS1AsDouble();
    const double c_lane =
        (lane == 0) ? ppc_state.ps[inst.FC].PS1AsDouble() : ppc_state.ps[inst.FC].PS0AsDouble();
    const float fsum = static_cast<float>(sum);
    const float fc = static_cast<float>(c_lane);
    const u64 bsum = std::bit_cast<u64>(static_cast<double>(fsum));
    const u64 bc = std::bit_cast<u64>(static_cast<double>(fc));
    if constexpr (lane == 0)
      ppc_state.ps[inst.FD].SetBoth(bsum, bc);
    else
      ppc_state.ps[inst.FD].SetBoth(bc, bsum);
    CI_CHAIN_EXIT(payload, sizeof(CompactInstOperands));
  }

#if defined(_M_ARM_64) || defined(__aarch64__)
  // --- ARM64 NEON ps_add / ps_sub (Rc==0 at emit) ---
  template <bool sub, void (*Handler)(Interpreter&, UGeckoInstruction)>
  static s32 PsAddSub(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const UGeckoInstruction inst = static_cast<const CompactInstOperands*>(payload)->inst;
    if (ppc_state.fpscr.RN != Common::FPU::ROUND_NEAR) [[unlikely]]
      CI_MUSTTAIL return Cold<Handler, true>(ppc_state, payload, ci_pages, ci_dbat);
    const float64x2_t va = CI_LoadPSVec(ppc_state.ps[inst.FA]);
    const float64x2_t vb = CI_LoadPSVec(ppc_state.ps[inst.FB]);
    const float64x2_t vr = sub ? vsubq_f64(va, vb) : vaddq_f64(va, vb);
    const float32x2_t s = vcvt_f32_f64(vr);
    CI_StorePSVec(ppc_state.ps[inst.FD], s);
    CI_CHAIN_EXIT(payload, sizeof(CompactInstOperands));
  }

  // --- ARM64 NEON ps_mul / ps_muls0 / ps_muls1 (Rc==0 at emit) ---
  template <int mode, void (*Handler)(Interpreter&, UGeckoInstruction)>
  static s32 PsMul(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const UGeckoInstruction inst = static_cast<const CompactInstOperands*>(payload)->inst;
    if (ppc_state.fpscr.RN != Common::FPU::ROUND_NEAR) [[unlikely]]
      CI_MUSTTAIL return Cold<Handler, true>(ppc_state, payload, ci_pages, ci_dbat);
    const float64x2_t va = CI_LoadPSVec(ppc_state.ps[inst.FA]);
    float64x2_t vc25;
    if constexpr (mode == 0)
    {
      vc25 = CI_VecForce25(CI_LoadPSVec(ppc_state.ps[inst.FC]));
    }
    else
    {
      const u64 cb =
          (mode == 1) ? ppc_state.ps[inst.FC].PS0AsU64() : ppc_state.ps[inst.FC].PS1AsU64();
      vc25 = vdupq_n_f64(CI_Force25BitNormalBits(cb));
    }
    const float64x2_t vr = vmulq_f64(va, vc25);
    const float32x2_t s = vcvt_f32_f64(vr);
    CI_StorePSVec(ppc_state.ps[inst.FD], s);
    CI_CHAIN_EXIT(payload, sizeof(CompactInstOperands));
  }

  // --- ARM64 NEON ps_madd/msub/nmadd/nmsub/madds0/madds1 (Rc==0 at emit) ---
  // mode: 0=madd, 1=msub, 2=nmadd, 3=nmsub, 4=madds0, 5=madds1
  template <int mode, void (*Handler)(Interpreter&, UGeckoInstruction)>
  static s32 PsFma(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const UGeckoInstruction inst = static_cast<const CompactInstOperands*>(payload)->inst;
    if (ppc_state.fpscr.RN != Common::FPU::ROUND_NEAR) [[unlikely]]
      CI_MUSTTAIL return Cold<Handler, true>(ppc_state, payload, ci_pages, ci_dbat);
    const float64x2_t va = CI_LoadPSVec(ppc_state.ps[inst.FA]);
    const float64x2_t vb = CI_LoadPSVec(ppc_state.ps[inst.FB]);
    float64x2_t vc25;
    if constexpr (mode == 4 || mode == 5)
    {
      const u64 cb =
          (mode == 4) ? ppc_state.ps[inst.FC].PS0AsU64() : ppc_state.ps[inst.FC].PS1AsU64();
      vc25 = vdupq_n_f64(CI_Force25BitNormalBits(cb));
    }
    else
    {
      vc25 = CI_VecForce25(CI_LoadPSVec(ppc_state.ps[inst.FC]));
    }
    constexpr bool sub = (mode == 1 || mode == 3);
    const float64x2_t vr = vfmaq_f64(sub ? vnegq_f64(vb) : vb, va, vc25);
    float32x2_t s = vcvt_f32_f64(vr);
    if constexpr (mode == 2 || mode == 3)
      s = vneg_f32(s);
    CI_StorePSVec(ppc_state.ps[inst.FD], s);
    CI_CHAIN_EXIT(payload, sizeof(CompactInstOperands));
  }
#endif

  template <bool no_fprf>
  [[gnu::cold]] static AnyCallback Pick(void (*func)(Interpreter&, UGeckoInstruction), bool use_neon,
                          bool rc_zero = true, bool fc_is_single = false)
  {
    // Compares have no Rc bit and always update CRFD + FPCC.
    if (func == &Interpreter::fcmpu) return AnyCallback{FpCmp<0, &Interpreter::fcmpu>};
    if (func == &Interpreter::fcmpo) return AnyCallback{FpCmp<0, &Interpreter::fcmpo>};
    if (func == &Interpreter::ps_cmpu0) return AnyCallback{FpCmp<0, &Interpreter::ps_cmpu0>};
    if (func == &Interpreter::ps_cmpo0) return AnyCallback{FpCmp<0, &Interpreter::ps_cmpo0>};
    if (func == &Interpreter::ps_cmpu1) return AnyCallback{FpCmp<1, &Interpreter::ps_cmpu1>};
    if (func == &Interpreter::ps_cmpo1) return AnyCallback{FpCmp<1, &Interpreter::ps_cmpo1>};
    // All remaining FastFpHandlers assume Rc==0 at compile time (verified by DoJit).
    if (!rc_zero)
      return nullptr;
    // Pure register / convert ops (FPRF unaffected)
    if (func == &Interpreter::fmrx) return AnyCallback{ScalarMove<0, &Interpreter::fmrx>};
    if (func == &Interpreter::fnegx) return AnyCallback{ScalarMove<1, &Interpreter::fnegx>};
    if (func == &Interpreter::fabsx) return AnyCallback{ScalarMove<2, &Interpreter::fabsx>};
    if (func == &Interpreter::fnabsx) return AnyCallback{ScalarMove<3, &Interpreter::fnabsx>};
    if (func == &Interpreter::fselx) return AnyCallback{Fsel};
    if (func == &Interpreter::fctiwzx) return AnyCallback{Fctiwz};
    if (func == &Interpreter::ps_mr) return AnyCallback{PsMove<0, &Interpreter::ps_mr>};
    if (func == &Interpreter::ps_neg) return AnyCallback{PsMove<1, &Interpreter::ps_neg>};
    if (func == &Interpreter::ps_abs) return AnyCallback{PsMove<2, &Interpreter::ps_abs>};
    if (func == &Interpreter::ps_nabs) return AnyCallback{PsMove<3, &Interpreter::ps_nabs>};
    if (func == &Interpreter::ps_sel) return AnyCallback{PsSel};
    if (func == &Interpreter::ps_merge00)
      return AnyCallback{PsMerge<0, 0, &Interpreter::ps_merge00>};
    if (func == &Interpreter::ps_merge01)
      return AnyCallback{PsMerge<0, 1, &Interpreter::ps_merge01>};
    if (func == &Interpreter::ps_merge10)
      return AnyCallback{PsMerge<1, 0, &Interpreter::ps_merge10>};
    if (func == &Interpreter::ps_merge11)
      return AnyCallback{PsMerge<1, 1, &Interpreter::ps_merge11>};

    // Scalar FP arithmetic & round (single no-FPRF instantiation; matches JitArm64 !m_fprf)
    if (!no_fprf && s_accurate_fprf)
      return nullptr;
    if (func == &Interpreter::frspx) return AnyCallback{Frsp};
    if (s_accurate_nans)
      return nullptr;
    if (func == &Interpreter::faddsx)
      return AnyCallback{ScalarSingleBin<0, &Interpreter::faddsx>};
    if (func == &Interpreter::fsubsx)
      return AnyCallback{ScalarSingleBin<1, &Interpreter::fsubsx>};
    if (func == &Interpreter::fmulsx)
      return fc_is_single ? AnyCallback{ScalarSingleBin<2, &Interpreter::fmulsx, false>} :
                            AnyCallback{ScalarSingleBin<2, &Interpreter::fmulsx, true>};
    if (func == &Interpreter::fdivsx)
      return AnyCallback{ScalarSingleBin<3, &Interpreter::fdivsx>};
    if (func == &Interpreter::fmaddsx)
      return fc_is_single ? AnyCallback{ScalarSingleFma<0, &Interpreter::fmaddsx, false>} :
                            AnyCallback{ScalarSingleFma<0, &Interpreter::fmaddsx, true>};
    if (func == &Interpreter::fmsubsx)
      return fc_is_single ? AnyCallback{ScalarSingleFma<1, &Interpreter::fmsubsx, false>} :
                            AnyCallback{ScalarSingleFma<1, &Interpreter::fmsubsx, true>};
    if (func == &Interpreter::fnmaddsx)
      return fc_is_single ? AnyCallback{ScalarSingleFma<2, &Interpreter::fnmaddsx, false>} :
                            AnyCallback{ScalarSingleFma<2, &Interpreter::fnmaddsx, true>};
    if (func == &Interpreter::fnmsubsx)
      return fc_is_single ? AnyCallback{ScalarSingleFma<3, &Interpreter::fnmsubsx, false>} :
                            AnyCallback{ScalarSingleFma<3, &Interpreter::fnmsubsx, true>};
    if (func == &Interpreter::faddx)
      return AnyCallback{ScalarDoubleBin<0, &Interpreter::faddx>};
    if (func == &Interpreter::fsubx)
      return AnyCallback{ScalarDoubleBin<1, &Interpreter::fsubx>};
    if (func == &Interpreter::fmulx)
      return AnyCallback{ScalarDoubleBin<2, &Interpreter::fmulx>};
    if (func == &Interpreter::fdivx)
      return AnyCallback{ScalarDoubleBin<3, &Interpreter::fdivx>};
    if (func == &Interpreter::fmaddx)
      return AnyCallback{ScalarDoubleFma<0, &Interpreter::fmaddx>};
    if (func == &Interpreter::fmsubx)
      return AnyCallback{ScalarDoubleFma<1, &Interpreter::fmsubx>};
    if (func == &Interpreter::fnmaddx)
      return AnyCallback{ScalarDoubleFma<2, &Interpreter::fnmaddx>};
    if (func == &Interpreter::fnmsubx)
      return AnyCallback{ScalarDoubleFma<3, &Interpreter::fnmsubx>};

    // Paired-Single arithmetic
    if (func == &Interpreter::ps_sum0)
      return AnyCallback{PsSum<0, &Interpreter::ps_sum0>};
    if (func == &Interpreter::ps_sum1)
      return AnyCallback{PsSum<1, &Interpreter::ps_sum1>};
#if defined(_M_ARM_64) || defined(__aarch64__)
    if (use_neon)
    {
      if (func == &Interpreter::ps_add)
        return AnyCallback{PsAddSub<false, &Interpreter::ps_add>};
      if (func == &Interpreter::ps_sub)
        return AnyCallback{PsAddSub<true, &Interpreter::ps_sub>};
      if (func == &Interpreter::ps_mul)
        return AnyCallback{PsMul<0, &Interpreter::ps_mul>};
      if (func == &Interpreter::ps_muls0)
        return AnyCallback{PsMul<1, &Interpreter::ps_muls0>};
      if (func == &Interpreter::ps_muls1)
        return AnyCallback{PsMul<2, &Interpreter::ps_muls1>};
      if (func == &Interpreter::ps_madd)
        return AnyCallback{PsFma<0, &Interpreter::ps_madd>};
      if (func == &Interpreter::ps_msub)
        return AnyCallback{PsFma<1, &Interpreter::ps_msub>};
      if (func == &Interpreter::ps_nmadd)
        return AnyCallback{PsFma<2, &Interpreter::ps_nmadd>};
      if (func == &Interpreter::ps_nmsub)
        return AnyCallback{PsFma<3, &Interpreter::ps_nmsub>};
      if (func == &Interpreter::ps_madds0)
        return AnyCallback{PsFma<4, &Interpreter::ps_madds0>};
      if (func == &Interpreter::ps_madds1)
        return AnyCallback{PsFma<5, &Interpreter::ps_madds1>};
    }
#endif
    if (func == &Interpreter::ps_add) return AnyCallback{Cold<&Interpreter::ps_add, no_fprf>};
    if (func == &Interpreter::ps_sub) return AnyCallback{Cold<&Interpreter::ps_sub, no_fprf>};
    if (func == &Interpreter::ps_mul) return AnyCallback{Cold<&Interpreter::ps_mul, no_fprf>};
    if (func == &Interpreter::ps_muls0)
      return AnyCallback{Cold<&Interpreter::ps_muls0, no_fprf>};
    if (func == &Interpreter::ps_muls1)
      return AnyCallback{Cold<&Interpreter::ps_muls1, no_fprf>};
    if (func == &Interpreter::ps_madd)
      return AnyCallback{Cold<&Interpreter::ps_madd, no_fprf>};
    if (func == &Interpreter::ps_msub)
      return AnyCallback{Cold<&Interpreter::ps_msub, no_fprf>};
    if (func == &Interpreter::ps_nmadd)
      return AnyCallback{Cold<&Interpreter::ps_nmadd, no_fprf>};
    if (func == &Interpreter::ps_nmsub)
      return AnyCallback{Cold<&Interpreter::ps_nmsub, no_fprf>};
    if (func == &Interpreter::ps_madds0)
      return AnyCallback{Cold<&Interpreter::ps_madds0, no_fprf>};
    if (func == &Interpreter::ps_madds1)
      return AnyCallback{Cold<&Interpreter::ps_madds1, no_fprf>};
    return nullptr;
  }

  [[gnu::cold]] static void AppendDisasmCallbacks(std::vector<AnyCallback>& out)
  {
    const auto push_all = [&](void (*fn)(Interpreter&, UGeckoInstruction), bool use_neon) {
      if (const AnyCallback c = Pick<false>(fn, use_neon, true, false)) out.push_back(c);
      if (const AnyCallback c = Pick<true>(fn, use_neon, true, false)) out.push_back(c);
      if (use_neon)
      {
        if (const AnyCallback c = Pick<false>(fn, use_neon, true, true)) out.push_back(c);
        if (const AnyCallback c = Pick<true>(fn, use_neon, true, true)) out.push_back(c);
      }
    };
#define CIR_FASTFP_REG_ON(name) push_all(&Interpreter::name, true);
#define CIR_FASTFP_REG_OFF(name) push_all(&Interpreter::name, false);
    CIR_SPECIALIZED_FP_ARITH_OPS(CIR_FASTFP_REG_ON)
    CIR_SPECIALIZED_PS_ARITH_OPS(CIR_FASTFP_REG_ON)
    CIR_SPECIALIZED_PS_ARITH_OPS(CIR_FASTFP_REG_OFF)
#undef CIR_FASTFP_REG_ON
#undef CIR_FASTFP_REG_OFF
  }

  // RewindBox CIR+: surgical 16-byte leaf FP/PS pair handlers (8 B payload for 2 PPC ops =
  // 8 B/inst, halving tape traffic and indirect BR x16 jumps on hot scalar FP & NEON PS chains).
  enum class PairOp : u8
  {
    LFS,
    STFS,
    LFD,
    STFD,
    FMR,
    FNEG,
    FABS,
    FMULS,
    FMADDS,
    FMSUBS,
    FNMADDS,
    FNMSUBS,
    FADDS,
    FSUBS,
    PSQL,
    PSQST,
    PS_MR,
    PS_MERGE00,
    PS_MERGE01,
    PS_MERGE10,
    PS_MERGE11,
    PS_MUL,
    PS_MULS0,
    PS_MULS1,
    PS_MADD,
    PS_MSUB,
    PS_MADDS0,
    PS_MADDS1,
    PS_ADD,
    PS_SUB,
    PS_SUM0,
    PS_SUM1,
    NONE,
  };

  static constexpr bool PairOpNeedsRNE(PairOp op)
  {
    return op == PairOp::FMULS || op == PairOp::FMADDS || op == PairOp::FMSUBS ||
           op == PairOp::FNMADDS || op == PairOp::FNMSUBS || op == PairOp::FADDS ||
           op == PairOp::FSUBS || op == PairOp::PS_MUL || op == PairOp::PS_MULS0 ||
           op == PairOp::PS_MULS1 || op == PairOp::PS_MADD || op == PairOp::PS_MSUB ||
           op == PairOp::PS_MADDS0 || op == PairOp::PS_MADDS1 || op == PairOp::PS_ADD ||
           op == PairOp::PS_SUB || op == PairOp::PS_SUM0 || op == PairOp::PS_SUM1;
  }

  template <PairOp op>
  static inline bool ExecPairOp(PowerPC::PowerPCState& ppc_state, UGeckoInstruction inst,
                                const void* const* ci_pages)
  {
    if constexpr (op == PairOp::LFS)
    {
      const u32 ea = ppc_state.gpr[inst.RA] + static_cast<u32>(s32{inst.SIMM_16});
      u8* const page = CI_PagePtr(ci_pages, ea);
      if (page == nullptr || (ea & 3u) != 0) [[unlikely]]
        return false;
      ppc_state.ps[inst.FD].Fill(CI_LoadLfsFastBits(page + (ea & CI_PAGE_OFFSET_MASK)));
      return true;
    }
    else if constexpr (op == PairOp::STFS)
    {
      const u32 ea = ppc_state.gpr[inst.RA] + static_cast<u32>(s32{inst.SIMM_16});
      u8* const page = CI_PagePtr(ci_pages, ea);
      if (page == nullptr || (ea & 3u) != 0) [[unlikely]]
        return false;
      CI_WriteHost<u32>(page + (ea & CI_PAGE_OFFSET_MASK),
                        Common::swap32(ConvertToSingle(ppc_state.ps[inst.FS].PS0AsU64())));
      return true;
    }
    else if constexpr (op == PairOp::LFD)
    {
      const u32 ea = ppc_state.gpr[inst.RA] + static_cast<u32>(s32{inst.SIMM_16});
      u8* const page = CI_PagePtr(ci_pages, ea);
      const u32 offset = ea & CI_PAGE_OFFSET_MASK;
      if (page == nullptr || (ea & 3u) != 0 || offset > PowerPC::BAT_PAGE_SIZE - sizeof(u64))
          [[unlikely]]
      {
        return false;
      }
      ppc_state.ps[inst.FD].SetPS0(Common::swap64(CI_ReadHost<u64>(page + offset)));
      return true;
    }
    else if constexpr (op == PairOp::STFD)
    {
      const u32 ea = ppc_state.gpr[inst.RA] + static_cast<u32>(s32{inst.SIMM_16});
      u8* const page = CI_PagePtr(ci_pages, ea);
      const u32 offset = ea & CI_PAGE_OFFSET_MASK;
      if (page == nullptr || (ea & 3u) != 0 || offset > PowerPC::BAT_PAGE_SIZE - sizeof(u64))
          [[unlikely]]
      {
        return false;
      }
      CI_WriteHost<u64>(page + offset, Common::swap64(ppc_state.ps[inst.FS].PS0AsU64()));
      return true;
    }
    else if constexpr (op == PairOp::PSQL)
    {
      const u32 ea = ppc_state.gpr[inst.RA] + static_cast<u32>(s32{inst.SIMM_12});
      u8* const page = CI_PagePtr(ci_pages, ea);
      const bool single = inst.W != 0;
      const UGQR gqr(ppc_state.spr[SPR_GQR0 + inst.I]);
      const u32 offset = ea & CI_PAGE_OFFSET_MASK;
      if (page == nullptr || HID2(ppc_state).LSQE == 0 || ppc_state.msr.LE ||
          gqr.ld_type != QUANTIZE_FLOAT || (ea & 3u) != 0 ||
          (!single && offset > PowerPC::BAT_PAGE_SIZE - 2 * sizeof(u32))) [[unlikely]]
      {
        return false;
      }
      const u8* const host = page + offset;
      CI_LoadPsqFloatFastHost(ppc_state, inst.RD, host, single);
      return true;
    }
    else if constexpr (op == PairOp::PSQST)
    {
      const u32 ea = ppc_state.gpr[inst.RA] + static_cast<u32>(s32{inst.SIMM_12});
      u8* const page = CI_PagePtr(ci_pages, ea);
      const bool single = inst.W != 0;
      const UGQR gqr(ppc_state.spr[SPR_GQR0 + inst.I]);
      const u32 offset = ea & CI_PAGE_OFFSET_MASK;
      if (page == nullptr || HID2(ppc_state).LSQE == 0 || ppc_state.msr.LE ||
          gqr.st_type != QUANTIZE_FLOAT || (ea & 3u) != 0 ||
          (!single && offset > PowerPC::BAT_PAGE_SIZE - 2 * sizeof(u32))) [[unlikely]]
      {
        return false;
      }
      u8* const host = page + offset;
      CI_WriteHost<u32>(host, Common::swap32(ConvertToSingleFTZ(ppc_state.ps[inst.RS].PS0AsU64())));
      if (!single)
      {
        CI_WriteHost<u32>(host + sizeof(u32),
                          Common::swap32(ConvertToSingleFTZ(ppc_state.ps[inst.RS].PS1AsU64())));
      }
      return true;
    }
    else if constexpr (op == PairOp::FADDS || op == PairOp::FSUBS || op == PairOp::FMULS)
    {
      const double a = ppc_state.ps[inst.FA].PS0AsDouble();
      double vr;
      if constexpr (op == PairOp::FADDS)
      {
        vr = a + ppc_state.ps[inst.FB].PS0AsDouble();
      }
      else if constexpr (op == PairOp::FSUBS)
      {
        vr = a - ppc_state.ps[inst.FB].PS0AsDouble();
      }
      else
      {
        const u64 cb = ppc_state.ps[inst.FC].PS0AsU64();
        vr = a * CI_Force25BitNormalBits(cb);
      }
      ppc_state.ps[inst.FD].Fill(static_cast<float>(vr));
      return true;
    }
    else if constexpr (op == PairOp::FMR || op == PairOp::FNEG || op == PairOp::FABS)
    {
      const u64 b = ppc_state.ps[inst.FB].PS0AsU64();
      if constexpr (op == PairOp::FMR)
        ppc_state.ps[inst.FD].SetPS0(b);
      else if constexpr (op == PairOp::FNEG)
        ppc_state.ps[inst.FD].SetPS0(b ^ (UINT64_C(1) << 63));
      else
        ppc_state.ps[inst.FD].SetPS0(b & ~(UINT64_C(1) << 63));
      return true;
    }
    else if constexpr (op == PairOp::PS_MR)
    {
      ppc_state.ps[inst.FD] = ppc_state.ps[inst.FB];
      return true;
    }
    else if constexpr (op == PairOp::PS_MERGE00 || op == PairOp::PS_MERGE01 ||
                       op == PairOp::PS_MERGE10 || op == PairOp::PS_MERGE11)
    {
      const u64 lo = (op == PairOp::PS_MERGE00 || op == PairOp::PS_MERGE01) ?
                         ppc_state.ps[inst.FA].PS0AsU64() :
                         ppc_state.ps[inst.FA].PS1AsU64();
      const u64 hi = (op == PairOp::PS_MERGE00 || op == PairOp::PS_MERGE10) ?
                         ppc_state.ps[inst.FB].PS0AsU64() :
                         ppc_state.ps[inst.FB].PS1AsU64();
      ppc_state.ps[inst.FD].SetBoth(lo, hi);
      return true;
    }
    else if constexpr (op == PairOp::FMADDS || op == PairOp::FMSUBS || op == PairOp::FNMADDS ||
                       op == PairOp::FNMSUBS)
    {
      const u64 cb = ppc_state.ps[inst.FC].PS0AsU64();
      constexpr bool sub = (op == PairOp::FMSUBS || op == PairOp::FNMSUBS);
      const double a = ppc_state.ps[inst.FA].PS0AsDouble();
      const double b = ppc_state.ps[inst.FB].PS0AsDouble();
      const double vr = CI_FastFma(a, CI_Force25BitNormalBits(cb), sub ? -b : b);
      float res = static_cast<float>(vr);
      if constexpr (op == PairOp::FNMADDS || op == PairOp::FNMSUBS)
        res = -res;
      ppc_state.ps[inst.FD].Fill(res);
      return true;
    }
    else if constexpr (op == PairOp::PS_SUM0 || op == PairOp::PS_SUM1)
    {
      const double sum = ppc_state.ps[inst.FA].PS0AsDouble() + ppc_state.ps[inst.FB].PS1AsDouble();
      const double c_lane = (op == PairOp::PS_SUM0) ? ppc_state.ps[inst.FC].PS1AsDouble() :
                                                      ppc_state.ps[inst.FC].PS0AsDouble();
      const u64 bsum = std::bit_cast<u64>(static_cast<double>(static_cast<float>(sum)));
      const u64 bc = std::bit_cast<u64>(static_cast<double>(static_cast<float>(c_lane)));
      if constexpr (op == PairOp::PS_SUM0)
        ppc_state.ps[inst.FD].SetBoth(bsum, bc);
      else
        ppc_state.ps[inst.FD].SetBoth(bc, bsum);
      return true;
    }
#if defined(_M_ARM_64) || defined(__aarch64__)
    else if constexpr (op == PairOp::PS_ADD || op == PairOp::PS_SUB)
    {
      const float64x2_t va = CI_LoadPSVec(ppc_state.ps[inst.FA]);
      const float64x2_t vb = CI_LoadPSVec(ppc_state.ps[inst.FB]);
      const float64x2_t vr = (op == PairOp::PS_SUB) ? vsubq_f64(va, vb) : vaddq_f64(va, vb);
      CI_StorePSVec(ppc_state.ps[inst.FD], vcvt_f32_f64(vr));
      return true;
    }
    else if constexpr (op == PairOp::PS_MUL || op == PairOp::PS_MULS0 || op == PairOp::PS_MULS1)
    {
      const float64x2_t va = CI_LoadPSVec(ppc_state.ps[inst.FA]);
      float64x2_t vc25;
      if constexpr (op == PairOp::PS_MUL)
      {
        vc25 = CI_VecForce25(CI_LoadPSVec(ppc_state.ps[inst.FC]));
      }
      else
      {
        const u64 cb = (op == PairOp::PS_MULS0) ? ppc_state.ps[inst.FC].PS0AsU64() :
                                                  ppc_state.ps[inst.FC].PS1AsU64();
        vc25 = vdupq_n_f64(CI_Force25BitNormalBits(cb));
      }
      const float64x2_t vr = vmulq_f64(va, vc25);
      CI_StorePSVec(ppc_state.ps[inst.FD], vcvt_f32_f64(vr));
      return true;
    }
    else if constexpr (op == PairOp::PS_MADD || op == PairOp::PS_MSUB || op == PairOp::PS_MADDS0 ||
                       op == PairOp::PS_MADDS1)
    {
      const float64x2_t va = CI_LoadPSVec(ppc_state.ps[inst.FA]);
      const float64x2_t vb = CI_LoadPSVec(ppc_state.ps[inst.FB]);
      float64x2_t vc25;
      if constexpr (op == PairOp::PS_MADDS0 || op == PairOp::PS_MADDS1)
      {
        const u64 cb = (op == PairOp::PS_MADDS0) ? ppc_state.ps[inst.FC].PS0AsU64() :
                                                   ppc_state.ps[inst.FC].PS1AsU64();
        vc25 = vdupq_n_f64(CI_Force25BitNormalBits(cb));
      }
      else
      {
        vc25 = CI_VecForce25(CI_LoadPSVec(ppc_state.ps[inst.FC]));
      }
      const float64x2_t vr =
          vfmaq_f64((op == PairOp::PS_MSUB) ? vnegq_f64(vb) : vb, va, vc25);
      CI_StorePSVec(ppc_state.ps[inst.FD], vcvt_f32_f64(vr));
      return true;
    }
#endif
    else
    {
      return false;
    }
  }

  [[gnu::cold, gnu::noinline]] static void RunPairOpCold(PowerPC::PowerPCState& ppc_state,
                                                         UGeckoInstruction inst,
                                                         const void* const* ci_pages,
                                                         const u32* ci_dbat)
  {
    const u32 opcd = inst.OPCD;
    if (opcd == 52)  // stfs (non-update, rA != 0 guaranteed by emitter)
    {
      const u32 ea = ppc_state.gpr[inst.RA] + static_cast<u32>(s32{inst.SIMM_16});
      if (CI_TryGatherPipeStore<CIMemKind::STFS>(ppc_state, ci_dbat, inst, ea))
        return;
    }
    else if (opcd == 54)  // stfd
    {
      const u32 ea = ppc_state.gpr[inst.RA] + static_cast<u32>(s32{inst.SIMM_16});
      if (CI_TryGatherPipeStore<CIMemKind::STFD>(ppc_state, ci_dbat, inst, ea))
        return;
    }
    else if (opcd == 56)  // psq_l (D-form, rA != 0 guaranteed by emitter)
    {
      const u32 ea = ppc_state.gpr[inst.RA] + static_cast<u32>(s32{inst.SIMM_12});
      u8* const page = CI_PagePtr(ci_pages, ea);
      if (page != nullptr)
      {
        const u32 offset = ea & CI_PAGE_OFFSET_MASK;
        const UGQR gqr(ppc_state.spr[SPR_GQR0 + inst.I]);
        if (CI_PsqLoadHost(ppc_state, inst.RD, page + offset, offset, inst.W != 0, gqr))
          return;
      }
    }
    else if (opcd == 60)  // psq_st (D-form, rA != 0 guaranteed by emitter)
    {
      const u32 ea = ppc_state.gpr[inst.RA] + static_cast<u32>(s32{inst.SIMM_12});
      if (CI_TryGatherPipePsqStore(ppc_state, ci_dbat, inst, false, ea))
        return;
      u8* const page = CI_PagePtr(ci_pages, ea);
      if (page != nullptr)
      {
        const u32 offset = ea & CI_PAGE_OFFSET_MASK;
        const UGQR gqr(ppc_state.spr[SPR_GQR0 + inst.I]);
        if (CI_PsqStoreHost(ppc_state, ci_dbat, inst.RS, ea, page + offset, offset, inst.W != 0, gqr))
          return;
      }
    }
    const DeadFPRFHintGuard guard;
    Interpreter::GetInterpreterOp(inst)(*s_interpreter, inst);
  }

  [[gnu::cold, gnu::noinline]] static s32 PairColdBoth(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const auto& ops = *static_cast<const PairInstOperands*>(payload);
    RunPairOpCold(ppc_state, ops.inst0, ci_pages, ci_dbat);
    RunPairOpCold(ppc_state, ops.inst1, ci_pages, ci_dbat);
    CI_CHAIN_EXIT(payload, sizeof(PairInstOperands));
  }

  [[gnu::cold, gnu::noinline]] static s32 PairColdSecond(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    const auto& ops = *static_cast<const PairInstOperands*>(payload);
    RunPairOpCold(ppc_state, ops.inst1, ci_pages, ci_dbat);
    CI_CHAIN_EXIT(payload, sizeof(PairInstOperands));
  }

  template <PairOp A, PairOp B>
  static s32 RunPair(PowerPC::PowerPCState& ppc_state, const void* payload, const void* const* ci_pages, const u32* ci_dbat)
  {
    static_assert(sizeof(PairInstOperands) == 8 &&
                  sizeof(PairInstOperands) % alignof(AnyCallback) == 0);
    if constexpr (PairOpNeedsRNE(A) || PairOpNeedsRNE(B))
    {
      if (ppc_state.fpscr.RN != Common::FPU::ROUND_NEAR) [[unlikely]]
        CI_MUSTTAIL return PairColdBoth(ppc_state, payload, ci_pages, ci_dbat);
    }
    const auto& ops = *static_cast<const PairInstOperands*>(payload);
    if (!ExecPairOp<A>(ppc_state, ops.inst0, ci_pages)) [[unlikely]]
      CI_MUSTTAIL return PairColdBoth(ppc_state, payload, ci_pages, ci_dbat);
    if (!ExecPairOp<B>(ppc_state, ops.inst1, ci_pages)) [[unlikely]]
      CI_MUSTTAIL return PairColdSecond(ppc_state, payload, ci_pages, ci_dbat);
    CI_CHAIN_EXIT(payload, sizeof(PairInstOperands));
  }

  [[gnu::cold]] static PairOp ClassifyPairOp(const PPCAnalyst::CodeOp& c, bool use_neon)
  {
    if (s_accurate_nans || c.skip || c.canEndBlock)
      return PairOp::NONE;
    const u32 opcd = c.inst.OPCD;
    if (opcd == 48 || opcd == 52 || opcd == 50 || opcd == 54 || opcd == 56 || opcd == 60)
    {
      if (c.inst.RA == 0)
        return PairOp::NONE;
      switch (opcd)
      {
      case 48: return PairOp::LFS;
      case 52: return PairOp::STFS;
      case 50: return PairOp::LFD;
      case 54: return PairOp::STFD;
      case 56: return (c.inst.I == 0) ? PairOp::PSQL : PairOp::NONE;
      case 60: return (c.inst.I == 0) ? PairOp::PSQST : PairOp::NONE;
      default: return PairOp::NONE;
      }
    }
    if (c.inst.Rc != 0 && !(s_dead_flag_elim && DeadFlagElimApplies(c)))
      return PairOp::NONE;
    const auto fn = Interpreter::GetInterpreterOp(c.inst);
    // Pure moves/shuffles never touch FPSCR.FPRF.
    if (fn == &Interpreter::fmrx) return PairOp::FMR;
    if (fn == &Interpreter::fnegx) return PairOp::FNEG;
    if (fn == &Interpreter::fabsx) return PairOp::FABS;
    if (fn == &Interpreter::ps_mr) return PairOp::PS_MR;
    if (fn == &Interpreter::ps_merge00) return PairOp::PS_MERGE00;
    if (fn == &Interpreter::ps_merge01) return PairOp::PS_MERGE01;
    if (fn == &Interpreter::ps_merge10) return PairOp::PS_MERGE10;
    if (fn == &Interpreter::ps_merge11) return PairOp::PS_MERGE11;
    if (s_accurate_fprf && !FPRFElimApplies(c))
      return PairOp::NONE;
    if (fn == &Interpreter::fmulsx) return PairOp::FMULS;
    if (fn == &Interpreter::fmaddsx) return PairOp::FMADDS;
    if (fn == &Interpreter::fmsubsx) return PairOp::FMSUBS;
    if (fn == &Interpreter::fnmaddsx) return PairOp::FNMADDS;
    if (fn == &Interpreter::fnmsubsx) return PairOp::FNMSUBS;
    if (fn == &Interpreter::faddsx) return PairOp::FADDS;
    if (fn == &Interpreter::fsubsx) return PairOp::FSUBS;
    if (fn == &Interpreter::ps_sum0) return PairOp::PS_SUM0;
    if (fn == &Interpreter::ps_sum1) return PairOp::PS_SUM1;
#if defined(_M_ARM_64) || defined(__aarch64__)
    if (use_neon)
    {
      if (fn == &Interpreter::ps_mul) return PairOp::PS_MUL;
      if (fn == &Interpreter::ps_muls0) return PairOp::PS_MULS0;
      if (fn == &Interpreter::ps_muls1) return PairOp::PS_MULS1;
      if (fn == &Interpreter::ps_madd) return PairOp::PS_MADD;
      if (fn == &Interpreter::ps_msub) return PairOp::PS_MSUB;
      if (fn == &Interpreter::ps_madds0) return PairOp::PS_MADDS0;
      if (fn == &Interpreter::ps_madds1) return PairOp::PS_MADDS1;
      if (fn == &Interpreter::ps_add) return PairOp::PS_ADD;
      if (fn == &Interpreter::ps_sub) return PairOp::PS_SUB;
    }
#else
    (void)use_neon;
#endif
    return PairOp::NONE;
  }

  // Surgical hot-pair list covering MKW 3D physics, matrix-vector multiply, and THP IDCT.
#define CIR_FASTFP_SCALAR_PAIRS(X)                                                                 \
  X(LFS, LFS)       X(STFS, STFS)     X(LFD, LFD)       X(STFD, STFD)                              \
  X(STFS, LFS)      X(LFS, STFS)      X(FMADDS, LFS)    X(FMULS, LFS)                              \
  X(LFS, FMULS)     X(LFS, FMADDS)    X(LFS, FMSUBS)    X(LFS, FNMADDS)                            \
  X(LFS, FNMSUBS)   X(LFS, FADDS)     X(LFS, FSUBS)     X(FMULS, FMADDS)                           \
  X(FMULS, FMSUBS)  X(FMULS, FNMADDS) X(FMADDS, FMADDS) X(FMULS, FADDS)                            \
  X(FMULS, FMULS)   X(FADDS, FADDS)   X(FMULS, FSUBS)   X(FSUBS, FMULS)                            \
  X(FADDS, FMULS)   X(FMADDS, FMULS)  X(FMADDS, FADDS)  X(FMADDS, FSUBS)                           \
  X(FADDS, LFS)     X(FMSUBS, LFS)    X(FNMADDS, LFS)   X(FNMSUBS, LFS)                            \
  X(FMADDS, STFS)   X(FMSUBS, STFS)   X(FNMADDS, STFS)  X(FNMSUBS, STFS)                           \
  X(FMULS, STFS)    X(FADDS, STFS)    X(FSUBS, STFS)    X(FMR, LFS)                                \
  X(LFS, FMR)       X(FMR, FMULS)     X(FMR, FMADDS)    X(FNEG, FMULS)                             \
  X(FNEG, FMADDS)   X(FABS, LFS)      X(FMULS, FMR)     X(FMADDS, FMR)                             \
  X(FMR, STFS)      X(FMADDS, FMSUBS) X(FMSUBS, FMADDS) X(FMADDS, FNMADDS)                         \
  X(FNMADDS, FMADDS) X(FMADDS, FNMSUBS) X(FSUBS, FSUBS) X(FADDS, FSUBS)                            \
  X(FSUBS, FADDS)   X(FSUBS, LFS)     X(FMSUBS, FMSUBS) X(STFS, FMULS)                             \
  X(STFS, FMADDS)   X(STFS, FADDS)    X(STFS, FSUBS)

#define CIR_FASTFP_NEON_PAIRS(X)                                                                   \
  X(PSQL, PSQL)         X(PSQST, PSQST)       X(PSQL, PS_MUL)       X(PSQL, PS_MULS0)              \
  X(PSQL, PS_MULS1)     X(PSQL, PS_MADD)      X(PSQL, PS_MSUB)      X(PSQL, PS_MADDS0)             \
  X(PSQL, PS_MADDS1)    X(PSQL, PS_ADD)       X(PSQL, PS_SUB)       X(PS_MSUB, PSQL)               \
  X(PS_SUB, PSQL)       X(PS_ADD, PSQL)       X(PS_MULS0, PSQL)     X(PS_MADDS0, PSQL)             \
  X(PS_MADDS1, PSQL)    X(PS_MULS0, PS_MADDS1) X(PS_MULS0, PS_MADDS0) X(PS_MADDS1, PS_MADDS0)      \
  X(PS_MADDS0, PS_MADDS1) X(PS_MADDS0, PS_ADD) X(PS_MADDS1, PS_ADD) X(PS_MULS0, PS_ADD)            \
  X(PS_MUL, PS_ADD)     X(PS_MUL, PS_SUB)     X(PS_MADD, PS_MADD)   X(PS_ADD, PS_SUB)              \
  X(PS_MUL, PS_SUM0)    X(PS_MADD, PS_SUM0)   X(PS_MADDS0, PSQST)   X(PS_MADDS1, PSQST)            \
  X(PS_MUL, PSQST)      X(PS_ADD, PSQST)      X(PS_SUB, PSQST)      X(PS_MSUB, PSQST)              \
  X(PS_MADD, PSQST)     X(PS_SUM0, PSQST)     X(PS_MERGE00, PSQL)   X(PSQL, PS_MERGE00)            \
  X(PS_MERGE01, PS_MERGE11) X(PS_MR, PSQL)    X(PSQL, PS_MR)                                       \
  X(PS_MSUB, PS_SUB)    X(PS_SUB, PS_ADD)     X(PS_ADD, PS_ADD)     X(PS_SUB, PS_SUB)              \
  X(PS_MADD, PS_ADD)    X(PS_MADD, PS_SUB)    X(PS_MSUB, PS_ADD)    X(PS_MSUB, PS_MSUB)            \
  X(PS_MADD, PS_MSUB)   X(PS_MSUB, PS_MADD)   X(PS_MUL, PS_MUL)     X(PS_MUL, PS_MADD)             \
  X(PS_MUL, PS_MSUB)    X(PS_MADD, PSQL)      X(PS_MUL, PSQL)       X(PS_MULS1, PS_MADDS0)         \
  X(PS_MULS1, PS_SUB)   X(PS_MULS0, PS_SUB)   X(PS_MADDS0, PS_SUB)  X(PS_MADDS1, PS_SUB)

  [[gnu::cold]] static AnyCallback PickPair(PairOp a, PairOp b)
  {
#define CIR_FP_PAIR_PICK(A, B)                                                                     \
  if (a == PairOp::A && b == PairOp::B)                                                            \
    return AnyCallback{RunPair<PairOp::A, PairOp::B>};
    CIR_FASTFP_SCALAR_PAIRS(CIR_FP_PAIR_PICK)
#if defined(_M_ARM_64) || defined(__aarch64__)
    CIR_FASTFP_NEON_PAIRS(CIR_FP_PAIR_PICK)
#endif
#undef CIR_FP_PAIR_PICK
    return nullptr;
  }

  [[gnu::cold]] static void AppendPairDisasmCallbacks(std::vector<AnyCallback>& out)
  {
#define CIR_FP_PAIR_REG(A, B)                                                                      \
  out.push_back(AnyCallback{RunPair<PairOp::A, PairOp::B>});
    CIR_FASTFP_SCALAR_PAIRS(CIR_FP_PAIR_REG)
#if defined(_M_ARM_64) || defined(__aarch64__)
    CIR_FASTFP_NEON_PAIRS(CIR_FP_PAIR_REG)
#endif
#undef CIR_FP_PAIR_REG
  }

  // RewindBox CIR+: 3-op and 4-op straight-line scalar FP & NEON PS super-records (16 B payload,
  // 0 internal BR x16). Single exiled ChainColdImpl handles any mid-chain fallback without replaying
  // completed instructions.
  [[gnu::cold, gnu::noinline]] static void ChainColdImpl(PowerPC::PowerPCState& ppc_state,
                                                         const void* payload,
                                                         const void* const* ci_pages,
                                                         const u32* ci_dbat, u32 start, u32 count)
  {
    const auto& ops = *static_cast<const QuadInstOperands*>(payload);
    for (u32 k = start; k < count; ++k)
      RunPairOpCold(ppc_state, ops.inst[k], ci_pages, ci_dbat);
  }

  template <u32 Start, u32 Count>
  [[gnu::cold, gnu::noinline]] static s32 ChainCold(PowerPC::PowerPCState& ppc_state,
                                                    const void* payload,
                                                    const void* const* ci_pages,
                                                    const u32* ci_dbat)
  {
    ChainColdImpl(ppc_state, payload, ci_pages, ci_dbat, Start, Count);
    CI_CHAIN_EXIT(payload, sizeof(QuadInstOperands));
  }

  template <PairOp A, PairOp B, PairOp C>
  static s32 RunTriple(PowerPC::PowerPCState& ppc_state, const void* payload,
                       const void* const* ci_pages, const u32* ci_dbat)
  {
    static_assert(sizeof(QuadInstOperands) == 16 &&
                  sizeof(QuadInstOperands) % alignof(AnyCallback) == 0);
    if constexpr (PairOpNeedsRNE(A) || PairOpNeedsRNE(B) || PairOpNeedsRNE(C))
    {
      if (ppc_state.fpscr.RN != Common::FPU::ROUND_NEAR) [[unlikely]]
        CI_MUSTTAIL return ChainCold<0, 3>(ppc_state, payload, ci_pages, ci_dbat);
    }
    const auto& ops = *static_cast<const QuadInstOperands*>(payload);
    if (!ExecPairOp<A>(ppc_state, ops.inst[0], ci_pages)) [[unlikely]]
      CI_MUSTTAIL return ChainCold<0, 3>(ppc_state, payload, ci_pages, ci_dbat);
    if (!ExecPairOp<B>(ppc_state, ops.inst[1], ci_pages)) [[unlikely]]
      CI_MUSTTAIL return ChainCold<1, 3>(ppc_state, payload, ci_pages, ci_dbat);
    if (!ExecPairOp<C>(ppc_state, ops.inst[2], ci_pages)) [[unlikely]]
      CI_MUSTTAIL return ChainCold<2, 3>(ppc_state, payload, ci_pages, ci_dbat);
    CI_CHAIN_EXIT(payload, sizeof(QuadInstOperands));
  }

  template <PairOp A, PairOp B, PairOp C, PairOp D>
  static s32 RunQuad(PowerPC::PowerPCState& ppc_state, const void* payload,
                     const void* const* ci_pages, const u32* ci_dbat)
  {
    static_assert(sizeof(QuadInstOperands) == 16 &&
                  sizeof(QuadInstOperands) % alignof(AnyCallback) == 0);
    if constexpr (PairOpNeedsRNE(A) || PairOpNeedsRNE(B) || PairOpNeedsRNE(C) || PairOpNeedsRNE(D))
    {
      if (ppc_state.fpscr.RN != Common::FPU::ROUND_NEAR) [[unlikely]]
        CI_MUSTTAIL return ChainCold<0, 4>(ppc_state, payload, ci_pages, ci_dbat);
    }
    const auto& ops = *static_cast<const QuadInstOperands*>(payload);
    if (!ExecPairOp<A>(ppc_state, ops.inst[0], ci_pages)) [[unlikely]]
      CI_MUSTTAIL return ChainCold<0, 4>(ppc_state, payload, ci_pages, ci_dbat);
    if (!ExecPairOp<B>(ppc_state, ops.inst[1], ci_pages)) [[unlikely]]
      CI_MUSTTAIL return ChainCold<1, 4>(ppc_state, payload, ci_pages, ci_dbat);
    if (!ExecPairOp<C>(ppc_state, ops.inst[2], ci_pages)) [[unlikely]]
      CI_MUSTTAIL return ChainCold<2, 4>(ppc_state, payload, ci_pages, ci_dbat);
    if (!ExecPairOp<D>(ppc_state, ops.inst[3], ci_pages)) [[unlikely]]
      CI_MUSTTAIL return ChainCold<3, 4>(ppc_state, payload, ci_pages, ci_dbat);
    CI_CHAIN_EXIT(payload, sizeof(QuadInstOperands));
  }

#define CIR_FASTFP_SCALAR_QUADS(X)                                                                 \
  X(LFS, LFS, FMULS, FMADDS)        X(LFS, FMULS, LFS, FMADDS)                                     \
  X(LFS, FMADDS, LFS, FMADDS)       X(LFS, LFS, FMADDS, FMADDS)                                    \
  X(FMULS, FMADDS, FMADDS, STFS)    X(FMADDS, FMADDS, FMADDS, STFS)                                \
  X(LFS, FMULS, FMADDS, STFS)       X(LFS, LFS, FADDS, STFS)                                       \
  X(LFS, LFS, FSUBS, STFS)          X(LFS, LFS, FMULS, STFS)

#define CIR_FASTFP_SCALAR_TRIPLES(X)                                                               \
  X(LFS, FMULS, FMADDS)             X(LFS, FMADDS, FMADDS)                                         \
  X(FMULS, FMADDS, FMADDS)          X(LFS, FMULS, STFS)                                            \
  X(LFS, FADDS, STFS)               X(LFS, FSUBS, STFS)                                            \
  X(LFS, FMADDS, STFS)              X(FMULS, FMADDS, STFS)

#define CIR_FASTFP_NEON_QUADS(X)                                                                   \
  X(PSQL, PS_MULS0, PSQL, PS_MADDS1) X(PSQL, PS_MADDS0, PSQL, PS_MADDS1)                           \
  X(PSQL, PS_MUL, PSQL, PS_MADD)

#define CIR_FASTFP_NEON_TRIPLES(X)                                                                 \
  X(PS_MULS0, PS_MADDS1, PS_MADDS0) X(PSQL, PS_MADD, PS_MADD)                                      \
  X(PS_MADD, PS_MADD, PSQST)

  [[gnu::cold]] static AnyCallback PickQuad(PairOp a, PairOp b, PairOp c, PairOp d)
  {
#define CIR_FP_QUAD_PICK(A, B, C, D)                                                               \
  if (a == PairOp::A && b == PairOp::B && c == PairOp::C && d == PairOp::D)                        \
    return AnyCallback{RunQuad<PairOp::A, PairOp::B, PairOp::C, PairOp::D>};
    CIR_FASTFP_SCALAR_QUADS(CIR_FP_QUAD_PICK)
#if defined(_M_ARM_64) || defined(__aarch64__)
    CIR_FASTFP_NEON_QUADS(CIR_FP_QUAD_PICK)
#endif
#undef CIR_FP_QUAD_PICK
    return nullptr;
  }

  [[gnu::cold]] static AnyCallback PickTriple(PairOp a, PairOp b, PairOp c)
  {
#define CIR_FP_TRIPLE_PICK(A, B, C)                                                                \
  if (a == PairOp::A && b == PairOp::B && c == PairOp::C)                                          \
    return AnyCallback{RunTriple<PairOp::A, PairOp::B, PairOp::C>};
    CIR_FASTFP_SCALAR_TRIPLES(CIR_FP_TRIPLE_PICK)
#if defined(_M_ARM_64) || defined(__aarch64__)
    CIR_FASTFP_NEON_TRIPLES(CIR_FP_TRIPLE_PICK)
#endif
#undef CIR_FP_TRIPLE_PICK
    return nullptr;
  }

  [[gnu::cold]] static void AppendChainDisasmCallbacks(std::vector<AnyCallback>& out)
  {
#define CIR_FP_QUAD_REG(A, B, C, D)                                                                \
  out.push_back(AnyCallback{RunQuad<PairOp::A, PairOp::B, PairOp::C, PairOp::D>});
#define CIR_FP_TRIPLE_REG(A, B, C)                                                                 \
  out.push_back(AnyCallback{RunTriple<PairOp::A, PairOp::B, PairOp::C>});
    CIR_FASTFP_SCALAR_QUADS(CIR_FP_QUAD_REG)
    CIR_FASTFP_SCALAR_TRIPLES(CIR_FP_TRIPLE_REG)
#if defined(_M_ARM_64) || defined(__aarch64__)
    CIR_FASTFP_NEON_QUADS(CIR_FP_QUAD_REG)
    CIR_FASTFP_NEON_TRIPLES(CIR_FP_TRIPLE_REG)
#endif
#undef CIR_FP_QUAD_REG
#undef CIR_FP_TRIPLE_REG
  }

#undef CIR_FASTFP_SCALAR_QUADS
#undef CIR_FASTFP_SCALAR_TRIPLES
#undef CIR_FASTFP_NEON_QUADS
#undef CIR_FASTFP_NEON_TRIPLES
#undef CIR_FASTFP_SCALAR_PAIRS
#undef CIR_FASTFP_NEON_PAIRS
};

[[gnu::cold]] std::vector<CachedInterpreter::AnyCallback> CachedInterpreter::GetFastFpPairCallbacks()
{
  std::vector<AnyCallback> callbacks;
  FastFpHandlers::AppendPairDisasmCallbacks(callbacks);
  return callbacks;
}

[[gnu::cold]] s32 CachedInterpreter::FastFpPairDisasm(std::ostream& stream, const void* payload)
{
  const auto& ops = *static_cast<const PairInstOperands*>(payload);
  fmt::println(stream, "FastFpPair(inst0={:#010x}, inst1={:#010x})", ops.inst0.hex, ops.inst1.hex);
  return sizeof(AnyCallback) + sizeof(PairInstOperands);
}

[[gnu::cold]] std::vector<CachedInterpreter::AnyCallback> CachedInterpreter::GetFastFpChainCallbacks()
{
  std::vector<AnyCallback> callbacks;
  FastFpHandlers::AppendChainDisasmCallbacks(callbacks);
  return callbacks;
}

[[gnu::cold]] s32 CachedInterpreter::FastFpChainDisasm(std::ostream& stream, const void* payload)
{
  const auto& ops = *static_cast<const QuadInstOperands*>(payload);
  fmt::println(stream, "FastFpChain({:#010x}, {:#010x}, {:#010x}, {:#010x})", ops.inst[0].hex,
               ops.inst[1].hex, ops.inst[2].hex, ops.inst[3].hex);
  return sizeof(AnyCallback) + sizeof(QuadInstOperands);
}

[[gnu::cold]] CachedInterpreter::AnyCallback
CachedInterpreter::GetInterpretDirectCallback(void (*func)(Interpreter&, UGeckoInstruction),
                                              bool rc_zero, bool fc_is_single)
{
  if (func == &Interpreter::mfmsr)
    return AnyCallback{MfmsrFast};
  if (const AnyCallback fast =
          FastFpHandlers::Pick<false>(func, s_ps_neon_direct, rc_zero, fc_is_single))
    return fast;
#define CIR_DIRECT_PICK(name)                                                                      \
  if (func == &Interpreter::name)                                                                  \
    return AnyCallback{InterpretDirect<&Interpreter::name>};
  CIR_DIRECT_NON_FASTFP_OP_LIST(CIR_DIRECT_PICK)
#undef CIR_DIRECT_PICK
  return nullptr;
}

[[gnu::cold]] CachedInterpreter::AnyCallback
CachedInterpreter::GetInterpretDirectNoFPRFCallback(void (*func)(Interpreter&, UGeckoInstruction),
                                                    bool rc_zero, bool fc_is_single)
{
  if (const AnyCallback fast =
          FastFpHandlers::Pick<true>(func, s_ps_neon_direct, rc_zero, fc_is_single))
    return fast;
#define CIR_NOFPRF_PICK(name)                                                                      \
  if (func == &Interpreter::name)                                                                  \
    return AnyCallback{InterpretDirectNoFPRF<&Interpreter::name>};
  CIR_DIRECT_COLD_FP_OPS(CIR_NOFPRF_PICK)
  CIR_DIRECT_COLD_PS_OPS(CIR_NOFPRF_PICK)
#undef CIR_NOFPRF_PICK
  return nullptr;
}

[[gnu::cold]] std::vector<CachedInterpreter::AnyCallback> CachedInterpreter::GetInterpretDirectCallbacks()
{
  std::vector<AnyCallback> callbacks;
  callbacks.push_back(AnyCallback{MfmsrFast});
  FastFpHandlers::AppendDisasmCallbacks(callbacks);
#define CIR_DIRECT_REG(name) callbacks.push_back(AnyCallback{InterpretDirect<&Interpreter::name>});
  CIR_DIRECT_NON_FASTFP_OP_LIST(CIR_DIRECT_REG)
#undef CIR_DIRECT_REG
#define CIR_NOFPRF_REG(name)                                                                       \
  callbacks.push_back(AnyCallback{InterpretDirectNoFPRF<&Interpreter::name>});
  CIR_DIRECT_COLD_FP_OPS(CIR_NOFPRF_REG)
  CIR_DIRECT_COLD_PS_OPS(CIR_NOFPRF_REG)
#undef CIR_NOFPRF_REG
  return callbacks;
}

template <bool write_pc>
s32 CachedInterpreter::InterpretFPRFElim(std::ostream& stream, const InterpretOperands& operands)
{
  fmt::print(stream, "InterpretFPRFElim at PC={:#010x}\n", operands.current_pc);
  return sizeof(AnyCallback) + sizeof(operands);
}

// iCube: dead-FPRF elimination VALIDATE harness (MAIN_CIR_DEAD_FPRF_ELIM_VALIDATE). Double-runs the SAME
// op: first the REFERENCE (hint OFF -> FPRF computed) on the live state, snapshotting the FPRs + full
// FPSCR; then it restores the inputs and runs the ELIMINATED form (hint ON -> FPRF skipped), the SHIPPING
// path committed LAST. It then asserts the FPRs and every FPSCR bit OUTSIDE the FPRF field are byte-
// identical between the two runs — the FPRF field is the ONLY thing the elimination is allowed to perturb.
// A divergence in a result register, an exception/rounding bit, or any non-FPRF FPSCR state means a
// mis-applied elimination (eliminating a live FPRF would NOT be caught here directly — that is caught by
// the analyzer's wantsFPRF liveness — but a transform that wrongly touches non-FPRF state IS caught). The
// op writes only FPRs + FPSCR (compares, which also write CR, are excluded at emit via FL_READ_FPRF), so
// snapshotting GPR/CR/etc. is unnecessary; we still snapshot/restore the few input-affecting scalars the
// reference run could mutate so the eliminated run sees identical inputs. write_pc mirrors Interpret.
template <bool write_pc>
[[gnu::cold, gnu::noinline]] s32 CachedInterpreter::InterpretFPRFElimValidate(PowerPC::PowerPCState& ppc_state,
                                                 const InterpretOperands& operands)
{
  const s32 validate_distance = sizeof(AnyCallback) + sizeof(operands);

  if constexpr (write_pc)
  {
    ppc_state.pc = operands.current_pc;
    ppc_state.npc = operands.current_pc + 4;
  }

  // Snapshot all state the op (or the reference run) can perturb, so the eliminated run starts from
  // byte-identical inputs. FPRs and FPSCR are the op's outputs; pc/npc/Exceptions guard the exception
  // accounting some FP handlers touch.
  std::array<PowerPC::PairedSingle, 32> saved_ps;
  std::copy(std::begin(ppc_state.ps), std::end(ppc_state.ps), saved_ps.begin());
  const u32 saved_fpscr = ppc_state.fpscr.Hex;
  const u32 saved_pc = ppc_state.pc;
  const u32 saved_npc = ppc_state.npc;
  const u32 saved_exceptions = ppc_state.Exceptions;

  // REFERENCE RUN: hint OFF -> the genuine FPRF is computed. Capture the resulting FPRs + FPSCR.
  {
    PowerPC::SetDeadFPRFElimHint(false);
    operands.func(operands.interpreter, operands.inst);
  }
  std::array<PowerPC::PairedSingle, 32> ref_ps;
  std::copy(std::begin(ppc_state.ps), std::end(ppc_state.ps), ref_ps.begin());
  const u32 ref_fpscr = ppc_state.fpscr.Hex;

  // Restore to the pre-run state so the eliminated run sees identical inputs.
  std::copy(saved_ps.begin(), saved_ps.end(), std::begin(ppc_state.ps));
  ppc_state.fpscr.Hex = saved_fpscr;
  ppc_state.pc = saved_pc;
  ppc_state.npc = saved_npc;
  ppc_state.Exceptions = saved_exceptions;

  // ELIMINATED RUN — the SHIPPING path, run LAST so its result stays committed. Hint ON -> FPRF skipped.
  {
    const DeadFPRFHintGuard guard;
    operands.func(operands.interpreter, operands.inst);
  }

  // Assert every FPR matches the reference: the eliminated form must NOT perturb any numeric result.
  for (u32 k = 0; k < 32; ++k)
  {
    ASSERT_MSG(DYNA_REC,
               ppc_state.ps[k].ps0 == ref_ps[k].ps0 && ppc_state.ps[k].ps1 == ref_ps[k].ps1,
               "CIR dead-FPRF-elim FPR{} divergence at pc {:#010x} (elim ps0={:#018x} ps1={:#018x} "
               "vs ref ps0={:#018x} ps1={:#018x})",
               k, operands.current_pc, ppc_state.ps[k].ps0, ppc_state.ps[k].ps1, ref_ps[k].ps0,
               ref_ps[k].ps1);
  }
  // Assert every FPSCR bit OUTSIDE the FPRF field matches the reference. FPRF (bits 12-16) is the ONLY
  // field the elimination is allowed to differ on; a divergence in any other bit (exception/rounding/
  // summary) is a mis-applied transform.
  const u32 elim_fpscr = ppc_state.fpscr.Hex;
  ASSERT_MSG(DYNA_REC, (elim_fpscr & ~FPRF_MASK) == (ref_fpscr & ~FPRF_MASK),
             "CIR dead-FPRF-elim non-FPRF FPSCR divergence at pc {:#010x} (elim={:#010x} vs "
             "ref={:#010x}, FPRF_MASK={:#010x})",
             operands.current_pc, elim_fpscr, ref_fpscr, FPRF_MASK);

  return validate_distance;
}

template <bool write_pc>
[[gnu::cold]] s32 CachedInterpreter::InterpretFPRFElimValidate(std::ostream& stream,
                                                 const InterpretOperands& operands)
{
  fmt::print(stream, "InterpretFPRFElimValidate at PC={:#010x}\n", operands.current_pc);
  return sizeof(AnyCallback) + sizeof(operands);
}

s32 CachedInterpreter::HLEFunction(PowerPC::PowerPCState& ppc_state,
                                   const HLEFunctionOperands& operands)
{
  const auto& [system, current_pc, hook_index] = operands;
  ppc_state.pc = current_pc;
  HLE::Execute(Core::CPUThreadGuard{system}, current_pc, hook_index);
  return sizeof(AnyCallback) + sizeof(operands);
}

s32 CachedInterpreter::WriteBrokenBlockNPC(PowerPC::PowerPCState& ppc_state,
                                           const WriteBrokenBlockNPCOperands& operands)
{
  const auto& [current_pc] = operands;
  ppc_state.npc = current_pc;
  return sizeof(AnyCallback) + sizeof(operands);
}

s32 CachedInterpreter::CheckFPU(PowerPC::PowerPCState& ppc_state, const CheckHaltOperands& operands)
{
  const auto& [power_pc, current_pc, downcount] = operands;
  if (!ppc_state.msr.FP)
  {
    ppc_state.pc = current_pc;
    ppc_state.downcount -= downcount;
    ppc_state.Exceptions |= EXCEPTION_FPU_UNAVAILABLE;
    power_pc.CheckExceptions();
    return 0;
  }
  return sizeof(AnyCallback) + sizeof(operands);
}

s32 CachedInterpreter::CheckBreakpoint(PowerPC::PowerPCState& ppc_state,
                                       const CheckHaltOperands& operands)
{
  const auto& [power_pc, current_pc, downcount] = operands;
  ppc_state.pc = current_pc;
  if (power_pc.CheckAndHandleBreakPoints())
  {
    // Accessing PowerPCState through power_pc instead of ppc_state produces better assembly.
    power_pc.GetPPCState().downcount -= downcount;
    return 0;
  }
  return sizeof(AnyCallback) + sizeof(operands);
}

s32 CachedInterpreter::CheckIdle(PowerPC::PowerPCState& ppc_state,
                                 const CheckIdleOperands& operands)
{
  const auto& [core_timing, idle_pc] = operands;
  if (ppc_state.npc == idle_pc)
  {
    s_slice_idled = true;
    core_timing.Idle();
  }
  return sizeof(AnyCallback) + sizeof(operands);
}

// Fast-forward CTR-only tight idle loops: when at the loop branch PC, force loop exit and yield.
s32 CachedInterpreter::FastForwardCtrIdle(PowerPC::PowerPCState& ppc_state,
                                          const CheckCtrIdleOperands& operands)
{
  const auto& [core_timing, idle_pc, fallthrough_pc] = operands;
  if (ppc_state.npc == idle_pc)
  {
    s_slice_idled = true;
    // Force CTR exhaustion and take the fallthrough.
    CTR(ppc_state) = 0;
    ppc_state.pc = idle_pc;
    ppc_state.npc = fallthrough_pc;
    core_timing.Idle();
  }
  return sizeof(AnyCallback) + sizeof(operands);
}

// iCube: counted-store-loop (memset) fast-path handler (MAIN_CIR_STORE_LOOP_FF). Emitted alongside the
// recognized loop's records, BEFORE the first stb. Runs once on the first dispatch into the block. Bulk-
// fills the first (count-1) strides directly into host RAM after a per-page RAM-not-MMIO contiguity
// guard over the WHOLE filled range, then leaves exactly one iteration (CTR=1, rB at base+(count-1)*M)
// for the real stb/addi/bdnz records to execute — so the final store goes through the genuine faulting
// path and rB/CTR/npc/downcount end EXACTLY as the unfused loop. On ANY guard failure (range not
// contiguous normal RAM, count<=1, overflow) it bails (returns the normal record distance) and the real
// per-store loop runs unchanged, which correctly handles MMIO + per-store faults + CTR-underflow.
namespace
{
// Per-page translation guard: resolve a host pointer for the ENTIRE guest range [base, base+total) and
// require it to be contiguous normal RAM. Walks every page boundary (a guest-virtually contiguous range
// can map to physically discontiguous pages), translating each via MMU::GetTranslatedAddress (which
// honors MSR.DR / BAT / page tables), requiring physical contiguity, then resolving the single host
// pointer for the physical base with a panic-free region pre-check before GetPointerForRange (which
// PanicAlerts on a bad/oversized address). Returns nullptr on ANY failure (MMIO, unmapped, page-cross
// out of RAM, non-contiguous) => caller bails to the per-store records. total must be >= 1.
static u8* ResolveContiguousRamRange(PowerPC::MMU& mmu, Memory::MemoryManager& memory, u32 base,
                                     u32 total)
{
  constexpr u32 kPageSize = 0x1000;  // 4 KiB; conservative page granularity for the contiguity walk.

  // Translate the first byte. nullopt => not mapped for data access (or faults) => bail.
  const std::optional<u32> first_phys_opt = mmu.GetTranslatedAddress(base);
  if (!first_phys_opt)
    return nullptr;
  const u32 first_phys = *first_phys_opt;

  // Walk each subsequent page start, requiring physical contiguity with the first page.
  const u32 last = base + (total - 1);  // inclusive; total>=1 so no underflow
  // Guard against a wrapped range (base + total overflowing the 32-bit guest space).
  if (last < base)
    return nullptr;
  for (u32 page_base = (base & ~(kPageSize - 1)) + kPageSize; page_base != 0 && page_base <= last;
       page_base += kPageSize)
  {
    const std::optional<u32> phys_opt = mmu.GetTranslatedAddress(page_base);
    if (!phys_opt)
      return nullptr;
    // Physical address of this page must equal first_phys + (page_base - base-rounded). Compute the
    // expected physical for page_base relative to the first translated byte.
    const u32 expected_phys = first_phys + (page_base - base);
    if (*phys_opt != expected_phys)
      return nullptr;  // virtually contiguous but physically discontiguous => not safe to bulk-fill
  }

  // Panic-free region pre-check on the PHYSICAL base (mirror GetSpanForAddress's region math without its
  // panic-on-miss), requiring the full [first_phys, first_phys+total) to fit inside ONE normal-RAM
  // region (MEM1 or EXRAM). This is what excludes MMIO (e.g. the GX FIFO at 0xCC008000) and any range
  // straddling a region tail — neither reaches the RAM branches below.
  const u32 masked = first_phys & 0x3FFFFFFFu;
  const u32 ram_real = memory.GetRamSizeReal();
  bool in_ram = false;
  if (ram_real >= total && masked <= ram_real - total)
  {
    in_ram = true;  // wholly inside MEM1
  }
  else if ((masked >> 28) == 0x1u)
  {
    const u32 exram_real = memory.GetExRamSizeReal();
    const u32 exoff = masked & memory.GetExRamMask();
    if (exram_real >= total && exoff <= exram_real - total)
      in_ram = true;  // wholly inside EXRAM
  }
  if (!in_ram)
    return nullptr;

  // Safe now: the range is validated to fit one region, so GetPointerForRange will not panic.
  return memory.GetPointerForRange(first_phys, total);
}
}  // namespace

[[gnu::noinline]] s32 CachedInterpreter::StoreLoopFill(PowerPC::PowerPCState& ppc_state,
                                     const StoreLoopFillOperands& operands)
{
  const auto& [interpreter, reg_s, reg_b, stride, current_pc, per_iter_cycles, elem_size,
               first_offset] = operands;
  const s32 normal_distance = sizeof(AnyCallback) + sizeof(operands);

  const u32 count = CTR(ppc_state);
  if (count <= 1 || ppc_state.msr.LE)
    return normal_distance;

  const u32 bulk_count = count - 1;  // iterations we bulk-fill; the records run the last one.
  if (stride != 0 && bulk_count > (0xFFFFFFFFu / stride))
    return normal_distance;
  if (per_iter_cycles != 0 && bulk_count > (0x3FFFFFFFu / per_iter_cycles))
    return normal_distance;
  const u32 total = bulk_count * stride;
  if (total == 0 || (!s_store_loop_ff_validate && total < 32u))
    return normal_distance;

  const u32 base = ppc_state.gpr[reg_b];
  const u32 fill_start = base + static_cast<u32>(s32{first_offset});
  if (first_offset > 0 && fill_start < base)
    return normal_distance;
  if (elem_size == 4 && (fill_start & 3u) != 0)
    return normal_distance;

  const u32 word_val = ppc_state.gpr[reg_s];
  const u8 byte_val = static_cast<u8>(word_val & 0xFFu);

  PowerPC::MMU* const mmu = s_store_loop_mmu;
  Memory::MemoryManager* const memory = s_store_loop_memory;
  JitInterface* const jit = s_store_loop_jit;
  if (!mmu || !memory || !jit)
    return normal_distance;

  u8* const host = ResolveContiguousRamRange(*mmu, *memory, fill_start, total);
  if (host == nullptr)
    return normal_distance;

  const auto apply_fill = [&]() {
    if (elem_size == 1)
    {
      std::memset(host, byte_val, total);
    }
    else
    {
      const u32 be_word = Common::swap32(word_val);
      const u8 b0 = static_cast<u8>(be_word & 0xFFu);
      if (be_word == 0x01010101u * static_cast<u32>(b0))
      {
        std::memset(host, b0, total);
      }
      else
      {
        for (u32 off = 0; off < total; off += 4)
          std::memcpy(host + off, &be_word, sizeof(be_word));
      }
    }
  };

  if (s_store_loop_ff_validate) [[unlikely]]
  {
    std::vector<u8> before(total);
    std::memcpy(before.data(), host, total);

    u32 ref_addr = fill_start;
    for (u32 off = 0; off < total; off += elem_size)
    {
      if (elem_size == 1)
        mmu->Write<u8>(byte_val, ref_addr + off);
      else
        mmu->Write<u32>(word_val, ref_addr + off);
    }
    std::vector<u8> ref_range(total);
    std::memcpy(ref_range.data(), host, total);
    std::memcpy(host, before.data(), total);

    apply_fill();

    ASSERT_MSG(DYNA_REC, std::memcmp(host, ref_range.data(), total) == 0,
               "CIR store-loop validate: bulk range mismatch at pc {:#010x} (base {:#010x} total {})",
               current_pc, fill_start, total);
  }
  else
  {
    apply_fill();
  }

  jit->InvalidateICache(fill_start, total, true);

  ppc_state.gpr[reg_b] = base + total;  // base + (count-1)*stride
  CTR(ppc_state) = 1;
  ppc_state.downcount -= static_cast<s32>(bulk_count * per_iter_cycles);
  s_store_ff_hits.fetch_add(1, std::memory_order_relaxed);
  s_store_ff_iters.fetch_add(bulk_count, std::memory_order_relaxed);

  return normal_distance;
}

[[gnu::cold]] s32 CachedInterpreter::StoreLoopFill(std::ostream& stream, const StoreLoopFillOperands& operands)
{
  fmt::print(stream, "StoreLoopFill(rS=r{}, rB=r{}, stride={}, elem={}, off={}) at PC={:#010x}\n",
             operands.reg_s, operands.reg_b, operands.stride, operands.elem_size,
             operands.first_offset, operands.current_pc);
  return sizeof(AnyCallback) + sizeof(operands);
}

[[gnu::noinline]] s32 CachedInterpreter::CopyLoopFast(PowerPC::PowerPCState& ppc_state,
                                    const CopyLoopFastOperands& operands)
{
  const u32 stride = operands.stride;
  const u32 per_iter_cycles = operands.per_iter_cycles;
  const u16 elem_size = operands.elem_size;
  const s16 first_offset = operands.first_offset;
  const u32 reg_src = operands.reg_src;
  const u32 reg_dst = operands.reg_dst;
  const u8 counter_reg = operands.counter_reg;
  const s32 normal_distance = sizeof(AnyCallback) + sizeof(operands);

  const u32 count = (counter_reg == 0xFF) ? CTR(ppc_state) : ppc_state.gpr[counter_reg];
  if (count <= 1 || ppc_state.msr.LE)
    return normal_distance;
  if (elem_size == 8 && !ppc_state.msr.FP)
    return normal_distance;

  const u32 bulk_count = count - 1;
  if (stride != 0 && bulk_count > (0xFFFFFFFFu / stride))
    return normal_distance;
  if (per_iter_cycles != 0 && bulk_count > (0x3FFFFFFFu / per_iter_cycles))
    return normal_distance;
  const u32 total = bulk_count * stride;
  if (total < 32u)
    return normal_distance;

  const u32 src_base = ppc_state.gpr[reg_src];
  const u32 dst_base = ppc_state.gpr[reg_dst];
  const u32 src_start = src_base + static_cast<u32>(s32{first_offset});
  const u32 dst_start = dst_base + static_cast<u32>(s32{first_offset});
  if (first_offset > 0 && (src_start < src_base || dst_start < dst_base))
    return normal_distance;
  if (elem_size == 8 && (((src_start | dst_start) & 7u) != 0))
    return normal_distance;

  // Reject any guest-address overlap (including wraparound).
  if (src_start + total < src_start || dst_start + total < dst_start)
    return normal_distance;
  if (src_start < dst_start + total && dst_start < src_start + total)
    return normal_distance;

  PowerPC::MMU* const mmu = s_store_loop_mmu;
  Memory::MemoryManager* const memory = s_store_loop_memory;
  JitInterface* const jit = s_store_loop_jit;
  if (!mmu || !memory || !jit)
    return normal_distance;

  u8* const src_host = ResolveContiguousRamRange(*mmu, *memory, src_start, total);
  if (src_host == nullptr)
    return normal_distance;
  u8* const dst_host = ResolveContiguousRamRange(*mmu, *memory, dst_start, total);
  if (dst_host == nullptr)
    return normal_distance;

  // Reject host-pointer overlap (e.g. cached vs uncached RAM mirrors aliasing the same physical RAM).
  const auto src_addr = reinterpret_cast<std::uintptr_t>(src_host);
  const auto dst_addr = reinterpret_cast<std::uintptr_t>(dst_host);
  if (src_addr < dst_addr + total && dst_addr < src_addr + total)
    return normal_distance;

  std::memcpy(dst_host, src_host, total);
  jit->InvalidateICache(dst_start, total, true);

  ppc_state.gpr[reg_src] = src_base + total;
  ppc_state.gpr[reg_dst] = dst_base + total;
  if (counter_reg == 0xFF)
    CTR(ppc_state) = 1;
  else
    ppc_state.gpr[counter_reg] = 1;
  ppc_state.downcount -= static_cast<s32>(bulk_count * per_iter_cycles);
  s_copy_ff_hits.fetch_add(1, std::memory_order_relaxed);
  s_copy_ff_iters.fetch_add(bulk_count, std::memory_order_relaxed);

  return normal_distance;
}

[[gnu::cold]] s32 CachedInterpreter::CopyLoopFast(std::ostream& stream, const CopyLoopFastOperands& operands)
{
  fmt::print(stream,
             "CopyLoopFast(rSrc=r{}, rDst=r{}, cnt={}, stride={}, elem={}, off={}) at PC={:#010x}\n",
             operands.reg_src, operands.reg_dst, operands.counter_reg, operands.stride,
             operands.elem_size, operands.first_offset, operands.current_pc);
  return sizeof(AnyCallback) + sizeof(operands);
}

[[gnu::noinline]] s32 CachedInterpreter::CacheLoopFlush(PowerPC::PowerPCState& ppc_state,
                                      const CacheLoopFlushOperands& operands)
{
  using CacheOp = CacheLoopFlushOperands::CacheOp;
  const auto& [kind, reg_b, stride, current_pc, per_iter_cycles] = operands;
  const s32 normal_distance = sizeof(AnyCallback) + sizeof(operands);

  // --- !m_enable_dcache gate (load-bearing): on the App-Store jitless config dcbf/dcbi/dcbst do NOTHING
  // but call JitInterface::InvalidateICacheLine(EA) and return (Interpreter_LoadStore.cpp). That is the
  // entire effect we fast-forward. When dcache emulation is ON, the same ops do a real D-cache
  // flush/invalidate via the MMU — NOT idempotent, NOT a pure ICache invalidate — so we MUST NOT
  // fast-forward; bail to the records (CTR untouched => the real loop runs exactly as unfused). ---
  if (ppc_state.m_enable_dcache)
    return normal_distance;

  // --- dcbi privilege gate: dcbi is a supervisor instruction. In user mode (msr.PR set) the real op
  // raises a PrivilegedInstruction program exception BEFORE touching the cache (Interpreter::dcbi). We
  // do not reproduce that fault here; bail to the records so the genuine dcbi raises it. dcbf/dcbst are
  // unprivileged, so they are unaffected by PR. ---
  if (kind == CacheOp::Dcbi && ppc_state.msr.PR)
    return normal_distance;

  const u32 count = CTR(ppc_state);
  // count <= 1: nothing to fast-forward (the single real iteration does everything; count==0 underflows
  // to a 2^32-iteration loop on real hardware, which we deliberately do NOT optimize). Bail to records.
  if (count <= 1)
    return normal_distance;

  JitInterface* const jit = s_cache_loop_jit;
  if (!jit)  // handle only set when the feature is on; defensive
    return normal_distance;

  const u32 bulk_count = count - 1;  // iterations we fast-forward; the records run the last one.
  // Overflow guard on the byte span (32-bit guest space) and downcount delta (s32).
  if (stride != 0 && bulk_count > (0xFFFFFFFFu / stride))
    return normal_distance;
  if (per_iter_cycles != 0 && bulk_count > (0x3FFFFFFFu / per_iter_cycles))
    return normal_distance;

  // rA==0 form guaranteed by the recognizer => EA == gpr[reg_b], and line i is gpr[reg_b] + i*stride.
  const u32 base = ppc_state.gpr[reg_b];
  // O(1) range invalidation for canonical 32-byte stride non-wrapping loops (DCFlushRange /
  // DCInvalidateRange); falls back to per-line calls for non-32-byte strides or 32-bit wrap.
  const auto invalidate_bulk_lines = [&]() {
    if (stride == 32u && (base & ~0x1Fu) <= (0xFFFFFFFFu - (bulk_count * 32u)))
    {
      jit->InvalidateICacheLines(base, bulk_count);
    }
    else
    {
      for (u32 i = 0; i < bulk_count; ++i)
        jit->InvalidateICacheLine(base + i * stride);
    }
  };

  // --- Validate twin (MAIN_CIR_CACHE_LOOP_FF_VALIDATE): run a REAL per-line reference loop (invalidate
  // each line + advance the base) as the authoritative reference, capture (base, CTR, Exceptions),
  // restore base+CTR, run the fast-forward path, and ASSERT they match. ICache invalidation is
  // idempotent, so double-running the lines is safe (no memory is written) — no snapshot needed beyond
  // the three architectural values the loop touches. ---
  if (s_cache_loop_ff_validate) [[unlikely]]
  {
    const u32 saved_ctr = CTR(ppc_state);
    const u32 saved_base = ppc_state.gpr[reg_b];
    const u32 saved_exceptions = ppc_state.Exceptions;

    // Reference: emulate bulk_count iterations of "dcbX(EA) ; rB += stride" via the real per-line call.
    u32 ref_b = base;
    for (u32 it = 0; it < bulk_count; ++it)
    {
      jit->InvalidateICacheLine(ref_b);  // EA == gpr[rB] (rA==0); same call dcbf/dcbi/dcbst make
      ref_b += stride;
    }
    const u32 ref_exceptions = ppc_state.Exceptions;  // InvalidateICacheLine raises none, but capture it

    // Restore the architectural values the fast path will commit, then run the fast path below.
    CTR(ppc_state) = saved_ctr;
    ppc_state.gpr[reg_b] = saved_base;
    (void)saved_exceptions;

    // Fast path (the SHIPPING path, committed last).
    invalidate_bulk_lines();

    ASSERT_MSG(DYNA_REC, ref_b == (base + bulk_count * stride),
               "CIR cache-loop validate: base mismatch at pc {:#010x} (ref {:#010x} vs fast {:#010x})",
               current_pc, ref_b, base + bulk_count * stride);
    ASSERT_MSG(DYNA_REC, ppc_state.Exceptions == ref_exceptions,
               "CIR cache-loop validate: Exceptions mismatch at pc {:#010x} ({:#x} vs {:#x})",
               current_pc, ppc_state.Exceptions, ref_exceptions);
    // CTR is set to 1 below by both paths deterministically; assert the pre-commit value still reads as
    // the loop-entry count (the fast path has not yet written CTR=1 here), matching the enumerated
    // (base, CTR, Exceptions) check. The reference loop does not decrement CTR (it only invalidates +
    // advances rB), so CTR is still saved_ctr at this point.
    ASSERT_MSG(DYNA_REC, CTR(ppc_state) == saved_ctr,
               "CIR cache-loop validate: CTR mismatch at pc {:#010x} ({} vs {})", current_pc,
               CTR(ppc_state), saved_ctr);
  }
  else
  {
    invalidate_bulk_lines();
  }

  // --- Exact post-state: rB advanced by the fast-forwarded strides; leave CTR=1 so the real bdnz
  // decrements 1->0 and exits after the records run the FINAL iteration; reconcile downcount for the
  // skipped iterations (the records' EndBlock charges the final one). pc/npc are NOT written here (this
  // is not a terminal; write_pc is always false for this callback) — the records' dcbX/addi/bdnz set
  // npc. ---
  ppc_state.gpr[reg_b] = base + bulk_count * stride;  // base + (count-1)*stride
  CTR(ppc_state) = 1;
  ppc_state.downcount -= static_cast<s32>(bulk_count * per_iter_cycles);

  return normal_distance;
}

[[gnu::cold]] s32 CachedInterpreter::CacheLoopFlush(std::ostream& stream, const CacheLoopFlushOperands& operands)
{
  const char* name = operands.kind == CacheLoopFlushOperands::CacheOp::Dcbi ?
                         "dcbi" :
                         (operands.kind == CacheLoopFlushOperands::CacheOp::Dcbst ? "dcbst" : "dcbf");
  fmt::print(stream, "CacheLoopFlush({} rB=r{}, stride={}) at PC={:#010x}\n", name, operands.reg_b,
             operands.stride, operands.current_pc);
  return sizeof(AnyCallback) + sizeof(operands);
}

bool CachedInterpreter::HandleFunctionHooking(u32 address)
{
  // CachedInterpreter inherits from JitBase and is considered a JIT by relevant code.
  // (see JitInterface and how m_mode is set within PowerPC.cpp)
  const auto result = HLE::TryReplaceFunction(m_ppc_symbol_db, address, PowerPC::CoreMode::JIT);
  if (!result)
    return false;

  Write(HLEFunction, {m_system, address, result.hook_index});

  if (result.type != HLE::HookType::Replace)
    return false;

  js.downcountAmount += js.st.numCycles;
  WriteEndBlock();
  return true;
}

[[gnu::cold]] void CachedInterpreter::WriteEndBlock(u32 link_target, bool dyn_linkable, bool always_taken,
                                      int merged_terminal, u32 lr_value, u32 exit_kind)
{
  // iCube: linkable IFF all hold: feature on; not profiling (the link trampoline is unprofiled);
  // not debugging (breakpoints/stepping must round-trip the dispatcher so a single ExecuteOneBlock
  // never runs a whole chain past a breakpoint); and the terminal is a STATIC direct branch
  // (link_target != UINT32_MAX). The last gate is the EE/MSR-safety invariant: only bx/bcx set a real
  // op.branchTo (PPCAnalyst.cpp), so sc/rfi/bclr/bcctr/broken-block/HLE-replace (all UINT32_MAX or
  // never passing a target) are excluded and keep their plain EndBlock — we never link past a terminal
  // that can change MSR/feature_flags or toggle EE without the dispatcher getting a turn.
  // iCube: a blr/bctr terminal (dyn_linkable) gets the same trampoline with expected_pc = UINT32_MAX
  // (the static edge never matches) purely for its dynamic inline cache; no LinkData is recorded
  // for it, so the upstream linker never sees it.
  const bool link_ok = s_block_linking && !IsProfilingEnabled() && !IsDebuggingEnabled();
  const bool linkable = link_ok && link_target != 0xFFFFFFFF;
  const bool dyn_only = link_ok && s_dyn_linking && dyn_linkable && !linkable;

  if (!linkable && !dyn_only)
  {
    // iCube: 4th field is the block ENTRY PC (js.blockStart) for the hot-block profiler. Written
    // unconditionally (the slot was formerly anonymous padding); zero layout/size delta.
    if (IsProfilingEnabled())
    {
      Write(EndBlock<true>,
            {{js.downcountAmount, js.numLoadStoreInst, js.numFloatingPointInst, js.blockStart},
             js.curBlock->profile_data.get()});
    }
    else
    {
      // Chain-capable (always returns 0), so the terminal before it falls straight in.
      const EndBlockOperands<false> operands = {js.downcountAmount, js.numLoadStoreInst,
                                                js.numFloatingPointInst, js.blockStart};
      WriteChainable(AnyCallback{EndBlockChained}, &operands, sizeof(operands), true);
    }
    return;
  }

  // Emit the link trampoline. rel starts at 0 (unlinked); the upstream machinery patches it via
  // CachedInterpreterBlockCache::WriteLinkBlock once the target block exists, and clears it back to 0
  // on UnlinkBlock/DestroyBlock. expected_pc is the static target; npc must equal it at runtime to
  // follow the link.
  LinkBlockOperands operands{};
  operands.downcount = js.downcountAmount;
  operands.expected_pc = link_target;
  operands.lr_value = lr_value;
  operands.feature_flags = static_cast<u32>(js.curBlock->feature_flags);
  operands.num_load_stores = js.numLoadStoreInst;
  operands.num_fp_inst = js.numFloatingPointInst;
  operands.entry_pc = js.blockStart;
  operands.exit_kind = exit_kind;
  // exitPtrs must point at the AnyCallback slot (start of this callback), so WriteLinkBlock can
  // compute rel = dest->normalEntry - exitPtrs and LinkBlock recovers the same callback_site.
  u8* const callback_site = GetWritableCodePtr();
  // Chain-capable so the terminal before it falls straight in; it has no chaining variant of its own
  // (its successor is chosen at run time), hence the empty patch.
  const int edge = dyn_only ? 2 : (always_taken ? 1 : 0);
  // The perfmon state is a block-cache feature flag (PowerPC::MMCRUpdated), like the JITs' jo use.
  // Require downcount > 0 for the uninstrumented fast path so slice exhaustion strictly bounds hops.
  const bool instrumented = s_link_instrumented || js.downcountAmount == 0 ||
                            (js.curBlock->feature_flags & FEATURE_FLAG_PERFMON) != 0;
  const AnyCallback link = GetLinkBlockCallback(edge, s_chain_links, instrumented, merged_terminal);
  ASSERT_MSG(DYNA_REC, link != nullptr, "No LinkBlock form for edge {} terminal {}", edge,
             merged_terminal);
  WriteChainable(link, &operands, sizeof(operands), true);
  if (dyn_only || HasWriteFailed())
    return;

  // Record the exit so the upstream linker (FinalizeBlock(block_link) -> LinkBlock -> LinkBlockExits)
  // patches operands.static_edge directly, and DestroyBlock -> UnlinkBlock clears it on invalidation.
  JitBlock::LinkData ld{};
  ld.exitPtrs = callback_site + sizeof(AnyCallback) + offsetof(LinkBlockOperands, static_edge);
#ifdef _M_ARM_64
  ld.exitFarcode = nullptr;
#endif
  ld.exitAddress = link_target;
  ld.linkStatus = false;
  ld.call = false;
  js.curBlock->linkData.push_back(ld);
}

bool CachedInterpreter::SetEmitterStateToFreeCodeRegion()
{
  const auto free = m_free_ranges.by_size_begin();
  if (free == m_free_ranges.by_size_end())
  {
    WARN_LOG_FMT(DYNA_REC, "Failed to find free memory region in code region.");
    return false;
  }
  SetCodePtr(free.from(), free.to());
  return true;
}

void CachedInterpreter::FreeRanges()
{
  // iCube: this is the moment destroyed tape becomes REUSABLE, and a pending dynamic-link fill may
  // still point into it. A block can be invalidated while it is running (icbi / REL loading in Wii
  // titles and GoldenEye: Rogue Agent); it then runs on to its own LinkBlock, misses (its links were
  // cleared) and publishes s_dyn_fill_slot INSIDE its already-destroyed tape, after DestroyBlock's
  // generation bump. The next Jit() would hand that tape to a new block and the fill in
  // ExecuteOneBlock would then write dyn_pc / dyn_flags / dyn_rel over the new block's records:
  // a callback slot whose upper half is a guest pc, i.e. a jump to garbage. Drop the pending fill
  // (and every cached dynamic link) before any range is reused.
  if (!m_block_cache.GetRangesToFree().empty())
    BumpDynLinkGeneration();
  for (const auto& [from, to] : m_block_cache.GetRangesToFree())
    m_free_ranges.insert(from, to);
  m_block_cache.ClearRangesToFree();
}

void CachedInterpreter::ResetFreeMemoryRanges()
{
  m_free_ranges.clear();
  m_free_ranges.insert(region, region + region_size);
}

[[gnu::cold]] void CachedInterpreter::Jit(u32 em_address)
{
  Jit(em_address, true);
}

[[gnu::cold]] void CachedInterpreter::Jit(u32 em_address, bool clear_cache_and_retry_on_failure)
{
  if (IsAlmostFull() || SConfig::GetInstance().bJITNoBlockCache)
  {
    ClearCache();
  }
  FreeRanges();

  // iCube: long blocks. Off while debugging so every branch still round-trips the dispatcher
  // (breakpoints / stepping), exactly like the JITs' SetOptimizationEnabled.
  if (s_long_blocks && !IsDebuggingEnabled())
  {
    analyzer.SetOption(PPCAnalyst::PPCAnalyzer::OPTION_CONDITIONAL_CONTINUE);
    analyzer.SetOption(PPCAnalyst::PPCAnalyzer::OPTION_BRANCH_FOLLOW);
  }
  else
  {
    analyzer.ClearOption(PPCAnalyst::PPCAnalyzer::OPTION_CONDITIONAL_CONTINUE);
    analyzer.ClearOption(PPCAnalyst::PPCAnalyzer::OPTION_BRANCH_FOLLOW);
  }
  const u32 nextPC =
      analyzer.Analyze(em_address, &code_block, &m_code_buffer, m_code_buffer.size());
  if (code_block.m_memory_exception)
  {
    // Address of instruction could not be translated
    m_ppc_state.npc = nextPC;
    m_ppc_state.Exceptions |= EXCEPTION_ISI;
    m_system.GetPowerPC().CheckExceptions();
    WARN_LOG_FMT(POWERPC, "ISI exception at {:#010x}", nextPC);
    return;
  }

  if (SetEmitterStateToFreeCodeRegion())
  {
    JitBlock* b = m_block_cache.AllocateBlock(em_address);
    b->normalEntry = b->near_begin = GetWritableCodePtr();

    if (DoJit(em_address, b, nextPC))
    {
      // Record what memory region was used so we know what to free if this block gets invalidated.
      b->near_end = GetWritableCodePtr();
      b->far_begin = b->far_end = nullptr;

      // Mark the memory region that this code block uses in the RangeSizeSet.
      if (b->near_begin != b->near_end)
        m_free_ranges.erase(b->near_begin, b->near_end);

      m_block_cache.FinalizeBlock(*b, jo.enableBlocklink, code_block, m_code_buffer);

#ifdef JIT_LOG_GENERATED_CODE
      LogGeneratedCode();
#endif

      return;
    }
  }

  if (clear_cache_and_retry_on_failure)
  {
    WARN_LOG_FMT(DYNA_REC, "flushing code caches, please report if this happens a lot");
    ClearCache();
    Jit(em_address, false);
    return;
  }

  PanicAlertFmtT("JIT failed to find code space after a cache clear. This should never happen. "
                 "Please report this incident on the bug tracker. Dolphin will now exit.");
  std::exit(-1);
}

[[gnu::cold]] bool CachedInterpreter::DoJit(u32 em_address, JitBlock* b, u32 nextPC)
{
  js.blockStart = em_address;
  js.firstFPInstructionFound = false;
  js.fifoBytesSinceCheck = 0;
  js.downcountAmount = 0;
  js.numLoadStoreInst = 0;
  js.numFloatingPointInst = 0;
  // iCube: a chain of records never reaches back into the previous block's tape.
  ResetChain();
  js.curBlock = b;

  auto& interpreter = m_system.GetInterpreter();
  auto& power_pc = m_system.GetPowerPC();
  auto& cpu = m_system.GetCPU();
  auto& breakpoints = power_pc.GetBreakPoints();

  if (IsProfilingEnabled())
    Write(StartProfiledBlock, {js.curBlock->profile_data.get()});

  // iCube: counted-store-loop (memset) fast-path recognition (MAIN_CIR_STORE_LOOP_FF, default OFF).
  // Scan the WHOLE built block once for the exact "M*stb + addi + bdnz self-loop" shape. On match,
  // before emitting the first stb record we emit a StoreLoopFill callback ALONGSIDE the unchanged
  // records (emit-alongside, like FastForwardCtrIdle). The records are kept verbatim, so a runtime guard
  // failure (range not contiguous normal RAM) or count==0 just runs the real loop. When OFF, the
  // recognizer never runs and nothing is emitted -> byte-identical to baseline. We disable the fast path
  // when debugging is on (the records must stay singly-steppable / breakpointable) — the callback would
  // bulk-fill across instruction boundaries a breakpoint inside the loop could otherwise catch.
  // The bulk fill writes host RAM directly, so like the direct-pointer load/stores it must stay off
  // when stores have to be observed (memchecks / MMU mode) or go through the emulated d-cache.
  // iCube: with long blocks the loop's bdnz is no longer the last instruction of the block, so the
  // loop recognizers look at the block up to and including its FIRST branch. Both fast paths leave the
  // records in place and let them run the final iteration, whose not-taken bdnz then simply carries
  // on into the rest of the block.
  u32 loop_prefix_len = code_block.m_num_instructions;
  bool loop_prefix_has_skip = false;
  for (u32 k = 0; k < code_block.m_num_instructions; ++k)
  {
    if (m_code_buffer[k].skip)
      loop_prefix_has_skip = true;
    if (m_code_buffer[k].canEndBlock)
    {
      loop_prefix_len = k + 1;
      break;
    }
  }
  StoreLoopMatch store_loop;
  CopyLoopMatch copy_loop;
  u32 store_loop_per_iter = 0;
  u32 copy_loop_per_iter = 0;
  if (s_store_loop_ff && !loop_prefix_has_skip && !IsDebuggingEnabled() && !jo.memcheck &&
      !m_ppc_state.m_enable_dcache)
  {
    store_loop = RecognizeStoreLoop(m_code_buffer.data(), loop_prefix_len, js.blockStart);
    if (store_loop.matched)
    {
      for (u32 k = 0; k < loop_prefix_len; ++k)
        store_loop_per_iter += m_code_buffer[k].opinfo->num_cycles;
    }
    else if (!s_store_loop_ff_validate)
    {
      copy_loop = RecognizeCopyLoop(m_code_buffer.data(), loop_prefix_len, js.blockStart);
      if (copy_loop.matched)
      {
        for (u32 k = 0; k < loop_prefix_len; ++k)
          copy_loop_per_iter += m_code_buffer[k].opinfo->num_cycles;
      }
    }
  }

  // iCube: cache-management loop fast-forward recognition (MAIN_CIR_CACHE_LOOP_FF, default OFF). Scan the
  // WHOLE built block once for the exact "dcbX 0,rB + addi rB,rB,STRIDE + bdnz self-loop" shape. On
  // match, before emitting the first dcbX record we emit a CacheLoopFlush callback ALONGSIDE the
  // unchanged records (emit-alongside, exactly like StoreLoopFill). The records are kept verbatim, so a
  // runtime guard failure (m_enable_dcache on, dcbi while msr.PR, or count<=1) just runs the real loop.
  // When OFF, the recognizer never runs and nothing is emitted -> byte-identical to baseline. Disabled
  // when debugging is on (the records must stay singly-steppable / breakpointable) — the callback would
  // fast-forward across instruction boundaries a breakpoint inside the loop could otherwise catch. The
  // store-loop and cache-loop shapes are mutually exclusive (stb vs dcbX), so at most one matches.
  CacheLoopMatch cache_loop;
  u32 cache_loop_per_iter = 0;
  if (s_cache_loop_ff && !loop_prefix_has_skip && !IsDebuggingEnabled())
  {
    cache_loop = RecognizeCacheLoop(m_code_buffer.data(), loop_prefix_len, js.blockStart);
    if (cache_loop.matched)
    {
      // per-iteration emulated cycles = sum of every op's num_cycles (== js.downcountAmount at the bdnz,
      // which the normal path charges once per dispatch == once per loop iteration).
      for (u32 k = 0; k < loop_prefix_len; ++k)
        cache_loop_per_iter += m_code_buffer[k].opinfo->num_cycles;
      // Log ONCE that only this exact shape is covered.
      static bool logged_once = false;
      if (!logged_once)
      {
        logged_once = true;
        INFO_LOG_FMT(DYNA_REC,
                     "iCube CIR cache-loop fast-path: recognized per-line cache-invalidation loop at "
                     "{:#010x} (stride={}, rB=r{}); only this exact dcbX+addi+bdnz shape is covered.",
                     js.blockStart, cache_loop.stride, cache_loop.reg_b);
      }
    }
  }

  // iCube / RewindBox CIR+: track the last 1-2 micro-op records and trailing epilogue record so
  // a block-ending bc or blr can rewind and fold them into one leaf super-record.
  u8* prev_micro_record = nullptr;
  MicroOp prev_micro{};
  u8* last_micro_record = nullptr;
  MicroOp last_micro{};
  u32 last_micro_index = 0;
  u8* last_epilogue_record = nullptr;
  StackFrameOpOperands last_epilogue_ops{};
  u32 last_epilogue_index = 0;

  // RewindBox CIR+: track FPRs proven to hold IEEE-754 single-precision values converted to double
  // (bits 0..28 == 0), so fmulsx/fmaddsx/fmsubsx/fnmaddsx/fnmsubsx can skip CI_Force25BitNormalBits
  // on inst.FC (identical math, avoids GPR<->FPR domain crossing).
  u32 single_fpr_mask = 0;
  auto update_single_fpr_mask = [&](const PPCAnalyst::CodeOp& c) {
    if (c.skip)
      return;
    if (c.canEndBlock)
    {
      single_fpr_mask = 0;
      return;
    }
    const u32 opcd = c.inst.OPCD;
    const u32 subop5 = (c.inst.hex >> 1) & 0x1Fu;
    const u32 subop6 = c.inst.SUBOP6;
    const u32 subop10 = c.inst.SUBOP10;
    if (opcd == 48 || opcd == 49 || opcd == 56 || opcd == 57)  // lfs/lfsu/psq_l/psq_lu
    {
      single_fpr_mask |= (1u << c.inst.FD);
      return;
    }
    if (opcd == 50 || opcd == 51)  // lfd/lfdu
    {
      single_fpr_mask &= ~(1u << c.inst.FD);
      return;
    }
    if (opcd == 52 || opcd == 53 || opcd == 54 || opcd == 55 || opcd == 60 || opcd == 61)
      return;  // stfs/stfsu/stfd/stfdu/psq_st/psq_stu
    if (opcd == 31)
    {
      if (subop10 == 535 || subop10 == 567)  // lfsx/lfsux
        single_fpr_mask |= (1u << c.inst.FD);
      else if (subop10 == 599 || subop10 == 631)  // lfdx/lfdux
        single_fpr_mask &= ~(1u << c.inst.FD);
      else if ((c.opinfo->flags & FL_USE_FPU) != 0 && subop10 != 663 && subop10 != 695 &&
               subop10 != 727 && subop10 != 759)  // not stfsx/stfsux/stfdx/stfdux
        single_fpr_mask = 0;
      return;
    }
    if (opcd == 59)  // single-precision FP arithmetic
    {
      if (subop5 == 24)  // fres: conservative
        single_fpr_mask &= ~(1u << c.inst.FD);
      else
        single_fpr_mask |= (1u << c.inst.FD);
      return;
    }
    if (opcd == 4)  // paired-single
    {
      if (subop6 == 6 || subop6 == 38)  // psq_lx/psq_lux
      {
        single_fpr_mask |= (1u << c.inst.FD);
        return;
      }
      if (subop6 == 7 || subop6 == 39)  // psq_stx/psq_stux
        return;
      if (subop10 == 0 || subop10 == 32 || subop10 == 64 || subop10 == 96)  // ps_cmp*
        return;
      if (subop10 == 72 || subop10 == 40 || subop10 == 264 || subop10 == 136)  // ps_mr/neg/abs/nabs
      {
        const bool fb_s = (single_fpr_mask & (1u << c.inst.FB)) != 0;
        if (fb_s)
          single_fpr_mask |= (1u << c.inst.FD);
        else
          single_fpr_mask &= ~(1u << c.inst.FD);
        return;
      }
      if (subop5 == 23)  // ps_sel
      {
        const bool both_s =
            ((single_fpr_mask & (1u << c.inst.FB)) != 0) &&
            ((single_fpr_mask & (1u << c.inst.FC)) != 0);
        if (both_s)
          single_fpr_mask |= (1u << c.inst.FD);
        else
          single_fpr_mask &= ~(1u << c.inst.FD);
        return;
      }
      if (subop10 == 528 || subop10 == 560 || subop10 == 592 || subop10 == 624)  // ps_merge*
      {
        const bool both_s =
            ((single_fpr_mask & (1u << c.inst.FA)) != 0) &&
            ((single_fpr_mask & (1u << c.inst.FB)) != 0);
        if (both_s)
          single_fpr_mask |= (1u << c.inst.FD);
        else
          single_fpr_mask &= ~(1u << c.inst.FD);
        return;
      }
      if (subop5 == 10 || subop5 == 11 || subop5 == 12 || subop5 == 13 || subop5 == 14 ||
          subop5 == 15 || subop5 == 18 || subop5 == 20 || subop5 == 21 || subop5 == 25 ||
          subop5 == 28 || subop5 == 29 || subop5 == 30 || subop5 == 31)
      {
        single_fpr_mask |= (1u << c.inst.FD);
        return;
      }
      if (subop5 == 24 || subop5 == 26)  // ps_res/ps_rsqrte: conservative
      {
        single_fpr_mask &= ~(1u << c.inst.FD);
        return;
      }
      single_fpr_mask = 0;
      return;
    }
    if (opcd == 63)  // double-precision FP
    {
      if (subop10 == 0 || subop10 == 32 || subop10 == 64 || subop10 == 583 || subop10 == 70 ||
          subop10 == 38 || subop10 == 134 || subop10 == 711)
        return;  // fcmp*/mcrfs/mffs/mtfs*
      if (subop10 == 12)  // frspx
      {
        single_fpr_mask |= (1u << c.inst.FD);
        return;
      }
      if (subop10 == 72 || subop10 == 40 || subop10 == 264 || subop10 == 136)  // fmr/neg/abs/nabs
      {
        const bool fb_s = (single_fpr_mask & (1u << c.inst.FB)) != 0;
        if (fb_s)
          single_fpr_mask |= (1u << c.inst.FD);
        else
          single_fpr_mask &= ~(1u << c.inst.FD);
        return;
      }
      if (subop5 == 23)  // fsel
      {
        const bool both_s =
            ((single_fpr_mask & (1u << c.inst.FB)) != 0) &&
            ((single_fpr_mask & (1u << c.inst.FC)) != 0);
        if (both_s)
          single_fpr_mask |= (1u << c.inst.FD);
        else
          single_fpr_mask &= ~(1u << c.inst.FD);
        return;
      }
      single_fpr_mask &= ~(1u << c.inst.FD);
      return;
    }
    if ((c.opinfo->flags & FL_USE_FPU) != 0)
      single_fpr_mask = 0;
  };
  auto mark_single_range = [&](u32 from, u32 to) {
    for (u32 idx = from; idx <= to; ++idx)
      update_single_fpr_mask(m_code_buffer[idx]);
  };

  // iCube: the direct-pointer load/store handlers bypass the MMU, so they are off whenever an access
  // must be observed (memchecks / MMU mode) or routed through the emulated d-cache.
  const bool load_store_fast = s_pic_loadstore && !jo.memcheck && !m_ppc_state.m_enable_dcache &&
                               m_ppc_state.msr.DR;
  // iCube: captured for the report-time FP/PS census so it can tell PIC-eligible from not without
  // re-deriving jo/msr state it cannot see. Compile-time (cold), one bool store per block.
  s_report_ls_fast = load_store_fast;
  // MMU-mode titles set jo.memcheck only so faults are delivered; the direct path is still exact for
  // BAT-mapped pages. Watchpoints and pause-on-panic need every access observed, so they keep it off.
  const bool load_store_fast_mmu = s_pic_loadstore && jo.memcheck && m_system.IsMMUMode() &&
                                   !m_system.IsPauseOnPanicMode() &&
                                   !m_system.GetPowerPC().GetMemChecks().HasAny() &&
                                   !m_ppc_state.m_enable_dcache && m_ppc_state.msr.DR;
  for (u32 i = 0; i < code_block.m_num_instructions; i++)
  {
    PPCAnalyst::CodeOp& op = m_code_buffer[i];
    js.op = &op;

    js.compilerPC = op.address;
    js.instructionsLeft = (code_block.m_num_instructions - 1) - i;
    js.downcountAmount += op.opinfo->num_cycles;
    if (op.opinfo->flags & FL_LOADSTORE)
      ++js.numLoadStoreInst;
    if (op.opinfo->flags & FL_USE_FPU)
      ++js.numFloatingPointInst;

    if (HandleFunctionHooking(js.compilerPC))
      break;

    if (!op.skip)
    {
      // iCube: emit the counted-store-loop fill callback ALONGSIDE the records, immediately before the
      // first stb (i == 0). The unchanged stb/addi/bdnz records that follow run the FINAL iteration; the
      // handler bulk-fills the first count-1 strides and reconciles CTR/rB/downcount (see StoreLoopFill).
      if (store_loop.matched && i == 0)
      {
        const StoreLoopFillOperands sops = {interpreter,
                                            store_loop.reg_s,
                                            store_loop.reg_b,
                                            store_loop.stride,
                                            js.compilerPC,
                                            store_loop_per_iter,
                                            store_loop.elem_size,
                                            store_loop.first_offset};
        WriteChainable(AnyCallback{StoreLoopFillChained}, &sops, sizeof(sops));
      }
      if (copy_loop.matched && i == 0)
      {
        const CopyLoopFastOperands cops = {copy_loop.stride,
                                           js.compilerPC,
                                           copy_loop_per_iter,
                                           copy_loop.elem_size,
                                           copy_loop.first_offset,
                                           static_cast<u8>(copy_loop.reg_src),
                                           static_cast<u8>(copy_loop.reg_dst),
                                           copy_loop.counter_reg,
                                           0,
                                           0};
        WriteChainable(AnyCallback{CopyLoopFastChained}, &cops, sizeof(cops));
      }
      // iCube: emit the cache-management loop fast-forward callback ALONGSIDE the records, immediately
      // before the first dcbX (i == 0). The unchanged dcbX/addi/bdnz records that follow run the FINAL
      // iteration; the handler fast-forwards the first count-1 line-invalidations and reconciles
      // CTR/rB/downcount (see CacheLoopFlush).
      if (cache_loop.matched && i == 0)
      {
        const CacheLoopFlushOperands fops = {
            static_cast<CacheLoopFlushOperands::CacheOp>(cache_loop.sub), cache_loop.reg_b,
            cache_loop.stride, js.compilerPC, cache_loop_per_iter};
        WriteChainable(AnyCallback{CacheLoopFlushChained}, &fops, sizeof(fops));
      }
      if (IsDebuggingEnabled() && !cpu.IsStepping() &&
          breakpoints.IsAddressBreakPoint(js.compilerPC))
      {
        Write(CheckBreakpoint, {power_pc, js.compilerPC, js.downcountAmount});
      }
      if (!js.firstFPInstructionFound && (op.opinfo->flags & FL_USE_FPU) != 0)
      {
        if ((js.curBlock->feature_flags & FEATURE_FLAG_MSR_FP) == 0)
        {
          const CheckHaltOperands fpu_operands = {power_pc, js.compilerPC, js.downcountAmount};
          WriteChainable(AnyCallback{CheckFPUChained}, &fpu_operands, sizeof(fpu_operands));
        }
        js.firstFPInstructionFound = true;
      }

      // Instruction may cause a DSI Exception or Program Exception.
      // iCube: long blocks. A canEndBlock op that is not the last instruction only exists under the
      // analyzer options above: a conditional branch / trap the block continues past, or a followed
      // unconditional branch. A mid-block tw/twi must deliver its program exception itself, which is
      // exactly what the exception-checking record does.
      const bool mid_block_terminal =
          op.canEndBlock && i + 1 < code_block.m_num_instructions;
      // Set when this op was emitted as a mid-block BranchCond, which needs its `skip` patched once
      // the exit records that follow it are written (it replaces ContinueIfNpc).
      u8* cond_branch_record = nullptr;
      std::size_t cond_branch_size = 0;  // its operand size (CondBranchOperands or CmpBranchOperands)
      // An unconditional blr / b / bl that ends the block and whose exit is a LinkBlock is folded into
      // that LinkBlock (1 = blr, 2 = b, 3 = bl; see LinkBlock's `terminal`). Idle-loop branches exit
      // through a plain EndBlock and debugging wants the generic branch handlers, so both keep theirs.
      int merged_terminal = 0;
      bool folded_link_emitted = false;
      bool folded_mid_link_emitted = false;
      const bool can_fold_exit =
          !IsDebuggingEnabled() && !IsProfilingEnabled() && s_block_linking && s_chain_links &&
          !s_link_instrumented && js.downcountAmount > 0 &&
          (js.curBlock->feature_flags & FEATURE_FLAG_PERFMON) == 0 &&
          op.branchAction != PPCAnalyst::BranchAction::IdleLoop && !op.branchIsCtrIdleLoop;
      const bool can_fold_link = !mid_block_terminal && can_fold_exit;
      const bool can_fold_mid_link = mid_block_terminal && can_fold_exit;
      if (op.canEndBlock && !mid_block_terminal && !op.skip && !IsDebuggingEnabled() &&
          op.branchAction != PPCAnalyst::BranchAction::IdleLoop && !op.branchIsCtrIdleLoop)
      {
        const bool plain_blr = op.inst.OPCD == 19 && op.inst.SUBOP10 == 16 && !op.inst.LK_3 &&
                               (op.inst.BO_2 & BO_DONT_DECREMENT_FLAG) != 0 &&
                               (op.inst.BO_2 & BO_DONT_CHECK_CONDITION) != 0;
        if (op.inst.OPCD == 18 && ExitIsLinkBlock(op.branchTo, false))
          merged_terminal = op.inst.LK ? 3 : 2;
        else if (plain_blr && op.branchTo == 0xFFFFFFFF && ExitIsLinkBlock(0xFFFFFFFF, true))
          merged_terminal = 1;
      }
      const bool mid_block_trap =
          mid_block_terminal && (op.inst.OPCD == 3 || (op.inst.OPCD == 31 && op.inst.SUBOP10 == 4));
      if ((jo.memcheck && (op.opinfo->flags & FL_LOADSTORE) != 0) ||
          (!op.canEndBlock && ShouldHandleFPExceptionForInstruction(&op)) || mid_block_trap)
      {
        const InterpretAndCheckExceptionsOperands operands = {
            {interpreter, Interpreter::GetInterpreterOp(op.inst), js.compilerPC, op.inst},
            power_pc,
            js.downcountAmount};
        // iCube: MMU-mode titles get the direct-pointer load/store too, in its `checked` form.
        const auto fast = load_store_fast_mmu && !op.canEndBlock ? CI_ClassifyLoadStore(op.inst) :
                                                                   std::nullopt;
        const AnyCallback fast_cb =
            fast ? GetLoadStoreFastCallback(fast->kind, fast->indexed, fast->update, true) :
                   nullptr;
        if (fast_cb != nullptr)
        {
          WriteChainable(fast_cb, &operands, sizeof(operands));
        }
        else
        {
          Write(op.canEndBlock ? CallbackCast(InterpretAndCheckExceptions<true>) :
                                 CallbackCast(InterpretAndCheckExceptions<false>),
                operands);
        }
        update_single_fpr_mask(op);
      }
      else
      {
        // iCube WIN#2: micro-op fusion + CONST32 folding (MAIN_CIR_MICROOP_FUSION). Tried FIRST, gated
        // entirely on the flag — when OFF this whole block is skipped and DoJit is byte-identical to
        // upstream. Recognizes (a) the addis/ori CONST32 idiom and (b) runs of fusable pure-register
        // integer/immediate ALU ops, emitting ONE ExecuteMicroOps callback for the run. On success it
        // advances `i` to the LAST consumed op and `continue`s, so the outer loop's ++i lands on the
        // next unconsumed op. CRITICAL re-graft vs the good branch: we HARD-STOP before packing any
        // op.canEndBlock terminal (never pack-then-break), so a terminal always gets its own iteration
        // and the WIN#4 WriteEndBlock(op.branchTo) / idle-loop handling below still fires unchanged.
        // FL_LOADSTORE/FL_USE_FPU and op.skip ops are excluded by is_simple_mop, so numLoadStore/numFP
        // accounting is untouched. Cycle accounting: the outer loop already charged op[i]; the fusion
        // code charges each ADDITIONAL consumed op exactly once (guarded by `if (j != i)` / the fold
        // loops' explicit `+=`), so the slice downcount matches the unfused path op-for-op.
        if (s_microop_fusion && !op.canEndBlock)
        {
          // iCube: gather-pipe copy fusion (MAIN_CIR_GP_COPY_FUSION). Need for Speed: Underground's
          // rank-2 block 0x8025e1c8 — 16.5% of all emulated cycles under the CachedInterpreter — is
          // a GX display-list push: runs of `lbz rD,k(rA) ; stb rD,-0x8000(rB)` where the STORE
          // displacement never moves, because every store hits the one write-gather-pipe address.
          // Fusing the run lets the record resolve the load page and classify the store address once
          // instead of per byte. Same gates as the memory micro-ops (that is what makes MSR.DR an
          // emit-time constant and lets the handler use the direct page tables), and off under the
          // fusion validate harness for the same reason mem_micro_op is: its reference double-run
          // cannot repeat an MMIO access, and a gather-pipe store is one.
          struct GpPairInfo
          {
            u8 kind;
            u8 dest;
            u8 psq_wi;
            s16 load_off;
            s16 store_off;
          };
          const auto gp_pair_at = [&](u32 k) -> std::optional<GpPairInfo> {
            if (k + 1 >= code_block.m_num_instructions)
              return std::nullopt;
            const PPCAnalyst::CodeOp& l = m_code_buffer[k];
            const PPCAnalyst::CodeOp& s = m_code_buffer[k + 1];
            if (l.skip || s.skip || l.canEndBlock || s.canEndBlock)
              return std::nullopt;
            if (l.inst.RA == 0 || s.inst.RA == 0)
              return std::nullopt;
            if (s.inst.RS != l.inst.RD)
              return std::nullopt;
            u8 kind = 255;
            u8 psq_wi = 0;
            s16 load_off = 0;
            s16 store_off = 0;
            if (l.inst.OPCD == 34 && s.inst.OPCD == 38)  // lbz / stb
            {
              kind = 0;
              load_off = static_cast<s16>(l.inst.SIMM_16);
              store_off = static_cast<s16>(s.inst.SIMM_16);
            }
            else if (l.inst.OPCD == 32 && s.inst.OPCD == 36)  // lwz / stw
            {
              kind = 1;
              load_off = static_cast<s16>(l.inst.SIMM_16);
              store_off = static_cast<s16>(s.inst.SIMM_16);
              if ((load_off & 3) != 0)
                return std::nullopt;
            }
            else if (l.inst.OPCD == 48 && s.inst.OPCD == 52)  // lfs / stfs
            {
              kind = 2;
              load_off = static_cast<s16>(l.inst.SIMM_16);
              store_off = static_cast<s16>(s.inst.SIMM_16);
              if ((load_off & 3) != 0)
                return std::nullopt;
            }
            else if (l.inst.OPCD == 50 && s.inst.OPCD == 54)  // lfd / stfd
            {
              kind = 3;
              load_off = static_cast<s16>(l.inst.SIMM_16);
              store_off = static_cast<s16>(s.inst.SIMM_16);
              if ((load_off & 3) != 0)
                return std::nullopt;
            }
            else if (l.inst.OPCD == 56 && s.inst.OPCD == 60)  // psq_l / psq_st
            {
              if (l.inst.W != s.inst.W || l.inst.I != s.inst.I)
                return std::nullopt;
              kind = 4;
              psq_wi = static_cast<u8>((l.inst.W << 3) | (l.inst.I & 7u));
              load_off = static_cast<s16>(l.inst.SIMM_12);
              store_off = static_cast<s16>(s.inst.SIMM_12);
              if ((load_off & 3) != 0)
                return std::nullopt;
            }
            else
            {
              return std::nullopt;
            }
            return GpPairInfo{kind, static_cast<u8>(l.inst.RD), psq_wi, load_off, store_off};
          };
          if (s_gp_copy_fusion && load_store_fast && s_mem_microops && !s_microop_fusion_validate)
          {
            if (const auto head = gp_pair_at(i))
            {
              const u32 ra = m_code_buffer[i].inst.RA;
              const u32 rb = m_code_buffer[i + 1].inst.RA;
              const s16 store_off = head->store_off;
              ExecuteFusedGpCopyOperands fop{};
              fop.current_pc = js.compilerPC;
              fop.ra = static_cast<u8>(ra);
              fop.rb = static_cast<u8>(rb);
              fop.store_off = store_off;
              fop.kind = head->kind;
              fop.psq_wi = head->psq_wi;
              u32 pairs = 0;
              for (u32 k = i; pairs < ExecuteFusedGpCopyOperands::kMaxPairs; k += 2)
              {
                const auto pair = gp_pair_at(k);
                if (!pair || pair->kind != head->kind || pair->psq_wi != head->psq_wi)
                  break;
                const PPCAnalyst::CodeOp& l = m_code_buffer[k];
                const PPCAnalyst::CodeOp& s = m_code_buffer[k + 1];
                if (l.inst.RA != ra || s.inst.RA != rb || pair->store_off != store_off)
                  break;
                // Integer loads (kind <= 1) must not clobber either base GPR; FP/PS loads write FPRs.
                if (head->kind <= 1 && (pair->dest == ra || pair->dest == rb))
                  break;
                fop.dest[pairs] = pair->dest;
                fop.load_off[pairs] = pair->load_off;
                ++pairs;
              }
              const u32 min_pairs = (head->kind == 0) ? 3u : 2u;
              if (pairs >= min_pairs)
              {
                if (s_cir_profile) [[unlikely]]
                  ++s_gp_fused_emitted;
                fop.count = static_cast<u16>(pairs);
                fop.load_min = fop.load_off[0];
                fop.load_max = fop.load_off[0];
                for (u32 k = 1; k < pairs; ++k)
                {
                  fop.load_min = std::min(fop.load_min, fop.load_off[k]);
                  fop.load_max = std::max(fop.load_max, fop.load_off[k]);
                }
                for (u32 k = 1; k < pairs * 2; ++k)
                {
                  js.downcountAmount += m_code_buffer[i + k].opinfo->num_cycles;
                  ++js.numLoadStoreInst;
                  if (head->kind >= 2)
                    ++js.numFloatingPointInst;
                }
                last_micro_record = nullptr;
                WriteChainable(AnyCallback{ExecuteFusedGpCopyChained}, &fop, sizeof(fop));
                mark_single_range(i, i + pairs * 2 - 1);
                i += pairs * 2 - 1;
                continue;
              }
            }
          }

          // RewindBox CIR+: 16-byte leaf (int)float super-record (fctiwz fT,fS; stfd fT,d(rA);
          // lwz rD,d+4(rA)), placed before quad/pair FP fusion.
          if (load_store_fast && s_micro_pairs && !IsDebuggingEnabled() && !s_cir_profile &&
              !s_microop_fusion_validate && !s_specialized_ops_validate &&
              !s_dead_flag_elim_validate && !s_dead_fprf_elim_validate && !jo.memcheck &&
              (i + 2) < code_block.m_num_instructions && op.inst.OPCD == 63 &&
              op.inst.SUBOP10 == 15 &&
              (op.inst.Rc == 0 || (s_dead_flag_elim && DeadFlagElimApplies(op))))
          {
            const PPCAnalyst::CodeOp& op1 = m_code_buffer[i + 1];
            const PPCAnalyst::CodeOp& op2 = m_code_buffer[i + 2];
            if (!op1.skip && !op2.skip && !op1.canEndBlock && !op2.canEndBlock &&
                !ShouldHandleFPExceptionForInstruction(&op1) && op1.inst.OPCD == 54 &&
                op1.inst.FS == op.inst.FD && op1.inst.RA != 0 && op2.inst.OPCD == 32 &&
                op2.inst.RA == op1.inst.RA)
            {
              const s32 d1 = static_cast<s32>(static_cast<s16>(op1.inst.SIMM_16));
              const s32 d2 = static_cast<s32>(static_cast<s16>(op2.inst.SIMM_16));
              if (d1 + 4 == d2 && d1 <= 32763)
              {
                const FctiwzStfdLwzOperands f2i = {static_cast<u8>(op.inst.FB),
                                                   static_cast<u8>(op.inst.FD),
                                                   static_cast<u8>(op1.inst.RA),
                                                   static_cast<u8>(op2.inst.RD),
                                                   static_cast<s16>(d1),
                                                   0};
                js.downcountAmount += op1.opinfo->num_cycles + op2.opinfo->num_cycles;
                js.numLoadStoreInst += 2;
                ++js.numFloatingPointInst;
                prev_micro_record = nullptr;
                last_micro_record = nullptr;
                last_epilogue_record = nullptr;
                WriteChainable(AnyCallback{FctiwzStfdLwz}, &f2i, sizeof(f2i));
                mark_single_range(i, i + 2);
                i += 2;
                continue;
              }
            }
          }

          // RewindBox CIR+: 24-byte same-base quad FP/PS load/store bursts (3-4 ops, single BAT
          // page lookup & single GQR check). Placed after GP copy fusion and before 2-op pairs.
          if (load_store_fast && s_micro_pairs && !IsDebuggingEnabled() && !s_cir_profile &&
              !s_microop_fusion_validate && !s_specialized_ops_validate &&
              !s_dead_flag_elim_validate && !s_dead_fprf_elim_validate && !jo.memcheck &&
              (i + 2) < code_block.m_num_instructions)
          {
            const u32 opcd = op.inst.OPCD;
            const int qkind = (opcd == 48) ? 2 :
                              (opcd == 52) ? 3 :
                              (opcd == 50) ? 4 :
                              (opcd == 54) ? 5 :
                              (opcd == 56) ? 6 :
                              (opcd == 60) ? 7 :
                                             -1;
            if (qkind >= 0 && op.inst.RA != 0 && (qkind < 6 || op.inst.I == 0) &&
                !(s_accurate_nans && (qkind == 2 || qkind == 6)))
            {
              const u8 shared_ra = static_cast<u8>(op.inst.RA);
              const u32 shared_i = (qkind >= 6) ? op.inst.I : 0u;
              u32 n = 1;
              while (n < 4 && (i + n) < code_block.m_num_instructions)
              {
                const PPCAnalyst::CodeOp& ck = m_code_buffer[i + n];
                if (ck.skip || ck.canEndBlock || ck.inst.OPCD != opcd || ck.inst.RA != shared_ra ||
                    ShouldHandleFPExceptionForInstruction(&ck))
                  break;
                if (qkind >= 6 && ck.inst.I != shared_i)
                  break;
                ++n;
              }
              if (n >= 3)
              {
                QuadMemOperands qops{};
                qops.ra = shared_ra;
                qops.count = static_cast<u8>(n);
                for (u32 k = 0; k < n; ++k)
                {
                  const UGeckoInstruction ins = m_code_buffer[i + k].inst;
                  qops.regs[k] = static_cast<u8>(ins.RD);
                  qops.off[k] = static_cast<s16>(qkind >= 6 ? s32{ins.SIMM_12} : s32{ins.SIMM_16});
                  if (qkind >= 6)
                    qops.psq_wi_packed |= static_cast<u16>(((ins.W << 3) | (ins.I & 7u)) << (k * 4));
                  if (k != 0)
                  {
                    js.downcountAmount += m_code_buffer[i + k].opinfo->num_cycles;
                    ++js.numLoadStoreInst;
                    ++js.numFloatingPointInst;
                  }
                }
                prev_micro_record = nullptr;
                last_micro_record = nullptr;
                last_epilogue_record = nullptr;
                WriteChainable(GetQuadMemCallback(qkind), &qops, sizeof(qops));
                mark_single_range(i, i + n - 1);
                i += n - 1;
                continue;
              }
            }
          }

          // RewindBox CIR+: 3-op and 4-op straight-line scalar FP & NEON PS super-records (placed
          // after FusedGpCopy/FctiwzStfdLwz/QuadMem and before 2-op FastFpPair).
          if (load_store_fast && s_micro_pairs && s_dead_fprf_elim && !IsDebuggingEnabled() &&
              !s_cir_profile && !s_microop_fusion_validate && !s_specialized_ops_validate &&
              !s_dead_flag_elim_validate && !s_dead_fprf_elim_validate && !jo.memcheck &&
              (i + 2) < code_block.m_num_instructions)
          {
            const auto p0 = FastFpHandlers::ClassifyPairOp(op, s_ps_neon_direct);
            if (p0 != FastFpHandlers::PairOp::NONE)
            {
              const PPCAnalyst::CodeOp& op1 = m_code_buffer[i + 1];
              const PPCAnalyst::CodeOp& op2 = m_code_buffer[i + 2];
              if (!ShouldHandleFPExceptionForInstruction(&op1) &&
                  !ShouldHandleFPExceptionForInstruction(&op2))
              {
                const auto p1 = FastFpHandlers::ClassifyPairOp(op1, s_ps_neon_direct);
                const auto p2 = (p1 != FastFpHandlers::PairOp::NONE) ?
                                    FastFpHandlers::ClassifyPairOp(op2, s_ps_neon_direct) :
                                    FastFpHandlers::PairOp::NONE;
                AnyCallback chain_cb = nullptr;
                u32 chain_len = 0;
                if (p2 != FastFpHandlers::PairOp::NONE && (i + 3) < code_block.m_num_instructions)
                {
                  const PPCAnalyst::CodeOp& op3 = m_code_buffer[i + 3];
                  if (!ShouldHandleFPExceptionForInstruction(&op3))
                  {
                    const auto p3 = FastFpHandlers::ClassifyPairOp(op3, s_ps_neon_direct);
                    if (p3 != FastFpHandlers::PairOp::NONE)
                    {
                      chain_cb = FastFpHandlers::PickQuad(p0, p1, p2, p3);
                      if (chain_cb != nullptr)
                        chain_len = 4;
                    }
                  }
                }
                if (chain_cb == nullptr && p2 != FastFpHandlers::PairOp::NONE)
                {
                  chain_cb = FastFpHandlers::PickTriple(p0, p1, p2);
                  if (chain_cb != nullptr)
                    chain_len = 3;
                }
                if (chain_cb != nullptr)
                {
                  QuadInstOperands qops{};
                  for (u32 k = 0; k < chain_len; ++k)
                  {
                    const PPCAnalyst::CodeOp& ck = m_code_buffer[i + k];
                    UGeckoInstruction inst_k = ck.inst;
                    if (s_dead_flag_elim && DeadFlagElimApplies(ck))
                      inst_k.Rc = 0;
                    qops.inst[k] = inst_k;
                    if (k != 0)
                    {
                      js.downcountAmount += ck.opinfo->num_cycles;
                      if (ck.opinfo->flags & FL_LOADSTORE)
                        ++js.numLoadStoreInst;
                      if (ck.opinfo->flags & FL_USE_FPU)
                        ++js.numFloatingPointInst;
                    }
                  }
                  prev_micro_record = nullptr;
                  last_micro_record = nullptr;
                  last_epilogue_record = nullptr;
                  WriteChainable(chain_cb, &qops, sizeof(qops));
                  mark_single_range(i, i + chain_len - 1);
                  i += chain_len - 1;
                  continue;
                }
              }
            }
          }

          // RewindBox CIR+: surgical 16-byte leaf FP/PS pair fusion (placed after GP copy fusion
          // so Gather Pipe vertex/matrix bursts still fuse up to 32 pairs first).
          if (load_store_fast && s_micro_pairs && s_dead_fprf_elim && !IsDebuggingEnabled() &&
              !s_cir_profile && !s_microop_fusion_validate && !s_specialized_ops_validate &&
              !s_dead_flag_elim_validate && !s_dead_fprf_elim_validate && !jo.memcheck &&
              (i + 1) < code_block.m_num_instructions)
          {
            const PPCAnalyst::CodeOp& op1 = m_code_buffer[i + 1];
            if (!ShouldHandleFPExceptionForInstruction(&op1))
            {
              const auto p0 = FastFpHandlers::ClassifyPairOp(op, s_ps_neon_direct);
              const auto p1 = (p0 != FastFpHandlers::PairOp::NONE) ?
                                  FastFpHandlers::ClassifyPairOp(op1, s_ps_neon_direct) :
                                  FastFpHandlers::PairOp::NONE;
              if (const AnyCallback pair_cb =
                      (p1 != FastFpHandlers::PairOp::NONE) ? FastFpHandlers::PickPair(p0, p1) :
                                                             nullptr)
              {
                UGeckoInstruction inst0 = op.inst;
                UGeckoInstruction inst1 = op1.inst;
                if (s_dead_flag_elim && DeadFlagElimApplies(op))
                  inst0.Rc = 0;
                if (s_dead_flag_elim && DeadFlagElimApplies(op1))
                  inst1.Rc = 0;
                const PairInstOperands pair_ops = {inst0, inst1};
                js.downcountAmount += op1.opinfo->num_cycles;
                if (op1.opinfo->flags & FL_LOADSTORE)
                  ++js.numLoadStoreInst;
                if (op1.opinfo->flags & FL_USE_FPU)
                  ++js.numFloatingPointInst;
                last_micro_record = nullptr;
                WriteChainable(pair_cb, &pair_ops, sizeof(pair_ops));
                mark_single_range(i, i + 1);
                i += 1;
                continue;
              }
            }
          }

          // iCube: paired-single sequence fusion (F-Zero rank-1 block 0x8006e204 pattern). Fuses
          // consecutive psq_l / ps_mul / ps_madd into one callback when the register dependencies
          // match, cutting per-op dispatch overhead on FP-heavy titles. Gated on the same flag as
          // integer micro-op fusion; only runs in this fp-exceptions-off / memcheck-off else branch.
          // Skip when direct-pointer BAT load/stores or direct FP/PS dispatch / dead-FPRF elim are
          // active: ExecuteFusedPsqSeq calls GetInterpreterOp + indirect func() + full MMU psq_l +
          // full UpdateFPRFSingle on every op, which is slower than tail-chained LoadStoreFast<PSQL>
          // + InterpretDirectNoFPRF / InterpretDirect.
          if (!load_store_fast && !s_specialized_fp_arith && !s_dead_fprf_elim)
          {
            auto is_psq_l_dform = [](const UGeckoInstruction& ins) { return ins.OPCD == 56; };
            auto is_ps_mul = [](const UGeckoInstruction& ins) {
              return ins.OPCD == 4 && ins.SUBOP10 == 25;
            };
            auto is_ps_madd = [](const UGeckoInstruction& ins) {
              return ins.OPCD == 4 && ins.SUBOP10 == 29;
            };
            auto psq_seq_fusible = [&](const PPCAnalyst::CodeOp& c) {
              return !c.skip && !c.canEndBlock &&
                     (is_psq_l_dform(c.inst) || is_ps_mul(c.inst) || is_ps_madd(c.inst));
            };
            auto emit_psq_seq = [&](u32 last_idx, u32 fuse_count) {
              ExecuteFusedPsqSeqOperands fop{interpreter, fuse_count, {}, js.compilerPC};
              for (u32 k = 0; k < fuse_count; ++k)
              {
                fop.inst[k] = m_code_buffer[i + k].inst;
                if (k != 0)
                  js.downcountAmount += m_code_buffer[i + k].opinfo->num_cycles;
              }
              WriteChainable(AnyCallback{ExecuteFusedPsqSeqChained}, &fop, sizeof(fop));
              mark_single_range(i, i + fuse_count - 1);
              i += fuse_count - 1;
            };

            if (is_psq_l_dform(op.inst))
            {
              // psq_l + psq_l + ps_mul (rank-1 F-Zero hot block: mul uses first load's RD)
              if (i + 2 < code_block.m_num_instructions)
              {
                const PPCAnalyst::CodeOp& op1 = m_code_buffer[i + 1];
                const PPCAnalyst::CodeOp& op2 = m_code_buffer[i + 2];
                if (psq_seq_fusible(op) && psq_seq_fusible(op1) && psq_seq_fusible(op2) &&
                    is_psq_l_dform(op1.inst) && is_ps_mul(op2.inst) && op2.inst.FA == op.inst.RD)
                {
                  emit_psq_seq(i + 2, 3);
                  continue;
                }
              }
              // psq_l + ps_mul + ps_madd (load, in-place mul, accumulate)
              if (i + 2 < code_block.m_num_instructions)
              {
                const PPCAnalyst::CodeOp& op1 = m_code_buffer[i + 1];
                const PPCAnalyst::CodeOp& op2 = m_code_buffer[i + 2];
                if (psq_seq_fusible(op) && psq_seq_fusible(op1) && psq_seq_fusible(op2) &&
                    is_ps_mul(op1.inst) && is_ps_madd(op2.inst) && op1.inst.FA == op.inst.RD &&
                    op1.inst.FD == op.inst.RD && op2.inst.FC == op.inst.RD)
                {
                  emit_psq_seq(i + 2, 3);
                  continue;
                }
              }
              // psq_l + ps_mul (consecutive load then in-place multiply)
              if (i + 1 < code_block.m_num_instructions)
              {
                const PPCAnalyst::CodeOp& op1 = m_code_buffer[i + 1];
                if (psq_seq_fusible(op) && psq_seq_fusible(op1) && is_ps_mul(op1.inst) &&
                    op1.inst.FA == op.inst.RD)
                {
                  emit_psq_seq(i + 1, 2);
                  continue;
                }
              }
            }
            else if (is_ps_mul(op.inst) && i + 1 < code_block.m_num_instructions)
            {
              // ps_mul + ps_madd (in-place mul then accumulate into same register)
              const PPCAnalyst::CodeOp& op1 = m_code_buffer[i + 1];
              if (psq_seq_fusible(op) && psq_seq_fusible(op1) && is_ps_madd(op1.inst) &&
                  op1.inst.FC == op.inst.FD)
              {
                emit_psq_seq(i + 1, 2);
                continue;
              }
            }
          }

          auto is_simple_mop = [](const UGeckoInstruction& ins) -> bool {
            switch (ins.OPCD)
            {
            case 7:   // mulli
            case 8:   // subfic
            case 10:  // cmpli
            case 11:  // cmpi
            case 12:  // addic
            case 13:  // addic.
            case 14:  // addi
            case 15:  // addis
            case 20:  // rlwimix
            case 21:  // rlwinm / rlwinm.
            case 23:  // rlwnmx
            case 24:  // ori
            case 25:  // oris
            case 26:  // xori
            case 27:  // xoris
            case 28:  // andi.
            case 29:  // andis.
              return true;
            case 31:  // X-form logical reg-reg and/or/xor + arithmetic
              switch (ins.SUBOP10)
              {
              case 0:    // cmp
              case 32:   // cmpl
              case 28:   // andx
              case 444:  // orx
              case 316:  // xorx
              case 60:   // andcx
              case 412:  // orcx
              case 476:  // nandx
              case 124:  // norx
              case 284:  // eqvx
              case 266:  // addx
              case 778:  // addox
              case 10:   // addcx
              case 522:  // addcox
              case 138:  // addex
              case 650:  // addeox
              case 234:  // addmex
              case 746:  // addmeox
              case 202:  // addzex
              case 714:  // addzeox
              case 40:   // subfx
              case 552:  // subfox
              case 8:    // subfcx
              case 520:  // subfcox
              case 136:  // subfex
              case 648:  // subfeox
              case 232:  // subfmex
              case 744:  // subfmeox
              case 200:  // subfzex
              case 712:  // subfzeox
              case 26:   // cntlzwx
              case 954:  // extsbx
              case 922:  // extshx
              case 24:   // slwx
              case 536:  // srwx
              case 792:  // srawx
              case 824:  // srawix
              case 104:  // negx
              case 616:  // negox
              case 235:  // mullwx
              case 747:  // mullwox
              case 75:   // mulhwx
              case 11:   // mulhwux
              case 491:  // divwx
              case 1003: // divwox
              case 459:  // divwux
              case 971:  // divwuox
                return true;
              case 339:  // mfspr
              case 467:  // mtspr
              {
                // LR and CTR only: plain register moves with no side effect and no privilege check.
                // Same field decode as Interpreter::mfspr / mtspr.
                const u32 index = ((ins.SPR & 0x1F) << 5) + ((ins.SPR >> 5) & 0x1F);
                return index == SPR_LR || index == SPR_CTR;
              }
              default:
                return false;
              }
            default:
              return false;
            }
          };

          // iCube: dead CR-flag elimination inside the fusion packer. The fused path bakes the
          // record-bit decision into MicroOp.rc at EMIT time (the runtime ExecuteMicroOps reads mu.rc, not
          // inst.Rc), so the "clear Rc in the instruction word" mechanism the generic/specialized paths use
          // does NOT reach it — we instead clear mu.rc here. When the flag is on AND this specific packed
          // op's ENTIRE crOut is discardable AND its CR write is Rc-gated (DeadFlagElimApplies), the fused
          // handler skips the dead CR0 exactly as the generic path would. Keyed on the per-op CodeOp (each
          // packed original has its own liveness), NOT the outer op. When the flag is off this is byte-
          // identical to `static_cast<u8>(c.inst.Rc)`. NOTE: the fusion validate harness masks these out of
          // its CR compare (see emit_fused) so the two stay compatible. The packer carries no validate of
          // its own for the elimination — the fusion validate already double-runs the real interpreter for
          // the ORIGINAL (Rc-set) ops, which catches a wrongly-skipped live flag as a CR mismatch.
          auto rc_of = [&](const PPCAnalyst::CodeOp& c) -> u8 {
            if (s_dead_flag_elim && DeadFlagElimApplies(c))
              return 0;
            return static_cast<u8>(c.inst.Rc);
          };
          // Union of crOut fields the packer eliminated across this run; fed to the fusion validate so its
          // all-8-field CR compare excludes the (proven-dead) eliminated fields and does not false-fire.
          BitSet8 packed_elim_cr{};

          // iCube WIN#2 validate: single emit point for a fused run, so the lean-vs-validate choice
          // can't drift across the three packer sites (CONST32 / CONST32_ADDRA / ALU run). [first_idx,
          // last_idx] is the CONTIGUOUS, COMPLETE range of ORIGINAL consumed instructions (the packer
          // never skips-and-continues; every stop ends the run and the force-stop default backs the op
          // out of last_consumed). When validate is OFF this emits the byte-identical lean
          // ExecuteMicroOps; when ON it additionally captures each non-skip original (func, inst) as the
          // generic-interpreter reference and emits ExecuteMicroOpsValidate. All packed ops are
          // non-terminal (canEndBlock hard-stops the run), so write_pc is always false here.
          auto emit_fused = [&](const ExecuteMicroOpsOperands& mop, u32 first_idx, u32 last_idx) {
            if (!s_microop_fusion_validate)
            {
              // RewindBox CIR+: compile-time constant/offset peepholes (0 B L1I cost).
              // Runs strictly without altering js.downcountAmount (already charged).
              MicroOp opt[ExecuteMicroOpsOperands::kMaxOps];
              u32 opt_count = 0;
              for (u32 k = 0; k < mop.count; ++k)
              {
                MicroOp cur = mop.ops[k];
                if (opt_count > 0)
                {
                  MicroOp& prev = opt[opt_count - 1];
                  if (prev.op == MicroOpCode::CONST32 && cur.op == MicroOpCode::ADD_IMM32 &&
                      cur.ra == prev.rd)
                  {
                    const u32 folded = prev.imm + cur.imm;
                    if (cur.rd == prev.rd)
                    {
                      prev.imm = folded;
                      continue;
                    }
                    cur.op = MicroOpCode::CONST32;
                    cur.ra = 0;
                    cur.imm = folded;
                  }
                  else if (prev.op == MicroOpCode::CONST32 && cur.op == MicroOpCode::ORI &&
                           cur.rd == prev.rd && cur.ra == prev.rd)
                  {
                    prev.imm |= (cur.imm & 0xFFFFu);
                    continue;
                  }
                  else if (prev.op == MicroOpCode::ADD_IMM32 && cur.op == MicroOpCode::ADD_IMM32 &&
                           cur.rd == prev.rd && cur.ra == prev.rd)
                  {
                    const u32 sum = prev.imm + cur.imm;
                    if (prev.rd == prev.ra && sum == 0)
                    {
                      --opt_count;
                      continue;
                    }
                    prev.imm = sum;
                    continue;
                  }
                }
                opt[opt_count++] = cur;
              }
              if (opt_count == 0)
              {
                prev_micro_record = nullptr;
                last_micro_record = nullptr;
                last_epilogue_record = nullptr;
                return;
              }
              // Close the run with the END sentinel and write only the used part of the record.
              // One direct-threaded record per micro-op; WriteChainable links each to the next.
              for (u32 k = 0; k < opt_count; ++k)
              {
                const MicroOp& packed = opt[k];
                // RewindBox CIR+: 3-op PowerPC function prologue / epilogue fusion (16 B record).
                if (s_micro_pairs && k + 2 < opt_count)
                {
                  const MicroOp& m1 = opt[k + 1];
                  const MicroOp& m2 = opt[k + 2];
                  if (packed.op == MicroOpCode::MEM_STWU && packed.rd == packed.ra &&
                      m1.op == MicroOpCode::MFSPR_RAW && m1.imm == SPR_LR && m1.rd != packed.ra &&
                      m2.op == MicroOpCode::MEM_STW && m2.rd == m1.rd && m2.ra == packed.ra)
                  {
                    const StackFrameOpOperands fops = {packed.ra, m1.rd,
                                                       static_cast<s16>(packed.imm),
                                                       static_cast<s16>(m2.imm), 0};
                    prev_micro_record = nullptr;
                    last_micro_record = nullptr;
                    last_epilogue_record = nullptr;
                    WriteChainable(AnyCallback{PrologueStwuMflrStw}, &fops, sizeof(fops));
                    k += 2;
                    continue;
                  }
                  if (packed.op == MicroOpCode::MEM_LWZ && packed.rd != packed.ra &&
                      m1.op == MicroOpCode::MTSPR_RAW && m1.imm == SPR_LR && m1.rd == packed.rd &&
                      m2.op == MicroOpCode::ADD_IMM32 && m2.rd == packed.ra &&
                      m2.ra == packed.ra &&
                      static_cast<u32>(s32{static_cast<s16>(m2.imm)}) == m2.imm)
                  {
                    const StackFrameOpOperands fops = {packed.ra, packed.rd,
                                                       static_cast<s16>(packed.imm),
                                                       static_cast<s16>(m2.imm), 0};
                    prev_micro_record = nullptr;
                    last_micro_record = nullptr;
                    last_epilogue_record = GetWritableCodePtr();
                    last_epilogue_ops = fops;
                    WriteChainable(AnyCallback{EpilogueLwzMtlrAddi}, &fops, sizeof(fops));
                    k += 2;
                    continue;
                  }
                  // RewindBox CIR+: 3-op integer read-modify-write (lwz; addi; stw, 1 BAT lookup).
                  if (packed.op == MicroOpCode::MEM_LWZ && m1.op == MicroOpCode::ADD_IMM32 &&
                      m2.op == MicroOpCode::MEM_STW && packed.rd != packed.ra &&
                      m1.rd == packed.rd && m1.ra == packed.rd && m2.rd == packed.rd &&
                      m2.ra == packed.ra &&
                      static_cast<s16>(packed.imm & 0xFFFFu) == static_cast<s16>(m2.imm & 0xFFFFu))
                  {
                    const LwzAddiStwOperands rmw = {packed.rd, packed.ra,
                                                    static_cast<s16>(packed.imm & 0xFFFFu),
                                                    m1.imm};
                    prev_micro_record = nullptr;
                    last_micro_record = nullptr;
                    last_epilogue_record = nullptr;
                    WriteChainable(AnyCallback{LwzAddiStw}, &rmw, sizeof(rmw));
                    k += 2;
                    continue;
                  }
                  // RewindBox CIR+: 3-op array-index load (rlwinm; add; lwz).
                  if (packed.op == MicroOpCode::RLWINM_IMM && packed.rc == 0 &&
                      m1.op == MicroOpCode::ADD_RR && m1.rc == 0 && (m1.imm & 1u) == 0 &&
                      m2.op == MicroOpCode::MEM_LWZ &&
                      (m1.ra == packed.rd || m1.rb == packed.rd))
                  {
                    const u8 base_ra = (m1.ra == packed.rd) ? m1.rb : m1.ra;
                    bool starts_epilogue = false;
                    if (k + 4 < opt_count && m2.rd != m2.ra)
                    {
                      const MicroOp& e1 = opt[k + 3];
                      const MicroOp& e2 = opt[k + 4];
                      if (e1.op == MicroOpCode::MTSPR_RAW && e1.imm == SPR_LR &&
                          e1.rd == m2.rd && e2.op == MicroOpCode::ADD_IMM32 &&
                          e2.rd == m2.ra && e2.ra == m2.ra &&
                          static_cast<u32>(s32{static_cast<s16>(e2.imm)}) == e2.imm)
                      {
                        starts_epilogue = true;
                      }
                    }
                    if (packed.rd != base_ra && m2.ra == m1.rd && !starts_epilogue)
                    {
                      const RlwinmAddLwzOperands arr = {
                          packed.ra, packed.rb, packed.rd, base_ra, m1.rd, m2.rd,
                          static_cast<s16>(m2.imm & 0xFFFFu), packed.imm, 0};
                      prev_micro_record = nullptr;
                      last_micro_record = nullptr;
                      last_epilogue_record = nullptr;
                      WriteChainable(AnyCallback{RlwinmAddLwz}, &arr, sizeof(arr));
                      k += 2;
                      continue;
                    }
                  }
                  // RewindBox CIR+: 24-byte same-base quad LWZ/STW burst (3-4 ops, 1 BAT lookup).
                  if (packed.op == MicroOpCode::MEM_LWZ || packed.op == MicroOpCode::MEM_STW)
                  {
                    const MicroOpCode target_op = packed.op;
                    const u8 shared_ra = packed.ra;
                    const bool is_load = (target_op == MicroOpCode::MEM_LWZ);
                    u32 n = 1;
                    if (!is_load || packed.rd != shared_ra)
                    {
                      while (n < 4 && (k + n) < opt_count)
                      {
                        const MicroOp& mk = opt[k + n];
                        if (mk.op != target_op || mk.ra != shared_ra)
                          break;
                        // Do not steal a trailing lwz that starts an EpilogueLwzMtlrAddi (+blr).
                        if (is_load && n == 3 && (k + n + 2) < opt_count && mk.rd != mk.ra)
                        {
                          const MicroOp& e1 = opt[k + n + 1];
                          const MicroOp& e2 = opt[k + n + 2];
                          if (e1.op == MicroOpCode::MTSPR_RAW && e1.imm == SPR_LR &&
                              e1.rd == mk.rd && e2.op == MicroOpCode::ADD_IMM32 &&
                              e2.rd == mk.ra && e2.ra == mk.ra &&
                              static_cast<u32>(s32{static_cast<s16>(e2.imm)}) == e2.imm)
                          {
                            break;
                          }
                        }
                        ++n;
                        // A load that overwrites shared_ra must end the burst.
                        if (is_load && mk.rd == shared_ra)
                          break;
                      }
                    }
                    if (n >= 3)
                    {
                      QuadMemOperands qops{};
                      qops.ra = shared_ra;
                      qops.count = static_cast<u8>(n);
                      for (u32 q = 0; q < n; ++q)
                      {
                        const MicroOp& mk = opt[k + q];
                        qops.regs[q] = mk.rd;
                        qops.off[q] = static_cast<s16>(mk.imm & 0xFFFFu);
                      }
                      prev_micro_record = nullptr;
                      last_micro_record = nullptr;
                      last_epilogue_record = nullptr;
                      const int qkind = is_load ? 0 : 1;
                      WriteChainable(GetQuadMemCallback(qkind), &qops, sizeof(qops));
                      k += n - 1;
                      continue;
                    }
                  }
                  // RewindBox CIR+: 24-byte quad ADD_IMM32 burst (3-4 ops with s16 immediates).
                  if (packed.op == MicroOpCode::ADD_IMM32 &&
                      static_cast<u32>(s32{static_cast<s16>(packed.imm)}) == packed.imm)
                  {
                    u32 n = 1;
                    while (n < 4 && (k + n) < opt_count)
                    {
                      const MicroOp& mk = opt[k + n];
                      if (mk.op != MicroOpCode::ADD_IMM32 ||
                          static_cast<u32>(s32{static_cast<s16>(mk.imm)}) != mk.imm)
                        break;
                      ++n;
                    }
                    if (n >= 3)
                    {
                      QuadAddImmOperands qops{};
                      for (u32 q = 0; q < n; ++q)
                      {
                        const MicroOp& mk = opt[k + q];
                        qops.rd[q] = mk.rd;
                        qops.ra[q] = mk.ra;
                        qops.imm[q] = static_cast<s16>(mk.imm);
                      }
                      if (n == 3)
                      {
                        qops.rd[3] = qops.rd[2];
                        qops.ra[3] = qops.rd[2];
                        qops.imm[3] = 0;
                      }
                      prev_micro_record = nullptr;
                      last_micro_record = nullptr;
                      last_epilogue_record = nullptr;
                      WriteChainable(AnyCallback{QuadAddImm}, &qops, sizeof(qops));
                      k += n - 1;
                      continue;
                    }
                  }
                }
                // Greedy pairing: this op and the next one as a single fused record when the pair
                // has one (s_micro_pairs: MAIN_CIR_MICRO_PAIRS).
                if (s_micro_pairs && k + 1 < opt_count)
                {
                  const MicroOp& next_packed = opt[k + 1];
                  if (const AnyCallback pair =
                          MicroOpHandlers::GetPair(packed.op, next_packed.op))
                  {
                    const MicroOpPayload both[2] = {
                        {packed.rd, packed.ra, packed.rb, packed.rc, packed.imm},
                        {next_packed.rd, next_packed.ra, next_packed.rb, next_packed.rc,
                         next_packed.imm}};
                    prev_micro_record = nullptr;
                    last_micro_record = nullptr;  // not a lone compare: nothing for CmpBranch to fuse
                    last_epilogue_record = nullptr;
                    WriteChainable(pair, both, sizeof(both));
                    ++k;
                    continue;
                  }
                }
                const MicroOpPayload record = {packed.rd, packed.ra, packed.rb, packed.rc, packed.imm};
                const auto code = static_cast<size_t>(packed.op);
                prev_micro_record = last_micro_record;
                prev_micro = last_micro;
                last_micro_record = GetWritableCodePtr();
                last_micro = packed;
                last_epilogue_record = nullptr;
                WriteChainable(MicroOpHandlers::table[code], &record, sizeof(record));
              }
              last_micro_index = last_idx;
              last_epilogue_index = last_idx;
              return;
            }
            ExecuteMicroOpsValidateOperands vop{};
            vop.count = mop.count;
            std::copy(std::begin(mop.ops), std::begin(mop.ops) + mop.count, std::begin(vop.ops));
            vop.current_pc = mop.current_pc;
            vop.interpreter = &interpreter;
            vop.generic_count = 0;
            for (u32 g = first_idx; g <= last_idx &&
                                    vop.generic_count < ExecuteMicroOpsValidateOperands::kMaxOps;
                 ++g)
            {
              const PPCAnalyst::CodeOp& orig = m_code_buffer[g];
              if (orig.skip)
                continue;
              vop.generic_func[vop.generic_count] = Interpreter::GetInterpreterOp(orig.inst);
              vop.generic_inst[vop.generic_count] = orig.inst;
              ++vop.generic_count;
            }
            // iCube: exclude the dead-flag-eliminated CR fields from the validate CR compare (the fused
            // run skipped them; the generic reference computed them). Empty when dead-flag-elim is off.
            vop.elim_cr_mask = static_cast<u32>(static_cast<u8>(packed_elim_cr.m_val));
            Write(CallbackCast(ExecuteMicroOpsValidate<false>), vop);
          };

          // (a) CONST32: addis rt,r0,hi; ori rt,rt,lo  => rt = (hi<<16)|lo. Both ops are non-terminal
          // (ori never ends a block; addis here has RA==0). The next op (ori) must also be present and
          // non-LS/non-FP/non-skip. We never reach here if op.canEndBlock (guarded above).
          if (op.inst.OPCD == 15 /*addis*/ && op.inst.RA == 0 &&
              (i + 1) < code_block.m_num_instructions)
          {
            PPCAnalyst::CodeOp& op2 = m_code_buffer[i + 1];
            if (!op2.skip && (op2.opinfo->flags & (FL_LOADSTORE | FL_USE_FPU)) == 0 &&
                op2.inst.OPCD == 24 /*ori*/ && op2.inst.RA == op.inst.RD &&
                op2.inst.RS == op.inst.RD)
            {
              ExecuteMicroOpsOperands mop{};
              mop.count = 1;
              mop.current_pc = js.compilerPC;
              MicroOp& mu = mop.ops[0];
              mu.op = MicroOpCode::CONST32;
              mu.rd = op.inst.RD;
              const u32 hi = static_cast<u32>(static_cast<s16>(op.inst.SIMM_16));
              const u32 lo = static_cast<u32>(op2.inst.UIMM & 0xFFFFu);
              mu.imm = (hi << 16) | lo;

              js.downcountAmount += op2.opinfo->num_cycles;  // op[i] (addis) charged at loop top
              emit_fused(mop, i, i + 1);  // consumes addis (op[i]) + ori (op[i+1]); neither ends block
              i += 1;       // consume op2; outer ++i lands past it
              continue;
            }
          }

          // (b) CONST32_ADDRA: addis rt,ra,hi; ori rt,rt,lo  => rt = GPR[ra] + ((hi<<16)|lo).
          if (op.inst.OPCD == 15 /*addis*/ && op.inst.RA != 0 &&
              (i + 1) < code_block.m_num_instructions)
          {
            PPCAnalyst::CodeOp& op2 = m_code_buffer[i + 1];
            if (!op2.skip && (op2.opinfo->flags & (FL_LOADSTORE | FL_USE_FPU)) == 0 &&
                op2.inst.OPCD == 24 /*ori*/ && op2.inst.RA == op.inst.RD &&
                op2.inst.RS == op.inst.RD)
            {
              ExecuteMicroOpsOperands mop{};
              mop.count = 1;
              mop.current_pc = js.compilerPC;
              MicroOp& mu = mop.ops[0];
              mu.op = MicroOpCode::CONST32_ADDRA;
              mu.rd = op.inst.RD;
              mu.ra = op.inst.RA;
              const u32 hi = static_cast<u32>(static_cast<s16>(op.inst.SIMM_16));
              const u32 lo = static_cast<u32>(op2.inst.UIMM & 0xFFFFu);
              mu.imm = (hi << 16) | lo;

              js.downcountAmount += op2.opinfo->num_cycles;
              emit_fused(mop, i, i + 1);  // consumes addis (op[i]) + ori (op[i+1])
              i += 1;
              continue;
            }
          }

          // (c) Pack a run of simple ALU ops into one ExecuteMicroOps. We never start a run on a
          // terminal (guarded above) and HARD-STOP before packing any canEndBlock op, so the terminal
          // is left for its own iteration.
          // iCube: integer load/stores the direct-pointer path covers pack as MEM_* micro-ops, so a
          // load or store no longer ends the run (it used to cost a tape dispatch of its own AND split
          // the ALU run around it). Off under the validate harness: its reference double-run cannot
          // repeat an MMIO access.
          auto mem_micro_op = [&](const PPCAnalyst::CodeOp& c) -> std::optional<MicroOp> {
            if (!load_store_fast || !s_mem_microops || s_microop_fusion_validate || c.skip ||
                c.canEndBlock)
              return std::nullopt;
            const auto form = CI_ClassifyLoadStore(c.inst);
            if (!form)
              return std::nullopt;
            // D / X and plain / update forms are separate ops, laid out as four runs of the same
            // seven kinds (see enum class MicroOpCode).
            u32 kind_index;
            switch (form->kind)
            {
            case CIMemKind::LWZ: kind_index = 0; break;
            case CIMemKind::LBZ: kind_index = 1; break;
            case CIMemKind::LHZ: kind_index = 2; break;
            case CIMemKind::LHA: kind_index = 3; break;
            case CIMemKind::STW: kind_index = 4; break;
            case CIMemKind::STB: kind_index = 5; break;
            case CIMemKind::STH: kind_index = 6; break;
            default:
              return std::nullopt;
            }
            constexpr u32 kinds = 7;
            const MicroOpCode first = form->update ? MicroOpCode::MEM_LWZU : MicroOpCode::MEM_LWZ;
            const auto code = static_cast<MicroOpCode>(static_cast<u32>(first) +
                                                       (form->indexed ? kinds : 0) + kind_index);
            // rd doubles as RS for stores (same instruction field); imm keeps the whole word.
            return MicroOp{code,
                           static_cast<u8>(c.inst.RD),
                           static_cast<u8>(c.inst.RA),
                           static_cast<u8>(c.inst.RB),
                           0,
                           c.inst.hex};
          };

          if (is_simple_mop(op.inst) || mem_micro_op(op))
          {
            ExecuteMicroOpsOperands mop{};
            mop.count = 0;
            mop.current_pc = js.compilerPC;
            u32 last_consumed = i;

            for (u32 j = i; j < code_block.m_num_instructions &&
                            mop.count < ExecuteMicroOpsOperands::kMaxOps;
                 ++j)
            {
              PPCAnalyst::CodeOp& next = m_code_buffer[j];
              // Capture the primary op index BEFORE the ori/oris/xori/xoris fold loops advance j.
              // `next` is a reference bound at j==j_start and does NOT rebind when a fold mutates j, so
              // the post-switch cycle charge must key on j_start (not the moved j) to avoid charging
              // op[j_start] twice. Folded ops are charged inside the fold loop; op[i] at the loop top.
              const u32 j_start = j;
              // iCube WIN#2 validate cap: the validate operands carry ONE (func,inst) reference slot per
              // ORIGINAL consumed instruction, and folds (ori/oris/xori/xoris) consume MANY originals per
              // MicroOp — so the consumed-original span (j - i + 1), NOT mop.count, is what can overflow
              // generic_func[kMaxOps]. GATED on the validate flag so the lean (fusion-on/validate-off)
              // shipping path is byte-identical to before — only a validate session pays the run-split.
              // The fold loops below carry the same (jj - i) bound, identically gated.
              if (s_microop_fusion_validate && (j - i) >= ExecuteMicroOpsValidateOperands::kMaxOps)
                break;  // consumed-original span is full; leave the rest for the next iteration
              if (const auto mem_op = mem_micro_op(next))
              {
                mop.ops[mop.count++] = *mem_op;
                // The loop top charged and counted op[i]; do the same for every further consumed op.
                if (j != i)
                {
                  js.downcountAmount += next.opinfo->num_cycles;
                  ++js.numLoadStoreInst;
                }
                last_consumed = j;
                continue;
              }
              if (next.skip || (next.opinfo->flags & (FL_LOADSTORE | FL_USE_FPU)) != 0 ||
                  !is_simple_mop(next.inst) || next.canEndBlock)
              {
                break;  // hard stop: terminal / uncovered LS / FP / skip / non-simple ends the run
              }
              MicroOp& mu = mop.ops[mop.count++];
              switch (next.inst.OPCD)
              {
              case 10:  // cmpli
              {
                mu.op = MicroOpCode::CMPL_U_IMM;
                mu.rd = next.inst.CRFD;
                mu.ra = next.inst.RA;
                mu.rb = 0;
                mu.rc = 0;
                mu.imm = next.inst.UIMM;
                goto end_pack_switch;
              }
              case 11:  // cmpi
              {
                mu.op = MicroOpCode::CMP_S_IMM;
                mu.rd = next.inst.CRFD;
                mu.ra = next.inst.RA;
                mu.rb = 0;
                mu.rc = 0;
                mu.imm = static_cast<u16>(next.inst.SIMM_16);  // keep 16-bit immediate
                goto end_pack_switch;
              }
              case 7:  // mulli
                mu.op = MicroOpCode::MULLI;
                mu.rd = next.inst.RD;
                mu.ra = next.inst.RA;
                mu.imm = static_cast<u32>(next.inst.SIMM_16);
                break;
              case 8:  // subfic
                mu.op = MicroOpCode::SUBFIC;
                mu.rd = next.inst.RD;
                mu.ra = next.inst.RA;
                mu.imm = static_cast<u32>(next.inst.SIMM_16);
                break;
              case 12:  // addic
              case 13:  // addic. (always records; bit 0 is immediate data, not Rc)
                mu.op = MicroOpCode::ADDIC;
                mu.rd = next.inst.RD;
                mu.ra = next.inst.RA;
                mu.rc = next.inst.OPCD == 13 ? 1 : 0;
                mu.imm = static_cast<u32>(next.inst.SIMM_16);
                break;
              case 14:  // addi
                if (next.inst.RA == 0)
                {
                  // li: a plain constant, so the handler needs no rA == 0 test.
                  mu.op = MicroOpCode::CONST32;
                  mu.rd = next.inst.RD;
                  mu.imm = static_cast<u32>(s32{next.inst.SIMM_16});
                  break;
                }
                // rA != 0: the sign-extended immediate is precomputed, the handler is one add.
                mu.op = MicroOpCode::ADD_IMM32;
                mu.rd = next.inst.RD;
                mu.ra = next.inst.RA;
                mu.imm = static_cast<u32>(s32{next.inst.SIMM_16});
                break;
              case 15:  // addis
                if (next.inst.RA == 0)
                {
                  mu.op = MicroOpCode::CONST32;  // lis
                  mu.rd = next.inst.RD;
                  mu.imm = static_cast<u32>(s32{next.inst.SIMM_16}) << 16;
                  break;
                }
                mu.op = MicroOpCode::ADD_IMM32;
                mu.rd = next.inst.RD;
                mu.ra = next.inst.RA;
                mu.imm = static_cast<u32>(s32{next.inst.SIMM_16}) << 16;
                break;
              case 20:  // rlwimix
                mu.op = MicroOpCode::RLWIMI_IMM;
                mu.rd = next.inst.RA;  // destination RA
                mu.ra = next.inst.RS;  // source RS
                // The rotate amount and the MB..ME mask are constants: decode them once, here.
                mu.rb = static_cast<u8>(next.inst.SH & 31u);
                mu.rc = rc_of(next);
                mu.imm = MakeRotationMask(next.inst.MB & 31u, next.inst.ME & 31u);
                break;
              case 21:  // rlwinm/rlwinm.
                mu.op = MicroOpCode::RLWINM_IMM;
                mu.rd = next.inst.RA;  // destination RA
                mu.ra = next.inst.RS;  // source RS
                mu.rb = static_cast<u8>(next.inst.SH & 31u);
                mu.rc = rc_of(next);
                mu.imm = MakeRotationMask(next.inst.MB & 31u, next.inst.ME & 31u);
                {
                  // NOP elimination: rlwinm rA,rA,0,0,31 with Rc==0
                  const bool full_mask = (next.inst.SH & 31u) == 0 && (next.inst.MB & 31u) == 0 &&
                                         (next.inst.ME & 31u) == 31;
                  if (full_mask && next.inst.RA == next.inst.RS && next.inst.Rc == 0)
                  {
                    --mop.count;  // drop this op from the batch
                    goto end_pack_switch;
                  }
                  if (full_mask && mu.rc == 0)
                  {
                    mu.op = MicroOpCode::ADD_IMM32;
                    mu.rb = 0;
                    mu.imm = 0;
                  }
                }
                break;
              case 23:  // rlwnmx
                mu.op = MicroOpCode::RLWNM_VAR;
                mu.rd = next.inst.RA;  // destination RA
                mu.ra = next.inst.RS;  // source RS
                mu.rb = next.inst.RB;  // variable shift from RB
                mu.rc = rc_of(next);
                // Precompute the constant MB..ME mask once at compile time (matches RLWINM_IMM).
                mu.imm = MakeRotationMask(next.inst.MB & 31u, next.inst.ME & 31u);
                break;
              case 24:  // ori
                mu.op = MicroOpCode::ORI;
                mu.rd = next.inst.RA;  // destination is RA
                mu.ra = next.inst.RS;  // source is RS
                mu.imm = static_cast<u32>(next.inst.UIMM);
                {
                  // NOP elimination: ori rA,rA,0
                  if (next.inst.RA == next.inst.RS && (next.inst.UIMM & 0xFFFFu) == 0)
                  {
                    --mop.count;
                    goto end_pack_switch;
                  }
                  // Fold consecutive ori RA, RA, uimm (only valid when rt == rs; when rt != rs,
                  // a second ori rt, rs, imm2 overwrites rt from unmodified rs instead of ORing).
                  const u8 rt = next.inst.RA;
                  const u8 rs = next.inst.RS;
                  u32 combined = mu.imm & 0xFFFFu;
                  u32 jj = j + 1;
                  // (jj - i) bound: keep the consumed-original span within the validate reference array.
                  // GATED on the validate flag so the lean shipping fold is byte-identical to before.
                  while (rt == rs && jj < code_block.m_num_instructions &&
                         (!s_microop_fusion_validate ||
                          (jj - i) < ExecuteMicroOpsValidateOperands::kMaxOps))
                  {
                    PPCAnalyst::CodeOp& n2 = m_code_buffer[jj];
                    if (n2.skip || (n2.opinfo->flags & (FL_LOADSTORE | FL_USE_FPU)) != 0 ||
                        !is_simple_mop(n2.inst) || n2.canEndBlock)
                      break;
                    if (n2.inst.OPCD != 24 /*ori*/ || n2.inst.RA != rt || n2.inst.RS != rs)
                      break;
                    combined |= static_cast<u32>(n2.inst.UIMM & 0xFFFFu);
                    js.downcountAmount += n2.opinfo->num_cycles;
                    j = jj;  // consume
                    ++jj;
                  }
                  mu.imm = combined;
                  if (combined == 0)
                  {
                    mu.op = MicroOpCode::ADD_IMM32;
                    mu.rb = 0;
                    mu.rc = 0;
                  }
                }
                break;
              case 25:  // oris
                mu.op = MicroOpCode::ORIS;
                mu.rd = next.inst.RA;  // destination is RA
                mu.ra = next.inst.RS;  // source is RS
                mu.imm = static_cast<u32>(next.inst.UIMM);
                {
                  // NOP elimination: oris rA,rA,0
                  if (next.inst.RA == next.inst.RS && (next.inst.UIMM & 0xFFFFu) == 0)
                  {
                    --mop.count;
                    goto end_pack_switch;
                  }
                  // Fold consecutive oris RA, RA, uimm (only valid when rt == rs).
                  const u8 rt = next.inst.RA;
                  const u8 rs = next.inst.RS;
                  u32 combined = mu.imm & 0xFFFFu;
                  u32 jj = j + 1;
                  // (jj - i) bound: keep the consumed-original span within the validate reference array.
                  // GATED on the validate flag so the lean shipping fold is byte-identical to before.
                  while (rt == rs && jj < code_block.m_num_instructions &&
                         (!s_microop_fusion_validate ||
                          (jj - i) < ExecuteMicroOpsValidateOperands::kMaxOps))
                  {
                    PPCAnalyst::CodeOp& n2 = m_code_buffer[jj];
                    if (n2.skip || (n2.opinfo->flags & (FL_LOADSTORE | FL_USE_FPU)) != 0 ||
                        !is_simple_mop(n2.inst) || n2.canEndBlock)
                      break;
                    if (n2.inst.OPCD != 25 /*oris*/ || n2.inst.RA != rt || n2.inst.RS != rs)
                      break;
                    combined |= static_cast<u32>(n2.inst.UIMM & 0xFFFFu);
                    js.downcountAmount += n2.opinfo->num_cycles;
                    j = jj;
                    ++jj;
                  }
                  mu.imm = combined;
                }
                break;
              case 26:  // xori
                mu.op = MicroOpCode::XORI;
                mu.rd = next.inst.RA;  // destination is RA
                mu.ra = next.inst.RS;  // source is RS
                mu.imm = static_cast<u32>(next.inst.UIMM);
                {
                  // NOP elimination: xori rA,rA,0
                  if (next.inst.RA == next.inst.RS && (next.inst.UIMM & 0xFFFFu) == 0)
                  {
                    --mop.count;
                    goto end_pack_switch;
                  }
                  // Fold consecutive xori RA, RA, uimm (only valid when rt == rs).
                  const u8 rt = next.inst.RA;
                  const u8 rs = next.inst.RS;
                  u32 combined = mu.imm & 0xFFFFu;
                  u32 jj = j + 1;
                  // (jj - i) bound: keep the consumed-original span within the validate reference array.
                  // GATED on the validate flag so the lean shipping fold is byte-identical to before.
                  while (rt == rs && jj < code_block.m_num_instructions &&
                         (!s_microop_fusion_validate ||
                          (jj - i) < ExecuteMicroOpsValidateOperands::kMaxOps))
                  {
                    PPCAnalyst::CodeOp& n2 = m_code_buffer[jj];
                    if (n2.skip || (n2.opinfo->flags & (FL_LOADSTORE | FL_USE_FPU)) != 0 ||
                        !is_simple_mop(n2.inst) || n2.canEndBlock)
                      break;
                    if (n2.inst.OPCD != 26 /*xori*/ || n2.inst.RA != rt || n2.inst.RS != rs)
                      break;
                    combined ^= static_cast<u32>(n2.inst.UIMM & 0xFFFFu);
                    js.downcountAmount += n2.opinfo->num_cycles;
                    j = jj;
                    ++jj;
                  }
                  mu.imm = combined;
                  if (combined == 0)
                  {
                    mu.op = MicroOpCode::ADD_IMM32;
                    mu.rb = 0;
                    mu.rc = 0;
                  }
                }
                break;
              case 27:  // xoris
                mu.op = MicroOpCode::XORIS;
                mu.rd = next.inst.RA;  // destination is RA
                mu.ra = next.inst.RS;  // source is RS
                mu.imm = static_cast<u32>(next.inst.UIMM);
                {
                  // NOP elimination: xoris rA,rA,0
                  if (next.inst.RA == next.inst.RS && (next.inst.UIMM & 0xFFFFu) == 0)
                  {
                    --mop.count;
                    goto end_pack_switch;
                  }
                  // Fold consecutive xoris RA, RA, uimm (only valid when rt == rs).
                  const u8 rt = next.inst.RA;
                  const u8 rs = next.inst.RS;
                  u32 combined = mu.imm & 0xFFFFu;
                  u32 jj = j + 1;
                  // (jj - i) bound: keep the consumed-original span within the validate reference array.
                  // GATED on the validate flag so the lean shipping fold is byte-identical to before.
                  while (rt == rs && jj < code_block.m_num_instructions &&
                         (!s_microop_fusion_validate ||
                          (jj - i) < ExecuteMicroOpsValidateOperands::kMaxOps))
                  {
                    PPCAnalyst::CodeOp& n2 = m_code_buffer[jj];
                    if (n2.skip || (n2.opinfo->flags & (FL_LOADSTORE | FL_USE_FPU)) != 0 ||
                        !is_simple_mop(n2.inst) || n2.canEndBlock)
                      break;
                    if (n2.inst.OPCD != 27 /*xoris*/ || n2.inst.RA != rt || n2.inst.RS != rs)
                      break;
                    combined ^= static_cast<u32>(n2.inst.UIMM & 0xFFFFu);
                    js.downcountAmount += n2.opinfo->num_cycles;
                    j = jj;
                    ++jj;
                  }
                  mu.imm = combined;
                }
                break;
              case 28:  // andi.
                mu.op = MicroOpCode::ANDI;
                mu.rd = next.inst.RA;  // destination is RA (recording variant)
                mu.ra = next.inst.RS;  // source is RS
                mu.imm = static_cast<u32>(next.inst.UIMM);
                break;
              case 29:  // andis.
                mu.op = MicroOpCode::ANDIS;
                mu.rd = next.inst.RA;  // destination is RA (recording variant)
                mu.ra = next.inst.RS;  // source is RS
                mu.imm = static_cast<u32>(next.inst.UIMM);
                break;
              case 31:  // X-form logicals/shifts/misc
              {
                switch (next.inst.SUBOP10)
                {
                case 0:  // cmp
                {
                  mu.op = MicroOpCode::CMP_S_RR;
                  mu.rd = next.inst.CRFD;
                  mu.ra = next.inst.RA;
                  mu.rb = next.inst.RB;
                  mu.rc = 0;
                  mu.imm = 0;
                  goto end_pack_switch;
                }
                case 32:  // cmpl
                {
                  mu.op = MicroOpCode::CMPL_U_RR;
                  mu.rd = next.inst.CRFD;
                  mu.ra = next.inst.RA;
                  mu.rb = next.inst.RB;
                  mu.rc = 0;
                  mu.imm = 0;
                  goto end_pack_switch;
                }
                case 28:  // andx
                  mu.op = MicroOpCode::AND_RR;
                  break;
                case 444:  // orx
                  if (next.inst.RS == next.inst.RB && rc_of(next) == 0)
                  {
                    // mr rA, rS: single-load ADD_IMM32(imm=0) shares BTB/I-cache & pairs freely.
                    if (next.inst.RA == next.inst.RS && next.inst.Rc == 0)
                    {
                      --mop.count;
                      goto end_pack_switch;
                    }
                    mu.op = MicroOpCode::ADD_IMM32;
                    mu.rd = next.inst.RA;
                    mu.ra = next.inst.RS;
                    mu.rb = 0;
                    mu.rc = 0;
                    mu.imm = 0;
                    goto end_pack_switch;
                  }
                  mu.op = MicroOpCode::OR_RR;
                  break;
                case 316:  // xorx
                  mu.op = MicroOpCode::XOR_RR;
                  break;
                case 60:  // andcx
                  mu.op = MicroOpCode::ANDC_RR;
                  break;
                case 412:  // orcx
                  mu.op = MicroOpCode::ORC_RR;
                  break;
                case 476:  // nandx
                  mu.op = MicroOpCode::NAND_RR;
                  break;
                case 124:  // norx
                  mu.op = MicroOpCode::NOR_RR;
                  break;
                case 284:  // eqvx
                  mu.op = MicroOpCode::EQV_RR;
                  break;
                case 104:  // negx
                case 616:  // negox (OE)
                {
                  mu.op = MicroOpCode::NEG;
                  mu.rd = next.inst.RD;
                  mu.ra = next.inst.RA;
                  mu.rc = rc_of(next);
                  mu.imm = (next.inst.SUBOP10 == 616) ? 1u : 0u;  // imm bit0 -> OE
                  goto end_pack_switch;
                }
                case 235:  // mullwx
                case 747:  // mullwox (OE)
                case 491:  // divwx
                case 1003: // divwox (OE)
                case 459:  // divwux
                case 971:  // divwuox (OE)
                case 75:   // mulhwx
                case 11:   // mulhwux
                {
                  const u32 subop = next.inst.SUBOP10;
                  const u32 base = subop & 0x1FF;  // strip the OE bit
                  mu.op = base == 235 ? MicroOpCode::MULLW :
                          base == 491 ? MicroOpCode::DIVW :
                          base == 459 ? MicroOpCode::DIVWU :
                          base == 75  ? MicroOpCode::MULHW :
                                        MicroOpCode::MULHWU;
                  mu.rd = next.inst.RD;
                  mu.ra = next.inst.RA;
                  mu.rb = next.inst.RB;
                  mu.rc = rc_of(next);
                  mu.imm = (subop & 0x200) != 0 ? 1u : 0u;  // imm bit0 -> OE (never set for mulhw*)
                  goto end_pack_switch;
                }
                case 339:  // mfspr (LR/CTR only, see is_simple_mop)
                case 467:  // mtspr (LR/CTR only)
                {
                  mu.op = next.inst.SUBOP10 == 339 ? MicroOpCode::MFSPR_RAW : MicroOpCode::MTSPR_RAW;
                  mu.rd = next.inst.RD;  // RS for mtspr: same field
                  mu.imm = ((next.inst.SPR & 0x1F) << 5) + ((next.inst.SPR >> 5) & 0x1F);
                  goto end_pack_switch;
                }
                case 266:  // addx
                case 778:  // addox (OE)
                {
                  mu.op = MicroOpCode::ADD_RR;
                  mu.rd = next.inst.RD;
                  mu.ra = next.inst.RA;
                  mu.rb = next.inst.RB;
                  mu.rc = rc_of(next);
                  mu.imm = (next.inst.SUBOP10 == 778) ? 1u : 0u;  // imm bit0 -> OE
                  goto end_pack_switch;
                }
                case 10:   // addcx
                case 522:  // addcox (OE)
                {
                  mu.op = MicroOpCode::ADDC_RR;
                  mu.rd = next.inst.RD;
                  mu.ra = next.inst.RA;
                  mu.rb = next.inst.RB;
                  mu.rc = rc_of(next);
                  mu.imm = (next.inst.SUBOP10 == 522) ? 1u : 0u;
                  goto end_pack_switch;
                }
                case 138:  // addex
                case 650:  // addeox (OE)
                {
                  mu.op = MicroOpCode::ADDE_RR;
                  mu.rd = next.inst.RD;
                  mu.ra = next.inst.RA;
                  mu.rb = next.inst.RB;
                  mu.rc = rc_of(next);
                  mu.imm = (next.inst.SUBOP10 == 650) ? 1u : 0u;
                  goto end_pack_switch;
                }
                case 234:  // addmex
                case 746:  // addmeox (OE)
                {
                  mu.op = MicroOpCode::ADDME;
                  mu.rd = next.inst.RD;
                  mu.ra = next.inst.RA;
                  mu.rb = 0;
                  mu.rc = rc_of(next);
                  mu.imm = (next.inst.SUBOP10 == 746) ? 1u : 0u;
                  goto end_pack_switch;
                }
                case 202:  // addzex
                case 714:  // addzeox (OE)
                {
                  mu.op = MicroOpCode::ADDZE;
                  mu.rd = next.inst.RD;
                  mu.ra = next.inst.RA;
                  mu.rb = 0;
                  mu.rc = rc_of(next);
                  mu.imm = (next.inst.SUBOP10 == 714) ? 1u : 0u;
                  goto end_pack_switch;
                }
                case 40:   // subfx
                case 552:  // subfox (OE)
                {
                  mu.op = MicroOpCode::SUBF_RR;
                  mu.rd = next.inst.RD;
                  mu.ra = next.inst.RA;
                  mu.rb = next.inst.RB;
                  mu.rc = rc_of(next);
                  mu.imm = (next.inst.SUBOP10 == 552) ? 1u : 0u;
                  goto end_pack_switch;
                }
                case 8:    // subfcx
                case 520:  // subfcox (OE)
                {
                  mu.op = MicroOpCode::SUBFC_RR;
                  mu.rd = next.inst.RD;
                  mu.ra = next.inst.RA;
                  mu.rb = next.inst.RB;
                  mu.rc = rc_of(next);
                  mu.imm = (next.inst.SUBOP10 == 520) ? 1u : 0u;
                  goto end_pack_switch;
                }
                case 136:  // subfex
                case 648:  // subfeox (OE)
                {
                  mu.op = MicroOpCode::SUBFE_RR;
                  mu.rd = next.inst.RD;
                  mu.ra = next.inst.RA;
                  mu.rb = next.inst.RB;
                  mu.rc = rc_of(next);
                  mu.imm = (next.inst.SUBOP10 == 648) ? 1u : 0u;
                  goto end_pack_switch;
                }
                case 232:  // subfmex
                case 744:  // subfmeox (OE)
                {
                  mu.op = MicroOpCode::SUBFME;
                  mu.rd = next.inst.RD;
                  mu.ra = next.inst.RA;
                  mu.rb = 0;
                  mu.rc = rc_of(next);
                  mu.imm = (next.inst.SUBOP10 == 744) ? 1u : 0u;
                  goto end_pack_switch;
                }
                case 200:  // subfzex
                case 712:  // subfzeox (OE)
                {
                  mu.op = MicroOpCode::SUBFZE;
                  mu.rd = next.inst.RD;
                  mu.ra = next.inst.RA;
                  mu.rb = 0;
                  mu.rc = rc_of(next);
                  mu.imm = (next.inst.SUBOP10 == 712) ? 1u : 0u;
                  goto end_pack_switch;
                }
                case 26:  // cntlzwx
                  mu.op = MicroOpCode::CNTLZW;
                  mu.rd = next.inst.RA;
                  mu.ra = next.inst.RS;
                  mu.rb = 0;
                  mu.rc = rc_of(next);
                  mu.imm = 0;
                  goto end_pack_switch;
                case 954:  // extsbx
                  mu.op = MicroOpCode::EXTSB;
                  mu.rd = next.inst.RA;
                  mu.ra = next.inst.RS;
                  mu.rb = 0;
                  mu.rc = rc_of(next);
                  mu.imm = 0;
                  goto end_pack_switch;
                case 922:  // extshx
                  mu.op = MicroOpCode::EXTSH;
                  mu.rd = next.inst.RA;
                  mu.ra = next.inst.RS;
                  mu.rb = 0;
                  mu.rc = rc_of(next);
                  mu.imm = 0;
                  goto end_pack_switch;
                case 24:  // slwx
                  mu.op = MicroOpCode::SLW_VAR;
                  mu.rd = next.inst.RA;
                  mu.ra = next.inst.RS;
                  mu.rb = next.inst.RB;
                  mu.rc = rc_of(next);
                  mu.imm = 0;
                  goto end_pack_switch;
                case 536:  // srwx
                  mu.op = MicroOpCode::SRW_VAR;
                  mu.rd = next.inst.RA;
                  mu.ra = next.inst.RS;
                  mu.rb = next.inst.RB;
                  mu.rc = rc_of(next);
                  mu.imm = 0;
                  goto end_pack_switch;
                case 792:  // srawx
                  mu.op = MicroOpCode::SRAW_VAR;
                  mu.rd = next.inst.RA;
                  mu.ra = next.inst.RS;
                  mu.rb = next.inst.RB;
                  mu.rc = rc_of(next);
                  mu.imm = 0;
                  goto end_pack_switch;
                case 824:  // srawix
                  mu.op = MicroOpCode::SRAWI_IMM;
                  mu.rd = next.inst.RA;
                  mu.ra = next.inst.RS;
                  mu.rb = 0;
                  mu.rc = rc_of(next);
                  mu.imm = static_cast<u32>(next.inst.SH & 31u);
                  goto end_pack_switch;
                default:
                  // Not supported; undo reservation and stop packing.
                  --mop.count;
                  j = code_block.m_num_instructions;  // force stop
                  goto end_pack_switch;
                }
                // Common reg-reg logicals fallthrough: set standard fields.
                mu.rd = next.inst.RA;
                mu.ra = next.inst.RS;
                mu.rb = next.inst.RB;
                mu.rc = rc_of(next);
                mu.imm = 0;
                break;
              }
              default:
                --mop.count;
                j = code_block.m_num_instructions;  // force stop
                break;
              }
            end_pack_switch:

              // iCube: record the CR fields this packed op had its record bit eliminated on (rc_of cleared
              // mu.rc), so the fusion validate can exclude them from its all-8-field CR compare. Keyed on
              // the per-op CodeOp (`next` == op[j_start]); only when the op was actually committed
              // (j < num: the force-stop default sets j = num and backed the op out). When the flag is off
              // DeadFlagElimApplies is bypassed and this stays empty — byte-identical to before.
              if (s_dead_flag_elim && j < code_block.m_num_instructions && DeadFlagElimApplies(next))
                packed_elim_cr |= next.crOut;

              // Charge cycles for every consumed op AFTER op[i] (charged at the loop top). Key on
              // j_start, NOT the post-fold j: `next` == op[j_start], and the fold loops already charged
              // op[j_start+1..j]. The `j < num` half suppresses the force-stop default (j set to num).
              if (j_start != i && j < code_block.m_num_instructions)
                js.downcountAmount += next.opinfo->num_cycles;

              if (j < code_block.m_num_instructions)
                last_consumed = j;
            }

            if (mop.count > 0)
            {
              // All packed ops are non-terminal (canEndBlock hard-stopped the run), so write_pc is
              // always false here. Emit one callback for the consumed run [i..last_consumed].
              emit_fused(mop, i, last_consumed);
              i = last_consumed;  // outer ++i advances to the next unconsumed op
              continue;
            }
            // mop.count == 0: either nothing matched (last_consumed == i -> fall through to the generic
            // paths so op[i] is still emitted exactly once) or we consumed a run of pure NOP-eliminated
            // ops (last_consumed > i). In the latter case the ops are correctly elided AND already
            // charged in the packer, so skip them via i = last_consumed; continue; (re-emitting them
            // through the generic path would double-charge and re-execute them).
            if (last_consumed > i)
            {
              // With validate ON, still emit a (count==0) validate callback so the generic reference
              // runs the original NOP-eliminated ops and asserts they truly produce no state change —
              // i.e. the elision was sound. With validate OFF this elides silently (lean path).
              if (s_microop_fusion_validate)
                emit_fused(mop, i, last_consumed);  // mop.count == 0; generic-only reference
              i = last_consumed;
              continue;
            }
          }
        }

        // iCube: dead CR-flag elimination (MAIN_CIR_DEAD_FLAG_ELIM). The generic Interpret and the
        // specialized dispatch both decide "set CR0/CR1" by reading inst.Rc at RUNTIME (the specialized
        // switch calls the SAME opcode-keyed Interpreter::name handler the generic path would), so clearing
        // the Rc bit in the LOCAL operand instruction word makes BOTH skip the dead CR with the identical
        // battle-tested handler — no new handlers, no flag math. We NEVER mutate op.inst / m_code_buffer
        // (that would corrupt analysis/fusion/disasm); only this local copy is touched. func is keyed on
        // the ORIGINAL op.inst (opcode-identical for Rc 0/1). DeadFlagElimApplies enforces the FL_RC_BIT/
        // FL_RC_BIT_F guard, so always-record ops (andi./compares, whose bit 0 is immediate data, not Rc)
        // are excluded — clearing their "Rc" would corrupt the immediate AND not skip the CR. The PIC path
        // below is load/store-only (DeadFlagElimApplies is false for it), so it is unaffected. This op is
        // NOT on the InterpretAndCheckExceptions path (that branch is taken earlier, above the fusion
        // block) — and crDiscardable is reset at every canCauseException op anyway, so deadCR is false
        // there by construction. When the flag is off, dead is always false and inst == op.inst -> the
        // emitted stream is byte-identical to the flag-off baseline.
        const bool dead = s_dead_flag_elim && DeadFlagElimApplies(op);
        UGeckoInstruction elim_inst = op.inst;
        if (dead)
          elim_inst.Rc = 0;
        const auto func = Interpreter::GetInterpreterOp(op.inst);
        const InterpretOperands operands = {interpreter, func, js.compilerPC, elim_inst};
        const CompactInstOperands compact_operands = {elim_inst, 0};
        const bool fc_single = (single_fpr_mask & (1u << op.inst.FC)) != 0;
        bool emitted = false;
        // iCube: direct-pointer load/store (MAIN_CIR_PIC_LOADSTORE). Emitted FIRST and supersedes the
        // specialized path for the ops it covers. The handler is picked here, per opcode/form, so the
        // unchecked record uses compact 8-byte CompactInstOperands (16 B total on the tape).
        if (!emitted && load_store_fast && !op.canEndBlock)
        {
          if (const auto fast = CI_ClassifyLoadStore(op.inst))
          {
            const AnyCallback fast_cb =
                GetLoadStoreFastCallback(fast->kind, fast->indexed, fast->update, false);
            if (fast_cb != nullptr)
            {
              WriteChainable(fast_cb, &compact_operands, sizeof(compact_operands));
              emitted = true;
            }
          }
        }
        // iCube: dead CR-flag elimination VALIDATE harness (MAIN_CIR_DEAD_FLAG_ELIM_VALIDATE). When BOTH
        // the elim flag and its validate flag are on, every eliminated op is emitted as a
        // InterpretDeadFlagValidate callback that double-runs (reference Rc-set inst vs the eliminated
        // Rc-cleared inst, the latter committed last = shipping behavior) and asserts every LIVE (non-
        // crOut) CR field matches — catching a wrongly-eliminated live flag. This supersedes the
        // specialized/generic emission for the op so the validation actually runs. Gated on `dead`, so
        // only the ops the shipping path would have eliminated pay the double-run; everything else takes
        // the unchanged paths below. Default OFF: when the validate flag is off this branch is never taken
        // and the eliminated op flows through the specialized/generic Interpret path with elim_inst.
        if (!emitted && dead && s_dead_flag_elim_validate)
        {
          // Aggregate-init the InterpretOperands base (copy-constructs its reference member) plus the two
          // added fields, mirroring SpecializedInterpretOperands' {operands, op_id} pattern. operands
          // carries the ELIMINATED (Rc-cleared) inst (the shipping run); ref_inst is the original Rc-set
          // inst (the CR reference); elim_cr_mask = op.crOut, the fields allowed to differ (all dead).
          const InterpretDeadFlagValidateOperands vop = {operands, op.inst,
                                                         static_cast<u32>(op.crOut.m_val)};
          Write(op.canEndBlock ? CallbackCast(InterpretDeadFlagValidate<true>) :
                                 CallbackCast(InterpretDeadFlagValidate<false>),
                vop);
          emitted = true;
        }
        // iCube: dead-FPRF elimination (MAIN_CIR_DEAD_FPRF_ELIM). For an arithmetic FP/PS op whose FPRF is
        // proven dead (FPRFElimApplies), emit InterpretFPRFElim — identical to the generic Interpret but
        // the handler runs inside the dead-FPRF hint window so UpdateFPRF*'s classify is skipped. `operands`
        // already carries elim_inst (with the Rc bit cleared if dead-CR elim also applied), so the two
        // eliminations COMPOSE: a `.`-form FP op with both CR1 and FPRF dead skips both. FP arithmetic ops
        // are never on the specialized whitelist or the integer-only PIC path, so this would otherwise fall
        // through to the generic Interpret below; emitting here supersedes that. When the validate flag is
        // on, route to the double-run harness instead (committed-last shipping run = the eliminated form).
        // Default OFF: when s_dead_fprf_elim is false no FP op is ever wrapped, so the stream is byte-
        // identical to the flag-off baseline AND the hint is never set true (the helpers never early-return).
        if (!emitted && s_dead_fprf_elim && (!s_accurate_fprf || FPRFElimApplies(op)) &&
            (op.opinfo->flags & FL_READ_FPRF) == 0 && op.outputFPRF)
        {
          if (s_dead_fprf_elim_validate)
          {
            Write(op.canEndBlock ? CallbackCast(InterpretFPRFElimValidate<true>) :
                                   CallbackCast(InterpretFPRFElimValidate<false>),
                  operands);
          }
          else if (const AnyCallback direct =
                       op.canEndBlock ?
                           nullptr :
                           GetInterpretDirectNoFPRFCallback(func, elim_inst.Rc == 0, fc_single))
          {
            WriteChainable(direct, &compact_operands, sizeof(compact_operands));
          }
          else if (!op.canEndBlock)
          {
            WriteChainable(AnyCallback{InterpretFPRFElimChained}, &operands, sizeof(operands));
          }
          else
          {
            Write(CallbackCast(InterpretFPRFElim<true>), operands);
          }
          emitted = true;
        }
        // iCube: route whitelisted hot ops to the specialized dispatch. We emit ONE of two marker
        // callbacks (write_pc false/true) plus a SpecializedInterpretOperands payload that carries the
        // InterpretOperands prefix verbatim and the compact op-id ExecuteOneBlock jump-tables on.
        // write_pc == op.canEndBlock, matching the generic Interpret selection. Cold/non-whitelisted
        // ops fall through to the unchanged generic emission below.
        //
        // FOUR INDEPENDENT FLAGS gate this (the four whitelists are DISJOINT, so the nested ternary is
        // unambiguous): FP load/stores (IsFpLsSpecializedOp) are gated on the default-OFF s_specialized_fp_ls
        // (MAIN_CIR_SPECIALIZED_FP_LS); paired-single quantized load/stores (IsPsqSpecializedOp) are gated on
        // the default-OFF s_specialized_psq (MAIN_CIR_SPECIALIZED_PSQ); FP + paired-single ARITHMETIC ops
        // (IsFpArithSpecializedOp) are gated on the default-OFF s_specialized_fp_arith
        // (MAIN_CIR_SPECIALIZED_FP_ARITH); every other specialized op (ALU +
        // integer LS) is gated on the default-ON s_specialized_ops. So integer specialization stays on by
        // default while FP-LS, psq, and FP/PS arith stay opt-in/A/B-able. When the relevant flag is OFF the op's marker
        // callback is never written and it falls through to the generic Interpret emit, so the flag-off
        // callback stream is byte-identical to stock. Because this whole block is inside the DoJit ELSE
        // branch (fp-exceptions+memcheck off), FP-LS/psq specialize ONLY when the generic path would have
        // used Interpret<write_pc> — so specialized ≡ generic by construction. (psq dispatch specialization
        // is ORTHOGONAL to MAIN_CIR_PSQ_FASTPATH, which optimizes COMPUTE inside the handler body.)
        if (!emitted && IsSpecializedOp(func) &&
            (IsFpLsSpecializedOp(func) ?
                 s_specialized_fp_ls :
                 (IsPsqSpecializedOp(func) ?
                      s_specialized_psq :
                      (IsFpArithSpecializedOp(func) ? s_specialized_fp_arith : s_specialized_ops))))
        {
          const SpecializedInterpretOperands spec_operands = {operands,
                                                              static_cast<u16>(SpecOpId(func))};
          if (!op.canEndBlock && !s_specialized_ops_validate)
          {
            // The direct record replaces the op-id switch for every op on the specialized list.
            if (const AnyCallback direct =
                    GetInterpretDirectCallback(func, elim_inst.Rc == 0, fc_single))
            {
              WriteChainable(direct, &compact_operands, sizeof(compact_operands));
            }
            else
            {
              WriteChainable(AnyCallback{InterpretChained}, &operands, sizeof(operands));
            }
          }
          else
          {
            Write(op.canEndBlock ? CallbackCast(InterpretSpecialized<true>) :
                                   CallbackCast(InterpretSpecialized<false>),
                  spec_operands);
          }
          emitted = true;
        }
        if (!emitted)
        {
          // iCube 2026-09-17: bcx (primary opcode 16) terminals take the inline conditional-branch
          // handler unless debugging is on (branch watch needs the generic Interpreter::bcx).
          // iCube: bc / bclr that test exactly one thing (a CR bit, or the CTR) and do not link get
          // the specialized branch. Mid-block (long blocks) it also does ContinueIfNpc's job, so no
          // such record follows; an idle-loop branch always leaves the block and takes the plain form.
          const bool is_bc = op.inst.OPCD == 16;
          const bool is_bclr = op.inst.OPCD == 19 && op.inst.SUBOP10 == 16;
          const bool bo_checks_ctr = (op.inst.BO & BO_DONT_DECREMENT_FLAG) == 0;
          const bool bo_checks_cond = (op.inst.BO & BO_DONT_CHECK_CONDITION) == 0;
          if (op.canEndBlock && (is_bc || is_bclr) && !IsDebuggingEnabled() && !op.inst.LK &&
              bo_checks_ctr != bo_checks_cond)
          {
            const bool merged_continue =
                mid_block_terminal && op.branchAction != PPCAnalyst::BranchAction::IdleLoop && !op.branchIsCtrIdleLoop;
            const u32 cr_bit = op.inst.BI & 3;
            // Fuse with the compare in front of it: the previous INSTRUCTION is a compare on the CR
            // field this branch tests, and its micro-op is the last thing on the tape.
            int fused_cmp = -1;
            if (is_bc && bo_checks_cond && i > 0 && last_micro_record != nullptr &&
                last_micro_index == i - 1 && !m_code_buffer[i - 1].skip &&
                last_micro_record + sizeof(AnyCallback) + sizeof(MicroOpPayload) == GetCodePtr() &&
                last_micro.rd == (op.inst.BI >> 2))
            {
              switch (last_micro.op)
              {
              case MicroOpCode::CMP_S_RR: fused_cmp = 0; break;
              case MicroOpCode::CMPL_U_RR: fused_cmp = 1; break;
              case MicroOpCode::CMP_S_IMM: fused_cmp = 2; break;
              case MicroOpCode::CMPL_U_IMM: fused_cmp = 3; break;
              default: break;
              }
            }
            if (fused_cmp >= 0)
            {
              const bool fuse_addi =
                  can_fold_link && cr_bit < 3 && op.branchTo != 0xFFFFFFFF && fused_cmp >= 2 &&
                  prev_micro_record != nullptr && prev_micro.op == MicroOpCode::ADD_IMM32 &&
                  prev_micro_record + sizeof(AnyCallback) + sizeof(MicroOpPayload) ==
                      last_micro_record;
              const int fuse_mem_kind =
                  (!fuse_addi && can_fold_link && cr_bit < 3 && op.branchTo != 0xFFFFFFFF &&
                   fused_cmp >= 2 && prev_micro_record != nullptr &&
                   prev_micro_record + sizeof(AnyCallback) + sizeof(MicroOpPayload) ==
                       last_micro_record) ?
                      (prev_micro.op == MicroOpCode::MEM_LWZ ? 0 :
                       prev_micro.op == MicroOpCode::MEM_LBZ ? 1 :
                       prev_micro.op == MicroOpCode::MEM_LHZ ? 2 :
                                                               -1) :
                      -1;
              if (fuse_addi)
              {
                RewindTo(prev_micro_record);
                prev_micro_record = nullptr;
                last_micro_record = nullptr;
                AddiCmpBranchLinkOperands add_cmp{};
                add_cmp.downcount = js.downcountAmount;
                add_cmp.taken_pc = op.branchTo;
                add_cmp.fallthrough_pc = js.compilerPC + 4;
                add_cmp.add_imm = prev_micro.imm;
                add_cmp.cmp_imm = last_micro.imm;
                add_cmp.add_rd = prev_micro.rd;
                add_cmp.add_ra = prev_micro.ra;
                add_cmp.cmp_ra = last_micro.ra;
                add_cmp.crfd_bo = static_cast<u8>((last_micro.rd & 7u) |
                                                  (((op.inst.BO >> 3) & 1u) << 3));
                u8* const callback_site = GetWritableCodePtr();
                WriteChainable(GetAddiCmpBranchLinkCallback(fused_cmp == 3, cr_bit), &add_cmp,
                               sizeof(add_cmp), true);
                if (!HasWriteFailed())
                {
                  u8* const edges_base = callback_site + sizeof(AnyCallback);
                  JitBlock::LinkData ld_fall{};
                  ld_fall.exitPtrs = edges_base;
#ifdef _M_ARM_64
                  ld_fall.exitFarcode = nullptr;
#endif
                  ld_fall.exitAddress = add_cmp.fallthrough_pc;
                  ld_fall.linkStatus = false;
                  ld_fall.call = false;
                  js.curBlock->linkData.push_back(ld_fall);

                  JitBlock::LinkData ld_taken{};
                  ld_taken.exitPtrs = edges_base + sizeof(CIRStaticEdge);
#ifdef _M_ARM_64
                  ld_taken.exitFarcode = nullptr;
#endif
                  ld_taken.exitAddress = op.branchTo;
                  ld_taken.linkStatus = false;
                  ld_taken.call = false;
                  js.curBlock->linkData.push_back(ld_taken);
                }
                folded_link_emitted = true;
              }
              else if (fuse_mem_kind >= 0)
              {
                RewindTo(prev_micro_record);
                prev_micro_record = nullptr;
                last_micro_record = nullptr;
                MemCmpBranchLinkOperands mem_cmp{};
                mem_cmp.downcount = js.downcountAmount;
                mem_cmp.taken_pc = op.branchTo;
                mem_cmp.fallthrough_pc = js.compilerPC + 4;
                mem_cmp.mem_inst = prev_micro.imm;
                mem_cmp.cmp_imm = last_micro.imm;
                mem_cmp.mem_rd = prev_micro.rd;
                mem_cmp.mem_ra = prev_micro.ra;
                mem_cmp.cmp_ra = last_micro.ra;
                mem_cmp.crfd_bo = static_cast<u8>((last_micro.rd & 7u) |
                                                  (((op.inst.BO >> 3) & 1u) << 3));
                u8* const callback_site = GetWritableCodePtr();
                WriteChainable(GetMemCmpBranchLinkCallback(fuse_mem_kind, fused_cmp == 3, cr_bit),
                               &mem_cmp, sizeof(mem_cmp), true);
                if (!HasWriteFailed())
                {
                  u8* const edges_base = callback_site + sizeof(AnyCallback);
                  JitBlock::LinkData ld_fall{};
                  ld_fall.exitPtrs = edges_base;
#ifdef _M_ARM_64
                  ld_fall.exitFarcode = nullptr;
#endif
                  ld_fall.exitAddress = mem_cmp.fallthrough_pc;
                  ld_fall.linkStatus = false;
                  ld_fall.call = false;
                  js.curBlock->linkData.push_back(ld_fall);

                  JitBlock::LinkData ld_taken{};
                  ld_taken.exitPtrs = edges_base + sizeof(CIRStaticEdge);
#ifdef _M_ARM_64
                  ld_taken.exitFarcode = nullptr;
#endif
                  ld_taken.exitAddress = op.branchTo;
                  ld_taken.linkStatus = false;
                  ld_taken.call = false;
                  js.curBlock->linkData.push_back(ld_taken);
                }
                folded_link_emitted = true;
              }
              else
              {
                RewindTo(last_micro_record);
                prev_micro_record = nullptr;
                last_micro_record = nullptr;
                if (can_fold_link && cr_bit < 3 && op.branchTo != 0xFFFFFFFF)
                {
                  CmpBranchLinkOperands fused_link{};
                  fused_link.downcount = js.downcountAmount;
                  fused_link.taken_pc = op.branchTo;
                  fused_link.fallthrough_pc = js.compilerPC + 4;
                  fused_link.imm = last_micro.imm;
                  fused_link.ra = last_micro.ra;
                  fused_link.rb = last_micro.rb;
                  fused_link.crfd = last_micro.rd;
                  fused_link.bo_true = static_cast<u8>((op.inst.BO >> 3) & 1u);
                  u8* const callback_site = GetWritableCodePtr();
                  WriteChainable(GetCmpBranchLinkCallback(fused_cmp, cr_bit), &fused_link,
                                 sizeof(fused_link), true);
                  if (!HasWriteFailed())
                  {
                    u8* const edges_base = callback_site + sizeof(AnyCallback);
                    JitBlock::LinkData ld_fall{};
                    ld_fall.exitPtrs = edges_base;
#ifdef _M_ARM_64
                    ld_fall.exitFarcode = nullptr;
#endif
                    ld_fall.exitAddress = fused_link.fallthrough_pc;
                    ld_fall.linkStatus = false;
                    ld_fall.call = false;
                    js.curBlock->linkData.push_back(ld_fall);

                    JitBlock::LinkData ld_taken{};
                    ld_taken.exitPtrs = edges_base + sizeof(CIRStaticEdge);
#ifdef _M_ARM_64
                    ld_taken.exitFarcode = nullptr;
#endif
                    ld_taken.exitAddress = op.branchTo;
                    ld_taken.linkStatus = false;
                    ld_taken.call = false;
                    js.curBlock->linkData.push_back(ld_taken);
                  }
                  folded_link_emitted = true;
                }
                else if (can_fold_mid_link && cr_bit < 3 && op.branchTo != 0xFFFFFFFF)
                {
                  CmpBranchMidLinkOperands mid_link{};
                  mid_link.downcount = js.downcountAmount;
                  mid_link.taken_pc = op.branchTo;
                  mid_link.imm = last_micro.imm;
                  mid_link.ra = last_micro.ra;
                  mid_link.rb = last_micro.rb;
                  mid_link.crfd = last_micro.rd;
                  mid_link.bo_true = static_cast<u8>((op.inst.BO >> 3) & 1u);
                  u8* const callback_site = GetWritableCodePtr();
                  last_epilogue_record = nullptr;
                  WriteChainable(GetCmpBranchMidLinkCallback(fused_cmp, cr_bit), &mid_link,
                                 sizeof(mid_link), false);
                  if (!HasWriteFailed())
                  {
                    JitBlock::LinkData ld_taken{};
                    ld_taken.exitPtrs = callback_site + sizeof(AnyCallback);
#ifdef _M_ARM_64
                    ld_taken.exitFarcode = nullptr;
#endif
                    ld_taken.exitAddress = op.branchTo;
                    ld_taken.linkStatus = false;
                    ld_taken.call = false;
                    js.curBlock->linkData.push_back(ld_taken);
                  }
                  folded_mid_link_emitted = true;
                }
                else
                {
                  const CmpBranchOperands fused_operands = {js.compilerPC, op.inst, 0,
                                                            last_micro.ra,  last_micro.rb,
                                                            last_micro.rd,  0,
                                                            last_micro.imm, 0};
                  cond_branch_record = merged_continue ? GetWritableCodePtr() : nullptr;
                  cond_branch_size = sizeof(fused_operands);
                  WriteChainable(GetCmpBranchCallback(fused_cmp, cr_bit, merged_continue),
                                 &fused_operands, sizeof(fused_operands), merged_continue);
                }
              }
            }
            else
            {
              const AnyCallback folded_mid_bc =
                  (can_fold_mid_link && !is_bclr && op.branchTo != 0xFFFFFFFF) ?
                      GetBranchCondMidLinkCallback(cr_bit, bo_checks_ctr) :
                      nullptr;
              const AnyCallback folded_bc =
                  (can_fold_link &&
                   (is_bclr ? (op.branchTo == 0xFFFFFFFF && s_dyn_linking && !bo_checks_ctr) :
                              op.branchTo != 0xFFFFFFFF)) ?
                      (is_bclr ? GetCondBlrLinkCallback(cr_bit) :
                                 GetBranchCondLinkCallback(cr_bit, bo_checks_ctr)) :
                      nullptr;
              if (folded_mid_bc != nullptr)
              {
                const u8 bo_val = bo_checks_ctr ? static_cast<u8>((op.inst.BO >> 1) & 1u) :
                                                  static_cast<u8>((op.inst.BO >> 3) & 1u);
                CondBranchMidLinkOperands mid_bc{};
                mid_bc.downcount = js.downcountAmount;
                mid_bc.taken_pc = op.branchTo;
                mid_bc.crfd = static_cast<u8>(op.inst.BI >> 2);
                mid_bc.bo_val = bo_val;
                u8* const callback_site = GetWritableCodePtr();
                prev_micro_record = nullptr;
                last_micro_record = nullptr;
                last_epilogue_record = nullptr;
                WriteChainable(folded_mid_bc, &mid_bc, sizeof(mid_bc), false);
                if (!HasWriteFailed())
                {
                  JitBlock::LinkData ld_taken{};
                  ld_taken.exitPtrs = callback_site + sizeof(AnyCallback);
#ifdef _M_ARM_64
                  ld_taken.exitFarcode = nullptr;
#endif
                  ld_taken.exitAddress = op.branchTo;
                  ld_taken.linkStatus = false;
                  ld_taken.call = false;
                  js.curBlock->linkData.push_back(ld_taken);
                }
                folded_mid_link_emitted = true;
              }
              else if (folded_bc != nullptr)
              {
                const u8 bo_val = bo_checks_ctr ? static_cast<u8>((op.inst.BO >> 1) & 1u) :
                                                  static_cast<u8>((op.inst.BO >> 3) & 1u);
                u8* const callback_site = GetWritableCodePtr();
                if (is_bclr)
                {
                  CondBlrLinkOperands cond_blr{};
                  cond_blr.link.downcount = js.downcountAmount;
                  cond_blr.link.expected_pc = js.compilerPC + 4;
                  cond_blr.link.feature_flags = static_cast<u32>(js.curBlock->feature_flags);
                  cond_blr.link.num_load_stores = js.numLoadStoreInst;
                  cond_blr.link.num_fp_inst = js.numFloatingPointInst;
                  cond_blr.link.entry_pc = js.blockStart;
                  cond_blr.link.exit_kind = 3;
                  cond_blr.fallthrough_pc = js.compilerPC + 4;
                  cond_blr.crfd = static_cast<u8>(op.inst.BI >> 2);
                  cond_blr.bo_val = bo_val;
                  WriteChainable(folded_bc, &cond_blr, sizeof(cond_blr), true);
                  if (!HasWriteFailed())
                  {
                    JitBlock::LinkData ld_fall{};
                    ld_fall.exitPtrs = callback_site + sizeof(AnyCallback) +
                                       offsetof(LinkBlockOperands, static_edge);
#ifdef _M_ARM_64
                    ld_fall.exitFarcode = nullptr;
#endif
                    ld_fall.exitAddress = cond_blr.fallthrough_pc;
                    ld_fall.linkStatus = false;
                    ld_fall.call = false;
                    js.curBlock->linkData.push_back(ld_fall);
                  }
                }
                else
                {
                  CondBranchLinkOperands cond_link{};
                  cond_link.downcount = js.downcountAmount;
                  cond_link.taken_pc = op.branchTo;
                  cond_link.fallthrough_pc = js.compilerPC + 4;
                  cond_link.crfd = static_cast<u8>(op.inst.BI >> 2);
                  cond_link.bo_val = bo_val;
                  WriteChainable(folded_bc, &cond_link, sizeof(cond_link), true);
                  if (!HasWriteFailed())
                  {
                    u8* const edges_base = callback_site + sizeof(AnyCallback);
                    JitBlock::LinkData ld_fall{};
                    ld_fall.exitPtrs = edges_base;
#ifdef _M_ARM_64
                    ld_fall.exitFarcode = nullptr;
#endif
                    ld_fall.exitAddress = cond_link.fallthrough_pc;
                    ld_fall.linkStatus = false;
                    ld_fall.call = false;
                    js.curBlock->linkData.push_back(ld_fall);

                    JitBlock::LinkData ld_taken{};
                    ld_taken.exitPtrs = edges_base + sizeof(CIRStaticEdge);
#ifdef _M_ARM_64
                    ld_taken.exitFarcode = nullptr;
#endif
                    ld_taken.exitAddress = op.branchTo;
                    ld_taken.linkStatus = false;
                    ld_taken.call = false;
                    js.curBlock->linkData.push_back(ld_taken);
                  }
                }
                folded_link_emitted = true;
              }
              else
              {
                const CondBranchOperands branch_operands = {js.compilerPC, op.inst, 0, 0};
                cond_branch_record = merged_continue ? GetWritableCodePtr() : nullptr;
                cond_branch_size = sizeof(branch_operands);
                WriteChainable(GetBranchCondCallback(cr_bit, bo_checks_ctr, is_bclr, merged_continue),
                               &branch_operands, sizeof(branch_operands), merged_continue);
              }
            }
          }
          else if (merged_terminal != 0)
          {
            // RewindBox CIR+: fold trailing function epilogue (lwz;mtlr;addi;blr) or single hot
            // micro-op (addi/mr, rlwinm, const32, lwz) + blr into one RAS-accelerated leaf record.
            if (merged_terminal == 1 && can_fold_link && s_dyn_linking && i > 0 &&
                !m_code_buffer[i - 1].skip)
            {
              if (last_epilogue_record != nullptr && last_epilogue_index == i - 1 &&
                  last_epilogue_record + sizeof(AnyCallback) + sizeof(StackFrameOpOperands) ==
                      GetCodePtr())
              {
                RewindTo(last_epilogue_record);
                last_epilogue_record = nullptr;
                prev_micro_record = nullptr;
                last_micro_record = nullptr;
                EpilogueBlrLinkOperands eblr{};
                eblr.link.downcount = js.downcountAmount;
                eblr.link.expected_pc = 0xFFFFFFFF;
                eblr.link.feature_flags = static_cast<u32>(js.curBlock->feature_flags);
                eblr.link.num_load_stores = js.numLoadStoreInst;
                eblr.link.num_fp_inst = js.numFloatingPointInst;
                eblr.link.entry_pc = js.blockStart;
                eblr.link.exit_kind = 3;
                eblr.frame = last_epilogue_ops;
                WriteChainable(AnyCallback{EpilogueBlrLink}, &eblr, sizeof(eblr), true);
                folded_link_emitted = true;
              }
              else if (last_micro_record != nullptr && last_micro_index == i - 1 &&
                       last_micro_record + sizeof(AnyCallback) + sizeof(MicroOpPayload) ==
                           GetCodePtr())
              {
                if (const AnyCallback op_blr = GetOpBlrLinkCallback(last_micro.op))
                {
                  RewindTo(last_micro_record);
                  prev_micro_record = nullptr;
                  last_micro_record = nullptr;
                  OpBlrLinkOperands oblr{};
                  oblr.link.downcount = js.downcountAmount;
                  oblr.link.expected_pc = 0xFFFFFFFF;
                  oblr.link.feature_flags = static_cast<u32>(js.curBlock->feature_flags);
                  oblr.link.num_load_stores = js.numLoadStoreInst;
                  oblr.link.num_fp_inst = js.numFloatingPointInst;
                  oblr.link.entry_pc = js.blockStart;
                  oblr.link.exit_kind = 3;
                  oblr.op = {last_micro.rd, last_micro.ra, last_micro.rb, last_micro.rc,
                             last_micro.imm};
                  WriteChainable(op_blr, &oblr, sizeof(oblr), true);
                  folded_link_emitted = true;
                }
              }
            }
            // Otherwise folded into the LinkBlock that WriteEndBlock emits below: no terminal record.
          }
          else if (op.canEndBlock && can_fold_link && op.inst.OPCD == 31 && op.inst.SUBOP10 == 146)
          {
            // RewindBox CIR+: statically link pure MSR.EE toggles (OSDisableInterrupts /
            // OSRestoreInterrupts) straight into pc + 4; any other MSR bit, pending exception,
            // or privilege fault falls back to Interpreter::mtmsr and returns to the dispatcher.
            const u32 link_target = js.compilerPC + 4;
            MtmsrLinkOperands mtmsr_link{};
            mtmsr_link.downcount = js.downcountAmount;
            mtmsr_link.next_pc = link_target;
            mtmsr_link.current_pc = js.compilerPC;
            mtmsr_link.inst = op.inst;
            u8* const callback_site = GetWritableCodePtr();
            WriteChainable(AnyCallback{MtmsrLink}, &mtmsr_link, sizeof(mtmsr_link), true);
            if (!HasWriteFailed())
            {
              JitBlock::LinkData ld{};
              ld.exitPtrs = callback_site + sizeof(AnyCallback);
#ifdef _M_ARM_64
              ld.exitFarcode = nullptr;
#endif
              ld.exitAddress = link_target;
              ld.linkStatus = false;
              ld.call = false;
              js.curBlock->linkData.push_back(ld);
            }
            folded_link_emitted = true;
          }
          else if (mid_block_terminal && op.inst.OPCD == 18 && !IsDebuggingEnabled() &&
                   op.branchAction != PPCAnalyst::BranchAction::IdleLoop && !op.branchIsCtrIdleLoop)
          {
            // A followed b / bl: the block simply carries on at the target, and nothing downstream
            // reads pc or npc before the next terminal rewrites them. Push the return PC onto the
            // L1D RAS (except bl $+4 GetPC idioms) so blr returning from a followed bl hits RAS.
            if (op.inst.LK)
            {
              const u32 lr_val = js.compilerPC + 4;
              if (s_dyn_linking && s_chain_links && !s_link_instrumented &&
                  (js.curBlock->feature_flags & FEATURE_FLAG_PERFMON) == 0 &&
                  op.branchTo != lr_val)
              {
                BlMidPushRasOperands ras_ops{};
                ras_ops.ret.pc = lr_val;
                ras_ops.ret.flags = static_cast<u32>(js.curBlock->feature_flags);
                last_micro_record = nullptr;
                WriteChainable(AnyCallback{BlMidPushRas}, &ras_ops, sizeof(ras_ops));
              }
              else
              {
                const MicroOpPayload record = {static_cast<u8>(SPR_LR), 0, 0, 0, lr_val};
                const auto code = static_cast<size_t>(MicroOpCode::CONST_SPR);
                WriteChainable(MicroOpHandlers::table[code], &record, sizeof(record));
              }
            }
          }
          else if (op.canEndBlock && op.inst.OPCD == 16 && !IsDebuggingEnabled())
            WriteChainable(AnyCallback{InterpretBcx}, &operands, sizeof(operands));
          else if (op.canEndBlock && op.inst.OPCD == 18 && !IsDebuggingEnabled())
            WriteChainable(AnyCallback{InterpretBx}, &operands, sizeof(operands));
          else if (op.canEndBlock && op.inst.OPCD == 19 && op.inst.SUBOP10 == 16 &&
                   !IsDebuggingEnabled())
            WriteChainable(AnyCallback{InterpretBclr}, &operands, sizeof(operands));
          else if (op.canEndBlock && can_fold_link && s_dyn_linking && op.inst.OPCD == 19 &&
                   op.inst.SUBOP10 == 528 && (op.inst.BO_2 & 0x14) == 0x14)
          {
            BctrLinkOperands bctr{};
            bctr.link.downcount = js.downcountAmount;
            bctr.link.expected_pc = 0xFFFFFFFF;
            bctr.link.feature_flags = static_cast<u32>(js.curBlock->feature_flags);
            bctr.link.num_load_stores = js.numLoadStoreInst;
            bctr.link.num_fp_inst = js.numFloatingPointInst;
            bctr.link.entry_pc = js.blockStart;
            bctr.link.exit_kind = (kCIRDynKinds > 4) ? 4 : 3;
            bctr.lr_value = js.compilerPC + 4;
            u8* const callback_site = GetWritableCodePtr();
            WriteChainable(op.inst.LK_3 ? AnyCallback{BctrLink<true>} : AnyCallback{BctrLink<false>},
                           &bctr, sizeof(bctr), true);
            if (op.inst.LK_3 && !HasWriteFailed())
            {
              JitBlock::LinkData ld{};
              ld.exitPtrs = callback_site + sizeof(AnyCallback) +
                            offsetof(BctrLinkOperands, ret_edge);
#ifdef _M_ARM_64
              ld.exitFarcode = nullptr;
#endif
              ld.exitAddress = bctr.lr_value;
              ld.linkStatus = false;
              ld.call = false;
              js.curBlock->linkData.push_back(ld);
            }
            folded_link_emitted = true;
          }
          else if (op.canEndBlock && op.inst.OPCD == 19 && op.inst.SUBOP10 == 528 &&
                   !IsDebuggingEnabled())
            WriteChainable(AnyCallback{InterpretBcctr}, &operands, sizeof(operands));
          else if (op.canEndBlock)
            WriteChainable(AnyCallback{InterpretWritePcChained}, &operands, sizeof(operands));
          else if (const AnyCallback direct =
                       GetInterpretDirectCallback(func, elim_inst.Rc == 0, fc_single))
            WriteChainable(direct, &compact_operands, sizeof(compact_operands));
          else
            WriteChainable(AnyCallback{InterpretChained}, &operands, sizeof(operands));
        }
        update_single_fpr_mask(op);
      }

      // iCube: long blocks. Decide what follows a mid-block terminal:
      //  - idle-loop branches always leave (as in the JITs), so they keep the plain exit below and
      //    whatever the analyzer appended after them is never reached;
      //  - a branch that always goes on (followed b/bl, always-taken bc, tw/twi, whose trap already
      //    left through the exception check) needs no exit records at all;
      //  - anything else is conditional: ContinueIfNpc guards the exit records.
      const bool idle_branch = (op.branchAction == PPCAnalyst::BranchAction::IdleLoop) || op.branchIsCtrIdleLoop;
      const bool always_continues =
          mid_block_terminal && !idle_branch &&
          (mid_block_trap || op.inst.OPCD == 18 ||
           (op.inst.OPCD == 16 && (op.inst.BO & BO_DONT_DECREMENT_FLAG) != 0 &&
            (op.inst.BO & BO_DONT_CHECK_CONDITION) != 0));
      if (always_continues || folded_mid_link_emitted)
        continue;
      u8* continue_record = nullptr;
      if (mid_block_terminal && !idle_branch && cond_branch_record == nullptr)
      {
        continue_record = GetWritableCodePtr();
        const ContinueIfNpcOperands continue_operands = {m_code_buffer[i + 1].address, 0};
        WriteChainable(AnyCallback{ContinueIfNpc}, &continue_operands, sizeof(continue_operands));
      }
      if (op.branchAction == PPCAnalyst::BranchAction::IdleLoop)
      {
        const CheckIdleOperands idle_ops = {m_system.GetCoreTiming(), js.blockStart};
        WriteChainable(AnyCallback{CheckIdleChained}, &idle_ops, sizeof(idle_ops));
      }
      // For simple CTR-controlled tight loops, fast-forward by exiting the loop and yielding.
      if (op.branchIsCtrIdleLoop)
      {
        const u32 fallthrough_pc = op.address + 4;
        const CheckCtrIdleOperands ctr_idle_ops = {m_system.GetCoreTiming(), js.blockStart,
                                                   fallthrough_pc};
        WriteChainable(AnyCallback{FastForwardCtrIdleChained}, &ctr_idle_ops, sizeof(ctr_idle_ops));
      }
      if (op.canEndBlock && !folded_link_emitted)
      {
        // iCube: pass the STATIC branch target for linking. Exclude idle-loop terminals: their
        // preceding CheckIdle/FastForwardCtrIdle forces downcount<=0 via CoreTiming::Idle(), so a
        // link would bail anyway — keep them on the plain EndBlock path for clarity. Non-static
        // terminals carry branchTo==UINT32_MAX and so are not linkable inside WriteEndBlock.
        const bool idle_terminal = (op.branchAction == PPCAnalyst::BranchAction::IdleLoop) || op.branchIsCtrIdleLoop;
        // iCube: blr/bctr (bclr/bcctr: primary 19, sub 16/528) never touch MSR, so their computed
        // successor may be followed through the dynamic inline cache. sc/rfi/mtmsr/isync and broken
        // blocks stay on the plain EndBlock path.
        const bool dyn_terminal = !idle_terminal && op.inst.OPCD == 19 &&
                                  (op.inst.SUBOP10 == 16 || op.inst.SUBOP10 == 528);
        // b / bl: the static target is the only possible npc. The same holds for the exit of a
        // mid-block bc, which is only reached when the branch was taken.
        const bool always_taken =
            op.inst.OPCD == 18 || (op.inst.OPCD == 16 && mid_block_terminal && !idle_terminal);
        // iCube: tag the terminal kind for the dyn-link miss census. The cache is MONOMORPHIC (one
        // last-successor slot per exit), so which terminal misses tells you which fix applies: a
        // `blr` that misses on pc is a multi-caller return (wants a return-address stack), a `bctr`
        // that misses on pc is polymorphic indirect dispatch (wants an N-way cache), and a miss on
        // generation is invalidation churn, which is neither.
        const u32 exit_kind =
            idle_terminal ? 5 :
            (op.inst.OPCD == 19 && op.inst.SUBOP10 == 16) ? 3 :
            (op.inst.OPCD == 19 && op.inst.SUBOP10 == 528) ? 4 :
            (op.inst.OPCD == 18) ? 0 :
            (op.inst.OPCD == 16) ? (mid_block_terminal ? 1 : 2) : 5;
        WriteEndBlock(idle_terminal ? 0xFFFFFFFF : op.branchTo, dyn_terminal, always_taken,
                      merged_terminal, js.compilerPC + 4, exit_kind);
      }
      if (cond_branch_record != nullptr && !HasWriteFailed())
      {
        // `skip` sits at the same offset in both record types.
        static_assert(offsetof(CondBranchOperands, skip) == offsetof(CmpBranchOperands, skip));
        u8* const exits_begin = cond_branch_record + sizeof(AnyCallback) + cond_branch_size;
        const u32 skip = static_cast<u32>(GetCodePtr() - exits_begin);
        std::memcpy(cond_branch_record + sizeof(AnyCallback) + offsetof(CondBranchOperands, skip),
                    &skip, sizeof(skip));
      }
      if (continue_record != nullptr && !HasWriteFailed())
      {
        // The exit records are in place: tell ContinueIfNpc how far to hop over them.
        u8* const exits_begin = continue_record + sizeof(AnyCallback) + sizeof(ContinueIfNpcOperands);
        const u32 skip = static_cast<u32>(GetCodePtr() - exits_begin);
        std::memcpy(continue_record + sizeof(AnyCallback) + offsetof(ContinueIfNpcOperands, skip),
                    &skip, sizeof(skip));
      }
    }
  }
  if (code_block.m_broken)
  {
    Write(WriteBrokenBlockNPC, {nextPC});
    WriteEndBlock();  // broken block: npc forced to nextPC, not a static target -> plain EndBlock
  }

  FlushChainBreak();

  if (HasWriteFailed())
  {
    WARN_LOG_FMT(DYNA_REC, "JIT ran out of space in code region during code generation.");
    return false;
  }
  return true;
}

void CachedInterpreter::EraseSingleBlock(const JitBlock& block)
{
  m_block_cache.EraseSingleBlock(block);
  FreeRanges();
}

std::vector<JitBase::MemoryStats> CachedInterpreter::GetMemoryStats() const
{
  return {{"free", m_free_ranges.get_stats()}};
}

[[gnu::cold]] std::size_t CachedInterpreter::DisassembleNearCode(const JitBlock& block,
                                                   std::ostream& stream) const
{
  return Disassemble(block, stream);
}

[[gnu::cold]] std::size_t CachedInterpreter::DisassembleFarCode(const JitBlock& block, std::ostream& stream) const
{
  stream << "N/A\n";
  return 0;
}

void CachedInterpreter::ClearCache()
{
  // The whole tape is about to be reused: no pending dynamic-link fill may survive (see FreeRanges).
  BumpDynLinkGeneration();
  m_block_cache.Clear();
  m_block_cache.ClearRangesToFree();
  ClearCodeSpace();
  ResetFreeMemoryRanges();
  RefreshConfig();
  Host_JitCacheInvalidation();
}

[[gnu::cold]] void CachedInterpreter::LogGeneratedCode() const
{
  std::ostringstream stream;

  stream << "\nPPC Code Buffer:\n";
  for (const PPCAnalyst::CodeOp& op :
       std::span{m_code_buffer.data(), code_block.m_num_instructions})
  {
    fmt::print(stream, "0x{:08x}\t\t{}\n", op.address,
               Common::GekkoDisassembler::Disassemble(op.inst.hex, op.address));
  }

  stream << "\nHost Code:\n";
  Disassemble(*js.curBlock, stream);

  // TODO C++20: std::ostringstream::view()
  DEBUG_LOG_FMT(DYNA_REC, "{}", std::move(stream).str());
}

// iCube: gather-pipe store self-test. See the contract on CIRSelfTest::RunGatherPipeSelfTest in the
// header. The point of the exercise is that the SHIPPING kernel (CI_GatherPipeCopyBytes — the one
// ExecuteFusedGpCopy calls) is what runs here, against an independent literal transcription of
// GPFifoManager::FastWrite8 + CheckGatherPipe + UpdateGatherPipe, so the test cannot pass by
// agreeing with itself. Everything runs on a scratch PowerPCState and a scratch pipe: no live
// emulation state is touched and nothing reaches the real GPFifoManager, the CP FIFO or the GPU.
namespace CIRSelfTest
{
namespace
{
using Burst = std::array<u8, GPFifo::GATHER_PIPE_SIZE>;

// Everything the two paths have to agree on, store by store.
struct Trace
{
  std::vector<Burst> bursts;         // the 32-byte chunks handed to UpdateGatherPipe, in order
  std::vector<u32> burst_after;      // 0-based index of the store whose append triggered each burst
  std::vector<std::size_t> pending;  // pipe byte count after EVERY store, bursts included
  std::array<u32, 32> gpr{};         // the GPR side of the fused `lbz`
};

// The unoptimized path, transcribed from Core/HW/GPFifo.cpp: Write8 is FastWrite8 then
// CheckGatherPipe; CheckGatherPipe is "if count >= GATHER_PIPE_SIZE, UpdateGatherPipe";
// UpdateGatherPipe bursts 32 bytes at a time and memmoves the spill back to the front.
void ReferenceRun(Trace& trace, u8* pipe, std::size_t preload, const u8* source,
                  const std::vector<u32>& value_index, const std::vector<u8>& dest)
{
  u8* ptr = pipe + preload;
  for (u32 k = 0; k < value_index.size(); ++k)
  {
    const u8 value = source[value_index[k]];
    trace.gpr[dest[k]] = value;

    *ptr = value;  // FastWrite8
    ptr += sizeof(u8);

    std::size_t count = static_cast<std::size_t>(ptr - pipe);  // CheckGatherPipe
    if (count >= GPFifo::GATHER_PIPE_SIZE)
    {
      std::size_t processed = 0;
      for (; count >= GPFifo::GATHER_PIPE_SIZE; processed += GPFifo::GATHER_PIPE_SIZE)
      {
        Burst chunk{};
        std::memcpy(chunk.data(), pipe + processed, GPFifo::GATHER_PIPE_SIZE);
        trace.bursts.push_back(chunk);
        trace.burst_after.push_back(k);
        count -= GPFifo::GATHER_PIPE_SIZE;
      }
      std::memmove(pipe, pipe + processed, count);
      ptr = pipe + count;
    }
    trace.pending.push_back(static_cast<std::size_t>(ptr - pipe));
  }
}

// Stands in for GPFifoManager::UpdateGatherPipe, which is all FastCheckGatherPipe does once the pipe
// is full: burst 32 bytes at a time, keep the spill, rewind gather_pipe_ptr. Recording the chunk
// replaces CopyToEmu + GatherPipeBursted — the only part that would reach the GPU.
void ScratchUpdateGatherPipe(PowerPC::PowerPCState& state, Trace& trace, u32 store_index)
{
  u8* const base = state.gather_pipe_base_ptr;
  std::size_t count = static_cast<std::size_t>(state.gather_pipe_ptr - base);
  std::size_t processed = 0;
  for (; count >= GPFifo::GATHER_PIPE_SIZE; processed += GPFifo::GATHER_PIPE_SIZE)
  {
    Burst chunk{};
    std::memcpy(chunk.data(), base + processed, GPFifo::GATHER_PIPE_SIZE);
    trace.bursts.push_back(chunk);
    trace.burst_after.push_back(store_index);
    count -= GPFifo::GATHER_PIPE_SIZE;
  }
  std::memmove(base, base + processed, count);
  state.gather_pipe_ptr = base + count;
}

struct Case
{
  const char* name;
  std::size_t preload;       // bytes already sitting in the pipe when the run starts
  std::vector<s16> offsets;  // the run's lbz displacements, in program order (empty = 0..31)
};
}  // namespace

std::string RunGatherPipeSelfTest()
{
  std::string out;
  u32 failures = 0;
  const auto check = [&](bool ok, const std::string& line) {
    if (!ok)
      ++failures;
    out += fmt::format("{} {}\n", ok ? "ok  " : "FAIL", line);
  };

  // --- 1. The address classifier, against the mask MMU::WriteToHardware uses. -------------------
  // The low 12 bits are deliberately ignored: 750CL section 9.4.2 / Dolphin bug 8386 (Pac-Man
  // World 3) — a noncacheable store matching WPAR[GB_ADDR] with a nonzero tail still lands in the
  // pipe, so narrowing this mask would silently drop those stores on the floor.
  struct AddrCase
  {
    u32 physical;
    bool expected;
  };
  static constexpr AddrCase kAddrCases[] = {
      {GPFifo::GATHER_PIPE_PHYSICAL_ADDRESS, true},
      {GPFifo::GATHER_PIPE_PHYSICAL_ADDRESS + 1, true},  // Pac-Man World 3's misaligned tail
      {GPFifo::GATHER_PIPE_PHYSICAL_ADDRESS + 0xFFF, true},
      {GPFifo::GATHER_PIPE_PHYSICAL_ADDRESS + 0x1000, false},
      {GPFifo::GATHER_PIPE_PHYSICAL_ADDRESS - 1, false},
      {0x0C000000, false},
      {0xCC008000, false},  // an EFFECTIVE address: it must be BAT-translated before it can match
  };
  for (const AddrCase& c : kAddrCases)
  {
    const bool got = CI_GatherPipePhysicalMatch(c.physical);
    check(got == c.expected,
          fmt::format("classify {:#010x} -> {} (expected {})", c.physical, got, c.expected));
  }

  // --- 2. The byte kernel, against the transcribed GPFifoManager. -------------------------------
  // A 128 KiB scratch "page" (one BAT page, which is what the fused record's span guard bounds)
  // filled with a non-repeating pattern, so a dropped or reordered byte cannot alias a correct one.
  std::vector<u8> source(PowerPC::BAT_PAGE_SIZE);
  for (std::size_t i = 0; i < source.size(); ++i)
    source[i] = static_cast<u8>((i * 7 + (i >> 5) * 31 + 1) & 0xFF);

  const std::vector<Case> cases = {
      // The Need for Speed: Underground shape — a SCATTER of byte offsets, not a contiguous copy.
      {"nfs-scatter", 0, {0, 2, 3, 4, 6, 7, 8, 10, 11, 12, 14, 15, 16, 18, 19, 20, 22, 23}},
      {"short-no-burst", 0, {0, 1, 2, 3, 4, 5, 6, 7}},
      {"exactly-one-burst", 0, {}},       // 32 sequential offsets: bursts on the last store
      {"burst-on-first-store", 31, {}},   // pipe one byte short: bursts on store 0
      {"burst-mid-run", 7, {}},           // 32 stores from a 7-byte head: bursts at store 24
      {"negative-displacements", 0, {-8, -7, -6, -5, -4, -3, -2, -1, 0, 1, 2, 3}},
  };

  for (const Case& c : cases)
  {
    std::vector<s16> offsets = c.offsets;
    if (offsets.empty())
    {
      for (s16 k = 0; k < 32; ++k)
        offsets.push_back(k);
    }
    const u32 count = static_cast<u32>(offsets.size());
    // Displacements are relative to a base far enough inside the page that the negative ones stay
    // inside it — exactly the span guard ExecuteFusedGpCopy enforces at run time.
    const u32 load_base = 0x4000;
    std::vector<u32> value_index;
    std::vector<u8> dest;
    for (u32 k = 0; k < count; ++k)
    {
      value_index.push_back((load_base + static_cast<u32>(s32{offsets[k]})) &
                            (PowerPC::BAT_PAGE_SIZE - 1));
      // Reuse two registers the way the real NFS loop reuses r0 and r9.
      dest.push_back(static_cast<u8>((k % 2) == 0 ? 0 : 9));
    }

    Trace reference;
    {
      std::vector<u8> pipe(GPFifo::GATHER_PIPE_EXTRA_SIZE, 0);
      ReferenceRun(reference, pipe.data(), c.preload, source.data(), value_index, dest);
    }

    // (a) the shipping kernel driven ONE store at a time, so the pipe pointer after every single
    //     store is observable: a deferred, batched or reordered burst check cannot hide here.
    Trace per_store;
    {
      auto state = std::make_unique<PowerPC::PowerPCState>();
      std::vector<u8> pipe(GPFifo::GATHER_PIPE_EXTRA_SIZE, 0);
      state->gather_pipe_base_ptr = pipe.data();
      state->gather_pipe_ptr = pipe.data() + c.preload;
      for (u32 k = 0; k < count; ++k)
      {
        CI_GatherPipeCopyBytes(*state, source.data(), load_base, &offsets[k], &dest[k], 1,
                               [&] { ScratchUpdateGatherPipe(*state, per_store, k); });
        per_store.pending.push_back(
            static_cast<std::size_t>(state->gather_pipe_ptr - state->gather_pipe_base_ptr));
      }
      std::copy_n(std::begin(state->gpr), per_store.gpr.size(), per_store.gpr.begin());
    }

    // (b) the shipping kernel driven over the WHOLE run in ONE call — the way the fused record runs
    //     it — which exercises the in-loop flush and the pointer publish/reload around it. The burst
    //     index is recovered exactly: the pipe is flushed at exactly 32 bytes and rewinds to 0, so
    //     after the n-th burst (n from 0) the bytes consumed are (n + 1) * 32 = preload + appended.
    Trace fused;
    std::size_t fused_final_pending = 0;
    {
      auto state = std::make_unique<PowerPC::PowerPCState>();
      std::vector<u8> pipe(GPFifo::GATHER_PIPE_EXTRA_SIZE, 0);
      state->gather_pipe_base_ptr = pipe.data();
      state->gather_pipe_ptr = pipe.data() + c.preload;
      u32 burst_seq = 0;
      const auto flush = [&] {
        const std::size_t consumed =
            static_cast<std::size_t>(burst_seq + 1) * GPFifo::GATHER_PIPE_SIZE;
        const u32 store_index = static_cast<u32>(consumed - c.preload - 1);
        ++burst_seq;
        ScratchUpdateGatherPipe(*state, fused, store_index);
      };
      CI_GatherPipeCopyBytes(*state, source.data(), load_base, offsets.data(), dest.data(), count,
                             flush);
      std::copy_n(std::begin(state->gpr), fused.gpr.size(), fused.gpr.begin());
      fused_final_pending =
          static_cast<std::size_t>(state->gather_pipe_ptr - state->gather_pipe_base_ptr);
    }

    const std::size_t reference_final =
        reference.pending.empty() ? c.preload : reference.pending.back();
    check(per_store.bursts == reference.bursts && per_store.burst_after == reference.burst_after &&
              per_store.pending == reference.pending && per_store.gpr == reference.gpr,
          fmt::format("{}: per-store pipe pointer, burst payloads, burst store-indices and GPR "
                      "writes all match GPFifoManager::Write8 ({} stores, preload {})",
                      c.name, count, c.preload));
    check(fused.bursts == reference.bursts,
          fmt::format("{}: one-call fused run hands the FIFO byte-identical bursts ({} burst(s))",
                      c.name, reference.bursts.size()));
    check(fused.burst_after == reference.burst_after,
          fmt::format("{}: one-call fused run fires each burst on the same store index", c.name));
    check(fused.gpr == reference.gpr,
          fmt::format("{}: one-call fused run leaves the same GPR values", c.name));
    check(fused_final_pending == reference_final,
          fmt::format("{}: one-call fused run leaves {} pending byte(s) (reference {})", c.name,
                      fused_final_pending, reference_final));
  }

  // --- 3. Paired-single stores (psq_st / psq_stx, float type), against two Write32 calls. --------
  // The generic handler converts each lane with ConvertToSingleFTZ and hands the MMU a u64 (or a
  // u32 when W is set); MMU::Write<u64> is two 4-byte WriteToHardware calls, and for the pipe each
  // is GPFifoManager::Write32 = FastWrite32 + CheckGatherPipe. The shipping kernel appends both
  // words and checks once, so what has to match is what the FIFO is handed (the burst payloads, in
  // order) and the pipe byte count after every instruction.
  struct PsqStore
  {
    u64 ps0;
    u64 ps1;
    bool single;
  };
  struct PsqCase
  {
    const char* name;
    std::size_t preload;
    std::vector<PsqStore> stores;
  };
  const auto bits = [](double d) { return std::bit_cast<u64>(d); };
  // Lanes the float conversion treats differently: ordinary values, both zeros, infinity, a NaN,
  // and doubles around the exponent (896) below which ConvertToSingleFTZ flushes to a signed zero.
  const std::vector<u64> lanes = {
      bits(1.0),         bits(-2.5),        bits(0.0),         bits(-0.0),
      bits(3.14159265),  bits(-1.0e-30),    0x7FF0000000000000, 0x7FF8000000000001,
      0x0000000000000001, 0x3800000000000000, 0x3810000000000000, 0xB80FFFFFFFFFFFFF,
      0x47EFFFFFE0000000, bits(-65536.75),
  };
  const auto make_stores = [&](u32 count, u32 single_every) {
    std::vector<PsqStore> stores;
    for (u32 k = 0; k < count; ++k)
    {
      stores.push_back({lanes[(k * 2) % lanes.size()], lanes[(k * 2 + 1) % lanes.size()],
                        single_every != 0 && (k % single_every) == single_every - 1});
    }
    return stores;
  };
  const std::vector<PsqCase> psq_cases = {
      // GXLoadPosMtxImm: a command byte and a 32-bit header already in the pipe, then six pairs.
      {"psq-matrix-load", 5, make_stores(6, 0)},
      {"psq-pair-fills-exactly", 24, make_stores(1, 0)},
      {"psq-pair-straddles-burst", 28, make_stores(1, 0)},
      {"psq-pair-from-odd-count", 29, make_stores(3, 0)},
      {"psq-single-from-31", 31, make_stores(1, 1)},
      {"psq-singles", 0, make_stores(9, 1)},
      {"psq-mixed-long", 3, make_stores(28, 3)},
  };

  for (const PsqCase& c : psq_cases)
  {
    const u32 count = static_cast<u32>(c.stores.size());

    Trace reference;
    {
      std::vector<u8> pipe(GPFifo::GATHER_PIPE_EXTRA_SIZE, 0);
      u8* ptr = pipe.data() + c.preload;
      const auto write32 = [&](u32 value, u32 store_index) {
        const u32 be = Common::swap32(value);  // FastWrite32
        std::memcpy(ptr, &be, sizeof(u32));
        ptr += sizeof(u32);
        std::size_t pending = static_cast<std::size_t>(ptr - pipe.data());  // CheckGatherPipe
        if (pending >= GPFifo::GATHER_PIPE_SIZE)
        {
          std::size_t processed = 0;
          for (; pending >= GPFifo::GATHER_PIPE_SIZE; processed += GPFifo::GATHER_PIPE_SIZE)
          {
            Burst chunk{};
            std::memcpy(chunk.data(), pipe.data() + processed, GPFifo::GATHER_PIPE_SIZE);
            reference.bursts.push_back(chunk);
            reference.burst_after.push_back(store_index);
            pending -= GPFifo::GATHER_PIPE_SIZE;
          }
          std::memmove(pipe.data(), pipe.data() + processed, pending);
          ptr = pipe.data() + pending;
        }
      };
      for (u32 k = 0; k < count; ++k)
      {
        write32(ConvertToSingleFTZ(c.stores[k].ps0), k);
        if (!c.stores[k].single)
          write32(ConvertToSingleFTZ(c.stores[k].ps1), k);
        reference.pending.push_back(static_cast<std::size_t>(ptr - pipe.data()));
      }
    }

    Trace fast;
    {
      auto state = std::make_unique<PowerPC::PowerPCState>();
      std::vector<u8> pipe(GPFifo::GATHER_PIPE_EXTRA_SIZE, 0);
      state->gather_pipe_base_ptr = pipe.data();
      state->gather_pipe_ptr = pipe.data() + c.preload;
      for (u32 k = 0; k < count; ++k)
      {
        if (CI_GatherPipeAppendPsqFloat(*state, c.stores[k].ps0, c.stores[k].ps1,
                                        c.stores[k].single))
        {
          ScratchUpdateGatherPipe(*state, fast, k);
        }
        fast.pending.push_back(
            static_cast<std::size_t>(state->gather_pipe_ptr - state->gather_pipe_base_ptr));
      }
    }

    check(fast.bursts == reference.bursts,
          fmt::format("{}: psq float stores hand the FIFO byte-identical bursts ({} store(s), "
                      "preload {}, {} burst(s))",
                      c.name, count, c.preload, reference.bursts.size()));
    check(fast.burst_after == reference.burst_after,
          fmt::format("{}: each burst fires on the same instruction", c.name));
    check(fast.pending == reference.pending,
          fmt::format("{}: pipe byte count matches after every instruction", c.name));
  }

  out += fmt::format("{}: {} failure(s)\n", failures == 0 ? "PASS" : "FAIL", failures);
  return out;
}
}  // namespace CIRSelfTest
