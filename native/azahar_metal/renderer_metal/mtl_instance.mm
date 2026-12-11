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
        command_queue = [device newCommandQueue];
        command_queue.label = @"AzaharMetal.MainQueue";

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
                 "Metal native backend initialized: gpu='{}' family={} fb_fetch={} memoryless={} "
                 "binary_archive={} metalfx={} align={}",
                 device_name, gpu_family_name, supports_fb_fetch, supports_memoryless,
                 supports_binary_archives, supports_metalfx_spatial, uniform_alignment);
    }
}

Instance::~Instance() {
    @autoreleasepool {
        default_library = nil;
        command_queue = nil;
        device = nil;
    }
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

    // Color formats: Apple Silicon natively accelerates RGBA8Unorm; packed 16-bit formats use
    // RGBA8Unorm on render/transfer targets for exact bit-level PICA channel mapping & shader
    // compatibility, avoiding BGRA channel-order mismatches while remaining fast in TBDR tile SRAM.
    set_fmt(PF::RGBA8, MTLPixelFormatRGBA8Unorm, 4, true, true, false);
    set_fmt(PF::RGB8, MTLPixelFormatRGBA8Unorm, 4, true, true, true);
    set_fmt(PF::RGB5A1, MTLPixelFormatRGBA8Unorm, 4, true, true, true);
    set_fmt(PF::RGB565, MTLPixelFormatRGBA8Unorm, 4, true, true, true);
    set_fmt(PF::RGBA4, MTLPixelFormatRGBA8Unorm, 4, true, true, true);
    set_fmt(PF::IA8, MTLPixelFormatRGBA8Unorm, 4, false, true, true);
    set_fmt(PF::RG8, MTLPixelFormatRG8Unorm, 2, false, true, false);
    set_fmt(PF::I8, MTLPixelFormatR8Unorm, 1, false, true, false);
    set_fmt(PF::A8, MTLPixelFormatR8Unorm, 1, false, true, false);
    set_fmt(PF::IA4, MTLPixelFormatRGBA8Unorm, 4, false, true, true);
    set_fmt(PF::I4, MTLPixelFormatR8Unorm, 1, false, true, true);
    set_fmt(PF::A4, MTLPixelFormatR8Unorm, 1, false, true, true);
    set_fmt(PF::ETC1, MTLPixelFormatRGBA8Unorm, 4, false, true, true);
    set_fmt(PF::ETC1A4, MTLPixelFormatRGBA8Unorm, 4, false, true, true);

    // Depth & Depth/Stencil formats: iOS Apple GPUs support Depth16Unorm and Depth32Float_Stencil8.
    set_fmt(PF::D16, supports_depth16 ? MTLPixelFormatDepth16Unorm : MTLPixelFormatDepth32Float,
            supports_depth16 ? 2 : 4, true, false, false);
    set_fmt(PF::D24, MTLPixelFormatDepth32Float, 4, true, false, true);
    set_fmt(PF::D24S8, MTLPixelFormatDepth32Float_Stencil8, 5, true, false, true);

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
    const auto idx = static_cast<std::size_t>(pixel_format);
    if (idx >= format_table.size()) {
        return format_table[static_cast<std::size_t>(VideoCore::PixelFormat::RGBA8)];
    }
    return format_table[idx];
}

const FormatTraits& Instance::GetTraits(VideoCore::CustomPixelFormat pixel_format) const noexcept {
    const auto idx = static_cast<std::size_t>(pixel_format);
    if (idx >= custom_format_table.size()) {
        return custom_format_table[0];
    }
    return custom_format_table[idx];
}

} // namespace Metal
