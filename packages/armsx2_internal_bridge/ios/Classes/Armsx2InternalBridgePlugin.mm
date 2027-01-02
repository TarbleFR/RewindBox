#import <achievement_translation/RBAchievementTranslation.h>
#import <retro_achievements_session/RBRASession.h>
#import <objc/message.h>
#include <vector>
#import "Armsx2InternalBridgePlugin.h"
#import "Armsx2JitBridgePlugin.h"
#import "ARMSX2CoreABI.h"
#import "Armsx2SessionMenu.h"
#import <rewind_translation/RewindTranslation.h>
#include "NeoCheatStore.h"
#include "NeoUnifiedNativeImport.h"
#import "ARMSX2InGameLocalization.h"
#import "Armsx2TextureBridge.h"
#import "Armsx2TouchControls.h"
#import "ARMSX2SkinOverlay.h"
#import "ARMSX2Orientation.h"
// Build 447: the Core's render view is a NeoExternalRenderHost of the
// external_display pod (docs/external-display-universal.md § 5, row ARMSX2).
#import <external_display/NeoExternalDisplayCoordinator.h>

#import <CommonCrypto/CommonDigest.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <mach/mach.h>
#import <malloc/malloc.h>
#import <os/lock.h>
#import <os/proc.h>
#include <cmath>

static NSString* const kARMSX2Channel = @"neostation/armsx2_internal";
static const uint32_t kARMSX2ExpectedABI = NEO_ARMSX2_ABI_VERSION;
static NSString* const kARMSX2ShowHudDefaultsKey = @"flutter.armsx2_show_hud_v1";

static void ARMSX2RelieveHostMemory(const char* stage) {
  task_vm_info_data_t before = {0};
  mach_msg_type_number_t countBefore = TASK_VM_INFO_COUNT;
  const BOOL validBefore =
      task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&before, &countBefore) == KERN_SUCCESS;
  const uint64_t availableBefore = (uint64_t)os_proc_available_memory();
  [ARMSX2SkinOverlay clearImageCache];
  [NSURLCache.sharedURLCache removeAllCachedResponses];
  const size_t relieved = malloc_zone_pressure_relief(NULL, 0);
  task_vm_info_data_t after = {0};
  mach_msg_type_number_t countAfter = TASK_VM_INFO_COUNT;
  const BOOL validAfter =
      task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&after, &countAfter) == KERN_SUCCESS;
  const uint64_t availableAfter = (uint64_t)os_proc_available_memory();
  NSLog(@"[ARMSX2] host-memory(%s): valid=%d->%d footprint=%llu->%llu compressed=%llu->%llu available=%llu->%llu malloc_relief=%zu",
        stage ? stage : "", validBefore ? 1 : 0, validAfter ? 1 : 0,
        (unsigned long long)before.phys_footprint, (unsigned long long)after.phys_footprint,
        (unsigned long long)before.compressed, (unsigned long long)after.compressed,
        (unsigned long long)availableBefore, (unsigned long long)availableAfter, relieved);
}

static UIViewController* ARMSX2RootViewController(void) {
  UIWindow* keyWindow = nil;
  for (UIScene* scene in UIApplication.sharedApplication.connectedScenes) {
    if (![scene isKindOfClass:UIWindowScene.class] ||
        scene.activationState != UISceneActivationStateForegroundActive) continue;
    for (UIWindow* window in ((UIWindowScene*)scene).windows) {
      if (window.isKeyWindow) { keyWindow = window; break; }
    }
    if (keyWindow) break;
  }
  UIViewController* controller = keyWindow.rootViewController;
  while (controller.presentedViewController) controller = controller.presentedViewController;
  return controller;
}


// Build 484: the touch controls (and the virtual stick) live in
// Armsx2TouchControls.mm as movable elements of the "ps2" layout.

// NEOSTATION_ARMSX2_EXTERNAL_DISPLAY_V1: the bridge's NeoExternalRenderHost.
// The render view is the view the Core created (`coreView`), the placeholder
// the game controller's root view, where the coordinator puts it back at
// index 0 (below the touch controls, which stay on the iPhone). The Core
// sized its surface for the iPhone and the bridge never resizes that view:
// the coordinator keeps its bounds and scale and maps it to the TV with a
// transform only. The adapter owns no window, screen, transform or observer.
@interface Armsx2ExternalRenderHost : NSObject <NeoExternalRenderHost>
/// YES while the core view is in the external window (set on the main
/// thread by the coordinator through externalDisplayDidChange:). The
/// controller's layout pass leaves the view alone while this is set.
@property(nonatomic, readonly) BOOL attached;
- (instancetype)initWithRenderView:(UIView*)render placeholder:(UIView*)placeholder;
@end

@implementation Armsx2ExternalRenderHost {
  // The Core owns its render view (`coreView` is assign, released by
  // release_render_view after the dismissal): the adapter never retains it.
  __weak UIView* _renderView;
  __weak UIView* _placeholderView;
}

- (instancetype)initWithRenderView:(UIView*)render placeholder:(UIView*)placeholder {
  self = [super init];
  if (self) {
    _renderView = render;
    _placeholderView = placeholder;
  }
  return self;
}

- (UIView*)renderView { return _renderView; }
- (UIView*)placeholderView { return _placeholderView; }
- (BOOL)fixedDrawable { return YES; }

// Main thread, after the coordinator moved the view to the TV (YES) or
// returned it to index 0 of the placeholder with its iPhone frame (NO).
- (void)externalDisplayDidChange:(BOOL)active {
  _attached = active;
  NSLog(@"[ARMSX2] External display active=%d (render view transform only, drawable fixed).", active);
}
@end

static NSString* ARMSX2ExtractDiscIdentity(NSString* gamePath, BOOL biosBoot) {
  if (biosBoot || !gamePath.length) return @"PS2_BIOS";
  NSFileHandle* fh = [NSFileHandle fileHandleForReadingAtPath:gamePath];
  if (fh) {
    NSData* head = [fh readDataOfLength:1024 * 1024];
    unsigned long long fileSize = 0;
    NSDictionary* attrs = [NSFileManager.defaultManager attributesOfItemAtPath:gamePath error:nil];
    if (attrs[NSFileSize]) fileSize = [attrs[NSFileSize] unsignedLongLongValue];
    [fh closeFile];
    if (head.length > 0) {
      NSString* ascii = [[NSString alloc] initWithData:head encoding:NSISOLatin1StringEncoding];
      if (ascii.length) {
        NSRegularExpression* rx = [NSRegularExpression
            regularExpressionWithPattern:@"cdrom0:\\\\?([A-Z]{4}_[0-9]{3}\\.[0-9]{2})"
                                 options:NSRegularExpressionCaseInsensitive
                                   error:nil];
        NSTextCheckingResult* match = [rx firstMatchInString:ascii options:0 range:NSMakeRange(0, ascii.length)];
        if (match && match.numberOfRanges > 1) {
          return [[ascii substringWithRange:[match rangeAtIndex:1]] uppercaseString];
        }
      }
      NSData* sample = head.length > 65536 ? [head subdataWithRange:NSMakeRange(0, 65536)] : head;
      uint8_t digest[CC_SHA256_DIGEST_LENGTH] = {0};
      CC_SHA256(sample.bytes, (CC_LONG)sample.length, digest);
      NSMutableString* hex = [NSMutableString stringWithCapacity:16];
      for (int i = 0; i < 8; ++i) [hex appendFormat:@"%02X", digest[i]];
      return [NSString stringWithFormat:@"PS2-%@-%llu", hex, fileSize];
    }
  }
  return gamePath.lastPathComponent ?: @"armsx2";
}

static NSString* ARMSX2BackendFromSettings(const NeoARMSX2API* api) {
  if (!api || !api->get_graphics_settings_json) return @"metal";
  std::vector<char> json(65536);
  if (!api->get_graphics_settings_json(json.data(), json.size())) return @"metal";
  NSData* data = [[NSString stringWithUTF8String:json.data()] dataUsingEncoding:NSUTF8StringEncoding];
  id decoded = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
  if (![decoded isKindOfClass:NSDictionary.class]) return @"metal";
  NSNumber* renderer = [decoded[@"activeRenderer"] isKindOfClass:NSNumber.class]
      ? decoded[@"activeRenderer"]
      : ([decoded[@"configuredRenderer"] isKindOfClass:NSNumber.class] ? decoded[@"configuredRenderer"] : nil);
  if (!renderer) return @"metal";
  const NSInteger val = renderer.integerValue;
  if (val == NEO_ARMSX2_RENDERER_VULKAN) return @"vulkan_moltenvk";
  if (val == NEO_ARMSX2_RENDERER_SOFTWARE) return @"software";
  return @"metal";
}

@interface Armsx2GameViewController : UIViewController
/// The skin's orientations, or every one while a controller hides the skin.
- (UIInterfaceOrientationMask)skinOrientationMask;
@property(nonatomic, assign) const NeoARMSX2API* api;
@property(nonatomic, assign) UIView* coreView;
/// The external-display adapter while the session is attached to the
/// coordinator, nil otherwise; its `attached` flag guards the layout pass.
@property(nonatomic, strong) Armsx2ExternalRenderHost* externalRenderHost;
@property(nonatomic, copy) dispatch_block_t closeHandler;
@property(nonatomic, copy) dispatch_block_t menuHandler;
@property(nonatomic, strong) Armsx2TouchControlsView* controlsView;
/// Controller skin chosen for PS2 (docs/dolphin-skins.md); nil without one.
@property(nonatomic, strong, nullable) ARMSX2SkinOverlay* skinOverlay;
@property(nonatomic, strong) UIButton* menuButton;
@property(nonatomic, strong) UIButton* performanceButton;
@property(nonatomic, strong) UILabel* recordingIndicator;
@property(nonatomic, strong) NSArray<NSLayoutConstraint*>* perfBtnFloatingConstraints;
@property(nonatomic, strong) NSArray<NSLayoutConstraint*>* perfBtnInScreenConstraints;
@property(nonatomic, strong) NSLayoutConstraint* perfBtnScreenLeading;
@property(nonatomic, strong) NSLayoutConstraint* perfBtnScreenTop;
@property(nonatomic, strong) UILabel* statusLabel;
@property(nonatomic, strong) RBPerformanceHudView* perfHudView;
@property(nonatomic, strong) RBGpuDvfsEstimator* gpuDvfsEstimator;
@property(nonatomic, strong, nullable) NSTimer* perfTimer;
@property(nonatomic, assign) double lastCpuSeconds;
@property(nonatomic, assign) NSTimeInterval lastCpuWallTime;
@property(nonatomic, assign) NSInteger performanceOverlayPreset;
@property(nonatomic, copy, nullable) void (^performanceOverlayToggleHandler)(BOOL enabled);
/// The Touch Controls switch of the in-game Controls page.
@property(nonatomic, assign) BOOL touchControlsVisible;
// Build 484: controller policy, stored layout and on-screen editor.
@property(nonatomic, strong) NeoTouchControllerMonitor* controllerMonitor;
@property(nonatomic, assign) BOOL touchEditing;
@property(nonatomic, copy, nullable) NSString* touchGameKey;
@property(nonatomic, assign) BOOL menuReady;
@property(nonatomic, assign) float upscaleMultiplier;
@property(nonatomic, assign) uint32_t aspectRatio;
@property(nonatomic, assign) BOOL cheatsEnabled;
@property(nonatomic, assign) BOOL jitActive;
@property(nonatomic, assign) uint32_t saveStateMask;
@property(nonatomic, assign) BOOL closing;
@property(nonatomic, copy) NSString* uiLocale;
@property(nonatomic, strong, nullable) RBTranslationSessionHandle* translationSession;
@property(nonatomic, strong, nullable) RBMenuGamepadTrigger* menuGamepadTrigger;
- (void)updateRuntimeMenuWithUpscale:(float)upscale
                              aspect:(uint32_t)aspect
                              cheats:(BOOL)cheats
                       saveStateMask:(uint32_t)mask;
- (void)showStatus:(NSString*)message;
- (void)resetInput;
- (void)applyTouchVisibility;
- (void)beginTouchLayoutEditing:(dispatch_block_t)completion;
- (void)updatePerformanceOverlayPreset:(NSInteger)preset;
- (void)refreshPerformanceHud;
- (void)stopPerformanceHudTimer;
@end

@implementation Armsx2GameViewController
- (instancetype)init {
  self = [super init];
  if (self) {
    self.modalPresentationStyle = UIModalPresentationFullScreen;
    self.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    self.touchControlsVisible = YES;
    self.jitActive = YES;
    self.upscaleMultiplier = 1.0f;
    self.aspectRatio = 0;
    self.gpuDvfsEstimator = [[RBGpuDvfsEstimator alloc] init];
  }
  return self;
}

- (void)dealloc {
  [self.menuGamepadTrigger invalidate];
  [self stopPerformanceHudTimer];
  [self.controllerMonitor invalidate];
  [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (NSString*)en:(NSString*)english fr:(NSString*)french {
  return ARMSX2LocalizedText(english, french, self.uiLocale);
}

- (void)loadView {
  UIView* root = [[UIView alloc] initWithFrame:RBFoldableInitialBoundsForView(nil)];
  root.backgroundColor = UIColor.blackColor;
  self.view = root;
  char error[512] = {};
  void* raw = self.api ? self.api->create_render_view(error, sizeof(error)) : NULL;
  if (raw) {
    UIView* render = (__bridge UIView*)raw;
    render.frame = root.bounds;
    render.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [root addSubview:render];
    self.coreView = render;
  }

  // Build 484: the same controls as before, each one a movable element of
  // the "ps2" touch layout (Armsx2TouchControls.mm).
  self.controlsView = [[Armsx2TouchControlsView alloc] initWithLocale:self.uiLocale];
  self.controlsView.frame = root.bounds;
  self.controlsView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
  self.controlsView.accessibilityIdentifier = @"armsx2-touch-controls";
  self.controlsView.gameKey = self.touchGameKey;
  [root addSubview:self.controlsView];

  __weak Armsx2GameViewController* weakSelf = self;
  self.controlsView.buttonChanged = ^(uint32_t button, BOOL pressed) {
    Armsx2GameViewController* strongSelf = weakSelf;
    if (strongSelf.api && strongSelf.api->set_button && button < 16) strongSelf.api->set_button(button, pressed ? 1 : 0);
  };
  self.controlsView.sticksChanged = ^(float leftX, float leftY, float rightX, float rightY) {
    Armsx2GameViewController* strongSelf = weakSelf;
    if (strongSelf.api && strongSelf.api->set_sticks) strongSelf.api->set_sticks(leftX, leftY, rightX, rightY);
  };
  // A skin chosen for this console or game replaces the stock controls and
  // shows the game in its screen. Without one nothing below changes.
  ARMSX2SkinOverlay* skin = [[ARMSX2SkinOverlay alloc] initWithGameKey:self.touchGameKey];
  if (skin.hasSkin) {
    skin.frame = root.bounds;
    skin.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    skin.buttonChanged = ^(uint32_t button, BOOL pressed) {
      Armsx2GameViewController* strongSelf = weakSelf;
      if (strongSelf.api && strongSelf.api->set_button && button < 16) strongSelf.api->set_button(button, pressed ? 1 : 0);
    };
    skin.sticksChanged = ^(float leftX, float leftY, float rightX, float rightY) {
      Armsx2GameViewController* strongSelf = weakSelf;
      if (strongSelf.api && strongSelf.api->set_sticks) strongSelf.api->set_sticks(leftX, leftY, rightX, rightY);
    };
    skin.menuHandler = ^{ [weakSelf menuPressed]; };
    skin.layoutChanged = ^{ [weakSelf syncSkinOverlay]; };
    [root addSubview:skin];  // above the stock controls, below the menu button added next
    self.skinOverlay = skin;
  }
  [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(resetInput)
      name:UIApplicationWillResignActiveNotification object:nil];
  self.controllerMonitor = [[NeoTouchControllerMonitor alloc] initWithChangeHandler:^(__unused BOOL connected) {
    [weakSelf applyTouchVisibility];
  }];
  self.menuGamepadTrigger = [RBMenuGamepadTrigger watchWithIsMenuOpen:^BOOL {
    Armsx2GameViewController* strongSelf = weakSelf;
    return strongSelf == nil || strongSelf.closing || strongSelf.presentedViewController != nil || strongSelf.touchEditing;
  } onOpenMenu:^{
    Armsx2GameViewController* strongSelf = weakSelf;
    if (strongSelf != nil) [strongSelf menuPressed];
  }];
  [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(touchPreferenceChanged:)
      name:NeoTouchControllerPreferenceDidChangeNotification object:nil];

  // Match Dolphin's entry point: one hamburger opens the full session
  // navigator. There is deliberately no direct-close X and no contextual
  // settings button; Quit lives inside the session menu.
  self.menuButton = [UIButton buttonWithType:UIButtonTypeSystem];
  self.menuButton.translatesAutoresizingMaskIntoConstraints = NO;
  self.menuButton.tintColor = UIColor.whiteColor;
  self.menuButton.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
  self.menuButton.layer.cornerRadius = 18;
  self.menuButton.accessibilityLabel = [self en:@"ARMSX2 game menu" fr:@"Menu du jeu ARMSX2"];
  self.menuButton.accessibilityIdentifier = @"armsx2-game-menu";
  [self.menuButton setImage:[UIImage systemImageNamed:@"line.3.horizontal"] forState:UIControlStateNormal];
  self.menuButton.showsMenuAsPrimaryAction = NO;
  [self.menuButton addTarget:self action:@selector(menuPressed) forControlEvents:UIControlEventTouchUpInside];
  [root addSubview:self.menuButton];

  // Match Dolphin & other sessions: one-tap performance HUD button right beside
  // the session menu button, green while active, plus live ● REC indicator.
  self.performanceButton = [UIButton buttonWithType:UIButtonTypeSystem];
  self.performanceButton.translatesAutoresizingMaskIntoConstraints = NO;
  self.performanceButton.tintColor = UIColor.whiteColor;
  self.performanceButton.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
  self.performanceButton.layer.cornerRadius = 18;
  self.performanceButton.accessibilityLabel = [self en:@"Performance" fr:@"Performances"];
  self.performanceButton.accessibilityValue = [self en:@"Off" fr:@"Désactivé"];
  self.performanceButton.accessibilityIdentifier = @"armsx2-performance-button";
  [self.performanceButton setImage:[UIImage systemImageNamed:@"chart.xyaxis.line"] forState:UIControlStateNormal];
  [self.performanceButton addTarget:self action:@selector(performancePressed) forControlEvents:UIControlEventTouchUpInside];
  [root addSubview:self.performanceButton];

  self.recordingIndicator = [UILabel new];
  self.recordingIndicator.translatesAutoresizingMaskIntoConstraints = NO;
  self.recordingIndicator.text = @" ● REC ";
  self.recordingIndicator.textColor = UIColor.systemRedColor;
  self.recordingIndicator.backgroundColor = [UIColor colorWithWhite:0 alpha:0.65];
  self.recordingIndicator.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightSemibold];
  self.recordingIndicator.accessibilityLabel = [self en:@"Recording" fr:@"Enregistrement"];
  self.recordingIndicator.layer.cornerRadius = 6;
  self.recordingIndicator.clipsToBounds = YES;
  self.recordingIndicator.hidden = !RBVideoRecordingController.sharedController.isActive;
  [root addSubview:self.recordingIndicator];

  self.statusLabel = [UILabel new];
  self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
  self.statusLabel.textColor = UIColor.whiteColor;
  self.statusLabel.backgroundColor = [UIColor colorWithWhite:0 alpha:0.68];
  self.statusLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
  self.statusLabel.textAlignment = NSTextAlignmentCenter;
  self.statusLabel.numberOfLines = 2;
  self.statusLabel.layer.cornerRadius = 8;
  self.statusLabel.clipsToBounds = YES;
  self.statusLabel.alpha = 0;
  [root addSubview:self.statusLabel];

  self.perfHudView = [[RBPerformanceHudView alloc] initWithFrame:CGRectZero];
  self.perfHudView.engineName = @"ARMSX2";
  self.perfHudView.localeIdentifier = self.uiLocale;
  self.perfHudView.systemAccessibilityIdentifier = @"armsx2-thermal-overlay";
  self.perfHudView.userInteractionEnabled = NO;
  self.perfHudView.hidden = YES;
  [root addSubview:self.perfHudView];

  [NSNotificationCenter.defaultCenter addObserver:self
                                         selector:@selector(refreshPerformanceHud)
                                             name:NSProcessInfoThermalStateDidChangeNotification
                                           object:nil];
  [NSNotificationCenter.defaultCenter addObserver:self
                                         selector:@selector(recordingStateChanged:)
                                             name:RBVideoRecordingStateDidChangeNotification
                                           object:nil];

  self.perfBtnFloatingConstraints = @[
    [self.performanceButton.leadingAnchor constraintEqualToAnchor:self.menuButton.trailingAnchor constant:8],
    [self.performanceButton.centerYAnchor constraintEqualToAnchor:self.menuButton.centerYAnchor],
  ];
  self.perfBtnScreenLeading = [self.performanceButton.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:8];
  self.perfBtnScreenTop = [self.performanceButton.topAnchor constraintEqualToAnchor:root.topAnchor constant:8];
  self.perfBtnInScreenConstraints = @[self.perfBtnScreenLeading, self.perfBtnScreenTop];

  [NSLayoutConstraint activateConstraints:@[
    [self.menuButton.leadingAnchor constraintEqualToAnchor:root.safeAreaLayoutGuide.leadingAnchor constant:12],
    [self.menuButton.topAnchor constraintEqualToAnchor:root.safeAreaLayoutGuide.topAnchor constant:12],
    [self.menuButton.widthAnchor constraintEqualToConstant:44],
    [self.menuButton.heightAnchor constraintEqualToConstant:44],
    [self.performanceButton.widthAnchor constraintEqualToConstant:44],
    [self.performanceButton.heightAnchor constraintEqualToConstant:44],
    [self.recordingIndicator.leadingAnchor constraintEqualToAnchor:self.performanceButton.trailingAnchor constant:8],
    [self.recordingIndicator.centerYAnchor constraintEqualToAnchor:self.performanceButton.centerYAnchor],
    [self.statusLabel.centerXAnchor constraintEqualToAnchor:root.centerXAnchor],
    [self.statusLabel.topAnchor constraintEqualToAnchor:root.safeAreaLayoutGuide.topAnchor constant:14],
    [self.statusLabel.widthAnchor constraintLessThanOrEqualToAnchor:root.widthAnchor multiplier:0.62],
  ]];
  [NSLayoutConstraint activateConstraints:self.perfBtnFloatingConstraints];
  [self refreshMenu];
  [self applyTouchVisibility];
  [self placeSessionChrome];
  [self layoutPerformanceHud];
}

- (void)viewWillTransitionToSize:(CGSize)size
       withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
  [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
  [self.controlsView releaseAllInput];
  [self.skinOverlay releaseAllInputs];
  __weak __typeof__(self) weakSelf = self;
  [coordinator animateAlongsideTransition:nil
                               completion:^(__unused id<UIViewControllerTransitionCoordinatorContext> ctx) {
                                 __strong __typeof__(weakSelf) s = weakSelf;
                                 if (s == nil) return;
                                 [s.view setNeedsLayout];
                                 [s.view layoutIfNeeded];
                               }];
}

- (void)viewDidLayoutSubviews {
  [super viewDidLayoutSubviews];
  [self.translationSession setNeedsLayoutUpdate];
  // While the coordinator shows the core view on the TV, that view is not a
  // subview of this controller and keeps the bounds, scale and transform the
  // coordinator gave it: only the iPhone layout sizes it. The touch controls
  // always follow the iPhone.
  self.controlsView.frame = self.view.bounds;
  self.skinOverlay.frame = self.view.bounds;
  [self.skinOverlay layoutIfNeeded];
  [self placeRenderSurface];
  [self placeSessionChrome];
  [self layoutPerformanceHud];
}

- (void)placeSessionChrome {
  if (!self.performanceButton) return;
  self.performanceButton.hidden = self.touchEditing;
  self.recordingIndicator.hidden = self.touchEditing || !RBVideoRecordingController.sharedController.isActive;
  ARMSX2SkinOverlay* skin = self.skinOverlay;
  const BOOL skinHidesMenu = skin != nil && !skin.hidden && skin.layoutActive && skin.hasMenuControl &&
      !CGRectIsNull(skin.screenFrame) && skin.screenFrame.size.width >= 60.0 && skin.screenFrame.size.height >= 60.0;
  if (skinHidesMenu) {
    const CGRect screen = [skin convertRect:skin.screenFrame toView:self.view];
    const CGFloat x = screen.origin.x + 8.0;
    const CGFloat y = screen.origin.y + 8.0;
    if (self.perfBtnScreenLeading.constant != x) self.perfBtnScreenLeading.constant = x;
    if (self.perfBtnScreenTop.constant != y) self.perfBtnScreenTop.constant = y;
    [NSLayoutConstraint deactivateConstraints:self.perfBtnFloatingConstraints];
    if (!self.perfBtnInScreenConstraints.firstObject.active)
      [NSLayoutConstraint activateConstraints:self.perfBtnInScreenConstraints];
  } else {
    [NSLayoutConstraint deactivateConstraints:self.perfBtnInScreenConstraints];
    if (!self.perfBtnFloatingConstraints.firstObject.active)
      [NSLayoutConstraint activateConstraints:self.perfBtnFloatingConstraints];
  }
}

- (void)layoutPerformanceHud {
  if (!self.perfHudView) return;
  const CGRect bounds = self.view.bounds;
  if (bounds.size.width < 1.0 || bounds.size.height < 1.0) return;
  const UIEdgeInsets safe = self.view.safeAreaInsets;
  const CGRect safeRect = UIEdgeInsetsInsetRect(bounds, safe);
  const CGFloat hudW = MIN(268.0, MAX(210.0, safeRect.size.width - 24.0));
  const CGFloat hudH = 102.0;
  CGRect candidate = CGRectMake(
      MAX(CGRectGetMinX(safeRect) + 12.0, CGRectGetMaxX(safeRect) - hudW - 12.0),
      CGRectGetMinY(safeRect) + 12.0,
      hudW,
      hudH);
  const RBFoldableDisplayLayout fold = RBFoldableLayoutForView(self.view);
  if (!CGRectIsEmpty(fold.divisionRect)) {
    candidate = RBFoldableAvoidRect(candidate, fold.divisionRect, safeRect);
  }
  if (!CGRectIsEmpty(fold.occlusionRect)) {
    candidate = RBFoldableAvoidRect(candidate, fold.occlusionRect, safeRect);
  }
  self.perfHudView.frame = CGRectIntegral(candidate);
}

- (void)recordingStateChanged:(__unused NSNotification*)notification {
  if (!NSThread.isMainThread) {
    __weak Armsx2GameViewController* weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf recordingStateChanged:notification]; });
    return;
  }
  self.recordingIndicator.hidden = self.touchEditing || !RBVideoRecordingController.sharedController.isActive;
}

// The game fills the view, or the skin's screen while a skin is drawn. The
// external-display adapter keeps the view it was given while it is attached.
- (void)placeRenderSurface {
  if (self.externalRenderHost.attached) return;
  ARMSX2SkinOverlay* skin = self.skinOverlay;
  const BOOL inScreen = skin != nil && !skin.hidden && skin.layoutActive && !CGRectIsNull(skin.screenFrame) &&
      skin.screenFrame.size.width >= 1 && skin.screenFrame.size.height >= 1;
  CGRect targetFrame = inScreen ? CGRectIntegral([skin convertRect:skin.screenFrame toView:self.view]) : self.view.bounds;
  if (!inScreen) {
    const RBFoldableDisplayLayout fold = RBFoldableLayoutForView(self.view);
    if (fold.divisionAxis == RBFoldableDivisionAxisHorizontal &&
        fold.primarySegmentRect.size.width >= 64.0 && fold.primarySegmentRect.size.height >= 64.0) {
      targetFrame = CGRectIntegral(fold.primarySegmentRect);
    }
  }
  self.coreView.frame = targetFrame;
}

// The skin's art and input follow the same policy as the stock controls (the
// Touch Controls switch, a connected controller, the layout editor) and stop
// while a menu covers the session. The session's floating hamburger is not part
// of the skin: it stays available, except over a visible skin that draws its own
// Menu control (which opens the same session menu), where it would cover the
// skin's controls (L1 of PS2 Pocket - Original in landscape), as in Dolphin.
- (void)syncSkinOverlay {
  ARMSX2SkinOverlay* skin = self.skinOverlay;
  if (skin == nil) return;
  const BOOL hiddenByPolicy = NeoTouchControlsShouldHide(@"ps2", self.controllerMonitor.connected,
                                                         self.touchControlsVisible, self.closing, self.touchEditing);
  const BOOL shown = skin.layoutActive && !hiddenByPolicy && !self.touchEditing;
  const BOOL interactive = shown && self.presentedViewController == nil && !self.closing;
  if (!interactive) [skin releaseAllInputs];
  skin.hidden = !shown;
  skin.userInteractionEnabled = interactive;
  self.menuButton.hidden = shown && skin.hasMenuControl;
  self.controlsView.hidden = hiddenByPolicy || shown;
  [self placeRenderSurface];
  [self placeSessionChrome];
  [self syncSkinOrientation];
}

// The skin's orientations apply only while the skin can show: a controller
// (or the Touch Controls switch) hides it, then the game turns with the phone
// as without a skin, and a portrait-only skin no longer keeps a controller
// player upright. The editor shows the skin, so it keeps the skin's mask.
- (UIInterfaceOrientationMask)skinOrientationMask {
  ARMSX2SkinOverlay* skin = self.skinOverlay;
  if (!skin.hasSkin) return UIInterfaceOrientationMaskAllButUpsideDown;
  const BOOL hidden = NeoTouchControlsShouldHide(@"ps2", self.controllerMonitor.connected,
                                                 self.touchControlsVisible, NO, self.touchEditing);
  return hidden ? UIInterfaceOrientationMaskAllButUpsideDown : skin.supportedOrientationMask;
}

- (void)syncSkinOrientation {
  // Only while presented: the dismissal releases the application mask (0).
  if (!self.skinOverlay.hasSkin || self.closing || self.presentingViewController == nil || self.isBeingDismissed) return;
  const UIInterfaceOrientationMask mask = [self skinOrientationMask];
  if (ARMSX2OrientationGameMask() == mask) return;
  ARMSX2OrientationSetGameMask(mask);
  [self setNeedsUpdateOfSupportedInterfaceOrientations];
}

// Skins: the session follows the orientations the player chose
// (ARMSX2SkinOverlay.supportedOrientationMask); the application mask is
// given to ARMSX2Orientation before the presentation.
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
  return [self skinOrientationMask];
}

- (void)setTouchGameKey:(NSString*)touchGameKey {
  _touchGameKey = [touchGameKey copy];
  self.controlsView.gameKey = touchGameKey;
}

- (void)touchPreferenceChanged:(NSNotification*)notification {
  NSString* console = notification.userInfo[@"console"];
  if (!console || [console isEqualToString:@"ps2"]) [self applyTouchVisibility];
}

// Build 484: the touch controls show when the Touch Controls switch is on
// and, while the PS2 preference allows it (default), no compatible
// controller is connected. Hiding releases every held control; the menu
// button is not part of the controls and stays available. The editor shows
// them whatever the controller or the switch.
- (void)applyTouchVisibility {
  if (!NSThread.isMainThread) {
    dispatch_async(dispatch_get_main_queue(), ^{ [self applyTouchVisibility]; });
    return;
  }
  if (!self.controlsView) return;
  const BOOL hidden = NeoTouchControlsShouldHide(@"ps2", self.controllerMonitor.connected, self.touchControlsVisible,
                                                 self.closing, self.touchEditing);
  if (hidden && !self.controlsView.hidden) [self resetInput];
  self.controlsView.hidden = hidden;
  [self syncSkinOverlay];
}

- (void)beginTouchLayoutEditing:(dispatch_block_t)completion {
  if (self.touchEditing || !self.controlsView || self.closing) {
    if (completion) completion();
    return;
  }
  self.touchEditing = YES;
  [self resetInput];
  [self syncSkinOverlay];
  [self placeSessionChrome];
  self.controlsView.userInteractionEnabled = NO;
  self.controlsView.hidden = NO;
  NeoTouchLayoutEditor* editor = [[NeoTouchLayoutEditor alloc] initWithHost:self.controlsView
      layoutKey:NeoTouchLayoutKeyPlayStation2 gameKey:self.controlsView.gameKey title:self.title
      locale:self.uiLocale store:NeoTouchLayoutStore.sharedStore];
  editor.controllerConnected = self.controllerMonitor.connected;
  __weak Armsx2GameViewController* weakSelf = self;
  editor.finished = ^(__unused BOOL saved) {
    Armsx2GameViewController* strongSelf = weakSelf;
    if (!strongSelf) return;
    strongSelf.touchEditing = NO;
    [strongSelf.controlsView endEditingOverride];
    [strongSelf applyTouchVisibility];
    [strongSelf placeSessionChrome];
    if (completion) completion();
  };
  [editor presentOverCanvas];
}

- (void)resetInput {
  // Visuals first (sticks back to the centre, buttons released), then every
  // ARMSX2 button up and both sticks neutral, as before.
  [self.controlsView releaseAllInput];
  [self.skinOverlay releaseAllInputs];
  if(self.api && self.api->set_button)
    for(uint32_t i=0;i<16;i++) self.api->set_button(i,0);
  if(self.api && self.api->set_sticks) self.api->set_sticks(0,0,0,0);
}
- (void)closePressed {
  if (self.closing) return;
  self.closing=YES;
  [self stopPerformanceHudTimer];
  [self resetInput];
  if (self.closeHandler) self.closeHandler();
}
- (void)menuPressed {
  if (self.closing || !self.menuReady || self.touchEditing) return;
  [self resetInput];
  if (self.menuHandler) self.menuHandler();
}

- (void)performancePressed {
  if (self.closing || self.touchEditing) return;
  const BOOL enable = (self.performanceOverlayPreset <= 0);
  [NSUserDefaults.standardUserDefaults setBool:enable forKey:kARMSX2ShowHudDefaultsKey];
  [self updatePerformanceOverlayPreset:enable ? 1 : 0];
  if (self.performanceOverlayToggleHandler) {
    self.performanceOverlayToggleHandler(enable);
  }
}

- (void)stopPerformanceHudTimer {
  [self.perfTimer invalidate];
  self.perfTimer = nil;
}

- (void)updatePerformanceOverlayPreset:(NSInteger)preset {
  self.performanceOverlayPreset = preset;
  const BOOL show = (preset > 0);
  self.perfHudView.hidden = !show;
  self.performanceButton.tintColor = show ? UIColor.systemGreenColor : UIColor.whiteColor;
  self.performanceButton.accessibilityValue = show ? [self en:@"On" fr:@"Activé"] : [self en:@"Off" fr:@"Désactivé"];
  if (!show) {
    [self stopPerformanceHudTimer];
    [self.gpuDvfsEstimator reset];
    [self.perfHudView reset];
    self.lastCpuWallTime = 0;
    return;
  }
  [self layoutPerformanceHud];
  self.lastCpuSeconds = [RBPerformanceHudView processCpuSeconds];
  self.lastCpuWallTime = NSProcessInfo.processInfo.systemUptime;
  [self refreshPerformanceHud];
  if (!self.perfTimer) {
    __weak Armsx2GameViewController* weakSelf = self;
    self.perfTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer* _Nonnull timer) {
      Armsx2GameViewController* strongSelf = weakSelf;
      if (!strongSelf || strongSelf.closing || strongSelf.perfHudView.hidden) {
        [timer invalidate];
        if (strongSelf.perfTimer == timer) strongSelf.perfTimer = nil;
        return;
      }
      [strongSelf refreshPerformanceHud];
    }];
  }
}

- (void)refreshPerformanceHud {
  if (!NSThread.isMainThread) {
    __weak Armsx2GameViewController* weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf refreshPerformanceHud]; });
    return;
  }
  if (!self.perfHudView || self.performanceOverlayPreset <= 0 || self.closing) return;
  NeoARMSX2Stats stats = {};
  stats.size = sizeof(NeoARMSX2Stats);
  stats.present_gpu_ms = -1.0f;
  stats.target_fps = -1.0f;
  const BOOL hasStats = (self.api && self.api->get_stats && self.api->get_stats(&stats) != 0);
  const BOOL hasExtStats = hasStats &&
      stats.size >= offsetof(NeoARMSX2Stats, disc_serial) + sizeof(stats.disc_serial);
  RBPerformanceHudSnapshot* snap = [RBPerformanceHudSnapshot new];
  snap.engineName = @"ARMSX2";
  snap.localeIdentifier = self.uiLocale;
  snap.thermalState = NSProcessInfo.processInfo.thermalState;
  snap.ramMb = [RBPerformanceHudView processFootprintMB];
  snap.displayRefreshHz = (double)RBFoldableMaxRefreshRateForView(self.view);

  const double nowCpu = [RBPerformanceHudView processCpuSeconds];
  const NSTimeInterval nowWall = NSProcessInfo.processInfo.systemUptime;
  if (self.lastCpuWallTime > 0 && nowWall > self.lastCpuWallTime && nowCpu >= self.lastCpuSeconds) {
    const NSUInteger cores = MAX((NSUInteger)1, NSProcessInfo.processInfo.activeProcessorCount);
    const double pct = ((nowCpu - self.lastCpuSeconds) / ((nowWall - self.lastCpuWallTime) * (double)cores)) * 100.0;
    if (std::isfinite(pct) && pct >= 0.0) {
      snap.cpuPercent = MIN(pct, 100.0);
    }
  }
  self.lastCpuSeconds = nowCpu;
  self.lastCpuWallTime = nowWall;

  const float scaleVal = (hasStats && std::isfinite(stats.upscale_multiplier) && stats.upscale_multiplier > 0.0f)
      ? stats.upscale_multiplier
      : (self.upscaleMultiplier > 0.0f ? self.upscaleMultiplier : 1.0f);
  const BOOL mfxActive = hasExtStats && stats.metalfx_active != 0;
  const double roundedScale = round((double)scaleVal * 100.0) / 100.0;
  snap.resolutionText = mfxActive
      ? [NSString stringWithFormat:@"%g× MFX", roundedScale]
      : [NSString stringWithFormat:@"%g×", roundedScale];
  if (hasStats) {
    // Prefer console video refresh rate (50 Hz PAL / 59.94 Hz NTSC VPS) over
    // half-rate internal game draws (25/30 FPS) for consistent user-facing HUDs.
    const BOOL hasVps = std::isfinite(stats.vps) && stats.vps > 0.0f;
    const BOOL hasFps = std::isfinite(stats.fps) && stats.fps >= 0.0f;
    snap.fps = hasVps ? (double)stats.vps : (hasFps ? (double)stats.fps : -1.0);
    if (hasExtStats && std::isfinite(stats.target_fps) && stats.target_fps > 1.0f) {
      snap.targetFps = (double)stats.target_fps;
    }
    snap.speedPercent = (std::isfinite(stats.speed_pct) && stats.speed_pct > 0.0f) ? (double)stats.speed_pct : -1.0;
    snap.cpuModeText = stats.jit_active ? @"JIT" : @"INT";
    snap.graphicsApiText = (stats.renderer == NEO_ARMSX2_RENDERER_METAL) ? @"MTL"
        : (stats.renderer == NEO_ARMSX2_RENDERER_VULKAN ? @"MVK"
        : (stats.renderer == NEO_ARMSX2_RENDERER_SOFTWARE ? @"SW" : @"MTL"));
    snap.gpuMs = (stats.gpu_timer_ok && std::isfinite(stats.gpu_ms) && stats.gpu_ms >= 0.0f) ? (double)stats.gpu_ms : -1.0;
    if (hasExtStats && stats.renderer == NEO_ARMSX2_RENDERER_METAL &&
        std::isfinite(stats.present_gpu_ms) && stats.present_gpu_ms > 0.0f &&
        snap.gpuMs > 0.0 && snap.fps >= 5.0) {
      const CGFloat dispScale = MAX((CGFloat)1.0, RBFoldableNativeScaleForView(self.view));
      const uint64_t outW = (uint64_t)llround(MAX(0.0, (double)(self.view.bounds.size.width * dispScale)));
      const uint64_t outH = (uint64_t)llround(MAX(0.0, (double)(self.view.bounds.size.height * dispScale)));
      const uint64_t scaleQ = (uint64_t)llround((double)scaleVal * 4.0);
      const uint64_t cfgKey = ((uint64_t)(stats.renderer & 0xFF) << 48) |
                              ((mfxActive ? 1ull : 0ull) << 40) |
                              ((scaleQ & 0xFFu) << 32) |
                              ((outW & 0xFFFFu) << 16) |
                              (outH & 0xFFFFu);
      [self.gpuDvfsEstimator recordReferencePassMs:(double)stats.present_gpu_ms configKey:cfgKey];
      snap.gpuEffectiveMaxClockMs = [self.gpuDvfsEstimator effectiveGpuMsForRawGpuMs:snap.gpuMs
                                                                         referenceMs:(double)stats.present_gpu_ms];
    }
    snap.frameMs = (std::isfinite(stats.frame_ms) && stats.frame_ms > 0.0f) ? (double)stats.frame_ms : -1.0;
    snap.p99Ms = (std::isfinite(stats.p99_ms) && stats.p99_ms > 0.0f) ? (double)stats.p99_ms : -1.0;
  } else {
    snap.fps = -1.0;
    snap.cpuModeText = self.jitActive ? @"JIT" : @"INT";
    snap.graphicsApiText = @"MTL";
  }
  [self.perfHudView updateWithSnapshot:snap];
}

- (void)refreshMenu {
  // The old contextual UIMenu is intentionally retired. The slider button
  // opens Armsx2SessionMenu, matching Dolphin's full navigation architecture.
  self.menuButton.menu = nil;
}
- (void)updateRuntimeMenuWithUpscale:(float)upscale
                              aspect:(uint32_t)aspect
                              cheats:(BOOL)cheats
                       saveStateMask:(uint32_t)mask {
  self.upscaleMultiplier=upscale;
  self.aspectRatio=aspect;
  self.cheatsEnabled=cheats;
  self.saveStateMask=mask;
  self.menuReady=YES;
  [self refreshMenu];
}

- (void)showStatus:(NSString*)message {
  if(message.length==0) return;
  self.statusLabel.text=[NSString stringWithFormat:@"  %@  ",message];
  [UIView animateWithDuration:0.15 animations:^{ self.statusLabel.alpha=1; }];
  __weak Armsx2GameViewController* weakSelf=self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(2.2*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
    Armsx2GameViewController* strongSelf=weakSelf; if(!strongSelf) return;
    [UIView animateWithDuration:0.25 animations:^{ strongSelf.statusLabel.alpha=0; }];
  });
}
@end


@interface Armsx2InternalBridgePlugin ()
@property(nonatomic, strong) FlutterMethodChannel* channel;
@property(nonatomic, strong) Armsx2GameViewController* gameController;
@property(nonatomic, assign) void* coreHandle;
@property(nonatomic, assign) const NeoARMSX2API* api;
@property(nonatomic, assign) BOOL operationBusy;
@property(nonatomic, assign) BOOL stopInProgress;
@property(nonatomic, strong) NSURLSessionDownloadTask* shaderDownload;
@property(nonatomic, assign) uint64_t shaderDownloadGeneration;
@property(nonatomic, strong) UINavigationController* sessionMenu;
@property(nonatomic, assign) BOOL menuOpening;
@property(nonatomic, copy) NSString* activeDataDirectory;
// Build 485: HD texture packs (library methods, in-game page, boot choices).
@property(nonatomic, strong) Armsx2TextureBridge* textures;
@property(nonatomic, copy) NSString* activeGamePath;
@property(nonatomic, assign) uint32_t activeBootKind;
@property(nonatomic, weak) Armsx2GameViewController* achievementPrefetchOwner;
@property(nonatomic, assign) NSUInteger achievementPrefetchGameID;
@property(nonatomic, assign) BOOL achievementPrefetchPending;
@property(atomic, copy) NSDictionary* achievementConfiguration;
@property(atomic, assign) uint64_t liveTelemetryGeneration;
@property(atomic, strong, nullable) dispatch_source_t liveTelemetryTimer;
@end

@implementation Armsx2InternalBridgePlugin {
  dispatch_queue_t _runtimeQueue;
}

+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar>*)registrar {
  // Build 484: the PS2 controls for the editor opened from the settings.
  Armsx2TouchControlsRegisterPreview();
  ARMSX2OrientationInstall();
  FlutterMethodChannel* channel = [FlutterMethodChannel
      methodChannelWithName:kARMSX2Channel
            binaryMessenger:registrar.messenger];
  Armsx2InternalBridgePlugin* instance = [Armsx2InternalBridgePlugin new];
  instance.channel = channel;
  __weak Armsx2InternalBridgePlugin* weakInstance = instance;
  instance.textures = [[Armsx2TextureBridge alloc] initWithChannel:channel sessionActive:^BOOL {
    Armsx2InternalBridgePlugin* plugin = weakInstance;
    return plugin && (plugin.operationBusy || plugin.gameController != nil);
  }];
  [registrar addMethodCallDelegate:instance channel:channel];
  [Armsx2JitBridgePlugin registerWithRegistrar:registrar];
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _runtimeQueue = dispatch_queue_create(
        "com.neogamelab.neostation.armsx2.runtime",
        DISPATCH_QUEUE_SERIAL);
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(presentAchievementNotification:)
        name:@"ARMSX2RetroAchievementsNotification" object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(prefetchAchievementSources:)
        name:@"ARMSX2RetroAchievementsStateChanged" object:nil];
  }
  return self;
}

// The pinned core owns award/authentication state; these public ObjC methods
// only copy presentation data. Resolve them dynamically because its C ABI hides
// the upstream ObjC symbols from direct linking.
- (NSArray<NSDictionary*>*)achievementSources {
  Class bridge = NSClassFromString(@"ARMSX2Bridge");
  SEL selector = NSSelectorFromString(@"retroAchievementsForCurrentGame");
  if (!bridge || ![bridge respondsToSelector:selector]) return @[];
  id rows = ((id (*)(id, SEL))objc_msgSend)(bridge, selector);
  return [rows isKindOfClass:NSArray.class] ? rows : @[];
}

- (void)prefetchAchievementSources:(NSNotification*)notification {
  if (!NSThread.isMainThread) {
    dispatch_async(dispatch_get_main_queue(), ^{ [self prefetchAchievementSources:notification]; });
    return;
  }
  Armsx2GameViewController* owner = self.gameController;
  NSDictionary* configuration = self.achievementConfiguration;
  if (!owner || self.stopInProgress || owner.closing || self.achievementPrefetchPending ||
      ![configuration[@"enabled"] boolValue] || ![configuration[@"supported"] boolValue]) return;
  // The core posts this event when the game's state becomes available, even
  // when its optional summary toast is disabled. Rich presence also posts it;
  // copy the full list only once per loaded game and controller.
  self.achievementPrefetchPending = YES;
  __weak Armsx2InternalBridgePlugin* weakSelf = self;
  __weak Armsx2GameViewController* weakOwner = owner;
  [self readRetroAchievementsForController:owner completion:^(NSDictionary<NSString*, id>* state) {
    Armsx2InternalBridgePlugin* active = weakSelf;
    if (!active || active.achievementConfiguration != configuration) return;
    active.achievementPrefetchPending = NO;
    if (!weakOwner || active.gameController != weakOwner || active.stopInProgress || weakOwner.closing) return;
    NSUInteger gameID = [state[@"gameId"] unsignedIntegerValue];
    if (![state[@"hasActiveGame"] boolValue] || ![state[@"hasAchievements"] boolValue] || gameID == 0) {
      active.achievementPrefetchOwner = nil;
      active.achievementPrefetchGameID = 0;
      return;
    }
    if (active.achievementPrefetchOwner == weakOwner && active.achievementPrefetchGameID == gameID) return;
    NSArray<NSDictionary*>* sources = [active achievementSources];
    if (sources.count == 0) return;
    RBAchievementPrefetch(sources);
    active.achievementPrefetchOwner = weakOwner;
    active.achievementPrefetchGameID = gameID;
  }];
}

- (void)presentAchievementNotification:(NSNotification*)notification {
  if (!NSThread.isMainThread) {
    dispatch_async(dispatch_get_main_queue(), ^{ [self presentAchievementNotification:notification]; });
    return;
  }
  Class bridge = NSClassFromString(@"ARMSX2Bridge");
  SEL consume = NSSelectorFromString(@"consumePendingRetroAchievementsNotification");
  if (!bridge || ![bridge respondsToSelector:consume]) return;
  id toast = ((id (*)(id, SEL))objc_msgSend)(bridge, consume);
  // Always drain the native presentation event, even after stop or when RA is
  // disabled. The engine has already processed the award independently.
  Armsx2GameViewController* owner = self.gameController;
  NSDictionary* configuration = self.achievementConfiguration;
  if (!owner || self.stopInProgress || owner.closing ||
      ![configuration[@"enabled"] boolValue] || ![configuration[@"supported"] boolValue] ||
      ![configuration[@"notifications"] boolValue]) return;
  if (!toast || ![toast respondsToSelector:@selector(title)] ||
      ![toast respondsToSelector:NSSelectorFromString(@"message")]) return;
  NSString* title = [toast valueForKey:@"title"] ?: @"";
  NSString* message = [toast valueForKey:@"message"] ?: @"";
  NSArray<NSDictionary*>* sources = [self achievementSources];
  RBAchievementPrefetch(sources);
  NSMutableArray<NSDictionary*>* matches = [NSMutableArray array];
  for (id value in sources) {
    if (![value isKindOfClass:NSDictionary.class]) continue;
    NSDictionary* row = value;
    NSString* rawTitle = [row[@"title"] isKindOfClass:NSString.class] ? row[@"title"] : @"";
    BOOL unofficial = [row[@"category"] integerValue] == 2 &&
        [title isEqual:[rawTitle stringByAppendingString:@" (Unofficial)"]];
    if (([rawTitle isEqual:title] || unofficial) && [row[@"description"] isEqual:message]) [matches addObject:row];
  }
  // No guessed ID: a summary/game title or an ambiguous toast stays original.
  NSInteger achievementID = matches.count == 1 ? [matches.firstObject[@"id"] integerValue] : 0;
  if (matches.count == 0) {
    // The pinned core's English launch notices (login score, game summary)
    // repeat what the localized central status toast already announces.
    if ([message hasPrefix:@"You have unlocked "] || [message isEqualToString:@"This game has no achievements."] ||
        ([message hasPrefix:@"Score: "] && [message containsString:@" pts"])) {
      NSLog(@"[ARMSX2] RetroAchievements launch notice replaced by the central status");
      return;
    }
    [owner showStatus:[NSString stringWithFormat:@"%@\n%@", title, message]];
    return;
  }
  NSTimeInterval duration = [toast respondsToSelector:NSSelectorFromString(@"duration")]
      ? [[toast valueForKey:@"duration"] doubleValue] : 4.0;
  __weak Armsx2InternalBridgePlugin* weakSelf = self;
  __weak Armsx2GameViewController* weakOwner = owner;
  NSString* sourceTitle = achievementID > 0 ? matches.firstObject[@"title"] : title;
  NSString* marker = achievementID > 0 && ![sourceTitle isEqual:title] ? @"(Unofficial)" : @"";
  // Points of the matched achievement, in the app language of this launch.
  if (achievementID > 0 && [matches.firstObject[@"points"] isKindOfClass:NSNumber.class]) {
    NSString* points = RBRAPointsText(configuration, [matches.firstObject[@"points"] unsignedIntegerValue]);
    marker = marker.length ? [NSString stringWithFormat:@"%@ · %@", points, marker] : points;
  }
  RBAchievementPresent(owner, achievementID, sourceTitle, message, marker, duration, 1, ^UIView* {
        UIViewController* controller = weakOwner;
        NeoExternalDisplayCoordinator* display = NeoExternalDisplayCoordinator.shared;
        if (controller && display.renderHost.placeholderView == controller.view && !display.window.hidden &&
            display.renderHost.renderView.window == display.window && display.window != nil)
          return display.window.rootViewController.view;
        return controller.view;
      }, ^BOOL {
    Armsx2InternalBridgePlugin* active = weakSelf;
    return active && weakOwner && active.achievementConfiguration == configuration &&
        active.gameController == weakOwner && !active.stopInProgress && !weakOwner.closing;
  });
}

- (void)dealloc {
  [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (NSString*)corePath {
  NSString* frameworks = NSBundle.mainBundle.privateFrameworksPath ?: @"";
  return [frameworks stringByAppendingPathComponent:@"ARMSX2Core.framework/ARMSX2Core"];
}

- (NSString*)resourcePath {
  NSString* frameworkPath = [[self corePath] stringByDeletingLastPathComponent];
  NSBundle* bundle = [NSBundle bundleWithPath:frameworkPath];
  return bundle.resourcePath ?: frameworkPath;
}

- (BOOL)loadCore:(BOOL)requireJitHandshake error:(NSString**)error {
  const BOOL coreAlreadyLoaded = self.api != NULL;

  // iOS 26+ requires a fresh nonce-bound debugger proof for EVERY JIT
  // transaction, not only the first dlopen. ARMSX2Core intentionally remains
  // process-lifetime; therefore the second and later JIT launches enter here
  // with self.api already populated. Interpreter sessions allocate no
  // executable memory and skip this debugger handshake cleanly.
  if (requireJitHandshake) {
    if (@available(iOS 26.0, *)) {
      if (!ARMSX2JitConfirmCoreLoadHandoff()) {
        if (error) {
          *error = coreAlreadyLoaded
              ? @"ARMSX2 debugger nonce proof failed at the Core reuse boundary."
              : @"ARMSX2 debugger nonce proof failed at the Core load boundary.";
        }
        return NO;
      }
    }
  }

  if (coreAlreadyLoaded) {
    if (requireJitHandshake) {
      NSLog(@"[ARMSX2] Reusing process-lifetime Core after fresh JIT nonce proof.");
    } else {
      NSLog(@"[ARMSX2] Reusing process-lifetime Core in interpreter mode.");
    }
    return YES;
  }
  NSString* path = [self corePath];
  if (![NSFileManager.defaultManager isReadableFileAtPath:path]) {
    if (error) *error = [NSString stringWithFormat:@"Embedded ARMSX2 Core is missing: %@", path];
    return NO;
  }
  dlerror();
  void* handle = dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
  if (!handle) {
    const char* detail = dlerror();
    if (error) *error = [NSString stringWithFormat:@"ARMSX2 Core dlopen failed: %s", detail ?: "unknown"];
    return NO;
  }
  auto getAPI = reinterpret_cast<NeoARMSX2GetAPI>(dlsym(handle, "NeoARMSX2_GetAPI"));
  const NeoARMSX2API* api = getAPI ? getAPI(kARMSX2ExpectedABI) : NULL;
  if (!api || api->version != kARMSX2ExpectedABI ||
      api->size < sizeof(NeoARMSX2API) || !api->prepare ||
      !api->request_jit_detach || !api->validate_jit || !api->boot ||
      !api->set_button || !api->set_sticks ||
      !api->get_upscale_multiplier || !api->get_aspect_ratio ||
      !api->get_cheats_enabled || !api->set_upscale_multiplier ||
      !api->set_aspect_ratio || !api->set_cheats_enabled ||
      !api->reload_cheats || !api->get_available_patches_json ||
      !api->set_patch_state || !api->has_save_state ||
      !api->save_state || !api->load_state ||
      !api->get_retroachievements_state_json ||
      !api->get_graphics_hacks_json || !api->set_graphics_hack ||
      !api->get_graphics_assets_json || !api->set_shader_preset ||
      !api->set_performance_overlay || !api->install_shader_pack ||
      !api->get_blending_accuracy_json || !api->set_blending_accuracy ||
      !api->get_texture_replacements_json || !api->set_texture_replacements ||
      !api->reload_texture_replacements || !api->set_texture_boot_preferences ||
      !api->expand_texture_archive ||
      !api->get_graphics_settings_json || !api->set_graphics_setting ||
      !api->get_stats) {
    if (error) *error = @"Embedded ARMSX2 Core ABI is incompatible.";
    return NO;
  }
  self.coreHandle = handle; // Intentionally process-lifetime; never dlclose Objective-C classes.
  self.api = api;
  return YES;
}

// NEOSTATION_ARMSX2_EXTERNAL_DISPLAY_V1
// Attaches the Core's render view to the external display coordinator once
// the game controller is presented and the Core booted: the Core sized its
// surface for the iPhone before the view may move, and a launch that fails
// never had a host to detach. Without a TV the coordinator only remembers
// the host and moves the view when a screen comes. Main thread (the
// coordinator asserts it); a caller on another queue is hopped there.
- (void)attachExternalDisplayForController:(Armsx2GameViewController*)controller {
  if (!NSThread.isMainThread) {
    dispatch_async(dispatch_get_main_queue(), ^{ [self attachExternalDisplayForController:controller]; });
    return;
  }
  if (!controller || !controller.coreView || controller != self.gameController || self.stopInProgress) return;
  [self detachExternalDisplayFromController:controller];
  Armsx2ExternalRenderHost* host =
      [[Armsx2ExternalRenderHost alloc] initWithRenderView:controller.coreView placeholder:controller.view];
  controller.externalRenderHost = host;
  [NeoExternalDisplayCoordinator.shared attachRenderHost:host];
}

// Returns the Core's render view to index 0 of the game view on the iPhone,
// with its iPhone frame and scale, before the Core stops and before the game
// view is dismissed. Harmless when nothing is attached. Main thread only.
- (void)detachExternalDisplayFromController:(Armsx2GameViewController*)controller {
  Armsx2ExternalRenderHost* host = controller.externalRenderHost;
  if (!host) return;
  controller.externalRenderHost = nil;
  [NeoExternalDisplayCoordinator.shared detachRenderHost:host];
}

- (void)dismissGameControllerWithCompletion:(dispatch_block_t)completion {
  NSAssert(NSThread.isMainThread, @"ARMSX2 UIKit teardown must run on main");
  Armsx2GameViewController* controller = self.gameController;
  self.gameController = nil;
  self.sessionMenu = nil;
  self.menuOpening = NO;
  // Every teardown path ends here: the render view is back on the iPhone
  // before the presentation is dismissed and before the Core releases it.
  [self detachExternalDisplayFromController:controller];
  if (controller) {
    [RBMenuGamepadNavigator detachFromMenuRoot:nil];
    [controller.menuGamepadTrigger invalidate];
    controller.menuGamepadTrigger = nil;
    [RBVideoRecordingController.sharedController stopIfActiveForEngine:@"ARMSX2"];
    [controller.translationSession invalidate];
    controller.translationSession = nil;
    controller.menuHandler = nil;
    [controller resetInput];
  }

  __weak Armsx2InternalBridgePlugin* weakSelf = self;
  void (^releaseView)(void) = ^{
    ARMSX2OrientationSetGameMask(0);
    Armsx2InternalBridgePlugin* strongSelf = weakSelf;
    if (strongSelf.api && strongSelf.api->release_render_view)
      strongSelf.api->release_render_view();
    controller.coreView = nil;
    if (completion) completion();
  };

  // Dismiss from the presenter so any child settings controller is
  // removed with the game surface. Only release g_gameRenderView after UIKit
  // confirms that the presentation hierarchy no longer owns it.
  UIViewController* presenter = controller.presentingViewController;
  if (presenter) {
    [presenter dismissViewControllerAnimated:NO completion:releaseView];
  } else if (controller.presentedViewController) {
    [controller dismissViewControllerAnimated:NO completion:releaseView];
  } else {
    releaseView();
  }
}

- (void)dismissGameController {
  [self dismissGameControllerWithCompletion:nil];
}

- (void)stopActiveSessionWithCompletion:(void (^)(BOOL success, NSString* message))completion {
  // NEOSTATION_ARMSX2_EXTERNAL_DISPLAY_V1: the Core's render view returns to
  // index 0 of the game view on the iPhone BEFORE the Core stops (the
  // external display contract); the detach belongs to the main thread, so
  // the stop hops there first and queues the Core stop from there.
  if (!NSThread.isMainThread) {
    dispatch_async(dispatch_get_main_queue(), ^{ [self stopActiveSessionWithCompletion:completion]; });
    return;
  }
  [self detachExternalDisplayFromController:self.gameController];
  [self stopLiveTelemetry];
  dispatch_async(_runtimeQueue, ^{
    if (self.stopInProgress) {
      dispatch_async(dispatch_get_main_queue(), ^{
        if (completion) completion(NO, @"ARMSX2 shutdown is already in progress.");
      });
      return;
    }
    self.stopInProgress = YES;
    ++self.shaderDownloadGeneration;
    [self.shaderDownload cancel];
    self.shaderDownload = nil;
    self.operationBusy = YES;
    const BOOL hadPresentedSession = self.gameController != nil;
    BOOL ok = YES;
    NSString* message = @"";
    if (self.api) {
      char error[512] = {};
      self.api->request_stop();
      ok = self.api->shutdown(30000, error, sizeof(error)) != 0;
      if (!ok && error[0]) message = [NSString stringWithUTF8String:error] ?: @"";
    }
    ARMSX2JitAbortTransaction();
    if (ok) {
      ARMSX2RelieveHostMemory("after_close");
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      if (!ok) {
        self.operationBusy = NO;
        self.stopInProgress = NO;
        self.gameController.closing = NO;
        [self.gameController showStatus:message.length ? message :
            @"ARMSX2 shutdown did not complete."];
        // The Core still runs and the session goes on: the game returns to
        // the TV as well.
        [self attachExternalDisplayForController:self.gameController];
        if (completion) completion(NO, message);
        return;
      }
      [self endAchievementSession];
      [self dismissGameControllerWithCompletion:^{
        self.operationBusy = NO;
        self.stopInProgress = NO;
        if (hadPresentedSession) {
          [self.channel invokeMethod:@"sessionEnded" arguments:@{
            @"reason": @"user_exit",
            @"success": @YES,
          }];
        }
        if (completion) completion(YES, message);
      }];
    });
  });
}

// Display-only launch status (account, game recognition, tracking, observed
// Hardcore) decided by the central hub from the states this host publishes.
// Main queue. The toast belongs to this controller and launch only.
- (void)registerAchievementStatusPresenterForController:(Armsx2GameViewController*)controller {
  NSDictionary* configuration = self.achievementConfiguration;
  if (!configuration || !controller) return;
  __weak Armsx2InternalBridgePlugin* weakSelf = self;
  __weak Armsx2GameViewController* weakOwner = controller;
  RBRASetStatusPresenter(configuration, ^(NSString* key, NSString* title, NSString* message,
                                          NSTimeInterval duration) {
    Armsx2InternalBridgePlugin* bridge = weakSelf;
    Armsx2GameViewController* owner = weakOwner;
    if (!bridge || !owner || bridge.gameController != owner || bridge.stopInProgress || owner.closing ||
        bridge.achievementConfiguration != configuration) return;
    NSLog(@"[ARMSX2] RetroAchievements status: %@", key);
    RBAchievementPresent(owner, 0, title, message, @"", duration, 3, ^UIView* {
        UIViewController* surfaceOwner = weakOwner;
        NeoExternalDisplayCoordinator* display = NeoExternalDisplayCoordinator.shared;
        if (surfaceOwner && display.renderHost.placeholderView == surfaceOwner.view && !display.window.hidden &&
            display.renderHost.renderView.window == display.window && display.window != nil)
          return display.window.rootViewController.view;
        return surfaceOwner.view;
      }, ^BOOL {
        Armsx2InternalBridgePlugin* active = weakSelf;
        return active && weakOwner && active.achievementConfiguration == configuration &&
            active.gameController == weakOwner && !active.stopInProgress && !weakOwner.closing;
      });
  });
}

- (void)endAchievementSession {
  NSDictionary* configuration = self.achievementConfiguration;
  self.achievementConfiguration = nil;
  self.achievementPrefetchOwner = nil;
  self.achievementPrefetchGameID = 0;
  self.achievementPrefetchPending = NO;
  if (configuration) RBRAEndSession(configuration);
}

- (void)failTransaction:(NSString*)message result:(FlutterResult)result {
  [self stopLiveTelemetry];
  BOOL stopped = YES;
  if (self.api) {
    char ignored[256] = {};
    self.api->request_stop();
    stopped = self.api->shutdown(30000, ignored, sizeof(ignored)) != 0;
  }
  ARMSX2JitAbortTransaction();
  self.operationBusy = NO;
  dispatch_async(dispatch_get_main_queue(), ^{
    if (stopped) [self endAchievementSession];
    else if (self.achievementConfiguration)
      RBRAPublishSessionState(self.achievementConfiguration, @{@"errorCode": @"cleanup_pending"});
    [self dismissGameController];
    result(@{@"success": @NO, @"message": message ?: @"ARMSX2 launch failed."});
  });
}

- (void)publishMenuStateForController:(Armsx2GameViewController*)controller
                                   message:(NSString*)message {
  if (!self.api || !controller) return;
  const float upscale = self.api->get_upscale_multiplier();
  const uint32_t aspect = self.api->get_aspect_ratio();
  const BOOL cheats = self.api->get_cheats_enabled() != 0;
  uint32_t mask = 0;
  for (uint32_t slot = 1; slot <= 5; slot++) {
    if (self.api->has_save_state(slot)) mask |= (1u << (slot - 1));
  }
  dispatch_async(dispatch_get_main_queue(), ^{
    if (self.gameController != controller) return;
    [controller updateRuntimeMenuWithUpscale:upscale
                                      aspect:aspect
                                      cheats:cheats
                               saveStateMask:mask];
    if (message.length) [controller showStatus:message];
  });
}

- (NSDictionary<NSString*, id>*)decodeRetroAchievementsState {
  if (!self.api || !self.api->get_retroachievements_state_json) return nil;
  char json[32768] = {};
  if (!self.api->get_retroachievements_state_json(json, sizeof(json))) return nil;
  NSData* data = [NSData dataWithBytes:json length:strlen(json)];
  id decoded = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  return [decoded isKindOfClass:NSDictionary.class] ? decoded : nil;
}

- (void)readRetroAchievementsForController:(Armsx2GameViewController*)controller
                                completion:(void (^)(NSDictionary<NSString*, id>* state))completion {
  NSDictionary* configuration = self.achievementConfiguration;
  dispatch_async(_runtimeQueue, ^{
    NSDictionary* state = self.gameController == controller && !self.stopInProgress
        ? [self decodeRetroAchievementsState] : nil;
    dispatch_async(dispatch_get_main_queue(), ^{
      if (self.gameController != controller || self.achievementConfiguration != configuration || self.stopInProgress) {
        if (completion) completion(nil);
        return;
      }
      if (configuration && state) {
        const BOOL gameLoaded = [state[@"hasActiveGame"] boolValue];
        const BOOL loggedIn = [state[@"loggedIn"] boolValue];
        const BOOL active = [state[@"active"] boolValue] && loggedIn &&
            gameLoaded && [state[@"hasAchievements"] boolValue];
        const BOOL hardcoreActive = [state[@"hardcoreActive"] boolValue];
        NSString* code = [configuration[@"hardcore"] boolValue] && active && gameLoaded && !hardcoreActive
            ? @"hardcore_inactive" : @"";
        // Signed in and the game identified, but its set has no achievement:
        // a final launch status, not an initialization still in progress.
        if (!active && loggedIn && gameLoaded && ![state[@"hasAchievements"] boolValue] &&
            [configuration[@"enabled"] boolValue]) code = @"RA_NO_ACHIEVEMENTS";
        RBRAPublishSessionState(configuration, @{@"active": @(active), @"gameLoaded": @(gameLoaded),
            @"loggedIn": @(loggedIn),
            @"hardcoreActive": @(hardcoreActive), @"errorCode": code,
            @"gameId": state[@"gameId"] ?: @0,
            @"totalCount": state[@"totalAchievements"] ?: @0,
            @"unlockedCount": state[@"unlockedAchievements"] ?: @0});
      }
      if (completion) completion(state);
    });
  });
}

- (void)readGraphicsHacksForController:(Armsx2GameViewController*)controller
                              completion:(void (^)(NSDictionary<NSString*, id>* state))completion {
  dispatch_async(_runtimeQueue, ^{
    NSDictionary* state=nil;
    if (self.api && self.gameController==controller && !self.stopInProgress) {
      char json[65536] = {};
      if (self.api->get_graphics_hacks_json(json,sizeof(json))) {
        NSData* data=[NSData dataWithBytes:json length:strlen(json)];
        id decoded=[NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([decoded isKindOfClass:NSDictionary.class]) state=decoded;
      }
    }
    dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(state); });
  });
}

- (void)performGraphicsHack:(NSString*)key
                      value:(NSInteger)value
                 controller:(Armsx2GameViewController*)controller
                 completion:(void (^)(BOOL success, NSString* message))completion {
  dispatch_async(_runtimeQueue, ^{
    if (!self.api || self.gameController!=controller || self.stopInProgress) {
      dispatch_async(dispatch_get_main_queue(), ^{
        if (completion) completion(NO,@"ARMSX2 session is no longer active.");
      });
      return;
    }
    char error[1024] = {};
    BOOL ok=self.api->set_graphics_hack(key.UTF8String,(int)value,error,sizeof(error))!=0;
    NSString* message=ok
        ? [controller en:@"Graphics hack updated for this game."
                      fr:@"Hack graphique mis à jour pour ce jeu."]
        : (error[0] ? [NSString stringWithUTF8String:error] : @"Graphics hack update failed.");
    dispatch_async(dispatch_get_main_queue(), ^{
      if (completion) completion(ok,message ?: @"");
    });
  });
}

- (void)readGraphicsSettingsForController:(Armsx2GameViewController*)controller
                               completion:(void (^)(NSDictionary<NSString*, id>* state))completion {
  dispatch_async(_runtimeQueue, ^{
    NSDictionary* state = nil;
    if (self.api && self.api->get_graphics_settings_json &&
        self.gameController == controller && !self.stopInProgress) {
      char json[65536] = {};
      if (self.api->get_graphics_settings_json(json, sizeof(json))) {
        NSData* data = [NSData dataWithBytes:json length:strlen(json)];
        id decoded = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([decoded isKindOfClass:NSDictionary.class]) state = decoded;
      }
    }
    dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(state); });
  });
}

- (void)performGraphicsSetting:(NSString*)key
                         value:(NSString* _Nullable)value
                         scope:(NSUInteger)scope
                    controller:(Armsx2GameViewController*)controller
                    completion:(void (^)(BOOL success, NSString* message))completion {
  dispatch_async(_runtimeQueue, ^{
    if (!self.api || !self.api->set_graphics_setting ||
        self.gameController != controller || self.stopInProgress) {
      dispatch_async(dispatch_get_main_queue(), ^{
        if (completion) completion(NO, @"ARMSX2 session is no longer active.");
      });
      return;
    }
    char error[1024] = {};
    const char* rawValue = value ? value.UTF8String : "";
    const BOOL ok = self.api->set_graphics_setting(
        (uint32_t)scope, key.UTF8String, rawValue, error, sizeof(error)) != 0;
    NSString* message = ok
        ? [controller en:@"Graphics setting updated." fr:@"Paramètre graphique mis à jour."]
        : (error[0] ? [NSString stringWithUTF8String:error] : @"Graphics setting update failed.");
    if (ok) [self publishMenuStateForController:controller message:@""];
    dispatch_async(dispatch_get_main_queue(), ^{
      if (completion) completion(ok, message ?: @"");
    });
  });
}

- (void)readAvailablePatchesForController:(Armsx2GameViewController*)controller
                                  completion:(void (^)(NSDictionary<NSString*, id>* state))completion {
  dispatch_async(_runtimeQueue, ^{
    NSDictionary* state=nil;
    if (self.api && self.gameController==controller && !self.stopInProgress) {
      char json[262144] = {};
      if (self.api->get_available_patches_json(json,sizeof(json))) {
        NSData* data=[NSData dataWithBytes:json length:strlen(json)];
        id decoded=[NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([decoded isKindOfClass:NSDictionary.class]) state=decoded;
      }
    }
    dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(state); });
  });
}

- (void)performPatchCommand:(NSString*)name
                      value:(NSInteger)value
                 controller:(Armsx2GameViewController*)controller
                 completion:(void (^)(BOOL success, NSString* message))completion {
  dispatch_async(_runtimeQueue, ^{
    if (!self.api || self.gameController!=controller || self.stopInProgress) {
      dispatch_async(dispatch_get_main_queue(), ^{
        if (completion) completion(NO,@"ARMSX2 session is no longer active.");
      });
      return;
    }
    char error[1024] = {};
    BOOL ok=self.api->set_patch_state(name.UTF8String,(int)value,error,sizeof(error))!=0;
    NSString* message=ok
        ? [controller en:@"Patch setting updated for this game."
                      fr:@"Réglage du patch mis à jour pour ce jeu."]
        : (strcmp(error, "hardcore_blocked") == 0 ? RBRALocalizedText(@"hardcoreBlocked", controller.uiLocale) :
           (error[0] ? [NSString stringWithUTF8String:error] : @"Patch update failed."));
    dispatch_async(dispatch_get_main_queue(), ^{
      if (completion) completion(ok,message ?: @"");
    });
  });
}

- (void)readSessionSnapshotForController:(Armsx2GameViewController*)controller
                                   completion:(void (^)(NSDictionary<NSString*, id>* snapshot))completion {
  dispatch_async(_runtimeQueue, ^{
    if (!self.api || self.gameController != controller || self.stopInProgress) {
      dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(nil); });
      return;
    }
    const float upscale = self.api->get_upscale_multiplier();
    const uint32_t aspect = self.api->get_aspect_ratio();
    const BOOL cheats = self.api->get_cheats_enabled() != 0;
    const BOOL hardcoreActive = [[self decodeRetroAchievementsState][@"hardcoreActive"] boolValue];
    const BOOL hardcoreGuardActive = hardcoreActive ||
        ([self.achievementConfiguration[@"enabled"] boolValue] &&
         [self.achievementConfiguration[@"hardcore"] boolValue]);
    uint32_t mask = 0;
    for (uint32_t slot = 1; slot <= 5; slot++)
      if (self.api->has_save_state(slot)) mask |= (1u << (slot - 1));
    std::vector<char> assetJSON(2 * 1024 * 1024);
    NSDictionary* assets = nil;
    if (self.api->get_graphics_assets_json(assetJSON.data(),assetJSON.size())) {
      NSData* data = [[NSString stringWithUTF8String:assetJSON.data()] dataUsingEncoding:NSUTF8StringEncoding];
      id decoded = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
      if ([decoded isKindOfClass:NSDictionary.class]) assets = decoded;
    }
    id overlayValue = [assets[@"overlay"] isKindOfClass:NSNumber.class] ? assets[@"overlay"] : nil;
    // ABI 7: blending accuracy layers of the running game (Build 482).
    NSDictionary* blending = nil;
    char blendingJSON[2048] = {};
    if (self.api->get_blending_accuracy_json(blendingJSON, sizeof(blendingJSON))) {
      NSData* data = [NSData dataWithBytes:blendingJSON length:strlen(blendingJSON)];
      id decoded = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
      if ([decoded isKindOfClass:NSDictionary.class]) blending = decoded;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      if (self.gameController != controller || self.stopInProgress) {
        if (completion) completion(nil);
        return;
      }
      if (overlayValue && [NSUserDefaults.standardUserDefaults objectForKey:kARMSX2ShowHudDefaultsKey] == nil) {
        [controller updatePerformanceOverlayPreset:[overlayValue integerValue]];
      }
      if (completion) completion(@{
        @"upscale": @(upscale),
        @"aspect": @(aspect),
        @"cheats": @(cheats),
        @"saveStateMask": @(mask),
        @"hardcoreActive": @(hardcoreActive),
        @"hardcoreGuardActive": @(hardcoreGuardActive),
        @"touch": @(controller.touchControlsVisible),
        @"touchHideWithController": @(NeoTouchHidesControlsWithController(@"ps2")),
        @"touchLayoutEditable": @YES,
        @"graphicsAssets": assets ?: @{},
        @"blending": blending ?: @{},
      });
    });
  });
}

- (void)downloadShaderPackForController:(Armsx2GameViewController*)controller
                              completion:(void (^)(BOOL, NSString*))completion {
  dispatch_async(_runtimeQueue, ^{
    if (!self.api || self.gameController != controller || self.stopInProgress || self.shaderDownload) {
      dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(NO,@"ARMSX2 shader download is unavailable."); });
      return;
    }
    // Same official RetroArch pack endpoint used by ARMSX2 iOS 2.6.
    NSURL* url=[NSURL URLWithString:@"https://buildbot.libretro.com/assets/frontend/shaders_slang.zip"];
    NSURLRequest* request=[NSURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:240];
    const uint64_t generation=++self.shaderDownloadGeneration;
    self.shaderDownload=[NSURLSession.sharedSession downloadTaskWithRequest:request
        completionHandler:^(NSURL* temporary, NSURLResponse* response, NSError* failure) {
      // NSURLSession removes its temporary file after this callback returns.
      // Move it before handing extraction to the background runtime queue.
      NSString* staged=[NSTemporaryDirectory() stringByAppendingPathComponent:
          [NSString stringWithFormat:@"armsx2-shaders-%@.zip",NSUUID.UUID.UUIDString]];
      NSHTTPURLResponse* http=[response isKindOfClass:NSHTTPURLResponse.class] ? (id)response : nil;
      NSNumber* bytes=nil;
      [temporary getResourceValue:&bytes forKey:NSURLFileSizeKey error:nil];
      NSError* diskError=nil;
      BOOL downloaded=!failure && http.statusCode==200 && temporary && bytes.unsignedLongLongValue>0 &&
          bytes.unsignedLongLongValue<=128ULL*1024*1024 &&
          [NSFileManager.defaultManager moveItemAtPath:temporary.path toPath:staged error:&diskError];
      dispatch_async(self->_runtimeQueue, ^{
        if (self.shaderDownloadGeneration==generation) self.shaderDownload=nil;
        char error[2048]={};
        BOOL active=self.shaderDownloadGeneration==generation && self.api && self.gameController==controller && !self.stopInProgress;
        BOOL ok=downloaded && active && self.api->install_shader_pack(staged.UTF8String,error,sizeof(error));
        [NSFileManager.defaultManager removeItemAtPath:staged error:nil];
        NSString* message=ok ? [controller en:@"Shader pack installed." fr:@"Pack de shaders installé."] :
            (error[0] ? [NSString stringWithUTF8String:error] :
             (failure.localizedDescription ?: diskError.localizedDescription ?: @"ARMSX2 shader download failed or session ended."));
        dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(ok,message); });
      });
    }];
    [self.shaderDownload resume];
  });
}

- (void)performGameCommand:(NSString*)command
                     value:(id)value
                controller:(Armsx2GameViewController*)controller
                completion:(void (^)(BOOL success, NSString* message))completion {
  if ([command isEqualToString:@"touch"]) {
    dispatch_async(dispatch_get_main_queue(), ^{
      if (self.gameController != controller || self.stopInProgress) {
        if (completion) completion(NO, @"ARMSX2 session is no longer active.");
        return;
      }
      controller.touchControlsVisible = [value boolValue];
      if (!controller.touchControlsVisible) [controller resetInput];
      [controller applyTouchVisibility];
      if (completion) completion(YES,
          [controller en:@"Touch controls updated." fr:@"Commandes tactiles mises à jour."]);
    });
    return;
  }

  // Build 484: "Hide touch controls when a controller is connected" (PS2).
  if ([command isEqualToString:@"touchHideWithController"]) {
    dispatch_async(dispatch_get_main_queue(), ^{
      if (self.gameController != controller || self.stopInProgress) {
        if (completion) completion(NO, @"ARMSX2 session is no longer active.");
        return;
      }
      NeoTouchSetHidesControlsWithController(@"ps2", [value boolValue]);
      [controller applyTouchVisibility];
      if (completion) completion(YES, @"");
    });
    return;
  }

  // Build 484: the touch-controls editor replaces the menu; the game stays
  // paused until the editor closes.
  if ([command isEqualToString:@"editTouchLayout"]) {
    dispatch_async(dispatch_get_main_queue(), ^{
      if (self.gameController != controller || self.stopInProgress || !self.sessionMenu || self.menuOpening) {
        if (completion) completion(NO, @"ARMSX2 session is no longer active.");
        return;
      }
      if (completion) completion(YES, @"");
      [self openTouchEditorForController:controller];
    });
    return;
  }

  if ([command isEqualToString:@"downloadShaders"]) {
    [self downloadShaderPackForController:controller completion:completion];
    return;
  }
  dispatch_async(_runtimeQueue, ^{
    if (!self.api || self.gameController != controller || self.stopInProgress) {
      dispatch_async(dispatch_get_main_queue(), ^{
        if (completion) completion(NO, @"ARMSX2 session is no longer active.");
      });
      return;
    }
    char error[1024] = {};
    BOOL ok = NO;
    NSString* success = @"";

    const BOOL forbiddenInHardcore = [command isEqualToString:@"loadState"] ||
        ([command isEqualToString:@"cheats"] && [value boolValue]);
    const BOOL hardcoreGuardActive =
        ([self.achievementConfiguration[@"enabled"] boolValue] &&
         [self.achievementConfiguration[@"hardcore"] boolValue]) ||
        [[self decodeRetroAchievementsState][@"hardcoreActive"] boolValue];
    if (forbiddenInHardcore && hardcoreGuardActive) {
      NSString* blocked = RBRALocalizedText(@"hardcoreBlocked", controller.uiLocale);
      dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(NO, blocked); });
      return;
    }
    if ([command isEqualToString:@"upscale"]) {
      ok = self.api->set_upscale_multiplier([value floatValue], error, sizeof(error)) != 0;
      NSString* format = [controller en:@"Internal resolution: %.0f×"
                                      fr:@"Résolution interne : %.0f×"];
      success = [NSString stringWithFormat:format, [value floatValue]];
    } else if ([command isEqualToString:@"aspect"]) {
      ok = self.api->set_aspect_ratio([value unsignedIntValue], error, sizeof(error)) != 0;
      success = [controller en:@"Screen format updated." fr:@"Format d’écran mis à jour."];
    } else if ([command isEqualToString:@"shader"]) {
      ok = [value isKindOfClass:NSString.class] && self.api->set_shader_preset([value UTF8String], error, sizeof(error));
      success = [controller en:@"Shader selection saved for this game." fr:@"Shader enregistré pour ce jeu."];
    } else if ([command isEqualToString:@"overlay"]) {
      const uint32_t preset = [value unsignedIntValue];
      ok = self.api->set_performance_overlay(preset, error, sizeof(error)) != 0;
      if (ok) {
        dispatch_async(dispatch_get_main_queue(), ^{
          [NSUserDefaults.standardUserDefaults setBool:(preset > 0) forKey:kARMSX2ShowHudDefaultsKey];
          if (self.gameController == controller) [controller updatePerformanceOverlayPreset:(NSInteger)preset];
        });
      }
      success = [controller en:@"Performance overlay updated for this game." fr:@"Overlay de performances mis à jour pour ce jeu."];
    } else if ([command isEqualToString:@"blending"]) {
      // This game's INI: -1 removes the game's choice (default + GameDB apply again).
      const int level = [value isKindOfClass:NSNumber.class] ? [value intValue] : NEO_ARMSX2_BLENDING_INHERIT - 1;
      ok = self.api->set_blending_accuracy(NEO_ARMSX2_BLENDING_SCOPE_GAME, level, error, sizeof(error)) != 0;
      success = level == NEO_ARMSX2_BLENDING_INHERIT
          ? [controller en:@"Blending accuracy follows the default for all PS2 games again."
                        fr:@"La précision du blending suit de nouveau la valeur par défaut des jeux PS2."]
          : [controller en:@"Blending accuracy updated for this game."
                        fr:@"Précision du blending mise à jour pour ce jeu."];
    } else if ([command isEqualToString:@"blendingDefault"]) {
      // PCSX2.ini: the default every PS2 game without its own choice follows.
      const int level = [value isKindOfClass:NSNumber.class] ? [value intValue] : NEO_ARMSX2_BLENDING_INHERIT - 1;
      ok = self.api->set_blending_accuracy(NEO_ARMSX2_BLENDING_SCOPE_DEFAULT, level, error, sizeof(error)) != 0;
      success = [controller en:@"Default blending accuracy updated for all PS2 games."
                            fr:@"Précision du blending par défaut mise à jour pour tous les jeux PS2."];
    } else if ([command isEqualToString:@"cheats"]) {
      ok = self.api->set_cheats_enabled([value boolValue] ? 1 : 0, error, sizeof(error)) != 0;
      success = [value boolValue]
          ? [controller en:@"Cheats enabled." fr:@"Cheats activés."]
          : [controller en:@"Cheats disabled." fr:@"Cheats désactivés."];
    } else if ([command isEqualToString:@"reloadCheats"]) {
      ok = self.api->reload_cheats(error, sizeof(error)) != 0;
      success = [controller en:@"Cheats and patches reloaded." fr:@"Cheats et patches rechargés."];
    } else if ([command isEqualToString:@"saveState"]) {
      const uint32_t slot = [value unsignedIntValue];
      ok = self.api->save_state(slot, 60000, error, sizeof(error)) != 0;
      NSString* format = [controller en:@"State saved in slot %u."
                                      fr:@"État sauvegardé dans le slot %u."];
      success = [NSString stringWithFormat:format, slot];
    } else if ([command isEqualToString:@"loadState"]) {
      const uint32_t slot = [value unsignedIntValue];
      ok = self.api->load_state(slot, 60000, error, sizeof(error)) != 0;
      NSString* format = [controller en:@"State loaded from slot %u."
                                      fr:@"État chargé depuis le slot %u."];
      success = [NSString stringWithFormat:format, slot];
    }

    NSString* message = ok ? success :
        (strcmp(error, "hardcore_blocked") == 0 ? RBRALocalizedText(@"hardcoreBlocked", controller.uiLocale) :
         (error[0] ? [NSString stringWithUTF8String:error] : @"ARMSX2 command failed."));
    [self publishMenuStateForController:controller message:message ?: @""];
    dispatch_async(dispatch_get_main_queue(), ^{
      if (completion) completion(ok, message ?: @"");
    });
  });
}

- (void)openTouchEditorForController:(Armsx2GameViewController*)controller {
  UINavigationController* navigation = self.sessionMenu;
  if (!navigation || self.menuOpening) return;
  self.menuOpening = YES;
  __weak Armsx2InternalBridgePlugin* weakSelf = self;
  [navigation dismissViewControllerAnimated:YES completion:^{
    Armsx2InternalBridgePlugin* bridge = weakSelf;
    if (!bridge) return;
    bridge.sessionMenu = nil;
    bridge.menuOpening = NO;
    if (bridge.gameController != controller || bridge.stopInProgress) return;
    NSLog(@"[ARMSX2] Touch controls editor opened; the game stays paused.");
    [controller beginTouchLayoutEditing:^{
      if (bridge.gameController != controller || bridge.stopInProgress) return;
      controller.controlsView.userInteractionEnabled = YES;
      [controller applyTouchVisibility];
      NSLog(@"[ARMSX2] Touch controls editor closed; the game resumes.");
      dispatch_async(bridge->_runtimeQueue, ^{
        if (bridge.api && bridge.gameController == controller && !bridge.stopInProgress)
          bridge.api->set_paused(0);
      });
    }];
  }];
}

- (void)presentSessionMenuForController:(Armsx2GameViewController*)controller {
  if (!controller || self.gameController != controller || self.stopInProgress ||
      self.menuOpening || self.sessionMenu || controller.touchEditing) return;
  self.menuOpening = YES;
  [controller resetInput];
  controller.controlsView.userInteractionEnabled = NO;

  dispatch_async(_runtimeQueue, ^{
    if (self.api && self.gameController == controller && !self.stopInProgress)
      self.api->set_paused(1);
    dispatch_async(dispatch_get_main_queue(), ^{
      if (self.gameController != controller || self.stopInProgress) {
        self.menuOpening = NO;
        controller.controlsView.userInteractionEnabled = YES;
        return;
      }

      Armsx2SessionMenu* menu = [Armsx2SessionMenu new];
      menu.gameTitle = controller.title.length ? controller.title : @"ARMSX2";
      menu.localeIdentifier = controller.uiLocale;
      [controller.translationSession setPaused:YES];
      if (controller.translationSession != nil) {
        NSString* trGameId = controller.touchGameKey.length ? controller.touchGameKey : menu.gameTitle;
        NSString* trLocale = controller.uiLocale;
        __weak Armsx2GameViewController* weakTrOwner = controller;
        __weak Armsx2SessionMenu* weakTrMenu = menu;
        menu.makeTranslationSettings = ^UIViewController* {
          return [weakTrOwner.translationSession
              makeSettingsViewControllerWithOnDismiss:nil
                                     onCloseAndResume:^{
                                       Armsx2SessionMenu* m = weakTrMenu;
                                       if (m.resumeGame) m.resumeGame();
                                     }];
        };
        menu.readTranslationSummary = ^NSString* {
          return RBTranslationMenuSummary(trGameId, trLocale);
        };
      }
      NSDictionary* raConfig = self.achievementConfiguration;
      if (raConfig && [raConfig[@"enabled"] boolValue] && [raConfig[@"supported"] boolValue]) {
        NSString* raLocale = controller.uiLocale;
        NSString* raGameTitle = menu.gameTitle;
        __weak Armsx2InternalBridgePlugin* weakRaBridge = self;
        __weak Armsx2SessionMenu* weakRaMenu = menu;
        menu.achievementsTitle = RBAchievementMenuTitle(raLocale);
        menu.readAchievementsSummary = ^NSString* {
          Armsx2InternalBridgePlugin* bridge = weakRaBridge;
          NSDictionary* state = [bridge decodeRetroAchievementsState];
          if (!state || ![state[@"hasActiveGame"] boolValue]) return nil;
          NSInteger total = [state[@"totalAchievements"] integerValue];
          if (total <= 0) return nil;
          NSInteger unlocked = [state[@"unlockedAchievements"] integerValue];
          return [NSString stringWithFormat:@"%ld/%ld", (long)unlocked, (long)total];
        };
        menu.makeAchievementsList = ^UIViewController* {
          Armsx2InternalBridgePlugin* bridge = weakRaBridge;
          NSArray<NSDictionary*>* raw = bridge ? [bridge achievementSources] : @[];
          NSMutableArray<NSDictionary*>* normalized = [NSMutableArray arrayWithCapacity:raw.count];
          for (id entry in raw) {
            if (![entry isKindOfClass:NSDictionary.class]) continue;
            NSDictionary* row = entry;
            BOOL unlocked = [row[@"unlocked"] boolValue] || [row[@"isUnlocked"] boolValue];
            NSString* progress = [row[@"measuredProgress"] isKindOfClass:NSString.class] ? row[@"measuredProgress"]
                : ([row[@"progress"] isKindOfClass:NSString.class] ? row[@"progress"] : @"");
            [normalized addObject:@{
              @"id": row[@"id"] ?: @0,
              @"title": [row[@"title"] isKindOfClass:NSString.class] ? row[@"title"] : @"",
              @"description": [row[@"description"] isKindOfClass:NSString.class] ? row[@"description"] : @"",
              @"points": row[@"points"] ?: @0,
              @"unlocked": @(unlocked),
              @"activeChallenge": @([row[@"activeChallenge"] boolValue] || [row[@"primed"] boolValue]),
              @"progress": progress ?: @"",
              @"progressPercent": row[@"measuredPercent"] ?: row[@"progressPercent"] ?: @0,
              @"unofficial": @([row[@"category"] integerValue] == 2),
            }];
          }
          return RBAchievementCreateListController(raGameTitle ?: @"", nil, normalized, raLocale, ^{
            Armsx2SessionMenu* m = weakRaMenu;
            if (m.resumeGame) m.resumeGame();
          });
        };
      }
      if (self.activeBootKind == NEO_ARMSX2_BOOT_DISC && self.activeGamePath.length && self.activeDataDirectory.length) {
        __weak Armsx2InternalBridgePlugin* weakBridge = self;
        __weak Armsx2GameViewController* weakOwner = controller;
        menu.textureHost = [self.textures sessionHostForAPI:self.api gamePath:self.activeGamePath
            dataPath:self.activeDataDirectory alive:^BOOL {
              Armsx2InternalBridgePlugin* bridge = weakBridge;
              return bridge && bridge.api && bridge.gameController == weakOwner && weakOwner && !bridge.stopInProgress;
            }];
      }
      __weak Armsx2InternalBridgePlugin* weakSelf = self;
      __weak Armsx2GameViewController* weakController = controller;

      menu.readSnapshot = ^(void (^completion)(NSDictionary<NSString*, id>* snapshot)) {
        Armsx2InternalBridgePlugin* bridge = weakSelf;
        Armsx2GameViewController* owner = weakController;
        if (!bridge || !owner) { if (completion) completion(nil); return; }
        [bridge readSessionSnapshotForController:owner completion:completion];
      };
      menu.performCommand = ^(NSString* command, id value,
                              void (^completion)(BOOL success, NSString* message)) {
        Armsx2InternalBridgePlugin* bridge = weakSelf;
        Armsx2GameViewController* owner = weakController;
        if (!bridge || !owner) {
          if (completion) completion(NO, @"ARMSX2 session is no longer active.");
          return;
        }
        [bridge performGameCommand:command value:value controller:owner completion:completion];
      };
      menu.readGraphicsHacks = ^(void (^completion)(NSDictionary<NSString*, id>* state)) {
        Armsx2InternalBridgePlugin* bridge=weakSelf;
        Armsx2GameViewController* owner=weakController;
        if (!bridge || !owner) { if (completion) completion(nil); return; }
        [bridge readGraphicsHacksForController:owner completion:completion];
      };
      menu.performGraphicsHack = ^(NSString* key, NSInteger value,
                                   void (^completion)(BOOL success, NSString* message)) {
        Armsx2InternalBridgePlugin* bridge=weakSelf;
        Armsx2GameViewController* owner=weakController;
        if (!bridge || !owner) {
          if (completion) completion(NO,@"ARMSX2 session is no longer active.");
          return;
        }
        [bridge performGraphicsHack:key value:value controller:owner completion:completion];
      };
      menu.readGraphicsSettings = ^(void (^completion)(NSDictionary<NSString*, id>* state)) {
        Armsx2InternalBridgePlugin* bridge = weakSelf;
        Armsx2GameViewController* owner = weakController;
        if (!bridge || !owner) { if (completion) completion(nil); return; }
        [bridge readGraphicsSettingsForController:owner completion:completion];
      };
      menu.performGraphicsSetting = ^(NSString* key, NSString* _Nullable value, NSUInteger scope,
                                      void (^completion)(BOOL success, NSString* message)) {
        Armsx2InternalBridgePlugin* bridge = weakSelf;
        Armsx2GameViewController* owner = weakController;
        if (!bridge || !owner) {
          if (completion) completion(NO, @"ARMSX2 session is no longer active.");
          return;
        }
        [bridge performGraphicsSetting:key value:value scope:scope controller:owner completion:completion];
      };
      menu.readPatches = ^(void (^completion)(NSDictionary<NSString*, id>* state)) {
        Armsx2InternalBridgePlugin* bridge=weakSelf;
        Armsx2GameViewController* owner=weakController;
        if (!bridge || !owner) { if (completion) completion(nil); return; }
        [bridge readAvailablePatchesForController:owner completion:completion];
      };
      menu.performPatchCommand = ^(NSString* name, NSInteger value,
                                   void (^completion)(BOOL success, NSString* message)) {
        Armsx2InternalBridgePlugin* bridge=weakSelf;
        Armsx2GameViewController* owner=weakController;
        if (!bridge || !owner) {
          if (completion) completion(NO,@"ARMSX2 session is no longer active.");
          return;
        }
        [bridge performPatchCommand:name value:value controller:owner completion:completion];
      };
      menu.importCheats = ^(NSDictionary* request,void (^completion)(NSDictionary*)) {
        Armsx2InternalBridgePlugin* bridge=weakSelf;
        Armsx2GameViewController* owner=weakController;
        if(!bridge || !owner){completion(NeoCheatFailure(@"sessionChanged"));return;}
        dispatch_async(bridge->_runtimeQueue,^{
          NSDictionary* result=NeoCheatFailure(@"sessionChanged");
          if(bridge.api && bridge.gameController==owner && !bridge.stopInProgress) {
            char json[262144]={};
            if(bridge.api->get_available_patches_json(json,sizeof(json))) {
              NSData* data=[NSData dataWithBytes:json length:strlen(json)];
              id state=[NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
              if([state isKindOfClass:NSDictionary.class]) {
                if([request[@"kind"] isEqual:@"delete"]) {
                  NSDictionary* item=nil;
                  for(NSDictionary* candidate in state[@"items"])
                    if([candidate[@"cheat"] boolValue] && [NeoField(candidate,@"id") isEqual:NeoField(request,@"id")] && [NeoField(candidate,@"name") isEqual:NeoField(request,@"name")]){item=candidate;break;}
                  NSDictionary* plan=item?NeoCheatRemovalPlan(bridge.activeDataDirectory,request,state,YES):NeoCheatFailure(@"notRemovable");
                  result=plan;
                  if([plan[@"success"] boolValue]) {
                    char error[512]={};
                    if(!bridge.api->set_patch_state([request[@"id"] UTF8String],0,error,sizeof(error)) || !NeoCommitCheatRemoval(plan)) result=NeoCheatFailure(@"writeFailed");
                    else if(!bridge.api->reload_cheats(error,sizeof(error))) {
                      [plan[@"previous"] writeToFile:plan[@"file"] options:NSDataWritingAtomic error:nil];
                      result=NeoCheatFailure(@"writeFailed");
                    } else result=@{@"success":@YES};
                  }
                  dispatch_async(dispatch_get_main_queue(),^{completion(result);});return;
                }
                NSDictionary* prepared=NeoUnifiedResolveNativeName(bridge.activeDataDirectory,request,state,YES);
                result=NeoIdentityMatches(prepared,state,YES) && NeoUnifiedNativeReceipt(bridge.activeDataDirectory,prepared)
                    ? NeoPnachImport(bridge.activeDataDirectory,prepared,state) : NeoCheatFailure(@"writeFailed");
                if ([result[@"success"] boolValue] && prepared[@"unifiedDisplayName"]) {
                  NSMutableDictionary* named=[result mutableCopy]; named[@"unifiedDisplayName"]=prepared[@"unifiedDisplayName"]; result=named;
                }
                if([result[@"success"] boolValue] && [result[@"added"] integerValue]>0) {
                  char error[512]={};
                  if(!bridge.api->reload_cheats(error,sizeof(error))) {
                    [NSFileManager.defaultManager removeItemAtPath:result[@"file"] error:nil];
                    result=NeoCheatFailure(@"writeFailed");
                  }
                }
              }
            }
          }
          dispatch_async(dispatch_get_main_queue(),^{completion(result);});
        });
      };
      menu.resumeGame = ^{
        Armsx2InternalBridgePlugin* bridge = weakSelf;
        Armsx2GameViewController* owner = weakController;
        if (!bridge || !owner || bridge.stopInProgress || bridge.menuOpening || !bridge.sessionMenu) return;
        bridge.menuOpening = YES;
        UINavigationController* navigation = bridge.sessionMenu;
        [RBMenuGamepadNavigator detachFromMenuRoot:navigation];
        [navigation dismissViewControllerAnimated:YES completion:^{
          bridge.sessionMenu = nil;
          bridge.menuOpening = NO;
          if (bridge.gameController != owner || bridge.stopInProgress) return;
          owner.controlsView.userInteractionEnabled = YES;
          [owner applyTouchVisibility];
          [owner.translationSession setPaused:NO];
          dispatch_async(bridge->_runtimeQueue, ^{
            if (bridge.api && bridge.gameController == owner && !bridge.stopInProgress)
              bridge.api->set_paused(0);
          });
        }];
      };
      menu.quitGame = ^{
        Armsx2InternalBridgePlugin* bridge = weakSelf;
        if (!bridge || bridge.stopInProgress) return;
        bridge.menuOpening = YES;
        bridge.sessionMenu.view.userInteractionEnabled = NO;
        [bridge stopActiveSessionWithCompletion:^(BOOL success, NSString* message) {
          if (!success) {
            bridge.menuOpening = NO;
            bridge.sessionMenu.view.userInteractionEnabled = YES;
          }
        }];
      };

      UINavigationController* navigation = [[UINavigationController alloc] initWithRootViewController:menu];
      navigation.modalPresentationStyle = UIModalPresentationOverFullScreen;
      navigation.modalInPresentation = YES;
      self.sessionMenu = navigation;
      controller.title = controller.title.length ? controller.title : @"ARMSX2";
      [controller presentViewController:navigation animated:YES completion:^{
        self.menuOpening = NO;
      }];
      __weak Armsx2SessionMenu* weakNavMenu = menu;
      [RBMenuGamepadNavigator attachToMenuRoot:navigation onRequestClose:^{
        Armsx2SessionMenu* m = weakNavMenu;
        if (m.resumeGame) m.resumeGame();
      }];
    });
  });
}

- (void)handleMethodCall:(FlutterMethodCall*)call result:(FlutterResult)result {
  if ([call.method isEqualToString:@"graphicsAvailability"]) {
    NSString* frameworks = NSBundle.mainBundle.privateFrameworksPath ?: @"";
    NSString* mvkPath = [frameworks stringByAppendingPathComponent:@"MoltenVK.framework/MoltenVK"];
    const BOOL moltenVK = [NSFileManager.defaultManager isReadableFileAtPath:mvkPath];
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    BOOL metalFX = NO;
    if (device) {
      Class descriptorClass = NSClassFromString(@"MTLFXSpatialScalerDescriptor");
      SEL sel = NSSelectorFromString(@"supportsDevice:");
      if (descriptorClass && [descriptorClass respondsToSelector:sel]) {
        metalFX = ((BOOL (*)(id, SEL, id))objc_msgSend)(descriptorClass, sel, device) != NO;
      }
    }
    result(@{
      @"corePresent": @([NSFileManager.defaultManager isReadableFileAtPath:[self corePath]]),
      @"metalAvailable": @(device != nil),
      @"gpuName": device.name ?: @"",
      @"metalFXAvailable": @(metalFX),
      @"moltenVKAvailable": @(moltenVK),
      @"defaultRenderer": @(NEO_ARMSX2_RENDERER_METAL),
    });
    return;
  }

  if ([call.method isEqualToString:@"diagnostics"]) {
    NSString* path = [self corePath];
    result(@{
      @"corePresent": @([NSFileManager.defaultManager isReadableFileAtPath:path]),
      @"coreLoaded": @(self.api != NULL),
      @"busy": @(self.operationBusy),
      @"abi": @(self.api ? self.api->version : 0),
      @"sourceRevision": self.api && self.api->source_revision
          ? [NSString stringWithUTF8String:self.api->source_revision] : @"",
    });
    return;
  }

  if ([call.method isEqualToString:@"stop"]) {
    [self stopActiveSessionWithCompletion:^(BOOL success, NSString* message) {
      result(@{@"success": @(success), @"message": message ?: @""});
    }];
    return;
  }

  // Build 485: HD texture packs of a PS2 game (library side, no Core needed).
  if ([self.textures handleMethodCall:call result:result]) return;

  if (![call.method isEqualToString:@"launch"]) {
    result(FlutterMethodNotImplemented);
    return;
  }

  if (self.operationBusy || self.gameController || self.achievementConfiguration) {
    result(@{@"success": @NO, @"message": @"An ARMSX2 transaction is already active."});
    return;
  }
  NSDictionary* args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
  NSNumber* transactionNumber = [args[@"transaction"] isKindOfClass:NSNumber.class] ? args[@"transaction"] : nil;
  NSString* gamePath = [args[@"gamePath"] isKindOfClass:NSString.class] ? args[@"gamePath"] : @"";
  BOOL biosBoot = [args[@"bootBios"] boolValue];
  NSString* dataPath = [args[@"dataPath"] isKindOfClass:NSString.class] ? args[@"dataPath"] : @"";
  NSString* biosDirectory = [args[@"biosDirectory"] isKindOfClass:NSString.class] ? args[@"biosDirectory"] : @"";
  NSString* biosFilename = [args[@"biosFilename"] isKindOfClass:NSString.class] ? args[@"biosFilename"] : @"";
  BOOL useJit = [args[@"useJit"] isKindOfClass:NSNumber.class] ? [args[@"useJit"] boolValue] : YES;
  NSString* uiLocale = [args[@"uiLocale"] isKindOfClass:NSString.class]
      ? ARMSX2CanonicalLocale(args[@"uiLocale"]) : @"en";
  if (!transactionNumber || transactionNumber.unsignedLongLongValue == 0 ||
      (!biosBoot && ![gamePath hasPrefix:@"/"]) || (biosBoot && gamePath.length != 0) ||
      ![dataPath hasPrefix:@"/"] || ![biosDirectory hasPrefix:@"/"]) {
    result(@{@"success": @NO, @"message": @"Invalid ARMSX2 launch parameters."});
    return;
  }
  if (!biosBoot && ![NSFileManager.defaultManager isReadableFileAtPath:gamePath]) {
    result(@{@"success": @NO, @"message": @"The selected PS2 game is not readable."});
    return;
  }

  NSDictionary* achievementConfiguration = [RBRATakeLaunchConfiguration(args, @"armsx2") copy] ?: @{};
  self.achievementConfiguration = achievementConfiguration;
  RBRAPublishSessionState(achievementConfiguration, @{@"active": @NO, @"gameLoaded": @NO,
      @"hardcoreActive": @NO, @"errorCode": @""});
  self.operationBusy = YES;
  dispatch_async(_runtimeQueue, ^{
    ARMSX2RelieveHostMemory("before_launch");
    NSString* loadError = nil;
    if (![self loadCore:useJit error:&loadError]) {
      [self failTransaction:loadError result:result];
      return;
    }

    __block Armsx2GameViewController* controller = nil;
    dispatch_sync(dispatch_get_main_queue(), ^{
      UIViewController* root = ARMSX2RootViewController();
      if (!root || root.view.window == nil) return;
      controller = [Armsx2GameViewController new];
      controller.api = self.api;
      controller.jitActive = useJit;
      controller.uiLocale = uiLocale;
      controller.title = biosBoot ? [controller en:@"PS2 BIOS" fr:@"BIOS PS2"] :
          (gamePath.lastPathComponent.stringByDeletingPathExtension ?: @"ARMSX2");
      // Build 484: per-game touch layout key (the game file; none for the BIOS).
      controller.touchGameKey = biosBoot ? nil : gamePath.lastPathComponent;
      __weak Armsx2InternalBridgePlugin* weakSelf = self;
      __weak Armsx2GameViewController* weakController = controller;
      controller.closeHandler = ^{
        [weakSelf stopActiveSessionWithCompletion:^(BOOL success, NSString* message) {}];
      };
      controller.menuHandler = ^{
        Armsx2InternalBridgePlugin* strongSelf = weakSelf;
        Armsx2GameViewController* strongController = weakController;
        if (!strongSelf || !strongController) return;
        [strongSelf presentSessionMenuForController:strongController];
      };
      controller.performanceOverlayToggleHandler = ^(BOOL enabled) {
        Armsx2InternalBridgePlugin* strongSelf = weakSelf;
        Armsx2GameViewController* strongController = weakController;
        if (!strongSelf || !strongController) return;
        dispatch_async(strongSelf->_runtimeQueue, ^{
          if (!strongSelf.api || !strongSelf.api->set_performance_overlay ||
              strongSelf.gameController != strongController || strongSelf.stopInProgress) return;
          char ignored[256] = {};
          strongSelf.api->set_performance_overlay(enabled ? 1u : 0u, ignored, sizeof(ignored));
        });
      };
      [controller loadViewIfNeeded];
      if (!controller.coreView) { controller = nil; return; }
      __weak Armsx2GameViewController* weakTrController = controller;
      controller.translationSession = [RBTranslationSessionHandle
          attachWithEngineId:@"armsx2"
                      gameId:controller.touchGameKey.length ? controller.touchGameKey : controller.title
                   gameTitle:controller.title
                      locale:controller.uiLocale
            overlayContainer:controller.view
          renderViewProvider:^UIView* {
            Armsx2GameViewController* strongOwner = weakTrController;
            return strongOwner.coreView;
          }
          screenDescriptorsProvider:nil];
      // A skin chosen for the console or game decides the orientations: the
      // application mask is set BEFORE the presentation, so a phone held
      // sideways opens upright for a portrait-only skin. Without a skin
      // nothing changes. Released in dismissGameControllerWithCompletion,
      // after a stop and after a failed launch alike.
      if (controller.skinOverlay.hasSkin) {
        ARMSX2OrientationSetGameMask([controller skinOrientationMask]);
      }
      [root presentViewController:controller animated:NO completion:nil];
      self.gameController = controller;
    });
    if (!controller) {
      [self failTransaction:@"ARMSX2 render view could not be created." result:result];
      return;
    }

    NSFileManager* fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:dataPath withIntermediateDirectories:YES attributes:nil error:nil];

    char error[2048] = {};
    NeoARMSX2Configuration config = {};
    config.size = sizeof(config);
    config.transaction = transactionNumber.unsignedLongLongValue;
    config.data_directory = dataPath.fileSystemRepresentation;
    self.activeDataDirectory = dataPath;
    self.activeGamePath = biosBoot ? @"" : gamePath;
    NSString* resources = [self resourcePath];
    config.resource_directory = resources.fileSystemRepresentation;
    config.bios_directory = biosDirectory.fileSystemRepresentation;
    config.bios_filename = biosFilename.length ? biosFilename.fileSystemRepresentation : "";
    config.event = NULL;
    config.context = NULL;
    const BOOL achievementsEnabled = [achievementConfiguration[@"enabled"] boolValue] &&
        [achievementConfiguration[@"supported"] boolValue] && !biosBoot;
    NSString* raUsername = [achievementConfiguration[@"username"] isKindOfClass:NSString.class]
        ? achievementConfiguration[@"username"] : @"";
    NSString* raToken = [achievementConfiguration[@"token"] isKindOfClass:NSString.class]
        ? achievementConfiguration[@"token"] : @"";
    NeoARMSX2RALaunchConfiguration ra = {};
    ra.size = sizeof(ra);
    ra.enabled = achievementsEnabled ? 1u : 0u;
    ra.hardcore = achievementsEnabled && [achievementConfiguration[@"hardcore"] boolValue] ? 1u : 0u;
    ra.notifications = achievementsEnabled && [achievementConfiguration[@"notifications"] boolValue] ? 1u : 0u;
    ra.username = raUsername.UTF8String;
    ra.token = raToken.UTF8String;
    config.achievements = &ra;
    config.jit_mode = useJit ? NEO_ARMSX2_JIT_MODE_REQUIRED : NEO_ARMSX2_JIT_MODE_INTERPRETER;

    if (!self.api->prepare(&config, 120000, error, sizeof(error))) {
      NSString* message = error[0] ? [NSString stringWithUTF8String:error] : @"ARMSX2 Core preparation failed.";
      [self failTransaction:message result:result];
      return;
    }
    if (useJit) {
      memset(error, 0, sizeof(error));
      if (!self.api->request_jit_detach(error, sizeof(error))) {
        NSString* message = error[0] ? [NSString stringWithUTF8String:error] : @"ARMSX2 debugger detach request failed.";
        [self failTransaction:message result:result];
        return;
      }

      NSString* detachMessage = nil;
      if (!ARMSX2JitWaitForDetach(120.0, &detachMessage)) {
        [self failTransaction:detachMessage ?: @"ARMSX2 helper did not confirm debugger detach." result:result];
        return;
      }

      memset(error, 0, sizeof(error));
      if (!self.api->validate_jit(error, sizeof(error))) {
        NSString* message = error[0] ? [NSString stringWithUTF8String:error] : @"ARMSX2 post-detach JIT validation failed.";
        [self failTransaction:message result:result];
        return;
      }
    }

    NSString* ext = gamePath.pathExtension.lowercaseString;
    uint32_t kind = biosBoot ? NEO_ARMSX2_BOOT_BIOS :
        ([ext isEqualToString:@"elf"] ? NEO_ARMSX2_BOOT_ELF : NEO_ARMSX2_BOOT_DISC);
    memset(error, 0, sizeof(error));
    // HD textures chosen in the library reach the game's INI once the Core has
    // identified the disc, before its first frame. Not fatal: the INI stays as is.
    if (kind == NEO_ARMSX2_BOOT_DISC &&
        !self.api->set_texture_boot_preferences([self.textures bootPreferencesJSONForDataPath:dataPath].UTF8String,
                                                error, sizeof(error)))
      NSLog(@"[ARMSX2] HD texture choices not passed to the Core: %s", error);
    self.activeBootKind = kind;
    memset(error, 0, sizeof(error));
    const char* bootPath = biosBoot ? "" : gamePath.fileSystemRepresentation;
    if (!self.api->boot(bootPath, kind, 120000, error, sizeof(error))) {
      NSString* message = error[0] ? [NSString stringWithUTF8String:error] : @"ARMSX2 boot failed.";
      [self failTransaction:message result:result];
      return;
    }

    self.operationBusy = NO;
    if (kind == NEO_ARMSX2_BOOT_DISC) [self.textures recordBootForAPI:self.api gamePath:gamePath dataPath:dataPath];
    NSString* telBackend = ARMSX2BackendFromSettings(self.api);
    NSString* telTitleId = ARMSX2ExtractDiscIdentity(gamePath, biosBoot);
    [self startLiveTelemetryWithTitleId:telTitleId
                              titleName:controller.title ?: telTitleId
                                backend:telBackend];
    NSNumber* bootOverlay = nil;
    if (self.api->get_graphics_assets_json) {
      std::vector<char> assetJSON(2 * 1024 * 1024);
      if (self.api->get_graphics_assets_json(assetJSON.data(), assetJSON.size())) {
        NSData* data = [[NSString stringWithUTF8String:assetJSON.data()] dataUsingEncoding:NSUTF8StringEncoding];
        id decoded = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if ([decoded isKindOfClass:NSDictionary.class] && [decoded[@"overlay"] isKindOfClass:NSNumber.class]) {
          bootOverlay = decoded[@"overlay"];
        }
      }
    }
    [self publishMenuStateForController:controller message:
        useJit
            ? [controller en:@"ARMSX2 ready." fr:@"ARMSX2 prêt."]
            : [controller en:@"ARMSX2 ready (Interpreter)." fr:@"ARMSX2 prêt (interpréteur)."]];
    NSString* revision = self.api->source_revision
        ? [NSString stringWithUTF8String:self.api->source_revision] : @"";
    dispatch_async(dispatch_get_main_queue(), ^{
      NSUserDefaults* defs = NSUserDefaults.standardUserDefaults;
      if ([defs objectForKey:kARMSX2ShowHudDefaultsKey] != nil) {
        [controller updatePerformanceOverlayPreset:[defs boolForKey:kARMSX2ShowHudDefaultsKey] ? 1 : 0];
      } else if (bootOverlay) {
        [controller updatePerformanceOverlayPreset:[bootOverlay integerValue]];
      }
      // Presented earlier and booted with the surface the Core sized for the
      // iPhone: from here the render view may be shown on the TV.
      [self attachExternalDisplayForController:controller];
      // The game is running: the hub may now announce its RA status.
      if (!biosBoot) [self registerAchievementStatusPresenterForController:controller];
      [self readRetroAchievementsForController:controller completion:nil];
      result(@{
        @"success": @YES,
        @"transaction": transactionNumber,
        @"bootKind": kind == NEO_ARMSX2_BOOT_BIOS ? @"bios" :
            (kind == NEO_ARMSX2_BOOT_ELF ? @"elf" : @"disc"),
        @"cpuMode": useJit ? @"jit" : @"interpreter",
        @"jitActive": @(useJit),
        @"sourceRevision": revision ?: @"",
        @"message": @"ARMSX2 entered Running.",
      });
    });
  });
}

- (void)startLiveTelemetryWithTitleId:(NSString*)titleId
                              titleName:(NSString*)titleName
                                backend:(NSString*)backend {
  [self stopLiveTelemetry];
  self.liveTelemetryGeneration = RBLiveTelemetryBeginSession(
      @"armsx2",
      backend ?: @"metal",
      titleId ?: @"armsx2",
      titleName ?: @"ARMSX2",
      @"PS2/ARMSX2-telemetry.jsonl",
      @"renderer,upscale,aspect,thermal,memory_footprint_mb,fps,vps,target_fps,speed_pct,frame_ms,p99_ms,gpu_ms,gpu_max_ms,present_gpu_ms,dvfs_scale,gs_ms,ee_ms,vu_ms,vu1_interp_ms,vu0_interp_ms,iop_interp_ms,ee_block_hit_pct,ee_fast_op_pct,gs_perfmon");
  dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _runtimeQueue);
  self.liveTelemetryTimer = t;
  dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
                            NSEC_PER_SEC, (uint64_t)(0.1 * NSEC_PER_SEC));
  __weak Armsx2InternalBridgePlugin* weakSelf = self;
  NSString* backendCopy = [backend copy] ?: @"metal";
  __block NSString* activeTitleId = [titleId copy] ?: @"armsx2";
  NSString* titleNameCopy = [titleName copy] ?: @"ARMSX2";
  RBGpuDvfsEstimator* telDvfs = [[RBGpuDvfsEstimator alloc] init];
  dispatch_source_set_event_handler(t, ^{
    Armsx2InternalBridgePlugin* strongSelf = weakSelf;
    if (!strongSelf || strongSelf.stopInProgress || !strongSelf.gameController) return;
    if (strongSelf.liveTelemetryGeneration == 0 || !RBLiveTelemetryIsCaptureActive(@"armsx2")) return;

    task_vm_info_data_t vmInfo = {0};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    double footprintMB = 0.0;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmInfo, &count) == KERN_SUCCESS) {
      footprintMB = (double)vmInfo.phys_footprint / (1024.0 * 1024.0);
    }
    const double availMB = (double)os_proc_available_memory() / (1024.0 * 1024.0);
    Armsx2GameViewController* owner = strongSelf.gameController;

    NeoARMSX2Stats stats = {};
    stats.size = sizeof(NeoARMSX2Stats);
    stats.present_gpu_ms = -1.0f;
    stats.target_fps = -1.0f;
    const BOOL hasStats = (strongSelf.api && strongSelf.api->get_stats &&
                           strongSelf.api->get_stats(&stats) != 0);
    const BOOL hasExt = hasStats &&
        stats.size >= offsetof(NeoARMSX2Stats, disc_serial) + sizeof(stats.disc_serial);
    const BOOL hasInterpProbe = hasStats && stats.size >= sizeof(NeoARMSX2Stats);

    if (hasExt && stats.disc_serial[0] != '\0') {
      NSString* serial = [NSString stringWithUTF8String:stats.disc_serial];
      if (serial.length > 0 && ![serial isEqualToString:activeTitleId]) {
        activeTitleId = serial;
        RBLiveTelemetryUpdateContext(
            strongSelf.liveTelemetryGeneration,
            backendCopy,
            activeTitleId,
            titleNameCopy,
            nil);
      }
    }

    auto round2 = [](double v) -> double { return round(v * 100.0) / 100.0; };
    auto round3 = [](double v) -> double { return round(v * 1000.0) / 1000.0; };
    const float upscaleVal = (hasStats && std::isfinite(stats.upscale_multiplier) && stats.upscale_multiplier > 0.0f)
        ? stats.upscale_multiplier : owner.upscaleMultiplier;
    NSMutableDictionary* payload = [NSMutableDictionary dictionaryWithDictionary:@{
      @"title_id": activeTitleId,
      @"renderer": backendCopy,
      @"upscale_multiplier": @(round2((double)upscaleVal)),
      @"aspect_ratio": @(owner.aspectRatio),
      @"phys_footprint_mb": @(round(footprintMB * 10.0) / 10.0),
      @"available_mem_mb": @(round(availMB * 10.0) / 10.0),
      @"thermal_state": @(NSProcessInfo.processInfo.thermalState),
      @"low_power": @(NSProcessInfo.processInfo.isLowPowerModeEnabled),
    }];

    if (hasStats) {
      if (std::isfinite(stats.fps) && stats.fps >= 0.0f) payload[@"fps"] = @(round2(stats.fps));
      if (std::isfinite(stats.vps) && stats.vps >= 0.0f) payload[@"vps"] = @(round2(stats.vps));
      if (std::isfinite(stats.speed_pct) && stats.speed_pct >= 0.0f) payload[@"speed_pct"] = @(round2(stats.speed_pct));
      if (std::isfinite(stats.frame_ms) && stats.frame_ms >= 0.0f) payload[@"frame_ms"] = @(round3(stats.frame_ms));
      if (std::isfinite(stats.p99_ms) && stats.p99_ms >= 0.0f) payload[@"p99_ms"] = @(round3(stats.p99_ms));
      payload[@"gpu_timer_ok"] = @(stats.gpu_timer_ok != 0);
      if (stats.gpu_timer_ok && std::isfinite(stats.gpu_ms) && stats.gpu_ms >= 0.0f) {
        payload[@"gpu_ms"] = @(round3(stats.gpu_ms));
      }
      if (std::isfinite(stats.gs_ms) && stats.gs_ms >= 0.0f) payload[@"gs_ms"] = @(round3(stats.gs_ms));
      if (std::isfinite(stats.ee_ms) && stats.ee_ms >= 0.0f) payload[@"ee_ms"] = @(round3(stats.ee_ms));
      payload[@"jit_active"] = @(stats.jit_active != 0);
      payload[@"cpu_mode"] = stats.jit_active ? @"jit" : @"interpreter";
      if (hasExt) {
        if (std::isfinite(stats.target_fps) && stats.target_fps > 0.0f) {
          payload[@"target_fps"] = @(round2(stats.target_fps));
        }
        if (std::isfinite(stats.vu_ms) && stats.vu_ms >= 0.0f) payload[@"vu_ms"] = @(round3(stats.vu_ms));
        if (std::isfinite(stats.present_gpu_ms) && stats.present_gpu_ms > 0.0f) {
          payload[@"present_gpu_ms"] = @(round3(stats.present_gpu_ms));
          if (stats.renderer == NEO_ARMSX2_RENDERER_METAL && stats.gpu_timer_ok &&
              std::isfinite(stats.gpu_ms) && stats.gpu_ms > 0.0f &&
              ((std::isfinite(stats.vps) && stats.vps >= 5.0f) ||
               (std::isfinite(stats.fps) && stats.fps >= 5.0f))) {
            const uint64_t scaleQ = (uint64_t)llround((double)upscaleVal * 4.0);
            const uint64_t cfgKey = ((uint64_t)(stats.renderer & 0xFF) << 48) |
                                    ((stats.metalfx_active ? 1ull : 0ull) << 40) |
                                    ((scaleQ & 0xFFu) << 32);
            [telDvfs recordReferencePassMs:(double)stats.present_gpu_ms configKey:cfgKey];
            const double maxClockMs = [telDvfs effectiveGpuMsForRawGpuMs:(double)stats.gpu_ms
                                                             referenceMs:(double)stats.present_gpu_ms];
            if (std::isfinite(maxClockMs) && maxClockMs > 0.0) {
              payload[@"gpu_max_ms"] = @(round3(maxClockMs));
              payload[@"dvfs_scale"] = @(round2(telDvfs.dvfsScale));
            }
          }
        }
        if (std::isfinite(stats.draw_calls) && stats.draw_calls >= 0.0f) payload[@"draw_calls"] = @(round2(stats.draw_calls));
        if (std::isfinite(stats.render_passes) && stats.render_passes >= 0.0f) payload[@"render_passes"] = @(round2(stats.render_passes));
        if (std::isfinite(stats.barriers) && stats.barriers >= 0.0f) payload[@"barriers"] = @(round2(stats.barriers));
        if (std::isfinite(stats.texture_uploads) && stats.texture_uploads >= 0.0f) payload[@"texture_uploads"] = @(round2(stats.texture_uploads));
        if (std::isfinite(stats.texture_copies) && stats.texture_copies >= 0.0f) payload[@"texture_copies"] = @(round2(stats.texture_copies));
        if (std::isfinite(stats.readbacks) && stats.readbacks >= 0.0f) payload[@"readbacks"] = @(round2(stats.readbacks));
        if (std::isfinite(stats.gpu_waits) && stats.gpu_waits >= 0.0f) payload[@"gpu_waits"] = @(round2(stats.gpu_waits));
        if (std::isfinite(stats.pipeline_switches) && stats.pipeline_switches >= 0.0f) payload[@"pipeline_switches"] = @(round2(stats.pipeline_switches));
        payload[@"metalfx_active"] = @(stats.metalfx_active != 0);
        if (stats.disc_serial[0] != '\0') {
          NSString* serial = [NSString stringWithUTF8String:stats.disc_serial];
          if (serial.length > 0) payload[@"disc_serial"] = serial;
        }
        if (stats.disc_crc != 0) {
          payload[@"disc_crc"] = [NSString stringWithFormat:@"%08X", stats.disc_crc];
        }
        if (hasInterpProbe) {
          if (std::isfinite(stats.vu1_interp_ms) && stats.vu1_interp_ms >= 0.0f) {
            payload[@"vu1_interp_ms"] = @(round3(stats.vu1_interp_ms));
          }
          if (std::isfinite(stats.vu0_interp_ms) && stats.vu0_interp_ms >= 0.0f) {
            payload[@"vu0_interp_ms"] = @(round3(stats.vu0_interp_ms));
          }
          if (std::isfinite(stats.iop_interp_ms) && stats.iop_interp_ms >= 0.0f) {
            payload[@"iop_interp_ms"] = @(round3(stats.iop_interp_ms));
          }
          if (std::isfinite(stats.ee_block_hit_pct) && stats.ee_block_hit_pct >= 0.0f) {
            payload[@"ee_block_hit_pct"] = @(round2(stats.ee_block_hit_pct));
          }
          if (std::isfinite(stats.ee_fast_op_pct) && stats.ee_fast_op_pct >= 0.0f) {
            payload[@"ee_fast_op_pct"] = @(round2(stats.ee_fast_op_pct));
          }
        }
      }
    }

    if ([NSJSONSerialization isValidJSONObject:payload]) {
      NSData* data = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
      NSString* jsonStr = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
      if (jsonStr.length) {
        RBLiveTelemetryEmitEvent(
            strongSelf.liveTelemetryGeneration,
            @"telemetry_window",
            jsonStr,
            hasStats ? @"pso_compiles" : @"ee_fps,gs_gpu_ms,vu_ms,internal_frame_times,pso_compiles");
      }
    }
  });
  dispatch_resume(t);
}

- (void)stopLiveTelemetry {
  dispatch_source_t t = self.liveTelemetryTimer;
  self.liveTelemetryTimer = nil;
  if (t) dispatch_source_cancel(t);
  uint64_t gen = self.liveTelemetryGeneration;
  self.liveTelemetryGeneration = 0;
  if (gen != 0) RBLiveTelemetryEndSession(gen);
}

@end
