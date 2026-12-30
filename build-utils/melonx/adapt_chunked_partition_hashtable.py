"""Store PartitionHashTable entries in 24 KiB SOH chunks instead of one growing flat array (no LOH bloat).

On large shader caches such as Super Smash Bros. Ultimate (15,966 programs, 31,867 stage codes, 13,153 distinct),
growing a single flat Entry[] array (24 bytes/entry) crosses the 85 KB .NET LOH threshold at 4,096 entries and
allocates/copies uncompacted LOH blocks on growth and TrimExcess.

Switching to fixed 1,024-entry chunks (1,024 * 24 B = 24 KiB SOH) keeps every entry array compactable on the small
object heap, removes resize copies during cache loading, and keeps Reserve() lightweight (resizing only the outer
chunk pointer array without preallocating unused chunks).

Fail closed on drift against the post-adapt_unified_demote_unmap_inline_spirv_prepo_and_flat_hashtable digest.
Writes UTF-8 with LF newlines.
"""
import hashlib
from pathlib import Path

PARTITION_HASH_TABLE = 'src/Ryujinx.Graphics.Gpu/Shader/HashTable/PartitionHashTable.cs'

BASELINE = {
    PARTITION_HASH_TABLE: '1100e762d80179e7aa28eaf5f009a11cd1c862931da4b76bb4001469d2d931fc',
}

FIELDS_OLD = '''        private int[] _buckets;
        private Entry[] _entries;
        private int _count;

        /// <summary>
        /// Total amount of entries on the hash table.
        /// </summary>
        public int Count => _count;

        /// <summary>
        /// Creates a new instance of the partitioned hash table.
        /// </summary>
        public PartitionHashTable()
        {
            _buckets = [];
            _entries = [];
        }'''

FIELDS_NEW = '''        // RewindBox (adapt_chunked_partition_hashtable): 1024-entry chunks (1024 * 24 B = 24 KiB SOH, well below the
        // 85 KB .NET LOH threshold) eliminate all LOH allocations and resize fragmentation on large shader caches (SSBU).
        private const int ChunkShift = 10;
        private const int ChunkSize = 1 << ChunkShift;
        private const int ChunkMask = ChunkSize - 1;

        private int[] _buckets;
        private Entry[][] _entryChunks;
        private int _count;

        /// <summary>
        /// Total amount of entries on the hash table.
        /// </summary>
        public int Count => _count;

        /// <summary>
        /// Creates a new instance of the partitioned hash table.
        /// </summary>
        public PartitionHashTable()
        {
            _buckets = [];
            _entryChunks = [];
        }'''

ADD_OLD = '''            if (_count == _entries.Length)
            {
                int newCapacity = _entries.Length == 0 ? 4 : _entries.Length * 2;
                Array.Resize(ref _entries, newCapacity);
            }

            int entryIndex = _count;
            _count = nextCount;

            int bucketIndex = (int)(dataHash & (_buckets.Length - 1));
            entry.Next = _buckets[bucketIndex];
            _entries[entryIndex] = entry;
            _buckets[bucketIndex] = entryIndex + 1;'''

ADD_NEW = '''            int entryIndex = _count;
            int chunkIndex = entryIndex >> ChunkShift;
            int slotIndex = entryIndex & ChunkMask;

            if (chunkIndex >= _entryChunks.Length)
            {
                int newChunkArrayLen = _entryChunks.Length == 0 ? 1 : Math.Max(chunkIndex + 1, _entryChunks.Length * 2);
                Array.Resize(ref _entryChunks, newChunkArrayLen);
            }

            Entry[] chunk = _entryChunks[chunkIndex];
            if (chunk == null)
            {
                chunk = chunkIndex == 0 ? new Entry[4] : new Entry[ChunkSize];
                _entryChunks[chunkIndex] = chunk;
            }
            else if (slotIndex == chunk.Length)
            {
                int newChunkLen = Math.Min(ChunkSize, Math.Max(slotIndex + 1, chunk.Length * 2));
                Array.Resize(ref chunk, newChunkLen);
                _entryChunks[chunkIndex] = chunk;
            }

            _count = nextCount;

            int bucketIndex = (int)(dataHash & (_buckets.Length - 1));
            entry.Next = _buckets[bucketIndex];
            chunk[slotIndex] = entry;
            _buckets[bucketIndex] = entryIndex + 1;'''

FILL_OLD = '''        public void FillPartials(PartitionHashTable<T> newTable, int newEntrySize)
        {
            for (int i = 0; i < _count; i++)
            {
                ref Entry entry = ref _entries[i];

                if (!entry.IsPartial)
                {
                    newTable.AddPartial(entry.Data, newEntrySize);
                }
            }
        }'''

FILL_NEW = '''        public void FillPartials(PartitionHashTable<T> newTable, int newEntrySize)
        {
            int remaining = _count;
            for (int c = 0; remaining > 0; c++)
            {
                Entry[] chunk = _entryChunks[c];
                int limit = Math.Min(remaining, ChunkSize);
                for (int i = 0; i < limit; i++)
                {
                    ref Entry entry = ref chunk[i];

                    if (!entry.IsPartial)
                    {
                        newTable.AddPartial(entry.Data, newEntrySize);
                    }
                }
                remaining -= limit;
            }
        }'''

LOOKUP_OLD = '''                ref Entry entry = ref _entries[index - 1];'''

LOOKUP_NEW = '''                int slot = index - 1;
                ref Entry entry = ref _entryChunks[slot >> ChunkShift][slot & ChunkMask];'''

RESERVE_OLD = '''        public void Reserve(int entries)
        {
            if (entries > 0)
            {
                int pow2Count = GetPow2Count(_count + entries);
                if (pow2Count > _buckets.Length)
                {
                    RebuildBuckets(pow2Count);
                }
            }
        }'''

RESERVE_NEW = '''        public void Reserve(int entries)
        {
            if (entries > 0)
            {
                int targetCount = _count + entries;
                int pow2Count = GetPow2Count(targetCount);
                if (pow2Count > _buckets.Length)
                {
                    RebuildBuckets(pow2Count);
                }

                int neededChunks = (targetCount + ChunkMask) >> ChunkShift;
                if (neededChunks > _entryChunks.Length)
                {
                    Array.Resize(ref _entryChunks, neededChunks);
                }
            }
        }'''

TRIM_OLD = '''        public void TrimExcess()
        {
            if (_count == 0)
            {
                _buckets = [];
                _entries = [];
            }
            else
            {
                int targetBuckets = GetPow2Count(_count);
                if (targetBuckets != _buckets.Length)
                {
                    RebuildBuckets(targetBuckets);
                }

                if (_entries.Length > 8 && _entries.Length - _count > (_count >> 2))
                {
                    Array.Resize(ref _entries, _count);
                }
            }
        }'''

TRIM_NEW = '''        public void TrimExcess()
        {
            if (_count == 0)
            {
                _buckets = [];
                _entryChunks = [];
            }
            else
            {
                int targetBuckets = GetPow2Count(_count);
                if (targetBuckets != _buckets.Length)
                {
                    RebuildBuckets(targetBuckets);
                }

                int usedChunks = (_count + ChunkMask) >> ChunkShift;
                if (_entryChunks.Length > usedChunks)
                {
                    Array.Resize(ref _entryChunks, usedChunks);
                }

                int lastIdx = usedChunks - 1;
                Entry[] lastChunk = _entryChunks[lastIdx];
                int lastUsed = ((_count - 1) & ChunkMask) + 1;
                if (lastChunk != null && lastChunk.Length > 8 && lastChunk.Length - lastUsed > (lastUsed >> 2))
                {
                    Array.Resize(ref lastChunk, lastUsed);
                    _entryChunks[lastIdx] = lastChunk;
                }
            }
        }'''

REBUILD_OLD = '''            for (int i = 0; i < _count; i++)
            {
                ref Entry entry = ref _entries[i];
                int bucketIndex = (int)(entry.Hash & mask);
                entry.Next = newBuckets[bucketIndex];
                newBuckets[bucketIndex] = i + 1;
            }'''

REBUILD_NEW = '''            int remaining = _count;
            int baseIndex = 0;
            for (int c = 0; remaining > 0; c++)
            {
                Entry[] chunk = _entryChunks[c];
                int limit = Math.Min(remaining, ChunkSize);
                for (int i = 0; i < limit; i++)
                {
                    ref Entry entry = ref chunk[i];
                    int bucketIndex = (int)(entry.Hash & mask);
                    entry.Next = newBuckets[bucketIndex];
                    newBuckets[bucketIndex] = baseIndex + i + 1;
                }
                baseIndex += limit;
                remaining -= limit;
            }'''


def _once_lf(path: Path, old: str, new: str) -> None:
    text = path.read_text(encoding='utf-8').replace('\r\n', '\n')
    count = text.count(old)
    if count != 1:
        raise ValueError(f'{path}: expected 1 match for anchor, got {count}: {old[:80]!r}')
    updated = text.replace(old, new, 1)
    with path.open('w', encoding='utf-8', newline='\n') as handle:
        handle.write(updated)


def _exact_n_lf(path: Path, old: str, new: str, expected_count: int) -> None:
    text = path.read_text(encoding='utf-8').replace('\r\n', '\n')
    count = text.count(old)
    if count != expected_count:
        raise ValueError(f'{path}: expected {expected_count} matches for anchor, got {count}: {old[:80]!r}')
    updated = text.replace(old, new)
    with path.open('w', encoding='utf-8', newline='\n') as handle:
        handle.write(updated)


def apply(source):
    for rel, expected in BASELINE.items():
        path = source / rel
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        if actual != expected:
            raise ValueError(f'adapt_chunked_partition_hashtable: unexpected digest for {rel}: {actual} != {expected}')

    target = source / PARTITION_HASH_TABLE
    _once_lf(target, FIELDS_OLD, FIELDS_NEW)
    _once_lf(target, ADD_OLD, ADD_NEW)
    _once_lf(target, FILL_OLD, FILL_NEW)
    _exact_n_lf(target, LOOKUP_OLD, LOOKUP_NEW, 3)
    _once_lf(target, RESERVE_OLD, RESERVE_NEW)
    _once_lf(target, TRIM_OLD, TRIM_NEW)
    _once_lf(target, REBUILD_OLD, REBUILD_NEW)

    return [target]
