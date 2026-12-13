// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

using System;
using System.Text;

namespace Ryujinx.Library.Metal;

internal sealed class MetalCapabilities
{
    public uint AbiVersion { get; }
    public string DeviceName { get; }
    public uint MaxBufferLengthMb { get; }
    public uint MaxTexture2DSize { get; }
    public uint MaxTexture3DSize { get; }
    public uint MaxTextureLayers { get; }
    public uint PageSizeBytes { get; }
    public uint GpuFamilyApple { get; }
    public uint ArgumentBuffersTier { get; }
    public ulong RecommendedMaxWorkingSetBytes { get; }
    public bool HasUnifiedMemory { get; }
    public bool SupportsNoCopy16k { get; }
    public bool SupportsMemorylessRt { get; }
    public bool SupportsResidencySets { get; }
    public bool SupportsAstc { get; }
    public bool SupportsBcFormats { get; }

    public unsafe MetalCapabilities(in RbxMetalCaps raw)
    {
        AbiVersion = raw.AbiVersion;
        MaxBufferLengthMb = raw.MaxBufferLengthMb;
        MaxTexture2DSize = raw.MaxTexture2DSize;
        MaxTexture3DSize = raw.MaxTexture3DSize;
        MaxTextureLayers = raw.MaxTextureLayers;
        PageSizeBytes = raw.PageSizeBytes;
        GpuFamilyApple = raw.GpuFamilyApple;
        ArgumentBuffersTier = raw.ArgumentBuffersTier;
        RecommendedMaxWorkingSetBytes = raw.RecommendedMaxWorkingSetBytes;
        HasUnifiedMemory = raw.HasUnifiedMemory != 0;
        SupportsNoCopy16k = raw.SupportsNoCopy16k != 0;
        SupportsMemorylessRt = raw.SupportsMemorylessRt != 0;
        SupportsResidencySets = raw.SupportsResidencySets != 0;
        SupportsAstc = raw.SupportsAstc != 0;
        SupportsBcFormats = raw.SupportsBcFormats != 0;

        fixed (byte* namePtr = raw.DeviceName)
        {
            int len = 0;
            while (len < 128 && namePtr[len] != 0)
            {
                len++;
            }
            DeviceName = len > 0 ? Encoding.UTF8.GetString(namePtr, len) : "Apple Metal GPU";
        }
    }

    public string FormatSummary() => FormattableString.Invariant(
        $"device={DeviceName}; appleFamily={GpuFamilyApple}; argTier={ArgumentBuffersTier}; " +
        $"unified={HasUnifiedMemory}; nocopy16k={SupportsNoCopy16k}; memoryless={SupportsMemorylessRt}; " +
        $"residencySets={SupportsResidencySets}; astc={SupportsAstc}; page={PageSizeBytes}; " +
        $"workingSetMiB={RecommendedMaxWorkingSetBytes / (1024 * 1024)}");
}
