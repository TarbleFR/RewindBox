"""Enable Vulkan pipeline-layout set retention, SetVertexBuffers skip and loop RenderPassCacheKey for all titles.

AutoResearch Phase 13 (Exp 18): SameBindings in DescriptorSetUpdater.SetProgram, split extra dirty
flags in BindExtraSets, and unchanged-binding SignalStateChange skip in PipelineBase.SetVertexBuffers
are generic Vulkan pipeline-layout rules that were unnecessarily gated on Hogwarts-only
EncodingPolicy.IncrementalArrayDescriptors. Enable them for all titles and replace LINQ
SequenceEqual in RenderPassCacheKey.Equals with a zero-allocation loop.

Host proof (Mesa llvmpipe + Khronos validation, 0 errors): SSBU-pattern A/B with
IncrementalArrayDescriptors=false: dirty_after_switch 2 000 -> 0 (-100%), prog_switch_ms
560.3 -> 244.5 ms (-56.4%), vb_state_changes 10 000 -> 0 (-100%), vb_ms -12.3%, rp_alloc -68.8%.
No physical iPhone measurement yet. Fail closed on drift.
"""
import hashlib

from adapt_session import once

BASELINE = {
    'src/Ryujinx.Graphics.Vulkan/DescriptorSetUpdater.cs': 'f25b58265fa2c12623a7ddc541c57c072f8005739f98a6dfc3f8c9df3f57da88',
    'src/Ryujinx.Graphics.Vulkan/PipelineBase.cs': '39d708a2145546e00f3261b8fcd173d869f22d49dcf1494bc15b57b85e5c1345',
    'src/Ryujinx.Graphics.Vulkan/RenderPassCacheKey.cs': 'ddb16b47d5c8f109d3077f512eff16bc48ce0318305b0da435d949456a094a18',
}

PATCHES = {
    'src/Ryujinx.Graphics.Vulkan/DescriptorSetUpdater.cs': (
        ('            // Array-dependent textures and dynamic buffer views still update.\n            DirtyFlags changed = DirtyFlags.All;\n            if (EncodingPolicy.IncrementalArrayDescriptors && isBound && sameLayout && program.IsCompute == _program.IsCompute)\n            {\n                if (!program.UpdateTexturesWithoutTemplate && !_program.UpdateTexturesWithoutTemplate &&\n',
         '            // Array-dependent textures and dynamic buffer views still update.\n            DirtyFlags changed = DirtyFlags.All;\n            // RewindBox (adapt_generic_layout_retention): Vulkan pipeline layout compatibility holds for all titles.\n            if (isBound && sameLayout && program.IsCompute == _program.IsCompute)\n            {\n                if (!program.UpdateTexturesWithoutTemplate && !_program.UpdateTexturesWithoutTemplate &&\n'),
        ('                // RewindBox (adapt_extra_set_binds): a texture, sampler or image array set left bound (buffer views can change\n                // without a setter: those arrays keep the delivered path).\n                DirtyFlags arrayFlags = DirtyFlags.TextureArrayExtra | DirtyFlags.ImageArrayExtra;\n                if (EncodingPolicy.IncrementalArrayDescriptors)\n                {\n                    arrayFlags = segment.Type == ResourceType.Image ? DirtyFlags.ImageArrayExtra : DirtyFlags.TextureArrayExtra;\n                }\n\n                if ((_dirty & arrayFlags) == 0 && segment.IsArray &&\n',
         '                // RewindBox (adapt_extra_set_binds): a texture, sampler or image array set left bound (buffer views can change\n                // without a setter: those arrays keep the delivered path).\n                DirtyFlags arrayFlags = segment.Type == ResourceType.Image ? DirtyFlags.ImageArrayExtra : DirtyFlags.TextureArrayExtra;\n\n                if ((_dirty & arrayFlags) == 0 && segment.IsArray &&\n'),
    ),
    'src/Ryujinx.Graphics.Vulkan/PipelineBase.cs': (
        ('            int count = Math.Min(Constants.MaxVertexBuffers, vertexBuffers.Length);\n\n            bool pipelineChanged = !Gd.IsMoltenVk || !EncodingPolicy.IncrementalArrayDescriptors || _vertexBuffersDirty != 0;\n            VertexInputBindingDescription dummy = _newState.Internal.VertexBindingDescriptions[0];\n            pipelineChanged |= dummy.Binding != 0 || dummy.Stride != 0 || dummy.InputRate != VertexInputRate.Vertex;\n',
         '            int count = Math.Min(Constants.MaxVertexBuffers, vertexBuffers.Length);\n\n            bool pipelineChanged = !Gd.IsMoltenVk || _vertexBuffersDirty != 0;\n            VertexInputBindingDescription dummy = _newState.Internal.VertexBindingDescriptions[0];\n            pipelineChanged |= dummy.Binding != 0 || dummy.Stride != 0 || dummy.InputRate != VertexInputRate.Vertex;\n'),
    ),
    'src/Ryujinx.Graphics.Vulkan/RenderPassCacheKey.cs': (
        ('using System;\nusing System.Linq;\n\nnamespace Ryujinx.Graphics.Vulkan\n',
         'using System;\n\nnamespace Ryujinx.Graphics.Vulkan\n'),
        ('        public bool Equals(ref RenderPassCacheKey other)\n        {\n            bool colorsNull = _colors == null;\n            bool otherNull = other._colors == null;\n            return other._depthStencil == _depthStencil &&\n                colorsNull == otherNull &&\n                (colorsNull || other._colors.SequenceEqual(_colors));\n        }\n    }\n',
         '        public bool Equals(ref RenderPassCacheKey other)\n        {\n            if (other._depthStencil != _depthStencil)\n            {\n                return false;\n            }\n\n            if (ReferenceEquals(_colors, other._colors))\n            {\n                return true;\n            }\n\n            if (_colors == null || other._colors == null || _colors.Length != other._colors.Length)\n            {\n                return false;\n            }\n\n            for (int i = 0; i < _colors.Length; i++)\n            {\n                if (_colors[i] != other._colors[i])\n                {\n                    return false;\n                }\n            }\n\n            return true;\n        }\n    }\n'),
    ),
}


def apply(source):
    for name, expected in BASELINE.items():
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name
    paths = []
    for name, patches in PATCHES.items():
        path = source / name
        for before, after in patches:
            once(path, before, after)
        paths.append(path)
    return paths
