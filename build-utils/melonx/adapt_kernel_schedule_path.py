"""The guest timer wakes the threads of expired waits after leaving the kernel lock, and reading a guest thread's name
at a schedule allocates nothing.

What the code shows (the preparation of Core d3b12f1cc; no new counter):
- KTimeManager's thread (HLE.TimeManager) cancels an expired wait under lock (CriticalSection.Lock), a bare monitor
  section, and calls KThread.TimeUp inside it. TimeUp enters and leaves the critical section itself: being the outermost
  KCriticalSection.Leave, that inner Leave selects the threads to run and wakes their cores (RequestInterrupt, the idle
  thread's event) while the timer thread still holds the monitor of the outer lock. The woken thread's first step is to
  take that same lock (the timeout's cancellation, then CriticalSection.Enter), so it meets the timer thread's hold;
- KScheduler.Schedule asks a guest thread that has no host name yet for its name at every schedule
  (KThread.GetThreadName). For a thread whose name pointer is set but whose name is empty, each call allocates a
  List<byte> (and reads the name byte by byte), schedule after schedule, since the thread never gets a name.

Change (every title):
- KTimeManager: the expired wait is cancelled inside CriticalSection.Enter/Leave. TimeUp's own Enter/Leave nest in it;
  the selection and the wake-ups happen once, at the outer Leave, after the monitor is released (the same work the
  inner Leave did, in the same order, for a thread that is not a guest thread: EnableSchedulingFromForeignThread);
- KThread.GetThreadName: the name's bytes go to a 32-byte stack buffer instead of a list and an array; the same reads,
  the same string (empty for an empty name), the same exceptions.

What stays: which waits expire and when, the order of the waiting list, TimeUp (leaving the wait list, resuming a paused
thread), every other user of the critical section, when a host thread gets its guest name and what it is.

Not measured: no iPhone has run this code. Expected: a thread whose timed wait expires no longer finds the kernel lock
held by the timer thread that woke it; no allocation at the schedules of unnamed guest threads.

Rollback: remove this adapter from prepare_embedded.py. Fail closed on drift.
"""
import hashlib

from adapt_session import once

TIMER = 'src/Ryujinx.HLE/HOS/Kernel/Common/KTimeManager.cs'
THREAD = 'src/Ryujinx.HLE/HOS/Kernel/Threading/KThread.cs'
# The preparation of Core d3b12f1cc: the files as the adapters before this one leave them.
BASELINE = {
    TIMER: '39b32940678c7e6814b22ff717c9a4c6a5253220fc9f2c86c0e0eea717f056c2',
    THREAD: '50efd0a7fbad1d809b142375796b045004282f10592d5d43f8f01bd5ddae3ed3',
}

TIMER_OLD = '''                        if (timeUp)
                        {
                            lock (_context.CriticalSection.Lock)
                            {
                                if (_waitingObjects.Remove(next))
                                {
                                    next.Object.TimeUp();
                                }
                            }
                        }
'''
TIMER_NEW = '''                        if (timeUp)
                        {
                            // RewindBox (adapt_kernel_schedule_path): inside the critical section proper, so that the
                            // threads TimeUp makes runnable are selected and woken once the lock is released (the outer
                            // Leave), not while this thread still holds the lock they take first.
                            _context.CriticalSection.Enter();

                            if (_waitingObjects.Remove(next))
                            {
                                next.Object.TimeUp();
                            }

                            _context.CriticalSection.Leave();
                        }
'''

NAME_OLD = '''                List<byte> nameBytes = new();
                for (int i = 0; i < 0x20; i++)
                {
                    byte b = Owner.CpuMemory.Read<byte>(threadNamePtr + (ulong)i);
                    if (b == 0)
                    {
                        break;
                    }
                    nameBytes.Add(b);
                }
                return Encoding.UTF8.GetString(nameBytes.ToArray());
'''
NAME_NEW = '''                // RewindBox (adapt_kernel_schedule_path): a stack buffer instead of a list and an array (Schedule asks an
                // unnamed thread for its name at every schedule).
                Span<byte> nameBytes = stackalloc byte[0x20];
                int nameLength = 0;
                while (nameLength < nameBytes.Length)
                {
                    byte b = Owner.CpuMemory.Read<byte>(threadNamePtr + (ulong)nameLength);
                    if (b == 0)
                    {
                        break;
                    }
                    nameBytes[nameLength++] = b;
                }
                return Encoding.UTF8.GetString(nameBytes[..nameLength]);
'''

EDITS = {
    TIMER: ((TIMER_OLD, TIMER_NEW),),
    THREAD: ((NAME_OLD, NAME_NEW),),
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
