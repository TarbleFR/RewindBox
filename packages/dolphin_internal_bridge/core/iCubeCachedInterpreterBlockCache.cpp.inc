// Copyright 2024 Dolphin Emulator Project
// SPDX-License-Identifier: GPL-2.0-or-later
// Adapted from Provenance-Emu/iCube (commit 13cb37e214e45c55b57bff1a7c40be30e5218716),
// Copyright Provenance-Emu / iCube contributors (Joseph Mattiello et al.), GPL-2.0-or-later.

#include "Core/PowerPC/CachedInterpreter/CachedInterpreterBlockCache.h"

#include "Core/PowerPC/CachedInterpreter/CachedInterpreter.h"
#include "Core/PowerPC/CachedInterpreter/CachedInterpreterEmitter.h"
#include "Core/PowerPC/JitCommon/JitBase.h"

CachedInterpreterBlockCache::CachedInterpreterBlockCache(JitBase& jit) : JitBaseBlockCache{jit}
{
}

bool CachedInterpreterBlockCache::Init()
{
  ClearRangesToFree();
  return JitBaseBlockCache::Init();
}

[[gnu::cold]] void CachedInterpreterBlockCache::DestroyBlock(JitBlock& block)
{
  // iCube: every dynamic inline-cache entry may reference this block's tape; kill them all.
  CachedInterpreter::BumpDynLinkGeneration();
  JitBaseBlockCache::DestroyBlock(block);

  if (block.near_begin != block.near_end)
    m_ranges_to_free_on_next_codegen.emplace_back(block.near_begin, block.near_end);
}

void CachedInterpreterBlockCache::ClearRangesToFree()
{
  m_ranges_to_free_on_next_codegen.clear();
}

void CachedInterpreterBlockCache::WriteLinkBlock(const JitBlock::LinkData& source,
                                                 const JitBlock* dest)
{
  // iCube / RewindBox CIR+: block-linking patcher. source.exitPtrs points directly at a 16-byte
  // CIRStaticEdge slot (either LinkBlockOperands::static_edge or Cond*/Cmp*/AddiCmp::edges[0|1]).
  // Every linkable exit registers one LinkData per static edge with its own distinct exitPtrs, so
  // LinkBlockExits (dest != nullptr) and UnlinkBlock / DestroyBlock (dest == nullptr) symmetrically
  // patch or clear each edge independently.
  CachedInterpreter::PatchStaticEdge(source.exitPtrs, dest ? dest->normalEntry : nullptr);
}

void CachedInterpreterBlockCache::WriteDestroyBlock(const JitBlock& block)
{
  CachedInterpreterEmitter emitter(block.normalEntry, block.near_end);
  emitter.Write(CachedInterpreterEmitter::PoisonCallback);
}
