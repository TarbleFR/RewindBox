// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

using System;
using System.Text;
using Ryujinx.Graphics.GAL;
using Ryujinx.Graphics.Shader.Translation;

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
    public uint FeatureFlags { get; }
    public bool SupportsMetal4 => (FeatureFlags & RbxMetalFeatureFlags.Metal4) != 0u;
    public bool SupportsMetal4Compiler => (FeatureFlags & RbxMetalFeatureFlags.Metal4Compiler) != 0u;
    public bool SupportsMetal4Queue => (FeatureFlags & RbxMetalFeatureFlags.Metal4Queue) != 0u;
    public bool SupportsMetalFxSpatial => (FeatureFlags & RbxMetalFeatureFlags.MetalFxSpatial) != 0u;
    public bool SupportsProMotion120Hz => (FeatureFlags & RbxMetalFeatureFlags.ProMotion120Hz) != 0u;

    public unsafe MetalCapabilities(in RbxMetalCaps raw, uint featureFlags = 0u)
    {
        FeatureFlags = featureFlags;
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

    public Capabilities ToGalCapabilities()
    {
        return new Capabilities(
            api: TargetApi.Vulkan,
            vendorName: "Apple Metal",
            memoryType: SystemMemoryType.UnifiedMemory,
            hasFrontFacingBug: false,
            hasVectorIndexingBug: false,
            needsFragmentOutputSpecialization: true,
            reduceShaderPrecision: false,
            supportsAstcCompression: SupportsAstc,
            // Native BC1-BC7 on macOS hardware, or GPU Metal Compute transcode (BCn -> ETC2/EAC/HDR) on iOS.
            supportsBc123Compression: true,
            supportsBc45Compression: true,
            supportsBc67Compression: true,
            supportsEtc2Compression: true,
            supports3DTextureCompression: false,
            supportsBgraFormat: true,
            supportsR4G4Format: false,
            supportsR4G4B4A4Format: true,
            supportsScaledVertexFormats: false,
            supportsSnormBufferTextureFormat: true,
            supports5BitComponentFormat: true,
            supportsSparseBuffer: false,
            supportsBlendEquationAdvanced: false,
            supportsFragmentShaderInterlock: false,
            supportsFragmentShaderOrderingIntel: false,
            supportsGeometryShader: false,
            supportsGeometryShaderPassthrough: false,
            supportsTransformFeedback: false,
            supportsImageLoadFormatted: true,
            supportsLayerVertexTessellation: true,
            supportsMismatchingViewFormat: false,
            supportsCubemapView: true,
            supportsNonConstantTextureOffset: false,
            supportsQuads: false,
            supportsSeparateSampler: true,
            supportsShaderBallot: true,
            supportsShaderBarrierDivergence: true,
            supportsShaderFloat64: false,
            supportsTextureGatherOffsets: true,
            supportsTextureShadowLod: true,
            supportsVertexStoreAndAtomics: true,
            supportsViewportIndexVertexTessellation: true,
            supportsViewportMask: false,
            supportsViewportSwizzle: false,
            supportsIndirectParameters: false,
            supportsDepthClipControl: false,
            uniformBufferSetIndex: 0,
            storageBufferSetIndex: 1,
            textureSetIndex: 2,
            imageSetIndex: 3,
            extraSetBaseIndex: 4,
            maximumExtraSets: 4,
            maximumUniformBuffersPerStage: 18u,
            maximumStorageBuffersPerStage: 16u,
            maximumTexturesPerStage: 32u,
            maximumImagesPerStage: 16u,
            maximumComputeSharedMemorySize: 32768,
            maximumSupportedAnisotropy: 16f,
            shaderSubgroupSize: 32,
            storageBufferOffsetAlignment: 256,
            textureBufferOffsetAlignment: 256,
            gatherBiasPrecision: 0,
            maximumGpuMemory: RecommendedMaxWorkingSetBytes);
    }

    public string FormatSummary() => FormattableString.Invariant(
        $"device={DeviceName}; appleFamily={GpuFamilyApple}; argTier={ArgumentBuffersTier}; unified={HasUnifiedMemory}; nocopy16k={SupportsNoCopy16k}; memoryless={SupportsMemorylessRt}; residencySets={SupportsResidencySets}; astc={SupportsAstc}; metal4={SupportsMetal4}; mfx={SupportsMetalFxSpatial}; hz120={SupportsProMotion120Hz}; page={PageSizeBytes}; workingSetMiB={RecommendedMaxWorkingSetBytes / (1024 * 1024)}");
}
