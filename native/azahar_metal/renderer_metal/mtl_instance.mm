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
                dispatch_queue_attr_t fb_attr = dispatch_queue_attr_make_with_qos_class(
                    DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
                dispatch_queue_t fbq =
                    dispatch_queue_create("com.rewindbox.azaharmetal.m4fb", fb_attr);
                id<MTL4CommandQueue> q4 = nil;
                if (fbq) {
                    MTL4CommandQueueDescriptor* qdesc = [[MTL4CommandQueueDescriptor alloc] init];
                    qdesc.feedbackQueue = fbq;
                    NSError* q_err = nil;
                    q4 = [device newMTL4CommandQueueWithDescriptor:qdesc error:&q_err];
                    if (!q4) {
                        m4_err = q_err;
                    }
                }
                if (!q4) {
                    q4 = [device newMTL4CommandQueue];
                    fbq = nil;
                }
                if (!q4) {
                    LOG_CRITICAL(Render, "Metal 4: newMTL4CommandQueue returned nil on '{}'",
                                 device_name);
                    EmitDiagnostic("rb-metal", "metal4_init_fail stage=queue");
                }
                id<MTLResidencySet> rset = nil;
                for (NSUInteger cap : {NSUInteger{512}, NSUInteger{256}, NSUInteger{128}}) {
                    MTLResidencySetDescriptor* rdesc = [[MTLResidencySetDescriptor alloc] init];
                    rdesc.initialCapacity = cap;
                    rdesc.label = @"AzaharMetal.ResidencySet";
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
                if (q4 && rset && c4) {
                    [rset commit];
                    [q4 addResidencySet:rset];
                    queue4 = q4;
                    feedback_queue4 = fbq;
                    residency_set = rset;
                    compiler4 = c4;
                    metal4_active = true;
                    metrics.metal4_active.store(true, std::memory_order_relaxed);
                    gpu_family_name += "+Metal4";
                    LOG_INFO(Render, "Apple Metal 4 activated on '{}'", device_name);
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

#if AZAHAR_METAL_HAS_METALFX
        if (@available(iOS 16.0, *)) {
            supports_metalfx_spatial = [MTLFXSpatialScalerDescriptor supportsDevice:device];
        }
#endif

        // Apple Silicon uniform buffer offset alignment is 16 bytes for iOS Apple GPUs,
        // but 256 bytes is universally safe across all Metal GPU families & macOS simulators.
        uniform_alignment = [device supportsFamily:MTLGPUFamilyApple4] ? 16 : 256;
        max_texture_size = 16384;

        InitFormatTable();
        LoadDefaultShaderLibrary();

        LOG_INFO(Render,
                 "Metal native backend initialized: api={} gpu='{}' family={} fb_fetch={} "
                 "memoryless={} binary_archive={} metalfx={} align={}",
                 metal4_active ? "Metal4" : "Metal3", device_name, gpu_family_name,
                 supports_fb_fetch, supports_memoryless, supports_binary_archives,
                 supports_metalfx_spatial, uniform_alignment);
    }
}

Instance::~Instance() {
    @autoreleasepool {
#if RB_HAS_METAL4_SDK
        if (@available(iOS 26.0, *)) {
            if (queue4) {
                id<MTL4CommandQueue> q4 = (id<MTL4CommandQueue>)queue4;
                if (attached_layer_residency_set) {
                    [q4 removeResidencySet:(id<MTLResidencySet>)attached_layer_residency_set];
                }
                if (residency_set) {
                    [q4 removeResidencySet:(id<MTLResidencySet>)residency_set];
                }
            }
            if (residency_set) {
                [(id<MTLResidencySet>)residency_set removeAllAllocations];
            }
        }
#endif
        {
            std::scoped_lock lock{residency_mutex};
            residency_refcounts.clear();
            residency_dirty.store(false, std::memory_order_relaxed);
        }
        attached_layer_residency_set = nil;
        compiler4 = nil;
        residency_set = nil;
        queue4 = nil;
        feedback_queue4 = nil;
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
        u32& rc = residency_refcounts[key];
        ++rc;
        if (rc == 1 && residency_set) {
            [(id<MTLResidencySet>)residency_set addAllocation:(id<MTLAllocation>)allocation];
            residency_dirty.store(true, std::memory_order_release);
        }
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
        auto it = residency_refcounts.find(key);
        if (it == residency_refcounts.end()) {
            return;
        }
        if (it->second > 1) {
            --it->second;
            return;
        }
        residency_refcounts.erase(it);
        if (residency_set) {
            [(id<MTLResidencySet>)residency_set removeAllocation:(id<MTLAllocation>)allocation];
            residency_dirty.store(true, std::memory_order_release);
        }
    }
#else
    (void)allocation;
#endif
}

void Instance::CommitResidencyIfNeeded() const {
    if (!metal4_active || !residency_dirty.load(std::memory_order_acquire)) {
        return;
    }
#if RB_HAS_METAL4_SDK
    if (@available(iOS 26.0, *)) {
        std::scoped_lock lock{residency_mutex};
        if (residency_dirty.load(std::memory_order_relaxed) && residency_set) {
            [(id<MTLResidencySet>)residency_set commit];
            residency_dirty.store(false, std::memory_order_release);
        }
    }
#endif
}

void Instance::AttachLayerResidencySet(CAMetalLayer* layer) const {
    if (!metal4_active || !layer || !queue4) {
        return;
    }
#if RB_HAS_METAL4_SDK
    if (@available(iOS 26.0, *)) {
        id<MTLResidencySet> lrs = layer.residencySet;
        if (!lrs) {
            return;
        }
        std::scoped_lock lock{residency_mutex};
        if (attached_layer_residency_set == lrs) {
            return;
        }
        id<MTL4CommandQueue> q4 = (id<MTL4CommandQueue>)queue4;
        if (attached_layer_residency_set) {
            [q4 removeResidencySet:(id<MTLResidencySet>)attached_layer_residency_set];
        }
        [q4 addResidencySet:lrs];
        attached_layer_residency_set = lrs;
    }
#else
    (void)layer;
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
