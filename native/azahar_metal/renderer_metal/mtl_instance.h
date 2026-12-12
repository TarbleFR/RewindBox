// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#pragma once

#include <array>
#include <functional>
#include <mutex>
#include <string>

#include "video_core/custom_textures/custom_format.h"
#include "video_core/rasterizer_cache/pixel_format.h"
#include "video_core/renderer_metal/mtl_common.h"

namespace Frontend {
class EmuWindow;
}

namespace Metal {

class Instance {
public:
    explicit Instance(Frontend::EmuWindow& window);
    ~Instance();

    Instance(const Instance&) = delete;
    Instance& operator=(const Instance&) = delete;

#ifdef __OBJC__
    id<MTLDevice> GetDevice() const noexcept { return device; }
    id<MTLCommandQueue> GetCommandQueue() const noexcept { return command_queue; }
    id<MTLLibrary> GetDefaultLibrary() const noexcept { return default_library; }
#endif

    const std::string& GetDeviceName() const noexcept { return device_name; }
    const std::string& GetGPUFamilyName() const noexcept { return gpu_family_name; }

    bool SupportsFramebufferFetch() const noexcept { return supports_fb_fetch; }
    bool SupportsMemorylessTargets() const noexcept { return supports_memoryless; }
    bool SupportsBinaryArchives() const noexcept { return supports_binary_archives; }
    bool SupportsMetalFXSpatial() const noexcept { return supports_metalfx_spatial; }
    bool SupportsNative16BitFormats() const noexcept { return supports_native_16bit; }
    bool SupportsDepth16() const noexcept { return supports_depth16; }

    u32 UniformMinAlignment() const noexcept { return uniform_alignment; }
    u32 GetMinVertexStrideAlignment() const noexcept { return 4; }
    u32 MaxTextureSize() const noexcept { return max_texture_size; }

    const FormatTraits& GetTraits(VideoCore::PixelFormat pixel_format) const noexcept;
    const FormatTraits& GetTraits(VideoCore::CustomPixelFormat pixel_format) const noexcept;

    LiveMetrics& Metrics() const noexcept { return metrics; }

    using DiagnosticCallback = std::function<void(const char*, const std::string&)>;
    void SetDiagnosticCallback(DiagnosticCallback cb) const {
        std::scoped_lock lock{diag_mutex};
        diag_callback = std::move(cb);
    }
    void EmitDiagnostic(const char* tag, const std::string& message) const {
        DiagnosticCallback cb;
        {
            std::scoped_lock lock{diag_mutex};
            cb = diag_callback;
        }
        if (cb) {
            cb(tag, message);
        }
    }

private:
    void InitFormatTable();
    void LoadDefaultShaderLibrary();

#ifdef __OBJC__
    id<MTLDevice> device{nil};
    id<MTLCommandQueue> command_queue{nil};
    id<MTLLibrary> default_library{nil};
#else
    void* device{nullptr};
    void* command_queue{nullptr};
    void* default_library{nullptr};
#endif

    std::string device_name;
    std::string gpu_family_name;
    bool supports_fb_fetch{true};
    bool supports_memoryless{true};
    bool supports_binary_archives{true};
    bool supports_metalfx_spatial{false};
    bool supports_native_16bit{true};
    bool supports_depth16{true};
    u32 uniform_alignment{256};
    u32 max_texture_size{16384};

    std::array<FormatTraits, VideoCore::PIXEL_FORMAT_COUNT> format_table{};
    std::array<FormatTraits, 16> custom_format_table{};
    mutable LiveMetrics metrics{};
    mutable std::mutex diag_mutex;
    mutable DiagnosticCallback diag_callback;
};

static_assert(sizeof(Instance) < 4096, "Metal::Instance size unexpectedly large");

} // namespace Metal
