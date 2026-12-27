// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#if __has_include(<MetalFX/MetalFX.h>)
#import <MetalFX/MetalFX.h>
#define AZAHAR_METAL_HAS_METALFX 1
#else
#define AZAHAR_METAL_HAS_METALFX 0
#endif

#include <dlfcn.h>

#include "common/logging/log.h"
#include "core/frontend/emu_window.h"
#include "video_core/renderer_metal/mtl_instance.h"

namespace Metal {

namespace {
static void DummyAnchorSymbol() {}
} // namespace

void Instance::EnsureMetalFXLoaded() {
    static std::once_flag once;
    std::call_once(once, [] {
        dlopen("/System/Library/Frameworks/MetalFX.framework/MetalFX", RTLD_LAZY | RTLD_LOCAL);
    });
}

Instance::Instance(Frontend::EmuWindow&) {
    @autoreleasepool {
        device = MTLCreateSystemDefaultDevice();
        if (!device) {
            LOG_CRITICAL(Render, "Metal: MTLCreateSystemDefaultDevice() returned nil");
            return;
        }

        device_name = device.name ? std::string(device.name.UTF8String) : "Apple GPU";

        if (@available(iOS 17.0, *)) {
            if ([device supportsFamily:MTLGPUFamilyApple9]) {
                gpu_family_name = "Apple9";
            } else if ([device supportsFamily:MTLGPUFamilyApple8]) {
                gpu_family_name = "Apple8";
            } else if ([device supportsFamily:MTLGPUFamilyApple7]) {
                gpu_family_name = "Apple7";
            } else if ([device supportsFamily:MTLGPUFamilyApple6]) {
                gpu_family_name = "Apple6";
            } else {
                gpu_family_name = "AppleLegacy";
            }
            supports_fb_fetch = [device supportsFamily:MTLGPUFamilyApple4];
            supports_memoryless = [device supportsFamily:MTLGPUFamilyApple2];
            supports_native_16bit = [device supportsFamily:MTLGPUFamilyApple2];
            supports_depth16 = [device supportsFamily:MTLGPUFamilyApple2];
            supports_binary_archives = YES;
        } else {
            gpu_family_name = "Apple";
            supports_fb_fetch = YES;
            supports_memoryless = YES;
            supports_native_16bit = YES;
            supports_depth16 = YES;
            supports_binary_archives = YES;
        }

#if RB_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            if ([device supportsFamily:MTLGPUFamilyMetal4]) {
                NSError* m4_err = nil;
                id<MTL4CommandQueue> q4 = [device newMTL4CommandQueue];
                if (!q4) {
                    LOG_CRITICAL(Render, "Metal 4: newMTL4CommandQueue returned nil on '{}'",
                                 device_name);
                    EmitDiagnostic("rb-metal", "metal4_init_fail stage=queue");
                }
                id<MTLResidencySet> rset = nil;
                for (NSUInteger cap : {NSUInteger{512}, NSUInteger{256}, NSUInteger{128}}) {
                    MTLResidencySetDescriptor* rdesc = [[MTLResidencySetDescriptor alloc] init];
                    rdesc.initialCapacity = cap;
                    rdesc.label = @"AzaharMetal.PersistentResidencySet";
                    NSError* rset_err = nil;
                    rset = [device newResidencySetWithDescriptor:rdesc error:&rset_err];
                    if (rset) {
                        break;
                    }
                    m4_err = rset_err;
                }
                if (!rset) {
                    LOG_CRITICAL(Render, "Metal 4: newResidencySetWithDescriptor failed: {}",
                                 m4_err ? m4_err.localizedDescription.UTF8String : "nil");
                    EmitDiagnostic("rb-metal", "metal4_init_fail stage=residency_set");
                }
                id<MTLResidencySet> tset = nil;
                if (rset) {
                    MTLResidencySetDescriptor* tdesc = [[MTLResidencySetDescriptor alloc] init];
                    tdesc.initialCapacity = 128;
                    tdesc.label = @"AzaharMetal.TransientResidencySet";
                    NSError* tset_err = nil;
                    tset = [device newResidencySetWithDescriptor:tdesc error:&tset_err];
                    if (!tset) {
                        m4_err = tset_err;
                        LOG_CRITICAL(Render,
                                     "Metal 4: transient newResidencySetWithDescriptor failed: {}",
                                     tset_err ? tset_err.localizedDescription.UTF8String : "nil");
                        EmitDiagnostic("rb-metal", "metal4_init_fail stage=transient_residency_set");
                    }
                }
                MTL4CompilerDescriptor* cdesc = [[MTL4CompilerDescriptor alloc] init];
                cdesc.label = @"AzaharMetal.BaseCompiler4";
                NSError* comp_err = nil;
                id<MTL4Compiler> c4 =
                    [device newCompilerWithDescriptor:cdesc error:&comp_err];
                if (!c4) {
                    m4_err = comp_err;
                    LOG_CRITICAL(Render, "Metal 4: newCompilerWithDescriptor failed: {}",
                                 comp_err ? comp_err.localizedDescription.UTF8String : "nil");
                    EmitDiagnostic("rb-metal", "metal4_init_fail stage=compiler");
                }
                if (q4 && rset && tset && c4) {
                    [rset commit];
                    [tset commit];
                    [q4 addResidencySet:rset];
                    [q4 addResidencySet:tset];
                    // Dedicated Metal 4 presentation queue (plain newMTL4CommandQueue, never a
                    // custom feedbackQueue) so 120 Hz ProMotion FI presentation runs off-thread
                    // without stalling 3DS offscreen rendering on q4 behind waitForDrawable.
                    id<MTL4CommandQueue> pq4 = [device newMTL4CommandQueue];
                    if (pq4) {
                        [pq4 addResidencySet:rset];
                        [pq4 addResidencySet:tset];
                        present_queue4 = pq4;
                    }
                    // Dedicated Metal 4 compute + MetalFX Frame Interpolation queue so optical
                    // flow and MTL4FXFrameInterpolator overlap with the next 3DS frame on q4
                    // instead of extending gpu_3ds or stalling LimitFramesInFlight.
                    id<MTL4CommandQueue> fq4 = [device newMTL4CommandQueue];
                    if (fq4) {
                        [fq4 addResidencySet:rset];
                        [fq4 addResidencySet:tset];
                        fi_queue4 = fq4;
                    }
                    queue4 = q4;
                    residency_set = rset;
                    transient_residency_set = tset;
                    compiler4 = c4;
                    metal4_active = true;
                    metrics.metal4_active.store(true, std::memory_order_relaxed);
                    gpu_family_name += "+Metal4";
                    LOG_INFO(Render,
                             "Apple Metal 4 activated on '{}' (fi_queue4={}, present_queue4={})",
                             device_name, fi_queue4 != nil, present_queue4 != nil);
                } else {
                    LOG_WARNING(Render,
                                "Metal 4 supported but initialization fell back to Metal 3 ({})",
                                m4_err ? m4_err.localizedDescription.UTF8String : "nil");
                }
            }
        }
#endif

        if (!metal4_active) {
            command_queue = [device newCommandQueue];
            command_queue.label = @"AzaharMetal.MainQueue";
        }

        EnsureMetalFXLoaded();
        {
            Class spatialCls = NSClassFromString(@"MTLFXSpatialScalerDescriptor");
            if (spatialCls && [spatialCls respondsToSelector:@selector(supportsDevice:)]) {
                supports_metalfx_spatial = [spatialCls supportsDevice:device] != NO;
            }
            if (@available(iOS 26.0, *)) {
                Class fiCls = NSClassFromString(@"MTLFXFrameInterpolatorDescriptor");
                if (fiCls && [fiCls respondsToSelector:@selector(supportsDevice:)]) {
                    supports_metalfx_fi = [fiCls supportsDevice:device] != NO;
                }
            }
        }

        // Apple Silicon uniform buffer offset alignment is 16 bytes for iOS Apple GPUs,
        // but 256 bytes is universally safe across all Metal GPU families & macOS simulators.
        uniform_alignment = [device supportsFamily:MTLGPUFamilyApple4] ? 16 : 256;
        max_texture_size = 16384;

        InitFormatTable();
        LoadDefaultShaderLibrary();

        LOG_INFO(Render,
                 "Metal native backend initialized: api={} gpu='{}' family={} fb_fetch={} "
                 "memoryless={} binary_archive={} metalfx={} fi={} align={}",
                 metal4_active ? "Metal4" : "Metal3", device_name, gpu_family_name,
                 supports_fb_fetch, supports_memoryless, supports_binary_archives,
                 supports_metalfx_spatial, supports_metalfx_fi, uniform_alignment);
    }
}

Instance::~Instance() {
    @autoreleasepool {
#if RB_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            if (queue4) {
                id<MTL4CommandQueue> q4 = (id<MTL4CommandQueue>)queue4;
                id lrs0 = attached_layer_residency_sets[0];
                id lrs1 = attached_layer_residency_sets[1];
                if (lrs0) {
                    [q4 removeResidencySet:(id<MTLResidencySet>)lrs0];
                }
                if (lrs1 && lrs1 != lrs0) {
                    [q4 removeResidencySet:(id<MTLResidencySet>)lrs1];
                }
                if (residency_set) {
                    [q4 removeResidencySet:(id<MTLResidencySet>)residency_set];
                }
                if (transient_residency_set) {
                    [q4 removeResidencySet:(id<MTLResidencySet>)transient_residency_set];
                }
            }
            if (fi_queue4) {
                id<MTL4CommandQueue> fq4 = (id<MTL4CommandQueue>)fi_queue4;
                if (residency_set) {
                    [fq4 removeResidencySet:(id<MTLResidencySet>)residency_set];
                }
                if (transient_residency_set) {
                    [fq4 removeResidencySet:(id<MTLResidencySet>)transient_residency_set];
                }
            }
            if (present_queue4) {
                id<MTL4CommandQueue> pq4 = (id<MTL4CommandQueue>)present_queue4;
                id lrs0 = attached_layer_residency_sets[0];
                if (lrs0) {
                    [pq4 removeResidencySet:(id<MTLResidencySet>)lrs0];
                }
                if (residency_set) {
                    [pq4 removeResidencySet:(id<MTLResidencySet>)residency_set];
                }
                if (transient_residency_set) {
                    [pq4 removeResidencySet:(id<MTLResidencySet>)transient_residency_set];
                }
            }
            if (transient_residency_set) {
                [(id<MTLResidencySet>)transient_residency_set removeAllAllocations];
            }
            if (residency_set) {
                [(id<MTLResidencySet>)residency_set removeAllAllocations];
            }
        }
#endif
        {
            std::scoped_lock lock{residency_mutex};
            for (auto& [_, entry] : residency_entries) {
                if (entry.alloc) {
                    id owned = (__bridge_transfer id)entry.alloc;
                    entry.alloc = nullptr;
                    (void)owned;
                }
            }
            residency_entries.clear();
            transient_add_dirty.store(false, std::memory_order_relaxed);
            transient_rem_dirty = false;
            persistent_dirty = false;
            persistent_rem_dirty = false;
            transient_count = 0;
            pending_removals = 0;
            pending_removed_bytes = 0;
            attached_layer_residency_sets = {nil, nil};
        }
        compiler4 = nil;
        transient_residency_set = nil;
        residency_set = nil;
        present_queue4 = nil;
        fi_queue4 = nil;
        queue4 = nil;
        default_library = nil;
        command_queue = nil;
        device = nil;
    }
}

void Instance::RegisterAllocation(id allocation) const {
    if (!metal4_active || !allocation) {
        return;
    }
#if RB_HAS_METAL4_SDK
    if (@available(iOS 26.0, *)) {
        const void* key = (__bridge const void*)allocation;
        std::scoped_lock lock{residency_mutex};
        auto it = residency_entries.find(key);
        if (it != residency_entries.end()) {
            ++it->second.rc;
            return;
        }
        if (!transient_residency_set) {
            return;
        }
        ResidencyEntry entry{};
        entry.rc = 1;
        entry.in_persistent = false;
        entry.alloc = (__bridge_retained void*)allocation;
        residency_entries.emplace(key, entry);
        [(id<MTLResidencySet>)transient_residency_set addAllocation:(id<MTLAllocation>)allocation];
        ++transient_count;
        transient_add_dirty.store(true, std::memory_order_release);
        metrics.residency_adds.fetch_add(1, std::memory_order_relaxed);
    }
#else
    (void)allocation;
#endif
}

void Instance::UnregisterAllocation(id allocation) const {
    if (!metal4_active || !allocation) {
        return;
    }
#if RB_HAS_METAL4_SDK
    if (@available(iOS 26.0, *)) {
        const void* key = (__bridge const void*)allocation;
        std::scoped_lock lock{residency_mutex};
        auto it = residency_entries.find(key);
        if (it == residency_entries.end()) {
            return;
        }
        if (it->second.rc > 1) {
            --it->second.rc;
            return;
        }
        const bool in_pers = it->second.in_persistent;
        id owned = (__bridge_transfer id)it->second.alloc;
        residency_entries.erase(it);
        if (!in_pers && transient_count > 0) {
            --transient_count;
        }
        if (owned) {
            const u64 sz = static_cast<u64>([(id<MTLAllocation>)owned allocatedSize]);
            if (in_pers && residency_set) {
                [(id<MTLResidencySet>)residency_set removeAllocation:(id<MTLAllocation>)owned];
                persistent_rem_dirty = true;
            } else if (!in_pers && transient_residency_set) {
                [(id<MTLResidencySet>)transient_residency_set
                    removeAllocation:(id<MTLAllocation>)owned];
                transient_rem_dirty = true;
            }
            pending_removed_bytes += sz;
            ++pending_removals;
            metrics.residency_removes.fetch_add(1, std::memory_order_relaxed);
        }
        // Removals are batched in MaintainResidencySets() so hot-path CommitSlot4 never stalls
        // on a multi-millisecond persistent MTLResidencySet commit.
    }
#else
    (void)allocation;
#endif
}

void Instance::CommitResidencyIfNeeded() const {
    if (!metal4_active || !transient_add_dirty.load(std::memory_order_acquire)) {
        return;
    }
#if RB_HAS_METAL4_SDK
    if (@available(iOS 26.0, *)) {
        std::scoped_lock lock{residency_mutex};
        if (transient_add_dirty.load(std::memory_order_relaxed) && transient_residency_set) {
            [(id<MTLResidencySet>)transient_residency_set commit];
            metrics.flush_residency_commits.fetch_add(1, std::memory_order_relaxed);
            transient_add_dirty.store(false, std::memory_order_release);
            transient_rem_dirty = false;
        }
    }
#endif
}

void Instance::MaintainResidencySets(bool force) const {
    if (!metal4_active) {
        return;
    }
#if RB_HAS_METAL4_SDK
    if (@available(iOS 26.0, *)) {
        std::scoped_lock lock{residency_mutex};
        ++maintain_frames;
        constexpr u64 kRemovalByteThreshold = 16ULL * 1024ULL * 1024ULL;
        constexpr u32 kRemovalCountThreshold = 64u;
        constexpr u32 kTransientPromoteThreshold = 128u;
        const bool periodic = (maintain_frames % 120u) == 0u;
        const bool need_promote =
            (force || transient_count >= kTransientPromoteThreshold || periodic) &&
            transient_count > 0u;
        const bool need_flush_rem = force || pending_removed_bytes >= kRemovalByteThreshold ||
                                    pending_removals >= kRemovalCountThreshold || periodic;

        if (!need_promote && !persistent_dirty &&
            !transient_add_dirty.load(std::memory_order_relaxed) &&
            !(need_flush_rem && (persistent_rem_dirty || transient_rem_dirty))) {
            return;
        }

        if (need_promote && residency_set && transient_residency_set) {
            id<MTLResidencySet> pset = (id<MTLResidencySet>)residency_set;
            id<MTLResidencySet> tset = (id<MTLResidencySet>)transient_residency_set;
            for (auto& [_, entry] : residency_entries) {
                if (!entry.in_persistent && entry.alloc) {
                    id<MTLAllocation> alloc = (__bridge id<MTLAllocation>)entry.alloc;
                    [pset addAllocation:alloc];
                    [tset removeAllocation:alloc];
                    entry.in_persistent = true;
                    persistent_dirty = true;
                    transient_rem_dirty = true;
                }
            }
            transient_count = 0;
        }

        // Always commit the persistent set BEFORE the transient set so promoted allocations are
        // never absent from both sets on the GPU queue.
        if (residency_set && (persistent_dirty || (persistent_rem_dirty && need_flush_rem))) {
            [(id<MTLResidencySet>)residency_set commit];
            metrics.flush_residency_commits.fetch_add(1, std::memory_order_relaxed);
            persistent_dirty = false;
            persistent_rem_dirty = false;
        }
        if (transient_residency_set &&
            (transient_add_dirty.load(std::memory_order_relaxed) ||
             (transient_rem_dirty && need_flush_rem))) {
            [(id<MTLResidencySet>)transient_residency_set commit];
            metrics.flush_residency_commits.fetch_add(1, std::memory_order_relaxed);
            transient_add_dirty.store(false, std::memory_order_release);
            transient_rem_dirty = false;
        }
        if (need_flush_rem) {
            pending_removed_bytes = 0;
            pending_removals = 0;
        }
    }
#else
    (void)force;
#endif
}

void Instance::AttachLayerResidencySet(CAMetalLayer* layer, bool secondary) const {
    if (!metal4_active || !queue4) {
        return;
    }
#if RB_HAS_METAL4_SDK
    if (@available(iOS 26.0, *)) {
        const std::size_t idx = secondary ? 1u : 0u;
        const std::size_t other = secondary ? 0u : 1u;
        id<MTLResidencySet> lrs = layer ? layer.residencySet : nil;
        std::scoped_lock lock{residency_mutex};
        if (attached_layer_residency_sets[idx] == lrs) {
            return;
        }
        id<MTL4CommandQueue> q4 = (id<MTL4CommandQueue>)queue4;
        id prev = attached_layer_residency_sets[idx];
        id other_set = attached_layer_residency_sets[other];
        if (prev && prev != other_set) {
            [q4 removeResidencySet:(id<MTLResidencySet>)prev];
        }
        if (lrs && lrs != other_set) {
            [q4 addResidencySet:lrs];
        }
        if (!secondary && present_queue4) {
            id<MTL4CommandQueue> pq4 = (id<MTL4CommandQueue>)present_queue4;
            if (prev) {
                [pq4 removeResidencySet:(id<MTLResidencySet>)prev];
            }
            if (lrs) {
                [pq4 addResidencySet:lrs];
            }
        }
        attached_layer_residency_sets[idx] = lrs;
    }
#else
    (void)layer;
    (void)secondary;
#endif
}

void Instance::LoadDefaultShaderLibrary() {
    @autoreleasepool {
        NSError* error = nil;
        // Locate default.metallib sitting inside AzaharMetalCore.framework alongside this binary.
        Dl_info dl_info{};
        if (dladdr(reinterpret_cast<const void*>(&DummyAnchorSymbol), &dl_info) != 0 &&
            dl_info.dli_fname != nullptr) {
            NSString* binPath = [NSString stringWithUTF8String:dl_info.dli_fname];
            NSString* fwDir = [binPath stringByDeletingLastPathComponent];
            NSString* metallibPath = [fwDir stringByAppendingPathComponent:@"default.metallib"];
            if ([[NSFileManager defaultManager] fileExistsAtPath:metallibPath]) {
                NSURL* url = [NSURL fileURLWithPath:metallibPath];
                default_library = [device newLibraryWithURL:url error:&error];
                if (default_library) {
                    LOG_INFO(Render, "Metal: loaded default.metallib from {}",
                             metallibPath.UTF8String);
                    return;
                }
                LOG_ERROR(Render, "Metal: failed loading {}: {}", metallibPath.UTF8String,
                          error ? error.localizedDescription.UTF8String : "unknown");
            }
        }

        // Fallback: NSBundle lookup
        NSBundle* bundle = [NSBundle bundleWithIdentifier:@"com.neogamelab.neostation.AzaharMetalCore"];
        if (bundle) {
            default_library = [device newDefaultLibraryWithBundle:bundle error:&error];
            if (default_library) {
                LOG_INFO(Render, "Metal: loaded default.metallib from framework bundle");
                return;
            }
        }

        default_library = [device newDefaultLibrary];
        if (!default_library) {
            LOG_CRITICAL(Render, "Metal: unable to load default.metallib!");
        }
    }
}

void Instance::InitFormatTable() {
    using PF = VideoCore::PixelFormat;
    using CPF = VideoCore::CustomPixelFormat;

    auto set_fmt = [&](PF pf, MTLPixelFormat mtl_fmt, u32 bpp, bool attach, bool storage,
                       bool convert = false) {
        const auto idx = static_cast<std::size_t>(pf);
        if (idx >= format_table.size()) return;
        format_table[idx] = FormatTraits{
            .transfer_support = true,
            .blit_support = true,
            .attachment_support = attach,
            .storage_support = storage,
            .needs_conversion = convert,
            .native_bpp = bpp,
            .native = mtl_fmt,
        };
    };

    // Color & texture formats:
    //  - Render targets / VRAM textures RGBA8 / RGB8 / RGB5A1 / RGB565 / RGBA4 back onto
    //    RGBA8Unorm with convert=true (3DS VRAM RGBA8 is stored in [A, B, G, R] byte order,
    //    so Azahar's UNSWIZZLE_TABLE_CONVERTED / LINEAR_DECODE_TABLE_CONVERTED byte-swap it <->
    //    host [R, G, B, A] and unpack 16/24-bit formats <-> RGBA8).
    //  - Texture-only formats IA8 / RG8 / I8 / A8 / IA4 / I4 / A4 / ETC1 / ETC1A4 are ALWAYS
    //    implicitly decoded to 4-bpp RGBA8 by Azahar's UNSWIZZLE_TABLE, and their entries in
    //    UNSWIZZLE_TABLE_CONVERTED are nullptr! Therefore they MUST use RGBA8Unorm, bpp=4, convert=false.
    set_fmt(PF::RGBA8, MTLPixelFormatRGBA8Unorm, 4, true, true, true);
    set_fmt(PF::RGB8, MTLPixelFormatRGBA8Unorm, 4, true, true, true);
    set_fmt(PF::RGB5A1, MTLPixelFormatRGBA8Unorm, 4, true, true, true);
    set_fmt(PF::RGB565, MTLPixelFormatRGBA8Unorm, 4, true, true, true);
    set_fmt(PF::RGBA4, MTLPixelFormatRGBA8Unorm, 4, true, true, true);
    set_fmt(PF::IA8, MTLPixelFormatRGBA8Unorm, 4, false, true, false);
    set_fmt(PF::RG8, MTLPixelFormatRGBA8Unorm, 4, false, true, false);
    set_fmt(PF::I8, MTLPixelFormatRGBA8Unorm, 4, false, true, false);
    set_fmt(PF::A8, MTLPixelFormatRGBA8Unorm, 4, false, true, false);
    set_fmt(PF::IA4, MTLPixelFormatRGBA8Unorm, 4, false, true, false);
    set_fmt(PF::I4, MTLPixelFormatRGBA8Unorm, 4, false, true, false);
    set_fmt(PF::A4, MTLPixelFormatRGBA8Unorm, 4, false, true, false);
    set_fmt(PF::ETC1, MTLPixelFormatRGBA8Unorm, 4, false, true, false);
    set_fmt(PF::ETC1A4, MTLPixelFormatRGBA8Unorm, 4, false, true, false);

    // Depth & Depth/Stencil formats: iOS Apple GPUs support Depth16Unorm, Depth32Float,
    // and Depth32Float_Stencil8.
    //  - D16: native Depth16Unorm (convert=false), or Depth32Float (convert=true) if unsupported.
    //  - D24: convert=true lets Azahar's texture codec convert 3-byte D24 <-> float32 Depth32Float.
    //  - D24S8: UNSWIZZLE_TABLE_CONVERTED[D24S8] is nullptr; convert=false produces rotated 4-byte
    //    D24S8 which Surface::Upload deinterleaves in-place into the 5-byte-per-pixel staging buffer.
    set_fmt(PF::D16, supports_depth16 ? MTLPixelFormatDepth16Unorm : MTLPixelFormatDepth32Float,
            supports_depth16 ? 2 : 4, true, false, !supports_depth16);
    set_fmt(PF::D24, MTLPixelFormatDepth32Float, 4, true, false, true);
    set_fmt(PF::D24S8, MTLPixelFormatDepth32Float_Stencil8, 5, true, false, false);

    // Custom texture formats (HD texture packs)
    auto set_custom = [&](CPF cpf, MTLPixelFormat mtl_fmt, u32 bpp) {
        const auto idx = static_cast<std::size_t>(cpf);
        if (idx >= custom_format_table.size()) return;
        custom_format_table[idx] = FormatTraits{
            .transfer_support = true,
            .blit_support = true,
            .attachment_support = false,
            .storage_support = false,
            .needs_conversion = false,
            .native_bpp = bpp,
            .native = mtl_fmt,
        };
    };

    set_custom(CPF::RGBA8, MTLPixelFormatRGBA8Unorm, 4);
    set_custom(CPF::ASTC4, MTLPixelFormatASTC_4x4_LDR, 1);
    set_custom(CPF::ASTC6, MTLPixelFormatASTC_6x6_LDR, 1);
    set_custom(CPF::ASTC8, MTLPixelFormatASTC_8x6_LDR, 1);
}

const FormatTraits& Instance::GetTraits(VideoCore::PixelFormat pixel_format) const noexcept {
    static constexpr FormatTraits kInvalidTraits{};
    const auto idx = static_cast<std::size_t>(pixel_format);
    if (idx >= format_table.size()) {
        return kInvalidTraits;
    }
    return format_table[idx];
}

const FormatTraits& Instance::GetTraits(VideoCore::CustomPixelFormat pixel_format) const noexcept {
    static constexpr FormatTraits kInvalidTraits{};
    const auto idx = static_cast<std::size_t>(pixel_format);
    if (idx >= custom_format_table.size()) {
        return kInvalidTraits;
    }
    return custom_format_table[idx];
}

} // namespace Metal
