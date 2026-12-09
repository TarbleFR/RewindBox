"""Lot 34 (Axes C & B5): SPIR-V vertex-input location mask pruning, replay/share unblocking & launch compile throughput.

Driven by physical Hogwarts Legacy segment 8 (IPA 903 / Lot 32, PID 7333, 0100f7e00c70e000) and SSBU launch observations:
1. ShaderCollection.cs, PipelineState.cs & PipelineBase.cs (Axis C1):
   651/803 (81%, 44,279 ms) of in-play graphics pipeline variants still differed in vertex input despite stride
   canonicalization because UE4 binds 8-14 mesh attributes even for ShadowDepth/DepthOnly vertex shaders that only
   consume 1-2 locations. Parse the vertex shader SPIR-V header once at ShaderCollection creation (zero heap
   allocations, fail-safe uint.MaxValue on structs/Location>=32/non-SPIR-V) into VertexInputLocationMask, then prune
   unreferenced VertexInputAttributeDescription slots, sort kept attributes by Location, and compact unused bindings
   symmetrically across all 5 canonicalization sites (live draw, legacy draw, warm-up key, warm-up build, variant replay).
2. ShaderCollection.cs (Axis C2):
   In QueueBackgroundGraphicsPipeline, when hitting an already-queued task (e.g. _initialGraphicsWarmUpTask or a
   CompileQueuedGraphicsPipeline async wrapper), resolve and promote its underlying scheduler task symmetrically with
   QueueBackgroundComputePipeline so DrawWaitPolicy can move the real worker item first.
3. PipelineCacheManager.cs & BackgroundCompilationScheduler.cs (Axis C3):
   Replays built only 78/1,555 (1,398 still planned, 921,913 ms queue wait) and workers recompiled 201 pipelines
   (92,559 ms) because (a) PipelineVariantJournal.LowDevicePercent = 8 blocked both Pump() and ShareWithMain() during
   normal 6-8% device availability on 8 GiB iPhone (with 2.3-3.4 GiB process headroom), (b) Pump() had no recovery kick
   after a transient memory hold cleared, and (c) HighWarmupBurst = 4 ran four 2.5-5 s speculative cached compute
   warm-ups back-to-back before one 181 ms recorded graphics variant replay. Lower LowDevicePercent to 4, kick Pump()
   from NoteLate/NoteReplayUsed when a memory hold clears with idle in-flight replays, and lower HighWarmupBurst to 1.
4. PipelineCacheManager.cs (Axis C4):
   When MainCache was briefly busy on a worker's first try (82 times in segment 8), the demand thread waited and hit
   MainCache 20/33 (61%) whereas non-demand background workers waited 0 ms on the other 49 tries and immediately
   recompiled in their own cache. Give non-demand workers a bounded 100 ms TryEnter wait (aborting immediately on
   _mainCheckpointHolders != 0 or _disposed) without altering demand-thread MainLookupLockWait counters.
5. ProgramQueue.cs & ParallelDiskCacheLoader.cs (Axis C5):
   ProgramQueue.MaxConcurrentCompilations = 8 starved Vulkan's 32-slot ParallelDiskCacheLoader queue and
   CheckCompilation() called blocking CheckProgramLink(false) (1,689 sync waits / 902 ms on Hogwarts; slows SSBU
   ~12.6k shader launch). Raise MaxConcurrentCompilations to 32, publish already-linked programs immediately in
   ProcessQueue(), and switch ParallelDiskCacheLoader.CheckCompilation() to non-blocking PeekLinkStatus().
6. BufferHolder.cs (Axis B5):
   UploadPendingData rented multi-page scratch buffers >= 64 KiB from ArrayPool<byte>.Shared, retaining LOH buckets
   until MemoryPressure.High (>= 90%) then dropping them into uncompacted Gen2 LOH fragmentation (196.5 MiB in segment 8).
   Use off-LOH NativeMemory.Alloc/Free for multi-page uploads >= 65,536 bytes.
"""
import hashlib
from pathlib import Path
from adapt_session import once

SHADER_COLLECTION = 'src/Ryujinx.Graphics.Vulkan/ShaderCollection.cs'
PIPELINE_STATE = 'src/Ryujinx.Graphics.Vulkan/PipelineState.cs'
PIPELINE_BASE = 'src/Ryujinx.Graphics.Vulkan/PipelineBase.cs'
PIPELINE_CACHE_MANAGER = 'src/Ryujinx.Graphics.Vulkan/PipelineCacheManager.cs'
BG_SCHEDULER = 'src/Ryujinx.Graphics.Vulkan/BackgroundCompilationScheduler.cs'
PROGRAM_QUEUE = 'src/Ryujinx.Graphics.GAL/Multithreading/Resources/ProgramQueue.cs'
DISK_LOADER = 'src/Ryujinx.Graphics.Gpu/Shader/DiskCache/ParallelDiskCacheLoader.cs'
BUFFER_HOLDER = 'src/Ryujinx.Graphics.Vulkan/BufferHolder.cs'

BASELINE = {
    SHADER_COLLECTION: 'e70d94302b465b91ecf75386fcce74eeae77d263deed9c7ea9a174735115222a',
    PIPELINE_STATE: '85fdbc6224d54f1fedcbbe074270b7d235b41bb89f5111b120fc55433b744aaf',
    PIPELINE_BASE: '9571a932c0f1002b2daaeb9e4b7f04c204d929dbde7aea9dba07ed4487b42a29',
    PIPELINE_CACHE_MANAGER: '38a053da82b368b0d008c9a3176ebda49514d71c53a76545fce1ce5fc63739a0',
    BG_SCHEDULER: '17172dca2cdfe0e1d4b8217a43690cf731de5f73617af64f31a8705f6e9651f7',
    PROGRAM_QUEUE: 'ad38c0ff9e1e4b2a959d183b4919bd376c45c4d055dd3aec1e5e06b5303fe851',
    DISK_LOADER: 'edbb557ad689d01a874368733b86a50b64be148771dad81b1b42805dd9944a7c',
    BUFFER_HOLDER: '62ad626f19ef1befb72374ef42442321d81453c97d2d06bc99acbfe383d24d74',
}


def apply(source: Path) -> list:
    for rel, expected in BASELINE.items():
        actual = hashlib.sha256((source / rel).read_bytes()).hexdigest()
        assert actual == expected, f'{rel}: expected {expected}, got {actual}'

    # 1. ShaderCollection.cs (C1: VertexInputLocationMask SPIR-V scan + 3 call sites; C2: graphics queue promote)
    sc = source / SHADER_COLLECTION
    once(
        sc,
        """        public bool HasMinimalLayout { get; }
        public bool UsePushDescriptors { get; }
        public bool IsCompute { get; }""",
        """        public bool HasMinimalLayout { get; }
        public bool UsePushDescriptors { get; }
        public bool IsCompute { get; }
        // RewindBox (adapt_vertex_attr_mask_replay_priority_and_cache_launch): bitmask of SPIR-V vertex shader input
        // locations (bits 0..31); uint.MaxValue when unknown/non-SPIR-V/structs/Location>=32 (fail-safe: keep all).
        internal uint VertexInputLocationMask { get; }""",
    )
    once(
        sc,
        """            uint stages = 0;

            for (int i = 0; i < shaders.Length; i++)
            {
                Shader shader = compileInBackground
                    ? new Shader(gd, device, shaders[i], compileAsync: true, highPriorityBackgroundCompilation)
                    : new Shader(gd.Api, device, shaders[i]);

                stages |= 1u << shader.StageFlags switch
                {
                    ShaderStageFlags.FragmentBit => 1,
                    ShaderStageFlags.GeometryBit => 2,
                    ShaderStageFlags.TessellationControlBit => 3,
                    ShaderStageFlags.TessellationEvaluationBit => 4,
                    _ => 0,
                };

                if (shader.StageFlags == ShaderStageFlags.ComputeBit)
                {
                    IsCompute = true;
                }

                internalShaders[i] = shader;
            }""",
        """            uint stages = 0;
            uint vertexInputLocationMask = uint.MaxValue;

            for (int i = 0; i < shaders.Length; i++)
            {
                Shader shader = compileInBackground
                    ? new Shader(gd, device, shaders[i], compileAsync: true, highPriorityBackgroundCompilation)
                    : new Shader(gd.Api, device, shaders[i]);

                stages |= 1u << shader.StageFlags switch
                {
                    ShaderStageFlags.FragmentBit => 1,
                    ShaderStageFlags.GeometryBit => 2,
                    ShaderStageFlags.TessellationControlBit => 3,
                    ShaderStageFlags.TessellationEvaluationBit => 4,
                    _ => 0,
                };

                if (shader.StageFlags == ShaderStageFlags.ComputeBit)
                {
                    IsCompute = true;
                }
                else if (shader.StageFlags == ShaderStageFlags.VertexBit)
                {
                    ReadOnlySpan<byte> vsCode = shaders[i].BinarySegment.Array != null
                        ? shaders[i].BinarySegment.AsSpan()
                        : ReadOnlySpan<byte>.Empty;
                    vertexInputLocationMask = TryGetVertexInputLocationMask(vsCode);
                }

                internalShaders[i] = shader;
            }

            VertexInputLocationMask = vertexInputLocationMask;""",
    )
    once(
        sc,
        """                pipeline.HasTessellationControlShader = HasTessellationControlShader;
                pipeline.StagesCount = (uint)_shaders.Length;
                pipeline.CanonicalizeVertexInput(_gd);

                return pipeline.Internal;""",
        """                pipeline.HasTessellationControlShader = HasTessellationControlShader;
                pipeline.StagesCount = (uint)_shaders.Length;
                pipeline.CanonicalizeVertexInput(_gd, VertexInputLocationMask);

                return pipeline.Internal;""",
    )
    once(
        sc,
        """                pipeline.HasTessellationControlShader = HasTessellationControlShader;
                pipeline.StagesCount = (uint)_shaders.Length;
                pipeline.PipelineLayout = PipelineLayout;
                pipeline.CanonicalizeVertexInput(_gd);""",
        """                pipeline.HasTessellationControlShader = HasTessellationControlShader;
                pipeline.StagesCount = (uint)_shaders.Length;
                pipeline.PipelineLayout = PipelineLayout;
                pipeline.CanonicalizeVertexInput(_gd, VertexInputLocationMask);""",
    )
    once(
        sc,
        """                if (_graphicsPipelineBackgroundQueue != null &&
                    _graphicsPipelineBackgroundQueue.TryGetValue(ref key, out Task queued))
                {
                    PromoteBackgroundCompilation();
                    _gd.BackgroundCompilationScheduler.PromotePipelineCompile(queued); // RewindBox (adapt_pipeline_variant_replay)

                    return true;
                }""",
        """                if (_graphicsPipelineBackgroundQueue != null &&
                    _graphicsPipelineBackgroundQueue.TryGetValue(ref key, out Task queued))
                {
                    PromoteBackgroundCompilation();
                    _gd.BackgroundCompilationScheduler.PromotePipelineCompile(queued); // RewindBox (adapt_pipeline_variant_replay)

                    // RewindBox (adapt_vertex_attr_mask_replay_priority_and_cache_launch): also promote the underlying
                    // scheduler task when `queued` is an async wrapper (warm-up or CompileQueuedGraphicsPipeline),
                    // symmetric with QueueBackgroundComputePipeline.
                    if (DrawWaitPolicy.Enabled)
                    {
                        Task scheduled = null;

                        if (_graphicsPipelineScheduledCompiles != null &&
                            _graphicsPipelineScheduledCompiles.TryGetValue(ref key, out Task mapped))
                        {
                            scheduled = mapped;
                        }
                        else if (ReferenceEquals(queued, _initialGraphicsWarmUpTask))
                        {
                            scheduled = Volatile.Read(ref _initialPipelineCompileTask);
                        }

                        if (scheduled != null && !ReferenceEquals(scheduled, queued))
                        {
                            _gd.BackgroundCompilationScheduler.PromotePipelineCompile(scheduled);
                        }
                    }

                    return true;
                }""",
    )
    once(
        sc,
        """            if (_gd.DynamicDepthStencilCull)
            {
                state.ClearDynamicDepthStencilCull();
            }

            state.CanonicalizeVertexInput(_gd);""",
        """            if (_gd.DynamicDepthStencilCull)
            {
                state.ClearDynamicDepthStencilCull();
            }

            state.CanonicalizeVertexInput(_gd, VertexInputLocationMask);""",
    )
    once(
        sc,
        """        private static SpecData GetInitialComputePipelineKey()
        {
            return SpecData.Empty;
        }""",
        """        private static SpecData GetInitialComputePipelineKey()
        {
            return SpecData.Empty;
        }

        // RewindBox (adapt_vertex_attr_mask_replay_priority_and_cache_launch): zero-allocation SPIR-V header scan for
        // vertex shader Input locations. Any unrecognized construct (structs, Location >= 32, spec-constant array length,
        // DecorationGroup, non-SPIR-V) returns uint.MaxValue so all guest vertex attributes are preserved.
        private const uint SpirvMagic = 0x07230203u;
        private const ushort SpirvOpEntryPoint = 15;
        private const ushort SpirvOpTypeBool = 20;
        private const ushort SpirvOpTypeInt = 21;
        private const ushort SpirvOpTypeFloat = 22;
        private const ushort SpirvOpTypeVector = 23;
        private const ushort SpirvOpTypeMatrix = 24;
        private const ushort SpirvOpTypeArray = 28;
        private const ushort SpirvOpTypePointer = 32;
        private const ushort SpirvOpConstant = 43;
        private const ushort SpirvOpFunction = 54;
        private const ushort SpirvOpVariable = 59;
        private const ushort SpirvOpDecorate = 71;
        private const uint SpirvExecutionModelVertex = 0;
        private const uint SpirvStorageClassInput = 1;
        private const uint SpirvDecorationBuiltIn = 11;
        private const uint SpirvDecorationLocation = 30;
        private const int SpirvMaxInputVars = 128;

        private static uint TryGetVertexInputLocationMask(ReadOnlySpan<byte> spirv)
        {
            if (spirv.Length < 20 || (spirv.Length & 3) != 0)
            {
                return uint.MaxValue;
            }

            ReadOnlySpan<uint> words = System.Runtime.InteropServices.MemoryMarshal.Cast<byte, uint>(spirv);

            if (words[0] != SpirvMagic)
            {
                return uint.MaxValue;
            }

            int headerEnd = words.Length;
            Span<uint> varIds = stackalloc uint[SpirvMaxInputVars];
            Span<uint> varPtrTypes = stackalloc uint[SpirvMaxInputVars];
            Span<int> varLocations = stackalloc int[SpirvMaxInputVars];
            Span<byte> varBuiltIn = stackalloc byte[SpirvMaxInputVars];
            int varCount = 0;
            bool sawVertexEntry = false;

            int pos = 5;
            while (pos < words.Length)
            {
                uint header = words[pos];
                int wordCount = (int)(header >> 16);
                ushort op = (ushort)(header & 0xFFFF);

                if (wordCount <= 0 || pos + wordCount > words.Length)
                {
                    return uint.MaxValue;
                }

                if (op == SpirvOpFunction)
                {
                    headerEnd = pos;
                    break;
                }

                if (op == SpirvOpEntryPoint && wordCount >= 4 && words[pos + 1] == SpirvExecutionModelVertex)
                {
                    sawVertexEntry = true;
                }
                else if (op == SpirvOpVariable && wordCount >= 4 && words[pos + 3] == SpirvStorageClassInput)
                {
                    if (varCount >= SpirvMaxInputVars)
                    {
                        return uint.MaxValue;
                    }

                    varPtrTypes[varCount] = words[pos + 1];
                    varIds[varCount] = words[pos + 2];
                    varLocations[varCount] = -1;
                    varBuiltIn[varCount] = 0;
                    varCount++;
                }

                pos += wordCount;
            }

            if (!sawVertexEntry)
            {
                return uint.MaxValue;
            }

            if (varCount == 0)
            {
                return 0u;
            }

            pos = 5;
            while (pos < headerEnd)
            {
                uint header = words[pos];
                int wordCount = (int)(header >> 16);
                ushort op = (ushort)(header & 0xFFFF);

                if (op == SpirvOpDecorate && wordCount >= 3)
                {
                    uint target = words[pos + 1];
                    uint decoration = words[pos + 2];

                    for (int i = 0; i < varCount; i++)
                    {
                        if (varIds[i] == target)
                        {
                            if (decoration == SpirvDecorationBuiltIn)
                            {
                                varBuiltIn[i] = 1;
                            }
                            else if (decoration == SpirvDecorationLocation && wordCount >= 4)
                            {
                                uint loc = words[pos + 3];

                                if (loc >= 32)
                                {
                                    return uint.MaxValue;
                                }

                                varLocations[i] = (int)loc;
                            }

                            break;
                        }
                    }
                }

                pos += wordCount;
            }

            uint mask = 0u;

            for (int i = 0; i < varCount; i++)
            {
                if (varBuiltIn[i] != 0)
                {
                    continue;
                }

                int loc = varLocations[i];

                if (loc < 0 ||
                    !TryResolveSpirvPointerInputSlots(words, headerEnd, varPtrTypes[i], out int slots) ||
                    slots <= 0 ||
                    loc + slots > 32)
                {
                    return uint.MaxValue;
                }

                for (int s = 0; s < slots; s++)
                {
                    mask |= 1u << (loc + s);
                }
            }

            return mask;
        }

        private static bool TryResolveSpirvPointerInputSlots(ReadOnlySpan<uint> words, int headerEnd, uint ptrTypeId, out int slots)
        {
            slots = 0;

            if (!TryFindSpirvDef(words, headerEnd, ptrTypeId, out ushort op, out int pos, out int wc) ||
                op != SpirvOpTypePointer || wc < 4 || words[pos + 2] != SpirvStorageClassInput)
            {
                return false;
            }

            return TryResolveSpirvTypeSlots(words, headerEnd, words[pos + 3], 0, out slots);
        }

        private static bool TryResolveSpirvTypeSlots(ReadOnlySpan<uint> words, int headerEnd, uint typeId, int depth, out int slots)
        {
            slots = 0;

            if (depth > 4 || !TryFindSpirvDef(words, headerEnd, typeId, out ushort op, out int pos, out int wc))
            {
                return false;
            }

            switch (op)
            {
                case SpirvOpTypeBool:
                case SpirvOpTypeInt:
                case SpirvOpTypeFloat:
                    slots = 1;
                    return true;

                case SpirvOpTypeVector:
                    if (wc < 4)
                    {
                        return false;
                    }

                    uint compCount = words[pos + 3];

                    if (!TryFindSpirvDef(words, headerEnd, words[pos + 2], out ushort compOp, out int compPos, out int compWc))
                    {
                        return false;
                    }

                    if (compOp == SpirvOpTypeBool)
                    {
                        slots = 1;
                        return true;
                    }

                    if ((compOp == SpirvOpTypeInt || compOp == SpirvOpTypeFloat) && compWc >= 3)
                    {
                        uint width = words[compPos + 2];
                        slots = width > 32 && compCount > 2 ? 2 : 1;
                        return true;
                    }

                    return false;

                case SpirvOpTypeMatrix:
                    if (wc < 4)
                    {
                        return false;
                    }

                    uint cols = words[pos + 3];

                    if (cols == 0 || cols > 32 || !TryResolveSpirvTypeSlots(words, headerEnd, words[pos + 2], depth + 1, out int colSlots))
                    {
                        return false;
                    }

                    slots = (int)cols * colSlots;
                    return slots <= 32;

                case SpirvOpTypeArray:
                    if (wc < 4)
                    {
                        return false;
                    }

                    if (!TryResolveSpirvUintConstant(words, headerEnd, words[pos + 3], out uint len) || len == 0 || len > 32)
                    {
                        return false;
                    }

                    if (!TryResolveSpirvTypeSlots(words, headerEnd, words[pos + 2], depth + 1, out int elemSlots))
                    {
                        return false;
                    }

                    slots = (int)len * elemSlots;
                    return slots <= 32;

                default:
                    return false;
            }
        }

        private static bool TryResolveSpirvUintConstant(ReadOnlySpan<uint> words, int headerEnd, uint constId, out uint value)
        {
            value = 0;

            if (!TryFindSpirvDef(words, headerEnd, constId, out ushort op, out int pos, out int wc) ||
                op != SpirvOpConstant || wc != 4)
            {
                return false;
            }

            if (!TryFindSpirvDef(words, headerEnd, words[pos + 1], out ushort typeOp, out int typePos, out int typeWc) ||
                typeOp != SpirvOpTypeInt || typeWc < 3 || words[typePos + 2] != 32)
            {
                return false;
            }

            value = words[pos + 3];
            return true;
        }

        private static bool TryFindSpirvDef(ReadOnlySpan<uint> words, int headerEnd, uint id, out ushort op, out int pos, out int wc)
        {
            int p = 5;

            while (p < headerEnd)
            {
                uint header = words[p];
                int c = (int)(header >> 16);
                ushort o = (ushort)(header & 0xFFFF);

                if (o == SpirvOpConstant)
                {
                    if (c >= 3 && words[p + 2] == id)
                    {
                        op = o;
                        pos = p;
                        wc = c;
                        return true;
                    }
                }
                else if (o >= 19 && o <= 39)
                {
                    if (c >= 2 && words[p + 1] == id)
                    {
                        op = o;
                        pos = p;
                        wc = c;
                        return true;
                    }
                }

                p += c;
            }

            op = 0;
            pos = 0;
            wc = 0;
            return false;
        }""",
    )

    # 2. PipelineState.cs (C1: prune unreferenced vertex attributes by usedLocationMask, sort by Location, then compact bindings)
    ps = source / PIPELINE_STATE
    once(
        ps,
        """        internal void CanonicalizeVertexInput(VulkanRenderer gd)
        {
            if (!gd.IsMoltenVk ||
                !gd.Capabilities.SupportsExtendedDynamicState ||
                HasTessellationControlShader ||
                Topology == PrimitiveTopology.PatchList)
            {
                return;
            }

            uint attrCount = VertexAttributeDescriptionsCount;
            uint bindingCount = VertexBindingDescriptionsCount;

            if (bindingCount == 0 ||
                attrCount > Constants.MaxVertexAttributes ||
                bindingCount > Constants.MaxVertexBuffers + 1)
            {
                return;
            }

            ReadOnlySpan<VertexInputAttributeDescription> attrs = Internal.VertexAttributeDescriptions.AsSpan();
            Span<VertexInputBindingDescription> bindings = Internal.VertexBindingDescriptions.AsSpan();
            Span<ulong> maxAttrEnd = stackalloc ulong[64];
            maxAttrEnd.Clear();
            ulong usedMask = 0;""",
        """        internal void CanonicalizeVertexInput(VulkanRenderer gd, uint usedLocationMask = uint.MaxValue)
        {
            if (!gd.IsMoltenVk ||
                !gd.Capabilities.SupportsExtendedDynamicState ||
                HasTessellationControlShader ||
                Topology == PrimitiveTopology.PatchList)
            {
                return;
            }

            uint attrCount = VertexAttributeDescriptionsCount;
            uint bindingCount = VertexBindingDescriptionsCount;

            if (bindingCount == 0 ||
                attrCount > Constants.MaxVertexAttributes ||
                bindingCount > Constants.MaxVertexBuffers + 1)
            {
                return;
            }

            Span<VertexInputAttributeDescription> attrs = Internal.VertexAttributeDescriptions.AsSpan();
            Span<VertexInputBindingDescription> bindings = Internal.VertexBindingDescriptions.AsSpan();

            // RewindBox (adapt_vertex_attr_mask_replay_priority_and_cache_launch): drop guest vertex attributes whose
            // location is not consumed by the vertex shader and sort kept attributes by Location before compacting
            // bindings, collapsing UE4 ShadowDepth/DepthOnly/mesh vertex-input variants into one Metal PSO.
            if (usedLocationMask != uint.MaxValue && attrCount > 0)
            {
                Span<VertexInputAttributeDescription> keptAttrs = stackalloc VertexInputAttributeDescription[Constants.MaxVertexAttributes];
                int keptCount = 0;

                for (int i = 0; i < (int)attrCount; i++)
                {
                    VertexInputAttributeDescription attr = attrs[i];

                    if (attr.Location >= 32)
                    {
                        return;
                    }

                    if ((usedLocationMask & (1u << (int)attr.Location)) == 0)
                    {
                        continue;
                    }

                    int insert = keptCount++;

                    while (insert > 0 && keptAttrs[insert - 1].Location > attr.Location)
                    {
                        keptAttrs[insert] = keptAttrs[insert - 1];
                        insert--;
                    }

                    keptAttrs[insert] = attr;
                }

                for (int i = 0; i < keptCount; i++)
                {
                    attrs[i] = keptAttrs[i];
                }

                attrs[keptCount..].Clear();
                attrCount = (uint)keptCount;
                VertexAttributeDescriptionsCount = attrCount;
            }

            Span<ulong> maxAttrEnd = stackalloc ulong[64];
            maxAttrEnd.Clear();
            ulong usedMask = 0;""",
    )

    # 3. PipelineBase.cs (C1: pass _program.VertexInputLocationMask at both graphics canonicalization call sites)
    pb = source / PIPELINE_BASE
    once(
        pb,
        """                    PipelineState canonicalState = _newState;
                    canonicalState.CanonicalizeVertexInput(Gd);
                    legacyPipeline = canonicalState.CreateGraphicsPipeline(Gd, Device, _program, PipelineCache, _renderPass.Get(Cbs).Value);""",
        """                    PipelineState canonicalState = _newState;
                    canonicalState.CanonicalizeVertexInput(Gd, _program.VertexInputLocationMask);
                    legacyPipeline = canonicalState.CreateGraphicsPipeline(Gd, Device, _program, PipelineCache, _renderPass.Get(Cbs).Value);""",
    )
    once(
        pb,
        """                    PipelineState canonicalState = _newState;
                    canonicalState.CanonicalizeVertexInput(Gd);
                    ref PipelineUid key = ref canonicalState.Internal;""",
        """                    PipelineState canonicalState = _newState;
                    canonicalState.CanonicalizeVertexInput(Gd, _program.VertexInputLocationMask);
                    ref PipelineUid key = ref canonicalState.Internal;""",
    )

    # 4. PipelineCacheManager.cs (C3: LowDevicePercent 8->4 + memory-hold Pump recovery; C4: 100 ms bounded worker main-lock wait)
    pcm = source / PIPELINE_CACHE_MANAGER
    once(
        pcm,
        """            if (wait && !_disposed)
            {
                _mainLookupStop ??= () => _disposed || Volatile.Read(ref _mainCheckpointHolders) != 0;
                int outcome = MainLookupLockWait.Wait(mainLock, _mainLookupStop, MainLookupLockWait.BoundTicks, out waitedTicks);

                if (outcome == 1)
                {
                    target = MainCache;
                    entered = true;
                }
                else if (outcome == 0 && !_disposed)
                {
                    // A holder announced itself (checkpoint, share, load): the side cache, or main if it is free again.
                    entered = EnterMainCreation(mainLock, true, out target);
                }
            }""",
        """            if (!_disposed)
            {
                _mainLookupStop ??= () => _disposed || Volatile.Read(ref _mainCheckpointHolders) != 0;

                if (wait)
                {
                    int outcome = MainLookupLockWait.Wait(mainLock, _mainLookupStop, MainLookupLockWait.BoundTicks, out waitedTicks);

                    if (outcome == 1)
                    {
                        target = MainCache;
                        entered = true;
                    }
                    else if (outcome == 0 && !_disposed)
                    {
                        // A holder announced itself (checkpoint, share, load): the side cache, or main if it is free again.
                        entered = EnterMainCreation(mainLock, true, out target);
                    }
                }
                else
                {
                    // RewindBox (adapt_vertex_attr_mask_replay_priority_and_cache_launch): non-demand background workers
                    // previously waited 0 ms on brief main-lock contention and immediately recompiled in their own cache.
                    // Bound the retry to 100 ms, aborting immediately on a checkpoint/share/dispose, without altering
                    // demand-thread MainLookupLockWait counters.
                    long start = System.Diagnostics.Stopwatch.GetTimestamp();
                    int outcome;

                    while (true)
                    {
                        if (_mainLookupStop())
                        {
                            outcome = 0;
                            break;
                        }

                        if (mainLock.TryEnter(1))
                        {
                            outcome = 1;
                            break;
                        }

                        if (System.Diagnostics.Stopwatch.GetTimestamp() - start >= MainLookupLockWait.WorkerBoundTicks)
                        {
                            outcome = -1;
                            break;
                        }
                    }

                    waitedTicks = System.Diagnostics.Stopwatch.GetTimestamp() - start;

                    if (outcome == 1)
                    {
                        target = MainCache;
                        entered = true;
                    }
                    else if (outcome == 0 && !_disposed)
                    {
                        entered = EnterMainCreation(mainLock, true, out target);
                    }
                }
            }""",
    )
    once(
        pcm,
        """            internal const int BoundMs = 300;
            internal static readonly long BoundTicks = System.Diagnostics.Stopwatch.Frequency * BoundMs / 1000;""",
        """            internal const int BoundMs = 300;
            internal static readonly long BoundTicks = System.Diagnostics.Stopwatch.Frequency * BoundMs / 1000;
            internal const int WorkerBoundMs = 100;
            internal static readonly long WorkerBoundTicks = System.Diagnostics.Stopwatch.Frequency * WorkerBoundMs / 1000;""",
    )
    once(
        pcm,
        """        internal const uint VisibleDrawStallMs = 100;
        internal const int LowDevicePercent = 8;""",
        """        internal const uint VisibleDrawStallMs = 100;
        // RewindBox (adapt_vertex_attr_mask_replay_priority_and_cache_launch): 8 GiB iPhones sit at 6-8% device
        // memorystatus during normal steady-state gameplay (with 2-3 GiB process headroom), which stalled both
        // variant replay (1,398/1,555 left planned) and ShareWithMain (201 duplicate compiles). Pause only <= 4%.
        internal const int LowDevicePercent = 4;""",
    )
    once(
        pcm,
        """                // RewindBox (adapt_replay_active_programs): this program is drawn now; its other recorded states go first.
                if (firstNote && Activate(program))
                {
                    ThreadPool.UnsafeQueueUserWorkItem(_ => Pump(), null);
                }""",
        """                // RewindBox (adapt_replay_active_programs): this program is drawn now; its other recorded states go first.
                bool wakeFromHold = !_stopped && _inFlight == 0 && MemoryHolds != 0 &&
                    (_active.Count != 0 || _ready.Count != 0) && _devicePercent() > LowDevicePercent;
                if ((firstNote && Activate(program)) || wakeFromHold)
                {
                    ThreadPool.UnsafeQueueUserWorkItem(_ => Pump(), null);
                }""",
    )
    once(
        pcm,
        """                if ((Activate(record.Program) || resume) && !_stopped)
                {
                    ThreadPool.UnsafeQueueUserWorkItem(_ => Pump(), null);
                }""",
        """                bool wakeFromHold = _inFlight == 0 && MemoryHolds != 0 &&
                    (_active.Count != 0 || _ready.Count != 0) && _devicePercent() > LowDevicePercent;
                if ((Activate(record.Program) || resume || wakeFromHold) && !_stopped)
                {
                    ThreadPool.UnsafeQueueUserWorkItem(_ => Pump(), null);
                }""",
    )

    # 5. BackgroundCompilationScheduler.cs (C3: HighWarmupBurst 4 -> 1 so slow cached compute warm-ups don't starve replays)
    bgs = source / BG_SCHEDULER
    once(
        bgs,
        """            private int _highWarmupsSincePrebuild;
            private const int HighWarmupBurst = 4;""",
        """            private int _highWarmupsSincePrebuild;
            // RewindBox (adapt_vertex_attr_mask_replay_priority_and_cache_launch): cached compute warm-ups average
            // 2.5-5 s on the BelowNormal worker vs 181 ms per recorded graphics variant replay; alternating 1:1
            // cuts replay queue-wait latency ~4x while keeping cached compute warm-ups advancing continuously.
            private const int HighWarmupBurst = 1;""",
    )

    # 6. ProgramQueue.cs (C5: MaxConcurrentCompilations 8 -> 32 + immediate publish when Create is already linked)
    pq = source / PROGRAM_QUEUE
    once(
        pq,
        """        private const int MaxConcurrentCompilations = 8;""",
        """        // RewindBox (adapt_vertex_attr_mask_replay_priority_and_cache_launch): match Vulkan's 32-slot
        // ParallelDiskCacheLoader queue so launch shader validation is not throttled to 8 programs at a time.
        private const int MaxConcurrentCompilations = 32;""",
    )
    once(
        pq,
        """                else
                {
                    program.Threaded.Base = program.Create(_renderer);
                    _created++; // RewindBox (adapt_draw_wait_lanes)
                }

                _inProgress.Add(program.Threaded);""",
        """                else
                {
                    program.Threaded.Base = program.Create(_renderer);
                    _created++; // RewindBox (adapt_draw_wait_lanes)

                    ProgramLinkStatus initialStatus = program.Threaded.Base.CheckProgramLink(false);

                    if (initialStatus != ProgramLinkStatus.Incomplete)
                    {
                        program.Threaded.PublishLinkStatus(initialStatus, false);
                        program.Threaded.Compiled = true;
                        i--;
                        continue;
                    }
                }

                _inProgress.Add(program.Threaded);""",
    )

    # 7. ParallelDiskCacheLoader.cs (C5: non-blocking PeekLinkStatus in CheckCompilation)
    dl = source / DISK_LOADER
    once(
        dl,
        """            while (_validationQueue.Count > _vulkanMinInFlightValidation && _validationQueue.TryPeek(out ProgramEntry entry))
            {
                ProgramLinkStatus result = entry.CachedProgram.HostProgram.CheckProgramLink(false);""",
        """            while (_validationQueue.Count > _vulkanMinInFlightValidation && _validationQueue.TryPeek(out ProgramEntry entry))
            {
                // RewindBox (adapt_vertex_attr_mask_replay_priority_and_cache_launch): avoid synchronous InvokeCommand
                // render-thread round trips while draining already-linked cached programs (1,689 sync waits / 902 ms
                // on Hogwarts; accelerates large ~12.6k SSBU cache loads).
                ProgramLinkStatus result = entry.CachedProgram.HostProgram.PeekLinkStatus();""",
    )

    # 8. BufferHolder.cs (B5: off-LOH NativeMemory scratch for multi-page UploadPendingData >= 64 KiB)
    bh = source / BUFFER_HOLDER
    once(
        bh,
        """        private void UploadPendingData(CommandBufferScoped cbs, int offset, int size)
        {
            List<BufferMirrorRangeList.Range> ranges = _pendingDataRanges.FindOverlaps(offset, size);

            if (ranges != null)
            {
                // A nested render-pass submission may clear the mirrors while
                // uploading. Keep the rented pages alive for this whole batch.
                _pendingDataRanges.Remove(offset, size);
                _pendingUploadDepth++;
                byte[] scratch = null;

                try
                {
                    foreach (BufferMirrorRangeList.Range range in ranges)
                    {
                        int rangeOffset = Math.Max(offset, range.Offset);
                        int rangeSize = Math.Min(offset + size, range.End) - rangeOffset;

                        if (rangeSize <= 0)
                        {
                            continue;
                        }

                        int startPage = rangeOffset >> PendingPageShift;
                        int endPage = (rangeOffset + rangeSize - 1) >> PendingPageShift;
                        ReadOnlySpan<byte> span;

                        if (startPage == endPage)
                        {
                            span = _pendingPages[startPage].AsSpan(rangeOffset & PendingPageMask, rangeSize);
                        }
                        else
                        {
                            if (scratch == null || scratch.Length < rangeSize)
                            {
                                if (scratch != null)
                                {
                                    ArrayPool<byte>.Shared.Return(scratch);
                                }

                                scratch = ArrayPool<byte>.Shared.Rent(rangeSize);
                            }

                            CopyPendingTo(rangeOffset, scratch.AsSpan(0, rangeSize));
                            span = scratch.AsSpan(0, rangeSize);
                        }

                        if (_gd.PipelineInternal.CurrentCommandBuffer.CommandBuffer.Handle == cbs.CommandBuffer.Handle)
                        {
                            SetData(rangeOffset, span, cbs, _gd.PipelineInternal.EndActiveRenderPassDelegate, false);
                        }
                        else
                        {
                            SetData(rangeOffset, span, cbs, null, false);
                        }
                    }
                }
                finally
                {
                    if (scratch != null)
                    {
                        ArrayPool<byte>.Shared.Return(scratch);
                    }

                    _pendingUploadDepth--;
                }
            }
        }""",
        """        private unsafe void UploadPendingData(CommandBufferScoped cbs, int offset, int size)
        {
            List<BufferMirrorRangeList.Range> ranges = _pendingDataRanges.FindOverlaps(offset, size);

            if (ranges != null)
            {
                // A nested render-pass submission may clear the mirrors while
                // uploading. Keep the rented pages alive for this whole batch.
                _pendingDataRanges.Remove(offset, size);
                _pendingUploadDepth++;
                byte[] scratch = null;
                void* nativeScratch = null;
                int nativeScratchCapacity = 0;

                try
                {
                    foreach (BufferMirrorRangeList.Range range in ranges)
                    {
                        int rangeOffset = Math.Max(offset, range.Offset);
                        int rangeSize = Math.Min(offset + size, range.End) - rangeOffset;

                        if (rangeSize <= 0)
                        {
                            continue;
                        }

                        int startPage = rangeOffset >> PendingPageShift;
                        int endPage = (rangeOffset + rangeSize - 1) >> PendingPageShift;
                        ReadOnlySpan<byte> span;

                        if (startPage == endPage)
                        {
                            span = _pendingPages[startPage].AsSpan(rangeOffset & PendingPageMask, rangeSize);
                        }
                        else if (rangeSize >= 65536)
                        {
                            // RewindBox (adapt_vertex_attr_mask_replay_priority_and_cache_launch): keep multi-page
                            // uploads >= 64 KiB off ArrayPool<byte>.Shared LOH buckets so they cannot accumulate and
                            // fragment Gen2 LOH when MemoryPressure.High triggers pool trimming.
                            if (nativeScratch == null || nativeScratchCapacity < rangeSize)
                            {
                                if (nativeScratch != null)
                                {
                                    NativeMemory.Free(nativeScratch);
                                    nativeScratch = null;
                                    nativeScratchCapacity = 0;
                                }

                                nativeScratch = NativeMemory.Alloc((nuint)rangeSize);
                                nativeScratchCapacity = rangeSize;
                            }

                            Span<byte> nativeSpan = new(nativeScratch, rangeSize);
                            CopyPendingTo(rangeOffset, nativeSpan);
                            span = nativeSpan;
                        }
                        else
                        {
                            if (scratch == null || scratch.Length < rangeSize)
                            {
                                if (scratch != null)
                                {
                                    ArrayPool<byte>.Shared.Return(scratch);
                                }

                                scratch = ArrayPool<byte>.Shared.Rent(rangeSize);
                            }

                            CopyPendingTo(rangeOffset, scratch.AsSpan(0, rangeSize));
                            span = scratch.AsSpan(0, rangeSize);
                        }

                        if (_gd.PipelineInternal.CurrentCommandBuffer.CommandBuffer.Handle == cbs.CommandBuffer.Handle)
                        {
                            SetData(rangeOffset, span, cbs, _gd.PipelineInternal.EndActiveRenderPassDelegate, false);
                        }
                        else
                        {
                            SetData(rangeOffset, span, cbs, null, false);
                        }
                    }
                }
                finally
                {
                    if (nativeScratch != null)
                    {
                        NativeMemory.Free(nativeScratch);
                    }

                    if (scratch != null)
                    {
                        ArrayPool<byte>.Shared.Return(scratch);
                    }

                    _pendingUploadDepth--;
                }
            }
        }""",
    )

    return [source / rel for rel in BASELINE]
