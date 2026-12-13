// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

using System;
using System.Runtime.InteropServices;

namespace Ryujinx.Library.Metal;

internal enum RbxMetalStatus : int
{
    Ok = 0,
    ErrInvalidArg = -1,
    ErrNoDevice = -2,
    ErrOom = -3,
    ErrUnsupported = -4,
    ErrAlignment = -5,
    ErrLayer = -6,
    ErrInternal = -7,
}

internal enum RbxMetalStorage : uint
{
    Private = 0,
    Shared = 1,
    Memoryless = 2,
    UnifiedNoCopy = 3,
}

[Flags]
internal enum RbxMetalBufferUsage : uint
{
    Default = 0,
    Uniform = 1u << 0,
    Vertex = 1u << 1,
    Index = 1u << 2,
    Storage = 1u << 3,
    Staging = 1u << 4,
    Indirect = 1u << 5,
}

internal enum RbxMetalTextureType : uint
{
    Tex1D = 0,
    Tex2D = 1,
    Tex2DArray = 2,
    Tex3D = 3,
    TexCube = 4,
    TexCubeArray = 5,
    Tex2DMs = 6,
}

[Flags]
internal enum RbxMetalTextureUsage : uint
{
    ShaderRead = 1u << 0,
    ShaderWrite = 1u << 1,
    RenderTarget = 1u << 2,
    PixelView = 1u << 3,
    TransientRt = 1u << 4,
}

internal enum RbxMetalPixelFormat : uint
{
    Invalid = 0,
    R8Unorm = 1,
    Rg8Unorm = 2,
    Rgba8Unorm = 3,
    Rgba8Srgb = 4,
    Bgra8Unorm = 5,
    Bgra8Srgb = 6,
    R16Float = 7,
    Rg16Float = 8,
    Rgba16Float = 9,
    R32Float = 10,
    Rg32Float = 11,
    Rgba32Float = 12,
    R11G11B10Float = 13,
    Rgb10A2Unorm = 14,
    D16Unorm = 15,
    D24UnormS8 = 16,
    D32Float = 17,
    D32FloatS8 = 18,
    Astc4x4Ldr = 19,
    Astc4x4Srgb = 20,
    Astc5x4Ldr = 21,
    Astc5x4Srgb = 22,
    Astc5x5Ldr = 23,
    Astc5x5Srgb = 24,
    Astc6x5Ldr = 25,
    Astc6x5Srgb = 26,
    Astc6x6Ldr = 27,
    Astc6x6Srgb = 28,
    Astc8x5Ldr = 29,
    Astc8x5Srgb = 30,
    Astc8x6Ldr = 31,
    Astc8x6Srgb = 32,
    Astc8x8Ldr = 33,
    Astc8x8Srgb = 34,
    Astc10x5Ldr = 35,
    Astc10x5Srgb = 36,
    Astc10x6Ldr = 37,
    Astc10x6Srgb = 38,
    Astc10x8Ldr = 39,
    Astc10x8Srgb = 40,
    Astc10x10Ldr = 41,
    Astc10x10Srgb = 42,
    Astc12x10Ldr = 43,
    Astc12x10Srgb = 44,
    Astc12x12Ldr = 45,
    Astc12x12Srgb = 46,
    Bc1RgbaUnorm = 47,
    Bc1RgbaSrgb = 48,
    Bc2Unorm = 49,
    Bc2Srgb = 50,
    Bc3Unorm = 51,
    Bc3Srgb = 52,
    Bc4Unorm = 53,
    Bc5Unorm = 54,
    Bc6hUf16 = 55,
    Bc7Unorm = 56,
    Bc7Srgb = 57,
}

[StructLayout(LayoutKind.Sequential)]
internal unsafe struct RbxMetalCaps
{
    public uint AbiVersion;
    public uint MaxBufferLengthMb;
    public uint MaxTexture2DSize;
    public uint MaxTexture3DSize;
    public uint MaxTextureLayers;
    public uint PageSizeBytes;
    public uint GpuFamilyApple;
    public uint ArgumentBuffersTier;
    public ulong RecommendedMaxWorkingSetBytes;
    public byte HasUnifiedMemory;
    public byte SupportsNoCopy16k;
    public byte SupportsMemorylessRt;
    public byte SupportsResidencySets;
    public byte SupportsAstc;
    public byte SupportsBcFormats;
    public byte SupportsBarycentric;
    public byte SupportsShaderBFloat16;
    public fixed byte DeviceName[128];
}

[StructLayout(LayoutKind.Sequential)]
internal struct RbxMetalTextureDesc
{
    public uint Width;
    public uint Height;
    public uint DepthOrLayers;
    public uint MipLevels;
    public uint SampleCount;
    public uint TextureType;
    public uint PixelFormat;
    public uint Usage;
    public uint StorageHint;
    public byte AllowHeapSuballoc;
    public byte Reserved0;
    public byte Reserved1;
    public byte Reserved2;
}

[StructLayout(LayoutKind.Sequential)]
internal struct RbxMetalMemoryStats
{
    public ulong DeviceCurrentAllocatedBytes;
    public ulong DeviceRecommendedMaxBytes;
    public ulong PeakAllocatedBytes;
    public ulong HeapsBytes;
    public ulong HeapsUsedBytes;
    public ulong UnifiedNoCopyBytes;
    public ulong SharedBuffersBytes;
    public ulong PrivateBuffersBytes;
    public ulong TexturesPrivateBytes;
    public ulong TexturesMemorylessVirtualBytes;
    public ulong ArgumentBuffersBytes;
    public uint HeapsCount;
    public uint UnifiedNoCopyCount;
    public uint SharedBuffersCount;
    public uint PrivateBuffersCount;
    public uint TexturesPrivateCount;
    public uint TexturesMemorylessCount;
    public uint TrimPasses;
    public uint Reserved0;
    public ulong TrimReclaimedBytes;
}

internal static unsafe class MetalRhiNative
{
    private const string LibraryName = "RewindBoxMetalRhi";
    internal const uint ExpectedAbiVersion = 1u;

    [DllImport(LibraryName, EntryPoint = "rbx_metal_abi_version", CallingConvention = CallingConvention.Cdecl)]
    internal static extern uint AbiVersion();

    [DllImport(LibraryName, EntryPoint = "rbx_metal_device_create", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int DeviceCreate(nint caMetalLayer, out ulong outDevice, out RbxMetalCaps outCaps);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_device_destroy", CallingConvention = CallingConvention.Cdecl)]
    internal static extern void DeviceDestroy(ulong device);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_device_set_layer", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int DeviceSetLayer(ulong device, nint caMetalLayer);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_device_resize_layer", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int DeviceResizeLayer(ulong device, uint width, uint height, float contentsScale);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_device_present_clear_probe", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int DevicePresentClearProbe(ulong device, float r, float g, float b, float a);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_buffer_create", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int BufferCreate(ulong device, ulong size, uint storage, uint usage, byte allowHeapSuballoc, out ulong outBuffer);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_buffer_create_unified_nocopy", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int BufferCreateUnifiedNoCopy(
        ulong device,
        nint hostPtr,
        ulong size,
        uint usage,
        delegate* unmanaged[Cdecl]<nint, nint, ulong, void> releaseCallback,
        nint userCtx,
        out ulong outBuffer);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_buffer_destroy", CallingConvention = CallingConvention.Cdecl)]
    internal static extern void BufferDestroy(ulong device, ulong buffer);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_buffer_contents", CallingConvention = CallingConvention.Cdecl)]
    internal static extern nint BufferContents(ulong device, ulong buffer, out ulong outSize);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_buffer_write", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int BufferWrite(ulong device, ulong buffer, ulong offset, nint src, ulong size);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_buffer_read", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int BufferRead(ulong device, ulong buffer, ulong offset, nint dst, ulong size);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_buffer_copy", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int BufferCopy(ulong device, ulong src, ulong srcOffset, ulong dst, ulong dstOffset, ulong size);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_texture_create", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int TextureCreate(ulong device, ref RbxMetalTextureDesc desc, out ulong outTexture, out uint outEffectiveStorage);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_texture_destroy", CallingConvention = CallingConvention.Cdecl)]
    internal static extern void TextureDestroy(ulong device, ulong texture);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_texture_upload_2d", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int TextureUpload2D(
        ulong device,
        ulong texture,
        uint mipLevel,
        uint slice,
        uint x,
        uint y,
        uint width,
        uint height,
        uint bytesPerRow,
        nint pixels,
        ulong pixelBytes);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_memory_trim", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int MemoryTrim(ulong device, int deviceAvailablePercent, out ulong outReclaimedBytes);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_get_memory_stats", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int GetMemoryStats(ulong device, out RbxMetalMemoryStats outStats);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_format_memory_summary", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int FormatMemorySummary(ulong device, byte* output, int capacity);
}
