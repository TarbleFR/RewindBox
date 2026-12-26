// Copyright 2024 Dolphin Emulator Project
// SPDX-License-Identifier: GPL-2.0-or-later
// Adapted from Provenance-Emu/iCube (commit 13cb37e214e45c55b57bff1a7c40be30e5218716),
// Copyright Provenance-Emu / iCube contributors (Joseph Mattiello et al.), GPL-2.0-or-later.

#include "Core/PowerPC/CachedInterpreter/CachedInterpreterEmitter.h"

#include <algorithm>
#include <cstring>

#include "Common/Assert.h"

void CachedInterpreterEmitter::WriteRaw(AnyCallback callback, const void* operands, std::size_t size)
{
  DEBUG_ASSERT(reinterpret_cast<std::uintptr_t>(m_code) % alignof(AnyCallback) == 0);
  if (m_code + sizeof(callback) + size >= m_code_end)
  {
    m_write_failed = true;
    return;
  }
  std::memcpy(m_code, &callback, sizeof(callback));
  m_code += sizeof(callback);
  if (size == 0)
    return;
  std::memcpy(m_code, operands, size);
  m_code += size;
}

void CachedInterpreterEmitter::Write(AnyCallback callback, const void* operands, std::size_t size)
{
  const bool need_break = (m_chain_prev_end == m_code) && (m_chain_break_cb != nullptr);
  const std::size_t total_size =
      (need_break ? sizeof(m_chain_break_cb) : 0) + sizeof(callback) + size;
  if (m_code + total_size >= m_code_end)
  {
    m_write_failed = true;
    ResetChain();
    return;
  }
  if (need_break)
    WriteRaw(m_chain_break_cb, nullptr, 0);
  ResetChain();
  const auto tagged = reinterpret_cast<AnyCallback>(reinterpret_cast<std::uintptr_t>(callback) |
                                                    NONCHAIN_TAG);
  WriteRaw(tagged, operands, size);
}

void CachedInterpreterEmitter::WriteChainable(AnyCallback chained, const void* operands,
                                              std::size_t size, bool is_terminal)
{
  const bool need_break = !is_terminal && !m_chaining_enabled && (m_chain_break_cb != nullptr);
  const std::size_t total_size =
      sizeof(chained) + size + (need_break ? sizeof(m_chain_break_cb) : 0);
  if (m_code + total_size >= m_code_end)
  {
    m_write_failed = true;
    ResetChain();
    return;
  }
  WriteRaw(chained, operands, size);
  if (need_break)
  {
    WriteRaw(m_chain_break_cb, nullptr, 0);
    ResetChain();
  }
  else
  {
    m_chain_prev_end = is_terminal ? nullptr : m_code;
  }
}

void CachedInterpreterEmitter::FlushChainBreak()
{
  if (m_chain_prev_end == m_code && m_chain_break_cb != nullptr)
    WriteRaw(m_chain_break_cb, nullptr, 0);
  ResetChain();
}

s32 CachedInterpreterEmitter::PoisonCallback(PowerPC::PowerPCState& ppc_state, const void* operands)
{
  ASSERT_MSG(DYNA_REC, false,
             "The Cached Interpreter reached a poisoned callback. This should never happen!");
  return 0;
}

void CachedInterpreterCodeBlock::PoisonMemory()
{
  DEBUG_ASSERT(reinterpret_cast<std::uintptr_t>(region) % alignof(AnyCallback) == 0);
  DEBUG_ASSERT(region_size % sizeof(AnyCallback) == 0);
  const auto poisoned = reinterpret_cast<AnyCallback>(
      reinterpret_cast<std::uintptr_t>(static_cast<NonChainCallback>(&PoisonCallback)) |
      NONCHAIN_TAG);
  std::fill(reinterpret_cast<AnyCallback*>(region),
            reinterpret_cast<AnyCallback*>(region + region_size), poisoned);
}
