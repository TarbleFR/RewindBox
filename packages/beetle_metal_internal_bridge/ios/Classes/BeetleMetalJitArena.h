// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Self-contained 16 MiB dual-mapped W^X JIT code arena for BeetleMetalCore Lightrec ARM64 (iOS 18-26).

#ifndef BEETLE_METAL_JIT_ARENA_H
#define BEETLE_METAL_JIT_ARENA_H

#include <stdint.h>
#include "BeetleMetalCoreABI.h"

#ifdef __cplusplus
extern "C" {
#endif

#define BEETLE_METAL_JIT_PAGE            (16384ull)
#define BEETLE_METAL_JIT_COMMAND_CHUNK   (4ull * 1024ull * 1024ull)
#define BEETLE_METAL_JIT_DEFAULT_CAPACITY (16ull * 1024ull * 1024ull)
#define BEETLE_METAL_JIT_MAX_CAPACITY     (64ull * 1024ull * 1024ull)

enum {
    BEETLE_METAL_JIT_ARENA_OFF = 0,
    BEETLE_METAL_JIT_ARENA_ATTACHED = 1,
    BEETLE_METAL_JIT_ARENA_READY = 2,
    BEETLE_METAL_JIT_ARENA_FAILED = 3,
};

typedef struct BeetleMetalJitArenaStats {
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
} BeetleMetalJitArenaStats;

int beetle_metal_jit_arena_prepare(uint64_t bytes, int universal);
uint64_t beetle_metal_jit_arena_probe(uint64_t nonce);
int beetle_metal_jit_arena_detach(void);
int beetle_metal_jit_arena_ready(void);
const NeoBeetleMetalJitV1* beetle_metal_jit_arena_interface(void);
void beetle_metal_jit_arena_note_installed(void);
void beetle_metal_jit_arena_release(void);
void beetle_metal_jit_arena_stats(BeetleMetalJitArenaStats* out);

#ifdef __cplusplus
}
#endif

#endif // BEETLE_METAL_JIT_ARENA_H
