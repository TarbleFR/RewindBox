#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Build 485: HD textures page (ARMSX2TexturePage.h, private to the pod).
@protocol ARMSX2TextureHost;

typedef void (^Armsx2SessionReadSnapshot)(
    void (^completion)(NSDictionary<NSString*, id>* _Nullable snapshot));
typedef void (^Armsx2SessionCommand)(
    NSString* command, id _Nullable value,
    void (^completion)(BOOL success, NSString* message));
typedef void (^Armsx2SessionReadGraphicsHacks)(
    void (^completion)(NSDictionary<NSString*, id>* _Nullable state));
typedef void (^Armsx2SessionGraphicsHackCommand)(
    NSString* key, NSInteger value,
    void (^completion)(BOOL success, NSString* message));
typedef void (^Armsx2SessionReadPatches)(
    void (^completion)(NSDictionary<NSString*, id>* _Nullable state));
typedef void (^Armsx2SessionPatchCommand)(
    NSString* name, NSInteger value,
    void (^completion)(BOOL success, NSString* message));
// ABI 10: Complete Metal / Vulkan / GS graphics settings.
typedef void (^Armsx2SessionReadGraphicsSettings)(
    void (^completion)(NSDictionary<NSString*, id>* _Nullable state));
typedef void (^Armsx2SessionGraphicsSettingCommand)(
    NSString* key, NSString* _Nullable value, NSUInteger scope,
    void (^completion)(BOOL success, NSString* message));

/// Full-screen in-game settings architecture for embedded ARMSX2.
///
/// The navigation model intentionally mirrors DolphinSessionMenu: an
/// inset-grouped root page, pushed sub-pages, checkmarked choice pages, and
/// explicit Resume/Quit actions while the game view remains attached below.
@interface Armsx2SessionMenu : UITableViewController
@property(nonatomic, copy) NSString* gameTitle;
@property(nonatomic, copy) NSString* localeIdentifier;
@property(nonatomic, copy) Armsx2SessionReadSnapshot readSnapshot;
@property(nonatomic, copy) Armsx2SessionCommand performCommand;
@property(nonatomic, copy) Armsx2SessionReadGraphicsHacks readGraphicsHacks;
@property(nonatomic, copy) Armsx2SessionGraphicsHackCommand performGraphicsHack;
@property(nonatomic, copy, nullable) Armsx2SessionReadGraphicsSettings readGraphicsSettings;
@property(nonatomic, copy, nullable) Armsx2SessionGraphicsSettingCommand performGraphicsSetting;
@property(nonatomic, copy) Armsx2SessionReadPatches readPatches;
@property(nonatomic, copy) void (^importCheats)(NSDictionary*, void (^)(NSDictionary*));
@property(nonatomic, copy) Armsx2SessionPatchCommand performPatchCommand;
/// Build 485: the running game's HD textures; nil hides nothing but disables the row.
@property(nonatomic, strong, nullable) id<ARMSX2TextureHost> textureHost;
// Universal real-time game translation (RewindTranslation).
@property(nonatomic, copy, nullable) UIViewController* _Nullable (^makeTranslationSettings)(void);
@property(nonatomic, copy, nullable) NSString* _Nullable (^readTranslationSummary)(void);
// In-game RetroAchievements list (display-only).
@property(nonatomic, copy, nullable) NSString* achievementsTitle;
@property(nonatomic, copy, nullable) UIViewController* _Nullable (^makeAchievementsList)(void);
@property(nonatomic, copy, nullable) NSString* _Nullable (^readAchievementsSummary)(void);
@property(nonatomic, copy) dispatch_block_t resumeGame;
@property(nonatomic, copy) dispatch_block_t quitGame;
@end

NS_ASSUME_NONNULL_END
