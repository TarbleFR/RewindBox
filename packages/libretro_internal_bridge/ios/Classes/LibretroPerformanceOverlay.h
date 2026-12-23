#import <UIKit/UIKit.h>
#import <rewind_translation/RewindTranslation.h>

NS_ASSUME_NONNULL_BEGIN

/// Performance overlay of a libretro game rendered through the unified RewindBox
/// RBPerformanceHudView card (3 monospace rows + 60-sample FPS curve).
@interface LibretroPerformanceOverlay : RBPerformanceHudView

/// Fallback text-line adapter retained for callers without a snapshot provider.
- (void)showLines:(NSArray<NSString *> *)lines;

@end

NS_ASSUME_NONNULL_END
