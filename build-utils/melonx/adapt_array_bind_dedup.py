"""A bindless texture or image array already bound to its descriptor set is not sent to the backend again at every draw.

IPA 861 (private journals, Hogwarts Legacy, pid 8383, Core 9540bdcf; counts only). The render thread ran 53 887
SetTextureArraySeparate commands in the 5 s of the zone change (120.1 ms, 2.2 us each) and 310-522 per frame in the heavy
area (0.62-0.91 ms a frame), about one per draw: TextureBindingsArrayCache.UpdateFromPool re-sends the array of a bindless
set (Hogwarts Legacy's set 4) whenever it is still valid, and the backend (DescriptorSetUpdater.SetTextureArraySeparate)
then finds the same stage and array and does nothing. The cost is the command itself: the GPU thread reserves and fills it,
references the array in the ring's table, and the render thread dispatches, clocks and retires it.

Host bench (the prepared tree's TextureManager / TextureBindingsManager / TextureBindingsArrayCache on guest memory, a
512-element bindless fragment array as set 4, 14 regular bindings, full optimisation): pipeline calls per commit 1 -> 0
with nothing changed and 15 -> 14 with 14 bindings changed per draw (see the evidence journal for the times).

Change (TextureBindingsArrayCache.cs, GpuContext.cs, Library.cs; EmbeddedGraphicsSettings.cs in native/melonx; every title,
"arrayBindDedup" true by default, false gives the previous behaviour on the same binary):
- GpuContext keeps, per extra descriptor set index, the stage and the array last sent to the backend's separate slot, one
  table for texture arrays and one for image arrays (the backend keeps one slot per set index for each kind, shared by the
  graphics and compute pipelines and by every channel);
- TextureBindingsArrayCache sends SetTextureArraySeparate / SetImageArraySeparate only when the set's entry differs, and
  records what it sent. It is the only caller of both, on the GPU thread, for every channel and both pipelines, so the
  table is what the backend holds: a compute array, another channel's array or a new array object differs and is sent.
Not changed: the arrays of set 2 (SetTextureArray / SetImageArray by binding), the validation and rebuild of the arrays,
barriers (queued by the backend only when the slot changes, as before), every other engine.

Expected on the device (not measured): about one command a draw fewer on the GPU and render threads in Hogwarts Legacy
(0.6-0.9 ms a frame of render-thread time in the heavy area, plus the GPU thread's share; projected). Refuted if a bindless
texture is missing or stale on screen. Rollback: "arrayBindDedup": false, or drop the adapter from prepare_embedded.py and
the plan, and the key from EmbeddedGraphicsSettings.cs. Fail closed on drift.
"""
import hashlib

from adapt_session import once

ARRAYS = 'src/Ryujinx.Graphics.Gpu/Image/TextureBindingsArrayCache.cs'
CONTEXT = 'src/Ryujinx.Graphics.Gpu/GpuContext.cs'
LIBRARY = 'src/Ryujinx.Library/Library.cs'
BASELINE = {
    ARRAYS: '40f4c1db97749a88edd09c25915134ae5a82d63b65afb36d32a5c01659a72696',
    CONTEXT: '2c732d8b52eea1a836a78362293bf8421fa1407b820e5acd0d1f2e0d3361379c',
    # adapt_constraint_release_priority's output.
    LIBRARY: 'd57a508864f9d315eab95fd844882c6e6d52386e316d20188b2c534ba6880538',
}


def apply(source):
    for name, expected in BASELINE.items():
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name

    arrays = source / ARRAYS
    once(arrays, '''            if (bindingInfo.Set >= _context.Capabilities.ExtraSetBaseIndex && _context.Capabilities.MaximumExtraSets != 0)
            {
                _context.Renderer.Pipeline.SetTextureArraySeparate(stage, bindingInfo.Set, array);
            }''', '''            if (bindingInfo.Set >= _context.Capabilities.ExtraSetBaseIndex && _context.Capabilities.MaximumExtraSets != 0)
            {
                // RewindBox (adapt_array_bind_dedup): the backend's slot already holds this stage and array.
                if (_context.ExtraArrayBindings.ShouldSend(false, bindingInfo.Set, stage, array))
                {
                    _context.Renderer.Pipeline.SetTextureArraySeparate(stage, bindingInfo.Set, array);
                }
            }''')
    once(arrays, '''            if (bindingInfo.Set >= _context.Capabilities.ExtraSetBaseIndex && _context.Capabilities.MaximumExtraSets != 0)
            {
                _context.Renderer.Pipeline.SetImageArraySeparate(stage, bindingInfo.Set, array);
            }''', '''            if (bindingInfo.Set >= _context.Capabilities.ExtraSetBaseIndex && _context.Capabilities.MaximumExtraSets != 0)
            {
                // RewindBox (adapt_array_bind_dedup): the backend's slot already holds this stage and array.
                if (_context.ExtraArrayBindings.ShouldSend(true, bindingInfo.Set, stage, array))
                {
                    _context.Renderer.Pipeline.SetImageArraySeparate(stage, bindingInfo.Set, array);
                }
            }''')
    once(arrays, '''namespace Ryujinx.Graphics.Gpu.Image
{''', '''namespace Ryujinx.Graphics.Gpu.Image
{
    /// <summary>
    /// RewindBox (adapt_array_bind_dedup): whether an array already in the backend's separate set slot is sent again
    /// ("arrayBindDedup", every title, on by default).
    /// </summary>
    public static class ArrayBindDedupPolicy
    {
        public static bool Enabled { get; set; } = true;
    }

    /// <summary>
    /// RewindBox (adapt_array_bind_dedup): the stage and array last sent to each extra descriptor set slot of the backend,
    /// for texture arrays and image arrays. TextureBindingsArrayCache is the only sender, on the GPU thread, for every
    /// channel and both pipelines, so this is what the backend's DescriptorSetUpdater holds.
    /// </summary>
    sealed class ExtraArrayBindingTable
    {
        private readonly object[][] _arrays = { new object[16], new object[16] };
        private readonly int[][] _stages = { new int[16], new int[16] };

        public bool ShouldSend(bool image, int set, ShaderStage stage, object array)
        {
            if (!ArrayBindDedupPolicy.Enabled || (uint)set >= 16 || array == null)
            {
                return true;
            }

            int kind = image ? 1 : 0;

            if (ReferenceEquals(_arrays[kind][set], array) && _stages[kind][set] == (int)stage + 1)
            {
                return false;
            }

            _arrays[kind][set] = array;
            _stages[kind][set] = (int)stage + 1;

            return true;
        }
    }
''')

    context = source / CONTEXT
    once(context, '''        public IRenderer Renderer { get; }
''', '''        public IRenderer Renderer { get; }

        // RewindBox (adapt_array_bind_dedup): what each extra set slot of the backend holds.
        internal readonly Image.ExtraArrayBindingTable ExtraArrayBindings = new();
''')

    library = source / LIBRARY
    once(library, '''            Ryujinx.Graphics.Vulkan.QueuePriorityPolicy.High = EmbeddedGraphics.QueueGlobalPriority;
''', '''            Ryujinx.Graphics.Vulkan.QueuePriorityPolicy.High = EmbeddedGraphics.QueueGlobalPriority;
            // RewindBox (adapt_array_bind_dedup): an array already bound to its separate set is not sent again at every draw
            // ("arrayBindDedup", every title, on by default).
            Ryujinx.Graphics.Gpu.Image.ArrayBindDedupPolicy.Enabled = EmbeddedGraphics.ArrayBindDedup;
''')
    return [arrays, context, library]
