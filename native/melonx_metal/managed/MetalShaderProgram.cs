// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

using System;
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
using Ryujinx.Common.Configuration;
using Ryujinx.Common.Logging;
using Ryujinx.Graphics.GAL;
using Ryujinx.Graphics.Shader;
using Ryujinx.Graphics.Shader.Translation;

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

internal sealed class MetalCompileScheduler : IDisposable
{
    private const int CompileWorkerStackBytes = 4 * 1024 * 1024;

    private readonly BlockingCollection<Action> _demandQueue = new();
    private readonly BlockingCollection<Action> _backgroundQueue = new();
    private readonly Thread[] _demandThreads;
    private readonly Thread[] _backgroundThreads;
    private readonly CancellationTokenSource _shutdownCts = new();
    private volatile bool _disposed;

    public MetalCompileScheduler()
    {
        _demandThreads = new Thread[2];
        for (int i = 0; i < _demandThreads.Length; i++)
        {
            _demandThreads[i] = new Thread(() => RunLane(_demandQueue, "MetalCompileDemand"), CompileWorkerStackBytes)
            {
                Name = $"Metal.DemandCompile.{i}",
                IsBackground = true,
                Priority = ThreadPriority.AboveNormal,
            };
            _demandThreads[i].Start();
        }

        int bgCount = Math.Clamp(Environment.ProcessorCount - 2, 2, 4);
        _backgroundThreads = new Thread[bgCount];
        for (int i = 0; i < bgCount; i++)
        {
            _backgroundThreads[i] = new Thread(() => RunLane(_backgroundQueue, "MetalCompileBackground"), CompileWorkerStackBytes)
            {
                Name = $"Metal.BackgroundCompile.{i}",
                IsBackground = true,
                Priority = ThreadPriority.BelowNormal,
            };
            _backgroundThreads[i].Start();
        }
    }

    public void Enqueue(Action work, bool demand)
    {
        if (_disposed || work == null) return;
        try
        {
            if (demand)
            {
                _demandQueue.Add(work);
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

    public int DrainPendingBackgroundWork()
    {
        int drained = 0;
        while (_backgroundQueue.TryTake(out _))
        {
            drained++;
        }
        return drained;
    }

    private void RunLane(BlockingCollection<Action> queue, string laneName)
    {
        try
        {
            foreach (Action work in queue.GetConsumingEnumerable(_shutdownCts.Token))
            {
                try
                {
                    work();
                }
                catch (Exception ex)
                {
                    Logger.Warning?.Print(LogClass.Gpu, $"[{laneName}] Metal compile task error: {ex.Message}");
                }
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
        _demandQueue.CompleteAdding();
        _backgroundQueue.CompleteAdding();
        bool allJoined = true;
        for (int i = 0; i < _demandThreads.Length; i++) allJoined &= _demandThreads[i].Join(millisecondsTimeout: 3000);
        for (int i = 0; i < _backgroundThreads.Length; i++) allJoined &= _backgroundThreads[i].Join(millisecondsTimeout: 3000);
        if (allJoined)
        {
            _demandQueue.Dispose();
            _backgroundQueue.Dispose();
        }
        _shutdownCts.Dispose();
    }
}

internal sealed class MetalDeferredStagePool
{
    internal readonly record struct StageBlobKey(ulong HashHi, ulong HashLo, int RawLength);

    internal sealed class StageBlobEntry
    {
        public readonly byte[] Payload;
        public readonly int RawLength;
        public readonly bool Compressed;
        public readonly bool DeclaresPointSize;
        public int RefCount;

        public StageBlobEntry(byte[] payload, int rawLength, bool compressed, bool declaresPointSize)
        {
            Payload = payload;
            RawLength = rawLength;
            Compressed = compressed;
            DeclaresPointSize = declaresPointSize;
            RefCount = 1;
        }
    }

    private readonly object _lock = new();
    private readonly Dictionary<StageBlobKey, StageBlobEntry> _entries = new();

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
        }

        bool declaresPointSize = isVertex && SpirvDeclaresPointSize(rawSpirv);
        byte[] payload = rawSpirv;
        bool compressed = false;
        if (rawSpirv.Length >= 512)
        {
            using var ms = new MemoryStream(rawSpirv.Length / 2);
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

            var created = new StageBlobEntry(payload, rawSpirv.Length, compressed, declaresPointSize);
            _entries.Add(key, created);
            return created;
        }
    }

    public static byte[] Decompress(StageBlobEntry entry)
    {
        if (entry == null) return Array.Empty<byte>();
        if (!entry.Compressed) return entry.Payload;

        byte[] output = GC.AllocateUninitializedArray<byte>(entry.RawLength);
        using var ms = new MemoryStream(entry.Payload, writable: false);
        using var ds = new DeflateStream(ms, CompressionMode.Decompress);
        int readTotal = 0;
        while (readTotal < output.Length)
        {
            int n = ds.Read(output, readTotal, output.Length - readTotal);
            if (n <= 0) break;
            readTotal += n;
        }
        return readTotal == output.Length ? output : Array.Empty<byte>();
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
        lock (_lock)
        {
            _entries.Clear();
        }
    }

    private static void ComputeStageHash(byte[] data, out ulong hi, out ulong lo)
    {
        ulong fnv = 14695981039346656037ul;
        ulong alt = 0x9e3779b97f4a7c15ul ^ (ulong)data.Length;
        for (int i = 0; i < data.Length; i++)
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
    private readonly string _archivePath;
    private readonly object _sync = new();
    private readonly MetalDeferredStagePool _stagePool = new();
    private ulong _archiveHandle;
    private int _dirtyCompiles;
    private int _checkpointQueued;
    private int _serializeFailures;
    private long _serializeBackoffUntilMs;
    private bool _hasSavedOnce;
    private bool _disposed;

    public ulong NativeHandle => Volatile.Read(ref _archiveHandle);
    internal MetalDeferredStagePool StagePool => _stagePool;

    public unsafe MetalShaderCache(ulong device, string titleId)
    {
        _device = device;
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
                TryDeleteLegacyArchive(Path.Combine(cacheDir, "archive_v2.mtlarchive"));
                _archivePath = Path.Combine(cacheDir, "archive_v3.mtlarchive");

                byte[] utf8Path = Encoding.UTF8.GetBytes(_archivePath + "\0");
                fixed (byte* p = utf8Path)
                {
                    if (MetalRhiNative.ArchiveOpen(device, p, out ulong handle) == (int)RbxMetalStatus.Ok)
                    {
                        _archiveHandle = handle;
                    }
                }
            }
        }
        catch (Exception ex)
        {
            Logger.Warning?.Print(LogClass.Gpu, $"Metal shader cache init skipped: {ex.Message}");
        }
    }

    private static void TryDeleteLegacyArchive(string legacyBasePath)
    {
        try
        {
            if (File.Exists(legacyBasePath)) File.Delete(legacyBasePath);
            for (int s = 1; s <= 15; s++)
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
        if (_disposed || _archiveHandle == 0) return;
        int count = Interlocked.Increment(ref _dirtyCompiles);
        int threshold = Volatile.Read(ref _hasSavedOnce) ? 256 : 64;
        if (count >= threshold &&
            Environment.TickCount64 >= Volatile.Read(ref _serializeBackoffUntilMs) &&
            Interlocked.CompareExchange(ref _checkpointQueued, 1, 0) == 0)
        {
            ThreadPool.UnsafeQueueUserWorkItem(_ => Checkpoint(), null);
        }
    }

    public unsafe void Checkpoint()
    {
        try
        {
            lock (_sync)
            {
                if (_disposed || _archiveHandle == 0 || string.IsNullOrWhiteSpace(_archivePath)) return;
                int pending = Interlocked.Exchange(ref _dirtyCompiles, 0);
                if (pending == 0) return;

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
                }
            }
        }
        finally
        {
            Volatile.Write(ref _checkpointQueued, 0);
        }
    }

    public void Dispose()
    {
        lock (_sync)
        {
            if (_disposed) return;
            if (Volatile.Read(ref _dirtyCompiles) > 0 && _archiveHandle != 0 && !string.IsNullOrWhiteSpace(_archivePath))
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
            _stagePool.Clear();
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
    private byte[] _vertexSpirvFallback;
    private bool _vertexDeclaresPointSize;
    private readonly ShaderInfo _info;
    private readonly Action _onDisposed;
    private readonly bool _preciseMath;
    private readonly bool _isDeferredCache;
    private readonly object _compileSync = new();
    private readonly object _waitLock = new();

    private volatile ProgramLinkStatus _status = ProgramLinkStatus.Incomplete;
    private readonly ulong[] _vertexVariantHandles = new ulong[4];
    private readonly RbxMetalShaderBinding[][] _vertexVariantBindings = new RbxMetalShaderBinding[4][];
    private readonly uint[] _vertexVariantFirstVbSlots = new uint[4];
    private readonly bool[] _vertexVariantNeedsSizes = new bool[4];
    private readonly int[] _vertexVariantAttempted = new int[4];
    private readonly int[] _vertexVariantQueued = new int[4];
    private ulong _fragmentShaderHandle;
    private ulong _computeShaderHandle;
    private ulong _computePipelineHandle;
    private bool _needsFragmentBufferSizes;
    private bool _needsComputeBufferSizes;
    private RbxMetalShaderBinding[] _fragmentBindings = Array.Empty<RbxMetalShaderBinding>();
    private RbxMetalShaderBinding[] _computeBindings = Array.Empty<RbxMetalShaderBinding>();
    private readonly ConcurrentDictionary<GraphicsPipelineKey, ulong> _graphicsPipelines = new();
    private readonly ConcurrentDictionary<GraphicsPipelineKey, byte> _failedGraphicsPipelines = new();
    private readonly ConcurrentDictionary<GraphicsPipelineKey, byte> _pendingGraphicsPipelines = new();
    private readonly bool _isCompute;
    private int _compileClaimed;
    private int _deferredQueued;
    private int _nativeReady;
    private int _nativeFailed;
    private int _disposed;

    public bool CanBindWhileIncomplete => !_isCompute;
    public bool IsCompute => _isCompute;
    public bool IsAsyncCompileEnabled => _info.EnableAsyncCompile;
    public bool IsNativeReady => Volatile.Read(ref _nativeReady) != 0 && Volatile.Read(ref _disposed) == 0;
    internal bool IsDisposed => Volatile.Read(ref _disposed) != 0;
    public uint FirstVbSlot => _vertexVariantFirstVbSlots[0];
    public ulong VertexShaderHandle => Volatile.Read(ref _vertexVariantHandles[0]);
    public ulong FragmentShaderHandle => Volatile.Read(ref _fragmentShaderHandle);
    public ulong ComputeShaderHandle => Volatile.Read(ref _computeShaderHandle);
    public bool NeedsVertexBufferSizes => _vertexVariantNeedsSizes[0];
    public bool NeedsFragmentBufferSizes => _needsFragmentBufferSizes;
    public bool NeedsComputeBufferSizes => _needsComputeBufferSizes;
    public RbxMetalShaderBinding[] VertexBindings => _vertexVariantBindings[0] ?? Array.Empty<RbxMetalShaderBinding>();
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
        Action onDisposed)
    {
        _device = device;
        _scheduler = scheduler;
        _shaderCache = shaderCache;
        _sources = shaders ?? Array.Empty<ShaderSource>();
        _info = info;
        _preciseMath = preciseMath;
        _onDisposed = onDisposed;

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
            }
            else
            {
                _sources = null;
                Volatile.Write(ref _nativeFailed, 1);
                _status = ProgramLinkStatus.Failure;
            }
            return;
        }

        if (!info.EnableAsyncCompile)
        {
            if (Interlocked.CompareExchange(ref _compileClaimed, 1, 0) == 0)
            {
                CompileSync();
            }
        }
        else
        {
            _scheduler.Enqueue(RunClaimedCompile, demand: false);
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
        if (_vertexStageEntry != null && _shaderCache != null)
        {
            _shaderCache.StagePool.Release(_vertexStageKey);
        }
        _vertexStageEntry = null;
        _vertexStageKey = default;
        _vertexSpirvFallback = null;
    }

    private void RunClaimedCompile()
    {
        if (Interlocked.CompareExchange(ref _compileClaimed, 1, 0) == 0)
        {
            CompileSync();
        }
    }

    private void RunDeferredClaimedCompile()
    {
        if (Interlocked.CompareExchange(ref _compileClaimed, 1, 0) == 0)
        {
            CompileDeferredSync();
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
            if (Interlocked.CompareExchange(ref _deferredQueued, 1, 0) == 0)
            {
                _scheduler.Enqueue(RunDeferredClaimedCompile, demand: true);
            }
            return false;
        }

        if (Interlocked.CompareExchange(ref _compileClaimed, 1, 0) == 0)
        {
            CompileDeferredSync();
        }
        else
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
            if (Interlocked.CompareExchange(ref _deferredQueued, 1, 0) == 0)
            {
                _scheduler.Enqueue(RunDeferredClaimedCompile, demand: true);
            }
        }
        else if (Volatile.Read(ref _compileClaimed) == 0)
        {
            _scheduler.Enqueue(RunClaimedCompile, demand: true);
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

    internal ulong GetVertexShaderForState(
        PrimitiveTopology topology,
        bool flipVertY,
        out RbxMetalShaderBinding[] bindings,
        out uint firstVbSlot,
        out bool needsSizes,
        bool allowBlocking = true,
        int asyncWaitMs = 0)
    {
        bool wantPoint = topology == PrimitiveTopology.Points && _vertexDeclaresPointSize;
        if (!wantPoint && flipVertY)
        {
            bindings = _vertexVariantBindings[0] ?? Array.Empty<RbxMetalShaderBinding>();
            firstVbSlot = _vertexVariantFirstVbSlots[0];
            needsSizes = _vertexVariantNeedsSizes[0];
            return Volatile.Read(ref _vertexVariantHandles[0]);
        }

        return EnsureVertexVariant(wantPoint, flipVertY, out bindings, out firstVbSlot, out needsSizes, allowBlocking, asyncWaitMs);
    }

    private ulong EnsureVertexVariant(
        bool enablePointSize,
        bool flipVertY,
        out RbxMetalShaderBinding[] bindings,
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
            firstVbSlot = _vertexVariantFirstVbSlots[idx];
            needsSizes = _vertexVariantNeedsSizes[idx];
            return existing;
        }

        if (!allowBlocking && Volatile.Read(ref _vertexVariantAttempted[idx]) == 0 && Volatile.Read(ref _disposed) == 0)
        {
            if (Interlocked.CompareExchange(ref _vertexVariantQueued[idx], 1, 0) == 0)
            {
                _scheduler.Enqueue(() => EnsureVertexVariant(enablePointSize, flipVertY, out _, out _, out _, allowBlocking: true), demand: true);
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
                    firstVbSlot = _vertexVariantFirstVbSlots[idx];
                    needsSizes = _vertexVariantNeedsSizes[idx];
                    return existing;
                }
            }
            bindings = Array.Empty<RbxMetalShaderBinding>();
            firstVbSlot = 0;
            needsSizes = false;
            return 0;
        }

        if (Volatile.Read(ref _vertexVariantAttempted[idx]) != 0 || Volatile.Read(ref _disposed) != 0)
        {
            if (!flipVertY)
            {
                bindings = Array.Empty<RbxMetalShaderBinding>();
                firstVbSlot = 0;
                needsSizes = false;
                return 0;
            }
            bindings = _vertexVariantBindings[0] ?? Array.Empty<RbxMetalShaderBinding>();
            firstVbSlot = _vertexVariantFirstVbSlots[0];
            needsSizes = _vertexVariantNeedsSizes[0];
            return Volatile.Read(ref _vertexVariantHandles[0]);
        }

        lock (_compileSync)
        {
            existing = Volatile.Read(ref _vertexVariantHandles[idx]);
            if (existing != 0)
            {
                bindings = _vertexVariantBindings[idx] ?? Array.Empty<RbxMetalShaderBinding>();
                firstVbSlot = _vertexVariantFirstVbSlots[idx];
                needsSizes = _vertexVariantNeedsSizes[idx];
                return existing;
            }

            if (_disposed == 0 && _vertexVariantAttempted[idx] == 0)
            {
                byte[] spv = _vertexStageEntry != null
                    ? MetalDeferredStagePool.Decompress(_vertexStageEntry)
                    : _vertexSpirvFallback;
                int status = (int)RbxMetalStatus.ErrInvalidArg;
                if (spv != null && spv.Length >= 20 &&
                    CompileSingleStage(
                        spv,
                        RbxMetalShaderStage.Vertex,
                        enablePointSize,
                        flipVertY,
                        out ulong varHandle,
                        out var varBindings,
                        out uint varFirstVb,
                        out bool varNeedsSizes,
                        out status))
                {
                    _vertexVariantBindings[idx] = varBindings;
                    _vertexVariantFirstVbSlots[idx] = varFirstVb;
                    _vertexVariantNeedsSizes[idx] = varNeedsSizes;
                    Volatile.Write(ref _vertexVariantHandles[idx], varHandle);
                    Volatile.Write(ref _vertexVariantAttempted[idx], 1);
                    SignalWaiters();
                    bindings = varBindings;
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
        }

        if (!flipVertY)
        {
            bindings = Array.Empty<RbxMetalShaderBinding>();
            firstVbSlot = 0;
            needsSizes = false;
            return 0;
        }
        bindings = _vertexVariantBindings[0] ?? Array.Empty<RbxMetalShaderBinding>();
        firstVbSlot = _vertexVariantFirstVbSlots[0];
        needsSizes = _vertexVariantNeedsSizes[0];
        return Volatile.Read(ref _vertexVariantHandles[0]);
    }

    public ProgramLinkStatus CheckProgramLink(bool blocking)
    {
        if (blocking && _status == ProgramLinkStatus.Incomplete && Volatile.Read(ref _disposed) == 0)
        {
            if (Interlocked.CompareExchange(ref _compileClaimed, 1, 0) == 0)
            {
                CompileSync();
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
        return _status;
    }

    public ProgramLinkStatus PeekLinkStatus() => _status;

    public byte[] GetBinary() => Array.Empty<byte>();

    internal ulong GetOrCreateGraphicsPipeline(in RbxMetalRenderPipelineDesc desc, in GraphicsPipelineKey key)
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
        ulong vs = GetVertexShaderForState(vsTopo, key.FlipVertY != 0, out _, out _, out _);
        if (vs == 0) return 0;

        lock (_compileSync)
        {
            if (Volatile.Read(ref _disposed) != 0) return 0;
            if (_failedGraphicsPipelines.ContainsKey(key))
            {
                return 0;
            }
            if (_graphicsPipelines.TryGetValue(key, out existing))
            {
                if (Volatile.Read(ref _disposed) != 0) return 0;
                return existing;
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

                    if (localDesc.ArchiveOnlyFastLookup == 0 && st != (int)RbxMetalStatus.ErrCancelled)
                    {
                        bool firstFailure = _failedGraphicsPipelines.Count < 256 && _failedGraphicsPipelines.TryAdd(key, 1);
                        if (firstFailure)
                        {
                            string msg = ReadUtf8(err);
                            if (!string.IsNullOrEmpty(msg))
                            {
                                Logger.Warning?.Print(LogClass.Gpu, $"Metal render pipeline create failed ({st}): {msg}");
                            }
                        }
                        SignalWaiters();
                    }
                }
            }
            return 0;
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

        if (_shaderCache != null && _shaderCache.NativeHandle != 0)
        {
            PrimitiveTopology vsTopo = key.TopologyClass == RbxMetalTopologyClass.Point
                ? PrimitiveTopology.Points
                : PrimitiveTopology.Triangles;
            ulong vsFast = GetVertexShaderForState(vsTopo, key.FlipVertY != 0, out _, out _, out _, allowBlocking: false);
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
                        GetOrCreateGraphicsPipeline(in copyDesc, in copyKey);
                    }
                }
                finally
                {
                    _pendingGraphicsPipelines.TryRemove(copyKey, out _);
                    SignalWaiters();
                }
            }, demand: true);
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
            if (_graphicsPipelines.TryGetValue(key, out ulong existing) && existing == badHandle)
            {
                _graphicsPipelines.TryRemove(key, out _);
            }
        }
    }

    private void CompileDeferredSync()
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
            try
            {
                bool allOk = stages != null && stages.Length > 0;
                if (allOk)
                {
                    for (int i = 0; i < stages.Length; i++)
                    {
                        DeferredStageRef stRef = stages[i];
                        byte[] spirv = MetalDeferredStagePool.Decompress(stRef.Entry);
                        if (spirv.Length < 20)
                        {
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

                        if (!CompileSingleStage(
                                spirv,
                                rhiStage,
                                enablePointSize: false,
                                flipVertY: rhiStage == RbxMetalShaderStage.Vertex,
                                out ulong shaderHandle,
                                out var bindings,
                                out uint firstVb,
                                out bool needsSizes,
                                out _))
                        {
                            allOk = false;
                            break;
                        }

                        switch (stRef.Stage)
                        {
                            case ShaderStage.Vertex:
                                Volatile.Write(ref _vertexVariantHandles[0], shaderHandle);
                                _vertexVariantBindings[0] = bindings;
                                _vertexVariantFirstVbSlots[0] = firstVb;
                                _vertexVariantNeedsSizes[0] = needsSizes;
                                Volatile.Write(ref _vertexVariantAttempted[0], 1);
                                _vertexDeclaresPointSize = stRef.Entry.DeclaresPointSize;
                                _vertexStageKey = stRef.Key;
                                _vertexStageEntry = stRef.Entry;
                                break;
                            case ShaderStage.Fragment:
                                _fragmentShaderHandle = shaderHandle;
                                _fragmentBindings = bindings;
                                _needsFragmentBufferSizes = needsSizes;
                                break;
                            case ShaderStage.Compute:
                                _computeShaderHandle = shaderHandle;
                                _computeBindings = bindings;
                                _needsComputeBufferSizes = needsSizes;
                                break;
                        }
                    }
                }

                if (allOk && _isCompute && _computeShaderHandle != 0)
                {
                    allOk = TryCreateComputePipelineLocked();
                }

                if (allOk && !_isCompute && Volatile.Read(ref _vertexVariantHandles[0]) == 0)
                {
                    allOk = false;
                }

                if (allOk)
                {
                    keepVertexEntry = !_isCompute && _vertexStageEntry != null;
                    Volatile.Write(ref _nativeReady, 1);
                    SignalWaiters();

                    if (!_isCompute && _info.State.HasValue && Volatile.Read(ref _vertexVariantHandles[0]) != 0)
                    {
                        ProgramPipelineState st = _info.State.Value;
                        var prewarmDesc = BuildPipelineDescFromProgramState(in st, _vertexVariantFirstVbSlots[0]);
                        prewarmDesc.ArchiveOnlyFastLookup = 0;
                        var key = BuildKeyFromDesc(in prewarmDesc, st.Topology, flipVertY: true);
                        _scheduler.Enqueue(() =>
                        {
                            if (Volatile.Read(ref _disposed) == 0)
                            {
                                GetOrCreateGraphicsPipeline(in prewarmDesc, in key);
                            }
                        }, demand: false);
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

    private void CompileSync()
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

            try
            {
                ShaderSource[] sources = _sources ?? Array.Empty<ShaderSource>();
                bool allOk = sources.Length > 0;
                byte[] vertexSpirv = null;
                for (int i = 0; i < sources.Length; i++)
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
                            flipVertY: rhiStage == RbxMetalShaderStage.Vertex,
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
                            Volatile.Write(ref _vertexVariantHandles[0], shaderHandle);
                            _vertexVariantBindings[0] = bindings;
                            _vertexVariantFirstVbSlots[0] = firstVb;
                            _vertexVariantNeedsSizes[0] = needsSizes;
                            Volatile.Write(ref _vertexVariantAttempted[0], 1);
                            vertexSpirv = src.BinaryCode;
                            break;
                        case ShaderStage.Fragment:
                            _fragmentShaderHandle = shaderHandle;
                            _fragmentBindings = bindings;
                            _needsFragmentBufferSizes = needsSizes;
                            break;
                        case ShaderStage.Compute:
                            _computeShaderHandle = shaderHandle;
                            _computeBindings = bindings;
                            _needsComputeBufferSizes = needsSizes;
                            break;
                    }
                }

                if (allOk && _isCompute && _computeShaderHandle != 0)
                {
                    allOk = TryCreateComputePipelineLocked();
                }

                if (allOk && !_isCompute && Volatile.Read(ref _vertexVariantHandles[0]) == 0)
                {
                    allOk = false;
                }

                if (allOk && vertexSpirv != null)
                {
                    if (_shaderCache != null)
                    {
                        _vertexStageEntry = _shaderCache.StagePool.Acquire(vertexSpirv, isVertex: true, out _vertexStageKey);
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

                if (allOk && !_isCompute && _info.State.HasValue && Volatile.Read(ref _vertexVariantHandles[0]) != 0)
                {
                    ProgramPipelineState st = _info.State.Value;
                    var prewarmDesc = BuildPipelineDescFromProgramState(in st, _vertexVariantFirstVbSlots[0]);
                    prewarmDesc.ArchiveOnlyFastLookup = 0;
                    var key = BuildKeyFromDesc(in prewarmDesc, st.Topology, flipVertY: true);
                    _scheduler.Enqueue(() =>
                    {
                        if (Volatile.Read(ref _disposed) == 0)
                        {
                            GetOrCreateGraphicsPipeline(in prewarmDesc, in key);
                        }
                    }, demand: false);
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

    private unsafe bool CompileSingleStage(
        byte[] spirv,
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
            SampleCount = (uint)Math.Max(1, st.SamplesCount),
            TopologyClass = (uint)ToTopologyClass(st.Topology),
            AlphaToCoverage = 0,
            AlphaToOne = 0,
            RasterizationEnabled = st.RasterizerDiscard ? (byte)0 : (byte)1,
            ArchiveOnlyFastLookup = 0,
        };

        int lastColor = -1;
        for (int i = 0; i < 8; i++)
        {
            if (st.AttachmentEnable[i])
            {
                lastColor = i;
                desc.ColorFormats[i] = (uint)MetalFormatTable.ToPixelFormat(st.AttachmentFormats[i]);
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
            ReleaseDeferredStagesLocked();
            ReleaseVertexStageEntryLocked();
            _sources = null;
            _failedGraphicsPipelines.Clear();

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
