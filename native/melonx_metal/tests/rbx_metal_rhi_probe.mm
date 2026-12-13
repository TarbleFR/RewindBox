// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Stand-alone GPU probe exercising Phase 0-1 of RewindBoxMetalRhi on a real Metal device.

#import <Foundation/Foundation.h>

#include "melonx_metal_rhi.h"

#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

namespace {

struct ReleaseTracker {
    int count = 0;
    void *lastPtr = nullptr;
    uint64_t lastSize = 0;
};

void OnNoCopyRelease(void *user_ctx, void *host_ptr, uint64_t size) {
    auto *tracker = static_cast<ReleaseTracker *>(user_ctx);
    tracker->count++;
    tracker->lastPtr = host_ptr;
    tracker->lastSize = size;
}

} // namespace

int main() {
    if (rbx_metal_abi_version() != RBX_METAL_RHI_ABI_VERSION) {
        std::fprintf(stderr, "ABI mismatch\n");
        return 1;
    }

    rbx_metal_device_t device = 0;
    rbx_metal_caps_t caps{};
    rbx_metal_status_t st = rbx_metal_device_create(nullptr, &device, &caps);
    if (st != RBX_METAL_OK || device == 0) {
        std::fprintf(stderr, "rbx_metal_device_create failed: %d\n", static_cast<int>(st));
        return 2;
    }

    std::printf("Device: %s (appleFamily=%u, unified=%u, nocopy16k=%u, memoryless=%u, residency=%u, page=%u)\n",
                caps.device_name,
                caps.gpu_family_apple,
                caps.has_unified_memory,
                caps.supports_nocopy_16k,
                caps.supports_memoryless_rt,
                caps.supports_residency_sets,
                caps.page_size_bytes);

    // 1. Unaligned pointer must fail closed with RBX_METAL_ERR_ALIGNMENT (when no-copy is supported).
    uint8_t unaligned[64]{};
    rbx_metal_buffer_t badBuf = 0;
    st = rbx_metal_buffer_create_unified_nocopy(
        device, unaligned + 1, caps.page_size_bytes, RBX_METAL_BUF_VERTEX, nullptr, nullptr, &badBuf);
    if (caps.supports_nocopy_16k && st != RBX_METAL_ERR_ALIGNMENT) {
        std::fprintf(stderr, "Expected RBX_METAL_ERR_ALIGNMENT, got %d\n", static_cast<int>(st));
        rbx_metal_device_destroy(device);
        return 3;
    }

    // 2. Unified zero-copy test with page-aligned host allocation and release callback lifetime proof.
    if (caps.supports_nocopy_16k) {
        const uint64_t noCopyBytes = static_cast<uint64_t>(caps.page_size_bytes) * 4ull;
        void *hostPtr = nullptr;
        if (posix_memalign(&hostPtr, caps.page_size_bytes, static_cast<size_t>(noCopyBytes)) != 0 || !hostPtr) {
            std::fprintf(stderr, "posix_memalign failed\n");
            rbx_metal_device_destroy(device);
            return 4;
        }
        std::memset(hostPtr, 0x3A, static_cast<size_t>(noCopyBytes));

        ReleaseTracker tracker{};
        rbx_metal_buffer_t ubuf = 0;
        @autoreleasepool {
            st = rbx_metal_buffer_create_unified_nocopy(
                device, hostPtr, noCopyBytes, RBX_METAL_BUF_UNIFORM, &OnNoCopyRelease, &tracker, &ubuf);
            if (st != RBX_METAL_OK || ubuf == 0) {
                std::fprintf(stderr, "Unified nocopy create failed: %d\n", static_cast<int>(st));
                std::free(hostPtr);
                rbx_metal_device_destroy(device);
                return 5;
            }
            uint32_t magic = 0x5242584Du; // "RBXM"
            st = rbx_metal_buffer_write(device, ubuf, 128, &magic, sizeof(magic));
            assert(st == RBX_METAL_OK);
            uint32_t observedHost = 0;
            std::memcpy(&observedHost, static_cast<uint8_t *>(hostPtr) + 128, sizeof(observedHost));
            assert(observedHost == magic); // Zero-copy proof: write reached host memory directly.
            uint32_t readBack = 0;
            st = rbx_metal_buffer_read(device, ubuf, 128, &readBack, sizeof(readBack));
            assert(st == RBX_METAL_OK && readBack == magic);
            rbx_metal_buffer_destroy(device, ubuf);
        }
        if (tracker.count != 1 || tracker.lastPtr != hostPtr || tracker.lastSize != noCopyBytes) {
            std::fprintf(stderr, "Release callback mismatch: count=%d\n", tracker.count);
            std::free(hostPtr);
            rbx_metal_device_destroy(device);
            return 6;
        }
        std::free(hostPtr);
        std::printf("Unified 16 KiB no-copy + release callback verified.\n");
    }

    // 3. Size-class MTLHeap suballocation + blit copy + texture upload + trim reclamation.
    std::vector<rbx_metal_buffer_t> smallBuffers;
    for (int i = 0; i < 20; ++i) {
        rbx_metal_buffer_t b = 0;
        st = rbx_metal_buffer_create(device, 64ull * 1024ull, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_VERTEX, 1, &b);
        assert(st == RBX_METAL_OK && b != 0);
        smallBuffers.push_back(b);
    }
    uint32_t pattern[4] = {1u, 2u, 3u, 4u};
    uint32_t readback[4] = {};
    assert(rbx_metal_buffer_write(device, smallBuffers[0], 0, pattern, sizeof(pattern)) == RBX_METAL_OK);
    assert(rbx_metal_buffer_copy(device, smallBuffers[0], 0, smallBuffers[1], 64, sizeof(pattern)) == RBX_METAL_OK);
    assert(rbx_metal_buffer_read(device, smallBuffers[1], 64, readback, sizeof(readback)) == RBX_METAL_OK);
    assert(std::memcmp(pattern, readback, sizeof(pattern)) == 0);

    std::vector<rbx_metal_texture_t> smallTextures;
    for (int i = 0; i < 10; ++i) {
        rbx_metal_texture_desc_t tdesc{};
        tdesc.width = 128;
        tdesc.height = 128;
        tdesc.depth_or_layers = 1;
        tdesc.mip_levels = 1;
        tdesc.sample_count = 1;
        tdesc.texture_type = RBX_METAL_TEX_2D;
        tdesc.pixel_format = RBX_METAL_FMT_RGBA8_UNORM;
        tdesc.usage = RBX_METAL_TEX_USAGE_SHADER_READ;
        tdesc.storage_hint = RBX_METAL_STORAGE_PRIVATE;
        tdesc.allow_heap_suballoc = 1;
        rbx_metal_texture_t tex = 0;
        uint32_t eff = 0;
        assert(rbx_metal_texture_create(device, &tdesc, &tex, &eff) == RBX_METAL_OK);
        smallTextures.push_back(tex);
    }
    std::vector<uint8_t> pixels(128u * 128u * 4u, 0x7Fu);
    assert(rbx_metal_texture_upload_2d(device, smallTextures[0], 0, 0, 0, 0, 128, 128, 128 * 4, pixels.data(), pixels.size()) == RBX_METAL_OK);

    // 4. TBDR Memoryless transient render target test (or clean Private fallback).
    rbx_metal_texture_desc_t rtDesc{};
    rtDesc.width = 1280;
    rtDesc.height = 720;
    rtDesc.depth_or_layers = 1;
    rtDesc.mip_levels = 1;
    rtDesc.sample_count = 1;
    rtDesc.texture_type = RBX_METAL_TEX_2D;
    rtDesc.pixel_format = RBX_METAL_FMT_D32_FLOAT;
    rtDesc.usage = RBX_METAL_TEX_USAGE_TRANSIENT_RT;
    rtDesc.storage_hint = RBX_METAL_STORAGE_MEMORYLESS;
    rtDesc.allow_heap_suballoc = 0;
    rbx_metal_texture_t rtTex = 0;
    uint32_t rtEff = 0;
    assert(rbx_metal_texture_create(device, &rtDesc, &rtTex, &rtEff) == RBX_METAL_OK);
    if (caps.supports_memoryless_rt) {
        assert(rtEff == RBX_METAL_STORAGE_MEMORYLESS);
    } else {
        assert(rtEff == RBX_METAL_STORAGE_PRIVATE);
    }

    rbx_metal_memory_stats_t stats{};
    assert(rbx_metal_get_memory_stats(device, &stats) == RBX_METAL_OK);
    assert(stats.heaps_count > 0);
    if (caps.supports_memoryless_rt) {
        assert(stats.textures_memoryless_count == 1 && stats.textures_memoryless_virtual_bytes > 0);
    }

    char summary[512]{};
    int len = rbx_metal_format_memory_summary(device, summary, sizeof(summary));
    assert(len > 0);
    std::printf("Before trim: %s\n", summary);

    for (auto b : smallBuffers) rbx_metal_buffer_destroy(device, b);
    for (auto t : smallTextures) rbx_metal_texture_destroy(device, t);
    rbx_metal_texture_destroy(device, rtTex);

    uint64_t reclaimed = 0;
    assert(rbx_metal_memory_trim(device, 8, &reclaimed) == RBX_METAL_OK);
    assert(reclaimed > 0);
    assert(rbx_metal_get_memory_stats(device, &stats) == RBX_METAL_OK);
    assert(stats.heaps_count == 0);

    rbx_metal_format_memory_summary(device, summary, sizeof(summary));
    std::printf("After trim:  %s\n", summary);

    rbx_metal_device_destroy(device);
    std::printf("Probe PASSED.\n");
    return 0;
}
