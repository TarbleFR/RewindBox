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

/// Curated profile recommended automatically for this game when the user has
/// not saved a controller layout at game or console scope; nil when the game
/// should stay on the standard layout.
+ (nullable LibretroControllerProfile *)recommendedProfileForConsole:(NSString *)console
                                                           gameTitle:(nullable NSString *)gameTitle
                                                         contentPath:(nullable NSString *)contentPath;

/// Effective gamepad overrides for a running session or menu page:
///   1. `stored` when non-nil (game or console override, including an explicit
///      empty dictionary when the user chose Standard);
///   2. the game's recommended profile when `stored` is nil and a profile
///      matches (`usingRecommended` set to YES);
///   3. an empty dictionary otherwise.
+ (NSDictionary<NSString *, NSString *> *)resolvedOverridesForStored:(nullable NSDictionary *)stored
                                                             console:(NSString *)console
                                                           gameTitle:(nullable NSString *)gameTitle
                                                         contentPath:(nullable NSString *)contentPath
                                                    usingRecommended:(nullable BOOL *)usingRecommended;

/// Profile whose overrides are canonically equivalent to `overrides` for
/// `console`; nil when `overrides` represent a custom user remap.
+ (nullable LibretroControllerProfile *)matchingProfileForOverrides:(nullable NSDictionary *)overrides
                                                            console:(NSString *)console
                                                           inputMap:(nullable LibretroInputMap *)inputMap;

@end

NS_ASSUME_NONNULL_END
