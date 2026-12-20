// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Dual-mapped W^X 64 MiB JIT code arena (R|X + R|W vm_remap alias) for DesmumeMetalCore AArch64 JIT.

#include "DesmumeMetalJitArena.h"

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

static pthread_mutex_t gDmLock = PTHREAD_MUTEX_INITIALIZER;
static DesmumeMetalJitArenaStats gDmStats;
static uint8_t *gDmRX = NULL;
static uint8_t *gDmRW = NULL;

static uint64_t dm_now_ms(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * 1000ull + (uint64_t)now.tv_nsec / 1000000ull;
}

static void dm_note_failure(const char *reason) {
    if (gDmStats.failure[0] == 0) {
        snprintf(gDmStats.failure, sizeof gDmStats.failure, "%s", reason);
    }
}

#if defined(__APPLE__) && defined(__arm64__)
__attribute__((naked, noinline)) static uint64_t dm_jit_trap_prepare(uint64_t address, uint64_t length) {
    __asm__("mov x16, #1\n"
            "brk #0xf00d\n"
            "ret");
}
__attribute__((naked, noinline)) static uint64_t dm_jit_trap_probe(uint64_t nonce) {
    __asm__("mov x16, #3\n"
            "brk #0xf00d\n"
            "ret");
}
__attribute__((naked, noinline)) static void dm_jit_trap_detach(void) {
    __asm__("mov x16, #0\n"
            "brk #0xf00d\n"
            "ret");
}
#define DM_JIT_HAVE_TRAPS 1
#else
#define DM_JIT_HAVE_TRAPS 0
#endif

#if defined(__APPLE__)
static int dm_live_debugger(void) {
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    struct kinfo_proc info;
    memset(&info, 0, sizeof info);
    size_t size = sizeof info;
    return sysctl(mib, 4, &info, &size, NULL, 0) == 0 && size == sizeof info &&
           (info.kp_proc.p_flag & P_TRACED) != 0;
}

static int dm_issue_prepare(uint8_t *at, uint64_t length) {
#if DM_JIT_HAVE_TRAPS
    for (uint64_t done = 0; done < length;) {
        const uint64_t chunk = (length - done < DESMUME_METAL_JIT_COMMAND_CHUNK)
                                   ? (length - done)
                                   : DESMUME_METAL_JIT_COMMAND_CHUNK;
        const uint64_t want = (uint64_t)(uintptr_t)(at + done);
        if (!dm_live_debugger()) {
            dm_note_failure("command1-no-debugger");
            return -1;
        }
        const uint64_t got = dm_jit_trap_prepare(want, chunk);
        gDmStats.commands++;
        if (got != want) {
            dm_note_failure("command1-refused");
            return -1;
        }
        done += chunk;
    }
    return 0;
#else
    (void)at;
    (void)length;
    dm_note_failure("no-traps");
    return -1;
#endif
}

static uint8_t *dm_writable_alias(uint8_t *source, uint64_t length) {
    vm_address_t alias = 0;
    vm_prot_t current = VM_PROT_NONE;
    vm_prot_t maximum = VM_PROT_NONE;
    kern_return_t kr = vm_remap(mach_task_self(), &alias, (vm_size_t)length, 0, VM_FLAGS_ANYWHERE,
                                mach_task_self(), (vm_address_t)source, FALSE, &current, &maximum,
                                VM_INHERIT_NONE);
    if (kr != KERN_SUCCESS) {
        dm_note_failure("alias-remap");
        return NULL;
    }
    kr = vm_protect(mach_task_self(), alias, (vm_size_t)length, FALSE, VM_PROT_READ | VM_PROT_WRITE);
    if (kr != KERN_SUCCESS) {
        dm_note_failure("alias-protect");
        vm_deallocate(mach_task_self(), alias, (vm_size_t)length);
        return NULL;
    }
    return (uint8_t *)alias;
}

static void dm_release_views(void) {
    if (gDmRW != NULL) munmap(gDmRW, (size_t)gDmStats.capacity);
    if (gDmRX != NULL) munmap(gDmRX, (size_t)gDmStats.capacity);
    gDmRW = NULL;
    gDmRX = NULL;
}
#endif

int desmume_metal_jit_arena_prepare(uint64_t bytes, int universal) {
#if defined(__APPLE__) && defined(__arm64__)
    bytes = (bytes + DESMUME_METAL_JIT_PAGE - 1) & ~(DESMUME_METAL_JIT_PAGE - 1);
    pthread_mutex_lock(&gDmLock);
    if (gDmStats.state == DESMUME_METAL_JIT_ARENA_ATTACHED) {
        pthread_mutex_unlock(&gDmLock);
        return -1;
    }
    dm_release_views();
    memset(&gDmStats, 0, sizeof gDmStats);
    gDmStats.universal = universal ? 1 : 0;
    gDmStats.state = DESMUME_METAL_JIT_ARENA_FAILED;
    if (bytes == 0 || bytes > DESMUME_METAL_JIT_MAX_CAPACITY) {
        dm_note_failure("capacity");
        pthread_mutex_unlock(&gDmLock);
        return -1;
    }
    const uint64_t started = dm_now_ms();
    void *mapped = mmap(NULL, (size_t)bytes, PROT_READ | PROT_EXEC, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (mapped == MAP_FAILED) {
        dm_note_failure("map-rx");
        pthread_mutex_unlock(&gDmLock);
        return -1;
    }
    uint8_t *rx = (uint8_t *)mapped;
    if (universal && dm_issue_prepare(rx, bytes) != 0) {
        munmap(rx, (size_t)bytes);
        pthread_mutex_unlock(&gDmLock);
        return -1;
    }
    uint8_t *rw = dm_writable_alias(rx, bytes);
    if (rw == NULL) {
        munmap(rx, (size_t)bytes);
        pthread_mutex_unlock(&gDmLock);
        return -1;
    }
    // Round-trip ARM64 execution probe: mov w0, #0x4453 ("DS"); ret
    const uint32_t probe[2] = {0x52800000u | (0x4453u << 5), 0xD65F03C0u};
    memcpy(rw, probe, sizeof probe);
    sys_icache_invalidate(rx, sizeof probe);
    uint32_t (*fn)(void) = (uint32_t (*)(void))(void *)rx;
    if (fn() != 0x4453u) {
        dm_note_failure("executable-probe");
        munmap(rw, (size_t)bytes);
        munmap(rx, (size_t)bytes);
        pthread_mutex_unlock(&gDmLock);
        return -1;
    }
    memset(rw, 0, sizeof probe);
    sys_icache_invalidate(rx, sizeof probe);
    gDmRX = rx;
    gDmRW = rw;
    gDmStats.capacity = bytes;
    gDmStats.executableProbe = 1;
    gDmStats.prepareMilliseconds = dm_now_ms() - started;
    gDmStats.state =
        universal ? DESMUME_METAL_JIT_ARENA_ATTACHED : DESMUME_METAL_JIT_ARENA_READY;
    pthread_mutex_unlock(&gDmLock);
    return 0;
#else
    (void)bytes;
    pthread_mutex_lock(&gDmLock);
    memset(&gDmStats, 0, sizeof gDmStats);
    gDmStats.universal = universal ? 1 : 0;
    gDmStats.state = DESMUME_METAL_JIT_ARENA_FAILED;
    dm_note_failure("unsupported-platform");
    pthread_mutex_unlock(&gDmLock);
    return -1;
#endif
}

uint64_t desmume_metal_jit_arena_probe(uint64_t nonce) {
#if DM_JIT_HAVE_TRAPS
    pthread_mutex_lock(&gDmLock);
    uint64_t answer = 0;
    if (gDmStats.universal && !gDmStats.detached && dm_live_debugger()) {
        answer = dm_jit_trap_probe(nonce);
        gDmStats.nonceProbe = (answer == nonce + 1);
        if (!gDmStats.nonceProbe) dm_note_failure("nonce-probe");
    }
    pthread_mutex_unlock(&gDmLock);
    return answer;
#else
    (void)nonce;
    return 0;
#endif
}

int desmume_metal_jit_arena_detach(void) {
    int issued = 0;
#if DM_JIT_HAVE_TRAPS
    pthread_mutex_lock(&gDmLock);
    if (gDmStats.universal && !gDmStats.detached && dm_live_debugger()) {
        dm_jit_trap_detach();
        gDmStats.detached = 1;
        issued = 1;
        if (gDmStats.state == DESMUME_METAL_JIT_ARENA_ATTACHED) {
            gDmStats.state = gDmStats.nonceProbe ? DESMUME_METAL_JIT_ARENA_READY
                                                 : DESMUME_METAL_JIT_ARENA_FAILED;
        }
    }
    pthread_mutex_unlock(&gDmLock);
#endif
    return issued;
}

int desmume_metal_jit_arena_ready(void) {
    pthread_mutex_lock(&gDmLock);
    const int ready = (gDmStats.state == DESMUME_METAL_JIT_ARENA_READY && gDmRX != NULL);
    pthread_mutex_unlock(&gDmLock);
    return ready;
}

int desmume_metal_jit_arena_reset_for_reuse(uint64_t minBytes) {
    pthread_mutex_lock(&gDmLock);
    int reusable = 0;
    if (gDmStats.state == DESMUME_METAL_JIT_ARENA_READY && gDmRX != NULL && gDmRW != NULL &&
        gDmStats.capacity >= minBytes && gDmStats.capacity >= (4ull << 20)) {
        gDmStats.used = 0;
        gDmStats.installed = 0;
        gDmStats.blocks = 0;
        gDmStats.refusedBlocks = 0;
#if defined(__APPLE__)
        // Clear reserved stub header so the next core session installs fresh stubs cleanly.
        memset(gDmRW, 0, 256);
        sys_icache_invalidate(gDmRX, 256);
#endif
        reusable = 1;
    }
    pthread_mutex_unlock(&gDmLock);
    return reusable;
}

static uint64_t dm_arena_available(void) {
    pthread_mutex_lock(&gDmLock);
    const uint64_t avail = (gDmStats.state == DESMUME_METAL_JIT_ARENA_READY)
                               ? (gDmStats.capacity - gDmStats.used)
                               : 0;
    pthread_mutex_unlock(&gDmLock);
    return avail;
}

static int dm_arena_allocate(uint64_t bytes, uint64_t *rx, uint64_t *rw) {
    if (!rx || !rw || bytes == 0) return -1;
    const uint64_t rounded = (bytes + DESMUME_METAL_JIT_PAGE - 1) & ~(DESMUME_METAL_JIT_PAGE - 1);
    int res = -1;
    pthread_mutex_lock(&gDmLock);
    if (gDmStats.state == DESMUME_METAL_JIT_ARENA_READY && gDmRX != NULL &&
        rounded >= bytes && rounded <= gDmStats.capacity - gDmStats.used) {
        *rx = (uint64_t)(uintptr_t)(gDmRX + gDmStats.used);
        *rw = (uint64_t)(uintptr_t)(gDmRW + gDmStats.used);
        gDmStats.used += rounded;
        gDmStats.blocks++;
        res = 0;
    } else {
        gDmStats.refusedBlocks++;
    }
    pthread_mutex_unlock(&gDmLock);
    return res;
}

static void dm_arena_flush(uint64_t rx, uint64_t bytes) {
#if defined(__APPLE__)
    if (rx != 0 && bytes != 0) sys_icache_invalidate((void *)(uintptr_t)rx, (size_t)bytes);
#else
    (void)rx;
    (void)bytes;
#endif
}

static NeoDesmumeMetalJitV1 gDmJitV1 = {
    NEO_DESMUME_METAL_ABI_VERSION,
    (uint32_t)sizeof(NeoDesmumeMetalJitV1),
    DESMUME_METAL_JIT_DEFAULT_CAPACITY,
    DESMUME_METAL_JIT_PAGE,
    dm_arena_available,
    dm_arena_allocate,
    dm_arena_flush,
};

const NeoDesmumeMetalJitV1 *desmume_metal_jit_arena_interface(void) {
    pthread_mutex_lock(&gDmLock);
    gDmJitV1.capacity = gDmStats.capacity;
    pthread_mutex_unlock(&gDmLock);
    return &gDmJitV1;
}

void desmume_metal_jit_arena_note_installed(void) {
    pthread_mutex_lock(&gDmLock);
    gDmStats.installed = 1;
    pthread_mutex_unlock(&gDmLock);
}

void desmume_metal_jit_arena_release(void) {
    pthread_mutex_lock(&gDmLock);
    if (gDmStats.state != DESMUME_METAL_JIT_ARENA_ATTACHED) {
#if defined(__APPLE__)
        dm_release_views();
#endif
        gDmStats.state = DESMUME_METAL_JIT_ARENA_OFF;
        gDmStats.used = 0;
        gDmStats.installed = 0;
    }
    pthread_mutex_unlock(&gDmLock);
}

void desmume_metal_jit_arena_stats(DesmumeMetalJitArenaStats *out) {
    if (!out) return;
    pthread_mutex_lock(&gDmLock);
    *out = gDmStats;
    pthread_mutex_unlock(&gDmLock);
}
