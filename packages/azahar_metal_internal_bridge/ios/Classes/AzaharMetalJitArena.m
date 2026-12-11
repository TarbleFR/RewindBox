// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Dual-mapped W^X JIT code arena (R|X + R|W alias via vm_remap) for AzaharMetalCore on iOS arm64.

#include "AzaharMetalJitArena.h"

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

static pthread_mutex_t gAzMetalLock = PTHREAD_MUTEX_INITIALIZER;
static AzaharMetalJitArenaStats gAzMetalStats;
static uint8_t *gAzMetalRX = NULL;
static uint8_t *gAzMetalRW = NULL;

static uint64_t az_now_ms(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * 1000ull + (uint64_t)now.tv_nsec / 1000000ull;
}

static void az_note_failure(const char *reason) {
    if (gAzMetalStats.failure[0] == 0) {
        snprintf(gAzMetalStats.failure, sizeof gAzMetalStats.failure, "%s", reason);
    }
}

#if defined(__APPLE__) && defined(__arm64__)
__attribute__((naked, noinline)) static uint64_t az_jit_trap_prepare(uint64_t address, uint64_t length) {
    __asm__("mov x16, #1\n"
            "brk #0xf00d\n"
            "ret");
}
__attribute__((naked, noinline)) static uint64_t az_jit_trap_probe(uint64_t nonce) {
    __asm__("mov x16, #3\n"
            "brk #0xf00d\n"
            "ret");
}
__attribute__((naked, noinline)) static void az_jit_trap_detach(void) {
    __asm__("mov x16, #0\n"
            "brk #0xf00d\n"
            "ret");
}
#define AZ_METAL_JIT_HAVE_TRAPS 1
#else
#define AZ_METAL_JIT_HAVE_TRAPS 0
#endif

#if defined(__APPLE__)
static int az_live_debugger(void) {
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    struct kinfo_proc info;
    memset(&info, 0, sizeof info);
    size_t size = sizeof info;
    return sysctl(mib, 4, &info, &size, NULL, 0) == 0 && size == sizeof info &&
           (info.kp_proc.p_flag & P_TRACED) != 0;
}

static int az_issue_prepare(uint8_t *at, uint64_t length) {
#if AZ_METAL_JIT_HAVE_TRAPS
    for (uint64_t done = 0; done < length;) {
        const uint64_t chunk = (length - done < AZAHAR_METAL_JIT_COMMAND_CHUNK)
                                   ? (length - done)
                                   : AZAHAR_METAL_JIT_COMMAND_CHUNK;
        const uint64_t want = (uint64_t)(uintptr_t)(at + done);
        if (!az_live_debugger()) {
            az_note_failure("command1-no-debugger");
            return -1;
        }
        const uint64_t got = az_jit_trap_prepare(want, chunk);
        gAzMetalStats.commands++;
        if (got != want) {
            az_note_failure("command1-refused");
            return -1;
        }
        done += chunk;
    }
    return 0;
#else
    (void)at;
    (void)length;
    az_note_failure("no-traps");
    return -1;
#endif
}

static uint8_t *az_writable_alias(uint8_t *source, uint64_t length) {
    vm_address_t alias = 0;
    vm_prot_t current = VM_PROT_NONE;
    vm_prot_t maximum = VM_PROT_NONE;
    kern_return_t kr = vm_remap(mach_task_self(), &alias, (vm_size_t)length, 0, VM_FLAGS_ANYWHERE,
                                mach_task_self(), (vm_address_t)source, FALSE, &current, &maximum,
                                VM_INHERIT_NONE);
    if (kr != KERN_SUCCESS) {
        az_note_failure("alias-remap");
        return NULL;
    }
    kr = vm_protect(mach_task_self(), alias, (vm_size_t)length, FALSE, VM_PROT_READ | VM_PROT_WRITE);
    if (kr != KERN_SUCCESS) {
        az_note_failure("alias-protect");
        vm_deallocate(mach_task_self(), alias, (vm_size_t)length);
        return NULL;
    }
    return (uint8_t *)alias;
}

static void az_release_views(void) {
    if (gAzMetalRW != NULL) munmap(gAzMetalRW, (size_t)gAzMetalStats.capacity);
    if (gAzMetalRX != NULL) munmap(gAzMetalRX, (size_t)gAzMetalStats.capacity);
    gAzMetalRW = NULL;
    gAzMetalRX = NULL;
}
#endif

int azahar_metal_jit_arena_prepare(uint64_t bytes, int universal) {
#if defined(__APPLE__) && defined(__arm64__)
    bytes = (bytes + AZAHAR_METAL_JIT_PAGE - 1) & ~(AZAHAR_METAL_JIT_PAGE - 1);
    pthread_mutex_lock(&gAzMetalLock);
    if (gAzMetalStats.state == AZAHAR_METAL_JIT_ARENA_ATTACHED) {
        pthread_mutex_unlock(&gAzMetalLock);
        return -1;
    }
    az_release_views();
    memset(&gAzMetalStats, 0, sizeof gAzMetalStats);
    gAzMetalStats.universal = universal ? 1 : 0;
    gAzMetalStats.state = AZAHAR_METAL_JIT_ARENA_FAILED;
    if (bytes == 0 || bytes > AZAHAR_METAL_JIT_MAX_CAPACITY) {
        az_note_failure("capacity");
        pthread_mutex_unlock(&gAzMetalLock);
        return -1;
    }
    const uint64_t started = az_now_ms();
    void *mapped = mmap(NULL, (size_t)bytes, PROT_READ | PROT_EXEC, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (mapped == MAP_FAILED) {
        az_note_failure("map-rx");
        pthread_mutex_unlock(&gAzMetalLock);
        return -1;
    }
    uint8_t *rx = (uint8_t *)mapped;
    if (universal && az_issue_prepare(rx, bytes) != 0) {
        munmap(rx, (size_t)bytes);
        pthread_mutex_unlock(&gAzMetalLock);
        return -1;
    }
    uint8_t *rw = az_writable_alias(rx, bytes);
    if (rw == NULL) {
        munmap(rx, (size_t)bytes);
        pthread_mutex_unlock(&gAzMetalLock);
        return -1;
    }
    // Executable round-trip probe: mov w0, #0x4D54 ("MT"); ret
    const uint32_t probe[2] = {0x52800000u | (0x4D54u << 5), 0xD65F03C0u};
    memcpy(rw, probe, sizeof probe);
    sys_icache_invalidate(rx, sizeof probe);
    uint32_t (*fn)(void) = (uint32_t (*)(void))(void *)rx;
    if (fn() != 0x4D54u) {
        az_note_failure("executable-probe");
        munmap(rw, (size_t)bytes);
        munmap(rx, (size_t)bytes);
        pthread_mutex_unlock(&gAzMetalLock);
        return -1;
    }
    memset(rw, 0, sizeof probe);
    sys_icache_invalidate(rx, sizeof probe);
    gAzMetalRX = rx;
    gAzMetalRW = rw;
    gAzMetalStats.capacity = bytes;
    gAzMetalStats.executableProbe = 1;
    gAzMetalStats.prepareMilliseconds = az_now_ms() - started;
    gAzMetalStats.state =
        universal ? AZAHAR_METAL_JIT_ARENA_ATTACHED : AZAHAR_METAL_JIT_ARENA_READY;
    pthread_mutex_unlock(&gAzMetalLock);
    return 0;
#else
    (void)bytes;
    pthread_mutex_lock(&gAzMetalLock);
    memset(&gAzMetalStats, 0, sizeof gAzMetalStats);
    gAzMetalStats.universal = universal ? 1 : 0;
    gAzMetalStats.state = AZAHAR_METAL_JIT_ARENA_FAILED;
    az_note_failure("unsupported-platform");
    pthread_mutex_unlock(&gAzMetalLock);
    return -1;
#endif
}

uint64_t azahar_metal_jit_arena_probe(uint64_t nonce) {
#if AZ_METAL_JIT_HAVE_TRAPS
    pthread_mutex_lock(&gAzMetalLock);
    uint64_t answer = 0;
    if (gAzMetalStats.universal && !gAzMetalStats.detached && az_live_debugger()) {
        answer = az_jit_trap_probe(nonce);
        gAzMetalStats.nonceProbe = (answer == nonce + 1);
        if (!gAzMetalStats.nonceProbe) az_note_failure("nonce-probe");
    }
    pthread_mutex_unlock(&gAzMetalLock);
    return answer;
#else
    (void)nonce;
    return 0;
#endif
}

int azahar_metal_jit_arena_detach(void) {
    int issued = 0;
#if AZ_METAL_JIT_HAVE_TRAPS
    pthread_mutex_lock(&gAzMetalLock);
    if (gAzMetalStats.universal && !gAzMetalStats.detached && az_live_debugger()) {
        az_jit_trap_detach();
        gAzMetalStats.detached = 1;
        issued = 1;
        if (gAzMetalStats.state == AZAHAR_METAL_JIT_ARENA_ATTACHED) {
            gAzMetalStats.state = gAzMetalStats.nonceProbe ? AZAHAR_METAL_JIT_ARENA_READY
                                                           : AZAHAR_METAL_JIT_ARENA_FAILED;
        }
    }
    pthread_mutex_unlock(&gAzMetalLock);
#endif
    return issued;
}

int azahar_metal_jit_arena_ready(void) {
    pthread_mutex_lock(&gAzMetalLock);
    const int ready = (gAzMetalStats.state == AZAHAR_METAL_JIT_ARENA_READY && gAzMetalRX != NULL);
    pthread_mutex_unlock(&gAzMetalLock);
    return ready;
}

static int az_arena_allocate(uint64_t bytes, uint64_t *rx, uint64_t *rw) {
    if (!rx || !rw || bytes == 0) return -1;
    const uint64_t rounded = (bytes + AZAHAR_METAL_JIT_PAGE - 1) & ~(AZAHAR_METAL_JIT_PAGE - 1);
    int res = -1;
    pthread_mutex_lock(&gAzMetalLock);
    if (gAzMetalStats.state == AZAHAR_METAL_JIT_ARENA_READY && gAzMetalRX != NULL &&
        rounded >= bytes && rounded <= gAzMetalStats.capacity - gAzMetalStats.used) {
        *rx = (uint64_t)(uintptr_t)(gAzMetalRX + gAzMetalStats.used);
        *rw = (uint64_t)(uintptr_t)(gAzMetalRW + gAzMetalStats.used);
        gAzMetalStats.used += rounded;
        gAzMetalStats.blocks++;
        res = 0;
    } else {
        gAzMetalStats.refusedBlocks++;
    }
    pthread_mutex_unlock(&gAzMetalLock);
    return res;
}

static void az_arena_flush(uint64_t rx, uint64_t bytes) {
#if defined(__APPLE__)
    if (rx != 0 && bytes != 0) sys_icache_invalidate((void *)(uintptr_t)rx, (size_t)bytes);
#else
    (void)rx;
    (void)bytes;
#endif
}

static uint64_t az_arena_available(void) {
    pthread_mutex_lock(&gAzMetalLock);
    const uint64_t avail = (gAzMetalStats.state == AZAHAR_METAL_JIT_ARENA_READY)
                               ? (gAzMetalStats.capacity - gAzMetalStats.used)
                               : 0;
    pthread_mutex_unlock(&gAzMetalLock);
    return avail;
}

static NeoAzaharMetalJitV1 gAzMetalJitV1 = {
    1u,
    (uint32_t)sizeof(NeoAzaharMetalJitV1),
    AZAHAR_METAL_JIT_PAGE,
    0,
    az_arena_allocate,
    az_arena_flush,
    az_arena_available,
};

const NeoAzaharMetalJitV1 *azahar_metal_jit_arena_interface(void) {
    pthread_mutex_lock(&gAzMetalLock);
    gAzMetalJitV1.capacity =
        (gAzMetalStats.state == AZAHAR_METAL_JIT_ARENA_READY) ? gAzMetalStats.capacity : 0;
    pthread_mutex_unlock(&gAzMetalLock);
    return &gAzMetalJitV1;
}

void azahar_metal_jit_arena_note_installed(void) {
    pthread_mutex_lock(&gAzMetalLock);
    gAzMetalStats.installed = 1;
    pthread_mutex_unlock(&gAzMetalLock);
}

void azahar_metal_jit_arena_release(void) {
    pthread_mutex_lock(&gAzMetalLock);
    if (gAzMetalStats.state != AZAHAR_METAL_JIT_ARENA_ATTACHED) {
#if defined(__APPLE__)
        az_release_views();
#endif
        gAzMetalStats.state = AZAHAR_METAL_JIT_ARENA_OFF;
        gAzMetalStats.used = 0;
        gAzMetalStats.installed = 0;
    }
    pthread_mutex_unlock(&gAzMetalLock);
}

void azahar_metal_jit_arena_stats(AzaharMetalJitArenaStats *out) {
    if (!out) return;
    pthread_mutex_lock(&gAzMetalLock);
    *out = gAzMetalStats;
    pthread_mutex_unlock(&gAzMetalLock);
}
