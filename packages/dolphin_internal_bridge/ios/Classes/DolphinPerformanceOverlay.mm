// SPDX-License-Identifier: GPL-2.0-or-later
#import "DolphinPerformanceOverlay.h"
#include <algorithm>
#include <array>
#include <cmath>

namespace {
constexpr NSUInteger DOLPerformanceCapacity = 120;
constexpr double DOLPerformanceWindowMs = 60000.0;
struct DOLPerformanceSample {
  double timestampMs = 0;
  double frameTimeMs = 0;
};

bool ReadMetric(NSDictionary* snapshot, NSString* key, double* value) {
  id number = snapshot[key];
  if (![number isKindOfClass:NSNumber.class]) return false;
  const double metric = [number doubleValue];
  if (!std::isfinite(metric) || metric < 0) return false;
  *value = metric;
  return true;
}
}  // namespace

@interface DolphinPerformanceOverlay () {
  std::array<DOLPerformanceSample, DOLPerformanceCapacity> _dolSamples;
  NSUInteger _dolSampleStart;
  NSUInteger _dolSampleCount;
  RBGpuDvfsEstimator* _gpuDvfsEstimator;
}
@property(nonatomic, copy) NSDictionary<NSString*, NSString*>* labels;
@end

@implementation DolphinPerformanceOverlay

- (NSString*)label:(NSString*)key fallback:(NSString*)fallback {
  NSString* value = self.labels[key];
  return [value isKindOfClass:NSString.class] && value.length ? value : fallback;
}

- (instancetype)initWithLabels:(NSDictionary<NSString*, NSString*>*)labels {
  self = [super initWithFrame:CGRectZero];
  if (!self) return nil;
  self.labels = [labels isKindOfClass:NSDictionary.class] ? [labels copy] : @{};
  self.engineName = @"Dolphin";
  NSString* loc = self.labels[@"__locale"];
  if ([loc isKindOfClass:NSString.class] && loc.length > 0) {
    self.localeIdentifier = loc;
  }
  self.accessibilityLabel = [self label:@"performance" fallback:@"Performance"];
  self.accessibilityIdentifier = @"dolphin.performance.overlay";
  self.primaryAccessibilityIdentifier = @"dolphin.performance.rates";
  self.timingAccessibilityIdentifier = @"dolphin.performance.frameTime";
  self.systemAccessibilityIdentifier = @"dolphin.performance.health";
  _gpuDvfsEstimator = [[RBGpuDvfsEstimator alloc] init];
  [self reset];
  return self;
}

- (NSUInteger)sampleCount {
  return _dolSampleCount;
}

- (CGSize)intrinsicContentSize {
  return CGSizeMake(268.0, 102.0);
}

- (void)reset {
  NSAssert(NSThread.isMainThread, @"Performance UI must run on the main thread");
  _dolSampleStart = 0;
  _dolSampleCount = 0;
  [_gpuDvfsEstimator reset];
  [super reset];
}

- (void)appendSnapshot:(NSDictionary*)snapshot {
  NSAssert(NSThread.isMainThread, @"Performance UI must run on the main thread");
  if (self.hidden || ![snapshot isKindOfClass:NSDictionary.class]) return;
  double fps, vps, speed, average, last, deviation, width, height, timestamp;
  // Reject incomplete/non-numeric samples rather than drawing synthetic zeros.
  if (!ReadMetric(snapshot, @"fps", &fps) || !ReadMetric(snapshot, @"vps", &vps) ||
      !ReadMetric(snapshot, @"speedPercent", &speed) ||
      !ReadMetric(snapshot, @"frameTimeMs", &average) ||
      !ReadMetric(snapshot, @"lastFrameTimeMs", &last) ||
      !ReadMetric(snapshot, @"frameTimeStdMs", &deviation) ||
      !ReadMetric(snapshot, @"timestampMs", &timestamp)) {
    return;
  }
  // Delayed responses from before reset/session changes are not a new frame.
  if (_dolSampleCount > 0) {
    NSUInteger latest = (_dolSampleStart + _dolSampleCount - 1) % DOLPerformanceCapacity;
    if (timestamp <= _dolSamples[latest].timestampMs) return;
  }

  // Record measured frame duration before forwarding so rolling p99 is immediately current.
  if (last > 0 && fps > 0) {
    while (_dolSampleCount > 0 && timestamp - _dolSamples[_dolSampleStart].timestampMs > DOLPerformanceWindowMs) {
      _dolSampleStart = (_dolSampleStart + 1) % DOLPerformanceCapacity;
      --_dolSampleCount;
    }
    NSUInteger next = (_dolSampleStart + _dolSampleCount) % DOLPerformanceCapacity;
    _dolSamples[next] = {timestamp, last};
    if (_dolSampleCount < DOLPerformanceCapacity) {
      ++_dolSampleCount;
    } else {
      _dolSampleStart = (_dolSampleStart + 1) % DOLPerformanceCapacity;
    }
    [self recordFrameTimeMs:last];
  }

  RBPerformanceHudSnapshot* hud = [[RBPerformanceHudSnapshot alloc] init];
  hud.engineName = @"Dolphin";
  // When MetalFX Frame Generation is actively doubling native game frames,
  // report true native → presented FPS (e.g. 30.0→60 or 60.0→120 FPS).
  // Otherwise display console video output rate (50 Hz PAL / 60 Hz NTSC VPS)
  // so 25/30 FPS games at 100% speed report 50/60 FPS cleanly.
  const double displayFps = (fps > 0.0 && vps > 0.0) ? vps : fps;
  double presentedFps = 0;
  const BOOL fgActive = [snapshot[@"metalFxFrameGenActive"] boolValue];
  if (fgActive &&
      ReadMetric(snapshot, @"presentedFps", &presentedFps) &&
      fps > 0.0 && presentedFps > fps + 1.0) {
    hud.fps = fps;
    hud.presentedFps = presentedFps;
  } else {
    hud.fps = displayFps;
  }
  if (vps > 0.0 && speed >= 20.0) {
    hud.targetFps = vps / (speed / 100.0);
  }
  double displayHz = 0;
  if (ReadMetric(snapshot, @"displayLinkHz", &displayHz) && displayHz > 1.0) {
    hud.displayRefreshHz = displayHz;
  } else if (ReadMetric(snapshot, @"displayLinkIntervalHz", &displayHz) && displayHz > 1.0) {
    hud.displayRefreshHz = displayHz;
  }
  hud.speedPercent = speed;

  BOOL validSize = ReadMetric(snapshot, @"renderWidth", &width) &&
                   ReadMetric(snapshot, @"renderHeight", &height) &&
                   width > 0 && height > 0 && width <= 65536 && height <= 65536;
  BOOL mfxUpscale = [snapshot[@"metalFxUpscalingActive"] boolValue];
  NSMutableArray<NSString*>* resBadges = [NSMutableArray arrayWithCapacity:3];
  if (validSize) [resBadges addObject:[NSString stringWithFormat:@"%.0f×%.0f", width, height]];
  if (mfxUpscale) [resBadges addObject:@"MFX"];
  if (fgActive) [resBadges addObject:@"FI"];
  if (resBadges.count > 0) {
    hud.resolutionText = [resBadges componentsJoinedByString:@" "];
  }

  if ([snapshot[@"jitActive"] boolValue]) {
    hud.cpuModeText = @"JIT";
  } else if ([snapshot[@"cirActive"] boolValue]) {
    hud.cpuModeText = @"CIR+";
  } else if ([snapshot[@"cpuCore"] isKindOfClass:NSString.class]) {
    hud.cpuModeText = @"INT";
  }

  id apiVal = snapshot[@"metalApi"];
  if ([apiVal isKindOfClass:NSString.class]) {
    if ([apiVal isEqualToString:@"Metal4"]) {
      hud.graphicsApiText = @"M4";
    } else if ([apiVal isEqualToString:@"Metal3"]) {
      hud.graphicsApiText = @"M3";
    }
  }

  double gpuMs = 0;
  if (ReadMetric(snapshot, @"m4GpuMs", &gpuMs) && gpuMs > 0) {
    hud.gpuMs = gpuMs;
    double refPassMs = 0.0;
    uint64_t refSource = 0u;
    double passTsAvail = 0.0;
    double presentPassMs = 0.0;
    double presentCommitMs = 0.0;
    if (ReadMetric(snapshot, @"gpuPassTsAvail", &passTsAvail) && passTsAvail >= 0.5 &&
        ReadMetric(snapshot, @"gpuPresentPassMs", &presentPassMs) && presentPassMs > 0.0) {
      refPassMs = presentPassMs;
      refSource = 1u;
    } else if (ReadMetric(snapshot, @"gpuPresentMs", &presentCommitMs) && presentCommitMs > 0.0) {
      refPassMs = presentCommitMs;
      refSource = 2u;
    }
    if (refSource != 0u && fps >= 5.0) {
      const CGSize viewSz = self.superview ? self.superview.bounds.size : CGSizeZero;
      CGFloat dispScale = self.window.windowScene.screen.scale;
      if (!(dispScale > 0.0)) dispScale = self.contentScaleFactor;
      if (!(dispScale > 0.0)) dispScale = 1.0;
      const uint64_t vw = (uint64_t)std::llround(std::max(0.0, (double)(viewSz.width * dispScale)));
      const uint64_t vh = (uint64_t)std::llround(std::max(0.0, (double)(viewSz.height * dispScale)));
      const uint64_t rw = validSize ? (uint64_t)std::llround(width) : 0u;
      const uint64_t rh = validSize ? (uint64_t)std::llround(height) : 0u;
      const uint64_t modeBits =
          (refSource & 0x3u) |
          (mfxUpscale ? (1ull << 2) : 0ull) |
          (fgActive ? (1ull << 3) : 0ull) |
          ([hud.graphicsApiText isEqualToString:@"M4"] ? (1ull << 4) : 0ull);
      uint64_t cfgKey = modeBits;
      cfgKey = cfgKey * 1315423911ull ^ (rw << 16) ^ rh;
      cfgKey = cfgKey * 1315423911ull ^ (vw << 16) ^ vh;
      [_gpuDvfsEstimator recordReferencePassMs:refPassMs configKey:cfgKey];
      hud.gpuEffectiveMaxClockMs = [_gpuDvfsEstimator effectiveGpuMsForRawGpuMs:gpuMs referenceMs:refPassMs];
    }
  }
  if (average > 0) {
    hud.frameMs = average;
  }
  double explicitP99 = 0;
  if (ReadMetric(snapshot, @"frameTimeP99Ms", &explicitP99) && explicitP99 > 0) {
    hud.p99Ms = explicitP99;
  }

  double memoryMB = 0;
  if (ReadMetric(snapshot, @"memoryFootprintMB", &memoryMB) && memoryMB > 0) {
    hud.ramMb = memoryMB;
  }
  double thermal = 0;
  if (ReadMetric(snapshot, @"thermalState", &thermal)) {
    hud.thermalState = (NSInteger)std::min(3.0, thermal);
  }
  hud.localeIdentifier = self.localeIdentifier;
  [self updateWithSnapshot:hud];
}

@end
