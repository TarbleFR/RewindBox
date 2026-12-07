/* What this machine's kernel does with the madvise requests the MeloNX engine makes on donated guest memory.
 *
 * One process stands for both sides of the RAM donor. The donor's side: a purgeable allocation boxed in an XPC shared
 * memory object (MeloNXRamDonor.m). The app's side: that object mapped, remapped at a fixed place of one reserved range
 * and the first mapping dropped (MLXRamDonor.m); then a second view remapped over part of the range, as the engine maps
 * guest memory (MachJitWorkaround.cs). The entries that result map a purgeable object, which is the property the kernel
 * paths under test read; who owns the object (here this process, on the phone a donor extension) only decides whose
 * footprint its pages count in.
 *
 * Prints key=value lines and draws no conclusion: test/melonx_donor_kernel_probe.py compares them with what
 * build-utils/melonx/adapt_donor_kernel_zero.py states. Pages are only made resident here: the kernel offers no
 * request that compresses a range on a release build, so what MADV_ZERO does with compressed pages is not observed.
 */
#include <errno.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/utsname.h>
#include <time.h>
#include <unistd.h>
#include <xpc/xpc.h>

#ifndef MAP_MEM_VM_SHARE
#define MAP_MEM_VM_SHARE 0x400000
#endif

/* The values the engine passes (Ryujinx.Memory: MemoryManagement.TryDiscard, TryUndiscard, DonatedMemory.KernelZero). */
enum { ADVICE_FREE_REUSABLE = 7, ADVICE_FREE_REUSE = 8, ADVICE_ZERO = 11 };

enum { CHUNK_PAGES = 256, VIEW_PAGES = 16, TIMED_BYTES = 64 * 1024 * 1024, SLICE_BYTES = 8 * 1024 * 1024 };

typedef struct { const char *key; long long value; } Note;
typedef struct { long long footprint, internal, reusable, purgeable; } Counters;

static Note notes[96];
static int noted;
static size_t page;

static void note(const char *key, long long value)
{
    if (noted < (int)(sizeof notes / sizeof notes[0])) {
        notes[noted].key = key;
        notes[noted].value = value;
        noted++;
    }
}

static int finish(const char *fatal)
{
    struct utsname name;
    memset(&name, 0, sizeof name);
    uname(&name);
    printf("kernel=%s\n", name.release);
    printf("version=%s\n", name.version);
    printf("machine=%s\n", name.machine);
    printf("pageBytes=%zu\n", page);
    printf("chunkPages=%d\n", CHUNK_PAGES);
    for (int i = 0; i < noted; i++) {
        printf("%s=%lld\n", notes[i].key, notes[i].value);
    }
    if (fatal) {
        printf("fatal=%s\n", fatal);
    }
    return fatal ? 2 : 0;
}

/* This process's memory as its ledgers count it, in bytes (-1: not reported). */
static Counters counters(void)
{
    Counters c = { -1, -1, -1, -1 };
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    memset(&info, 0, sizeof info);
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS) {
        c.footprint = (long long)info.phys_footprint;
        c.internal = (long long)info.internal;
        c.reusable = (long long)info.reusable;
        if (count >= TASK_VM_INFO_REV3_COUNT) {
            c.purgeable = (long long)info.ledger_purgeable_nonvolatile;
        }
    }
    return c;
}

static long long pages(long long bytes)
{
    return bytes / (long long)page;
}

/* Pages of the range the kernel holds in memory (-1: not reported). Faults nothing in. */
static long long resident(const void *address, size_t count)
{
    static char state[CHUNK_PAGES];
    long long present = 0;
    if (count > sizeof state || mincore(address, count * page, state) != 0) {
        return -1;
    }
    for (size_t i = 0; i < count; i++) {
        present += (state[i] & MINCORE_INCORE) != 0;
    }
    return present;
}

/* A byte that is never zero and differs from page to page. */
static unsigned char expected(size_t offset)
{
    return (unsigned char)((offset / page * 7 + offset) % 255 + 1);
}

static void fill(unsigned char *base, size_t from, size_t to)
{
    for (size_t i = from; i < to; i++) {
        base[i] = expected(i);
    }
}

static int intact(const unsigned char *base, size_t from, size_t to)
{
    for (size_t i = from; i < to; i++) {
        if (base[i] != expected(i)) {
            return 0;
        }
    }
    return 1;
}

static int zero(const unsigned char *bytes, size_t count)
{
    for (size_t i = 0; i < count; i++) {
        if (bytes[i] != 0) {
            return 0;
        }
    }
    return 1;
}

/* The request; *error is errno when it is refused, 0 otherwise. */
static int advise(void *address, size_t bytes, int advice, int *error)
{
    int result = madvise(address, bytes, advice);
    *error = result == 0 ? 0 : errno;
    return result;
}

static uint64_t now(void)
{
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

/* One donor chunk placed at "target" inside a reserved range. Returns how the app's side got it: 1 through an XPC
 * shared memory object (the product's path), 2 through a memory entry asked from the kernel directly, 3 by a remap of
 * the allocation itself (2 and 3 only if the step before failed), 0 if it could not be placed. The donor's own
 * mapping and its box stay, as they do while a lease lives. */
static int donate(mach_vm_address_t target, mach_vm_size_t bytes)
{
    const mach_port_t self = mach_task_self();
    mach_vm_address_t owner = 0;
    if (mach_vm_allocate(self, &owner, bytes, VM_FLAGS_ANYWHERE | VM_FLAGS_PURGABLE) != KERN_SUCCESS) {
        return 0;
    }

    int via = 1;
    void *scratch = NULL;
    size_t mapped = 0;
    xpc_object_t box = xpc_shmem_create((void *)owner, (size_t)bytes);
    if (box) {
        mapped = xpc_shmem_map(box, &scratch);
    }
    if (!scratch || mapped < bytes) {
        if (scratch && mapped) {
            mach_vm_deallocate(self, (mach_vm_address_t)scratch, mapped);
        }
        memory_object_size_t size = bytes;
        mach_port_t entry = MACH_PORT_NULL;
        mach_vm_address_t address = 0;
        if (mach_make_memory_entry_64(self, &size, owner, VM_PROT_READ | VM_PROT_WRITE | MAP_MEM_VM_SHARE, &entry,
                                      MACH_PORT_NULL) == KERN_SUCCESS &&
            size >= bytes &&
            mach_vm_map(self, &address, bytes, 0, VM_FLAGS_ANYWHERE, entry, 0, 0, VM_PROT_READ | VM_PROT_WRITE,
                        VM_PROT_READ | VM_PROT_WRITE, VM_INHERIT_NONE) == KERN_SUCCESS) {
            via = 2;
            scratch = (void *)address;
            mapped = bytes;
        } else {
            via = 3;
            scratch = (void *)owner;
            mapped = 0;
        }
    }

    vm_prot_t current = VM_PROT_NONE;
    vm_prot_t maximum = VM_PROT_NONE;
    mach_vm_address_t destination = target;
    kern_return_t result = mach_vm_remap(self, &destination, bytes, 0, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE, self,
                                         (mach_vm_address_t)scratch, 0, &current, &maximum, VM_INHERIT_SHARE);
    if (mapped) {
        mach_vm_deallocate(self, (mach_vm_address_t)scratch, mapped);
    }
    return result == KERN_SUCCESS && destination == target ? via : 0;
}

int main(void)
{
    const mach_port_t self = mach_task_self();
    int error = 0;
    Counters before, after;

    page = (size_t)getpagesize();
    const size_t chunk = CHUNK_PAGES * page;
    const size_t quarter = VIEW_PAGES / 4 * page;

    /* 1. Plain anonymous memory, where MADV_FREE_REUSABLE is meant to give the pages back. */
    mach_vm_address_t plain = 0;
    if (mach_vm_allocate(self, &plain, chunk, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) {
        return finish("plain allocation");
    }
    fill((unsigned char *)plain, 0, chunk);
    before = counters();
    note("plain.reusable.rc", advise((void *)plain, chunk, ADVICE_FREE_REUSABLE, &error));
    note("plain.reusable.errno", error);
    after = counters();
    note("plain.reusable.footprintPages", pages(after.footprint - before.footprint));
    note("plain.reusable.reusablePages", pages(after.reusable - before.reusable));
    before = after;
    note("plain.reuse.rc", advise((void *)plain, chunk, ADVICE_FREE_REUSE, &error));
    after = counters();
    note("plain.reuse.footprintPages", pages(after.footprint - before.footprint));
    mach_vm_deallocate(self, plain, chunk);

    /* 2. Donated memory as the app holds it: three donor chunks back to back in one reserved range, and a view of the
     *    pages on both sides of the first boundary. The third chunk is never written. */
    mach_vm_address_t region = 0;
    if (mach_vm_allocate(self, &region, 3 * chunk, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) {
        return finish("region reservation");
    }
    int via = 0;
    for (int i = 0; i < 3; i++) {
        int how = donate(region + i * chunk, chunk);
        if (!how) {
            return finish("donor chunk");
        }
        via = how > via ? how : via;
    }
    note("donor.map.via", via);

    mach_vm_address_t view = 0;
    vm_prot_t current = VM_PROT_NONE;
    vm_prot_t maximum = VM_PROT_NONE;
    if (mach_vm_allocate(self, &view, VIEW_PAGES * page, VM_FLAGS_ANYWHERE) != KERN_SUCCESS ||
        mach_vm_remap(self, &view, VIEW_PAGES * page, 0, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE, self,
                      region + chunk - 2 * quarter, 0, &current, &maximum, VM_INHERIT_DEFAULT) != KERN_SUCCESS) {
        return finish("view");
    }

    unsigned char *bytes = (unsigned char *)region;
    unsigned char *seen = (unsigned char *)view;

    before = counters();
    fill(bytes, 0, 2 * chunk);
    after = counters();
    note("donor.touch.footprintPages", pages(after.footprint - before.footprint));
    note("donor.touch.internalPages", pages(after.internal - before.internal));
    note("donor.touch.purgeablePages", after.purgeable < 0 ? -1 : pages(after.purgeable - before.purgeable));
    note("donor.touch.residentPages", resident(bytes, CHUNK_PAGES) + resident(bytes + chunk, CHUNK_PAGES));

    /* 2a. The request the engine made on a freed block: the whole first chunk. */
    before = counters();
    note("donor.reusable.rc", advise(bytes, chunk, ADVICE_FREE_REUSABLE, &error));
    note("donor.reusable.errno", error);
    after = counters();
    note("donor.reusable.footprintPages", pages(after.footprint - before.footprint));
    note("donor.reusable.reusablePages", pages(after.reusable - before.reusable));
    note("donor.reusable.residentPages", resident(bytes, CHUNK_PAGES));
    note("donor.reusable.intact", intact(bytes, 0, chunk));
    note("donor.reuse.rc", advise(bytes, chunk, ADVICE_FREE_REUSE, &error));
    note("donor.reuse.errno", error);

    /* 2b. The new request, on the last pages of the first chunk and the first pages of the second. */
    unsigned char *crossing = bytes + chunk - quarter;
    const size_t crossed = 2 * quarter;
    note("donor.zero.residentBefore", resident(crossing, crossed / page));
    before = counters();
    note("donor.zero.rc", advise(crossing, crossed, ADVICE_ZERO, &error));
    note("donor.zero.errno", error);
    after = counters();
    note("donor.zero.residentAfter", resident(crossing, crossed / page));
    note("donor.zero.footprintPages", pages(after.footprint - before.footprint));
    note("donor.zero.zeroThroughRegion", zero(crossing, crossed));
    note("donor.zero.zeroThroughView", zero(seen + quarter, crossed));
    note("donor.zero.neighboursIntact", intact(bytes, 0, chunk - quarter) && intact(bytes, chunk + quarter, 2 * chunk));
    seen[quarter] = 0x5A;
    note("donor.zero.viewStillShared", crossing[0] == 0x5A);

    /* 2c. The engine's check when a lease is offered: a byte at each end of the first page, the request, the page read. */
    bytes[0] = 0xA5;
    bytes[page - 1] = 0x5A;
    note("donor.probe.rc", advise(bytes, page, ADVICE_ZERO, &error));
    note("donor.probe.errno", error);
    note("donor.probe.zero", zero(bytes, page));

    /* 2d. Pages that were never written: the request, then one byte read. */
    unsigned char *fresh = bytes + 2 * chunk;
    note("fresh.residentBefore", resident(fresh, CHUNK_PAGES));
    before = counters();
    note("fresh.zero.rc", advise(fresh, chunk, ADVICE_ZERO, &error));
    note("fresh.zero.errno", error);
    after = counters();
    note("fresh.zero.residentAfter", resident(fresh, CHUNK_PAGES));
    note("fresh.zero.footprintPages", pages(after.footprint - before.footprint));
    note("fresh.read.firstByte", *(volatile unsigned char *)fresh);
    note("fresh.read.residentAfter", resident(fresh, CHUNK_PAGES));

    /* 2e. A refusal: the same request through a view made read-only. */
    note("readonly.protect.rc", mprotect(seen, VIEW_PAGES * page, PROT_READ));
    note("readonly.zero.rc", advise(seen + quarter, crossed, ADVICE_ZERO, &error));
    note("readonly.zero.errno", error);
    note("readonly.zero.kept", crossing[0] == 0x5A);

    /* 3. Time of the request and of a clear on resident donated memory (this machine only), in the engine's slices. */
    mach_vm_address_t timed = 0;
    if (mach_vm_allocate(self, &timed, TIMED_BYTES, VM_FLAGS_ANYWHERE) == KERN_SUCCESS && donate(timed, TIMED_BYTES)) {
        unsigned char *block = (unsigned char *)timed;
        uint64_t worst = 0;
        int result = 0;
        memset(block, 0x3C, TIMED_BYTES);
        uint64_t started = now();
        for (size_t done = 0; done < TIMED_BYTES && result == 0; done += SLICE_BYTES) {
            uint64_t slice = now();
            result = advise(block + done, SLICE_BYTES, ADVICE_ZERO, &error);
            slice = now() - slice;
            worst = slice > worst ? slice : worst;
        }
        uint64_t elapsed = now() - started;
        note("timed.bytes", TIMED_BYTES);
        note("timed.zero.rc", result);
        note("timed.zero.microseconds", (long long)(elapsed / 1000));
        note("timed.zero.worstSliceMicroseconds", (long long)(worst / 1000));
        note("timed.zero.zero", zero(block, TIMED_BYTES));
        memset(block, 0x3C, TIMED_BYTES);
        started = now();
        memset(block, 0, TIMED_BYTES);
        elapsed = now() - started;
        note("timed.clear.microseconds", (long long)(elapsed / 1000));
        note("timed.clear.zero", zero(block, TIMED_BYTES));
    } else {
        note("timed.bytes", 0);
    }

    return finish(NULL);
}
