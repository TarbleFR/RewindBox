"""A pipeline layout's command buffer slots share their free descriptor sets instead of each allocating its own.

Measured (iPhone 16 Pro Max, IPA 895, Core 866451b57, Hogwarts Legacy, capture 8df1c7cb segment 4, the engine's own
journal lines, no new counter):

- "Descriptor set trim over 30 s: 30 visits, 30720 cached sets released (4 idle layouts emptied), 48997 cached now, device
  short; descriptor pools since process start: created 17383, expanded 16196, destroyed 9935", after "created 11673 ...
  destroyed 6296" 30 s earlier: the trimmer releases its whole pressure budget at every visit (30 x 1 024), almost
  nothing of it from idle layouts, while the cached sets still grow by 14 504 in the window. About 1 500 sets are
  allocated a second, with about 190 pools created and 121 destroyed a second;
- over the 441 s of play: 56 094 pools created, 52 054 destroyed; MoltenVK: "descriptor pool buffers 4061 (89 MiB, 58340
  added)", an argument buffer of about 22 KiB created and released with each pool;
- "descriptor sets written 107391/31379/89396/6027 (uniform/storage/texture/image ...)" over 89 frames: about 2 630 sets a
  frame, against 48 997 cached (some eighteen frames of them).

What the code shows (PipelineLayoutCacheEntry, CommandBufferPool, Auto).
A layout keeps one list of sets per command buffer slot (16) and per set index; a command buffer takes the sets of its
own slot's list in order and allocates past its end. Which slot records which pass of a frame changes from frame to
frame (CommandBufferPool.Rent takes the first free slot after the last one it freed), so every slot's list grows to the
heaviest pass of the layout while only the slots of the submissions in flight hold their sets. The lists of the other
slots are free sets nobody can take: adapt_descriptor_set_trim releases their tails, and the next heavy pass that lands on
a short list allocates them again (new sets, new pools, new argument buffers, Initialize for each).
A set records the command buffers that hold it (Auto._cbOwnership: the bit of a slot is set when a command buffer of that
slot takes the set, DescriptorSetUpdater's three callers all go through Get(cbs), and cleared when that submission's
fence has signalled and the pool releases its dependants). A set whose record is empty is bound in no recording or
pending command buffer.

Change (PipelineLayoutCacheEntry.cs; every title):
- a slot whose list has no set left first takes one from the end of another slot's list for the same set index of the
  same layout, when no command buffer holds that set (empty ownership record); the set moves to the end of the taker's
  list and is handed out as any reused set (isNew false: it was initialised when it was allocated, for the same
  descriptor set layout, and the caller writes every binding again as it does for a reused set of its own list);
- only when no slot can lend does the layout allocate a new set, as before. The lender is remembered per set index; a
  search that found none is not repeated until the layout changes command buffer or submission;
- a list stays what it was: the sets its slot bound, the held ones first, the free ones after them. Only the last set of
  a list is ever taken, by the thread that records the command buffers (the one that allocates, hands out and trims);
- layouts a helper or effect program shares are left alone (they may record on a background command buffer, as for the
  trimmer), and so is everything when "descriptorSetTrim" is false: that switch then restores the per-slot lists exactly,
  on the same binary.

What stays: the trimmer and its budgets (a slot's tail beyond its own recent use is still released, and an idle layout
still gives everything back), the pools and their sizes, manual sets (texture arrays), push descriptors, the order and
content of every descriptor write and bind, the reference counting that destroys a released set after its last command
buffer.

Checked on the host before this commit (ad hoc, nothing of it committed: Mesa lavapipe and the Khronos validation layer
1.3.275 on Linux, with the PipelineLayoutCacheEntry, DescriptorSetManager, CommandBufferPool and Auto classes built from
this preparation and one dispatch per bound set so that the layer tracks its use; a software device, not an iPhone):
- 600 random frames twice (4 820 and 4 757 submissions, the second with a slowed device, the trimmer visiting every ten
  frames): no set handed out while a recording or an unsignalled submission held it (fences read with vkGetFenceStatus),
  no validation message, every pool destroyed at teardown; the layout shared with a helper never took another slot's set;
- the same 130 frames without and with the change: new sets of the three guest layouts 55 959 and 10 055, cached sets at
  most 59 195 and 14 720, pools created 7 758 and 1 917; the same run time without the layer (9.3 s and 9.6 s for both).
  Which slot records what depends on the device's timing: these counts describe that host, not the phone.

Not measured: no iPhone has run this code. Expected, from the figures above: the cached sets of a layout follow the sets
its submissions in flight hold instead of sixteen times its heaviest pass, and pools are created when that need grows
instead of at every change of slot. Read on a later capture: the trimmer's line (sets released, cached now) and the pool
totals (created, destroyed) over a comparable route, and MoltenVK's "descriptor pool buffers". Graphics fidelity is not
validated on a device.

Rollback: remove this adapter from prepare_embedded.py (the file then keeps its adapt_descriptor_set_trim form), or set
"descriptorSetTrim" to false. Fail closed on drift.
"""
import hashlib

from adapt_session import once

ENTRY = 'src/Ryujinx.Graphics.Vulkan/PipelineLayoutCacheEntry.cs'
# The preparation of Core 3271ce691: the file as adapt_descriptor_set_trim and adapt_descriptor_first_pool leave it.
BASELINE = {
    ENTRY: '7403c41d9d08150221798041be866d38b89f4827adda12c037f368892b2354d1',
}

FIELDS_OLD = '''        private readonly int[] _slotPeak;
        private int _lastUseEpoch;
        private int _cachedSets;
        internal bool SharedWithHelper;
'''
FIELDS_NEW = '''        private readonly int[] _slotPeak;
        private int _lastUseEpoch;
        private int _cachedSets;
        internal bool SharedWithHelper;

        // RewindBox (adapt_descriptor_set_sharing): per set index, the slot whose list last lent a set (-1: none yet), and
        // whether no slot could lend one in the command buffer the layout records into.
        private readonly int[] _lenderSlot;
        private readonly bool[] _noLender;
'''

CONSTRUCTED_OLD = '''            _slotPeak = new int[CommandBufferPool.MaxCommandBuffers * setsCount]; // RewindBox (adapt_descriptor_set_trim)
'''
CONSTRUCTED_NEW = '''            _slotPeak = new int[CommandBufferPool.MaxCommandBuffers * setsCount]; // RewindBox (adapt_descriptor_set_trim)
            _lenderSlot = new int[setsCount]; // RewindBox (adapt_descriptor_set_sharing)
            Array.Fill(_lenderSlot, -1);
            _noLender = new bool[setsCount];
'''

ENTERED_OLD = '''                _dsLastSubmissionCount = submissionCount;
                Array.Clear(_dsCacheCursor);
'''
ENTERED_NEW = '''                _dsLastSubmissionCount = submissionCount;
                Array.Clear(_dsCacheCursor);
                Array.Clear(_noLender); // RewindBox (adapt_descriptor_set_sharing): other submissions may have completed
'''

# The method comes first: its anchor is the end of GetNewDescriptorSetCollection as the trim adapter leaves it.
BORROW_OLD = '''            isNew = false;
            return list[index];
        }
'''
BORROW_NEW = '''            isNew = false;
            return list[index];
        }

        /// <summary>
        /// RewindBox (adapt_descriptor_set_sharing): moves to the end of <paramref name="list"/> a set of this layout and
        /// set index that no command buffer holds, taken from the end of another slot's list. A list is the sets its slot
        /// bound, in order: the ones a recording or pending command buffer holds first, the free ones after them, so the
        /// last one tells whether the list can lend. Called by the thread that records the command buffers.
        /// </summary>
        private bool TryBorrowDescriptorSet(int setIndex, List<Auto<DescriptorSetCollection>> list)
        {
            if (SharedWithHelper || !DescriptorSetTrimPolicy.Enabled || _noLender[setIndex])
            {
                return false;
            }

            int slot = _lenderSlot[setIndex];
            List<Auto<DescriptorSetCollection>> lender = slot >= 0 ? _dsCache[slot][setIndex] : null;

            if (lender == null || ReferenceEquals(lender, list) || lender.Count == 0 ||
                lender[^1].HasRentedCommandBufferDependency(_gd.CommandBufferPool))
            {
                // The slot that lent last has nothing free any more: the longest list whose last set is free.
                lender = null;
                int most = 0;

                for (int cb = 0; cb < _dsCache.Length; cb++)
                {
                    List<Auto<DescriptorSetCollection>> candidate = _dsCache[cb][setIndex];

                    if (candidate.Count > most && !ReferenceEquals(candidate, list) &&
                        !candidate[^1].HasRentedCommandBufferDependency(_gd.CommandBufferPool))
                    {
                        lender = candidate;
                        most = candidate.Count;
                        slot = cb;
                    }
                }

                if (lender == null)
                {
                    _noLender[setIndex] = true;
                    return false;
                }

                _lenderSlot[setIndex] = slot;
            }

            int last = lender.Count - 1;
            list.Add(lender[last]);
            lender.RemoveAt(last);

            return true;
        }
'''

TAKEN_OLD = '''            if (index == list.Count)
            {
                Auto<DescriptorSetCollection> dsc = _descriptorSetManager.AllocateDescriptorSet(
'''
TAKEN_NEW = '''            if (index == list.Count)
            {
                // RewindBox (adapt_descriptor_set_sharing): a set of this layout no command buffer holds, from another
                // slot's list, before a new one. It was initialised when it was allocated: a reused set.
                if (TryBorrowDescriptorSet(setIndex, list))
                {
                    isNew = false;
                    return list[index];
                }

                Auto<DescriptorSetCollection> dsc = _descriptorSetManager.AllocateDescriptorSet(
'''

EDITS = {
    ENTRY: ((FIELDS_OLD, FIELDS_NEW), (CONSTRUCTED_OLD, CONSTRUCTED_NEW), (ENTERED_OLD, ENTERED_NEW),
            (BORROW_OLD, BORROW_NEW), (TAKEN_OLD, TAKEN_NEW)),
}


def apply(source):
    paths = {name: source / name for name in BASELINE}
    digests = list(BASELINE.items())  # empty when the adapter control reverses this adapter
    for name, expected in digests:
        assert hashlib.sha256(paths[name].read_bytes()).hexdigest() == expected, name
    for name, pairs in EDITS.items():
        for old, new in pairs:
            once(paths[name], old, new)
    return list(paths.values())
