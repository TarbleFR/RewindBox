// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Custom Delta / Manic / RewindBox Nintendo 3DS controller skin overlay for
// AzaharMetalCore, reading and writing RewindBox's shared 3DS skin library:
//   Documents/Libretro/Skins/<id>/info.json
//   Documents/Libretro/Config/Frontend/3ds.json

#pragma once

#import <UIKit/UIKit.h>
#include <stdint.h>

NS_ASSUME_NONNULL_BEGIN

@interface AzaharMetalSkinOverlay : UIView

- (instancetype)initWithSkinsDir:(nullable NSString *)skinsDir
                     frontendDir:(nullable NSString *)frontendDir
                         gameKey:(nullable NSString *)gameKey NS_DESIGNATED_INITIALIZER;
- (instancetype)initWithFrame:(CGRect)frame NS_UNAVAILABLE;
- (nullable instancetype)initWithCoder:(NSCoder *)coder NS_UNAVAILABLE;

/// Reloads `3ds.json` selection & opacity live (called after switching skins in the in-game menu).
- (void)reloadSelection;

/// YES when at least one orientation has a valid imported 3DS skin selected.
@property(nonatomic, readonly) BOOL hasSkin;

/// YES when a valid custom portrait skin layout is selected.
@property(nonatomic, readonly) BOOL portraitAvailable;

/// YES when a valid custom landscape skin layout is selected.
@property(nonatomic, readonly) BOOL landscapeAvailable;

/// Allowed interface orientations from the player's chosen 3DS skins.
@property(nonatomic, readonly) UIInterfaceOrientationMask supportedOrientationMask;

/// YES when the current orientation renders a custom 3DS skin (otherwise default overlay applies).
@property(nonatomic, readonly) BOOL layoutActive;

/// YES when the active custom skin provides its own Menu button.
@property(nonatomic, readonly) BOOL hasMenuControl;

/// Display name of the currently active skin (or nil when using default controls).
@property(nonatomic, readonly, copy, nullable) NSString *activeSkinName;

/// Top and bottom 3DS screen rectangles in overlay coordinates (CGRectNull if inactive).
@property(nonatomic, readonly) CGRect topScreenFrame;
@property(nonatomic, readonly) CGRect bottomScreenFrame;

/// When YES (e.g. physical MFi/GCController connected), hides the skin overlay
/// and returns full screen to the renderer.
@property(nonatomic, assign) BOOL controlsHidden;

/// When YES (Swap Screens enabled), top and bottom 3DS displays are swapped in the renderer,
/// so touchscreen hit-testing and normalization follow `topScreenFrame` instead of `bottomScreenFrame`.
@property(nonatomic, assign) BOOL swapScreens;

/// When YES, plays light touch haptics on virtual skin button presses (NO by default).
@property(nonatomic, assign) BOOL hapticsEnabled;

@property(nonatomic, copy, nullable) void (^onButtonMaskChanged)(uint32_t mask);
@property(nonatomic, copy, nullable) void (^onCirclePadChanged)(float x, float y);
@property(nonatomic, copy, nullable) void (^onCStickChanged)(float x, float y);
@property(nonatomic, copy, nullable) void (^onTouchScreenChanged)(float normX, float normY, BOOL pressed);
@property(nonatomic, copy, nullable) dispatch_block_t onMenuAction;
@property(nonatomic, copy, nullable) dispatch_block_t onQuickSaveAction;
@property(nonatomic, copy, nullable) dispatch_block_t onQuickLoadAction;
@property(nonatomic, copy, nullable) dispatch_block_t onSwapScreensAction;
@property(nonatomic, copy, nullable) dispatch_block_t onLayoutChanged;

- (void)releaseAllInputs;
+ (void)clearImageCache;

/// Enumerates all valid installed 3DS skins in `skinsDir` (`@{@"id", @"name", @"author", @"portrait", @"landscape"}`).
+ (NSArray<NSDictionary<NSString *, id> *> *)installedThreeDSSkinsInDirectory:(nullable NSString *)skinsDir;

/// Reads the currently selected skin id for `"portrait"` or `"landscape"` (nil or @"default" -> default).
+ (nullable NSString *)selectedSkinIdForOrientation:(NSString *)orientation
                                        frontendDir:(nullable NSString *)frontendDir
                                            gameKey:(nullable NSString *)gameKey;

/// Persists skin selection into `Documents/Libretro/Config/Frontend/3ds.json` (gameKey == nil -> console scope).
+ (BOOL)setSelectedSkinId:(nullable NSString *)skinId
           forOrientation:(NSString *)orientation
              frontendDir:(nullable NSString *)frontendDir
                  gameKey:(nullable NSString *)gameKey;

/// Reads saved opacity (`controls.opacity`) from `3ds.json`.
+ (CGFloat)savedOpacityInFrontendDir:(nullable NSString *)frontendDir
                             gameKey:(nullable NSString *)gameKey
                         hasExplicit:(nullable BOOL *)hasExplicit;

/// Persists `controls.opacity` into `3ds.json`.
+ (BOOL)setOpacity:(CGFloat)opacity
     inFrontendDir:(nullable NSString *)frontendDir
           gameKey:(nullable NSString *)gameKey;

@end

NS_ASSUME_NONNULL_END
