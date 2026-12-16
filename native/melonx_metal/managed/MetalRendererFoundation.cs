// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

using System;
using System.Threading;
using Ryujinx.Common;

namespace Ryujinx.Library.Metal;

/// <summary>
/// Native Apple Metal RHI entry point (Phases 0-4).
/// Probes device capabilities, unified 16 KiB zero-copy support, MTLHeap suballocation,
/// TBDR Memoryless render targets, and constructs <see cref="MetalRenderer"/> while
/// keeping MoltenVK as default and automatic fallback on any error.
/// </summary>
internal sealed class MetalRendererFoundation : IDisposable
{
    private ulong _device;

    public MetalCapabilities Capabilities { get; }
    public MetalMemoryAllocator Allocator { get; }

    public bool IsFullRenderReady => true;

    private MetalRendererFoundation(ulong device, MetalCapabilities capabilities)
    {
        _device = device;
        Capabilities = capabilities;
        Allocator = new MetalMemoryAllocator(device, capabilities);
    }

    public static bool TryInitialize(nint caMetalLayer, out MetalRendererFoundation foundation, out string summary)
    {
        foundation = null;
        if (!TryCreateDevice(caMetalLayer, out ulong device, out MetalCapabilities caps, out summary))
        {
            return false;
        }

        foundation = new MetalRendererFoundation(device, caps);
        summary = caps.FormatSummary() + "; " + foundation.Allocator.FormatSummary();
        EmbeddedLaunchDiagnostics.Record("metalRhi", "probed", detail: summary);
        return true;
    }

    public static bool TryCreateRenderer(nint caMetalLayer, out MetalRenderer renderer, out string summary)
    {
        renderer = null;
        if (!TryCreateDevice(caMetalLayer, out ulong device, out MetalCapabilities caps, out summary))
        {
            return false;
        }

        try
        {
            renderer = new MetalRenderer(device, caps);
            summary = caps.FormatSummary() + "; " + renderer.Allocator.FormatSummary();
            EmbeddedLaunchDiagnostics.Record("metalRhi", "active", detail: summary);
            return true;
        }
        catch (Exception ex)
        {
            MetalRhiNative.DeviceDestroy(device);
            summary = $"{ex.GetType().Name}: {ex.Message}";
            EmbeddedLaunchDiagnostics.Record("metalRhi", "fallbackToMoltenVk", code: -3, detail: summary);
            return false;
        }
    }

    private static bool TryCreateDevice(nint caMetalLayer, out ulong device, out MetalCapabilities caps, out string summary)
    {
        device = 0;
        caps = null;
        try
        {
            uint abi = MetalRhiNative.AbiVersion();
            if (abi != MetalRhiNative.ExpectedAbiVersion)
            {
                summary = FormattableString.Invariant($"Metal RHI ABI mismatch: expected {MetalRhiNative.ExpectedAbiVersion}, got {abi}");
                EmbeddedLaunchDiagnostics.Record("metalRhi", "unavailable", code: 1, detail: summary);
                return false;
            }

            int status = MetalRhiNative.DeviceCreate(caMetalLayer, out device, out RbxMetalCaps rawCaps);
            if (status != (int)RbxMetalStatus.Ok || device == 0)
            {
                summary = FormattableString.Invariant($"Metal RHI device create failed with status {status}");
                EmbeddedLaunchDiagnostics.Record("metalRhi", "unavailable", code: status, detail: summary);
                return false;
            }

            uint featureFlags = MetalRhiNative.DeviceGetFeatureFlags(device);
            caps = new MetalCapabilities(in rawCaps, featureFlags);
            summary = caps.FormatSummary();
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
            Allocator.Dispose();
            MetalRhiNative.DeviceDestroy(handle);
        }
    }
}
