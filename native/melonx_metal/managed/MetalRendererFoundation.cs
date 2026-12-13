// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

using System;
using System.Threading;
using Ryujinx.Common;

namespace Ryujinx.Library.Metal;

/// <summary>
/// Phase 0-1 native Apple Metal RHI foundation.
/// Probes device capabilities, unified 16 KiB zero-copy support, MTLHeap suballocation,
/// and TBDR Memoryless render targets while keeping MoltenVK as default and automatic fallback.
/// </summary>
internal sealed class MetalRendererFoundation : IDisposable
{
    private ulong _device;

    public MetalCapabilities Capabilities { get; }
    public MetalMemoryAllocator Allocator { get; }

    // Phase 0-1 exposes device/memory/telemetry only; full draw & shader encoding lands in Phases 2-3.
    public bool IsFullRenderReady => false;

    private MetalRendererFoundation(ulong device, MetalCapabilities capabilities)
    {
        _device = device;
        Capabilities = capabilities;
        Allocator = new MetalMemoryAllocator(device, capabilities);
    }

    public static bool TryInitialize(nint caMetalLayer, out MetalRendererFoundation foundation, out string summary)
    {
        foundation = null;
        try
        {
            uint abi = MetalRhiNative.AbiVersion();
            if (abi != MetalRhiNative.ExpectedAbiVersion)
            {
                summary = FormattableString.Invariant($"Metal RHI ABI mismatch: expected {MetalRhiNative.ExpectedAbiVersion}, got {abi}");
                EmbeddedLaunchDiagnostics.Record("metalRhi", "unavailable", code: 1, detail: summary);
                return false;
            }

            int status = MetalRhiNative.DeviceCreate(caMetalLayer, out ulong device, out RbxMetalCaps rawCaps);
            if (status != (int)RbxMetalStatus.Ok || device == 0)
            {
                summary = FormattableString.Invariant($"Metal RHI device create failed with status {status}");
                EmbeddedLaunchDiagnostics.Record("metalRhi", "unavailable", code: status, detail: summary);
                return false;
            }

            var caps = new MetalCapabilities(in rawCaps);
            foundation = new MetalRendererFoundation(device, caps);
            summary = caps.FormatSummary() + "; " + foundation.Allocator.FormatSummary();
            EmbeddedLaunchDiagnostics.Record("metalRhi", "probed", detail: summary);
            return true;
        }
        catch (Exception ex) when (ex is DllNotFoundException or EntryPointNotFoundException)
        {
            summary = ex.Message;
            EmbeddedLaunchDiagnostics.Record("metalRhi", "unavailable", code: -1, detail: summary);
            return false;
        }
        catch (Exception ex)
        {
            summary = $"{ex.GetType().Name}: {ex.Message}";
            EmbeddedLaunchDiagnostics.Record("metalRhi", "failed", code: -2, detail: summary);
            return false;
        }
    }

    public void Dispose()
    {
        ulong handle = Interlocked.Exchange(ref _device, 0);
        if (handle != 0)
        {
            MetalRhiNative.DeviceDestroy(handle);
        }
    }
}
