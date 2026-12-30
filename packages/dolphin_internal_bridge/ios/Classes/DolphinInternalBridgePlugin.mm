#import <external_display/NeoExternalDisplayCoordinator.h>
#import <achievement_translation/RBAchievementTranslation.h>
#import <retro_achievements_session/RBRASession.h>
#import <dlfcn.h>
#include <atomic>
#import "DolphinInternalBridgePlugin.h"
#import "DolphinSessionMenu.h"
#import <rewind_translation/RewindTranslation.h>
#import "DolphinRetroAchievementsAccount.h"
#include "DOLCheatCatalogue.h"
#include <cmath>
#include "NeoUnifiedNativeImport.h"
#import "DolphinFramePacing.h"
#import "DolphinCrashJournal.h"
#import "RBLiveDiagnosticJournal.h"
#include "DOLMetalFXCapabilities.h"
#include "DolphinDisplayTrial.h"
#include "DOLShaderStore.h"
#include "DOLTextureSettings.h"
#import "DolphinPerformanceOverlay.h"
#import "DolphinSessionLifecycle.h"
#include "TouchController/DolphinPhoneShakeRouting.h"
#include "TouchController/DolphinShakeAssignment.h"
#include "TouchController/DolphinControllerProfiles.h"
#include "DolphinPhoneShakePreferences.h"
#import "DolphinExternalDisplay.h"
#import "DolphinRecordingController.h"
#import "DOLTouchLayout.h"
#import "DOLSkinOverlay.h"
#import "DOLOrientationPolicy.h"
#import "DOLSessionChromePolicy.h"
#import "DOLOrientation.h"
#import "DOLNetPlayIcon.h"
#import "DOLNetPlayPreferences.h"
#import "DolphinNetPlaySheet.h"
#import <dolphin_internal_bridge/dolphin_internal_bridge-Swift.h>
#import <GameController/GameController.h>

#import <AVFoundation/AVFoundation.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#import <Security/Security.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <mach/mach.h>
#import <malloc/malloc.h>
#import <os/proc.h>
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
void neostation_dolphin_touch_event(int32_t controller, int32_t input, float value, int32_t axis);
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

static double DOLPluginMemoryFootprintMB(void) {
  task_vm_info_data_t info = {0};
  mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
  if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS)
    return 0.0;
  return (double)info.phys_footprint / (1024.0 * 1024.0);
}

static void DOLRelieveHostMemory(const char* stage) {
  task_vm_info_data_t before = {0};
  mach_msg_type_number_t countBefore = TASK_VM_INFO_COUNT;
  const BOOL validBefore =
      task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&before, &countBefore) == KERN_SUCCESS;
  const uint64_t availableBefore = (uint64_t)os_proc_available_memory();
  [DOLSkinOverlay clearImageCache];
  [NSURLCache.sharedURLCache removeAllCachedResponses];
  const size_t relieved = malloc_zone_pressure_relief(NULL, 0);
  task_vm_info_data_t after = {0};
  mach_msg_type_number_t countAfter = TASK_VM_INFO_COUNT;
  const BOOL validAfter =
      task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&after, &countAfter) == KERN_SUCCESS;
  const uint64_t availableAfter = (uint64_t)os_proc_available_memory();
  NSLog(@"[Dolphin] host-memory(%s): valid=%d->%d footprint=%llu->%llu compressed=%llu->%llu available=%llu->%llu malloc_relief=%zu",
        stage ? stage : "", validBefore ? 1 : 0, validAfter ? 1 : 0,
        (unsigned long long)before.phys_footprint, (unsigned long long)after.phys_footprint,
        (unsigned long long)before.compressed, (unsigned long long)after.compressed,
        (unsigned long long)availableBefore, (unsigned long long)availableAfter, relieved);
}

static NSDictionary* DOLReadCheatSnapshot(void) {
  char* text=neostation_dolphin_cheats_snapshot();
  if(!text)return nil;
  NSData* data=[NSData dataWithBytes:text length:strlen(text)];free(text);
  id decoded=[NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  return [decoded isKindOfClass:NSDictionary.class]?decoded:nil;
}

static NSString* _Nullable DOLCalculateRAHash(NSString* path) {
  if (!path.length) return nil;
  using Fn = char* (*)(const char*);
  Fn fn = reinterpret_cast<Fn>(dlsym(RTLD_DEFAULT, "neostation_dolphin_calculate_ra_hash"));
  if (!fn) return nil;
  char* raw = fn(path.fileSystemRepresentation);
  if (!raw) return nil;
  NSString* value = [NSString stringWithUTF8String:raw];
  free(raw);
  return value.length == 32 ? value.lowercaseString : nil;
}

static NSDictionary* DOLReadAchievementState(void) {
  char* text = neostation_dolphin_achievements_snapshot();
  if (!text) return nil;
  NSData* data = [NSData dataWithBytes:text length:strlen(text)];
  free(text);
  id decoded = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  return [decoded isKindOfClass:NSDictionary.class] ? decoded : nil;
}

static NSDictionary<NSString*, NSString*>* DOLBundledCoreIdentity(void) {
  static NSDictionary<NSString*, NSString*>* identity = nil;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    NSString* commit = @"unknown";
    NSString* sha256 = @"unknown";
    NSString* path = [NSBundle.mainBundle.resourcePath
        stringByAppendingPathComponent:@"Legal/Dolphin/identity.json"];
    NSData* data = path.length ? [NSData dataWithContentsOfFile:path] : nil;
    id decoded = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if ([decoded isKindOfClass:NSDictionary.class]) {
      if ([decoded[@"host_commit"] isKindOfClass:NSString.class] && [decoded[@"host_commit"] length])
        commit = decoded[@"host_commit"];
      if ([decoded[@"sha256"] isKindOfClass:NSString.class] && [decoded[@"sha256"] length])
        sha256 = decoded[@"sha256"];
    }
    identity = @{@"commit": commit, @"sha256": sha256};
  });
  return identity;
}

// Optional NetPlay ABI symbols resolved via dlsym so older cores or isolated
// syntax/host checks never fail to link.
static NSDictionary* _Nullable DOLDecodeNetPlayJSON(char* _Nullable text) {
  if (!text) return nil;
  NSData* data = [NSData dataWithBytes:text length:strlen(text)];
  free(text);
  id decoded = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  return [decoded isKindOfClass:NSDictionary.class] ? decoded : nil;
}

static NSString* DOLSerializeNetPlayJSON(NSDictionary* _Nullable payload) {
  if (![payload isKindOfClass:NSDictionary.class]) return @"{}";
  NSData* data = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
  return data ? ([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"{}") : @"{}";
}

static int32_t DOLNetPlayABI(void) {
  typedef int32_t (*Fn)(void);
  Fn fn = reinterpret_cast<Fn>(dlsym(RTLD_DEFAULT, "neostation_dolphin_netplay_abi"));
  return fn ? fn() : 0;
}

static void DOLCoreSetBackgrounded(BOOL backgrounded) {
  typedef int32_t (*Fn)(int32_t);
  Fn fn = reinterpret_cast<Fn>(dlsym(RTLD_DEFAULT, "neostation_dolphin_set_backgrounded"));
  if (fn) fn(backgrounded ? 1 : 0);
}

static NSDictionary* _Nullable DOLNetPlayVersion(void) {
  typedef char* (*Fn)(void);
  Fn fn = reinterpret_cast<Fn>(dlsym(RTLD_DEFAULT, "neostation_dolphin_netplay_version"));
  return fn ? DOLDecodeNetPlayJSON(fn()) : nil;
}

static int32_t DOLNetPlaySetLibraryRoots(NSString* gcDir, NSString* wiiDir) {
  typedef int32_t (*Fn)(const char*, const char*);
  Fn fn = reinterpret_cast<Fn>(dlsym(RTLD_DEFAULT, "neostation_dolphin_netplay_set_library_roots"));
  return fn ? fn(gcDir.fileSystemRepresentation, wiiDir.fileSystemRepresentation) : 0;
}

static NSDictionary* _Nullable DOLNetPlayListLocalGames(void) {
  typedef char* (*Fn)(void);
  Fn fn = reinterpret_cast<Fn>(dlsym(RTLD_DEFAULT, "neostation_dolphin_netplay_list_local_games"));
  return fn ? DOLDecodeNetPlayJSON(fn()) : nil;
}

static NSDictionary* _Nullable DOLNetPlayIndexList(NSDictionary* _Nullable filters) {
  typedef char* (*Fn)(const char*);
  Fn fn = reinterpret_cast<Fn>(dlsym(RTLD_DEFAULT, "neostation_dolphin_netplay_index_list"));
  return fn ? DOLDecodeNetPlayJSON(fn(DOLSerializeNetPlayJSON(filters).UTF8String)) : nil;
}

static NSDictionary* _Nullable DOLNetPlayDecryptSessionId(NSString* serverId, NSString* password) {
  typedef char* (*Fn)(const char*, const char*);
  Fn fn = reinterpret_cast<Fn>(dlsym(RTLD_DEFAULT, "neostation_dolphin_netplay_decrypt_session_id"));
  return fn ? DOLDecodeNetPlayJSON(fn(serverId.UTF8String ?: "", password.UTF8String ?: "")) : nil;
}

static NSDictionary* _Nullable DOLNetPlayHost(NSDictionary* config) {
  typedef char* (*Fn)(const char*);
  Fn fn = reinterpret_cast<Fn>(dlsym(RTLD_DEFAULT, "neostation_dolphin_netplay_host"));
  return fn ? DOLDecodeNetPlayJSON(fn(DOLSerializeNetPlayJSON(config).UTF8String)) : nil;
}

static NSDictionary* _Nullable DOLNetPlayJoin(NSDictionary* config) {
  typedef char* (*Fn)(const char*);
  Fn fn = reinterpret_cast<Fn>(dlsym(RTLD_DEFAULT, "neostation_dolphin_netplay_join"));
  return fn ? DOLDecodeNetPlayJSON(fn(DOLSerializeNetPlayJSON(config).UTF8String)) : nil;
}

static NSDictionary* _Nullable DOLNetPlayState(void) {
  typedef char* (*Fn)(void);
  Fn fn = reinterpret_cast<Fn>(dlsym(RTLD_DEFAULT, "neostation_dolphin_netplay_state"));
  return fn ? DOLDecodeNetPlayJSON(fn()) : nil;
}

static BOOL DOLNetPlayIsActiveFast(void) {
  typedef int32_t (*Fn)(void);
  static Fn fn = nullptr;
  static BOOL resolved = NO;
  if (!resolved) {
    fn = reinterpret_cast<Fn>(dlsym(RTLD_DEFAULT, "neostation_dolphin_netplay_is_active"));
    resolved = YES;
  }
  // Legacy cores without the lock-free flag fall back to polling DOLNetPlayState.
  return fn ? (fn() != 0) : YES;
}

static BOOL DOLLastFrameSampleFast(double* outLastMs, double* outFps) {
  typedef int32_t (*Fn)(double*, double*);
  static Fn fn = nullptr;
  static BOOL resolved = NO;
  if (!resolved) {
    fn = reinterpret_cast<Fn>(dlsym(RTLD_DEFAULT, "neostation_dolphin_last_frame_sample"));
    resolved = YES;
  }
  return fn ? (fn(outLastMs, outFps) != 0) : NO;
}

static NSDictionary* _Nullable DOLNetPlayCommand(NSDictionary* command) {
  typedef char* (*Fn)(const char*);
  Fn fn = reinterpret_cast<Fn>(dlsym(RTLD_DEFAULT, "neostation_dolphin_netplay_command"));
  return fn ? DOLDecodeNetPlayJSON(fn(DOLSerializeNetPlayJSON(command).UTF8String)) : nil;
}

static int32_t DOLNetPlayCommitBoot(void) {
  typedef int32_t (*Fn)(void);
  Fn fn = reinterpret_cast<Fn>(dlsym(RTLD_DEFAULT, "neostation_dolphin_netplay_commit_boot"));
  return fn ? fn() : 0;
}

static int32_t DOLNetPlayLeave(void) {
  typedef int32_t (*Fn)(void);
  Fn fn = reinterpret_cast<Fn>(dlsym(RTLD_DEFAULT, "neostation_dolphin_netplay_leave"));
  return fn ? fn() : 0;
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

@interface DOLDolphinViewController : UIViewController <UIGestureRecognizerDelegate>
/// The skin's orientations, or landscape while a controller hides the skin.
- (UIInterfaceOrientationMask)skinOrientationMask;
@property(nonatomic, readonly) MTKView* metalView;
@property(nonatomic, copy, nullable) dispatch_block_t closeHandler;
@property(nonatomic, copy, nullable) dispatch_block_t menuHandler;
@property(nonatomic, copy, nullable) dispatch_block_t netplayHandler;
@property(nonatomic, copy) NSString* menuLabel;
@property(nonatomic, copy) NSDictionary<NSString*, NSString*>* labels;
@property(nonatomic, strong) DolphinPerformanceOverlay* performanceOverlay;
@property(nonatomic, strong) UIButton* performanceButton;
@property(nonatomic, strong) UIButton* netplayButton;
@property(nonatomic, strong) UIView* netplayBadge;
@property(nonatomic, assign) BOOL netplayActive;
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
@property(nonatomic, assign) NSInteger lastControlsSlot;
// Build 442: dedicated output on an external screen; the hint replaces the
// game image on the iPhone while the controls stay here.
@property(nonatomic, strong, nullable) DolphinExternalDisplay* externalDisplay;
@property(nonatomic, strong) UILabel* externalHint;
// Controller skins (docs/dolphin-skins.md): only when the console (or the
// game) has a GameCube or Wii skin chosen in Consoles › Skins.
@property(nonatomic, strong, nullable) DOLSkinOverlay* skinOverlay;
@property(nonatomic, strong, nullable) RBTranslationSessionHandle* translationSession;
@property(nonatomic, strong, nullable) RBMenuGamepadTrigger* menuGamepadTrigger;
@property(nonatomic, assign) BOOL renderSurfaceLocked;
@property(nonatomic, assign) CGSize lockedRenderSize;
// The floating menu and performance buttons, and their two placements: beside
// each other at the safe area's corner, or the performance toggle inside the
// skin's game screen (DOLSessionChromePolicy.h).
@property(nonatomic, strong) UIButton* floatingMenuButton;
@property(nonatomic, copy) NSArray<NSLayoutConstraint*>* chromeFloating;
@property(nonatomic, copy) NSArray<NSLayoutConstraint*>* chromeFloatingWithNetPlay;
@property(nonatomic, copy) NSArray<NSLayoutConstraint*>* chromeInScreen;
@property(nonatomic, copy) NSArray<NSLayoutConstraint*>* chromeInScreenNetPlay;
@property(nonatomic, strong) NSLayoutConstraint* performanceScreenLeading;
@property(nonatomic, strong) NSLayoutConstraint* performanceScreenTop;
- (void)placeSessionChrome;
- (void)lockRenderSurface;
- (void)placeRenderSurface;
- (void)reloadSkinOverlay;
- (void)syncSkinOverlay;
- (void)refreshTouchVisibility;
- (void)applyTouchVisibility;
- (void)beginTouchLayoutEditing:(dispatch_block_t)completion;
- (void)suspendTouchInput;
@end

@implementation DOLDolphinViewController {
  MTKView* _metalView;
  UILongPressGestureRecognizer* _wiiTouchPointerGesture;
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
  UIView* container = [[UIView alloc] initWithFrame:RBFoldableInitialBoundsForView(nil)];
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

  UILongPressGestureRecognizer* wiiPointer =
      [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleWiiTouchPointer:)];
  wiiPointer.minimumPressDuration = 0.0;
  wiiPointer.numberOfTouchesRequired = 1;
  wiiPointer.cancelsTouchesInView = NO;
  wiiPointer.delegate = self;
  [_metalView addGestureRecognizer:wiiPointer];
  _wiiTouchPointerGesture = wiiPointer;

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
  self.menuGamepadTrigger = [RBMenuGamepadTrigger watchWithIsMenuOpen:^BOOL {
    DOLDolphinViewController* strongController = weakController;
    return strongController == nil || strongController.presentedViewController != nil || strongController.touchEditing;
  } onOpenMenu:^{
    DOLDolphinViewController* strongController = weakController;
    if (strongController != nil) [strongController menuPressed:nil];
  }];
  [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(touchPreferenceChanged:)
      name:NeoTouchControllerPreferenceDidChangeNotification object:nil];
  // Controller skins (docs/dolphin-skins.md): a skin chosen for this console
  // or game replaces the DolphiniOS pad and shows the game in its screen.
  // Without one, Dolphin still locks and aspect-fits the Metal surface across
  // landscape and portrait so touch overlays work in both orientations.
  DOLSkinOverlay* skin = [[DOLSkinOverlay alloc] initWithWii:self.wii gameKey:self.touchGameKey];
  if (skin.hasSkin) {
    skin.frame = container.bounds;
    skin.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    skin.menuHandler = ^{ [weakController menuPressed:nil]; };
    skin.layoutChanged = ^{ [weakController syncSkinOverlay]; };
    [container addSubview:skin];
    self.skinOverlay = skin;
  }
  self.touchOverlay.stateHandler = ^{
    DOLDolphinViewController* strongController = weakController;
    if (!strongController) return;
    if (strongController.skinOverlay != nil) {
      [strongController syncSkinOverlay];
    } else {
      [strongController placeRenderSurface];
      [strongController syncSkinOrientation];
    }
  };
  // placeRenderSurface always positions and fits the Metal view after launch.
  _metalView.autoresizingMask = UIViewAutoresizingNone;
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

  UIButton* netplay = [UIButton buttonWithType:UIButtonTypeSystem];
  netplay.translatesAutoresizingMaskIntoConstraints = NO;
  netplay.accessibilityLabel = self.labels[@"netplay.title"] ?: @"Netplay";
  netplay.accessibilityIdentifier = @"dolphin.hud.netplay";
  netplay.layer.cornerRadius = 18.0;
  netplay.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.55];
  netplay.tintColor = UIColor.whiteColor;
  [netplay setImage:DOLNetPlayIconImage(CGSizeMake(22.0, 22.0)) forState:UIControlStateNormal];
  [netplay addTarget:self action:@selector(netplayPressed:) forControlEvents:UIControlEventTouchUpInside];
  UIView* badge = [UIView new];
  badge.translatesAutoresizingMaskIntoConstraints = NO;
  badge.backgroundColor = UIColor.systemGreenColor;
  badge.layer.cornerRadius = 4.0;
  badge.userInteractionEnabled = NO;
  badge.hidden = YES;
  [netplay addSubview:badge];
  [NSLayoutConstraint activateConstraints:@[
    [badge.widthAnchor constraintEqualToConstant:8.0],
    [badge.heightAnchor constraintEqualToConstant:8.0],
    [badge.trailingAnchor constraintEqualToAnchor:netplay.trailingAnchor constant:-6.0],
    [badge.topAnchor constraintEqualToAnchor:netplay.topAnchor constant:6.0],
  ]];
  self.netplayBadge = badge;
  self.netplayButton = netplay;
  [self.view addSubview:netplay];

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
  self.recordingIndicator.text = @"● REC";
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
  self.chromeFloatingWithNetPlay = @[
    [netplay.leadingAnchor constraintEqualToAnchor:close.trailingAnchor constant:8.0],
    [netplay.centerYAnchor constraintEqualToAnchor:close.centerYAnchor],
    [performance.leadingAnchor constraintEqualToAnchor:netplay.trailingAnchor constant:8.0],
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
  self.chromeInScreenNetPlay = @[
    [netplay.leadingAnchor constraintEqualToAnchor:performance.trailingAnchor constant:8.0],
    [netplay.centerYAnchor constraintEqualToAnchor:performance.centerYAnchor],
  ];
  [NSLayoutConstraint activateConstraints:@[
    [netplay.widthAnchor constraintEqualToConstant:44.0],
    [netplay.heightAnchor constraintEqualToConstant:44.0],
    [performance.widthAnchor constraintEqualToConstant:44.0],
    [performance.heightAnchor constraintEqualToConstant:44.0],
    [self.recordingIndicator.leadingAnchor constraintEqualToAnchor:performance.trailingAnchor constant:8.0],
    [self.recordingIndicator.centerYAnchor constraintEqualToAnchor:performance.centerYAnchor],
    [self.performanceOverlay.widthAnchor constraintEqualToConstant:268.0],
    [self.performanceOverlay.heightAnchor constraintEqualToConstant:102.0],
    [close.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:12.0],
    [close.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:12.0],
    [close.widthAnchor constraintEqualToConstant:44.0],
    [close.heightAnchor constraintEqualToConstant:44.0],
  ]];
  [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(netplayButtonVisibilityChanged:)
      name:DOLNetPlayButtonVisibilityChangedNotification object:nil];
  [self placeSessionChrome];
}

- (MTKView*)metalView {
  return _metalView;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer*)gestureRecognizer shouldReceiveTouch:(UITouch*)touch {
  if (gestureRecognizer != _wiiTouchPointerGesture) return YES;
  if (!self.wii || !self.acceptsTouchInput || self.touchEditing || self.presentedViewController != nil) return NO;
  // When touch controls or a skin are visible, they own Wii touch IR pointing.
  // When a physical controller hides them, allow direct screen touch to steer the Wii pointer.
  if (!self.touchOverlay.hidden) return NO;
  if (self.skinOverlay != nil && !self.skinOverlay.hidden) return NO;
  return touch.view == _metalView;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer*)gestureRecognizer
    shouldRequireFailureOfGestureRecognizer:(UIGestureRecognizer*)otherGestureRecognizer {
  if (gestureRecognizer == _wiiTouchPointerGesture &&
      [otherGestureRecognizer isKindOfClass:UIScreenEdgePanGestureRecognizer.class]) {
    return YES;
  }
  return NO;
}

- (void)handleWiiTouchPointer:(UILongPressGestureRecognizer*)gesture {
  if (!self.wii || !self.acceptsTouchInput || self.touchEditing || self.presentedViewController != nil) return;
  if (gesture.state != UIGestureRecognizerStateBegan && gesture.state != UIGestureRecognizerStateChanged) return;
  const CGRect rect = _metalView.bounds;
  if (rect.size.width < 1.0 || rect.size.height < 1.0) return;
  const CGPoint point = [gesture locationInView:_metalView];
  if (!std::isfinite(point.x) || !std::isfinite(point.y)) return;
  CGFloat gameWidth = rect.size.width;
  CGFloat gameHeight = rect.size.height;
  const CGFloat surfaceAR = gameWidth / gameHeight;
  const CGFloat gameAR = 16.0 / 9.0;
  if (gameAR <= surfaceAR) {
    gameWidth = gameHeight * gameAR;
  } else {
    gameHeight = gameWidth / gameAR;
  }
  if (gameWidth < 1.0 || gameHeight < 1.0) return;
  const float px = static_cast<float>(MIN(MAX((point.x - CGRectGetMidX(rect)) / (gameWidth * 0.5), -1.0), 1.0));
  const float py = static_cast<float>(MIN(MAX((point.y - CGRectGetMidY(rect)) / (gameHeight * 0.5), -1.0), 1.0));
  neostation_dolphin_touch_event(4, 112, py, 1);
  neostation_dolphin_touch_event(4, 113, py, 1);
  neostation_dolphin_touch_event(4, 114, px, 1);
  neostation_dolphin_touch_event(4, 115, px, 1);
}

- (void)releaseTouchInput {
  if (!self.acceptsTouchInput) return;
  [self.skinOverlay releaseAllInputs];
  neostation_dolphin_release_touches();
}

#pragma mark Controller skins (docs/dolphin-skins.md)

- (void)viewWillTransitionToSize:(CGSize)size
       withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
  [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
  [self.skinOverlay releaseAllInputs];
  neostation_dolphin_release_touches();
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
  if (self.skinOverlay != nil) {
    [self.skinOverlay layoutIfNeeded];
    [self syncSkinOverlay];
  } else {
    [self placeRenderSurface];
    [self syncSkinOrientation];
  }
}

// The skin's art stays under a menu (only its input stops); a connected
// controller (the console's preference) and the layout editor hide it, and
// the DolphiniOS pad is hidden while it shows.
- (void)reloadSkinOverlay {
  if (self.skinOverlay != nil) {
    [self.skinOverlay releaseAllInputs];
    [self.skinOverlay removeFromSuperview];
    self.skinOverlay = nil;
  }
  [DOLSkinOverlay clearImageCache];
  DOLSkinOverlay* skin = [[DOLSkinOverlay alloc] initWithWii:self.wii gameKey:self.touchGameKey];
  if (skin.hasSkin && self.touchOverlay != nil && self.touchOverlay.superview != nil) {
    UIView* container = self.touchOverlay.superview;
    skin.frame = container.bounds;
    skin.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    __weak DOLDolphinViewController* weakController = self;
    skin.menuHandler = ^{ [weakController menuPressed:nil]; };
    skin.layoutChanged = ^{ [weakController syncSkinOverlay]; };
    [container insertSubview:skin aboveSubview:self.touchOverlay];
    self.skinOverlay = skin;
    [skin layoutIfNeeded];
    [self syncSkinOverlay];
  } else {
    self.touchOverlay.padHiddenBySkin = NO;
    [self applyTouchVisibility];
    [self placeRenderSurface];
    [self placeSessionChrome];
    [self syncSkinOrientation];
  }
}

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

// The skin's orientations apply only while the skin can show. Without a skin,
// while editing the DolphiniOS touch layout, or when a connected controller
// hides the skin, the session rotates freely between portrait and landscape.
// The locked Metal surface is aspect-fitted, never stretched (placeRenderSurface).
- (UIInterfaceOrientationMask)skinOrientationMask {
  DOLSkinOverlay* skin = self.skinOverlay;
  if (skin == nil || self.touchEditing) return UIInterfaceOrientationMaskAllButUpsideDown;
  if (!self.touchEditing &&
      NeoTouchControlsShouldHide([self touchConsole], self.controllerMonitor.connected, YES, NO, NO)) {
    return UIInterfaceOrientationMaskAllButUpsideDown;
  }
  return skin.supportedOrientationMask;
}

- (void)syncSkinOrientation {
  // Only while presented: the dismissal releases the application mask (0).
  if (self.presentingViewController == nil || self.isBeingDismissed) return;
  const UIInterfaceOrientationMask mask = [self skinOrientationMask];
  if (DOLOrientationGameMask() == mask) return;
  DOLOrientationSetGameMask(mask);
  [self setNeedsUpdateOfSupportedInterfaceOrientations];
}

// The session's floating buttons never cover the skin's controls
// (DOLSessionChromePolicy.h): its own Menu replaces the floating one, and the
// performance toggle moves into the corner of the skin's game screen.
// The Netplay multiplayer button sits immediately beside the menu button and
// can be hidden from the in-game menu.
- (void)placeSessionChrome {
  DOLSkinOverlay* skin = self.skinOverlay;
  UIButton* menu = self.floatingMenuButton;
  UIButton* netplay = self.netplayButton;
  if (menu == nil || self.performanceButton == nil) return;
  const BOOL shown = skin != nil && !skin.hidden && skin.layoutActive && !CGRectIsNull(skin.screenFrame);
  const CGRect screen = shown ? [skin convertRect:skin.screenFrame toView:self.view] : CGRectZero;
  const DOLChromePlacement placement = DOLSessionChromePlace(
      shown, skin != nil && skin.hasMenuControl,
      (DOLChromeRect){screen.origin.x, screen.origin.y, screen.size.width, screen.size.height}, 44.0, 8.0);
  const BOOL userHidesNetPlay = DOLNetPlayButtonHidden();
  // Only real changes: this runs from viewDidLayoutSubviews.
  if (menu.hidden != !placement.showMenuButton) menu.hidden = !placement.showMenuButton;
  if (placement.performanceInScreen) {
    if (self.performanceScreenLeading.constant != placement.performanceX)
      self.performanceScreenLeading.constant = placement.performanceX;
    if (self.performanceScreenTop.constant != placement.performanceY)
      self.performanceScreenTop.constant = placement.performanceY;
    const BOOL showInScreenNetPlay = !userHidesNetPlay && screen.size.width >= (2 * 44.0 + 3 * 8.0);
    if (netplay.hidden != !showInScreenNetPlay) netplay.hidden = !showInScreenNetPlay;
    [NSLayoutConstraint deactivateConstraints:self.chromeFloating];
    [NSLayoutConstraint deactivateConstraints:self.chromeFloatingWithNetPlay];
    if (!self.chromeInScreen.firstObject.active)
      [NSLayoutConstraint activateConstraints:self.chromeInScreen];
    if (showInScreenNetPlay && !self.chromeInScreenNetPlay.firstObject.active)
      [NSLayoutConstraint activateConstraints:self.chromeInScreenNetPlay];
    else if (!showInScreenNetPlay && self.chromeInScreenNetPlay.firstObject.active)
      [NSLayoutConstraint deactivateConstraints:self.chromeInScreenNetPlay];
  } else {
    const BOOL showFloatingNetPlay = !userHidesNetPlay && placement.showMenuButton;
    if (netplay.hidden != !showFloatingNetPlay) netplay.hidden = !showFloatingNetPlay;
    [NSLayoutConstraint deactivateConstraints:self.chromeInScreen];
    [NSLayoutConstraint deactivateConstraints:self.chromeInScreenNetPlay];
    if (showFloatingNetPlay) {
      [NSLayoutConstraint deactivateConstraints:self.chromeFloating];
      if (!self.chromeFloatingWithNetPlay.firstObject.active)
        [NSLayoutConstraint activateConstraints:self.chromeFloatingWithNetPlay];
    } else {
      [NSLayoutConstraint deactivateConstraints:self.chromeFloatingWithNetPlay];
      if (!self.chromeFloating.firstObject.active)
        [NSLayoutConstraint activateConstraints:self.chromeFloating];
    }
  }
}

- (void)netplayButtonVisibilityChanged:(__unused NSNotification*)notification {
  if (!NSThread.isMainThread) {
    dispatch_async(dispatch_get_main_queue(), ^{ [self placeSessionChrome]; });
    return;
  }
  [self placeSessionChrome];
}

- (void)setNetplayActive:(BOOL)netplayActive {
  _netplayActive = netplayActive;
  self.netplayBadge.hidden = !netplayActive;
  self.netplayButton.tintColor = netplayActive ? UIColor.systemGreenColor : UIColor.whiteColor;
}

// Dolphin reads its render surface once, when the core starts. Until then
// the Metal view takes the shape of the skin's screen (or the view bounds);
// afterwards it keeps that drawable size and only a transform moves/fits it
// across landscape, portrait, touch overlays, and skins (never stretched).
- (void)placeRenderSurface {
  DOLSkinOverlay* skin = self.skinOverlay;
  MTKView* render = _metalView;
  if (render == nil || self.externalDisplay.active || render.superview != self.view) return;
  const CGRect bounds = self.view.bounds;
  if (bounds.size.width < 1 || bounds.size.height < 1) return;
  const BOOL inScreen = skin != nil && !skin.hidden && skin.layoutActive && !CGRectIsNull(skin.screenFrame) &&
      skin.screenFrame.size.width >= 1 && skin.screenFrame.size.height >= 1;
  const BOOL portraitWithTouchOverlay =
      !inScreen && bounds.size.height > bounds.size.width && self.touchOverlay != nil && !self.touchOverlay.hidden;
  const RBFoldableDisplayLayout fold = RBFoldableLayoutForView(self.view);
  CGRect target = inScreen ? [skin convertRect:skin.screenFrame toView:self.view] : bounds;
  if (!inScreen && fold.divisionAxis == RBFoldableDivisionAxisHorizontal &&
      fold.primarySegmentRect.size.width >= 64.0 && fold.primarySegmentRect.size.height >= 64.0) {
    // Clamshell / tabletop fold (e.g. iPhone Duo): keep the game picture on the
    // upper half above the physical crease so it never straddles the fold.
    target = fold.primarySegmentRect;
  } else if (portraitWithTouchOverlay) {
    const CGFloat topChrome =
        (self.floatingMenuButton != nil && !self.floatingMenuButton.hidden) ? 56.0 : 8.0;
    const CGFloat topInset = self.view.safeAreaInsets.top + topChrome;
    if (bounds.size.height - topInset >= 64.0) {
      target = CGRectMake(0.0, topInset, bounds.size.width, bounds.size.height - topInset);
    }
  }
  if (!self.renderSurfaceLocked) {
    render.transform = CGAffineTransformIdentity;
    render.frame = CGRectIntegral(target);
    if (self.touchOverlay != nil) {
      self.touchOverlay.gameScreenRect = [self.view convertRect:render.frame toView:self.touchOverlay];
    }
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
    if (self.touchOverlay != nil) {
      self.touchOverlay.gameScreenRect = [self.view convertRect:render.frame toView:self.touchOverlay];
    }
    return;
  }
  // Another place (the other orientation's screen, portrait above touch controls,
  // or the whole view without a skin): fitted inside it with one scale, never stretched.
  const CGFloat scale = MIN(target.size.width / size.width, target.size.height / size.height);
  render.transform = CGAffineTransformIdentity;
  render.bounds = CGRectMake(0, 0, size.width, size.height);
  const CGFloat fittedHeight = size.height * scale;
  const CGFloat centerY = portraitWithTouchOverlay
      ? (CGRectGetMinY(target) + fittedHeight * 0.5)
      : CGRectGetMidY(target);
  render.center = CGPointMake(CGRectGetMidX(target), centerY);
  render.transform = CGAffineTransformMakeScale(scale, scale);
  if (self.touchOverlay != nil) {
    self.touchOverlay.gameScreenRect = [self.view convertRect:render.frame toView:self.touchOverlay];
  }
}

- (void)lockRenderSurface {
  if (self.renderSurfaceLocked) return;
  DOLSkinOverlay* skin = self.skinOverlay;
  [self.view layoutIfNeeded];
  if (skin != nil) {
    [skin layoutIfNeeded];
    [self syncSkinOverlay];
  }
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
  const BOOL skinShown = skin != nil && !self.touchEditing &&
      !NeoTouchControlsShouldHide([self touchConsole], self.controllerMonitor.connected, YES, NO, NO);
  CGRect target = skinShown ? [skin screenFrameForBounds:settled] : CGRectNull;
  if (CGRectIsNull(target) || target.size.width < 1 || target.size.height < 1) target = settled;
  if (!self.externalDisplay.active && _metalView.superview == self.view && settled.size.width >= 1 &&
      settled.size.height >= 1) {
    const CGSize size = CGRectIntegral(target).size;
    _metalView.autoresizingMask = UIViewAutoresizingNone;
    _metalView.transform = CGAffineTransformIdentity;
    _metalView.bounds = CGRectMake(0, 0, size.width, size.height);
    [_metalView layoutIfNeeded];
    // The drawable keeps the size Dolphin reads now, whatever moves or rotates the view.
    _metalView.autoResizeDrawable = NO;
    const CGFloat scale = _metalView.contentScaleFactor;
    _metalView.drawableSize = CGSizeMake(round(size.width * scale), round(size.height * scale));
  } else {
    [_metalView layoutIfNeeded];
    _metalView.autoResizeDrawable = NO;
  }
  self.lockedRenderSize = _metalView.bounds.size;
  self.renderSurfaceLocked = YES;
  [self placeRenderSurface];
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
  // Always record controller hotplug changes even while touch input is suspended
  // (e.g. menu open, layout editor, or external display transition).
  [self markControllersChanged];
  if (!self.acceptsTouchInput) return;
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
    if (self.controllerMonitor.connected) [DOLSkinOverlay clearImageCache];
  }
  self.touchOverlay.hidden = hidden;
  if (self.skinOverlay != nil) {
    [self syncSkinOverlay];
  } else {
    [self placeRenderSurface];
    [self syncSkinOrientation];
  }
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
  if (self.skinOverlay != nil) {
    [self syncSkinOverlay];
  } else {
    [self placeRenderSurface];
    [self syncSkinOrientation];
  }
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
  [self.menuGamepadTrigger invalidate];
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

- (void)netplayPressed:(__unused id)sender {
  if (self.netplayHandler != nil) self.netplayHandler();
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

static BOOL DOLIsGamepadSynthesizedMenuPress(UIPress* _Nullable press) {
  if (!press) return NO;
  if (@available(iOS 13.4, *)) {
    if (press.key != nil) return NO;
  }
  switch (press.type) {
    case UIPressTypeMenu:
    case UIPressTypeSelect:
    case UIPressTypeUpArrow:
    case UIPressTypeDownArrow:
    case UIPressTypeLeftArrow:
    case UIPressTypeRightArrow:
    case UIPressTypePlayPause:
      return YES;
    default:
      return NO;
  }
}

static NSSet<UIPress*>* DOLFilterGamepadMenuPresses(NSSet<UIPress*>* presses) {
  if (presses.count == 0) return presses;
  NSMutableSet<UIPress*>* kept = nil;
  for (UIPress* press in presses) {
    if (DOLIsGamepadSynthesizedMenuPress(press)) {
      if (!kept) kept = [presses mutableCopy];
      [kept removeObject:press];
    }
  }
  return kept ?: presses;
}

static void DOLStripMenuPressRecognizers(UIView* _Nullable view) {
  if (!view) return;
  for (UIGestureRecognizer* gr in view.gestureRecognizers) {
    if ([gr.allowedPressTypes containsObject:@(UIPressTypeMenu)]) {
      NSMutableArray<NSNumber*>* kept = [NSMutableArray array];
      for (NSNumber* type in gr.allowedPressTypes) {
        if (type.integerValue != UIPressTypeMenu) [kept addObject:type];
      }
      gr.allowedPressTypes = kept;
    }
  }
}

@interface DOLSessionNavigationController : UINavigationController <UIAdaptivePresentationControllerDelegate>
@property(nonatomic, assign) BOOL intentionalDismiss;
@property(nonatomic, copy, nullable) dispatch_block_t onUnexpectedDismiss;
- (void)markIntentionalDismiss;
@end

@implementation DOLSessionNavigationController

- (void)markIntentionalDismiss {
  self.intentionalDismiss = YES;
  self.onUnexpectedDismiss = nil;
}

- (void)fireUnexpectedDismissIfNeeded {
  if (self.intentionalDismiss) return;
  dispatch_block_t callback = self.onUnexpectedDismiss;
  self.onUnexpectedDismiss = nil;
  if (callback) callback();
}

- (void)viewDidAppear:(BOOL)animated {
  [super viewDidAppear:animated];
  DOLStripMenuPressRecognizers(self.viewIfLoaded);
  DOLStripMenuPressRecognizers(self.viewIfLoaded.superview);
  DOLStripMenuPressRecognizers(self.presentationController.containerView);
}

- (void)viewDidDisappear:(BOOL)animated {
  [super viewDidDisappear:animated];
  if (self.isBeingDismissed || (self.presentingViewController == nil && self.viewIfLoaded.window == nil)) {
    [self fireUnexpectedDismissIfNeeded];
  }
}

- (void)presentationControllerDidDismiss:(UIPresentationController*)presentationController {
  (void)presentationController;
  [self fireUnexpectedDismissIfNeeded];
}

- (void)pressesBegan:(NSSet<UIPress*>*)presses withEvent:(nullable UIPressesEvent*)event {
  NSSet<UIPress*>* filtered = DOLFilterGamepadMenuPresses(presses);
  if (filtered.count == 0) return;
  [super pressesBegan:filtered withEvent:event];
}

- (void)pressesChanged:(NSSet<UIPress*>*)presses withEvent:(nullable UIPressesEvent*)event {
  NSSet<UIPress*>* filtered = DOLFilterGamepadMenuPresses(presses);
  if (filtered.count == 0) return;
  [super pressesChanged:filtered withEvent:event];
}

- (void)pressesEnded:(NSSet<UIPress*>*)presses withEvent:(nullable UIPressesEvent*)event {
  NSSet<UIPress*>* filtered = DOLFilterGamepadMenuPresses(presses);
  if (filtered.count == 0) return;
  [super pressesEnded:filtered withEvent:event];
}

- (void)pressesCancelled:(NSSet<UIPress*>*)presses withEvent:(nullable UIPressesEvent*)event {
  NSSet<UIPress*>* filtered = DOLFilterGamepadMenuPresses(presses);
  if (filtered.count == 0) return;
  [super pressesCancelled:filtered withEvent:event];
}

@end

@interface DolphinInternalBridgePlugin ()
@property(nonatomic, strong) FlutterMethodChannel* channel;
@property(atomic, assign) uint64_t achievementPresentationSession;
@property(atomic, copy, nullable) NSDictionary* achievementConfiguration;
@property(nonatomic, copy, nullable) NSDictionary* lastAchievementState;
@property(nonatomic, strong) NSMutableDictionary<NSNumber*, NSMutableDictionary*>* achievementCatalog;
@property(nonatomic, strong) NSMutableArray<NSNumber*>* achievementOrder;
@property(nonatomic, assign) uint64_t achievementCatalogSession;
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
@property(atomic, assign) BOOL pausedForBackground;
@property(nonatomic, assign) BOOL monitorPollInProgress;
@property(nonatomic, strong, nullable) DOLSessionNavigationController* sessionMenu;
@property(nonatomic, strong, nullable) DOLSessionNavigationController* netplaySheet;
@property(nonatomic, assign) BOOL menuOpening;
@property(nonatomic, assign) BOOL wiiSession;
@property(nonatomic, assign) BOOL systemMenuSession;
@property(atomic, assign) BOOL netplayBootTransition;
@property(nonatomic, copy, nullable) NSString* saveSessionToken;
@property(nonatomic, copy) NSDictionary<NSString*, NSString*>* menuLabels;
@property(nonatomic, copy) NSString* activeGameTitle;
@property(nonatomic, copy) NSString* activeGamePath;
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
@property(atomic, assign) uint64_t liveTelemetryGeneration;
@property(nonatomic, assign) NSTimeInterval lastLiveTelemetryAt;
@property(nonatomic, assign) NSTimeInterval lastPerfLogAt;
@end

@implementation DolphinInternalBridgePlugin {
  dispatch_queue_t _runtimeQueue;
  dispatch_queue_t _netplayNetworkQueue;
  dispatch_queue_t _telemetryQueue;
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
  const BOOL loggedIn = [native[@"loggedIn"] boolValue];
  const uint32_t gameId = [native[@"gameId"] isKindOfClass:NSNumber.class]
                              ? [native[@"gameId"] unsignedIntValue]
                              : 0u;
  const uint32_t unlockedCount = [native[@"unlockedCount"] isKindOfClass:NSNumber.class]
                                     ? [native[@"unlockedCount"] unsignedIntValue]
                                     : 0u;
  const uint32_t totalCount = [native[@"totalCount"] isKindOfClass:NSNumber.class]
                                  ? [native[@"totalCount"] unsignedIntValue]
                                  : 0u;
  NSDictionary* state = @{@"loggedIn": @(loggedIn),
      @"active": @(active),
      @"gameLoaded": @(gameLoaded),
      @"hardcoreActive": @([native[@"hardcoreActive"] boolValue]),
      @"gameId": @(gameLoaded ? gameId : 0u),
      @"unlockedCount": @(unlockedCount),
      @"totalCount": @(totalCount),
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
  dispatch_async(dispatch_get_main_queue(), ^{
    [self.achievementCatalog removeAllObjects];
    [self.achievementOrder removeAllObjects];
    self.achievementCatalogSession = 0;
  });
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
  if (self.achievementCatalogSession != session) {
    [self.achievementCatalog removeAllObjects];
    [self.achievementOrder removeAllObjects];
    self.achievementCatalogSession = session;
  }
  const int kind = [event[@"kind"] intValue];
  NSNumber* achId = [event[@"id"] isKindOfClass:NSNumber.class] ? event[@"id"] : nil;
  if (achId && achId.integerValue > 0) {
    NSMutableDictionary* entry = self.achievementCatalog[achId];
    if (!entry) {
      entry = [NSMutableDictionary dictionaryWithDictionary:@{
        @"id": achId,
        @"title": [event[@"title"] isKindOfClass:NSString.class] ? event[@"title"] : @"",
        @"description": [event[@"description"] isKindOfClass:NSString.class] ? event[@"description"] : @"",
        @"points": [event[@"points"] isKindOfClass:NSNumber.class] ? event[@"points"] : @0,
        @"unlocked": @NO,
        @"activeChallenge": @NO,
        @"progress": @"",
        @"progressPercent": @0,
        @"unofficial": @NO,
      }];
      self.achievementCatalog[achId] = entry;
      [self.achievementOrder addObject:achId];
    } else {
      if ([event[@"title"] isKindOfClass:NSString.class] && [event[@"title"] length] > 0) {
        entry[@"title"] = event[@"title"];
      }
      if ([event[@"description"] isKindOfClass:NSString.class] && [event[@"description"] length] > 0) {
        entry[@"description"] = event[@"description"];
      }
      if ([event[@"points"] isKindOfClass:NSNumber.class] && [event[@"points"] integerValue] > 0) {
        entry[@"points"] = event[@"points"];
      }
    }
    if (kind == 1) {
      entry[@"unlocked"] = @YES;
      entry[@"progress"] = @"";
    } else if (kind == 2 && [event[@"progress"] isKindOfClass:NSString.class]) {
      entry[@"progress"] = event[@"progress"];
    }
  }
  if (kind == 0) { RBAchievementPrefetch(@[event]); return; }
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
    _achievementCatalog = [NSMutableDictionary dictionary];
    _achievementOrder = [NSMutableArray array];
    _runtimeQueue = dispatch_queue_create(
        "com.neogamelab.neostation.dolphin.runtime",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    _netplayNetworkQueue = dispatch_queue_create("com.neogamelab.neostation.dolphin.netplay.network", DISPATCH_QUEUE_SERIAL);
    _telemetryQueue = dispatch_queue_create(
        "com.neogamelab.neostation.dolphin.telemetry",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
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
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(applicationWillResignActive)
        name:UIApplicationWillResignActiveNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(applicationDidEnterBackground)
        name:UIApplicationDidEnterBackgroundNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(applicationWillEnterForeground)
        name:UIApplicationWillEnterForegroundNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(applicationDidBecomeActive)
        name:UIApplicationDidBecomeActiveNotification object:nil];
  }
  return self;
}

- (void)dealloc { [NSNotificationCenter.defaultCenter removeObserver:self]; }

- (void)restoreRecordingBudgetForOwner:(DOLDolphinViewController*)owner completion:(dispatch_block_t)completion {
  // Zero-copy E-core recording keeps the user's native internal resolution intact.
  (void)owner;
  if (completion) {
    if (NSThread.isMainThread) completion();
    else dispatch_async(dispatch_get_main_queue(), completion);
  }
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
  // The permission sheet resigns active too; only a real background transition
  // ends capture. Finalization stays asynchronous and never waits on the core.
  if (self.recorder.active && !self.recordingOperation)
    [self finishRecordingForOwner:self.dolphinController completion:nil];
}

- (BOOL)shouldPauseForAppLifecycle {
  DOLDolphinViewController* owner = self.dolphinController;
  return owner != nil && !self.stopInProgress && !self.launchInProgress &&
      !self.sessionMenu && !self.menuOpening && !self.netplaySheet && !owner.touchEditing;
}

- (void)applicationWillResignActive {
  if (![self shouldPauseForAppLifecycle] || self.pausedForBackground) return;
  self.pausedForBackground = YES;
  [self.dolphinController.translationSession setPaused:YES];
  dispatch_async(_runtimeQueue, ^{
    if (neostation_dolphin_is_running() != 0) neostation_dolphin_set_paused(1);
  });
}

- (void)applicationDidEnterBackground {
  [self recordingDidEnterBackground];
  DOLDolphinViewController* owner = self.dolphinController;
  if (owner == nil || self.stopInProgress) return;
  UIApplication* app = UIApplication.sharedApplication;
  __block UIBackgroundTaskIdentifier bgTask = UIBackgroundTaskInvalid;
  bgTask = [app beginBackgroundTaskWithName:@"DolphinBackgroundDrain" expirationHandler:^{
    if (bgTask != UIBackgroundTaskInvalid) {
      [app endBackgroundTask:bgTask];
      bgTask = UIBackgroundTaskInvalid;
    }
  }];
  // Immediately gate further Metal commits and drain any in-flight command buffers
  // (including FrameGen follow-ups and NetPlay sessions) so iOS never kills the
  // process with kIOGPUCommandBufferCallbackErrorBackgroundExecutionNotPermitted.
  DOLCoreSetBackgrounded(YES);
  if ([self shouldPauseForAppLifecycle] && !self.pausedForBackground) {
    self.pausedForBackground = YES;
    [owner.translationSession setPaused:YES];
  }
  if (!self.launchInProgress && self.pausedForBackground) {
    dispatch_semaphore_t pausedDone = dispatch_semaphore_create(0);
    dispatch_async(_runtimeQueue, ^{
      if (neostation_dolphin_is_running() != 0) neostation_dolphin_set_paused(1);
      dispatch_semaphore_signal(pausedDone);
    });
    dispatch_semaphore_wait(pausedDone, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)));
    // Drain any final command buffer flushed while transitioning to paused state.
    DOLCoreSetBackgrounded(YES);
  }
  if (bgTask != UIBackgroundTaskInvalid) {
    [app endBackgroundTask:bgTask];
    bgTask = UIBackgroundTaskInvalid;
  }
}

- (void)applicationWillEnterForeground {
  DOLCoreSetBackgrounded(NO);
}

- (void)applicationDidBecomeActive {
  DOLCoreSetBackgrounded(NO);
  if (!self.pausedForBackground) return;
  self.pausedForBackground = NO;
  if (![self shouldPauseForAppLifecycle]) return;
  [self.dolphinController.translationSession setPaused:NO];
  dispatch_async(_runtimeQueue, ^{
    if (neostation_dolphin_is_running() != 0) neostation_dolphin_set_paused(0);
  });
}

- (void)handleMethodCall:(FlutterMethodCall*)call result:(FlutterResult)result {
  if ([call.method isEqualToString:@"retroAchievementsHash"]) {
    NSDictionary* args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
    NSString* path = [args[@"path"] isKindOfClass:NSString.class] ? args[@"path"] : nil;
    NSNumber* console = [args[@"consoleId"] isKindOfClass:NSNumber.class] ? args[@"consoleId"] : nil;
    const NSInteger consoleId = console ? console.integerValue : 0;
    if (path.length == 0 || (consoleId != 16 && consoleId != 19)) {
      result([FlutterError errorWithCode:@"RA_HASH_INPUT" message:nil details:nil]);
      return;
    }
    NSString* file = [path copy];
    dispatch_async(_runtimeQueue, ^{
      NSString* hash = nil;
      if (self.dolphinController == nil && !self.launchInProgress && !self.stopInProgress &&
          neostation_dolphin_is_running() == 0) {
        @autoreleasepool {
          @try {
            hash = DOLCalculateRAHash(file);
          } @catch (NSException*) {
            hash = nil;
          }
        }
      }
      dispatch_async(dispatch_get_main_queue(), ^{
        result(hash.length == 32 ? hash : NSNull.null);
      });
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
  if ([call.method isEqualToString:@"netplayAvailable"]) {
    dispatch_async(_runtimeQueue, ^{
      const int32_t abi = DOLNetPlayABI();
      NSDictionary* ver = abi > 0 ? DOLNetPlayVersion() : nil;
      NSMutableDictionary* out = [@{@"available": @(abi > 0), @"abi": @(abi)} mutableCopy];
      if (ver) [out addEntriesFromDictionary:ver];
      dispatch_async(dispatch_get_main_queue(), ^{ result(out); });
    });
    return;
  }
  if ([call.method isEqualToString:@"netplayEnsureReady"]) {
    NSDictionary* args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
    NSString* userDir = [args[@"userDirectory"] isKindOfClass:NSString.class] ? args[@"userDirectory"] : @"";
    NSString* sysDir = [args[@"systemDirectory"] isKindOfClass:NSString.class] ? args[@"systemDirectory"] : @"";
    NSString* gcDir = [args[@"gcDirectory"] isKindOfClass:NSString.class] ? args[@"gcDirectory"] : @"";
    NSString* wiiDir = [args[@"wiiDirectory"] isKindOfClass:NSString.class] ? args[@"wiiDirectory"] : @"";
    NSString* logPath = [args[@"logPath"] isKindOfClass:NSString.class] ? args[@"logPath"] : @"";
    dispatch_async(_runtimeQueue, ^{
      const int32_t abi = DOLNetPlayABI();
      if (abi <= 0) {
        dispatch_async(dispatch_get_main_queue(), ^{ result(@{@"available": @NO, @"abi": @0}); });
        return;
      }
      if (!neostation_dolphin_is_running() && userDir.length && sysDir.length) {
        neostation_dolphin_initialize(userDir.fileSystemRepresentation, sysDir.fileSystemRepresentation,
                                      logPath.fileSystemRepresentation);
      }
      if (gcDir.length || wiiDir.length) DOLNetPlaySetLibraryRoots(gcDir, wiiDir);
      NSDictionary* ver = DOLNetPlayVersion() ?: @{};
      NSDictionary* games = DOLNetPlayListLocalGames() ?: @{@"games": @[]};
      NSDictionary* st = DOLNetPlayState() ?: @{@"active": @NO};
      dispatch_async(dispatch_get_main_queue(), ^{
        result(@{
          @"available": @YES,
          @"abi": @(abi),
          @"version": ver,
          @"games": games[@"games"] ?: @[],
          @"state": st,
          @"preferences": DOLNetPlayStoredPreferences(),
        });
      });
    });
    return;
  }
  if ([call.method isEqualToString:@"netplayIndexList"]) {
    NSDictionary* filters = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
    dispatch_async(_netplayNetworkQueue, ^{
      NSDictionary* resp = DOLNetPlayIndexList(filters) ?: @{@"ok": @NO, @"error": @"unavailable", @"sessions": @[]};
      dispatch_async(dispatch_get_main_queue(), ^{ result(resp); });
    });
    return;
  }
  if ([call.method isEqualToString:@"netplayDecryptSessionId"]) {
    NSDictionary* args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
    NSString* sid = [args[@"serverId"] isKindOfClass:NSString.class] ? args[@"serverId"] : @"";
    NSString* pw = [args[@"password"] isKindOfClass:NSString.class] ? args[@"password"] : @"";
    dispatch_async(_netplayNetworkQueue, ^{
      NSDictionary* resp = DOLNetPlayDecryptSessionId(sid, pw) ?: @{@"ok": @NO, @"serverId": @""};
      dispatch_async(dispatch_get_main_queue(), ^{ result(resp); });
    });
    return;
  }
  if ([call.method isEqualToString:@"netplayHost"]) {
    NSDictionary* args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
    DOLNetPlaySavePreferences(args);
    dispatch_async(_netplayNetworkQueue, ^{
      NSDictionary* resp = DOLNetPlayHost(args) ?: @{@"ok": @NO, @"error": @"unavailable"};
      dispatch_async(dispatch_get_main_queue(), ^{ result(resp); });
    });
    return;
  }
  if ([call.method isEqualToString:@"netplayJoin"]) {
    NSDictionary* args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
    DOLNetPlaySavePreferences(args);
    dispatch_async(_netplayNetworkQueue, ^{
      NSDictionary* resp = DOLNetPlayJoin(args) ?: @{@"ok": @NO, @"error": @"unavailable"};
      dispatch_async(dispatch_get_main_queue(), ^{ result(resp); });
    });
    return;
  }
  if ([call.method isEqualToString:@"netplayState"]) {
    dispatch_async(_netplayNetworkQueue, ^{
      NSDictionary* st = DOLNetPlayState() ?: @{@"active": @NO};
      dispatch_async(dispatch_get_main_queue(), ^{ result(st); });
    });
    return;
  }
  if ([call.method isEqualToString:@"netplayCommand"]) {
    NSDictionary* args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
    dispatch_async(_netplayNetworkQueue, ^{
      NSDictionary* resp = DOLNetPlayCommand(args) ?: @{@"ok": @NO, @"error": @"unavailable"};
      dispatch_async(dispatch_get_main_queue(), ^{ result(resp); });
    });
    return;
  }
  if ([call.method isEqualToString:@"netplayLeave"]) {
    dispatch_async(_netplayNetworkQueue, ^{
      const BOOL ok = DOLNetPlayLeave() != 0;
      dispatch_async(dispatch_get_main_queue(), ^{ result(@(ok)); });
    });
    return;
  }
  if ([call.method isEqualToString:@"netplayPreferences"]) {
    result(DOLNetPlayStoredPreferences());
    return;
  }
  if ([call.method isEqualToString:@"setNetplayPreferences"]) {
    NSDictionary* args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
    DOLNetPlaySavePreferences(args);
    if ([args[@"buttonHidden"] isKindOfClass:NSNumber.class])
      DOLSetNetPlayButtonHidden([args[@"buttonHidden"] boolValue]);
    result(DOLNetPlayStoredPreferences());
    return;
  }
  if ([call.method isEqualToString:@"setNetplayButtonHidden"]) {
    NSDictionary* args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
    if ([args[@"hidden"] isKindOfClass:NSNumber.class])
      DOLSetNetPlayButtonHidden([args[@"hidden"] boolValue]);
    result(@(DOLNetPlayButtonHidden()));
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
    @"cachedInterpreterInitialized" : @NO,
    @"cpuCore" : @"",
    @"jitFallbackReason" : @"",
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
  DOLRelieveHostMemory("before_launch");

  self.saveSessionToken = [arguments[@"saveSessionToken"] isKindOfClass:NSString.class]
      ? arguments[@"saveSessionToken"] : nil;
  NSString* gamePath = [arguments[@"gamePath"] isKindOfClass:NSString.class]
                           ? arguments[@"gamePath"] : @"";
  NSString* system = [[arguments[@"system"] isKindOfClass:NSString.class]
                          ? arguments[@"system"] : @"" lowercaseString];
  NSString* bootKind = [arguments[@"bootKind"] isKindOfClass:NSString.class] ? arguments[@"bootKind"] : @"game";
  const BOOL wiiMenu = [bootKind isEqualToString:@"wiiSystemMenu"];
  const BOOL netplayBoot = [arguments[@"netplayBoot"] boolValue];
  self.systemMenuSession = wiiMenu;
  self.activeGamePath = wiiMenu ? @"" : gamePath;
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
      [raConfiguration[@"supported"] boolValue] && !wiiMenu && !netplayBoot;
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
    const BOOL allowJitAttempt = (arguments[@"allowJitAttempt"] == nil) || [arguments[@"allowJitAttempt"] boolValue];
    NSString* jitSkipReason = nil;
    NSData* pairingData = nil;
    if (!allowJitAttempt) {
      jitSkipReason = @"localdevvpn_unavailable";
    } else if (@available(iOS 17.4, *)) {
      if (!DOLHostHasGetTaskAllow()) {
        jitSkipReason = @"entitlement_missing";
      } else if (pairingPath.length == 0) {
        jitSkipReason = @"pairing_missing";
      } else {
        pairingData = [[NSData alloc] initWithContentsOfFile:pairingPath options:NSDataReadingMappedIfSafe error:nil];
        if (pairingData.length == 0) {
          jitSkipReason = @"pairing_missing";
        }
      }
    } else {
      jitSkipReason = @"unsupported_ios";
    }
    if (jitSkipReason.length > 0) {
      state[@"jitFallbackReason"] = jitSkipReason;
      DOLAppendJSONLog(logPath, @"jit.fallback_to_cir",
                       @"JIT prerequisites are unavailable; launching directly with CachedInterpreter (CIR).",
                       @{ @"reason" : jitSkipReason, @"wiiMenu" : @(wiiMenu), @"raEnabled" : @(raEnabled) });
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
      }
    }
    self.activeDisplayProfile=DOLFrameProfile();
    if (DOLRestoreDisplayTrial(userDirectory)) {
      NSArray* clearedLegacyKeys = @[];
      const BOOL normalized = DOLNormalizeModernMetalDefaults(userDirectory, &clearedLegacyKeys);
      NSDictionary<NSString*, NSString*>* coreIdentity = DOLBundledCoreIdentity();
      DOLAppendJSONLog(logPath, @"metal.modern_defaults",
                       @"Modernized native Metal backend defaults checked before boot.",
                       @{
                         @"normalized": @(normalized),
                         @"clearedLegacyKeys": clearedLegacyKeys ?: @[],
                         @"metalFxSpatialSupported": @(DOLMetalFXSpatialSupported()),
                         @"metalFxFrameGenSupported": @(DOLMetalFXFrameGenSupported()),
                         @"dolphinCoreCommit": coreIdentity[@"commit"] ?: @"unknown",
                         @"dolphinCoreSha256": coreIdentity[@"sha256"] ?: @"unknown",
                       });
    }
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
    if (DOLNetPlayABI() > 0 && userDirectory.length > 0) {
      NSString* dolphinRoot = [userDirectory stringByDeletingLastPathComponent];
      NSString* gcLib = [[dolphinRoot stringByAppendingPathComponent:@"Library"] stringByAppendingPathComponent:@"gc"];
      NSString* wiiLib = [[dolphinRoot stringByAppendingPathComponent:@"Library"] stringByAppendingPathComponent:@"wii"];
      DOLNetPlaySetLibraryRoots(gcLib, wiiLib);
    }
    // The core receives explicit policy before boot. Its native token login,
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

    if (jitSkipReason.length == 0 && pairingData.length > 0) {
      NSString* jitFallbackStage = nil;
      NSString* jitFallbackMessage = nil;
      DOLHelperSession* helper = nil;
      do {
        NSError* helperError = nil;
        helper = [[DOLHelperSession alloc] initWithLogPath:logPath error:&helperError];
        if (helper == nil) {
          jitFallbackStage = @"stikjit.helper_socket_failed";
          jitFallbackMessage = helperError.localizedDescription ?: @"Could not prepare the Dolphin JIT helper.";
          break;
        }
        self.helperSession = helper;
        [helper startReader];
        if (!DOLLaunchHelper(helper, pairingData, logPath, &helperError)) {
          jitFallbackStage = @"stikjit.helper_launch_failed";
          jitFallbackMessage = helperError.localizedDescription ?: @"Could not launch the embedded Dolphin JIT helper.";
          break;
        }
        if (![helper waitUntilConnected:kHelperLaunchTimeout]) {
          jitFallbackStage = @"stikjit.not_connected";
          jitFallbackMessage = helper.finalMessage.length > 0
                                   ? helper.finalMessage
                                   : @"The embedded StikJIT helper did not connect.";
          break;
        }
        state[@"stikjitConnected"] = @YES;
        DOLAppendJSONLog(logPath, @"stikjit.connected", @"Embedded StikJIT helper connected.", nil);

        if (!DOLWaitForFreshDebuggerAttach(helper, kDebuggerAttachTimeout)) {
          jitFallbackStage = @"stikjit.pid_attach_failed";
          jitFallbackMessage = helper.finalMessage.length > 0
                                   ? helper.finalMessage
                                   : @"StikJIT did not confirm a fresh attachment to this RewindBox session before timeout.";
          break;
        }
        state[@"pidAttached"] = @YES;
        DOLAppendJSONLog(logPath, @"stikjit.pid_attached",
                         @"The Dolphin legacy script is attached to the RewindBox PID.",
                         @{ @"pid" : @(getpid()) });

        int32_t jitFlags = neostation_dolphin_prepare_legacy_jit(logPath.fileSystemRepresentation);
        if ((jitFlags & 0x1) != 0) state[@"legacyHandshakeValidated"] = @YES;
        if ((jitFlags & 0x2) != 0) state[@"executableMemoryValidated"] = @YES;

        const BOOL helperFinished = [helper waitUntilFinished:kLegacyCompletionTimeout] && helper.success;
        state[@"logs"] = helper.logs ?: @[];
        if ((jitFlags & 0x1) == 0) {
          jitFallbackStage = helperFinished ? @"stikjit.legacy_handshake_failed" : @"stikjit.legacy_completion_failed";
          jitFallbackMessage = helper.finalMessage.length > 0
                                   ? helper.finalMessage
                                   : @"The legacy BRK #0x69 handshake did not return successfully.";
          break;
        }
        if ((jitFlags & 0x2) == 0) {
          jitFallbackStage = @"jit.executable_probe_failed";
          jitFallbackMessage = @"The executable memory probe did not execute the generated ARM64 code.";
          break;
        }
        if (!helperFinished) {
          DOLAppendJSONLog(logPath, @"stikjit.helper_close_warning",
                           @"Executable probe passed, though StikJIT did not send a clean completion event.",
                           @{ @"detail" : helper.finalMessage ?: @"" });
        }
        DOLAppendJSONLog(logPath, @"jit.executable_probe_passed",
                         @"Executable memory returned the expected ARM64 probe value.", nil);
      } while (NO);

      if (jitFallbackStage.length > 0) {
        if (helper != nil) {
          state[@"logs"] = helper.logs ?: @[];
          [helper close];
        }
        self.helperSession = nil;
        state[@"jitFallbackReason"] = jitFallbackStage;
        DOLAppendJSONLog(logPath, @"jit.fallback_to_cir",
                         @"StikJIT did not complete; continuing with CachedInterpreter (CIR) fallback.",
                         @{
                           @"reason" : jitFallbackStage,
                           @"detail" : jitFallbackMessage ?: @"",
                           @"wiiMenu" : @(wiiMenu),
                           @"raEnabled" : @(raEnabled),
                         });
      }
    }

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
      controller.framePacing.frameGenerationEnabled =
          DOLMetalFXFrameGenSupported() && DOLReadSavedMetalFXFrameGen(self.activeUserDirectory);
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
      controller.netplayHandler = ^{ [weakSelf presentNetPlaySheet]; };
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
      __weak DOLDolphinViewController* weakTranslationController = controller;
      controller.translationSession = [RBTranslationSessionHandle
          attachWithEngineId:@"dolphin"
                      gameId:controller.touchGameKey.length ? controller.touchGameKey : self.activeGameTitle
                   gameTitle:self.activeGameTitle
                      locale:self.menuLabels[@"__locale"]
            overlayContainer:controller.view
          renderViewProvider:^UIView* {
            DOLDolphinViewController* strongOwner = weakTranslationController;
            return strongOwner.metalView;
          }
          screenDescriptorsProvider:nil];
      metalReady = controller.metalView.device != nil && [controller.metalView.device newCommandQueue] != nil;
      layer = (CAMetalLayer*)controller.metalView.layer;
      // Use the attached frontend screen. A not-yet-presented MTKView may
      // still report a 1x layer scale before UIKit attaches it to that screen.
      metalScale = root.view.window.screen.scale;
      if (!metalReady) return;
      // The application mask follows the session BEFORE it is presented, so
      // portrait-only skins open upright and sessions without a landscape-only
      // skin can rotate freely between portrait and landscape (overriding
      // RewindBox's landscape-only Flutter menu). Released in dismissal
      // completion (cleanupSharedResourcesAndUI), also after a failure.
      DOLOrientationSetGameMask([controller skinOrientationMask]);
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
    {
      NSString* documentsDir =
          NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
      if (documentsDir.length > 0) {
        NSString* crashDir =
            [[documentsDir stringByAppendingPathComponent:@"Diagnostics"]
                stringByAppendingPathComponent:@"Dolphin"];
        [NSFileManager.defaultManager createDirectoryAtPath:crashDir
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:nil];
        NSString* crashPath = [crashDir stringByAppendingPathComponent:@"Dolphin-crash.log"];
        DolphinCrashJournalInstall(crashPath.fileSystemRepresentation);
        DolphinCrashJournalSetSessionActive(1);
        NSString* dualCoreText = @"unknown";
        if (userDirectory.length > 0) {
          NSString* iniPath =
              [[userDirectory stringByAppendingPathComponent:@"Config"]
                  stringByAppendingPathComponent:@"Dolphin.ini"];
          NSString* ini = [NSString stringWithContentsOfFile:iniPath
                                                    encoding:NSUTF8StringEncoding
                                                       error:nil];
          if (ini.length > 0) {
            for (NSString* line in [ini componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
              NSString* trimmed = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
              if ([trimmed hasPrefix:@"CPUThread"]) {
                NSRange eq = [trimmed rangeOfString:@"="];
                if (eq.location != NSNotFound) {
                  NSString* val = [[trimmed substringFromIndex:eq.location + 1]
                      stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                  dualCoreText = val.lowercaseString;
                  break;
                }
              }
            }
          }
        }
        NSString* note = [NSString stringWithFormat:@"session start system=%@ gameId=%@ title=%@ dualCore=%@ wiiMenu=%d",
                          system ?: @"", self.activeDisplayGameId ?: @"",
                          self.activeGameTitle ?: @"", dualCoreText, wiiMenu ? 1 : 0];
        DolphinCrashJournalNote(note.UTF8String);
      }
    }
    int32_t launchFlags = wiiMenu
        ? neostation_dolphin_launch_wii_menu((__bridge void*)layer, metalScale, logPath.fileSystemRepresentation)
        : neostation_dolphin_launch(gamePath.fileSystemRepresentation, system.UTF8String,
                                    (__bridge void*)layer, metalScale, logPath.fileSystemRepresentation);
    const BOOL jitInitialized = (launchFlags & 0x1) != 0;
    const BOOL metalInitialized = (launchFlags & 0x2) != 0;
    const BOOL gameSubmitted = (launchFlags & 0x4) != 0;
    const BOOL cirInitialized = (launchFlags & 0x8) != 0;
    if (jitInitialized) state[@"jitArm64Initialized"] = @YES;
    if (cirInitialized) state[@"cachedInterpreterInitialized"] = @YES;
    if (metalInitialized) state[@"metalInitialized"] = @YES;
    if (gameSubmitted) state[@"gameSubmitted"] = @YES;
    NSString* activeCpuCore = jitInitialized ? @"JITARM64" : (cirInitialized ? @"CachedInterpreter (CIR)" : @"");
    state[@"cpuCore"] = activeCpuCore;
    if (jitInitialized) state[@"jitFallbackReason"] = @"";
    if (activeCpuCore.length > 0) {
      NSString* coreNote = [NSString stringWithFormat:@"cpuCore=%@ metal=%d gameSubmitted=%d",
                            activeCpuCore, metalInitialized ? 1 : 0, gameSubmitted ? 1 : 0];
      DolphinCrashJournalNote(coreNote.UTF8String);
    }

    if (!jitInitialized && !cirInitialized) {
      fail(@"cpu.initialize_failed", @"Dolphin could not initialize JITARM64 or CachedInterpreter (CIR).");
      return [self finishFailedLaunch:state];
    }
    if (!metalInitialized) {
      fail(@"metal.initialize_failed", @"Dolphin did not initialize its Metal presenter.");
      return [self finishFailedLaunch:state];
    }
    if (!gameSubmitted) {
      fail(@"core.game_not_submitted", @"The validated image was not submitted to the Dolphin core.");
      return [self finishFailedLaunch:state];
    }

    if (!wiiMenu) {
      @try {
        const bool preloaded = DOLApplyPreloadedControllerProfileIfNeededOnRuntime(self.activeDisplayGameId, self.activeGameTitle);
        if (self.wiiSession) {
          NSDictionary* diag = DOLReadControllerBindingsDiagnosticsOnRuntime(0);
          if (preloaded) {
            DOLAppendJSONLog(logPath, @"input.controller_profile_preloaded",
                             @"Preloaded Wii controller profile for this game.",
                             diag ?: @{ @"gameId": self.activeDisplayGameId ?: @"",
                                        @"gameTitle": self.activeGameTitle ?: @"" });
          } else if (diag) {
            DOLAppendJSONLog(logPath, @"input.controller_bindings",
                             @"Active Wii/GC physical controller bindings at launch.",
                             diag);
          }
        }
        NSDictionary* multiDiag = DOLReadMultiSlotControllerDiagnosticsOnRuntime();
        if (multiDiag) {
          DOLAppendJSONLog(logPath, @"input.multiplayer_state",
                           @"Active 1-4 player GC/Wii controller assignments and ports at launch.",
                           multiDiag);
        }
      } @catch (NSException* exception) {
      }
    }

    state[@"success"] = @YES;
    state[@"message"] = jitInitialized
        ? @"Dolphin JITARM64 and Metal are ready; the game was submitted."
        : @"Dolphin CachedInterpreter (CIR) and Metal are ready; the game was submitted.";
    DOLAppendJSONLog(logPath, @"launch.authorized",
                     jitInitialized
                         ? @"Dolphin launched with JITARM64 and Metal."
                         : @"Dolphin launched with CachedInterpreter (CIR) fallback and Metal.",
                     @{
                       @"system" : system,
                       @"pid" : @(getpid()),
                       @"cpuCore" : activeCpuCore,
                       @"jitActive" : @(jitInitialized),
                       @"cirActive" : @(cirInitialized),
                       @"jitFallbackReason" : state[@"jitFallbackReason"] ?: @"",
                       @"wiiMenu" : @(wiiMenu),
                       @"raEnabled" : @(raEnabled),
                     });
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
        [strong markControllersChanged];
        // Back on the iPhone: the skin's screen takes the game again.
        if (!active) [strong placeRenderSurface];
        NSInteger livePads = 0;
        for (GCController* gc in [GCController controllers]) {
          if (gc.extendedGamepad != nil || gc.microGamepad != nil) ++livePads;
        }
        DOLAppendJSONLog(logPath, active ? @"display.external_started" : @"display.external_stopped",
                         active ? @"Game drawn on the external screen; controls stay on the iPhone."
                                : @"Game drawn on the iPhone again.",
                         @{ @"physicalControllers": @(livePads) });
      };
      controller.externalDisplay = external;
      [external start];
    });
    // The game is running: from now on the hub may announce its RA status.
    [self registerAchievementStatusPresenterForController:controller logPath:logPath];
    if (self.liveTelemetryGeneration != 0) {
      RBLiveTelemetryEndSession(self.liveTelemetryGeneration);
      self.liveTelemetryGeneration = 0;
    }
    self.lastLiveTelemetryAt = 0;
    self.lastPerfLogAt = 0;
    NSString* telemetryTitleId = self.activeDisplayGameId.length
        ? self.activeDisplayGameId
        : (self.activeGamePath.lastPathComponent ?: @"dolphin");
    self.liveTelemetryGeneration = RBLiveTelemetryBeginSession(
        @"dolphin",
        @"metal",
        telemetryTitleId,
        self.activeGameTitle.length ? self.activeGameTitle : telemetryTitleId,
        @"Dolphin/Dolphin-telemetry.jsonl",
        @"fps,vps,speed_percent,frame_time_ms,render_passes,draw_calls,thermal,memory_footprint_mb");
    [self startRunningMonitor];
    @synchronized(self) { self.launchInProgress = NO; }
    return state;
  } @catch (NSException* exception) {
    fail(@"native.exception", exception.reason ?: @"Unknown native Dolphin exception.");
    return [self finishFailedLaunch:state];
  }
}

- (void)presentNetPlaySheet {
  if (self.launchInProgress || self.stopInProgress || self.menuOpening || self.sessionMenu ||
      self.netplaySheet || !self.dolphinController) return;
  if (self.dolphinController.touchEditing) return;
  if (DOLNetPlayABI() <= 0) return;
  self.menuOpening = YES;
  self.pausedForBackground = NO;
  neostation_dolphin_release_touches();
  self.dolphinController.touchOverlay.userInteractionEnabled = NO;
  self.dolphinController.touchOverlay.hidden = YES;
  DOLDolphinViewController* owner = self.dolphinController;
  __weak DolphinInternalBridgePlugin* weakSelf = self;
  dispatch_async(_runtimeQueue, ^{
    NSDictionary* live = DOLNetPlayState();
    const BOOL inNetPlayGame = [live[@"inGame"] boolValue];
    // Pause solo gameplay while browsing/hosting Netplay; never pause an active NetPlay match.
    if (!inNetPlayGame) neostation_dolphin_set_paused(1);
    dispatch_async(dispatch_get_main_queue(), ^{
      DolphinInternalBridgePlugin* strongSelf = weakSelf;
      if (!strongSelf) return;
      strongSelf.menuOpening = NO;
      if (strongSelf.stopInProgress || strongSelf.dolphinController != owner) {
        owner.touchOverlay.userInteractionEnabled = YES;
        [owner applyTouchVisibility];
        return;
      }
      DolphinNetPlaySheet* sheet = [[DolphinNetPlaySheet alloc] init];
      sheet.labels = strongSelf.menuLabels;
      sheet.currentGamePath = strongSelf.activeGamePath;
      sheet.currentGameTitle = strongSelf.activeGameTitle;
      sheet.currentWii = strongSelf.wiiSession;
      sheet.fetchVersion = ^(void (^completion)(NSDictionary*)) {
        DolphinInternalBridgePlugin* b = weakSelf;
        if (!b) { completion(nil); return; }
        dispatch_async(b->_netplayNetworkQueue, ^{ completion(DOLNetPlayVersion()); });
      };
      sheet.fetchLocalGames = ^(void (^completion)(NSArray<NSDictionary*>*)) {
        DolphinInternalBridgePlugin* b = weakSelf;
        if (!b) { completion(@[]); return; }
        dispatch_async(b->_netplayNetworkQueue, ^{
          NSDictionary* res = DOLNetPlayListLocalGames();
          completion([res[@"games"] isKindOfClass:NSArray.class] ? res[@"games"] : @[]);
        });
      };
      sheet.fetchPublicSessions = ^(NSDictionary* filters, void (^completion)(NSDictionary*)) {
        DolphinInternalBridgePlugin* b = weakSelf;
        if (!b) { completion(nil); return; }
        dispatch_async(b->_netplayNetworkQueue, ^{ completion(DOLNetPlayIndexList(filters)); });
      };
      sheet.decryptSessionId = ^(NSString* sid, NSString* pw, void (^completion)(NSString*)) {
        DolphinInternalBridgePlugin* b = weakSelf;
        if (!b) { completion(nil); return; }
        dispatch_async(b->_netplayNetworkQueue, ^{
          NSDictionary* res = DOLNetPlayDecryptSessionId(sid, pw);
          completion([res[@"ok"] boolValue] ? res[@"serverId"] : nil);
        });
      };
      sheet.hostRoom = ^(NSDictionary* cfg, void (^completion)(BOOL, NSString*)) {
        DolphinInternalBridgePlugin* b = weakSelf;
        if (!b) { completion(NO, @"unavailable"); return; }
        dispatch_async(b->_netplayNetworkQueue, ^{
          NSDictionary* res = DOLNetPlayHost(cfg);
          completion([res[@"ok"] boolValue], res[@"error"] ?: @"");
        });
      };
      sheet.joinRoom = ^(NSDictionary* cfg, void (^completion)(BOOL, NSString*)) {
        DolphinInternalBridgePlugin* b = weakSelf;
        if (!b) { completion(NO, @"unavailable"); return; }
        dispatch_async(b->_netplayNetworkQueue, ^{
          NSDictionary* res = DOLNetPlayJoin(cfg);
          completion([res[@"ok"] boolValue], res[@"error"] ?: @"");
        });
      };
      sheet.readState = ^(void (^completion)(NSDictionary*)) {
        DolphinInternalBridgePlugin* b = weakSelf;
        if (!b) { completion(nil); return; }
        dispatch_async(b->_netplayNetworkQueue, ^{ completion(DOLNetPlayState()); });
      };
      sheet.sendCommand = ^(NSDictionary* cmd, void (^completion)(BOOL, NSString*)) {
        DolphinInternalBridgePlugin* b = weakSelf;
        if (!b) { completion(NO, @"unavailable"); return; }
        dispatch_async(b->_netplayNetworkQueue, ^{
          NSDictionary* res = DOLNetPlayCommand(cmd);
          completion([res[@"ok"] boolValue], res[@"error"] ?: @"");
        });
      };
      sheet.leaveRoom = ^(void (^completion)(BOOL)) {
        DolphinInternalBridgePlugin* b = weakSelf;
        if (!b) { completion(NO); return; }
        dispatch_async(b->_netplayNetworkQueue, ^{ completion(DOLNetPlayLeave() != 0); });
      };
      sheet.closeRequested = ^{
        DolphinInternalBridgePlugin* b = weakSelf;
        if (!b || !b.netplaySheet) return;
        DOLSessionNavigationController* nav = b.netplaySheet;
        [nav markIntentionalDismiss];
        [RBMenuGamepadNavigator detachFromMenuRoot:nav];
        b.netplaySheet = nil;
        UIViewController* presenter = nav.presentingViewController;
        [(presenter ?: nav) dismissViewControllerAnimated:YES completion:^{
          if (b.stopInProgress || b.dolphinController != owner) return;
          [owner refreshTouchVisibility];
          owner.touchOverlay.userInteractionEnabled = YES;
          [owner applyTouchVisibility];
          dispatch_async(b->_runtimeQueue, ^{
            if (neostation_dolphin_is_running() != 0) neostation_dolphin_set_paused(0);
          });
        }];
      };
      DOLSessionNavigationController* nav = [[DOLSessionNavigationController alloc] initWithRootViewController:sheet];
      nav.modalPresentationStyle = UIModalPresentationOverFullScreen;
      nav.modalInPresentation = YES;
      nav.presentationController.delegate = nav;
      __weak DOLSessionNavigationController* weakNav = nav;
      nav.onUnexpectedDismiss = ^{
        DolphinInternalBridgePlugin* b = weakSelf;
        if (!b) return;
        DOLSessionNavigationController* dismissedNav = weakNav;
        if (dismissedNav) [RBMenuGamepadNavigator detachFromMenuRoot:dismissedNav];
        if (b.netplaySheet == dismissedNav || dismissedNav == nil) b.netplaySheet = nil;
        b.menuOpening = NO;
        if (b.stopInProgress || b.dolphinController != owner) return;
        [owner refreshTouchVisibility];
        owner.touchOverlay.userInteractionEnabled = YES;
        [owner applyTouchVisibility];
        dispatch_async(b->_runtimeQueue, ^{
          if (neostation_dolphin_is_running() != 0) neostation_dolphin_set_paused(0);
        });
      };
      strongSelf.netplaySheet = nav;
      [owner presentViewController:nav animated:YES completion:nil];
      __weak DolphinNetPlaySheet* weakSheet = sheet;
      [RBMenuGamepadNavigator attachToMenuRoot:nav onRequestClose:^{
        DolphinNetPlaySheet* s = weakSheet;
        if (s.closeRequested) s.closeRequested();
      }];
    });
  });
}

- (void)presentSessionMenu {
  if (self.launchInProgress || self.stopInProgress || self.menuOpening || self.sessionMenu || self.netplaySheet || !self.dolphinController) return;
  if (self.dolphinController.touchEditing) return;
  self.menuOpening = YES;
  self.pausedForBackground = NO;
  neostation_dolphin_release_touches();
  self.dolphinController.touchOverlay.userInteractionEnabled = NO;
  self.dolphinController.touchOverlay.hidden = YES;
  DOLAppendJSONLog(self.activeLogPath ?: @"", @"menu.open.begin", @"Opening in-game settings.", nil);
  DOLDolphinViewController* owner = self.dolphinController;
  __weak DolphinInternalBridgePlugin* weakSelf = self;
  dispatch_async(_runtimeQueue, ^{
    NSDictionary* npState = DOLNetPlayABI() > 0 ? DOLNetPlayState() : nil;
    const BOOL netplayInGame = [npState[@"inGame"] boolValue];
    const BOOL paused = netplayInGame ? YES : (neostation_dolphin_set_paused(1) != 0);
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
      menu.slot = owner.lastControlsSlot;
      __weak DOLDolphinViewController* weakSlotOwner = owner;
      menu.onSlotChanged = ^(NSInteger newSlot) {
        if (newSlot >= 0 && newSlot <= 3) weakSlotOwner.lastControlsSlot = newSlot;
      };
      menu.gameTitle = strongSelf.activeGameTitle;
      menu.gameId = strongSelf.activeDisplayGameId;
      menu.stateActionsAvailable = !strongSelf.systemMenuSession && !netplayInGame;
      [owner.translationSession setPaused:YES];
      if (owner.translationSession != nil) {
        NSString* trGameId = owner.touchGameKey.length ? owner.touchGameKey : strongSelf.activeGameTitle;
        NSString* trLocale = strongSelf.menuLabels[@"__locale"];
        __weak DOLDolphinViewController* weakTrOwner = owner;
        __weak DolphinSessionMenu* weakTrMenu = menu;
        menu.makeTranslationSettings = ^UIViewController* {
          return [weakTrOwner.translationSession
              makeSettingsViewControllerWithOnDismiss:nil
                                     onCloseAndResume:^{
                                       DolphinSessionMenu* m = weakTrMenu;
                                       if (m.resumeGame) m.resumeGame();
                                     }];
        };
        menu.readTranslationSummary = ^NSString* {
          return RBTranslationMenuSummary(trGameId, trLocale);
        };
      }
      NSDictionary* raConfig = strongSelf.achievementConfiguration;
      if (!strongSelf.systemMenuSession && raConfig && [raConfig[@"enabled"] boolValue] &&
          [raConfig[@"supported"] boolValue]) {
        NSString* raLocale = strongSelf.menuLabels[@"__locale"];
        NSString* raGameTitle = strongSelf.activeGameTitle;
        __weak DolphinSessionMenu* weakRaMenu = menu;
        menu.achievementsTitle = RBAchievementMenuTitle(raLocale);
        menu.readAchievementsSummary = ^NSString* {
          NSDictionary* state = weakSelf.lastAchievementState;
          NSInteger total = [state[@"totalCount"] integerValue];
          if (total <= 0) return nil;
          NSInteger unlocked = [state[@"unlockedCount"] integerValue];
          return [NSString stringWithFormat:@"%ld/%ld", (long)unlocked, (long)total];
        };
        menu.makeAchievementsList = ^UIViewController* {
          DolphinInternalBridgePlugin* bridge = weakSelf;
          NSMutableArray<NSDictionary*>* items = [NSMutableArray array];
          if (bridge) {
            for (NSNumber* achId in bridge.achievementOrder) {
              NSDictionary* entry = bridge.achievementCatalog[achId];
              if (entry) [items addObject:[entry copy]];
            }
          }
          NSDictionary* state = bridge.lastAchievementState;
          NSInteger total = [state[@"totalCount"] integerValue];
          NSInteger unlocked = [state[@"unlockedCount"] integerValue];
          NSString* summary = total > 0
              ? [NSString stringWithFormat:@"%ld/%ld", (long)unlocked, (long)total] : nil;
          return RBAchievementCreateListController(raGameTitle ?: @"", summary, items, raLocale, ^{
            DolphinSessionMenu* m = weakRaMenu;
            if (m.resumeGame) m.resumeGame();
          });
        };
      }
      if (DOLNetPlayABI() > 0) {
        menu.openNetPlay = ^{
          DolphinInternalBridgePlugin* bridge = weakSelf;
          if (!bridge || bridge.stopInProgress || bridge.menuOpening || !bridge.sessionMenu ||
              bridge.dolphinController != owner) return;
          bridge.menuOpening = YES;
          DOLSessionNavigationController* nav = bridge.sessionMenu;
          [nav markIntentionalDismiss];
          [RBMenuGamepadNavigator detachFromMenuRoot:nav];
          UIViewController* presenter = nav.presentingViewController;
          [(presenter ?: nav) dismissViewControllerAnimated:YES completion:^{
            bridge.sessionMenu = nil;
            bridge.menuOpening = NO;
            [bridge presentNetPlaySheet];
          }];
        };
        menu.readNetPlayButtonHidden = ^BOOL { return DOLNetPlayButtonHidden(); };
        menu.setNetPlayButtonHidden = ^(BOOL hidden) { DOLSetNetPlayButtonHidden(hidden); };
      }
      // Build 484: Touch controls page. The editor replaces the menu while
      // the game stays paused; closing it resumes the game like Resume.
      if (owner.touchLayout) {
        menu.openTouchEditor = ^{
          DolphinInternalBridgePlugin* bridge = weakSelf;
          if (!bridge || bridge.stopInProgress || bridge.menuOpening || !bridge.sessionMenu ||
              bridge.dolphinController != owner) return;
          bridge.menuOpening = YES;
          DOLSessionNavigationController* nav = bridge.sessionMenu;
          [nav markIntentionalDismiss];
          [RBMenuGamepadNavigator detachFromMenuRoot:nav];
          UIViewController* presenter = nav.presentingViewController;
          [(presenter ?: nav) dismissViewControllerAnimated:YES completion:^{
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
        menu.readTouchHapticsEnabled = ^BOOL {
          return [NSUserDefaults.standardUserDefaults boolForKey:@"NeoStation.Dolphin.TouchHapticsEnabled"];
        };
        menu.setTouchHapticsEnabled = ^(BOOL enabled) {
          [NSUserDefaults.standardUserDefaults setBool:enabled forKey:@"NeoStation.Dolphin.TouchHapticsEnabled"];
        };
        NSString* skinGameKey = owner.touchGameKey;
        NSString* skinLocale = strongSelf.menuLabels[@"__locale"] ?: @"en";
        BOOL skinIsFr = [[skinLocale lowercaseString] hasPrefix:@"fr"];
        __weak DOLDolphinViewController* weakSkinOwner = owner;
        BOOL (^isValidSkinId)(NSString*) = ^BOOL(NSString* ident) {
          if (![ident isKindOfClass:NSString.class] || ident.length == 0 || ident.length > 128) return NO;
          if ([ident isEqualToString:@"default"]) return NO;
          NSCharacterSet* allowed = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz0123456789-"];
          return [ident rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound;
        };
        menu.readSkinChoices = ^NSArray<NSDictionary*>* {
          NSString* docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
          if (!docs.length) return @[];
          NSString* libretro = [docs stringByAppendingPathComponent:@"Libretro"];
          NSString* selectionPath = [[libretro stringByAppendingPathComponent:@"Config/Frontend"]
              stringByAppendingPathComponent:[touchConsole stringByAppendingString:@".json"]];
          NSData* selData = [NSData dataWithContentsOfFile:selectionPath];
          id selObj = selData.length ? [NSJSONSerialization JSONObjectWithData:selData options:0 error:nil] : nil;
          NSDictionary* sel = [selObj isKindOfClass:NSDictionary.class] ? selObj : @{};
          NSString* (^selectedFor)(NSString*) = ^NSString*(NSString* orientation) {
            NSString* key = [@"skin." stringByAppendingString:orientation];
            id value = nil;
            NSDictionary* games = [sel[@"games"] isKindOfClass:NSDictionary.class] ? sel[@"games"] : nil;
            if (skinGameKey.length && [games[skinGameKey] isKindOfClass:NSDictionary.class]) value = games[skinGameKey][key];
            if (value == nil && [sel[@"console"] isKindOfClass:NSDictionary.class]) value = sel[@"console"][key];
            return isValidSkinId(value) ? value : nil;
          };
          NSString* activePortrait = selectedFor(@"portrait");
          NSString* activeLandscape = selectedFor(@"landscape");
          NSString* activeId = activeLandscape ?: activePortrait;
          NSMutableArray<NSDictionary*>* entries = [NSMutableArray array];
          NSString* skinsDir = [libretro stringByAppendingPathComponent:@"Skins"];
          NSFileManager* fm = NSFileManager.defaultManager;
          for (NSString* ident in [[fm contentsOfDirectoryAtPath:skinsDir error:nil] sortedArrayUsingSelector:@selector(localizedStandardCompare:)]) {
            if (!isValidSkinId(ident)) continue;
            NSString* infoPath = [[skinsDir stringByAppendingPathComponent:ident] stringByAppendingPathComponent:@"info.json"];
            NSData* infoData = [NSData dataWithContentsOfFile:infoPath];
            id infoObj = infoData.length ? [NSJSONSerialization JSONObjectWithData:infoData options:0 error:nil] : nil;
            if (![infoObj isKindOfClass:NSDictionary.class]) continue;
            NSString* consoleId = DOLSkinConsoleOfGameType(infoObj[@"gameTypeIdentifier"]);
            if (![consoleId isEqualToString:touchConsole]) continue;
            NSDictionary* reps = [infoObj[@"representations"] isKindOfClass:NSDictionary.class] ? infoObj[@"representations"] : @{};
            BOOL hasPortrait = NO, hasLandscape = NO;
            for (NSString* dev in @[@"iphone", @"ipad"]) {
              NSDictionary* byDisp = [reps[dev] isKindOfClass:NSDictionary.class] ? reps[dev] : nil;
              for (NSString* disp in @[@"edgeToEdge", @"standard", @"splitView"]) {
                NSDictionary* byOri = [byDisp[disp] isKindOfClass:NSDictionary.class] ? byDisp[disp] : nil;
                if ([byOri[@"portrait"] isKindOfClass:NSDictionary.class]) hasPortrait = YES;
                if ([byOri[@"landscape"] isKindOfClass:NSDictionary.class]) hasLandscape = YES;
              }
            }
            if (!hasPortrait && !hasLandscape) continue;
            NSString* name = ([infoObj[@"name"] isKindOfClass:NSString.class] && [infoObj[@"name"] length]) ? infoObj[@"name"] : ident;
            NSString* oriLabel = (hasPortrait && hasLandscape)
                ? (skinIsFr ? @"Portrait · Paysage" : @"Portrait · Landscape")
                : (hasPortrait ? @"Portrait" : (skinIsFr ? @"Paysage" : @"Landscape"));
            BOOL selected = (activeId != nil && ([ident isEqualToString:activePortrait] || [ident isEqualToString:activeLandscape]));
            [entries addObject:@{
              @"id": ident,
              @"title": name,
              @"subtitle": oriLabel,
              @"selected": @(selected),
              @"hasPortrait": @(hasPortrait),
              @"hasLandscape": @(hasLandscape),
            }];
          }
          [entries sortUsingComparator:^NSComparisonResult(NSDictionary* a, NSDictionary* b) {
            return [a[@"title"] localizedStandardCompare:b[@"title"]];
          }];
          NSMutableArray<NSDictionary*>* result = [NSMutableArray arrayWithObject:@{
            @"id": @"default",
            @"title": skinIsFr ? @"Pad tactile par défaut" : @"Default touch pad",
            @"subtitle": @"DolphiniOS",
            @"selected": @(activeId == nil),
          }];
          [result addObjectsFromArray:entries];
          return result;
        };
        menu.applySkinChoice = ^BOOL(NSString* _Nullable skinId) {
          DolphinInternalBridgePlugin* bridge = weakSelf;
          DOLDolphinViewController* skinOwner = weakSkinOwner;
          if (!bridge || !skinOwner || bridge.stopInProgress || bridge.dolphinController != skinOwner) return NO;
          NSString* docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
          if (!docs.length) return NO;
          NSString* libretro = [docs stringByAppendingPathComponent:@"Libretro"];
          NSString* selectionDir = [libretro stringByAppendingPathComponent:@"Config/Frontend"];
          NSString* selectionPath = [selectionDir stringByAppendingPathComponent:[touchConsole stringByAppendingString:@".json"]];
          NSFileManager* fm = NSFileManager.defaultManager;
          if (![fm createDirectoryAtPath:selectionDir withIntermediateDirectories:YES attributes:nil error:nil]) return NO;
          NSData* existingData = [NSData dataWithContentsOfFile:selectionPath];
          id existingObj = existingData.length ? [NSJSONSerialization JSONObjectWithData:existingData options:0 error:nil] : nil;
          NSMutableDictionary* doc = [existingObj isKindOfClass:NSDictionary.class] ? [existingObj mutableCopy] : [NSMutableDictionary dictionary];
          NSMutableDictionary* consoleMap = [doc[@"console"] isKindOfClass:NSDictionary.class] ? [doc[@"console"] mutableCopy] : [NSMutableDictionary dictionary];
          NSMutableDictionary* gamesMap = [doc[@"games"] isKindOfClass:NSDictionary.class] ? [doc[@"games"] mutableCopy] : [NSMutableDictionary dictionary];
          NSString* chosen = (skinId.length && ![skinId isEqualToString:@"default"]) ? skinId : @"default";
          if ([chosen isEqualToString:@"default"]) {
            consoleMap[@"skin.portrait"] = @"default";
            consoleMap[@"skin.landscape"] = @"default";
          } else {
            if (!isValidSkinId(chosen)) return NO;
            NSString* infoPath = [[[libretro stringByAppendingPathComponent:@"Skins"] stringByAppendingPathComponent:chosen]
                stringByAppendingPathComponent:@"info.json"];
            NSData* infoData = [NSData dataWithContentsOfFile:infoPath];
            id infoObj = infoData.length ? [NSJSONSerialization JSONObjectWithData:infoData options:0 error:nil] : nil;
            if (![infoObj isKindOfClass:NSDictionary.class] ||
                ![DOLSkinConsoleOfGameType(infoObj[@"gameTypeIdentifier"]) isEqualToString:touchConsole]) return NO;
            NSDictionary* reps = [infoObj[@"representations"] isKindOfClass:NSDictionary.class] ? infoObj[@"representations"] : @{};
            BOOL hasPortrait = NO, hasLandscape = NO;
            for (NSString* dev in @[@"iphone", @"ipad"]) {
              NSDictionary* byDisp = [reps[dev] isKindOfClass:NSDictionary.class] ? reps[dev] : nil;
              for (NSString* disp in @[@"edgeToEdge", @"standard", @"splitView"]) {
                NSDictionary* byOri = [byDisp[disp] isKindOfClass:NSDictionary.class] ? byDisp[disp] : nil;
                if ([byOri[@"portrait"] isKindOfClass:NSDictionary.class]) hasPortrait = YES;
                if ([byOri[@"landscape"] isKindOfClass:NSDictionary.class]) hasLandscape = YES;
              }
            }
            if (!hasPortrait && !hasLandscape) return NO;
            consoleMap[@"skin.portrait"] = hasPortrait ? chosen : @"default";
            consoleMap[@"skin.landscape"] = hasLandscape ? chosen : @"default";
          }
          if (skinGameKey.length && [gamesMap[skinGameKey] isKindOfClass:NSDictionary.class]) {
            NSMutableDictionary* gameEntry = [gamesMap[skinGameKey] mutableCopy];
            [gameEntry removeObjectForKey:@"skin.portrait"];
            [gameEntry removeObjectForKey:@"skin.landscape"];
            if (gameEntry.count) gamesMap[skinGameKey] = gameEntry;
            else [gamesMap removeObjectForKey:skinGameKey];
          }
          doc[@"console"] = consoleMap;
          doc[@"games"] = gamesMap;
          NSData* outData = [NSJSONSerialization dataWithJSONObject:doc options:NSJSONWritingSortedKeys error:nil];
          if (!outData || ![outData writeToFile:selectionPath options:NSDataWritingAtomic error:nil]) return NO;
          [skinOwner reloadSkinOverlay];
          return YES;
        };
      }
      __weak DolphinSessionMenu* weakTexMenu = menu;
      menu.openDisplaySettings = ^{
        DolphinInternalBridgePlugin* bridge=weakSelf;
        if(!bridge || bridge.stopInProgress || bridge.dolphinController!=owner)return;
        UIViewController* page=[owner.framePacing settingsController];
        if (page.navigationItem.rightBarButtonItem == nil) {
          NSString* resumeTitle = bridge.menuLabels[@"resume"] ?: @"Resume";
          page.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
              initWithPrimaryAction:[UIAction actionWithTitle:resumeTitle image:nil identifier:nil handler:^(__unused UIAction* action) {
                DolphinSessionMenu* m = weakTexMenu;
                if (m.resumeGame) m.resumeGame();
              }]];
          page.navigationItem.rightBarButtonItem.style = UIBarButtonItemStyleDone;
        }
        [bridge.sessionMenu pushViewController:page animated:YES];
      };
      // Open the same post-processing page directly from Graphics. The
      // Display page keeps its shortcut; both use Dolphin's own settings.
      if (owner.framePacing.shaderPage != nil) {
        menu.openShaderSettings = ^{
          DolphinInternalBridgePlugin* bridge=weakSelf;
          if(!bridge || bridge.stopInProgress || bridge.dolphinController!=owner)return;
          UIViewController* page=owner.framePacing.shaderPage();
          if(page) {
            if (page.navigationItem.rightBarButtonItem == nil) {
              NSString* resumeTitle = bridge.menuLabels[@"resume"] ?: @"Resume";
              page.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
                  initWithPrimaryAction:[UIAction actionWithTitle:resumeTitle image:nil identifier:nil handler:^(__unused UIAction* action) {
                    DolphinSessionMenu* m = weakTexMenu;
                    if (m.resumeGame) m.resumeGame();
                  }]];
              page.navigationItem.rightBarButtonItem.style = UIBarButtonItemStyleDone;
            }
            [bridge.sessionMenu pushViewController:page animated:YES];
          }
        };
      }
      menu.openTextureSettings = ^{
        DolphinInternalBridgePlugin* bridge=weakSelf;
        if(!bridge || bridge.stopInProgress || bridge.dolphinController!=owner || bridge.systemMenuSession)return;
        dispatch_async(bridge->_runtimeQueue,^{
          NSDictionary* identity=DOLReadCheatSnapshot();
          dispatch_async(dispatch_get_main_queue(),^{
            if(bridge.stopInProgress || bridge.dolphinController!=owner || !bridge.sessionMenu)return;
            NSString* game=NeoField(identity,@"gameId");
            if(!DOLTextureGame(game) && DOLTextureGame(bridge.activeDisplayGameId)) game=bridge.activeDisplayGameId;
            if(!DOLTextureGame(game))return;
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
            if (page.navigationItem.rightBarButtonItem == nil) {
              NSString* resumeTitle = bridge.menuLabels[@"resume"] ?: @"Resume";
              page.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
                  initWithPrimaryAction:[UIAction actionWithTitle:resumeTitle image:nil identifier:nil handler:^(__unused UIAction* action) {
                    DolphinSessionMenu* m = weakTexMenu;
                    if (m.resumeGame) m.resumeGame();
                  }]];
              page.navigationItem.rightBarButtonItem.style = UIBarButtonItemStyleDone;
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
        // Start directly without downgrading Dolphin's internal resolution.
        [bridge.recorder startWithCompletion:^(NSError* error) {
          if (error) {
            bridge.recordingOperation = NO;
            completion(NO);
          } else if (bridge.stopInProgress || bridge.dolphinController != owner ||
                     UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) {
            [bridge finishRecordingForOwner:owner completion:^(__unused BOOL success) { completion(NO); }];
          } else {
            bridge.recordingOperation = NO;
            completion(YES);
          }
        }];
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
          if (slot >= 0) {
            NSInteger liveGamepadCount = 0;
            for (GCController* gc in [GCController controllers]) {
              if (gc.extendedGamepad != nil || gc.microGamepad != nil) ++liveGamepadCount;
            }
            NSInteger snapshotMfiCount = 0;
            id snapDevices = snapshot[@"devices"];
            if ([snapDevices isKindOfClass:NSArray.class]) {
              for (id item in (NSArray*)snapDevices) {
                if ([item isKindOfClass:NSDictionary.class] &&
                    [item[@"name"] isKindOfClass:NSString.class] &&
                    [(NSString*)item[@"name"] hasPrefix:@"MFi/"]) {
                  ++snapshotMfiCount;
                }
              }
            }
            if (liveGamepadCount != snapshotMfiCount) {
              neostation_dolphin_refresh_controllers();
              char* retryText = neostation_dolphin_menu_snapshot(wii ? 1 : 0, (int32_t)slot);
              if (retryText) {
                NSData* retryData = [[NSString stringWithUTF8String:retryText] dataUsingEncoding:NSUTF8StringEncoding];
                free(retryText);
                id retryDecoded = [NSJSONSerialization JSONObjectWithData:retryData options:0 error:nil];
                if ([retryDecoded isKindOfClass:NSDictionary.class]) snapshot = retryDecoded;
              }
            }
          }
          dispatch_async(dispatch_get_main_queue(), ^{
            if (bridge.stopInProgress || bridge.dolphinController != owner) return;
            if (wii && slot == 0) {
              for (NSDictionary* item in snapshot[@"extensions"])
                if ([item[@"selected"] boolValue]) [owner.touchOverlay updateExtension:item[@"name"]];
            }
            if ([snapshot[@"graphics"] isKindOfClass:NSDictionary.class]) {
              const BOOL fgEnabled = DOLMetalFXFrameGenSupported() &&
                  [snapshot[@"graphics"][@"metalFxFrameGen"] boolValue];
              if (owner.framePacing.frameGenerationEnabled != fgEnabled) {
                owner.framePacing.frameGenerationEnabled = fgEnabled;
                [owner.framePacing refreshPreference];
              }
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
            if (assigned && [request[@"wii"] boolValue]) {
              const int32_t reqSlot = (int32_t)[request[@"slot"] integerValue];
              if (reqSlot == 0) {
                DOLRecordExplicitControllerProfileChoice(bridge.activeDisplayGameId, bridge.activeGameTitle, @"custom");
              } else {
                DOLRecordExplicitControllerProfileChoiceForSlot(bridge.activeDisplayGameId, bridge.activeGameTitle, reqSlot, @"custom");
              }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
              if (!bridge.stopInProgress && bridge.dolphinController == owner) {
                [owner markControllersChanged];
                completion(assigned);
              }
            });
            return;
          }
          if (DOLIsControllerProfileRequest(request)) {
            // Preset Wii controller profile: applies existing device/extension/binding
            // requests with full rollback inline on this runtime queue.
            BOOL applied = NO;
            @try {
              applied = !bridge.stopInProgress && bridge.dolphinController == owner &&
                  DOLApplyControllerProfileRequestOnRuntime(request);
            } @catch (NSException* exception) {
              applied = NO;
            }
            if (applied) {
              const int32_t reqSlot = (int32_t)[request[@"slot"] integerValue];
              NSString* prof = [request[@"profile"] isKindOfClass:NSString.class]
                  ? (NSString*)request[@"profile"] : nil;
              if (reqSlot == 0) {
                DOLRecordExplicitControllerProfileChoice(bridge.activeDisplayGameId, bridge.activeGameTitle, prof);
              } else {
                DOLRecordExplicitControllerProfileChoiceForSlot(bridge.activeDisplayGameId, bridge.activeGameTitle, reqSlot, prof);
              }
            }
            DOLAppendJSONLog(bridge.activeLogPath ?: @"", @"menu.controller_profile",
                applied ? @"Controller profile applied." :
                    @"Controller profile refused or failed; previous bindings restored.", nil);
            dispatch_async(dispatch_get_main_queue(), ^{
              if (!bridge.stopInProgress && bridge.dolphinController == owner) {
                [owner markControllersChanged];
                completion(applied);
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
          if (success && [request[@"kind"] isEqual:@"binding"] &&
              ([request[@"wii"] boolValue] || bridge.wiiSession)) {
            const int32_t reqSlot = (int32_t)[request[@"slot"] integerValue];
            if (reqSlot == 0) {
              DOLRecordExplicitControllerProfileChoice(bridge.activeDisplayGameId, bridge.activeGameTitle, @"custom");
            } else {
              DOLRecordExplicitControllerProfileChoiceForSlot(bridge.activeDisplayGameId, bridge.activeGameTitle, reqSlot, @"custom");
            }
          }
          if (!data) DOLAppendJSONLog(bridge.activeLogPath ?: @"", @"menu.request_rejected",
              @"Invalid Dolphin settings request rejected safely.", nil);
          dispatch_async(dispatch_get_main_queue(), ^{
            if (!bridge.stopInProgress && bridge.dolphinController == owner) {
              if (success && [request[@"kind"] isEqual:@"graphics"] &&
                  [request[@"key"] isEqual:@"metalFxFrameGen"]) {
                owner.framePacing.frameGenerationEnabled =
                    DOLMetalFXFrameGenSupported() && ([request[@"value"] integerValue] != 0);
                [owner.framePacing refreshPreference];
              }
              [owner markControllersChanged];
              completion(success);
            }
          });
        });
      };
      menu.readCheats = ^(void (^completion)(NSDictionary*)) {
        DolphinInternalBridgePlugin* bridge = weakSelf;
        if (!bridge || bridge.stopInProgress || bridge.dolphinController != owner) {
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
        if (!bridge || bridge.stopInProgress || bridge.dolphinController != owner) {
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
        DOLSessionNavigationController* nav = bridge.sessionMenu;
        [nav markIntentionalDismiss];
        [RBMenuGamepadNavigator detachFromMenuRoot:nav];
        UIViewController* presenter = nav.presentingViewController;
        void (^finishResume)(void) = ^{
          bridge.sessionMenu = nil;
          bridge.menuOpening = NO;
          if (bridge.stopInProgress || bridge.dolphinController != owner) return;
          [owner refreshTouchVisibility];
          owner.touchOverlay.userInteractionEnabled = YES;
          [owner applyTouchVisibility];
          [owner.translationSession setPaused:NO];
          [owner.framePacing refreshPreference];
          dispatch_async(bridge->_runtimeQueue, ^{ neostation_dolphin_set_paused(0); });
        };
        if (presenter != nil) {
          [presenter dismissViewControllerAnimated:YES completion:finishResume];
        } else {
          finishResume();
        }
      };
      menu.quitGame = ^{
        DolphinInternalBridgePlugin* bridge = weakSelf;
        if (!bridge || bridge.stopInProgress || bridge.menuOpening) return;
        bridge.stopInProgress = YES;
        bridge.menuOpening = YES;
        [bridge.sessionMenu markIntentionalDismiss];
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
            DOLSessionNavigationController* nav = bridge.sessionMenu;
            [nav markIntentionalDismiss];
            [RBMenuGamepadNavigator detachFromMenuRoot:nav];
            UIViewController* presenter = nav.presentingViewController;
            [(presenter ?: nav) dismissViewControllerAnimated:YES completion:^{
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
      DOLSessionNavigationController* navigation = [[DOLSessionNavigationController alloc] initWithRootViewController:menu];
      // Keep the CAMetalLayer attached to its window throughout presentation.
      navigation.modalPresentationStyle = UIModalPresentationOverFullScreen;
      navigation.modalInPresentation = YES;
      navigation.presentationController.delegate = navigation;
      __weak DOLSessionNavigationController* weakNavigation = navigation;
      navigation.onUnexpectedDismiss = ^{
        DolphinInternalBridgePlugin* bridge = weakSelf;
        if (!bridge) return;
        DOLSessionNavigationController* dismissedNav = weakNavigation;
        if (dismissedNav) [RBMenuGamepadNavigator detachFromMenuRoot:dismissedNav];
        if (bridge.sessionMenu == dismissedNav || dismissedNav == nil) bridge.sessionMenu = nil;
        bridge.menuOpening = NO;
        if (bridge.stopInProgress || bridge.dolphinController != owner) return;
        DOLAppendJSONLog(bridge.activeLogPath ?: @"", @"menu.unexpected_dismiss_recovered",
                         @"In-game menu dismissed outside resumeGame; resuming Dolphin cleanly.", nil);
        [owner refreshTouchVisibility];
        owner.touchOverlay.userInteractionEnabled = YES;
        [owner applyTouchVisibility];
        [owner.translationSession setPaused:NO];
        [owner.framePacing refreshPreference];
        dispatch_async(bridge->_runtimeQueue, ^{ neostation_dolphin_set_paused(0); });
      };
      strongSelf.sessionMenu = navigation;
      [owner presentViewController:navigation animated:YES completion:^{
        DOLAppendJSONLog(strongSelf.activeLogPath ?: @"", @"menu.open.complete", @"In-game menu presented.", nil);
      }];
      [RBMenuGamepadNavigator attachToMenuRoot:navigation onRequestClose:^{
        DolphinSessionMenu* m = weakMenu;
        if (m.resumeGame) m.resumeGame();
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
  DolphinCrashJournalNote("session stopped cleanly");
  DolphinCrashJournalSetSessionActive(0);
  DOLRestoreDisplayTrial(self.activeUserDirectory);
  [self endAchievementSession];
  [self cleanupSharedResourcesAndUI];
  @synchronized(self) { self.launchInProgress = NO; }
  return state;
}

- (void)startRunningMonitor {
  dispatch_async(dispatch_get_main_queue(), ^{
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
      if (strongSelf.monitorPollInProgress) return;
      strongSelf.monitorPollInProgress = YES;
      DOLDolphinViewController* owner = strongSelf.dolphinController;
      const NSUInteger performanceGeneration = owner.performanceGeneration;
      const BOOL liveTelemetryActive =
          strongSelf.liveTelemetryGeneration != 0 && RBLiveTelemetryIsCaptureActive(@"dolphin");
      const BOOL samplePerformance =
          (owner.showingPerformance || owner.framePacing.traceEnabled || liveTelemetryActive) &&
          !strongSelf.sessionMenu && !strongSelf.menuOpening;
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
        const BOOL pollNetPlay = DOLNetPlayABI() > 0 &&
                                 (strongSelf.netplaySheet != nil || strongSelf.netplayBootTransition ||
                                  owner.netplayActive || DOLNetPlayIsActiveFast());
        NSDictionary* npState = pollNetPlay ? DOLNetPlayState() : nil;
        const BOOL npActive = [npState[@"active"] boolValue];
        const BOOL npBootPending = [npState[@"bootPending"] boolValue];
        if (npBootPending && !strongSelf.netplayBootTransition) {
          strongSelf.netplayBootTransition = YES;
          NSString* nextSystem = [npState[@"bootPendingSystem"] isKindOfClass:NSString.class] ? npState[@"bootPendingSystem"] : @"";
          NSString* nextPath = [npState[@"bootPendingPath"] isKindOfClass:NSString.class] ? npState[@"bootPendingPath"] : @"";
          const BOOL booted = DOLNetPlayCommitBoot() != 0;
          strongSelf.netplayBootTransition = NO;
          dispatch_async(dispatch_get_main_queue(), ^{
            if (strongSelf.dolphinController != owner) return;
            strongSelf.monitorPollInProgress = NO;
            owner.netplayActive = npActive;
            if (booted) {
              if (nextPath.length) strongSelf.activeGamePath = nextPath;
              if ([nextSystem isEqualToString:@"wii"] || [nextSystem isEqualToString:@"gc"]) {
                strongSelf.wiiSession = [nextSystem isEqualToString:@"wii"];
                owner.wii = strongSelf.wiiSession;
              }
              if (strongSelf.netplaySheet) {
                DOLSessionNavigationController* nav = strongSelf.netplaySheet;
                [nav markIntentionalDismiss];
                [RBMenuGamepadNavigator detachFromMenuRoot:nav];
                strongSelf.netplaySheet = nil;
                UIViewController* presenter = nav.presentingViewController;
                [(presenter ?: nav) dismissViewControllerAnimated:YES completion:^{
                  [owner refreshTouchVisibility];
                  owner.touchOverlay.userInteractionEnabled = YES;
                  [owner applyTouchVisibility];
                }];
              }
            }
          });
          return;
        }
        if (neostation_dolphin_is_running() == 0) {
          if (npActive || strongSelf.netplayBootTransition) {
            dispatch_async(dispatch_get_main_queue(), ^{
              if (strongSelf.dolphinController != owner) return;
              strongSelf.monitorPollInProgress = NO;
              owner.netplayActive = npActive;
              if ([npState[@"stopPending"] boolValue] && !strongSelf.netplaySheet && !strongSelf.sessionMenu) {
                dispatch_async(strongSelf->_netplayNetworkQueue, ^{
                  DOLNetPlayCommand(@{@"kind": @"clearStopPending"});
                });
                [strongSelf presentNetPlaySheet];
              }
            });
            return;
          }
          [strongSelf stopRuntimeWithReason:@"core_stopped"];
          return;
        }
        [strongSelf publishAchievementState];
        const double inputStart=CACurrentMediaTime();
        const int32_t layout = refreshInput ? neostation_dolphin_refresh_controllers() : 0;
        const double inputMs=refreshInput ? (CACurrentMediaTime()-inputStart)*1000 : 0;
        if (controllersChanged && !strongSelf.systemMenuSession && !strongSelf.stopInProgress) {
          @try {
            const bool preloaded = DOLApplyPreloadedControllerProfileIfNeededOnRuntime(
                strongSelf.activeDisplayGameId, strongSelf.activeGameTitle);
            if (strongSelf.wiiSession) {
              NSDictionary* diag = DOLReadControllerBindingsDiagnosticsOnRuntime(0);
              if (diag && strongSelf.activeLogPath.length) {
                DOLAppendJSONLog(strongSelf.activeLogPath,
                                 preloaded ? @"input.controller_profile_preloaded" : @"input.controller_bindings",
                                 preloaded ? @"Preloaded Wii controller profile on controller change."
                                           : @"Active Wii/GC controller bindings after controller change.",
                                 diag);
              }
            }
            NSDictionary* multiDiag = DOLReadMultiSlotControllerDiagnosticsOnRuntime();
            if (multiDiag) {
              if (strongSelf.activeLogPath.length) {
                DOLAppendJSONLog(strongSelf.activeLogPath, @"input.multiplayer_state",
                                 @"Updated 1-4 player GC/Wii controller assignments and ports.",
                                 multiDiag);
              }
              if (liveTelemetryActive) {
                NSDictionary* multiDiagCopy = [multiDiag copy];
                const uint64_t multiGen = strongSelf.liveTelemetryGeneration;
                dispatch_async(strongSelf->_telemetryQueue, ^{
                  if (![NSJSONSerialization isValidJSONObject:multiDiagCopy]) return;
                  NSData* jd = [NSJSONSerialization dataWithJSONObject:multiDiagCopy options:0 error:nil];
                  NSString* js = jd ? [[NSString alloc] initWithData:jd encoding:NSUTF8StringEncoding] : nil;
                  if (js.length) {
                    RBLiveTelemetryEmitEvent(multiGen, @"input_multiplayer_state", js, nil);
                  }
                });
              }
            }
          } @catch (NSException* exception) {
          }
        }
        __block NSDictionary* performance = nil;
        __block double footprintMB = 0.0;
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
          if (performance) footprintMB = DOLPluginMemoryFootprintMB();
        }
        dispatch_async(dispatch_get_main_queue(), ^{
          if (strongSelf.dolphinController != owner) return;
          strongSelf.monitorPollInProgress = NO;
          if (strongSelf.stopInProgress) return;
          if (owner.netplayActive != npActive) owner.netplayActive = npActive;
          if (layout && strongSelf.wiiSession) {
            [owner.touchOverlay updateExtension:layout == 2 ? @"Classic" : @"Nunchuk"];
            // Legacy pacing polls every 500 ms. Only the controller-change
            // refresh needs requalification; ordinary polls must not truncate
            // a just-started shake or perform another settings snapshot.
            if (controllersChanged) [owner.touchOverlay refreshPhoneShakeRouting];
          }
          NSDictionary* pacingSummary = nil;
          if (performance && !strongSelf.sessionMenu && !strongSelf.menuOpening) {
            const double perfSpeed = [performance[@"speedPercent"] isKindOfClass:NSNumber.class]
                ? [performance[@"speedPercent"] doubleValue] : -1.0;
            [owner.framePacing updateFrameGenerationActive:[performance[@"metalFxFrameGenActive"] boolValue]
                                              speedPercent:perfSpeed];
            if (owner.showingPerformance || owner.framePacing.traceEnabled) {
              [owner.framePacing appendPerformance:performance
                                           inputMs:inputMs
                                         refreshed:refreshInput
                                 memoryFootprintMB:footprintMB];
            }
            // Persist comparable metrics at 1 Hz on the utility telemetry queue
            // (off main thread, reusing the single runtimeQueue footprint query).
            NSString* path = strongSelf.activeLogPath;
            const NSTimeInterval nowMono = NSProcessInfo.processInfo.systemUptime;
            const BOOL perfLogDue =
                path.length > 0 && owner.framePacing.traceEnabled && (nowMono - strongSelf.lastPerfLogAt >= 0.95);
            const BOOL liveTelDue =
                liveTelemetryActive && (nowMono - strongSelf.lastLiveTelemetryAt >= 0.95);
            if (perfLogDue) strongSelf.lastPerfLogAt = nowMono;
            if (liveTelDue) strongSelf.lastLiveTelemetryAt = nowMono;
            if (perfLogDue || liveTelDue) {
              pacingSummary = [owner.framePacing summaryWithMemoryFootprintMB:footprintMB];
              NSDictionary* perfSnapshot = [performance copy];
              NSDictionary* summarySnapshot = [pacingSummary copy];
              NSString* pathCopy = [path copy] ?: @"";
              NSString* gameIdCopy = [owner.framePacing.gameId copy] ?: @"";
              NSString* fallbackGameId = [strongSelf.activeDisplayGameId copy] ?: @"";
              const NSInteger displayProfile = owner.framePacing.activeProfile;
              const NSInteger thermalState = NSProcessInfo.processInfo.thermalState;
              const BOOL wiiFlag = strongSelf.wiiSession;
              const uint64_t telGen = strongSelf.liveTelemetryGeneration;
              dispatch_async(strongSelf->_telemetryQueue, ^{
                @autoreleasepool {
                  NSDictionary<NSString*, NSString*>* coreIdentity = DOLBundledCoreIdentity();
                  if (perfLogDue) {
                    NSMutableDictionary* row = [perfSnapshot mutableCopy];
                    for (NSString* metricKey in @[
                        @"worstFrameTimeMs", @"frameSampleTotal", @"slowSampleTotal",
                        @"verySlowSampleTotal", @"slowFrameThresholdMs", @"verySlowFrameThresholdMs",
                        @"frameTimeP50Ms", @"frameTimeP95Ms", @"frameTimeP99Ms",
                        @"memoryFootprintMB", @"requestedHz", @"frameGenerationEnabled"]) {
                      if (summarySnapshot[metricKey]) row[metricKey] = summarySnapshot[metricKey];
                    }
                    row[@"displayLinkHz"] = summarySnapshot[@"displayLinkCallbackHz"] ?: @0;
                    row[@"displayProfile"] = @(displayProfile);
                    row[@"thermalState"] = @(thermalState);
                    row[@"gameId"] = gameIdCopy;
                    row[@"session"] = pathCopy.lastPathComponent ?: @"";
                    row[@"inputRefreshMs"] = @(inputMs);
                    row[@"inputRefreshed"] = @(refreshInput);
                    row[@"dolphinCoreCommit"] = coreIdentity[@"commit"] ?: @"unknown";
                    row[@"dolphinCoreSha256"] = coreIdentity[@"sha256"] ?: @"unknown";
                    RBLiveDiagnosticAppend(pathCopy.stringByDeletingLastPathComponent,
                        @"Dolphin-performance.jsonl", @"Dolphin", @"performance.sample", row);
                  }
                  if (liveTelDue) {
                    NSMutableDictionary* row = [perfSnapshot mutableCopy];
                    for (NSString* metricKey in @[
                        @"worstFrameTimeMs", @"frameSampleTotal", @"slowSampleTotal",
                        @"verySlowSampleTotal", @"frameTimeP50Ms", @"frameTimeP95Ms",
                        @"frameTimeP99Ms", @"memoryFootprintMB", @"requestedHz",
                        @"frameGenerationEnabled"]) {
                      if (summarySnapshot[metricKey]) row[metricKey] = summarySnapshot[metricKey];
                    }
                    if (summarySnapshot[@"displayLinkCallbackHz"]) {
                      row[@"displayLinkHz"] = summarySnapshot[@"displayLinkCallbackHz"];
                    }
                    row[@"displayProfile"] = @(displayProfile);
                    row[@"thermalState"] = @(thermalState);
                    row[@"gameId"] = gameIdCopy.length ? gameIdCopy : fallbackGameId;
                    row[@"wii"] = @(wiiFlag);
                    row[@"inputRefreshMs"] = @(inputMs);
                    if (coreIdentity[@"commit"]) row[@"dolphinCoreCommit"] = coreIdentity[@"commit"];
                    if (coreIdentity[@"sha256"]) row[@"dolphinCoreSha256"] = coreIdentity[@"sha256"];
                    if ([NSJSONSerialization isValidJSONObject:row]) {
                      NSData* jsonData = [NSJSONSerialization dataWithJSONObject:row options:0 error:nil];
                      NSString* jsonString = jsonData ? [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding] : nil;
                      if (jsonString.length) {
                        RBLiveTelemetryEmitEvent(telGen, @"telemetry_window", jsonString, nil);
                      }
                    }
                  }
                }
              });
            }
          }
          if (performance && owner.showingPerformance && owner.performanceGeneration == performanceGeneration &&
              !strongSelf.sessionMenu && !strongSelf.menuOpening) {
            // Build 442: the overlay also shows the worst sampled frame, the
            // thermal state and the memory footprint of this session.
            if (!pacingSummary) pacingSummary = [owner.framePacing summaryWithMemoryFootprintMB:footprintMB];
            NSMutableDictionary* enriched = [performance mutableCopy];
            for (NSString* metricKey in @[
                @"worstFrameTimeMs", @"frameSampleTotal", @"slowSampleTotal",
                @"verySlowSampleTotal", @"slowFrameThresholdMs", @"verySlowFrameThresholdMs",
                @"frameTimeP50Ms", @"frameTimeP95Ms", @"frameTimeP99Ms", @"memoryFootprintMB"]) {
              if (pacingSummary[metricKey]) enriched[metricKey] = pacingSummary[metricKey];
            }
            if (pacingSummary[@"displayLinkCallbackHz"]) {
              enriched[@"displayLinkHz"] = pacingSummary[@"displayLinkCallbackHz"];
            }
            if (pacingSummary[@"displayLinkIntervalHz"]) {
              enriched[@"displayLinkIntervalHz"] = pacingSummary[@"displayLinkIntervalHz"];
            }
            enriched[@"thermalState"] = @(NSProcessInfo.processInfo.thermalState);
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
    double frameMs = -1.0;
    double fpsVal = 0.0;
    if (DOLLastFrameSampleFast(&frameMs, &fpsVal)) {
      // Lock-free zero-alloc path: no JSON serialization, malloc, or ObjC dictionary churn.
      if (fpsVal <= 0.0 || frameMs < 0.0 || frameMs == previousFrameMs) return;
      previousFrameMs = frameMs;
      [pacing recordFrameTimeMs:frameMs];
      return;
    }
    @autoreleasepool {
      char* json = neostation_dolphin_performance_snapshot();
      if (!json) return;
      NSData* data = [NSData dataWithBytes:json length:strlen(json)];
      free(json);
      id value = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
      if (![value isKindOfClass:NSDictionary.class]) return;
      id last = value[@"lastFrameTimeMs"], fps = value[@"fps"];
      if (![last isKindOfClass:NSNumber.class] || ![fps isKindOfClass:NSNumber.class]) return;
      frameMs = [last doubleValue];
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
  DolphinCrashJournalNote("session stopped cleanly");
  DolphinCrashJournalSetSessionActive(0);
  if (DOLNetPlayABI() > 0) DOLNetPlayLeave();
  const BOOL displayRestored=DOLRestoreDisplayTrial(self.activeUserDirectory);
  DOLAppendJSONLog(logPath,@"display.trial_restored",@"Restored only temporary display keys; kept other settings and cheats.",@{@"success":@(displayRestored)});
  [self.helperSession close];
  self.helperSession = nil;
  [self endAchievementSession];
  [self cleanupSharedResourcesAndUI];
  DOLRelieveHostMemory("after_close");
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
  uint64_t telemetryGen = self.liveTelemetryGeneration;
  if (telemetryGen != 0) {
    self.liveTelemetryGeneration = 0;
    RBLiveTelemetryEndSession(telemetryGen);
  }
  // The runtime queue waits only for this short UI operation, before entering
  // any core shutdown locks. Keep the game and its Metal layer attached until
  // the real emulation thread has joined.
  dispatch_block_t prepare = ^{
    self.stopInProgress = YES;
    self.menuOpening = YES;
    self.pausedForBackground = NO;
    DOLCoreSetBackgrounded(NO);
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
    [self.sessionMenu markIntentionalDismiss];
    [self.netplaySheet markIntentionalDismiss];
    self.sessionMenu.view.userInteractionEnabled = NO;
    self.netplaySheet.view.userInteractionEnabled = NO;
    if (self.recorder.active && !self.recordingOperation)
      [self finishRecordingForOwner:self.dolphinController completion:nil];
    self.dolphinController.menuHandler = nil;
    self.dolphinController.netplayHandler = nil;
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
    DOLDolphinViewController* controller = self.dolphinController;
    [RBMenuGamepadNavigator detachFromMenuRoot:nil];
    [controller.menuGamepadTrigger invalidate];
    controller.menuGamepadTrigger = nil;
    [controller.translationSession invalidate];
    controller.translationSession = nil;
    [controller.externalDisplay stop];
    controller.externalDisplay = nil;
    [self.sessionMenu markIntentionalDismiss];
    [self.netplaySheet markIntentionalDismiss];
    self.dolphinController = nil;
    self.sessionMenu = nil;
    self.netplaySheet = nil;
    self.menuOpening = NO;
    self.monitorPollInProgress = NO;
    if (controller != nil) {
      controller.closeHandler = nil;
      controller.menuHandler = nil;
      controller.netplayHandler = nil;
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
