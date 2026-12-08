"""Direct indexed draws bind only the indices they read (Vulkan backend, every title).

Measured (IPA 895 capture 8df1c7cb, Hogwarts Legacy, core 866451b57; the engine's render detail lines already received,
no new counter): in the steady windows the render thread begins a render pass again on the framebuffer it had just ended
1,900 to 2,900 times per 5 s window after a DrawIndexed command (about 20 to 25 times a frame), against 50 to 400 after
each other command; draw preparation takes 1,271 ms per 5 s window; buffer writes wait on fences 61,190 times.

What the code shows:
- StateUpdater.UpdateIndexBufferState binds the index buffer from its base address over (FirstIndex + IndexCount)
  indices; NVN's compact draw methods carry a first index up to 65,535 (DrawManager: argument & 0xffff), the regular
  ones a full word. IndexBufferState.BindIndexBuffer binds that whole range, and vkCmdDrawIndexed starts at FirstIndex.
- A range of 128 KiB or more is not mirrorable: Auto.Get first uploads every pending write of the whole prefix
  (BufferHolder.ClearMirrors, UploadPendingData, SetData without waiting): when the command buffer already uses that
  range, vkCmdUpdateBuffer or a staging copy, recorded after ending the render pass, inside the DrawIndexed command.
- Below 128 KiB, a pending write anywhere in the prefix makes a mirror copy of the whole prefix.
- Either way the use of every 4 KiB granule of the prefix is recorded for the command buffer (MultiFenceHolder): a later
  CPU write anywhere in it is not direct (pending data, mirrors, Rebind of the descriptors and the index buffer), and
  PipelineBase.Rebind binds the index buffer again for a write anywhere in the prefix.

Change:
- IndexBufferState.cs: a direct indexed draw selects its indices before the pipeline binds; BindIndexBuffer then binds
  [FirstIndex, FirstIndex + IndexCount) when it lies in the range (the whole range otherwise, and for the I8 to I16
  conversion), so the use recorded, the mirror and the pending upload cover those bytes alone; Overlaps compares a write
  with the bytes bound. The selection is kept until another draw selects, so PipelineBase.Rebind binds it again.
- PipelineBase.cs: DrawIndexed selects its indices (a changed selection binds again) and draws from FirstIndex reduced by
  the first index bound; DrawIndexedIndirect and DrawIndexedIndirectCount select the whole range (the GPU reads their
  first index). Topology conversions are unchanged (they already bind the converted draw's indices).

Equivalence: index i of the draw is read at offset + (first + i) * size before, and at (offset + F * size) + (first - F
+ i) * size with F the first index bound: the same bytes of the same buffer, or of a mirror holding exactly them; an
indexed draw reads no index outside [first, first + count). Index values, base vertex and instance are unchanged.

Not measured: no counter attributes a pass end to an index bind, so the share of those resumes this removes is not
known; no gain is claimed. Graphical fidelity is not validated on device.

Fail closed: the files must be the ones the previous preparation leaves (IndexBufferState.cs as upstream ships it).
Rollback: drop this adapter from prepare_embedded.py and ORDER.
"""
import hashlib

from adapt_session import once

STATE = 'src/Ryujinx.Graphics.Vulkan/IndexBufferState.cs'
PIPELINE = 'src/Ryujinx.Graphics.Vulkan/PipelineBase.cs'
# The preparation of Core 5e2289def: the files as the previous adapters leave them (IndexBufferState.cs unchanged).
BASELINE = {
    STATE: '804a97614c0ac1645b25eb03eb6afb2e3755a0a016c1c7839192b797b0fdbfef',
    PIPELINE: 'd776a1d2a71f736636b07b0f6f916fa89e4808341cf959174949d2dcab4bc7c5',
}

STATE_FIELDS_OLD = '''        private readonly BufferHandle _handle;
        private Auto<DisposableBuffer> _buffer;

        public IndexBufferState(BufferHandle handle, int offset, int size, IndexType type)
        {
            _handle = handle;
            _offset = offset;
            _size = size;
            _type = type;
            _buffer = null;
        }

        public IndexBufferState(BufferHandle handle, int offset, int size)
        {
            _handle = handle;
            _offset = offset;
            _size = size;
            _type = IndexType.Uint16;
            _buffer = null;
        }
'''

STATE_FIELDS_NEW = '''        private readonly BufferHandle _handle;
        private Auto<DisposableBuffer> _buffer;

        // RewindBox (adapt_index_draw_range): the indices of a direct indexed draw, selected before it binds: the first one,
        // relative to the range, and the count (0 selects the whole range). _boundFirst and _boundSize describe the last
        // bind (0 and _size for the whole range): the draw's first index is reduced by _boundFirst.
        private int _selectedFirst;
        private int _selectedCount;
        private int _boundFirst;
        private int _boundSize;

        public IndexBufferState(BufferHandle handle, int offset, int size, IndexType type)
        {
            _handle = handle;
            _offset = offset;
            _size = size;
            _type = type;
            _buffer = null;
            _selectedFirst = 0;
            _selectedCount = 0;
            _boundFirst = 0;
            _boundSize = size;
        }

        public IndexBufferState(BufferHandle handle, int offset, int size)
        {
            _handle = handle;
            _offset = offset;
            _size = size;
            _type = IndexType.Uint16;
            _buffer = null;
            _selectedFirst = 0;
            _selectedCount = 0;
            _boundFirst = 0;
            _boundSize = size;
        }
'''

STATE_BIND_OLD = '''            IndexType type = _type;
            bool mirrorable = false;

            if (_type == IndexType.Uint8Ext && !gd.Capabilities.SupportsIndexTypeUint8)
            {
                // Index type is not supported. Convert to I16.
                autoBuffer = gd.BufferManager.GetBufferI8ToI16(cbs, _handle, _offset, _size);

                type = IndexType.Uint16;
                offset = 0;
                size = _size * 2;
            }
            else
            {
                autoBuffer = gd.BufferManager.GetBuffer(cbs.CommandBuffer, _handle, false, out int bufferSize);

                if (_offset >= bufferSize)
                {
                    autoBuffer = null;
                }

                mirrorable = _size < IndexBufferMaxMirrorable;

                offset = _offset;
                size = _size;
            }
'''

STATE_BIND_NEW = '''            IndexType type = _type;
            bool mirrorable = false;

            // RewindBox (adapt_index_draw_range): the whole range, unless the selected indices are bound below.
            _boundFirst = 0;
            _boundSize = _size;

            if (_type == IndexType.Uint8Ext && !gd.Capabilities.SupportsIndexTypeUint8)
            {
                // Index type is not supported. Convert to I16.
                autoBuffer = gd.BufferManager.GetBufferI8ToI16(cbs, _handle, _offset, _size);

                type = IndexType.Uint16;
                offset = 0;
                size = _size * 2;
            }
            else
            {
                autoBuffer = gd.BufferManager.GetBuffer(cbs.CommandBuffer, _handle, false, out int bufferSize);

                if (_offset >= bufferSize)
                {
                    autoBuffer = null;
                }

                offset = _offset;
                size = _size;

                // RewindBox (adapt_index_draw_range): a direct draw's indices alone when they lie in the range; the draw
                // reads the same bytes of the same buffer, and the use recorded, a mirror and a pending upload cover them.
                if (autoBuffer != null && _selectedCount > 0)
                {
                    int indexSize = GetIndexSize();
                    long first = (long)_selectedFirst * indexSize;
                    long length = (long)_selectedCount * indexSize;

                    if (first + length <= _size)
                    {
                        offset = _offset + (int)first;
                        size = (int)length;
                        _boundFirst = _selectedFirst;
                        _boundSize = size;
                    }
                }

                mirrorable = size < IndexBufferMaxMirrorable;
            }
'''

STATE_OVERLAPS_OLD = '''        public readonly bool Overlaps(Auto<DisposableBuffer> buffer, int offset, int size)
        {
            return buffer == _buffer && offset < _offset + _size && offset + size > _offset;
        }
'''

STATE_OVERLAPS_NEW = '''        public readonly bool Overlaps(Auto<DisposableBuffer> buffer, int offset, int size)
        {
            // RewindBox (adapt_index_draw_range): the bytes the last bind bound (the whole range, or a draw's indices).
            int boundOffset = _offset + _boundFirst * GetIndexSize();

            return buffer == _buffer && offset < boundOffset + _boundSize && offset + size > boundOffset;
        }

        /// <summary>
        /// RewindBox (adapt_index_draw_range): selects the indices of a direct indexed draw. True when the selection changed,
        /// so the index buffer must be bound again. A negative first index or an empty count selects the whole range.
        /// </summary>
        public bool SelectDrawRange(int firstIndex, int indexCount)
        {
            if (firstIndex < 0 || indexCount <= 0)
            {
                return SelectWholeRange();
            }

            if (_selectedFirst == firstIndex && _selectedCount == indexCount)
            {
                return false;
            }

            _selectedFirst = firstIndex;
            _selectedCount = indexCount;

            return true;
        }

        /// <summary>
        /// RewindBox (adapt_index_draw_range): selects the whole range, for draws whose first index the GPU reads. True when
        /// the selection changed, so the index buffer must be bound again.
        /// </summary>
        public bool SelectWholeRange()
        {
            if (_selectedCount == 0)
            {
                return false;
            }

            _selectedFirst = 0;
            _selectedCount = 0;

            return true;
        }

        /// <summary>
        /// RewindBox (adapt_index_draw_range): the first index the last bind bound, relative to the range (0 for the whole
        /// range). A direct draw's first index reduced by it reads the same index bytes.
        /// </summary>
        public readonly int BoundFirst => _boundFirst;
'''

PIPELINE_DRAW_OLD = '''            UpdateIndexBufferPattern();

            if (!RecreateGraphicsPipelineIfNeeded())
            {
                return;
            }

            BeginRenderPass();
            DrawCount++; PD.Count(PD.Counter.Draws);

            if (_indexBufferPattern != null)
            {
                // Convert the index buffer into a supported topology.
                IndexBufferPattern pattern = _indexBufferPattern;

                int convertedCount = pattern.GetConvertedCount(indexCount);
'''

PIPELINE_DRAW_NEW = '''            UpdateIndexBufferPattern();

            // RewindBox (adapt_index_draw_range): a direct draw binds only the indices it reads.
            if (_indexBufferPattern == null && _indexBuffer.SelectDrawRange(firstIndex, indexCount))
            {
                _needsIndexBufferRebind = true;
            }

            if (!RecreateGraphicsPipelineIfNeeded())
            {
                return;
            }

            BeginRenderPass();
            DrawCount++; PD.Count(PD.Counter.Draws);

            if (_indexBufferPattern != null)
            {
                // Convert the index buffer into a supported topology.
                IndexBufferPattern pattern = _indexBufferPattern;

                int convertedCount = pattern.GetConvertedCount(indexCount);
'''

PIPELINE_CALL_OLD = '''                Gd.Api.CmdDrawIndexed(CommandBuffer, (uint)indexCount, (uint)instanceCount, (uint)firstIndex, firstVertex, (uint)firstInstance);
'''

PIPELINE_CALL_NEW = '''                // RewindBox (adapt_index_draw_range): relative to the first index bound, the same index bytes.
                Gd.Api.CmdDrawIndexed(CommandBuffer, (uint)indexCount, (uint)instanceCount, (uint)(firstIndex - _indexBuffer.BoundFirst), firstVertex, (uint)firstInstance);
'''

PIPELINE_INDIRECT_OLD = '''        public void DrawIndexedIndirect(BufferRange indirectBuffer)
        {
            UpdateIndexBufferPattern();
'''

PIPELINE_INDIRECT_NEW = '''        public void DrawIndexedIndirect(BufferRange indirectBuffer)
        {
            UpdateIndexBufferPattern();

            // RewindBox (adapt_index_draw_range): the GPU reads the first index: the whole range.
            if (_indexBufferPattern == null && _indexBuffer.SelectWholeRange())
            {
                _needsIndexBufferRebind = true;
            }
'''

PIPELINE_INDIRECT_COUNT_OLD = '''        public void DrawIndexedIndirectCount(BufferRange indirectBuffer, BufferRange parameterBuffer, int maxDrawCount, int stride)
        {
            UpdateIndexBufferPattern();
'''

PIPELINE_INDIRECT_COUNT_NEW = '''        public void DrawIndexedIndirectCount(BufferRange indirectBuffer, BufferRange parameterBuffer, int maxDrawCount, int stride)
        {
            UpdateIndexBufferPattern();

            // RewindBox (adapt_index_draw_range): the GPU reads the first index: the whole range.
            if (_indexBufferPattern == null && _indexBuffer.SelectWholeRange())
            {
                _needsIndexBufferRebind = true;
            }
'''

PAIRS = ((STATE, STATE_FIELDS_OLD, STATE_FIELDS_NEW), (STATE, STATE_BIND_OLD, STATE_BIND_NEW),
         (STATE, STATE_OVERLAPS_OLD, STATE_OVERLAPS_NEW), (PIPELINE, PIPELINE_DRAW_OLD, PIPELINE_DRAW_NEW),
         (PIPELINE, PIPELINE_CALL_OLD, PIPELINE_CALL_NEW), (PIPELINE, PIPELINE_INDIRECT_OLD, PIPELINE_INDIRECT_NEW),
         (PIPELINE, PIPELINE_INDIRECT_COUNT_OLD, PIPELINE_INDIRECT_COUNT_NEW))


def apply(source):
    digests = list(BASELINE.items())  # empty when the adapter control reverses this adapter
    for name, expected in digests:
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name
    for name, old, new in PAIRS:
        once(source / name, old, new)
    return [source / name for name in (STATE, PIPELINE)]
