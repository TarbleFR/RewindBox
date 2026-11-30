"""Hogwarts Legacy: the host render thread and the GPU thread take a Mach time constraint while the device is Nominal or Fair.

IPA 857 (private journals, Hogwarts Legacy, pid 5760, Core 1621cc90; counts only). The heavy part of the session
(t >= 53 s, 13-25 FPS) has no saturated stage: the five hot profiles show the host render thread (NeoStation.MeloNX.Render)
running 41-57 % of its samples, GPU.MainThread 31-44 %, the guest's <MainThread> 31-58 %, every one of them waiting for
another one the rest of the time. The frame is a chain of waits, and the host's two threads are links of every frame
(the guest waits 8-9 ms a frame on the syncs the render thread submits). Two facts of the same journal:
- the process's threads wait for a core 60-400 % of the CPU time they use (hw= fourth field; 17-23 % in the light first
  minute at 30 FPS), with the performance cores at 1.6-2.3 GHz;
- the render and GPU threads spend 45-60 % of their CPU time on the two performance cores (pc=). IPA 725 measured 80-97 %
  for the same two threads while they were the only user-interactive threads of the engine; adapt_host_thread_class has
  since raised every guest thread, the HLE services, the timers and the audio workers to the same class, so the scheduler
  shares the two performance cores between all of them.
On the same iPhone, S2Arm's IPA 855 journals (docs/evidence/s2arm-fps-heat-ram-0639-0647.md) give the cost of that share
for a submission thread: 13.0 ms a frame at 46 % on performance cores against 8.8 ms at 85 %, for a neighbouring
instruction count; S2Arm's acquiring thread, under a verified Mach time constraint, ran 92-100 % on performance cores.

Change (ThreadedRenderer.cs, GPFifoDevice.cs, Library.cs; EmbeddedGraphicsSettings.cs in native/melonx; Hogwarts Legacy
only, "hostFrameConstraint" true by default, false gives the previous behaviour on the same binary):
- HostFrameConstraint (Ryujinx.Graphics.GAL.Multithreading, next to HostThreadQos): each of the two threads changes only
  its own policy, at the point where it is about to wait for work (the render loop before _galWorkAvailable.Wait, the GPU
  thread in GPFifoDevice.WaitForCommands), at most every 500 ms; nothing runs in the command loops;
- held: THREAD_TIME_CONSTRAINT_POLICY with S2Arm's verified hosted tuple shape (period one 30 FPS frame, 33.3 ms;
  computation 2 ms; constraint 4 ms; preemptible), read back with thread_policy_get. A refusal or a read that does not
  hold gives the thread back to time sharing and its user-interactive class, and it is not tried again on that thread;
- heat: held while NSProcessInfo.thermalState is Nominal or Fair; at Serious or Critical the thread goes back to time
  sharing and the user-interactive class (adapt_host_qos_pipeline_budget's QoS), and takes the constraint again after
  10 s at Fair or below. An unknown state never holds it;
- journal: every transition (held, released, refused) with the thread's name, the tuple read back and the thermal state,
  in the engine journal (stage hostFrameConstraint) and the log; 24 lines per process at most.
Not changed: the guest threads, the pipeline compile workers, the audio threads, HostThreadQos, adapt_host_thread_class,
the thermal suspension of the second compile worker, every other title.

Expected on the device (not measured; read on the next session): cpu= lists NeoStation.MeloNX.Render and GPU.MainThread
at priority 97 while held, pc= their share on performance cores well above 45-60 %, the hot profiles' running share of
the two threads lower for the same frame rate, FPS and frames over 50 ms in the heavy areas, th= and en= for the heat.
Refuted if the share on performance cores does not rise, or if the guest's <MainThread> loses more than the host gains
(FPS lower at a comparable thermal state); "hostFrameConstraint": false is the same binary without it. Rollback: drop the
adapter from prepare_embedded.py and the plan, and the key from EmbeddedGraphicsSettings.cs. Fail closed on drift.
"""
import hashlib

from adapt_session import once

RENDERER = 'src/Ryujinx.Graphics.GAL/Multithreading/ThreadedRenderer.cs'
FIFO = 'src/Ryujinx.Graphics.Gpu/Engine/GPFifo/GPFifoDevice.cs'
LIBRARY = 'src/Ryujinx.Library/Library.cs'
# The final preparation of Claude 7ee5b0ff (IPA 857's recipe with phases 4 and 5): the files as the earlier adapters leave them.
BASELINE = {
    RENDERER: 'cc9fc4fa94429459eff6f8f5e6f152095581bef0e97d8e00c005aed2467a44d3',
    FIFO: 'c4b6af2356d93aaee5576acfcebfe53e16ec317791bf60255770bd847382a6a6',
    LIBRARY: 'c8a121d611088e287d976df52cd29f25b64b1f7fa65412f6182dbec271ad2c52',
}

QOS_TAIL = '''            catch (DllNotFoundException)
            {
            }
            catch (EntryPointNotFoundException)
            {
            }
        }
    }

    /// <summary>
    /// The ThreadedRenderer is a layer that can be put in front of any Renderer backend to make'''

CONSTRAINT = '''            catch (DllNotFoundException)
            {
            }
            catch (EntryPointNotFoundException)
            {
            }
        }
    }

    /// <summary>
    /// RewindBox (adapt_host_frame_constraint): Hogwarts Legacy (IPA 857). The host render thread and the GPU thread are links of
    /// every frame's chain of waits, and spend 45-60 % of their time on the performance cores since every guest thread shares
    /// their class. While the device is Nominal or Fair, each takes a Mach time constraint (S2Arm's verified tuple shape: one
    /// 30 FPS period, 2 ms of computation, 4 ms of constraint, preemptible), read back to confirm it; at Serious or above it goes
    /// back to time sharing and the user-interactive class, and takes it again after 10 s at Fair or below. Each thread changes
    /// only its own policy, where it is about to wait, at most every 500 ms. A refusal is final for the thread.
    /// </summary>
    public static unsafe partial class HostFrameConstraint
    {
        // Set by the embedding layer before the renderer starts.
        private static volatile bool _enabled;

        public static bool Enabled
        {
            get => _enabled;
            set => _enabled = value;
        }

        // NSProcessInfo.thermalState: 0 nominal, 1 fair, 2 serious, 3 critical; -1 unknown (never held).
        public const int MaxThermalState = 1;
        public const long CheckIntervalMs = 500;
        public const long RecoverMs = 10_000;
        public const ulong PeriodNs = 33_333_333;
        public const ulong ComputationNs = 2_000_000;
        public const ulong ConstraintNs = 4_000_000;
        private const int MaxLines = 24;

        private const string LibSystem = "/usr/lib/libSystem.B.dylib";
        private const string LibObjC = "/usr/lib/libobjc.A.dylib";
        private const uint ExtendedPolicy = 1, ExtendedPolicyCount = 1;
        private const uint TimeConstraintPolicy = 2, TimeConstraintPolicyCount = 4;

        private enum State { None, Held, Released, Refused }

        [ThreadStatic] private static State t_state;
        [ThreadStatic] private static long t_nextCheck;
        [ThreadStatic] private static long t_coolSince;

        private static int _lines;
        private static uint _timebaseNumer, _timebaseDenom;
        private static nint _processInfo, _thermalStateSelector;

        [StructLayout(LayoutKind.Sequential)]
        private struct TimebaseInfo
        {
            public uint Numer;
            public uint Denom;
        }

        [LibraryImport(LibSystem, EntryPoint = "pthread_self")]
        private static partial nint PthreadSelf();

        [LibraryImport(LibSystem, EntryPoint = "pthread_mach_thread_np")]
        private static partial uint PthreadMachThread(nint thread);

        [LibraryImport(LibSystem, EntryPoint = "thread_policy_set")]
        private static partial int ThreadPolicySet(uint thread, uint flavor, int* policy, uint count);

        [LibraryImport(LibSystem, EntryPoint = "thread_policy_get")]
        private static partial int ThreadPolicyGet(uint thread, uint flavor, int* policy, uint* count, int* getDefault);

        [LibraryImport(LibSystem, EntryPoint = "mach_timebase_info")]
        private static partial int MachTimebaseInfo(TimebaseInfo* info);

        [LibraryImport(LibObjC, EntryPoint = "objc_getClass", StringMarshalling = StringMarshalling.Utf8)]
        private static partial nint GetClass(string name);

        [LibraryImport(LibObjC, EntryPoint = "sel_registerName", StringMarshalling = StringMarshalling.Utf8)]
        private static partial nint Selector(string name);

        [LibraryImport(LibObjC, EntryPoint = "objc_msgSend")]
        private static partial nint Send(nint receiver, nint selector);

        /// <summary>
        /// Called by the render thread and the GPU thread where each is about to wait for work.
        /// </summary>
        public static void Update()
        {
            if (!_enabled && t_state != State.Held)
            {
                return;
            }

            long now = Environment.TickCount64;

            if (now < t_nextCheck)
            {
                return;
            }

            t_nextCheck = now + CheckIntervalMs;

            if (t_state == State.Refused || (!OperatingSystem.IsIOS() && !OperatingSystem.IsMacOS() && !OperatingSystem.IsMacCatalyst()))
            {
                return;
            }

            try
            {
                int thermal = ReadThermalState();
                bool cool = thermal >= 0 && thermal <= MaxThermalState;

                if (t_state == State.Held)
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

                Hold(thermal);
            }
            catch (Exception error)
            {
                // A missing entry point or a failed call: the thread keeps the class it has, and is not tried again.
                t_state = State.Refused;
                Note("refused", $"{Thread.CurrentThread.Name}: {error.GetType().Name}");
            }
        }

        private static uint Ticks(ulong nanoseconds)
        {
            if (_timebaseDenom == 0)
            {
                TimebaseInfo info = default;

                if (MachTimebaseInfo(&info) != 0 || info.Numer == 0 || info.Denom == 0)
                {
                    info.Numer = info.Denom = 1;
                }

                _timebaseNumer = info.Numer;
                _timebaseDenom = info.Denom;
            }

            return (uint)Math.Min(uint.MaxValue, nanoseconds * _timebaseDenom / _timebaseNumer);
        }

        private static double Milliseconds(int ticks) => ticks * (double)_timebaseNumer / _timebaseDenom / 1e6;

        private static void Hold(int thermal)
        {
            uint thread = PthreadMachThread(PthreadSelf());
            int* policy = stackalloc int[(int)TimeConstraintPolicyCount];
            policy[0] = (int)Ticks(PeriodNs);
            policy[1] = (int)Ticks(ComputationNs);
            policy[2] = (int)Ticks(ConstraintNs);
            policy[3] = 1; // preemptible

            int setResult = ThreadPolicySet(thread, TimeConstraintPolicy, policy, TimeConstraintPolicyCount);
            int* effective = stackalloc int[(int)TimeConstraintPolicyCount];
            uint count = TimeConstraintPolicyCount;
            int getDefault = 0; // in: the policy in effect, not the default; out: true when the thread has none set
            int readResult = setResult == 0 ? ThreadPolicyGet(thread, TimeConstraintPolicy, effective, &count, &getDefault) : -1;
            bool verified = setResult == 0 && readResult == 0 && getDefault == 0 && count == TimeConstraintPolicyCount &&
                effective[1] > 0 && effective[2] >= effective[1];
            string name = Thread.CurrentThread.Name;

            if (verified)
            {
                t_state = State.Held;
                t_coolSince = 0;
                Note("held", string.Create(System.Globalization.CultureInfo.InvariantCulture,
                    $"{name}: period {Milliseconds(effective[0]):0.0} ms, computation {Milliseconds(effective[1]):0.0} ms, " +
                    $"constraint {Milliseconds(effective[2]):0.0} ms, preemptible {effective[3]}, read back; thermal state {thermal}"));
                return;
            }

            // Not confirmed: time sharing and the user-interactive class again, and never again on this thread.
            if (setResult == 0)
            {
                TimeShare(thread);
            }

            t_state = State.Refused;
            Note("refused", $"{name}: set {setResult}, read {readResult}, default {getDefault}, count {count}; thermal state {thermal}");
        }

        private static void Release(int thermal)
        {
            int result = TimeShare(PthreadMachThread(PthreadSelf()));
            t_state = State.Released;
            t_coolSince = 0;
            Note("released", $"{Thread.CurrentThread.Name}: thermal state {thermal}, time sharing {result}");
        }

        // A thread that leaves the time constraint has no QoS class: the user-interactive class it had is asked for again.
        private static int TimeShare(uint thread)
        {
            int* timeshare = stackalloc int[(int)ExtendedPolicyCount];
            timeshare[0] = 1;
            int result = ThreadPolicySet(thread, ExtendedPolicy, timeshare, ExtendedPolicyCount);
            HostThreadQos.RaiseCurrentThread();

            return result;
        }

        private static int ReadThermalState()
        {
            if (_processInfo == 0)
            {
                _thermalStateSelector = Selector("thermalState");
                _processInfo = Send(GetClass("NSProcessInfo"), Selector("processInfo")); // a shared instance
            }

            return _processInfo == 0 || _thermalStateSelector == 0 ? -1 : (int)Send(_processInfo, _thermalStateSelector);
        }

        private static void Note(string status, string detail)
        {
            if (Interlocked.Increment(ref _lines) > MaxLines)
            {
                return;
            }

            string line = "Host frame constraint " + status + ": " + detail + " (adapt_host_frame_constraint)";
            Ryujinx.Common.Logging.Logger.Info?.Print(Ryujinx.Common.Logging.LogClass.Gpu, line);
            Ryujinx.Common.EmbeddedLaunchDiagnostics.Record("hostFrameConstraint", status, detail: line);
        }
    }

    /// <summary>
    /// The ThreadedRenderer is a layer that can be put in front of any Renderer backend to make'''

RENDER_WAIT_OLD = '''            while (Volatile.Read(ref _running))
            {
                using (PD.Measure(PD.Phase.RenderIdle)) _galWorkAvailable.Wait();'''
RENDER_WAIT_NEW = '''            while (Volatile.Read(ref _running))
            {
                HostFrameConstraint.Update(); // RewindBox (adapt_host_frame_constraint): before waiting, at most every 500 ms
                using (PD.Measure(PD.Phase.RenderIdle)) _galWorkAvailable.Wait();'''

FIFO_WAIT_OLD = '''            if (GpuContext.PaceStrictHostSyncs && _context.Window.IsFrameAvailable) return false;
            using var waitMeasurement = PD.Measure(PD.Phase.GpuFifoWait);'''
FIFO_WAIT_NEW = '''            if (GpuContext.PaceStrictHostSyncs && _context.Window.IsFrameAvailable) return false;
            Ryujinx.Graphics.GAL.Multithreading.HostFrameConstraint.Update(); // RewindBox (adapt_host_frame_constraint)
            using var waitMeasurement = PD.Measure(PD.Phase.GpuFifoWait);'''

LIBRARY_OLD = '''            Ryujinx.Graphics.Vulkan.AdaptiveCompileWorker.Enabled = EmbeddedGraphics.SecondCompileWorker && hogwarts;
'''
LIBRARY_NEW = '''            Ryujinx.Graphics.Vulkan.AdaptiveCompileWorker.Enabled = EmbeddedGraphics.SecondCompileWorker && hogwarts;
            // RewindBox (adapt_host_frame_constraint): the render and GPU threads' Mach time constraint, held at Nominal or Fair
            // ("hostFrameConstraint", on by default for this title).
            Ryujinx.Graphics.GAL.Multithreading.HostFrameConstraint.Enabled = EmbeddedGraphics.HostFrameConstraint && hogwarts;
'''

PAIRS = (
    (RENDERER, QOS_TAIL, CONSTRAINT),
    (RENDERER, RENDER_WAIT_OLD, RENDER_WAIT_NEW),
    (FIFO, FIFO_WAIT_OLD, FIFO_WAIT_NEW),
    (LIBRARY, LIBRARY_OLD, LIBRARY_NEW),
)


def apply(source):
    paths = {name: source / name for name in BASELINE}
    for name, expected in BASELINE.items():  # empty when the adapter control reverses this adapter
        assert hashlib.sha256(paths[name].read_bytes()).hexdigest() == expected, name
    for name, old, new in PAIRS:
        once(source / name, old, new)
    return list(paths.values())
