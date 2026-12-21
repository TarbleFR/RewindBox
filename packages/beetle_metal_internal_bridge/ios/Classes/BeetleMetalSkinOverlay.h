// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Custom Delta / Manic / Provenance PlayStation 1 controller skin overlay for
// BeetleMetalCore, reading the exact shared RewindBox PS1 skin selection:
//   Documents/Libretro/Skins/<id>/info.json
//   Documents/Libretro/Config/Frontend/psx.json

#pragma once

#import <UIKit/UIKit.h>
#include <stdint.h>

NS_ASSUME_NONNULL_BEGIN

@interface BeetleMetalSkinOverlay : UIView

- (instancetype)initWithSkinsDir:(nullable NSString *)skinsDir
                     frontendDir:(nullable NSString *)frontendDir
                         gameKey:(nullable NSString *)gameKey NS_DESIGNATED_INITIALIZER;
- (instancetype)initWithFrame:(CGRect)frame NS_UNAVAILABLE;
- (nullable instancetype)initWithCoder:(NSCoder *)coder NS_UNAVAILABLE;

/// YES when at least one orientation has a valid imported PS1 skin selected.
@property(nonatomic, readonly) BOOL hasSkin;

/// YES when a valid custom portrait skin layout is selected.
@property(nonatomic, readonly) BOOL portraitAvailable;

/// YES when a valid custom landscape skin layout is selected.
@property(nonatomic, readonly) BOOL landscapeAvailable;

/// Allowed interface orientations from the player's chosen skins:
/// portrait-only -> Portrait, landscape-only -> Landscape, both or none -> AllButUpsideDown.
@property(nonatomic, readonly) UIInterfaceOrientationMask supportedOrientationMask;

/// YES when the current orientation uses a custom skin (otherwise default pad applies).
@property(nonatomic, readonly) BOOL layoutActive;

/// YES when the active custom skin provides its own Menu button.
@property(nonatomic, readonly) BOOL hasMenuControl;

/// Display name of the currently active skin (or nil when default).
@property(nonatomic, readonly, copy, nullable) NSString *activeSkinName;

/// Current configured opacity (0.15..1.0) applied to the active skin overlay.
@property(nonatomic, readonly) CGFloat configuredOpacity;

/// Enumerates all valid PlayStation 1 custom skins installed in `skinsDir`
/// (shared with RewindBox's unified Skin Manager & Catalog).
/// Each entry has keys: `id`, `name`, `author`, `portrait` (NSNumber BOOL), `landscape` (NSNumber BOOL).
+ (NSArray<NSDictionary<NSString *, id> *> *)installedPlayStationSkinsInDirectory:(nullable NSString *)skinsDir;

/// Returns the stored skin identifier ("default" when none) for `orientation` ("portrait"/"landscape").
- (NSString *)selectedSkinIdForOrientation:(NSString *)orientation gameScope:(BOOL)gameScope;

/// YES when the current game has its own skin/opacity override in `psx.json`.
- (BOOL)hasGameSpecificSkinSelection;

/// Persists `skinId` (nil or @"default" restores default controls) into `Config/Frontend/psx.json`
/// and hot-reloads the skin overlay immediately.
- (BOOL)setSkinId:(nullable NSString *)skinId
    forOrientation:(NSString *)orientation
         gameScope:(BOOL)gameScope;

/// Persists `controls.opacity` (0.15..1.0) into `Config/Frontend/psx.json` and updates alpha immediately.
- (BOOL)setOpacity:(CGFloat)opacity gameScope:(BOOL)gameScope;

/// Re-reads `Config/Frontend/psx.json` and refreshes portrait/landscape representations live.
- (void)reloadSelection;

/// Game viewport rectangle in overlay coordinates (CGRectNull if no skin active).
@property(nonatomic, readonly) CGRect screenFrame;

/// When YES (e.g. physical MFi/GCController connected), hides the skin overlay
/// and returns full screen to the renderer.
@property(nonatomic, assign) BOOL controlsHidden;

/// When YES, plays light touch haptics on virtual skin button presses (NO by default).
@property(nonatomic, assign) BOOL hapticsEnabled;

@property(nonatomic, copy, nullable) void (^onButtonMaskChanged)(uint32_t mask);
@property(nonatomic, copy, nullable) void (^onLeftStickChanged)(float x, float y);
@property(nonatomic, copy, nullable) void (^onRightStickChanged)(float x, float y);
@property(nonatomic, copy, nullable) dispatch_block_t onMenuAction;
@property(nonatomic, copy, nullable) dispatch_block_t onQuickSaveAction;
@property(nonatomic, copy, nullable) dispatch_block_t onQuickLoadAction;
@property(nonatomic, copy, nullable) dispatch_block_t onLayoutChanged;

- (void)releaseAllInputs;
+ (void)clearImageCache;

@end

NS_ASSUME_NONNULL_END
