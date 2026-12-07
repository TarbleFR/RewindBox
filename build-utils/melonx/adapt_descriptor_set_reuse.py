"""A set the template path would write with the bytes its program wrote last at that index is bound again (every title).

What the code shows (DescriptorSetUpdater.cs, ShaderCollection.cs, PipelineLayoutCacheEntry.cs,
DescriptorSetCollection.cs, Auto.cs; MoltenVK 1.4.2 MVKDescriptorSet.mm; the IPA 895 capture, segment 4; no new
counter): every dirty set of the template path takes a new set from its layout's list for the command buffer recording
(GetNewDescriptorSetCollection), writes every binding of the program's template into it (vkUpdateDescriptorSetWithTemplate,
which MoltenVK turns into one argument-buffer write per descriptor) and binds it. A set is dirty after a program change
to another layout (all of them), a binding change, a command buffer change or a rebind, whatever bytes the template then
holds; nothing compared them with a set the command buffer already holds. In the capture, the 5,058-ms window ending at
00:01:36 of play writes 157,337/44,277/134,201/6,811 sets (uniform/storage/texture/image) holding 8,187,688 descriptors
for 175,895 draw preparations and 27,218 program changes, and the descriptor stage of draw preparation takes 1,143 ms of
that window on the render thread (820 to 1,402 ms in the windows around it).

Change (DescriptorSetUpdater.cs, ShaderCollection.cs, PipelineLayoutCacheEntry.cs; Vulkan backend, every title):
- the template path gathers the set's bytes first, in the updater's own buffer, every binding resolved exactly as
  delivered (the same Get calls, mirrors and dummies), then compares them with the bytes the same program wrote last at
  that set index; equal, and its layout's set cursors have not restarted since, that set is bound again: no set taken,
  nothing written, and the existing counters of sets and descriptors written, which count writes, leave it out;
- otherwise a set is taken from the cursor (Initialize for a new one) and written from those bytes (the call
  DescriptorSetTemplateUpdater.Commit makes), and the program records the set, a copy of the bytes (allocated once per
  program and set index) and the layout's generation, which advances whenever the cursors restart (another command
  buffer, or the same one submitted again);
- why a recorded set holds those bytes: within one generation a set handed out is written once, by whoever took it, and
  not handed out again until the cursors restart (borrowing lends only a list's last set, when no command buffer holds
  it, and never from the list in use; the trim keeps the cursors' sets of the slot still recording); the set bound again
  is taken with Get(cbs), as a set taken from the cursor is, so the command buffer recording holds it, even when a flush
  in the middle of an update left the cursors on the command buffer it submitted (independent review); binding a set
  again in the command buffer that holds it is valid Vulkan;
- helper and effect programs, and layouts a helper shares (they may record on a background command buffer), keep the
  delivered path, as do templates over 16 KiB, push descriptors, the path without templates and the separate array sets.
Layouts, templates, the order of bindings, the dirty rules and the bind call are unchanged.

Not measured: no iPhone has run this code, and the capture does not say how many set writes repeat bytes the command
buffer already holds; the counters of sets and descriptors written will show it. Graphics fidelity is not validated on a
device: a set bound again holds the bytes the set it replaces would have been written with.

Fail closed: each file must be the one the previous preparation leaves. Rollback: drop this adapter from
prepare_embedded.py and ORDER.
"""
import hashlib

from adapt_session import once

UPDATER = 'src/Ryujinx.Graphics.Vulkan/DescriptorSetUpdater.cs'
PROGRAM = 'src/Ryujinx.Graphics.Vulkan/ShaderCollection.cs'
LAYOUT = 'src/Ryujinx.Graphics.Vulkan/PipelineLayoutCacheEntry.cs'
# The preparation of Core 7593baeb0: the files as the previous adapters leave them.
BASELINE = {
    UPDATER: '3338665d88da6ad8bd16546d1cbd36a05d483da4542cdc1432d1e56f70c04034',
    PROGRAM: '5033d2ea7a6b8c17198dbe43af892439275d7660a820e07fc3fd856b0c17acb1',
    LAYOUT: '451cb2189249677d8d6233ad9cbc247c27ec0c6097e0dfe50766a26fb3fbfc02',
}

GENERATION_OLD = '''        private int _dsLastCbIndex;
        private int _dsLastSubmissionCount;
'''
GENERATION_NEW = '''        private int _dsLastCbIndex;
        private int _dsLastSubmissionCount;

        /// <summary>
        /// RewindBox (adapt_descriptor_set_reuse): advances whenever the set cursors restart (another command buffer, or the
        /// same one submitted again). A set handed out since the last advance is written once, then held, unwritten again,
        /// by the command buffer recording (the trim keeps the cursors' sets of the slot still recording).
        /// </summary>
        internal long DescriptorSetGeneration = 1;
'''

RESTART_OLD = '''                FoldSlotPeaks(); // RewindBox (adapt_descriptor_set_trim)
                _dsLastCbIndex = commandBufferIndex;
                _dsLastSubmissionCount = submissionCount;
                Array.Clear(_dsCacheCursor);
'''
RESTART_NEW = '''                FoldSlotPeaks(); // RewindBox (adapt_descriptor_set_trim)
                _dsLastCbIndex = commandBufferIndex;
                _dsLastSubmissionCount = submissionCount;
                Array.Clear(_dsCacheCursor);
                DescriptorSetGeneration++; // RewindBox (adapt_descriptor_set_reuse)
'''

WRITTEN_OLD = '''        public DescriptorSetTemplate[] Templates { get; }
'''
WRITTEN_NEW = '''        public DescriptorSetTemplate[] Templates { get; }

        // RewindBox (adapt_descriptor_set_reuse): per set index written through its template, the set this program wrote
        // last, the bytes written to it and its layout's set generation then (created at the first such write).
        private const int MaxWrittenDescriptorData = 16 * 1024;
        private Auto<DescriptorSetCollection>[] _writtenSets;
        private byte[][] _writtenData;
        private long[] _writtenGenerations;
'''

FIND_OLD = '''        public Auto<DescriptorSetCollection> GetNewDescriptorSetCollection(int setIndex, out bool isNew)
        {
            return _plce.GetNewDescriptorSetCollection(setIndex, out isNew);
        }
'''
FIND_NEW = '''        public Auto<DescriptorSetCollection> GetNewDescriptorSetCollection(int setIndex, out bool isNew)
        {
            return _plce.GetNewDescriptorSetCollection(setIndex, out isNew);
        }

        /// <summary>
        /// RewindBox (adapt_descriptor_set_reuse): the set this program last wrote at <paramref name="setIndex"/> through
        /// its template, when that write put the same bytes as <paramref name="data"/> and the layout's set cursors have
        /// not restarted since (called after UpdateDescriptorCacheCommandBufferIndex): such a set was written once and not
        /// handed out again, so binding it again equals writing a new one. The caller takes it with Get(cbs), as a set
        /// taken from the cursor. Null otherwise, and for a helper or effect layout (it may record on a background command
        /// buffer).
        /// </summary>
        public Auto<DescriptorSetCollection> FindWrittenDescriptorSet(int setIndex, ReadOnlySpan<byte> data)
        {
            long[] generations = _writtenGenerations;

            if (generations == null || generations[setIndex] != _plce.DescriptorSetGeneration || _plce.SharedWithHelper)
            {
                return null;
            }

            return data.SequenceEqual(_writtenData[setIndex]) ? _writtenSets[setIndex] : null;
        }

        /// <summary>
        /// RewindBox (adapt_descriptor_set_reuse): records the set just taken from the layout's cursor and written through
        /// the template with <paramref name="data"/>, the last one this program wrote at <paramref name="setIndex"/>.
        /// </summary>
        public void NoteWrittenDescriptorSet(int setIndex, Auto<DescriptorSetCollection> set, ReadOnlySpan<byte> data)
        {
            if (HasMinimalLayout || _plce.SharedWithHelper || data.Length > MaxWrittenDescriptorData)
            {
                return;
            }

            if (_writtenGenerations == null)
            {
                _writtenSets = new Auto<DescriptorSetCollection>[Templates.Length];
                _writtenData = new byte[Templates.Length][];
                _writtenGenerations = new long[Templates.Length];
            }

            byte[] written = _writtenData[setIndex];

            if (written == null || written.Length != data.Length)
            {
                _writtenData[setIndex] = written = new byte[data.Length];
            }

            data.CopyTo(written);
            _writtenSets[setIndex] = set;
            _writtenGenerations[setIndex] = _plce.DescriptorSetGeneration;
        }
'''

SCRATCH_OLD = '''        private readonly DescriptorSetTemplateUpdater _templateUpdater;
'''
SCRATCH_NEW = '''        private readonly DescriptorSetTemplateUpdater _templateUpdater;

        // RewindBox (adapt_descriptor_set_reuse): the bytes of a set written through its template, gathered before a set is
        // taken (512-byte steps, as the template updater's own data).
        private byte[] _setData = new byte[512];
'''

GATHER_OLD = '''            if (_updateDescriptorCacheCbIndex)
            {
                _updateDescriptorCacheCbIndex = false;
                program.UpdateDescriptorCacheCommandBufferIndex(cbs.CommandBufferIndex);
            }

            var dsc = program.GetNewDescriptorSetCollection(setIndex, out var isNew).Get(cbs);

            if (!program.HasMinimalLayout)
            {
                if (isNew)
                {
                    Initialize(cbs, setIndex, dsc);
                }
            }

            DescriptorSetTemplate template = program.Templates[setIndex];

            DescriptorSetTemplateWriter tu = _templateUpdater.Begin(template);
            long descriptorsWritten = 0;
'''
GATHER_NEW = '''            if (_updateDescriptorCacheCbIndex)
            {
                _updateDescriptorCacheCbIndex = false;
                program.UpdateDescriptorCacheCommandBufferIndex(cbs.CommandBufferIndex);
            }

            DescriptorSetTemplate template = program.Templates[setIndex];

            // RewindBox (adapt_descriptor_set_reuse): the bytes are gathered first, every binding resolved as before, and a
            // set is taken and written only when they differ from those of the set this program wrote last at this index.
            if (_setData.Length < template.Size)
            {
                _setData = new byte[(template.Size + 511) & ~511];
            }

            Span<byte> setData = _setData.AsSpan(0, template.Size);
            DescriptorSetTemplateWriter tu = new(setData);
            long descriptorsWritten = 0;
'''

BIND_OLD = '''            var sets = dsc.GetSets();
            _templateUpdater.Commit(_gd, _device, sets[0]);

            // RewindBox (adapt_same_program_descriptors): sets written and their descriptors, per window.
            RenderDetail.DescriptorSetWrites[setIndex]++;
            RenderDetail.DescriptorsWritten += descriptorsWritten;

            _gd.Api.CmdBindDescriptorSets(cbs.CommandBuffer, pbp, _program.PipelineLayout, (uint)setIndex, 1, sets, 0, ReadOnlySpan<uint>.Empty);
        }
'''
BIND_NEW = '''            // RewindBox (adapt_descriptor_set_reuse): the set this program wrote last at this index, with the same bytes, since
            // its layout's set cursors last restarted, holds what a new set would: it is bound again, nothing written. Get
            // makes the command buffer recording hold it, as for a set taken from the cursor (only a bit test when it does).
            Auto<DescriptorSetCollection> written = program.FindWrittenDescriptorSet(setIndex, setData);
            DescriptorSet[] sets;

            if (written != null)
            {
                sets = written.Get(cbs).GetSets();
            }
            else
            {
                Auto<DescriptorSetCollection> taken = program.GetNewDescriptorSetCollection(setIndex, out var isNew);
                var dsc = taken.Get(cbs);

                if (!program.HasMinimalLayout)
                {
                    if (isNew)
                    {
                        Initialize(cbs, setIndex, dsc);
                    }
                }

                sets = dsc.GetSets();
                WriteSetData(sets[0], template, setData);
                program.NoteWrittenDescriptorSet(setIndex, taken, setData);

                // RewindBox (adapt_same_program_descriptors): sets written and their descriptors, per window.
                RenderDetail.DescriptorSetWrites[setIndex]++;
                RenderDetail.DescriptorsWritten += descriptorsWritten;
            }

            _gd.Api.CmdBindDescriptorSets(cbs.CommandBuffer, pbp, _program.PipelineLayout, (uint)setIndex, 1, sets, 0, ReadOnlySpan<uint>.Empty);
        }

        // RewindBox (adapt_descriptor_set_reuse): DescriptorSetTemplateUpdater.Commit, from the gathered bytes.
        private unsafe void WriteSetData(DescriptorSet set, DescriptorSetTemplate template, Span<byte> data)
        {
            fixed (byte* pointer = data)
            {
                _gd.Api.UpdateDescriptorSetWithTemplate(_device, set, template.Template, pointer);
            }
        }
'''

PAIRS = (
    (LAYOUT, GENERATION_OLD, GENERATION_NEW),
    (LAYOUT, RESTART_OLD, RESTART_NEW),
    (PROGRAM, WRITTEN_OLD, WRITTEN_NEW),
    (PROGRAM, FIND_OLD, FIND_NEW),
    (UPDATER, SCRATCH_OLD, SCRATCH_NEW),
    (UPDATER, GATHER_OLD, GATHER_NEW),
    (UPDATER, BIND_OLD, BIND_NEW),
)


def apply(source):
    digests = list(BASELINE.items())  # empty when the adapter control reverses this adapter
    for name, expected in digests:
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name
    for name, old, new in PAIRS:
        once(source / name, old, new)
    return [source / UPDATER, source / PROGRAM, source / LAYOUT]
