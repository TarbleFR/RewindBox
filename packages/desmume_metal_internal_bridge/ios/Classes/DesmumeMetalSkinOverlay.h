// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Custom Delta / Manic / Provenance Nintendo DS controller skin overlay for
// DesmumeMetalCore, reading and writing the exact shared RewindBox DS skin
// selection & unified skin library:
//   Documents/Libretro/Skins/<id>/info.json
//   Documents/Libretro/Config/Frontend/nds.json

#pragma once

#import <UIKit/UIKit.h>
#include <stdint.h>

NS_ASSUME_NONNULL_BEGIN

@interface DesmumeMetalSkinOverlay : UIView

- (instancetype)initWithSkinsDir:(nullable NSString *)skinsDir
                     frontendDir:(nullable NSString *)frontendDir
                         gameKey:(nullable NSString *)gameKey NS_DESIGNATED_INITIALIZER;
- (instancetype)initWithFrame:(CGRect)frame NS_UNAVAILABLE;
- (nullable instancetype)initWithCoder:(NSCoder *)coder NS_UNAVAILABLE;

/// Scans `Documents/Libretro/Skins` and returns installed Nintendo DS skins as
/// dictionaries: @{@"id", @"name", @"author", @"portrait", @"landscape"}.
+ (NSArray<NSDictionary<NSString *, id> *> *)installedNdsSkinsInDir:(nullable NSString *)skinsDir;

/// YES when at least one orientation has a valid imported DS skin selected.
@property(nonatomic, readonly) BOOL hasSkin;

/// YES when a valid custom portrait skin layout is selected.
@property(nonatomic, readonly) BOOL portraitAvailable;

/// YES when a valid custom landscape skin layout is selected.
@property(nonatomic, readonly) BOOL landscapeAvailable;

/// Allowed interface orientations from the player's chosen DS skins:
/// portrait-only -> Portrait, landscape-only -> Landscape, both or none -> AllButUpsideDown.
@property(nonatomic, readonly) UIInterfaceOrientationMask supportedOrientationMask;

/// YES when the current orientation uses a custom DS skin (otherwise default overlay applies).
@property(nonatomic, readonly) BOOL layoutActive;

/// YES when the active custom skin provides its own Menu button.
@property(nonatomic, readonly) BOOL hasMenuControl;

/// Display name of the currently active skin (or nil when default).
@property(nonatomic, readonly, copy, nullable) NSString *activeSkinName;

/// Installed skin IDs currently selected ("default" when RewindBox default overlay is selected).
@property(nonatomic, readonly, copy) NSString *selectedPortraitSkinId;
@property(nonatomic, readonly, copy) NSString *selectedLandscapeSkinId;

/// Effective touch/skin opacity (0.15 .. 1.0).
@property(nonatomic, readonly) CGFloat currentOpacity;

/// YES when the active skin specifies explicit separate Top and/or Bottom DS screen cutouts.
/// In this mode, `renderView` fills `self.bounds` and `DesmumeMetalCore::set_custom_screen_rects`
/// draws Top and Bottom screens directly into `topScreenFrame` and `bottomScreenFrame`.
@property(nonatomic, readonly) BOOL hasSplitScreens;

/// Top DS screen rectangle in overlay coordinates (CGRectNull when not split/absent).
@property(nonatomic, readonly) CGRect topScreenFrame;

/// Bottom DS screen rectangle in overlay coordinates (CGRectNull when not split/absent).
@property(nonatomic, readonly) CGRect bottomScreenFrame;

/// Single combined DS game viewport rectangle (when skin uses legacy `gameScreenFrame` or
/// a single full-picture screen; CGRectNull if split or no screen).
@property(nonatomic, readonly) CGRect combinedScreenFrame;

/// When YES (e.g. physical MFi/GCController connected), hides the skin overlay
/// and returns full screen to the renderer.
@property(nonatomic, assign) BOOL controlsHidden;

/// When YES (Swap Screens enabled), top and bottom DS displays are swapped in the renderer,
/// so stylus hit-testing follows `topScreenFrame` instead of `bottomScreenFrame`.
@property(nonatomic, assign) BOOL swapScreens;

@property(nonatomic, copy, nullable) void (^onButtonMaskChanged)(uint32_t mask);
@property(nonatomic, copy, nullable) void (^onTouchScreenChanged)(uint16_t dsX, uint16_t dsY, BOOL pressed);
@property(nonatomic, copy, nullable) dispatch_block_t onMenuAction;
@property(nonatomic, copy, nullable) dispatch_block_t onQuickSaveAction;
@property(nonatomic, copy, nullable) dispatch_block_t onQuickLoadAction;
@property(nonatomic, copy, nullable) dispatch_block_t onFastForwardToggleAction;
@property(nonatomic, copy, nullable) dispatch_block_t onLayoutChanged;

/// Reloads selection & opacity from `Documents/Libretro/Config/Frontend/nds.json`.
- (void)reloadSelection;

/// Persists a skin choice (`"default"` or installed skin id) for `"portrait"` or `"landscape"`
/// into `Documents/Libretro/Config/Frontend/nds.json` (console-wide or this game only) and reloads.
- (BOOL)selectSkinId:(NSString *)skinId
      forOrientation:(NSString *)orientation
     forThisGameOnly:(BOOL)gameOnly;

/// Persists `controls.opacity` (0.15..1.0) into `nds.json` and updates immediately.
- (BOOL)setUserOpacity:(CGFloat)opacity forThisGameOnly:(BOOL)gameOnly;

- (void)releaseAllInputs;
+ (void)clearImageCache;

@end

NS_ASSUME_NONNULL_END
