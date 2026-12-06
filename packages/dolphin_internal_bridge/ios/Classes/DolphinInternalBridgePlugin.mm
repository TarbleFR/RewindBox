#import <external_display/NeoExternalDisplayCoordinator.h>
#import <achievement_translation/RBAchievementTranslation.h>
#import <retro_achievements_session/RBRASession.h>
#import <dlfcn.h>
#include <atomic>
#import "DolphinInternalBridgePlugin.h"
#import "DolphinSessionMenu.h"
#import "DolphinRetroAchievementsAccount.h"
#include "DOLCheatCatalogue.h"
#include "DOLWiimmfi.h"
#include <cmath>
#import <Network/Network.h>
#include "NeoUnifiedNativeImport.h"
#import "DolphinFramePacing.h"
#include "DolphinDisplayTrial.h"
#include "DOLShaderStore.h"
#include "DOLTextureSettings.h"
#import "DolphinPerformanceOverlay.h"
#import "DolphinSessionLifecycle.h"
#include "TouchController/DolphinPhoneShakeRouting.h"
#include "TouchController/DolphinShakeAssignment.h"
#include "DolphinPhoneShakePreferences.h"
#import "DolphinExternalDisplay.h"
#import "DolphinRecordingController.h"
#import "DOLTouchLayout.h"
#import "DOLSkinOverlay.h"
#import "DOLOrientationPolicy.h"
#import "DOLSessionChromePolicy.h"
#import "DOLOrientation.h"
#import <dolphin_internal_bridge/dolphin_internal_bridge-Swift.h>
#import <GameController/GameController.h>

#import <AVFoundation/AVFoundation.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#import <Security/Security.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <malloc/malloc.h>
#import <poll.h>
#import <stdio.h>
#import <string.h>
#import <arpa/inet.h>
#import <netinet/in.h>
#import <sys/socket.h>
#import <sys/types.h>
#import <unistd.h>

#import <atomic>

extern "C" {
char* neostation_dolphin_save_identity(const char* game_path, const char* expected_system);
int32_t neostation_dolphin_initialize(const char* user_directory,
                                      const char* system_directory,
                                      const char* log_path);
int32_t neostation_dolphin_configure_achievements_session(int32_t enabled, int32_t hardcore,
    int32_t notifications, const char* username, const char* api_token);
char* neostation_dolphin_achievements_snapshot(void);
int32_t neostation_dolphin_validate_image(const char* game_path,
                                          const char* expected_system,
                                          const char* log_path);
// Bit 0: legacy breakpoint returned. Bit 1: executable probe returned 42.
int32_t neostation_dolphin_prepare_legacy_jit(const char* log_path);
// Bit 0: JITARM64 initialized. Bit 1: Metal presenter initialized.
// Bit 2: game accepted and submitted to the core.
int32_t neostation_dolphin_launch(const char* game_path,
                                  const char* expected_system,
                                  void* metal_layer,
                                  double metal_scale,
                                  const char* log_path);
int32_t neostation_dolphin_is_running(void);
int32_t neostation_dolphin_set_paused(int32_t paused);
int32_t neostation_dolphin_stop(const char* log_path);
char* neostation_dolphin_menu_snapshot(int32_t wii, int32_t slot);
int32_t neostation_dolphin_menu_apply(const char* request_json);
char* neostation_dolphin_cheats_snapshot(void);
int32_t neostation_dolphin_set_cheats_enabled(int32_t enabled);
int32_t neostation_dolphin_set_cheat_enabled(const char* type, int32_t index, int32_t enabled);
char* neostation_dolphin_download_gecko_codes(void);
char* neostation_dolphin_state_snapshot(void);
int32_t neostation_dolphin_state_operation(int32_t slot, int32_t load);
int32_t neostation_dolphin_restart(void);
int32_t neostation_dolphin_validate_wii_menu(const char* log_path);
int32_t neostation_dolphin_launch_wii_menu(void* metal_layer, double metal_scale, const char* log_path);
char* neostation_dolphin_performance_snapshot(void);
int32_t neostation_dolphin_refresh_controllers(void);
void neostation_dolphin_release_touches(void);

void* SecTaskCreateFromSelf(CFAllocatorRef allocator);
CFTypeRef SecTaskCopyValueForEntitlement(void* task,
                                         CFStringRef entitlement,
                                         CFErrorRef* error);
int csops(pid_t pid, unsigned int ops, void* useraddr, size_t usersize);
}

#ifndef CS_OPS_STATUS
#define CS_OPS_STATUS 0
#endif
#ifndef CS_DEBUGGED
#define CS_DEBUGGED 0x10000000
#endif

static NSDictionary* DOLReadCheatSnapshot(void) {
  char* text=neostation_dolphin_cheats_snapshot();
  if(!text)return nil;
  NSData* data=[NSData dataWithBytes:text length:strlen(text)];free(text);
  id decoded=[NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  return [decoded isKindOfClass:NSDictionary.class]?decoded:nil;
}

static NSDictionary* DOLReadAchievementState(void) {
  char* text = neostation_dolphin_achievements_snapshot();
  if (!text) return nil;
  NSData* data = [NSData dataWithBytes:text length:strlen(text)];
  free(text);
  id decoded = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  return [decoded isKindOfClass:NSDictionary.class] ? decoded : nil;
}

static NSString* const kDolphinChannel = @"neostation/dolphin_internal";
static NSString* const kDolphinRequestType = @"com.neogamelab.neostation.dolphin-jit-request";
static NSTimeInterval const kHelperLaunchTimeout = 30.0;
static NSTimeInterval const kDebuggerAttachTimeout = 240.0;
static NSTimeInterval const kLegacyCompletionTimeout = 90.0;

static void DOLAppendJSONLog(NSString* path,
                             NSString* stage,
                             NSString* message,
                             NSDictionary* _Nullable details) {
  if (path.length == 0) return;
  @synchronized([DolphinInternalBridgePlugin class]) {
    NSMutableDictionary* entry = [@{
      @"timestamp" : @([[NSDate date] timeIntervalSince1970]),
      @"engine" : @"dolphin_internal",
      @"stage" : stage ?: @"unknown",
      @"message" : message ?: @"",
    } mutableCopy];
    if (details != nil) [entry addEntriesFromDictionary:details];
    NSError* jsonError = nil;
    NSData* data = [NSJSONSerialization dataWithJSONObject:entry options:0 error:&jsonError];
    if (data == nil || jsonError != nil) return;

    NSFileManager* fm = NSFileManager.defaultManager;
    NSString* directory = [path stringByDeletingLastPathComponent];
    [fm createDirectoryAtPath:directory
  withIntermediateDirectories:YES
                   attributes:nil
                        error:nil];
    if (![fm fileExistsAtPath:path]) [fm createFileAtPath:path contents:nil attributes:nil];
    NSFileHandle* handle = [NSFileHandle fileHandleForWritingAtPath:path];
    if (handle == nil) return;
    @try {
      [handle seekToEndOfFile];
      [handle writeData:data];
      [handle writeData:[@"\n" dataUsingEncoding:NSUTF8StringEncoding]];
      [handle synchronizeFile];
    } @catch (__unused NSException* exception) {
    }
    [handle closeFile];
  }
}

static BOOL DOLHostHasGetTaskAllow(void) {
  void* task = SecTaskCreateFromSelf(NULL);
  if (task == NULL) return NO;
  CFTypeRef value = SecTaskCopyValueForEntitlement(
      task, CFSTR("get-task-allow"), NULL);
  BOOL result = value == kCFBooleanTrue;
  if (value != NULL) CFRelease(value);
  CFRelease(task);
  return result;
}

static BOOL DOLHostIsDebugged(void) {
  uint32_t flags = 0;
  if (csops(getpid(), CS_OPS_STATUS, &flags, sizeof(flags)) != 0) return NO;
  return (flags & CS_DEBUGGED) != 0;
}

static UIViewController* _Nullable DOLRootViewController(void) {
  UIWindow* keyWindow = nil;
  if (@available(iOS 13.0, *)) {
    for (UIScene* scene in UIApplication.sharedApplication.connectedScenes) {
      if (scene.activationState != UISceneActivationStateForegroundActive ||
          ![scene isKindOfClass:UIWindowScene.class]) {
        continue;
      }
      for (UIWindow* window in ((UIWindowScene*)scene).windows) {
        if (window.isKeyWindow) {
          keyWindow = window;
          break;
        }
      }
      if (keyWindow != nil) break;
    }
  }
  if (keyWindow == nil) {
    for (UIWindow* window in UIApplication.sharedApplication.windows) {
      if (window.isKeyWindow) {
        keyWindow = window;
        break;
      }
    }
  }
  UIViewController* controller = keyWindow.rootViewController;
  while (controller.presentedViewController != nil) {
    controller = controller.presentedViewController;
  }
  return controller;
}

// Optional additive presentation export. An older core retains its original OSD;
// the new IPA validator requires this export in the newly compiled core.
typedef void (*DOLAchievementPresenter)(uint64_t, uint32_t, const char*, const char*, uint32_t, const char*, int);
static std::atomic<uint64_t> DOLAchievementNextSession{1};
static NSString* const DOLAchievementNotification = @"RewindBoxDolphinAchievementPresentation";
static void DOLSetAchievementPresenter(DOLAchievementPresenter presenter, uint64_t session) {
  typedef void (*Setter)(DOLAchievementPresenter, uint64_t);
  Setter setter = reinterpret_cast<Setter>(dlsym(RTLD_DEFAULT, "neostation_dolphin_set_achievement_presenter"));
  if (setter) setter(presenter, session);
}
static void DOLReceiveAchievement(uint64_t session, uint32_t achievementID, const char* title,
                                  const char* description, uint32_t points, const char* progress, int kind) {
  @autoreleasepool {
    // The event and all core-owned pointers expire when this callback returns.
    NSDictionary* copied = @{@"session": @(session), @"id": @(achievementID), @"points": @(points), @"kind": @(kind),
      @"title": title ? ([NSString stringWithUTF8String:title] ?: @"") : @"",
      @"description": description ? ([NSString stringWithUTF8String:description] ?: @"") : @"",
      @"progress": progress ? ([NSString stringWithUTF8String:progress] ?: @"") : @""};
    dispatch_async(dispatch_get_main_queue(), ^{
      [NSNotificationCenter.defaultCenter postNotificationName:DOLAchievementNotification object:nil userInfo:copied];
    });
  }
}

@interface DOLDolphinViewController : UIViewController
/// The skin's orientations, or landscape while a controller hides the skin.
- (UIInterfaceOrientationMask)skinOrientationMask;
@property(nonatomic, readonly) MTKView* metalView;
@property(nonatomic, copy, nullable) dispatch_block_t closeHandler;
@property(nonatomic, copy, nullable) dispatch_block_t menuHandler;
@property(nonatomic, copy) NSString* menuLabel;
@property(nonatomic, copy) NSDictionary<NSString*, NSString*>* labels;
@property(nonatomic, strong) DolphinPerformanceOverlay* performanceOverlay;
@property(nonatomic, strong) UIButton* performanceButton;
@property(nonatomic, strong) UILabel* recordingIndicator;
@property(nonatomic, assign) BOOL showingPerformance;
@property(nonatomic, assign) NSUInteger performanceGeneration;
@property(nonatomic, assign) BOOL wii;
@property(nonatomic, strong) DOLTouchOverlay* touchOverlay;
// Build 484: stored touch layout, controller policy and on-screen editor.
@property(nonatomic, strong) DOLTouchLayout* touchLayout;
@property(nonatomic, strong) NeoTouchControllerMonitor* controllerMonitor;
@property(nonatomic, assign) BOOL touchEditing;
@property(nonatomic, copy, nullable) NSString* touchGameKey;
@property(nonatomic, copy, nullable) NSString* touchGameTitle;
@property(nonatomic, assign) BOOL acceptsTouchInput;
@property(nonatomic, strong) DolphinFramePacing* framePacing;
@property(nonatomic, assign) NSUInteger controllerGeneration;
// Build 442: dedicated output on an external screen; the hint replaces the
// game image on the iPhone while the controls stay here.
@property(nonatomic, strong, nullable) DolphinExternalDisplay* externalDisplay;
@property(nonatomic, strong) UILabel* externalHint;
// Controller skins (docs/dolphin-skins.md): only when the console (or the
// game) has a GameCube or Wii skin chosen in Consoles › Skins.
@property(nonatomic, strong, nullable) DOLSkinOverlay* skinOverlay;
@property(nonatomic, assign) BOOL renderSurfaceLocked;
@property(nonatomic, assign) CGSize lockedRenderSize;
// The floating menu and performance buttons, and their two placements: beside
// each other at the safe area's corner, or the performance toggle inside the
// skin's game screen (DOLSessionChromePolicy.h).
@property(nonatomic, strong) UIButton* floatingMenuButton;
@property(nonatomic, copy) NSArray<NSLayoutConstraint*>* chromeFloating;
@property(nonatomic, copy) NSArray<NSLayoutConstraint*>* chromeInScreen;
@property(nonatomic, strong) NSLayoutConstraint* performanceScreenLeading;
@property(nonatomic, strong) NSLayoutConstraint* performanceScreenTop;
- (void)lockRenderSurface;
- (void)placeRenderSurface;
- (void)syncSkinOverlay;
- (void)refreshTouchVisibility;
- (void)applyTouchVisibility;
- (void)beginTouchLayoutEditing:(dispatch_block_t)completion;
- (void)suspendTouchInput;
@end

@implementation DOLDolphinViewController {
  MTKView* _metalView;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    self.modalPresentationStyle = UIModalPresentationFullScreen;
    self.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
  }
  return self;
}

- (void)loadView {
  // Build 442: a plain container owns the Metal view (index 0) and the
  // controls above it, so the Metal view alone can move to an external screen.
  UIView* container = [[UIView alloc] initWithFrame:UIScreen.mainScreen.bounds];
  container.backgroundColor = UIColor.blackColor;
  container.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
  self.view = container;
  id<MTLDevice> device = MTLCreateSystemDefaultDevice();
  _metalView = [[MTKView alloc] initWithFrame:container.bounds device:device];
  _metalView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
  _metalView.enableSetNeedsDisplay = NO;
  // Dolphin presents directly to CAMetalLayer. MTKView must not run a second
  // display loop or acquire drawables while the emulator owns the surface.
  _metalView.paused = YES;
  _metalView.backgroundColor = UIColor.blackColor;
  [container addSubview:_metalView];

  UILabel* hint = [UILabel new];
  hint.translatesAutoresizingMaskIntoConstraints = NO;
  hint.text = DOLPacingText(@"externalActive", self.labels[@"__locale"] ?: @"en");
  hint.textColor = [UIColor colorWithWhite:0.75 alpha:1];
  hint.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
  hint.textAlignment = NSTextAlignmentCenter;
  hint.numberOfLines = 0;
  hint.hidden = YES;
  hint.accessibilityIdentifier = @"dolphin.externalDisplay.hint";
  [container addSubview:hint];
  self.externalHint = hint;
  [NSLayoutConstraint activateConstraints:@[
    [hint.centerXAnchor constraintEqualToAnchor:container.centerXAnchor],
    [hint.centerYAnchor constraintEqualToAnchor:container.centerYAnchor],
    [hint.widthAnchor constraintLessThanOrEqualToAnchor:container.widthAnchor multiplier:0.6],
  ]];

  self.touchOverlay = [[DOLTouchOverlay alloc] initWithWii:self.wii];
  // Translated session labels (DolphinShakeLocale); GameCube has no Shake control.
  self.touchOverlay.shakeAccessibilityLabel = self.labels[@"shakeTouchButton"];
  self.touchOverlay.shakeAccessibilityHint = self.labels[@"shakeTouchHint"];
  self.touchOverlay.frame = self.view.bounds;
  self.touchOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
  [self.view addSubview:self.touchOverlay];
  // Build 484: the stored layout (GameCube, Wii Remote + Nunchuk, Classic)
  // places the original controls; a turn of the surface releases held ones.
  self.touchLayout = [[DOLTouchLayout alloc] initWithOverlay:self.touchOverlay locale:self.labels[@"__locale"]];
  self.touchLayout.gameKey = self.touchGameKey;
  __weak DOLDolphinViewController* weakController = self;
  self.touchLayout.orientationChanged = ^{ [weakController releaseTouchInput]; };
  self.controllerMonitor = [[NeoTouchControllerMonitor alloc] initWithChangeHandler:^(__unused BOOL connected) {
    [weakController applyTouchVisibility];
  }];
  [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(touchPreferenceChanged:)
      name:NeoTouchControllerPreferenceDidChangeNotification object:nil];
  // Controller skins (docs/dolphin-skins.md): a skin chosen for this console
  // or game replaces the DolphiniOS pad and shows the game in its screen.
  // Without one there is no overlay and nothing below changes.
  DOLSkinOverlay* skin = [[DOLSkinOverlay alloc] initWithWii:self.wii gameKey:self.touchGameKey];
  if (skin.hasSkin) {
    skin.frame = container.bounds;
    skin.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    skin.menuHandler = ^{ [weakController menuPressed:nil]; };
    skin.layoutChanged = ^{ [weakController syncSkinOverlay]; };
    [container addSubview:skin];
    self.skinOverlay = skin;
    self.touchOverlay.stateHandler = ^{ [weakController syncSkinOverlay]; };
    // The skin places the Metal view; the container's turns no longer resize it.
    _metalView.autoresizingMask = UIViewAutoresizingNone;
  }
  self.acceptsTouchInput = YES;
  self.controllerGeneration = 1;
  for (NSString* name in @[GCKeyboardDidConnectNotification,GCKeyboardDidDisconnectNotification])
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(markControllersChanged) name:name object:nil];
  for (NSNotificationName name in @[GCControllerDidConnectNotification, GCControllerDidDisconnectNotification])
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(refreshTouchVisibility) name:name object:nil];
  [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(releaseTouchInput)
      name:UIApplicationWillResignActiveNotification object:nil];
  [self refreshTouchVisibility];

  UIButton* close = [UIButton buttonWithType:UIButtonTypeSystem];
  close.translatesAutoresizingMaskIntoConstraints = NO;
  close.accessibilityLabel = self.menuLabel;
  close.layer.cornerRadius = 18.0;
  close.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.55];
  close.tintColor = UIColor.whiteColor;
  UIImage* image = [UIImage systemImageNamed:@"line.3.horizontal"];
  [close setImage:image forState:UIControlStateNormal];
  [close addTarget:self action:@selector(menuPressed:) forControlEvents:UIControlEventTouchUpInside];
  [self.view addSubview:close];
  UIButton* performance = [UIButton buttonWithType:UIButtonTypeSystem];
  performance.translatesAutoresizingMaskIntoConstraints = NO;
  performance.accessibilityLabel = self.labels[@"performance"] ?: @"Performance";
  performance.accessibilityValue = self.labels[@"off"] ?: @"Off";
  performance.layer.cornerRadius = 18.0;
  performance.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.55];
  performance.tintColor = UIColor.whiteColor;
  [performance setImage:[UIImage systemImageNamed:@"chart.xyaxis.line"] forState:UIControlStateNormal];
  [performance addTarget:self action:@selector(performancePressed:) forControlEvents:UIControlEventTouchUpInside];
  self.performanceButton = performance;
  [self.view addSubview:performance];
  self.recordingIndicator = [UILabel new];
  self.recordingIndicator.translatesAutoresizingMaskIntoConstraints = NO;
  self.recordingIndicator.text = @"● REC 50";
  self.recordingIndicator.textColor = UIColor.systemRedColor;
  self.recordingIndicator.backgroundColor = [UIColor colorWithWhite:0 alpha:0.65];
  self.recordingIndicator.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightSemibold];
  self.recordingIndicator.accessibilityLabel = self.labels[@"recording"];
  self.recordingIndicator.hidden = YES;
  [self.view addSubview:self.recordingIndicator];
  self.performanceOverlay = [[DolphinPerformanceOverlay alloc] initWithLabels:self.labels];
  self.performanceOverlay.translatesAutoresizingMaskIntoConstraints = NO;
  self.performanceOverlay.hidden = YES;
  [self.view addSubview:self.performanceOverlay];
  self.floatingMenuButton = close;
  self.chromeFloating = @[
    [performance.leadingAnchor constraintEqualToAnchor:close.trailingAnchor constant:8.0],
    [performance.centerYAnchor constraintEqualToAnchor:close.centerYAnchor],
    [self.performanceOverlay.leadingAnchor constraintEqualToAnchor:close.leadingAnchor],
    [self.performanceOverlay.topAnchor constraintEqualToAnchor:close.bottomAnchor constant:8.0],
  ];
  self.performanceScreenLeading = [performance.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor];
  self.performanceScreenTop = [performance.topAnchor constraintEqualToAnchor:self.view.topAnchor];
  self.chromeInScreen = @[
    self.performanceScreenLeading, self.performanceScreenTop,
    [self.performanceOverlay.leadingAnchor constraintEqualToAnchor:performance.leadingAnchor],
    [self.performanceOverlay.topAnchor constraintEqualToAnchor:performance.bottomAnchor constant:8.0],
  ];
  [NSLayoutConstraint activateConstraints:self.chromeFloating];
  [NSLayoutConstraint activateConstraints:@[
    [performance.widthAnchor constraintEqualToConstant:44.0],
    [performance.heightAnchor constraintEqualToConstant:44.0],
    [self.recordingIndicator.leadingAnchor constraintEqualToAnchor:performance.trailingAnchor constant:8.0],
    [self.recordingIndicator.centerYAnchor constraintEqualToAnchor:performance.centerYAnchor],
    [self.performanceOverlay.widthAnchor constraintEqualToConstant:300.0],
    [self.performanceOverlay.heightAnchor constraintEqualToConstant:188.0],
    [close.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:12.0],
    [close.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:12.0],
    [close.widthAnchor constraintEqualToConstant:44.0],
    [close.heightAnchor constraintEqualToConstant:44.0],
  ]];
}

- (MTKView*)metalView {
  return _metalView;
}

- (void)releaseTouchInput {
  if (!self.acceptsTouchInput) return;
  [self.skinOverlay releaseAllInputs];
  neostation_dolphin_release_touches();
}

#pragma mark Controller skins (docs/dolphin-skins.md)

- (void)viewDidLayoutSubviews {
  [super viewDidLayoutSubviews];
  if (self.skinOverlay == nil) return;
  [self.skinOverlay layoutIfNeeded];
  [self syncSkinOverlay];
}

// The skin's art stays under a menu (only its input stops); a connected
// controller (the console's preference) and the layout editor hide it, and
// the DolphiniOS pad is hidden while it shows.
- (void)syncSkinOverlay {
  DOLSkinOverlay* skin = self.skinOverlay;
  if (skin == nil) return;
  const BOOL shown = skin.layoutActive && !self.touchEditing &&
      !NeoTouchControlsShouldHide([self touchConsole], self.controllerMonitor.connected, YES, NO, NO);
  const BOOL interactive = shown && self.acceptsTouchInput && !self.touchOverlay.hidden &&
      self.touchOverlay.userInteractionEnabled && self.presentedViewController == nil;
  if (!interactive) [skin releaseAllInputs];
  skin.hidden = !shown;
  skin.userInteractionEnabled = interactive;
  self.touchOverlay.padHiddenBySkin = shown;
  [self placeRenderSurface];
  [self placeSessionChrome];
  [self syncSkinOrientation];
}

// The skin's orientations apply only while the skin can show. A connected
// controller (the console's preference) hides it: the session then turns as
// without a skin (landscape), so a portrait-only skin no longer keeps a
// controller player upright. The locked surface is fitted, never stretched,
// in the other orientation (placeRenderSurface). The editor shows the skin.
- (UIInterfaceOrientationMask)skinOrientationMask {
  DOLSkinOverlay* skin = self.skinOverlay;
  if (skin == nil) return UIInterfaceOrientationMaskLandscape;
  if (!self.touchEditing &&
      NeoTouchControlsShouldHide([self touchConsole], self.controllerMonitor.connected, YES, NO, NO)) {
    return UIInterfaceOrientationMaskLandscape;
  }
  return skin.supportedOrientationMask;
}

- (void)syncSkinOrientation {
  DOLSkinOverlay* skin = self.skinOverlay;
  // Only while presented: the dismissal releases the application mask (0).
  if (skin == nil || !skin.portraitAvailable || self.presentingViewController == nil || self.isBeingDismissed) return;
  const UIInterfaceOrientationMask mask = [self skinOrientationMask];
  if (DOLOrientationGameMask() == mask) return;
  DOLOrientationSetGameMask(mask);
  [self setNeedsUpdateOfSupportedInterfaceOrientations];
}

// The session's floating buttons never cover the skin's controls
// (DOLSessionChromePolicy.h): its own Menu replaces the floating one, and the
// performance toggle moves into the corner of the skin's game screen.
- (void)placeSessionChrome {
  DOLSkinOverlay* skin = self.skinOverlay;
  UIButton* menu = self.floatingMenuButton;
  if (skin == nil || menu == nil || self.performanceButton == nil) return;
  const BOOL shown = !skin.hidden && skin.layoutActive && !CGRectIsNull(skin.screenFrame);
  const CGRect screen = shown ? [skin convertRect:skin.screenFrame toView:self.view] : CGRectZero;
  const DOLChromePlacement placement = DOLSessionChromePlace(
      shown, skin.hasMenuControl,
      (DOLChromeRect){screen.origin.x, screen.origin.y, screen.size.width, screen.size.height}, 44.0, 8.0);
  // Only real changes: this runs from viewDidLayoutSubviews.
  if (menu.hidden != !placement.showMenuButton) menu.hidden = !placement.showMenuButton;
  const BOOL inScreen = self.chromeInScreen.firstObject.active;
  if (placement.performanceInScreen) {
    if (self.performanceScreenLeading.constant != placement.performanceX)
      self.performanceScreenLeading.constant = placement.performanceX;
    if (self.performanceScreenTop.constant != placement.performanceY)
      self.performanceScreenTop.constant = placement.performanceY;
    if (inScreen) return;
    [NSLayoutConstraint deactivateConstraints:self.chromeFloating];
    [NSLayoutConstraint activateConstraints:self.chromeInScreen];
  } else {
    if (!inScreen) return;
    [NSLayoutConstraint deactivateConstraints:self.chromeInScreen];
    [NSLayoutConstraint activateConstraints:self.chromeFloating];
  }
}

// Dolphin reads its render surface once, when the core starts. Until then
// the Metal view takes the shape of the skin's screen; afterwards it keeps
// that size and only a transform moves it (as on the external screen).
- (void)placeRenderSurface {
  DOLSkinOverlay* skin = self.skinOverlay;
  MTKView* render = _metalView;
  if (skin == nil || render == nil || self.externalDisplay.active || render.superview != self.view) return;
  const CGRect bounds = self.view.bounds;
  if (bounds.size.width < 1 || bounds.size.height < 1) return;
  const BOOL inScreen = !skin.hidden && skin.layoutActive && !CGRectIsNull(skin.screenFrame) &&
      skin.screenFrame.size.width >= 1 && skin.screenFrame.size.height >= 1;
  const CGRect target = inScreen ? [skin convertRect:skin.screenFrame toView:self.view] : bounds;
  if (!self.renderSurfaceLocked) {
    render.transform = CGAffineTransformIdentity;
    render.frame = CGRectIntegral(target);
    return;
  }
  const CGSize size = self.lockedRenderSize;
  if (size.width < 1 || size.height < 1) return;
  const CGRect whole = CGRectIntegral(target);
  if (CGSizeEqualToSize(whole.size, size)) {
    // The place the surface was read for: exactly over it, point for point (its
    // outer fraction of a point lies under the skin's body).
    render.transform = CGAffineTransformIdentity;
    render.bounds = CGRectMake(0, 0, size.width, size.height);
    render.center = CGPointMake(CGRectGetMidX(whole), CGRectGetMidY(whole));
    return;
  }
  // Another place (the other orientation's screen, the whole view without the skin):
  // fitted inside it with one scale, never stretched.
  const CGFloat scale = MIN(target.size.width / size.width, target.size.height / size.height);
  render.transform = CGAffineTransformIdentity;
  render.bounds = CGRectMake(0, 0, size.width, size.height);
  render.center = CGPointMake(CGRectGetMidX(target), CGRectGetMidY(target));
  render.transform = CGAffineTransformMakeScale(scale, scale);
}

- (void)lockRenderSurface {
  if (self.renderSurfaceLocked) return;
  DOLSkinOverlay* skin = self.skinOverlay;
  if (skin != nil) {
    [self.view layoutIfNeeded];
    [skin layoutIfNeeded];
    [self syncSkinOverlay];
    // The core reads the surface now and keeps its size, so it must have the shape of
    // the game's place in the bounds the session SETTLES in. Right after the presentation
    // UIKit may still give the bounds of the screen that opened the session: a phone held
    // sideways (the RewindBox menu) opening a portrait-only skin would lock a full-screen
    // landscape surface, later fitted into the upright skin's screen with bands above
    // and below.
    CGRect settled = self.view.bounds;
    if (DOLPolicyBoundsWillTurn((unsigned)[self skinOrientationMask], settled.size.width, settled.size.height)) {
      settled = CGRectMake(0, 0, settled.size.height, settled.size.width);
    }
    const BOOL skinShown = !self.touchEditing &&
        !NeoTouchControlsShouldHide([self touchConsole], self.controllerMonitor.connected, YES, NO, NO);
    CGRect target = skinShown ? [skin screenFrameForBounds:settled] : CGRectNull;
    if (CGRectIsNull(target) || target.size.width < 1 || target.size.height < 1) target = settled;
    if (!self.externalDisplay.active && _metalView.superview == self.view && settled.size.width >= 1 &&
        settled.size.height >= 1) {
      const CGSize size = CGRectIntegral(target).size;
      _metalView.transform = CGAffineTransformIdentity;
      _metalView.bounds = CGRectMake(0, 0, size.width, size.height);
      [_metalView layoutIfNeeded];
      // The drawable keeps the size Dolphin reads now, whatever moves the view.
      _metalView.autoResizeDrawable = NO;
      const CGFloat scale = _metalView.contentScaleFactor;
      _metalView.drawableSize = CGSizeMake(round(size.width * scale), round(size.height * scale));
    } else {
      [_metalView layoutIfNeeded];
      _metalView.autoResizeDrawable = NO;
    }
  }
  self.lockedRenderSize = _metalView.bounds.size;
  self.renderSurfaceLocked = YES;
  if (skin != nil) [self placeRenderSurface];
}

- (void)suspendTouchInput {
  self.touchOverlay.sessionInputActive = NO;
  self.touchOverlay.userInteractionEnabled = NO;
  [self releaseTouchInput];
  self.acceptsTouchInput = NO;
}

- (void)markControllersChanged {
  if (!NSThread.isMainThread) {dispatch_async(dispatch_get_main_queue(),^{[self markControllersChanged];});return;}
  self.controllerGeneration++;
}

- (void)refreshTouchVisibility {
  if (!NSThread.isMainThread) {
    dispatch_async(dispatch_get_main_queue(), ^{ [self refreshTouchVisibility]; });
    return;
  }
  if (!self.acceptsTouchInput) return;
  [self markControllersChanged];
  [self releaseTouchInput];
  [self.controllerMonitor refresh];
  [self applyTouchVisibility];
}

- (void)setTouchGameKey:(NSString*)touchGameKey {
  _touchGameKey = [touchGameKey copy];
  self.touchLayout.gameKey = touchGameKey;
}

- (NSString*)touchConsole {
  return self.wii ? @"wii" : @"gc";
}

- (void)touchPreferenceChanged:(NSNotification*)notification {
  NSString* console = notification.userInfo[@"console"];
  if (!console || [console isEqualToString:[self touchConsole]]) [self applyTouchVisibility];
}

// Build 484: the touch controls are hidden while a menu is presented and,
// when the console's preference allows it (default), while a compatible
// controller is connected. Hiding releases every held control first; the
// menu button is not part of the overlay and stays available. The editor
// shows them whatever the controller.
- (void)applyTouchVisibility {
  if (!NSThread.isMainThread) {
    dispatch_async(dispatch_get_main_queue(), ^{ [self applyTouchVisibility]; });
    return;
  }
  if (!self.acceptsTouchInput) return;
  // Dolphin has no Touch controls switch: a presented menu covers the session.
  const BOOL hidden = NeoTouchControlsShouldHide([self touchConsole], self.controllerMonitor.connected, YES,
                                                 self.presentedViewController != nil, self.touchEditing);
  if (hidden && !self.touchOverlay.hidden) {
    [self.touchOverlay cancelTouchInteractions];
    [self releaseTouchInput];
  }
  self.touchOverlay.hidden = hidden;
}

- (void)beginTouchLayoutEditing:(dispatch_block_t)completion {
  if (self.touchEditing || !self.touchLayout || !self.acceptsTouchInput) {
    if (completion) completion();
    return;
  }
  self.touchEditing = YES;
  // Nothing held may survive into the editor, and nothing reaches the game.
  [self.touchOverlay cancelTouchInteractions];
  [self releaseTouchInput];
  self.touchOverlay.userInteractionEnabled = NO;
  self.touchOverlay.hidden = NO;
  NeoTouchLayoutEditor* editor = [[NeoTouchLayoutEditor alloc] initWithHost:self.touchLayout
      layoutKey:self.touchLayout.layoutKey gameKey:self.touchLayout.gameKey title:self.touchGameTitle
      locale:self.labels[@"__locale"] store:NeoTouchLayoutStore.sharedStore];
  editor.controllerConnected = self.controllerMonitor.connected;
  __weak DOLDolphinViewController* weakSelf = self;
  editor.finished = ^(__unused BOOL saved) {
    DOLDolphinViewController* strongSelf = weakSelf;
    if (!strongSelf) return;
    strongSelf.touchEditing = NO;
    [strongSelf.touchLayout endEditingOverride];
    [strongSelf applyTouchVisibility];
    if (completion) completion();
  };
  [editor presentOverCanvas];
}

- (void)dealloc {
  [self.externalDisplay stop];
  [self.framePacing stop];
  [self.controllerMonitor invalidate];
  [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)closePressed:(__unused id)sender {
  if (self.closeHandler != nil) self.closeHandler();
}

- (void)performancePressed:(__unused id)sender {
  if (!self.acceptsTouchInput) return;
  self.showingPerformance = !self.showingPerformance;
  ++self.performanceGeneration;
  [self.performanceOverlay reset];
  self.performanceOverlay.hidden = !self.showingPerformance;
  self.performanceButton.tintColor = self.showingPerformance ? UIColor.systemGreenColor : UIColor.whiteColor;
  self.performanceButton.accessibilityValue = self.labels[self.showingPerformance ? @"on" : @"off"];
}

- (void)menuPressed:(__unused id)sender {
  if (self.menuHandler != nil) self.menuHandler();
}

- (BOOL)prefersHomeIndicatorAutoHidden {
  return YES;
}

- (BOOL)prefersStatusBarHidden {
  return YES;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
  // Portrait skins (docs/dolphin-skins.md): portrait only for a portrait-only
  // skin, both for a skin with two layouts, landscape without a skin. UIKit
  // intersects this with the application mask (DOLOrientation).
  return [self skinOrientationMask];
}

@end

@interface DOLHelperSession : NSObject
@property(nonatomic, readonly) uint16_t port;
@property(nonatomic, readonly) NSString* token;
@property(nonatomic, readonly) BOOL connected;
@property(nonatomic, readonly) BOOL finished;
@property(nonatomic, readonly) BOOL success;
@property(nonatomic, readonly) NSString* finalMessage;
@property(nonatomic, readonly) NSArray<NSString*>* logs;
@property(nonatomic, strong, nullable) id extensionObject;
@property(nonatomic, strong, nullable) id requestIdentifier;
- (nullable instancetype)initWithLogPath:(NSString*)logPath error:(NSError**)error;
- (void)startReader;
- (BOOL)waitUntilConnected:(NSTimeInterval)timeout;
- (BOOL)waitUntilAttached:(NSTimeInterval)timeout;
- (BOOL)waitUntilFinished:(NSTimeInterval)timeout;
- (void)close;
@end

@implementation DOLHelperSession {
  int _listener;
  int _client;
  uint16_t _port;
  NSString* _token;
  NSString* _logPath;
  NSCondition* _condition;
  BOOL _connected;
  BOOL _attached;
  BOOL _finished;
  BOOL _success;
  NSString* _finalMessage;
  NSMutableArray<NSString*>* _mutableLogs;
  dispatch_queue_t _readerQueue;
}

- (nullable instancetype)initWithLogPath:(NSString*)logPath error:(NSError**)error {
  self = [super init];
  if (!self) return nil;

  _listener = socket(AF_INET, SOCK_STREAM, 0);
  _client = -1;
  if (_listener < 0) {
    if (error != NULL) {
      *error = [NSError errorWithDomain:@"NeoStationDolphin"
                                   code:1001
                               userInfo:@{NSLocalizedDescriptionKey : @"Could not create the helper loopback socket."}];
    }
    return nil;
  }

  int reuse = 1;
  setsockopt(_listener, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));
  struct sockaddr_in address = {};
  address.sin_family = AF_INET;
  address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  address.sin_port = 0;
  if (bind(_listener, (struct sockaddr*)&address, sizeof(address)) != 0 ||
      listen(_listener, 1) != 0) {
    close(_listener);
    _listener = -1;
    if (error != NULL) {
      *error = [NSError errorWithDomain:@"NeoStationDolphin"
                                   code:1002
                               userInfo:@{NSLocalizedDescriptionKey : @"Could not bind the helper loopback socket."}];
    }
    return nil;
  }

  socklen_t length = sizeof(address);
  if (getsockname(_listener, (struct sockaddr*)&address, &length) != 0) {
    close(_listener);
    _listener = -1;
    if (error != NULL) {
      *error = [NSError errorWithDomain:@"NeoStationDolphin"
                                   code:1003
                               userInfo:@{NSLocalizedDescriptionKey : @"Could not determine the helper socket port."}];
    }
    return nil;
  }

  _port = ntohs(address.sin_port);
  _token = NSUUID.UUID.UUIDString;
  _logPath = [logPath copy];
  _condition = [[NSCondition alloc] init];
  _mutableLogs = [[NSMutableArray alloc] init];
  _finalMessage = @"";
  _readerQueue = dispatch_queue_create("com.neogamelab.neostation.dolphin.helper-reader", DISPATCH_QUEUE_SERIAL);
  return self;
}

- (uint16_t)port { return _port; }
- (NSString*)token { return _token; }

- (BOOL)connected {
  [_condition lock];
  BOOL value = _connected;
  [_condition unlock];
  return value;
}

- (BOOL)finished {
  [_condition lock];
  BOOL value = _finished;
  [_condition unlock];
  return value;
}

- (BOOL)success {
  [_condition lock];
  BOOL value = _success;
  [_condition unlock];
  return value;
}

- (NSString*)finalMessage {
  [_condition lock];
  NSString* value = [_finalMessage copy];
  [_condition unlock];
  return value;
}

- (NSArray<NSString*>*)logs {
  [_condition lock];
  NSArray<NSString*>* value = [_mutableLogs copy];
  [_condition unlock];
  return value;
}

- (void)startReader {
  __weak DOLHelperSession* weakSelf = self;
  dispatch_async(_readerQueue, ^{
    DOLHelperSession* strongSelf = weakSelf;
    if (strongSelf == nil) return;

    struct pollfd descriptor = {strongSelf->_listener, POLLIN, 0};
    int pollResult = poll(&descriptor, 1, (int)(kHelperLaunchTimeout * 1000.0));
    if (pollResult <= 0) {
      [strongSelf markFinished:NO message:@"The Dolphin JIT helper did not connect to RewindBox."];
      return;
    }

    strongSelf->_client = accept(strongSelf->_listener, NULL, NULL);
    if (strongSelf->_client < 0) {
      [strongSelf markFinished:NO message:@"The Dolphin JIT helper socket could not be accepted."];
      return;
    }

    FILE* stream = fdopen(strongSelf->_client, "r");
    if (stream == NULL) {
      [strongSelf markFinished:NO message:@"The Dolphin JIT helper stream could not be opened."];
      return;
    }
    strongSelf->_client = -1;  // fd is now owned by FILE.

    char buffer[65536];
    while (fgets(buffer, sizeof(buffer), stream) != NULL) {
      @autoreleasepool {
        NSString* line = [[NSString alloc] initWithUTF8String:buffer];
        line = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (line.length == 0) continue;
        NSData* data = [line dataUsingEncoding:NSUTF8StringEncoding];
        NSDictionary* payload = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![payload isKindOfClass:NSDictionary.class] ||
            ![payload[@"token"] isEqualToString:strongSelf->_token]) {
          continue;
        }
        NSString* event = [payload[@"event"] isKindOfClass:NSString.class] ? payload[@"event"] : @"unknown";
        NSString* message = [payload[@"message"] isKindOfClass:NSString.class]
                                ? payload[@"message"]
                                : @"";
        DOLAppendJSONLog(strongSelf->_logPath,
                         [@"helper." stringByAppendingString:event ?: @"unknown"],
                         message,
                         nil);

        [strongSelf->_condition lock];
        if ([event isEqualToString:@"helper_connected"]) {
          strongSelf->_connected = YES;
        } else if ([event isEqualToString:@"pid_attached"] && strongSelf->_connected && !strongSelf->_finished) {
          // The helper emits this only after this request's legacy.js vAttach
          // stop reply. CS_DEBUGGED alone survives an earlier detach and can
          // otherwise release BRK #0x69 before the next debugger is attached.
          NSNumber* targetPID = [payload[@"targetPID"] isKindOfClass:NSNumber.class]
              ? payload[@"targetPID"] : nil;
          if ([targetPID isEqualToNumber:@(getpid())]) {
            strongSelf->_attached = YES;
          }
        } else if ([event isEqualToString:@"log"]) {
          if (message.length > 0) [strongSelf->_mutableLogs addObject:message];
        } else if ([event isEqualToString:@"complete"]) {
          strongSelf->_finished = YES;
          strongSelf->_success = [payload[@"success"] boolValue];
          strongSelf->_finalMessage = message ?: @"";
        }
        [strongSelf->_condition broadcast];
        [strongSelf->_condition unlock];
      }
      if (strongSelf.finished) break;
    }
    fclose(stream);
    if (!strongSelf.finished) {
      [strongSelf markFinished:NO message:@"The Dolphin JIT helper disconnected before completing the legacy handshake."];
    }
  });
}

- (void)markFinished:(BOOL)success message:(NSString*)message {
  [_condition lock];
  _finished = YES;
  _success = success;
  _finalMessage = message ?: @"";
  [_condition broadcast];
  [_condition unlock];
  DOLAppendJSONLog(_logPath, @"helper.finished", _finalMessage,
                   @{ @"success" : @(success) });
}

- (BOOL)waitForPredicate:(BOOL (^)(void))predicate timeout:(NSTimeInterval)timeout {
  NSDate* deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
  [_condition lock];
  while (!predicate()) {
    if (![_condition waitUntilDate:deadline]) break;
  }
  BOOL value = predicate();
  [_condition unlock];
  return value;
}

- (BOOL)waitUntilConnected:(NSTimeInterval)timeout {
  return [self waitForPredicate:^BOOL { return self->_connected || self->_finished; }
                         timeout:timeout] && self.connected;
}

- (BOOL)waitUntilFinished:(NSTimeInterval)timeout {
  return [self waitForPredicate:^BOOL { return self->_finished; }
                         timeout:timeout];
}

- (BOOL)waitUntilAttached:(NSTimeInterval)timeout {
  [self waitForPredicate:^BOOL { return self->_attached || self->_finished; }
                  timeout:timeout];
  [_condition lock];
  BOOL ready = _attached && !_finished;
  [_condition unlock];
  return ready;
}

- (void)close {
  if (_listener >= 0) {
    shutdown(_listener, SHUT_RDWR);
    close(_listener);
    _listener = -1;
  }
  if (_client >= 0) {
    shutdown(_client, SHUT_RDWR);
    close(_client);
    _client = -1;
  }
}

- (void)dealloc {
  [self close];
}

@end

static BOOL DOLWaitForFreshDebuggerAttach(DOLHelperSession* helper, NSTimeInterval timeout) {
  // Fresh authenticated helper evidence is required on every launch; the
  // persistent code-signing flag is only an additional kernel check.
  return [helper waitUntilAttached:timeout] && DOLHostIsDebugged();
}

static NSString* _Nullable DOLFindHelperBundleIdentifier(void) {
  NSURL* plugins = NSBundle.mainBundle.builtInPlugInsURL;
  if (plugins == nil) return nil;
  NSArray<NSURL*>* entries = [NSFileManager.defaultManager
      contentsOfDirectoryAtURL:plugins
    includingPropertiesForKeys:nil
                       options:0
                         error:nil];
  for (NSURL* entry in entries) {
    if (![entry.pathExtension.lowercaseString isEqualToString:@"appex"]) continue;
    NSBundle* bundle = [NSBundle bundleWithURL:entry];
    NSDictionary* extension = [bundle objectForInfoDictionaryKey:@"NSExtension"];
    NSString* point = [extension isKindOfClass:NSDictionary.class]
                          ? extension[@"NSExtensionPointIdentifier"]
                          : nil;
    NSString* marker = [bundle objectForInfoDictionaryKey:@"NeoStationDolphinJITHelper"];
    if ([point isEqualToString:@"com.apple.share-services"] &&
        [marker isEqualToString:@"1"] && bundle.bundleIdentifier.length > 0) {
      return bundle.bundleIdentifier;
    }
  }
  return nil;
}

static BOOL DOLLaunchHelper(DOLHelperSession* session,
                            NSData* pairingData,
                            NSString* logPath,
                            NSError** error) {
  NSString* helperIdentifier = DOLFindHelperBundleIdentifier();
  if (helperIdentifier.length == 0) {
    if (error != NULL) {
      *error = [NSError errorWithDomain:@"NeoStationDolphin"
                                   code:1101
                               userInfo:@{NSLocalizedDescriptionKey : @"The embedded Dolphin JIT helper extension is missing."}];
    }
    return NO;
  }

  NSDictionary* request = @{
    @"protocolVersion" : @1,
    @"targetPID" : @(getpid()),
    @"port" : @(session.port),
    @"token" : session.token,
    @"pairingData" : [pairingData base64EncodedStringWithOptions:0],
  };
  NSData* requestData = [NSJSONSerialization dataWithJSONObject:request options:0 error:error];
  if (requestData == nil) return NO;

  NSItemProvider* provider = [[NSItemProvider alloc] initWithItem:requestData
                                                   typeIdentifier:kDolphinRequestType];
  NSExtensionItem* item = [[NSExtensionItem alloc] init];
  item.attachments = @[ provider ];

  Class extensionClass = NSClassFromString(@"NSExtension");
  SEL createSelector = NSSelectorFromString(@"extensionWithIdentifier:error:");
  SEL beginSelector = NSSelectorFromString(@"beginExtensionRequestWithInputItems:completion:");
  if (extensionClass == Nil || ![extensionClass respondsToSelector:createSelector]) {
    if (error != NULL) {
      *error = [NSError errorWithDomain:@"NeoStationDolphin"
                                   code:1102
                               userInfo:@{NSLocalizedDescriptionKey : @"This iOS build cannot start the embedded Dolphin JIT helper."}];
    }
    return NO;
  }

  id (*createMessage)(id, SEL, NSString*, NSError**) =
      reinterpret_cast<id (*)(id, SEL, NSString*, NSError**)>(objc_msgSend);
  id extensionObject = createMessage(extensionClass, createSelector, helperIdentifier, error);
  if (extensionObject == nil || ![extensionObject respondsToSelector:beginSelector]) return NO;
  session.extensionObject = extensionObject;

  __weak DOLHelperSession* weakSession = session;
  void (^completion)(id) = ^(id requestIdentifier) {
    DOLHelperSession* strongSession = weakSession;
    strongSession.requestIdentifier = requestIdentifier;
    DOLAppendJSONLog(logPath, @"helper.request_started",
                     @"Embedded Dolphin JIT helper request started.",
                     @{ @"helperBundle" : helperIdentifier });
  };
  void (*beginMessage)(id, SEL, NSArray*, id) =
      reinterpret_cast<void (*)(id, SEL, NSArray*, id)>(objc_msgSend);
  beginMessage(extensionObject, beginSelector, @[ item ], completion);
  return YES;
}

@interface DolphinInternalBridgePlugin ()
@property(nonatomic, strong) FlutterMethodChannel* channel;
@property(atomic, assign) uint64_t achievementPresentationSession;
@property(atomic, copy, nullable) NSDictionary* achievementConfiguration;
@property(nonatomic, copy, nullable) NSDictionary* lastAchievementState;
// Consecutive runtime polls with a recognized game but nothing to process.
@property(nonatomic, assign) NSUInteger achievementIdlePolls;
@property(atomic, strong, nullable) DOLDolphinViewController* dolphinController;
@property(nonatomic, strong, nullable) DOLHelperSession* helperSession;
@property(nonatomic, strong, nullable) dispatch_source_t runningTimer;
// Build 442: 10 Hz frame-time sub-sampler on the runtime queue (trace only).
@property(atomic, strong, nullable) dispatch_source_t frameSampler;
@property(nonatomic, copy, nullable) NSString* activeLogPath;
@property(atomic, assign) BOOL launchInProgress;
@property(atomic, assign) BOOL stopInProgress;
@property(nonatomic, assign) BOOL monitorPollInProgress;
@property(nonatomic, strong, nullable) UINavigationController* sessionMenu;
@property(nonatomic, assign) BOOL menuOpening;
@property(nonatomic, assign) BOOL wiiSession;
@property(atomic, assign) BOOL wiimmfiSession;
@property(atomic, assign) BOOL wiimmfiInterrupted;
@property(atomic, assign) BOOL wiimmfiImportActive;
@property(nonatomic, copy) NSDictionary<NSString*, id>* wiimmfiLastGame;
@property(nonatomic, assign) BOOL wiimmfiLastCoreConfigured;
@property(nonatomic, strong) nw_path_monitor_t wiimmfiNetworkMonitor;
@property(nonatomic, strong) UILabel* wiimmfiSpeedLabel;
// An offline Wii session says why the Wii network is refused, instead of a
// bare game error (Mario Kart Wii: 50130): at once for an undeclared copy of
// a declared game, otherwise when the game first asks for the network.
@property(atomic, assign) BOOL wiimmfiOfflineNotice;
@property(nonatomic, assign) int32_t wiimmfiOfflineRefusals;
@property(nonatomic, assign) CFTimeInterval wiimmfiOfflineShownAt;
@property(nonatomic, assign) BOOL systemMenuSession;
@property(nonatomic, copy, nullable) NSString* saveSessionToken;
@property(nonatomic, copy) NSDictionary<NSString*, NSString*>* menuLabels;
@property(nonatomic, copy) NSString* activeGameTitle;
@property(nonatomic, copy) NSString* activeUserDirectory;
/// Build 450: the Sys folder of the session (official post-processing shaders).
@property(nonatomic, copy) NSString* activeSystemDirectory;
@property(nonatomic, copy) NSString* activeDisplayGameId;
@property(nonatomic, assign) NSInteger activeDisplayProfile;
@property(nonatomic, assign) NSUInteger lastControllerGeneration;
// These values belong to the Dolphin session, not to the global audio policy.
@property(nonatomic, copy, nullable) NSString* previousAudioCategory;
@property(nonatomic, copy, nullable) NSString* previousAudioMode;
@property(nonatomic, assign) AVAudioSessionCategoryOptions previousAudioOptions;
@property(nonatomic, assign) BOOL audioPolicyCaptured;
@property(nonatomic, strong) DolphinRecordingController* recorder;
@property(nonatomic, strong, nullable) NSURL* lastRecordingURL;
@property(nonatomic, assign) BOOL recordingOperation;
@property(nonatomic, weak, nullable) DOLDolphinViewController* recordingOwner;
@property(nonatomic, assign) BOOL recordingFailed;
@end

@implementation DolphinInternalBridgePlugin {
  dispatch_queue_t _runtimeQueue;
}

// Invoked only from the serial runtime queue. The central publisher filters
// stale generations and dispatches Flutter events without exposing credentials.
- (void)publishAchievementState {
  NSDictionary* configuration = self.achievementConfiguration;
  if (!configuration) return;
  NSDictionary* native = DOLReadAchievementState();
  const BOOL gameLoaded = [native[@"gameLoaded"] boolValue];
  const BOOL active = [native[@"active"] boolValue];
  NSString* code = native ? ([native[@"errorCode"] isKindOfClass:NSString.class] ? native[@"errorCode"] : @"")
                          : @"state_unavailable";
  // The pinned core reports a recognized game (gameLoaded) whose rc_client has
  // nothing to process (no achievement left, no leaderboard or rich presence)
  // as loaded but inactive. After two consecutive polls this is the launch's
  // final status, not an initialization still in progress.
  self.achievementIdlePolls = (code.length == 0 && gameLoaded && !active) ? self.achievementIdlePolls + 1 : 0;
  if (self.achievementIdlePolls >= 2 && [configuration[@"enabled"] boolValue]) code = @"RA_NO_ACHIEVEMENTS";
  NSDictionary* state = @{@"active": @(active),
      @"gameLoaded": @(gameLoaded),
      @"hardcoreActive": @([native[@"hardcoreActive"] boolValue]),
      @"errorCode": code};
  if ([self.lastAchievementState isEqual:state]) return;
  self.lastAchievementState = state;
  RBRAPublishSessionState(configuration, state);
}

- (void)endAchievementSession {
  NSDictionary* configuration = self.achievementConfiguration;
  self.achievementConfiguration = nil;
  self.lastAchievementState = nil;
  self.achievementIdlePolls = 0;
  if (configuration) RBRAEndSession(configuration);
}

// Display-only launch status (account, game recognition, tracking, observed
// Hardcore) decided by the central hub from the states published above. The
// toast belongs to this controller and launch; the JSON journal records only
// the status key.
- (void)registerAchievementStatusPresenterForController:(DOLDolphinViewController*)controller
                                                logPath:(NSString*)logPath {
  NSDictionary* configuration = self.achievementConfiguration;
  if (!configuration || self.systemMenuSession) return;
  __weak DolphinInternalBridgePlugin* weakSelf = self;
  __weak DOLDolphinViewController* weakOwner = controller;
  NSString* journal = [logPath copy] ?: @"";
  RBRASetStatusPresenter(configuration, ^(NSString* key, NSString* title, NSString* message,
                                          NSTimeInterval duration) {
    DolphinInternalBridgePlugin* bridge = weakSelf;
    DOLDolphinViewController* owner = weakOwner;
    if (!bridge || !owner || bridge.dolphinController != owner || bridge.stopInProgress ||
        bridge.achievementConfiguration != configuration) return;
    DOLAppendJSONLog(journal, @"achievements.status", key, nil);
    RBAchievementPresent(owner, 0, title, message, @"", duration, 3, ^UIView* {
        UIViewController* surfaceOwner = weakOwner;
        NeoExternalDisplayCoordinator* display = NeoExternalDisplayCoordinator.shared;
        if (surfaceOwner && display.renderHost.placeholderView == surfaceOwner.view && !display.window.hidden &&
            display.renderHost.renderView.window == display.window && display.window != nil)
          return display.window.rootViewController.view;
        return surfaceOwner.view;
      }, ^BOOL {
        DolphinInternalBridgePlugin* activeBridge = weakSelf;
        return activeBridge && weakOwner && activeBridge.dolphinController == weakOwner &&
            !activeBridge.stopInProgress && activeBridge.achievementConfiguration == configuration;
      });
  });
}

- (void)presentAchievement:(NSNotification*)notification {
  NSDictionary* event = notification.userInfo;
  uint64_t session = [event[@"session"] unsignedLongLongValue];
  DOLDolphinViewController* owner = self.dolphinController;
  if (!session || self.achievementPresentationSession != session || !owner || self.stopInProgress) return;
  NSDictionary* configuration = self.achievementConfiguration;
  if (![configuration[@"enabled"] boolValue] || ![configuration[@"supported"] boolValue] ||
      self.systemMenuSession) return;
  if ([event[@"kind"] intValue] == 0) { RBAchievementPrefetch(@[event]); return; }
  if (![configuration[@"notifications"] boolValue]) return;
  // Unlocks show their points in the app language; progress keeps the core's
  // measured "x/y" text verbatim.
  NSString* suffix = [event[@"kind"] intValue] == 1
      ? RBRAPointsText(configuration, [event[@"points"] unsignedIntegerValue]) : event[@"progress"];
  __weak DolphinInternalBridgePlugin* weakSelf = self;
  __weak DOLDolphinViewController* weakOwner = owner;
  RBAchievementPresent(owner, [event[@"id"] integerValue], event[@"title"], event[@"description"], suffix ?: @"",
      [event[@"kind"] intValue] == 1 ? 5.0 : 2.0, [event[@"kind"] integerValue], ^UIView* {
        UIViewController* controller = weakOwner;
        NeoExternalDisplayCoordinator* display = NeoExternalDisplayCoordinator.shared;
        if (controller && display.renderHost.placeholderView == controller.view && !display.window.hidden &&
            display.renderHost.renderView.window == display.window && display.window != nil)
          return display.window.rootViewController.view;
        return controller.view;
      }, ^BOOL {
        DolphinInternalBridgePlugin* active = weakSelf;
        return active && weakOwner && active.dolphinController == weakOwner && !active.stopInProgress &&
            active.achievementPresentationSession == session &&
            active.achievementConfiguration == configuration && [configuration[@"notifications"] boolValue];
      });
}

+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar>*)registrar {
  // Build 484: Dolphin's controls for the editor opened from the settings.
  DOLTouchLayoutRegisterPreviews();
  DOLOrientationInstall();
  FlutterMethodChannel* channel = [FlutterMethodChannel methodChannelWithName:kDolphinChannel
                                                              binaryMessenger:registrar.messenger];
  DolphinInternalBridgePlugin* instance = [[DolphinInternalBridgePlugin alloc] init];
  instance.channel = channel;
  [registrar addMethodCallDelegate:instance channel:channel];
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _runtimeQueue = dispatch_queue_create("com.neogamelab.neostation.dolphin.runtime", DISPATCH_QUEUE_SERIAL);
    DOLPhoneShakeSetRuntimeQueue(_runtimeQueue);
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(presentAchievement:)
        name:DOLAchievementNotification object:nil];
    self.recorder = [DolphinRecordingController new];
    __weak DolphinInternalBridgePlugin* weakSelf = self;
    self.recorder.statusHandler = ^(DolphinRecordingState state, NSError* error) {
      DolphinInternalBridgePlugin* bridge = weakSelf;
      if (!bridge) return;
      bridge.recordingOwner.recordingIndicator.hidden = state != DolphinRecordingStateRecording;
      if (state != DolphinRecordingStateIdle) return;
      if (bridge.recorder.lastRecordingURL) bridge.lastRecordingURL = bridge.recorder.lastRecordingURL;
      bridge.recordingFailed = error != nil;
      [bridge restoreRecordingBudgetForOwner:bridge.recordingOwner completion:nil];
      UIViewController* page = bridge.sessionMenu.topViewController;
      if ([page isKindOfClass:DolphinSessionMenu.class]) [(DolphinSessionMenu*)page refreshRecordingStatus];
      DOLAppendJSONLog(bridge.activeLogPath ?: @"", @"recording.finished", @"Recording finalized.", bridge.recorder.statistics);
      if (error) DOLAppendJSONLog(bridge.activeLogPath ?: @"", @"recording.failed", error.localizedDescription, nil);
    };
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(recordingDidEnterBackground)
        name:UIApplicationDidEnterBackgroundNotification object:nil];
  }
  return self;
}

- (void)dealloc { [NSNotificationCenter.defaultCenter removeObserver:self]; }

- (void)restoreRecordingBudgetForOwner:(DOLDolphinViewController*)owner completion:(dispatch_block_t)completion {
  dispatch_async(_runtimeQueue, ^{
    if (owner && self.dolphinController == owner && !self.stopInProgress)
      neostation_dolphin_menu_apply("{\"kind\":\"capture\",\"enabled\":false}");
    if (completion) dispatch_async(dispatch_get_main_queue(), completion);
  });
}

- (void)finishRecordingForOwner:(DOLDolphinViewController*)owner completion:(void (^)(BOOL))completion {
  self.recordingOperation = YES;
  [self.recorder stopWithCompletion:^(NSURL* url, NSError* error) {
    if (url) self.lastRecordingURL = url;
    [self restoreRecordingBudgetForOwner:owner completion:^{
      self.recordingOperation = NO;
      UIViewController* page = self.sessionMenu.topViewController;
      if ([page isKindOfClass:DolphinSessionMenu.class]) [(DolphinSessionMenu*)page refreshRecordingStatus];
      if (completion) completion(url != nil && error == nil);
    }];
  }];
}

- (void)recordingDidEnterBackground {
  DOLDolphinViewController* owner = self.dolphinController;
  if (self.wiimmfiSession && (self.launchInProgress || owner)) {
    // The runtime queue can be blocked in boot/shader preparation. Publish the
    // interruption now so that it cannot release the paused online guest later.
    self.wiimmfiInterrupted = YES;
    DOLWiimmfiInterruptBoot();
    if (owner) dispatch_async(_runtimeQueue, ^{
      if (self.wiimmfiSession && self.dolphinController == owner && !self.stopInProgress)
        [self stopRuntimeWithReason:@"wiimmfi_background"];
    });
  }
  // The permission sheet resigns active too; only a real background transition
  // ends capture. Finalization stays asynchronous and never waits on the core.
  if (self.recorder.active && !self.recordingOperation)
    [self finishRecordingForOwner:self.dolphinController completion:nil];
}

- (void)handleMethodCall:(FlutterMethodCall*)call result:(FlutterResult)result {
  if ([call.method isEqualToString:@"wiimmfiCancelImport"]) {
    auto cancel = reinterpret_cast<void (*)()>(dlsym(RTLD_DEFAULT, "neostation_dolphin_wiimmfi_cancel_import"));
    if (self.wiimmfiImportActive && cancel) cancel();
    result(nil); return;
  }
  if ([call.method isEqualToString:@"wiimmfiImportProgress"]) {
    auto progress = reinterpret_cast<int32_t (*)()>(dlsym(RTLD_DEFAULT, "neostation_dolphin_wiimmfi_import_progress"));
    const int32_t raw = progress ? progress() : 0;
    result(@{@"phase": raw >= 1000 ? @"extracting" : @"reading", @"percent": @(raw >= 1000 ? raw - 1000 : raw)});
    return;
  }
  if ([call.method isEqualToString:@"wiimmfiStatus"] ||
      [call.method isEqualToString:@"wiimmfiImport"] ||
      [call.method isEqualToString:@"wiimmfiProtectNand"]) {
    NSDictionary* args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
    dispatch_async(_runtimeQueue, ^{
      const BOOL supported = DOLWiimmfiSupported();
      if ([call.method isEqualToString:@"wiimmfiStatus"]) {
        NSString* nand = [args[@"nandDirectory"] isKindOfClass:NSString.class] ? args[@"nandDirectory"] : @"";
        auto ready = reinterpret_cast<int32_t (*)(const char*)>(dlsym(RTLD_DEFAULT, "neostation_dolphin_wiimmfi_nand_ready"));
        auto tls = reinterpret_cast<int32_t (*)(const char*)>(dlsym(RTLD_DEFAULT, "neostation_dolphin_wiimmfi_tls_ready"));
        const BOOL recognized = ready && DOLWiimmfiPrivateDirectory(nand, false) && ready(nand.fileSystemRepresentation) == 1;
        NSMutableDictionary* status = [@{@"supported": @(supported), @"abi": @(DOLWiimmfiABI()),
          @"nandRecognized": @(recognized), @"bootNand": @(self.wiimmfiLastCoreConfigured ? DOLWiimmfiDiagnostic(-1) : 0)} mutableCopy];
        if (tls && recognized) status[@"tlsFilesValid"] = @(tls(nand.fileSystemRepresentation) == 1);
        auto revision = reinterpret_cast<const char* (*)()>(dlsym(RTLD_DEFAULT, "neostation_dolphin_wiimmfi_core_revision"));
        if (revision && revision()) status[@"coreRevision"] = [NSString stringWithUTF8String:revision()];
        if (self.wiimmfiLastGame) status[@"lastGame"] = self.wiimmfiLastGame;
        if (supported && self.wiimmfiLastCoreConfigured) {
          NSArray<NSString*>* fields = @[@"dnsResolved", @"dnsFailed", @"socketsOpened", @"socketErrors",
            @"tlsHandshakes", @"tlsCertificateErrors", @"tlsOtherErrors", @"timeouts", @"networkProfiles"];
          NSMutableDictionary* events = [NSMutableDictionary dictionaryWithCapacity:fields.count + 4];
          for (NSUInteger index = 0; index < fields.count; index++)
            events[fields[index]] = @(DOLWiimmfiDiagnostic(static_cast<int32_t>(index)));
          // Steps and coarse counters only: never names, addresses or payloads.
          events[@"steps"] = DOLWiimmfiSteps();
          events[@"wiimmfiLookups"] = @(DOLWiimmfiDiagnostic(24));
          events[@"wiimmfiLookupFailures"] = @(DOLWiimmfiDiagnostic(25));
          events[@"originalDomainLookups"] = @(DOLWiimmfiOriginalDomainLookups());
          status[@"gameNetwork"] = events;
        }
        // Wii network requests the Core refused because the last launch was
        // offline: the usual meaning of the game's error 50130. A count only.
        if (supported) status[@"offlineNetworkRefusals"] = @(DOLWiimmfiDiagnostic(12));
        // RewindBox's patch at the last online launch: 3 applied, negative refused.
        if (supported && self.wiimmfiLastCoreConfigured) status[@"patchState"] = @(DOLWiimmfiDiagnostic(13));
        // The iPhone's own Internet path, distinct from the service and the
        // game: the Wii stack needs IPv4. Coarse booleans only, on request.
        if ([args[@"includeNetworkPath"] boolValue]) status[@"networkPath"] = DOLWiimmfiNetworkPath();
        dispatch_async(dispatch_get_main_queue(), ^{ result(status); });
        return;
      }
      if (self.launchInProgress || self.stopInProgress || self.dolphinController || !supported) {
        dispatch_async(dispatch_get_main_queue(), ^{ result([FlutterError errorWithCode:@"wiimmfi_busy_or_unsupported" message:nil details:nil]); });
        return;
      }
      if ([call.method isEqualToString:@"wiimmfiProtectNand"]) {
        NSString* directory = [args[@"directory"] isKindOfClass:NSString.class] ? args[@"directory"] : @"";
        const BOOL success = DOLWiimmfiProtectDirectory(directory);
        dispatch_async(dispatch_get_main_queue(), ^{ result(success ? nil : [FlutterError errorWithCode:@"wiimmfi_protection_failed" message:nil details:nil]); });
        return;
      }
      NSString* stage = [args[@"stageDirectory"] isKindOfClass:NSString.class] ? args[@"stageDirectory"] : @"";
      NSString* image = [args[@"imagePath"] isKindOfClass:NSString.class] ? args[@"imagePath"] : @"";
      NSString* keys = [args[@"keysPath"] isKindOfClass:NSString.class] ? args[@"keysPath"] : @"";
      int32_t outcome = 3;
      if ([stage.lastPathComponent isEqual:@"Wii.incoming"] && DOLWiimmfiPrivateDirectory(stage, true) &&
          DOLWiimmfiProtectDirectory(stage)) {
        self.wiimmfiImportActive = YES;
        auto importNand = reinterpret_cast<int32_t (*)(const char*, const char*, const char*)>(dlsym(RTLD_DEFAULT, "neostation_dolphin_wiimmfi_import"));
        outcome = importNand(image.fileSystemRepresentation, keys.fileSystemRepresentation, stage.fileSystemRepresentation);
        self.wiimmfiImportActive = NO;
        if (outcome == 0) {
          // A new console import must not inherit the former console's boot proof.
          self.wiimmfiLastGame = nil;
          self.wiimmfiLastCoreConfigured = NO;
        }
      }
      dispatch_async(dispatch_get_main_queue(), ^{ result(@(outcome)); });
    });
    return;
  }
  if ([call.method isEqualToString:@"wiimmfiPatchProbe"]) {
    NSDictionary* args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
    NSString* gamePath = [args[@"gamePath"] isKindOfClass:NSString.class] ? args[@"gamePath"] : @"";
    // Serial with launches: the image is read while no game owns the Core.
    dispatch_async(_runtimeQueue, ^{
      NSNumber* outcome = DOLWiimmfiSupported() && !self.dolphinController ? @(DOLWiimmfiPatchProbe(gamePath)) : nil;
      dispatch_async(dispatch_get_main_queue(), ^{ result(outcome); });
    });
    return;
  }
  if ([call.method isEqualToString:@"saveIdentity"]) {
    NSDictionary* args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
    NSString* gamePath = [args[@"gamePath"] isKindOfClass:NSString.class] ? args[@"gamePath"] : @"";
    NSString* system = [args[@"system"] isKindOfClass:NSString.class] ? args[@"system"] : @"";
    dispatch_async(_runtimeQueue, ^{
      char* json = neostation_dolphin_save_identity(gamePath.fileSystemRepresentation, system.UTF8String);
      NSDictionary* identity = nil;
      if (json) {
        NSData* data = [[NSString stringWithUTF8String:json] dataUsingEncoding:NSUTF8StringEncoding];
        free(json);
        id decoded = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if ([decoded isKindOfClass:NSDictionary.class]) identity = decoded;
      }
      dispatch_async(dispatch_get_main_queue(), ^{ result(identity); });
    });
    return;
  }
  if ([call.method isEqualToString:@"launchGame"]) {
    NSDictionary* arguments = [call.arguments isKindOfClass:NSDictionary.class]
                                  ? call.arguments
                                  : @{};
    dispatch_async(_runtimeQueue, ^{
      NSDictionary* response = [self launchWithArguments:arguments];
      dispatch_async(dispatch_get_main_queue(), ^{ result(response); });
    });
    return;
  }
  if ([call.method isEqualToString:@"stop"]) {
    dispatch_async(_runtimeQueue, ^{
      [self stopRuntimeWithReason:@"user_request"];
      dispatch_async(dispatch_get_main_queue(), ^{ result(@YES); });
    });
    return;
  }
  if ([call.method isEqualToString:@"isSessionActive"]) {
    result(@(self.dolphinController != nil || self.launchInProgress || self.stopInProgress));
    return;
  }
  if ([call.method isEqualToString:@"isRunning"]) {
    result(@(self.launchInProgress || self.stopInProgress || neostation_dolphin_is_running() != 0));
    return;
  }
  // Build 442: the Wii settings panel reads and writes the phone-shake
  // preferences (NSUserDefaults only; a live overlay re-reads them on the
  // shared notification). Never a core setting, never a launch gate.
  if ([call.method isEqualToString:@"phoneShakeSettings"]) {
    result(DOLPhoneShakeSettingsSnapshot());
    return;
  }
  if ([call.method isEqualToString:@"setPhoneShakeSettings"]) {
    NSDictionary* args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
    if (!DOLPhoneShakeApplySettings(args[@"enabled"], args[@"sensitivity"])) {
      result([FlutterError errorWithCode:@"invalid_phone_shake_settings"
                                 message:@"Phone shake settings were rejected." details:nil]);
      return;
    }
    result(DOLPhoneShakeSettingsSnapshot());
    return;
  }
  result(FlutterMethodNotImplemented);
}

- (NSDictionary*)launchWithArguments:(NSDictionary*)arguments {
  NSMutableDictionary* state = [@{
    @"success" : @NO,
    @"stikjitConnected" : @NO,
    @"pidAttached" : @NO,
    @"legacyHandshakeValidated" : @NO,
    @"executableMemoryValidated" : @NO,
    @"jitArm64Initialized" : @NO,
    @"metalInitialized" : @NO,
    @"imageAccepted" : @NO,
    @"gameSubmitted" : @NO,
    @"logs" : @[],
  } mutableCopy];

  @synchronized(self) {
    if (self.launchInProgress || self.stopInProgress || neostation_dolphin_is_running() != 0) {
      state[@"message"] = @"A Dolphin session is already active.";
      return state;
    }
    self.launchInProgress = YES;
  }

  self.saveSessionToken = [arguments[@"saveSessionToken"] isKindOfClass:NSString.class]
      ? arguments[@"saveSessionToken"] : nil;
  NSString* gamePath = [arguments[@"gamePath"] isKindOfClass:NSString.class]
                           ? arguments[@"gamePath"] : @"";
  NSString* system = [[arguments[@"system"] isKindOfClass:NSString.class]
                          ? arguments[@"system"] : @"" lowercaseString];
  NSString* bootKind = [arguments[@"bootKind"] isKindOfClass:NSString.class] ? arguments[@"bootKind"] : @"game";
  const BOOL wiiMenu = [bootKind isEqualToString:@"wiiSystemMenu"];
  self.systemMenuSession = wiiMenu;
  self.wiimmfiInterrupted = NO;
  self.wiimmfiSession = [arguments[@"wiimmfi"] boolValue] && [system isEqual:@"wii"] && !wiiMenu;
  self.wiimmfiOfflineNotice = !self.wiimmfiSession && [system isEqual:@"wii"] && !wiiMenu &&
      [arguments[@"wiimmfiNotice"] isEqual:@"undeclaredCopy"];
  if (self.wiimmfiSession) {
    self.wiimmfiLastGame = nil;
    self.wiimmfiLastCoreConfigured = NO;
  }
  self.activeGameTitle = [arguments[@"gameTitle"] isKindOfClass:NSString.class] ? arguments[@"gameTitle"] : @"";
  self.activeGameTitle = [self.activeGameTitle stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  if (!self.activeGameTitle.length) self.activeGameTitle = gamePath.lastPathComponent.stringByDeletingPathExtension;
  NSString* userDirectory = [arguments[@"userDirectory"] isKindOfClass:NSString.class]
                                ? arguments[@"userDirectory"] : @"";
  NSString* systemDirectory = [arguments[@"systemDirectory"] isKindOfClass:NSString.class]
                                  ? arguments[@"systemDirectory"] : @"";
  NSString* logPath = [arguments[@"logPath"] isKindOfClass:NSString.class]
                          ? arguments[@"logPath"] : @"";
  NSString* pairingPath = [arguments[@"pairingFilePath"] isKindOfClass:NSString.class]
                              ? arguments[@"pairingFilePath"] : @"";
  // Consume the central one-shot launch ticket once, after owning the launch.
  // Missing/invalid tickets return a disabled snapshot; never read a local account.
  NSDictionary* raConfiguration = [RBRATakeLaunchConfiguration(arguments, @"dolphin") copy];
  self.achievementConfiguration = raConfiguration;
  self.lastAchievementState = nil;
  self.achievementIdlePolls = 0;
  const BOOL raEnabled = [raConfiguration[@"enabled"] boolValue] &&
      [raConfiguration[@"supported"] boolValue] && !wiiMenu && !self.wiimmfiSession;
  NSString* raUsername = raEnabled && [raConfiguration[@"username"] isKindOfClass:NSString.class]
      ? raConfiguration[@"username"] : @"";
  NSString* raApiToken = raEnabled && [raConfiguration[@"token"] isKindOfClass:NSString.class]
      ? raConfiguration[@"token"] : @"";
  self.activeLogPath = logPath;
  self.activeUserDirectory = userDirectory;
  self.activeSystemDirectory = systemDirectory;

  void (^fail)(NSString*, NSString*) = ^(NSString* stage, NSString* message) {
    state[@"message"] = message;
    state[@"failedStage"] = stage;
    DOLAppendJSONLog(logPath, stage, message, @{ @"authorized" : @NO });
  };

  @try {
    if (self.wiimmfiSession && !DOLWiimmfiSupported()) {
      fail(@"wiimmfi.engine_unsupported", @"The retained Dolphin Core does not expose Wiimmfi session protection.");
      return [self finishFailedLaunch:state];
    }
    if (![system isEqualToString:@"gc"] && ![system isEqualToString:@"wii"]) {
      fail(@"route.rejected", @"The internal Dolphin engine is restricted to GameCube and Wii.");
      return [self finishFailedLaunch:state];
    }
    if ((!wiiMenu && ![bootKind isEqualToString:@"game"]) || (wiiMenu && ![system isEqualToString:@"wii"])) {
      fail(@"route.rejected", @"Unknown Dolphin boot mode.");
      return [self finishFailedLaunch:state];
    }
    if (!wiiMenu && (gamePath.length == 0 || ![NSFileManager.defaultManager fileExistsAtPath:gamePath])) {
      fail(@"image.missing", @"The selected GameCube/Wii image is not readable.");
      return [self finishFailedLaunch:state];
    }
    if (@available(iOS 17.4, *)) {
    } else {
      fail(@"stikjit.unsupported_ios", @"Built-in StikJIT requires iOS 17.4 or newer.");
      return [self finishFailedLaunch:state];
    }
    if (!DOLHostHasGetTaskAllow()) {
      fail(@"stikjit.entitlement_missing",
           @"This RewindBox installation does not preserve get-task-allow; Dolphin JIT is blocked.");
      return [self finishFailedLaunch:state];
    }
    NSData* pairingData = [[NSData alloc] initWithContentsOfFile:pairingPath options:NSDataReadingMappedIfSafe error:nil];
    if (pairingData.length == 0) {
      fail(@"stikjit.pairing_missing", @"Import a readable pairing file before launching Dolphin.");
      return [self finishFailedLaunch:state];
    }

    // Resolve identity before startup. Only the rendering keys are temporary;
    // firmware, JIT, resolution, cheats, clocks and per-game compatibility hacks are untouched.
    self.activeDisplayGameId=@"";
    if(!wiiMenu) {
      char* identityJSON=neostation_dolphin_save_identity(gamePath.UTF8String,system.UTF8String);
      if(identityJSON) {
        NSData* bytes=[NSData dataWithBytes:identityJSON length:strlen(identityJSON)];free(identityJSON);
        id identity=[NSJSONSerialization JSONObjectWithData:bytes options:0 error:nil];
        if([identity isKindOfClass:NSDictionary.class] && [identity[@"gameId"] isKindOfClass:NSString.class])
          self.activeDisplayGameId=identity[@"gameId"];
        if (self.wiimmfiSession && [identity isKindOfClass:NSDictionary.class] &&
            [identity[@"gameId"] isKindOfClass:NSString.class] &&
            [identity[@"revision"] isKindOfClass:NSNumber.class] &&
            [identity[@"region"] isKindOfClass:NSString.class])
          self.wiimmfiLastGame = @{@"gameId": identity[@"gameId"], @"revision": identity[@"revision"],
            @"region": identity[@"region"]};
      }
    }
    self.activeDisplayProfile=DOLFrameProfile();
    if(!DOLBeginDisplayTrial(userDirectory,self.activeDisplayGameId,self.activeDisplayProfile)) {
      fail(@"display.trial_config_failed",@"Could not safely stage or restore the reversible Dolphin display trial.");
      return [self finishFailedLaunch:state];
    }
    DOLAppendJSONLog(logPath,@"display.trial_started",@"Reversible Metal presentation/shader trial, no emulation-speed change.",
      @{@"profile":@(self.activeDisplayProfile),@"gameId":self.activeDisplayGameId});
    // Build 450: the post-processing effect chosen in NeoStation for this
    // game, written before the core reads its settings (DOLShaderStore.h).
    // A failure keeps Dolphin's previous effect and is only logged.
    NSString* stagedShader=@"";
    if(DOLApplyShaderSelection(userDirectory,systemDirectory,self.activeDisplayGameId,&stagedShader))
      DOLAppendJSONLog(logPath,@"shader.staged",@"Post-processing effect written for this launch.",@{@"shader":stagedShader});
    else
      DOLAppendJSONLog(logPath,@"shader.stage_failed",@"The post-processing effect could not be written; Dolphin keeps its previous one.",nil);
    DOLAppendJSONLog(logPath, @"core.initialize", @"Initializing the embedded Dolphin core.", nil);
    if (neostation_dolphin_initialize(userDirectory.fileSystemRepresentation,
                                     systemDirectory.fileSystemRepresentation,
                                     logPath.fileSystemRepresentation) != 1) {
      fail(@"core.initialize_failed", @"The embedded Dolphin core could not initialize.");
      return [self finishFailedLaunch:state];
    }
    // The core receives explicit policy before boot. Its native token login,
    if (self.wiimmfiSession) self.wiimmfiLastCoreConfigured = YES;
    if (DOLWiimmfiConfigure(self.wiimmfiSession) != 1) {
      fail(@"wiimmfi.configuration_failed", @"Wiimmfi requires a recognized console NAND and an idle compatible Core.");
      return [self finishFailedLaunch:state];
    }
    // An image registered for RewindBox's patch: the Core patches main.dol and
    // StaticR.rel in a virtual disc, or refuses the online boot.
    if (self.wiimmfiSession && [arguments[@"wiimmfiPatch"] boolValue] && DOLWiimmfiRequestPatch(true) != 1) {
      fail(@"wiimmfi.patch_unavailable", @"The Dolphin Core could not prepare RewindBox's Wiimmfi patch.");
      return [self finishFailedLaunch:state];
    }
    // Wii/GameCube hash selection and award callbacks remain the authority.
    const BOOL raConfigured = neostation_dolphin_configure_achievements_session(
        raEnabled ? 1 : 0, raEnabled && [raConfiguration[@"hardcore"] boolValue] ? 1 : 0,
        raEnabled && [raConfiguration[@"notifications"] boolValue] ? 1 : 0,
        raUsername.UTF8String, raApiToken.UTF8String) != 0;
    if (!raConfigured) {
      RBRAPublishSessionState(raConfiguration, @{@"active": @NO, @"gameLoaded": @NO,
          @"hardcoreActive": @NO, @"errorCode": @"configuration_failed"});
      // The new export fails closed; a missing/disabled RA client never blocks boot.
    } else {
      [self publishAchievementState];
    }

    const BOOL accepted = wiiMenu
        ? neostation_dolphin_validate_wii_menu(logPath.fileSystemRepresentation) == 1
        : neostation_dolphin_validate_image(gamePath.fileSystemRepresentation, system.UTF8String,
                                            logPath.fileSystemRepresentation) == 1;
    if (!accepted) {
      fail(wiiMenu ? @"wii.menu_missing" : @"image.rejected", wiiMenu
          ? @"The imported Wii NAND does not contain a usable System Menu."
          : @"Dolphin rejected the selected image or its platform does not match the playlist.");
      return [self finishFailedLaunch:state];
    }
    state[@"imageAccepted"] = @YES;
    DOLAppendJSONLog(logPath, @"image.accepted", @"Dolphin accepted the image for the requested system.", nil);

    NSError* helperError = nil;
    DOLHelperSession* helper = [[DOLHelperSession alloc] initWithLogPath:logPath error:&helperError];
    if (helper == nil) {
      fail(@"stikjit.helper_socket_failed", helperError.localizedDescription ?: @"Could not prepare the Dolphin JIT helper.");
      return [self finishFailedLaunch:state];
    }
    self.helperSession = helper;
    [helper startReader];
    if (!DOLLaunchHelper(helper, pairingData, logPath, &helperError)) {
      fail(@"stikjit.helper_launch_failed", helperError.localizedDescription ?: @"Could not launch the embedded Dolphin JIT helper.");
      return [self finishFailedLaunch:state];
    }
    if (![helper waitUntilConnected:kHelperLaunchTimeout]) {
      fail(@"stikjit.not_connected", helper.finalMessage.length > 0
                                              ? helper.finalMessage
                                              : @"The embedded StikJIT helper did not connect.");
      return [self finishFailedLaunch:state];
    }
    state[@"stikjitConnected"] = @YES;
    DOLAppendJSONLog(logPath, @"stikjit.connected", @"Embedded StikJIT helper connected.", nil);

    if (!DOLWaitForFreshDebuggerAttach(helper, kDebuggerAttachTimeout)) {
      NSString* reason = helper.finalMessage.length > 0
                             ? helper.finalMessage
                             : @"StikJIT did not confirm a fresh attachment to this RewindBox session before timeout.";
      fail(@"stikjit.pid_attach_failed", reason);
      return [self finishFailedLaunch:state];
    }
    state[@"pidAttached"] = @YES;
    DOLAppendJSONLog(logPath, @"stikjit.pid_attached",
                     @"The Dolphin legacy script is attached to the RewindBox PID.",
                     @{ @"pid" : @(getpid()) });

    int32_t jitFlags = neostation_dolphin_prepare_legacy_jit(logPath.fileSystemRepresentation);
    if ((jitFlags & 0x1) != 0) state[@"legacyHandshakeValidated"] = @YES;
    if ((jitFlags & 0x2) != 0) state[@"executableMemoryValidated"] = @YES;

    if (![helper waitUntilFinished:kLegacyCompletionTimeout] || !helper.success) {
      NSString* reason = helper.finalMessage.length > 0
                             ? helper.finalMessage
                             : @"StikJIT did not complete the legacy breakpoint transaction.";
      fail(@"stikjit.legacy_completion_failed", reason);
      state[@"logs"] = helper.logs;
      return [self finishFailedLaunch:state];
    }
    state[@"logs"] = helper.logs;
    if ((jitFlags & 0x1) == 0) {
      fail(@"stikjit.legacy_handshake_failed", @"The legacy BRK #0x69 handshake did not return successfully.");
      return [self finishFailedLaunch:state];
    }
    if ((jitFlags & 0x2) == 0) {
      fail(@"jit.executable_probe_failed", @"The executable memory probe did not execute the generated ARM64 code.");
      return [self finishFailedLaunch:state];
    }
    DOLAppendJSONLog(logPath, @"jit.executable_probe_passed",
                     @"Executable memory returned the expected ARM64 probe value.", nil);

    __block DOLDolphinViewController* controller = nil;
    __block CAMetalLayer* layer = nil;
    __block BOOL metalReady = NO;
    __block double metalScale = 1.0;
    dispatch_sync(dispatch_get_main_queue(), ^{
      @try {
      UIViewController* root = DOLRootViewController();
      if (root == nil || root.view.window == nil || root.isBeingPresented || root.isBeingDismissed) return;
      controller = [[DOLDolphinViewController alloc] init];
      self.wiiSession = [system isEqual:@"wii"];
      controller.wii = self.wiiSession;
      self.menuLabels = [arguments[@"menuLabels"] isKindOfClass:NSDictionary.class]
          ? arguments[@"menuLabels"] : @{};
      controller.menuLabel = self.menuLabels[@"menu"] ?: @"Dolphin";
      controller.labels = self.menuLabels;
      // Build 484: per-game touch layout key (the disc's game ID, else the
      // file name); the Wii System Menu only has the general layout.
      controller.touchGameKey = wiiMenu ? nil
          : (self.activeDisplayGameId.length ? self.activeDisplayGameId : gamePath.lastPathComponent);
      controller.touchGameTitle = self.activeGameTitle;
      controller.framePacing = [DolphinFramePacing new];
      controller.framePacing.locale = self.menuLabels[@"__locale"] ?: @"en";
      controller.framePacing.activeProfile = self.activeDisplayProfile;
      controller.framePacing.gameId = self.activeDisplayGameId;
      // Build 450: Display › Post-processing effect. The page lives with the
      // shader kit and is created by name, so the launch path links neither.
      NSString* shaderUser = self.activeUserDirectory ?: @"";
      NSString* shaderSystem = self.activeSystemDirectory ?: @"";
      NSString* shaderGame = self.activeDisplayGameId ?: @"";
      NSString* shaderLocale = controller.framePacing.locale;
      if (shaderUser.length > 0 && NSClassFromString(@"DOLShaderSettings") != nil) {
        controller.framePacing.shaderSummary = ^NSString* {
          return DOLShaderEffective(DOLShaderReadSelection(shaderUser), shaderGame);
        };
        controller.framePacing.shaderPage = ^UIViewController* {
          Class page = NSClassFromString(@"DOLShaderSettings");
          if (page == nil || ![page isSubclassOfClass:UITableViewController.class]) return nil;
          UITableViewController* settings = [(UITableViewController*)[page alloc] initWithStyle:UITableViewStyleInsetGrouped];
          [settings setValue:shaderUser forKey:@"userDirectory"];
          [settings setValue:shaderSystem forKey:@"systemDirectory"];
          [settings setValue:shaderGame forKey:@"gameId"];
          [settings setValue:shaderLocale forKey:@"locale"];
          return settings;
        };
      }
      __weak DolphinInternalBridgePlugin* weakSelf = self;
      controller.menuHandler = ^{ [weakSelf presentSessionMenu]; };
      controller.closeHandler = ^{
        DolphinInternalBridgePlugin* strongSelf = weakSelf;
        if (strongSelf == nil) return;
        dispatch_async(strongSelf->_runtimeQueue, ^{
          [strongSelf stopRuntimeWithReason:@"overlay_close"];
        });
      };
      self.dolphinController = controller;
      self.achievementPresentationSession = DOLAchievementNextSession.fetch_add(1);
      DOLSetAchievementPresenter(DOLReceiveAchievement, self.achievementPresentationSession);
      [controller loadViewIfNeeded];
      metalReady = controller.metalView.device != nil && [controller.metalView.device newCommandQueue] != nil;
      layer = (CAMetalLayer*)controller.metalView.layer;
      // Use the attached frontend screen. A not-yet-presented MTKView may
      // still report a 1x layer scale before UIKit attaches it to that screen.
      metalScale = root.view.window.screen.scale;
      if (!metalReady) return;
      // The application mask follows the session BEFORE it is presented, so a
      // phone held sideways opens upright for a portrait-only skin. Only a
      // session with a portrait skin changes anything; it is released in the
      // dismissal completion (cleanupSharedResourcesAndUI), also after a failure.
      if (controller.skinOverlay.portraitAvailable) {
        DOLOrientationSetGameMask([controller skinOrientationMask]);
      }
      [root presentViewController:controller animated:NO completion:nil];
      metalReady = controller.presentingViewController == root && root.presentedViewController == controller;
      } @catch (NSException* exception) {
        metalReady = NO;
        DOLAppendJSONLog(logPath, @"session.presentation_failed", exception.reason ?: @"Could not present Dolphin.", nil);
      }
    });
    if (controller == nil || !metalReady) {
      fail(@"metal.preflight_failed", @"Metal could not create a device, view and command queue.");
      return [self finishFailedLaunch:state];
    }
    self.dolphinController = controller;

    // Capture and change shared audio only once this Dolphin session owns a
    // real emulation view. An entitlement/JIT failure must not mute NeoStation.
    dispatch_sync(dispatch_get_main_queue(), ^{
      AVAudioSession* audio = AVAudioSession.sharedInstance;
      self.previousAudioCategory = audio.category;
      self.previousAudioMode = audio.mode;
      self.previousAudioOptions = audio.categoryOptions;
      self.audioPolicyCaptured = YES;
      NSError* audioError = nil;
      [audio setCategory:AVAudioSessionCategoryPlayback
                   mode:AVAudioSessionModeDefault
                options:AVAudioSessionCategoryOptionMixWithOthers
                  error:&audioError];
      if (audioError == nil) [audio setActive:YES error:&audioError];
      if (audioError != nil) {
        DOLAppendJSONLog(logPath, @"audio.warning", audioError.localizedDescription, nil);
      }
    });

    // Controller skins (docs/dolphin-skins.md): the core reads the render
    // surface now; from here on a skin moves it by a transform only.
    dispatch_sync(dispatch_get_main_queue(), ^{ [controller lockRenderSurface]; });
    __block BOOL applicationActive = YES;
    if (self.wiimmfiSession) dispatch_sync(dispatch_get_main_queue(), ^{
      applicationActive = UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
    });
    if (!applicationActive || (self.wiimmfiSession && self.wiimmfiInterrupted)) {
      fail(@"wiimmfi.interrupted", @"Return to RewindBox before starting an online session.");
      return [self finishFailedLaunch:state];
    }
    int32_t launchFlags = wiiMenu
        ? neostation_dolphin_launch_wii_menu((__bridge void*)layer, metalScale, logPath.fileSystemRepresentation)
        : neostation_dolphin_launch(gamePath.fileSystemRepresentation, system.UTF8String,
                                    (__bridge void*)layer, metalScale, logPath.fileSystemRepresentation);
    if (self.wiimmfiSession) dispatch_sync(dispatch_get_main_queue(), ^{
      applicationActive = UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
    });
    if ((launchFlags & 0x8) != 0 ||
        (self.wiimmfiSession && (self.wiimmfiInterrupted || !applicationActive))) {
      fail(@"wiimmfi.interrupted", @"The online launch was interrupted; return to RewindBox and try again.");
      return [self finishFailedLaunch:state];
    }
    if ((launchFlags & 0x10) != 0) {
      fail(@"wiimmfi.identity_not_loaded", @"Dolphin did not load the imported console identity in the Wii session.");
      return [self finishFailedLaunch:state];
    }
    if ((launchFlags & 0x20) != 0) {
      fail(@"wiimmfi.patch_refused", @"RewindBox's Wiimmfi patch does not match this image; the online launch did not start.");
      return [self finishFailedLaunch:state];
    }
    if ((launchFlags & 0x1) != 0) state[@"jitArm64Initialized"] = @YES;
    if ((launchFlags & 0x2) != 0) state[@"metalInitialized"] = @YES;
    if ((launchFlags & 0x4) != 0) state[@"gameSubmitted"] = @YES;

    if ((launchFlags & 0x1) == 0) {
      fail(@"jit.jitarm64_failed", @"Dolphin did not initialize JITARM64; interpreter fallback is forbidden.");
      return [self finishFailedLaunch:state];
    }
    if ((launchFlags & 0x2) == 0) {
      fail(@"metal.initialize_failed", @"Dolphin did not initialize its Metal presenter.");
      return [self finishFailedLaunch:state];
    }
    if ((launchFlags & 0x4) == 0) {
      fail(@"core.game_not_submitted", @"The validated image was not submitted to the Dolphin core.");
      return [self finishFailedLaunch:state];
    }

    state[@"success"] = @YES;
    state[@"message"] = @"Dolphin JITARM64 and Metal are ready; the game was submitted.";
    DOLAppendJSONLog(logPath, @"launch.authorized",
                     @"All Dolphin readiness gates passed; launch authorized.",
                     @{ @"system" : system, @"pid" : @(getpid()) });
    dispatch_sync(dispatch_get_main_queue(),^{
      [controller.framePacing startWithView:controller.view];
      controller.touchOverlay.sessionInputActive = YES;
      // Build 442: with AirPlay or an adapter, the Metal view moves to the
      // external screen while the controls stay on the iPhone. Build 447:
      // the move is done by the external_display coordinator, to which the
      // adapter attaches the Metal view (fixed drawable) and the container
      // after every launch gate passed; the global mode (Automatic, Fit,
      // Fill, Original) and a later connection are the coordinator's.
      DolphinExternalDisplay* external = [[DolphinExternalDisplay alloc]
          initWithRenderView:controller.metalView placeholder:controller.view];
      __weak DOLDolphinViewController* weakController = controller;
      external.stateChanged = ^(BOOL active) {
        DOLDolphinViewController* strong = weakController;
        strong.externalHint.hidden = !active;
        strong.framePacing.externalDisplayActive = active;
        // Back on the iPhone: the skin's screen takes the game again.
        if (!active) [strong placeRenderSurface];
        DOLAppendJSONLog(logPath, active ? @"display.external_started" : @"display.external_stopped",
                         active ? @"Game drawn on the external screen; controls stay on the iPhone."
                                : @"Game drawn on the iPhone again.", nil);
      };
      controller.externalDisplay = external;
      [external start];
    });
    // The game is running: from now on the hub may announce its RA status.
    [self registerAchievementStatusPresenterForController:controller logPath:logPath];
    [self startRunningMonitor];
    @synchronized(self) { self.launchInProgress = NO; }
    return state;
  } @catch (NSException* exception) {
    fail(@"native.exception", exception.reason ?: @"Unknown native Dolphin exception.");
    return [self finishFailedLaunch:state];
  }
}

- (void)presentSessionMenu {
  if (self.launchInProgress || self.stopInProgress || self.menuOpening || self.sessionMenu || !self.dolphinController) return;
  if (self.dolphinController.touchEditing) return;
  if (self.wiimmfiSession) {
    // Do not pause an online guest or expose cheats/states/clock controls.
    neostation_dolphin_release_touches();
    DOLDolphinViewController* owner = self.dolphinController;
    UIAlertController* online = [UIAlertController alertControllerWithTitle:@"Wiimmfi"
        message:self.menuLabels[@"wiimmfiMenuHelp"] preferredStyle:UIAlertControllerStyleAlert];
    [online addAction:[UIAlertAction actionWithTitle:self.menuLabels[@"resume"] ?: @"Resume"
        style:UIAlertActionStyleCancel handler:nil]];
    [online addAction:[UIAlertAction actionWithTitle:self.menuLabels[@"quit"] ?: @"Quit"
        style:UIAlertActionStyleDestructive handler:^(UIAlertAction* action) {
      dispatch_async(self->_runtimeQueue, ^{
        if (self.dolphinController == owner && !self.stopInProgress) [self stopRuntimeWithReason:@"wiimmfi_user_quit"];
      });
    }]];
    [owner presentViewController:online animated:YES completion:nil];
    return;
  }
  self.menuOpening = YES;
  neostation_dolphin_release_touches();
  self.dolphinController.touchOverlay.userInteractionEnabled = NO;
  self.dolphinController.touchOverlay.hidden = YES;
  DOLAppendJSONLog(self.activeLogPath ?: @"", @"menu.open.begin", @"Opening in-game settings.", nil);
  DOLDolphinViewController* owner = self.dolphinController;
  __weak DolphinInternalBridgePlugin* weakSelf = self;
  dispatch_async(_runtimeQueue, ^{
    const BOOL paused = neostation_dolphin_set_paused(1) != 0;
    dispatch_async(dispatch_get_main_queue(), ^{
      DolphinInternalBridgePlugin* strongSelf = weakSelf;
      if (!strongSelf) return;
      strongSelf.menuOpening = NO;
      if (!paused || strongSelf.stopInProgress || strongSelf.dolphinController != owner) {
        owner.touchOverlay.userInteractionEnabled = YES;
          [owner applyTouchVisibility];
        return;
      }
      @try {
      DolphinSessionMenu* menu = [[DolphinSessionMenu alloc] init];
      menu.labels = strongSelf.menuLabels;
      menu.wii = strongSelf.wiiSession;
      menu.gameTitle = strongSelf.activeGameTitle;
      menu.stateActionsAvailable = !strongSelf.systemMenuSession;
      // Build 484: Touch controls page. The editor replaces the menu while
      // the game stays paused; closing it resumes the game like Resume.
      if (owner.touchLayout) {
        menu.openTouchEditor = ^{
          DolphinInternalBridgePlugin* bridge = weakSelf;
          if (!bridge || bridge.stopInProgress || bridge.menuOpening || !bridge.sessionMenu ||
              bridge.dolphinController != owner) return;
          bridge.menuOpening = YES;
          [bridge.sessionMenu dismissViewControllerAnimated:YES completion:^{
            bridge.sessionMenu = nil;
            bridge.menuOpening = NO;
            if (bridge.stopInProgress || bridge.dolphinController != owner) return;
            DOLAppendJSONLog(bridge.activeLogPath ?: @"", @"touch_layout.editor_opened",
                             @"Touch controls editor opened; the game stays paused.",
                             @{@"layout": owner.touchLayout.layoutKey ?: @""});
            [owner beginTouchLayoutEditing:^{
              if (bridge.stopInProgress || bridge.dolphinController != owner) return;
              [owner refreshTouchVisibility];
              owner.touchOverlay.userInteractionEnabled = YES;
              [owner applyTouchVisibility];
              DOLAppendJSONLog(bridge.activeLogPath ?: @"", @"touch_layout.editor_closed",
                               @"Touch controls editor closed; the game resumes.", nil);
              dispatch_async(bridge->_runtimeQueue, ^{ neostation_dolphin_set_paused(0); });
            }];
          }];
        };
        NSString* touchConsole = owner.wii ? @"wii" : @"gc";
        menu.readTouchHideWithController = ^BOOL { return NeoTouchHidesControlsWithController(touchConsole); };
        menu.setTouchHideWithController = ^(BOOL hide) { NeoTouchSetHidesControlsWithController(touchConsole, hide); };
      }
      menu.openDisplaySettings = ^{
        DolphinInternalBridgePlugin* bridge=weakSelf;
        if(!bridge || bridge.stopInProgress || bridge.dolphinController!=owner)return;
        [bridge.sessionMenu pushViewController:[owner.framePacing settingsController] animated:YES];
      };
      // Open the same post-processing page directly from Graphics. The
      // Display page keeps its shortcut; both use Dolphin's own settings.
      if (owner.framePacing.shaderPage != nil) {
        menu.openShaderSettings = ^{
          DolphinInternalBridgePlugin* bridge=weakSelf;
          if(!bridge || bridge.stopInProgress || bridge.dolphinController!=owner)return;
          UIViewController* page=owner.framePacing.shaderPage();
          if(page)[bridge.sessionMenu pushViewController:page animated:YES];
        };
      }
      menu.openTextureSettings = ^{
        DolphinInternalBridgePlugin* bridge=weakSelf;
        if(!bridge || bridge.stopInProgress || bridge.dolphinController!=owner || bridge.systemMenuSession)return;
        dispatch_async(bridge->_runtimeQueue,^{
          NSDictionary* identity=DOLReadCheatSnapshot();
          dispatch_async(dispatch_get_main_queue(),^{
            if(bridge.stopInProgress || bridge.dolphinController!=owner || !bridge.sessionMenu)return;
            NSString* game=NeoField(identity,@"gameId");if(!DOLTextureGame(game))return;
            NSString* locale=bridge.menuLabels[@"__locale"]?:@"en";
            // Build 486: the shared HD textures page of every embedded engine
            // (neo_texture_catalog, created by name so this pod does not link
            // it): catalogue, this game's Load/Textures folder and its
            // [Video_Settings] HiresTextures, with the folder, manifest and
            // INI keys of this bridge's own import page, kept as the fallback.
            UIViewController* page=nil;
            Class unified=NSClassFromString(@"NeoTextureHDPage");
            SEL make=NSSelectorFromString(@"textureViewControllerWithOptions:");
            if(unified && [unified respondsToSelector:make] && bridge.activeUserDirectory.length){
              NSDictionary* options=@{@"system":owner.wii?@"wii":@"gc",@"engine":@"dolphin",@"dolphinUser":bridge.activeUserDirectory,
                @"gameID":game,@"revision":[NSString stringWithFormat:@"%ld",(long)[identity[@"revision"] integerValue]],
                @"title":bridge.activeGameTitle.length?bridge.activeGameTitle:game,@"inGame":@YES,@"locale":locale};
              page=((UIViewController*(*)(id,SEL,NSDictionary*))objc_msgSend)(unified,make,options);
            }
            if(!page){
              DOLTextureSettings* legacy=[[DOLTextureSettings alloc] initWithStyle:UITableViewStyleInsetGrouped];
              legacy.userDirectory=bridge.activeUserDirectory;legacy.gameId=game;
              legacy.revision=[identity[@"revision"] integerValue];legacy.localeIdentifier=locale;
              page=legacy;
            }
            [bridge.sessionMenu pushViewController:page animated:YES];
          });
        });
      };
      menu.readRecording = ^(void (^completion)(NSDictionary*)) {
        DolphinInternalBridgePlugin* bridge = weakSelf;
        completion(@{@"active": @(bridge.recorder.active),
          @"busy": @(bridge.recordingOperation || bridge.recorder.state == DolphinRecordingStateStarting ||
              bridge.recorder.state == DolphinRecordingStateStopping),
          @"hasVideo": @(bridge.lastRecordingURL != nil), @"failed": @(bridge.recordingFailed)});
      };
      menu.toggleRecording = ^(void (^completion)(BOOL)) {
        DolphinInternalBridgePlugin* bridge = weakSelf;
        if (!bridge || bridge.recordingOperation || bridge.stopInProgress || bridge.dolphinController != owner) {
          completion(NO); return;
        }
        if (bridge.recorder.active) {
          [bridge finishRecordingForOwner:owner completion:completion];
          return;
        }
        bridge.recordingOperation = YES;
        bridge.recordingFailed = NO;
        bridge.recordingOwner = owner;
        dispatch_async(bridge->_runtimeQueue, ^{
          const BOOL ready = bridge.dolphinController == owner && !bridge.stopInProgress &&
              neostation_dolphin_menu_apply("{\"kind\":\"capture\",\"enabled\":true}") != 0;
          dispatch_async(dispatch_get_main_queue(), ^{
            if (!ready || bridge.stopInProgress || bridge.dolphinController != owner) {
              bridge.recordingOperation = NO; completion(NO); return;
            }
            [bridge.recorder startWithCompletion:^(NSError* error) {
              if (error) {
                [bridge restoreRecordingBudgetForOwner:owner completion:^{
                  bridge.recordingOperation = NO; completion(NO);
                }];
              } else if (bridge.stopInProgress || bridge.dolphinController != owner ||
                         UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) {
                [bridge finishRecordingForOwner:owner completion:^(BOOL success) { completion(NO); }];
              } else {
                bridge.recordingOperation = NO; completion(YES);
              }
            }];
          });
        });
      };
      menu.shareRecording = ^{
        DolphinInternalBridgePlugin* bridge = weakSelf;
        UIViewController* presenter = bridge.sessionMenu.topViewController;
        if (!bridge.lastRecordingURL || !presenter || presenter.presentedViewController || bridge.recorder.active) return;
        UIActivityViewController* share = [[UIActivityViewController alloc]
            initWithActivityItems:@[bridge.lastRecordingURL] applicationActivities:nil];
        share.popoverPresentationController.sourceView = presenter.view;
        share.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(presenter.view.bounds),
            CGRectGetMidY(presenter.view.bounds), 1, 1);
        [presenter presentViewController:share animated:YES completion:nil];
      };
      menu.readSettings = ^(BOOL wii, NSInteger slot, void (^completion)(NSDictionary*)) {
        DolphinInternalBridgePlugin* bridge = weakSelf;
        if (!bridge) { completion(nil); return; }
        dispatch_async(bridge->_runtimeQueue, ^{
          @autoreleasepool {
          char* text = neostation_dolphin_menu_snapshot(wii ? 1 : 0, (int32_t)slot);
          NSDictionary* snapshot = nil;
          if (text) {
            NSData* data = [[NSString stringWithUTF8String:text] dataUsingEncoding:NSUTF8StringEncoding];
            free(text);
            id decoded = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([decoded isKindOfClass:NSDictionary.class]) snapshot = decoded;
          }
          dispatch_async(dispatch_get_main_queue(), ^{
            if (bridge.stopInProgress || bridge.dolphinController != owner) return;
            if (wii && slot == 0) {
              for (NSDictionary* item in snapshot[@"extensions"])
                if ([item[@"selected"] boolValue]) [owner.touchOverlay updateExtension:item[@"name"]];
            }
            completion(snapshot);
          });
          }
        });
      };
      menu.applySettings = ^(NSDictionary* request, void (^completion)(BOOL)) {
        DolphinInternalBridgePlugin* bridge = weakSelf;
        if (!bridge) { completion(NO); return; }
        dispatch_async(bridge->_runtimeQueue, ^{
          if (DOLIsShakeAssignmentRequest(request)) {
            // Composite Shake row: three existing binding requests with rollback,
            // run inline on this runtime queue (never dispatch_sync onto it).
            BOOL assigned = NO;
            @try {
              assigned = !bridge.stopInProgress && bridge.dolphinController == owner &&
                  DOLApplyShakeAssignmentRequestOnRuntime(request);
            } @catch (NSException* exception) {
              assigned = NO;
            }
            DOLAppendJSONLog(bridge.activeLogPath ?: @"", @"menu.shake_assignment",
                assigned ? @"Controller shake assigned to Shake X, Y and Z." :
                    @"Controller shake assignment refused or failed; previous bindings restored.", nil);
            dispatch_async(dispatch_get_main_queue(), ^{
              if (!bridge.stopInProgress && bridge.dolphinController == owner) {
                [owner markControllersChanged];
                completion(assigned);
              }
            });
            return;
          }
          NSData* data = DOLSerializeMenuRequest(request);
          NSString* text = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
          BOOL success = NO;
          @try {
            if (text && !bridge.stopInProgress && bridge.dolphinController == owner)
              success = neostation_dolphin_menu_apply(text.UTF8String) != 0;
          } @catch (NSException* exception) {
            success = NO;
          }
          if (!data) DOLAppendJSONLog(bridge.activeLogPath ?: @"", @"menu.request_rejected",
              @"Invalid Dolphin settings request rejected safely.", nil);
          dispatch_async(dispatch_get_main_queue(), ^{
            if (!bridge.stopInProgress && bridge.dolphinController == owner) {
              [owner markControllersChanged];
              completion(success);
            }
          });
        });
      };
      menu.readCheats = ^(void (^completion)(NSDictionary*)) {
        DolphinInternalBridgePlugin* bridge = weakSelf;
        if (!bridge || bridge.stopInProgress || bridge.wiimmfiSession || bridge.dolphinController != owner) {
          completion(nil);
          return;
        }
        dispatch_async(bridge->_runtimeQueue, ^{
          @autoreleasepool {
            char* text = neostation_dolphin_cheats_snapshot();
            NSDictionary* snapshot = nil;
            if (text) {
              NSData* data = [NSData dataWithBytes:text length:strlen(text)];
              free(text);
              id decoded = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
              if ([decoded isKindOfClass:NSDictionary.class]) snapshot = decoded;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
              if (!bridge.stopInProgress && bridge.dolphinController == owner)
                completion(snapshot);
            });
          }
        });
      };
      menu.performCheatCommand = ^(NSDictionary* request,
                                   void (^completion)(BOOL success, NSDictionary* result)) {
        DolphinInternalBridgePlugin* bridge = weakSelf;
        if (!bridge || bridge.stopInProgress || bridge.wiimmfiSession || bridge.dolphinController != owner) {
          completion(NO, nil);
          return;
        }
        dispatch_async(bridge->_runtimeQueue, ^{
          @autoreleasepool {
            NSString* kind = [request[@"kind"] isKindOfClass:NSString.class] ? request[@"kind"] : @"";
            BOOL success = NO;
            NSDictionary* payload = @{};
            if ([kind isEqual:@"master"]) {
              success = neostation_dolphin_set_cheats_enabled([request[@"enabled"] boolValue] ? 1 : 0) != 0;
            } else if ([kind isEqual:@"toggle"]) {
              NSString* type = [request[@"type"] isKindOfClass:NSString.class] ? request[@"type"] : @"";
              NSInteger index = [request[@"index"] integerValue];
              success = type.length && index >= 0 &&
                  neostation_dolphin_set_cheat_enabled(type.UTF8String,(int32_t)index,
                      [request[@"enabled"] boolValue] ? 1 : 0) != 0;
            } else if ([kind isEqual:@"delete"]) {
              NSDictionary* current=DOLReadCheatSnapshot();
              NSString* type=NeoField(request,@"type");NSInteger index=[request[@"index"] integerValue];
              NSArray* items=[current[type] isKindOfClass:NSArray.class]?current[type]:@[];
              NSDictionary* item=index>=0 && index<(NSInteger)items.count?items[index]:nil;
              if(![item[@"userDefined"] boolValue] || ![NeoField(item,@"name") isEqual:NeoField(request,@"name")]) payload=NeoCheatFailure(@"notRemovable");
              else {
                NSDictionary* plan=NeoCheatRemovalPlan(bridge.activeUserDirectory,request,current,NO);
                if(![plan[@"success"] boolValue])payload=plan;
                else if(!NeoCommitCheatRemoval(plan))payload=NeoCheatFailure(@"writeFailed");
                else {
                  BOOL reloaded=neostation_dolphin_set_cheats_enabled([current[@"masterEnabled"] boolValue])!=0;
                  if(!reloaded)[plan[@"previous"] writeToFile:plan[@"file"] options:NSDataWritingAtomic error:nil];
                  payload=reloaded?@{@"success":@YES}:NeoCheatFailure(@"writeFailed");
                }
              }
              success=[payload[@"success"] boolValue];
            } else if ([kind isEqual:@"import"]) {
              NSDictionary* current = DOLReadCheatSnapshot();
              NSDictionary* prepared=NeoUnifiedResolveNativeName(bridge.activeUserDirectory,request,current,NO);
              payload = NeoIdentityMatches(prepared,current,NO) && NeoUnifiedNativeReceipt(bridge.activeUserDirectory,prepared)
                  ? NeoDolphinImport(bridge.activeUserDirectory,prepared,current,NO) : NeoCheatFailure(@"writeFailed");
              if ([payload[@"success"] boolValue] && prepared[@"unifiedDisplayName"]) {
                NSMutableDictionary* named=[payload mutableCopy]; named[@"unifiedDisplayName"]=prepared[@"unifiedDisplayName"]; payload=named;
              }
              success=[payload[@"success"] boolValue];
            } else if ([kind isEqual:@"download"]) {
              NSDictionary* identity=DOLReadCheatSnapshot();
              if([identity[@"hardcore"] boolValue]) {
                payload=NeoCheatFailure(@"hardcore");
              } else {
                // Never block the runtime queue (stop/restart) on network I/O.
                DOLFetchCheatCatalogues(identity,^(NSDictionary* fetched){
                  dispatch_async(bridge->_runtimeQueue,^{
                    NSDictionary* outcome=fetched;
                    if(bridge.stopInProgress || bridge.dolphinController!=owner) outcome=NeoCheatFailure(@"sessionChanged");
                    else if([fetched[@"success"] boolValue]) {
                      NSMutableDictionary* imported=[identity mutableCopy];
                      imported[@"type"]=@"ini";imported[@"name"]=@"Catalogue";imported[@"content"]=fetched[@"content"];
                      NSMutableDictionary* saved=[NeoDolphinImport(bridge.activeUserDirectory,imported,DOLReadCheatSnapshot(),YES) mutableCopy];
                      saved[@"downloaded"]=fetched[@"downloaded"]?:@0;
                      saved[@"sources"]=fetched[@"sources"]?:@[];
                      saved[@"partial"]=fetched[@"partial"]?:@NO;
                      outcome=saved;
                    }
                    DOLAppendJSONLog(bridge.activeLogPath?:@"",@"cheats.catalogues",@"Exact-ID catalogue request finished.",
                        @{@"gameId":identity[@"gameId"]?:@"",@"success":outcome[@"success"]?:@NO,@"status":outcome[@"errorKey"]?:@"saved"});
                    dispatch_async(dispatch_get_main_queue(),^{completion([outcome[@"success"] boolValue],outcome);});
                  });
                });
                return;
              }
            }
            DOLAppendJSONLog(bridge.activeLogPath ?: @"", @"cheats.operation",
                success ? @"Dolphin cheat operation completed." : @"Dolphin cheat operation failed.",
                @{@"kind":kind,@"success":@(success)});
            dispatch_async(dispatch_get_main_queue(), ^{
              if (!bridge.stopInProgress && bridge.dolphinController == owner)
                completion(success,payload);
            });
          }
        });
      };

      menu.readStates = ^(void (^completion)(NSDictionary*)) {
        DolphinInternalBridgePlugin* bridge = weakSelf;
        if (!bridge || bridge.stopInProgress || bridge.dolphinController != owner) { completion(nil); return; }
        dispatch_async(bridge->_runtimeQueue, ^{
          @autoreleasepool {
            DOLAppendJSONLog(bridge.activeLogPath ?: @"", @"state.list.begin", @"Reading savestate slots.", nil);
            char* text = neostation_dolphin_state_snapshot();
            NSDictionary* snapshot = nil;
            if (text) {
              NSData* data = [NSData dataWithBytes:text length:strlen(text)];
              free(text);
              id decoded = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
              if ([decoded isKindOfClass:NSDictionary.class] && [decoded[@"slots"] isKindOfClass:NSArray.class])
                snapshot = decoded;
            }
            DOLAppendJSONLog(bridge.activeLogPath ?: @"", @"state.list.complete", @"Savestate slots read.", @{@"success": @(snapshot != nil)});
            dispatch_async(dispatch_get_main_queue(), ^{
              if (!bridge.stopInProgress && bridge.dolphinController == owner) completion(snapshot);
            });
          }
        });
      };
      menu.performStateOperation = ^(NSInteger slot, BOOL load, void (^completion)(BOOL)) {
        DolphinInternalBridgePlugin* bridge = weakSelf;
        if (!bridge || bridge.stopInProgress || bridge.menuOpening || bridge.dolphinController != owner || slot < 1 || slot > 10) { completion(NO); return; }
        bridge.menuOpening = YES;
        dispatch_async(bridge->_runtimeQueue, ^{
          @autoreleasepool {
            DOLAppendJSONLog(bridge.activeLogPath ?: @"", @"state.operation.begin", @"Starting savestate operation.", @{@"slot": @(slot), @"load": @(load)});
            // Check the live client again on the runtime queue, not a setting
            // captured when the menu opened. The core independently enforces it.
            const BOOL blocked = load && [DOLReadAchievementState()[@"hardcoreEnforced"] boolValue];
            const BOOL success = !blocked &&
                neostation_dolphin_state_operation((int32_t)slot, load ? 1 : 0) != 0;
            DOLAppendJSONLog(bridge.activeLogPath ?: @"", @"state.operation.complete", @"Savestate operation finished.", @{@"slot": @(slot), @"load": @(load), @"success": @(success)});
            dispatch_async(dispatch_get_main_queue(), ^{
              if (bridge.stopInProgress || bridge.dolphinController != owner) return;
              bridge.menuOpening = NO;
              completion(success);
            });
          }
        });
      };
      menu.resumeGame = ^{
        DolphinInternalBridgePlugin* bridge = weakSelf;
        if (!bridge || bridge.stopInProgress || bridge.menuOpening || !bridge.sessionMenu) return;
        bridge.menuOpening = YES;
        [bridge.sessionMenu dismissViewControllerAnimated:YES completion:^{
          bridge.sessionMenu = nil;
          bridge.menuOpening = NO;
          if (bridge.stopInProgress || bridge.dolphinController != owner) return;
          [owner refreshTouchVisibility];
          owner.touchOverlay.userInteractionEnabled = YES;
          [owner applyTouchVisibility];
          dispatch_async(bridge->_runtimeQueue, ^{ neostation_dolphin_set_paused(0); });
        }];
      };
      menu.quitGame = ^{
        DolphinInternalBridgePlugin* bridge = weakSelf;
        if (!bridge || bridge.stopInProgress || bridge.menuOpening) return;
        bridge.stopInProgress = YES;
        bridge.menuOpening = YES;
        bridge.sessionMenu.view.userInteractionEnabled = NO;
        dispatch_async(bridge->_runtimeQueue, ^{ [bridge stopRuntimeWithReason:@"session_menu_quit"]; });
      };
      __weak DolphinSessionMenu* weakMenu = menu;
      menu.restartGame = ^{
        DolphinInternalBridgePlugin* bridge = weakSelf;
        if (!bridge || bridge.stopInProgress || bridge.launchInProgress || bridge.menuOpening || bridge.recordingOperation) return;
        // A restart reuses the same view. Finish and restore its budget first,
        // so a late encoder callback cannot change the new emulation session.
        if (bridge.recorder.active) {
          bridge.menuOpening = YES;
          bridge.sessionMenu.view.userInteractionEnabled = NO;
          [bridge finishRecordingForOwner:owner completion:^(BOOL success) {
            bridge.menuOpening = NO;
            bridge.sessionMenu.view.userInteractionEnabled = YES;
            if (weakMenu.restartGame) weakMenu.restartGame();
          }];
          return;
        }
        bridge.launchInProgress = YES;
        bridge.menuOpening = YES;
        ++owner.performanceGeneration;
        [owner.performanceOverlay reset];
        bridge.sessionMenu.view.userInteractionEnabled = NO;
        dispatch_async(bridge->_runtimeQueue, ^{
          const BOOL restarted = neostation_dolphin_restart() != 0;
          if (!restarted) [bridge stopRuntimeWithReason:@"restart_failed"];
          dispatch_async(dispatch_get_main_queue(), ^{
            if (!restarted) {
              bridge.launchInProgress = NO;
              UIAlertController* alert = [UIAlertController alertControllerWithTitle:bridge.menuLabels[@"restartFailed"]
                  message:nil preferredStyle:UIAlertControllerStyleAlert];
              [alert addAction:[UIAlertAction actionWithTitle:bridge.menuLabels[@"close"] style:UIAlertActionStyleCancel handler:nil]];
              [DOLRootViewController() presentViewController:alert animated:YES completion:nil];
              return;
            }
            [bridge.sessionMenu dismissViewControllerAnimated:YES completion:^{
              bridge.sessionMenu = nil;
              bridge.menuOpening = NO;
              bridge.launchInProgress = NO;
              [owner refreshTouchVisibility];
              owner.touchOverlay.userInteractionEnabled = YES;
          [owner applyTouchVisibility];
            }];
          });
        });
      };
      UINavigationController* navigation = [[UINavigationController alloc] initWithRootViewController:menu];
      // Keep the CAMetalLayer attached to its window throughout presentation.
      navigation.modalPresentationStyle = UIModalPresentationOverFullScreen;
      navigation.modalInPresentation = YES;
      strongSelf.sessionMenu = navigation;
      [owner presentViewController:navigation animated:YES completion:^{
        DOLAppendJSONLog(strongSelf.activeLogPath ?: @"", @"menu.open.complete", @"In-game menu presented.", nil);
      }];
      } @catch (NSException* exception) {
        strongSelf.sessionMenu = nil;
        owner.touchOverlay.userInteractionEnabled = YES;
          [owner applyTouchVisibility];
        DOLAppendJSONLog(strongSelf.activeLogPath ?: @"", @"menu.presentation_failed", exception.reason ?: @"UIKit presentation failed.", nil);
        dispatch_async(strongSelf->_runtimeQueue, ^{ neostation_dolphin_set_paused(0); });
      }
    });
  });
}

- (NSDictionary*)finishFailedLaunch:(NSMutableDictionary*)state {
  self.saveSessionToken = nil;
  [self prepareSessionForStop];
  [self.helperSession close];
  self.helperSession = nil;
  neostation_dolphin_stop(self.activeLogPath.fileSystemRepresentation);
  DOLRestoreDisplayTrial(self.activeUserDirectory);
  [self endAchievementSession];
  [self cleanupSharedResourcesAndUI];
  @synchronized(self) { self.launchInProgress = NO; }
  return state;
}

// The session's single Wiimmfi line, above the game and any controller skin.
- (void)showWiimmfiLine:(NSString*)text {
  DOLDolphinViewController* owner = self.dolphinController;
  if (!owner) return;
  UILabel* label = self.wiimmfiSpeedLabel;
  if (!label) {
    label = [UILabel new];
    label.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = 0.6;
    label.numberOfLines = 2;
    label.textAlignment = NSTextAlignmentCenter;
    label.textColor = UIColor.whiteColor;
    label.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.6];
    label.layer.cornerRadius = 6;
    label.clipsToBounds = YES;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [owner.view addSubview:label];
    [NSLayoutConstraint activateConstraints:@[
      [label.topAnchor constraintEqualToAnchor:owner.view.safeAreaLayoutGuide.topAnchor constant:6],
      [label.centerXAnchor constraintEqualToAnchor:owner.view.centerXAnchor],
      [label.widthAnchor constraintLessThanOrEqualToAnchor:owner.view.safeAreaLayoutGuide.widthAnchor
                                                  constant:-16],
    ]];
    self.wiimmfiSpeedLabel = label;
  }
  label.text = text;
  label.hidden = NO;
  [owner.view bringSubviewToFront:label];
}

- (NSString*)wiimmfiOfflineReason {
  return self.menuLabels[@"wiimmfiOfflineReason"] ?: @"Offline: the Wii network is blocked in this session";
}

// Offline Wii session: when the game asks for the Wii network, the Core
// refuses and counts. Show why for as long as it keeps asking, then 20 s.
- (void)refreshWiimmfiOfflineLine {
  if (self.wiimmfiSession || !self.wiiSession) return;
  const int32_t refused = DOLWiimmfiDiagnostic(12);
  const CFTimeInterval now = CACurrentMediaTime();
  if (refused > self.wiimmfiOfflineRefusals) {
    self.wiimmfiOfflineRefusals = refused;
    self.wiimmfiOfflineShownAt = now;
    [self showWiimmfiLine:[self wiimmfiOfflineReason]];
  } else if (self.wiimmfiSpeedLabel && !self.wiimmfiSpeedLabel.hidden &&
             now - self.wiimmfiOfflineShownAt > 20.0) {
    self.wiimmfiSpeedLabel.hidden = YES;
  }
}

- (void)startRunningMonitor {
  dispatch_async(dispatch_get_main_queue(), ^{
    self.wiimmfiOfflineRefusals = 0;
    self.wiimmfiOfflineShownAt = 0;
    // Online: the game's own observed steps. Offline notice: this copy is not
    // the declared one, so Nintendo WFC cannot connect in this session.
    if (self.wiimmfiSession) {
      [self showWiimmfiLine:[@"Wiimmfi · " stringByAppendingString:DOLWiimmfiStageLine(self.menuLabels)]];
    } else if (self.wiimmfiOfflineNotice) {
      [self showWiimmfiLine:[self wiimmfiOfflineReason]];
      self.wiimmfiOfflineShownAt = CACurrentMediaTime();
    }
    if (self.wiimmfiSession) {
      DOLDolphinViewController* owner = self.dolphinController;
      nw_path_monitor_t network = nw_path_monitor_create();
      self.wiimmfiNetworkMonitor = network;
      __weak DolphinInternalBridgePlugin* weakNetworkOwner = self;
      __block int previousRoute = -1;
      nw_path_monitor_set_queue(network, self->_runtimeQueue);
      nw_path_monitor_set_update_handler(network, ^(nw_path_t path) {
        DolphinInternalBridgePlugin* bridge = weakNetworkOwner;
        if (!bridge || !bridge.wiimmfiSession || bridge.dolphinController != owner || bridge.stopInProgress) return;
        // iOS updates the path while the game connects (a VPN such as
        // LocalDevVPN, Wi-Fi assist, interface churn). Stopping Dolphin then
        // waited on an emulation thread blocked in a network call and the app
        // was terminated on entering Nintendo WFC. The game reports a lost
        // connection itself; the session only records coarse route states.
        const BOOL satisfied = nw_path_get_status(path) == nw_path_status_satisfied;
        const int route = satisfied ?
            1 + (nw_path_uses_interface_type(path, nw_interface_type_wifi) ? 2 : 0) +
            (nw_path_uses_interface_type(path, nw_interface_type_cellular) ? 4 : 0) +
            (nw_path_uses_interface_type(path, nw_interface_type_other) ? 8 : 0) +
            (nw_path_uses_interface_type(path, nw_interface_type_wired) ? 16 : 0) : 0;
        if (route == previousRoute) return;
        DOLAppendJSONLog(bridge.activeLogPath ?: @"", @"wiimmfi.network_path",
            satisfied ? @"Network path updated during the online session; the game keeps running."
                      : @"No network path during the online session; the game keeps running.",
            @{ @"route" : @(route), @"previousRoute" : @(previousRoute) });
        previousRoute = route;
      });
      nw_path_monitor_start(network);
    }
    if (self.runningTimer != nil) {
      dispatch_source_cancel(self.runningTimer);
      self.runningTimer = nil;
    }
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                     dispatch_get_main_queue());
    self.runningTimer = timer;
    self.monitorPollInProgress = NO;
    self.lastControllerGeneration = NSUIntegerMax;
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                              (uint64_t)(0.5 * NSEC_PER_SEC),
                              (uint64_t)(0.1 * NSEC_PER_SEC));
    __weak DolphinInternalBridgePlugin* weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
      DolphinInternalBridgePlugin* strongSelf = weakSelf;
      if (!strongSelf || strongSelf.launchInProgress || strongSelf.stopInProgress ||
          !strongSelf.dolphinController) return;
      // One atomic read; independent of the runtime-queue poll below.
      [strongSelf refreshWiimmfiOfflineLine];
      if (strongSelf.monitorPollInProgress) return;
      strongSelf.monitorPollInProgress = YES;
      DOLDolphinViewController* owner = strongSelf.dolphinController;
      const NSUInteger performanceGeneration = owner.performanceGeneration;
      const BOOL samplePerformance = (strongSelf.wiimmfiSession || owner.showingPerformance || owner.framePacing.traceEnabled) && !strongSelf.sessionMenu && !strongSelf.menuOpening;
      // The upstream input scanner already signals hotplug. Avoid taking the
      // host/input locks every 500 ms when no controller/configuration changed.
      const BOOL controllersChanged = strongSelf.lastControllerGeneration != owner.controllerGeneration;
      const BOOL refreshInput=owner.framePacing.activeProfile==0 || controllersChanged;
      if(refreshInput)strongSelf.lastControllerGeneration=owner.controllerGeneration;
      // Serialize status checks with pause/restart/stop. A false running flag
      // during Core::Shutdown must never detach the surface from the main timer.
      dispatch_async(strongSelf->_runtimeQueue, ^{
        if (strongSelf.stopInProgress || strongSelf.dolphinController != owner) {
          dispatch_async(dispatch_get_main_queue(), ^{
            if (strongSelf.dolphinController == owner) strongSelf.monitorPollInProgress = NO;
          });
          return;
        }
        if (neostation_dolphin_is_running() == 0) {
          [strongSelf stopRuntimeWithReason:@"core_stopped"];
          return;
        }
        [strongSelf publishAchievementState];
        const double inputStart=CACurrentMediaTime();
        const int32_t layout = refreshInput ? neostation_dolphin_refresh_controllers() : 0;
        const double inputMs=refreshInput ? (CACurrentMediaTime()-inputStart)*1000 : 0;
        __block NSDictionary* performance = nil;
        if (samplePerformance) {
          @autoreleasepool {
            char* json = neostation_dolphin_performance_snapshot();
            if (json) {
              NSData* data = [NSData dataWithBytes:json length:strlen(json)];
              free(json);
              id value = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
              if ([value isKindOfClass:NSDictionary.class]) performance = value;
            }
          }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
          if (strongSelf.dolphinController != owner) return;
          strongSelf.monitorPollInProgress = NO;
          if (strongSelf.stopInProgress) return;
          if (strongSelf.wiimmfiSession && performance) {
            const double speed = [performance[@"speedPercent"] respondsToSelector:@selector(doubleValue)] ? [performance[@"speedPercent"] doubleValue] : NAN;
            NSString* observed = std::isfinite(speed) ? [NSString stringWithFormat:@"%.0f%%", speed] : @"?";
            // Steps the Core observed in the game's own traffic, then speed.
            strongSelf.wiimmfiSpeedLabel.text = [NSString stringWithFormat:@"Wiimmfi · %@ · %@%@",
                DOLWiimmfiStageLine(strongSelf.menuLabels), observed,
                std::isfinite(speed) && speed < 98 ? [@" · " stringByAppendingString:(strongSelf.menuLabels[@"wiimmfiSlow"] ?: @"Slow emulation")] : @""];
          }
          if (layout && strongSelf.wiiSession) {
            [owner.touchOverlay updateExtension:layout == 2 ? @"Classic" : @"Nunchuk"];
            // Legacy pacing polls every 500 ms. Only the controller-change
            // refresh needs requalification; ordinary polls must not truncate
            // a just-started shake or perform another settings snapshot.
            if (controllersChanged) [owner.touchOverlay refreshPhoneShakeRouting];
          }
          if(performance && !strongSelf.sessionMenu && !strongSelf.menuOpening)
            [owner.framePacing appendPerformance:performance inputMs:inputMs refreshed:refreshInput];
          if (performance && owner.showingPerformance && owner.performanceGeneration == performanceGeneration &&
              !strongSelf.sessionMenu && !strongSelf.menuOpening) {
            // Build 442: the overlay also shows the worst sampled frame, the
            // thermal state and the memory footprint of this session.
            NSMutableDictionary* enriched = [performance mutableCopy];
            [enriched addEntriesFromDictionary:[owner.framePacing frameTimeSummary]];
            enriched[@"thermalState"] = @(NSProcessInfo.processInfo.thermalState);
            enriched[@"memoryFootprintMB"] = owner.framePacing.summary[@"memoryFootprintMB"] ?: @0;
            [owner.performanceOverlay appendSnapshot:enriched];
          }
        });
      });
    });
    dispatch_resume(timer);
    [self startFrameSampler];
  });
}

// Build 442: 10 Hz sub-sample of the core's last frame time while the trace or
// the overlay is on. Reads upstream atomics only (no lock, no GPU readback);
// paused and repeated values are skipped so a stall is counted once.
- (void)startFrameSampler {
  dispatch_source_t previous = self.frameSampler;
  if (previous) dispatch_source_cancel(previous);
  dispatch_source_t sampler = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _runtimeQueue);
  self.frameSampler = sampler;
  dispatch_source_set_timer(sampler, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)),
                            (uint64_t)(0.1 * NSEC_PER_SEC), (uint64_t)(0.02 * NSEC_PER_SEC));
  __weak DolphinInternalBridgePlugin* weakSelf = self;
  __block double previousFrameMs = -1;
  dispatch_source_set_event_handler(sampler, ^{
    DolphinInternalBridgePlugin* strongSelf = weakSelf;
    if (!strongSelf || strongSelf.stopInProgress || strongSelf.launchInProgress) return;
    DOLDolphinViewController* owner = strongSelf.dolphinController;
    if (!owner) return;
    DolphinFramePacing* pacing = owner.framePacing;
    if (!pacing || !(pacing.traceEnabled || owner.showingPerformance)) return;
    @autoreleasepool {
      char* json = neostation_dolphin_performance_snapshot();
      if (!json) return;
      NSData* data = [NSData dataWithBytes:json length:strlen(json)];
      free(json);
      id value = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
      if (![value isKindOfClass:NSDictionary.class]) return;
      id last = value[@"lastFrameTimeMs"], fps = value[@"fps"];
      if (![last isKindOfClass:NSNumber.class] || ![fps isKindOfClass:NSNumber.class]) return;
      const double frameMs = [last doubleValue];
      // A paused core repeats its last frame; FPS decays to zero there.
      if ([fps doubleValue] <= 0 || frameMs == previousFrameMs) return;
      previousFrameMs = frameMs;
      [pacing recordFrameTimeMs:frameMs];
    }
  });
  dispatch_resume(sampler);
}

- (void)stopFrameSampler {
  dispatch_source_t sampler = self.frameSampler;
  self.frameSampler = nil;
  if (sampler) dispatch_source_cancel(sampler);
}

- (void)stopRuntimeWithReason:(NSString*)reason {
  NSString* saveToken = self.saveSessionToken;
  self.saveSessionToken = nil;
  [self prepareSessionForStop];
  NSString* logPath = self.activeLogPath ?: @"";
  DOLAppendJSONLog(logPath, @"session.stop_requested", @"Stopping the Dolphin session.",
                   @{ @"reason" : reason ?: @"unknown" });
  const BOOL savesFlushed = neostation_dolphin_stop(logPath.fileSystemRepresentation) == 1;
  const BOOL displayRestored=DOLRestoreDisplayTrial(self.activeUserDirectory);
  DOLAppendJSONLog(logPath,@"display.trial_restored",@"Restored only temporary display keys; kept other settings and cheats.",@{@"success":@(displayRestored)});
  [self.helperSession close];
  self.helperSession = nil;
  [self endAchievementSession];
  [self cleanupSharedResourcesAndUI];
  [DOLSkinOverlay clearImageCache];
  [NSURLCache.sharedURLCache removeAllCachedResponses];
  malloc_zone_pressure_relief(NULL, 0);
  @synchronized(self) { self.launchInProgress = NO; }
  if (saveToken.length > 0 && savesFlushed) {
    // Core shutdown/joins and resource cleanup above have completed. A mere
    // pause, menu dismissal or app background event must NEVER trigger upload.
    dispatch_async(dispatch_get_main_queue(), ^{
      [self.channel invokeMethod:@"saveSessionStopped" arguments:@{
        @"token": saveToken, @"reason": reason ?: @"unknown", @"savesFlushed": @YES
      }];
    });
  }
}

- (void)prepareSessionForStop {
  self.achievementPresentationSession = 0;
  DOLSetAchievementPresenter(nullptr, 0);
  // The runtime queue waits only for this short UI operation, before entering
  // any core shutdown locks. Keep the game and its Metal layer attached until
  // the real emulation thread has joined.
  dispatch_block_t prepare = ^{
    self.stopInProgress = YES;
    self.menuOpening = YES;
    [self stopFrameSampler];
    // The Metal view returns to the iPhone before the core shuts down and the
    // controller is dismissed; the host detaches from the external-display
    // coordinator here (the window stays for the menu or the next game).
    [self.dolphinController.externalDisplay stop];
    self.dolphinController.externalDisplay = nil;
    [self.dolphinController.framePacing stop];
    if (self.runningTimer) {
      dispatch_source_cancel(self.runningTimer);
      self.runningTimer = nil;
    }
    self.sessionMenu.view.userInteractionEnabled = NO;
    if (self.recorder.active && !self.recordingOperation)
      [self finishRecordingForOwner:self.dolphinController completion:nil];
    self.dolphinController.menuHandler = nil;
    self.dolphinController.closeHandler = nil;
    [self.dolphinController suspendTouchInput];
    self.dolphinController.showingPerformance = NO;
    self.dolphinController.performanceOverlay.hidden = YES;
    [self.dolphinController.performanceOverlay reset];
  };
  if (NSThread.isMainThread) prepare();
  else dispatch_sync(dispatch_get_main_queue(), prepare);
}

- (void)cleanupSharedResourcesAndUI {
  NSCAssert(!NSThread.isMainThread, @"Session cleanup must wait off the UIKit thread");
  dispatch_semaphore_t dismissed = dispatch_semaphore_create(0);
  dispatch_async(dispatch_get_main_queue(), ^{
    if (self.runningTimer != nil) {
      dispatch_source_cancel(self.runningTimer);
      self.runningTimer = nil;
    }
    [self stopFrameSampler];
    if (self.wiimmfiNetworkMonitor) nw_path_monitor_cancel(self.wiimmfiNetworkMonitor);
    self.wiimmfiNetworkMonitor = nil;
    self.wiimmfiSession = NO;
    self.wiimmfiOfflineNotice = NO;
    self.wiimmfiOfflineRefusals = 0;
    self.wiimmfiOfflineShownAt = 0;
    [self.wiimmfiSpeedLabel removeFromSuperview];
    self.wiimmfiSpeedLabel = nil;
    DOLDolphinViewController* controller = self.dolphinController;
    [controller.externalDisplay stop];
    controller.externalDisplay = nil;
    self.dolphinController = nil;
    self.sessionMenu = nil;
    self.menuOpening = NO;
    self.monitorPollInProgress = NO;
    if (controller != nil) {
      controller.closeHandler = nil;
      controller.menuHandler = nil;
    }
    if (self.audioPolicyCaptured) {
      // Restore the policy used before Dolphin, instead of deactivating the
      // whole application's audio session while the frontend is still active.
      AVAudioSession* audio = AVAudioSession.sharedInstance;
      NSError* error = nil;
      [audio setCategory:self.previousAudioCategory
                    mode:self.previousAudioMode
                 options:self.previousAudioOptions
                   error:&error];
      if (error == nil && UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
        [audio setActive:YES error:&error];
      }
      DOLAppendJSONLog(self.activeLogPath ?: @"",
                       error == nil ? @"audio.policy_restored" : @"audio.restore_warning",
                       error.localizedDescription ?: @"Pre-Dolphin audio policy restored.", nil);
      self.audioPolicyCaptured = NO;
      self.previousAudioCategory = nil;
      self.previousAudioMode = nil;
    }
    DOLDismissSessionController(controller, ^{
      DOLOrientationSetGameMask(0);
      DOLAppendJSONLog(self.activeLogPath ?: @"", @"session.ui_dismissed",
                       @"Dolphin game and settings fully dismissed after core shutdown.", nil);
      self.activeLogPath = nil;
      self.activeGameTitle = nil;
      self.stopInProgress = NO;
      dispatch_semaphore_signal(dismissed);
    });
  });
  // UIKit dismissal is asynchronous even without animation. Keep the runtime
  // queue occupied until its completion so the next console cannot reuse a
  // presenter or Metal surface that is still being removed.
  dispatch_semaphore_wait(dismissed, DISPATCH_TIME_FOREVER);
}

@end
