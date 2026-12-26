// SPDX-License-Identifier: GPL-3.0-or-later
#import "RPCS3UnifiedPerformanceHud.h"
#import <objc/runtime.h>
#include "NeoSwapUsagePolicy.h"
#include <cmath>
#include <cstdlib>

namespace {
constexpr NSUInteger kRBRpcs3FpsPeakWindow = 8u;
const void* kRBRpcs3FpsTargetTrackerKey = &kRBRpcs3FpsTargetTrackerKey;

double RPCS3ResolveTargetFps(NSString* _Nullable frameLimit, double recentPeakFps) {
  if (frameLimit.length > 0) {
    NSString* trimmed = [frameLimit stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    const char* utf8 = trimmed.UTF8String;
    if (utf8 && *utf8 != '\0') {
      char* end = nullptr;
      const double parsed = std::strtod(utf8, &end);
      if (end != utf8 && *end == '\0' && std::isfinite(parsed) && parsed >= 15.0 && parsed <= 55.0) {
        return parsed;
      }
    }
  }
  return (recentPeakFps > 33.5) ? 60.0 : 30.0;
}
}  // namespace

@interface RBRpcs3FpsTargetTracker : NSObject {
  double _samples[kRBRpcs3FpsPeakWindow];
  NSUInteger _head;
  NSUInteger _count;
}
- (void)reset;
- (double)peakFps;
- (double)recordAndPeak:(double)fps;
@end

@implementation RBRpcs3FpsTargetTracker

- (void)reset {
  _head = 0;
  _count = 0;
  for (NSUInteger i = 0; i < kRBRpcs3FpsPeakWindow; ++i) _samples[i] = 0.0;
}

- (double)peakFps {
  double peak = 0.0;
  for (NSUInteger i = 0; i < _count; ++i) {
    if (_samples[i] > peak) peak = _samples[i];
  }
  return peak;
}

- (double)recordAndPeak:(double)fps {
  if (std::isfinite(fps) && fps > 0.0) {
    _samples[_head] = fps;
    _head = (_head + 1u) % kRBRpcs3FpsPeakWindow;
    if (_count < kRBRpcs3FpsPeakWindow) _count++;
  }
  return [self peakFps];
}

@end

@implementation RBPerformanceHudView (RPCS3Metrics)

- (void)rb_updateRpcs3Metrics:(const rpcs3_ios_performance_metrics*)metrics
                    hostValid:(BOOL)hostValid
                         host:(const NeoSwapHostStats* _Nullable)host
     relayGuestPublishedBytes:(uint64_t)relayGuestPublishedBytes
           relayGuestMeasured:(BOOL)relayGuestMeasured
        processFootprintBytes:(uint64_t)processFootprintBytes
                      cpuMode:(nullable NSString*)cpuMode
                   frameLimit:(nullable NSString*)frameLimit
                  graphicsApi:(nullable NSString*)graphicsApi
                       locale:(nullable NSString*)locale {
  if (!metrics) return;
  const auto swapPoint = NeoSwapMemoryGraph(hostValid ? host : nullptr,
                                            relayGuestPublishedBytes,
                                            relayGuestMeasured,
                                            processFootprintBytes);
  RBPerformanceHudSnapshot* hud = [[RBPerformanceHudSnapshot alloc] init];
  hud.engineName = @"RPCS3";
  hud.localeIdentifier = locale;
  const BOOL fpsValid = (metrics->valid_fields & rpcs3_ios_performance_fps) &&
                        std::isfinite(metrics->frames_per_second) &&
                        metrics->frames_per_second >= 0.0;
  RBRpcs3FpsTargetTracker* tracker = objc_getAssociatedObject(self, kRBRpcs3FpsTargetTrackerKey);
  if (!tracker) {
    tracker = [[RBRpcs3FpsTargetTracker alloc] init];
    objc_setAssociatedObject(self, kRBRpcs3FpsTargetTrackerKey, tracker, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  }
  if (self.sampleCount == 0u) {
    [tracker reset];
  }
  double recentPeak = [tracker peakFps];
  if (fpsValid) {
    hud.fps = metrics->frames_per_second;
    if (metrics->frames_per_second > 0.0) {
      recentPeak = [tracker recordAndPeak:metrics->frames_per_second];
    }
  }
  hud.targetFps = RPCS3ResolveTargetFps(frameLimit, recentPeak);
  hud.cpuModeText = cpuMode.length > 0 ? cpuMode : @"JIT";
  hud.graphicsApiText = graphicsApi.length > 0 ? graphicsApi : @"MVK";
  if ((metrics->valid_fields & rpcs3_ios_performance_cpu) &&
      std::isfinite(metrics->cpu_usage_percent) &&
      metrics->cpu_usage_percent >= 0.0) {
    hud.cpuPercent = std::fmin(metrics->cpu_usage_percent, 100.0);
  }
  if ((metrics->valid_fields & rpcs3_ios_performance_gpu) &&
      std::isfinite(metrics->gpu_usage_percent) &&
      metrics->gpu_usage_percent >= 0.0) {
    hud.gpuPercent = std::fmin(metrics->gpu_usage_percent, 100.0);
  }
  if (swapPoint.footprintValid && swapPoint.footprint > 0) {
    hud.ramMb = (double)swapPoint.footprint / (1024.0 * 1024.0);
  }
  if (swapPoint.donatedValid && swapPoint.donated > 0) {
    NSString* effLocale = locale.length > 0 ? locale : (NSLocale.preferredLanguages.firstObject ?: @"en");
    const BOOL isFr = [effLocale.lowercaseString hasPrefix:@"fr"];
    hud.secondarySystemText = [NSString stringWithFormat:@"Swap %.2f %@",
                                                         NeoSwapDecimalGB(swapPoint.donated),
                                                         isFr ? @"Go" : @"GB"];
    hud.highlightSecondarySystem = YES;
  }
  hud.thermalState = (NSInteger)NSProcessInfo.processInfo.thermalState;
  [self updateWithSnapshot:hud];
}

@end
