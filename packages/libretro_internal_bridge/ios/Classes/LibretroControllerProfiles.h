#import <Foundation/Foundation.h>

@class LibretroInputMap;

NS_ASSUME_NONNULL_BEGIN

/// Curated physical controller profile for a console (for example PSP camera
/// profiles mapping the physical right stick onto face buttons, D-pad or L/R).
/// A profile is simply a starting dictionary of overrides for
/// LibretroSettingGamepad: the user can switch profiles at any time or edit
/// individual buttons and right-stick directions afterwards.
@interface LibretroControllerProfile : NSObject

@property(nonatomic, copy, readonly) NSString *identifier;
/// LibretroLocale key for the profile's display name.
@property(nonatomic, copy, readonly) NSString *nameKey;
/// LibretroLocale key for a short summary of the profile's mappings.
@property(nonatomic, copy, readonly) NSString *summaryKey;
/// Gamepad override map ({element: canonical logical input}); empty for Standard.
@property(nonatomic, copy, readonly) NSDictionary<NSString *, NSString *> *overrides;

@end

@interface LibretroControllerProfiles : NSObject

/// Ordered list of profiles offered for `console` (empty when the console has
/// no curated profiles). Standard is always first.
+ (NSArray<LibretroControllerProfile *> *)profilesForConsole:(NSString *)console;

/// Looks up a profile by identifier for `console`; nil when absent.
+ (nullable LibretroControllerProfile *)profileWithIdentifier:(NSString *)identifier
                                                      console:(NSString *)console;

/// Built-in default controller profile for this game when the user has not
/// saved a game-specific override; nil when the game uses the console or
/// standard layout.
+ (nullable LibretroControllerProfile *)recommendedProfileForConsole:(NSString *)console
                                                           gameTitle:(nullable NSString *)gameTitle
                                                         contentPath:(nullable NSString *)contentPath;

/// Effective gamepad overrides for a running session or menu page:
///   1. `gameStored` when non-nil (explicit per-game override, including `{}`
///      when the user chose Standard for this game);
///   2. the game's built-in default profile when `gameStored` is nil and a
///      profile matches (`usingGameDefault` set to YES), so curated game
///      profiles stay active by default even when a console-level override
///      exists for other games;
///   3. `consoleStored` when non-nil (for games with no built-in default);
///   4. an empty dictionary (Standard) otherwise.
+ (NSDictionary<NSString *, NSString *> *)resolvedOverridesForGameStored:(nullable NSDictionary *)gameStored
                                                           consoleStored:(nullable NSDictionary *)consoleStored
                                                                 console:(NSString *)console
                                                               gameTitle:(nullable NSString *)gameTitle
                                                             contentPath:(nullable NSString *)contentPath
                                                        usingGameDefault:(nullable BOOL *)usingGameDefault;

/// Profile whose overrides are canonically equivalent to `overrides` for
/// `console`; nil when `overrides` represent a custom user remap.
+ (nullable LibretroControllerProfile *)matchingProfileForOverrides:(nullable NSDictionary *)overrides
                                                            console:(NSString *)console
                                                           inputMap:(nullable LibretroInputMap *)inputMap;

@end

NS_ASSUME_NONNULL_END
