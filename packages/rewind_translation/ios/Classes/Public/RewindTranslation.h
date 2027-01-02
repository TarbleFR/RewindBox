#import <CoreMedia/CoreMedia.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <ReplayKit/ReplayKit.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Normalized screen descriptor for single-screen and multi-screen consoles (DS / 3DS).
/// Both rects use top-left origin normalized coordinates in [0, 1].
@interface RBTranslationScreenDescriptor : NSObject

@property(nonatomic, assign) NSInteger screenIndex;
/// Crop rectangle inside the raw game texture / capture surface (0..1, top-left origin).
@property(nonatomic, assign) CGRect sourceRect;
/// Destination rectangle inside the overlay container view (0..1, top-left origin).
@property(nonatomic, assign) CGRect outputRect;
/// Counter-clockwise 90-degree rotation steps (0, 1, 2, 3) applied by the presenter.
@property(nonatomic, assign) NSInteger rotationSteps;

+ (instancetype)screenWithIndex:(NSInteger)screenIndex
                     sourceRect:(CGRect)sourceRect
                     outputRect:(CGRect)outputRect
                  rotationSteps:(NSInteger)rotationSteps;

@end

/// Universal real-time translation session owned by an engine bridge (one per running game).
/// Thread safety:
/// - `wantsFrameNow` and `submitMetalTexture:screenDescriptors:` are safe on render/emulation threads.
/// - All UI/lifecycle methods must be called on the main thread (or safely dispatch internally).
/// - When translation is disabled, `wantsFrameNow` returns NO with zero persistent allocations.
@interface RBTranslationSessionHandle : NSObject

/// Attaches a real-time translation session to a host game overlay container.
+ (instancetype)attachWithEngineId:(NSString *)engineId
                            gameId:(nullable NSString *)gameId
                         gameTitle:(nullable NSString *)gameTitle
                            locale:(nullable NSString *)locale
                  overlayContainer:(UIView *)overlayContainer
                renderViewProvider:(nullable UIView * _Nullable (^)(void))renderViewProvider
         screenDescriptorsProvider:(nullable NSArray<RBTranslationScreenDescriptor *> * (^)(void))screenDescriptorsProvider;

/// Fast atomic check safe from any emulation/render thread.
/// Returns NO immediately when disabled, paused, throttled, or idle in manual mode.
- (BOOL)wantsFrameNow;

/// Non-blocking submission of a raw pre-interpolation Metal texture (e.g. Libretro, MeloNX).
/// Schedules an asynchronous GPU downscale on an internal utility queue without blocking the caller.
- (void)submitMetalTexture:(id<MTLTexture>)texture
         verticallyFlipped:(BOOL)verticallyFlipped
         screenDescriptors:(nullable NSArray<RBTranslationScreenDescriptor *> *)screens;

/// Notifies the session that orientation, drawable size, or screen layout changed.
- (void)setNeedsLayoutUpdate;

/// Pauses or resumes continuous frame analysis (e.g. while an in-game menu is presented).
- (void)setPaused:(BOOL)paused;

/// Requests one immediate translation pass (manual mode or explicit on-demand trigger).
- (void)triggerManualTranslation;

/// Creates the native RewindBox "Traduction automatique" settings view controller for this game.
- (UIViewController *)makeSettingsViewControllerWithOnDismiss:(nullable dispatch_block_t)onDismiss;

/// Creates the settings view controller with an explicit engine close-menu-and-resume callback
/// invoked when the user taps "Traduire l'écran maintenant" so the parent engine menu closes
/// cleanly and emulation resumes before capturing the game screen.
- (UIViewController *)makeSettingsViewControllerWithOnDismiss:(nullable dispatch_block_t)onDismiss
                                             onCloseAndResume:(nullable dispatch_block_t)onCloseAndResume;

/// Presents the settings menu modally from `presenter` inside a dark RewindBox navigation sheet.
- (void)presentSettingsFromViewController:(UIViewController *)presenter
                                onDismiss:(nullable dispatch_block_t)onDismiss;

/// Presents the settings menu modally with an explicit close-and-resume callback.
- (void)presentSettingsFromViewController:(UIViewController *)presenter
                                onDismiss:(nullable dispatch_block_t)onDismiss
                         onCloseAndResume:(nullable dispatch_block_t)onCloseAndResume;

/// Detaches overlay, cancels in-flight work, flushes numeric metrics, and frees transient buffers.
- (void)invalidate;

@end

/// Localized title for the in-game menu entry ("Traduction automatique" in fr, etc., 12 locales).
FOUNDATION_EXPORT NSString *RBTranslationMenuTitle(NSString * _Nullable locale);

/// Short localized summary for the in-game menu detail row (e.g. "Activée • Auto → FR").
FOUNDATION_EXPORT NSString *RBTranslationMenuSummary(NSString * _Nullable gameId, NSString * _Nullable locale);

/// Mirrors the RewindBox UI locale from Flutter settings.
FOUNDATION_EXPORT void RBTranslationSetAppLocale(NSString * _Nullable locale);

// =============================================================================
// RewindBox Native LiveDebug Telemetry (v2)
// =============================================================================

/// Starts the shared app-health monitor, lease/ack watcher, and MetricKit deduplicator.
FOUNDATION_EXPORT void RBLiveTelemetryBootstrap(void);

/// Device monotonic clock in nanoseconds (`mach_continuous_time`).
FOUNDATION_EXPORT uint64_t RBLiveTelemetryMonotonicNs(void);

/// Returns YES when an active AFC LiveDebug lease covers `engine` (or "RewindBox"/"all").
FOUNDATION_EXPORT BOOL RBLiveTelemetryIsCaptureActive(NSString *engine);

/// Returns active diagnostic level for `engine`: 0=none, 1=standard, 2=detailed, 3=advanced.
FOUNDATION_EXPORT NSInteger RBLiveTelemetryDiagnosticLevel(NSString *engine);

/// Registers a live engine telemetry session and emits `capture_context`. Returns generation (> 0).
FOUNDATION_EXPORT uint64_t RBLiveTelemetryBeginSession(NSString *engine,
                                                       NSString *backend,
                                                       NSString * _Nullable titleId,
                                                       NSString * _Nullable titleName,
                                                       NSString * _Nullable journalRelativePath,
                                                       NSString * _Nullable capabilitiesCsv);

/// Updates runtime context (backend/title/capabilities) for an active generation.
FOUNDATION_EXPORT void RBLiveTelemetryUpdateContext(uint64_t generation,
                                                    NSString * _Nullable backend,
                                                    NSString * _Nullable titleId,
                                                    NSString * _Nullable titleName,
                                                    NSString * _Nullable capabilitiesCsv);

/// Enqueues a structured JSON payload (`kind` e.g. "telemetry_window", "capture_context", "session_end").
FOUNDATION_EXPORT void RBLiveTelemetryEmitEvent(uint64_t generation,
                                                NSString *kind,
                                                NSString *payloadJson,
                                                NSString * _Nullable unavailableCsv);

/// Records an `OSSignposter` span and buffers it for LiveDebug when capture is active.
FOUNDATION_EXPORT void RBLiveTelemetryRecordSignpost(uint64_t generation,
                                                     NSString *category,
                                                     NSString *name,
                                                     uint64_t startMonoNs,
                                                     uint64_t durationNs,
                                                     NSString * _Nullable outcome);

/// Non-blocking Metal command buffer + `CAMetalDrawable.addPresentedHandler` observation when capture is active.
FOUNDATION_EXPORT void RBLiveTelemetryObserveMetalCommandBuffer(uint64_t generation,
                                                                id<MTLCommandBuffer> commandBuffer,
                                                                id<CAMetalDrawable> _Nullable drawable,
                                                                double drawableWaitMs,
                                                                double submitMs,
                                                                BOOL duplicated,
                                                                BOOL interpolated);

/// Drains buffered Metal presentation summary JSON for `generation` (nil when empty/inactive).
FOUNDATION_EXPORT NSString * _Nullable RBLiveTelemetryDrainPresentationJSON(uint64_t generation);

/// Closes an engine telemetry generation and flushes buffered events asynchronously.
FOUNDATION_EXPORT void RBLiveTelemetryEndSession(uint64_t generation);

/// Deduplicates MetricKit payloads across the app and engine bridges. Returns YES once per fingerprint.
FOUNDATION_EXPORT BOOL RBLiveTelemetryClaimMetricKitFingerprint(NSString *fingerprint);

// Pure-C entry points for dynamic lookup from bridges without direct pod dependency (e.g. AzaharMetal).
FOUNDATION_EXPORT bool RBLiveTelemetryC_IsCaptureActive(const char *engine);
FOUNDATION_EXPORT uint64_t RBLiveTelemetryC_BeginSession(const char *engine,
                                                         const char *backend,
                                                         const char * _Nullable titleId,
                                                         const char * _Nullable titleName,
                                                         const char * _Nullable journalRelativePath,
                                                         const char * _Nullable capabilitiesCsv);
FOUNDATION_EXPORT void RBLiveTelemetryC_UpdateContext(uint64_t generation,
                                                      const char * _Nullable backend,
                                                      const char * _Nullable titleId,
                                                      const char * _Nullable titleName,
                                                      const char * _Nullable capabilitiesCsv);
FOUNDATION_EXPORT void RBLiveTelemetryC_EmitEvent(uint64_t generation,
                                                  const char *kind,
                                                  const char *payloadJson,
                                                  const char * _Nullable unavailableCsv);
FOUNDATION_EXPORT void RBLiveTelemetryC_RecordSignpost(uint64_t generation,
                                                       const char *category,
                                                       const char *name,
                                                       uint64_t startMonoNs,
                                                       uint64_t durationNs,
                                                       const char * _Nullable outcome);
FOUNDATION_EXPORT void RBLiveTelemetryC_EndSession(uint64_t generation);

// =============================================================================
// RewindBox Unified Native Performance HUD (3DS AzaharMetal Style)
// =============================================================================

/// Snapshot of real-time engine metrics rendered by RBPerformanceHudView.
/// Numeric properties initialize to -1 so unset metrics are never shown as 0.
@interface RBPerformanceHudSnapshot : NSObject

@property(nonatomic, copy, nullable) NSString *engineName;
/// Native game frame rate (FPS). < 0 indicates unavailable; 0 renders warming/stalled state.
@property(nonatomic, assign) double fps;
/// Presented/interpolated FPS when frame generation is active (<= 0 when inactive).
@property(nonatomic, assign) double presentedFps;
/// Console target frame rate in FPS (e.g. 50.0 PAL, 59.94/60.0 NTSC; <= 0 when unknown).
@property(nonatomic, assign) double targetFps;
/// Active display refresh rate in Hz (e.g. 60.0 or 120.0 ProMotion; <= 0 omits Hz from timing line).
@property(nonatomic, assign) double displayRefreshHz;
/// Emulation speed percentage (e.g. 100.0). < 0 omits percentage from the primary line.
@property(nonatomic, assign) double speedPercent;
/// Scale or internal resolution label (e.g. @"4×", @"4× MFX", @"1920×1584").
@property(nonatomic, copy, nullable) NSString *resolutionText;
/// CPU execution engine badge (e.g. @"JIT", @"FI", @"CIR", @"INT", @"LLVM").
@property(nonatomic, copy, nullable) NSString *cpuModeText;
/// Graphics backend/API badge (e.g. @"M4", @"M3", @"MTL", @"VK", @"GL", @"MVK", @"SW").
@property(nonatomic, copy, nullable) NSString *graphicsApiText;
/// Explicit timing line override; nil formats structured GPU/Frame/CPU/p99 values below.
@property(nonatomic, copy, nullable) NSString *timingText;
/// GPU frame time in milliseconds (< 0 if not measured).
@property(nonatomic, assign) double gpuMs;
/// Self-calibrated estimate of GPU frame time at maximum GPU clock in milliseconds
/// (compensating iOS DVFS downclocking; < 0 when unavailable or uncalibrated).
@property(nonatomic, assign) double gpuEffectiveMaxClockMs;
/// 99th-percentile frame time in milliseconds (< 0 if not measured).
@property(nonatomic, assign) double p99Ms;
/// Emulation/frame duration in milliseconds (< 0 if not measured).
@property(nonatomic, assign) double frameMs;
/// Host or guest CPU utilization percentage (< 0 if not measured).
@property(nonatomic, assign) double cpuPercent;
/// Guest GPU utilization percentage (< 0 if not measured).
@property(nonatomic, assign) double gpuPercent;
/// Resident/footprint RAM in MB (<= 0 falls back to +[RBPerformanceHudView processFootprintMB]).
@property(nonatomic, assign) double ramMb;
/// Optional extra system badge placed between RAM and thermal state (e.g. @"Swap 0.50 Go").
@property(nonatomic, copy, nullable) NSString *secondarySystemText;
/// Highlights secondarySystemText in green when YES (neutral muted white otherwise).
@property(nonatomic, assign) BOOL highlightSecondarySystem;
/// NSProcessInfoThermalState (0..3). < 0 queries NSProcessInfo.processInfo.thermalState.
@property(nonatomic, assign) NSInteger thermalState;
/// Optional locale identifier for localized thermal labels and decimal formatting.
@property(nonatomic, copy, nullable) NSString *localeIdentifier;

@end

/// Unified translucent dark performance card with 3 monospace metric rows + 60-sample FPS curve
/// and dashed 60/30 FPS guidelines (matching RewindBox's 3DS AzaharMetal HUD).
@interface RBPerformanceHudView : UIView

@property(nonatomic, assign, readonly) NSUInteger sampleCount;
@property(nonatomic, copy, nullable) NSString *engineName;
@property(nonatomic, copy, nullable) NSString *localeIdentifier;
@property(nonatomic, copy) NSString *primaryAccessibilityIdentifier;
@property(nonatomic, copy) NSString *timingAccessibilityIdentifier;
@property(nonatomic, copy) NSString *systemAccessibilityIdentifier;

- (void)reset;
- (void)updateWithSnapshot:(RBPerformanceHudSnapshot *)snapshot;
/// Records a measured frame interval (ms) into a 120-sample ring buffer and updates computedP99Ms.
- (void)recordFrameTimeMs:(double)frameTimeMs;
- (double)computedP99Ms;

+ (double)processFootprintMB;
+ (double)processCpuSeconds;
+ (NSString *)thermalDisplayNameForState:(NSInteger)state localeIdentifier:(nullable NSString *)localeIdentifier;
+ (UIColor *)thermalColorForState:(NSInteger)state;
+ (UIColor *)fpsColorForValue:(double)fps;
/// Colors the FPS badge and graph curve from emulation speed percentage when
/// available (>= 95% green, >= 75% yellow, < 75% red) so native 50 Hz PAL and
/// 25/30 FPS games running at 100% speed stay green; falls back to raw FPS
/// thresholds when speedPercent <= 0 or unavailable.
+ (UIColor *)fpsColorForValue:(double)fps speedPercent:(double)speedPercent;

@end

/// Self-calibrated, SoC-agnostic GPU DVFS clock-scale estimator.
///
/// Tracks a constant-work-per-frame GPU reference pass (for example a fullscreen
/// `present`, `post`, or `gpu_fi` pass at fixed output resolution and pipeline mode).
/// Maintains a glitch-resistant auto-calibrated floor `referenceFloorMs` (automatically
/// reset whenever `configKey` changes — output size, orientation, upscaling, or FI mode)
/// and derives `dvfsScale = clamp(currentReferenceMs / referenceFloorMs, 1.0, 10.0)` so
/// the unified HUD can display full-clock GPU cost (`rawGpuMs / dvfsScale`) alongside raw
/// Metal GPU time without modifying raw logs or embedding device-specific constants.
@interface RBGpuDvfsEstimator : NSObject

/// Current calibrated reference pass floor in milliseconds (<= 0 until calibrated).
@property(nonatomic, assign, readonly) double referenceFloorMs;
/// Smoothed current reference pass duration in milliseconds (<= 0 until calibrated).
@property(nonatomic, assign, readonly) double currentReferenceMs;
/// Estimated DVFS slowdown factor in [1.0, 10.0] (1.0 when uncalibrated or at full clock).
@property(nonatomic, assign, readonly) double dvfsScale;
/// Number of valid reference samples observed for the active configuration.
@property(nonatomic, assign, readonly) NSUInteger sampleCount;
/// YES once enough valid reference samples have been observed to produce an estimate.
@property(nonatomic, assign, readonly, getter=isCalibrated) BOOL calibrated;

/// Clears all calibration state (call on session reset or overlay hide).
- (void)reset;

/// Records one measured duration (ms) of a constant-work GPU reference pass for the
/// given `configKey` (hash of output dimensions & pipeline/FI/upscale state).
/// Non-finite or out-of-range glitches (< 0.03 ms or > 50.0 ms) are ignored.
/// Changing `configKey` automatically resets calibration before recording.
- (void)recordReferencePassMs:(double)refPassMs configKey:(uint64_t)configKey;

/// Returns `rawGpuMs / dvfsScale` when calibrated and `rawGpuMs > 0`; returns `-1.0`
/// when uncalibrated or when `rawGpuMs` is invalid (never invents a value).
- (double)effectiveGpuMsForRawGpuMs:(double)rawGpuMs;

/// Phase-locked variant: uses the calibrated `referenceFloorMs` with an explicit
/// `currentReferenceMs` measured over the same averaging/median window as `rawGpuMs`
/// (`dvfsScale = clamp(currentReferenceMs / referenceFloorMs, 1.0, 10.0)`), avoiding
/// transition lag when `rawGpuMs` is a rolling window average or median.
- (double)effectiveGpuMsForRawGpuMs:(double)rawGpuMs referenceMs:(double)currentReferenceMs;

@end

// =============================================================================
// RewindBox Shared In-Game Menu Gamepad Navigator & Trigger
// =============================================================================

/// Discrete navigation actions handled by `RBMenuGamepadNavigator`.
typedef NS_ENUM(NSInteger, RBMenuGamepadAction) {
    RBMenuGamepadActionUp = 0,
    RBMenuGamepadActionDown,
    RBMenuGamepadActionLeft,
    RBMenuGamepadActionRight,
    RBMenuGamepadActionConfirm,
    RBMenuGamepadActionBack,
    RBMenuGamepadActionSecondary,
    RBMenuGamepadActionPagePrevious,
    RBMenuGamepadActionPageNext,
};

/// Polls connected physical `GCController` instances while a native in-game pause
/// menu is presented and translates D-Pad, left stick, face buttons, right stick,
/// and shoulders into deterministic UIKit navigation across `UITableView`,
/// `UISwitch`, `UISlider`, `UISegmentedControl`, `UIButton`, `UIAlertController`
/// (alerts & action sheets), and pushed `UINavigationController` hierarchies.
///
/// Read-only polling ensures the active emulator's own `GCController` handlers
/// are never overwritten or lost.
@interface RBMenuGamepadNavigator : NSObject

/// Attaches a gamepad navigation session to `menuRoot` (e.g. a presented
/// `UINavigationController` or `UIAlertController`). Automatically detaches any
/// previously attached navigator and auto-detaches when `menuRoot` is dismissed
/// or deallocated. `onRequestClose` is invoked when Back is pressed on the root
/// screen (pass nil to fall back to dismissing `menuRoot`).
+ (instancetype)attachToMenuRoot:(UIViewController *)menuRoot
                  onRequestClose:(nullable dispatch_block_t)onRequestClose;

/// Detaches the active navigator if it is bound to `menuRoot` (or unconditionally
/// when `menuRoot` is nil).
+ (void)detachFromMenuRoot:(nullable UIViewController *)menuRoot;

/// Temporarily suspends gamepad menu navigation (for example while a controller
/// button-remapping prompt is listening for raw presses). Nestable.
+ (void)beginInputCaptureSuspension;

/// Resumes gamepad menu navigation after a matching `beginInputCaptureSuspension`.
+ (void)endInputCaptureSuspension;

/// Ensures `UIAlertAction` handler capture is installed (idempotent; also
/// installed automatically on framework load).
+ (void)installAlertActionSupport;

/// Detaches this navigator and removes its focus highlight overlay.
- (void)detach;

/// Dispatches a single navigation action immediately (used internally and by tests).
- (BOOL)performAction:(RBMenuGamepadAction)action;

/// Currently focused row on the active `UITableView`, if any.
@property(nonatomic, strong, readonly, nullable) NSIndexPath *focusedIndexPath;

/// Currently focused index in visual order on an active `UIAlertController`,
/// or `NSNotFound` when no alert is active.
@property(nonatomic, assign, readonly) NSInteger focusedAlertActionIndex;

@end

/// Lightweight read-only controller watcher that invokes `onOpenMenu` when the
/// player presses `Home` or `Options + Menu` (Select + Start) on any connected
/// `GCController`, without overwriting the engine's own `GCController` handlers.
@interface RBMenuGamepadTrigger : NSObject

/// Starts watching connected controllers while a game session is active.
/// `isMenuOpen` (optional) suppresses triggers while a menu is already open.
+ (instancetype)watchWithIsMenuOpen:(nullable BOOL (^)(void))isMenuOpen
                         onOpenMenu:(dispatch_block_t)onOpenMenu;

/// Stops watching and releases internal timers and notification observers.
- (void)invalidate;

@end

/// Returns YES when the user-configured in-game menu shortcut (configured in
/// Settings > Tools > In-game menu shortcut and stored in NSUserDefaults under
/// `flutter.in_game_menu_shortcut_v1` and `flutter.in_game_menu_shortcut_allow_home_v1`)
/// is currently held on `extendedGamepad` (`GCExtendedGamepad *`).
/// Defaults to `Home` or `Select + Start` (`buttonOptions + buttonMenu`).
FOUNDATION_EXPORT BOOL RBMenuGamepadShortcutMatchesPad(id _Nullable extendedGamepad);

/// Returns YES when the configured in-game menu shortcut is currently held on
/// any connected physical `GCController`.
FOUNDATION_EXPORT BOOL RBMenuGamepadShortcutIsPressed(void);

/// Returns the canonical token specification currently active (e.g. @"select+start").
FOUNDATION_EXPORT NSString *RBMenuGamepadShortcutSpec(void);

/// Forces an immediate reload of the cached shortcut from `NSUserDefaults`.
FOUNDATION_EXPORT void RBMenuGamepadShortcutReload(void);

// =============================================================================
// RewindBox Shared Foldable / iPhone Duo Display Metrics (Xcode 26.3+ Safe)
// =============================================================================

/// Orientation of an active physical fold/hinge crease dividing a view.
typedef NS_ENUM(NSInteger, RBFoldableDivisionAxis) {
    RBFoldableDivisionAxisNone = 0,
    /// Horizontal crease across the view (clamshell / tabletop: top vs bottom panes).
    RBFoldableDivisionAxisHorizontal = 1,
    /// Vertical crease down the view (book / dual-pane: left vs right panes).
    RBFoldableDivisionAxisVertical = 2,
};

/// Runtime display & physical crease metrics for dynamic foldable windows
/// (including iPhone Duo 5.4" outer <-> 7.6" inner transitions and iOS 27.1+
/// `UIView.reservedRegions` queried dynamically with zero compile-time iOS 27 symbols).
typedef struct RBFoldableDisplayLayout {
    CGSize viewSize;
    UIEdgeInsets safeInsets;
    /// Physical fold/hinge division rect in the view's coordinate space (`CGRectZero` if none).
    CGRect divisionRect;
    /// Union of reserved occlusion rects (Dynamic Island / camera cutout) in view coordinates.
    CGRect occlusionRect;
    RBFoldableDivisionAxis divisionAxis;
    /// Safe primary half (top when horizontal crease, left when vertical crease, else full safe rect).
    CGRect primarySegmentRect;
    /// Safe secondary half (bottom when horizontal crease, right when vertical crease, else `CGRectZero`).
    CGRect secondarySegmentRect;
    /// Resolved `windowScene.screen.nativeScale` (falls back cleanly when detached).
    CGFloat displayScale;
    /// Resolved `windowScene.screen.maximumFramesPerSecond` (60 / 120 Hz ProMotion).
    NSInteger maxRefreshRateHz;
    /// YES on phone idiom when expanded onto an unfolded large canvas (e.g. iPhone Duo 7.6" ~626x890 pt)
    /// or when a physical division crease is active.
    BOOL isUnfoldedLargePhoneCanvas;
} RBFoldableDisplayLayout;

/// Aspect-fitted dual-screen placement computed around an active physical hinge.
typedef struct RBFoldableDualScreenPlacement {
    CGRect topScreenRect;
    CGRect bottomScreenRect;
    CGRect unionRect;
    BOOL splitAcrossHinge;
    RBFoldableDivisionAxis divisionAxis;
} RBFoldableDualScreenPlacement;

/// Resolves the `UIScreen` backing `view` (`window.windowScene.screen` -> `window.screen`
/// -> active foreground application `UIWindowScene` -> `UIScreen.mainScreen`).
FOUNDATION_EXPORT UIScreen * _Nullable RBFoldableScreenForView(UIView * _Nullable view);

/// Resolves the active `nativeScale` for `view` without pinning to a stale `UIScreen.mainScreen`.
FOUNDATION_EXPORT CGFloat RBFoldableNativeScaleForView(UIView * _Nullable view);

/// Resolves the active `maximumFramesPerSecond` for `view` (ProMotion-aware across fold transitions).
FOUNDATION_EXPORT NSInteger RBFoldableMaxRefreshRateForView(UIView * _Nullable view);

/// Resolves safe initial root bounds for `loadView` from the active foreground `UIWindowScene`.
FOUNDATION_EXPORT CGRect RBFoldableInitialBoundsForView(UIView * _Nullable view);

/// Pure deterministic geometry computation (unit-testable without iOS 27 hardware).
FOUNDATION_EXPORT RBFoldableDisplayLayout RBFoldableLayoutCompute(CGSize viewSize,
                                                                  UIEdgeInsets safeInsets,
                                                                  CGRect divisionRect,
                                                                  CGRect occlusionRect,
                                                                  CGFloat displayScale,
                                                                  NSInteger maxRefreshRateHz,
                                                                  BOOL isPhoneIdiom);

/// Queries `view` at runtime for bounds, safeAreaInsets, windowScene screen scale/Hz, and
/// iOS 27.1+ `reservedRegions` (`.division` / `.occlusion`) via safe dynamic selectors.
FOUNDATION_EXPORT RBFoldableDisplayLayout RBFoldableLayoutForView(UIView * _Nullable view);

/// Computes aspect-fitted top and bottom dual-screen frames on opposite sides of an active
/// hinge crease (DS / 3DS clamshell or book mode). Returns `splitAcrossHinge = NO` when no
/// physical hinge division is active.
FOUNDATION_EXPORT RBFoldableDualScreenPlacement RBFoldableDualScreenPlace(RBFoldableDisplayLayout layout,
                                                                          CGSize topAspectSize,
                                                                          CGSize bottomAspectSize,
                                                                          CGFloat hingeMargin);

/// Computes the largest symmetric render container inside the safe area centered on the active
/// hinge midpoint, for native dual-screen engines whose renderer splits screens symmetrically.
/// Returns `fallbackFrame` when no physical division is active.
FOUNDATION_EXPORT CGRect RBFoldableHingeCenteredFrame(RBFoldableDisplayLayout layout,
                                                      CGFloat topChromeInset,
                                                      CGRect fallbackFrame);

/// Shifts a floating HUD or toast rectangle clear of `forbidden` (hinge crease or occlusion)
/// while remaining inside `containerSafeRect`.
FOUNDATION_EXPORT CGRect RBFoldableAvoidRect(CGRect candidate,
                                             CGRect forbidden,
                                             CGRect containerSafeRect);

/// Pure hardware check for whether an Apple `hw.machine` iPhone identifier has a
/// ProMotion 120 Hz display (iPhone 13 Pro / 14 Pro / 15 Pro / 16 Pro / 17+ families).
FOUNDATION_EXPORT BOOL RBFoldableMachineSupportsProMotion120Hz(NSString * _Nullable machine);

/// Returns YES when the active display supports ProMotion 120 Hz (accounting for
/// Low Power Mode temporarily reporting 60 Hz on ProMotion iPhones).
FOUNDATION_EXPORT BOOL RBFoldableSupportsProMotion120Hz(UIView * _Nullable view);

/// Returns the localized "iPhone non compatible" / "Incompatible iPhone" label
/// across all 12 RewindBox languages.
FOUNDATION_EXPORT NSString *RBFoldableIncompatibleIPhoneLabel(NSString * _Nullable locale);

// =============================================================================
// RewindBox Shared Zero-Copy Hardware 60 FPS Video Recorder
// =============================================================================

typedef NS_ENUM(NSInteger, RBVideoRecordingState) {
    RBVideoRecordingStateIdle,
    RBVideoRecordingStateStarting,
    RBVideoRecordingStateRecording,
    RBVideoRecordingStateStopping,
};

typedef void (^RBVideoRecordingSampleHandler)(CMSampleBufferRef _Nullable sample,
                                                RPSampleBufferType type,
                                                NSError * _Nullable error);

/// Injection boundary for Simulator/XCTest; default implementation wraps ReplayKit.
@protocol RBVideoRecordingCaptureSource <NSObject>
@property(nonatomic, readonly, getter=isAvailable) BOOL available;
@property(nonatomic, readonly, getter=isRecording) BOOL recording;
@property(nonatomic, getter=isMicrophoneEnabled) BOOL microphoneEnabled;
- (void)startCaptureWithHandler:(RBVideoRecordingSampleHandler)handler
             completionHandler:(void (^)(NSError * _Nullable error))completion;
- (void)stopCaptureWithHandler:(void (^)(NSError * _Nullable error))completion;
@end

/// Posted on the main thread whenever RBVideoRecordingController transitions state.
FOUNDATION_EXPORT NSNotificationName const RBVideoRecordingStateDidChangeNotification;

/// Shared zero-copy hardware H.264 60 FPS ReplayKit recorder running exclusively
/// on E-cores (`QOS_CLASS_UTILITY`) without per-frame CIContext work or resolution caps.
/// Output MP4 files are written to `Documents/Recordings/<engineFolder>/<engineFolder>-<UUID>.mp4`.
@interface RBVideoRecordingController : NSObject

@property(atomic, readonly) RBVideoRecordingState state;
@property(atomic, readonly, getter=isActive) BOOL active;
@property(atomic, strong, readonly, nullable) NSURL *lastRecordingURL;
@property(atomic, copy, readonly, nullable) NSString *activeEngineFolder;
@property(atomic, copy, readonly, nullable) NSString *lastEngineFolder;
@property(nonatomic, copy, nullable) void (^statusHandler)(RBVideoRecordingState state,
                                                           NSError * _Nullable error);
@property(nonatomic, readonly) NSDictionary<NSString *, NSNumber *> *statistics;

+ (instancetype)sharedController;
- (instancetype)init;
- (instancetype)initWithCaptureSource:(id<RBVideoRecordingCaptureSource>)source
    NS_DESIGNATED_INITIALIZER;

/// All completion and status notifications run on the main thread.
- (void)startForEngine:(NSString *)engineFolder
            completion:(void (^)(NSError * _Nullable error))completion;
- (void)stopWithCompletion:(void (^)(NSURL * _Nullable url, NSError * _Nullable error))completion;
- (void)stopIfActiveForEngine:(nullable NSString *)engineFolder;
- (nullable NSURL *)lastRecordingURLForEngine:(nullable NSString *)engineFolder;

@end

/// Localized title for the in-game recording menu row across all 12 RewindBox locales.
FOUNDATION_EXPORT NSString *RBRecordingMenuTitle(NSString * _Nullable locale);

/// Localized short summary ("● REC" when active, else "60 i/s" / "60 fps") across all 12 locales.
FOUNDATION_EXPORT NSString *RBRecordingMenuSummary(NSString * _Nullable locale);

/// Shared dark RewindBox in-game recording menu pushed inside any engine's session navigation stack.
@interface RBRecordingMenuViewController : UITableViewController

+ (instancetype)controllerForEngine:(NSString *)engineFolder
                             locale:(nullable NSString *)locale
                   onCloseAndResume:(nullable dispatch_block_t)onCloseAndResume;

@end

NS_ASSUME_NONNULL_END
