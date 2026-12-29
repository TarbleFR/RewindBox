// Copyright 2026 RewindBox
// Licensed under GPLv2 or any later version.
//
// Self-contained 32 MiB dual-mapped W^X JIT code arena for MupenMetalCore AArch64 JIT (iOS 18-26).

#ifndef MUPEN_METAL_JIT_ARENA_H
#define MUPEN_METAL_JIT_ARENA_H

#include <stdint.h>
#include "MupenMetalCoreABI.h"

#ifdef __cplusplus
extern "C" {
#endif

#define MUPEN_METAL_JIT_PAGE             (16384ull)
#define MUPEN_METAL_JIT_COMMAND_CHUNK    (4ull * 1024ull * 1024ull)
#define MUPEN_METAL_JIT_DEFAULT_CAPACITY (32ull * 1024ull * 1024ull)
#define MUPEN_METAL_JIT_MAX_CAPACITY     (64ull * 1024ull * 1024ull)

enum {
    MUPEN_METAL_JIT_ARENA_OFF = 0,
    MUPEN_METAL_JIT_ARENA_ATTACHED = 1,
    MUPEN_METAL_JIT_ARENA_READY = 2,
    MUPEN_METAL_JIT_ARENA_FAILED = 3,
};

typedef struct MupenMetalJitArenaStats {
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
} MupenMetalJitArenaStats;

int mupen_metal_jit_arena_prepare(uint64_t bytes, int universal);
uint64_t mupen_metal_jit_arena_probe(uint64_t nonce);
int mupen_metal_jit_arena_detach(void);
int mupen_metal_jit_arena_ready(void);
int mupen_metal_jit_arena_reset_for_reuse(uint64_t minBytes);
const NeoMupenMetalJitV1* mupen_metal_jit_arena_interface(void);
void mupen_metal_jit_arena_note_installed(void);
void mupen_metal_jit_arena_release(void);
void mupen_metal_jit_arena_stats(MupenMetalJitArenaStats* out);

#ifdef __cplusplus
}
#endif

#endif // MUPEN_METAL_JIT_ARENA_H
