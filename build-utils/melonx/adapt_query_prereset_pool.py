"""Every free occlusion query of the pool is reset ahead, so a render pass ends for a query reset only when they are used up.

Scope: every title with occlusion (SamplesPassed) queries; no policy flag. Vulkan backend, PipelineFull.cs only.

Measured (IPA 895 capture 8df1c7cb, Hogwarts Legacy, core 866451b57, which already carries adapt_query_prereset; the
engine's render detail and render stage lines already received, no new counter): over the 91 play windows of 5 s
(10,009 frames) the render thread began a render pass again on the framebuffer it had just ended 18,275 times after a
ReportCounter (1.83 a frame; per window median 1.82, 10th to 90th percentile 0.96 to 2.55), while 1,827 submissions had
the query cause. On the ReportCounter path only two things end the pass: that submission, and
BufferedQuery.Begin -> PipelineFull.BeginQuery for a query that was not reset ahead (EndRenderPass, vkCmdResetQueryPool,
then CounterQueue.ResetFutureCounters resets the next free queries): at least 16,448 of them, 1.6 a frame.

What the code shows (the preparation of Core 9db28ef15):
- BeginQuery asks ResetFutureCounters for AutoFlushCounter.GetRemainingQueries() queries: at most 32 minus the queries
  since the last attachment change, else the frame prediction (the largest query count of the last 3 frames plus 10,
  less the queries since, at least 16). Hogwarts reported 3,730 to 8,431 counters per 5 s (IPA 740 journals), so a
  batch is used up within the frame and the next query not reset ahead ends the pass again.
- That cap dates from upstream, where SubmitCommands called ResetCounterPool at every submission, so a query reset ahead
  and not used before the next submission had been reset for nothing. adapt_query_prereset removed that call: a query
  reset ahead keeps its mark (_resetSequence == ResetSequence, which stays 0) until BufferedQuery.Begin begins it and
  clears it, across any number of submissions.
- The marked queries are a prefix of CounterQueue._queryPool: ResetFutureCounters marks from the head, GetQueryObject
  dequeues the head, ReturnQueryObject enqueues at the tail a query that Begin had unmarked. ResetFutureCounters runs
  only when the query just dequeued needed its reset (it was unmarked), so the prefix is used up and every query the
  walk visits is unmarked: no reset is repeated, whatever the count.

Change (PipelineFull.cs, BeginQuery): ResetFutureCounters gets int.MaxValue, which CounterQueue clamps to the pool's
count, so every free query is reset ahead. Each query is still reset exactly once per use (the walk only meets unmarked
queries, used or never used, and a marked one is begun before the next walk); only the batches are larger, so the
render pass ends for a reset once per pool's worth of queries instead of once per prediction batch. The resets are
recorded where they were, outside the render pass BeginQuery has just ended, in the same command buffer.
GetRemainingQueries stays, uncalled. The pool itself is unchanged (100 queries made at start, one more only when it is
empty), so no query object and no memory is added.

Why it is exact: the validity argument of adapt_query_prereset does not depend on the count. A free query has no use
recorded: its previous End and copy were recorded in an earlier command buffer (ReturnQueryObject runs after its value
was read, or after upstream's 5 s timeout, Invalid), and the commands of one queue execute in submission order, so that
copy precedes this reset and the reset precedes the Begin of any later command buffer. Embedded MoltenVK 1.4.2: the
reset is a blit fill of the query's own slot, ordered by Metal's hazard tracking before the later accumulation (as
adapt_query_prereset sets out). The walk runs inside QueueReport's lock (_lock, reentrant), which ReturnQueryObject also
takes, or before the consumer thread exists. Other counter types are never reset ahead; Reset() (Begin(null)) and the
queries re-begun after a submission still reset in their own command buffer.

Expected on the device: fewer "same framebuffer again after ReportCounter" per window (the query submissions stay), as
many vkCmdResetQueryPool in total, in fewer, larger batches. Not measured on an iPhone; no gain is claimed. Graphical
fidelity is not validated on device (occlusion-culled objects to be checked by eye).

Fail closed: PipelineFull.cs must be the file the previous preparation leaves. Rollback: drop this adapter from
prepare_embedded.py and ORDER.
"""
import hashlib

from adapt_session import once

PIPELINE = 'src/Ryujinx.Graphics.Vulkan/PipelineFull.cs'
# The preparation of Core 9db28ef15: the file as the previous adapters leave it.
BASELINE = {
    PIPELINE: '5ecd7eff71a6572d40ed640157d5e014cf12582cf57caeca851922a441fe858c',
}

BEGIN_OLD = '''                if (fromSamplePool)
                {
                    // Try reset some additional queries in advance.

                    Gd.ResetFutureCounters(CommandBuffer, AutoFlush.GetRemainingQueries());
                }
'''

BEGIN_NEW = '''                if (fromSamplePool)
                {
                    // RewindBox (adapt_query_prereset_pool): every free query of the pool is reset in advance (the count
                    // is clamped to the pool). A query reset ahead stays reset until it is begun (adapt_query_prereset);
                    // those are a prefix of the pool, used up when this runs, so no reset is repeated and each query is
                    // still reset once per use. The pass ends here once per pool's worth of queries, not per prediction.

                    Gd.ResetFutureCounters(CommandBuffer, int.MaxValue);
                }
'''

PAIRS = ((PIPELINE, BEGIN_OLD, BEGIN_NEW),)


def apply(source):
    digests = list(BASELINE.items())  # empty when the adapter control reverses this adapter
    for name, expected in digests:
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name
    for name, old, new in PAIRS:
        once(source / name, old, new)
    return [source / PIPELINE]
