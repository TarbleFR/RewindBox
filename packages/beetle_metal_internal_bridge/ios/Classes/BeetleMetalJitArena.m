// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Dual-mapped W^X 16 MiB JIT code arena (R|X + R|W vm_remap alias) for BeetleMetalCore Lightrec ARM64.

#include "BeetleMetalJitArena.h"

#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

#if defined(__APPLE__)
#include <libkern/OSCacheControl.h>
#include <mach/mach.h>
#include <mach/vm_map.h>
#include <sys/mman.h>
#include <sys/sysctl.h>
#include <unistd.h>
#endif

static pthread_mutex_t gBmLock = PTHREAD_MUTEX_INITIALIZER;
static BeetleMetalJitArenaStats gBmStats;
static uint8_t *gBmRX = NULL;
static uint8_t *gBmRW = NULL;

static uint64_t bm_now_ms(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * 1000ull + (uint64_t)now.tv_nsec / 1000000ull;
}

static void bm_note_failure(const char *reason) {
    if (gBmStats.failure[0] == 0) {
        snprintf(gBmStats.failure, sizeof gBmStats.failure, "%s", reason);
    }
}

#if defined(__APPLE__) && defined(__arm64__)
__attribute__((naked, noinline)) static uint64_t bm_jit_trap_prepare(uint64_t address, uint64_t length) {
    __asm__("mov x16, #1\n"
            "brk #0xf00d\n"
            "ret");
}
__attribute__((naked, noinline)) static uint64_t bm_jit_trap_probe(uint64_t nonce) {
    __asm__("mov x16, #3\n"
            "brk #0xf00d\n"
            "ret");
}
__attribute__((naked, noinline)) static void bm_jit_trap_detach(void) {
    __asm__("mov x16, #0\n"
            "brk #0xf00d\n"
            "ret");
}
#define BM_JIT_HAVE_TRAPS 1
#else
#define BM_JIT_HAVE_TRAPS 0
#endif

#if defined(__APPLE__)
static int bm_live_debugger(void) {
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    struct kinfo_proc info;
    memset(&info, 0, sizeof info);
    size_t size = sizeof info;
    return sysctl(mib, 4, &info, &size, NULL, 0) == 0 && size == sizeof info &&
           (info.kp_proc.p_flag & P_TRACED) != 0;
}

static int bm_issue_prepare(uint8_t *at, uint64_t length) {
#if BM_JIT_HAVE_TRAPS
    for (uint64_t done = 0; done < length;) {
        const uint64_t chunk = (length - done < BEETLE_METAL_JIT_COMMAND_CHUNK)
                                   ? (length - done)
                                   : BEETLE_METAL_JIT_COMMAND_CHUNK;
        const uint64_t want = (uint64_t)(uintptr_t)(at + done);
        if (!bm_live_debugger()) {
            bm_note_failure("command1-no-debugger");
            return -1;
        }
        const uint64_t got = bm_jit_trap_prepare(want, chunk);
        gBmStats.commands++;
        if (got != want) {
            bm_note_failure("command1-refused");
            return -1;
        }
        done += chunk;
    }
    return 0;
#else
    (void)at;
    (void)length;
    bm_note_failure("no-traps");
    return -1;
#endif
}

static uint8_t *bm_writable_alias(uint8_t *source, uint64_t length) {
    vm_address_t alias = 0;
    vm_prot_t current = VM_PROT_NONE;
    vm_prot_t maximum = VM_PROT_NONE;
    kern_return_t kr = vm_remap(mach_task_self(), &alias, (vm_size_t)length, 0, VM_FLAGS_ANYWHERE,
                                mach_task_self(), (vm_address_t)source, FALSE, &current, &maximum,
                                VM_INHERIT_NONE);
    if (kr != KERN_SUCCESS) {
        bm_note_failure("alias-remap");
        return NULL;
    }
    kr = vm_protect(mach_task_self(), alias, (vm_size_t)length, FALSE, VM_PROT_READ | VM_PROT_WRITE);
    if (kr != KERN_SUCCESS) {
        bm_note_failure("alias-protect");
        vm_deallocate(mach_task_self(), alias, (vm_size_t)length);
        return NULL;
    }
    return (uint8_t *)alias;
}

static void bm_release_views(void) {
    if (gBmRW != NULL) munmap(gBmRW, (size_t)gBmStats.capacity);
    if (gBmRX != NULL) munmap(gBmRX, (size_t)gBmStats.capacity);
    gBmRW = NULL;
    gBmRX = NULL;
}
#endif

int beetle_metal_jit_arena_prepare(uint64_t bytes, int universal) {
#if defined(__APPLE__) && defined(__arm64__)
    bytes = (bytes + BEETLE_METAL_JIT_PAGE - 1) & ~(BEETLE_METAL_JIT_PAGE - 1);
    pthread_mutex_lock(&gBmLock);
    if (gBmStats.state == BEETLE_METAL_JIT_ARENA_ATTACHED) {
        pthread_mutex_unlock(&gBmLock);
        return -1;
    }
    bm_release_views();
    memset(&gBmStats, 0, sizeof gBmStats);
    gBmStats.universal = universal ? 1 : 0;
    gBmStats.state = BEETLE_METAL_JIT_ARENA_FAILED;
    if (bytes == 0 || bytes > BEETLE_METAL_JIT_MAX_CAPACITY) {
        bm_note_failure("capacity");
        pthread_mutex_unlock(&gBmLock);
        return -1;
    }
    const uint64_t started = bm_now_ms();
    void *mapped = mmap(NULL, (size_t)bytes, PROT_READ | PROT_EXEC, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (mapped == MAP_FAILED) {
        bm_note_failure("map-rx");
        pthread_mutex_unlock(&gBmLock);
        return -1;
    }
    uint8_t *rx = (uint8_t *)mapped;
    if (universal && bm_issue_prepare(rx, bytes) != 0) {
        munmap(rx, (size_t)bytes);
        pthread_mutex_unlock(&gBmLock);
        return -1;
    }
    uint8_t *rw = bm_writable_alias(rx, bytes);
    if (rw == NULL) {
        munmap(rx, (size_t)bytes);
        pthread_mutex_unlock(&gBmLock);
        return -1;
    }
    // Round-trip ARM64 execution probe: mov w0, #0x5053 ("PS"); ret
    const uint32_t probe[2] = {0x52800000u | (0x5053u << 5), 0xD65F03C0u};
    memcpy(rw, probe, sizeof probe);
    sys_icache_invalidate(rx, sizeof probe);
    uint32_t (*fn)(void) = (uint32_t (*)(void))(void *)rx;
    if (fn() != 0x5053u) {
        bm_note_failure("executable-probe");
        munmap(rw, (size_t)bytes);
        munmap(rx, (size_t)bytes);
        pthread_mutex_unlock(&gBmLock);
        return -1;
    }
    memset(rw, 0, sizeof probe);
    sys_icache_invalidate(rx, sizeof probe);
    gBmRX = rx;
    gBmRW = rw;
    gBmStats.capacity = bytes;
    gBmStats.executableProbe = 1;
    gBmStats.prepareMilliseconds = bm_now_ms() - started;
    gBmStats.state =
        universal ? BEETLE_METAL_JIT_ARENA_ATTACHED : BEETLE_METAL_JIT_ARENA_READY;
    pthread_mutex_unlock(&gBmLock);
    return 0;
#else
    (void)bytes;
    pthread_mutex_lock(&gBmLock);
    memset(&gBmStats, 0, sizeof gBmStats);
    gBmStats.universal = universal ? 1 : 0;
    gBmStats.state = BEETLE_METAL_JIT_ARENA_FAILED;
    bm_note_failure("unsupported-platform");
    pthread_mutex_unlock(&gBmLock);
    return -1;
#endif
}

uint64_t beetle_metal_jit_arena_probe(uint64_t nonce) {
#if BM_JIT_HAVE_TRAPS
    pthread_mutex_lock(&gBmLock);
    uint64_t answer = 0;
    if (gBmStats.universal && !gBmStats.detached && bm_live_debugger()) {
        answer = bm_jit_trap_probe(nonce);
        gBmStats.nonceProbe = (answer == nonce + 1);
        if (!gBmStats.nonceProbe) bm_note_failure("nonce-probe");
    }
    pthread_mutex_unlock(&gBmLock);
    return answer;
#else
    (void)nonce;
    return 0;
#endif
}

int beetle_metal_jit_arena_detach(void) {
    int issued = 0;
#if BM_JIT_HAVE_TRAPS
    pthread_mutex_lock(&gBmLock);
    if (gBmStats.universal && !gBmStats.detached && bm_live_debugger()) {
        bm_jit_trap_detach();
        gBmStats.detached = 1;
        issued = 1;
        if (gBmStats.state == BEETLE_METAL_JIT_ARENA_ATTACHED) {
            gBmStats.state = gBmStats.nonceProbe ? BEETLE_METAL_JIT_ARENA_READY
                                                 : BEETLE_METAL_JIT_ARENA_FAILED;
        }
    }
    pthread_mutex_unlock(&gBmLock);
#endif
    return issued;
}

int beetle_metal_jit_arena_ready(void) {
    pthread_mutex_lock(&gBmLock);
    const int ready = (gBmStats.state == BEETLE_METAL_JIT_ARENA_READY && gBmRX != NULL);
    pthread_mutex_unlock(&gBmLock);
    return ready;
}

static uint64_t bm_arena_available(void) {
    pthread_mutex_lock(&gBmLock);
    const uint64_t avail = (gBmStats.state == BEETLE_METAL_JIT_ARENA_READY)
                               ? (gBmStats.capacity - gBmStats.used)
                               : 0;
    pthread_mutex_unlock(&gBmLock);
    return avail;
}

static int bm_arena_allocate(uint64_t bytes, uint64_t *rx, uint64_t *rw) {
    if (!rx || !rw || bytes == 0) return -1;
    const uint64_t rounded = (bytes + BEETLE_METAL_JIT_PAGE - 1) & ~(BEETLE_METAL_JIT_PAGE - 1);
    int res = -1;
    pthread_mutex_lock(&gBmLock);
    if (gBmStats.state == BEETLE_METAL_JIT_ARENA_READY && gBmRX != NULL &&
        rounded >= bytes && rounded <= gBmStats.capacity - gBmStats.used) {
        *rx = (uint64_t)(uintptr_t)(gBmRX + gBmStats.used);
        *rw = (uint64_t)(uintptr_t)(gBmRW + gBmStats.used);
        gBmStats.used += rounded;
        gBmStats.blocks++;
        res = 0;
    } else {
        gBmStats.refusedBlocks++;
    }
    pthread_mutex_unlock(&gBmLock);
    return res;
}

static void bm_arena_flush(uint64_t rx, uint64_t bytes) {
#if defined(__APPLE__)
    if (rx != 0 && bytes != 0) sys_icache_invalidate((void *)(uintptr_t)rx, (size_t)bytes);
#else
    (void)rx;
    (void)bytes;
#endif
}

static NeoBeetleMetalJitV1 gBmJitV1 = {
    1u,
    (uint32_t)sizeof(NeoBeetleMetalJitV1),
    BEETLE_METAL_JIT_PAGE,
    bm_arena_available,
    bm_arena_allocate,
    bm_arena_flush,
};

const NeoBeetleMetalJitV1 *beetle_metal_jit_arena_interface(void) {
    return &gBmJitV1;
}

void beetle_metal_jit_arena_note_installed(void) {
    pthread_mutex_lock(&gBmLock);
    gBmStats.installed = 1;
    pthread_mutex_unlock(&gBmLock);
}

void beetle_metal_jit_arena_release(void) {
    pthread_mutex_lock(&gBmLock);
    if (gBmStats.state != BEETLE_METAL_JIT_ARENA_ATTACHED) {
#if defined(__APPLE__)
        bm_release_views();
#endif
        gBmStats.state = BEETLE_METAL_JIT_ARENA_OFF;
        gBmStats.used = 0;
        gBmStats.installed = 0;
    }
    pthread_mutex_unlock(&gBmLock);
}

void beetle_metal_jit_arena_stats(BeetleMetalJitArenaStats *out) {
    if (!out) return;
    pthread_mutex_lock(&gBmLock);
    *out = gBmStats;
    pthread_mutex_unlock(&gBmLock);
}
