"""Standalone correctness fixes ported cleanly onto Phase 12 (f32131dc1).

1. Gpu/Engine/Threed/ComputeDraw/VtgAsComputeState.cs:
   Route RunFragment's index buffer override through _channel.BufferManager.SetIndexBuffer so
   BufferManager._indexBufferDirty stays synchronized even if a non-indexed draw intervenes.
2. Gpu/Image/TextureBindingsArrayCache.cs + TextureManager.cs:
   Separate Graphics vs Compute banks in ExtraArrayBindingTable (hardening Phase 8
   adapt_array_bind_dedup), clear the slot when array == null, and clear the dedup table on
   TextureManager.CommitComputeBindings (before/after RebindHost) and TextureManager.Rebind().
3. Vulkan/PipelineBase.cs:
   - Call DynamicState.ForceAllDirty() at constructor end so CB #0 initializes all dynamic state
     including vkCmdSetAttachmentFeedbackLoopEnableEXT (fixes VUID-vkCmdDraw-None-08877).
   - Clear stale _vertexBuffers[i + 1] (preserving AttributeScalarAlignment) and its dirty bit
     when a non-null handle resolves to vb == null in SetVertexBuffers.
4. Vulkan/VertexBufferUpdater.cs:
   Allocate Constants.MaxVertexBuffers + 1 (33) slots matching PipelineBase._vertexBuffers and
   flush if _count reaches _buffers.Length, preventing index-32 unmanaged NativeArray OOB writes.
"""
from __future__ import annotations

import hashlib

from adapt_session import once

BASELINE = {
    'src/Ryujinx.Graphics.Gpu/Engine/Threed/ComputeDraw/VtgAsComputeState.cs': '4e3c7f9c28186c0870c2a08e2c10d50ea377c51c86f3463e5fada717e00f271b',
    'src/Ryujinx.Graphics.Gpu/Image/TextureBindingsArrayCache.cs': 'd66f60a8b933e4d86fcc9a7da52df28633e60400f7ad882063a0ccef56a51a8a',
    'src/Ryujinx.Graphics.Gpu/Image/TextureManager.cs': 'ad928cf3f4da86d89f39c76c829b03d716b049a50b47b59a11b743c3e2151f38',
    'src/Ryujinx.Graphics.Vulkan/PipelineBase.cs': '2d922d13f412975de895ddb164f44d09d5f60f1bba7071e16b694746dba917d7',
    'src/Ryujinx.Graphics.Vulkan/VertexBufferUpdater.cs': '77237735f4fa16cc5df131515596cd0bf501a0ed6f41b7d4ea25fe1d7d08c0d7',
}

PATCHES = {
    'src/Ryujinx.Graphics.Gpu/Engine/Threed/ComputeDraw/VtgAsComputeState.cs': (
        (
            '                _context.Renderer.Pipeline.SetProgram(_vertexPassthroughProgram);\n'
            '                _context.Renderer.Pipeline.SetIndexBuffer(indexBuffer, IndexType.UInt);\n'
            '                _context.Renderer.Pipeline.SetStorageBuffers([new BufferAssignment(vertexDataBinding, vertexBuffer)]);\n',
            '                _context.Renderer.Pipeline.SetProgram(_vertexPassthroughProgram);\n'
            '                _channel.BufferManager.SetIndexBuffer(indexBuffer, IndexType.UInt);\n'
            '                _context.Renderer.Pipeline.SetStorageBuffers([new BufferAssignment(vertexDataBinding, vertexBuffer)]);\n',
        ),
    ),
    'src/Ryujinx.Graphics.Gpu/Image/TextureBindingsArrayCache.cs': (
        (
            '    sealed class ExtraArrayBindingTable\n'
            '    {\n'
            '        private readonly object[][] _arrays = { new object[16], new object[16] };\n'
            '        private readonly int[][] _stages = { new int[16], new int[16] };\n'
            '\n'
            '        public bool ShouldSend(bool image, int set, ShaderStage stage, object array)\n'
            '        {\n'
            '            if (!ArrayBindDedupPolicy.Enabled || (uint)set >= 16 || array == null)\n'
            '            {\n'
            '                return true;\n'
            '            }\n'
            '\n'
            '            int kind = image ? 1 : 0;\n'
            '\n'
            '            if (ReferenceEquals(_arrays[kind][set], array) && _stages[kind][set] == (int)stage + 1)\n'
            '            {\n'
            '                return false;\n'
            '            }\n'
            '\n'
            '            _arrays[kind][set] = array;\n'
            '            _stages[kind][set] = (int)stage + 1;\n'
            '\n'
            '            return true;\n'
            '        }\n'
            '    }\n',
            '    sealed class ExtraArrayBindingTable\n'
            '    {\n'
            '        private readonly object[][] _arrays = { new object[16], new object[16], new object[16], new object[16] };\n'
            '        private readonly int[][] _stages = { new int[16], new int[16], new int[16], new int[16] };\n'
            '\n'
            '        public bool ShouldSend(bool image, int set, ShaderStage stage, object array)\n'
            '        {\n'
            '            if (!ArrayBindDedupPolicy.Enabled || (uint)set >= 16)\n'
            '            {\n'
            '                return true;\n'
            '            }\n'
            '\n'
            '            int kind = (stage == ShaderStage.Compute ? 2 : 0) | (image ? 1 : 0);\n'
            '\n'
            '            if (array == null)\n'
            '            {\n'
            '                _arrays[kind][set] = null;\n'
            '                _stages[kind][set] = 0;\n'
            '                return true;\n'
            '            }\n'
            '\n'
            '            if (ReferenceEquals(_arrays[kind][set], array) && _stages[kind][set] == (int)stage + 1)\n'
            '            {\n'
            '                return false;\n'
            '            }\n'
            '\n'
            '            _arrays[kind][set] = array;\n'
            '            _stages[kind][set] = (int)stage + 1;\n'
            '\n'
            '            return true;\n'
            '        }\n'
            '\n'
            '        public void Clear()\n'
            '        {\n'
            '            for (int i = 0; i < _arrays.Length; i++)\n'
            '            {\n'
            '                Array.Clear(_arrays[i]);\n'
            '                Array.Clear(_stages[i]);\n'
            '            }\n'
            '        }\n'
            '    }\n',
        ),
    ),
    'src/Ryujinx.Graphics.Gpu/Image/TextureManager.cs': (
        (
            '            _cpBindingsManager.RebindHost();\n'
            '            bool result = _cpBindingsManager.CommitBindings(specState);\n'
            '            _gpBindingsManager.RebindHost();\n',
            '            _cpBindingsManager.RebindHost();\n'
            '            _context.ExtraArrayBindings.Clear();\n'
            '            bool result = _cpBindingsManager.CommitBindings(specState);\n'
            '            _gpBindingsManager.RebindHost();\n'
            '            _context.ExtraArrayBindings.Clear();\n',
        ),
        (
            '        public void Rebind()\n'
            '        {\n'
            '            _gpBindingsManager.Rebind();\n',
            '        public void Rebind()\n'
            '        {\n'
            '            _gpBindingsManager.Rebind();\n'
            '            _context.ExtraArrayBindings.Clear();\n',
        ),
    ),
    'src/Ryujinx.Graphics.Vulkan/PipelineBase.cs': (
        (
            '            if (_dynamicDepthStencilCull)\n'
            '            {\n'
            '                _newState.ClearDynamicDepthStencilCull();\n'
            '                _dynamicDirty = DynamicAll;\n'
            '            }\n'
            '        }\n',
            '            if (_dynamicDepthStencilCull)\n'
            '            {\n'
            '                _newState.ClearDynamicDepthStencilCull();\n'
            '                _dynamicDirty = DynamicAll;\n'
            '            }\n'
            '\n'
            '            DynamicState.ForceAllDirty();\n'
            '        }\n',
        ),
        (
            '                        buffer.AttributeScalarAlignment = oldScalarAlign;\n'
            '                    }\n'
            '                }\n'
            '            }\n'
            '\n'
            '            _vertexBufferUpdater.Commit(Cbs);\n',
            '                        buffer.AttributeScalarAlignment = oldScalarAlign;\n'
            '                    }\n'
            '                    else\n'
            '                    {\n'
            '                        int binding = i + 1;\n'
            '                        ref VertexBufferState stale = ref _vertexBuffers[binding];\n'
            '                        int oldScalarAlign = stale.AttributeScalarAlignment;\n'
            '                        stale.Dispose();\n'
            '                        stale = default;\n'
            '                        stale.AttributeScalarAlignment = oldScalarAlign;\n'
            '                        _vertexBuffersDirty &= ~(1UL << binding);\n'
            '                    }\n'
            '                }\n'
            '            }\n'
            '\n'
            '            _vertexBufferUpdater.Commit(Cbs);\n',
        ),
    ),
    'src/Ryujinx.Graphics.Vulkan/VertexBufferUpdater.cs': (
        (
            '            _buffers = new NativeArray<VkBuffer>(Constants.MaxVertexBuffers);\n'
            '            _offsets = new NativeArray<ulong>(Constants.MaxVertexBuffers);\n'
            '            _sizes = new NativeArray<ulong>(Constants.MaxVertexBuffers);\n'
            '            _strides = new NativeArray<ulong>(Constants.MaxVertexBuffers);\n',
            '            _buffers = new NativeArray<VkBuffer>(Constants.MaxVertexBuffers + 1);\n'
            '            _offsets = new NativeArray<ulong>(Constants.MaxVertexBuffers + 1);\n'
            '            _sizes = new NativeArray<ulong>(Constants.MaxVertexBuffers + 1);\n'
            '            _strides = new NativeArray<ulong>(Constants.MaxVertexBuffers + 1);\n',
        ),
        (
            '            else if (_baseBinding + _count != binding)\n'
            '            {\n'
            '                Commit(cbs);\n'
            '                _baseBinding = binding;\n'
            '            }\n',
            '            else if (_baseBinding + _count != binding || _count >= (uint)_buffers.Length)\n'
            '            {\n'
            '                Commit(cbs);\n'
            '                _baseBinding = binding;\n'
            '            }\n',
        ),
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
