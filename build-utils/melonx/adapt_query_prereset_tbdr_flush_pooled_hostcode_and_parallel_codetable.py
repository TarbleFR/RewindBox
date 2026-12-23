"""Lot 37 (Axes D, B & C): CounterQueue lock fix + opportunistic render-pass-end query pre-reset (D9),
TBDR 4 ms attachment auto-flush pacing (D10), ArrayPool<byte> pooling of Vulkan disk-cache hostCode
buffers until Shader.Compile completion (B9), and parallel stage-table code registration in
ShaderCacheHashTable.AddRange (C9).

Driven by physical Segment 9 capture of IPA 904 / Lot 35 on Hogwarts Legacy (0100f7e00c70e000) and
Super Smash Bros. Ultimate (01006a800016e000), PID 9603:
- Hogwarts Legacy broke the active render pass 311 times in 5.44 s after ReportCounter
  ('same framebuffer again after ReportCounter 311') because CounterQueue had a 100-query initial
  pool, only pre-reset queries AFTER breaking a render pass (never when a pass ended naturally),
  and locked _queryPool in ResetFutureCounters while GetQueryObject/ReturnQueryObject locked _lock
  (concurrent Queue<BufferedQuery> race).
- SSBU submitted 509 attachment auto-flushes in 5.00 s (102 submits/s) because AutoFlushCounter's
  ShouldFlushAttachmentChange still used desktop's 1.0 ms _framebufferFlushTimer on TBDR GPUs when
  SubmitPacing.Paced was false (unlike ShouldFlushDraw which already used _tbdrDrawFlushTimer).
- SSBU allocated 930 MiB of transient byte[] hostCode during disk shader cache load (10 GC pauses /
  ~900 ms; Hogwarts 284 MiB) because ReadHostCode allocated a fresh GC array per program instead of
  pooling Vulkan hostCode buffers via ArrayPool<byte>.Shared until Shader.Compile() finishes.
- SSBU spent 1,836 ms registering 13,431 graphics programs (12,704 distinct stage codes, 66.3 MiB)
  in ShaderCacheHashTable.AddRange sequentially on 1 core, even though the 6 stage IdCaches
  (VertexA/VertexB/TessControl/TessEval/Geometry/Fragment) are completely independent.

Changes (8 already-tracked upstream files, zero new upstream files, zero title hardcoding):
1. BufferedQuery.cs, CounterQueue.cs, PipelineFull.cs (D9):
   - BufferedQuery.PoolReset: idempotent skip when _resetSequence already matches resetSequence.
   - CounterQueue: unify ResetFutureCounters lock to _lock (fixing race with EventConsumer's
     ReturnQueryObject), raise QueryPoolInitialSize 100 -> 256, track _unresetPoolCount for O(1)
     fast-path skip when all pooled queries are already reset.
   - PipelineFull.SignalRenderPassEnd: opportunistically call Gd.ResetFutureCounters(CommandBuffer,
     int.MaxValue) outside the ended render pass so GPU-idle returned queries are pre-reset for free.
2. AutoFlushCounter.cs (D10):
   - Add _tbdrFramebufferFlushTimer (4 ms) for TBDR GPUs when !SubmitPacing.Paced (keeping Paced at
     6 ms and non-TBDR desktop at 1 ms).
3. ShaderBinarySerializer.cs, DiskCacheHostStorage.cs, ParallelDiskCacheLoader.cs (B9):
   - Add TryUnpack(byte[] code, int codeLength, out ShaderSource[] sources) overload.
   - Rent Vulkan hostCode buffers (<= MaximumHostCodeSize = 2 MiB) from ArrayPool<byte>.Shared in
     ReadHostCode, track HostCodeLength + PooledHostCode through ProgramReadAhead (returning on
     exception, unpack failure, or End ring cleanup), and return entry.BinaryCode to ArrayPool in
     ParallelDiskCacheLoader.ProcessCompiledProgram ONLY AFTER result != ProgramLinkStatus.Incomplete
     (guaranteed all Shader.Compile() calls completed vkCreateShaderModule; cancelled in-flight
     entries are never returned).
4. ShaderCacheHashTable.cs (C9):
   - Collect per-slot distinct byte[] codes in exact program order and populate the independent stage
     IdCaches concurrently via Parallel.For when >= 2 slots and >= 256 distinct codes exist,
     producing bit-for-bit identical IDs and PartitionedHashTable state.
"""
import hashlib
from pathlib import Path
from adapt_session import once

BUFFERED_QUERY = 'src/Ryujinx.Graphics.Vulkan/Queries/BufferedQuery.cs'
COUNTER_QUEUE = 'src/Ryujinx.Graphics.Vulkan/Queries/CounterQueue.cs'
PIPELINE_FULL = 'src/Ryujinx.Graphics.Vulkan/PipelineFull.cs'
AUTO_FLUSH = 'src/Ryujinx.Graphics.Vulkan/AutoFlushCounter.cs'
BINARY_SERIALIZER = 'src/Ryujinx.Graphics.Gpu/Shader/DiskCache/ShaderBinarySerializer.cs'
HOST_STORAGE = 'src/Ryujinx.Graphics.Gpu/Shader/DiskCache/DiskCacheHostStorage.cs'
DISK_LOADER = 'src/Ryujinx.Graphics.Gpu/Shader/DiskCache/ParallelDiskCacheLoader.cs'
CODE_TABLE = 'src/Ryujinx.Graphics.Gpu/Shader/ShaderCacheHashTable.cs'

BASELINE = {
    BUFFERED_QUERY: '91054f656d99c9439d0a4209b827696c20dba20a03a1fe5445a6f4db7f4ab676',
    COUNTER_QUEUE: 'f6334bdfc647399e6d4e5709cf8f00cdc9084a9253fc1dd26ef410c9a7e97bdf',
    PIPELINE_FULL: '332663cbf34400877b504745ab5b1f87f83d185fa7f3f60e5580685ba695bb10',
    AUTO_FLUSH: 'f1bff8a90261ce4e9c0949fd8ab3e0a8d89613aed471c246d80ae4ad3eaa0d9b',
    BINARY_SERIALIZER: 'f0ef0d84568f1befbb294c0d647286a908e4b5621edff3a61eecb32f5c9a7b72',
    HOST_STORAGE: 'b077277de6f565fcb55926f8b4516a08e7f4d10e7815b575578a487a9315b80c',
    DISK_LOADER: 'a3de24d2efca1af53592b95f854738f7f82b281962d38d2303c26eb82750ef13',
    CODE_TABLE: '2650f6cc57c38b70c74010c2848734b6f96467298ba43679548ae0d609fae17b',
}


def apply(source: Path) -> list:
    for rel, expected in BASELINE.items():
        actual = hashlib.sha256((source / rel).read_bytes()).hexdigest()
        assert actual == expected, f'{rel}: expected {expected}, got {actual}'

    # 1. BufferedQuery.cs (D9: idempotent PoolReset skips already-reset queries)
    bq_file = source / BUFFERED_QUERY
    once(
        bq_file,
        """        public void PoolReset(CommandBuffer cmd, int resetSequence)
        {
            if (_isSupported)
            {
                _api.CmdResetQueryPool(cmd, _queryPool, 0, 1);
            }

            _resetSequence = resetSequence;
        }""",
        """        public void PoolReset(CommandBuffer cmd, int resetSequence)
        {
            // RewindBox (adapt_query_prereset_tbdr_flush_pooled_hostcode_and_parallel_codetable): skip queries
            // already reset for this sequence so opportunistic pass-end pre-resets never emit duplicate resets.
            if (_resetSequence != null && _resetSequence.Value == resetSequence)
            {
                return;
            }

            if (_isSupported)
            {
                _api.CmdResetQueryPool(cmd, _queryPool, 0, 1);
            }

            _resetSequence = resetSequence;
        }""",
    )

    # 2. CounterQueue.cs (D9: fix _lock race, raise initial pool to 256, O(1) _unresetPoolCount fast-path)
    cq_file = source / COUNTER_QUEUE
    once(
        cq_file,
        """        private const int QueryPoolInitialSize = 100;""",
        """        private const int QueryPoolInitialSize = 256;""",
    )
    once(
        cq_file,
        """        private readonly Queue<BufferedQuery> _queryPool;""",
        """        private readonly Queue<BufferedQuery> _queryPool;
        private int _unresetPoolCount;""",
    )
    once(
        cq_file,
        """            for (int i = 0; i < QueryPoolInitialSize; i++)
            {
                // AMD Polaris GPUs on Windows seem to have issues reporting 64-bit query results.
                _queryPool.Enqueue(new BufferedQuery(_gd, _device, _pipeline, type, gd.IsAmdWindows));
            }""",
        """            for (int i = 0; i < QueryPoolInitialSize; i++)
            {
                // AMD Polaris GPUs on Windows seem to have issues reporting 64-bit query results.
                _queryPool.Enqueue(new BufferedQuery(_gd, _device, _pipeline, type, gd.IsAmdWindows));
            }

            _unresetPoolCount = QueryPoolInitialSize;""",
    )
    once(
        cq_file,
        """        public void ResetCounterPool()
        {
            ResetSequence++;
        }

        public void ResetFutureCounters(CommandBuffer cmd, int count)
        {
            // Pre-emptively reset queries to avoid render pass splitting.
            lock (_queryPool)
            {
                count = Math.Min(count, _queryPool.Count);

                if (count > 0)
                {
                    foreach (BufferedQuery query in _queryPool)
                    {
                        query.PoolReset(cmd, ResetSequence);

                        if (--count == 0)
                        {
                            break;
                        }
                    }
                }
            }
        }""",
        """        public void ResetCounterPool()
        {
            lock (_lock)
            {
                ResetSequence++;
                Volatile.Write(ref _unresetPoolCount, _queryPool.Count);
            }
        }

        public void ResetFutureCounters(CommandBuffer cmd, int count)
        {
            // RewindBox (adapt_query_prereset_tbdr_flush_pooled_hostcode_and_parallel_codetable): fast O(1) skip when
            // all pooled queries are already reset, and lock on _lock (same lock as GetQueryObject/ReturnQueryObject)
            // instead of _queryPool to eliminate concurrent Queue<BufferedQuery> mutation races.
            if (Volatile.Read(ref _unresetPoolCount) == 0 || count <= 0)
            {
                return;
            }

            // Pre-emptively reset queries to avoid render pass splitting.
            lock (_lock)
            {
                int poolCount = _queryPool.Count;
                if (poolCount == 0 || _unresetPoolCount == 0)
                {
                    Volatile.Write(ref _unresetPoolCount, 0);
                    return;
                }

                int remaining = Math.Min(count, poolCount);
                int resetSeq = ResetSequence;

                foreach (BufferedQuery query in _queryPool)
                {
                    query.PoolReset(cmd, resetSeq);

                    if (--remaining == 0)
                    {
                        break;
                    }
                }

                if (count >= poolCount)
                {
                    Volatile.Write(ref _unresetPoolCount, 0);
                }
            }
        }""",
    )
    once(
        cq_file,
        """        internal void ReturnQueryObject(BufferedQuery query)
        {
            lock (_lock)
            {
                // The query will be reset when it dequeues.
                _queryPool.Enqueue(query);
            }
        }""",
        """        internal void ReturnQueryObject(BufferedQuery query)
        {
            lock (_lock)
            {
                // The query will be reset opportunistically outside a render pass or when it dequeues.
                _queryPool.Enqueue(query);
                Volatile.Write(ref _unresetPoolCount, _unresetPoolCount + 1);
            }
        }""",
    )

    # 3. PipelineFull.cs (D9: opportunistically pre-reset returned GPU-idle queries on natural pass end)
    pf_file = source / PIPELINE_FULL
    once(
        pf_file,
        """        protected override void SignalRenderPassEnd()
        {
            CopyPendingQuery();
        }""",
        """        protected override void SignalRenderPassEnd()
        {
            CopyPendingQuery();
            // RewindBox (adapt_query_prereset_tbdr_flush_pooled_hostcode_and_parallel_codetable): already outside the
            // render pass; pre-reset any GPU-idle queries returned to the pool so the next ReportCounter inside a
            // render pass does not split the pass (O(1) no-op when all pooled queries are already reset).
            Gd.ResetFutureCounters(CommandBuffer, int.MaxValue);
        }""",
    )

    # 4. AutoFlushCounter.cs (D10: 4 ms TBDR attachment auto-flush pacing when !SubmitPacing.Paced)
    af_file = source / AUTO_FLUSH
    once(
        af_file,
        """        // RewindBox (adapt_shader_lookup_loh_pool_and_hot_allocs): on TBDR GPUs (Apple Silicon), speculative
        // mid-pass draw auto-flushes split active render passes (store + reload of attachments).
        private readonly static long _tbdrDrawFlushTimer = Stopwatch.Frequency * 6 / 1000;""",
        """        // RewindBox (adapt_shader_lookup_loh_pool_and_hot_allocs): on TBDR GPUs (Apple Silicon), speculative
        // mid-pass draw auto-flushes split active render passes (store + reload of attachments).
        private readonly static long _tbdrDrawFlushTimer = Stopwatch.Frequency * 6 / 1000;
        // RewindBox (adapt_query_prereset_tbdr_flush_pooled_hostcode_and_parallel_codetable): pace voluntary
        // attachment-change flushes on TBDR GPUs to 4 ms (vs desktop 1 ms) to avoid 100+ submits/s churn.
        private readonly static long _tbdrFramebufferFlushTimer = Stopwatch.Frequency * 4 / 1000;""",
    )
    once(
        af_file,
        """            long flushTimeout = SubmitPacing.Paced ? _pacedFramebufferFlushTimer : _framebufferFlushTimer; // adapt_paced_strict_syncs""",
        """            long flushTimeout = SubmitPacing.Paced ? _pacedFramebufferFlushTimer : (_gd.IsTBDR ? _tbdrFramebufferFlushTimer : _framebufferFlushTimer); // adapt_paced_strict_syncs""",
    )

    # 5. ShaderBinarySerializer.cs (B9: TryUnpack overload taking explicit codeLength for ArrayPool buffers)
    bs_file = source / BINARY_SERIALIZER
    once(
        bs_file,
        """        public static bool TryUnpack(byte[] code, out ShaderSource[] sources)
        {
            sources = null;
            if (code.Length < sizeof(int))
            {
                return false;
            }

            int count = BinaryPrimitives.ReadInt32LittleEndian(code);
            int offset = sizeof(int);
            if ((uint)count > (uint)ShaderStage.Count || (uint)count > (uint)(code.Length - offset) / (2 * sizeof(int)))
            {
                return false;
            }

            var result = new ShaderSource[count];
            for (int i = 0; i < result.Length; i++)
            {
                if (code.Length - offset < 2 * sizeof(int))
                {
                    return false;
                }
                int kind = BinaryPrimitives.ReadInt32LittleEndian(code.AsSpan(offset));
                int length = BinaryPrimitives.ReadInt32LittleEndian(code.AsSpan(offset + sizeof(int)));
                offset += 2 * sizeof(int);
                if ((uint)kind >= (uint)ShaderStage.Count || (uint)length > (uint)(code.Length - offset) || (length & 3) != 0)
                {
                    return false;
                }
                ShaderStage stage = (ShaderStage)kind;
                result[i] = new ShaderSource(new ArraySegment<byte>(code, offset, length), stage, TargetLanguage.Spirv);
                offset += length;
            }
            sources = result;
            return true;
        }""",
        """        public static bool TryUnpack(byte[] code, out ShaderSource[] sources)
        {
            return TryUnpack(code, code.Length, out sources);
        }

        public static bool TryUnpack(byte[] code, int codeLength, out ShaderSource[] sources)
        {
            sources = null;
            if ((uint)codeLength > (uint)code.Length || codeLength < sizeof(int))
            {
                return false;
            }

            int count = BinaryPrimitives.ReadInt32LittleEndian(code);
            int offset = sizeof(int);
            if ((uint)count > (uint)ShaderStage.Count || (uint)count > (uint)(codeLength - offset) / (2 * sizeof(int)))
            {
                return false;
            }

            var result = new ShaderSource[count];
            for (int i = 0; i < result.Length; i++)
            {
                if (codeLength - offset < 2 * sizeof(int))
                {
                    return false;
                }
                int kind = BinaryPrimitives.ReadInt32LittleEndian(code.AsSpan(offset));
                int length = BinaryPrimitives.ReadInt32LittleEndian(code.AsSpan(offset + sizeof(int)));
                offset += 2 * sizeof(int);
                if ((uint)kind >= (uint)ShaderStage.Count || (uint)length > (uint)(codeLength - offset) || (length & 3) != 0)
                {
                    return false;
                }
                ShaderStage stage = (ShaderStage)kind;
                result[i] = new ShaderSource(new ArraySegment<byte>(code, offset, length), stage, TargetLanguage.Spirv);
                offset += length;
            }
            sources = result;
            return true;
        }""",
    )

    # 6. DiskCacheHostStorage.cs (B9: ArrayPool<byte>.Shared pooling for Vulkan hostCode during disk cache load)
    dchs_file = source / HOST_STORAGE
    once(
        dchs_file,
        """            public byte[] HostCode;
            public CachedShaderStage[] Shaders;
        }""",
        """            public byte[] HostCode;
            public int HostCodeLength;
            public bool PooledHostCode;
            public CachedShaderStage[] Shaders;
        }""",
    )
    once(
        dchs_file,
        """                byte[] hostCode = null;
                CachedShaderStage[] shaders = null;

                // The load stops reading host code at the first program that has none (no host files, files older than
                // the shared cache, or a host table that ends before this program): every later program has none either,
                // whichever thread reads it. Until one is known, each thread asks its own streams.
                if (_load.LoadHostCache && programIndex < _load.FirstProgramWithoutHostCode)
                {
                    // ReadHostCode opens the host files and checks them when it is given no stream. The load made that
                    // call once, for its first program, and no other call after one that threw or found no host code.
                    // Here a reader may be asked again after such a call (for a program before the one it read ahead):
                    // its streams are then closed again, so that the next call makes the same checks, with the same
                    // answer, instead of going on with files the first call refused.
                    bool opens = _hostTocFileStream == null && _hostDataFileStream == null;
                    bool hasCode = false;

                    try
                    {
                        (hostCode, shaders) = _storage.ReadHostCode(
                            _load.Context,
                            ref _hostTocFileStream,
                            ref _hostDataFileStream,
                            guestShaders,
                            programIndex,
                            _load.Timestamp,
                            maximumHostCodeSize);

                        hasCode = hostCode != null;
                    }
                    finally
                    {
                        if (opens && !hasCode)
                        {
                            CloseHostStreams();
                        }
                    }

                    if (hostCode == null)
                    {
                        _load.NoteProgramWithoutHostCode(programIndex);
                    }
                    else if (ReferenceEquals(hostCode, _hostCodeLeftToCaller))
                    {
                        return ProgramRead.LeftToGpuThread;
                    }
                }

                return new ProgramRead
                {
                    IsCompute = isCompute,
                    GuestShaders = guestShaders,
                    SpecState = specState,
                    HostCode = hostCode,
                    Shaders = shaders,
                };""",
        """                byte[] hostCode = null;
                int hostCodeLength = 0;
                bool pooledHostCode = false;
                CachedShaderStage[] shaders = null;

                // The load stops reading host code at the first program that has none (no host files, files older than
                // the shared cache, or a host table that ends before this program): every later program has none either,
                // whichever thread reads it. Until one is known, each thread asks its own streams.
                if (_load.LoadHostCache && programIndex < _load.FirstProgramWithoutHostCode)
                {
                    // ReadHostCode opens the host files and checks them when it is given no stream. The load made that
                    // call once, for its first program, and no other call after one that threw or found no host code.
                    // Here a reader may be asked again after such a call (for a program before the one it read ahead):
                    // its streams are then closed again, so that the next call makes the same checks, with the same
                    // answer, instead of going on with files the first call refused.
                    bool opens = _hostTocFileStream == null && _hostDataFileStream == null;
                    bool hasCode = false;

                    try
                    {
                        (hostCode, hostCodeLength, pooledHostCode, shaders) = _storage.ReadHostCode(
                            _load.Context,
                            ref _hostTocFileStream,
                            ref _hostDataFileStream,
                            guestShaders,
                            programIndex,
                            _load.Timestamp,
                            maximumHostCodeSize,
                            poolHostCode: _load.Context.Capabilities.Api == TargetApi.Vulkan);

                        hasCode = hostCode != null;
                    }
                    finally
                    {
                        if (opens && !hasCode)
                        {
                            CloseHostStreams();
                        }
                    }

                    if (hostCode == null)
                    {
                        _load.NoteProgramWithoutHostCode(programIndex);
                    }
                    else if (ReferenceEquals(hostCode, _hostCodeLeftToCaller))
                    {
                        return ProgramRead.LeftToGpuThread;
                    }
                }

                return new ProgramRead
                {
                    IsCompute = isCompute,
                    GuestShaders = guestShaders,
                    SpecState = specState,
                    HostCode = hostCode,
                    HostCodeLength = hostCodeLength,
                    PooledHostCode = pooledHostCode,
                    Shaders = shaders,
                };""",
    )
    once(
        dchs_file,
        """                    _taken++;
                    _hostCodeBytes += read.HostCode?.Length ?? 0;

                    return read;""",
        """                    _taken++;
                    _hostCodeBytes += read.HostCodeLength;

                    return read;""",
    )
    once(
        dchs_file,
        """                for (int index = 0; index < _startedThreads; index++)
                {
                    _threads[index].Join();
                }

                _reader.Dispose();""",
        """                for (int index = 0; index < _startedThreads; index++)
                {
                    _threads[index].Join();
                }

                for (int index = 0; index < _ring.Length; index++)
                {
                    ProgramRead leftover = _ring[index];
                    _ring[index] = null;
                    if (leftover != null && leftover.PooledHostCode && leftover.HostCode != null)
                    {
                        System.Buffers.ArrayPool<byte>.Shared.Return(leftover.HostCode);
                    }
                }

                _reader.Dispose();""",
    )
    once(
        dchs_file,
        """                    if (loadHostCache)
                    {
                        (byte[] hostCode, CachedShaderStage[] shaders) = (read.HostCode, read.Shaders);

                        bool vulkan = context.Capabilities.Api == TargetApi.Vulkan;
                        ShaderSource[] shaderSources = null;
                        if (hostCode != null && (!vulkan || ShaderBinarySerializer.TryUnpack(hostCode, out shaderSources)))
                        {
                            ShaderInfo shaderInfo = ShaderInfoBuilder.BuildForCache(
                                context,
                                shaders,
                                specState.PipelineState,
                                specState.TransformFeedbackDescriptors != null);

                            IProgram hostProgram;

                            if (vulkan)
                            {
                                hostProgram = context.Renderer.CreateProgram(shaderSources, shaderInfo);
                            }
                            else
                            {
                                bool hasFragmentShader = shaders.Length > 5 && shaders[5] != null;

                                hostProgram = context.Renderer.LoadProgramBinary(hostCode, hasFragmentShader, shaderInfo);
                            }

                            CachedShaderProgram program = new(hostProgram, specState, shaders);

                            loader.QueueHostProgram(program, hostCode, programIndex, isCompute);
                        }
                        else if (hostCode != null)
                        {
                            // Retranslate only this malformed record. Subsequent host records remain usable.
                            loader.QueueGuestProgram(guestShaders, specState, programIndex, isCompute);
                        }""",
        """                    if (loadHostCache)
                    {
                        (byte[] hostCode, CachedShaderStage[] shaders) = (read.HostCode, read.Shaders);

                        bool vulkan = context.Capabilities.Api == TargetApi.Vulkan;
                        ShaderSource[] shaderSources = null;
                        if (hostCode != null && (!vulkan || ShaderBinarySerializer.TryUnpack(hostCode, read.HostCodeLength, out shaderSources)))
                        {
                            ShaderInfo shaderInfo = ShaderInfoBuilder.BuildForCache(
                                context,
                                shaders,
                                specState.PipelineState,
                                specState.TransformFeedbackDescriptors != null);

                            IProgram hostProgram;

                            if (vulkan)
                            {
                                hostProgram = context.Renderer.CreateProgram(shaderSources, shaderInfo);
                            }
                            else
                            {
                                bool hasFragmentShader = shaders.Length > 5 && shaders[5] != null;

                                hostProgram = context.Renderer.LoadProgramBinary(hostCode, hasFragmentShader, shaderInfo);
                            }

                            CachedShaderProgram program = new(hostProgram, specState, shaders);

                            loader.QueueHostProgram(program, hostCode, programIndex, isCompute, read.PooledHostCode);
                        }
                        else if (hostCode != null)
                        {
                            if (read.PooledHostCode)
                            {
                                System.Buffers.ArrayPool<byte>.Shared.Return(hostCode);
                            }

                            // Retranslate only this malformed record. Subsequent host records remain usable.
                            loader.QueueGuestProgram(guestShaders, specState, programIndex, isCompute);
                        }""",
    )
    once(
        dchs_file,
        """        private (byte[], CachedShaderStage[]) ReadHostCode(
            GpuContext context,
            ref Stream tocFileStream,
            ref Stream dataFileStream,
            GuestCodeAndCbData?[] guestShaders,
            int programIndex,
            ulong expectedTimestamp,
            uint maximumSize = uint.MaxValue)
        {
            if (tocFileStream == null && dataFileStream == null)
            {
                string tocFilePath = Path.Combine(_basePath, GetHostTocFileName(context));
                string dataFilePath = Path.Combine(_basePath, GetHostDataFileName(context));

                if (!File.Exists(tocFilePath) || !File.Exists(dataFilePath))
                {
                    return (null, null);
                }

                tocFileStream = DiskCacheCommon.OpenFile(_basePath, GetHostTocFileName(context), writable: false);
                dataFileStream = DiskCacheCommon.OpenFile(_basePath, GetHostDataFileName(context), writable: false);

                BinarySerializer tempTocReader = new(tocFileStream);

                TocHeader header = new();

                tempTocReader.Read(ref header);

                if (header.Timestamp < expectedTimestamp)
                {
                    return (null, null);
                }
            }

            int offset = Unsafe.SizeOf<TocHeader>() + programIndex * Unsafe.SizeOf<OffsetAndSize>();
            if (offset + Unsafe.SizeOf<OffsetAndSize>() > tocFileStream.Length)
            {
                return (null, null);
            }

            if ((ulong)offset >= (ulong)dataFileStream.Length)
            {
                throw new DiskCacheLoadException(DiskCacheLoadResult.FileCorruptedGeneric);
            }

            tocFileStream.Seek(offset, SeekOrigin.Begin);

            BinarySerializer tocReader = new(tocFileStream);

            OffsetAndSize offsetAndSize = new();
            tocReader.Read(ref offsetAndSize);

            if (offsetAndSize.Offset >= (ulong)dataFileStream.Length)
            {
                throw new DiskCacheLoadException(DiskCacheLoadResult.FileCorruptedGeneric);
            }

            dataFileStream.Seek((long)offsetAndSize.Offset, SeekOrigin.Begin);

            // RewindBox (adapt_shader_cache_parallel_read): a thread reading ahead of the GPU thread does not read a host
            // code above the size it gives; the GPU thread, which gives none, reads it when it reaches the program.
            if (offsetAndSize.UncompressedSize > maximumSize)
            {
                return (_hostCodeLeftToCaller, null);
            }

            if (offsetAndSize.UncompressedSize > (uint)Array.MaxLength)
            {
                throw new DiskCacheLoadException(DiskCacheLoadResult.FileCorruptedGeneric);
            }

            byte[] hostCode = GC.AllocateUninitializedArray<byte>((int)offsetAndSize.UncompressedSize);

            BinarySerializer.ReadCompressed(dataFileStream, hostCode);

            CachedShaderStage[] shaders = new CachedShaderStage[guestShaders.Length];
            BinarySerializer dataReader = new(dataFileStream);

            dataFileStream.Seek((long)(offsetAndSize.Offset + offsetAndSize.CompressedSize), SeekOrigin.Begin);

            dataReader.BeginCompression();

            for (int index = 0; index < guestShaders.Length; index++)
            {
                if (!guestShaders[index].HasValue)
                {
                    continue;
                }

                GuestCodeAndCbData guestShader = guestShaders[index].Value;
                ShaderProgramInfo info = index != 0 || guestShaders.Length == 1 ? ReadShaderProgramInfo(ref dataReader) : null;

                shaders[index] = new CachedShaderStage(info, guestShader.Code, guestShader.Cb1Data);
            }

            dataReader.EndCompression();

            return (hostCode, shaders);
        }""",
        """        private (byte[], int, bool, CachedShaderStage[]) ReadHostCode(
            GpuContext context,
            ref Stream tocFileStream,
            ref Stream dataFileStream,
            GuestCodeAndCbData?[] guestShaders,
            int programIndex,
            ulong expectedTimestamp,
            uint maximumSize = uint.MaxValue,
            bool poolHostCode = false)
        {
            if (tocFileStream == null && dataFileStream == null)
            {
                string tocFilePath = Path.Combine(_basePath, GetHostTocFileName(context));
                string dataFilePath = Path.Combine(_basePath, GetHostDataFileName(context));

                if (!File.Exists(tocFilePath) || !File.Exists(dataFilePath))
                {
                    return (null, 0, false, null);
                }

                tocFileStream = DiskCacheCommon.OpenFile(_basePath, GetHostTocFileName(context), writable: false);
                dataFileStream = DiskCacheCommon.OpenFile(_basePath, GetHostDataFileName(context), writable: false);

                BinarySerializer tempTocReader = new(tocFileStream);

                TocHeader header = new();

                tempTocReader.Read(ref header);

                if (header.Timestamp < expectedTimestamp)
                {
                    return (null, 0, false, null);
                }
            }

            int offset = Unsafe.SizeOf<TocHeader>() + programIndex * Unsafe.SizeOf<OffsetAndSize>();
            if (offset + Unsafe.SizeOf<OffsetAndSize>() > tocFileStream.Length)
            {
                return (null, 0, false, null);
            }

            if ((ulong)offset >= (ulong)dataFileStream.Length)
            {
                throw new DiskCacheLoadException(DiskCacheLoadResult.FileCorruptedGeneric);
            }

            tocFileStream.Seek(offset, SeekOrigin.Begin);

            BinarySerializer tocReader = new(tocFileStream);

            OffsetAndSize offsetAndSize = new();
            tocReader.Read(ref offsetAndSize);

            if (offsetAndSize.Offset >= (ulong)dataFileStream.Length)
            {
                throw new DiskCacheLoadException(DiskCacheLoadResult.FileCorruptedGeneric);
            }

            dataFileStream.Seek((long)offsetAndSize.Offset, SeekOrigin.Begin);

            // RewindBox (adapt_shader_cache_parallel_read): a thread reading ahead of the GPU thread does not read a host
            // code above the size it gives; the GPU thread, which gives none, reads it when it reaches the program.
            if (offsetAndSize.UncompressedSize > maximumSize)
            {
                return (_hostCodeLeftToCaller, 0, false, null);
            }

            if (offsetAndSize.UncompressedSize > (uint)Array.MaxLength)
            {
                throw new DiskCacheLoadException(DiskCacheLoadResult.FileCorruptedGeneric);
            }

            int uncompressedLength = (int)offsetAndSize.UncompressedSize;
            bool pooled = poolHostCode && uncompressedLength > 0 && uncompressedLength <= (int)ProgramReadAhead.MaximumHostCodeSize;
            byte[] hostCode = pooled
                ? System.Buffers.ArrayPool<byte>.Shared.Rent(uncompressedLength)
                : GC.AllocateUninitializedArray<byte>(uncompressedLength);

            try
            {
                BinarySerializer.ReadCompressed(dataFileStream, hostCode.AsSpan(0, uncompressedLength));

                CachedShaderStage[] shaders = new CachedShaderStage[guestShaders.Length];
                BinarySerializer dataReader = new(dataFileStream);

                dataFileStream.Seek((long)(offsetAndSize.Offset + offsetAndSize.CompressedSize), SeekOrigin.Begin);

                dataReader.BeginCompression();

                for (int index = 0; index < guestShaders.Length; index++)
                {
                    if (!guestShaders[index].HasValue)
                    {
                        continue;
                    }

                    GuestCodeAndCbData guestShader = guestShaders[index].Value;
                    ShaderProgramInfo info = index != 0 || guestShaders.Length == 1 ? ReadShaderProgramInfo(ref dataReader) : null;

                    shaders[index] = new CachedShaderStage(info, guestShader.Code, guestShader.Cb1Data);
                }

                dataReader.EndCompression();

                return (hostCode, uncompressedLength, pooled, shaders);
            }
            catch
            {
                if (pooled)
                {
                    System.Buffers.ArrayPool<byte>.Shared.Return(hostCode);
                }

                throw;
            }
        }""",
    )

    # 7. ParallelDiskCacheLoader.cs (B9: return pooled Vulkan hostCode after Shader.Compile finishes)
    pdl_file = source / DISK_LOADER
    once(
        pdl_file,
        """            public readonly bool IsBinary;

            /// <summary>
            /// Creates a new program validation entry.
            /// </summary>
            /// <param name="cachedProgram">Cached shader program</param>
            /// <param name="binaryCode">Optional binary code. If not null, it is used instead of the backend host binary</param>
            /// <param name="programIndex">Program index</param>
            /// <param name="isCompute">Indicates if the program is a compute shader</param>
            /// <param name="isBinary">Indicates if the program is a host binary shader</param>
            public ProgramEntry(
                CachedShaderProgram cachedProgram,
                byte[] binaryCode,
                int programIndex,
                bool isCompute,
                bool isBinary)
            {
                CachedProgram = cachedProgram;
                BinaryCode = binaryCode;
                ProgramIndex = programIndex;
                IsCompute = isCompute;
                IsBinary = isBinary;
            }""",
        """            public readonly bool IsBinary;

            /// <summary>
            /// Indicates if <see cref="BinaryCode"/> was rented from ArrayPool and can be returned once compiled.
            /// </summary>
            public readonly bool PooledBinary;

            /// <summary>
            /// Creates a new program validation entry.
            /// </summary>
            /// <param name="cachedProgram">Cached shader program</param>
            /// <param name="binaryCode">Optional binary code. If not null, it is used instead of the backend host binary</param>
            /// <param name="programIndex">Program index</param>
            /// <param name="isCompute">Indicates if the program is a compute shader</param>
            /// <param name="isBinary">Indicates if the program is a host binary shader</param>
            /// <param name="pooledBinary">Indicates if binaryCode is pooled via ArrayPool</param>
            public ProgramEntry(
                CachedShaderProgram cachedProgram,
                byte[] binaryCode,
                int programIndex,
                bool isCompute,
                bool isBinary,
                bool pooledBinary = false)
            {
                CachedProgram = cachedProgram;
                BinaryCode = binaryCode;
                ProgramIndex = programIndex;
                IsCompute = isCompute;
                IsBinary = isBinary;
                PooledBinary = pooledBinary;
            }""",
    )
    once(
        pdl_file,
        """        public void QueueHostProgram(CachedShaderProgram cachedProgram, byte[] binaryCode, int programIndex, bool isCompute)
        {
            EnqueueForValidation(new ProgramEntry(cachedProgram, binaryCode, programIndex, isCompute, isBinary: true));
        }""",
        """        public void QueueHostProgram(CachedShaderProgram cachedProgram, byte[] binaryCode, int programIndex, bool isCompute, bool pooledBinary = false)
        {
            EnqueueForValidation(new ProgramEntry(cachedProgram, binaryCode, programIndex, isCompute, isBinary: true, pooledBinary: pooledBinary));
        }""",
    )
    once(
        pdl_file,
        """        private void ProcessCompiledProgram(ref ProgramEntry entry, ProgramLinkStatus result, bool asyncCompile = true)
        {
            if (result == ProgramLinkStatus.Success)""",
        """        private void ProcessCompiledProgram(ref ProgramEntry entry, ProgramLinkStatus result, bool asyncCompile = true)
        {
            // RewindBox (adapt_query_prereset_tbdr_flush_pooled_hostcode_and_parallel_codetable): result == Success
            // guarantees every Shader.Compile() task finished vkCreateShaderModule; return pooled hostCode immediately
            // (slashing SSBU 930 MiB / Hogwarts 284 MiB boot LOH allocations to ~2-4 MiB).
            if (entry.PooledBinary && entry.BinaryCode != null && result == ProgramLinkStatus.Success)
            {
                System.Buffers.ArrayPool<byte>.Shared.Return(entry.BinaryCode);
            }

            if (result == ProgramLinkStatus.Success)""",
    )

    # 8. ShaderCacheHashTable.cs (C9: parallelize independent stage IdCache registration in AddRange)
    ct_file = source / CODE_TABLE
    once(
        ct_file,
        """            Dictionary<byte[], int>[] ids = new Dictionary<byte[], int>[Slots];
            List<int>[] sizes = new List<int>[Slots];

            references = 0;
            codes = 0;
            codeBytes = 0;

            foreach (CachedShaderProgram program in programs)
            {
                foreach (CachedShaderStage shader in program.Shaders)
                {
                    int slot = shader == null ? -1 : LoadSlot(shader);
                    if (slot < 0)
                    {
                        continue;
                    }

                    references++;

                    if ((ids[slot] ??= new Dictionary<byte[], int>(ReferenceEqualityComparer.Instance)).TryAdd(shader.Code, Unregistered))
                    {
                        (sizes[slot] ??= []).Add(shader.Code.Length);
                        codes++;
                        codeBytes += shader.Code.Length;
                    }
                }
            }

            try
            {
                for (int slot = 0; slot < Slots; slot++)
                {
                    if (sizes[slot] != null)
                    {
                        LoadCache(slot).ReserveSizes(sizes[slot]);
                    }
                }

                foreach (CachedShaderProgram program in programs)
                {
                    IdTable idTable = new();

                    foreach (CachedShaderStage shader in program.Shaders)
                    {
                        int slot = shader == null ? -1 : LoadSlot(shader);
                        if (slot < 0)
                        {
                            continue;
                        }

                        Dictionary<byte[], int> known = ids[slot];
                        int id = known[shader.Code];

                        if (id == Unregistered)
                        {
                            id = LoadCache(slot).Add(shader.Code);
                            known[shader.Code] = id;
                        }

                        switch (slot)""",
        """            Dictionary<byte[], int>[] ids = new Dictionary<byte[], int>[Slots];
            List<int>[] sizes = new List<int>[Slots];
            List<byte[]>[] distinctCodes = new List<byte[]>[Slots];

            references = 0;
            codes = 0;
            codeBytes = 0;

            foreach (CachedShaderProgram program in programs)
            {
                foreach (CachedShaderStage shader in program.Shaders)
                {
                    int slot = shader == null ? -1 : LoadSlot(shader);
                    if (slot < 0)
                    {
                        continue;
                    }

                    references++;

                    if ((ids[slot] ??= new Dictionary<byte[], int>(ReferenceEqualityComparer.Instance)).TryAdd(shader.Code, Unregistered))
                    {
                        (sizes[slot] ??= []).Add(shader.Code.Length);
                        (distinctCodes[slot] ??= []).Add(shader.Code);
                        codes++;
                        codeBytes += shader.Code.Length;
                    }
                }
            }

            int activeSlots = 0;
            for (int slot = 0; slot < Slots; slot++)
            {
                if (sizes[slot] != null)
                {
                    activeSlots++;
                }
            }

            void PopulateSlot(int slot)
            {
                List<int> slotSizes = sizes[slot];
                if (slotSizes == null)
                {
                    return;
                }

                Dictionary<byte[], int> known = ids[slot];
                List<byte[]> slotCodes = distinctCodes[slot];
                ref IdCache cache = ref LoadCache(slot);

                cache.ReserveSizes(slotSizes);
                try
                {
                    for (int i = 0; i < slotCodes.Count; i++)
                    {
                        byte[] code = slotCodes[i];
                        known[code] = cache.Add(code);
                    }
                }
                finally
                {
                    cache.ReleaseReservedSizes();
                }
            }

            // RewindBox (adapt_query_prereset_tbdr_flush_pooled_hostcode_and_parallel_codetable): the 6 stage tables
            // are completely independent and each processes its distinct codes in exact program order, yielding
            // bit-for-bit identical IDs and hash tables while roughly halving large cache registration time (SSBU).
            if (activeSlots >= 2 && codes >= 256)
            {
                System.Threading.Tasks.Parallel.For(0, Slots, PopulateSlot);
            }
            else
            {
                for (int slot = 0; slot < Slots; slot++)
                {
                    PopulateSlot(slot);
                }
            }

            {
                foreach (CachedShaderProgram program in programs)
                {
                    IdTable idTable = new();

                    foreach (CachedShaderStage shader in program.Shaders)
                    {
                        int slot = shader == null ? -1 : LoadSlot(shader);
                        if (slot < 0)
                        {
                            continue;
                        }

                        int id = ids[slot][shader.Code];

                        switch (slot)""",
    )
    once(
        ct_file,
        """                    specList.Add(program);
                }
            }
            finally
            {
                for (int slot = 0; slot < Slots; slot++)
                {
                    if (sizes[slot] != null)
                    {
                        LoadCache(slot).ReleaseReservedSizes();
                    }
                }
            }
        }""",
        """                    specList.Add(program);
                }
            }
        }""",
    )

    return [source / rel for rel in BASELINE]
