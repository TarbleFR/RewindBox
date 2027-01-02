// SPDX-License-Identifier: GPL-2.0-or-later
// In-process Hinoki (Vita3K) PS Vita session host.
// Lazily dlopens Frameworks/HinokiCore.framework/HinokiCore with RTLD_LOCAL.
#import "HinokiInternalBridgePlugin.h"
#import "HinokiCoreABI.h"
#import "HinokiJitBridgePlugin.h"
#import "HinokiSessionMenu.h"
#import "HinokiTouchControls.h"
#import <rewind_translation/RewindTranslation.h>

#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>
#import <GameController/GameController.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <fcntl.h>
#import <mach/mach.h>
#import <malloc/malloc.h>
#import <os/proc.h>
#import <unistd.h>

#include <atomic>
#include <string>
#include <vector>

static NSString* const kHinokiChannel = @"rewindbox/hinoki_internal";
static NSString* const kHinokiFullWidthTransportMarker = @"NEOSTATION_STIKJIT_RPCS3_V1";
static const uint32_t kHinokiPrepareTimeoutMs = 30000;
static const uint32_t kHinokiBootTimeoutMs = 60000;
static const uint32_t kHinokiShutdownTimeoutMs = 15000;

static NSString* HinokiFrameworkPath(void) {
  return [NSBundle.mainBundle.privateFrameworksPath
      stringByAppendingPathComponent:@"HinokiCore.framework/HinokiCore"];
}

static BOOL HinokiFileContains(NSString* path, NSString* marker) {
  NSData* data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
  NSData* needle = [marker dataUsingEncoding:NSUTF8StringEncoding];
  return data.length && needle.length &&
         [data rangeOfData:needle options:0 range:NSMakeRange(0, data.length)].location != NSNotFound;
}

static NSString* HinokiJitTransportProblem(void) {
  static NSString* problem = nil;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    NSBundle* main = NSBundle.mainBundle;
    NSString* app = [main.privateFrameworksPath stringByAppendingPathComponent:@"StikJIT.framework/StikJIT"];
    NSString* helper = [main.builtInPlugInsPath
        stringByAppendingPathComponent:@"HinokiJITHelper.appex/Frameworks/StikJIT.framework/StikJIT"];
    if (![NSFileManager.defaultManager fileExistsAtPath:app]) {
      problem = @"StikJIT.framework is missing from the app";
    } else if (!HinokiFileContains(app, kHinokiFullWidthTransportMarker)) {
      problem = @"the app's StikJIT does not write full 64-bit addresses";
    } else if ([NSFileManager.defaultManager fileExistsAtPath:helper] &&
               !HinokiFileContains(helper, kHinokiFullWidthTransportMarker)) {
      problem = @"HinokiJITHelper carries a StikJIT that does not write full 64-bit addresses";
    }
  });
  return problem;
}

static void HinokiJournal(NSString* path, NSString* stage) {
  if (!path.length) return;
  NSString* line = [NSString stringWithFormat:@"%.3f %@\n",
      NSProcessInfo.processInfo.systemUptime, stage ?: @""];
  const char* bytes = line.UTF8String;
  const int fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
  if (fd < 0) return;
  (void)write(fd, bytes, strlen(bytes));
  fsync(fd);
  close(fd);
}

static NSString* HinokiDiagnosticsLogPath(void) {
  static NSString* logPath = nil;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    NSString* docs = NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (!docs.length) return;
    NSString* dir = [docs stringByAppendingPathComponent:@"Diagnostics/PSVita"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
    logPath = [dir stringByAppendingPathComponent:@"session.log"];
  });
  return logPath;
}

static void HinokiDiagLog(NSString* message) {
  NSString* path = HinokiDiagnosticsLogPath();
  if (!path.length) return;
  NSFileManager* fm = NSFileManager.defaultManager;
  NSDictionary* attrs = [fm attributesOfItemAtPath:path error:nil];
  if (attrs && attrs.fileSize > (512ULL * 1024ULL)) {
    NSString* oldPath = [path stringByAppendingString:@".old"];
    [fm removeItemAtPath:oldPath error:nil];
    [fm moveItemAtPath:path toPath:oldPath error:nil];
  }
  NSString* line = [NSString stringWithFormat:@"%.3f [bridge] %@\n",
      NSProcessInfo.processInfo.systemUptime, message ?: @""];
  const char* bytes = line.UTF8String;
  const int fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
  if (fd < 0) return;
  (void)write(fd, bytes, strlen(bytes));
  fsync(fd);
  close(fd);
}

static NSString* HinokiNormalizeFilePath(NSString* raw) {
  if (!raw.length) return @"";
  if ([raw hasPrefix:@"file://"]) {
    NSURL* url = [NSURL URLWithString:raw];
    if (url && url.path.length) return url.path;
  }
  return raw;
}

static UIViewController* HinokiTopViewController(void) {
  UIWindow* keyWindow = nil;
  for (UIScene* scene in UIApplication.sharedApplication.connectedScenes) {
    if (![scene isKindOfClass:UIWindowScene.class] ||
        scene.activationState != UISceneActivationStateForegroundActive) continue;
    for (UIWindow* window in ((UIWindowScene*)scene).windows) {
      if (window.isKeyWindow) { keyWindow = window; break; }
    }
    if (keyWindow) break;
  }
  UIViewController* vc = keyWindow.rootViewController;
  while (vc.presentedViewController) vc = vc.presentedViewController;
  return vc;
}

static NSSet<NSString*>* HinokiManagedKeys(void) {
  static NSSet<NSString*>* keys;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    keys = [NSSet setWithArray:@[
      @"backend-renderer", @"cpu-backend", @"resolution-multiplier", @"anisotropic-filtering",
      @"audio-volume", @"screen-filter", @"v-sync", @"cpu-opt", @"ngs-enable",
      @"high-accuracy", @"texture-cache", @"stretch-display", @"pstv-mode",
      @"async-pipeline-compilation", @"fps-hack", @"sys-lang"
    ]];
  });
  return keys;
}

// ------------------------------------------------------------------ Metal view

@interface RBHinokiMetalView : UIView
@property(nonatomic, assign) const NeoHinokiAPI* api;
@property(nonatomic, assign) BOOL rearTouchEnabled;
@end

@implementation RBHinokiMetalView

+ (Class)layerClass {
  return CAMetalLayer.class;
}

- (instancetype)initWithFrame:(CGRect)frame {
  self = [super initWithFrame:frame];
  if (self) {
    self.multipleTouchEnabled = YES;
    self.backgroundColor = UIColor.blackColor;
    CAMetalLayer* layer = (CAMetalLayer*)self.layer;
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.contentsScale = UIScreen.mainScreen.nativeScale;
    layer.framebufferOnly = YES;
  }
  return self;
}

- (void)layoutSubviews {
  [super layoutSubviews];
  CAMetalLayer* layer = (CAMetalLayer*)self.layer;
  CGFloat scale = self.window.screen.nativeScale ?: UIScreen.mainScreen.nativeScale;
  layer.contentsScale = scale;
  CGSize px = CGSizeMake(MAX(1.0, self.bounds.size.width * scale),
                         MAX(1.0, self.bounds.size.height * scale));
  layer.drawableSize = px;
  if (self.api && self.api->set_render_layer) {
    char err[128] = {0};
    self.api->set_render_layer((__bridge void*)layer, (uint32_t)px.width,
                               (uint32_t)px.height, err, sizeof(err));
  }
}

- (void)dispatchTouches:(NSSet<UITouch*>*)touches phase:(int)phase {
  if (!self.api || !self.api->inject_touch) return;
  CGSize sz = self.bounds.size;
  if (sz.width <= 0 || sz.height <= 0) return;
  int port = self.rearTouchEnabled ? NEO_HINOKI_TOUCH_PORT_REAR : NEO_HINOKI_TOUCH_PORT_FRONT;
  for (UITouch* touch in touches) {
    CGPoint p = [touch locationInView:self];
    float nx = (float)MIN(1.0, MAX(0.0, p.x / sz.width));
    float ny = (float)MIN(1.0, MAX(0.0, p.y / sz.height));
    uint64_t fid = (uint64_t)(uintptr_t)(__bridge void*)touch;
    self.api->inject_touch(port, phase, fid, nx, ny);
  }
}

- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
  [self dispatchTouches:touches phase:NEO_HINOKI_TOUCH_DOWN];
}
- (void)touchesMoved:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
  [self dispatchTouches:touches phase:NEO_HINOKI_TOUCH_MOVE];
}
- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
  [self dispatchTouches:touches phase:NEO_HINOKI_TOUCH_UP];
}
- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
  [self dispatchTouches:touches phase:NEO_HINOKI_TOUCH_CANCEL];
}

@end

// ------------------------------------------------------------------ Session VC

@interface RBHinokiSessionController : UIViewController <RBHinokiSessionMenuHost>
@property(nonatomic, assign) const NeoHinokiAPI* api;
@property(nonatomic, assign) uint64_t transaction;
@property(nonatomic, copy) NSString* titleId;
@property(nonatomic, copy) NSString* gameTitle;
@property(nonatomic, copy) NSString* storageRoot;
@property(nonatomic, copy) NSString* locale;
@property(nonatomic, copy) NSDictionary<NSString*, NSString*>* texts;
@property(nonatomic, strong) NSMutableDictionary<NSString*, NSString*>* settings;
@property(nonatomic, copy) NSString* overlayLevel;
@property(nonatomic, strong) RBHinokiMetalView* metalView;
@property(nonatomic, strong) RBHinokiTouchControlsView* controlsView;
@property(nonatomic, strong) UILabel* overlayLabel;
@property(nonatomic, strong) NSTimer* overlayTimer;
@property(nonatomic, assign) uint64_t prevFrames;
@property(nonatomic, assign) uint64_t prevNs;
@property(nonatomic, assign) uint64_t liveTelemetryGeneration;
@property(nonatomic, strong) NSTimer* liveTelemetryTimer;
@property(nonatomic, assign) uint64_t lastTelemetryFrames;
@property(nonatomic, assign) uint64_t lastTelemetryNs;
@property(nonatomic, assign) BOOL telemetryFramesInit;
@property(nonatomic, assign) uint32_t touchMask;
@property(nonatomic, assign) uint32_t padMask;
@property(nonatomic, assign) BOOL rearTouch;
@property(nonatomic, assign) BOOL showTouchControls;
@property(nonatomic, assign) BOOL usingInterpreter;
@property(nonatomic, assign) BOOL menuOpen;
@property(nonatomic, strong, nullable) UINavigationController* menuNav;
@property(nonatomic, strong, nullable) RBMenuGamepadTrigger* menuTrigger;
@property(nonatomic, strong, nullable) GCController* boundController;
@property(nonatomic, copy) dispatch_block_t onQuit;
@property(nonatomic, copy) void (^onSettingChanged)(NSString*, NSString*);
@property(nonatomic, copy) void (^onOverlayChanged)(NSString*);
- (void)startLiveTelemetryIfNeeded;
- (void)stopLiveTelemetry;
@end

@implementation RBHinokiSessionController

- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
  return UIInterfaceOrientationMaskLandscape;
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.view.backgroundColor = UIColor.blackColor;

  self.metalView = [[RBHinokiMetalView alloc] initWithFrame:self.view.bounds];
  self.metalView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
  self.metalView.api = self.api;
  [self.view addSubview:self.metalView];

  __weak __typeof__(self) weakSelf = self;
  self.controlsView = [[RBHinokiTouchControlsView alloc]
      initWithFrame:self.view.bounds
        gameKeyHint:self.titleId
          onButtons:^(uint32_t mask) {
            weakSelf.touchMask = mask;
            [weakSelf pushButtons];
          }
             onAxes:^(float lx, float ly, float rx, float ry) {
               if (weakSelf.api && weakSelf.api->set_axes)
                 weakSelf.api->set_axes(lx, ly, rx, ry);
             }
             onMenu:^{ [weakSelf openMenu]; }
        onRearTouch:^(BOOL enabled) {
          weakSelf.rearTouch = enabled;
          weakSelf.metalView.rearTouchEnabled = enabled;
          if (weakSelf.api && weakSelf.api->set_rear_touch)
            weakSelf.api->set_rear_touch(enabled ? 1 : 0);
        }];
  self.controlsView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
  [self.view addSubview:self.controlsView];

  self.overlayLabel = [[UILabel alloc] init];
  self.overlayLabel.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightSemibold];
  self.overlayLabel.textColor = UIColor.whiteColor;
  self.overlayLabel.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
  self.overlayLabel.textAlignment = NSTextAlignmentCenter;
  self.overlayLabel.layer.cornerRadius = 6;
  self.overlayLabel.layer.masksToBounds = YES;
  self.overlayLabel.userInteractionEnabled = NO;
  self.overlayLabel.hidden = [self.overlayLevel isEqualToString:@"off"];
  [self.view addSubview:self.overlayLabel];

  [self configureControllers];
  [self startOverlayTimer];
}

- (void)viewDidLayoutSubviews {
  [super viewDidLayoutSubviews];
  self.overlayLabel.frame = CGRectMake(CGRectGetMidX(self.view.bounds) - 120,
                                       self.view.safeAreaInsets.top + 50, 240, 22);
}

- (void)pushButtons {
  if (self.api && self.api->set_buttons)
    self.api->set_buttons(self.touchMask | self.padMask);
}

- (void)configureControllers {
  NSNotificationCenter* nc = NSNotificationCenter.defaultCenter;
  [nc addObserver:self selector:@selector(controllerChanged:) name:GCControllerDidConnectNotification object:nil];
  [nc addObserver:self selector:@selector(controllerChanged:) name:GCControllerDidDisconnectNotification object:nil];
  __weak __typeof__(self) weakSelf = self;
  self.menuTrigger = [RBMenuGamepadTrigger watchWithIsMenuOpen:^BOOL {
    __strong __typeof__(weakSelf) s = weakSelf;
    return !s || s.menuOpen || s.presentedViewController != nil;
  } onOpenMenu:^{
    [weakSelf openMenu];
  }];
  [self attachCurrentController];
}

- (void)controllerChanged:(NSNotification*)note {
  [self attachCurrentController];
}

- (void)attachCurrentController {
  if (self.boundController && self.boundController.extendedGamepad) {
    self.boundController.extendedGamepad.valueChangedHandler = nil;
  }
  GCController* ctrl = GCController.controllers.firstObject;
  self.boundController = ctrl;
  [self.controlsView setPhysicalControllerConnected:(ctrl != nil)];
  if (!ctrl || !ctrl.extendedGamepad) return;
  __weak __typeof__(self) weakSelf = self;
  ctrl.extendedGamepad.valueChangedHandler = ^(GCExtendedGamepad* pad, GCControllerElement* elem) {
    __strong __typeof__(weakSelf) s = weakSelf;
    if (!s || s.menuOpen || s.presentedViewController != nil) {
      if (s && s.padMask != 0) {
        s.padMask = 0;
        [s pushButtons];
        if (s.api && s.api->set_axes) s.api->set_axes(0, 0, 0, 0);
      }
      return;
    }
    if (RBMenuGamepadShortcutMatchesPad(pad)) {
      s.padMask = 0;
      [s pushButtons];
      if (s.api && s.api->set_axes) s.api->set_axes(0, 0, 0, 0);
      return;
    }
    uint32_t m = 0;
    if (pad.buttonA.pressed) m |= NEO_HINOKI_BTN_CROSS;
    if (pad.buttonB.pressed) m |= NEO_HINOKI_BTN_CIRCLE;
    if (pad.buttonX.pressed) m |= NEO_HINOKI_BTN_SQUARE;
    if (pad.buttonY.pressed) m |= NEO_HINOKI_BTN_TRIANGLE;
    if (pad.dpad.up.pressed) m |= NEO_HINOKI_BTN_UP;
    if (pad.dpad.down.pressed) m |= NEO_HINOKI_BTN_DOWN;
    if (pad.dpad.left.pressed) m |= NEO_HINOKI_BTN_LEFT;
    if (pad.dpad.right.pressed) m |= NEO_HINOKI_BTN_RIGHT;
    if (pad.leftShoulder.pressed) m |= NEO_HINOKI_BTN_L1;
    if (pad.rightShoulder.pressed) m |= NEO_HINOKI_BTN_R1;
    if (pad.leftThumbstickButton.pressed) m |= NEO_HINOKI_BTN_L3;
    if (pad.rightThumbstickButton.pressed) m |= NEO_HINOKI_BTN_R3;
    if (pad.buttonMenu.pressed) m |= NEO_HINOKI_BTN_START;
    if (pad.buttonOptions.pressed) m |= NEO_HINOKI_BTN_SELECT;
    s.padMask = m;
    [s pushButtons];
    if (s.api && s.api->set_axes) {
      s.api->set_axes(pad.leftThumbstick.xAxis.value,
                      -pad.leftThumbstick.yAxis.value,
                      pad.rightThumbstick.xAxis.value,
                      -pad.rightThumbstick.yAxis.value);
    }
  };
}

- (void)startOverlayTimer {
  [self.overlayTimer invalidate];
  self.prevFrames = 0;
  self.prevNs = 0;
  __weak __typeof__(self) weakSelf = self;
  self.overlayTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer* t) {
    RBHinokiSessionController* s = weakSelf;
    if (!s || !s.api || !s.api->get_stats || [s.overlayLevel isEqualToString:@"off"]) {
      s.overlayLabel.hidden = YES;
      return;
    }
    NeoHinokiStats stats = {0};
    stats.size = sizeof(stats);
    if (!s.api->get_stats(&stats)) return;
    if (s.prevNs > 0 && stats.sample_ns > s.prevNs && stats.guest_frames >= s.prevFrames) {
      double dt = (double)(stats.sample_ns - s.prevNs) / 1e9;
      double fps = (double)(stats.guest_frames - s.prevFrames) / dt;
      NSString* cpuTag = s.usingInterpreter ? @"  •  Interp" : @"";
      if ([s.overlayLevel isEqualToString:@"detailed"]) {
        uint64_t availMB = os_proc_available_memory() / (1024 * 1024);
        s.overlayLabel.text = [NSString stringWithFormat:@"%.1f FPS%@  •  %llu MB free", fps, cpuTag, (unsigned long long)availMB];
      } else {
        s.overlayLabel.text = [NSString stringWithFormat:@"%.1f FPS%@", fps, cpuTag];
      }
      s.overlayLabel.hidden = NO;
    }
    s.prevFrames = stats.guest_frames;
    s.prevNs = stats.sample_ns;
  }];
}

- (void)startLiveTelemetryIfNeeded {
  if (self.liveTelemetryGeneration != 0) return;
  NSString* rawBackend = [self.settings[@"backend-renderer"] isKindOfClass:NSString.class]
      ? self.settings[@"backend-renderer"]
      : @"Metal";
  NSString* backend = [[rawBackend lowercaseString] isEqualToString:@"vulkan"] ? @"vulkan" : @"metal";
  NSString* tid = self.titleId.length ? self.titleId : @"psvita";
  self.liveTelemetryGeneration = RBLiveTelemetryBeginSession(
      @"psvita",
      backend,
      tid,
      tid,
      @"PSVita/PSVita-telemetry.jsonl",
      @"fps,guest_frames_delta,thermal,memory_footprint_mb");
  self.telemetryFramesInit = NO;
  self.lastTelemetryFrames = 0;
  self.lastTelemetryNs = 0;
  __weak __typeof__(self) weakSelf = self;
  self.liveTelemetryTimer = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(NSTimer* t) {
    [weakSelf sampleLiveTelemetry];
  }];
  [NSRunLoop.mainRunLoop addTimer:self.liveTelemetryTimer forMode:NSRunLoopCommonModes];
}

- (void)sampleLiveTelemetry {
  if (self.liveTelemetryGeneration == 0 || !RBLiveTelemetryIsCaptureActive(@"psvita")) return;
  if (!self.api || !self.api->get_stats) return;
  NeoHinokiStats stats = {0};
  stats.size = sizeof(stats);
  if (!self.api->get_stats(&stats)) return;

  NSString* rawBackend = [self.settings[@"backend-renderer"] isKindOfClass:NSString.class]
      ? self.settings[@"backend-renderer"]
      : @"Metal";
  NSString* backend = [[rawBackend lowercaseString] isEqualToString:@"vulkan"] ? @"vulkan" : @"metal";

  NSMutableDictionary<NSString*, id>* payload = [NSMutableDictionary dictionary];
  if (self.telemetryFramesInit && stats.sample_ns > self.lastTelemetryNs) {
    const uint64_t deltaFrames = stats.guest_frames >= self.lastTelemetryFrames
        ? (stats.guest_frames - self.lastTelemetryFrames)
        : stats.guest_frames;
    const uint64_t deltaNs = stats.sample_ns - self.lastTelemetryNs;
    payload[@"guest_frames_delta"] = @((unsigned long long)deltaFrames);
    if (deltaNs > 0) {
      const double fps = (double)deltaFrames * 1e9 / (double)deltaNs;
      payload[@"fps"] = @(round(fps * 100.0) / 100.0);
    }
  }
  self.lastTelemetryFrames = stats.guest_frames;
  self.lastTelemetryNs = stats.sample_ns;
  self.telemetryFramesInit = YES;

  task_vm_info_data_t vmInfo = {0};
  mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
  double footprintMB = 0.0;
  if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmInfo, &count) == KERN_SUCCESS) {
    footprintMB = (double)vmInfo.phys_footprint / (1024.0 * 1024.0);
  }
  const double availMB = (double)os_proc_available_memory() / (1024.0 * 1024.0);
  payload[@"title_id"] = self.titleId.length ? self.titleId : @"psvita";
  payload[@"backend"] = backend;
  payload[@"cpu_backend"] = self.usingInterpreter ? @"interpreter" : @"jit";
  payload[@"phys_footprint_mb"] = @(round(footprintMB * 10.0) / 10.0);
  payload[@"available_mem_mb"] = @(round(availMB * 10.0) / 10.0);
  payload[@"thermal_state"] = @(NSProcessInfo.processInfo.thermalState);
  payload[@"low_power"] = @(NSProcessInfo.processInfo.isLowPowerModeEnabled);

  if ([NSJSONSerialization isValidJSONObject:payload]) {
    NSData* data = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    if (data.length > 0) {
      NSString* jsonStr = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
      if (jsonStr.length > 0) {
        RBLiveTelemetryEmitEvent(self.liveTelemetryGeneration, @"telemetry_window", jsonStr, @"");
      }
    }
  }
}

- (void)stopLiveTelemetry {
  [self.liveTelemetryTimer invalidate];
  self.liveTelemetryTimer = nil;
  const uint64_t gen = self.liveTelemetryGeneration;
  self.liveTelemetryGeneration = 0;
  if (gen != 0) {
    RBLiveTelemetryEndSession(gen);
  }
}

- (void)openMenu {
  if (self.menuOpen || self.presentedViewController) return;
  self.menuOpen = YES;
  if (self.api && self.api->set_paused) self.api->set_paused(1);
  self.touchMask = 0;
  self.padMask = 0;
  [self pushButtons];
  if (self.api && self.api->set_axes) self.api->set_axes(0, 0, 0, 0);

  RBHinokiSessionMenuController* menu = [[RBHinokiSessionMenuController alloc]
        initWithTitle:self.gameTitle
              titleId:self.titleId
          storageRoot:self.storageRoot
               locale:self.locale
                texts:self.texts
      currentSettings:self.settings
       currentOverlay:self.overlayLevel
            rearTouch:self.rearTouch
    showTouchControls:self.showTouchControls
                 host:self];
  UINavigationController* nav = [[UINavigationController alloc] initWithRootViewController:menu];
  nav.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
  nav.modalPresentationStyle = UIModalPresentationFormSheet;
  nav.presentationController.delegate = menu;
  self.menuNav = nav;

  __weak __typeof__(self) weakSelf = self;
  __weak UINavigationController* weakNav = nav;
  [self presentViewController:nav animated:YES completion:nil];
  [RBMenuGamepadNavigator attachToMenuRoot:nav onRequestClose:^{
    __strong __typeof__(weakSelf) s = weakSelf;
    UINavigationController* n = weakNav;
    if (!s) return;
    if (n && n.presentingViewController) {
      [n dismissViewControllerAnimated:YES completion:^{ [s hinokiMenuResume]; }];
    } else {
      [s hinokiMenuResume];
    }
  }];
}

- (void)detachMenuNavigator {
  [RBMenuGamepadNavigator detachFromMenuRoot:self.menuNav];
  self.menuOpen = NO;
  self.menuNav = nil;
}

- (void)hinokiMenuResume {
  [self detachMenuNavigator];
  if (self.api && self.api->set_paused) self.api->set_paused(0);
}

- (void)hinokiMenuQuit {
  [self detachMenuNavigator];
  [[RBVideoRecordingController sharedController] stopIfActiveForEngine:@"PSVita"];
  if (self.onQuit) self.onQuit();
}

- (void)hinokiMenuSaveStateSlot:(NSInteger)slot {
  [self detachMenuNavigator];
  __weak __typeof__(self) weakSelf = self;
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    __strong __typeof__(weakSelf) s = weakSelf;
    if (!s) return;
    char err[256] = {0};
    int ok = (s.api && s.api->save_state) ? s.api->save_state((int)slot, err, sizeof(err)) : 0;
    HinokiDiagLog([NSString stringWithFormat:@"saveState slot=%ld ok=%d msg=%s",
        (long)slot, ok, err[0] ? err : ""]);
    if (s.api && s.api->set_paused) s.api->set_paused(0);
  });
}

- (void)hinokiMenuLoadStateSlot:(NSInteger)slot {
  [self detachMenuNavigator];
  __weak __typeof__(self) weakSelf = self;
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    __strong __typeof__(weakSelf) s = weakSelf;
    if (!s) return;
    char err[256] = {0};
    int ok = (s.api && s.api->load_state) ? s.api->load_state((int)slot, err, sizeof(err)) : 0;
    HinokiDiagLog([NSString stringWithFormat:@"loadState slot=%ld ok=%d msg=%s",
        (long)slot, ok, err[0] ? err : ""]);
    if (s.api && s.api->set_paused) s.api->set_paused(0);
  });
}

- (void)hinokiMenuSetOverlayLevel:(NSString*)level {
  self.overlayLevel = level;
  self.overlayLabel.hidden = [level isEqualToString:@"off"];
  if (self.onOverlayChanged) self.onOverlayChanged(level);
}

- (void)hinokiMenuSetRearTouch:(BOOL)enabled {
  self.rearTouch = enabled;
  self.metalView.rearTouchEnabled = enabled;
  self.controlsView.rearTouchActive = enabled;
  if (self.api && self.api->set_rear_touch)
    self.api->set_rear_touch(enabled ? 1 : 0);
}

- (void)hinokiMenuSetShowTouchControls:(BOOL)enabled {
  self.showTouchControls = enabled;
  self.controlsView.forceShowControls = enabled;
}

- (void)hinokiMenuSetGameSetting:(NSString*)key value:(NSString*)value {
  if (!key.length || !value) return;
  self.settings[key] = value;
  if (self.onSettingChanged) self.onSettingChanged(key, value);
}

- (void)dealloc {
  [RBMenuGamepadNavigator detachFromMenuRoot:nil];
  [self.menuTrigger invalidate];
  self.menuTrigger = nil;
  if (self.boundController && self.boundController.extendedGamepad) {
    self.boundController.extendedGamepad.valueChangedHandler = nil;
  }
  self.boundController = nil;
  [[RBVideoRecordingController sharedController] stopIfActiveForEngine:@"PSVita"];
  [self stopLiveTelemetry];
  [self.overlayTimer invalidate];
  [NSNotificationCenter.defaultCenter removeObserver:self];
}

@end

// ------------------------------------------------------------------ Plugin

@interface HinokiInternalBridgePlugin ()
@property(nonatomic, strong) FlutterMethodChannel* channel;
@property(nonatomic, strong) dispatch_queue_t sessionQueue;
@property(nonatomic, strong) RBHinokiSessionController* session;
@property(nonatomic, assign) const NeoHinokiAPI* api;
@property(nonatomic, copy) NSString* loadDetail;
@property(nonatomic, copy) NSString* journalPath;
- (void)teardownSession;
@end

static std::atomic<uint64_t> gHinokiTransaction{0};
static __weak HinokiInternalBridgePlugin* gHinokiPlugin = nil;

static void HinokiEventCallback(void* /*context*/, uint64_t transaction,
                                const char* event, const char* message) {
  if (transaction != gHinokiTransaction.load(std::memory_order_acquire)) return;
  NSString* ev = event ? [NSString stringWithUTF8String:event] : @"unknown";
  NSString* msg = message ? [NSString stringWithUTF8String:message] : @"";
  HinokiDiagLog([NSString stringWithFormat:@"event=%@ tx=%llu msg=%@",
      ev, (unsigned long long)transaction, msg]);
  HinokiInternalBridgePlugin* plugin = gHinokiPlugin;
  if (!plugin) return;
  dispatch_async(dispatch_get_main_queue(), ^{
    if (transaction != gHinokiTransaction.load(std::memory_order_acquire)) return;
    [plugin.channel invokeMethod:@"sessionEvent"
                       arguments:@{@"event" : ev, @"message" : msg, @"transaction" : @(transaction)}];
    if ([ev isEqualToString:@"stopped"] || [ev isEqualToString:@"error"]) {
      [plugin teardownSession];
    }
  });
}

@implementation HinokiInternalBridgePlugin

+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar>*)registrar {
  FlutterMethodChannel* channel =
      [FlutterMethodChannel methodChannelWithName:kHinokiChannel
                                  binaryMessenger:[registrar messenger]];
  HinokiInternalBridgePlugin* instance = [[HinokiInternalBridgePlugin alloc] init];
  instance.channel = channel;
  instance.sessionQueue = dispatch_queue_create("com.rewindbox.hinoki.session", DISPATCH_QUEUE_SERIAL);
  gHinokiPlugin = instance;
  [registrar addMethodCallDelegate:instance channel:channel];
  // Dedicated Hinoki JIT helper transaction (channel neostation/hinoki_jit).
  [HinokiJitBridgePlugin registerWithRegistrar:registrar];
}

- (NSDictionary*)availabilityDict {
  NSString* osVer = NSProcessInfo.processInfo.operatingSystemVersionString ?: @"";
  NSString* path = HinokiFrameworkPath();
  if (![NSFileManager.defaultManager fileExistsAtPath:path]) {
    return @{@"state" : @"engineMissing", @"osVersion" : osVer};
  }
  if (!self.api) {
    void* handle = dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
    if (!handle) {
      const char* err = dlerror();
      self.loadDetail = err ? [NSString stringWithUTF8String:err] : @"dlopen failed";
      HinokiDiagLog([NSString stringWithFormat:@"dlopen failed: %@", self.loadDetail]);
      return @{@"state" : @"coreLoadFailed", @"osVersion" : osVer, @"detail" : self.loadDetail};
    }
    auto getter = (NeoHinokiGetAPI)dlsym(handle, "NeoHinoki_GetAPI");
    if (!getter) {
      self.loadDetail = @"NeoHinoki_GetAPI missing";
      HinokiDiagLog(@"dlsym NeoHinoki_GetAPI missing");
      return @{@"state" : @"coreLoadFailed", @"osVersion" : osVer, @"detail" : self.loadDetail};
    }
    const NeoHinokiAPI* api = getter(NEO_HINOKI_ABI_VERSION);
    if (!api || api->version != NEO_HINOKI_ABI_VERSION || api->size < sizeof(NeoHinokiAPI)) {
      HinokiDiagLog(@"abiMismatch loading HinokiCore");
      return @{@"state" : @"abiMismatch", @"osVersion" : osVer};
    }
    self.api = api;
    NSString* loadedRev = api->source_revision
        ? [NSString stringWithUTF8String:api->source_revision]
        : @"";
    HinokiDiagLog([NSString stringWithFormat:@"loaded HinokiCore rev=%@ os=%@", loadedRev, osVer]);
  }
  NSString* rev = self.api->source_revision
      ? [NSString stringWithUTF8String:self.api->source_revision]
      : @"";
  return @{@"state" : @"ready", @"osVersion" : osVer, @"sourceRevision" : rev};
}

- (BOOL)ensurePreparedWithArgs:(NSDictionary*)args
                   transaction:(uint64_t)transaction
                         error:(NSString**)errorOut {
  if (!self.api || !self.api->prepare) {
    if (errorOut) *errorOut = @"HinokiCore not loaded";
    return NO;
  }
  NSString* storage = args[@"storageRoot"] ?: @"";
  NSString* vita = args[@"vitaRoot"] ?: @"";
  NSString* cache = args[@"cacheRoot"] ?: @"";
  NSDictionary* settingsDict = [args[@"settings"] isKindOfClass:NSDictionary.class] ? args[@"settings"] : @{};
  NSSet<NSString*>* allowed = HinokiManagedKeys();
  std::vector<std::pair<std::string, std::string>> pairs;
  for (NSString* key in settingsDict) {
    if (![allowed containsObject:key]) continue;
    id val = settingsDict[key];
    if ([val isKindOfClass:NSString.class]) {
      pairs.emplace_back(key.UTF8String, ((NSString*)val).UTF8String);
    }
  }
  std::vector<NeoHinokiSetting> cSettings;
  cSettings.reserve(pairs.size());
  for (const auto& p : pairs) {
    cSettings.push_back({p.first.c_str(), p.second.c_str()});
  }

  NeoHinokiConfiguration cfg = {0};
  cfg.size = sizeof(cfg);
  cfg.transaction = transaction;
  cfg.storage_root = storage.UTF8String;
  cfg.vita_root = vita.UTF8String;
  cfg.cache_root = cache.UTF8String;
  cfg.resources_root = nullptr;
  cfg.settings = cSettings.empty() ? nullptr : cSettings.data();
  cfg.settings_count = (uint32_t)cSettings.size();
  cfg.event = HinokiEventCallback;
  cfg.context = (__bridge void*)self;

  char err[512] = {0};
  HinokiDiagLog([NSString stringWithFormat:@"prepare begin tx=%llu", (unsigned long long)transaction]);
  if (!self.api->prepare(&cfg, kHinokiPrepareTimeoutMs, err, sizeof(err))) {
    NSString* detail = err[0] ? [NSString stringWithUTF8String:err] : @"prepare failed";
    HinokiDiagLog([NSString stringWithFormat:@"prepare failed: %@", detail]);
    if (errorOut) *errorOut = detail;
    return NO;
  }
  HinokiDiagLog([NSString stringWithFormat:@"prepare ok tx=%llu", (unsigned long long)transaction]);
  return YES;
}

- (void)teardownSession {
  RBHinokiSessionController* vc = self.session;
  self.session = nil;
  [RBMenuGamepadNavigator detachFromMenuRoot:nil];
  [[RBVideoRecordingController sharedController] stopIfActiveForEngine:@"PSVita"];
  if (vc) {
    vc.menuOpen = NO;
    vc.menuNav = nil;
    [vc.menuTrigger invalidate];
    vc.menuTrigger = nil;
    if (vc.boundController && vc.boundController.extendedGamepad) {
      vc.boundController.extendedGamepad.valueChangedHandler = nil;
    }
    vc.boundController = nil;
    [vc stopLiveTelemetry];
    [vc.controlsView resetState];
    [vc dismissViewControllerAnimated:YES completion:nil];
  }
  if (self.api && self.api->release_render_layer) {
    self.api->release_render_layer();
  }
}

- (void)handleMethodCall:(FlutterMethodCall*)call result:(FlutterResult)result {
  NSString* method = call.method;
  NSDictionary* args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};

  if ([method isEqualToString:@"availability"]) {
    result([self availabilityDict]);
    return;
  }

  if ([method isEqualToString:@"jitState"]) {
    [self availabilityDict];
    uint32_t bits = (self.api && self.api->jit_state) ? self.api->jit_state() : 0;
    NSString* transportProblem = HinokiJitTransportProblem();
    result(@{
      @"needsTool" : @((bits & NEO_HINOKI_JIT_NEEDS_TOOL) != 0),
      @"toolAttached" : @((bits & NEO_HINOKI_JIT_TOOL_ATTACHED) != 0),
      @"csDebugged" : @((bits & NEO_HINOKI_JIT_CS_DEBUGGED) != 0),
      @"poolReady" : @((bits & NEO_HINOKI_JIT_POOL_READY) != 0),
      @"requestUnanswered" : @((bits & NEO_HINOKI_JIT_REQUEST_UNANSWERED) != 0),
      @"handshakeActive" : @(HinokiJitHasActiveCoreHandshake()),
      @"transportProblem" : transportProblem ?: NSNull.null,
    });
    return;
  }

  if ([method isEqualToString:@"abortJit"]) {
    HinokiJitAbortTransaction();
    result(nil);
    return;
  }

  if ([method isEqualToString:@"prepareJitPool"]) {
    [self availabilityDict];
    if (!self.api || !self.api->prepare_jit_pool) {
      result(@{@"ok" : @NO, @"error" : @"engineMissing"});
      return;
    }
    dispatch_async(self.sessionQueue, ^{
      const BOOL handshakeActive = HinokiJitHasActiveCoreHandshake();
      if (handshakeActive && !HinokiJitConfirmCoreLoadHandoff()) {
        HinokiJitAbortTransaction();
        dispatch_async(dispatch_get_main_queue(), ^{
          result(@{@"ok" : @NO, @"error" : @"JIT helper handshake probe failed"});
        });
        return;
      }
      char err[256] = {0};
      int ok = self.api->prepare_jit_pool(err, sizeof(err));
      NSString* errStr = err[0] ? [NSString stringWithUTF8String:err] : @"";
      if (ok != 0 && handshakeActive) {
        NSString* detachMsg = nil;
        if (!HinokiJitWaitForDetach(30.0, &detachMsg)) {
          NSLog(@"[Hinoki] JIT helper detach warning: %@", detachMsg ?: @"");
        }
      } else if (ok == 0 && handshakeActive) {
        HinokiJitAbortTransaction();
      }
      dispatch_async(dispatch_get_main_queue(), ^{
        result(@{@"ok" : @(ok != 0), @"error" : errStr});
      });
    });
    return;
  }

  if ([method isEqualToString:@"prepare"]) {
    NSDictionary* avail = [self availabilityDict];
    if (![avail[@"state"] isEqualToString:@"ready"]) {
      result(@{@"ok" : @NO, @"error" : avail[@"state"]});
      return;
    }
    dispatch_async(self.sessionQueue, ^{
      NSString* err = nil;
      BOOL ok = [self ensurePreparedWithArgs:args transaction:gHinokiTransaction.load() error:&err];
      dispatch_async(dispatch_get_main_queue(), ^{
        result(@{@"ok" : @(ok), @"error" : err ?: @""});
      });
    });
    return;
  }

  if ([method isEqualToString:@"firmwareInstalled"]) {
    NSDictionary* avail = [self availabilityDict];
    if (![avail[@"state"] isEqualToString:@"ready"]) {
      result(@{@"installed" : @NO});
      return;
    }
    dispatch_async(self.sessionQueue, ^{
      NSString* err = nil;
      BOOL ok = [self ensurePreparedWithArgs:args transaction:gHinokiTransaction.load() error:&err];
      BOOL inst = ok && self.api->firmware_installed && (self.api->firmware_installed() != 0);
      dispatch_async(dispatch_get_main_queue(), ^{
        result(@{@"installed" : @(inst)});
      });
    });
    return;
  }

  if ([method isEqualToString:@"installedApps"]) {
    NSDictionary* avail = [self availabilityDict];
    if (![avail[@"state"] isEqualToString:@"ready"]) {
      result(@[]);
      return;
    }
    dispatch_async(self.sessionQueue, ^{
      NSString* err = nil;
      if (![self ensurePreparedWithArgs:args transaction:gHinokiTransaction.load() error:&err] ||
          !self.api->installed_apps_json) {
        dispatch_async(dispatch_get_main_queue(), ^{ result(@[]); });
        return;
      }
      std::vector<char> buf(256 * 1024, 0);
      if (!self.api->installed_apps_json(buf.data(), buf.size())) {
        dispatch_async(dispatch_get_main_queue(), ^{ result(@[]); });
        return;
      }
      NSData* data = [NSData dataWithBytes:buf.data() length:strlen(buf.data())];
      id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
      NSArray* list = [parsed isKindOfClass:NSArray.class] ? parsed : @[];
      dispatch_async(dispatch_get_main_queue(), ^{ result(list); });
    });
    return;
  }

  if ([method isEqualToString:@"installContent"]) {
    NSDictionary* avail = [self availabilityDict];
    if (![avail[@"state"] isEqualToString:@"ready"]) {
      result(@{@"ok" : @NO, @"message" : @"HinokiCore is not available"});
      return;
    }
    NSString* path = HinokiNormalizeFilePath(args[@"path"] ?: @"");
    NSString* zrif = args[@"zrif"] ?: @"";
    dispatch_async(self.sessionQueue, ^{
      NSFileManager* fm = NSFileManager.defaultManager;
      if (!path.length || ![fm isReadableFileAtPath:path]) {
        HinokiDiagLog([NSString stringWithFormat:@"installContent unreadable: %@", path]);
        dispatch_async(dispatch_get_main_queue(), ^{
          result(@{@"ok" : @NO, @"message" : @"Selected file is not readable"});
        });
        return;
      }
      NSDictionary* attrs = [fm attributesOfItemAtPath:path error:nil];
      unsigned long long fileSize = attrs ? attrs.fileSize : 0ULL;
      HinokiDiagLog([NSString stringWithFormat:@"installContent begin file=%@ bytes=%llu",
          path.lastPathComponent, fileSize]);
      NSString* err = nil;
      if (![self ensurePreparedWithArgs:args transaction:gHinokiTransaction.load() error:&err] ||
          !self.api->install_content) {
        HinokiDiagLog([NSString stringWithFormat:@"installContent prepare failed: %@", err ?: @"prepare failed"]);
        dispatch_async(dispatch_get_main_queue(), ^{
          result(@{@"ok" : @NO, @"message" : err ?: @"prepare failed"});
        });
        return;
      }
      char msg[512] = {0};
      int ok = self.api->install_content(path.UTF8String, zrif.UTF8String, nullptr, nullptr, msg, sizeof(msg));
      NSString* nsMsg = msg[0] ? [NSString stringWithUTF8String:msg] : @"";
      HinokiDiagLog([NSString stringWithFormat:@"installContent done ok=%d msg=%@", ok, nsMsg]);
      dispatch_async(dispatch_get_main_queue(), ^{
        result(@{@"ok" : @(ok != 0), @"message" : nsMsg});
      });
    });
    return;
  }

  if ([method isEqualToString:@"installZrif"]) {
    NSDictionary* avail = [self availabilityDict];
    if (![avail[@"state"] isEqualToString:@"ready"]) {
      result(@{@"ok" : @NO, @"message" : @"HinokiCore is not available"});
      return;
    }
    NSString* zrif = [args[@"zrif"] isKindOfClass:NSString.class] ? args[@"zrif"] : @"";
    dispatch_async(self.sessionQueue, ^{
      NSString* err = nil;
      if (![self ensurePreparedWithArgs:args transaction:gHinokiTransaction.load() error:&err] ||
          !self.api->install_zrif) {
        HinokiDiagLog([NSString stringWithFormat:@"installZrif prepare failed: %@", err ?: @"prepare failed"]);
        dispatch_async(dispatch_get_main_queue(), ^{
          result(@{@"ok" : @NO, @"message" : err ?: @"prepare failed"});
        });
        return;
      }
      char msg[512] = {0};
      int ok = self.api->install_zrif(zrif.UTF8String, msg, sizeof(msg));
      NSString* nsMsg = msg[0] ? [NSString stringWithUTF8String:msg] : @"";
      HinokiDiagLog([NSString stringWithFormat:@"installZrif done ok=%d msg=%@", ok, nsMsg]);
      dispatch_async(dispatch_get_main_queue(), ^{
        result(@{@"ok" : @(ok != 0), @"message" : nsMsg});
      });
    });
    return;
  }

  if ([method isEqualToString:@"takePreviousLaunchJournal"]) {
    NSString* storage = args[@"storageRoot"] ?: @"";
    NSString* path = [storage stringByAppendingPathComponent:@"launch-journal.txt"];
    NSString* content = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (content) [NSFileManager.defaultManager removeItemAtPath:path error:nil];
    result(content);
    return;
  }

  if ([method isEqualToString:@"stop"]) {
    if (self.api && self.api->request_stop) self.api->request_stop();
    dispatch_async(self.sessionQueue, ^{
      char err[256] = {0};
      if (self.api && self.api->shutdown) self.api->shutdown(kHinokiShutdownTimeoutMs, err, sizeof(err));
      dispatch_async(dispatch_get_main_queue(), ^{
        [self teardownSession];
        result(nil);
      });
    });
    return;
  }

  if ([method isEqualToString:@"launch"]) {
    NSDictionary* avail = [self availabilityDict];
    if (![avail[@"state"] isEqualToString:@"ready"]) {
      result(@{@"ok" : @NO, @"error" : avail[@"state"], @"detail" : avail[@"detail"] ?: @""});
      return;
    }
    NSString* titleId = args[@"titleId"] ?: @"";
    if (!titleId.length) {
      result(@{@"ok" : @NO, @"error" : @"missingTitleId"});
      return;
    }

    uint64_t tx = gHinokiTransaction.fetch_add(1, std::memory_order_acq_rel) + 1;
    self.journalPath = [(args[@"storageRoot"] ?: @"") stringByAppendingPathComponent:@"launch-journal.txt"];
    NSString* launchLine = [NSString stringWithFormat:@"launch tx=%llu title=%@", (unsigned long long)tx, titleId];
    HinokiJournal(self.journalPath, launchLine);
    HinokiDiagLog(launchLine);

    [NSURLCache.sharedURLCache removeAllCachedResponses];
    malloc_zone_pressure_relief(NULL, 0);

    RBHinokiSessionController* vc = [[RBHinokiSessionController alloc] init];
    vc.modalPresentationStyle = UIModalPresentationFullScreen;
    vc.api = self.api;
    vc.transaction = tx;
    vc.titleId = titleId;
    vc.gameTitle = [args[@"title"] isKindOfClass:NSString.class] ? args[@"title"] : titleId;
    vc.storageRoot = [args[@"storageRoot"] isKindOfClass:NSString.class] ? args[@"storageRoot"] : @"";
    vc.locale = [args[@"locale"] isKindOfClass:NSString.class] ? args[@"locale"] : @"en";
    vc.texts = [args[@"texts"] isKindOfClass:NSDictionary.class] ? args[@"texts"] : @{};
    vc.settings = [NSMutableDictionary dictionaryWithDictionary:
        ([args[@"settings"] isKindOfClass:NSDictionary.class] ? args[@"settings"] : @{})];
    vc.overlayLevel = [args[@"overlay"] isKindOfClass:NSString.class] ? args[@"overlay"] : @"off";
    __weak __typeof__(self) weakSelf = self;
    vc.onQuit = ^{
      if (weakSelf.api && weakSelf.api->request_stop) weakSelf.api->request_stop();
      dispatch_async(weakSelf.sessionQueue, ^{
        char err[256] = {0};
        if (weakSelf.api && weakSelf.api->shutdown) weakSelf.api->shutdown(kHinokiShutdownTimeoutMs, err, sizeof(err));
        dispatch_async(dispatch_get_main_queue(), ^{
          [weakSelf teardownSession];
          [weakSelf.channel invokeMethod:@"sessionEvent"
                               arguments:@{@"event" : @"ended", @"reason" : @"user", @"transaction" : @(tx)}];
        });
      });
    };
    vc.onSettingChanged = ^(NSString* key, NSString* value) {
      [weakSelf.channel invokeMethod:@"settingChanged" arguments:@{@"key" : key, @"value" : value}];
    };
    vc.onOverlayChanged = ^(NSString* level) {
      [weakSelf.channel invokeMethod:@"overlayChanged" arguments:@{@"level" : level}];
    };

    self.session = vc;
    UIViewController* top = HinokiTopViewController();
    if (!top) {
      self.session = nil;
      result(@{@"ok" : @NO, @"error" : @"noRootViewController"});
      return;
    }

    [top presentViewController:vc animated:YES completion:^{
      [vc.view layoutIfNeeded];
      CAMetalLayer* layer = (CAMetalLayer*)vc.metalView.layer;
      CGSize px = layer.drawableSize;
      char layerErr[256] = {0};
      self.api->set_render_layer((__bridge void*)layer,
                                 (uint32_t)MAX(1.0, px.width),
                                 (uint32_t)MAX(1.0, px.height),
                                 layerErr, sizeof(layerErr));
      dispatch_async(self.sessionQueue, ^{
        NSString* err = nil;
        if (![self ensurePreparedWithArgs:args transaction:tx error:&err]) {
          dispatch_async(dispatch_get_main_queue(), ^{
            [self teardownSession];
            result(@{@"ok" : @NO, @"error" : @"prepareFailed", @"detail" : err ?: @""});
          });
          return;
        }
        HinokiJournal(self.journalPath, @"prepared");
        HinokiDiagLog(@"prepared");
        char bootErr[512] = {0};
        int booted = self.api->boot_title(titleId.UTF8String, kHinokiBootTimeoutMs, bootErr, sizeof(bootErr));
        NSString* bootDetail = (!booted && bootErr[0])
            ? [NSString stringWithUTF8String:bootErr]
            : @"boot failed";
        dispatch_async(dispatch_get_main_queue(), ^{
          if (!booted) {
            NSString* failLine = [@"bootFailed " stringByAppendingString:bootDetail];
            HinokiJournal(self.journalPath, failLine);
            HinokiDiagLog(failLine);
            [self teardownSession];
            result(@{@"ok" : @NO, @"error" : @"bootFailed", @"detail" : bootDetail});
            return;
          }
          HinokiJournal(self.journalPath, @"booted");
          HinokiDiagLog(@"booted");
          NSString* cpuSetting = [vc.settings[@"cpu-backend"] isKindOfClass:NSString.class]
              ? [vc.settings[@"cpu-backend"] lowercaseString]
              : @"auto";
          uint32_t jitBits = (self.api && self.api->jit_state) ? self.api->jit_state() : 0;
          vc.usingInterpreter = [cpuSetting isEqualToString:@"interpreter"] ||
              (![cpuSetting isEqualToString:@"jit"] && ((jitBits & NEO_HINOKI_JIT_NEEDS_TOOL) != 0));
          [vc startLiveTelemetryIfNeeded];
          result(@{@"ok" : @YES});
        });
      });
    }];
    return;
  }

  result(FlutterMethodNotImplemented);
}

@end
