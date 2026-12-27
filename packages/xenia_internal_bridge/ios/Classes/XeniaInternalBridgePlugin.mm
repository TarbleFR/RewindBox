// SPDX-License-Identifier: BSD-3-Clause
// In-process XeniOS session host (docs/xenios-playlist.md § Native boundary).
//
// Ownership rules:
// - XeniaCore.framework is dlopen'ed lazily, RTLD_LOCAL, only on iOS 26+,
//   never at plugin registration: the app keeps launching on iOS 18-25 and
//   other engines never see Xenia's symbols.
// - One session at a time. Each launch gets a new transaction; events from
//   an older transaction are dropped, so a late callback never closes the
//   next game.
// - UIKit only on main; prepare/boot/shutdown only on the session queue.
#import "XeniaInternalBridgePlugin.h"
#import "XeniaCoreABI.h"
#import "XeniaJitBridgePlugin.h"
#import "XeniaSessionMenu.h"
#import <rewind_translation/RewindTranslation.h>
#import "XeniaTouchControls.h"
#include <cmath>

#import <CoreHaptics/CoreHaptics.h>
#import <Foundation/Foundation.h>
#import <GameController/GameController.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <mach/mach.h>
#include <fcntl.h>
#include <malloc/malloc.h>
#import <os/proc.h>
#include <unistd.h>
#include <atomic>
#include <string>
#include <vector>

static NSString* const kXeniaChannel = @"rewindbox/xenia_internal";
static const uint32_t kXeniaPrepareTimeoutMs = 30000;
static const uint32_t kXeniaBootTimeoutMs = 60000;
static const uint32_t kXeniaShutdownTimeoutMs = 15000;

static void XeniaRelieveHostMemory(const char* stage) {
  task_vm_info_data_t before = {0};
  mach_msg_type_number_t countBefore = TASK_VM_INFO_COUNT;
  const BOOL validBefore =
      task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&before, &countBefore) == KERN_SUCCESS;
  const uint64_t availableBefore = (uint64_t)os_proc_available_memory();
  [NSURLCache.sharedURLCache removeAllCachedResponses];
  const size_t relieved = malloc_zone_pressure_relief(NULL, 0);
  task_vm_info_data_t after = {0};
  mach_msg_type_number_t countAfter = TASK_VM_INFO_COUNT;
  const BOOL validAfter =
      task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&after, &countAfter) == KERN_SUCCESS;
  const uint64_t availableAfter = (uint64_t)os_proc_available_memory();
  NSLog(@"[Xenia] host-memory(%s): valid=%d->%d footprint=%llu->%llu compressed=%llu->%llu available=%llu->%llu malloc_relief=%zu",
        stage ? stage : "", validBefore ? 1 : 0, validAfter ? 1 : 0,
        (unsigned long long)before.phys_footprint, (unsigned long long)after.phys_footprint,
        (unsigned long long)before.compressed, (unsigned long long)after.compressed,
        (unsigned long long)availableBefore, (unsigned long long)availableAfter, relieved);
}
// The Core issues its prepare (x16=1) and detach (x16=0) inside
// Emulator::Setup, which boot waits for: the helper's confirmation follows
// at once. The wait still holds the session queue while the title runs and
// the menu is not offered yet, so it stays short.
static const NSTimeInterval kXeniaDetachTimeout = 30.0;

// Settings keys the Core accepts (mirrors XeniaSettingsService.managedKeys).
static NSSet<NSString*>* XeniaManagedKeys(void) {
  static NSSet<NSString*>* keys;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    keys = [NSSet setWithArray:@[
      @"framerate_limit", @"guest_display_refresh_cap", @"present_letterbox",
      @"use_50Hz_mode", @"async_shader_compilation", @"apu_max_queued_frames",
      @"xma_decoder", @"mount_cache", @"user_language", @"user_country",
      @"widescreen", @"internal_display_resolution",
      // RewindBox's online settings (docs/xenios-playlist.md § Online): the
      // first and last are read by the Core's facade, the room is a cvar.
      @"online_features", @"systemlink_room", @"gamertag", @"hide_ip_address"
    ]];
  });
  return keys;
}

static NSString* XeniaFrameworkPath(void) {
  NSString* frameworks = NSBundle.mainBundle.privateFrameworksPath;
  return [frameworks stringByAppendingPathComponent:@"XeniaCore.framework/XeniaCore"];
}

// Since XeniOS 2.3.5 the Core compiles its shaders with spirv2air and loads no
// Metal Shader Converter (docs/xenios-playlist.md § Shader converter): it needs
// nothing beside XeniaCore.framework, so no other file is checked here.

static BOOL XeniaSupportedOS(void) {
  NSOperatingSystemVersion minimum = {(NSInteger)NEO_XENIA_MINIMUM_IOS_MAJOR, 0, 0};
  return [NSProcessInfo.processInfo isOperatingSystemAtLeastVersion:minimum];
}

// The code region (docs/xenios-playlist.md § Code region): the Core reserves it
// itself when it loads. Its limit is the JIT tool's (the patched StikJIT writes
// full 64-bit addresses, XeniaCore.mm NeoXeniaExecuteRegionLimit), not XeniOS's
// 8 GB, so no host reservation is needed; adopt_code_region only reports it.
// Device runs before that change: 36 to 687 MiB were left below 8 GB, the
// 512 MiB region often found no room and the launch was refused.

// The JIT tool that answers the Core's prepare request must write full 64-bit
// addresses: the Core's code region is no longer kept below 8 GB, and a tool
// that drops high address bits (StikDebug 3.1.x) would prepare, and zero, the
// low alias instead. RewindBox's StikJIT carries this marker only when built
// with build-utils/patch_stikjit_rpcs3.py (16 hex digits per address;
// build-utils/stikjit/source.json transport_marker, required in the IPA by
// validate_stikjit_ipa.py). XeniaJITHelper links the app's StikJIT.framework
// (configure_xenia_ios.py: runpath @executable_path/Frameworks, then
// ../../Frameworks), so both places it could load from are checked.
static NSString* const kXeniaFullWidthTransportMarker = @"NEOSTATION_STIKJIT_RPCS3_V1";

static BOOL XeniaFileContains(NSString* path, NSString* marker) {
  NSData* data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
  NSData* needle = [marker dataUsingEncoding:NSUTF8StringEncoding];
  return data.length && needle.length &&
         [data rangeOfData:needle options:0 range:NSMakeRange(0, data.length)].location != NSNotFound;
}

// nil when every StikJIT binary the helper can load writes full-width
// addresses; otherwise why not. Once per process (the bundle does not change).
static NSString* XeniaJitTransportProblem(void) {
  static NSString* problem;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    NSBundle* main = NSBundle.mainBundle;
    NSString* app = [main.privateFrameworksPath stringByAppendingPathComponent:@"StikJIT.framework/StikJIT"];
    NSString* helper = [main.builtInPlugInsPath
        stringByAppendingPathComponent:@"XeniaJITHelper.appex/Frameworks/StikJIT.framework/StikJIT"];
    if (![NSFileManager.defaultManager fileExistsAtPath:app]) {
      problem = @"StikJIT.framework is missing from the app";
    } else if (!XeniaFileContains(app, kXeniaFullWidthTransportMarker)) {
      problem = @"the app's StikJIT does not write full 64-bit addresses";
    } else if ([NSFileManager.defaultManager fileExistsAtPath:helper] &&
               !XeniaFileContains(helper, kXeniaFullWidthTransportMarker)) {
      problem = @"XeniaJITHelper carries a StikJIT that does not write full 64-bit addresses";
    }
  });
  return problem;
}

// Launch stages, appended and synced to <storage root>/launch-journal.txt as
// they happen: a crash leaves the last stage reached on disk (Xenia's own log
// is written by a background thread and loses its tail), and the next Xbox 360
// launch copies the journal into app.log (XeniaInternalService
// .takePreviousLaunchJournal). Any thread; a few lines per launch.
static void XeniaJournal(NSString* path, NSString* stage) {
  if (!path.length) return;
  NSString* line = [NSString stringWithFormat:@"%.3f %@\n", NSProcessInfo.processInfo.systemUptime, stage];
  const char* bytes = line.UTF8String;
  const int fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
  if (fd < 0) return;
  (void)write(fd, bytes, strlen(bytes));
  fsync(fd);
  close(fd);
}

static UIViewController* XeniaTopViewController(void) {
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

@class RBXeniaSessionController;

@interface XeniaInternalBridgePlugin ()
@property(nonatomic, strong) FlutterMethodChannel* channel;
@property(nonatomic, strong) dispatch_queue_t sessionQueue;
@property(nonatomic, strong) RBXeniaSessionController* session;
@property(nonatomic, assign) const NeoXeniaAPI* api;
@property(nonatomic, copy) NSString* loadDetail;
// Who holds the code region for the one-time prepare: host, own (the Core's
// own reservation) or none. Diagnostics only (jitState).
@property(nonatomic, copy) NSString* codeRegion;
- (void)deliverEvent:(NSString*)event transaction:(uint64_t)transaction message:(NSString*)message;
- (void)requestStopFromMenu;
- (void)setUserPaused:(BOOL)paused;
/// The in-game menu changed a setting: Dart saves it (settingChanged for this
/// game, overlayChanged for every Xbox 360 game).
- (void)reportSettingChanged:(NSString*)key value:(NSString*)value;
- (void)reportOverlayChanged:(NSString*)level;
/// The launch reported success and no teardown runs: the menu, quit and
/// pause act only then (a Quit during the presentation would queue a
/// shutdown before prepare and boot).
- (BOOL)sessionRunning;
@end

static std::atomic<uint64_t> gXeniaTransaction{0};
static __weak XeniaInternalBridgePlugin* gXeniaPlugin;

static void XeniaEventCallback(void* /*context*/, uint64_t transaction,
                               const char* event, const char* message) {
  NSString* name = event ? @(event) : @"unknown";
  NSString* detail = message ? @(message) : @"";
  dispatch_async(dispatch_get_main_queue(), ^{
    [gXeniaPlugin deliverEvent:name transaction:transaction message:detail];
  });
}

// Full-screen host of the Core's render view, RewindBox's Xbox 360 touch
// controls (shared touch-layout layer), the performance overlay, a Menu
// button (RBXeniaSessionMenu: Resume, performance overlay, this game's aspect
// ratio / reported resolution / letterbox, touch controls, Quit) and the
// game-controller relay. No XeniOS launcher, library or onboarding.
@interface RBXeniaSessionController : UIViewController <RBXeniaSessionMenuHost>
@property(nonatomic, weak) XeniaInternalBridgePlugin* owner;
@property(nonatomic, assign) const NeoXeniaAPI* api;
@property(nonatomic, strong) UIView* renderView;
@property(nonatomic, copy) NSString* gameTitle;
@property(nonatomic, copy) NSString* touchGameKey;
@property(nonatomic, copy) NSString* locale;
/// Localized by Dart (XeniaLocale): menu, resume, quit and the in-game menu
/// and overlay texts (XeniaSessionMenu.h).
@property(nonatomic, copy) NSDictionary<NSString*, NSString*>* texts;
/// The effective managed settings of this launch (what the menu shows).
@property(nonatomic, copy) NSDictionary<NSString*, NSString*>* gameSettings;
/// off | simple | detailed (all Xbox 360 games).
@property(nonatomic, copy) NSString* overlayLevel;
@property(nonatomic, assign) BOOL menuOpen;
@property(nonatomic, readonly) BOOL editingTouchControls;
@property(nonatomic, strong, nullable) RBTranslationSessionHandle* translationSession;
/// The Core's rumble of player 1 ("left,right", 0..65535): played on the pad.
- (void)playVibration:(NSString*)speeds;
- (void)startLiveTelemetryIfNeeded;
@end

// One pad of the RewindBox session (XInput bits, sticks Y up, triggers 0..1).
struct XeniaPadState {
  uint32_t buttons = 0;
  float lx = 0, ly = 0, rx = 0, ry = 0, lt = 0, rt = 0;
};

// X_INPUT_GAMEPAD_* (xenia/hid/input.h) of one game controller.
static XeniaPadState XeniaReadPad(GCExtendedGamepad* pad) {
  XeniaPadState state;
  if (pad.dpad.up.pressed) state.buttons |= 0x0001;
  if (pad.dpad.down.pressed) state.buttons |= 0x0002;
  if (pad.dpad.left.pressed) state.buttons |= 0x0004;
  if (pad.dpad.right.pressed) state.buttons |= 0x0008;
  if (pad.buttonMenu.pressed) state.buttons |= 0x0010;  // Start
  if (pad.buttonOptions.pressed) state.buttons |= 0x0020;  // Back
  if (pad.leftThumbstickButton.pressed) state.buttons |= 0x0040;
  if (pad.rightThumbstickButton.pressed) state.buttons |= 0x0080;
  if (pad.leftShoulder.pressed) state.buttons |= 0x0100;
  if (pad.rightShoulder.pressed) state.buttons |= 0x0200;
  if (pad.buttonA.pressed) state.buttons |= 0x1000;
  if (pad.buttonB.pressed) state.buttons |= 0x2000;
  if (pad.buttonX.pressed) state.buttons |= 0x4000;
  if (pad.buttonY.pressed) state.buttons |= 0x8000;
  state.lx = pad.leftThumbstick.xAxis.value;
  state.ly = pad.leftThumbstick.yAxis.value;
  state.rx = pad.rightThumbstick.xAxis.value;
  state.ry = pad.rightThumbstick.yAxis.value;
  state.lt = pad.leftTrigger.value;
  state.rt = pad.rightTrigger.value;
  return state;
}

// The RPCS3 merge policy (RPCS3PadMerge.h): buttons OR, triggers maximum,
// each stick takes the larger deflection.
static XeniaPadState XeniaMergePads(const XeniaPadState& a, const XeniaPadState& b) {
  XeniaPadState merged;
  merged.buttons = a.buttons | b.buttons;
  merged.lt = MAX(a.lt, b.lt);
  merged.rt = MAX(a.rt, b.rt);
  const bool leftA = hypotf(a.lx, a.ly) >= hypotf(b.lx, b.ly);
  merged.lx = leftA ? a.lx : b.lx;
  merged.ly = leftA ? a.ly : b.ly;
  const bool rightA = hypotf(a.rx, a.ry) >= hypotf(b.rx, b.ry);
  merged.rx = rightA ? a.rx : b.rx;
  merged.ry = rightA ? a.ry : b.ry;
  return merged;
}

@implementation RBXeniaSessionController {
  CADisplayLink* _input;
  UIButton* _menuButton;
  RBXeniaPerformanceOverlay* _overlay;
  NSTimer* _overlayTimer;
  RBXeniaTouchControlsView* _touch;
  NeoTouchControllerMonitor* _monitor;
  NeoTouchLayoutEditor* _editor;
  // Rumble of player 1 on the first pad with haptics (CoreHaptics: one
  // looping continuous event whose intensity follows the Core's motors).
  CHHapticEngine* _hapticEngine;
  id<CHHapticAdvancedPatternPlayer> _hapticPlayer;
  GCController* _hapticController;
  BOOL _hapticPlaying;
  uint64_t _liveTelemetryGeneration;
  uint64_t _lastTelemetryGuestFrames;
  uint64_t _lastTelemetrySampleNs;
  BOOL _telemetryFramesInit;
  NSTimer* _liveTelemetryTimer;
  BOOL _menuChordHeld;
}

- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
// A swipe from an edge reaches the game first; a second one opens Home or
// Control Center (XeniOS defers every edge while a game runs).
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures { return UIRectEdgeAll; }

- (NSString*)text:(NSString*)key fallback:(NSString*)fallback {
  NSString* value = self.texts[key];
  return value.length ? value : fallback;
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.view.backgroundColor = UIColor.blackColor;
  if (self.renderView) {
    self.renderView.frame = self.view.bounds;
    self.renderView.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:self.renderView];
  }
  _touch = [[RBXeniaTouchControlsView alloc] initWithLocale:self.locale];
  _touch.frame = self.view.bounds;
  _touch.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
  _touch.gameKey = self.touchGameKey;
  [self.view addSubview:_touch];
  __weak RBXeniaSessionController* weakTrSelf = self;
  self.translationSession = [RBTranslationSessionHandle
      attachWithEngineId:@"xenia"
                  gameId:self.touchGameKey.length ? self.touchGameKey : self.gameTitle
               gameTitle:self.gameTitle
                  locale:self.locale
        overlayContainer:self.view
      renderViewProvider:^UIView* {
        RBXeniaSessionController* strongOwner = weakTrSelf;
        return strongOwner.renderView;
      }
      screenDescriptorsProvider:nil];
  // Above the controls (it takes no touch), top centre, clear of the Menu button.
  _overlay = [[RBXeniaPerformanceOverlay alloc] initWithTexts:self.texts locale:self.locale];
  NSString* resValue = self.gameSettings[@"internal_display_resolution"];
  NSInteger resIndex = [resValue isKindOfClass:NSString.class] && resValue.length ? resValue.integerValue : 8;
  _overlay.resolutionBadge = RBXeniaResolutionLabel(resIndex);
  if (self.api && self.api->jit_state) {
    const uint32_t jState = self.api->jit_state();
    const BOOL jitOk = !(jState & NEO_XENIA_JIT_NEEDS_TOOL) ||
                       (jState & (NEO_XENIA_JIT_CS_DEBUGGED | NEO_XENIA_JIT_TOOL_ATTACHED | NEO_XENIA_JIT_BROKER_PATH));
    _overlay.cpuModeBadge = jitOk ? @"JIT" : @"INT";
  } else {
    _overlay.cpuModeBadge = @"JIT";
  }
  _overlay.translatesAutoresizingMaskIntoConstraints = NO;
  [self.view addSubview:_overlay];
  [NSLayoutConstraint activateConstraints:@[
    [_overlay.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:8],
    [_overlay.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
    [_overlay.widthAnchor constraintEqualToConstant:256],
    [_overlay.heightAnchor constraintEqualToConstant:102],
  ]];
  [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(applicationBecameActive:)
                                             name:UIApplicationDidBecomeActiveNotification
                                           object:nil];
  __weak RBXeniaSessionController* weakSelf = self;
  _monitor = [[NeoTouchControllerMonitor alloc] initWithChangeHandler:^(BOOL) {
    [weakSelf updateTouchVisibility];
  }];
  [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(controllerPreferenceChanged:)
                                             name:NeoTouchControllerPreferenceDidChangeNotification
                                           object:nil];
  [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(controllerDisconnected:)
                                             name:GCControllerDidDisconnectNotification
                                           object:nil];

  _menuButton = [UIButton buttonWithType:UIButtonTypeSystem];
  [_menuButton setImage:[UIImage systemImageNamed:@"line.3.horizontal.circle"]
               forState:UIControlStateNormal];
  _menuButton.tintColor = [UIColor colorWithWhite:1 alpha:0.7];
  _menuButton.accessibilityLabel = [self text:@"menu" fallback:@"Menu"];
  _menuButton.translatesAutoresizingMaskIntoConstraints = NO;
  [_menuButton addTarget:self action:@selector(openMenu) forControlEvents:UIControlEventTouchUpInside];
  [self.view addSubview:_menuButton];
  UILayoutGuide* safe = self.view.safeAreaLayoutGuide;
  [NSLayoutConstraint activateConstraints:@[
    [_menuButton.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
    [_menuButton.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-8],
    [_menuButton.widthAnchor constraintEqualToConstant:44],
    [_menuButton.heightAnchor constraintEqualToConstant:44],
  ]];
  [self updateTouchVisibility];
  [self applyOverlayLevel:self.overlayLevel];
}

- (void)viewDidLayoutSubviews {
  [super viewDidLayoutSubviews];
  [self.translationSession setNeedsLayoutUpdate];
}

- (void)dealloc {
  [_overlayTimer invalidate];
  _overlayTimer = nil;
  [_liveTelemetryTimer invalidate];
  _liveTelemetryTimer = nil;
  if (_liveTelemetryGeneration != 0) {
    RBLiveTelemetryEndSession(_liveTelemetryGeneration);
    _liveTelemetryGeneration = 0;
  }
  [_input invalidate];
  _input = nil;
  [self.translationSession invalidate];
  [NSNotificationCenter.defaultCenter removeObserver:self];
  [_monitor invalidate];
}

- (void)controllerPreferenceChanged:(NSNotification*)notification {
  [self updateTouchVisibility];
}

// The last game controller left mid-game: the menu opens and pauses the
// title instead of letting it run without its player (XeniOS does the same).
- (void)controllerDisconnected:(NSNotification*)notification {
  if (notification.object == _hapticController) [self stopHaptics];
  for (GCController* controller in GCController.controllers) {
    if (controller.extendedGamepad) return;
  }
  [self openMenu];
}

- (void)playVibration:(NSString*)speeds {
  NSArray<NSString*>* parts = [speeds componentsSeparatedByString:@","];
  const float left = parts.count == 2 ? MIN(MAX(parts[0].floatValue / 65535.f, 0.f), 1.f) : 0.f;
  const float right = parts.count == 2 ? MIN(MAX(parts[1].floatValue / 65535.f, 0.f), 1.f) : 0.f;
  const float intensity = MAX(left, right);
  if (intensity <= 0.f || self.menuOpen) {
    [self stopVibration];
    return;
  }
  if (![self prepareHaptics]) return;
  // The left motor is the heavy one, the right one the light buzz.
  const float sharpness = right > left ? 0.3f : -0.3f;
  NSError* error = nil;
  NSArray<CHHapticDynamicParameter*>* parameters = @[
    [[CHHapticDynamicParameter alloc] initWithParameterID:CHHapticDynamicParameterIDHapticIntensityControl
                                                    value:intensity
                                             relativeTime:0],
    [[CHHapticDynamicParameter alloc] initWithParameterID:CHHapticDynamicParameterIDHapticSharpnessControl
                                                    value:sharpness
                                             relativeTime:0],
  ];
  [_hapticPlayer sendParameters:parameters atTime:CHHapticTimeImmediate error:&error];
  if (!_hapticPlaying && [_hapticPlayer startAtTime:CHHapticTimeImmediate error:&error]) _hapticPlaying = YES;
}

- (void)stopVibration {
  if (_hapticPlaying) [_hapticPlayer stopAtTime:CHHapticTimeImmediate error:nil];
  _hapticPlaying = NO;
}

- (BOOL)prepareHaptics {
  GCController* target = nil;
  for (GCController* controller in GCController.controllers) {
    if (controller.extendedGamepad && controller.haptics) {
      target = controller;
      break;
    }
  }
  if (!target) {
    [self stopHaptics];
    return NO;
  }
  if (target == _hapticController && _hapticPlayer) return YES;
  [self stopHaptics];
  CHHapticEngine* engine = [target.haptics createEngineWithLocality:GCHapticsLocalityDefault];
  NSError* error = nil;
  if (!engine || ![engine startAndReturnError:&error]) return NO;
  __weak RBXeniaSessionController* weakSelf = self;
  // Stopped by iOS (background, audio interruption) or reset: rebuilt by the next rumble.
  engine.stoppedHandler = ^(CHHapticEngineStoppedReason) {
    dispatch_async(dispatch_get_main_queue(), ^{
      [weakSelf stopHaptics];
    });
  };
  engine.resetHandler = ^{
    dispatch_async(dispatch_get_main_queue(), ^{
      [weakSelf stopHaptics];
    });
  };
  CHHapticEvent* event = [[CHHapticEvent alloc]
      initWithEventType:CHHapticEventTypeHapticContinuous
             parameters:@[
               [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity
                                                             value:1],
               [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness
                                                             value:0.5],
             ]
           relativeTime:0
               duration:30];
  CHHapticPattern* pattern = [[CHHapticPattern alloc] initWithEvents:@[ event ] parameters:@[] error:&error];
  id<CHHapticAdvancedPatternPlayer> player = pattern ? [engine createAdvancedPlayerWithPattern:pattern
                                                                                          error:&error]
                                                     : nil;
  if (!player) {
    [engine stopWithCompletionHandler:nil];
    return NO;
  }
  player.loopEnabled = YES;
  _hapticEngine = engine;
  _hapticPlayer = player;
  _hapticController = target;
  return YES;
}

- (void)stopHaptics {
  [self stopVibration];
  [_hapticEngine stopWithCompletionHandler:nil];
  _hapticEngine = nil;
  _hapticPlayer = nil;
  _hapticController = nil;
}

- (void)applicationBecameActive:(NSNotification*)notification {
  // The rate of the first sample after the background would span the pause.
  [_overlay resetSamples];
}

// Sampled twice a second while the level is not off; the rate is measured
// between two samples of the Core's guest frame counter (NeoXeniaAPI get_stats).
- (void)applyOverlayLevel:(NSString*)level {
  self.overlayLevel = [RBXeniaOverlayLevels() containsObject:level] ? level : @"off";
  _overlay.level = self.overlayLevel;
  const BOOL sampling = ![self.overlayLevel isEqualToString:@"off"] && self.api && self.api->get_stats;
  if (!sampling) {
    [_overlayTimer invalidate];
    _overlayTimer = nil;
  } else if (!_overlayTimer) {
    __weak RBXeniaSessionController* weakSelf = self;
    _overlayTimer = [NSTimer timerWithTimeInterval:0.5 repeats:YES block:^(NSTimer*) {
      [weakSelf sampleOverlay];
    }];
    [NSRunLoop.mainRunLoop addTimer:_overlayTimer forMode:NSRunLoopCommonModes];
  }
  [self.view bringSubviewToFront:_overlay];
  [self.view bringSubviewToFront:_menuButton];
}

- (void)sampleOverlay {
  const NeoXeniaAPI* api = self.api;
  if (!api || !api->get_stats || self.menuOpen || self.editingTouchControls || !self.owner.sessionRunning) {
    [_overlay resetSamples];
    return;
  }
  NeoXeniaStats stats = {};
  stats.size = sizeof stats;
  if (api->get_stats(&stats)) [_overlay sampleGuestFrames:stats.guest_frames atNanoseconds:stats.sample_ns];
}

- (BOOL)editingTouchControls {
  return _editor != nil;
}

// The rule shared by every engine (NeoTouchControlsShouldHide): hidden under
// a menu, or with a compatible controller while the console's preference
// is on; never while editing. Hiding releases every held control first.
- (void)updateTouchVisibility {
  const BOOL hide = NeoTouchControlsShouldHide(XeniaTouchLayoutKey, _monitor.connected, YES,
                                               self.menuOpen, self.editingTouchControls);
  if (hide && !_touch.hidden) [_touch releaseAllInput];
  _touch.hidden = hide;
  [self.view bringSubviewToFront:_menuButton];
}

- (void)viewDidAppear:(BOOL)animated {
  [super viewDidAppear:animated];
  [self setNeedsUpdateOfScreenEdgesDeferringSystemGestures];
  if (!_input) {
    _input = [CADisplayLink displayLinkWithTarget:self selector:@selector(pollInput)];
    [_input addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
  }
}

- (void)stopInput {
  [RBVideoRecordingController.sharedController stopIfActiveForEngine:@"Xenia"];
  [_overlayTimer invalidate];
  _overlayTimer = nil;
  [_liveTelemetryTimer invalidate];
  _liveTelemetryTimer = nil;
  if (_liveTelemetryGeneration != 0) {
    RBLiveTelemetryEndSession(_liveTelemetryGeneration);
    _liveTelemetryGeneration = 0;
  }
  [_input invalidate];
  _input = nil;
  [_touch releaseAllInput];
  [_monitor invalidate];
  [self stopHaptics];
}

- (void)sendNeutralPad {
  if (!self.api) return;
  self.api->set_buttons(0);
  self.api->set_axes(0, 0, 0, 0, 0, 0);
}

- (void)startLiveTelemetryIfNeeded {
  if (_liveTelemetryGeneration != 0) return;
  NSString* tid = self.touchGameKey.length ? self.touchGameKey : (self.gameTitle.length ? self.gameTitle : @"xenia");
  _liveTelemetryGeneration = RBLiveTelemetryBeginSession(
      @"xenia",
      @"metal",
      tid,
      self.gameTitle ?: tid,
      @"Xenia/Xenia-telemetry.jsonl",
      @"guest_frames_delta,guest_fps,thermal,memory_footprint_mb");
  _telemetryFramesInit = NO;
  _lastTelemetryGuestFrames = 0;
  _lastTelemetrySampleNs = 0;
  __weak RBXeniaSessionController* weakSelf = self;
  _liveTelemetryTimer = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(NSTimer*) {
    [weakSelf sampleLiveTelemetry];
  }];
  [NSRunLoop.mainRunLoop addTimer:_liveTelemetryTimer forMode:NSRunLoopCommonModes];
}

- (void)sampleLiveTelemetry {
  if (_liveTelemetryGeneration == 0 || !RBLiveTelemetryIsCaptureActive(@"xenia")) return;
  const NeoXeniaAPI* api = self.api;
  if (!api || !api->get_stats || !self.owner.sessionRunning) return;

  NeoXeniaStats stats = {};
  stats.size = sizeof stats;
  if (!api->get_stats(&stats)) return;

  NSMutableDictionary<NSString*, id>* payload = [NSMutableDictionary dictionary];
  if (_telemetryFramesInit) {
    const uint64_t deltaFrames = stats.guest_frames >= _lastTelemetryGuestFrames
        ? (stats.guest_frames - _lastTelemetryGuestFrames)
        : stats.guest_frames;
    payload[@"guest_frames_delta"] = @((unsigned long long)deltaFrames);
    if (stats.sample_ns > _lastTelemetrySampleNs) {
      const uint64_t deltaNs = stats.sample_ns - _lastTelemetrySampleNs;
      if (deltaNs > 0) {
        const double fps = (double)deltaFrames * 1e9 / (double)deltaNs;
        payload[@"guest_fps"] = @(round(fps * 100.0) / 100.0);
      }
    }
  }
  _lastTelemetryGuestFrames = stats.guest_frames;
  _lastTelemetrySampleNs = stats.sample_ns;
  _telemetryFramesInit = YES;

  task_vm_info_data_t vmInfo = {0};
  mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
  double footprintMB = 0.0;
  if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmInfo, &count) == KERN_SUCCESS) {
    footprintMB = (double)vmInfo.phys_footprint / (1024.0 * 1024.0);
  }
  const double availMB = (double)os_proc_available_memory() / (1024.0 * 1024.0);
  payload[@"title_id"] = self.touchGameKey.length ? self.touchGameKey : (self.gameTitle ?: @"xenia");
  payload[@"phys_footprint_mb"] = @(round(footprintMB * 10.0) / 10.0);
  payload[@"available_mem_mb"] = @(round(availMB * 10.0) / 10.0);
  payload[@"thermal_state"] = @(NSProcessInfo.processInfo.thermalState);
  payload[@"low_power"] = @(NSProcessInfo.processInfo.isLowPowerModeEnabled);

  if ([NSJSONSerialization isValidJSONObject:payload]) {
    NSData* data = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    NSString* jsonStr = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
    if (jsonStr.length) {
      RBLiveTelemetryEmitEvent(
          _liveTelemetryGeneration,
          @"telemetry_window",
          jsonStr,
          @"gpu_ms,pso_compiles,drawable_wait_ms,shader_jit_ms");
    }
  }
}

// X_INPUT_GAMEPAD_* (xenia/hid/input.h).
- (void)pollInput {
  const NeoXeniaAPI* api = self.api;
  if (!api) return;
  if (self.menuOpen || self.editingTouchControls) {
    // RPCS3's rule: a connected, neutral pad while a menu or the editor covers the game.
    [self sendNeutralPad];
    return;
  }
  XeniaPadState controller;
  // Every connected controller, merged (GCController.current can be nil or
  // another pad than the one in the player's hands).
  BOOL menuChord = NO;
  for (GCController* connected in GCController.controllers) {
    GCExtendedGamepad* pad = connected.extendedGamepad;
    if (!pad) continue;
    if (RBMenuGamepadShortcutMatchesPad(pad)) {
      menuChord = YES;
    }
    controller = XeniaMergePads(controller, XeniaReadPad(pad));
  }
  const BOOL menuEdge = menuChord && !_menuChordHeld;
  _menuChordHeld = menuChord;
  if (menuEdge) {
    [self openMenu];
    return;
  }
  XeniaPadState state = controller;
  if (!_touch.hidden) {
    XeniaPadState touch;
    touch.buttons = _touch.buttons;
    touch.lx = _touch.leftX;
    touch.ly = _touch.leftY;
    touch.rx = _touch.rightX;
    touch.ry = _touch.rightY;
    touch.lt = _touch.leftTrigger;
    touch.rt = _touch.rightTrigger;
    state = XeniaMergePads(controller, touch);
  }
  api->set_buttons(state.buttons);
  api->set_axes(state.lx, state.ly, state.rx, state.ry, state.lt, state.rt);
}

- (void)openMenu {
  if (self.menuOpen || self.editingTouchControls || !self.owner.sessionRunning) return;
  self.menuOpen = YES;
  [self stopVibration];
  [self updateTouchVisibility];
  [self sendNeutralPad];
  [self.owner setUserPaused:YES];
  [self.translationSession setPaused:YES];
  NSMutableDictionary<NSString*, NSString*>* texts = [self.texts mutableCopy] ?: [NSMutableDictionary dictionary];
  texts[@"touchControls"] = NeoTouchLayoutText(@"editTouchControls", self.locale);
  RBXeniaSessionMenu* menu = [[RBXeniaSessionMenu alloc] initWithTitle:self.gameTitle
                                                                 texts:texts
                                                                locale:self.locale
                                                              settings:self.gameSettings ?: @{}
                                                          overlayLevel:self.overlayLevel
                                                                  host:self];
  UINavigationController* navigation = [[UINavigationController alloc] initWithRootViewController:menu];
  navigation.modalPresentationStyle = UIModalPresentationFormSheet;
  navigation.presentationController.delegate = menu;
  [self presentViewController:navigation animated:YES completion:nil];
  __weak RBXeniaSessionController* weakSelf = self;
  __weak UINavigationController* weakNav = navigation;
  [RBMenuGamepadNavigator attachToMenuRoot:navigation onRequestClose:^{
    RBXeniaSessionController* strongSelf = weakSelf;
    UINavigationController* nav = weakNav;
    if (!strongSelf) return;
    if (nav && nav.presentingViewController) {
      [nav dismissViewControllerAnimated:YES completion:^{
        [strongSelf sessionMenuResume];
      }];
    } else {
      [strongSelf sessionMenuResume];
    }
  }];
}

- (void)sessionMenuResume {
  [RBMenuGamepadNavigator detachFromMenuRoot:nil];
  self.menuOpen = NO;
  [_overlay resetSamples];
  [self updateTouchVisibility];
  [self.translationSession setPaused:NO];
  [self.owner setUserPaused:NO];
}

- (nullable UIViewController*)sessionMenuMakeTranslationSettings {
  __weak __typeof__(self) weakSelf = self;
  return [self.translationSession
      makeSettingsViewControllerWithOnDismiss:nil
                             onCloseAndResume:^{
                               __strong __typeof__(self) strongSelf = weakSelf;
                               if (!strongSelf) return;
                               if (strongSelf.presentedViewController) {
                                 [strongSelf dismissViewControllerAnimated:YES completion:^{
                                   [strongSelf sessionMenuResume];
                                 }];
                               } else {
                                 [strongSelf sessionMenuResume];
                               }
                             }];
}

- (nullable NSString*)sessionMenuTranslationSummary {
  NSString* key = self.touchGameKey.length ? self.touchGameKey : self.gameTitle;
  return RBTranslationMenuSummary(key, self.locale);
}

- (void)sessionMenuEditTouchControls {
  [self beginTouchEditing];
}

- (void)sessionMenuQuit {
  [self.owner requestStopFromMenu];
}

- (void)sessionMenuSetOverlayLevel:(NSString*)level {
  [self applyOverlayLevel:level];
  [self.owner reportOverlayChanged:self.overlayLevel];
}

- (void)sessionMenuSetGameSetting:(NSString*)key value:(NSString*)value {
  if (![XeniaManagedKeys() containsObject:key]) return;
  NSMutableDictionary<NSString*, NSString*>* settings = [self.gameSettings mutableCopy] ?: [NSMutableDictionary dictionary];
  settings[key] = value;
  self.gameSettings = settings;
  [self.owner reportSettingChanged:key value:value];
}

// The shared editor over the real controls; the game stays paused and the
// Core receives a neutral pad until it closes (Build 484 contract).
- (void)beginTouchEditing {
  if (_editor) return;
  [_touch releaseAllInput];
  // As ARMSX2: the real controls stay drawn under the editor but receive no touch.
  _touch.userInteractionEnabled = NO;
  _editor = [[NeoTouchLayoutEditor alloc] initWithHost:_touch
                                             layoutKey:XeniaTouchLayoutKey
                                               gameKey:_touch.gameKey
                                                 title:self.gameTitle
                                                locale:self.locale
                                                 store:NeoTouchLayoutStore.sharedStore];
  _editor.controllerConnected = _monitor.connected;
  __weak RBXeniaSessionController* weakSelf = self;
  _editor.finished = ^(BOOL) {
    RBXeniaSessionController* strongSelf = weakSelf;
    if (!strongSelf) return;
    [strongSelf->_touch endEditingOverride];
    strongSelf->_touch.userInteractionEnabled = YES;
    strongSelf->_editor = nil;  // The editor removed itself.
    strongSelf.menuOpen = NO;
    [strongSelf updateTouchVisibility];
    [strongSelf.owner setUserPaused:NO];
  };
  [self updateTouchVisibility];
  [_editor presentOverCanvas];
  [self.view bringSubviewToFront:_editor];
}

- (void)viewWillTransitionToSize:(CGSize)size
       withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
  [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
  // The controls release on their own orientation change; the editor follows it.
  // Also relayout dynamically on foldable transitions (e.g. iPhone Duo 5.4" <-> 7.6").
  __weak __typeof__(self) weakSelf = self;
  [coordinator animateAlongsideTransition:nil completion:^(__unused id<UIViewControllerTransitionCoordinatorContext> ctx) {
    __strong __typeof__(weakSelf) s = weakSelf;
    if (s == nil) return;
    [s.view setNeedsLayout];
    [s.view layoutIfNeeded];
    [s updateTouchVisibility];
    [s.translationSession setNeedsLayoutUpdate];
  }];
}

@end

@implementation XeniaInternalBridgePlugin {
  uint64_t _transaction;
  BOOL _userPaused;
  BOOL _backgroundPaused;
  BOOL _stopping;
  // Set when a title did not shut down within its deadline: the Core may
  // still own its threads and view, so no new session starts in this
  // process (the same rule as MeloNX's quarantine).
  BOOL _quarantined;
  NSString* _endReason;
  // Between presenting the session and the launch result: the result alone
  // reports the outcome, so a Core stop/error event of this window is kept
  // for it instead of being reported a second time as `ended`.
  BOOL _launchPending;
  NSString* _pendingEndReason;
  NSString* _pendingEndDetail;
  // A Core that cannot be used (ABI mismatch, dlopen failure) stays refused
  // for the process: it is not opened again on every call.
  NSString* _loadFailure;
}

- (BOOL)sessionRunning {
  return self.session != nil && !_launchPending && !_stopping;
}

// Every launch that fails ends the JIT transaction Dart opened for it, as
// ARMSX2 does (Armsx2InternalBridgePlugin failTransaction): otherwise the
// helper session stays registered and every later prepareJit is refused
// until RewindBox restarts. A launch still in flight keeps its own.
- (void)failLaunch:(NSDictionary*)report result:(FlutterResult)result {
  if (!_launchPending) XeniaJitAbortTransaction();
  result(report);
}

+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar>*)registrar {
  XeniaInternalBridgePlugin* plugin = [[XeniaInternalBridgePlugin alloc] init];
  plugin.channel = [FlutterMethodChannel methodChannelWithName:kXeniaChannel
                                               binaryMessenger:registrar.messenger];
  plugin.sessionQueue = dispatch_queue_create("rewindbox.xenia.session", DISPATCH_QUEUE_SERIAL);
  gXeniaPlugin = plugin;
  [registrar addMethodCallDelegate:plugin channel:plugin.channel];
  // Dedicated XeniOS JIT helper transaction (channel neostation/xenia_jit),
  // derived from the ARMSX2 helper by tools/xenia/derive_jit_helper.py.
  [XeniaJitBridgePlugin registerWithRegistrar:registrar];
  // Settings › Systems › Xbox 360 opens the touch-controls editor on a
  // non-interactive preview, without a session.
  XeniaTouchControlsRegisterPreview();
  NSNotificationCenter* center = NSNotificationCenter.defaultCenter;
  [center addObserver:plugin selector:@selector(applicationWillResignActive)
                 name:UIApplicationWillResignActiveNotification object:nil];
  [center addObserver:plugin selector:@selector(applicationDidBecomeActive)
                 name:UIApplicationDidBecomeActiveNotification object:nil];
}

- (void)handleMethodCall:(FlutterMethodCall*)call result:(FlutterResult)result {
  if ([call.method isEqualToString:@"availability"]) {
    result([self availability]);
  } else if ([call.method isEqualToString:@"isSessionActive"]) {
    result(@(self.session != nil));
  } else if ([call.method isEqualToString:@"jitState"]) {
    result([self jitState]);
  } else if ([call.method isEqualToString:@"launch"]) {
    [self launch:call.arguments result:result];
  } else if ([call.method isEqualToString:@"abortJit"]) {
    // Dart could not reach `launch` after preparing JIT (docs/xenios-playlist.md § JIT helper).
    if (!self.session) XeniaJitAbortTransaction();
    result(nil);
  } else {
    result(FlutterMethodNotImplemented);
  }
}

- (NSDictionary*)availability {
  NSString* os = NSProcessInfo.processInfo.operatingSystemVersionString ?: @"";
  if (!XeniaSupportedOS()) return @{@"state" : @"requiresIOS26", @"osVersion" : os};
  if (![NSFileManager.defaultManager fileExistsAtPath:XeniaFrameworkPath()]) {
    return @{@"state" : @"engineMissing", @"osVersion" : os};
  }
  if (_loadFailure) {
    return @{@"state" : _loadFailure, @"osVersion" : os, @"detail" : self.loadDetail ?: @""};
  }
  NSMutableDictionary* state = [@{@"state" : @"ready", @"osVersion" : os} mutableCopy];
  if (self.api && self.api->source_revision) state[@"sourceRevision"] = @(self.api->source_revision);
  return state;
}

// What the next launch needs from the JIT helper, decided by the Core itself
// (NeoXeniaAPI jit_state). Loads the Core, which only runs static
// initializers (a PROT_NONE reservation of the code region): no emulator.
- (NSDictionary*)jitState {
  NSString* loadError = [self loadCore];
  if (loadError) return @{@"error" : loadError, @"detail" : self.loadDetail ?: @""};
  const uint32_t state = self.api->jit_state();
  return @{
    @"needsTool" : @((state & NEO_XENIA_JIT_NEEDS_TOOL) != 0),
    @"toolAttached" : @((state & NEO_XENIA_JIT_TOOL_ATTACHED) != 0),
    @"debugged" : @((state & NEO_XENIA_JIT_CS_DEBUGGED) != 0),
    @"brokerPath" : @((state & NEO_XENIA_JIT_BROKER_PATH) != 0),
    @"codeRegionHeld" : @((state & NEO_XENIA_JIT_CODE_REGION_HELD) != 0),
    @"codeRegion" : self.codeRegion ?: @"none",
    @"handshakeActive" : @(XeniaJitHasActiveCoreHandshake()),
    @"transportFullWidth" : @(XeniaJitTransportProblem() == nil),
    @"transportDetail" : XeniaJitTransportProblem() ?: @"",
  };
}

// Loads the Core once per process. RTLD_LOCAL keeps its symbols private;
// the framework is never unloaded (Xenia's globals, JIT mapping and signal
// handlers are process-lifetime, XeniOS jit_memory_ios.cc:100-113).
- (NSString*)loadCore {
  if (self.api) return nil;
  if (_loadFailure) return _loadFailure;
  if (!XeniaSupportedOS()) return @"requiresIOS26";
  NSString* path = XeniaFrameworkPath();
  if (![NSFileManager.defaultManager fileExistsAtPath:path]) return @"engineMissing";
  void* handle = dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
  if (!handle) {
    const char* reason = dlerror();
    self.loadDetail = reason ? @(reason) : @"";
    _loadFailure = @"coreLoadFailed";
    return _loadFailure;
  }
  NeoXeniaGetAPI getAPI = (NeoXeniaGetAPI)dlsym(handle, "NeoXenia_GetAPI");
  const NeoXeniaAPI* api = getAPI ? getAPI(NEO_XENIA_ABI_VERSION) : nullptr;
  if (!api || api->version != NEO_XENIA_ABI_VERSION || api->size < sizeof(NeoXeniaAPI)) {
    // The image stays mapped (its initializers ran); it is never used.
    self.loadDetail = api ? [NSString stringWithFormat:@"ABI %u, bridge %u", api->version,
                                                       NEO_XENIA_ABI_VERSION]
                          : @"NeoXenia_GetAPI missing or refused the bridge ABI";
    _loadFailure = @"abiMismatch";
    return _loadFailure;
  }
  self.api = api;
  // ABI 4, once: whether the reservation the Core's static initializers just
  // made holds (no host reservation is handed over).
  const int region = api->adopt_code_region(nullptr, 0);
  self.codeRegion = region == NEO_XENIA_CODE_REGION_OWN ? @"own" : @"none";
  return nil;
}

- (void)launch:(id)arguments result:(FlutterResult)result {
  if (_quarantined) {
    [self failLaunch:@{@"success" : @NO, @"error" : @"restartRequired"} result:result];
    return;
  }
  if (self.session || _stopping) {
    // failLaunch keeps the transaction of a launch still in flight.
    [self failLaunch:@{@"success" : @NO, @"error" : @"sessionActive"} result:result];
    return;
  }
  NSDictionary* args = [arguments isKindOfClass:NSDictionary.class] ? arguments : @{};
  NSString* gamePath = args[@"gamePath"];
  NSString* storage = args[@"storageRoot"];
  NSString* content = args[@"contentRoot"];
  NSString* cache = args[@"cacheRoot"];
  NSNumber* kind = args[@"contentKind"];
  if (![gamePath isKindOfClass:NSString.class] || ![storage isKindOfClass:NSString.class] ||
      ![content isKindOfClass:NSString.class] || ![cache isKindOfClass:NSString.class] ||
      ![kind isKindOfClass:NSNumber.class]) {
    [self failLaunch:@{@"success" : @NO, @"error" : @"invalidArguments"} result:result];
    return;
  }
  if (![NSFileManager.defaultManager isReadableFileAtPath:gamePath]) {
    [self failLaunch:@{@"success" : @NO, @"error" : @"gameUnreadable"} result:result];
    return;
  }
  XeniaRelieveHostMemory("before_launch");
  NSString* loadError = [self loadCore];
  if (loadError) {
    [self failLaunch:@{@"success" : @NO, @"error" : loadError, @"detail" : self.loadDetail ?: @""}
              result:result];
    return;
  }
  NSDictionary* rawSettings = [args[@"settings"] isKindOfClass:NSDictionary.class] ? args[@"settings"] : @{};
  NSMutableArray<NSString*>* keys = [NSMutableArray array];
  NSMutableArray<NSString*>* values = [NSMutableArray array];
  for (id key in rawSettings) {
    id value = rawSettings[key];
    if (![key isKindOfClass:NSString.class] || ![value isKindOfClass:NSString.class] ||
        ![XeniaManagedKeys() containsObject:key]) continue;
    [keys addObject:key];
    [values addObject:value];
  }
  NSString* title = [args[@"title"] isKindOfClass:NSString.class] ? args[@"title"] : @"";
  const NeoXeniaAPI* api = self.api;
  // Dart read the previous journal before this call; each launch starts afresh.
  NSString* journal = [storage stringByAppendingPathComponent:@"launch-journal.txt"];
  [NSFileManager.defaultManager removeItemAtPath:journal error:nil];
  XeniaJournal(journal, [NSString stringWithFormat:@"launch: codeRegion=%@, jit_state=0x%x",
                                                   self.codeRegion ?: @"none", api->jit_state()]);
  const uint64_t transaction = ++gXeniaTransaction;
  _transaction = transaction;
  _userPaused = NO;
  _backgroundPaused = NO;
  _endReason = nil;
  _pendingEndReason = nil;
  _pendingEndDetail = nil;

  char error[512] = {0};
  UIView* render = (__bridge UIView*)api->create_render_view(error, sizeof error);
  if (!render) {
    [self failLaunch:@{@"success" : @NO, @"error" : @"renderViewFailed", @"detail" : @(error)}
              result:result];
    return;
  }
  RBXeniaSessionController* controller = [[RBXeniaSessionController alloc] init];
  controller.owner = self;
  controller.api = api;
  controller.renderView = render;
  controller.gameTitle = title;
  controller.touchGameKey = [args[@"touchGameKey"] isKindOfClass:NSString.class] ? args[@"touchGameKey"] : nil;
  controller.locale = [args[@"locale"] isKindOfClass:NSString.class] ? args[@"locale"] : @"en";
  controller.texts = [args[@"texts"] isKindOfClass:NSDictionary.class] ? args[@"texts"] : @{};
  controller.gameSettings = [NSDictionary dictionaryWithObjects:values forKeys:keys];
  controller.overlayLevel = [args[@"overlay"] isKindOfClass:NSString.class] ? args[@"overlay"] : @"off";
  controller.modalPresentationStyle = UIModalPresentationFullScreen;
  self.session = controller;
  UIViewController* presenter = XeniaTopViewController();
  if (!presenter) {
    self.session = nil;
    api->release_render_view();
    [self failLaunch:@{@"success" : @NO, @"error" : @"noPresenter"} result:result];
    return;
  }

  XeniaJournal(journal, @"present");
  _launchPending = YES;
  [presenter presentViewController:controller animated:YES completion:^{
    XeniaJournal(journal, @"presented");
    dispatch_async(self.sessionQueue, ^{
      std::vector<std::string> storageKeys, storageValues;
      std::vector<NeoXeniaSetting> settings;
      for (NSUInteger index = 0; index < keys.count; index++) {
        storageKeys.emplace_back(keys[index].UTF8String);
        storageValues.emplace_back(values[index].UTF8String);
      }
      for (size_t index = 0; index < storageKeys.size(); index++) {
        settings.push_back({storageKeys[index].c_str(), storageValues[index].c_str()});
      }
      NeoXeniaConfiguration configuration = {};
      configuration.size = sizeof configuration;
      configuration.transaction = transaction;
      configuration.storage_root = storage.fileSystemRepresentation;
      configuration.content_root = content.fileSystemRepresentation;
      configuration.cache_root = cache.fileSystemRepresentation;
      configuration.settings = settings.data();
      configuration.settings_count = (uint32_t)settings.size();
      configuration.event = XeniaEventCallback;
      configuration.context = nullptr;
      char failure[512] = {0};
      NSString* stage = nil;
      NSString* jitDetail = nil;
      // A helper attached for the Core's handshake must answer the host
      // nonce probe (brk #0xf00d, x16=3) before the Core runs: a tool that
      // set CS_DEBUGGED and left would make the Core's prepare fatal.
      const BOOL handshake = XeniaJitHasActiveCoreHandshake();
      XeniaJournal(journal, handshake ? @"nonce probe" : @"no handshake");
      // While the Core still needs a tool, its prepare request goes to whatever
      // debugger is attached: only RewindBox's own helper (its live handshake,
      // proved by the nonce probe below) on a full-width StikJIT may answer.
      // Dart refuses these cases before any attach; this is the last guard.
      if ((api->jit_state() & NEO_XENIA_JIT_NEEDS_TOOL) && (!handshake || XeniaJitTransportProblem())) {
        stage = @"jitToolUnverified";
        jitDetail = XeniaJitTransportProblem() ?: @"the attached debugger is not RewindBox's XeniOS helper";
      }
      if (!stage && handshake && !XeniaJitConfirmCoreLoadHandoff()) stage = @"jitHandshakeFailed";
      if (!stage) {
        XeniaJournal(journal, @"prepare");
        if (!api->prepare(&configuration, kXeniaPrepareTimeoutMs, failure, sizeof failure)) {
          stage = @"prepareFailed";
        }
      }
      if (!stage) {
        XeniaJournal(journal, @"validate_jit");
        if (!api->validate_jit(failure, sizeof failure)) stage = @"jitUnavailable";
      }
      if (!stage) {
        XeniaJournal(journal, @"boot");
        if (!api->boot(gamePath.fileSystemRepresentation, kind.unsignedIntValue,
                       kXeniaBootTimeoutMs, failure, sizeof failure)) {
          stage = @"bootFailed";
        }
      }
      if (!stage && handshake) {
        // Emulator::Setup ran the Core's one-time prepare (x16=1) and detach
        // (x16=0): the helper must confirm it detached with CS_DEBUGGED kept.
        XeniaJournal(journal, @"booted; waiting for the helper's detach");
        NSString* message = nil;
        if (!XeniaJitWaitForDetach(kXeniaDetachTimeout, &message)) {
          stage = @"jitDetachFailed";
          jitDetail = message;
        }
      }
      // Any failure ends this launch's transaction, the detach failure
      // included (ARMSX2's rule). A debugger the helper left attached then
      // shows as toolAttached without a live handshake, which Dart refuses
      // with restartRequired instead of answering the Core's requests
      // with a closed helper (XeniaJitService.planFor).
      if (stage) XeniaJitAbortTransaction();
      NSString* detail = jitDetail ?: @(failure);
      XeniaJournal(journal, stage ? [NSString stringWithFormat:@"failed: %@ %@", stage, detail] : @"launched");
      dispatch_async(dispatch_get_main_queue(), ^{
        NSString* outcome = stage;
        NSString* outcomeDetail = detail;
        if (!outcome && self->_pendingEndReason) {
          // The title stopped or failed between boot and this result.
          outcome = @"bootFailed";
          outcomeDetail = self->_pendingEndDetail ?: self->_pendingEndReason;
          XeniaJitAbortTransaction();
        }
        self->_launchPending = NO;
        self->_pendingEndReason = nil;
        self->_pendingEndDetail = nil;
        if (outcome) {
          [self teardownWithReason:outcome detail:outcomeDetail notify:NO];
          result(@{@"success" : @NO, @"error" : outcome, @"detail" : outcomeDetail ?: @""});
        } else {
          result(@{@"success" : @YES});
          [self.channel invokeMethod:@"sessionEvent" arguments:@{@"event" : @"launched"}];
          [self applyPause];  // the app may have gone to the background during boot
          [self.session startLiveTelemetryIfNeeded];
        }
      });
    });
  }];
}

- (void)deliverEvent:(NSString*)event transaction:(uint64_t)transaction message:(NSString*)message {
  if (transaction != _transaction || !self.session) return;  // late callback
  if (_launchPending) {
    // Reported once, by the launch result (see _launchPending).
    if ([event isEqualToString:@"stopped"] || [event isEqualToString:@"error"]) {
      _pendingEndReason = event;
      _pendingEndDetail = message;
    }
    return;
  }
  if ([event isEqualToString:@"vibration"]) {
    [self.session playVibration:message];
    return;
  }
  if ([event isEqualToString:@"stopped"] || [event isEqualToString:@"error"]) {
    [self teardownWithReason:([event isEqualToString:@"error"] ? @"error" : @"stopped")
                      detail:message
                      notify:YES];
    return;
  }
  [self.channel invokeMethod:@"sessionEvent" arguments:@{@"event" : event, @"detail" : message ?: @""}];
}

- (void)setUserPaused:(BOOL)paused {
  _userPaused = paused;
  [self applyPause];
}

- (void)applyPause {
  if (self.api && self.sessionRunning) self.api->set_paused(_userPaused || _backgroundPaused);
}

- (void)applicationWillResignActive {
  _backgroundPaused = YES;
  [self applyPause];
}

- (void)applicationDidBecomeActive {
  _backgroundPaused = NO;
  [self applyPause];
}

- (void)requestStopFromMenu {
  if (!self.api || !self.sessionRunning) return;
  self.api->request_stop();
  [self teardownWithReason:@"userQuit" detail:@"" notify:YES];
}

// Fire and forget: Dart persists (XeniaInternalService), the session keeps
// its own copy for the menu.
- (void)reportSettingChanged:(NSString*)key value:(NSString*)value {
  if (key.length == 0 || value.length == 0) return;
  [self.channel invokeMethod:@"settingChanged" arguments:@{@"key" : key, @"value" : value}];
}

- (void)reportOverlayChanged:(NSString*)level {
  if (![RBXeniaOverlayLevels() containsObject:level]) return;
  [self.channel invokeMethod:@"overlayChanged" arguments:@{@"level" : level}];
}

// Stops the title off main, then releases the view and dismisses on main.
// The transaction is retired first so no event of this session reaches the
// next one.
- (void)teardownWithReason:(NSString*)reason detail:(NSString*)detail notify:(BOOL)notify {
  if (_stopping || !self.session) return;
  _stopping = YES;
  _transaction = 0;
  RBXeniaSessionController* controller = self.session;
  [controller stopInput];
  const NeoXeniaAPI* api = self.api;
  dispatch_async(self.sessionQueue, ^{
    char failure[512] = {0};
    const int clean = api ? api->shutdown(kXeniaShutdownTimeoutMs, failure, sizeof failure) : 1;
    NSString* shutdownDetail = @(failure);
    XeniaRelieveHostMemory("after_close");
    dispatch_async(dispatch_get_main_queue(), ^{
      [controller.translationSession invalidate];
      controller.translationSession = nil;
      void (^finish)(void) = ^{
        if (clean == 0) {
          self->_quarantined = YES;
        } else if (api) {
          api->release_render_view();
        }
        self.session = nil;
        self->_stopping = NO;
        if (notify) {
          [self.channel invokeMethod:@"sessionEvent"
                           arguments:@{
                             @"event" : @"ended",
                             @"reason" : reason,
                             @"detail" : detail ?: @"",
                             @"cleanShutdown" : @(clean != 0),
                             @"requiresRestart" : @(clean == 0),
                             @"shutdownDetail" : shutdownDetail,
                           }];
        }
      };
      if (controller.presentingViewController) {
        [controller.presentingViewController dismissViewControllerAnimated:NO completion:finish];
      } else {
        finish();
      }
    });
  });
}

@end
