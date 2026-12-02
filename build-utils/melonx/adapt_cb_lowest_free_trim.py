"""Pack CommandBufferPool.Rent into lowest-free slots and stop non-pressure active pool trim.

AutoResearch Phase 13 (Exp 17 + B6): FreeConsumed returned the MRU freed index, spreading
PipelineLayoutCacheEntry._dsCache across higher CB slots, while TrimDescriptorSets trimmed active
layouts outside memory pressure, fragmenting MaxSets=8 pools without freeing them (Hogwarts PID
12430: 23 383 pools created). Scan from cursor = 0 in Rent(), and outside memory pressure keep
decaying _slotPeak (for immediate reclamation on pressure transitions) while only trimming idle
layouts.

Host proof (Mesa llvmpipe + Khronos validation, 0 errors): ReturnAndRent 3-CB non-pressure A/B
pools_created 400 -> 256 (-36.0%), live_pools 248 -> 156 (-37.1%), live_sets 1 538 -> 968 (-37.1%),
elapsed -27.0%, first pressure visit immediately reclaims 33 burst sets. No physical iPhone
measurement yet. Fail closed on drift.
"""
import hashlib

from adapt_session import once

BASELINE = {
    'src/Ryujinx.Graphics.Vulkan/CommandBufferPool.cs': '4a28f8bc5a0acb76d9c32ff458dcb2e0d4a1faaf25eb8b154cc1986877031d56',
    'src/Ryujinx.Graphics.Vulkan/PipelineLayoutCacheEntry.cs': '7403c41d9d08150221798041be866d38b89f4827adda12c037f368892b2354d1',
}

PATCHES = {
    'src/Ryujinx.Graphics.Vulkan/CommandBufferPool.cs': (
        ('            lock (_commandBuffers)\n            {\n                int cursor = FreeConsumed(_inUseCount + _queuedCount == _totalCommandBuffers);\n\n                for (int i = 0; i < _totalCommandBuffers; i++)\n',
         '            lock (_commandBuffers)\n            {\n                // RewindBox (adapt_cb_lowest_free_trim): free all completed CBs, then pack into lowest-free index\n                // so PipelineLayoutCacheEntry._dsCache stays concentrated in slots [0..inFlight-1] instead of spreading across 0..15.\n                _ = FreeConsumed(_inUseCount + _queuedCount == _totalCommandBuffers);\n                int cursor = 0;\n\n                for (int i = 0; i < _totalCommandBuffers; i++)\n'),
    ),
    'src/Ryujinx.Graphics.Vulkan/PipelineLayoutCacheEntry.cs': (
        ('            int sets = _dsCacheCursor.Length;\n            bool idle = epoch - _lastUseEpoch >= idleEpochs;\n            // The slot of the last command buffer that used this layout still records while its submission count is the one\n            // seen then: its first sets (the cursors) may be bound in it.\n',
         '            int sets = _dsCacheCursor.Length;\n            bool idle = epoch - _lastUseEpoch >= idleEpochs;\n\n            // RewindBox (adapt_cb_lowest_free_trim): outside memory pressure, keep decaying _slotPeak so recent peaks\n            // stay fresh for instant reclamation on pressure transitions, without fragmenting open MaxSets=8 pools of\n            // active layouts. Idle layouts still release all sets and retire their pools.\n            if (!idle && !pressure)\n            {\n                int lastBase = _dsLastCbIndex * sets;\n                for (int set = 0; set < sets; set++)\n                {\n                    if (_dsCacheCursor[set] > _slotPeak[lastBase + set])\n                    {\n                        _slotPeak[lastBase + set] = _dsCacheCursor[set];\n                    }\n                }\n                for (int i = 0; i < _slotPeak.Length; i++)\n                {\n                    _slotPeak[i] -= _slotPeak[i] >> 2;\n                }\n                return 0;\n            }\n            // The slot of the last command buffer that used this layout still records while its submission count is the one\n            // seen then: its first sets (the cursors) may be bound in it.\n'),
    ),
}


def apply(source):
    for name, expected in BASELINE.items():
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name
    paths = []
    for name, patches in PATCHES.items():
        path = source / name
        for before, after in patches:
            once(path, before, after)
        paths.append(path)
    return paths
