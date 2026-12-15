// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

using System;
using System.Threading;
using Ryujinx.Common.Configuration;
using Ryujinx.Graphics.GAL;

namespace Ryujinx.Library.Metal;

internal sealed class MetalWindow : IWindow, IDisposable
{
    private readonly MetalRenderer _renderer;
    private readonly ulong _device;
    private int _width = 1280;
    private int _height = 720;
    private VSyncMode _vSyncMode = VSyncMode.Switch;
    private ScalingFilter _scalingFilter = ScalingFilter.Bilinear;
    private bool _colorSpacePassthrough;
    private ulong _targetPresentNs;
    private int _disposed;

    public volatile bool ScreenCaptureRequested;

    public MetalWindow(MetalRenderer renderer, ulong device)
    {
        _renderer = renderer;
        _device = device;
    }

    public void Present(ITexture texture, ImageCrop crop, Action swapBuffersCallback)
    {
        if (Volatile.Read(ref _disposed) != 0)
        {
            swapBuffersCallback?.Invoke();
            return;
        }

        _renderer.PipelineImpl.ResetFrameCompileBudget();
        _renderer.PipelineImpl.EndActiveRenderPass();

        if (texture is MetalTexture mt && mt.NativeHandle != 0 && !mt.IsMemoryless)
        {
            if (ScreenCaptureRequested)
            {
                ScreenCaptureRequested = false;
                CaptureScreenshot(mt, crop);
            }

            float tw = Math.Max(1f, mt.Width);
            float th = Math.Max(1f, mt.Height);

            float srcX0 = 0f;
            float srcY0 = 0f;
            float srcX1 = 1f;
            float srcY1 = 1f;
            bool flipX = crop.FlipX;
            bool flipY = crop.FlipY;
            if (crop.Left != crop.Right)
            {
                if (crop.Right > crop.Left)
                {
                    srcX0 = Math.Clamp(crop.Left / tw, 0f, 1f);
                    srcX1 = Math.Clamp(crop.Right / tw, 0f, 1f);
                }
                else
                {
                    srcX0 = Math.Clamp(crop.Right / tw, 0f, 1f);
                    srcX1 = Math.Clamp(crop.Left / tw, 0f, 1f);
                    flipX = !flipX;
                }
            }
            if (crop.Top != crop.Bottom)
            {
                if (crop.Bottom > crop.Top)
                {
                    srcY0 = Math.Clamp(crop.Top / th, 0f, 1f);
                    srcY1 = Math.Clamp(crop.Bottom / th, 0f, 1f);
                }
                else
                {
                    srcY0 = Math.Clamp(crop.Bottom / th, 0f, 1f);
                    srcY1 = Math.Clamp(crop.Top / th, 0f, 1f);
                    flipY = !flipY;
                }
            }

            float dstX0 = 0f;
            float dstY0 = 0f;
            float dstX1 = 1f;
            float dstY1 = 1f;
            if (!crop.IsStretched && crop.AspectRatioX > 0f && crop.AspectRatioY > 0f && _width > 0 && _height > 0)
            {
                float targetAspect = crop.AspectRatioX / crop.AspectRatioY;
                float viewAspect = (float)_width / _height;
                if (viewAspect > targetAspect)
                {
                    float normW = targetAspect / viewAspect;
                    float pad = (1f - normW) * 0.5f;
                    dstX0 = pad;
                    dstX1 = 1f - pad;
                }
                else if (viewAspect < targetAspect)
                {
                    float normH = viewAspect / targetAspect;
                    float pad = (1f - normH) * 0.5f;
                    dstY0 = pad;
                    dstY1 = 1f - pad;
                }
            }

            uint targetAspectBits = (!crop.IsStretched && crop.AspectRatioX > 0f && crop.AspectRatioY > 0f)
                ? BitConverter.SingleToUInt32Bits(crop.AspectRatioX / crop.AspectRatioY)
                : 0u;

            var presentDesc = new RbxMetalPresentDesc
            {
                Texture = mt.NativeHandle,
                TargetPresentNs = _renderer.PresentPacingAllowed && _vSyncMode == VSyncMode.Switch ? _targetPresentNs : 0ul,
                SrcX0 = srcX0,
                SrcY0 = srcY0,
                SrcX1 = srcX1,
                SrcY1 = srcY1,
                DstX0 = dstX0,
                DstY0 = dstY0,
                DstX1 = dstX1,
                DstY1 = dstY1,
                LinearFilter = _scalingFilter == ScalingFilter.Nearest ? (byte)0 : (byte)1,
                FlipX = flipX ? (byte)1 : (byte)0,
                // Vertex shaders compile with flip_vert_y = 1, matching Metal top-left origin unless crop.FlipY is set.
                FlipY = flipY ? (byte)1 : (byte)0,
                PassthroughColorspace = _colorSpacePassthrough ? (byte)1 : (byte)0,
                Reserved0 = targetAspectBits,
            };

            int presentStatus = MetalRhiNative.Present(_device, ref presentDesc, out ulong lastPresentedNs);
            _renderer.PipelineImpl.NotifyCommandBufferCommitted();
            if (presentStatus == (int)RbxMetalStatus.Ok)
            {
                const ulong FrameIntervalNs = 14_500_000ul;
                _targetPresentNs = lastPresentedNs > 0 ? lastPresentedNs + FrameIntervalNs : 0ul;
            }
            else
            {
                _targetPresentNs = 0ul;
            }
        }
        else
        {
            MetalRhiNative.CmdFlush(_device, waitCompleted: 0);
            _renderer.PipelineImpl.NotifyCommandBufferCommitted();
        }

        swapBuffersCallback?.Invoke();
    }

    private void CaptureScreenshot(MetalTexture texture, ImageCrop crop)
    {
        try
        {
            using PinnedSpan<byte> span = texture.GetData(0, 0);
            ReadOnlySpan<byte> raw = span.Get();
            if (raw.IsEmpty) return;
            bool isBgra = texture.Format is RbxMetalPixelFormat.Bgra8Unorm or RbxMetalPixelFormat.Bgra8Srgb;
            byte[] copy = raw.ToArray();
            _renderer.OnScreenCaptured(new ScreenCaptureImageInfo(
                texture.Width,
                texture.Height,
                isBgra,
                copy,
                crop.FlipX,
                crop.FlipY));
        }
        catch
        {
        }
    }

    public void SetSize(int width, int height)
    {
        if (Volatile.Read(ref _disposed) != 0) return;
        _width = Math.Max(1, width);
        _height = Math.Max(1, height);
    }

    public void ChangeVSyncMode(VSyncMode vSyncMode)
    {
        _vSyncMode = vSyncMode;
    }

    public void SetAntiAliasing(AntiAliasing antialiasing)
    {
        _ = antialiasing;
    }

    public void SetScalingFilter(ScalingFilter type)
    {
        _scalingFilter = type;
    }

    public void SetScalingFilterLevel(float level)
    {
        _ = level;
    }

    public void SetMetalFxUpscaleFactor(float factor)
    {
        _ = factor;
    }

    public void SetColorSpacePassthrough(bool colorSpacePassThroughEnabled)
    {
        _colorSpacePassthrough = colorSpacePassThroughEnabled;
    }

    public void Dispose()
    {
        Interlocked.Exchange(ref _disposed, 1);
    }
}
