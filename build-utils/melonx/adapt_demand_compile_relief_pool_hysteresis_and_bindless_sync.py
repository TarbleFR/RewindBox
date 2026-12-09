"""Lot 39 (Axes C, D & B): Demand-compile relief & replay unblocking (C12/C13/C14),
descriptor pool hysteresis & larger persistent caches + uniform lookup cache (D14/D15),
and O(1) bindless membership tracking eliminating 1 Hz 9k-texture full walks (B11).

Driven by physical Segment 11 capture of IPA 906 / Lot 38 on Hogwarts Legacy (0100f7e00c70e000),
PID 12427 (180 s, 6 MP4 clips verified 0 visual defects, fatal <FHeartBeatThread> SIGABRT after
21.14 s DrawIndexed freeze at Viaduc zone load):
- Axis C (fatal Viaduc freeze & replay starvation):
  * C12: Lot 38's second background compile worker (Compile_1, p31) ran 154 speculative jobs for
    67,915 ms / 73,772 ms (92.1% duty cycle, C290), compiling 1,024 lazy Metal libraries in
    313,461 ms (S852). Stall dump #F3.0 captured Compile_0 (p31), Compile_1 (p31), and Demand
    Compile (p47) simultaneously blocked in libc++.1.dylib+0xab80 (std::mutex::lock) inside
    MoltenVK while 3 MTLCompilerService XPC threads ran. Revert AdaptiveCompileWorker.Enabled
    to opt-in EmbeddedGraphics.SecondCompileWorker (default false).
  * C13: VulkanRenderer.CreateProgram routed all 578 disk-cached compute programs into
    _highPriorityQueue with PreferWarmup=true (slowest 5-15 s shaders first), starving
    PipelineVariantJournal graphics replays (C289: only 24 replays built in 101 ms total while
    574 recorded variants sat queued behind cached compute -> 64 uncompiled graphics hits on
    Viaduc entry -> 21.14 s synchronous DrawIndexed freeze -> UE4 <FHeartBeatThread> abort).
    Keep newly translated play-time shaders high-priority (!info.FromCache; play-time compute is
    already demanded at creation), move disk-cached compute warm-ups to _lowPriorityQueue with
    PreferWarmup ordering preserved there, and raise PrebuildBurst 2 -> 8.
  * C14: Between consecutive demanded compiles during zone loads, EndDrawWait immediately let
    background workers grab new 5-15 s non-preemptible Metal compiles (C293: 25 draw waits,
    0 worker turns held). Add a 250 ms post-demand speculative cooldown after EndDrawWait and
    demanded job completions, plus pause purely speculative _lowPriorityQueue warm-ups when
    device available RAM <= 8% (never delaying demand, play-time high-priority, or replays).
- Axis D (descriptor pool thrashing & 1,008 ms/5s descriptor CPU):
  * D14: PipelineLayoutCache treated device <= 10% (Hogwarts' permanent 6-10% operating band) as
    severe pressure every 1 s, setting idleEpochs=5 and halving _slotPeak every second ->
    2,105 pools created and 11,413 cached sets destroyed in 30 s (S796). Separate normal 5-10%
    operation from severe pressure (<= 4% device RAM or < 768 MiB process headroom), soften
    _slotPeak decay (>> 3 normal, >> 2 severe), and keep PersistentSetCache alive for 2x idleEpochs.
  * D15: Double PersistentSetSlotCapacity & WrittenSetSlotCapacity (<=512:64 .. <=8192:4, capped
    at <= 32 KiB SOH) to cut conflict misses on 12-40 texture UE4 materials, and add a local
    lastHandle cache inside DescriptorSetUpdater.SetUniformBuffers (73,907 calls / 173.5 ms in
    C285) and read-only SetStorageBuffers to elide redundant BufferManager.GetBuffer lookups on
    shared ring-buffer handles.
- Axis B (GPU.MainThread 1 Hz bindless full-walk & accurate cold-texture tracking):
  * B11: TextureBindingsArrayCache.CacheEntry.SynchronizeMemory invalidated its fast path every
    1 s via _syncSource.ContextUseEpoch == _syncedUseEpoch solely to re-stamp LastUseEpoch on
    ~9,309 bindless textures so ScanColdTextures wouldn't evict live bindless members. Track
    exact BindlessArrayMembershipCount on Texture (maintained O(1) on add/remove/reset/evict,
    stamping LastUseEpoch on removal), skip BindlessArrayMembershipCount > 0 directly in
    TexturePool.ScanColdTextures, and remove the 1 Hz ContextUseEpoch full-walk invalidation.
"""
import hashlib
from pathlib import Path
from adapt_session import once

LIBRARY = 'src/Ryujinx.Library/Library.cs'
VULKAN_RENDERER = 'src/Ryujinx.Graphics.Vulkan/VulkanRenderer.cs'
SCHEDULER = 'src/Ryujinx.Graphics.Vulkan/BackgroundCompilationScheduler.cs'
LAYOUT_CACHE = 'src/Ryujinx.Graphics.Vulkan/PipelineLayoutCache.cs'
LAYOUT_ENTRY = 'src/Ryujinx.Graphics.Vulkan/PipelineLayoutCacheEntry.cs'
SHADER_COLLECTION = 'src/Ryujinx.Graphics.Vulkan/ShaderCollection.cs'
DESCRIPTOR_UPDATER = 'src/Ryujinx.Graphics.Vulkan/DescriptorSetUpdater.cs'
TEXTURE = 'src/Ryujinx.Graphics.Gpu/Image/Texture.cs'
TEXTURE_POOL = 'src/Ryujinx.Graphics.Gpu/Image/TexturePool.cs'
BINDINGS_ARRAY_CACHE = 'src/Ryujinx.Graphics.Gpu/Image/TextureBindingsArrayCache.cs'

BASELINE = {
    LIBRARY: '814a1664cf9cc6f68847ca5351173b40495bb6c68169384e854bf3d21322ec0d',
    VULKAN_RENDERER: '885976025bbf814c9493f1bfd7b74ca622eb178efd10e3865082c4718d9a6c65',
    SCHEDULER: '1a261c1ddb874a2e7967f70d947cac650c0777d69f6439d468c26ad0fb9379d4',
    LAYOUT_CACHE: '0a3fe674d9c86d08b6639756050304adc3420fa9c504dc788e7d4708e1b77354',
    LAYOUT_ENTRY: 'af1464151a029e1c234023308ec9434abdab7af74f5e2a09f7d622df5e53b4de',
    SHADER_COLLECTION: 'ecb6c3df1fb6d605e6483f010687a9ff9bea135a4d4afab64f916b7a4463f5d1',
    DESCRIPTOR_UPDATER: 'a575cfa4bfe4366fcaf3804f02147755eaae52b728bb4a76a4bc81bd088df97d',
    TEXTURE: '40cd9167e43412d03477550fcde4a5cbc1863b00f0b3c45aff5e8b301a7e4f49',
    TEXTURE_POOL: '1ed7ea4adf7924808cbeed5245eb7a9ae4f8668a1f8bb2350e44b60ea8e3d818',
    BINDINGS_ARRAY_CACHE: '425e4646d4cd3d9af0c12194399da7f89b5f04dbe39c3c66c99cca1fad46c651',
}

# --- 1. Library.cs (C12 + C14) ---

LIB_OLD_1 = '''            // RewindBox (adapt_exact_descriptor_epoch_uniform_persist_workers_and_queries): enable the guarded
            // second background pipeline compile worker universally (all titles; keeps Serious thermal, 1 GiB/1.5 GiB
            // memory headroom, 8/2 backlog, and demand-yield guards; pairs with concurrent MainCache).
            Ryujinx.Graphics.Vulkan.AdaptiveCompileWorker.Enabled = true;'''

LIB_NEW_1 = '''            // RewindBox (adapt_demand_compile_relief_pool_hysteresis_and_bindless_sync): keep the second background
            // pipeline compile worker opt-in (off by default); Segment 11 proved Compile_1 ran at 92.1% duty cycle on
            // speculative compute compiles, saturating MTLCompilerService XPC and causing MoltenVK mutex priority
            // inversion against Demand Compile during zone loads.
            Ryujinx.Graphics.Vulkan.AdaptiveCompileWorker.Enabled = EmbeddedGraphics.SecondCompileWorker;'''

LIB_OLD_2 = '''            Ryujinx.Graphics.Vulkan.AdaptiveCompileWorker.AvailableBytes = static () => Ryujinx.Memory.HostMemoryBudget.AvailableBytes;
            Ryujinx.Graphics.Vulkan.VulkanMemoryPoolPolicy.DeviceAvailablePercent = static () => Ryujinx.Memory.HostMemoryBudget.DeviceAvailablePercent;'''

LIB_NEW_2 = '''            Ryujinx.Graphics.Vulkan.AdaptiveCompileWorker.AvailableBytes = static () => Ryujinx.Memory.HostMemoryBudget.AvailableBytes;
            Ryujinx.Graphics.Vulkan.AdaptiveCompileWorker.DeviceAvailablePercent = static () => Ryujinx.Memory.HostMemoryBudget.DeviceAvailablePercent;
            Ryujinx.Graphics.Vulkan.VulkanMemoryPoolPolicy.DeviceAvailablePercent = static () => Ryujinx.Memory.HostMemoryBudget.DeviceAvailablePercent;'''

# --- 2. VulkanRenderer.cs (C13) ---

VR_OLD_1 = '''            // RewindBox (adapt_render_thread_compile_relief): a cached compute program too; no dispatch can skip.
            bool highPriorityBackgroundCompilation = compileInBackground && (!info.FromCache || isCompute);'''

VR_NEW_1 = '''            // RewindBox (adapt_demand_compile_relief_pool_hysteresis_and_bindless_sync): keep newly translated play-time
            // shaders high-priority (play-time compute is already demanded at creation), while disk-cached compute
            // warm-ups go to _lowPriorityQueue (with PreferWarmup ordering preserved there) so 578 slow cached compute
            // shaders cannot starve PipelineVariantJournal graphics replays.
            bool highPriorityBackgroundCompilation = compileInBackground && !info.FromCache;'''

# --- 3. BackgroundCompilationScheduler.cs (C13 + C14) ---

SCHED_OLD_1 = '''        // Headroom to the process's memory limit in bytes (os_proc_available_memory, set by the embedding layer); 0: unknown.
        public static Func<ulong> AvailableBytes { get; set; } = static () => 0;'''

SCHED_NEW_1 = '''        // Headroom to the process's memory limit in bytes (os_proc_available_memory, set by the embedding layer); 0: unknown.
        public static Func<ulong> AvailableBytes { get; set; } = static () => 0;

        // Device available memory percentage (HostMemoryBudget.DeviceAvailablePercent, set by the embedding layer); -1: unknown.
        public static Func<int> DeviceAvailablePercent { get; set; } = static () => -1;
        internal const int DemandCooldownMs = 250;
        internal const int LowRamSpeculativePercent = 8;'''

SCHED_OLD_2 = '''            // RewindBox (adapt_replay_budget_accounting): a low priority job's turn after PrebuildBurst prebuild jobs in a row.
            private int _prebuildSinceLow;
            internal const int PrebuildBurst = 2;'''

SCHED_NEW_2 = '''            // RewindBox (adapt_replay_budget_accounting, adapt_demand_compile_relief_pool_hysteresis_and_bindless_sync):
            // drain recorded graphics variant replays rapidly (8 replays per low-priority warm-up turn) before speculative
            // disk-cached compute/graphics warm-ups can monopolize the Metal compiler.
            private int _prebuildSinceLow;
            internal const int PrebuildBurst = 8;
            // Post-demand cooldown (ms on AdaptiveCompileWorker.Clock) and low-RAM cache for speculative warm-ups.
            private long _speculativeHoldUntilMs = long.MinValue;
            private long _lastDeviceRamCheckMs = long.MinValue;
            private int _cachedDevicePercent = -1;'''

SCHED_OLD_3 = '''                    // RewindBox (adapt_draw_wait_priority): the workers held back by this wait take their queues again.
                    if (_awaitedItem != null)
                    {
                        _awaitedItem = null;
                        Monitor.PulseAll(_queueLock);
                    }'''

SCHED_NEW_3 = '''                    // RewindBox (adapt_demand_compile_relief_pool_hysteresis_and_bindless_sync): keep speculative compiles
                    // quiet for DemandCooldownMs after a draw wait ends so back-to-back demanded compiles during zone loads
                    // never contend with a freshly started 5-15 s speculative Metal compilation.
                    _speculativeHoldUntilMs = AdaptiveCompileWorker.Clock() + AdaptiveCompileWorker.DemandCooldownMs;

                    // RewindBox (adapt_draw_wait_priority): the workers held back by this wait take their queues again.
                    if (_awaitedItem != null)
                    {
                        _awaitedItem = null;
                        Monitor.PulseAll(_queueLock);
                    }'''

SCHED_OLD_4 = '''                item.Demanded = demanded;
                item.PreferWarmup = !demanded && highPriority && preferWarmup;'''

SCHED_NEW_4 = '''                item.Demanded = demanded;
                item.PreferWarmup = !demanded && !prebuild && preferWarmup;'''

SCHED_OLD_5 = '''                            if ((item = TryTake(demandOnly, out bool thermalDeferred)) != null)
                            {
                                break;
                            }

                            if (_stopping)
                            {
                                return;
                            }

                            if (thermalDeferred)
                            {
                                Monitor.Wait(_queueLock, AdaptiveCompileWorker.RecheckMs);
                            }
                            else
                            {
                                Monitor.Wait(_queueLock);
                            }'''

SCHED_NEW_5 = '''                            if ((item = TryTake(demandOnly, out int deferMs)) != null)
                            {
                                break;
                            }

                            if (_stopping)
                            {
                                return;
                            }

                            if (deferMs > 0)
                            {
                                Monitor.Wait(_queueLock, deferMs);
                            }
                            else
                            {
                                Monitor.Wait(_queueLock);
                            }'''

SCHED_OLD_6 = '''                    lock (_queueLock)
                    {
                        _scheduled.Remove(item.Completion.Task);

                        if (_adaptiveWorker > 0)'''

SCHED_NEW_6 = '''                    lock (_queueLock)
                    {
                        _scheduled.Remove(item.Completion.Task);

                        if (item.Demanded)
                        {
                            _speculativeHoldUntilMs = AdaptiveCompileWorker.Clock() + AdaptiveCompileWorker.DemandCooldownMs;
                        }

                        if (_adaptiveWorker > 0)'''

SCHED_OLD_7 = '''            private WorkItem TryTake(bool demandOnly, out bool thermalDeferred)
            {
                thermalDeferred = false;'''

SCHED_NEW_7 = '''            private bool IsSpeculativeLowMemorySuspended()
            {
                long now = AdaptiveCompileWorker.Clock();
                if (_lastDeviceRamCheckMs == long.MinValue || now - _lastDeviceRamCheckMs >= AdaptiveCompileWorker.RecheckMs)
                {
                    _lastDeviceRamCheckMs = now;
                    _cachedDevicePercent = AdaptiveCompileWorker.DeviceAvailablePercent?.Invoke() ?? -1;
                }

                return _cachedDevicePercent >= 0 && _cachedDevicePercent <= AdaptiveCompileWorker.LowRamSpeculativePercent;
            }

            private WorkItem TryTake(bool demandOnly, out int deferMs)
            {
                deferMs = 0;'''

SCHED_OLD_8 = '''                if (node == null && !demandOnly && !heldForDraw)
                {
                    bool hasSpeculative = _highPriorityQueue.First != null || _prebuildQueue.First != null || _lowPriorityQueue.First != null;
                    if (hasSpeculative && IsSpeculativeThermalSuspended())
                    {
                        thermalDeferred = true;
                    }
                    else
                    {
                    // A replay only uses this background lane when there is no eligible demanded job.
                    // Give it a turn after at most four speculative high-priority jobs.
                    node = _prebuildQueue.First != null &&
                        (_highPriorityQueue.First == null || _highWarmupsSincePrebuild >= HighWarmupBurst)
                        ? _prebuildQueue.First
                        : _highPriorityQueue.First ?? _prebuildQueue.First ?? _lowPriorityQueue.First;

                    // RewindBox (adapt_replay_budget_accounting): a cached graphics program's own warm-up waited for the whole
                    // replay; it now gets a turn after PrebuildBurst replays in a row.
                    if (node != null && ReferenceEquals(node.List, _prebuildQueue) && _lowPriorityQueue.First != null &&
                        _prebuildSinceLow >= PrebuildBurst)
                    {
                        node = _lowPriorityQueue.First;
                    }
                    }
                }'''

SCHED_NEW_8 = '''                if (node == null && !demandOnly && !heldForDraw)
                {
                    bool hasSpeculative = _highPriorityQueue.First != null || _prebuildQueue.First != null || _lowPriorityQueue.First != null;
                    if (hasSpeculative)
                    {
                        long holdRemaining = _speculativeHoldUntilMs != long.MinValue
                            ? _speculativeHoldUntilMs - AdaptiveCompileWorker.Clock()
                            : 0;

                        if (holdRemaining > 0)
                        {
                            deferMs = (int)Math.Min(holdRemaining, AdaptiveCompileWorker.DemandCooldownMs);
                        }
                        else if (IsSpeculativeThermalSuspended())
                        {
                            deferMs = AdaptiveCompileWorker.RecheckMs;
                        }
                        else
                        {
                            bool lowRamPause = _lowPriorityQueue.First != null && IsSpeculativeLowMemorySuspended();

                            // A replay only uses this background lane when there is no eligible demanded job.
                            // Give it a turn after at most HighWarmupBurst speculative high-priority jobs.
                            node = _prebuildQueue.First != null &&
                                (_highPriorityQueue.First == null || _highWarmupsSincePrebuild >= HighWarmupBurst)
                                ? _prebuildQueue.First
                                : _highPriorityQueue.First ?? _prebuildQueue.First ?? (lowRamPause ? null : _lowPriorityQueue.First);

                            // RewindBox (adapt_replay_budget_accounting): a cached program's warm-up gets a turn after
                            // PrebuildBurst replays in a row unless device RAM is low (<= 8%).
                            if (node != null && ReferenceEquals(node.List, _prebuildQueue) && !lowRamPause &&
                                _lowPriorityQueue.First != null && _prebuildSinceLow >= PrebuildBurst)
                            {
                                node = _lowPriorityQueue.First;
                            }

                            if (node == null && lowRamPause)
                            {
                                deferMs = AdaptiveCompileWorker.RecheckMs;
                            }
                        }
                    }
                }'''

# --- 4. PipelineLayoutCache.cs (D14) ---

PLC_OLD_1 = '''            int epoch = ++DescriptorSetTrimPolicy.Epoch;
            bool pressure = PipelineVariantJournal.DeviceAvailablePercent() <= DescriptorSetTrimPolicy.PressureDevicePercent;
            int budget = pressure ? 2048 : 512;
            int released = 0;
            long cached = 0;

            foreach (PipelineLayoutCacheEntry plce in _plces.Values)
            {
                if (released < budget)
                {
                    released += plce.TrimDescriptorSets(epoch, pressure ? 5 : 20, pressure, budget - released, ref _trimIdleLayouts);
                }

                cached += plce.CachedDescriptorSets;
            }

            _trimVisits++;
            _trimSets += released;

            if (now - _trimJournalStart >= Stopwatch.Frequency * 30)
            {
                if (_trimSets != 0)
                {
                    Logger.Info?.Print(LogClass.Gpu,
                        $"Descriptor set trim over {(now - _trimJournalStart) / Stopwatch.Frequency} s: {_trimVisits} visits, " +
                        $"{_trimSets} cached sets released ({_trimIdleLayouts} idle layouts emptied), {cached} cached now, " +
                        $"device {(pressure ? "short" : "not short")}; {DescriptorSetManager.PoolCreationTotals()} (adapt_descriptor_set_trim)");
                }'''

PLC_NEW_1 = '''            int epoch = ++DescriptorSetTrimPolicy.Epoch;
            int device = PipelineVariantJournal.DeviceAvailablePercent();
            bool deviceShort = device >= 0 && device <= DescriptorSetTrimPolicy.PressureDevicePercent;
            ulong availableBytes = AdaptiveCompileWorker.AvailableBytes?.Invoke() ?? 0;
            // RewindBox (adapt_demand_compile_relief_pool_hysteresis_and_bindless_sync): separate normal 5-10%
            // steady gameplay from genuine severe pressure (<= 4% device RAM or < 768 MiB process headroom) so
            // active descriptor pools and PersistentSetCaches do not thrash (2,105 pools / 11,413 sets per 30 s).
            bool severePressure = (device >= 0 && device <= 4) || (availableBytes > 0 && availableBytes < (768UL << 20));
            int idleEpochs = severePressure ? 10 : 20;
            int budget = severePressure ? 1024 : 512;
            int released = 0;
            long cached = 0;

            foreach (PipelineLayoutCacheEntry plce in _plces.Values)
            {
                if (released < budget)
                {
                    released += plce.TrimDescriptorSets(epoch, idleEpochs, severePressure, budget - released, ref _trimIdleLayouts);
                }

                cached += plce.CachedDescriptorSets;
            }

            _trimVisits++;
            _trimSets += released;

            if (now - _trimJournalStart >= Stopwatch.Frequency * 30)
            {
                if (_trimSets != 0)
                {
                    Logger.Info?.Print(LogClass.Gpu,
                        $"Descriptor set trim over {(now - _trimJournalStart) / Stopwatch.Frequency} s: {_trimVisits} visits, " +
                        $"{_trimSets} cached sets released ({_trimIdleLayouts} idle layouts emptied), {cached} cached now, " +
                        $"device {(deviceShort ? "short" : "not short")}; {DescriptorSetManager.PoolCreationTotals()} (adapt_descriptor_set_trim)");
                }'''

# --- 5. PipelineLayoutCacheEntry.cs (D14) ---

PLCE_OLD_1 = '''                        if (_slotPeak[peakIndex] > 0)
                        {
                            int decay = pressure ? Math.Max(1, _slotPeak[peakIndex] >> 1) : Math.Max(1, _slotPeak[peakIndex] >> 2);
                            _slotPeak[peakIndex] -= decay;
                        }'''

PLCE_NEW_1 = '''                        if (_slotPeak[peakIndex] > 0)
                        {
                            int decay = pressure ? Math.Max(1, _slotPeak[peakIndex] >> 2) : Math.Max(1, _slotPeak[peakIndex] >> 3);
                            _slotPeak[peakIndex] -= decay;
                        }'''

PLCE_OLD_2 = '''                            ShaderCollection.PersistentSetCache persistent = _persistentCaches[i];
                            if (idle || epoch - persistent.LastUseEpoch >= idleEpochs)'''

PLCE_NEW_2 = '''                            ShaderCollection.PersistentSetCache persistent = _persistentCaches[i];
                            if (idle || epoch - persistent.LastUseEpoch >= idleEpochs * 2)'''

# --- 6. ShaderCollection.cs (D15) ---

SC_OLD_1 = '''        private static int PersistentSetSlotCapacity(int length)
        {
            if (length <= 512)
            {
                return 32;
            }

            if (length <= 1024)
            {
                return 16;
            }

            if (length <= 2048)
            {
                return 8;
            }

            if (length <= 4096)
            {
                return 4;
            }

            if (length <= 8192)
            {
                return 2;
            }

            return 1;
        }

        private static int WrittenSetSlotCapacity(int length)
        {
            if (length <= 0)
            {
                return 1;
            }

            if (length <= 512)
            {
                return 32;
            }

            if (length <= 1024)
            {
                return 16;
            }

            if (length <= 2048)
            {
                return 8;
            }

            if (length <= 4096)
            {
                return 4;
            }

            if (length <= 8192)
            {
                return 2;
            }

            return 1;
        }'''

SC_NEW_1 = '''        private static int PersistentSetSlotCapacity(int length)
        {
            // RewindBox (adapt_demand_compile_relief_pool_hysteresis_and_bindless_sync): 32 KiB SOH cap doubles
            // associativity for 12-40 texture UE4 materials (528-1024 B) without touching LOH (85 KiB).
            if (length <= 512)
            {
                return 64;
            }

            if (length <= 1024)
            {
                return 32;
            }

            if (length <= 2048)
            {
                return 16;
            }

            if (length <= 4096)
            {
                return 8;
            }

            if (length <= 8192)
            {
                return 4;
            }

            return 1;
        }

        private static int WrittenSetSlotCapacity(int length)
        {
            if (length <= 0)
            {
                return 1;
            }

            if (length <= 512)
            {
                return 64;
            }

            if (length <= 1024)
            {
                return 32;
            }

            if (length <= 2048)
            {
                return 16;
            }

            if (length <= 4096)
            {
                return 8;
            }

            if (length <= 8192)
            {
                return 4;
            }

            return 1;
        }'''

# --- 7. DescriptorSetUpdater.cs (D15) ---

DSU_OLD_1 = '''        public void SetStorageBuffers(CommandBuffer commandBuffer, ReadOnlySpan<BufferAssignment> buffers)
        {
            for (int i = 0; i < buffers.Length; i++)
            {
                var assignment = buffers[i];
                var buffer = assignment.Range;
                int index = assignment.Binding;

                Auto<DisposableBuffer> vkBuffer = buffer.Handle == BufferHandle.Null
                    ? null
                    : _gd.BufferManager.GetBuffer(commandBuffer, buffer.Handle, buffer.Write, isSSBO: true);'''

DSU_NEW_1 = '''        public void SetStorageBuffers(CommandBuffer commandBuffer, ReadOnlySpan<BufferAssignment> buffers)
        {
            BufferHandle lastReadHandle = BufferHandle.Null;
            Auto<DisposableBuffer> lastReadVkBuffer = null;

            for (int i = 0; i < buffers.Length; i++)
            {
                var assignment = buffers[i];
                var buffer = assignment.Range;
                int index = assignment.Binding;

                Auto<DisposableBuffer> vkBuffer;
                if (buffer.Handle == BufferHandle.Null)
                {
                    vkBuffer = null;
                }
                else if (!buffer.Write && buffer.Handle == lastReadHandle)
                {
                    vkBuffer = lastReadVkBuffer;
                }
                else
                {
                    vkBuffer = _gd.BufferManager.GetBuffer(commandBuffer, buffer.Handle, buffer.Write, isSSBO: true);
                    if (!buffer.Write)
                    {
                        lastReadHandle = buffer.Handle;
                        lastReadVkBuffer = vkBuffer;
                    }
                }'''

DSU_OLD_2 = '''        public void SetUniformBuffers(CommandBuffer commandBuffer, ReadOnlySpan<BufferAssignment> buffers)
        {
            for (int i = 0; i < buffers.Length; i++)
            {
                var assignment = buffers[i];
                var buffer = assignment.Range;
                int index = assignment.Binding;

                Auto<DisposableBuffer> vkBuffer = buffer.Handle == BufferHandle.Null
                    ? null
                    : _gd.BufferManager.GetBuffer(commandBuffer, buffer.Handle, false);'''

DSU_NEW_2 = '''        public void SetUniformBuffers(CommandBuffer commandBuffer, ReadOnlySpan<BufferAssignment> buffers)
        {
            // RewindBox (adapt_demand_compile_relief_pool_hysteresis_and_bindless_sync): multiple uniform bindings
            // within one call typically slice the same GPU constant mega-buffer; cache the last read-only handle.
            BufferHandle lastHandle = BufferHandle.Null;
            Auto<DisposableBuffer> lastVkBuffer = null;

            for (int i = 0; i < buffers.Length; i++)
            {
                var assignment = buffers[i];
                var buffer = assignment.Range;
                int index = assignment.Binding;

                Auto<DisposableBuffer> vkBuffer;
                if (buffer.Handle == BufferHandle.Null)
                {
                    vkBuffer = null;
                }
                else if (buffer.Handle == lastHandle)
                {
                    vkBuffer = lastVkBuffer;
                }
                else
                {
                    vkBuffer = _gd.BufferManager.GetBuffer(commandBuffer, buffer.Handle, false);
                    lastHandle = buffer.Handle;
                    lastVkBuffer = vkBuffer;
                }'''

# --- 8. Texture.cs (B11) ---

TEX_OLD_1 = '''        // RewindBox (adapt_array_log_membership): set when the texture is first put into a texture array's Textures, never
        // cleared (GPU thread). A texture without it is in no array: the walks of the rings skip it without a lookup.
        internal bool InBindlessArray;'''

TEX_NEW_1 = '''        // RewindBox (adapt_array_log_membership): set when the texture is first put into a texture array's Textures, never
        // cleared (GPU thread). A texture without it is in no array: the walks of the rings skip it without a lookup.
        internal bool InBindlessArray;
        // RewindBox (adapt_demand_compile_relief_pool_hysteresis_and_bindless_sync): exact count of live bindless
        // CacheEntry.Textures sets currently referencing this texture (GPU thread only), protecting live members in O(1)
        // during ScanColdTextures without forcing 1 Hz full-array LastUseEpoch walks.
        internal int BindlessArrayMembershipCount;'''

# --- 9. TexturePool.cs (B11) ---

TPOOL_OLD_1 = '''                // Fetched, bound or synchronised by a binding or a bindless array within minimumAge seconds.
                if (epoch - texture.LastUseEpoch < minimumAge)
                {
                    continue;
                }'''

TPOOL_NEW_1 = '''                // Fetched, bound, currently referenced by a live bindless array, or used within minimumAge seconds.
                if (texture.BindlessArrayMembershipCount > 0 || epoch - texture.LastUseEpoch < minimumAge)
                {
                    continue;
                }'''

# --- 10. TextureBindingsArrayCache.cs (B11) ---

TBAC_OLD_1 = '''                if (replacing && previous != null && --_deltaReferences[previous] == 0)
                {
                    _deltaReferences.Remove(previous);
                    Textures.Remove(previous);
                }'''

TBAC_NEW_1 = '''                if (replacing && previous != null && --_deltaReferences[previous] == 0)
                {
                    _deltaReferences.Remove(previous);
                    RemoveTrackedTexture(previous);
                }'''

TBAC_OLD_2 = '''                    if (replacing)
                    {
                        texture.InBindlessArray = true; // RewindBox (adapt_array_log_membership)
                        NoteMember(texture); // RewindBox (adapt_array_membership_filter)
                        Textures[texture] = sequence;
                        NoteTextureAdded(texture); // RewindBox (adapt_array_sync_epochs)
                    }'''

TBAC_NEW_2 = '''                    if (replacing)
                    {
                        texture.InBindlessArray = true; // RewindBox (adapt_array_log_membership)
                        NoteMember(texture); // RewindBox (adapt_array_membership_filter)
                        AddTrackedTexture(texture, sequence);
                        NoteTextureAdded(texture); // RewindBox (adapt_array_sync_epochs)
                    }'''

TBAC_OLD_3 = '''                if (!isStore && _syncCurrent && (!blacklistScale || _syncedBlacklisted) &&
                    quiet && _syncSource.ContextUseEpoch == _syncedUseEpoch &&
                    (dirtyEpoch == _syncedDirtyEpoch ||
                     (dirtyLog - _syncedDirtyLog <= Texture.ChangeLogSize && dirtyLog - _syncedDirtyLog <= Textures.Count)))'''

TBAC_NEW_3 = '''                if (!isStore && _syncCurrent && (!blacklistScale || _syncedBlacklisted) &&
                    quiet &&
                    (dirtyEpoch == _syncedDirtyEpoch ||
                     (dirtyLog - _syncedDirtyLog <= Texture.ChangeLogSize && dirtyLog - _syncedDirtyLog <= Textures.Count)))'''

TBAC_OLD_4 = '''            public virtual void Reset()
            {
                Textures.Clear();
                _filter0 = _filter1 = _filter2 = _filter3 = 0; // RewindBox (adapt_array_membership_filter): with the set
                ForgetWalks(); // RewindBox (adapt_array_sync_epochs): the set is refilled
                DeltaReady = false;
            }'''

TBAC_NEW_4 = '''            internal void AddTrackedTexture(Texture texture, int sequence)
            {
                if (!Textures.ContainsKey(texture))
                {
                    texture.BindlessArrayMembershipCount++;
                }

                Textures[texture] = sequence;
            }

            internal void RemoveTrackedTexture(Texture texture)
            {
                if (Textures.Remove(texture))
                {
                    if (texture.BindlessArrayMembershipCount > 0)
                    {
                        texture.BindlessArrayMembershipCount--;
                    }

                    texture.LastUseEpoch = texture.ContextUseEpoch;
                }
            }

            internal void ClearTrackedTextures()
            {
                if (Textures.Count != 0)
                {
                    foreach (Texture texture in Textures.Keys)
                    {
                        if (texture.BindlessArrayMembershipCount > 0)
                        {
                            texture.BindlessArrayMembershipCount--;
                        }

                        texture.LastUseEpoch = texture.ContextUseEpoch;
                    }

                    Textures.Clear();
                }
            }

            public virtual void Reset()
            {
                ClearTrackedTextures();
                _filter0 = _filter1 = _filter2 = _filter3 = 0; // RewindBox (adapt_array_membership_filter): with the set
                ForgetWalks(); // RewindBox (adapt_array_sync_epochs): the set is refilled
                DeltaReady = false;
            }'''

TBAC_OLD_5 = '''                        if (texture != null)
                        {
                            texture.InBindlessArray = true; // RewindBox (adapt_array_log_membership)
                            entry.NoteMember(texture); // RewindBox (adapt_array_membership_filter)
                            entry.Textures[texture] = texture.InvalidatedSequence;'''

TBAC_NEW_5 = '''                        if (texture != null)
                        {
                            texture.InBindlessArray = true; // RewindBox (adapt_array_log_membership)
                            entry.NoteMember(texture); // RewindBox (adapt_array_membership_filter)
                            entry.AddTrackedTexture(texture, texture.InvalidatedSequence);'''

TBAC_OLD_6 = '''                    if (texture != null)
                    {
                        texture.InBindlessArray = true; // RewindBox (adapt_array_log_membership)
                        entry.NoteMember(texture); // RewindBox (adapt_array_membership_filter)
                        entry.Textures[texture] = texture.InvalidatedSequence;'''

TBAC_NEW_6 = '''                    if (texture != null)
                    {
                        texture.InBindlessArray = true; // RewindBox (adapt_array_log_membership)
                        entry.NoteMember(texture); // RewindBox (adapt_array_membership_filter)
                        entry.AddTrackedTexture(texture, texture.InvalidatedSequence);'''

TBAC_OLD_7 = '''                removedAny = true;

                if (entry.IsImage)
                {
                    entry.ImageArray.Dispose();
                }
                else
                {
                    entry.TextureArray.Dispose();
                }'''

TBAC_NEW_7 = '''                removedAny = true;
                entry.ClearTrackedTextures();

                if (entry.IsImage)
                {
                    entry.ImageArray.Dispose();
                }
                else
                {
                    entry.TextureArray.Dispose();
                }'''

TBAC_OLD_8 = '''                    // RewindBox (adapt_bindless_retention): the entry and its delta state leave the inventory.
                    Interlocked.Decrement(ref TextureArrayInventory.PoolEntries);
                    Interlocked.Add(ref TextureArrayInventory.PoolEntryBytes, -entry.DeltaBytes());

                    if (key.IsImage)
                    {
                        entry.ImageArray.Dispose();
                    }'''

TBAC_NEW_8 = '''                    // RewindBox (adapt_bindless_retention): the entry and its delta state leave the inventory.
                    Interlocked.Decrement(ref TextureArrayInventory.PoolEntries);
                    Interlocked.Add(ref TextureArrayInventory.PoolEntryBytes, -entry.DeltaBytes());
                    entry.ClearTrackedTextures();

                    if (key.IsImage)
                    {
                        entry.ImageArray.Dispose();
                    }'''

PATCHES = {
    LIBRARY: [
        (LIB_OLD_1, LIB_NEW_1),
        (LIB_OLD_2, LIB_NEW_2),
    ],
    VULKAN_RENDERER: [
        (VR_OLD_1, VR_NEW_1),
    ],
    SCHEDULER: [
        (SCHED_OLD_1, SCHED_NEW_1),
        (SCHED_OLD_2, SCHED_NEW_2),
        (SCHED_OLD_3, SCHED_NEW_3),
        (SCHED_OLD_4, SCHED_NEW_4),
        (SCHED_OLD_5, SCHED_NEW_5),
        (SCHED_OLD_6, SCHED_NEW_6),
        (SCHED_OLD_7, SCHED_NEW_7),
        (SCHED_OLD_8, SCHED_NEW_8),
    ],
    LAYOUT_CACHE: [
        (PLC_OLD_1, PLC_NEW_1),
    ],
    LAYOUT_ENTRY: [
        (PLCE_OLD_1, PLCE_NEW_1),
        (PLCE_OLD_2, PLCE_NEW_2),
    ],
    SHADER_COLLECTION: [
        (SC_OLD_1, SC_NEW_1),
    ],
    DESCRIPTOR_UPDATER: [
        (DSU_OLD_1, DSU_NEW_1),
        (DSU_OLD_2, DSU_NEW_2),
    ],
    TEXTURE: [
        (TEX_OLD_1, TEX_NEW_1),
    ],
    TEXTURE_POOL: [
        (TPOOL_OLD_1, TPOOL_NEW_1),
    ],
    BINDINGS_ARRAY_CACHE: [
        (TBAC_OLD_1, TBAC_NEW_1),
        (TBAC_OLD_2, TBAC_NEW_2),
        (TBAC_OLD_3, TBAC_NEW_3),
        (TBAC_OLD_4, TBAC_NEW_4),
        (TBAC_OLD_5, TBAC_NEW_5),
        (TBAC_OLD_6, TBAC_NEW_6),
        (TBAC_OLD_7, TBAC_NEW_7),
        (TBAC_OLD_8, TBAC_NEW_8),
    ],
}


def _sha(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def apply(source: Path) -> list[Path]:
    for rel, expected in BASELINE.items():
        actual = _sha(source / rel)
        assert actual == expected, f'{rel} baseline mismatch: {actual} != {expected}'

    touched = []
    for rel, pairs in PATCHES.items():
        path = source / rel
        for old, new in pairs:
            once(path, old, new)
        touched.append(path)
    return touched
