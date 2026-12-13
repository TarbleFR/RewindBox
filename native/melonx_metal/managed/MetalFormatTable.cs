// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

namespace Ryujinx.Library.Metal;

internal static class MetalFormatTable
{
    public static bool IsDepthOrStencil(RbxMetalPixelFormat format) =>
        format >= RbxMetalPixelFormat.D16Unorm && format <= RbxMetalPixelFormat.D32FloatS8;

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
        RbxMetalPixelFormat.R8Unorm => 8u,
        RbxMetalPixelFormat.Rg8Unorm or RbxMetalPixelFormat.R16Float or RbxMetalPixelFormat.D16Unorm => 16u,
        RbxMetalPixelFormat.Rgba16Float or RbxMetalPixelFormat.Rg32Float or RbxMetalPixelFormat.D32FloatS8 => 64u,
        RbxMetalPixelFormat.Rgba32Float => 128u,
        _ when IsCompressedAstc(format) => 8u,
        _ => 32u,
    };
}
