"""IPA 853 follow-up: seven narrowly scoped stability paths on the recovered 840 cache baseline.

Compute: existing exact-layout/code sibling loans, empty specialization only; per-group single flight and historical slow warmup FIFO.
Pacing: recover after sustained verified cadence/latency; accept complementary 17/50 pairs only after a learned offset.
Vertex: native unused binding compaction, exact attribute invalidation, original guest keys and journal retained.
Sync/pass: confirmed one-shot fences only; identical single-color pass without query/TF/feedback/skip, existing barriers and flushes.
RAM: earlier bounded cold pool texture release; no live/GPU-authored data or new memory budget.
Persistence: small paused cache real growth only, active play and close unchanged.
GC: cleared exact-size scratch reuse, native journal stack record; no GC policy changes.
Physical-device validation remains outstanding.
"""
import hashlib

from adapt_session import once

BASELINE = {
    'src/Ryujinx.Graphics.Vulkan/PipelineCacheManager.cs': '0520e1157fa71a50fa064620f20d095b9f973dd0a2cb48cc088a5e562ff9a856',
    'src/Ryujinx.Graphics.Vulkan/PipelineState.cs': '7ad152350e51618bf6bb0fae4778659068a212192fa06ee499ccd3dda4ccdbf7',
    'src/Ryujinx.Graphics.Vulkan/BackgroundCompilationScheduler.cs': '024ef8912d9c0cc0a0ac61257409d6a7e07ce0476270b9ec9d2982c513fde46e',
    'src/Ryujinx.Graphics.Vulkan/ShaderCollection.cs': 'ab0a0768ad98176dc09f990e176af08256b5b82d3b3fe8f1918e9af97365de5e',
    'src/Ryujinx.Graphics.Vulkan/Window.cs': 'c2628234016932c8ca75fbace61bb4f5724f08108d592a265d02406fc1c4eab4',
    'src/Ryujinx.Graphics.Vulkan/FenceHolder.cs': '11d42db6380f077dc5ea100c0cb573a0b995531424b25efdc23c1497f7a6d0f4',
    'src/Ryujinx.Graphics.Vulkan/MultiFenceHolder.cs': '4f3818066c4b1e025a21f6dada22dd96ef7bfea2ae7243449ec2d1f17d90ce85',
    'src/Ryujinx.Graphics.Vulkan/PipelineBase.cs': '77623c855c07481d5c139aba4551cd5053384761112ca8c05052ebeb2799527d',
    'src/Ryujinx.Graphics.Vulkan/FramebufferParams.cs': '072fa1e241d1e52ddea28610aa19f44d45f596ec3148800bdf4e283ecd28c42c',
    'src/Ryujinx.Graphics.Vulkan/PipelineFull.cs': '280407e38cf7fe8c6fb66c29e1b931ac5dbe07d8c9f9a0e7824bd7cbdebec40e',
    'src/Ryujinx.Graphics.Gpu/GpuContext.cs': '9667e0d4fc65b02628d662c117edb84d06ab647a02cd8c011d9439bb527aa4fa',
    'src/Ryujinx.Graphics.Gpu/Image/TextureBindingsArrayCache.cs': 'c7862e23a57175e456dc6d6483eb572ad6fe29bc8cb680fd77edbad800548c81',
}

PATCHES = {
    'src/Ryujinx.Graphics.Vulkan/PipelineCacheManager.cs': (
        (
            '            long sinceMs = now - Interlocked.Read(ref _mainWrittenTimestamp);\n'
            '            // RewindBox (adapt_pause_checkpoint_growth): a pause rewrites the whole file only for 8 MiB of new content (IPA 724:\n'
            '            // 793 MiB in 10.9 s for +1.06 MiB, the game resumed into it); smaller growth waits for a play checkpoint or the close.\n'
            '            bool write = pause\n'
            '                ? grown >= MainCheckpointMinimumGrowthBytes\n'
            '                : grown >= MainCheckpointMinimumGrowthBytes || (grown > 0 && sinceMs >= MainCheckpointStaleMs);\n'
            '\n'
            '            Ryujinx.Common.EmbeddedLaunchDiagnostics.Record(\n',
            '            long sinceMs = now - Interlocked.Read(ref _mainWrittenTimestamp);\n'
            '            // RewindBox (adapt_pause_checkpoint_growth): a pause rewrites the whole file only for 8 MiB of new content (IPA 724:\n'
            '            // 793 MiB in 10.9 s for +1.06 MiB, the game resumed into it); smaller growth waits for a play checkpoint or the close.\n'
            '            // IPA 853 paused with 107.63 MiB and +1.01 MiB after 397 s. The large-cache guard\n'
            '            // was designed for a 793 MiB rewrite. A bounded small-cache pause may preserve real growth earlier.\n'
            '            // Active play, native budgets and the close path remain unchanged.\n'
            '            bool smallPauseGrowth = size <= 128L * 1024 * 1024 && grown >= 512L * 1024 && sinceMs >= 180_000;\n'
            '            bool write = pause\n'
            '                ? grown >= MainCheckpointMinimumGrowthBytes || smallPauseGrowth\n'
            '                : grown >= MainCheckpointMinimumGrowthBytes || (grown > 0 && sinceMs >= MainCheckpointStaleMs);\n'
            '\n'
            '            Ryujinx.Common.EmbeddedLaunchDiagnostics.Record(\n',
        ),
        (
            '            }\n'
            '        }\n'
            '\n'
            '        // Called after a pipeline compilation (50 ms or more), on the thread that built it.\n'
            '        public void NotePipelineBuild(ulong key, double elapsedMs, bool mainCache)\n'
            '        {\n',
            '            }\n'
            '        }\n'
            '\n'
            '        // Populated synchronously before the scheduler starts; no writes to _earlierBuilds during play.\n'
            '        internal bool WasSlowBuild(ulong key) => _earlierBuilds.Contains(key);\n'
            '\n'
            '        // Called after a pipeline compilation (50 ms or more), on the thread that built it.\n'
            '        public void NotePipelineBuild(ulong key, double elapsedMs, bool mainCache)\n'
            '        {\n',
        ),
        (
            '                {\n'
            '                    try\n'
            '                    {\n'
            '                        byte[] record = new byte[12];\n'
            '                        BitConverter.TryWriteBytes(record.AsSpan(0, 8), key);\n'
            '                        BitConverter.TryWriteBytes(record.AsSpan(8, 4), _buildSession);\n'
            '\n'
            '                        using FileStream stream = new(_buildJournalPath, FileMode.Append, FileAccess.Write, FileShare.Read);\n'
            '                        stream.Write(record);\n',
            '                {\n'
            '                    try\n'
            '                    {\n'
            '                        Span<byte> record = stackalloc byte[12];\n'
            '                        BitConverter.TryWriteBytes(record[..8], key);\n'
            '                        BitConverter.TryWriteBytes(record[8..], _buildSession);\n'
            '\n'
            '                        using FileStream stream = new(_buildJournalPath, FileMode.Append, FileAccess.Write, FileShare.Read);\n'
            '                        stream.Write(record);\n',
        ),
    ),
    'src/Ryujinx.Graphics.Vulkan/PipelineState.cs': (
        (
            '                return null;\n'
            '            }\n'
            '\n'
            '            using var pipelineMeasurement = PD.Measure(PD.Phase.ComputePipelineBuild);\n'
            '            long buildStart = System.Diagnostics.Stopwatch.GetTimestamp(); // RewindBox (adapt_pipeline_cache_growth)\n'
            '            BeginBuildTiming(); // RewindBox (adapt_build_journal_load_wait)\n',
            '                return null;\n'
            '            }\n'
            '\n'
            '            // Only a miss for the same unspecialized guest code/layout is serialized.\n'
            '            // Recheck after taking the gate: another worker may already have built it.\n'
            '            object gate = SpecializationData.Length == 0 ? program.ComputeCompilationGate : null;\n'
            '            if (gate != null)\n'
            '            {\n'
            '                lock (gate)\n'
            '                {\n'
            '                    if (program.TryGetComputePipeline(ref SpecializationData, out pipeline))\n'
            '                    {\n'
            '                        return pipeline;\n'
            '                    }\n'
            '\n'
            '                    return CreateComputePipelineCore(gd, device, program, cache, throwOnError, cachePipelineFailure);\n'
            '                }\n'
            '            }\n'
            '\n'
            '            return CreateComputePipelineCore(gd, device, program, cache, throwOnError, cachePipelineFailure);\n'
            '        }\n'
            '\n'
            '        private unsafe Auto<DisposablePipeline> CreateComputePipelineCore(\n'
            '            VulkanRenderer gd, Device device, ShaderCollection program, PipelineCache cache,\n'
            '            bool throwOnError, bool cachePipelineFailure)\n'
            '        {\n'
            '            Auto<DisposablePipeline> pipeline;\n'
            '            using var pipelineMeasurement = PD.Measure(PD.Phase.ComputePipelineBuild);\n'
            '            long buildStart = System.Diagnostics.Stopwatch.GetTimestamp(); // RewindBox (adapt_pipeline_cache_growth)\n'
            '            BeginBuildTiming(); // RewindBox (adapt_build_journal_load_wait)\n',
        ),
        (
            '\n'
            "        // RewindBox (adapt_pipeline_cache_growth): the program's StableHash with its specialization data, kept apart from the\n"
            '        // graphics keys, the same for the same compute pipeline in every session.\n'
            '        private ulong ComputeBuildKey(ShaderCollection program)\n'
            '        {\n'
            '            Ryujinx.Common.Hash128 spec = Ryujinx.Common.Hash128.ComputeHash(SpecializationData.Span);\n'
            '\n'
            '            return ((spec.Low ^ program.StableHash ^ 0xC0FFEE0DDBA11C0DUL) * 0x9E3779B97F4A7C15UL) ^ spec.High;\n'
            '        }\n'
            '\n'
            '        public unsafe Auto<DisposablePipeline> CreateGraphicsPipeline(\n',
            '\n'
            "        // RewindBox (adapt_pipeline_cache_growth): the program's StableHash with its specialization data, kept apart from the\n"
            '        // graphics keys, the same for the same compute pipeline in every session.\n'
            '        private ulong ComputeBuildKey(ShaderCollection program) => ComputeBuildKey(program.StableHash, SpecializationData.Span);\n'
            '\n'
            '        internal static ulong ComputeBuildKey(ulong programHash, ReadOnlySpan<byte> specializationData)\n'
            '        {\n'
            '            Ryujinx.Common.Hash128 spec = Ryujinx.Common.Hash128.ComputeHash(specializationData);\n'
            '\n'
            '            return ((spec.Low ^ programHash ^ 0xC0FFEE0DDBA11C0DUL) * 0x9E3779B97F4A7C15UL) ^ spec.High;\n'
            '        }\n'
            '\n'
            '        public unsafe Auto<DisposablePipeline> CreateGraphicsPipeline(\n',
        ),
        (
            '                    VertexBindingDescriptionCount = VertexBindingDescriptionsCount,\n'
            '                    PVertexBindingDescriptions = pVertexBindingDescriptions,\n'
            '                };\n'
            '\n'
            '                // Using patches topology without a tessellation shader is invalid.\n'
            '                // If we find such a case, return null pipeline to skip the draw.\n',
            '                    VertexBindingDescriptionCount = VertexBindingDescriptionsCount,\n'
            '                    PVertexBindingDescriptions = pVertexBindingDescriptions,\n'
            '                };\n'
            '\n'
            '                // Unreferenced bindings cannot feed a vertex attribute. Compact ONLY the native descriptor\n'
            '                // on the ordinary MoltenVK vertex path; leave guest pipeline keys and journal bytes intact.\n'
            '                VertexInputBindingDescription* compactBindings = stackalloc VertexInputBindingDescription[Constants.MaxVertexBuffers + 1];\n'
            '                if (isMoltenVk && !HasTessellationControlShader && Topology != PrimitiveTopology.PatchList &&\n'
            '                    VertexAttributeDescriptionsCount > 0 && VertexBindingDescriptionsCount > 0 &&\n'
            '                    VertexBindingDescriptionsCount <= Constants.MaxVertexBuffers + 1)\n'
            '                {\n'
            '                    ulong used = 0;\n'
            '                    bool valid = true;\n'
            '                    for (int i = 0; i < VertexAttributeDescriptionsCount; i++)\n'
            '                    {\n'
            '                        uint binding = pVertexAttributeDescriptions2[i].Binding;\n'
            '                        if (binding >= 64)\n'
            '                        {\n'
            '                            valid = false;\n'
            '                            break;\n'
            '                        }\n'
            '\n'
            '                        used |= 1UL << (int)binding;\n'
            '                    }\n'
            '\n'
            '                    ulong found = 0;\n'
            '                    int compactCount = 0;\n'
            '                    for (int i = 0; valid && i < VertexBindingDescriptionsCount; i++)\n'
            '                    {\n'
            '                        VertexInputBindingDescription binding = pVertexBindingDescriptions[i];\n'
            '                        if (binding.Binding >= 64)\n'
            '                        {\n'
            '                            valid = false;\n'
            '                            break;\n'
            '                        }\n'
            '\n'
            '                        ulong bit = 1UL << (int)binding.Binding;\n'
            '                        if ((used & bit) != 0)\n'
            '                        {\n'
            '                            if ((found & bit) != 0)\n'
            '                            {\n'
            '                                valid = false;\n'
            '                                break;\n'
            '                            }\n'
            '\n'
            '                            found |= bit;\n'
            '                            compactBindings[compactCount++] = binding;\n'
            '                        }\n'
            '                    }\n'
            '\n'
            '                    if (valid && found == used && compactCount < VertexBindingDescriptionsCount)\n'
            '                    {\n'
            '                        vertexInputState.VertexBindingDescriptionCount = (uint)compactCount;\n'
            '                        vertexInputState.PVertexBindingDescriptions = compactBindings;\n'
            '                    }\n'
            '                }\n'
            '\n'
            '                // Using patches topology without a tessellation shader is invalid.\n'
            '                // If we find such a case, return null pipeline to skip the draw.\n',
        ),
    ),
    'src/Ryujinx.Graphics.Vulkan/BackgroundCompilationScheduler.cs': (
        (
            '\n'
            '        // RewindBox (adapt_render_thread_compile_relief): prebuild is work known in advance to be drawn (a recorded\n'
            '        // state): taken after the high priority compiles and before the low priority, speculative ones.\n'
            '        public Task SchedulePipelineCompile(Action<PipelineCache> action, bool highPriority = false, bool demanded = false, bool prebuild = false)\n'
            '        {\n'
            '            // RewindBox (adapt_setprogram_warmup): the cache upkeep (checkpoint save, recycle under PipelineCreationLock) runs\n'
            '            // after the work item completes, so a draw waiting for this compile never waits for cache persistence.\n',
            '\n'
            '        // RewindBox (adapt_render_thread_compile_relief): prebuild is work known in advance to be drawn (a recorded\n'
            '        // state): taken after the high priority compiles and before the low priority, speculative ones.\n'
            '        public Task SchedulePipelineCompile(Action<PipelineCache> action, bool highPriority = false, bool demanded = false, bool prebuild = false, bool preferWarmup = false)\n'
            '        {\n'
            '            // RewindBox (adapt_setprogram_warmup): the cache upkeep (checkpoint save, recycle under PipelineCreationLock) runs\n'
            '            // after the work item completes, so a draw waiting for this compile never waits for cache persistence.\n',
        ),
        (
            '                highPriority,\n'
            '                demanded,\n'
            '                workerIndex => _pipelineCacheManager.NotifyWorkerPipelineCreated(workerIndex),\n'
            '                prebuild);\n'
            '        }\n'
            '\n'
            '        public void PromoteShaderCompile(Task task)\n',
            '                highPriority,\n'
            '                demanded,\n'
            '                workerIndex => _pipelineCacheManager.NotifyWorkerPipelineCreated(workerIndex),\n'
            '                prebuild, preferWarmup);\n'
            '        }\n'
            '\n'
            '        public void PromoteShaderCompile(Task task)\n',
        ),
        (
            '\n'
            '                public TaskCompletionSource<bool> Completion { get; }\n'
            '                public LinkedListNode<WorkItem> Node { get; set; }\n'
            '                public bool Demanded { get; set; }\n'
            '\n'
            '                public WorkItem(Action<int> action, Action<int> afterCompletion = null)\n',
            '\n'
            '                public TaskCompletionSource<bool> Completion { get; }\n'
            '                public LinkedListNode<WorkItem> Node { get; set; }\n'
            '                public bool PreferWarmup;\n'
            '                public bool Demanded { get; set; }\n'
            '\n'
            '                public WorkItem(Action<int> action, Action<int> afterCompletion = null)\n',
        ),
        (
            '            }\n'
            '\n'
            '            public Task Schedule(Action<int> action, bool highPriority, bool demanded = false, Action<int> afterCompletion = null,\n'
            '                bool prebuild = false)\n'
            '            {\n'
            '                WorkItem item = new(action, afterCompletion);\n'
            '\n',
            '            }\n'
            '\n'
            '            public Task Schedule(Action<int> action, bool highPriority, bool demanded = false, Action<int> afterCompletion = null,\n'
            '                bool prebuild = false, bool preferWarmup = false)\n'
            '            {\n'
            '                WorkItem item = new(action, afterCompletion);\n'
            '\n',
        ),
        (
            '\n'
            '                    _scheduled.Add(item.Completion.Task, item);\n'
            '\n'
            '                    Enqueue(item, demanded, highPriority, prebuild);\n'
            '\n'
            '                    Monitor.PulseAll(_queueLock);\n'
            '                }\n',
            '\n'
            '                    _scheduled.Add(item.Completion.Task, item);\n'
            '\n'
            '                    Enqueue(item, demanded, highPriority, prebuild, preferWarmup);\n'
            '\n'
            '                    Monitor.PulseAll(_queueLock);\n'
            '                }\n',
        ),
        (
            '                return true;\n'
            '            }\n'
            '\n'
            '            private void Enqueue(WorkItem item, bool demanded, bool highPriority, bool prebuild = false)\n'
            '            {\n'
            '                LinkedList<WorkItem> queue = demanded\n'
            '                    ? _demandQueue\n',
            '                return true;\n'
            '            }\n'
            '\n'
            '            private void Enqueue(WorkItem item, bool demanded, bool highPriority, bool prebuild = false, bool preferWarmup = false)\n'
            '            {\n'
            '                LinkedList<WorkItem> queue = demanded\n'
            '                    ? _demandQueue\n',
        ),
        (
            '                            : _lowPriorityQueue;\n'
            '\n'
            '                item.Demanded = demanded;\n'
            '                item.Node = queue.AddLast(item);\n'
            '            }\n'
            '\n'
            '            private void WorkerLoop(int workerIndex, bool demandOnly)\n',
            '                            : _lowPriorityQueue;\n'
            '\n'
            '                item.Demanded = demanded;\n'
            '                item.PreferWarmup = !demanded && highPriority && preferWarmup;\n'
            '                if (item.PreferWarmup)\n'
            '                {\n'
            '                    LinkedListNode<WorkItem> firstOrdinary = queue.First;\n'
            '                    while (firstOrdinary != null && firstOrdinary.Value.PreferWarmup)\n'
            '                    {\n'
            '                        firstOrdinary = firstOrdinary.Next;\n'
            '                    }\n'
            '\n'
            '                    item.Node = firstOrdinary != null ? queue.AddBefore(firstOrdinary, item) : queue.AddLast(item);\n'
            '                }\n'
            '                else\n'
            '                {\n'
            '                    item.Node = queue.AddLast(item);\n'
            '                }\n'
            '            }\n'
            '\n'
            '            private void WorkerLoop(int workerIndex, bool demandOnly)\n',
        ),
    ),
    'src/Ryujinx.Graphics.Vulkan/ShaderCollection.cs': (
        (
            '        // layout entry (one guest program translated again for a specialization that left its code unchanged). They are\n'
            '        // the same host program: a pipeline one of them holds for a state serves the others (TryGetGraphicsPipeline).\n'
            '        private PipelineSiblings<ShaderCollection>.Group _siblings;\n'
            '        private PipelineLoans<DisposablePipeline> _loans; // pipelines taken from a sibling; under _pipelineCacheLock\n'
            '\n'
            '        public PipelineLayout PipelineLayout => _plce.PipelineLayout;\n',
            '        // layout entry (one guest program translated again for a specialization that left its code unchanged). They are\n'
            '        // the same host program: a pipeline one of them holds for a state serves the others (TryGetGraphicsPipeline).\n'
            '        private PipelineSiblings<ShaderCollection>.Group _siblings;\n'
            '        private bool _cachedSlowComputeWarmup;\n'
            '\n'
            '        internal object ComputeCompilationGate => IsCompute && SpecDescriptions == null ? _siblings : null;\n'
            '        private PipelineLoans<DisposablePipeline> _loans; // pipelines taken from a sibling; under _pipelineCacheLock\n'
            '\n'
            '        public PipelineLayout PipelineLayout => _plce.PipelineLayout;\n',
        ),
        (
            '            // RewindBox (adapt_pipeline_variant_replay): states drawn late are recorded; a cached program replays them.\n'
            '            _recordsVariants = !IsCompute;\n'
            '\n'
            '            if (!IsCompute)\n'
            '            {\n'
            '                // RewindBox (adapt_sibling_pipelines)\n'
            '                _siblings = PipelineSiblings<ShaderCollection>.Join(_plce, identity, this);\n'
            '            }\n'
            '\n'
            '            if (fromCache && !IsCompute && compileInBackground)\n'
            '            {\n',
            '            // RewindBox (adapt_pipeline_variant_replay): states drawn late are recorded; a cached program replays them.\n'
            '            _recordsVariants = !IsCompute;\n'
            '\n'
            '            if (!IsCompute || (gd.IsMoltenVk && compileInBackground && SpecDescriptions == null))\n'
            '            {\n'
            '                // Same live layout entry and code identity; only unspecialized guest compute programs join.\n'
            '                _siblings = PipelineSiblings<ShaderCollection>.Join(_plce, identity, this);\n'
            '            }\n'
            '\n'
            '            _cachedSlowComputeWarmup = IsCompute && fromCache && compileInBackground &&\n'
            '                gd.PipelineCacheManager?.WasSlowBuild(PipelineState.ComputeBuildKey(StableHash, ReadOnlySpan<byte>.Empty)) == true;\n'
            '\n'
            '            if (fromCache && !IsCompute && compileInBackground)\n'
            '            {\n',
        ),
        (
            '                    {\n'
            '                        CreateBackgroundGraphicsPipeline(pipelineCache);\n'
            '                    }\n'
            '                }, highPriority, demanded);\n'
            '\n'
            '                Volatile.Write(ref _initialPipelineCompileTask, pipelineCompileTask);\n'
            '\n',
            '                    {\n'
            '                        CreateBackgroundGraphicsPipeline(pipelineCache);\n'
            '                    }\n'
            '                }, highPriority, demanded, preferWarmup: _cachedSlowComputeWarmup);\n'
            '\n'
            '                Volatile.Write(ref _initialPipelineCompileTask, pipelineCompileTask);\n'
            '\n',
        ),
        (
            '        }\n'
            '\n'
            '        private Task RunBackgroundPipelineCompile(Action<PipelineCache> compileAction, bool highPriority, bool demanded = false,\n'
            '            bool prebuild = false)\n'
            '        {\n'
            '            return _gd.BackgroundCompilationScheduler.SchedulePipelineCompile(compileAction, highPriority, demanded, prebuild);\n'
            '        }\n'
            '\n'
            '        // RewindBox (adapt_render_thread_compile_relief): a draw that may skip waits at most timeoutMs for the compile\n',
            '        }\n'
            '\n'
            '        private Task RunBackgroundPipelineCompile(Action<PipelineCache> compileAction, bool highPriority, bool demanded = false,\n'
            '            bool prebuild = false, bool preferWarmup = false)\n'
            '        {\n'
            '            return _gd.BackgroundCompilationScheduler.SchedulePipelineCompile(compileAction, highPriority, demanded, prebuild, preferWarmup);\n'
            '        }\n'
            '\n'
            '        // RewindBox (adapt_render_thread_compile_relief): a draw that may skip waits at most timeoutMs for the compile\n',
        ),
        (
            '\n'
            '        public bool TryGetComputePipeline(ref SpecData key, out Auto<DisposablePipeline> pipeline)\n'
            '        {\n'
            '            lock (_pipelineCacheLock)\n'
            '            {\n'
            '                if (_computePipelineCache == null)\n',
            '\n'
            '        public bool TryGetComputePipeline(ref SpecData key, out Auto<DisposablePipeline> pipeline)\n'
            '        {\n'
            '            if (TryGetOwnComputePipeline(ref key, out pipeline))\n'
            '            {\n'
            '                return true;\n'
            '            }\n'
            '\n'
            '            PipelineSiblings<ShaderCollection>.Group siblings = _siblings;\n'
            '            if (!IsCompute || SpecDescriptions != null || key.Length != 0 || siblings == null || siblings.Count < 2)\n'
            '            {\n'
            '                return false;\n'
            '            }\n'
            '\n'
            '            foreach (ShaderCollection sibling in siblings.Members)\n'
            '            {\n'
            '                if (ReferenceEquals(sibling, this) || !sibling.IsCompute || sibling.SpecDescriptions != null)\n'
            '                {\n'
            '                    continue;\n'
            '                }\n'
            '\n'
            '                Auto<DisposablePipeline> lent = sibling.LendComputePipeline(ref key);\n'
            '                if (lent == null)\n'
            '                {\n'
            '                    continue;\n'
            '                }\n'
            '\n'
            '                bool kept;\n'
            '                lock (_pipelineCacheLock)\n'
            '                {\n'
            '                    kept = !_loans.Closed && (_computePipelineCache == null || !_computePipelineCache.TryGetValue(ref key, out _));\n'
            '                    if (kept)\n'
            '                    {\n'
            '                        _computePipelineBackgroundFailures?.Remove(ref key);\n'
            '                        (_computePipelineCache ??= new()).Add(ref key, lent);\n'
            '                        _loans.Take(lent);\n'
            '                    }\n'
            '                }\n'
            '\n'
            '                if (!kept)\n'
            '                {\n'
            '                    lent.DecrementReferenceCount();\n'
            '                    return TryGetOwnComputePipeline(ref key, out pipeline);\n'
            '                }\n'
            '\n'
            '                PipelineSiblingsJournal.NoteTaken(siblings.Count);\n'
            '                pipeline = lent;\n'
            '                return true;\n'
            '            }\n'
            '\n'
            '            return false;\n'
            '        }\n'
            '\n'
            '        private bool TryGetOwnComputePipeline(ref SpecData key, out Auto<DisposablePipeline> pipeline)\n'
            '        {\n'
            '            lock (_pipelineCacheLock)\n'
            '            {\n'
            '                if (_computePipelineCache == null)\n',
        ),
        (
            '                }\n'
            '\n'
            '                return _computePipelineCache.TryGetValue(ref key, out pipeline);\n'
            '            }\n'
            '        }\n'
            '\n',
            '                }\n'
            '\n'
            '                return _computePipelineCache.TryGetValue(ref key, out pipeline);\n'
            '            }\n'
            '        }\n'
            '\n'
            '        private Auto<DisposablePipeline> LendComputePipeline(ref SpecData key)\n'
            '        {\n'
            '            lock (_pipelineCacheLock)\n'
            '            {\n'
            '                return !_loans.Closed && _computePipelineCache != null &&\n'
            '                    _computePipelineCache.TryGetValue(ref key, out Auto<DisposablePipeline> pipeline) &&\n'
            '                    PipelineLoans<DisposablePipeline>.TryLend(pipeline) ? pipeline : null;\n'
            '            }\n'
            '        }\n'
            '\n',
        ),
        (
            '                    {\n'
            '                        foreach (Auto<DisposablePipeline> pipeline in _computePipelineCache.Values)\n'
            '                        {\n'
            '                            pipeline?.Dispose();\n'
            '                        }\n'
            '                    }\n'
            '                }\n',
            '                    {\n'
            '                        foreach (Auto<DisposablePipeline> pipeline in _computePipelineCache.Values)\n'
            '                        {\n'
            '                            if (pipeline != null && !_loans.Return(pipeline))\n'
            '                            {\n'
            '                                pipeline.Dispose();\n'
            '                            }\n'
            '                        }\n'
            '                    }\n'
            '                }\n',
        ),
    ),
    'src/Ryujinx.Graphics.Vulkan/Window.cs': (
        (
            '        private int _missRun;\n'
            '        private int _standDown;\n'
            '        private int _standDownLength = StandDownFrames;\n'
            '\n'
            '        // RewindBox (adapt_present_pacer_fixes): calibration and the learned offset (no allocation after construction).\n'
            '        private readonly byte[] _kinds = new byte[History];\n',
            '        private int _missRun;\n'
            '        private int _standDown;\n'
            '        private int _standDownLength = StandDownFrames;\n'
            '        private int _stableRecoveryFrames;\n'
            '        private bool _hadLearnedOffset;\n'
            '\n'
            '        // RewindBox (adapt_present_pacer_fixes): calibration and the learned offset (no allocation after construction).\n'
            '        private readonly byte[] _kinds = new byte[History];\n',
        ),
        (
            '                _latticeTime = 0;\n'
            '                _lateWindow = 0;\n'
            '                _standDown = 0;\n'
            '                _missRun = 0;\n'
            '                Multiple = 0;\n'
            '\n',
            '                _latticeTime = 0;\n'
            '                _lateWindow = 0;\n'
            '                _standDown = 0;\n'
            '                _stableRecoveryFrames = 0;\n'
            '                _missRun = 0;\n'
            '                Multiple = 0;\n'
            '\n',
        ),
        (
            '\n'
            '            if (_standDown > 0)\n'
            '            {\n'
            '                // RewindBox (adapt_present_pacer_fixes): the margin is back at its start value when the stand-down ends.\n'
            '                if (--_standDown == 0)\n'
            '                {\n'
            '                    _margin = MinMarginNanoseconds;\n'
            '                }\n'
            '\n',
            '\n'
            '            if (_standDown > 0)\n'
            '            {\n'
            '                // After a previously learned offset, allow an earlier re-probe only after a sustained stable\n'
            '                // 30 Hz producer cadence and a fresh, tight unpaced latency window. Exponential backoff remains.\n'
            '                bool stable = _hadLearnedOffset && _unstableProbes == 0 && Multiple == 2 &&\n'
            '                    _glass != 0 && now - _glass < 250_000_000 && _latencyFilled == LatencyRing &&\n'
            '                    CalibratedLatency(90) - CalibratedLatency(50) <= GuestVsyncNanoseconds;\n'
            '                _stableRecoveryFrames = stable ? _stableRecoveryFrames + 1 : 0;\n'
            '                int recoveryFrames = Math.Min(StandDownFrames, _standDownLength / 8);\n'
            '                if (--_standDown == 0 || _stableRecoveryFrames >= recoveryFrames)\n'
            '                {\n'
            '                    _standDown = 0;\n'
            '                    _stableRecoveryFrames = 0;\n'
            '                    _margin = MinMarginNanoseconds;\n'
            '                }\n'
            '\n',
        ),
        (
            '            {\n'
            '                _offset = offset;\n'
            '                _offsetKnown = true;\n'
            '                _unstableProbes = 0;\n'
            '\n'
            '                return;\n',
            '            {\n'
            '                _offset = offset;\n'
            '                _offsetKnown = true;\n'
            '                _hadLearnedOffset = true;\n'
            '                _unstableProbes = 0;\n'
            '\n'
            '                return;\n',
        ),
        (
            '        {\n'
            '            StandDowns++;\n'
            '            _standDown = _standDownLength;\n'
            '            _standDownLength = Math.Min(MaxStandDownFrames, _standDownLength * 2);\n'
            '            _latticeTime = 0;\n'
            '            _margin = MinMarginNanoseconds;\n',
            '        {\n'
            '            StandDowns++;\n'
            '            _standDown = _standDownLength;\n'
            '            _stableRecoveryFrames = 0;\n'
            '            _standDownLength = Math.Min(MaxStandDownFrames, _standDownLength * 2);\n'
            '            _latticeTime = 0;\n'
            '            _margin = MinMarginNanoseconds;\n',
        ),
        (
            '                fours += rounded == 4 ? 1 : 0;\n'
            '            }\n'
            '\n'
            '            return twos >= CadenceFrames - 1 ? 2 : threes >= CadenceFrames - 1 ? 3 : fours >= CadenceFrames - 1 ? 4 : 0;\n'
            '        }\n'
            '    }\n'
            "    // RewindBox (adapt_present_pacing): the host time base of [CAMetalDrawable presentAtTime:] and of MoltenVK's\n",
            '                fours += rounded == 4 ? 1 : 0;\n'
            '            }\n'
            '\n'
            '            if (twos >= CadenceFrames - 1) return 2;\n'
            '            if (threes >= CadenceFrames - 1) return 3;\n'
            '            if (fours >= CadenceFrames - 1) return 4;\n'
            '\n'
            '            // IPA 853: a 17/50 ms pair has the same mean as two 33.3 ms frames.\n'
            '            // Only after a real offset has been learned, accept non-overlapping complementary pairs\n'
            '            // near the 60 Hz grid (not arbitrary slow frames or a sustained FPS drop).\n'
            '            if (!_hadLearnedOffset)\n'
            '            {\n'
            '                return 0;\n'
            '            }\n'
            '\n'
            '            int matched = 0;\n'
            '            long tolerance = GuestVsyncNanoseconds / 4;\n'
            '            for (int i = 0; i < CadenceFrames; i++)\n'
            '            {\n'
            '                long first = _intervals[(_next + i) % CadenceFrames];\n'
            '                if (Math.Abs(first - 2 * GuestVsyncNanoseconds) <= tolerance)\n'
            '                {\n'
            '                    matched++;\n'
            '                }\n'
            '                else if (i + 1 < CadenceFrames)\n'
            '                {\n'
            '                    long second = _intervals[(_next + i + 1) % CadenceFrames];\n'
            '                    bool paired = (Math.Abs(first - GuestVsyncNanoseconds) <= tolerance &&\n'
            '                                   Math.Abs(second - 3 * GuestVsyncNanoseconds) <= tolerance) ||\n'
            '                                  (Math.Abs(second - GuestVsyncNanoseconds) <= tolerance &&\n'
            '                                   Math.Abs(first - 3 * GuestVsyncNanoseconds) <= tolerance);\n'
            '                    if (paired && Math.Abs(first + second - 4 * GuestVsyncNanoseconds) <= tolerance)\n'
            '                    {\n'
            '                        matched += 2;\n'
            '                        i++;\n'
            '                    }\n'
            '                }\n'
            '            }\n'
            '\n'
            '            return matched >= CadenceFrames - 1 ? 2 : 0;\n'
            '        }\n'
            '    }\n'
            "    // RewindBox (adapt_present_pacing): the host time base of [CAMetalDrawable presentAtTime:] and of MoltenVK's\n",
        ),
    ),
    'src/Ryujinx.Graphics.Vulkan/FenceHolder.cs': (
        (
            '\n'
            '        private void AcquireLock()\n'
            '        {\n'
            '            while (!TryAcquireLock())\n'
            '            {\n'
            '                Thread.SpinWait(32);\n'
            '            }\n'
            '        }\n'
            '\n',
            '\n'
            '        private void AcquireLock()\n'
            '        {\n'
            '            SpinWait spinner = new();\n'
            '            while (!TryAcquireLock())\n'
            '            {\n'
            '                spinner.SpinOnce();\n'
            '            }\n'
            '        }\n'
            '\n',
        ),
        (
            '            Interlocked.Exchange(ref _lock, 0);\n'
            '        }\n'
            '\n'
            '        public void Wait()\n'
            '        {\n'
            '            if (_concurrentWaitUnsupported)\n'
            '            {\n'
            '                AcquireLock();\n',
            '            Interlocked.Exchange(ref _lock, 0);\n'
            '        }\n'
            '\n'
            '        internal bool KnownSignaled => Volatile.Read(ref _knownSignaled) != 0;\n'
            '\n'
            '        public void Wait()\n'
            '        {\n'
            '            if (KnownSignaled)\n'
            '            {\n'
            '                return;\n'
            '            }\n'
            '\n'
            '            if (_concurrentWaitUnsupported)\n'
            '            {\n'
            '                AcquireLock();\n',
        ),
    ),
    'src/Ryujinx.Graphics.Vulkan/MultiFenceHolder.cs': (
        (
            '\n'
            '            for (int i = 0; i < fences.Length; i++)\n'
            '            {\n'
            '                if (fenceHolders[i].TryGet(out Fence fence))\n'
            '                {\n'
            '                    fences[fenceCount] = fence;\n'
            '\n',
            '\n'
            '            for (int i = 0; i < fences.Length; i++)\n'
            '            {\n'
            '                if (!fenceHolders[i].KnownSignaled && fenceHolders[i].TryGet(out Fence fence))\n'
            '                {\n'
            '                    fences[fenceCount] = fence;\n'
            '\n',
        ),
    ),
    'src/Ryujinx.Graphics.Vulkan/PipelineBase.cs': (
        (
            '            SignalAttachmentChange();\n'
            '        }\n'
            '\n'
            '        public void SetRenderTargets(Span<ITexture> colors, ITexture depthStencil)\n'
            '        {\n'
            '            _framebufferUsingColorWriteMask = false;\n'
            '            SetRenderTargetsInternal(colors, depthStencil, Gd.IsTBDR);\n'
            '        }\n',
            '            SignalAttachmentChange();\n'
            '        }\n'
            '\n'
            '        protected virtual bool CanKeepIdenticalColorPass => false;\n'
            '\n'
            '        public void SetRenderTargets(Span<ITexture> colors, ITexture depthStencil)\n'
            '        {\n'
            '            // No actual attachment transition: a live, single-color pass, exact view/extent/format/sample identity,\n'
            '            // no query, conditional render, transform feedback, feedback loop, write mask alias or skipped draw.\n'
            '            // Preserve binding barrier re-evaluation and optional flush policy, never suppress an explicit sync.\n'
            '            if (Gd.IsMoltenVk && IsMainPipeline && RenderPassActive && CanKeepIdenticalColorPass &&\n'
            '                !_framebufferUsingColorWriteMask && !_tfEnabled && _feedbackLoop == 0 &&\n'
            '                _newState.FeedbackLoopAspects == FeedbackLoopAspects.None &&\n'
            '                _renderPassHadSuccessfulDraw && !_renderPassHadSkippedDraw &&\n'
            '                FramebufferParams.MatchesSingleColorTarget(colors, depthStencil))\n'
            '            {\n'
            '                _bindingBarriersDirty = true;\n'
            '                UpdatePassDepthStencil();\n'
            '                SignalAttachmentChange();\n'
            '                return;\n'
            '            }\n'
            '\n'
            '            _framebufferUsingColorWriteMask = false;\n'
            '            SetRenderTargetsInternal(colors, depthStencil, Gd.IsTBDR);\n'
            '        }\n',
        ),
        (
            '            FormatCapabilities formatCapabilities = Gd.FormatCapabilities;\n'
            '\n'
            '            Span<int> newVbScalarSizes = stackalloc int[Constants.MaxVertexBuffers];\n'
            '\n'
            '            int count = Math.Min(Constants.MaxVertexAttributes, vertexAttribs.Length);\n'
            '            uint dirtyVbSizes = 0;\n'
            '            \n'
            '            Span<VertexInputAttributeDescription> vertexAttributeDescriptionsSpan = _newState.Internal.VertexAttributeDescriptions.AsSpan();\n'
            '\n',
            '            FormatCapabilities formatCapabilities = Gd.FormatCapabilities;\n'
            '\n'
            '            Span<int> newVbScalarSizes = stackalloc int[Constants.MaxVertexBuffers];\n'
            '            newVbScalarSizes.Clear();\n'
            '\n'
            '            int count = Math.Min(Constants.MaxVertexAttributes, vertexAttribs.Length);\n'
            '            uint dirtyVbSizes = 0;\n'
            '            bool changed = _newState.VertexAttributeDescriptionsCount != (uint)count;\n'
            '            \n'
            '            Span<VertexInputAttributeDescription> vertexAttributeDescriptionsSpan = _newState.Internal.VertexAttributeDescriptions.AsSpan();\n'
            '\n',
        ),
        (
            '                    dirtyVbSizes |= 1u << rawIndex;\n'
            '                }\n'
            '\n'
            '                vertexAttributeDescriptionsSpan[i] = new VertexInputAttributeDescription(\n'
            '                    (uint)i,\n'
            '                    (uint)bufferIndex,\n'
            '                    formatCapabilities.ConvertToVertexVkFormat(attribute.Format),\n'
            '                    (uint)attribute.Offset);\n'
            '            }\n'
            '\n'
            '            while (dirtyVbSizes != 0)\n',
            '                    dirtyVbSizes |= 1u << rawIndex;\n'
            '                }\n'
            '\n'
            '                VertexInputAttributeDescription next = new(\n'
            '                    (uint)i, (uint)bufferIndex, formatCapabilities.ConvertToVertexVkFormat(attribute.Format), (uint)attribute.Offset);\n'
            '                VertexInputAttributeDescription prior = vertexAttributeDescriptionsSpan[i];\n'
            '                changed |= prior.Location != next.Location || prior.Binding != next.Binding ||\n'
            '                    prior.Format != next.Format || prior.Offset != next.Offset;\n'
            '                vertexAttributeDescriptionsSpan[i] = next;\n'
            '            }\n'
            '\n'
            '            while (dirtyVbSizes != 0)\n',
        ),
        (
            '\n'
            '                if (buffer.AttributeScalarAlignment != newVbScalarSizes[dirtyBit])\n'
            '                {\n'
            '                    _vertexBuffersDirty |= 1UL << (dirtyBit + 1);\n'
            '                    buffer.AttributeScalarAlignment = newVbScalarSizes[dirtyBit];\n'
            '                }\n',
            '\n'
            '                if (buffer.AttributeScalarAlignment != newVbScalarSizes[dirtyBit])\n'
            '                {\n'
            '                    changed = true;\n'
            '                    _vertexBuffersDirty |= 1UL << (dirtyBit + 1);\n'
            '                    buffer.AttributeScalarAlignment = newVbScalarSizes[dirtyBit];\n'
            '                }\n',
        ),
        (
            '            }\n'
            '\n'
            '            _newState.VertexAttributeDescriptionsCount = (uint)count;\n'
            '            SignalStateChange();\n'
            '        }\n'
            '\n'
            '        public void SetVertexBuffers(ReadOnlySpan<VertexBufferDescriptor> vertexBuffers)\n',
            '            }\n'
            '\n'
            '            _newState.VertexAttributeDescriptionsCount = (uint)count;\n'
            '            if (!Gd.IsMoltenVk || changed || _vertexBuffersDirty != 0)\n'
            '            {\n'
            '                SignalStateChange();\n'
            '            }\n'
            '        }\n'
            '\n'
            '        public void SetVertexBuffers(ReadOnlySpan<VertexBufferDescriptor> vertexBuffers)\n',
        ),
    ),
    'src/Ryujinx.Graphics.Vulkan/FramebufferParams.cs': (
        (
            '            _totalCount = colors.Length;\n'
            '        }\n'
            '        \n'
            '        public FramebufferParams Update(ReadOnlySpan<ITexture> colors, ITexture depthStencil)\n'
            '        {\n'
            '            int colorsCount = 0;\n',
            '            _totalCount = colors.Length;\n'
            '        }\n'
            '        \n'
            '        internal bool MatchesSingleColorTarget(ReadOnlySpan<ITexture> colors, ITexture depthStencil)\n'
            '        {\n'
            '            if (depthStencil != null || HasDepthStencil || AttachmentsCount != 1 || colors.Length != _totalCount)\n'
            '            {\n'
            '                return false;\n'
            '            }\n'
            '\n'
            '            for (int i = 0; i < colors.Length; i++)\n'
            '            {\n'
            '                if (!ReferenceEquals(colors[i], _colorsCanonical[i]))\n'
            '                {\n'
            '                    return false;\n'
            '                }\n'
            '            }\n'
            '\n'
            '            TextureView view = _colors[0];\n'
            '            return view is { Valid: true } && ReferenceEquals(_attachments[0], view.GetImageViewForAttachment()) &&\n'
            '                Width == (uint)view.Width && Height == (uint)view.Height && Layers == (uint)view.Layers &&\n'
            '                AttachmentFormats[0] == view.VkFormat && AttachmentSamples[0] == (uint)view.Info.Samples;\n'
            '        }\n'
            '\n'
            '        public FramebufferParams Update(ReadOnlySpan<ITexture> colors, ITexture depthStencil)\n'
            '        {\n'
            '            int colorsCount = 0;\n',
        ),
    ),
    'src/Ryujinx.Graphics.Vulkan/PipelineFull.cs': (
        (
            '            }\n'
            '        }\n'
            '\n'
            '        protected override void SignalAttachmentChange()\n'
            '        {\n'
            '            if (AutoFlush.ShouldFlushAttachmentChange(DrawCount))\n',
            '            }\n'
            '        }\n'
            '\n'
            '        protected override bool CanKeepIdenticalColorPass => _activeQueries.Count == 0 &&\n'
            '            _pendingQueryCopies.Count == 0 && _activeConditionalRender == null;\n'
            '\n'
            '        protected override void SignalAttachmentChange()\n'
            '        {\n'
            '            if (AutoFlush.ShouldFlushAttachmentChange(DrawCount))\n',
        ),
    ),
    'src/Ryujinx.Graphics.Gpu/GpuContext.cs': (
        (
            '        {\n'
            '            stats = default;\n'
            '\n'
            '            if (device < 0 || device > ColdTextureDevicePercent ||\n'
            '                (_lastColdTextureRelease != 0 && now - _lastColdTextureRelease < ColdTextureIntervalMs))\n'
            '            {\n'
            '                return false;\n'
            '            }\n'
            '\n'
            '            _lastColdTextureRelease = now;\n'
            '\n',
            '        {\n'
            '            stats = default;\n'
            '\n'
            '            // Start the existing strictly cold, guest-authoritative release earlier on the paced workload.\n'
            '            // Above the normal pressure threshold keep a smaller budget and twice the minimum cold age.\n'
            '            bool proactive = PaceStrictHostSyncs && device > ColdTextureDevicePercent && device <= 14;\n'
            '            if (device < 0 || (!proactive && device > ColdTextureDevicePercent) ||\n'
            '                (_lastColdTextureRelease != 0 && now - _lastColdTextureRelease < ColdTextureIntervalMs))\n'
            '            {\n'
            '                return false;\n'
            '            }\n'
            '\n'
            '            ulong byteBudget = proactive ? ColdTextureMaxBytesPerPass / 2 : ColdTextureMaxBytesPerPass;\n'
            '            int countBudget = proactive ? ColdTextureMaxTexturesPerPass / 2 : ColdTextureMaxTexturesPerPass;\n'
            '\n'
            '            _lastColdTextureRelease = now;\n'
            '\n',
        ),
        (
            '\n'
            '                foreach (Image.TexturePool pool in TexturePools)\n'
            '                {\n'
            '                    pool.ScanColdTextures(epoch, _coldTextureAgeSeconds, true, ColdTextureMaxBytesPerPass, ColdTextureMaxTexturesPerPass, ref stats);\n'
            '                }\n'
            '            }\n'
            '\n',
            '\n'
            '                foreach (Image.TexturePool pool in TexturePools)\n'
            '                {\n'
            '                    int age = proactive ? Math.Max(2 * ColdTextureInitialAgeSeconds, _coldTextureAgeSeconds) : _coldTextureAgeSeconds;\n'
            '                    pool.ScanColdTextures(epoch, age, true, byteBudget, countBudget, ref stats);\n'
            '                }\n'
            '            }\n'
            '\n',
        ),
        (
            '\n'
            '            Logger.Info?.Print(LogClass.Gpu,\n'
            '                $"Cold texture release: device {device}% available; pool-only textures {stats.PoolOnly} ({stats.PoolOnlyBytes / TrimMiB} MiB), " +\n'
            '                $"unused for {_coldTextureAgeSeconds} s {stats.Cold} ({stats.ColdBytes / TrimMiB} MiB), released {stats.Released} " +\n'
            '                $"({stats.ReleasedBytes / TrimMiB} MiB; at most {ColdTextureMaxTexturesPerPass} or {ColdTextureMaxBytesPerPass / TrimMiB} MiB a pass); " +\n'
            '                $"reloads of recently released {reloadsSinceLastPass} (pinned slots {pinned}); skipped holding GPU-written data or copy-linked " +\n'
            '                $"{stats.GpuData} ({stats.GpuDataBytes / TrimMiB} MiB), kept {stats.Kept}; " +\n'
            '                $"{System.Diagnostics.Stopwatch.GetElapsedTime(start).TotalMilliseconds:F1} ms (adapt_cold_texture_release)");\n',
            '\n'
            '            Logger.Info?.Print(LogClass.Gpu,\n'
            '                $"Cold texture release: device {device}% available; pool-only textures {stats.PoolOnly} ({stats.PoolOnlyBytes / TrimMiB} MiB), " +\n'
            '                $"unused for {(proactive ? Math.Max(2 * ColdTextureInitialAgeSeconds, _coldTextureAgeSeconds) : _coldTextureAgeSeconds)} s {stats.Cold} ({stats.ColdBytes / TrimMiB} MiB), released {stats.Released} " +\n'
            '                $"({stats.ReleasedBytes / TrimMiB} MiB; at most {countBudget} or {byteBudget / TrimMiB} MiB a pass, proactive {proactive}); " +\n'
            '                $"reloads of recently released {reloadsSinceLastPass} (pinned slots {pinned}); skipped holding GPU-written data or copy-linked " +\n'
            '                $"{stats.GpuData} ({stats.GpuDataBytes / TrimMiB} MiB), kept {stats.Kept}; " +\n'
            '                $"{System.Diagnostics.Stopwatch.GetElapsedTime(start).TotalMilliseconds:F1} ms (adapt_cold_texture_release)");\n',
        ),
    ),
    'src/Ryujinx.Graphics.Gpu/Image/TextureBindingsArrayCache.cs': (
        (
            '            {\n'
            '                int[] textureSnapshot = _cachedTextureBuffer;\n'
            '\n'
            '                if (textureSnapshot == null || textureSnapshot.Length != cachedTextureBuffer.Length ||\n'
            '                    (separateSamplerBuffer && ReferenceEquals(textureSnapshot, _cachedSamplerBuffer)) ||\n'
            '                    cachedSamplerBuffer.Overlaps(textureSnapshot))\n'
            '                {\n'
            '                    textureSnapshot = cachedTextureBuffer.ToArray();\n'
            '                }\n',
            '            {\n'
            '                int[] textureSnapshot = _cachedTextureBuffer;\n'
            '\n'
            '                // On combined -> separate, the sampler snapshot below will split if it aliases the texture\n'
            '                // snapshot. Reuse the texture storage unless doing so would overwrite a distinct sampler input.\n'
            '                if (textureSnapshot == null || textureSnapshot.Length != cachedTextureBuffer.Length ||\n'
            '                    (separateSamplerBuffer && cachedSamplerBuffer.Overlaps(textureSnapshot)))\n'
            '                {\n'
            '                    textureSnapshot = cachedTextureBuffer.ToArray();\n'
            '                }\n',
        ),
        (
            '\n'
            '        // Exact lengths matter: the GAL array API consumes the entire array.\n'
            '        // Keep a few common lengths without retaining any bound GPU resources.\n'
            '        private const int BindingScratchSlots = 4;\n'
            '        private const int MaxBindingScratchLength = 4096;\n'
            '        private readonly ITexture[][] _textureBindingScratch = new ITexture[BindingScratchSlots][];\n'
            '        private readonly ISampler[][] _samplerBindingScratch = new ISampler[BindingScratchSlots][];\n',
            '\n'
            '        // Exact lengths matter: the GAL array API consumes the entire array.\n'
            '        // Keep a few common lengths without retaining any bound GPU resources.\n'
            '        private const int BindingScratchSlots = 6;\n'
            '        private const int MaxBindingScratchLength = 4096;\n'
            '        private readonly ITexture[][] _textureBindingScratch = new ITexture[BindingScratchSlots][];\n'
            '        private readonly ISampler[][] _samplerBindingScratch = new ISampler[BindingScratchSlots][];\n',
        ),
        (
            '        // The returned array is kept first; the oldest are dropped until the budget holds.\n'
            '        private static void KeepLargeScratch<T>(T[][] largeCache, T[] scratch)\n'
            '        {\n'
            '            for (int i = largeCache.Length - 1; i > 0; i--)\n'
            '            {\n'
            '                largeCache[i] = largeCache[i - 1];\n',
            '        // The returned array is kept first; the oldest are dropped until the budget holds.\n'
            '        private static void KeepLargeScratch<T>(T[][] largeCache, T[] scratch)\n'
            '        {\n'
            '            // Nested updates can return the same length twice. Keep one exact-length array,\n'
            '            // preserving the other slot for a different length and the existing total budget.\n'
            '            for (int i = 0; i < largeCache.Length; i++)\n'
            '            {\n'
            '                if (largeCache[i]?.Length == scratch.Length)\n'
            '                {\n'
            '                    for (int j = i; j > 0; j--)\n'
            '                    {\n'
            '                        largeCache[j] = largeCache[j - 1];\n'
            '                    }\n'
            '\n'
            '                    largeCache[0] = scratch;\n'
            '                    return;\n'
            '                }\n'
            '            }\n'
            '\n'
            '            for (int i = largeCache.Length - 1; i > 0; i--)\n'
            '            {\n'
            '                largeCache[i] = largeCache[i - 1];\n',
        ),
    ),
}


def apply(source):
    for name, expected in BASELINE.items():
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name
    for name, pairs in PATCHES.items():
        path = source / name
        for old, new in pairs:
            once(path, old, new)
    return [source / name for name in BASELINE]
