// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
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
        _demandThreads = new Thread[1];
        for (int i = 0; i < _demandThreads.Length; i++)
        {
            _demandThreads[i] = new Thread(() => RunLane(_demandQueue, "MetalCompileDemand"), CompileWorkerStackBytes)
            {
                Name = $"Metal.DemandCompile.{i}",
                IsBackground = true,
            };
            _demandThreads[i].Start();
        }

        int bgCount = Math.Clamp(Environment.ProcessorCount / 3, 1, 2);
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

internal sealed class MetalShaderCache : IDisposable
{
    private readonly ulong _device;
    private readonly string _archivePath;
    private readonly object _sync = new();
    private ulong _archiveHandle;
    private int _dirtyCompiles;
    private int _checkpointQueued;
    private bool _disposed;

    public ulong NativeHandle => Volatile.Read(ref _archiveHandle);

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
                _archivePath = Path.Combine(cacheDir, "archive_v2.mtlarchive");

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

    public void NoteNewPipelineCompiled()
    {
        if (_disposed || _archiveHandle == 0) return;
        int count = Interlocked.Increment(ref _dirtyCompiles);
        if (count >= 64 && Interlocked.CompareExchange(ref _checkpointQueued, 1, 0) == 0)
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
                if (status != (int)RbxMetalStatus.Ok)
                {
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

    private readonly ulong _device;
    private readonly MetalCompileScheduler _scheduler;
    private readonly MetalShaderCache _shaderCache;
    private readonly ShaderSource[] _sources;
    private readonly ShaderInfo _info;
    private readonly Action _onDisposed;
    private readonly bool _preciseMath;
    private readonly object _compileSync = new();

    private volatile ProgramLinkStatus _status = ProgramLinkStatus.Incomplete;
    private ulong _vertexShaderHandle;
    private ulong _fragmentShaderHandle;
    private ulong _computeShaderHandle;
    private ulong _computePipelineHandle;
    private uint _firstVbSlot;
    private bool _needsVertexBufferSizes;
    private bool _needsFragmentBufferSizes;
    private bool _needsComputeBufferSizes;
    private RbxMetalShaderBinding[] _vertexBindings = Array.Empty<RbxMetalShaderBinding>();
    private RbxMetalShaderBinding[] _fragmentBindings = Array.Empty<RbxMetalShaderBinding>();
    private RbxMetalShaderBinding[] _computeBindings = Array.Empty<RbxMetalShaderBinding>();
    private readonly ConcurrentDictionary<GraphicsPipelineKey, ulong> _graphicsPipelines = new();
    private readonly bool _isCompute;
    private int _compileClaimed;
    private int _disposed;

    public bool CanBindWhileIncomplete => !_isCompute;
    public bool IsCompute => _isCompute;
    public uint FirstVbSlot => _firstVbSlot;
    public ulong VertexShaderHandle => Volatile.Read(ref _vertexShaderHandle);
    public ulong FragmentShaderHandle => Volatile.Read(ref _fragmentShaderHandle);
    public ulong ComputeShaderHandle => Volatile.Read(ref _computeShaderHandle);
    public bool NeedsVertexBufferSizes => _needsVertexBufferSizes;
    public bool NeedsFragmentBufferSizes => _needsFragmentBufferSizes;
    public bool NeedsComputeBufferSizes => _needsComputeBufferSizes;
    public RbxMetalShaderBinding[] VertexBindings => _vertexBindings;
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
        byte RasterizationEnabled);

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

    private void RunClaimedCompile()
    {
        if (Interlocked.CompareExchange(ref _compileClaimed, 1, 0) == 0)
        {
            CompileSync();
        }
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
                lock (_compileSync)
                {
                    while (_status == ProgramLinkStatus.Incomplete && Volatile.Read(ref _disposed) == 0)
                    {
                        Monitor.Wait(_compileSync);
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
        if (_status != ProgramLinkStatus.Success || Volatile.Read(ref _disposed) != 0)
        {
            return 0;
        }

        if (_graphicsPipelines.TryGetValue(key, out ulong existing))
        {
            return existing;
        }

        ulong vs = Volatile.Read(ref _vertexShaderHandle);
        if (vs == 0) return 0;

        lock (_compileSync)
        {
            if (Volatile.Read(ref _disposed) != 0) return 0;
            if (_graphicsPipelines.TryGetValue(key, out existing))
            {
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
                        return pso;
                    }

                    if (localDesc.ArchiveOnlyFastLookup == 0)
                    {
                        string msg = ReadUtf8(err);
                        if (!string.IsNullOrEmpty(msg))
                        {
                            Logger.Warning?.Print(LogClass.Gpu, $"Metal render pipeline create failed ({st}): {msg}");
                        }
                    }
                }
            }
            return 0;
        }
    }

    private void CompileSync()
    {
        lock (_compileSync)
        {
            if (Volatile.Read(ref _disposed) != 0)
            {
                _status = ProgramLinkStatus.Failure;
                Monitor.PulseAll(_compileSync);
                return;
            }
            if (_status != ProgramLinkStatus.Incomplete)
            {
                Monitor.PulseAll(_compileSync);
                return;
            }

            try
            {
                bool allOk = _sources.Length > 0;
                for (int i = 0; i < _sources.Length; i++)
                {
                    ShaderSource src = _sources[i];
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

                    if (!CompileSingleStage(src.BinaryCode, rhiStage, out ulong shaderHandle, out var bindings, out uint firstVb, out bool needsSizes))
                    {
                        allOk = false;
                        break;
                    }

                    switch (src.Stage)
                    {
                        case ShaderStage.Vertex:
                            _vertexShaderHandle = shaderHandle;
                            _vertexBindings = bindings;
                            _firstVbSlot = firstVb;
                            _needsVertexBufferSizes = needsSizes;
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
                    Span<byte> err = stackalloc byte[1024];
                    unsafe
                    {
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
                            }
                            else
                            {
                                allOk = false;
                                Logger.Warning?.Print(LogClass.Gpu, $"Metal compute pipeline create failed ({st}): {ReadUtf8(err)}");
                            }
                        }
                    }
                }

                if (allOk && !_isCompute && _vertexShaderHandle == 0)
                {
                    allOk = false;
                }

                _status = allOk ? ProgramLinkStatus.Success : ProgramLinkStatus.Failure;

                if (allOk && !_isCompute && _info.State.HasValue && _vertexShaderHandle != 0)
                {
                    ProgramPipelineState st = _info.State.Value;
                    var prewarmDesc = BuildPipelineDescFromProgramState(in st, _firstVbSlot);
                    prewarmDesc.ArchiveOnlyFastLookup = 1;
                    var key = BuildKeyFromDesc(in prewarmDesc, st.Topology);
                    GetOrCreateGraphicsPipeline(in prewarmDesc, in key);
                }
            }
            catch (Exception ex)
            {
                Logger.Warning?.Print(LogClass.Gpu, $"Metal shader compilation exception: {ex.Message}");
                _status = ProgramLinkStatus.Failure;
            }
            finally
            {
                Monitor.PulseAll(_compileSync);
            }
        }
    }

    private unsafe bool CompileSingleStage(
        byte[] spirv,
        RbxMetalShaderStage stage,
        out ulong shaderHandle,
        out RbxMetalShaderBinding[] bindings,
        out uint firstVbSlot,
        out bool needsBufferSizes)
    {
        shaderHandle = 0;
        bindings = Array.Empty<RbxMetalShaderBinding>();
        firstVbSlot = 0;
        needsBufferSizes = false;

        Span<byte> err = stackalloc byte[1024];
        byte[] entryUtf8 = "main\0"u8.ToArray();

        fixed (byte* spvPtr = spirv)
        fixed (byte* entryPtr = entryUtf8)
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
                FlipVertY = stage == RbxMetalShaderStage.Vertex ? (byte)1 : (byte)0,
                AllowDiscreteSets0To3 = 0,
                Reserved0 = 0,
            };

            int status = MetalRhiNative.ShaderCreateSpirv(_device, ref desc, out shaderHandle, errPtr, err.Length);
            if (status != (int)RbxMetalStatus.Ok || shaderHandle == 0)
            {
                Logger.Warning?.Print(LogClass.Gpu, $"SPIRV-Cross Metal stage {stage} failed ({status}): {ReadUtf8(err)}");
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

    internal static unsafe GraphicsPipelineKey BuildKeyFromDesc(in RbxMetalRenderPipelineDesc desc, PrimitiveTopology topology)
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
            desc.RasterizationEnabled);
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

        lock (_compileSync)
        {
            Monitor.PulseAll(_compileSync);
            foreach (ulong pso in _graphicsPipelines.Values)
            {
                if (pso != 0) MetalRhiNative.PipelineDestroy(_device, pso);
            }
            _graphicsPipelines.Clear();

            ulong cp = Interlocked.Exchange(ref _computePipelineHandle, 0);
            if (cp != 0) MetalRhiNative.PipelineDestroy(_device, cp);

            ulong vs = Interlocked.Exchange(ref _vertexShaderHandle, 0);
            if (vs != 0) MetalRhiNative.ShaderDestroy(_device, vs);

            ulong fs = Interlocked.Exchange(ref _fragmentShaderHandle, 0);
            if (fs != 0) MetalRhiNative.ShaderDestroy(_device, fs);

            ulong cs = Interlocked.Exchange(ref _computeShaderHandle, 0);
            if (cs != 0) MetalRhiNative.ShaderDestroy(_device, cs);
        }

        _onDisposed?.Invoke();
    }
}
