// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <renderer/frame_host.h>

#include <atomic>
#include <cstdint>
#include <string>
#include <vector>

namespace neo_hinoki {

// Hosts Hinoki's native Metal renderer (and optional Vulkan/MoltenVK fallback)
// directly on the CAMetalLayer owned by RewindBox, without creating any
// SDL_Window or calling SDL_Init(SDL_INIT_VIDEO).
class NeoHinokiFrameHost final : public renderer::FrameHost,
                                 public renderer::VulkanSurfaceProvider {
public:
    NeoHinokiFrameHost() = default;
    ~NeoHinokiFrameHost() override;

    void set_layer(void *ca_metal_layer, uint32_t width, uint32_t height,
                   std::string resources_dir);
    void clear_layer();
    bool has_layer() const;

    // renderer::FrameHost
    renderer::DisplayHandle handle() const override;
    int drawable_width() const override;
    int drawable_height() const override;
    std::vector<std::string> font_dirs() const override;
    const renderer::VulkanSurfaceProvider *vulkan_surface_provider() const override;
    void *metal_layer() const override;

    // renderer::VulkanSurfaceProvider (MoltenVK fallback)
    std::vector<const char *> instance_extensions() const override;
    VkSurfaceKHR create_surface(VkInstance instance) const override;
    void destroy_surface(VkInstance instance, VkSurfaceKHR surface) const override;

private:
    void *layer_ = nullptr; // retained CAMetalLayer* (managed in .mm)
    std::atomic<int> width_{0};
    std::atomic<int> height_{0};
    std::string resources_dir_;
};

} // namespace neo_hinoki
