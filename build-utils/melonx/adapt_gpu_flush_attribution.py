"""Attribution of the texture flushes the GPU thread waits for (the IPA 855 "slow regime").

IPA 855 / Core 3821e2cd (source e335f9f1), Hogwarts Legacy, private journals, pid 1370. For about 30 s of gameplay
(t = 90 to 123 s, 20:30:32 to 20:31:03 UTC) the core-performance windows show the GPU thread waiting for the render
thread 1 073 to 1 787 ms per 5 s window (syncInvoke, 66 to 136 calls), all of it inside the "dma" work scope and in
"texFlushAction": 138 to 272 texture flush actions costing 1 074 to 1 816 ms per window, where the other gameplay
windows of the session hold 90 to 160 flush actions costing 1 to 108 ms. The render-thread lines of the same windows
show one "texture read" submission per frame and render-thread fence waits for reads of 722 to 1 075 ms. So, once a
frame or so, a DMA copy touched memory that a GPU-modified texture covers, and the GPU thread waited for that texture
to be read back after the host GPU had finished it (about 13 ms each). IPA 854 shows one such window (15:42:31).
The DMA summary cannot tell which access: its slow source reads and slow destination writes did not move (1 and 2
for the whole session), and the destination read of the Hogwarts policy (adapt_hogwarts_dma_copies: a tracked read
of the destination, so that data the GPU left in a texture there is in the bytes patched), the direct write of a
copy whose layouts match, the line copies and the constant fill are not timed at all. Which texture, and which DMA
access, is the datum the next device session needs before anything is changed there.

Change (diagnostics only, every title; no behaviour change):
(a) TextureGroup.FlushAction on the GPU thread (a GPU-modified texture the GPU thread itself touched: the render
    thread reads it back while the GPU thread waits) is timed from its BackgroundContextAction: counted
    (GpuThreadFlushes, GpuThreadFlushTicks, GpuThreadFlushMaxTicks) and, for the first 8 distinct ones (DMA access,
    format, target, size, layout, read-back target), logged once each with the time, the texture's shape and size,
    and the access offset and size relative to the texture.
(b) DmaClass names the access before each tracked guest-memory access of a copy (TextureGroup.GuestAccessSite, one
    per GPU thread): source read, destination read, destination write (both writes), line copy (the 1D block-linear
    and pitch copies and the buffer copy), constant fill; between them "DMA (other)"; LaunchDma clears it after every
    copy, also one that throws ("outside DMA" for I2M, 3D and everything else).
(c) The destination read of the policy (SignalPreciseRead and ReadInto) is timed as the source read is: over 2 ms,
    slowDestinationReads. The DMA summary line gains "slowDestinationReads N" after slowWrites and, at its end,
    "GPU-thread texture flushes N (ms total, max ms)". tools/melonx/frame_report.py lists the new lines among the
    DMA attributions.
Cost: an int stored on a thread-static per access group (a few per DMA copy, about 12 000 copies/s in gameplay) and
two timestamps per GPU-thread flush action (rare); a log line at most 8 times per session.

Expected on the device: in a slow regime, "GPU-thread texture flush #k" lines name the DMA access and the texture,
and the totals rise with syncInvoke. Then the fix can be chosen (a GPU-side copy for that access, or keeping that
texture out of the guest path), measured against these counts. Not measured on an iPhone.

IPA 856 / Core bf244dc5 (private journals, pid 4389): 67 GPU-thread flushes for 250 ms in the whole session (the 855
slow regime did not recur: texFlushAction 2-205 ms per window). One line printed the access size as an unsigned
wrap (flush #2, a DMA destination write at +1024 of a 512-byte texture: "size 18446744073709551104"): the tracking
handed the flush a range that starts past the end it gives, i.e. memory beside the texture that shares its tracked
page. The size is now printed signed (-512), which names that false sharing as such.
adapt_readback_fence_queue, after which this adapter was first applied, was withdrawn on IPA 856 (phase 4): DmaClass.cs
is the file the adapters before it leave, the pre-image that adapter had. Rollback: drop this adapter from
prepare_embedded.py and ORDER. Fail closed on drift.
"""
import hashlib
from adapt_session import once

GROUP = 'src/Ryujinx.Graphics.Gpu/Image/TextureGroup.cs'
DMA = 'src/Ryujinx.Graphics.Gpu/Engine/Dma/DmaClass.cs'
BASELINE = {
    GROUP: '29a97b9d6cba365ad0eaa9e031aedff0fc6003d9424e4e29ad972950d4269616',
    # The preparation before this adapter (the pre-image adapt_readback_fence_queue had; withdrawn on IPA 856).
    DMA: 'aad588c48efa33612b3b75dbd283fdf73d8b6fe356a9fc636b611749c1724667',
}

COUNTERS_OLD = '''        public static long ReadBackGpuThreadFlushes;
'''
COUNTERS_NEW = '''        public static long ReadBackGpuThreadFlushes;

        // RewindBox (adapt_gpu_flush_attribution): flushes of a GPU-modified texture that the GPU thread itself waits for
        // (its own access to the texture's memory: the render thread reads the texture back after the host GPU has
        // finished it). Counted and timed for the DMA summary; the first distinct ones logged once each, with the DMA
        // access that ran them (GuestAccessSite, set by DmaClass on the GPU thread).
        public const int GuestAccessNone = 0, GuestAccessSourceRead = 1, GuestAccessDestinationRead = 2,
            GuestAccessDestinationWrite = 3, GuestAccessLineCopy = 4, GuestAccessFill = 5, GuestAccessDmaOther = 6;
        [ThreadStatic] public static int GuestAccessSite;
        public static long GpuThreadFlushes;
        public static long GpuThreadFlushTicks;
        public static long GpuThreadFlushMaxTicks;
        internal const int GpuThreadFlushSignatureLimit = 8;
        private static readonly HashSet<(int, int, int, int, int, int, bool)> _gpuThreadFlushSignatures = new();

        internal static string GuestAccessName(int site) => site switch
        {
            GuestAccessSourceRead => "DMA source read",
            GuestAccessDestinationRead => "DMA destination read",
            GuestAccessDestinationWrite => "DMA destination write",
            GuestAccessLineCopy => "DMA line copy",
            GuestAccessFill => "DMA fill",
            GuestAccessDmaOther => "DMA (other)",
            _ => "outside DMA",
        };

        // Counts one GPU-thread flush of the given duration (ticks); the longest is kept.
        internal static void CountGpuThreadFlush(long elapsed)
        {
            System.Threading.Interlocked.Increment(ref GpuThreadFlushes);
            System.Threading.Interlocked.Add(ref GpuThreadFlushTicks, elapsed);

            long max;

            while (elapsed > (max = System.Threading.Interlocked.Read(ref GpuThreadFlushMaxTicks)) &&
                   System.Threading.Interlocked.CompareExchange(ref GpuThreadFlushMaxTicks, elapsed, max) != max)
            {
            }
        }

        // Whether a GPU-thread flush of this kind is new and within the log budget (then it is recorded); returns the
        // signature number, or 0.
        internal static int AddGpuThreadFlushSignature(int site, int format, int target, int width, int height, int layout,
                                                       bool readBackTarget)
        {
            lock (_gpuThreadFlushSignatures)
            {
                return _gpuThreadFlushSignatures.Count < GpuThreadFlushSignatureLimit &&
                       _gpuThreadFlushSignatures.Add((site, format, target, width, height, layout, readBackTarget))
                    ? _gpuThreadFlushSignatures.Count
                    : 0;
            }
        }

        private void NoteGpuThreadFlush(long start, ulong address, ulong size)
        {
            long elapsed = System.Diagnostics.Stopwatch.GetTimestamp() - start;
            CountGpuThreadFlush(elapsed);

            TextureInfo info = Storage.Info;
            int site = GuestAccessSite;
            int layout = (info.IsLinear ? 1 : 2) + (info.Levels > 1 ? 4 : 0) + (info.DepthOrLayers > 1 ? 8 : 0);
            int number = AddGpuThreadFlushSignature(site, (int)info.FormatInfo.Format, (int)info.Target, info.Width, info.Height,
                                                    layout, ReadBackTarget);

            if (number != 0)
            {
                ulong textureStart = Storage.Range.Count != 0 ? Storage.Range.GetSubRange(0).Address : 0;
                string offset = address >= textureStart ? $"+{address - textureStart}" : $"-{textureStart - address}";
                Logger.Warning?.Print(LogClass.Gpu, $"GPU-thread texture flush #{number}: " +
                    $"{elapsed * 1000.0 / System.Diagnostics.Stopwatch.Frequency:F1} ms, {GuestAccessName(site)}; " +
                    $"{info.FormatInfo.Format} {info.Target} {info.Width}x{info.Height}x{info.DepthOrLayers} levels {info.Levels} " +
                    $"{(info.IsLinear ? "linear stride " + info.Stride : "block-linear gobY " + info.GobBlocksInY)} size {Storage.Size}; " +
                    $"access {offset} size {(long)size}; read-back target {ReadBackTarget} (adapt_gpu_flush_attribution)");
            }
        }
'''

FLUSH_START_OLD = '''            long readBackStart = ReadBackTarget ? System.Diagnostics.Stopwatch.GetTimestamp() : 0;
'''
FLUSH_START_NEW = '''            long readBackStart = ReadBackTarget ? System.Diagnostics.Stopwatch.GetTimestamp() : 0;
            // RewindBox (adapt_gpu_flush_attribution): the GPU thread waits for the action below (an invoke on the render thread).
            long gpuThreadStart = isGpuThread ? System.Diagnostics.Stopwatch.GetTimestamp() : 0;
'''

FLUSH_END_OLD = '''            if (readBackStart != 0)
            {
                NoteReadBackFlush(readBackStart, isGpuThread);
            }
'''
FLUSH_END_NEW = '''            if (readBackStart != 0)
            {
                NoteReadBackFlush(readBackStart, isGpuThread);
            }

            if (gpuThreadStart != 0)
            {
                NoteGpuThreadFlush(gpuThreadStart, address, size); // RewindBox (adapt_gpu_flush_attribution)
            }
'''

FIELD_OLD = '''        private long _slowDestinationWrites;
'''
FIELD_NEW = '''        private long _slowDestinationWrites;
        private long _slowDestinationReads; // RewindBox (adapt_gpu_flush_attribution)
'''

SUMMARY_OLD = '''                    $"slowWrites {_slowDestinationWrites}; gpuSourceCopies {_gpuSourceCopies}, declined noTexture " +
'''
SUMMARY_NEW = '''                    $"slowWrites {_slowDestinationWrites}, slowDestinationReads {_slowDestinationReads}; gpuSourceCopies {_gpuSourceCopies}, declined noTexture " +
'''

SUMMARY_END_OLD = '''                    $"{_slowReadsBySource[1]} linearOther {_slowReadsBySource[2]} blockLinear {_slowReadsBySource[3]})");
'''
SUMMARY_END_NEW = '''                    $"{_slowReadsBySource[1]} linearOther {_slowReadsBySource[2]} blockLinear {_slowReadsBySource[3]}); " +
                    // RewindBox (adapt_gpu_flush_attribution)
                    $"GPU-thread texture flushes {System.Threading.Interlocked.Read(ref Image.TextureGroup.GpuThreadFlushes)} (" +
                    $"{Milliseconds(System.Threading.Interlocked.Read(ref Image.TextureGroup.GpuThreadFlushTicks))} ms, max " +
                    $"{Milliseconds(System.Threading.Interlocked.Read(ref Image.TextureGroup.GpuThreadFlushMaxTicks))} ms)");
'''

SOURCE_OLD = '''                long readStart = Stopwatch.GetTimestamp();
                bool preciseSource = GraphicsConfig.HogwartsDmaRegionUpload &&
                    SignalPreciseRead(memoryManager, srcGpuVa + (ulong)srcBaseOffset, (ulong)srcSize);
                using ReadOnlyRegion srcRegion = memoryManager.GetReadOnlyRegion(srcGpuVa + (ulong)srcBaseOffset, srcSize, !preciseSource);
                NoteGuestMemoryAccess(readStart, write: false);
'''
SOURCE_NEW = '''                Image.TextureGroup.GuestAccessSite = Image.TextureGroup.GuestAccessSourceRead; // RewindBox (adapt_gpu_flush_attribution)
                long readStart = Stopwatch.GetTimestamp();
                bool preciseSource = GraphicsConfig.HogwartsDmaRegionUpload &&
                    SignalPreciseRead(memoryManager, srcGpuVa + (ulong)srcBaseOffset, (ulong)srcSize);
                using ReadOnlyRegion srcRegion = memoryManager.GetReadOnlyRegion(srcGpuVa + (ulong)srcBaseOffset, srcSize, !preciseSource);
                NoteGuestMemoryAccess(readStart, write: false);
                Image.TextureGroup.GuestAccessSite = Image.TextureGroup.GuestAccessDmaOther;
'''

MATCH_OLD = '''                        // No layout conversion has to be performed, just copy the data entirely.
                        memoryManager.Write(dstGpuVa + (ulong)dstBaseOffset, srcSpan);
                        return;
'''
MATCH_NEW = '''                        // No layout conversion has to be performed, just copy the data entirely.
                        Image.TextureGroup.GuestAccessSite = Image.TextureGroup.GuestAccessDestinationWrite; // RewindBox (adapt_gpu_flush_attribution)
                        memoryManager.Write(dstGpuVa + (ulong)dstBaseOffset, srcSpan);
                        return;
'''

DESTINATION_OLD = '''                bool preciseDestination = trackDestination &&
                    SignalPreciseRead(memoryManager, dstGpuVa + (ulong)dstBaseOffset, (ulong)dstSize);
                memoryManager.ReadInto(dstGpuVa + (ulong)dstBaseOffset, dstSpan, trackDestination && !preciseDestination);
'''
DESTINATION_NEW = '''                // RewindBox (adapt_gpu_flush_attribution): the destination read, timed as the source read is.
                Image.TextureGroup.GuestAccessSite = Image.TextureGroup.GuestAccessDestinationRead;
                long destinationReadStart = Stopwatch.GetTimestamp();
                bool preciseDestination = trackDestination &&
                    SignalPreciseRead(memoryManager, dstGpuVa + (ulong)dstBaseOffset, (ulong)dstSize);
                memoryManager.ReadInto(dstGpuVa + (ulong)dstBaseOffset, dstSpan, trackDestination && !preciseDestination);

                if (Stopwatch.GetTimestamp() - destinationReadStart > SlowGuestAccessTicks)
                {
                    _slowDestinationReads++;
                }

                Image.TextureGroup.GuestAccessSite = Image.TextureGroup.GuestAccessDmaOther;
'''

WRITE_OLD = '''                long writeStart = Stopwatch.GetTimestamp();
'''
WRITE_NEW = '''                Image.TextureGroup.GuestAccessSite = Image.TextureGroup.GuestAccessDestinationWrite; // RewindBox (adapt_gpu_flush_attribution)
                long writeStart = Stopwatch.GetTimestamp();
'''

FILL_OLD = '''                    // Fast path for clears when remap is enabled.
                    memoryManager.Physical.BufferCache.ClearBuffer(memoryManager, dstGpuVa, size * 4, _state.State.SetRemapConstA);
'''
FILL_NEW = '''                    // Fast path for clears when remap is enabled.
                    Image.TextureGroup.GuestAccessSite = Image.TextureGroup.GuestAccessFill; // RewindBox (adapt_gpu_flush_attribution)
                    memoryManager.Physical.BufferCache.ClearBuffer(memoryManager, dstGpuVa, size * 4, _state.State.SetRemapConstA);
'''

LINE_OLD = '''                    bool srcIsPitchKind = memoryManager.GetKind(srcGpuVa).IsPitch();
'''
LINE_NEW = '''                    Image.TextureGroup.GuestAccessSite = Image.TextureGroup.GuestAccessLineCopy; // RewindBox (adapt_gpu_flush_attribution)
                    bool srcIsPitchKind = memoryManager.GetKind(srcGpuVa).IsPitch();
'''

LAUNCH_OLD = '''            using (PD.Track(PD.Work.Dma)) DmaCopy(argument);
            ReleaseSemaphore(argument);
'''
LAUNCH_NEW = '''            // RewindBox (adapt_gpu_flush_attribution): the copy's accesses are "DMA (other)" until it names one; the site is
            // cleared after every copy, also one that throws.
            Image.TextureGroup.GuestAccessSite = Image.TextureGroup.GuestAccessDmaOther;

            try
            {
                using (PD.Track(PD.Work.Dma)) DmaCopy(argument);
            }
            finally
            {
                Image.TextureGroup.GuestAccessSite = Image.TextureGroup.GuestAccessNone;
            }

            ReleaseSemaphore(argument);
'''

PAIRS = ((GROUP, COUNTERS_OLD, COUNTERS_NEW), (GROUP, FLUSH_START_OLD, FLUSH_START_NEW), (GROUP, FLUSH_END_OLD, FLUSH_END_NEW),
         (DMA, FIELD_OLD, FIELD_NEW), (DMA, SUMMARY_OLD, SUMMARY_NEW), (DMA, SUMMARY_END_OLD, SUMMARY_END_NEW),
         (DMA, SOURCE_OLD, SOURCE_NEW), (DMA, MATCH_OLD, MATCH_NEW), (DMA, DESTINATION_OLD, DESTINATION_NEW),
         (DMA, WRITE_OLD, WRITE_NEW), (DMA, FILL_OLD, FILL_NEW), (DMA, LINE_OLD, LINE_NEW), (DMA, LAUNCH_OLD, LAUNCH_NEW))


def apply(source):
    paths = {name: source / name for name in BASELINE}
    for name, expected in BASELINE.items():  # empty when the adapter control reverses this adapter
        assert hashlib.sha256(paths[name].read_bytes()).hexdigest() == expected, name
    for name, old, new in PAIRS:
        once(source / name, old, new)
    return list(paths.values())
