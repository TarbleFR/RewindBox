// Copyright 2026 RewindBox
// Licensed under GPLv2 or any later version.
//
// Dual-mapped W^X 32 MiB JIT code arena (R|X + R|W vm_remap alias) for MupenMetalCore AArch64 JIT.

#include "MupenMetalJitArena.h"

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

static pthread_mutex_t gMmLock = PTHREAD_MUTEX_INITIALIZER;
static MupenMetalJitArenaStats gMmStats;
static uint8_t *gMmRX = NULL;
static uint8_t *gMmRW = NULL;

static uint64_t mm_now_ms(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * 1000ull + (uint64_t)now.tv_nsec / 1000000ull;
}

static void mm_note_failure(const char *reason) {
    if (gMmStats.failure[0] == 0) {
        snprintf(gMmStats.failure, sizeof gMmStats.failure, "%s", reason);
    }
}

#if defined(__APPLE__) && defined(__arm64__)
__attribute__((naked, noinline)) static uint64_t mm_jit_trap_prepare(uint64_t address, uint64_t length) {
    __asm__("mov x16, #1\n"
            "brk #0xf00d\n"
            "ret");
}
__attribute__((naked, noinline)) static uint64_t mm_jit_trap_probe(uint64_t nonce) {
    __asm__("mov x16, #3\n"
            "brk #0xf00d\n"
            "ret");
}
__attribute__((naked, noinline)) static void mm_jit_trap_detach(void) {
    __asm__("mov x16, #0\n"
            "brk #0xf00d\n"
            "ret");
}
#define MM_JIT_HAVE_TRAPS 1
#else
#define MM_JIT_HAVE_TRAPS 0
#endif

#if defined(__APPLE__)
static int mm_live_debugger(void) {
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    struct kinfo_proc info;
    memset(&info, 0, sizeof info);
    size_t size = sizeof info;
    return sysctl(mib, 4, &info, &size, NULL, 0) == 0 && size == sizeof info &&
           (info.kp_proc.p_flag & P_TRACED) != 0;
}

static int mm_issue_prepare(uint8_t *at, uint64_t length) {
#if MM_JIT_HAVE_TRAPS
    for (uint64_t done = 0; done < length;) {
        const uint64_t chunk = (length - done < MUPEN_METAL_JIT_COMMAND_CHUNK)
                                   ? (length - done)
                                   : MUPEN_METAL_JIT_COMMAND_CHUNK;
        const uint64_t want = (uint64_t)(uintptr_t)(at + done);
        if (!mm_live_debugger()) {
            mm_note_failure("command1-no-debugger");
            return -1;
        }
        const uint64_t got = mm_jit_trap_prepare(want, chunk);
        gMmStats.commands++;
        if (got != want) {
            mm_note_failure("command1-refused");
            return -1;
        }
        done += chunk;
    }
    return 0;
#else
    (void)at;
    (void)length;
    mm_note_failure("no-traps");
    return -1;
#endif
}

static uint8_t *mm_writable_alias(uint8_t *source, uint64_t length) {
    vm_address_t alias = 0;
    vm_prot_t current = VM_PROT_NONE;
    vm_prot_t maximum = VM_PROT_NONE;
    kern_return_t kr = vm_remap(mach_task_self(), &alias, (vm_size_t)length, 0, VM_FLAGS_ANYWHERE,
                                mach_task_self(), (vm_address_t)source, FALSE, &current, &maximum,
                                VM_INHERIT_NONE);
    if (kr != KERN_SUCCESS) {
        mm_note_failure("alias-remap");
        return NULL;
    }
    kr = vm_protect(mach_task_self(), alias, (vm_size_t)length, FALSE, VM_PROT_READ | VM_PROT_WRITE);
    if (kr != KERN_SUCCESS) {
        mm_note_failure("alias-protect");
        vm_deallocate(mach_task_self(), alias, (vm_size_t)length);
        return NULL;
    }
    return (uint8_t *)alias;
}

static void mm_release_views(void) {
    if (gMmRW != NULL) munmap(gMmRW, (size_t)gMmStats.capacity);
    if (gMmRX != NULL) munmap(gMmRX, (size_t)gMmStats.capacity);
    gMmRW = NULL;
    gMmRX = NULL;
}
#endif

int mupen_metal_jit_arena_prepare(uint64_t bytes, int universal) {
#if defined(__APPLE__) && defined(__arm64__)
    bytes = (bytes + MUPEN_METAL_JIT_PAGE - 1) & ~(MUPEN_METAL_JIT_PAGE - 1);
    pthread_mutex_lock(&gMmLock);
    if (gMmStats.state == MUPEN_METAL_JIT_ARENA_ATTACHED) {
        pthread_mutex_unlock(&gMmLock);
        return -1;
    }
    mm_release_views();
    memset(&gMmStats, 0, sizeof gMmStats);
    gMmStats.universal = universal ? 1 : 0;
    gMmStats.state = MUPEN_METAL_JIT_ARENA_FAILED;
    if (bytes == 0 || bytes > MUPEN_METAL_JIT_MAX_CAPACITY) {
        mm_note_failure("capacity");
        pthread_mutex_unlock(&gMmLock);
        return -1;
    }
    const uint64_t started = mm_now_ms();
    void *mapped = mmap(NULL, (size_t)bytes, PROT_READ | PROT_EXEC, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (mapped == MAP_FAILED) {
        mm_note_failure("map-rx");
        pthread_mutex_unlock(&gMmLock);
        return -1;
    }
    uint8_t *rx = (uint8_t *)mapped;
    if (universal && mm_issue_prepare(rx, bytes) != 0) {
        munmap(rx, (size_t)bytes);
        pthread_mutex_unlock(&gMmLock);
        return -1;
    }
    uint8_t *rw = mm_writable_alias(rx, bytes);
    if (rw == NULL) {
        munmap(rx, (size_t)bytes);
        pthread_mutex_unlock(&gMmLock);
        return -1;
    }
    // Round-trip ARM64 execution probe: mov w0, #0x4E36 ("N6"); ret
    const uint32_t probe[2] = {0x52800000u | (0x4E36u << 5), 0xD65F03C0u};
    memcpy(rw, probe, sizeof probe);
    sys_icache_invalidate(rx, sizeof probe);
    uint32_t (*fn)(void) = (uint32_t (*)(void))(void *)rx;
    if (fn() != 0x4E36u) {
        mm_note_failure("executable-probe");
        munmap(rw, (size_t)bytes);
        munmap(rx, (size_t)bytes);
        pthread_mutex_unlock(&gMmLock);
        return -1;
    }
    memset(rw, 0, sizeof probe);
    sys_icache_invalidate(rx, sizeof probe);
    gMmRX = rx;
    gMmRW = rw;
    gMmStats.capacity = bytes;
    gMmStats.executableProbe = 1;
    gMmStats.prepareMilliseconds = mm_now_ms() - started;
    gMmStats.state =
        universal ? MUPEN_METAL_JIT_ARENA_ATTACHED : MUPEN_METAL_JIT_ARENA_READY;
    pthread_mutex_unlock(&gMmLock);
    return 0;
#else
    (void)bytes;
    pthread_mutex_lock(&gMmLock);
    memset(&gMmStats, 0, sizeof gMmStats);
    gMmStats.universal = universal ? 1 : 0;
    gMmStats.state = MUPEN_METAL_JIT_ARENA_FAILED;
    mm_note_failure("unsupported-platform");
    pthread_mutex_unlock(&gMmLock);
    return -1;
#endif
}

uint64_t mupen_metal_jit_arena_probe(uint64_t nonce) {
#if MM_JIT_HAVE_TRAPS
    pthread_mutex_lock(&gMmLock);
    uint64_t answer = 0;
    if (gMmStats.universal && !gMmStats.detached && mm_live_debugger()) {
        answer = mm_jit_trap_probe(nonce);
        gMmStats.nonceProbe = (answer == nonce + 1);
        if (!gMmStats.nonceProbe) mm_note_failure("nonce-probe");
    }
    pthread_mutex_unlock(&gMmLock);
    return answer;
#else
    (void)nonce;
    return 0;
#endif
}

int mupen_metal_jit_arena_detach(void) {
    int issued = 0;
#if MM_JIT_HAVE_TRAPS
    pthread_mutex_lock(&gMmLock);
    if (gMmStats.universal && !gMmStats.detached && mm_live_debugger()) {
        mm_jit_trap_detach();
        gMmStats.detached = 1;
        issued = 1;
        if (gMmStats.state == MUPEN_METAL_JIT_ARENA_ATTACHED) {
            gMmStats.state = gMmStats.nonceProbe ? MUPEN_METAL_JIT_ARENA_READY
                                                 : MUPEN_METAL_JIT_ARENA_FAILED;
        }
    }
    pthread_mutex_unlock(&gMmLock);
#endif
    return issued;
}

int mupen_metal_jit_arena_ready(void) {
    pthread_mutex_lock(&gMmLock);
    const int ready = (gMmStats.state == MUPEN_METAL_JIT_ARENA_READY && gMmRX != NULL);
    pthread_mutex_unlock(&gMmLock);
    return ready;
}

int mupen_metal_jit_arena_reset_for_reuse(uint64_t minBytes) {
    pthread_mutex_lock(&gMmLock);
    int reusable = 0;
    if (gMmStats.state == MUPEN_METAL_JIT_ARENA_READY && gMmRX != NULL && gMmRW != NULL &&
        gMmStats.capacity >= minBytes && gMmStats.capacity >= (4ull << 20)) {
        gMmStats.used = 0;
        gMmStats.installed = 0;
        gMmStats.blocks = 0;
        gMmStats.refusedBlocks = 0;
#if defined(__APPLE__)
        memset(gMmRW, 0, 256);
        sys_icache_invalidate(gMmRX, 256);
#endif
        reusable = 1;
    }
    pthread_mutex_unlock(&gMmLock);
    return reusable;
}

static uint64_t mm_arena_available(void) {
    pthread_mutex_lock(&gMmLock);
    const uint64_t avail = (gMmStats.state == MUPEN_METAL_JIT_ARENA_READY)
                               ? (gMmStats.capacity - gMmStats.used)
                               : 0;
    pthread_mutex_unlock(&gMmLock);
    return avail;
}

static int mm_arena_allocate(uint64_t bytes, uint64_t *rx, uint64_t *rw) {
    if (!rx || !rw || bytes == 0) return -1;
    const uint64_t rounded = (bytes + MUPEN_METAL_JIT_PAGE - 1) & ~(MUPEN_METAL_JIT_PAGE - 1);
    int res = -1;
    pthread_mutex_lock(&gMmLock);
    if (gMmStats.state == MUPEN_METAL_JIT_ARENA_READY && gMmRX != NULL &&
        rounded >= bytes && rounded <= gMmStats.capacity - gMmStats.used) {
        *rx = (uint64_t)(uintptr_t)(gMmRX + gMmStats.used);
        *rw = (uint64_t)(uintptr_t)(gMmRW + gMmStats.used);
        gMmStats.used += rounded;
        gMmStats.blocks++;
        res = 0;
    } else {
        gMmStats.refusedBlocks++;
    }
    pthread_mutex_unlock(&gMmLock);
    return res;
}

static void mm_arena_flush(uint64_t rx, uint64_t bytes) {
#if defined(__APPLE__)
    if (rx != 0 && bytes != 0) sys_icache_invalidate((void *)(uintptr_t)rx, (size_t)bytes);
#else
    (void)rx;
    (void)bytes;
#endif
}

static NeoMupenMetalJitV1 gMmJitV1 = {
    NEO_MUPEN_METAL_ABI_VERSION,
    (uint32_t)sizeof(NeoMupenMetalJitV1),
    MUPEN_METAL_JIT_DEFAULT_CAPACITY,
    MUPEN_METAL_JIT_PAGE,
    mm_arena_available,
    mm_arena_allocate,
    mm_arena_flush,
};

const NeoMupenMetalJitV1 *mupen_metal_jit_arena_interface(void) {
    pthread_mutex_lock(&gMmLock);
    gMmJitV1.capacity = gMmStats.capacity;
    pthread_mutex_unlock(&gMmLock);
    return &gMmJitV1;
}

void mupen_metal_jit_arena_note_installed(void) {
    pthread_mutex_lock(&gMmLock);
    gMmStats.installed = 1;
    pthread_mutex_unlock(&gMmLock);
}

void mupen_metal_jit_arena_release(void) {
    pthread_mutex_lock(&gMmLock);
    if (gMmStats.state != MUPEN_METAL_JIT_ARENA_ATTACHED) {
#if defined(__APPLE__)
        mm_release_views();
#endif
        gMmStats.state = MUPEN_METAL_JIT_ARENA_OFF;
        gMmStats.used = 0;
        gMmStats.installed = 0;
    }
    pthread_mutex_unlock(&gMmLock);
}

void mupen_metal_jit_arena_stats(MupenMetalJitArenaStats *out) {
    if (!out) return;
    pthread_mutex_lock(&gMmLock);
    *out = gMmStats;
    pthread_mutex_unlock(&gMmLock);
}
