// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

#include "rbx_metal_internal.h"

#include <algorithm>
#include <cstdio>
#include <cstring>

extern "C" {

rbx_metal_status_t rbx_metal_get_memory_stats(
    rbx_metal_device_t device,
    rbx_metal_memory_stats_t *out_stats) {
    if (!out_stats) return RBX_METAL_ERR_INVALID_ARG;
    std::shared_ptr<rbx_metal::DeviceContext> ctxSp = rbx_metal::AcquireDevice(device);
    rbx_metal::DeviceContext *ctx = ctxSp.get();
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    std::lock_guard<std::mutex> lock(ctx->mutex);
    rbx_metal::UpdatePeakAllocated(ctx);
    rbx_metal_memory_stats_t stats{};
    stats.device_current_allocated_bytes = static_cast<uint64_t>([ctx->device currentAllocatedSize]);
    stats.device_recommended_max_bytes = ctx->caps.recommended_max_working_set_bytes;
    stats.peak_allocated_bytes = ctx->peakAllocatedBytes.load(std::memory_order_relaxed);

    uint64_t heapsTotal = 0;
    uint64_t heapsUsed = 0;
    for (const auto &[id, entry] : ctx->heaps) {
        (void)id;
        heapsTotal += entry.sizeBytes;
        heapsUsed += static_cast<uint64_t>([entry.heap usedSize]);
    }

    stats.heaps_bytes = heapsTotal;
    stats.heaps_used_bytes = heapsUsed;
    stats.unified_nocopy_bytes = ctx->unifiedNoCopyBytes;
    stats.shared_buffers_bytes = ctx->sharedBuffersBytes;
    stats.private_buffers_bytes = ctx->privateBuffersBytes;
    stats.textures_private_bytes = ctx->texturesPrivateBytes;
    stats.textures_memoryless_virtual_bytes = ctx->texturesMemorylessVirtualBytes;
    stats.argument_buffers_bytes = ctx->argumentBuffersBytes;
    stats.heaps_count = static_cast<uint32_t>(ctx->heaps.size());
    stats.unified_nocopy_count = ctx->unifiedNoCopyCount;
    stats.shared_buffers_count = ctx->sharedBuffersCount;
    stats.private_buffers_count = ctx->privateBuffersCount;
    stats.textures_private_count = ctx->texturesPrivateCount;
    stats.textures_memoryless_count = ctx->texturesMemorylessCount;
    stats.trim_passes = ctx->trimPasses;
    stats.trim_reclaimed_bytes = ctx->trimReclaimedBytes;

    stats.shaders_compiled = ctx->shadersCompiled.load(std::memory_order_relaxed);
    stats.pipelines_compiled = ctx->pipelinesCompiled.load(std::memory_order_relaxed);
    stats.pipelines_shared = ctx->pipelinesShared.load(std::memory_order_relaxed);
    stats.binary_archive_hits = ctx->binaryArchiveHits.load(std::memory_order_relaxed);
    stats.binary_archive_misses = ctx->binaryArchiveMisses.load(std::memory_order_relaxed);
    stats.draw_calls = ctx->drawCalls.load(std::memory_order_relaxed);
    stats.compute_dispatches = ctx->computeDispatches.load(std::memory_order_relaxed);
    stats.presents_count = ctx->presentsCount.load(std::memory_order_relaxed);

    *out_stats = stats;
    return RBX_METAL_OK;
}

int32_t rbx_metal_format_memory_summary(
    rbx_metal_device_t device,
    char *output,
    int32_t capacity) {
    rbx_metal_memory_stats_t s{};
    if (rbx_metal_get_memory_stats(device, &s) != RBX_METAL_OK) {
        return -1;
    }

    uint32_t m4 = 0u;
    uint32_t m4Queue = 0u;
    uint32_t m4Fb = 0u;
    uint64_t m4Commits = 0ull;
    uint64_t m4Barriers = 0ull;
    uint64_t m4SlotWaits = 0ull;
    uint64_t m4SlotWaitUs = 0ull;
    uint32_t archShards = 0u;
    uint32_t archKeys = 0u;
    uint32_t m4PFb = 0u;
    uint32_t rArchHit = 0u;
    uint32_t rArchMiss = 0u;
    uint32_t cArchHit = 0u;
    uint32_t cArchMiss = 0u;
    uint32_t stgHit = 0u;
    uint32_t stgMiss = 0u;
    uint32_t mfx = 0u;
    uint32_t mfxLive = 0u;
    uint32_t hz = 60u;
    uint32_t dropDraw = 0u;
    uint32_t tboFbCount = 0u;
    uint64_t tboFbBytes = 0ull;
    uint32_t defRet = 0u;
    uint32_t defRes = 0u;
    uint32_t rsetCnt = 0u;
    // [temp-probe] deltas
    uint64_t tpGpuUs = 0ull, tpGpuMaxUs = 0ull;
    uint32_t tpGpuN = 0u;
    uint32_t tpCsN = 0u;
    uint64_t tpCsLock = 0ull, tpCsEnd = 0ull, tpCsRset = 0ull, tpCsRet = 0ull, tpCsQ4 = 0ull;
    uint32_t tpEncRp = 0u, tpEncCe = 0u, tpEncShd = 0u, tpEncCShd = 0u, tpEncOvf = 0u;
    uint32_t tpBPQ = 0u, tpBPI = 0u, tpBBW = 0u, tpBBQ = 0u, tpBBI = 0u;
    uint32_t tpBDQ = 0u, tpBDI = 0u, tpBRQ = 0u, tpBRV = 0u, tpBRE = 0u;
    uint32_t tpCpyN = 0u, tpWfe = 0u;
    uint64_t tpCpyB = 0ull;
    if (std::shared_ptr<rbx_metal::DeviceContext> ctxSp = rbx_metal::AcquireDevice(device)) {
        rbx_metal::DeviceContext *ctx = ctxSp.get();
        std::lock_guard<std::mutex> lock(ctx->mutex);
        m4 = ctx->supportsMetal4 ? 1u : 0u;
        m4Queue = ctx->useMetal4Commands ? 1u : 0u;
        m4Fb = ctx->m4FellBackToMetal3 ? 1u : 0u;
        m4Commits = ctx->m4Commits.load(std::memory_order_relaxed);
        m4Barriers = ctx->m4Barriers.load(std::memory_order_relaxed);
        m4SlotWaits = ctx->m4SlotWaits.load(std::memory_order_relaxed);
        m4SlotWaitUs = ctx->m4SlotWaitUs.load(std::memory_order_relaxed);
        archShards = ctx->archiveShardsLoaded;
        archKeys = ctx->archiveKeysLoaded;
        m4PFb = ctx->m4PipelineCompileFallbacks.load(std::memory_order_relaxed);
        rArchHit = ctx->renderArchiveHits.load(std::memory_order_relaxed);
        rArchMiss = ctx->renderArchiveMisses.load(std::memory_order_relaxed);
        cArchHit = ctx->computeArchiveHits.load(std::memory_order_relaxed);
        cArchMiss = ctx->computeArchiveMisses.load(std::memory_order_relaxed);
        stgHit = ctx->stageCacheHits.load(std::memory_order_relaxed);
        stgMiss = ctx->stageCacheMisses.load(std::memory_order_relaxed);
        mfx = ctx->supportsMetalFxSpatial ? 1u : 0u;
        mfxLive = (ctx->metalFxScaler != nil && ctx->metalFxOutTex != nil) ? 1u : 0u;
        hz = ctx->cachedDisplayHz > 0u ? ctx->cachedDisplayHz : 60u;
        dropDraw = ctx->droppedDrawCalls.load(std::memory_order_relaxed);
        tboFbCount = static_cast<uint32_t>(ctx->tboFallbackPool.size());
        tboFbBytes = ctx->tboFallbackPoolBytes;
        defRet = static_cast<uint32_t>(ctx->deferredObjectRetirements.size());
        defRes = static_cast<uint32_t>(ctx->deferredResidencyRemovals.size() +
                                       ctx->deferredRecentResidencyRemovals.size());
        rsetCnt = static_cast<uint32_t>(ctx->residencyRefcounts.size());
        if (ctx->asyncState) {
            tpGpuUs = ctx->asyncState->tpGpuExecUs.exchange(0ull, std::memory_order_relaxed);
            tpGpuMaxUs = ctx->asyncState->tpGpuExecMaxUs.exchange(0ull, std::memory_order_relaxed);
            tpGpuN = ctx->asyncState->tpGpuExecCount.exchange(0u, std::memory_order_relaxed);
        }
        tpCsN = ctx->tpCsCount.exchange(0u, std::memory_order_relaxed);
        tpCsLock = ctx->tpCsLockUs.exchange(0ull, std::memory_order_relaxed);
        tpCsEnd = ctx->tpCsEndUs.exchange(0ull, std::memory_order_relaxed);
        tpCsRset = ctx->tpCsRsetUs.exchange(0ull, std::memory_order_relaxed);
        tpCsRet = ctx->tpCsRetUs.exchange(0ull, std::memory_order_relaxed);
        tpCsQ4 = ctx->tpCsQ4Us.exchange(0ull, std::memory_order_relaxed);
        tpEncRp = ctx->tpEncRp.exchange(0u, std::memory_order_relaxed);
        tpEncCe = ctx->tpEncCe.exchange(0u, std::memory_order_relaxed);
        tpEncShd = ctx->tpEncShd.exchange(0u, std::memory_order_relaxed);
        tpEncCShd = ctx->tpEncCShd.exchange(0u, std::memory_order_relaxed);
        tpEncOvf = ctx->tpEncOvf.exchange(0u, std::memory_order_relaxed);
        tpBPQ = ctx->tpBarPreQ.exchange(0u, std::memory_order_relaxed);
        tpBPI = ctx->tpBarPreI.exchange(0u, std::memory_order_relaxed);
        tpBBW = ctx->tpBarBlitWar.exchange(0u, std::memory_order_relaxed);
        tpBBQ = ctx->tpBarBlitQ.exchange(0u, std::memory_order_relaxed);
        tpBBI = ctx->tpBarBlitI.exchange(0u, std::memory_order_relaxed);
        tpBDQ = ctx->tpBarDispQ.exchange(0u, std::memory_order_relaxed);
        tpBDI = ctx->tpBarDispI.exchange(0u, std::memory_order_relaxed);
        tpBRQ = ctx->tpBarRenQ.exchange(0u, std::memory_order_relaxed);
        tpBRV = ctx->tpBarRenV.exchange(0u, std::memory_order_relaxed);
        tpBRE = ctx->tpBarRenEv.exchange(0u, std::memory_order_relaxed);
        tpCpyN = ctx->tpCopyCount.exchange(0u, std::memory_order_relaxed);
        tpCpyB = ctx->tpCopyBytes.exchange(0ull, std::memory_order_relaxed);
        tpWfe = ctx->tpWfeCount.exchange(0u, std::memory_order_relaxed);
    }

    auto toMiB = [](uint64_t b) -> double { return static_cast<double>(b) / (1024.0 * 1024.0); };
    char buf[1024];
    int written = std::snprintf(
        buf, sizeof(buf),
        "RewindBox MetalRHI: device %.1f MiB (peak %.1f MiB); "
        "heaps %u (%.1f/%.1f MiB); unified %u (%.1f MiB); "
        "buffers s=%u/%.1f p=%u/%.1f MiB; "
        "textures p=%u/%.1f memoryless=%u (%.1f MiB saved); argBuf=%.1f MiB; "
        "shaders=%u pso=%u (shared=%u archiveHit=%u archiveMiss=%u); draws=%u dropDraw=%u compute=%u present=%u; "
        "trims=%u (%.1f MiB); metal4=%u/%u m4=%llu/%llu m4Fb=%u m4PFb=%u m4SlotW=%llu/%.1f mfx=%u/%u hz=%u; "
        "tboFb=%u/%.1f defRet=%u defRes=%u rset=%u arch=%u/%u r=%u/%u c=%u/%u stg=%u/%u "
        "[tp] gpu=%.1f/%.1f(%u) cs=%u(%.1f/%.1f/%.1f/%.1f/%.1f) "
        "enc=%u/%u/%u/%u/%u bar=%u/%u/%u/%u/%u/%u/%u/%u/%u/%u cpy=%u/%lluK wfe=%u",
        toMiB(s.device_current_allocated_bytes),
        toMiB(s.peak_allocated_bytes),
        s.heaps_count, toMiB(s.heaps_used_bytes), toMiB(s.heaps_bytes),
        s.unified_nocopy_count, toMiB(s.unified_nocopy_bytes),
        s.shared_buffers_count, toMiB(s.shared_buffers_bytes),
        s.private_buffers_count, toMiB(s.private_buffers_bytes),
        s.textures_private_count, toMiB(s.textures_private_bytes),
        s.textures_memoryless_count, toMiB(s.textures_memoryless_virtual_bytes),
        toMiB(s.argument_buffers_bytes),
        s.shaders_compiled, s.pipelines_compiled, s.pipelines_shared,
        s.binary_archive_hits, s.binary_archive_misses,
        s.draw_calls, dropDraw, s.compute_dispatches, s.presents_count,
        s.trim_passes, toMiB(s.trim_reclaimed_bytes),
        m4, m4Queue,
        static_cast<unsigned long long>(m4Commits),
        static_cast<unsigned long long>(m4Barriers),
        m4Fb,
        m4PFb,
        static_cast<unsigned long long>(m4SlotWaits),
        static_cast<double>(m4SlotWaitUs) / 1000.0,
        mfx, mfxLive, hz,
        tboFbCount, toMiB(tboFbBytes), defRet, defRes, rsetCnt,
        archShards, archKeys, rArchHit, rArchMiss, cArchHit, cArchMiss, stgHit, stgMiss,
        static_cast<double>(tpGpuUs) / 1000.0,
        static_cast<double>(tpGpuMaxUs) / 1000.0,
        tpGpuN,
        tpCsN,
        static_cast<double>(tpCsLock) / 1000.0,
        static_cast<double>(tpCsEnd) / 1000.0,
        static_cast<double>(tpCsRset) / 1000.0,
        static_cast<double>(tpCsRet) / 1000.0,
        static_cast<double>(tpCsQ4) / 1000.0,
        tpEncRp, tpEncCe, tpEncShd, tpEncCShd, tpEncOvf,
        tpBPQ, tpBPI, tpBBW, tpBBQ, tpBBI, tpBDQ, tpBDI, tpBRQ, tpBRV, tpBRE,
        tpCpyN, static_cast<unsigned long long>(tpCpyB / 1024ull), tpWfe);

    if (written < 0) return -1;
    if (output && capacity > 0) {
        size_t copyLen = std::min(static_cast<size_t>(written), static_cast<size_t>(capacity - 1));
        std::memcpy(output, buf, copyLen);
        output[copyLen] = '\0';
    }
    return written;
}

} // extern "C"
