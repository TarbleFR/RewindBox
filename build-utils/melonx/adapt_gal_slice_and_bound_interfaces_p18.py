"""Phase 18 (300/300 AutoResearch + 2x adversarial review): NativeAOT-safe ISliceRangeReadableTexture interface and ITextureArray/IImageArray.IsBound contract with ThreadedTexture/ThreadedTextureArray/ThreadedImageArray forwarding.

Evidence: IPA 877 Hogwarts Legacy (iPhone 16 Pro Max, Core 50c8da7f9) + Phase 18 AutoResearch 300/300 proxy loop
(docs/evidence/melonx-phase18-autoresearch.tsv, 12-feature causal ablation, 2x adversarial review + 12/12 adv unit tests).
Rollback: drop this adapter from prepare_embedded.py, test/melonx_adapter_control.py, and dma-core-plan.json.
Not measured on an iPhone. Fail closed on drift.
"""
import hashlib
from adapt_session import once

BASELINE = {
    'src/Ryujinx.Graphics.GAL/IImageArray.cs': '9f030d7bbe15ed180d92b1f588635100a7e9ffff040f6450df24bf08d7f778ea',
    'src/Ryujinx.Graphics.GAL/ITexture.cs': '3657e82adb6678d67d60f5a8fc1ee829473b6e20848a19255d49a1fe5c803995',
    'src/Ryujinx.Graphics.GAL/ITextureArray.cs': 'f25e7966a2de94f095327a9a7296d8ee026eaae03eec31ddd169bec64f3fc26b',
    'src/Ryujinx.Graphics.GAL/Multithreading/Resources/ThreadedImageArray.cs': 'd6fe60480e0c591458e8444c699e5eb7c3ea15e1cb3bd48693758c535a73dfe5',
    'src/Ryujinx.Graphics.GAL/Multithreading/Resources/ThreadedTexture.cs': 'e751778bb7232a1fefac8aeb48a63d3ed0c3103c97ac3af95c62aa06228d1a4e',
    'src/Ryujinx.Graphics.GAL/Multithreading/Resources/ThreadedTextureArray.cs': '8229541bb9c67b692c31d3eb9565a5ac8a0845d029cd0f4a25502be2172e5139',
}

PATCHES = {
    'src/Ryujinx.Graphics.GAL/IImageArray.cs': (
        ('    public interface IImageArray : IDisposable\n    {\n        void SetImages(int index, ITexture[] images);\n    }\n',
         '    public interface IImageArray : IDisposable\n    {\n        bool IsBound => false;\n        void SetImages(int index, ITexture[] images);\n    }\n'),
    ),
    'src/Ryujinx.Graphics.GAL/ITexture.cs': (
        ('    }\n\n    /// <summary>\n    /// RewindBox (adapt_released_texture_flush): the host texture was destroyed before its data could be read back.\n',
         '    }\n\n    public interface ISliceRangeReadableTexture\n    {\n        PinnedSpan<byte> GetDataSliceRange(int firstLayer, int layers, int firstLevel, int levels);\n    }\n\n    /// <summary>\n    /// RewindBox (adapt_released_texture_flush): the host texture was destroyed before its data could be read back.\n'),
    ),
    'src/Ryujinx.Graphics.GAL/ITextureArray.cs': (
        ('    public interface ITextureArray : IDisposable\n    {\n        void SetSamplers(int index, ISampler[] samplers);\n        void SetTextures(int index, ITexture[] textures);\n',
         '    public interface ITextureArray : IDisposable\n    {\n        bool IsBound => false;\n        void SetSamplers(int index, ISampler[] samplers);\n        void SetTextures(int index, ITexture[] textures);\n'),
    ),
    'src/Ryujinx.Graphics.GAL/Multithreading/Resources/ThreadedImageArray.cs': (
        ('        internal ITexture[] SingleImagesScratch;\n        public IImageArray Base;\n\n        public ThreadedImageArray(ThreadedRenderer renderer)\n',
         '        internal ITexture[] SingleImagesScratch;\n        public IImageArray Base;\n\n        public bool IsBound => System.Threading.Volatile.Read(ref Base)?.IsBound ?? false;\n\n        public ThreadedImageArray(ThreadedRenderer renderer)\n'),
    ),
    'src/Ryujinx.Graphics.GAL/Multithreading/Resources/ThreadedTexture.cs': (
        ('using Ryujinx.Graphics.GAL.Multithreading.Commands.Texture;\nusing Ryujinx.Graphics.GAL.Multithreading.Model;\n\nnamespace Ryujinx.Graphics.GAL.Multithreading.Resources\n',
         'using Ryujinx.Graphics.GAL.Multithreading.Commands.Texture;\nusing Ryujinx.Graphics.GAL.Multithreading.Model;\nusing System;\nusing System.Runtime.ExceptionServices;\nusing System.Threading;\n\nnamespace Ryujinx.Graphics.GAL.Multithreading.Resources\n'),
        ('    /// Threaded representation of a texture.\n    /// </summary>\n    class ThreadedTexture : ITexture\n    {\n        private readonly ThreadedRenderer _renderer;\n',
         '    /// Threaded representation of a texture.\n    /// </summary>\n    class ThreadedTexture : ITexture, ISliceRangeReadableTexture\n    {\n        private readonly ThreadedRenderer _renderer;\n'),
        ('        }\n\n        public unsafe void CopyTo(BufferRange range, int layer, int level, int stride)\n        {\n',
         '        }\n\n        public PinnedSpan<byte> GetDataSliceRange(int firstLayer, int layers, int firstLevel, int levels)\n        {\n            if (_renderer.IsGpuThread())\n            {\n                ITexture currentBase = Volatile.Read(ref Base);\n                if (currentBase != null && currentBase is not ISliceRangeReadableTexture)\n                {\n                    return default;\n                }\n\n                PinnedSpan<byte> result = default;\n                Exception error = null;\n                bool supported = false;\n\n                _renderer.BackgroundContextAction(() =>\n                {\n                    if (Base is ISliceRangeReadableTexture reader)\n                    {\n                        supported = true;\n                        try\n                        {\n                            result = reader.GetDataSliceRange(firstLayer, layers, firstLevel, levels);\n                        }\n                        catch (Exception ex)\n                        {\n                            error = ex;\n                        }\n                    }\n                });\n\n                if (error != null)\n                {\n                    ExceptionDispatchInfo.Capture(error).Throw();\n                }\n\n                return supported ? result : default;\n            }\n            else\n            {\n                ThreadedHelpers.SpinUntilNonNull(ref Base, _renderer);\n\n                return Base is ISliceRangeReadableTexture reader\n                    ? reader.GetDataSliceRange(firstLayer, layers, firstLevel, levels)\n                    : default;\n            }\n        }\n\n        public unsafe void CopyTo(BufferRange range, int layer, int level, int stride)\n        {\n'),
    ),
    'src/Ryujinx.Graphics.GAL/Multithreading/Resources/ThreadedTextureArray.cs': (
        ('        internal ISampler[] SingleSamplersScratch;\n        public ITextureArray Base;\n\n        public ThreadedTextureArray(ThreadedRenderer renderer)\n',
         '        internal ISampler[] SingleSamplersScratch;\n        public ITextureArray Base;\n\n        public bool IsBound => System.Threading.Volatile.Read(ref Base)?.IsBound ?? false;\n\n        public ThreadedTextureArray(ThreadedRenderer renderer)\n'),
    ),
}


def apply(source):
    for rel, digest in BASELINE.items():
        actual = hashlib.sha256((source / rel).read_bytes()).hexdigest()
        assert actual == digest, (rel, actual, digest)
    touched = []
    for rel, pairs in PATCHES.items():
        path = source / rel
        for old, new in pairs:
            once(path, old, new)
        touched.append(path)
    return touched
