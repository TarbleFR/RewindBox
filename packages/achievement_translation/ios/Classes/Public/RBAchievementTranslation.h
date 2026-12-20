#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN
/// Display-only. Called after the engine commits an unlock. Completion is on main.
FOUNDATION_EXPORT void RBAchievementResolve(NSInteger achievementID, NSString *title,
    NSString *description, void (^completion)(NSDictionary<NSString *, NSString *> *text));
FOUNDATION_EXPORT void RBAchievementPrefetch(NSArray<NSDictionary *> *achievements);
FOUNDATION_EXPORT void RBAchievementPresent(UIViewController *owner, NSInteger achievementID,
    NSString *title, NSString *description, NSString *suffix, NSTimeInterval duration, NSInteger kind,
    UIView *_Nullable (^surface)(void), BOOL (^valid)(void));
FOUNDATION_EXPORT void RBAchievementChallenge(UIViewController *owner, NSInteger achievementID,
    BOOL active, NSString *title, NSString *description,
    UIView *_Nullable (^ _Nullable surface)(void), BOOL (^ _Nullable valid)(void));
FOUNDATION_EXPORT void RBAchievementClearChallenges(UIViewController *owner);
FOUNDATION_EXPORT NSString *RBAchievementMenuTitle(NSString *_Nullable locale);
FOUNDATION_EXPORT UIViewController *RBAchievementCreateListController(
    NSString *gameTitle,
    NSString *_Nullable summary,
    NSArray<NSDictionary *> *items,
    NSString *_Nullable locale,
    dispatch_block_t _Nullable onCloseAndResume);
NS_ASSUME_NONNULL_END
