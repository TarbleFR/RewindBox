"""Replace full-tree PrivateSpan snapshots with valid-only bounds snapshots in AddressSpacePartition.

Evidence (IPA 976 / Core be411a5ee0aa, Hogwarts Legacy 0100F7E00C70E000, Segment 77 physical iPhone 16 Pro):
- [MeloNX:hot] #1/#2 on GPU.MainThread show AddressSpacePartition.FindSpan (5 SELF #2),
  AddressSpacePartition.HasPrivateAllocation (4 #1, 3 #2), and AddressSpacePartitioned.FindPartition
  (3 #1, 2 #2) totaling 10.3% of GPU.MainThread CPU (~2.5 ms/frame).
- Most partitions have 0 or very few valid private allocations separated by large invalid holes.
  Publishing only valid spans with [MinValidVa, MaxValidEndVa) bounds turns empty/out-of-bounds checks
  into O(1) fast-rejects without binary searching invalid holes, and shrinks the binary search array
  to valid allocations only.

Fail closed on drift against the post-adapt_cold_bindless_array_and_pool_release prepared digest.
Writes UTF-8 with explicit LF newlines.
"""
import hashlib
from pathlib import Path

ASP = 'src/Ryujinx.Cpu/Jit/HostTracked/AddressSpacePartition.cs'

BASELINE = {
    ASP: 'd8a772c3bd1762a60ef7a534433dce07a57fd9db41aaa78493c23a76c2fcfccb',
}

FIELD_OLD = '''        private PrivateSpan[] _privateSpans;

        // RewindBox (adapt_private_span_lazy): in the constructor, or under the read lock by the first lookup after an
        // Update (FindPrivateMappingLocked): no Update runs meanwhile, and an Update withdraws the array before it changes
        // the tree. The elements are written before the compare-and-swap that publishes the array (a full fence), so a
        // reader's acquire load sees all of them; of readers building at the same time (the same array), the first
        // publishes. Nothing is published when the copy did not cover the whole tree.
        private void PublishPrivateSpans()
        {
            PrivateSpan[] spans = new PrivateSpan[_privateTree.Count];
            PrivateMapping map = _privateTree.GetNode(Address);
            int count = 0;

            for (; map != null && count < spans.Length; map = map.Successor)
            {
                spans[count++] = new(map.Address, map.Size, map.PrivateAllocation);
            }

            if (map == null && count == spans.Length)
            {
                Interlocked.CompareExchange(ref _privateSpans, spans, null);
            }
        }

        // The index of the span holding va, compared as PrivateMapping.CompareTo(ulong) compares it (the node
        // _privateTree.GetNode(va) returns), or -1 when no span holds it.
        private static int FindSpan(PrivateSpan[] spans, ulong va)
        {
            int left = 0;
            int right = spans.Length - 1;

            while (left <= right)
            {
                int middle = left + ((right - left) >> 1);
                ref readonly PrivateSpan span = ref spans[middle];

                if (va < span.Address)
                {
                    right = middle - 1;
                }
                else if (va <= span.EndAddress - 1UL)
                {
                    return middle;
                }
                else
                {
                    left = middle + 1;
                }
            }

            return -1;
        }'''

FIELD_NEW = '''        // RewindBox (adapt_private_span_valid_bounds): immutable snapshot of valid private allocations only,
        // with [MinValidVa, MaxValidEndVa) bounds for O(1) hole rejection on GPU.MainThread buffer binds.
        private sealed class PrivateSpanSnapshot
        {
            public static readonly PrivateSpanSnapshot Empty = new(Array.Empty<PrivateSpan>(), ulong.MaxValue, 0UL);

            public readonly PrivateSpan[] ValidSpans;
            public readonly ulong MinValidVa;
            public readonly ulong MaxValidEndVa;

            public PrivateSpanSnapshot(PrivateSpan[] validSpans, ulong minValidVa, ulong maxValidEndVa)
            {
                ValidSpans = validSpans;
                MinValidVa = minValidVa;
                MaxValidEndVa = maxValidEndVa;
            }
        }

        private PrivateSpanSnapshot _privateSpans;

        // RewindBox (adapt_private_span_lazy / adapt_private_span_valid_bounds): in the constructor, or under the
        // read lock by the first lookup after an Update (FindPrivateMappingLocked): no Update runs meanwhile, and an
        // Update withdraws the snapshot before it changes the tree. The elements are written before the CAS publish.
        private void PublishPrivateSpans()
        {
            int expected = _privateTree.Count;
            PrivateMapping map = _privateTree.GetNode(Address);
            int totalCount = 0;
            int validCount = 0;

            for (; map != null && totalCount < expected; map = map.Successor)
            {
                totalCount++;

                if (map.PrivateAllocation.IsValid)
                {
                    validCount++;
                }
            }

            if (map != null || totalCount != expected)
            {
                return;
            }

            if (validCount == 0)
            {
                Interlocked.CompareExchange(ref _privateSpans, PrivateSpanSnapshot.Empty, null);

                return;
            }

            PrivateSpan[] validSpans = new PrivateSpan[validCount];
            map = _privateTree.GetNode(Address);
            int filled = 0;

            for (; map != null && filled < validCount; map = map.Successor)
            {
                if (map.PrivateAllocation.IsValid)
                {
                    validSpans[filled++] = new(map.Address, map.Size, map.PrivateAllocation);
                }
            }

            if (filled == validCount)
            {
                PrivateSpanSnapshot snapshot = new(validSpans, validSpans[0].Address, validSpans[validCount - 1].EndAddress);
                Interlocked.CompareExchange(ref _privateSpans, snapshot, null);
            }
        }

        // Smallest index i such that validSpans[i].EndAddress > va, or validSpans.Length if none.
        private static int FindFirstValidSpanEndingAfter(PrivateSpan[] validSpans, ulong va)
        {
            int left = 0;
            int right = validSpans.Length;

            while (left < right)
            {
                int middle = left + ((right - left) >> 1);

                if (validSpans[middle].EndAddress <= va)
                {
                    left = middle + 1;
                }
                else
                {
                    right = middle;
                }
            }

            return left;
        }'''

GET_OLD = '''            // RewindBox (adapt_private_span_snapshot): the published spans without the lock; the locked walk below runs
            // while an Update changes the tree, or for an address outside the partition.
            PrivateSpan[] spans = Volatile.Read(ref _privateSpans);
            int index = spans == null ? -1 : FindSpan(spans, va);

            if (index >= 0)
            {
                ref readonly PrivateSpan span = ref spans[index];

                if (span.Allocation.IsValid)
                {
                    return new(span.Allocation.Memory, span.Allocation.Offset + (va - span.Address), span.Size - (va - span.Address));
                }

                return PrivateRange.Empty;
            }'''

GET_NEW = '''            // RewindBox (adapt_private_span_valid_bounds): O(1) bounds reject against valid-only snapshot.
            PrivateSpanSnapshot snap = Volatile.Read(ref _privateSpans);

            if (snap != null && va >= Address && va < EndAddress)
            {
                PrivateSpan[] validSpans = snap.ValidSpans;

                if (validSpans.Length == 0 || va < snap.MinValidVa || va >= snap.MaxValidEndVa)
                {
                    return PrivateRange.Empty;
                }

                int index = FindFirstValidSpanEndingAfter(validSpans, va);

                if (index < validSpans.Length)
                {
                    ref readonly PrivateSpan span = ref validSpans[index];

                    if (va >= span.Address)
                    {
                        return new(span.Allocation.Memory, span.Allocation.Offset + (va - span.Address), span.Size - (va - span.Address));
                    }
                }

                return PrivateRange.Empty;
            }'''

GET_FIRST_OLD = '''            // RewindBox (adapt_private_span_snapshot): the published spans without the lock; the locked walk below runs
            // while an Update changes the tree, or for an address outside the partition.
            PrivateSpan[] spans = Volatile.Read(ref _privateSpans);
            int index = spans == null ? -1 : FindSpan(spans, va);

            if (index >= 0)
            {
                ref readonly PrivateSpan span = ref spans[index];

                nextVa = span.EndAddress;

                if (span.Allocation.IsValid)
                {
                    ulong spanOffset = va - span.Address;

                    return new(
                        span.Allocation.Memory,
                        span.Allocation.Offset + spanOffset,
                        Math.Min(span.Allocation.Size - spanOffset, size));
                }

                return PrivateRange.Empty;
            }'''

GET_FIRST_NEW = '''            // RewindBox (adapt_private_span_valid_bounds): O(1) bounds reject against valid-only snapshot.
            PrivateSpanSnapshot snap = Volatile.Read(ref _privateSpans);

            if (snap != null && va >= Address && va < EndAddress)
            {
                PrivateSpan[] validSpans = snap.ValidSpans;

                if (validSpans.Length == 0 || va >= snap.MaxValidEndVa)
                {
                    nextVa = EndAddress;

                    return PrivateRange.Empty;
                }

                if (va < snap.MinValidVa)
                {
                    nextVa = snap.MinValidVa;

                    return PrivateRange.Empty;
                }

                int index = FindFirstValidSpanEndingAfter(validSpans, va);
                ref readonly PrivateSpan span = ref validSpans[index];

                if (va < span.Address)
                {
                    nextVa = span.Address;

                    return PrivateRange.Empty;
                }

                nextVa = span.EndAddress;
                ulong spanOffset = va - span.Address;

                return new(
                    span.Allocation.Memory,
                    span.Allocation.Offset + spanOffset,
                    Math.Min(span.Allocation.Size - spanOffset, size));
            }'''

HAS_OLD = '''            // RewindBox (adapt_private_span_snapshot): the published spans without the lock, from the span holding va
            // along the following ones as the locked walk below follows Successor; that walk runs while an Update
            // changes the tree, or for an address outside the partition.
            PrivateSpan[] spans = Volatile.Read(ref _privateSpans);
            int index = spans == null ? -1 : FindSpan(spans, va);

            if (index >= 0)
            {
                for (; index < spans.Length && spans[index].Address < endVa; index++)
                {
                    ref readonly PrivateSpan span = ref spans[index];

                    if (span.Allocation.IsValid)
                    {
                        if (span.Address <= startVa && span.EndAddress >= startVa + startSize)
                        {
                            ulong spanOffset = startVa - span.Address;

                            range = new(
                                span.Allocation.Memory,
                                span.Allocation.Offset + spanOffset,
                                Math.Min(span.Allocation.Size - spanOffset, startSize));
                        }

                        return true;
                    }
                }

                return false;
            }'''

HAS_NEW = '''            // RewindBox (adapt_private_span_valid_bounds): O(1) bounds reject against valid-only snapshot.
            PrivateSpanSnapshot snap = Volatile.Read(ref _privateSpans);

            if (snap != null && va >= Address && va < EndAddress && endVa >= va)
            {
                PrivateSpan[] validSpans = snap.ValidSpans;

                if (validSpans.Length == 0 || endVa <= snap.MinValidVa || va >= snap.MaxValidEndVa)
                {
                    return false;
                }

                int index = FindFirstValidSpanEndingAfter(validSpans, va);

                if (index < validSpans.Length && validSpans[index].Address < endVa)
                {
                    ref readonly PrivateSpan span = ref validSpans[index];

                    if (span.Address <= startVa && span.EndAddress >= startVa + startSize)
                    {
                        ulong spanOffset = startVa - span.Address;

                        range = new(
                            span.Allocation.Memory,
                            span.Allocation.Offset + spanOffset,
                            Math.Min(span.Allocation.Size - spanOffset, startSize));
                    }

                    return true;
                }

                return false;
            }'''


def _replace_once(text: str, old: str, new: str, label: str) -> str:
    count = text.count(old)
    if count != 1:
        raise ValueError(f'Expected 1 occurrence of {label}, found {count}')
    return text.replace(old, new, 1)


def apply(source: Path) -> list[Path]:
    path = source / ASP
    if not path.is_file():
        raise FileNotFoundError(f'Missing {ASP}')
    raw = path.read_bytes()
    digest = hashlib.sha256(raw).hexdigest()
    if digest != BASELINE[ASP]:
        raise ValueError(f'Unexpected digest for {ASP}: {digest} != {BASELINE[ASP]}')
    text = raw.decode('utf-8')
    if '\r\n' in text:
        raise ValueError(f'Expected LF line endings in {ASP}')
    text = _replace_once(text, FIELD_OLD, FIELD_NEW, 'PrivateSpanSnapshot/PublishPrivateSpans/FindFirstValidSpanEndingAfter')
    text = _replace_once(text, GET_OLD, GET_NEW, 'GetPrivateAllocation')
    text = _replace_once(text, GET_FIRST_OLD, GET_FIRST_NEW, 'GetFirstPrivateAllocation')
    text = _replace_once(text, HAS_OLD, HAS_NEW, 'HasPrivateAllocation')
    path.write_bytes(text.encode('utf-8'))
    return [path]
