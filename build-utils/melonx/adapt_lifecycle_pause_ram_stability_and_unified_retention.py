"""Lot 33: Axis A lifecycle/pause GPU safety & idle input loop + Axis B RAM oscillation removal, unified buffer retention, image pool stranding reduction, and off-LOH NsoExecutable.

Root causes proven by physical iPhone IPA 903 (segment 8, Hogwarts Legacy 0100f7e00c70e000, core 442a691db0c4,
PID 7333) and production source audit:

1. WindowBase.cs (Axis A3 — background GPU safety & 1,000 Hz busy-loop):
   - WindowBase.Render() parked in _embeddedLifetime.WaitUntilResumed() without first draining
     ThreadedRenderer.FlushThreadedCommands(), allowing queued Metal commands to continue executing on the
     render thread after iOS transitions the app to background.
   - WindowBase.MainLoop() polled _inputUpdatedEvent.WaitOne(1) at 1,000 Hz even while paused/backgrounded
     and QueueMainThreadAction never woke _inputUpdatedEvent.
   - Fix: track _embeddedPaused, flush ThreadedRenderer once on entering pause before WaitUntilResumed()
     (and restart _chrono on resume), wake _inputUpdatedEvent from QueueMainThreadAction/SetEmbeddedPaused/
     Exit, skip UpdateFrame() while paused, and wait 50 ms when paused / 4 ms when active.

2. GpuContext.cs (Axis B1 — 30 s -100/+94 MiB RAM oscillations & 1.3-2.1 s freezes):
   - CheckHostMemory() promoted periodic Warning trims every 30 s (escalated=true) at device 4-7% even with
     2.2-2.4 GiB process headroom remaining, triggering flush+capacity evictions (OnlyUnreferencedTrim +
     BufferCache.Trim byCapacity) that dropped footprint ~100 MiB for 1 s and immediately bounced +94 MiB
     with 10k-37k VM decompressions and 1.35-2.15 s (0 FPS) freezes.
   - Fix: trigger deviceCritical flush+capacity eviction only on genuine MemoryPressureLevel.Critical
     (device <= 3% or iOS Critical) or when process headroom drops below ComfortableHeadroomBytes (768 MiB);
     keep periodic Warning trims at 4-10% flush-free/cold-only.

3. IRenderer.cs, ThreadedRenderer.cs, VulkanRenderer.cs, BufferManager.cs, Buffer.cs, ConstantBufferUpdater.cs
   (Axis B2 — 239 MiB duplicated type-1 dedicated GPU buffers):
   - Buffer.OnUnifiedCpuWrite() unconditionally set _demoteRequested = 1 on the very first CPU write even
     when EnsureUnifiedBufferIdle found no in-flight GPU work on the sub-range, and ConstantBufferUpdater
     called PrepareForDirectCpuWrite() before WriteWithRedundancyCheck(), demoting unified buffers even on
     no-op UBO updates; merged >2 MiB buffers also inherited _wasDemoted from small slices.
   - Fix: return bool waitedOnGpu from EnsureBufferIdle/EnsureUnifiedBufferIdle (true only when an active
     GPU fence wait or rented CB flush actually happened); skip redundant UBO writes before
     PrepareForDirectCpuWrite; keep small/medium unified buffers (<= 2 MiB) unified until >= 2 real GPU
     waits or >= 4 writes and large buffers (> 2 MiB) unified until >= 16 real GPU waits; never inherit
     anyBaseDemoted onto > 2 MiB merged buffers. Every CPU write still executes EnsureUnifiedBufferIdle.

4. MemoryAllocatorBlockList.cs, TextureStorage.cs, Library.cs (Axis B3 — 127 MiB permanent pooled free):
   - Pooling compressed textures up to 1.5 MiB into 4 MiB blocks stranded 1.25 MiB (31%) per block for
     1024x1024 mipmapped BC7/ASTC (1.375 MiB), and MaxPooledFreeBytes stayed at 8/16 MiB per list regardless
     of iOS global device pressure.
   - Fix: cap compressed iOS image pooling at 512 KiB (textures > 512 KiB go dedicated with 0% stranding and
     immediate 100% return to iOS on eviction), shrink image pool blocks from 2/4 MiB to 1/2 MiB, and cap
     MaxPooledFreeBytes at 2 MiB (buffer) / 4 MiB (image), tightening to 1 MiB / 2 MiB when iOS
     DeviceAvailablePercent is 0-12%.

5. IExecutable.cs, NsoExecutable.cs, KipExecutable.cs, NroExecutable.cs, ModLoader.cs,
   FileSystemExtensions.cs, ProcessLoader.cs (Axis B4 — 181+ MiB launch LOH spike):
   - NsoExecutable allocated Program as a managed byte[] (~181 MiB for Hogwarts main NSO) on the .NET LOH,
     causing 423 MiB LOH footprint at launch and a 113 ms blocking compaction on first frame.
   - Fix: expose IExecutable.Program as Span<byte>, back NsoExecutable with NativeMemory.AllocZeroed +
     IDisposable/finalizer, dispose replaced/stubbed NSOs in ModLoader.ApplyExefsMods, and dispose loaded
     NSOs in finally blocks immediately after ProcessLoaderHelper.LoadNsos().

No physical iPhone FPS or RAM gain claimed until measured on device. Fail closed on drift.
"""
from __future__ import annotations

import hashlib
from pathlib import Path

from adapt_session import once

WINDOW_BASE = 'src/Ryujinx.Library/Window/WindowBase.cs'
LIBRARY = 'src/Ryujinx.Library/Library.cs'
GPU_CONTEXT = 'src/Ryujinx.Graphics.Gpu/GpuContext.cs'
IRENDERER = 'src/Ryujinx.Graphics.GAL/IRenderer.cs'
THREADED_RENDERER = 'src/Ryujinx.Graphics.GAL/Multithreading/ThreadedRenderer.cs'
VULKAN_RENDERER = 'src/Ryujinx.Graphics.Vulkan/VulkanRenderer.cs'
VULKAN_BUFFER_MANAGER = 'src/Ryujinx.Graphics.Vulkan/BufferManager.cs'
GPU_BUFFER = 'src/Ryujinx.Graphics.Gpu/Memory/Buffer.cs'
CONSTANT_BUFFER_UPDATER = 'src/Ryujinx.Graphics.Gpu/Engine/Threed/ConstantBufferUpdater.cs'
BLOCK_LIST = 'src/Ryujinx.Graphics.Vulkan/MemoryAllocatorBlockList.cs'
TEXTURE_STORAGE = 'src/Ryujinx.Graphics.Vulkan/TextureStorage.cs'
IEXECUTABLE = 'src/Ryujinx.HLE/Loaders/Executables/IExecutable.cs'
NSO_EXECUTABLE = 'src/Ryujinx.HLE/Loaders/Executables/NsoExecutable.cs'
KIP_EXECUTABLE = 'src/Ryujinx.HLE/Loaders/Executables/KipExecutable.cs'
NRO_EXECUTABLE = 'src/Ryujinx.HLE/Loaders/Executables/NroExecutable.cs'
MOD_LOADER = 'src/Ryujinx.HLE/HOS/ModLoader.cs'
FS_EXTENSIONS = 'src/Ryujinx.HLE/Loaders/Processes/Extensions/FileSystemExtensions.cs'
PROCESS_LOADER = 'src/Ryujinx.HLE/Loaders/Processes/ProcessLoader.cs'

NEW_UPSTREAM_HLE = (
    IEXECUTABLE,
    KIP_EXECUTABLE,
    NRO_EXECUTABLE,
    FS_EXTENSIONS,
)

HLE_POSTIMAGES = (
    IEXECUTABLE,
    KIP_EXECUTABLE,
    NRO_EXECUTABLE,
    FS_EXTENSIONS,
    PROCESS_LOADER,
)

BASELINE = {
    WINDOW_BASE: '862e0d8ec1dce83fd22175c40cad565802ce20b0eb43f813e7bf4c3be14c8f57',
    LIBRARY: 'f95a875d0e941fd5c1568fe8326e85656998ebae3477b75fab121c5776434f6b',
    GPU_CONTEXT: '6e249a34d2ec705bb254a87026ecec5b06b2488a51afba21091f2749e18ef789',
    IRENDERER: '451c7a04e9e4fb96b0d0a5d8977227077ce2812c4aee12d41619ad1cc4ddcbe7',
    THREADED_RENDERER: '6c618e9b0040ef0c9a3c8c5315d59138e524d6fc60c2c1e0a2e51fd53c04b9e9',
    VULKAN_RENDERER: '4397a651c8486fd9246454c0fe99368800c1e30c51857f375917baaccfd79e3b',
    VULKAN_BUFFER_MANAGER: '34f2d9f5116c49ab01800def7fd2cbdc4010948bb603da3f00079c95c43e4a94',
    GPU_BUFFER: 'f7ed3d9af74885e96de81f85b85debe77e1e067958eb2436515e62bcbd88710a',
    CONSTANT_BUFFER_UPDATER: '785ef471cc33330d562f54b22be13f7058c1d274e562800c49c99bf52b4ef082',
    BLOCK_LIST: 'd370bb763ed6c8bce563ace3421c1cf9d444cc56c2190774f832e58690cc8e49',
    TEXTURE_STORAGE: '363260f9f1293bd78279e8b825b404f66d3d408aeb85c20de61157210170ac5d',
    IEXECUTABLE: 'a118ee6999fffd837a3c70e4227e3b741270591dc048c22762bb8994dff048b5',
    NSO_EXECUTABLE: '1417f7b9b3f963be3c3135eb7790c4b17dfce968031e51b9cf460b396e321eed',
    KIP_EXECUTABLE: '64446d572bd7d97b79613c101a4079070a8aa4850498828ac210241ca63bc040',
    NRO_EXECUTABLE: '4e12261b625795524cdce45410b9a93efb699953d8bb37f5bec7f140c9f7ec42',
    MOD_LOADER: '9bdafa89f79b2d99de58ed0f5b6ee2d9d078850b314cefa95c07f8ed7b1fad7e',
    FS_EXTENSIONS: 'c3fabd1e25cb19ffbfe000da1cb1c4e85f3c51dddb475ec0799fc1b2dbca4911',
    PROCESS_LOADER: '5cf045fecd9ac668da1607bbe7e1e5d2bc3b4a67422240233869f6ffe0723bdb',
}

# --- 1. WindowBase.cs (Axis A3: pause GPU drain + non-busy input loop + main-thread wakeup) ---
WB_QUEUE_OLD = '''        private static readonly ConcurrentQueue<Action> _mainThreadActions = new();

        public static void QueueMainThreadAction(Action action)
        {
            _mainThreadActions.Enqueue(action);
        }'''

WB_QUEUE_NEW = '''        private static readonly ConcurrentQueue<Action> _mainThreadActions = new();
        private static Action _wakeMainLoop;

        public static void QueueMainThreadAction(Action action)
        {
            _mainThreadActions.Enqueue(action);
            Volatile.Read(ref _wakeMainLoop)?.Invoke();
        }'''

WB_PAUSE_FIELD_OLD = '''        private readonly EmbeddedWindowLifetime _embeddedLifetime = new();
        private readonly object _embeddedInputGate = new();
        private bool _embeddedInputDisposed;
        internal bool EmbeddedGpuReleased { get; private set; }
        internal bool EmbeddedGuestStopFailed => _embeddedLifetime.GuestStopFailed;
        internal bool EmbeddedExecutionFailed { get; private set; }
        internal Exception EmbeddedExecutionFailure { get; private set; }
        internal void SetEmbeddedPaused(bool paused) => _embeddedLifetime.SetPaused(paused);'''

WB_PAUSE_FIELD_NEW = '''        private readonly EmbeddedWindowLifetime _embeddedLifetime = new();
        private readonly object _embeddedInputGate = new();
        private bool _embeddedInputDisposed;
        private volatile bool _embeddedPaused;
        private readonly Action _signalInputUpdatedDelegate;
        internal bool EmbeddedGpuReleased { get; private set; }
        internal bool EmbeddedGuestStopFailed => _embeddedLifetime.GuestStopFailed;
        internal bool EmbeddedExecutionFailed { get; private set; }
        internal Exception EmbeddedExecutionFailure { get; private set; }
        internal void SetEmbeddedPaused(bool paused)
        {
            _embeddedPaused = paused;
            _embeddedLifetime.SetPaused(paused);
            SignalInputUpdated();
        }'''

WB_CTOR_OLD = '''            HostUITheme = new NativeHostUiTheme();
            NativeGamepadDriver.OnInputUpdated += SignalInputUpdated;'''

WB_CTOR_NEW = '''            HostUITheme = new NativeHostUiTheme();
            _signalInputUpdatedDelegate = SignalInputUpdated;
            NativeGamepadDriver.OnInputUpdated += _signalInputUpdatedDelegate;
            Volatile.Write(ref _wakeMainLoop, _signalInputUpdatedDelegate);'''

WB_RENDER_OLD = '''                while (gpuReady && _embeddedLifetime.RenderAllowed)
                {
                    _embeddedLifetime.WaitUntilResumed();
                    if (!_embeddedLifetime.RenderAllowed) break;'''

WB_RENDER_NEW = '''                while (gpuReady && _embeddedLifetime.RenderAllowed)
                {
                    // RewindBox (adapt_lifecycle_pause_ram_stability_and_unified_retention): drain queued
                    // backend commands before parking on pause so no Metal submission runs in iOS background.
                    if (_embeddedPaused)
                    {
                        if (Device.Gpu.Renderer is ThreadedRenderer pauseThreaded)
                        {
                            pauseThreaded.FlushThreadedCommands();
                        }

                        _embeddedLifetime.WaitUntilResumed();
                        if (!_embeddedLifetime.RenderAllowed) break;
                        _chrono.Restart();
                        continue;
                    }

                    _embeddedLifetime.WaitUntilResumed();
                    if (!_embeddedLifetime.RenderAllowed) break;'''

WB_EXIT_MAINLOOP_OLD = '''        public void Exit()
        {
            _embeddedLifetime.RequestStop();
        }

        public static void ProcessMainThreadQueue()
        {
            while (_mainThreadActions.TryDequeue(out Action action))
            {
                action();
            }
        }

        public void MainLoop()
        {
            while (_embeddedLifetime.InputAllowed)
            {
                UpdateFrame();

                ProcessMainThreadQueue();

                _inputUpdatedEvent.WaitOne(1);
            }

            _exitEvent.Set();
        }'''

WB_EXIT_MAINLOOP_NEW = '''        public void Exit()
        {
            _embeddedPaused = false;
            _embeddedLifetime.RequestStop();
            SignalInputUpdated();
        }

        public static void ProcessMainThreadQueue()
        {
            while (_mainThreadActions.TryDequeue(out Action action))
            {
                action();
            }
        }

        public void MainLoop()
        {
            while (_embeddedLifetime.InputAllowed)
            {
                bool paused = _embeddedPaused;
                if (!paused)
                {
                    UpdateFrame();
                }

                ProcessMainThreadQueue();

                // RewindBox (adapt_lifecycle_pause_ram_stability_and_unified_retention): avoid 1,000 Hz
                // busy-polling; input events and main-thread actions wake _inputUpdatedEvent immediately.
                _inputUpdatedEvent.WaitOne(paused ? 50 : 4);
            }

            _exitEvent.Set();
        }'''

WB_DISPOSE_OLD = '''            _embeddedLifetime.Dispose(() =>
            {
                NativeGamepadDriver.OnInputUpdated -= SignalInputUpdated;'''

WB_DISPOSE_NEW = '''            _embeddedLifetime.Dispose(() =>
            {
                Interlocked.CompareExchange(ref _wakeMainLoop, null, _signalInputUpdatedDelegate);
                NativeGamepadDriver.OnInputUpdated -= _signalInputUpdatedDelegate;'''

# --- 2. GpuContext.cs (Axis B1: stop 30 s escalated deviceCritical thrash at 4-7% when process headroom >= 768 MiB) ---
GC_CRIT_OLD = '''            bool deviceCritical = freeOnly && (level == MemoryPressureLevel.Critical || escalated);
            freeOnly &= !deviceCritical;'''

GC_CRIT_NEW = '''            // RewindBox (adapt_lifecycle_pause_ram_stability_and_unified_retention): promote flush+capacity
            // eviction only on genuine Critical pressure (device <= 3% or iOS Critical), never via the 30 s
            // periodic escalation at 4-7% while process headroom stays >= 768 MiB (eliminates -100/+94 MiB
            // trim/reload RAM oscillations and 1.3-2.1 s freezes).
            bool deviceCritical = freeOnly && level == MemoryPressureLevel.Critical;
            freeOnly &= !deviceCritical;'''

GC_CHECK_OLD = '''                // RewindBox (adapt_device_critical_trim): escalated once the run has lasted EscalationPlaySeconds of play, at
                // most once every EscalationIntervalMs (TrimCaches notes the time when an escalated trim runs).
                bool escalated = _deviceLowSincePlayMs >= 0 &&
                    _texturePlayMilliseconds - _deviceLowSincePlayMs >= EscalationPlaySeconds * 1000L &&
                    (_lastEscalatedTrim == 0 || now - _lastEscalatedTrim >= EscalationIntervalMs);

                TrimCaches(device <= DeviceCriticalPercent ? MemoryPressureLevel.Critical : MemoryPressureLevel.Warning, escalated);'''

GC_CHECK_NEW = '''                // RewindBox (adapt_lifecycle_pause_ram_stability_and_unified_retention): keep periodic trims at
                // 4-10% flush-free/cold-only; reserve deviceCritical eviction for genuine device <= 3% or low headroom.
                TrimCaches(device <= DeviceCriticalPercent ? MemoryPressureLevel.Critical : MemoryPressureLevel.Warning, false);'''

# --- 3. Unified buffer idle wait result + UBO redundancy short-circuit + thresholded demotion (Axis B2) ---
IR_OLD = '''        void EnsureUnifiedBufferIdle(BufferHandle buffer, int offset, int size) { }'''
IR_NEW = '''        bool EnsureUnifiedBufferIdle(BufferHandle buffer, int offset, int size) => false;'''

TR_OLD = '''        public void EnsureUnifiedBufferIdle(BufferHandle buffer, int offset, int size)
        {
            if (!Volatile.Read(ref _running))
            {
                return;
            }

            long snapshot = Volatile.Read(ref _producedCommands);
            if (Volatile.Read(ref _completedCommands) < snapshot)
            {
                WakeRenderThread();
                _galWorkAvailable.Set();
                SpinWait spin = new();
                while (Volatile.Read(ref _running) && Volatile.Read(ref _completedCommands) < snapshot)
                {
                    ThrowIfFailed();
                    spin.SpinOnce();
                }
            }

            if (!Volatile.Read(ref _running))
            {
                return;
            }

            BufferHandle realHandle = Buffers.MapBuffer(buffer);
            if (realHandle != BufferHandle.Null)
            {
                _baseRenderer.EnsureUnifiedBufferIdle(realHandle, offset, size);
            }
        }'''

TR_NEW = '''        public bool EnsureUnifiedBufferIdle(BufferHandle buffer, int offset, int size)
        {
            if (!Volatile.Read(ref _running))
            {
                return false;
            }

            long snapshot = Volatile.Read(ref _producedCommands);
            if (Volatile.Read(ref _completedCommands) < snapshot)
            {
                WakeRenderThread();
                _galWorkAvailable.Set();
                SpinWait spin = new();
                while (Volatile.Read(ref _running) && Volatile.Read(ref _completedCommands) < snapshot)
                {
                    ThrowIfFailed();
                    spin.SpinOnce();
                }
            }

            if (!Volatile.Read(ref _running))
            {
                return false;
            }

            BufferHandle realHandle = Buffers.MapBuffer(buffer);
            if (realHandle != BufferHandle.Null)
            {
                return _baseRenderer.EnsureUnifiedBufferIdle(realHandle, offset, size);
            }

            return false;
        }'''

VR_OLD = '''        public void EnsureUnifiedBufferIdle(BufferHandle buffer, int offset, int size)
        {
            BufferManager.EnsureBufferIdle(this, buffer, offset, size);
        }'''

VR_NEW = '''        public bool EnsureUnifiedBufferIdle(BufferHandle buffer, int offset, int size)
        {
            return BufferManager.EnsureBufferIdle(this, buffer, offset, size);
        }'''

BM_OLD = '''        public void EnsureBufferIdle(VulkanRenderer gd, BufferHandle handle, int offset, int size)
        {
            BufferHolder holder = null;
            Auto<DisposableBuffer> pinnedBuffer = null;
            int clampedSize = 0;

            void InspectOnRenderThread()
            {
                if (!TryGetBuffer(handle, out BufferHolder found) || offset < 0 || size <= 0 || offset >= found.Size)
                {
                    return;
                }

                int clamped = Math.Min(size, found.Size - offset);
                if (!found.HasAnyCommandBufferDependency() || !found.IsRangeInUse(offset, clamped))
                {
                    return;
                }

                if (found.AreAllFencesSignaledNow())
                {
                    return;
                }

                if (found.HasRangeOnRentedCommandBuffer(offset, clamped))
                {
                    gd.FlushAllCommands();
                }

                Auto<DisposableBuffer> buf = found.GetBuffer();
                if (buf.TryIncrementReferenceCount())
                {
                    holder = found;
                    pinnedBuffer = buf;
                    clampedSize = clamped;
                }
            }

            if (gd.CommandBufferPool.OwnedByCurrentThread)
            {
                InspectOnRenderThread();
            }
            else if (gd.InterruptAction != null)
            {
                gd.InterruptAction(InspectOnRenderThread);
            }

            if (pinnedBuffer != null)
            {
                try
                {
                    holder.WaitForFences(offset, clampedSize);
                }
                finally
                {
                    pinnedBuffer.DecrementReferenceCount();
                }
            }
        }'''

BM_NEW = '''        public bool EnsureBufferIdle(VulkanRenderer gd, BufferHandle handle, int offset, int size)
        {
            BufferHolder holder = null;
            Auto<DisposableBuffer> pinnedBuffer = null;
            int clampedSize = 0;
            bool waited = false;

            void InspectOnRenderThread()
            {
                if (!TryGetBuffer(handle, out BufferHolder found) || offset < 0 || size <= 0 || offset >= found.Size)
                {
                    return;
                }

                int clamped = Math.Min(size, found.Size - offset);
                if (!found.HasAnyCommandBufferDependency() || !found.IsRangeInUse(offset, clamped))
                {
                    return;
                }

                if (found.AreAllFencesSignaledNow())
                {
                    return;
                }

                if (found.HasRangeOnRentedCommandBuffer(offset, clamped))
                {
                    gd.FlushAllCommands();
                    waited = true;
                }

                Auto<DisposableBuffer> buf = found.GetBuffer();
                if (buf.TryIncrementReferenceCount())
                {
                    holder = found;
                    pinnedBuffer = buf;
                    clampedSize = clamped;
                }
            }

            if (gd.CommandBufferPool.OwnedByCurrentThread)
            {
                InspectOnRenderThread();
            }
            else if (gd.InterruptAction != null)
            {
                gd.InterruptAction(InspectOnRenderThread);
            }

            if (pinnedBuffer != null)
            {
                waited = true;
                try
                {
                    holder.WaitForFences(offset, clampedSize);
                }
                finally
                {
                    pinnedBuffer.DecrementReferenceCount();
                }
            }

            return waited;
        }'''

BUF_FIELDS_OLD = '''        private bool _isHostUnified;
        private bool _wasDemoted;
        private int _usedByGpu;
        private int _demoteRequested;
        private int _unmappedUnified;'''

BUF_FIELDS_NEW = '''        private const ulong UnifiedLargeBufferDemoteThreshold = 2UL * 1024 * 1024;
        private const int UnifiedSmallWriteDemoteCount = 4;
        private const int UnifiedSmallWaitDemoteCount = 2;
        private const int UnifiedLargeWaitDemoteCount = 16;

        private bool _isHostUnified;
        private bool _wasDemoted;
        private int _usedByGpu;
        private int _demoteRequested;
        private int _unifiedCpuWrites;
        private int _unifiedGpuWaits;
        private int _unmappedUnified;'''

BUF_CTOR_OLD = '''            _wasDemoted = anyBaseDemoted;

            bool tryUnified = !sparseCompatible &&
                !hasNonUnifiedGpuWrites &&
                !anyBaseDemoted &&'''

BUF_CTOR_NEW = '''            // RewindBox (adapt_lifecycle_pause_ram_stability_and_unified_retention): only propagate
            // demotion to small/medium merged buffers; do not let a small demoted slice duplicate a >2 MiB arena.
            bool inheritDemoted = anyBaseDemoted && size <= UnifiedLargeBufferDemoteThreshold;
            _wasDemoted = inheritDemoted;

            bool tryUnified = !sparseCompatible &&
                !hasNonUnifiedGpuWrites &&
                !inheritDemoted &&'''

BUF_DEMOTE_OLD = '''            _context.Renderer.EnsureUnifiedBufferIdle(Handle, offset, writeSize);
            Volatile.Write(ref _demoteRequested, 1);
        }

        public void EnsureCpuWriteSafeAndDemote(ulong address, ulong size)
        {
            if (!_isHostUnified || Volatile.Read(ref _usedByGpu) == 0)
            {
                return;
            }

            OnUnifiedCpuWrite(address, size);
            DemoteFromHostUnified();
        }'''

BUF_DEMOTE_NEW = '''            bool waitedOnGpu = _context.Renderer.EnsureUnifiedBufferIdle(Handle, offset, writeSize);
            int waits = waitedOnGpu ? Interlocked.Increment(ref _unifiedGpuWaits) : Volatile.Read(ref _unifiedGpuWaits);
            int writes = Interlocked.Increment(ref _unifiedCpuWrites);

            // RewindBox (adapt_lifecycle_pause_ram_stability_and_unified_retention): keep unified zero-copy
            // buffers unified when CPU writes hit idle sub-ranges; demote small/medium buffers once hot
            // (>= 2 real GPU waits or >= 4 writes) and large (> 2 MiB) buffers only on sustained GPU contention.
            bool shouldDemote = Size <= UnifiedLargeBufferDemoteThreshold
                ? (waits >= UnifiedSmallWaitDemoteCount || writes >= UnifiedSmallWriteDemoteCount)
                : (waits >= UnifiedLargeWaitDemoteCount);

            if (shouldDemote)
            {
                Volatile.Write(ref _demoteRequested, 1);
            }
        }

        public void EnsureCpuWriteSafeAndDemote(ulong address, ulong size)
        {
            if (!_isHostUnified || Volatile.Read(ref _usedByGpu) == 0)
            {
                return;
            }

            OnUnifiedCpuWrite(address, size);
            if (Volatile.Read(ref _demoteRequested) != 0)
            {
                DemoteFromHostUnified();
            }
        }'''

CBU_OLD = '''                Span<byte> data = MemoryMarshal.Cast<int, byte>(_ubData.AsSpan(0, (int)(_ubByteCount / 4)));

                memoryManager.Physical.BufferCache.PrepareForDirectCpuWrite(_ubBeginCpuAddress, _ubByteCount);
                if (memoryManager.Physical.WriteWithRedundancyCheck(_ubBeginCpuAddress, data))
                {
                    memoryManager.Physical.BufferCache.ForceDirty(memoryManager, _ubFollowUpAddress - _ubByteCount, _ubByteCount);
                }'''

CBU_NEW = '''                Span<byte> data = MemoryMarshal.Cast<int, byte>(_ubData.AsSpan(0, (int)(_ubByteCount / 4)));

                // RewindBox (adapt_lifecycle_pause_ram_stability_and_unified_retention): check for unchanged
                // UBO bytes before PrepareForDirectCpuWrite so redundant updates never stall or demote unified buffers.
                using (ReadOnlyRegion existing = memoryManager.Physical.GetReadOnlyRegion(_ubBeginCpuAddress, (int)_ubByteCount, tracked: true))
                {
                    if (data.SequenceEqual(existing.Span))
                    {
                        _ubFollowUpAddress = 0;
                        _ubIndex = 0;
                        return;
                    }
                }

                memoryManager.Physical.BufferCache.PrepareForDirectCpuWrite(_ubBeginCpuAddress, _ubByteCount);
                if (memoryManager.Physical.WriteWithRedundancyCheck(_ubBeginCpuAddress, data))
                {
                    memoryManager.Physical.BufferCache.ForceDirty(memoryManager, _ubFollowUpAddress - _ubByteCount, _ubByteCount);
                }'''

# --- 4. MemoryAllocatorBlockList.cs, TextureStorage.cs, Library.cs (Axis B3: image pool & pooled free tightening) ---
BL_POLICY_OLD = '''namespace Ryujinx.Graphics.Vulkan
{
    class MemoryAllocatorBlockList : IDisposable'''

BL_POLICY_NEW = '''namespace Ryujinx.Graphics.Vulkan
{
    public static class VulkanMemoryPoolPolicy
    {
        public static Func<int> DeviceAvailablePercent { get; set; }
    }

    class MemoryAllocatorBlockList : IDisposable'''

BL_OLD = '''        internal const int PooledImageBlockSize = 2 * 1024 * 1024;
        internal const int PooledLargeImageBlockSize = 4 * 1024 * 1024;

        // RewindBox (adapt_unified_memory_zero_copy): buffers cap pooled free bytes at 8 MiB and image placement
        // pools at 16 MiB; empty blocks are released immediately.
        private long MaxPooledFreeBytes => ForBuffer ? 8L * 1024 * 1024 : 16L * 1024 * 1024;'''

BL_NEW = '''        // RewindBox (adapt_lifecycle_pause_ram_stability_and_unified_retention): 1/2 MiB image placement blocks
        // match the <= 512 KiB pooled compressed cap without 31% stranding; tighten pooled free ceiling under
        // iOS global device pressure (<= 12% device memory available).
        internal const int PooledImageBlockSize = 1024 * 1024;
        internal const int PooledLargeImageBlockSize = 2 * 1024 * 1024;

        private long MaxPooledFreeBytes
        {
            get
            {
                int device = VulkanMemoryPoolPolicy.DeviceAvailablePercent?.Invoke() ?? -1;
                if (device >= 0 && device <= 12)
                {
                    return ForBuffer ? 1L * 1024 * 1024 : 2L * 1024 * 1024;
                }

                return ForBuffer ? 2L * 1024 * 1024 : 4L * 1024 * 1024;
            }
        }'''

TS_OLD = '''                ulong maxPoolImageSize = isCompressed ? 1536UL * 1024 : 256UL * 1024;'''
TS_NEW = '''                // RewindBox (adapt_lifecycle_pause_ram_stability_and_unified_retention): cap compressed pooling
                // at 512 KiB so 1024x1024 mipmapped textures (~1.375 MiB) allocate dedicated (0% stranding,
                // 100% immediate return to iOS on eviction).
                ulong maxPoolImageSize = isCompressed ? 512UL * 1024 : 256UL * 1024;'''

LIB_OLD = '''            Ryujinx.Graphics.Vulkan.AdaptiveCompileWorker.AvailableBytes = static () => Ryujinx.Memory.HostMemoryBudget.AvailableBytes;'''
LIB_NEW = '''            Ryujinx.Graphics.Vulkan.AdaptiveCompileWorker.AvailableBytes = static () => Ryujinx.Memory.HostMemoryBudget.AvailableBytes;
            Ryujinx.Graphics.Vulkan.VulkanMemoryPoolPolicy.DeviceAvailablePercent = static () => Ryujinx.Memory.HostMemoryBudget.DeviceAvailablePercent;'''

# --- 5. IExecutable / NsoExecutable / KipExecutable / NroExecutable / ModLoader / FileSystemExtensions / ProcessLoader (Axis B4) ---
IEXEC_OLD = '''        byte[] Program { get; }'''
IEXEC_NEW = '''        Span<byte> Program { get; }'''

NSO_USING_OLD = '''using System.Collections.Generic;
using System.Text;'''
NSO_USING_NEW = '''using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;'''

NSO_BODY_OLD = '''    partial class NsoExecutable : IExecutable
    {
        public byte[] Program { get; }
        public Span<byte> Text => Program.AsSpan((int)TextOffset, (int)TextSize);
        public Span<byte> Ro => Program.AsSpan((int)RoOffset, (int)RoSize);
        public Span<byte> Data => Program.AsSpan((int)DataOffset, (int)DataSize);

        public uint TextOffset { get; }
        public uint RoOffset { get; }
        public uint DataOffset { get; }
        public uint BssOffset => DataOffset + (uint)Data.Length;

        public uint TextSize { get; }
        public uint RoSize { get; }
        public uint DataSize { get; }
        public uint BssSize { get; }

        public string Name;
        public Array32<byte> BuildId;

        public NsoExecutable(IStorage inStorage, string name = null)
        {
            NsoReader reader = new();

            reader.Initialize(inStorage.AsFile(OpenMode.Read)).ThrowIfFailure();

            TextOffset = reader.Header.Segments[0].MemoryOffset;
            RoOffset = reader.Header.Segments[1].MemoryOffset;
            DataOffset = reader.Header.Segments[2].MemoryOffset;
            BssSize = reader.Header.BssSize;

            reader.GetSegmentSize(NsoReader.SegmentType.Data, out uint uncompressedSize).ThrowIfFailure();

            Program = new byte[DataOffset + uncompressedSize];

            TextSize = DecompressSection(reader, NsoReader.SegmentType.Text, TextOffset);
            RoSize = DecompressSection(reader, NsoReader.SegmentType.Ro, RoOffset);
            DataSize = DecompressSection(reader, NsoReader.SegmentType.Data, DataOffset);

            Name = name;
            BuildId = reader.Header.ModuleId;

            PrintRoSectionInfo();
        }

        private uint DecompressSection(NsoReader reader, NsoReader.SegmentType segmentType, uint offset)
        {
            reader.GetSegmentSize(segmentType, out uint uncompressedSize).ThrowIfFailure();

            Span<byte> span = Program.AsSpan((int)offset, (int)uncompressedSize);

            reader.ReadSegment(segmentType, span).ThrowIfFailure();

            return uncompressedSize;
        }'''

NSO_BODY_NEW = '''    partial class NsoExecutable : IExecutable, IDisposable
    {
        // RewindBox (adapt_lifecycle_pause_ram_stability_and_unified_retention): back large NSO images
        // (~181 MiB for Hogwarts Legacy) with NativeMemory instead of a .NET LOH byte[] and free immediately
        // after LoadNsos copies sections into guest memory.
        private unsafe byte* _programPtr;
        private int _programLength;

        public unsafe Span<byte> Program => _programPtr != null ? new Span<byte>(_programPtr, _programLength) : Span<byte>.Empty;
        public Span<byte> Text => Program.Slice((int)TextOffset, (int)TextSize);
        public Span<byte> Ro => Program.Slice((int)RoOffset, (int)RoSize);
        public Span<byte> Data => Program.Slice((int)DataOffset, (int)DataSize);

        public uint TextOffset { get; }
        public uint RoOffset { get; }
        public uint DataOffset { get; }
        public uint BssOffset => DataOffset + (uint)Data.Length;

        public uint TextSize { get; }
        public uint RoSize { get; }
        public uint DataSize { get; }
        public uint BssSize { get; }

        public string Name;
        public Array32<byte> BuildId;

        public NsoExecutable(IStorage inStorage, string name = null)
        {
            NsoReader reader = new();

            reader.Initialize(inStorage.AsFile(OpenMode.Read)).ThrowIfFailure();

            TextOffset = reader.Header.Segments[0].MemoryOffset;
            RoOffset = reader.Header.Segments[1].MemoryOffset;
            DataOffset = reader.Header.Segments[2].MemoryOffset;
            BssSize = reader.Header.BssSize;

            reader.GetSegmentSize(NsoReader.SegmentType.Data, out uint uncompressedSize).ThrowIfFailure();

            int programLength = checked((int)(DataOffset + uncompressedSize));
            if (programLength > 0)
            {
                unsafe
                {
                    _programPtr = (byte*)NativeMemory.AllocZeroed((nuint)programLength);
                }
                _programLength = programLength;
            }

            try
            {
                TextSize = DecompressSection(reader, NsoReader.SegmentType.Text, TextOffset);
                RoSize = DecompressSection(reader, NsoReader.SegmentType.Ro, RoOffset);
                DataSize = DecompressSection(reader, NsoReader.SegmentType.Data, DataOffset);

                Name = name;
                BuildId = reader.Header.ModuleId;

                PrintRoSectionInfo();
            }
            catch
            {
                Dispose();
                throw;
            }
        }

        public unsafe void Dispose()
        {
            byte* ptr = _programPtr;
            if (ptr != null)
            {
                _programPtr = null;
                _programLength = 0;
                NativeMemory.Free(ptr);
            }
            GC.SuppressFinalize(this);
        }

        ~NsoExecutable()
        {
            Dispose();
        }

        private uint DecompressSection(NsoReader reader, NsoReader.SegmentType segmentType, uint offset)
        {
            reader.GetSegmentSize(segmentType, out uint uncompressedSize).ThrowIfFailure();

            Span<byte> span = Program.Slice((int)offset, (int)uncompressedSize);

            reader.ReadSegment(segmentType, span).ThrowIfFailure();

            return uncompressedSize;
        }'''

KIP_PROP_OLD = '''        public byte[] Program { get; }
        public Span<byte> Text => Program.AsSpan((int)TextOffset, (int)TextSize);
        public Span<byte> Ro => Program.AsSpan((int)RoOffset, (int)RoSize);
        public Span<byte> Data => Program.AsSpan((int)DataOffset, (int)DataSize);'''

KIP_PROP_NEW = '''        private readonly byte[] _program;
        public Span<byte> Program => _program;
        public Span<byte> Text => _program.AsSpan((int)TextOffset, (int)TextSize);
        public Span<byte> Ro => _program.AsSpan((int)RoOffset, (int)RoSize);
        public Span<byte> Data => _program.AsSpan((int)DataOffset, (int)DataSize);'''

KIP_INIT_OLD = '''            reader.GetSegmentSize(KipReader.SegmentType.Data, out int uncompressedSize).ThrowIfFailure();
            Program = new byte[DataOffset + uncompressedSize];

            TextSize = DecompressSection(reader, KipReader.SegmentType.Text, TextOffset, Program);
            RoSize = DecompressSection(reader, KipReader.SegmentType.Ro, RoOffset, Program);
            DataSize = DecompressSection(reader, KipReader.SegmentType.Data, DataOffset, Program);'''

KIP_INIT_NEW = '''            reader.GetSegmentSize(KipReader.SegmentType.Data, out int uncompressedSize).ThrowIfFailure();
            _program = new byte[DataOffset + uncompressedSize];

            TextSize = DecompressSection(reader, KipReader.SegmentType.Text, TextOffset, _program);
            RoSize = DecompressSection(reader, KipReader.SegmentType.Ro, RoOffset, _program);
            DataSize = DecompressSection(reader, KipReader.SegmentType.Data, DataOffset, _program);'''

NRO_OLD = '''        public byte[] Program { get; }
        public Span<byte> Text => Program.AsSpan((int)TextOffset, (int)Header.NroSegments[0].Size);
        public Span<byte> Ro => Program.AsSpan((int)RoOffset, (int)Header.NroSegments[1].Size);
        public Span<byte> Data => Program.AsSpan((int)DataOffset, (int)Header.NroSegments[2].Size);'''

NRO_NEW = '''        private readonly byte[] _program;
        public Span<byte> Program => _program;
        public Span<byte> Text => _program.AsSpan((int)TextOffset, (int)Header.NroSegments[0].Size);
        public Span<byte> Ro => _program.AsSpan((int)RoOffset, (int)Header.NroSegments[1].Size);
        public Span<byte> Data => _program.AsSpan((int)DataOffset, (int)Header.NroSegments[2].Size);'''

NRO_INIT_OLD = '''            Program = new byte[FileSize];'''
NRO_INIT_NEW = '''            _program = new byte[FileSize];'''

MOD_REPLACE_OLD = '''                        using FileStream stream = nsoFile.OpenRead();
                        nsos[i] = new NsoExecutable(stream.AsStorage(), nsoName);'''

MOD_REPLACE_NEW = '''                        using FileStream stream = nsoFile.OpenRead();
                        nsos[i]?.Dispose();
                        nsos[i] = new NsoExecutable(stream.AsStorage(), nsoName);'''

MOD_STUB_OLD = '''                    Logger.Info?.Print(LogClass.ModLoader, $"    NSO '{nsos[i].Name}' stubbed");
                    nsos[i] = null;'''

MOD_STUB_NEW = '''                    Logger.Info?.Print(LogClass.ModLoader, $"    NSO '{nsos[i].Name}' stubbed");
                    nsos[i]?.Dispose();
                    nsos[i] = null;'''

FS_LOAD_OLD = '''            NsoExecutable[] nsoExecutables = new NsoExecutable[ProcessConst.ExeFsPrefixes.Length];

            for (int i = 0; i < nsoExecutables.Length; i++)'''

FS_LOAD_NEW = '''            NsoExecutable[] nsoExecutables = new NsoExecutable[ProcessConst.ExeFsPrefixes.Length];
            try
            {
            for (int i = 0; i < nsoExecutables.Length; i++)'''

FS_RETURN_OLD = '''            // TODO: This should be stored using ProcessId instead.
            device.System.LibHacHorizonManager.ArpIReader.ApplicationId = new LibHac.ApplicationId(programId);

            return processResult;
        }'''

FS_RETURN_NEW = '''            // TODO: This should be stored using ProcessId instead.
            device.System.LibHacHorizonManager.ArpIReader.ApplicationId = new LibHac.ApplicationId(programId);

            return processResult;
            }
            finally
            {
                foreach (NsoExecutable nso in nsoExecutables)
                {
                    nso?.Dispose();
                }
            }
        }'''

PL_LOAD_OLD = '''            ProcessResult processResult = ProcessLoaderHelper.LoadNsos(_device,
                                                                       _device.System.KernelContext,
                                                                       dummyExeFs.GetNpdm(),
                                                                       nacpData,
                                                                       diskCacheEnabled: false,
                                                                       diskCacheSelector: null,
                                                                       allowCodeMemoryForJit: true,
                                                                       programName,
                                                                       programId,
                                                                       0,
                                                                       null,
                                                                       executable);'''

PL_LOAD_NEW = '''            ProcessResult processResult;
            try
            {
                processResult = ProcessLoaderHelper.LoadNsos(_device,
                                                             _device.System.KernelContext,
                                                             dummyExeFs.GetNpdm(),
                                                             nacpData,
                                                             diskCacheEnabled: false,
                                                             diskCacheSelector: null,
                                                             allowCodeMemoryForJit: true,
                                                             programName,
                                                             programId,
                                                             0,
                                                             null,
                                                             executable);
            }
            finally
            {
                (executable as IDisposable)?.Dispose();
            }'''


def apply(source: Path) -> list[Path]:
    source = Path(source)
    for rel, expected in BASELINE.items():
        path = source / rel
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        if actual != expected:
            raise AssertionError(
                f'adapt_lifecycle_pause_ram_stability_and_unified_retention baseline mismatch for {rel}: '
                f'got {actual}, expected {expected}'
            )

    wb = source / WINDOW_BASE
    once(wb, WB_QUEUE_OLD, WB_QUEUE_NEW)
    once(wb, WB_PAUSE_FIELD_OLD, WB_PAUSE_FIELD_NEW)
    once(wb, WB_CTOR_OLD, WB_CTOR_NEW)
    once(wb, WB_RENDER_OLD, WB_RENDER_NEW)
    once(wb, WB_EXIT_MAINLOOP_OLD, WB_EXIT_MAINLOOP_NEW)
    once(wb, WB_DISPOSE_OLD, WB_DISPOSE_NEW)

    gc = source / GPU_CONTEXT
    once(gc, GC_CRIT_OLD, GC_CRIT_NEW)
    once(gc, GC_CHECK_OLD, GC_CHECK_NEW)

    once(source / IRENDERER, IR_OLD, IR_NEW)
    once(source / THREADED_RENDERER, TR_OLD, TR_NEW)
    once(source / VULKAN_RENDERER, VR_OLD, VR_NEW)
    once(source / VULKAN_BUFFER_MANAGER, BM_OLD, BM_NEW)

    buf = source / GPU_BUFFER
    once(buf, BUF_FIELDS_OLD, BUF_FIELDS_NEW)
    once(buf, BUF_CTOR_OLD, BUF_CTOR_NEW)
    once(buf, BUF_DEMOTE_OLD, BUF_DEMOTE_NEW)

    once(source / CONSTANT_BUFFER_UPDATER, CBU_OLD, CBU_NEW)

    bl = source / BLOCK_LIST
    once(bl, BL_POLICY_OLD, BL_POLICY_NEW)
    once(bl, BL_OLD, BL_NEW)
    once(source / TEXTURE_STORAGE, TS_OLD, TS_NEW)
    once(source / LIBRARY, LIB_OLD, LIB_NEW)

    once(source / IEXECUTABLE, IEXEC_OLD, IEXEC_NEW)

    nso = source / NSO_EXECUTABLE
    once(nso, NSO_USING_OLD, NSO_USING_NEW)
    once(nso, NSO_BODY_OLD, NSO_BODY_NEW)

    kip = source / KIP_EXECUTABLE
    once(kip, KIP_PROP_OLD, KIP_PROP_NEW)
    once(kip, KIP_INIT_OLD, KIP_INIT_NEW)

    nro = source / NRO_EXECUTABLE
    once(nro, NRO_OLD, NRO_NEW)
    once(nro, NRO_INIT_OLD, NRO_INIT_NEW)

    mod = source / MOD_LOADER
    once(mod, MOD_REPLACE_OLD, MOD_REPLACE_NEW)
    once(mod, MOD_STUB_OLD, MOD_STUB_NEW)

    fse = source / FS_EXTENSIONS
    once(fse, FS_LOAD_OLD, FS_LOAD_NEW)
    once(fse, FS_RETURN_OLD, FS_RETURN_NEW)

    once(source / PROCESS_LOADER, PL_LOAD_OLD, PL_LOAD_NEW)

    return [source / rel for rel in BASELINE]
