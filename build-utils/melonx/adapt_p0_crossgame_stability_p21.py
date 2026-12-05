"""Phase 21 P0 cross-game stability & relaunch hardening: hoist all stackalloc buffers out of loops in ETC2Transcoder (BC2/BC3/BC7) and BC7Decoder (eliminating iOS 512 KiB ARM64 NativeAOT ThreadPool stack-overflow hazard on every Switch game loading BCn textures), reset [ThreadStatic] EncoderOrdering on command-buffer recycle (SignalCommandBufferChange) and renderer teardown (VulkanRenderer.Dispose), clear static TextureStorage.ModifiedRing and PromotionRing in VulkanRenderer.Dispose to prevent cross-session retention leaks, guard PipelineBase.SetTextureAndSampler cache against disposed or storage-less views, prevent TextureView lazy VkImageView creation after Dispose (which leaked VkImage+VkImageView across bindless/relaunch teardown) with null-safe ImageArray fallback, and make default(DescriptorSetCollection) report SetsCount == 0 and GetSets() == null."""
from __future__ import annotations

import hashlib

from adapt_session import once

BASELINE = {
    'src/Ryujinx.Graphics.Texture/ETC2Transcoder.cs': 'a0ab48e7a5fb6c7e5173cb35f030dd79fc03e0d815336e279066b5de43f9b13a',
    'src/Ryujinx.Graphics.Texture/BC7Decoder.cs': '2cf532b60b3e43f00b345ec36f44cb9ea24153ca8425e20f894e72ccb5753d29',
    'src/Ryujinx.Graphics.Vulkan/PipelineBase.cs': '9a75675be0a0a83bd9770a7c00ab77cd76ebfbccb3d5d9ec1a809bbdd15f4753',
    'src/Ryujinx.Graphics.Vulkan/VulkanRenderer.cs': '46906dfd8814dbbc17cede665c69b12b66ffa4985056e5482618a189bcaee86b',
    'src/Ryujinx.Graphics.Vulkan/DescriptorSetCollection.cs': 'fb0f0b0834a593c0fdf22b8106c4c96c27e9f2eee18863fcb9a0ed440fdcdb32',
    'src/Ryujinx.Graphics.Vulkan/TextureView.cs': '2f782e419598003969a0062cd815047549f8e1d1bd5aa83d64d29edf98013234',
    'src/Ryujinx.Graphics.Vulkan/ImageArray.cs': '16129f8a1017009ed2687e6a063d55c3f4c90f1ceae187a0e9ef8cc889769957',
}

PATCHES = {
    'src/Ryujinx.Graphics.Texture/ETC2Transcoder.cs': (
        (
            '        [MethodImpl(MethodImplOptions.AggressiveInlining)]\n'
            '        private static unsafe void DecodeBC23ColorPlanar(ulong colorBlock, int* pr, int* pg, int* pb)\n'
            '        {\n'
            '            uint c0 = (ushort)colorBlock;\n'
            '            uint c1 = (ushort)(colorBlock >> 16);\n'
            '            uint indices = (uint)(colorBlock >> 32);\n'
            '\n'
            '            int r0 = (int)((c0 >> 8) & 0xf8); r0 |= r0 >> 5;\n'
            '            int g0 = (int)((c0 >> 3) & 0xfc); g0 |= g0 >> 6;\n'
            '            int b0 = (int)((c0 & 0x1f) << 3); b0 |= b0 >> 5;\n'
            '\n'
            '            int r1 = (int)((c1 >> 8) & 0xf8); r1 |= r1 >> 5;\n'
            '            int g1 = (int)((c1 >> 3) & 0xfc); g1 |= g1 >> 6;\n'
            '            int b1 = (int)((c1 & 0x1f) << 3); b1 |= b1 >> 5;\n'
            '\n'
            '            int* palR = stackalloc int[4];\n'
            '            int* palG = stackalloc int[4];\n'
            '            int* palB = stackalloc int[4];\n',
            '        [MethodImpl(MethodImplOptions.AggressiveInlining)]\n'
            '        private static unsafe void DecodeBC23ColorPlanar(ulong colorBlock, int* pr, int* pg, int* pb, int* palR, int* palG, int* palB)\n'
            '        {\n'
            '            uint c0 = (ushort)colorBlock;\n'
            '            uint c1 = (ushort)(colorBlock >> 16);\n'
            '            uint indices = (uint)(colorBlock >> 32);\n'
            '\n'
            '            int r0 = (int)((c0 >> 8) & 0xf8); r0 |= r0 >> 5;\n'
            '            int g0 = (int)((c0 >> 3) & 0xfc); g0 |= g0 >> 6;\n'
            '            int b0 = (int)((c0 & 0x1f) << 3); b0 |= b0 >> 5;\n'
            '\n'
            '            int r1 = (int)((c1 >> 8) & 0xf8); r1 |= r1 >> 5;\n'
            '            int g1 = (int)((c1 >> 3) & 0xfc); g1 |= g1 >> 6;\n'
            '            int b1 = (int)((c1 & 0x1f) << 3); b1 |= b1 >> 5;\n',
        ),
        (
            '        [MethodImpl(MethodImplOptions.AggressiveInlining)]\n'
            '        private static unsafe void DecodeBC3AlphaPlanar(ulong alphaBlock, short* pa)\n'
            '        {\n'
            '            int a0 = (byte)alphaBlock;\n'
            '            int a1 = (byte)(alphaBlock >> 8);\n'
            '            ulong indices = alphaBlock >> 16;\n'
            '\n'
            '            short* pal = stackalloc short[8];\n',
            '        [MethodImpl(MethodImplOptions.AggressiveInlining)]\n'
            '        private static unsafe void DecodeBC3AlphaPlanar(ulong alphaBlock, short* pa, short* pal)\n'
            '        {\n'
            '            int a0 = (byte)alphaBlock;\n'
            '            int a1 = (byte)(alphaBlock >> 8);\n'
            '            ulong indices = alphaBlock >> 16;\n',
        ),
        (
            '        private static unsafe void TranscodeBC2Blocks(\n'
            '            ReadOnlySpan<byte> input, Span<byte> output,\n'
            '            int firstBlock, int blocksWide, int blocksPerSlice, int width, int height)\n'
            '        {\n'
            '            int* pr = stackalloc int[TexelsPerBlock];\n'
            '            int* pg = stackalloc int[TexelsPerBlock];\n'
            '            int* pb = stackalloc int[TexelsPerBlock];\n'
            '            short* pa = stackalloc short[TexelsPerBlock];\n',
            '        private static unsafe void TranscodeBC2Blocks(\n'
            '            ReadOnlySpan<byte> input, Span<byte> output,\n'
            '            int firstBlock, int blocksWide, int blocksPerSlice, int width, int height)\n'
            '        {\n'
            '            int* pr = stackalloc int[TexelsPerBlock];\n'
            '            int* pg = stackalloc int[TexelsPerBlock];\n'
            '            int* pb = stackalloc int[TexelsPerBlock];\n'
            '            short* pa = stackalloc short[TexelsPerBlock];\n'
            '            int* palR = stackalloc int[4];\n'
            '            int* palG = stackalloc int[4];\n'
            '            int* palB = stackalloc int[4];\n',
        ),
        (
            '                        DecodeBC23ColorPlanar(colorIn, pr, pg, pb);\n'
            '                        colorOut = ETC2BlockEncoder.EncodeRgbBlockVectors(\n'
            '                            Vector128.Load(pr), Vector128.Load(pr + 4), Vector128.Load(pr + 8), Vector128.Load(pr + 12),\n'
            '                            Vector128.Load(pg), Vector128.Load(pg + 4), Vector128.Load(pg + 8), Vector128.Load(pg + 12),\n'
            '                            Vector128.Load(pb), Vector128.Load(pb + 4), Vector128.Load(pb + 8), Vector128.Load(pb + 12),\n'
            '                            allowIndividual: true);\n'
            '                        prevColorIn = colorIn;\n'
            '                        prevColorOut = colorOut;\n'
            '                    }\n'
            '\n'
            '                    Unsafe.Add(ref outRef, idx) = alphaOut;\n'
            '                    Unsafe.Add(ref outRef, idx + 1) = colorOut;\n'
            '                }\n'
            '\n'
            '                return;\n'
            '            }\n'
            '\n'
            '            int* rR = stackalloc int[TexelsPerBlock];\n'
            '            int* rG = stackalloc int[TexelsPerBlock];\n'
            '            int* rB = stackalloc int[TexelsPerBlock];\n'
            '            short* rA = stackalloc short[TexelsPerBlock];\n'
            '\n'
            '            for (int i = 0; i < numBlocks; i++)\n'
            '            {\n'
            '                int idx = i * 2;\n'
            '                DecodeBC2AlphaPlanar(Unsafe.Add(ref inRef, idx), pa);\n'
            '                DecodeBC23ColorPlanar(Unsafe.Add(ref inRef, idx + 1), pr, pg, pb);\n',
            '                        DecodeBC23ColorPlanar(colorIn, pr, pg, pb, palR, palG, palB);\n'
            '                        colorOut = ETC2BlockEncoder.EncodeRgbBlockVectors(\n'
            '                            Vector128.Load(pr), Vector128.Load(pr + 4), Vector128.Load(pr + 8), Vector128.Load(pr + 12),\n'
            '                            Vector128.Load(pg), Vector128.Load(pg + 4), Vector128.Load(pg + 8), Vector128.Load(pg + 12),\n'
            '                            Vector128.Load(pb), Vector128.Load(pb + 4), Vector128.Load(pb + 8), Vector128.Load(pb + 12),\n'
            '                            allowIndividual: true);\n'
            '                        prevColorIn = colorIn;\n'
            '                        prevColorOut = colorOut;\n'
            '                    }\n'
            '\n'
            '                    Unsafe.Add(ref outRef, idx) = alphaOut;\n'
            '                    Unsafe.Add(ref outRef, idx + 1) = colorOut;\n'
            '                }\n'
            '\n'
            '                return;\n'
            '            }\n'
            '\n'
            '            int* rR = stackalloc int[TexelsPerBlock];\n'
            '            int* rG = stackalloc int[TexelsPerBlock];\n'
            '            int* rB = stackalloc int[TexelsPerBlock];\n'
            '            short* rA = stackalloc short[TexelsPerBlock];\n'
            '\n'
            '            for (int i = 0; i < numBlocks; i++)\n'
            '            {\n'
            '                int idx = i * 2;\n'
            '                DecodeBC2AlphaPlanar(Unsafe.Add(ref inRef, idx), pa);\n'
            '                DecodeBC23ColorPlanar(Unsafe.Add(ref inRef, idx + 1), pr, pg, pb, palR, palG, palB);\n',
        ),
        (
            '        private static unsafe void TranscodeBC3Blocks(\n'
            '            ReadOnlySpan<byte> input, Span<byte> output,\n'
            '            int firstBlock, int blocksWide, int blocksPerSlice, int width, int height)\n'
            '        {\n'
            '            int* pr = stackalloc int[TexelsPerBlock];\n'
            '            int* pg = stackalloc int[TexelsPerBlock];\n'
            '            int* pb = stackalloc int[TexelsPerBlock];\n'
            '            short* pa = stackalloc short[TexelsPerBlock];\n',
            '        private static unsafe void TranscodeBC3Blocks(\n'
            '            ReadOnlySpan<byte> input, Span<byte> output,\n'
            '            int firstBlock, int blocksWide, int blocksPerSlice, int width, int height)\n'
            '        {\n'
            '            int* pr = stackalloc int[TexelsPerBlock];\n'
            '            int* pg = stackalloc int[TexelsPerBlock];\n'
            '            int* pb = stackalloc int[TexelsPerBlock];\n'
            '            short* pa = stackalloc short[TexelsPerBlock];\n'
            '            int* palR = stackalloc int[4];\n'
            '            int* palG = stackalloc int[4];\n'
            '            int* palB = stackalloc int[4];\n'
            '            short* palA = stackalloc short[8];\n',
        ),
        (
            '                        DecodeBC3AlphaPlanar(alphaIn, pa);\n'
            '                        alphaOut = ETC2BlockEncoder.EncodeAlphaBlockVectors(\n'
            '                            Vector128.Load(pa), Vector128.Load(pa + 8));\n'
            '                        prevAlphaIn = alphaIn;\n'
            '                        prevAlphaOut = alphaOut;\n'
            '                    }\n'
            '\n'
            '                    ulong colorOut;\n'
            '                    if (i != 0 && colorIn == prevColorIn)\n'
            '                    {\n'
            '                        colorOut = prevColorOut;\n'
            '                    }\n'
            '                    else\n'
            '                    {\n'
            '                        DecodeBC23ColorPlanar(colorIn, pr, pg, pb);\n'
            '                        colorOut = ETC2BlockEncoder.EncodeRgbBlockVectors(\n'
            '                            Vector128.Load(pr), Vector128.Load(pr + 4), Vector128.Load(pr + 8), Vector128.Load(pr + 12),\n'
            '                            Vector128.Load(pg), Vector128.Load(pg + 4), Vector128.Load(pg + 8), Vector128.Load(pg + 12),\n'
            '                            Vector128.Load(pb), Vector128.Load(pb + 4), Vector128.Load(pb + 8), Vector128.Load(pb + 12),\n'
            '                            allowIndividual: true);\n'
            '                        prevColorIn = colorIn;\n'
            '                        prevColorOut = colorOut;\n'
            '                    }\n'
            '\n'
            '                    Unsafe.Add(ref outRef, idx) = alphaOut;\n'
            '                    Unsafe.Add(ref outRef, idx + 1) = colorOut;\n'
            '                }\n'
            '\n'
            '                return;\n'
            '            }\n'
            '\n'
            '            int* rR = stackalloc int[TexelsPerBlock];\n'
            '            int* rG = stackalloc int[TexelsPerBlock];\n'
            '            int* rB = stackalloc int[TexelsPerBlock];\n'
            '            short* rA = stackalloc short[TexelsPerBlock];\n'
            '\n'
            '            for (int i = 0; i < numBlocks; i++)\n'
            '            {\n'
            '                int idx = i * 2;\n'
            '                DecodeBC3AlphaPlanar(Unsafe.Add(ref inRef, idx), pa);\n'
            '                DecodeBC23ColorPlanar(Unsafe.Add(ref inRef, idx + 1), pr, pg, pb);\n',
            '                        DecodeBC3AlphaPlanar(alphaIn, pa, palA);\n'
            '                        alphaOut = ETC2BlockEncoder.EncodeAlphaBlockVectors(\n'
            '                            Vector128.Load(pa), Vector128.Load(pa + 8));\n'
            '                        prevAlphaIn = alphaIn;\n'
            '                        prevAlphaOut = alphaOut;\n'
            '                    }\n'
            '\n'
            '                    ulong colorOut;\n'
            '                    if (i != 0 && colorIn == prevColorIn)\n'
            '                    {\n'
            '                        colorOut = prevColorOut;\n'
            '                    }\n'
            '                    else\n'
            '                    {\n'
            '                        DecodeBC23ColorPlanar(colorIn, pr, pg, pb, palR, palG, palB);\n'
            '                        colorOut = ETC2BlockEncoder.EncodeRgbBlockVectors(\n'
            '                            Vector128.Load(pr), Vector128.Load(pr + 4), Vector128.Load(pr + 8), Vector128.Load(pr + 12),\n'
            '                            Vector128.Load(pg), Vector128.Load(pg + 4), Vector128.Load(pg + 8), Vector128.Load(pg + 12),\n'
            '                            Vector128.Load(pb), Vector128.Load(pb + 4), Vector128.Load(pb + 8), Vector128.Load(pb + 12),\n'
            '                            allowIndividual: true);\n'
            '                        prevColorIn = colorIn;\n'
            '                        prevColorOut = colorOut;\n'
            '                    }\n'
            '\n'
            '                    Unsafe.Add(ref outRef, idx) = alphaOut;\n'
            '                    Unsafe.Add(ref outRef, idx + 1) = colorOut;\n'
            '                }\n'
            '\n'
            '                return;\n'
            '            }\n'
            '\n'
            '            int* rR = stackalloc int[TexelsPerBlock];\n'
            '            int* rG = stackalloc int[TexelsPerBlock];\n'
            '            int* rB = stackalloc int[TexelsPerBlock];\n'
            '            short* rA = stackalloc short[TexelsPerBlock];\n'
            '\n'
            '            for (int i = 0; i < numBlocks; i++)\n'
            '            {\n'
            '                int idx = i * 2;\n'
            '                DecodeBC3AlphaPlanar(Unsafe.Add(ref inRef, idx), pa, palA);\n'
            '                DecodeBC23ColorPlanar(Unsafe.Add(ref inRef, idx + 1), pr, pg, pb, palR, palG, palB);\n',
        ),
        (
            '        private static unsafe void TranscodeBC7Blocks(\n'
            '            ReadOnlySpan<byte> input, Span<byte> output,\n'
            '            int firstBlock, int blocksWide, int blocksPerSlice, int width, int height)\n'
            '        {\n'
            '            int* pr = stackalloc int[TexelsPerBlock];\n'
            '            int* pg = stackalloc int[TexelsPerBlock];\n'
            '            int* pb = stackalloc int[TexelsPerBlock];\n'
            '            short* pa = stackalloc short[TexelsPerBlock];\n',
            '        private static unsafe void TranscodeBC7Blocks(\n'
            '            ReadOnlySpan<byte> input, Span<byte> output,\n'
            '            int firstBlock, int blocksWide, int blocksPerSlice, int width, int height)\n'
            '        {\n'
            '            int* pr = stackalloc int[TexelsPerBlock];\n'
            '            int* pg = stackalloc int[TexelsPerBlock];\n'
            '            int* pb = stackalloc int[TexelsPerBlock];\n'
            '            short* pa = stackalloc short[TexelsPerBlock];\n'
            '            int* epR = stackalloc int[6];\n'
            '            int* epG = stackalloc int[6];\n'
            '            int* epB = stackalloc int[6];\n'
            '            int* epA = stackalloc int[6];\n'
            '            byte* colorIndices = stackalloc byte[16];\n'
            '            byte* alphaIndices = stackalloc byte[16];\n',
        ),
        (
            '                    if (!BC7Decoder.DecodeBlock4x4Planar(in blk, pr, pg, pb, pa))\n',
            '                    if (!BC7Decoder.DecodeBlock4x4Planar(in blk, pr, pg, pb, pa, epR, epG, epB, epA, colorIndices, alphaIndices))\n',
        ),
        (
            '                if (!BC7Decoder.DecodeBlock4x4Planar(in blk, pr, pg, pb, pa))\n',
            '                if (!BC7Decoder.DecodeBlock4x4Planar(in blk, pr, pg, pb, pa, epR, epG, epB, epA, colorIndices, alphaIndices))\n',
        ),
    ),
    'src/Ryujinx.Graphics.Texture/BC7Decoder.cs': (
        (
            '        public static void Decode(Span<byte> output, ReadOnlySpan<byte> data, int width, int height)\n'
            '        {\n'
            '            if (width == 4 && height == 4)\n'
            '            {\n'
            '                DecodeBlock4x4(output, data);\n'
            '                return;\n'
            '            }\n'
            '\n'
            '            if (width <= 0 || height <= 0)\n'
            '            {\n'
            '                return;\n'
            '            }\n'
            '\n'
            '            ReadOnlySpan<Block> blocks = MemoryMarshal.Cast<byte, Block>(data);\n'
            '            Span<uint> output32 = MemoryMarshal.Cast<byte, uint>(output);\n'
            '\n'
            '            int wInBlocks = (width + 3) / 4;\n'
            '            int hInBlocks = (height + 3) / 4;\n'
            '\n'
            '            if ((long)blocks.Length < (long)wInBlocks * hInBlocks || (long)output32.Length < (long)width * height)\n'
            '            {\n'
            '                throw new ArgumentException("BC7 decode buffer is smaller than the specified texture dimensions.");\n'
            '            }\n'
            '\n'
            '            ref Block blocksRef = ref MemoryMarshal.GetReference(blocks);\n'
            '            ref uint outRef = ref MemoryMarshal.GetReference(output32);\n'
            '\n'
            '            for (int y = 0; y < hInBlocks; y++)\n'
            '            {\n'
            '                int y2 = y * 4;\n'
            '                int bh = Math.Min(4, height - y2);\n'
            '                int rowBlockBase = y * wInBlocks;\n'
            '                int rowPixelBase = y2 * width;\n'
            '\n'
            '                for (int x = 0; x < wInBlocks; x++)\n'
            '                {\n'
            '                    int x2 = x * 4;\n'
            '                    int bw = Math.Min(4, width - x2);\n'
            '\n'
            '                    DecodeBlock(\n'
            '                        in Unsafe.Add(ref blocksRef, rowBlockBase + x),\n'
            '                        ref Unsafe.Add(ref outRef, rowPixelBase + x2),\n'
            '                        bw,\n'
            '                        bh,\n'
            '                        width);\n'
            '                }\n'
            '            }\n'
            '        }\n'
            '\n'
            '        [MethodImpl(MethodImplOptions.AggressiveInlining)]\n'
            '        internal static void DecodeBlock4x4(Span<byte> output, ReadOnlySpan<byte> data)\n'
            '        {\n'
            '            if (data.Length < 16 || output.Length < 64)\n'
            '            {\n'
            '                throw new ArgumentException("BC7 4x4 decode requires at least 16 input bytes and 64 output bytes.");\n'
            '            }\n'
            '\n'
            '            ref Block block = ref Unsafe.As<byte, Block>(ref MemoryMarshal.GetReference(data));\n'
            '            ref uint outRef = ref Unsafe.As<byte, uint>(ref MemoryMarshal.GetReference(output));\n'
            '            DecodeBlock(in block, ref outRef, 4, 4, 4);\n'
            '        }\n'
            '\n'
            '        /// <summary>\n'
            '        /// Decodes a single 4x4 BC7 block directly into planar RGB (int[16]) and Alpha (short[16])\n'
            '        /// buffers in L1/stack for zero-copy ETC2 transcoding. Returns false if the block is invalid mode 8 (all-zero).\n'
            '        /// </summary>\n'
            '        internal static unsafe bool DecodeBlock4x4Planar(in Block block, int* pr, int* pg, int* pb, short* pa)\n',
            '        public static unsafe void Decode(Span<byte> output, ReadOnlySpan<byte> data, int width, int height)\n'
            '        {\n'
            '            if (width == 4 && height == 4)\n'
            '            {\n'
            '                DecodeBlock4x4(output, data);\n'
            '                return;\n'
            '            }\n'
            '\n'
            '            if (width <= 0 || height <= 0)\n'
            '            {\n'
            '                return;\n'
            '            }\n'
            '\n'
            '            ReadOnlySpan<Block> blocks = MemoryMarshal.Cast<byte, Block>(data);\n'
            '            Span<uint> output32 = MemoryMarshal.Cast<byte, uint>(output);\n'
            '\n'
            '            int wInBlocks = (width + 3) / 4;\n'
            '            int hInBlocks = (height + 3) / 4;\n'
            '\n'
            '            if ((long)blocks.Length < (long)wInBlocks * hInBlocks || (long)output32.Length < (long)width * height)\n'
            '            {\n'
            '                throw new ArgumentException("BC7 decode buffer is smaller than the specified texture dimensions.");\n'
            '            }\n'
            '\n'
            '            int* epR = stackalloc int[6];\n'
            '            int* epG = stackalloc int[6];\n'
            '            int* epB = stackalloc int[6];\n'
            '            int* epA = stackalloc int[6];\n'
            '            byte* colorIndices = stackalloc byte[16];\n'
            '            byte* alphaIndices = stackalloc byte[16];\n'
            '\n'
            '            ref Block blocksRef = ref MemoryMarshal.GetReference(blocks);\n'
            '            ref uint outRef = ref MemoryMarshal.GetReference(output32);\n'
            '\n'
            '            for (int y = 0; y < hInBlocks; y++)\n'
            '            {\n'
            '                int y2 = y * 4;\n'
            '                int bh = Math.Min(4, height - y2);\n'
            '                int rowBlockBase = y * wInBlocks;\n'
            '                int rowPixelBase = y2 * width;\n'
            '\n'
            '                for (int x = 0; x < wInBlocks; x++)\n'
            '                {\n'
            '                    int x2 = x * 4;\n'
            '                    int bw = Math.Min(4, width - x2);\n'
            '\n'
            '                    DecodeBlock(\n'
            '                        in Unsafe.Add(ref blocksRef, rowBlockBase + x),\n'
            '                        ref Unsafe.Add(ref outRef, rowPixelBase + x2),\n'
            '                        bw,\n'
            '                        bh,\n'
            '                        width,\n'
            '                        epR, epG, epB, epA, colorIndices, alphaIndices);\n'
            '                }\n'
            '            }\n'
            '        }\n'
            '\n'
            '        [MethodImpl(MethodImplOptions.AggressiveInlining)]\n'
            '        internal static unsafe void DecodeBlock4x4(Span<byte> output, ReadOnlySpan<byte> data)\n'
            '        {\n'
            '            if (data.Length < 16 || output.Length < 64)\n'
            '            {\n'
            '                throw new ArgumentException("BC7 4x4 decode requires at least 16 input bytes and 64 output bytes.");\n'
            '            }\n'
            '\n'
            '            int* epR = stackalloc int[6];\n'
            '            int* epG = stackalloc int[6];\n'
            '            int* epB = stackalloc int[6];\n'
            '            int* epA = stackalloc int[6];\n'
            '            byte* colorIndices = stackalloc byte[16];\n'
            '            byte* alphaIndices = stackalloc byte[16];\n'
            '\n'
            '            ref Block block = ref Unsafe.As<byte, Block>(ref MemoryMarshal.GetReference(data));\n'
            '            ref uint outRef = ref Unsafe.As<byte, uint>(ref MemoryMarshal.GetReference(output));\n'
            '            DecodeBlock(in block, ref outRef, 4, 4, 4, epR, epG, epB, epA, colorIndices, alphaIndices);\n'
            '        }\n'
            '\n'
            '        /// <summary>\n'
            '        /// Decodes a single 4x4 BC7 block directly into planar RGB (int[16]) and Alpha (short[16])\n'
            '        /// buffers in L1/stack for zero-copy ETC2 transcoding. Returns false if the block is invalid mode 8 (all-zero).\n'
            '        /// </summary>\n'
            '        internal static unsafe bool DecodeBlock4x4Planar(\n'
            '            in Block block, int* pr, int* pg, int* pb, short* pa,\n'
            '            int* epR, int* epG, int* epB, int* epA, byte* colorIndices, byte* alphaIndices)\n',
        ),
        (
            '            int colorDepth = modeInfo.ColorDepth;\n'
            '            int alphaDepth = modeInfo.AlphaDepth;\n'
            '            int pBits = modeInfo.PBits;\n'
            '\n'
            '            int* epR = stackalloc int[6];\n'
            '            int* epG = stackalloc int[6];\n'
            '            int* epB = stackalloc int[6];\n'
            '            int* epA = stackalloc int[6];\n'
            '\n'
            '            for (int i = 0; i < endPointCount; i++) epR[i] = ReadBits(ref lo, ref hi, colorDepth);\n',
            '            int colorDepth = modeInfo.ColorDepth;\n'
            '            int alphaDepth = modeInfo.AlphaDepth;\n'
            '            int pBits = modeInfo.PBits;\n'
            '\n'
            '            for (int i = 0; i < endPointCount; i++) epR[i] = ReadBits(ref lo, ref hi, colorDepth);\n',
        ),
        (
            '            int colorIdxBits = modeInfo.ColorIndexBitCount;\n'
            '            int alphaIdxBits = modeInfo.AlphaIndexBitCount;\n'
            '\n'
            '            byte* colorIndices = stackalloc byte[16];\n'
            '            byte* alphaIndices = stackalloc byte[16];\n'
            '\n'
            '            if (subsetCount == 1)\n'
            '            {\n'
            '                colorIndices[0] = (byte)ReadBits(ref lo, ref hi, colorIdxBits - 1);\n',
            '            int colorIdxBits = modeInfo.ColorIndexBitCount;\n'
            '            int alphaIdxBits = modeInfo.AlphaIndexBitCount;\n'
            '\n'
            '            if (subsetCount == 1)\n'
            '            {\n'
            '                colorIndices[0] = (byte)ReadBits(ref lo, ref hi, colorIdxBits - 1);\n',
        ),
        (
            '        private static unsafe void DecodeBlock(in Block block, ref uint outRef, int w, int h, int width)\n',
            '        private static unsafe void DecodeBlock(\n'
            '            in Block block, ref uint outRef, int w, int h, int width,\n'
            '            int* epR, int* epG, int* epB, int* epA, byte* colorIndices, byte* alphaIndices)\n',
        ),
        (
            '            int colorDepth = modeInfo.ColorDepth;\n'
            '            int alphaDepth = modeInfo.AlphaDepth;\n'
            '            int pBits = modeInfo.PBits;\n'
            '\n'
            '            int* epR = stackalloc int[6];\n'
            '            int* epG = stackalloc int[6];\n'
            '            int* epB = stackalloc int[6];\n'
            '            int* epA = stackalloc int[6];\n'
            '\n'
            '            for (int i = 0; i < endPointCount; i++)\n'
            '            {\n'
            '                epR[i] = ReadBits(ref lo, ref hi, colorDepth);\n',
            '            int colorDepth = modeInfo.ColorDepth;\n'
            '            int alphaDepth = modeInfo.AlphaDepth;\n'
            '            int pBits = modeInfo.PBits;\n'
            '\n'
            '            for (int i = 0; i < endPointCount; i++)\n'
            '            {\n'
            '                epR[i] = ReadBits(ref lo, ref hi, colorDepth);\n',
        ),
        (
            '            int colorIdxBits = modeInfo.ColorIndexBitCount;\n'
            '            int alphaIdxBits = modeInfo.AlphaIndexBitCount;\n'
            '\n'
            '            byte* colorIndices = stackalloc byte[16];\n'
            '            byte* alphaIndices = stackalloc byte[16];\n'
            '\n'
            '            if (subsetCount == 1)\n'
            '            {\n'
            '                // Modes 4, 5, 6: single subset, fix-up index is always 0.\n',
            '            int colorIdxBits = modeInfo.ColorIndexBitCount;\n'
            '            int alphaIdxBits = modeInfo.AlphaIndexBitCount;\n'
            '\n'
            '            if (subsetCount == 1)\n'
            '            {\n'
            '                // Modes 4, 5, 6: single subset, fix-up index is always 0.\n',
        ),
    ),
    'src/Ryujinx.Graphics.Vulkan/PipelineBase.cs': (
        (
            '        private static void Bind(nint commandBuffer)\n'
            '        {\n'
            '            if (_commandBuffer != commandBuffer)\n'
            '            {\n'
            '                _commandBuffer = commandBuffer;\n'
            '                _renderSinceDispatch = false;\n'
            '                _dispatchSinceRender = false;\n'
            '                _orderedAfterRender = PipelineStageFlags.None;\n'
            '                _orderedAfterDispatch = PipelineStageFlags.None;\n'
            '            }\n'
            '        }\n',
            '        private static void Bind(nint commandBuffer)\n'
            '        {\n'
            '            if (_commandBuffer != commandBuffer)\n'
            '            {\n'
            '                _commandBuffer = commandBuffer;\n'
            '                _renderSinceDispatch = false;\n'
            '                _dispatchSinceRender = false;\n'
            '                _orderedAfterRender = PipelineStageFlags.None;\n'
            '                _orderedAfterDispatch = PipelineStageFlags.None;\n'
            '            }\n'
            '        }\n'
            '\n'
            '        internal static void Reset()\n'
            '        {\n'
            '            _commandBuffer = 0;\n'
            '            _renderSinceDispatch = false;\n'
            '            _dispatchSinceRender = false;\n'
            '            _orderedAfterRender = PipelineStageFlags.None;\n'
            '            _orderedAfterDispatch = PipelineStageFlags.None;\n'
            '        }\n',
        ),
        (
            '        public void SetTextureAndSampler(ShaderStage stage, int binding, ITexture texture, ISampler sampler)\n'
            '        {\n'
            '            CachedTexBind[] cache = UseComputeResourceBank() ? _cachedTexturesComp : _cachedTexturesGfx;\n'
            '            if ((uint)binding < (uint)cache.Length)\n'
            '            {\n'
            '                if (texture is TextureView view)\n',
            '        public void SetTextureAndSampler(ShaderStage stage, int binding, ITexture texture, ISampler sampler)\n'
            '        {\n'
            '            CachedTexBind[] cache = UseComputeResourceBank() ? _cachedTexturesComp : _cachedTexturesGfx;\n'
            '            if ((uint)binding < (uint)cache.Length)\n'
            '            {\n'
            '                if (texture is TextureView { Valid: true, Storage: not null } view)\n',
        ),
        (
            '        protected void SignalCommandBufferChange()\n'
            '        {\n'
            '            _needsIndexBufferRebind = true;\n'
            '            _needsTransformFeedbackBuffersRebind = true;\n'
            '            _vertexBuffersDirty = ulong.MaxValue >> (64 - _vertexBuffers.Length);\n'
            '            InvalidateBindCaches();\n',
            '        protected void SignalCommandBufferChange()\n'
            '        {\n'
            '            EncoderOrdering.Reset();\n'
            '            _needsIndexBufferRebind = true;\n'
            '            _needsTransformFeedbackBuffersRebind = true;\n'
            '            _vertexBuffersDirty = ulong.MaxValue >> (64 - _vertexBuffers.Length);\n'
            '            InvalidateBindCaches();\n',
        ),
    ),
    'src/Ryujinx.Graphics.Vulkan/VulkanRenderer.cs': (
        (
            '            _presentationStorages.Clear();\n'
            '\n'
            '            foreach (ITexture texture in Textures)\n',
            '            _presentationStorages.Clear();\n'
            '            EncoderOrdering.Reset();\n'
            '            Array.Clear(TextureStorage.ModifiedRing);\n'
            '            Array.Clear(TextureStorage.PromotionRing);\n'
            '\n'
            '            foreach (ITexture texture in Textures)\n',
        ),
    ),
    'src/Ryujinx.Graphics.Vulkan/DescriptorSetCollection.cs': (
        (
            '        public readonly int SetsCount => _descriptorSets != null ? _descriptorSets.Length : 1;\n',
            '        public readonly int SetsCount => _descriptorSets != null ? _descriptorSets.Length : (_singleSet.Handle != 0 ? 1 : 0);\n',
        ),
        (
            '        public readonly DescriptorSet[] GetSets()\n'
            '        {\n'
            '            return _descriptorSets ?? new[] { _singleSet };\n'
            '        }\n',
            '        public readonly DescriptorSet[] GetSets()\n'
            '        {\n'
            '            return _descriptorSets ?? (_singleSet.Handle != 0 ? new[] { _singleSet } : null);\n'
            '        }\n',
        ),
    ),
    'src/Ryujinx.Graphics.Vulkan/TextureView.cs': (
        (
            '        private Auto<DisposableImageView> CreateLazySampledImageView()\n'
            '        {\n'
            '            TextureCreateInfo info = Info;\n',
            '        private Auto<DisposableImageView> CreateLazySampledImageView()\n'
            '        {\n'
            '            if (!Valid)\n'
            '            {\n'
            '                return null;\n'
            '            }\n'
            '\n'
            '            TextureCreateInfo info = Info;\n',
        ),
        (
            '        private Auto<DisposableImageView> GetOrCreateDrawImageView()\n'
            '        {\n'
            '            ExtraViews extra = EnsureExtraViews();\n'
            '            Auto<DisposableImageView> existing = Volatile.Read(ref extra.ImageViewDraw);\n'
            '            if (existing != null)\n'
            '            {\n'
            '                return existing;\n'
            '            }\n'
            '\n'
            '            TextureCreateInfo info = Info;\n',
            '        private Auto<DisposableImageView> GetOrCreateDrawImageView()\n'
            '        {\n'
            '            ExtraViews extra = EnsureExtraViews();\n'
            '            Auto<DisposableImageView> existing = Volatile.Read(ref extra.ImageViewDraw);\n'
            '            if (existing != null)\n'
            '            {\n'
            '                return existing;\n'
            '            }\n'
            '\n'
            '            if (!Valid)\n'
            '            {\n'
            '                return null;\n'
            '            }\n'
            '\n'
            '            TextureCreateInfo info = Info;\n',
        ),
        (
            '        private Auto<DisposableImageView> CreateLazyIdentityImageView()\n'
            '        {\n'
            '            ExtraViews extra = EnsureExtraViews();\n'
            '            Auto<DisposableImageView> existing = Volatile.Read(ref extra.ImageViewIdentity);\n'
            '            if (existing != null)\n'
            '            {\n'
            '                return existing;\n'
            '            }\n'
            '\n'
            '            TextureCreateInfo info = Info;\n',
            '        private Auto<DisposableImageView> CreateLazyIdentityImageView()\n'
            '        {\n'
            '            ExtraViews extra = EnsureExtraViews();\n'
            '            Auto<DisposableImageView> existing = Volatile.Read(ref extra.ImageViewIdentity);\n'
            '            if (existing != null)\n'
            '            {\n'
            '                return existing;\n'
            '            }\n'
            '\n'
            '            if (!Valid)\n'
            '            {\n'
            '                return null;\n'
            '            }\n'
            '\n'
            '            TextureCreateInfo info = Info;\n',
        ),
        (
            '        private Auto<DisposableImageView> CreateLazy2dArrayImageView()\n'
            '        {\n'
            '            ExtraViews extra = EnsureExtraViews();\n'
            '            Auto<DisposableImageView> existing = Volatile.Read(ref extra.ImageView2dArray);\n'
            '            if (existing != null)\n'
            '            {\n'
            '                return existing;\n'
            '            }\n'
            '\n'
            '            TextureCreateInfo info = Info;\n',
            '        private Auto<DisposableImageView> CreateLazy2dArrayImageView()\n'
            '        {\n'
            '            ExtraViews extra = EnsureExtraViews();\n'
            '            Auto<DisposableImageView> existing = Volatile.Read(ref extra.ImageView2dArray);\n'
            '            if (existing != null)\n'
            '            {\n'
            '                return existing;\n'
            '            }\n'
            '\n'
            '            if (!Valid)\n'
            '            {\n'
            '                return null;\n'
            '            }\n'
            '\n'
            '            TextureCreateInfo info = Info;\n',
        ),
    ),
    'src/Ryujinx.Graphics.Vulkan/ImageArray.cs': (
        (
            '                    ImageView iv = view?.GetIdentityImageView().Get(cbs).Value ?? default;\n',
            '                    ImageView iv = view?.GetIdentityImageView()?.Get(cbs).Value ?? default;\n',
        ),
        (
            '                texture.ImageView = view?.GetIdentityImageView().Get(cbs).Value ?? default;\n',
            '                texture.ImageView = view?.GetIdentityImageView()?.Get(cbs).Value ?? default;\n',
        ),
    ),
}


def apply(source):
    for rel, digest in BASELINE.items():
        actual = hashlib.sha256((source / rel).read_bytes()).hexdigest()
        assert actual == digest, (rel, actual, digest)
    touched = []
    for rel, pairs in PATCHES.items():
        path = source / rel
        for old, new in pairs:
            once(path, old, new)
        touched.append(path)
    return touched
