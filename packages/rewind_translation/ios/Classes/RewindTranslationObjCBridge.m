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

// =============================================================================
// RewindBox Native LiveDebug Telemetry (v2)
// =============================================================================

static NSArray<NSString *> * _Nullable RBSplitCapabilitiesCsv(NSString * _Nullable csv) {
    if (csv.length == 0) return nil;
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *part in [csv componentsSeparatedByString:@","]) {
        NSString *trimmed = [part stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (trimmed.length > 0) [out addObject:trimmed];
    }
    return out;
}

void RBLiveTelemetryBootstrap(void) {
    [RBLiveTelemetryHub.shared bootstrap];
}

uint64_t RBLiveTelemetryMonotonicNs(void) {
    return [RBLiveTelemetryHub monotonicNs];
}

BOOL RBLiveTelemetryIsCaptureActive(NSString *engine) {
    return [RBLiveTelemetryHub.shared isCaptureActiveForEngine:engine ?: @"RewindBox"];
}

NSInteger RBLiveTelemetryDiagnosticLevel(NSString *engine) {
    return [RBLiveTelemetryHub.shared diagnosticLevelForEngine:engine ?: @"RewindBox"];
}

uint64_t RBLiveTelemetryBeginSession(NSString *engine,
                                     NSString *backend,
                                     NSString * _Nullable titleId,
                                     NSString * _Nullable titleName,
                                     NSString * _Nullable journalRelativePath,
                                     NSString * _Nullable capabilitiesCsv) {
    return [RBLiveTelemetryHub.shared beginSessionWithEngine:engine ?: @"RewindBox"
                                                     backend:backend ?: @"metal"
                                                     titleId:titleId
                                                   titleName:titleName
                                         journalRelativePath:journalRelativePath
                                                capabilities:RBSplitCapabilitiesCsv(capabilitiesCsv)];
}

void RBLiveTelemetryUpdateContext(uint64_t generation,
                                  NSString * _Nullable backend,
                                  NSString * _Nullable titleId,
                                  NSString * _Nullable titleName,
                                  NSString * _Nullable capabilitiesCsv) {
    [RBLiveTelemetryHub.shared updateContextWithGeneration:generation
                                                   backend:backend
                                                   titleId:titleId
                                                 titleName:titleName
                                              capabilities:RBSplitCapabilitiesCsv(capabilitiesCsv)];
}

void RBLiveTelemetryEmitEvent(uint64_t generation,
                              NSString *kind,
                              NSString *payloadJson,
                              NSString * _Nullable unavailableCsv) {
    [RBLiveTelemetryHub.shared emitEventJSONWithGeneration:generation
                                                      kind:kind ?: @"telemetry_window"
                                               payloadJson:payloadJson ?: @"{}"
                                            unavailableCsv:unavailableCsv];
}

void RBLiveTelemetryRecordSignpost(uint64_t generation,
                                   NSString *category,
                                   NSString *name,
                                   uint64_t startMonoNs,
                                   uint64_t durationNs,
                                   NSString * _Nullable outcome) {
    [RBLiveTelemetryHub.shared recordSignpostWithGeneration:generation
                                                   category:category ?: @"load"
                                                       name:name ?: @"span"
                                                startMonoNs:startMonoNs
                                                 durationNs:durationNs
                                                    outcome:outcome];
}

void RBLiveTelemetryObserveMetalCommandBuffer(uint64_t generation,
                                              id<MTLCommandBuffer> commandBuffer,
                                              id<CAMetalDrawable> _Nullable drawable,
                                              double drawableWaitMs,
                                              double submitMs,
                                              BOOL duplicated,
                                              BOOL interpolated) {
    [RBLiveTelemetryHub.shared observeMetalCommandBufferWithGeneration:generation
                                                         commandBuffer:commandBuffer
                                                              drawable:drawable
                                                        drawableWaitMs:drawableWaitMs
                                                              submitMs:submitMs
                                                            duplicated:duplicated
                                                          interpolated:interpolated];
}

NSString * _Nullable RBLiveTelemetryDrainPresentationJSON(uint64_t generation) {
    return [RBLiveTelemetryHub.shared drainPresentationJSONWithGeneration:generation];
}

void RBLiveTelemetryEndSession(uint64_t generation) {
    [RBLiveTelemetryHub.shared endSessionWithGeneration:generation];
}

BOOL RBLiveTelemetryClaimMetricKitFingerprint(NSString *fingerprint) {
    return [RBLiveTelemetryHub.shared claimMetricKitFingerprint:fingerprint ?: @""];
}

static NSString * _Nullable RBStrOrNil(const char * _Nullable raw) {
    if (raw == NULL || raw[0] == '\0') return nil;
    return [NSString stringWithUTF8String:raw];
}

bool RBLiveTelemetryC_IsCaptureActive(const char *engine) {
    return RBLiveTelemetryIsCaptureActive(RBStrOrNil(engine) ?: @"RewindBox") ? true : false;
}

uint64_t RBLiveTelemetryC_BeginSession(const char *engine,
                                       const char *backend,
                                       const char * _Nullable titleId,
                                       const char * _Nullable titleName,
                                       const char * _Nullable journalRelativePath,
                                       const char * _Nullable capabilitiesCsv) {
    return RBLiveTelemetryBeginSession(
        RBStrOrNil(engine) ?: @"RewindBox",
        RBStrOrNil(backend) ?: @"metal",
        RBStrOrNil(titleId),
        RBStrOrNil(titleName),
        RBStrOrNil(journalRelativePath),
        RBStrOrNil(capabilitiesCsv));
}

void RBLiveTelemetryC_UpdateContext(uint64_t generation,
                                    const char * _Nullable backend,
                                    const char * _Nullable titleId,
                                    const char * _Nullable titleName,
                                    const char * _Nullable capabilitiesCsv) {
    RBLiveTelemetryUpdateContext(
        generation,
        RBStrOrNil(backend),
        RBStrOrNil(titleId),
        RBStrOrNil(titleName),
        RBStrOrNil(capabilitiesCsv));
}

void RBLiveTelemetryC_EmitEvent(uint64_t generation,
                                const char *kind,
                                const char *payloadJson,
                                const char * _Nullable unavailableCsv) {
    RBLiveTelemetryEmitEvent(
        generation,
        RBStrOrNil(kind) ?: @"telemetry_window",
        RBStrOrNil(payloadJson) ?: @"{}",
        RBStrOrNil(unavailableCsv));
}

void RBLiveTelemetryC_RecordSignpost(uint64_t generation,
                                     const char *category,
                                     const char *name,
                                     uint64_t startMonoNs,
                                     uint64_t durationNs,
                                     const char * _Nullable outcome) {
    RBLiveTelemetryRecordSignpost(
        generation,
        RBStrOrNil(category) ?: @"load",
        RBStrOrNil(name) ?: @"span",
        startMonoNs,
        durationNs,
        RBStrOrNil(outcome));
}

void RBLiveTelemetryC_EndSession(uint64_t generation) {
    RBLiveTelemetryEndSession(generation);
}
