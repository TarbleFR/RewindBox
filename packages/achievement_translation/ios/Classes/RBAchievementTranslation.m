#import "Public/RBAchievementTranslation.h"
#import <achievement_translation/achievement_translation-Swift.h>

void RBAchievementResolve(NSInteger achievementID, NSString *title, NSString *description,
                          void (^completion)(NSDictionary<NSString *, NSString *> *)) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [RBAchievementText resolveID:achievementID title:title description:description completion:completion];
    });
}

void RBAchievementPrefetch(NSArray<NSDictionary *> *achievements) {
    dispatch_async(dispatch_get_main_queue(), ^{ [RBAchievementText prefetch:achievements]; });
}

void RBAchievementPresent(UIViewController *owner, NSInteger achievementID, NSString *title,
                          NSString *description, NSString *suffix, NSTimeInterval duration, NSInteger kind,
                          UIView *(^surface)(void), BOOL (^valid)(void)) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [RBAchievementToast presentOn:owner achievementID:achievementID title:title description:description
                              suffix:suffix duration:duration kind:kind surface:surface valid:valid];
    });
}

void RBAchievementChallenge(UIViewController *owner, NSInteger achievementID, BOOL active,
                            NSString *title, NSString *description,
                            UIView *_Nullable (^ _Nullable surface)(void), BOOL (^ _Nullable valid)(void)) {
    UIView *_Nullable (^safeSurface)(void) = surface ?: ^UIView *_Nullable { return nil; };
    BOOL (^safeValid)(void) = valid ?: ^BOOL { return NO; };
    dispatch_async(dispatch_get_main_queue(), ^{
        [RBAchievementToast updateChallengeOn:owner achievementID:achievementID active:active
                                        title:title description:description
                                      surface:safeSurface valid:safeValid];
    });
}

void RBAchievementClearChallenges(UIViewController *owner) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [RBAchievementToast clearChallengesOn:owner];
    });
}

NSString *RBAchievementMenuTitle(NSString *_Nullable locale) {
    return [RBAchievementListViewController menuTitleForLocale:locale];
}

UIViewController *RBAchievementCreateListController(
    NSString *gameTitle,
    NSString *_Nullable summary,
    NSArray<NSDictionary *> *items,
    NSString *_Nullable locale,
    dispatch_block_t _Nullable onCloseAndResume) {
    return [[RBAchievementListViewController alloc] initWithGameTitle:gameTitle
                                                              summary:summary
                                                                items:items
                                                               locale:locale
                                                     onCloseAndResume:onCloseAndResume];
}
