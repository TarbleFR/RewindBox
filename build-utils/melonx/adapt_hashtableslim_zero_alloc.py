"""Shrink HashTableSlim initial buckets to 4 and add TryPopValue for zero-alloc RenderPassHolder/TextureView disposal.

AutoResearch Phase 15 (Axes 3, 4): start HashTableSlim at 4 buckets instead of 16 and drain RenderPassHolder
framebuffers and TextureView render passes via TryPopValue without Values.ToArray() allocations.
Host proxy: P3 HashTableSlim bytes -75%, zero-alloc dispose. No physical iPhone claim. Fail closed on drift.
"""
import hashlib

from adapt_session import once

BASELINE = {
    'src/Ryujinx.Graphics.Vulkan/HashTableSlim.cs': 'e9fb1db8eac79c9aa8d16eafd4ff6b09f0b555197fad197d71c7adc1140fe624',
    'src/Ryujinx.Graphics.Vulkan/RenderPassHolder.cs': 'a3b2cdb55d2a22ca1aa6564b6e3220cc8c7c7b360353eadfca3c247a3d5040d6',
    'src/Ryujinx.Graphics.Vulkan/TextureView.cs': '73abbf71f75b3ce493625b4015af7000e46146ec6e2ddfb9cf8ae46647c665f4',
}

PATCHES = {
    'src/Ryujinx.Graphics.Vulkan/HashTableSlim.cs': (
        ('    class HashTableSlim<TKey, TValue> where TKey : IRefEquatable<TKey>\n    {\n        private const int InitialBuckets = 16; // Must be power of 2.\n        private const int EntriesPerBucket = 8;\n\n',
         '    class HashTableSlim<TKey, TValue> where TKey : IRefEquatable<TKey>\n    {\n        private const int InitialBuckets = 4; // Must be power of 2.\n        private const int EntriesPerBucket = 8;\n\n'),
        ('        private Bucket[] _hashTable = new Bucket[InitialBuckets];\n        private int _count;\n\n        public IEnumerable<TKey> Keys\n',
         '        private Bucket[] _hashTable = new Bucket[InitialBuckets];\n        private int _count;\n\n        public int Count => _count;\n\n        public bool TryPopValue(out TValue value)\n        {\n            if (_count == 0)\n            {\n                value = default;\n                return false;\n            }\n\n            Bucket[] table = _hashTable;\n            for (int i = 0; i < table.Length; i++)\n            {\n                ref Bucket bucket = ref table[i];\n                int len = bucket.Length;\n                if (len > 0)\n                {\n                    int last = len - 1;\n                    value = bucket.Entries[last].Value;\n                    bucket.Entries[last] = default;\n                    bucket.Length = last;\n                    _count--;\n                    return true;\n                }\n            }\n\n            value = default;\n            return false;\n        }\n\n        public IEnumerable<TKey> Keys\n'),
    ),
    'src/Ryujinx.Graphics.Vulkan/RenderPassHolder.cs': (
        ('            // Dispose all framebuffers.\n\n            foreach (Auto<DisposableFramebuffer> fb in _framebuffers.Values)\n            {\n                fb.Dispose();\n',
         '            // Dispose all framebuffers.\n\n            while (_framebuffers.TryPopValue(out Auto<DisposableFramebuffer> fb))\n            {\n                fb.Dispose();\n'),
    ),
    'src/Ryujinx.Graphics.Vulkan/TextureView.cs': (
        ('                    if (_renderPasses != null)\n                    {\n                        RenderPassHolder[] renderPasses = _renderPasses.Values.ToArray();\n\n                        foreach (RenderPassHolder pass in renderPasses)\n                        {\n                            pass.Dispose();\n',
         '                    if (_renderPasses != null)\n                    {\n                        while (_renderPasses.TryPopValue(out RenderPassHolder pass))\n                        {\n                            pass.Dispose();\n'),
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
