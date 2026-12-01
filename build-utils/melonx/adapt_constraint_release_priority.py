"""Hogwarts Legacy: the render and GPU threads that leave the time constraint get the user-interactive priority back.

IPA 861 (private journals, Hogwarts Legacy, pid 8383, Core 9540bdcf; counts only). At t = 88 s the device reached Serious and
adapt_host_frame_constraint released the time constraint of GPU.MainThread and NeoStation.MeloNX.Render ("time sharing 0").
Its documented intent is "time sharing and the user-interactive class"; the class did not come back: the same second the
engine logged "pthread_set_qos_class_self_np returned 1" (EPERM) on GPU.MainThread, and every later cpu= line lists both
threads at priority 31 (t = 93, 108, 123: GPU.MainThread 28/31, 35/31, 48/31; the render thread 27/31, 33/31, 45/31) under
the guest's threads at 47 (<MainThread>, <RenderThread_1>, <RHIThread>), while the process's threads waited for a core
44-336 % of the CPU time they used (hw= fourth field). Per draw, the core windows give the GPU thread 13.0 us of dispatch
before the release (t = 57-83 s, 838 380 draws, time constraint held) and 45.5 us after it (t = 96-132 s, 690 432 draws), the
render thread 12.2 and 43.7 us, with the performance cores at 1.6-2.2 GHz in both stretches: busy 4.3-4.9 s and 3.9-4.5 s of
each 5 s after it, the two threads became the saturated stages, at the lowest priority of the frame's chain, for the 42 s
left (17.3 FPS median at Serious, none at 29 or above, against 22.5 at Fair). Before the time constraint (IPA 854, 855: the two threads at user-interactive QoS the whole session), the Serious
stretches ran at 20.9 and 22.1 FPS median against 19.8 and 23.6 at Fair.

Cause: XNU removes a thread's QoS when another scheduling policy is applied to it (thread_policy_set: "threads without
static_param set reset their QoS when other policies are applied"), and bsdthread_set_self refuses a QoS to a thread without
one ("threads opted out of QoS can't change QoS": EPERM). Once the time constraint has been held, no pthread QoS call works on
the thread again; its time-shared priority is the task's base (31) plus its precedence (importance, 0).

Change (ThreadedRenderer.cs, Library.cs; EmbeddedGraphicsSettings.cs in native/melonx; Hogwarts Legacy only through
HostFrameConstraint, "constraintReleasePriority" true by default, false gives the previous behaviour on the same binary):
- where the thread goes back to time sharing (release at Serious or Critical, a constraint set but not read back), after the
  QoS call (kept: it still works on a system that allows it), the base priority is read (thread_info,
  THREAD_SCHED_TIMESHARE_INFO); below 47, the precedence (THREAD_PRECEDENCE_POLICY) is set to 47 minus the task's base
  (base minus current importance), bounded by the thread's maximum, and the base priority read back;
- the released and refused journal lines carry the priority before and after ("priority 31 -> 47 (precedence 16, set 0)");
  an unreadable priority or a failed call leaves the thread as it is, said on the same line;
- the precedence stays while a later time constraint is held (a real-time thread's priority ignores it), so the next release
  is at 47 at once.
Not changed: when the constraint is held or released (thermal state, 500 ms checks, 10 s recovery), its tuple, the guest
threads, HostThreadQos, every other title.

Expected on the device (not measured; read on the next session): the released lines say "-> 47"; at Serious the cpu= lines list
GPU.MainThread and NeoStation.MeloNX.Render at 47 instead of 31; FPS and frames over 50 ms at Serious close to Fair's (estimate
from IPA 854/855 and 861: Serious median about 20-22 FPS instead of 17.3). Thermal: the same class as IPA 854/855 at Serious,
which reached no Critical state. Refuted if the lines read 47 and Serious FPS does not rise, or if Critical appears where
Serious held. Rollback: "constraintReleasePriority": false, or drop the adapter from prepare_embedded.py and the plan and the
key from EmbeddedGraphicsSettings.cs. Fail closed on drift.
"""
import hashlib

from adapt_session import once

RENDERER = 'src/Ryujinx.Graphics.GAL/Multithreading/ThreadedRenderer.cs'
LIBRARY = 'src/Ryujinx.Library/Library.cs'
# The final preparation with adapt_queue_global_priority (Library.cs carries its policy line).
BASELINE = {
    RENDERER: '7525cc53a93296972c206eb91773c186358ffef7f75f6dd7c24984fea6405045',
    LIBRARY: '516a28823c8465d4aa934e9a560b3d531739a371ef8e1f40429c547397b82fed',
}


def apply(source):
    for name, expected in BASELINE.items():
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name

    renderer = source / RENDERER
    once(renderer, '''        [ThreadStatic] private static long t_coolSince;
''', '''        [ThreadStatic] private static long t_coolSince;

        // RewindBox (adapt_constraint_release_priority): the kernel removed the thread's QoS with the time constraint and refuses
        // it back (pthread_set_qos_class_self_np: EPERM, IPA 861), so a released thread fell to the task's base priority (31),
        // under the guest's user-interactive threads (47). Its precedence brings the time-shared base priority back to 47.
        public const int ReleasedPriority = 47;
        private const uint PrecedencePolicy = 3, PrecedencePolicyCount = 1;
        private const uint SchedTimeshareInfo = 10, TimeshareInfoCount = 5;
        private static volatile bool _releasePriority = true;

        public static bool ReleasePriority
        {
            get => _releasePriority;
            set => _releasePriority = value;
        }

        [ThreadStatic] private static string t_priorityNote;
''')
    once(renderer, '''        private static partial int MachTimebaseInfo(TimebaseInfo* info);
''', '''        private static partial int MachTimebaseInfo(TimebaseInfo* info);

        [LibraryImport(LibSystem, EntryPoint = "thread_info")]
        private static partial int ThreadInfo(uint thread, uint flavor, int* info, uint* count);
''')
    once(renderer, '''            Note("refused", $"{name}: set {setResult}, read {readResult}, default {getDefault}, count {count}; thermal state {thermal}");''',
         '''            Note("refused", $"{name}: set {setResult}, read {readResult}, default {getDefault}, count {count}; thermal state {thermal}" +
                (setResult == 0 ? ", " + t_priorityNote : ""));''')
    once(renderer, '''            Note("released", $"{Thread.CurrentThread.Name}: thermal state {thermal}, time sharing {result}");''',
         '''            Note("released", $"{Thread.CurrentThread.Name}: thermal state {thermal}, time sharing {result}, {t_priorityNote}");''')
    once(renderer, '''            int result = ThreadPolicySet(thread, ExtendedPolicy, timeshare, ExtendedPolicyCount);
            HostThreadQos.RaiseCurrentThread();

            return result;
        }
''', '''            int result = ThreadPolicySet(thread, ExtendedPolicy, timeshare, ExtendedPolicyCount);
            HostThreadQos.RaiseCurrentThread();
            t_priorityNote = RestorePriority(thread);

            return result;
        }

        // RewindBox (adapt_constraint_release_priority): policy_timeshare_info (max, base, current, depressed, depress) of a
        // time-shared thread; -1 when it cannot be read.
        private static int BasePriority(uint thread, out int maxPriority)
        {
            int* info = stackalloc int[(int)TimeshareInfoCount];
            uint count = TimeshareInfoCount;
            maxPriority = 0;

            if (ThreadInfo(thread, SchedTimeshareInfo, info, &count) != 0 || count < 3)
            {
                return -1;
            }

            maxPriority = info[0];

            return info[1];
        }

        // A time-shared thread without QoS runs at the task's base plus its precedence: the precedence is set so that the base
        // priority is ReleasedPriority (bounded by the thread's maximum), then read back. Nothing changes when it is already
        // there, when disabled, or when a value cannot be read.
        private static string RestorePriority(uint thread)
        {
            try
            {
                int before = BasePriority(thread, out int maxPriority);

                if (before < 0)
                {
                    return "priority unread";
                }

                if (before >= ReleasedPriority || !_releasePriority)
                {
                    return $"priority {before}";
                }

                int* precedence = stackalloc int[(int)PrecedencePolicyCount];
                uint count = PrecedencePolicyCount;
                int getDefault = 0; // in: the thread's own importance, not the default

                if (ThreadPolicyGet(thread, PrecedencePolicy, precedence, &count, &getDefault) != 0 || count < PrecedencePolicyCount)
                {
                    return $"priority {before}, precedence unread";
                }

                int target = maxPriority > 0 ? Math.Min(ReleasedPriority, maxPriority) : ReleasedPriority;
                int importance = target - (before - precedence[0]);
                precedence[0] = importance;
                int set = ThreadPolicySet(thread, PrecedencePolicy, precedence, PrecedencePolicyCount);
                int after = BasePriority(thread, out _);

                return $"priority {before} -> {after} (precedence {importance}, set {set})";
            }
            catch (Exception error) when (error is DllNotFoundException or EntryPointNotFoundException)
            {
                return "priority unchanged: " + error.GetType().Name;
            }
        }
''')

    library = source / LIBRARY
    once(library, '''            Ryujinx.Graphics.GAL.Multithreading.HostFrameConstraint.Enabled = EmbeddedGraphics.HostFrameConstraint && hogwarts;
''', '''            Ryujinx.Graphics.GAL.Multithreading.HostFrameConstraint.Enabled = EmbeddedGraphics.HostFrameConstraint && hogwarts;
            // RewindBox (adapt_constraint_release_priority): a thread leaving the constraint is set back to priority 47 through its
            // precedence, the QoS call being refused ("constraintReleasePriority", on by default).
            Ryujinx.Graphics.GAL.Multithreading.HostFrameConstraint.ReleasePriority = EmbeddedGraphics.ConstraintReleasePriority;
''')
    return [renderer, library]
