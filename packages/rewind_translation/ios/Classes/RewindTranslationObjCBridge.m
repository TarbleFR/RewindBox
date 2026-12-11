#import "Public/RewindTranslation.h"
#import <rewind_translation/rewind_translation-Swift.h>

@implementation RBTranslationScreenDescriptor

+ (instancetype)screenWithIndex:(NSInteger)screenIndex
                     sourceRect:(CGRect)sourceRect
                     outputRect:(CGRect)outputRect
                  rotationSteps:(NSInteger)rotationSteps {
    RBTranslationScreenDescriptor *descriptor = [[RBTranslationScreenDescriptor alloc] init];
    descriptor.screenIndex = screenIndex;
    descriptor.sourceRect = sourceRect;
    descriptor.outputRect = outputRect;
    descriptor.rotationSteps = rotationSteps;
    return descriptor;
}

@end

static NSArray<NSArray<NSNumber *> *> *RBPackScreenDescriptors(
    NSArray<RBTranslationScreenDescriptor *> *_Nullable descriptors) {
    if (descriptors.count == 0) {
        return @[];
    }
    NSMutableArray<NSArray<NSNumber *> *> *packed = [NSMutableArray arrayWithCapacity:descriptors.count];
    for (RBTranslationScreenDescriptor *d in descriptors) {
        [packed addObject:@[
            @(d.screenIndex),
            @(d.sourceRect.origin.x),
            @(d.sourceRect.origin.y),
            @(d.sourceRect.size.width),
            @(d.sourceRect.size.height),
            @(d.outputRect.origin.x),
            @(d.outputRect.origin.y),
            @(d.outputRect.size.width),
            @(d.outputRect.size.height),
            @(d.rotationSteps),
        ]];
    }
    return packed;
}

@interface RBTranslationSessionHandle ()
@property(nonatomic, strong) RBTranslationSwiftSession *impl;
@end

@implementation RBTranslationSessionHandle

+ (instancetype)attachWithEngineId:(NSString *)engineId
                            gameId:(nullable NSString *)gameId
                         gameTitle:(nullable NSString *)gameTitle
                            locale:(nullable NSString *)locale
                  overlayContainer:(UIView *)overlayContainer
                renderViewProvider:(nullable UIView * _Nullable (^)(void))renderViewProvider
         screenDescriptorsProvider:(nullable NSArray<RBTranslationScreenDescriptor *> * (^)(void))screenDescriptorsProvider {
    RBTranslationSessionHandle *handle = [[RBTranslationSessionHandle alloc] init];
    NSArray<NSArray<NSNumber *> *> *(^packedProvider)(void) = nil;
    if (screenDescriptorsProvider != nil) {
        packedProvider = ^NSArray<NSArray<NSNumber *> *> * {
            return RBPackScreenDescriptors(screenDescriptorsProvider());
        };
    }
    handle.impl = [RBTranslationSwiftSession attachWithEngineId:engineId
                                                         gameId:gameId
                                                      gameTitle:gameTitle
                                                         locale:locale
                                               overlayContainer:overlayContainer
                                             renderViewProvider:renderViewProvider
                                          packedScreensProvider:packedProvider];
    return handle;
}

- (BOOL)wantsFrameNow {
    return [self.impl wantsFrameNow];
}

- (void)submitMetalTexture:(id<MTLTexture>)texture
         verticallyFlipped:(BOOL)verticallyFlipped
         screenDescriptors:(nullable NSArray<RBTranslationScreenDescriptor *> *)screens {
    if (![self.impl wantsFrameNow]) {
        return;
    }
    NSArray<NSArray<NSNumber *> *> *packed = screens ? RBPackScreenDescriptors(screens) : nil;
    [self.impl submitMetalTexture:texture verticallyFlipped:verticallyFlipped packedScreens:packed];
}

- (void)setNeedsLayoutUpdate {
    [self.impl setNeedsLayoutUpdate];
}

- (void)setPaused:(BOOL)paused {
    [self.impl setPaused:paused];
}

- (void)triggerManualTranslation {
    [self.impl triggerManualTranslation];
}

- (UIViewController *)makeSettingsViewControllerWithOnDismiss:(nullable dispatch_block_t)onDismiss {
    return [self.impl makeSettingsViewControllerWithOnDismiss:onDismiss onCloseAndResume:nil];
}

- (UIViewController *)makeSettingsViewControllerWithOnDismiss:(nullable dispatch_block_t)onDismiss
                                             onCloseAndResume:(nullable dispatch_block_t)onCloseAndResume {
    return [self.impl makeSettingsViewControllerWithOnDismiss:onDismiss onCloseAndResume:onCloseAndResume];
}

- (void)presentSettingsFromViewController:(UIViewController *)presenter
                                onDismiss:(nullable dispatch_block_t)onDismiss {
    [self.impl presentSettingsFromViewController:presenter onDismiss:onDismiss onCloseAndResume:nil];
}

- (void)presentSettingsFromViewController:(UIViewController *)presenter
                                onDismiss:(nullable dispatch_block_t)onDismiss
                         onCloseAndResume:(nullable dispatch_block_t)onCloseAndResume {
    [self.impl presentSettingsFromViewController:presenter
                                       onDismiss:onDismiss
                                onCloseAndResume:onCloseAndResume];
}

- (void)invalidate {
    [self.impl invalidate];
}

@end

NSString *RBTranslationMenuTitle(NSString * _Nullable locale) {
    return [RBTranslationBridgeFacade menuTitleForLocale:locale];
}

NSString *RBTranslationMenuSummary(NSString * _Nullable gameId, NSString * _Nullable locale) {
    return [RBTranslationBridgeFacade menuSummaryForGameId:gameId locale:locale];
}

void RBTranslationSetAppLocale(NSString * _Nullable locale) {
    [RBTranslationBridgeFacade setAppLocale:locale];
}
