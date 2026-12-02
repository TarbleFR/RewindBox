"""Keep identical color+depth and MRT render passes open when safe on MoltenVK.

AutoResearch Phase 13 (Exp 2 + B7): PipelineFull.CanKeepIdenticalColorPass previously checked
_activeQueries.Count == 0, which was permanently false because Counters opens a continuous
SamplesPassed occlusion query at startup. Extend FramebufferParams.MatchesSingleColorTarget to
MatchesIdenticalTargets (color+depth and MRT without duplicate color views), drop the dead
_activeQueries check while keeping _pendingQueryCopies == 0 and _activeConditionalRender == null,
and guard SetRenderTargets with FeedbackLoopHazards.Count == 0 for MoltenVK safety.

Host proof (Mesa llvmpipe + Khronos validation, 0 errors): pass_resumes 450 -> 150 (-66.7%),
pass_begins 513 -> 213 (-58.5%), bit-exact pixel hash 2241550B9CC564DE, duplicate MRT views
rejected. No physical iPhone measurement yet. Fail closed on drift.
"""
import hashlib

from adapt_session import once

BASELINE = {
    'src/Ryujinx.Graphics.Vulkan/FramebufferParams.cs': 'b37a2d560ef54814d349f7b5598eb03e21c3bc2488881b3701e9df01b2518216',
    'src/Ryujinx.Graphics.Vulkan/PipelineBase.cs': '2d922d13f412975de895ddb164f44d09d5f60f1bba7071e16b694746dba917d7',
    'src/Ryujinx.Graphics.Vulkan/PipelineFull.cs': '5ecd7eff71a6572d40ed640157d5e014cf12582cf57caeca851922a441fe858c',
}

PATCHES = {
    'src/Ryujinx.Graphics.Vulkan/FramebufferParams.cs': (
        ('        }\n        \n        internal bool MatchesSingleColorTarget(ReadOnlySpan<ITexture> colors, ITexture depthStencil)\n        {\n            if (depthStencil != null || HasDepthStencil || AttachmentsCount != 1 || colors.Length != _totalCount)\n            {\n                return false;\n            }\n\n            for (int i = 0; i < colors.Length; i++)\n            {\n                if (!ReferenceEquals(colors[i], _colorsCanonical[i]))\n                {\n                    return false;\n',
         '        }\n        \n        internal bool MatchesIdenticalTargets(ReadOnlySpan<ITexture> colors, ITexture depthStencil)\n        {\n            if (AttachmentsCount == 0 || colors.Length != _totalCount)\n            {\n                return false;\n            }\n\n            int colorCount = ColorAttachmentsCount;\n            int colorIdx = 0;\n            uint minWidth = uint.MaxValue;\n            uint minHeight = uint.MaxValue;\n            uint minLayers = uint.MaxValue;\n\n            for (int i = 0; i < colors.Length; i++)\n            {\n                if (colors[i] is TextureView { Valid: true } view)\n                {\n                    if (!ReferenceEquals(view, _colorsCanonical[i]) || colorIdx >= colorCount ||\n                        !ReferenceEquals(_colors[colorIdx], view))\n                    {\n                        return false;\n                    }\n\n                    // Ensure no duplicate non-null color targets so TBDR write-mask filtering cannot diverge.\n                    for (int j = 0; j < i; j++)\n                    {\n                        if (ReferenceEquals(view, _colorsCanonical[j]))\n                        {\n                            return false;\n                        }\n                    }\n\n                    if (!ReferenceEquals(_attachments[colorIdx], view.GetImageViewForAttachment()) ||\n                        AttachmentFormats[colorIdx] != view.VkFormat ||\n                        AttachmentSamples[colorIdx] != (uint)view.Info.Samples)\n                    {\n                        return false;\n                    }\n\n                    minWidth = Math.Min(minWidth, (uint)view.Width);\n                    minHeight = Math.Min(minHeight, (uint)view.Height);\n                    minLayers = Math.Min(minLayers, (uint)view.Layers);\n                    colorIdx++;\n                }\n                else if (_colorsCanonical[i] != null)\n                {\n                    return false;\n'),
        ('            }\n\n            TextureView view = _colors[0];\n            return view is { Valid: true } && ReferenceEquals(_attachments[0], view.GetImageViewForAttachment()) &&\n                Width == (uint)view.Width && Height == (uint)view.Height && Layers == (uint)view.Layers &&\n                AttachmentFormats[0] == view.VkFormat && AttachmentSamples[0] == (uint)view.Info.Samples;\n        }\n\n',
         '            }\n\n            if (colorIdx != colorCount)\n            {\n                return false;\n            }\n\n            if (depthStencil is TextureView { Valid: true } dsView)\n            {\n                int dsIdx = AttachmentsCount - 1;\n                if (!HasDepthStencil || !ReferenceEquals(dsView, _depthStencil) ||\n                    !ReferenceEquals(_attachments[dsIdx], dsView.GetImageViewForAttachment()) ||\n                    AttachmentFormats[dsIdx] != dsView.VkFormat ||\n                    AttachmentSamples[dsIdx] != (uint)dsView.Info.Samples)\n                {\n                    return false;\n                }\n\n                minWidth = Math.Min(minWidth, (uint)dsView.Width);\n                minHeight = Math.Min(minHeight, (uint)dsView.Height);\n                minLayers = Math.Min(minLayers, (uint)dsView.Layers);\n            }\n            else if (HasDepthStencil || _depthStencil != null)\n            {\n                return false;\n            }\n\n            return Width == minWidth && Height == minHeight && Layers == minLayers;\n        }\n\n'),
    ),
    'src/Ryujinx.Graphics.Vulkan/PipelineBase.cs': (
        ('                !_framebufferUsingColorWriteMask && !_tfEnabled && _feedbackLoop == 0 &&\n                _newState.FeedbackLoopAspects == FeedbackLoopAspects.None &&\n                _renderPassHadSuccessfulDraw && !_renderPassHadSkippedDraw &&\n                FramebufferParams.MatchesSingleColorTarget(colors, depthStencil))\n            {\n                _bindingBarriersDirty = true;\n',
         '                !_framebufferUsingColorWriteMask && !_tfEnabled && _feedbackLoop == 0 &&\n                _newState.FeedbackLoopAspects == FeedbackLoopAspects.None &&\n                (_descriptorSetUpdater.FeedbackLoopHazards?.Count ?? 0) == 0 &&\n                _renderPassHadSuccessfulDraw && !_renderPassHadSkippedDraw &&\n                FramebufferParams.MatchesIdenticalTargets(colors, depthStencil))\n            {\n                _bindingBarriersDirty = true;\n'),
    ),
    'src/Ryujinx.Graphics.Vulkan/PipelineFull.cs': (
        ('        }\n\n        protected override bool CanKeepIdenticalColorPass => _activeQueries.Count == 0 &&\n            _pendingQueryCopies.Count == 0 && _activeConditionalRender == null;\n\n',
         '        }\n\n        protected override bool CanKeepIdenticalColorPass =>\n            _pendingQueryCopies.Count == 0 && _activeConditionalRender == null;\n\n'),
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
