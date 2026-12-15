// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

using System;
using System.Threading;
using Ryujinx.Graphics.GAL;

namespace Ryujinx.Library.Metal;

internal sealed class MetalSampler : ISampler
{
    private readonly ulong _device;
    private readonly Action _onDisposed;
    private ulong _handle;

    public ulong NativeHandle => Volatile.Read(ref _handle);
    public bool IsLinear { get; }

    public MetalSampler(ulong device, SamplerCreateInfo info, Action onDisposed = null)
    {
        _device = device;
        _onDisposed = onDisposed;
        IsLinear = info.MagFilter == MagFilter.Linear ||
                   info.MinFilter is MinFilter.Linear or MinFilter.LinearMipmapNearest or MinFilter.LinearMipmapLinear;
        var desc = new RbxMetalSamplerDesc
        {
            MinFilter = info.MinFilter is MinFilter.Linear or MinFilter.LinearMipmapNearest or MinFilter.LinearMipmapLinear ? 1u : 0u,
            MagFilter = info.MagFilter == MagFilter.Linear ? 1u : 0u,
            MipFilter = info.MinFilter switch
            {
                MinFilter.NearestMipmapNearest or MinFilter.LinearMipmapNearest => 1u,
                MinFilter.NearestMipmapLinear or MinFilter.LinearMipmapLinear => 2u,
                _ => 0u,
            },
            AddressU = ConvertAddress(info.AddressU),
            AddressV = ConvertAddress(info.AddressV),
            AddressW = ConvertAddress(info.AddressP),
            CompareFunc = MetalFormatTable.ConvertCompareOp(info.CompareOp),
            BorderColor = ConvertBorderColor(info.BorderColor),
            MaxAnisotropy = Math.Clamp(info.MaxAnisotropy, 1f, 16f),
            MinLod = info.MinLod,
            MaxLod = info.MaxLod,
            CompareEnable = info.CompareMode == CompareMode.CompareRToTexture ? 1u : 0u,
        };

        if (MetalRhiNative.SamplerCreate(device, ref desc, out ulong handle) == (int)RbxMetalStatus.Ok)
        {
            _handle = handle;
        }
    }

    private static uint ConvertAddress(AddressMode mode) => mode switch
    {
        AddressMode.Repeat => 2u,
        AddressMode.MirroredRepeat => 3u,
        AddressMode.ClampToBorder or AddressMode.MirrorClampToBorder => 4u,
        AddressMode.MirrorClampToEdge or AddressMode.MirrorClamp => 1u,
        _ => 0u,
    };

    private static uint ConvertBorderColor(ColorF c)
    {
        if (c.Red > 0.5f && c.Green > 0.5f && c.Blue > 0.5f && c.Alpha > 0.5f) return 2u;
        if (c.Alpha > 0.5f) return 1u;
        return 0u;
    }

    public void Dispose()
    {
        ulong h = Interlocked.Exchange(ref _handle, 0);
        if (h != 0)
        {
            MetalRhiNative.SamplerDestroy(_device, h);
            MetalResourceEpoch.BumpSampler();
        }
        _onDisposed?.Invoke();
    }
}
