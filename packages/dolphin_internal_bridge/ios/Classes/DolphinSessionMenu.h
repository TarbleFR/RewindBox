#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN
@interface DolphinSessionMenu : UITableViewController
@property(nonatomic, copy) NSDictionary<NSString*, NSString*>* labels;
@property(nonatomic, assign) BOOL wii;
@property(nonatomic, copy) NSString* gameTitle;
@property(nonatomic, copy, nullable) NSString* gameId;
@property(nonatomic, assign) BOOL stateActionsAvailable;
@property(nonatomic, assign) NSInteger slot;
@property(nonatomic, copy, nullable) void (^onSlotChanged)(NSInteger slot);
@property(nonatomic, copy) void (^readSettings)(BOOL wii, NSInteger slot, void (^completion)(NSDictionary* _Nullable));
@property(nonatomic, copy) void (^applySettings)(NSDictionary* request, void (^completion)(BOOL));
@property(nonatomic, copy) void (^readStates)(void (^completion)(NSDictionary* _Nullable));
@property(nonatomic, copy) void (^performStateOperation)(NSInteger slot, BOOL load, void (^completion)(BOOL));
@property(nonatomic, copy, nullable) void (^readCheats)(void (^completion)(NSDictionary* _Nullable));
@property(nonatomic, copy, nullable) void (^performCheatCommand)(
    NSDictionary* request,
    void (^completion)(BOOL success, NSDictionary* _Nullable result));
@property(nonatomic, copy, nullable) void (^readRecording)(void (^completion)(NSDictionary* _Nullable));
@property(nonatomic, copy, nullable) void (^toggleRecording)(void (^completion)(BOOL));
@property(nonatomic, copy, nullable) dispatch_block_t shareRecording;
@property(nonatomic, copy) dispatch_block_t resumeGame;
@property(nonatomic, copy) dispatch_block_t quitGame;
@property(nonatomic, copy) dispatch_block_t restartGame;
@property(nonatomic, copy, nullable) dispatch_block_t openDisplaySettings;
@property(nonatomic, copy, nullable) dispatch_block_t openShaderSettings;
@property(nonatomic, copy, nullable) dispatch_block_t openTextureSettings;
// Build 484: Touch controls page (editor and "hide with a controller").
// Without openTouchEditor the root page has no Touch controls row.
@property(nonatomic, copy, nullable) dispatch_block_t openTouchEditor;
@property(nonatomic, copy, nullable) BOOL (^readTouchHideWithController)(void);
@property(nonatomic, copy, nullable) void (^setTouchHideWithController)(BOOL hide);
@property(nonatomic, copy, nullable) BOOL (^readTouchHapticsEnabled)(void);
@property(nonatomic, copy, nullable) void (^setTouchHapticsEnabled)(BOOL enabled);
@property(nonatomic, copy, nullable) NSArray<NSDictionary*>* (^readSkinChoices)(void);
@property(nonatomic, copy, nullable) BOOL (^applySkinChoice)(NSString* _Nullable skinId);
// Netplay page (open lobby / public parties and toggle the floating multiplayer button).
@property(nonatomic, copy, nullable) dispatch_block_t openNetPlay;
@property(nonatomic, copy, nullable) BOOL (^readNetPlayButtonHidden)(void);
@property(nonatomic, copy, nullable) void (^setNetPlayButtonHidden)(BOOL hidden);
// Universal real-time game translation (RewindTranslation).
@property(nonatomic, copy, nullable) UIViewController* _Nullable (^makeTranslationSettings)(void);
@property(nonatomic, copy, nullable) NSString* _Nullable (^readTranslationSummary)(void);
// In-game RetroAchievements list (display-only).
@property(nonatomic, copy, nullable) NSString* achievementsTitle;
@property(nonatomic, copy, nullable) UIViewController* _Nullable (^makeAchievementsList)(void);
@property(nonatomic, copy, nullable) NSString* _Nullable (^readAchievementsSummary)(void);
// Optional MetalFX capability overrides (nil probes the real device/iOS at runtime).
@property(nonatomic, strong, nullable) NSNumber* metalFXSpatialAvailable;
@property(nonatomic, strong, nullable) NSNumber* metalFXFrameGenAvailable;
@property(nonatomic, strong, nullable) NSNumber* proMotion120HzAvailable;
- (void)refreshRecordingStatus;
@end
NS_ASSUME_NONNULL_END
