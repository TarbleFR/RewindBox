// SPDX-License-Identifier: GPL-2.0-or-later
// Pure-C++ Dynarmic A32 IR interpreter backend for HinokiCore on iOS.
// Executes PS Vita ARMv7 / Thumb-2 / VFPv3 / NEON code without MAP_JIT,
// PROT_EXEC, StikJIT, or LocalDevVPN by caching flattened Dynarmic IR blocks
// in normal writable memory.
#pragma once

#include <cpu/impl/interface.h>

#include <cstddef>
#include <memory>

struct CPUState;

namespace neo_hinoki {

std::unique_ptr<CPUInterface> create_ir_interpreter_cpu(
    CPUState *state, std::size_t processor_id, bool cpu_opt);

} // namespace neo_hinoki
