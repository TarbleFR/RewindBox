// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#import <UIKit/UIKit.h>
#include <stdint.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^RBHinokiButtonHandler)(uint32_t vitaButtonsMask);
typedef void (^RBHinokiAxesHandler)(float lx, float ly, float rx, float ry);

/// PS Vita touch overlay built on RewindBox's shared neo_touch_layout layer.
@interface RBHinokiTouchControlsView : UIView
- (instancetype)initWithFrame:(CGRect)frame
                  gameKeyHint:(NSString*)gameKey
                   onButtons:(RBHinokiButtonHandler)onButtons
                      onAxes:(RBHinokiAxesHandler)onAxes
                      onMenu:(dispatch_block_t)onMenu
                 onRearTouch:(void (^)(BOOL enabled))onRearTouch;
- (void)setPhysicalControllerConnected:(BOOL)connected;
- (void)openLayoutEditorFrom:(UIViewController*)presenter;
- (void)resetState;
@property(nonatomic, assign) BOOL rearTouchActive;
@property(nonatomic, assign) BOOL forceShowControls;
@end

NS_ASSUME_NONNULL_END
