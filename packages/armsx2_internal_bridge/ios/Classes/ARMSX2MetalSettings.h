// SPDX-License-Identifier: GPL-3.0-or-later
// Typed whitelist of all ARMSX2 Metal / Vulkan / GS graphics parameters
// persisted in [EmuCore/GS] of PCSX2.ini (and per-game INIs). Every key is
// verified against pinned ARMSX2 iOSv2.7.0 (pcsx2/Pcsx2Config.cpp).
#pragma once
#ifdef __cplusplus
#include <array>
#include <cmath>
#include <cstdlib>
#include <string>
#include <string_view>

enum class NeoARMSX2SettingType : int {
  Bool = 0,
  Int = 1,
  Float = 2,
  String = 3,
};

struct NeoARMSX2MetalSettingSpec {
  const char* key;
  NeoARMSX2SettingType type;
  bool boot_only;
  double min_value;
  double max_value;
  int default_int;
  float default_float;
  const char* default_str;
};

inline constexpr int kNeoARMSX2RendererSoftware = 13;
inline constexpr int kNeoARMSX2RendererVulkan = 14;
inline constexpr int kNeoARMSX2RendererMetal = 17;

inline constexpr std::array<NeoARMSX2MetalSettingSpec, 60> kNeoARMSX2MetalSettings = {{
  // Renderer & Frame Pacing
  {"Renderer", NeoARMSX2SettingType::Int, true, 13, 17, kNeoARMSX2RendererMetal, 0.0f, nullptr},
  {"GSSplitChoice", NeoARMSX2SettingType::Int, true, 0, 2, 0, 0.0f, nullptr},
  {"SynchronousMTGS", NeoARMSX2SettingType::Bool, true, 0, 1, 0, 0.0f, nullptr},
  {"VsyncEnable", NeoARMSX2SettingType::Bool, true, 0, 1, 0, 0.0f, nullptr},
  {"DisableMailboxPresentation", NeoARMSX2SettingType::Bool, true, 0, 1, 0, 0.0f, nullptr},
  {"VsyncQueueSize", NeoARMSX2SettingType::Int, false, 0, 16, 2, 0.0f, nullptr},
  {"SkipDuplicateFrames", NeoARMSX2SettingType::Bool, false, 0, 1, 1, 0.0f, nullptr},
  {"SyncToHostRefreshRate", NeoARMSX2SettingType::Bool, false, 0, 1, 0, 0.0f, nullptr},

  // Resolution & Upscaling (MetalFX / FSR1 / SGSR / RAISR)
  {"upscale_multiplier", NeoARMSX2SettingType::Float, false, 0.25, 8.0, 0, 1.0f, nullptr},
  {"ExtendedUpscalingMultipliers", NeoARMSX2SettingType::Bool, false, 0, 1, 0, 0.0f, nullptr},
  {"Upscaler", NeoARMSX2SettingType::Int, false, 0, 4, 0, 0.0f, nullptr},
  {"MetalFXQuality", NeoARMSX2SettingType::Int, false, 0, 2, 1, 0.0f, nullptr},
  {"TextureUpscale", NeoARMSX2SettingType::Int, false, 0, 2, 0, 0.0f, nullptr},
  {"IntegerScaling", NeoARMSX2SettingType::Bool, false, 0, 1, 0, 0.0f, nullptr},
  {"TrimUpscaledEdges", NeoARMSX2SettingType::Bool, false, 0, 1, 0, 0.0f, nullptr},

  // Texture Filtering & Post-Processing
  {"filter", NeoARMSX2SettingType::Int, false, 0, 3, 2, 0.0f, nullptr},
  {"TriFilter", NeoARMSX2SettingType::Int, false, -1, 2, -1, 0.0f, nullptr},
  {"MaxAnisotropy", NeoARMSX2SettingType::Int, false, 0, 16, 0, 0.0f, nullptr},
  {"hw_mipmap", NeoARMSX2SettingType::Bool, false, 0, 1, 1, 0.0f, nullptr},
  {"fxaa", NeoARMSX2SettingType::Bool, false, 0, 1, 0, 0.0f, nullptr},
  {"CASMode", NeoARMSX2SettingType::Int, false, 0, 2, 0, 0.0f, nullptr},
  {"CASSharpness", NeoARMSX2SettingType::Int, false, 0, 100, 50, 0.0f, nullptr},
  {"FSRSharpness", NeoARMSX2SettingType::Int, false, 0, 100, 50, 0.0f, nullptr},
  {"SGSRSharpness", NeoARMSX2SettingType::Int, false, 0, 100, 50, 0.0f, nullptr},
  {"TVShader", NeoARMSX2SettingType::Int, false, 0, 7, 0, 0.0f, nullptr},

  // Metal / Vulkan Hardware Pipeline & Accuracy
  {"accurate_blending_unit", NeoARMSX2SettingType::Int, false, 0, 5, 1, 0.0f, nullptr},
  {"dithering_ps2", NeoARMSX2SettingType::Int, false, 0, 2, 2, 0.0f, nullptr},
  {"HWAccurateAlphaTest", NeoARMSX2SettingType::Bool, false, 0, 1, 0, 0.0f, nullptr},
  {"HWAA1", NeoARMSX2SettingType::Bool, false, 0, 1, 0, 0.0f, nullptr},
  {"HWDownloadMode", NeoARMSX2SettingType::Int, false, 0, 5, 0, 0.0f, nullptr},
  {"texture_preloading", NeoARMSX2SettingType::Int, false, 0, 2, 2, 0.0f, nullptr},
  {"HWSpinGPUForReadbacks", NeoARMSX2SettingType::Bool, false, 0, 1, 0, 0.0f, nullptr},
  {"HWSpinCPUForReadbacks", NeoARMSX2SettingType::Bool, false, 0, 1, 0, 0.0f, nullptr},
  {"DisableShaderCache", NeoARMSX2SettingType::Bool, true, 0, 1, 0, 0.0f, nullptr},
  {"PrecompilePipelines", NeoARMSX2SettingType::Bool, true, 0, 1, 0, 0.0f, nullptr},
  {"DisableFramebufferFetch", NeoARMSX2SettingType::Bool, true, 0, 1, 0, 0.0f, nullptr},
  {"CoalesceRenderPasses", NeoARMSX2SettingType::Bool, true, 0, 1, 0, 0.0f, nullptr},
  {"DisableVertexShaderExpand", NeoARMSX2SettingType::Bool, true, 0, 1, 0, 0.0f, nullptr},
  {"HWROV", NeoARMSX2SettingType::Bool, true, 0, 1, 0, 0.0f, nullptr},
  {"HWROVBarriersVK", NeoARMSX2SettingType::Bool, true, 0, 1, 0, 0.0f, nullptr},
  {"OverrideTextureBarriers", NeoARMSX2SettingType::Int, true, -1, 1, -1, 0.0f, nullptr},
  {"DepthFeedbackMode", NeoARMSX2SettingType::Int, true, 0, 3, 1, 0.0f, nullptr},

  // Display, Aspect Ratio & PCRTC
  {"AspectRatio", NeoARMSX2SettingType::String, false, 0, 0, 0, 0.0f, "Auto 4:3/3:2"},
  {"FMVAspectRatioSwitch", NeoARMSX2SettingType::String, false, 0, 0, 0, 0.0f, "Off"},
  {"DisplayRotation", NeoARMSX2SettingType::String, false, 0, 0, 0, 0.0f, "0"},
  {"deinterlace_mode", NeoARMSX2SettingType::Int, false, 0, 9, 0, 0.0f, nullptr},
  {"linear_present_mode", NeoARMSX2SettingType::Int, false, 0, 2, 1, 0.0f, nullptr},
  {"pcrtc_offsets", NeoARMSX2SettingType::Bool, false, 0, 1, 0, 0.0f, nullptr},
  {"pcrtc_overscan", NeoARMSX2SettingType::Bool, false, 0, 1, 0, 0.0f, nullptr},
  {"pcrtc_antiblur", NeoARMSX2SettingType::Bool, false, 0, 1, 1, 0.0f, nullptr},
  {"disable_interlace_offset", NeoARMSX2SettingType::Bool, false, 0, 1, 0, 0.0f, nullptr},
  {"movie_comb_deinterlace", NeoARMSX2SettingType::Bool, false, 0, 1, 0, 0.0f, nullptr},

  // Shade Boost
  {"ShadeBoost", NeoARMSX2SettingType::Bool, false, 0, 1, 0, 0.0f, nullptr},
  {"ShadeBoost_Brightness", NeoARMSX2SettingType::Int, false, 1, 100, 50, 0.0f, nullptr},
  {"ShadeBoost_Contrast", NeoARMSX2SettingType::Int, false, 1, 100, 50, 0.0f, nullptr},
  {"ShadeBoost_Saturation", NeoARMSX2SettingType::Int, false, 1, 100, 50, 0.0f, nullptr},
  {"ShadeBoost_Gamma", NeoARMSX2SettingType::Int, false, 1, 100, 50, 0.0f, nullptr},

  // Advanced Upscaling Fixes (numeric / enum UserHacks)
  {"UserHacks_HalfPixelOffset", NeoARMSX2SettingType::Int, false, 0, 5, 0, 0.0f, nullptr},
  {"UserHacks_round_sprite_offset", NeoARMSX2SettingType::Int, false, 0, 2, 0, 0.0f, nullptr},
  {"UserHacks_TextureInsideRt", NeoARMSX2SettingType::Int, false, 0, 2, 0, 0.0f, nullptr},
}};

// Additional advanced UserHacks & Software Renderer keys supported by the same ABI.
inline constexpr std::array<NeoARMSX2MetalSettingSpec, 15> kNeoARMSX2ExtraMetalSettings = {{
  {"UserHacks_Limit24BitDepth", NeoARMSX2SettingType::Int, false, 0, 2, 0, 0.0f, nullptr},
  {"UserHacks_native_scaling", NeoARMSX2SettingType::Int, false, 0, 4, 0, 0.0f, nullptr},
  {"UserHacks_CPUCLUTRender", NeoARMSX2SettingType::Int, false, 0, 2, 0, 0.0f, nullptr},
  {"UserHacks_GPUTargetCLUTMode", NeoARMSX2SettingType::Int, false, 0, 2, 0, 0.0f, nullptr},
  {"UserHacks_BilinearHack", NeoARMSX2SettingType::Int, false, 0, 2, 0, 0.0f, nullptr},
  {"UserHacks_CPUSpriteRenderBW", NeoARMSX2SettingType::Int, false, 0, 10, 0, 0.0f, nullptr},
  {"UserHacks_CPUSpriteRenderLevel", NeoARMSX2SettingType::Int, false, 0, 2, 0, 0.0f, nullptr},
  {"UserHacks_TCOffsetX", NeoARMSX2SettingType::Int, false, -4096, 4096, 0, 0.0f, nullptr},
  {"UserHacks_TCOffsetY", NeoARMSX2SettingType::Int, false, -4096, 4096, 0, 0.0f, nullptr},
  {"UserHacks_SkipDraw_Start", NeoARMSX2SettingType::Int, false, 0, 5000, 0, 0.0f, nullptr},
  {"UserHacks_SkipDraw_End", NeoARMSX2SettingType::Int, false, 0, 5000, 0, 0.0f, nullptr},
  {"UserHacks_AutoFlushLevel", NeoARMSX2SettingType::Int, false, 0, 2, 0, 0.0f, nullptr},
  {"extrathreads", NeoARMSX2SettingType::Int, false, 0, 8, 2, 0.0f, nullptr},
  {"autoflush_sw", NeoARMSX2SettingType::Bool, false, 0, 1, 1, 0.0f, nullptr},
  {"mipmap", NeoARMSX2SettingType::Bool, false, 0, 1, 1, 0.0f, nullptr},
}};

inline const NeoARMSX2MetalSettingSpec* NeoARMSX2FindMetalSetting(std::string_view key) {
  for (const auto& spec : kNeoARMSX2MetalSettings)
    if (key == spec.key) return &spec;
  for (const auto& spec : kNeoARMSX2ExtraMetalSettings)
    if (key == spec.key) return &spec;
  return nullptr;
}

inline bool NeoARMSX2ValidRendererValue(int value) {
  return value == kNeoARMSX2RendererMetal ||
         value == kNeoARMSX2RendererVulkan ||
         value == kNeoARMSX2RendererSoftware;
}

inline bool NeoARMSX2ValidStringChoice(std::string_view key, std::string_view value) {
  if (key == "AspectRatio") {
    return value == "Auto 4:3/3:2" || value == "4:3" || value == "16:9" ||
           value == "10:7" || value == "21:9" || value == "20:9" ||
           value == "19.5:9" || value == "Stretch";
  }
  if (key == "FMVAspectRatioSwitch") {
    return value == "Off" || value == "Auto 4:3/3:2" || value == "4:3" ||
           value == "16:9" || value == "10:7" || value == "21:9" ||
           value == "20:9" || value == "19.5:9";
  }
  if (key == "DisplayRotation") {
    return value == "0" || value == "90" || value == "180" || value == "270";
  }
  return false;
}

inline bool NeoARMSX2ValidateMetalSettingValue(const NeoARMSX2MetalSettingSpec& spec,
                                              std::string_view raw,
                                              int* out_int,
                                              float* out_float,
                                              bool* out_bool,
                                              std::string* out_string) {
  if (raw.empty()) return false;
  switch (spec.type) {
    case NeoARMSX2SettingType::Bool: {
      if (raw == "1" || raw == "true" || raw == "TRUE" || raw == "yes") {
        if (out_bool) *out_bool = true;
        return true;
      }
      if (raw == "0" || raw == "false" || raw == "FALSE" || raw == "no") {
        if (out_bool) *out_bool = false;
        return true;
      }
      return false;
    }
    case NeoARMSX2SettingType::Int: {
      std::string copy(raw);
      char* end = nullptr;
      const long parsed = std::strtol(copy.c_str(), &end, 10);
      if (!end || *end != '\0') return false;
      const int v = static_cast<int>(parsed);
      if (std::string_view(spec.key) == "Renderer") {
        if (!NeoARMSX2ValidRendererValue(v)) return false;
      } else if (std::string_view(spec.key) == "MaxAnisotropy") {
        if (v != 0 && v != 2 && v != 4 && v != 8 && v != 16) return false;
      } else {
        if (v < static_cast<int>(spec.min_value) || v > static_cast<int>(spec.max_value)) return false;
      }
      if (out_int) *out_int = v;
      return true;
    }
    case NeoARMSX2SettingType::Float: {
      std::string copy(raw);
      char* end = nullptr;
      const float v = std::strtof(copy.c_str(), &end);
      if (!end || *end != '\0' || !std::isfinite(v)) return false;
      if (v < static_cast<float>(spec.min_value) || v > static_cast<float>(spec.max_value)) return false;
      if (out_float) *out_float = v;
      return true;
    }
    case NeoARMSX2SettingType::String: {
      if (!NeoARMSX2ValidStringChoice(spec.key, raw)) return false;
      if (out_string) *out_string = std::string(raw);
      return true;
    }
  }
  return false;
}
#endif
