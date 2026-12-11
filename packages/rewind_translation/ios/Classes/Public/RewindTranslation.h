#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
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

NS_ASSUME_NONNULL_END
