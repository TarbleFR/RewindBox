#include "RPCS3PPUIdentity.h"
#import "RPCS3CPUCompatibility.h"
#import <string.h>
#import "Rpcs3InternalBridgePlugin.h"
#import "Rpcs3JitBridgePlugin.h"
#import "Rpcs3CoreABI.h"
#import <neo_swap/NeoSwap.h>
#import <neo_swap/NeoSwapCompilerAPI.h>
#import <neo_swap/NeoSwapExperiment.h>
#import <neo_swap/NeoSwapRelay.h>
#import <neo_swap/NeoSwapRelayService.h>
#import <neo_swap/NeoSwapStorageService.h>
#import "Rpcs3Diagnostics.h"
#import "Rpcs3EarlyLoaderDiagnostics.h"
#import "Rpcs3EarlyAddressSpaceEscrow.h"
#import "RPCS3GameInputController.h"
#import "RPCS3TouchControls.h"
#import <neo_touch_layout/NeoTouchLayout.h>
#import "RPCS3PerformanceOverlay.h"
#import "RPCS3UnifiedPerformanceHud.h"
#include "RPCS3OverlayButtonLayout.h"
#include "RPCS3PerformanceSnapshot.h"
#include "RPCS3FrameRateHold.h"
#include <atomic>
#include "NeoSwapUsagePolicy.h"
#import "RPCS3InGameLocalization.h"
#import "Rpcs3SessionMenu.h"
#import <rewind_translation/RewindTranslation.h>
#import "RPCS3UnifiedCheats.h"
// NEOSTATION_RPCS3_RETROACHIEVEMENTS_V1: central RetroAchievements session,
// shared toasts and the PS3 rcheevos client (optional Core hooks via dlsym).
#import "Rpcs3Achievements.h"
#import <achievement_translation/RBAchievementTranslation.h>
#import <retro_achievements_session/RBRASession.h>
// NEOSTATION_RPCS3_EXTERNAL_DISPLAY_V1: the game's Metal view can be shown on
// NeoStation's window on the TV (docs/external-display-universal.md § 5).
#import <external_display/NeoExternalDisplayCoordinator.h>

#import <AVFAudio/AVAudioSession.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <Security/Security.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <mach/mach.h>
#import <malloc/malloc.h>
#import <os/lock.h>
#import <os/proc.h>
#import <sys/sysctl.h>
#import <unistd.h>

static NSString* const kRpcs3Channel = @"neostation/rpcs3_internal";
static const uint32_t kExpectedAbi = 30;
// REWINDBOX_INCIDENT_REPORT_621: posted from the logging thread when a Core line
// says the game cannot continue; observed on the main queue by the plugin.
static NSString* const kRPCS3GameStoppedNotification = @"RPCS3GameStoppedWithError";
// Preparation runs incrementally on NeoSwap's existing maintenance queue.
// This boot sample grants nothing: allocation still requires a verified loan.
static const uint64_t kNeoSwapBootMinimumBytes = 16ULL * 1024 * 1024;
static const uint32_t kNeoSwapBootWaitMs = 0;

extern "C" {
void* SecTaskCreateFromSelf(CFAllocatorRef allocator);
CFTypeRef SecTaskCopyValueForEntitlement(
    void* task,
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

static BOOL RPCS3HostIsDebugged(void) {
  uint32_t flags = 0;
  if (csops(getpid(), CS_OPS_STATUS, &flags, sizeof(flags)) != 0) return NO;
  return (flags & CS_DEBUGGED) != 0;
}

static BOOL RPCS3HostHasEntitlement(CFStringRef entitlement) {
  void* task = SecTaskCreateFromSelf(NULL);
  if (task == NULL) return NO;
  CFTypeRef value = SecTaskCopyValueForEntitlement(task, entitlement, NULL);
  BOOL enabled = value == kCFBooleanTrue;
  if (value != NULL) CFRelease(value);
  CFRelease(task);
  return enabled;
}

static BOOL RPCS3TaskVMInfo(task_vm_info_data_t* info) {
  mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
  return task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)info, &count) == KERN_SUCCESS &&
         count >= TASK_VM_INFO_REV1_COUNT;
}

static uint64_t RPCS3ProcessResidentBytes(void) {
  task_vm_info_data_t info = {};
  if (!RPCS3TaskVMInfo(&info)) return 0;
  // Resident task pages, kept for the diagnostic samples and the build
  // comparison tooling. Donor and relay aliases mapped into this task are
  // resident here too, so this counter must never be summed with their backing.
  return info.resident_size;
}

static uint64_t RPCS3ProcessFootprintBytes(void) {
  task_vm_info_data_t info = {};
  if (!RPCS3TaskVMInfo(&info)) return 0;
  // Pages charged to this app by the kernel ledger, compressed pages included.
  // Display the kernel value directly. Donation backing is a separate series;
  // never add it to or subtract it from this measurement.
  return info.phys_footprint;
}

static void RPCS3RelieveHostMemoryAfterStop(void) {
  task_vm_info_data_t before = {};
  const BOOL validBefore = RPCS3TaskVMInfo(&before);
  const uint64_t availableBefore = os_proc_available_memory();
  [NSURLCache.sharedURLCache removeAllCachedResponses];
  const size_t relieved = malloc_zone_pressure_relief(NULL, 0);
  task_vm_info_data_t after = {};
  const BOOL validAfter = RPCS3TaskVMInfo(&after);
  const uint64_t availableAfter = os_proc_available_memory();
  RPCS3Milestone(@"host_memory_after_stop", [NSString stringWithFormat:
      @"valid=%d->%d footprint=%llu->%llu resident=%llu->%llu compressed=%llu->%llu "
      @"available=%llu->%llu malloc_relief=%zu",
      validBefore ? 1 : 0, validAfter ? 1 : 0,
      (unsigned long long)before.phys_footprint, (unsigned long long)after.phys_footprint,
      (unsigned long long)before.resident_size, (unsigned long long)after.resident_size,
      (unsigned long long)before.compressed, (unsigned long long)after.compressed,
      (unsigned long long)availableBefore, (unsigned long long)availableAfter, relieved]);
}

// NEOSTATION_BUILD487_HOST_DIAGNOSTICS_V1 (D9): change-only admission of the
// 1 Hz neoswap_guest_sample_ext line. The comparison ignores sample_epoch and
// phase only through the title/epoch key: a new title or epoch always writes.
static BOOL RPCS3Build487AdmitGuestSampleExt(NSString* line, NSString* title, uint64_t epoch) {
  static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
  static NSString* previousCounters = nil;
  static NSString* previousTitle = nil;
  static uint64_t previousEpoch = 0;
  static CFTimeInterval lastWrite = 0;
  NSRange counters = [line rangeOfString:@"gameplay_direct_requests="];
  NSString* payload = counters.location == NSNotFound ? line : [line substringFromIndex:counters.location];
  const CFTimeInterval now = CACurrentMediaTime();
  os_unfair_lock_lock(&lock);
  const BOOL changed = previousCounters == nil || ![previousCounters isEqualToString:payload] ||
      ![previousTitle isEqualToString:title ?: @""] || previousEpoch != epoch;
  const BOOL admit = changed || now - lastWrite >= 60.0;
  if (admit) {
    previousCounters = payload;
    previousTitle = [title copy] ?: @"";
    previousEpoch = epoch;
    lastWrite = now;
  }
  os_unfair_lock_unlock(&lock);
  return admit;
}

// NEOSTATION_BUILD487_HOST_DIAGNOSTICS_V1: rpcs3_ios_emulation_state values.
static const char* RPCS3EmulationStateName(uint32_t state) {
  switch (state) {
    case 1: return "stopped";
    case 2: return "loading";
    case 3: return "ready";
    case 4: return "starting";
    case 5: return "running";
    case 6: return "paused";
    case 7: return "stopping";
    default: return "unknown";
  }
}

static void RPCS3SampleNeoSwapGuestStatsExt(rpcs3_ios_neoswap_relay_stats_ext_getter getter,
                                           NSString* title, uint64_t epoch, const char* phase) {
  NeoSwapRelayClientStatsExt stats = {};
  stats.struct_size = sizeof(stats);
  stats.abi_version = NEOSWAP_RELAY_CLIENT_STATS_EXT_ABI;
  const int result = getter ? getter(&stats) : NEOSWAP_RELAY_DISABLED;
  const bool valid = result == NEOSWAP_RELAY_OK && stats.struct_size == sizeof(stats) &&
      stats.abi_version == NEOSWAP_RELAY_CLIENT_STATS_EXT_ABI;
  if (!valid) {
    RPCS3Diagnostic(@"neoswap_guest_sample_ext", [NSString stringWithFormat:
        @"title=%@ schema=1 valid=0 result=%d sample_epoch=%llu phase=%s scope=process_lifetime",
        title, result, (unsigned long long)epoch, phase]);
    return; // An older Core has no extension: unknown, never measured zeros.
  }
  // Cumulative independent atomics except fallback_live_*, which are current
  // live counts of candidate objects on ordinary backing.
  NSString* line = [NSString stringWithFormat:
      @"title=%@ schema=1 valid=1 result=%d sample_epoch=%llu phase=%s scope=process_lifetime "
       "gameplay_direct_requests=%llu gameplay_direct_creates=%llu gameplay_direct_create_bytes=%llu "
       "gameplay_direct_busy=%llu gameplay_direct_pressure=%llu gameplay_direct_budget=%llu gameplay_direct_other=%llu "
       "gameplay_fallbacks=%llu gameplay_fallback_bytes=%llu fallback_live_objects=%llu fallback_live_bytes=%llu "
       "oversize_requests=%llu oversize_requested_bytes=%llu boot_creates=%llu boot_create_bytes=%llu "
       "direct_published_objects=%llu direct_published_bytes=%llu",
      title, result, (unsigned long long)epoch, phase,
      (unsigned long long)stats.gameplay_direct_requests, (unsigned long long)stats.gameplay_direct_creates,
      (unsigned long long)stats.gameplay_direct_create_bytes, (unsigned long long)stats.gameplay_direct_busy,
      (unsigned long long)stats.gameplay_direct_pressure, (unsigned long long)stats.gameplay_direct_budget,
      (unsigned long long)stats.gameplay_direct_other, (unsigned long long)stats.gameplay_fallbacks,
      (unsigned long long)stats.gameplay_fallback_bytes, (unsigned long long)stats.fallback_live_objects,
      (unsigned long long)stats.fallback_live_bytes, (unsigned long long)stats.oversize_requests,
      (unsigned long long)stats.oversize_requested_bytes, (unsigned long long)stats.boot_creates,
      (unsigned long long)stats.boot_create_bytes, (unsigned long long)stats.direct_published_objects,
      (unsigned long long)stats.direct_published_bytes];
  // NEOSTATION_BUILD487_HOST_DIAGNOSTICS_V1 (D9): the 1 Hz "sample" phase was
  // 441 of 1677 lines of a session with constant counters. Emit it only when
  // the counters change, plus one line every 60 s; the boundary phases
  // (before_boot, boot_return, session_end) are always written. Cumulative
  // counters and maxima of fallback_live_* are preserved by this rule.
  if (strcmp(phase, "sample") == 0 && !RPCS3Build487AdmitGuestSampleExt(line, title, epoch)) return;
  RPCS3Diagnostic(@"neoswap_guest_sample_ext", line);
}

static void RPCS3SampleNeoSwapGuestStats(rpcs3_ios_neoswap_relay_stats_getter getter,
                                        NSString* title, uint64_t epoch, const char* phase) {
  NeoSwapRelayClientStats stats = {};
  stats.struct_size = sizeof(stats);
  stats.abi_version = NEOSWAP_RELAY_CLIENT_STATS_ABI;
  const int result = getter ? getter(&stats) : NEOSWAP_RELAY_DISABLED;
  const bool valid = result == NEOSWAP_RELAY_OK && stats.struct_size == sizeof(stats) &&
      stats.abi_version == NEOSWAP_RELAY_CLIENT_STATS_ABI && stats.gameplay_active <= 1;
  if (!valid) {
    RPCS3Diagnostic(@"neoswap_guest_sample", [NSString stringWithFormat:
        @"title=%@ schema=1 valid=0 result=%d sample_epoch=%llu phase=%s scope=process_lifetime",
        title, result, (unsigned long long)epoch, phase]);
    return; // Missing/old Core diagnostics are unknown, never measured zeros.
  }
  // Cumulative independent atomics, not a transactional allocation snapshot.
  // The timed first-map body excludes client-mutex acquisition, outer VM locks
  // and the ordinary allocator used after a declined relay candidate.
  // Build 444: the extension line reports the direct-admission outcome, the
  // bytes durably excluded on ordinary backing and the boot-path creations.
  RPCS3Diagnostic(@"neoswap_guest_sample", [NSString stringWithFormat:
      @"title=%@ schema=1 valid=1 result=%d sample_epoch=%llu phase=%s scope=process_lifetime gameplay_active=%u "
       "candidate_first_maps=%llu requested_bytes=%llu gameplay_first_maps=%llu gameplay_requested_bytes=%llu "
       "prepared_hits=%llu prepared_hit_bytes=%llu prepared_misses=%llu prepared_miss_bytes=%llu "
       "ordinary_fallbacks=%llu ordinary_fallback_bytes=%llu map_failures=%llu alias_maps=%llu "
       "prepared_published_objects=%llu prepared_published_bytes=%llu first_map_total_ns=%llu first_map_max_ns=%llu last_result=%d",
      title, result, (unsigned long long)epoch, phase, stats.gameplay_active,
      (unsigned long long)stats.candidate_first_maps, (unsigned long long)stats.requested_bytes,
      (unsigned long long)stats.gameplay_first_maps, (unsigned long long)stats.gameplay_requested_bytes,
      (unsigned long long)stats.prepared_hits, (unsigned long long)stats.prepared_hit_bytes,
      (unsigned long long)stats.prepared_misses, (unsigned long long)stats.prepared_miss_bytes,
      (unsigned long long)stats.ordinary_fallbacks, (unsigned long long)stats.ordinary_fallback_bytes,
      (unsigned long long)stats.map_failures, (unsigned long long)stats.alias_maps,
      (unsigned long long)stats.prepared_published_objects, (unsigned long long)stats.prepared_published_bytes,
      (unsigned long long)stats.first_map_total_ns, (unsigned long long)stats.first_map_max_ns, stats.last_result]);
}

static UIViewController* RPCS3RootViewController(void) {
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

@interface RPCS3MetalView : UIView
@end
@implementation RPCS3MetalView
+ (Class)layerClass { return CAMetalLayer.class; }
@end

@interface RPCS3GameViewController : UIViewController
@property(nonatomic, copy) dispatch_block_t closeHandler;
@property(nonatomic, copy) dispatch_block_t menuHandler;
@property(nonatomic, copy) void (^performanceToggleHandler)(BOOL visible);
// The Core draws into this subview's layer. The external display coordinator
// may move the view to the TV and brings it back to index 0 of `self.view`
// (the black container holding the touch controls) before the Core stops.
@property(nonatomic, strong) RPCS3MetalView* metalView;
@property(nonatomic, readonly) CAMetalLayer* metalLayer;
@property(nonatomic, strong) RPCS3GameInputController* inputController;
@property(nonatomic, strong) RPCS3PerformanceOverlay* performanceOverlay;
@property(nonatomic, strong, nullable) RBPerformanceHudView* unifiedPerformanceHud;
@property(nonatomic, strong) UIButton* menuButton;
@property(nonatomic, strong) UIButton* performanceButton;
@property(nonatomic, assign) BOOL showingPerformance;
@property(nonatomic, copy) NSString* uiLocale;
@property(nonatomic, strong, nullable) RBTranslationSessionHandle* translationSession;
@end

@implementation RPCS3GameViewController
- (instancetype)init {
  self = [super init];
  if (self) {
    self.modalPresentationStyle = UIModalPresentationFullScreen;
    self.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
  }
  return self;
}

- (void)loadView {
  // NEOSTATION_RPCS3_EXTERNAL_DISPLAY_V1: a black container is the root view
  // and the Metal view is its subview at index 0, below the controls. The
  // container never leaves the iPhone (host of the virtual pad, action rail
  // and performance overlay); only the Metal view may move to the TV, with a
  // transform and no change of its drawable (fixedDrawable).
  UIView* view = [[UIView alloc] initWithFrame:RBFoldableInitialBoundsForView(nil)];
  view.backgroundColor = UIColor.blackColor;
  view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
  RPCS3MetalView* metal = [[RPCS3MetalView alloc] initWithFrame:view.bounds];
  metal.backgroundColor = UIColor.blackColor;
  metal.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
  CAMetalLayer* layer = (CAMetalLayer*)metal.layer;
  layer.device = MTLCreateSystemDefaultDevice();
  layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
  layer.framebufferOnly = NO;
  layer.contentsScale = RBFoldableNativeScaleForView(nil);
  [view insertSubview:metal atIndex:0];
  self.metalView = metal;
  self.view = view;
  self.uiLocale = RPCS3CanonicalLocale(self.uiLocale ?: NSLocale.preferredLanguages.firstObject);

  UIButton* menu = [UIButton buttonWithType:UIButtonTypeSystem];
  menu.translatesAutoresizingMaskIntoConstraints = NO;
  menu.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
  menu.tintColor = UIColor.whiteColor;
  menu.layer.cornerRadius = 18;
  menu.accessibilityLabel = RPCS3LocalizedString(@"menu", self.uiLocale);
  [menu setImage:[UIImage systemImageNamed:@"line.3.horizontal"] forState:UIControlStateNormal];
  [menu addTarget:self action:@selector(menuPressed) forControlEvents:UIControlEventTouchUpInside];
  self.menuButton = menu;
  [view addSubview:menu];

  UIButton* performance = [UIButton buttonWithType:UIButtonTypeSystem];
  performance.translatesAutoresizingMaskIntoConstraints = NO;
  performance.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
  performance.tintColor = UIColor.whiteColor;
  performance.layer.cornerRadius = 18;
  performance.accessibilityLabel = RPCS3LocalizedString(@"performance", self.uiLocale);
  performance.accessibilityValue = RPCS3LocalizedString(@"disabled", self.uiLocale);
  [performance setImage:[UIImage systemImageNamed:@"chart.xyaxis.line"] forState:UIControlStateNormal];
  [performance addTarget:self action:@selector(performancePressed) forControlEvents:UIControlEventTouchUpInside];
  self.performanceButton = performance;
  [view addSubview:performance];

  self.performanceOverlay = [[RPCS3PerformanceOverlay alloc] initWithFrame:CGRectZero];
  [self.performanceOverlay setLocaleIdentifier:self.uiLocale];
  self.performanceOverlay.translatesAutoresizingMaskIntoConstraints = NO;
  self.performanceOverlay.hidden = YES;
  [view addSubview:self.performanceOverlay];

  self.unifiedPerformanceHud = [[RBPerformanceHudView alloc] initWithFrame:CGRectZero];
  self.unifiedPerformanceHud.engineName = @"RPCS3";
  self.unifiedPerformanceHud.localeIdentifier = self.uiLocale;
  self.unifiedPerformanceHud.accessibilityIdentifier = @"rpcs3.performance.hud";
  self.unifiedPerformanceHud.translatesAutoresizingMaskIntoConstraints = YES;
  self.unifiedPerformanceHud.hidden = YES;
  [view addSubview:self.unifiedPerformanceHud];

  // Frames come from rpcs3_overlay::compute (see layoutOverlayButtons).
  menu.translatesAutoresizingMaskIntoConstraints = YES;
  performance.translatesAutoresizingMaskIntoConstraints = YES;
  self.performanceOverlay.translatesAutoresizingMaskIntoConstraints = YES;
  [self layoutOverlayButtons];
}
static CGRect RPCS3ToCG(const rpcs3_overlay::Rect& r) { return CGRectMake(r.x, r.y, r.w, r.h); }
- (void)layoutOverlayButtons {
  UIView* root = self.view;
  if (!root || root.bounds.size.width <= 0) return;
  // Real control frames: the live views of the touch overlay (after its own
  // layout and stored/custom layout), in this view's coordinates. Hidden
  // overlay (controller connected / switch off) contributes nothing.
  std::vector<rpcs3_overlay::Rect> occupied;
  RPCS3TouchControlsView* touch = self.inputController.touchControls;
  if (touch && !touch.hidden && touch.alpha > 0.01) {
    [touch layoutIfNeeded];
    for (NSString* identifier in @[@"dpad.up", @"dpad.down", @"dpad.left", @"dpad.right", @"square", @"cross",
                                   @"circle", @"triangle", @"l1", @"l2", @"r1", @"r2", @"select", @"start",
                                   @"stick.left", @"stick.right"]) {
      UIView* control = [touch controlForIdentifier:identifier];
      if (!control || !control.superview) continue;
      // A control is on screen only if it and every ancestor below this view are shown.
      BOOL shown = YES;
      for (UIView* v = control; v && v != root; v = v.superview) {
        if (v.hidden || v.alpha <= 0.01) { shown = NO; break; }
      }
      if (!shown) continue;
      CGRect f = [control.superview convertRect:control.frame toView:root];
      if (f.size.width > 0 && f.size.height > 0)
        occupied.push_back({f.origin.x, f.origin.y, f.size.width, f.size.height});
    }
  }
  // The Core letterboxes inside the Metal view; its image rect is not exposed
  // natively, so the whole Metal view is treated as the image (never altered).
  CGRect image = self.metalView.superview == root ? self.metalView.frame : root.bounds;
  UIEdgeInsets safe = root.safeAreaInsets;
  rpcs3_overlay::Layout layout = rpcs3_overlay::compute(
      {root.bounds.origin.x, root.bounds.origin.y, root.bounds.size.width, root.bounds.size.height},
      {safe.top, safe.left, safe.bottom, safe.right}, {image.origin.x, image.origin.y, image.size.width, image.size.height},
      occupied);
  self.menuButton.frame = RPCS3ToCG(layout.menu);
  self.performanceButton.frame = RPCS3ToCG(layout.performanceButton);
  self.performanceOverlay.frame = RPCS3ToCG(layout.panel);
  CGRect panelRect = RPCS3ToCG(layout.panel);
  const CGFloat maxHudW = MAX(184.0, CGRectGetMaxX(panelRect) - (safe.left + 10.0));
  const CGFloat hudW = MIN(264.0, maxHudW);
  const CGFloat hudH = 102.0;
  const CGFloat hudX = MAX(safe.left + 10.0, CGRectGetMaxX(panelRect) - hudW);
  const CGFloat maxHudY = MAX(safe.top + 10.0, self.view.bounds.size.height - safe.bottom - 10.0 - hudH);
  const CGFloat hudY = MIN(panelRect.origin.y, maxHudY);
  const RBFoldableDisplayLayout fold = RBFoldableLayoutForView(root);
  const CGRect safeBounds = CGRectMake(safe.left, safe.top,
                                       MAX(1.0, root.bounds.size.width - safe.left - safe.right),
                                       MAX(1.0, root.bounds.size.height - safe.top - safe.bottom));
  CGRect hudFrame = CGRectMake(hudX, hudY, hudW, hudH);
  hudFrame = RBFoldableAvoidRect(hudFrame, fold.divisionRect, safeBounds);
  hudFrame = RBFoldableAvoidRect(hudFrame, fold.occlusionRect, safeBounds);
  self.unifiedPerformanceHud.frame = hudFrame;
}
- (void)viewSafeAreaInsetsDidChange {
  [super viewSafeAreaInsetsDidChange];
  [self.view setNeedsLayout];
}
- (void)viewWillTransitionToSize:(CGSize)size
       withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
  [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
  __weak __typeof__(self) weakSelf = self;
  [coordinator animateAlongsideTransition:nil
                               completion:^(__unused id<UIViewControllerTransitionCoordinatorContext> ctx) {
                                 __strong __typeof__(weakSelf) s = weakSelf;
                                 if (s == nil) return;
                                 [s.view setNeedsLayout];
                                 [s.view layoutIfNeeded];
                               }];
}
- (void)viewDidAppear:(BOOL)animated {
  [super viewDidAppear:animated];
  [self.inputController start];
}
- (void)viewDidLayoutSubviews {
  [super viewDidLayoutSubviews];
  [self.translationSession setNeedsLayoutUpdate];
  [self.inputController layoutControlsInBounds:self.view.bounds safeAreaInsets:self.view.safeAreaInsets];
  [self layoutOverlayButtons];
  // The virtual pad is installed after loadView; preserve the independent
  // action rail's hit testing above it without sharing any pad geometry.
  [self.view bringSubviewToFront:self.performanceOverlay];
  [self.view bringSubviewToFront:self.unifiedPerformanceHud];
  [self.view bringSubviewToFront:self.menuButton];
  [self.view bringSubviewToFront:self.performanceButton];
  // Build 484: the touch-layout editor covers the action rail while it is open.
  UIView* editor = self.inputController.activeEditor;
  if (editor.superview == self.view) [self.view bringSubviewToFront:editor];
}
- (void)viewDidDisappear:(BOOL)animated {
  [self.inputController stop];
  [super viewDidDisappear:animated];
}
- (CAMetalLayer*)metalLayer { return (CAMetalLayer*)self.metalView.layer; }
- (void)menuPressed { if (self.menuHandler) self.menuHandler(); }
- (void)performancePressed {
  self.showingPerformance = !self.showingPerformance;
  [self layoutOverlayButtons];  // controller visibility may have changed since the last layout
  [self.performanceOverlay reset];
  self.performanceOverlay.hidden = YES;
  [self.unifiedPerformanceHud reset];
  self.unifiedPerformanceHud.hidden = !self.showingPerformance;
  self.performanceButton.tintColor = self.showingPerformance ? UIColor.systemGreenColor : UIColor.whiteColor;
  self.performanceButton.accessibilityValue = RPCS3LocalizedString(
      self.showingPerformance ? @"enabled" : @"disabled", self.uiLocale);
  if (self.performanceToggleHandler) self.performanceToggleHandler(self.showingPerformance);
}
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }
@end

// NEOSTATION_RPCS3_EXTERNAL_DISPLAY_V1: the bridge's NeoExternalRenderHost.
// The render view is the game's Metal view, the placeholder its container on
// the iPhone (index 0, below the controls). RPCS3 sized the drawable for the
// iPhone when the surface was set and never re-reads it: the coordinator
// keeps the view's bounds and scale and maps it to the TV with a transform
// only. The adapter owns no window, screen, transform or observer.
@interface RPCS3ExternalRenderHost : NSObject <NeoExternalRenderHost>
- (instancetype)initWithRenderView:(UIView*)render placeholder:(UIView*)placeholder;
@end

@interface RPCS3ExternalRenderHost ()
@property(nonatomic, strong) UIView* renderView;
@property(nonatomic, strong) UIView* placeholderView;
@end

@implementation RPCS3ExternalRenderHost

- (instancetype)initWithRenderView:(UIView*)render placeholder:(UIView*)placeholder {
  self = [super init];
  if (self) {
    _renderView = render;
    _placeholderView = placeholder;
  }
  return self;
}

- (BOOL)fixedDrawable { return YES; }

// Main thread, after the coordinator moved the view (YES) or returned it (NO).
- (void)externalDisplayDidChange:(BOOL)active {
  RPCS3Diagnostic(@"external_display", [NSString stringWithFormat:
      @"active=%d render=transform_only drawable=fixed", active]);
}

@end

@interface Rpcs3InternalBridgePlugin ()
@property(nonatomic, strong) FlutterMethodChannel* channel;
@property(nonatomic, strong) RPCS3GameViewController* gameController;
// Main thread only: set while the game's Metal view is attached to the
// external display coordinator (nil without a session, before the surface
// is proven and after the detach that precedes every session stop).
@property(nonatomic, strong) RPCS3ExternalRenderHost* externalRenderHost;
@property(nonatomic, assign) BOOL initialized;
@property(nonatomic, assign) BOOL initializedWithExpandedJit;
@property(nonatomic, assign) BOOL coreLoadedWithExpandedJit;
@property(nonatomic, assign) BOOL operationBusy;
@property(nonatomic, assign) BOOL llvmSelfTestPassed;
@property(nonatomic, copy) NSString* activeTitleId;
@property(nonatomic, copy) NSString* activeGameVersion;
@property(nonatomic, copy) NSString* observedPPUHash;
@property(nonatomic, assign) BOOL ppuIdentityConflict;
@property(nonatomic, assign) BOOL observePPUIdentity;
@property(nonatomic, strong) RPCS3UnifiedCheats* unifiedCheats;
// NEOSTATION_RPCS3_RETROACHIEVEMENTS_V1: the single-use launch snapshot and its
// client. Read from the main and runtime queues.
@property(atomic, strong) NSDictionary* achievementConfiguration;
@property(atomic, strong) Rpcs3Achievements* achievements;
@property(nonatomic, copy) NSString* activeUiLocale;
@property(nonatomic, assign) BOOL audioSessionActive;
@property(nonatomic, copy) NSString* previousAudioCategory;
@property(nonatomic, copy) NSString* previousAudioMode;
@property(nonatomic, assign) AVAudioSessionCategoryOptions previousAudioOptions;
@property(nonatomic, assign) double previousPreferredSampleRate;
@property(nonatomic, assign) NSTimeInterval previousPreferredIOBufferDuration;
@property(nonatomic, assign) BOOL audioPolicyCaptured;
// REWINDBOX_INCIDENT_REPORT_621: main thread only.
@property(nonatomic, assign) BOOL hostMenuOpen;
@property(nonatomic, assign) BOOL hostBackground;
@property(nonatomic, assign) BOOL gameStoppedAlertShown;
@property(nonatomic, copy) NSString* pendingPreviousIncident;
@property(nonatomic, copy) NSString* lastUiLocale;
@property(nonatomic, strong) NSArray* incidentObservers;
@end

@implementation Rpcs3InternalBridgePlugin {
  dispatch_queue_t _runtimeQueue;
  dispatch_source_t _performanceTimer;
  dispatch_source_t _diagnosticPerformanceTimer;
  RPCS3PerformanceSnapshot _performanceSnapshot;
  uint64_t _performanceEpoch;
  uint64_t _performanceProducerGeneration;
  std::atomic<uint64_t> _performanceDisplayEpoch;
  uint64_t _diagnosticPerformanceSamples;
  double _diagnosticFpsTotal;
  double _diagnosticMinimumFps;
  uint64_t _diagnosticPeakMemory;
  uint64_t _diagnosticMinimumAvailableMemory;
  NSInteger _diagnosticWorstThermalState;
  RPCS3FrameRateHold _diagnosticFrameRateHold;
  uint64_t _diagnosticPreviousGuestFrames;  // NEOSTATION_BUILD487_HOST_DIAGNOSTICS_V1
  BOOL _diagnosticGuestFramesKnown;
  rpcs3_ios_api _api;
  rpcs3_ios_ra_api _raAPI;  // NEOSTATION_RPCS3_RETROACHIEVEMENTS_V1 (optional exports)
  int32_t (*_neoSwapClientStats)(NeoSwapClientStats*);
  rpcs3_ios_neoswap_relay_stats_getter _neoSwapRelayClientStats;
  rpcs3_ios_neoswap_relay_stats_ext_getter _neoSwapRelayClientStatsExt;
  neostation::rpcs3::early_escrow::EarlyAddressSpaceEscrow _jitEscrow;
}

+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar>*)registrar {
  // Build 484: the PS3 controls for the editor opened from the settings.
  RPCS3TouchControlsRegisterPreview();
  RPCS3RecoverEarlyLoaderLog();
  FlutterMethodChannel* channel = [FlutterMethodChannel methodChannelWithName:kRpcs3Channel
                                                              binaryMessenger:registrar.messenger];
  Rpcs3InternalBridgePlugin* instance = [[Rpcs3InternalBridgePlugin alloc] init];
  instance.channel = channel;
  // REWINDBOX_INCIDENT_REPORT_621: a previous process that ended during a PS3
  // session left its record; its incident is offered at the next PS3 launch.
  instance.pendingPreviousIncident = RPCS3TakePreviousSessionIncident();
  [registrar addMethodCallDelegate:instance channel:channel];
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _runtimeQueue = dispatch_queue_create("com.neogamelab.neostation.rpcs3.runtime", DISPATCH_QUEUE_SERIAL);
    // REWINDBOX_INCIDENT_REPORT_621: the host context of freeze incidents and the
    // game-stopped alert. Blocks run on the main queue.
    __weak Rpcs3InternalBridgePlugin* weakInstance = self;
    NSNotificationCenter* center = NSNotificationCenter.defaultCenter;
    _incidentObservers = @[
      [center addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil
                           queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification* note) {
        Rpcs3InternalBridgePlugin* bridge = weakInstance;
        if (!bridge) return;
        bridge.hostBackground = YES;
        [bridge publishHostState];
      }],
      [center addObserverForName:UIApplicationWillEnterForegroundNotification object:nil
                           queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification* note) {
        Rpcs3InternalBridgePlugin* bridge = weakInstance;
        if (!bridge) return;
        bridge.hostBackground = NO;
        [bridge publishHostState];
      }],
      [center addObserverForName:kRPCS3GameStoppedNotification object:nil
                           queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification* note) {
        [weakInstance gameStoppedWithError:note.userInfo[@"message"]];
      }],
    ];
    memset(&_api, 0, sizeof(_api));
    if (NSString* cpuError = RPCS3CPUCompatibilityError()) {
      RPCS3Milestone(@"early_jit_escrow_skipped", cpuError);
    } else {
      const BOOL held = _jitEscrow.acquire();
      NSString* detail = [NSString stringWithUTF8String:_jitEscrow.detail().c_str()] ?: @"";
      RPCS3Milestone(@"early_jit_escrow", detail);
      if (!held) RPCS3Diagnostic(@"early_jit_escrow_failed", detail);
    }
  }
  return self;
}

- (NSString*)localized:(NSString*)key {
  return RPCS3LocalizedString(key, self.activeUiLocale);
}

// ---- REWINDBOX_INCIDENT_REPORT_621 ------------------------------------------
// The incident model (Rpcs3Diagnostics.mm) learns the host context: the
// RewindBox menu (which does not pause the PS3 emulation) and the background.
- (void)publishHostState {
  if (!self.gameController) return;  // no PS3 session: nothing to record
  RPCS3HostState(self.hostMenuOpen, self.hostBackground);
}

// Main thread: closes the menu and alerts above the game view, then stops the
// game; stopAndDismiss alone would only dismiss the topmost of them.
- (void)closeOverlaysAndStop:(FlutterResult)result {
  RPCS3GameViewController* owner = self.gameController;
  if (owner.presentedViewController) {
    [owner dismissViewControllerAnimated:NO completion:^{ [self stopAndDismiss:result]; }];
  } else {
    [self stopAndDismiss:result];
  }
}

// The topmost view controller above `controller` (menu, alerts).
static UIViewController* RPCS3TopmostController(UIViewController* controller) {
  UIViewController* top = controller;
  while (top.presentedViewController) top = top.presentedViewController;
  return top;
}

// A Core line said the game cannot continue while the app still responds:
// offer to close it, with or without a report. Once per session.
- (void)gameStoppedWithError:(NSString*)message {
  RPCS3GameViewController* controller = self.gameController;
  if (!controller || self.gameStoppedAlertShown) return;
  self.gameStoppedAlertShown = YES;
  RPCS3Diagnostic(@"incident_ui", @"INCIDENT_UI alert=game_stopped");
  UIAlertController* alert = [UIAlertController alertControllerWithTitle:[self localized:@"gameStoppedTitle"]
                                                                 message:[self localized:@"gameStoppedMessage"]
                                                          preferredStyle:UIAlertControllerStyleAlert];
  __weak Rpcs3InternalBridgePlugin* weakSelf = self;
  [alert addAction:[UIAlertAction actionWithTitle:[self localized:@"closeAndReport"]
                                            style:UIAlertActionStyleDefault
                                          handler:^(UIAlertAction* action) {
    Rpcs3InternalBridgePlugin* bridge = weakSelf;
    if (!bridge) return;
    RPCS3Diagnostic(@"incident_ui", @"INCIDENT_UI action=close_and_report");
    [bridge closeOverlaysAndStop:^(id result) { [weakSelf presentIncidentReportFrom:nil]; }];
  }]];
  [alert addAction:[UIAlertAction actionWithTitle:[self localized:@"closeGame"]
                                            style:UIAlertActionStyleCancel
                                          handler:^(UIAlertAction* action) {
    RPCS3Diagnostic(@"incident_ui", @"INCIDENT_UI action=close");
    [weakSelf closeOverlaysAndStop:nil];
  }]];
  [RPCS3TopmostController(controller) presentViewController:alert animated:YES completion:nil];
}

// Builds the report off the main thread, then lets the tester choose where to
// send it (share sheet). Nothing is sent without that choice.
- (void)presentIncidentReportFrom:(UIViewController*)presenter {
  __weak Rpcs3InternalBridgePlugin* weakSelf = self;
  __weak UIViewController* weakPresenter = presenter;
  RPCS3Diagnostic(@"incident_ui", @"INCIDENT_UI report=requested");
  RPCS3BuildIncidentReport(^(NSString* path) {
    Rpcs3InternalBridgePlugin* bridge = weakSelf;
    UIViewController* host = weakPresenter;
    host = host.view.window ? RPCS3TopmostController(host) : RPCS3RootViewController();
    if (!bridge || !host) return;
    if (!path.length) {
      // The game may have stopped already: its locale is kept in lastUiLocale.
      NSString* locale = bridge.activeUiLocale ?: bridge.lastUiLocale;
      UIAlertController* failure = [UIAlertController alertControllerWithTitle:RPCS3LocalizedString(@"reportFailed", locale)
                                                                       message:nil
                                                                preferredStyle:UIAlertControllerStyleAlert];
      [failure addAction:[UIAlertAction actionWithTitle:RPCS3LocalizedString(@"ok", locale)
                                                  style:UIAlertActionStyleDefault handler:nil]];
      [host presentViewController:failure animated:YES completion:nil];
      return;
    }
    UIActivityViewController* share = [[UIActivityViewController alloc]
        initWithActivityItems:@[[NSURL fileURLWithPath:path]] applicationActivities:nil];
    share.popoverPresentationController.sourceView = host.view;
    share.popoverPresentationController.sourceRect =
        CGRectMake(CGRectGetMidX(host.view.bounds), CGRectGetMidY(host.view.bounds), 1, 1);
    share.completionWithItemsHandler = ^(UIActivityType activityType, BOOL completed, NSArray* items, NSError* error) {
      RPCS3Diagnostic(@"incident_ui", [NSString stringWithFormat:@"INCIDENT_UI share=%@ completed=%d",
          activityType ?: @"none", completed ? 1 : 0]);
    };
    [host presentViewController:share animated:YES completion:nil];
  });
}

// The previous process ended during a PS3 session: offered once, at the next
// PS3 launch; the incident file stays in every later report.
- (void)offerPreviousIncidentIfAny {
  NSString* pending = self.pendingPreviousIncident;
  RPCS3GameViewController* controller = self.gameController;
  if (!pending.length || !controller) return;
  self.pendingPreviousIncident = nil;
  RPCS3Diagnostic(@"incident_ui", [NSString stringWithFormat:@"INCIDENT_UI alert=previous_session file=%@",
      pending.lastPathComponent]);
  __weak Rpcs3InternalBridgePlugin* weakSelf = self;
  __weak RPCS3GameViewController* weakController = controller;
  dispatch_async(dispatch_get_main_queue(), ^{
    Rpcs3InternalBridgePlugin* bridge = weakSelf;
    RPCS3GameViewController* owner = weakController;
    if (!bridge || !owner || owner != bridge.gameController) return;
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:[bridge localized:@"previousEndedTitle"]
                                                                   message:[bridge localized:@"previousEndedMessage"]
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:[bridge localized:@"shareReport"]
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction* action) {
      [weakSelf presentIncidentReportFrom:weakController];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:[bridge localized:@"later"]
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [RPCS3TopmostController(owner) presentViewController:alert animated:YES completion:nil];
  });
}

// NEOSTATION_RPCS3_BUILD256_HOST_V1: do not leak Core-owned English strings into localized alerts.
- (NSString*)localizedSavestateError:(NSString*)message {
  NSString* lower = (message ?: @"").lowercaseString;
  if ([lower containsString:@"safe point"] || [lower containsString:@"spu threads"]) return [self localized:@"stateSafePoint"];
  if ([lower containsString:@"video decoder"] || [lower containsString:@"vdec"] || [lower containsString:@"cutscene"]) return [self localized:@"stateVideoActive"];
  if ([lower containsString:@"not found"] || [lower containsString:@"missing"]) return [self localized:@"stateMissing"];
  if ([lower containsString:@"in progress"] || [lower containsString:@"already running"]) return [self localized:@"stateBusy"];
  if ([lower containsString:@"write"] || [lower containsString:@"storage"] || [lower containsString:@"temporary file"]) return [self localized:@"stateWriteFailed"];
  if ([lower containsString:@"invalid"] || [lower containsString:@"unsupported"] || [lower containsString:@"compatible"]) return [self localized:@"stateInvalid"];
  return [self localized:@"stateUnknown"];
}

// Host CPU topology (performance/efficiency cores) recorded once per boot so
// the per-thread SPU/PPU/RSX core-time in COREPROF can be read against the
// cores that actually exist. Pure sysctl reads; unavailable keys print -1.
static NSString* RPCS3HostCPUTopology(void) {
  auto integer = [](const char* key) -> long long {
    int64_t value = 0; size_t size = sizeof(value);
    return sysctlbyname(key, &value, &size, nullptr, 0) == 0 ? (long long)value : -1;
  };
  auto text = [](const char* key) -> NSString* {
    char value[64] = {}; size_t size = sizeof(value) - 1;
    return sysctlbyname(key, value, &size, nullptr, 0) == 0 ? [NSString stringWithUTF8String:value] ?: @"" : @"";
  };
  return [NSString stringWithFormat:@"ncpu=%lld perflevels=%lld perf0=%@:%lld perf1=%@:%lld physical_memory=%lld",
      integer("hw.ncpu"), integer("hw.nperflevels"),
      text("hw.perflevel0.name"), integer("hw.perflevel0.logicalcpu"),
      text("hw.perflevel1.name"), integer("hw.perflevel1.logicalcpu"),
      integer("hw.memsize")];
}

// These existing driver-cache boundaries precede RSX shader warmup. Retain
// them even at notice level so a slow vkCreatePipelineCache import can be
// distinguished from the later native warmup without logging each shader.
static BOOL RPCS3PipelineCacheBoundary(const char* message) {
  return strstr(message, "Vulkan driver pipeline cache: ") != nullptr ||
      strstr(message, "Vulkan driver pipeline cache path: ") != nullptr ||
      strstr(message, "Vulkan driver pipeline cache is ") != nullptr ||
      strstr(message, "Vulkan driver pipeline cache could not be read completely;") != nullptr ||
      strstr(message, "Vulkan driver pipeline cache has an invalid size (") != nullptr ||
      strstr(message, "Vulkan driver pipeline cache initialized ") != nullptr ||
      (strstr(message, "Vulkan driver rejected ") != nullptr &&
       strstr(message, " bytes of persisted pipeline cache data (VkResult ") != nullptr);
}

// This independent group cannot consume the ordinary 128-line budget or the
// older milestone groups. All boot sessions share a maximum of 16 writes per
// second; take the clock under the lock to keep concurrent callers ordered.
static BOOL RPCS3AdmitPipelineCacheMilestone(void) {
  static os_unfair_lock cacheLock = OS_UNFAIR_LOCK_INIT;
  static CFTimeInterval cacheWindow = 0;
  static BOOL cacheWindowKnown = NO;
  static uint32_t cacheCount = 0;
  os_unfair_lock_lock(&cacheLock);
  const CFTimeInterval now = CACurrentMediaTime();
  if (!cacheWindowKnown || now - cacheWindow >= 1.0) {
    cacheWindowKnown = YES;
    cacheWindow = now;
    cacheCount = 0;
  }
  const BOOL allowed = cacheCount < 16;
  if (allowed) ++cacheCount;
  os_unfair_lock_unlock(&cacheLock);
  return allowed;
}

// NEOSTATION_BUILD487_HOST_DIAGNOSTICS_V1: milestone stage of a Build 487 Core
// line, or nullptr. Complete bounded freeze snapshots are persisted as one milestone.
static const char* RPCS3Build487MilestoneStage(const char* message) {
  if (strstr(message, "FREEZE_DUMP snapshot\n") != nullptr) return "freeze_snapshot";
  if (strstr(message, "SAVESTATE_RESTORE ") != nullptr) return "savestate_restore";
  if (strstr(message, "RSX_ACQUIRE ") != nullptr) return "rsx_acquire";
  if (strstr(message, "JITPROF_BOOT ") != nullptr) return "jitprof_boot";
  if (strstr(message, "CONFIG_LAYERS ") != nullptr) return "config_layers";
  if (strstr(message, "NEOSTATION_RESTART ") != nullptr) return "internal_restart";
  if (strstr(message, "SAVESTATE_BOOT ") != nullptr) return "savestate_boot";
  if (strstr(message, "FREEZE_DUMP begin ") != nullptr) return "freeze_dump";
  // REWINDBOX_FREEZE_EPISODE_621: one begin and one end per episode.
  if (strstr(message, "FREEZE_EPISODE begin ") != nullptr) return "freeze_episode_begin";
  if (strstr(message, "FREEZE_EPISODE end ") != nullptr) return "freeze_episode_end";
  if (strstr(message, "MUTEX_DESTROY_BUSY ") != nullptr) return "mutex_destroy_busy";
  return nullptr;
}

// MUTEX_DESTROY_BUSY is emitted by the Core once per failing guest call; a
// title that retries in a loop must not fill the diagnostic and milestone
// files. Keep the first 64 per process (the first one names the culprit).
static BOOL RPCS3Build487AdmitBoundedLine(const char* message) {
  if (strstr(message, "MUTEX_DESTROY_BUSY ") == nullptr) return YES;
  static std::atomic<uint32_t> mutexLines{0};
  return mutexLines.fetch_add(1, std::memory_order_relaxed) < 64;
}

// CELL546: per-constructor and per-file restore steps (up to 512 + 256 lines
// per restore) go to RPCS3-restore-trace.log. As milestones they cost ~0.17 ms
// each (fsync on the restore thread) and their 512 KiB filled the milestone
// file, whose truncation erased every earlier process in build 541. Restore
// phases, limits and errors remain milestones.
static BOOL RPCS3RestoreTraceDetail(const char* message) {
  return strstr(message, "SAVESTATE_RESTORE phase=fxo_type_begin ") != nullptr ||
      strstr(message, "SAVESTATE_RESTORE phase=fxo_type_end ") != nullptr ||
      strstr(message, "SAVESTATE_RESTORE phase=fs_stage ") != nullptr;
}

// CELL546: lines refused by the per-second budget are counted and reported
// with the first line of the next budget window instead of vanishing.
static void RPCS3ReportDroppedLines(uint32_t dropped) {
  RPCS3Diagnostic(@"core_log", [NSString stringWithFormat:@"LOG_BUDGET dropped=%u limit_per_s=128", dropped]);
}
// Milestones are bounded files: complete freeze snapshots fit within 66 KiB;
// legacy begin summaries use 512 bytes and ordinary records use 1 KiB.
static NSString* RPCS3Build487MilestoneText(const char* message) {
  // 64 bounded Core lines plus separators/thread prefix; one durable write.
  const size_t limit = strstr(message, "FREEZE_DUMP snapshot\n") != nullptr ? 66 * 1024 :
      strstr(message, "FREEZE_DUMP begin ") != nullptr ? 512 : 1024;
  const size_t length = strnlen(message, limit);
  NSString* text = [[NSString alloc] initWithBytes:message length:length encoding:NSUTF8StringEncoding];
  // A cut inside a multibyte sequence is not valid UTF-8: fall back to ASCII-safe text.
  if (!text) text = [[NSString alloc] initWithBytes:message length:length encoding:NSISOLatin1StringEncoding];
  return text ?: @"";
}

// REWINDBOX_GRAPHICS_TESTS_612: the last "CONFIG_LAYERS part=rsx" line of the
// Core (one per boot), read by the in-game accuracy test page to show the
// effective values of the last boot and which of them are test overrides.
static os_unfair_lock gRPCS3RsxConfigLock = OS_UNFAIR_LOCK_INIT;
static std::string gRPCS3RsxConfigLine;
static std::atomic<bool> gRPCS3ActiveMetal4{false};

static void RPCS3RememberRsxConfig(const char* message) {
  const char* line = strstr(message, "CONFIG_LAYERS part=rsx");
  if (!line) return;
  std::string copy(line, strnlen(line, 1024));
  os_unfair_lock_lock(&gRPCS3RsxConfigLock);
  gRPCS3RsxConfigLine.swap(copy);
  os_unfair_lock_unlock(&gRPCS3RsxConfigLock);
}

// REWINDBOX_MENU_RESOLUTION_729: the other CONFIG_LAYERS line of the boot (the
// settings layers: rsx_res and the source of each value). Builds 724 and 725 ran
// God of War III at rsx_res=100 while the menu showed no value at all: the 75 %
// of builds 674-723 came from the retired full custom file, not from a per-game
// choice, and nothing on screen said so. The menu now shows the value the last
// boot applied and checks it in the list.
static std::string gRPCS3TitleConfigLine;

static void RPCS3RememberTitleConfig(const char* message) {
  const char* line = strstr(message, "CONFIG_LAYERS title=");
  if (!line) return;
  std::string copy(line, strnlen(line, 2048));
  os_unfair_lock_lock(&gRPCS3RsxConfigLock);
  gRPCS3TitleConfigLine.swap(copy);
  os_unfair_lock_unlock(&gRPCS3RsxConfigLock);
}

// key=value tokens of one remembered line (values percent-decoded), or nil when
// the line is empty or names another title.
static NSDictionary<NSString*, NSString*>* RPCS3ConfigLineValues(const std::string& line, NSString* title) {
  NSString* text = line.empty() ? nil : [[NSString alloc] initWithBytes:line.data() length:line.size()
                                                                encoding:NSUTF8StringEncoding];
  if (!text.length || !title.length) return nil;
  NSMutableDictionary<NSString*, NSString*>* values = [NSMutableDictionary dictionary];
  for (NSString* token in [text componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]) {
    const NSRange equal = [token rangeOfString:@"="];
    if (equal.location == NSNotFound || equal.location == 0) continue;
    NSString* value = [token substringFromIndex:equal.location + 1];
    values[[token substringToIndex:equal.location]] = value.stringByRemovingPercentEncoding ?: value;
  }
  return [values[@"title"] isEqualToString:title] ? values : nil;
}

// The values of the last boot of `title`: the settings line (rsx_res, ...) and
// the RSX line (whose keys win), each only when it names that title; nil when
// the last boot that reported them was another title.
static NSDictionary<NSString*, NSString*>* RPCS3RsxConfigSnapshot(NSString* title) {
  std::string line, titled;
  os_unfair_lock_lock(&gRPCS3RsxConfigLock);
  line = gRPCS3RsxConfigLine;
  titled = gRPCS3TitleConfigLine;
  os_unfair_lock_unlock(&gRPCS3RsxConfigLock);
  NSDictionary<NSString*, NSString*>* rsx = RPCS3ConfigLineValues(line, title);
  NSDictionary<NSString*, NSString*>* layers = RPCS3ConfigLineValues(titled, title);
  if (!rsx && !layers) return nil;
  NSMutableDictionary<NSString*, NSString*>* values = [NSMutableDictionary dictionaryWithDictionary:layers ?: @{}];
  [values addEntriesFromDictionary:rsx ?: @{}];
  return values;
}

// REWINDBOX_GRAPHICS_TESTS_612: the only keys and values the accuracy test page
// may write; "@inherit" (Core 612) removes the key's per-game test value.
static NSDictionary<NSString*, NSArray<NSString*>*>* RPCS3TestSettingValues(void) {
  static NSDictionary<NSString*, NSArray<NSString*>*>* values;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    values = @{
      @"gpu.zcull_accuracy": @[@"Precise", @"Approximate", @"Relaxed"],
      @"debug.disable_occlusion": @[@"false", @"true"],
      @"debug.emulate_depth_compare": @[@"false", @"true"],
      @"advanced.disable_msl_fast_math": @[@"false", @"true"],
      @"debug.disable_vertex_cache": @[@"false", @"true"],
      @"gpu.shader_precision": @[@"Low", @"High", @"Ultra"],
      @"experimental.position_invariance": @[@"Enabled", @"Disabled"],
      @"experimental.moltenvk_async_submits": @[@"Enabled", @"Disabled"],
      @"experimental.gpu_timing": @[@"Enabled", @"Disabled"],  // REWINDBOX_GPU_TIMING_621
      @"experimental.zcull_on_demand": @[@"Enabled", @"Disabled"],  // REWINDBOX_ZCULL_DEMAND_BO2_621
      // Core 627: per-game A/B tests of the optimizations.
      @"experimental.zcull_wait_guard": @[@"Enabled", @"Disabled"],
      @"experimental.zcull_cond_no_wait": @[@"Enabled", @"Disabled"],
      @"experimental.zcull_conservative_reports": @[@"Enabled", @"Disabled"],
      @"experimental.spu_noop_spin_wait": @[@"Enabled", @"Disabled"],
      @"experimental.spu_qos_below_rsx": @[@"Enabled", @"Disabled"],
      @"experimental.fifo_nop_fast_path": @[@"Enabled", @"Disabled"],
      @"experimental.light_measurement": @[@"Enabled", @"Disabled"],
      @"experimental.zcull_async_reads": @[@"Enabled", @"Disabled"],
      @"experimental.fast_jit_load": @[@"Enabled", @"Disabled"],
      @"experimental.jit_object_release": @[@"Enabled", @"Disabled"],
      @"experimental.spirv_disk_cache": @[@"Enabled", @"Disabled"],
      @"experimental.hardware_crypto": @[@"Enabled", @"Disabled"],
      @"experimental.spu_object_prefetch": @[@"Enabled", @"Disabled"],
      @"experimental.spu_direct_object_hits": @[@"Enabled", @"Disabled"],
      @"experimental.texture_lookup_memo": @[@"Enabled", @"Disabled"],
      @"experimental.zcull_depth_guard": @[@"Enabled", @"Disabled"],
      @"experimental.ppu_grace": @[@"Enabled", @"Disabled"],
      // Core 912: PUT horizon A/B and the two captures started by closing the menu.
      @"experimental.put_epoch_horizon": @[@"Enabled", @"Disabled"],
      @"experimental.heavy_putllc_trace": @[@"Enabled", @"Disabled"],
      @"experimental.ppu_region_profile": @[@"Enabled", @"Disabled"],
    };
  });
  return values;
}

// The (key, value) pairs of one test command, or nil when it is not allowed.
static NSArray<NSArray<NSString*>*>* RPCS3TestSettingChanges(NSString* command, id value) {
  NSDictionary<NSString*, NSArray<NSString*>*>* allowed = RPCS3TestSettingValues();
  if ([command isEqual:@"testReset"]) {
    NSMutableArray<NSArray<NSString*>*>* changes = [NSMutableArray array];
    for (NSString* key in [allowed.allKeys sortedArrayUsingSelector:@selector(compare:)])
      [changes addObject:@[key, @"@inherit"]];
    return changes;
  }
  if (![command isEqual:@"testSetting"] || ![value isKindOfClass:NSDictionary.class]) return nil;
  NSString* key = ((NSDictionary*)value)[@"key"];
  NSString* setting = ((NSDictionary*)value)[@"value"];
  if (![key isKindOfClass:NSString.class] || ![setting isKindOfClass:NSString.class] || !allowed[key]) return nil;
  if (![setting isEqualToString:@"@inherit"] && ![allowed[key] containsObject:setting]) return nil;
  return @[@[key, setting]];
}

// REWINDBOX_CORE_LOG_BOUNDED_621: carries out an admission decision of RPCS3Log.
// A fatal-level line is written at once to RPCS3-last-fatal.log, then every
// admitted line is queued for the journal, LOG_REPEAT / LOG_BUDGET lines first
// (their bytes add up to what the admission reserved); a fatal line then waits
// at most 500 ms for the queue to drain, so the lines before an abort reach the
// kernel; a game-stopped line notifies the plugin (main queue).
static void RPCS3ForwardCoreLog(const char* message, size_t length, const rpcs3_host::core_log_decision& decision,
                                NSString* text) {
  if (decision.fatal) RPCS3RecordFatalLine(message, decision.game_stopped);
  if (!decision.before.empty()) {
    size_t at = 0;
    while (at < decision.before.size()) {
      const size_t newline = decision.before.find('\n', at);
      const size_t end = newline == std::string::npos ? decision.before.size() : newline;
      const std::string piece = decision.before.substr(at, end - at);
      RPCS3CoreLogLine([NSString stringWithUTF8String:piece.c_str()] ?: @"",
                       piece.size() + (newline == std::string::npos ? 0 : 1));
      at = end + 1;
    }
  }
  if (decision.write) {
    RPCS3CoreLogLine(text ?: ([NSString stringWithUTF8String:message] ?: @""), length);
  }
  if (decision.fatal) {
    // At most one drain per second: a thread that logs fatal lines in a loop
    // does not wait 500 ms for each of them.
    static std::atomic<double> lastDrain{0.0};
    const double now = CACurrentMediaTime();
    double previous = lastDrain.load(std::memory_order_relaxed);
    if ((previous == 0.0 || now - previous >= 1.0) &&
        lastDrain.compare_exchange_strong(previous, now, std::memory_order_relaxed)) {
      RPCS3DiagnosticsDrain(500);
    }
  }
  if (decision.game_stopped) {
    // Posted on the main queue: the logging emulator thread never waits for the UI.
    NSString* stopped = text ?: ([NSString stringWithUTF8String:message] ?: @"");
    dispatch_async(dispatch_get_main_queue(), ^{
      [NSNotificationCenter.defaultCenter postNotificationName:kRPCS3GameStoppedNotification
                                                        object:nil
                                                      userInfo:@{@"message": stopped}];
    });
  }
}

// REWINDBOX_CORE_LOG_BOUNDED_621: the admission decision for one line of
// RPCS3Log, then its forwarding. `text` is the line as an NSString when the
// caller already made it.
static void RPCS3AdmitCoreLog(int32_t level, const char* message, BOOL profiler, NSString* text) {
  const size_t length = strlen(message);
  const rpcs3_host::core_log_decision decision = RPCS3CoreLogAdmissionShared().admit(
      level, std::string_view(message, length), profiler, CACurrentMediaTime());
  RPCS3ForwardCoreLog(message, length, decision, text);
}

static void RPCS3Log(void* context, int32_t level, const char* message) {
  Rpcs3InternalBridgePlugin* bridge = (__bridge Rpcs3InternalBridgePlugin*)context;
  if (!bridge || !message) return;
  // REWINDBOX_GRAPHICS_TESTS_612: kept for the accuracy test page (one line per boot).
  if (strstr(message, "RSX renderer: native Metal 4 on ") != nullptr) {
    gRPCS3ActiveMetal4.store(true, std::memory_order_relaxed);
  }
  if (strstr(message, "CONFIG_LAYERS part=rsx") != nullptr) RPCS3RememberRsxConfig(message);
  else if (strstr(message, "CONFIG_LAYERS title=") != nullptr) RPCS3RememberTitleConfig(message);  // REWINDBOX_MENU_RESOLUTION_729
  const std::string executable=RPCS3PPUIdentityFromLog(message);
  if(!executable.empty()) { @synchronized(bridge) {
    if(bridge.observePPUIdentity && !bridge.ppuIdentityConflict) {
      NSString* hash=@(executable.c_str());
      if(bridge.observedPPUHash.length && ![bridge.observedPPUHash isEqual:hash]) { bridge.observedPPUHash=nil;bridge.ppuIdentityConflict=YES; }
      else bridge.observedPPUHash=hash;
    }
  } }

  // NEOSTATION_BUILD283_BOUNDED_CORE_LOG
  // One-time boot facts that every device log must keep whatever the budget
  // or the 2 MiB diagnostic restart: the renderer's GPU/driver line (the only
  // on-device attestation of the linked MoltenVK version), the resolved
  // experimental boot policy and the God of War III MLAA bypass applications.
  // Mirrored before the budget filter below, which the boot-stability test
  // compiles on its own as plain C++ from `const BOOL profiler` onwards.
  if (strstr(message, "Found Vulkan-compatible GPU") != nullptr) {
    RPCS3Milestone(@"renderer_detected", [NSString stringWithUTF8String:message] ?: @"");
  } else if (strstr(message, "Resolved boot policy") != nullptr) {
    RPCS3Milestone(@"boot_policy", [NSString stringWithUTF8String:message] ?: @"");
  } else if (strstr(message, "Applied iOS God of War III") != nullptr) {
    RPCS3Milestone(@"gow3_mlaa_bypass", [NSString stringWithUTF8String:message] ?: @"");
  } else if (RPCS3RestoreTraceDetail(message)) {
    RPCS3RestoreTrace(RPCS3Build487MilestoneText(message));
    return;
  } else if (RPCS3PipelineCacheBoundary(message)) {
    if (RPCS3AdmitPipelineCacheMilestone()) {
      RPCS3Milestone(@"vk_pipeline_cache", RPCS3Build487MilestoneText(message));
    }
  } else if (const char* stage = RPCS3Build487MilestoneStage(message)) {
    // NEOSTATION_BUILD487_HOST_DIAGNOSTICS_V1: boot facts of the audit (D3, D4,
    // D5, D6, D8, D10) survive the 2 MiB diagnostic rotation as milestones.
    if (!RPCS3Build487AdmitBoundedLine(message)) return;
    RPCS3Milestone(@(stage), RPCS3Build487MilestoneText(message));
  }
  // REWINDBOX_CORE_LOG_BOUNDED_621: two kinds of line leave before the Build 283
  // budget below, whose code stays as the dependency run's milestones test
  // compiled it: a fatal-level line (logs::level::fatal = 1), never refused and
  // written at once to RPCS3-last-fatal.log (report_fatal_error aborts right
  // after this callback), and a FREEZE_EPISODE line (REWINDBOX_FREEZE_EPISODE_621),
  // a bounded profiler line like FREEZE_DUMP.
  if (level == 1 || strstr(message, "FREEZE_EPISODE ") != nullptr) {
    RPCS3AdmitCoreLog(level, message, level != 1, nil);
    return;
  }
  // SPUPROF and RANGELOCKPROF are computed by the Core every report period
  // but were never exported: the 7 October 2026 God of War III analysis needs
  // them to attribute SPU compile time and range-lock blockers.
  // NEOSTATION_BUILD487_HOST_DIAGNOSTICS_V1: JITPROF (LLVM phases, every 5 s)
  // and the bounded Build 487 boot/freeze lines are emitted at notice/warning
  // level; like the profiler lines they bypass the level filter and the
  // ordinary budget. The Core bounds FREEZE_DUMP (64 lines / 30 s); the host
  // bounds MUTEX_DESTROY_BUSY before this point (RPCS3Build487AdmitBoundedLine).
  const BOOL profiler =
      strstr(message, "COREPROF ") != nullptr ||
      strstr(message, "COREPROF_RESILIENCE ") != nullptr ||
      strstr(message, "SPUPROF ") != nullptr ||
      strstr(message, "RANGELOCKPROF ") != nullptr ||
      strstr(message, "JITPROF ") != nullptr ||
      strstr(message, "JITMEM ") != nullptr || strstr(message, "JITPAGES ") != nullptr ||
      strstr(message, "JITCPU ") != nullptr || strstr(message, "VMAHEAP ") != nullptr ||
      strstr(message, "JITPROF_BOOT ") != nullptr ||
      strstr(message, "CONFIG_LAYERS ") != nullptr ||
      strstr(message, "NEOSTATION_RESTART ") != nullptr ||
      strstr(message, "SAVESTATE_BOOT ") != nullptr ||
      strstr(message, "SAVESTATE_RESTORE ") != nullptr ||
      strstr(message, "RSX_ACQUIRE ") != nullptr ||
      strstr(message, "FREEZE_DUMP ") != nullptr ||
      strstr(message, "MUTEX_DESTROY_BUSY ") != nullptr;
  // Core already emits bounded video archive/unmap/restore notices. Keep them
  // under the ordinary log budget so device logs can measure real RAM release.
  const BOOL videoArchive = strstr(message, "NEOSWAP_VDEC ") != nullptr;
  if (level > 2 && !profiler && !videoArchive) return;

  static os_unfair_lock budgetLock = OS_UNFAIR_LOCK_INIT;
  static CFTimeInterval budgetWindow = 0;
  static uint32_t budgetCount = 0;
  static uint32_t budgetDropped = 0;
  if (!profiler) {
    const CFTimeInterval now = CACurrentMediaTime();
    BOOL allowed = YES;
    uint32_t dropped = 0;
    os_unfair_lock_lock(&budgetLock);
    if (budgetWindow == 0 || now - budgetWindow >= 1.0) {
      budgetWindow = now;
      budgetCount = 0;
      dropped = budgetDropped;
      budgetDropped = 0;
    }
    if (budgetCount >= 128) {
      allowed = NO;
      ++budgetDropped;
    } else budgetCount++;
    os_unfair_lock_unlock(&budgetLock);
    if (dropped) RPCS3ReportDroppedLines(dropped);
    if (!allowed) return;
  }

  NSString* text = [NSString stringWithUTF8String:message] ?: @"";
  // REWINDBOX_CORE_LOG_BOUNDED_621: then the repeat collapse and the writer
  // backlog (Rpcs3CoreLogAdmission.h, its own per-second budget off since the
  // one above applies), decided on this emulator thread without touching a
  // file; the journal write is asynchronous.
  RPCS3AdmitCoreLog(level, message, profiler, text);
}

static void RPCS3Dispatch(void* context,
                          rpcs3_ios_dispatch_function function,
                          void* functionContext) {
  if (!function) return;
  dispatch_async(dispatch_get_main_queue(), ^{ function(functionContext); });
}

static void RPCS3Progress(void* context,
                          uint32_t current,
                          uint32_t total,
                          const char* detail) {
  Rpcs3InternalBridgePlugin* bridge = (__bridge Rpcs3InternalBridgePlugin*)context;
  if (!bridge) return;
  NSString* text = detail ? ([NSString stringWithUTF8String:detail] ?: @"") : @"";
  RPCS3Diagnostic(@"install_progress", text);
  dispatch_async(dispatch_get_main_queue(), ^{
    [bridge.channel invokeMethod:@"installProgress" arguments:@{
      @"current": @(current), @"total": @(total), @"detail": text,
    }];
  });
}

- (NSString*)lastError {
  if (_api.last_error) {
    const char* value = _api.last_error();
    if (value && value[0]) return [NSString stringWithUTF8String:value] ?: @"Unknown RPCS3 error";
  }
  return @"Unknown RPCS3 error";
}

- (BOOL)loadCoreWithExpandedJit:(BOOL)expanded error:(NSString**)error {
  if (NSString* cpuError = RPCS3CPUCompatibilityError()) {
    if (error) *error = cpuError;
    return NO;
  }
  if (_api.handle) {
    if (self.coreLoadedWithExpandedJit != expanded) {
      if (error) {
        *error = @"RPCS3_CORE_MODE_MISMATCH: JIT arena policy cannot change after the Core is loaded; relaunch RewindBox.";
      }
      return NO;
    }
    return YES;
  }

  _neoSwapRelayClientStats = nullptr;
  _neoSwapRelayClientStatsExt = nullptr;

  // libRPCS3Core.dylib is loaded into NeoStation itself, not a child process.
  // This is debugger authorization only, never proof of usable JIT memory.
  // The final nonce below proves live ownership before this single dlopen.
  if (!RPCS3HostIsDebugged()) {
    if (error) *error = @"RPCS3_DEBUGGER_AUTHORIZATION_MISSING: stage=core_load; kernel CS_DEBUGGED is absent.";
    return NO;
  }

  // NEOSTATION_RPCS3_SINGLE_DLOPEN_V1
  // The proven Build266 Core may prepare JIT pages during this one dlopen.
  // StikJIT is already attached and owns that transaction. Never retry dlopen
  // through a second path.
  NSString* frameworks = NSBundle.mainBundle.privateFrameworksPath ?: @"";
  NSString* path =
      [frameworks stringByAppendingPathComponent:@"libRPCS3Core.dylib"];
  if (![NSFileManager.defaultManager fileExistsAtPath:path]) {
    NSString* fallback = [NSBundle.mainBundle.bundlePath
        stringByAppendingPathComponent:@"Frameworks/libRPCS3Core.dylib"];
    if ([NSFileManager.defaultManager fileExistsAtPath:fallback]) {
      path = fallback;
    }
  }
  if (![NSFileManager.defaultManager fileExistsAtPath:path]) {
    if (error) *error = @"RPCS3_CORE_MISSING: libRPCS3Core.dylib is missing from RewindBox Frameworks.";
    return NO;
  }

  if (@available(iOS 26.0, *)) {
    RPCS3Milestone(@"core_handoff_begin",
                    @"Final debugger nonce proof immediately before dlopen");
    if (!RPCS3JitConfirmCoreLoadHandoff()) {
      RPCS3Milestone(@"core_handoff_end", @"rejected; dlopen blocked");
      if (error) {
        *error = @"RPCS3_JIT_HANDOFF_FAILED: Universal debugger did not acknowledge the final Core-load nonce; dlopen was blocked.";
      }
      return NO;
    }
    RPCS3Milestone(@"core_handoff_end", @"verified; entering dlopen");
  }

  // REWINDBOX_HOST_MEMORY_BEFORE_CORE_650: IPA 650 logs (4 Nov 2026): the AC
  // process that lost its GPU (VK_ERROR_DEVICE_LOST) already had 2.5 GB of
  // compressed pages at its first in-game memory sample, after 6.5 minutes in the
  // RewindBox UI (0 compressed for the process relaunched 15 s after its start;
  // 4.7 GB footprint against the 6655 MiB process limit). No line measured the
  // process right before the Core loaded. This one does, returns the malloc
  // zones' free pages to the kernel (malloc_zone_pressure_relief, free memory
  // only: nothing live is released) and measures again, so the next device log
  // attributes the pre-game footprint, resident, compressed and jetsam headroom.
  {
    task_vm_info_data_t before = {};
    const BOOL measuredBefore = RPCS3TaskVMInfo(&before);
    const uint64_t availableBefore = os_proc_available_memory();
    const size_t relieved = malloc_zone_pressure_relief(NULL, 0);
    task_vm_info_data_t after = {};
    const BOOL measuredAfter = RPCS3TaskVMInfo(&after);
    RPCS3Milestone(@"host_memory_before_core_load", [NSString stringWithFormat:
        @"valid=%d footprint=%llu resident=%llu compressed=%llu available=%llu thermal=%ld "
        @"malloc_relief=%zu valid_after=%d footprint_after=%llu compressed_after=%llu available_after=%llu physical=%llu",
        measuredBefore ? 1 : 0, (unsigned long long)before.phys_footprint, (unsigned long long)before.resident_size,
        (unsigned long long)before.compressed, (unsigned long long)availableBefore,
        (long)NSProcessInfo.processInfo.thermalState, relieved, measuredAfter ? 1 : 0,
        (unsigned long long)after.phys_footprint, (unsigned long long)after.compressed,
        (unsigned long long)os_proc_available_memory(),
        (unsigned long long)NSProcessInfo.processInfo.physicalMemory]);
  }

  RPCS3Milestone(@"core_load_begin",
                  expanded ? @"expanded arena" : @"standard arena");
  void* handle = NULL;
  NSString* lastLoadError = @"unknown";
  dlerror();
  {
    // stderr capture is scoped to this single deterministic dlopen. A passive
    // Core must return from this boundary before explicit JIT initialization.
    RPCS3EarlyLoaderCapture earlyLoaderCapture;
    handle = dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
  }
  if (!handle) {
    const char* loadError = dlerror();
    if (loadError) {
      lastLoadError = [NSString stringWithUTF8String:loadError] ?: @"unknown";
    }
    RPCS3Milestone(@"core_load_end",
                    [NSString stringWithFormat:@"dlopen failed: %@", lastLoadError]);
    if (error) {
      *error = [NSString stringWithFormat:
          @"RPCS3_CORE_DLOPEN_FAILED: %@", lastLoadError];
    }
    return NO;
  }
  RPCS3Milestone(@"core_load_end", @"loaded through the single debugger-attached Build266 path");

#define LOAD(name, field) do { _api.field = (__typeof__(_api.field))dlsym(handle, name); if (!_api.field) { if (error) *error = [NSString stringWithFormat:@"RPCS3_CORE_SYMBOL_MISSING: %s", name]; dlclose(handle); memset(&_api, 0, sizeof(_api)); self.coreLoadedWithExpandedJit = NO; return NO; } } while (0)
  _api.handle = handle;
  self.coreLoadedWithExpandedJit = expanded;
  LOAD("rpcs3_ios_abi_version", abi_version);
  LOAD("rpcs3_ios_build_info", build_info);
  LOAD("rpcs3_ios_initialize", initialize);
  LOAD("rpcs3_ios_firmware_version", firmware_version);
  LOAD("rpcs3_ios_install_firmware", install_firmware);
  LOAD("rpcs3_ios_install_package", install_package);
  LOAD("rpcs3_ios_install_iso", install_iso);
  LOAD("rpcs3_ios_install_zip", install_zip);
  LOAD("rpcs3_ios_install_folder", install_folder);
  LOAD("rpcs3_ios_set_display_surface", set_display_surface);
  LOAD("rpcs3_ios_set_pad_state", set_pad_state);
  LOAD("rpcs3_ios_set_game_setting", set_game_setting);
  LOAD("rpcs3_ios_boot_game", boot_game);
  LOAD("rpcs3_ios_get_emulation_state", get_emulation_state);
  LOAD("rpcs3_ios_get_performance_metrics", get_performance_metrics);
  LOAD("neostation_rpcs3_ios_save_state", save_state);
  LOAD("neostation_rpcs3_ios_save_state_slot", save_state_slot);
  LOAD("neostation_rpcs3_ios_get_savestate_status", get_savestate_status);
  LOAD("neostation_rpcs3_ios_enumerate_savestates_live", enumerate_savestates_live);
  LOAD("rpcs3_ios_stop_emulation", stop_emulation);
  LOAD("rpcs3_ios_shutdown", shutdown);
  LOAD("rpcs3_ios_last_error", last_error);
#undef LOAD
  if (_api.abi_version() != kExpectedAbi) {
    if (error) *error = [NSString stringWithFormat:@"RPCS3_CORE_ABI_MISMATCH: got %u expected %u.", _api.abi_version(), kExpectedAbi];
    dlclose(handle);
    memset(&_api, 0, sizeof(_api));
    self.coreLoadedWithExpandedJit = NO;
    return NO;
  }
  // NeoSwap is a separately versioned, optional HOST service, never another
  // allocator instance linked into this Core. Bind before initialize/boot.
  using NeoSwapBinder = int32_t (*)(const NeoSwapAPI*);
  auto bindSwap = reinterpret_cast<NeoSwapBinder>(dlsym(handle, "rpcs3_ios_set_neoswap_api"));
  using CompilerBinder = int32_t (*)(const NeoSwapCompilerAPI*);
  const auto bindCompiler = reinterpret_cast<CompilerBinder>(dlsym(handle, "rpcs3_ios_set_compiler_budget_api"));
  if (bindCompiler) bindCompiler(NeoSwap_GetCompilerAPI(NEOSWAP_COMPILER_ABI));
  const int swapResult = bindSwap ? bindSwap(NeoSwap_GetAPI(NEOSWAP_ABI)) : NEOSWAP_INVALID;
  // Guest shared-memory objects choose their backing on their first map and
  // cannot be switched later without breaking g_base/g_sudo alias coherence.
  // Therefore do not let Core initialization race ahead of relay preparation:
  // a 2.5 s timeout produced Build378 sessions that permanently fell back to
  // files even though the 8 GiB relay became ready seconds later.
  const int relayReady = NeoSwapExperimentProfile().relay()
      ? NeoSwapRelay_WaitReady(10000) : NEOSWAP_RELAY_DISABLED;
  auto bindRelay = reinterpret_cast<rpcs3_ios_neoswap_relay_binder>(
      dlsym(handle, "rpcs3_ios_set_neoswap_relay_api"));
  const int relayResult = bindRelay ? bindRelay(NeoSwap_GetRelayAPI(NEOSWAP_RELAY_ABI)) : NEOSWAP_RELAY_INVALID;
  RPCS3Diagnostic(@"neoswap_relay_client", [NSString stringWithFormat:
      @"abi=1 prepare_result=%d bind_result=%d scope=GUEST_DATA shared_aliases=1 executable=0",
      relayReady, relayResult]);
  // Preparation failure before the first guest map uses Core's ordinary
  // backing. The Core chooses once per object and preserves every alias;
  // a binder/ABI failure remains fatal and is never disguised as a fallback.
  if (relayReady != NEOSWAP_RELAY_OK) RPCS3Diagnostic(@"neoswap_relay_fallback",
      [NSString stringWithFormat:@"prepare_result=%d mode=%s backing=ordinary_before_first_map",
       relayReady, NeoSwapExperimentProfile().name()]);
  if (swapResult != NEOSWAP_OK || relayResult != NEOSWAP_RELAY_OK) {
    if (error) *error = [NSString stringWithFormat:
        @"RPCS3_NEOSWAP_NOT_READY: allocator=%d relay_prepare=%d relay_bind=%d; retry after NeoSwap preparation completes.",
        swapResult, relayReady, relayResult];
    dlclose(handle);
    memset(&_api, 0, sizeof(_api));
    self.coreLoadedWithExpandedJit = NO;
    _neoSwapClientStats = nullptr;
    return NO;
  }
  // Optional prepared guest objects use their own ABI. An older Core keeps
  // its existing first-map policy; no main Core or relay-v1 layout changes.
  auto bindPreparedRelay = reinterpret_cast<rpcs3_ios_neoswap_prepared_relay_binder>(
      dlsym(handle, "rpcs3_ios_set_neoswap_prepared_relay_api"));
  const auto* preparedRelay = NeoSwap_GetPreparedRelayAPI(NEOSWAP_PREPARED_RELAY_ABI);
  const int preparedRelayResult = bindPreparedRelay && preparedRelay
      ? bindPreparedRelay(preparedRelay) : NEOSWAP_RELAY_DISABLED;
  _neoSwapRelayClientStats = reinterpret_cast<rpcs3_ios_neoswap_relay_stats_getter>(
      dlsym(handle, "rpcs3_ios_get_neoswap_relay_client_stats"));
  RPCS3Diagnostic(@"neoswap_prepared_guest_client", [NSString stringWithFormat:
      @"abi=1 bind_result=%d host_api=%d core_binder=%d stats=%d scope=new_unpublished_guest_objects",
      preparedRelayResult, preparedRelay != nullptr, bindPreparedRelay != nullptr,
      _neoSwapRelayClientStats != nullptr]);
  // Build 444: optional direct admission on a stock miss, separate ABI. An
  // older Core keeps the Build 441 ready-only gameplay policy.
  auto bindDirectRelay = reinterpret_cast<rpcs3_ios_neoswap_direct_relay_binder>(
      dlsym(handle, "rpcs3_ios_set_neoswap_direct_relay_api"));
  const auto* directRelay = NeoSwap_GetDirectRelayAPI(NEOSWAP_DIRECT_RELAY_ABI);
  const int directRelayResult = bindDirectRelay && directRelay
      ? bindDirectRelay(directRelay) : NEOSWAP_RELAY_DISABLED;
  _neoSwapRelayClientStatsExt = reinterpret_cast<rpcs3_ios_neoswap_relay_stats_ext_getter>(
      dlsym(handle, "rpcs3_ios_get_neoswap_relay_client_stats_ext"));
  RPCS3Diagnostic(@"neoswap_direct_guest_client", [NSString stringWithFormat:
      @"abi=1 bind_result=%d host_api=%d core_binder=%d stats_ext=%d scope=gameplay_stock_miss_direct_admission",
      directRelayResult, directRelay != nullptr, bindDirectRelay != nullptr,
      _neoSwapRelayClientStatsExt != nullptr]);
  using StorageBinder = int32_t (*)(const NeoSwapStorageAPI*);
  auto bindStorage = reinterpret_cast<StorageBinder>(dlsym(handle, "rpcs3_ios_set_storage_cache_api"));
  const int storageResult = bindStorage ? bindStorage(NeoSwapStorage_GetAPI(NEOSWAP_STORAGE_ABI)) : NS_STORAGE_DISABLED;
  NeoSwapStorage_SetBinderResult(storageResult);
  using SourceBinder = int32_t (*)(const NeoSwapSourceAPI*);
  auto bindSource = reinterpret_cast<SourceBinder>(dlsym(handle, "rpcs3_ios_set_source_archive_api"));
  const int sourceResult = bindSource ? bindSource(NeoSwapStorage_GetSourceAPI(NEOSWAP_SOURCE_ABI)) : NS_SOURCE_DISABLED;
  NeoSwapStorage_SetSourceBinderResult(sourceResult);
  RPCS3Diagnostic(@"neoswap_glsl_archive", [NSString stringWithFormat:
      @"abi=1 bind=%d scope=owned_GLSL_after_module_create admission=no_disk_wait restore=debug_utility_copy",
      sourceResult]);
  RPCS3Diagnostic(@"neoswap_shader_storage", [NSString stringWithFormat:
      @"abi=1 bind=%d requested=%d scope=regenerable_SPIRV cache_miss=recompile_no_disk_wait",
      storageResult, NeoSwapStorage_GetPreference()]);
  NeoSwap_RegisterClient(NEOSWAP_RPCS3);
  _neoSwapClientStats = reinterpret_cast<int32_t (*)(NeoSwapClientStats*)>(
      dlsym(handle, "rpcs3_ios_get_neoswap_client_stats"));
  RPCS3Diagnostic(@"neoswap_client", [NSString stringWithFormat:
      @"abi=1 result=%d scope=RSX_CPU_DATA min=1MiB all_titles=1 stats=%d",
      swapResult, _neoSwapClientStats != nullptr]);
  return YES;
}

- (NSDictionary*)statusPayload:(rpcs3_ios_status)status {
  NSString* message = status == 0 ? @"" : [self lastError];
  NSString* code = status == 0 ? @"RPCS3_OK" : [NSString stringWithFormat:@"RPCS3_CORE_STATUS_%d", status];
  if ([message hasPrefix:@"RPCS3_"]) {
    code = [message componentsSeparatedByCharactersInSet:
        [NSCharacterSet characterSetWithCharactersInString:@" :\n"]].firstObject ?: code;
  }
  return @{@"success": @(status == 0), @"status": @(status), @"code": code,
    @"message": message ?: @"", @"stage": @"core"};
}

- (BOOL)activateRPCS3AudioSession:(NSString**)fatalError {
  AVAudioSession* session = AVAudioSession.sharedInstance;
  NSError* error = nil;
  if (!self.audioPolicyCaptured) {
    self.previousAudioCategory = session.category;
    self.previousAudioMode = session.mode;
    self.previousAudioOptions = session.categoryOptions;
    self.previousPreferredSampleRate = session.preferredSampleRate;
    self.previousPreferredIOBufferDuration = session.preferredIOBufferDuration;
    self.audioPolicyCaptured = YES;
  }

  if (![session setCategory:AVAudioSessionCategoryPlayback
                        mode:AVAudioSessionModeDefault
                     options:0
                       error:&error]) {
    if (fatalError) *fatalError = [NSString stringWithFormat:@"RPCS3 audio category failed: %@", error.localizedDescription ?: @"unknown error"];
    return NO;
  }

  // RPCS3's iOS backend models a 512-frame callback at 48 kHz. Pin the host
  // route to that cadence before RemoteIO opens; letting iOS choose a much
  // shorter slice causes the emulator mixer to be drained too aggressively and
  // presents as repeated underruns/crackle under PS3 CPU load.
  NSError* sampleError = nil;
  [session setPreferredSampleRate:48000.0 error:&sampleError];
  NSError* bufferError = nil;
  [session setPreferredIOBufferDuration:(512.0 / 48000.0) error:&bufferError];
  error = nil;
  if (![session setActive:YES error:&error]) {
    if (fatalError) *fatalError = [NSString stringWithFormat:@"RPCS3 audio session activation failed: %@", error.localizedDescription ?: @"unknown error"];
    return NO;
  }
  self.audioSessionActive = YES;

  NSString* warning = @"";
  if (sampleError || bufferError) {
    warning = [NSString stringWithFormat:@" preferenceWarning=%@/%@",
        sampleError.localizedDescription ?: @"none", bufferError.localizedDescription ?: @"none"];
  }
  RPCS3Diagnostic(@"audio_session_active", [NSString stringWithFormat:
      @"rate=%.1fHz ioBuffer=%.3fms outputLatency=%.3fms%@",
      session.sampleRate, session.IOBufferDuration * 1000.0,
      session.outputLatency * 1000.0, warning]);
  return YES;
}

- (void)deactivateRPCS3AudioSession {
  if (!self.audioSessionActive && !self.audioPolicyCaptured) return;
  AVAudioSession* session = AVAudioSession.sharedInstance;
  NSError* error = nil;

  if (self.audioPolicyCaptured) {
    // RPCS3 owns `.playback` only while its game view is active. Always
    // return to NeoStation's ambient policy instead of replaying a category
    // that another native component may have changed after capture.
    [session setCategory:AVAudioSessionCategoryAmbient
                    mode:AVAudioSessionModeDefault
                 options:AVAudioSessionCategoryOptionMixWithOthers
                   error:&error];
    if (error == nil && self.previousPreferredSampleRate > 0.0) {
      [session setPreferredSampleRate:self.previousPreferredSampleRate error:&error];
    }
    if (error == nil && self.previousPreferredIOBufferDuration > 0.0) {
      [session setPreferredIOBufferDuration:self.previousPreferredIOBufferDuration error:&error];
    }
    if (error == nil && UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
      [session setActive:YES error:&error];
    }
  } else {
    [session setActive:NO
           withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                 error:&error];
  }

  RPCS3Diagnostic(@"audio_session_inactive",
                  error ? error.localizedDescription : @"frontend audio policy restored");
  self.audioSessionActive = NO;
  self.audioPolicyCaptured = NO;
  self.previousAudioCategory = nil;
  self.previousAudioMode = nil;
  self.previousAudioOptions = 0;
  self.previousPreferredSampleRate = 0.0;
  self.previousPreferredIOBufferDuration = 0.0;
}

- (void)showMessage:(NSString*)title message:(NSString*)message {
  dispatch_async(dispatch_get_main_queue(), ^{
    RPCS3GameViewController* controller = self.gameController;
    if (!controller || controller.presentedViewController) return;
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:[self localized:@"ok"] style:UIAlertActionStyleDefault handler:nil]];
    [controller presentViewController:alert animated:YES completion:nil];
  });
}

- (void)setPerformanceSamplingEnabled:(BOOL)enabled {
  if (!NSThread.isMainThread) {
    __weak Rpcs3InternalBridgePlugin* weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf setPerformanceSamplingEnabled:enabled]; });
    return;
  }
  // This nonatomic UIKit owner belongs to main. Carry only a weak reference
  // across the runtime queue; dereference and fence it back on main.
  __weak RPCS3GameViewController* weakSampledOwner = self.gameController;
  dispatch_async(_runtimeQueue, ^{
    if (!enabled) {
      if (self->_performanceTimer) {
        dispatch_source_cancel(self->_performanceTimer);
        self->_performanceTimer = nil;
      }
      return;
    }
    if (self->_performanceTimer) return;
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self->_runtimeQueue);
    self->_performanceTimer = timer;
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 0),
                              (uint64_t)(0.5 * NSEC_PER_SEC),
                              (uint64_t)(0.05 * NSEC_PER_SEC));
    __weak Rpcs3InternalBridgePlugin* weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
      Rpcs3InternalBridgePlugin* strongSelf = weakSelf;
      if (!strongSelf) return;
      // ABI 30 advances a shared frame/time baseline on EVERY getter call.
      // The diagnostic timer is the sole producer; overlay toggles only read.
      const double timestamp = CACurrentMediaTime() * 1000.0;
      const auto sample = strongSelf->_performanceSnapshot.read(strongSelf->_performanceEpoch, timestamp);
      NeoSwapClientStats client = {};
      client.struct_size = sizeof(client);
      client.abi_version = NEOSWAP_CLIENT_STATS_ABI;
      const BOOL clientValid = strongSelf->_neoSwapClientStats &&
          strongSelf->_neoSwapClientStats(&client) == NEOSWAP_OK;
      NeoSwapHostStats host = {};
      const BOOL hostValid = NeoSwap_HostSnapshot(&host) == NEOSWAP_OK;
      const uint64_t processFootprintBytes = RPCS3ProcessFootprintBytes();
      NSDictionary* relay = NeoSwapRelay_Diagnostics();
      // Older or unavailable diagnostics cannot prove active guest donation.
      // Never fall back to total relay backing: that includes idle host shelves.
      const BOOL relayGuestMeasured = [relay[@"guestPublishedLiveBackingBytes"] isKindOfClass:NSNumber.class];
      const uint64_t relayGuestPublishedBytes = relayGuestMeasured
          ? [relay[@"guestPublishedLiveBackingBytes"] unsignedLongLongValue] : 0;
      NSDictionary<NSString*, NSString*>* titleConfig = RPCS3RsxConfigSnapshot(strongSelf.activeTitleId);
      NSString* ppuDecoder = titleConfig[@"ppu_decoder"];
      NSString* cpuMode = (ppuDecoder.length > 0 &&
                           [ppuDecoder.lowercaseString containsString:@"interpreter"])
                              ? @"INT"
                              : @"JIT";
      NSString* frameLimit = titleConfig[@"frame_limit"];
      dispatch_async(dispatch_get_main_queue(), ^{
        RPCS3GameViewController* sampledOwner = weakSampledOwner;
        if (!sampledOwner || strongSelf.gameController != sampledOwner || !sampledOwner.showingPerformance) return;
        if (sample.epoch != strongSelf->_performanceDisplayEpoch.load(std::memory_order_acquire)) return;
        RPCS3GameViewController* owner = sampledOwner;
        const auto displaySample = RPCS3PerformanceSnapshot::afterDelay(
            sample, CACurrentMediaTime() * 1000.0 - timestamp);
        const auto metrics = displaySample.metrics;
        [owner.performanceOverlay appendMetricsWithFPS:metrics.frames_per_second
                                                   cpu:metrics.cpu_usage_percent
                                                   gpu:metrics.gpu_usage_percent
                                            memoryUsed:metrics.memory_used_bytes
                                           memoryTotal:metrics.memory_total_bytes
                                           validFields:metrics.valid_fields
                                             timestamp:timestamp];
        [owner.performanceOverlay appendNeoSwapWithClient:clientValid ? &client : nullptr
                                                    host:hostValid ? &host : nullptr
                                          relayGuestPublishedBytes:relayGuestPublishedBytes
                                           relayGuestMeasured:relayGuestMeasured
                                   processFootprintBytes:processFootprintBytes
                                               timestamp:timestamp];
        owner.performanceOverlay.hidden = YES;
        [owner.unifiedPerformanceHud rb_updateRpcs3Metrics:&metrics
                                                 hostValid:hostValid
                                                      host:hostValid ? &host : nullptr
                                  relayGuestPublishedBytes:relayGuestPublishedBytes
                                        relayGuestMeasured:relayGuestMeasured
                                     processFootprintBytes:processFootprintBytes
                                                   cpuMode:cpuMode
                                                frameLimit:frameLimit
                                               graphicsApi:(gRPCS3ActiveMetal4.load(std::memory_order_relaxed) ? @"M4" : @"MVK")
                                                    locale:owner.uiLocale];
      });
    });
    dispatch_resume(timer);
  });
}

// NEOSTATION_RPCS3_PERFORMANCE_TELEMETRY_V1: one buffered sample per second, outside emulation hot paths.
- (void)startDiagnosticPerformanceSampling {
  if (_diagnosticPerformanceTimer || !_api.get_performance_metrics || !self.activeTitleId.length) return;
  const uint64_t producerGeneration = ++_performanceProducerGeneration;
  _diagnosticPerformanceSamples = 0;
  _diagnosticFpsTotal = 0.0;
  _diagnosticMinimumFps = 0.0;
  _diagnosticPeakMemory = 0;
  _diagnosticMinimumAvailableMemory = UINT64_MAX;
  _diagnosticWorstThermalState = NSProcessInfoThermalStateNominal;
  _diagnosticFrameRateHold = {};
  _diagnosticPreviousGuestFrames = 0;
  _diagnosticGuestFramesKnown = NO;

  dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _runtimeQueue);
  _diagnosticPerformanceTimer = timer;
  dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
                            NSEC_PER_SEC, (uint64_t)(0.1 * NSEC_PER_SEC));
  __weak Rpcs3InternalBridgePlugin* weakSelf = self;
  dispatch_source_set_event_handler(timer, ^{
    Rpcs3InternalBridgePlugin* strongSelf = weakSelf;
    if (!strongSelf || !strongSelf.activeTitleId.length ||
        strongSelf->_performanceProducerGeneration != producerGeneration) return;
    const uint64_t epoch = strongSelf->_performanceEpoch;
    if (!strongSelf->_performanceSnapshot.accepts(epoch)) return;
    RPCS3SampleNeoSwapGuestStats(strongSelf->_neoSwapRelayClientStats, strongSelf.activeTitleId, epoch, "sample");
    RPCS3SampleNeoSwapGuestStatsExt(strongSelf->_neoSwapRelayClientStatsExt, strongSelf.activeTitleId, epoch, "sample");
    rpcs3_ios_performance_metrics metrics = {};
    metrics.size = sizeof(metrics);
    const rpcs3_ios_status metricStatus = strongSelf->_api.get_performance_metrics(&metrics);
    const double sampleTimestamp = CACurrentMediaTime() * 1000.0;
    if (!strongSelf->_performanceSnapshot.publish(epoch, metrics, metricStatus, sampleTimestamp)) return;
    const auto sample = strongSelf->_performanceSnapshot.read(epoch, sampleTimestamp);
    metrics = sample.metrics;

    const NSInteger thermal = NSProcessInfo.processInfo.thermalState;
    const uint64_t availableMemory = os_proc_available_memory();
    NeoSwapClientStats client = {};
    client.struct_size = sizeof(client);
    client.abi_version = NEOSWAP_CLIENT_STATS_ABI;
    const BOOL clientValid = strongSelf->_neoSwapClientStats &&
        strongSelf->_neoSwapClientStats(&client) == NEOSWAP_OK;
    NeoSwapHostStats host = {};
    const BOOL hostValid = NeoSwap_HostSnapshot(&host) == NEOSWAP_OK;
    NSDictionary* relay = NeoSwapRelay_Diagnostics();
    strongSelf->_diagnosticWorstThermalState = MAX(strongSelf->_diagnosticWorstThermalState, thermal);
    strongSelf->_diagnosticMinimumAvailableMemory = MIN(strongSelf->_diagnosticMinimumAvailableMemory, availableMemory);
    if (metrics.valid_fields & rpcs3_ios_performance_memory) {
      strongSelf->_diagnosticPeakMemory = MAX(strongSelf->_diagnosticPeakMemory, metrics.memory_used_bytes);
    }
    const BOOL fpsValid = NeoSwapFPSValid(metrics.frames_per_second, metrics.valid_fields);
    if (fpsValid) {
      if (strongSelf->_diagnosticPerformanceSamples == 0 || metrics.frames_per_second < strongSelf->_diagnosticMinimumFps) {
        strongSelf->_diagnosticMinimumFps = metrics.frames_per_second;
      }
      strongSelf->_diagnosticFpsTotal += metrics.frames_per_second;
      strongSelf->_diagnosticPerformanceSamples++;
      strongSelf->_diagnosticFrameRateHold.record(metrics.frames_per_second);
    }

    NSString* fpsDiagnostic = fpsValid
        ? [NSString stringWithFormat:@"%.2f", metrics.frames_per_second] : @"unavailable";
    // NEOSTATION_BUILD487_HOST_DIAGNOSTICS_V1 (D1): emulator state, boot progress
    // (permille), guest flips since the previous sample (never native-UI
    // presents) and the overlay flag, "-" when an older Core leaves them invalid.
    NSString* emuStateDiagnostic = (metrics.valid_fields & rpcs3_ios_performance_state)
        ? @(RPCS3EmulationStateName(metrics.emulation_state)) : @"-";
    NSString* bootProgressDiagnostic = (metrics.valid_fields & rpcs3_ios_performance_boot_progress)
        ? [NSString stringWithFormat:@"%u/%u", metrics.boot_progress_completed, metrics.boot_progress_total] : @"-";
    NSString* guestFramesDiagnostic = @"-";
    if (metrics.valid_fields & rpcs3_ios_performance_guest_frames) {
      const uint64_t total = metrics.guest_frames_presented;
      const uint64_t previous = strongSelf->_diagnosticGuestFramesKnown ? strongSelf->_diagnosticPreviousGuestFrames : 0;
      // A recreated renderer restarts the cumulative counter: count from zero.
      const uint64_t delta = total >= previous ? total - previous : total;
      guestFramesDiagnostic = [NSString stringWithFormat:@"%llu", (unsigned long long)delta];
      strongSelf->_diagnosticPreviousGuestFrames = total;
      strongSelf->_diagnosticGuestFramesKnown = YES;
    }
    NSString* nativeUIDiagnostic = (metrics.valid_fields & rpcs3_ios_performance_native_ui)
        ? (metrics.native_ui_visible ? @"1" : @"0") : @"-";
    RPCS3Diagnostic(@"performance_sample", [NSString stringWithFormat:
        @"title=%@ valid=0x%x fps=%@ cpu=%.1f rsx=%.1f memory=%llu/%llu available=%llu thermal=%ld sample_epoch=%llu sample_status=%d sample_age_ms=%.1f swap_rpc_total_live=%llu swap_rpc_shared_live=%llu swap_file_ready=%d swap_host=%d swap_stats=%d swap_small=%llu swap_attempts=%llu swap_failures=%llu swap_successes=%llu swap_last=%d donor_state=%d donor_count=%u donor_lost=%u donor_first_pid=%d donor_generation=%llu donor_target=%llu donor_prepared=%llu donor_shared_live=%llu donor_retained=%llu donor_retained_live=%llu donor_resident=%llu donor_accounted_compressed=%llu donor_footprint=%llu donor_nonvolatile=%llu donor_nonvolatile_compressed=%llu donor_stage=%d donor_kernel=%d relay_ready=%d relay_live=%llu relay_peak=%llu relay_objects=%llu relay_aliases=%llu relay_mapped=%llu process_resident=%llu emu_state=%@ boot_progress=%@ guest_frames=%@ native_ui=%@",
        strongSelf.activeTitleId, metrics.valid_fields, fpsDiagnostic,
        metrics.cpu_usage_percent, metrics.gpu_usage_percent,
        (unsigned long long)metrics.memory_used_bytes,
        (unsigned long long)metrics.memory_total_bytes,
        (unsigned long long)availableMemory, (long)thermal,
        (unsigned long long)epoch, sample.status, sample.ageMs,
        (unsigned long long)NeoSwap_LiveBytes(NEOSWAP_RPCS3),
        (unsigned long long)host.owner_donated_live_bytes[NEOSWAP_RPCS3],
        !!(host.file_ready_owner_mask & (1u << NEOSWAP_RPCS3)), hostValid, clientValid,
        (unsigned long long)client.skipped_small,
        (unsigned long long)client.eligible_attempts,
        (unsigned long long)client.failed_allocations,
        (unsigned long long)client.successful_allocations, client.last_result,
        host.donation_state, (unsigned)host.donor_count, (unsigned)host.donor_lost_count,
        host.donor_pid, (unsigned long long)host.donor_generation,
        (unsigned long long)host.donor_target_bytes,
        (unsigned long long)host.donor_prepared_bytes,
        (unsigned long long)host.donated_live_bytes,
        (unsigned long long)host.donor_retained_bytes,
        (unsigned long long)host.donor_retained_live_bytes,
        (unsigned long long)host.donor_resident_bytes,
        (unsigned long long)host.donor_accounted_compressed_bytes,
        (unsigned long long)host.donor_footprint_bytes,
        (unsigned long long)host.donor_nonvolatile_bytes,
        (unsigned long long)host.donor_compressed_bytes,
        host.donation_last_stage, host.donation_last_kernel_result,
        [relay[@"ready"] boolValue],
        (unsigned long long)[relay[@"liveBackingBytes"] unsignedLongLongValue],
        (unsigned long long)[relay[@"peakLiveBackingBytes"] unsignedLongLongValue],
        (unsigned long long)[relay[@"objectCount"] unsignedLongLongValue],
        (unsigned long long)[relay[@"aliasCount"] unsignedLongLongValue],
        (unsigned long long)[relay[@"mappedAliasBytes"] unsignedLongLongValue],
        (unsigned long long)RPCS3ProcessResidentBytes(),
        emuStateDiagnostic, bootProgressDiagnostic, guestFramesDiagnostic, nativeUIDiagnostic]);
  });
  dispatch_resume(timer);
}

- (void)stopDiagnosticPerformanceSampling {
  ++_performanceProducerGeneration;
  if (_diagnosticPerformanceTimer) {
    dispatch_source_cancel(_diagnosticPerformanceTimer);
    _diagnosticPerformanceTimer = nil;
  }
  [self invalidatePerformanceSnapshotForBoot];
  _performanceSnapshot.end();
  if (_diagnosticPerformanceSamples > 0) {
    const double average = _diagnosticFpsTotal / (double)_diagnosticPerformanceSamples;
    // NEOSTATION_RPCS3_FPS_HOLD_V1: the 30 fps target is measured as a hold
    // ratio and as the longest run below it, not only as an average.
    RPCS3Diagnostic(@"performance_summary", [NSString stringWithFormat:
        @"title=%@ samples=%llu average_fps=%.2f minimum_fps=%.2f peak_memory=%llu minimum_available=%llu worst_thermal=%ld fps_target=%.0f fps_hold=%.1f%% below_target_samples=%llu longest_below_target_run_s=%llu below_target_mean_fps=%.2f constant=%d",
        self.activeTitleId ?: @"", (unsigned long long)_diagnosticPerformanceSamples,
        average, _diagnosticMinimumFps, (unsigned long long)_diagnosticPeakMemory,
        (unsigned long long)(_diagnosticMinimumAvailableMemory == UINT64_MAX ? 0 : _diagnosticMinimumAvailableMemory),
        (long)_diagnosticWorstThermalState,
        _diagnosticFrameRateHold.target, _diagnosticFrameRateHold.holdRatio() * 100.0,
        (unsigned long long)_diagnosticFrameRateHold.belowSamples(),
        (unsigned long long)_diagnosticFrameRateHold.longestBelowRun,
        _diagnosticFrameRateHold.belowMeanFps(), _diagnosticFrameRateHold.constant() ? 1 : 0]);
  }
  _diagnosticPerformanceSamples = 0;
}

// All host boot/restart paths use this entry without changing settings or
// Core behavior. Internal language/settings/savestate restarts keep the single
// sampler alive, but an old session's FPS cannot survive a new Core baseline.
- (void)invalidatePerformanceSnapshotForBoot {
  if (++_performanceEpoch == 0) ++_performanceEpoch;
  _performanceSnapshot.begin(_performanceEpoch);
  _performanceDisplayEpoch.store(_performanceEpoch, std::memory_order_release);
  gRPCS3ActiveMetal4.store(false, std::memory_order_relaxed);
}

- (rpcs3_ios_status)bootTitleForCore:(const char*)title savestate:(const char*)identifier {
  NSString* guestTitle = title ? [NSString stringWithUTF8String:title] : @"";
  // Existing Core APIs require emulation stopped. All boot/restart paths
  // converge here, so deferred selections never become a live memory patch.
  if (self.unifiedCheats && ![self.unifiedCheats applyPendingWhileStoppedForTitle:guestTitle]) {
    RPCS3Diagnostic(@"cheats.prepare_failed",self.unifiedCheats.bootSafe
        ? @"The pending catalogue was retained; existing patch files were preserved. Normal boot continues."
        : @"Original patch transaction recovery failed; boot is withheld until recovery succeeds.");
    if (!self.unifiedCheats.bootSafe) return -1;
  }
  self.activeGameVersion=[self.unifiedCheats installedVersionForTitle:guestTitle] ?: @"";
  [self invalidatePerformanceSnapshotForBoot];
  RPCS3SampleNeoSwapGuestStats(_neoSwapRelayClientStats, guestTitle, _performanceEpoch, "before_boot");
  RPCS3SampleNeoSwapGuestStatsExt(_neoSwapRelayClientStatsExt, guestTitle, _performanceEpoch, "before_boot");
  @synchronized(self){self.observedPPUHash=nil;self.ppuIdentityConflict=NO;self.observePPUIdentity=YES;}
  const rpcs3_ios_status status = _api.boot_game(title, identifier);
  RPCS3SampleNeoSwapGuestStats(_neoSwapRelayClientStats, guestTitle, _performanceEpoch, "boot_return");
  RPCS3SampleNeoSwapGuestStatsExt(_neoSwapRelayClientStatsExt, guestTitle, _performanceEpoch, "boot_return");
  if (status != 0) _performanceSnapshot.end();
  return status;
}

static void RPCS3CollectSavestate(void* context, const rpcs3_ios_savestate_info* info) {
  if (!context || !info || !info->identifier) return;
  NSMutableArray* states = (__bridge NSMutableArray*)context;
  NSString* identifier = [NSString stringWithUTF8String:info->identifier] ?: @"";
  if (!identifier.length) return;
  [states addObject:@{
    @"id": identifier,
    @"compatible": @(info->compatible != 0),
    @"size": @(info->byte_size),
    @"modified": @(info->modified_time),
  }];
}

- (NSArray<NSDictionary*>*)languageChoices {
  return @[
    @{@"label": @"日本語", @"value": @"Japanese"},
    @{@"label": @"English (US)", @"value": @"English (US)"},
    @{@"label": @"Français", @"value": @"French"},
    @{@"label": @"Español", @"value": @"Spanish"},
    @{@"label": @"Deutsch", @"value": @"German"},
    @{@"label": @"Italiano", @"value": @"Italian"},
    @{@"label": @"Nederlands", @"value": @"Dutch"},
    @{@"label": @"Português (Portugal)", @"value": @"Portuguese (Portugal)"},
    @{@"label": @"Русский", @"value": @"Russian"},
    @{@"label": @"한국어", @"value": @"Korean"},
    @{@"label": @"中文（繁體）", @"value": @"Chinese (Traditional)"},
    @{@"label": @"中文（简体）", @"value": @"Chinese (Simplified)"},
    @{@"label": @"Suomi", @"value": @"Finnish"},
    @{@"label": @"Svenska", @"value": @"Swedish"},
    @{@"label": @"Dansk", @"value": @"Danish"},
    @{@"label": @"Norsk", @"value": @"Norwegian"},
    @{@"label": @"Polski", @"value": @"Polish"},
    @{@"label": @"English (UK)", @"value": @"English (UK)"},
    @{@"label": @"Português (Brasil)", @"value": @"Portuguese (Brazil)"},
    @{@"label": @"Türkçe", @"value": @"Turkish"},
  ];
}

- (NSInteger)slotForSavestateIdentifier:(NSString*)identifier titleId:(NSString*)titleId {
  NSString* prefix = [NSString stringWithFormat:@"%@_1_", titleId ?: @""];
  if (!identifier.length || !titleId.length || ![identifier hasPrefix:prefix]) return NSNotFound;
  NSRange suffix = [identifier rangeOfString:@".SAVESTAT"];
  if (suffix.location == NSNotFound || suffix.location <= prefix.length) return NSNotFound;
  NSString* number = [identifier substringWithRange:NSMakeRange(prefix.length, suffix.location - prefix.length)];
  NSScanner* scanner = [NSScanner scannerWithString:number];
  NSInteger zeroBased = -1;
  if (![scanner scanInteger:&zeroBased] || !scanner.isAtEnd || zeroBased < 0 || zeroBased > 9) return NSNotFound;
  return zeroBased + 1;
}

- (NSDictionary<NSNumber*, NSDictionary*>*)statesBySlot:(NSArray<NSDictionary*>*)states titleId:(NSString*)titleId {
  NSMutableDictionary<NSNumber*, NSDictionary*>* result = [NSMutableDictionary dictionary];
  for (NSDictionary* entry in states) {
    NSInteger slot = [self slotForSavestateIdentifier:entry[@"id"] titleId:titleId];
    if (slot != NSNotFound) result[@(slot)] = entry;
  }
  return result;
}

- (void)performSessionCommand:(NSString*)command
                         value:(id)value
                    completion:(void (^)(BOOL success, NSString* message))completion {
  RPCS3GameViewController* controller = self.gameController;
  NSString* titleId = [self.activeTitleId copy];
  if (!controller || !titleId.length) {
    if (completion) completion(NO, [self localized:@"settingsFailed"]);
    return;
  }

  if ([command isEqual:@"performance"]) {
    BOOL visible = [value boolValue];
    controller.showingPerformance = visible;
    [controller.performanceOverlay reset];
    controller.performanceOverlay.hidden = YES;
    [controller.unifiedPerformanceHud reset];
    controller.unifiedPerformanceHud.hidden = !visible;
    controller.performanceButton.tintColor = visible ? UIColor.systemGreenColor : UIColor.whiteColor;
    controller.performanceButton.accessibilityValue =
        RPCS3LocalizedString(visible ? @"enabled" : @"disabled", controller.uiLocale);
    [self setPerformanceSamplingEnabled:visible];
    if (completion) completion(YES, @"");
    return;
  }

  if ([command isEqual:@"touchControls"]) {
    controller.inputController.touchControlsEnabled = [value boolValue];
    if (completion) completion(YES, @"");
    return;
  }

  // Build 484: "Hide touch controls when a controller is connected" (PS3).
  if ([command isEqual:@"touchHideWithController"]) {
    NeoTouchSetHidesControlsWithController(@"ps3", [value boolValue]);
    [controller.inputController updateTouchVisibility];
    if (completion) completion(YES, @"");
    return;
  }

  // Build 484: the menu closes and the touch-layout editor opens. RPCS3 has
  // no pause entry point in its Core ABI: while the editor is open the game
  // receives a connected pad with nothing pressed (no touch, no controller).
  if ([command isEqual:@"editTouchLayout"]) {
    if (completion) completion(YES, @"");
    __weak RPCS3GameViewController* weakController = controller;
    NSString* title = self.activeTitleId;
    void (^open)(void) = ^{
      RPCS3GameViewController* owner = weakController;
      if (!owner || owner != self.gameController) return;
      RPCS3Diagnostic(@"touch_layout", @"editor=opened input=released");
      [owner.inputController beginTouchLayoutEditingWithTitle:title completion:^{
        RPCS3Diagnostic(@"touch_layout", @"editor=closed");
      }];
      [owner.view setNeedsLayout];
    };
    if (controller.presentedViewController) [controller dismissViewControllerAnimated:YES completion:open];
    else open();
    return;
  }

  // REWINDBOX_GRAPHICS_TESTS_612: accuracy tests (whitelisted keys only).
  if ([command isEqual:@"testSetting"] || [command isEqual:@"testReset"]) {
    NSArray<NSArray<NSString*>*>* changes = RPCS3TestSettingChanges(command, value);
    if (!changes.count) {
      if (completion) completion(NO, [self localized:@"settingsFailed"]);
      return;
    }
    [self applyTestSettingChanges:changes title:titleId completion:completion];
    return;
  }

  NSString* setting = nil;
  NSString* settingValue = nil;
  if ([command isEqual:@"resolution"] && [value isKindOfClass:NSString.class]) {
    setting = @"gpu.resolution_scale";
    settingValue = value;
  } else if ([command isEqual:@"stretch"]) {
    setting = @"gpu.stretch_to_display";
    settingValue = [value boolValue] ? @"true" : @"false";
  } else if ([command isEqual:@"metalRenderer"]) {
    setting = @"experimental.metal_renderer";
    settingValue = [value boolValue] ? @"Enabled" : @"@inherit";
  } else if ([command isEqual:@"language"] && [value isKindOfClass:NSString.class]) {
    setting = @"system.language";
    settingValue = value;
  }
  if (!setting.length || !settingValue.length) {
    if (completion) completion(NO, [self localized:@"settingsFailed"]);
    return;
  }

  dispatch_async(_runtimeQueue, ^{
    if (self.operationBusy || !self->_api.stop_emulation ||
        !self->_api.set_game_setting || !self->_api.boot_game) {
      NSString* message = self.operationBusy ? [self localized:@"stateBusy"] : [self lastError];
      dispatch_async(dispatch_get_main_queue(), ^{
        if (completion) completion(NO, message ?: [self localized:@"settingsFailed"]);
      });
      return;
    }
    self.operationBusy = YES;
    Rpcs3Achievements* achievements = self.achievements;  // NEOSTATION_RPCS3_RETROACHIEVEMENTS_V1
    [achievements suspendForRestart];
    rpcs3_ios_status status = self->_api.stop_emulation();
    const BOOL stopped = status == 0;
    if (status == 0)
      status = self->_api.set_game_setting(titleId.UTF8String, setting.UTF8String, settingValue.UTF8String);
    if (status == 0)
      status = [self bootTitleForCore:titleId.UTF8String savestate:NULL];
    // The title restarted (or kept running when the stop was refused).
    if (!stopped) [achievements resumeWithoutRestart];
    else [achievements resumeAfterRestart:status == 0 savestateBoot:NO
                            cheatsEnabled:[self titleHasEnabledCheats:titleId]];
    NSString* message = status == 0 ? @"" : [self lastError];
    self.operationBusy = NO;
    if (status == 0)
      RPCS3Diagnostic(@"game_setting", [NSString stringWithFormat:@"%@ %@=%@", titleId, setting, settingValue]);
    dispatch_async(dispatch_get_main_queue(), ^{
      if (completion) completion(status == 0, status == 0 ? @"" : (message ?: [self localized:@"settingsFailed"]));
    });
  });
}

// REWINDBOX_CAPTURE_912: the menu does not pause the PS3 emulation, so closing
// it is the explicit start of a capture enabled on the test page (digits 20 and
// 21 of levers627= at the last boot of this title): the Core takes this write
// of the running title as "start one capture now" and loads, changes and saves
// no setting. Nothing is sent when no capture is enabled, nor when the title
// was stopped or booted again since the menu closed (a change made on the test
// page restarts it); the request and its status join the journal.
- (void)requestEnabledCaptures {
  NSString* titleId = [self.activeTitleId copy];
  if (!titleId.length || !self.gameController) return;
  const uint64_t boot = _performanceDisplayEpoch.load(std::memory_order_acquire);
  NSString* digits = RPCS3RsxConfigSnapshot(titleId)[@"levers627"];
  NSArray<NSArray*>* captures = @[@[@19, @"experimental.heavy_putllc_trace"],
                                  @[@20, @"experimental.ppu_region_profile"]];
  for (NSArray* capture in captures) {
    const NSUInteger bit = [capture[0] unsignedIntegerValue];
    if (digits.length <= bit) continue;
    const NSInteger digit = [digits characterAtIndex:bit] - '0';
    if (digit < 0 || digit > 9 || !(digit & 1)) continue;
    NSString* key = capture[1];
    dispatch_async(_runtimeQueue, ^{
      if (self.operationBusy || !self->_api.set_game_setting ||
          self->_performanceDisplayEpoch.load(std::memory_order_acquire) != boot) return;
      const rpcs3_ios_status status = self->_api.set_game_setting(titleId.UTF8String, key.UTF8String, "Enabled");
      RPCS3Diagnostic(@"capture_request", [NSString stringWithFormat:@"CAPTURE_REQUEST title=%@ key=%@ status=%d",
                                           titleId, key, (int)status]);
    });
  }
}

// REWINDBOX_GRAPHICS_TESTS_612: stop, write every change, then boot the title
// again even when a change was refused (the game continues with the values it
// had); the menu reports the refusal. Each applied change is logged.
- (void)applyTestSettingChanges:(NSArray<NSArray<NSString*>*>*)changes
                          title:(NSString*)titleId
                     completion:(void (^)(BOOL success, NSString* message))completion {
  // A full custom configuration (legacy_custom=1 at the last boot) would keep every
  // test value permanently and cannot be reverted key by key: refuse, keep the game.
  if ([RPCS3RsxConfigSnapshot(titleId)[@"legacy_custom"] isEqualToString:@"1"]) {
    if (completion) completion(NO, [self localized:@"accuracyLegacyBlocked"]);
    return;
  }
  dispatch_async(_runtimeQueue, ^{
    if (self.operationBusy || !self->_api.stop_emulation ||
        !self->_api.set_game_setting || !self->_api.boot_game) {
      NSString* message = self.operationBusy ? [self localized:@"stateBusy"] : [self lastError];
      dispatch_async(dispatch_get_main_queue(), ^{
        if (completion) completion(NO, message ?: [self localized:@"settingsFailed"]);
      });
      return;
    }
    self.operationBusy = YES;
    Rpcs3Achievements* achievements = self.achievements;  // NEOSTATION_RPCS3_RETROACHIEVEMENTS_V1
    [achievements suspendForRestart];
    rpcs3_ios_status status = self->_api.stop_emulation();
    const BOOL stopped = status == 0;
    NSString* refusal = nil;
    if (stopped) {
      for (NSArray<NSString*>* change in changes) {
        const rpcs3_ios_status set = self->_api.set_game_setting(
            titleId.UTF8String, change[0].UTF8String, change[1].UTF8String);
        if (set != 0) {
          refusal = [self lastError] ?: [self localized:@"settingsFailed"];
          RPCS3Diagnostic(@"game_setting", [NSString stringWithFormat:@"%@ %@=%@ test=1 refused=%d",
                                            titleId, change[0], change[1], (int)set]);
          break;
        }
        RPCS3Diagnostic(@"game_setting", [NSString stringWithFormat:@"%@ %@=%@ test=1",
                                          titleId, change[0], change[1]]);
      }
      status = [self bootTitleForCore:titleId.UTF8String savestate:NULL];
    }
    if (!stopped) [achievements resumeWithoutRestart];
    else [achievements resumeAfterRestart:status == 0 savestateBoot:NO
                            cheatsEnabled:[self titleHasEnabledCheats:titleId]];
    NSString* message = status == 0 ? (refusal ?: @"") : ([self lastError] ?: [self localized:@"settingsFailed"]);
    self.operationBusy = NO;
    const BOOL success = status == 0 && !refusal;
    dispatch_async(dispatch_get_main_queue(), ^{
      if (completion) completion(success, message);
    });
  });
}

- (void)readSessionStates:(void (^)(NSDictionary<NSString*, id>* state))completion {
  NSString* titleId = [self.activeTitleId copy];
  if (!titleId.length || !completion) { if (completion) completion(nil); return; }
  dispatch_async(_runtimeQueue, ^{
    NSMutableArray<NSDictionary*>* states = [NSMutableArray array];
    rpcs3_ios_status status = self->_api.enumerate_savestates_live
        ? self->_api.enumerate_savestates_live(
              titleId.UTF8String, RPCS3CollectSavestate, (__bridge void*)states)
        : -1;
    if (status != 0) {
      dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
      return;
    }
    NSDictionary<NSNumber*, NSDictionary*>* bySlot = [self statesBySlot:states titleId:titleId];
    NSMutableArray* slots = [NSMutableArray arrayWithCapacity:10];
    for (NSUInteger slot = 1; slot <= 10; ++slot) {
      NSDictionary* existing = bySlot[@(slot)];
      [slots addObject:@{
        @"slot": @(slot),
        @"exists": @(existing != nil),
        @"compatible": @(!existing || [existing[@"compatible"] boolValue]),
        @"modified": existing[@"modified"] ?: @0,
        @"id": existing[@"id"] ?: @"",
      }];
    }
    dispatch_async(dispatch_get_main_queue(), ^{ completion(@{@"slots": slots}); });
  });
}

- (void)waitForSessionSavestate:(NSUInteger)remaining
                     completion:(void (^)(BOOL success, NSString* message))completion {
  if (!completion) return;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                 _runtimeQueue, ^{
    uint32_t phase = 0;
    char reason[2048] = {};
    rpcs3_ios_status status = self->_api.get_savestate_status
        ? self->_api.get_savestate_status(&phase, reason, sizeof(reason)) : -1;
    if (status == 0 && phase >= 1 && phase <= 3 && remaining > 0) {
      [self waitForSessionSavestate:remaining - 1 completion:completion];
      return;
    }
    NSString* raw = reason[0] ? ([NSString stringWithUTF8String:reason] ?: @"") : [self lastError];
    BOOL success = status == 0 && phase == 4;
    NSString* message = success ? @"" : [self localizedSavestateError:raw];
    dispatch_async(dispatch_get_main_queue(), ^{ completion(success, message); });
  });
}

- (void)performSessionStateAtSlot:(NSInteger)slot
                             load:(BOOL)load
                       identifier:(NSString*)identifier
                       completion:(void (^)(BOOL success, NSString* message))completion {
  NSString* titleId = [self.activeTitleId copy];
  if (!titleId.length || slot < 1 || slot > 10 || !completion) {
    if (completion) completion(NO, [self localized:@"stateFailed"]);
    return;
  }
  // NEOSTATION_RPCS3_RETROACHIEVEMENTS_V1: RetroAchievements Hardcore forbids
  // loading a state (saving stays available).
  if (load && [self achievementHardcoreRestrictionsActive]) {
    completion(NO, RBRALocalizedText(@"hardcoreBlocked", self.activeUiLocale ?: @"en"));
    return;
  }
  dispatch_async(_runtimeQueue, ^{
    if (self.operationBusy) {
      dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, [self localized:@"stateBusy"]); });
      return;
    }
    self.operationBusy = YES;
    if (!load) {
      rpcs3_ios_status status = self->_api.save_state_slot
          ? self->_api.save_state_slot((uint32_t)slot) : -1;
      if (status != 0) {
        NSString* message = [self localizedSavestateError:[self lastError]];
        self.operationBusy = NO;
        dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, message); });
        return;
      }
      [self waitForSessionSavestate:240 completion:^(BOOL success, NSString* message) {
        self.operationBusy = NO;
        completion(success, message);
      }];
      return;
    }

    if (!identifier.length || !self->_api.stop_emulation || !self->_api.boot_game) {
      self.operationBusy = NO;
      dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, [self localized:@"stateInvalid"]); });
      return;
    }
    Rpcs3Achievements* achievements = self.achievements;  // NEOSTATION_RPCS3_RETROACHIEVEMENTS_V1
    [achievements suspendForRestart];
    rpcs3_ios_status status = self->_api.stop_emulation();
    if (status == 0) status = [self bootTitleForCore:titleId.UTF8String savestate:identifier.UTF8String];
    NSString* message = @"";
    BOOL booted = status == 0;
    BOOL savestateBoot = status == 0;
    if (status != 0) {
      NSString* original = [self lastError];
      if (self->_api.stop_emulation) self->_api.stop_emulation();
      rpcs3_ios_status recovery = [self bootTitleForCore:titleId.UTF8String savestate:NULL];
      booted = recovery == 0;
      message = [self localizedSavestateError:original];
      if (recovery == 0)
        message = [NSString stringWithFormat:@"%@\n%@", message, [self localized:@"stateFreshRestart"]];
    }
    // Restored state or fresh restart: the run changed, rcheevos is reset.
    [achievements resumeAfterRestart:booted savestateBoot:savestateBoot
                       cheatsEnabled:[self titleHasEnabledCheats:titleId]];
    self.operationBusy = NO;
    dispatch_async(dispatch_get_main_queue(), ^{ completion(status == 0, message); });
  });
}

// NEOSTATION_RPCS3_EXTERNAL_DISPLAY_V1
// Attaches the game's Metal view to the external display coordinator once
// the game view is presented and its Metal surface exists. The second
// Flutter engine of the TV menu is destroyed first (RPCS3 and NeoSwap need
// the memory; the coordinator recreates it after the detach). Without a TV
// the coordinator only remembers the host and moves the view when a screen
// comes. Main thread (the coordinator asserts it); the launch handler runs
// there, and the dispatch_sync mirrors the presentation block.
- (void)attachExternalDisplayForController:(RPCS3GameViewController*)controller {
  if (!NSThread.isMainThread) {
    dispatch_sync(dispatch_get_main_queue(), ^{ [self attachExternalDisplayForController:controller]; });
    return;
  }
  if (!controller || !controller.metalView || controller != self.gameController) return;
  [self detachExternalDisplay];
  RPCS3ExternalRenderHost* host =
      [[RPCS3ExternalRenderHost alloc] initWithRenderView:controller.metalView placeholder:controller.view];
  self.externalRenderHost = host;
  NeoExternalDisplayCoordinator* coordinator = NeoExternalDisplayCoordinator.shared;
  [coordinator destroyMenuEngineForMemory];
  [coordinator attachRenderHost:host];
}

// Returns the Metal view to index 0 of the game view on the iPhone, with its
// iPhone frame and scale, before the Core stops and before the game view is
// dismissed. Harmless when nothing is attached. Main thread only.
- (void)detachExternalDisplay {
  RPCS3ExternalRenderHost* host = self.externalRenderHost;
  if (!host) return;
  self.externalRenderHost = nil;
  [NeoExternalDisplayCoordinator.shared detachRenderHost:host];
}

// NEOSTATION_RPCS3_EXTERNAL_DISPLAY_V1: the TV menu's second Flutter engine
// is destroyed at the attach (memory for RPCS3 and NeoSwap) and the
// coordinator recreates it the moment the host detaches. The detach comes
// BEFORE the Core stops (external display contract), so without a hold a
// whole Flutter engine would boot while the Core still owns its memory
// (about 0.6 GB free during a PS3 game). The coordinator's suspension is
// that hold: nothing of NeoStation's on the TV (iOS mirrors the iPhone, as
// for an engine that cannot use the external display) until the Core has
// stopped and the game view is gone, or the game is back on the TV after a
// refused stop. Main thread only; every hold is released on every path.
- (void)holdExternalMenuWhileCoreStops {
  [NeoExternalDisplayCoordinator.shared suspendForUnsupportedEngine];
  RPCS3Diagnostic(@"external_display", @"menu=held reason=core_stop");
}

- (void)releaseExternalMenuAfterCoreStopped {
  [NeoExternalDisplayCoordinator.shared resumeAfterUnsupportedEngine];
  RPCS3Diagnostic(@"external_display", @"menu=released reason=core_stopped");
}

#pragma mark - RetroAchievements (NEOSTATION_RPCS3_RETROACHIEVEMENTS_V1)

// The game view, or the TV when the external display shows the game.
static UIView* RPCS3AchievementSurface(UIViewController* owner) {
  NeoExternalDisplayCoordinator* display = NeoExternalDisplayCoordinator.shared;
  if (owner && display.renderHost.placeholderView == owner.view && !display.window.hidden &&
      display.renderHost.renderView.window == display.window && display.window != nil)
    return display.window.rootViewController.view;
  return owner.view;
}

// Any enabled patch or cheat of this title: Hardcore is then not applied.
// Runtime queue only: the unified cheats store and its runtimePPUHash are
// used there exclusively. The PPU-hash filter of the menu snapshot is
// ignored here (stricter, never weaker).
- (BOOL)titleHasEnabledCheats:(NSString*)titleId {
  RPCS3UnifiedCheats* cheats = self.unifiedCheats;
  if (!cheats || !titleId.length) return NO;
  NSString* runtimeHash = cheats.runtimePPUHash;
  cheats.runtimePPUHash = @"";
  NSDictionary* snapshot = [cheats snapshotForTitle:titleId version:self.activeGameVersion ?: @""];
  cheats.runtimePPUHash = runtimeHash ?: @"";
  for (NSDictionary* item in snapshot[@"items"])
    if ([item isKindOfClass:NSDictionary.class] && [item[@"enabled"] boolValue]) return YES;
  return NO;
}

- (BOOL)achievementHardcoreRestrictionsActive {
  return self.achievements.hardcoreRestrictionsActive;
}

// Main queue. The hub announces the launch status (account, recognition,
// achievement set, observed Hardcore) from the state the client published.
- (void)registerAchievementStatusPresenterForController:(RPCS3GameViewController*)controller {
  NSDictionary* configuration = self.achievementConfiguration;
  if (!configuration || !controller || self.gameController != controller) return;
  __weak Rpcs3InternalBridgePlugin* weakSelf = self;
  __weak RPCS3GameViewController* weakOwner = controller;
  RBRASetStatusPresenter(configuration, ^(NSString* key, NSString* title, NSString* message,
                                          NSTimeInterval duration) {
    Rpcs3InternalBridgePlugin* bridge = weakSelf;
    RPCS3GameViewController* owner = weakOwner;
    if (!bridge || !owner || bridge.gameController != owner || bridge.achievementConfiguration != configuration) return;
    RPCS3Diagnostic(@"achievements.status", key ?: @"");
    RBAchievementPresent(owner, 0, title, message, @"", duration, 3, ^UIView* {
      return RPCS3AchievementSurface(weakOwner);
    }, ^BOOL {
      Rpcs3InternalBridgePlugin* active = weakSelf;
      return active && weakOwner && active.gameController == weakOwner &&
          active.achievementConfiguration == configuration;
    });
  });
}

// Runtime queue, after the Core accepted the boot of the launched title.
- (void)startAchievementsForController:(RPCS3GameViewController*)controller
                               titleId:(NSString*)titleId
                         savestateBoot:(BOOL)savestateBoot {
  NSDictionary* configuration = self.achievementConfiguration;
  __weak Rpcs3InternalBridgePlugin* weakSelf = self;
  __weak RPCS3GameViewController* weakOwner = controller;
  if (!configuration || ![configuration[@"enabled"] boolValue] || ![configuration[@"supported"] boolValue]) {
    // RA off, no usable account or unsupported: the status (if any) comes
    // from the snapshot alone.
    dispatch_async(dispatch_get_main_queue(), ^{
      [weakSelf registerAchievementStatusPresenterForController:weakOwner];
    });
    return;
  }
  const BOOL hooks = [Rpcs3Achievements resolveCoreAPI:_api.handle api:&_raAPI];
  RPCS3Diagnostic(@"achievements.core", [NSString stringWithFormat:@"hooks=%d savestate_boot=%d", hooks, savestateBoot]);
  Rpcs3Achievements* achievements = [[Rpcs3Achievements alloc] initWithConfiguration:configuration api:_raAPI];
  achievements.journal = ^(NSString* event, NSString* detail) { RPCS3Diagnostic(event, detail); };
  achievements.presentationReady = ^{
    [weakSelf registerAchievementStatusPresenterForController:weakOwner];
  };
  achievements.unlocked = ^(NSUInteger achievementID, NSString* title, NSString* description, NSUInteger points) {
    Rpcs3InternalBridgePlugin* bridge = weakSelf;
    RPCS3GameViewController* owner = weakOwner;
    if (!bridge || !owner || bridge.gameController != owner || bridge.achievementConfiguration != configuration ||
        ![configuration[@"notifications"] boolValue]) return;
    RPCS3Diagnostic(@"achievements.unlock_presented", [NSString stringWithFormat:@"id=%lu", (unsigned long)achievementID]);
    // Title, description and points in the app language of this launch.
    RBAchievementPresent(owner, (NSInteger)achievementID, title, description, RBRAPointsText(configuration, points),
                         4.0, 1, ^UIView* {
      return RPCS3AchievementSurface(weakOwner);
    }, ^BOOL {
      Rpcs3InternalBridgePlugin* active = weakSelf;
      return active && weakOwner && active.gameController == weakOwner &&
          active.achievementConfiguration == configuration && [configuration[@"notifications"] boolValue];
    });
  };
  achievements.progress = ^(NSUInteger achievementID, NSString* title, NSString* description,
                            NSString* measuredProgress) {
    Rpcs3InternalBridgePlugin* bridge = weakSelf;
    RPCS3GameViewController* owner = weakOwner;
    if (!bridge || !owner || bridge.gameController != owner || bridge.achievementConfiguration != configuration ||
        ![configuration[@"notifications"] boolValue]) return;
    RBAchievementPresent(owner, (NSInteger)achievementID, title, description, measuredProgress ?: @"",
                         2.2, 2, ^UIView* {
      return RPCS3AchievementSurface(weakOwner);
    }, ^BOOL {
      Rpcs3InternalBridgePlugin* active = weakSelf;
      return active && weakOwner && active.gameController == weakOwner &&
          active.achievementConfiguration == configuration && [configuration[@"notifications"] boolValue];
    });
  };
  achievements.challenge = ^(NSUInteger achievementID, BOOL active, NSString* title, NSString* description) {
    Rpcs3InternalBridgePlugin* bridge = weakSelf;
    RPCS3GameViewController* owner = weakOwner;
    if (!bridge || !owner || bridge.gameController != owner || bridge.achievementConfiguration != configuration) return;
    if (active && ![configuration[@"notifications"] boolValue]) return;
    RBAchievementChallenge(owner, (NSInteger)achievementID, active, title, description, ^UIView* {
      return RPCS3AchievementSurface(weakOwner);
    }, ^BOOL {
      Rpcs3InternalBridgePlugin* current = weakSelf;
      return current && weakOwner && current.gameController == weakOwner &&
          current.achievementConfiguration == configuration && [configuration[@"notifications"] boolValue];
    });
  };
  self.achievements = achievements;
  [achievements startWithSavestateBoot:savestateBoot cheatsEnabled:[self titleHasEnabledCheats:titleId]];
}

// Any queue; idempotent. The client stops before the Core memory goes away,
// then the central ticket of this launch is released.
- (void)endAchievementSession {
  RPCS3GameViewController* controller = self.gameController;
  if (controller != nil) RBAchievementClearChallenges(controller);
  Rpcs3Achievements* achievements = self.achievements;
  self.achievements = nil;
  [achievements shutdown];
  NSDictionary* configuration = self.achievementConfiguration;
  self.achievementConfiguration = nil;
  if (configuration) RBRAEndSession(configuration);
}

- (void)showGameMenu {
  RPCS3GameViewController* controller = self.gameController;
  if (!controller || controller.presentedViewController) return;
  if (controller.inputController.isEditingTouchLayout) return;

  Rpcs3SessionMenu* menu = [Rpcs3SessionMenu new];
  menu.localeIdentifier = self.activeUiLocale ?: controller.uiLocale ?: @"en";
  menu.gameTitle = self.activeTitleId.length ? self.activeTitleId : @"RPCS3";
  menu.performanceVisible = controller.showingPerformance;
  menu.touchControlsVisible = controller.inputController.isTouchControlsEnabled;
  menu.touchHideWithController = NeoTouchHidesControlsWithController(@"ps3");
  menu.languageChoices = [self languageChoices];
  // REWINDBOX_GRAPHICS_TESTS_612: effective values of the title's last boot.
  NSString* accuracyTitle = [self.activeTitleId copy] ?: @"";
  menu.readAccuracy = ^{
    return RPCS3RsxConfigSnapshot(accuracyTitle);
  };

  __weak Rpcs3InternalBridgePlugin* weakSelf = self;
  __weak RPCS3GameViewController* weakController = controller;
  menu.performCommand = ^(NSString* command, id value,
                          void (^completion)(BOOL success, NSString* message)) {
    Rpcs3InternalBridgePlugin* bridge = weakSelf;
    if (!bridge) { if (completion) completion(NO, @""); return; }
    [bridge performSessionCommand:command value:value completion:completion];
  };
  menu.readStates = ^(void (^completion)(NSDictionary<NSString*, id>* state)) {
    Rpcs3InternalBridgePlugin* bridge = weakSelf;
    if (!bridge) { if (completion) completion(nil); return; }
    [bridge readSessionStates:completion];
  };
  menu.readCheats = ^(void (^completion)(NSDictionary<NSString*, id>* _Nullable state)) {
    Rpcs3InternalBridgePlugin* bridge=weakSelf; RPCS3GameViewController* owner=weakController;
    if (!bridge || !owner) { completion(nil); return; }
    dispatch_async(bridge->_runtimeQueue,^{
      @synchronized(bridge){bridge.unifiedCheats.runtimePPUHash=bridge.observedPPUHash ?: @"";}
      NSDictionary* snapshot=bridge.gameController==owner
          ? [bridge.unifiedCheats snapshotForTitle:bridge.activeTitleId ?: @"" version:bridge.activeGameVersion ?: @""] : nil;
      // NEOSTATION_RPCS3_RETROACHIEVEMENTS_V1: no cheat can be enabled in Hardcore.
      if (snapshot && [bridge achievementHardcoreRestrictionsActive]) {
        NSMutableDictionary* restricted=[snapshot mutableCopy]; restricted[@"hardcore"]=@YES; snapshot=[restricted copy];
      }
      dispatch_async(dispatch_get_main_queue(),^{ completion(snapshot); });
    });
  };
  NSString* cheatSerial=self.activeTitleId ?: @"",*cheatVersion=self.activeGameVersion ?: @"";
  menu.importCheats = ^(NSDictionary* game,NSArray* programs,void (^completion)(BOOL)) {
    Rpcs3InternalBridgePlugin* bridge=weakSelf; RPCS3GameViewController* owner=weakController;
    if (!bridge || !owner) { completion(NO); return; }
    dispatch_async(bridge->_runtimeQueue,^{
      BOOL current=bridge.gameController==owner && [bridge.activeTitleId isEqual:cheatSerial] && [bridge.activeGameVersion isEqual:cheatVersion];
      @synchronized(bridge){bridge.unifiedCheats.runtimePPUHash=bridge.observedPPUHash ?: @"";}
      BOOL success=current && [bridge.unifiedCheats stageGame:game programs:programs serial:cheatSerial version:cheatVersion];
      dispatch_async(dispatch_get_main_queue(),^{ completion(success); });
    });
  };
  menu.setCheat = ^(NSString* identifier,BOOL enabled,void (^completion)(BOOL)) {
    Rpcs3InternalBridgePlugin* bridge=weakSelf; RPCS3GameViewController* owner=weakController;
    if (!bridge || !owner) { completion(NO); return; }
    // NEOSTATION_RPCS3_RETROACHIEVEMENTS_V1: disabling stays possible.
    if (enabled && [bridge achievementHardcoreRestrictionsActive]) { completion(NO); return; }
    dispatch_async(bridge->_runtimeQueue,^{
      BOOL current=bridge.gameController==owner && [bridge.activeTitleId isEqual:cheatSerial] && [bridge.activeGameVersion isEqual:cheatVersion];
      BOOL success=current && [bridge.unifiedCheats setIdentifier:identifier enabled:enabled serial:cheatSerial];
      dispatch_async(dispatch_get_main_queue(),^{ completion(success); });
    });
  };
  menu.performStateOperation = ^(NSInteger slot, BOOL load, NSString* identifier,
                                 void (^completion)(BOOL success, NSString* message)) {
    Rpcs3InternalBridgePlugin* bridge = weakSelf;
    if (!bridge) { if (completion) completion(NO, @""); return; }
    [bridge performSessionStateAtSlot:slot load:load identifier:identifier completion:completion];
  };
  menu.resumeGame = ^{
    RPCS3GameViewController* owner = weakController;
    if (owner.presentedViewController)
      [owner dismissViewControllerAnimated:YES completion:nil];
  };
  menu.quitGame = ^{
    Rpcs3InternalBridgePlugin* bridge = weakSelf;
    RPCS3GameViewController* owner = weakController;
    if (!bridge || !owner) return;
    [owner dismissViewControllerAnimated:YES completion:^{
      [bridge stopAndDismiss:nil];
    }];
  };

  // REWINDBOX_INCIDENT_REPORT_621: menu visibility for incidents, and the
  // "Report a problem" row (the tester chooses where the report goes).
  menu.menuDismissed = ^{
    Rpcs3InternalBridgePlugin* bridge = weakSelf;
    if (!bridge) return;
    // REWINDBOX_CAPTURE_914: one request per enabled capture for one closing of
    // the menu: only the change from open to closed asks, a second callback of
    // the same dismissal asks nothing.
    const BOOL wasOpen = bridge.hostMenuOpen;
    bridge.hostMenuOpen = NO;
    weakController.inputController.hostMenuOpen = NO;
    [RBMenuGamepadNavigator detachFromMenuRoot:nil];
    [weakController.translationSession setPaused:NO];
    [bridge publishHostState];
    if (wasOpen) [bridge requestEnabledCaptures];
  };
  menu.shareReport = ^(UIViewController* presenter) {
    [weakSelf presentIncidentReportFrom:presenter];
  };
  [controller.translationSession setPaused:YES];
  if (controller.translationSession != nil) {
    NSString* trGameId = self.activeTitleId.length ? self.activeTitleId : menu.gameTitle;
    NSString* trLocale = menu.localeIdentifier;
    __weak Rpcs3SessionMenu* weakTrMenu = menu;
    menu.makeTranslationSettings = ^UIViewController* {
      return [weakController.translationSession
          makeSettingsViewControllerWithOnDismiss:nil
                                 onCloseAndResume:^{
                                   RPCS3GameViewController* owner = weakController;
                                   Rpcs3SessionMenu* m = weakTrMenu;
                                   if (owner.presentedViewController) {
                                     [owner dismissViewControllerAnimated:YES completion:^{
                                       if (m.menuDismissed) m.menuDismissed();
                                     }];
                                   } else if (m.menuDismissed) {
                                     m.menuDismissed();
                                   }
                                 }];
    };
    menu.readTranslationSummary = ^NSString* {
      return RBTranslationMenuSummary(trGameId, trLocale);
    };
  }
  if (self.achievements != nil && [self.achievementConfiguration[@"enabled"] boolValue]) {
    NSString* raLocale = menu.localeIdentifier;
    NSString* raGameTitle = menu.gameTitle;
    __weak Rpcs3SessionMenu* weakRaMenu = menu;
    menu.achievementsTitle = RBAchievementMenuTitle(raLocale);
    menu.readAchievementsSummary = ^NSString* {
      Rpcs3Achievements* ra = weakSelf.achievements;
      if (!ra || !ra.gameLoaded || ra.totalCount == 0) return nil;
      return [NSString stringWithFormat:@"%u/%u", ra.unlockedCount, ra.totalCount];
    };
    menu.makeAchievementsList = ^UIViewController* {
      Rpcs3Achievements* ra = weakSelf.achievements;
      NSArray<NSDictionary*>* items = ra ? [ra snapshotAchievementItems] : @[];
      return RBAchievementCreateListController(raGameTitle ?: @"", nil, items, raLocale, ^{
        RPCS3GameViewController* owner = weakController;
        Rpcs3SessionMenu* m = weakRaMenu;
        if (owner.presentedViewController) {
          [owner dismissViewControllerAnimated:YES completion:^{
            if (m.menuDismissed) m.menuDismissed();
          }];
        } else if (m.menuDismissed) {
          m.menuDismissed();
        }
      });
    };
  }
  self.hostMenuOpen = YES;
  controller.inputController.hostMenuOpen = YES;
  [self publishHostState];

  UINavigationController* navigation =
      [[UINavigationController alloc] initWithRootViewController:menu];
  navigation.modalPresentationStyle = UIModalPresentationOverFullScreen;
  navigation.modalInPresentation = YES;
  [controller presentViewController:navigation animated:YES completion:nil];
  __weak Rpcs3SessionMenu* weakNavMenu = menu;
  [RBMenuGamepadNavigator attachToMenuRoot:navigation onRequestClose:^{
    Rpcs3SessionMenu* m = weakNavMenu;
    if (m.resumeGame) m.resumeGame();
  }];
}

- (void)handleMethodCall:(FlutterMethodCall*)call result:(FlutterResult)result {
  if ([call.method isEqualToString:@"diagnostics"]) {
    NSString* frameworks = NSBundle.mainBundle.privateFrameworksPath ?: @"";
    NSString* corePath = [frameworks stringByAppendingPathComponent:@"libRPCS3Core.dylib"];
    BOOL present = [NSFileManager.defaultManager fileExistsAtPath:corePath];
    NSString* build = @"";
    uint32_t abi = 0;
    if (_api.handle) {
      abi = _api.abi_version();
      const char* value = _api.build_info();
      if (value) build = [NSString stringWithUTF8String:value] ?: @"";
    }
    result(@{
      @"corePresent": @(present),
      @"coreLoaded": @(_api.handle != NULL),
      @"abi": @(abi),
      @"build": build,
      @"initialized": @(self.initialized),
      @"llvmSelfTestPassed": @(self.llvmSelfTestPassed),
      @"expandedJitRegion": @(self.initializedWithExpandedJit),
      @"jitReady": @(self.llvmSelfTestPassed),
      @"earlyJitEscrow": [NSString stringWithUTF8String:_jitEscrow.status()] ?: @"",
      @"debuggerFlag": @(RPCS3HostIsDebugged()),
      @"extendedVirtualAddressing": @(RPCS3HostHasEntitlement(CFSTR("com.apple.developer.kernel.extended-virtual-addressing"))),
      @"increasedMemoryLimit": @(RPCS3HostHasEntitlement(CFSTR("com.apple.developer.kernel.increased-memory-limit"))),
      @"message": @"",
    });
    return;
  }

  if ([call.method isEqualToString:@"initialize"]) {
    NSDictionary* args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
    NSString* support = [args[@"supportPath"] isKindOfClass:NSString.class] ? args[@"supportPath"] : @"";
    NSString* cache = [args[@"cachePath"] isKindOfClass:NSString.class] ? args[@"cachePath"] : @"";

    // Protect a Core-sized low-VA hole before another in-process emulator can
    // fragment it. The proven Core still owns the adaptive JIT arena: the host
    // drops this inaccessible placeholder immediately before initialize.
    BOOL expanded = NO;
    dispatch_async(_runtimeQueue, ^{
      NSString* error = nil;
      if (![self loadCoreWithExpandedJit:expanded error:&error]) {
        NSString* message = error ?: @"RPCS3_CORE_LOAD_FAILED: Core unavailable";
        NSString* code = @"RPCS3_CORE_LOAD_FAILED";
        if ([message hasPrefix:@"RPCS3_"]) {
          code = [message componentsSeparatedByCharactersInSet:
              [NSCharacterSet characterSetWithCharactersInString:@" :\n"]].firstObject ?: code;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
          result(@{@"success": @NO, @"code": code, @"stage": @"core_load", @"message": message});
        });
        return;
      }
      if (self.initialized) {
        if (self.initializedWithExpandedJit == expanded) {
          dispatch_async(dispatch_get_main_queue(), ^{ result(@{@"success": @YES, @"alreadyInitialized": @YES, @"expandedJitRegion": @(expanded)}); });
        } else {
          dispatch_async(dispatch_get_main_queue(), ^{ result(@{@"success": @NO, @"modeMismatch": @YES, @"message": @"RPCS3 Core must be restarted to change runtime mode."}); });
        }
        return;
      }
      rpcs3_ios_init_options options = {};
      options.abi_version = kExpectedAbi;
      options.size = sizeof(options);
      options.support_path = support.fileSystemRepresentation;
      options.cache_path = cache.fileSystemRepresentation;
      options.log_callback = RPCS3Log;
      options.dispatch_callback = RPCS3Dispatch;
      options.context = (__bridge void*)self;
      options.expanded_jit_region = expanded ? 1 : 0;
      options.reserved = 0;
      RPCS3Milestone(@"rpcs3_initialize_begin", @"Calling explicit rpcs3_ios_initialize");
      RPCS3Milestone(@"core_initialize_begin", @"Calling rpcs3_ios_initialize");
      if (!self->_jitEscrow.release_for_core()) {
        dispatch_async(dispatch_get_main_queue(), ^{
          result(@{
            @"success": @NO,
            @"code": @"RPCS3_EARLY_VA_HANDOFF_FAILED",
            @"stage": @"arena_escrow",
            @"message": @"RPCS3_EARLY_VA_HANDOFF_FAILED: the protected JIT address-space escrow could not be transferred to the Core.",
          });
        });
        return;
      }
      rpcs3_ios_status status = self->_api.initialize(&options);
      RPCS3Milestone(@"core_initialize_end", [NSString stringWithFormat:@"status=%d", status]);
      if (status == 0) {
        RPCS3Milestone(@"rpcs3_initialize_end", @"status=0");
        self.initialized = YES;
        self.initializedWithExpandedJit = expanded;
        rpcs3_ios_patch_api patches={};
        patches.install_repository=reinterpret_cast<decltype(patches.install_repository)>(dlsym(self->_api.handle,"rpcs3_ios_install_patch_repository"));
        patches.enumerate_patches=reinterpret_cast<decltype(patches.enumerate_patches)>(dlsym(self->_api.handle,"rpcs3_ios_enumerate_runtime_patches"));
        patches.set_enabled=reinterpret_cast<decltype(patches.set_enabled)>(dlsym(self->_api.handle,"rpcs3_ios_set_runtime_patch_enabled"));
        patches.enumerate_games=reinterpret_cast<decltype(patches.enumerate_games)>(dlsym(self->_api.handle,"rpcs3_ios_enumerate_games"));
        self.unifiedCheats=[[RPCS3UnifiedCheats alloc] initWithRoot:support api:patches];
      } else {
        RPCS3Milestone(@"rpcs3_initialize_failed",
                       [NSString stringWithFormat:@"status=%d error=%@",
                                                  status, [self lastError]]);
      }
      NSMutableDictionary* payload = [[self statusPayload:status] mutableCopy];
      payload[@"expandedJitRegion"] = @(expanded);
      payload[@"stage"] = @"core_initialize";
      payload[@"nativeStatus"] = @(status);
      if (status != 0 && [payload[@"code"] hasPrefix:@"RPCS3_CORE_STATUS_"]) {
        payload[@"code"] = @"RPCS3_CORE_INITIALIZE_FAILED";
      }
      dispatch_async(dispatch_get_main_queue(), ^{ result(payload); });
    });
    return;
  }

  if ([call.method isEqualToString:@"firmwareVersion"]) {
    dispatch_async(_runtimeQueue, ^{
      NSString* value = @"";
      if (self.initialized && self->_api.firmware_version) {
        const char* version = self->_api.firmware_version();
        if (version) value = [NSString stringWithUTF8String:version] ?: @"";
      }
      dispatch_async(dispatch_get_main_queue(), ^{ result(value); });
    });
    return;
  }

  if ([call.method hasPrefix:@"install"]) {
    NSDictionary* args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
    NSString* input = [args[@"path"] isKindOfClass:NSString.class] ? args[@"path"] : @"";
    NSString* keyPath = [args[@"keyPath"] isKindOfClass:NSString.class] ? args[@"keyPath"] : nil;
    dispatch_async(_runtimeQueue, ^{
      if (!self.initialized) { dispatch_async(dispatch_get_main_queue(), ^{ result(@{@"success": @NO, @"message": @"RPCS3 Core is not initialized."}); }); return; }
      if (self.operationBusy) { dispatch_async(dispatch_get_main_queue(), ^{ result(@{@"success": @NO, @"message": @"Another RPCS3 operation is already running."}); }); return; }
      self.operationBusy = YES;
      RPCS3Diagnostic(@"install_begin", call.method);
      rpcs3_ios_status status = -1;
      if ([call.method isEqualToString:@"installFirmware"])
        status = self->_api.install_firmware(input.fileSystemRepresentation, RPCS3Progress, (__bridge void*)self);
      else if ([call.method isEqualToString:@"installPackage"])
        status = self->_api.install_package(input.fileSystemRepresentation, RPCS3Progress, (__bridge void*)self);
      else if ([call.method isEqualToString:@"installIso"])
        status = self->_api.install_iso(input.fileSystemRepresentation, keyPath.length ? keyPath.fileSystemRepresentation : NULL, RPCS3Progress, (__bridge void*)self);
      else if ([call.method isEqualToString:@"installZip"])
        status = self->_api.install_zip(input.fileSystemRepresentation, RPCS3Progress, (__bridge void*)self);
      else if ([call.method isEqualToString:@"installFolder"])
        status = self->_api.install_folder(input.fileSystemRepresentation, RPCS3Progress, (__bridge void*)self);
      self.operationBusy = NO;
      RPCS3Diagnostic(@"install_end", [NSString stringWithFormat:@"%@ status=%d", call.method, status]);
      NSDictionary* payload = [self statusPayload:status];
      dispatch_async(dispatch_get_main_queue(), ^{ result(payload); });
    });
    return;
  }

  if ([call.method isEqualToString:@"launchGame"]) {
    NSDictionary* args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
    NSString* titleId = [args[@"titleId"] isKindOfClass:NSString.class] ? args[@"titleId"] : @"";
    NSString* savestateId = [args[@"savestateId"] isKindOfClass:NSString.class] ? args[@"savestateId"] : nil;
    NSString* uiLocale = [args[@"uiLocale"] isKindOfClass:NSString.class] ? args[@"uiLocale"] : @"en";
    if (!self.initialized || !titleId.length || self.gameController) {
      result(@{@"success": @NO, @"message": @"RPCS3 is not ready to boot this title with JIT."});
      return;
    }
    const int sessionResult = NeoSwap_SetOwnerSessionActive(NEOSWAP_RPCS3, 1);
    if (sessionResult != NEOSWAP_OK) {
      result(@{@"success": @NO, @"code": @"RPCS3_NEOSWAP_SESSION_FAILED",
        @"stage": @"game_boot", @"message": @"NeoSwap could not open the RPCS3 adaptive memory session."});
      return;
    }
    // NEOSTATION_RPCS3_RETROACHIEVEMENTS_V1: the single-use central snapshot
    // of this launch (disabled when RA is off, unsupported or signed out).
    // Released by endAchievementSession on every exit path below.
    self.achievementConfiguration = RBRATakeLaunchConfiguration(args, @"rpcs3");
    // Sub-MiB RSX buffers borrow relay host loans or donor pages for every
    // title; the global budget closes the gate under measured pressure. The
    // God of War III list only selects the high-footprint Core profile now.
    const BOOL cpuBuffersEnabled = NeoSwapExperimentProfile().relay() || NeoSwapExperimentProfile().donors();
    NeoSwap_SetCPUBufferExperiment(cpuBuffersEnabled);
    [NSNotificationCenter.defaultCenter postNotificationName:@"NeoSwapRPCS3SessionStarted" object:nil];
    NeoSwapStorage_BeginSession(titleId);
    RPCS3Diagnostic(@"neoswap_cpu_buffers", [NSString stringWithFormat:
        @"title=%@ enabled=%d high_footprint_profile=%d minimum_bytes=65536 maximum_exclusive=1048576 disk_fallback=0 backing=relay_host_loans_then_donors",
        titleId, cpuBuffersEnabled, NeoSwapCPUBufferTitle(titleId.UTF8String ?: "")]);
    RPCS3Diagnostic(@"neoswap_session", [NSString stringWithFormat:@"active=1 result=%d", sessionResult]);
    __block RPCS3GameViewController* controller = nil;
    // Flutter delivers this handler on the main queue; dispatch_sync to the
    // same queue deadlocks as soon as standard-arena boot is permitted.
    void (^present)(void) = ^{
      UIViewController* root = RPCS3RootViewController();
      if (!root || root.view.window == nil) return;
      controller = [RPCS3GameViewController new];
      controller.uiLocale = RPCS3CanonicalLocale(uiLocale);
      __weak Rpcs3InternalBridgePlugin* weakSelf = self;
      controller.closeHandler = ^{ [weakSelf stopAndDismiss:nil]; };
      controller.menuHandler = ^{ [weakSelf showGameMenu]; };
      controller.performanceToggleHandler = ^(BOOL visible) { [weakSelf setPerformanceSamplingEnabled:visible]; };
      [controller loadViewIfNeeded];
      __weak RPCS3GameViewController* weakTrController = controller;
      controller.translationSession = [RBTranslationSessionHandle
          attachWithEngineId:@"rpcs3"
                      gameId:titleId.length ? titleId : @"RPCS3"
                   gameTitle:titleId.length ? titleId : @"RPCS3"
                      locale:controller.uiLocale
            overlayContainer:controller.view
          renderViewProvider:^UIView* {
            RPCS3GameViewController* strongOwner = weakTrController;
            return strongOwner.metalView;
          }
          screenDescriptorsProvider:nil];
      controller.inputController = [[RPCS3GameInputController alloc] initWithHostView:controller.view api:&self->_api
                                                                                locale:controller.uiLocale];
      // Build 484: the per-game touch layout key is the PS3 title ID.
      controller.inputController.gameKey = titleId;
      controller.inputController.menuRequested = controller.menuHandler;
      [controller.inputController start];
      [controller.inputController layoutControlsInBounds:controller.view.bounds safeAreaInsets:controller.view.safeAreaInsets];
      [root presentViewController:controller animated:NO completion:nil];
      self.gameController = controller;
      self.activeTitleId = titleId;
      self.activeUiLocale = controller.uiLocale;
      // REWINDBOX_INCIDENT_REPORT_621: a new session's host context.
      self.lastUiLocale = controller.uiLocale;
      self.gameStoppedAlertShown = NO;
      self.hostMenuOpen = NO;
      [self publishHostState];
      [self offerPreviousIncidentIfAny];
    };
    if (NSThread.isMainThread) present();
    else dispatch_sync(dispatch_get_main_queue(), present);
    if (!controller || !controller.metalLayer.device) {
      // No game was submitted to the Core. Release the just-presented view
      // directly so a later user launch is not rejected as already running.
      [controller.inputController stop];
      [RBVideoRecordingController.sharedController stopIfActiveForEngine:@"RPCS3"];
      [controller.translationSession invalidate];
      controller.translationSession = nil;
      [controller dismissViewControllerAnimated:NO completion:nil];
      self.gameController = nil;
      self.activeTitleId = nil;
      @synchronized(self){self.observePPUIdentity=NO;self.observedPPUHash=nil;}
      self.activeUiLocale = nil;
      [self endAchievementSession];
      NeoSwapStorage_EndSession();
      NeoSwap_SetOwnerSessionActive(NEOSWAP_RPCS3, 0);
      result(@{@"success": @NO, @"code": @"RPCS3_DISPLAY_SURFACE_FAILED",
        @"stage": @"game_boot", @"message": @"Metal surface could not be created."});
      return;
    }
    CGSize size = controller.view.bounds.size;
    UIScreen* screen = controller.view.window.screen ?: UIScreen.mainScreen;
    CGFloat scale = screen.scale;
    float refreshRate = (float)screen.maximumFramesPerSecond;
    // The surface keeps the iPhone size, scale and refresh rate read above
    // (the container stays on the phone); from here the Metal view may be
    // shown on the TV while the Core boots into the same layer.
    [self attachExternalDisplayForController:controller];
    dispatch_async(_runtimeQueue, ^{
      // Sample readiness without waiting: helpers already received the
      // session-start wake before display setup. Ordinary RPCS3 mapping is
      // available immediately while the worker prepares verified 16 MiB seeds.
      const BOOL warmEligible = NeoSwapExperimentProfile().donors() &&
          (!NeoSwapExperimentProfile().configured || NeoSwapCPUBufferTitle(titleId.UTF8String ?: ""));
      const int warmResult = warmEligible ? NeoSwap_WaitForDonationReady(
          NeoSwapExperimentProfile().configured ? 16ULL*1024*1024 : kNeoSwapBootMinimumBytes,
          kNeoSwapBootWaitMs) : NEOSWAP_DISABLED;
      NeoSwapHostStats warmHost = {};
      const int warmSnapshot = NeoSwap_HostSnapshot(&warmHost);
      const auto* warmRelay = NeoSwap_GetRelayAPI(NEOSWAP_RELAY_ABI);
      const BOOL relayReady = NeoSwapExperimentProfile().relay() && warmRelay && warmRelay->enabled(0);
      const BOOL donorReady = warmSnapshot == NEOSWAP_OK && NeoSwapDonorMeasured(&warmHost);
      const char* acquisitionMode = donorReady
          ? (warmHost.donor_prepared_bytes >= kNeoSwapBootMinimumBytes ? "donors-prepared" : "donors-partial")
          : relayReady ? "relay-only" : "ordinary";
      RPCS3Diagnostic(@"neoswap_warm_pool", [NSString stringWithFormat:
          @"result=%d snapshot=%d minimum=%llu timeout_ms=%u prepared=%llu target=%llu donor_count=%u warm_eligible=%d acquisition_mode=%s donor_live=%llu relay_ready=%d readiness_sample_only=1",
          warmResult, warmSnapshot,
          (unsigned long long)(NeoSwapExperimentProfile().configured ? 16ULL*1024*1024 : kNeoSwapBootMinimumBytes), kNeoSwapBootWaitMs,
          (unsigned long long)warmHost.donor_prepared_bytes,
          (unsigned long long)warmHost.donor_target_bytes,
          (unsigned)warmHost.donor_count, warmEligible,
          acquisitionMode,
          (unsigned long long)warmHost.owner_donated_live_bytes[NEOSWAP_RPCS3], relayReady]);
      if (!self.llvmSelfTestPassed) {
        typedef rpcs3_ios_status (*SelfTest)(uint64_t, uint64_t*);
        auto selfTest = reinterpret_cast<SelfTest>(
            dlsym(self->_api.handle, "rpcs3_ios_run_llvm_self_test"));
        uint64_t output = 0;
        RPCS3Milestone(@"llvm_self_test_begin",
                        @"Testing generated ARM64 code before game boot");
        rpcs3_ios_status testStatus = selfTest ? selfTest(11, &output) : -1;
        self.llvmSelfTestPassed = testStatus == 0 && output == 40;
        RPCS3Milestone(
            @"llvm_self_test_end",
            [NSString stringWithFormat:@"status=%d output=%llu passed=%d",
                                       testStatus,
                                       (unsigned long long)output,
                                       self.llvmSelfTestPassed]);
        if (!self.llvmSelfTestPassed) {
          NSString* detail =
              selfTest ? [self lastError] : @"LLVM self-test export is missing.";
          [self stopAndDismiss:nil];
          dispatch_async(dispatch_get_main_queue(), ^{
            result(@{
              @"success": @NO,
              @"code": @"RPCS3_JIT_EXECUTION_TEST_FAILED",
              @"stage": @"game_boot",
              @"message": [@"RPCS3 LLVM JIT self-test failed: "
                  stringByAppendingString:detail ?: @""],
            });
          });
          return;
        }
      }
      NSString* audioError = nil;
      if (![self activateRPCS3AudioSession:&audioError]) {
        [self stopAndDismiss:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
          result(@{@"success": @NO, @"code": @"RPCS3_AUDIO_SESSION_FAILED",
            @"stage": @"game_boot", @"message": audioError ?: @"RPCS3 audio session could not start."});
        });
        return;
      }
      rpcs3_ios_display_surface surface = {};
      surface.size = sizeof(surface);
      surface.width = MAX(1, (uint32_t)llround(size.width * scale));
      surface.height = MAX(1, (uint32_t)llround(size.height * scale));
      surface.refresh_rate = refreshRate;
      surface.metal_layer = (__bridge void*)controller.metalLayer;
      rpcs3_ios_status surfaceStatus = self->_api.set_display_surface(&surface);
      RPCS3Milestone(@"game_boot_begin", titleId);
      RPCS3Milestone(@"host_cpu_topology", RPCS3HostCPUTopology());
      rpcs3_ios_status bootStatus = surfaceStatus == 0
          ? [self bootTitleForCore:titleId.UTF8String savestate:savestateId.length ? savestateId.UTF8String : NULL]
          : surfaceStatus;
      RPCS3Milestone(@"game_boot_return", [NSString stringWithFormat:@"%@ status=%d", titleId, bootStatus]);
      NSMutableDictionary* payload = [[self statusPayload:bootStatus] mutableCopy];
      payload[@"stage"] = @"game_boot";
      payload[@"nativeStatus"] = @(bootStatus);
      if (bootStatus != 0 && [payload[@"code"] hasPrefix:@"RPCS3_CORE_STATUS_"]) {
        payload[@"code"] = surfaceStatus == 0
            ? @"RPCS3_GAME_BOOT_FAILED"
            : @"RPCS3_DISPLAY_SURFACE_FAILED";
      }
      if (bootStatus == 0) [self startDiagnosticPerformanceSampling];
      else [self stopAndDismiss:nil];
      // NEOSTATION_RPCS3_RETROACHIEVEMENTS_V1: the Core accepted this title.
      if (bootStatus == 0)
        [self startAchievementsForController:controller titleId:titleId savestateBoot:savestateId.length > 0];
      dispatch_async(dispatch_get_main_queue(), ^{ result(payload); });
    });
    return;
  }

  if ([call.method isEqualToString:@"isSessionActive"]) {
    result(@(self.gameController != nil));
    return;
  }
  if ([call.method isEqualToString:@"emulationState"]) {
    dispatch_async(_runtimeQueue, ^{
      int32_t value = self.initialized ? self->_api.get_emulation_state() : 0;
      dispatch_async(dispatch_get_main_queue(), ^{ result(@(value)); });
    });
    return;
  }
  if ([call.method isEqualToString:@"stop"]) { [self stopAndDismiss:result]; return; }
  result(FlutterMethodNotImplemented);
}

- (void)stopAndDismiss:(FlutterResult)result {
  // NEOSTATION_RPCS3_EXTERNAL_DISPLAY_V1: the Metal view returns to index 0
  // of the game view on the iPhone BEFORE the Core stops (the external
  // display contract); the detach belongs to the main thread, so a stop
  // requested from the runtime queue hops there first and queues the Core
  // stop from there. Internal restarts (settings, savestates) keep the same
  // surface and do not detach.
  if (!NSThread.isMainThread) {
    dispatch_async(dispatch_get_main_queue(), ^{ [self stopAndDismiss:result]; });
    return;
  }
  // The TV menu stays away until the Core has released its memory: held
  // before the detach, which would otherwise recreate it at once.
  [self holdExternalMenuWhileCoreStops];
  [self detachExternalDisplay];
  dispatch_async(_runtimeQueue, ^{
    BOOL ok = YES;
    // NEOSTATION_RPCS3_RETROACHIEVEMENTS_V1: no frame is evaluated while the
    // Core stops; the client ends only if the stop succeeds.
    [self.achievements suspendForRestart];
    if (self.initialized && self->_api.stop_emulation) ok = self->_api.stop_emulation() == 0;
    if (!ok) {
      [self.achievements resumeWithoutRestart];
      [self showMessage:[self localized:@"state"] message:[self lastError]];
      dispatch_async(dispatch_get_main_queue(), ^{
        // The save still owns Emu and the session goes on: the game returns
        // to the TV as well, attached before the hold is released so the
        // menu engine is not recreated in between.
        [self attachExternalDisplayForController:self.gameController];
        [self releaseExternalMenuAfterCoreStopped];
        if (result) result(@NO);
      });
      return; // Keep Metal, controls and audio attached while the save owns Emu.
    }
    [self endAchievementSession];
    // REWINDBOX_INCIDENT_REPORT_621: a clean stop; the record is marked stopped.
    RPCS3SessionStopped();
    if (self.activeTitleId.length && self.unifiedCheats &&
        ![self.unifiedCheats applyPendingWhileStoppedForTitle:self.activeTitleId])
      RPCS3Diagnostic(@"cheats.pending",@"Catalogue changes remain pending; no personal patch was replaced.");
    if (self.activeTitleId.length) {
      RPCS3SampleNeoSwapGuestStats(self->_neoSwapRelayClientStats, self.activeTitleId,
                                 self->_performanceEpoch, "session_end");
      RPCS3SampleNeoSwapGuestStatsExt(self->_neoSwapRelayClientStatsExt, self.activeTitleId,
                                    self->_performanceEpoch, "session_end");
    }
    NeoSwapStorage_EndSession();
    const int sessionResult = NeoSwap_SetOwnerSessionActive(NEOSWAP_RPCS3, 0);
    RPCS3Diagnostic(@"neoswap_session", [NSString stringWithFormat:@"active=0 result=%d", sessionResult]);
    [self stopDiagnosticPerformanceSampling];
    if (self->_performanceTimer) {
      dispatch_source_cancel(self->_performanceTimer);
      self->_performanceTimer = nil;
    }
    if (self.initialized && self->_api.set_display_surface) self->_api.set_display_surface(NULL);
    [self deactivateRPCS3AudioSession];
    RPCS3RelieveHostMemoryAfterStop();
    self.activeTitleId = nil;
      @synchronized(self){self.observePPUIdentity=NO;self.observedPPUHash=nil;}
    self.activeGameVersion = nil;
    self.activeUiLocale = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
      RPCS3GameViewController* controller = self.gameController;
      [controller.inputController stop];
      [RBVideoRecordingController.sharedController stopIfActiveForEngine:@"RPCS3"];
      [controller.translationSession invalidate];
      controller.translationSession = nil;
      controller.performanceToggleHandler = nil;
      self.gameController = nil;
      [controller dismissViewControllerAnimated:NO completion:nil];
      // The Core has stopped and the game view is gone: the TV menu's
      // engine may be recreated now.
      [self releaseExternalMenuAfterCoreStopped];
      if (result) result(@(ok));
    });
  });
}

@end
