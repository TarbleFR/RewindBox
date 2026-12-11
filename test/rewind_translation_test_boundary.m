// Explicit no-op boundary for simulator core probes that exercise libretro cores
// without linking the Swift RewindTranslation plugin.
// The real Swift RewindTranslation module is built and tested by rewind-translation.yml
// and the full application build.
#import <rewind_translation/RewindTranslation.h>

@implementation RBTranslationScreenDescriptor

+ (instancetype)screenWithIndex:(NSInteger)screenIndex
                     sourceRect:(CGRect)sourceRect
                     outputRect:(CGRect)outputRect
                  rotationSteps:(NSInteger)rotationSteps {
    RBTranslationScreenDescriptor *d = [[RBTranslationScreenDescriptor alloc] init];
    d.screenIndex = screenIndex;
    d.sourceRect = sourceRect;
    d.outputRect = outputRect;
    d.rotationSteps = rotationSteps;
    return d;
}

@end

@implementation RBTranslationSessionHandle

+ (instancetype)attachWithEngineId:(NSString *)engineId
                            gameId:(nullable NSString *)gameId
                         gameTitle:(nullable NSString *)gameTitle
                            locale:(nullable NSString *)locale
                  overlayContainer:(UIView *)overlayContainer
                renderViewProvider:(nullable UIView * _Nullable (^)(void))renderViewProvider
         screenDescriptorsProvider:(nullable NSArray<RBTranslationScreenDescriptor *> * (^)(void))screenDescriptorsProvider {
    (void)engineId;
    (void)gameId;
    (void)gameTitle;
    (void)locale;
    (void)overlayContainer;
    (void)renderViewProvider;
    (void)screenDescriptorsProvider;
    return [[RBTranslationSessionHandle alloc] init];
}

- (BOOL)wantsFrameNow {
    return NO;
}

- (void)submitMetalTexture:(id<MTLTexture>)texture
         verticallyFlipped:(BOOL)verticallyFlipped
         screenDescriptors:(nullable NSArray<RBTranslationScreenDescriptor *> *)screens {
    (void)texture;
    (void)verticallyFlipped;
    (void)screens;
}

- (void)setNeedsLayoutUpdate {}
- (void)setPaused:(BOOL)paused { (void)paused; }
- (void)triggerManualTranslation {}

- (UIViewController *)makeSettingsViewControllerWithOnDismiss:(nullable dispatch_block_t)onDismiss {
    (void)onDismiss;
    return [[UIViewController alloc] init];
}

- (UIViewController *)makeSettingsViewControllerWithOnDismiss:(nullable dispatch_block_t)onDismiss
                                             onCloseAndResume:(nullable dispatch_block_t)onCloseAndResume {
    (void)onDismiss;
    (void)onCloseAndResume;
    return [[UIViewController alloc] init];
}

- (void)presentSettingsFromViewController:(UIViewController *)presenter
                                onDismiss:(nullable dispatch_block_t)onDismiss {
    (void)presenter;
    (void)onDismiss;
}

- (void)presentSettingsFromViewController:(UIViewController *)presenter
                                onDismiss:(nullable dispatch_block_t)onDismiss
                         onCloseAndResume:(nullable dispatch_block_t)onCloseAndResume {
    (void)presenter;
    (void)onDismiss;
    (void)onCloseAndResume;
}

- (void)invalidate {}

@end

NSString *RBTranslationMenuTitle(NSString * _Nullable locale) {
    (void)locale;
    return @"Auto Translation";
}

NSString *RBTranslationMenuSummary(NSString * _Nullable gameId, NSString * _Nullable locale) {
    (void)gameId;
    (void)locale;
    return @"Off";
}

void RBTranslationSetAppLocale(NSString * _Nullable locale) {
    (void)locale;
}
