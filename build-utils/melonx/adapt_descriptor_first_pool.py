"""The first descriptor pool of a layout's set holds eight sets, like the pools that follow it, instead of about one.

IPA 861 (private journals, Hogwarts Legacy, pid 8383, Core 9540bdcf; counts only): 8 758 descriptor pools created by
t = 109 s, 8 182 of them "expanded" (a layout's pool was full). Read in the Core: the first pool of a set is sized by
GetDescriptorPoolSizes with the MaxSets multiplier, which counts the first binding of each descriptor type once (an upstream
undercount, documented in PipelineLayoutCacheEntry), so a set whose types each have one binding gets a pool for one set;
its second set then creates a rollover pool with exact sizes for eight sets (MoltenVK, at most 128 descriptors, not
update-after-bind). Every layout's set that needs more than one set pays one extra pool creation: one more MoltenVK pool
object, Metal buffer and set array.

Host bench (lavapipe, the prepared tree's PipelineLayoutCacheEntry / DescriptorSetManager / CommandBufferPool driven by
reflection, Khronos validation layer; 1 500 layouts, 250 draws per command buffer, three areas then twelve zone cycles):
pools created 10 927 -> 9 092 (-17 %), live pools 7 065 -> 5 680 (-20 %), live descriptor capacity 290 253 -> 282 560
(-3 %; +4 % in the steady area), 0 validation errors. (Pools shared by every layout, also measured, removed 97 % of the
creations but kept 15-45 % more capacity alive, pinned by hot sets beyond adapt_descriptor_set_trim's reach: rejected.)

Change (DescriptorSetManager.cs only; every title on MoltenVK): CreateReplacementOrDefault takes the existing rollover branch
(exact sizes for MaxSets sets, the same sizes a replacement pool takes) for the first pool of a set as well; only a
replacement still counts as "expanded" in the pool journal. The out-of-memory fallback to the original sizes is kept.
Not changed: pool lifetime, retirement, set caching and trimming, update-after-bind and larger sets, push descriptors.

Expected on the device (not measured): about a sixth fewer descriptor pools created and alive (fewer MoltenVK pool objects
and Metal buffers), descriptor memory unchanged. Refuted if a set fails to allocate or a validation error appears.
Rollback: drop the adapter from prepare_embedded.py and the plan. Fail closed on drift.
"""
import hashlib

from adapt_session import once

MANAGER = 'src/Ryujinx.Graphics.Vulkan/DescriptorSetManager.cs'
# adapt_descriptor_set_trim's output.
BASELINE = {
    MANAGER: '96d0f6616c85dd084823385724db5a31cec7d72193eed5b3e9ce0dcda704e72c',
}


def apply(source):
    for name, expected in BASELINE.items():
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name

    manager = source / MANAGER
    once(manager, '''            if (replacing && !updateAfterBind && setsCount == 1 && descriptorsCount is > 0 and <= 128 && !rolloverPoolSizes.IsEmpty)
            {
                try
                {
                    var pool = new DescriptorPoolHolder(api, _device, rolloverPoolSizes, updateAfterBind);
                    Interlocked.Increment(ref _expandedPools);
                    return pool;
                }''', '''            // RewindBox (adapt_descriptor_first_pool): the first pool of a set takes the exact sizes for MaxSets sets too, instead of
            // the budget that counts the first binding of each type once (about one set).
            if (!updateAfterBind && setsCount == 1 && descriptorsCount is > 0 and <= 128 && !rolloverPoolSizes.IsEmpty)
            {
                try
                {
                    var pool = new DescriptorPoolHolder(api, _device, rolloverPoolSizes, updateAfterBind);
                    if (replacing)
                    {
                        Interlocked.Increment(ref _expandedPools);
                    }
                    return pool;
                }''')
    return [manager]
