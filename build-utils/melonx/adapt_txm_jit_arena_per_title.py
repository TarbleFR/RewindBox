"""Keep the default 512 MiB TXM JIT code arena for every title except Hogwarts Legacy with its update (1 GiB).

Under iOS 26 TXM, StikJIT writes one byte to every 16 KiB page of the code arena upfront when preparing it, so the
entire mapped arena is immediately charged to phys_footprint (~960 MiB compressed carryover after closing SSBU in
pid=17595, where SSBU only used 64 MiB of 1,024 MiB).

Previously, EmbeddedJitArenaRequest expanded titleHint < 1 GiB to 1 GiB whenever the process had >= 6 GiB limit so
Hogwarts Legacy with its update could launch after another Switch title without hitting "JIT Cache exhausted".
Per maintainer request (30 Dec 2026), keep 512 MiB as the default TXM arena for SSBU and all other titles, while
preserving 1 GiB strictly for Hogwarts Legacy with its update (EmbeddedJitArenaFor returns 1UL << 30).
If Hogwarts Legacy with its update is launched later in the same process after a 512 MiB title, mappedBytes < titleHint
already returns false and EmbeddedPrepareJit fails cleanly with jitRestartRequired without quarantining the JIT.

Fail closed on drift against the post-adapt_jit_arena_usage_journal prepared digest. Writes UTF-8 with LF newlines.
"""
import hashlib
from pathlib import Path

RUNTIME = 'src/Ryujinx.Library/EmbeddedRuntime.cs'

BASELINE = {
    RUNTIME: '824cb960d071a9d3796cd6f7087739ad719b6148901f897d53a40977ed37308d',
}

ARENA_OLD = '''    // The helper maps the code arena once per process, at the size the first launch asks for. Hogwarts Legacy with its
    // update, launched after another game, filled that game's 512 MiB arena 16 s after its start and the process
    // aborted ("JIT Cache exhausted", IPA 666; also builds 658 and 662 in that order, never with Hogwarts first). The
    // first launch therefore maps the largest arena a title needs wherever the process may use 6 GiB or more (the
    // helper writes every arena page: 512 MiB more footprint there). Once an arena is mapped its size is final: a title
    // that needs more is refused before it starts (false), never left to exhaust the arena in play.
    internal const ulong EmbeddedLargestJitArena = 1UL << 30;
    internal const ulong EmbeddedLargeArenaProcessBytes = 6UL << 30;

    internal static bool EmbeddedJitArenaRequest(ulong titleHint, ulong mappedBytes, ulong processBytes, out ulong request)
    {
        request = titleHint;
        if (mappedBytes != 0) return titleHint <= mappedBytes;
        if (titleHint < EmbeddedLargestJitArena && processBytes >= EmbeddedLargeArenaProcessBytes) request = EmbeddedLargestJitArena;
        return true;
    }'''

ARENA_NEW = '''    // RewindBox (adapt_txm_jit_arena_per_title): keep the default 512 MiB TXM code arena for every title except
    // Hogwarts Legacy with its update (titleHint = 1 GiB from EmbeddedJitArenaFor). Under iOS 26 TXM StikJIT dirties
    // every 16 KiB page upfront, so keeping 512 MiB for SSBU and other titles saves 512 MiB of phys_footprint
    // (~1 s faster cold launch and 512 MiB less post-close compressed TXM carryover). If Hogwarts Legacy with its
    // update starts later in the same process after a 512 MiB title, mappedBytes < titleHint returns false and
    // EmbeddedPrepareJit reports jitRestartRequired cleanly without quarantining the JIT.
    internal const ulong EmbeddedLargestJitArena = 1UL << 30;
    internal const ulong EmbeddedLargeArenaProcessBytes = 6UL << 30;

    internal static bool EmbeddedJitArenaRequest(ulong titleHint, ulong mappedBytes, ulong processBytes, out ulong request)
    {
        _ = processBytes;
        request = titleHint;
        if (mappedBytes != 0) return titleHint <= mappedBytes;
        return true;
    }'''


def _once_lf(path: Path, old: str, new: str) -> None:
    text = path.read_text(encoding='utf-8').replace('\r\n', '\n')
    count = text.count(old)
    if count != 1:
        raise ValueError(f'{path}: expected 1 match for anchor, got {count}: {old[:80]!r}')
    updated = text.replace(old, new, 1)
    with path.open('w', encoding='utf-8', newline='\n') as handle:
        handle.write(updated)


def apply(source):
    for rel, expected in BASELINE.items():
        path = source / rel
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        if actual != expected:
            raise ValueError(f'adapt_txm_jit_arena_per_title: unexpected digest for {rel}: {actual} != {expected}')

    _once_lf(source / RUNTIME, ARENA_OLD, ARENA_NEW)

    return [source / RUNTIME]
