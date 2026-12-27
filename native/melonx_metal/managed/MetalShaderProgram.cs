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

    public static void SetColorAttachment(ref RbxMetalRenderPassDesc desc, int index, in RbxMetalColorAttachment att)
    {
        if ((uint)index >= 8u) return;
        fixed (byte* basePtr = desc.ColorsBytes)
        {
            ((RbxMetalColorAttachment*)basePtr)[index] = att;
        }
    }
}

internal sealed partial class MetalCompileScheduler : IDisposable
{
    private const int CompileWorkerStackBytes = 4 * 1024 * 1024;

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

    private readonly ConcurrentQueue<Action> _urgentDemandQueue = new();
    private readonly ConcurrentQueue<Action> _normalDemandQueue = new();
    private readonly SemaphoreSlim _demandSignal = new(0);
    private readonly BlockingCollection<Action> _backgroundQueue = new();
    private readonly ConcurrentQueue<Func<bool>> _aotQueue = new();
    private readonly ConcurrentQueue<Func<bool>> _aotStageQueue = new();
    private readonly SemaphoreSlim _aotSignal = new(0);
    private readonly Thread[] _demandThreads;
    private readonly Thread[] _backgroundThreads;
    private readonly Thread[] _aotThreads;
    private readonly CancellationTokenSource _shutdownCts = new();
    private readonly Func<bool> _isGameplayActive;
    private readonly Func<ulong> _getDeviceAllocatedBytes;
    private volatile bool _disposed;
    private int _activeDemandWork;
    private int _activeSyncCompiles;
    private long _lastForegroundCompileTicks;

    public void EnterSyncCompile() => Interlocked.Increment(ref _activeSyncCompiles);
    public void ExitSyncCompile()
    {
        Volatile.Write(ref _lastForegroundCompileTicks, Stopwatch.GetTimestamp());
        Interlocked.Decrement(ref _activeSyncCompiles);
    }

    public bool HasSyncCompile => Volatile.Read(ref _activeSyncCompiles) > 0;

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

    public MetalCompileScheduler(Func<bool> isGameplayActive = null, Func<ulong> getDeviceAllocatedBytes = null)
    {
        _isGameplayActive = isGameplayActive;
        _getDeviceAllocatedBytes = getDeviceAllocatedBytes;
        // Cap in-game demand shader workers to 2 max so each thread owns 1 dedicated MTL4Compiler
        // without multiplying concurrent MTLCompilerService XPC memory spikes.
        const int demandCount = 2;
        _demandThreads = new Thread[demandCount];
        for (int i = 0; i < _demandThreads.Length; i++)
        {
            _demandThreads[i] = new Thread(RunDemandLane, CompileWorkerStackBytes)
            {
                Name = $"Metal.DemandCompile.{i}",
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

    public void Enqueue(Action work, bool demand, bool urgent = false)
    {
        if (_disposed || work == null) return;
        try
        {
            if (demand)
            {
                Interlocked.Increment(ref _activeDemandWork);
                if (urgent)
                {
                    _urgentDemandQueue.Enqueue(work);
                }
                else
                {
                    _normalDemandQueue.Enqueue(work);
                }
                _demandSignal.Release();
            }
            else
            {
                _backgroundQueue.Add(work);
            }
        }
        catch (InvalidOperationException)
        {
        }
    }

    private void RunDemandLane()
    {
        TrySetDarwinThreadQos(QosClassUserInitiated);
        try
        {
            int urgentStreak = 0;
            while (!_disposed && !_shutdownCts.IsCancellationRequested)
            {
                _demandSignal.Wait(_shutdownCts.Token);
                if (_disposed || _shutdownCts.IsCancellationRequested) break;
                Action work = null;
                if (urgentStreak >= 3 && _normalDemandQueue.TryDequeue(out work))
                {
                    urgentStreak = 0;
                }
                else if (_urgentDemandQueue.TryDequeue(out work))
                {
                    urgentStreak++;
                }
                else if (_normalDemandQueue.TryDequeue(out work))
                {
                    urgentStreak = 0;
                }
                if (work != null)
                {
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
                        Volatile.Write(ref _lastForegroundCompileTicks, Stopwatch.GetTimestamp());
                        Interlocked.Decrement(ref _activeDemandWork);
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
    private const ulong AotSecondaryMaxDeviceAllocatedBytes = 512UL * 1024UL * 1024UL;

    private static ulong GetAotMaxDeviceAllocatedBytes()
    {
        ulong availBytes = HostMemoryBudget.AvailableBytes;
        if (availBytes >= AotGenerousHeadroomBytes) return AotGenerousMaxDeviceAllocatedBytes;
        if (availBytes >= AotComfortableHeadroomBytes) return AotComfortableMaxDeviceAllocatedBytes;
        return AotMaxDeviceAllocatedBytes;
    }

    private bool IsAotAllowedByMemory(bool isStageOnly, bool secondaryWorker)
    {
        // Pause secondary worker and speculative stage-only AOT preload after the first Present:
        // Segment 78 showed dual-lane AOT hanging in Metal+0x29cc0 and contending with RenderThread.
        // Single-lane zero-XPC archive-only preload (worker 0, isStageOnly == false) remains allowed
        // so menu/loading screens hydrate archived PSOs instead of spiking skip[2] (1,802 in Seg 79).
        if ((isStageOnly || secondaryWorker) && _isGameplayActive?.Invoke() == true)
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
            return avail < 0 || avail >= 20;
        }
        if (avail < 0) return true;
        // On 8 GiB iOS devices, heavy titles sit at 6-7% system availability while still keeping
        // 2.3-2.8 GiB of free process headroom. Allow zero-XPC archive AOT preload down to 5%
        // whenever process headroom >= 1 GiB; keep strict 8/9% gates if headroom drops below 1 GiB.
        bool ampleHeadroom = HostMemoryBudget.AvailableBytes >= AotComfortableHeadroomBytes;
        int minAvail = isStageOnly ? 9 : (ampleHeadroom ? 7 : 8);
        return avail >= minAvail;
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
        if (_disposed || work == null) return;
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
        while (_backgroundQueue.TryTake(out _))
        {
            drained++;
        }
        return drained;
    }

    public int DrainPendingAotWork()
    {
        int drained = 0;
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
        TrySetDarwinThreadQos(QosClassUtility);
        try
        {
            int consecutiveSkips = 0;
            int consecutiveHits = 0;
            while (!_disposed && !_shutdownCts.IsCancellationRequested)
            {
                bool gameplayAtEntry = _isGameplayActive?.Invoke() == true;
                if (workerIndex > 0)
                {
                    if (gameplayAtEntry || !IsAotAllowedByMemory(isStageOnly: false, secondaryWorker: true))
                    {
                        if (_shutdownCts.Token.WaitHandle.WaitOne(500)) return;
                        continue;
                    }
                }
                if (gameplayAtEntry && _aotQueue.IsEmpty)
                {
                    // Avoid spinning on semaphore tokens belonging to paused stage-only work.
                    if (_shutdownCts.Token.WaitHandle.WaitOne(500)) return;
                    continue;
                }
                _aotSignal.Wait(_shutdownCts.Token);
                if (_disposed || _shutdownCts.IsCancellationRequested) return;

                bool isStageOnly = false;
                Func<bool> work = null;
                if (!_aotQueue.TryDequeue(out work))
                {
                    if (_isGameplayActive?.Invoke() != true && _aotStageQueue.TryDequeue(out work))
                    {
                        isStageOnly = true;
                    }
                }
                if (work == null) continue;

                bool skipUnderPressure = false;
                while (!_disposed && !_shutdownCts.IsCancellationRequested)
                {
                    bool gameplay = _isGameplayActive?.Invoke() == true;
                    if (gameplay && isStageOnly)
                    {
                        skipUnderPressure = true;
                        break;
                    }
                    long quietMs = gameplay ? 150L : 50L;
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
                        if (_shutdownCts.Token.WaitHandle.WaitOne(50)) return;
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
                    bool gameplay = _isGameplayActive?.Invoke() == true;
                    if (!gameplay)
                    {
                        if ((++consecutiveHits & 3) == 0)
                        {
                            if (_shutdownCts.Token.WaitHandle.WaitOne(1)) return;
                        }
                    }
                    else
                    {
                        consecutiveHits = 0;
                        int postAvail = HostMemoryBudget.DeviceAvailablePercent;
                        int paceMs = (postAvail < 0 || postAvail >= 8)
                            ? 4
                            : (isStageOnly ? 15 : 10);
                        if (_shutdownCts.Token.WaitHandle.WaitOne(paceMs)) return;
                    }
                }
                else if ((++consecutiveSkips & 127) == 0)
                {
                    // Zero-XPC misses scan thousands of unarchived programs in milliseconds;
                    // yield periodically without sleeping 20 ms per miss.
                    if (_isGameplayActive?.Invoke() == true)
                    {
                        if (_shutdownCts.Token.WaitHandle.WaitOne(1)) return;
                    }
                    else
                    {
                        Thread.Yield();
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

    private void RunLane(BlockingCollection<Action> queue, string laneName)
    {
        TrySetDarwinThreadQos(QosClassUtility);
        try
        {
            foreach (Action work in queue.GetConsumingEnumerable(_shutdownCts.Token))
            {
                while (!_disposed && !_shutdownCts.IsCancellationRequested)
                {
                    if (HasHighPriorityCompile || !IsQuietSinceForeground(500))
                    {
                        if (_shutdownCts.Token.WaitHandle.WaitOne(50)) return;
                        continue;
                    }
                    // Allow disk-cached compute shader precompilation when device available RAM >= 6%
                    // (Hogwarts 3D gameplay sits at 7-11% available RAM on 8 GiB iOS; >= 12% starved
                    // cached compute shaders until DispatchCompute stalled synchronously for 300-950 ms).
                    int avail = HostMemoryBudget.DeviceAvailablePercent;
                    if (avail < 0 || avail >= 6) break;
                    if (_shutdownCts.Token.WaitHandle.WaitOne(250)) return;
                }
                if (_disposed || _shutdownCts.IsCancellationRequested) return;
                try
                {
                    work();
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
        _backgroundQueue.CompleteAdding();
        while (_urgentDemandQueue.TryDequeue(out _)) { }
        while (_normalDemandQueue.TryDequeue(out _)) { }
        while (_aotQueue.TryDequeue(out _)) { }
        while (_aotStageQueue.TryDequeue(out _)) { }
        while (_backgroundQueue.TryTake(out _)) { }
        bool allJoined = true;
        for (int i = 0; i < _demandThreads.Length; i++) allJoined &= _demandThreads[i].Join(millisecondsTimeout: 3000);
        for (int i = 0; i < _backgroundThreads.Length; i++) allJoined &= _backgroundThreads[i].Join(millisecondsTimeout: 3000);
        for (int i = 0; i < _aotThreads.Length; i++) allJoined &= _aotThreads[i].Join(millisecondsTimeout: 3000);
        if (allJoined)
        {
            _demandSignal.Dispose();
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
    private static readonly ArrayPool<byte> s_sohScratchPool = ArrayPool<byte>.Create(SohScratchMaxBytes, 16);

    private static void RentScratch(int length, out MemoryOwner<byte> owner, out byte[] sohBuf, out Span<byte> span)
    {
        if (length <= SohScratchMaxBytes)
        {
            owner = null;
            sohBuf = s_sohScratchPool.Rent(length);
            span = sohBuf.AsSpan(0, length);
        }
        else
        {
            owner = MemoryOwner<byte>.Rent(length);
            sohBuf = null;
            span = owner.Span.Slice(0, length);
        }
    }

    private static void ReturnScratch(MemoryOwner<byte> owner, byte[] sohBuf)
    {
        owner?.Dispose();
        if (sohBuf != null)
        {
            s_sohScratchPool.Return(sohBuf);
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
    }

    private readonly object _lock = new();
    private readonly Dictionary<StageBlobKey, StageBlobEntry> _entries = new();
    private readonly Dictionary<StageBlobKey, (long Offset, bool DeclaresPointSize)> _diskIndex = new();
    private SafeFileHandle _spillHandle;
    private string _spillPath;
    private string _diskIndexPath;
    private long _spillOffset;
    private bool _indexDirty;

    private const ulong DiskIndexMagic = 0x5354474958313031UL; // "STGIX101"
    private const uint DiskIndexVersion = 1u;
    private const long MaxSpillFileBytes = 256L * 1024L * 1024L;
    private const int MaxDiskIndexEntries = 65536;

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
                string path = Path.Combine(cacheDir, "stages_v1.bin");
                string idxPath = Path.Combine(cacheDir, "stages_v1.idx");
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
                        byte[] rawIdx = File.ReadAllBytes(idxPath);
                        if (rawIdx.Length >= 24)
                        {
                            ulong magic = BinaryPrimitives.ReadUInt64LittleEndian(rawIdx.AsSpan(0, 8));
                            uint ver = BinaryPrimitives.ReadUInt32LittleEndian(rawIdx.AsSpan(8, 4));
                            uint count = BinaryPrimitives.ReadUInt32LittleEndian(rawIdx.AsSpan(12, 4));
                            long recordedLen = BinaryPrimitives.ReadInt64LittleEndian(rawIdx.AsSpan(16, 8));
                            int recSize = 32; // hi(8) + lo(8) + rawLen(4) + pad/flags(4) + offset(8)
                            int maxCount = (rawIdx.Length - 24) / recSize;
                            if (magic == DiskIndexMagic &&
                                ver == DiskIndexVersion &&
                                recordedLen > 0 &&
                                recordedLen <= fileLen &&
                                count <= (uint)Math.Min(maxCount, MaxDiskIndexEntries))
                            {
                                _diskIndex.EnsureCapacity((int)count);
                                bool ok = true;
                                for (int i = 0; i < (int)count; i++)
                                {
                                    int off = 24 + i * recSize;
                                    ulong hi = BinaryPrimitives.ReadUInt64LittleEndian(rawIdx.AsSpan(off, 8));
                                    ulong lo = BinaryPrimitives.ReadUInt64LittleEndian(rawIdx.AsSpan(off + 8, 8));
                                    int rawLen = BinaryPrimitives.ReadInt32LittleEndian(rawIdx.AsSpan(off + 16, 4));
                                    byte declPs = rawIdx[off + 20];
                                    long fOff = BinaryPrimitives.ReadInt64LittleEndian(rawIdx.AsSpan(off + 24, 8));
                                    if (rawLen <= 0 || fOff < 0 || fOff > recordedLen || rawLen > (recordedLen - fOff))
                                    {
                                        ok = false;
                                        break;
                                    }
                                    _diskIndex[new StageBlobKey(hi, lo, rawLen)] = (fOff, declPs != 0);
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
        string idxPath;
        byte[] data;
        lock (_lock)
        {
            if (!_indexDirty || !IsDiskBacked || string.IsNullOrWhiteSpace(_diskIndexPath) || _diskIndex.Count == 0)
            {
                return;
            }
            idxPath = _diskIndexPath;
            int count = _diskIndex.Count;
            const int recSize = 32;
            data = new byte[24 + count * recSize];
            BinaryPrimitives.WriteUInt64LittleEndian(data.AsSpan(0, 8), DiskIndexMagic);
            BinaryPrimitives.WriteUInt32LittleEndian(data.AsSpan(8, 4), DiskIndexVersion);
            BinaryPrimitives.WriteUInt32LittleEndian(data.AsSpan(12, 4), (uint)count);
            BinaryPrimitives.WriteInt64LittleEndian(data.AsSpan(16, 8), _spillOffset);
            int i = 0;
            foreach (var kv in _diskIndex)
            {
                int off = 24 + i * recSize;
                BinaryPrimitives.WriteUInt64LittleEndian(data.AsSpan(off, 8), kv.Key.HashHi);
                BinaryPrimitives.WriteUInt64LittleEndian(data.AsSpan(off + 8, 8), kv.Key.HashLo);
                BinaryPrimitives.WriteInt32LittleEndian(data.AsSpan(off + 16, 4), kv.Key.RawLength);
                data[off + 20] = kv.Value.DeclaresPointSize ? (byte)1 : (byte)0;
                BinaryPrimitives.WriteInt64LittleEndian(data.AsSpan(off + 24, 8), kv.Value.Offset);
                i++;
            }
            _indexDirty = false;
        }
        try
        {
            string tmpPath = idxPath + ".tmp";
            File.WriteAllBytes(tmpPath, data);
            File.Move(tmpPath, idxPath, overwrite: true);
        }
        catch
        {
            lock (_lock) { _indexDirty = true; }
        }
    }

    public static bool HasValidSpirvHeader(byte[] bytes)
    {
        return bytes != null &&
               bytes.Length >= 20 &&
               (bytes.Length & 3) == 0 &&
               BinaryPrimitives.ReadUInt32LittleEndian(bytes) == 0x07230203u;
    }

    public static bool SpirvDeclaresPointSize(byte[] bytes)
    {
        if (!HasValidSpirvHeader(bytes)) return false;
        ReadOnlySpan<uint> words = MemoryMarshal.Cast<byte, uint>(bytes.AsSpan());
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

    public StageBlobEntry Acquire(byte[] rawSpirv, bool isVertex, out StageBlobKey key)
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
                    storedLength: rawSpirv.Length,
                    rawLength: rawSpirv.Length,
                    compressed: false,
                    declaresPointSize: isVertex && diskLoc.DeclaresPointSize);
                _entries.Add(key, reusedEntry);
                return reusedEntry;
            }
        }

        bool declaresPointSize = isVertex && SpirvDeclaresPointSize(rawSpirv);
        if (IsDiskBacked)
        {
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
                        storedLength: rawSpirv.Length,
                        rawLength: rawSpirv.Length,
                        compressed: false,
                        declaresPointSize: isVertex && racedLoc.DeclaresPointSize);
                    _entries.Add(key, reusedEntry);
                    return reusedEntry;
                }

                SafeFileHandle spill = Volatile.Read(ref _spillHandle);
                if (spill != null && !spill.IsInvalid && !spill.IsClosed &&
                    _spillOffset + rawSpirv.Length <= MaxSpillFileBytes &&
                    _diskIndex.Count < MaxDiskIndexEntries)
                {
                    try
                    {
                        long writeOffset = _spillOffset;
                        RandomAccess.Write(spill, rawSpirv, writeOffset);
                        _spillOffset = writeOffset + rawSpirv.Length;
                        _diskIndex[key] = (writeOffset, declaresPointSize);
                        _indexDirty = true;
                        var diskEntry = new StageBlobEntry(
                            payload: null,
                            fileOffset: writeOffset,
                            storedLength: rawSpirv.Length,
                            rawLength: rawSpirv.Length,
                            compressed: false,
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

        byte[] payload = rawSpirv;
        bool compressed = false;
        if (rawSpirv.Length >= 512)
        {
            using var ms = MemoryStreamManager.Shared.GetStream();
            using (var ds = new DeflateStream(ms, CompressionLevel.Fastest, leaveOpen: true))
            {
                ds.Write(rawSpirv, 0, rawSpirv.Length);
            }
            if (ms.Length < rawSpirv.Length)
            {
                payload = ms.ToArray();
                compressed = true;
            }
        }

        lock (_lock)
        {
            if (_entries.TryGetValue(key, out StageBlobEntry raced))
            {
                raced.RefCount++;
                return raced;
            }

            var created = new StageBlobEntry(payload, 0L, payload.Length, rawSpirv.Length, compressed, declaresPointSize);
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

        RentScratch(entry.RawLength, out MemoryOwner<byte> owner, out byte[] sohBuf, out Span<byte> outSpan);
        try
        {
            if (DecompressInto(entry.Payload, outSpan, out int readTotal) && readTotal >= 20)
            {
                lease = owner != null
                    ? StageBytesLease.FromOwner(owner, readTotal)
                    : StageBytesLease.FromSohPool(sohBuf, readTotal, s_sohScratchPool);
                return true;
            }
        }
        catch
        {
        }
        ReturnScratch(owner, sohBuf);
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

        RentScratch(entry.StoredLength, out MemoryOwner<byte> rawOwner, out byte[] rawSoh, out Span<byte> rawSpan);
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
                    : StageBytesLease.FromSohPool(rawSoh, read, s_sohScratchPool);
                return true;
            }

            RentScratch(entry.RawLength, out MemoryOwner<byte> outOwner, out byte[] outSoh, out Span<byte> outSpan);
            bool keepOut = false;
            try
            {
                if (DecompressInto(rawSpan.Slice(0, entry.StoredLength), outSpan, out int readTotal) && readTotal >= 20)
                {
                    keepOut = true;
                    lease = outOwner != null
                        ? StageBytesLease.FromOwner(outOwner, readTotal)
                        : StageBytesLease.FromSohPool(outSoh, readTotal, s_sohScratchPool);
                    return true;
                }
                return false;
            }
            finally
            {
                if (!keepOut) ReturnScratch(outOwner, outSoh);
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
            if (!keepRaw) ReturnScratch(rawOwner, rawSoh);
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

        RentScratch(entry.StoredLength, out MemoryOwner<byte> rawOwner, out byte[] rawSoh, out Span<byte> rawSpan);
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
            ReturnScratch(rawOwner, rawSoh);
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

    internal static void ComputeStageHash(byte[] data, out ulong hi, out ulong lo)
    {
        ulong fnv = 14695981039346656037ul;
        ulong alt = 0x9e3779b97f4a7c15ul ^ (ulong)data.Length;
        ReadOnlySpan<ulong> words = MemoryMarshal.Cast<byte, ulong>(data.AsSpan());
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

    private readonly ulong _device;
    private string _archivePath;
    private readonly object _sync = new();
    private readonly MetalDeferredStagePool _stagePool = new();
    private ulong _archiveHandle;
    private int _initialized;
    private int _dirtyCompiles;
    private int _dirtyStages;
    private int _aotRetainedPrograms;
    private int _aotStageOnlyRetainedPrograms;
    private int _checkpointQueued;
    private int _serializeFailures;
    private long _serializeBackoffUntilMs;
    private bool _hasSavedOnce;
    private bool _disposed;

    public const int MaxRetainedAotPrograms = 1400;
    public const int MaxRetainedAotStageOnlyPrograms = 256;
    public bool IsAotRetainedFull => Volatile.Read(ref _aotRetainedPrograms) >= MaxRetainedAotPrograms;
    public bool IsAotStageOnlyRetainedFull => Volatile.Read(ref _aotStageOnlyRetainedPrograms) >= MaxRetainedAotStageOnlyPrograms;
    public bool IsInitialized => Volatile.Read(ref _initialized) != 0;
    public ulong NativeHandle => Volatile.Read(ref _archiveHandle);
    public int DirtyCompiles => Volatile.Read(ref _dirtyCompiles);
    public int DirtyStages => Volatile.Read(ref _dirtyStages);
    internal MetalDeferredStagePool StagePool => _stagePool;

    public bool TryReserveAotRetainedSlot()
    {
        while (true)
        {
            int cur = Volatile.Read(ref _aotRetainedPrograms);
            if (cur >= MaxRetainedAotPrograms) return false;
            if (Interlocked.CompareExchange(ref _aotRetainedPrograms, cur + 1, cur) == cur) return true;
        }
    }

    public void ReleaseAotRetainedSlot()
    {
        Interlocked.Decrement(ref _aotRetainedPrograms);
    }

    public bool TryReserveAotStageOnlyRetainedSlot()
    {
        while (true)
        {
            int cur = Volatile.Read(ref _aotStageOnlyRetainedPrograms);
            if (cur >= MaxRetainedAotStageOnlyPrograms) return false;
            if (Interlocked.CompareExchange(ref _aotStageOnlyRetainedPrograms, cur + 1, cur) == cur) return true;
        }
    }

    public void ReleaseAotStageOnlyRetainedSlot()
    {
        Interlocked.Decrement(ref _aotStageOnlyRetainedPrograms);
    }

    public MetalShaderCache(ulong device)
    {
        _device = device;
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
                    TryDeleteLegacyArchive(Path.Combine(cacheDir, "archive_v2.mtlarchive"));
                    TryDeleteLegacyArchive(Path.Combine(cacheDir, "archive_v3.mtlarchive"));
                    _archivePath = Path.Combine(cacheDir, "archive_v4.mtlarchive");

                    byte[] utf8Path = Encoding.UTF8.GetBytes(_archivePath + "\0");
                    fixed (byte* p = utf8Path)
                    {
                        if (MetalRhiNative.ArchiveOpen(_device, p, out ulong handle) == (int)RbxMetalStatus.Ok)
                        {
                            Volatile.Write(ref _archiveHandle, handle);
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

    public void NoteStageCompiled()
    {
        if (_disposed || Volatile.Read(ref _archiveHandle) == 0) return;
        Interlocked.Increment(ref _dirtyStages);
    }

    public bool TryScheduleQuietCheckpoint(int minDirty = 32, int minStages = 64)
    {
        if (_disposed || Volatile.Read(ref _archiveHandle) == 0 || string.IsNullOrWhiteSpace(_archivePath))
        {
            return false;
        }
        if (Volatile.Read(ref _dirtyCompiles) < minDirty &&
            Volatile.Read(ref _dirtyStages) < minStages)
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
                return;
            }

            _stagePool.SaveDiskIndex();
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
    private readonly ShaderInfo _info;
    private readonly Action _onDisposed;
    private readonly Func<bool> _isGameplayActive;
    private readonly Func<ulong> _getDeviceAllocatedBytes;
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
    private ulong _fragmentShaderHandle;
    private ulong _computeShaderHandle;
    private ulong _computePipelineHandle;
    private bool _needsFragmentBufferSizes;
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
    private readonly ConcurrentDictionary<GraphicsPipelineKey, ulong> _graphicsPipelines = new();
    private GraphicsPipelineKey _lastPsoKey;
    private ulong _lastPsoHandle;
    private readonly ConcurrentDictionary<GraphicsPipelineKey, byte> _failedGraphicsPipelines = new();
    private readonly ConcurrentDictionary<GraphicsPipelineKey, byte> _pendingGraphicsPipelines = new();
    private readonly ConcurrentDictionary<GraphicsPipelineKey, byte> _archiveMissedPipelines = new();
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
    private int _initialVertexVariantIdx;

    private static int _silentStageFailWarnCount;
    private static int _silentPsoFailWarnCount;

    public bool CanBindWhileIncomplete => !_isCompute;
    public bool IsCompute => _isCompute;
    public bool IsAsyncCompileEnabled => _info.EnableAsyncCompile && _info.AllowAsyncCompileSkip;
    public bool IsNativeReady => Volatile.Read(ref _nativeReady) != 0 && Volatile.Read(ref _disposed) == 0;
    internal bool IsDisposed => Volatile.Read(ref _disposed) != 0;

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

    public uint FirstVbSlot => _vertexVariantFirstVbSlots[Volatile.Read(ref _initialVertexVariantIdx)];
    public ulong VertexShaderHandle => Volatile.Read(ref _vertexVariantHandles[Volatile.Read(ref _initialVertexVariantIdx)]);
    public ulong FragmentShaderHandle => Volatile.Read(ref _fragmentShaderHandle);
    public ulong ComputeShaderHandle => Volatile.Read(ref _computeShaderHandle);
    public bool NeedsVertexBufferSizes => _vertexVariantNeedsSizes[Volatile.Read(ref _initialVertexVariantIdx)];
    public bool NeedsFragmentBufferSizes => _needsFragmentBufferSizes;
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
            if (kind is RbxMetalBindingKind.Ssbo or RbxMetalBindingKind.Image)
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
                    _scheduler.Enqueue(RunDeferredClaimedCompile, demand: false);
                }
                else if (!_isCompute && _shaderCache.NativeHandle != 0)
                {
                    _scheduler.EnqueueAot(RunAotArchivePreload);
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

        if (!info.EnableAsyncCompile)
        {
            // Detach play-time synchronous shaders (compute and asyncShaders=False titles such as SSBU)
            // onto the high-priority DemandCompile pool so CreateProgram bursts compile in parallel
            // across workers instead of serializing on RenderThread. IsAsyncCompileEnabled stays false
            // (zero draws skipped) and CheckProgramLink(true)/EnsureNativeReady(true) waits cleanly.
            _scheduler.Enqueue(RunClaimedCompile, demand: true, urgent: true);
        }
        else
        {
            // Live non-cached async shaders belong to the active scene: route them to the
            // UserInitiated DemandCompile pool instead of the single Utility Background lane.
            _scheduler.Enqueue(RunClaimedCompile, demand: true, urgent: _isCompute);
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
            if (src.Language != TargetLanguage.Spirv || !MetalDeferredStagePool.HasValidSpirvHeader(src.BinaryCode))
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

            var entry = _shaderCache.StagePool.Acquire(src.BinaryCode, src.Stage == ShaderStage.Vertex, out var key);
            list.Add(new DeferredStageRef(src.Stage, key, entry));
        }

        if (!hasPrimary || list.Count == 0)
        {
            ReleaseStageRefs(list);
            return false;
        }

        _deferredStages = list.ToArray();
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

    private unsafe bool TryProbeVertexStageCached(ReadOnlySpan<byte> vsSpirv, bool flipVertY, out uint firstVbSlot)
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
                Reserved0 = 0,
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

        if (!_shaderCache.StagePool.TryRentStageBytes(vsRef.Value.Entry, out StageBytesLease vsLease))
        {
            return false;
        }

        StageBytesLease fsLease = default;
        try
        {
            // Zero-XPC gate: check StageDiskCache for either VS flip orientation before reading FS
            // from SSD or invoking MTL4Compiler. Skips ~90% of unarchived programs in microseconds.
            ReadOnlySpan<byte> vsSpan = vsLease.Span;
            bool hasVsTrue = TryProbeVertexStageCached(vsSpan, flipVertY: true, out uint firstVbTrue);
            bool hasVsFalse = false;
            uint firstVbFalse = 0u;
            if (!hasVsTrue)
            {
                hasVsFalse = TryProbeVertexStageCached(vsSpan, flipVertY: false, out firstVbFalse);
                if (!hasVsFalse)
                {
                    return false;
                }
            }

            if (fsRef.HasValue &&
                !_shaderCache.StagePool.TryRentStageBytes(fsRef.Value.Entry, out fsLease))
            {
                return false;
            }

            ReadOnlySpan<byte> fsSpan = fsRef.HasValue ? fsLease.Span : ReadOnlySpan<byte>.Empty;
            bool archiveMatched = false;
            bool matchedFlipVertY = hasVsTrue;
            ProgramPipelineState st = default;
            if (_info.State.HasValue && !_shaderCache.IsAotRetainedFull)
            {
                st = _info.State.Value;
                if (hasVsTrue && TryProbeArchivedRenderStage(vsSpan, fsSpan, fsRef.HasValue, in st, flipVertY: true, firstVbTrue))
                {
                    matchedFlipVertY = true;
                    archiveMatched = true;
                }
                else
                {
                    if (hasVsTrue)
                    {
                        hasVsFalse = TryProbeVertexStageCached(vsSpan, flipVertY: false, out firstVbFalse);
                    }
                    if (hasVsFalse && TryProbeArchivedRenderStage(vsSpan, fsSpan, fsRef.HasValue, in st, flipVertY: false, firstVbFalse))
                    {
                        matchedFlipVertY = false;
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
                    (avail < 0 || avail >= 9) &&
                    (!fsRef.HasValue || TryProbeFragmentStageCached(fsSpan)))
                {
                    bool stageFlip = hasVsTrue;
                    _scheduler.EnqueueAotStage(() => RunAotStageOnlyHydrate(stageFlip));
                }
                return false;
            }

            // Confirmed Metal 4 archive hit: hydrate MTLLibrary (from SSD MSL, zero SPIRV-Cross)
            // and look up the archived PSO outside _compileSync so QOS_CLASS_BACKGROUND never
            // priority-inverts RenderThread, then hold _compileSync only for the 1 us swap.
            ulong vsHandle = 0;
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

                if (!CompileSingleStage(
                        vsSpan,
                        RbxMetalShaderStage.Vertex,
                        enablePointSize: false,
                        flipVertY: matchedFlipVertY,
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

                RbxMetalRenderPipelineDesc desc = BuildPipelineDescFromProgramState(in st, firstVb);
                desc.VertexShader = vsHandle;
                desc.FragmentShader = fsHandle;
                desc.BinaryArchive = _shaderCache.NativeHandle;
                desc.ArchiveOnlyFastLookup = 1;

                if (MetalRhiNative.RenderPipelineCreate(_device, ref desc, out pso, null, 0) == (int)RbxMetalStatus.Ok && pso != 0)
                {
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
                                int initVsIdx = GetVertexVariantIndex(enablePointSize: false, flipVertY: matchedFlipVertY);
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
                                var key = BuildKeyFromDesc(in desc, st.Topology, flipVertY: matchedFlipVertY);
                                _graphicsPipelines[key] = pso;
                                _failedGraphicsPipelines.Clear();
                                _archiveMissedPipelines.Clear();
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

    private bool RunAotStageOnlyHydrate(bool flipVertY)
    {
        if (Volatile.Read(ref _disposed) != 0 ||
            Volatile.Read(ref _nativeReady) != 0 ||
            Volatile.Read(ref _everBound) != 0 ||
            Volatile.Read(ref _compileClaimed) != 0 ||
            _isGameplayActive?.Invoke() == true ||
            _isCompute ||
            _shaderCache == null ||
            !_shaderCache.StagePool.IsDiskBacked ||
            _shaderCache.IsAotStageOnlyRetainedFull)
        {
            return false;
        }

        int avail = HostMemoryBudget.DeviceAvailablePercent;
        if (avail >= 0 && avail < 9)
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
                            _failedGraphicsPipelines.Clear();
                            _archiveMissedPipelines.Clear();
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

        if (!_isDeferredCache ||
            _deferredStages == null ||
            Volatile.Read(ref _nativeReady) == 0 ||
            Volatile.Read(ref _disposed) != 0 ||
            !IsColdIdle() ||
            !_pendingGraphicsPipelines.IsEmpty)
        {
            return false;
        }

        if (!Monitor.TryEnter(_compileSync))
        {
            return false;
        }
        try
        {
            if (!_isDeferredCache ||
                _deferredStages == null ||
                Volatile.Read(ref _nativeReady) == 0 ||
                Volatile.Read(ref _disposed) != 0 ||
                !IsColdIdle() ||
                !_pendingGraphicsPipelines.IsEmpty)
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
            _failedGraphicsPipelines.Clear();
            _archiveMissedPipelines.Clear();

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
                foreach (ulong pso in _graphicsPipelines.Values)
                {
                    if (pso != 0) MetalRhiNative.PipelineDestroy(_device, pso);
                }
                _graphicsPipelines.Clear();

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
        }
    }

    private void RunDeferredClaimedCompile()
    {
        if (Interlocked.CompareExchange(ref _compileClaimed, 1, 0) == 0)
        {
            CompileDeferredSync(fromWorker: true);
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
            if (Volatile.Read(ref _compileClaimed) == 0 &&
                Interlocked.CompareExchange(ref _demandEscalated, 1, 0) == 0)
            {
                Volatile.Write(ref _deferredQueued, 1);
                _scheduler.Enqueue(RunDeferredClaimedCompile, demand: true, urgent: _isCompute);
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
                lock (_waitLock)
                {
                    while (Volatile.Read(ref _nativeReady) == 0 &&
                           Volatile.Read(ref _nativeFailed) == 0 &&
                           Volatile.Read(ref _disposed) == 0)
                    {
                        Monitor.Wait(_waitLock, 50);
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

        if (_isDeferredCache)
        {
            if (Volatile.Read(ref _compileClaimed) == 0 &&
                Interlocked.CompareExchange(ref _demandEscalated, 1, 0) == 0)
            {
                Volatile.Write(ref _deferredQueued, 1);
                _scheduler.Enqueue(RunDeferredClaimedCompile, demand: true, urgent: true);
            }
        }
        else if (Volatile.Read(ref _compileClaimed) == 0 &&
                 Interlocked.CompareExchange(ref _demandEscalated, 1, 0) == 0)
        {
            _scheduler.Enqueue(RunClaimedCompile, demand: true, urgent: true);
        }

        if (timeoutMs <= 0)
        {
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
                _scheduler.Enqueue(() => EnsureVertexVariant(enablePointSize, flipVertY, out _, out _, out _, out _, out _, out _, allowBlocking: true), demand: true, urgent: true);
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
                    lock (_waitLock)
                    {
                        while (_status == ProgramLinkStatus.Incomplete && Volatile.Read(ref _disposed) == 0)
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
        return _status;
    }

    public ProgramLinkStatus PeekLinkStatus() => _status;

    public byte[] GetBinary() => Array.Empty<byte>();

    internal bool IsGraphicsPipelinePendingOrFailed(in GraphicsPipelineKey key)
        => _pendingGraphicsPipelines.ContainsKey(key) || _failedGraphicsPipelines.ContainsKey(key);

    internal bool ShouldSkipPendingGraphicsPipeline(in GraphicsPipelineKey key)
        => _failedGraphicsPipelines.ContainsKey(key) ||
           (_pendingGraphicsPipelines.ContainsKey(key) &&
            (_shaderCache == null || _shaderCache.NativeHandle == 0 || _archiveMissedPipelines.ContainsKey(key)));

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
        if (_graphicsPipelines.TryGetValue(key, out pso) && pso != 0)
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

        if (_failedGraphicsPipelines.ContainsKey(key))
        {
            return 0;
        }

        if (_graphicsPipelines.TryGetValue(key, out ulong existing))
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
                if (_failedGraphicsPipelines.ContainsKey(key))
                {
                    return 0;
                }
                if (_graphicsPipelines.TryGetValue(key, out existing))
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
                            _graphicsPipelines[key] = pso;
                            _shaderCache?.NoteNewPipelineCompiled();
                            SignalWaiters();
                            return pso;
                        }

                        bool evictedOrDisposed = Volatile.Read(ref _nativeReady) == 0 || Volatile.Read(ref _disposed) != 0;
                        if (localDesc.ArchiveOnlyFastLookup == 0 &&
                            st != (int)RbxMetalStatus.ErrCancelled &&
                            !(st == (int)RbxMetalStatus.ErrInvalidArg && evictedOrDisposed))
                        {
                            bool firstFailure = _failedGraphicsPipelines.Count < 256 && _failedGraphicsPipelines.TryAdd(key, 1);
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

        if (_failedGraphicsPipelines.ContainsKey(key))
        {
            return 0;
        }

        if (_graphicsPipelines.TryGetValue(key, out ulong existing))
        {
            return existing;
        }

        if (_shaderCache != null &&
            _shaderCache.NativeHandle != 0 &&
            !_archiveMissedPipelines.ContainsKey(key))
        {
            PrimitiveTopology vsTopo = key.TopologyClass == RbxMetalTopologyClass.Point
                ? PrimitiveTopology.Points
                : PrimitiveTopology.Triangles;
            ulong vsFast = GetVertexShaderForState(vsTopo, key.FlipVertY != 0, out _, out _, out _, out _, out _, out _, allowBlocking: false);
            if (vsFast != 0)
            {
                RbxMetalRenderPipelineDesc archiveProbe = desc;
                archiveProbe.VertexShader = vsFast;
                archiveProbe.FragmentShader = Volatile.Read(ref _fragmentShaderHandle);
                archiveProbe.BinaryArchive = _shaderCache.NativeHandle;
                archiveProbe.ArchiveOnlyFastLookup = 1;
                unsafe
                {
                    if (MetalRhiNative.RenderPipelineCreate(_device, ref archiveProbe, out ulong fastPso, null, 0) == (int)RbxMetalStatus.Ok && fastPso != 0)
                    {
                        if (_graphicsPipelines.TryAdd(key, fastPso))
                        {
                            return fastPso;
                        }
                        MetalRhiNative.PipelineDestroy(_device, fastPso);
                        if (_graphicsPipelines.TryGetValue(key, out ulong raceHit))
                        {
                            return raceHit;
                        }
                    }
                    else if (_archiveMissedPipelines.Count < 256)
                    {
                        _archiveMissedPipelines.TryAdd(key, 1);
                    }
                }
            }
        }

        if (_pendingGraphicsPipelines.TryAdd(key, 1))
        {
            RbxMetalRenderPipelineDesc copyDesc = desc;
            copyDesc.ArchiveOnlyFastLookup = 0;
            GraphicsPipelineKey copyKey = key;
            _scheduler.Enqueue(() =>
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
                    _pendingGraphicsPipelines.TryRemove(copyKey, out _);
                    SignalWaiters();
                }
            }, demand: true, urgent: true);
        }

        if (timeoutMs <= 0)
        {
            return _graphicsPipelines.TryGetValue(key, out ulong fastHit) ? fastHit : 0;
        }

        long start = Stopwatch.GetTimestamp();
        long maxTicks = (long)(timeoutMs * (Stopwatch.Frequency / 1000.0));
        lock (_waitLock)
        {
            while (Volatile.Read(ref _disposed) == 0 &&
                   !_failedGraphicsPipelines.ContainsKey(key))
            {
                if (_graphicsPipelines.TryGetValue(key, out ulong pso))
                {
                    return pso;
                }
                if (!_pendingGraphicsPipelines.ContainsKey(key))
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

        return _graphicsPipelines.TryGetValue(key, out ulong finalHit) ? finalHit : 0;
    }

    internal void InvalidatePipelineHandle(in GraphicsPipelineKey key, ulong badHandle)
    {
        lock (_compileSync)
        {
            if (Volatile.Read(ref _lastPsoHandle) == badHandle)
            {
                Volatile.Write(ref _lastPsoHandle, 0);
            }
            if (_graphicsPipelines.TryGetValue(key, out ulong existing) && existing == badHandle)
            {
                _graphicsPipelines.TryRemove(key, out _);
            }
            _archiveMissedPipelines.TryRemove(key, out _);
        }
    }

    private void TryEnqueueStatePrewarmLocked(bool initFlipVertY, int initVsIdx, bool useDemandLane)
    {
        if (_isCompute ||
            !_info.State.HasValue ||
            Volatile.Read(ref _disposed) != 0 ||
            !_graphicsPipelines.IsEmpty ||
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
        var prewarmDesc = BuildPipelineDescFromProgramState(in st, _vertexVariantFirstVbSlots[initVsIdx]);
        prewarmDesc.ArchiveOnlyFastLookup = 0;
        var key = BuildKeyFromDesc(in prewarmDesc, st.Topology, flipVertY: initFlipVertY);
        if (_failedGraphicsPipelines.ContainsKey(key) ||
            _graphicsPipelines.ContainsKey(key) ||
            !_pendingGraphicsPipelines.TryAdd(key, 1))
        {
            return;
        }

        _scheduler.Enqueue(() =>
        {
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
                _pendingGraphicsPipelines.TryRemove(key, out _);
                SignalWaiters();
            }
        }, demand: useDemandLane, urgent: false);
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
            int initVsIdx = GetVertexVariantIndex(enablePointSize: false, flipVertY: initFlipVertY);
            try
            {
                bool allOk = stages != null && stages.Length > 0;
                DeferredStageRef? fastVs = null;
                DeferredStageRef? fastFs = null;
                bool allowParallelStages = !fromWorker || _scheduler.HasSyncCompile || !IsAsyncCompileEnabled;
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
                                enablePointSize: false,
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
                    _failedGraphicsPipelines.Clear();
                    _archiveMissedPipelines.Clear();
                    Volatile.Write(ref _nativeReady, 1);
                    SignalWaiters();

                    if (fromWorker)
                    {
                        bool gameplayDemanded = _isGameplayActive?.Invoke() == true &&
                                                Volatile.Read(ref _demandEscalated) != 0;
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
            int initVsIdx = GetVertexVariantIndex(enablePointSize: false, flipVertY: initFlipVertY);
            try
            {
                ShaderSource[] sources = _sources ?? Array.Empty<ShaderSource>();
                bool allOk = sources.Length > 0;
                byte[] vertexSpirv = null;
                byte[] parallelVsSpirv = null;
                byte[] parallelFsSpirv = null;
                bool allowParallelStages = !fromWorker || _scheduler.HasSyncCompile || !IsAsyncCompileEnabled;
                if (allOk && allowParallelStages && !_isCompute)
                {
                    bool validForParallel = true;
                    int vsCount = 0;
                    int fsCount = 0;
                    for (int i = 0; i < sources.Length; i++)
                    {
                        ShaderSource src = sources[i];
                        if (src.BinaryCode == null || src.BinaryCode.Length < 16 || src.Language != TargetLanguage.Spirv)
                        {
                            if (src.Stage is ShaderStage.Geometry or ShaderStage.TessellationControl or ShaderStage.TessellationEvaluation)
                            {
                                continue;
                            }
                            validForParallel = false;
                            break;
                        }
                        if (src.Stage == ShaderStage.Vertex) { parallelVsSpirv = src.BinaryCode; vsCount++; }
                        else if (src.Stage == ShaderStage.Fragment) { parallelFsSpirv = src.BinaryCode; fsCount++; }
                    }
                    if (!validForParallel || vsCount != 1 || fsCount != 1)
                    {
                        parallelVsSpirv = null;
                        parallelFsSpirv = null;
                    }
                }

                if (parallelVsSpirv != null && parallelFsSpirv != null)
                {
                    if (CompileVertexAndFragmentParallel(
                            parallelVsSpirv.AsMemory(),
                            parallelFsSpirv.AsMemory(),
                            initFlipVertY,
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
                    if (src.BinaryCode == null || src.BinaryCode.Length < 16 || src.Language != TargetLanguage.Spirv)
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
                            src.BinaryCode,
                            rhiStage,
                            enablePointSize: false,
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
                            vertexSpirv = src.BinaryCode;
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

                if (allOk && vertexSpirv != null)
                {
                    if (_shaderCache != null)
                    {
                        _vertexStageEntry = _shaderCache.StagePool.Acquire(vertexSpirv, isVertex: true, out _vertexStageKey);
                        _vertexStageOwnedSeparately = true;
                        _vertexDeclaresPointSize = _vertexStageEntry.DeclaresPointSize;
                    }
                    else
                    {
                        _vertexSpirvFallback = vertexSpirv;
                        _vertexDeclaresPointSize = MetalDeferredStagePool.SpirvDeclaresPointSize(vertexSpirv);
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

                if (allOk && fromWorker)
                {
                    TryEnqueueStatePrewarmLocked(
                        initFlipVertY,
                        initVsIdx,
                        useDemandLane: _isGameplayActive?.Invoke() == true);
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

        // Work-stealing urgent dispatch: RenderThread compiles VS on its own MTL4Compiler while an
        // idle DemandCompile worker compiles FS on its own MTL4Compiler. If both workers are busy
        // or the scheduler is shutting down, RenderThread steals FS inline with zero deadlock risk.
        _scheduler.Enqueue(() =>
        {
            if (Interlocked.CompareExchange(ref fsClaimed, 1, 0) != 0)
            {
                return;
            }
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
        }, demand: true, urgent: true);

        bool vsOk = false;
        bool succeeded = false;
        try
        {
            vsOk = CompileSingleStage(
                vsMem.Span,
                RbxMetalShaderStage.Vertex,
                enablePointSize: false,
                flipVertY: initFlipVertY,
                out vsHandle,
                out vsBindings,
                out vsFirstVb,
                out vsNeedsSizes,
                out _);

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

        _shaderCache?.NoteStageCompiled();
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

    internal static unsafe GraphicsPipelineKey BuildKeyFromDesc(in RbxMetalRenderPipelineDesc desc, PrimitiveTopology topology, bool flipVertY = true)
    {
        ulong fmtHash = 14695981039346656037ul;
        ulong blendHash = 14695981039346656037ul;
        for (int i = 0; i < 8; i++)
        {
            fmtHash = (fmtHash ^ desc.ColorFormats[i]) * 1099511628211ul;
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
            (RbxMetalPixelFormat)desc.DepthFormat,
            (RbxMetalPixelFormat)desc.StencilFormat,
            fmtHash,
            blendHash,
            vtxHash,
            ToTopologyClass(topology),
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
            _failedGraphicsPipelines.Clear();
            _archiveMissedPipelines.Clear();

            foreach (ulong pso in _graphicsPipelines.Values)
            {
                if (pso != 0) MetalRhiNative.PipelineDestroy(_device, pso);
            }
            _graphicsPipelines.Clear();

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
