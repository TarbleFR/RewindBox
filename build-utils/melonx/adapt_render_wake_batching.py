"""The GPU thread wakes the render thread once per batch of queued commands, not at every command that finds it idle.

IPA 861 (private journals, Hogwarts Legacy, pid 8383, Core 9540bdcf; counts only): in the 80.7 s of heavy windows the core
diagnostics count 563 007 renderIdle waits of the render thread (about 7 000 a second, 62 us idle each) for as many drains.
ThreadedRenderer.QueueCommand sets _galWorkAvailable whenever the command count goes from 0 to 1: as soon as the render thread
has drained the queue, the next command wakes it again, a kernel wake on the GPU thread (the producer) and a context switch
on the render thread, which runs under a Mach time constraint at Nominal and Fair and so preempts a guest thread each time.
The process made 29 000-36 000 context switches a second in the heavy area (sw=); the GPU thread is one of the two saturated
host stages there.

Host bench (the production ThreadedRenderer around a recording backend, the prepared tree's TextureManager /
TextureBindingsManager / TextureBindingsArrayCache on guest memory as the GPU loop, 14 texture bindings changed per draw,
200 000 draws plus warm-up): render-thread wakes 1 028 709 -> 108 804 with a batch of 16 commands (-89 %) and 27 227 with 64
(-97 %); GPU-thread time per draw 6.95 -> 4.06 us (16) and 3.20 us (64); with nothing changing between draws, unchanged.

Change (ThreadedRenderer.cs, ThreadedHelpers.cs, AsyncWorkQueue.cs, GPFifoDevice.cs, Library.cs; EmbeddedGraphicsSettings.cs
in native/melonx; every title, "renderWakeBatching" true by default, false gives the previous behaviour on the same binary):
- QueueCommand arms a wake at the 0 -> 1 transition and wakes the render thread when 32 commands are queued; every point that
  waits for the render thread wakes it first: InvokeCommand (always), WaitForFrame, the full-ring back-pressure, the drain
  wait (FlushThreadedCommands), WaitSync (sync availability), GetBufferData off the GPU thread (MapBufferBlocking), the waits
  for a resource the render thread creates (ThreadedHelpers), CreateSync (a guest may wait on it), and the GPU thread before
  it waits for guest commands (GPFifoDevice.WaitForCommands);
- safety net: while batching, the render thread's idle wait is bounded (4 ms) and the queue is read again after it, so a
  command left behind by a path not listed above runs at most 4 ms late instead of waiting for the next batch;
- AdaptiveSpinEvent gains a bounded wait (the event's own wait with a timeout, no spin).
Not changed: the command ring, its order, batch size of a drain (32), interrupts (they set the event themselves), the
render thread's work, priorities and time constraint, every other engine.

Expected on the device (not measured): render-thread wakes about a tenth of IPA 861's 7 000 a second, fewer context switches
(sw=), GPU-thread time per draw lower in the heavy area; latency added to a queued command at most the time to queue 32
commands or 4 ms when nothing else wakes the thread. Refuted if a stall appears (a wait that only the safety net ends shows as
4 ms steps in the sync and invoke waits) or if FPS falls. Rollback: "renderWakeBatching": false, or drop the adapter from
prepare_embedded.py and the plan, and the key from EmbeddedGraphicsSettings.cs. Fail closed on drift.
"""
import hashlib

from adapt_session import once

RENDERER = 'src/Ryujinx.Graphics.GAL/Multithreading/ThreadedRenderer.cs'
HELPERS = 'src/Ryujinx.Graphics.GAL/Multithreading/ThreadedHelpers.cs'
EVENT = 'src/Ryujinx.Common/AsyncWorkQueue.cs'
FIFO = 'src/Ryujinx.Graphics.Gpu/Engine/GPFifo/GPFifoDevice.cs'
LIBRARY = 'src/Ryujinx.Library/Library.cs'
BASELINE = {
    RENDERER: 'd23c196362984312ea8831b80958e29fcd78e3d8bfbfc2ab1c21057fbc1caab3',
    HELPERS: 'f4461d704e335701d2872304b164b28de083165af9299554e983b7f0b70495ca',
    EVENT: '2fdd05f97ce2983a4bd6eccb07af56246b934d3ee23610522de41cbfd70cf024',
    FIFO: '7120a1e56f116ef2912fec7768884bac1aafa92eb7caaeff75cbc0b70c22eb22',
    # adapt_descriptor_first_pool leaves Library.cs as adapt_array_bind_dedup's output.
    LIBRARY: 'a536a1d108091b2abcb59911edd9f487aa4455d1bf4f9e4cdef8c7a3f770f884',
}


def apply(source):
    for name, expected in BASELINE.items():
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name

    renderer = source / RENDERER
    once(renderer, '''        internal void QueueCommand()
        {
            ThrowIfFailed();
            int result = Interlocked.Increment(ref _commandCount);

            if (result == 1)
            {
                _galWorkAvailable.Set();
            }
        }''', '''        // RewindBox (adapt_render_wake_batching): a wake armed by the 0 -> 1 transition and not yet given.
        private volatile bool _wakeArmed;

        /// <summary>
        /// RewindBox (adapt_render_wake_batching): gives the render thread the wake a batch has armed, if any. Called by every
        /// path that waits for the render thread, and by the GPU thread before it waits for guest commands.
        /// </summary>
        public void WakeRenderThread()
        {
            if (_wakeArmed)
            {
                _wakeArmed = false;
                _galWorkAvailable.Set();
            }
        }

        internal void QueueCommand()
        {
            ThrowIfFailed();
            int result = Interlocked.Increment(ref _commandCount);
            int threshold = RenderWakePolicy.Threshold;

            if (threshold <= 0)
            {
                if (result == 1)
                {
                    _galWorkAvailable.Set();
                }

                return;
            }

            // RewindBox (adapt_render_wake_batching): the render thread is woken once per batch of queued commands.
            if (result == 1)
            {
                _wakeArmed = true;
            }

            if (result >= threshold)
            {
                WakeRenderThread();
            }
        }''')
    once(renderer, '''            QueueCommand();

            // QueueCommand checks after Reset, so a previously published''', '''            QueueCommand();
            _wakeArmed = true; // RewindBox (adapt_render_wake_batching): the invoked command runs now
            WakeRenderThread();

            // QueueCommand checks after Reset, so a previously published''')
    once(renderer, '''        internal void WaitForFrame()
        {
            ThrowIfFailed();
''', '''        internal void WaitForFrame()
        {
            ThrowIfFailed();
            WakeRenderThread(); // RewindBox (adapt_render_wake_batching)
''')
    once(renderer, '''                ThrowIfFailed();
                using (PD.Measure(PD.Phase.QueueBackpressure)) Thread.Sleep(1);''', '''                ThrowIfFailed();
                WakeRenderThread(); // RewindBox (adapt_render_wake_batching)
                using (PD.Measure(PD.Phase.QueueBackpressure)) Thread.Sleep(1);''')
    once(renderer, '''        public void FlushThreadedCommands()
        {
            ThrowIfFailed();
''', '''        public void FlushThreadedCommands()
        {
            ThrowIfFailed();
            WakeRenderThread(); // RewindBox (adapt_render_wake_batching)
''')
    text = renderer.read_text(encoding='utf-8-sig')
    old_map = 'return _baseRenderer.GetBufferData(Buffers.MapBufferBlocking(buffer), offset, size);'
    assert text.count(old_map) == 2, text.count(old_map)
    renderer.write_text(text.replace(old_map, 'WakeRenderThread(); // RewindBox (adapt_render_wake_batching)\n' +
                                     '                ' + old_map, 1).replace(
        '\n            ' + old_map, '\n            WakeRenderThread(); // RewindBox (adapt_render_wake_batching)\n            ' + old_map, 1),
        encoding='utf-8')
    once(renderer, '''            Sync.WaitSyncAvailability(id);''', '''            WakeRenderThread(); // RewindBox (adapt_render_wake_batching)
            Sync.WaitSyncAvailability(id);''')
    once(renderer, '''            New<CreateSyncCommand>()->Set(id, strict);
            QueueCommand();''', '''            New<CreateSyncCommand>()->Set(id, strict);
            QueueCommand();
            WakeRenderThread(); // RewindBox (adapt_render_wake_batching): a guest may wait on it''')
    once(renderer, '''                using (PD.Measure(PD.Phase.RenderIdle)) _galWorkAvailable.Wait();''', '''                // RewindBox (adapt_render_wake_batching): while batching, the idle wait is bounded (safety net) and the queue is
                // read again after it.
                using (PD.Measure(PD.Phase.RenderIdle))
                {
                    if (RenderWakePolicy.Threshold > 0)
                    {
                        _galWorkAvailable.Wait(RenderWakePolicy.SafetyMs);
                    }
                    else
                    {
                        _galWorkAvailable.Wait();
                    }
                }''')
    once(renderer, '''    public static unsafe partial class HostFrameConstraint
    {''', '''    /// <summary>
    /// RewindBox (adapt_render_wake_batching): queued commands per render-thread wake ("renderWakeBatching", every title, on by
    /// default: 32; 0 wakes at every 0 -> 1 transition, as before), and the bound of the render thread's idle wait meanwhile.
    /// </summary>
    public static class RenderWakePolicy
    {
        public static int Threshold { get; set; } = 32;
        public const int SafetyMs = 4;
    }

    public static unsafe partial class HostFrameConstraint
    {''')

    helpers = source / HELPERS
    text = helpers.read_text(encoding='utf-8-sig')
    old_throw = '''            renderer.ThrowIfFailed();
            Span<SpinWait> spinWait = stackalloc SpinWait[1];
'''
    assert text.count(old_throw) == 2, text.count(old_throw)
    helpers.write_text(text.replace(old_throw, '''            renderer.ThrowIfFailed();
            renderer.WakeRenderThread(); // RewindBox (adapt_render_wake_batching): the render thread creates what is waited for
            Span<SpinWait> spinWait = stackalloc SpinWait[1];
'''), encoding='utf-8')

    event = source / EVENT
    once(event, '''        public void Reset() => _event.Reset();
''', '''        public void Reset() => _event.Reset();

        // RewindBox (adapt_render_wake_batching): a bounded wait, without the spin (the render thread's safety net).
        public bool Wait(int millisecondsTimeout)
        {
            return _event.IsSet || _event.Wait(millisecondsTimeout);
        }
''')

    fifo = source / FIFO
    once(fifo, '''            using var waitMeasurement = PD.Measure(PD.Phase.GpuFifoWait);''', '''            // RewindBox (adapt_render_wake_batching): the commands of the last batch run while this thread waits.
            (_context.Renderer as Ryujinx.Graphics.GAL.Multithreading.ThreadedRenderer)?.WakeRenderThread();
            using var waitMeasurement = PD.Measure(PD.Phase.GpuFifoWait);''')

    library = source / LIBRARY
    once(library, '''            Ryujinx.Graphics.Gpu.Image.ArrayBindDedupPolicy.Enabled = EmbeddedGraphics.ArrayBindDedup;
''', '''            Ryujinx.Graphics.Gpu.Image.ArrayBindDedupPolicy.Enabled = EmbeddedGraphics.ArrayBindDedup;
            // RewindBox (adapt_render_wake_batching): the render thread is woken once per batch of 32 queued commands
            // ("renderWakeBatching", every title, on by default).
            Ryujinx.Graphics.GAL.Multithreading.RenderWakePolicy.Threshold = EmbeddedGraphics.RenderWakeBatching ? 32 : 0;
''')
    return [renderer, helpers, event, fifo, library]
