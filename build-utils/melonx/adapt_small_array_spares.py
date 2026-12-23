"""Pooled arrays under 85,000 bytes returned while their length is pooled are kept as small spares (every title).

Measured (IPA 895 capture 8df1c7cb, Hogwarts Legacy, core 866451b57; the engine's performance lines already received,
no new counter): from the eleventh window on (57 windows, 390 s of play) the process allocates 11.76 MiB/s of managed
memory; on the GPU thread, texture synchronisation (texSync: 457,945 calls) allocates 409 MiB of it (1.05 MiB/s,
0.91 KiB per call) and the texture array updates that contain most of those synchronisations (arrayDelta: 28,044
calls) 577 MiB (1.48 MiB/s, 21 KiB per call). Background gen2 collections follow every 10 to 20 s.

What the code shows (Texture.cs, TextureGroup.cs, PhysicalMemory.cs, LayoutConverter.cs, ThreadedTexture.cs, Vulkan
TextureView.cs, MemoryOwner.cs): a synchronisation borrows contiguous guest data or reads it into a rented array that it
returns at once, converts it into a second rented array (ConvertToHostCompatibleFormat) and hands that one to SetData;
the render thread returns it after the upload. Besides two small owner objects per conversion (and, for a format the
host decodes on the CPU, a copy kept per texture), the arrays it allocates are the pool's misses. The pool (MeloNX's
MemoryOwner) keeps one array per length; arrays of 85,000 bytes or more
returned while their length is pooled wait as spares (adapt_streaming_memory), smaller ones are dropped. A burst of
same-length conversions (the mips of textures of one size, an array's elements synchronised in one update) holds
several arrays of that length at once between the GPU thread and the render thread: each one after the first missed
the pool and was allocated anew, and on its return each one after the first was dropped.

Change (MemoryOwner.cs; every user of MemoryOwner, every title): an array from 1 KiB to under 85,000 bytes returned
while its length is pooled waits as a small spare (at most 8 of a length, 8 MiB in all, the oldest first) and leaves 3 s
after its return, as a small primary does; a rent of that length takes a spare in place of the primary, as for large
arrays; a small spare that replaces an idle primary keeps the small primary's 3 s. Large arrays, their spares, their
budgets (64 and 96 MiB) and their 30 s are unchanged, as are the lengths allocated, the search, the clearing of
RentCleared and every caller.

Not measured: no iPhone has run this code; the capture does not say how many of those misses are small arrays of one
length in flight together. Retention is bounded: 8 MiB of small spares at most, none kept more than 3 s idle.

Fail closed: the file must be the one the previous preparation leaves. Rollback: drop this adapter from
prepare_embedded.py and ORDER.
"""
import hashlib

from adapt_session import once

POOL = 'src/Ryujinx.Common/Memory/MemoryOwner.cs'
# The preparation of Core def57cb34: the file as the previous adapters leave it.
BASELINE = {
    POOL: '0f71b36de4ea452c52899c39bcc07516a0d2a491443ee57162118f99886fcdf4',
}

STATE_OLD = '''            private static Timer? _spareTimer;
            private static Timer? _arrayTimer;
'''
STATE_NEW = '''            private static Timer? _spareTimer;
            private static Timer? _arrayTimer;
            // RewindBox (adapt_small_array_spares): arrays from 1 KiB to under 85,000 bytes returned while their length is
            // pooled wait as small spares (at most 8 of a length, 8 MiB in all, the oldest first), released 3 s after their
            // return as a small primary is, instead of being dropped: the GPU thread rents a texture conversion's array and
            // the render thread returns it after the upload, so a burst of same-length conversions holds several at once.
            private const long MinSmallSpareBytes = 1024;
            private const long MaxSmallSpareBytes = 8L * 1024 * 1024;
            private const int MaxSmallSparesPerLength = 8;
            private static readonly LinkedList<Holder> _smallSpares = new();
            private static long _smallSpareBytes;
            private static Timer? _smallSpareTimer;
'''

KEEP_OLD = '''            private static void KeepSpareLocked(Holder holder)
            {
                long bytes = Bytes(holder.Array!);

                if (bytes < MinSpareBytes || bytes > MaxSpareBytes)
                {
                    return;
                }
'''
KEEP_NEW = '''            private static void KeepSpareLocked(Holder holder)
            {
                long bytes = Bytes(holder.Array!);

                if (bytes < MinSpareBytes)
                {
                    KeepSmallSpareLocked(holder, bytes); // RewindBox (adapt_small_array_spares)
                    return;
                }

                if (bytes > MaxSpareBytes)
                {
                    return;
                }
'''

REMOVE_OLD = '''            private static void RemoveSpareLocked(Holder holder)
            {
                LinkedList<Holder> sameLength = holder.SameLength!.List!;

                _spares.Remove(holder.Spare!);
                sameLength.Remove(holder.SameLength);
                _spareBytes -= Bytes(holder.Array!);
'''
REMOVE_NEW = '''            // RewindBox (adapt_small_array_spares): a small spare of a length the pool holds; past 8 MiB the oldest small
            // spares leave first.
            private static void KeepSmallSpareLocked(Holder holder, long bytes)
            {
                if (bytes < MinSmallSpareBytes ||
                    (_sparesByLength.TryGetValue(holder.Array!.Length, out LinkedList<Holder>? kept) && kept.Count >= MaxSmallSparesPerLength))
                {
                    return;
                }

                while (_smallSpareBytes + bytes > MaxSmallSpareBytes)
                {
                    RemoveSpareLocked(_smallSpares.First!.Value);
                }

                holder.Returned = Environment.TickCount64;
                holder.Spare ??= new LinkedListNode<Holder>(holder);
                _smallSpares.AddLast(holder.Spare);

                if (!_sparesByLength.TryGetValue(holder.Array!.Length, out LinkedList<Holder>? sameLength))
                {
                    sameLength = _spareLists.TryPop(out LinkedList<Holder>? reusable) ? reusable : new();
                    _sparesByLength[holder.Array!.Length] = sameLength;
                }

                holder.SameLength ??= new LinkedListNode<Holder>(holder);
                sameLength.AddLast(holder.SameLength);
                _smallSpareBytes += bytes;

                if (_smallSpares.Count == 1)
                {
                    (_smallSpareTimer ??= new Timer(ReleaseIdleSmallSpares)).Change(SmallIdleMilliseconds, Timeout.Infinite);
                }
            }

            private static void RemoveSpareLocked(Holder holder)
            {
                LinkedList<Holder> sameLength = holder.SameLength!.List!;

                // RewindBox (adapt_small_array_spares): the spare leaves its own age list; small spares count apart.
                holder.Spare!.List!.Remove(holder.Spare);
                sameLength.Remove(holder.SameLength);

                if (Bytes(holder.Array!) < MinSpareBytes)
                {
                    _smallSpareBytes -= Bytes(holder.Array!);
                }
                else
                {
                    _spareBytes -= Bytes(holder.Array!);
                }
'''

IDLE_OLD = '''                            remaining = newest.Returned + SpareIdleMilliseconds - now;
'''
IDLE_NEW = '''                            // RewindBox (adapt_small_array_spares): a small spare keeps a small primary's 3 s.
                            remaining = newest.Returned + IdleMilliseconds(newest.Array!) - now;
'''

RELEASE_OLD = '''                    if (_spares.First is { } next)
                    {
                        _spareTimer!.Change(Math.Max(1, next.Value.Returned + SpareIdleMilliseconds - now), Timeout.Infinite);
                    }
                }
            }
'''
RELEASE_NEW = '''                    if (_spares.First is { } next)
                    {
                        _spareTimer!.Change(Math.Max(1, next.Value.Returned + SpareIdleMilliseconds - now), Timeout.Infinite);
                    }
                }
            }

            // RewindBox (adapt_small_array_spares): small spares leave 3 s after their return.
            private static void ReleaseIdleSmallSpares(object? state)
            {
                lock (_lock)
                {
                    long now = Environment.TickCount64;

                    while (_smallSpares.First is { } oldest && now - oldest.Value.Returned >= SmallIdleMilliseconds)
                    {
                        RemoveSpareLocked(oldest.Value);
                    }

                    if (_smallSpares.First is { } next)
                    {
                        _smallSpareTimer!.Change(Math.Max(1, next.Value.Returned + SmallIdleMilliseconds - now), Timeout.Infinite);
                    }
                }
            }
'''

PAIRS = (
    (STATE_OLD, STATE_NEW),
    (KEEP_OLD, KEEP_NEW),
    (REMOVE_OLD, REMOVE_NEW),
    (IDLE_OLD, IDLE_NEW),
    (RELEASE_OLD, RELEASE_NEW),
)


def apply(source):
    digests = list(BASELINE.items())  # empty when the adapter control reverses this adapter
    for name, expected in digests:
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name
    for old, new in PAIRS:
        once(source / POOL, old, new)
    return [source / POOL]
