"""Phase 20 P0 stability fix (E01-E05): remove erroneous DisposeTemplateArray UAF in PipelineLayoutCacheEntry.TrimDescriptorSets (!idle && !pressure), synchronize PipelineLayoutCacheEntry.Dispose template clearing under lock(DescriptorSetLayouts), make DescriptorSetTemplate.Dispose idempotent with IsDisposed guards in DescriptorSetTemplateUpdater, fix DescriptorSetUpdater ImageSetIndex ResourceType.BufferImage check, and defer BufferHolder._pendingGroups/_rangeScratch nulling in Dispose while _uploadDepth > 0."""
from __future__ import annotations

import hashlib

from adapt_session import once

BASELINE = {
    'src/Ryujinx.Graphics.Vulkan/BufferHolder.cs': '4a1b529655d588f1bf9f1e4c7c95f4a3d54d3796333deb525084a53b2ccb1a20',
    'src/Ryujinx.Graphics.Vulkan/DescriptorSetTemplate.cs': 'ac3fc97f521c984394246ed5f8d046251e7c2f27d7eadfeb59869514eed56a82',
    'src/Ryujinx.Graphics.Vulkan/DescriptorSetTemplateUpdater.cs': 'e9365c624a877c2abea03d3ef01f8e2cfc88d7aaa28b82ddf737b92ae60313f0',
    'src/Ryujinx.Graphics.Vulkan/DescriptorSetUpdater.cs': '07aa67e4749683eef2e024c382c30767cf29e482deee661a2b9c68cc9b29eb5e',
    'src/Ryujinx.Graphics.Vulkan/PipelineLayoutCacheEntry.cs': '18dd62f3b4496332ff96500374c6c94df9a2bb39d52059fdd00c0410dda19bd3',
}

PATCHES = {
    'src/Ryujinx.Graphics.Vulkan/BufferHolder.cs': (
        ('                            if (_pendingPageCount > 0)\n                            {\n                                ReleaseAllPendingPages();\n                            }\n                        }\n                        else\n                        {\n',
         '                            if (_pendingPageCount > 0)\n                            {\n                                ReleaseAllPendingPages();\n                                _mirrorCopyCountedOut = true;\n                            }\n\n                            _pendingGroups = null;\n                            _rangeScratch = null;\n                        }\n                        else\n                        {\n'),
        ('                    }\n\n                    Volatile.Write(ref _hasPendingRanges, 0);\n                    _pendingGroups = null;\n                    _rangeScratch = null;\n                }\n            }\n            else\n',
         '                    }\n\n                    Volatile.Write(ref _hasPendingRanges, 0);\n                    if (_uploadDepth == 0)\n                    {\n                        _pendingGroups = null;\n                        _rangeScratch = null;\n                    }\n                }\n            }\n            else\n'),
    ),
    'src/Ryujinx.Graphics.Vulkan/DescriptorSetTemplate.cs': (
        ('            Template = result;\n        }\n\n        public unsafe void Dispose()\n        {\n            _gd.Api.DestroyDescriptorUpdateTemplate(_device, Template, null);\n        }\n    }\n}\n',
         '            Template = result;\n        }\n\n        private int _disposed;\n\n        internal bool IsDisposed => System.Threading.Volatile.Read(ref _disposed) != 0;\n\n        public unsafe void Dispose()\n        {\n            if (System.Threading.Interlocked.Exchange(ref _disposed, 1) == 0 && Template.Handle != 0)\n            {\n                _gd.Api.DestroyDescriptorUpdateTemplate(_device, Template, null);\n            }\n        }\n    }\n}\n'),
    ),
    'src/Ryujinx.Graphics.Vulkan/DescriptorSetTemplateUpdater.cs': (
        ('\n        public DescriptorSetTemplateWriter Begin(DescriptorSetTemplate template)\n        {\n            _activeTemplate = template;\n\n            EnsureSize(template.Size);\n',
         '\n        public DescriptorSetTemplateWriter Begin(DescriptorSetTemplate template)\n        {\n            if (template == null || template.IsDisposed || template.Template.Handle == 0)\n            {\n                throw new ObjectDisposedException(nameof(DescriptorSetTemplate));\n            }\n\n            _activeTemplate = template;\n\n            EnsureSize(template.Size);\n'),
        ('\n        public void Commit(VulkanRenderer gd, Device device, DescriptorSet set)\n        {\n            gd.Api.UpdateDescriptorSetWithTemplate(device, set, _activeTemplate.Template, _data.Pointer);\n        }\n\n        public void CommitPushDescriptor(VulkanRenderer gd, CommandBufferScoped cbs, DescriptorSetTemplate template, PipelineLayout layout)\n        {\n            gd.PushDescriptorApi.CmdPushDescriptorSetWithTemplate(cbs.CommandBuffer, template.Template, layout, 0, _data.Pointer);\n        }\n\n',
         '\n        public void Commit(VulkanRenderer gd, Device device, DescriptorSet set)\n        {\n            DescriptorSetTemplate template = _activeTemplate;\n            if (template == null || template.IsDisposed || template.Template.Handle == 0)\n            {\n                throw new ObjectDisposedException(nameof(DescriptorSetTemplate));\n            }\n\n            gd.Api.UpdateDescriptorSetWithTemplate(device, set, template.Template, _data.Pointer);\n        }\n\n        public void CommitPushDescriptor(VulkanRenderer gd, CommandBufferScoped cbs, DescriptorSetTemplate template, PipelineLayout layout)\n        {\n            if (template == null || template.IsDisposed || template.Template.Handle == 0)\n            {\n                throw new ObjectDisposedException(nameof(DescriptorSetTemplate));\n            }\n\n            gd.PushDescriptorApi.CmdPushDescriptorSetWithTemplate(cbs.CommandBuffer, template.Template, layout, 0, _data.Pointer);\n        }\n\n'),
    ),
    'src/Ryujinx.Graphics.Vulkan/DescriptorSetUpdater.cs': (
        ('                    else\n                    {\n                        crossCbEligible = false;\n                        if (segment.Type != ResourceType.BufferTexture)\n                        {\n                            _imageArrayRefs[binding].Array.PushImageInfos(_gd, cbs, _dummyTexture, ref tu);\n                        }\n',
         '                    else\n                    {\n                        crossCbEligible = false;\n                        if (segment.Type != ResourceType.BufferImage)\n                        {\n                            _imageArrayRefs[binding].Array.PushImageInfos(_gd, cbs, _dummyTexture, ref tu);\n                        }\n'),
    ),
    'src/Ryujinx.Graphics.Vulkan/PipelineLayoutCacheEntry.cs': (
        ('            // active layouts. Idle layouts still release all sets and retire their pools.\n            if (!idle && !pressure)\n            {\n                lock (DescriptorSetLayouts)\n                {\n                    DisposeTemplateArray(_sharedTemplates0);\n                    _sharedTemplates0 = null;\n                    _sharedTemplatesKey0 = null;\n\n                    if (_sharedTemplatesOverflow != null)\n                    {\n                        for (int i = 0; i < _sharedTemplatesOverflow.Count; i++)\n                        {\n                            DisposeTemplateArray(_sharedTemplatesOverflow[i].Templates);\n                        }\n\n                        _sharedTemplatesOverflow.Clear();\n                        _sharedTemplatesOverflow = null;\n                    }\n                }\n\n\n                if (_dsCache != null)\n                {\n                    _slotPeak ??= new int[CommandBufferPool.MaxCommandBuffers * sets];\n',
         '            // active layouts. Idle layouts still release all sets and retire their pools.\n            if (!idle && !pressure)\n            {\n                if (_dsCache != null)\n                {\n                    _slotPeak ??= new int[CommandBufferPool.MaxCommandBuffers * sets];\n'),
        ('\n        protected virtual unsafe void Dispose(bool disposing)\n        {\n            if (disposing && !_disposed)\n            {\n                _disposed = true;\n                if (_pdTemplates != null)\n                {\n                    foreach (DescriptorSetTemplate template in _pdTemplates.Values)\n                    {\n                        template.Dispose();\n                    }\n                }\n\n                if (_dsCache != null)\n                {\n',
         '\n        protected virtual unsafe void Dispose(bool disposing)\n        {\n            if (!disposing)\n            {\n                return;\n            }\n\n            DescriptorSetTemplate[] sharedTemplates0;\n            List<(ResourceBindingSegment[][] Segments, byte Flags, DescriptorSetTemplate[] Templates)> sharedTemplatesOverflow;\n\n            lock (DescriptorSetLayouts)\n            {\n                if (_disposed)\n                {\n                    return;\n                }\n\n                _disposed = true;\n                sharedTemplates0 = _sharedTemplates0;\n                sharedTemplatesOverflow = _sharedTemplatesOverflow;\n                System.Threading.Volatile.Write(ref _sharedTemplates0, null);\n                _sharedTemplatesKey0 = null;\n                _sharedTemplatesFlags0 = 0;\n                _sharedTemplatesOverflow = null;\n            }\n\n            DisposeTemplateArray(sharedTemplates0);\n\n            if (sharedTemplatesOverflow != null)\n            {\n                for (int i = 0; i < sharedTemplatesOverflow.Count; i++)\n                {\n                    DisposeTemplateArray(sharedTemplatesOverflow[i].Templates);\n                }\n\n                sharedTemplatesOverflow.Clear();\n            }\n\n            {\n                if (_pdTemplates != null)\n                {\n                    foreach (DescriptorSetTemplate template in _pdTemplates.Values)\n                    {\n                        template.Dispose();\n                    }\n\n                    _pdTemplates.Clear();\n                }\n\n                _lastPdTemplate = null;\n\n                if (_dsCache != null)\n                {\n'),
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
