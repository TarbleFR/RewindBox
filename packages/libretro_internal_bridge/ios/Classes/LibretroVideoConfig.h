// Portable video presentation configuration shared by LibretroFrontendStore,
// LibretroSession, LibretroFrontendMenu and LibretroMetalPresenter.
// Plain Foundation + C math (no Metal / UIKit) so portable frontend tests can
// import it directly.
#pragma once
#import <Foundation/Foundation.h>

#include <math.h>

NS_ASSUME_NONNULL_BEGIN

/// Built-in display color correction profile applied in linear space before
/// user grading and HDR/EDR transfer.
typedef NS_ENUM(NSInteger, LibretroVideoColorProfile) {
  LibretroVideoColorProfileOff = 0,
  /// Authentic GBA non-backlit TFT LCD matrix + gamma (mGBA / Pokefan531 style).
  LibretroVideoColorProfileGBALcd = 1,
  /// GBA color correction tuned for modern iPhone OLED contrast and luminance.
  LibretroVideoColorProfileGBAOled = 2,
  /// Gentle warm handheld LCD correction (GBC / Game Gear / Neo Geo Pocket).
  LibretroVideoColorProfileHandheldWarm = 3,
};

/// Image enlargement mode when no built-in/Slang shader preset overrides it.
typedef NS_ENUM(NSInteger, LibretroVideoUpscaleMode) {
  /// Standard presenter scaling (follows the Smooth picture toggle).
  LibretroVideoUpscaleModeStandard = 0,
  /// 2D-friendly sharp prescaled bilinear (crisp pixel art without shimmer,
  /// combinable with GBA color correction and HDR/EDR).
  LibretroVideoUpscaleModeSharp2D = 1,
  /// Apple MetalFX Spatial (MTL4FXSpatialScaler on Metal 4 / MTLFXSpatialScaler
  /// on Metal 3), bounded by LibretroMetalFXPolicy.
  LibretroVideoUpscaleModeMetalFX = 2,
  /// Built-in real-time 5x5 directional xBRZ HD 2D pixel-art upscaler (no
  /// external texture packs or shader presets needed; combines with GBA colors,
  /// OLED HDR/EDR and ProMotion Frame Interpolation).
  LibretroVideoUpscaleModeHD2D = 3,
};

/// Opt-in ProMotion Frame Interpolation mode (iOS 26+, OFF by default).
typedef NS_ENUM(NSInteger, LibretroVideoFrameInterpMode) {
  LibretroVideoFrameInterpModeOff = 0,
  /// Prefer MetalFX Frame Interpolator (GPU optical flow + 2D guards), falling
  /// back to VideoToolbox Low-Latency Frame Interpolation when available.
  LibretroVideoFrameInterpModeAuto = 1,
  /// Force MetalFX Frame Interpolator (MTL4FX / MTLFX).
  LibretroVideoFrameInterpModeMetalFX = 2,
  /// Force VideoToolbox Low-Latency Frame Interpolation (iOS 26+).
  LibretroVideoFrameInterpModeVideoToolbox = 3,
};

typedef struct {
  BOOL hdrEnabled;
  LibretroVideoColorProfile colorProfile;
  float gamma;
  float contrast;
  float saturation;
  float hdrPaperWhiteNits;
  float hdrPeakNits;
  LibretroVideoUpscaleMode upscaleMode;
  LibretroVideoFrameInterpMode frameInterpMode;
  NSInteger frameInterpTargetHz;
  BOOL frameInterpFlickerGuard;
  /// GBA (mGBA) target MetalFX Spatial scale factor: 0 = full screen resolution,
  /// 1 = native 1x (no MetalFX scaling), or integer factor {2, 3, 4, 6, 8}.
  NSInteger gbaRenderScale;
} LibretroVideoSettings;

static inline NSInteger LibretroVideoGbaRenderScaleClamp(NSInteger value) {
  switch (value) {
    case 0:
    case 1:
    case 2:
    case 3:
    case 4:
    case 6:
    case 8:
      return value;
    default:
      return 0;
  }
}

static inline float LibretroVideoClampFloat(float value, float minimum, float maximum, float fallback) {
  if (!isfinite(value)) return fallback;
  if (value < minimum) return minimum;
  if (value > maximum) return maximum;
  return value;
}

static inline LibretroVideoSettings LibretroVideoSettingsDefault(void) {
  LibretroVideoSettings settings;
  settings.hdrEnabled = NO;
  settings.colorProfile = LibretroVideoColorProfileOff;
  settings.gamma = 1.0f;
  settings.contrast = 1.0f;
  settings.saturation = 1.0f;
  settings.hdrPaperWhiteNits = 200.0f;
  settings.hdrPeakNits = 1000.0f;
  settings.upscaleMode = LibretroVideoUpscaleModeStandard;
  settings.frameInterpMode = LibretroVideoFrameInterpModeOff;
  settings.frameInterpTargetHz = 120;
  settings.frameInterpFlickerGuard = YES;
  settings.gbaRenderScale = 0;
  return settings;
}

static inline LibretroVideoSettings LibretroVideoSettingsClamp(LibretroVideoSettings s) {
  if (s.colorProfile < LibretroVideoColorProfileOff || s.colorProfile > LibretroVideoColorProfileHandheldWarm) {
    s.colorProfile = LibretroVideoColorProfileOff;
  }
  s.gamma = LibretroVideoClampFloat(s.gamma, 0.70f, 1.50f, 1.0f);
  s.contrast = LibretroVideoClampFloat(s.contrast, 0.75f, 1.35f, 1.0f);
  s.saturation = LibretroVideoClampFloat(s.saturation, 0.50f, 1.50f, 1.0f);
  s.hdrPaperWhiteNits = LibretroVideoClampFloat(s.hdrPaperWhiteNits, 100.0f, 400.0f, 200.0f);
  s.hdrPeakNits = LibretroVideoClampFloat(s.hdrPeakNits, 400.0f, 1600.0f, 1000.0f);
  if (s.hdrPeakNits < s.hdrPaperWhiteNits) s.hdrPeakNits = s.hdrPaperWhiteNits;
  if (s.upscaleMode < LibretroVideoUpscaleModeStandard || s.upscaleMode > LibretroVideoUpscaleModeHD2D) {
    s.upscaleMode = LibretroVideoUpscaleModeStandard;
  }
  if (s.frameInterpMode < LibretroVideoFrameInterpModeOff ||
      s.frameInterpMode > LibretroVideoFrameInterpModeVideoToolbox) {
    s.frameInterpMode = LibretroVideoFrameInterpModeOff;
  }
  s.frameInterpTargetHz = (s.frameInterpTargetHz < 100) ? 60 : 120;
  s.gbaRenderScale = LibretroVideoGbaRenderScaleClamp(s.gbaRenderScale);
  return s;
}

static inline BOOL LibretroVideoIsGbaConsole(NSString *_Nullable console) {
  return [console isKindOfClass:[NSString class]] && [console isEqualToString:@"gba"];
}

/// Drops GBA-only color profiles, grading sliders, 2D pixel-art filters and
/// GBA render scale on every other Libretro console so only shared Metal 4
/// settings (HDR/EDR, MetalFX Spatial and Frame Interpolation) stay active.
static inline LibretroVideoSettings LibretroVideoSettingsSanitizeForConsole(LibretroVideoSettings s,
                                                                           NSString *_Nullable console) {
  s = LibretroVideoSettingsClamp(s);
  if (!LibretroVideoIsGbaConsole(console)) {
    s.colorProfile = LibretroVideoColorProfileOff;
    s.gamma = 1.0f;
    s.contrast = 1.0f;
    s.saturation = 1.0f;
    if (s.upscaleMode != LibretroVideoUpscaleModeMetalFX) {
      s.upscaleMode = LibretroVideoUpscaleModeStandard;
    }
    s.gbaRenderScale = 0;
  }
  return s;
}

static inline BOOL LibretroVideoSettingsEqual(LibretroVideoSettings a, LibretroVideoSettings b) {
  return a.hdrEnabled == b.hdrEnabled &&
         a.colorProfile == b.colorProfile &&
         fabsf(a.gamma - b.gamma) < 1e-4f &&
         fabsf(a.contrast - b.contrast) < 1e-4f &&
         fabsf(a.saturation - b.saturation) < 1e-4f &&
         fabsf(a.hdrPaperWhiteNits - b.hdrPaperWhiteNits) < 1e-2f &&
         fabsf(a.hdrPeakNits - b.hdrPeakNits) < 1e-2f &&
         a.upscaleMode == b.upscaleMode &&
         a.frameInterpMode == b.frameInterpMode &&
         a.frameInterpTargetHz == b.frameInterpTargetHz &&
         a.frameInterpFlickerGuard == b.frameInterpFlickerGuard &&
         a.gbaRenderScale == b.gbaRenderScale;
}

/// YES when color correction, user grading, or HDR/EDR output transfer is active
/// (independent of 2D sharp scaling, which does not apply on top of Slang/MetalFX).
static inline BOOL LibretroVideoNeedsColorOrHdrPass(LibretroVideoSettings s) {
  return s.hdrEnabled ||
         s.colorProfile != LibretroVideoColorProfileOff ||
         fabsf(s.gamma - 1.0f) > 0.002f ||
         fabsf(s.contrast - 1.0f) > 0.002f ||
         fabsf(s.saturation - 1.0f) > 0.002f;
}

/// YES when the final presentation pass must run the OLED/HDR/grading/2D-sharp
/// fragment shader instead of the plain pass-through.
static inline BOOL LibretroVideoNeedsPostPass(LibretroVideoSettings s) {
  return LibretroVideoNeedsColorOrHdrPass(s) ||
         s.upscaleMode == LibretroVideoUpscaleModeSharp2D ||
         s.upscaleMode == LibretroVideoUpscaleModeHD2D;
}

static inline NSString *LibretroVideoColorProfileIdentifier(LibretroVideoColorProfile profile) {
  switch (profile) {
    case LibretroVideoColorProfileGBALcd:
      return @"gba_lcd";
    case LibretroVideoColorProfileGBAOled:
      return @"gba_oled";
    case LibretroVideoColorProfileHandheldWarm:
      return @"handheld_warm";
    case LibretroVideoColorProfileOff:
    default:
      return @"off";
  }
}

static inline LibretroVideoColorProfile LibretroVideoColorProfileFromIdentifier(NSString *_Nullable identifier) {
  if (![identifier isKindOfClass:[NSString class]]) return LibretroVideoColorProfileOff;
  if ([identifier isEqualToString:@"gba_lcd"]) return LibretroVideoColorProfileGBALcd;
  if ([identifier isEqualToString:@"gba_oled"]) return LibretroVideoColorProfileGBAOled;
  if ([identifier isEqualToString:@"handheld_warm"]) return LibretroVideoColorProfileHandheldWarm;
  return LibretroVideoColorProfileOff;
}

static inline NSString *LibretroVideoUpscaleModeIdentifier(LibretroVideoUpscaleMode mode) {
  switch (mode) {
    case LibretroVideoUpscaleModeSharp2D:
      return @"sharp_2d";
    case LibretroVideoUpscaleModeMetalFX:
      return @"metalfx";
    case LibretroVideoUpscaleModeHD2D:
      return @"hd_2d";
    case LibretroVideoUpscaleModeStandard:
    default:
      return @"standard";
  }
}

static inline LibretroVideoUpscaleMode LibretroVideoUpscaleModeFromIdentifier(NSString *_Nullable identifier) {
  if (![identifier isKindOfClass:[NSString class]]) return LibretroVideoUpscaleModeStandard;
  if ([identifier isEqualToString:@"sharp_2d"]) return LibretroVideoUpscaleModeSharp2D;
  if ([identifier isEqualToString:@"metalfx"]) return LibretroVideoUpscaleModeMetalFX;
  if ([identifier isEqualToString:@"hd_2d"]) return LibretroVideoUpscaleModeHD2D;
  return LibretroVideoUpscaleModeStandard;
}

static inline NSString *LibretroVideoFrameInterpModeIdentifier(LibretroVideoFrameInterpMode mode) {
  switch (mode) {
    case LibretroVideoFrameInterpModeAuto:
      return @"auto";
    case LibretroVideoFrameInterpModeMetalFX:
      return @"metalfx";
    case LibretroVideoFrameInterpModeVideoToolbox:
      return @"videotoolbox";
    case LibretroVideoFrameInterpModeOff:
    default:
      return @"off";
  }
}

static inline LibretroVideoFrameInterpMode LibretroVideoFrameInterpModeFromIdentifier(NSString *_Nullable identifier) {
  if (![identifier isKindOfClass:[NSString class]]) return LibretroVideoFrameInterpModeOff;
  if ([identifier isEqualToString:@"auto"]) return LibretroVideoFrameInterpModeAuto;
  if ([identifier isEqualToString:@"metalfx"]) return LibretroVideoFrameInterpModeMetalFX;
  if ([identifier isEqualToString:@"videotoolbox"]) return LibretroVideoFrameInterpModeVideoToolbox;
  return LibretroVideoFrameInterpModeOff;
}

static inline NSString *LibretroVideoGbaRenderScaleIdentifier(NSInteger scale) {
  switch (LibretroVideoGbaRenderScaleClamp(scale)) {
    case 1:
      return @"1";
    case 2:
      return @"2";
    case 3:
      return @"3";
    case 4:
      return @"4";
    case 6:
      return @"6";
    case 8:
      return @"8";
    case 0:
    default:
      return @"screen";
  }
}

static inline NSInteger LibretroVideoGbaRenderScaleFromIdentifier(NSString *_Nullable identifier) {
  if (![identifier isKindOfClass:[NSString class]]) return 0;
  if ([identifier isEqualToString:@"1"]) return 1;
  if ([identifier isEqualToString:@"2"]) return 2;
  if ([identifier isEqualToString:@"3"]) return 3;
  if ([identifier isEqualToString:@"4"]) return 4;
  if ([identifier isEqualToString:@"6"]) return 6;
  if ([identifier isEqualToString:@"8"]) return 8;
  return 0;
}

NS_ASSUME_NONNULL_END
