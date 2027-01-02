// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// Direct PICA200 -> Metal Shading Language (MSL 3.0) fragment shader generator.
// Preserves Apple Silicon Early-Z/HSR on standard Z-buffer draws and uses native
// Apple Silicon Framebuffer Fetch [[color(0)]] for LogicOp and Min/Max blend emulation.

#pragma once

#include <string>

#include "video_core/shader/generator/pica_fs_config.h"

namespace Metal::ShaderGen {

namespace MetalFSFlag {
constexpr u8 None = 0u;
constexpr u8 Shadow2DUnshadowed = 1u << 0;
constexpr u8 LodFreeTex0 = 1u << 1;
constexpr u8 LodFreeTex1 = 1u << 2;
constexpr u8 LodFreeTex2 = 1u << 3;
constexpr u8 Tex0FbFetch = 1u << 4;
} // namespace MetalFSFlag

struct GeneratedFragmentMSL {
    std::string source;
    bool writes_depth{false};
    bool uses_framebuffer_fetch{false};
    bool is_shadow_rendering{false};
    bool alpha_test_never{false};
    bool depth_only_noop{false};
    bool gas_mode{false};
    bool uses_lighting{false};
    /// Bitmask of texture units actually referenced by this shader:
    /// bit 0 = tex0, bit 1 = tex1, bit 2 = tex2, bit 3 = proctex(tex3), bit 4 = custom normal.
    u8 used_tex_mask{0x07};
};

GeneratedFragmentMSL GenerateFragmentShaderMSL(const Pica::Shader::FSConfig& config,
                                               const Pica::Shader::UserConfig& user,
                                               const Pica::Shader::Profile& profile,
                                               u8 metal_fs_flags = MetalFSFlag::None);

/// Generates a self-contained MSL library (`fused_fbf_post_vert` + `fused_fbf_post_frag`)
/// fusing `count` consecutive pure fullscreen Tex0FbFetch post-processing draws into one
/// single fullscreen triangle pass with bit-exact UNORM8 quantization between links.
std::string GenerateFusedFbfPostMSL(const Pica::Shader::FSConfig* configs, u32 count);

} // namespace Metal::ShaderGen
