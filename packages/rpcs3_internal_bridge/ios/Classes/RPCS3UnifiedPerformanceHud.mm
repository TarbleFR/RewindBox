// SPDX-License-Identifier: GPL-3.0-or-later
#import "RPCS3UnifiedPerformanceHud.h"
#include "NeoSwapUsagePolicy.h"
#include <cmath>

@implementation RBPerformanceHudView (RPCS3Metrics)

- (void)rb_updateRpcs3Metrics:(const rpcs3_ios_performance_metrics*)metrics
                    hostValid:(BOOL)hostValid
                         host:(const NeoSwapHostStats* _Nullable)host
     relayGuestPublishedBytes:(uint64_t)relayGuestPublishedBytes
           relayGuestMeasured:(BOOL)relayGuestMeasured
        processFootprintBytes:(uint64_t)processFootprintBytes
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
  if (fpsValid) {
    hud.fps = metrics->frames_per_second;
  }
  hud.cpuModeText = @"LLVM";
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
    NSString* effLocale = locale.length > 0 ? locale : (NSLocale.preferredLanguages.firstObject ?: @"fr");
    const BOOL isEn = [effLocale.lowercaseString hasPrefix:@"en"];
    hud.secondarySystemText = [NSString stringWithFormat:@"Swap %.2f %@",
                                                         NeoSwapDecimalGB(swapPoint.donated),
                                                         isEn ? @"GB" : @"Go"];
    hud.highlightSecondarySystem = YES;
  }
  hud.thermalState = (NSInteger)NSProcessInfo.processInfo.thermalState;
  [self updateWithSnapshot:hud];
}

@end
