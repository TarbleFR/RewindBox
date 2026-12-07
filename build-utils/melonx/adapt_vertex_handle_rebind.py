"""A write to a vertex buffer bound by handle rebinds it; the same binding sent again is kept (every title).

What the code shows (PipelineBase.cs, VertexBufferState.cs, BufferHolder.cs, VulkanRenderer.cs; MoltenVK 1.4.2
MVKDevice.mm; no new counter): SetVertexBuffers takes its aligned path, whose state holds the buffer, only on a device
whose vertex stride alignment is below 2 and for a stride that is a multiple of 4. MoltenVK 1.4.2 reports an alignment
of 1 on Apple GPUs of family 5 and later (every iPhone since the A12, the A18 Pro included) and 4 before them, so on an
iPhone every vertex buffer whose stride is not a multiple of 4 (packed streams such as 3-byte colours or 6-byte
half-float positions), and on an older Apple GPU every vertex buffer, is recorded by handle
(VertexBufferState(BufferHandle, ...)) and resolved again at each bind; such a state keeps no buffer reference unless it
was restrided, so VertexBufferState.Overlaps never matches it. A guest write to such a bound vertex buffer between two
draws that keep the binding (the GPU layer then synchronizes the range without calling SetVertexBuffers) reaches
BufferHolder.SetData: a range in use by the command buffer becomes pending (mirror path) and SetData calls
Pipeline.Rebind, which rebinds overlapping uniform, storage, index and aligned vertex buffers but skips that one. The next
draws of the command buffer read the binding recorded before the write: the buffer itself without the new bytes, or a
mirror built from older data. In return, each SetVertexBuffers dirties every such vertex buffer and forces a pipeline
lookup, even for a binding identical to the one bound, where the aligned path keeps a matching buffer (Matches).

Change (PipelineBase.cs only; Vulkan backend, every title):
- each vertex buffer that SetVertexBuffers binds by handle without restride, with a range of at most 128 KiB
  (VertexBufferState's mirrorable limit: the draw binds it through GetMirrorable), records the buffer its handle resolved
  to, its handle, range, stride and descriptor index and the command buffer it was recorded in (VertexHandleBinding,
  PipelineBase's own array: no reference count taken, VertexBufferState unchanged); before the loop, the record of every
  slot the call leaves unbound (null handle, beyond the count) is cleared, so no Rebind during the loop (an aligned
  binding bound through Get) marks a stale state that the draw-time loop would bind; after the loop, the record of every
  other slot (aligned path, restrided, larger range, unresolved) is cleared;
- Rebind marks a slot whose recorded buffer and range overlap the write dirty, as DirtyVertexBuffer does for a restrided
  buffer: the draw-time loop binds it again before the next draw (every draw entry prepares through it), through a mirror
  that holds every byte written until then, or the buffer itself once the pending range is uploaded; several writes
  before a draw build one mirror, and nothing is bound inside SetData;
- SetVertexBuffers keeps a binding sent again with the same resolved buffer (a deleted handle reused by a new buffer
  resolves to another buffer), handle, range, stride and descriptor index while it is bound in the command buffer it was
  recorded in (its dirty bit clear: a command buffer switch, a helper restore, a backing swap or an attribute alignment
  change set it again; a command buffer submitted inside a bind, when dropping converted copies reaches the flush
  weight, leaves the slot bound with the previous command buffer's references, and the next call binds it again, as
  delivered) and no restride applies: no rebind and no pipeline invalidation for it; any other binding takes the
  delivered path unchanged, and a changed description or count still invalidates the pipeline;
- a backing swap moves the recorded buffer like the state's own (SwapBuffer, which nothing calls today).
A larger range keeps the delivered path: it is bound through Get, whose ClearMirrors removes the overlapping mirrors and
calls Rebind, so two such records would mark each other in the draw-time loop and rebuild a smaller binding's mirror at
each turn until the staging buffer is full.

What stays: the aligned path, restrided buffers (converted copies and their invalidation), vertex buffers bound by handle
with a range above 128 KiB, the delivered handle path for every changed binding, VertexBufferState and its reference
counts, index buffers, the draw-time bind loop, the vertex attribute rules, the mirror and upload rules of BufferHolder.

Not measured: no iPhone has run this code, and the capture does not say which titles bind such strides. Expected, only
for vertex buffers bound by handle with a range up to 128 KiB: a game writing one in place between draws sees those
vertices on the next draw (fidelity); fewer binds and pipeline lookups on the render thread when the GPU layer sends such
a binding again unchanged. Vertex buffers of the aligned path (a stride multiple of 4 on an iPhone) are untouched.
Graphics fidelity is not validated on a device.

Fail closed: the file must be the one the previous preparation leaves. Rollback: drop this adapter from
prepare_embedded.py and ORDER.
"""
import hashlib

from adapt_session import once

PIPELINE = 'src/Ryujinx.Graphics.Vulkan/PipelineBase.cs'
# The preparation of Core 776bb062a: the file as adapt_clean_correctness_fixes leaves it.
BASELINE = {
    PIPELINE: 'de7aec7bea140e839c89489cda06e26e498de82a12cadbc2fda47bede720ddde',
}

FIELD_OLD = '''        private readonly VertexBufferState[] _vertexBuffers;
        private ulong _vertexBuffersDirty;
'''
FIELD_NEW = '''        private readonly VertexBufferState[] _vertexBuffers;
        private ulong _vertexBuffersDirty;

        /// <summary>
        /// RewindBox (adapt_vertex_handle_rebind): a vertex buffer that SetVertexBuffers bound by handle without restride,
        /// with a range the draw binds through GetMirrorable: the buffer its handle resolved to, its handle, range, stride
        /// and descriptor index, and the command buffer it was recorded in. Rebind finds the binding through that buffer;
        /// default for every other slot.
        /// </summary>
        private struct VertexHandleBinding
        {
            /// <summary>VertexBufferState's VertexBufferMaxMirrorable: a larger range is bound through Get.</summary>
            public const int MaxMirrorable = 0x20000;

            public Auto<DisposableBuffer> Buffer;
            public BufferHandle Handle;
            public int DescriptorIndex;
            public int Offset;
            public int Size;
            public int Stride;
            public nint CommandBufferHandle;

            public readonly bool Matches(Auto<DisposableBuffer> buffer, BufferHandle handle, int descriptorIndex, int offset, int size, int stride, nint commandBuffer)
            {
                return Buffer != null && Buffer == buffer && Handle == handle && DescriptorIndex == descriptorIndex &&
                    Offset == offset && Size == size && Stride == stride && CommandBufferHandle == commandBuffer;
            }

            public readonly bool Overlaps(Auto<DisposableBuffer> buffer, int offset, int size)
            {
                return Buffer != null && Buffer == buffer && offset < Offset + Size && offset + size > Offset;
            }

            public void Swap(Auto<DisposableBuffer> from, Auto<DisposableBuffer> to)
            {
                if (Buffer != null && Buffer == from)
                {
                    Buffer = to;
                }
            }
        }

        private readonly VertexHandleBinding[] _vertexHandleBindings;
        private ulong _vertexHandleRecorded;

        private void ClearVertexHandleRecords(ulong slots)
        {
            while (slots != 0)
            {
                _vertexHandleBindings[BitOperations.TrailingZeroCount(slots)] = default;
                slots &= slots - 1;
            }
        }
'''

CTOR_OLD = '''            _vertexBuffers = new VertexBufferState[Constants.MaxVertexBuffers + 1];
'''
CTOR_NEW = '''            _vertexBuffers = new VertexBufferState[Constants.MaxVertexBuffers + 1];
            _vertexHandleBindings = new VertexHandleBinding[Constants.MaxVertexBuffers + 1]; // adapt_vertex_handle_rebind
'''

REBIND_OLD = '''            for (int i = 0; i < _vertexBuffers.Length; i++)
            {
                if (_vertexBuffers[i].Overlaps(buffer, offset, size))
                {
                    _vertexBuffers[i].BindVertexBuffer(Gd, Cbs, (uint)i, ref _newState, _vertexBufferUpdater);
                }
            }
'''
REBIND_NEW = '''            for (int i = 0; i < _vertexBuffers.Length; i++)
            {
                if (_vertexBuffers[i].Overlaps(buffer, offset, size))
                {
                    _vertexBuffers[i].BindVertexBuffer(Gd, Cbs, (uint)i, ref _newState, _vertexBufferUpdater);
                }
                else if (_vertexHandleBindings[i].Overlaps(buffer, offset, size))
                {
                    // RewindBox (adapt_vertex_handle_rebind): a buffer bound by handle, found through the buffer it resolved
                    // to, is bound again before the next draw, with every byte written until then (one mirror for them all).
                    _vertexBuffersDirty |= 1UL << i;
                }
            }
'''

LOOP_OLD = '''            int validCount = 1;

            BufferHandle lastHandle = default;
'''
LOOP_NEW = '''            int validCount = 1;
            ulong vertexHandleKept = 0; // RewindBox (adapt_vertex_handle_rebind): slots recorded by this call

            // RewindBox (adapt_vertex_handle_rebind): a slot this call leaves unbound (null handle, beyond the count) loses
            // its record first, so no Rebind during the loop (an aligned binding through Get) marks its stale state, which
            // the draw-time loop would then bind.
            ulong vertexHandleSent = 0;

            for (int i = 0; i < count; i++)
            {
                if (vertexBuffers[i].Buffer.Handle != BufferHandle.Null)
                {
                    vertexHandleSent |= 1UL << (i + 1);
                }
            }

            ClearVertexHandleRecords(_vertexHandleRecorded & ~vertexHandleSent);
            _vertexHandleRecorded &= vertexHandleSent;

            BufferHandle lastHandle = default;
'''

HANDLE_OLD = '''                        else
                        {
                            // A later bind may restride the buffer. Keep the existing invalidation.
                            pipelineChanged = true;
                            // May need to be rewritten. Bind this buffer before draw.

                            buffer.Dispose();

                            buffer = new VertexBufferState(
                                vertexBuffer.Buffer.Handle,
                                descriptorIndex,
                                vertexBuffer.Buffer.Offset,
                                vbSize,
                                vertexBuffer.Stride);

                            _vertexBuffersDirty |= 1UL << binding;
                        }
'''
HANDLE_NEW = '''                        else
                        {
                            // RewindBox (adapt_vertex_handle_rebind): bound by handle (a stride the aligned path does not take on
                            // this device). Not restrided, with a range the draw binds through GetMirrorable, and sent again with
                            // the same resolved buffer, handle, range, stride and descriptor while bound in the command buffer it
                            // was recorded in, the binding stands, as on the aligned path: a write to the buffer marks it dirty
                            // (Rebind), and the next draw binds it again. A larger range is bound through Get, whose ClearMirrors
                            // calls Rebind: it keeps the delivered path.
                            ref VertexHandleBinding bound = ref _vertexHandleBindings[binding];
                            bool restrides = Gd.NeedsVertexBufferAlignment(oldScalarAlign, out int vbAlignment) && vbAlignment != 0 &&
                                (vertexBuffer.Stride % vbAlignment) != 0;
                            bool records = !restrides && vbSize <= VertexHandleBinding.MaxMirrorable;

                            if (!records || (_vertexBuffersDirty & (1UL << binding)) != 0 ||
                                !bound.Matches(vb, vertexBuffer.Buffer.Handle, descriptorIndex, vertexBuffer.Buffer.Offset, vbSize,
                                    vertexBuffer.Stride, CommandBuffer.Handle))
                            {
                                // A later bind may restride the buffer. Keep the existing invalidation.
                                pipelineChanged = true;
                                // May need to be rewritten. Bind this buffer before draw.

                                buffer.Dispose();

                                buffer = new VertexBufferState(
                                    vertexBuffer.Buffer.Handle,
                                    descriptorIndex,
                                    vertexBuffer.Buffer.Offset,
                                    vbSize,
                                    vertexBuffer.Stride);

                                _vertexBuffersDirty |= 1UL << binding;

                                if (records)
                                {
                                    bound = new VertexHandleBinding
                                    {
                                        Buffer = vb,
                                        Handle = vertexBuffer.Buffer.Handle,
                                        DescriptorIndex = descriptorIndex,
                                        Offset = vertexBuffer.Buffer.Offset,
                                        Size = vbSize,
                                        Stride = vertexBuffer.Stride,
                                        CommandBufferHandle = CommandBuffer.Handle,
                                    };
                                }
                            }

                            if (records)
                            {
                                vertexHandleKept |= 1UL << binding;
                            }
                        }
'''

COMMIT_OLD = '''            _vertexBufferUpdater.Commit(Cbs);

            pipelineChanged |= _newState.VertexBindingDescriptionsCount != (uint)validCount;
'''
COMMIT_NEW = '''            // RewindBox (adapt_vertex_handle_rebind): a record stands only for a slot this call recorded or kept.
            ClearVertexHandleRecords(_vertexHandleRecorded & ~vertexHandleKept);
            _vertexHandleRecorded = vertexHandleKept;

            _vertexBufferUpdater.Commit(Cbs);

            pipelineChanged |= _newState.VertexBindingDescriptionsCount != (uint)validCount;
'''

SWAP_OLD = '''            for (int i = 0; i < _vertexBuffers.Length; i++)
            {
                _vertexBuffers[i].Swap(from, to);
            }
'''
SWAP_NEW = '''            for (int i = 0; i < _vertexBuffers.Length; i++)
            {
                _vertexBuffers[i].Swap(from, to);
                _vertexHandleBindings[i].Swap(from, to); // adapt_vertex_handle_rebind
            }
'''

PAIRS = (
    (PIPELINE, FIELD_OLD, FIELD_NEW),
    (PIPELINE, CTOR_OLD, CTOR_NEW),
    (PIPELINE, REBIND_OLD, REBIND_NEW),
    (PIPELINE, LOOP_OLD, LOOP_NEW),
    (PIPELINE, HANDLE_OLD, HANDLE_NEW),
    (PIPELINE, COMMIT_OLD, COMMIT_NEW),
    (PIPELINE, SWAP_OLD, SWAP_NEW),
)


def apply(source):
    digests = list(BASELINE.items())  # empty when the adapter control reverses this adapter
    for name, expected in digests:
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name
    for name, old, new in PAIRS:
        once(source / name, old, new)
    return [source / PIPELINE]
