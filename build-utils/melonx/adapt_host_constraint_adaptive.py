"""The host render and GPU threads hold their Mach time constraint only while they are the saturated stage.

IPA 866 (private journals, Hogwarts Legacy, pid 9735, Core 01eb34f0; counts only): in the heavy area the two host threads
under adapt_host_frame_constraint run 100 % of their CPU time on the two performance cores of the A18 Pro while they wait
for work most of the time (the GPU thread waits for the game's commands 49-69 % of each 5 s window, the render thread is
idle 65 %), and the game's <MainThread>, the stage the GPU thread waits for, gets 44 % of its time on performance cores,
which run at 1.3-1.6 GHz; the game's threads wait for a core 100-450 % of the CPU time they use. Replayed over every
session of the journal (5 s windows with draws): GPU thread idle 0.50-0.57 (median) without the constraint (854-857),
0.63-0.66 with it (858, 866); the game's <MainThread> on performance cores 51-54 % without it, 44-51 % with it, 70 % when
861 released the host threads; a host thread was the saturated stage (idle < 0.25) only in 853 and in 861 at Serious.
The constraint never raised the frame rate (858 against 857: 18.1 against 18.25 FPS in the heavy area).

Change (ThreadedRenderer.cs, GPFifoDevice.cs, Library.cs; EmbeddedGraphicsSettings.cs in native/melonx; every title,
"hostFrameConstraintAdaptive" true by default, false gives the previous behaviour on the same binary):
- each of the two threads adds up the time it waits for work (the render loop's idle wait, GPFifoDevice.WaitForCommands)
  and, at the 500 ms check it already makes before waiting, turns it into an idle share of the interval;
- AdaptiveDecision (a pure function): two checks in a row under 0.25 (the thread is the saturated stage) take the time
  constraint; four checks in a row over 0.40 (it waits for the others) give it back (time sharing, priority 47 through
  adapt_constraint_release_priority); at least 5 s between two transitions of a thread; a thread starts time-shared in
  its user-interactive class and takes the constraint only once saturated;
- the thermal rule is unchanged (no constraint at Serious or Critical, 10 s at Fair or below before taking it again);
- every title: the constraint follows the saturation, so it is no longer limited to Hogwarts Legacy when adaptive;
- an adaptive release leaves the thermal rule's 10 s recovery out (the state is cool; the 5 s dwell applies), a check
  that is not cool resets it as before;
- the held and released journal lines carry the idle share, the reason (adaptive or the thermal rule) and the running
  counts of adaptive transitions; adaptive transitions have their own budget of 32 lines, so the thermal rule keeps its 24.
Known limit: the GPU thread's idle share counts its wait for the game's commands only; time it is blocked on the render
thread (sync invokes, queue backpressure) counts as busy, so it may take the constraint while the render thread is the
stage that limits (which then takes it too when saturated).
Not changed: the time constraint's tuple, HostThreadQos, the guest threads, the pipeline workers, every other policy.

Verified on the host (ad hoc harness calling the production AdaptiveDecision, not committed per AGENTS.md): replayed on
every session's windows (500 ms checks, jitter 0.05), the constraint is held 0 % of the checks in 866, 3 % in 858, 20 % in
853, 46 % in 861/8383; seven synthetic sequences pass (saturation, slack, alternation, the band between the thresholds,
unknown shares); flapping 3 s on / 3 s off gives 34 transitions in 200 s, 67 without the 5 s dwell (negative control);
thresholds 0.20-0.30 / 0.35-0.45 and 1-3 / 2-8 checks leave 866 at 0 % and 861/8383 at 45-47 %.

Expected on the device (not measured): in the heavy areas of 858/866 both host threads time-shared at 47, the game's
<MainThread> back to the 51-54 % of performance cores of 854-857 or more; the constraint held when a host thread is the
saturated stage (any title). Refuted if FPS falls in the heavy area against 866 at a comparable thermal state, or if the
transitions oscillate (the journal lines). Rollback: "hostFrameConstraintAdaptive": false, or drop the adapter from
prepare_embedded.py and the plan and the key from EmbeddedGraphicsSettings.cs. Fail closed on drift.
"""
import hashlib

from adapt_session import once

RENDERER = 'src/Ryujinx.Graphics.GAL/Multithreading/ThreadedRenderer.cs'
FIFO = 'src/Ryujinx.Graphics.Gpu/Engine/GPFifo/GPFifoDevice.cs'
LIBRARY = 'src/Ryujinx.Library/Library.cs'
# The final preparation of Core 01eb34f0 with adapt_mapped_size_scan (which leaves these three files as they were).
BASELINE = {
    RENDERER: 'a39d2319c4faafc57f81c0c78a3d405a8316753bd3e41d367a2abf4463bfcbd6',
    FIFO: '021dfa05cf3b5e66e3662715b540549f74eee4d9ed3cb9e42714828bc09e5b32',
    LIBRARY: '74e0e86f1942e44450929365d6ed3509670e59b129f1b2dfe6e121567c435c2e',
}


def apply(source):
    for name, expected in BASELINE.items():
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name

    renderer = source / RENDERER
    once(renderer, '''        [ThreadStatic] private static string t_priorityNote;
''', '''        [ThreadStatic] private static string t_priorityNote;

        // RewindBox (adapt_host_constraint_adaptive): the constraint follows the thread's saturation. Idle share of each
        // 500 ms check (time waiting for work over the interval): under SaturatedIdle SaturatedChecks times in a row, the
        // thread is the saturated stage and takes the constraint; over SlackIdle SlackChecks times in a row, it waits for
        // the others and gives it back; at least DwellMs between two transitions of a thread.
        public const double SaturatedIdle = 0.25, SlackIdle = 0.40;
        public const int SaturatedChecks = 2, SlackChecks = 4;
        public const long DwellMs = 5_000;
        private static volatile bool _adaptive = true;

        public static bool Adaptive
        {
            get => _adaptive;
            set => _adaptive = value;
        }

        [ThreadStatic] private static long t_idleTicks;
        [ThreadStatic] private static long t_windowStart;
        [ThreadStatic] private static long t_lastTransition;
        [ThreadStatic] private static int t_saturatedRun;
        [ThreadStatic] private static int t_slackRun;
        [ThreadStatic] private static double t_idleShare;

        // RewindBox (adapt_host_constraint_adaptive): why this thread's transition happens ("adaptive"; null for the thermal
        // rule), and the adaptive transitions' own journal budget, so they cannot use up the thermal rule's lines; every line
        // carries the running counts.
        [ThreadStatic] private static string t_reason;
        private const int MaxAdaptiveLines = 32;
        private static int _adaptiveLines;
        private static int _adaptiveHolds;
        private static int _adaptiveReleases;

        // RewindBox (adapt_host_constraint_adaptive): the idle share of the last check and the reason on the journal lines.
        private static string AdaptiveNote()
        {
            return _adaptive ? string.Create(System.Globalization.CultureInfo.InvariantCulture,
                $"; idle {t_idleShare:0.00}, {t_reason ?? "thermal rule"}; adaptive transitions {Volatile.Read(ref _adaptiveHolds)} held, {Volatile.Read(ref _adaptiveReleases)} released") : "";
        }

        /// <summary>RewindBox (adapt_host_constraint_adaptive): start of a wait for work (0 when not measured).</summary>
        public static long IdleBegin()
        {
            return _adaptive && _enabled ? System.Diagnostics.Stopwatch.GetTimestamp() : 0;
        }

        /// <summary>RewindBox (adapt_host_constraint_adaptive): end of a wait for work started by IdleBegin.</summary>
        public static void IdleEnd(long start)
        {
            if (start != 0)
            {
                t_idleTicks += System.Diagnostics.Stopwatch.GetTimestamp() - start;
            }
        }

        /// <summary>
        /// RewindBox (adapt_host_constraint_adaptive): +1 to take the constraint, -1 to give it back, 0 to keep the thread as
        /// it is, from the idle share of the last check (negative when unknown) and the runs of saturated and slack checks.
        /// </summary>
        public static int AdaptiveDecision(bool held, double idleShare, ref int saturatedRun, ref int slackRun, long sinceTransitionMs)
        {
            if (idleShare >= 0)
            {
                if (idleShare < SaturatedIdle)
                {
                    saturatedRun++;
                    slackRun = 0;
                }
                else if (idleShare > SlackIdle)
                {
                    slackRun++;
                    saturatedRun = 0;
                }
                else
                {
                    saturatedRun = 0;
                    slackRun = 0;
                }
            }

            if (sinceTransitionMs < DwellMs)
            {
                return 0;
            }

            if (held)
            {
                return slackRun >= SlackChecks ? -1 : 0;
            }

            return saturatedRun >= SaturatedChecks ? 1 : 0;
        }
''')
    once(renderer, '''            t_nextCheck = now + CheckIntervalMs;

            if (t_state == State.Refused || (!OperatingSystem.IsIOS() && !OperatingSystem.IsMacOS() && !OperatingSystem.IsMacCatalyst()))
            {
                return;
            }
''', '''            t_nextCheck = now + CheckIntervalMs;

            // RewindBox (adapt_host_constraint_adaptive): the idle share of the interval since the last check.
            long stamp = System.Diagnostics.Stopwatch.GetTimestamp();
            double idleShare = t_windowStart != 0 && stamp > t_windowStart ? Math.Min(1.0, (double)t_idleTicks / (stamp - t_windowStart)) : -1;
            t_windowStart = stamp;
            t_idleTicks = 0;
            t_idleShare = idleShare;
            t_reason = null;
            int adaptive = _adaptive ? AdaptiveDecision(t_state == State.Held, idleShare, ref t_saturatedRun, ref t_slackRun, now - t_lastTransition) : 0;

            if (t_state == State.Refused || (!OperatingSystem.IsIOS() && !OperatingSystem.IsMacOS() && !OperatingSystem.IsMacCatalyst()))
            {
                return;
            }
''')
    once(renderer, '''                if (t_state == State.Held)
                {
                    if (!_enabled || !cool)
                    {
                        Release(thermal);
                    }

                    return;
                }

                if (!_enabled || !cool)
                {
                    t_coolSince = 0;
                    return;
                }

                if (t_state == State.Released)
                {
                    if (t_coolSince == 0)
                    {
                        t_coolSince = now;
                    }

                    if (now - t_coolSince < RecoverMs)
                    {
                        return;
                    }
                }

                Hold(thermal);''', '''                if (t_state == State.Held)
                {
                    if (!_enabled || !cool)
                    {
                        Release(thermal);
                        t_lastTransition = now;
                    }
                    else if (adaptive < 0)
                    {
                        // RewindBox (adapt_host_constraint_adaptive): the thread waits for the others. The thermal state is
                        // cool, so the thermal rule's 10 s recovery does not apply to taking the constraint again (the dwell
                        // does); a check that is not cool resets it.
                        t_reason = "adaptive";
                        Interlocked.Increment(ref _adaptiveReleases);
                        Release(thermal);
                        t_reason = null;
                        t_lastTransition = now;
                        t_coolSince = now - RecoverMs;
                    }

                    return;
                }

                if (!_enabled || !cool)
                {
                    t_coolSince = 0;
                    return;
                }

                if (t_state == State.Released)
                {
                    if (t_coolSince == 0)
                    {
                        t_coolSince = now;
                    }

                    if (now - t_coolSince < RecoverMs)
                    {
                        return;
                    }
                }

                // RewindBox (adapt_host_constraint_adaptive): the constraint is taken only by the saturated stage.
                if (_adaptive && adaptive <= 0)
                {
                    return;
                }

                if (_adaptive)
                {
                    t_reason = "adaptive";
                    Interlocked.Increment(ref _adaptiveHolds);
                }

                Hold(thermal);
                t_reason = null;
                t_lastTransition = now;''')
    once(renderer, '''                    $"constraint {Milliseconds(effective[2]):0.0} ms, preemptible {effective[3]}, read back; thermal state {thermal}"));''',
         '''                    $"constraint {Milliseconds(effective[2]):0.0} ms, preemptible {effective[3]}, read back; thermal state {thermal}") +
                    AdaptiveNote());''')
    once(renderer, '''            Note("released", $"{Thread.CurrentThread.Name}: thermal state {thermal}, time sharing {result}, {t_priorityNote}");''',
         '''            Note("released", $"{Thread.CurrentThread.Name}: thermal state {thermal}, time sharing {result}, {t_priorityNote}" + AdaptiveNote());''')
    once(renderer, '''        private static void Note(string status, string detail)
        {
            if (Interlocked.Increment(ref _lines) > MaxLines)
            {
                return;
            }''', '''        private static void Note(string status, string detail)
        {
            // RewindBox (adapt_host_constraint_adaptive): adaptive transitions count against their own budget.
            if (t_reason != null ? Interlocked.Increment(ref _adaptiveLines) > MaxAdaptiveLines : Interlocked.Increment(ref _lines) > MaxLines)
            {
                return;
            }''')
    once(renderer, '''                using (PD.Measure(PD.Phase.RenderIdle))
                {
                    if (RenderWakePolicy.Threshold > 0)
                    {
                        _galWorkAvailable.Wait(RenderWakePolicy.SafetyMs);
                    }
                    else
                    {
                        _galWorkAvailable.Wait();
                    }
                }''', '''                long idleStart = HostFrameConstraint.IdleBegin(); // RewindBox (adapt_host_constraint_adaptive)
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
                }
                HostFrameConstraint.IdleEnd(idleStart);''')

    fifo = source / FIFO
    once(fifo, '''            using var waitMeasurement = PD.Measure(PD.Phase.GpuFifoWait);
            return _event.WaitOne(_context.HasQueuedSyncpoints ? 1 : 8) && !_commandBufferQueue.IsEmpty;''',
         '''            using var waitMeasurement = PD.Measure(PD.Phase.GpuFifoWait);
            // RewindBox (adapt_host_constraint_adaptive): the time waiting for commands is this thread's idle time.
            long idleStart = Ryujinx.Graphics.GAL.Multithreading.HostFrameConstraint.IdleBegin();
            bool signalled = _event.WaitOne(_context.HasQueuedSyncpoints ? 1 : 8);
            Ryujinx.Graphics.GAL.Multithreading.HostFrameConstraint.IdleEnd(idleStart);
            return signalled && !_commandBufferQueue.IsEmpty;''')

    library = source / LIBRARY
    once(library, '''            Ryujinx.Graphics.GAL.Multithreading.HostFrameConstraint.Enabled = EmbeddedGraphics.HostFrameConstraint && hogwarts;
''', '''            // RewindBox (adapt_host_constraint_adaptive): adaptive, the constraint follows the host threads' saturation, so it
            // applies to every title ("hostFrameConstraintAdaptive", on by default; off: Hogwarts Legacy only, held while cool).
            Ryujinx.Graphics.GAL.Multithreading.HostFrameConstraint.Adaptive = EmbeddedGraphics.HostFrameConstraintAdaptive;
            Ryujinx.Graphics.GAL.Multithreading.HostFrameConstraint.Enabled = EmbeddedGraphics.HostFrameConstraint &&
                (hogwarts || EmbeddedGraphics.HostFrameConstraintAdaptive);
''')
    return [renderer, fifo, library]
