// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Self-contained 64 MiB dual-mapped W^X JIT code arena for DesmumeMetalCore AArch64 JIT (iOS 18-26).

#ifndef DESMUME_METAL_JIT_ARENA_H
#define DESMUME_METAL_JIT_ARENA_H

#include <stdint.h>
#include "DesmumeMetalCoreABI.h"

#ifdef __cplusplus
extern "C" {
#endif

#define DESMUME_METAL_JIT_PAGE             (16384ull)
#define DESMUME_METAL_JIT_COMMAND_CHUNK    (4ull * 1024ull * 1024ull)
#define DESMUME_METAL_JIT_DEFAULT_CAPACITY (64ull * 1024ull * 1024ull)
#define DESMUME_METAL_JIT_MAX_CAPACITY     (64ull * 1024ull * 1024ull)

enum {
    DESMUME_METAL_JIT_ARENA_OFF = 0,
    DESMUME_METAL_JIT_ARENA_ATTACHED = 1,
    DESMUME_METAL_JIT_ARENA_READY = 2,
    DESMUME_METAL_JIT_ARENA_FAILED = 3,
};

typedef struct DesmumeMetalJitArenaStats {
    int state;
    int universal;
    uint64_t capacity;
    uint64_t used;
    uint32_t blocks;
    uint32_t refusedBlocks;
    uint32_t commands;
    int executableProbe;
    int nonceProbe;
    int detached;
    int installed;
    uint64_t prepareMilliseconds;
    char failure[64];
} DesmumeMetalJitArenaStats;

int desmume_metal_jit_arena_prepare(uint64_t bytes, int universal);
uint64_t desmume_metal_jit_arena_probe(uint64_t nonce);
int desmume_metal_jit_arena_detach(void);
int desmume_metal_jit_arena_ready(void);
int desmume_metal_jit_arena_reset_for_reuse(uint64_t minBytes);
const NeoDesmumeMetalJitV1* desmume_metal_jit_arena_interface(void);
void desmume_metal_jit_arena_note_installed(void);
void desmume_metal_jit_arena_release(void);
void desmume_metal_jit_arena_stats(DesmumeMetalJitArenaStats* out);

#ifdef __cplusplus
}
#endif

#endif // DESMUME_METAL_JIT_ARENA_H
