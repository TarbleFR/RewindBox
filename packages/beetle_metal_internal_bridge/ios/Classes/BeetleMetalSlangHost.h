// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Unified RetroArch Slang Shader Host for BeetleMetalCore:
//   - Shares Library/Application Support/NeoStation/Shaders/libretro (neo_shader_kit)
//   - Reads/writes shader.enabled & shader.preset ("slang:<id>") in Config/Frontend/psx.json
//   - Compiles presets off the main/emulation thread and attaches BeetleMetalCore's
//     set_slang_hook (Metal 3 direct & Metal 4 cross-queue MTLSharedEvent bridged).
//   - Zero overhead when disabled (hook detached -> nullptr).

#pragma once

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#import "BeetleMetalCoreABI.h"

NS_ASSUME_NONNULL_BEGIN

@interface BeetleMetalSlangHost : NSObject

- (instancetype)initWithCoreAPI:(const NeoBeetleMetalAPI *)api
                       instance:(NeoBeetleMetalInstance *)instance
                    frontendDir:(nullable NSString *)frontendDir
                        gameKey:(nullable NSString *)gameKey NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// Currently selected Slang catalog identifier (e.g. "crt/crt-easymode.slangp"), or nil when off.
@property(nonatomic, readonly, copy, nullable) NSString *activePresetId;

/// Human-readable display name of the active Slang shader (or nil when off).
@property(nonatomic, readonly, copy, nullable) NSString *activePresetName;

/// YES while a preset is compiling asynchronously.
@property(nonatomic, readonly) BOOL compiling;

/// Last compilation / download error message (if any).
@property(nonatomic, readonly, copy, nullable) NSString *lastErrorMessage;

/// YES when the current game has its own shader override in psx.json.
@property(nonatomic, readonly) BOOL hasGameSpecificShader;

/// Called on the main queue whenever active preset, compilation state, or downloads change.
@property(nonatomic, copy, nullable) void (^onStateChanged)(void);

/// UI locale tag used for error messages (defaults to English when nil/empty).
@property(nonatomic, copy, nullable) NSString *localeTag;

/// Reads saved Slang selection from Config/Frontend/psx.json and compiles/attaches if enabled.
- (void)restoreSavedShaderOnBoot;

/// Disables Slang shader, detaches hook (0 ms overhead), and persists to psx.json.
- (void)disableShaderWithGameScope:(BOOL)gameScope;

/// Activates an installed Slang preset (catalog identifier without "slang:" prefix) and persists.
- (void)activateInstalledPreset:(NSString *)catalogId gameScope:(BOOL)gameScope;

/// Downloads (if needed) via NeoShaderStorage with SHA-256 verification, then activates.
- (void)installAndActivateCatalogId:(NSString *)catalogId gameScope:(BOOL)gameScope;

/// Returns installed Slang presets from shared neo_shader_kit storage:
/// each dict has `id`, `name`, `category`.
- (NSArray<NSDictionary<NSString *, NSString *> *> *)installedPresets;

/// Returns catalog categories available in the unified slang-shaders catalog.
- (NSArray<NSString *> *)catalogCategories;

/// Returns catalog entries in `category`: each dict has `id`, `name`, `category`,
/// `installed` (NSNumber BOOL), `installing` (NSNumber BOOL), `bytes` (NSNumber).
- (NSArray<NSDictionary<NSString *, id> *> *)catalogEntriesInCategory:(NSString *)category;

/// Detaches the native hook cleanly before unload_game / destroy.
- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
