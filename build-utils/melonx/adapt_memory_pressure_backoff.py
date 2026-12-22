"""Back off low-yield Warning trims and empty cold-texture scans while ample process headroom remains.

Evidence (IPA 964 / Core 052a2b5e1dcc, Hogwarts Legacy 0100F7E00C70E000, Segment 58 physical iPhone A18 Pro):
- During steady gameplay, kern.memorystatus_level sits at 6-10% while process headroom stays 2,325-2,865 MiB.
- GpuContext.CheckHostMemory runs TrimCaches(Warning) every 10 s (plus host Warning notifications every 2 s)
  releasing only 0-7 MiB each time while AutoDeleteCache keeps 144-151 MiB of live/GPU-written textures.
- GpuContext.ReleaseColdTextures scans 6,090-8,768 pool-only textures every 10 s (4.8-9.5 ms on GPU.MainThread)
  and releases 0 textures (0 MiB) because bindless arrays hold active membership on every pool slot.

Change (GpuContext.cs):
1. When process headroom >= 1.5 GiB (AmpleHeadroomBytes) and device availability >= 6% (above genuine low-device
   pressure <= 5% and Critical <= 3%):
   - If the previous flush-free Warning trim evicted < 8 MiB, back off subsequent Warning trims (both periodic and
     host-reported Warning) from 2 s / 10 s to 30 s.
   - If the previous ReleaseColdTextures pass found 0 cold candidates, back off subsequent cold scans from 10 s to 60 s.
2. MemoryPressureLevel.Critical, device <= 5%, process headroom < 1.5 GiB (or unknown = 0), and productive trims
   (>= 8 MiB freed or cold candidates > 0) keep the exact original 2 s / 10 s cadence with zero delay.

Fail closed on drift against the prepared GpuContext.cs digest.
"""
import hashlib
from adapt_session import once

CONTEXT = 'src/Ryujinx.Graphics.Gpu/GpuContext.cs'

BASELINE = {
    CONTEXT: 'a78deaed537eee3f6c0a2c59781d83433eeee3e40e5b19e7169f5c5898c9112e',
}

TRIM_INTERVAL_OLD = '''            long now = Environment.TickCount64;

            if (_lastTrimTimestamp != 0 && now - _lastTrimTimestamp < MinimumTrimIntervalMs)
            {
                return;
            }
'''

TRIM_INTERVAL_NEW = '''            long now = Environment.TickCount64;

            // RewindBox (adapt_memory_pressure_backoff): when ample process headroom remains (>= 1.5 GiB)
            // and device availability sits in the 6-12 % iOS compressed-cache band, avoid repeating low-yield
            // (< 8 MiB) flush-free Warning trims every 2-10 s; Critical, <= 5 %, or lower headroom stay immediate.
            long minIntervalMs = (level == MemoryPressureLevel.Warning &&
                                  deviceShort &&
                                  device >= BackoffDeviceFloorPercent &&
                                  available >= AmpleHeadroomBytes &&
                                  _lastFreeOnlyWarningEvictedBytes < LowYieldWarningEvictedBytes)
                ? WarningBackoffIntervalMs
                : MinimumTrimIntervalMs;

            if (_lastTrimTimestamp != 0 && now - _lastTrimTimestamp < minIntervalMs)
            {
                return;
            }
'''

TRIM_RECORD_OLD = '''            finally
            {
                Image.AutoDeleteCache.OnlyUnreferencedTrim = false;
            }

            if (evicted == 0)
'''

TRIM_RECORD_NEW = '''            finally
            {
                Image.AutoDeleteCache.OnlyUnreferencedTrim = false;
            }

            if (freeOnly && level == MemoryPressureLevel.Warning)
            {
                _lastFreeOnlyWarningEvictedBytes = evicted;
            }
            else
            {
                _lastFreeOnlyWarningEvictedBytes = ulong.MaxValue;
            }

            if (evicted == 0)
'''

FIELDS_OLD = '''        private long _deviceLowSincePlayMs = -1;
        private long _lastEscalatedTrim;
'''

FIELDS_NEW = '''        private long _deviceLowSincePlayMs = -1;
        private long _lastEscalatedTrim;
        // RewindBox (adapt_memory_pressure_backoff): adaptive backoff state for low-yield Warning trims and empty cold scans.
        private const ulong AmpleHeadroomBytes = 1536UL * TrimMiB;
        private const int BackoffDeviceFloorPercent = 6;
        private const ulong LowYieldWarningEvictedBytes = 8UL * TrimMiB;
        private const long WarningBackoffIntervalMs = 30_000;
        private const long EmptyColdScanBackoffIntervalMs = 60_000;
        private ulong _lastFreeOnlyWarningEvictedBytes = ulong.MaxValue;
        private int _lastColdScanColdCount = -1;
'''

PERIODIC_OLD = '''            int shortPercent = PaceStrictHostSyncs ? ColdTextureDevicePercent : DeviceShortPercent;
            if (device >= 0 && device <= shortPercent && now - _lastDeviceShortTrim >= DeviceShortTrimIntervalMs)
            {
'''

PERIODIC_NEW = '''            int shortPercent = PaceStrictHostSyncs ? ColdTextureDevicePercent : DeviceShortPercent;
            long shortTrimIntervalMs = (device >= BackoffDeviceFloorPercent &&
                                        HostMemoryBudget.AvailableBytes >= AmpleHeadroomBytes &&
                                        _lastFreeOnlyWarningEvictedBytes < LowYieldWarningEvictedBytes)
                ? WarningBackoffIntervalMs
                : DeviceShortTrimIntervalMs;
            if (device >= 0 && device <= shortPercent && now - _lastDeviceShortTrim >= shortTrimIntervalMs)
            {
'''

COLD_GATE_OLD = '''            bool proactive = PaceStrictHostSyncs && device > ColdTextureDevicePercent && device <= 14;
            if (device < 0 || (!proactive && device > ColdTextureDevicePercent) ||
                (_lastColdTextureRelease != 0 && now - _lastColdTextureRelease < ColdTextureIntervalMs))
            {
                return false;
            }
'''

COLD_GATE_NEW = '''            bool proactive = PaceStrictHostSyncs && device > ColdTextureDevicePercent && device <= 14;
            long coldIntervalMs = (device >= BackoffDeviceFloorPercent &&
                                   HostMemoryBudget.AvailableBytes >= AmpleHeadroomBytes &&
                                   _lastColdScanColdCount == 0)
                ? EmptyColdScanBackoffIntervalMs
                : ColdTextureIntervalMs;
            if (device < 0 || (!proactive && device > ColdTextureDevicePercent) ||
                (_lastColdTextureRelease != 0 && now - _lastColdTextureRelease < coldIntervalMs))
            {
                return false;
            }
'''

COLD_RECORD_OLD = '''            _coldReleasedLastPass = stats.Released;
            _coldReleasedTotal += stats.Released;
'''

COLD_RECORD_NEW = '''            _lastColdScanColdCount = stats.Cold;
            _coldReleasedLastPass = stats.Released;
            _coldReleasedTotal += stats.Released;
'''


def apply(source):
    for name, expected in BASELINE.items():
        actual = hashlib.sha256((source / name).read_bytes()).hexdigest()
        assert actual == expected, f'{name}: {actual} != {expected}'

    context = source / CONTEXT
    once(context, TRIM_INTERVAL_OLD, TRIM_INTERVAL_NEW)
    once(context, TRIM_RECORD_OLD, TRIM_RECORD_NEW)
    once(context, FIELDS_OLD, FIELDS_NEW)
    once(context, PERIODIC_OLD, PERIODIC_NEW)
    once(context, COLD_GATE_OLD, COLD_GATE_NEW)
    once(context, COLD_RECORD_OLD, COLD_RECORD_NEW)

    return [context]
