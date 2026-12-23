"""The background collector's thread stays alive without any collection being requested (every title).

Measured (the maintainer's reading of the IPA 895 capture 8df1c7cb, Hogwarts Legacy, and the engine's own journal
lines, no new counter): a background gen2 about every 15 s that lasts about 4 s, frames falling from 28-30 to about
24 FPS while it runs, and 35 to 66 MiB/s decompressed by the kernel during the collections; the board's reading of
segment 4: the engine asks for a background gen2 12 to 16 s after the previous one (adapt_bgc_keepalive) to keep the
collector's thread. IPA 739 and 740 (adapt_keepalive_hold_off): when that request was held, the thread left after its
20 s idle wait and the runtime's next gen2 met the thread start race and ran blocking (334.5 and 518.3 ms); the
runtime's own gen2s were then 14 to 22 s apart in streaming.

What the code shows (dotnet/runtime v10.0.0 gc.cpp, the source of the official iOS packs; the packs' own
libRuntime.WorkstationGC.a, digests pinned in nativeaot-gc-rebuild.json, disassembled): WKS::gc_heap::keep_bgc_threads_p
(one int, __DATA,__common, global and hidden like gc_background_running) has three uses in gcwks.cpp.o, three
relocation pairs in __text:
- garbage_collect stores 1 when it decides a background collection;
- bgc_thread_function stores 0 when a background collection ends (with gc_background_running, under the GC lock);
- bgc_thread_function reads it when its wait for work times out after 20 000 ms: not zero, the thread waits again ("GC
  thread needed, not exiting"); zero, it clears bgc_thread and leaves. The next background gen2 then creates a thread,
  and NativeAOT's CreateThread returns before the new thread sets bgc_thread: that gen2 may run blocking and compacting
  (docs/melonx-bgc-fallback-2026-11-05.md). The keep-alive's requests exist only to stay inside that 20 s.
Nothing else in the collector reads or writes the flag; the server collector's threads wait without a timeout.

Change (RewindBoxRuntimeYield.c, the Core's own sched_yield; every title): each sched_yield of the image sets the flag
to 1 when it reads 0. The collector clears it at the end of every background collection and the next yield sets it
again, so the thread's timed-out wait always finds it set and waits again: the thread no longer leaves, and no
background gen2 has to create it after the first one. adapt_keepalive_no_collection (next adapter) then ends the
keep-alive's requests and yields once a poll, so a yield follows each collection within 250 ms whatever else runs.

What stays: which collections run and when (budgets, ConserveMemory 5, HighMemoryPercent 99, gen0 size), the
collector's code (no runtime library is rebuilt, replaced or relinked), the flag's three uses, sched_yield's two
behaviours and the suspension-pending flag. The first background collection of a process still creates the thread, as
before. Cost: one load per yield, on the cache line of gc_background_running that sched_yield already reads, and one
store per background collection.

Not measured: no iPhone has run this code. Expected with adapt_keepalive_no_collection: background gen2s only on the
runtime's own schedule (the gcKeepAlive summary: requests 0, background records seen) and no in-play blocking gen2
flagged fellBackFromBackground after the first one.

Fail closed: the C file must be the one adapt_bgc_suspension_pending leaves; the link fails if the runtime no longer
defines the flag. Rollback: drop this adapter and adapt_keepalive_no_collection from prepare_embedded.py and ORDER.
"""
import hashlib

from adapt_session import once

C_FILE = 'src/Ryujinx.Library/RewindBoxRuntimeYield.c'
# The preparation of Core 93da4057e: the file as adapt_bgc_suspension_pending leaves it.
BASELINE = {
    C_FILE: '82715b2df55f50ec7def3fec1be6957ba665613de0075ddd22f421b5992863ee',
}

DECLARATION_OLD = '''extern volatile int g_fSuspensionPending;
'''
DECLARATION_NEW = '''extern volatile int g_fSuspensionPending;

/* RewindBox (adapt_bgc_thread_kept): gc.cpp of the workstation collector (BOOL WKS::gc_heap::keep_bgc_threads_p, one
 * int). The background collector's thread reads it only when its 20 s wait for work times out (bgc_thread_function):
 * not zero, it waits again; zero, it leaves, and the next background collection has to create a thread, which the
 * NativeAOT 10.0.0 runtime can lose to a race and run blocking and compacting. The collector sets it when it decides a
 * background collection and clears it when one ends. The link fails if the runtime has no such symbol. */
extern volatile int rewindbox_keep_bgc_threads_p __asm__("__ZN3WKS7gc_heap18keep_bgc_threads_pE");
'''

BODY_OLD = '''int sched_yield(void)
{
'''
BODY_NEW = '''int sched_yield(void)
{
    /* RewindBox (adapt_bgc_thread_kept): set again after each background collection, so the collector's thread never
     * leaves on its idle wait. */
    if (rewindbox_keep_bgc_threads_p == 0) {
        rewindbox_keep_bgc_threads_p = 1;
    }

'''

PAIRS = ((DECLARATION_OLD, DECLARATION_NEW), (BODY_OLD, BODY_NEW))


def apply(source):
    path = source / C_FILE
    digests = list(BASELINE.items())  # empty when the adapter control reverses this adapter
    for name, expected in digests:
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name
    for old, new in PAIRS:
        once(path, old, new)
    return [path]
