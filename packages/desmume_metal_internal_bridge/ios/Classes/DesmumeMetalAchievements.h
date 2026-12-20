// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Native Nintendo DS RetroAchievements client (rcheevos v12.5.0) for
// DesmumeMetalCore.framework, integrated with RewindBox's central
// retro_achievements_session and achievement_translation pods.

#pragma once

#import <Foundation/Foundation.h>

#include "DesmumeMetalCoreABI.h"

NS_ASSUME_NONNULL_BEGIN

@interface DesmumeMetalAchievements : NSObject

- (instancetype)initWithConfiguration:(NSDictionary *)configuration
                                  api:(const NeoDesmumeMetalAPI *)api
                              romPath:(NSString *)romPath
                             cacheDir:(NSString *)cacheDir
                          preHashHint:(nullable NSString *)preHashHint NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// Main queue, display only: an unlock already committed by rcheevos.
@property(nonatomic, copy, nullable) void (^unlocked)(NSUInteger achievementID,
                                                       NSString *title,
                                                       NSString *description,
                                                       NSUInteger points);
/// Main queue, display only: live measured progress (e.g. "3/10", "45%").
@property(nonatomic, copy, nullable) void (^progress)(NSUInteger achievementID,
                                                       NSString *title,
                                                       NSString *description,
                                                       NSString *measuredProgress);
/// Main queue, display only: primed challenge indicator shown/hidden.
@property(nonatomic, copy, nullable) void (^challenge)(NSUInteger achievementID,
                                                        BOOL active,
                                                        NSString *title,
                                                        NSString *description);
/// Optional session diagnostics callback (event, detail; never logs credentials).
@property(nonatomic, copy, nullable) void (^journal)(NSString *event, NSString *detail);

/// YES while Hardcore restrictions apply (or are pending verification for a
/// Hardcore launch): loading savestates and enabling cheats must be refused.
@property(nonatomic, readonly) BOOL hardcoreRestrictionsActive;
@property(nonatomic, readonly) BOOL active;
@property(nonatomic, readonly) BOOL gameLoaded;
@property(nonatomic, readonly) BOOL hardcoreActive;
@property(nonatomic, readonly) NSUInteger totalCount;
@property(nonatomic, readonly) NSUInteger unlockedCount;
@property(nonatomic, readonly) NSUInteger gameId;
@property(nonatomic, readonly, copy) NSString *statusSummary;

/// Thread-safe display snapshot of every achievement in the loaded game.
- (NSArray<NSDictionary *> *)snapshotAchievementItems;

/// Begins token login, Nintendo DS game identification, and 60 Hz RAM evaluation.
- (void)startWithCheatsEnabled:(BOOL)cheatsEnabled;

/// Pauses or resumes frame evaluation (pauses run rc_client_idle periodically).
- (void)setPaused:(BOOL)paused;

/// Notifies rcheevos of an in-session console reset (clears hit counts).
- (void)notifyReset;

/// Synchronously stops RAM evaluation, cancels in-flight HTTP requests, and
/// destroys rc_client_t. MUST be called before api->destroy(). Idempotent.
- (void)shutdown;

@end

NS_ASSUME_NONNULL_END
