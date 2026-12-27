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

void RBLiveTelemetryBootstrap(void) {}

uint64_t RBLiveTelemetryMonotonicNs(void) {
    return 0;
}

BOOL RBLiveTelemetryIsCaptureActive(NSString *engine) {
    (void)engine;
    return NO;
}

NSInteger RBLiveTelemetryDiagnosticLevel(NSString *engine) {
    (void)engine;
    return 0;
}

uint64_t RBLiveTelemetryBeginSession(NSString *engine,
                                     NSString *backend,
                                     NSString * _Nullable titleId,
                                     NSString * _Nullable titleName,
                                     NSString * _Nullable journalRelativePath,
                                     NSString * _Nullable capabilitiesCsv) {
    (void)engine; (void)backend; (void)titleId; (void)titleName; (void)journalRelativePath; (void)capabilitiesCsv;
    return 0;
}

void RBLiveTelemetryUpdateContext(uint64_t generation,
                                  NSString * _Nullable backend,
                                  NSString * _Nullable titleId,
                                  NSString * _Nullable titleName,
                                  NSString * _Nullable capabilitiesCsv) {
    (void)generation; (void)backend; (void)titleId; (void)titleName; (void)capabilitiesCsv;
}

void RBLiveTelemetryEmitEvent(uint64_t generation,
                              NSString *kind,
                              NSString *payloadJson,
                              NSString * _Nullable unavailableCsv) {
    (void)generation; (void)kind; (void)payloadJson; (void)unavailableCsv;
}

void RBLiveTelemetryRecordSignpost(uint64_t generation,
                                   NSString *category,
                                   NSString *name,
                                   uint64_t startMonoNs,
                                   uint64_t durationNs,
                                   NSString * _Nullable outcome) {
    (void)generation; (void)category; (void)name; (void)startMonoNs; (void)durationNs; (void)outcome;
}

void RBLiveTelemetryObserveMetalCommandBuffer(uint64_t generation,
                                              id<MTLCommandBuffer> commandBuffer,
                                              id<CAMetalDrawable> _Nullable drawable,
                                              double drawableWaitMs,
                                              double submitMs,
                                              BOOL duplicated,
                                              BOOL interpolated) {
    (void)generation; (void)commandBuffer; (void)drawable; (void)drawableWaitMs; (void)submitMs;
    (void)duplicated; (void)interpolated;
}

NSString * _Nullable RBLiveTelemetryDrainPresentationJSON(uint64_t generation) {
    (void)generation;
    return nil;
}

void RBLiveTelemetryEndSession(uint64_t generation) {
    (void)generation;
}

BOOL RBLiveTelemetryClaimMetricKitFingerprint(NSString *fingerprint) {
    (void)fingerprint;
    return NO;
}

bool RBLiveTelemetryC_IsCaptureActive(const char *engine) {
    (void)engine;
    return false;
}

uint64_t RBLiveTelemetryC_BeginSession(const char *engine,
                                       const char *backend,
                                       const char * _Nullable titleId,
                                       const char * _Nullable titleName,
                                       const char * _Nullable journalRelativePath,
                                       const char * _Nullable capabilitiesCsv) {
    (void)engine; (void)backend; (void)titleId; (void)titleName; (void)journalRelativePath; (void)capabilitiesCsv;
    return 0;
}

void RBLiveTelemetryC_UpdateContext(uint64_t generation,
                                    const char * _Nullable backend,
                                    const char * _Nullable titleId,
                                    const char * _Nullable titleName,
                                    const char * _Nullable capabilitiesCsv) {
    (void)generation; (void)backend; (void)titleId; (void)titleName; (void)capabilitiesCsv;
}

void RBLiveTelemetryC_EmitEvent(uint64_t generation,
                                const char *kind,
                                const char *payloadJson,
                                const char * _Nullable unavailableCsv) {
    (void)generation; (void)kind; (void)payloadJson; (void)unavailableCsv;
}

void RBLiveTelemetryC_RecordSignpost(uint64_t generation,
                                     const char *category,
                                     const char *name,
                                     uint64_t startMonoNs,
                                     uint64_t durationNs,
                                     const char * _Nullable outcome) {
    (void)generation; (void)category; (void)name; (void)startMonoNs; (void)durationNs; (void)outcome;
}

void RBLiveTelemetryC_EndSession(uint64_t generation) {
    (void)generation;
}

#ifndef RB_USE_REAL_VIDEO_RECORDER
NSNotificationName const RBVideoRecordingStateDidChangeNotification =
    @"RBVideoRecordingStateDidChangeNotification";

@implementation RBVideoRecordingController
+ (instancetype)sharedController {
    static RBVideoRecordingController *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[RBVideoRecordingController alloc] init]; });
    return s;
}
- (instancetype)init { return [self initWithCaptureSource:(id<RBVideoRecordingCaptureSource>)[NSObject new]]; }
- (instancetype)initWithCaptureSource:(id<RBVideoRecordingCaptureSource>)source {
    (void)source;
    return [super init];
}
- (RBVideoRecordingState)state { return RBVideoRecordingStateIdle; }
- (BOOL)isActive { return NO; }
- (NSURL *)lastRecordingURL { return nil; }
- (NSString *)activeEngineFolder { return nil; }
- (NSString *)lastEngineFolder { return nil; }
- (NSDictionary<NSString *, NSNumber *> *)statistics {
    return @{@"captured": @0, @"encoded": @0, @"duplicated": @0, @"dropped": @0, @"fps": @60,
             @"zeroCopyFrames": @0, @"fallbackFrames": @0};
}
- (void)startForEngine:(NSString *)engineFolder completion:(void (^)(NSError * _Nullable))completion {
    (void)engineFolder;
    if (completion) completion(nil);
}
- (void)stopWithCompletion:(void (^)(NSURL * _Nullable, NSError * _Nullable))completion {
    if (completion) completion(nil, nil);
}
- (void)stopIfActiveForEngine:(nullable NSString *)engineFolder { (void)engineFolder; }
- (nullable NSURL *)lastRecordingURLForEngine:(nullable NSString *)engineFolder {
    (void)engineFolder;
    return nil;
}
@end

NSString *RBRecordingMenuTitle(NSString * _Nullable locale) {
    (void)locale;
    return @"Video recording";
}

NSString *RBRecordingMenuSummary(NSString * _Nullable locale) {
    (void)locale;
    return @"60 fps";
}

@implementation RBRecordingMenuViewController
+ (instancetype)controllerForEngine:(NSString *)engineFolder
                             locale:(nullable NSString *)locale
                   onCloseAndResume:(nullable dispatch_block_t)onCloseAndResume {
    (void)engineFolder; (void)locale; (void)onCloseAndResume;
    return [[RBRecordingMenuViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
}
@end
#endif
