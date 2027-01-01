#import <achievement_translation/RBAchievementTranslation.h>
#import <rewind_translation/RewindTranslation.h>
#import <retro_achievements_session/RBRASession.h>
#import "LibretroSession.h"

#import "LibretroAchievements.h"
#import "LibretroAddressSpace.h"
#import "LibretroAudioOutput.h"
#import "LibretroChromeLayout.h"
#import "LibretroControllerProfiles.h"
#import "LibretroCoreHost.h"
#import "LibretroCheatMenu.h"
#import "LibretroCoreOptions.h"
#import "LibretroDefaultSkins.h"
#import <GameController/GameController.h>
#import <QuartzCore/QuartzCore.h>
#import <os/lock.h>
#import "LibretroFrontendMenu.h"
#import "LibretroFrontendStore.h"
#import "LibretroGLRenderer.h"
#import "LibretroGameViewController.h"
#import "LibretroGeometry.h"
#import "LibretroInputMap.h"
#import "LibretroInputState.h"
#import "LibretroJit.h"
#import "LibretroJitArena.h"
#import "LibretroMetalPresenter.h"
#import "LibretroNetplayEngine.h"
#import "LibretroNetplayMenu.h"
#import "LibretroNetplayProtocol.h"
#import "LibretroOrientation.h"
#import "LibretroOrientationPolicy.h"
#import "LibretroOrientationSelection.h"
#import "LibretroResolution.h"
#import "LibretroSessionJournal.h"
#import "LibretroSessionMenu.h"
#import "LibretroShaderLibrary.h"
#import "LibretroSlangShaders.h"
#import "LibretroShaderRecovery.h"
#import "LibretroSkin.h"
#import "LibretroSkinCompatibility.h"
#import "LibretroSkinLayout.h"
#import "LibretroSkinRenderer.h"
#import "LibretroSkinPressure.h"
#import "LibretroTouchOverlay.h"
#import "LibretroVulkanRenderer.h"

#import <external_display/NeoExternalDisplayCoordinator.h>
#import <neo_shader_kit/NeoSlangRenderer.h>

#include <mach/mach_time.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <malloc/malloc.h>
#include <math.h>
#include <os/proc.h>
#include <pthread.h>
#include <stdatomic.h>
#include <unistd.h>

static const NSInteger kStateSlots = 5;
/// Quick save / quick load (frontend actions): slot 0, "<content>.state".
static const NSInteger kQuickSlot = 0;
/// Controls opacity while the user has chosen none: default skins, and
/// translucent imported skins (Delta's default).
static const double kDefaultSkinOpacity = 0.75;
static const double kImportedSkinOpacity = 0.7;
static const double kMinimumOpacity = 0.15;
/// Redraws of the last frame used to measure a shader preset.
static const NSUInteger kShaderMeasureIterations = 30;
/// MetalFX upscaling: NSUserDefaults key prefix of the per-core choice, and
/// how long the device must stay cool enough before a paused MetalFX resumes.
static NSString *const kMetalFXDefaultsPrefix = @"libretro.metalfx.";
static const int64_t kMetalFXResumeSeconds = 30;
/// Startup period: the launch is reported successful once the core has run
/// this many frames and this long (frame-to-frame time, at most 0.25 s per
/// frame, pauses excluded). Before that, a core that stops by itself (PPSSPP
/// when its boot fails) is a launch failure carrying its own error lines,
/// not a silent return to the library.
static const NSUInteger kStartupFrames = 60;
static const double kStartupSeconds = 5.0;
static const double kStartupFrameCap = 0.25;
/// The JIT mode is shown once the game has run this many frames (about a
/// third of a second), for this long (2.5 s for a core without any JIT).
static const NSUInteger kJitStatusFrames = 20;
static const NSTimeInterval kJitStatusSeconds = 5.0;
/// Longest wait for the RetroAchievements launch status before the JIT mode
/// shows anyway (that status comes 3 s after the game view appears).
static const NSTimeInterval kJitStatusAchievementWait = 5.0;
/// Stall watch: a running game that produced no frame for this long is
/// noted in the session journal, with where its emulation thread is; again
/// at each later mark, three notes at most per stall.
static const double kStallMarks[] = {3.0, 10.0, 30.0};
/// Error lines of the core quoted in a LIBRETRO_CORE_STOPPED failure.
static const NSUInteger kStartupErrorLines = 4;
/// Changes of the produced frame size written to the session journal.
static const NSUInteger kFrameSizeNotes = 24;

static NSString *SettingString(id value) {
  return [value isKindOfClass:NSString.class] && ((NSString *)value).length > 0 ? value : nil;
}

static NSDictionary *SettingDictionary(id value) {
  return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

/// After the game is dismissed: the app's own orientations again
/// (LibretroOrientation rules).
static void LibretroRestoreAppOrientations(UIViewController *presenter) {
  LibretroOrientationSetGameMask(0);
  UIViewController *root = presenter.view.window.rootViewController;
  [root setNeedsUpdateOfSupportedInterfaceOrientations];
  if (presenter != nil && presenter != root) [presenter setNeedsUpdateOfSupportedInterfaceOrientations];
}

/// Returns free malloc pages to the kernel and clears NSURLCache memory
/// responses between console transitions (e.g. Switch -> 3DS), recording
/// footprint, compressed pages, and jetsam headroom before and after.
static void LibretroRelieveHostMemory(LibretroSessionJournal *journal, NSString *stage) {
  task_vm_info_data_t before = {0};
  mach_msg_type_number_t countBefore = TASK_VM_INFO_COUNT;
  const BOOL validBefore = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&before, &countBefore) == KERN_SUCCESS;
  const uint64_t availableBefore = (uint64_t)os_proc_available_memory();
  [NSURLCache.sharedURLCache removeAllCachedResponses];
  const size_t relieved = malloc_zone_pressure_relief(NULL, 0);
  task_vm_info_data_t after = {0};
  mach_msg_type_number_t countAfter = TASK_VM_INFO_COUNT;
  const BOOL validAfter = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&after, &countAfter) == KERN_SUCCESS;
  const uint64_t availableAfter = (uint64_t)os_proc_available_memory();
  [journal note:[NSString stringWithFormat:
      @"host-memory(%@): valid=%d->%d footprint=%llu->%llu compressed=%llu->%llu available=%llu->%llu malloc_relief=%zu",
      stage ?: @"", validBefore ? 1 : 0, validAfter ? 1 : 0,
      (unsigned long long)before.phys_footprint, (unsigned long long)after.phys_footprint,
      (unsigned long long)before.compressed, (unsigned long long)after.compressed,
      (unsigned long long)availableBefore, (unsigned long long)availableAfter, relieved]];
}

/// An address of the process for the stall journal: its image and offset,
/// and the nearest symbol dladdr knows. A return address may carry
/// pointer-authentication bits: without an image as is, it is tried again
/// without them (47- then 39-bit addresses). Outside every image (JIT code,
/// the heap) it stays a bare address.
static NSString *LibretroDescribeAddress(uintptr_t address) {
  if (address == 0) return @"0";
  const uintptr_t candidates[] = {address, address & 0x00007FFFFFFFFFFFull, address & 0x0000007FFFFFFFFFull};
  for (size_t index = 0; index < sizeof(candidates) / sizeof(candidates[0]); index++) {
    Dl_info info;
    if (candidates[index] == 0 || !dladdr((const void *)candidates[index], &info) || info.dli_fname == NULL) continue;
    uintptr_t value = candidates[index];
    NSString *image = [NSString stringWithUTF8String:info.dli_fname].lastPathComponent ?: @"?";
    NSString *place = [NSString stringWithFormat:@"%@+0x%lx", image, (unsigned long)(value - (uintptr_t)info.dli_fbase)];
    if (info.dli_sname == NULL || info.dli_saddr == NULL) return place;
    return [NSString stringWithFormat:@"%@ (%s+0x%lx)", place, info.dli_sname,
                                      (unsigned long)(value - (uintptr_t)info.dli_saddr)];
  }
  return [NSString stringWithFormat:@"0x%lx (no image: JIT code or data)", (unsigned long)address];
}

/// Where `thread` is, for the stall journal: its run state and CPU use, its
/// program counter and return address. The thread is suspended only while
/// its registers are read; nothing is allocated meanwhile (it may hold the
/// allocator's lock), the addresses are described once it runs again.
static NSString *LibretroThreadPlace(mach_port_t thread) {
  if (thread == MACH_PORT_NULL) return @"not running frames";
  NSString *state = @"state unknown";
  thread_basic_info_data_t basic;
  mach_msg_type_number_t basicCount = THREAD_BASIC_INFO_COUNT;
  if (thread_info(thread, THREAD_BASIC_INFO, (thread_info_t)&basic, &basicCount) == KERN_SUCCESS) {
    static const char *const states[] = {"?", "running", "stopped", "waiting", "uninterruptible", "halted"};
    const int run = basic.run_state >= 1 && basic.run_state <= 5 ? basic.run_state : 0;
    state = [NSString stringWithFormat:@"%s, cpu %.0f %%", states[run], basic.cpu_usage * 100.0 / TH_USAGE_SCALE];
  }
#if defined(__arm64__)
  arm_thread_state64_t registers;
  mach_msg_type_number_t count = ARM_THREAD_STATE64_COUNT;
  if (thread_suspend(thread) != KERN_SUCCESS) return [state stringByAppendingString:@", not suspended"];
  const kern_return_t got = thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&registers, &count);
  thread_resume(thread);
  if (got != KERN_SUCCESS) return [state stringByAppendingString:@", registers unreadable"];
  const uintptr_t pc = (uintptr_t)arm_thread_state64_get_pc(registers);
  const uintptr_t lr = (uintptr_t)arm_thread_state64_get_lr(registers);
  return [NSString stringWithFormat:@"%@, pc %@, lr %@", state, LibretroDescribeAddress(pc), LibretroDescribeAddress(lr)];
#else
  return state;
#endif
}

@implementation LibretroSessionConfiguration
@end

/// "Resolution and picture" page: YES while its changes are saved for this
/// game only.
@interface LibretroResolutionPageState : NSObject
@property(nonatomic, assign) BOOL gameScope;
@end

@implementation LibretroResolutionPageState
@end

@interface LibretroCoreHost (LiveDebugSampling)
- (void)rb_setLiveTelemetryActive:(BOOL)active;
@end

@interface LibretroSession () <LibretroCoreHostDelegate,
                               LibretroGameViewLayoutSource,
                               LibretroFrontendMenuHost,
                               LibretroNetplayCoreAdapter>
/// Beetle PSX HW: replacement files it lists in its folder, counted when its
/// renderer is up and again once it has run (noteTextureReplacement); -1 before.
@property(atomic) NSInteger beetleListedReplacements;
@end

@implementation LibretroSession {
  LibretroSessionConfiguration *_configuration;
  LibretroInputState *_input;
  LibretroGameViewController *_controller;
  CAMetalLayer *_metalLayer;
  UINavigationController *_menu;
  LibretroMetalPresenter *_presenter;
  RBTranslationSessionHandle *_translationSession;
  LibretroGLRenderer *_gl;
  LibretroVulkanRenderer *_vulkan;
  const struct retro_hw_render_context_negotiation_interface *_negotiation;
  LibretroAudioOutput *_audio;
  LibretroCoreHost *_host;
  LibretroAchievements *_achievements;
  NSDictionary *_achievementSession;
  _Atomic bool _achievementSessionEnded;
  NSThread *_thread;
  NSCondition *_condition;
  NSMutableArray<dispatch_block_t> *_commands;
  /// Quit requested by the user (menu, plugin "stop").
  BOOL _stopRequested;
  /// RETRO_ENVIRONMENT_SHUTDOWN from the core.
  BOOL _coreStopRequested;
  /// DeSmuME draws its frames into the presenter's memory
  /// (GET_CURRENT_SOFTWARE_FRAMEBUFFER), immutable after init.
  BOOL _offersSoftwareFramebuffer;
  // Startup period (emulation thread).
  BOOL _startupConfirmed;
  NSUInteger _startupFrames;
  double _startupSeconds;
  LibretroSessionJournal *_journal;
  /// PPSSPP's view ranges released for this boot, its memory set up
  /// (emulation thread).
  BOOL _ppssppViewsReleased;
  BOOL _ppssppMemorySettled;
  /// Base PPSSPP reported on the previous frame.
  uint64_t _ppssppCandidateBase;
  NSMutableArray<NSString *> *_ppssppMemoryLog;
  BOOL _menuPaused;
  BOOL _menuPausePending;
  BOOL _backgroundPaused;
  _Atomic bool _fastForward;
  BOOL _loaded;
  BOOL _hwFrameValid;
  unsigned _hwWidth;
  unsigned _hwHeight;
  BOOL _glNeedsResize;
  dispatch_semaphore_t _glFrameSemaphore;
  void (^_startCompletion)(NSDictionary<NSString *, id> *);
  NSMutableArray<dispatch_block_t> *_stopCompletions;
  NSMutableArray<NSMutableDictionary<NSString *, id> *> *_cheats;
  NSString *_cheatsPath;
  LibretroCheatMenu *_cheatMenu;
  unsigned _diskCount;
  unsigned _diskIndex;
  NSArray<NSString *> *_diskLabels;
  BOOL _smooth;
  // MetalFX upscaling (main thread): the core's choice, whether it is paused
  // by heat or Low Power Mode, and the pending resume it waits for.
  BOOL _metalFX;
  BOOL _metalFXSuspended;
  NSUInteger _metalFXResumeToken;
  BOOL _touchControls;
  BOOL _touchDiagnostics;
  BOOL _netplayButtonHidden;
  LibretroNetplayEngine *_netplay;
  LibretroNetplayMenu *_netplayMenu;
  uint32_t _contentCRC;
  // Performance overlay: frames run and the time they took (emulation
  // thread), read twice a second by performanceLines (main thread).
  BOOL _performanceOverlay;
  _Atomic uint64_t _perfFrames;
  _Atomic uint64_t _perfBusyTicks;
  uint64_t _perfLastTime;
  uint64_t _perfLastFrames;
  uint64_t _perfLastBusyTicks;
  uint64_t _perfLastPresentedDrawables;
  uint64_t _perfLastFiFrames;
  NSArray<NSString *> *_perfLines;
  os_unfair_lock _perfRingLock;
  double _perfDeltaSamples[120];
  NSUInteger _perfDeltaHead;
  NSUInteger _perfDeltaCount;
  // JIT mode shown at the start of the game (emulation thread).
  BOOL _jitStatusShown;
  // The JIT mode on screen (main thread). It shares the top centre with the
  // RetroAchievements launch status: it waits for that status while one is
  // expected and comes once its toasts are gone; a toast arriving while the
  // JIT mode shows takes the place, the JIT mode comes back after it.
  NSString *_jitStatusText;
  NSTimeInterval _jitStatusSeconds;
  CFTimeInterval _jitStatusWaitUntil;
  CFTimeInterval _jitStatusVisibleUntil;
  CFTimeInterval _achievementToastsUntil;
  BOOL _achievementStatusSeen;
  BOOL _jitStatusDone;
  NSUInteger _jitStatusGeneration;
  // Stall watch (main thread, journal only): the emulation thread's Mach
  // port while it runs frames (threadMain), the frame count last seen, when
  // it last changed, and the reports already written for this stall.
  _Atomic(mach_port_t) _emulationPort;
  NSTimer *_stallTimer;
  uint64_t _stallFrames;
  CFTimeInterval _stallSince;
  NSUInteger _stallReports;
  BOOL _started;
  NSArray<NSString *> *_finalLog;
  _Atomic uint64_t _liveTelemetryGeneration;
  uint64_t _liveTelemetryLastTicks;
  uint64_t _liveTelemetryLastFrames;
  uint64_t _liveTelemetryLastBusyTicks;
  uint64_t _liveTelemetryLastPresentedDrawables;
  uint64_t _liveTelemetryLastFiFrames;
  NSUInteger _mvkPollCounter;
  NSDictionary<NSString *, id> *_lastMoltenVKStats;

  // Frontend: skins, screens, format, shaders, controls (main thread unless noted).
  NSString *_console;
  LibretroFrontendStore *_store;  // thread-safe, also read on the emulation thread
  LibretroInputMap *_inputMap;
  LibretroSkin *_defaultSkin;
  LibretroSkin *_currentSkin;
  LibretroSkinRepresentation *_currentRepresentation;
  LibretroSkinOrientation _currentOrientation;
  LibretroSize _viewSize;
  LibretroInsets _safeInsets;
  BOOL _iPad;
  NSMutableDictionary<NSString *, LibretroSkin *> *_skinCache;
  NSMutableSet<NSString *> *_failedSkins;
  BOOL _skinFailureShown;
  BOOL _skinWaitingWithoutPrevious;
  NSMutableSet<NSString *> *_validatedSkins;
  NSMutableSet<NSString *> *_validatingSkins;
  NSMutableSet<NSString *> *_validatedSkinRepresentations;
  NSMutableDictionary<NSString *, NSDictionary *> *_failedSkinRepresentations;
  NSMutableSet<NSString *> *_skinDiagnosticEvents;
  NSMutableDictionary<NSNumber *, LibretroSkin *> *_lastWorkingSkins;
  // iPhone verdict of each loaded skin (LibretroSkinCompatibility) and the
  // skins already announced as not playable by touch in an orientation.
  NSMutableDictionary<NSString *, LibretroSkinCompatibilityReport *> *_skinReports;
  NSMutableSet<NSString *> *_unplayableAnnounced;
  NSArray<LibretroSkin *> *_availableSkins;
  NSArray<LibretroPresenterScreen *> *_presenterScreens;
  NSArray<NSValue *> *_lastTouchMappings;
  LibretroFrontendMenu *_frontendMenu;
  BOOL _screensAndShadersAvailable;
  BOOL _editingControls;
  BOOL _fastForwardHeld;
  _Atomic bool _redrawPending;
  // Picture aspect the current layout was made for (pictureLayoutAspect).
  double _laidOutPictureAspect;
  _Atomic bool _pictureCheckPending;
  // Slang presets (Build 450): compiled on _shaderQueue, never on the main
  // or emulation thread; the newest request wins (_shaderRequest, under
  // @synchronized(self)). The program in effect and the reason of the last
  // failure are kept for the menu (main thread).
  dispatch_queue_t _shaderQueue;
  NSUInteger _shaderRequest;
  NeoSlangProgram *_activeSlangProgram;
  NSString *_lastShaderFailureCode;
  LibretroShaderRecovery *_shaderRecovery;
  dispatch_block_t _cancelShaderApplication;
  BOOL _shaderApplicationsStopped;
  // Internal resolution (Build 455). The frame size is written by the
  // emulation thread and read by the menu.
  LibretroResolutionRules *_resolutionRules;
  // The renderer the core obtained ("gles", "vulkan", "software"), set by
  // the loading thread once the content is loaded, before the menu exists;
  // nil before (no renderer condition for the native default).
  NSString *_loadedRenderer;
  _Atomic uint32_t _frameWidth;
  _Atomic uint32_t _frameHeight;
  NSUInteger _frameSizeNotes;
  BOOL _launchAccepted; // Main thread: a session object is single-use.
  BOOL _closing;        // Main thread: reject deferred layout/activation.
  BOOL _edrRampCheckPending; // Main thread: coalesced EDR ramp re-read.
  BOOL _lastHdrEnabled;      // Main thread: tracks HDR OFF -> ON transition.
  BOOL _legacyLandscapeOnly; // Main thread: legacy Vulkan picture keeps the game in landscape.
  NSUInteger _videoDiagnosticFrames; // Emulation thread only.
}

- (instancetype)initWithConfiguration:(LibretroSessionConfiguration *)configuration {
  self = [super init];
  if (self) {
    _configuration = configuration;
    _offersSoftwareFramebuffer = [configuration.coreId isEqualToString:@"desmume"];
    _achievementSession = [configuration.achievementSession copy] ?: @{};
    _input = [LibretroInputState new];
    _condition = [NSCondition new];
    _commands = [NSMutableArray array];
    _stopCompletions = [NSMutableArray array];
    _glFrameSemaphore = dispatch_semaphore_create(1);
    _cheats = [NSMutableArray array];
    _diskLabels = @[];
    _perfRingLock = OS_UNFAIR_LOCK_INIT;
    _screensAndShadersAvailable = YES;
    _beetleListedReplacements = -1;
    _currentOrientation = LibretroSkinOrientationLandscape;
    _skinCache = [NSMutableDictionary dictionary];
    _failedSkins = [NSMutableSet set];
    _validatedSkins = [NSMutableSet set];
    _validatingSkins = [NSMutableSet set];
    _validatedSkinRepresentations = [NSMutableSet set];
    _failedSkinRepresentations = [NSMutableDictionary dictionary];
    _skinDiagnosticEvents = [NSMutableSet set];
    _lastWorkingSkins = [NSMutableDictionary dictionary];
    _skinReports = [NSMutableDictionary dictionary];
    _unplayableAnnounced = [NSMutableSet set];
    _lastTouchMappings = @[];
    _presenterScreens = @[];
    _shaderQueue = dispatch_queue_create(
        "neostation.libretro.slang",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    _smooth = [defaults objectForKey:@"libretro.smooth"] != nil ? [defaults boolForKey:@"libretro.smooth"] : NO;
    _touchControls =
        [defaults objectForKey:@"libretro.touchControls"] != nil ? [defaults boolForKey:@"libretro.touchControls"] : YES;
    _touchDiagnostics = [defaults boolForKey:@"libretro.touchDiagnostics"];
    _performanceOverlay = [defaults boolForKey:@"libretro.performanceOverlay"];
    if (configuration.hasNetplayButtonHiddenPreference) {
      _netplayButtonHidden = configuration.netplayButtonHidden;
      [defaults setBool:_netplayButtonHidden forKey:@"libretro.netplayButtonHidden"];
    } else {
      _netplayButtonHidden = [defaults boolForKey:@"libretro.netplayButtonHidden"];
    }
    _netplay = [LibretroNetplayEngine new];
    _netplay.coreAdapter = self;
    _resolutionRules = [[LibretroResolutionRules alloc] initWithDictionary:configuration.resolutionRules];
  }
  return self;
}

- (BOOL)active {
  return _thread != nil;
}

- (NSArray<NSString *> *)recentLog {
  return _host != nil ? _host.recentLog : (_finalLog ?: @[]);
}

#pragma mark - Text

- (NSString *)text:(NSString *)key {
  NSString *value = _configuration.uiText[key];
  return value.length > 0 ? value : key;
}

- (NSString *)text:(NSString *)key replacing:(NSString *)placeholder with:(NSString *)value {
  return [[self text:key] stringByReplacingOccurrencesOfString:placeholder withString:value ?: @""];
}

#pragma mark - Start and stop

- (void)dealloc {
  [self endAchievementSession];
  [NSNotificationCenter.defaultCenter removeObserver:self];
  [_journal note:[NSString stringWithFormat:@"session=%p deallocated", self]];
}

- (void)systemDiagnostic:(NSNotification *)notification {
  task_vm_info_data_t memory = {0};
  mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
  kern_return_t status = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&memory, &count);
  [_journal note:[NSString stringWithFormat:@"system: %@ thermal=%ld footprint=%llu task-info=%d", notification.name,
    (long)NSProcessInfo.processInfo.thermalState, (unsigned long long)memory.phys_footprint, status]];
}

#pragma mark - Performance overlay and JIT status

/// Main thread. Turns the performance overlay on or off (menu, launch).
- (void)setPerformanceOverlay:(BOOL)on {
  _performanceOverlay = on;
  // The battery level is read only while the overlay shows it.
  if (on) UIDevice.currentDevice.batteryMonitoringEnabled = YES;
  _perfLastTime = 0;
  _perfLastPresentedDrawables = 0;
  _perfLines = nil;
  if (on) {
    os_unfair_lock_lock(&_perfRingLock);
    _perfDeltaHead = 0;
    _perfDeltaCount = 0;
    os_unfair_lock_unlock(&_perfRingLock);
  }
  _controller.performanceOverlayEnabled = on;
}

/// Main thread: the performance button beside the menu button. Kept for
/// the next games, like the menu's switch.
- (void)togglePerformanceOverlay {
  if (_menu != nil || _closing) return;
  BOOL on = !_performanceOverlay;
  [self setPerformanceOverlay:on];
  [NSUserDefaults.standardUserDefaults setBool:on forKey:@"libretro.performanceOverlay"];
  [_journal note:[NSString stringWithFormat:@"performance: overlay %@ from its button", on ? @"on" : @"off"]];
}

#pragma mark - Stall watch

/// Main thread, once the core is loaded: every second, checks that a running
/// game still produces frames (stall notes in the session journal only).
- (void)startStallWatch {
  [_stallTimer invalidate];
  _stallFrames = atomic_load(&_perfFrames);
  _stallSince = CACurrentMediaTime();
  _stallReports = 0;
  __weak LibretroSession *weakSelf = self;
  _stallTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                repeats:YES
                                                  block:^(NSTimer *timer) {
                                                    LibretroSession *session = weakSelf;
                                                    if (session == nil) {
                                                      [timer invalidate];
                                                      return;
                                                    }
                                                    [session watchFrames];
                                                  }];
}

- (void)stopStallWatch {
  [_stallTimer invalidate];
  _stallTimer = nil;
}

/// Main thread, every second. A game paused (menu, background, controls
/// editor, stop) or not started yet is not stalled. Otherwise no new frame
/// for kStallMarks[n] seconds writes the n-th note: where the emulation
/// thread is (LibretroThreadPlace); a stall that ends is noted too.
- (void)watchFrames {
  if (_closing) {
    [self stopStallWatch];
    return;
  }
  const uint64_t frames = atomic_load(&_perfFrames);
  const CFTimeInterval now = CACurrentMediaTime();
  [self syncPresenterDisplayMetrics];
  [self sampleLiveTelemetryIfActive];
  if (frames != _stallFrames) {
    if (_stallReports > 0) {
      [_journal note:[NSString stringWithFormat:@"stall: frames again after %.1f s (frame %llu)", now - _stallSince,
                                                (unsigned long long)frames]];
    }
    _stallFrames = frames;
    _stallSince = now;
    _stallReports = 0;
    return;
  }
  [_condition lock];
  const BOOL paused = _menuPaused || _backgroundPaused || _stopRequested || _coreStopRequested;
  [_condition unlock];
  if (paused || _editingControls || frames == 0) {
    _stallSince = now;
    return;
  }
  const NSUInteger marks = sizeof(kStallMarks) / sizeof(kStallMarks[0]);
  if (_stallReports >= marks || now - _stallSince < kStallMarks[_stallReports]) return;
  _stallReports++;
  NSString *place = LibretroThreadPlace(atomic_load(&_emulationPort));
  [_journal note:[NSString stringWithFormat:@"stall: no frame for %.1f s after frame %llu (menu asked %d); "
                                            @"emulation thread %@",
                                            now - _stallSince, (unsigned long long)frames, _menuPausePending, place]];
}

/// Localized short thermal load label for the Libretro performance overlay.
static NSString *LibretroThermalLabel(NSProcessInfoThermalState state, NSString *localeIdentifier) {
  NSString *raw = [(localeIdentifier ?: NSLocale.preferredLanguages.firstObject ?: @"en") lowercaseString];
  raw = [raw stringByReplacingOccurrencesOfString:@"-" withString:@"_"];
  NSString *lang = [raw hasPrefix:@"zh"]
      ? (([raw containsString:@"hant"] || [raw hasSuffix:@"_tw"] || [raw hasSuffix:@"_hk"] || [raw hasSuffix:@"_mo"])
             ? @"zh_Hant"
             : @"zh")
      : ([raw componentsSeparatedByString:@"_"].firstObject ?: @"en");
  NSDictionary<NSString *, NSArray<NSString *> *> *table = @{
    @"en" : @[ @"Nominal", @"Fair", @"Hot", @"Critical" ],
    @"fr" : @[ @"Normal", @"Modéré", @"Chaud", @"Critique" ],
    @"de" : @[ @"Normal", @"Warm", @"Heiß", @"Kritisch" ],
    @"es" : @[ @"Normal", @"Templado", @"Caliente", @"Crítico" ],
    @"it" : @[ @"Normale", @"Tiepido", @"Caldo", @"Critico" ],
    @"pt" : @[ @"Normal", @"Morno", @"Quente", @"Crítico" ],
    @"id" : @[ @"Normal", @"Hangat", @"Panas", @"Kritis" ],
    @"ru" : @[ @"Норма", @"Тёплый", @"Горячий", @"Критич." ],
    @"ja" : @[ @"通常", @"やや高い", @"高温", @"危険" ],
    @"ko" : @[ @"정상", @"약간 높음", @"높음", @"위험" ],
    @"zh" : @[ @"正常", @"温热", @"过热", @"严重" ],
    @"zh_Hant" : @[ @"正常", @"溫熱", @"過熱", @"嚴重" ],
  };
  NSArray<NSString *> *labels = table[lang] ?: table[@"en"];
  NSUInteger index = (NSUInteger)MAX(0, MIN(3, (NSInteger)state));
  return labels[index];
}

/// Main thread, twice a second while the overlay shows (game view's display
/// link). Technical lines, not translated: frames the core ran per second and
/// that rate against the core's own, the time the emulation thread spent on a
/// frame ("EMU": retro_run and its presentation, the wait for the previous
/// OpenGL frame included), the GPU time of a presented frame,
/// the app's memory footprint, the battery, the device thermal state and the
/// CPU engine the core reported (LibretroCoreHost.jitReportedEngine).
- (NSArray<NSString *> *)performanceLines {
  static mach_timebase_info_data_t timebase;
  if (timebase.denom == 0) mach_timebase_info(&timebase);
  const uint64_t now = mach_absolute_time();
  const uint64_t frames = atomic_load(&_perfFrames);
  const uint64_t busy = atomic_load(&_perfBusyTicks);
  const double seconds = (double)(now - _perfLastTime) * timebase.numer / timebase.denom / 1e9;
  if (_perfLastTime != 0 && seconds < 0.25 && _perfLines != nil) return _perfLines;
  const BOOL first = _perfLastTime == 0;
  const uint64_t ranFrames = frames - _perfLastFrames;
  const double busyMs = (double)(busy - _perfLastBusyTicks) * timebase.numer / timebase.denom / 1e6;
  _perfLastTime = now;
  _perfLastFrames = frames;
  _perfLastBusyTicks = busy;
  NSMutableArray<NSString *> *lines = [NSMutableArray array];
  if (first) {
    [lines addObject:@"FPS -"];
  } else {
    const double fps = ranFrames / MAX(seconds, 0.001);
    const double target = _presenter.coreFPS > 1.0f ? _presenter.coreFPS : 60.0;
    [lines addObject:[NSString stringWithFormat:@"FPS %.1f  %.0f %%", fps, fps / target * 100.0]];
    if (ranFrames > 0) [lines addObject:[NSString stringWithFormat:@"EMU %.1f ms", busyMs / ranFrames]];
  }
  const double gpu = _presenter.gpuMilliseconds;
  if (gpu > 0) [lines addObject:[NSString stringWithFormat:@"GPU %.1f ms", gpu]];
  task_vm_info_data_t memory = {0};
  mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
  if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&memory, &count) == KERN_SUCCESS) {
    NSString *size = [NSByteCountFormatter stringFromByteCount:(long long)memory.phys_footprint
                                                    countStyle:NSByteCountFormatterCountStyleMemory];
    [lines addObject:[@"RAM " stringByAppendingString:size]];
  }
  const float battery = UIDevice.currentDevice.batteryLevel;
  if (battery >= 0) [lines addObject:[NSString stringWithFormat:@"BAT %.0f %%", battery * 100.0f]];
  [lines addObject:[@"THM " stringByAppendingString:LibretroThermalLabel(NSProcessInfo.processInfo.thermalState, [self uiLocale])]];
  [lines addObject:[@"JIT " stringByAppendingString:[self jitOverlayValue]]];
  _perfLines = [lines copy];
  return _perfLines;
}

- (double)sampledP99Ms {
  double sorted[120];
  os_unfair_lock_lock(&_perfRingLock);
  const NSUInteger n = _perfDeltaCount;
  if (n < 2u) {
    os_unfair_lock_unlock(&_perfRingLock);
    return -1.0;
  }
  const NSUInteger start = (_perfDeltaHead + 120u - n) % 120u;
  for (NSUInteger i = 0; i < n; ++i) {
    sorted[i] = _perfDeltaSamples[(start + i) % 120u];
  }
  os_unfair_lock_unlock(&_perfRingLock);
  for (NSUInteger i = 1; i < n; ++i) {
    const double key = sorted[i];
    NSInteger j = (NSInteger)i - 1;
    while (j >= 0 && sorted[j] > key) {
      sorted[j + 1] = sorted[j];
      j--;
    }
    sorted[j + 1] = key;
  }
  NSUInteger idx = (NSUInteger)ceil(0.99 * (double)n);
  if (idx > 0u) idx--;
  if (idx >= n) idx = n - 1u;
  return sorted[idx];
}

- (RBPerformanceHudSnapshot *)performanceSnapshot {
  static mach_timebase_info_data_t timebase;
  if (timebase.denom == 0) mach_timebase_info(&timebase);
  const uint64_t now = mach_absolute_time();
  const uint64_t frames = atomic_load(&_perfFrames);
  const uint64_t busy = atomic_load(&_perfBusyTicks);
  const uint64_t presented = _presenter.presentedDrawableCount;
  const uint64_t fiFrames = _presenter.fiEmittedFrameCount;
  const double seconds = (double)(now - _perfLastTime) * timebase.numer / timebase.denom / 1e9;
  const BOOL first = (_perfLastTime == 0);
  const uint64_t ranFrames = frames - _perfLastFrames;
  const uint64_t ranPresented = (presented >= _perfLastPresentedDrawables)
                                    ? (presented - _perfLastPresentedDrawables)
                                    : 0u;
  const uint64_t ranFi = (fiFrames >= _perfLastFiFrames) ? (fiFrames - _perfLastFiFrames) : 0u;
  const double busyMs = (double)(busy - _perfLastBusyTicks) * timebase.numer / timebase.denom / 1e6;
  _perfLastTime = now;
  _perfLastFrames = frames;
  _perfLastBusyTicks = busy;
  _perfLastPresentedDrawables = presented;
  _perfLastFiFrames = fiFrames;

  const BOOL fiActiveInWindow = (ranFi > 0u) || _presenter.frameInterpActive;
  RBPerformanceHudSnapshot *snap = [[RBPerformanceHudSnapshot alloc] init];
  snap.engineName = _host.libraryName.length > 0 ? _host.libraryName : (_configuration.coreId ?: @"Libretro");
  snap.localeIdentifier = [self uiLocale];
  if (!first) {
    const double fps = ranFrames / MAX(seconds, 0.001);
    const double presentedFps = (double)ranPresented / MAX(seconds, 0.001);
    const double target = _presenter.coreFPS > 1.0f ? _presenter.coreFPS : 60.0;
    snap.fps = fps;
    snap.targetFps = target;
    if (fiActiveInWindow && presentedFps > fps + 1.0) {
      snap.presentedFps = presentedFps;
    }
    snap.speedPercent = (fps / target) * 100.0;
    if (ranFrames > 0) {
      snap.frameMs = busyMs / (double)ranFrames;
    }
  }
  const double displayHz = _controller.observedDisplayRefreshHz;
  if (displayHz > 1.0) {
    snap.displayRefreshHz = displayHz;
  }
  const uint32_t fw = atomic_load(&_frameWidth);
  const uint32_t fh = atomic_load(&_frameHeight);
  const uint32_t mfxW = _presenter.metalFXOutputWidth;
  const uint32_t mfxH = _presenter.metalFXOutputHeight;
  NSMutableArray<NSString *> *badges = [NSMutableArray arrayWithCapacity:3];
  if (_presenter.hdrActive) [badges addObject:@"HDR"];
  if (_presenter.metalFXActive) [badges addObject:@"MFX"];
  if (fiActiveInWindow) [badges addObject:@"FI"];
  NSString *badgeSuffix = badges.count > 0 ? [@" " stringByAppendingString:[badges componentsJoinedByString:@" "]] : @"";
  if (fw > 0 && fh > 0) {
    if ([self isGbaMgbaSession] && mfxW > 0u && mfxH > 0u && (mfxW != fw || mfxH != fh)) {
      snap.resolutionText = [NSString stringWithFormat:@"%u×%u→%u×%u%@", fw, fh, mfxW, mfxH, badgeSuffix];
    } else {
      snap.resolutionText = [NSString stringWithFormat:@"%u×%u%@", fw, fh, badgeSuffix];
    }
  } else if (badges.count > 0) {
    snap.resolutionText = [badges componentsJoinedByString:@" "];
  }
  NSString *jitEngine = _host.jitReportedEngine ?: @"";
  NSString *jitLower = jitEngine.lowercaseString;
  if (_host.jitReportedActive) {
    if ([jitLower containsString:@"cir"] || [jitLower containsString:@"cached"]) {
      snap.cpuModeText = @"CIR";
    } else {
      snap.cpuModeText = @"JIT";
    }
  } else if ([jitLower containsString:@"cir"] || [jitLower containsString:@"cached"]) {
    snap.cpuModeText = @"CIR";
  } else if ([jitLower containsString:@"ir_interp"] || [jitLower isEqualToString:@"ir"]) {
    snap.cpuModeText = @"IR";
  } else if (jitEngine.length > 0) {
    snap.cpuModeText = @"INT";
  } else if (_host.jitCapable && _configuration.jitExpected) {
    snap.cpuModeText = @"JIT";
  } else {
    snap.cpuModeText = @"INT";
  }
  NSString *baseApi = (_vulkan != nil) ? @"VK" : ((_gl != nil) ? @"GL" : @"SW");
  snap.graphicsApiText = _presenter.metal4Active ? [baseApi stringByAppendingString:@"·M4"] : baseApi;
  const double gpu = _presenter.gpuMilliseconds;
  if (gpu > 0.0) {
    snap.gpuMs = gpu;
    const double effGpu = _presenter.gpuEffectiveMaxClockMilliseconds;
    if (effGpu > 0.0) {
      snap.gpuEffectiveMaxClockMs = effGpu;
    }
  }
  snap.p99Ms = [self sampledP99Ms];
  snap.thermalState = (NSInteger)NSProcessInfo.processInfo.thermalState;
  return snap;
}

/// The CPU engine for the overlay: what the core reported, else what the
/// host granted it ("granted": the core received the JIT capability but did
/// not report its engine; "off": no JIT capability).
- (NSString *)jitOverlayValue {
  NSString *engine = _host.jitReportedEngine;
  if (engine.length > 0) return engine;
  return _host.jitCapable ? @"granted" : @"off";
}

/// The JIT status shown when the game starts (translated label, then the
/// core and its engine as technical identifiers). The core's own report
/// decides "active" or "inactive" (docs/PROJECT_RULES.md: arena, helper and
/// actual JIT execution are separate facts); without a report, the
/// capability the host gave it.
- (NSString *)jitStatusText {
  NSString *engine = _host.jitReportedEngine;
  NSString *core = _host.libraryName.length > 0 ? _host.libraryName : (_configuration.coreId ?: @"");
  if (_configuration.jitExpected && !_host.jitCapable) return [self text:@"jitInterpreterNotice"];
  if (engine.length > 0) {
    NSString *label = [self text:_host.jitReportedActive ? @"jitStatusActive" : @"jitStatusInactive"];
    return [NSString stringWithFormat:@"%@ · %@ (%@)", label, core, engine];
  }
  return [NSString stringWithFormat:@"%@ · %@", [self text:_host.jitCapable ? @"jitStatusGranted" : @"jitStatusNone"],
                                    core];
}

- (void)startFromViewController:(UIViewController *)presenter
                     completion:(void (^)(NSDictionary<NSString *, id> *result))completion {
  NSAssert(NSThread.isMainThread, @"Session presentation must run on main");
  if (_launchAccepted) {
    if (completion) completion(@{@"success":@NO, @"code":@"LIBRETRO_SESSION_ACTIVE", @"message":@""});
    return;
  }
  _launchAccepted = YES;
  _startCompletion = [completion copy];
  NSString *documents = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory
      inDomains:NSUserDomainMask].firstObject.path;
  NSString *crashDirectory = [documents stringByAppendingPathComponent:@"Diagnostics/System/Libretro"];
  _journal = [LibretroSessionJournal journalInDirectory:_configuration.logsDirectory ?: @""
                                      crashDirectory:crashDirectory ?: @""];
  [_journal note:[NSString stringWithFormat:@"launch: \"%@\" (%@) with %@, console %@, locale %@",
                                            _configuration.gameTitle ?: @"",
                                            _configuration.contentPath.lastPathComponent ?: @"",
                                            _configuration.corePath.lastPathComponent ?: @"",
                                            _configuration.console ?: @"", _configuration.uiLocale ?: @""]];
  [_journal note:[NSString stringWithFormat:@"session=%p created os=%@ physical-memory=%llu simulator=%d",
    self, NSProcessInfo.processInfo.operatingSystemVersionString,
    NSProcessInfo.processInfo.physicalMemory, TARGET_OS_SIMULATOR]];
  [self systemDiagnostic:[NSNotification notificationWithName:@"session-start" object:nil]];
  for (NSString *name in @[NSProcessInfoThermalStateDidChangeNotification, NSProcessInfoPowerStateDidChangeNotification]) {
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(metalFXConditionsChanged:)
                                               name:name
                                             object:nil];
  }
  for (NSString *name in @[UIApplicationDidReceiveMemoryWarningNotification,
      UIApplicationWillResignActiveNotification, UIApplicationDidEnterBackgroundNotification,
      UIApplicationDidBecomeActiveNotification, UIApplicationWillTerminateNotification,
      NSProcessInfoThermalStateDidChangeNotification]) {
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(systemDiagnostic:) name:name object:nil];
  }
  [NSNotificationCenter.defaultCenter addObserver:self
                                         selector:@selector(displayMetricsDidChange:)
                                             name:UIScreenBrightnessDidChangeNotification
                                           object:nil];
  [self prepareFrontend];
  _shaderRecovery = [[LibretroShaderRecovery alloc] initWithDirectory:_configuration.frontendDirectory ?: @""];
  NSString *cacheDirectory =
      _configuration.cacheDirectory.length > 0 ? _configuration.cacheDirectory : NSTemporaryDirectory();
  _controller = [[LibretroGameViewController alloc] initWithInput:_input cacheDirectory:cacheDirectory];
  _controller.title = _configuration.gameTitle;
  _controller.menuAccessibilityLabel = [self text:@"menu"];
  _controller.uiLocale = [self uiLocale];
  _controller.touchControlsEnabled = _touchControls;
  _controller.touchDiagnosticsEnabled = _touchDiagnostics;
  _controller.allowedOrientations = [self gameOrientationMask];
  _controller.layoutSource = self;
  __weak LibretroSession *weakSelf = self;
  _controller.performanceSnapshotProvider = ^RBPerformanceHudSnapshot * _Nullable {
    LibretroSession *session = weakSelf;
    return session != nil ? [session performanceSnapshot] : nil;
  };
  _controller.performanceLinesProvider = ^NSArray<NSString *> * {
    LibretroSession *session = weakSelf;
    return session != nil ? [session performanceLines] : @[];
  };
  _controller.performanceAccessibilityLabel = [self text:@"performanceOverlay"];
  _controller.performanceHandler = ^{
    [weakSelf togglePerformanceOverlay];
  };
  [self setPerformanceOverlay:_performanceOverlay];
  _controller.netplayAccessibilityLabel = [self text:@"netplay"];
  _controller.netplayButtonHidden = _netplayButtonHidden;
  _controller.netplayActive = NO;
  _controller.netplayHandler = ^{
    [weakSelf openNetplaySheet];
  };
  _netplay.statusChangedHandler = ^(LibretroNetplayStatus *status) {
    LibretroSession *session = weakSelf;
    if (session == nil || session->_closing) return;
    BOOL active = (status.state == LibretroNetplayStateConnecting ||
                   status.state == LibretroNetplayStateHosting ||
                   status.state == LibretroNetplayStateConnected);
    session->_controller.netplayActive = active;
    session->_presenter.frameInterpBypassed = atomic_load(&session->_fastForward) || active;
    [session->_netplayMenu refreshVisiblePage];
  };
  _netplay.noticeHandler = ^(NSString *rawNotice) {
    LibretroSession *session = weakSelf;
    if (session == nil || session->_closing) return;
    NSString *formatted = [[session ensureNetplayMenu] formatEngineNotice:rawNotice];
    if (formatted.length > 0) [session showStatus:formatted];
  };
  _controller.menuHandler = ^{
    [weakSelf openMenu];
  };
  _controller.activeHandler = ^(BOOL active) {
    [weakSelf applicationActive:active];
  };
  _controller.screenMappingsProvider = ^NSArray<NSValue *> * {
    LibretroSession *session = weakSelf;
    return session != nil ? [session touchScreenMappings] : @[];
  };
  [_controller loadViewIfNeeded];
  LibretroSessionJournal *diagnosticJournal = _journal;
  _controller.skinRenderer.diagnosticHandler = ^(NSString *event) { [diagnosticJournal note:event]; };
  _metalLayer = _controller.metalLayer;
  _presenter = [[LibretroMetalPresenter alloc] initWithLayer:_metalLayer];
  if (_presenter == nil) {
    _controller = nil;
    [_journal finishWithOutcome:@"launch failed LIBRETRO_VIDEO_FAILED (no Metal presenter)"];
    [self finishStartWithResult:@{@"success" : @NO, @"code" : @"LIBRETRO_VIDEO_FAILED", @"message" : @"Metal"}];
    return;
  }
  _presenter.smooth = _smooth;
  // Unlock configurable MetalFX Spatial resolution up to full screen strictly
  // for GBA (mGBA); every other 2D and 3D core keeps LIBRETRO_METALFX_MAX_FACTOR (3x).
  _presenter.metalFXFullScreenResolution = [self isGbaMgbaSession];
  _presenter.diagnosticHandler = ^(NSString *event) { [diagnosticJournal note:event]; };
  _translationSession = [RBTranslationSessionHandle
      attachWithEngineId:@"libretro"
                  gameId:_configuration.gameKey.length > 0 ? _configuration.gameKey : _configuration.gameTitle
               gameTitle:_configuration.gameTitle
                  locale:[self uiLocale]
        overlayContainer:_controller.view
      renderViewProvider:nil
      screenDescriptorsProvider:nil];
  RBTranslationSessionHandle *translationHandle = _translationSession;
  _presenter.rawFrameTap = ^(id<MTLTexture> texture, unsigned frameW, unsigned frameH, BOOL flipped,
                             NSArray<NSValue *> *mappings) {
    if (![translationHandle wantsFrameNow]) return;
    double scaleX = (texture.width > 0 && frameW > 0 && frameW < texture.width)
                        ? ((double)frameW / (double)texture.width)
                        : 1.0;
    double scaleY = (texture.height > 0 && frameH > 0 && frameH < texture.height)
                        ? ((double)frameH / (double)texture.height)
                        : 1.0;
    NSMutableArray<RBTranslationScreenDescriptor *> *descriptors =
        [NSMutableArray arrayWithCapacity:MAX((NSUInteger)1, mappings.count)];
    NSInteger screenIdx = 0;
    for (NSValue *val in mappings) {
      LibretroScreenMapping m;
      [val getValue:&m];
      CGRect srcRect = CGRectMake(m.source.x * scaleX, m.source.y * scaleY,
                                  m.source.w * scaleX, m.source.h * scaleY);
      CGRect outRect = CGRectMake(m.output.x, m.output.y, m.output.w, m.output.h);
      [descriptors addObject:[RBTranslationScreenDescriptor screenWithIndex:screenIdx++
                                                                 sourceRect:srcRect
                                                                 outputRect:outRect
                                                              rotationSteps:(NSInteger)m.rotation]];
    }
    [translationHandle submitMetalTexture:texture
                        verticallyFlipped:flipped
                        screenDescriptors:descriptors];
  };
  [self syncPresenterDisplayMetrics];
  [self applyVideoSettings];
  [self updateMetalFXSuspension];
  [_journal note:[NSString stringWithFormat:@"[rb-metalfx] supported=%d enabled=%d suspended=%d full_res=%d core=%@",
    _presenter.metalFXSupported, _metalFX, _metalFXSuspended, _presenter.metalFXFullScreenResolution,
    _configuration.coreId ?: @""]];
  [_journal note:[NSString stringWithFormat:@"[rb-metal4] active=%d hdr=%d fi_mfx=%d fi_vt=%d core=%@ console=%@",
    _presenter.metal4Active, _presenter.hdrActive, _presenter.metalFXFrameInterpSupported,
    _presenter.videoToolboxFrameInterpSupported, _configuration.coreId ?: @"", _console ?: @""]];
  [_journal note:[NSString stringWithFormat:@"controller=%p renderer=%p presenter=%p layer=%p ready device=%@",
    _controller, _controller.skinRenderer, _presenter, _metalLayer, _presenter.device.name]];
  [self beginLiveTelemetrySession];
  void (^actions)(LibretroFrontendAction, BOOL) = ^(LibretroFrontendAction action, BOOL pressed) {
    [weakSelf performFrontendAction:action pressed:pressed];
  };
  _controller.overlay.actionHandler = actions;
  _input.actionHandler = actions;
  [_controller setLoading:YES];
  // The mask follows the skins chosen for this game (portrait only when the
  // chosen skin has no playable landscape layout) and is set BEFORE the
  // presentation, so a phone held sideways opens upright. Restored to the
  // app's orientations only in the dismissal completion.
  LibretroOrientationSetGameMask([self gameOrientationMask]);
  [presenter presentViewController:_controller
                          animated:NO
                        completion:^{
                          LibretroSession *session = weakSelf;
                          if (session == nil || session->_closing) return;
                          [session->_journal note:@"launch: game view presented, emulation thread starting"];
                          // The game view appeared: a connected TV takes the
                          // picture now, before the first frame is drawn.
                          [session attachExternalDisplay];
                          session->_thread = [[NSThread alloc] initWithTarget:session
                                                                     selector:@selector(threadMain)
                                                                       object:nil];
                          session->_thread.name = @"RewindBox libretro";
                          session->_thread.qualityOfService = NSQualityOfServiceUserInteractive;
                          session->_thread.stackSize = 16 * 1024 * 1024;
                          [session->_thread start];
                        }];
}

/// Console preferences: store, logical input map, default skin.
- (void)prepareFrontend {
  _console = [_configuration.console copy] ?: @"";
  _store = [LibretroFrontendStore storeWithDirectory:_configuration.frontendDirectory ?: @""];
  _inputMap = [LibretroInputMap mapForConsole:_console];
  _defaultSkin = [LibretroDefaultSkins skinForConsole:_console];
  _defaultSkin.name = [self text:@"skinDefaultName"];
  _currentSkin = _defaultSkin;
  [_input setInputMap:_inputMap gamepadRemap:[self gamepadRemap]];
}

- (void)finishStartWithResult:(NSDictionary<NSString *, id> *)result {
  void (^completion)(NSDictionary<NSString *, id> *) = _startCompletion;
  _startCompletion = nil;
  if (completion != nil) completion(result);
}

- (void)stopWithCompletion:(dispatch_block_t)completion {
  NSAssert(NSThread.isMainThread, @"Session stop must run on main");
  _closing = YES;
  [self stopStallWatch];
  [_controller stopInputPolling];
  if (completion != nil) [_stopCompletions addObject:[completion copy]];
  // The picture comes back to the iPhone before the core is asked to stop.
  [self detachExternalDisplayFrom:_controller];
  if (_thread == nil) {
    [self endLiveTelemetrySession];
    [self finishStop];
    return;
  }
  [_journal note:@"stop: requested by the user"];
  [_condition lock];
  _stopRequested = YES;
  [_condition signal];
  [_condition unlock];
}

- (void)finishStop {
  [RBVideoRecordingController.sharedController stopIfActiveForEngine:@"Libretro"];
  [self endLiveTelemetrySession];
  [self endAchievementSession];
  [NSNotificationCenter.defaultCenter removeObserver:self];
  _presenter.rawFrameTap = nil;
  [_translationSession invalidate];
  _translationSession = nil;
  _closing = YES;
  [self stopStallWatch];
  _thread = nil;
  // unloadCore retained the PSP ownership record outside the rolling log.
  if (_finalLog == nil) _finalLog = _host.recentLog;
  LibretroGameViewController *controller = _controller;
  _controller = nil;
  _menu = nil;
  _frontendMenu = nil;
  _netplayMenu = nil;
  _editingControls = NO;
  _input.actionHandler = nil;
  // A core that stopped by itself skipped stopWithCompletion: the Metal
  // view still returns to the game view before it is dismissed.
  [self detachExternalDisplayFrom:controller];
  [controller stopInputPolling];
  // Drain Metal 4/Metal 3 command buffers, residency sets, MetalFX queues and
  // dispatch semaphores while CAMetalLayer is still alive, before dismissal.
  [_presenter shutdown];
  _presenter = nil;
  _metalLayer = nil;
  NSArray<dispatch_block_t> *completions = [_stopCompletions copy];
  [_stopCompletions removeAllObjects];
  BOOL notify = _started;
  _started = NO;
  UIViewController *presenter = controller.presentingViewController;
  LibretroSessionJournal *journal = _journal;
  NSArray<NSString *> *finalLog = _finalLog ?: @[];
  [journal note:@"stop: dismissing the game view"];
  dispatch_block_t done = ^{
    LibretroRestoreAppOrientations(presenter);
    [journal note:@"stop: game view dismissed, returning to RewindBox"];
    [journal noteLines:finalLog title:@"core log"];
    [journal finishWithOutcome:@"closed"];
    // A stop during UIKit presentation revokes its deferred start as well.
    // Resolve the original caller once; it must not remain "launching".
    if (self->_startCompletion != nil) [self finishStartWithResult:
      @{@"success":@NO, @"code":@"LIBRETRO_CORE_STOPPED", @"message":@""}];
    for (dispatch_block_t completion in completions) completion();
    if (notify && self.endedHandler != nil) self.endedHandler();
  };
  if (presenter != nil) {
    [presenter dismissViewControllerAnimated:NO completion:done];
  } else {
    done();
  }
}

- (void)failStartWithResult:(NSDictionary<NSString *, id> *)result {
  [RBVideoRecordingController.sharedController stopIfActiveForEngine:@"Libretro"];
  [self endLiveTelemetrySession];
  [self endAchievementSession];
  [NSNotificationCenter.defaultCenter removeObserver:self];
  _presenter.rawFrameTap = nil;
  [_translationSession invalidate];
  _translationSession = nil;
  _closing = YES;
  [self stopStallWatch];
  _thread = nil;
  _finalLog = result[@"log"];
  LibretroGameViewController *controller = _controller;
  _controller = nil;
  _menu = nil;
  _frontendMenu = nil;
  _netplayMenu = nil;
  _editingControls = NO;
  _input.actionHandler = nil;
  [self detachExternalDisplayFrom:controller];
  [controller stopInputPolling];
  [_presenter shutdown];
  _presenter = nil;
  _metalLayer = nil;
  // A stop asked while the launch was failing is answered too.
  NSArray<dispatch_block_t> *completions = [_stopCompletions copy];
  [_stopCompletions removeAllObjects];
  UIViewController *presenter = controller.presentingViewController;
  LibretroSessionJournal *journal = _journal;
  NSString *code = [result[@"code"] isKindOfClass:NSString.class] ? result[@"code"] : @"";
  NSArray<NSString *> *finalLog = [_finalLog isKindOfClass:NSArray.class] ? _finalLog : @[];
  [journal note:[NSString stringWithFormat:@"launch failed %@: %@", code, result[@"message"] ?: @""]];
  dispatch_block_t done = ^{
    LibretroRestoreAppOrientations(presenter);
    [journal noteLines:finalLog title:@"core log"];
    [journal finishWithOutcome:[@"launch failed " stringByAppendingString:code]];
    [self finishStartWithResult:result];
    for (dispatch_block_t completion in completions) completion();
  };
  if (presenter != nil) {
    [presenter dismissViewControllerAnimated:NO completion:done];
  } else {
    done();
  }
}

#pragma mark - External display (main thread)

/// The Metal view goes to NeoStation's window on the TV when one is
/// connected (NeoExternalRenderHost); without a TV the coordinator only
/// remembers the host and moves the view when a screen comes.
- (void)attachExternalDisplay {
  LibretroGameViewController *controller = _controller;
  if (controller == nil) return;
  [NeoExternalDisplayCoordinator.shared attachRenderHost:controller];
}

/// The Metal view returns to index 0 of the game view with its iPhone frame
/// and scale, before the core or the presenter stops and before the game
/// view is dismissed. Harmless when the view never left or already came
/// back.
- (void)detachExternalDisplayFrom:(LibretroGameViewController *)controller {
  if (controller == nil) return;
  [NeoExternalDisplayCoordinator.shared detachRenderHost:controller];
}

- (NSString *)liveTelemetryJournalRelativePath {
  NSString *docs = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject.path;
  NSString *diag = [docs stringByAppendingPathComponent:@"Diagnostics"];
  NSString *logsDir = _configuration.logsDirectory ?: @"";
  if (logsDir.length > 0 && [logsDir hasPrefix:diag]) {
    NSString *rel = [[logsDir substringFromIndex:diag.length] stringByAppendingPathComponent:@"livedebug-telemetry.jsonl"];
    return [rel hasPrefix:@"/"] ? [rel substringFromIndex:1] : rel;
  }
  NSString *sys = _console.length > 0 ? _console : @"Libretro";
  return [NSString stringWithFormat:@"%@/Libretro/livedebug-telemetry.jsonl", sys];
}

- (NSString *)liveTelemetryBackendName {
  const BOOL m4 = _presenter.metal4Active;
  if (_vulkan != nil) return m4 ? @"vulkan_moltenvk_m4" : @"vulkan_moltenvk";
  if (_gl != nil) return m4 ? @"gles_metal4" : @"gles_metal";
  return m4 ? @"metal4_sw" : @"metal_sw";
}

- (void)beginLiveTelemetrySession {
  NSString *backend = [self liveTelemetryBackendName];
  NSString *titleId = _configuration.gameKey.length > 0 ? _configuration.gameKey
      : (_configuration.contentPath.lastPathComponent ?: @"unknown");
  NSString *caps = _vulkan != nil
      ? @"libretro_perf,libretro_bridge,metal_present,moltenvk,signpost"
      : @"libretro_perf,libretro_bridge,metal_present,signpost";
  uint64_t gen = RBLiveTelemetryBeginSession(
      @"libretro",
      backend,
      titleId,
      _configuration.gameTitle ?: _configuration.contentPath.lastPathComponent,
      [self liveTelemetryJournalRelativePath],
      caps);
  atomic_store(&_liveTelemetryGeneration, gen);
  _presenter.telemetryGeneration = 0;
  _liveTelemetryLastTicks = 0;
  _liveTelemetryLastFrames = 0;
  _liveTelemetryLastBusyTicks = 0;
  _liveTelemetryLastPresentedDrawables = 0;
  _liveTelemetryLastFiFrames = 0;
  _mvkPollCounter = 0;
}

- (void)endLiveTelemetrySession {
  uint64_t gen;
  @synchronized(self) {
    gen = atomic_exchange(&_liveTelemetryGeneration, 0);
    [_host rb_setLiveTelemetryActive:NO];
    _presenter.telemetryGeneration = 0;
    _lastMoltenVKStats = nil;
  }
  if (gen != 0) RBLiveTelemetryEndSession(gen);
}

- (void)sampleLiveTelemetryIfActive {
  const uint64_t gen = atomic_load(&_liveTelemetryGeneration);
  if (gen == 0 || !_loaded || _closing) return;
  if (!RBLiveTelemetryIsCaptureActive(@"libretro")) {
    if (_liveTelemetryLastTicks != 0) {
      [_host rb_setLiveTelemetryActive:NO];
      _presenter.telemetryGeneration = 0;
      _liveTelemetryLastTicks = 0;
    }
    return;
  }

  static mach_timebase_info_data_t tb;
  static dispatch_once_t tbOnce;
  dispatch_once(&tbOnce, ^{
    mach_timebase_info(&tb);
    if (tb.denom == 0) { tb.numer = 1; tb.denom = 1; }
  });
  const uint64_t now = mach_absolute_time();
  const uint64_t frames = atomic_load(&_perfFrames);
  const uint64_t busy = atomic_load(&_perfBusyTicks);
  const uint64_t presented = _presenter.presentedDrawableCount;
  const uint64_t fiFrames = _presenter.fiEmittedFrameCount;
  const uint64_t previousTicks = _liveTelemetryLastTicks;
  const uint64_t dFrames = frames >= _liveTelemetryLastFrames ? (frames - _liveTelemetryLastFrames) : frames;
  const uint64_t dBusy = busy >= _liveTelemetryLastBusyTicks ? (busy - _liveTelemetryLastBusyTicks) : busy;
  const uint64_t dPresented =
      presented >= _liveTelemetryLastPresentedDrawables ? (presented - _liveTelemetryLastPresentedDrawables) : 0u;
  const uint64_t dFi = fiFrames >= _liveTelemetryLastFiFrames ? (fiFrames - _liveTelemetryLastFiFrames) : 0u;
  _liveTelemetryLastTicks = now;
  _liveTelemetryLastFrames = frames;
  _liveTelemetryLastBusyTicks = busy;
  _liveTelemetryLastPresentedDrawables = presented;
  _liveTelemetryLastFiFrames = fiFrames;

  NSDictionary<NSString *, id> *hostSnap = nil;
  NSDictionary<NSString *, id> *mvkSnap = nil;
  NSNumber *audioOccupancy = nil;
  // The host registry contains core-owned pointers, invalid after unloadCore.
  @synchronized(self) {
    if (gen != atomic_load(&_liveTelemetryGeneration)) return;
    if (previousTicks == 0) {
      // Start each observed capture at a fresh baseline, never at game launch.
      [_host rb_setLiveTelemetryActive:YES];
      (void)[_host snapshotTelemetryAndResetDeltas];
      (void)RBLiveTelemetryDrainPresentationJSON(gen);
      _lastMoltenVKStats = nil;
      _presenter.telemetryGeneration = gen;
      return;
    }
    hostSnap = [_host snapshotTelemetryAndResetDeltas];
    if (_audio != nil) audioOccupancy = @(_audio.occupancyPercent);
    mvkSnap = _lastMoltenVKStats;
    _lastMoltenVKStats = nil;
  }

  const double sec = (double)(now - previousTicks) * tb.numer / tb.denom / 1e9;
  const double fps = sec > 0.05 ? ((double)dFrames / sec) : 0.0;
  const double presentedFps = sec > 0.05 ? ((double)dPresented / sec) : 0.0;
  const double busyMs = dFrames > 0 ? ((double)dBusy * tb.numer / tb.denom / 1e6 / (double)dFrames) : 0.0;
  const double displayHz = _controller.observedDisplayRefreshHz;
  const LibretroVideoSettings videoSettings = _presenter.videoSettings;
  NSMutableDictionary<NSString *, id> *payload = [NSMutableDictionary dictionaryWithDictionary:@{
    @"core_id": _configuration.coreId ?: @"",
    @"core_name": _host.libraryName ?: @"",
    @"core_version": _host.libraryVersion ?: @"",
    @"console": _console ?: @"",
    @"content_crc32": _contentCRC != 0 ? [NSString stringWithFormat:@"%08x", _contentCRC] : @"",
    @"target_fps": @(_presenter.coreFPS > 1.0f ? _presenter.coreFPS : 60.0),
    @"fps": @(round(fps * 100.0) / 100.0),
    @"presented_fps": @(round(presentedFps * 100.0) / 100.0),
    @"display_hz": @(round(displayHz * 100.0) / 100.0),
    @"emu_busy_ms": @(round(busyMs * 1000.0) / 1000.0),
    @"gpu_ms": @(round(_presenter.gpuMilliseconds * 1000.0) / 1000.0),
    @"metal4_active": @(_presenter.metal4Active),
    @"hdr_active": @(_presenter.hdrActive),
    @"edr_headroom": @(round((double)_presenter.currentEDRHeadroom * 1000.0) / 1000.0),
    @"upscale_mode": LibretroVideoUpscaleModeIdentifier(videoSettings.upscaleMode),
    @"metalfx_active": @(_presenter.metalFXActive),
    @"metalfx_out_width": @(_presenter.metalFXOutputWidth),
    @"metalfx_out_height": @(_presenter.metalFXOutputHeight),
    @"gba_render_scale": LibretroVideoGbaRenderScaleIdentifier(videoSettings.gbaRenderScale),
    @"color_profile": LibretroVideoColorProfileIdentifier(videoSettings.colorProfile),
    @"fi_mode": LibretroVideoFrameInterpModeIdentifier(videoSettings.frameInterpMode),
    @"fi_active": @((dFi > 0u) || _presenter.frameInterpActive),
    @"fi_emitted_frames": @(dFi),
    @"fi_status": _presenter.frameInterpStatus ?: @"off",
    @"thermal_state": @(NSProcessInfo.processInfo.thermalState),
    @"jit_engine": _host.jitReportedEngine ?: (_host.jitCapable ? @"granted" : @"off"),
    @"jit_active": @(_host.jitReportedActive),
    @"metric_source": hostSnap[@"metric_source"] ?: @"libretro_bridge",
    @"libretro_perf_available": hostSnap[@"perf_available"] ?: @NO,
    @"libretro_perf": hostSnap[@"perf_counters"] ?: @[],
    @"libretro_bridge": hostSnap[@"bridge"] ?: @{},
  }];
  if (audioOccupancy != nil) payload[@"audio_occupancy_pct"] = audioOccupancy;
  NSString *metalJson = RBLiveTelemetryDrainPresentationJSON(gen);
  if (metalJson.length > 0) {
    id metalObj = [NSJSONSerialization JSONObjectWithData:[metalJson dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if (metalObj) payload[@"metal_present"] = metalObj;
  }

  NSMutableArray<NSString *> *unavail = [NSMutableArray array];
  if (![hostSnap[@"perf_available"] boolValue]) [unavail addObject:@"libretro_perf"];
  if (_vulkan != nil) {
    if (mvkSnap != nil) {
      payload[@"moltenvk"] = mvkSnap;
      if (![mvkSnap[@"available"] boolValue]) [unavail addObject:@"moltenvk_perf"];
    } else {
      [unavail addObject:@"moltenvk_perf"];
    }
  } else {
    [unavail addObject:@"moltenvk"];
  }
  if (![NSJSONSerialization isValidJSONObject:payload]) return;
  NSData *jsonData = [NSJSONSerialization dataWithJSONObject:payload options:NSJSONWritingSortedKeys error:nil];
  NSString *jsonStr = jsonData ? [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding] : nil;
  if (jsonStr.length > 0) {
    RBLiveTelemetryEmitEvent(gen, @"telemetry_window", jsonStr, [unavail componentsJoinedByString:@","]);
  }
}

#pragma mark - Emulation thread

- (void)threadMain {
  NSDictionary<NSString *, id> *failure = nil;
  @autoreleasepool {
    failure = [self loadContent];
  }
  if (failure != nil) {
    // Journaled before the teardown, which runs the core's code once more.
    [_journal note:[NSString stringWithFormat:@"load: failed %@: %@", failure[@"code"] ?: @"",
                                              failure[@"message"] ?: @""]];
    @autoreleasepool {
      [self unloadCore];
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      [self failStartWithResult:failure];
    });
    return;
  }
  [_journal note:[NSString stringWithFormat:@"run: %@ %@ loaded, renderer %@", _host.libraryName ?: @"",
                                            _host.libraryVersion ?: @"", [self rendererName]]];
  atomic_store(&_emulationPort, pthread_mach_thread_np(pthread_self()));
  dispatch_async(dispatch_get_main_queue(), ^{
    [self->_controller setLoading:NO];
    [self startStallWatch];
  });
  [self runLoop];
  atomic_store(&_emulationPort, (mach_port_t)MACH_PORT_NULL);
  [_condition lock];
  BOOL coreStopped = _coreStopRequested && !_stopRequested;
  [_condition unlock];
  NSDictionary<NSString *, id> *startupFailure = nil;
  if (coreStopped) {
    [_journal note:[NSString stringWithFormat:@"run: the core requested shutdown after %lu frames",
                                              (unsigned long)_startupFrames]];
  }
  if (!_startupConfirmed) {
    if (coreStopped) {
      startupFailure = [self coreStoppedFailure];
    } else {
      // Left by the user before the end of the startup period: the game ran.
      [self confirmStartup];
    }
  }
  @autoreleasepool {
    [self unloadCore];
  }
  if (startupFailure != nil) {
    NSMutableDictionary<NSString *, id> *result = [startupFailure mutableCopy];
    result[@"log"] = _finalLog ?: @[];
    dispatch_async(dispatch_get_main_queue(), ^{
      [self failStartWithResult:result];
    });
    return;
  }
  dispatch_async(dispatch_get_main_queue(), ^{
    [self finishStop];
  });
}

/// Emulation thread, once the renderer is up: the renderer Beetle PSX HW
/// really obtained and its texture replacement, in the session journal (a
/// software fallback is recorded as such, never as HD textures).
- (void)noteTextureReplacement {
  if (![_configuration.coreId isEqualToString:@"mednafen_psx_hw"]) return;
  // What the core reads once its first frame applies the "save" texture root
  // (its "num hd textures" line counts the content folder it had before).
  NSString *name = _host.loadedContentPath.lastPathComponent.stringByDeletingPathExtension;
  if (name.length)
    self.beetleListedReplacements =
        [_host textureReplacementFilesInSaveFolder:[name stringByAppendingString:@"-texture-replacements"]];
  NSDictionary *status = [self beetleTextureStatus];
  [_journal note:[NSString stringWithFormat:@"hd-textures: core=beetle renderer=%@ replace=%@ recognized=%@ folder=%@",
                                            status[@"renderer"], [status[@"replace"] boolValue] ? @"on" : @"off",
                                            status[@"recognized"] ?: @"unreported", status[@"folder"] ?: @"-"]];
}

- (NSString *)rendererName {
  return _gl != nil ? @"gles" : (_vulkan != nil ? @"vulkan" : @"software");
}

/// Emulation thread. Tells Dart the launch succeeded: the core has run for
/// the startup period, or the user left the game before its end.
- (void)confirmStartup {
  if (_startupConfirmed) return;
  _startupConfirmed = YES;
  [_journal note:[NSString stringWithFormat:@"run: startup confirmed after %lu frames (%.1f s)",
                                            (unsigned long)_startupFrames, _startupSeconds]];
  // Beetle has listed its texture folder by now: what it recognised.
  [self noteTextureReplacement];
  NSDictionary<NSString *, id> *success = @{
    @"success" : @YES,
    @"code" : @"",
    @"libraryName" : _host.libraryName ?: @"",
    @"libraryVersion" : _host.libraryVersion ?: @"",
    @"hardwareRendering" : [self rendererName],
    @"jitCapable" : @(LibretroJitUsableByCores() || _host.jitCapable),
    @"jitInterface" : @(_host.jitCapable && !LibretroJitUsableByCores()),
  };
  [_journal note:[NSString stringWithFormat:@"jit: engine=%@ active=%d capable=%d expected=%d",
                                            _host.jitReportedEngine ?: @"unreported", _host.jitReportedActive,
                                            _host.jitCapable, _configuration.jitExpected]];
  // Shown after kJitStatusFrames already; here only when the game was left
  // before them (then not shown: the game is closing).
  [self showJitStatus];
  dispatch_async(dispatch_get_main_queue(), ^{
    self->_started = YES;
    [self finishStartWithResult:success];
  });
}

/// Emulation thread, once, as the game starts (kJitStatusFrames): the JIT
/// mode it runs with, kJitStatusSeconds on screen. What the core reported,
/// else the capability it was given (a core built for the JIT interface that
/// runs on its interpreter today keeps its LocalDevVPN notice).
- (void)showJitStatus {
  if (_jitStatusShown) return;
  _jitStatusShown = YES;
  NSString *status = [self jitStatusText];
  // A core without any JIT only says so briefly.
  const BOOL jitCore = _host.jitReportedEngine.length > 0 || _host.jitCapable || _configuration.jitExpected;
  const NSTimeInterval seconds = jitCore ? kJitStatusSeconds : 2.5;
  const unsigned long frames = (unsigned long)_startupFrames;
  [_journal note:[NSString stringWithFormat:@"jit: ready after %lu frames: %@", frames, status]];
  __weak LibretroSession *weakSelf = self;
  dispatch_async(dispatch_get_main_queue(), ^{
    LibretroSession *session = weakSelf;
    // Not while the game is closing (left before the status came).
    if (session == nil || session->_closing) return;
    [session queueJitStatus:status seconds:seconds];
  });
}

#pragma mark - JIT mode after the RetroAchievements launch status (main thread)

/// The JIT mode is ready. The RetroAchievements launch status (top centre
/// too) comes RBRAStatusInitialDelay (3 s) after the game view appears,
/// only for players who turned RetroAchievements on or asked for it: the
/// JIT mode waits for it at most kJitStatusAchievementWait seconds.
- (void)queueJitStatus:(NSString *)status seconds:(NSTimeInterval)seconds {
  _jitStatusText = [status copy];
  _jitStatusSeconds = seconds;
  const BOOL expected =
      [_achievementSession[@"enabled"] boolValue] || [_achievementSession[@"requested"] boolValue];
  _jitStatusWaitUntil = expected ? CACurrentMediaTime() + kJitStatusAchievementWait : 0;
  [self updateJitStatus];
}

/// A RetroAchievements toast of `duration` seconds was queued on the game
/// view: the toasts follow each other, each 1 to 8 s (AchievementToastPresenter).
- (void)noteAchievementToast:(NSTimeInterval)duration {
  const CFTimeInterval now = CACurrentMediaTime();
  _achievementStatusSeen = YES;
  _achievementToastsUntil = MAX(now, _achievementToastsUntil) + MIN(8.0, MAX(1.0, duration)) + 0.4;
  if (!_jitStatusDone && _jitStatusVisibleUntil > now) {
    // The toast takes the top centre: the JIT mode comes back after it.
    [_controller hideStatusIfShowing:_jitStatusText];
    _jitStatusVisibleUntil = 0;
  }
  [self updateJitStatus];
}

/// Shows the JIT mode once nothing it waits for remains, else checks again then.
- (void)updateJitStatus {
  if (_jitStatusText == nil || _jitStatusDone || _closing) return;
  const CFTimeInterval now = CACurrentMediaTime();
  if (_jitStatusVisibleUntil > now) return;
  CFTimeInterval at = _achievementToastsUntil;
  if (!_achievementStatusSeen) at = MAX(at, _jitStatusWaitUntil);
  if (at > now + 0.01) {
    [self checkJitStatusAt:at];
    return;
  }
  [_controller showStatus:_jitStatusText duration:_jitStatusSeconds];
  _jitStatusVisibleUntil = now + _jitStatusSeconds;
  [_journal note:[@"jit: shown: " stringByAppendingString:_jitStatusText]];
  [self checkJitStatusAt:_jitStatusVisibleUntil + 0.05];
}

- (void)checkJitStatusAt:(CFTimeInterval)when {
  const NSUInteger generation = ++_jitStatusGeneration;
  const double delay = MAX(0.0, when - CACurrentMediaTime());
  __weak LibretroSession *weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    LibretroSession *session = weakSelf;
    if (session == nil || generation != session->_jitStatusGeneration) return;
    if (session->_jitStatusVisibleUntil > 0 && CACurrentMediaTime() >= session->_jitStatusVisibleUntil - 0.01) {
      session->_jitStatusDone = YES;
      return;
    }
    [session updateJitStatus];
  });
}

/// Emulation thread, after each frame until PPSSPP's memory is set up (its
/// boot runs on a thread of its own): holds the rest of the reserved window
/// again and records the base PPSSPP took.
- (void)notePPSSPPMemory {
  size_t size = 0;
  void *ram = [_host memoryDataForIdentifier:RETRO_MEMORY_SYSTEM_RAM size:&size];
  uint64_t base = LibretroPPSSPPBaseFromSystemRAM(ram);
  // PPSSPP sets its base to each candidate while it probes: the same base
  // on two frames, with every view mapped there, is the one it kept.
  uint64_t previous = _ppssppCandidateBase;
  _ppssppCandidateBase = base;
  if (base == 0 || base != previous || !LibretroPPSSPPViewsMappedAt(base, size)) return;
  _ppssppMemorySettled = YES;
  LibretroPPSSPPMemorySettled(base);
  NSString *line = [NSString stringWithFormat:@"[HOST] PPSSPP memory base 0x%llx, %zu MiB of PSP RAM", base,
                                              size >> 20];
  NSString *report = LibretroPPSSPPReservationReport();
  [_host appendLog:line];
  [_host appendLog:report];
  [_ppssppMemoryLog addObjectsFromArray:@[line, report]];
  [_journal note:[NSString stringWithFormat:@"run: %@; %@", line, report]];
}

/// Emulation thread, after a frame of the startup period.
- (void)countStartupFrame:(uint64_t *)lastFrame {
  static mach_timebase_info_data_t timebase;
  if (timebase.denom == 0) mach_timebase_info(&timebase);
  uint64_t now = mach_absolute_time();
  if (*lastFrame != 0) {
    double seconds = (double)(now - *lastFrame) * timebase.numer / timebase.denom / 1e9;
    _startupSeconds += MIN(seconds, kStartupFrameCap);
  }
  *lastFrame = now;
  _startupFrames++;
  if (_host.shutdownRequested) return;
  if (_startupFrames == kJitStatusFrames) [self showJitStatus];
  if (_startupFrames >= kStartupFrames && _startupSeconds >= kStartupSeconds) [self confirmStartup];
}

/// LIBRETRO_CORE_STOPPED: the core asked to shut down (RETRO_ENVIRONMENT_SHUTDOWN)
/// before the startup period ended. The message quotes the core's last error
/// lines (PPSSPP logs why its boot failed); the log is added by the caller.
- (NSDictionary<NSString *, id> *)coreStoppedFailure {
  NSArray<NSString *> *errors = [_host recentErrors:kStartupErrorLines];
  NSString *detail = errors.count > 0
                         ? [errors componentsJoinedByString:@"\n"]
                         : [NSString stringWithFormat:@"%@ requested RETRO_ENVIRONMENT_SHUTDOWN after %lu frames",
                                                      _host.libraryName ?: @"the core",
                                                      (unsigned long)_startupFrames];
  return [self failureWithCode:@"LIBRETRO_CORE_STOPPED" detail:detail];
}

- (NSDictionary<NSString *, id> *)failureWithCode:(NSString *)code detail:(NSString *)detail {
  return @{
    @"success" : @NO,
    @"code" : code,
    @"message" : detail ?: @"",
    @"log" : _host.recentLog ?: @[],
  };
}

- (NSDictionary<NSString *, id> *)failureFromError:(NSError *)error {
  NSString *code = @"LIBRETRO_CORE_LOAD_FAILED";
  if ([error.domain isEqualToString:LibretroHostErrorDomain]) {
    switch ((LibretroHostError)error.code) {
      case LibretroHostErrorCoreMissing:
        code = @"LIBRETRO_CORE_MISSING";
        break;
      case LibretroHostErrorCoreIncompatible:
        code = @"LIBRETRO_CORE_INCOMPATIBLE";
        break;
      case LibretroHostErrorContentMissing:
        code = @"LIBRETRO_GAME_UNREADABLE";
        break;
      case LibretroHostErrorContentUnsupported:
        code = @"LIBRETRO_FORMAT_UNSUPPORTED";
        break;
      case LibretroHostErrorContentRejected:
        code = @"LIBRETRO_GAME_REJECTED";
        break;
      case LibretroHostErrorHardwareRenderUnavailable:
        code = @"LIBRETRO_HARDWARE_RENDER_FAILED";
        break;
      default:
        break;
    }
  }
  return [self failureWithCode:code detail:error.localizedDescription];
}

- (void)applyGeometry:(struct retro_game_geometry)geometry {
  float aspect = geometry.aspect_ratio;
  if (aspect <= 0 && geometry.base_height > 0) aspect = (float)geometry.base_width / (float)geometry.base_height;
  _presenter.aspectRatio = aspect;
  _vulkan.aspectRatio = aspect;
  [self pictureGeometryChanged];
}

/// Emulation thread: the core's aspect or rotation changed. The default
/// skin is laid out again on the main thread when the picture it was sized
/// for changed (coalesced: some cores send their geometry at every frame).
- (void)pictureGeometryChanged {
  if (atomic_exchange(&_pictureCheckPending, true)) return;
  __weak LibretroSession *weakSelf = self;
  dispatch_async(dispatch_get_main_queue(), ^{
    LibretroSession *session = weakSelf;
    if (session == nil) return;
    atomic_store(&session->_pictureCheckPending, false);
    if (session->_controller == nil) return;
    if (fabs([session pictureLayoutAspect] - session->_laidOutPictureAspect) < 1e-4) return;
    [session->_controller setNeedsSkinLayout];
  });
}

/// Quiet counterpart of the layout pass: does `skin` really give a layout in
/// `orientation` on this device (layout present, not refused, playable by
/// touch unless a controller or no touch is in use)?
- (BOOL)skin:(LibretroSkin *)skin usableInOrientation:(LibretroSkinOrientation)orientation iPad:(BOOL)iPad {
  if (skin == nil) return NO;
  NSString *prefix = [skin.installedIdentifier stringByAppendingString:@"|"];
  NSString *suffix = [@"|" stringByAppendingString:LibretroSkinOrientationName(orientation)];
  for (NSString *key in _failedSkinRepresentations) {
    if ([key hasPrefix:prefix] && [key hasSuffix:suffix]) return NO;
  }
  return LibretroSkinGivesLayout(skin, _skinReports[skin.installedIdentifier ?: @""], orientation, iPad,
                                 _touchControls && !_input.hasPhysicalController);
}

/// A controller the input polling will use (extended gamepad), already
/// before its first poll: the session opens in the right orientation.
static BOOL LibretroExtendedControllerConnected(void) {
  for (GCController *controller in GCController.controllers) {
    if (controller.extendedGamepad != nil) return YES;
  }
  return NO;
}

/// Orientations of the game on screen, from the skins the player CHOSE
/// (LibretroSelectedOrientationMask): only portrait chosen, portrait only; only
/// landscape chosen, landscape only; both or none, the usual rotation.
/// An orientation counts as chosen only when its skin is selected (game, else
/// console), loads, is not refused and gives a layout there. The legacy
/// Vulkan landscape exception wins. Main thread.
- (UIInterfaceOrientationMask)gameOrientationMask {
  if (_legacyLandscapeOnly) return UIInterfaceOrientationMaskLandscape;
  // No skin on screen (a controller drives the game, or touch controls off:
  // gameOnlyRepresentation...): the chosen skins' orientations no longer
  // apply, the game turns with the phone. The editor keeps its own lock.
  if (!_editingControls && (!_touchControls || _input.hasPhysicalController || LibretroExtendedControllerConnected())) {
    return UIInterfaceOrientationMaskAllButUpsideDown;
  }
  BOOL iPad = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad;
  __weak LibretroSession *weakSelf = self;
  return (UIInterfaceOrientationMask)LibretroSelectedOrientationMask(
      _store, _console, [self gameScopeKey],
      ^LibretroSkin *(NSString *identifier) {
        LibretroSession *session = weakSelf;
        if (session == nil || [session->_failedSkins containsObject:identifier]) return nil;
        return [session importedSkinWithIdentifier:identifier report:NO];
      },
      ^BOOL(LibretroSkin *skin, LibretroSkinOrientation orientation) {
        return [weakSelf skin:skin usableInOrientation:orientation iPad:iPad];
      });
}

/// The game view's controls were shown or hidden (controller connected or
/// gone, touch controls switch): the orientation lock follows. Main thread.
- (void)gameViewControlsHiddenDidChange:(BOOL)hidden {
  [self refreshOrientationLock];
}

/// Applies the mask after a skin change, a refused skin or a stop of the
/// legacy picture, with the game on screen. Main thread.
- (void)refreshOrientationLock {
  LibretroGameViewController *controller = _controller;
  if (controller == nil || _closing) return;
  UIInterfaceOrientationMask mask = [self gameOrientationMask];
  if (controller.allowedOrientations == mask && LibretroOrientationGameMask() == mask) return;
  LibretroOrientationSetGameMask(mask);
  controller.allowedOrientations = mask;
  UIViewController *root = controller.view.window.rootViewController;
  if (root != nil && root != controller) [root setNeedsUpdateOfSupportedInterfaceOrientations];
}

/// Main thread. The legacy Vulkan picture is aspect-fitted over the whole
/// view whatever the skin says: in portrait the default skin's opaque panel
/// would hide most of it, so the game stays in landscape, where the
/// controls are beside the picture (see adaptToLegacyPicture:viewSize:).
- (void)keepLandscapeForLegacyPicture {
  LibretroGameViewController *controller = _controller;
  if (controller == nil) return;
  UIInterfaceOrientationMask landscape = UIInterfaceOrientationMaskLandscape;
  _legacyLandscapeOnly = YES;
  // The app's own mask is landscape: the two always have orientations in common.
  LibretroOrientationSetGameMask(landscape);
  controller.allowedOrientations = landscape;
  UIViewController *root = controller.view.window.rootViewController;
  if (root != nil && root != controller) [root setNeedsUpdateOfSupportedInterfaceOrientations];
}

/// Beetle PSX HW in Vulkan scans its picture out as A1R5G5B5 while it
/// dithers (rhi_lib_vulkan.c: renderer_scanout_to_texture, and
/// renderer_scanout_vram_to_texture for its VRAM view) and uses the null
/// image it gets when the device cannot make one ("Format 8 is not supported
/// for usage flags!", then SIGSEGV). MoltenVK 1.2.8 gives that format colour
/// attachment, sampling and blit on iPhone GPUs (BGR5A1Unorm) and nothing in
/// a Simulator without Apple5. Without all three (the frontend blits it to
/// B8G8R8A8), dithering and the VRAM view are locked off for the session:
/// the core then scans out R8G8B8A8. Journaled either way.
- (NSDictionary<NSString *, NSString *> *)beetleVulkanFormatLocks {
  LibretroSessionConfiguration *configuration = _configuration;
  if (![configuration.coreId isEqualToString:@"mednafen_psx_hw"] ||
      configuration.preferredHardwareContext != RETRO_HW_CONTEXT_VULKAN) {
    return nil;
  }
  const uint32_t format = 8;  // VK_FORMAT_A1R5G5B5_UNORM_PACK16
  // VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT | COLOR_ATTACHMENT_BIT | BLIT_SRC_BIT
  const uint32_t required = 0x1 | 0x80 | 0x400;
  uint32_t features = 0;
  if (![LibretroVulkanRenderer optimalTilingFeatures:&features ofFormat:format]) {
    [_journal note:@"vulkan: A1R5G5B5 support unknown (no Vulkan instance); prepare decides"];
    return nil;
  }
  if ((features & required) == required) {
    [_journal note:[NSString stringWithFormat:@"vulkan: A1R5G5B5 features 0x%x: Beetle dithered scanout available", features]];
    return nil;
  }
  [_journal note:[NSString stringWithFormat:@"vulkan: A1R5G5B5 features 0x%x lack 0x%x (colour attachment, sampling, blit): "
                                             @"Beetle dithering and VRAM view locked off, 32-bit scanout",
                                             features, required & ~features]];
  return @{@"beetle_psx_hw_dither_mode" : @"disabled", @"beetle_psx_hw_display_vram" : @"disabled"};
}

- (NSDictionary<NSString *, id> *)loadContent {
  LibretroSessionConfiguration *configuration = _configuration;
  _host = [[LibretroCoreHost alloc] initWithCorePath:configuration.corePath
                                     systemDirectory:configuration.systemDirectory
                                       saveDirectory:configuration.saveDirectory
                                      stateDirectory:configuration.stateDirectory
                                    optionsDirectory:configuration.optionsDirectory
                                      cacheDirectory:configuration.cacheDirectory
                                            language:configuration.retroLanguage
                                          jitCapable:LibretroJitUsableByCores()];
  _host.delegate = self;
  _host.achievementsConsoleId = configuration.achievementsConsoleId;
  _host.hardcoreRestrictionsEnabled = [_achievementSession[@"enabled"] boolValue] &&
      [_achievementSession[@"supported"] boolValue] && [_achievementSession[@"hardcore"] boolValue] &&
      configuration.achievementsAllowed && configuration.achievementsConsoleId > 0;
  _host.hardcoreOptionAllowed = ^BOOL(NSString *library, unsigned consoleId, NSString *key, NSString *value) {
    return [LibretroAchievements isHardcoreOptionAllowedForLibrary:library consoleId:consoleId key:key value:value];
  };
  // Given to the option store before retro_set_environment and retro_init:
  // DeSmuME reads its options only in retro_init. Locked options (DS / 3DS
  // screen layout and pointer) win over everything and stay read-only.
  _host.initialOptionDefaults = configuration.optionDefaults.count > 0 ? configuration.optionDefaults : nil;
  _host.initialSessionOverrides =
      !LibretroJitUsableByCores() && configuration.noJitOverrides.count > 0 ? configuration.noJitOverrides : nil;
  NSDictionary<NSString *, NSString *> *lockedOptions = configuration.lockedOptions;
  NSDictionary<NSString *, NSString *> *formatLocks = [self beetleVulkanFormatLocks];
  if (formatLocks.count > 0) {
    NSMutableDictionary<NSString *, NSString *> *merged = [NSMutableDictionary dictionaryWithDictionary:lockedOptions ?: @{}];
    [merged addEntriesFromDictionary:formatLocks];
    lockedOptions = merged;
  }
  _host.lockedSessionOverrides = lockedOptions.count > 0 ? lockedOptions : nil;
  // Values kept for this game only (internal resolution), and the native
  // resolution by default once the core has declared its options.
  _host.optionsGameKey = configuration.gameKey.length > 0 ? configuration.gameKey : nil;
  __weak LibretroSession *weakSession = self;
  _host.optionsDeclared = ^(LibretroCoreOptions *options) {
    [weakSession applyNativeResolutionDefault:options];
  };
  // RewindBox's JIT interface (RewindBoxLibretroJit.h): the code arena the
  // libretro helper transaction prepared before this launch goes to a core
  // that exports its install function. That core may then generate code: its
  // no-JIT interpreter overrides give way to its JIT settings, if any. An
  // arena the core does not take is released at once; the answer then stays
  // the measured legacy one (LibretroJitUsableByCores).
  LibretroSessionJournal *jitJournal = _journal;
  NSDictionary<NSString *, NSString *> *jitOverrides = configuration.jitOverrides;
  const BOOL jitExpected = configuration.jitExpected;
  NSString *jitPreparation = configuration.jitPreparation ?: @"";
  __weak LibretroCoreHost *weakHost = _host;
  _host.libraryOpened = ^BOOL(void *library, BOOL legacyCapable) {
    NSString *reason = nil;
    if (LibretroJitInstallIntoLibraryWithReason(library, &reason)) {
      weakHost.initialSessionOverrides = jitOverrides.count > 0 ? jitOverrides : nil;
      [jitJournal note:[@"load: JIT interface 1 installed; " stringByAppendingString:LibretroJitArenaReport()]];
      return YES;
    }
    if (libretro_jit_arena_ready()) {
      [jitJournal note:[NSString stringWithFormat:@"load: JIT arena not taken by this core (%@), released; %@",
                                                  reason ?: @"", LibretroJitArenaReport()]];
      libretro_jit_arena_release();
    } else if (jitExpected) {
      // A core built with RewindBox's JIT interface starts on its interpreter: why, never silently. The
      // preparation ran (or stopped) before this launch on the Flutter side; its outcome comes with it.
      [jitJournal note:[NSString stringWithFormat:@"load: JIT interface not installed: %@; preparation: %@; %@",
                                                  reason ?: @"unknown",
                                                  jitPreparation.length > 0 ? jitPreparation : @"not reported",
                                                  LibretroJitArenaReport()]];
    }
    return legacyCapable;
  };
  LibretroRelieveHostMemory(_journal, @"before_core_load");
  NSError *error = nil;
  if (![_host loadCore:&error]) return [self failureFromError:error];
  [_journal noteLoadedImages];
  [_journal note:[NSString stringWithFormat:@"load: core %@ %@ initialised", _host.libraryName ?: @"",
                                            _host.libraryVersion ?: @""]];
  if ([_host.libraryName isEqualToString:@"PPSSPP"]) {
    // PPSSPP maps the PSP memory at fixed addresses between 4 and 6 GiB
    // while it boots. The plugin reserved a free span there after launch
    // (reserved now when that failed); its view ranges and arena slot are
    // released for this boot only, then reserved again.
    LibretroPPSSPPReserveWindow();
    BOOL managed = LibretroPPSSPPInstallMemoryCallbacks(configuration.corePath);
    if (!managed) LibretroPPSSPPReleaseViewsForBoot();
    NSString *memoryMode = managed ? @"[HOST] PPSSPP managed memory ABI 1; views remain reserved through boot"
                                   : @"[HOST] PPSSPP legacy memory probe";
    [_host appendLog:memoryMode];
    [_journal note:memoryMode];
    _ppssppMemoryLog = [NSMutableArray arrayWithObject:memoryMode];
    _ppssppViewsReleased = YES;
    _ppssppMemorySettled = NO;
    _ppssppCandidateBase = 0;
    for (NSString *report in @[ LibretroPPSSPPReservationReport(), LibretroPPSSPPAddressSpaceReport() ]) {
      [_host appendLog:report];
      [_journal note:report];
      [_ppssppMemoryLog addObject:report];
    }
  }
  if (![_host loadContentAtPath:configuration.contentPath error:&error]) return [self failureFromError:error];
  [_journal note:[NSString stringWithFormat:@"load: content accepted (%@)",
                                            _host.usesHardwareRendering ? @"hardware rendering" : @"software"]];
  _loadedRenderer = [self rendererName];
  [self noteInternalResolution];
  struct retro_system_av_info av = _host.avInfo;
  [self applyGeometry:av.geometry];
  _presenter.rotation = _host.rotation;
  _presenter.coreFPS = (float)(av.timing.fps > 1.0 ? av.timing.fps : 60.0);
  // Azahar's internal resolution is usually above the screen's: its minified
  // screens are averaged rather than decimated (the smoothing setting still
  // decides enlargements). DeSmuME likewise: at 2560x1920 a screen is drawn
  // 1.5 to 2 times smaller on the phone, and nearest sampling kept one of its
  // pixels out of two to four. Other cores keep their sampling.
  _presenter.linearMinification = [_configuration.coreId isEqualToString:@"azahar"] ||
                                  [_configuration.coreId isEqualToString:@"desmume"];
  BOOL shadersAvailable = YES;
  if (_host.usesHardwareRendering) {
    BOOL prepared = NO;
    if (_gl != nil) {
      prepared = [_gl prepareWithWidth:MAX(av.geometry.max_width, av.geometry.base_width)
                                height:MAX(av.geometry.max_height, av.geometry.base_height)
                                 error:&error];
    } else if (_vulkan != nil) {
      if (_negotiation != NULL) [_vulkan setNegotiationInterface:_negotiation];
      _vulkan.smooth = _smooth;
      _vulkan.aspectRatio = _presenter.aspectRatio;
      // Frames copied to host memory reach Metal like every other core.
      __weak LibretroMetalPresenter *weakPresenter = _presenter;
      _vulkan.frameHandler = ^(const void *pixels, unsigned width, unsigned height, size_t bytesPerRow,
                               MTLPixelFormat pixelFormat) {
        [weakPresenter presentPixels:pixels
                               width:width
                              height:height
                         bytesPerRow:bytesPerRow
                         pixelFormat:pixelFormat];
      };
      // Preferred: the read-back memory is copied to the texture on the GPU
      // (Azahar at 7x: 37.6 MB per frame never copied by the CPU).
      LibretroSessionJournal *handOffJournal = _journal;
      // Azahar: every change of path or size is noted (a resolution or
      // composition change falls back to the copy for a few frames), not only
      // the first frame of each path; the size is the frame's own, handed
      // off one frame after the core drew it.
      const BOOL azahar = [_configuration.coreId isEqualToString:@"azahar"];
      __block BOOL noted = NO;
      __block unsigned notedPath = 0;
      __block unsigned notedWidth = 0;
      __block unsigned notedHeight = 0;
      BOOL (^handOffChanged)(unsigned, unsigned, unsigned) = ^BOOL(unsigned path, unsigned width, unsigned height) {
        if (notedPath == path && notedWidth == width && notedHeight == height) return NO;
        notedPath = path;
        notedWidth = width;
        notedHeight = height;
        return YES;
      };
      _vulkan.bufferHandler = ^(id<MTLBuffer> buffer, unsigned width, unsigned height, size_t bytesPerRow,
                                MTLPixelFormat pixelFormat, dispatch_block_t released) {
        LibretroMetalPresenter *presenter = weakPresenter;
        if (presenter == nil) {
          released();
          return;
        }
        if (azahar ? handOffChanged(1, width, height) : !noted) {
          noted = YES;
          [handOffJournal note:[NSString stringWithFormat:@"vulkan: frames reach Metal by a GPU copy (%ux%u)", width,
                                                          height]];
        }
        [presenter presentBuffer:buffer
                           width:width
                          height:height
                     bytesPerRow:bytesPerRow
                     pixelFormat:pixelFormat
                      completion:released];
      };
      // Best: the core's own image, sampled where it is (Azahar keeps one per
      // frame, native/azahar): no copy at all, 76.8 MB per frame at 10x.
      __block BOOL notedDirect = NO;
      _vulkan.textureHandler = ^(id<MTLTexture> texture, unsigned width, unsigned height, dispatch_block_t released) {
        LibretroMetalPresenter *presenter = weakPresenter;
        if (presenter == nil) {
          released();
          return;
        }
        if (azahar ? handOffChanged(2, width, height) : !notedDirect) {
          notedDirect = YES;
          [handOffJournal note:[NSString stringWithFormat:@"vulkan: frames reach Metal directly, no copy (%ux%u)", width,
                                                          height]];
        }
        [presenter presentTexture:texture width:width height:height flipped:NO completion:released];
      };
      {
        // Every Vulkan core (Azahar first; Beetle PSX HW lends its frames
        // directly too, up to 10240x7680 at 16x). Waits of the emulation
        // thread on the GPU and on Metal after retro_run, beside the core's
        // own [rb-perf] line when it has one.
        _vulkan.diagnosticHandler = ^(NSString *line) {
          [handOffJournal note:line];
        };
        // The first frames (before the skin's layout gives the composition
        // scale, or before a core keeps one image per sync index) are copied
        // at full size; once frames are lent directly, the copy buffers and
        // the upload textures they grew are released (Beetle PSX HW at 16x:
        // 2 x 79 MB of buffers and 3 x 79 MB of textures at 320x240, four
        // times that at 640x480).
        _vulkan.copyResourcesIdleHandler = ^{
          LibretroMetalPresenter *presenter = weakPresenter;
          const NSUInteger released = presenter != nil ? [presenter releaseIdleUploadTextures] : 0;
          [handOffJournal note:[NSString stringWithFormat:@"vulkan: copy path idle, %.1f MB of upload textures released",
                                                          (double)released / 1e6]];
        };
      }
      prepared = [_vulkan prepare:&error];
      if (prepared && !_vulkan.handsOffFrames) {
        // Legacy presentation on the layer: no screens, format or shaders.
        _vulkan.frameHandler = nil;
        _vulkan.bufferHandler = nil;
        _vulkan.textureHandler = nil;
        _vulkan.diagnosticHandler = nil;
        _vulkan.copyResourcesIdleHandler = nil;
        shadersAvailable = NO;
        NSLog(@"[Libretro] Vulkan frames cannot reach Metal: legacy presentation without screens or shaders");
        __weak LibretroSession *weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
          LibretroSession *session = weakSelf;
          if (session == nil) return;
          session->_screensAndShadersAvailable = NO;
          [session keepLandscapeForLegacyPicture];
          [session->_controller setNeedsSkinLayout];
        });
      }
    }
    if (!prepared) return [self failureWithCode:@"LIBRETRO_HARDWARE_RENDER_FAILED" detail:error.localizedDescription];
    [_journal note:[NSString stringWithFormat:@"load: %@ context ready, context_reset called", [self rendererName]]];
    [_host hardwareContextReset];
    [self noteTextureReplacement];
  } else {
    [self noteTextureReplacement];
    [_journal note:@"video: initial black begin"];
    [_presenter presentBlack];
    [_journal note:@"video: initial black submitted"];
  }
  _audio = [[LibretroAudioOutput alloc] initWithInputRate:av.timing.sample_rate];
  NSError *audioError = nil;
  [_journal note:@"audio: start begin"];
  if (![_audio start:&audioError]) {
    NSLog(@"[Libretro] audio output unavailable: %@", audioError);
    _audio = nil;
  }
  [_journal note:[NSString stringWithFormat:@"audio: start end available=%d error=%@", _audio != nil, audioError]];
  [_journal note:@"services: cheats begin"];
  [self loadCheats];
  [_journal note:@"services: cheats scheduled"];
  [self refreshDiskSnapshot];
  [self registerAchievementStatusPresenter];
  if ([_achievementSession[@"enabled"] boolValue] && [_achievementSession[@"supported"] boolValue] &&
      configuration.achievementsAllowed && configuration.achievementsConsoleId > 0) {
    _achievements = [[LibretroAchievements alloc] initWithConsoleId:configuration.achievementsConsoleId
                                                            host:_host configuration:_achievementSession];
    __weak LibretroSession *weakSelf = self;
    _achievements.unlocked = ^(NSUInteger achievementID, NSString *title, NSString *description,
                               NSUInteger points) {
      LibretroSession *session = weakSelf;
      if (session == nil || session->_controller == nil ||
          ![session->_achievementSession[@"notifications"] boolValue]) return;
      __weak LibretroGameViewController *owner = session->_controller;
      [session->_journal note:[NSString stringWithFormat:@"retroachievements: unlock %lu presented",
                                                         (unsigned long)achievementID]];
      // Title, description and points in the app language of this launch.
      RBAchievementPresent(session->_controller, achievementID, title, description,
                           RBRAPointsText(session->_achievementSession, points), 4.0, 1, ^UIView* {
        UIViewController* controller = owner;
        NeoExternalDisplayCoordinator* display = NeoExternalDisplayCoordinator.shared;
        if (controller && display.renderHost.placeholderView == controller.view && !display.window.hidden &&
            display.renderHost.renderView.window == display.window && display.window != nil)
          return display.window.rootViewController.view;
        return controller.view;
      }, ^BOOL {
        LibretroSession *active = weakSelf;
        if (active == nil || owner == nil || active->_controller != owner ||
            atomic_load(&active->_achievementSessionEnded) ||
            ![active->_achievementSession[@"notifications"] boolValue]) return NO;
        [active->_condition lock];
        BOOL stopped = active->_stopRequested || active->_coreStopRequested;
        [active->_condition unlock];
        return !stopped;
      });
    };
    _achievements.progress = ^(NSUInteger achievementID, NSString *title, NSString *description,
                               NSString *measuredProgress) {
      LibretroSession *session = weakSelf;
      if (session == nil || session->_controller == nil ||
          ![session->_achievementSession[@"notifications"] boolValue]) return;
      __weak LibretroGameViewController *owner = session->_controller;
      RBAchievementPresent(session->_controller, achievementID, title, description,
                           measuredProgress ?: @"", 2.2, 2, ^UIView* {
        UIViewController* controller = owner;
        NeoExternalDisplayCoordinator* display = NeoExternalDisplayCoordinator.shared;
        if (controller && display.renderHost.placeholderView == controller.view && !display.window.hidden &&
            display.renderHost.renderView.window == display.window && display.window != nil)
          return display.window.rootViewController.view;
        return controller.view;
      }, ^BOOL {
        LibretroSession *active = weakSelf;
        if (active == nil || owner == nil || active->_controller != owner ||
            atomic_load(&active->_achievementSessionEnded) ||
            ![active->_achievementSession[@"notifications"] boolValue]) return NO;
        [active->_condition lock];
        BOOL stopped = active->_stopRequested || active->_coreStopRequested;
        [active->_condition unlock];
        return !stopped;
      });
    };
    _achievements.challenge = ^(NSUInteger achievementID, BOOL active, NSString *title,
                                NSString *description) {
      LibretroSession *session = weakSelf;
      if (session == nil || session->_controller == nil) return;
      if (active && ![session->_achievementSession[@"notifications"] boolValue]) return;
      __weak LibretroGameViewController *owner = session->_controller;
      RBAchievementChallenge(session->_controller, achievementID, active, title, description, ^UIView* {
        UIViewController* controller = owner;
        NeoExternalDisplayCoordinator* display = NeoExternalDisplayCoordinator.shared;
        if (controller && display.renderHost.placeholderView == controller.view && !display.window.hidden &&
            display.renderHost.renderView.window == display.window && display.window != nil)
          return display.window.rootViewController.view;
        return controller.view;
      }, ^BOOL {
        LibretroSession *current = weakSelf;
        if (current == nil || owner == nil || current->_controller != owner ||
            atomic_load(&current->_achievementSessionEnded) ||
            ![current->_achievementSession[@"notifications"] boolValue]) return NO;
        [current->_condition lock];
        BOOL stopped = current->_stopRequested || current->_coreStopRequested;
        [current->_condition unlock];
        return !stopped;
      });
    };
    [_achievements startWithContentPath:configuration.contentPath];
  } else {
    RBRAPublishSessionState(_achievementSession, @{@"active": @NO, @"gameLoaded": @NO,
        @"hardcoreActive": @NO, @"errorCode": [_achievementSession[@"enabled"] boolValue] ? @"RA_UNSUPPORTED" : @""});
  }
  _loaded = YES;
  // Compute ROM CRC32 (capped at 64 MiB so large optical discs don't delay
  // startup) and start Netplay automatically if requested from Flutter.
  NSString *crcPath = _host.loadedContentPath.length > 0 ? _host.loadedContentPath : configuration.contentPath;
  _contentCRC = LibretroNetplayComputeFileCRC32(crcPath.fileSystemRepresentation, 64u * 1024u * 1024u);
  const uint64_t tGen = atomic_load(&_liveTelemetryGeneration);
  if (tGen != 0) {
    NSString *updatedBackend = [self liveTelemetryBackendName];
    NSString *resolvedId = _configuration.gameKey.length > 0
        ? _configuration.gameKey
        : (_contentCRC != 0 ? [NSString stringWithFormat:@"%@:%08x", _configuration.coreId ?: @"libretro", _contentCRC]
                            : _configuration.contentPath.lastPathComponent);
    RBLiveTelemetryUpdateContext(tGen, updatedBackend, resolvedId, _configuration.gameTitle,
                                 _vulkan != nil ? @"libretro_perf,libretro_bridge,metal_present,moltenvk,signpost"
                                                : @"libretro_perf,libretro_bridge,metal_present,signpost");
  }
  if (configuration.netplayConfig.count > 0) {
    LibretroNetplayConfig *np = [LibretroNetplayConfig configFromDictionary:configuration.netplayConfig];
    if (np.role != LibretroNetplayRoleInactive) {
      np.coreId = configuration.coreId ?: @"";
      np.coreName = _host.libraryName ?: @"";
      np.coreVersion = _host.libraryVersion ?: @"";
      np.gameName = configuration.gameTitle ?: @"";
      np.contentCRC = _contentCRC;
      [_journal note:[NSString stringWithFormat:@"netplay: auto-starting role=%ld host=%@:%u relay=%d",
                                                (long)np.role, np.hostAddress ?: @"", (unsigned)np.port, np.useRelay]];
      [_netplay startWithConfig:np];
    }
  }
  // Stored slang activation runs on the main queue and refuses an unloaded
  // session. Publish readiness before scheduling it, after all load work.
  if (shadersAvailable) [self applyStoredShader];
  return nil;
}

- (void)runLoop {
  static mach_timebase_info_data_t timebase;
  if (timebase.denom == 0) mach_timebase_info(&timebase);
  uint64_t next = mach_absolute_time();
  // Previous frame of the startup period; 0 after a pause.
  uint64_t lastStartupFrame = 0;
  uint64_t prevPerfFrameStart = 0;
  while (YES) {
    @autoreleasepool {
      [_condition lock];
      while ((_menuPaused || _backgroundPaused) && !_stopRequested && !_coreStopRequested && _commands.count == 0) {
        [_achievements idle];
        BOOL netplayActive = [_netplay isActive];
        if (netplayActive) [_netplay pollWhilePaused];
        [_condition waitUntilDate:[NSDate dateWithTimeIntervalSinceNow:netplayActive ? 0.05 : 0.5]];
      }
      NSArray<dispatch_block_t> *commands = [_commands copy];
      [_commands removeAllObjects];
      BOOL stop = _stopRequested || _coreStopRequested || _host.shutdownRequested;
      BOOL paused = _menuPaused || _backgroundPaused;
      [_condition unlock];
      for (dispatch_block_t command in commands) command();
      if (stop) break;
      if (paused) {
        next = mach_absolute_time();
        lastStartupFrame = 0;
        prevPerfFrameStart = 0;
        continue;
      }
      BOOL netplayActive = [_netplay isActive];
      if (netplayActive) {
        LibretroInputSnapshot localSnap;
        [_input snapshot:&localSnap frame:_host.frameSerial];
        if (![_netplay preFrameWithLocalInput:&localSnap]) {
          usleep(2000);
          next = mach_absolute_time();
          continue;
        }
      }
      uint64_t frameStart = mach_absolute_time();
      if (prevPerfFrameStart != 0 && frameStart > prevPerfFrameStart) {
        const double deltaMs = (double)(frameStart - prevPerfFrameStart) * timebase.numer / timebase.denom / 1e6;
        if (deltaMs > 0.0 && deltaMs < 5000.0) {
          os_unfair_lock_lock(&_perfRingLock);
          _perfDeltaSamples[_perfDeltaHead] = deltaMs;
          _perfDeltaHead = (_perfDeltaHead + 1u) % 120u;
          if (_perfDeltaCount < 120u) _perfDeltaCount++;
          os_unfair_lock_unlock(&_perfRingLock);
        }
      }
      prevPerfFrameStart = frameStart;
      [self runOneFrame];
      if (netplayActive) [_netplay postFrame];
      atomic_fetch_add(&_perfBusyTicks, mach_absolute_time() - frameStart);
      atomic_fetch_add(&_perfFrames, 1);
      if (_vulkan != nil && (++_mvkPollCounter % 60) == 0 && _presenter.telemetryGeneration != 0) {
        NSDictionary<NSString *, id> *mvk = [_vulkan snapshotMoltenVKPerformanceStats];
        @synchronized(self) {
          if (_presenter.telemetryGeneration != 0) _lastMoltenVKStats = mvk;
        }
      }
      if (_ppssppViewsReleased && !_ppssppMemorySettled) [self notePPSSPPMemory];
      if (!_startupConfirmed) [self countStartupFrame:&lastStartupFrame];
      double fps = _host.avInfo.timing.fps > 1.0 ? _host.avInfo.timing.fps : 60.0;
      bool fast = atomic_load(&_fastForward) && !netplayActive;
      _presenter.frameInterpBypassed = fast || netplayActive;
      double seconds = 1.0 / (fps * (fast ? 3.0 : 1.0));
      uint64_t period = (uint64_t)(seconds * 1e9 * timebase.denom / timebase.numer);
      next += period;
      uint64_t now = mach_absolute_time();
      if (next > now) {
        mach_wait_until(next);
      } else if (now - next > period * 4) {
        next = now;
      }
    }
  }
}

- (void)runOneFrame {
  BOOL gl = _gl != nil;
  if (gl) {
    dispatch_semaphore_wait(_glFrameSemaphore, DISPATCH_TIME_FOREVER);
    [_gl makeCurrent];
  }
  _hwFrameValid = NO;
  if (_vulkan != nil) [_vulkan beginFrame];
  [_host runFrame];
  if (_vulkan != nil) {
    [_vulkan endFrameWithWidth:_hwWidth height:_hwHeight valid:_hwFrameValid];
  } else if (gl) {
    if (_hwFrameValid) {
      id<MTLTexture> texture = [_gl finishFrame];
      dispatch_semaphore_t semaphore = _glFrameSemaphore;
      if (texture != nil) {
        [_presenter presentTexture:texture
                             width:_hwWidth
                            height:_hwHeight
                           flipped:_gl.bottomLeftOrigin
                        completion:^{
                          dispatch_semaphore_signal(semaphore);
                        }];
      } else {
        dispatch_semaphore_signal(semaphore);
      }
    } else {
      dispatch_semaphore_signal(_glFrameSemaphore);
    }
    if (_glNeedsResize) {
      _glNeedsResize = NO;
      struct retro_system_av_info av = _host.avInfo;
      // The presenter keeps the last texture for redraws: it is released, and
      // the GPU has finished with it, before the IOSurface is reallocated.
      dispatch_semaphore_wait(_glFrameSemaphore, DISPATCH_TIME_FOREVER);
      [_presenter invalidateLastFrame];
      [_gl prepareWithWidth:av.geometry.max_width height:av.geometry.max_height error:nil];
      dispatch_semaphore_signal(_glFrameSemaphore);
    }
  }
  [_achievements doFrame];
}

/// Emulation thread. RetroArch's order: context_destroy, then
/// retro_unload_game and retro_deinit with the GL context current or the
/// Vulkan device alive (the core frees its renderer there: Azahar destroys
/// its Vulkan objects through this device in retro_unload_game), then the
/// renderer is released. Releasing the device first made the core use a
/// destroyed VkDevice when a 3DS game was closed.
- (void)unloadCore {
  [self endLiveTelemetrySession];
  [_journal note:@"teardown: started"];
  [_netplay stop];
  dispatch_block_t cancelShader = nil;
  @synchronized(self) {
    // A compilation ending after normal teardown must never create another
    // pending activation or enqueue work into a stopped emulation loop.
    _shaderApplicationsStopped = YES;
    _shaderRequest++;
    cancelShader = _cancelShaderApplication;
    _cancelShaderApplication = nil;
    [_shaderRecovery finishSession];
  }
  if (cancelShader != nil) dispatch_async(dispatch_get_main_queue(), ^{
    self->_lastShaderFailureCode = @"SHADER_SUPERSEDED";
    cancelShader();
  });
  [_achievements shutdown];
  _achievements = nil;
  [self endAchievementSession];
  [_audio stop];
  _audio = nil;
  LibretroGLRenderer *gl = _gl;
  LibretroVulkanRenderer *vulkan = _vulkan;
  LibretroCoreHost *host = _host;
  LibretroMetalPresenter *presenter = _presenter;
  LibretroSessionJournal *journal = _journal;
  dispatch_semaphore_t semaphore = _glFrameSemaphore;
  __block BOOL glFrameHeld = NO;
  host.teardownObserver = ^(NSString *step, BOOL finished) {
    [journal note:[NSString stringWithFormat:@"teardown: %@ %@", step, finished ? @"returned" : @"called"]];
  };
  [host unloadWithContextDestroy:^{
    if (gl != nil) {
      // Waits for the frame the GPU may still read and drops the presenter's
      // reference; no frame is presented until the IOSurface is released.
      glFrameHeld =
          dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, (int64_t)NSEC_PER_SEC)) == 0;
      [presenter invalidateLastFrame];
      [gl makeCurrent];
    }
    if (vulkan != nil) {
      vulkan.frameHandler = nil;
      vulkan.bufferHandler = nil;
      vulkan.textureHandler = nil;
      vulkan.diagnosticHandler = nil;
      vulkan.copyResourcesIdleHandler = nil;
      [vulkan waitIdle];
      // The last frame may be the core's own image, about to be destroyed.
      [presenter invalidateLastFrame];
    }
    [journal note:@"teardown: context_destroy called"];
    [host hardwareContextDestroy];
    [journal note:@"teardown: context_destroy returned"];
  }
      contextRelease:^{
        [journal note:[NSString stringWithFormat:@"teardown: releasing the %@ renderer",
                                                 gl != nil ? @"OpenGL ES" : (vulkan != nil ? @"Vulkan" : @"software")]];
        if (gl != nil) {
          [gl teardown];
          if (glFrameHeld) dispatch_semaphore_signal(semaphore);
        }
        if (vulkan != nil) [vulkan teardown];
        [journal note:@"teardown: renderer released"];
      }];
  host.teardownObserver = nil;
  // The core is closed: its code arena (if any) is released with it.
  LibretroJitArenaStats jitStats;
  libretro_jit_arena_stats(&jitStats);
  if (jitStats.state != LIBRETRO_JIT_ARENA_OFF) {
    [_journal note:[@"teardown: " stringByAppendingString:LibretroJitArenaReport()]];
    libretro_jit_arena_release();
  }
  if (_ppssppViewsReleased) {
    // PPSSPP unmapped its views and freed its arena in retro_unload_game.
    _ppssppViewsReleased = NO;
    _ppssppMemorySettled = NO;
    LibretroPPSSPPRestoreReservation();
    NSString *report = [NSString stringWithFormat:@"teardown: %@", LibretroPPSSPPReservationReport()];
    [journal note:report];
    [_ppssppMemoryLog addObject:report];
  }
  // Keep the memory evidence in app.log even if repeated core errors evict
  // boot diagnostics from the core's 200-line rolling buffer.
  _finalLog = _ppssppMemoryLog != nil ? [_ppssppMemoryLog arrayByAddingObjectsFromArray:_host.recentLog ?: @[]]
                                     : _host.recentLog;
  [LibretroSkinRenderer clearMemoryCache];
  LibretroRelieveHostMemory(journal, @"after_unload");
}

- (void)enqueue:(dispatch_block_t)command {
  [_condition lock];
  [_commands addObject:[command copy]];
  [_condition signal];
  [_condition unlock];
}

- (void)endAchievementSession {
  LibretroGameViewController *controller = _controller;
  if (controller != nil) RBAchievementClearChallenges(controller);
  if (!atomic_exchange(&_achievementSessionEnded, true)) RBRAEndSession(_achievementSession);
}

/// Display-only launch status for players who turned RetroAchievements on:
/// signed in, game recognized and tracking active, or the precise reason it is
/// not. The central hub derives it from the state this session publishes; the
/// toast stays on this game view and never survives the session.
- (void)registerAchievementStatusPresenter {
  __weak LibretroSession *weakSelf = self;
  __weak LibretroGameViewController *owner = _controller;
  RBRASetStatusPresenter(_achievementSession, ^(NSString *key, NSString *title, NSString *message,
                                                NSTimeInterval duration) {
    LibretroSession *session = weakSelf;
    LibretroGameViewController *controller = owner;
    if (session == nil || controller == nil || session->_controller != controller) return;
    [session->_journal note:[NSString stringWithFormat:@"retroachievements: status %@", key]];
    // The JIT mode shares the top centre: it comes after this toast.
    [session noteAchievementToast:duration];
    RBAchievementPresent(controller, 0, title, message, @"", duration, 3, ^UIView* {
      UIViewController* surfaceOwner = owner;
      NeoExternalDisplayCoordinator* display = NeoExternalDisplayCoordinator.shared;
      if (surfaceOwner && display.renderHost.placeholderView == surfaceOwner.view && !display.window.hidden &&
          display.renderHost.renderView.window == display.window && display.window != nil)
        return display.window.rootViewController.view;
      return surfaceOwner.view;
    }, ^BOOL {
      LibretroSession *active = weakSelf;
      if (active == nil || owner == nil || active->_controller != owner ||
          atomic_load(&active->_achievementSessionEnded)) return NO;
      [active->_condition lock];
      BOOL stopped = active->_stopRequested || active->_coreStopRequested;
      [active->_condition unlock];
      return !stopped;
    });
  });
}

- (NSString *)achievementNotice:(NSString *)key {
  NSString *language = [_achievementSession[@"language"] isKindOfClass:NSString.class]
      ? _achievementSession[@"language"] : (_configuration.uiLocale ?: @"en");
  return RBRALocalizedText(key, language);
}

#pragma mark - LibretroCoreHostDelegate (emulation thread)

- (void)coreHost:(LibretroCoreHost *)host
      videoFrame:(const void *)data
           width:(unsigned)width
          height:(unsigned)height
           pitch:(size_t)pitch {
  if (_netplay.isReplaying) return;
  if (data == RETRO_HW_FRAME_BUFFER_VALID) {
    _hwFrameValid = YES;
    _hwWidth = width;
    _hwHeight = height;
    [self noteFrameWidth:width height:height];
    return;
  }
  if (data == NULL || _gl != nil || _vulkan != nil) return;
  BOOL trace = _videoDiagnosticFrames++ < 3;
  if (trace) [_journal note:[NSString stringWithFormat:@"video: frame=%lu begin %ux%u pitch=%zu format=%u",
    (unsigned long)_videoDiagnosticFrames, width, height, pitch, host.pixelFormat]];
  [self noteFrameWidth:width height:height];
  [_presenter presentSoftwareFrame:data width:width height:height pitch:pitch format:host.pixelFormat];
  if (trace) [_journal note:[NSString stringWithFormat:@"video: frame=%lu submitted", (unsigned long)_videoDiagnosticFrames]];
}

/// GET_CURRENT_SOFTWARE_FRAMEBUFFER. RewindBox's DeSmuME (native/desmume)
/// writes both screens straight into the presenter's memory, which the GPU
/// copies into the frame's texture: no copy of 10 to 20 MB a frame on this
/// thread at high internal resolutions. Other cores keep their own buffers.
- (void *)coreHost:(LibretroCoreHost *)host
    softwareFramebufferWithWidth:(unsigned)width
                          height:(unsigned)height
                          format:(enum retro_pixel_format)format
                           pitch:(size_t *)pitch {
  if (!_offersSoftwareFramebuffer || _gl != nil || _vulkan != nil) return NULL;
  return [_presenter softwareFramebufferWithWidth:width height:height format:format pitch:pitch];
}

- (void)coreHost:(LibretroCoreHost *)host audioFrames:(const int16_t *)frames count:(size_t)count {
  if (atomic_load(&_fastForward) || _netplay.isReplaying) return;
  [_audio pushFrames:frames count:count];
}

- (void)coreHost:(LibretroCoreHost *)host fillInput:(LibretroInputSnapshot *)snapshot {
  if ([_netplay isActive]) {
    [_netplay fillInputSnapshot:snapshot];
    return;
  }
  [_input snapshot:snapshot frame:host.frameSerial];
}

#pragma mark - LibretroNetplayCoreAdapter (emulation thread)

- (nullable NSData *)netplaySerializeState {
  return [_host serializeState:nil];
}

- (BOOL)netplayUnserializeState:(NSData *)state {
  return [_host unserializeState:state error:nil];
}

- (nullable NSData *)netplayReadSaveRAM {
  size_t size = 0;
  void *ptr = [_host memoryDataForIdentifier:RETRO_MEMORY_SAVE_RAM size:&size];
  if (ptr == NULL || size == 0) return nil;
  return [NSData dataWithBytes:ptr length:size];
}

- (void)netplayWriteSaveRAM:(NSData *)sram {
  if (sram.length == 0) return;
  size_t size = 0;
  void *ptr = [_host memoryDataForIdentifier:RETRO_MEMORY_SAVE_RAM size:&size];
  if (ptr == NULL || size == 0) return;
  memcpy(ptr, sram.bytes, MIN(sram.length, size));
}

- (void)netplayRunReplayFrame {
  if (_gl != nil) {
    dispatch_semaphore_wait(_glFrameSemaphore, DISPATCH_TIME_FOREVER);
    [_gl makeCurrent];
    [_host runFrame];
    dispatch_semaphore_signal(_glFrameSemaphore);
  } else if (_vulkan != nil) {
    [_vulkan beginFrame];
    [_host runFrame];
    [_vulkan endFrameWithWidth:_hwWidth height:_hwHeight valid:NO];
  } else {
    [_host runFrame];
  }
}

- (void)netplayResetContent {
  [_host resetContent];
}

- (NSString *)netplayCoreName {
  return _host.libraryName ?: @"";
}

- (NSString *)netplayCoreVersion {
  return _host.libraryVersion ?: @"";
}

- (BOOL)coreHost:(LibretroCoreHost *)host prepareHardwareRender:(struct retro_hw_render_callback *)callback {
  if (callback->context_type == RETRO_HW_CONTEXT_VULKAN) {
    if (_metalLayer == nil) return NO;
    _vulkan = [LibretroVulkanRenderer rendererForCallback:callback layer:_metalLayer];
    if (_vulkan != nil && _negotiation != NULL) [_vulkan setNegotiationInterface:_negotiation];
    return _vulkan != nil;
  }
  NSError *error = nil;
  _gl = [LibretroGLRenderer rendererForCallback:callback device:_presenter.device error:&error];
  if (_gl == nil) {
    // Refused inside SET_HW_RENDER: the core can still fall back (PPSSPP
    // renders in software) or fail retro_load_game cleanly.
    NSString *line = [NSString stringWithFormat:@"[HOST] OpenGL ES context %u unavailable: %@", callback->context_type,
                                                error.localizedDescription ?: @"unknown"];
    [host appendLog:line];
    [_journal note:line];
  }
  return _gl != nil;
}

- (unsigned)preferredHardwareContextForCoreHost:(LibretroCoreHost *)host {
  unsigned preferred = _configuration.preferredHardwareContext;
  return preferred != RETRO_HW_CONTEXT_NONE ? preferred : RETRO_HW_CONTEXT_OPENGLES3;
}

- (const struct retro_hw_render_interface *)hardwareRenderInterfaceForCoreHost:(LibretroCoreHost *)host {
  return [_vulkan renderInterface];
}

- (BOOL)coreHost:(LibretroCoreHost *)host
    setNegotiationInterface:(const struct retro_hw_render_context_negotiation_interface *)negotiation {
  if (negotiation->interface_type != RETRO_HW_RENDER_CONTEXT_NEGOTIATION_INTERFACE_VULKAN) return NO;
  _negotiation = negotiation;
  if (_vulkan != nil) [_vulkan setNegotiationInterface:negotiation];
  return YES;
}

- (unsigned)coreHost:(LibretroCoreHost *)host
    negotiationVersionForType:(enum retro_hw_render_context_negotiation_interface_type)type {
  return [LibretroVulkanRenderer negotiationVersionForType:type];
}

- (unsigned)azaharCompositionScaleForCoreHost:(LibretroCoreHost *)host {
  // Emulation thread. No other core or legacy Vulkan presentation is affected.
  if (host != _host || ![_configuration.coreId isEqualToString:@"azahar"] ||
      _vulkan == nil || !_vulkan.handsOffFrames || _presenter == nil) return 0;
  return [_presenter azaharCompositionScale];
}

- (void)coreHost:(LibretroCoreHost *)host geometryChanged:(struct retro_game_geometry)geometry {
  [self applyGeometry:geometry];
}

- (void)coreHost:(LibretroCoreHost *)host timingChanged:(struct retro_system_av_info)avInfo {
  [self applyGeometry:avInfo.geometry];
  _presenter.coreFPS = (float)(avInfo.timing.fps > 1.0 ? avInfo.timing.fps : 60.0);
  [_audio setInputRate:avInfo.timing.sample_rate];
  if (_gl != nil) _glNeedsResize = YES;
}

- (void)coreHost:(LibretroCoreHost *)host rotationChanged:(unsigned)rotation {
  _presenter.rotation = rotation;
  [self pictureGeometryChanged];
}

- (void)coreHost:(LibretroCoreHost *)host message:(NSString *)message durationMilliseconds:(unsigned)duration {
  // Core messages are untranslated core text: kept in the diagnostics log only.
}

- (void)coreHostRequestedShutdown:(LibretroCoreHost *)host {
  // Kept apart from a user stop: during the startup period it is a failure.
  [_condition lock];
  _coreStopRequested = YES;
  [_condition signal];
  [_condition unlock];
}

- (unsigned)audioBufferOccupancyForCoreHost:(LibretroCoreHost *)host {
  return _audio != nil ? _audio.occupancyPercent : 50;
}

- (void)coreHost:(LibretroCoreHost *)host diagnosticLine:(NSString *)line {
  // At once in the session journal: a session the system ends (app closed from the switcher) still has its
  // timings; the whole core log follows only a stop from the menu.
  [_journal note:[@"core: " stringByAppendingString:line]];
}

#pragma mark - Pausing

- (void)applicationActive:(BOOL)active {
  [_condition lock];
  _backgroundPaused = !active;
  [_condition signal];
  [_condition unlock];
  if (!active && _loaded) {
    LibretroCoreHost *host = _host;
    [self enqueue:^{
      [host flushSaveRAM:nil];
    }];
  }
  if (active) [self requestRedraw];
}

- (void)setMenuPaused:(BOOL)paused {
  [_condition lock];
  _menuPaused = paused;
  [_condition signal];
  [_condition unlock];
  if (paused && _loaded) {
    LibretroCoreHost *host = _host;
    LibretroVulkanRenderer *vulkan = _vulkan;
    [self enqueue:^{
      // The newest Vulkan frame is the one kept on screen while paused.
      if (vulkan.handsOffFrames) [vulkan flushPendingFrame];
      [host flushSaveRAM:nil];
    }];
  }
}

#pragma mark - Redraws while paused

/// Coalesced redraw of the last frame (format, screens, shader or skin
/// changed while the game is paused). Main thread.
- (void)requestRedraw {
  if (!_loaded || !_screensAndShadersAvailable || _presenter == nil) return;
  if (atomic_exchange(&_redrawPending, true)) return;
  __weak LibretroSession *weakSelf = self;
  [self enqueue:^{
    LibretroSession *session = weakSelf;
    if (session == nil) return;
    atomic_store(&session->_redrawPending, false);
    [session redrawLastFrameIfPaused];
  }];
}

/// Emulation thread. A running game redraws at its next frame; Metal work
/// is never submitted while the application is inactive.
- (void)redrawLastFrameIfPaused {
  [_condition lock];
  BOOL redraw = _menuPaused && !_backgroundPaused && !_stopRequested;
  [_condition unlock];
  if (!redraw || !_loaded) return;
  if (_vulkan != nil) {
    if (!_vulkan.handsOffFrames) return;
    [_vulkan flushPendingFrame];
  }
  if (_gl != nil) {
    // The OpenGL frame is shared with the core: no core frame may render into
    // it while the presenter reads it.
    dispatch_semaphore_wait(_glFrameSemaphore, DISPATCH_TIME_FOREVER);
    dispatch_semaphore_t drawn = dispatch_semaphore_create(0);
    if ([_presenter representLastFrameWithCompletion:^{
          dispatch_semaphore_signal(drawn);
        }]) {
      dispatch_semaphore_wait(drawn, dispatch_time(DISPATCH_TIME_NOW, (int64_t)NSEC_PER_SEC));
    }
    dispatch_semaphore_signal(_glFrameSemaphore);
    return;
  }
  [_presenter representLastFrameWithCompletion:nil];
}

#pragma mark - Frontend settings

- (NSString *)gameScopeKey {
  return _configuration.gameKey.length > 0 ? _configuration.gameKey : nil;
}

/// Resolved value: game, else console, else nil (NeoStation default).
/// Thread-safe.
- (id)settingValue:(NSString *)key {
  return [_store valueForKey:key console:_console game:[self gameScopeKey] scope:NULL];
}

- (NSDictionary<NSString *, NSString *> *)gamepadRemap {
  NSString *game = [self gameScopeKey];
  NSDictionary *gameStored =
      game != nil ? SettingDictionary([_store storedValueForKey:LibretroSettingGamepad console:_console game:game])
                  : nil;
  NSDictionary *consoleStored =
      SettingDictionary([_store storedValueForKey:LibretroSettingGamepad console:_console game:nil]);
  NSString *path = _configuration.contentPath.length > 0 ? _configuration.contentPath : _host.loadedContentPath;
  return [LibretroControllerProfiles resolvedOverridesForGameStored:gameStored
                                                      consoleStored:consoleStored
                                                            console:_console ?: @""
                                                          gameTitle:_configuration.gameTitle
                                                        contentPath:path
                                                   usingGameDefault:NULL];
}

- (NSDictionary<NSString *, NSArray<NSString *> *> *)touchRemapForSkin:(LibretroSkin *)skin {
  NSString *skinId = skin.installedIdentifier;
  if (skinId.length == 0) return @{};
  NSDictionary *stored = SettingDictionary([self settingValue:LibretroSettingTouchRemapKey(skinId)]);
  NSMutableDictionary<NSString *, NSArray<NSString *> *> *remap = [NSMutableDictionary dictionary];
  for (id item in stored) {
    id inputs = stored[item];
    if (![item isKindOfClass:NSString.class] || ![inputs isKindOfClass:NSArray.class]) continue;
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (id input in (NSArray *)inputs) {
      if ([input isKindOfClass:NSString.class]) [names addObject:input];
    }
    remap[item] = names;
  }
  return remap;
}

- (NSDictionary<NSString *, NSDictionary *> *)layoutOverridesForSkin:(LibretroSkin *)skin
                                                         orientation:(LibretroSkinOrientation)orientation {
  NSString *skinId = skin.installedIdentifier;
  if (skinId.length == 0) return @{};
  NSString *key = LibretroSettingLayoutKey(skinId, LibretroSkinOrientationName(orientation));
  NSDictionary *stored = SettingDictionary([self settingValue:key]);
  NSMutableDictionary<NSString *, NSDictionary *> *overrides = [NSMutableDictionary dictionary];
  for (id item in stored) {
    id value = stored[item];
    if ([item isKindOfClass:NSString.class] && [value isKindOfClass:NSDictionary.class]) overrides[item] = value;
  }
  return overrides;
}

- (CGFloat)opacityForRepresentation:(LibretroSkinRepresentation *)representation {
  id stored = [self settingValue:LibretroSettingOpacity];
  if ([stored isKindOfClass:NSNumber.class]) {
    double opacity = [stored doubleValue];
    if (isfinite(opacity)) return MIN(MAX(opacity, kMinimumOpacity), 1.0);
  }
  return representation.generated ? kDefaultSkinOpacity : kImportedSkinOpacity;
}

- (BOOL)screensSwapped {
  id stored = [self settingValue:LibretroSettingScreensSwapped];
  return [stored isKindOfClass:NSNumber.class] && [stored boolValue];
}

- (NSDictionary *)consoleGeometryEntry {
  return SettingDictionary(_configuration.consoleGeometry[_console]);
}

- (NSDictionary<NSString *, NSArray<NSNumber *> *> *)consoleRegions {
  return SettingDictionary([self consoleGeometryEntry][@"regions"]);
}

/// Display aspect of the whole picture as the screen format shows it: the
/// fixed ratio chosen (4:3, 16:9, 16:10), else the core's after rotation
/// (Original, Stretch); 0 while the core has given none. The default
/// single-screen skins size their portrait game area with it, so a
/// vertical arcade game gets a tall area. Main thread.
- (double)displayedPictureAspect {
  switch (LibretroScreenFormatFromIdentifier(SettingString([self settingValue:LibretroSettingScreenFormat]))) {
    case LibretroScreenFormat4x3:
      return 4.0 / 3.0;
    case LibretroScreenFormat16x9:
      return 16.0 / 9.0;
    case LibretroScreenFormat16x10:
      return 16.0 / 10.0;
    case LibretroScreenFormatOriginal:
    case LibretroScreenFormatStretch:
      break;
  }
  LibretroMetalPresenter *presenter = _presenter;
  if (presenter == nil) return 0;
  return LibretroSourceAspect(presenter.aspectRatio, LibretroRectUnit, presenter.rotation);
}

/// The picture aspect a layout depends on: the core's own aspect for the
/// legacy Vulkan picture (fitted by the renderer, without format or
/// rotation), the displayed aspect for single-screen consoles, none for the
/// DS / 3DS screens (their shapes are fixed). Main thread.
- (double)pictureLayoutAspect {
  if (!_screensAndShadersAvailable) return _presenter != nil ? (double)_presenter.aspectRatio : 0;
  if ([LibretroDefaultSkins isDualScreenConsole:_console]) return 0;
  return [self displayedPictureAspect];
}

/// Console pixels of the whole core picture ({0, 0} when unknown, arcade).
- (LibretroSize)consoleNominalSize {
  NSArray *size = [self consoleGeometryEntry][@"size"];
  if (![size isKindOfClass:NSArray.class] || size.count < 2 || ![size[0] isKindOfClass:NSNumber.class] ||
      ![size[1] isKindOfClass:NSNumber.class]) {
    return (LibretroSize){0, 0};
  }
  double width = [size[0] doubleValue], height = [size[1] doubleValue];
  if (!isfinite(width) || !isfinite(height) || width <= 0 || height <= 0) return (LibretroSize){0, 0};
  return (LibretroSize){width, height};
}

#pragma mark - Skins

/// Imported skin `identifier` compatible with this console, parsed once per
/// session; nil when missing or unparsable (logged, and announced once
/// when `report`).
- (LibretroSkin *)importedSkinWithIdentifier:(NSString *)identifier report:(BOOL)report {
  if (!LibretroSkinIdentifierIsValid(identifier) || [identifier isEqualToString:LibretroDefaultSkinIdentifier]) {
    return nil;
  }
  LibretroSkin *cached = _skinCache[identifier];
  if (cached != nil) return cached;
  if (![_failedSkins containsObject:identifier]) {
    NSString *root = _configuration.skinsDirectory;
    NSString *code = nil;
    LibretroSkin *skin = nil;
    if (root.length > 0) {
      skin = [LibretroSkin skinWithDirectory:[root stringByAppendingPathComponent:identifier]
                             consoleGeometry:_configuration.consoleGeometry
                                   errorCode:&code];
    }
    if (skin != nil && [skin.consoles containsObject:_console]) {
      // The central iPhone filter: verdict per orientation, and an iPad
      // layout adapted to the iPhone when its controls stay large enough.
      LibretroSkinCompatibilityReport *verdict = [LibretroSkinCompatibility prepareSkin:skin console:_console];
      _skinReports[identifier] = verdict;
      [_journal note:[NSString stringWithFormat:@"skin %@: %@ (%@)", identifier,
                                                LibretroSkinCompatibilityStatusName(verdict.status),
                                                [verdict.reasons componentsJoinedByString:@", "]]];
      _skinCache[identifier] = skin;
      return skin;
    }
    NSLog(@"[Libretro] skin %@ not usable for %@: %@", identifier, _console, code ?: @"other console");
    [self noteSkin:identifier representation:nil event:@"fallback"
             issue:@{@"stage":@"parse", @"reason":code ?: @"console-mismatch-or-skin-directory-missing"}];
    [_failedSkins addObject:identifier];
  }
  if (report && !_skinFailureShown) {
    _skinFailureShown = YES;
    __weak LibretroSession *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
      LibretroSession *session = weakSelf;
      if (session == nil) return;
      [session showStatus:[session text:@"skinLoadFailed"]];
    });
  }
  return nil;
}

/// Skin chosen for an orientation (game, else console); the default skin
/// when none is chosen or the chosen one cannot be loaded.
- (LibretroSkin *)selectedSkinForOrientation:(LibretroSkinOrientation)orientation {
  _skinWaitingWithoutPrevious = NO;
  NSString *key =
      orientation == LibretroSkinOrientationPortrait ? LibretroSettingSkinPortrait : LibretroSettingSkinLandscape;
  NSString *identifier = SettingString([self settingValue:key]);
  if (identifier == nil || [identifier isEqualToString:LibretroDefaultSkinIdentifier]) return _defaultSkin;
  LibretroSkin *skin = [self importedSkinWithIdentifier:identifier report:YES];
  LibretroSkin *previous = _lastWorkingSkins[@(orientation)];
  LibretroSkinRepresentation *previousLayout = [previous representationForOrientation:orientation iPad:_iPad edgeToEdge:_safeInsets.bottom > 0];
  if (previous != nil && ([_failedSkins containsObject:previous.installedIdentifier] ||
      _failedSkinRepresentations[[self resourceKeyForSkin:previous representation:previousLayout]] != nil)) previous = nil;
  if (skin == nil) return previous ?: _defaultSkin;
  LibretroSkinRepresentation *representation = [skin representationForOrientation:orientation iPad:_iPad edgeToEdge:_safeInsets.bottom > 0];
  if (representation == nil) {
    [self noteSkin:identifier representation:nil event:@"fallback"
             issue:@{@"stage":@"resolve-layout", @"reason":@"orientation-unavailable", @"orientation":LibretroSkinOrientationName(orientation)}];
    return _defaultSkin;
  }
  NSString *resourceKey = [self resourceKeyForSkin:skin representation:representation];
  if (_failedSkinRepresentations[resourceKey] != nil) return previous ?: _defaultSkin;
  if ([_validatedSkinRepresentations containsObject:resourceKey]) return skin;
  _skinWaitingWithoutPrevious = previous == nil;
  if (![_validatingSkins containsObject:resourceKey]) {
    [_validatingSkins addObject:resourceKey];
    [self noteSkin:identifier representation:representation event:@"validating" issue:nil];
    __weak LibretroSession *weakSelf = self;
    [LibretroSkinRenderer validateResourcesForRepresentation:representation completion:^(NSDictionary *issue) {
      LibretroSession *session = weakSelf;
      if (session == nil || session->_closing || session->_skinCache[identifier] != skin) return;
      [session->_validatingSkins removeObject:resourceKey];
      if (issue == nil) {
        [session->_validatedSkinRepresentations addObject:resourceKey];
        [session->_validatedSkins addObject:identifier];
        [session noteSkin:identifier representation:representation event:@"validated" issue:nil];
      }
      else [session rejectSkin:skin representation:representation issue:issue];
      [session->_controller setNeedsSkinLayout];
    }];
  }
  // Never activate a partially decoded skin. Keep the previous controls while checking.
  return previous ?: _defaultSkin;
}

- (NSString *)resourceKeyForSkin:(LibretroSkin *)skin representation:(LibretroSkinRepresentation *)representation {
  return [NSString stringWithFormat:@"%@|%@|%@|%@", skin.installedIdentifier ?: @"", representation.device ?: @"",
    representation.displayType ?: @"", LibretroSkinOrientationName(representation.orientation)];
}

/// Structured, bounded diagnostics without changing any saved selection.
- (void)noteSkin:(NSString *)identifier representation:(LibretroSkinRepresentation *)representation
           event:(NSString *)event issue:(NSDictionary *)issue {
  NSString *settingKey = (representation ? representation.orientation : _currentOrientation) == LibretroSkinOrientationPortrait
    ? LibretroSettingSkinPortrait : LibretroSettingSkinLandscape;
  LibretroSettingScope scope = LibretroSettingScopeDefault;
  [_store valueForKey:settingKey console:_console game:[self gameScopeKey] scope:&scope];
  NSMutableDictionary *entry = [@{@"event":event, @"identifier":identifier ?: @"", @"console":_console ?: @"",
    @"orientation":LibretroSkinOrientationName(representation ? representation.orientation : _currentOrientation),
    @"device":representation.device ?: (_iPad ? @"ipad" : @"iphone"), @"display":representation.displayType ?: @"",
    @"scope":scope == LibretroSettingScopeGame ? @"game" : scope == LibretroSettingScopeConsole ? @"console" : @"default"} mutableCopy];
  NSString *metadataPath = [[_configuration.skinsDirectory stringByAppendingPathComponent:identifier ?: @""]
    stringByAppendingPathComponent:@"neostation-skin.json"];
  NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:metadataPath error:nil];
  if (attributes && [attributes fileSize] <= 1024u * 1024u) {
    NSData *data = [NSData dataWithContentsOfFile:metadataPath];
    NSDictionary *metadata = SettingDictionary(data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil);
    NSString *source = SettingString(metadata[@"source"]);
    if (source.length > 0) entry[@"source"] = [source substringToIndex:MIN(source.length, 2048u)];
  }
  if (issue) [entry addEntriesFromDictionary:issue];
  NSData *data = [NSJSONSerialization dataWithJSONObject:entry options:NSJSONWritingSortedKeys error:nil];
  NSString *line = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
  if (line == nil || [_skinDiagnosticEvents containsObject:line]) return;
  if (_skinDiagnosticEvents.count < 1024) [_skinDiagnosticEvents addObject:line];
  [_journal note:[@"skin-load " stringByAppendingString:line]];
}

- (void)rejectSkin:(LibretroSkin *)skin representation:(LibretroSkinRepresentation *)representation issue:(NSDictionary *)issue {
  NSString *identifier = skin.installedIdentifier;
  if (identifier.length == 0 || [identifier isEqualToString:LibretroDefaultSkinIdentifier]) return;
  NSString *key = [self resourceKeyForSkin:skin representation:representation];
  _failedSkinRepresentations[key] = issue;
  [_validatedSkinRepresentations removeObject:key];
  [_validatedSkins removeObject:identifier];
  [self noteSkin:identifier representation:representation event:@"refused" issue:issue];
  NSString *setting = representation.orientation == LibretroSkinOrientationPortrait ? LibretroSettingSkinPortrait : LibretroSettingSkinLandscape;
  // A completed old-orientation/old-selection load may be cached, never shown
  // as a failure of the currently selected controls.
  if (representation.orientation == _currentOrientation && [[self settingValue:setting] isEqual:identifier]) {
    LibretroSkin *fallback = _lastWorkingSkins[@(representation.orientation)];
    [self noteSkin:identifier representation:representation event:@"fallback"
             issue:@{@"stage":issue[@"stage"] ?: @"render", @"reason":issue[@"reason"] ?: @"resource-failure",
                     @"restoredIdentifier":fallback.installedIdentifier ?: LibretroDefaultSkinIdentifier}];
    [self showStatus:[self text:@"skinLoadFailed"]];
    _skinFailureShown = YES;
  }
  // A refused portrait-only skin leaves the default controls: no more lock.
  [self refreshOrientationLock];
  [_controller setNeedsSkinLayout];
}

/// NeoStation's skin generated for the view: DS / 3DS arrangement and
/// swap from the settings, screen regions from the core catalog, portrait
/// game area of single-screen consoles from the displayed picture aspect.
- (LibretroSkinRepresentation *)defaultRepresentationForOrientation:(LibretroSkinOrientation)orientation
                                                           viewSize:(LibretroSize)size
                                                         safeInsets:(LibretroInsets)insets
                                                               iPad:(BOOL)iPad {
  NSString *arrangement = nil;
  BOOL dual = [LibretroDefaultSkins isDualScreenConsole:_console];
  if (dual) {
    NSString *key = orientation == LibretroSkinOrientationPortrait ? LibretroSettingArrangementPortrait
                                                                    : LibretroSettingArrangementLandscape;
    NSString *stored = SettingString([self settingValue:key]);
    if (stored != nil &&
        [[LibretroDefaultSkins arrangementsForConsole:_console orientation:orientation] containsObject:stored]) {
      arrangement = stored;
    }
  }
  LibretroSkinRepresentation *representation =
      [LibretroDefaultSkins representationForConsole:_console
                                         orientation:orientation
                                            viewSize:size
                                          safeInsets:insets
                                                iPad:iPad
                                         arrangement:arrangement
                                             swapped:[self screensSwapped]
                                             regions:[self consoleRegions]
                                          coreAspect:dual ? 0 : [self displayedPictureAspect]];
  if (!_screensAndShadersAvailable) [self adaptToLegacyPicture:representation viewSize:size];
  return representation;
}

/// Legacy Vulkan presentation (frames cannot reach Metal): the renderer
/// draws the whole picture aspect-fitted over the full view, whatever the
/// skin says (LibretroVulkanRenderer). The default skin then shows one
/// "full" screen exactly there, which is the touch screen of the DS / 3DS
/// (as touchScreenMappings reports it), and no opaque panel that would hide
/// it. The game is also kept in landscape (keepLandscapeForLegacyPicture),
/// where the controls stand beside the picture.
- (void)adaptToLegacyPicture:(LibretroSkinRepresentation *)representation viewSize:(LibretroSize)size {
  double aspect = _presenter != nil ? (double)_presenter.aspectRatio : 0;
  LibretroRect picture = LibretroRectAspectFit(LibretroRectMake(0, 0, size.w, size.h), aspect);
  BOOL touch = _inputMap.hasTouchScreen;
  LibretroSkinScreen *screen = [LibretroSkinScreen new];
  screen.role = @"full";
  screen.source = LibretroRectUnit;
  screen.outputFrame = picture;
  screen.hasOutputFrame = YES;
  screen.touchScreen = touch;
  representation.screens = @[ screen ];
  NSMutableArray<LibretroSkinItem *> *items = [NSMutableArray array];
  for (LibretroSkinItem *item in representation.items) {
    if (item.kind != LibretroSkinItemKindTouchScreen) [items addObject:item];
  }
  if (touch) {
    LibretroSkinItem *touchItem = [LibretroSkinItem new];
    touchItem.identifier = @"touchScreen";
    touchItem.kind = LibretroSkinItemKindTouchScreen;
    touchItem.shape = LibretroSkinItemShapeNone;
    touchItem.inputs = @[ @"touchScreen" ];
    touchItem.frame = picture;
    touchItem.hitFrame = picture;
    touchItem.assetFrame = picture;
    touchItem.movable = NO;
    [items addObject:touchItem];
  }
  representation.items = items;
  representation.panelColor = 0;
  representation.panelFrame = LibretroRectMake(0, 0, 0, 0);
}

/// View size and safe insets for an orientation: the current ones, or
/// the rotated view with typical insets (previews of the other orientation).
- (void)viewSize:(LibretroSize *)size insets:(LibretroInsets *)insets forOrientation:(LibretroSkinOrientation)orientation {
  if (orientation == _currentOrientation) {
    *size = _viewSize;
    *insets = _safeInsets;
    return;
  }
  *size = (LibretroSize){_viewSize.h, _viewSize.w};
  LibretroInsets current = _safeInsets;
  BOOL notched = current.top + current.left + current.bottom + current.right > 0;
  if (_iPad || !notched) {
    *insets = current;
  } else if (orientation == LibretroSkinOrientationPortrait) {
    *insets = (LibretroInsets){MAX(current.left, current.right), 0, current.bottom > 0 ? 34 : 0, 0};
  } else {
    *insets = (LibretroInsets){0, current.top, current.bottom > 0 ? 21 : 0, current.top};
  }
}

#pragma mark - LibretroGameViewLayoutSource (main thread)

- (LibretroSkinRepresentation *)representationForOrientation:(LibretroSkinOrientation)orientation
                                                    viewSize:(LibretroSize)size
                                                  safeInsets:(LibretroInsets)insets
                                                        iPad:(BOOL)iPad {
  _currentOrientation = orientation;
  _viewSize = size;
  _safeInsets = insets;
  _iPad = iPad;
  _laidOutPictureAspect = [self pictureLayoutAspect];
  LibretroSkin *skin = [self selectedSkinForOrientation:orientation];
  LibretroSkinRepresentation *representation = nil;
  if (skin != _defaultSkin && ![self skinPlayable:skin orientation:orientation iPad:iPad]) {
    // Not playable by touch in this orientation (essential controls
    // missing, no touch control, no artwork): NeoStation's own controller
    // is used instead, unless a physical controller drives the game.
    skin = _defaultSkin;
  }
  if (skin != _defaultSkin) {
    // No orientation fallback inside a skin: the default skin is used for
    // an orientation the chosen skin lacks (the Skins page says so).
    representation = [skin representationForOrientation:orientation iPad:iPad edgeToEdge:insets.bottom > 0];
    if (representation == nil) skin = _defaultSkin;
  }
  if (representation == nil) {
    representation = [self defaultRepresentationForOrientation:orientation viewSize:size safeInsets:insets iPad:iPad];
    if (_skinWaitingWithoutPrevious) {
      // First launch has no known-good controller to keep on screen. Maintain
      // the picture layout, but do not flash standard controls or enable their
      // hit areas before the chosen custom layout's validation has answered.
      representation.items = @[];
      representation.panelColor = 0;
      representation.panelFrame = LibretroRectMake(0, 0, 0, 0);
    }
  }
  // Working layouts are recorded only after the renderer confirms readiness.
  _currentSkin = skin;
  _currentRepresentation = representation;
  return representation;
}

/// The game alone while the controls are hidden (LibretroGameViewController):
/// the selected skin stays the current one (menu, editor, readiness), only
/// its art and controls leave the screen.
- (LibretroSkinRepresentation *)gameOnlyRepresentationForOrientation:(LibretroSkinOrientation)orientation
                                                            viewSize:(LibretroSize)size
                                                          safeInsets:(LibretroInsets)insets
                                                                iPad:(BOOL)iPad {
  _currentOrientation = orientation;
  _viewSize = size;
  _safeInsets = insets;
  _iPad = iPad;
  _laidOutPictureAspect = [self pictureLayoutAspect];
  NSString *arrangement = nil;
  if ([LibretroDefaultSkins isDualScreenConsole:_console]) {
    NSString *key = orientation == LibretroSkinOrientationPortrait ? LibretroSettingArrangementPortrait
                                                                    : LibretroSettingArrangementLandscape;
    NSString *stored = SettingString([self settingValue:key]);
    if (stored != nil &&
        [[LibretroDefaultSkins arrangementsForConsole:_console orientation:orientation] containsObject:stored]) {
      arrangement = stored;
    }
  }
  LibretroSkinRepresentation *representation =
      [LibretroDefaultSkins gameOnlyRepresentationForConsole:_console
                                                 orientation:orientation
                                                    viewSize:size
                                                  safeInsets:insets
                                                        iPad:iPad
                                                 arrangement:arrangement
                                                     swapped:[self screensSwapped]
                                                     regions:[self consoleRegions]];
  if (!_screensAndShadersAvailable) [self adaptToLegacyPicture:representation viewSize:size];
  return representation;
}

/// NO when the chosen skin's iPhone layout for `orientation` exists but is
/// not playable by touch while touch controls are needed (announced once
/// per skin). iPad: the creator's layout is kept as before.
- (BOOL)skinPlayable:(LibretroSkin *)skin orientation:(LibretroSkinOrientation)orientation iPad:(BOOL)iPad {
  if (iPad) return YES;
  LibretroSkinCompatibilityReport *verdict = _skinReports[skin.installedIdentifier ?: @""];
  if (verdict == nil) return YES;
  NSString *state = verdict.orientations[LibretroSkinOrientationName(orientation)];
  if (![state isEqualToString:@"incompatible"]) return YES;
  if (!_touchControls || _input.hasPhysicalController) return YES;
  NSString *announced = [NSString stringWithFormat:@"%@.%@", skin.installedIdentifier, LibretroSkinOrientationName(orientation)];
  if (![_unplayableAnnounced containsObject:announced]) {
    [_unplayableAnnounced addObject:announced];
    [_journal note:[NSString stringWithFormat:@"skin %@ not playable by touch in %@: default skin used", skin.installedIdentifier,
                                              LibretroSkinOrientationName(orientation)]];
    __weak LibretroSession *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
      LibretroSession *session = weakSelf;
      if (session == nil) return;
      [session showStatus:[session text:@"skinNotPlayable"]];
    });
  }
  return NO;
}

- (NSDictionary<NSString *, NSDictionary *> *)layoutOverridesForRepresentation:
    (LibretroSkinRepresentation *)representation {
  LibretroSkin *skin = representation.generated ? _defaultSkin : (_currentSkin ?: _defaultSkin);
  return [self layoutOverridesForSkin:skin orientation:representation.orientation];
}

- (void)gameViewDidLayout:(LibretroSkinLayoutResult *)layout
           representation:(LibretroSkinRepresentation *)representation
                  screens:(NSArray<LibretroLaidOutScreen *> *)pictureScreens
             drawableSize:(CGSize)drawableSize
                   points:(CGSize)pointSize {
  LibretroScreenFormat format =
      LibretroScreenFormatFromIdentifier(SettingString([self settingValue:LibretroSettingScreenFormat]));
  LibretroSize nominal = [self consoleNominalSize];
  double width = pointSize.width > 0 ? pointSize.width : 1;
  double height = pointSize.height > 0 ? pointSize.height : 1;
  NSMutableArray<LibretroPresenterScreen *> *screens = [NSMutableArray array];
  // The picture's screens (the layout's own on the phone, placed in the
  // TV's surface on the external display) in the space of `pointSize`; the
  // overlay below keeps the iPhone layout.
  for (LibretroLaidOutScreen *screen in pictureScreens) {
    LibretroRect points = screen.container;
    LibretroRect container = LibretroRectMake(points.x / width, points.y / height, points.w / width, points.h / height);
    LibretroPresenterScreen *entry = [LibretroPresenterScreen screenWithSource:screen.source
                                                                      container:container
                                                                         format:format
                                                                    touchScreen:screen.touchScreen];
    // Console pixels of this screen for the shaders: DS 256x192 each, 3DS
    // top 400x240 and bottom 320x240, PSP 480x272 even when upscaled.
    if (nominal.w > 0 && nominal.h > 0) {
      entry.nominalSize = (LibretroSize){screen.source.w * nominal.w, screen.source.h * nominal.h};
    }
    [screens addObject:entry];
  }
  _presenterScreens = [screens copy];
  [_presenter setDrawableSize:drawableSize screens:_presenterScreens];
  [self syncPresenterDisplayMetrics];
  [_translationSession setNeedsLayoutUpdate];
  LibretroSkin *skin = representation.generated ? _defaultSkin : (_currentSkin ?: _defaultSkin);
  [_controller.overlay applyLayout:layout inputMap:_inputMap touchRemap:[self touchRemapForSkin:skin]];
  [_input setInputMap:_inputMap gamepadRemap:[self gamepadRemap]];
  _controller.controlsOpacity = [self opacityForRepresentation:representation];
  __weak LibretroSession *weakSession = self;
  NSString *renderedIdentifier = skin.installedIdentifier;
  _controller.skinRenderer.resourceLoadFailed = ^(LibretroSkinRepresentation *failed, NSDictionary *issue) {
    LibretroSession *session = weakSession;
    if (session == nil || session->_closing || session->_currentRepresentation != failed || session->_currentSkin != skin) return;
    [session rejectSkin:skin representation:failed issue:issue];
  };
  _controller.skinRenderer.representationReady = ^(LibretroSkinRepresentation *ready) {
    LibretroSession *session = weakSession;
    if (session == nil || session->_closing || session->_currentRepresentation != ready || session->_currentSkin != skin) return;
    NSString *key = ready.orientation == LibretroSkinOrientationPortrait ? LibretroSettingSkinPortrait : LibretroSettingSkinLandscape;
    NSString *selected = SettingString([session settingValue:key]) ?: LibretroDefaultSkinIdentifier;
    if (![selected isEqual:renderedIdentifier]) return;
    session->_lastWorkingSkins[@(ready.orientation)] = skin;
    session->_skinFailureShown = NO;
    [session noteSkin:renderedIdentifier representation:ready event:@"active" issue:nil];
    [session systemDiagnostic:[NSNotification notificationWithName:@"skin-active" object:nil]];
  };
  _controller.skinRenderer.pressureIntensity = LibretroSkinPressureIntensityFromIdentifier(
      [self settingValue:LibretroSettingPressureIntensity]);
  [self requestRedraw];
}

/// Touch-screen mappings of the last presented frame, normalized to the
/// drawable (LibretroGameViewController converts them to overlay points).
- (NSArray<NSValue *> *)touchScreenMappings {
  if (!_screensAndShadersAvailable) {
    // Legacy Vulkan presentation: the whole picture, aspect-fitted by the
    // renderer, is one touch screen for DS / 3DS.
    LibretroVulkanRenderer *vulkan = _vulkan;
    if (vulkan == nil || !_inputMap.hasTouchScreen) return @[];
    CGRect rect = vulkan.normalizedVideoRect;
    LibretroScreenMapping mapping;
    mapping.output = LibretroRectMake(rect.origin.x, rect.origin.y, rect.size.width, rect.size.height);
    mapping.source = LibretroRectUnit;
    mapping.rotation = 0;
    return @[ [NSValue valueWithBytes:&mapping objCType:@encode(LibretroScreenMapping)] ];
  }
  NSArray<NSValue *> *mappings = [_presenter screenMappings];
  NSArray<LibretroPresenterScreen *> *screens = _presenterScreens;
  // The last frame was drawn with an older layout: keep the previous mappings.
  if (mappings.count != screens.count) return _lastTouchMappings;
  NSMutableArray<NSValue *> *touch = [NSMutableArray array];
  for (NSUInteger index = 0; index < screens.count; index++) {
    if (screens[index].touchScreen) [touch addObject:mappings[index]];
  }
  _lastTouchMappings = [touch copy];
  return _lastTouchMappings;
}

#pragma mark - LibretroFrontendMenuHost (main thread)

- (NSString *)uiLocale {
  return _configuration.uiLocale.length > 0 ? _configuration.uiLocale : @"en";
}

- (NSString *)console {
  return _console ?: @"";
}

- (NSString *)consoleName {
  return _configuration.consoleName ?: @"";
}

- (NSString *)gameKey {
  return _configuration.gameKey ?: @"";
}

- (NSString *)gameTitle {
  return _configuration.gameTitle ?: @"";
}

- (NSString *)contentPath {
  return _configuration.contentPath.length > 0 ? _configuration.contentPath : (_host.loadedContentPath ?: @"");
}

- (LibretroFrontendStore *)frontendStore {
  return _store;
}

- (LibretroInputMap *)inputMap {
  return _inputMap;
}

- (NSArray<LibretroSkin *> *)availableSkins {
  if (_availableSkins != nil) return _availableSkins;
  NSMutableArray<LibretroSkin *> *imported = [NSMutableArray array];
  NSString *root = _configuration.skinsDirectory;
  NSArray<NSString *> *entries =
      root.length > 0 ? [NSFileManager.defaultManager contentsOfDirectoryAtPath:root error:nil] : nil;
  for (NSString *entry in entries) {
    if (!LibretroSkinIdentifierIsValid(entry) || [entry isEqualToString:LibretroDefaultSkinIdentifier]) continue;
    // neostation-skin.json (written by Dart at import) names the consoles.
    NSString *metadataPath =
        [[root stringByAppendingPathComponent:entry] stringByAppendingPathComponent:@"neostation-skin.json"];
    NSData *data = [NSData dataWithContentsOfFile:metadataPath];
    NSDictionary *metadata =
        SettingDictionary(data.length > 0 ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil);
    NSArray *consoles = [metadata[@"consoles"] isKindOfClass:NSArray.class] ? metadata[@"consoles"] : nil;
    if (![consoles containsObject:_console]) continue;
    LibretroSkin *skin = [self importedSkinWithIdentifier:entry report:NO];
    if (skin != nil) [imported addObject:skin];
  }
  [imported sortUsingComparator:^NSComparisonResult(LibretroSkin *first, LibretroSkin *second) {
    NSComparisonResult byName = [first.name localizedStandardCompare:second.name];
    return byName != NSOrderedSame ? byName : [first.installedIdentifier compare:second.installedIdentifier];
  }];
  NSMutableArray<LibretroSkin *> *skins = [NSMutableArray arrayWithObject:_defaultSkin];
  [skins addObjectsFromArray:imported];
  _availableSkins = [skins copy];
  return _availableSkins;
}

- (LibretroSkinRepresentation *)previewRepresentationForSkin:(LibretroSkin *)skin
                                                orientation:(LibretroSkinOrientation)orientation {
  LibretroSize size;
  LibretroInsets insets;
  [self viewSize:&size insets:&insets forOrientation:orientation];
  if (skin == nil || [skin.installedIdentifier isEqualToString:LibretroDefaultSkinIdentifier]) {
    return [self defaultRepresentationForOrientation:orientation viewSize:size safeInsets:insets iPad:_iPad];
  }
  return [skin representationForOrientation:orientation iPad:_iPad edgeToEdge:insets.bottom > 0];
}

- (void)renderPreviewForRepresentation:(LibretroSkinRepresentation *)representation
                                  size:(CGSize)size
                            completion:(void (^)(UIImage *image))completion {
  LibretroSize viewSize;
  LibretroInsets insets;
  [self viewSize:&viewSize insets:&insets forOrientation:representation.orientation];
  // Safe insets in the preview's points.
  double factor = viewSize.w > 0 && size.width > 0 ? size.width / viewSize.w : 1;
  UIEdgeInsets safe = UIEdgeInsetsMake(insets.top * factor, insets.left * factor, insets.bottom * factor,
                                       insets.right * factor);
  CGFloat scale = _controller.view.window.screen.scale;
  NSString *cacheDirectory =
      _configuration.cacheDirectory.length > 0 ? _configuration.cacheDirectory : NSTemporaryDirectory();
  [LibretroSkinRenderer renderPreviewForRepresentation:representation
                                                  size:size
                                                 scale:scale > 0 ? scale : 2
                                            safeInsets:safe
                                        cacheDirectory:cacheDirectory
                                            completion:completion];
}

- (LibretroSkinOrientation)currentOrientation {
  return _currentOrientation;
}

- (LibretroSkin *)currentSkin {
  return _currentSkin ?: _defaultSkin;
}

- (LibretroSkinRepresentation *)currentRepresentation {
  if (_currentRepresentation != nil) return _currentRepresentation;
  return [self defaultRepresentationForOrientation:_currentOrientation
                                          viewSize:_viewSize
                                        safeInsets:_safeInsets
                                              iPad:_iPad];
}

- (double)coreAspectRatio {
  return _presenter != nil ? (double)_presenter.aspectRatio : 0;
}

- (BOOL)screensAndShadersAvailable {
  return _screensAndShadersAvailable;
}

- (BOOL)physicalControllerConnected {
  return _input.hasPhysicalController;
}

- (BOOL)metal4Active {
  return _presenter.metal4Active;
}

- (BOOL)metalFXSupported {
  return _presenter.metalFXSupported;
}

- (BOOL)metalFXSuspended {
  return _metalFXSuspended;
}

- (BOOL)hdrActive {
  return _presenter.hdrActive;
}

- (BOOL)frameInterpSupported {
  return _presenter.frameInterpSupported;
}

- (BOOL)metalFXFrameInterpSupported {
  return _presenter.metalFXFrameInterpSupported;
}

- (BOOL)videoToolboxFrameInterpSupported {
  return _presenter.videoToolboxFrameInterpSupported;
}

- (nullable NSString *)frameInterpStatus {
  return _presenter.frameInterpStatus;
}

- (nullable NSString *)activeShaderIdentifier {
  return _presenter.activePresetIdentifier;
}

- (BOOL)legacyMetalFXDefault {
  return _presenter.metalFXSupported && [NSUserDefaults.standardUserDefaults boolForKey:[self metalFXDefaultsKey]];
}

- (BOOL)isGbaMgbaSession {
  return [_configuration.coreId isEqualToString:@"mgba"] && [_console isEqualToString:@"gba"];
}

- (LibretroVideoSettings)resolveVideoSettings {
  LibretroVideoSettings s = LibretroVideoSettingsDefault();
  id hdr = [self settingValue:LibretroSettingVideoHDR];
  if ([hdr isKindOfClass:NSNumber.class]) s.hdrEnabled = ((NSNumber *)hdr).boolValue;

  NSString *profile = SettingString([self settingValue:LibretroSettingVideoColorProfile]);
  if (profile != nil) s.colorProfile = LibretroVideoColorProfileFromIdentifier(profile);

  id gamma = [self settingValue:LibretroSettingVideoGamma];
  if ([gamma isKindOfClass:NSNumber.class]) s.gamma = ((NSNumber *)gamma).floatValue;

  id contrast = [self settingValue:LibretroSettingVideoContrast];
  if ([contrast isKindOfClass:NSNumber.class]) s.contrast = ((NSNumber *)contrast).floatValue;

  id saturation = [self settingValue:LibretroSettingVideoSaturation];
  if ([saturation isKindOfClass:NSNumber.class]) s.saturation = ((NSNumber *)saturation).floatValue;

  id paperWhite = [self settingValue:LibretroSettingVideoHdrPaperWhite];
  if ([paperWhite isKindOfClass:NSNumber.class]) s.hdrPaperWhiteNits = ((NSNumber *)paperWhite).floatValue;

  id peakNits = [self settingValue:LibretroSettingVideoHdrPeakNits];
  if ([peakNits isKindOfClass:NSNumber.class]) s.hdrPeakNits = ((NSNumber *)peakNits).floatValue;

  NSString *upscale = SettingString([self settingValue:LibretroSettingVideoUpscaleMode]);
  if (upscale != nil) {
    s.upscaleMode = LibretroVideoUpscaleModeFromIdentifier(upscale);
  } else if ([self legacyMetalFXDefault]) {
    s.upscaleMode = LibretroVideoUpscaleModeMetalFX;
  }

  NSString *fi = SettingString([self settingValue:LibretroSettingVideoFrameInterp]);
  if (fi != nil) s.frameInterpMode = LibretroVideoFrameInterpModeFromIdentifier(fi);

  id fiHz = [self settingValue:LibretroSettingVideoFrameInterpTargetHz];
  if ([fiHz isKindOfClass:NSNumber.class]) s.frameInterpTargetHz = ((NSNumber *)fiHz).integerValue;

  id fiGuard = [self settingValue:LibretroSettingVideoFrameInterpFlickerGuard];
  if ([fiGuard isKindOfClass:NSNumber.class]) s.frameInterpFlickerGuard = ((NSNumber *)fiGuard).boolValue;

  NSString *gbaScale = SettingString([self settingValue:LibretroSettingVideoGbaRenderScale]);
  if (gbaScale != nil) s.gbaRenderScale = LibretroVideoGbaRenderScaleFromIdentifier(gbaScale);

  return LibretroVideoSettingsSanitizeForConsole(s, _console);
}

- (void)displayMetricsDidChange:(NSNotification *)notification {
  (void)notification;
  if ([NSThread isMainThread]) {
    [self syncPresenterDisplayMetrics];
    return;
  }
  __weak LibretroSession *weakSelf = self;
  dispatch_async(dispatch_get_main_queue(), ^{
    [weakSelf syncPresenterDisplayMetrics];
  });
}

- (void)syncPresenterDisplayMetrics {
  if (_closing || _presenter == nil) return;
  UIScreen *screen = _controller.activeRenderScreen ?: UIScreen.mainScreen;
  float potential = 1.0f;
  float current = 1.0f;
  NSInteger maxRefresh = screen != nil ? MAX((NSInteger)60, screen.maximumFramesPerSecond) : 60;
  if (@available(iOS 16.0, *)) {
    if (screen != nil) {
      potential = (float)fmax(1.0, screen.potentialEDRHeadroom);
      current = (float)fmax(1.0, screen.currentEDRHeadroom);
    }
  }
  [_presenter updateDisplayPotentialEDRHeadroom:potential
                             currentEDRHeadroom:current
                                 maxRefreshRate:maxRefresh
                              onExternalDisplay:_controller.onExternalDisplay];
}

- (void)applyVideoSettings {
  if (_closing || _presenter == nil) return;
  LibretroVideoSettings s = [self resolveVideoSettings];
  const BOOL gbaNative1x = [self isGbaMgbaSession] && s.gbaRenderScale == 1;
  _metalFX = _presenter.metalFXSupported && !gbaNative1x && (s.upscaleMode == LibretroVideoUpscaleModeMetalFX);
  _presenter.videoSettings = s;
  _presenter.frameInterpBypassed = atomic_load(&_fastForward) || [_netplay isActive];
  _controller.highRefreshRatePreferred =
      (s.frameInterpMode != LibretroVideoFrameInterpModeOff && s.frameInterpTargetHz >= 100);
  [self syncPresenterDisplayMetrics];
  const BOOL hdrTransitionedOn = s.hdrEnabled && !_lastHdrEnabled;
  _lastHdrEnabled = s.hdrEnabled;
  if (hdrTransitionedOn && !_edrRampCheckPending) {
    // Re-read currentEDRHeadroom shortly after wantsExtendedDynamicRangeContent
    // engages so iOS OLED EDR ramp takes effect without waiting for the 1s timer.
    _edrRampCheckPending = YES;
    __weak LibretroSession *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      LibretroSession *session = weakSelf;
      if (session == nil) return;
      session->_edrRampCheckPending = NO;
      [session syncPresenterDisplayMetrics];
    });
  }
}

- (void)videoSettingsDidChange {
  if (_closing) return;
  [self applyVideoSettings];
  [self requestRedraw];
}

- (void)frontendSettingsDidChange {
  // A deliberate menu selection can retry a repaired layout. Keep failures
  // isolated from the catalogue and preserve the user's persisted identifiers.
  for (NSString *key in _failedSkinRepresentations.allKeys) {
    NSString *identifier = [key componentsSeparatedByString:@"|"].firstObject;
    if ([[self settingValue:LibretroSettingSkinPortrait] isEqual:identifier] ||
        [[self settingValue:LibretroSettingSkinLandscape] isEqual:identifier]) {
      [_failedSkinRepresentations removeObjectForKey:key];
      [_skinCache removeObjectForKey:identifier];
      [_validatedSkins removeObject:identifier];
      for (NSString *validated in _validatedSkinRepresentations.allObjects)
        if ([validated hasPrefix:[identifier stringByAppendingString:@"|"]]) [_validatedSkinRepresentations removeObject:validated];
      for (NSString *pending in _validatingSkins.allObjects)
        if ([pending hasPrefix:[identifier stringByAppendingString:@"|"]]) [_validatingSkins removeObject:pending];
    }
  }
  _availableSkins = nil;
  [self applyVideoSettings];
  [self refreshOrientationLock];
  [_input setInputMap:_inputMap gamepadRemap:[self gamepadRemap]];
  // Layout, screens, format, touch remaps and opacity are resolved again by
  // the layout pass, which ends with a coalesced redraw.
  [_controller setNeedsSkinLayout];
  [self requestRedraw];
}

- (void)applyShaderPreset:(NSString *)presetIdentifier
               parameters:(NSDictionary<NSString *, NSNumber *> *)parameters
               completion:(void (^)(BOOL success))completion {
  NSObject *completionLock = [NSObject new];
  __block void (^callback)(BOOL) = [completion copy];
  void (^done)(BOOL) = ^(BOOL success) {
    void (^deliver)(BOOL) = nil;
    @synchronized(completionLock) { deliver = callback; callback = nil; }
    if (deliver != nil) deliver(success);
  };
  BOOL stopped = NO;
  @synchronized(self) { stopped = _shaderApplicationsStopped; }
  if (!_loaded || !_screensAndShadersAvailable || stopped) {
    dispatch_async(dispatch_get_main_queue(), ^{
      if (stopped) self->_lastShaderFailureCode = @"SHADER_SUPERSEDED";
      done(NO);
    });
    return;
  }
  NSString *identifier = [presetIdentifier copy];
  NSDictionary<NSString *, NSNumber *> *values = [parameters copy];
  if (LibretroIsSlangShader(identifier)) {
    [self applySlangShader:identifier parameters:values completion:done];
    return;
  }
  // A slang compilation still running must not replace this choice.
  dispatch_block_t cancelShader = nil;
  NSUInteger request = 0;
  @synchronized(self) {
    if (_shaderApplicationsStopped) {
      dispatch_async(dispatch_get_main_queue(), ^{
        self->_lastShaderFailureCode = @"SHADER_SUPERSEDED";
        done(NO);
      });
      return;
    }
    request = ++_shaderRequest;
    cancelShader = _cancelShaderApplication;
    _cancelShaderApplication = ^{ done(NO); };
    [_presenter invalidatePendingSlangActivation];
  }
  if (cancelShader != nil) {
    _lastShaderFailureCode = @"SHADER_SUPERSEDED";
    cancelShader();
  }
  __weak LibretroSession *weakSelf = self;
  [self enqueue:^{
    LibretroSession *session = weakSelf;
    BOOL success = NO;
    BOOL current = NO;
    @synchronized(session) {
      current = session != nil && session->_shaderRequest == request;
      if (current) {
        [session->_presenter rollbackLastSlangActivation];
        success = [session activateShaderPreset:identifier parameters:values];
        if (success) [session->_shaderRecovery deactivatePreset];
      }
    }
    if (current) [session redrawLastFrameIfPaused];
    dispatch_async(dispatch_get_main_queue(), ^{
      LibretroSession *owner = weakSelf;
      BOOL latest = NO;
      @synchronized(owner) { latest = owner != nil && owner->_shaderRequest == request; }
      if (latest) {
        if (success) owner->_activeSlangProgram = nil;
        owner->_lastShaderFailureCode = success ? nil : @"SHADER_COMPILE_FAILED";
      }
      done(success && latest);
    });
  }];
}

/// Main thread. Compilation and activation are an attempt until the first
/// actual presenter frame completes on the GPU. Failed/superseded attempts
/// are never persisted as the selected shader by the menu.
- (void)applySlangShader:(NSString *)identifier
              parameters:(NSDictionary<NSString *, NSNumber *> *)parameters
              completion:(void (^)(BOOL success))completion {
  // Stop/supersession may win while a compilation, an activation command or
  // a GPU callback is in flight. Every caller is completed exactly once even
  // when the emulation loop ends before a queued rollback can be executed.
  NSObject *completionLock = [NSObject new];
  __block void (^callback)(BOOL) = [completion copy];
  void (^done)(BOOL) = ^(BOOL success) {
    void (^deliver)(BOOL) = nil;
    @synchronized(completionLock) { deliver = callback; callback = nil; }
    if (deliver != nil) deliver(success);
  };
  dispatch_block_t cancelShader = nil;
  NSUInteger request = 0;
  @synchronized(self) {
    if (_shaderApplicationsStopped || !_loaded) {
      _lastShaderFailureCode = @"SHADER_SUPERSEDED";
      dispatch_async(dispatch_get_main_queue(), ^{ done(NO); });
      return;
    }
    cancelShader = _cancelShaderApplication;
    _cancelShaderApplication = ^{ done(NO); };
    request = ++_shaderRequest;
    [_presenter invalidatePendingSlangActivation];
  }
  if (cancelShader != nil) {
    _lastShaderFailureCode = @"SHADER_SUPERSEDED";
    cancelShader();
  }
  _lastShaderFailureCode = nil;
  id<MTLDevice> device = _presenter.device;
  __weak LibretroSession *weakSelf = self;
  [self enqueue:^{
    LibretroSession *owner = weakSelf;
    @synchronized(owner) {
      if (owner != nil && owner->_shaderRequest == request) {
        [owner->_presenter rollbackLastSlangActivation];
      }
    }
    [owner redrawLastFrameIfPaused];
  }];
  dispatch_async(_shaderQueue, ^{
    LibretroSession *session = weakSelf;
    NSString *token = nil;
    BOOL current = NO;
    @synchronized(session) {
      current = session != nil && !session->_shaderApplicationsStopped && session->_shaderRequest == request;
      if (current) {
        token = [session->_shaderRecovery beginPreset:identifier
                                                core:session->_configuration.coreId ?: @""
                                                game:session->_configuration.gameKey ?: @""];
      }
    }
    if (!current || token == nil) {
      dispatch_async(dispatch_get_main_queue(), ^{
        LibretroSession *owner = weakSelf;
        BOOL latest = NO;
        @synchronized(owner) { latest = owner != nil && owner->_shaderRequest == request; }
        if (latest && current) owner->_lastShaderFailureCode = @"SHADER_RECOVERY_WRITE";
        done(NO);
      });
      return;
    }
    NSDictionary *bundle = NSBundle.mainBundle.infoDictionary;
    [session->_journal note:[NSString stringWithFormat:@"shader: RewindBox %@ (%@), attempt %@, preset %@, core %@ %@ (%@), renderer %@",
                                                       bundle[@"CFBundleShortVersionString"] ?: @"unknown",
                                                       bundle[@"CFBundleVersion"] ?: @"unknown",
                                                       token, identifier, session->_host.libraryName ?: @"",
                                                       session->_host.libraryVersion ?: @"",
                                                       session->_configuration.coreId ?: @"",
                                                       session->_loadedRenderer ?: @""]];
    NSString *code = nil;
    NSString *detail = nil;
    NeoSlangProgram *program = device != nil ? LibretroCompileSlangShader(identifier, device, &code, &detail) : nil;
    if (program == nil) {
      NSString *reason = code ?: @"SHADER_COMPILE_FAILED";
      [session->_journal note:[NSString stringWithFormat:@"shader: compilation failed %@: %@", reason, detail ?: @""]];
      [session->_shaderRecovery finishToken:token confirmed:NO];
      dispatch_async(dispatch_get_main_queue(), ^{
        LibretroSession *owner = weakSelf;
        BOOL latest = NO;
        @synchronized(owner) { latest = owner != nil && owner->_shaderRequest == request; }
        if (latest) owner->_lastShaderFailureCode = reason;
        done(NO);
      });
      return;
    }
    [session->_journal note:[NSString stringWithFormat:@"shader: compiled %@ (%lu passes); waiting for emulation activation",
                                                       identifier, (unsigned long)program.passCount]];
    @synchronized(session) {
      current = session->_shaderRequest == request;
    }
    if (!current) {
      [session->_shaderRecovery finishToken:token confirmed:NO];
      dispatch_async(dispatch_get_main_queue(), ^{ done(NO); });
      return;
    }
    [session enqueue:^{
      LibretroSession *owner = weakSelf;
      BOOL latest = NO;
      @synchronized(owner) {
        latest = owner != nil && owner->_shaderRequest == request && owner->_loaded;
        if (!latest) {
          [owner->_shaderRecovery finishToken:token confirmed:NO];
          dispatch_async(dispatch_get_main_queue(), ^{ done(NO); });
          return;
        }
        [owner->_journal note:[NSString stringWithFormat:@"shader: activating %@; waiting for first completed GPU frame",
                                                        identifier]];
        [owner->_presenter setSlangProgram:program
                                identifier:identifier
                                parameters:parameters
                                completion:^(BOOL success, NSString *failure) {
          LibretroSession *target = weakSelf;
          BOOL newest = NO;
          @synchronized(target) { newest = target != nil && target->_shaderRequest == request; }
          [target->_shaderRecovery finishToken:token confirmed:success && newest];
          if (!newest) { done(NO); return; }
          NSString *reason = success ? nil : (failure ?: @"CHAIN_FAILED");
          [target->_journal note:[NSString stringWithFormat:@"shader: GPU activation %@ %@ (%@)",
                                                            success ? @"confirmed" : @"failed", identifier, reason ?: @""]];
          target->_lastShaderFailureCode = reason;
          if (success) {
            target->_activeSlangProgram = program;
            done(YES);
            return;
          }
          // Restore on the emulation thread before the UI can ask for another
          // shader. Never roll back a newer request from a stale GPU callback.
          [target enqueue:^{
            LibretroSession *rollback = weakSelf;
            BOOL stillCurrent = NO;
            @synchronized(rollback) { stillCurrent = rollback != nil && rollback->_shaderRequest == request; }
            if (stillCurrent && ![failure isEqualToString:@"SHADER_SUPERSEDED"]) {
              [rollback->_presenter rollbackLastSlangActivation];
              [rollback redrawLastFrameIfPaused];
            }
            dispatch_async(dispatch_get_main_queue(), ^{ done(NO); });
          }];
        }];
      }
      [owner redrawLastFrameIfPaused];
    }];
  });
}

- (nullable NeoSlangProgram *)activeSlangProgram {
  return _activeSlangProgram;
}

- (nullable NSString *)lastShaderFailureCode {
  return _lastShaderFailureCode;
}

- (NSUInteger)slangTextureBytes {
  return _presenter.slangTextureBytes;
}

- (void)previewShaderParameter:(NSString *)identifier value:(float)value {
  [_presenter setShaderParameter:identifier value:value];
  [self requestRedraw];
}

- (void)measureShaderWithCompletion:(void (^)(double milliseconds))completion {
  void (^done)(double) = [completion copy];
  if (!_loaded || !_screensAndShadersAvailable) {
    dispatch_async(dispatch_get_main_queue(), ^{
      done(0);
    });
    return;
  }
  __weak LibretroSession *weakSelf = self;
  [self enqueue:^{
    LibretroSession *session = weakSelf;
    double milliseconds = session != nil ? [session measureLastFrame] : 0;
    dispatch_async(dispatch_get_main_queue(), ^{
      done(milliseconds);
    });
  }];
}

- (void)beginControlsEditingForGame:(NSString *)gameKey {
  LibretroGameViewController *controller = _controller;
  if (controller == nil || _editingControls) return;
  _editingControls = YES;
  NSString *scopeGame = gameKey.length > 0 ? [gameKey copy] : nil;
  // The overrides belong to the skin and orientation on screen now (the
  // game view keeps the orientation while editing).
  NSString *layoutKey =
      LibretroSettingLayoutKey(self.currentSkin.installedIdentifier, LibretroSkinOrientationName(_currentOrientation));
  // Edited and reset from the chosen scope's own value: at console scope
  // the console's layout, never this game's, so Done keeps the console's
  // other entries and copies nothing from the game.
  LibretroFrontendStore *store = _store;
  NSString *console = [_console copy] ?: @"";
  LibretroControlsOverridesProvider startingOverrides = ^NSDictionary<NSString *, NSDictionary *> * {
    return [LibretroChromeLayout controlsEditorOverridesForKey:layoutKey
                                                         store:store
                                                       console:console
                                                     scopeGame:scopeGame];
  };
  // This game's own layout keeps applying to it over a console-wide edit.
  BOOL gameKeepsLayout = scopeGame == nil && [LibretroChromeLayout game:[self gameScopeKey]
                                                     hasOwnLayoutForKey:layoutKey
                                                                  store:store
                                                                console:console];
  __weak LibretroSession *weakSelf = self;
  dispatch_block_t start = ^{
    LibretroSession *session = weakSelf;
    LibretroGameViewController *view = session != nil ? session->_controller : nil;
    if (view == nil) return;
    [view beginEditingControlsWithDoneTitle:[session text:@"controlsEditDone"]
                                 resetTitle:[session text:@"controlsReset"]
                                       hint:[session text:@"controlsEditHint"]
                          startingOverrides:startingOverrides
                                   finished:^{
                                     [weakSelf finishControlsEditingWithKey:layoutKey game:scopeGame];
                                   }
                                      reset:^{
                                        [weakSelf resetControlsLayoutWithKey:layoutKey game:scopeGame];
                                      }];
    if (gameKeepsLayout) [session showStatus:[session text:@"controlsGameLayoutApplies"]];
  };
  // The menu closes without resuming: the game stays paused while editing.
  UINavigationController *menu = _menu;
  if (menu == nil) {
    start();
    return;
  }
  [menu dismissViewControllerAnimated:YES
                           completion:^{
                             LibretroSession *session = weakSelf;
                             if (session == nil) return;
                             session->_menu = nil;
                             session->_frontendMenu = nil;
                             start();
                           }];
}

- (void)finishControlsEditingWithKey:(NSString *)layoutKey game:(NSString *)gameKey {
  NSDictionary<NSString *, NSDictionary *> *overrides = _controller.overlay.editOverrides;
  if (![_store setValue:overrides.count > 0 ? overrides : nil forKey:layoutKey console:_console game:gameKey]) {
    NSLog(@"[Libretro] controls layout %@ not saved", layoutKey);
  }
  _editingControls = NO;
  // A controller may have been connected while editing: no skin, free turn.
  [self refreshOrientationLock];
  [self setMenuPaused:NO];
  if (gameKey == nil && [LibretroChromeLayout game:[self gameScopeKey]
                                hasOwnLayoutForKey:layoutKey
                                             store:_store
                                           console:_console ?: @""]) {
    // Saved for the console, but this game shows its own layout again:
    // said once the editor has closed.
    __weak LibretroSession *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
      LibretroSession *session = weakSelf;
      if (session == nil) return;
      [session showStatus:[session text:@"controlsGameLayoutApplies"]];
    });
  }
}

- (void)resetControlsLayoutWithKey:(NSString *)layoutKey game:(NSString *)gameKey {
  [_store setValue:nil forKey:layoutKey console:_console game:gameKey];
}

- (void)showStatus:(NSString *)message {
  if (NSThread.isMainThread) {
    [_controller showStatus:message];
  } else {
    dispatch_async(dispatch_get_main_queue(), ^{
      [self->_controller showStatus:message];
    });
  }
}

#pragma mark - Shaders (emulation thread)

- (NSDictionary<NSString *, NSNumber *> *)storedShaderParameters {
  NSDictionary *stored = SettingDictionary([self settingValue:LibretroSettingShaderParameters]);
  NSMutableDictionary<NSString *, NSNumber *> *parameters = [NSMutableDictionary dictionary];
  for (id identifier in stored) {
    id value = stored[identifier];
    if ([identifier isKindOfClass:NSString.class] && [value isKindOfClass:NSNumber.class]) parameters[identifier] = value;
  }
  return parameters;
}

/// Shader of the game, else of the console, at load. A preset that cannot
/// be compiled leaves the standard picture and is announced; the stored
/// choice is not changed.
- (void)applyStoredShader {
  id enabled = [self settingValue:LibretroSettingShaderEnabled];
  NSString *identifier = SettingString([self settingValue:LibretroSettingShaderPreset]);
  if (![enabled isKindOfClass:NSNumber.class] || ![enabled boolValue] || identifier == nil) return;
  if (LibretroIsSlangShader(identifier)) {
    if ([_shaderRecovery blocksAutomaticPreset:identifier
                                         core:_configuration.coreId ?: @""
                                         game:_configuration.gameKey ?: @""]) {
      _lastShaderFailureCode = _shaderRecovery.canProtect ? @"SHADER_INTERRUPTED" : @"SHADER_RECOVERY_WRITE";
      [_journal note:[NSString stringWithFormat:@"shader: automatic preset %@ skipped after interrupted activation; manual retry available",
                                                identifier]];
      [self showStatus:[self text:LibretroShaderFailureTextKey(_lastShaderFailureCode)]];
      return;
    }
    // Compiled off this thread: the game starts with the standard picture
    // and the preset appears once ready.
    NSDictionary<NSString *, NSNumber *> *parameters = [self storedShaderParameters];
    __weak LibretroSession *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
      LibretroSession *session = weakSelf;
      [session applySlangShader:identifier
                     parameters:parameters
                     completion:^(BOOL success) {
                       LibretroSession *owner = weakSelf;
                       if (owner == nil) return;
                       NSString *code = owner->_lastShaderFailureCode;
                       if (!success && code != nil && ![code isEqualToString:@"SHADER_SUPERSEDED"]) {
                         [owner showStatus:[owner text:LibretroShaderFailureTextKey(code)]];
                       }
                     }];
    });
    return;
  }
  if (![self activateShaderPreset:identifier parameters:[self storedShaderParameters]]) {
    [self showStatus:[self text:@"shaderFailed"]];
  }
}

- (BOOL)activateShaderPreset:(NSString *)identifier parameters:(NSDictionary<NSString *, NSNumber *> *)parameters {
  LibretroShaderPreset *preset = identifier.length > 0 ? [LibretroShaderLibrary presetWithIdentifier:identifier] : nil;
  NSError *error = nil;
  if (identifier.length > 0 && preset == nil) {
    NSLog(@"[Libretro] unknown shader preset %@: preceding picture preserved", identifier);
    return NO;
  }
  BOOL success = [_presenter setShaderPreset:preset parameters:parameters error:&error];
  if (!success) NSLog(@"[Libretro] shader preset %@ unavailable: %@", identifier, error.localizedDescription);
  return success;
}

- (double)measureLastFrame {
  [_condition lock];
  BOOL active = !_backgroundPaused && !_stopRequested;
  [_condition unlock];
  if (!active) return 0;
  BOOL gl = _gl != nil;
  if (gl) dispatch_semaphore_wait(_glFrameSemaphore, DISPATCH_TIME_FOREVER);
  double milliseconds = [_presenter measureLastFrameGPUTime:kShaderMeasureIterations];
  if (gl) dispatch_semaphore_signal(_glFrameSemaphore);
  NSLog(@"[Libretro] shader %@: median presenter GPU time %.3f ms over %lu redraws",
        _presenter.activePresetIdentifier ?: @"none", milliseconds, (unsigned long)kShaderMeasureIterations);
  return milliseconds;
}

#pragma mark - Frontend actions (main thread)

/// Skin items and remapped controller buttons: menu, quick save / load,
/// fast forward (held or toggled), swap the DS / 3DS screens.
- (void)performFrontendAction:(LibretroFrontendAction)action pressed:(BOOL)pressed {
  if (action == LibretroFrontendActionFastForward) {
    if (pressed && _loaded && _menu == nil && !_editingControls) {
      _fastForwardHeld = YES;
      [self setFastForward:YES];
    } else if (!pressed && _fastForwardHeld) {
      _fastForwardHeld = NO;
      [self setFastForward:NO];
    }
    return;
  }
  if (!pressed || !_loaded || _menu != nil || _editingControls) return;
  __weak LibretroSession *weakSelf = self;
  switch (action) {
    case LibretroFrontendActionMenu: {
      // Outside the overlay's touch handling, which the menu interrupts.
      dispatch_async(dispatch_get_main_queue(), ^{
        [weakSelf openMenu];
      });
      break;
    }
    case LibretroFrontendActionQuickSave: {
      [self quickState:YES];
      break;
    }
    case LibretroFrontendActionQuickLoad: {
      [self quickState:NO];
      break;
    }
    case LibretroFrontendActionToggleFastForward: {
      BOOL on = !atomic_load(&_fastForward);
      _fastForwardHeld = NO;
      [self setFastForward:on];
      [self showStatus:[self text:on ? @"fastForwardOn" : @"fastForwardOff"]];
      break;
    }
    case LibretroFrontendActionSwapScreens: {
      dispatch_async(dispatch_get_main_queue(), ^{
        [weakSelf swapScreens];
      });
      break;
    }
    default:
      break;
  }
}

- (void)setFastForward:(BOOL)on {
  if (atomic_load(&_fastForward) == (bool)on) return;
  atomic_store(&_fastForward, on);
  _presenter.frameInterpBypassed = on || [_netplay isActive];
  LibretroCoreHost *host = _host;
  LibretroAudioOutput *audio = _audio;
  [self enqueue:^{
    host.fastForwarding = on;
    if (!on) [audio clear];
  }];
}

- (void)quickState:(BOOL)saving {
  LibretroCoreHost *host = _host;
  __weak LibretroSession *weakSelf = self;
  [self enqueue:^{
    NSString *key = nil;
    BOOL hardcoreBlocked = !saving && host.hardcoreRestrictionsEnabled;
    if (hardcoreBlocked) {
      key = @"stateFailed";
    } else if (!saving && ![NSFileManager.defaultManager fileExistsAtPath:[host statePathForSlot:kQuickSlot]]) {
      key = @"quickMissing";
    } else {
      NSError *error = nil;
      BOOL ok = saving ? [host saveStateToSlot:kQuickSlot error:&error] : [host loadStateFromSlot:kQuickSlot error:&error];
      if (!ok) NSLog(@"[Libretro] quick %@ failed: %@", saving ? @"save" : @"load", error);
      key = ok ? (saving ? @"quickSaved" : @"quickLoaded") : @"stateFailed";
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      LibretroSession *session = weakSelf;
      if (session == nil) return;
      [session showStatus:hardcoreBlocked ? [session achievementNotice:@"hardcoreBlocked"] : [session text:key]];
    });
  }];
}

/// DS / 3DS: exchanges the places of the two screens of the default skins,
/// where the value applies (the game's when it has one, else the console's).
/// Only NeoStation's skin places the screens: with an imported skin or the
/// legacy Vulkan picture nothing would change on screen, so nothing is
/// saved (it would show up later with the default skin) and the reason is
/// shown, as on the Screen layout page.
- (void)swapScreens {
  if (![LibretroDefaultSkins isDualScreenConsole:_console]) return;
  if (!_screensAndShadersAvailable) {
    [self showStatus:[self text:@"shaderUnavailable"]];
    return;
  }
  if (!self.currentRepresentation.generated) {
    [self showStatus:[self text:@"arrangementSkinFooter"]];
    return;
  }
  LibretroSettingScope scope = LibretroSettingScopeDefault;
  id stored = [_store valueForKey:LibretroSettingScreensSwapped console:_console game:[self gameScopeKey] scope:&scope];
  BOOL swapped = [stored isKindOfClass:NSNumber.class] && [stored boolValue];
  NSString *game = scope == LibretroSettingScopeGame ? [self gameScopeKey] : nil;
  // @YES / @NO (not @(int)) so the JSON file holds a boolean.
  NSNumber *value = swapped ? @NO : @YES;
  if (![_store setValue:value forKey:LibretroSettingScreensSwapped console:_console game:game]) {
    NSLog(@"[Libretro] screen swap not saved for %@", _console);
  }
  [self frontendSettingsDidChange];
}

#pragma mark - Disks and cheats

- (void)refreshDiskSnapshot {
  unsigned count = _host.supportsDiskControl ? _host.diskCount : 0;
  unsigned index = _host.diskIndex;
  NSMutableArray<NSString *> *labels = [NSMutableArray array];
  for (unsigned disk = 0; disk < count; disk++) {
    NSString *label = [_host labelForDisk:disk];
    [labels addObject:label ?: @""];
  }
  dispatch_async(dispatch_get_main_queue(), ^{
    self->_diskCount = count;
    self->_diskIndex = index;
    self->_diskLabels = labels;
  });
}

- (NSString *)cheatsPath {
  if (_cheatsPath == nil) {
    NSString *core = [_host.libraryName stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    NSString *name = [_host.contentName ?: @"content" stringByAppendingPathExtension:@"json"];
    _cheatsPath = [[_configuration.cheatsDirectory stringByAppendingPathComponent:core ?: @"core"]
        stringByAppendingPathComponent:name];
  }
  return _cheatsPath;
}

- (void)loadCheats {
  NSData *data = [NSData dataWithContentsOfFile:[self cheatsPath]];
  NSArray *stored = data != nil ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
  NSMutableArray<NSMutableDictionary<NSString *, id> *> *cheats = [NSMutableArray array];
  if ([stored isKindOfClass:NSArray.class]) {
    for (id item in stored) {
      if (![item isKindOfClass:NSDictionary.class]) continue;
      NSString *code = [item[@"code"] isKindOfClass:NSString.class] ? item[@"code"] : @"";
      if (code.length == 0) continue;
      [cheats addObject:[@{
        @"name" : [item[@"name"] isKindOfClass:NSString.class] ? item[@"name"] : code,
        @"code" : code,
        @"enabled" : @NO,
        @"selected" : @([item[@"enabled"] boolValue]),
      } mutableCopy]];
    }
  }
  [_host applyCheats:[self enabledCodesIn:cheats]];
  dispatch_async(dispatch_get_main_queue(), ^{
    self->_cheats = cheats;
    // Prepare identity and catalogues after launch; never wait on the emulation queue.
    [self cheatsPage];
  });
}

- (NSArray<NSString *> *)enabledCodesIn:(NSArray<NSDictionary<NSString *, id> *> *)cheats {
  NSMutableArray<NSString *> *codes = [NSMutableArray array];
  for (NSDictionary<NSString *, id> *cheat in cheats) {
    if ([cheat[@"enabled"] boolValue]) [codes addObject:cheat[@"code"]];
  }
  return codes;
}

- (void)saveAndApplyCheats {
  NSArray *snapshot = [[NSArray alloc] initWithArray:_cheats copyItems:YES];
  NSString *path = [self cheatsPath];
  [[NSFileManager defaultManager] createDirectoryAtPath:path.stringByDeletingLastPathComponent
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
  NSData *data = [NSJSONSerialization dataWithJSONObject:snapshot options:NSJSONWritingPrettyPrinted error:nil];
  [data writeToFile:path atomically:YES];
  NSArray<NSString *> *codes = [self enabledCodesIn:snapshot];
  LibretroCoreHost *host = _host;
  [self enqueue:^{
    [host applyCheats:codes];
  }];
}

#pragma mark - Internal resolution

/// Loading thread, after retro_set_environment and before retro_init: a
/// core whose own default is not its native resolution starts at native
/// unless a value was chosen (this game, every game, NeoStation's default).
- (void)applyNativeResolutionDefault:(LibretroCoreOptions *)options {
  LibretroResolutionCapability *capability = [self resolutionCapabilityWithOptions:options];
  NSString *native = LibretroResolutionApplyNativeDefault(capability, options);
  if (native == nil) return;
  [_journal note:[NSString stringWithFormat:@"load: resolution %@ starts at native %@ (core default %@)",
                                            capability.key, native, capability.coreDefault]];
}

/// The resolution option of the running core (see LibretroResolutionRules),
/// nil when it has none. Any thread.
- (LibretroResolutionCapability *)resolutionCapabilityWithOptions:(LibretroCoreOptions *)options {
  LibretroSize size = [self consoleNominalSize];
  return [_resolutionRules capabilityForCoreOptions:options
                                           renderer:_loadedRenderer
                                       consoleWidth:size.w
                                      consoleHeight:size.h];
}

/// With no capability: the option a profile names that the core declared,
/// which does not apply to the way the core draws now (nil: it has none).
- (NSString *)inapplicableResolutionKeyWithOptions:(LibretroCoreOptions *)options {
  return options != nil ? [_resolutionRules profileKeyForOptions:options.options] : nil;
}

- (LibretroResolutionCapability *)resolutionCapability {
  return [self resolutionCapabilityWithOptions:_host.options];
}

/// Loading thread, once the content is loaded (every option declared):
/// journals the core's resolution option and writes what NeoStation found
/// to Config/Resolution/<coreId>.json for the console settings.
- (void)noteInternalResolution {
  LibretroCoreOptions *options = _host.options;
  LibretroResolutionCapability *capability = [self resolutionCapabilityWithOptions:options];
  NSString *inapplicable = capability == nil ? [self inapplicableResolutionKeyWithOptions:options] : nil;
  if (inapplicable != nil) {
    [_journal note:[NSString stringWithFormat:@"load: resolution %@ of %@ does not apply (renderer %@)", inapplicable,
                                              _host.libraryName ?: @"", _loadedRenderer ?: @"unknown"]];
  } else if (capability == nil) {
    [_journal note:[NSString stringWithFormat:@"load: %@ declares no internal resolution RewindBox offers",
                                              _host.libraryName ?: @""]];
  } else {
    NSMutableArray<NSString *> *values = [NSMutableArray array];
    for (LibretroResolutionChoice *choice in capability.choices) [values addObject:choice.value];
    [_journal note:[NSString stringWithFormat:@"load: resolution %@ (%@, %@) in effect %@, offered %@",
                                              capability.key,
                                              capability.apply == LibretroResolutionApplyLive ? @"live" : @"relaunch",
                                              capability.source, [options currentValueForKey:capability.key] ?: @"",
                                              [values componentsJoinedByString:@"|"]]];
  }
  [self writeResolutionSnapshot:capability inapplicableKey:inapplicable];
}

- (void)writeResolutionSnapshot:(LibretroResolutionCapability *)capability inapplicableKey:(NSString *)inapplicable {
  NSString *coreId = _configuration.coreId;
  NSString *directory = _configuration.optionsDirectory;
  if (coreId.length == 0 || coreId.length > 64 || directory.length == 0) return;
  NSCharacterSet *allowed =
      [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz0123456789_"];
  if ([coreId rangeOfCharacterFromSet:allowed.invertedSet].location != NSNotFound) return;
  NSMutableDictionary *document = [@{
    @"version" : @1,
    @"coreId" : coreId,
    @"libraryName" : _host.libraryName ?: @"",
    @"libraryVersion" : _host.libraryVersion ?: @"",
    @"renderer" : _loadedRenderer ?: @"",
    @"internalResolution" : capability != nil ? [capability snapshot] : (id)NSNull.null,
  } mutableCopy];
  // The core has the option, but it does not apply to the way it draws.
  if (capability == nil && inapplicable != nil) document[@"inapplicableKey"] = inapplicable;
  NSData *data = [NSJSONSerialization dataWithJSONObject:document
                                                 options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                   error:nil];
  if (data == nil) return;
  NSString *folder = [directory stringByAppendingPathComponent:@"Resolution"];
  [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
  [data writeToFile:[folder stringByAppendingPathComponent:[coreId stringByAppendingPathExtension:@"json"]]
         atomically:YES];
}

/// Emulation thread: the size of each frame the core produced. Changes are
/// journaled, at most kFrameSizeNotes per session.
- (void)noteFrameWidth:(unsigned)width height:(unsigned)height {
  if (width == 0 || height == 0) return;
  uint32_t previousWidth = atomic_load(&_frameWidth);
  uint32_t previousHeight = atomic_load(&_frameHeight);
  if (previousWidth == width && previousHeight == height) return;
  atomic_store(&_frameWidth, width);
  atomic_store(&_frameHeight, height);
  if (_frameSizeNotes >= kFrameSizeNotes) return;
  _frameSizeNotes++;
  NSString *was = previousWidth > 0 ? [NSString stringWithFormat:@" (was %ux%u)", previousWidth, previousHeight] : @"";
  [_journal note:[NSString stringWithFormat:@"run: frame %ux%u%@", width, height, was]];
}

- (CGSize)producedFrameSize {
  return CGSizeMake(atomic_load(&_frameWidth), atomic_load(&_frameHeight));
}

- (NSDictionary<NSString *, id> *)internalResolutionState {
  LibretroCoreOptions *options = _host.options;
  LibretroResolutionCapability *capability = [self resolutionCapabilityWithOptions:options];
  if (capability == nil) return nil;
  NSMutableArray<NSString *> *values = [NSMutableArray array];
  for (LibretroResolutionChoice *choice in capability.choices) [values addObject:choice.value];
  NSString *key = capability.key;
  return @{
    @"key" : key,
    @"apply" : capability.apply == LibretroResolutionApplyLive ? @"live" : @"relaunch",
    @"source" : capability.source,
    @"current" : [options currentValueForKey:key] ?: @"",
    @"nextLaunch" : [options nextLaunchValueForKey:key] ?: @"",
    @"game" : [options gameValueForKey:key] ?: (id)NSNull.null,
    @"core" : [options storedValueForKey:key] ?: (id)NSNull.null,
    @"choices" : values,
  };
}

- (BOOL)selectInternalResolution:(NSString *)value forGame:(BOOL)game {
  LibretroCoreOptions *options = _host.options;
  LibretroResolutionCapability *capability = [self resolutionCapabilityWithOptions:options];
  if (!LibretroResolutionSelect(capability, options, value, game)) return NO;
  BOOL live = capability.apply == LibretroResolutionApplyLive;
  [_journal note:[NSString stringWithFormat:@"menu: resolution %@=%@ for %@, %@", capability.key, value,
                                            game ? @"this game" : @"every game of the core",
                                            live ? @"applied when the game resumes" : @"applied at the next launch"]];
  return YES;
}

/// Removes this game's resolution (it follows the core again) or the core's
/// stored one (back to the default).
- (BOOL)clearInternalResolutionForGame:(BOOL)game {
  LibretroCoreOptions *options = _host.options;
  LibretroResolutionCapability *capability = [self resolutionCapabilityWithOptions:options];
  if (!LibretroResolutionClear(capability, options, game)) return NO;
  [_journal note:[NSString stringWithFormat:@"menu: resolution %@ cleared for %@", capability.key,
                                            game ? @"this game" : @"every game of the core"]];
  return YES;
}

- (NSString *)factorText:(double)factor {
  NSNumberFormatter *formatter = [NSNumberFormatter new];
  formatter.locale = [NSLocale localeWithLocaleIdentifier:[self uiLocale]];
  formatter.numberStyle = NSNumberFormatterDecimalStyle;
  formatter.minimumFractionDigits = 0;
  formatter.maximumFractionDigits = 2;
  return [formatter stringFromNumber:@(factor)] ?: [NSString stringWithFormat:@"%g", factor];
}

/// "Native", "×2", "×4,5"; the raw value when it is not offered.
- (NSString *)resolutionLabelForValue:(NSString *)value capability:(LibretroResolutionCapability *)capability {
  LibretroResolutionChoice *choice = [capability choiceForValue:value];
  if (choice == nil) return value ?: @"";
  if (choice.isNative) return [self text:@"resolutionNative"];
  return [@"×" stringByAppendingString:[self factorText:choice.factor]];
}

- (NSString *)sizeTextWidth:(double)width height:(double)height {
  return [NSString stringWithFormat:@"%.0f × %.0f", width, height];
}

- (NSString *)resolutionCoreName {
  NSString *name = _host.libraryName;
  return name.length > 0 ? name : (_configuration.coreId ?: @"");
}

- (NSString *)gbaRenderScaleLabelForValue:(NSString *)value {
  if ([value isEqualToString:@"1"]) return [self text:@"resolutionNative"];
  if ([value isEqualToString:@"screen"]) return [self text:@"resolutionScreenNative"];
  const NSInteger factor = LibretroVideoGbaRenderScaleFromIdentifier(value);
  if (factor >= 2) return [@"×" stringByAppendingString:[self factorText:(double)factor]];
  return value ?: @"";
}

- (NSString *)selectedGbaRenderScaleForGame:(BOOL)forGame {
  NSString *game = forGame ? [self gameScopeKey] : nil;
  NSString *upscaleStr = nil;
  NSString *scaleStr = nil;
  if (forGame && game != nil) {
    upscaleStr = SettingString([_store valueForKey:LibretroSettingVideoUpscaleMode console:_console game:game scope:NULL]);
    scaleStr = SettingString([_store valueForKey:LibretroSettingVideoGbaRenderScale console:_console game:game scope:NULL]);
  } else {
    upscaleStr = SettingString([_store storedValueForKey:LibretroSettingVideoUpscaleMode console:_console game:nil]);
    scaleStr = SettingString([_store storedValueForKey:LibretroSettingVideoGbaRenderScale console:_console game:nil]);
  }
  LibretroVideoUpscaleMode mode = LibretroVideoUpscaleModeStandard;
  if (upscaleStr != nil) {
    mode = LibretroVideoUpscaleModeFromIdentifier(upscaleStr);
  } else if ([self legacyMetalFXDefault]) {
    mode = LibretroVideoUpscaleModeMetalFX;
  }
  if (mode != LibretroVideoUpscaleModeMetalFX) return @"1";
  return LibretroVideoGbaRenderScaleIdentifier(LibretroVideoGbaRenderScaleFromIdentifier(scaleStr));
}

- (void)selectGbaRenderScale:(NSString *)value forGame:(BOOL)forGame page:(LibretroMenuPage *)page {
  if (_closing || _presenter == nil) return;
  NSString *game = forGame ? [self gameScopeKey] : nil;
  const BOOL isNative = [value isEqualToString:@"1"];
  if (!isNative && !_presenter.metalFXSupported) return;
  [_store setValue:value forKey:LibretroSettingVideoGbaRenderScale console:_console game:game];
  [_store setValue:(isNative ? @"standard" : @"metalfx")
            forKey:LibretroSettingVideoUpscaleMode
           console:_console
              game:game];
  if (game == nil) {
    [NSUserDefaults.standardUserDefaults setBool:!isNative forKey:[self metalFXDefaultsKey]];
  }
  [self applyVideoSettings];
  [_journal note:[NSString stringWithFormat:@"[rb-metalfx] gba render scale=%@ scope=%@",
                                            value, game != nil ? @"game" : @"console"]];
  [page rebuild];
  __weak LibretroMenuPage *weakPage = page;
  if (!isNative) {
    [self measureMetalFXWithCompletion:^{
      [weakPage rebuild];
    }];
  } else {
    __weak LibretroSession *weakSelf = self;
    [self enqueue:^{
      [weakSelf redrawLastFrameIfPaused];
      dispatch_async(dispatch_get_main_queue(), ^{
        [weakPage rebuild];
      });
    }];
  }
}

- (void)clearGbaRenderScaleForGame:(BOOL)forGame page:(LibretroMenuPage *)page {
  if (_closing || _presenter == nil) return;
  NSString *game = forGame ? [self gameScopeKey] : nil;
  if (forGame && game != nil) {
    [_store setValue:nil forKey:LibretroSettingVideoGbaRenderScale console:_console game:game];
    [_store setValue:nil forKey:LibretroSettingVideoUpscaleMode console:_console game:game];
  } else {
    [_store setValue:@"1" forKey:LibretroSettingVideoGbaRenderScale console:_console game:nil];
    [_store setValue:@"standard" forKey:LibretroSettingVideoUpscaleMode console:_console game:nil];
    [NSUserDefaults.standardUserDefaults setBool:NO forKey:[self metalFXDefaultsKey]];
  }
  [self applyVideoSettings];
  [page rebuild];
  __weak LibretroMenuPage *weakPage = page;
  if (_metalFX) {
    [self measureMetalFXWithCompletion:^{
      [weakPage rebuild];
    }];
  } else {
    __weak LibretroSession *weakSelf = self;
    [self enqueue:^{
      [weakSelf redrawLastFrameIfPaused];
      dispatch_async(dispatch_get_main_queue(), ^{
        [weakPage rebuild];
      });
    }];
  }
}

- (LibretroMenuPage *)resolutionPage {
  __weak LibretroSession *weakSelf = self;
  LibretroResolutionPageState *state = [LibretroResolutionPageState new];
  LibretroResolutionCapability *capability = [self resolutionCapability];
  // Opens on this game when it has its own resolution.
  NSString *gameKey = [self gameScopeKey];
  const BOOL gbaGameOverride = [self isGbaMgbaSession] && gameKey != nil &&
                               ([_store storedValueForKey:LibretroSettingVideoGbaRenderScale console:_console game:gameKey] != nil ||
                                [_store storedValueForKey:LibretroSettingVideoUpscaleMode console:_console game:gameKey] != nil);
  state.gameScope = (capability != nil && [_host.options gameValueForKey:capability.key] != nil) || gbaGameOverride;
  return [[LibretroMenuPage alloc] initWithTitle:[self text:@"resolutionPage"]
                                         builder:^NSArray<LibretroMenuSection *> * {
                                           LibretroSession *session = weakSelf;
                                           return session != nil ? [session resolutionSectionsWithState:state] : @[];
                                         }];
}

- (NSArray<LibretroMenuSection *> *)resolutionSectionsWithState:(LibretroResolutionPageState *)state {
  __weak LibretroSession *weakSelf = self;
  NSMutableArray<LibretroMenuSection *> *sections = [NSMutableArray array];
  LibretroCoreOptions *options = _host.options;
  LibretroResolutionCapability *capability = [self resolutionCapabilityWithOptions:options];
  NSString *coreName = [self resolutionCoreName];
  CGSize produced = self.producedFrameSize;
  const uint32_t mfxOutW = _presenter.metalFXOutputWidth;
  const uint32_t mfxOutH = _presenter.metalFXOutputHeight;
  LibretroMenuRow *image = [LibretroMenuRow rowWithTitle:[self text:@"resolutionCurrentImage"] action:nil];
  if (produced.width > 0) {
    NSString *baseSize = [self sizeTextWidth:produced.width height:produced.height];
    if ([self isGbaMgbaSession] && mfxOutW > 0u && mfxOutH > 0u &&
        (mfxOutW != (uint32_t)llround(produced.width) || mfxOutH != (uint32_t)llround(produced.height))) {
      image.detail = [NSString stringWithFormat:@"%@ → %@", baseSize, [self sizeTextWidth:mfxOutW height:mfxOutH]];
    } else {
      image.detail = baseSize;
    }
  } else {
    image.detail = @"—";
  }
  image.enabled = NO;
  image.identifier = @"libretro-resolution-current-image";

  if (capability != nil) {
    NSString *key = capability.key;
    BOOL hasGame = options.gameKey != nil;
    if (!hasGame) state.gameScope = NO;
    if (hasGame) {
      LibretroMenuRow *everyGame =
          [LibretroMenuRow rowWithTitle:[self text:@"resolutionScopeCore" replacing:@"{core}" with:coreName]
                                 action:^(LibretroMenuPage *page) {
                                   state.gameScope = NO;
                                   [page rebuild];
                                 }];
      everyGame.checked = !state.gameScope;
      everyGame.identifier = @"libretro-resolution-scope-core";
      LibretroMenuRow *thisGame = [LibretroMenuRow rowWithTitle:[self text:@"scopeGame"]
                                                         action:^(LibretroMenuPage *page) {
                                                           state.gameScope = YES;
                                                           [page rebuild];
                                                         }];
      thisGame.checked = state.gameScope;
      thisGame.identifier = @"libretro-resolution-scope-game";
      LibretroMenuSection *scope = [LibretroMenuSection sectionWithTitle:[self text:@"scopeSection"]
                                                                    rows:@[ everyGame, thisGame ]];
      scope.footer = [self text:@"resolutionScopeFooter"];
      [sections addObject:scope];
    }
    NSString *gameValue = [options gameValueForKey:key];
    NSString *coreValue = [options storedValueForKey:key];
    NSString *current = [options currentValueForKey:key];
    NSString *nextLaunch = [options nextLaunchValueForKey:key];
    NSString *selected = state.gameScope ? nextLaunch : [options valueForEveryGameForKey:key];
    BOOL gameScope = state.gameScope;
    NSMutableArray<LibretroMenuRow *> *rows = [NSMutableArray array];
    for (LibretroResolutionChoice *choice in capability.choices) {
      NSString *value = choice.value;
      LibretroMenuRow *row = [LibretroMenuRow rowWithTitle:[self resolutionLabelForValue:value capability:capability]
                                                    action:^(LibretroMenuPage *page) {
                                                      [weakSelf selectInternalResolution:value forGame:gameScope];
                                                      [page rebuild];
                                                    }];
      if (choice.width > 0 && choice.height > 0) row.detail = [self sizeTextWidth:choice.width height:choice.height];
      row.checked = [value isEqualToString:selected];
      row.identifier = [@"libretro-resolution-choice-" stringByAppendingString:value];
      [rows addObject:row];
    }
    NSMutableArray<NSString *> *footer = [NSMutableArray array];
    if (gameScope && gameValue != nil) {
      [footer addObject:[self text:@"valueFromGame"]];
    } else if (coreValue != nil) {
      [footer addObject:[self text:@"resolutionFromCore" replacing:@"{core}" with:coreName]];
    } else {
      [footer addObject:[self text:@"resolutionDefaultNative"]];
    }
    if (!gameScope && gameValue != nil) {
      [footer addObject:[self text:@"resolutionGameKeepsOwn"
                         replacing:@"{value}"
                              with:[self resolutionLabelForValue:gameValue capability:capability]]];
    }
    [footer addObject:[self text:capability.apply == LibretroResolutionApplyLive ? @"resolutionAppliesNow"
                                                                                  : @"resolutionAppliesRelaunch"]];
    [footer addObject:[self text:@"resolutionLoadWarning"]];
    LibretroMenuSection *choices = [LibretroMenuSection sectionWithTitle:[self text:@"settingResolution"] rows:rows];
    choices.footer = [footer componentsJoinedByString:@" "];
    [sections addObject:choices];

    NSMutableArray<LibretroMenuRow *> *status = [NSMutableArray arrayWithObject:image];
    if (nextLaunch != nil && current != nil && ![nextLaunch isEqualToString:current]) {
      LibretroMenuRow *pending = [LibretroMenuRow rowWithTitle:[self text:@"resolutionNextLaunch"] action:nil];
      pending.detail = [self resolutionLabelForValue:nextLaunch capability:capability];
      pending.enabled = NO;
      pending.identifier = @"libretro-resolution-next-launch";
      [status addObject:pending];
    }
    if (gameScope && gameValue != nil) {
      LibretroMenuRow *follow = [LibretroMenuRow rowWithTitle:[self text:@"resolutionUseCore"
                                                             replacing:@"{core}"
                                                                  with:coreName]
                                                       action:^(LibretroMenuPage *page) {
                                                         [weakSelf clearInternalResolutionForGame:YES];
                                                         [page rebuild];
                                                       }];
      follow.identifier = @"libretro-resolution-use-core";
      [status addObject:follow];
    } else if (!gameScope && coreValue != nil && capability.nativeChoice != nil &&
               ![coreValue isEqualToString:capability.nativeChoice.value]) {
      LibretroMenuRow *native = [LibretroMenuRow rowWithTitle:[self text:@"resolutionRestoreNative"]
                                                       action:^(LibretroMenuPage *page) {
                                                         [weakSelf clearInternalResolutionForGame:NO];
                                                         [page rebuild];
                                                       }];
      native.identifier = @"libretro-resolution-restore-native";
      [status addObject:native];
    }
    [sections addObject:[LibretroMenuSection sectionWithTitle:nil rows:status]];
  } else if ([self isGbaMgbaSession]) {
    NSString *gameKey = [self gameScopeKey];
    const BOOL hasGame = gameKey != nil;
    if (!hasGame) state.gameScope = NO;
    if (hasGame) {
      LibretroMenuRow *everyGame =
          [LibretroMenuRow rowWithTitle:[self text:@"resolutionScopeCore" replacing:@"{core}" with:coreName]
                                 action:^(LibretroMenuPage *page) {
                                   state.gameScope = NO;
                                   [page rebuild];
                                 }];
      everyGame.checked = !state.gameScope;
      everyGame.identifier = @"libretro-resolution-scope-core";
      LibretroMenuRow *thisGame = [LibretroMenuRow rowWithTitle:[self text:@"scopeGame"]
                                                         action:^(LibretroMenuPage *page) {
                                                           state.gameScope = YES;
                                                           [page rebuild];
                                                         }];
      thisGame.checked = state.gameScope;
      thisGame.identifier = @"libretro-resolution-scope-game";
      LibretroMenuSection *scope = [LibretroMenuSection sectionWithTitle:[self text:@"scopeSection"]
                                                                    rows:@[ everyGame, thisGame ]];
      scope.footer = [self text:@"resolutionScopeFooter"];
      [sections addObject:scope];
    }

    const BOOL gameScope = state.gameScope;
    const BOOL mfxSupported = _screensAndShadersAvailable && _presenter.metalFXSupported;
    NSString *selected = [self selectedGbaRenderScaleForGame:gameScope];
    const BOOL hasGameOverride =
        hasGame &&
        ([_store storedValueForKey:LibretroSettingVideoGbaRenderScale console:_console game:gameKey] != nil ||
         [_store storedValueForKey:LibretroSettingVideoUpscaleMode console:_console game:gameKey] != nil);
    const double baseW = produced.width > 0 ? produced.width : 240.0;
    const double baseH = produced.height > 0 ? produced.height : 160.0;
    NSArray<NSString *> *scaleChoices = @[ @"1", @"2", @"3", @"4", @"6", @"8", @"screen" ];
    NSMutableArray<LibretroMenuRow *> *rows = [NSMutableArray arrayWithCapacity:scaleChoices.count];
    for (NSString *value in scaleChoices) {
      const BOOL isNative = [value isEqualToString:@"1"];
      const BOOL isScreen = [value isEqualToString:@"screen"];
      LibretroMenuRow *row = [LibretroMenuRow rowWithTitle:[self gbaRenderScaleLabelForValue:value]
                                                    action:^(LibretroMenuPage *page) {
                                                      [weakSelf selectGbaRenderScale:value forGame:gameScope page:page];
                                                    }];
      row.checked = [value isEqualToString:selected];
      row.enabled = isNative || mfxSupported;
      row.identifier = [@"libretro-resolution-choice-" stringByAppendingString:value];
      if (!isNative && !mfxSupported) {
        row.detail = [self text:@"metalFXUnavailable"];
      } else if (isScreen) {
        if (row.checked && mfxOutW > 0u && mfxOutH > 0u) {
          row.detail = [self sizeTextWidth:mfxOutW height:mfxOutH];
        }
      } else {
        const NSInteger factor = MAX((NSInteger)1, LibretroVideoGbaRenderScaleFromIdentifier(value));
        row.detail = [self sizeTextWidth:baseW * (double)factor height:baseH * (double)factor];
      }
      [rows addObject:row];
    }

    NSMutableArray<NSString *> *footer = [NSMutableArray array];
    if (gameScope && hasGameOverride) {
      [footer addObject:[self text:@"valueFromGame"]];
    } else if (![selected isEqualToString:@"1"]) {
      [footer addObject:[self text:@"resolutionFromCore" replacing:@"{core}" with:coreName]];
    } else {
      [footer addObject:[self text:@"resolutionDefaultNative"]];
    }
    if (!gameScope && hasGameOverride) {
      NSString *gameSel = [self selectedGbaRenderScaleForGame:YES];
      [footer addObject:[self text:@"resolutionGameKeepsOwn"
                         replacing:@"{value}"
                              with:[self gbaRenderScaleLabelForValue:gameSel]]];
    }
    [footer addObject:[self text:@"resolutionGbaRenderFooter"]];
    [footer addObject:[self text:@"resolutionAppliesNow"]];
    LibretroMenuSection *choices = [LibretroMenuSection sectionWithTitle:[self text:@"settingResolution"] rows:rows];
    choices.footer = [footer componentsJoinedByString:@" "];
    [sections addObject:choices];

    NSMutableArray<LibretroMenuRow *> *status = [NSMutableArray arrayWithObject:image];
    if (gameScope && hasGameOverride) {
      LibretroMenuRow *follow = [LibretroMenuRow rowWithTitle:[self text:@"resolutionUseCore"
                                                             replacing:@"{core}"
                                                                  with:coreName]
                                                       action:^(LibretroMenuPage *page) {
                                                         [weakSelf clearGbaRenderScaleForGame:YES page:page];
                                                       }];
      follow.identifier = @"libretro-resolution-use-core";
      [status addObject:follow];
    } else if (!gameScope && ![selected isEqualToString:@"1"]) {
      LibretroMenuRow *native = [LibretroMenuRow rowWithTitle:[self text:@"resolutionRestoreNative"]
                                                       action:^(LibretroMenuPage *page) {
                                                         [weakSelf clearGbaRenderScaleForGame:NO page:page];
                                                       }];
      native.identifier = @"libretro-resolution-restore-native";
      [status addObject:native];
    }
    [sections addObject:[LibretroMenuSection sectionWithTitle:nil rows:status]];
  } else {
    LibretroMenuRow *unsupported =
        [LibretroMenuRow rowWithTitle:[self text:@"resolutionUnsupported" replacing:@"{core}" with:coreName]
                               action:nil];
    unsupported.enabled = NO;
    unsupported.identifier = @"libretro-resolution-unsupported";
    LibretroMenuSection *internal = [LibretroMenuSection sectionWithTitle:[self text:@"settingResolution"]
                                                                     rows:@[ unsupported, image ]];
    // A core with the option that does not apply to the way it draws now
    // (PPSSPP in software rendering) is told apart from one without it.
    BOOL inapplicable = [self inapplicableResolutionKeyWithOptions:options] != nil;
    internal.footer = [self text:inapplicable ? @"resolutionInapplicableFooter" : @"resolutionUnsupportedFooter"
                       replacing:@"{core}"
                            with:coreName];
    [sections addObject:internal];
  }

  // Image enlargement: the existing Screen format, Screen layout (DS / 3DS)
  // and Shaders pages, and the catalogue's upscaling shaders.
  NSMutableArray<LibretroMenuRow *> *enlargement = [NSMutableArray array];
  NSSet<NSString *> *kept = [NSSet setWithArray:@[
    @"libretro-menu-screen-format", @"libretro-menu-screen-layout", @"libretro-menu-shaders",
    @"libretro-menu-video-metal"
  ]];
  for (LibretroMenuRow *row in [_frontendMenu rootRows] ?: @[]) {
    if (![kept containsObject:row.identifier]) continue;
    if (!_screensAndShadersAvailable) row.enabled = NO;
    [enlargement addObject:row];
  }
  LibretroMenuRow *upscaling = [LibretroMenuRow
      rowWithTitle:[self text:@"resolutionUpscalingShaders"]
            action:^(LibretroMenuPage *page) {
              LibretroSession *session = weakSelf;
              if (session == nil) return;
              LibretroMenuPage *next = [session->_frontendMenu shaderCategoryPage:@"upscaling"];
              if (next != nil) {
                [page push:next];
              } else {
                [session showStatus:[session text:@"shaderCatalogUnavailable"]];
              }
            }];
  upscaling.disclosure = YES;
  upscaling.enabled = _screensAndShadersAvailable;
  upscaling.identifier = @"libretro-resolution-upscaling-shaders";
  [enlargement addObject:upscaling];
  LibretroMenuSection *enlarge = [LibretroMenuSection sectionWithTitle:[self text:@"resolutionEnlargement"]
                                                                  rows:enlargement];
  enlarge.footer = _screensAndShadersAvailable ? [self text:@"resolutionEnlargementFooter"]
                                               : [self text:@"shaderUnavailable"];
  [sections addObject:enlarge];

  // Filtering: the same switch as "Smooth picture" of the main menu.
  LibretroMenuRow *smooth = [LibretroMenuRow toggleWithTitle:[self text:@"smoothing"]
                                                          on:_smooth
                                                      toggle:^(__unused LibretroMenuPage *page, BOOL on) {
                                                        [weakSelf setSmoothing:on];
                                                      }];
  smooth.identifier = @"libretro-resolution-smoothing";
  LibretroMenuSection *filtering = [LibretroMenuSection sectionWithTitle:[self text:@"resolutionFiltering"]
                                                                    rows:@[ smooth ]];
  filtering.footer = [self text:@"resolutionFilteringFooter"];
  [sections addObject:filtering];

  // MetalFX upscaling: the core's choice, shown for every core.
  LibretroMenuRow *metalFX = [LibretroMenuRow toggleWithTitle:[self text:@"metalFXUpscaling"]
                                                           on:_metalFX
                                                       toggle:^(LibretroMenuPage *page, BOOL on) {
                                                         [weakSelf setMetalFX:on];
                                                         [page rebuild];
                                                       }];
  metalFX.identifier = @"libretro-resolution-metalfx";
  metalFX.enabled = _screensAndShadersAvailable && _presenter.metalFXSupported;
  metalFX.detail = [self metalFXStatusText];
  LibretroMenuSection *upscaler = [LibretroMenuSection sectionWithTitle:nil rows:@[ metalFX ]];
  upscaler.footer = _screensAndShadersAvailable ? [self text:@"metalFXFooter"] : [self text:@"shaderUnavailable"];
  [sections addObject:upscaler];
  return sections;
}

/// "Smooth picture": linear or nearest sampling of the enlarged picture,
/// for every game.
- (void)setSmoothing:(BOOL)on {
  _smooth = on;
  _presenter.smooth = on;
  _vulkan.smooth = on;
  [NSUserDefaults.standardUserDefaults setBool:on forKey:@"libretro.smooth"];
  [self requestRedraw];
}

#pragma mark - MetalFX upscaling (main thread)

/// The choice is kept per core: it suits 3D cores far more than pixel art.
- (NSString *)metalFXDefaultsKey {
  NSString *core = _configuration.coreId.length > 0 ? _configuration.coreId : (_host.libraryName ?: @"");
  return [kMetalFXDefaultsPrefix stringByAppendingString:core];
}

/// Why the choice has no effect right now; nil when it applies.
- (nullable NSString *)metalFXStatusText {
  if (_presenter == nil || !_presenter.metalFXSupported) return [self text:@"metalFXUnavailable"];
  if (!_metalFX) return nil;
  if (_presenter.activePresetIdentifier != nil) return [self text:@"metalFXShaderActive"];
  if (_metalFXSuspended) return [self text:@"metalFXPaused"];
  return nil;
}

- (void)setMetalFX:(BOOL)on {
  if (_presenter == nil || !_presenter.metalFXSupported) return;
  _metalFX = on;
  [NSUserDefaults.standardUserDefaults setBool:on forKey:[self metalFXDefaultsKey]];
  [_store setValue:(on ? @"metalfx" : @"standard")
            forKey:LibretroSettingVideoUpscaleMode
           console:_console
              game:nil];
  if (on && [self isGbaMgbaSession]) {
    NSString *storedScale = SettingString([_store storedValueForKey:LibretroSettingVideoGbaRenderScale
                                                            console:_console
                                                               game:nil]);
    if ([storedScale isEqualToString:@"1"]) {
      [_store setValue:@"screen" forKey:LibretroSettingVideoGbaRenderScale console:_console game:nil];
    }
  }
  [self applyVideoSettings];
  [_journal note:[NSString stringWithFormat:@"[rb-metalfx] %@ for %@ (menu) suspended=%d shader=%@",
    on ? @"enabled" : @"disabled", _configuration.coreId ?: @"", _metalFXSuspended,
    _presenter.activePresetIdentifier ?: @"none"]];
  [self requestRedraw];
  if (on) [self measureMetalFX];
}

/// Only a Critical thermal state pauses MetalFX, at once; it resumes
/// kMetalFXResumeSeconds after the state drops below Critical. Serious is
/// common on a warm iPhone (the DS session of IPA 825 was Serious from its
/// start and never showed MetalFX, which costs about 2 ms of GPU there), and
/// the user's choice wins over Low Power Mode.
static BOOL LibretroMetalFXMustPause(NSProcessInfo *info) {
  return info.thermalState >= NSProcessInfoThermalStateCritical;
}

- (void)metalFXConditionsChanged:(NSNotification *)notification {
  __weak LibretroSession *weakSelf = self;
  dispatch_async(dispatch_get_main_queue(), ^{
    [weakSelf updateMetalFXSuspension];
  });
}

- (void)updateMetalFXSuspension {
  NSProcessInfo *info = NSProcessInfo.processInfo;
  const NSProcessInfoThermalState thermal = info.thermalState;
  const BOOL lowPower = info.lowPowerModeEnabled;
  if (LibretroMetalFXMustPause(info)) {
    _metalFXResumeToken++;
    if (!_metalFXSuspended) {
      _metalFXSuspended = YES;
      _presenter.metalFXSuspended = YES;
      [_journal note:[NSString stringWithFormat:@"[rb-metalfx] bypass reason=thermal thermal=%ld low_power=%d enabled=%d",
        (long)thermal, lowPower, _metalFX]];
    }
    return;
  }
  if (!_metalFXSuspended) return;
  const NSUInteger token = ++_metalFXResumeToken;
  __weak LibretroSession *weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kMetalFXResumeSeconds * (int64_t)NSEC_PER_SEC),
                 dispatch_get_main_queue(), ^{
    LibretroSession *session = weakSelf;
    if (session == nil || token != session->_metalFXResumeToken) return;
    NSProcessInfo *now = NSProcessInfo.processInfo;
    if (LibretroMetalFXMustPause(now)) return;
    session->_metalFXSuspended = NO;
    session->_presenter.metalFXSuspended = NO;
    [session->_journal note:[NSString stringWithFormat:@"[rb-metalfx] resumed after %llds thermal=%ld enabled=%d",
      (long long)kMetalFXResumeSeconds, (long)now.thermalState, session->_metalFX]];
  });
}

/// After MetalFX is switched on in the menu: the last frame's GPU time with
/// MetalFX and with the standard picture, in the session journal.
- (void)measureMetalFX {
  [self measureMetalFXWithCompletion:nil];
}

- (void)measureMetalFXWithCompletion:(nullable dispatch_block_t)completion {
  if (!_loaded || !_screensAndShadersAvailable) {
    if (completion != nil) completion();
    return;
  }
  __weak LibretroSession *weakSelf = self;
  [self enqueue:^{
    LibretroSession *session = weakSelf;
    if (session == nil) return;
    [session->_condition lock];
    const BOOL active = !session->_backgroundPaused && !session->_stopRequested;
    [session->_condition unlock];
    if (!active) return;
    const BOOL gl = session->_gl != nil;
    if (gl) dispatch_semaphore_wait(session->_glFrameSemaphore, DISPATCH_TIME_FOREVER);
    NSDictionary<NSString *, NSNumber *> *times = [session->_presenter measureMetalFXGPUTime:kShaderMeasureIterations];
    if (gl) dispatch_semaphore_signal(session->_glFrameSemaphore);
    if (times != nil) {
      [session->_journal note:[NSString stringWithFormat:@"[rb-metalfx] gpu_ms metalfx=%.3f standard=%.3f "
                                                         @"redraws=%lu texture_bytes=%lu",
        times[@"metalfx"].doubleValue, times[@"standard"].doubleValue, (unsigned long)kShaderMeasureIterations,
        (unsigned long)session->_presenter.metalFXTextureBytes]];
    } else {
      [session->_journal note:[NSString stringWithFormat:@"[rb-metalfx] gpu_ms not measured reason=%@",
        session->_presenter.metalFXFailureCode ?: @"no-frame-or-shader"]];
    }
    // The scalers now exist: redraw immediately so the paused picture behind
    // the menu and the live output dimensions reflect the new scaler at once.
    [session redrawLastFrameIfPaused];
    dispatch_async(dispatch_get_main_queue(), ^{
      if (completion != nil) completion();
    });
  }];
}

#pragma mark - Menu (main thread)

- (LibretroNetplayMenu *)ensureNetplayMenu {
  if (_netplayMenu == nil) {
    __weak LibretroSession *weakSelf = self;
    _netplayMenu = [[LibretroNetplayMenu alloc]
         initWithEngine:_netplay
                 coreId:_configuration.coreId ?: @""
               coreName:_host.libraryName ?: @""
            coreVersion:_host.libraryVersion ?: @""
               gameName:_configuration.gameTitle ?: @""
             contentCRC:_contentCRC
                   text:^NSString *(NSString *key) {
                     return [weakSelf text:key];
                   }
        buttonHiddenState:^BOOL {
          LibretroSession *session = weakSelf;
          return session != nil ? session->_netplayButtonHidden : NO;
        }
          setButtonHidden:^(BOOL hidden) {
            [weakSelf setNetplayButtonHidden:hidden];
          }
               showStatus:^(NSString *message) {
                 [weakSelf showStatus:message];
               }];
  }
  return _netplayMenu;
}

- (void)setNetplayButtonHidden:(BOOL)hidden {
  _netplayButtonHidden = hidden;
  _controller.netplayButtonHidden = hidden;
  [NSUserDefaults.standardUserDefaults setBool:hidden forKey:@"libretro.netplayButtonHidden"];
  [_journal note:[NSString stringWithFormat:@"netplay: HUD button %@", hidden ? @"hidden" : @"visible"]];
}

- (void)openNetplaySheet {
  if (_menu != nil || !_loaded || _controller == nil || _editingControls || _menuPausePending || _closing) return;
  if (_controller.presentedViewController != nil) return;
  if (_fastForwardHeld) {
    _fastForwardHeld = NO;
    [self setFastForward:NO];
  }
  [_controller.overlay releaseAllTouches];
  [self setMenuPaused:YES];
  [_translationSession setPaused:YES];
  [_input reset];
  __weak LibretroSession *weakSelf = self;
  LibretroMenuPage *netplayRoot = [[self ensureNetplayMenu] rootPage];
  netplayRoot.closeTitle = [self text:@"resume"];
  netplayRoot.closeHandler = ^{
    [weakSelf closeMenu];
  };
  LibretroMenuNavigationController *navigation =
      [[LibretroMenuNavigationController alloc] initWithRootViewController:netplayRoot];
  navigation.modalPresentationStyle = UIModalPresentationOverFullScreen;
  navigation.modalInPresentation = YES;
  navigation.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
  _menu = navigation;
  [_controller presentViewController:navigation animated:YES completion:nil];
  [RBMenuGamepadNavigator attachToMenuRoot:navigation onRequestClose:^{
    [weakSelf closeMenu];
  }];
}

- (void)openMenu {
  if (_menu != nil || !_loaded || _controller == nil || _editingControls || _menuPausePending) return;
  if (_controller.presentedViewController != nil) return;
  // Ask rcheevos on the emulation thread so repeated menu pauses cannot act
  // as frame advance in Hardcore. System backgrounding remains unconditional.
  _menuPausePending = YES;
  __weak LibretroSession *weakSelf = self;
  __weak LibretroGameViewController *owner = _controller;
  [self enqueue:^{
    LibretroSession *session = weakSelf;
    if (session == nil) return;
    BOOL allowed = session->_achievements == nil || [session->_achievements canPause];
    dispatch_async(dispatch_get_main_queue(), ^{
      LibretroSession *active = weakSelf;
      if (active == nil) return;
      active->_menuPausePending = NO;
      if (owner == nil || active->_controller != owner || active->_closing) return;
      if (allowed) [active presentMenuAfterPauseApproval];
      else [active showStatus:[active achievementNotice:@"hardcorePause"]];
    });
  }];
}

- (void)presentMenuAfterPauseApproval {
  if (_menu != nil || !_loaded || _controller == nil || _editingControls || _closing) return;
  if (_controller.presentedViewController != nil) return;
  if (_fastForwardHeld) {
    _fastForwardHeld = NO;
    [self setFastForward:NO];
  }
  [_controller.overlay releaseAllTouches];
  [self setMenuPaused:YES];
  [_translationSession setPaused:YES];
  [_journal note:[NSString stringWithFormat:@"menu: opened after frame %llu",
                                            (unsigned long long)atomic_load(&_perfFrames)]];
  [_input reset];
  // Skins are listed again at each opening; the frontend pages live as long
  // as this menu.
  _availableSkins = nil;
  _frontendMenu = [[LibretroFrontendMenu alloc] initWithHost:self];
  __weak LibretroSession *weakSelf = self;
  LibretroMenuPage *root = [[LibretroMenuPage alloc] initWithTitle:_configuration.gameTitle ?: @""
                                                           builder:^NSArray<LibretroMenuSection *> * {
                                                             return [weakSelf rootSections];
                                                           }];
  root.closeTitle = [self text:@"resume"];
  root.closeHandler = ^{
    [weakSelf closeMenu];
  };
  // Follows the game's orientations (portrait and landscape).
  LibretroMenuNavigationController *navigation =
      [[LibretroMenuNavigationController alloc] initWithRootViewController:root];
  navigation.modalPresentationStyle = UIModalPresentationOverFullScreen;
  navigation.modalInPresentation = YES;
  navigation.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
  _menu = navigation;
  [_controller presentViewController:navigation animated:YES completion:nil];
  [RBMenuGamepadNavigator attachToMenuRoot:navigation onRequestClose:^{
    [weakSelf closeMenu];
  }];
}

- (void)closeMenu {
  UINavigationController *menu = _menu;
  if (menu == nil) return;
  [RBMenuGamepadNavigator detachFromMenuRoot:menu];
  [menu dismissViewControllerAnimated:YES
                           completion:^{
                             self->_menu = nil;
                             self->_frontendMenu = nil;
                             [self setMenuPaused:NO];
                             [self->_translationSession setPaused:NO];
                             [self->_journal note:@"menu: closed, the game resumes"];
                           }];
}

- (NSArray<LibretroMenuSection *> *)rootSections {
  __weak LibretroSession *weakSelf = self;
  NSMutableArray<LibretroMenuSection *> *sections = [NSMutableArray array];

  LibretroMenuRow *resume = [LibretroMenuRow rowWithTitle:[self text:@"resume"]
                                                   action:^(__unused LibretroMenuPage *page) {
                                                     [weakSelf closeMenu];
                                                   }];
  resume.identifier = @"libretro-menu-resume";
  LibretroMenuRow *reset = [LibretroMenuRow
      rowWithTitle:[self text:@"reset"]
            action:^(LibretroMenuPage *page) {
              LibretroSession *session = weakSelf;
              if (session == nil) return;
              [page confirmWithTitle:[session text:@"reset"]
                             message:[session text:@"resetConfirm"]
                              action:[session text:@"reset"]
                         cancelTitle:[session text:@"cancel"]
                         destructive:YES
                             handler:^{
                               LibretroCoreHost *host = session->_host;
                               LibretroAchievements *achievements = session->_achievements;
                               [session enqueue:^{
                                 [host resetContent];
                                 [achievements resetGame];
                                 [session->_netplay notifyContentReset];
                               }];
                               [session closeMenu];
                             }];
            }];
  [sections addObject:[LibretroMenuSection sectionWithTitle:nil rows:@[ resume, reset ]]];

  LibretroMenuRow *save = [LibretroMenuRow rowWithTitle:[self text:@"saveState"]
                                                 action:^(LibretroMenuPage *page) {
                                                   [page push:[weakSelf statePage:YES]];
                                                 }];
  save.disclosure = YES;
  LibretroMenuRow *load = [LibretroMenuRow rowWithTitle:[self text:@"loadState"]
                                                 action:^(LibretroMenuPage *page) {
                                                   [page push:[weakSelf statePage:NO]];
                                                 }];
  load.disclosure = YES;
  load.enabled = !_host.hardcoreRestrictionsEnabled;
  if (!load.enabled) load.detail = [self achievementNotice:@"hardcoreBlocked"];
  [sections addObject:[LibretroMenuSection sectionWithTitle:nil rows:@[ save, load ]]];

  LibretroNetplayStatus *npStatus = [_netplay statusSnapshot];
  LibretroMenuRow *netplayRow = [LibretroMenuRow
      rowWithTitle:[self text:@"netplay"]
            action:^(LibretroMenuPage *page) {
              LibretroSession *session = weakSelf;
              if (session != nil) [page push:[[session ensureNetplayMenu] rootPage]];
            }];
  netplayRow.disclosure = YES;
  netplayRow.identifier = @"libretro-menu-netplay";
  if (npStatus.state == LibretroNetplayStateHosting) {
    netplayRow.detail = [self text:@"netplayStatusHosting"];
  } else if (npStatus.state == LibretroNetplayStateConnected) {
    netplayRow.detail = npStatus.pingMs >= 0
                            ? [NSString stringWithFormat:@"%@ · %ld ms", [self text:@"netplayStatusConnected"],
                                                         (long)npStatus.pingMs]
                            : [self text:@"netplayStatusConnected"];
  } else if (npStatus.state == LibretroNetplayStateConnecting) {
    netplayRow.detail = [self text:@"netplayStatusConnecting"];
  }
  LibretroMenuRow *netplayButtonRow = [LibretroMenuRow
      toggleWithTitle:[self text:@"netplayButton"]
                   on:!_netplayButtonHidden
               toggle:^(__unused LibretroMenuPage *page, BOOL on) {
                 [weakSelf setNetplayButtonHidden:!on];
               }];
  netplayButtonRow.identifier = @"libretro-netplay-button-toggle";
  LibretroMenuSection *netplaySection =
      [LibretroMenuSection sectionWithTitle:nil rows:@[ netplayRow, netplayButtonRow ]];
  netplaySection.footer = [self text:@"netplayButtonFooter"];
  [sections addObject:netplaySection];

  if (_diskCount > 1) {
    LibretroMenuRow *disc = [LibretroMenuRow rowWithTitle:[self text:@"changeDisc"]
                                                   action:^(LibretroMenuPage *page) {
                                                     [page push:[weakSelf diskPage]];
                                                   }];
    disc.detail = [self text:@"disc" replacing:@"{number}" with:@(_diskIndex + 1).stringValue];
    disc.disclosure = YES;
    [sections addObject:[LibretroMenuSection sectionWithTitle:nil rows:@[ disc ]]];
  }

  LibretroMenuRow *touch = [LibretroMenuRow toggleWithTitle:[self text:@"touchControls"]
                                                         on:_touchControls
                                                     toggle:^(__unused LibretroMenuPage *page, BOOL on) {
                                                       LibretroSession *session = weakSelf;
                                                       if (session == nil) return;
                                                       session->_touchControls = on;
                                                       session->_controller.touchControlsEnabled = on;
                                                       [NSUserDefaults.standardUserDefaults
                                                           setBool:on
                                                            forKey:@"libretro.touchControls"];
                                                     }];
  LibretroMenuRow *smooth = [LibretroMenuRow toggleWithTitle:[self text:@"smoothing"]
                                                          on:_smooth
                                                      toggle:^(__unused LibretroMenuPage *page, BOOL on) {
                                                        [weakSelf setSmoothing:on];
                                                      }];
  LibretroMenuRow *fast = [LibretroMenuRow toggleWithTitle:[self text:@"fastForward"]
                                                        on:atomic_load(&_fastForward)
                                                    toggle:^(__unused LibretroMenuPage *page, BOOL on) {
                                                      LibretroSession *session = weakSelf;
                                                      if (session == nil) return;
                                                      session->_fastForwardHeld = NO;
                                                      [session setFastForward:on];
                                                    }];
  // Skins, screen format, screen layout (DS / 3DS), shaders and controls
  // first (LibretroFrontendMenu), then the existing display toggles.
  NSMutableArray<LibretroMenuRow *> *displayRows = [NSMutableArray array];
  if (_frontendMenu != nil) [displayRows addObjectsFromArray:[_frontendMenu rootRows]];
  [displayRows addObjectsFromArray:@[ touch, smooth, fast ]];
  LibretroMenuSection *display = [LibretroMenuSection sectionWithTitle:[self text:@"display"] rows:displayRows];
  [sections addObject:display];

  NSMutableArray<LibretroMenuRow *> *extras = [NSMutableArray array];
  // Every core has the "Resolution and picture" page (Build 455), even one
  // without curated settings.
  LibretroMenuRow *settings = [LibretroMenuRow rowWithTitle:[self text:@"coreSettings"]
                                                     action:^(LibretroMenuPage *page) {
                                                       [page push:[weakSelf settingsPage]];
                                                     }];
  settings.disclosure = YES;
  settings.identifier = @"libretro-menu-core-settings";
  [extras addObject:settings];
  LibretroMenuRow *cheats = [LibretroMenuRow rowWithTitle:[self text:@"cheats"]
                                                   action:^(LibretroMenuPage *page) {
                                                     [page push:[weakSelf cheatsPage]];
                                                   }];
  cheats.disclosure = YES;
  cheats.enabled = !_host.hardcoreRestrictionsEnabled;
  if (!cheats.enabled) cheats.detail = [self achievementNotice:@"hardcoreBlocked"];
  NSUInteger enabledCheats = _cheatMenu.enabledCount;
  if (enabledCheats > 0) cheats.detail = @(enabledCheats).stringValue;
  [extras addObject:cheats];
  LibretroMenuRow *textures = [self hdTexturesRow];
  if (textures != nil) [extras addObject:textures];
  NSString *translationGameId =
      _configuration.gameKey.length > 0 ? _configuration.gameKey : _configuration.gameTitle;
  LibretroMenuRow *translationRow = [LibretroMenuRow
      rowWithTitle:RBTranslationMenuTitle([self uiLocale])
            action:^(LibretroMenuPage *page) {
              LibretroSession *session = weakSelf;
              if (session == nil || session->_translationSession == nil) return;
              UIViewController *vc = [session->_translationSession
                  makeSettingsViewControllerWithOnDismiss:nil
                                         onCloseAndResume:^{
                                           [weakSelf closeMenu];
                                         }];
              [page.navigationController pushViewController:vc animated:YES];
            }];
  translationRow.disclosure = YES;
  translationRow.identifier = @"libretro-menu-auto-translation";
  translationRow.detail = RBTranslationMenuSummary(translationGameId, [self uiLocale]);
  [extras addObject:translationRow];
  LibretroMenuRow *recordingRow = [LibretroMenuRow
      rowWithTitle:RBRecordingMenuTitle([self uiLocale])
            action:^(LibretroMenuPage *page) {
              LibretroSession *session = weakSelf;
              if (session == nil) return;
              UIViewController *vc = [RBRecordingMenuViewController
                  controllerForEngine:@"Libretro"
                               locale:[session uiLocale]
                     onCloseAndResume:^{ [weakSelf closeMenu]; }];
              [page.navigationController pushViewController:vc animated:YES];
            }];
  recordingRow.disclosure = YES;
  recordingRow.identifier = @"libretro-menu-recording";
  recordingRow.detail = RBRecordingMenuSummary([self uiLocale]);
  [extras addObject:recordingRow];
  if (_achievements != nil && [_achievementSession[@"enabled"] boolValue]) {
    LibretroMenuRow *achievementsRow = [LibretroMenuRow
        rowWithTitle:RBAchievementMenuTitle([self uiLocale])
              action:^(LibretroMenuPage *page) {
                LibretroSession *session = weakSelf;
                if (session == nil || session->_achievements == nil) return;
                NSArray<NSDictionary *> *items = [session->_achievements snapshotAchievementItems];
                UIViewController *vc = RBAchievementCreateListController(
                    session->_configuration.gameTitle ?: @"", nil, items, [session uiLocale], ^{
                      [weakSelf closeMenu];
                    });
                [page.navigationController pushViewController:vc animated:YES];
              }];
    achievementsRow.disclosure = YES;
    achievementsRow.identifier = @"libretro-menu-achievements";
    if (_achievements.gameLoaded && _achievements.totalCount > 0) {
      achievementsRow.detail =
          [NSString stringWithFormat:@"%u/%u", _achievements.unlockedCount, _achievements.totalCount];
    }
    [extras addObject:achievementsRow];
  }
  [sections addObject:[LibretroMenuSection sectionWithTitle:nil rows:extras]];

  LibretroMenuRow *performance = [LibretroMenuRow toggleWithTitle:[self text:@"performanceOverlay"]
                                                               on:_performanceOverlay
                                                           toggle:^(__unused LibretroMenuPage *page, BOOL on) {
                                                             LibretroSession *session = weakSelf;
                                                             if (session == nil) return;
                                                             [session setPerformanceOverlay:on];
                                                             [NSUserDefaults.standardUserDefaults
                                                                 setBool:on
                                                                  forKey:@"libretro.performanceOverlay"];
                                                           }];
  performance.identifier = @"libretro-performance-overlay-toggle";
  LibretroMenuSection *performanceSection = [LibretroMenuSection sectionWithTitle:nil rows:@[ performance ]];
  performanceSection.footer = [self text:@"performanceOverlayFooter"];
  [sections addObject:performanceSection];

  // Developer diagnostics of the touch chain (finger, control, command sent,
  // state the core read): a lit button is never taken as proof.
  LibretroMenuRow *diagnostics = [LibretroMenuRow toggleWithTitle:[self text:@"touchDiagnostics"]
                                                               on:_touchDiagnostics
                                                           toggle:^(__unused LibretroMenuPage *page, BOOL on) {
                                                             LibretroSession *session = weakSelf;
                                                             if (session == nil) return;
                                                             session->_touchDiagnostics = on;
                                                             session->_controller.touchDiagnosticsEnabled = on;
                                                             [NSUserDefaults.standardUserDefaults
                                                                 setBool:on
                                                                  forKey:@"libretro.touchDiagnostics"];
                                                           }];
  diagnostics.identifier = @"libretro-touch-diagnostics-toggle";
  LibretroMenuSection *diagnosticsSection = [LibretroMenuSection sectionWithTitle:nil rows:@[ diagnostics ]];
  diagnosticsSection.footer = [self text:@"touchDiagnosticsFooter"];
  [sections addObject:diagnosticsSection];

  LibretroMenuRow *quit = [LibretroMenuRow
      rowWithTitle:[self text:@"quit"]
            action:^(LibretroMenuPage *page) {
              LibretroSession *session = weakSelf;
              if (session == nil) return;
              [page confirmWithTitle:[session text:@"quit"]
                             message:[session text:@"quitConfirm"]
                              action:[session text:@"quit"]
                         cancelTitle:[session text:@"cancel"]
                         destructive:YES
                             handler:^{
                               session->_menu.view.userInteractionEnabled = NO;
                               [session stopWithCompletion:nil];
                             }];
            }];
  quit.destructive = YES;
  quit.identifier = @"libretro-menu-quit";
  [sections addObject:[LibretroMenuSection sectionWithTitle:nil rows:@[ quit ]]];
  return sections;
}

- (LibretroMenuPage *)statePage:(BOOL)saving {
  __weak LibretroSession *weakSelf = self;
  NSString *title = [self text:saving ? @"saveState" : @"loadState"];
  return [[LibretroMenuPage alloc]
      initWithTitle:title
            builder:^NSArray<LibretroMenuSection *> * {
              LibretroSession *session = weakSelf;
              if (session == nil) return @[];
              NSDateFormatter *formatter = [NSDateFormatter new];
              formatter.locale = [NSLocale localeWithLocaleIdentifier:session->_configuration.uiLocale ?: @"en"];
              formatter.dateStyle = NSDateFormatterShortStyle;
              formatter.timeStyle = NSDateFormatterShortStyle;
              NSMutableArray<LibretroMenuRow *> *rows = [NSMutableArray array];
              for (NSInteger slot = 1; slot <= kStateSlots; slot++) {
                NSString *path = [session->_host statePathForSlot:slot];
                NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
                NSDate *date = attributes.fileModificationDate;
                NSString *name = [session text:@"slot" replacing:@"{number}" with:@(slot).stringValue];
                LibretroMenuRow *row = [LibretroMenuRow
                    rowWithTitle:name
                          action:^(__unused LibretroMenuPage *page) {
                            [session performState:saving slot:slot];
                          }];
                row.detail = date != nil ? [formatter stringFromDate:date] : [session text:@"emptySlot"];
                row.enabled = saving || (date != nil && !session->_host.hardcoreRestrictionsEnabled);
                [rows addObject:row];
              }
              return @[ [LibretroMenuSection sectionWithTitle:nil rows:rows] ];
            }];
}

- (void)performState:(BOOL)saving slot:(NSInteger)slot {
  LibretroCoreHost *host = _host;
  __weak LibretroSession *weakSelf = self;
  [self enqueue:^{
    NSError *error = nil;
    BOOL hardcoreBlocked = !saving && host.hardcoreRestrictionsEnabled;
    BOOL ok = saving ? [host saveStateToSlot:slot error:&error] : [host loadStateFromSlot:slot error:&error];
    if (!ok) NSLog(@"[Libretro] state %@ slot %ld failed: %@", saving ? @"save" : @"load", (long)slot, error);
    dispatch_async(dispatch_get_main_queue(), ^{
      LibretroSession *session = weakSelf;
      if (session == nil) return;
      NSString *number = @(slot).stringValue;
      NSString *message = ok ? [session text:saving ? @"stateSaved" : @"stateLoaded" replacing:@"{number}" with:number]
                             : hardcoreBlocked ? [session achievementNotice:@"hardcoreBlocked"] : [session text:@"stateFailed"];
      [session closeMenu];
      [session showStatus:message];
    });
  }];
}

- (LibretroMenuPage *)diskPage {
  __weak LibretroSession *weakSelf = self;
  return [[LibretroMenuPage alloc]
      initWithTitle:[self text:@"changeDisc"]
            builder:^NSArray<LibretroMenuSection *> * {
              LibretroSession *session = weakSelf;
              if (session == nil) return @[];
              NSMutableArray<LibretroMenuRow *> *rows = [NSMutableArray array];
              for (unsigned disk = 0; disk < session->_diskCount; disk++) {
                NSString *number = @(disk + 1).stringValue;
                NSString *name = [session text:@"disc" replacing:@"{number}" with:number];
                LibretroMenuRow *row = [LibretroMenuRow
                    rowWithTitle:name
                          action:^(__unused LibretroMenuPage *page) {
                            LibretroCoreHost *host = session->_host;
                            [session enqueue:^{
                              BOOL changed = [host selectDisk:disk];
                              [session refreshDiskSnapshot];
                              dispatch_async(dispatch_get_main_queue(), ^{
                                [session closeMenu];
                                if (changed) {
                                  [session showStatus:[session text:@"discChanged"
                                                          replacing:@"{number}"
                                                               with:number]];
                                }
                              });
                            }];
                          }];
                NSString *label = disk < session->_diskLabels.count ? session->_diskLabels[disk] : @"";
                if (label.length > 0) row.detail = label;
                row.checked = disk == session->_diskIndex;
                [rows addObject:row];
              }
              return @[ [LibretroMenuSection sectionWithTitle:nil rows:rows] ];
            }];
}

/// Curated settings the core declares, without the options NeoStation
/// locks for this session (DS / 3DS screen layout and pointer): those are
/// read-only and never offered.
- (NSArray<NSDictionary *> *)availableSettings {
  NSMutableSet<NSString *> *declared = [NSMutableSet set];
  for (LibretroCoreOption *option in _host.options.options) [declared addObject:option.key];
  NSMutableArray<NSDictionary *> *available = [NSMutableArray array];
  for (NSDictionary *setting in _configuration.coreSettings) {
    NSString *key = [setting[@"key"] isKindOfClass:NSString.class] ? setting[@"key"] : nil;
    if (key == nil || ![declared containsObject:key] || [_host.options isLockedKey:key]) continue;
    [available addObject:setting];
  }
  return available;
}

- (NSString *)currentValueForKey:(NSString *)key {
  const char *value = [_host.options valueForKey:key.UTF8String];
  return value != NULL ? [NSString stringWithUTF8String:value] : @"";
}

- (LibretroMenuPage *)settingsPage {
  __weak LibretroSession *weakSelf = self;
  LibretroMenuPage *page = [[LibretroMenuPage alloc]
      initWithTitle:[self text:@"coreSettings"]
            builder:^NSArray<LibretroMenuSection *> * {
              LibretroSession *session = weakSelf;
              if (session == nil) return @[];
              LibretroMenuRow *resolution = [LibretroMenuRow rowWithTitle:[session text:@"resolutionPage"]
                                                                   action:^(LibretroMenuPage *page) {
                                                                     [page push:[session resolutionPage]];
                                                                   }];
              LibretroResolutionCapability *capability = [session resolutionCapability];
              resolution.detail =
                  capability != nil
                      ? [session resolutionLabelForValue:[session->_host.options currentValueForKey:capability.key]
                                              capability:capability]
                      : [session text:@"resolutionNative"];
              resolution.disclosure = YES;
              resolution.identifier = @"libretro-menu-resolution";
              NSMutableArray<LibretroMenuSection *> *sections =
                  [NSMutableArray arrayWithObject:[LibretroMenuSection sectionWithTitle:nil rows:@[ resolution ]]];
              NSMutableArray<LibretroMenuRow *> *rows = [NSMutableArray array];
              for (NSDictionary *setting in [session availableSettings]) {
                NSString *key = setting[@"key"];
                NSString *current = [session currentValueForKey:key];
                NSArray *values = [setting[@"values"] isKindOfClass:NSArray.class] ? setting[@"values"] : @[];
                NSString *detail = current;
                for (NSDictionary *value in values) {
                  if ([value[@"value"] isEqual:current] && [value[@"label"] isKindOfClass:NSString.class]) {
                    detail = value[@"label"];
                  }
                }
                LibretroMenuRow *row = [LibretroMenuRow
                    rowWithTitle:[setting[@"label"] isKindOfClass:NSString.class] ? setting[@"label"] : key
                          action:^(LibretroMenuPage *page) {
                            [page push:[session choicePageForSetting:setting]];
                          }];
                row.detail = detail;
                row.disclosure = YES;
                [rows addObject:row];
              }
              if (rows.count > 0) {
                LibretroMenuSection *section = [LibretroMenuSection sectionWithTitle:nil rows:rows];
                section.footer = [session text:@"settingsRestartHint"];
                [sections addObject:section];
              }
              return sections;
            }];
  return page;
}

- (LibretroMenuPage *)choicePageForSetting:(NSDictionary *)setting {
  __weak LibretroSession *weakSelf = self;
  NSString *key = setting[@"key"];
  NSString *title = [setting[@"label"] isKindOfClass:NSString.class] ? setting[@"label"] : key;
  return [[LibretroMenuPage alloc]
      initWithTitle:title
            builder:^NSArray<LibretroMenuSection *> * {
              LibretroSession *session = weakSelf;
              if (session == nil) return @[];
              NSString *current = [session currentValueForKey:key];
              NSArray *values = [setting[@"values"] isKindOfClass:NSArray.class] ? setting[@"values"] : @[];
              NSMutableArray<LibretroMenuRow *> *rows = [NSMutableArray array];
              for (NSDictionary *value in values) {
                NSString *raw = [value[@"value"] isKindOfClass:NSString.class] ? value[@"value"] : nil;
                if (raw == nil) continue;
                NSString *label = [value[@"label"] isKindOfClass:NSString.class] ? value[@"label"] : raw;
                LibretroMenuRow *row = [LibretroMenuRow
                    rowWithTitle:label
                          action:^(LibretroMenuPage *page) {
                            [session->_host.options setValue:raw forKey:key persist:YES];
                            [page.navigationController popViewControllerAnimated:YES];
                          }];
                row.checked = [raw isEqualToString:current];
                [rows addObject:row];
              }
              return @[ [LibretroMenuSection sectionWithTitle:nil rows:rows] ];
            }];
}

// Build 486: "HD textures" for the cores that replace textures (PPSSPP,
// Azahar; Mupen64Plus-Next's GLideN64 since the N64 catalogue; Beetle PSX HW
// since the Build 489; Mesen's NES HD packs), the page shared by every embedded engine
// (neo_texture_catalog, created by name so this pod does not link it). Its
// switch is the core's own option for this game, written through the running
// store: the session would otherwise rewrite the game's options when it next
// saves them. Beetle's page also shows what the running core reports: its
// renderer and the textures it recognised and bound.
- (Class)hdTexturesPageClass {
  Class page = NSClassFromString(@"NeoTextureHDPage");
  return [page respondsToSelector:NSSelectorFromString(@"textureViewControllerWithOptions:")] ? page : nil;
}

- (nullable LibretroMenuRow *)hdTexturesRow {
  NSString *coreId = _configuration.coreId;
  if (![@[@"ppsspp", @"azahar", @"mupen64plus_next", @"mednafen_psx_hw", @"mesen"] containsObject:coreId ?: @""]) return nil;
  Class page = [self hdTexturesPageClass];
  SEL text = NSSelectorFromString(@"text:locale:");
  if (page == nil || ![page respondsToSelector:text] || _configuration.saveDirectory.length == 0 ||
      _configuration.optionsDirectory.length == 0 ||
      (([coreId isEqualToString:@"mupen64plus_next"] || [coreId isEqualToString:@"mesen"]) && _configuration.systemDirectory.length == 0)) return nil;
  NSString *title = ((NSString * (*)(id, SEL, NSString *, NSString *))objc_msgSend)(page, text, @"title", _configuration.uiLocale ?: @"en");
  __weak LibretroSession *weakSelf = self;
  LibretroMenuRow *row = [LibretroMenuRow rowWithTitle:title
                                                action:^(LibretroMenuPage *menuPage) {
                                                  [weakSelf openHDTexturesFrom:menuPage];
                                                }];
  row.disclosure = YES;
  row.identifier = @"libretro-menu-hd-textures";
  return row;
}

- (void)openHDTexturesFrom:(LibretroMenuPage *)menuPage {
  Class page = [self hdTexturesPageClass];
  if (page == nil) return;
  LibretroCoreOptions *options = _host.options;
  NSString *gameKey = _configuration.gameKey ?: @"";
  NSString *(^reader)(NSString *, NSString *) = ^NSString *(NSString *key, NSString *game) {
    if (![game isEqualToString:gameKey]) return nil;
    return [options nextLaunchValueForKey:key];
  };
  BOOL (^writer)(NSString *, NSString *, NSString *) = ^BOOL(NSString *key, NSString *value, NSString *game) {
    if (![game isEqualToString:gameKey]) return NO;
    // Read when the game starts: the change applies at its next launch.
    return [options setValue:value forKey:key game:YES applyNow:NO];
  };
  NSString *coreId = _configuration.coreId ?: @"";
  const BOOL n64 = [coreId isEqualToString:@"mupen64plus_next"];
  const BOOL beetle = [coreId isEqualToString:@"mednafen_psx_hw"];
  const BOOL mesen = [coreId isEqualToString:@"mesen"];
  NSMutableDictionary *arguments = [@{
    @"system": n64 ? @"n64" : beetle ? @"ps1" : mesen ? @"nes" : [_configuration.console isEqualToString:@"3ds"] ? @"3ds" : @"psp",
    @"engine": n64 ? @"mupen64plus" : beetle ? @"beetle" : coreId,
    // The running core: Mesen's page needs no engine change for this game.
    @"libretroCore": coreId,
    @"libretroSaves": _configuration.saveDirectory,
    @"libretroConfig": _configuration.optionsDirectory,
    @"libretroSystem": _configuration.systemDirectory ?: @"",
    @"gamePath": _configuration.contentPath ?: @"",
    @"gameKey": gameKey,
    @"title": _configuration.gameTitle ?: @"",
    @"inGame": @YES,
    @"locale": _configuration.uiLocale ?: @"en",
  } mutableCopy];
  if (options != nil) {
    arguments[@"sessionReader"] = reader;
    arguments[@"sessionWriter"] = writer;
  }
  if (beetle) {
    // The core's own report, never inferred from the installed pack.
    __weak LibretroSession *weakSelf = self;
    arguments[@"engineStatus"] = ^NSDictionary * {
      LibretroSession *session = weakSelf;
      return session ? [session beetleTextureStatus] : nil;
    };
  }
  UIViewController *controller = ((UIViewController * (*)(id, SEL, NSDictionary *))objc_msgSend)(
      page, NSSelectorFromString(@"textureViewControllerWithOptions:"), arguments);
  if (controller != nil) [menuPage.navigationController pushViewController:controller animated:YES];
}

/// Beetle PSX HW's texture replacement in this session: renderer obtained,
/// Track + Replace Textures as the running core received them, replacement
/// files it lists in its folder (by its rule, LibretroCoreHost) and textures
/// it reports bound so far, folder name.
- (NSDictionary *)beetleTextureStatus {
  LibretroCoreOptions *options = _host.options;
  BOOL replace = [[options currentValueForKey:@"beetle_psx_hw_replace_textures"] isEqualToString:@"enabled"] &&
                 [[options currentValueForKey:@"beetle_psx_hw_track_textures"] isEqualToString:@"enabled"];
  NSMutableDictionary *status = [@{@"renderer": _loadedRenderer ?: [self rendererName], @"replace": @(replace),
                                   @"applied": @(MAX(0, _host.hdTexturesApplied))} mutableCopy];
  const NSInteger recognized = self.beetleListedReplacements;
  if (recognized >= 0) status[@"recognized"] = @(recognized);
  NSString *name = _host.loadedContentPath.lastPathComponent.stringByDeletingPathExtension;
  if (name.length) status[@"folder"] = [name stringByAppendingString:@"-texture-replacements"];
  return status;
}

- (LibretroMenuPage *)cheatsPage {
  if (_cheatMenu == nil) {
    __weak LibretroSession *weakSelf = self;
    _cheatMenu = [[LibretroCheatMenu alloc] initWithDirectory:_configuration.cheatsDirectory
      console:_console core:_configuration.coreId ?: @"" contentPath:_host.loadedContentPath ?: _configuration.contentPath
      gameTitle:_configuration.gameTitle ?: @"" legacy:[_cheats copy] text:^NSString *(NSString *key) { return [weakSelf text:key] ?: key; }
      apply:^(NSArray<NSString *> *codes) {
        LibretroSession *session = weakSelf; if (!session) return;
        [session enqueue:^{
          [session->_host applyCheats:codes];
          [session->_journal note:[NSString stringWithFormat:@"cheats: applied %lu validated code programs", (unsigned long)codes.count]];
        }];
      }];
    _cheatMenu.uiLocale = [self uiLocale];
    _cheatMenu.fbneoCommand = ^(NSDictionary *request, void (^completion)(NSDictionary *, NSError *)) {
      LibretroSession *session = weakSelf;
      if (!session) {
        dispatch_async(dispatch_get_main_queue(), ^{
          if (completion) completion(nil, [NSError errorWithDomain:@"NeoStation.LibretroCheats" code:1
            userInfo:@{NSLocalizedDescriptionKey:@"The game session has ended"}]);
        });
        return;
      }
      [session enqueue:^{
        NSError *error = nil;
        NSDictionary *result = [session->_host performFBNeoCheatCommand:request error:&error];
        dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(result, error); });
      }];
    };
    _cheatMenu.diagnostic = ^(NSString *message) {
      LibretroSession *session = weakSelf; if (!session) return;
      [session->_journal note:[@"cheats: " stringByAppendingString:message]];
    };
  }
  return [_cheatMenu rootPage];
}

@end
