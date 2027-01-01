// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

using System;
using Ryujinx.Graphics.GAL;

namespace Ryujinx.Library.Metal;

internal static class MetalFormatTable
{
    public static RbxMetalPixelFormat ToPixelFormat(Format format) => format switch
    {
        Format.R8Unorm => RbxMetalPixelFormat.R8Unorm,
        Format.R8Snorm => RbxMetalPixelFormat.R8Snorm,
        Format.R8Uint => RbxMetalPixelFormat.R8Uint,
        Format.R8Sint => RbxMetalPixelFormat.R8Sint,
        Format.R16Float => RbxMetalPixelFormat.R16Float,
        Format.R16Unorm => RbxMetalPixelFormat.R16Unorm,
        Format.R16Snorm => RbxMetalPixelFormat.R16Snorm,
        Format.R16Uint => RbxMetalPixelFormat.R16Uint,
        Format.R16Sint => RbxMetalPixelFormat.R16Sint,
        Format.R32Float => RbxMetalPixelFormat.R32Float,
        Format.R32Uint => RbxMetalPixelFormat.R32Uint,
        Format.R32Sint => RbxMetalPixelFormat.R32Sint,
        Format.R8G8Unorm => RbxMetalPixelFormat.Rg8Unorm,
        Format.R8G8Snorm => RbxMetalPixelFormat.Rg8Snorm,
        Format.R8G8Uint => RbxMetalPixelFormat.Rg8Uint,
        Format.R8G8Sint => RbxMetalPixelFormat.Rg8Sint,
        Format.R16G16Float => RbxMetalPixelFormat.Rg16Float,
        Format.R16G16Unorm => RbxMetalPixelFormat.Rg16Unorm,
        Format.R16G16Snorm => RbxMetalPixelFormat.Rg16Snorm,
        Format.R16G16Uint => RbxMetalPixelFormat.Rg16Uint,
        Format.R16G16Sint => RbxMetalPixelFormat.Rg16Sint,
        Format.R32G32Float => RbxMetalPixelFormat.Rg32Float,
        Format.R32G32Uint => RbxMetalPixelFormat.Rg32Uint,
        Format.R32G32Sint => RbxMetalPixelFormat.Rg32Sint,
        Format.R8G8B8A8Unorm => RbxMetalPixelFormat.Rgba8Unorm,
        Format.R8G8B8A8Snorm => RbxMetalPixelFormat.Rgba8Snorm,
        Format.R8G8B8A8Uint => RbxMetalPixelFormat.Rgba8Uint,
        Format.R8G8B8A8Sint => RbxMetalPixelFormat.Rgba8Sint,
        Format.R8G8B8A8Srgb => RbxMetalPixelFormat.Rgba8Srgb,
        Format.A8B8G8R8Uint => RbxMetalPixelFormat.Rgba8Uint,
        Format.R16G16B16A16Float => RbxMetalPixelFormat.Rgba16Float,
        Format.R16G16B16A16Unorm => RbxMetalPixelFormat.Rgba16Unorm,
        Format.R16G16B16A16Snorm => RbxMetalPixelFormat.Rgba16Snorm,
        Format.R16G16B16A16Uint => RbxMetalPixelFormat.Rgba16Uint,
        Format.R16G16B16A16Sint => RbxMetalPixelFormat.Rgba16Sint,
        Format.R32G32B32A32Float => RbxMetalPixelFormat.Rgba32Float,
        Format.R32G32B32A32Uint => RbxMetalPixelFormat.Rgba32Uint,
        Format.R32G32B32A32Sint => RbxMetalPixelFormat.Rgba32Sint,
        Format.B8G8R8A8Unorm => RbxMetalPixelFormat.Bgra8Unorm,
        Format.B8G8R8A8Srgb => RbxMetalPixelFormat.Bgra8Srgb,
        Format.R10G10B10A2Unorm => RbxMetalPixelFormat.Rgb10A2Unorm,
        Format.R10G10B10A2Uint => RbxMetalPixelFormat.Rgb10A2Uint,
        Format.B10G10R10A2Unorm => RbxMetalPixelFormat.Bgr10A2Unorm,
        Format.R11G11B10Float => RbxMetalPixelFormat.R11G11B10Float,
        Format.R9G9B9E5Float => RbxMetalPixelFormat.Rgb9E5Float,
        Format.R5G6B5Unorm or Format.B5G6R5Unorm => RbxMetalPixelFormat.B5G6R5Unorm,
        Format.R5G5B5X1Unorm or Format.R5G5B5A1Unorm or Format.B5G5R5A1Unorm => RbxMetalPixelFormat.Bgr5A1Unorm,
        Format.A1B5G5R5Unorm => RbxMetalPixelFormat.A1Bgr5Unorm,
        Format.R4G4B4A4Unorm => RbxMetalPixelFormat.Abgr4Unorm,
        Format.S8Uint => RbxMetalPixelFormat.S8Uint,
        Format.D16Unorm => RbxMetalPixelFormat.D16Unorm,
        Format.S8UintD24Unorm or Format.D24UnormS8Uint or Format.X8UintD24Unorm => RbxMetalPixelFormat.D24UnormS8,
        Format.D32Float => RbxMetalPixelFormat.D32Float,
        Format.D32FloatS8Uint => RbxMetalPixelFormat.D32FloatS8,
        Format.Astc4x4Unorm => RbxMetalPixelFormat.Astc4x4Ldr,
        Format.Astc4x4Srgb => RbxMetalPixelFormat.Astc4x4Srgb,
        Format.Astc5x4Unorm => RbxMetalPixelFormat.Astc5x4Ldr,
        Format.Astc5x4Srgb => RbxMetalPixelFormat.Astc5x4Srgb,
        Format.Astc5x5Unorm => RbxMetalPixelFormat.Astc5x5Ldr,
        Format.Astc5x5Srgb => RbxMetalPixelFormat.Astc5x5Srgb,
        Format.Astc6x5Unorm => RbxMetalPixelFormat.Astc6x5Ldr,
        Format.Astc6x5Srgb => RbxMetalPixelFormat.Astc6x5Srgb,
        Format.Astc6x6Unorm => RbxMetalPixelFormat.Astc6x6Ldr,
        Format.Astc6x6Srgb => RbxMetalPixelFormat.Astc6x6Srgb,
        Format.Astc8x5Unorm => RbxMetalPixelFormat.Astc8x5Ldr,
        Format.Astc8x5Srgb => RbxMetalPixelFormat.Astc8x5Srgb,
        Format.Astc8x6Unorm => RbxMetalPixelFormat.Astc8x6Ldr,
        Format.Astc8x6Srgb => RbxMetalPixelFormat.Astc8x6Srgb,
        Format.Astc8x8Unorm => RbxMetalPixelFormat.Astc8x8Ldr,
        Format.Astc8x8Srgb => RbxMetalPixelFormat.Astc8x8Srgb,
        Format.Astc10x5Unorm => RbxMetalPixelFormat.Astc10x5Ldr,
        Format.Astc10x5Srgb => RbxMetalPixelFormat.Astc10x5Srgb,
        Format.Astc10x6Unorm => RbxMetalPixelFormat.Astc10x6Ldr,
        Format.Astc10x6Srgb => RbxMetalPixelFormat.Astc10x6Srgb,
        Format.Astc10x8Unorm => RbxMetalPixelFormat.Astc10x8Ldr,
        Format.Astc10x8Srgb => RbxMetalPixelFormat.Astc10x8Srgb,
        Format.Astc10x10Unorm => RbxMetalPixelFormat.Astc10x10Ldr,
        Format.Astc10x10Srgb => RbxMetalPixelFormat.Astc10x10Srgb,
        Format.Astc12x10Unorm => RbxMetalPixelFormat.Astc12x10Ldr,
        Format.Astc12x10Srgb => RbxMetalPixelFormat.Astc12x10Srgb,
        Format.Astc12x12Unorm => RbxMetalPixelFormat.Astc12x12Ldr,
        Format.Astc12x12Srgb => RbxMetalPixelFormat.Astc12x12Srgb,
        Format.Etc2RgbUnorm => RbxMetalPixelFormat.Etc2Rgb8,
        Format.Etc2RgbSrgb => RbxMetalPixelFormat.Etc2Rgb8Srgb,
        Format.Etc2RgbPtaUnorm => RbxMetalPixelFormat.Etc2Rgb8A1,
        Format.Etc2RgbPtaSrgb => RbxMetalPixelFormat.Etc2Rgb8A1Srgb,
        Format.Etc2RgbaUnorm => RbxMetalPixelFormat.EacRgba8,
        Format.Etc2RgbaSrgb => RbxMetalPixelFormat.EacRgba8Srgb,
        Format.EacR11Unorm => RbxMetalPixelFormat.EacR11Unorm,
        Format.EacR11Snorm => RbxMetalPixelFormat.EacR11Snorm,
        Format.EacR11G11Unorm => RbxMetalPixelFormat.EacRg11Unorm,
        Format.EacR11G11Snorm => RbxMetalPixelFormat.EacRg11Snorm,
        Format.Bc1RgbaUnorm => RbxMetalPixelFormat.Bc1RgbaUnorm,
        Format.Bc1RgbaSrgb => RbxMetalPixelFormat.Bc1RgbaSrgb,
        Format.Bc2Unorm => RbxMetalPixelFormat.Bc2Unorm,
        Format.Bc2Srgb => RbxMetalPixelFormat.Bc2Srgb,
        Format.Bc3Unorm => RbxMetalPixelFormat.Bc3Unorm,
        Format.Bc3Srgb => RbxMetalPixelFormat.Bc3Srgb,
        Format.Bc4Unorm => RbxMetalPixelFormat.Bc4Unorm,
        Format.Bc4Snorm => RbxMetalPixelFormat.Bc4Snorm,
        Format.Bc5Unorm => RbxMetalPixelFormat.Bc5Unorm,
        Format.Bc5Snorm => RbxMetalPixelFormat.Bc5Snorm,
        Format.Bc6HUfloat => RbxMetalPixelFormat.Bc6hUf16,
        Format.Bc6HSfloat => RbxMetalPixelFormat.Bc6hSf16,
        Format.Bc7Unorm => RbxMetalPixelFormat.Bc7Unorm,
        Format.Bc7Srgb => RbxMetalPixelFormat.Bc7Srgb,
        _ => RbxMetalPixelFormat.Rgba8Unorm,
    };

    public static RbxMetalVertexFormat ToVertexFormat(Format format) => format switch
    {
        Format.R8Uint => RbxMetalVertexFormat.UChar,
        Format.R8Sint => RbxMetalVertexFormat.Char,
        Format.R8Unorm => RbxMetalVertexFormat.UCharNorm,
        Format.R8Snorm => RbxMetalVertexFormat.CharNorm,
        Format.R8G8Uint => RbxMetalVertexFormat.UChar2,
        Format.R8G8Sint => RbxMetalVertexFormat.Char2,
        Format.R8G8Unorm => RbxMetalVertexFormat.UChar2Norm,
        Format.R8G8Snorm => RbxMetalVertexFormat.Char2Norm,
        Format.R8G8B8Uint => RbxMetalVertexFormat.UChar3,
        Format.R8G8B8Sint => RbxMetalVertexFormat.Char3,
        Format.R8G8B8Unorm => RbxMetalVertexFormat.UChar3Norm,
        Format.R8G8B8Snorm => RbxMetalVertexFormat.Char3Norm,
        Format.R8G8B8A8Uint => RbxMetalVertexFormat.UChar4,
        Format.R8G8B8A8Sint => RbxMetalVertexFormat.Char4,
        Format.R8G8B8A8Unorm or Format.R8G8B8A8Srgb => RbxMetalVertexFormat.UChar4Norm,
        Format.R8G8B8A8Snorm => RbxMetalVertexFormat.Char4Norm,
        Format.R16Uint => RbxMetalVertexFormat.UShort,
        Format.R16Sint => RbxMetalVertexFormat.Short,
        Format.R16Unorm => RbxMetalVertexFormat.UShortNorm,
        Format.R16Snorm => RbxMetalVertexFormat.ShortNorm,
        Format.R16Float => RbxMetalVertexFormat.Half,
        Format.R16G16Uint => RbxMetalVertexFormat.UShort2,
        Format.R16G16Sint => RbxMetalVertexFormat.Short2,
        Format.R16G16Unorm => RbxMetalVertexFormat.UShort2Norm,
        Format.R16G16Snorm => RbxMetalVertexFormat.Short2Norm,
        Format.R16G16Float => RbxMetalVertexFormat.Half2,
        Format.R16G16B16Uint => RbxMetalVertexFormat.UShort3,
        Format.R16G16B16Sint => RbxMetalVertexFormat.Short3,
        Format.R16G16B16Unorm => RbxMetalVertexFormat.UShort3Norm,
        Format.R16G16B16Snorm => RbxMetalVertexFormat.Short3Norm,
        Format.R16G16B16Float => RbxMetalVertexFormat.Half3,
        Format.R16G16B16A16Uint => RbxMetalVertexFormat.UShort4,
        Format.R16G16B16A16Sint => RbxMetalVertexFormat.Short4,
        Format.R16G16B16A16Unorm => RbxMetalVertexFormat.UShort4Norm,
        Format.R16G16B16A16Snorm => RbxMetalVertexFormat.Short4Norm,
        Format.R16G16B16A16Float => RbxMetalVertexFormat.Half4,
        Format.R32Float => RbxMetalVertexFormat.Float,
        Format.R32G32Float => RbxMetalVertexFormat.Float2,
        Format.R32G32B32Float => RbxMetalVertexFormat.Float3,
        Format.R32G32B32A32Float => RbxMetalVertexFormat.Float4,
        Format.R32Uint => RbxMetalVertexFormat.UInt,
        Format.R32Sint => RbxMetalVertexFormat.Int,
        Format.R32G32Uint => RbxMetalVertexFormat.UInt2,
        Format.R32G32Sint => RbxMetalVertexFormat.Int2,
        Format.R32G32B32Uint => RbxMetalVertexFormat.UInt3,
        Format.R32G32B32Sint => RbxMetalVertexFormat.Int3,
        Format.R32G32B32A32Uint => RbxMetalVertexFormat.UInt4,
        Format.R32G32B32A32Sint => RbxMetalVertexFormat.Int4,
        Format.R10G10B10A2Unorm or Format.B10G10R10A2Unorm => RbxMetalVertexFormat.UInt1010102Norm,
        Format.R10G10B10A2Snorm => RbxMetalVertexFormat.Int1010102Norm,
        Format.R10G10B10A2Uint => RbxMetalVertexFormat.UInt,
        Format.B8G8R8A8Unorm or Format.B8G8R8A8Srgb => RbxMetalVertexFormat.Bgra8Norm,
        _ => RbxMetalVertexFormat.Float4,
    };

    public static RbxMetalTextureType ToTextureType(Target target) => target switch
    {
        Target.Texture1D => RbxMetalTextureType.Tex1D,
        Target.Texture1DArray => RbxMetalTextureType.Tex1DArray,
        Target.Texture2D => RbxMetalTextureType.Tex2D,
        Target.Texture2DArray => RbxMetalTextureType.Tex2DArray,
        Target.Texture3D => RbxMetalTextureType.Tex3D,
        Target.Cubemap => RbxMetalTextureType.TexCube,
        Target.CubemapArray => RbxMetalTextureType.TexCubeArray,
        Target.Texture2DMultisample => RbxMetalTextureType.Tex2DMs,
        Target.Texture2DMultisampleArray => RbxMetalTextureType.Tex2DMsArray,
        Target.TextureBuffer => RbxMetalTextureType.TexBuffer,
        _ => RbxMetalTextureType.Tex2D,
    };

    public static byte ToSwizzle(SwizzleComponent swizzle) => swizzle switch
    {
        SwizzleComponent.Zero => 0,
        SwizzleComponent.One => 1,
        SwizzleComponent.Red => 2,
        SwizzleComponent.Green => 3,
        SwizzleComponent.Blue => 4,
        SwizzleComponent.Alpha => 5,
        _ => 2,
    };

    /// <summary>
    /// Compensates channel bit-order differences between Switch/NVN 16-bit packed formats
    /// and the closest Metal packed pixel format (matching Ryujinx Vulkan TextureView swizzle rules).
    /// </summary>
    public static void ApplyPackedFormatSwizzle(
        Format format,
        ref SwizzleComponent r,
        ref SwizzleComponent g,
        ref SwizzleComponent b,
        ref SwizzleComponent a)
    {
        static SwizzleComponent SwapRB(SwizzleComponent c) => c switch
        {
            SwizzleComponent.Red => SwizzleComponent.Blue,
            SwizzleComponent.Blue => SwizzleComponent.Red,
            _ => c,
        };

        static SwizzleComponent ReverseRgba(SwizzleComponent c) => c switch
        {
            SwizzleComponent.Red => SwizzleComponent.Alpha,
            SwizzleComponent.Green => SwizzleComponent.Blue,
            SwizzleComponent.Blue => SwizzleComponent.Green,
            SwizzleComponent.Alpha => SwizzleComponent.Red,
            _ => c,
        };

        if (format is Format.R5G5B5A1Unorm or Format.R5G5B5X1Unorm or Format.R5G6B5Unorm)
        {
            r = SwapRB(r);
            g = SwapRB(g);
            b = SwapRB(b);
            a = SwapRB(a);
        }
        else if (format is Format.R4G4B4A4Unorm or Format.A1B5G5R5Unorm)
        {
            r = ReverseRgba(r);
            g = ReverseRgba(g);
            b = ReverseRgba(b);
            a = ReverseRgba(a);
        }
    }

    public static bool IsDepthOrStencil(RbxMetalPixelFormat format) =>
        (format >= RbxMetalPixelFormat.D16Unorm && format <= RbxMetalPixelFormat.D32FloatS8) ||
        format == RbxMetalPixelFormat.S8Uint ||
        format == RbxMetalPixelFormat.X32S8;

    /// <summary>
    /// Returns the bitmask of color channels physically present in a Metal pixel format
    /// (R=0x1, RG=0x3, RGB=0x7, RGBA/BGRA=0xF) so alpha-less formats like R11G11B10Float
    /// and R*/RG* recognize full-channel clears and opaque overwrites without false partial-mask fallbacks.
    /// </summary>
    public static uint GetValidColorChannelMask(RbxMetalPixelFormat format) => format switch
    {
        RbxMetalPixelFormat.R8Unorm or RbxMetalPixelFormat.R8Snorm or RbxMetalPixelFormat.R8Uint
            or RbxMetalPixelFormat.R8Sint or RbxMetalPixelFormat.R16Float or RbxMetalPixelFormat.R16Unorm
            or RbxMetalPixelFormat.R16Snorm or RbxMetalPixelFormat.R16Uint or RbxMetalPixelFormat.R16Sint
            or RbxMetalPixelFormat.R32Float or RbxMetalPixelFormat.R32Uint or RbxMetalPixelFormat.R32Sint => 0x1u,
        RbxMetalPixelFormat.Rg8Unorm or RbxMetalPixelFormat.Rg8Snorm or RbxMetalPixelFormat.Rg8Uint
            or RbxMetalPixelFormat.Rg8Sint or RbxMetalPixelFormat.Rg16Float or RbxMetalPixelFormat.Rg16Unorm
            or RbxMetalPixelFormat.Rg16Snorm or RbxMetalPixelFormat.Rg16Uint or RbxMetalPixelFormat.Rg16Sint
            or RbxMetalPixelFormat.Rg32Float or RbxMetalPixelFormat.Rg32Uint or RbxMetalPixelFormat.Rg32Sint => 0x3u,
        RbxMetalPixelFormat.R11G11B10Float or RbxMetalPixelFormat.Rgb9E5Float
            or RbxMetalPixelFormat.B5G6R5Unorm => 0x7u,
        _ => 0xFu,
    };

    public static bool IsBcFormat(RbxMetalPixelFormat format) =>
        (format >= RbxMetalPixelFormat.Bc1RgbaUnorm && format <= RbxMetalPixelFormat.Bc7Srgb) ||
        (format >= RbxMetalPixelFormat.Bc4Snorm && format <= RbxMetalPixelFormat.Bc6hSf16);

    public static bool IsCompressed(RbxMetalPixelFormat format) =>
        IsCompressedAstc(format) ||
        IsBcFormat(format) ||
        (format >= RbxMetalPixelFormat.Etc2Rgb8 && format <= RbxMetalPixelFormat.EacRg11Snorm);

    public static bool IsSrgb(RbxMetalPixelFormat format) => format switch
    {
        RbxMetalPixelFormat.Rgba8Srgb or RbxMetalPixelFormat.Bgra8Srgb or RbxMetalPixelFormat.Etc2Rgb8Srgb
            or RbxMetalPixelFormat.Etc2Rgb8A1Srgb or RbxMetalPixelFormat.EacRgba8Srgb
            or RbxMetalPixelFormat.Bc1RgbaSrgb or RbxMetalPixelFormat.Bc2Srgb
            or RbxMetalPixelFormat.Bc3Srgb or RbxMetalPixelFormat.Bc7Srgb => true,
        _ => IsCompressedAstc(format) && (((uint)format - (uint)RbxMetalPixelFormat.Astc4x4Ldr) % 2u == 1u),
    };

    public static bool IsPacked16(RbxMetalPixelFormat format) => format is
        RbxMetalPixelFormat.B5G6R5Unorm or RbxMetalPixelFormat.Bgr5A1Unorm
        or RbxMetalPixelFormat.A1Bgr5Unorm or RbxMetalPixelFormat.Abgr4Unorm;

    public static bool IsCompressedAstc(RbxMetalPixelFormat format) =>
        format >= RbxMetalPixelFormat.Astc4x4Ldr && format <= RbxMetalPixelFormat.Astc12x12Srgb;

    public static bool IsMemorylessEligible(RbxMetalTextureUsage usage, RbxMetalStorage storageHint)
    {
        if (storageHint == RbxMetalStorage.Memoryless)
        {
            return true;
        }
        bool transientRt = (usage & RbxMetalTextureUsage.TransientRt) != 0;
        bool shaderVisible = (usage & (RbxMetalTextureUsage.ShaderRead | RbxMetalTextureUsage.ShaderWrite)) != 0;
        return transientRt && !shaderVisible;
    }

    public static uint GetBitsPerPixelApprox(RbxMetalPixelFormat format) => format switch
    {
        RbxMetalPixelFormat.R8Unorm or RbxMetalPixelFormat.R8Snorm or RbxMetalPixelFormat.R8Uint
            or RbxMetalPixelFormat.R8Sint or RbxMetalPixelFormat.S8Uint => 8u,
        RbxMetalPixelFormat.Rg8Unorm or RbxMetalPixelFormat.Rg8Snorm or RbxMetalPixelFormat.Rg8Uint
            or RbxMetalPixelFormat.Rg8Sint or RbxMetalPixelFormat.R16Float or RbxMetalPixelFormat.R16Unorm
            or RbxMetalPixelFormat.R16Snorm or RbxMetalPixelFormat.R16Uint or RbxMetalPixelFormat.R16Sint
            or RbxMetalPixelFormat.D16Unorm or RbxMetalPixelFormat.B5G6R5Unorm or RbxMetalPixelFormat.Bgr5A1Unorm
            or RbxMetalPixelFormat.A1Bgr5Unorm or RbxMetalPixelFormat.Abgr4Unorm => 16u,
        RbxMetalPixelFormat.Rgba16Float or RbxMetalPixelFormat.Rgba16Unorm or RbxMetalPixelFormat.Rgba16Snorm
            or RbxMetalPixelFormat.Rgba16Uint or RbxMetalPixelFormat.Rgba16Sint
            or RbxMetalPixelFormat.Rg32Float or RbxMetalPixelFormat.Rg32Uint or RbxMetalPixelFormat.Rg32Sint
            or RbxMetalPixelFormat.D32FloatS8 or RbxMetalPixelFormat.D24UnormS8 => 64u,
        RbxMetalPixelFormat.Rgba32Float or RbxMetalPixelFormat.Rgba32Uint or RbxMetalPixelFormat.Rgba32Sint => 128u,
        RbxMetalPixelFormat.Bc1RgbaUnorm or RbxMetalPixelFormat.Bc1RgbaSrgb
            or RbxMetalPixelFormat.Bc4Unorm or RbxMetalPixelFormat.Bc4Snorm
            or RbxMetalPixelFormat.Etc2Rgb8 or RbxMetalPixelFormat.Etc2Rgb8Srgb
            or RbxMetalPixelFormat.Etc2Rgb8A1 or RbxMetalPixelFormat.Etc2Rgb8A1Srgb
            or RbxMetalPixelFormat.EacR11Unorm or RbxMetalPixelFormat.EacR11Snorm => 4u,
        RbxMetalPixelFormat.Bc2Unorm or RbxMetalPixelFormat.Bc2Srgb
            or RbxMetalPixelFormat.Bc3Unorm or RbxMetalPixelFormat.Bc3Srgb
            or RbxMetalPixelFormat.Bc5Unorm or RbxMetalPixelFormat.Bc5Snorm
            or RbxMetalPixelFormat.Bc6hUf16 or RbxMetalPixelFormat.Bc6hSf16
            or RbxMetalPixelFormat.Bc7Unorm or RbxMetalPixelFormat.Bc7Srgb
            or RbxMetalPixelFormat.EacRgba8 or RbxMetalPixelFormat.EacRgba8Srgb
            or RbxMetalPixelFormat.EacRg11Unorm or RbxMetalPixelFormat.EacRg11Snorm => 8u,
        _ when IsCompressedAstc(format) => 8u,
        _ => 32u,
    };

    public static byte ConvertBlendOp(BlendOp op) => op switch
    {
        BlendOp.Subtract or BlendOp.SubtractGl => 1,
        BlendOp.ReverseSubtract or BlendOp.ReverseSubtractGl => 2,
        BlendOp.Minimum or BlendOp.MinimumGl => 3,
        BlendOp.Maximum or BlendOp.MaximumGl => 4,
        _ => 0,
    };

    public static byte ConvertBlendFactor(BlendFactor factor) => factor switch
    {
        BlendFactor.Zero or BlendFactor.ZeroGl => 0,
        BlendFactor.One or BlendFactor.OneGl => 1,
        BlendFactor.SrcColor or BlendFactor.SrcColorGl => 2,
        BlendFactor.OneMinusSrcColor or BlendFactor.OneMinusSrcColorGl => 3,
        BlendFactor.SrcAlpha or BlendFactor.SrcAlphaGl => 4,
        BlendFactor.OneMinusSrcAlpha or BlendFactor.OneMinusSrcAlphaGl => 5,
        BlendFactor.DstColor or BlendFactor.DstColorGl => 6,
        BlendFactor.OneMinusDstColor or BlendFactor.OneMinusDstColorGl => 7,
        BlendFactor.DstAlpha or BlendFactor.DstAlphaGl => 8,
        BlendFactor.OneMinusDstAlpha or BlendFactor.OneMinusDstAlphaGl => 9,
        BlendFactor.SrcAlphaSaturate or BlendFactor.SrcAlphaSaturateGl => 10,
        BlendFactor.ConstantColor => 11,
        BlendFactor.OneMinusConstantColor => 12,
        BlendFactor.ConstantAlpha => 13,
        BlendFactor.OneMinusConstantAlpha => 14,
        BlendFactor.Src1Color or BlendFactor.Src1ColorGl => 15,
        BlendFactor.OneMinusSrc1Color or BlendFactor.OneMinusSrc1ColorGl => 16,
        BlendFactor.Src1Alpha or BlendFactor.Src1AlphaGl => 17,
        BlendFactor.OneMinusSrc1Alpha or BlendFactor.OneMinusSrc1AlphaGl => 18,
        _ => 1,
    };

    public static byte ConvertCompareOp(CompareOp op) => op switch
    {
        CompareOp.Never or CompareOp.NeverGl => 0,
        CompareOp.Less or CompareOp.LessGl => 1,
        CompareOp.Equal or CompareOp.EqualGl => 2,
        CompareOp.LessOrEqual or CompareOp.LessOrEqualGl => 3,
        CompareOp.Greater or CompareOp.GreaterGl => 4,
        CompareOp.NotEqual or CompareOp.NotEqualGl => 5,
        CompareOp.GreaterOrEqual or CompareOp.GreaterOrEqualGl => 6,
        _ => 7,
    };

    public static byte ConvertStencilOp(StencilOp op) => op switch
    {
        StencilOp.Zero or StencilOp.ZeroGl => 1,
        StencilOp.Replace or StencilOp.ReplaceGl => 2,
        StencilOp.IncrementAndClamp or StencilOp.IncrementAndClampGl => 3,
        StencilOp.DecrementAndClamp or StencilOp.DecrementAndClampGl => 4,
        StencilOp.Invert or StencilOp.InvertGl => 5,
        StencilOp.IncrementAndWrap or StencilOp.IncrementAndWrapGl => 6,
        StencilOp.DecrementAndWrap or StencilOp.DecrementAndWrapGl => 7,
        _ => 0,
    };
}
