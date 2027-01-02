// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

using System;
using System.Buffers;
using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;
using Ryujinx.Common.Configuration;
using Ryujinx.Common.Logging;
using Ryujinx.Common.Memory;
using Ryujinx.Graphics.GAL;
using Ryujinx.Graphics.Shader;
using Ryujinx.Graphics.Shader.Translation;
using Ryujinx.Memory;

namespace Ryujinx.Library.Metal;

internal static unsafe class RbxMetalDescHelpers
{
    public static void SetBlend(ref RbxMetalRenderPipelineDesc desc, int index, in RbxMetalBlendAttachment blend)
    {
        if ((uint)index >= 8u) return;
        fixed (byte* basePtr = desc.BlendsBytes)
        {
            ((RbxMetalBlendAttachment*)basePtr)[index] = blend;
        }
    }

    public static RbxMetalBlendAttachment GetBlend(in RbxMetalRenderPipelineDesc desc, int index)
    {
        if ((uint)index >= 8u) return default;
        fixed (byte* basePtr = desc.BlendsBytes)
        {
            return ((RbxMetalBlendAttachment*)basePtr)[index];
        }
    }

    public static void SetAttrib(ref RbxMetalRenderPipelineDesc desc, int index, in RbxMetalVertexAttrib attrib)
    {
        if ((uint)index >= 32u) return;
        fixed (byte* basePtr = desc.AttribsBytes)
        {
            ((RbxMetalVertexAttrib*)basePtr)[index] = attrib;
        }
    }

    public static RbxMetalVertexAttrib GetAttrib(in RbxMetalRenderPipelineDesc desc, int index)
    {
        if ((uint)index >= 32u) return default;
        fixed (byte* basePtr = desc.AttribsBytes)
        {
            return ((RbxMetalVertexAttrib*)basePtr)[index];
        }
    }

    public static void SetVbLayout(ref RbxMetalRenderPipelineDesc desc, int index, in RbxMetalVertexBufferLayout layout)
    {
        if ((uint)index >= 32u) return;
        fixed (byte* basePtr = desc.VbLayoutsBytes)
        {
            ((RbxMetalVertexBufferLayout*)basePtr)[index] = layout;
        }
    }

    public static RbxMetalVertexBufferLayout GetVbLayout(in RbxMetalRenderPipelineDesc desc, int index)
    {
        if ((uint)index >= 32u) return default;
        fixed (byte* basePtr = desc.VbLayoutsBytes)
        {
            return ((RbxMetalVertexBufferLayout*)basePtr)[index];
        }
    }

    public static void SetColorFormat(ref RbxMetalRenderPipelineDesc desc, int index, uint format)
    {
        if ((uint)index >= 8u) return;
        fixed (uint* basePtr = desc.ColorFormats)
        {
            basePtr[index] = format;
        }
    }

    public static uint GetColorFormat(in RbxMetalRenderPipelineDesc desc, int index)
    {
        if ((uint)index >= 8u) return 0u;
        fixed (uint* basePtr = desc.ColorFormats)
        {
            return basePtr[index];
        }
    }

    public static void SetColorAttachment(ref RbxMetalRenderPassDesc desc, int index, in RbxMetalColorAttachment att)
    {
        if ((uint)index >= 8u) return;
        fixed (byte* basePtr = desc.ColorsBytes)
        {
            ((RbxMetalColorAttachment*)basePtr)[index] = att;
        }
    }
}

internal sealed class UrgentDemandTicket
{
    internal const int LaneBackgroundQueued = 0;
    internal const int LaneBackgroundRunning = 1;
    internal const int LaneDemand = 2;
    internal const int LaneDropped = 3;

    internal int Hits = 1;
    internal int Started;
    internal int LaneState = LaneDemand;
    internal long EnqueuedTicks;
    internal long LastHitFrame;
}

internal sealed partial class MetalCompileScheduler : IDisposable
{
    private const int CompileWorkerStackBytes = 4 * 1024 * 1024;
    internal const int ParallelHelpHitsThreshold = int.MaxValue / 4;

    // Darwin pthread QoS classes (sys/qos.h): NativeAOT ignores ThreadPriority on iOS,
    // leaving DemandCompile at Mach priority 31 behind RenderThread (47).
    private const uint QosClassUserInitiated = 0x19;
    private const uint QosClassUtility = 0x11;
    private const uint QosClassBackground = 0x09;

    [LibraryImport("/usr/lib/libSystem.B.dylib", EntryPoint = "pthread_set_qos_class_self_np")]
    private static partial int PthreadSetQosClassSelfNp(uint qosClass, int relativePriority);

    internal static void TrySetDarwinThreadQos(uint qosClass)
    {
        if (OperatingSystem.IsIOS() || OperatingSystem.IsMacOS())
        {
            try
            {
                _ = PthreadSetQosClassSelfNp(qosClass, 0);
            }
            catch
            {
            }
        }
    }

    private readonly object _urgentDemandLock = new();
    private readonly List<(UrgentDemandTicket Ticket, uint Seq, Action Work)> _urgentDemandList = new();
    private uint _urgentDemandSeq;
    private readonly ConcurrentQueue<Action> _urgentComputeQueue = new();
    private readonly ConcurrentQueue<Action> _normalDemandQueue = new();
    private readonly SemaphoreSlim _demandSignal = new(0);
    private readonly SemaphoreSlim _extraDemandSignal = new(0);
    private int _extraDemandWakePending;
    private readonly BlockingCollection<(Action Work, Action OnDropped)> _backgroundQueue = new();
    private readonly object _aotManifestLock = new();
    private readonly List<(uint Order, uint Seq, Func<bool> Work)> _aotManifestQueue = new();
    private uint _aotManifestSeq;
    private readonly ConcurrentQueue<Func<bool>> _aotQueue = new();
    private readonly ConcurrentQueue<Func<bool>> _aotStageQueue = new();
    private readonly SemaphoreSlim _aotSignal = new(0);
    private readonly Thread[] _demandThreads;
    private readonly Thread[] _backgroundThreads;
    private readonly Thread[] _aotThreads;
    private readonly CancellationTokenSource _shutdownCts = new();
    private readonly Func<bool> _isGameplayActive;
    private readonly Func<ulong> _getDeviceAllocatedBytes;
    private readonly Func<bool> _isActiveHeavyRendering;
    private readonly object _syncCompileWaitLock = new();
    private int _syncCompileWakeSeq;
    private volatile bool _disposed;
    private int _activeDemandWork;
    private int _busyDemandWorkers;
    private int _activeSyncCompiles;
    private long _lastForegroundCompileTicks;
    private long _currentFrame;

    public void NoteFrame(long frame) => Volatile.Write(ref _currentFrame, frame);

    internal void RecordUrgentHit(UrgentDemandTicket ticket, bool boundedWait)
    {
        if (ticket == null) return;
        long frame = Volatile.Read(ref _currentFrame);
        if (frame <= 0)
        {
            Interlocked.Add(ref ticket.Hits, boundedWait ? 8 : 1);
            return;
        }
        long target = (frame << 1) | (boundedWait ? 1L : 0L);
        while (true)
        {
            long prev = Volatile.Read(ref ticket.LastHitFrame);
            if (prev >= target)
            {
                return;
            }
            if (Interlocked.CompareExchange(ref ticket.LastHitFrame, target, prev) == prev)
            {
                bool sameFrameUpgrade = boundedWait && prev == (frame << 1);
                Interlocked.Add(ref ticket.Hits, sameFrameUpgrade ? 7 : (boundedWait ? 8 : 1));
                return;
            }
        }
    }

    private void WakeSyncCompileWaiters()
    {
        Interlocked.Increment(ref _syncCompileWakeSeq);
        lock (_syncCompileWaitLock)
        {
            Monitor.PulseAll(_syncCompileWaitLock);
        }
    }

    public void EnterSyncCompile() => Interlocked.Increment(ref _activeSyncCompiles);
    public void ExitSyncCompile()
    {
        Volatile.Write(ref _lastForegroundCompileTicks, Stopwatch.GetTimestamp());
        if (Interlocked.Decrement(ref _activeSyncCompiles) == 0)
        {
            WakeSyncCompileWaiters();
            MaybeWakeExtraDemandWorker();
        }
    }

    public bool HasSyncCompile => Volatile.Read(ref _activeSyncCompiles) > 0;
    public int ActiveDemandWork => Volatile.Read(ref _activeDemandWork);
    public int DemandWorkerCount => _demandThreads.Length;
    public int EffectiveDemandWorkerCount => CanUseExtraDemandWorker() ? _demandThreads.Length : 2;
    public int BusyDemandWorkers => Volatile.Read(ref _busyDemandWorkers);
    public bool AreDemandWorkersSaturated => Volatile.Read(ref _busyDemandWorkers) >= EffectiveDemandWorkerCount;

    private bool CanUseExtraDemandWorker()
    {
        if (HostMemoryBudget.AvailableBytes < HighHeadroomMenuAvailableBytes) return false;
        ulong devBytes = _getDeviceAllocatedBytes != null ? _getDeviceAllocatedBytes() : 0UL;
        if (devBytes >= AotSecondaryMaxDeviceAllocatedBytes) return false;
        int avail = HostMemoryBudget.DeviceAvailablePercent;
        return avail < 0 || avail >= 14;
    }

    private void MaybeWakeExtraDemandWorker()
    {
        if (!_disposed &&
            Volatile.Read(ref _activeDemandWork) >= 2 &&
            CanUseExtraDemandWorker() &&
            Interlocked.CompareExchange(ref _extraDemandWakePending, 1, 0) == 0)
        {
            try
            {
                _extraDemandSignal.Release();
            }
            catch (ObjectDisposedException)
            {
            }
        }
    }

    private bool HasHighPriorityCompile =>
        Volatile.Read(ref _activeSyncCompiles) > 0 || Volatile.Read(ref _activeDemandWork) > 0;

    private bool IsQuietSinceForeground(long minQuietMs)
    {
        long last = Volatile.Read(ref _lastForegroundCompileTicks);
        if (last == 0) return true;
        long elapsedMs = (Stopwatch.GetTimestamp() - last) * 1000L / Stopwatch.Frequency;
        return elapsedMs >= minQuietMs;
    }

    public bool IsQuietForArchiveSave(long minQuietMs) =>
        !HasHighPriorityCompile && IsQuietSinceForeground(minQuietMs);

    public MetalCompileScheduler(
        Func<bool> isGameplayActive = null,
        Func<ulong> getDeviceAllocatedBytes = null,
        Func<bool> isActiveHeavyRendering = null)
    {
        _isGameplayActive = isGameplayActive;
        _getDeviceAllocatedBytes = getDeviceAllocatedBytes;
        _isActiveHeavyRendering = isActiveHeavyRendering;
        // Keep 2 base demand shader workers always ready (safe for low-RAM titles such as Hogwarts Legacy
        // at 6-10% avail) plus a 3rd high-headroom burst worker that stays completely asleep unless
        // >= 2.5 GiB free and avail >= 14% (e.g. SSBU at 18-22% avail) to drain async bursts +50% faster.
        const int demandCount = 3;
        _demandThreads = new Thread[demandCount];
        for (int i = 0; i < _demandThreads.Length; i++)
        {
            int workerIdx = i;
            _demandThreads[i] = new Thread(() => RunDemandLane(workerIdx), CompileWorkerStackBytes)
            {
                Name = $"Metal.DemandCompile.{workerIdx}",
                IsBackground = true,
                Priority = ThreadPriority.AboveNormal,
            };
            _demandThreads[i].Start();
        }

        // Keep speculative background and AOT preload to 1 yielding lane each so they never
        // saturate Apple's MTLCompilerService XPC daemon ahead of RenderThread / DemandCompile.
        _backgroundThreads = new Thread[1];
        _backgroundThreads[0] = new Thread(() => RunLane(_backgroundQueue, "MetalCompileBackground"), CompileWorkerStackBytes)
        {
            Name = "Metal.BackgroundCompile.0",
            IsBackground = true,
            Priority = ThreadPriority.BelowNormal,
        };
        _backgroundThreads[0].Start();

        // Run 2 yielding AOT lanes at QOS_CLASS_UTILITY (worker 1 gated on avail >= 10%) so menus
        // and high-headroom games (e.g. SSBU at 9-22% avail) hydrate cached Metal 4 shaders in parallel
        // without stalling behind iOS E-core Background QoS throttling, while low-RAM titles stay single-lane.
        const int aotCount = 2;
        _aotThreads = new Thread[aotCount];
        for (int i = 0; i < aotCount; i++)
        {
            int workerIdx = i;
            _aotThreads[i] = new Thread(() => RunAotLane(workerIdx), CompileWorkerStackBytes)
            {
                Name = $"Metal.AotPreload.{workerIdx}",
                IsBackground = true,
                Priority = ThreadPriority.BelowNormal,
            };
            _aotThreads[i].Start();
        }
    }

    public void Enqueue(Action work, bool demand, bool urgent = false, bool isUrgentCompute = false, Action onDropped = null)
    {
        if (_disposed || work == null)
        {
            try { onDropped?.Invoke(); } catch { }
            return;
        }
        if (demand && !isUrgentCompute && urgent)
        {
            EnqueueUrgent(work);
            return;
        }
        bool incremented = false;
        try
        {
            if (demand)
            {
                Interlocked.Increment(ref _activeDemandWork);
                incremented = true;
                if (isUrgentCompute)
                {
                    _urgentComputeQueue.Enqueue(work);
                    WakeSyncCompileWaiters();
                }
                else
                {
                    _normalDemandQueue.Enqueue(work);
                }
                _demandSignal.Release();
                MaybeWakeExtraDemandWorker();
            }
            else
            {
                _backgroundQueue.Add((work, onDropped));
            }
        }
        catch (InvalidOperationException)
        {
            if (incremented)
            {
                Interlocked.Decrement(ref _activeDemandWork);
            }
            else
            {
                try { onDropped?.Invoke(); } catch { }
            }
        }
    }

    public UrgentDemandTicket EnqueueUrgent(Action work, UrgentDemandTicket existingTicket = null)
    {
        UrgentDemandTicket ticket = existingTicket ?? new UrgentDemandTicket();
        if (_disposed || work == null) return ticket;
        if (Volatile.Read(ref ticket.EnqueuedTicks) == 0)
        {
            Volatile.Write(ref ticket.EnqueuedTicks, Stopwatch.GetTimestamp());
        }
        long curFrame = Volatile.Read(ref _currentFrame);
        if (curFrame > 0)
        {
            Interlocked.CompareExchange(ref ticket.LastHitFrame, curFrame << 1, 0L);
        }
        uint seq = 0;
        bool added = false;
        try
        {
            Interlocked.Increment(ref _activeDemandWork);
            lock (_urgentDemandLock)
            {
                seq = unchecked(_urgentDemandSeq++);
                _urgentDemandList.Add((ticket, seq, work));
                added = true;
            }
            _demandSignal.Release();
            if (Volatile.Read(ref ticket.Hits) >= ParallelHelpHitsThreshold)
            {
                WakeSyncCompileWaiters();
            }
            MaybeWakeExtraDemandWorker();
        }
        catch (InvalidOperationException)
        {
            bool removed = !added;
            if (added)
            {
                lock (_urgentDemandLock)
                {
                    for (int i = _urgentDemandList.Count - 1; i >= 0; i--)
                    {
                        if (_urgentDemandList[i].Seq == seq && ReferenceEquals(_urgentDemandList[i].Ticket, ticket))
                        {
                            _urgentDemandList[i] = _urgentDemandList[_urgentDemandList.Count - 1];
                            _urgentDemandList.RemoveAt(_urgentDemandList.Count - 1);
                            removed = true;
                            break;
                        }
                    }
                }
            }
            if (removed)
            {
                Interlocked.Decrement(ref _activeDemandWork);
            }
        }
        return ticket;
    }

    private bool TryDequeueHighestHitUrgent(out Action work, out UrgentDemandTicket ticket, bool onlyParallelHelp = false)
    {
        lock (_urgentDemandLock)
        {
            int count = _urgentDemandList.Count;
            if (count == 0)
            {
                work = null;
                ticket = null;
                return false;
            }
            long nowTicks = Stopwatch.GetTimestamp();
            long freq = Stopwatch.Frequency;
            int bestIdx = -1;
            int bestScore = int.MinValue;
            uint bestSeq = 0;
            for (int i = 0; i < count; i++)
            {
                var cur = _urgentDemandList[i];
                int curHits = Volatile.Read(ref cur.Ticket.Hits);
                if (onlyParallelHelp && curHits < ParallelHelpHitsThreshold)
                {
                    continue;
                }
                int curScore = curHits;
                if (curHits < ParallelHelpHitsThreshold)
                {
                    long enq = Volatile.Read(ref cur.Ticket.EnqueuedTicks);
                    long ageMs = (enq > 0 && nowTicks > enq) ? ((nowTicks - enq) * 1000L) / freq : 0L;
                    int ageBonus = (int)Math.Min(1000L, ageMs / 16L) + (ageMs >= 250L ? 16 : 0);
                    curScore = Math.Min(ParallelHelpHitsThreshold - 1, curHits + ageBonus);
                }
                if (bestIdx < 0 || curScore > bestScore || (curScore == bestScore && unchecked((int)(cur.Seq - bestSeq)) < 0))
                {
                    bestIdx = i;
                    bestScore = curScore;
                    bestSeq = cur.Seq;
                }
            }
            if (bestIdx < 0)
            {
                work = null;
                ticket = null;
                return false;
            }
            var chosen = _urgentDemandList[bestIdx];
            _urgentDemandList[bestIdx] = _urgentDemandList[count - 1];
            _urgentDemandList.RemoveAt(count - 1);
            ticket = chosen.Ticket;
            Volatile.Write(ref ticket.Started, 1);
            work = chosen.Work;
            return true;
        }
    }

    private bool TryDequeueDemandWork(
        ref int urgentStreak,
        bool syncCompileOnly,
        out Action work,
        out bool isUrgentCompute,
        out bool isParallelHelp)
    {
        work = null;
        isUrgentCompute = false;
        isParallelHelp = false;
        if (_urgentComputeQueue.TryDequeue(out work))
        {
            isUrgentCompute = true;
            urgentStreak++;
            return true;
        }
        if (syncCompileOnly)
        {
            // While RenderThread is inside a synchronous blocking shader/PSO compile, do not let
            // DemandCompile workers dequeue speculative/skippable async graphics compiles and saturate
            // MTLCompilerService XPC ahead of RenderThread; only assist urgent compute and parallel
            // VS/FS stage-help tasks (Hits >= ParallelHelpHitsThreshold).
            if (TryDequeueHighestHitUrgent(out work, out _, onlyParallelHelp: true))
            {
                isParallelHelp = true;
                urgentStreak++;
                return true;
            }
            return false;
        }
        if (urgentStreak >= 3 && _normalDemandQueue.TryDequeue(out work))
        {
            urgentStreak = 0;
            return true;
        }
        if (TryDequeueHighestHitUrgent(out work, out UrgentDemandTicket urgentTicket, onlyParallelHelp: false))
        {
            isParallelHelp = urgentTicket != null && Volatile.Read(ref urgentTicket.Hits) >= ParallelHelpHitsThreshold;
            urgentStreak++;
            return true;
        }
        if (_normalDemandQueue.TryDequeue(out work))
        {
            urgentStreak = 0;
            return true;
        }
        return false;
    }

    private bool ExecuteDemandWork(Action work, bool isUrgentCompute, bool isParallelHelp)
    {
        bool elevateQos = isUrgentCompute || isParallelHelp;
        if (elevateQos)
        {
            // Avoid p47 -> p37 XPC priority inversion when RenderThread blocks on compute
            // or parallel VS/FS stage-help compilation.
            TrySetDarwinThreadQos(0x21); // QOS_CLASS_USER_INTERACTIVE
        }
        Interlocked.Increment(ref _busyDemandWorkers);
        try
        {
            work();
        }
        catch (Exception ex)
        {
            Logger.Warning?.Print(LogClass.Gpu, $"[MetalCompileDemand] Metal compile task error: {ex.Message}");
        }
        finally
        {
            Interlocked.Decrement(ref _busyDemandWorkers);
            if (elevateQos)
            {
                TrySetDarwinThreadQos(QosClassUserInitiated);
            }
            Volatile.Write(ref _lastForegroundCompileTicks, Stopwatch.GetTimestamp());
            Interlocked.Decrement(ref _activeDemandWork);
        }
        return true;
    }

    private void RunDemandLane(int workerIndex)
    {
        TrySetDarwinThreadQos(QosClassUserInitiated);
        try
        {
            int urgentStreak = 0;
            while (!_disposed && !_shutdownCts.IsCancellationRequested)
            {
                if (workerIndex >= 2)
                {
                    _extraDemandSignal.Wait(_shutdownCts.Token);
                    Interlocked.Exchange(ref _extraDemandWakePending, 0);
                    if (_disposed || _shutdownCts.IsCancellationRequested) break;
                    while (!_disposed &&
                           !_shutdownCts.IsCancellationRequested &&
                           CanUseExtraDemandWorker() &&
                           TryDequeueDemandWork(ref urgentStreak, syncCompileOnly: HasSyncCompile, out Action extraWork, out bool extraUrgentCompute, out bool extraParallelHelp))
                    {
                        if (!ExecuteDemandWork(extraWork, extraUrgentCompute, extraParallelHelp)) return;
                    }
                    continue;
                }

                _demandSignal.Wait(_shutdownCts.Token);
                if (_disposed || _shutdownCts.IsCancellationRequested) break;
                while (!_disposed && !_shutdownCts.IsCancellationRequested)
                {
                    int wakeSeq = Volatile.Read(ref _syncCompileWakeSeq);
                    bool syncOnly = HasSyncCompile;
                    if (TryDequeueDemandWork(ref urgentStreak, syncCompileOnly: syncOnly, out Action work, out bool isUrgentCompute, out bool isParallelHelp))
                    {
                        if (!ExecuteDemandWork(work, isUrgentCompute, isParallelHelp)) return;
                        break;
                    }
                    if (!syncOnly)
                    {
                        break;
                    }
                    lock (_syncCompileWaitLock)
                    {
                        if (!_disposed &&
                            !_shutdownCts.IsCancellationRequested &&
                            HasSyncCompile &&
                            Volatile.Read(ref _syncCompileWakeSeq) == wakeSeq)
                        {
                            Monitor.Wait(_syncCompileWaitLock, 10);
                        }
                    }
                }
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch (ObjectDisposedException)
        {
        }
    }

    private const ulong AotGenerousHeadroomBytes = 1536UL * 1024UL * 1024UL;
    private const ulong AotGenerousMaxDeviceAllocatedBytes = 1024UL * 1024UL * 1024UL;
    private const ulong AotComfortableHeadroomBytes = 1024UL * 1024UL * 1024UL;
    private const ulong AotComfortableMaxDeviceAllocatedBytes = 900UL * 1024UL * 1024UL;
    private const ulong AotMaxDeviceAllocatedBytes = 700UL * 1024UL * 1024UL;
    private const ulong AotSecondaryMaxDeviceAllocatedBytes = 800UL * 1024UL * 1024UL;
    private const ulong HighHeadroomMenuAvailableBytes = 2560UL * 1024UL * 1024UL;
    private const ulong HighHeadroomMenuMaxDeviceBytes = 850UL * 1024UL * 1024UL;
    private const int MaxPendingAotStageQueue = 4096;

    private static ulong GetAotMaxDeviceAllocatedBytes()
    {
        ulong availBytes = HostMemoryBudget.AvailableBytes;
        if (availBytes >= AotGenerousHeadroomBytes) return AotGenerousMaxDeviceAllocatedBytes;
        if (availBytes >= AotComfortableHeadroomBytes) return AotComfortableMaxDeviceAllocatedBytes;
        return AotMaxDeviceAllocatedBytes;
    }

    internal bool CanRunMenuStageAot()
    {
        if (_isActiveHeavyRendering?.Invoke() == true) return false;
        if (HostMemoryBudget.AvailableBytes < HighHeadroomMenuAvailableBytes) return false;
        ulong devBytes = _getDeviceAllocatedBytes != null ? _getDeviceAllocatedBytes() : 0UL;
        if (devBytes >= HighHeadroomMenuMaxDeviceBytes) return false;
        int avail = HostMemoryBudget.DeviceAvailablePercent;
        return avail < 0 || avail >= 14;
    }

    private bool IsAotAllowedByMemory(bool isStageOnly, bool secondaryWorker)
    {
        // Pause secondary worker and speculative stage-only AOT preload during 3D gameplay or
        // low-headroom titles (Seg 78 Hogwarts hung in Metal+0x29cc0 under dual-lane AOT at 7% avail).
        // Keep them active during boot AND light 2D menus when ample RAM headroom exists (e.g. SSBU
        // menus sit at 20-28% avail, <500 MiB device, >4 GiB free, 0 compute) so StageDiskCache-hit
        // shaders hydrate before combat instead of stalling RenderThread for 1.4-4.5 s on zone entry.
        bool gameplay = _isGameplayActive?.Invoke() == true;
        if ((isStageOnly || secondaryWorker) && gameplay && !CanRunMenuStageAot())
        {
            return false;
        }
        ulong devBytes = _getDeviceAllocatedBytes != null ? _getDeviceAllocatedBytes() : 0UL;
        if (devBytes >= GetAotMaxDeviceAllocatedBytes())
        {
            return false;
        }
        int avail = HostMemoryBudget.DeviceAvailablePercent;
        if (secondaryWorker)
        {
            if (devBytes >= AotSecondaryMaxDeviceAllocatedBytes)
            {
                return false;
            }
            if (HostMemoryBudget.AvailableBytes < HighHeadroomMenuAvailableBytes)
            {
                return false;
            }
            return avail < 0 || avail >= 14;
        }
        if (avail < 0) return true;
        // On 8 GiB iOS devices, heavy titles sit at 6-7% system availability while still keeping
        // 2.3-2.8 GiB of free process headroom. Allow zero-XPC archive AOT preload down to 5%
        // whenever process headroom >= 1 GiB; keep strict 8/9% gates if headroom drops below 1 GiB.
        bool ampleHeadroom = HostMemoryBudget.AvailableBytes >= AotComfortableHeadroomBytes;
        int minAvail = isStageOnly ? 9 : (ampleHeadroom ? 7 : 8);
        return avail >= minAvail;
    }

    public void EnqueueAotManifest(Func<bool> work, uint priorityOrder = uint.MaxValue)
    {
        if (_disposed || work == null) return;
        lock (_aotManifestLock)
        {
            if (_aotManifestQueue.Count >= 8192) return;
            _aotManifestQueue.Add((priorityOrder, unchecked(_aotManifestSeq++), work));
        }
        try
        {
            _aotSignal.Release();
        }
        catch (ObjectDisposedException)
        {
        }
    }

    private bool HasPendingAotManifest()
    {
        lock (_aotManifestLock)
        {
            return _aotManifestQueue.Count > 0;
        }
    }

    private bool TryDequeueAotManifest(out Func<bool> work)
    {
        lock (_aotManifestLock)
        {
            int count = _aotManifestQueue.Count;
            if (count == 0)
            {
                work = null;
                return false;
            }
            int bestIdx = 0;
            uint bestOrder = _aotManifestQueue[0].Order;
            uint bestSeq = _aotManifestQueue[0].Seq;
            for (int i = 1; i < count; i++)
            {
                var cur = _aotManifestQueue[i];
                if (cur.Order < bestOrder || (cur.Order == bestOrder && cur.Seq < bestSeq))
                {
                    bestOrder = cur.Order;
                    bestSeq = cur.Seq;
                    bestIdx = i;
                }
            }
            work = _aotManifestQueue[bestIdx].Work;
            _aotManifestQueue[bestIdx] = _aotManifestQueue[count - 1];
            _aotManifestQueue.RemoveAt(count - 1);
            return true;
        }
    }

    private int ClearAotManifestQueue()
    {
        lock (_aotManifestLock)
        {
            int n = _aotManifestQueue.Count;
            _aotManifestQueue.Clear();
            return n;
        }
    }

    public void EnqueueAot(Func<bool> work)
    {
        if (_disposed || work == null || _aotQueue.Count >= 24576) return;
        try
        {
            _aotQueue.Enqueue(work);
            _aotSignal.Release();
        }
        catch (ObjectDisposedException)
        {
        }
    }

    public void EnqueueAotStage(Func<bool> work)
    {
        if (_disposed || work == null || _aotStageQueue.Count >= MaxPendingAotStageQueue) return;
        if (!IsAotAllowedByMemory(isStageOnly: true, secondaryWorker: false)) return;
        try
        {
            _aotStageQueue.Enqueue(work);
            _aotSignal.Release();
        }
        catch (ObjectDisposedException)
        {
        }
    }

    public int DrainPendingBackgroundWork()
    {
        int drained = 0;
        while (_backgroundQueue.TryTake(out var item))
        {
            drained++;
            try { item.OnDropped?.Invoke(); } catch { }
        }
        return drained;
    }

    public int DrainPendingAotWork()
    {
        int drained = ClearAotManifestQueue();
        while (_aotQueue.TryDequeue(out _))
        {
            drained++;
        }
        while (_aotStageQueue.TryDequeue(out _))
        {
            drained++;
        }
        return drained;
    }

    private void RunAotLane(int workerIndex)
    {
        // Always run speculative AOT preload at UTILITY QoS so boot/title transitions never
        // starve <MainThread> or RenderThread (Seg 91 freeze #2: 1,218.6 ms CPU on AotPreload.0).
        TrySetDarwinThreadQos(QosClassUtility);
        try
        {
            int consecutiveSkips = 0;
            int consecutiveHits = 0;
            while (!_disposed && !_shutdownCts.IsCancellationRequested)
            {
                bool gameplayAtEntry = _isGameplayActive?.Invoke() == true;
                bool menuStageAllowedAtEntry = !gameplayAtEntry || CanRunMenuStageAot();
                if (workerIndex > 0)
                {
                    if (!menuStageAllowedAtEntry ||
                        !IsAotAllowedByMemory(isStageOnly: false, secondaryWorker: true) ||
                        (!HasPendingAotManifest() && _aotStageQueue.IsEmpty))
                    {
                        // Worker 1 assists only confirmed manifest and stage-only hits; never let
                        // two workers concurrently scan the large unarchived _aotQueue.
                        if (_shutdownCts.Token.WaitHandle.WaitOne(150)) return;
                        continue;
                    }
                }
                if (_isActiveHeavyRendering?.Invoke() == true)
                {
                    if (_shutdownCts.Token.WaitHandle.WaitOne(250)) return;
                    continue;
                }
                if (!menuStageAllowedAtEntry && !HasPendingAotManifest() && _aotQueue.IsEmpty)
                {
                    // Avoid spinning on semaphore tokens belonging to paused stage-only work.
                    if (_shutdownCts.Token.WaitHandle.WaitOne(500)) return;
                    continue;
                }
                _aotSignal.Wait(_shutdownCts.Token);
                if (_disposed || _shutdownCts.IsCancellationRequested) return;

                bool isStageOnly = false;
                Func<bool> work = null;
                if (!TryDequeueAotManifest(out work))
                {
                    bool gameplayNow = _isGameplayActive?.Invoke() == true;
                    bool heavyNow = _isActiveHeavyRendering?.Invoke() == true;
                    if (workerIndex == 0 && (!gameplayNow || !heavyNow) && _aotQueue.TryDequeue(out work))
                    {
                        // Non-manifest scan stays single-worker on Worker 0 during boot/menu/loading,
                        // never during heavy 3D rendering or concurrently with Worker 1.
                    }
                    else if ((!gameplayNow || CanRunMenuStageAot()) && _aotStageQueue.TryDequeue(out work))
                    {
                        isStageOnly = true;
                    }
                }
                if (work == null)
                {
                    if (HasPendingAotManifest() || !_aotQueue.IsEmpty || !_aotStageQueue.IsEmpty)
                    {
                        try { _aotSignal.Release(); } catch (ObjectDisposedException) { }
                        if (_shutdownCts.Token.WaitHandle.WaitOne(250)) return;
                    }
                    continue;
                }

                bool skipUnderPressure = false;
                while (!_disposed && !_shutdownCts.IsCancellationRequested)
                {
                    if (_isActiveHeavyRendering?.Invoke() == true)
                    {
                        if (_shutdownCts.Token.WaitHandle.WaitOne(250)) return;
                        continue;
                    }
                    bool gameplay = _isGameplayActive?.Invoke() == true;
                    bool inMenuFastLane = !gameplay || CanRunMenuStageAot();
                    if (gameplay && isStageOnly && !CanRunMenuStageAot())
                    {
                        skipUnderPressure = true;
                        break;
                    }
                    long quietMs = inMenuFastLane ? 50L : 250L;
                    bool memAllowed = IsAotAllowedByMemory(isStageOnly, secondaryWorker: false);
                    if (isStageOnly && !memAllowed)
                    {
                        // Drop speculative stage-only hydration immediately under low memory so
                        // heavy 3D titles never bloat or stall _aotQueue.
                        skipUnderPressure = true;
                        break;
                    }
                    if (HasHighPriorityCompile || !IsQuietSinceForeground(quietMs))
                    {
                        if (_shutdownCts.Token.WaitHandle.WaitOne(inMenuFastLane ? 15 : 50)) return;
                        continue;
                    }
                    if (memAllowed) break;
                    if (_shutdownCts.Token.WaitHandle.WaitOne(250)) return;
                }
                if (_disposed || _shutdownCts.IsCancellationRequested) return;
                if (skipUnderPressure) continue;

                bool didCompile = false;
                try
                {
                    didCompile = work();
                }
                catch (Exception ex)
                {
                    Logger.Warning?.Print(LogClass.Gpu, $"[MetalAotPreload] Metal compile task error: {ex.Message}");
                }
                if (didCompile)
                {
                    consecutiveSkips = 0;
                    bool inMenuFastLane = _isGameplayActive?.Invoke() != true || CanRunMenuStageAot();
                    if (inMenuFastLane)
                    {
                        if ((++consecutiveHits & 1) == 0)
                        {
                            if (_shutdownCts.Token.WaitHandle.WaitOne(1)) return;
                        }
                    }
                    else
                    {
                        consecutiveHits = 0;
                        int paceMs = 6;
                        if (_shutdownCts.Token.WaitHandle.WaitOne(paceMs)) return;
                    }
                }
                else if ((++consecutiveSkips & 31) == 0)
                {
                    // Zero-XPC misses scan thousands of unarchived programs; yield briefly
                    // every 32 misses so boot/loading screens never stall on CPU or page faults.
                    if (_shutdownCts.Token.WaitHandle.WaitOne(1)) return;
                }
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch (ObjectDisposedException)
        {
        }
    }

    private void RunLane(BlockingCollection<(Action Work, Action OnDropped)> queue, string laneName)
    {
        TrySetDarwinThreadQos(QosClassUtility);
        try
        {
            foreach (var item in queue.GetConsumingEnumerable(_shutdownCts.Token))
            {
                while (!_disposed && !_shutdownCts.IsCancellationRequested)
                {
                    if (HasHighPriorityCompile || !IsQuietSinceForeground(500))
                    {
                        if (_shutdownCts.Token.WaitHandle.WaitOne(50))
                        {
                            try { item.OnDropped?.Invoke(); } catch { }
                            return;
                        }
                        continue;
                    }
                    // Allow disk-cached compute shader precompilation when device available RAM >= 6%
                    // (Hogwarts 3D gameplay sits at 7-11% available RAM on 8 GiB iOS; >= 12% starved
                    // cached compute shaders until DispatchCompute stalled synchronously for 300-950 ms).
                    int avail = HostMemoryBudget.DeviceAvailablePercent;
                    if (avail < 0 || avail >= 6) break;
                    if (_shutdownCts.Token.WaitHandle.WaitOne(250))
                    {
                        try { item.OnDropped?.Invoke(); } catch { }
                        return;
                    }
                }
                if (_disposed || _shutdownCts.IsCancellationRequested)
                {
                    try { item.OnDropped?.Invoke(); } catch { }
                    return;
                }
                try
                {
                    item.Work();
                }
                catch (Exception ex)
                {
                    Logger.Warning?.Print(LogClass.Gpu, $"[{laneName}] Metal compile task error: {ex.Message}");
                }
                if (_isGameplayActive?.Invoke() == true && _shutdownCts.Token.WaitHandle.WaitOne(25)) return;
            }
        }
        catch (OperationCanceledException)
        {
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _shutdownCts.Cancel();
        WakeSyncCompileWaiters();
        _backgroundQueue.CompleteAdding();
        while (_urgentComputeQueue.TryDequeue(out _)) { }
        lock (_urgentDemandLock)
        {
            _urgentDemandList.Clear();
        }
        while (_normalDemandQueue.TryDequeue(out _)) { }
        ClearAotManifestQueue();
        while (_aotQueue.TryDequeue(out _)) { }
        while (_aotStageQueue.TryDequeue(out _)) { }
        while (_backgroundQueue.TryTake(out var bgItem))
        {
            try { bgItem.OnDropped?.Invoke(); } catch { }
        }
        bool allJoined = true;
        for (int i = 0; i < _demandThreads.Length; i++) allJoined &= _demandThreads[i].Join(millisecondsTimeout: 3000);
        for (int i = 0; i < _backgroundThreads.Length; i++) allJoined &= _backgroundThreads[i].Join(millisecondsTimeout: 3000);
        for (int i = 0; i < _aotThreads.Length; i++) allJoined &= _aotThreads[i].Join(millisecondsTimeout: 3000);
        if (allJoined)
        {
            _demandSignal.Dispose();
            _extraDemandSignal.Dispose();
            _backgroundQueue.Dispose();
            _aotSignal.Dispose();
        }
        _shutdownCts.Dispose();
    }
}

internal struct StageBytesLease : IDisposable
{
    private MemoryOwner<byte> _owner;
    private byte[] _sohBuf;
    private ArrayPool<byte> _sohPool;
    private byte[] _borrowed;
    private int _length;

    public int Length => _length;

    public ReadOnlySpan<byte> Span => _owner != null
        ? _owner.Span.Slice(0, _length)
        : (_sohBuf ?? _borrowed ?? Array.Empty<byte>()).AsSpan(0, _length);

    public ReadOnlyMemory<byte> Memory => _owner != null
        ? _owner.Memory.Slice(0, _length)
        : new ReadOnlyMemory<byte>(_sohBuf ?? _borrowed ?? Array.Empty<byte>(), 0, _length);

    public static StageBytesLease FromBorrowed(byte[] buf, int length) =>
        new() { _borrowed = buf, _length = length };

    public static StageBytesLease FromSohPool(byte[] buf, int length, ArrayPool<byte> pool) =>
        new() { _sohBuf = buf, _length = length, _sohPool = pool };

    public static StageBytesLease FromOwner(MemoryOwner<byte> owner, int length) =>
        new() { _owner = owner, _length = length };

    public void Dispose()
    {
        MemoryOwner<byte> owner = _owner;
        _owner = null;
        owner?.Dispose();

        byte[] soh = _sohBuf;
        ArrayPool<byte> pool = _sohPool;
        _sohBuf = null;
        _sohPool = null;
        if (soh != null && pool != null)
        {
            pool.Return(soh);
        }

        _borrowed = null;
        _length = 0;
    }
}

internal sealed class MetalDeferredStagePool : IDisposable
{
    // RewindBox: keep <= 64 KiB scratch in a bounded private SOH pool and route > 64 KiB
    // stage buffers through MemoryOwner<byte> (NativeMemory-backed at >= 85,000 B) so shader
    // decompression/loading never feeds LOH buckets in ArrayPool<byte>.Shared.
    private const int SohScratchMaxBytes = 65536;
    private static ArrayPool<byte> s_sohScratchPool;

    private static ArrayPool<byte> GetSohScratchPool()
    {
        var pool = Volatile.Read(ref s_sohScratchPool);
        if (pool != null) return pool;
        var created = ArrayPool<byte>.Create(SohScratchMaxBytes, 16);
        return Interlocked.CompareExchange(ref s_sohScratchPool, created, null) ?? created;
    }

    internal static void ClearStaticPools() => Volatile.Write(ref s_sohScratchPool, null);

    private static void RentScratch(int length, out MemoryOwner<byte> owner, out byte[] sohBuf, out ArrayPool<byte> sohPool, out Span<byte> span)
    {
        if (length <= SohScratchMaxBytes)
        {
            owner = null;
            sohPool = GetSohScratchPool();
            sohBuf = sohPool.Rent(length);
            span = sohBuf.AsSpan(0, length);
        }
        else
        {
            owner = MemoryOwner<byte>.Rent(length);
            sohPool = null;
            sohBuf = null;
            span = owner.Span.Slice(0, length);
        }
    }

    private static void ReturnScratch(MemoryOwner<byte> owner, byte[] sohBuf, ArrayPool<byte> sohPool)
    {
        owner?.Dispose();
        if (sohBuf != null && sohPool != null)
        {
            sohPool.Return(sohBuf);
        }
    }

    private static unsafe bool DecompressInto(ReadOnlySpan<byte> compressed, Span<byte> output, out int readTotal)
    {
        readTotal = 0;
        if (compressed.IsEmpty || output.IsEmpty) return false;
        fixed (byte* srcPtr = compressed)
        {
            using var ums = new UnmanagedMemoryStream(srcPtr, compressed.Length, compressed.Length, FileAccess.Read);
            using var ds = new DeflateStream(ums, CompressionMode.Decompress);
            while (readTotal < output.Length)
            {
                int n = ds.Read(output.Slice(readTotal));
                if (n <= 0) break;
                readTotal += n;
            }
        }
        return readTotal == output.Length;
    }
    internal readonly record struct StageBlobKey(ulong HashHi, ulong HashLo, int RawLength);

    internal sealed class StageBlobEntry
    {
        public readonly byte[] Payload;
        public readonly long FileOffset;
        public readonly int StoredLength;
        public readonly int RawLength;
        public readonly bool Compressed;
        public readonly bool DeclaresPointSize;
        public int RefCount;

        // Lock-free per-stage StageDiskCache probe memoization (bits 0..3 = vertex variants, bit 4 = fragment).
        // Positive hits remain valid for the session; negative misses are keyed by MetalShaderCache.StageCompiledGen.
        private int _probePositiveMask;
        private int _probeNegativeMask;
        private int _probeNegativeGen = -1;
        private uint _probeVb0;
        private uint _probeVb1;
        private uint _probeVb2;
        private uint _probeVb3;

        public StageBlobEntry(byte[] payload, long fileOffset, int storedLength, int rawLength, bool compressed, bool declaresPointSize)
        {
            Payload = payload;
            FileOffset = fileOffset;
            StoredLength = storedLength;
            RawLength = rawLength;
            Compressed = compressed;
            DeclaresPointSize = declaresPointSize;
            RefCount = 1;
        }

        public bool TryGetCachedVertexProbe(int vIdx, int currentGen, out bool hit, out uint firstVbSlot)
        {
            int bit = 1 << (vIdx & 3);
            if ((Volatile.Read(ref _probePositiveMask) & bit) != 0)
            {
                hit = true;
                firstVbSlot = (vIdx & 3) switch
                {
                    0 => Volatile.Read(ref _probeVb0),
                    1 => Volatile.Read(ref _probeVb1),
                    2 => Volatile.Read(ref _probeVb2),
                    _ => Volatile.Read(ref _probeVb3),
                };
                return true;
            }
            if (Volatile.Read(ref _probeNegativeGen) == currentGen &&
                (Volatile.Read(ref _probeNegativeMask) & bit) != 0)
            {
                hit = false;
                firstVbSlot = 0u;
                return true;
            }
            hit = false;
            firstVbSlot = 0u;
            return false;
        }

        public void RecordVertexProbe(int vIdx, int probeGen, bool hit, uint firstVbSlot)
        {
            int bit = 1 << (vIdx & 3);
            if (hit)
            {
                switch (vIdx & 3)
                {
                    case 0: Volatile.Write(ref _probeVb0, firstVbSlot); break;
                    case 1: Volatile.Write(ref _probeVb1, firstVbSlot); break;
                    case 2: Volatile.Write(ref _probeVb2, firstVbSlot); break;
                    default: Volatile.Write(ref _probeVb3, firstVbSlot); break;
                }
                Interlocked.Or(ref _probePositiveMask, bit);
                return;
            }
            int prevGen = Volatile.Read(ref _probeNegativeGen);
            if (prevGen != probeGen)
            {
                Volatile.Write(ref _probeNegativeMask, bit);
                Volatile.Write(ref _probeNegativeGen, probeGen);
            }
            else
            {
                Interlocked.Or(ref _probeNegativeMask, bit);
            }
        }

        public bool TryGetCachedFragmentProbe(int currentGen, out bool hit)
        {
            const int bit = 1 << 4;
            if ((Volatile.Read(ref _probePositiveMask) & bit) != 0)
            {
                hit = true;
                return true;
            }
            if (Volatile.Read(ref _probeNegativeGen) == currentGen &&
                (Volatile.Read(ref _probeNegativeMask) & bit) != 0)
            {
                hit = false;
                return true;
            }
            hit = false;
            return false;
        }

        public void RecordFragmentProbe(int probeGen, bool hit)
        {
            const int bit = 1 << 4;
            if (hit)
            {
                Interlocked.Or(ref _probePositiveMask, bit);
                return;
            }
            int prevGen = Volatile.Read(ref _probeNegativeGen);
            if (prevGen != probeGen)
            {
                Volatile.Write(ref _probeNegativeMask, bit);
                Volatile.Write(ref _probeNegativeGen, probeGen);
            }
            else
            {
                Interlocked.Or(ref _probeNegativeMask, bit);
            }
        }
    }

    private readonly object _lock = new();
    private readonly Dictionary<StageBlobKey, StageBlobEntry> _entries = new();
    private readonly Dictionary<StageBlobKey, (long Offset, int StoredLength, bool Compressed, bool DeclaresPointSize)> _diskIndex = new();
    private SafeFileHandle _spillHandle;
    private string _spillPath;
    private string _diskIndexPath;
    private long _spillOffset;
    private bool _indexDirty;

    private const ulong DiskIndexMagic = 0x5354474958313031UL; // "STGIX101"
    private const uint DiskIndexVersion = 2u;
    private const long MaxSpillFileBytes = 1024L * 1024L * 1024L;
    private const int MaxDiskIndexEntries = 65536;
    private const int DiskIndexRecordBytes = 36; // hi(8)+lo(8)+rawLen(4)+storedLen(4)+flags(1)+pad(3)+offset(8)

    private static bool ReadExact(Stream stream, Span<byte> buffer)
    {
        int read = 0;
        while (read < buffer.Length)
        {
            int n = stream.Read(buffer.Slice(read));
            if (n <= 0) return false;
            read += n;
        }
        return true;
    }

    public bool IsDiskBacked
    {
        get
        {
            SafeFileHandle h = Volatile.Read(ref _spillHandle);
            return h != null && !h.IsInvalid && !h.IsClosed;
        }
    }

    public void InitializeDiskBacking(string cacheDir)
    {
        if (string.IsNullOrWhiteSpace(cacheDir)) return;
        lock (_lock)
        {
            if (IsDiskBacked) return;
            try
            {
                Directory.CreateDirectory(cacheDir);
                // Best-effort cleanup of legacy uncompressed v1 spill files.
                try { string oldBin = Path.Combine(cacheDir, "stages_v1.bin"); if (File.Exists(oldBin)) File.Delete(oldBin); } catch { }
                try { string oldIdx = Path.Combine(cacheDir, "stages_v1.idx"); if (File.Exists(oldIdx)) File.Delete(oldIdx); } catch { }

                string path = Path.Combine(cacheDir, "stages_v2.bin");
                string idxPath = Path.Combine(cacheDir, "stages_v2.idx");
                SafeFileHandle handle = File.OpenHandle(
                    path,
                    FileMode.OpenOrCreate,
                    FileAccess.ReadWrite,
                    FileShare.ReadWrite,
                    FileOptions.RandomAccess);

                long fileLen = 0L;
                try { fileLen = RandomAccess.GetLength(handle); } catch { fileLen = 0L; }

                bool indexLoaded = false;
                _diskIndex.Clear();
                if (fileLen > 0 && fileLen <= MaxSpillFileBytes && File.Exists(idxPath))
                {
                    try
                    {
                        using var idxFs = new FileStream(idxPath, FileMode.Open, FileAccess.Read, FileShare.Read, 16384);
                        Span<byte> hdr = stackalloc byte[24];
                        if (idxFs.Length >= 24 && ReadExact(idxFs, hdr))
                        {
                            ulong magic = BinaryPrimitives.ReadUInt64LittleEndian(hdr.Slice(0, 8));
                            uint ver = BinaryPrimitives.ReadUInt32LittleEndian(hdr.Slice(8, 4));
                            uint count = BinaryPrimitives.ReadUInt32LittleEndian(hdr.Slice(12, 4));
                            long recordedLen = BinaryPrimitives.ReadInt64LittleEndian(hdr.Slice(16, 8));
                            long maxCount = (idxFs.Length - 24L) / DiskIndexRecordBytes;
                            if (magic == DiskIndexMagic &&
                                ver == DiskIndexVersion &&
                                recordedLen > 0 &&
                                recordedLen <= fileLen &&
                                count <= (uint)Math.Min(maxCount, MaxDiskIndexEntries))
                            {
                                _diskIndex.EnsureCapacity((int)count);
                                Span<byte> rec = stackalloc byte[DiskIndexRecordBytes];
                                bool ok = true;
                                for (int i = 0; i < (int)count; i++)
                                {
                                    if (!ReadExact(idxFs, rec))
                                    {
                                        ok = false;
                                        break;
                                    }
                                    ulong hi = BinaryPrimitives.ReadUInt64LittleEndian(rec.Slice(0, 8));
                                    ulong lo = BinaryPrimitives.ReadUInt64LittleEndian(rec.Slice(8, 8));
                                    int rawLen = BinaryPrimitives.ReadInt32LittleEndian(rec.Slice(16, 4));
                                    int storedLen = BinaryPrimitives.ReadInt32LittleEndian(rec.Slice(20, 4));
                                    byte flags = rec[24];
                                    long fOff = BinaryPrimitives.ReadInt64LittleEndian(rec.Slice(28, 8));
                                    if (rawLen <= 0 || storedLen <= 0 || fOff < 0 || fOff > recordedLen || storedLen > (recordedLen - fOff))
                                    {
                                        ok = false;
                                        break;
                                    }
                                    _diskIndex[new StageBlobKey(hi, lo, rawLen)] = (fOff, storedLen, (flags & 2) != 0, (flags & 1) != 0);
                                }
                                if (ok)
                                {
                                    fileLen = recordedLen;
                                    indexLoaded = true;
                                }
                            }
                        }
                    }
                    catch
                    {
                        indexLoaded = false;
                    }
                }

                if (!indexLoaded)
                {
                    _diskIndex.Clear();
                    fileLen = 0L;
                    try { RandomAccess.SetLength(handle, 0L); } catch { }
                    try { if (File.Exists(idxPath)) File.Delete(idxPath); } catch { }
                }

                _spillPath = path;
                _diskIndexPath = idxPath;
                _spillOffset = fileLen;
                _indexDirty = false;
                Volatile.Write(ref _spillHandle, handle);
            }
            catch (Exception ex)
            {
                Logger.Warning?.Print(LogClass.Gpu, $"Metal deferred stage SSD spill init skipped: {ex.Message}");
                _spillHandle?.Dispose();
                _spillHandle = null;
                _spillPath = null;
                _diskIndexPath = null;
            }
        }
    }

    public void SaveDiskIndex()
    {
        byte[] buf = null;
        ArrayPool<byte> pool = null;
        string idxPath = null;
        bool wrote = false;
        try
        {
            const int ChunkBytes = 16384;
            pool = GetSohScratchPool();
            buf = pool.Rent(ChunkBytes);
            lock (_lock)
            {
                if (!_indexDirty || !IsDiskBacked || string.IsNullOrWhiteSpace(_diskIndexPath) || _diskIndex.Count == 0)
                {
                    return;
                }
                idxPath = _diskIndexPath;
                string tmpPath = idxPath + ".tmp";
                try
                {
                    using (var fs = new FileStream(tmpPath, FileMode.Create, FileAccess.Write, FileShare.None, ChunkBytes))
                    {
                        Span<byte> hdr = buf.AsSpan(0, 24);
                        BinaryPrimitives.WriteUInt64LittleEndian(hdr.Slice(0, 8), DiskIndexMagic);
                        BinaryPrimitives.WriteUInt32LittleEndian(hdr.Slice(8, 4), DiskIndexVersion);
                        BinaryPrimitives.WriteUInt32LittleEndian(hdr.Slice(12, 4), (uint)_diskIndex.Count);
                        BinaryPrimitives.WriteInt64LittleEndian(hdr.Slice(16, 8), _spillOffset);
                        int bufPos = 24;
                        foreach (var kv in _diskIndex)
                        {
                            if (bufPos + DiskIndexRecordBytes > ChunkBytes)
                            {
                                fs.Write(buf, 0, bufPos);
                                bufPos = 0;
                            }
                            Span<byte> rec = buf.AsSpan(bufPos, DiskIndexRecordBytes);
                            BinaryPrimitives.WriteUInt64LittleEndian(rec.Slice(0, 8), kv.Key.HashHi);
                            BinaryPrimitives.WriteUInt64LittleEndian(rec.Slice(8, 8), kv.Key.HashLo);
                            BinaryPrimitives.WriteInt32LittleEndian(rec.Slice(16, 4), kv.Key.RawLength);
                            BinaryPrimitives.WriteInt32LittleEndian(rec.Slice(20, 4), kv.Value.StoredLength);
                            byte flags = 0;
                            if (kv.Value.DeclaresPointSize) flags |= 1;
                            if (kv.Value.Compressed) flags |= 2;
                            rec[24] = flags;
                            rec[25] = 0;
                            rec[26] = 0;
                            rec[27] = 0;
                            BinaryPrimitives.WriteInt64LittleEndian(rec.Slice(28, 8), kv.Value.Offset);
                            bufPos += DiskIndexRecordBytes;
                        }
                        if (bufPos > 0)
                        {
                            fs.Write(buf, 0, bufPos);
                        }
                    }
                    File.Move(tmpPath, idxPath, overwrite: true);
                    _indexDirty = false;
                    wrote = true;
                }
                catch
                {
                    if (!wrote) _indexDirty = true;
                }
            }
        }
        finally
        {
            if (buf != null && pool != null) pool.Return(buf);
        }
    }

    public static bool HasValidSpirvHeader(ReadOnlySpan<byte> bytes)
    {
        return !bytes.IsEmpty &&
               bytes.Length >= 20 &&
               (bytes.Length & 3) == 0 &&
               BinaryPrimitives.ReadUInt32LittleEndian(bytes) == 0x07230203u;
    }

    public static bool SpirvDeclaresPointSize(ReadOnlySpan<byte> bytes)
    {
        if (!HasValidSpirvHeader(bytes)) return false;
        ReadOnlySpan<uint> words = MemoryMarshal.Cast<byte, uint>(bytes);
        int i = 5;
        while (i < words.Length)
        {
            uint inst = words[i];
            int wordCount = (int)(inst >> 16);
            uint opcode = inst & 0xFFFFu;
            if (wordCount <= 0 || i + wordCount > words.Length) break;
            if (opcode == 54u) break; // OpFunction: all decorations precede functions.
            if (opcode == 71u && wordCount >= 4 && words[i + 2] == 11u && words[i + 3] == 1u)
            {
                return true; // OpDecorate <id> BuiltIn PointSize
            }
            if (opcode == 72u && wordCount >= 5 && words[i + 3] == 11u && words[i + 4] == 1u)
            {
                return true; // OpMemberDecorate <type> <member> BuiltIn PointSize
            }
            i += wordCount;
        }
        return false;
    }

    public static bool SpirvFragmentMayDiscard(ReadOnlySpan<byte> bytes)
    {
        if (!HasValidSpirvHeader(bytes)) return true; // Fail closed on malformed/missing SPIR-V.
        ReadOnlySpan<uint> words = MemoryMarshal.Cast<byte, uint>(bytes);
        int i = 5;
        while (i < words.Length)
        {
            uint inst = words[i];
            int wordCount = (int)(inst >> 16);
            uint opcode = inst & 0xFFFFu;
            if (wordCount <= 0 || i + wordCount > words.Length) return true;
            // OpKill (252), OpTerminateInvocation (4416), OpDemoteToHelperInvocation (5380)
            if (opcode == 252u || opcode == 4416u || opcode == 5380u)
            {
                return true;
            }
            i += wordCount;
        }
        return false;
    }

    public StageBlobEntry Acquire(ReadOnlySpan<byte> rawSpirv, bool isVertex, out StageBlobKey key)
    {
        ComputeStageHash(rawSpirv, out ulong hi, out ulong lo);
        key = new StageBlobKey(hi, lo, rawSpirv.Length);

        lock (_lock)
        {
            if (_entries.TryGetValue(key, out StageBlobEntry existing))
            {
                existing.RefCount++;
                return existing;
            }
            if (IsDiskBacked && _diskIndex.TryGetValue(key, out var diskLoc))
            {
                var reusedEntry = new StageBlobEntry(
                    payload: null,
                    fileOffset: diskLoc.Offset,
                    storedLength: diskLoc.StoredLength,
                    rawLength: rawSpirv.Length,
                    compressed: diskLoc.Compressed,
                    declaresPointSize: isVertex && diskLoc.DeclaresPointSize);
                _entries.Add(key, reusedEntry);
                return reusedEntry;
            }
        }

        bool declaresPointSize = isVertex && SpirvDeclaresPointSize(rawSpirv);
        using var compMs = (!IsDiskBacked && rawSpirv.Length >= 512) ? MemoryStreamManager.Shared.GetStream() : null;
        bool useComp = false;
        if (compMs != null)
        {
            using (var ds = new DeflateStream(compMs, CompressionLevel.Fastest, leaveOpen: true))
            {
                ds.Write(rawSpirv);
            }
            useComp = compMs.Length > 0 && compMs.Length < rawSpirv.Length && compMs.Length <= int.MaxValue;
        }
        int storedLen = useComp ? (int)compMs.Length : rawSpirv.Length;

        if (IsDiskBacked)
        {
            MemoryOwner<byte> compOwner = null;
            byte[] compSoh = null;
            ArrayPool<byte> compPool = null;
            try
            {
                bool compCopied = false;
                if (useComp)
                {
                    RentScratch(storedLen, out compOwner, out compSoh, out compPool, out Span<byte> compBuf);
                    compMs.Position = 0;
                    int copied = 0;
                    while (copied < storedLen)
                    {
                        int n = compMs.Read(compBuf.Slice(copied, storedLen - copied));
                        if (n <= 0) break;
                        copied += n;
                    }
                    compCopied = (copied == storedLen);
                    if (!compCopied)
                    {
                        useComp = false;
                        storedLen = rawSpirv.Length;
                    }
                }

                lock (_lock)
                {
                    if (_entries.TryGetValue(key, out StageBlobEntry racedDisk))
                    {
                        racedDisk.RefCount++;
                        return racedDisk;
                    }
                    if (_diskIndex.TryGetValue(key, out var racedLoc))
                    {
                        var reusedEntry = new StageBlobEntry(
                            payload: null,
                            fileOffset: racedLoc.Offset,
                            storedLength: racedLoc.StoredLength,
                            rawLength: rawSpirv.Length,
                            compressed: racedLoc.Compressed,
                            declaresPointSize: isVertex && racedLoc.DeclaresPointSize);
                        _entries.Add(key, reusedEntry);
                        return reusedEntry;
                    }

                    SafeFileHandle spill = Volatile.Read(ref _spillHandle);
                    if (spill != null && !spill.IsInvalid && !spill.IsClosed &&
                        _spillOffset + storedLen <= MaxSpillFileBytes &&
                        _diskIndex.Count < MaxDiskIndexEntries)
                    {
                        try
                        {
                            long writeOffset = _spillOffset;
                            ReadOnlySpan<byte> toWrite = compCopied
                                ? (compOwner != null ? compOwner.Span.Slice(0, storedLen) : compSoh.AsSpan(0, storedLen))
                                : rawSpirv;
                            RandomAccess.Write(spill, toWrite, writeOffset);
                            _spillOffset = writeOffset + storedLen;
                            _diskIndex[key] = (writeOffset, storedLen, compCopied, declaresPointSize);
                            _indexDirty = true;
                            var diskEntry = new StageBlobEntry(
                                payload: null,
                                fileOffset: writeOffset,
                                storedLength: storedLen,
                                rawLength: rawSpirv.Length,
                                compressed: compCopied,
                                declaresPointSize: declaresPointSize);
                            _entries.Add(key, diskEntry);
                            return diskEntry;
                        }
                        catch
                        {
                        }
                    }
                }
            }
            finally
            {
                ReturnScratch(compOwner, compSoh, compPool);
            }
        }

        byte[] payload = useComp ? compMs.ToArray() : rawSpirv.ToArray();

        lock (_lock)
        {
            if (_entries.TryGetValue(key, out StageBlobEntry raced))
            {
                raced.RefCount++;
                return raced;
            }

            var created = new StageBlobEntry(payload, 0L, payload.Length, rawSpirv.Length, useComp, declaresPointSize);
            _entries.Add(key, created);
            return created;
        }
    }

    public static bool TryRentDecompressed(StageBlobEntry entry, out StageBytesLease lease)
    {
        lease = default;
        if (entry == null || entry.Payload == null || entry.RawLength <= 0) return false;
        if (!entry.Compressed)
        {
            if (entry.Payload.Length < 20) return false;
            lease = StageBytesLease.FromBorrowed(entry.Payload, entry.Payload.Length);
            return true;
        }

        RentScratch(entry.RawLength, out MemoryOwner<byte> owner, out byte[] sohBuf, out ArrayPool<byte> sohPool, out Span<byte> outSpan);
        try
        {
            if (DecompressInto(entry.Payload, outSpan, out int readTotal) && readTotal >= 20)
            {
                lease = owner != null
                    ? StageBytesLease.FromOwner(owner, readTotal)
                    : StageBytesLease.FromSohPool(sohBuf, readTotal, sohPool);
                return true;
            }
        }
        catch
        {
        }
        ReturnScratch(owner, sohBuf, sohPool);
        return false;
    }

    public bool TryRentStageBytes(StageBlobEntry entry, out StageBytesLease lease)
    {
        lease = default;
        if (entry == null) return false;
        if (entry.Payload != null) return TryRentDecompressed(entry, out lease);

        SafeFileHandle handle = Volatile.Read(ref _spillHandle);
        if (handle == null || handle.IsInvalid || handle.IsClosed || entry.StoredLength <= 0 || entry.RawLength <= 0)
        {
            return false;
        }

        RentScratch(entry.StoredLength, out MemoryOwner<byte> rawOwner, out byte[] rawSoh, out ArrayPool<byte> rawPool, out Span<byte> rawSpan);
        bool keepRaw = false;
        try
        {
            int read = 0;
            while (read < entry.StoredLength)
            {
                int n = RandomAccess.Read(handle, rawSpan.Slice(read, entry.StoredLength - read), entry.FileOffset + read);
                if (n <= 0) break;
                read += n;
            }
            if (read != entry.StoredLength) return false;

            if (!entry.Compressed)
            {
                if (read < 20) return false;
                keepRaw = true;
                lease = rawOwner != null
                    ? StageBytesLease.FromOwner(rawOwner, read)
                    : StageBytesLease.FromSohPool(rawSoh, read, rawPool);
                return true;
            }

            RentScratch(entry.RawLength, out MemoryOwner<byte> outOwner, out byte[] outSoh, out ArrayPool<byte> outPool, out Span<byte> outSpan);
            bool keepOut = false;
            try
            {
                if (DecompressInto(rawSpan.Slice(0, entry.StoredLength), outSpan, out int readTotal) && readTotal >= 20)
                {
                    keepOut = true;
                    lease = outOwner != null
                        ? StageBytesLease.FromOwner(outOwner, readTotal)
                        : StageBytesLease.FromSohPool(outSoh, readTotal, outPool);
                    return true;
                }
                return false;
            }
            finally
            {
                if (!keepOut) ReturnScratch(outOwner, outSoh, outPool);
            }
        }
        catch (ObjectDisposedException)
        {
            return false;
        }
        catch (IOException)
        {
            return false;
        }
        finally
        {
            if (!keepRaw) ReturnScratch(rawOwner, rawSoh, rawPool);
        }
    }

    public static byte[] Decompress(StageBlobEntry entry)
    {
        if (entry == null || entry.Payload == null) return Array.Empty<byte>();
        if (!entry.Compressed) return entry.Payload;

        byte[] output = GC.AllocateUninitializedArray<byte>(entry.RawLength);
        return DecompressInto(entry.Payload, output, out _) ? output : Array.Empty<byte>();
    }

    public byte[] ReadAndDecompress(StageBlobEntry entry)
    {
        if (entry == null) return Array.Empty<byte>();
        if (entry.Payload != null) return Decompress(entry);

        SafeFileHandle handle = Volatile.Read(ref _spillHandle);
        if (handle == null || handle.IsInvalid || handle.IsClosed || entry.StoredLength <= 0 || entry.RawLength <= 0)
        {
            return Array.Empty<byte>();
        }

        RentScratch(entry.StoredLength, out MemoryOwner<byte> rawOwner, out byte[] rawSoh, out ArrayPool<byte> rawPool, out Span<byte> rawSpan);
        try
        {
            int read = 0;
            while (read < entry.StoredLength)
            {
                int n = RandomAccess.Read(handle, rawSpan.Slice(read, entry.StoredLength - read), entry.FileOffset + read);
                if (n <= 0) break;
                read += n;
            }
            if (read != entry.StoredLength) return Array.Empty<byte>();

            if (!entry.Compressed)
            {
                byte[] exact = GC.AllocateUninitializedArray<byte>(entry.StoredLength);
                rawSpan.Slice(0, entry.StoredLength).CopyTo(exact);
                return exact;
            }

            byte[] output = GC.AllocateUninitializedArray<byte>(entry.RawLength);
            return DecompressInto(rawSpan.Slice(0, entry.StoredLength), output, out _) ? output : Array.Empty<byte>();
        }
        catch (ObjectDisposedException)
        {
            return Array.Empty<byte>();
        }
        catch (IOException)
        {
            return Array.Empty<byte>();
        }
        finally
        {
            ReturnScratch(rawOwner, rawSoh, rawPool);
        }
    }

    public void Release(in StageBlobKey key)
    {
        lock (_lock)
        {
            if (_entries.TryGetValue(key, out StageBlobEntry entry))
            {
                if (--entry.RefCount <= 0)
                {
                    _entries.Remove(key);
                }
            }
        }
    }

    public void Clear()
    {
        SaveDiskIndex();
        SafeFileHandle oldHandle;
        lock (_lock)
        {
            _entries.Clear();
            _diskIndex.Clear();
            oldHandle = Interlocked.Exchange(ref _spillHandle, null);
            _spillPath = null;
            _diskIndexPath = null;
            _spillOffset = 0;
            _indexDirty = false;
        }
        try { oldHandle?.Dispose(); } catch { }
    }

    public void Dispose() => Clear();

    internal static void ComputeStageHash(ReadOnlySpan<byte> data, out ulong hi, out ulong lo)
    {
        ulong fnv = 14695981039346656037ul;
        ulong alt = 0x9e3779b97f4a7c15ul ^ (ulong)data.Length;
        ReadOnlySpan<ulong> words = MemoryMarshal.Cast<byte, ulong>(data);
        for (int i = 0; i < words.Length; i++)
        {
            ulong w = words[i];
            fnv = (fnv ^ w) * 1099511628211ul;
            alt ^= w + 0x9e3779b97f4a7c15ul + (alt << 6) + (alt >> 2);
        }
        int remStart = words.Length * 8;
        for (int i = remStart; i < data.Length; i++)
        {
            byte b = data[i];
            fnv = (fnv ^ b) * 1099511628211ul;
            alt ^= (ulong)b + 0x9e3779b97f4a7c15ul + (alt << 6) + (alt >> 2);
        }
        alt ^= alt >> 30;
        alt *= 0xbf58476d1ce4e5b9ul;
        alt ^= alt >> 27;
        alt *= 0x94d049bb133111ebul;
        alt ^= alt >> 31;
        hi = fnv;
        lo = alt;
    }
}

internal sealed class MetalShaderCache : IDisposable
{
    private static readonly byte[] MainEntryUtf8 = "main\0"u8.ToArray();

    internal readonly record struct ProgramStagePairKey(
        ulong VsHi,
        ulong VsLo,
        int VsLen,
        ulong FsHi,
        ulong FsLo,
        int FsLen);

    internal sealed class ObservedPsoEntry
    {
        public uint FirstSeenOrder;
        public byte FlipVertY;
        public byte EnablePointSize;
        public uint SampleCount;
        public uint ColorCount;
        public uint DepthFormat;
        public uint StencilFormat;
        public uint TopologyClass;
        public byte AlphaToCoverage;
        public byte AlphaToOne;
        public byte RasterizationEnabled;
        public uint[] ColorFormats = Array.Empty<uint>();
        public RbxMetalBlendAttachment[] Blends = Array.Empty<RbxMetalBlendAttachment>();
        public RbxMetalVertexAttrib[] Attribs = Array.Empty<RbxMetalVertexAttrib>();
        public RbxMetalVertexBufferLayout[] VbLayouts = Array.Empty<RbxMetalVertexBufferLayout>();
        public ulong DedupHash;

        public RbxMetalRenderPipelineDesc ToDesc(ulong archiveHandle)
        {
            var desc = new RbxMetalRenderPipelineDesc
            {
                BinaryArchive = archiveHandle,
                DepthFormat = DepthFormat,
                StencilFormat = StencilFormat,
                SampleCount = SampleCount,
                ColorCount = ColorCount,
                TopologyClass = TopologyClass,
                AttribCount = (uint)Attribs.Length,
                VbLayoutCount = (uint)VbLayouts.Length,
                AlphaToCoverage = AlphaToCoverage,
                AlphaToOne = AlphaToOne,
                RasterizationEnabled = RasterizationEnabled,
                ArchiveOnlyFastLookup = 1,
            };
            for (int i = 0; i < Math.Min(8, ColorFormats.Length); i++)
            {
                RbxMetalDescHelpers.SetColorFormat(ref desc, i, ColorFormats[i]);
            }
            for (int i = 0; i < Math.Min(8, Blends.Length); i++)
            {
                RbxMetalDescHelpers.SetBlend(ref desc, i, in Blends[i]);
            }
            for (int i = 0; i < Math.Min(32, Attribs.Length); i++)
            {
                RbxMetalDescHelpers.SetAttrib(ref desc, i, in Attribs[i]);
            }
            for (int i = 0; i < Math.Min(32, VbLayouts.Length); i++)
            {
                RbxMetalDescHelpers.SetVbLayout(ref desc, i, in VbLayouts[i]);
            }
            return desc;
        }
    }

    private const ulong ObservedManifestMagic = 0x4F50534F4D313031UL; // "OPSOM101"
    private const uint ObservedManifestVersion = 2u;
    private const int MaxObservedManifestPsos = 8192;
    private const int MaxManifestPsosPerProgram = 8;

    private readonly object _manifestLock = new();
    private readonly Dictionary<ProgramStagePairKey, List<ObservedPsoEntry>> _observedManifest = new();
    private string _manifestPath;
    private int _observedTotalCount;
    private uint _observedNextOrder = 1u;
    private bool _manifestDirty;
    private int _dirtyObservedPsos;

    private bool _isMetal4;
    internal bool IsMetal4 => Volatile.Read(ref _isMetal4);
    internal void SetMetal4Mode(bool isMetal4) => Volatile.Write(ref _isMetal4, isMetal4);

    private ulong ComputeObservedDescHash(in RbxMetalRenderPipelineDesc desc, bool flipVertY, bool enablePointSize)
    {
        bool depthStencilAgnostic = Volatile.Read(ref _isMetal4);
        ulong h = 14695981039346656037ul;
        h = (h ^ (flipVertY ? 1ul : 0ul)) * 1099511628211ul;
        h = (h ^ (enablePointSize ? 1ul : 0ul)) * 1099511628211ul;
        h = (h ^ desc.SampleCount) * 1099511628211ul;
        h = (h ^ desc.ColorCount) * 1099511628211ul;
        if (!depthStencilAgnostic)
        {
            h = (h ^ desc.DepthFormat) * 1099511628211ul;
            h = (h ^ desc.StencilFormat) * 1099511628211ul;
        }
        h = (h ^ desc.TopologyClass) * 1099511628211ul;
        h = (h ^ desc.AlphaToCoverage) * 1099511628211ul;
        h = (h ^ desc.AlphaToOne) * 1099511628211ul;
        h = (h ^ desc.RasterizationEnabled) * 1099511628211ul;
        int cc = (int)Math.Min(desc.ColorCount, 8u);
        for (int i = 0; i < cc; i++)
        {
            h = (h ^ RbxMetalDescHelpers.GetColorFormat(in desc, i)) * 1099511628211ul;
            var b = RbxMetalDescHelpers.GetBlend(in desc, i);
            ulong bp = b.Enable | ((ulong)b.WriteMask << 8) | ((ulong)b.RgbOp << 16) | ((ulong)b.AlphaOp << 24)
                     | ((ulong)b.SrcRgb << 32) | ((ulong)b.DstRgb << 40) | ((ulong)b.SrcAlpha << 48) | ((ulong)b.DstAlpha << 56);
            h = (h ^ bp) * 1099511628211ul;
        }
        int ac = (int)Math.Min(desc.AttribCount, 32u);
        for (int i = 0; i < ac; i++)
        {
            var a = RbxMetalDescHelpers.GetAttrib(in desc, i);
            ulong ap = a.Location | ((ulong)a.BufferSlot << 8) | ((ulong)a.Offset << 16) | ((ulong)a.VertexFormat << 40);
            h = (h ^ ap) * 1099511628211ul;
        }
        int vc = (int)Math.Min(desc.VbLayoutCount, 32u);
        for (int i = 0; i < vc; i++)
        {
            var v = RbxMetalDescHelpers.GetVbLayout(in desc, i);
            ulong vp = v.Slot | ((ulong)v.Stride << 8) | ((ulong)v.StepFunction << 40) | ((ulong)v.StepRate << 48);
            h = (h ^ vp) * 1099511628211ul;
        }
        return h;
    }

    private void LoadObservedManifest(string path)
    {
        lock (_manifestLock)
        {
            _manifestPath = path;
            _observedManifest.Clear();
            _observedTotalCount = 0;
            _observedNextOrder = 1u;
            _manifestDirty = false;
            Volatile.Write(ref _dirtyObservedPsos, 0);
            if (string.IsNullOrWhiteSpace(path) || !File.Exists(path)) return;
            try
            {
                using var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read);
                using var br = new BinaryReader(fs);
                if (fs.Length < 20) return;
                ulong magic = br.ReadUInt64();
                uint ver = br.ReadUInt32();
                uint entryCount = br.ReadUInt32();
                uint nextOrder = br.ReadUInt32();
                if (magic != ObservedManifestMagic || ver != ObservedManifestVersion || entryCount > MaxObservedManifestPsos)
                {
                    return;
                }
                for (uint i = 0; i < entryCount; i++)
                {
                    var key = new ProgramStagePairKey(
                        br.ReadUInt64(), br.ReadUInt64(), br.ReadInt32(),
                        br.ReadUInt64(), br.ReadUInt64(), br.ReadInt32());
                    var e = new ObservedPsoEntry
                    {
                        FirstSeenOrder = br.ReadUInt32(),
                        FlipVertY = br.ReadByte(),
                        EnablePointSize = br.ReadByte(),
                        AlphaToCoverage = br.ReadByte(),
                        AlphaToOne = br.ReadByte(),
                        RasterizationEnabled = br.ReadByte(),
                        SampleCount = br.ReadUInt32(),
                        ColorCount = br.ReadUInt32(),
                        DepthFormat = br.ReadUInt32(),
                        StencilFormat = br.ReadUInt32(),
                        TopologyClass = br.ReadUInt32(),
                        DedupHash = br.ReadUInt64(),
                    };
                    byte ac = br.ReadByte();
                    byte vc = br.ReadByte();
                    int cc = (int)Math.Min(e.ColorCount, 8u);
                    if (ac > 32 || vc > 32) return;
                    e.ColorFormats = cc > 0 ? new uint[cc] : Array.Empty<uint>();
                    e.Blends = cc > 0 ? new RbxMetalBlendAttachment[cc] : Array.Empty<RbxMetalBlendAttachment>();
                    for (int c = 0; c < cc; c++)
                    {
                        e.ColorFormats[c] = br.ReadUInt32();
                        e.Blends[c] = new RbxMetalBlendAttachment
                        {
                            Enable = br.ReadByte(),
                            WriteMask = br.ReadByte(),
                            RgbOp = br.ReadByte(),
                            AlphaOp = br.ReadByte(),
                            SrcRgb = br.ReadByte(),
                            DstRgb = br.ReadByte(),
                            SrcAlpha = br.ReadByte(),
                            DstAlpha = br.ReadByte(),
                        };
                    }
                    e.Attribs = ac > 0 ? new RbxMetalVertexAttrib[ac] : Array.Empty<RbxMetalVertexAttrib>();
                    for (int a = 0; a < ac; a++)
                    {
                        e.Attribs[a] = new RbxMetalVertexAttrib
                        {
                            Location = br.ReadUInt32(),
                            BufferSlot = br.ReadUInt32(),
                            Offset = br.ReadUInt32(),
                            VertexFormat = br.ReadUInt32(),
                        };
                    }
                    e.VbLayouts = vc > 0 ? new RbxMetalVertexBufferLayout[vc] : Array.Empty<RbxMetalVertexBufferLayout>();
                    for (int v = 0; v < vc; v++)
                    {
                        e.VbLayouts[v] = new RbxMetalVertexBufferLayout
                        {
                            Slot = br.ReadUInt32(),
                            Stride = br.ReadUInt32(),
                            StepFunction = br.ReadUInt32(),
                            StepRate = br.ReadUInt32(),
                        };
                    }
                    if (!_observedManifest.TryGetValue(key, out var list))
                    {
                        list = new List<ObservedPsoEntry>(2);
                        _observedManifest[key] = list;
                    }
                    if (list.Count < MaxManifestPsosPerProgram)
                    {
                        list.Add(e);
                        _observedTotalCount++;
                    }
                }
                _observedNextOrder = Math.Max(1u, nextOrder);
            }
            catch
            {
                _observedManifest.Clear();
                _observedTotalCount = 0;
                _observedNextOrder = 1u;
            }
        }
    }

    private void SaveObservedManifest()
    {
        string path;
        using var ms = MemoryStreamManager.Shared.GetStream();
        lock (_manifestLock)
        {
            if (!_manifestDirty || string.IsNullOrWhiteSpace(_manifestPath) || _observedTotalCount == 0)
            {
                return;
            }
            path = _manifestPath;
            using (var bw = new BinaryWriter(ms, Encoding.UTF8, leaveOpen: true))
            {
                bw.Write(ObservedManifestMagic);
                bw.Write(ObservedManifestVersion);
                bw.Write((uint)_observedTotalCount);
                bw.Write(_observedNextOrder);
                foreach (var kv in _observedManifest)
                {
                    var k = kv.Key;
                    foreach (var e in kv.Value)
                    {
                        bw.Write(k.VsHi); bw.Write(k.VsLo); bw.Write(k.VsLen);
                        bw.Write(k.FsHi); bw.Write(k.FsLo); bw.Write(k.FsLen);
                        bw.Write(e.FirstSeenOrder);
                        bw.Write(e.FlipVertY);
                        bw.Write(e.EnablePointSize);
                        bw.Write(e.AlphaToCoverage);
                        bw.Write(e.AlphaToOne);
                        bw.Write(e.RasterizationEnabled);
                        bw.Write(e.SampleCount);
                        bw.Write(e.ColorCount);
                        bw.Write(e.DepthFormat);
                        bw.Write(e.StencilFormat);
                        bw.Write(e.TopologyClass);
                        bw.Write(e.DedupHash);
                        bw.Write((byte)Math.Min(32, e.Attribs.Length));
                        bw.Write((byte)Math.Min(32, e.VbLayouts.Length));
                        int cc = (int)Math.Min(e.ColorCount, 8u);
                        for (int c = 0; c < cc; c++)
                        {
                            bw.Write(c < e.ColorFormats.Length ? e.ColorFormats[c] : 0u);
                            var b = c < e.Blends.Length ? e.Blends[c] : default;
                            bw.Write(b.Enable); bw.Write(b.WriteMask); bw.Write(b.RgbOp); bw.Write(b.AlphaOp);
                            bw.Write(b.SrcRgb); bw.Write(b.DstRgb); bw.Write(b.SrcAlpha); bw.Write(b.DstAlpha);
                        }
                        for (int a = 0; a < Math.Min(32, e.Attribs.Length); a++)
                        {
                            var va = e.Attribs[a];
                            bw.Write(va.Location); bw.Write(va.BufferSlot); bw.Write(va.Offset); bw.Write(va.VertexFormat);
                        }
                        for (int v = 0; v < Math.Min(32, e.VbLayouts.Length); v++)
                        {
                            var vl = e.VbLayouts[v];
                            bw.Write(vl.Slot); bw.Write(vl.Stride); bw.Write(vl.StepFunction); bw.Write(vl.StepRate);
                        }
                    }
                }
                bw.Flush();
            }
            _manifestDirty = false;
            Volatile.Write(ref _dirtyObservedPsos, 0);
        }
        try
        {
            string tmp = path + ".tmp";
            ms.Position = 0;
            using (var fs = new FileStream(tmp, FileMode.Create, FileAccess.Write, FileShare.None, 16384))
            {
                ms.WriteTo(fs);
            }
            File.Move(tmp, path, overwrite: true);
        }
        catch
        {
            lock (_manifestLock)
            {
                _manifestDirty = true;
                Interlocked.CompareExchange(ref _dirtyObservedPsos, 1, 0);
            }
        }
    }

    internal void RecordObservedGraphicsPso(
        in ProgramStagePairKey progKey,
        in RbxMetalRenderPipelineDesc desc,
        bool flipVertY,
        bool enablePointSize)
    {
        if (_disposed || progKey.VsLen <= 0) return;
        ulong dedup = ComputeObservedDescHash(in desc, flipVertY, enablePointSize);
        lock (_manifestLock)
        {
            if (_observedTotalCount >= MaxObservedManifestPsos) return;
            if (_observedManifest.TryGetValue(progKey, out var list))
            {
                for (int i = 0; i < list.Count; i++)
                {
                    if (list[i].DedupHash == dedup) return;
                }
                if (list.Count >= MaxManifestPsosPerProgram) return;
            }
            else
            {
                list = new List<ObservedPsoEntry>(2);
                _observedManifest[progKey] = list;
            }
            int cc = (int)Math.Min(desc.ColorCount, 8u);
            int ac = (int)Math.Min(desc.AttribCount, 32u);
            int vc = (int)Math.Min(desc.VbLayoutCount, 32u);
            var entry = new ObservedPsoEntry
            {
                FirstSeenOrder = _observedNextOrder++,
                FlipVertY = flipVertY ? (byte)1 : (byte)0,
                EnablePointSize = enablePointSize ? (byte)1 : (byte)0,
                SampleCount = desc.SampleCount,
                ColorCount = (uint)cc,
                DepthFormat = desc.DepthFormat,
                StencilFormat = desc.StencilFormat,
                TopologyClass = desc.TopologyClass,
                AlphaToCoverage = desc.AlphaToCoverage,
                AlphaToOne = desc.AlphaToOne,
                RasterizationEnabled = desc.RasterizationEnabled,
                ColorFormats = cc > 0 ? new uint[cc] : Array.Empty<uint>(),
                Blends = cc > 0 ? new RbxMetalBlendAttachment[cc] : Array.Empty<RbxMetalBlendAttachment>(),
                Attribs = ac > 0 ? new RbxMetalVertexAttrib[ac] : Array.Empty<RbxMetalVertexAttrib>(),
                VbLayouts = vc > 0 ? new RbxMetalVertexBufferLayout[vc] : Array.Empty<RbxMetalVertexBufferLayout>(),
                DedupHash = dedup,
            };
            for (int c = 0; c < cc; c++)
            {
                entry.ColorFormats[c] = RbxMetalDescHelpers.GetColorFormat(in desc, c);
                entry.Blends[c] = RbxMetalDescHelpers.GetBlend(in desc, c);
            }
            for (int a = 0; a < ac; a++)
            {
                entry.Attribs[a] = RbxMetalDescHelpers.GetAttrib(in desc, a);
            }
            for (int v = 0; v < vc; v++)
            {
                entry.VbLayouts[v] = RbxMetalDescHelpers.GetVbLayout(in desc, v);
            }
            list.Add(entry);
            _observedTotalCount++;
            _manifestDirty = true;
            Interlocked.Increment(ref _dirtyObservedPsos);
        }
    }

    internal bool TryGetObservedPsos(in ProgramStagePairKey progKey, out ObservedPsoEntry[] entries, out uint minFirstSeenOrder)
    {
        entries = null;
        minFirstSeenOrder = uint.MaxValue;
        if (progKey.VsLen <= 0) return false;
        lock (_manifestLock)
        {
            if (!_observedManifest.TryGetValue(progKey, out var list) || list.Count == 0)
            {
                return false;
            }
            entries = list.ToArray();
            for (int i = 0; i < entries.Length; i++)
            {
                if (entries[i].FirstSeenOrder < minFirstSeenOrder) minFirstSeenOrder = entries[i].FirstSeenOrder;
            }
            return true;
        }
    }

    private readonly ulong _device;
    private readonly Func<ulong> _getDeviceAllocatedBytes;
    private string _archivePath;
    private readonly object _sync = new();
    private readonly MetalDeferredStagePool _stagePool = new();
    private ulong _archiveHandle;
    private int _initialized;
    private int _dirtyCompiles;
    private int _dirtyStages;
    private int _stageCompiledGen;
    private ConcurrentDictionary<ulong, byte> _diskStageFlagSizes;
    private int _diskStageIndexLoaded;
    private int _aotRetainedPrograms;
    private int _aotStageOnlyRetainedPrograms;
    private int _checkpointQueued;
    private int _serializeFailures;
    private long _serializeBackoffUntilMs;
    private bool _hasSavedOnce;
    private bool _disposed;

    public const int MaxRetainedAotPrograms = 768;
    public const int MaxRetainedAotProgramsHighHeadroom = 1280;
    private const ulong HighHeadroomMinAvailableBytes = 2560UL * 1024UL * 1024UL;
    private const ulong HighHeadroomMaxDeviceBytes = 850UL * 1024UL * 1024UL;
    public const int MaxRetainedAotStageOnlyPrograms = 128;
    public const int MaxRetainedAotStageOnlyProgramsHighHeadroom = 768;
    public int EffectiveMaxRetainedAotPrograms =>
        HostMemoryBudget.AvailableBytes >= HighHeadroomMinAvailableBytes &&
        (_getDeviceAllocatedBytes == null || _getDeviceAllocatedBytes() < HighHeadroomMaxDeviceBytes)
            ? MaxRetainedAotProgramsHighHeadroom
            : MaxRetainedAotPrograms;
    public int EffectiveMaxRetainedAotStageOnlyPrograms =>
        HostMemoryBudget.AvailableBytes >= HighHeadroomMinAvailableBytes &&
        (_getDeviceAllocatedBytes == null || _getDeviceAllocatedBytes() < HighHeadroomMaxDeviceBytes)
            ? MaxRetainedAotStageOnlyProgramsHighHeadroom
            : MaxRetainedAotStageOnlyPrograms;
    public bool IsAotRetainedFull => Volatile.Read(ref _aotRetainedPrograms) >= EffectiveMaxRetainedAotPrograms;
    public bool IsAotStageOnlyRetainedFull => Volatile.Read(ref _aotStageOnlyRetainedPrograms) >= EffectiveMaxRetainedAotStageOnlyPrograms;
    public bool IsInitialized => Volatile.Read(ref _initialized) != 0;
    public ulong NativeHandle => Volatile.Read(ref _archiveHandle);
    public int DirtyCompiles => Volatile.Read(ref _dirtyCompiles);
    public int DirtyStages => Volatile.Read(ref _dirtyStages);
    public int StageCompiledGen => Volatile.Read(ref _stageCompiledGen);
    public int DirtyObservedPsos => Volatile.Read(ref _dirtyObservedPsos);
    internal MetalDeferredStagePool StagePool => _stagePool;

    private const ulong StageDiskIndexMagic = 0x3143534D58425255UL; // "URBXMSC1"
    private const uint StageDiskIndexVersion = 1u;
    private const int StageDiskIndexHeaderBytes = 32;
    private const int StageDiskIndexEntryBytes = 40;
    private const uint MaxStageDiskIndexEntries = 49152u;

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static ulong MakeStageFlagSizeKey(
        RbxMetalShaderStage stage,
        uint spirvSize,
        bool preciseMath,
        bool flipVertY,
        bool enablePointSize)
    {
        uint flags = ((uint)stage & 0xFu)
                   | (preciseMath ? (1u << 4) : 0u)
                   | (stage == RbxMetalShaderStage.Vertex && flipVertY ? (1u << 5) : 0u)
                   | (stage == RbxMetalShaderStage.Vertex && enablePointSize ? (1u << 7) : 0u);
        return ((ulong)flags << 32) | spirvSize;
    }

    private void LoadDiskStageSizeIndex(string sidxPath)
    {
        var map = new ConcurrentDictionary<ulong, byte>();
        if (string.IsNullOrWhiteSpace(sidxPath) || !File.Exists(sidxPath))
        {
            _diskStageFlagSizes = map;
            Volatile.Write(ref _diskStageIndexLoaded, 1);
            return;
        }
        try
        {
            using var fs = new FileStream(sidxPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 16384);
            if (fs.Length < StageDiskIndexHeaderBytes)
            {
                return;
            }
            Span<byte> hdr = stackalloc byte[StageDiskIndexHeaderBytes];
            int hdrRead = 0;
            while (hdrRead < StageDiskIndexHeaderBytes)
            {
                int n = fs.Read(hdr.Slice(hdrRead));
                if (n <= 0) return;
                hdrRead += n;
            }
            ulong magic = BinaryPrimitives.ReadUInt64LittleEndian(hdr.Slice(0, 8));
            uint ver = BinaryPrimitives.ReadUInt32LittleEndian(hdr.Slice(8, 4));
            uint count = BinaryPrimitives.ReadUInt32LittleEndian(hdr.Slice(12, 4));
            if (magic != StageDiskIndexMagic || ver != StageDiskIndexVersion)
            {
                return;
            }
            long maxEntries = (fs.Length - StageDiskIndexHeaderBytes) / StageDiskIndexEntryBytes;
            uint toRead = (uint)Math.Min(Math.Min((long)count, maxEntries), MaxStageDiskIndexEntries);
            byte[] chunk = ArrayPool<byte>.Shared.Rent(StageDiskIndexEntryBytes * 256);
            try
            {
                uint remaining = toRead;
                while (remaining > 0u)
                {
                    int batch = (int)Math.Min(remaining, 256u);
                    int needBytes = batch * StageDiskIndexEntryBytes;
                    int got = 0;
                    while (got < needBytes)
                    {
                        int n = fs.Read(chunk, got, needBytes - got);
                        if (n <= 0) return;
                        got += n;
                    }
                    ReadOnlySpan<byte> span = chunk.AsSpan(0, needBytes);
                    for (int i = 0; i < batch; i++)
                    {
                        int off = i * StageDiskIndexEntryBytes;
                        uint spvSize = BinaryPrimitives.ReadUInt32LittleEndian(span.Slice(off + 16, 4));
                        uint cFlags = BinaryPrimitives.ReadUInt32LittleEndian(span.Slice(off + 20, 4));
                        if (spvSize >= 20u)
                        {
                            map[((ulong)cFlags << 32) | spvSize] = 1;
                        }
                    }
                    remaining -= (uint)batch;
                }
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(chunk);
            }
            _diskStageFlagSizes = map;
            Volatile.Write(ref _diskStageIndexLoaded, 1);
        }
        catch
        {
            Volatile.Write(ref _diskStageIndexLoaded, 0);
        }
    }

    internal bool MayHaveDiskStageVariant(
        RbxMetalShaderStage stage,
        uint spirvSize,
        bool preciseMath,
        bool flipVertY,
        bool enablePointSize)
    {
        if (Volatile.Read(ref _diskStageIndexLoaded) == 0) return true;
        var map = _diskStageFlagSizes;
        return map == null || map.ContainsKey(MakeStageFlagSizeKey(stage, spirvSize, preciseMath, flipVertY, enablePointSize));
    }

    public bool TryReserveAotRetainedSlot()
    {
        int limit = EffectiveMaxRetainedAotPrograms;
        while (true)
        {
            int cur = Volatile.Read(ref _aotRetainedPrograms);
            if (cur >= limit) return false;
            if (Interlocked.CompareExchange(ref _aotRetainedPrograms, cur + 1, cur) == cur) return true;
        }
    }

    public void ReleaseAotRetainedSlot()
    {
        Interlocked.Decrement(ref _aotRetainedPrograms);
    }

    public bool TryReserveAotStageOnlyRetainedSlot()
    {
        int limit = EffectiveMaxRetainedAotStageOnlyPrograms;
        while (true)
        {
            int cur = Volatile.Read(ref _aotStageOnlyRetainedPrograms);
            if (cur >= limit) return false;
            if (Interlocked.CompareExchange(ref _aotStageOnlyRetainedPrograms, cur + 1, cur) == cur) return true;
        }
    }

    public void ReleaseAotStageOnlyRetainedSlot()
    {
        Interlocked.Decrement(ref _aotStageOnlyRetainedPrograms);
    }

    public MetalShaderCache(ulong device, Func<ulong> getDeviceAllocatedBytes = null)
    {
        _device = device;
        _getDeviceAllocatedBytes = getDeviceAllocatedBytes;
    }

    public unsafe void EnsureInitialized(string titleId)
    {
        if (Volatile.Read(ref _initialized) != 0)
        {
            return;
        }

        lock (_sync)
        {
            if (_disposed || _initialized != 0)
            {
                return;
            }

            try
            {
                string safeScope = string.IsNullOrWhiteSpace(titleId) ? "default" : titleId.Trim().ToLowerInvariant();
                string baseDir = AppDataManager.GamesDirPath;
                if (string.IsNullOrWhiteSpace(baseDir))
                {
                    baseDir = AppDataManager.BaseDirPath;
                }

                if (!string.IsNullOrWhiteSpace(baseDir))
                {
                    string cacheDir = Path.Combine(baseDir, safeScope, "cache", "metal");
                    Directory.CreateDirectory(cacheDir);
                    _stagePool.InitializeDiskBacking(cacheDir);
                    TryDeleteLegacyArchive(Path.Combine(cacheDir, "observed_pso_v1.manifest"));
                    LoadObservedManifest(Path.Combine(cacheDir, "observed_pso_v2.manifest"));
                    TryDeleteLegacyArchive(Path.Combine(cacheDir, "archive_v2.mtlarchive"));
                    TryDeleteLegacyArchive(Path.Combine(cacheDir, "archive_v3.mtlarchive"));
                    _archivePath = Path.Combine(cacheDir, "archive_v4.mtlarchive");

                    byte[] utf8Path = Encoding.UTF8.GetBytes(_archivePath + "\0");
                    fixed (byte* p = utf8Path)
                    {
                        if (MetalRhiNative.ArchiveOpen(_device, p, out ulong handle) == (int)RbxMetalStatus.Ok)
                        {
                            Volatile.Write(ref _archiveHandle, handle);
                            LoadDiskStageSizeIndex(_archivePath + ".sidx");
                        }
                    }

                    Logger.Info?.Print(LogClass.Gpu, $"[MetalShaderCache] Opened per-title archive scope={safeScope}");
                }
            }
            catch (Exception ex)
            {
                Logger.Warning?.Print(LogClass.Gpu, $"Metal shader cache init skipped: {ex.Message}");
            }
            finally
            {
                Volatile.Write(ref _initialized, 1);
            }
        }
    }

    private static void TryDeleteLegacyArchive(string legacyBasePath)
    {
        try
        {
            if (File.Exists(legacyBasePath)) File.Delete(legacyBasePath);
            string legacyKeys = $"{legacyBasePath}.keys";
            if (File.Exists(legacyKeys)) File.Delete(legacyKeys);
            for (int s = 1; s <= 31; s++)
            {
                string shard = $"{legacyBasePath}.s{s}";
                if (File.Exists(shard)) File.Delete(shard);
            }
        }
        catch
        {
        }
    }

    public void NoteNewPipelineCompiled()
    {
        if (_disposed || Volatile.Read(ref _archiveHandle) == 0) return;
        Interlocked.Increment(ref _dirtyCompiles);
    }

    public void NoteStageCompiled(
        RbxMetalShaderStage stage = RbxMetalShaderStage.Vertex,
        uint spirvSize = 0u,
        bool preciseMath = true,
        bool flipVertY = false,
        bool enablePointSize = false)
    {
        if (_disposed || Volatile.Read(ref _archiveHandle) == 0) return;
        if (spirvSize >= 20u)
        {
            _diskStageFlagSizes?.TryAdd(MakeStageFlagSizeKey(stage, spirvSize, preciseMath, flipVertY, enablePointSize), 1);
            Interlocked.Increment(ref _stageCompiledGen);
        }
        Interlocked.Increment(ref _dirtyStages);
    }

    public bool TryScheduleQuietCheckpoint(int minDirty = 32, int minStages = 64, int minObserved = 32)
    {
        if (_disposed || Volatile.Read(ref _archiveHandle) == 0 || string.IsNullOrWhiteSpace(_archivePath))
        {
            return false;
        }
        if (Volatile.Read(ref _dirtyCompiles) < minDirty &&
            Volatile.Read(ref _dirtyStages) < minStages &&
            Volatile.Read(ref _dirtyObservedPsos) < minObserved)
        {
            return false;
        }
        if (Environment.TickCount64 < Volatile.Read(ref _serializeBackoffUntilMs))
        {
            return false;
        }
        if (Interlocked.CompareExchange(ref _checkpointQueued, 1, 0) != 0)
        {
            return false;
        }

        try
        {
            var t = new Thread(() =>
            {
                MetalCompileScheduler.TrySetDarwinThreadQos(0x11); // QOS_CLASS_UTILITY
                try
                {
                    Checkpoint();
                }
                catch
                {
                }
                finally
                {
                    Volatile.Write(ref _checkpointQueued, 0);
                }
            })
            {
                Name = "Metal.ArchiveCheckpoint",
                IsBackground = true,
                Priority = ThreadPriority.BelowNormal,
            };
            t.Start();
            return true;
        }
        catch
        {
            Volatile.Write(ref _checkpointQueued, 0);
            return false;
        }
    }

    public unsafe void Checkpoint()
    {
        lock (_sync)
        {
            if (_disposed || _archiveHandle == 0 || string.IsNullOrWhiteSpace(_archivePath)) return;
            int pending = Interlocked.Exchange(ref _dirtyCompiles, 0);
            int pendingStages = Interlocked.Exchange(ref _dirtyStages, 0);
            if (pending == 0 && pendingStages == 0)
            {
                _stagePool.SaveDiskIndex();
                SaveObservedManifest();
                return;
            }

            _stagePool.SaveDiskIndex();
            SaveObservedManifest();
            byte[] utf8Path = Encoding.UTF8.GetBytes(_archivePath + "\0");
            int status;
            fixed (byte* p = utf8Path)
            {
                status = MetalRhiNative.ArchiveSerialize(_device, _archiveHandle, p);
            }
            if (status == (int)RbxMetalStatus.Ok)
            {
                Volatile.Write(ref _hasSavedOnce, true);
                _serializeFailures = 0;
                Volatile.Write(ref _serializeBackoffUntilMs, 0);
            }
            else
            {
                _serializeFailures++;
                long delayMs = Math.Min(60_000L, 5000L << Math.Min(4, _serializeFailures - 1));
                Volatile.Write(ref _serializeBackoffUntilMs, Environment.TickCount64 + delayMs);
                Interlocked.Add(ref _dirtyCompiles, pending);
                Interlocked.Add(ref _dirtyStages, pendingStages);
            }
        }
    }

    public void Dispose()
    {
        lock (_sync)
        {
            if (_disposed) return;
            if ((Volatile.Read(ref _dirtyCompiles) > 0 || Volatile.Read(ref _dirtyStages) > 0) &&
                _archiveHandle != 0 &&
                !string.IsNullOrWhiteSpace(_archivePath))
            {
                try
                {
                    byte[] utf8Path = Encoding.UTF8.GetBytes(_archivePath + "\0");
                    unsafe
                    {
                        fixed (byte* p = utf8Path)
                        {
                            MetalRhiNative.ArchiveSerialize(_device, _archiveHandle, p);
                        }
                    }
                }
                catch
                {
                }
            }
            _disposed = true;
            _diskStageFlagSizes = null;
            Volatile.Write(ref _diskStageIndexLoaded, 0);
            SaveObservedManifest();
            _stagePool.Dispose();
            ulong handle = Interlocked.Exchange(ref _archiveHandle, 0);
            if (handle != 0)
            {
                MetalRhiNative.ArchiveDestroy(_device, handle);
            }
        }
    }
}

internal sealed class MetalProgram : IProgram
{
    private const int MaxReflectedBindings = 256;

    private readonly struct DeferredStageRef
    {
        public readonly ShaderStage Stage;
        public readonly MetalDeferredStagePool.StageBlobKey Key;
        public readonly MetalDeferredStagePool.StageBlobEntry Entry;

        public DeferredStageRef(
            ShaderStage stage,
            MetalDeferredStagePool.StageBlobKey key,
            MetalDeferredStagePool.StageBlobEntry entry)
        {
            Stage = stage;
            Key = key;
            Entry = entry;
        }
    }

    private static readonly byte[] MainEntryUtf8 = "main\0"u8.ToArray();

    private readonly ulong _device;
    private readonly MetalCompileScheduler _scheduler;
    private readonly MetalShaderCache _shaderCache;
    private ShaderSource[] _sources;
    private DeferredStageRef[] _deferredStages;
    private MetalDeferredStagePool.StageBlobKey _vertexStageKey;
    private MetalDeferredStagePool.StageBlobEntry _vertexStageEntry;
    private bool _vertexStageOwnedSeparately;
    private byte[] _vertexSpirvFallback;
    private bool _vertexDeclaresPointSize;
    private MetalShaderCache.ProgramStagePairKey _stagePairKey;
    private bool _hasStagePairKey;
    private readonly ShaderInfo _info;
    private readonly Action _onDisposed;
    private readonly Func<bool> _isGameplayActive;
    private readonly Func<ulong> _getDeviceAllocatedBytes;
    private readonly Func<bool> _isActiveHeavyRendering;
    private readonly bool _preciseMath;
    private readonly bool _isDeferredCache;
    private readonly object _compileSync = new();
    private readonly object _waitLock = new();

    private volatile ProgramLinkStatus _status = ProgramLinkStatus.Incomplete;
    private static readonly int[] EmptySetOffsets = new int[13];

    private readonly ulong[] _vertexVariantHandles = new ulong[4];
    private readonly RbxMetalShaderBinding[][] _vertexVariantBindings = new RbxMetalShaderBinding[4][];
    private readonly uint[] _vertexVariantSetsMasks = new uint[4];
    private readonly uint[] _vertexVariantTboSetsMasks = new uint[4];
    private readonly int[][] _vertexVariantSetOffsets = new int[4][];
    private readonly uint[] _vertexVariantFirstVbSlots = new uint[4];
    private readonly bool[] _vertexVariantNeedsSizes = new bool[4];
    private readonly int[] _vertexVariantAttempted = new int[4];
    private readonly int[] _vertexVariantQueued = new int[4];
    private readonly UrgentDemandTicket[] _vertexVariantTickets = new UrgentDemandTicket[4];
    private ulong _fragmentShaderHandle;
    private ulong _computeShaderHandle;
    private ulong _computePipelineHandle;
    private bool _needsFragmentBufferSizes;
    private int _fragmentMayDiscard = 1; // Fail closed until fragment SPIR-V is scanned without discard ops.
    private bool _needsComputeBufferSizes;
    private bool _hasComputeStorageWrite;
    private uint _fragmentSetsMask;
    private uint _computeSetsMask;
    private uint _fragmentTboSetsMask;
    private uint _computeTboSetsMask;
    private int[] _fragmentSetOffsets = EmptySetOffsets;
    private int[] _computeSetOffsets = EmptySetOffsets;
    private RbxMetalShaderBinding[] _fragmentBindings = Array.Empty<RbxMetalShaderBinding>();
    private RbxMetalShaderBinding[] _computeBindings = Array.Empty<RbxMetalShaderBinding>();
    private ConcurrentDictionary<GraphicsPipelineKey, ulong> _graphicsPipelines;
    private GraphicsPipelineKey _lastPsoKey;
    private ulong _lastPsoHandle;
    private ConcurrentDictionary<GraphicsPipelineKey, byte> _failedGraphicsPipelines;
    private ConcurrentDictionary<GraphicsPipelineKey, UrgentDemandTicket> _pendingGraphicsPipelines;
    private ConcurrentDictionary<GraphicsPipelineKey, byte> _archiveMissedPipelines;
    private UrgentDemandTicket _urgentProgramTicket;
    private Action _pendingParallelStageHelp;

    private void TryHelpPendingParallelStage()
    {
        Action help = Interlocked.Exchange(ref _pendingParallelStageHelp, null);
        help?.Invoke();
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private UrgentDemandTicket GetOrCreateUrgentProgramTicket()
        => Volatile.Read(ref _urgentProgramTicket) ?? LazyInitializer.EnsureInitialized(ref _urgentProgramTicket, static () => new());

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private ConcurrentDictionary<GraphicsPipelineKey, ulong> GetOrCreateGraphicsPipelines()
        => Volatile.Read(ref _graphicsPipelines) ?? LazyInitializer.EnsureInitialized(ref _graphicsPipelines, static () => new());

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private ConcurrentDictionary<GraphicsPipelineKey, byte> GetOrCreateFailedGraphicsPipelines()
        => Volatile.Read(ref _failedGraphicsPipelines) ?? LazyInitializer.EnsureInitialized(ref _failedGraphicsPipelines, static () => new());

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private ConcurrentDictionary<GraphicsPipelineKey, UrgentDemandTicket> GetOrCreatePendingGraphicsPipelines()
        => Volatile.Read(ref _pendingGraphicsPipelines) ?? LazyInitializer.EnsureInitialized(ref _pendingGraphicsPipelines, static () => new());

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private ConcurrentDictionary<GraphicsPipelineKey, byte> GetOrCreateArchiveMissedPipelines()
        => Volatile.Read(ref _archiveMissedPipelines) ?? LazyInitializer.EnsureInitialized(ref _archiveMissedPipelines, static () => new());

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static ReadOnlySpan<byte> GetSpirvSpan(in ShaderSource src)
    {
        ArraySegment<byte> seg = src.BinarySegment;
        if (seg.Array != null) return seg.AsSpan();
        byte[] raw = src.BinaryCode;
        return raw != null ? raw.AsSpan() : ReadOnlySpan<byte>.Empty;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static ReadOnlyMemory<byte> GetSpirvMemory(in ShaderSource src)
    {
        ArraySegment<byte> seg = src.BinarySegment;
        if (seg.Array != null) return seg.AsMemory();
        byte[] raw = src.BinaryCode;
        return raw != null ? raw.AsMemory() : ReadOnlyMemory<byte>.Empty;
    }
    private readonly bool _isCompute;
    private int _compileClaimed;
    private int _deferredQueued;
    private int _demandEscalated;
    private int _nativeReady;
    private int _nativeFailed;
    private int _disposed;
    private long _lastUsedFrame;
    private long _lastUsedMs;
    private int _everBound;
    private int _aotRetainedSlotHeld;
    private int _aotStageOnlyRetainedSlotHeld;
    private int _preferredFlipVertY = 1;
    private int _preferredPointTopology;
    private int _initialVertexVariantIdx;
    private int _pendingDrawHintState;
    private RbxMetalRenderPipelineDesc _pendingDrawHintDesc;
    private PrimitiveTopology _pendingDrawHintTopology;
    private byte _pendingDrawHintFlipVertY;

    private static int _silentStageFailWarnCount;
    private static int _silentPsoFailWarnCount;

    public bool CanBindWhileIncomplete => true;
    public bool IsCompute => _isCompute;
    public bool IsAsyncCompileEnabled => _info.EnableAsyncCompile && _info.AllowAsyncCompileSkip;
    internal bool IsDeferredCache => _isDeferredCache;
    public bool IsNativeReady => Volatile.Read(ref _nativeReady) != 0 && Volatile.Read(ref _disposed) == 0;
    internal bool IsCompileInProgress =>
        Volatile.Read(ref _compileClaimed) != 0 &&
        Volatile.Read(ref _nativeReady) == 0 &&
        Volatile.Read(ref _nativeFailed) == 0 &&
        Volatile.Read(ref _disposed) == 0;
    internal bool HasPendingDrawStateHint => Volatile.Read(ref _pendingDrawHintState) != 0;
    internal bool IsNativeFailed => Volatile.Read(ref _nativeFailed) != 0;
    internal bool AreDemandWorkersSaturated => _scheduler.AreDemandWorkersSaturated;
    internal bool IsDisposed => Volatile.Read(ref _disposed) != 0;

    internal void RecordPendingDrawStateHint(in RbxMetalRenderPipelineDesc baseDesc, PrimitiveTopology topology, bool flipVertY)
    {
        if (_isCompute ||
            baseDesc.VbLayoutCount >= 28u ||
            Volatile.Read(ref _nativeReady) != 0 ||
            Volatile.Read(ref _disposed) != 0)
        {
            return;
        }
        if (Interlocked.CompareExchange(ref _pendingDrawHintState, 1, 0) != 0)
        {
            return;
        }
        _pendingDrawHintDesc = baseDesc;
        _pendingDrawHintTopology = topology;
        _pendingDrawHintFlipVertY = flipVertY ? (byte)1 : (byte)0;
        Volatile.Write(ref _pendingDrawHintState, 2);
    }

    internal void MarkUsed(long frame, long nowMs = 0)
    {
        if (Volatile.Read(ref _lastUsedFrame) == frame && Volatile.Read(ref _everBound) != 0)
        {
            return;
        }
        Volatile.Write(ref _lastUsedFrame, frame);
        Volatile.Write(ref _lastUsedMs, nowMs > 0 ? nowMs : Environment.TickCount64);
        Volatile.Write(ref _everBound, 1);
    }

    internal void HintPreferredFlipVertY(bool flipVertY)
    {
        if (Volatile.Read(ref _compileClaimed) == 0 && Volatile.Read(ref _nativeReady) == 0)
        {
            Volatile.Write(ref _preferredFlipVertY, flipVertY ? 1 : 0);
        }
    }

    internal void HintPreferredPointTopology(bool wantPoint)
    {
        if (Volatile.Read(ref _compileClaimed) == 0 && Volatile.Read(ref _nativeReady) == 0)
        {
            Volatile.Write(ref _preferredPointTopology, wantPoint ? 1 : 0);
        }
    }

    public uint FirstVbSlot => _vertexVariantFirstVbSlots[Volatile.Read(ref _initialVertexVariantIdx)];
    public ulong VertexShaderHandle => Volatile.Read(ref _vertexVariantHandles[Volatile.Read(ref _initialVertexVariantIdx)]);
    public ulong FragmentShaderHandle => Volatile.Read(ref _fragmentShaderHandle);
    public ulong ComputeShaderHandle => Volatile.Read(ref _computeShaderHandle);
    public bool NeedsVertexBufferSizes => _vertexVariantNeedsSizes[Volatile.Read(ref _initialVertexVariantIdx)];
    public bool NeedsFragmentBufferSizes => _needsFragmentBufferSizes;
    internal bool FragmentMayDiscard => Volatile.Read(ref _fragmentShaderHandle) != 0 && Volatile.Read(ref _fragmentMayDiscard) != 0;
    public bool NeedsComputeBufferSizes => _needsComputeBufferSizes;
    public bool HasComputeStorageWrite => _hasComputeStorageWrite;
    public uint FragmentSetsMask => _fragmentSetsMask;
    public uint ComputeSetsMask => _computeSetsMask;
    public uint FragmentTboSetsMask => _fragmentTboSetsMask;
    public uint ComputeTboSetsMask => _computeTboSetsMask;
    public int[] FragmentSetOffsets => _fragmentSetOffsets;
    public int[] ComputeSetOffsets => _computeSetOffsets;

    private static void PrepareBindingLayout(
        RbxMetalShaderBinding[] bindings,
        out uint setsMask,
        out uint tboSetsMask,
        out int[] setOffsets)
    {
        setsMask = 0u;
        tboSetsMask = 0u;
        if (bindings == null || bindings.Length == 0)
        {
            setOffsets = EmptySetOffsets;
            return;
        }
        // Stable insertion sort by Set so each set occupies a contiguous slice [setOffsets[s], setOffsets[s+1]).
        for (int i = 1; i < bindings.Length; i++)
        {
            RbxMetalShaderBinding cur = bindings[i];
            uint curSet = cur.Set;
            int j = i - 1;
            while (j >= 0 && bindings[j].Set > curSet)
            {
                bindings[j + 1] = bindings[j];
                j--;
            }
            bindings[j + 1] = cur;
        }
        var offsets = new int[13];
        for (int i = 0; i < bindings.Length; i++)
        {
            uint set = bindings[i].Set;
            if (set < 12u)
            {
                uint bit = 1u << (int)set;
                setsMask |= bit;
                if ((RbxMetalBindingKind)bindings[i].Kind == RbxMetalBindingKind.BufferTexture &&
                    (set == 2u || set == 3u))
                {
                    tboSetsMask |= bit;
                }
                offsets[(int)set + 1]++;
            }
        }
        for (int s = 1; s < 13; s++)
        {
            offsets[s] += offsets[s - 1];
        }
        setOffsets = offsets;
    }

    private static bool ComputeHasStorageWriteBindings(RbxMetalShaderBinding[] bindings)
    {
        if (bindings == null) return false;
        for (int i = 0; i < bindings.Length; i++)
        {
            var kind = (RbxMetalBindingKind)bindings[i].Kind;
            // MslSecondarySlot: 1 = proven read-only, 2 = runtime-writable, 0 = legacy/unknown (conservative writable).
            if ((kind is RbxMetalBindingKind.Ssbo or RbxMetalBindingKind.Image) &&
                bindings[i].MslSecondarySlot != 1u)
            {
                return true;
            }
        }
        return false;
    }
    public RbxMetalShaderBinding[] VertexBindings => _vertexVariantBindings[Volatile.Read(ref _initialVertexVariantIdx)] ?? Array.Empty<RbxMetalShaderBinding>();
    public RbxMetalShaderBinding[] FragmentBindings => _fragmentBindings;
    public RbxMetalShaderBinding[] ComputeBindings => _computeBindings;
    public ulong ComputePipelineHandle => Volatile.Read(ref _computePipelineHandle);
    public ShaderInfo Info => _info;

    internal readonly record struct GraphicsPipelineKey(
        uint SampleCount,
        uint ColorCount,
        RbxMetalPixelFormat DepthFormat,
        RbxMetalPixelFormat StencilFormat,
        ulong ColorFormatsHash,
        ulong BlendHash,
        ulong VertexLayoutHash,
        RbxMetalTopologyClass TopologyClass,
        byte AlphaToCoverage,
        byte AlphaToOne,
        byte RasterizationEnabled,
        byte FlipVertY);

    public MetalProgram(
        ulong device,
        MetalCompileScheduler scheduler,
        MetalShaderCache shaderCache,
        ShaderSource[] shaders,
        ShaderInfo info,
        bool preciseMath,
        Action onDisposed,
        Func<bool> isGameplayActive = null)
    {
        _device = device;
        _scheduler = scheduler;
        _shaderCache = shaderCache;
        _sources = shaders ?? Array.Empty<ShaderSource>();
        _info = info;
        _preciseMath = preciseMath;
        _onDisposed = onDisposed;
        _isGameplayActive = isGameplayActive;
        if (info.State.HasValue && info.State.Value.Topology == PrimitiveTopology.Points)
        {
            _preferredPointTopology = 1;
        }

        for (int i = 0; i < _sources.Length; i++)
        {
            if (_sources[i].Stage == ShaderStage.Compute)
            {
                _isCompute = true;
                break;
            }
        }

        if (info.FromCache && _shaderCache != null)
        {
            if (TryPrepareDeferredCacheStages(_sources))
            {
                _sources = null;
                _isDeferredCache = true;
                _status = ProgramLinkStatus.Success;
                if (_isCompute && Interlocked.CompareExchange(ref _deferredQueued, 1, 0) == 0)
                {
                    // Hydrate cached compute shaders on DemandCompile (USER_INITIATED) instead of sleeping on
                    // Utility Background lane so SSBU's 28 compute programs are ready before gameplay starts.
                    _scheduler.Enqueue(RunDeferredClaimedCompile, demand: true, urgent: false);
                }
                else if (!_isCompute && _shaderCache.NativeHandle != 0)
                {
                    if (_hasStagePairKey && _shaderCache.TryGetObservedPsos(_stagePairKey, out _, out uint minFirstSeenOrder))
                    {
                        _scheduler.EnqueueAotManifest(RunAotArchivePreload, minFirstSeenOrder);
                    }
                    else
                    {
                        _scheduler.EnqueueAot(RunAotArchivePreload);
                    }
                }
            }
            else
            {
                _sources = null;
                Volatile.Write(ref _nativeFailed, 1);
                _status = ProgramLinkStatus.Failure;
                if (Interlocked.Increment(ref _silentStageFailWarnCount) <= 16)
                {
                    Logger.Warning?.Print(LogClass.Gpu, $"Metal deferred cache stage preparation failed (compute={_isCompute}, stages={shaders?.Length ?? 0}).");
                }
            }
            return;
        }

        if (!_isCompute)
        {
            ulong vsHi = 0ul, vsLo = 0ul, fsHi = 0ul, fsLo = 0ul;
            int vsLen = 0, fsLen = 0;
            for (int i = 0; i < _sources.Length; i++)
            {
                var src = _sources[i];
                ReadOnlySpan<byte> spv = GetSpirvSpan(in src);
                if (src.Language != TargetLanguage.Spirv || !MetalDeferredStagePool.HasValidSpirvHeader(spv)) continue;
                if (src.Stage == ShaderStage.Vertex)
                {
                    MetalDeferredStagePool.ComputeStageHash(spv, out vsHi, out vsLo);
                    vsLen = spv.Length;
                }
                else if (src.Stage == ShaderStage.Fragment)
                {
                    MetalDeferredStagePool.ComputeStageHash(spv, out fsHi, out fsLo);
                    fsLen = spv.Length;
                }
            }
            if (vsLen > 0)
            {
                _stagePairKey = new MetalShaderCache.ProgramStagePairKey(vsHi, vsLo, vsLen, fsHi, fsLo, fsLen);
                _hasStagePairKey = true;
            }
        }

        if (!info.EnableAsyncCompile)
        {
            // Detach play-time synchronous shaders (compute and asyncShaders=False titles such as SSBU)
            // onto the high-priority DemandCompile pool so CreateProgram bursts compile in parallel
            // across workers instead of serializing on RenderThread. IsAsyncCompileEnabled stays false
            // (zero draws skipped) and CheckProgramLink(true)/EnsureNativeReady(true) waits cleanly.
            _scheduler.Enqueue(RunClaimedCompile, demand: true, urgent: true, isUrgentCompute: _isCompute);
        }
        else if (_isCompute)
        {
            _scheduler.Enqueue(RunClaimedCompile, demand: true, urgent: true, isUrgentCompute: true);
        }
        else
        {
            // Route live non-cached async graphics shaders directly onto the urgent demand lane with
            // _demandEscalated = 1 so TryWaitNativeReady increments ticket.Hits instead of enqueueing
            // a duplicate closure into _urgentDemandList and inflating _activeDemandWork 2x.
            Volatile.Write(ref _demandEscalated, 1);
            _scheduler.EnqueueUrgent(RunClaimedCompile, GetOrCreateUrgentProgramTicket());
        }
    }

    private bool TryPrepareDeferredCacheStages(ShaderSource[] sources)
    {
        if (sources == null || sources.Length == 0 || _shaderCache == null)
        {
            return false;
        }

        var list = new List<DeferredStageRef>(sources.Length);
        bool hasPrimary = false;
        for (int i = 0; i < sources.Length; i++)
        {
            ShaderSource src = sources[i];
            ReadOnlySpan<byte> spv = GetSpirvSpan(in src);
            if (src.Language != TargetLanguage.Spirv || !MetalDeferredStagePool.HasValidSpirvHeader(spv))
            {
                if (src.Stage is ShaderStage.Geometry or ShaderStage.TessellationControl or ShaderStage.TessellationEvaluation)
                {
                    continue;
                }
                ReleaseStageRefs(list);
                return false;
            }

            if (src.Stage is not ShaderStage.Vertex and not ShaderStage.Fragment and not ShaderStage.Compute)
            {
                continue;
            }

            if ((_isCompute && src.Stage == ShaderStage.Compute) ||
                (!_isCompute && src.Stage == ShaderStage.Vertex))
            {
                hasPrimary = true;
            }

            var entry = _shaderCache.StagePool.Acquire(spv, src.Stage == ShaderStage.Vertex, out var key);
            list.Add(new DeferredStageRef(src.Stage, key, entry));
        }

        if (!hasPrimary || list.Count == 0)
        {
            ReleaseStageRefs(list);
            return false;
        }

        _deferredStages = list.ToArray();
        if (!_isCompute)
        {
            MetalDeferredStagePool.StageBlobKey vsKey = default;
            MetalDeferredStagePool.StageBlobKey fsKey = default;
            for (int i = 0; i < list.Count; i++)
            {
                if (list[i].Stage == ShaderStage.Vertex) vsKey = list[i].Key;
                else if (list[i].Stage == ShaderStage.Fragment) fsKey = list[i].Key;
            }
            if (vsKey.RawLength > 0)
            {
                _stagePairKey = new MetalShaderCache.ProgramStagePairKey(
                    vsKey.HashHi, vsKey.HashLo, vsKey.RawLength,
                    fsKey.HashHi, fsKey.HashLo, fsKey.RawLength);
                _hasStagePairKey = true;
            }
        }
        return true;
    }

    private void ReleaseStageRefs(List<DeferredStageRef> refs)
    {
        if (_shaderCache == null || refs == null) return;
        for (int i = 0; i < refs.Count; i++)
        {
            _shaderCache.StagePool.Release(refs[i].Key);
        }
        refs.Clear();
    }

    private void ReleaseDeferredStagesLocked()
    {
        if (_deferredStages != null && _shaderCache != null)
        {
            for (int i = 0; i < _deferredStages.Length; i++)
            {
                _shaderCache.StagePool.Release(_deferredStages[i].Key);
            }
        }
        _deferredStages = null;
    }

    private void ReleaseVertexStageEntryLocked()
    {
        if (_vertexStageEntry != null && _shaderCache != null && _vertexStageOwnedSeparately)
        {
            _shaderCache.StagePool.Release(_vertexStageKey);
        }
        _vertexStageOwnedSeparately = false;
        _vertexStageEntry = null;
        _vertexStageKey = default;
        _vertexSpirvFallback = null;
    }

    private unsafe bool TryProbeVertexStageCached(ReadOnlySpan<byte> vsSpirv, bool flipVertY, out uint firstVbSlot, bool enablePointSize = false)
    {
        fixed (byte* vsPtr = vsSpirv)
        fixed (byte* entryPtr = MainEntryUtf8)
        {
            var vsDesc = new RbxMetalShaderCompileDesc
            {
                SpirvBytes = (nint)vsPtr,
                EntryPoint = (nint)entryPtr,
                SpecConstIds = nint.Zero,
                SpecConstValues = nint.Zero,
                SpirvByteLength = (uint)vsSpirv.Length,
                Stage = (uint)RbxMetalShaderStage.Vertex,
                SpecConstCount = 0,
                PreciseMath = _preciseMath ? (byte)1 : (byte)0,
                FlipVertY = flipVertY ? (byte)1 : (byte)0,
                AllowDiscreteSets0To3 = 0,
                Reserved0 = enablePointSize ? MetalRhiNative.ShaderFlagEnablePointSize : (byte)0,
            };
            return MetalRhiNative.StageCacheProbe(_device, ref vsDesc, out firstVbSlot) == (int)RbxMetalStatus.Ok;
        }
    }

    private unsafe bool TryProbeFragmentStageCached(ReadOnlySpan<byte> fsSpirv)
    {
        fixed (byte* fsPtr = fsSpirv)
        fixed (byte* entryPtr = MainEntryUtf8)
        {
            var fsDesc = new RbxMetalShaderCompileDesc
            {
                SpirvBytes = (nint)fsPtr,
                EntryPoint = (nint)entryPtr,
                SpecConstIds = nint.Zero,
                SpecConstValues = nint.Zero,
                SpirvByteLength = (uint)fsSpirv.Length,
                Stage = (uint)RbxMetalShaderStage.Fragment,
                SpecConstCount = 0,
                PreciseMath = _preciseMath ? (byte)1 : (byte)0,
                FlipVertY = 0,
                AllowDiscreteSets0To3 = 0,
                Reserved0 = 0,
            };
            return MetalRhiNative.StageCacheProbe(_device, ref fsDesc, out _) == (int)RbxMetalStatus.Ok;
        }
    }

    private unsafe bool TryProbeArchivedRenderDesc(
        ReadOnlySpan<byte> vsSpirv,
        ReadOnlySpan<byte> fsSpirv,
        bool hasFs,
        ref RbxMetalRenderPipelineDesc psoDesc,
        bool flipVertY,
        bool enablePointSize)
    {
        fixed (byte* vsPtr = vsSpirv)
        fixed (byte* entryPtr = MainEntryUtf8)
        {
            var vsDesc = new RbxMetalShaderCompileDesc
            {
                SpirvBytes = (nint)vsPtr,
                EntryPoint = (nint)entryPtr,
                SpecConstIds = nint.Zero,
                SpecConstValues = nint.Zero,
                SpirvByteLength = (uint)vsSpirv.Length,
                Stage = (uint)RbxMetalShaderStage.Vertex,
                SpecConstCount = 0,
                PreciseMath = _preciseMath ? (byte)1 : (byte)0,
                FlipVertY = flipVertY ? (byte)1 : (byte)0,
                AllowDiscreteSets0To3 = 0,
                Reserved0 = enablePointSize ? MetalRhiNative.ShaderFlagEnablePointSize : (byte)0,
            };
            if (hasFs)
            {
                fixed (byte* fsPtr = fsSpirv)
                {
                    var fsDesc = new RbxMetalShaderCompileDesc
                    {
                        SpirvBytes = (nint)fsPtr,
                        EntryPoint = (nint)entryPtr,
                        SpecConstIds = nint.Zero,
                        SpecConstValues = nint.Zero,
                        SpirvByteLength = (uint)fsSpirv.Length,
                        Stage = (uint)RbxMetalShaderStage.Fragment,
                        SpecConstCount = 0,
                        PreciseMath = _preciseMath ? (byte)1 : (byte)0,
                        FlipVertY = 0,
                        AllowDiscreteSets0To3 = 0,
                        Reserved0 = 0,
                    };
                    return MetalRhiNative.ArchiveProbeRender(
                               _device,
                               _shaderCache.NativeHandle,
                               ref vsDesc,
                               &fsDesc,
                               ref psoDesc,
                               out byte inArchive) == (int)RbxMetalStatus.Ok &&
                           inArchive != 0;
                }
            }
            return MetalRhiNative.ArchiveProbeRender(
                       _device,
                       _shaderCache.NativeHandle,
                       ref vsDesc,
                       null,
                       ref psoDesc,
                       out byte inArchiveNoFs) == (int)RbxMetalStatus.Ok &&
                   inArchiveNoFs != 0;
        }
    }

    private unsafe bool TryProbeArchivedRenderStage(
        ReadOnlySpan<byte> vsSpirv,
        ReadOnlySpan<byte> fsSpirv,
        bool hasFs,
        in ProgramPipelineState st,
        bool flipVertY,
        uint firstVbSlot)
    {
        RbxMetalRenderPipelineDesc psoDesc = BuildPipelineDescFromProgramState(in st, firstVbSlot);
        psoDesc.BinaryArchive = _shaderCache.NativeHandle;
        psoDesc.ArchiveOnlyFastLookup = 1;

        fixed (byte* vsPtr = vsSpirv)
        fixed (byte* entryPtr = MainEntryUtf8)
        {
            var vsDesc = new RbxMetalShaderCompileDesc
            {
                SpirvBytes = (nint)vsPtr,
                EntryPoint = (nint)entryPtr,
                SpecConstIds = nint.Zero,
                SpecConstValues = nint.Zero,
                SpirvByteLength = (uint)vsSpirv.Length,
                Stage = (uint)RbxMetalShaderStage.Vertex,
                SpecConstCount = 0,
                PreciseMath = _preciseMath ? (byte)1 : (byte)0,
                FlipVertY = flipVertY ? (byte)1 : (byte)0,
                AllowDiscreteSets0To3 = 0,
                Reserved0 = 0,
            };

            if (hasFs)
            {
                fixed (byte* fsPtr = fsSpirv)
                {
                    var fsDesc = new RbxMetalShaderCompileDesc
                    {
                        SpirvBytes = (nint)fsPtr,
                        EntryPoint = (nint)entryPtr,
                        SpecConstIds = nint.Zero,
                        SpecConstValues = nint.Zero,
                        SpirvByteLength = (uint)fsSpirv.Length,
                        Stage = (uint)RbxMetalShaderStage.Fragment,
                        SpecConstCount = 0,
                        PreciseMath = _preciseMath ? (byte)1 : (byte)0,
                        FlipVertY = 0,
                        AllowDiscreteSets0To3 = 0,
                        Reserved0 = 0,
                    };
                    return MetalRhiNative.ArchiveProbeRender(
                               _device,
                               _shaderCache.NativeHandle,
                               ref vsDesc,
                               &fsDesc,
                               ref psoDesc,
                               out byte inArchive) == (int)RbxMetalStatus.Ok &&
                           inArchive != 0;
                }
            }

            return MetalRhiNative.ArchiveProbeRender(
                       _device,
                       _shaderCache.NativeHandle,
                       ref vsDesc,
                       null,
                       ref psoDesc,
                       out byte inArchiveNoFs) == (int)RbxMetalStatus.Ok &&
                   inArchiveNoFs != 0;
        }
    }

    private unsafe bool RunAotArchivePreload()
    {
        if (Volatile.Read(ref _disposed) != 0 ||
            Volatile.Read(ref _nativeReady) != 0 ||
            Volatile.Read(ref _everBound) != 0 ||
            Volatile.Read(ref _compileClaimed) != 0 ||
            _isCompute ||
            _shaderCache == null ||
            _shaderCache.NativeHandle == 0 ||
            (_shaderCache.IsAotRetainedFull && _shaderCache.IsAotStageOnlyRetainedFull))
        {
            return false;
        }

        int avail = HostMemoryBudget.DeviceAvailablePercent;
        int minAvail = HostMemoryBudget.AvailableBytes >= 1024UL * 1024UL * 1024UL ? 5 : 8;
        if (avail >= 0 && avail < minAvail)
        {
            return false;
        }

        DeferredStageRef[] stages = _deferredStages;
        if (stages == null || stages.Length == 0)
        {
            return false;
        }

        DeferredStageRef? vsRef = null;
        DeferredStageRef? fsRef = null;
        for (int i = 0; i < stages.Length; i++)
        {
            if (stages[i].Stage == ShaderStage.Vertex) vsRef = stages[i];
            else if (stages[i].Stage == ShaderStage.Fragment) fsRef = stages[i];
        }
        if (!vsRef.HasValue) return false;

        // Zero-I/O gate before touching stages_v2.bin on SSD: eliminate 85-95% of uncached _aotQueue
        // misses in nanoseconds via the in-memory .sidx (compileFlags, spirvSize) table and per-stage
        // probe memoization so 15,000+ unarchived programs never cause boot/menu SSD+hashing freezes.
        var vsEntry = vsRef.Value.Entry;
        uint vsRawLen = (uint)Math.Max(0, vsEntry.RawLength);
        int probeGen = _shaderCache.StageCompiledGen;
        Span<bool> vsProbed = stackalloc bool[4];
        Span<bool> vsCached = stackalloc bool[4];
        Span<uint> vsFirstVb = stackalloc uint[4];

        MetalShaderCache.ObservedPsoEntry[] manifestEntries = null;
        bool hasManifest = _hasStagePairKey && !_shaderCache.IsAotRetainedFull &&
                           _shaderCache.TryGetObservedPsos(_stagePairKey, out manifestEntries, out _);

        int idxNoPtTrue = GetVertexVariantIndex(enablePointSize: false, flipVertY: true);
        int idxNoPtFalse = GetVertexVariantIndex(enablePointSize: false, flipVertY: false);

        Span<bool> vsCandidate = stackalloc bool[4];
        vsCandidate[idxNoPtTrue] = true;
        vsCandidate[idxNoPtFalse] = true;
        if (hasManifest && manifestEntries != null)
        {
            for (int mi = 0; mi < manifestEntries.Length; mi++)
            {
                var me = manifestEntries[mi];
                int vIdx = GetVertexVariantIndex(me.EnablePointSize != 0, me.FlipVertY != 0);
                vsCandidate[vIdx] = true;
            }
        }

        bool anyVsPossible = false;
        for (int vi = 0; vi < 4; vi++)
        {
            if (!vsCandidate[vi]) continue;
            bool vPoint = (vi & 1) != 0;
            bool vFlip = (vi & 2) == 0;
            if (!_shaderCache.MayHaveDiskStageVariant(RbxMetalShaderStage.Vertex, vsRawLen, _preciseMath, vFlip, vPoint))
            {
                vsProbed[vi] = true;
                vsCached[vi] = false;
                continue;
            }
            if (_preciseMath && vsEntry.TryGetCachedVertexProbe(vi, probeGen, out bool cachedHit, out uint cachedVb))
            {
                vsProbed[vi] = true;
                vsCached[vi] = cachedHit;
                vsFirstVb[vi] = cachedVb;
                if (cachedHit) anyVsPossible = true;
                continue;
            }
            anyVsPossible = true;
        }
        if (!anyVsPossible)
        {
            return false;
        }

        if (fsRef.HasValue)
        {
            var fsEntry = fsRef.Value.Entry;
            uint fsRawLen = (uint)Math.Max(0, fsEntry.RawLength);
            if (!_shaderCache.MayHaveDiskStageVariant(RbxMetalShaderStage.Fragment, fsRawLen, _preciseMath, false, false))
            {
                return false;
            }
            if (_preciseMath && fsEntry.TryGetCachedFragmentProbe(probeGen, out bool fsCachedHit) && !fsCachedHit)
            {
                return false;
            }
        }

        if (!_shaderCache.StagePool.TryRentStageBytes(vsEntry, out StageBytesLease vsLease))
        {
            return false;
        }

        StageBytesLease fsLease = default;
        try
        {
            // Confirm StageDiskCache hits for remaining unprobed size-matching VS variants before
            // reading FS from SSD or invoking MTL4Compiler.
            ReadOnlySpan<byte> vsSpan = vsLease.Span;

            bool anyVsCached = false;
            if (hasManifest && manifestEntries != null)
            {
                for (int mi = 0; mi < manifestEntries.Length; mi++)
                {
                    var me = manifestEntries[mi];
                    bool mFlip = me.FlipVertY != 0;
                    bool mPoint = me.EnablePointSize != 0;
                    int vIdx = GetVertexVariantIndex(mPoint, mFlip);
                    if (!vsProbed[vIdx])
                    {
                        vsProbed[vIdx] = true;
                        vsCached[vIdx] = TryProbeVertexStageCached(vsSpan, mFlip, out vsFirstVb[vIdx], enablePointSize: mPoint);
                        if (_preciseMath) vsEntry.RecordVertexProbe(vIdx, probeGen, vsCached[vIdx], vsFirstVb[vIdx]);
                    }
                    if (vsCached[vIdx]) anyVsCached = true;
                }
            }
            if (!anyVsCached)
            {
                if (!vsProbed[idxNoPtTrue])
                {
                    vsProbed[idxNoPtTrue] = true;
                    vsCached[idxNoPtTrue] = TryProbeVertexStageCached(vsSpan, flipVertY: true, out vsFirstVb[idxNoPtTrue]);
                    if (_preciseMath) vsEntry.RecordVertexProbe(idxNoPtTrue, probeGen, vsCached[idxNoPtTrue], vsFirstVb[idxNoPtTrue]);
                }
                if (!vsCached[idxNoPtTrue])
                {
                    if (!vsProbed[idxNoPtFalse])
                    {
                        vsProbed[idxNoPtFalse] = true;
                        vsCached[idxNoPtFalse] = TryProbeVertexStageCached(vsSpan, flipVertY: false, out vsFirstVb[idxNoPtFalse]);
                        if (_preciseMath) vsEntry.RecordVertexProbe(idxNoPtFalse, probeGen, vsCached[idxNoPtFalse], vsFirstVb[idxNoPtFalse]);
                    }
                    if (!vsCached[idxNoPtFalse])
                    {
                        return false;
                    }
                }
            }

            if (fsRef.HasValue &&
                !_shaderCache.StagePool.TryRentStageBytes(fsRef.Value.Entry, out fsLease))
            {
                return false;
            }

            ReadOnlySpan<byte> fsSpan = fsRef.HasValue ? fsLease.Span : ReadOnlySpan<byte>.Empty;
            bool archiveMatched = false;
            bool matchedFlipVertY = vsCached[idxNoPtTrue];
            bool matchedPointSize = false;
            ProgramPipelineState st = default;
            List<MetalShaderCache.ObservedPsoEntry> matchedManifestEntries = null;
            if (hasManifest && manifestEntries != null)
            {
                for (int mi = 0; mi < manifestEntries.Length; mi++)
                {
                    var me = manifestEntries[mi];
                    bool mFlip = me.FlipVertY != 0;
                    bool mPoint = me.EnablePointSize != 0;
                    int vIdx = GetVertexVariantIndex(mPoint, mFlip);
                    if (!vsCached[vIdx]) continue;
                    RbxMetalRenderPipelineDesc mDesc = me.ToDesc(_shaderCache.NativeHandle);
                    if (TryProbeArchivedRenderDesc(vsSpan, fsSpan, fsRef.HasValue, ref mDesc, mFlip, mPoint))
                    {
                        matchedManifestEntries ??= new List<MetalShaderCache.ObservedPsoEntry>(manifestEntries.Length);
                        matchedManifestEntries.Add(me);
                    }
                }
                if (matchedManifestEntries != null && matchedManifestEntries.Count > 0)
                {
                    matchedFlipVertY = matchedManifestEntries[0].FlipVertY != 0;
                    matchedPointSize = matchedManifestEntries[0].EnablePointSize != 0;
                    archiveMatched = true;
                }
            }
            if (!archiveMatched && _info.State.HasValue && !_shaderCache.IsAotRetainedFull)
            {
                st = _info.State.Value;
                if (!vsProbed[idxNoPtTrue])
                {
                    vsProbed[idxNoPtTrue] = true;
                    vsCached[idxNoPtTrue] = TryProbeVertexStageCached(vsSpan, flipVertY: true, out vsFirstVb[idxNoPtTrue]);
                    if (_preciseMath) vsEntry.RecordVertexProbe(idxNoPtTrue, probeGen, vsCached[idxNoPtTrue], vsFirstVb[idxNoPtTrue]);
                }
                if (vsCached[idxNoPtTrue] && TryProbeArchivedRenderStage(vsSpan, fsSpan, fsRef.HasValue, in st, flipVertY: true, vsFirstVb[idxNoPtTrue]))
                {
                    matchedFlipVertY = true;
                    matchedPointSize = false;
                    archiveMatched = true;
                }
                else
                {
                    if (!vsProbed[idxNoPtFalse])
                    {
                        vsProbed[idxNoPtFalse] = true;
                        vsCached[idxNoPtFalse] = TryProbeVertexStageCached(vsSpan, flipVertY: false, out vsFirstVb[idxNoPtFalse]);
                        if (_preciseMath) vsEntry.RecordVertexProbe(idxNoPtFalse, probeGen, vsCached[idxNoPtFalse], vsFirstVb[idxNoPtFalse]);
                    }
                    if (vsCached[idxNoPtFalse] && TryProbeArchivedRenderStage(vsSpan, fsSpan, fsRef.HasValue, in st, flipVertY: false, vsFirstVb[idxNoPtFalse]))
                    {
                        matchedFlipVertY = false;
                        matchedPointSize = false;
                        archiveMatched = true;
                    }
                }
            }

            if (!archiveMatched)
            {
                // Pass 2 fallback: the program's single cached ProgramPipelineState missed the archive
                // (e.g., runtime draws use a different blend/RT/vertex state than first discovery),
                // but BOTH VS and FS already exist in StageDiskCache from a prior session. Enqueue
                // low-priority MTLLibrary hydration (zero SPIRV-Cross) so combat DrawIndexed hits the
                // archived PSO in <0.5 ms instead of stalling 50-150 ms compiling VS+FS on RenderThread.
                if (!_shaderCache.IsAotStageOnlyRetainedFull &&
                    (avail < 0 || avail >= 9))
                {
                    bool fsReady = !fsRef.HasValue;
                    if (!fsReady)
                    {
                        var fsEntry = fsRef.Value.Entry;
                        if (!_preciseMath || !fsEntry.TryGetCachedFragmentProbe(probeGen, out fsReady))
                        {
                            fsReady = TryProbeFragmentStageCached(fsSpan);
                            if (_preciseMath) fsEntry.RecordFragmentProbe(probeGen, fsReady);
                        }
                    }
                    if (fsReady)
                    {
                        if (!vsProbed[idxNoPtTrue])
                        {
                            vsProbed[idxNoPtTrue] = true;
                            vsCached[idxNoPtTrue] = TryProbeVertexStageCached(vsSpan, flipVertY: true, out vsFirstVb[idxNoPtTrue]);
                            if (_preciseMath) vsEntry.RecordVertexProbe(idxNoPtTrue, probeGen, vsCached[idxNoPtTrue], vsFirstVb[idxNoPtTrue]);
                        }
                        if (vsCached[idxNoPtTrue] || vsCached[idxNoPtFalse])
                        {
                            bool stageFlip = vsCached[idxNoPtTrue];
                            _scheduler.EnqueueAotStage(() => RunAotStageOnlyHydrate(stageFlip));
                        }
                    }
                }
                return false;
            }

            // Confirmed Metal 4 archive hit: hydrate MTLLibrary (from SSD MSL, zero SPIRV-Cross)
            // and look up the archived PSO outside _compileSync so QOS_CLASS_UTILITY never
            // priority-inverts RenderThread, then hold _compileSync only for the 1 us swap.
            ulong[] vsHandles = new ulong[4];
            RbxMetalShaderBinding[][] vsBindingsArr = new RbxMetalShaderBinding[4][];
            uint[] vsFirstVbArr = new uint[4];
            bool[] vsNeedsSizesArr = new bool[4];
            bool[] vsCompiledTried = new bool[4];
            int initVsIdx = GetVertexVariantIndex(enablePointSize: matchedPointSize, flipVertY: matchedFlipVertY);
            ulong fsHandle = 0;
            ulong pso = 0;
            bool retained = false;
            try
            {
                if (Volatile.Read(ref _disposed) != 0 ||
                    Volatile.Read(ref _nativeReady) != 0 ||
                    Volatile.Read(ref _everBound) != 0 ||
                    Volatile.Read(ref _compileClaimed) != 0 ||
                    _shaderCache.IsAotRetainedFull)
                {
                    return false;
                }

                vsCompiledTried[initVsIdx] = true;
                if (!CompileSingleStage(
                        vsSpan,
                        RbxMetalShaderStage.Vertex,
                        enablePointSize: matchedPointSize,
                        flipVertY: matchedFlipVertY,
                        out vsHandles[initVsIdx],
                        out vsBindingsArr[initVsIdx],
                        out vsFirstVbArr[initVsIdx],
                        out vsNeedsSizesArr[initVsIdx],
                        out _) || vsHandles[initVsIdx] == 0)
                {
                    return true;
                }

                if (Volatile.Read(ref _disposed) != 0 ||
                    Volatile.Read(ref _nativeReady) != 0 ||
                    Volatile.Read(ref _compileClaimed) != 0 ||
                    _shaderCache.IsAotRetainedFull)
                {
                    return true;
                }

                RbxMetalShaderBinding[] fsBindings = Array.Empty<RbxMetalShaderBinding>();
                bool fsNeedsSizes = false;
                if (fsRef.HasValue)
                {
                    if (!CompileSingleStage(
                            fsSpan,
                            RbxMetalShaderStage.Fragment,
                            enablePointSize: false,
                            flipVertY: false,
                            out fsHandle,
                            out fsBindings,
                            out _,
                            out fsNeedsSizes,
                            out _) || fsHandle == 0)
                    {
                        return true;
                    }
                }

                if (Volatile.Read(ref _disposed) != 0 ||
                    Volatile.Read(ref _nativeReady) != 0 ||
                    Volatile.Read(ref _compileClaimed) != 0 ||
                    _shaderCache.IsAotRetainedFull)
                {
                    return true;
                }

                RbxMetalRenderPipelineDesc desc;
                GraphicsPipelineKey key;
                if (matchedManifestEntries != null && matchedManifestEntries.Count > 0)
                {
                    var me0 = matchedManifestEntries[0];
                    desc = me0.ToDesc(_shaderCache.NativeHandle);
                    desc.VertexShader = vsHandles[initVsIdx];
                    desc.FragmentShader = fsHandle;
                    desc.ArchiveOnlyFastLookup = 1;
                    key = BuildKeyFromDescAndClass(in desc, (RbxMetalTopologyClass)me0.TopologyClass, flipVertY: matchedFlipVertY, isMetal4: _shaderCache.IsMetal4);
                }
                else
                {
                    desc = BuildPipelineDescFromProgramState(in st, vsFirstVbArr[initVsIdx]);
                    desc.VertexShader = vsHandles[initVsIdx];
                    desc.FragmentShader = fsHandle;
                    desc.BinaryArchive = _shaderCache.NativeHandle;
                    desc.ArchiveOnlyFastLookup = 1;
                    key = BuildKeyFromDesc(in desc, st.Topology, flipVertY: matchedFlipVertY, isMetal4: _shaderCache.IsMetal4);
                }

                List<(GraphicsPipelineKey Key, ulong Handle)> extraPsos = null;
                if (MetalRhiNative.RenderPipelineCreate(_device, ref desc, out pso, null, 0) == (int)RbxMetalStatus.Ok && pso != 0)
                {
                    if (matchedManifestEntries != null && matchedManifestEntries.Count > 1 &&
                        Volatile.Read(ref _disposed) == 0 &&
                        Volatile.Read(ref _nativeReady) == 0 &&
                        Volatile.Read(ref _compileClaimed) == 0)
                    {
                        // Pre-create remaining observed PSOs (including opposite FlipVertY and EnablePointSize
                        // particle variants recorded in the manifest) BEFORE publishing _nativeReady=1.
                        extraPsos = new List<(GraphicsPipelineKey, ulong)>(matchedManifestEntries.Count - 1);
                        for (int mi = 1; mi < matchedManifestEntries.Count; mi++)
                        {
                            var me = matchedManifestEntries[mi];
                            bool meFlip = me.FlipVertY != 0;
                            bool mePoint = me.EnablePointSize != 0;
                            if (Volatile.Read(ref _disposed) != 0 || Volatile.Read(ref _nativeReady) != 0) break;
                            int vIdx = GetVertexVariantIndex(enablePointSize: mePoint, flipVertY: meFlip);
                            if (!vsCompiledTried[vIdx])
                            {
                                vsCompiledTried[vIdx] = true;
                                if (!CompileSingleStage(
                                        vsSpan,
                                        RbxMetalShaderStage.Vertex,
                                        enablePointSize: mePoint,
                                        flipVertY: meFlip,
                                        out vsHandles[vIdx],
                                        out vsBindingsArr[vIdx],
                                        out vsFirstVbArr[vIdx],
                                        out vsNeedsSizesArr[vIdx],
                                        out _))
                                {
                                    vsHandles[vIdx] = 0;
                                }
                            }
                            ulong useVs = vsHandles[vIdx];
                            if (useVs == 0) continue;
                            RbxMetalRenderPipelineDesc extraDesc = me.ToDesc(_shaderCache.NativeHandle);
                            extraDesc.VertexShader = useVs;
                            extraDesc.FragmentShader = fsHandle;
                            extraDesc.ArchiveOnlyFastLookup = 1;
                            GraphicsPipelineKey extraKey = BuildKeyFromDescAndClass(in extraDesc, (RbxMetalTopologyClass)me.TopologyClass, flipVertY: meFlip, isMetal4: _shaderCache.IsMetal4);
                            if (extraKey.Equals(key)) continue;
                            bool dup = false;
                            for (int ei = 0; ei < extraPsos.Count; ei++)
                            {
                                if (extraPsos[ei].Key.Equals(extraKey)) { dup = true; break; }
                            }
                            if (dup) continue;
                            if (MetalRhiNative.RenderPipelineCreate(_device, ref extraDesc, out ulong extraPso, null, 0) == (int)RbxMetalStatus.Ok &&
                                extraPso != 0)
                            {
                                extraPsos.Add((extraKey, extraPso));
                            }
                        }
                    }
                    if (_shaderCache.StagePool.IsDiskBacked &&
                        Volatile.Read(ref _disposed) == 0 &&
                        Volatile.Read(ref _nativeReady) == 0 &&
                        Volatile.Read(ref _compileClaimed) == 0 &&
                        _shaderCache.TryReserveAotRetainedSlot())
                    {
                        lock (_compileSync)
                        {
                            if (Volatile.Read(ref _disposed) == 0 &&
                                Volatile.Read(ref _nativeReady) == 0 &&
                                _deferredStages != null &&
                                Interlocked.CompareExchange(ref _compileClaimed, 1, 0) == 0)
                            {
                                for (int vi = 0; vi < 4; vi++)
                                {
                                    if (vsHandles[vi] == 0) continue;
                                    PrepareBindingLayout(vsBindingsArr[vi], out uint vSetsMask, out uint vTboSetsMask, out int[] vSetOffsets);
                                    _vertexVariantBindings[vi] = vsBindingsArr[vi];
                                    _vertexVariantSetsMasks[vi] = vSetsMask;
                                    _vertexVariantTboSetsMasks[vi] = vTboSetsMask;
                                    _vertexVariantSetOffsets[vi] = vSetOffsets;
                                    _vertexVariantFirstVbSlots[vi] = vsFirstVbArr[vi];
                                    _vertexVariantNeedsSizes[vi] = vsNeedsSizesArr[vi];
                                    Volatile.Write(ref _vertexVariantHandles[vi], vsHandles[vi]);
                                    Volatile.Write(ref _vertexVariantAttempted[vi], 1);
                                }
                                Volatile.Write(ref _initialVertexVariantIdx, initVsIdx);
                                _vertexDeclaresPointSize = vsRef.Value.Entry.DeclaresPointSize;
                                _vertexStageKey = vsRef.Value.Key;
                                _vertexStageEntry = vsRef.Value.Entry;
                                _vertexStageOwnedSeparately = false;
                                PrepareBindingLayout(fsBindings, out uint fsSetsMask, out uint fsTboSetsMask, out int[] fsSetOffsets);
                                _fragmentShaderHandle = fsHandle;
                                _fragmentBindings = fsBindings;
                                _fragmentSetsMask = fsSetsMask;
                                _fragmentTboSetsMask = fsTboSetsMask;
                                _fragmentSetOffsets = fsSetOffsets;
                                _needsFragmentBufferSizes = fsNeedsSizes;
                                var psos = GetOrCreateGraphicsPipelines();
                                psos[key] = pso;
                                if (extraPsos != null)
                                {
                                    for (int ei = 0; ei < extraPsos.Count; ei++)
                                    {
                                        var ep = extraPsos[ei];
                                        if (!psos.TryAdd(ep.Key, ep.Handle))
                                        {
                                            MetalRhiNative.PipelineDestroy(_device, ep.Handle);
                                        }
                                    }
                                    extraPsos.Clear();
                                }
                                Volatile.Read(ref _failedGraphicsPipelines)?.Clear();
                                Volatile.Read(ref _archiveMissedPipelines)?.Clear();
                                Volatile.Write(ref _aotRetainedSlotHeld, 1);
                                Volatile.Write(ref _nativeReady, 1);
                                SignalWaiters();
                                retained = true;
                            }
                        }
                        if (!retained)
                        {
                            _shaderCache.ReleaseAotRetainedSlot();
                        }
                    }
                }
                if (!retained && extraPsos != null)
                {
                    for (int ei = 0; ei < extraPsos.Count; ei++)
                    {
                        if (extraPsos[ei].Handle != 0) MetalRhiNative.PipelineDestroy(_device, extraPsos[ei].Handle);
                    }
                }
                return true;
            }
            catch
            {
                return true;
            }
            finally
            {
                if (!retained)
                {
                    if (pso != 0) MetalRhiNative.PipelineDestroy(_device, pso);
                    if (fsHandle != 0) MetalRhiNative.ShaderDestroy(_device, fsHandle);
                    for (int vi = 0; vi < 4; vi++)
                    {
                        if (vsHandles[vi] != 0) MetalRhiNative.ShaderDestroy(_device, vsHandles[vi]);
                    }
                }
            }
        }
        catch
        {
            return false;
        }
        finally
        {
            fsLease.Dispose();
            vsLease.Dispose();
        }
    }

    private bool RunAotStageOnlyHydrate(bool flipVertY)
    {
        bool gameplay = _isGameplayActive?.Invoke() == true;
        if (Volatile.Read(ref _disposed) != 0 ||
            Volatile.Read(ref _nativeReady) != 0 ||
            Volatile.Read(ref _everBound) != 0 ||
            Volatile.Read(ref _compileClaimed) != 0 ||
            (gameplay && !_scheduler.CanRunMenuStageAot()) ||
            _isCompute ||
            _shaderCache == null ||
            !_shaderCache.StagePool.IsDiskBacked ||
            _shaderCache.IsAotStageOnlyRetainedFull)
        {
            return false;
        }

        int avail = HostMemoryBudget.DeviceAvailablePercent;
        int minAvail = gameplay ? 14 : 9;
        if (avail >= 0 && avail < minAvail)
        {
            return false;
        }

        DeferredStageRef[] stages = _deferredStages;
        if (stages == null || stages.Length == 0)
        {
            return false;
        }

        DeferredStageRef? vsRef = null;
        DeferredStageRef? fsRef = null;
        for (int i = 0; i < stages.Length; i++)
        {
            if (stages[i].Stage == ShaderStage.Vertex) vsRef = stages[i];
            else if (stages[i].Stage == ShaderStage.Fragment) fsRef = stages[i];
        }
        if (!vsRef.HasValue) return false;

        if (!_shaderCache.StagePool.TryRentStageBytes(vsRef.Value.Entry, out StageBytesLease vsLease))
        {
            return false;
        }

        StageBytesLease fsLease = default;
        try
        {
            if (fsRef.HasValue &&
                !_shaderCache.StagePool.TryRentStageBytes(fsRef.Value.Entry, out fsLease))
            {
                return false;
            }

            ReadOnlySpan<byte> vsSpan = vsLease.Span;
            ReadOnlySpan<byte> fsSpan = fsRef.HasValue ? fsLease.Span : ReadOnlySpan<byte>.Empty;

            ulong vsHandle = 0;
            ulong fsHandle = 0;
            bool retained = false;
            try
            {
                if (Volatile.Read(ref _disposed) != 0 ||
                    Volatile.Read(ref _nativeReady) != 0 ||
                    Volatile.Read(ref _everBound) != 0 ||
                    Volatile.Read(ref _compileClaimed) != 0 ||
                    _shaderCache.IsAotStageOnlyRetainedFull)
                {
                    return false;
                }

                if (!CompileSingleStage(
                        vsSpan,
                        RbxMetalShaderStage.Vertex,
                        enablePointSize: false,
                        flipVertY: flipVertY,
                        out vsHandle,
                        out RbxMetalShaderBinding[] vsBindings,
                        out uint firstVb,
                        out bool vsNeedsSizes,
                        out _) || vsHandle == 0)
                {
                    return true;
                }

                if (Volatile.Read(ref _disposed) != 0 ||
                    Volatile.Read(ref _nativeReady) != 0 ||
                    Volatile.Read(ref _compileClaimed) != 0 ||
                    _shaderCache.IsAotStageOnlyRetainedFull)
                {
                    return true;
                }

                RbxMetalShaderBinding[] fsBindings = Array.Empty<RbxMetalShaderBinding>();
                bool fsNeedsSizes = false;
                if (fsRef.HasValue)
                {
                    if (!CompileSingleStage(
                            fsSpan,
                            RbxMetalShaderStage.Fragment,
                            enablePointSize: false,
                            flipVertY: false,
                            out fsHandle,
                            out fsBindings,
                            out _,
                            out fsNeedsSizes,
                            out _) || fsHandle == 0)
                    {
                        return true;
                    }
                }

                if (Volatile.Read(ref _disposed) == 0 &&
                    Volatile.Read(ref _nativeReady) == 0 &&
                    Volatile.Read(ref _compileClaimed) == 0 &&
                    _shaderCache.TryReserveAotStageOnlyRetainedSlot())
                {
                    lock (_compileSync)
                    {
                        if (Volatile.Read(ref _disposed) == 0 &&
                            Volatile.Read(ref _nativeReady) == 0 &&
                            _deferredStages != null &&
                            Interlocked.CompareExchange(ref _compileClaimed, 1, 0) == 0)
                        {
                            int initVsIdx = GetVertexVariantIndex(enablePointSize: false, flipVertY: flipVertY);
                            PrepareBindingLayout(vsBindings, out uint vsSetsMask, out uint vsTboSetsMask, out int[] vsSetOffsets);
                            _vertexVariantBindings[initVsIdx] = vsBindings;
                            _vertexVariantSetsMasks[initVsIdx] = vsSetsMask;
                            _vertexVariantTboSetsMasks[initVsIdx] = vsTboSetsMask;
                            _vertexVariantSetOffsets[initVsIdx] = vsSetOffsets;
                            _vertexVariantFirstVbSlots[initVsIdx] = firstVb;
                            _vertexVariantNeedsSizes[initVsIdx] = vsNeedsSizes;
                            Volatile.Write(ref _initialVertexVariantIdx, initVsIdx);
                            Volatile.Write(ref _vertexVariantHandles[initVsIdx], vsHandle);
                            Volatile.Write(ref _vertexVariantAttempted[initVsIdx], 1);
                            _vertexDeclaresPointSize = vsRef.Value.Entry.DeclaresPointSize;
                            _vertexStageKey = vsRef.Value.Key;
                            _vertexStageEntry = vsRef.Value.Entry;
                            _vertexStageOwnedSeparately = false;
                            PrepareBindingLayout(fsBindings, out uint fsSetsMask, out uint fsTboSetsMask, out int[] fsSetOffsets);
                            _fragmentShaderHandle = fsHandle;
                            _fragmentBindings = fsBindings;
                            _fragmentSetsMask = fsSetsMask;
                            _fragmentTboSetsMask = fsTboSetsMask;
                            _fragmentSetOffsets = fsSetOffsets;
                            _needsFragmentBufferSizes = fsNeedsSizes;
                            Volatile.Read(ref _failedGraphicsPipelines)?.Clear();
                            Volatile.Read(ref _archiveMissedPipelines)?.Clear();
                            Volatile.Write(ref _aotStageOnlyRetainedSlotHeld, 1);
                            Volatile.Write(ref _nativeReady, 1);
                            SignalWaiters();
                            retained = true;
                        }
                    }
                    if (!retained)
                    {
                        _shaderCache.ReleaseAotStageOnlyRetainedSlot();
                    }
                }
                return true;
            }
            catch
            {
                return true;
            }
            finally
            {
                if (!retained)
                {
                    if (fsHandle != 0) MetalRhiNative.ShaderDestroy(_device, fsHandle);
                    if (vsHandle != 0) MetalRhiNative.ShaderDestroy(_device, vsHandle);
                }
            }
        }
        catch
        {
            return false;
        }
        finally
        {
            fsLease.Dispose();
            vsLease.Dispose();
        }
    }

    internal bool TryEvictColdNativeResources(
        long currentFrame,
        long minIdleFrames,
        long nowMs = 0,
        long minIdleMs = 0,
        long bootAgeMs = 0)
    {
        bool IsColdIdle()
        {
            if (minIdleMs > 0 && nowMs > 0)
            {
                long lastMs = Volatile.Read(ref _lastUsedMs);
                return lastMs > 0 ? (nowMs - lastMs) >= minIdleMs : bootAgeMs >= minIdleMs;
            }
            return (currentFrame - Volatile.Read(ref _lastUsedFrame)) >= minIdleFrames;
        }

        var pendingCheck = Volatile.Read(ref _pendingGraphicsPipelines);
        if (!_isDeferredCache ||
            _deferredStages == null ||
            Volatile.Read(ref _nativeReady) == 0 ||
            Volatile.Read(ref _disposed) != 0 ||
            !IsColdIdle() ||
            (pendingCheck != null && !pendingCheck.IsEmpty))
        {
            return false;
        }

        if (!Monitor.TryEnter(_compileSync))
        {
            return false;
        }
        try
        {
            pendingCheck = Volatile.Read(ref _pendingGraphicsPipelines);
            if (!_isDeferredCache ||
                _deferredStages == null ||
                Volatile.Read(ref _nativeReady) == 0 ||
                Volatile.Read(ref _disposed) != 0 ||
                !IsColdIdle() ||
                (pendingCheck != null && !pendingCheck.IsEmpty))
            {
                return false;
            }

            if (!_isCompute)
            {
                for (int i = 0; i < 4; i++)
                {
                    if (Volatile.Read(ref _vertexVariantQueued[i]) != 0 &&
                        Volatile.Read(ref _vertexVariantAttempted[i]) == 0)
                    {
                        return false;
                    }
                }
            }

            Volatile.Write(ref _nativeReady, 0);
            Volatile.Write(ref _lastPsoHandle, 0);
            Volatile.Read(ref _failedGraphicsPipelines)?.Clear();
            Volatile.Read(ref _archiveMissedPipelines)?.Clear();

            if (_isCompute)
            {
                ulong cPso = Interlocked.Exchange(ref _computePipelineHandle, 0);
                if (cPso != 0) MetalRhiNative.PipelineDestroy(_device, cPso);
                ulong cs = Interlocked.Exchange(ref _computeShaderHandle, 0);
                if (cs != 0) MetalRhiNative.ShaderDestroy(_device, cs);
                _computeBindings = Array.Empty<RbxMetalShaderBinding>();
                _computeSetsMask = 0u;
                _computeTboSetsMask = 0u;
                _computeSetOffsets = EmptySetOffsets;
                _needsComputeBufferSizes = false;
                _hasComputeStorageWrite = false;
            }
            else
            {
                var evictPsos = Volatile.Read(ref _graphicsPipelines);
                if (evictPsos != null)
                {
                    foreach (ulong pso in evictPsos.Values)
                    {
                        if (pso != 0) MetalRhiNative.PipelineDestroy(_device, pso);
                    }
                    evictPsos.Clear();
                }

                for (int i = 0; i < _vertexVariantHandles.Length; i++)
                {
                    ulong vs = Interlocked.Exchange(ref _vertexVariantHandles[i], 0);
                    if (vs != 0) MetalRhiNative.ShaderDestroy(_device, vs);
                    _vertexVariantBindings[i] = null;
                    _vertexVariantSetsMasks[i] = 0u;
                    _vertexVariantTboSetsMasks[i] = 0u;
                    _vertexVariantSetOffsets[i] = EmptySetOffsets;
                    _vertexVariantFirstVbSlots[i] = 0;
                    _vertexVariantNeedsSizes[i] = false;
                    Volatile.Write(ref _vertexVariantAttempted[i], 0);
                    Volatile.Write(ref _vertexVariantQueued[i], 0);
                }

                ulong fs = Interlocked.Exchange(ref _fragmentShaderHandle, 0);
                if (fs != 0) MetalRhiNative.ShaderDestroy(_device, fs);
                _fragmentBindings = Array.Empty<RbxMetalShaderBinding>();
                _fragmentSetsMask = 0u;
                _fragmentTboSetsMask = 0u;
                _fragmentSetOffsets = EmptySetOffsets;
                _needsFragmentBufferSizes = false;
                Volatile.Write(ref _fragmentMayDiscard, 1);

                ReleaseVertexStageEntryLocked();
            }

            if (Interlocked.Exchange(ref _aotRetainedSlotHeld, 0) != 0)
            {
                _shaderCache?.ReleaseAotRetainedSlot();
            }
            if (Interlocked.Exchange(ref _aotStageOnlyRetainedSlotHeld, 0) != 0)
            {
                _shaderCache?.ReleaseAotStageOnlyRetainedSlot();
            }
            Interlocked.Exchange(ref _compileClaimed, 0);
            Interlocked.Exchange(ref _deferredQueued, 0);
            Interlocked.Exchange(ref _demandEscalated, 0);
            Volatile.Write(ref _pendingDrawHintState, 0);
            return true;
        }
        finally
        {
            Monitor.Exit(_compileSync);
        }
    }

    private void RunClaimedCompile()
    {
        if (Interlocked.CompareExchange(ref _compileClaimed, 1, 0) == 0)
        {
            CompileSync(fromWorker: true);
            TryCompletePendingDrawPsoOnWorker();
        }
    }

    private void RunDeferredClaimedCompile()
    {
        if (Interlocked.CompareExchange(ref _compileClaimed, 1, 0) == 0)
        {
            CompileDeferredSync(fromWorker: true);
            TryCompletePendingDrawPsoOnWorker();
        }
    }

    private static void RebaseFirstVbSlot(ref RbxMetalRenderPipelineDesc desc, uint firstVbSlot)
    {
        if (firstVbSlot == 0u) return;
        int attribCount = (int)Math.Min(desc.AttribCount, 32u);
        for (int i = 0; i < attribCount; i++)
        {
            var va = RbxMetalDescHelpers.GetAttrib(in desc, i);
            va.BufferSlot = Math.Min(28u, va.BufferSlot + firstVbSlot);
            RbxMetalDescHelpers.SetAttrib(ref desc, i, va);
        }
        int layoutCount = (int)Math.Min(desc.VbLayoutCount, 32u);
        for (int i = 0; i < layoutCount; i++)
        {
            var vb = RbxMetalDescHelpers.GetVbLayout(in desc, i);
            vb.Slot = Math.Min(28u, vb.Slot + firstVbSlot);
            RbxMetalDescHelpers.SetVbLayout(ref desc, i, vb);
        }
    }

    private void TryCompletePendingDrawPsoOnWorker()
    {
        if (_isCompute ||
            Volatile.Read(ref _nativeReady) == 0 ||
            Volatile.Read(ref _disposed) != 0)
        {
            return;
        }
        int avail = HostMemoryBudget.DeviceAvailablePercent;
        if (avail >= 0 && avail < 6)
        {
            return;
        }

        RbxMetalRenderPipelineDesc desc;
        PrimitiveTopology topo;
        bool flipVertY;
        bool fromLiveHint = Volatile.Read(ref _pendingDrawHintState) == 2;
        if (fromLiveHint)
        {
            desc = _pendingDrawHintDesc;
            topo = _pendingDrawHintTopology;
            flipVertY = _pendingDrawHintFlipVertY != 0;
            bool wantPoint = topo == PrimitiveTopology.Points && _vertexDeclaresPointSize;
            int vsIdx = GetVertexVariantIndex(enablePointSize: wantPoint, flipVertY: flipVertY);
            if (Volatile.Read(ref _vertexVariantHandles[vsIdx]) == 0)
            {
                return;
            }
            RebaseFirstVbSlot(ref desc, _vertexVariantFirstVbSlots[vsIdx]);
        }
        else if (Volatile.Read(ref _demandEscalated) != 0 && _info.State.HasValue)
        {
            ProgramPipelineState st = _info.State.Value;
            topo = st.Topology;
            flipVertY = Volatile.Read(ref _preferredFlipVertY) != 0;
            bool wantPoint = topo == PrimitiveTopology.Points && _vertexDeclaresPointSize;
            int vsIdx = GetVertexVariantIndex(enablePointSize: wantPoint, flipVertY: flipVertY);
            if (Volatile.Read(ref _vertexVariantHandles[vsIdx]) == 0)
            {
                return;
            }
            desc = BuildPipelineDescFromProgramState(in st, _vertexVariantFirstVbSlots[vsIdx]);
        }
        else
        {
            return;
        }

        var key = BuildKeyFromDesc(in desc, topo, flipVertY, isMetal4: _shaderCache?.IsMetal4 ?? false);
        if (TryGetCachedGraphicsPipeline(in key, out _))
        {
            return;
        }
        if (TryGetArchivedGraphicsPipelineFast(in desc, in key, out _))
        {
            return;
        }
        if (!fromLiveHint && Volatile.Read(ref _demandEscalated) == 0)
        {
            return;
        }
        if (_scheduler.HasSyncCompile)
        {
            // Do not delay a synchronous blocking draw on RenderThread; queue urgent instead.
            TryGetOrEnqueueGraphicsPipeline(in desc, in key, 0);
            return;
        }

        var pending = GetOrCreatePendingGraphicsPipelines();
        UrgentDemandTicket ticket = new()
        {
            LaneState = UrgentDemandTicket.LaneDemand,
            Started = 1,
            Hits = 16,
        };
        if (!pending.TryAdd(key, ticket))
        {
            return;
        }
        try
        {
            if (Volatile.Read(ref _disposed) == 0)
            {
                GetOrCreateGraphicsPipeline(in desc, in key, trackSync: false);
            }
        }
        finally
        {
            pending.TryRemove(new KeyValuePair<GraphicsPipelineKey, UrgentDemandTicket>(key, ticket));
            SignalWaiters();
        }
    }

    internal bool EnsureNativeReady(bool blocking)
    {
        if (Volatile.Read(ref _nativeReady) != 0)
        {
            return Volatile.Read(ref _disposed) == 0;
        }
        if (Volatile.Read(ref _nativeFailed) != 0 || Volatile.Read(ref _disposed) != 0)
        {
            return false;
        }

        if (!_isDeferredCache)
        {
            return CheckProgramLink(blocking) == ProgramLinkStatus.Success &&
                   Volatile.Read(ref _nativeReady) != 0 &&
                   Volatile.Read(ref _disposed) == 0;
        }

        if (!blocking)
        {
            UrgentDemandTicket ticket = GetOrCreateUrgentProgramTicket();
            if (Volatile.Read(ref _compileClaimed) == 0 &&
                Interlocked.CompareExchange(ref _demandEscalated, 1, 0) == 0)
            {
                Volatile.Write(ref _deferredQueued, 1);
                _scheduler.EnqueueUrgent(RunDeferredClaimedCompile, ticket);
            }
            else
            {
                _scheduler.RecordUrgentHit(ticket, boundedWait: false);
            }
            return false;
        }

        if (Interlocked.CompareExchange(ref _compileClaimed, 1, 0) == 0)
        {
            _scheduler.EnterSyncCompile();
            try
            {
                CompileDeferredSync(fromWorker: false);
            }
            finally
            {
                _scheduler.ExitSyncCompile();
            }
        }
        else
        {
            _scheduler.EnterSyncCompile();
            try
            {
                while (Volatile.Read(ref _nativeReady) == 0 &&
                       Volatile.Read(ref _nativeFailed) == 0 &&
                       Volatile.Read(ref _disposed) == 0)
                {
                    TryHelpPendingParallelStage();
                    if (Volatile.Read(ref _nativeReady) != 0 ||
                        Volatile.Read(ref _nativeFailed) != 0 ||
                        Volatile.Read(ref _disposed) != 0)
                    {
                        break;
                    }
                    lock (_waitLock)
                    {
                        if (Volatile.Read(ref _nativeReady) == 0 &&
                            Volatile.Read(ref _nativeFailed) == 0 &&
                            Volatile.Read(ref _disposed) == 0 &&
                            Volatile.Read(ref _pendingParallelStageHelp) == null)
                        {
                            Monitor.Wait(_waitLock, 50);
                        }
                    }
                }
            }
            finally
            {
                _scheduler.ExitSyncCompile();
            }
        }

        return Volatile.Read(ref _nativeReady) != 0 && Volatile.Read(ref _disposed) == 0;
    }

    internal bool TryWaitNativeReady(int timeoutMs)
    {
        if (IsNativeReady) return true;
        if (Volatile.Read(ref _nativeFailed) != 0 || Volatile.Read(ref _disposed) != 0)
        {
            return false;
        }

        UrgentDemandTicket ticket = GetOrCreateUrgentProgramTicket();
        if (_isDeferredCache)
        {
            if (Volatile.Read(ref _compileClaimed) == 0 &&
                Interlocked.CompareExchange(ref _demandEscalated, 1, 0) == 0)
            {
                Volatile.Write(ref _deferredQueued, 1);
                _scheduler.EnqueueUrgent(RunDeferredClaimedCompile, ticket);
            }
            else
            {
                _scheduler.RecordUrgentHit(ticket, timeoutMs > 0);
            }
        }
        else if (Volatile.Read(ref _compileClaimed) == 0 &&
                 Interlocked.CompareExchange(ref _demandEscalated, 1, 0) == 0)
        {
            _scheduler.EnqueueUrgent(RunClaimedCompile, ticket);
        }
        else
        {
            _scheduler.RecordUrgentHit(ticket, timeoutMs > 0);
        }

        if (timeoutMs <= 0)
        {
            return IsNativeReady;
        }

        if (Volatile.Read(ref _compileClaimed) == 0 &&
            Volatile.Read(ref ticket.Started) == 0 &&
            _scheduler.AreDemandWorkersSaturated)
        {
            _scheduler.RecordUrgentHit(ticket, boundedWait: true);
            return IsNativeReady;
        }

        long start = Stopwatch.GetTimestamp();
        long maxTicks = (long)(timeoutMs * (Stopwatch.Frequency / 1000.0));
        lock (_waitLock)
        {
            while (Volatile.Read(ref _nativeReady) == 0 &&
                   Volatile.Read(ref _nativeFailed) == 0 &&
                   Volatile.Read(ref _disposed) == 0)
            {
                long elapsed = Stopwatch.GetTimestamp() - start;
                if (elapsed >= maxTicks) break;
                int remMs = (int)Math.Max(1L, ((maxTicks - elapsed) * 1000L) / Stopwatch.Frequency);
                Monitor.Wait(_waitLock, remMs);
            }
        }

        return IsNativeReady;
    }

    private void SignalWaiters()
    {
        lock (_waitLock)
        {
            Monitor.PulseAll(_waitLock);
        }
    }

    private static int GetVertexVariantIndex(bool enablePointSize, bool flipVertY)
        => (enablePointSize ? 1 : 0) | (flipVertY ? 0 : 2);

    internal ulong TryGetFastVertexShader(
        PrimitiveTopology topology,
        bool flipVertY,
        out RbxMetalShaderBinding[] bindings,
        out uint setsMask,
        out uint tboSetsMask,
        out int[] setOffsets,
        out uint firstVbSlot,
        out bool needsSizes)
    {
        bool wantPoint = topology == PrimitiveTopology.Points && _vertexDeclaresPointSize;
        int idx = GetVertexVariantIndex(wantPoint, flipVertY);
        ulong fastHandle = Volatile.Read(ref _vertexVariantHandles[idx]);
        if (fastHandle != 0)
        {
            bindings = _vertexVariantBindings[idx] ?? Array.Empty<RbxMetalShaderBinding>();
            setsMask = _vertexVariantSetsMasks[idx];
            tboSetsMask = _vertexVariantTboSetsMasks[idx];
            setOffsets = _vertexVariantSetOffsets[idx] ?? EmptySetOffsets;
            firstVbSlot = _vertexVariantFirstVbSlots[idx];
            needsSizes = _vertexVariantNeedsSizes[idx];
            return fastHandle;
        }
        bindings = Array.Empty<RbxMetalShaderBinding>();
        setsMask = 0u;
        tboSetsMask = 0u;
        setOffsets = EmptySetOffsets;
        firstVbSlot = 0;
        needsSizes = false;
        return 0;
    }

    internal ulong GetVertexShaderForState(
        PrimitiveTopology topology,
        bool flipVertY,
        out RbxMetalShaderBinding[] bindings,
        out uint setsMask,
        out uint tboSetsMask,
        out int[] setOffsets,
        out uint firstVbSlot,
        out bool needsSizes,
        bool allowBlocking = true,
        int asyncWaitMs = 0)
    {
        bool wantPoint = topology == PrimitiveTopology.Points && _vertexDeclaresPointSize;
        int idx = GetVertexVariantIndex(wantPoint, flipVertY);
        ulong fastHandle = Volatile.Read(ref _vertexVariantHandles[idx]);
        if (fastHandle != 0)
        {
            bindings = _vertexVariantBindings[idx] ?? Array.Empty<RbxMetalShaderBinding>();
            setsMask = _vertexVariantSetsMasks[idx];
            tboSetsMask = _vertexVariantTboSetsMasks[idx];
            setOffsets = _vertexVariantSetOffsets[idx] ?? EmptySetOffsets;
            firstVbSlot = _vertexVariantFirstVbSlots[idx];
            needsSizes = _vertexVariantNeedsSizes[idx];
            return fastHandle;
        }

        return EnsureVertexVariant(wantPoint, flipVertY, out bindings, out setsMask, out tboSetsMask, out setOffsets, out firstVbSlot, out needsSizes, allowBlocking, asyncWaitMs);
    }

    private ulong EnsureVertexVariant(
        bool enablePointSize,
        bool flipVertY,
        out RbxMetalShaderBinding[] bindings,
        out uint setsMask,
        out uint tboSetsMask,
        out int[] setOffsets,
        out uint firstVbSlot,
        out bool needsSizes,
        bool allowBlocking = true,
        int asyncWaitMs = 0)
    {
        int idx = GetVertexVariantIndex(enablePointSize, flipVertY);
        ulong existing = Volatile.Read(ref _vertexVariantHandles[idx]);
        if (existing != 0)
        {
            bindings = _vertexVariantBindings[idx] ?? Array.Empty<RbxMetalShaderBinding>();
            setsMask = _vertexVariantSetsMasks[idx];
            tboSetsMask = _vertexVariantTboSetsMasks[idx];
            setOffsets = _vertexVariantSetOffsets[idx] ?? EmptySetOffsets;
            firstVbSlot = _vertexVariantFirstVbSlots[idx];
            needsSizes = _vertexVariantNeedsSizes[idx];
            return existing;
        }

        if (!allowBlocking && Volatile.Read(ref _vertexVariantAttempted[idx]) == 0 && Volatile.Read(ref _disposed) == 0)
        {
            if (Interlocked.CompareExchange(ref _vertexVariantQueued[idx], 1, 0) == 0)
            {
                UrgentDemandTicket varTicket = new();
                Volatile.Write(ref _vertexVariantTickets[idx], varTicket);
                _scheduler.EnqueueUrgent(
                    () => EnsureVertexVariant(enablePointSize, flipVertY, out _, out _, out _, out _, out _, out _, allowBlocking: true),
                    varTicket);
            }
            else
            {
                _scheduler.RecordUrgentHit(Volatile.Read(ref _vertexVariantTickets[idx]), asyncWaitMs > 0);
            }
            if (asyncWaitMs > 0)
            {
                long start = Stopwatch.GetTimestamp();
                long maxTicks = (long)(asyncWaitMs * (Stopwatch.Frequency / 1000.0));
                lock (_waitLock)
                {
                    while (Volatile.Read(ref _disposed) == 0 &&
                           Volatile.Read(ref _vertexVariantHandles[idx]) == 0 &&
                           Volatile.Read(ref _vertexVariantAttempted[idx]) == 0)
                    {
                        long elapsed = Stopwatch.GetTimestamp() - start;
                        if (elapsed >= maxTicks) break;
                        int remMs = (int)Math.Max(1L, ((maxTicks - elapsed) * 1000L) / Stopwatch.Frequency);
                        Monitor.Wait(_waitLock, remMs);
                    }
                }
                existing = Volatile.Read(ref _vertexVariantHandles[idx]);
                if (existing != 0)
                {
                    bindings = _vertexVariantBindings[idx] ?? Array.Empty<RbxMetalShaderBinding>();
                    setsMask = _vertexVariantSetsMasks[idx];
                    tboSetsMask = _vertexVariantTboSetsMasks[idx];
                    setOffsets = _vertexVariantSetOffsets[idx] ?? EmptySetOffsets;
                    firstVbSlot = _vertexVariantFirstVbSlots[idx];
                    needsSizes = _vertexVariantNeedsSizes[idx];
                    return existing;
                }
            }
            bindings = Array.Empty<RbxMetalShaderBinding>();
            setsMask = 0u;
            tboSetsMask = 0u;
            setOffsets = EmptySetOffsets;
            firstVbSlot = 0;
            needsSizes = false;
            return 0;
        }

        if (Volatile.Read(ref _vertexVariantAttempted[idx]) != 0 || Volatile.Read(ref _disposed) != 0)
        {
            if (enablePointSize)
            {
                int baseIdx = GetVertexVariantIndex(false, flipVertY);
                ulong baseH = Volatile.Read(ref _vertexVariantHandles[baseIdx]);
                if (baseH != 0)
                {
                    bindings = _vertexVariantBindings[baseIdx] ?? Array.Empty<RbxMetalShaderBinding>();
                    setsMask = _vertexVariantSetsMasks[baseIdx];
                    tboSetsMask = _vertexVariantTboSetsMasks[baseIdx];
                    setOffsets = _vertexVariantSetOffsets[baseIdx] ?? EmptySetOffsets;
                    firstVbSlot = _vertexVariantFirstVbSlots[baseIdx];
                    needsSizes = _vertexVariantNeedsSizes[baseIdx];
                    return baseH;
                }
            }
            bindings = Array.Empty<RbxMetalShaderBinding>();
            setsMask = 0u;
            tboSetsMask = 0u;
            setOffsets = EmptySetOffsets;
            firstVbSlot = 0;
            needsSizes = false;
            return 0;
        }

        lock (_compileSync)
        {
            existing = Volatile.Read(ref _vertexVariantHandles[idx]);
            if (existing != 0)
            {
                bindings = _vertexVariantBindings[idx] ?? Array.Empty<RbxMetalShaderBinding>();
                setsMask = _vertexVariantSetsMasks[idx];
                tboSetsMask = _vertexVariantTboSetsMasks[idx];
                setOffsets = _vertexVariantSetOffsets[idx] ?? EmptySetOffsets;
                firstVbSlot = _vertexVariantFirstVbSlots[idx];
                needsSizes = _vertexVariantNeedsSizes[idx];
                return existing;
            }

            if (_disposed == 0 && _vertexVariantAttempted[idx] == 0)
            {
                StageBytesLease spvLease = default;
                bool haveSpv;
                if (_vertexStageEntry != null)
                {
                    haveSpv = _shaderCache != null
                        ? _shaderCache.StagePool.TryRentStageBytes(_vertexStageEntry, out spvLease)
                        : MetalDeferredStagePool.TryRentDecompressed(_vertexStageEntry, out spvLease);
                }
                else
                {
                    byte[] fallback = _vertexSpirvFallback;
                    haveSpv = fallback != null && fallback.Length >= 20;
                    if (haveSpv) spvLease = StageBytesLease.FromBorrowed(fallback, fallback.Length);
                }
                try
                {
                    int status = (int)RbxMetalStatus.ErrInvalidArg;
                    if (haveSpv &&
                        CompileSingleStage(
                            spvLease.Span,
                            RbxMetalShaderStage.Vertex,
                            enablePointSize,
                            flipVertY,
                            out ulong varHandle,
                            out var varBindings,
                            out uint varFirstVb,
                            out bool varNeedsSizes,
                            out status))
                    {
                        PrepareBindingLayout(varBindings, out uint varSetsMask, out uint varTboSetsMask, out int[] varSetOffsets);
                        _vertexVariantBindings[idx] = varBindings;
                        _vertexVariantSetsMasks[idx] = varSetsMask;
                        _vertexVariantTboSetsMasks[idx] = varTboSetsMask;
                        _vertexVariantSetOffsets[idx] = varSetOffsets;
                        _vertexVariantFirstVbSlots[idx] = varFirstVb;
                        _vertexVariantNeedsSizes[idx] = varNeedsSizes;
                        Volatile.Write(ref _vertexVariantHandles[idx], varHandle);
                        Volatile.Write(ref _vertexVariantAttempted[idx], 1);
                        SignalWaiters();
                        bindings = varBindings;
                        setsMask = varSetsMask;
                        tboSetsMask = varTboSetsMask;
                        setOffsets = varSetOffsets;
                        firstVbSlot = varFirstVb;
                        needsSizes = varNeedsSizes;
                        return varHandle;
                    }
                    else if (status != (int)RbxMetalStatus.ErrCancelled)
                    {
                        Volatile.Write(ref _vertexVariantAttempted[idx], 1);
                        SignalWaiters();
                    }
                }
                finally
                {
                    spvLease.Dispose();
                }
            }
        }

        if (enablePointSize)
        {
            int baseIdx = GetVertexVariantIndex(false, flipVertY);
            ulong baseH = Volatile.Read(ref _vertexVariantHandles[baseIdx]);
            if (baseH != 0)
            {
                bindings = _vertexVariantBindings[baseIdx] ?? Array.Empty<RbxMetalShaderBinding>();
                setsMask = _vertexVariantSetsMasks[baseIdx];
                tboSetsMask = _vertexVariantTboSetsMasks[baseIdx];
                setOffsets = _vertexVariantSetOffsets[baseIdx] ?? EmptySetOffsets;
                firstVbSlot = _vertexVariantFirstVbSlots[baseIdx];
                needsSizes = _vertexVariantNeedsSizes[baseIdx];
                return baseH;
            }
        }
        bindings = Array.Empty<RbxMetalShaderBinding>();
        setsMask = 0u;
        tboSetsMask = 0u;
        setOffsets = EmptySetOffsets;
        firstVbSlot = 0;
        needsSizes = false;
        return 0;
    }

    public ProgramLinkStatus CheckProgramLink(bool blocking)
    {
        if (blocking && _status == ProgramLinkStatus.Incomplete && Volatile.Read(ref _disposed) == 0)
        {
            _scheduler.EnterSyncCompile();
            try
            {
                if (Interlocked.CompareExchange(ref _compileClaimed, 1, 0) == 0)
                {
                    CompileSync(fromWorker: false);
                }
                else
                {
                    while (_status == ProgramLinkStatus.Incomplete && Volatile.Read(ref _disposed) == 0)
                    {
                        TryHelpPendingParallelStage();
                        if (_status != ProgramLinkStatus.Incomplete || Volatile.Read(ref _disposed) != 0)
                        {
                            break;
                        }
                        lock (_waitLock)
                        {
                            if (_status == ProgramLinkStatus.Incomplete &&
                                Volatile.Read(ref _disposed) == 0 &&
                                Volatile.Read(ref _pendingParallelStageHelp) == null)
                            {
                                Monitor.Wait(_waitLock, 50);
                            }
                        }
                    }
                }
            }
            finally
            {
                _scheduler.ExitSyncCompile();
            }
        }
        return _status;
    }

    public ProgramLinkStatus PeekLinkStatus() => _status;

    public byte[] GetBinary() => Array.Empty<byte>();

    internal bool IsGraphicsPipelinePendingOrFailed(in GraphicsPipelineKey key)
    {
        if (Volatile.Read(ref _failedGraphicsPipelines)?.ContainsKey(key) ?? false)
        {
            return true;
        }
        var pending = Volatile.Read(ref _pendingGraphicsPipelines);
        return pending != null &&
               pending.TryGetValue(key, out UrgentDemandTicket ticket) &&
               ticket != null &&
               Volatile.Read(ref ticket.LaneState) == UrgentDemandTicket.LaneDemand;
    }

    internal bool IsGraphicsPipelineInProgress(in GraphicsPipelineKey key)
    {
        var pending = Volatile.Read(ref _pendingGraphicsPipelines);
        return pending != null &&
               pending.TryGetValue(key, out UrgentDemandTicket ticket) &&
               ticket != null &&
               Volatile.Read(ref ticket.Started) != 0;
    }

    internal bool ShouldSkipPendingGraphicsPipeline(in GraphicsPipelineKey key)
    {
        if (Volatile.Read(ref _failedGraphicsPipelines)?.ContainsKey(key) ?? false)
        {
            return true;
        }
        var pending = Volatile.Read(ref _pendingGraphicsPipelines);
        if (pending != null &&
            pending.TryGetValue(key, out UrgentDemandTicket pendingTicket) &&
            pendingTicket != null &&
            Volatile.Read(ref pendingTicket.LaneState) == UrgentDemandTicket.LaneDemand &&
            (_shaderCache == null || _shaderCache.NativeHandle == 0 || (Volatile.Read(ref _archiveMissedPipelines)?.ContainsKey(key) ?? false)))
        {
            _scheduler.RecordUrgentHit(pendingTicket, boundedWait: false);
            return true;
        }
        return false;
    }

    internal bool TryGetCachedGraphicsPipeline(in GraphicsPipelineKey key, out ulong pso)
    {
        if (Volatile.Read(ref _disposed) != 0 || Volatile.Read(ref _nativeReady) == 0)
        {
            pso = 0;
            return false;
        }
        ulong mru = Volatile.Read(ref _lastPsoHandle);
        if (mru != 0 && _lastPsoKey.Equals(key))
        {
            pso = mru;
            return true;
        }
        var psos = Volatile.Read(ref _graphicsPipelines);
        if (psos != null && psos.TryGetValue(key, out pso) && pso != 0)
        {
            _lastPsoKey = key;
            Volatile.Write(ref _lastPsoHandle, pso);
            return true;
        }
        pso = 0;
        return false;
    }

    internal ulong GetOrCreateGraphicsPipeline(in RbxMetalRenderPipelineDesc desc, in GraphicsPipelineKey key, bool trackSync = true)
    {
        if (_status != ProgramLinkStatus.Success ||
            Volatile.Read(ref _nativeReady) == 0 ||
            Volatile.Read(ref _disposed) != 0)
        {
            return 0;
        }

        if (Volatile.Read(ref _failedGraphicsPipelines)?.ContainsKey(key) == true)
        {
            return 0;
        }

        var existingPsos = Volatile.Read(ref _graphicsPipelines);
        if (existingPsos != null && existingPsos.TryGetValue(key, out ulong existing))
        {
            return existing;
        }

        PrimitiveTopology vsTopo = key.TopologyClass == RbxMetalTopologyClass.Point
            ? PrimitiveTopology.Points
            : PrimitiveTopology.Triangles;

        if (trackSync) _scheduler.EnterSyncCompile();
        try
        {
            lock (_compileSync)
            {
                if (_status != ProgramLinkStatus.Success ||
                    Volatile.Read(ref _nativeReady) == 0 ||
                    Volatile.Read(ref _disposed) != 0)
                {
                    return 0;
                }
                if (Volatile.Read(ref _failedGraphicsPipelines)?.ContainsKey(key) == true)
                {
                    return 0;
                }
                existingPsos = Volatile.Read(ref _graphicsPipelines);
                if (existingPsos != null && existingPsos.TryGetValue(key, out existing))
                {
                    if (Volatile.Read(ref _disposed) != 0) return 0;
                    return existing;
                }

                ulong vs = GetVertexShaderForState(vsTopo, key.FlipVertY != 0, out _, out _, out _, out _, out _, out _);
                if (vs == 0 || Volatile.Read(ref _nativeReady) == 0 || Volatile.Read(ref _disposed) != 0)
                {
                    return 0;
                }

                RbxMetalRenderPipelineDesc localDesc = desc;
                localDesc.VertexShader = vs;
                localDesc.FragmentShader = Volatile.Read(ref _fragmentShaderHandle);
                localDesc.BinaryArchive = _shaderCache?.NativeHandle ?? 0;

                Span<byte> err = stackalloc byte[1024];
                unsafe
                {
                    fixed (byte* errPtr = err)
                    {
                        int st = MetalRhiNative.RenderPipelineCreate(_device, ref localDesc, out ulong pso, errPtr, err.Length);
                        if (st == (int)RbxMetalStatus.Ok && pso != 0)
                        {
                            GetOrCreateGraphicsPipelines()[key] = pso;
                            if (_hasStagePairKey && _shaderCache != null)
                            {
                                _shaderCache.RecordObservedGraphicsPso(
                                    _stagePairKey,
                                    in desc,
                                    key.FlipVertY != 0,
                                    key.TopologyClass == RbxMetalTopologyClass.Point && _vertexDeclaresPointSize);
                            }
                            _shaderCache?.NoteNewPipelineCompiled();
                            SignalWaiters();
                            return pso;
                        }

                        bool evictedOrDisposed = Volatile.Read(ref _nativeReady) == 0 || Volatile.Read(ref _disposed) != 0;
                        if (localDesc.ArchiveOnlyFastLookup == 0 &&
                            st != (int)RbxMetalStatus.ErrCancelled &&
                            !(st == (int)RbxMetalStatus.ErrInvalidArg && evictedOrDisposed))
                        {
                            var failed = GetOrCreateFailedGraphicsPipelines();
                            bool firstFailure = failed.Count < 256 && failed.TryAdd(key, 1);
                            if (firstFailure)
                            {
                                string msg = ReadUtf8(err);
                                if (!string.IsNullOrEmpty(msg))
                                {
                                    Logger.Warning?.Print(LogClass.Gpu, $"Metal render pipeline create failed ({st}): {msg}");
                                }
                                else if (Interlocked.Increment(ref _silentPsoFailWarnCount) <= 16)
                                {
                                    Logger.Warning?.Print(
                                        LogClass.Gpu,
                                        $"Metal render pipeline create failed ({st}, no detail, colors={localDesc.ColorCount}, depth={localDesc.DepthFormat}, samples={localDesc.SampleCount}, vs={localDesc.VertexShader}, fs={localDesc.FragmentShader}).");
                                }
                            }
                            SignalWaiters();
                        }
                    }
                }
                return 0;
            }
        }
        finally
        {
            if (trackSync) _scheduler.ExitSyncCompile();
        }
    }

    internal bool TryGetArchivedGraphicsPipelineFast(in RbxMetalRenderPipelineDesc desc, in GraphicsPipelineKey key, out ulong pso)
    {
        pso = 0;
        if (_status != ProgramLinkStatus.Success ||
            Volatile.Read(ref _nativeReady) == 0 ||
            Volatile.Read(ref _disposed) != 0)
        {
            return false;
        }

        if (Volatile.Read(ref _failedGraphicsPipelines)?.ContainsKey(key) == true)
        {
            return false;
        }

        var existingPsos = Volatile.Read(ref _graphicsPipelines);
        if (existingPsos != null && existingPsos.TryGetValue(key, out ulong existing))
        {
            pso = existing;
            return true;
        }

        if (_shaderCache == null ||
            _shaderCache.NativeHandle == 0 ||
            Volatile.Read(ref _archiveMissedPipelines)?.ContainsKey(key) == true)
        {
            return false;
        }

        PrimitiveTopology vsTopo = key.TopologyClass == RbxMetalTopologyClass.Point
            ? PrimitiveTopology.Points
            : PrimitiveTopology.Triangles;
        ulong vsFast = GetVertexShaderForState(vsTopo, key.FlipVertY != 0, out _, out _, out _, out _, out _, out _, allowBlocking: false);
        if (vsFast == 0)
        {
            return false;
        }

        RbxMetalRenderPipelineDesc archiveProbe = desc;
        archiveProbe.VertexShader = vsFast;
        archiveProbe.FragmentShader = Volatile.Read(ref _fragmentShaderHandle);
        archiveProbe.BinaryArchive = _shaderCache.NativeHandle;
        archiveProbe.ArchiveOnlyFastLookup = 1;
        unsafe
        {
            if (MetalRhiNative.RenderPipelineCreate(_device, ref archiveProbe, out ulong fastPso, null, 0) == (int)RbxMetalStatus.Ok && fastPso != 0)
            {
                var psos = GetOrCreateGraphicsPipelines();
                if (psos.TryAdd(key, fastPso))
                {
                    if (_hasStagePairKey)
                    {
                        _shaderCache.RecordObservedGraphicsPso(
                            _stagePairKey,
                            in desc,
                            key.FlipVertY != 0,
                            key.TopologyClass == RbxMetalTopologyClass.Point && _vertexDeclaresPointSize);
                    }
                    pso = fastPso;
                    return true;
                }
                MetalRhiNative.PipelineDestroy(_device, fastPso);
                if (psos.TryGetValue(key, out ulong raceHit))
                {
                    pso = raceHit;
                    return true;
                }
                return false;
            }
            var missed = GetOrCreateArchiveMissedPipelines();
            if (missed.Count < 256)
            {
                missed.TryAdd(key, 1);
            }
        }
        return false;
    }

    internal ulong TryGetOrEnqueueGraphicsPipeline(in RbxMetalRenderPipelineDesc desc, in GraphicsPipelineKey key, int timeoutMs)
    {
        if (timeoutMs < 0)
        {
            return GetOrCreateGraphicsPipeline(in desc, in key);
        }

        if (_status != ProgramLinkStatus.Success ||
            Volatile.Read(ref _nativeReady) == 0 ||
            Volatile.Read(ref _disposed) != 0)
        {
            return 0;
        }

        if (Volatile.Read(ref _failedGraphicsPipelines)?.ContainsKey(key) == true)
        {
            return 0;
        }

        if (TryGetArchivedGraphicsPipelineFast(in desc, in key, out ulong archiveHit))
        {
            return archiveHit;
        }

        var pending = GetOrCreatePendingGraphicsPipelines();
        UrgentDemandTicket ticket = null;
        RbxMetalRenderPipelineDesc copyDesc = desc;
        copyDesc.ArchiveOnlyFastLookup = 0;
        GraphicsPipelineKey copyKey = key;
        for (int attempt = 0; attempt < 2; attempt++)
        {
            UrgentDemandTicket newTicket = new() { LaneState = UrgentDemandTicket.LaneDemand };
            if (pending.TryAdd(key, newTicket))
            {
                ticket = newTicket;
                _scheduler.EnqueueUrgent(() =>
                {
                    try
                    {
                        if (Volatile.Read(ref _disposed) == 0)
                        {
                            GetOrCreateGraphicsPipeline(in copyDesc, in copyKey, trackSync: false);
                        }
                    }
                    finally
                    {
                        pending.TryRemove(new KeyValuePair<GraphicsPipelineKey, UrgentDemandTicket>(copyKey, newTicket));
                        SignalWaiters();
                    }
                }, newTicket);
                break;
            }
            if (!pending.TryGetValue(key, out UrgentDemandTicket existingTicket) || existingTicket == null)
            {
                continue;
            }
            if (Interlocked.CompareExchange(
                    ref existingTicket.LaneState,
                    UrgentDemandTicket.LaneDemand,
                    UrgentDemandTicket.LaneBackgroundQueued) == UrgentDemandTicket.LaneBackgroundQueued)
            {
                ticket = existingTicket;
                _scheduler.RecordUrgentHit(ticket, timeoutMs > 0);
                UrgentDemandTicket promotedTicket = existingTicket;
                _scheduler.EnqueueUrgent(() =>
                {
                    try
                    {
                        if (Volatile.Read(ref _disposed) == 0)
                        {
                            GetOrCreateGraphicsPipeline(in copyDesc, in copyKey, trackSync: false);
                        }
                    }
                    finally
                    {
                        pending.TryRemove(new KeyValuePair<GraphicsPipelineKey, UrgentDemandTicket>(copyKey, promotedTicket));
                        SignalWaiters();
                    }
                }, promotedTicket);
                break;
            }
            if (Volatile.Read(ref existingTicket.LaneState) == UrgentDemandTicket.LaneDropped)
            {
                pending.TryRemove(new KeyValuePair<GraphicsPipelineKey, UrgentDemandTicket>(key, existingTicket));
                continue;
            }
            ticket = existingTicket;
            _scheduler.RecordUrgentHit(ticket, timeoutMs > 0);
            break;
        }

        if (timeoutMs <= 0)
        {
            var fastMap = Volatile.Read(ref _graphicsPipelines);
            return fastMap != null && fastMap.TryGetValue(key, out ulong fastHit) ? fastHit : 0;
        }

        if (ticket != null &&
            Volatile.Read(ref ticket.LaneState) == UrgentDemandTicket.LaneDemand &&
            Volatile.Read(ref ticket.Started) == 0 &&
            _scheduler.BusyDemandWorkers >= _scheduler.EffectiveDemandWorkerCount)
        {
            _scheduler.RecordUrgentHit(ticket, boundedWait: true);
            var fastMap = Volatile.Read(ref _graphicsPipelines);
            return fastMap != null && fastMap.TryGetValue(key, out ulong fastHit) ? fastHit : 0;
        }

        long start = Stopwatch.GetTimestamp();
        long maxTicks = (long)(timeoutMs * (Stopwatch.Frequency / 1000.0));
        lock (_waitLock)
        {
            while (Volatile.Read(ref _disposed) == 0 &&
                   Volatile.Read(ref _failedGraphicsPipelines)?.ContainsKey(key) != true)
            {
                var psoMap = Volatile.Read(ref _graphicsPipelines);
                if (psoMap != null && psoMap.TryGetValue(key, out ulong pso))
                {
                    return pso;
                }
                if (!pending.ContainsKey(key))
                {
                    break;
                }
                long elapsed = Stopwatch.GetTimestamp() - start;
                if (elapsed >= maxTicks)
                {
                    break;
                }
                int remMs = (int)Math.Max(1L, ((maxTicks - elapsed) * 1000L) / Stopwatch.Frequency);
                Monitor.Wait(_waitLock, remMs);
            }
        }

        var finalMap = Volatile.Read(ref _graphicsPipelines);
        return finalMap != null && finalMap.TryGetValue(key, out ulong finalHit) ? finalHit : 0;
    }

    internal void InvalidatePipelineHandle(in GraphicsPipelineKey key, ulong badHandle)
    {
        lock (_compileSync)
        {
            if (Volatile.Read(ref _lastPsoHandle) == badHandle)
            {
                Volatile.Write(ref _lastPsoHandle, 0);
            }
            var psos = Volatile.Read(ref _graphicsPipelines);
            if (psos != null && psos.TryGetValue(key, out ulong existing) && existing == badHandle)
            {
                psos.TryRemove(key, out _);
            }
            Volatile.Read(ref _archiveMissedPipelines)?.TryRemove(key, out _);
        }
    }

    private void TryEnqueueStatePrewarmLocked(bool initFlipVertY, int initVsIdx, bool useDemandLane)
    {
        var curPsos = Volatile.Read(ref _graphicsPipelines);
        if (_isCompute ||
            !_info.State.HasValue ||
            Volatile.Read(ref _disposed) != 0 ||
            (curPsos != null && !curPsos.IsEmpty) ||
            Volatile.Read(ref _vertexVariantHandles[initVsIdx]) == 0)
        {
            return;
        }

        // Align with RunLane's proven 6% iOS floor: 8 GiB iPhones sit at 10-14% system availability
        // during normal 3D combat with 3.5+ GiB of app headroom free, so >= 15% starved DemandCompile.
        int availPrewarm = HostMemoryBudget.DeviceAvailablePercent;
        if (availPrewarm >= 0 && availPrewarm < 6)
        {
            return;
        }

        ProgramPipelineState st = _info.State.Value;
        bool wantPoint = st.Topology == PrimitiveTopology.Points && _vertexDeclaresPointSize;
        int prewarmVsIdx = GetVertexVariantIndex(enablePointSize: wantPoint, flipVertY: initFlipVertY);
        if (Volatile.Read(ref _vertexVariantHandles[prewarmVsIdx]) == 0)
        {
            return;
        }
        var prewarmDesc = BuildPipelineDescFromProgramState(in st, _vertexVariantFirstVbSlots[prewarmVsIdx]);
        prewarmDesc.ArchiveOnlyFastLookup = 0;
        var key = BuildKeyFromDesc(in prewarmDesc, st.Topology, flipVertY: initFlipVertY, isMetal4: _shaderCache?.IsMetal4 ?? false);
        if (Volatile.Read(ref _failedGraphicsPipelines)?.ContainsKey(key) == true ||
            (curPsos != null && curPsos.ContainsKey(key)))
        {
            return;
        }
        var pending = GetOrCreatePendingGraphicsPipelines();
        UrgentDemandTicket ticket = new()
        {
            LaneState = useDemandLane ? UrgentDemandTicket.LaneDemand : UrgentDemandTicket.LaneBackgroundQueued,
        };
        if (!pending.TryAdd(key, ticket))
        {
            return;
        }

        Action onDropped = () =>
        {
            if (useDemandLane)
            {
                pending.TryRemove(new KeyValuePair<GraphicsPipelineKey, UrgentDemandTicket>(key, ticket));
                SignalWaiters();
            }
            else if (Interlocked.CompareExchange(
                         ref ticket.LaneState,
                         UrgentDemandTicket.LaneDropped,
                         UrgentDemandTicket.LaneBackgroundQueued) == UrgentDemandTicket.LaneBackgroundQueued)
            {
                pending.TryRemove(new KeyValuePair<GraphicsPipelineKey, UrgentDemandTicket>(key, ticket));
                SignalWaiters();
            }
        };

        _scheduler.Enqueue(() =>
        {
            if (!useDemandLane &&
                Interlocked.CompareExchange(
                    ref ticket.LaneState,
                    UrgentDemandTicket.LaneBackgroundRunning,
                    UrgentDemandTicket.LaneBackgroundQueued) != UrgentDemandTicket.LaneBackgroundQueued)
            {
                return;
            }
            try
            {
                if (Volatile.Read(ref _disposed) == 0 &&
                    Volatile.Read(ref _nativeReady) != 0)
                {
                    GetOrCreateGraphicsPipeline(in prewarmDesc, in key, trackSync: false);
                }
            }
            finally
            {
                pending.TryRemove(new KeyValuePair<GraphicsPipelineKey, UrgentDemandTicket>(key, ticket));
                SignalWaiters();
            }
        }, demand: useDemandLane, urgent: false, isUrgentCompute: false, onDropped: onDropped);
    }

    private void CompileDeferredSync(bool fromWorker)
    {
        lock (_compileSync)
        {
            if (Volatile.Read(ref _disposed) != 0)
            {
                Volatile.Write(ref _nativeFailed, 1);
                _status = ProgramLinkStatus.Failure;
                ReleaseDeferredStagesLocked();
                SignalWaiters();
                return;
            }
            if (Volatile.Read(ref _nativeReady) != 0 || Volatile.Read(ref _nativeFailed) != 0)
            {
                SignalWaiters();
                return;
            }

            DeferredStageRef[] stages = _deferredStages;
            bool keepVertexEntry = false;
            bool initFlipVertY = Volatile.Read(ref _preferredFlipVertY) != 0;
            bool initEnablePointSize = false;
            if (!_isCompute && stages != null && Volatile.Read(ref _preferredPointTopology) != 0)
            {
                for (int i = 0; i < stages.Length; i++)
                {
                    if (stages[i].Stage == ShaderStage.Vertex)
                    {
                        initEnablePointSize = stages[i].Entry.DeclaresPointSize;
                        break;
                    }
                }
            }
            int initVsIdx = GetVertexVariantIndex(enablePointSize: initEnablePointSize, flipVertY: initFlipVertY);
            try
            {
                bool allOk = stages != null && stages.Length > 0;
                DeferredStageRef? fastVs = null;
                DeferredStageRef? fastFs = null;
                bool allowParallelStages = !fromWorker || _scheduler.HasSyncCompile || !IsAsyncCompileEnabled || _scheduler.ActiveDemandWork <= _scheduler.EffectiveDemandWorkerCount;
                if (allOk && allowParallelStages && !_isCompute && stages.Length == 2)
                {
                    for (int i = 0; i < stages.Length; i++)
                    {
                        if (stages[i].Stage == ShaderStage.Vertex) fastVs = stages[i];
                        else if (stages[i].Stage == ShaderStage.Fragment) fastFs = stages[i];
                    }
                }

                if (fastVs.HasValue && fastFs.HasValue)
                {
                    bool haveVs = _shaderCache != null
                        ? _shaderCache.StagePool.TryRentStageBytes(fastVs.Value.Entry, out StageBytesLease vsLease)
                        : MetalDeferredStagePool.TryRentDecompressed(fastVs.Value.Entry, out vsLease);
                    StageBytesLease fsLease = default;
                    bool haveFs = haveVs && (_shaderCache != null
                        ? _shaderCache.StagePool.TryRentStageBytes(fastFs.Value.Entry, out fsLease)
                        : MetalDeferredStagePool.TryRentDecompressed(fastFs.Value.Entry, out fsLease));
                    try
                    {
                        if (!haveVs || !haveFs)
                        {
                            if (Interlocked.Increment(ref _silentStageFailWarnCount) <= 16)
                            {
                                Logger.Warning?.Print(LogClass.Gpu, $"Metal deferred stage byte read failed for stage {(!haveVs ? ShaderStage.Vertex : ShaderStage.Fragment)}.");
                            }
                            allOk = false;
                        }
                        else if (CompileVertexAndFragmentParallel(
                                     vsLease.Memory,
                                     fsLease.Memory,
                                     initFlipVertY,
                                     initEnablePointSize,
                                     out ulong vsHandle,
                                     out RbxMetalShaderBinding[] vsBindings,
                                     out uint vsFirstVb,
                                     out bool vsNeedsSizes,
                                     out ulong fsHandle,
                                     out RbxMetalShaderBinding[] fsBindings,
                                     out bool fsNeedsSizes))
                        {
                            PrepareBindingLayout(vsBindings, out uint vsSetsMask, out uint vsTboSetsMask, out int[] vsSetOffsets);
                            _vertexVariantBindings[initVsIdx] = vsBindings;
                            _vertexVariantSetsMasks[initVsIdx] = vsSetsMask;
                            _vertexVariantTboSetsMasks[initVsIdx] = vsTboSetsMask;
                            _vertexVariantSetOffsets[initVsIdx] = vsSetOffsets;
                            _vertexVariantFirstVbSlots[initVsIdx] = vsFirstVb;
                            _vertexVariantNeedsSizes[initVsIdx] = vsNeedsSizes;
                            Volatile.Write(ref _initialVertexVariantIdx, initVsIdx);
                            Volatile.Write(ref _vertexVariantHandles[initVsIdx], vsHandle);
                            Volatile.Write(ref _vertexVariantAttempted[initVsIdx], 1);
                            _vertexDeclaresPointSize = fastVs.Value.Entry.DeclaresPointSize;
                            _vertexStageKey = fastVs.Value.Key;
                            _vertexStageEntry = fastVs.Value.Entry;
                            PrepareBindingLayout(fsBindings, out uint fsSetsMask, out uint fsTboSetsMask, out int[] fsSetOffsets);
                            _fragmentShaderHandle = fsHandle;
                            _fragmentBindings = fsBindings;
                            _fragmentSetsMask = fsSetsMask;
                            _fragmentTboSetsMask = fsTboSetsMask;
                            _fragmentSetOffsets = fsSetOffsets;
                            _needsFragmentBufferSizes = fsNeedsSizes;
                        }
                        else
                        {
                            allOk = false;
                        }
                    }
                    finally
                    {
                        fsLease.Dispose();
                        vsLease.Dispose();
                    }
                }
                else if (allOk)
                {
                    for (int i = 0; i < stages.Length; i++)
                    {
                        DeferredStageRef stRef = stages[i];
                        bool haveSpv = _shaderCache != null
                            ? _shaderCache.StagePool.TryRentStageBytes(stRef.Entry, out StageBytesLease spvLease)
                            : MetalDeferredStagePool.TryRentDecompressed(stRef.Entry, out spvLease);
                        if (!haveSpv)
                        {
                            if (Interlocked.Increment(ref _silentStageFailWarnCount) <= 16)
                            {
                                Logger.Warning?.Print(LogClass.Gpu, $"Metal deferred stage byte read failed for stage {stRef.Stage}.");
                            }
                            allOk = false;
                            break;
                        }

                        RbxMetalShaderStage rhiStage = stRef.Stage switch
                        {
                            ShaderStage.Vertex => RbxMetalShaderStage.Vertex,
                            ShaderStage.Fragment => RbxMetalShaderStage.Fragment,
                            ShaderStage.Compute => RbxMetalShaderStage.Compute,
                            _ => RbxMetalShaderStage.Vertex,
                        };

                        bool stageCompiled;
                        ulong shaderHandle;
                        RbxMetalShaderBinding[] bindings;
                        uint firstVb;
                        bool needsSizes;
                        try
                        {
                            stageCompiled = CompileSingleStage(
                                spvLease.Span,
                                rhiStage,
                                enablePointSize: rhiStage == RbxMetalShaderStage.Vertex && initEnablePointSize,
                                flipVertY: rhiStage == RbxMetalShaderStage.Vertex && initFlipVertY,
                                out shaderHandle,
                                out bindings,
                                out firstVb,
                                out needsSizes,
                                out _);
                        }
                        finally
                        {
                            spvLease.Dispose();
                        }
                        if (!stageCompiled)
                        {
                            allOk = false;
                            break;
                        }

                        switch (stRef.Stage)
                        {
                            case ShaderStage.Vertex:
                                PrepareBindingLayout(bindings, out uint vsSetsMask, out uint vsTboSetsMask, out int[] vsSetOffsets);
                                _vertexVariantBindings[initVsIdx] = bindings;
                                _vertexVariantSetsMasks[initVsIdx] = vsSetsMask;
                                _vertexVariantTboSetsMasks[initVsIdx] = vsTboSetsMask;
                                _vertexVariantSetOffsets[initVsIdx] = vsSetOffsets;
                                _vertexVariantFirstVbSlots[initVsIdx] = firstVb;
                                _vertexVariantNeedsSizes[initVsIdx] = needsSizes;
                                Volatile.Write(ref _initialVertexVariantIdx, initVsIdx);
                                Volatile.Write(ref _vertexVariantHandles[initVsIdx], shaderHandle);
                                Volatile.Write(ref _vertexVariantAttempted[initVsIdx], 1);
                                _vertexDeclaresPointSize = stRef.Entry.DeclaresPointSize;
                                _vertexStageKey = stRef.Key;
                                _vertexStageEntry = stRef.Entry;
                                break;
                            case ShaderStage.Fragment:
                                PrepareBindingLayout(bindings, out uint fsSetsMask, out uint fsTboSetsMask, out int[] fsSetOffsets);
                                _fragmentShaderHandle = shaderHandle;
                                _fragmentBindings = bindings;
                                _fragmentSetsMask = fsSetsMask;
                                _fragmentTboSetsMask = fsTboSetsMask;
                                _fragmentSetOffsets = fsSetOffsets;
                                _needsFragmentBufferSizes = needsSizes;
                                break;
                            case ShaderStage.Compute:
                                PrepareBindingLayout(bindings, out uint csSetsMask, out uint csTboSetsMask, out int[] csSetOffsets);
                                _computeShaderHandle = shaderHandle;
                                _computeBindings = bindings;
                                _computeSetsMask = csSetsMask;
                                _computeTboSetsMask = csTboSetsMask;
                                _computeSetOffsets = csSetOffsets;
                                _needsComputeBufferSizes = needsSizes;
                                _hasComputeStorageWrite = ComputeHasStorageWriteBindings(bindings);
                                break;
                        }
                    }
                }

                if (allOk && _isCompute && _computeShaderHandle != 0)
                {
                    allOk = TryCreateComputePipelineLocked();
                }

                if (allOk && !_isCompute && Volatile.Read(ref _vertexVariantHandles[initVsIdx]) == 0)
                {
                    allOk = false;
                }

                if (allOk)
                {
                    keepVertexEntry = !_isCompute && _vertexStageEntry != null;
                    Volatile.Read(ref _failedGraphicsPipelines)?.Clear();
                    Volatile.Read(ref _archiveMissedPipelines)?.Clear();
                    Volatile.Write(ref _nativeReady, 1);
                    SignalWaiters();

                    if (fromWorker &&
                        Volatile.Read(ref _pendingDrawHintState) != 2 &&
                        Volatile.Read(ref _demandEscalated) == 0)
                    {
                        bool syncPrewarm = !IsAsyncCompileEnabled && _scheduler.ActiveDemandWork <= 6;
                        bool gameplayDemanded = syncPrewarm ||
                                                (_isGameplayActive?.Invoke() == true &&
                                                 Volatile.Read(ref _demandEscalated) != 0 &&
                                                 _scheduler.ActiveDemandWork <= (fromWorker ? 1 : 0));
                        TryEnqueueStatePrewarmLocked(initFlipVertY, initVsIdx, useDemandLane: gameplayDemanded);
                    }
                }
                else
                {
                    Volatile.Write(ref _nativeFailed, 1);
                    _status = ProgramLinkStatus.Failure;
                }
            }
            catch (Exception ex)
            {
                keepVertexEntry = false;
                Logger.Warning?.Print(LogClass.Gpu, $"Metal deferred shader compilation exception: {ex.Message}");
                Volatile.Write(ref _nativeFailed, 1);
                _status = ProgramLinkStatus.Failure;
            }
            finally
            {
                bool retainDiskStages = Volatile.Read(ref _nativeReady) != 0 &&
                                        !_isCompute &&
                                        _shaderCache != null &&
                                        _shaderCache.StagePool.IsDiskBacked;
                if (retainDiskStages)
                {
                    _vertexStageOwnedSeparately = false;
                }
                else
                {
                    _vertexStageOwnedSeparately = keepVertexEntry;
                    if (!keepVertexEntry)
                    {
                        _vertexStageEntry = null;
                        _vertexStageKey = default;
                    }
                    if (_deferredStages != null && _shaderCache != null)
                    {
                        for (int i = 0; i < _deferredStages.Length; i++)
                        {
                            DeferredStageRef stRef = _deferredStages[i];
                            if (keepVertexEntry && ReferenceEquals(stRef.Entry, _vertexStageEntry))
                            {
                                continue;
                            }
                            _shaderCache.StagePool.Release(stRef.Key);
                        }
                    }
                    _deferredStages = null;
                }
                SignalWaiters();
            }
        }
    }

    private unsafe bool TryCreateComputePipelineLocked()
    {
        Span<byte> err = stackalloc byte[1024];
        fixed (byte* errPtr = err)
        {
            int st = MetalRhiNative.ComputePipelineCreate(
                _device,
                _computeShaderHandle,
                _shaderCache?.NativeHandle ?? 0,
                out ulong pso,
                errPtr,
                err.Length);
            if (st == (int)RbxMetalStatus.Ok && pso != 0)
            {
                _computePipelineHandle = pso;
                _shaderCache?.NoteNewPipelineCompiled();
                return true;
            }
            if (st != (int)RbxMetalStatus.ErrCancelled)
            {
                Logger.Warning?.Print(LogClass.Gpu, $"Metal compute pipeline create failed ({st}): {ReadUtf8(err)}");
            }
            return false;
        }
    }

    private void CompileSync(bool fromWorker)
    {
        lock (_compileSync)
        {
            if (Volatile.Read(ref _disposed) != 0)
            {
                _sources = null;
                Volatile.Write(ref _nativeFailed, 1);
                _status = ProgramLinkStatus.Failure;
                SignalWaiters();
                return;
            }
            if (_status != ProgramLinkStatus.Incomplete)
            {
                SignalWaiters();
                return;
            }

            bool initFlipVertY = Volatile.Read(ref _preferredFlipVertY) != 0;
            bool initEnablePointSize = false;
            try
            {
                ShaderSource[] sources = _sources ?? Array.Empty<ShaderSource>();
                bool allOk = sources.Length > 0;
                if (allOk && !_isCompute && Volatile.Read(ref _preferredPointTopology) != 0)
                {
                    for (int i = 0; i < sources.Length; i++)
                    {
                        if (sources[i].Stage == ShaderStage.Vertex && sources[i].Language == TargetLanguage.Spirv)
                        {
                            initEnablePointSize = MetalDeferredStagePool.SpirvDeclaresPointSize(GetSpirvSpan(in sources[i]));
                            break;
                        }
                    }
                }
                int initVsIdx = GetVertexVariantIndex(enablePointSize: initEnablePointSize, flipVertY: initFlipVertY);
                ReadOnlyMemory<byte> vertexSpirv = default;
                ReadOnlyMemory<byte> parallelVsSpirv = default;
                ReadOnlyMemory<byte> parallelFsSpirv = default;
                bool allowParallelStages = !fromWorker || _scheduler.HasSyncCompile || !IsAsyncCompileEnabled || _scheduler.ActiveDemandWork <= _scheduler.EffectiveDemandWorkerCount;
                if (allOk && allowParallelStages && !_isCompute)
                {
                    bool validForParallel = true;
                    int vsCount = 0;
                    int fsCount = 0;
                    for (int i = 0; i < sources.Length; i++)
                    {
                        ShaderSource src = sources[i];
                        ReadOnlyMemory<byte> spvMem = GetSpirvMemory(in src);
                        if (spvMem.IsEmpty || spvMem.Length < 16 || src.Language != TargetLanguage.Spirv)
                        {
                            if (src.Stage is ShaderStage.Geometry or ShaderStage.TessellationControl or ShaderStage.TessellationEvaluation)
                            {
                                continue;
                            }
                            validForParallel = false;
                            break;
                        }
                        if (src.Stage == ShaderStage.Vertex) { parallelVsSpirv = spvMem; vsCount++; }
                        else if (src.Stage == ShaderStage.Fragment) { parallelFsSpirv = spvMem; fsCount++; }
                    }
                    if (!validForParallel || vsCount != 1 || fsCount != 1)
                    {
                        parallelVsSpirv = default;
                        parallelFsSpirv = default;
                    }
                }

                if (!parallelVsSpirv.IsEmpty && !parallelFsSpirv.IsEmpty)
                {
                    if (CompileVertexAndFragmentParallel(
                            parallelVsSpirv,
                            parallelFsSpirv,
                            initFlipVertY,
                            initEnablePointSize,
                            out ulong vsHandle,
                            out RbxMetalShaderBinding[] vsBindings,
                            out uint vsFirstVb,
                            out bool vsNeedsSizes,
                            out ulong fsHandle,
                            out RbxMetalShaderBinding[] fsBindings,
                            out bool fsNeedsSizes))
                    {
                        PrepareBindingLayout(vsBindings, out uint vsSetsMask, out uint vsTboSetsMask, out int[] vsSetOffsets);
                        _vertexVariantBindings[initVsIdx] = vsBindings;
                        _vertexVariantSetsMasks[initVsIdx] = vsSetsMask;
                        _vertexVariantTboSetsMasks[initVsIdx] = vsTboSetsMask;
                        _vertexVariantSetOffsets[initVsIdx] = vsSetOffsets;
                        _vertexVariantFirstVbSlots[initVsIdx] = vsFirstVb;
                        _vertexVariantNeedsSizes[initVsIdx] = vsNeedsSizes;
                        Volatile.Write(ref _initialVertexVariantIdx, initVsIdx);
                        Volatile.Write(ref _vertexVariantHandles[initVsIdx], vsHandle);
                        Volatile.Write(ref _vertexVariantAttempted[initVsIdx], 1);
                        vertexSpirv = parallelVsSpirv;
                        PrepareBindingLayout(fsBindings, out uint fsSetsMask, out uint fsTboSetsMask, out int[] fsSetOffsets);
                        _fragmentShaderHandle = fsHandle;
                        _fragmentBindings = fsBindings;
                        _fragmentSetsMask = fsSetsMask;
                        _fragmentTboSetsMask = fsTboSetsMask;
                        _fragmentSetOffsets = fsSetOffsets;
                        _needsFragmentBufferSizes = fsNeedsSizes;
                    }
                    else
                    {
                        allOk = false;
                    }
                }
                else for (int i = 0; i < sources.Length; i++)
                {
                    ShaderSource src = sources[i];
                    ReadOnlyMemory<byte> spvMem = GetSpirvMemory(in src);
                    if (spvMem.IsEmpty || spvMem.Length < 16 || src.Language != TargetLanguage.Spirv)
                    {
                        if (src.Stage is ShaderStage.Geometry or ShaderStage.TessellationControl or ShaderStage.TessellationEvaluation)
                        {
                            continue;
                        }
                        allOk = false;
                        break;
                    }

                    RbxMetalShaderStage rhiStage = src.Stage switch
                    {
                        ShaderStage.Vertex => RbxMetalShaderStage.Vertex,
                        ShaderStage.Fragment => RbxMetalShaderStage.Fragment,
                        ShaderStage.Compute => RbxMetalShaderStage.Compute,
                        _ => RbxMetalShaderStage.Vertex,
                    };

                    if (src.Stage is not ShaderStage.Vertex and not ShaderStage.Fragment and not ShaderStage.Compute)
                    {
                        continue;
                    }

                    if (!CompileSingleStage(
                            spvMem.Span,
                            rhiStage,
                            enablePointSize: rhiStage == RbxMetalShaderStage.Vertex && initEnablePointSize,
                            flipVertY: rhiStage == RbxMetalShaderStage.Vertex && initFlipVertY,
                            out ulong shaderHandle,
                            out var bindings,
                            out uint firstVb,
                            out bool needsSizes,
                            out _))
                    {
                        allOk = false;
                        break;
                    }

                    switch (src.Stage)
                    {
                        case ShaderStage.Vertex:
                            PrepareBindingLayout(bindings, out uint vsSetsMask, out uint vsTboSetsMask, out int[] vsSetOffsets);
                            _vertexVariantBindings[initVsIdx] = bindings;
                            _vertexVariantSetsMasks[initVsIdx] = vsSetsMask;
                            _vertexVariantTboSetsMasks[initVsIdx] = vsTboSetsMask;
                            _vertexVariantSetOffsets[initVsIdx] = vsSetOffsets;
                            _vertexVariantFirstVbSlots[initVsIdx] = firstVb;
                            _vertexVariantNeedsSizes[initVsIdx] = needsSizes;
                            Volatile.Write(ref _initialVertexVariantIdx, initVsIdx);
                            Volatile.Write(ref _vertexVariantHandles[initVsIdx], shaderHandle);
                            Volatile.Write(ref _vertexVariantAttempted[initVsIdx], 1);
                            vertexSpirv = spvMem;
                            break;
                        case ShaderStage.Fragment:
                            PrepareBindingLayout(bindings, out uint fsSetsMask, out uint fsTboSetsMask, out int[] fsSetOffsets);
                            _fragmentShaderHandle = shaderHandle;
                            _fragmentBindings = bindings;
                            _fragmentSetsMask = fsSetsMask;
                            _fragmentTboSetsMask = fsTboSetsMask;
                            _fragmentSetOffsets = fsSetOffsets;
                            _needsFragmentBufferSizes = needsSizes;
                            break;
                        case ShaderStage.Compute:
                            PrepareBindingLayout(bindings, out uint csSetsMask, out uint csTboSetsMask, out int[] csSetOffsets);
                            _computeShaderHandle = shaderHandle;
                            _computeBindings = bindings;
                            _computeSetsMask = csSetsMask;
                            _computeTboSetsMask = csTboSetsMask;
                            _computeSetOffsets = csSetOffsets;
                            _needsComputeBufferSizes = needsSizes;
                            _hasComputeStorageWrite = ComputeHasStorageWriteBindings(bindings);
                            break;
                    }
                }

                if (allOk && _isCompute && _computeShaderHandle != 0)
                {
                    allOk = TryCreateComputePipelineLocked();
                }

                if (allOk && !_isCompute && Volatile.Read(ref _vertexVariantHandles[initVsIdx]) == 0)
                {
                    allOk = false;
                }

                if (allOk && !vertexSpirv.IsEmpty)
                {
                    if (_shaderCache != null)
                    {
                        _vertexStageEntry = _shaderCache.StagePool.Acquire(vertexSpirv.Span, isVertex: true, out _vertexStageKey);
                        _vertexStageOwnedSeparately = true;
                        _vertexDeclaresPointSize = _vertexStageEntry.DeclaresPointSize;
                    }
                    else
                    {
                        _vertexSpirvFallback = vertexSpirv.ToArray();
                        _vertexDeclaresPointSize = MetalDeferredStagePool.SpirvDeclaresPointSize(vertexSpirv.Span);
                    }
                }

                _sources = null;
                if (allOk)
                {
                    Volatile.Write(ref _nativeReady, 1);
                    _status = ProgramLinkStatus.Success;
                }
                else
                {
                    Volatile.Write(ref _nativeFailed, 1);
                    _status = ProgramLinkStatus.Failure;
                }

                if (allOk &&
                    fromWorker &&
                    Volatile.Read(ref _pendingDrawHintState) != 2 &&
                    Volatile.Read(ref _demandEscalated) == 0)
                {
                    bool syncPrewarm = !IsAsyncCompileEnabled && _scheduler.ActiveDemandWork <= 6;
                    bool gameplayDemanded = syncPrewarm ||
                                            (_isGameplayActive?.Invoke() == true &&
                                             Volatile.Read(ref _demandEscalated) != 0 &&
                                             _scheduler.ActiveDemandWork <= (fromWorker ? 1 : 0));
                    TryEnqueueStatePrewarmLocked(
                        initFlipVertY,
                        initVsIdx,
                        useDemandLane: gameplayDemanded);
                }
            }
            catch (Exception ex)
            {
                Logger.Warning?.Print(LogClass.Gpu, $"Metal shader compilation exception: {ex.Message}");
                Volatile.Write(ref _nativeFailed, 1);
                _status = ProgramLinkStatus.Failure;
            }
            finally
            {
                _sources = null;
                SignalWaiters();
            }
        }
    }

    private bool CompileVertexAndFragmentParallel(
        ReadOnlyMemory<byte> vsMem,
        ReadOnlyMemory<byte> fsMem,
        bool initFlipVertY,
        bool initEnablePointSize,
        out ulong vsHandle,
        out RbxMetalShaderBinding[] vsBindings,
        out uint vsFirstVb,
        out bool vsNeedsSizes,
        out ulong fsHandle,
        out RbxMetalShaderBinding[] fsBindings,
        out bool fsNeedsSizes)
    {
        vsHandle = 0;
        vsBindings = Array.Empty<RbxMetalShaderBinding>();
        vsFirstVb = 0;
        vsNeedsSizes = false;
        fsHandle = 0;
        fsBindings = Array.Empty<RbxMetalShaderBinding>();
        fsNeedsSizes = false;

        int fsClaimed = 0;
        bool fsCompiled = false;
        ulong workerFsHandle = 0;
        RbxMetalShaderBinding[] workerFsBindings = Array.Empty<RbxMetalShaderBinding>();
        bool workerFsNeedsSizes = false;
        bool fsJoined = false;
        object fsLock = new();
        bool fsFinished = false;

        // Work-stealing urgent dispatch: the caller compiles VS on its own MTL4Compiler while an
        // idle DemandCompile worker OR a blocking RenderThread waiter (via TryHelpPendingParallelStage)
        // compiles FS in parallel on its own MTL4Compiler. If neither claims FS before VS finishes,
        // the caller steals FS inline with zero deadlock risk.
        var fsTicket = new UrgentDemandTicket
        {
            LaneState = UrgentDemandTicket.LaneDemand,
            Hits = int.MaxValue / 2,
        };
        Action fsWork = null;
        fsWork = () =>
        {
            if (Interlocked.CompareExchange(ref fsClaimed, 1, 0) != 0)
            {
                return;
            }
            Interlocked.CompareExchange(ref _pendingParallelStageHelp, null, fsWork);
            try
            {
                if (Volatile.Read(ref _disposed) == 0)
                {
                    fsCompiled = CompileSingleStage(
                        fsMem.Span,
                        RbxMetalShaderStage.Fragment,
                        enablePointSize: false,
                        flipVertY: false,
                        out workerFsHandle,
                        out workerFsBindings,
                        out _,
                        out workerFsNeedsSizes,
                        out _);
                }
            }
            catch
            {
                fsCompiled = false;
            }
            finally
            {
                lock (fsLock)
                {
                    fsFinished = true;
                    Monitor.PulseAll(fsLock);
                }
            }
        };
        Volatile.Write(ref _pendingParallelStageHelp, fsWork);
        SignalWaiters();
        _scheduler.EnqueueUrgent(fsWork, fsTicket);

        bool vsOk = false;
        bool succeeded = false;
        try
        {
            vsOk = CompileSingleStage(
                vsMem.Span,
                RbxMetalShaderStage.Vertex,
                enablePointSize: initEnablePointSize,
                flipVertY: initFlipVertY,
                out vsHandle,
                out vsBindings,
                out vsFirstVb,
                out vsNeedsSizes,
                out _);

            Interlocked.CompareExchange(ref _pendingParallelStageHelp, null, fsWork);
            if (Interlocked.CompareExchange(ref fsClaimed, 1, 0) == 0)
            {
                fsJoined = true;
                if (vsOk && Volatile.Read(ref _disposed) == 0)
                {
                    fsCompiled = CompileSingleStage(
                        fsMem.Span,
                        RbxMetalShaderStage.Fragment,
                        enablePointSize: false,
                        flipVertY: false,
                        out workerFsHandle,
                        out workerFsBindings,
                        out _,
                        out workerFsNeedsSizes,
                        out _);
                }
            }
            else
            {
                lock (fsLock)
                {
                    while (!fsFinished)
                    {
                        Monitor.Wait(fsLock);
                    }
                }
                fsJoined = true;
            }

            if (vsOk && fsCompiled && vsHandle != 0 && workerFsHandle != 0)
            {
                fsHandle = workerFsHandle;
                fsBindings = workerFsBindings;
                fsNeedsSizes = workerFsNeedsSizes;
                succeeded = true;
                return true;
            }
            return false;
        }
        finally
        {
            Interlocked.CompareExchange(ref _pendingParallelStageHelp, null, fsWork);
            if (!fsJoined && Interlocked.CompareExchange(ref fsClaimed, 1, 0) != 0)
            {
                lock (fsLock)
                {
                    while (!fsFinished)
                    {
                        Monitor.Wait(fsLock);
                    }
                }
            }
            if (!succeeded)
            {
                if (workerFsHandle != 0)
                {
                    MetalRhiNative.ShaderDestroy(_device, workerFsHandle);
                }
                if (vsHandle != 0)
                {
                    MetalRhiNative.ShaderDestroy(_device, vsHandle);
                    vsHandle = 0;
                }
            }
        }
    }

    private unsafe bool CompileSingleStage(
        ReadOnlySpan<byte> spirv,
        RbxMetalShaderStage stage,
        bool enablePointSize,
        bool flipVertY,
        out ulong shaderHandle,
        out RbxMetalShaderBinding[] bindings,
        out uint firstVbSlot,
        out bool needsBufferSizes,
        out int status)
    {
        shaderHandle = 0;
        bindings = Array.Empty<RbxMetalShaderBinding>();
        firstVbSlot = 0;
        needsBufferSizes = false;
        status = (int)RbxMetalStatus.Ok;

        Span<byte> err = stackalloc byte[1024];

        fixed (byte* spvPtr = spirv)
        fixed (byte* entryPtr = MainEntryUtf8)
        fixed (byte* errPtr = err)
        {
            var desc = new RbxMetalShaderCompileDesc
            {
                SpirvBytes = (nint)spvPtr,
                EntryPoint = (nint)entryPtr,
                SpecConstIds = nint.Zero,
                SpecConstValues = nint.Zero,
                SpirvByteLength = (uint)spirv.Length,
                Stage = (uint)stage,
                SpecConstCount = 0,
                PreciseMath = _preciseMath ? (byte)1 : (byte)0,
                FlipVertY = (stage == RbxMetalShaderStage.Vertex && flipVertY) ? (byte)1 : (byte)0,
                AllowDiscreteSets0To3 = 0,
                Reserved0 = (stage == RbxMetalShaderStage.Vertex && enablePointSize) ? MetalRhiNative.ShaderFlagEnablePointSize : (byte)0,
            };

            status = MetalRhiNative.ShaderCreateSpirv(_device, ref desc, out shaderHandle, errPtr, err.Length);
            if (status != (int)RbxMetalStatus.Ok || shaderHandle == 0)
            {
                if (status != (int)RbxMetalStatus.ErrCancelled)
                {
                    Logger.Warning?.Print(LogClass.Gpu, $"SPIRV-Cross Metal stage {stage} failed ({status}): {ReadUtf8(err)}");
                }
                return false;
            }
        }

        RbxMetalShaderBinding* rawBindings = stackalloc RbxMetalShaderBinding[MaxReflectedBindings];
        if (MetalRhiNative.ShaderGetBindings(
                _device,
                shaderHandle,
                rawBindings,
                MaxReflectedBindings,
                out uint count,
                out firstVbSlot,
                out byte needsSizesByte) == (int)RbxMetalStatus.Ok)
        {
            needsBufferSizes = needsSizesByte != 0;
            uint clamped = Math.Min(count, (uint)MaxReflectedBindings);
            if (clamped > 0)
            {
                bindings = new RbxMetalShaderBinding[clamped];
                for (int i = 0; i < (int)clamped; i++)
                {
                    bindings[i] = rawBindings[i];
                }
            }
        }

        _shaderCache?.NoteStageCompiled(
            stage,
            (uint)spirv.Length,
            _preciseMath,
            stage == RbxMetalShaderStage.Vertex && flipVertY,
            stage == RbxMetalShaderStage.Vertex && enablePointSize);
        if (stage == RbxMetalShaderStage.Fragment)
        {
            Volatile.Write(ref _fragmentMayDiscard, MetalDeferredStagePool.SpirvFragmentMayDiscard(spirv) ? 1 : 0);
        }
        return true;
    }

    internal static unsafe RbxMetalRenderPipelineDesc BuildPipelineDescFromProgramState(in ProgramPipelineState st, uint firstVbSlot)
    {
        RbxMetalPixelFormat dsFmt = st.DepthStencilEnable
            ? MetalFormatTable.ToPixelFormat(st.DepthStencilFormat)
            : RbxMetalPixelFormat.Invalid;
        uint depthFmt = dsFmt is RbxMetalPixelFormat.D16Unorm or RbxMetalPixelFormat.D32Float
            or RbxMetalPixelFormat.D24UnormS8 or RbxMetalPixelFormat.D32FloatS8
            ? (uint)dsFmt
            : 0u;
        uint stencilFmt = dsFmt is RbxMetalPixelFormat.S8Uint or RbxMetalPixelFormat.D24UnormS8
            or RbxMetalPixelFormat.D32FloatS8
            ? (uint)dsFmt
            : 0u;

        var desc = new RbxMetalRenderPipelineDesc
        {
            DepthFormat = depthFmt,
            StencilFormat = stencilFmt,
            SampleCount = 1u,
            TopologyClass = (uint)ToTopologyClass(st.Topology),
            AlphaToCoverage = st.AlphaToCoverageEnable ? (byte)1 : (byte)0,
            AlphaToOne = st.AlphaToOneEnable ? (byte)1 : (byte)0,
            RasterizationEnabled = st.RasterizerDiscard ? (byte)0 : (byte)1,
            ArchiveOnlyFastLookup = 0,
        };

        int lastColor = -1;
        bool hasAnyEligibleAttachment = depthFmt != 0u || stencilFmt != 0u;
        bool has32BitPerChannelColor = false;
        for (int i = 0; i < 8; i++)
        {
            if (st.AttachmentEnable[i])
            {
                RbxMetalPixelFormat cf = MetalFormatTable.ToPixelFormat(st.AttachmentFormats[i]);
                if (cf != RbxMetalPixelFormat.Invalid &&
                    !MetalFormatTable.IsCompressed(cf) &&
                    !MetalFormatTable.IsDepthOrStencil(cf) &&
                    cf != RbxMetalPixelFormat.Rgb9E5Float)
                {
                    lastColor = i;
                    hasAnyEligibleAttachment = true;
                    desc.ColorFormats[i] = (uint)cf;
                    if (cf is RbxMetalPixelFormat.R32Float or RbxMetalPixelFormat.R32Uint or RbxMetalPixelFormat.R32Sint
                        or RbxMetalPixelFormat.Rg32Float or RbxMetalPixelFormat.Rg32Uint or RbxMetalPixelFormat.Rg32Sint
                        or RbxMetalPixelFormat.Rgba32Float or RbxMetalPixelFormat.Rgba32Uint or RbxMetalPixelFormat.Rgba32Sint)
                    {
                        has32BitPerChannelColor = true;
                    }
                }
                else
                {
                    desc.ColorFormats[i] = 0u;
                }
            }
            else
            {
                desc.ColorFormats[i] = 0u;
            }

            var b = st.BlendDescriptors[i];
            var att = new RbxMetalBlendAttachment
            {
                Enable = b.Enable ? (byte)1 : (byte)0,
                WriteMask = (byte)(st.ColorWriteMask[i] & 0xFu),
                RgbOp = MetalFormatTable.ConvertBlendOp(b.ColorOp),
                AlphaOp = MetalFormatTable.ConvertBlendOp(b.AlphaOp),
                SrcRgb = MetalFormatTable.ConvertBlendFactor(b.ColorSrcFactor),
                DstRgb = MetalFormatTable.ConvertBlendFactor(b.ColorDstFactor),
                SrcAlpha = MetalFormatTable.ConvertBlendFactor(b.AlphaSrcFactor),
                DstAlpha = MetalFormatTable.ConvertBlendFactor(b.AlphaDstFactor),
            };
            RbxMetalDescHelpers.SetBlend(ref desc, i, in att);
        }
        desc.ColorCount = (uint)(lastColor + 1);
        int effSamples = hasAnyEligibleAttachment ? Math.Max(1, st.SamplesCount) : 1;
        if (effSamples > 1 && (OperatingSystem.IsIOS() || OperatingSystem.IsTvOS()) && has32BitPerChannelColor)
        {
            effSamples = 1;
        }
        desc.SampleCount = (uint)effSamples;

        // Build vertex descriptors matching slot compaction (slot firstVbSlot reserved for IsZero constant buffer).
        Span<int> bufferSlotMap = stackalloc int[32];
        bufferSlotMap.Fill(-1);
        uint nextCompactSlot = firstVbSlot + 1u;
        bool usesZeroSlot = false;

        int attribCount = Math.Min(st.VertexAttribCount, 32);
        for (int i = 0; i < attribCount; i++)
        {
            VertexAttribDescriptor va = st.VertexAttribs[i];
            uint mslVbSlot;
            if (va.IsZero)
            {
                mslVbSlot = firstVbSlot;
                usesZeroSlot = true;
            }
            else
            {
                int idx = Math.Clamp(va.BufferIndex, 0, 31);
                if (bufferSlotMap[idx] < 0)
                {
                    bufferSlotMap[idx] = (int)Math.Min(28u, nextCompactSlot++);
                }
                mslVbSlot = (uint)bufferSlotMap[idx];
            }

            var nativeVa = new RbxMetalVertexAttrib
            {
                Location = (uint)i,
                BufferSlot = mslVbSlot,
                Offset = (uint)Math.Max(0, va.Offset),
                VertexFormat = (uint)MetalFormatTable.ToVertexFormat(va.Format),
            };
            RbxMetalDescHelpers.SetAttrib(ref desc, i, in nativeVa);
        }
        desc.AttribCount = (uint)attribCount;

        uint layoutCount = 0;
        if (usesZeroSlot)
        {
            RbxMetalDescHelpers.SetVbLayout(ref desc, (int)layoutCount++, new RbxMetalVertexBufferLayout
            {
                Slot = firstVbSlot,
                Stride = 16u,
                StepFunction = 2u, // Constant
                StepRate = 0u,
            });
        }

        int vbCount = Math.Min(st.VertexBufferCount, 32);
        for (int i = 0; i < 32 && layoutCount < 32u; i++)
        {
            if (bufferSlotMap[i] < 0) continue;
            BufferPipelineDescriptor vb = i < vbCount ? st.VertexBuffers[i] : default;
            uint stride = (uint)Math.Max(0, vb.Stride);
            uint stepFn = vb.Divisor > 0 ? 1u : (stride == 0u ? 2u : 0u);
            uint stepRate = vb.Divisor > 0 ? (uint)vb.Divisor : (stepFn == 2u ? 0u : 1u);
            RbxMetalDescHelpers.SetVbLayout(ref desc, (int)layoutCount++, new RbxMetalVertexBufferLayout
            {
                Slot = (uint)bufferSlotMap[i],
                Stride = stride,
                StepFunction = stepFn,
                StepRate = stepRate,
            });
        }
        desc.VbLayoutCount = layoutCount;

        return desc;
    }

    internal static unsafe GraphicsPipelineKey BuildKeyFromDesc(in RbxMetalRenderPipelineDesc desc, PrimitiveTopology topology, bool flipVertY = true, bool isMetal4 = false)
        => BuildKeyFromDescAndClass(in desc, ToTopologyClass(topology), flipVertY, isMetal4);

    internal static unsafe GraphicsPipelineKey BuildKeyFromDescAndClass(in RbxMetalRenderPipelineDesc desc, RbxMetalTopologyClass topologyClass, bool flipVertY = true, bool isMetal4 = false)
    {
        ulong fmtHash = 14695981039346656037ul;
        ulong blendHash = 14695981039346656037ul;
        int cc = (int)Math.Min(desc.ColorCount, 8u);
        for (int i = 0; i < 8; i++)
        {
            fmtHash = (fmtHash ^ desc.ColorFormats[i]) * 1099511628211ul;
        }
        for (int i = 0; i < cc; i++)
        {
            var b = RbxMetalDescHelpers.GetBlend(in desc, i);
            ulong bp = b.Enable | ((ulong)b.WriteMask << 8) | ((ulong)b.RgbOp << 16) | ((ulong)b.AlphaOp << 24)
                     | ((ulong)b.SrcRgb << 32) | ((ulong)b.DstRgb << 40) | ((ulong)b.SrcAlpha << 48) | ((ulong)b.DstAlpha << 56);
            blendHash = (blendHash ^ bp) * 1099511628211ul;
        }

        ulong vtxHash = 14695981039346656037ul;
        vtxHash = (vtxHash ^ desc.AttribCount) * 1099511628211ul;
        vtxHash = (vtxHash ^ desc.VbLayoutCount) * 1099511628211ul;
        for (int i = 0; i < (int)Math.Min(desc.AttribCount, 32u); i++)
        {
            var va = RbxMetalDescHelpers.GetAttrib(in desc, i);
            ulong p = va.Location | ((ulong)va.BufferSlot << 8) | ((ulong)va.Offset << 16) | ((ulong)va.VertexFormat << 40);
            vtxHash = (vtxHash ^ p) * 1099511628211ul;
        }
        for (int i = 0; i < (int)Math.Min(desc.VbLayoutCount, 32u); i++)
        {
            var vb = RbxMetalDescHelpers.GetVbLayout(in desc, i);
            ulong p = vb.Slot | ((ulong)vb.Stride << 8) | ((ulong)vb.StepFunction << 40) | ((ulong)vb.StepRate << 48);
            vtxHash = (vtxHash ^ p) * 1099511628211ul;
        }

        return new GraphicsPipelineKey(
            desc.SampleCount,
            desc.ColorCount,
            isMetal4 ? RbxMetalPixelFormat.Invalid : (RbxMetalPixelFormat)desc.DepthFormat,
            isMetal4 ? RbxMetalPixelFormat.Invalid : (RbxMetalPixelFormat)desc.StencilFormat,
            fmtHash,
            blendHash,
            vtxHash,
            topologyClass,
            desc.AlphaToCoverage,
            desc.AlphaToOne,
            desc.RasterizationEnabled,
            flipVertY ? (byte)1 : (byte)0);
    }

    internal static RbxMetalTopologyClass ToTopologyClass(PrimitiveTopology topology) => topology switch
    {
        PrimitiveTopology.Points => RbxMetalTopologyClass.Point,
        PrimitiveTopology.Lines or PrimitiveTopology.LineLoop or PrimitiveTopology.LineStrip
            or PrimitiveTopology.LinesAdjacency or PrimitiveTopology.LineStripAdjacency => RbxMetalTopologyClass.Line,
        _ => RbxMetalTopologyClass.Triangle,
    };

    private static string ReadUtf8(ReadOnlySpan<byte> buffer)
    {
        int len = buffer.IndexOf((byte)0);
        if (len < 0) len = buffer.Length;
        return len == 0 ? string.Empty : Encoding.UTF8.GetString(buffer.Slice(0, len));
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;

        SignalWaiters();
        lock (_compileSync)
        {
            Volatile.Write(ref _lastPsoHandle, 0);
            if (Interlocked.Exchange(ref _aotRetainedSlotHeld, 0) != 0)
            {
                _shaderCache?.ReleaseAotRetainedSlot();
            }
            if (Interlocked.Exchange(ref _aotStageOnlyRetainedSlotHeld, 0) != 0)
            {
                _shaderCache?.ReleaseAotStageOnlyRetainedSlot();
            }
            ReleaseDeferredStagesLocked();
            ReleaseVertexStageEntryLocked();
            _sources = null;
            Volatile.Read(ref _failedGraphicsPipelines)?.Clear();
            Volatile.Read(ref _archiveMissedPipelines)?.Clear();

            var dispPsos = Volatile.Read(ref _graphicsPipelines);
            if (dispPsos != null)
            {
                foreach (ulong pso in dispPsos.Values)
                {
                    if (pso != 0) MetalRhiNative.PipelineDestroy(_device, pso);
                }
                dispPsos.Clear();
            }

            ulong cp = Interlocked.Exchange(ref _computePipelineHandle, 0);
            if (cp != 0) MetalRhiNative.PipelineDestroy(_device, cp);

            for (int i = 0; i < _vertexVariantHandles.Length; i++)
            {
                ulong vs = Interlocked.Exchange(ref _vertexVariantHandles[i], 0);
                if (vs != 0) MetalRhiNative.ShaderDestroy(_device, vs);
            }

            ulong fs = Interlocked.Exchange(ref _fragmentShaderHandle, 0);
            if (fs != 0) MetalRhiNative.ShaderDestroy(_device, fs);

            ulong cs = Interlocked.Exchange(ref _computeShaderHandle, 0);
            if (cs != 0) MetalRhiNative.ShaderDestroy(_device, cs);
        }

        _onDisposed?.Invoke();
    }
}
