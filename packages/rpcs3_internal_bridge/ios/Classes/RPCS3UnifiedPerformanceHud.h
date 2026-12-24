// SPDX-License-Identifier: GPL-3.0-or-later
#import <UIKit/UIKit.h>
#import <rewind_translation/RewindTranslation.h>
#include <neo_swap/NeoSwapHost.h>
#include "Rpcs3CoreABI.h"

NS_ASSUME_NONNULL_BEGIN

@interface RBPerformanceHudView (RPCS3Metrics)
- (void)rb_updateRpcs3Metrics:(const rpcs3_ios_performance_metrics*)metrics
                    hostValid:(BOOL)hostValid
                         host:(const NeoSwapHostStats* _Nullable)host
     relayGuestPublishedBytes:(uint64_t)relayGuestPublishedBytes
           relayGuestMeasured:(BOOL)relayGuestMeasured
        processFootprintBytes:(uint64_t)processFootprintBytes
                      cpuMode:(nullable NSString*)cpuMode
                   frameLimit:(nullable NSString*)frameLimit
                  graphicsApi:(nullable NSString*)graphicsApi
                       locale:(nullable NSString*)locale;
@end

NS_ASSUME_NONNULL_END
