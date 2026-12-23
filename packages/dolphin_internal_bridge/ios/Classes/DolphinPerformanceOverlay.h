// SPDX-License-Identifier: GPL-2.0-or-later
#import <UIKit/UIKit.h>
#import <rewind_translation/RewindTranslation.h>

NS_ASSUME_NONNULL_BEGIN

/// Passive display of Dolphin core samples rendered through the unified RewindBox
/// RBPerformanceHudView card (3 monospace rows + 60-sample FPS curve).
/// All methods run on the main thread.
@interface DolphinPerformanceOverlay : RBPerformanceHudView
@property(nonatomic, assign, readonly) NSUInteger sampleCount;
- (instancetype)initWithLabels:(NSDictionary<NSString*, NSString*>*)labels;
- (void)appendSnapshot:(NSDictionary*)snapshot;
- (void)reset;
@end

NS_ASSUME_NONNULL_END
