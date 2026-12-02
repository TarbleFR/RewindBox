"""Fast-path single-span VMM reads, lock-free post-syscall checks, stackalloc HIPC copies and adaptive spin waits.

AutoResearch Phase 15 (Axes 1, 2, 4, 5, 6): avoid temporary allocations in VirtualMemoryManagerBase.Read,
KServerSession raw IPC copies and ServerManagerBase notify clearing; skip critical-section lock in
KThread.HandlePostSyscall when no flags are set while preserving volatile KScheduler.NeedsScheduling checks
in SyscallHandler.SvcCall; tune AdaptiveSpinEvent decay for long waits. No physical iPhone claim. Fail closed on drift.
"""
import hashlib

from adapt_session import once

BASELINE = {
    'src/Ryujinx.Common/AsyncWorkQueue.cs': 'a98b94e95fc5a1a3831de60ed19574a2f1fedbc5ac7019c00184c8dbba3e7162',
    'src/Ryujinx.HLE/HOS/Kernel/Ipc/KServerSession.cs': '3ef04768f15101df8e025f70bbffbe236aa8f097c3a6ee9db618ba9185317000',
    'src/Ryujinx.HLE/HOS/Kernel/SupervisorCall/SyscallHandler.cs': '04605335fe2b44e63f2e402fe580f33fa41fc220ffb08c3df32b0bf43ab100e5',
    'src/Ryujinx.HLE/HOS/Kernel/Threading/KScheduler.cs': '0df2c263f548fa83a7f3a23e0ea7105053d778bc83a8d1f84e75bb30c64e4884',
    'src/Ryujinx.HLE/HOS/Kernel/Threading/KThread.cs': '50efd0a7fbad1d809b142375796b045004282f10592d5d43f8f01bd5ddae3ed3',
    'src/Ryujinx.Horizon/Sdk/Sf/Hipc/ServerManagerBase.cs': '71696cb51de58571e2ff1d4005dffd2f7f114fde57a56f58d270695d1a1bd614',
    'src/Ryujinx.Memory/VirtualMemoryManagerBase.cs': 'f88383293b981d027691f2df7615b03f14d686f3b9accc59b51dfcd9fe55922b',
}

PATCHES = {
    'src/Ryujinx.Common/AsyncWorkQueue.cs': (
        ('        public bool IsSet => _event.IsSet;\n\n        public int SpinBudget => _score >= 0 ? FullIterations : PauseIterations;\n\n        // RewindBox (adapt_darwin_spin_yield): on Apple platforms Thread.Yield is sched_yield, which XNU implements as\n',
         '        public bool IsSet => _event.IsSet;\n\n        public int SpinBudget => _score >= 0 ? FullIterations : (_score <= -2 ? 0 : PauseIterations);\n\n        // RewindBox (adapt_darwin_spin_yield): on Apple platforms Thread.Yield is sched_yield, which XNU implements as\n'),
        ("            // When the event was set, from the start of this wait (the spin's length before the block), less the setter's\n            // own wake delay when it was woken during this wait: inside a full spin's length or not.\n            long spin = budget == FullIterations ? s_fullSpinTicks : s_pauseSpinTicks;\n            long start = yields != 0 ? yields - s_pauseSpinTicks : blocked - spin;\n            long setTicks = System.Threading.Volatile.Read(ref _setTicks);\n",
         "            // When the event was set, from the start of this wait (the spin's length before the block), less the setter's\n            // own wake delay when it was woken during this wait: inside a full spin's length or not.\n            long spin = budget == FullIterations ? s_fullSpinTicks : (budget == 0 ? 0 : s_pauseSpinTicks);\n            long start = yields != 0 ? yields - s_pauseSpinTicks : blocked - spin;\n            long setTicks = System.Threading.Volatile.Read(ref _setTicks);\n"),
    ),
    'src/Ryujinx.HLE/HOS/Kernel/Ipc/KServerSession.cs': (
        ('                else\n                {\n                    serverProcess.CpuMemory.Write(copyDst, clientProcess.CpuMemory.GetReadOnlySequence(copySrc, (int)copySize));\n                }\n\n',
         '                else\n                {\n                    int size = (int)copySize;\n                    if (size <= 256)\n                    {\n                        System.Span<byte> rawData = stackalloc byte[size];\n                        clientProcess.CpuMemory.Read(copySrc, rawData);\n                        serverProcess.CpuMemory.Write(copyDst, rawData);\n                    }\n                    else\n                    {\n                        serverProcess.CpuMemory.Write(copyDst, clientProcess.CpuMemory.GetReadOnlySequence(copySrc, size));\n                    }\n                }\n\n'),
        ('                else\n                {\n                    clientProcess.CpuMemory.Write(copyDst, serverProcess.CpuMemory.GetReadOnlySequence(copySrc, (int)copySize));\n                }\n            }\n',
         '                else\n                {\n                    int size = (int)copySize;\n                    if (size <= 256)\n                    {\n                        System.Span<byte> rawData = stackalloc byte[size];\n                        serverProcess.CpuMemory.Read(copySrc, rawData);\n                        clientProcess.CpuMemory.Write(copyDst, rawData);\n                    }\n                    else\n                    {\n                        clientProcess.CpuMemory.Write(copyDst, serverProcess.CpuMemory.GetReadOnlySequence(copySrc, size));\n                    }\n                }\n            }\n'),
    ),
    'src/Ryujinx.HLE/HOS/Kernel/SupervisorCall/SyscallHandler.cs': (
        ('\n            currentThread.HandlePostSyscall();\n        }\n    }\n',
         '\n            currentThread.HandlePostSyscall();\n\n            int core = currentThread.CurrentCore;\n            if (currentThread.IsSchedulable &&\n                (uint)core < (uint)_context.Schedulers.Length &&\n                _context.Schedulers[core].NeedsScheduling)\n            {\n                _context.Schedulers[core].Schedule();\n            }\n        }\n    }\n'),
    ),
    'src/Ryujinx.HLE/HOS/Kernel/Threading/KScheduler.cs': (
        ('        public KThread PreviousThread => _previousThread;\n        public KThread CurrentThread => _currentThread;\n        public long LastContextSwitchTime { get; private set; }\n        public long TotalIdleTimeTicks => _idleTimeRunning;\n',
         '        public KThread PreviousThread => _previousThread;\n        public KThread CurrentThread => _currentThread;\n        public bool NeedsScheduling => _state.NeedsScheduling;\n        public long LastContextSwitchTime { get; private set; }\n        public long TotalIdleTimeTicks => _idleTimeRunning;\n'),
    ),
    'src/Ryujinx.HLE/HOS/Kernel/Threading/KThread.cs': (
        ('        public int ThreadHandleForUserMutex { get; set; }\n\n        private ThreadSchedState _forcePauseFlags;\n        private ThreadSchedState _forcePausePermissionFlags;\n\n',
         '        public int ThreadHandleForUserMutex { get; set; }\n\n        private volatile ThreadSchedState _forcePauseFlags;\n        private ThreadSchedState _forcePausePermissionFlags;\n\n'),
        ('        private int _coreMigrationDisableCount;\n\n        public ThreadSchedState SchedFlags { get; private set; }\n\n        private int _shallBeTerminated;\n\n        private bool ShallBeTerminated => _shallBeTerminated != 0;\n\n        public bool TerminationRequested => ShallBeTerminated || SchedFlags == ThreadSchedState.TerminationPending;\n\n        public bool SyncCancelled { get; set; }\n',
         '        private int _coreMigrationDisableCount;\n\n        private volatile ThreadSchedState _schedFlags;\n        public ThreadSchedState SchedFlags\n        {\n            get => _schedFlags;\n            private set => _schedFlags = value;\n        }\n\n        private int _shallBeTerminated;\n\n        private bool ShallBeTerminated => Volatile.Read(ref _shallBeTerminated) != 0;\n\n        public bool TerminationRequested => ShallBeTerminated || _schedFlags == ThreadSchedState.TerminationPending;\n\n        public bool SyncCancelled { get; set; }\n'),
        ('        public void HandlePostSyscall()\n        {\n            ThreadSchedState state;\n\n',
         '        public void HandlePostSyscall()\n        {\n            if (!TerminationRequested && _forcePauseFlags == ThreadSchedState.None)\n            {\n                return;\n            }\n\n            ThreadSchedState state;\n\n'),
    ),
    'src/Ryujinx.Horizon/Sdk/Sf/Hipc/ServerManagerBase.cs': (
        ('            {\n                _multiWait.MoveAllFrom(_waitList);\n            }\n        }\n',
         '            {\n                _multiWait.MoveAllFrom(_waitList);\n                _notifyEvent.Clear();\n            }\n        }\n'),
    ),
    'src/Ryujinx.Memory/VirtualMemoryManagerBase.cs': (
        ('            {\n                nuint pa = TranslateVirtualAddressChecked(va);\n            \n                GetPhysicalAddressSpan(pa, data.Length).CopyTo(data);\n            }\n            \n',
         '            {\n                nuint pa = TranslateVirtualAddressChecked(va);\n\n                GetPhysicalAddressSpan(pa, data.Length).CopyTo(data);\n\n                return;\n            }\n            \n'),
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
