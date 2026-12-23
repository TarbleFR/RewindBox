// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Unified PlayStation 1 Cheat Manager for BeetleMetalCore:
//   - Integrates RewindBox's shared neo_cheat_catalog (NeoUnifiedCheatList + NeoUnifiedCheatBrowser)
//   - Extracts PS1 disc serial (from BeetleMetalCore get_disc_info or ISO-9660 SYSTEM.CNF) +
//     first-track hashes (MD5/SHA1/SHA256/CRC32) compatible with ps1-disc-serial & redump-disc matching
//   - Validates & normalizes PS1 GameShark (ps1-gameshark) codes for Beetle's cheat engine
//   - Supports manual GameShark entry, RetroArch .cht file import, and seamless migration from
//     Libretro Beetle PSX HW cheat stores while honoring RetroAchievements Hardcore restrictions.

#pragma once

#import <UIKit/UIKit.h>

#import "BeetleMetalCoreABI.h"

NS_ASSUME_NONNULL_BEGIN

@interface BeetleMetalCheats : NSObject

- (instancetype)initWithCoreAPI:(const NeoBeetleMetalAPI *)api
                       instance:(NeoBeetleMetalInstance *)instance
                        romPath:(NSString *)romPath
                    contentName:(NSString *)contentName
                       romTitle:(NSString *)romTitle
                     discSerial:(nullable NSString *)discSerial
                      cheatsDir:(nullable NSString *)cheatsDir
                      localeTag:(nullable NSString *)localeTag NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// Number of currently enabled cheats applied to BeetleMetalCore.
@property(nonatomic, readonly) NSUInteger enabledCount;

/// Number of cheats stored locally for this game.
@property(nonatomic, readonly) NSUInteger storedCount;

/// Called to query whether RetroAchievements Hardcore mode currently blocks enabling cheats.
@property(nonatomic, copy, nullable) BOOL (^hardcoreBlockedProvider)(void);

/// Fired on the main queue whenever stored/enabled counts or game identity change.
@property(nonatomic, copy, nullable) void (^onStateChanged)(void);

/// Loads persisted cheats synchronously, applies enabled cheats (unless blocked), and
/// computes full track identity off the main thread. Returns YES if any cheat is enabled.
- (BOOL)prepareOnBootAllowAutoEnable:(BOOL)allowAutoEnable;

/// Updates the disc serial discovered by BeetleMetalCore after load_game (useful for CHD/PBP).
- (void)updateDiscSerial:(nullable NSString *)discSerial;

/// Re-applies currently enabled cheats (e.g. after console reset).
- (void)reapplyEnabledCheats;

/// Disables all cheats, clears Beetle's active cheat table, and saves.
- (void)disableAllCheatsWithCompletion:(nullable void (^)(void))completion;

/// Builds the unified in-game cheat list controller (NeoUnifiedCheatList) ready to push onto _menuNav.
- (UIViewController *)makeCheatListViewControllerWithResumeHandler:(nullable void (^)(void))onResume;

/// Detaches from the core instance cleanly before unload_game / destroy.
- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
