"""On Apple platforms the audio renderer's period and the compositor's display interval end in one kernel timed wait.

What the code shows (the preparation of Core d3b12f1cc; no new counter):
- AudioRendererManager waits for the end of each DSP period (Constants.AudioProcessorMaxUpdateTimeTarget, 5 ms) in
  AudioProcessor.Wait, by polling _event.WaitOne(1) until the period's deadline. Nothing ever sets that event: each
  call is a 1 ms timed wait, so the thread wakes about five times a period (some 1 000 times a second for 200 periods),
  and the period ends up to a millisecond after its deadline (the wait's granularity);
- the compositor (SurfaceFlinger.HandleComposition) waits for the next display interval with
  PreciseSleepHelper.SleepUntilTimePoint (a millisecond wait on an event nothing sets, then a nanosleep), then either a
  final approach (PreciseSleepHelper.SpinWaitUntilTimePoint, mach_wait_until on Apple since adapt_darwin_timed_waits)
  or another millisecond wait: three wake-ups an interval to reach one deadline;
- adapt_darwin_timed_waits already made the guest timer thread and the compositor's final approach one kernel timed wait
  (DarwinTimedWait.WaitUntil: mach_wait_until on the host clock, ended at the deadline, never later by design).

Change (every title, Apple platforms only):
- PreciseSleepHelper.TryWaitUntilTimePoint (public): DarwinTimedWait.WaitUntil where DarwinTimedWait applies, false
  elsewhere or when the wait could not be made;
- AudioProcessor.Wait: while the period's deadline is ahead, one such wait until it; the 1 ms wait only where that one
  returned false. The loop, its deadline and its accounting (DspPeriod, _lastTime) are unchanged;
- SurfaceFlinger: before its usual waits, one such wait until the end of the interval, after which the interval is
  measured again; the usual waits then only run if time is still left (a wait that ended early, or another platform).

What stays: every deadline (the same host times), the catch-up of the DSP (skips, bounds), the swap interval, the vsync
signal and composition order, the 1 ms and nanosleep waits on other platforms and as fallbacks.

Not measured: no iPhone has run this code. Expected: about 800 fewer wake-ups a second of the audio renderer manager and
two fewer per display interval of the compositor, and DSP periods that end at their deadline rather than up to a
millisecond after it. Read on a later capture: the audio pacing lines (period lateness, skips) and the threads' CPU.

Rollback: remove this adapter from prepare_embedded.py. Fail closed on drift.
"""
import hashlib

from adapt_session import once

HELPER = 'src/Ryujinx.Common/PreciseSleep/PreciseSleepHelper.cs'
PROCESSOR = 'src/Ryujinx.Audio/Renderer/Dsp/AudioProcessor.cs'
COMPOSER = 'src/Ryujinx.HLE/HOS/Services/SurfaceFlinger/SurfaceFlinger.cs'
# The preparation of Core d3b12f1cc: the files as the adapters before this one leave them.
BASELINE = {
    HELPER: 'ba1adf901ecda76596bc8db2f838594d8a3b1594f788d0881d1108ea96b460dc',
    PROCESSOR: '087e526bd7e77f7367071f3aaba05ee6be5de200700d46ceb3c4ea1780b7f9ad',
    COMPOSER: '0f22da6f9b33d918828c937520ad06697fbb428ccb62ab81a17231b9741feb41',
}

HELPER_OLD = '''            while (PerformanceCounter.ElapsedTicks < timePoint)
            {
                Thread.SpinWait(5);
            }
        }
    }
'''
HELPER_NEW = '''            while (PerformanceCounter.ElapsedTicks < timePoint)
            {
                Thread.SpinWait(5);
            }
        }

        /// <summary>
        /// RewindBox (adapt_apple_period_waits): on Apple platforms, sleeps until the host time (Stopwatch ticks) in one
        /// kernel timed wait. False on other platforms, or when that wait could not be made: the caller then waits as it
        /// did before.
        /// </summary>
        /// <param name="timePoint">Target timepoint in host ticks</param>
        public static bool TryWaitUntilTimePoint(long timePoint)
        {
            return DarwinTimedWait.Applies && DarwinTimedWait.WaitUntil(timePoint);
        }
    }
'''

PROCESSOR_OLD = '''            while (timeNow < _lastTime + increment)
            {
                _event.WaitOne(1);

                timeNow = PerformanceCounter.ElapsedNanoseconds;
            }
'''
PROCESSOR_NEW = '''            while (timeNow < _lastTime + increment)
            {
                // RewindBox (adapt_apple_period_waits): on Apple platforms one kernel timed wait until the period's
                // deadline (the same host time in Stopwatch ticks: ElapsedNanoseconds is ticks times 1e9 / Frequency)
                // instead of 1 ms waits polled until it; the 1 ms wait where that one cannot be made.
                long dueTicks = (long)((_lastTime + increment) * (PerformanceCounter.TicksPerSecond / 1_000_000_000.0));

                if (!Ryujinx.Common.PreciseSleep.PreciseSleepHelper.TryWaitUntilTimePoint(dueTicks))
                {
                    _event.WaitOne(1);
                }

                timeNow = PerformanceCounter.ElapsedNanoseconds;
            }
'''

COMPOSER_OLD = '''                    // Sleep if possible. If the time til the next frame is too low, spin wait instead.
                    long diff = _ticksPerFrame - (_ticks + PerformanceCounter.ElapsedTicks - ticks);
                    if (diff > 0)
'''
COMPOSER_NEW = '''                    // Sleep if possible. If the time til the next frame is too low, spin wait instead.
                    long diff = _ticksPerFrame - (_ticks + PerformanceCounter.ElapsedTicks - ticks);

                    // RewindBox (adapt_apple_period_waits): on Apple platforms one kernel timed wait until the interval
                    // ends; the waits below then only run for time still left (another platform, or a wait that ended early).
                    if (diff > 0 && PreciseSleepHelper.TryWaitUntilTimePoint(PerformanceCounter.ElapsedTicks + diff))
                    {
                        diff = _ticksPerFrame - (_ticks + PerformanceCounter.ElapsedTicks - ticks);
                    }

                    if (diff > 0)
'''

EDITS = {
    HELPER: ((HELPER_OLD, HELPER_NEW),),
    PROCESSOR: ((PROCESSOR_OLD, PROCESSOR_NEW),),
    COMPOSER: ((COMPOSER_OLD, COMPOSER_NEW),),
}


def apply(source):
    paths = {name: source / name for name in BASELINE}
    digests = list(BASELINE.items())  # empty when the adapter control reverses this adapter
    for name, expected in digests:
        assert hashlib.sha256(paths[name].read_bytes()).hexdigest() == expected, name
    for name, pairs in EDITS.items():
        for old, new in pairs:
            once(paths[name], old, new)
    return list(paths.values())
