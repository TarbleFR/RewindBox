// SPDX-License-Identifier: GPL-2.0-or-later
#import "NeoHinokiFrameHost.h"

#import <Foundation/Foundation.h>
#import <QuartzCore/CAMetalLayer.h>
#import <UIKit/UIKit.h>

#define VK_USE_PLATFORM_METAL_EXT
#include <vulkan/vulkan.h>
#include <vulkan/vulkan_metal.h>

namespace neo_hinoki {

NeoHinokiFrameHost::~NeoHinokiFrameHost() {
    clear_layer();
}

void NeoHinokiFrameHost::set_layer(void *ca_metal_layer, uint32_t width, uint32_t height,
                                   std::string resources_dir) {
    clear_layer();
    if (ca_metal_layer) {
        id obj = (__bridge id)ca_metal_layer;
        if ([obj isKindOfClass:CAMetalLayer.class]) {
            layer_ = (__bridge_retained void *)obj;
        }
    }
    width_.store(static_cast<int>(width), std::memory_order_release);
    height_.store(static_cast<int>(height), std::memory_order_release);
    resources_dir_ = std::move(resources_dir);
}

void NeoHinokiFrameHost::clear_layer() {
    if (layer_) {
        CFRelease(layer_);
        layer_ = nullptr;
    }
    width_.store(0, std::memory_order_release);
    height_.store(0, std::memory_order_release);
}

bool NeoHinokiFrameHost::has_layer() const {
    return layer_ != nullptr;
}

renderer::DisplayHandle NeoHinokiFrameHost::handle() const {
    return renderer::MacOSDisplayHandle{ layer_ };
}

int NeoHinokiFrameHost::drawable_width() const {
    return width_.load(std::memory_order_acquire);
}

int NeoHinokiFrameHost::drawable_height() const {
    return height_.load(std::memory_order_acquire);
}

std::vector<std::string> NeoHinokiFrameHost::font_dirs() const {
    std::vector<std::string> dirs;
    if (!resources_dir_.empty()) {
        std::string bundled = resources_dir_;
        if (bundled.back() != '/')
            bundled += '/';
        dirs.push_back(bundled + "data/fonts/");
    }
    dirs.push_back("/System/Library/Fonts/");
    dirs.push_back("/System/Library/Fonts/Core/");
    dirs.push_back("/System/Library/Fonts/CoreUI/");
    dirs.push_back("/System/Library/Fonts/CoreAddition/");
    return dirs;
}

const renderer::VulkanSurfaceProvider *NeoHinokiFrameHost::vulkan_surface_provider() const {
    return this;
}

void *NeoHinokiFrameHost::metal_layer() const {
    return layer_;
}

std::vector<const char *> NeoHinokiFrameHost::instance_extensions() const {
    return { VK_KHR_SURFACE_EXTENSION_NAME, VK_EXT_METAL_SURFACE_EXTENSION_NAME };
}

VkSurfaceKHR NeoHinokiFrameHost::create_surface(VkInstance instance) const {
    if (!layer_ || !instance)
        return VK_NULL_HANDLE;
    auto fn = reinterpret_cast<PFN_vkCreateMetalSurfaceEXT>(
        vkGetInstanceProcAddr(instance, "vkCreateMetalSurfaceEXT"));
    if (!fn)
        return VK_NULL_HANDLE;
    VkMetalSurfaceCreateInfoEXT info{};
    info.sType = VK_STRUCTURE_TYPE_METAL_SURFACE_CREATE_INFO_EXT;
    info.pLayer = (__bridge CAMetalLayer *)layer_;
    VkSurfaceKHR surface = VK_NULL_HANDLE;
    if (fn(instance, &info, nullptr, &surface) != VK_SUCCESS)
        return VK_NULL_HANDLE;
    return surface;
}

void NeoHinokiFrameHost::destroy_surface(VkInstance instance, VkSurfaceKHR surface) const {
    if (!instance || surface == VK_NULL_HANDLE)
        return;
    auto fn = reinterpret_cast<PFN_vkDestroySurfaceKHR>(
        vkGetInstanceProcAddr(instance, "vkDestroySurfaceKHR"));
    if (fn)
        fn(instance, surface, nullptr);
}

} // namespace neo_hinoki
