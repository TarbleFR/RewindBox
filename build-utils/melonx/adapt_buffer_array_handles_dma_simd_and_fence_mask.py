"""Lot 18: handle-only CacheEntryFromBuffer matching, 16B/64B Vector128 block-linear DMA copy + full-overwrite
ReadInto elision, and bitmask/InlineArray MultiFenceHolder WaitForFences (every title).

Observed in IPA 898 live capture (Hogwarts Legacy, core 6e8ce0f6a, segment 2, 21 core-performance windows):
- arrBufElems = 2,832,032 rebuilds (bindings = 9,562.4 ms / 582.5 MiB across 1,842,756 calls).
  CacheEntryFromBuffer.UpdateData copied the entire 4-64 KiB constant buffer and MatchesBufferData ran
  SequenceEqual across the entire constant buffer, so any unrelated uniform (matrix/float/frame constant)
  modified in the same constant buffer forced a full texture/image array reset and backend re-upload even
  though none of the ArrayLength handles read by TextureHandle.ReadPackedId changed.
- dma = 2,413.1 ms across 95,445 calls (65,536 guest-memory 2D copies: 35,027 incomplete, 30,509 linearSource,
  predominantly srcLinear=True dstLinear=False bpp=1 up to 5120x720 = 3.68 MiB). DmaClass.Copy<T> looped
  1 pixel (1 byte) at a time calling both src and dst OffsetCalculator.GetOffset per byte, even though
  Tegra X1 block-linear GOB rows are contiguous in 16-byte sectors and place the four 16-byte sectors of a
  64-byte GOB row at fixed offsets (+0, +32, +256, +288) from GetOffsetWithLineOffset64. Complete block-linear
  and packed-linear overwrites also ran a dead memoryManager.ReadInto copy of up to 3.68 MiB into dstSpan
  even after SignalPreciseRead handled tracking.
- bufferReadback (MultiFenceHolder.WaitForFences) = 546,518 calls / 904.8 ms. Every call rented and returned
  (with Array.Clear) a SpanOwner<FenceHolder> from ArrayPool<FenceHolder>.Shared and scanned all 16 slots of
  Fences[] even when zero fences were active or all active fences were already KnownSignaled.

Changes:
1. TextureBindingsArrayCache.cs: replace full-CB _cachedTextureBuffer/_cachedSamplerBuffer snapshots in
   CacheEntryFromBuffer with an exact int[ArrayLength] _cachedHandles array (+ _cachedSamplerIndex and
   _handlesValid marked after upload completes); match and populate only the ArrayLength packed IDs from
   TextureHandle.ReadPackedId and consume cachedHandles[index] directly during rebuilds.
2. OffsetCalculator.cs (joins from upstream): expose [AggressiveInlining] GetOffsetWithLineOffset16(int x)
   forwarding to _layoutConverter.GetOffsetWithLineOffset16(x) (exact sibling of GetOffsetWithLineOffset64).
3. DmaClass.cs:
   (a) skip the dead memoryManager.ReadInto copy into dstSpan when isIdentityRemap && srcBpp == dstBpp,
       power-of-two dstBpp, dstBaseOffset == 0, copyBytes == dstSize, and either packed linear
       (dstStride == xCount * dstBpp) or full block-linear ROB coverage (dstRegionX == 0, dstRegionY == 0,
       dstGobZ == 1, full GOB width, yCount multiple of 8 * dstGobY), AND tracking is either off or already
       handled by SignalPreciseRead;
   (b) add CopyBlockLinear for identity linear<->block-linear copies (bpp in {1, 2, 4, 8}) using 64-byte
       GOB-row bursts (4 x Vector128<byte> at +0/+32/+256/+288 via GetOffsetWithLineOffset64), 16-byte
       Vector128<byte> sectors via GetOffsetWithLineOffset16, and exact scalar head/tail copies.
4. MultiFenceHolder.cs: track active fence slots in an atomic uint _fenceMask (MaxCommandBuffers == 16),
   short-circuit immediately when _fenceMask == 0, and use a stack-allocated [InlineArray(16)] buffer with
   BitOperations.TrailingZeroCount in WaitForFencesImpl instead of renting SpanOwner<FenceHolder>.

Fail closed: all 4 files must match their exact Lot 17 (f9b76d3ae) preparation SHA-256 digests.
Rollback: drop this adapter from prepare_embedded.py, ORDER, and the contract/plan files.
"""
import hashlib

from adapt_session import once

ARRAY_CACHE = 'src/Ryujinx.Graphics.Gpu/Image/TextureBindingsArrayCache.cs'
OFFSET_CALC = 'src/Ryujinx.Graphics.Texture/OffsetCalculator.cs'
DMA_CLASS = 'src/Ryujinx.Graphics.Gpu/Engine/Dma/DmaClass.cs'
MULTI_FENCE = 'src/Ryujinx.Graphics.Vulkan/MultiFenceHolder.cs'

# The preparation of Core f9b76d3ae (Lot 17): all 4 files as the previous 207 adapters leave them
# (OffsetCalculator.cs unchanged from upstream).
BASELINE = {
    ARRAY_CACHE: 'b0c538ceb6eced88ac72fff30ba4e3fa6c6996ac12d16db717f464eb30a82313',
    OFFSET_CALC: '94778939dc9920e9b4b96dc3fa66a3698a619fef833c64cba7b1a997a0b730bc',
    DMA_CLASS: 'cfa8fc677cc8ee41b35f6f034bccb5097713d651f43d45781c735e78bf3d2e80',
    MULTI_FENCE: 'e4d075daa0ef0c329caffff9c7383aabd284095e4235ac2ac58bb469c62be10c',
}

# --- 1. TextureBindingsArrayCache.cs: handle-only CacheEntryFromBuffer snapshot ---

AC_FIELDS_OLD = '''            private int[] _cachedTextureBuffer;
            private int[] _cachedSamplerBuffer;

            private int _lastSequenceNumber;'''

AC_FIELDS_NEW = '''            // RewindBox (adapt_buffer_array_handles_dma_simd_and_fence_mask): snapshot only the ArrayLength
            // packed handles read by TextureHandle.ReadPackedId rather than the full constant buffer.
            private int[] _cachedHandles;
            private SamplerIndex _cachedSamplerIndex;
            private bool _handlesValid;

            private int _lastSequenceNumber;'''

AC_METHODS_OLD = '''            /// <inheritdoc/>
            public override void Reset()
            {
                base.Reset();
                TextureIds.Clear();
                SamplerIds.Clear();
            }

            /// <summary>
            /// Updates the cached constant buffer data.
            /// </summary>
            /// <param name="cachedTextureBuffer">Constant buffer data with the texture handles (and sampler handles, if they are combined)</param>
            /// <param name="cachedSamplerBuffer">Constant buffer data with the sampler handles</param>
            /// <param name="separateSamplerBuffer">Whether <paramref name="cachedTextureBuffer"/> and <paramref name="cachedSamplerBuffer"/> comes from different buffers</param>
            public void UpdateData(ReadOnlySpan<int> cachedTextureBuffer, ReadOnlySpan<int> cachedSamplerBuffer, bool separateSamplerBuffer)
            {
                int[] textureSnapshot = _cachedTextureBuffer;

                // On combined -> separate, the sampler snapshot below will split if it aliases the texture
                // snapshot. Reuse the texture storage unless doing so would overwrite a distinct sampler input.
                if (textureSnapshot == null || textureSnapshot.Length != cachedTextureBuffer.Length ||
                    (separateSamplerBuffer && cachedSamplerBuffer.Overlaps(textureSnapshot)))
                {
                    textureSnapshot = cachedTextureBuffer.ToArray();
                }
                else
                {
                    cachedTextureBuffer.CopyTo(textureSnapshot);
                }

                _cachedTextureBuffer = textureSnapshot;

                if (separateSamplerBuffer)
                {
                    int[] samplerSnapshot = _cachedSamplerBuffer;

                    if (samplerSnapshot == null || samplerSnapshot.Length != cachedSamplerBuffer.Length ||
                        ReferenceEquals(samplerSnapshot, textureSnapshot) || cachedTextureBuffer.Overlaps(samplerSnapshot))
                    {
                        samplerSnapshot = cachedSamplerBuffer.ToArray();
                    }
                    else
                    {
                        cachedSamplerBuffer.CopyTo(samplerSnapshot);
                    }

                    _cachedSamplerBuffer = samplerSnapshot;
                }
                else
                {
                    _cachedSamplerBuffer = textureSnapshot;
                }
            }

            /// <summary>
            /// Checks if the sequence number matches the one used on the last call to this method.
            /// </summary>
            /// <param name="currentSequenceNumber">Current sequence number</param>
            /// <returns>True if the sequence numbers match, false otherwise</returns>
            public bool MatchesSequenceNumber(int currentSequenceNumber)
            {
                if (_lastSequenceNumber == currentSequenceNumber)
                {
                    return true;
                }

                _lastSequenceNumber = currentSequenceNumber;

                return false;
            }

            /// <summary>
            /// Checks if the buffer data matches the cached data.
            /// </summary>
            /// <param name="cachedTextureBuffer">New texture buffer data</param>
            /// <param name="cachedSamplerBuffer">New sampler buffer data</param>
            /// <param name="separateSamplerBuffer">Whether <paramref name="cachedTextureBuffer"/> and <paramref name="cachedSamplerBuffer"/> comes from different buffers</param>
            /// <param name="samplerWordOffset">Word offset of the sampler constant buffer handle that is used</param>
            /// <returns>True if the data matches, false otherwise</returns>
            public bool MatchesBufferData(
                ReadOnlySpan<int> cachedTextureBuffer,
                ReadOnlySpan<int> cachedSamplerBuffer,
                bool separateSamplerBuffer,
                int samplerWordOffset)
            {
                if (_cachedTextureBuffer != null && cachedTextureBuffer.Length > _cachedTextureBuffer.Length)
                {
                    cachedTextureBuffer = cachedTextureBuffer[.._cachedTextureBuffer.Length];
                }

                if (!_cachedTextureBuffer.AsSpan().SequenceEqual(cachedTextureBuffer))
                {
                    return false;
                }

                if (separateSamplerBuffer)
                {
                    if (_cachedSamplerBuffer == null ||
                        _cachedSamplerBuffer.Length <= samplerWordOffset ||
                        cachedSamplerBuffer.Length <= samplerWordOffset)
                    {
                        return false;
                    }

                    int oldValue = _cachedSamplerBuffer[samplerWordOffset];
                    int newValue = cachedSamplerBuffer[samplerWordOffset];

                    return oldValue == newValue;
                }

                return true;
            }'''

AC_METHODS_NEW = '''            /// <inheritdoc/>
            public override void Reset()
            {
                base.Reset();
                TextureIds.Clear();
                SamplerIds.Clear();
                _handlesValid = false;
            }

            /// <summary>
            /// Updates the cached packed texture/sampler handles read for this array.
            /// </summary>
            public int[] UpdateHandles(
                int handle,
                int arrayLength,
                SamplerIndex samplerIndex,
                ReadOnlySpan<int> cachedTextureBuffer,
                ReadOnlySpan<int> cachedSamplerBuffer)
            {
                _handlesValid = false;

                int[] handles = _cachedHandles;

                if (handles == null || handles.Length != arrayLength)
                {
                    handles = new int[arrayLength];
                    _cachedHandles = handles;
                }

                const int step = Constants.TextureHandleSizeInBytes / sizeof(int);

                for (int index = 0; index < arrayLength; index++)
                {
                    handles[index] = TextureHandle.ReadPackedId(handle + index * step, cachedTextureBuffer, cachedSamplerBuffer);
                }

                _cachedSamplerIndex = samplerIndex;
                return handles;
            }

            /// <summary>
            /// Marks the current cached handle snapshot as committed to the backend array.
            /// </summary>
            public void MarkHandlesValid()
            {
                _handlesValid = true;
            }

            /// <summary>
            /// Checks if the sequence number matches the one used on the last call to this method.
            /// </summary>
            /// <param name="currentSequenceNumber">Current sequence number</param>
            /// <returns>True if the sequence numbers match, false otherwise</returns>
            public bool MatchesSequenceNumber(int currentSequenceNumber)
            {
                if (_lastSequenceNumber == currentSequenceNumber)
                {
                    return true;
                }

                _lastSequenceNumber = currentSequenceNumber;

                return false;
            }

            /// <summary>
            /// Checks if all packed handles read for this array match the cached handles.
            /// </summary>
            public bool MatchesHandles(
                int handle,
                int arrayLength,
                SamplerIndex samplerIndex,
                ReadOnlySpan<int> cachedTextureBuffer,
                ReadOnlySpan<int> cachedSamplerBuffer)
            {
                int[] handles = _cachedHandles;

                if (!_handlesValid || _cachedSamplerIndex != samplerIndex || handles == null || handles.Length != arrayLength)
                {
                    return false;
                }

                const int step = Constants.TextureHandleSizeInBytes / sizeof(int);

                for (int index = 0; index < arrayLength; index++)
                {
                    if (handles[index] != TextureHandle.ReadPackedId(handle + index * step, cachedTextureBuffer, cachedSamplerBuffer))
                    {
                        return false;
                    }
                }

                return true;
            }'''

AC_CALL_MATCH_OLD = '''                (_, int samplerWordOffset, _) = TextureHandle.UnpackOffsets(bindingInfo.Handle);

                if (entry.MatchesBufferData(cachedTextureBuffer, cachedSamplerBuffer, separateSamplerBuffer, samplerWordOffset))'''

AC_CALL_MATCH_NEW = '''                if (entry.MatchesHandles(bindingInfo.Handle, bindingInfo.ArrayLength, samplerIndex, cachedTextureBuffer, cachedSamplerBuffer))'''

AC_CALL_UPDATE_OLD = '''            entry.UpdateData(cachedTextureBuffer, cachedSamplerBuffer, separateSamplerBuffer);

            ISampler[] samplers = null;
            ITexture[] textures = null;

            try
            {
                // RewindBox (adapt_array_rebuild_allocations): pool-sized arrays come from the bounded large slots.
                samplers = isImage ? null : RentRebuildScratch(_samplerBindingScratch, _largeSamplerBindingScratch, bindingInfo.ArrayLength);
                textures = RentRebuildScratch(_textureBindingScratch, _largeTextureBindingScratch, bindingInfo.ArrayLength);

                for (int index = 0; index < bindingInfo.ArrayLength; index++)
                {
                    int handleIndex = bindingInfo.Handle + index * (Constants.TextureHandleSizeInBytes / sizeof(int));
                    int packedId = TextureHandle.ReadPackedId(handleIndex, cachedTextureBuffer, cachedSamplerBuffer);'''

AC_CALL_UPDATE_NEW = '''            int[] cachedHandles = entry.UpdateHandles(
                bindingInfo.Handle,
                bindingInfo.ArrayLength,
                samplerIndex,
                cachedTextureBuffer,
                cachedSamplerBuffer);

            ISampler[] samplers = null;
            ITexture[] textures = null;

            try
            {
                // RewindBox (adapt_array_rebuild_allocations): pool-sized arrays come from the bounded large slots.
                samplers = isImage ? null : RentRebuildScratch(_samplerBindingScratch, _largeSamplerBindingScratch, bindingInfo.ArrayLength);
                textures = RentRebuildScratch(_textureBindingScratch, _largeTextureBindingScratch, bindingInfo.ArrayLength);

                for (int index = 0; index < bindingInfo.ArrayLength; index++)
                {
                    int packedId = cachedHandles[index];'''

AC_MARK_VALID_OLD = '''                else
                {
                    entry.TextureArray.SetSamplers(0, samplers);
                    entry.TextureArray.SetTextures(0, textures);

                    SetTextureArray(stage, bindingInfo, entry.TextureArray);
                }
            }
            finally
            {
                // Direct backends have consumed these; threaded backends own a private copy.
                ReturnRebuildScratch(_textureBindingScratch, _largeTextureBindingScratch, textures, ref _nextTextureBindingScratch);
                ReturnRebuildScratch(_samplerBindingScratch, _largeSamplerBindingScratch, samplers, ref _nextSamplerBindingScratch);
            }
            }
            finally
            {
                cachedTextureRegion.Dispose();
                cachedSamplerRegion.Dispose();
            }'''

AC_MARK_VALID_NEW = '''                else
                {
                    entry.TextureArray.SetSamplers(0, samplers);
                    entry.TextureArray.SetTextures(0, textures);

                    SetTextureArray(stage, bindingInfo, entry.TextureArray);
                }

                entry.MarkHandlesValid();
            }
            finally
            {
                // Direct backends have consumed these; threaded backends own a private copy.
                ReturnRebuildScratch(_textureBindingScratch, _largeTextureBindingScratch, textures, ref _nextTextureBindingScratch);
                ReturnRebuildScratch(_samplerBindingScratch, _largeSamplerBindingScratch, samplers, ref _nextSamplerBindingScratch);
            }
            }
            finally
            {
                cachedTextureRegion.Dispose();
                cachedSamplerRegion.Dispose();
            }'''

# --- 2. OffsetCalculator.cs: expose GetOffsetWithLineOffset16 ---

OC_METHOD_OLD = '''        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public int GetOffsetWithLineOffset64(int x)'''

OC_METHOD_NEW = '''        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public int GetOffsetWithLineOffset16(int x)
        {
            if (_isLinear)
                return x + _yPart;

            return _layoutConverter.GetOffsetWithLineOffset16(x);
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public int GetOffsetWithLineOffset64(int x)'''

# --- 3. DmaClass.cs: skip dead ReadInto on full overwrite + 16B/64B Vector128 CopyBlockLinear ---

DMA_READ_OLD = '''                bool preciseDestination = trackDestination &&
                    SignalPreciseRead(memoryManager, dstGpuVa + (ulong)dstBaseOffset, (ulong)dstSize);
                memoryManager.ReadInto(dstGpuVa + (ulong)dstBaseOffset, dstSpan, trackDestination && !preciseDestination);'''

DMA_READ_NEW = '''                bool preciseDestination = trackDestination &&
                    SignalPreciseRead(memoryManager, dstGpuVa + (ulong)dstBaseOffset, (ulong)dstSize);

                // RewindBox (adapt_buffer_array_handles_dma_simd_and_fence_mask): skip the dead guest-RAM read into
                // dstSpan when Copy overwrites every byte of dstSpan and tracking is either off or already handled.
                int dstGobY = dst.MemoryLayout.UnpackGobBlocksInY();
                int dstGobZ = dst.MemoryLayout.UnpackGobBlocksInZ();
                long copyBytes = (long)xCount * yCount * dstBpp;
                bool fullDestOverwrite = isIdentityRemap && srcBpp == dstBpp &&
                    (dstBpp & (dstBpp - 1)) == 0 && xCount > 0 && yCount > 0 &&
                    dstBaseOffset == 0 && copyBytes == dstSize &&
                    (dstLinear
                        ? dstStride == xCount * dstBpp
                        : dstRegionX == 0 && dstRegionY == 0 && dstGobZ == 1 &&
                          dst.Width > 0 && (long)dst.Width * dstBpp <= int.MaxValue &&
                          (long)xCount * dstBpp == BitUtils.AlignUp(dst.Width * dstBpp, Constants.GobAlignment) &&
                          (yCount & (8 * dstGobY - 1)) == 0);

                if (!fullDestOverwrite || (trackDestination && !preciseDestination))
                {
                    memoryManager.ReadInto(dstGpuVa + (ulong)dstBaseOffset, dstSpan, trackDestination && !preciseDestination);
                }'''

DMA_DISPATCH_OLD = '''                if (isIdentityRemap)
                {
                    // The order of the components doesn't change, so we can just copy directly
                    // (with layout conversion if necessary).

                    switch (srcBpp)
                    {
                        case 1:
                            Copy<byte>(dstSpan, srcSpan, dstParams, srcParams);
                            break;
                        case 2:
                            Copy<ushort>(dstSpan, srcSpan, dstParams, srcParams);
                            break;
                        case 4:
                            Copy<uint>(dstSpan, srcSpan, dstParams, srcParams);
                            break;
                        case 8:
                            Copy<ulong>(dstSpan, srcSpan, dstParams, srcParams);
                            break;
                        case 12:
                            Copy<Bpp12Pixel>(dstSpan, srcSpan, dstParams, srcParams);
                            break;
                        case 16:
                            Copy<Vector128<byte>>(dstSpan, srcSpan, dstParams, srcParams);
                            break;
                        default:
                            throw new NotSupportedException($"Unable to copy ${srcBpp} bpp pixel format.");
                    }
                }'''

DMA_DISPATCH_NEW = '''                if (isIdentityRemap)
                {
                    // The order of the components doesn't change, so we can just copy directly
                    // (with layout conversion if necessary).

                    if (srcBpp == dstBpp && srcLinear != dstLinear &&
                        (srcBpp == 1 || srcBpp == 2 || srcBpp == 4 || srcBpp == 8))
                    {
                        CopyBlockLinear(dstSpan, srcSpan, dstParams, srcParams);
                    }
                    else
                    {
                        switch (srcBpp)
                        {
                            case 1:
                                Copy<byte>(dstSpan, srcSpan, dstParams, srcParams);
                                break;
                            case 2:
                                Copy<ushort>(dstSpan, srcSpan, dstParams, srcParams);
                                break;
                            case 4:
                                Copy<uint>(dstSpan, srcSpan, dstParams, srcParams);
                                break;
                            case 8:
                                Copy<ulong>(dstSpan, srcSpan, dstParams, srcParams);
                                break;
                            case 12:
                                Copy<Bpp12Pixel>(dstSpan, srcSpan, dstParams, srcParams);
                                break;
                            case 16:
                                Copy<Vector128<byte>>(dstSpan, srcSpan, dstParams, srcParams);
                                break;
                            default:
                                throw new NotSupportedException($"Unable to copy ${srcBpp} bpp pixel format.");
                        }
                    }
                }'''

DMA_COPY_OLD = '''        /// <summary>
        /// Copies data from one texture to another, while performing layout conversion if necessary.
        /// </summary>
        /// <typeparam name="T">Pixel type</typeparam>
        /// <param name="dstSpan">Destination texture memory region</param>
        /// <param name="srcSpan">Source texture memory region</param>
        /// <param name="dst">Destination texture parameters</param>
        /// <param name="src">Source texture parameters</param>
        private unsafe void Copy<T>(Span<byte> dstSpan, ReadOnlySpan<byte> srcSpan, TextureParams dst, TextureParams src) where T : unmanaged'''

DMA_COPY_NEW = '''        /// <summary>
        /// RewindBox (adapt_buffer_array_handles_dma_simd_and_fence_mask): vectorized linear &lt;-&gt; block-linear
        /// identity copy for power-of-two pixel sizes &lt;= 8 bytes. Exploits 16-byte GOB sector contiguity and
        /// 64-byte GOB row offsets (+0, +32, +256, +288) from GetOffsetWithLineOffset64.
        /// </summary>
        private unsafe void CopyBlockLinear(Span<byte> dstSpan, ReadOnlySpan<byte> srcSpan, TextureParams dst, TextureParams src)
        {
            int xCount = (int)_state.State.LineLengthIn;
            int yCount = (int)_state.State.LineCount;
            int bpp = src.Bpp;
            int rowBytes = xCount * bpp;

            if (rowBytes <= 0 || yCount <= 0)
            {
                return;
            }

            fixed (byte* dstPtr = dstSpan, srcPtr = srcSpan)
            {
                byte* dstBase = dstPtr - dst.BaseOffset;
                byte* srcBase = srcPtr - src.BaseOffset;

                if (src.Linear)
                {
                    int dstStartByteX = dst.RegionX * bpp;
                    int headRem = dstStartByteX & 15;
                    int head = headRem != 0 ? Math.Min(16 - headRem, rowBytes) : 0;

                    for (int y = 0; y < yCount; y++)
                    {
                        src.Calculator.SetY(src.RegionY + y);
                        dst.Calculator.SetY(dst.RegionY + y);

                        byte* srcRow = srcBase + src.Calculator.GetOffset(src.RegionX);
                        int bx = 0;
                        int dstByteX = dstStartByteX;

                        if (head != 0)
                        {
                            byte* dstHead = dstBase + dst.Calculator.GetOffsetWithLineOffset16(dstByteX - headRem) + headRem;
                            for (int i = 0; i < head; i++)
                            {
                                dstHead[i] = srcRow[i];
                            }

                            bx = head;
                            dstByteX += head;
                        }

                        while (bx + 16 <= rowBytes && (dstByteX & 63) != 0)
                        {
                            *(Vector128<byte>*)(dstBase + dst.Calculator.GetOffsetWithLineOffset16(dstByteX)) = *(Vector128<byte>*)(srcRow + bx);
                            bx += 16;
                            dstByteX += 16;
                        }

                        while (bx + 64 <= rowBytes)
                        {
                            byte* gobDst = dstBase + dst.Calculator.GetOffsetWithLineOffset64(dstByteX);
                            byte* curSrc = srcRow + bx;
                            *(Vector128<byte>*)(gobDst) = *(Vector128<byte>*)(curSrc);
                            *(Vector128<byte>*)(gobDst + 32) = *(Vector128<byte>*)(curSrc + 16);
                            *(Vector128<byte>*)(gobDst + 256) = *(Vector128<byte>*)(curSrc + 32);
                            *(Vector128<byte>*)(gobDst + 288) = *(Vector128<byte>*)(curSrc + 48);
                            bx += 64;
                            dstByteX += 64;
                        }

                        while (bx + 16 <= rowBytes)
                        {
                            *(Vector128<byte>*)(dstBase + dst.Calculator.GetOffsetWithLineOffset16(dstByteX)) = *(Vector128<byte>*)(srcRow + bx);
                            bx += 16;
                            dstByteX += 16;
                        }

                        int tail = rowBytes - bx;
                        if (tail != 0)
                        {
                            byte* dstTail = dstBase + dst.Calculator.GetOffsetWithLineOffset16(dstByteX);
                            byte* srcTail = srcRow + bx;
                            for (int i = 0; i < tail; i++)
                            {
                                dstTail[i] = srcTail[i];
                            }
                        }
                    }
                }
                else
                {
                    int srcStartByteX = src.RegionX * bpp;
                    int headRem = srcStartByteX & 15;
                    int head = headRem != 0 ? Math.Min(16 - headRem, rowBytes) : 0;

                    for (int y = 0; y < yCount; y++)
                    {
                        src.Calculator.SetY(src.RegionY + y);
                        dst.Calculator.SetY(dst.RegionY + y);

                        byte* dstRow = dstBase + dst.Calculator.GetOffset(dst.RegionX);
                        int bx = 0;
                        int srcByteX = srcStartByteX;

                        if (head != 0)
                        {
                            byte* srcHead = srcBase + src.Calculator.GetOffsetWithLineOffset16(srcByteX - headRem) + headRem;
                            for (int i = 0; i < head; i++)
                            {
                                dstRow[i] = srcHead[i];
                            }

                            bx = head;
                            srcByteX += head;
                        }

                        while (bx + 16 <= rowBytes && (srcByteX & 63) != 0)
                        {
                            *(Vector128<byte>*)(dstRow + bx) = *(Vector128<byte>*)(srcBase + src.Calculator.GetOffsetWithLineOffset16(srcByteX));
                            bx += 16;
                            srcByteX += 16;
                        }

                        while (bx + 64 <= rowBytes)
                        {
                            byte* gobSrc = srcBase + src.Calculator.GetOffsetWithLineOffset64(srcByteX);
                            byte* curDst = dstRow + bx;
                            *(Vector128<byte>*)(curDst) = *(Vector128<byte>*)(gobSrc);
                            *(Vector128<byte>*)(curDst + 16) = *(Vector128<byte>*)(gobSrc + 32);
                            *(Vector128<byte>*)(curDst + 32) = *(Vector128<byte>*)(gobSrc + 256);
                            *(Vector128<byte>*)(curDst + 48) = *(Vector128<byte>*)(gobSrc + 288);
                            bx += 64;
                            srcByteX += 64;
                        }

                        while (bx + 16 <= rowBytes)
                        {
                            *(Vector128<byte>*)(dstRow + bx) = *(Vector128<byte>*)(srcBase + src.Calculator.GetOffsetWithLineOffset16(srcByteX));
                            bx += 16;
                            srcByteX += 16;
                        }

                        int tail = rowBytes - bx;
                        if (tail != 0)
                        {
                            byte* srcTail = srcBase + src.Calculator.GetOffsetWithLineOffset16(srcByteX);
                            byte* dstTail = dstRow + bx;
                            for (int i = 0; i < tail; i++)
                            {
                                dstTail[i] = srcTail[i];
                            }
                        }
                    }
                }
            }
        }

        /// <summary>
        /// Copies data from one texture to another, while performing layout conversion if necessary.
        /// </summary>
        /// <typeparam name="T">Pixel type</typeparam>
        /// <param name="dstSpan">Destination texture memory region</param>
        /// <param name="srcSpan">Source texture memory region</param>
        /// <param name="dst">Destination texture parameters</param>
        /// <param name="src">Source texture parameters</param>
        private unsafe void Copy<T>(Span<byte> dstSpan, ReadOnlySpan<byte> srcSpan, TextureParams dst, TextureParams src) where T : unmanaged'''

# --- 4. MultiFenceHolder.cs: atomic uint bitmask + stack [InlineArray(16)] ---

MF_USINGS_OLD = '''using Ryujinx.Common;
using Ryujinx.Common.Memory;
using Silk.NET.Vulkan;
using System;'''

MF_USINGS_NEW = '''using Ryujinx.Common;
using Silk.NET.Vulkan;
using System;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Threading;'''

MF_FIELDS_OLD = '''        public FenceHolder[] Fences { get; }
        private readonly BufferUsageBitmap _bufferUsageBitmap;'''

MF_FIELDS_NEW = '''        [InlineArray(CommandBufferPool.MaxCommandBuffers)]
        private struct FenceHolderStackBuffer
        {
            private FenceHolder _element0;
        }

        public FenceHolder[] Fences { get; }
        private readonly BufferUsageBitmap _bufferUsageBitmap;
        // RewindBox (adapt_buffer_array_handles_dma_simd_and_fence_mask): bitmask of populated Fences slots
        // (CommandBufferPool.MaxCommandBuffers == 16) for O(1) idle WaitForFences without ArrayPool rent.
        private uint _fenceMask;'''

MF_ADD_REMOVE_OLD = '''        public bool AddFence(int cbIndex, FenceHolder fence)
        {
            ref FenceHolder fenceRef = ref Fences[cbIndex];

            if (fenceRef == null)
            {
                fenceRef = fence;
                return true;
            }

            return false;
        }

        /// <summary>
        /// Removes a fence from the holder.
        /// </summary>
        /// <param name="cbIndex">Command buffer index of the command buffer that owns the fence</param>
        public void RemoveFence(int cbIndex)
        {
            Fences[cbIndex] = null;
        }'''

MF_ADD_REMOVE_NEW = '''        public bool AddFence(int cbIndex, FenceHolder fence)
        {
            ref FenceHolder fenceRef = ref Fences[cbIndex];

            if (fenceRef == null)
            {
                Volatile.Write(ref fenceRef, fence);
                Interlocked.Or(ref _fenceMask, 1u << cbIndex);
                return true;
            }

            return false;
        }

        /// <summary>
        /// Removes a fence from the holder.
        /// </summary>
        /// <param name="cbIndex">Command buffer index of the command buffer that owns the fence</param>
        public void RemoveFence(int cbIndex)
        {
            Volatile.Write(ref Fences[cbIndex], null);
            Interlocked.And(ref _fenceMask, ~(1u << cbIndex));
        }'''

MF_WAIT_OLD = '''        private bool WaitForFencesImpl(Vk api, Device device, int offset, int size, bool hasTimeout, ulong timeout)
        {
            using SpanOwner<FenceHolder> fenceHoldersOwner = SpanOwner<FenceHolder>.Rent(CommandBufferPool.MaxCommandBuffers);
            Span<FenceHolder> fenceHolders = fenceHoldersOwner.Span;

            int count = size != 0 ? GetOverlappingFences(fenceHolders, offset, size) : GetFences(fenceHolders);
            Span<Fence> fences = stackalloc Fence[count];

            int fenceCount = 0;

            for (int i = 0; i < fences.Length; i++)
            {
                if (!fenceHolders[i].KnownSignaled && fenceHolders[i].TryGet(out Fence fence))
                {
                    fences[fenceCount] = fence;

                    if (fenceCount < i)
                    {
                        fenceHolders[fenceCount] = fenceHolders[i];
                    }

                    fenceCount++;
                }
            }

            if (fenceCount == 0)
            {
                return true;
            }

            bool signaled = true;

            try
            {
                if (hasTimeout && timeout == 0)
                {
                    // RewindBox (adapt_fence_status): a check, not a wait: each fence's state, false at the first one
                    // not ready (what a zero-timeout vkWaitForFences of all of them answers).
                    for (int i = 0; i < fenceCount && signaled; i++)
                    {
                        signaled = fenceHolders[i].ReadStatusLocked();
                    }
                }
                else if (hasTimeout)
                {
                    signaled = FenceHelper.AllSignaled(api, device, fences[..fenceCount], timeout);
                }
                else
                {
                    FenceHelper.WaitAllIndefinitely(api, device, fences[..fenceCount]);
                }

                // Only a successful all-fence wait proves completion of every leased holder.
                if (signaled && (!hasTimeout || timeout != 0))
                {
                    for (int i = 0; i < fenceCount; i++)
                    {
                        fenceHolders[i].MarkSignaled();
                    }
                }
            }
            finally
            {
                for (int i = 0; i < fenceCount; i++)
                {
                    fenceHolders[i].PutLock();
                }
            }

            return signaled;
        }

        /// <summary>
        /// Gets fences to wait for.
        /// </summary>
        /// <param name="storage">Span to store fences in</param>
        /// <returns>Number of fences placed in storage</returns>
        private int GetFences(Span<FenceHolder> storage)
        {
            int count = 0;

            for (int i = 0; i < Fences.Length; i++)
            {
                FenceHolder fence = Fences[i];

                if (fence != null)
                {
                    storage[count++] = fence;
                }
            }

            return count;
        }

        /// <summary>
        /// Gets fences to wait for use of a given buffer region.
        /// </summary>
        /// <param name="storage">Span to store overlapping fences in</param>
        /// <param name="offset">Offset of the range</param>
        /// <param name="size">Size of the range in bytes</param>
        /// <returns>Number of fences for the specified region placed in storage</returns>
        private int GetOverlappingFences(Span<FenceHolder> storage, int offset, int size)
        {
            int count = 0;

            for (int i = 0; i < Fences.Length; i++)
            {
                FenceHolder fence = Fences[i];

                if (fence != null && _bufferUsageBitmap.OverlapsWith(i, offset, size))
                {
                    storage[count++] = fence;
                }
            }

            return count;
        }'''

MF_WAIT_NEW = '''        private bool WaitForFencesImpl(Vk api, Device device, int offset, int size, bool hasTimeout, ulong timeout)
        {
            uint mask = Volatile.Read(ref _fenceMask);
            if (mask == 0)
            {
                return true;
            }

            FenceHolderStackBuffer fenceHoldersBuffer = default;
            Span<FenceHolder> fenceHolders = fenceHoldersBuffer;
            Span<Fence> fences = stackalloc Fence[CommandBufferPool.MaxCommandBuffers];

            int fenceCount = 0;

            while (mask != 0)
            {
                int i = BitOperations.TrailingZeroCount(mask);
                mask &= mask - 1;

                FenceHolder fenceHolder = Volatile.Read(ref Fences[i]);

                if (fenceHolder != null &&
                    (size == 0 || _bufferUsageBitmap.OverlapsWith(i, offset, size)) &&
                    !fenceHolder.KnownSignaled &&
                    fenceHolder.TryGet(out Fence fence))
                {
                    fenceHolders[fenceCount] = fenceHolder;
                    fences[fenceCount] = fence;
                    fenceCount++;
                }
            }

            if (fenceCount == 0)
            {
                return true;
            }

            bool signaled = true;

            try
            {
                if (hasTimeout && timeout == 0)
                {
                    // RewindBox (adapt_fence_status): a check, not a wait: each fence's state, false at the first one
                    // not ready (what a zero-timeout vkWaitForFences of all of them answers).
                    for (int i = 0; i < fenceCount && signaled; i++)
                    {
                        signaled = fenceHolders[i].ReadStatusLocked();
                    }
                }
                else if (hasTimeout)
                {
                    signaled = FenceHelper.AllSignaled(api, device, fences[..fenceCount], timeout);
                }
                else
                {
                    FenceHelper.WaitAllIndefinitely(api, device, fences[..fenceCount]);
                }

                // Only a successful all-fence wait proves completion of every leased holder.
                if (signaled && (!hasTimeout || timeout != 0))
                {
                    for (int i = 0; i < fenceCount; i++)
                    {
                        fenceHolders[i].MarkSignaled();
                    }
                }
            }
            finally
            {
                for (int i = 0; i < fenceCount; i++)
                {
                    fenceHolders[i].PutLock();
                }
            }

            return signaled;
        }'''


def apply(source):
    for rel, expected in BASELINE.items():
        path = source / rel
        digest = hashlib.sha256(path.read_bytes()).hexdigest()
        assert digest == expected, f'{rel}: unexpected baseline {digest} != {expected}'

    array_cache = source / ARRAY_CACHE
    once(array_cache, AC_FIELDS_OLD, AC_FIELDS_NEW)
    once(array_cache, AC_METHODS_OLD, AC_METHODS_NEW)
    once(array_cache, AC_CALL_MATCH_OLD, AC_CALL_MATCH_NEW)
    once(array_cache, AC_CALL_UPDATE_OLD, AC_CALL_UPDATE_NEW)
    once(array_cache, AC_MARK_VALID_OLD, AC_MARK_VALID_NEW)

    offset_calc = source / OFFSET_CALC
    once(offset_calc, OC_METHOD_OLD, OC_METHOD_NEW)

    dma_class = source / DMA_CLASS
    once(dma_class, DMA_READ_OLD, DMA_READ_NEW)
    once(dma_class, DMA_DISPATCH_OLD, DMA_DISPATCH_NEW)
    once(dma_class, DMA_COPY_OLD, DMA_COPY_NEW)
    once(
        dma_class,
        '            _context.CreateHostSyncIfNeeded(Ryujinx.Graphics.Gpu.Synchronization.HostSyncFlags.Force);\n            _gpuReadBacks++;\n            _bufferReadBacks++;',
        '            // RewindBox (Segment 77 P0 #2): submit DMA buffer read-backs immediately (matching TryReadBackGpuRegion)\n            // so CPU read-back waits do not stall behind queued 3D render passes.\n            _context.CreateHostSyncIfNeeded(Ryujinx.Graphics.Gpu.Synchronization.HostSyncFlags.Force |\n                                            Ryujinx.Graphics.Gpu.Synchronization.HostSyncFlags.Strict);\n            _gpuReadBacks++;\n            _bufferReadBacks++;',
    )

    multi_fence = source / MULTI_FENCE
    once(multi_fence, MF_USINGS_OLD, MF_USINGS_NEW)
    once(multi_fence, MF_FIELDS_OLD, MF_FIELDS_NEW)
    once(multi_fence, MF_ADD_REMOVE_OLD, MF_ADD_REMOVE_NEW)
    once(multi_fence, MF_WAIT_OLD, MF_WAIT_NEW)

    return [array_cache, offset_calc, dma_class, multi_fence]
