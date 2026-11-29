"""IPA 854 (Hogwarts Legacy, PID 5211): after a host stall, the audio DSP catches up instead of dropping its periods.

IPA 854 performance journal (given by the maintainer, 203 s): 1085 late DSP periods (7385.2 ms), 821 skipped DSP periods,
272 host starvations (5178.3 ms), with 132 gen0 and 86 gen1 collections (pauses up to 58.7 and 134.9 ms).

AudioProcessor.Wait (upstream Ryujinx) paces the DSP by the wall clock and, when its estimate of the frames not yet
played exceeds MaxBufferedFrames (5), skips down to TargetBufferedFrames (3): after any stall over about 20 ms (a
collection suspends the DSP and the guest's audio thread), the periods the stall covered are not rendered but dropped,
and the AVAudioPlayerNode, whose cushion played meanwhile, is left with at most 15 ms: the next stall is heard. A larger
host start lead changes nothing: the skip drains it (tools/melonx/audio_cushion_sim.py, policy "dsp 5/3 lead 40"), and
re-buffering after a starvation trades short gaps for longer ones (+5 to +7 % silence in that model).

Change (AudioProcessor.cs only, every title; no resampling, duplication, silence padding or pacing change): the bounds
adapt to the stalls the title actually has. Each skip raises the bound that triggers a skip by one frame, up to five
(10 periods, 50 ms), and the target it skips down to with it, up to three (6 periods, 30 ms: MaxTargetExtraFrames, a
wider hysteresis); twenty seconds without a skip lower them by one frame, down to 5/3 again. A title without stalls
never leaves 5/3. The decision is a pure static method (CatchUp) so that its sequence can be checked against the model.
One journal line when the bounds reach a new maximum for the session.

Model (tools/melonx/audio_cushion_sim.py, 5 seeds, IPA 854 stall counts; output latency is the queued audio at each
block's arrival): starved time 867 -> 416 ms per minute, skipped periods 644 -> 288, output latency p50 18.6 -> 32.6
ms, max 29 -> 52 ms. With the stalls in bursts (70 % of them in 15 % of the time): 988 -> 517 ms/min, p50 18.1 -> 33.6
ms. Phase 2 counter-review: the first version (target raised with the bound, up to 10/8) left p50 at 39.8 ms (40.4 in
bursts) for 347 ms/min (430): the cap keeps 81 to 87 % of its starvation gain for a third less added latency, p99 and
max unchanged. The decay (5, 10 or 20 s) changes nothing at IPA 854's rate of stalls (about one collection a second
keeps the bounds up); the latency pays for covering gen1 pauses (48.9 ms mean): fewer and shorter collections are what
lowers both (removing 95 % of the late DSP wake-ups in the model leaves both nearly unchanged). Not measured on an
iPhone: the per-second "audio" fields of MeloNX-performance.log are the measurement that counts.
"""
import hashlib

from adapt_session import once

PROCESSOR = 'src/Ryujinx.Audio/Renderer/Dsp/AudioProcessor.cs'
BASELINE = {PROCESSOR: '508ae3106a3c746d51ea850e737f4428fa170893985ac08f274481055fa5f6b8'}

PATCHES = (
    ('''        private const int MaxBufferedFrames = 5;
        private const int TargetBufferedFrames = 3;
''', '''        private const int MaxBufferedFrames = 5;
        private const int TargetBufferedFrames = 3;
        // RewindBox (adapt_audio_catchup_bounds): frames added to both bounds after skips, at most MaxExtraFrames, one
        // removed after ExtraDecayNs without a skip.
        internal const int MaxExtraFrames = 5;
        // At most this many of those frames are added to the target (a skip leaves at most 6 periods queued, 30 ms).
        internal const int MaxTargetExtraFrames = 3;
        internal const long ExtraDecayNs = 20_000_000_000;
        private int _extraFrames;
        private long _extraChangedNs;
        private int _extraReported;
'''),
    ('''            // If we've entered a situation where a lot of buffers will be queued on the backend,
            // Skip some audio frames so that playback can catch up.
            if (bufferedFrames > MaxBufferedFrames)
            {
                // Skip a few frames so that we're not too far behind. (the target number of frames)
                EmbeddedAudioPacing.DspSkipped(bufferedFrames - TargetBufferedFrames, _lastTime + increment);
                _lastTime += increment * (bufferedFrames - TargetBufferedFrames);
            }
''', '''            // If we've entered a situation where a lot of buffers will be queued on the backend,
            // Skip some audio frames so that playback can catch up.
            // RewindBox (adapt_audio_catchup_bounds): within bounds that grow with the stalls this title has.
            long skip = CatchUp(bufferedFrames, timeNow, ref _extraFrames, ref _extraChangedNs);

            if (skip > 0)
            {
                // Skip a few frames so that we're not too far behind. (the target number of frames)
                EmbeddedAudioPacing.DspSkipped(skip, _lastTime + increment);
                _lastTime += increment * skip;
            }

            if (_extraFrames > _extraReported)
            {
                _extraReported = _extraFrames;
                Ryujinx.Common.EmbeddedLaunchDiagnostics.Record("audio", "catchUpBounds",
                    detail: $"DSP catch-up bounds {MaxBufferedFrames + _extraFrames}/{TargetBufferedFrames + Math.Min(_extraFrames, MaxTargetExtraFrames)} periods after host stalls (adapt_audio_catchup_bounds)");
            }
'''),
    ('''        private void StartThread()
        {''', '''        // RewindBox (adapt_audio_catchup_bounds): the periods to skip for `bufferedFrames` not yet played at `nowNs`; a skip
        // first raises both bounds by one frame (at most MaxExtraFrames; the target by MaxTargetExtraFrames at most),
        // ExtraDecayNs without one lowers them by one frame.
        internal static long CatchUp(long bufferedFrames, long nowNs, ref int extraFrames, ref long changedNs)
        {
            if (extraFrames != 0 && nowNs - changedNs >= ExtraDecayNs)
            {
                extraFrames--;
                changedNs = nowNs;
            }

            if (bufferedFrames <= MaxBufferedFrames + extraFrames)
            {
                return 0;
            }

            if (extraFrames < MaxExtraFrames)
            {
                extraFrames++;
            }

            changedNs = nowNs;

            return bufferedFrames > MaxBufferedFrames + extraFrames
                ? bufferedFrames - (TargetBufferedFrames + Math.Min(extraFrames, MaxTargetExtraFrames))
                : 0;
        }

        private void StartThread()
        {'''),
)


def apply(source):
    for name, expected in BASELINE.items():
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name
    path = source / PROCESSOR
    for old, new in PATCHES:
        once(path, old, new)
    return [path]
