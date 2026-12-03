"""Phase 17 (exp10 + exp12 + review): Audio MixContext zero-alloc in-place uint insertion sort + MultiTapBiquadFilterCommand array reuse, Syscall KMemoryInfo.Pool.Release + Logger.Warning null fast-exit, and HLE Fs IFile/IStorage 64 KiB SOH ArrayPool chunked I/O with bounds and error parity.

Evidence: IPA 876 Hogwarts Legacy (iPhone 16 Pro Max, Core 39713cdd2) + Phase 17 AutoResearch proxy loop
(docs/evidence/melonx-phase17-autoresearch.tsv, post-review 5x seed 876 + holdouts 12430/99999, 12/12 adv tests).
Rollback: drop this adapter from prepare_embedded.py, test/melonx_adapter_control.py, and dma-core-plan.json.
Not measured on an iPhone. Fail closed on drift.
"""
import hashlib
from adapt_session import once

BASELINE = {
    'src/Ryujinx.Audio/Renderer/Server/Mix/MixContext.cs': '72cd627f0dfb6866e7fb776475cf5309c9e58ad86463bce5455aae694a3a0bcb',
    'src/Ryujinx.Audio/Renderer/Dsp/Command/MultiTapBiquadFilterCommand.cs': 'df3232eb713209a3b698781c2fb9785335a3f060f280dafac937b3ae8705f758',
    'src/Ryujinx.HLE/HOS/Kernel/SupervisorCall/Syscall.cs': '4fa98c89f863ff2bb6b9e906b0b85f37530449bed653df5d40ba7444a3e70abc',
    'src/Ryujinx.HLE/HOS/Services/Fs/FileSystemProxy/IFile.cs': '29546928df1d4b3217c0b9794a444e7f6b563af525d0910d89893ce7c8ce3a1b',
    'src/Ryujinx.HLE/HOS/Services/Fs/FileSystemProxy/IStorage.cs': 'fc0adb4f64ba2d315035de7bdd4ce281b10390428f4481e225b724521b8cab4b',
}

PATCHES = {
    'src/Ryujinx.Audio/Renderer/Server/Mix/MixContext.cs': (
        ('            UpdateDistancesFromFinalMix();\n\n            int[] sortedMixesTemp = _sortedMixes[..(int)GetCount()].ToArray();\n\n            Array.Sort(sortedMixesTemp, (a, b) =>\n            {\n                ref MixInfo infoA = ref GetState(a);\n                ref MixInfo infoB = ref GetState(b);\n\n                return infoB.DistanceFromFinalMix.CompareTo(infoA.DistanceFromFinalMix);\n            });\n\n            sortedMixesTemp.AsSpan().CopyTo(_sortedMixes.Span);\n\n            UpdateMixBufferOffset();\n',
         '            UpdateDistancesFromFinalMix();\n\n            Span<int> sorted = _sortedMixes.Span[..(int)GetCount()];\n\n            for (int i = 1; i < sorted.Length; i++)\n            {\n                int key = sorted[i];\n                uint keyDist = GetState(key).DistanceFromFinalMix;\n                int j = i - 1;\n\n                while (j >= 0 && GetState(sorted[j]).DistanceFromFinalMix < keyDist)\n                {\n                    sorted[j + 1] = sorted[j];\n                    j--;\n                }\n\n                sorted[j + 1] = key;\n            }\n\n            UpdateMixBufferOffset();\n'),
    ),
    'src/Ryujinx.Audio/Renderer/Dsp/Command/MultiTapBiquadFilterCommand.cs': (
        ('        public MultiTapBiquadFilterCommand Initialize(int baseIndex, ReadOnlySpan<BiquadFilterParameter2> filters, Memory<BiquadFilterState> biquadFilterStateMemory, int inputBufferOffset, int outputBufferOffset, ReadOnlySpan<bool> isInitialized, int nodeId)\n        {\n            Parameters = filters.ToArray();\n            BiquadFilterStates = biquadFilterStateMemory;\n            InputBufferIndex = baseIndex + inputBufferOffset;\n            OutputBufferIndex = baseIndex + outputBufferOffset;\n            IsInitialized = isInitialized.ToArray();\n\n            Enabled = true;\n',
         '        public MultiTapBiquadFilterCommand Initialize(int baseIndex, ReadOnlySpan<BiquadFilterParameter2> filters, Memory<BiquadFilterState> biquadFilterStateMemory, int inputBufferOffset, int outputBufferOffset, ReadOnlySpan<bool> isInitialized, int nodeId)\n        {\n            if (Parameters == null || Parameters.Length != filters.Length)\n            {\n                Parameters = filters.ToArray();\n            }\n            else\n            {\n                filters.CopyTo(Parameters);\n            }\n\n            BiquadFilterStates = biquadFilterStateMemory;\n            InputBufferIndex = baseIndex + inputBufferOffset;\n            OutputBufferIndex = baseIndex + outputBufferOffset;\n\n            if (IsInitialized == null || IsInitialized.Length != isInitialized.Length)\n            {\n                IsInitialized = isInitialized.ToArray();\n            }\n            else\n            {\n                isInitialized.CopyTo(IsInitialized);\n            }\n\n            Enabled = true;\n'),
    ),
    'src/Ryujinx.HLE/HOS/Kernel/SupervisorCall/Syscall.cs': (
        ('                blockInfo.DeviceRefCount);\n\n            pageInfo = 0;\n\n',
         '                blockInfo.DeviceRefCount);\n\n            KMemoryInfo.Pool.Release(blockInfo);\n\n            pageInfo = 0;\n\n'),
        ('        public void OutputDebugString([PointerSized] ulong strPtr, [PointerSized] ulong size)\n        {\n            KProcess process = KernelStatic.GetCurrentProcess();\n\n',
         '        public void OutputDebugString([PointerSized] ulong strPtr, [PointerSized] ulong size)\n        {\n            if (Logger.Warning == null)\n            {\n                return;\n            }\n\n            KProcess process = KernelStatic.GetCurrentProcess();\n\n'),
    ),
    'src/Ryujinx.HLE/HOS/Services/Fs/FileSystemProxy/IFile.cs': (
        ('using Ryujinx.Common;\nusing Ryujinx.Memory;\n\nnamespace Ryujinx.HLE.HOS.Services.Fs.FileSystemProxy\n',
         'using Ryujinx.Common;\nusing Ryujinx.Memory;\nusing System;\nusing System.Buffers;\n\nnamespace Ryujinx.HLE.HOS.Services.Fs.FileSystemProxy\n'),
        ('    partial class IFile : DisposableIpcService\n    {\n        private SharedRef<LibHac.FsSrv.Sf.IFile> _baseFile;\n\n',
         '    partial class IFile : DisposableIpcService\n    {\n        private const int ChunkSize = 65536;\n        private SharedRef<LibHac.FsSrv.Sf.IFile> _baseFile;\n\n'),
        ('            long size = context.RequestData.ReadInt64();\n\n            using WritableRegion region = context.Memory.GetWritableRegion(bufferAddress, (int)bufferLen, true);\n            Result result = _baseFile.Get.Read(out long bytesRead, offset, new OutBuffer(region.Memory.Span), size, readOption);\n\n',
         '            long size = context.RequestData.ReadInt64();\n\n            if (size > ChunkSize && (ulong)size <= bufferLen && offset >= 0 && offset <= long.MaxValue - size)\n            {\n                byte[] chunk = ArrayPool<byte>.Shared.Rent(ChunkSize);\n                long totalRead = 0;\n                Result chunkResult = Result.Success;\n                try\n                {\n                    while (totalRead < size)\n                    {\n                        int toRead = (int)Math.Min(ChunkSize, size - totalRead);\n                        chunkResult = _baseFile.Get.Read(out long chunkRead, offset + totalRead, new OutBuffer(chunk.AsSpan(0, toRead)), toRead, readOption);\n                        if (chunkResult.IsFailure())\n                        {\n                            break;\n                        }\n\n                        if (chunkRead > 0)\n                        {\n                            context.Memory.Write(bufferAddress + (ulong)totalRead, chunk.AsSpan(0, (int)chunkRead));\n                            totalRead += chunkRead;\n                        }\n\n                        if (chunkRead < toRead)\n                        {\n                            break;\n                        }\n                    }\n                }\n                finally\n                {\n                    ArrayPool<byte>.Shared.Return(chunk);\n                }\n\n                context.ResponseData.Write(chunkResult.IsFailure() ? 0L : totalRead);\n                return (ResultCode)chunkResult.Value;\n            }\n\n            int regionLen = size >= 0 && (ulong)size < bufferLen ? (int)size : (int)bufferLen;\n            using WritableRegion region = context.Memory.GetWritableRegion(bufferAddress, regionLen, true);\n            Result result = _baseFile.Get.Read(out long bytesRead, offset, new OutBuffer(region.Memory.Span), size, readOption);\n\n'),
        ('        {\n            ulong position = context.Request.SendBuff[0].Position;\n\n            WriteOption writeOption = context.RequestData.ReadStruct<WriteOption>();\n',
         '        {\n            ulong position = context.Request.SendBuff[0].Position;\n            ulong sendSize = context.Request.SendBuff[0].Size;\n\n            WriteOption writeOption = context.RequestData.ReadStruct<WriteOption>();\n'),
        ('            long size = context.RequestData.ReadInt64();\n\n            byte[] data = new byte[context.Request.SendBuff[0].Size];\n\n            context.Memory.Read(position, data);\n\n            return (ResultCode)_baseFile.Get.Write(offset, new InBuffer(data), size, writeOption).Value;\n        }\n\n',
         '            long size = context.RequestData.ReadInt64();\n\n            if (sendSize == 0)\n            {\n                return (ResultCode)_baseFile.Get.Write(offset, new InBuffer(Array.Empty<byte>()), size, writeOption).Value;\n            }\n\n            int sendLen = checked((int)sendSize);\n            byte[] data = ArrayPool<byte>.Shared.Rent(sendLen);\n            try\n            {\n                Span<byte> span = data.AsSpan(0, sendLen);\n                context.Memory.Read(position, span);\n\n                return (ResultCode)_baseFile.Get.Write(offset, new InBuffer(span), size, writeOption).Value;\n            }\n            finally\n            {\n                ArrayPool<byte>.Shared.Return(data);\n            }\n        }\n\n'),
    ),
    'src/Ryujinx.HLE/HOS/Services/Fs/FileSystemProxy/IStorage.cs': (
        ('using Ryujinx.Common.Logging;\nusing Ryujinx.Memory;\nusing System.Threading;\n\n',
         'using Ryujinx.Common.Logging;\nusing Ryujinx.Memory;\nusing System;\nusing System.Buffers;\nusing System.Threading;\n\n'),
        ('    partial class IStorage : DisposableIpcService\n    {\n        private SharedRef<LibHac.FsSrv.Sf.IStorage> _baseStorage;\n\n',
         '    partial class IStorage : DisposableIpcService\n    {\n        private const int ChunkSize = 65536;\n        private SharedRef<LibHac.FsSrv.Sf.IStorage> _baseStorage;\n\n'),
        ('                }\n\n                using WritableRegion region = context.Memory.GetWritableRegion(bufferAddress, (int)bufferLen, true);\n                Result result;\n\n                try\n                {\n                    result = _baseStorage.Get.Read((long)offset, new OutBuffer(region.Memory.Span), (long)size);\n                }\n                catch (HorizonResultException hre) when (hre.IsOfResultType(ResultFs.NonRealDataVerificationFailed))\n',
         '                }\n\n                Result result = Result.Success;\n\n                try\n                {\n                    if (size > ChunkSize &&\n                        offset <= (ulong)long.MaxValue &&\n                        size <= (ulong)long.MaxValue - offset &&\n                        _baseStorage.Get.GetSize(out long storageSize).IsSuccess() &&\n                        storageSize >= 0 &&\n                        offset + size <= (ulong)storageSize)\n                    {\n                        byte[] chunk = ArrayPool<byte>.Shared.Rent(ChunkSize);\n                        ulong totalRead = 0;\n                        try\n                        {\n                            while (totalRead < size)\n                            {\n                                int toRead = (int)Math.Min(ChunkSize, size - totalRead);\n                                result = _baseStorage.Get.Read((long)(offset + totalRead), new OutBuffer(chunk.AsSpan(0, toRead)), toRead);\n                                if (result.IsFailure())\n                                {\n                                    break;\n                                }\n\n                                context.Memory.Write(bufferAddress + totalRead, chunk.AsSpan(0, toRead));\n                                totalRead += (ulong)toRead;\n                            }\n                        }\n                        finally\n                        {\n                            ArrayPool<byte>.Shared.Return(chunk);\n                        }\n                    }\n                    else\n                    {\n                        using WritableRegion region = context.Memory.GetWritableRegion(bufferAddress, (int)size, true);\n                        result = _baseStorage.Get.Read((long)offset, new OutBuffer(region.Memory.Span), (long)size);\n                    }\n                }\n                catch (HorizonResultException hre) when (hre.IsOfResultType(ResultFs.NonRealDataVerificationFailed))\n'),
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
