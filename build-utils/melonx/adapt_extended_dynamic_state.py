"""Hogwarts Legacy: cull mode, front face, depth and stencil test states are dynamic, so they no longer make pipelines.

IPA 858 (private journals, Hogwarts Legacy, pid 6707, Core ad4bc65a; counts and durations only). The variant-cause line
of the session: 22 states new to their program in play, 18 of them (3 920 ms of creation) differ from the closest state
their program had only in cull mode, depth write, depth compare or stencil (cull 2, depth write 2, depth compare 4,
stencil 11); 16 were compiled for a skipped draw (the draw left a hole for those frames), 6 were created by a draw that
waited for them. In IPA 857 (phase 6), 30 of the 43 new states in play were the same kind (2.4 s); the phase 6 record
kept this port for the case where late creations persisted after phase 5, which they did. A draw that needs one of those
pipelines in a target the frame does not regenerate waits for it without bound (adapt_async_regenerated_targets): the
858 freeze of 6.1 s has the render thread in WaitForPipelineAtDraw while the compile thread waits for Metal.

Metal does not keep these states in a render pipeline state either: cull mode and winding are render encoder state, depth
and stencil a separate MTLDepthStencilState. MoltenVK implements VK_EXT_extended_dynamic_state with them; the extension
is already enabled at device creation (VulkanInitialization, feature extendedDynamicState) and used for the vertex
binding stride. Vulkan: a dynamic state persists across pipeline binds while every bound pipeline declares it dynamic,
and is undefined at the start of each command buffer.

Change, under one predicate (VulkanRenderer.DynamicDepthStencilCull = EncodingPolicy.ExtendedDynamicState and the
extension's capability and entry points, fixed at device creation before any pipeline exists):
- PipelineState: every graphics pipeline declares CULL_MODE, FRONT_FACE, DEPTH_TEST_ENABLE, DEPTH_WRITE_ENABLE,
  DEPTH_COMPARE_OP, STENCIL_TEST_ENABLE and STENCIL_OP dynamic (the one creation path, CreateGraphicsPipeline, also gives
  its create info to TryCreateFromMainCache). Their key bits (Id6 24-52, 56, 58, 59, 61) stay 0 in every key:
  ClearDynamicDepthStencilCull. Depth bounds stays static and off, the topology and primitive restart stay in the key.
- PipelineBase holds the live values, set by SetDepthTest, SetFaceCulling, SetFrontFace and SetStencilTest instead of
  the key (no state change: the pipeline does not change), recorded through the EXT entry points (the device is Vulkan
  1.2) by the next draw when changed (PrepareGraphicsDraw, with the other dynamic states, before the bind), and in every
  command buffer (SignalCommandBufferChange, also reached by PipelineFull.Restore after a helper draw; the constructor
  marks them for the first one).
- Every key producer leaves the bits at 0 under the same predicate: the draws' state (never written), the warm-ups and
  initial keys (PipelineConverter.ToVulkanPipelineState) and the variant journal's replays (ShaderCollection.Schedule:
  older records that differed only in these states now name one key; the second finds it built or queued and is
  skipped, as any duplicate). The journal's schema, its other fields and its expiry are unchanged.
- PipelineBase.UpdatePassDepthStencil reads the live values (depth/stencil writes of the pass, feedback loop decision);
  DrawTexture forces and restores them through the dynamic state.
Not changed: every other title (the key and the pipelines as delivered), stencil masks and reference (dynamic already),
depth bias, blend, viewports, vertex input, attachments, the helper shaders (they use PipelineBase's setters).

EncodingPolicy.ExtendedDynamicState, graphics key "extendedDynamicState" (true by default, Hogwarts Legacy only); false
gives the previous keys and pipelines on the same binary.

Expected on the device (not measured): the variant-cause line shows no state that differs only in cull, depth or stencil;
fewer states new in play, fewer skipped draws and compile waits in exploration and after actions; the main pipeline cache
gains a few entries in the first session (the create info changes; MoltenVK's shader conversion and the Metal library
cache are unchanged). Refuted if a surface is culled, hidden or drawn through when the previous binary did not do it
(shadows, decals, masked interface, stencil effects), or if the variant-cause line still shows those groups. Rollback:
"extendedDynamicState": false, or drop the adapter from prepare_embedded.py and the plan. Fail closed on drift.
"""
import hashlib

from adapt_session import once

STATE = 'src/Ryujinx.Graphics.Vulkan/PipelineState.cs'
PIPELINE = 'src/Ryujinx.Graphics.Vulkan/PipelineBase.cs'
CONVERTER = 'src/Ryujinx.Graphics.Vulkan/PipelineConverter.cs'
SHADERS = 'src/Ryujinx.Graphics.Vulkan/ShaderCollection.cs'
RENDERER = 'src/Ryujinx.Graphics.Vulkan/VulkanRenderer.cs'
LIBRARY = 'src/Ryujinx.Library/Library.cs'
# The final preparation of Claude ad4bc65a (with adapt_array_reference_leases): the files as the earlier adapters leave them.
BASELINE = {
    STATE: '181e877d60df1a2c919e9cc855c9c36618e46896ec1b8f84685d7efc4ca0a8fa',
    PIPELINE: 'c800c2527cb78f6fd281bee6d79bffbf23c0ae7f485a6aae940c2ecb8a076b1a',
    CONVERTER: '7bbef29deaed820aaa81b220557677c93130a8c3ede0ef04fb87b1453ada9c97',
    SHADERS: 'fd775d9f7a7234c9e7f3d09ea6191456f349c59a0924bca8fa825215c7d414b2',
    RENDERER: '55ae806d5f2ff5edf51ac4a3de4d146bfee4c43c78650efbe4b5dfbfae0597c1',
    LIBRARY: '14377cadfa72edeb868074bfd28497f7d0c8e85c5a26997b0d8c4fdb55f933ea',
}

STATE_COUNT_OLD = '''        private const int MaxDynamicStatesCount = 9;

        public PipelineUid Internal;
'''
STATE_COUNT_NEW = '''        // RewindBox (adapt_extended_dynamic_state): 7 always, the vertex binding stride, the feedback loop, 7 depth, stencil
        // and cull states.
        private const int MaxDynamicStatesCount = 16;

        public PipelineUid Internal;

        // RewindBox (adapt_extended_dynamic_state): under VulkanRenderer.DynamicDepthStencilCull the cull mode, front face,
        // depth test, write and compare operation, stencil test and the eight stencil operations are set at draw time
        // (PipelineBase) and stay 0 in every key (None, counter-clockwise, off, Never, Keep: valid static values),
        // so states that differ only in them share one pipeline. Id6 bits 24-52 (depth compare, stencil operations, cull
        // mode), 56 (front face), 58-59 (depth test and write) and 61 (stencil test); depth bounds (60) is always off.
        internal const ulong DynamicDepthStencilCullBits = 0x2D1F_FFFF_FF00_0000UL;

        internal void ClearDynamicDepthStencilCull()
        {
            Internal.Id6 &= ~DynamicDepthStencilCullBits;
        }
'''

STATE_DYNAMIC_OLD = '''                if (supportsExtDynamicState)
                {
                    dynamicStates[dynamicStatesCount++] = DynamicState.VertexInputBindingStrideExt;
                }
'''
STATE_DYNAMIC_NEW = '''                if (supportsExtDynamicState)
                {
                    dynamicStates[dynamicStatesCount++] = DynamicState.VertexInputBindingStrideExt;
                }

                // RewindBox (adapt_extended_dynamic_state): set at draw time by PipelineBase, 0 in the key.
                if (gd.DynamicDepthStencilCull)
                {
                    dynamicStates[dynamicStatesCount++] = DynamicState.CullModeExt;
                    dynamicStates[dynamicStatesCount++] = DynamicState.FrontFaceExt;
                    dynamicStates[dynamicStatesCount++] = DynamicState.DepthTestEnableExt;
                    dynamicStates[dynamicStatesCount++] = DynamicState.DepthWriteEnableExt;
                    dynamicStates[dynamicStatesCount++] = DynamicState.DepthCompareOpExt;
                    dynamicStates[dynamicStatesCount++] = DynamicState.StencilTestEnableExt;
                    dynamicStates[dynamicStatesCount++] = DynamicState.StencilOpExt;
                }
'''

POLICY_OLD = '''        public static bool ArrayReferenceLeases { get; set; }
    }
'''
POLICY_NEW = '''        public static bool ArrayReferenceLeases { get; set; }

        /// <summary>
        /// RewindBox (adapt_extended_dynamic_state): the cull mode, front face, depth test, write and compare operation, stencil
        /// test and stencil operations are dynamic states (VK_EXT_extended_dynamic_state) instead of pipeline key fields, when
        /// the device supports them (VulkanRenderer.DynamicDepthStencilCull, fixed at device creation). Off: in the key, as
        /// delivered.
        /// </summary>
        public static bool ExtendedDynamicState { get; set; }
    }
'''

CONSTRUCTOR_OLD = '''            _storedBlend = new PipelineColorBlendAttachmentState[Constants.MaxRenderTargets];

            _newState.Initialize();
        }
'''
CONSTRUCTOR_NEW = '''            _storedBlend = new PipelineColorBlendAttachmentState[Constants.MaxRenderTargets];

            _newState.Initialize();

            // RewindBox (adapt_extended_dynamic_state): the depth, stencil and cull states are dynamic (0 in every key), and
            // set in the first command buffer as in every later one (SignalCommandBufferChange).
            _dynamicDepthStencilCull = gd.DynamicDepthStencilCull;

            if (_dynamicDepthStencilCull)
            {
                _newState.ClearDynamicDepthStencilCull();
                _dynamicDirty = DynamicAll;
            }
        }

        // RewindBox (adapt_extended_dynamic_state): VulkanRenderer.DynamicDepthStencilCull, fixed for the device, and the live
        // depth, stencil and cull states it makes dynamic (their defaults are the key's values: None, counter-clockwise, off,
        // Never, Keep). Set by SetDepthTest, SetFaceCulling, SetFrontFace and SetStencilTest, recorded through the EXT entry
        // points (the device is Vulkan 1.2) by the next draw when changed, and in every command buffer: Vulkan leaves dynamic
        // state undefined at the start of one, and every pipeline declares these states dynamic, so a value persists across
        // pipeline binds within it.
        private readonly bool _dynamicDepthStencilCull;
        private const int DynamicCullFrontFace = 1, DynamicDepthTest = 2, DynamicStencilTest = 4, DynamicAll = 7;
        private int _dynamicDirty;
        private CullModeFlags _dynamicCullMode;
        private Silk.NET.Vulkan.FrontFace _dynamicFrontFace;
        private bool _dynamicDepthTestEnable;
        private bool _dynamicDepthWriteEnable;
        private Silk.NET.Vulkan.CompareOp _dynamicDepthCompareOp;
        private bool _dynamicStencilTestEnable;
        private Silk.NET.Vulkan.StencilOp _dynamicFrontFailOp, _dynamicFrontPassOp, _dynamicFrontDepthFailOp;
        private Silk.NET.Vulkan.CompareOp _dynamicFrontCompareOp;
        private Silk.NET.Vulkan.StencilOp _dynamicBackFailOp, _dynamicBackPassOp, _dynamicBackDepthFailOp;
        private Silk.NET.Vulkan.CompareOp _dynamicBackCompareOp;

        private void SetDynamicCullMode(CullModeFlags cullMode)
        {
            if (_dynamicCullMode != cullMode)
            {
                _dynamicCullMode = cullMode;
                _dynamicDirty |= DynamicCullFrontFace;
            }
        }

        private void SetDynamicFrontFace(Silk.NET.Vulkan.FrontFace frontFace)
        {
            if (_dynamicFrontFace != frontFace)
            {
                _dynamicFrontFace = frontFace;
                _dynamicDirty |= DynamicCullFrontFace;
            }
        }

        private void SetDynamicDepthTest(bool enable, bool writeEnable, Silk.NET.Vulkan.CompareOp compareOp)
        {
            if (_dynamicDepthTestEnable != enable || _dynamicDepthWriteEnable != writeEnable || _dynamicDepthCompareOp != compareOp)
            {
                _dynamicDepthTestEnable = enable;
                _dynamicDepthWriteEnable = writeEnable;
                _dynamicDepthCompareOp = compareOp;
                _dynamicDirty |= DynamicDepthTest;
            }
        }

        private void SetDynamicStencilTest(
            bool enable,
            Silk.NET.Vulkan.StencilOp frontFailOp,
            Silk.NET.Vulkan.StencilOp frontPassOp,
            Silk.NET.Vulkan.StencilOp frontDepthFailOp,
            Silk.NET.Vulkan.CompareOp frontCompareOp,
            Silk.NET.Vulkan.StencilOp backFailOp,
            Silk.NET.Vulkan.StencilOp backPassOp,
            Silk.NET.Vulkan.StencilOp backDepthFailOp,
            Silk.NET.Vulkan.CompareOp backCompareOp)
        {
            if (_dynamicStencilTestEnable != enable ||
                _dynamicFrontFailOp != frontFailOp ||
                _dynamicFrontPassOp != frontPassOp ||
                _dynamicFrontDepthFailOp != frontDepthFailOp ||
                _dynamicFrontCompareOp != frontCompareOp ||
                _dynamicBackFailOp != backFailOp ||
                _dynamicBackPassOp != backPassOp ||
                _dynamicBackDepthFailOp != backDepthFailOp ||
                _dynamicBackCompareOp != backCompareOp)
            {
                _dynamicStencilTestEnable = enable;
                _dynamicFrontFailOp = frontFailOp;
                _dynamicFrontPassOp = frontPassOp;
                _dynamicFrontDepthFailOp = frontDepthFailOp;
                _dynamicFrontCompareOp = frontCompareOp;
                _dynamicBackFailOp = backFailOp;
                _dynamicBackPassOp = backPassOp;
                _dynamicBackDepthFailOp = backDepthFailOp;
                _dynamicBackCompareOp = backCompareOp;
                _dynamicDirty |= DynamicStencilTest;
            }
        }

        private void RecordDynamicDepthStencilCull()
        {
            Silk.NET.Vulkan.Extensions.EXT.ExtExtendedDynamicState api = Gd.ExtendedDynamicStateApi;

            if ((_dynamicDirty & DynamicCullFrontFace) != 0)
            {
                api.CmdSetCullMode(CommandBuffer, _dynamicCullMode);
                api.CmdSetFrontFace(CommandBuffer, _dynamicFrontFace);
            }

            if ((_dynamicDirty & DynamicDepthTest) != 0)
            {
                api.CmdSetDepthTestEnable(CommandBuffer, _dynamicDepthTestEnable);
                api.CmdSetDepthWriteEnable(CommandBuffer, _dynamicDepthWriteEnable);
                api.CmdSetDepthCompareOp(CommandBuffer, _dynamicDepthCompareOp);
            }

            if ((_dynamicDirty & DynamicStencilTest) != 0)
            {
                api.CmdSetStencilTestEnable(CommandBuffer, _dynamicStencilTestEnable);
                api.CmdSetStencilOp(CommandBuffer, StencilFaceFlags.FaceFrontBit,
                    _dynamicFrontFailOp, _dynamicFrontPassOp, _dynamicFrontDepthFailOp, _dynamicFrontCompareOp);
                api.CmdSetStencilOp(CommandBuffer, StencilFaceFlags.FaceBackBit,
                    _dynamicBackFailOp, _dynamicBackPassOp, _dynamicBackDepthFailOp, _dynamicBackCompareOp);
            }

            _dynamicDirty = 0;
        }

        // RewindBox (adapt_extended_dynamic_state): DrawTexture's blit state, in the dynamic state or in the key.
        private void SetBlitDepthStencilCull(CullModeFlags cullMode, bool stencilTestEnable, bool depthTestEnable, bool depthWriteEnable)
        {
            if (_dynamicDepthStencilCull)
            {
                SetDynamicCullMode(cullMode);
                SetDynamicDepthTest(depthTestEnable, depthWriteEnable, _dynamicDepthCompareOp);

                if (_dynamicStencilTestEnable != stencilTestEnable)
                {
                    _dynamicStencilTestEnable = stencilTestEnable;
                    _dynamicDirty |= DynamicStencilTest;
                }
            }
            else
            {
                _newState.CullMode = cullMode;
                _newState.StencilTestEnable = stencilTestEnable;
                _newState.DepthTestEnable = depthTestEnable;
                _newState.DepthWriteEnable = depthWriteEnable;
            }
        }
'''

DRAW_TEXTURE_OLD = '''                CullModeFlags oldCullMode = _newState.CullMode;
                bool oldStencilTestEnable = _newState.StencilTestEnable;
                bool oldDepthTestEnable = _newState.DepthTestEnable;
                bool oldDepthWriteEnable = _newState.DepthWriteEnable;
                Array16<Silk.NET.Vulkan.Viewport> oldViewports = DynamicState.Viewports;
                uint oldViewportsCount = _newState.ViewportsCount;
                PrimitiveTopology oldTopology = _topology;

                _newState.CullMode = CullModeFlags.None;
                _newState.StencilTestEnable = false;
                _newState.DepthTestEnable = false;
                _newState.DepthWriteEnable = false;
                SignalStateChange();
'''
DRAW_TEXTURE_NEW = '''                // RewindBox (adapt_extended_dynamic_state): the live values, dynamic under DynamicDepthStencilCull.
                CullModeFlags oldCullMode = _dynamicDepthStencilCull ? _dynamicCullMode : _newState.CullMode;
                bool oldStencilTestEnable = _dynamicDepthStencilCull ? _dynamicStencilTestEnable : _newState.StencilTestEnable;
                bool oldDepthTestEnable = _dynamicDepthStencilCull ? _dynamicDepthTestEnable : _newState.DepthTestEnable;
                bool oldDepthWriteEnable = _dynamicDepthStencilCull ? _dynamicDepthWriteEnable : _newState.DepthWriteEnable;
                Array16<Silk.NET.Vulkan.Viewport> oldViewports = DynamicState.Viewports;
                uint oldViewportsCount = _newState.ViewportsCount;
                PrimitiveTopology oldTopology = _topology;

                SetBlitDepthStencilCull(CullModeFlags.None, false, false, false);
                SignalStateChange();
'''

DRAW_TEXTURE_RESTORE_OLD = '''                _newState.CullMode = oldCullMode;
                _newState.StencilTestEnable = oldStencilTestEnable;
                _newState.DepthTestEnable = oldDepthTestEnable;
                _newState.DepthWriteEnable = oldDepthWriteEnable;
                SetPrimitiveTopology(oldTopology);
'''
DRAW_TEXTURE_RESTORE_NEW = '''                SetBlitDepthStencilCull(oldCullMode, oldStencilTestEnable, oldDepthTestEnable, oldDepthWriteEnable);
                SetPrimitiveTopology(oldTopology);
'''

DEPTH_OLD = '''        public void SetDepthTest(DepthTestDescriptor depthTest)
        {
            _newState.DepthTestEnable = depthTest.TestEnable;
'''
DEPTH_NEW = '''        public void SetDepthTest(DepthTestDescriptor depthTest)
        {
            // RewindBox (adapt_extended_dynamic_state): a dynamic state, the pipeline does not change.
            if (_dynamicDepthStencilCull)
            {
                SetDynamicDepthTest(depthTest.TestEnable, depthTest.WriteEnable, depthTest.Func.Convert());
                UpdatePassDepthStencil();

                return;
            }

            _newState.DepthTestEnable = depthTest.TestEnable;
'''

CULL_OLD = '''        public void SetFaceCulling(bool enable, Face face)
        {
            _newState.CullMode = enable ? face.Convert() : CullModeFlags.None;
            SignalStateChange();
        }

        public void SetFrontFace(FrontFace frontFace)
        {
            _newState.FrontFace = frontFace.Convert();
            SignalStateChange();
        }
'''
CULL_NEW = '''        public void SetFaceCulling(bool enable, Face face)
        {
            // RewindBox (adapt_extended_dynamic_state): a dynamic state, the pipeline does not change.
            if (_dynamicDepthStencilCull)
            {
                SetDynamicCullMode(enable ? face.Convert() : CullModeFlags.None);

                return;
            }

            _newState.CullMode = enable ? face.Convert() : CullModeFlags.None;
            SignalStateChange();
        }

        public void SetFrontFace(FrontFace frontFace)
        {
            // RewindBox (adapt_extended_dynamic_state): a dynamic state, the pipeline does not change.
            if (_dynamicDepthStencilCull)
            {
                SetDynamicFrontFace(frontFace.Convert());

                return;
            }

            _newState.FrontFace = frontFace.Convert();
            SignalStateChange();
        }
'''

STENCIL_OLD = '''                (uint)stencilTest.FrontFuncRef);

            _newState.StencilTestEnable = stencilTest.TestEnable;
'''
STENCIL_NEW = '''                (uint)stencilTest.FrontFuncRef);

            // RewindBox (adapt_extended_dynamic_state): dynamic states, the pipeline does not change.
            if (_dynamicDepthStencilCull)
            {
                SetDynamicStencilTest(
                    stencilTest.TestEnable,
                    stencilTest.FrontSFail.Convert(),
                    stencilTest.FrontDpPass.Convert(),
                    stencilTest.FrontDpFail.Convert(),
                    stencilTest.FrontFunc.Convert(),
                    stencilTest.BackSFail.Convert(),
                    stencilTest.BackDpPass.Convert(),
                    stencilTest.BackDpFail.Convert(),
                    stencilTest.BackFunc.Convert());
                UpdatePassDepthStencil();

                return;
            }

            _newState.StencilTestEnable = stencilTest.TestEnable;
'''

PASS_OLD = '''            _passWritesDepthStencil |= (_newState.DepthTestEnable && _newState.DepthWriteEnable) || _newState.StencilTestEnable;
'''
PASS_NEW = '''            // RewindBox (adapt_extended_dynamic_state): the live values, dynamic under DynamicDepthStencilCull.
            _passWritesDepthStencil |= _dynamicDepthStencilCull
                ? (_dynamicDepthTestEnable && _dynamicDepthWriteEnable) || _dynamicStencilTestEnable
                : (_newState.DepthTestEnable && _newState.DepthWriteEnable) || _newState.StencilTestEnable;
'''

SIGNAL_OLD = '''            _descriptorSetUpdater.SignalCommandBufferChange();
            DynamicState.ForceAllDirty();
            _currentPipelineHandle = 0;
'''
SIGNAL_NEW = '''            _descriptorSetUpdater.SignalCommandBufferChange();
            DynamicState.ForceAllDirty();
            _dynamicDirty = DynamicAll; // RewindBox (adapt_extended_dynamic_state): recorded only when dynamic
            _currentPipelineHandle = 0;
'''

PREPARE_OLD = '''            DynamicState.ReplayIfDirty(Gd, CommandBuffer);

            if (_needsIndexBufferRebind && _indexBufferPattern == null)
'''
PREPARE_NEW = '''            DynamicState.ReplayIfDirty(Gd, CommandBuffer);

            // RewindBox (adapt_extended_dynamic_state): before the bind, as the other dynamic states (every pipeline declares them).
            if (_dynamicDirty != 0 && _dynamicDepthStencilCull)
            {
                RecordDynamicDepthStencilCull();
            }

            if (_needsIndexBufferRebind && _indexBufferPattern == null)
'''

CONVERTER_OLD = '''            pipeline.Internal.LogicOpsAllowed = maxColorAttachmentIndex < 0 || !allFormatsFloatOrSrgb;

            return pipeline;
'''
CONVERTER_NEW = '''            pipeline.Internal.LogicOpsAllowed = maxColorAttachmentIndex < 0 || !allFormatsFloatOrSrgb;

            // RewindBox (adapt_extended_dynamic_state): a draw's key leaves the dynamic depth, stencil and cull states at 0.
            if (gd.DynamicDepthStencilCull)
            {
                pipeline.ClearDynamicDepthStencilCull();
            }

            return pipeline;
'''

SCHEDULE_OLD = '''            state.PipelineLayout = PipelineLayout;

            int[] colorSlots = slots[..colorCount].ToArray();
'''
SCHEDULE_NEW = '''            state.PipelineLayout = PipelineLayout;

            // RewindBox (adapt_extended_dynamic_state): a record from before (or with "extendedDynamicState" off) names the
            // key a draw produces now; records that differed only in these states become one key, built or queued once.
            if (_gd.DynamicDepthStencilCull)
            {
                state.ClearDynamicDepthStencilCull();
            }

            int[] colorSlots = slots[..colorCount].ToArray();
'''

RENDERER_PROPERTY_OLD = '''        internal ExtExtendedDynamicState ExtendedDynamicStateApi { get; private set; }
'''
RENDERER_PROPERTY_NEW = '''        internal ExtExtendedDynamicState ExtendedDynamicStateApi { get; private set; }

        // RewindBox (adapt_extended_dynamic_state): the cull mode, front face, depth and stencil test states are dynamic in
        // every graphics pipeline and 0 in every key (EncodingPolicy.ExtendedDynamicState, the extension's capability and
        // entry points). Fixed at device creation, before the first pipeline.
        internal bool DynamicDepthStencilCull { get; private set; }
'''

RENDERER_SET_OLD = '''            IsSharedMemory = MemoryAllocator.IsDeviceMemoryShared(_physicalDevice);
'''
RENDERER_SET_NEW = '''            DynamicDepthStencilCull = EncodingPolicy.ExtendedDynamicState &&
                Capabilities.SupportsExtendedDynamicState &&
                ExtendedDynamicStateApi != null; // RewindBox (adapt_extended_dynamic_state)

            IsSharedMemory = MemoryAllocator.IsDeviceMemoryShared(_physicalDevice);
'''

LIBRARY_OLD = '''            Ryujinx.Graphics.Vulkan.EncodingPolicy.ArrayReferenceLeases = EmbeddedGraphics.ArrayReferenceLeases && hogwarts;
'''
LIBRARY_NEW = '''            Ryujinx.Graphics.Vulkan.EncodingPolicy.ArrayReferenceLeases = EmbeddedGraphics.ArrayReferenceLeases && hogwarts;
            // RewindBox (adapt_extended_dynamic_state): cull mode, front face, depth and stencil test as dynamic states, out of
            // the pipeline keys ("extendedDynamicState", on by default for this title).
            Ryujinx.Graphics.Vulkan.EncodingPolicy.ExtendedDynamicState = EmbeddedGraphics.ExtendedDynamicState && hogwarts;
'''

PAIRS = (
    (STATE, STATE_COUNT_OLD, STATE_COUNT_NEW),
    (STATE, STATE_DYNAMIC_OLD, STATE_DYNAMIC_NEW),
    (PIPELINE, POLICY_OLD, POLICY_NEW),
    (PIPELINE, CONSTRUCTOR_OLD, CONSTRUCTOR_NEW),
    (PIPELINE, DRAW_TEXTURE_OLD, DRAW_TEXTURE_NEW),
    (PIPELINE, DRAW_TEXTURE_RESTORE_OLD, DRAW_TEXTURE_RESTORE_NEW),
    (PIPELINE, DEPTH_OLD, DEPTH_NEW),
    (PIPELINE, CULL_OLD, CULL_NEW),
    (PIPELINE, STENCIL_OLD, STENCIL_NEW),
    (PIPELINE, PASS_OLD, PASS_NEW),
    (PIPELINE, SIGNAL_OLD, SIGNAL_NEW),
    (PIPELINE, PREPARE_OLD, PREPARE_NEW),
    (CONVERTER, CONVERTER_OLD, CONVERTER_NEW),
    (SHADERS, SCHEDULE_OLD, SCHEDULE_NEW),
    (RENDERER, RENDERER_PROPERTY_OLD, RENDERER_PROPERTY_NEW),
    (RENDERER, RENDERER_SET_OLD, RENDERER_SET_NEW),
    (LIBRARY, LIBRARY_OLD, LIBRARY_NEW),
)


def apply(source):
    paths = {name: source / name for name in BASELINE}
    for name, expected in BASELINE.items():  # empty when the adapter control reverses this adapter
        assert hashlib.sha256(paths[name].read_bytes()).hexdigest() == expected, name
    for name, old, new in PAIRS:
        once(source / name, old, new)
    return list(paths.values())
