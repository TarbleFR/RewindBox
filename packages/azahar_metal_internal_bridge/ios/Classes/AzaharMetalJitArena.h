// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Self-contained dual-mapped W^X JIT code arena for AzaharMetalCore (iOS 17.4-26).

#ifndef AZAHAR_METAL_JIT_ARENA_H
#define AZAHAR_METAL_JIT_ARENA_H

#include <stdint.h>
#include "AzaharMetalCoreABI.h"

#ifdef __cplusplus
extern "C" {
#endif

#define AZAHAR_METAL_JIT_PAGE (16384ull)
#define AZAHAR_METAL_JIT_COMMAND_CHUNK (4ull * 1024ull * 1024ull)
#define AZAHAR_METAL_JIT_DEFAULT_CAPACITY (128ull * 1024ull * 1024ull)
#define AZAHAR_METAL_JIT_MAX_CAPACITY (256ull * 1024ull * 1024ull)

enum {
    AZAHAR_METAL_JIT_ARENA_OFF = 0,
    AZAHAR_METAL_JIT_ARENA_ATTACHED = 1,
    AZAHAR_METAL_JIT_ARENA_READY = 2,
    AZAHAR_METAL_JIT_ARENA_FAILED = 3,
};

typedef struct AzaharMetalJitArenaStats {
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
} AzaharMetalJitArenaStats;

int azahar_metal_jit_arena_prepare(uint64_t bytes, int universal);
uint64_t azahar_metal_jit_arena_probe(uint64_t nonce);
int azahar_metal_jit_arena_detach(void);
int azahar_metal_jit_arena_ready(void);
const NeoAzaharMetalJitV1* azahar_metal_jit_arena_interface(void);
void azahar_metal_jit_arena_note_installed(void);
void azahar_metal_jit_arena_release(void);
void azahar_metal_jit_arena_stats(AzaharMetalJitArenaStats* out);

#ifdef __cplusplus
}
#endif

#endif // AZAHAR_METAL_JIT_ARENA_H
