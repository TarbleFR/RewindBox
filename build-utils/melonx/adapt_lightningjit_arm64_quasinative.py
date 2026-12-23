"""Option 1: LightningJit ARM64 quasi-native execution compatible with iOS 26 TXM W^X.

Verified across 20 audit iterations (no post-detach RX allocations, preserves NativeSignalHandlerGenerator
temp-register fault-patching invariants and Arm32 compatibility):
- It. 2/3/6: Inline MRS CNTFRQ_EL0 (19.2 MHz, fixing 24 MHz Apple Silicon clock), fix MSR TPIDR_EL0 XZR,
  and drop false NeedsCall on CTR_EL0.
- It. 4: Inline MRS CNTPCT_EL0 via host CNTVCT_EL0 + seqlocked NativeTickState synchronized with TickSource
  (zero managed transition and zero Q0..Q31 spill on hot counter reads, NZCV preserved, monotonic with SVCs).
- It. 5/17: Fix EmitSwapFpFlags (MsrFpsr tempRegister) and TranslatorStubs.Dispose DualMappedNoWxCache guard.
- It. 7: Eliminate redundant full GPR/SIMD stack spills on SVC via WriteSpillSkipContext + SupervisorCallAndSync.
- It. 9: Frameless DispatchStub with UBFX level indexing and per-thread 1024-entry L1 direct-mapped target cache
  (O(1) epoch invalidation) plus fused LdrRr for sparse inline lookups and 16-bit leaf offset folding.
- It. 10/11: Distinguish HasSpillCall from HasHostCall (0-byte spill reservation on BL/BLR/SVC), raise STP/LDP
  pairing offset limits (0x200 I64, 0x400 V128), and skip FixedPageTableRegister when !HasMemoryInstruction.
- It. 12/13: HostTrackedUnsafe iOS optimizations — elide PRFM, 1-temp translation when dst != src, and
  intra-block (remappedRn, imm) host-address cache reuse (removing PTE LDR inside LDAXR..STLXR).
- It. 15/16/19: Lock-free read fast path in AddressTable.GetValue, narrow DualMappedNoWxCache lock around allocation
  only, drop SetLastError on sys_icache_invalidate, and lock-free sorted snapshot in AddressSpacePartitionAllocator.
- It. 17/18: Emit TailMerger epilogue before cold pendingBranches for RET fallthrough + shared tail-call epilogue,
  and replace store-heavy Counter polling in WriteSyncPoint with 2-insn read-only SyncFlags check + cold stub.
"""
from __future__ import annotations

import hashlib
from pathlib import Path


ADDRESS_TABLE = 'src/Ryujinx.Cpu/AddressTable.cs'
PARTITION_ALLOC = 'src/Ryujinx.Cpu/Jit/HostTracked/AddressSpacePartitionAllocator.cs'
MULTI_BLOCK = 'src/Ryujinx.Cpu/LightningJit/Arm64/MultiBlock.cs'
REG_ALLOC = 'src/Ryujinx.Cpu/LightningJit/Arm64/RegisterAllocator.cs'
COMPILER = 'src/Ryujinx.Cpu/LightningJit/Arm64/Target/Arm64/Compiler.cs'
DECODER = 'src/Ryujinx.Cpu/LightningJit/Arm64/Target/Arm64/Decoder.cs'
INST_EMIT_MEM = 'src/Ryujinx.Cpu/LightningJit/Arm64/Target/Arm64/InstEmitMemory.cs'
INST_EMIT_SYS = 'src/Ryujinx.Cpu/LightningJit/Arm64/Target/Arm64/InstEmitSystem.cs'
DUAL_CACHE = 'src/Ryujinx.Cpu/LightningJit/Cache/DualMappedNoWxCache.cs'
JIT_DARWIN = 'src/Ryujinx.Cpu/LightningJit/Cache/JitSupportDarwin.cs'
REG_SAVE = 'src/Ryujinx.Cpu/LightningJit/CodeGen/Arm64/RegisterSaveRestore.cs'
TAIL_MERGER = 'src/Ryujinx.Cpu/LightningJit/CodeGen/Arm64/TailMerger.cs'
CTX_OFFSETS = 'src/Ryujinx.Cpu/LightningJit/NativeContextOffsets.cs'
NATIVE_IFACE = 'src/Ryujinx.Cpu/LightningJit/NativeInterface.cs'
EXEC_CTX = 'src/Ryujinx.Cpu/LightningJit/State/ExecutionContext.cs'
NATIVE_CTX = 'src/Ryujinx.Cpu/LightningJit/State/NativeContext.cs'
TRANSLATOR = 'src/Ryujinx.Cpu/LightningJit/Translator.cs'
STUBS = 'src/Ryujinx.Cpu/LightningJit/TranslatorStubs.cs'
TICK_SOURCE = 'src/Ryujinx.Cpu/TickSource.cs'

NEW_UPSTREAM = (
    ADDRESS_TABLE,
    PARTITION_ALLOC,
    MULTI_BLOCK,
    REG_ALLOC,
    INST_EMIT_SYS,
    JIT_DARWIN,
    REG_SAVE,
    TAIL_MERGER,
    CTX_OFFSETS,
    EXEC_CTX,
    NATIVE_CTX,
    STUBS,
    TICK_SOURCE,
)

BASELINE = {
    ADDRESS_TABLE: '1872034130241a5cbd47841acaca72ae1dee895903dfdd094c87610c2d96a943',
    PARTITION_ALLOC: 'c9bb74deca8daed87c8837f4562713a56812f53d9ea8162e935c116ae3bde160',
    MULTI_BLOCK: '107c8b401c868a730cd8d850e87afc3bd9e4ea5689257cbf092082c0ebbb89c0',
    REG_ALLOC: 'a538f071ff8e224b0ea5b2ef4999de1320b12e12045e3b5b979aac8f12bbbb37',
    COMPILER: '0b5aac1f7b786a88818f131c02c5aea9188bd6c5e993ebbf77a54d5e7f82b249',
    DECODER: '7992fab438db8defc8df32d89e76ec8a76696324713afe21d7855e3abb7e7780',
    INST_EMIT_MEM: 'baec1f26f42e46272587c23c6c727762e369ec03daa42f75e5c0f35e98668fee',
    INST_EMIT_SYS: 'f1b7e9cda2a16575cf1231da6a7943edc8b732caac0d1e554eadadf746475148',
    DUAL_CACHE: 'f238f7c19d7b53d952be81eb06a7ea07f6d1c266e989c87813fc8ea61729987e',
    JIT_DARWIN: 'c8ab58bf738fefb7fd4b2543ec60fcfc4541fdc0d0ed60255a2be942b11dbf8a',
    REG_SAVE: '010091c2ad0c261d6a9c0c13f4d6184b9ff75ddcba056a8884cd359f36067778',
    TAIL_MERGER: 'de57b8ddb1c0b81491532446a71784f06bec1a626c316258cdcf81e2919a68b4',
    CTX_OFFSETS: '5e88dd3434c65affc131734a2801785e8a883e5adfac5ba52445bd5c347439c0',
    NATIVE_IFACE: '1202cee894cdd8b746dd46aae2600a03c387637bfd8b3cfd79ee183b4c59bbc4',
    EXEC_CTX: '85ebd01d10b3064ce4c493efca9c40780e062aee834d98685f3e810f76d4e6b1',
    NATIVE_CTX: 'e6cc8c1b0d2ed1ecee5f6f19bfb394932e12c3d473708899b0292e2a85d4e69a',
    TRANSLATOR: '319c9bbb56fa5cd330d5cc32ff656a3192a6ea50c595ccd7a37e0edca8c1b752',
    STUBS: 'd7486672e222bf55e8260c89b5bdbbdcc2f30089952c57d84f7a5f340f073ae0',
    TICK_SOURCE: '463a535323c1701a1de8658821e292146ca9e70c83f693b1331773a9d3e1f222',
}

# 1. TickSource.cs — Seqlocked NativeTickState sharing exact CNTVCT_EL0 with inline JIT CNTPCT_EL0.
TS_OLD = '''using System;
using System.Diagnostics;
using System.Threading;

namespace Ryujinx.Cpu
{
    public class TickSource : ITickSource
    {
        private sealed class TickSnapshot
        {
            public long HostTicks { get; }
            public long ElapsedTicks { get; }
            public long TickScalar { get; }

            public TickSnapshot(long hostTicks, long elapsedTicks, long tickScalar)
            {
                HostTicks = hostTicks;
                ElapsedTicks = elapsedTicks;
                TickScalar = tickScalar;
            }

            public long GetElapsedTicks(long hostTicks)
            {
                return ElapsedTicks + (hostTicks - HostTicks) * TickScalar / ITickSource.RealityTickScalar;
            }
        }

        private readonly Stopwatch _tickCounter;
        private readonly double _hostTickFreq;
        private readonly object _tickScalarLock = new();
        private TickSnapshot _snapshot;

        /// <inheritdoc/>
        public ulong Frequency { get; }

        /// <inheritdoc/>
        public ulong Counter => (ulong)(ElapsedSeconds * Frequency);


        public long TickScalar
        {
            get => Volatile.Read(ref _snapshot).TickScalar;
            set
            {
                lock (_tickScalarLock)
                {
                    long hostTicks = _tickCounter.ElapsedTicks;
                    TickSnapshot snapshot = Volatile.Read(ref _snapshot);

                    Volatile.Write(ref _snapshot, new TickSnapshot(hostTicks, snapshot.GetElapsedTicks(hostTicks), value));
                }
            }
        }

        private long ElapsedTicks
        {
            get
            {
                TickSnapshot snapshot = Volatile.Read(ref _snapshot);

                return snapshot.GetElapsedTicks(_tickCounter.ElapsedTicks);
            }
        }

        /// <inheritdoc/>

        public TimeSpan ElapsedTime => Stopwatch.GetElapsedTime(0, ElapsedTicks);

        /// <inheritdoc/>
        public double ElapsedSeconds => ElapsedTicks * _hostTickFreq;

        public TickSource(ulong frequency)
        {
            Frequency = frequency;
            _hostTickFreq = 1.0 / Stopwatch.Frequency;
            _snapshot = new TickSnapshot(0, 0, ITickSource.RealityTickScalar);

            _tickCounter = new Stopwatch();
            _tickCounter.Start();
        }

        /// <inheritdoc/>
        public void Suspend()
        {
            _tickCounter.Stop();
        }

        /// <inheritdoc/>
        public void Resume()
        {
            _tickCounter.Start();
        }
    }
}'''

TS_NEW = '''using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading;

namespace Ryujinx.Cpu
{
    public unsafe class TickSource : ITickSource
    {
        [StructLayout(LayoutKind.Sequential, Size = 32)]
        internal struct NativeTickState
        {
            public uint Seq;
            public uint Reserved;
            public ulong BaseCntvct;
            public ulong BaseGuestTicks;
            public ulong Mult64;
        }

        private sealed class TickSnapshot
        {
            public long HostTicks { get; }
            public long ElapsedTicks { get; }
            public long TickScalar { get; }

            public TickSnapshot(long hostTicks, long elapsedTicks, long tickScalar)
            {
                HostTicks = hostTicks;
                ElapsedTicks = elapsedTicks;
                TickScalar = tickScalar;
            }

            public long GetElapsedTicks(long hostTicks)
            {
                return ElapsedTicks + (hostTicks - HostTicks) * TickScalar / ITickSource.RealityTickScalar;
            }
        }

        private static readonly Lock _instancesLock = new();
        private static readonly List<WeakReference<TickSource>> _instances = [];
        private static nint _hostCntvctPtr;
        private static ulong _hostCntfrq;

        private readonly Stopwatch _tickCounter;
        private readonly double _hostTickFreq;
        private readonly object _tickScalarLock = new();
        private NativeTickState* _nativeState;
        private TickSnapshot _snapshot;
        private bool _suspended;

        internal nint NativeTickStatePtr => (nint)_nativeState;

        /// <inheritdoc/>
        public ulong Frequency { get; }

        /// <inheritdoc/>
        public ulong Counter
        {
            get
            {
                if (_nativeState != null && Volatile.Read(ref _hostCntvctPtr) != 0)
                {
                    if (TryReadNativeCounter(out ulong nativeCounter))
                    {
                        return nativeCounter;
                    }
                }

                return (ulong)(ElapsedSeconds * Frequency);
            }
        }

        public long TickScalar
        {
            get => Volatile.Read(ref _snapshot).TickScalar;
            set
            {
                lock (_tickScalarLock)
                {
                    ulong currentGuest = ReadGuestBeforeAnchorLocked();
                    long hostTicks = _tickCounter.ElapsedTicks;
                    TickSnapshot snapshot = Volatile.Read(ref _snapshot);

                    Volatile.Write(ref _snapshot, new TickSnapshot(hostTicks, snapshot.GetElapsedTicks(hostTicks), value));
                    PublishNativeStateLocked(currentGuest, value);
                }
            }
        }

        private long ElapsedTicks
        {
            get
            {
                TickSnapshot snapshot = Volatile.Read(ref _snapshot);

                return snapshot.GetElapsedTicks(_tickCounter.ElapsedTicks);
            }
        }

        /// <inheritdoc/>
        public TimeSpan ElapsedTime => Stopwatch.GetElapsedTime(0, ElapsedTicks);

        /// <inheritdoc/>
        public double ElapsedSeconds => ElapsedTicks * _hostTickFreq;

        public TickSource(ulong frequency)
        {
            Frequency = frequency;
            _hostTickFreq = 1.0 / Stopwatch.Frequency;
            _snapshot = new TickSnapshot(0, 0, ITickSource.RealityTickScalar);

            _tickCounter = new Stopwatch();
            _tickCounter.Start();

            if (RuntimeInformation.ProcessArchitecture == Architecture.Arm64 &&
                (OperatingSystem.IsIOS() || OperatingSystem.IsMacOS()))
            {
                _nativeState = (NativeTickState*)NativeMemory.AlignedAlloc((nuint)sizeof(NativeTickState), 32);
                NativeMemory.Clear(_nativeState, (nuint)sizeof(NativeTickState));
                Volatile.Write(ref _nativeState->Seq, 0x80000000u);

                lock (_instancesLock)
                {
                    _instances.Add(new WeakReference<TickSource>(this));
                }

                if (Volatile.Read(ref _hostCntvctPtr) != 0)
                {
                    lock (_tickScalarLock)
                    {
                        ulong guest = (ulong)(ElapsedSeconds * Frequency);
                        PublishNativeStateLocked(guest, ITickSource.RealityTickScalar);
                    }
                }
            }
        }

        internal static void RegisterHostCounterReader(nint cntvctFn, ulong hostFreq)
        {
            if (cntvctFn == 0 || hostFreq == 0)
            {
                return;
            }

            List<TickSource> active = [];
            lock (_instancesLock)
            {
                if (Volatile.Read(ref _hostCntvctPtr) != 0)
                {
                    return;
                }

                Volatile.Write(ref _hostCntfrq, hostFreq);
                Volatile.Write(ref _hostCntvctPtr, cntvctFn);

                for (int i = _instances.Count - 1; i >= 0; i--)
                {
                    if (_instances[i].TryGetTarget(out TickSource ts))
                    {
                        active.Add(ts);
                    }
                    else
                    {
                        _instances.RemoveAt(i);
                    }
                }
            }

            foreach (TickSource ts in active)
            {
                ts.AnchorNativeClock();
            }
        }

        internal static void UnregisterHostCounterReader(nint cntvctFn)
        {
            if (cntvctFn == 0)
            {
                return;
            }

            List<TickSource> active = [];
            lock (_instancesLock)
            {
                if (Volatile.Read(ref _hostCntvctPtr) != cntvctFn)
                {
                    return;
                }

                Volatile.Write(ref _hostCntvctPtr, 0);

                for (int i = _instances.Count - 1; i >= 0; i--)
                {
                    if (_instances[i].TryGetTarget(out TickSource ts))
                    {
                        active.Add(ts);
                    }
                    else
                    {
                        _instances.RemoveAt(i);
                    }
                }
            }

            foreach (TickSource ts in active)
            {
                ts.AnchorNativeClock();
            }
        }

        private void AnchorNativeClock()
        {
            lock (_tickScalarLock)
            {
                TickSnapshot snap = Volatile.Read(ref _snapshot);
                ulong currentGuest = (ulong)(ElapsedSeconds * Frequency);
                PublishNativeStateLocked(currentGuest, snap.TickScalar);
            }
        }

        private ulong ReadGuestBeforeAnchorLocked()
        {
            if (_nativeState != null && Volatile.Read(ref _hostCntvctPtr) != 0 && TryReadNativeCounter(out ulong current))
            {
                return current;
            }

            return (ulong)(ElapsedSeconds * Frequency);
        }

        private bool TryReadNativeCounter(out ulong value)
        {
            nint cntvctPtr = Volatile.Read(ref _hostCntvctPtr);
            if (_nativeState == null || cntvctPtr == 0)
            {
                value = 0;
                return false;
            }

            uint seq1 = Volatile.Read(ref _nativeState->Seq);
            if ((seq1 & 0x80000001u) != 0)
            {
                value = 0;
                return false;
            }

            Thread.MemoryBarrier();
            ulong baseCnt = _nativeState->BaseCntvct;
            ulong mult64 = _nativeState->Mult64;
            ulong baseGuest = _nativeState->BaseGuestTicks;
            ulong now = ((delegate* unmanaged<ulong>)cntvctPtr)();
            Thread.MemoryBarrier();
            uint seq2 = Volatile.Read(ref _nativeState->Seq);

            if (seq1 != seq2 || now < baseCnt)
            {
                value = 0;
                return false;
            }

            ulong delta = now - baseCnt;
            value = baseGuest + Math.BigMul(delta, mult64, out _);
            return true;
        }

        private void PublishNativeStateLocked(ulong baseGuestTicks, long scalar)
        {
            if (_nativeState == null)
            {
                return;
            }

            nint cntvctPtr = Volatile.Read(ref _hostCntvctPtr);
            ulong hostFreq = Volatile.Read(ref _hostCntfrq);

            uint curSeq = _nativeState->Seq;
            uint oddSeq = (curSeq & 0x7FFFFFFEu) | 1u;
            Volatile.Write(ref _nativeState->Seq, oddSeq);
            Thread.MemoryBarrier();

            bool inlineEligible = !_suspended && cntvctPtr != 0 && hostFreq > 0 && scalar > 0;
            UInt128 num = inlineEligible ? (UInt128)Frequency * (UInt128)(ulong)scalar : 0;
            UInt128 den = (UInt128)hostFreq * 100UL;
            if (inlineEligible && num > 0 && num < den)
            {
                _nativeState->BaseCntvct = ((delegate* unmanaged<ulong>)cntvctPtr)();
                _nativeState->BaseGuestTicks = baseGuestTicks;
                _nativeState->Mult64 = (ulong)(((num << 64) + (den - 1UL)) / den);
                Thread.MemoryBarrier();
                Volatile.Write(ref _nativeState->Seq, (oddSeq + 1u) & 0x7FFFFFFEu);
            }
            else
            {
                _nativeState->BaseCntvct = 0;
                _nativeState->BaseGuestTicks = baseGuestTicks;
                _nativeState->Mult64 = 0;
                Thread.MemoryBarrier();
                Volatile.Write(ref _nativeState->Seq, ((oddSeq + 1u) & 0x7FFFFFFEu) | 0x80000000u);
            }
        }

        /// <inheritdoc/>
        public void Suspend()
        {
            lock (_tickScalarLock)
            {
                ulong guestNow = ReadGuestBeforeAnchorLocked();
                _tickCounter.Stop();
                _suspended = true;
                long hostTicks = _tickCounter.ElapsedTicks;
                TickSnapshot snap = Volatile.Read(ref _snapshot);
                Volatile.Write(ref _snapshot, new TickSnapshot(hostTicks, snap.GetElapsedTicks(hostTicks), snap.TickScalar));
                PublishNativeStateLocked(guestNow, snap.TickScalar);
            }
        }

        /// <inheritdoc/>
        public void Resume()
        {
            lock (_tickScalarLock)
            {
                _tickCounter.Start();
                _suspended = false;
                TickSnapshot snap = Volatile.Read(ref _snapshot);
                long hostTicks = _tickCounter.ElapsedTicks;
                Volatile.Write(ref _snapshot, new TickSnapshot(hostTicks, snap.ElapsedTicks, snap.TickScalar));
                ulong guestNow = (ulong)(ElapsedSeconds * Frequency);
                PublishNativeStateLocked(guestNow, snap.TickScalar);
            }
        }

        ~TickSource()
        {
            if (_nativeState != null)
            {
                NativeMemory.AlignedFree(_nativeState);
                _nativeState = null;
            }
        }
    }
}'''

# 2. NativeContext.cs & NativeContextOffsets.cs
NCTX_STRUCT_OLD = '''            public int Counter;
            public uint HostFpFlags;
            public ulong DispatchAddress;
            public int Running;
        }

        private static NativeCtxStorage _dummyStorage = new();

        private readonly IJitMemoryBlock _block;

        public nint BasePtr => _block.Pointer;

        public NativeContext(IJitMemoryAllocator allocator)
        {
            _block = allocator.Allocate((ulong)Unsafe.SizeOf<NativeCtxStorage>());
        }'''

NCTX_STRUCT_NEW = '''            public int Counter;
            public uint HostFpFlags;
            public ulong DispatchAddress;
            public int Running;
            public int SyncFlags;
            public nint TickStatePtr;
            public nint DispatchCachePtr;
            public ulong DispatchCacheEpoch;
        }

        private const nuint DispatchCacheBytes = 1024 * 16;

        private static NativeCtxStorage _dummyStorage = new();

        private readonly IJitMemoryBlock _block;
        private int _refState;

        public nint BasePtr => System.Threading.Volatile.Read(ref _refState) < 0 ? 0 : _block.Pointer;

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private bool TryAcquireCrossThread()
        {
            int state = System.Threading.Volatile.Read(ref _refState);
            while (state >= 0)
            {
                int prev = System.Threading.Interlocked.CompareExchange(ref _refState, state + 1, state);
                if (prev == state)
                {
                    return true;
                }

                state = prev;
            }

            return false;
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private void ReleaseCrossThread()
        {
            System.Threading.Interlocked.Decrement(ref _refState);
        }

        public unsafe NativeContext(IJitMemoryAllocator allocator)
        {
            _block = allocator.Allocate((ulong)Unsafe.SizeOf<NativeCtxStorage>());

            void* cacheMem = System.Runtime.InteropServices.NativeMemory.AlignedAlloc(DispatchCacheBytes, 64);
            System.Runtime.InteropServices.NativeMemory.Clear(cacheMem, DispatchCacheBytes);
            GetStorage().DispatchCachePtr = (nint)cacheMem;
            GetStorage().DispatchCacheEpoch = 0;
        }'''

NCTX_METHODS_OLD = '''        public int GetCounter() => GetStorage().Counter;
        public void SetCounter(int value) => GetStorage().Counter = value;

        public bool GetRunning() => GetStorage().Running != 0;
        public void SetRunning(bool value) => GetStorage().Running = value ? 1 : 0;'''

NCTX_METHODS_NEW = '''        public unsafe int GetCounter()
        {
            if (System.Threading.Volatile.Read(ref _refState) < 0)
            {
                return 0;
            }

            nint ptr = _block.Pointer;
            return ptr != 0 ? Unsafe.AsRef<NativeCtxStorage>((void*)ptr).Counter : 0;
        }

        public unsafe void SetCounter(int value)
        {
            if (!TryAcquireCrossThread())
            {
                return;
            }

            try
            {
                nint ptr = _block.Pointer;
                if (ptr != 0)
                {
                    Unsafe.AsRef<NativeCtxStorage>((void*)ptr).Counter = value;
                }
            }
            finally
            {
                ReleaseCrossThread();
            }
        }

        public unsafe bool GetRunning()
        {
            if (System.Threading.Volatile.Read(ref _refState) < 0)
            {
                return false;
            }

            nint ptr = _block.Pointer;
            return ptr != 0 && Unsafe.AsRef<NativeCtxStorage>((void*)ptr).Running != 0;
        }

        public unsafe void SetRunning(bool value)
        {
            if (!TryAcquireCrossThread())
            {
                return;
            }

            try
            {
                nint ptr = _block.Pointer;
                if (ptr != 0)
                {
                    Unsafe.AsRef<NativeCtxStorage>((void*)ptr).Running = value ? 1 : 0;
                }
            }
            finally
            {
                ReleaseCrossThread();
            }
        }

        public unsafe void SetSyncFlag(int bit)
        {
            if (!TryAcquireCrossThread())
            {
                return;
            }

            try
            {
                nint ptr = _block.Pointer;
                if (ptr != 0)
                {
                    System.Threading.Interlocked.Or(ref Unsafe.AsRef<NativeCtxStorage>((void*)ptr).SyncFlags, bit);
                }
            }
            finally
            {
                ReleaseCrossThread();
            }
        }

        public unsafe int ClearInterruptFlag()
        {
            if (System.Threading.Volatile.Read(ref _refState) < 0)
            {
                return 0;
            }

            nint ptr = _block.Pointer;
            return ptr != 0 ? System.Threading.Interlocked.And(ref Unsafe.AsRef<NativeCtxStorage>((void*)ptr).SyncFlags, ~1) : 0;
        }

        public unsafe void SetTickStatePtr(nint value)
        {
            if (!TryAcquireCrossThread())
            {
                return;
            }

            try
            {
                nint ptr = _block.Pointer;
                if (ptr != 0)
                {
                    Unsafe.AsRef<NativeCtxStorage>((void*)ptr).TickStatePtr = value;
                }
            }
            finally
            {
                ReleaseCrossThread();
            }
        }'''

NCTX_OFFSETS_OLD = '''        public static int GetRunningOffset()
        {
            return StorageOffset(ref _dummyStorage, ref _dummyStorage.Running);
        }

        private static int StorageOffset<T>(ref NativeCtxStorage storage, ref T target)
        {
            return (int)Unsafe.ByteOffset(ref Unsafe.As<NativeCtxStorage, T>(ref storage), ref target);
        }

        private unsafe ref NativeCtxStorage GetStorage() => ref Unsafe.AsRef<NativeCtxStorage>((void*)_block.Pointer);

        public void Dispose() => _block.Dispose();'''

NCTX_OFFSETS_NEW = '''        public static int GetRunningOffset()
        {
            return StorageOffset(ref _dummyStorage, ref _dummyStorage.Running);
        }

        public static int GetSyncFlagsOffset()
        {
            return StorageOffset(ref _dummyStorage, ref _dummyStorage.SyncFlags);
        }

        public static int GetTickStatePtrOffset()
        {
            return StorageOffset(ref _dummyStorage, ref _dummyStorage.TickStatePtr);
        }

        public static int GetDispatchCachePtrOffset()
        {
            return StorageOffset(ref _dummyStorage, ref _dummyStorage.DispatchCachePtr);
        }

        public static int GetDispatchCacheEpochOffset()
        {
            return StorageOffset(ref _dummyStorage, ref _dummyStorage.DispatchCacheEpoch);
        }

        private static int StorageOffset<T>(ref NativeCtxStorage storage, ref T target)
        {
            return (int)Unsafe.ByteOffset(ref Unsafe.As<NativeCtxStorage, T>(ref storage), ref target);
        }

        private unsafe ref NativeCtxStorage GetStorage() => ref Unsafe.AsRef<NativeCtxStorage>((void*)_block.Pointer);

        public unsafe void Dispose()
        {
            if ((System.Threading.Interlocked.Or(ref _refState, int.MinValue) & int.MinValue) != 0)
            {
                return;
            }

            int spins = 0;
            while ((System.Threading.Volatile.Read(ref _refState) & 0x7FFFFFFF) != 0)
            {
                if (++spins < 64)
                {
                    System.Threading.Thread.SpinWait(16);
                }
                else
                {
                    System.Threading.Thread.Yield();
                }
            }

            nint ptr = _block.Pointer;
            if (ptr != 0)
            {
                ref NativeCtxStorage storage = ref Unsafe.AsRef<NativeCtxStorage>((void*)ptr);
                nint cachePtr = storage.DispatchCachePtr;
                if (cachePtr != 0)
                {
                    storage.DispatchCachePtr = 0;
                    System.Runtime.InteropServices.NativeMemory.AlignedFree((void*)cachePtr);
                }
            }

            _block.Dispose();
        }'''

NCOFF_OLD = '''        public static int RunningOffset => NativeContext.GetRunningOffset();
        public static int CounterOffset => NativeContext.GetCounterOffset();
        public static int DispatchAddressOffset => NativeContext.GetDispatchAddressOffset();
    }'''

NCOFF_NEW = '''        public static int RunningOffset => NativeContext.GetRunningOffset();
        public static int CounterOffset => NativeContext.GetCounterOffset();
        public static int DispatchAddressOffset => NativeContext.GetDispatchAddressOffset();
        public static int SyncFlagsOffset => NativeContext.GetSyncFlagsOffset();
        public static int TickStatePtrOffset => NativeContext.GetTickStatePtrOffset();
    }'''

# 3. ExecutionContext.cs & NativeInterface.cs
ECTX_FIELD_OLD = '''        private bool _interrupted;
        private readonly ICounter _counter;'''

ECTX_FIELD_NEW = '''        private readonly ICounter _counter;'''

ECTX_CTOR_OLD = '''            Running = true;

            _nativeContext.SetCounter(MinCountForCheck);
        }'''

ECTX_CTOR_NEW = '''            if (counter is TickSource tickSource)
            {
                _nativeContext.SetTickStatePtr(tickSource.NativeTickStatePtr);
            }

            Running = true;

            _nativeContext.SetCounter(MinCountForCheck);
        }'''

ECTX_SYNC_OLD = '''        internal void CheckInterrupt()
        {
            if (_interrupted)
            {
                _interrupted = false;

                _interruptCallback?.Invoke(this);
            }

            _nativeContext.SetCounter(MinCountForCheck);
        }

        public void RequestInterrupt()
        {
            _interrupted = true;
        }'''

ECTX_SYNC_NEW = '''        internal void CheckInterrupt()
        {
            NativeContext nc = _nativeContext;
            if (nc == null)
            {
                return;
            }

            if ((nc.ClearInterruptFlag() & 1) != 0)
            {
                _interruptCallback?.Invoke(this);
            }

            nc.SetCounter(MinCountForCheck);
        }

        internal bool CheckInterruptWithoutCounter()
        {
            NativeContext nc = _nativeContext;
            if (nc == null)
            {
                return false;
            }

            if ((nc.ClearInterruptFlag() & 1) != 0)
            {
                _interruptCallback?.Invoke(this);
            }

            return Running;
        }

        public void RequestInterrupt()
        {
            NativeContext nc = _nativeContext;
            if (nc != null)
            {
                nc.SetSyncFlag(1);
            }
        }'''

ECTX_STOP_OLD = '''        public void StopRunning()
        {
            Running = false;

            _nativeContext.SetCounter(0);
        }'''

ECTX_STOP_NEW = '''        public void StopRunning()
        {
            Running = false;
            NativeContext nc = _nativeContext;
            if (nc != null)
            {
                nc.SetSyncFlag(2);
                nc.SetCounter(0);
            }
        }'''

ECTX_DISPOSE_OLD = '''        protected virtual void Dispose(bool disposing)
        {
            _nativeContext.Dispose();
        }'''

ECTX_DISPOSE_NEW = '''        protected virtual void Dispose(bool disposing)
        {
            NativeContext nc = _nativeContext;
            if (nc != null)
            {
                nc.Dispose();
            }
        }'''

NI_SVC_OLD = '''        public static void SupervisorCall(ulong address, int imm)
        {
            GetContext().OnSupervisorCall(address, imm);
        }'''

NI_SVC_NEW = '''        public static void SupervisorCall(ulong address, int imm)
        {
            GetContext().OnSupervisorCall(address, imm);
        }

        public static ulong SupervisorCallAndSync(ulong address, int imm)
        {
            ExecutionContext context = GetContext();
            context.OnSupervisorCall(address, imm);
            return context.CheckInterruptWithoutCounter() ? 1UL : 0UL;
        }'''

# 4. Translator.cs & TranslatorStubs.cs
TR_FIELDS_OLD = '''        private readonly TranslatedEntries _entries = new();
        private readonly NoWxCache _noWxCache;'''

TR_FIELDS_NEW = '''        private readonly TranslatedEntries _entries = new();
        private unsafe ulong* _dispatchEpochPtr;
        private readonly NoWxCache _noWxCache;'''

TR_CTOR_OLD = '''            Functions = new TranslatorCache<TranslatedFunction>();
            FunctionTable = functionTable;
            Stubs = _dualMappedNoWxCache == null ? new TranslatorStubs(FunctionTable, _noWxCache) : new TranslatorStubs(FunctionTable, _dualMappedNoWxCache);'''

TR_CTOR_NEW = '''            unsafe
            {
                _dispatchEpochPtr = (ulong*)NativeMemory.AlignedAlloc(sizeof(ulong), sizeof(ulong));
                *_dispatchEpochPtr = 0;
            }

            Functions = new TranslatorCache<TranslatedFunction>();
            FunctionTable = functionTable;
            unsafe
            {
                Stubs = _dualMappedNoWxCache == null
                    ? new TranslatorStubs(FunctionTable, _noWxCache, (nint)_dispatchEpochPtr)
                    : new TranslatorStubs(FunctionTable, _dualMappedNoWxCache, (nint)_dispatchEpochPtr);
            }'''

TR_INVAL_OLD = '''            int overlapsCount = Functions.GetOverlaps(address, size, ref overlapAddresses);

            for (int index = 0; index < overlapsCount; index++)'''

TR_INVAL_NEW = '''            int overlapsCount = Functions.GetOverlaps(address, size, ref overlapAddresses);

            if (overlapsCount > 0)
            {
                unsafe
                {
                    if (_dispatchEpochPtr != null)
                    {
                        Interlocked.Increment(ref System.Runtime.CompilerServices.Unsafe.AsRef<long>(_dispatchEpochPtr));
                    }
                }
            }

            for (int index = 0; index < overlapsCount; index++)'''

TR_CLEAR_OLD = '''        private void ClearJitCache()
        {
            List<TranslatedFunction> functions = Functions.AsList();'''

TR_CLEAR_NEW = '''        private void ClearJitCache()
        {
            unsafe
            {
                if (_dispatchEpochPtr != null)
                {
                    Interlocked.Increment(ref System.Runtime.CompilerServices.Unsafe.AsRef<long>(_dispatchEpochPtr));
                }
            }

            List<TranslatedFunction> functions = Functions.AsList();'''

TR_DISPOSE_OLD = '''                    Stubs.Dispose();
                    FunctionTable.Dispose();
                }

                _disposed = true;'''

TR_DISPOSE_NEW = '''                    Stubs.Dispose();
                    FunctionTable.Dispose();
                }

                unsafe
                {
                    if (_dispatchEpochPtr != null)
                    {
                        NativeMemory.AlignedFree(_dispatchEpochPtr);
                        _dispatchEpochPtr = null;
                    }
                }

                _disposed = true;'''

STUBS_FIELDS_OLD = '''        private readonly IAddressTable<ulong> _functionTable;
        private readonly NoWxCache _noWxCache;
        private readonly DualMappedNoWxCache _dualMappedNoWxCache;
        private readonly GetFunctionAddressDelegate _getFunctionAddressRef;
        private readonly nint _getFunctionAddress;
        private readonly Lazy<nint> _dispatchStub;
        private readonly Lazy<DispatcherFunction> _dispatchLoop;'''

STUBS_FIELDS_NEW = '''        private readonly IAddressTable<ulong> _functionTable;
        private readonly NoWxCache _noWxCache;
        private readonly DualMappedNoWxCache _dualMappedNoWxCache;
        private readonly nint _dispatchEpochPtr;
        private readonly nint _hostCounterReadersPtr;
        private readonly GetFunctionAddressDelegate _getFunctionAddressRef;
        private readonly nint _getFunctionAddress;
        private readonly Lazy<nint> _dispatchStub;
        private readonly Lazy<DispatcherFunction> _dispatchLoop;'''

STUBS_CTORS_OLD = '''        public TranslatorStubs(IAddressTable<ulong> functionTable, NoWxCache noWxCache)
        {
            ArgumentNullException.ThrowIfNull(functionTable);

            _functionTable = functionTable;
            _noWxCache = noWxCache;
            _getFunctionAddressRef = NativeInterface.GetFunctionAddress;
            _getFunctionAddress = Marshal.GetFunctionPointerForDelegate(_getFunctionAddressRef);
            _slowDispatchStub = new(GenerateSlowDispatchStub, isThreadSafe: true);
            _dispatchStub = new(GenerateDispatchStub, isThreadSafe: true);
            _dispatchLoop = new(GenerateDispatchLoop, isThreadSafe: true);
        }

        /// <summary>
        /// Initializes a new instance of the <see cref="TranslatorStubs"/> class with the specified
        /// <see cref="Translator"/> instance.
        /// </summary>
        /// <param name="functionTable">Function table used to store pointers to the functions that the guest code will call</param>
        /// <param name="noWxCache">Cache used on platforms that enforce W^X, otherwise should be null</param>
        /// <exception cref="ArgumentNullException"><paramref name="translator"/> is null</exception>
        public TranslatorStubs(IAddressTable<ulong> functionTable, DualMappedNoWxCache dualMappedNoWxCache)
        {
            ArgumentNullException.ThrowIfNull(functionTable);

            _functionTable = functionTable;
            _dualMappedNoWxCache = dualMappedNoWxCache;
            _getFunctionAddressRef = NativeInterface.GetFunctionAddress;
            _getFunctionAddress = Marshal.GetFunctionPointerForDelegate(_getFunctionAddressRef);
            _slowDispatchStub = new(GenerateSlowDispatchStub, isThreadSafe: true);
            _dispatchStub = new(GenerateDispatchStub, isThreadSafe: true);
            _dispatchLoop = new(GenerateDispatchLoop, isThreadSafe: true);
        }'''

STUBS_CTORS_NEW = '''        public TranslatorStubs(IAddressTable<ulong> functionTable, NoWxCache noWxCache, nint dispatchEpochPtr = 0)
        {
            ArgumentNullException.ThrowIfNull(functionTable);

            _functionTable = functionTable;
            _noWxCache = noWxCache;
            _dispatchEpochPtr = dispatchEpochPtr;
            _getFunctionAddressRef = NativeInterface.GetFunctionAddress;
            _getFunctionAddress = Marshal.GetFunctionPointerForDelegate(_getFunctionAddressRef);
            _slowDispatchStub = new(GenerateSlowDispatchStub, isThreadSafe: true);
            _dispatchStub = new(GenerateDispatchStub, isThreadSafe: true);
            _dispatchLoop = new(GenerateDispatchLoop, isThreadSafe: true);
            _hostCounterReadersPtr = InitHostCounterReaders();
        }

        /// <summary>
        /// Initializes a new instance of the <see cref="TranslatorStubs"/> class with the specified
        /// <see cref="Translator"/> instance.
        /// </summary>
        /// <param name="functionTable">Function table used to store pointers to the functions that the guest code will call</param>
        /// <param name="dualMappedNoWxCache">Dual-mapped cache used under TXM, otherwise should be null</param>
        /// <param name="dispatchEpochPtr">Optional pointer to per-translator invalidation epoch</param>
        /// <exception cref="ArgumentNullException"><paramref name="functionTable"/> is null</exception>
        public TranslatorStubs(IAddressTable<ulong> functionTable, DualMappedNoWxCache dualMappedNoWxCache, nint dispatchEpochPtr = 0)
        {
            ArgumentNullException.ThrowIfNull(functionTable);

            _functionTable = functionTable;
            _dualMappedNoWxCache = dualMappedNoWxCache;
            _dispatchEpochPtr = dispatchEpochPtr;
            _getFunctionAddressRef = NativeInterface.GetFunctionAddress;
            _getFunctionAddress = Marshal.GetFunctionPointerForDelegate(_getFunctionAddressRef);
            _slowDispatchStub = new(GenerateSlowDispatchStub, isThreadSafe: true);
            _dispatchStub = new(GenerateDispatchStub, isThreadSafe: true);
            _dispatchLoop = new(GenerateDispatchLoop, isThreadSafe: true);
            _hostCounterReadersPtr = InitHostCounterReaders();
        }

        private unsafe nint InitHostCounterReaders()
        {
            if (RuntimeInformation.ProcessArchitecture != Architecture.Arm64 ||
                (!OperatingSystem.IsIOS() && !OperatingSystem.IsMacOS()))
            {
                return 0;
            }

            CodeWriter writer = new();
            Assembler asm = new(writer);
            asm.Mrs(Register(0), 1, 3, 14, 0, 2); // CNTVCT_EL0
            asm.Ret();
            asm.Mrs(Register(0), 1, 3, 14, 0, 0); // CNTFRQ_EL0
            asm.Ret();

            nint ptr = Map(writer.AsByteSpan());
            if (ptr != 0)
            {
                ulong hostFreq = ((delegate* unmanaged<ulong>)(ptr + 8))();
                TickSource.RegisterHostCounterReader(ptr, hostFreq);
            }

            return ptr;
        }'''

STUBS_DISPOSE_OLD = '''            if (!_disposed)
            {
                if (_noWxCache == null || _dualMappedNoWxCache == null)
                {
                    if (_dispatchStub.IsValueCreated)
                    {
                        JitCache.Unmap(_dispatchStub.Value);
                    }

                    if (_dispatchLoop.IsValueCreated)
                    {
                        JitCache.Unmap(Marshal.GetFunctionPointerForDelegate(_dispatchLoop.Value));
                    }
                }

                _disposed = true;
            }'''

STUBS_DISPOSE_NEW = '''            if (!_disposed)
            {
                if (_hostCounterReadersPtr != 0)
                {
                    TickSource.UnregisterHostCounterReader(_hostCounterReadersPtr);
                }

                if (_noWxCache == null && _dualMappedNoWxCache == null)
                {
                    if (_hostCounterReadersPtr != 0)
                    {
                        JitCache.Unmap(_hostCounterReadersPtr);
                    }

                    if (_dispatchStub.IsValueCreated)
                    {
                        JitCache.Unmap(_dispatchStub.Value);
                    }

                    if (_dispatchLoop.IsValueCreated)
                    {
                        JitCache.Unmap(Marshal.GetFunctionPointerForDelegate(_dispatchLoop.Value));
                    }
                }

                _disposed = true;
            }'''

STUBS_DISPATCH_OLD = '''        private nint GenerateDispatchStub()
        {
            List<int> branchToFallbackOffsets = [];

            CodeWriter writer = new();

            if (RuntimeInformation.ProcessArchitecture == Architecture.Arm64)
            {
                Assembler asm = new(writer);
                RegisterSaveRestore rsr = new((1u << 19) | (1u << 21) | (1u << 22), hasCall: true);

                rsr.WritePrologue(ref asm);

                Operand context = Register(19);
                asm.Mov(context, Register(0));

                // Load the target guest address from the native context.
                Operand guestAddress = Register(16);

                asm.LdrRiUn(guestAddress, context, NativeContext.GetDispatchAddressOffset());

                // Check if guest address is within range of the AddressTable.
                asm.And(Register(17), guestAddress, Const(~_functionTable.Mask));

                branchToFallbackOffsets.Add(writer.InstructionPointer);

                asm.Cbnz(Register(17), 0);

                Operand page = Register(17);
                Operand index = Register(21);
                Operand mask = Register(22);

                asm.Mov(page, (ulong)_functionTable.Base);

                for (int i = 0; i < _functionTable.Levels.Length; i++)
                {
                    ref AddressTableLevel level = ref _functionTable.Levels[i];

                    asm.Mov(mask, level.Mask >> level.Index);
                    asm.And(index, mask, guestAddress, ArmShiftType.Lsr, level.Index);

                    if (i < _functionTable.Levels.Length - 1)
                    {
                        asm.LdrRr(page, page, index, ArmExtensionType.Uxtx, true);

                        branchToFallbackOffsets.Add(writer.InstructionPointer);

                        asm.Cbz(page, 0);
                    }
                }

                asm.LdrRr(page, page, index, ArmExtensionType.Uxtx, true);

                rsr.WriteEpilogue(ref asm);

                asm.Br(page);

                foreach (int branchOffset in branchToFallbackOffsets)
                {
                    uint branchInst = writer.ReadInstructionAt(branchOffset);
                    Debug.Assert(writer.InstructionPointer > branchOffset);
                    writer.WriteInstructionAt(branchOffset, branchInst | ((uint)(writer.InstructionPointer - branchOffset) << 5));
                }

                // Fallback.
                asm.Mov(Register(0), Register(29));
                asm.Mov(Register(1), guestAddress);
                asm.Mov(Register(16), (ulong)_getFunctionAddress);
                asm.Blr(Register(16));
                asm.Mov(Register(16), Register(0));
                asm.Mov(Register(0), Register(19));

                rsr.WriteEpilogue(ref asm);

                asm.Br(Register(16));
            }
            else
            {
                throw new PlatformNotSupportedException();
            }

            return Map(writer.AsByteSpan());
        }'''

STUBS_DISPATCH_NEW = '''        private nint GenerateDispatchStub()
        {
            List<int> branchToFallbackOffsets = [];
            List<int> branchToWalkOffsets = [];
            int branchToClearCache = -1;

            CodeWriter writer = new();

            if (RuntimeInformation.ProcessArchitecture == Architecture.Arm64)
            {
                Assembler asm = new(writer);
                Operand context = Register(0);
                Operand guestAddress = Register(16);
                Operand slotReg = Register(1);
                Operand idxReg = Register(2);
                Operand scratchA = Register(3);
                Operand scratchB = Register(4);
                Operand xzr = new(31, RegisterType.Integer, OperandType.I64);

                // Frameless fast path: X0 stays context, only volatile X1..X4/X9..X11/X16..X17 are touched.
                asm.LdrRiUn(guestAddress, context, NativeContext.GetDispatchAddressOffset());
                asm.And(Register(17), guestAddress, Const(~_functionTable.Mask));
                branchToFallbackOffsets.Add(writer.InstructionPointer);
                asm.Cbnz(Register(17), 0);

                if (_dispatchEpochPtr != 0)
                {
                    asm.LdrRiUn(slotReg, context, NativeContext.GetDispatchCachePtrOffset());
                    branchToWalkOffsets.Add(writer.InstructionPointer);
                    asm.Cbz(slotReg, 0);

                    asm.Mov(Register(9), (ulong)_dispatchEpochPtr);
                    asm.LdrRiUn(Register(9), Register(9), 0);
                    asm.LdrRiUn(Register(10), context, NativeContext.GetDispatchCacheEpochOffset());
                    asm.Eor(Register(11), Register(9), Register(10));
                    branchToClearCache = writer.InstructionPointer;
                    asm.Cbnz(Register(11), 0);

                    asm.Ubfx(idxReg, guestAddress, 2, 10);
                    asm.Lsl(idxReg, idxReg, Const(4));
                    asm.Add(slotReg, slotReg, idxReg);
                    asm.LdpRiUn(scratchA, scratchB, slotReg, 0);
                    asm.Eor(scratchA, scratchA, guestAddress);
                    branchToWalkOffsets.Add(writer.InstructionPointer);
                    asm.Cbnz(scratchA, 0);
                    branchToWalkOffsets.Add(writer.InstructionPointer);
                    asm.Cbz(scratchB, 0);
                    asm.Br(scratchB);

                    // Cold epoch mismatch: clear 1024 direct-mapped entries in place.
                    uint cbnzClear = writer.ReadInstructionAt(branchToClearCache);
                    writer.WriteInstructionAt(branchToClearCache, cbnzClear | (((uint)(writer.InstructionPointer - branchToClearCache) & 0x7ffffu) << 5));

                    asm.Mov(idxReg, slotReg);
                    asm.Mov(scratchA, 1024UL);
                    int clearLoopTop = writer.InstructionPointer;
                    asm.StpRiUn(xzr, xzr, idxReg, 0);
                    asm.Add(idxReg, idxReg, Const(16));
                    asm.Subs(scratchA, scratchA, Const(1));
                    asm.B(ArmCondition.Ne, (clearLoopTop - writer.InstructionPointer) * 4);
                    asm.StrRiUn(Register(9), context, NativeContext.GetDispatchCacheEpochOffset());

                    asm.Ubfx(idxReg, guestAddress, 2, 10);
                    asm.Lsl(idxReg, idxReg, Const(4));
                    asm.Add(slotReg, slotReg, idxReg);
                }

                int walkStart = writer.InstructionPointer;
                foreach (int branchOffset in branchToWalkOffsets)
                {
                    uint branchInst = writer.ReadInstructionAt(branchOffset);
                    Debug.Assert(walkStart > branchOffset);
                    writer.WriteInstructionAt(branchOffset, branchInst | (((uint)(walkStart - branchOffset) & 0x7ffffu) << 5));
                }

                Operand page = Register(17);
                asm.Mov(page, (ulong)_functionTable.Base);

                for (int i = 0; i < _functionTable.Levels.Length; i++)
                {
                    ref AddressTableLevel level = ref _functionTable.Levels[i];

                    asm.Ubfx(idxReg, guestAddress, level.Index, level.Length);
                    asm.LdrRr(page, page, idxReg, ArmExtensionType.Uxtx, true);

                    branchToFallbackOffsets.Add(writer.InstructionPointer);
                    asm.Cbz(page, 0);
                }

                // Never populate L1 cache with SlowDispatchStub; miss straight to slow fallback.
                asm.Mov(Register(10), (ulong)SlowDispatchStub);
                asm.Eor(Register(10), page, Register(10));
                branchToFallbackOffsets.Add(writer.InstructionPointer);
                asm.Cbz(Register(10), 0);

                if (_dispatchEpochPtr != 0)
                {
                    int skipCacheStoreBranch = writer.InstructionPointer;
                    asm.Cbz(slotReg, 0);
                    asm.StpRiUn(guestAddress, page, slotReg, 0);
                    uint skipInst = writer.ReadInstructionAt(skipCacheStoreBranch);
                    writer.WriteInstructionAt(skipCacheStoreBranch, skipInst | (((uint)(writer.InstructionPointer - skipCacheStoreBranch) & 0x7ffffu) << 5));
                }

                asm.Br(page);

                foreach (int branchOffset in branchToFallbackOffsets)
                {
                    uint branchInst = writer.ReadInstructionAt(branchOffset);
                    Debug.Assert(writer.InstructionPointer > branchOffset);
                    writer.WriteInstructionAt(branchOffset, branchInst | (((uint)(writer.InstructionPointer - branchOffset) & 0x7ffffu) << 5));
                }

                // Cold miss fallback: build frame only when translating a new block.
                RegisterSaveRestore rsr = new(1u << 19, hasCall: true);
                rsr.WritePrologue(ref asm);
                asm.Mov(Register(19), context);
                asm.Mov(Register(0), Register(29));
                asm.Mov(Register(1), guestAddress);
                asm.Mov(Register(16), (ulong)_getFunctionAddress);
                asm.Blr(Register(16));
                asm.Mov(Register(16), Register(0));
                asm.Mov(Register(0), Register(19));
                rsr.WriteEpilogue(ref asm);
                asm.Br(Register(16));
            }
            else
            {
                throw new PlatformNotSupportedException();
            }

            return Map(writer.AsByteSpan());
        }'''

STUBS_FPSR_OLD = '''            asm.LdrRiUn(tempRegister, context, loadOffset);
            asm.MsrFpcr(tempRegister);
            asm.MsrFpsr(tempRegister2);'''

STUBS_FPSR_NEW = '''            asm.LdrRiUn(tempRegister, context, loadOffset);
            asm.MsrFpcr(tempRegister);
            asm.MsrFpsr(tempRegister);'''

# 5. DualMappedNoWxCache.cs & JitSupportDarwin.cs
DUAL_OLD = '''        public unsafe nint Map(ReadOnlySpan<byte> code, ulong guestAddress, ulong guestSize)
        {
            if (TryGetCachedFunction(guestAddress, out nint funcPtr))
            {
                return funcPtr;
            }

            lock (_lock)
            {
                if (TryGetSharedFunction(guestAddress, out funcPtr))
                {
                    return funcPtr;
                }

                int funcOffset = _sharedCache.Allocate(code.Length);

                funcPtr = _sharedCache.RwPointer + funcOffset;
                code.CopyTo(new Span<byte>((void*)funcPtr, code.Length));
                _sharedCache.SysIcacheInvalidate(funcOffset, code.Length);

                funcPtr = _sharedCache.RxPointer + funcOffset;
                RegisterFunction(guestAddress, new TranslatedFunction(funcPtr, guestSize));

                return funcPtr;
            }
        }'''

DUAL_NEW = '''        public unsafe nint Map(ReadOnlySpan<byte> code, ulong guestAddress, ulong guestSize)
        {
            int funcOffset;
            nint rwPtr;
            nint rxPtr;

            lock (_lock)
            {
                if (TryGetSharedFunction(guestAddress, out nint existingPtr))
                {
                    return existingPtr;
                }

                funcOffset = _sharedCache.Allocate(code.Length);
                rwPtr = _sharedCache.RwPointer + funcOffset;
                rxPtr = _sharedCache.RxPointer + funcOffset;
            }

            code.CopyTo(new Span<byte>((void*)rwPtr, code.Length));
            _sharedCache.SysIcacheInvalidate(funcOffset, code.Length);

            TranslatedFunction newFunc = new(rxPtr, guestSize);
            TranslatedFunction published = _translator.Functions.GetOrAdd(guestAddress, guestSize, newFunc);
            if (published != newFunc)
            {
                return published.FuncPointer;
            }

            _translator.RegisterFunction(guestAddress, newFunc);
            return rxPtr;
        }'''

DUAL_REG_OLD = '''        private void RegisterFunction(ulong address, TranslatedFunction func)
        {
            TranslatedFunction oldFunc = _translator.Functions.GetOrAdd(address, func.GuestSize, func);

            Debug.Assert(oldFunc == func);

            _translator.RegisterFunction(address, func);
        }'''

DUAL_REG_NEW = '''        private void RegisterFunction(ulong address, TranslatedFunction func)
        {
            _translator.RegisterFunction(address, func);
        }'''

JSD_OLD = '''        [LibraryImport("libc", EntryPoint = "sys_icache_invalidate", SetLastError = true)]
        public static partial void SysIcacheInvalidate(nint start, nint len);'''

JSD_NEW = '''        [LibraryImport("libc", EntryPoint = "sys_icache_invalidate")]
        public static partial void SysIcacheInvalidate(nint start, nint len);'''

# 6. AddressTable.cs (lock-free read fast path) & AddressSpacePartitionAllocator.cs (lock-free fault snapshot)
AT_FIELD_OLD = '''        private bool _disposed;
        private TEntry** _table;'''

AT_FIELD_NEW = '''        private bool _disposed;
        private TEntry** _table;
        private nint _rootPtr;'''

AT_OLD = '''        public ref TEntry GetValue(ulong address)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);

            if (!IsValid(address))
            {
                throw new ArgumentException($"Address 0x{address:X} is not mapped onto the table.", nameof(address));
            }

            lock (_pages)
            {
                TEntry* page = GetPage(address);

                long index = Levels[^1].GetValue(address);

                EnsureMapped((nint)(page + index));

                return ref page[index];
            }
        }'''

AT_NEW = '''        public ref TEntry GetValue(ulong address)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);

            if (!IsValid(address))
            {
                throw new ArgumentException($"Address 0x{address:X} is not mapped onto the table.", nameof(address));
            }

            if (!Sparse)
            {
                TEntry** fastPage = (TEntry**)Volatile.Read(ref _rootPtr);
                if (fastPage != null)
                {
                    bool hit = true;
                    for (int i = 0; i < Levels.Length - 1; i++)
                    {
                        ref AddressTableLevel level = ref Levels[i];
                        nint next = Volatile.Read(ref ((nint*)fastPage)[level.GetValue(address)]);
                        if (next == 0)
                        {
                            hit = false;
                            break;
                        }
                        fastPage = (TEntry**)next;
                    }

                    if (hit)
                    {
                        long fastIndex = Levels[^1].GetValue(address);
                        return ref ((TEntry*)fastPage)[fastIndex];
                    }
                }
            }

            lock (_pages)
            {
                TEntry* page = GetPage(address);

                long index = Levels[^1].GetValue(address);

                EnsureMapped((nint)(page + index));

                return ref page[index];
            }
        }'''

AT_GETPAGE_OLD = '''                if (nextPage == null || nextPage == _fillBottomLevelPtr)
                {
                    ref AddressTableLevel nextLevel = ref Levels[i + 1];

                    if (i == Levels.Length - 2)
                    {
                        nextPage = (TEntry*)Allocate(1 << nextLevel.Length, Fill, leaf: true);
                    }
                    else
                    {
                        nextPage = (TEntry*)Allocate(1 << nextLevel.Length, GetFillValue(i), leaf: false);
                    }
                }'''

AT_GETPAGE_NEW = '''                if (nextPage == null || nextPage == _fillBottomLevelPtr)
                {
                    ref AddressTableLevel nextLevel = ref Levels[i + 1];
                    TEntry* allocated;

                    if (i == Levels.Length - 2)
                    {
                        allocated = (TEntry*)Allocate(1 << nextLevel.Length, Fill, leaf: true);
                    }
                    else
                    {
                        allocated = (TEntry*)Allocate(1 << nextLevel.Length, GetFillValue(i), leaf: false);
                    }

                    Volatile.Write(ref ((nint*)page)[level.GetValue(address)], (nint)allocated);
                    nextPage = allocated;
                }'''

AT_ROOT_OLD = '''            if (_table == null)
            {
                if (Levels.Length == 1)
                    _table = (TEntry**)Allocate(1 << Levels[0].Length, Fill, leaf: true);
                else
                    _table = (TEntry**)Allocate(1 << Levels[0].Length, GetFillValue(0), leaf: false);
            }'''

AT_ROOT_NEW = '''            if (_table == null)
            {
                if (Levels.Length == 1)
                    _table = (TEntry**)Allocate(1 << Levels[0].Length, Fill, leaf: true);
                else
                    _table = (TEntry**)Allocate(1 << Levels[0].Length, GetFillValue(0), leaf: false);

                Volatile.Write(ref _rootPtr, (nint)_table);
            }'''

ASPA_USE_OLD = '''using System;'''
ASPA_USE_NEW = '''using System;
using System.Collections.Generic;
using System.Threading;'''

ASPA_BLOCK_OLD = '''            private readonly AddressIntrusiveRedBlackTree<Mapping> _mappingTree;

            // type is not Lock due to the unique usage of this mechanism,
            // an arbitrary object is used as the lock passed in by constructor.
            private readonly object _lock;

            public Block(MemoryTracking tracking, Func<ulong, ulong> readPtCallback, MemoryBlock memory, ulong size, object locker) : base(memory, size)
            {
                _tracking = tracking;
                _readPtCallback = readPtCallback;
                _memoryEh = new(memory, null, tracking, VirtualMemoryEvent);
                _mappingTree = new();
                _lock = locker;
            }

            public void AddMapping(ulong offset, ulong size, ulong va, ulong endVa)
            {
                _mappingTree.Add(new(offset, size, va, endVa));
            }

            public void RemoveMapping(ulong offset, ulong size)
            {
                _mappingTree.Remove(_mappingTree.GetNode(offset));
            }

            private ulong VirtualMemoryEvent(ulong address, ulong size, bool write)
            {
                Mapping map;

                lock (_lock)
                {
                    map = _mappingTree.GetNode(address);
                }'''

ASPA_BLOCK_NEW = '''            private readonly AddressIntrusiveRedBlackTree<Mapping> _mappingTree;
            private readonly List<Mapping> _mappings = [];
            private Mapping[] _snapshot = [];

            // type is not Lock due to the unique usage of this mechanism,
            // an arbitrary object is used as the lock passed in by constructor.
            private readonly object _lock;

            public Block(MemoryTracking tracking, Func<ulong, ulong> readPtCallback, MemoryBlock memory, ulong size, object locker) : base(memory, size)
            {
                _tracking = tracking;
                _readPtCallback = readPtCallback;
                _memoryEh = new(memory, null, tracking, VirtualMemoryEvent);
                _mappingTree = new();
                _lock = locker;
            }

            private void RebuildSnapshotLocked()
            {
                _mappings.Sort((a, b) => a.Address.CompareTo(b.Address));
                Volatile.Write(ref _snapshot, _mappings.ToArray());
            }

            private static Mapping FindMapping(Mapping[] snap, ulong address)
            {
                int lo = 0;
                int hi = snap.Length - 1;
                while (lo <= hi)
                {
                    int mid = lo + ((hi - lo) >> 1);
                    Mapping m = snap[mid];
                    if (address < m.Address)
                    {
                        hi = mid - 1;
                    }
                    else if (address < m.EndAddress)
                    {
                        return m;
                    }
                    else
                    {
                        lo = mid + 1;
                    }
                }

                return null;
            }

            public void AddMapping(ulong offset, ulong size, ulong va, ulong endVa)
            {
                Mapping node = new(offset, size, va, endVa);
                _mappingTree.Add(node);
                _mappings.Add(node);
                RebuildSnapshotLocked();
            }

            public void RemoveMapping(ulong offset, ulong size)
            {
                Mapping node = _mappingTree.GetNode(offset);
                _mappingTree.Remove(node);
                if (node != null)
                {
                    _mappings.Remove(node);
                }
                RebuildSnapshotLocked();
            }

            private ulong VirtualMemoryEvent(ulong address, ulong size, bool write)
            {
                Mapping map = FindMapping(Volatile.Read(ref _snapshot), address);
                if (map == null)
                {
                    lock (_lock)
                    {
                        map = _mappingTree.GetNode(address);
                    }
                }'''

# 7. MultiBlock.cs, RegisterAllocator.cs, Decoder.cs, RegisterSaveRestore.cs, TailMerger.cs
MB_OLD = '''        public readonly bool HasHostCall;
        public readonly bool HasMemoryInstruction;
        public readonly bool IsTruncated;

        public int Count => Blocks.Count;

        public IBlock this[int index] => Blocks[index];

        public MultiBlock(List<Block> blocks, RegisterMask globalUseMask, bool hasHostCall, bool hasMemoryInstruction)
        {
            Blocks = blocks;

            (ReadMasks, WriteMasks) = DataFlow.GetGlobalUses(this);

            GlobalUseMask = globalUseMask;
            HasHostCall = hasHostCall;
            HasMemoryInstruction = hasMemoryInstruction;
            IsTruncated = blocks[^1].IsTruncated;
        }'''

MB_NEW = '''        public readonly bool HasHostCall;
        public readonly bool HasSpillCall;
        public readonly bool HasMemoryInstruction;
        public readonly bool IsTruncated;

        public int Count => Blocks.Count;

        public IBlock this[int index] => Blocks[index];

        public MultiBlock(List<Block> blocks, RegisterMask globalUseMask, bool hasHostCall, bool hasMemoryInstruction, bool hasSpillCall = false)
        {
            Blocks = blocks;

            (ReadMasks, WriteMasks) = DataFlow.GetGlobalUses(this);

            GlobalUseMask = globalUseMask;
            HasHostCall = hasHostCall;
            HasSpillCall = hasSpillCall;
            HasMemoryInstruction = hasMemoryInstruction;
            IsTruncated = blocks[^1].IsTruncated;
        }'''

RA_CTOR_OLD = '''        public RegisterAllocator(MemoryManagerType mmType, uint gprMask, uint fpSimdMask, uint pStateMask, bool hasHostCall)
        {
            _gprMask = gprMask;
            _fpSimdMask = fpSimdMask;
            _pStateMask = pStateMask;

            if (hasHostCall)
            {
                // If the function has calls, we can avoid the need to spill those registers across
                // calls by puting them on callee saved registers.

                FixedContextRegister = AllocateAndMarkTempGprRegisterWithPreferencing();
                FixedPageTableRegister = AllocateAndMarkTempGprRegisterWithPreferencing();
            }
            else
            {
                FixedContextRegister = AllocateAndMarkTempGprRegister();
                FixedPageTableRegister = AllocateAndMarkTempGprRegister();
            }

            _tempGprsMask = (1u << FixedContextRegister) | (1u << FixedPageTableRegister);

            _registerMap = new int[32];

            for (int index = 0; index < _registerMap.Length; index++)
            {
                _registerMap[index] = index;
            }

            BuildRegisterMap(_registerMap);

            Span<int> tempRegisters = stackalloc int[CalculateMaxTemps(mmType)];'''

RA_CTOR_NEW = '''        public RegisterAllocator(
            MemoryManagerType mmType,
            uint gprMask,
            uint fpSimdMask,
            uint pStateMask,
            bool hasHostCall,
            bool hasMemoryInstruction = true,
            int minTempCount = -1)
        {
            _gprMask = gprMask;
            _fpSimdMask = fpSimdMask;
            _pStateMask = pStateMask;

            if (hasHostCall)
            {
                // If the function has calls, we can avoid the need to spill those registers across
                // calls by puting them on callee saved registers.

                FixedContextRegister = AllocateAndMarkTempGprRegisterWithPreferencing();
                FixedPageTableRegister = hasMemoryInstruction ? AllocateAndMarkTempGprRegisterWithPreferencing() : -1;
            }
            else
            {
                FixedContextRegister = AllocateAndMarkTempGprRegister();
                FixedPageTableRegister = hasMemoryInstruction ? AllocateAndMarkTempGprRegister() : -1;
            }

            _tempGprsMask = (1u << FixedContextRegister) | (FixedPageTableRegister >= 0 ? (1u << FixedPageTableRegister) : 0u);

            _registerMap = new int[32];

            for (int index = 0; index < _registerMap.Length; index++)
            {
                _registerMap[index] = index;
            }

            BuildRegisterMap(_registerMap);

            int maxTemps = minTempCount >= 0 ? minTempCount : (hasMemoryInstruction ? CalculateMaxTemps(mmType) : 1);
            Span<int> tempRegisters = stackalloc int[maxTemps];'''

RA_TEMPS_OLD = '''        public static int CalculateMaxTemps(MemoryManagerType mmType)
        {
            return mmType.IsHostMapped ? 1 : 2;
        }

        public static int CalculateMaxTempsInclFixed(MemoryManagerType mmType)
        {
            return CalculateMaxTemps(mmType) + 2;
        }'''

RA_TEMPS_NEW = '''        public static int CalculateMaxTemps(MemoryManagerType mmType)
        {
            return mmType.IsHostMapped ? 1 : 2;
        }

        public static int CalculateMaxTempsInclFixed(MemoryManagerType mmType, bool hasMemoryInstruction = true, bool hasCntpct = false)
        {
            int temps = hasMemoryInstruction ? CalculateMaxTemps(mmType) : (hasCntpct ? 2 : 1);
            int fixedCount = hasMemoryInstruction ? 2 : 1;
            return temps + fixedCount;
        }'''

DEC_DECODE_MULTI_OLD = '''            bool hasHostCall = false;
            bool hasMemoryInstruction = false;
            int totalInsts = 0;
            CodeReader code = CodeReader.For(memoryManager);
            EntryStop entryStop = new(TranslatedEntries.Current, address);

            while (true)
            {
                Block block = Decode(cpuPreset, memoryManager, code, address, ref totalInsts, ref useMask, ref hasHostCall, ref hasMemoryInstruction, ref entryStop);'''

DEC_DECODE_MULTI_NEW = '''            bool hasHostCall = false;
            bool hasSpillCall = false;
            bool hasMemoryInstruction = false;
            bool hasCntpct = false;
            int totalInsts = 0;
            CodeReader code = CodeReader.For(memoryManager);
            EntryStop entryStop = new(TranslatedEntries.Current, address);

            while (true)
            {
                Block block = Decode(cpuPreset, memoryManager, code, address, ref totalInsts, ref useMask, ref hasHostCall, ref hasSpillCall, ref hasMemoryInstruction, ref hasCntpct, ref entryStop);'''

DEC_RET_OLD = '''            return new(blocks, useMask, hasHostCall, hasMemoryInstruction);'''
DEC_RET_NEW = '''            return new(blocks, useMask, hasHostCall, hasMemoryInstruction, hasSpillCall);'''

DEC_SIG_OLD = '''        private static Block Decode(
            CpuPreset cpuPreset,
            IMemoryManager memoryManager,
            CodeReader code,
            ulong address,
            ref int totalInsts,
            ref RegisterMask useMask,
            ref bool hasHostCall,
            ref bool hasMemoryInstruction,
            ref EntryStop entryStop)'''

DEC_SIG_NEW = '''        private static Block Decode(
            CpuPreset cpuPreset,
            IMemoryManager memoryManager,
            CodeReader code,
            ulong address,
            ref int totalInsts,
            ref RegisterMask useMask,
            ref bool hasHostCall,
            ref bool hasSpillCall,
            ref bool hasMemoryInstruction,
            ref bool hasCntpct,
            ref EntryStop entryStop)'''

DEC_CHECK_OLD = '''                if (CalculateAvailableTemps(tempGprUseMask) < CalculateRequiredGprTemps(memoryManager.Type, tempGprUseMask) ||
                    totalInsts++ >= MaxInstructionsPerFunction)
                {
                    isTruncated = true;
                    address -= 4UL;

                    break;
                }

                gprUseMask = tempGprUseMask;

                uint instPStateReadMask = 0;
                uint instPStateWriteMask = 0;

                if (flags.HasFlag(InstFlags.Nzcv) || IsMrsNzcv(encoding))
                {
                    instPStateReadMask = NzcvFlags;
                }
                else if (flags.HasFlag(InstFlags.C))
                {
                    instPStateReadMask = CFlag;
                }

                if (flags.HasFlag(InstFlags.S) || IsMsrNzcv(encoding))
                {
                    instPStateWriteMask = NzcvFlags;
                }

                if (flags.HasFlag(InstFlags.Memory) || name == InstName.Sys)
                {
                    hasMemoryInstruction = true;
                }

                fpSimdUseMask |= instFpSimdReadMask | instFpSimdWriteMask;
                pStateUseMask |= instPStateReadMask | instPStateWriteMask;

                if (name.IsSystemOrCall && !hasHostCall)
                {
                    hasHostCall = name.IsCall || InstEmitSystem.NeedsCall(encoding);
                }'''

DEC_CHECK_NEW = '''                bool instUsesMem = flags.HasFlag(InstFlags.Memory) || (name == InstName.Sys && !InstEmitMemory.ShouldElideSysOrPrefetch(memoryManager.Type, name, encoding));
                bool instUsesCntpct = name.IsSystemOrCall && InstEmitSystem.IsCntpctEl0Call(encoding);
                bool nextHasMem = hasMemoryInstruction || instUsesMem;
                bool nextHasCntpct = hasCntpct || instUsesCntpct;

                if (CalculateAvailableTemps(tempGprUseMask) < CalculateRequiredGprTemps(memoryManager.Type, tempGprUseMask, nextHasMem, nextHasCntpct) ||
                    totalInsts++ >= MaxInstructionsPerFunction)
                {
                    isTruncated = true;
                    address -= 4UL;

                    break;
                }

                gprUseMask = tempGprUseMask;

                uint instPStateReadMask = 0;
                uint instPStateWriteMask = 0;

                if (flags.HasFlag(InstFlags.Nzcv) || IsMrsNzcv(encoding))
                {
                    instPStateReadMask = NzcvFlags;
                }
                else if (flags.HasFlag(InstFlags.C))
                {
                    instPStateReadMask = CFlag;
                }

                if (flags.HasFlag(InstFlags.S) || IsMsrNzcv(encoding))
                {
                    instPStateWriteMask = NzcvFlags;
                }

                if (instUsesMem)
                {
                    hasMemoryInstruction = true;
                }

                if (instUsesCntpct)
                {
                    hasCntpct = true;
                }

                fpSimdUseMask |= instFpSimdReadMask | instFpSimdWriteMask;
                pStateUseMask |= instPStateReadMask | instPStateWriteMask;

                if (name.IsSystemOrCall)
                {
                    if (!hasHostCall && (name.IsCall || InstEmitSystem.NeedsCall(encoding)))
                    {
                        hasHostCall = true;
                    }

                    if (!hasSpillCall && InstEmitSystem.NeedsFullSpillCall(name, encoding))
                    {
                        hasSpillCall = true;
                    }
                }'''

DEC_LOOP_OLD = '''            if (!isTruncated && IsBackwardsBranch(name, encoding))
            {
                hasHostCall = true;
                isLoopEnd = true;
            }'''

DEC_LOOP_NEW = '''            if (!isTruncated && IsBackwardsBranch(name, encoding))
            {
                hasHostCall = true;
                hasSpillCall = true;
                isLoopEnd = true;
            }'''

DEC_REQ_OLD = '''        private static int CalculateRequiredGprTemps(MemoryManagerType mmType, uint gprUseMask)
        {
            return BitOperations.PopCount(gprUseMask & RegisterUtils.ReservedRegsMask) + RegisterAllocator.CalculateMaxTempsInclFixed(mmType);
        }'''

DEC_REQ_NEW = '''        private static int CalculateRequiredGprTemps(MemoryManagerType mmType, uint gprUseMask, bool hasMemoryInstruction, bool hasCntpct)
        {
            return BitOperations.PopCount(gprUseMask & RegisterUtils.ReservedRegsMask) +
                   RegisterAllocator.CalculateMaxTempsInclFixed(mmType, hasMemoryInstruction, hasCntpct);
        }'''

RSR_LIMIT_OLD = '''        public const int Encodable9BitsOffsetLimit = 0x100;'''
RSR_LIMIT_NEW = '''        public const int Encodable9BitsOffsetLimit = 0x100;
        public const int EncodableStpI64OffsetLimit = 0x200;
        public const int EncodableStpV128OffsetLimit = 0x400;'''

TM_RET_OLD = '''        public void WriteReturn(CodeWriter writer, Action writeEpilogue)
        {
            if (_branchPointers.Count == 0)
            {
                return;
            }

            int targetIndex = writer.InstructionPointer;'''

TM_RET_NEW = '''        public void WriteReturn(CodeWriter writer, Action writeEpilogue)
        {
            WriteReturnAndGetTarget(writer, writeEpilogue, forceEmit: false);
        }

        public int WriteReturnAndGetTarget(CodeWriter writer, Action writeEpilogue, bool forceEmit = false)
        {
            if (_branchPointers.Count == 0 && !forceEmit)
            {
                return -1;
            }

            int targetIndex = writer.InstructionPointer;'''

TM_RET_END_OLD = '''                else
                {
                    Debug.Assert(type == BranchType.Unconditional);

                    writer.WriteInstructionAt(branchIndex, (encoding & ~0x3ffffffu) | (uint)(delta & 0x3ffffff));
                }
            }
        }'''

TM_RET_END_NEW = '''                else
                {
                    Debug.Assert(type == BranchType.Unconditional);

                    writer.WriteInstructionAt(branchIndex, (encoding & ~0x3ffffffu) | (uint)(delta & 0x3ffffff));
                }
            }

            return targetIndex;
        }'''

# 8. InstEmitSystem.cs & Compiler.cs & InstEmitMemory.cs
IES_USE_OLD = '''using System;
using System.Diagnostics;'''

IES_USE_NEW = '''using System;
using System.Collections.Generic;
using System.Diagnostics;'''

IES_DECL_OLD = '''        private delegate void SoftwareInterruptHandler(ulong address, int imm);
        private delegate ulong Get64();
        private delegate bool GetBool();'''

IES_DECL_NEW = '''        private delegate void SoftwareInterruptHandler(ulong address, int imm);
        private delegate ulong SoftwareInterruptSyncHandler(ulong address, int imm);
        private delegate ulong Get64();
        private delegate bool GetBool();

        public readonly struct ColdSyncStub
        {
            public readonly int BranchIndex;
            public readonly int ResumeIndex;
            public readonly int TempRegister;

            public ColdSyncStub(int branchIndex, int resumeIndex, int tempRegister)
            {
                BranchIndex = branchIndex;
                ResumeIndex = resumeIndex;
                TempRegister = tempRegister;
            }
        }

        public readonly struct ColdCntpctStub
        {
            public readonly int[] BranchIndices;
            public readonly int ResumeIndex;
            public readonly int ResultRegister;

            public ColdCntpctStub(int[] branchIndices, int resumeIndex, int resultRegister)
            {
                BranchIndices = branchIndices;
                ResumeIndex = resumeIndex;
                ResultRegister = resultRegister;
            }
        }'''

IES_REWRITE_OLD = '''        public static void RewriteInstruction(
            CodeWriter writer,
            RegisterAllocator regAlloc,
            TailMerger tailMerger,
            InstName name,
            ulong pc,
            uint encoding,
            int spillBaseOffset)
        {
            if (name == InstName.Brk)
            {
                Assembler asm = new(writer);

                WriteCall(ref asm, regAlloc, GetBrkHandlerPtr(), spillBaseOffset, null, pc, encoding);
                WriteSyncPoint(writer, ref asm, regAlloc, tailMerger, spillBaseOffset);
            }
            else if (name == InstName.Svc)
            {
                uint svcId = (ushort)(encoding >> 5);

                Assembler asm = new(writer);

                WriteCall(ref asm, regAlloc, GetSvcHandlerPtr(), spillBaseOffset, null, pc, svcId);
                WriteSyncPoint(writer, ref asm, regAlloc, tailMerger, spillBaseOffset);
            }
            else if (name == InstName.UdfPermUndef)
            {
                Assembler asm = new(writer);

                WriteCall(ref asm, regAlloc, GetUdfHandlerPtr(), spillBaseOffset, null, pc, encoding);
                WriteSyncPoint(writer, ref asm, regAlloc, tailMerger, spillBaseOffset);
            }
            else if ((encoding & ~0x1f) == 0xd53bd060) // mrs x0, tpidrro_el0
            {
                uint rd = encoding & 0x1f;

                if (rd != RegisterUtils.ZrIndex)
                {
                    Assembler asm = new(writer);

                    asm.LdrRiUn(Register((int)rd), Register(regAlloc.FixedContextRegister), NativeContextOffsets.TpidrroEl0Offset);
                }
            }
            else if ((encoding & ~0x1f) == 0xd53bd040) // mrs x0, tpidr_el0
            {
                uint rd = encoding & 0x1f;

                if (rd != RegisterUtils.ZrIndex)
                {
                    Assembler asm = new(writer);

                    asm.LdrRiUn(Register((int)rd), Register(regAlloc.FixedContextRegister), NativeContextOffsets.TpidrEl0Offset);
                }
            }
            else if ((encoding & ~0x1f) == 0xd53b0020 && IsCtrEl0AccessForbidden()) // mrs x0, ctr_el0
            {
                uint rd = encoding & 0x1f;

                if (rd != RegisterUtils.ZrIndex)
                {
                    Assembler asm = new(writer);

                    // TODO: Use host value? But that register can't be accessed on macOS...
                    asm.Mov(Register((int)rd, OperandType.I32), 0x8444c004);
                }
            }
            else if ((encoding & ~0x1f) == 0xd53be020) // mrs x0, cntpct_el0
            {
                uint rd = encoding & 0x1f;

                if (rd != RegisterUtils.ZrIndex)
                {
                    Assembler asm = new(writer);

                    WriteCall(ref asm, regAlloc, GetCntpctEl0Ptr(), spillBaseOffset, (int)rd);
                }
            }
            else if ((encoding & ~0x1f) == 0xd51bd040) // msr tpidr_el0, x0
            {
                uint rd = encoding & 0x1f;

                if (rd != RegisterUtils.ZrIndex)
                {
                    Assembler asm = new(writer);

                    asm.StrRiUn(Register((int)rd), Register(regAlloc.FixedContextRegister), NativeContextOffsets.TpidrEl0Offset);
                }
            }
            else
            {
                writer.WriteInstruction(encoding);
            }
        }

        public static bool NeedsCall(uint encoding)
        {
            if ((encoding & ~(0xffffu << 5)) == 0xd4000001u) // svc #0
            {
                return true;
            }
            else if ((encoding & ~0x1f) == 0xd53b0020 && IsCtrEl0AccessForbidden()) // mrs x0, ctr_el0
            {
                return true;
            }
            else if ((encoding & ~0x1f) == 0xd53be020) // mrs x0, cntpct_el0
            {
                return true;
            }

            return false;
        }'''

IES_REWRITE_NEW = '''        public static void RewriteInstruction(
            CodeWriter writer,
            RegisterAllocator regAlloc,
            TailMerger tailMerger,
            InstName name,
            ulong pc,
            uint encoding,
            int spillBaseOffset,
            List<ColdSyncStub> coldSyncStubs = null,
            List<ColdCntpctStub> coldCntpctStubs = null)
        {
            if (name == InstName.Brk)
            {
                Assembler asm = new(writer);

                WriteCall(ref asm, regAlloc, GetBrkHandlerPtr(), spillBaseOffset, null, pc, encoding);
                WriteSyncPoint(writer, ref asm, regAlloc, tailMerger, spillBaseOffset, coldSyncStubs);
            }
            else if (name == InstName.Svc)
            {
                uint svcId = (ushort)(encoding >> 5);

                Assembler asm = new(writer);

                WriteSpillSkipContext(ref asm, regAlloc, spillBaseOffset);
                asm.Mov(Register(0), pc);
                asm.Mov(Register(1), svcId);
                asm.Mov(Register(2), (ulong)GetSvcAndSyncHandlerPtr());
                asm.Blr(Register(2));
                tailMerger.AddConditionalZeroReturn(writer, asm, Register(0, OperandType.I32));
                WriteFillSkipContext(ref asm, regAlloc, spillBaseOffset);
            }
            else if (name == InstName.UdfPermUndef)
            {
                Assembler asm = new(writer);

                WriteCall(ref asm, regAlloc, GetUdfHandlerPtr(), spillBaseOffset, null, pc, encoding);
                WriteSyncPoint(writer, ref asm, regAlloc, tailMerger, spillBaseOffset, coldSyncStubs);
            }
            else if ((encoding & ~0x1f) == 0xd53bd060) // mrs x0, tpidrro_el0
            {
                uint rd = encoding & 0x1f;

                if (rd != RegisterUtils.ZrIndex)
                {
                    Assembler asm = new(writer);

                    asm.LdrRiUn(Register((int)rd), Register(regAlloc.FixedContextRegister), NativeContextOffsets.TpidrroEl0Offset);
                }
            }
            else if ((encoding & ~0x1f) == 0xd53bd040) // mrs x0, tpidr_el0
            {
                uint rd = encoding & 0x1f;

                if (rd != RegisterUtils.ZrIndex)
                {
                    Assembler asm = new(writer);

                    asm.LdrRiUn(Register((int)rd), Register(regAlloc.FixedContextRegister), NativeContextOffsets.TpidrEl0Offset);
                }
            }
            else if ((encoding & ~0x1f) == 0xd53b0020 && IsCtrEl0AccessForbidden()) // mrs x0, ctr_el0
            {
                uint rd = encoding & 0x1f;

                if (rd != RegisterUtils.ZrIndex)
                {
                    Assembler asm = new(writer);

                    asm.Mov(Register((int)rd, OperandType.I32), 0x8444c004);
                }
            }
            else if ((encoding & ~0x1f) == 0xd53be000) // mrs x0, cntfrq_el0
            {
                uint rd = encoding & 0x1f;

                if (rd != RegisterUtils.ZrIndex)
                {
                    Assembler asm = new(writer);

                    asm.Mov(Register((int)rd), 19200000UL);
                }
            }
            else if ((encoding & ~0x1f) == 0xd53be020) // mrs x0, cntpct_el0
            {
                uint rd = encoding & 0x1f;

                if (rd != RegisterUtils.ZrIndex)
                {
                    Assembler asm = new(writer);

                    if (coldCntpctStubs != null &&
                        RuntimeInformation.ProcessArchitecture == Architecture.Arm64 &&
                        (OperatingSystem.IsIOS() || OperatingSystem.IsMacOS()))
                    {
                        EmitInlineCntpctEl0(writer, ref asm, regAlloc, (int)rd, coldCntpctStubs);
                    }
                    else
                    {
                        WriteCall(ref asm, regAlloc, GetCntpctEl0Ptr(), spillBaseOffset, (int)rd);
                    }
                }
            }
            else if ((encoding & ~0x1f) == 0xd51bd040) // msr tpidr_el0, x0
            {
                uint rd = encoding & 0x1f;
                Operand src = rd == RegisterUtils.ZrIndex ? new Operand(31, RegisterType.Integer, OperandType.I64) : Register((int)rd);

                Assembler asm = new(writer);
                asm.StrRiUn(src, Register(regAlloc.FixedContextRegister), NativeContextOffsets.TpidrEl0Offset);
            }
            else
            {
                writer.WriteInstruction(encoding);
            }
        }

        private static void EmitInlineCntpctEl0(
            CodeWriter writer,
            ref Assembler asm,
            RegisterAllocator regAlloc,
            int rd,
            List<ColdCntpctStub> coldCntpctStubs)
        {
            int t1 = regAlloc.AllocateTempGprRegister();
            int t2 = regAlloc.AllocateTempGprRegister();

            Operand ctxReg = Register(regAlloc.FixedContextRegister);
            Operand rdReg = Register(rd);
            Operand t1_32 = Register(t1, OperandType.I32);
            Operand t2_64 = Register(t2);
            Operand t2_32 = Register(t2, OperandType.I32);

            asm.LdrRiUn(t2_64, ctxReg, NativeContextOffsets.TickStatePtrOffset);
            int brNoPtr = writer.InstructionPointer;
            asm.Cbz(t2_64, 0);

            asm.LdrRiUn(t1_32, t2_64, 0);
            asm.And(t2_32, t1_32, Const(0x80000001u, OperandType.I32));
            int brPausedOrWrite = writer.InstructionPointer;
            asm.Cbnz(t2_32, 0);

            asm.Dmb(9); // ISHLD

            asm.LdrRiUn(t2_64, ctxReg, NativeContextOffsets.TickStatePtrOffset);
            asm.LdrRiUn(t2_64, t2_64, 8); // BaseCntvct
            asm.Mrs(rdReg, 1, 3, 14, 0, 2); // CNTVCT_EL0
            asm.Sub(rdReg, rdReg, t2_64);
            asm.Lsr(t2_64, rdReg, Const(63));
            int brNegDelta = writer.InstructionPointer;
            asm.Cbnz(t2_64, 0);

            asm.LdrRiUn(t2_64, ctxReg, NativeContextOffsets.TickStatePtrOffset);
            asm.LdrRiUn(t2_64, t2_64, 24); // Mult64
            asm.Umulh(rdReg, rdReg, t2_64);

            asm.LdrRiUn(t2_64, ctxReg, NativeContextOffsets.TickStatePtrOffset);
            asm.LdrRiUn(t2_64, t2_64, 16); // BaseGuestTicks
            asm.Add(rdReg, rdReg, t2_64);

            asm.Dmb(9); // ISHLD

            asm.LdrRiUn(t2_64, ctxReg, NativeContextOffsets.TickStatePtrOffset);
            asm.LdrRiUn(t2_32, t2_64, 0);
            asm.Eor(t2_32, t2_32, t1_32);
            int brSeqMismatch = writer.InstructionPointer;
            asm.Cbnz(t2_32, 0);

            int resumeIndex = writer.InstructionPointer;
            coldCntpctStubs.Add(new ColdCntpctStub([brNoPtr, brPausedOrWrite, brNegDelta, brSeqMismatch], resumeIndex, rd));

            regAlloc.FreeTempGprRegister(t2);
            regAlloc.FreeTempGprRegister(t1);
        }

        public static bool IsCntpctEl0Call(uint encoding)
        {
            return (encoding & ~0x1f) == 0xd53be020;
        }

        public static bool NeedsFullSpillCall(InstName name, uint encoding)
        {
            return name is InstName.Brk or InstName.UdfPermUndef || IsCntpctEl0Call(encoding);
        }

        public static bool NeedsCall(uint encoding)
        {
            if ((encoding & ~(0xffffu << 5)) == 0xd4000001u) // svc #0
            {
                return true;
            }
            else if ((encoding & ~0x1f) == 0xd53be020) // mrs x0, cntpct_el0
            {
                return true;
            }

            return false;
        }'''

IES_HANDLER_OLD = '''        private static nint GetSvcHandlerPtr()
        {
            return Marshal.GetFunctionPointerForDelegate<SoftwareInterruptHandler>(NativeInterface.SupervisorCall);
        }'''

IES_HANDLER_NEW = '''        private static nint GetSvcHandlerPtr()
        {
            return Marshal.GetFunctionPointerForDelegate<SoftwareInterruptHandler>(NativeInterface.SupervisorCall);
        }

        private static nint GetSvcAndSyncHandlerPtr()
        {
            return Marshal.GetFunctionPointerForDelegate<SoftwareInterruptSyncHandler>(NativeInterface.SupervisorCallAndSync);
        }'''

IES_SYNC_OLD = '''        public static void WriteSyncPoint(CodeWriter writer, RegisterAllocator regAlloc, TailMerger tailMerger, int spillBaseOffset)
        {
            Assembler asm = new(writer);

            WriteSyncPoint(writer, ref asm, regAlloc, tailMerger, spillBaseOffset);
        }

        private static void WriteSyncPoint(CodeWriter writer, ref Assembler asm, RegisterAllocator regAlloc, TailMerger tailMerger, int spillBaseOffset)
        {
            int tempRegister = regAlloc.AllocateTempGprRegister();

            Operand rt = Register(tempRegister, OperandType.I32);

            asm.LdrRiUn(rt, Register(regAlloc.FixedContextRegister), NativeContextOffsets.CounterOffset);

            int branchIndex = writer.InstructionPointer;
            asm.Cbnz(rt, 0);

            WriteSpill(ref asm, regAlloc, 1u << tempRegister, spillBaseOffset, tempRegister);

            Operand rn = Register(tempRegister == 0 ? 1 : 0);

            asm.Mov(rn, (ulong)CheckSynchronizationPtr());
            asm.Blr(rn);

            tailMerger.AddConditionalZeroReturn(writer, asm, Register(0, OperandType.I32));

            WriteFill(ref asm, regAlloc, 1u << tempRegister, spillBaseOffset, tempRegister);

            asm.LdrRiUn(rt, Register(regAlloc.FixedContextRegister), NativeContextOffsets.CounterOffset);

            uint branchInst = writer.ReadInstructionAt(branchIndex);
            writer.WriteInstructionAt(branchIndex, branchInst | (((uint)(writer.InstructionPointer - branchIndex) & 0x7ffff) << 5));

            asm.Sub(rt, rt, new Operand(OperandKind.Constant, OperandType.I32, 1));
            asm.StrRiUn(rt, Register(regAlloc.FixedContextRegister), NativeContextOffsets.CounterOffset);

            regAlloc.FreeTempGprRegister(tempRegister);
        }'''

IES_SYNC_NEW = '''        public static void WriteSyncPoint(
            CodeWriter writer,
            RegisterAllocator regAlloc,
            TailMerger tailMerger,
            int spillBaseOffset,
            List<ColdSyncStub> coldSyncStubs = null)
        {
            Assembler asm = new(writer);

            WriteSyncPoint(writer, ref asm, regAlloc, tailMerger, spillBaseOffset, coldSyncStubs);
        }

        private static void WriteSyncPoint(
            CodeWriter writer,
            ref Assembler asm,
            RegisterAllocator regAlloc,
            TailMerger tailMerger,
            int spillBaseOffset,
            List<ColdSyncStub> coldSyncStubs = null)
        {
            int tempRegister = regAlloc.AllocateTempGprRegister();

            Operand rt = Register(tempRegister, OperandType.I32);

            asm.LdrRiUn(rt, Register(regAlloc.FixedContextRegister), NativeContextOffsets.SyncFlagsOffset);

            int branchIndex = writer.InstructionPointer;

            if (coldSyncStubs != null)
            {
                asm.Cbnz(rt, 0);
                coldSyncStubs.Add(new ColdSyncStub(branchIndex, writer.InstructionPointer, tempRegister));
                regAlloc.FreeTempGprRegister(tempRegister);
                return;
            }

            asm.Cbz(rt, 0);

            WriteSpill(ref asm, regAlloc, 1u << tempRegister, spillBaseOffset, tempRegister);

            Operand rn = Register(tempRegister == 0 ? 1 : 0);

            asm.Mov(rn, (ulong)CheckSynchronizationPtr());
            asm.Blr(rn);

            tailMerger.AddConditionalZeroReturn(writer, asm, Register(0, OperandType.I32));

            WriteFill(ref asm, regAlloc, 1u << tempRegister, spillBaseOffset, tempRegister);

            uint branchInst = writer.ReadInstructionAt(branchIndex);
            writer.WriteInstructionAt(branchIndex, branchInst | (((uint)(writer.InstructionPointer - branchIndex) & 0x7ffff) << 5));

            regAlloc.FreeTempGprRegister(tempRegister);
        }

        public static void EmitColdStubs(
            CodeWriter writer,
            RegisterAllocator regAlloc,
            int spillBaseOffset,
            int returnTargetIndex,
            List<ColdSyncStub> coldSyncStubs,
            List<ColdCntpctStub> coldCntpctStubs)
        {
            Assembler asm = new(writer);

            foreach (ColdSyncStub stub in coldSyncStubs)
            {
                int stubStart = writer.InstructionPointer;
                int brDelta = stubStart - stub.BranchIndex;
                uint branchInst = writer.ReadInstructionAt(stub.BranchIndex);
                writer.WriteInstructionAt(stub.BranchIndex, branchInst | (((uint)brDelta & 0x7ffffu) << 5));

                WriteSpill(ref asm, regAlloc, 0u, spillBaseOffset, 0);

                asm.Mov(Register(0), (ulong)CheckSynchronizationPtr());
                asm.Blr(Register(0));

                int cbzOffset = (returnTargetIndex - writer.InstructionPointer) * 4;
                asm.Cbz(Register(0, OperandType.I32), cbzOffset);

                WriteFill(ref asm, regAlloc, 0u, spillBaseOffset, 0);
                asm.B((stub.ResumeIndex - writer.InstructionPointer) * 4);
            }

            foreach (ColdCntpctStub stub in coldCntpctStubs)
            {
                int stubStart = writer.InstructionPointer;
                foreach (int brIdx in stub.BranchIndices)
                {
                    int brDelta = stubStart - brIdx;
                    uint branchInst = writer.ReadInstructionAt(brIdx);
                    writer.WriteInstructionAt(brIdx, branchInst | (((uint)brDelta & 0x7ffffu) << 5));
                }

                WriteCall(ref asm, regAlloc, GetCntpctEl0Ptr(), spillBaseOffset, stub.ResultRegister);
                asm.B((stub.ResumeIndex - writer.InstructionPointer) * 4);
            }
        }'''

IES_CALL_OLD = '''            if (guestAddress.Kind == OperandKind.Constant && funcTable != null)
            {
                ulong funcPtrLoc = (ulong)Unsafe.AsPointer(ref funcTable.GetValue(guestAddress.Value));

                asm.Mov(rn, funcPtrLoc & ~0xfffUL);
                asm.LdrRiUn(rn, rn, (int)(funcPtrLoc & 0xfffUL));
            }
            else if (inlineLookup)
            {
                // Inline table lookup. Only enabled when the sparse function table is enabled with 2 levels.

                Operand indexReg = Register(NextFreeRegister(tempRegister + 1, tempGuestAddress));

                if (tempGuestAddress != -1)
                {
                    guestAddress = Register(tempGuestAddress);
                }

                ulong tableBase = (ulong)funcTable.Base;

                // Index into the table.
                asm.Mov(rn, tableBase);

                for (int i = 0; i < funcTable.Levels.Length; i++)
                {
                    AddressTableLevel level = funcTable.Levels[i];
                    asm.Ubfx(indexReg, guestAddress, level.Index, level.Length);
                    asm.Lsl(indexReg, indexReg, Const(3));

                    // Index into the page.
                    asm.Add(rn, rn, indexReg);

                    // Load the page address.
                    asm.LdrRiUn(rn, rn, 0);
                }

                if (tempGuestAddress != -1)
                {
                    regAlloc.FreeTempGprRegister(tempGuestAddress);
                }
            }
            else
            {
                asm.Mov(rn, (ulong)funcPtr);
            }

            if (isTail)
            {
                writeEpilogue();
                asm.Br(rn);
            }'''

IES_CALL_NEW = '''            if (isTail && (!inlineLookup || guestAddress.Value != 16))
            {
                // Keep target function address in X16 (IP0) when sharing the single tail-call epilogue.
                rn = Register(16);
            }

            if (guestAddress.Kind == OperandKind.Constant && funcTable != null)
            {
                ulong funcPtrLoc = (ulong)Unsafe.AsPointer(ref funcTable.GetValue(guestAddress.Value));

                if ((funcPtrLoc & 0x8000UL) == 0)
                {
                    asm.Mov(rn, funcPtrLoc & ~0x7fffUL);
                    asm.LdrRiUn(rn, rn, (int)(funcPtrLoc & 0x7fffUL));
                }
                else
                {
                    asm.Mov(rn, funcPtrLoc & ~0xfffUL);
                    asm.LdrRiUn(rn, rn, (int)(funcPtrLoc & 0xfffUL));
                }
            }
            else if (inlineLookup)
            {
                // Inline table lookup. Only enabled when the sparse function table is enabled with 2 levels.

                Operand indexReg = Register(NextFreeRegister(tempRegister + 1, tempGuestAddress));

                if (tempGuestAddress != -1)
                {
                    guestAddress = Register(tempGuestAddress);
                }

                ulong tableBase = (ulong)funcTable.Base;

                // Index into the table.
                asm.Mov(rn, tableBase);

                for (int i = 0; i < funcTable.Levels.Length; i++)
                {
                    AddressTableLevel level = funcTable.Levels[i];
                    asm.Ubfx(indexReg, guestAddress, level.Index, level.Length);
                    asm.LdrRr(rn, rn, indexReg, ArmExtensionType.Uxtx, true);
                }

                if (tempGuestAddress != -1)
                {
                    regAlloc.FreeTempGprRegister(tempGuestAddress);
                }
            }
            else
            {
                asm.Mov(rn, (ulong)funcPtr);
            }

            if (isTail)
            {
                if (rn.Value != 16)
                {
                    asm.Mov(Register(16), rn);
                }

                writeEpilogue();
            }'''

IES_SPILL_OLD = '''            uint gprMask = regAlloc.AllGprMask & ~(AbiConstants.GprCalleeSavedRegsMask | exceptMask);

            if (regAlloc.AllPStateMask != 0 && !spill)
            {
                // We must reload the status register before reloading the GPRs,
                // since we might otherwise trash one of them by using it as temp register.

                Operand rt = Register(tempRegister, OperandType.I32);

                asm.LdrRiUn(rt, Register(RegisterUtils.SpIndex), spillOffset + BitOperations.PopCount(gprMask) * 8);
                asm.MsrNzcv(rt);
            }

            while (gprMask != 0)
            {
                int reg = BitOperations.TrailingZeroCount(gprMask);

                if (reg < 31 && (gprMask & (2u << reg)) != 0 && spillOffset < RegisterSaveRestore.Encodable9BitsOffsetLimit)'''

IES_SPILL_NEW = '''            uint gprMask = regAlloc.AllGprMask & ~(AbiConstants.GprCalleeSavedRegsMask | exceptMask);

            if (regAlloc.AllPStateMask != 0 && !spill)
            {
                // We must reload the status register before reloading the GPRs,
                // since we might otherwise trash one of them by using it as temp register.

                Operand rt = Register(tempRegister, OperandType.I32);

                asm.LdrRiUn(rt, Register(RegisterUtils.SpIndex), spillOffset + BitOperations.PopCount(gprMask) * 8);
                asm.MsrNzcv(rt);
            }

            while (gprMask != 0)
            {
                int reg = BitOperations.TrailingZeroCount(gprMask);

                if (reg < 31 && (gprMask & (2u << reg)) != 0 && spillOffset < RegisterSaveRestore.EncodableStpI64OffsetLimit)'''

IES_SIMD_OLD = '''            while (fpSimdMask != 0)
            {
                int reg = BitOperations.TrailingZeroCount(fpSimdMask);

                if (reg < 31 && (fpSimdMask & (2u << reg)) != 0 && spillOffset < RegisterSaveRestore.Encodable9BitsOffsetLimit)'''

IES_SIMD_NEW = '''            while (fpSimdMask != 0)
            {
                int reg = BitOperations.TrailingZeroCount(fpSimdMask);

                if (reg < 31 && (fpSimdMask & (2u << reg)) != 0 && spillOffset < RegisterSaveRestore.EncodableStpV128OffsetLimit)'''

IES_SKIP_OLD = '''        private static void WriteSpillOrFillSkipContext(ref Assembler asm, RegisterAllocator regAlloc, int spillOffset, bool spill)
        {
            uint gprMask = regAlloc.AllGprMask & ((1u << regAlloc.FixedContextRegister) | (1u << regAlloc.FixedPageTableRegister));'''

IES_SKIP_NEW = '''        private static void WriteSpillOrFillSkipContext(ref Assembler asm, RegisterAllocator regAlloc, int spillOffset, bool spill)
        {
            uint fixedMask = (1u << regAlloc.FixedContextRegister) |
                             (regAlloc.FixedPageTableRegister >= 0 ? (1u << regAlloc.FixedPageTableRegister) : 0u);
            uint gprMask = regAlloc.AllGprMask & fixedMask;'''

# 9. InstEmitMemory.cs — Elide PRFM on HostTracked, 1-temp translation when dst != src, cache helper
IEM_PREFETCH_OLD = '''            if (name.IsPrefetchMemory && mmType == MemoryManagerType.HostTrackedUnsafe)
            {
                // Prefetch to invalid addresses do not cause faults, so for memory manager
                // types where we need to access the page table before doing the prefetch,
                // we should make sure we won't try to access an out of bounds page table region.
                // To do this, we force the masked memory manager variant to be used.

                mmType = MemoryManagerType.HostTracked;
            }'''

IEM_PREFETCH_NEW = '''            if (name.IsPrefetchMemory && mmType.IsHostTracked)
            {
                // Architectural hint only; eliding eliminates a page-table lookup and possible guard trap on iOS.
                return;
            }'''

IEM_XLAT_OLD = '''            if (mmType.IsHostTracked)
            {
                int tempRegister = regAlloc.AllocateTempGprRegister();

                Operand pte = new(tempRegister, RegisterType.Integer, OperandType.I64);

                asm.Lsr(pte, guestAddress, new Operand(OperandKind.Constant, OperandType.I32, 12));

                if (mmType == MemoryManagerType.HostTracked)
                {
                    asm.And(pte, pte, new Operand(OperandKind.Constant, OperandType.I64, ulong.MaxValue >> (64 - (asBits - 12))));
                }

                asm.LdrRr(pte, basePointer, pte, ArmExtensionType.Uxtx, true);
                asm.Add(destination, pte, guestAddress);

                regAlloc.FreeTempGprRegister(tempRegister);
            }'''

IEM_XLAT_NEW = '''            if (mmType.IsHostTracked)
            {
                int tempRegister = destination.Value != guestAddress.Value ? -1 : regAlloc.AllocateTempGprRegister();
                Operand pte = tempRegister >= 0 ? new(tempRegister, RegisterType.Integer, OperandType.I64) : destination;

                asm.Lsr(pte, guestAddress, new Operand(OperandKind.Constant, OperandType.I32, 12));

                if (mmType == MemoryManagerType.HostTracked)
                {
                    asm.And(pte, pte, new Operand(OperandKind.Constant, OperandType.I64, ulong.MaxValue >> (64 - (asBits - 12))));
                }

                asm.LdrRr(pte, basePointer, pte, ArmExtensionType.Uxtx, true);
                asm.Add(destination, pte, guestAddress);

                if (tempRegister >= 0)
                {
                    regAlloc.FreeTempGprRegister(tempRegister);
                }
            }'''

IEM_CACHE_HELPER_OLD = '''        public static void RewriteInstruction(
            int asBits,
            MemoryManagerType mmType,
            CodeWriter writer,
            RegisterAllocator regAlloc,
            InstName name,
            InstFlags flags,
            AddressForm addressForm,
            ulong pc,
            uint encoding)'''

IEM_CACHE_HELPER_NEW = '''        public static bool ShouldElideSysOrPrefetch(MemoryManagerType mmType, InstName name, uint encoding)
        {
            if (mmType.IsHostTracked && name.IsPrefetchMemory)
            {
                return true;
            }

            return name == InstName.Sys && (InstEmitSystem.IsCacheInstForbidden(encoding) || RegisterUtils.ExtractRt(encoding) == RegisterUtils.ZrIndex);
        }

        public static void RewriteInstructionWithAddressCache(
            int asBits,
            MemoryManagerType mmType,
            CodeWriter writer,
            RegisterAllocator regAlloc,
            InstName name,
            InstFlags flags,
            AddressForm addressForm,
            ulong pc,
            uint encoding,
            uint origEncoding,
            uint gprWriteMask,
            ref int cachedHostReg,
            ref int cachedBaseReg,
            ref int cachedImm,
            ref int cachedOrigBaseReg)
        {
            static void Invalidate(RegisterAllocator regAlloc, ref int hostReg)
            {
                if (hostReg >= 0)
                {
                    regAlloc.FreeTempGprRegister(hostReg);
                    hostReg = -1;
                }
            }

            if (mmType == MemoryManagerType.HostTrackedUnsafe && !name.IsPrefetchMemory)
            {
                int imm = 0;
                uint immMask = 0;
                bool cacheable = true;

                switch (addressForm)
                {
                    case AddressForm.BaseRegister:
                        if ((encoding & XMask) == XValue)
                        {
                            encoding |= 1u << 15;
                        }
                        break;
                    case AddressForm.SignedScaled:
                        imm = ExtractSImm7Scaled(flags, encoding);
                        immMask = 0x7fu << 15;
                        break;
                    case AddressForm.UnsignedScaled:
                        imm = ExtractUImm12Scaled(flags, encoding);
                        immMask = 0xfffu << 10;
                        break;
                    case AddressForm.BasePlusOffset:
                        imm = ExtractSImm9(encoding);
                        immMask = 0x1ffu << 12;
                        break;
                    default:
                        cacheable = false;
                        break;
                }

                if (cacheable)
                {
                    int remappedRn = RegisterUtils.ExtractRn(encoding);
                    int origRn = RegisterUtils.ExtractRn(origEncoding);

                    if (cachedHostReg >= 0 && cachedBaseReg == remappedRn && cachedImm == imm)
                    {
                        encoding = RegisterUtils.ReplaceRn(encoding, cachedHostReg);
                        encoding &= ~immMask;
                        writer.WriteInstruction(encoding);

                        if ((gprWriteMask & (1u << origRn)) != 0)
                        {
                            Invalidate(regAlloc, ref cachedHostReg);
                        }
                        return;
                    }

                    Invalidate(regAlloc, ref cachedHostReg);

                    int hostReg = regAlloc.AllocateTempGprRegister();
                    Operand rn = new(hostReg, RegisterType.Integer, OperandType.I64);
                    Operand guestAddress = new(remappedRn, RegisterType.Integer, OperandType.I64);
                    Assembler asm = new(writer);

                    WriteAddressTranslation(asBits, mmType, regAlloc, ref asm, rn, guestAddress, imm);

                    encoding = RegisterUtils.ReplaceRn(encoding, hostReg);
                    encoding &= ~immMask;
                    writer.WriteInstruction(encoding);

                    if ((gprWriteMask & (1u << origRn)) == 0)
                    {
                        cachedHostReg = hostReg;
                        cachedBaseReg = remappedRn;
                        cachedImm = imm;
                        cachedOrigBaseReg = origRn;
                    }
                    else
                    {
                        regAlloc.FreeTempGprRegister(hostReg);
                    }
                    return;
                }
            }

            Invalidate(regAlloc, ref cachedHostReg);
            RewriteInstruction(asBits, mmType, writer, regAlloc, name, flags, addressForm, pc, encoding);
        }

        public static void RewriteInstruction(
            int asBits,
            MemoryManagerType mmType,
            CodeWriter writer,
            RegisterAllocator regAlloc,
            InstName name,
            InstFlags flags,
            AddressForm addressForm,
            ulong pc,
            uint encoding)'''

# 10. Compiler.cs — Wire HasSpillCall, skip-context stack sizing, TailMerger before pendingBranches,
# shared tail-call epilogue, cold sync/cntpct stubs, and intra-block address cache.
COMP_FIELDS_OLD = '''            public readonly TailMerger TailMerger;
            public readonly AddressTable<ulong> FuncTable;
            public readonly nint DispatchStubPointer;

            private readonly MultiBlock _multiBlock;
            private readonly RegisterSaveRestore _registerSaveRestore;
            private readonly nint _pageTablePointer;

            public Context(
                CodeWriter writer,
                RegisterAllocator registerAllocator,
                TailMerger tailMerger,
                RegisterSaveRestore registerSaveRestore,
                MultiBlock multiBlock,
                AddressTable<ulong> funcTable,
                nint dispatchStubPointer,
                nint pageTablePointer)
            {
                Writer = writer;
                RegisterAllocator = registerAllocator;
                TailMerger = tailMerger;
                _registerSaveRestore = registerSaveRestore;
                _multiBlock = multiBlock;
                FuncTable = funcTable;
                DispatchStubPointer = dispatchStubPointer;
                _pageTablePointer = pageTablePointer;
            }'''

COMP_FIELDS_NEW = '''            public readonly TailMerger TailMerger;
            public readonly AddressTable<ulong> FuncTable;
            public readonly nint DispatchStubPointer;
            public readonly List<int> TailCallJumpPointers;

            private readonly MultiBlock _multiBlock;
            private readonly RegisterSaveRestore _registerSaveRestore;
            private readonly nint _pageTablePointer;

            public Context(
                CodeWriter writer,
                RegisterAllocator registerAllocator,
                TailMerger tailMerger,
                RegisterSaveRestore registerSaveRestore,
                MultiBlock multiBlock,
                AddressTable<ulong> funcTable,
                nint dispatchStubPointer,
                nint pageTablePointer)
            {
                Writer = writer;
                RegisterAllocator = registerAllocator;
                TailMerger = tailMerger;
                _registerSaveRestore = registerSaveRestore;
                _multiBlock = multiBlock;
                FuncTable = funcTable;
                DispatchStubPointer = dispatchStubPointer;
                _pageTablePointer = pageTablePointer;
                TailCallJumpPointers = [];
            }

            public readonly void WriteSharedTailCallBranch()
            {
                TailCallJumpPointers.Add(Writer.InstructionPointer);
                Assembler asm = new(Writer);
                asm.B(0);
            }

            public readonly void EmitSharedTailCallEpilogue()
            {
                if (TailCallJumpPointers.Count == 0)
                {
                    return;
                }

                int targetIndex = Writer.InstructionPointer;
                Assembler asm = new(Writer);
                _registerSaveRestore.WriteEpilogue(ref asm);
                asm.Br(Register(16));

                foreach (int jumpIndex in TailCallJumpPointers)
                {
                    Writer.WriteInstructionAt(jumpIndex, 0x14000000u | ((uint)(targetIndex - jumpIndex) & 0x3ffffffu));
                }
            }'''

COMP_COMPILE_OLD = '''            RegisterAllocator regAlloc = new(memoryManager.Type, gprUseMask, fpSimdUseMask, pStateUseMask, multiBlock.HasHostCall);
            RegisterSaveRestore rsr = new(
                regAlloc.AllGprMask & AbiConstants.GprCalleeSavedRegsMask,
                regAlloc.AllFpSimdMask & AbiConstants.FpSimdCalleeSavedRegsMask,
                OperandType.FP64,
                multiBlock.HasHostCall,
                multiBlock.HasHostCall ? CalculateStackSizeForCallSpill(regAlloc.AllGprMask, regAlloc.AllFpSimdMask, regAlloc.AllPStateMask) : 0);

            TailMerger tailMerger = new();

            Context context = new(writer, regAlloc, tailMerger, rsr, multiBlock, funcTable, dispatchStubPtr, memoryManager.PageTablePointer);

            context.WritePrologue();

            ulong pc = address;

            for (int blockIndex = 0; blockIndex < multiBlock.Blocks.Count; blockIndex++)
            {
                Block block = multiBlock.Blocks[blockIndex];

                Debug.Assert(block.Address == pc);

                targets.Add(pc, writer.InstructionPointer);

                int instCount = block.EndsWithBranch ? block.Instructions.Count - 1 : block.Instructions.Count;

                for (int index = 0; index < instCount; index++)
                {
                    InstInfo instInfo = block.Instructions[index];

                    uint encoding = RegisterUtils.RemapRegisters(regAlloc, instInfo.Flags, instInfo.Encoding);

                    if (instInfo.AddressForm != AddressForm.None)
                    {
                        InstEmitMemory.RewriteInstruction(
                            memoryManager.AddressSpaceBits,
                            memoryManager.Type,
                            writer,
                            regAlloc,
                            instInfo.Name,
                            instInfo.Flags,
                            instInfo.AddressForm,
                            pc,
                            encoding);
                    }
                    else if (instInfo.Name == InstName.Sys)
                    {
                        InstEmitMemory.RewriteSysInstruction(memoryManager.AddressSpaceBits, memoryManager.Type, writer, regAlloc, encoding);
                    }
                    else if (instInfo.Name.IsSystem)
                    {
                        bool needsContextStoreLoad = InstEmitSystem.NeedsContextStoreLoad(instInfo.Name);

                        if (needsContextStoreLoad)
                        {
                            context.StoreToContextBeforeCall(blockIndex);
                        }

                        InstEmitSystem.RewriteInstruction(writer, regAlloc, tailMerger, instInfo.Name, pc, encoding, rsr.GetReservedStackOffset());

                        if (needsContextStoreLoad)
                        {
                            context.LoadFromContextAfterCall(blockIndex);
                        }
                    }
                    else
                    {
                        writer.WriteInstruction(encoding);
                    }

                    pc += 4UL;
                }

                if (block.IsLoopEnd)
                {
                    // If this is a loop, the code might run for a long time uninterrupted.
                    // We insert a "sync point" here to ensure the loop can be interrupted if needed.

                    InstEmitSystem.WriteSyncPoint(writer, context.RegisterAllocator, tailMerger, context.GetReservedStackOffset());
                }'''

COMP_COMPILE_NEW = '''            int minTempCount = multiBlock.HasMemoryInstruction
                ? RegisterAllocator.CalculateMaxTemps(memoryManager.Type)
                : (HasCntpctInstruction(multiBlock) ? 2 : 1);
            RegisterAllocator regAlloc = new(
                memoryManager.Type,
                gprUseMask,
                fpSimdUseMask,
                pStateUseMask,
                multiBlock.HasHostCall,
                multiBlock.HasMemoryInstruction,
                minTempCount);
            int spillStackSize = multiBlock.HasSpillCall
                ? CalculateStackSizeForCallSpill(regAlloc.AllGprMask, regAlloc.AllFpSimdMask, regAlloc.AllPStateMask)
                : (multiBlock.HasHostCall ? CalculateStackSizeForSkipContext(regAlloc) : 0);
            RegisterSaveRestore rsr = new(
                regAlloc.AllGprMask & AbiConstants.GprCalleeSavedRegsMask,
                regAlloc.AllFpSimdMask & AbiConstants.FpSimdCalleeSavedRegsMask,
                OperandType.FP64,
                multiBlock.HasHostCall,
                spillStackSize);

            TailMerger tailMerger = new();
            List<InstEmitSystem.ColdSyncStub> coldSyncStubs = [];
            List<InstEmitSystem.ColdCntpctStub> coldCntpctStubs = [];

            Context context = new(writer, regAlloc, tailMerger, rsr, multiBlock, funcTable, dispatchStubPtr, memoryManager.PageTablePointer);

            context.WritePrologue();

            ulong pc = address;

            for (int blockIndex = 0; blockIndex < multiBlock.Blocks.Count; blockIndex++)
            {
                Block block = multiBlock.Blocks[blockIndex];

                Debug.Assert(block.Address == pc);

                targets.Add(pc, writer.InstructionPointer);

                int instCount = block.EndsWithBranch ? block.Instructions.Count - 1 : block.Instructions.Count;
                int cachedHostReg = -1;
                int cachedBaseReg = -1;
                int cachedImm = 0;
                int cachedOrigBaseReg = -1;

                void InvalidateAddrCache()
                {
                    if (cachedHostReg >= 0)
                    {
                        regAlloc.FreeTempGprRegister(cachedHostReg);
                        cachedHostReg = -1;
                    }
                }

                for (int index = 0; index < instCount; index++)
                {
                    InstInfo instInfo = block.Instructions[index];

                    uint encoding = RegisterUtils.RemapRegisters(regAlloc, instInfo.Flags, instInfo.Encoding);

                    if (instInfo.AddressForm != AddressForm.None)
                    {
                        InstEmitMemory.RewriteInstructionWithAddressCache(
                            memoryManager.AddressSpaceBits,
                            memoryManager.Type,
                            writer,
                            regAlloc,
                            instInfo.Name,
                            instInfo.Flags,
                            instInfo.AddressForm,
                            pc,
                            encoding,
                            instInfo.Encoding,
                            instInfo.RegisterUse.Write.GprMask,
                            ref cachedHostReg,
                            ref cachedBaseReg,
                            ref cachedImm,
                            ref cachedOrigBaseReg);
                    }
                    else if (instInfo.Name == InstName.Sys)
                    {
                        InvalidateAddrCache();
                        InstEmitMemory.RewriteSysInstruction(memoryManager.AddressSpaceBits, memoryManager.Type, writer, regAlloc, encoding);
                    }
                    else if (instInfo.Name.IsSystem)
                    {
                        InvalidateAddrCache();

                        bool needsContextStoreLoad = InstEmitSystem.NeedsContextStoreLoad(instInfo.Name);

                        if (needsContextStoreLoad)
                        {
                            context.StoreToContextBeforeCall(blockIndex);
                        }

                        InstEmitSystem.RewriteInstruction(
                            writer,
                            regAlloc,
                            tailMerger,
                            instInfo.Name,
                            pc,
                            encoding,
                            rsr.GetReservedStackOffset(),
                            coldSyncStubs,
                            coldCntpctStubs);

                        if (needsContextStoreLoad)
                        {
                            context.LoadFromContextAfterCall(blockIndex);
                        }
                    }
                    else
                    {
                        if (cachedHostReg >= 0 && (instInfo.RegisterUse.Write.GprMask & (1u << cachedOrigBaseReg)) != 0)
                        {
                            InvalidateAddrCache();
                        }

                        writer.WriteInstruction(encoding);
                    }

                    pc += 4UL;
                }

                InvalidateAddrCache();

                if (block.IsLoopEnd)
                {
                    // If this is a loop, the code might run for a long time uninterrupted.
                    // We insert a "sync point" here to ensure the loop can be interrupted if needed.

                    InstEmitSystem.WriteSyncPoint(writer, context.RegisterAllocator, tailMerger, context.GetReservedStackOffset(), coldSyncStubs);
                }'''

COMP_TAIL_OLD = '''            foreach (PendingBranch pendingBranch in pendingBranches)
            {
                RewriteBranchInstructionWithTarget(
                    context,
                    pendingBranch.BlockIndex,
                    pendingBranch.Name,
                    pendingBranch.Pc,
                    pendingBranch.Encoding,
                    pendingBranch.WriterPointer,
                    targets);
            }

            tailMerger.WriteReturn(writer, context.WriteEpilogueWithoutContext);

            return new(writer.AsByteSpan(), (int)(pc - address));
        }

        private static int CalculateStackSizeForCallSpill(uint gprUseMask, uint fpSimdUseMask, uint pStateUseMask)'''

COMP_TAIL_NEW = '''            // Emit the hot return epilogue before cold off-path pending branch stubs so RET falls through cleanly.
            int returnTargetIndex = tailMerger.WriteReturnAndGetTarget(
                writer,
                context.WriteEpilogueWithoutContext,
                forceEmit: coldSyncStubs.Count > 0);

            foreach (PendingBranch pendingBranch in pendingBranches)
            {
                RewriteBranchInstructionWithTarget(
                    context,
                    pendingBranch.BlockIndex,
                    pendingBranch.Name,
                    pendingBranch.Pc,
                    pendingBranch.Encoding,
                    pendingBranch.WriterPointer,
                    targets);
            }

            context.EmitSharedTailCallEpilogue();
            InstEmitSystem.EmitColdStubs(writer, regAlloc, rsr.GetReservedStackOffset(), returnTargetIndex, coldSyncStubs, coldCntpctStubs);

            return new(writer.AsByteSpan(), (int)(pc - address));
        }

        private static bool HasCntpctInstruction(MultiBlock multiBlock)
        {
            foreach (Block block in multiBlock.Blocks)
            {
                foreach (InstInfo inst in block.Instructions)
                {
                    if (inst.Name.IsSystemOrCall && InstEmitSystem.IsCntpctEl0Call(inst.Encoding))
                    {
                        return true;
                    }
                }
            }

            return false;
        }

        private static int CalculateStackSizeForSkipContext(RegisterAllocator regAlloc)
        {
            uint fixedMask = (1u << regAlloc.FixedContextRegister) |
                             (regAlloc.FixedPageTableRegister >= 0 ? (1u << regAlloc.FixedPageTableRegister) : 0u);
            return BitOperations.PopCount(fixedMask & ~AbiConstants.GprCalleeSavedRegsMask) * 8;
        }

        private static int CalculateStackSizeForCallSpill(uint gprUseMask, uint fpSimdUseMask, uint pStateUseMask)'''

COMP_TAILCALL_OLD = '''                        InstEmitSystem.RewriteCallInstruction(
                            context.Writer,
                            context.RegisterAllocator,
                            context.TailMerger,
                            context.WriteEpilogueWithoutContext,
                            context.FuncTable,
                            context.DispatchStubPointer,
                            name,
                            pc,
                            encoding,
                            context.GetReservedStackOffset(),
                            isTail: true);'''

COMP_TAILCALL_NEW = '''                        InstEmitSystem.RewriteCallInstruction(
                            context.Writer,
                            context.RegisterAllocator,
                            context.TailMerger,
                            context.WriteSharedTailCallBranch,
                            context.FuncTable,
                            context.DispatchStubPointer,
                            name,
                            pc,
                            encoding,
                            context.GetReservedStackOffset(),
                            isTail: true);'''

COMP_CONST_TAIL_OLD = '''            InstEmitSystem.WriteCallWithGuestAddress(
                context.Writer,
                ref asm,
                context.RegisterAllocator,
                context.TailMerger,
                context.WriteEpilogueWithoutContext,
                context.FuncTable,
                context.DispatchStubPointer,
                context.GetReservedStackOffset(),
                0UL,
                new Operand(OperandKind.Constant, OperandType.I64, address),
                isTail: true);'''

COMP_CONST_TAIL_NEW = '''            InstEmitSystem.WriteCallWithGuestAddress(
                context.Writer,
                ref asm,
                context.RegisterAllocator,
                context.TailMerger,
                context.WriteSharedTailCallBranch,
                context.FuncTable,
                context.DispatchStubPointer,
                context.GetReservedStackOffset(),
                0UL,
                new Operand(OperandKind.Constant, OperandType.I64, address),
                isTail: true);'''

PATCHES = {
    TICK_SOURCE: [(TS_OLD, TS_NEW)],
    NATIVE_CTX: [
        (NCTX_STRUCT_OLD, NCTX_STRUCT_NEW),
        (NCTX_METHODS_OLD, NCTX_METHODS_NEW),
        (NCTX_OFFSETS_OLD, NCTX_OFFSETS_NEW),
    ],
    CTX_OFFSETS: [(NCOFF_OLD, NCOFF_NEW)],
    EXEC_CTX: [
        (ECTX_FIELD_OLD, ECTX_FIELD_NEW),
        (ECTX_CTOR_OLD, ECTX_CTOR_NEW),
        (ECTX_SYNC_OLD, ECTX_SYNC_NEW),
        (ECTX_STOP_OLD, ECTX_STOP_NEW),
        (ECTX_DISPOSE_OLD, ECTX_DISPOSE_NEW),
    ],
    NATIVE_IFACE: [(NI_SVC_OLD, NI_SVC_NEW)],
    TRANSLATOR: [
        (TR_FIELDS_OLD, TR_FIELDS_NEW),
        (TR_CTOR_OLD, TR_CTOR_NEW),
        (TR_INVAL_OLD, TR_INVAL_NEW),
        (TR_CLEAR_OLD, TR_CLEAR_NEW),
        (TR_DISPOSE_OLD, TR_DISPOSE_NEW),
    ],
    STUBS: [
        (STUBS_FIELDS_OLD, STUBS_FIELDS_NEW),
        (STUBS_CTORS_OLD, STUBS_CTORS_NEW),
        (STUBS_DISPOSE_OLD, STUBS_DISPOSE_NEW),
        (STUBS_DISPATCH_OLD, STUBS_DISPATCH_NEW),
        (STUBS_FPSR_OLD, STUBS_FPSR_NEW),
    ],
    DUAL_CACHE: [
        (DUAL_OLD, DUAL_NEW),
        (DUAL_REG_OLD, DUAL_REG_NEW),
    ],
    JIT_DARWIN: [(JSD_OLD, JSD_NEW)],
    ADDRESS_TABLE: [
        (AT_FIELD_OLD, AT_FIELD_NEW),
        (AT_OLD, AT_NEW),
        (AT_GETPAGE_OLD, AT_GETPAGE_NEW),
        (AT_ROOT_OLD, AT_ROOT_NEW),
    ],
    PARTITION_ALLOC: [
        (ASPA_USE_OLD, ASPA_USE_NEW),
        (ASPA_BLOCK_OLD, ASPA_BLOCK_NEW),
    ],
    MULTI_BLOCK: [(MB_OLD, MB_NEW)],
    REG_ALLOC: [
        (RA_CTOR_OLD, RA_CTOR_NEW),
        (RA_TEMPS_OLD, RA_TEMPS_NEW),
    ],
    DECODER: [
        (DEC_DECODE_MULTI_OLD, DEC_DECODE_MULTI_NEW),
        (DEC_RET_OLD, DEC_RET_NEW),
        (DEC_SIG_OLD, DEC_SIG_NEW),
        (DEC_CHECK_OLD, DEC_CHECK_NEW),
        (DEC_LOOP_OLD, DEC_LOOP_NEW),
        (DEC_REQ_OLD, DEC_REQ_NEW),
    ],
    REG_SAVE: [(RSR_LIMIT_OLD, RSR_LIMIT_NEW)],
    TAIL_MERGER: [
        (TM_RET_OLD, TM_RET_NEW),
        (TM_RET_END_OLD, TM_RET_END_NEW),
    ],
    INST_EMIT_SYS: [
        (IES_USE_OLD, IES_USE_NEW),
        (IES_DECL_OLD, IES_DECL_NEW),
        (IES_REWRITE_OLD, IES_REWRITE_NEW),
        (IES_HANDLER_OLD, IES_HANDLER_NEW),
        (IES_SYNC_OLD, IES_SYNC_NEW),
        (IES_CALL_OLD, IES_CALL_NEW),
        (IES_SPILL_OLD, IES_SPILL_NEW),
        (IES_SIMD_OLD, IES_SIMD_NEW),
        (IES_SKIP_OLD, IES_SKIP_NEW),
    ],
    INST_EMIT_MEM: [
        (IEM_PREFETCH_OLD, IEM_PREFETCH_NEW),
        (IEM_XLAT_OLD, IEM_XLAT_NEW),
        (IEM_CACHE_HELPER_OLD, IEM_CACHE_HELPER_NEW),
    ],
    COMPILER: [
        (COMP_FIELDS_OLD, COMP_FIELDS_NEW),
        (COMP_COMPILE_OLD, COMP_COMPILE_NEW),
        (COMP_TAIL_OLD, COMP_TAIL_NEW),
        (COMP_TAILCALL_OLD, COMP_TAILCALL_NEW),
        (COMP_CONST_TAIL_OLD, COMP_CONST_TAIL_NEW),
    ],
}


def once(path: Path, old: str, new: str) -> None:
    text = path.read_text(encoding='utf-8-sig')
    count = text.count(old)
    if count != 1:
        raise RuntimeError(
            f'adapt_lightningjit_arm64_quasinative: {path}: expected 1 match, found {count}'
        )
    path.write_text(text.replace(old, new, 1), encoding='utf-8', newline='\n')


def apply(source):
    source = Path(source)
    for rel, expected in BASELINE.items():
        path = source / rel
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        if actual != expected:
            raise RuntimeError(
                f'adapt_lightningjit_arm64_quasinative: baseline drift in {rel}: expected {expected}, got {actual}'
            )
    for rel, edits in PATCHES.items():
        path = source / rel
        for old, new in edits:
            once(path, old, new)
    return [source / rel for rel in BASELINE]


def _reverse(source):
    source = Path(source)
    for rel, edits in PATCHES.items():
        path = source / rel
        for old, new in reversed(edits):
            once(path, new, old)
    for rel, expected in BASELINE.items():
        path = source / rel
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        if actual != expected:
            raise RuntimeError(
                f'adapt_lightningjit_arm64_quasinative: reverse drift in {rel}: expected {expected}, got {actual}'
            )
    return [source / rel for rel in BASELINE]
