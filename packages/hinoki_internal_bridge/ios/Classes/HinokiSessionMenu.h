// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface RBHinokiSessionMenuController : UIViewController
- (instancetype)initWithTexts:(NSDictionary<NSString*, NSString*>*)texts
              currentSettings:(NSDictionary<NSString*, NSString*>*)settings
               currentOverlay:(NSString*)overlay
                    rearTouch:(BOOL)rearTouch
                     onResume:(dispatch_block_t)onResume
                       onQuit:(dispatch_block_t)onQuit
                  onSaveState:(void (^)(NSInteger slot))onSaveState
                  onLoadState:(void (^)(NSInteger slot))onLoadState
             onSettingChanged:(void (^)(NSString* key, NSString* value))onSettingChanged
             onOverlayChanged:(void (^)(NSString* level))onOverlayChanged
                 onRearTouch:(void (^)(BOOL enabled))onRearTouch
               onEditControls:(dispatch_block_t)onEditControls;
@end

NS_ASSUME_NONNULL_END
