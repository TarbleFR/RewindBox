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
    ErrShaderCompile = -8,
    ErrPipeline = -9,
    ErrCancelled = -10,
    ErrArchive = -11,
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
    Tex1DArray = 7,
    Tex2DMsArray = 8,
    TexBuffer = 9,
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
    R8Snorm = 58,
    R8Uint = 59,
    R8Sint = 60,
    Rg8Snorm = 61,
    Rg8Uint = 62,
    Rg8Sint = 63,
    Rgba8Snorm = 64,
    Rgba8Uint = 65,
    Rgba8Sint = 66,
    R16Unorm = 67,
    R16Snorm = 68,
    R16Uint = 69,
    R16Sint = 70,
    Rg16Unorm = 71,
    Rg16Snorm = 72,
    Rg16Uint = 73,
    Rg16Sint = 74,
    Rgba16Unorm = 75,
    Rgba16Snorm = 76,
    Rgba16Uint = 77,
    Rgba16Sint = 78,
    R32Uint = 79,
    R32Sint = 80,
    Rg32Uint = 81,
    Rg32Sint = 82,
    Rgba32Uint = 83,
    Rgba32Sint = 84,
    S8Uint = 85,
    Rgb9E5Float = 86,
    Rgb10A2Uint = 87,
    Bgr10A2Unorm = 88,
    B5G6R5Unorm = 89,
    Bgr5A1Unorm = 90,
    A1Bgr5Unorm = 91,
    Abgr4Unorm = 92,
    Etc2Rgb8 = 93,
    Etc2Rgb8Srgb = 94,
    Etc2Rgb8A1 = 95,
    Etc2Rgb8A1Srgb = 96,
    EacRgba8 = 97,
    EacRgba8Srgb = 98,
    EacR11Unorm = 99,
    EacR11Snorm = 100,
    EacRg11Unorm = 101,
    EacRg11Snorm = 102,
    Bc4Snorm = 103,
    Bc5Snorm = 104,
    Bc6hSf16 = 105,
    X32S8 = 106,
}

internal enum RbxMetalVertexFormat : uint
{
    Invalid = 0,
    UChar = 1,
    Char = 2,
    UCharNorm = 3,
    CharNorm = 4,
    UChar2 = 5,
    Char2 = 6,
    UChar2Norm = 7,
    Char2Norm = 8,
    UChar3 = 9,
    Char3 = 10,
    UChar3Norm = 11,
    Char3Norm = 12,
    UChar4 = 13,
    Char4 = 14,
    UChar4Norm = 15,
    Char4Norm = 16,
    UShort = 17,
    Short = 18,
    UShortNorm = 19,
    ShortNorm = 20,
    Half = 21,
    UShort2 = 22,
    Short2 = 23,
    UShort2Norm = 24,
    Short2Norm = 25,
    Half2 = 26,
    UShort3 = 27,
    Short3 = 28,
    UShort3Norm = 29,
    Short3Norm = 30,
    Half3 = 31,
    UShort4 = 32,
    Short4 = 33,
    UShort4Norm = 34,
    Short4Norm = 35,
    Half4 = 36,
    Float = 37,
    Float2 = 38,
    Float3 = 39,
    Float4 = 40,
    UInt = 41,
    Int = 42,
    UInt2 = 43,
    Int2 = 44,
    UInt3 = 45,
    Int3 = 46,
    UInt4 = 47,
    Int4 = 48,
    Int1010102Norm = 49,
    UInt1010102Norm = 50,
    Bgra8Norm = 51,
}

internal enum RbxMetalShaderStage : uint
{
    Vertex = 0,
    Fragment = 1,
    Compute = 2,
}

internal enum RbxMetalBindingKind : uint
{
    Ubo = 0,
    Ssbo = 1,
    Texture = 2,
    Sampler = 3,
    SampledImage = 4,
    Image = 5,
    BufferTexture = 6,
    ArgBuffer = 7,
}

internal enum RbxMetalPrimitive : uint
{
    Point = 0,
    Line = 1,
    LineStrip = 2,
    Triangle = 3,
    TriangleStrip = 4,
}

internal enum RbxMetalTopologyClass : uint
{
    Point = 0,
    Line = 1,
    Triangle = 2,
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
    public uint ShadersCompiled;
    public uint PipelinesCompiled;
    public uint PipelinesShared;
    public uint BinaryArchiveHits;
    public uint BinaryArchiveMisses;
    public uint DrawCalls;
    public uint ComputeDispatches;
    public uint PresentsCount;
}

[StructLayout(LayoutKind.Sequential)]
internal struct RbxMetalSwizzle
{
    public byte R;
    public byte G;
    public byte B;
    public byte A;
}

[StructLayout(LayoutKind.Sequential)]
internal struct RbxMetalTextureViewDesc
{
    public ulong SourceTexture;
    public uint TextureType;
    public uint PixelFormat;
    public uint FirstLevel;
    public uint LevelCount;
    public uint FirstLayer;
    public uint LayerCount;
    public RbxMetalSwizzle Swizzle;
    public uint Reserved0;
}

[StructLayout(LayoutKind.Sequential)]
internal struct RbxMetalSamplerDesc
{
    public uint MinFilter;
    public uint MagFilter;
    public uint MipFilter;
    public uint AddressU;
    public uint AddressV;
    public uint AddressW;
    public uint CompareFunc;
    public uint BorderColor;
    public float MaxAnisotropy;
    public float MinLod;
    public float MaxLod;
    public uint CompareEnable;
}

[StructLayout(LayoutKind.Sequential)]
internal struct RbxMetalShaderBinding
{
    public uint Set;
    public uint Binding;
    public uint Kind;
    public uint MslSlot;
    public uint MslSecondarySlot;
    public uint ArraySize;
}

[StructLayout(LayoutKind.Sequential)]
internal struct RbxMetalShaderCompileDesc
{
    public nint SpirvBytes;
    public nint EntryPoint;
    public nint SpecConstIds;
    public nint SpecConstValues;
    public uint SpirvByteLength;
    public uint Stage;
    public uint SpecConstCount;
    public byte PreciseMath;
    public byte FlipVertY;
    public byte AllowDiscreteSets0To3;
    public byte Reserved0;
}

[StructLayout(LayoutKind.Sequential)]
internal struct RbxMetalVertexAttrib
{
    public uint Location;
    public uint BufferSlot;
    public uint Offset;
    public uint VertexFormat;
}

[StructLayout(LayoutKind.Sequential)]
internal struct RbxMetalVertexBufferLayout
{
    public uint Slot;
    public uint Stride;
    public uint StepFunction;
    public uint StepRate;
}

[StructLayout(LayoutKind.Sequential)]
internal struct RbxMetalBlendAttachment
{
    public byte Enable;
    public byte WriteMask;
    public byte RgbOp;
    public byte AlphaOp;
    public byte SrcRgb;
    public byte DstRgb;
    public byte SrcAlpha;
    public byte DstAlpha;
}

[StructLayout(LayoutKind.Sequential)]
internal unsafe struct RbxMetalRenderPipelineDesc
{
    public ulong VertexShader;
    public ulong FragmentShader;
    public ulong BinaryArchive;
    public fixed byte BlendsBytes[8 * 8];
    public fixed uint ColorFormats[8];
    public fixed byte AttribsBytes[32 * 16];
    public fixed byte VbLayoutsBytes[32 * 16];
    public uint DepthFormat;
    public uint StencilFormat;
    public uint SampleCount;
    public uint ColorCount;
    public uint TopologyClass;
    public uint AttribCount;
    public uint VbLayoutCount;
    public byte AlphaToCoverage;
    public byte AlphaToOne;
    public byte RasterizationEnabled;
    public byte ArchiveOnlyFastLookup;
}

[StructLayout(LayoutKind.Sequential)]
internal struct RbxMetalDepthStencilDesc
{
    public byte DepthTestEnable;
    public byte DepthWriteEnable;
    public byte DepthCompare;
    public byte StencilEnable;
    public byte FrontCompare;
    public byte FrontFailOp;
    public byte FrontDepthFailOp;
    public byte FrontPassOp;
    public byte BackCompare;
    public byte BackFailOp;
    public byte BackDepthFailOp;
    public byte BackPassOp;
    public uint FrontReadMask;
    public uint FrontWriteMask;
    public uint BackReadMask;
    public uint BackWriteMask;
    public uint Reserved0;
}

[StructLayout(LayoutKind.Sequential)]
internal struct RbxMetalViewport
{
    public float X;
    public float Y;
    public float Width;
    public float Height;
    public float ZNear;
    public float ZFar;
}

[StructLayout(LayoutKind.Sequential)]
internal struct RbxMetalScissor
{
    public uint X;
    public uint Y;
    public uint Width;
    public uint Height;
}

[StructLayout(LayoutKind.Sequential)]
internal struct RbxMetalColorAttachment
{
    public ulong Texture;
    public uint MipLevel;
    public uint Slice;
    public float ClearR;
    public float ClearG;
    public float ClearB;
    public float ClearA;
    public byte LoadAction;
    public byte StoreAction;
    public byte Reserved0;
    public byte Reserved1;
    public byte Reserved2;
    public byte Reserved3;
    public byte Reserved4;
    public byte Reserved5;
}

[StructLayout(LayoutKind.Sequential)]
internal unsafe struct RbxMetalRenderPassDesc
{
    public fixed byte ColorsBytes[8 * 40];
    public ulong DepthTexture;
    public ulong StencilTexture;
    public double ClearDepth;
    public uint ColorCount;
    public uint DepthMip;
    public uint DepthSlice;
    public uint StencilMip;
    public uint StencilSlice;
    public uint ClearStencil;
    public uint RenderWidth;
    public uint RenderHeight;
    public byte DepthLoadAction;
    public byte DepthStoreAction;
    public byte StencilLoadAction;
    public byte StencilStoreAction;
    public byte VisibilityBufferEnabled;
    public byte Reserved0; // SingleSliceOnly: 1 = single slice, 0 = allow layered array renderTargetArrayLength
    public byte Reserved1;
    public byte Reserved2;
}

[StructLayout(LayoutKind.Sequential)]
internal struct RbxMetalPresentDesc
{
    public ulong Texture;
    public ulong TargetPresentNs;
    public float SrcX0;
    public float SrcY0;
    public float SrcX1;
    public float SrcY1;
    public float DstX0;
    public float DstY0;
    public float DstX1;
    public float DstY1;
    public byte LinearFilter;
    public byte FlipX;
    public byte FlipY;
    public byte PassthroughColorspace;
    public uint Reserved0; // TargetAspectBits: IEEE-754 float target aspect as uint (0 = stretch)
}

[StructLayout(LayoutKind.Sequential)]
internal struct RbxMetalStageArgItem
{
    public ulong Handle;
    public ulong Offset;
    public uint Set;
    public uint ArgId;
    public uint Kind;
    public uint Reserved;
}

[StructLayout(LayoutKind.Sequential)]
internal struct RbxMetalVbBind
{
    public ulong Buffer;
    public ulong Offset;
    public uint Slot;
    public uint Reserved;
}

internal static class RbxMetalDrawFlags
{
    internal const uint SetPso       = 1u << 0;
    internal const uint SetVbs       = 1u << 1;
    internal const uint SetDs        = 1u << 2;
    internal const uint SetRaster    = 1u << 3;
    internal const uint SetBlendCol  = 1u << 4;
    internal const uint SetViewports = 1u << 5;
    internal const uint SetScissors  = 1u << 6;
    internal const uint BindVs       = 1u << 7;
    internal const uint BindFs       = 1u << 8;
    internal const uint Indexed      = 1u << 9;
    internal const uint DoDraw       = 1u << 10;
}

[StructLayout(LayoutKind.Sequential)]
internal unsafe struct RbxMetalDrawSubmit
{
    public ulong Pipeline;
    public RbxMetalVbBind* VbBinds;
    public RbxMetalViewport* Viewports;
    public RbxMetalScissor* Scissors;
    public ulong VsShader;
    public RbxMetalStageArgItem* VsItems;
    public uint* VsBufferSizes;
    public ulong FsShader;
    public RbxMetalStageArgItem* FsItems;
    public uint* FsBufferSizes;
    public ulong IndexBuffer;
    public ulong IndexOffset;
    public RbxMetalDepthStencilDesc DepthStencil;
    public uint Flags;
    public uint VbCount;
    public uint FrontStencilRef;
    public uint BackStencilRef;
    public uint CullMode;
    public uint FrontFace;
    public uint DepthClipMode;
    public uint FillMode;
    public float BiasSlope;
    public float BiasUnits;
    public float BiasClamp;
    public float BlendR;
    public float BlendG;
    public float BlendB;
    public float BlendA;
    public uint ViewportCount;
    public uint ScissorCount;
    public uint VsDirtyMask;
    public uint VsItemCount;
    public uint VsBufferSizeCount;
    public uint FsDirtyMask;
    public uint FsItemCount;
    public uint FsBufferSizeCount;
    public uint PrimitiveType;
    public uint IndexType;
    public uint VertexOrIndexStart;
    public uint Count;
    public uint InstanceCount;
    public int BaseVertex;
    public uint BaseInstance;
}

internal static class RbxMetalFeatureFlags
{
    internal const uint Metal4 = 1u << 0;
    internal const uint Metal4Compiler = 1u << 1;
    internal const uint Metal4Queue = 1u << 2;
    internal const uint MetalFxSpatial = 1u << 3;
    internal const uint ProMotion120Hz = 1u << 4;
}

internal static unsafe class MetalRhiNative
{
    private const string LibraryName = "RewindBoxMetalRhi";
    internal const uint ExpectedAbiVersion = 2u;
    internal const byte ShaderFlagEnablePointSize = 1;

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

    [DllImport(LibraryName, EntryPoint = "rbx_metal_buffer_write_ex", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int BufferWriteEx(ulong device, ulong buffer, ulong offset, nint src, ulong size, out byte outEndedRenderPass);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_buffer_read", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int BufferRead(ulong device, ulong buffer, ulong offset, nint dst, ulong size);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_buffer_ensure_idle", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int BufferEnsureIdle(ulong device, ulong buffer, out byte outWaited);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_buffer_copy", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int BufferCopy(ulong device, ulong src, ulong srcOffset, ulong dst, ulong dstOffset, ulong size);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_buffer_copy_ex", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int BufferCopyEx(ulong device, ulong src, ulong srcOffset, ulong dst, ulong dstOffset, ulong size, out byte outEndedRenderPass);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_buffer_fill", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int BufferFill(ulong device, ulong buffer, ulong offset, ulong size, uint value);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_buffer_convert_indices", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int BufferConvertIndices(
        ulong device,
        ulong src,
        ulong srcOffset,
        ulong dst,
        ulong dstOffset,
        uint indexCount,
        uint conversionMode);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_texture_create", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int TextureCreate(ulong device, ref RbxMetalTextureDesc desc, out ulong outTexture, out uint outEffectiveStorage);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_texture_create_view", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int TextureCreateView(ulong device, ref RbxMetalTextureViewDesc desc, out ulong outTexture);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_texture_create_from_buffer", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int TextureCreateFromBuffer(
        ulong device,
        ulong buffer,
        ulong offset,
        uint width,
        uint height,
        uint bytesPerRow,
        uint pixelFormat,
        out ulong outTexture);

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

    [DllImport(LibraryName, EntryPoint = "rbx_metal_texture_upload_region", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int TextureUploadRegion(
        ulong device,
        ulong texture,
        uint mipLevel,
        uint slice,
        uint x,
        uint y,
        uint z,
        uint width,
        uint height,
        uint depth,
        uint bytesPerRow,
        uint bytesPerImage,
        nint pixels,
        ulong pixelBytes);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_texture_readback_2d", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int TextureReadback2D(
        ulong device,
        ulong texture,
        uint mipLevel,
        uint slice,
        uint width,
        uint height,
        uint bytesPerRow,
        nint dstPixels,
        ulong dstBytes);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_texture_copy", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int TextureCopy(
        ulong device,
        ulong src,
        uint srcSlice,
        uint srcLevel,
        uint srcX,
        uint srcY,
        uint srcZ,
        ulong dst,
        uint dstSlice,
        uint dstLevel,
        uint dstX,
        uint dstY,
        uint dstZ,
        uint width,
        uint height,
        uint depth);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_texture_blit_scaled", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int TextureBlitScaled(
        ulong device,
        ulong src,
        uint srcSlice,
        uint srcLevel,
        float srcX0,
        float srcY0,
        float srcX1,
        float srcY1,
        ulong dst,
        uint dstSlice,
        uint dstLevel,
        float dstX0,
        float dstY0,
        float dstX1,
        float dstY1,
        byte linearFilter);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_texture_copy_to_buffer", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int TextureCopyToBuffer(
        ulong device,
        ulong src,
        uint slice,
        uint level,
        uint width,
        uint height,
        uint bytesPerRow,
        ulong dst,
        ulong dstOffset);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_memory_trim", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int MemoryTrim(ulong device, int deviceAvailablePercent, out ulong outReclaimedBytes);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_get_memory_stats", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int GetMemoryStats(ulong device, out RbxMetalMemoryStats outStats);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_format_memory_summary", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int FormatMemorySummary(ulong device, byte* output, int capacity);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_archive_open", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int ArchiveOpen(ulong device, byte* utf8Path, out ulong outArchive);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_archive_serialize", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int ArchiveSerialize(ulong device, ulong archive, byte* utf8Path);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_archive_destroy", CallingConvention = CallingConvention.Cdecl)]
    internal static extern void ArchiveDestroy(ulong device, ulong archive);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_shader_create_spirv", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int ShaderCreateSpirv(
        ulong device,
        ref RbxMetalShaderCompileDesc desc,
        out ulong outShader,
        byte* outErrorBuf,
        int errCap);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_shader_get_bindings", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int ShaderGetBindings(
        ulong device,
        ulong shader,
        RbxMetalShaderBinding* outBindings,
        uint maxBindings,
        out uint outCount,
        out uint outFirstVbSlot,
        out byte outNeedsBufferSizes);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_shader_destroy", CallingConvention = CallingConvention.Cdecl)]
    internal static extern void ShaderDestroy(ulong device, ulong shader);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_render_pipeline_create", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int RenderPipelineCreate(
        ulong device,
        ref RbxMetalRenderPipelineDesc desc,
        out ulong outPipeline,
        byte* outErrorBuf,
        int errCap);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_compute_pipeline_create", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int ComputePipelineCreate(
        ulong device,
        ulong computeShader,
        ulong archive,
        out ulong outPipeline,
        byte* outErrorBuf,
        int errCap);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_pipeline_destroy", CallingConvention = CallingConvention.Cdecl)]
    internal static extern void PipelineDestroy(ulong device, ulong pipeline);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cancel_pending_compiles", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CancelPendingCompiles(ulong device, out uint outEpoch);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_sampler_create", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int SamplerCreate(ulong device, ref RbxMetalSamplerDesc desc, out ulong outSampler);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_sampler_destroy", CallingConvention = CallingConvention.Cdecl)]
    internal static extern void SamplerDestroy(ulong device, ulong sampler);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_resource_array_create", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int ResourceArrayCreate(ulong device, uint count, byte isImage, byte isBuffer, out ulong outArray);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_resource_array_set_textures", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int ResourceArraySetTextures(ulong device, ulong array, uint startIndex, uint count, ulong* textures);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_resource_array_set_samplers", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int ResourceArraySetSamplers(ulong device, ulong array, uint startIndex, uint count, ulong* samplers);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_resource_array_destroy", CallingConvention = CallingConvention.Cdecl)]
    internal static extern void ResourceArrayDestroy(ulong device, ulong array);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_begin_render_pass", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdBeginRenderPass(ulong device, ref RbxMetalRenderPassDesc passDesc);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_end_render_pass", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdEndRenderPass(ulong device);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_clear_color_rect", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdClearColorRect(
        ulong device,
        ulong texture,
        uint slice,
        uint x,
        uint y,
        uint width,
        uint height,
        uint writeMask,
        float r,
        float g,
        float b,
        float a);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_clear_depth_stencil_rect", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdClearDepthStencilRect(
        ulong device,
        ulong texture,
        uint slice,
        uint x,
        uint y,
        uint width,
        uint height,
        byte clearDepth,
        float depth,
        byte clearStencil,
        uint stencilMask,
        uint stencilValue);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_set_render_pipeline", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdSetRenderPipeline(ulong device, ulong pipeline);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_set_compute_pipeline", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdSetComputePipeline(ulong device, ulong pipeline);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_set_depth_stencil_state", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdSetDepthStencilState(ulong device, ref RbxMetalDepthStencilDesc desc, uint frontRef, uint backRef);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_set_rasterizer_state", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdSetRasterizerState(
        ulong device,
        uint cullMode,
        uint frontFace,
        uint depthClipMode,
        uint fillMode,
        float biasSlope,
        float biasUnits,
        float biasClamp);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_set_blend_color", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdSetBlendColor(ulong device, float r, float g, float b, float a);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_set_viewports", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdSetViewports(ulong device, RbxMetalViewport* viewports, uint count);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_set_scissors", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdSetScissors(ulong device, RbxMetalScissor* scissors, uint count);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_bind_buffer", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdBindBuffer(ulong device, uint stage, uint slot, ulong buffer, ulong offset, ulong size);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_bind_texture", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdBindTexture(ulong device, uint stage, uint slot, ulong texture);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_bind_sampler", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdBindSampler(ulong device, uint stage, uint slot, ulong sampler);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_bind_resource_array", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdBindResourceArray(ulong device, uint stage, uint bufferSlot, ulong array);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_bind_vertex_buffer", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdBindVertexBuffer(ulong device, uint slot, ulong buffer, ulong offset);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_push_buffer_sizes", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdPushBufferSizes(ulong device, uint stage, uint* sizes, uint count);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_begin_stage_args", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdBeginStageArgs(ulong device, uint stage, ulong shader);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_set_stage_arg_buffer", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdSetStageArgBuffer(ulong device, uint stage, uint set, uint argId, ulong buffer, ulong offset);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_set_stage_arg_texture", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdSetStageArgTexture(ulong device, uint stage, uint set, uint argId, ulong texture);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_set_stage_arg_sampler", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdSetStageArgSampler(ulong device, uint stage, uint set, uint argId, ulong sampler);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_commit_stage_args", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdCommitStageArgs(ulong device, uint stage);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_is_render_pass_active", CallingConvention = CallingConvention.Cdecl)]
    internal static extern uint CmdIsRenderPassActive(ulong device);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_draw", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdDraw(ulong device, uint primitiveType, uint vertexStart, uint vertexCount, uint instanceCount, uint baseInstance);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_draw_indexed", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdDrawIndexed(
        ulong device,
        uint primitiveType,
        uint indexType,
        ulong indexBuffer,
        ulong indexOffset,
        uint indexCount,
        uint instanceCount,
        int baseVertex,
        uint baseInstance);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_draw_indirect", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdDrawIndirect(ulong device, uint primitiveType, ulong indirectBuffer, ulong indirectOffset);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_draw_indexed_indirect", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdDrawIndexedIndirect(
        ulong device,
        uint primitiveType,
        uint indexType,
        ulong indexBuffer,
        ulong indexOffset,
        ulong indirectBuffer,
        ulong indirectOffset);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_dispatch_compute", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdDispatchCompute(ulong device, uint groupsX, uint groupsY, uint groupsZ, uint tgX, uint tgY, uint tgZ);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_memory_barrier", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdMemoryBarrier(ulong device, uint scopeFlags);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_flush", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdFlush(ulong device, byte waitCompleted);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_sync_signal", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int SyncSignal(ulong device, ulong syncId, byte flushNow);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_sync_wait", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int SyncWait(ulong device, ulong syncId);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_sync_current", CallingConvention = CallingConvention.Cdecl)]
    internal static extern ulong SyncCurrent(ulong device);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_present", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int Present(ulong device, ref RbxMetalPresentDesc desc, out ulong outLastPresentedNs);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_query_create", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int QueryCreate(ulong device, out ulong outQuery);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_query_begin", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int QueryBegin(ulong device, ulong query);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_query_end", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int QueryEnd(ulong device, ulong query);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_query_read", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int QueryRead(ulong device, ulong query, byte waitReady, out ulong outValue, out byte outReady);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_query_destroy", CallingConvention = CallingConvention.Cdecl)]
    internal static extern void QueryDestroy(ulong device, ulong query);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_device_get_feature_flags", CallingConvention = CallingConvention.Cdecl)]
    internal static extern uint DeviceGetFeatureFlags(ulong device);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_present_set_config", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int PresentSetConfig(ulong device, uint upscalerMode, float metalFxUpscaleFactor);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_present_get_display_hz", CallingConvention = CallingConvention.Cdecl)]
    internal static extern uint PresentGetDisplayHz(ulong device);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_bind_stage_batch", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdBindStageBatch(
        ulong device,
        uint stage,
        ulong shader,
        uint dirtySetMask,
        RbxMetalStageArgItem* items,
        uint itemCount,
        uint* bufferSizes,
        uint bufferSizeCount,
        out uint outRenderPassActive);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_bind_vertex_buffers_batch", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdBindVertexBuffersBatch(ulong device, RbxMetalVbBind* binds, uint count);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_cmd_submit_graphics_draw", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int CmdSubmitGraphicsDraw(ulong device, ref RbxMetalDrawSubmit submit, out uint outStageFlags);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_stage_cache_probe", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int StageCacheProbe(
        ulong device,
        ref RbxMetalShaderCompileDesc desc,
        out uint outFirstVbSlot);

    [DllImport(LibraryName, EntryPoint = "rbx_metal_archive_probe_render", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int ArchiveProbeRender(
        ulong device,
        ulong archive,
        ref RbxMetalShaderCompileDesc vsDesc,
        RbxMetalShaderCompileDesc* fsDesc,
        ref RbxMetalRenderPipelineDesc psoDesc,
        out byte outInArchive);
}
