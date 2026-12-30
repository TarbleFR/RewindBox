// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@protocol RBHinokiSessionMenuHost <NSObject>
- (void)hinokiMenuResume;
- (void)hinokiMenuQuit;
- (void)hinokiMenuSaveStateSlot:(NSInteger)slot;
- (void)hinokiMenuLoadStateSlot:(NSInteger)slot;
- (void)hinokiMenuSetOverlayLevel:(NSString*)level;
- (void)hinokiMenuSetRearTouch:(BOOL)enabled;
- (void)hinokiMenuSetShowTouchControls:(BOOL)enabled;
- (void)hinokiMenuSetGameSetting:(NSString*)key value:(NSString*)value;
@end

@interface RBHinokiSessionMenuController : UITableViewController <UIAdaptivePresentationControllerDelegate>
- (instancetype)initWithTitle:(NSString*)title
                      titleId:(NSString*)titleId
                  storageRoot:(NSString*)storageRoot
                       locale:(NSString*)locale
                        texts:(NSDictionary<NSString*, NSString*>*)texts
              currentSettings:(NSDictionary<NSString*, NSString*>*)settings
               currentOverlay:(NSString*)overlay
                    rearTouch:(BOOL)rearTouch
            showTouchControls:(BOOL)showTouchControls
                         host:(id<RBHinokiSessionMenuHost>)host;
@end

NS_ASSUME_NONNULL_END
