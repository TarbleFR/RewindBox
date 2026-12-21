// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Nintendo DS Action Replay cheat manager & RewindBox unified cheat catalog
// integration for DesmumeMetalCore.framework.
//
// Features:
//   - Off-main NDS ROM identity hashing (md5/sha1/sha256/crc32 rom-full,
//     nds-header-gamecode, r4-header512-crc32-inverted, cartridge revision)
//     with persistent file-stat cache and automatic .zip extracted-ROM lookup
//   - Strict DS Action Replay code validation (8+8 hex pairs, <= 1023 bytes
//     matching Core_AddArCheat's dsCode[1024] buffer, no split/truncation)
//   - Unified catalog discovery & download via NeoUnifiedCheatList +
//     NeoUnifiedCheatBrowser, plus manual AR entry and RetroArch .cht import
//   - RetroAchievements Hardcore enforcement and one-time read-only migration
//     from existing Libretro DeSmuME cheat preferences

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#include "DesmumeMetalCoreABI.h"

NS_ASSUME_NONNULL_BEGIN

@interface DesmumeMetalCheats : NSObject

/// Returns YES when RetroAchievements Hardcore restrictions forbid enabling cheats.
@property(nonatomic, copy, nullable) BOOL (^hardcoreBlockedProvider)(void);

/// Invoked on the main thread whenever the enabled cheat set changes.
@property(nonatomic, copy, nullable) void (^onStateChanged)(void);

/// Lock-free count of currently active cheats in this session.
@property(nonatomic, readonly) NSUInteger enabledCount;

/// Lock-free count of stored cheats for this game (custom + installed catalog).
@property(nonatomic, readonly) NSUInteger storedCount;

- (instancetype)initWithCoreAPI:(const NeoDesmumeMetalAPI*)api
                        romPath:(NSString*)romPath
                    contentName:(NSString*)contentName
                       romTitle:(NSString*)romTitle
                       cacheDir:(NSString*)cacheDir
                      cheatsDir:(NSString*)cheatsDir
                      localeTag:(NSString*)localeTag NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

/// Loads persisted cheats for this game, applies saved active cheats when
/// `allowAutoEnable` is YES (NO under RetroAchievements Hardcore), and kicks off
/// off-main NDS ROM identity calculation for unified catalog matching.
/// Returns YES if at least one cheat was enabled at boot.
- (BOOL)prepareOnBootAllowAutoEnable:(BOOL)allowAutoEnable;

/// Re-applies currently enabled cheats to the running core (e.g. after reset).
- (void)reapplyEnabledCheats;

/// Disables all active cheats in the core and updates persisted state.
- (void)disableAllCheatsWithCompletion:(nullable void (^)(void))completion;

/// Builds a NeoUnifiedCheatList view controller ready to push onto the in-game
/// navigation stack.
- (UIViewController*)makeCheatListViewControllerWithResumeHandler:(nullable void (^)(void))onResume;

/// Synchronously drains the internal queue and detaches from the core API so no
/// cheat call can execute during or after DesmumeMetalCore::destroy().
- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
