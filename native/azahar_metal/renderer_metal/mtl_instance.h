// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#pragma once

#include <array>
#include <atomic>
#include <functional>
#include <mutex>
#include <string>
#include <unordered_map>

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
    id GetCommandQueue4() const noexcept { return queue4; }
    id GetFiQueue4() const noexcept { return fi_queue4; }
    id GetPresentQueue4() const noexcept { return present_queue4; }
    id GetCompiler4() const noexcept { return compiler4; }
    id GetResidencySet() const noexcept { return residency_set; }
    void RegisterAllocation(id allocation) const;
    void UnregisterAllocation(id allocation) const;
    void CommitResidencyIfNeeded() const;
    void AttachLayerResidencySet(CAMetalLayer* layer, bool secondary = false) const;
#endif
    void MaintainResidencySets(bool force = false) const;

    const std::string& GetDeviceName() const noexcept { return device_name; }
    const std::string& GetGPUFamilyName() const noexcept { return gpu_family_name; }

    bool IsMetal4Active() const noexcept { return metal4_active; }
    bool SupportsFramebufferFetch() const noexcept { return supports_fb_fetch; }
    bool SupportsMemorylessTargets() const noexcept { return supports_memoryless; }
    bool SupportsBinaryArchives() const noexcept { return supports_binary_archives; }
    static void EnsureMetalFXLoaded();
    bool SupportsMetalFXSpatial() const noexcept { return supports_metalfx_spatial; }
    bool SupportsMetalFXFrameInterp() const noexcept { return supports_metalfx_fi; }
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
    id queue4{nil};
    id fi_queue4{nil};
    id present_queue4{nil};
    id residency_set{nil};
    id transient_residency_set{nil};
    id compiler4{nil};
    mutable std::array<id, 2> attached_layer_residency_sets{nil, nil};
#else
    void* device{nullptr};
    void* command_queue{nullptr};
    void* default_library{nullptr};
    void* queue4{nullptr};
    void* fi_queue4{nullptr};
    void* present_queue4{nullptr};
    void* residency_set{nullptr};
    void* transient_residency_set{nullptr};
    void* compiler4{nullptr};
    std::array<void*, 2> attached_layer_residency_sets{nullptr, nullptr};
#endif

    std::string device_name;
    std::string gpu_family_name;
    bool metal4_active{false};
    bool supports_fb_fetch{true};
    bool supports_memoryless{true};
    bool supports_binary_archives{true};
    bool supports_metalfx_spatial{false};
    bool supports_metalfx_fi{false};
    bool supports_native_16bit{true};
    bool supports_depth16{true};
    u32 uniform_alignment{256};
    u32 max_texture_size{16384};

    std::array<FormatTraits, VideoCore::PIXEL_FORMAT_COUNT> format_table{};
    std::array<FormatTraits, 16> custom_format_table{};
    mutable LiveMetrics metrics{};
    struct ResidencyEntry {
        u32 rc{0};
        bool in_persistent{false};
        void* alloc{nullptr};
    };
    mutable std::mutex residency_mutex;
    mutable std::unordered_map<const void*, ResidencyEntry> residency_entries;
    mutable std::atomic<bool> transient_add_dirty{false};
    mutable bool transient_rem_dirty{false};
    mutable bool persistent_dirty{false};
    mutable bool persistent_rem_dirty{false};
    mutable u32 transient_count{0};
    mutable u32 pending_removals{0};
    mutable u64 pending_removed_bytes{0};
    mutable u32 maintain_frames{0};
    mutable std::mutex diag_mutex;
    mutable DiagnosticCallback diag_callback;
};

static_assert(sizeof(Instance) < 4096, "Metal::Instance size unexpectedly large");

} // namespace Metal
