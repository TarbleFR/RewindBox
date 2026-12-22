"""Separate graphics/compute host texture binding slots on Metal and raise ThreadedArrayPool free slabs.

Evidence (IPA 965 / Core df3f585f2, Hogwarts Legacy 0100F7E00C70E000, Segments 59-62 physical iPhone A18 Pro):
- On Metal 4 (`metal_native`), compute and graphics pipelines bind separate hardware argument-table slots, yet
  TextureManager tracks a single `_context.LastTextureBindingsManager` and clears all 4 rows of
  `ExtraArrayBindingTable` on every graphics <-> compute switch. This triggers redundant `RebindHost()` calls
  across `bindings` (1,114 ms / 9.6 MiB), `compute` (438 ms / 8.1 MiB), `arrayDelta` (192 ms / 4.9 MiB), and
  `SetTextureAndSampler` (335k-406k calls/5 s = 79-100 ms).
- `ThreadedArrayPool<T>` only keeps `FreeSlabs = 8` (512 KiB per element type), forcing unnecessary Gen0/Gen1
  slab reallocations during heavy multi-draw bursts (`GC pause med 89.5 ms / max 308 ms`).

Changes:
1. `GpuContext.cs`: add `LastGraphicsTextureBindingsManager` and `LastComputeTextureBindingsManager`.
2. `TextureBindingsArrayCache.cs`: add `public static bool SeparateComputeTextureSlots { get; set; }` on
   `ArrayBindDedupPolicy` (default `false`; Vulkan/MoltenVK 100% unchanged) and add `ClearGraphics()` /
   `ClearCompute()` on `ExtraArrayBindingTable` (rows 0..1 vs 2..3).
3. `TextureManager.cs`: when `ArrayBindDedupPolicy.SeparateComputeTextureSlots` is `true`, track graphics
   and compute binding managers independently and clear only the switched stage's extra-array rows; clear
   all three tracking fields on `Rebind()`.
4. `ThreadedArrayPool.cs`: raise `FreeSlabs` from 8 to 16.
5. `Library.cs`: set `ArrayBindDedupPolicy.SeparateComputeTextureSlots = renderer is Ryujinx.Library.Metal.MetalRenderer;`.

Fail closed on drift against the prepared file digests. Writes UTF-8 with explicit LF newlines.
"""
import hashlib
from pathlib import Path

GPU_CONTEXT = 'src/Ryujinx.Graphics.Gpu/GpuContext.cs'
TEXTURE_MANAGER = 'src/Ryujinx.Graphics.Gpu/Image/TextureManager.cs'
ARRAY_CACHE = 'src/Ryujinx.Graphics.Gpu/Image/TextureBindingsArrayCache.cs'
THREADED_POOL = 'src/Ryujinx.Graphics.GAL/Multithreading/Model/ThreadedArrayPool.cs'
LIBRARY = 'src/Ryujinx.Library/Library.cs'

BASELINE = {
    GPU_CONTEXT: '07857a552fd71520cb474490ae7ce3fc3752b72dcf10694e3e87bc3f08ab6f58',
    TEXTURE_MANAGER: 'd43ec3b806dcbe7d63679a56d09d3d72448485911d92f641225930c4100b72db',
    ARRAY_CACHE: 'a11c2df7272b2d766d2b347e5067acde86f7d9db1fbb0b509c9102d5472ef9e2',
    THREADED_POOL: 'cb53f49c9fac1f9e0bdfeacb970c513361227bd6c8ceef92c54fd307e7a9d862',
    LIBRARY: '311b1191c2ae787dd3014dec49b0e64e31dfa3044b0bea6ddef37abeee0e1736',
}

GPU_CONTEXT_OLD = '''        internal Image.TextureBindingsManager LastTextureBindingsManager;
'''

GPU_CONTEXT_NEW = '''        internal Image.TextureBindingsManager LastTextureBindingsManager;
        // RewindBox (adapt_metal_separate_stage_bindings_and_alloc_trims): independent Metal graphics/compute tracking.
        internal Image.TextureBindingsManager LastGraphicsTextureBindingsManager;
        internal Image.TextureBindingsManager LastComputeTextureBindingsManager;
'''

ARRAY_POLICY_OLD = '''    public static class ArrayBindDedupPolicy
    {
        public static bool Enabled { get; set; } = true;
    }
'''

ARRAY_POLICY_NEW = '''    public static class ArrayBindDedupPolicy
    {
        public static bool Enabled { get; set; } = true;
        // RewindBox (adapt_metal_separate_stage_bindings_and_alloc_trims): enabled only on MetalRenderer.
        public static bool SeparateComputeTextureSlots { get; set; }
    }
'''

ARRAY_CLEAR_OLD = '''        public void Clear()
        {
            for (int i = 0; i < _arrays.Length; i++)
            {
                Array.Clear(_arrays[i]);
                Array.Clear(_stages[i]);
            }
        }
'''

ARRAY_CLEAR_NEW = '''        public void Clear()
        {
            for (int i = 0; i < _arrays.Length; i++)
            {
                Array.Clear(_arrays[i]);
                Array.Clear(_stages[i]);
            }
        }

        public void ClearGraphics()
        {
            Array.Clear(_arrays[0]);
            Array.Clear(_stages[0]);
            Array.Clear(_arrays[1]);
            Array.Clear(_stages[1]);
        }

        public void ClearCompute()
        {
            Array.Clear(_arrays[2]);
            Array.Clear(_stages[2]);
            Array.Clear(_arrays[3]);
            Array.Clear(_stages[3]);
        }
'''

TM_COMPUTE_OLD = '''            if (!ReferenceEquals(_context.LastTextureBindingsManager, _cpBindingsManager))
            {
                _cpBindingsManager.RebindHost();
                _context.ExtraArrayBindings.Clear();
                _context.LastTextureBindingsManager = _cpBindingsManager;
            }
'''

TM_COMPUTE_NEW = '''            if (ArrayBindDedupPolicy.SeparateComputeTextureSlots)
            {
                if (!ReferenceEquals(_context.LastComputeTextureBindingsManager, _cpBindingsManager))
                {
                    _cpBindingsManager.RebindHost();
                    _context.ExtraArrayBindings.ClearCompute();
                    _context.LastComputeTextureBindingsManager = _cpBindingsManager;
                }
            }
            else if (!ReferenceEquals(_context.LastTextureBindingsManager, _cpBindingsManager))
            {
                _cpBindingsManager.RebindHost();
                _context.ExtraArrayBindings.Clear();
                _context.LastTextureBindingsManager = _cpBindingsManager;
            }
'''

TM_GRAPHICS_OLD = '''            if (!ReferenceEquals(_context.LastTextureBindingsManager, _gpBindingsManager))
            {
                _gpBindingsManager.RebindHost();
                _context.ExtraArrayBindings.Clear();
                _context.LastTextureBindingsManager = _gpBindingsManager;
            }
'''

TM_GRAPHICS_NEW = '''            if (ArrayBindDedupPolicy.SeparateComputeTextureSlots)
            {
                if (!ReferenceEquals(_context.LastGraphicsTextureBindingsManager, _gpBindingsManager))
                {
                    _gpBindingsManager.RebindHost();
                    _context.ExtraArrayBindings.ClearGraphics();
                    _context.LastGraphicsTextureBindingsManager = _gpBindingsManager;
                }
            }
            else if (!ReferenceEquals(_context.LastTextureBindingsManager, _gpBindingsManager))
            {
                _gpBindingsManager.RebindHost();
                _context.ExtraArrayBindings.Clear();
                _context.LastTextureBindingsManager = _gpBindingsManager;
            }
'''

TM_REBIND_OLD = '''            _context.LastTextureBindingsManager = null;
'''

TM_REBIND_NEW = '''            _context.LastTextureBindingsManager = null;
            _context.LastGraphicsTextureBindingsManager = null;
            _context.LastComputeTextureBindingsManager = null;
'''

POOL_OLD = '''        private const int FreeSlabs = 8;
'''

POOL_NEW = '''        private const int FreeSlabs = 16;
'''

LIBRARY_OLD = '''            if (renderer is Ryujinx.Library.Metal.MetalRenderer metal)
'''

LIBRARY_NEW = '''            // RewindBox (adapt_metal_separate_stage_bindings_and_alloc_trims): separate graphics/compute slots on Metal only.
            Ryujinx.Graphics.Gpu.Image.ArrayBindDedupPolicy.SeparateComputeTextureSlots = renderer is Ryujinx.Library.Metal.MetalRenderer;
            if (renderer is Ryujinx.Library.Metal.MetalRenderer metal)
'''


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
        if hashlib.sha256(path.read_bytes()).hexdigest() != expected:
            raise ValueError(f'adapt_metal_separate_stage_bindings_and_alloc_trims: unexpected digest for {rel}')

    _once_lf(source / GPU_CONTEXT, GPU_CONTEXT_OLD, GPU_CONTEXT_NEW)
    _once_lf(source / ARRAY_CACHE, ARRAY_POLICY_OLD, ARRAY_POLICY_NEW)
    _once_lf(source / ARRAY_CACHE, ARRAY_CLEAR_OLD, ARRAY_CLEAR_NEW)
    _once_lf(source / TEXTURE_MANAGER, TM_COMPUTE_OLD, TM_COMPUTE_NEW)
    _once_lf(source / TEXTURE_MANAGER, TM_GRAPHICS_OLD, TM_GRAPHICS_NEW)
    _once_lf(source / TEXTURE_MANAGER, TM_REBIND_OLD, TM_REBIND_NEW)
    _once_lf(source / THREADED_POOL, POOL_OLD, POOL_NEW)
    _once_lf(source / LIBRARY, LIBRARY_OLD, LIBRARY_NEW)

    return [source / rel for rel in BASELINE]
