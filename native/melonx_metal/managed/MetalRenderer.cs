// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading;
using Ryujinx.Common.Configuration;
using Ryujinx.Common.Logging;
using Ryujinx.Graphics.GAL;
using Ryujinx.Graphics.Gpu;
using Ryujinx.Memory;

namespace Ryujinx.Library.Metal;

internal sealed class MetalRenderer : IRenderer
{
    private const string HogwartsTitleId = "0100f7e00c70e000";

    private ulong _device;
    private readonly MetalCapabilities _caps;
    private readonly MetalMemoryAllocator _allocator;
    private readonly MetalCompileScheduler _compileScheduler;
    private readonly MetalShaderCache _shaderCache;
    private readonly MetalCounterPool _counterPool;
    private readonly MetalPipeline _pipeline;
    private readonly MetalWindow _window;
    private readonly ConcurrentDictionary<ITexture, byte> _textures = new();
    private readonly ConcurrentDictionary<MetalTextureBuffer, byte> _textureBuffers = new();
    private readonly object _tboIndexSync = new();
    private readonly Dictionary<ulong, HashSet<MetalTextureBuffer>> _tboByBuffer = new();
    private readonly Stack<HashSet<MetalTextureBuffer>> _tboSetPool = new();
    private int _tboBufferCount;
    private readonly ConcurrentDictionary<MetalProgram, byte> _programs = new();
    private readonly ConcurrentDictionary<MetalSampler, byte> _samplers = new();
    private readonly object _sync = new();
    private Action<Action> _interruptAction;
    private readonly long _sessionStartMs = Environment.TickCount64;
    private long _deviceBaselineAllocatedBytes;
    private long _lastDeviceAllocatedBytes;
    private long _frameCounter;
    private long _lastTrimTick;
    private long _lastColdEvictTick;
    private long _lastMemSummaryTick;
    private long _lastArchiveCheckpointTick;
    private long _lastPauseCompactTick;
    private long _lastComputeWriteCommitTicks;
    private long _lastBufferCopyCommitTicks;
    private long _lastCounterPollTicks;
    private int _mathModeLogged;
    private int _hasEnteredGameplay;
    private long _lastPresentTicks;
    private int _activeHeavyStreak;
    private int _activeLightStreak;
    private int _isActiveHeavyRendering;
    private int _disposed;
    private readonly Func<bool> _isGameplayActiveDelegate;
    private readonly Func<bool> _isActiveHeavyRenderingDelegate;

    public static Func<string> PipelineCacheScope { get; set; }

    public bool PresentPacingAllowed { get; set; } = true;
    public bool RelaxQueryFlushing { get; set; }
    public bool DetachPlayTimeWarmUps { get; set; }

    public event EventHandler<ScreenCaptureImageInfo> ScreenCaptured;

    public bool PreferThreading => true;
    public IPipeline Pipeline => _pipeline;
    public IWindow Window => _window;
    public uint ProgramCount => (uint)_programs.Count;
    public bool SupportsUnifiedGpuBuffers => _caps.SupportsNoCopy16k;

    internal MetalPipeline PipelineImpl => _pipeline;
    internal MetalCounterPool CounterPool => _counterPool;
    internal MetalMemoryAllocator Allocator => _allocator;
    internal MetalCapabilities MetalCaps => _caps;
    internal long CurrentFrame => Volatile.Read(ref _frameCounter);
    internal bool HasEnteredGameplay => Volatile.Read(ref _hasEnteredGameplay) != 0;
    internal void MarkGameplayEntered() => Volatile.Write(ref _hasEnteredGameplay, 1);
    internal bool IsActiveHeavyRendering
    {
        get
        {
            if (!HasEnteredGameplay) return false;
            long lastPresent = Volatile.Read(ref _lastPresentTicks);
            if (lastPresent == 0) return false;
            long elapsedMs = (Stopwatch.GetTimestamp() - lastPresent) * 1000L / Stopwatch.Frequency;
            // Real loading screen / pause (>= 1000 ms without Present): resume AOT manifest preload.
            // Never flip during transient 150-500 ms combat hitches.
            if (elapsedMs >= 1000L) return false;
            return Volatile.Read(ref _isActiveHeavyRendering) != 0;
        }
    }

    internal void NoteFramePresented()
    {
        MarkGameplayEntered();
        Volatile.Write(ref _lastPresentTicks, Stopwatch.GetTimestamp());
        _pipeline.TakeFrameActivityCounters(out int frameDraws, out int frameComputes);
        // 2D menus (e.g. SSBU stage select draws up to ~340 UI quads with 0 compute at <12% RT load);
        // 3D gameplay (SSBU combat, Hogwarts Legacy) emits compute passes or >=500 draws, pausing AOT within 3 frames.
        bool heavyFrame = frameDraws >= 500 || frameComputes >= 1;
        if (heavyFrame)
        {
            _activeLightStreak = 0;
            if (++_activeHeavyStreak >= 3)
            {
                _activeHeavyStreak = 3;
                Volatile.Write(ref _isActiveHeavyRendering, 1);
            }
        }
        else
        {
            _activeHeavyStreak = 0;
            if (++_activeLightStreak >= 30)
            {
                _activeLightStreak = 30;
                Volatile.Write(ref _isActiveHeavyRendering, 0);
            }
        }
    }
    internal ulong AsyncFrame = 1;

    internal MetalRenderer(ulong device, MetalCapabilities caps)
    {
        _device = device;
        _caps = caps;
        _allocator = new MetalMemoryAllocator(device, caps);
        if (_allocator.TryGetStats(out RbxMetalMemoryStats initStats))
        {
            _deviceBaselineAllocatedBytes = (long)initStats.DeviceCurrentAllocatedBytes;
        }
        _isGameplayActiveDelegate = () => HasEnteredGameplay;
        _isActiveHeavyRenderingDelegate = () => IsActiveHeavyRendering;
        Func<ulong> getDeviceAllocatedBytes = () => (ulong)Math.Max(0L, Volatile.Read(ref _lastDeviceAllocatedBytes));
        _compileScheduler = new MetalCompileScheduler(
            _isGameplayActiveDelegate,
            getDeviceAllocatedBytes,
            _isActiveHeavyRenderingDelegate);
        // Defer archive open until CreateProgram/PreFrame after LoadApplication sets GraphicsConfig.TitleId,
        // preventing every fresh process from colliding in games/default/cache/metal/.
        _shaderCache = new MetalShaderCache(device, getDeviceAllocatedBytes);
        _shaderCache.SetMetal4Mode(_caps.SupportsMetal4Queue);
        _counterPool = new MetalCounterPool(this, device);
        _pipeline = new MetalPipeline(this, device);
        _window = new MetalWindow(this, device);
    }

    public void Initialize(GraphicsDebugLevel logLevel)
    {
        _ = logLevel;
        string tid = PipelineCacheScope?.Invoke() ?? GraphicsConfig.TitleId;
        if (!string.IsNullOrWhiteSpace(tid))
        {
            _shaderCache.EnsureInitialized(tid);
        }
    }

    public void BackgroundContextAction(Action action, bool alwaysBackground = false)
    {
        // Ryujinx's MemoryTracking / VirtualMemoryEvent calls BackgroundContextAction(..., alwaysBackground: true)
        // expecting synchronous completion before unprotecting guest memory pages (matching VulkanRenderer).
        // Deferring fire-and-forget onto _compileScheduler lets the guest read stale GPU buffers and lets
        // late background readbacks overwrite reallocated guest RAM (shader code / command buffers).
        _ = alwaysBackground;
        action?.Invoke();
    }

    public BufferHandle CreateBuffer(int size, BufferAccess access = BufferAccess.Default)
    {
        BufferAccess memType = access & BufferAccess.MemoryTypeMask;
        RbxMetalStorage storage = memType == BufferAccess.DeviceMemory
            ? RbxMetalStorage.Private
            : RbxMetalStorage.Shared;
        const RbxMetalBufferUsage usage =
            RbxMetalBufferUsage.Uniform | RbxMetalBufferUsage.Vertex | RbxMetalBufferUsage.Index |
            RbxMetalBufferUsage.Storage | RbxMetalBufferUsage.Indirect;

        bool suballoc = size <= 512 * 1024;
        if (_allocator.TryCreateBuffer((ulong)Math.Max(16, size), storage, usage, suballoc, out var buf))
        {
            return MetalBuffer.ToGalHandle(buf.NativeHandle);
        }
        return BufferHandle.Null;
    }

    public BufferHandle CreateBuffer(nint pointer, int size)
    {
        var buf = _allocator.CreateSharedCopyBuffer(pointer, size);
        return buf != null ? MetalBuffer.ToGalHandle(buf.NativeHandle) : BufferHandle.Null;
    }

    public BufferHandle CreateBufferSparse(ReadOnlySpan<BufferRange> storageBuffers)
    {
        int total = 0;
        for (int i = 0; i < storageBuffers.Length; i++) total += Math.Max(0, storageBuffers[i].Size);
        return CreateBuffer(Math.Max(16, total), BufferAccess.Default);
    }

    public bool PrepareHostMapping(nint address, ulong size)
    {
        _ = address; _ = size;
        return false;
    }

    public bool PrepareUnifiedBufferMapping(nint address, ulong size, Action onReleased, out long importToken, bool fullGpuUsage = true)
    {
        _ = fullGpuUsage;
        return _allocator.PrepareUnifiedBufferMapping(address, size, onReleased, out importToken);
    }

    public BufferHandle CreateUnifiedBuffer(nint pointer, int size, long importToken)
    {
        var buf = _allocator.CreateBufferFromImportToken(pointer, size, importToken, fullGpuUsage: true, requireUnified: true);
        return buf != null ? MetalBuffer.ToGalHandle(buf.NativeHandle) : BufferHandle.Null;
    }

    public BufferHandle CreateImportedBuffer(nint pointer, int size, long importToken)
    {
        var buf = _allocator.CreateBufferFromImportToken(pointer, size, importToken, fullGpuUsage: false);
        return buf != null ? MetalBuffer.ToGalHandle(buf.NativeHandle) : BufferHandle.Null;
    }

    public bool EnsureUnifiedBufferIdle(BufferHandle buffer, int offset, int size)
    {
        _ = offset; _ = size;
        if (Volatile.Read(ref _disposed) != 0 || !_allocator.TryGetBuffer(buffer, out var buf) || !buf.IsUnifiedNoCopy)
        {
            return false;
        }
        // Thread-safe O(1) GPU-idle query: returns waited=0 without flushing or mutating render-thread
        // pipeline state when no active/in-flight Metal command buffer references this unified buffer.
        bool onRenderThread = _pipeline.IsCurrentThreadRenderThread;
        bool wasInActiveCmd = onRenderThread && _pipeline.IsBufferUsedInActiveCmd(buf.NativeHandle);
        int status = MetalRhiNative.BufferEnsureIdle(_device, buf.NativeHandle, out byte waited);
        if (status != (int)RbxMetalStatus.Ok || waited == 0)
        {
            return false;
        }
        if (wasInActiveCmd)
        {
            _pipeline.NotifyCommandBufferCommitted();
        }
        _pipeline.MarkExternalUpload();
        _pipeline.InvalidateComputeStageCache();
        return true;
    }

    internal void TrackTextureBufferRef(ulong bufNative, MetalTextureBuffer mtb)
    {
        if (bufNative == 0 || mtb == null) return;
        lock (_tboIndexSync)
        {
            if (!_tboByBuffer.TryGetValue(bufNative, out HashSet<MetalTextureBuffer> set))
            {
                set = _tboSetPool.Count > 0 ? _tboSetPool.Pop() : new HashSet<MetalTextureBuffer>();
                _tboByBuffer[bufNative] = set;
                Volatile.Write(ref _tboBufferCount, _tboByBuffer.Count);
            }
            set.Add(mtb);
        }
    }

    internal void UntrackTextureBufferRef(ulong bufNative, MetalTextureBuffer mtb)
    {
        if (bufNative == 0 || mtb == null) return;
        lock (_tboIndexSync)
        {
            if (_tboByBuffer.TryGetValue(bufNative, out HashSet<MetalTextureBuffer> set))
            {
                set.Remove(mtb);
                if (set.Count == 0)
                {
                    _tboByBuffer.Remove(bufNative);
                    Volatile.Write(ref _tboBufferCount, _tboByBuffer.Count);
                    if (_tboSetPool.Count < 64)
                    {
                        _tboSetPool.Push(set);
                    }
                }
            }
        }
    }

    internal bool HasTextureBufferRefs(ulong bufNative)
    {
        if (bufNative == 0 || Volatile.Read(ref _tboBufferCount) == 0) return false;
        lock (_tboIndexSync)
        {
            return _tboByBuffer.ContainsKey(bufNative);
        }
    }

    public void DeleteBuffer(BufferHandle buffer)
    {
        ulong bufNative = MetalBuffer.FromGalHandle(buffer);
        if (bufNative != 0)
        {
            HashSet<MetalTextureBuffer> affected = null;
            lock (_tboIndexSync)
            {
                if (_tboByBuffer.Remove(bufNative, out affected))
                {
                    Volatile.Write(ref _tboBufferCount, _tboByBuffer.Count);
                }
            }
            if (affected != null)
            {
                foreach (MetalTextureBuffer mtb in affected)
                {
                    mtb.EvictBuffer(bufNative);
                }
                affected.Clear();
                lock (_tboIndexSync)
                {
                    if (_tboSetPool.Count < 64)
                    {
                        _tboSetPool.Push(affected);
                    }
                }
            }
        }
        _allocator.DestroyBuffer(buffer);
    }

    public unsafe PinnedSpan<byte> GetBufferData(BufferHandle buffer, int offset, int size)
    {
        return ReadBufferInternal(buffer, offset, size, syncFlush: true);
    }

    public unsafe PinnedSpan<byte> GetBufferDataAfterSync(BufferHandle buffer, int offset, int size)
    {
        return ReadBufferInternal(buffer, offset, size, syncFlush: false);
    }

    private unsafe PinnedSpan<byte> ReadBufferInternal(BufferHandle buffer, int offset, int size, bool syncFlush)
    {
        if (offset < 0 || size <= 0 || Volatile.Read(ref _disposed) != 0 || !_allocator.TryGetBuffer(buffer, out var buf))
        {
            return default;
        }
        if ((ulong)offset > buf.SizeBytes || (ulong)size > buf.SizeBytes - (ulong)offset)
        {
            return default;
        }

        // Off-render-thread reads (ThreadedRenderer.GetBufferDataAfterSync on GPU.MainThread or
        // guest threads after WaitSync) already waited for the sync covering the flushed GPU write
        // (including any dirty TBO fallback writebacks flushed before MTLSharedEvent signal).
        // Return a zero-copy, zero-alloc refcounted view into the coherent unified-memory buffer
        // instead of breaking open TBDR passes cross-thread or draining the entire GPU queue.
        bool isRenderThread = _pipeline.IsCurrentThreadRenderThread;
        bool doSyncFlush = syncFlush && isRenderThread;
        if (!doSyncFlush && buf.HostPtr != nint.Zero && buf.TryAddRef())
        {
            return new PinnedSpan<byte>((void*)(buf.HostPtr + offset), size, buf.ReleaseAction);
        }

        if (buf.IsUnifiedNoCopy && buf.HostPtr != nint.Zero)
        {
            bool activeInCmd = doSyncFlush && _pipeline.IsBufferUsedInActiveCmd(buf.NativeHandle);
            if (activeInCmd)
            {
                _pipeline.EndActiveRenderPass();
            }
            if (MetalRhiNative.BufferEnsureIdle(_device, buf.NativeHandle, out _) == (int)RbxMetalStatus.Ok)
            {
                if (activeInCmd)
                {
                    _pipeline.NotifyCommandBufferCommitted();
                }
                if (buf.TryAddRef())
                {
                    return new PinnedSpan<byte>((void*)(buf.HostPtr + offset), size, buf.ReleaseAction);
                }
            }
            else if (activeInCmd)
            {
                _pipeline.NotifyCommandBufferCommitted();
            }
        }

        bool flushActive = doSyncFlush && (buf.Storage == RbxMetalStorage.Private || _pipeline.IsBufferUsedInActiveCmd(buf.NativeHandle));
        if (flushActive)
        {
            _pipeline.EndActiveRenderPass();
        }

        nint raw = Marshal.AllocHGlobal(size);
        Span<byte> dst = new Span<byte>((void*)raw, size);
        if (!buf.TryRead((ulong)offset, dst))
        {
            if (flushActive)
            {
                _pipeline.NotifyCommandBufferCommitted();
            }
            Marshal.FreeHGlobal(raw);
            return default;
        }
        if (flushActive)
        {
            _pipeline.NotifyCommandBufferCommitted();
        }
        return new PinnedSpan<byte>((void*)raw, size, () => Marshal.FreeHGlobal(raw));
    }

    public void SetBufferData(BufferHandle buffer, int offset, ReadOnlySpan<byte> data)
    {
        if (data.IsEmpty || !_allocator.TryGetBuffer(buffer, out var buf)) return;
        bool isRenderThread = _pipeline.IsCurrentThreadRenderThread;
        bool ok = buf.TryWriteEx((ulong)Math.Max(0, offset), data, out bool endedRenderPass);
        if (endedRenderPass)
        {
            if (isRenderThread)
            {
                _pipeline.MarkRenderPassClosedFromNative();
            }
            else
            {
                _pipeline.MarkExternalUpload();
            }
            if (ok)
            {
                _pipeline.InvalidateComputeStageCache();
            }
            return;
        }

        // Fast path: on Metal 4 on the render thread, blits run inside computeEnc4 without
        // closing the encoder, and during an active render pass on any backend neither
        // MarkExternalUpload nor InvalidateComputeStageCache can run — skip both locks.
        bool checkComputeCache = ok && !_pipeline.IsRenderPassActive && !_caps.SupportsMetal4Queue;
        if (isRenderThread && !checkComputeCache)
        {
            return;
        }

        bool activeInCmd = _pipeline.IsBufferUsedInActiveCmd(buf.NativeHandle);
        bool hasTboRefs = !activeInCmd && HasTextureBufferRefs(buf.NativeHandle);
        bool referenced = activeInCmd || hasTboRefs;
        if (!isRenderThread && (referenced || buf.Storage == RbxMetalStorage.Private))
        {
            _pipeline.MarkExternalUpload();
        }
        if (checkComputeCache && referenced)
        {
            _pipeline.InvalidateComputeStageCacheIfBlitClosesEncoder();
        }
    }

    public IImageArray CreateImageArray(int size, bool isBuffer) => new MetalImageArray(_device, size, isBuffer);
    public ITextureArray CreateTextureArray(int size, bool isBuffer) => new MetalTextureArray(_device, size, isBuffer);

    public IProgram CreateProgram(ShaderSource[] shaders, ShaderInfo info)
    {
        // Use MTLMathModeSafe globally across all Switch titles so UE4/Zelda/Xenoblade/etc.
        // shaders do not emit intermediate NaN/Inf under -ffast-math (blinding white bloom / black
        // NaN blocks), and keep Metal 4 binary archive keys aligned across games.
        string tid = PipelineCacheScope?.Invoke() ?? GraphicsConfig.TitleId;
        _shaderCache.EnsureInitialized(tid);
        bool preciseMath = true;
        if (Interlocked.CompareExchange(ref _mathModeLogged, 1, 0) == 0)
        {
            Ryujinx.Common.EmbeddedLaunchDiagnostics.Record(
                "configuration",
                "metalMathMode",
                detail: preciseMath
                    ? "Metal math mode safe (Inf and NaN kept)"
                    : "Metal math mode relaxed");
        }
        MetalProgram prog = null;
        prog = new MetalProgram(
            _device,
            _compileScheduler,
            _shaderCache,
            shaders,
            info,
            preciseMath,
            () => { if (prog != null) _programs.TryRemove(prog, out _); },
            _isGameplayActiveDelegate);
        _programs[prog] = 0;
        return prog;
    }

    public IProgram LoadProgramBinary(byte[] programBinary, bool hasFragmentShader, ShaderInfo info)
    {
        _ = programBinary; _ = hasFragmentShader; _ = info;
        return null;
    }

    public ISampler CreateSampler(SamplerCreateInfo info)
    {
        MetalSampler sampler = null;
        sampler = new MetalSampler(_device, info, () => { if (sampler != null) _samplers.TryRemove(sampler, out _); });
        _samplers[sampler] = 0;
        return sampler;
    }

    public ITexture CreateTexture(TextureCreateInfo info)
    {
        if (info.Target == Target.TextureBuffer)
        {
            var tb = new MetalTextureBuffer(this, _device, info);
            RegisterTexture(tb);
            return tb;
        }

        RbxMetalPixelFormat fmt = MetalFormatTable.ToPixelFormat(info.Format);
        RbxMetalTextureType texType = MetalFormatTable.ToTextureType(info.Target);
        RbxMetalTextureUsage usage = RbxMetalTextureUsage.ShaderRead;
        if (!MetalFormatTable.IsCompressed(fmt) &&
            fmt != RbxMetalPixelFormat.Rgb9E5Float &&
            texType != RbxMetalTextureType.Tex1D &&
            texType != RbxMetalTextureType.Tex1DArray &&
            texType != RbxMetalTextureType.TexBuffer)
        {
            usage |= RbxMetalTextureUsage.RenderTarget;
        }
        if (!MetalFormatTable.IsCompressed(fmt) &&
            !MetalFormatTable.IsDepthOrStencil(fmt) &&
            (!MetalFormatTable.IsSrgb(fmt) ||
             fmt is RbxMetalPixelFormat.Rgba8Srgb or RbxMetalPixelFormat.Bgra8Srgb) &&
            !MetalFormatTable.IsPacked16(fmt) &&
            fmt != RbxMetalPixelFormat.Rgb9E5Float &&
            info.Samples <= 1)
        {
            usage |= RbxMetalTextureUsage.ShaderWrite;
        }
        if (texType != RbxMetalTextureType.TexBuffer &&
            fmt is not (RbxMetalPixelFormat.D16Unorm or RbxMetalPixelFormat.D32Float or RbxMetalPixelFormat.S8Uint))
        {
            usage |= RbxMetalTextureUsage.PixelView;
        }

        RbxMetalStorage storage = RbxMetalStorage.Private;
        if (_allocator.TryCreateTextureHandle(
                (uint)Math.Max(1, info.Width),
                (uint)Math.Max(1, info.Height),
                (uint)(info.Target == Target.Texture3D ? Math.Max(1, info.Depth) : Math.Max(1, info.GetLayers())),
                (uint)Math.Max(1, info.Levels),
                (uint)Math.Max(1, info.Samples),
                texType,
                fmt,
                usage,
                storage,
                // Allow MTLHeap suballocation for mipmapped ASTC/compressed textures <= 1024x1024
                // (capped natively at 512 KiB in 4 MiB heaps), small non-depth mipmapped textures <= 256x256,
                // and single-mip small textures <= 512x512 (capped natively at 256 KiB in 2 MiB heaps).
                allowHeapSuballoc: (MetalFormatTable.IsCompressed(fmt) && info.Width <= 1024 && info.Height <= 1024 && info.Samples <= 1) ||
                                   (!MetalFormatTable.IsDepthOrStencil(fmt) && info.Width <= 256 && info.Height <= 256 && info.Samples <= 1) ||
                                   (info.Levels == 1 && info.Width <= 512 && info.Height <= 512 && info.Samples <= 1),
                out ulong texHandle,
                out RbxMetalStorage effectiveStorage))
        {
            SwizzleComponent swizzleR = info.SwizzleR;
            SwizzleComponent swizzleG = info.SwizzleG;
            SwizzleComponent swizzleB = info.SwizzleB;
            SwizzleComponent swizzleA = info.SwizzleA;
            MetalFormatTable.ApplyPackedFormatSwizzle(info.Format, ref swizzleR, ref swizzleG, ref swizzleB, ref swizzleA);

            bool needsSwizzle = swizzleR != SwizzleComponent.Red ||
                                swizzleG != SwizzleComponent.Green ||
                                swizzleB != SwizzleComponent.Blue ||
                                swizzleA != SwizzleComponent.Alpha;
            bool needsStencilView = info.DepthStencilMode == DepthStencilMode.Stencil &&
                                    fmt is RbxMetalPixelFormat.D24UnormS8 or RbxMetalPixelFormat.D32FloatS8;
            if ((needsSwizzle || needsStencilView) &&
                effectiveStorage != RbxMetalStorage.Memoryless &&
                texType != RbxMetalTextureType.TexBuffer)
            {
                RbxMetalPixelFormat viewFmt = needsStencilView ? RbxMetalPixelFormat.X32S8 : fmt;
                var viewDesc = new RbxMetalTextureViewDesc
                {
                    SourceTexture = texHandle,
                    TextureType = (uint)texType,
                    PixelFormat = (uint)viewFmt,
                    FirstLevel = 0u,
                    LevelCount = (uint)Math.Max(1, info.Levels),
                    FirstLayer = 0u,
                    LayerCount = (uint)(info.Target == Target.Texture3D ? 1 : Math.Max(1, info.GetLayers())),
                    Swizzle = new RbxMetalSwizzle
                    {
                        R = MetalFormatTable.ToSwizzle(swizzleR),
                        G = MetalFormatTable.ToSwizzle(swizzleG),
                        B = MetalFormatTable.ToSwizzle(swizzleB),
                        A = MetalFormatTable.ToSwizzle(swizzleA),
                    },
                };
                if (MetalRhiNative.TextureCreateView(_device, ref viewDesc, out ulong viewHandle) == (int)RbxMetalStatus.Ok &&
                    viewHandle != 0)
                {
                    var viewTex = new MetalTexture(
                        this,
                        _device,
                        viewHandle,
                        info,
                        viewFmt,
                        effectiveStorage,
                        isAlias: false,
                        backingHandle: texHandle);
                    RegisterTexture(viewTex);
                    return viewTex;
                }
            }

            var tex = new MetalTexture(this, _device, texHandle, info, fmt, effectiveStorage);
            RegisterTexture(tex);
            return tex;
        }

        Logger.Warning?.Print(LogClass.Gpu, $"Metal texture creation failed for {info.Target} {info.Format} {info.Width}x{info.Height}; substituting 1x1 fallback texture.");
        if (_allocator.TryCreateTextureHandle(
                1u,
                1u,
                1u,
                1u,
                1u,
                RbxMetalTextureType.Tex2D,
                RbxMetalPixelFormat.Rgba8Unorm,
                RbxMetalTextureUsage.ShaderRead | RbxMetalTextureUsage.RenderTarget,
                RbxMetalStorage.Private,
                allowHeapSuballoc: true,
                out ulong fbHandle,
                out RbxMetalStorage fbStorage))
        {
            var fallbackTex = new MetalTexture(this, _device, fbHandle, 1u, 1u, RbxMetalPixelFormat.Rgba8Unorm, fbStorage);
            RegisterTexture(fallbackTex);
            return fallbackTex;
        }
        return new MetalTexture(_device, 0ul, 1u, 1u, RbxMetalPixelFormat.Rgba8Unorm, RbxMetalStorage.Private);
    }

    internal void RegisterTexture(ITexture tex)
    {
        if (tex != null)
        {
            _textures[tex] = 0;
            if (tex is MetalTextureBuffer tb)
            {
                _textureBuffers[tb] = 0;
            }
        }
    }

    internal void UnregisterTexture(ITexture tex)
    {
        if (tex != null)
        {
            _textures.TryRemove(tex, out _);
            if (tex is MetalTextureBuffer tb)
            {
                _textureBuffers.TryRemove(tb, out _);
            }
        }
    }

    public Capabilities GetCapabilities() => _caps.ToGalCapabilities();

    public HardwareInfo GetHardwareInfo() => new("Apple", _caps.DeviceName, $"Apple Metal Family {_caps.GpuFamilyApple} (Native RHI)");

    public void CreateSync(ulong id, bool strict)
    {
        if (Volatile.Read(ref _disposed) != 0) return;
        _pipeline.BindRenderThread();
        // Only bypass TBDR/inter-pass pacing when an uncommitted occlusion query has aged >= 8 ms,
        // preventing 250 ms menu stalls without shattering 33 ms outdoor TBDR passes on every query.
        bool hasAgedUnflushedQueries = _counterPool.HasAgedUnflushedQueries(Stopwatch.Frequency / 125L);
        bool flushNow = strict;
        byte flushMode = flushNow ? (byte)1 : (byte)0;
        if (strict && _pipeline.IsRenderPassActive && !_pipeline.HasPendingReadbackCopy && !hasAgedUnflushedQueries)
        {
            long lastCommit = _pipeline.LastCommitTicks;
            long minInterval = Stopwatch.Frequency / 250L; // 4 ms TBDR render-pass pacing
            if (lastCommit != 0 && (Stopwatch.GetTimestamp() - lastCommit) < minInterval)
            {
                flushNow = false;
                flushMode = _pipeline.HasPendingComputeWrite ? (byte)2 : (byte)0;
            }
        }
        else if (strict && !_pipeline.IsRenderPassActive && !_pipeline.HasPendingReadbackCopy && !_pipeline.HasPendingBufferCopy && !_pipeline.HasPendingComputeWrite && !hasAgedUnflushedQueries)
        {
            long lastCommit = _pipeline.LastCommitTicks;
            long minInterPassInterval = Stopwatch.Frequency / 500L; // 2 ms inter-pass commit coalescing
            if (lastCommit != 0 && (Stopwatch.GetTimestamp() - lastCommit) < minInterPassInterval)
            {
                flushNow = false;
                flushMode = 0;
            }
        }
        else if (!strict && _pipeline.IsRenderPassActive)
        {
            // Never split an open TBDR pass for non-strict WaitForIdle syncs; defer commit to
            // render-pass end when a runtime-writable Compute+StorageWrite is pending (>= 0.5 ms).
            if (_pipeline.HasPendingComputeWrite)
            {
                long nowCompute = Stopwatch.GetTimestamp();
                long lastComputeCommit = Volatile.Read(ref _lastComputeWriteCommitTicks);
                long minComputeWriteInterval = Stopwatch.Frequency / 2000L; // 0.5 ms decoupled pacing
                if (lastComputeCommit == 0 || (nowCompute - lastComputeCommit) >= minComputeWriteInterval)
                {
                    flushMode = 2;
                }
            }
        }
        else if (!strict && !_pipeline.IsRenderPassActive)
        {
            // Commit true DMA texture-to-buffer readback copies immediately before the next 3D
            // pass queues behind them. Pace runtime-writable Compute+StorageWrite at 0.5 ms so guest
            // CPU waits don't merge behind the next 3D render pass; keep decoupled non-strict
            // CopyBuffer pacing at 2 ms using its own timestamp.
            if (_pipeline.HasPendingReadbackCopy)
            {
                flushNow = true;
                flushMode = 1;
            }
            else if (_pipeline.HasPendingComputeWrite)
            {
                long nowCompute = Stopwatch.GetTimestamp();
                long lastComputeCommit = Volatile.Read(ref _lastComputeWriteCommitTicks);
                long minComputeWriteInterval = Stopwatch.Frequency / 2000L; // 0.5 ms decoupled pacing
                if (lastComputeCommit == 0 || (nowCompute - lastComputeCommit) >= minComputeWriteInterval)
                {
                    flushNow = true;
                    flushMode = 1;
                }
            }
            else if (_pipeline.HasPendingBufferCopy)
            {
                long nowCopy = Stopwatch.GetTimestamp();
                long lastCopyCommit = Volatile.Read(ref _lastBufferCopyCommitTicks);
                long minAsyncWriteInterval = Stopwatch.Frequency / 500L; // 2 ms decoupled pacing
                if (lastCopyCommit == 0 || (nowCopy - lastCopyCommit) >= minAsyncWriteInterval)
                {
                    flushNow = true;
                    flushMode = 1;
                    Volatile.Write(ref _lastBufferCopyCommitTicks, nowCopy);
                }
            }
        }
        bool hadPendingComputeWrite = _pipeline.HasPendingComputeWrite;
        if (flushMode == 1)
        {
            _pipeline.EndActiveRenderPass();
        }
        MetalRhiNative.SyncSignal(_device, id, flushMode);
        if (flushMode == 1)
        {
            if (hadPendingComputeWrite)
            {
                Volatile.Write(ref _lastComputeWriteCommitTicks, Stopwatch.GetTimestamp());
            }
            _pipeline.NotifyCommandBufferCommitted();
        }
        else if (flushMode == 2)
        {
            _pipeline.MarkUrgentFlushOnPassEnd();
            if (hadPendingComputeWrite)
            {
                Volatile.Write(ref _lastComputeWriteCommitTicks, Stopwatch.GetTimestamp());
            }
        }
        if (_counterPool.HasPending)
        {
            long pollNow = Stopwatch.GetTimestamp();
            long prevPoll = Volatile.Read(ref _lastCounterPollTicks);
            if (pollNow - prevPoll >= Stopwatch.Frequency / 250L)
            {
                Volatile.Write(ref _lastCounterPollTicks, pollNow);
                _counterPool.Update();
            }
        }
    }

    internal void NoteCommandBufferCommitted() => _counterPool.NoteCommandBufferCommitted();

    public void WaitSync(ulong id)
    {
        if (Volatile.Read(ref _disposed) != 0) return;
        MetalRhiNative.SyncWait(_device, id);
    }

    public ulong GetCurrentSync() => Volatile.Read(ref _disposed) == 0 ? MetalRhiNative.SyncCurrent(_device) : 0ul;

    internal int TrimTextureBufferCaches()
    {
        int freed = 0;
        foreach (MetalTextureBuffer tb in _textureBuffers.Keys)
        {
            freed += tb.TrimStorageCache();
        }
        return freed;
    }

    public void PreFrame()
    {
        if (Volatile.Read(ref _disposed) != 0) return;
        _counterPool.Update();

        long frame = Interlocked.Increment(ref _frameCounter);
        if ((frame & 31L) == 0)
        {
            long nowTick = Stopwatch.GetTimestamp();
            long freq = Stopwatch.Frequency;
            int availPct = HostMemoryBudget.DeviceAvailablePercent;
            ulong rawDeviceBytes = 0ul;
            ulong engineDeviceBytes = 0ul;
            if (_allocator.TryGetStats(out RbxMetalMemoryStats memStats))
            {
                rawDeviceBytes = memStats.DeviceCurrentAllocatedBytes;
                long curBase = Volatile.Read(ref _deviceBaselineAllocatedBytes);
                if ((long)rawDeviceBytes < curBase)
                {
                    Volatile.Write(ref _deviceBaselineAllocatedBytes, (long)rawDeviceBytes);
                    curBase = (long)rawDeviceBytes;
                }
                ulong deltaBytes = rawDeviceBytes > (ulong)curBase ? (rawDeviceBytes - (ulong)curBase) : 0ul;
                ulong floorBytes = Math.Max(memStats.TexturesPrivateBytes, memStats.HeapsBytes);
                engineDeviceBytes = Math.Max(deltaBytes, floorBytes);
                Volatile.Write(ref _lastDeviceAllocatedBytes, (long)engineDeviceBytes);
            }
            const ulong SoftVramBytes = 1000UL * 1024UL * 1024UL;
            const ulong HardVramBytes = 1150UL * 1024UL * 1024UL;
            bool rawProcessDanger = rawDeviceBytes >= 2048UL * 1024UL * 1024UL ||
                                    (availPct >= 0 && availPct <= 6) ||
                                    HostMemoryBudget.AvailableBytes < 768UL * 1024UL * 1024UL;
            bool vramHigh = engineDeviceBytes >= SoftVramBytes || rawProcessDanger;
            bool vramHard = engineDeviceBytes >= HardVramBytes || rawProcessDanger;

            // Space native GPU trims well above GpuContext.CheckHostMemory() (10 s) so
            // metal_native never duplicates TextureCache/BufferCache trim churn every 5 s,
            // while stepping in at 15 s whenever Metal VRAM reaches 1,050 MiB.
            long trimIntervalTicks = vramHigh
                ? freq * 15L
                : ((availPct >= 0 && availPct <= 5)
                    ? freq * 20L
                    : ((availPct >= 0 && availPct <= 10)
                        ? freq * 30L
                        : ((availPct >= 0 && availPct <= 25) ? freq * 45L : freq * 60L)));
            long prevTrimTick = Interlocked.Read(ref _lastTrimTick);
            if (prevTrimTick == 0 || (nowTick - prevTrimTick) >= trimIntervalTicks)
            {
                if (Interlocked.CompareExchange(ref _lastTrimTick, nowTick, prevTrimTick) == prevTrimTick)
                {
                    int effectiveAvail = vramHard
                        ? Math.Min(availPct >= 0 ? availPct : 5, 5)
                        : availPct;
                    if (vramHigh || (availPct >= 0 && availPct <= 25))
                    {
                        TrimTextureBufferCaches();
                        _allocator.TrimIfConstrained(effectiveAvail);
                    }
                    else
                    {
                        _allocator.TrimIfConstrained(availPct >= 0 ? availPct : 30);
                    }
                }
            }

            long prevSummaryTick = Interlocked.Read(ref _lastMemSummaryTick);
            if (prevSummaryTick == 0 || (nowTick - prevSummaryTick) >= freq * 10L)
            {
                if (Interlocked.CompareExchange(ref _lastMemSummaryTick, nowTick, prevSummaryTick) == prevSummaryTick)
                {
                    string summary = _allocator.FormatSummary();
                    if (!string.IsNullOrEmpty(summary))
                    {
                        string skipSummary = _pipeline.FormatDrawSkipSummary();
                        Logger.Warning?.Print(LogClass.Gpu, $"[MetalMemSummary] avail={availPct}% {summary} {skipSummary}");
                    }
                }
            }

            if (!_shaderCache.IsInitialized)
            {
                string tid = PipelineCacheScope?.Invoke() ?? GraphicsConfig.TitleId;
                if (!string.IsNullOrWhiteSpace(tid))
                {
                    _shaderCache.EnsureInitialized(tid);
                }
            }

            // Metal 4 archive serialization detaches each worker's serializer lock-free (<0.5 ms) and
            // flushes already-captured binaries + SSD stage cache on QOS_CLASS_BACKGROUND with zero XPC
            // compilation. Unlock gameplay checkpoints on 8 GiB iPhones (often running at 6-9% availPct)
            // when real free host headroom is >= 768 MiB or availPct >= 7, keeping cadence coarse (60-90 s).
            if (_caps.SupportsMetal4Queue && _caps.SupportsMetal4Compiler &&
                (!HasEnteredGameplay || availPct < 0 || availPct >= 7 ||
                 HostMemoryBudget.AvailableBytes >= 768UL * 1024UL * 1024UL))
            {
                int dirtyPsos = _shaderCache.DirtyCompiles;
                int dirtyStages = _shaderCache.DirtyStages;
                int dirtyObserved = _shaderCache.DirtyObservedPsos;
                bool quietCandidate = dirtyPsos >= 24 || dirtyStages >= 64 || dirtyObserved >= 32;
                bool capCandidate = dirtyPsos >= 192 || dirtyStages >= 256 || dirtyObserved >= 128;
                if (quietCandidate || capCandidate)
                {
                    long prevArchTick = Interlocked.Read(ref _lastArchiveCheckpointTick);
                    long elapsedTicks = prevArchTick == 0 ? long.MaxValue : (nowTick - prevArchTick);
                    bool shouldSave =
                        (quietCandidate && elapsedTicks >= freq * 30L && _compileScheduler.IsQuietForArchiveSave(1000)) ||
                        (capCandidate && elapsedTicks >= freq * 60L);
                    if (shouldSave &&
                        Interlocked.CompareExchange(ref _lastArchiveCheckpointTick, nowTick, prevArchTick) == prevArchTick)
                    {
                        _shaderCache.TryScheduleQuietCheckpoint(24, 64, 32);
                    }
                }
            }

            const ulong ShaderEvictDistressVramBytes = 1150UL * 1024UL * 1024UL;
            bool evictDistress = engineDeviceBytes >= ShaderEvictDistressVramBytes || rawProcessDanger;
            bool evictTrigger = _programs.Count > 512 && evictDistress;
            long evictIntervalTicks = freq * 30L;
            long prevEvictTick = Interlocked.Read(ref _lastColdEvictTick);
            if (evictTrigger && (prevEvictTick == 0 || (nowTick - prevEvictTick) >= evictIntervalTicks))
            {
                if (Interlocked.CompareExchange(ref _lastColdEvictTick, nowTick, prevEvictTick) == prevEvictTick)
                {
                    long nowMs = Environment.TickCount64;
                    long bootAgeMs = Math.Max(0L, nowMs - _sessionStartMs);
                    const long minIdleMs = 90_000L;
                    const int evictCap = 48;
                    MetalProgram activeProgram = _pipeline.CurrentProgram;
                    int evicted = 0;
                    foreach (MetalProgram prog in _programs.Keys)
                    {
                        if (ReferenceEquals(prog, activeProgram)) continue;
                        if (prog.TryEvictColdNativeResources(frame, 0L, nowMs, minIdleMs, bootAgeMs) && ++evicted >= evictCap)
                        {
                            break;
                        }
                    }
                }
            }
        }
    }

    public ICounterEvent ReportCounter(CounterType type, EventHandler<ulong> resultHandler, float divisor, bool hostReserved)
        => _counterPool.Report(type, resultHandler, divisor, hostReserved);

    public void ResetCounter(CounterType type) => _counterPool.Reset(type);

    public void UpdateCounters()
    {
        if (Volatile.Read(ref _disposed) != 0) return;
        _counterPool.Update();
    }

    public void SetInterruptAction(Action<Action> interruptAction) => _interruptAction = interruptAction;

    public void Screenshot() => _window.ScreenCaptureRequested = true;

    internal void OnScreenCaptured(ScreenCaptureImageInfo info) => ScreenCaptured?.Invoke(this, info);

    public void CheckpointPipelineCacheOnPause()
    {
        if (Volatile.Read(ref _disposed) != 0) return;
        _shaderCache.Checkpoint();
        int availPct = HostMemoryBudget.DeviceAvailablePercent;
        _allocator.TrimIfConstrained(availPct >= 0 ? availPct : 25);
        try
        {
            long nowTick = Stopwatch.GetTimestamp();
            long prevCompact = Interlocked.Read(ref _lastPauseCompactTick);
            bool cooldownElapsed = prevCompact == 0 || (nowTick - prevCompact) >= Stopwatch.Frequency * 60L;
            if (cooldownElapsed)
            {
                ulong freeBytes = HostMemoryBudget.AvailableBytes;
                long lohFrag = 0L;
                try
                {
                    var gcInfo = GC.GetGCMemoryInfo();
                    if (gcInfo.GenerationInfo.Length > 3)
                    {
                        lohFrag = gcInfo.GenerationInfo[3].FragmentationAfterBytes;
                    }
                }
                catch
                {
                }
                bool underPressure =
                    (availPct >= 0 && availPct <= 12) ||
                    (freeBytes > 0UL && freeBytes < 1024UL * 1024UL * 1024UL) ||
                    (lohFrag >= 128L * 1024L * 1024L && (availPct < 0 || availPct <= 18));
                if (underPressure &&
                    Interlocked.CompareExchange(ref _lastPauseCompactTick, nowTick, prevCompact) == prevCompact)
                {
                    // One-shot LOH compaction safely during pause only under real pressure.
                    System.Runtime.GCSettings.LargeObjectHeapCompactionMode =
                        System.Runtime.GCLargeObjectHeapCompactionMode.CompactOnce;
                    GC.Collect(2, GCCollectionMode.Forced, blocking: true, compacting: true);
                }
            }
        }
        catch
        {
        }
    }

    public bool CancelCompilesAtGuestStop(out int cancelledShaders, out int cancelledPipelines)
    {
        if (Volatile.Read(ref _disposed) != 0)
        {
            cancelledShaders = 0;
            cancelledPipelines = 0;
            return false;
        }
        MetalRhiNative.CancelPendingCompiles(_device, out _);
        cancelledShaders = _compileScheduler.DrainPendingBackgroundWork() + _compileScheduler.DrainPendingAotWork();
        cancelledPipelines = 0;
        return cancelledShaders > 0 || cancelledPipelines > 0;
    }

    public void BeginTeardown()
    {
        if (Volatile.Read(ref _disposed) != 0) return;
        MetalRhiNative.CancelPendingCompiles(_device, out _);
        _compileScheduler.DrainPendingBackgroundWork();
        _compileScheduler.DrainPendingAotWork();
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;

        BeginTeardown();
        MetalRhiNative.CmdFlush(_device, waitCompleted: 1);
        _pipeline.NotifyCommandBufferCommitted();

        _compileScheduler.Dispose();
        _window.Dispose();
        _pipeline.Dispose();
        _counterPool.Dispose();

        var progSnapshot = new System.Collections.Generic.List<MetalProgram>(_programs.Keys);
        _programs.Clear();
        foreach (var prog in progSnapshot)
        {
            prog.Dispose();
        }

        var texSnapshot = new System.Collections.Generic.List<ITexture>(_textures.Keys);
        _textures.Clear();
        _textureBuffers.Clear();
        lock (_tboIndexSync)
        {
            _tboByBuffer.Clear();
            _tboSetPool.Clear();
        }
        foreach (var tex in texSnapshot)
        {
            (tex as IDisposable)?.Dispose();
        }

        var sampSnapshot = new System.Collections.Generic.List<MetalSampler>(_samplers.Keys);
        _samplers.Clear();
        foreach (var samp in sampSnapshot)
        {
            samp.Dispose();
        }

        _shaderCache.Dispose();
        _allocator.Dispose();
        MetalDeferredStagePool.ClearStaticPools();

        ulong dev = Interlocked.Exchange(ref _device, 0);
        if (dev != 0)
        {
            MetalRhiNative.DeviceDestroy(dev);
        }
    }
}
