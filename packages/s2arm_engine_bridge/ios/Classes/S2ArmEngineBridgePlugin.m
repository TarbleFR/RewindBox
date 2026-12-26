// Host side of the embedded Switch 2 engine. Method channel neostation/s2arm_internal. See docs/s2arm-engine-bridge.md.
#import "S2ArmEngineBridgePlugin.h"
#import "S2ArmEngineLoaded.h"
#import "S2ArmGuestABI.h"
#import "S2ArmCodePages.h"
#import "S2ArmPackPlan.h"
#import "S2ArmJitSession.h"
#import "S2ArmGamePreparation.h"
#import "S2ArmGraphicsGeneration.h"
#import "S2ArmPrepareABI.h"
#import "S2ArmLaunchJournal.h"
#import "S2ArmSettings.h"
#import "S2ArmSessionMenu.h"
#import "S2ArmNupImport.h"

#import <UIKit/UIKit.h>
#import <copyfile.h>
#import <dlfcn.h>
#import <errno.h>
#import <mach/mach.h>
#import <malloc/malloc.h>
#import <os/proc.h>
#import <sys/clonefile.h>
#import <sys/mount.h>
#import <sys/stat.h>
#import <sys/sysctl.h>

static NSString *const kChannel = @"neostation/s2arm_internal";
static NSString *const kProgressMethod = @"prepareProgress";
// The engine's main sets these before it loads the runtime (host_main.c:450-452, study § 9.1).
static NSString *const kGcSegmentSize = @"2000000";
// MTL_SHADER_CACHE_SIZE bounds the per-app Metal compiler cache, which keeps compiled stage
// libraries between launches (iOS has no public way to save an MTLLibrary). The engine's main
// lowered it to 64 MiB. A Mario Kart World session compiles about 4,000 stage libraries; on the
// submit thread one took 1 ms (p10) or 180 to 580 ms (p50 to p90): answered by the cache or not.
// 1 GiB is the default and the largest value Metal honours, by a third-party disassembly of
// macOS's Metal (a larger value is clamped to it; 0 turns the cache off); iOS is not verified.
static NSString *const kShaderCacheSize = @"1073741824";
static NSTimeInterval const kHelperConnectTimeout = 30.0;
static NSTimeInterval const kAttachTimeout = 600.0;   // first use may mount a DDI, as for the RPCS3 helper
static NSTimeInterval const kCompletionTimeout = 120.0;
static uint64_t const kBootQuiesceNs = 2000000000ull;   // 2 s with no hook activity after boot code served = detach

static void s2arm_session_ended(int code, const char *reason, void *context);

// Reads the hardware model identifier (e.g. "iPhone17,2" for iPhone 16 Pro Max).
static NSString *S2ArmCurrentDeviceMachine(void) {
  char buf[128] = {0};
  size_t len = sizeof(buf) - 1;
  if (sysctlbyname("hw.machine", buf, &len, NULL, 0) != 0 || len == 0) return @"";
  buf[sizeof(buf) - 1] = '\0';
  return [NSString stringWithUTF8String:buf] ?: @"";
}

// Switch 2 (S2Arm) is unavailable on iPhones below iPhone 16 Pro Max:
//   - iPhone1,1 .. iPhone16,2 (up to iPhone 15 Pro Max): unsupported
//   - iPhone17,1 (iPhone 16 Pro), iPhone17,3 (16), iPhone17,4 (16 Plus), iPhone17,5 (16e): unsupported
//   - iPhone17,2 (iPhone 16 Pro Max): supported
//   - iPhone18,x+ (iPhone 17 family, iPhone Duo, future iPhones): supported
//   - Non-iPhone Apple hardware (iPad*, simulator): unaffected
static BOOL S2ArmIsSupportedDeviceMachine(NSString * _Nullable machine) {
  if (machine.length == 0) return YES;
  if (![machine hasPrefix:@"iPhone"]) return YES;
  const char *s = machine.UTF8String;
  if (!s) return NO;
  int major = 0, minor = 0;
  if (sscanf(s, "iPhone%d,%d", &major, &minor) != 2) return NO;
  if (major >= 18) return YES;
  if (major == 17) return minor == 2;
  return NO;
}

// Documents/env.txt applied before this bridge's own defaults, with the rules of the engine's
// reader (runtime/src/envfile.c): KEY=VALUE per line, '#' comments, KEY in [A-Z0-9_], the value
// to the end of the line, setenv(..., 0). The engine reads the same file at its dlopen and only
// fills what is unset, so a switch this bridge sets (S2A_WORKGROUP, the title profile) could not be
// tried from env.txt. Order now: an explicit launch environment, then env.txt, then the defaults.
// The journal names the keys, never their values.
static BOOL S2ArmCanSwitchTitle(void) {
  const char *enabled = getenv("S2A_RB_TITLE_SWITCH");
  if (enabled && !strcmp(enabled, "0")) return NO;
  s2a_rb_guest_parked_fn parked = (s2a_rb_guest_parked_fn)dlsym(RTLD_DEFAULT, S2A_RB_GUEST_PARKED);
  return parked && parked() && dlsym(RTLD_DEFAULT, S2A_RB_GUEST_STAGE_TITLE) != NULL;
}

// Restore the pre-profile overrides before each new title. A declined
// switch must also put the parked title's cache and save roots back.
static NSDictionary *S2ArmTitleEnvironment(BOOL includePaths) {
  NSMutableArray *names = [@[@"S2A_RB_NVN2_VATTR_PREFIX", @"S2A_RB_LINK_GAME30", @"S2A_RB_DRS_NO_LOCK",
      @"S2A_RB_FI", @"S2A_RB_FI_ALL", @"S2A_RB_FLUID_PSO", @"S2A_RB_DRS_THERMAL",
      @"S2A_RB_FAIR_SCALE", @"S2A_RB_FLUID_PSO_MS"] mutableCopy];
  if (includePaths) [names addObjectsFromArray:@[@"DM_PSO_USER", @"DM_MSL_FALLBACK", @"S2A_SAVE_FOLDER",
      @"S2A_RB_PREPARE_PROFILE", @"S2A_RB_GPU_GENERATION", @"S2A_RB_CUP_SESSION", @"S2A_RB_DISPLAY_TITLE"]];
  NSMutableDictionary *saved = [NSMutableDictionary dictionary];
  for (NSString *name in names) {
    const char *v = getenv(name.UTF8String);
    saved[name] = v ? (@(v) ?: NSNull.null) : NSNull.null;
  }
  return saved;
}
static void S2ArmRestoreTitleEnvironment(NSDictionary *saved) {
  for (NSString *name in saved) {
    id value = saved[name];
    if (value == NSNull.null) unsetenv(name.UTF8String);
    else setenv(name.UTF8String, [value UTF8String], 1);
  }
}
static void S2ArmApplyEnvFile(void) {
  const char *root = getenv("S2A_DOCS"), *home = getenv("HOME");
  NSString *base = home && *home ? @(home) : @".";
  NSString *docs = root && *root ? @(root) : [base stringByAppendingPathComponent:@"Documents"];
  FILE *file = fopen([docs stringByAppendingPathComponent:@"env.txt"].fileSystemRepresentation, "r");
  if (!file) return;
  char line[2048];
  unsigned applied = 0, kept = 0, rejected = 0;
  NSMutableArray<NSString *> *keys = [NSMutableArray array];
  while (fgets(line, sizeof line, file)) {
    size_t n = strlen(line);
    while (n && (line[n - 1] == '\n' || line[n - 1] == '\r')) line[--n] = 0;
    if (!n || line[0] == '#') continue;
    char *eq = strchr(line, '=');
    size_t length = eq ? (size_t)(eq - line) : 0;
    BOOL valid = length > 0 && length <= 255;
    for (size_t i = 0; valid && i < length; ++i) {
      char c = line[i];
      valid = (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_';
    }
    if (!valid) { ++rejected; continue; }
    *eq = 0;
    if (getenv(line)) { ++kept; continue; }
    if (setenv(line, eq + 1, 0) == 0) { ++applied; [keys addObject:@(line)]; }
  }
  fclose(file);
  s2arm_journal("envFile", "read", "\"applied\":%u,\"kept\":%u,\"rejected\":%u,\"keys\":\"%s\"", applied, kept, rejected,
                [keys componentsJoinedByString:@","].UTF8String);
}
static void s2arm_session_parked(const char *reason, void *context);

// Cheap launch-time identity; no game bytes or private paths enter the report.
// Missing identities remain missing evidence, never an assumed game revision.
static NSDictionary *S2ArmBenchmarkContext(NSString *gid, NSString *docs) {
  const char *benchmark = getenv("S2A_RB_BENCH");
  if (benchmark && !strcmp(benchmark, "0")) return nil;
  NSString *gameDir = docs.stringByDeletingLastPathComponent;
  NSFileHandle *main = [NSFileHandle fileHandleForReadingAtPath:[gameDir stringByAppendingPathComponent:@"root/exefs/main"]];
  NSData *header = [main readDataUpToLength:0x60 error:NULL];
  [main closeFile];
  NSMutableString *build = [NSMutableString string];
  if (header.length == 0x60 && !memcmp(header.bytes, "NSO0", 4)) {
    const unsigned char *bytes = header.bytes;
    for (NSUInteger i = 0x40; i < 0x60; i++) [build appendFormat:@"%02x", bytes[i]];
  }
  // S2ACommit is the upstream checkout, shared by different patch series.
  // The signed payload identity names the actual producing RewindBox source.
  NSURL *identityURL = [NSBundle.mainBundle URLForResource:@"S2Arm-native-identity" withExtension:@"json"];
  NSData *identityData = identityURL ? [NSData dataWithContentsOfURL:identityURL] : nil;
  id parsed = identityData ? [NSJSONSerialization JSONObjectWithData:identityData options:0 error:NULL] : nil;
  NSDictionary *identity = [parsed isKindOfClass:NSDictionary.class] ? parsed : @{};
  NSDictionary *source = [identity[@"sourceIdentity"] isKindOfClass:NSDictionary.class] ? identity[@"sourceIdentity"] : @{};
  NSString *engineBuild = [source[@"head_sha"] isKindOfClass:NSString.class] ? source[@"head_sha"] : @"";
  NSString *appBuild = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"];
  return @{@"game_id":gid ?: @"", @"game_version":build, @"game_identity_kind":@"main_nso_build_id_32_bytes",
           @"engine_build":engineBuild, @"engine_run":source[@"run"] ?: NSNull.null,
           @"app_build":appBuild ?: @"", @"settings":S2ArmSettingsForGame(gid)};
}

static void S2ArmJournalSessionMemory(const char *step, const char *status, NSString *gid,
                                     NSString *session, BOOL parked) {
  task_vm_info_data_t info;
  mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
  long long footprint = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS
      ? (long long)(info.phys_footprint >> 20) : -1;
  s2arm_journal(step, status,
                "\"gid\":\"%s\",\"session\":\"%s\",\"parked\":%s,\"footprintMiB\":%lld,\"headroomMiB\":%zu,\"thermal\":%ld",
                (gid ?: @"").UTF8String, (session ?: @"").UTF8String, parked ? "true" : "false",
                footprint, os_proc_available_memory() >> 20, (long)NSProcessInfo.processInfo.thermalState);
}

static void S2ArmRelieveHostMemory(const char *stage) {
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
  s2arm_journal("hostMemory", stage ? stage : "relief",
                "\"validBefore\":%d,\"validAfter\":%d,\"footprintBefore\":%llu,\"footprintAfter\":%llu,"
                "\"compressedBefore\":%llu,\"compressedAfter\":%llu,\"availableBefore\":%llu,"
                "\"availableAfter\":%llu,\"mallocRelief\":%zu",
                validBefore ? 1 : 0, validAfter ? 1 : 0,
                (unsigned long long)before.phys_footprint, (unsigned long long)after.phys_footprint,
                (unsigned long long)before.compressed, (unsigned long long)after.compressed,
                (unsigned long long)availableBefore, (unsigned long long)availableAfter, relieved);
}

// The free space the engine wants before it puts the guest memory in files (S2Arm vawin.c guest_file_map reads
// S2A_GUEST_FILE_MIN_FREE_MB, 12288 MB when unset). The engine measures it with statfs, which counts none of the space iOS
// purges for a task the user asked for (caches); the Settings app and NSURLVolumeAvailableCapacityForImportantUsageKey count
// it, as the import does (IPA 728). IPA 778 (17 Nov): statfs gave 7901 MB while Settings showed about 50 GB, so the engine
// kept the guest memory anonymous (Mario Kart World's pool is 9216 MB, with 6133 MB left under the process limit: iOS stops
// the game after a while) and its "Not enough free storage" page covered the game. In 25 earlier sessions the sparse files
// held at most 5094 MB on disk. The files are used when either measure shows 6144 MB (the engine is given 0). Below that on
// both, the engine keeps its own check at 6144 MB and its page: the phone is really full. A value already in the environment
// is left as it is (12288 gives the engine's own behaviour back).
static void S2ArmGuestFileSpace(void) {
  if (getenv("S2A_GUEST_FILE_MIN_FREE_MB")) {
    s2arm_journal("guestFileSpace", "kept", NULL);
    return;
  }
  const unsigned long long needMB = 6144;
  NSString *tmp = NSTemporaryDirectory();
  struct statfs fs;
  unsigned long long statfsMB = statfs(tmp.fileSystemRepresentation, &fs) == 0 ? ((unsigned long long)fs.f_bavail * fs.f_bsize) >> 20 : 0;
  NSNumber *important = nil;
  [[NSURL fileURLWithPath:tmp] getResourceValue:&important forKey:NSURLVolumeAvailableCapacityForImportantUsageKey error:nil];
  unsigned long long importantMB = important.longLongValue > 0 ? (unsigned long long)important.longLongValue >> 20 : 0;
  unsigned long long thresholdMB = statfsMB >= needMB || importantMB >= needMB ? 0 : needMB;
  setenv("S2A_GUEST_FILE_MIN_FREE_MB", [NSString stringWithFormat:@"%llu", thresholdMB].UTF8String, 1);
  s2arm_journal("guestFileSpace", thresholdMB ? "short" : "enough", "\"statfsMB\":%llu,\"importantMB\":%llu,\"thresholdMB\":%llu",
                statfsMB, importantMB, thresholdMB);
}
static UIViewController *S2ArmTopViewController(void);
static BOOL S2ArmPathInside(NSString *path, NSString *root);
static void S2ArmPrepareSaveFolder(NSString *folder, NSString *docs);
static void S2ArmLogSaveImport(NSString *folder);

// Reads maximumFramesPerSecond from the active foreground UIWindowScene's screen (avoiding
// iOS 26's UIScreen.mainScreen deprecation warning), with a warning-scoped fallback.
static NSInteger S2ArmActiveScreenMaxHzOnMain(void) {
  for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
    if (scene.activationState != UISceneActivationStateForegroundActive || ![scene isKindOfClass:UIWindowScene.class]) continue;
    if (![scene.session.role isEqualToString:UIWindowSceneSessionRoleApplication]) continue;
    NSInteger hz = ((UIWindowScene *)scene).screen.maximumFramesPerSecond;
    if (hz >= 60 && hz <= 240) return hz;
  }
  for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
    if (scene.activationState != UISceneActivationStateForegroundActive || ![scene isKindOfClass:UIWindowScene.class]) continue;
    NSInteger hz = ((UIWindowScene *)scene).screen.maximumFramesPerSecond;
    if (hz >= 60 && hz <= 240) return hz;
  }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  return UIScreen.mainScreen.maximumFramesPerSecond;
#pragma clang diagnostic pop
}

// ar882: export the active display's maximumFramesPerSecond as S2A_RB_SCREEN_MAX_HZ so
// rb_fg_set_rate() knows ProMotion 120 Hz from frame 0 before front_metal_layer() attaches.
// Mirrors ExportDisplayRate ownership: a launch-env or env.txt value is always kept; only this
// bridge's own previous export is refreshed when a parked game resumes.
static char gScreenMaxHzGiven[16];
static int S2ArmExportScreenMaxHz(void) {
  const char *current = getenv("S2A_RB_SCREEN_MAX_HZ");
  if (current && !(gScreenMaxHzGiven[0] && strcmp(current, gScreenMaxHzGiven) == 0)) return 0;
  __block NSInteger screenMaxHz = 0;
  if ([NSThread isMainThread]) {
    screenMaxHz = S2ArmActiveScreenMaxHzOnMain();
  } else {
    dispatch_sync(dispatch_get_main_queue(), ^{
      screenMaxHz = S2ArmActiveScreenMaxHzOnMain();
    });
  }
  if (screenMaxHz < 60 || screenMaxHz > 240) return 0;
  char hzBuf[16];
  snprintf(hzBuf, sizeof hzBuf, "%ld", (long)screenMaxHz);
  if (setenv("S2A_RB_SCREEN_MAX_HZ", hzBuf, 1) != 0) return -1;
  strlcpy(gScreenMaxHzGiven, hzBuf, sizeof gScreenMaxHzGiven);
  return 0;
}

// The engine writes its own log to <game>/docs/host.log (patch 0009) and keeps the previous ones in <game>/docs/logs/,
// inside Library, which Files does not show. A copy goes to Documents/Diagnostics/S2Arm/engine/<gid>/ at each app start
// and at each session end, so that the player can send it: Mario Kart World on IPA 731 stalled 10 minutes in the
// engine, and nothing of the engine's own account could be read.
static NSString *S2ArmEngineDiagnosticsDirectory(NSString *documents, NSString *gid) {
  return [[documents stringByAppendingPathComponent:@"Diagnostics/S2Arm/engine"] stringByAppendingPathComponent:gid];
}

static void S2ArmExportGraphicsEvidence(S2ArmGraphicsGeneration *generation, NSString *session, NSString *phase) {
  if (!generation || !session) return;
  // Diagnostics read from a session-scoped slot. Preserve phase order without
  // making the launch thread enumerate previous sessions or copy tables.
  static dispatch_queue_t exports;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    exports = dispatch_queue_create("rewindbox.s2arm.graphics-evidence",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
  });
  dispatch_async(exports, ^{ @autoreleasepool {
    NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (!documents.length) return;
    NSTimeInterval exportStart = NSProcessInfo.processInfo.systemUptime;
    BOOL copied = [generation writeEvidenceToDirectory:S2ArmEngineDiagnosticsDirectory(documents, generation.gid)
                                                session:session phase:phase];
    s2arm_journal("graphicsEvidence", copied ? "recorded" : "unavailable",
                  "\"gid\":\"%s\",\"session\":\"%s\",\"generation\":\"%s\",\"phase\":\"%s\",\"exportMs\":%llu",
                  generation.gid.UTF8String, session.UTF8String, generation.wire.lastPathComponent.UTF8String, phase.UTF8String,
                  (unsigned long long)((NSProcessInfo.processInfo.systemUptime - exportStart) * 1000));
  } });
}

static void S2ArmExportEngineLogs(void) {
  NSFileManager *files = NSFileManager.defaultManager;
  NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
  NSString *library = S2ArmLibraryRoot();
  if (!documents.length || !library.length) return;
  NSString *outRoot = [documents stringByAppendingPathComponent:@"Diagnostics/S2Arm/engine"];
  for (NSString *gid in [files contentsOfDirectoryAtPath:library error:nil]) {
    NSString *docs = [[library stringByAppendingPathComponent:gid] stringByAppendingPathComponent:@"docs"];
    NSMutableArray<NSString *> *sources = [NSMutableArray array];
    NSString *current = [docs stringByAppendingPathComponent:@"host.log"];
    if ([files fileExistsAtPath:current]) [sources addObject:current];
    NSString *archive = [docs stringByAppendingPathComponent:@"logs"];
    for (NSString *name in [files contentsOfDirectoryAtPath:archive error:nil]) {
      if ([name hasPrefix:@"host-"] && [name hasSuffix:@".log"]) [sources addObject:[archive stringByAppendingPathComponent:name]];
    }
    if (!sources.count) continue;
    NSString *out = [outRoot stringByAppendingPathComponent:gid];
    [files createDirectoryAtPath:out withIntermediateDirectories:YES attributes:nil error:nil];
    for (NSString *source in sources) {
      NSString *target = [out stringByAppendingPathComponent:source.lastPathComponent];
      [files removeItemAtPath:target error:nil];
      [files copyItemAtPath:source toPath:target error:nil];
    }
  }
}

// The running game's log alone, when RewindBox goes to the background during a session. The IPA 772/773 test: the
// sessions end when the player closes RewindBox from the app switcher, so the copy of the next app start had not happened
// yet when the logs were sent, and the folder held only the sessions before (the profiles of the test were there). One
// file of a few MB, on a utility queue: the app has seconds left in the background, and closing it later loses nothing.
static void S2ArmExportRunningEngineLog(NSString *gid) {
  NSFileManager *files = NSFileManager.defaultManager;
  NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
  NSString *library = S2ArmLibraryRoot();
  if (!gid.length || !documents.length || !library.length || [gid containsString:@"/"]) return;
  NSString *source = [[[library stringByAppendingPathComponent:gid] stringByAppendingPathComponent:@"docs"] stringByAppendingPathComponent:@"host.log"];
  if (![files fileExistsAtPath:source]) return;
  NSString *out = S2ArmEngineDiagnosticsDirectory(documents, gid);
  [files createDirectoryAtPath:out withIntermediateDirectories:YES attributes:nil error:nil];
  NSString *target = [out stringByAppendingPathComponent:@"host.log"];
  [files removeItemAtPath:target error:nil];
  [files copyItemAtPath:source toPath:target error:nil];
}

static BOOL S2ArmMeloNXCoreLoaded(void) {
  int (*loaded)(void) = (int (*)(void))dlsym(RTLD_DEFAULT, "rb_melonx_core_loaded");
  return loaded && loaded() != 0;
}

static NSString *S2ArmEnginePath(void) {
  NSString *frameworks = NSBundle.mainBundle.privateFrameworksPath;
  return frameworks.length ? [frameworks stringByAppendingPathComponent:@"S2ArmEngine.framework/S2ArmEngine"] : nil;
}

@interface S2ArmCatalogProgressState : NSObject
@property(nonatomic, copy, nullable) NSString *displayName;
@property(nonatomic, copy, nullable) NSString *gid;
@property(nonatomic, copy, nullable) NSString *wire;
@property(nonatomic, copy) NSString *phase;
@property(nonatomic, assign) uint64_t lastRawDone;
@property(nonatomic, assign) uint64_t lastRawTotal;
@property(nonatomic, assign) uint64_t lastProgressNs;
@property(nonatomic, assign) uint64_t startNs;
@property(nonatomic, assign) uint64_t lastUnitsDone;
@property(nonatomic, assign) uint64_t lastUnitsTotal;
@property(nonatomic, assign) BOOL sawScanTick;
@property(nonatomic, assign) BOOL sawTranslate;
@property(nonatomic, assign) BOOL sawBake;
@property(nonatomic, assign) BOOL hasDeterminateFraction;
@property(nonatomic, assign) double maxFraction;
@end

@implementation S2ArmCatalogProgressState
@end

@interface S2ArmEngineBridgePlugin ()
@property(nonatomic, strong) FlutterMethodChannel *channel;
@property(nonatomic, strong) dispatch_queue_t workQueue;
@property(atomic, strong, nullable) S2ArmGamePreparation *activePreparation;
@property(nonatomic, strong) S2ArmGraphicsGeneration *graphicsGeneration; // serial workQueue
@property(nonatomic) BOOL graphicsReady;
@property(atomic, copy) NSString *graphicsSession;
@property(atomic, strong) S2ArmGraphicsRetry *graphicsRetry;
@property(atomic) BOOL graphicsCancelled;
@property(nonatomic, strong) NSCondition *graphicsPause;
@property(nonatomic) BOOL graphicsBackground; // guarded by graphicsPause
@property(nonatomic) uint64_t graphicsLastProgress;
@property(nonatomic, copy) NSString *graphicsLabel;
@property(nonatomic, copy) NSString *graphicsIncomplete;
@property(nonatomic, strong) NSTimer *graphicsMonitor;
@property(nonatomic, strong) UILabel *graphicsOverlay;

@property(atomic, strong, nullable) S2ArmJitSession *jitSession;
@property(nonatomic, strong, nullable) S2ArmNupImport *nupImport;   // NUP containers for the import (main thread)
@property(atomic, assign) BOOL engineLoaded;      // the engine was dlopen'd: one per process, no retry after this
@property(atomic, assign) BOOL launchInProgress;  // a launch attempt is running now
@property(atomic, assign) BOOL catalogSyncInProgress;
@property(atomic, strong, nullable) S2ArmCatalogProgressState *catalogProgressState;
@property(atomic, assign, nullable) void *unconfiguredEngine;
@property(nonatomic, copy, nullable) NSDictionary<NSString *, NSString *> *menuStrings;   // from Dart, for the in-game menu
@property(nonatomic, strong, nullable) UIViewController *engineViewController;   // presented while a game runs (main thread)
@property(nonatomic, strong, nullable) S2ArmSessionMenu *sessionMenu;             // RewindBox's in-game menu (main thread)
@property(nonatomic, assign) BOOL displayRateChangedLive;                          // user changed displayRate in-menu during this session
@property(atomic, copy, nullable) NSDictionary<NSString *, id> *benchmarkContext;
@property(nonatomic, copy, nullable) NSString *saveFolder;   // Documents/S2Arm/Saves/<game>, given to the engine
@property(nonatomic, copy, nullable) NSString *runningGameId;   // main thread, from launch through view dismissal
@property(atomic, copy, nullable) NSDictionary *titleDefaults;
@property(atomic, copy, nullable) NSString *parkedGameId;    // patch 0010: Quit parked this game; it can resume in this process
// The game view's watch (main thread). IPA 771 test: the game view left the screen while the engine kept running (no stop, no park, no crash in
// its log); RewindBox stayed on its launch dialog, which the player cannot close during a Switch 2 session, so the only way out was to kill the app.
@property(nonatomic, strong, nullable) NSTimer *viewWatch;
@property(nonatomic, assign) s2a_rb_guest_stop_fn viewStop;
@property(nonatomic, assign) NSUInteger viewLostTicks;   // consecutive checks with the view off screen and no way to present it again
@property(nonatomic, assign) NSUInteger viewRestores;    // times the view was put back in this session
@property(nonatomic, assign) BOOL viewStopAsked;
- (void)closeSessionViewWithCompletion:(dispatch_block_t)completion;
@end

// The engine's kill switch of frame generation (S2Arm rb_fg_enabled): S2A_RB_FG unset or "1" = rb_fg.h; anything else = the rules of 0345 / 0421,
// under which the app gives the legacy keys (frameInterpolation, frameInterpolationAll) exactly as before frame generation for every game
static BOOL S2ArmFrameGenerationLegacy(void) { const char *value = getenv("S2A_RB_FG"); return value && strcmp(value, "1") != 0; }

@implementation S2ArmEngineBridgePlugin

+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar {
  FlutterMethodChannel *channel = [FlutterMethodChannel methodChannelWithName:kChannel binaryMessenger:registrar.messenger];
  S2ArmEngineBridgePlugin *instance = [S2ArmEngineBridgePlugin new];
  instance.channel = channel;
  instance.graphicsPause = [NSCondition new];
  instance.workQueue = dispatch_queue_create("com.neogamelab.neostation.s2arm.work", DISPATCH_QUEUE_SERIAL);
  [registrar addMethodCallDelegate:instance channel:channel];
  // The previous run's engine log (a crash ends the process before session_ended can copy it).
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ S2ArmExportEngineLogs(); });
  S2ArmPreparationCleanupAtStart();   // what an earlier run left of moved-aside preparations, in the background
  // A session's log is copied when RewindBox goes to the background with a game running (S2ArmExportRunningEngineLog)
  __weak S2ArmEngineBridgePlugin *weak = instance;
  [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil
      usingBlock:^(NSNotification *note) {
    S2ArmEngineBridgePlugin *plugin = weak;
    [plugin.graphicsPause lock]; plugin.graphicsBackground = YES; [plugin.graphicsPause unlock];
  }];
  [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:nil
      usingBlock:^(NSNotification *note) {
    S2ArmEngineBridgePlugin *plugin = weak;
    [plugin.graphicsPause lock]; plugin.graphicsBackground = NO; [plugin.graphicsPause broadcast]; [plugin.graphicsPause unlock];
  }];
  [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil
                                                   queue:NSOperationQueue.mainQueue
                                              usingBlock:^(NSNotification *note) {
                                                S2ArmEngineBridgePlugin *plugin = weak;
                                                NSString *gid = plugin.engineViewController ? plugin.runningGameId : nil;
                                                if (!gid.length) return;
                                                s2arm_journal("engineLog", "copy", NULL);   // the copy itself runs next, on the utility queue
                                                dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ S2ArmExportRunningEngineLog(gid); });
                                              }];
}

- (void)handleMethodCall:(FlutterMethodCall *)call result:(FlutterResult)result {
  if ([call.method isEqualToString:@"status"]) {
    result([self status]);
    return;
  }
  if ([call.method isEqualToString:@"configureLaunchJournal"]) {
    NSString *path = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments[@"path"] : nil;
    BOOL opened = path.isAbsolutePath && s2arm_journal_open(path.fileSystemRepresentation) == 0;
    result(@(opened));  // a BOOL, so Dart gets true / false (see status)
    return;
  }
  // NUP containers (.nup): picked in place, checked, expanded into an export folder the Dart import moves into Games
  if ([call.method hasSuffix:@"Nup"] || [call.method isEqualToString:@"pickNupFiles"] || [call.method isEqualToString:@"releaseNupFiles"]) {
    if (!self.nupImport) self.nupImport = [[S2ArmNupImport alloc] initWithChannel:self.channel];
    NSDictionary *args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
    NSString *path = [args[@"path"] isKindOfClass:NSString.class] ? args[@"path"] : @"";
    if ([call.method isEqualToString:@"pickNupFiles"]) {
      [self.nupImport pickFrom:S2ArmTopViewController() result:result];
      return;
    }
    if ([call.method isEqualToString:@"releaseNupFiles"]) {
      [self.nupImport releaseFiles];
      result(@YES);
      return;
    }
    if ([call.method isEqualToString:@"inspectNup"]) {
      [self.nupImport inspect:path result:result];
      return;
    }
    if ([call.method isEqualToString:@"expandNup"]) {
      NSString *output = [args[@"output"] isKindOfClass:NSString.class] ? args[@"output"] : @"";
      NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: @"";
      [self.nupImport expand:path into:output documents:documents result:result];
      return;
    }
    if ([call.method isEqualToString:@"cancelNup"]) {
      [self.nupImport cancel];
      result(@YES);
      return;
    }
  }
  if ([call.method isEqualToString:@"detectExport"]) {
    NSString *folder = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments[@"exportFolder"] : nil;
    result(S2ArmDetectExport(folder ?: @""));
    return;
  }
  if ([call.method isEqualToString:@"gameInfo"]) {
    NSDictionary *args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
    NSString *folder = [args[@"exportFolder"] isKindOfClass:NSString.class] ? args[@"exportFolder"] : @"";
    NSString *locale = [args[@"locale"] isKindOfClass:NSString.class] ? args[@"locale"] : nil;
    result(S2ArmGameInfo(folder, locale));
    return;
  }
  if ([call.method isEqualToString:@"storageInfo"]) {
    // Free bytes and the file-system number of a path, so the Dart import can tell move (same volume) from copy and check
    // free space before copying. The destination may not exist yet: its parent is measured.
    NSString *path = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments[@"path"] : nil;
    NSFileManager *files = NSFileManager.defaultManager;
    NSString *probe = path;
    while (probe.length > 1 && ![files fileExistsAtPath:probe]) probe = probe.stringByDeletingLastPathComponent;
    NSDictionary *attributes = probe.length ? [files attributesOfFileSystemForPath:probe error:nil] : nil;
    if (!attributes) {
      result(@{@"success" : @NO});
      return;
    }
    // The capacity iOS gives a task the user asked for: it counts the space the system can purge (caches), as the
    // Settings app does. NSFileSystemFreeSize and statvfs count none of it: IPA 728 refused a Switch 2 import as "not
    // enough space" while Settings showed about 68 GB available.
    NSNumber *important = nil;
    [[NSURL fileURLWithPath:probe] getResourceValue:&important forKey:NSURLVolumeAvailableCapacityForImportantUsageKey error:nil];
    result(@{
      @"success" : @YES,
      @"freeBytes" : attributes[NSFileSystemFreeSize] ?: @0,
      @"importantFreeBytes" : important ?: @0,
      @"systemNumber" : attributes[NSFileSystemNumber] ?: @0,
    });
    return;
  }
  if ([call.method isEqualToString:@"cloneTree"]) {
    // An APFS copy-on-write clone of a whole folder (clonefile(2)): instant, and it takes no space until a file changes.
    // The import uses it for a game on the same volume, and falls back to its byte copy when this fails (another volume,
    // another file system). The destination must be inside Documents and must not exist yet.
    NSDictionary *args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
    NSString *from = [args[@"from"] isKindOfClass:NSString.class] ? args[@"from"] : nil;
    NSString *to = [args[@"to"] isKindOfClass:NSString.class] ? args[@"to"] : nil;
    NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (!from.isAbsolutePath || !to.isAbsolutePath || !documents || !S2ArmPathInside(to, documents) ||
        [NSFileManager.defaultManager fileExistsAtPath:to]) {
      result(@{@"success" : @NO, @"errno" : @(EINVAL)});
      return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      int status = clonefile(from.fileSystemRepresentation, to.fileSystemRepresentation, CLONE_NOFOLLOW);
      int code = status == 0 ? 0 : errno;
      dispatch_async(dispatch_get_main_queue(), ^{
        result(@{@"success" : status == 0 ? @YES : @NO, @"errno" : @(code)});
      });
    });
    return;
  }
  if ([call.method isEqualToString:@"stageGraphicsAtStartup"]) {
    [self stageGraphicsAtStartup:result];
    return;
  }
  if ([call.method isEqualToString:@"prepareGame"]) {
    [self prepareGame:call.arguments result:result];
    return;
  }
  if ([call.method isEqualToString:@"cancelPrepare"]) {
    [self.activePreparation cancel];
    [self.graphicsPause lock]; self.graphicsCancelled = YES;
    [self.graphicsPause broadcast]; [self.graphicsPause unlock];
    result(@YES);
    return;
  }
  if ([call.method isEqualToString:@"purgeDiscarded"]) {
    NSDictionary *args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
    NSArray *dirs = [args[@"directories"] isKindOfClass:NSArray.class] ? args[@"directories"] : @[];
    S2ArmPreparationPurgeDiscarded(dirs);
    result(@YES);
    return;
  }
  if ([call.method isEqualToString:@"syncShaderCatalog"]) {
    [self syncShaderCatalog:call.arguments result:result];
    return;
  }
  if ([call.method isEqualToString:@"launchGame"]) {
    [self launchGame:call.arguments result:result];
    return;
  }
  // Switch 2 settings: the engine's own NSUserDefaults keys and the game language (S2ArmSettings.h).
  if ([call.method isEqualToString:@"getSettings"]) {
    result(S2ArmSettingsSnapshot());
    return;
  }
  if ([call.method isEqualToString:@"openFolder"]) {
    // Shows a folder of the app's Documents in the Files app (shareddocuments: is the Files app's own scheme).
    NSString *folder = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments[@"path"] : nil;
    NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (![folder isKindOfClass:NSString.class] || !S2ArmPathInside(folder, documents)) {
      result(@NO);
      return;
    }
    NSURLComponents *url = [NSURLComponents new];
    url.scheme = @"shareddocuments";
    url.path = folder.stringByStandardizingPath;
    if (!url.URL) {
      result(@NO);
      return;
    }
    [UIApplication.sharedApplication openURL:url.URL options:@{} completionHandler:^(BOOL success) { result(@(success)); }];
    return;
  }
  if ([call.method isEqualToString:@"setSettings"]) {
    result(S2ArmSettingsApply([call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{}));
    return;
  }
  // A game's settings profile (S2ArmSettings.h), by its title id: {gid, custom, settings}, where settings are the ones the game
  // starts with (its profile when custom, else the global ones). nil for a gid that is not a title id. setGameSettings only
  // changes an existing profile, never the global settings.
  if ([call.method isEqualToString:@"getGameSettings"] || [call.method isEqualToString:@"createGameSettings"] ||
      [call.method isEqualToString:@"setGameSettings"] || [call.method isEqualToString:@"removeGameSettings"]) {
    NSDictionary *args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
    NSString *gid = S2ArmSettingsGameKey([args[@"gid"] isKindOfClass:NSString.class] ? args[@"gid"] : nil);
    if (!gid) {
      result(nil);
      return;
    }
    if ([call.method isEqualToString:@"createGameSettings"]) (void)S2ArmSettingsGameCreateProfile(gid);
    if ([call.method isEqualToString:@"setGameSettings"])
      (void)S2ArmSettingsGameApply(gid, [args[@"settings"] isKindOfClass:NSDictionary.class] ? args[@"settings"] : @{});
    if ([call.method isEqualToString:@"removeGameSettings"]) (void)S2ArmSettingsGameRemoveProfile(gid);
    BOOL custom = S2ArmSettingsGameHasProfile(gid);   // a BOOL, so Dart gets true / false
    result(@{@"gid" : gid, @"custom" : @(custom), @"settings" : S2ArmSettingsForGame(gid)});
    return;
  }
  result(FlutterMethodNotImplemented);
}

#pragma mark - status

// Every flag is a BOOL before it is boxed. In this Objective-C file (not Objective-C++) a comparison or `&&` is a C
// int, so @(a != nil) is an ordinary NSNumber, and Flutter's codec sends it as 1, not true. Dart's `== true` then failed:
// on IPA 727 the Consoles switch stayed off with the engine, system data and helper all present.
- (NSDictionary *)status {
  NSOperatingSystemVersion os = NSProcessInfo.processInfo.operatingSystemVersion;
  BOOL enginePresent = S2ArmEnginePath().length && [NSFileManager.defaultManager fileExistsAtPath:S2ArmEnginePath()];
  BOOL ns2pro = NO;
  if (NSBundle.mainBundle.privateFrameworksPath.length) {
    ns2pro = [NSFileManager.defaultManager
        fileExistsAtPath:[NSBundle.mainBundle.privateFrameworksPath stringByAppendingPathComponent:@"NS2Pro.framework/NS2Pro"]];
  }
  BOOL floorMet = os.majorVersion >= 18;  // S2Arm.app deployment target
  NSString *deviceMachine = S2ArmCurrentDeviceMachine();
  BOOL deviceSupported = S2ArmIsSupportedDeviceMachine(deviceMachine);
  BOOL available = enginePresent && floorMet && deviceSupported;
  BOOL helperPresent = S2ArmFindHelperBundleIdentifier() != nil;
  BOOL systemDataPresent = S2ArmShippedSystemData() != nil;
  BOOL engineLoaded = rb_s2arm_engine_loaded() != 0;
  BOOL unconfiguredEngine = self.unconfiguredEngine != NULL;
  BOOL canSwitchTitle = self.parkedGameId.length && !self.launchInProgress && !self.runningGameId.length &&
                        !self.graphicsRetry && S2ArmCanSwitchTitle();
  return @{
    @"available" : @(available),
    @"deviceSupported" : @(deviceSupported),
    @"deviceMachine" : deviceMachine ?: @"",
    @"enginePresent" : @(enginePresent),
    @"ns2proPresent" : @(ns2pro),
    @"iosMajor" : @(os.majorVersion),
    @"engineFloorMet" : @(floorMet),
    @"universalHandshake" : @(S2ArmRequiresCoreHandshake()),  // iOS 26+: the host drives commands 3/1/0
    @"getTaskAllow" : @(S2ArmHostHasGetTaskAllow()),
    @"debugged" : @(S2ArmHostIsDebugged()),
    @"helperPresent" : @(helperPresent),
    @"systemDataPresent" : @(systemDataPresent),
    @"directChain" : S2ArmShippedDirectChain() ?: [NSNull null],
    @"melonxCoreLoaded" : @(S2ArmMeloNXCoreLoaded()),
    @"engineLoaded" : @(engineLoaded),
    @"unconfiguredEngine" : @(unconfiguredEngine),
    @"parkedGameId" : self.parkedGameId ?: @"",
    @"canSwitchTitle" : @(canSwitchTitle),
    @"retryGameId" : self.graphicsRetry.gid ?: @"",
    @"journalLines" : @(s2arm_journal_lines()),
  };
}

#pragma mark - prepare

- (void)wakeGraphicsPause {
  [self.graphicsPause lock];
  [self.graphicsPause broadcast];
  [self.graphicsPause unlock];
}

- (void)stageGraphicsAtStartup:(FlutterResult)result {
  if (!S2ArmIsSupportedDeviceMachine(S2ArmCurrentDeviceMachine())) {
    result(nil);
    return;
  }
  // Serialize cache writes with normal preparation. A play request takes over the
  // same transaction at its last complete file, even if the player taps immediately.
  dispatch_async(self.workQueue, ^{
    if (self.engineLoaded || self.launchInProgress || self.activePreparation || self.catalogSyncInProgress) {
      dispatch_async(dispatch_get_main_queue(), ^{ result(nil); });
      return;
    }
    S2ArmGraphicsGeneration *plan = [S2ArmGraphicsGeneration startupPlanInLibrary:S2ArmLibraryRoot()
                                                                            chain:S2ArmShippedDirectChain()];
    if (plan) {
      void (^notify)(NSUInteger) = ^(NSUInteger files) {
        dispatch_async(dispatch_get_main_queue(), ^{
          [self.channel invokeMethod:@"startupGraphicsProgress" arguments:@{@"files":@(files)}];
        });
      };
      notify(0);
      NSError *error = nil;
      BOOL staged = [plan stage:^BOOL {
        [self.graphicsPause lock];
        while (self.graphicsBackground && !self.graphicsCancelled &&
               !self.launchInProgress && self.activePreparation == nil && !self.catalogSyncInProgress) {
          [self.graphicsPause wait];
        }
        [self.graphicsPause unlock];
        return self.graphicsCancelled || self.launchInProgress || self.activePreparation != nil || self.catalogSyncInProgress;
      } progress:notify error:&error];
      s2arm_journal("graphics", staged ? "startupStaged" : "startupDeferred", NULL);
    }
    dispatch_async(dispatch_get_main_queue(), ^{ result(nil); });
  });
}

- (void)prepareGame:(id)arguments result:(FlutterResult)result {
  NSString *deviceMachine = S2ArmCurrentDeviceMachine();
  if (!S2ArmIsSupportedDeviceMachine(deviceMachine)) {
    s2arm_journal("prepare", "refused", "\"reason\":\"unsupportedDevice\",\"machine\":\"%s\"", deviceMachine.UTF8String ?: "");
    result(@{@"success" : @NO, @"code" : @"unsupportedDevice", @"diagnostic" : @"Switch 2 requires iPhone 16 Pro Max or later."});
    return;
  }
  if (![arguments isKindOfClass:NSDictionary.class] || ![arguments[@"exportFolder"] isKindOfClass:NSString.class]) {
    result(@{@"success" : @NO, @"code" : S2ArmErrorInvalidArguments});
    return;
  }
  if (self.activePreparation || self.launchInProgress || self.catalogSyncInProgress || self.runningGameId.length) {
    result(@{@"success" : @NO, @"code" : @"prepareBusy"});
    return;
  }
  S2ArmGamePreparation *preparation = [S2ArmGamePreparation new];
  preparation.exportFolder = arguments[@"exportFolder"];
  preparation.directChain = [arguments[@"directChain"] isKindOfClass:NSString.class] ? arguments[@"directChain"] : nil;
  preparation.systemDataFolder = [arguments[@"systemDataFolder"] isKindOfClass:NSString.class] ? arguments[@"systemDataFolder"] : nil;
  __weak S2ArmEngineBridgePlugin *weakSelf = self;
  preparation.progress = ^(NSString *step, NSInteger index, NSInteger count, double fraction, NSString *detail, NSDictionary *work) {
    S2ArmEngineBridgePlugin *strongSelf = weakSelf;
    NSMutableDictionary *arguments = [@{@"step" : step, @"index" : @(index), @"count" : @(count), @"fraction" : @(fraction),
                                        @"detail" : detail ?: @""} mutableCopy];
    if (work) [arguments addEntriesFromDictionary:work];   // phase, attempt, done, total (code stage)
    dispatch_async(dispatch_get_main_queue(), ^{
      [strongSelf.channel invokeMethod:kProgressMethod arguments:arguments];
    });
  };
  self.graphicsCancelled = NO;
  self.activePreparation = preparation;
  [self wakeGraphicsPause];
  s2arm_journal("prepare", "queued", NULL);
  dispatch_async(self.workQueue, ^{
    s2arm_journal("prepare", "dequeued", NULL);
    if (self.graphicsCancelled) [preparation cancel];
    NSDictionary *report = nil;
    @try {
      report = [preparation run];
    } @catch (NSException *exception) {
      s2arm_journal("prepare", "exception", NULL);
      report = @{
        @"success" : @NO,
        @"code" : S2ArmErrorPrepareFailed,
        @"stage" : @"exception",
        @"diagnostic" : exception.reason ?: exception.name ?: @"NSException",
      };
    }
    self.graphicsGeneration = [report[@"success"] boolValue] ? preparation.graphicsGeneration : nil;
    self.graphicsReady = preparation.graphicsReady;
    self.activePreparation = nil;
    NSDictionary *finalReport = report ?: @{@"success" : @NO, @"code" : S2ArmErrorPrepareFailed};
    dispatch_async(dispatch_get_main_queue(), ^{ result(finalReport); });
  });
}

#pragma mark - launch

- (void)launchGame:(id)arguments result:(FlutterResult)result {
  NSString *deviceMachine = S2ArmCurrentDeviceMachine();
  if (!S2ArmIsSupportedDeviceMachine(deviceMachine)) {
    s2arm_journal("launch", "refused", "\"reason\":\"unsupportedDevice\",\"machine\":\"%s\"", deviceMachine.UTF8String ?: "");
    result(@{@"success" : @NO, @"error" : @"unsupportedDevice", @"diagnostic" : @"Switch 2 requires iPhone 16 Pro Max or later."});
    return;
  }
  if (![arguments isKindOfClass:NSDictionary.class]) {
    s2arm_journal("launch", "refused", "\"reason\":\"invalidArguments\"");
    result(@{@"success" : @NO, @"error" : S2ArmErrorInvalidArguments});
    return;
  }
  NSDictionary *args = arguments;
  NSString *gid = args[@"gid"];
  NSString *images = args[@"imagesPath"];
  NSString *moduleDir = args[@"moduleDir"];
  NSString *gameData = args[@"gameData"];
  NSString *docs = args[@"docs"];
  NSString *pairing = args[@"pairingFilePath"];
  NSString *nxnativeCatalogPath = [args[@"nxnativeCatalogPath"] isKindOfClass:NSString.class] ? args[@"nxnativeCatalogPath"] : nil;
  NSString *displayTitle = [args[@"displayTitle"] isKindOfClass:NSString.class] ? args[@"displayTitle"] : nil;
  NSDictionary *menuStrings = [args[@"menuStrings"] isKindOfClass:NSDictionary.class] ? args[@"menuStrings"] : @{};
  NSString *saveFolder = [args[@"saveFolder"] isKindOfClass:NSString.class] ? args[@"saveFolder"] : nil;
  if (![gid isKindOfClass:NSString.class] || ![images isKindOfClass:NSString.class] || ![moduleDir isKindOfClass:NSString.class] ||
      ![gameData isKindOfClass:NSString.class] || ![docs isKindOfClass:NSString.class]) {
    s2arm_journal("launch", "refused", "\"reason\":\"invalidArguments\"");
    result(@{@"success" : @NO, @"error" : S2ArmErrorInvalidArguments});
    return;
  }
  NSArray *graphicsPaths = @[images, moduleDir, gameData, docs, self.graphicsGeneration.wire ?: @""];
  void *retryEngine = NULL;
  BOOL resume = NO;
  BOOL switching = NO;
  @synchronized(self) {
    if (self.launchInProgress) {   // first: a second tap while a launch or a resume runs is "busy", not "restart"
      s2arm_journal("launch", "refused", "\"reason\":\"busyLaunch\"");
      result(@{@"success" : @NO, @"error" : @"busy"});
      return;
    }
    if (self.catalogSyncInProgress) {
      s2arm_journal("launch", "refused", "\"reason\":\"busyCatalogSync\"");
      result(@{@"success" : @NO, @"error" : @"busy"});
      return;
    }
    if (self.runningGameId.length) {   // even after the engine stopped, UIKit can still be closing its view
      s2arm_journal("launch", "refused", "\"reason\":\"busyRunning\"");
      result(@{@"success" : @NO, @"error" : @"busy"});
      return;
    }
    if (self.engineLoaded || rb_s2arm_engine_loaded() != 0) {
      // A new title needs a clean park and the optional engine extension.
      resume = self.parkedGameId && [self.parkedGameId caseInsensitiveCompare:gid] == NSOrderedSame;
      retryEngine = self.unconfiguredEngine ?: [self.graphicsRetry engineForGame:gid paths:graphicsPaths];
      switching = !resume && !self.unconfiguredEngine && self.parkedGameId.length && !self.graphicsRetry && S2ArmCanSwitchTitle();
      if (!resume && !retryEngine && !switching) {
        s2arm_journal("launch", "refused", "\"reason\":\"engineRestartRequired\"");
        result(@{@"success" : @NO, @"error" : @"engineRestartRequired", @"diagnostic" : @"A Switch 2 game already ran in this process."});
        return;
      }
    }
    if (retryEngine) self.graphicsCancelled = NO;
    self.launchInProgress = YES;
  }
  S2ArmRelieveHostMemory("before_launch");
  self.menuStrings = menuStrings;
  self.graphicsLabel = [args[@"graphicsLabel"] isKindOfClass:NSString.class] ? args[@"graphicsLabel"] : @"Graphics preparation";
  self.graphicsIncomplete = [args[@"graphicsIncomplete"] isKindOfClass:NSString.class] ? args[@"graphicsIncomplete"] : @"Graphics preparation incomplete";
  self.saveFolder = saveFolder;
  // The Switch 1 engine's Core (MeloNX) and this engine cannot share a process (two .NET runtimes). Its own code,
  // distinct from engineRestartRequired (a Switch 2 game already ran), so the message names the right console. The
  // code and the diagnostic reach the player's failure dialog: they name the console, never the engine.
  if (S2ArmMeloNXCoreLoaded()) {
    self.launchInProgress = NO;
    s2arm_journal("launch", "refused", "\"reason\":\"switch1EngineLoaded\"");
    result(@{@"success" : @NO, @"error" : @"switch1EngineLoaded", @"diagnostic" : @"The Switch 1 engine ran in this session of RewindBox."});
    return;
  }
  // The deletion of earlier preparations (.discarded-*) waits while the game runs: it took 0.34 core in the first race of
  // the IPA 765 test. A failed launch lets it go on; the session's end or park does too (s2arm_session_ended / _parked).
  self.runningGameId = gid;
  S2ArmPreparationGameRunning(YES);
  BOOL hasCatalog = nxnativeCatalogPath.length > 0;
  s2arm_journal("launch", "queued", "\"gid\":\"%s\",\"resume\":%s,\"switching\":%s,\"catalog\":%s",
                gid.UTF8String, resume ? "true" : "false", switching ? "true" : "false",
                hasCatalog ? "true" : "false");
  dispatch_async(self.workQueue, ^{
    s2arm_journal("launch", "dequeued", "\"gid\":\"%s\",\"resume\":%s", gid.UTF8String, resume ? "true" : "false");
    NSDictionary *report = nil;
    @try {
      NSString *previous = self.parkedGameId;
      NSDictionary *saved = switching ? S2ArmTitleEnvironment(YES) : nil;
      const char *title = displayTitle.UTF8String;
      if (title && *title) setenv("S2A_RB_DISPLAY_TITLE", title, 1);
      else unsetenv("S2A_RB_DISPLAY_TITLE");
      if (resume) S2ArmPrepareSaveFolder(saveFolder, docs);
      report = resume ? [self resumeParkedGame:gid]
                      : [self runLaunchWithGid:gid images:images moduleDir:moduleDir gameData:gameData docs:docs pairing:pairing
                                retryEngine:retryEngine paths:graphicsPaths switching:switching catalogPath:nxnativeCatalogPath];
      if (switching) {
        BOOL accepted = [report[@"success"] boolValue];
        if (!accepted) {
          s2a_rb_stage_title_fn stage = (s2a_rb_stage_title_fn)dlsym(RTLD_DEFAULT, S2A_RB_GUEST_STAGE_TITLE);
          if (stage) stage(NULL, NULL, 0);
          if (self.jitSession) [self finishGraphicsRetryHandshake];
          S2ArmRestoreTitleEnvironment(saved);
          if (S2ArmCanSwitchTitle()) self.parkedGameId = previous;
        }
        s2arm_code_finish_switch(accepted);
        s2arm_journal("titleSwitch", accepted ? "accepted" : "refused", NULL);
      }
    } @catch (NSException *exception) {
      report = launchFail(@"launchFailed", @"exception", exception.reason ?: exception.name);
    }
    if (!report) report = launchFail(@"launchFailed", @"launch", @"No launch report produced.");
    dispatch_async(dispatch_get_main_queue(), ^{
      if (![report[@"success"] boolValue]) {
        self.runningGameId = nil;
        S2ArmPreparationGameRunning(NO);
      }
      self.launchInProgress = NO;
      result(report);
    });
  });
}

static BOOL S2ArmStrictGraphicsPrepareEnabled(void) {
  const char *strict = getenv("S2A_RB_STRICT_GRAPHICS_PREPARE");
  return strict && strcmp(strict, "1") == 0;
}

// Patch 0010: the game the player quit was parked (its guests, services, GPU and memory retired, its code pages kept). It
// boots again in the same view controller: no dlopen, no configure, no JIT transaction (the same code pages are reused).
- (NSDictionary *)resumeParkedGame:(NSString *)gid {
  s2arm_journal("resume", "begin", "\"gid\":\"%s\"", gid.UTF8String);
  s2a_rb_guest_parked_fn parked = (s2a_rb_guest_parked_fn)dlsym(RTLD_DEFAULT, S2A_RB_GUEST_PARKED);
  s2a_rb_guest_view_controller_fn viewController = (s2a_rb_guest_view_controller_fn)dlsym(RTLD_DEFAULT, S2A_RB_GUEST_VIEW_CONTROLLER);
  s2a_rb_guest_resume_fn resume = (s2a_rb_guest_resume_fn)dlsym(RTLD_DEFAULT, S2A_RB_GUEST_RESUME);
  s2a_rb_guest_stop_fn stop = (s2a_rb_guest_stop_fn)dlsym(RTLD_DEFAULT, S2A_RB_GUEST_STOP);
  if (!parked || !viewController || !resume || !parked()) {
    self.parkedGameId = nil;
    return launchFail(@"engineRestartRequired", @"resume", @"The engine has no parked session to resume.");
  }
  BOOL strictGraphicsPrepare = S2ArmStrictGraphicsPrepareEnabled();
  if (self.graphicsGeneration) {
    self.graphicsSession = NSUUID.UUID.UUIDString;
    setenv("S2A_RB_CUP_SESSION", self.graphicsSession.UTF8String, 1);
    S2ArmExportGraphicsEvidence(self.graphicsGeneration, self.graphicsSession, self.graphicsReady ? @"reused" : @"resumed");
  }
  if (self.graphicsGeneration && (self.graphicsReady || !strictGraphicsPrepare)) {
    unsetenv("S2A_RB_PREPARE_PROFILE");
    unsetenv("S2A_RB_GPU_GENERATION");
  }
  // Settings changed while parked apply now (the rebuild reloads the graphics settings): the game's profile when it has one
  S2ArmSettingsPrepareLaunch(gid);
  (void)S2ArmExportScreenMaxHz();
  NSMutableDictionary *benchmark = [self.benchmarkContext mutableCopy] ?: [NSMutableDictionary dictionary];
  benchmark[@"settings"] = S2ArmSettingsForGame(gid);   // launch preferences; the engine reports effective settings at begin
  self.benchmarkContext = benchmark;
  [self applyStoredFrameRateLimit:gid];   // patch 0078: S2A_FPS was read once, at this process's first game start
  [self applyStoredFrameInterpolation:gid];   // patch 0345/0421: S2A_RB_FI + S2A_RB_FI_ALL
  [self applyStoredPipelineMode:gid];   // patch 0419: S2A_RB_FLUID_PSO
  __block UIViewController *vc = nil;
  dispatch_sync(dispatch_get_main_queue(), ^{ vc = (__bridge UIViewController *)viewController(); });
  if (!vc) return launchFail(@"engineViewFailed", @"resume", @"The engine did not return the parked view controller.");
  dispatch_semaphore_t done = dispatch_semaphore_create(0);
  __block int resumeRc = 0;
  __block NSString *resumeError = nil;
  dispatch_async(dispatch_get_main_queue(), ^{
    [self waitForPresenterWithAttemptsLeft:10 ready:^(UIViewController *_Nullable presenter) {
      if (!presenter) {
        resumeError = @"no foreground view controller to present the game on";
        resumeRc = -1;
        dispatch_semaphore_signal(done);
        return;
      }
      [presenter presentViewController:vc
                           animated:NO
                         completion:^{
                           char error[600] = "";
                           NSString *retired = self.parkedGameId;
                           self.parkedGameId = nil;
                           resumeRc = resume(error, sizeof error);
                           if (resumeRc != 0) {
                             self.parkedGameId = parked() ? retired : nil;
                             resumeError = @(error);
                             [vc dismissViewControllerAnimated:NO completion:^{ dispatch_semaphore_signal(done); }];
                             return;
                           } else {
                             [self attachSessionMenuTo:vc stop:stop];
                             if (self.graphicsGeneration && !self.graphicsReady && strictGraphicsPrepare) {
                               s2arm_graphics_status_fn status = (s2arm_graphics_status_fn)dlsym(RTLD_DEFAULT, S2ARM_GRAPHICS_STATUS);
                               if (status) [self monitorGraphics:self.graphicsGeneration inView:vc.view status:status];
                             }
                           }
                           dispatch_semaphore_signal(done);
                         }];
    }];
  });
  dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
  if (resumeRc != 0) return launchFail(@"engineStartFailed", @"resume", resumeError);
  S2ArmJournalSessionMemory("resume", "passed", gid, self.graphicsSession, YES);
  return @{@"success" : @YES, @"gid" : gid, @"stage" : @"running", @"resumed" : @YES};
}

static NSDictionary *launchFail(NSString *error, NSString *stage, NSString *detail) {
  s2arm_journal("launch", "failed", "\"stage\":\"%s\",\"error\":\"%s\"", stage.UTF8String, error.UTF8String);
  return @{@"success" : @NO, @"error" : error, @"stage" : stage, @"diagnostic" : detail ?: @""};
}

static int graphicsCancelled(void *ctx) {
  S2ArmEngineBridgePlugin *plugin = (__bridge S2ArmEngineBridgePlugin *)ctx;
  // iOS can suspend the process between checkpoints. Returning to the same
  // process must resume the pending launch without attempting a second dlopen.
  [plugin.graphicsPause lock];
  while (plugin.graphicsBackground && !plugin.graphicsCancelled) [plugin.graphicsPause wait];
  BOOL cancelled = plugin.graphicsCancelled;
  [plugin.graphicsPause unlock];
  return cancelled;
}
static void graphicsProgress(void *ctx, uint64_t done, uint64_t total) {
  S2ArmEngineBridgePlugin *plugin = (__bridge S2ArmEngineBridgePlugin *)ctx;
  uint64_t now = s2arm_code_now_ns();
  @synchronized(plugin) {
    if (done != total && plugin.graphicsLastProgress && now - plugin.graphicsLastProgress < 200000000) return;
    plugin.graphicsLastProgress = now;
  }
  double fraction = total ? (double)done / total : 0;
  NSDictionary *event = @{@"step":@"graphics", @"index":@6, @"count":@7, @"phase":@"inputs",
                          @"fraction":@(fraction), @"done":@(done), @"total":@(total)};
  dispatch_async(dispatch_get_main_queue(), ^{ [plugin.channel invokeMethod:kProgressMethod arguments:event]; });
}

// Runs after the session's own view is visible. The renderer alone can confirm
// that its actual entry points and exact PSOs succeeded on this Metal device.
- (void)monitorGraphics:(S2ArmGraphicsGeneration *)generation inView:(UIView *)view status:(s2arm_graphics_status_fn)status {
  [self.graphicsMonitor invalidate]; [self.graphicsOverlay removeFromSuperview];
  UILabel *label = [UILabel new];
  label.numberOfLines = 2; label.textAlignment = NSTextAlignmentCenter;
  label.textColor = UIColor.whiteColor; label.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.85];
  label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline]; label.text = self.graphicsLabel;
  label.accessibilityTraits = UIAccessibilityTraitUpdatesFrequently;
  label.translatesAutoresizingMaskIntoConstraints = NO; [view addSubview:label];
  [NSLayoutConstraint activateConstraints:@[[label.centerXAnchor constraintEqualToAnchor:view.safeAreaLayoutGuide.centerXAnchor],
    [label.topAnchor constraintEqualToAnchor:view.safeAreaLayoutGuide.topAnchor constant:8],
    [label.widthAnchor constraintLessThanOrEqualToAnchor:view.safeAreaLayoutGuide.widthAnchor],
    [label.heightAnchor constraintGreaterThanOrEqualToConstant:44]]];
  self.graphicsOverlay = label;
  NSString *session = self.graphicsSession;
  __weak S2ArmEngineBridgePlugin *weak = self;
  self.graphicsMonitor = [NSTimer scheduledTimerWithTimeInterval:0.2 repeats:YES block:^(NSTimer *timer) {
    S2ArmEngineBridgePlugin *plugin = weak; if (!plugin) { [timer invalidate]; return; }
    uint64_t s[6] = {0}; int rc = status(s);
    uint64_t total = s[0] + s[2], done = s[1] + s[4];
    if (total) label.text = [NSString stringWithFormat:@"%@\n%llu / %llu", plugin.graphicsLabel, (unsigned long long)done, (unsigned long long)total];
    if (!rc) return;
    [timer invalidate]; plugin.graphicsMonitor = nil;
    NSArray *snapshot = @[@(s[0]), @(s[1]), @(s[2]), @(s[3]), @(s[4]), @(s[5])];
    dispatch_async(plugin.workQueue, ^{
      uint64_t counts[6]; for (NSUInteger i = 0; i < 6; ++i) counts[i] = [snapshot[i] unsignedLongLongValue];
      NSError *failure = nil;
      BOOL ready = rc == 1 && [generation activateWithGPU:counts error:&failure];
      plugin.graphicsReady = ready;
      S2ArmExportGraphicsEvidence(generation, session, ready ? @"verified" : @"incomplete");
      // A refused activation names its cause: the engine's proof (status) or the published files.
      s2arm_journal("graphics", ready ? "activated" : "incomplete",
                    "\"stages\":%llu,\"requestedStages\":%llu,\"strictPSO\":%llu,\"requestedPSO\":%llu,\"deferredRecipes\":%llu,\"status\":%d,\"refusal\":\"%s\"",
                    (unsigned long long)counts[1], (unsigned long long)counts[0], (unsigned long long)counts[4],
                    (unsigned long long)counts[2], (unsigned long long)counts[5], rc,
                    ready ? "" : rc != 1 ? "engine proof incomplete" : failure ? "published files" : "");
      dispatch_async(dispatch_get_main_queue(), ^{
        if (plugin.graphicsOverlay != label) return;
        if (ready) { [label removeFromSuperview]; plugin.graphicsOverlay = nil; return; }
        label.text = [NSString stringWithFormat:@"%@\n%llu / %llu", plugin.graphicsIncomplete,
                     (unsigned long long)done, (unsigned long long)total];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5*NSEC_PER_SEC), dispatch_get_main_queue(), ^{
          if (plugin.graphicsOverlay == label) { [label removeFromSuperview]; plugin.graphicsOverlay = nil; }
        });
      });
    });
  }];
}

static NSString *S2ArmActiveWireDirectory(NSString *gid, NSString *docs, S2ArmGraphicsGeneration *_Nullable generation) {
  if (generation && generation.wire.length) return generation.wire;
  return [docs stringByAppendingPathComponent:[NSString stringWithFormat:@"wire/%@", gid.uppercaseString]];
}

static BOOL S2ArmStageNxnativeCatalog(NSString *_Nullable catalogPath, NSString *wire) {
  if (!catalogPath.length || !catalogPath.isAbsolutePath || !wire.length) return NO;
  NSString *catalogRoot = [S2ArmLibraryRoot() stringByAppendingPathComponent:@"Catalog"];
  if (!S2ArmPathInside(catalogPath, catalogRoot)) return NO;
  struct stat srcSt;
  if (stat(catalogPath.fileSystemRepresentation, &srcSt) != 0 || !S_ISREG(srcSt.st_mode) || srcSt.st_size <= 0) return NO;
  NSFileManager *fm = NSFileManager.defaultManager;
  if (![fm createDirectoryAtPath:wire withIntermediateDirectories:YES attributes:nil error:NULL]) return NO;
  NSString *dest = [wire stringByAppendingPathComponent:@"nxnative_pso.tsv"];
  struct stat dstSt;
  if (stat(dest.fileSystemRepresentation, &dstSt) == 0 && S_ISREG(dstSt.st_mode) &&
      dstSt.st_size == srcSt.st_size &&
      dstSt.st_mtimespec.tv_sec == srcSt.st_mtimespec.tv_sec &&
      dstSt.st_mtimespec.tv_nsec == srcSt.st_mtimespec.tv_nsec) {
    return YES;
  }
  NSString *tmp = [wire stringByAppendingPathComponent:@"nxnative_pso.tsv.tmp"];
  unlink(tmp.fileSystemRepresentation);
  int copied = copyfile(catalogPath.fileSystemRepresentation, tmp.fileSystemRepresentation, NULL, COPYFILE_ALL | COPYFILE_CLONE);
  if (copied != 0) {
    unlink(tmp.fileSystemRepresentation);
    copied = copyfile(catalogPath.fileSystemRepresentation, tmp.fileSystemRepresentation, NULL, COPYFILE_ALL);
  }
  if (copied != 0 || rename(tmp.fileSystemRepresentation, dest.fileSystemRepresentation) != 0) {
    unlink(tmp.fileSystemRepresentation);
    return NO;
  }
  return YES;
}

- (NSDictionary *)runLaunchWithGid:(NSString *)gid
                            images:(NSString *)images
                         moduleDir:(NSString *)moduleDir
                          gameData:(NSString *)gameData
                              docs:(NSString *)docs
                           pairing:(NSString *)pairing
                       retryEngine:(void *)retryEngine
                             paths:(NSArray<NSString *> *)graphicsPaths
                         switching:(BOOL)switching
                       catalogPath:(nullable NSString *)nxnativeCatalogPath {
  s2arm_journal("launch", "begin", "\"gid\":\"%s\"", gid.UTF8String);
  NSString *enginePath = S2ArmEnginePath();
  if (enginePath.length == 0 || ![NSFileManager.defaultManager fileExistsAtPath:enginePath]) {
    return launchFail(@"enginePresent", @"engine", @"S2ArmEngine.framework is not in this build.");
  }
  // Read what the boot will ask the hook for, so the host knows when the boot code is served (and can size the spare pool).
  s2arm_pack_plan plan;
  char planError[512] = "";
  if (s2arm_pack_plan_read(images.fileSystemRepresentation, &plan, planError, sizeof planError) != 0) {
    return launchFail(S2ArmErrorExportInvalid, @"imagePack", @(planError));
  }
  s2arm_journal("imagePack", "read", "\"modules\":%u,\"bootBlocks\":%u,\"bootBytes\":%llu,\"laterBlocks\":%u", plan.modules,
                plan.boot_code_blocks, (unsigned long long)plan.boot_code_bytes, plan.later_code_blocks);

  if (switching) {
    if (!S2ArmCanSwitchTitle() || !self.titleDefaults || !self.saveFolder.length ||
        (self.graphicsGeneration && ![self.graphicsGeneration.gid isEqual:gid]) ||
        (S2ArmStrictGraphicsPrepareEnabled() && self.graphicsGeneration && !self.graphicsReady)) {
      return launchFail(@"engineRestartRequired", @"titleSwitch", @"A completed park and a compatible target are required.");
    }
    if (!s2arm_code_park_pool()) return launchFail(@"busy", @"titleSwitch", @"The previous game is still retiring.");
  }
  BOOL universal = S2ArmRequiresCoreHandshake();
  NSDictionary *jit = [self prepareGuestExecutionWithPairing:pairing universal:universal];
  if (jit) return jit;

  // Environment the engine's main sets, then the flag before the dlopen, then the dlopen (RTLD_NOW | RTLD_GLOBAL).
  if (switching) {
    S2ArmRestoreTitleEnvironment(self.titleDefaults);
    unsetenv("DM_MSL_FALLBACK");
    unsetenv("DM_PSO_USER");
    unsetenv("S2A_RB_PREPARE_PROFILE");
    unsetenv("S2A_RB_GPU_GENERATION");
    unsetenv("S2A_RB_CUP_SESSION");
  } else {
    S2ArmApplyEnvFile();
    if (!self.titleDefaults) self.titleDefaults = S2ArmTitleEnvironment(NO);
  }
  setenv("DOTNET_GCSegmentSize", kGcSegmentSize.UTF8String, 0);
  setenv("MTL_SHADER_CACHE_SIZE", kShaderCacheSize.UTF8String, 0);
  // IPA 783: the engine refused to park with the workgroup enabled (-2) because session.c blacklisted S2A_WORKGROUP.
  // Engine patches 0532 + 0535 make the adaptive 30 Hz frame workgroup ("auto") park-safe (and Seg 73 proved
  // S2A_WORKGROUP=0 left Fire Emblem at 0% P-core / 1.13 GHz / 0.18 W). Default to "auto" under park-compat;
  // explicit env.txt (S2A_WORKGROUP=0) or S2A_RB_PARK_COMPAT=0 still wins.
  setenv("S2A_RB_PARK_COMPAT", "1", 0);
  const char *parkCompat = getenv("S2A_RB_PARK_COMPAT");
  BOOL parkEnabled = parkCompat && strcmp(parkCompat, "1") == 0;
  setenv("S2A_WORKGROUP", parkEnabled ? "auto" : "1", 0);
  const char *workgroup = getenv("S2A_WORKGROUP");
  BOOL parkWorkgroupCompatible = workgroup && (!strcmp(workgroup, "0") || !strcmp(workgroup, "auto"));
  s2arm_journal("parkMode", parkEnabled && parkWorkgroupCompatible ? "compatible" : "legacy", NULL);
  // Select measured engine changes before loading the framework. A value supplied for an A/B run (env.txt) wins.
  // IPA 845: enable the 17 proven title-agnostic CPU/render optimizations across ALL Switch 2 titles
  // instead of restricting them to Mario Kart World alone.
  BOOL fastFusion = [gid caseInsensitiveCompare:@"040041E0212AE000"] == NSOrderedSame;
  BOOL marioKartWorld = [gid caseInsensitiveCompare:@"0400C3F00006E000"] == NSOrderedSame;
  BOOL zeldaOotRemake = [gid caseInsensitiveCompare:@"0400486024DEC000"] == NSOrderedSame;
  BOOL fireEmblem = [gid caseInsensitiveCompare:@"04007EF01F8AE000"] == NSOrderedSame;
  const char *allTitles = "1";
  int vertexProfile = setenv("S2A_RB_NVN2_VATTR_PREFIX", fastFusion ? "1" : "0", 0);
  int stagingProfile = setenv("S2A_RB_UP_PRESSURE_TRIM", allTitles, 0);
  int workgroupProfile = setenv("S2A_RB_WG_CADENCE_IDLE", (workgroup && strcmp(workgroup, "0") != 0) ? allTitles : "0", 0);
  int archiveProfile = setenv("S2A_RB_PSO_ARCHIVE_COALESCE", allTitles, 0);
  int workerProfile = setenv("S2A_RB_YIELD_WORKER_IDLE", allTitles, 0);
  int readAheadProfile = setenv("S2A_RB_POOL_QUEUE_BUDGET", allTitles, 0);
  const char *kartRender = marioKartWorld ? "1" : "0";
  // Preserve reconstructible stage bytes on a real bind for every hosted title.
  // The engine bounds outstanding copies and retries failed writes.
  int shaderBytesProfile = setenv("S2A_RB_DSH_KEEP_MAPPED", "1", 0);
  int shaderQueueProfile = setenv("S2A_RB_SHADER_URGENT_UNIQUE", allTitles, 0);
  // The pool address index edit has no title in it (engine patches 0102 and 0304): every hosted game keeps it.
  int poolIndexProfile = setenv("S2A_RB_POOL_INDEX_UPDATE", "1", 0);
  int textureViewsProfile = setenv("S2A_RB_TEX_FIT_FAST", allTitles, 0);
  int demandProbeProfile = setenv("S2A_RB_DEMAND_PROBE_BATCH", allTitles, 0);
  int audioReprimeProfile = setenv("S2A_RB_AUDIO_REPRIME", allTitles, 0);
  int feedbackProfile = setenv("S2A_RB_FB_DIRECT_SNAPSHOT", allTitles, 0);
  int pipelinePriorityProfile = setenv("S2A_RB_PSO_HOT_FIRST", allTitles, 0);
  int shaderCompletionProfile = setenv("S2A_RB_SHADER_AHEAD_JOIN", allTitles, 0);
  int pipelineLookaheadProfile = setenv("S2A_RB_PSO_LOOK_META", allTitles, 0);
  // IPA 785: 967,104 bounds tables in 300 race frames; 208,326 unproductive word spins;
  // 2,628 draws per frame repeated their shader signature lookup. Enabled for all titles in IPA 845.
  int uniformBoundsProfile = setenv("S2A_RB_UNIFORM_BOUNDS_REUSE", allTitles, 0);
  int waitProbeProfile = setenv("S2A_RB_IDLE_WAIT_PROBE", allTitles, 0);
  int frameKeyProfile = setenv("S2A_RB_FRAME_SHADER_KEY", allTitles, 0);
  // IPA 786 / 877: keep base display-link rate with 33.3 ms hold in game-30 mode (MKW recovery & Fire Emblem native 30 FPS).
  int displayTicksProfile = setenv("S2A_RB_LINK_GAME30", (marioKartWorld || fireEmblem) ? "1" : "0", 0);
  // IPA 825: with no frame-rate limit set, Mario Kart World stayed at 30 fps for minutes once it had held present interval 2
  // for a second (resolution pushes and one-frame spikes sent it there). Engine patch 0319 keeps it at 60 fps.
  int noLockProfile = setenv("S2A_RB_DRS_NO_LOCK", kartRender, 0);
  int residencyCensusProfile = setenv("S2A_RB_RES_TOP_PER_FRAME", allTitles, 0);
  int shaderVariantProfile = setenv("S2A_RB_BOUND_SHADER_VARIANT", allTitles, 0);
  // IPA 786 / 844: the automatic 500 Hz sampler suspends threads up to 32.5 ms.
  // Keep continuous frame statistics in host.log and let diagnostic env.txt opt in via S2A_RB_AUTO_PROBE=1.
  int automaticProbeProfile = setenv("S2A_RB_AUTO_PROBE", "0", 0);
  int saveRestoreProfile = setenv("S2A_RB_SAVE_PROFILE", "1", 0);
  int saveTitleSlots = setenv("S2A_RB_SAVE_TITLE_SLOTS", "1", 0);
  // Launch directly into gameplay with no blocking pre-game loading screen (DM_PSO_PREPARE=0);
  // persistent disk caches warm in the background and shaders are preloaded in-game as bound.
  // env.txt always overrides via overwrite=0.
  int coldCacheProfile = setenv("S2A_RB_NVN2_DISK_CACHE", allTitles, 0) ||
                         setenv("DM_PSO_PREPARE", "0", 0);
  // Frame generation for every game (engine rb_fg.h, MetalFX frame interpolation, iOS 26), off unless the player enabled it; its display
  // rate is exported by S2ArmSettingsPrepareLaunch. S2A_RB_FI_ALL (the legacy adaptive key) is read by the engine only under S2A_RB_FG=0.
  // Universal shadow scaling (S2A_RB_SHADOW_SCALE, exported by S2ArmSettingsPrepareLaunch on launch and resume),
  // fluid non-blocking pipeline compilation (patch 0419), and performance/thermal profile.
  int frameInterpolationProfile = setenv("S2A_RB_FI", (S2ArmFrameGenerationLegacy() ? S2ArmSettingsFrameInterpolation(gid) : S2ArmSettingsFrameGeneration(gid)) ? "1" : "0", 0);
  int frameInterpolationAllProfile = setenv("S2A_RB_FI_ALL", S2ArmSettingsFrameInterpolationAll(gid) ? "1" : "0", 0);
  int screenMaxHzProfile = S2ArmExportScreenMaxHz();
  int fluidPsoProfile = setenv("S2A_RB_FLUID_PSO", [S2ArmSettingsPipelineMode(gid) isEqualToString:@"strict"] ? "0" : "1", 0);
  NSString *perfProfile = S2ArmSettingsPerformanceProfile(gid);
  int perfProfileStatus = 0;
  if ([perfProfile isEqualToString:@"thermalDrs"]) {
    perfProfileStatus = setenv("S2A_RB_DRS_THERMAL", "1", 0) || setenv("S2A_RB_FAIR_SCALE", "0.85", 0);
  } else if ([perfProfile isEqualToString:@"performance"]) {
    perfProfileStatus = setenv("S2A_RB_DRS_THERMAL", "0", 0) || setenv("S2A_RB_FLUID_PSO_MS", "6", 0);
  } else {
    perfProfileStatus = setenv("S2A_RB_DRS_THERMAL", "0", 0);
  }
  BOOL profileFailed = vertexProfile || stagingProfile || workgroupProfile || archiveProfile || workerProfile ||
                       readAheadProfile || shaderBytesProfile || shaderQueueProfile || poolIndexProfile ||
                       textureViewsProfile || demandProbeProfile || audioReprimeProfile || feedbackProfile ||
                       pipelinePriorityProfile || shaderCompletionProfile || pipelineLookaheadProfile ||
                       uniformBoundsProfile || waitProbeProfile || frameKeyProfile ||
                       displayTicksProfile || noLockProfile || residencyCensusProfile || shaderVariantProfile || automaticProbeProfile ||
                       saveRestoreProfile || saveTitleSlots || coldCacheProfile ||
                       frameInterpolationProfile || frameInterpolationAllProfile || screenMaxHzProfile ||
                       fluidPsoProfile || perfProfileStatus;
  s2arm_journal("gameProfile", profileFailed ? "failed" : "selected",
                "\"profile\":\"%s\"", fastFusion ? "fast-fusion" : marioKartWorld ? "mario-kart-world" : zeldaOotRemake ? "zelda-oot-remake" : fireEmblem ? "fire-emblem" : "default");
  // The game language, the engine's brief overlay that the in-game menu shows or hides, and the game's settings profile (the
  // engine's variables of the picture settings; a value from the launch environment or env.txt is kept)
  S2ArmSettingsPrepareLaunch(gid);
  self.benchmarkContext = S2ArmBenchmarkContext(gid, docs);
  S2ArmGuestFileSpace();          // the free space the engine wants for the guest memory files (S2A_GUEST_FILE_MIN_FREE_MB)
  S2ArmPrepareSaveFolder(self.saveFolder, docs);   // the save folder the player sees in Files (S2A_SAVE_FOLDER)
  if (switching) {
    const char *selected = getenv("S2A_SAVE_FOLDER");
    if (!selected || strcmp(selected, self.saveFolder.fileSystemRepresentation))
      return launchFail(@"engineConfigureFailed", @"titleSwitch", @"Could not isolate the destination save folder.");
  }
  void *engine = switching ? RTLD_DEFAULT : retryEngine;
  if (!switching && !engine) {
    rb_s2arm_engine_mark_loading();
    self.engineLoaded = YES;   // exclusive for this process, including pre-configure retry
    s2arm_journal("dlopen", "begin", NULL);
    engine = dlopen(enginePath.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
    if (!engine) return launchFail(@"engineLoadFailed", @"dlopen", @(dlerror() ?: "dlopen failed"));
    s2arm_journal("dlopen", "passed", NULL);
  } else s2arm_journal("graphics", switching ? "retiredTitle" : "reusedUnconfiguredEngine", NULL);

  s2a_rb_guest_configure_fn configure = (s2a_rb_guest_configure_fn)dlsym(engine, S2A_RB_GUEST_CONFIGURE);
  s2a_rb_guest_make_view_controller_fn makeVC = (s2a_rb_guest_make_view_controller_fn)dlsym(engine, S2A_RB_GUEST_MAKE_VIEW_CONTROLLER);
  s2a_rb_guest_start_fn start = (s2a_rb_guest_start_fn)dlsym(engine, S2A_RB_GUEST_START);
  s2a_rb_guest_stop_fn stop = (s2a_rb_guest_stop_fn)dlsym(engine, S2A_RB_GUEST_STOP);   // the in-game menu's Quit
  if (!configure || !makeVC || !start) {
    return launchFail(@"engineAbiMissing", @"dlsym", @"The engine does not export the guest entry points.");
  }

  S2ArmGraphicsGeneration *generation = self.graphicsGeneration;
  s2arm_graphics_status_fn graphicsStatus = NULL;
  // Decouple exhaustive reference-profile sealing (stageInputs + S2A_RB_PREPARE_PROFILE) from
  // normal game launch: reuse the staged compatible cache directly (every shader and Metal
  // binary archive is still strictly validated per artifact at runtime). Opt-in via
  // S2A_RB_STRICT_GRAPHICS_PREPARE=1 when sealing a full reference profile.
  BOOL strictGraphicsPrepare = S2ArmStrictGraphicsPrepareEnabled();
  BOOL pendingGPU = generation && !self.graphicsReady && strictGraphicsPrepare;
  if (generation) {
    if (![generation.gid isEqual:gid] || ![generation.gameDir isEqual:docs.stringByDeletingLastPathComponent])
      return launchFail(S2ArmErrorPrepareFailed, @"graphics", @"The planned graphics generation belongs to another game.");
    self.graphicsSession = NSUUID.UUID.UUIDString;
    setenv("S2A_RB_CUP_SESSION", self.graphicsSession.UTF8String, 1);
    S2ArmExportGraphicsEvidence(generation, self.graphicsSession,
                                pendingGPU ? @"starting" : (self.graphicsReady ? @"reused" : @"resumed"));
    if (pendingGPU) {
      s2arm_graphics_prepare_fn prepare = (s2arm_graphics_prepare_fn)dlsym(engine, S2ARM_GRAPHICS_PREPARE);
      graphicsStatus = (s2arm_graphics_status_fn)dlsym(engine, S2ARM_GRAPHICS_STATUS);
      if (!prepare || !graphicsStatus) return launchFail(@"engineAbiMissing", @"graphics", @"The verified graphics preparation entry points are missing.");
      uint64_t stages[8] = {0}; self.graphicsLastProgress = 0;
      NSTimeInterval prepareStart = NSProcessInfo.processInfo.systemUptime;
      int rc = prepare(gid.UTF8String, generation.buildID.UTF8String, gameData.fileSystemRepresentation,
                       generation.wire.fileSystemRepresentation, graphicsCancelled, (__bridge void *)self, stages,
                       rb_s2arm_shader_inflate, graphicsProgress, rb_s2arm_shader_inflate_fd);
      s2arm_journal("graphics", "stageInputs", "\"result\":%d,\"wanted\":%llu,\"recovered\":%llu,\"missing\":%llu,\"translated\":%llu,\"refused\":%llu,\"prepareMs\":%llu",
                    rc, (unsigned long long)stages[0], (unsigned long long)stages[3], (unsigned long long)stages[4],
                    (unsigned long long)stages[5], (unsigned long long)stages[6],
                    (unsigned long long)((NSProcessInfo.processInfo.systemUptime - prepareStart) * 1000));
      S2ArmExportGraphicsEvidence(generation, self.graphicsSession, rc ? @"interrupted" : @"inputs");
      if (rc) {
        // No guest session or code pages have been created. End this helper
        // transaction; a retry must pass the normal attach and probe again.
        if (universal) [self finishGraphicsRetryHandshake];
        self.graphicsRetry = [[S2ArmGraphicsRetry alloc] initWithEngine:engine game:gid paths:graphicsPaths];
        return launchFail(rc == 1 ? S2ArmErrorCancelled : S2ArmErrorPrepareFailed, @"graphics",
                          @"Graphics preparation stopped before rendering. Its checkpoints were retained.");
      }
    }
    NSString *profile = [generation.wire stringByAppendingPathComponent:@"pso_reference.tsv"];
    if (setenv("DM_MSL_FALLBACK", [generation.wire stringByAppendingPathComponent:@"shaders"].fileSystemRepresentation, 1) ||
        setenv("DM_PSO_USER", [generation.wire stringByAppendingPathComponent:@"pso_user.tsv"].fileSystemRepresentation, 1) ||
        (pendingGPU ? setenv("S2A_RB_PREPARE_PROFILE", profile.fileSystemRepresentation, 1) : unsetenv("S2A_RB_PREPARE_PROFILE")) ||
        (pendingGPU ? setenv("S2A_RB_GPU_GENERATION", generation.wire.lastPathComponent.fileSystemRepresentation, 1) : unsetenv("S2A_RB_GPU_GENERATION")))
      return launchFail(S2ArmErrorPrepareFailed, @"graphics", @"Could not select the graphics cache.");
    s2arm_journal("graphics", pendingGPU ? "staged" : (self.graphicsReady ? "verifiedGeneration" : "reusedDirectCache"), NULL);
  }

  if (pendingGPU && universal && (self.jitSession.finished || !S2ArmHostHasLiveDebugger())) {
    // A long local scan or a foreground/background interval may outlast the
    // helper. Renew the normal handshake before requesting any code pages.
    [self finishGraphicsRetryHandshake];
    self.graphicsRetry = [[S2ArmGraphicsRetry alloc] initWithEngine:engine game:gid paths:graphicsPaths];
    jit = [self prepareGuestExecutionWithPairing:pairing universal:universal];
    if (jit) return jit;
  }
  if (universal) {
    // The spare pool covers code the game loads after the detach (later NROs): command 1 cannot run once detached.
    // It also covers the boot code: if the boot is not served before the deadline, the helper detaches anyway and the
    // engine's first request must still find pages. Mario Kart World on IPA 731 asked for main's 42 MB right after a
    // forced detach, and a 16 MB pool ended the session (pool exhausted, code 134).
    uint64_t pool = plan.boot_code_bytes + plan.later_code_bytes + (16ull << 20);
    if (s2arm_code_prepare_pool(pool) != 0) {
      s2arm_journal("pool", "skipped", "\"bytes\":%llu", (unsigned long long)pool);   // launch still proceeds; later NROs may fail
    }
  }

  s2a_rb_guest_config config = {0};
  config.size = sizeof config;
  config.game_id = gid.UTF8String;
  config.images = images.fileSystemRepresentation;
  config.module_dir = moduleDir.fileSystemRepresentation;
  config.caps_dir = NULL;   // = module_dir, where the module step copied s2a_caps.tsv with the shell's other tables
  config.game_data = gameData.fileSystemRepresentation;
  config.ryu_data = NULL;   // = <docs>/S2A/ryujinx
  config.docs = docs.fileSystemRepresentation;
  config.prepare_code = s2arm_code_prepare;
  config.prepare_context = (__bridge void *)self;
  config.session_ended = s2arm_session_ended;
  config.ended_context = (__bridge void *)self;
  config.session_parked = s2arm_session_parked;   // patch 0010: Quit parks the session; the same game can resume
  config.parked_context = (__bridge void *)self;
  char configError[600] = "";
  [self.graphicsRetry consume];
  self.graphicsRetry = nil;   // even a failed configure is not replayable
  if (switching) {
    if (nxnativeCatalogPath.length) {
      NSString *activeWire = S2ArmActiveWireDirectory(gid, docs, generation);
      BOOL catalogStaged = S2ArmStageNxnativeCatalog(nxnativeCatalogPath, activeWire);
      s2arm_journal("catalog", "staged", "\"present\":%s", catalogStaged ? "true" : "false");
    }
    self.unconfiguredEngine = NULL;
    s2a_rb_stage_title_fn stage = (s2a_rb_stage_title_fn)dlsym(engine, S2A_RB_GUEST_STAGE_TITLE);
    if (!stage || stage(&config, configError, sizeof configError))
      return launchFail(@"engineRestartRequired", @"titleSwitch", @(configError));
    NSDictionary *report = [self resumeParkedGame:gid];
    if (universal && [report[@"success"] boolValue]) [self detachAfterBootServed:&plan];
    return report;
  }
  if (nxnativeCatalogPath.length) {
    NSString *activeWire = S2ArmActiveWireDirectory(gid, docs, generation);
    BOOL catalogStaged = S2ArmStageNxnativeCatalog(nxnativeCatalogPath, activeWire);
    s2arm_journal("catalog", "staged", "\"present\":%s", catalogStaged ? "true" : "false");
  }
  self.unconfiguredEngine = NULL;
  s2arm_journal("configure", "begin", NULL);
  if (configure(&config, configError, sizeof configError) != 0) {
    return launchFail(@"engineConfigureFailed", @"configure", @(configError));
  }
  s2arm_journal("configure", "passed", NULL);

  // The view controller and the start are on the main thread; the host presents it full screen (landscape only).
  __block UIViewController *vc = nil;
  dispatch_sync(dispatch_get_main_queue(), ^{ vc = (__bridge UIViewController *)makeVC(); });
  if (!vc) return launchFail(@"engineViewFailed", @"viewController", @"The engine did not return a view controller.");
  s2arm_journal("viewController", "passed", NULL);

  // Present on the main thread; the start runs in the presentation's completion (the view controller is then in a window),
  // and a semaphore carries its result back to this background thread.
  dispatch_semaphore_t done = dispatch_semaphore_create(0);
  __block int startRc = 0;
  __block NSString *startError = nil;
  dispatch_async(dispatch_get_main_queue(), ^{
    [self waitForPresenterWithAttemptsLeft:10 ready:^(UIViewController *_Nullable presenter) {
      if (!presenter) {
        startError = @"no foreground view controller to present the game on";
        startRc = -1;
        dispatch_semaphore_signal(done);
        return;
      }
      [presenter presentViewController:vc
                             animated:NO
                           completion:^{
                             char error[600] = "";
                             startRc = start(error, sizeof error);
                             if (startRc != 0) {
                               startError = @(error);
                               [vc dismissViewControllerAnimated:NO completion:^{ dispatch_semaphore_signal(done); }];
                               return;
                             } else {
                               [self attachSessionMenuTo:vc stop:stop];
                               if (pendingGPU) [self monitorGraphics:generation inView:vc.view status:graphicsStatus];
                             }
                             dispatch_semaphore_signal(done);
                           }];
    }];
  });
  dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
  if (startRc != 0) return launchFail(@"engineStartFailed", @"start", startError);
  S2ArmJournalSessionMemory("start", "passed", gid, self.graphicsSession, NO);

  if (universal) [self detachAfterBootServed:&plan];
  s2arm_code_stats finalStats;
  s2arm_code_stats_get(&finalStats);
  s2arm_journal("launch", "running", "\"servedBlocks\":%u,\"afterDetach\":%u", finalStats.served_blocks, finalStats.after_detach_blocks);
  return @{@"success" : @YES, @"gid" : gid, @"stage" : @"running"};
}

- (void)emitCatalogProgressWithDetail:(NSString *_Nullable)detail
                                phase:(NSString *)phase
                             fraction:(double)fraction
                                 done:(uint64_t)done
                                total:(uint64_t)total {
  NSDictionary *event = @{
    @"step" : @"catalog",
    @"detail" : detail ?: @"",
    @"index" : @0,
    @"count" : @1,
    @"phase" : phase ?: @"sync",
    @"fraction" : @(fraction),
    @"done" : @(done),
    @"total" : @(total),
  };
  dispatch_async(dispatch_get_main_queue(), ^{
    [self.channel invokeMethod:kProgressMethod arguments:event];
  });
}

static void catalogProgress(void *ctx, uint64_t done, uint64_t total) {
  S2ArmEngineBridgePlugin *plugin = (__bridge S2ArmEngineBridgePlugin *)ctx;
  uint64_t now = s2arm_code_now_ns();
  NSString *detail = nil;
  NSString *emitPhase = nil;
  double emitFraction = -1.0;
  uint64_t unitsDone = 0;
  uint64_t unitsTotal = 0;
  @synchronized(plugin) {
    S2ArmCatalogProgressState *st = plugin.catalogProgressState;
    if (!st) return;
    BOOL triggerBake = st.sawBake ||
                       (st.sawTranslate && (done == 0 || done < st.lastRawDone || total != st.lastRawTotal)) ||
                       (st.sawScanTick && st.lastRawDone > 0 && done == 0);
    if (triggerBake) {
      st.sawBake = YES;
      emitPhase = @"bake";
      double sub = total ? (double)done / (double)total : 0.0;
      if (sub < 0.0) sub = 0.0;
      if (sub > 1.0) sub = 1.0;
      emitFraction = 0.72 + 0.27 * sub;
      unitsDone = done;
      unitsTotal = total;
    } else if (total > 0 && done * 2 > total) {
      st.sawTranslate = YES;
      emitPhase = @"translate";
      uint64_t half = total / 2;
      uint64_t sTotal = half ? half : 1;
      uint64_t sDone = done > half ? done - half : 0;
      if (sDone > sTotal) sDone = sTotal;
      double sub = (double)sDone / (double)sTotal;
      if (sub < 0.0) sub = 0.0;
      if (sub > 1.0) sub = 1.0;
      emitFraction = 0.35 + 0.37 * sub;
      unitsDone = sDone;
      unitsTotal = sTotal;
    } else {
      emitPhase = @"scan";
      if (done == 0) {
        emitFraction = st.hasDeterminateFraction ? st.maxFraction : -1.0;
        unitsDone = st.hasDeterminateFraction ? st.lastUnitsDone : 0;
        unitsTotal = st.hasDeterminateFraction ? st.lastUnitsTotal : 0;
      } else {
        st.sawScanTick = YES;
        double sub = total ? (double)(done * 2) / (double)total : 0.0;
        if (sub < 0.0) sub = 0.0;
        if (sub > 1.0) sub = 1.0;
        emitFraction = 0.04 + 0.31 * sub;
        unitsDone = (uint64_t)(sub * 100.0);
        unitsTotal = 100;
      }
    }

    if (emitFraction >= 0.0) {
      if (emitFraction < st.maxFraction) emitFraction = st.maxFraction;
      else st.maxFraction = emitFraction;
      st.hasDeterminateFraction = YES;
    }
    BOOL phaseChanged = ![emitPhase isEqualToString:st.phase];
    if (!phaseChanged && done != total && st.lastProgressNs && now - st.lastProgressNs < 200000000ull) {
      st.lastRawDone = done;
      st.lastRawTotal = total;
      return;
    }
    st.phase = emitPhase;
    st.lastRawDone = done;
    st.lastRawTotal = total;
    st.lastProgressNs = now;
    st.lastUnitsDone = unitsDone;
    st.lastUnitsTotal = unitsTotal;
    detail = st.displayName.length ? st.displayName : st.gid;
  }
  [plugin emitCatalogProgressWithDetail:detail phase:emitPhase fraction:emitFraction done:unitsDone total:unitsTotal];
}

- (void)syncShaderCatalog:(id)arguments result:(FlutterResult)result {
  NSString *deviceMachine = S2ArmCurrentDeviceMachine();
  if (!S2ArmIsSupportedDeviceMachine(deviceMachine)) {
    s2arm_journal("catalog", "refused", "\"code\":\"unsupportedDevice\",\"machine\":\"%s\"", deviceMachine.UTF8String ?: "");
    result(@{@"success" : @NO, @"code" : @"unsupportedDevice", @"diagnostic" : @"Switch 2 requires iPhone 16 Pro Max or later."});
    return;
  }
  NSDictionary *args = [arguments isKindOfClass:NSDictionary.class] ? arguments : @{};
  NSString *exportFolder = [args[@"exportFolder"] isKindOfClass:NSString.class] ? args[@"exportFolder"] : nil;
  NSString *nxnativeCatalogPath = [args[@"nxnativeCatalogPath"] isKindOfClass:NSString.class] ? args[@"nxnativeCatalogPath"] : nil;
  NSString *displayName = [args[@"displayName"] isKindOfClass:NSString.class] ? args[@"displayName"] : nil;
  if (!exportFolder.length) {
    s2arm_journal("catalog", "refused", "\"code\":\"%s\"", S2ArmErrorInvalidArguments.UTF8String);
    result(@{@"success" : @NO, @"code" : S2ArmErrorInvalidArguments});
    return;
  }
  if (S2ArmMeloNXCoreLoaded()) {
    s2arm_journal("catalog", "refused", "\"code\":\"switch1EngineLoaded\"");
    result(@{@"success" : @NO, @"code" : @"switch1EngineLoaded"});
    return;
  }
  @synchronized(self) {
    if (self.activePreparation || self.launchInProgress || self.catalogSyncInProgress || self.runningGameId.length) {
      s2arm_journal("catalog", "refused", "\"code\":\"busy\"");
      result(@{@"success" : @NO, @"code" : @"busy"});
      return;
    }
    if ((self.engineLoaded || rb_s2arm_engine_loaded() != 0) && !self.unconfiguredEngine) {
      s2arm_journal("catalog", "refused", "\"code\":\"engineRestartRequired\"");
      result(@{@"success" : @NO, @"code" : @"engineRestartRequired"});
      return;
    }
    self.catalogSyncInProgress = YES;
  }
  self.graphicsCancelled = NO;
  self.graphicsLastProgress = 0;

  S2ArmCatalogProgressState *progressState = [S2ArmCatalogProgressState new];
  progressState.displayName = displayName.length ? displayName : nil;
  progressState.phase = @"queued";
  progressState.startNs = s2arm_code_now_ns();
  progressState.maxFraction = 0.0;
  @synchronized(self) {
    self.catalogProgressState = progressState;
  }
  [self wakeGraphicsPause];
  [self emitCatalogProgressWithDetail:progressState.displayName phase:@"queued" fraction:-1.0 done:0 total:0];
  s2arm_journal("catalog", "queued", NULL);

  __weak S2ArmEngineBridgePlugin *weakSelf = self;
  dispatch_source_t heartbeat = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
  dispatch_source_set_timer(heartbeat, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)),
                            (uint64_t)(1 * NSEC_PER_SEC), (uint64_t)(250 * NSEC_PER_MSEC));
  dispatch_source_set_event_handler(heartbeat, ^{
    S2ArmEngineBridgePlugin *plugin = weakSelf;
    if (!plugin) return;
    NSString *detail = nil;
    NSString *emitPhase = nil;
    double emitFraction = -1.0;
    uint64_t unitsDone = 0;
    uint64_t unitsTotal = 0;
    NSString *wireCopy = nil;
    BOOL needWireProbe = NO;
    @synchronized(plugin) {
      S2ArmCatalogProgressState *st = plugin.catalogProgressState;
      if (!st) return;
      detail = st.displayName.length ? st.displayName : st.gid;
      emitPhase = plugin.graphicsCancelled ? @"cancelling"
                  : (NSProcessInfo.processInfo.thermalState >= NSProcessInfoThermalStateSerious ? @"thermalPause" : st.phase);
      emitFraction = st.hasDeterminateFraction ? st.maxFraction : -1.0;
      unitsDone = st.lastUnitsDone;
      unitsTotal = st.lastUnitsTotal;
      if ([st.phase isEqualToString:@"scan"] && !st.sawScanTick && st.wire.length && !plugin.graphicsCancelled) {
        needWireProbe = YES;
        wireCopy = st.wire;
      }
    }
    if (needWireProbe && wireCopy.length) {
      NSString *stdIndex = [wireCopy stringByAppendingPathComponent:@"stage-index-v1.tsv"];
      uint64_t indexBytes = 0;
      NSString *bestExt = nil;
      NSDate *bestMtime = nil;
      NSFileManager *probeFm = NSFileManager.defaultManager;
      for (NSString *entry in [probeFm contentsOfDirectoryAtPath:wireCopy error:nil] ?: @[]) {
        if ([entry hasPrefix:@"stage-index-external-v1-"] && [entry hasSuffix:@".tsv"]) {
          NSString *candidate = [wireCopy stringByAppendingPathComponent:entry];
          struct stat esb;
          if (stat(candidate.fileSystemRepresentation, &esb) == 0 && S_ISREG(esb.st_mode)) {
            NSDate *mtime = [probeFm attributesOfItemAtPath:candidate error:nil][NSFileModificationDate];
            if (!bestExt || (mtime && (!bestMtime || [mtime compare:bestMtime] == NSOrderedDescending))) {
              bestExt = candidate;
              bestMtime = mtime;
            }
          }
        }
      }
      struct stat sb;
      if (bestExt.length && stat(bestExt.fileSystemRepresentation, &sb) == 0 && S_ISREG(sb.st_mode)) {
        indexBytes = (uint64_t)sb.st_size;
      } else if (stat(stdIndex.fileSystemRepresentation, &sb) == 0 && S_ISREG(sb.st_mode)) {
        indexBytes = (uint64_t)sb.st_size;
      }
      if (indexBytes > 0 && unitsTotal == 0) unitsDone = indexBytes;
    }
    [plugin emitCatalogProgressWithDetail:detail phase:emitPhase fraction:emitFraction done:unitsDone total:unitsTotal];
  });
  dispatch_resume(heartbeat);

  dispatch_async(self.workQueue, ^{
    s2arm_journal("catalog", "dequeued", NULL);
    NSDictionary *outcome = nil;
    @try { do {
      if (self.graphicsCancelled) {
        outcome = @{@"success" : @NO, @"cancelled" : @YES, @"code" : @"cancelled"};
        break;
      }
      @synchronized(self) {
        progressState.phase = @"prepare";
      }
      [self emitCatalogProgressWithDetail:progressState.displayName phase:@"prepare" fraction:-1.0 done:0 total:0];

      NSDictionary *detected = S2ArmDetectExport(exportFolder);
      if (![detected[@"success"] boolValue]) {
        outcome = @{@"success" : @NO, @"code" : detected[@"code"] ?: S2ArmErrorNotExportFolder,
                    @"diagnostic" : detected[@"diagnostic"] ?: @""};
        break;
      }
      NSString *gid = detected[@"gid"];
      NSString *gameDir = S2ArmGameDirectory(gid);
      NSString *gameData = [gameDir stringByAppendingPathComponent:@"pack"];
      NSString *docs = [gameDir stringByAppendingPathComponent:@"docs"];
      NSString *root = [gameDir stringByAppendingPathComponent:@"root"];
      NSFileManager *fm = NSFileManager.defaultManager;
      if (![fm fileExistsAtPath:[gameData stringByAppendingPathComponent:@"index.tsv"]] ||
          ![fm fileExistsAtPath:docs]) {
        outcome = @{@"success" : @NO, @"code" : @"notPrepared", @"gid" : gid ?: @""};
        break;
      }
      S2ArmGraphicsGeneration *generation = [S2ArmGraphicsGeneration planForGame:gid directory:gameDir root:root
                                                                            chain:S2ArmShippedDirectChain() reused:YES error:NULL];
      if (generation && !generation.active) {
        NSError *stageError = nil;
        BOOL stagedOk = [generation stage:^BOOL { return self.graphicsCancelled; }
                                 progress:^(NSUInteger count) { (void)count; }
                                    error:&stageError];
        if (!stagedOk) {
          BOOL wasCancelled = self.graphicsCancelled;
          outcome = @{@"success" : @NO,
                      @"cancelled" : @(wasCancelled),
                      @"code" : wasCancelled ? @"cancelled" : @"prepareFailed",
                      @"diagnostic" : stageError.localizedDescription ?: @"",
                      @"gid" : gid ?: @""};
          break;
        }
      }
      NSString *activeWire = S2ArmActiveWireDirectory(gid, docs, generation);
      if (nxnativeCatalogPath.length) (void)S2ArmStageNxnativeCatalog(nxnativeCatalogPath, activeWire);
      if (![fm fileExistsAtPath:[activeWire stringByAppendingPathComponent:@"nxnative_pso.tsv"]]) {
        outcome = @{@"success" : @NO, @"code" : @"catalogMissing", @"gid" : gid ?: @""};
        break;
      }
      @synchronized(self) {
        progressState.gid = gid;
        progressState.wire = activeWire;
        if (!progressState.displayName.length) progressState.displayName = gid;
        progressState.phase = @"engine";
      }
      if (self.graphicsCancelled) {
        outcome = @{@"success" : @NO, @"cancelled" : @YES, @"code" : @"cancelled", @"gid" : gid ?: @""};
        break;
      }
      NSString *enginePath = S2ArmEnginePath();
      if (!enginePath.length || ![fm fileExistsAtPath:enginePath]) {
        outcome = @{@"success" : @NO, @"code" : @"engineMissing", @"gid" : gid ?: @""};
        break;
      }
      [self emitCatalogProgressWithDetail:(progressState.displayName.length ? progressState.displayName : gid)
                                    phase:@"engine" fraction:-1.0 done:0 total:0];
      void *engine = self.unconfiguredEngine;
      BOOL reusedEngine = engine != NULL;
      if (!engine) {
        setenv("DOTNET_GCSegmentSize", kGcSegmentSize.UTF8String, 0);
        setenv("MTL_SHADER_CACHE_SIZE", kShaderCacheSize.UTF8String, 0);
        rb_s2arm_engine_mark_loading();
        self.engineLoaded = YES;
        engine = dlopen(enginePath.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
        if (!engine) {
          outcome = @{@"success" : @NO, @"code" : @"engineLoadFailed", @"gid" : gid ?: @"",
                      @"diagnostic" : @(dlerror() ?: "dlopen failed")};
          break;
        }
        self.unconfiguredEngine = engine;
      }
      s2arm_journal("catalog", "dlopen", "\"gid\":\"%s\",\"reused\":%s", gid.UTF8String, reusedEngine ? "true" : "false");
      s2arm_catalog_sync_fn syncFn = (s2arm_catalog_sync_fn)dlsym(engine, S2ARM_CATALOG_SYNC);
      if (!syncFn) {
        outcome = @{@"success" : @NO, @"code" : @"engineAbiMissing", @"gid" : gid ?: @""};
        break;
      }
      if (self.graphicsCancelled) {
        outcome = @{@"success" : @NO, @"cancelled" : @YES, @"code" : @"cancelled", @"gid" : gid ?: @""};
        break;
      }
      @synchronized(self) {
        progressState.phase = @"scan";
      }
      [self emitCatalogProgressWithDetail:(progressState.displayName.length ? progressState.displayName : gid)
                                    phase:@"scan" fraction:-1.0 done:0 total:0];
      s2arm_journal("catalog", "syncStart", "\"gid\":\"%s\"", gid.UTF8String);
      uint64_t stats[8] = {0};
      NSTimeInterval t0 = NSProcessInfo.processInfo.systemUptime;
      int rc = syncFn(gid.UTF8String, gameData.fileSystemRepresentation, activeWire.fileSystemRepresentation,
                      graphicsCancelled, (__bridge void *)self, stats,
                      rb_s2arm_shader_inflate, catalogProgress, rb_s2arm_shader_inflate_fd);
      uint64_t elapsedMs = (uint64_t)((NSProcessInfo.processInfo.systemUptime - t0) * 1000);
      s2arm_journal("catalog", rc == 0 ? "synced" : rc == 1 ? "cancelled" : "failed",
                    "\"gid\":\"%s\",\"wanted\":%llu,\"current\":%llu,\"translated\":%llu,\"unlocated\":%llu,\"refused\":%llu,\"pso\":%llu,\"ms\":%llu,\"rc\":%d",
                    gid.UTF8String, (unsigned long long)stats[2], (unsigned long long)stats[3],
                    (unsigned long long)stats[4], (unsigned long long)stats[5], (unsigned long long)stats[6],
                    (unsigned long long)stats[7], (unsigned long long)elapsedMs, rc);
      BOOL ok = rc == 0;
      BOOL cancelled = rc == 1;
      NSMutableDictionary *resultMap = [@{
        @"success" : @(ok),
        @"cancelled" : @(cancelled),
        @"code" : rc == 0 ? @"ok" : rc == 1 ? @"cancelled" : @"catalogSyncFailed",
        @"gid" : gid,
        @"catalogRows" : @(stats[0]),
        @"compatRows" : @(stats[1]),
        @"stagesWanted" : @(stats[2]),
        @"stagesAlreadyCurrent" : @(stats[3]),
        @"stagesNewlyTranslated" : @(stats[4]),
        @"stagesUnlocated" : @(stats[5]),
        @"stagesRefused" : @(stats[6]),
        @"psoRowsMaterialized" : @(stats[7]),
        @"elapsedMs" : @(elapsedMs),
      } mutableCopy];
      if (!ok && !cancelled) {
        resultMap[@"diagnostic"] = [NSString stringWithFormat:@"syncFn returned %d", rc];
      }
      outcome = [resultMap copy];
    } while (0); } @catch (NSException *exception) {
      s2arm_journal("catalog", "exception", NULL);
      outcome = @{
        @"success" : @NO,
        @"code" : @"catalogSyncException",
        @"diagnostic" : exception.reason ?: exception.name ?: @"NSException",
      };
    } @finally {
      dispatch_source_cancel(heartbeat);
      @synchronized(self) {
        self.catalogProgressState = nil;
      }
      self.catalogSyncInProgress = NO;
      NSDictionary *finalOutcome = outcome ?: @{@"success" : @NO, @"code" : @"catalogSyncFailed"};
      dispatch_async(dispatch_get_main_queue(), ^{ result(finalOutcome); });
    }
  });
}

// Waits until the boot code blocks have been served, then detaches the helper and completes the JIT transaction.
- (void)detachAfterBootServed:(const s2arm_pack_plan *)plan {
  uint64_t deadline = s2arm_code_now_ns() + (uint64_t)(kAttachTimeout * 1000000000.0);
  for (;;) {
    s2arm_code_stats stats;
    s2arm_code_stats_get(&stats);
    uint64_t now = s2arm_code_now_ns();
    BOOL served = s2arm_pack_plan_boot_served(plan, stats.served_blocks, stats.served_bytes);
    BOOL quiesced = stats.in_progress == 0 && stats.last_activity_ns && now - stats.last_activity_ns > kBootQuiesceNs;
    if ((served && quiesced) || now > deadline) {
      s2arm_journal("bootServed", served ? "passed" : "timeout", "\"servedBlocks\":%u,\"servedBytes\":%llu", stats.served_blocks,
                    (unsigned long long)stats.served_bytes);
      break;
    }
    usleep(50000);
  }
  s2arm_code_detach();
  [self finishHelperSession];
}

// A nil result means the existing platform-specific preflight has succeeded.
- (NSDictionary *)prepareGuestExecutionWithPairing:(NSString *)pairing universal:(BOOL)universal {
  if (universal) {
    NSDictionary *jit = [self attachHelperWithPairing:pairing];
    if (![jit[@"success"] boolValue]) return jit;
  } else {
    // Below iOS 26 the helper's classic attach/detach (not wired in v1) leaves CS_DEBUGGED; here the process must already be
    // JIT-enabled. The whole device path so far is iOS 26+ (study § 6.4), so this branch is a guard, not a tested route.
    if (!S2ArmHostHasGetTaskAllow() || !S2ArmHostIsDebugged()) {
      return launchFail(@"jitUnavailable", @"jit", @"Below iOS 26 the process must already be JIT-enabled.");
    }
  }
  s2arm_code_begin(universal);

  if (universal) {
    // Prove the debugger round-trip before the dlopen, as the RPCS3 loader does at the Core boundary.
    uint64_t nonce = self.jitSession.probeNonce;
    if (s2arm_code_probe(nonce) != nonce + 1) {
      [self.jitSession close];
      self.jitSession = nil;
      return launchFail(@"jitUnavailable", @"jitProbe", @"The debugger did not answer the nonce probe.");
    }
    s2arm_journal("jitProbe", "passed", NULL);
  }
  return nil;
}

- (void)finishGraphicsRetryHandshake {
  S2ArmJitSession *session = self.jitSession;
  if (!session.finished && session.attached && S2ArmHostHasLiveDebugger()) s2arm_code_detach();
  [self finishHelperSession];
}

- (void)finishHelperSession {
  S2ArmJitSession *session = self.jitSession;
  if (session) {
    BOOL completed = [session waitUntilFinished:kCompletionTimeout];
    s2arm_journal("jitDetach", completed && session.success ? "passed" : "incomplete", "\"debugged\":%d", S2ArmHostIsDebugged() ? 1 : 0);
    [session close];
    self.jitSession = nil;
  }
}

- (NSDictionary *)attachHelperWithPairing:(NSString *)pairing {
  if (![pairing isKindOfClass:NSString.class] || ![NSFileManager.defaultManager isReadableFileAtPath:pairing]) {
    return launchFail(@"jitPairingRequired", @"jit", @"A readable pairing file is required for the JIT helper.");
  }
  if (!S2ArmHostHasGetTaskAllow()) return launchFail(@"jitUnavailable", @"jit", @"This installation does not keep get-task-allow.");
  NSData *pairingData = [NSData dataWithContentsOfFile:pairing options:NSDataReadingMappedIfSafe error:nil];
  if (pairingData.length == 0) return launchFail(@"jitUnavailable", @"jit", @"The stored pairing file could not be read.");
  NSError *sessionError = nil;
  S2ArmJitSession *session = [[S2ArmJitSession alloc] initWithError:&sessionError];
  if (!session) return launchFail(@"jitUnavailable", @"jit", sessionError.localizedDescription);
  session.requiresCoreHandshake = YES;
  self.jitSession = session;
  [session startReader];
  NSError *launchError = nil;
  if (![session launchHelperWithPairingData:pairingData error:&launchError]) {
    [session close];
    self.jitSession = nil;
    return launchFail(@"jitUnavailable", @"jit", launchError.localizedDescription);
  }
  if (![session waitUntilConnected:kHelperConnectTimeout]) {
    [session close];
    self.jitSession = nil;
    return launchFail(@"jitUnavailable", @"jit", session.finalMessage.length ? session.finalMessage : @"The JIT helper did not connect.");
  }
  s2arm_journal("jitHelper", "connected", NULL);
  if (![session waitUntilAttached:kAttachTimeout]) {
    [session close];
    self.jitSession = nil;
    return launchFail(@"jitUnavailable", @"jit", session.finalMessage.length ? session.finalMessage : @"The JIT helper did not attach.");
  }
  s2arm_journal("jitHelper", "attached", NULL);
  return @{@"success" : @YES};
}

#pragma mark - in-game menu

// Main thread, once the engine started in its presented view controller.
- (void)attachSessionMenuTo:(UIViewController *)vc stop:(s2a_rb_guest_stop_fn)stop {
  self.engineViewController = vc;
  self.sessionMenu = [[S2ArmSessionMenu alloc] initWithViewController:vc
                                                              strings:self.menuStrings ?: @{}
                                                                 stop:^{
                                                                   s2arm_journal("menu", "quit", NULL);
                                                                   // The engine stops on its own queue; session_ended follows.
                                                                   if (stop) stop("rewindbox-menu");
                                                                 }];
  self.sessionMenu.benchmarkContext = self.benchmarkContext;
  self.sessionMenu.gameId = self.runningGameId;   // its settings profile, when it has one, is what the menu reads and changes
  // Patch 0078: the frame-rate limit the player picks in the menu is in effect at once (the other settings still wait for the next start)
  // Patch 0345: frame generation too, in a session the engine started with it (S2A_RB_FI=1, read once a process)
  __weak S2ArmEngineBridgePlugin *weakSelf = self;
  BOOL frameInterpolation = dlsym(RTLD_DEFAULT, S2A_RB_GUEST_SET_FRAME_INTERP) != NULL;
  BOOL fluidPso = dlsym(RTLD_DEFAULT, S2A_RB_GUEST_SET_FLUID_PSO) != NULL;
  if (dlsym(RTLD_DEFAULT, S2A_RB_GUEST_SET_FPS_LIMIT) || frameInterpolation || fluidPso) {
    self.sessionMenu.applyNow = ^BOOL(NSString *setting, id value) { return [weakSelf applyLiveSetting:setting value:value]; };
  }
  const char *frameInterpolationAsked = getenv("S2A_RB_FI");
  // Engine patch 0856 (s2a_rb_guest_fg_status exported): safe live arming of Frame Generation even when started with S2A_RB_FI=0.
  BOOL frameInterpolationCanArmLive = dlsym(RTLD_DEFAULT, S2A_RB_GUEST_FG_STATUS) != NULL && !S2ArmFrameGenerationLegacy();
  self.sessionMenu.frameInterpolationLive = frameInterpolation && (frameInterpolationCanArmLive || (frameInterpolationAsked && strcmp(frameInterpolationAsked, "1") == 0));
  // The display rate applies at once only where the engine has its setter (an engine without it, or one whose export list hides it, takes it at the next start)
  self.sessionMenu.displayRateLive = dlsym(RTLD_DEFAULT, S2A_RB_GUEST_SET_DISPLAY_RATE) != NULL && !S2ArmFrameGenerationLegacy();
  // Whether it applies now: the engine's setter answers for the stored rate (taken or already in effect: 0; Metal 3, before the first frame, or not under
  // rb_fg.h: -1). A stored rate the engine had refused earlier in the session is thereby taken once it can be
  if (self.sessionMenu.displayRateLive) {
    self.sessionMenu.displayRateNow = ^BOOL(void) {
      S2ArmEngineBridgePlugin *bridge = weakSelf;
      s2a_rb_guest_set_display_rate_fn setRate = (s2a_rb_guest_set_display_rate_fn)dlsym(RTLD_DEFAULT, S2A_RB_GUEST_SET_DISPLAY_RATE);
      if (!bridge || !setRate) return NO;
      NSString *stored = S2ArmSettingsDisplayRate(bridge.sessionMenu.gameId);
      return setRate([stored isEqualToString:@"60"] ? 1 : [stored isEqualToString:@"120"] ? 2 : 0) == 0;
    };
  }
  self.displayRateChangedLive = NO;
  if (dlsym(RTLD_DEFAULT, S2A_RB_GUEST_FG_STATUS) != NULL) {
    self.sessionMenu.frameGenerationStatus = ^NSDictionary<NSString *, id> *_Nullable(void) {
      s2a_rb_guest_fg_status_fn getStatus = (s2a_rb_guest_fg_status_fn)dlsym(RTLD_DEFAULT, S2A_RB_GUEST_FG_STATUS);
      if (!getStatus) return nil;
      char buf[1024] = {0};
      if (getStatus(buf, sizeof buf) != 0) return nil;
      NSData *data = [NSData dataWithBytes:buf length:strnlen(buf, sizeof buf)];
      id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
      return [parsed isKindOfClass:NSDictionary.class] ? parsed : nil;
    };
  }
  [self.sessionMenu attach];
  s2arm_journal("menu", "attached", NULL);
  [self watchGameView:stop];
}

// Patch 0078 (engine): the limit changed during play. YES when the engine took it (from its next frame on).
// Patch 0345 / 0421 / 0856 (engine): frame generation (classic / adaptive all-games) switched during play.
// Patch 0419 (engine): fluid vs strict pipeline compilation switched during play.
- (BOOL)applyLiveSetting:(NSString *)setting value:(id)value {
  // Frame generation for every game (engine rb_fg.h): on = mode 2 (the engine follows the measured rate of every game), off = 0. Under the engine's kill
  // switch S2A_RB_FG=0 (the rules of 0345 / 0421) on is the legacy mode the player chose (adaptive = 2 only with the legacy "all games" key, else 1)
  if ([setting isEqualToString:@"frameGeneration"]) {
    if (![value isKindOfClass:NSNumber.class]) return NO;
    s2a_rb_guest_set_frame_interp_fn interp =
        (s2a_rb_guest_set_frame_interp_fn)dlsym(RTLD_DEFAULT, S2A_RB_GUEST_SET_FRAME_INTERP);
    if (!interp) return NO;
    int on = [value boolValue] ? (S2ArmFrameGenerationLegacy() ? (S2ArmSettingsFrameInterpolationAll(self.sessionMenu.gameId) ? 2 : 1) : 2) : 0;
    int answer = interp(on);
    if (answer == 0) {
      [self liveSettingTaken:setting value:@([value boolValue])];
      if (on > 0 && self.sessionMenu && self.displayRateChangedLive && !S2ArmFrameGenerationLegacy()) {
        (void)[self applyLiveSetting:@"displayRate" value:S2ArmSettingsDisplayRate(self.sessionMenu.gameId)];
      }
    }
    if (answer == -2) self.sessionMenu.frameInterpolationUnavailable = YES;
    s2arm_journal("frameGeneration", answer == 0 ? "now" : answer == -2 ? "unavailable" : "nextStart", "\"on\":%d,\"rc\":%d",
                  [value boolValue] ? 1 : 0, answer);
    return answer == 0;
  }
  if ([setting isEqualToString:@"displayRate"]) {
    if (![value isKindOfClass:NSString.class] || ![S2ArmSettingsValues(@"displayRate") containsObject:value]) return NO;
    if (self.sessionMenu) self.displayRateChangedLive = YES;
    s2a_rb_guest_set_display_rate_fn setRate =
        (s2a_rb_guest_set_display_rate_fn)dlsym(RTLD_DEFAULT, S2A_RB_GUEST_SET_DISPLAY_RATE);
    if (!setRate) return NO;   // an engine before it: S2A_RB_DISPLAY_RATE at the next start
    int mode = [value isEqualToString:@"60"] ? 1 : [value isEqualToString:@"120"] ? 2 : 0;
    int rc = setRate(mode);
    if (rc == 0) [self liveSettingTaken:setting value:value];
    s2arm_journal("displayRate", rc == 0 ? "now" : "nextStart", "\"mode\":%d,\"rc\":%d", mode, rc);
    return rc == 0;
  }
  if ([setting isEqualToString:@"frameInterpolation"] || [setting isEqualToString:@"frameInterpolationAll"]) {   // legacy keys (older menus)
    if (![value isKindOfClass:NSNumber.class]) return NO;
    s2a_rb_guest_set_frame_interp_fn interp =
        (s2a_rb_guest_set_frame_interp_fn)dlsym(RTLD_DEFAULT, S2A_RB_GUEST_SET_FRAME_INTERP);
    if (!interp) return NO;   // an engine before patch 0345
    BOOL isAll = [setting isEqualToString:@"frameInterpolationAll"];
    BOOL on = isAll ? S2ArmSettingsFrameInterpolation(self.runningGameId) : [value boolValue];
    BOOL all = isAll ? [value boolValue] : S2ArmSettingsFrameInterpolationAll(self.runningGameId);
    int mode = on ? (all ? 2 : 1) : 0;
    int answer = interp(mode);
    if (answer == 0) [self liveSettingTaken:setting value:@([value boolValue])];
    if (answer == -2) self.sessionMenu.frameInterpolationUnavailable = YES;
    s2arm_journal("frameInterpolation", answer == 0 ? "now" : answer == -2 ? "unavailable" : "nextStart",
                  "\"mode\":%d,\"rc\":%d", mode, answer);
    return answer == 0;
  }
  if ([setting isEqualToString:@"pipelineMode"]) {
    if (![value isKindOfClass:NSString.class] || ![S2ArmSettingsValues(@"pipelineMode") containsObject:value]) return NO;
    s2a_rb_guest_set_fluid_pso_fn setFluid = (s2a_rb_guest_set_fluid_pso_fn)dlsym(RTLD_DEFAULT, S2A_RB_GUEST_SET_FLUID_PSO);
    if (!setFluid) return NO;   // an engine before patch 0419
    BOOL fluid = [value isEqualToString:@"fluid"];
    int rc = setFluid(fluid ? 1 : 0);
    if (rc == 0) [self liveSettingTaken:setting value:value];
    s2arm_journal("pipelineMode", rc == 0 ? "now" : "nextStart", "\"fluid\":%s,\"rc\":%d", fluid ? "true" : "false", rc);
    return rc == 0;
  }
  if (![setting isEqualToString:@"frameRateLimit"] || ![value isKindOfClass:NSString.class]) return NO;
  if (![S2ArmSettingsValues(@"frameRateLimit") containsObject:value]) return NO;   // engine patch 0319: never 30
  s2a_rb_guest_set_fps_limit_fn set = (s2a_rb_guest_set_fps_limit_fn)dlsym(RTLD_DEFAULT, S2A_RB_GUEST_SET_FPS_LIMIT);
  if (!set) return NO;
  int fps = [(NSString *)value intValue];
  int rc = set(fps);
  if (rc == 0) [self liveSettingTaken:setting value:value];
  s2arm_journal("frameRate", rc == 0 ? "now" : "nextStart", "\"fps\":%d,\"rc\":%d", fps, rc);
  return rc == 0;
}

// A setting the engine took during play: the benchmark context names it, and a measurement in progress no longer compares.
- (void)liveSettingTaken:(NSString *)setting value:(id)value {
  NSMutableDictionary *context = [self.benchmarkContext mutableCopy] ?: [NSMutableDictionary dictionary];
  NSMutableDictionary *settings = [context[@"settings"] mutableCopy] ?: [NSMutableDictionary dictionary];
  settings[setting] = value;
  context[@"settings"] = settings;
  self.benchmarkContext = context;
  self.sessionMenu.benchmarkContext = context;
  s2a_rb_guest_benchmark_fn benchmark = (s2a_rb_guest_benchmark_fn)dlsym(RTLD_DEFAULT, S2A_RB_GUEST_BENCHMARK);
  if (benchmark) (void)benchmark(3, NULL, NULL, 0);
}

// The stored frame-rate choice (the game's profile, else the global one), for a parked game that resumes: the engine read S2A_FPS
// once, when this process first started a game.
- (void)applyStoredFrameRateLimit:(NSString *)gid {
  id value = S2ArmSettingsForGame(gid)[@"frameRateLimit"];
  if (value) (void)[self applyLiveSetting:@"frameRateLimit" value:value];
}

// The stored frame-generation choice (the game's profile, else the global one), for a parked game that resumes (patch 0345/0421): the
// engine read S2A_RB_FI once, at this process's first game start. A session started without it stays without it (-1); the menu
// learns of -2 at the player's choice.
- (void)applyStoredFrameInterpolation:(NSString *)gid {
  if (S2ArmFrameGenerationLegacy()) {   // the engine's kill switch S2A_RB_FG=0: the legacy key and mode, exactly as before
    id value = S2ArmSettingsForGame(gid)[@"frameInterpolation"];
    if (value) (void)[self applyLiveSetting:@"frameInterpolation" value:value];
    return;
  }
  (void)[self applyLiveSetting:@"frameGeneration" value:@(S2ArmSettingsFrameGeneration(gid))];
  (void)[self applyLiveSetting:@"displayRate" value:S2ArmSettingsDisplayRate(gid)];
}

// The stored pipeline compilation mode (patch 0419), for a parked game that resumes.
- (void)applyStoredPipelineMode:(NSString *)gid {
  id value = S2ArmSettingsForGame(gid)[@"pipelineMode"];
  if (value) (void)[self applyLiveSetting:@"pipelineMode" value:value];
}

#pragma mark - game view watch

// Main thread. Once a second while a game runs: the game view must stay presented. If it left the screen with no stop asked (IPA 771:
// the engine kept running behind RewindBox's launch dialog, which the player cannot close in a Switch 2 session), it is presented again at
// once on the visible window; if it cannot be for 5 checks running while RewindBox is in the foreground, the game is stopped properly
// (saves written, session_ended) and RewindBox goes back to its menu instead of staying stuck. Each case goes to the journal.
- (void)watchGameView:(s2a_rb_guest_stop_fn)stop {
  [self.viewWatch invalidate];
  self.viewStop = stop;
  self.viewLostTicks = 0;
  self.viewRestores = 0;
  self.viewStopAsked = NO;
  __weak S2ArmEngineBridgePlugin *weakSelf = self;
  self.viewWatch = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *timer) { [weakSelf checkGameView]; }];
  [NSRunLoop.mainRunLoop addTimer:self.viewWatch forMode:NSRunLoopCommonModes];
}

- (void)unwatchGameView {
  [self.viewWatch invalidate];
  self.viewWatch = nil;
}

// Class names of a presentation chain, root first (journal only: no title, no path).
static NSString *S2ArmChainNames(UIViewController *root) {
  NSMutableArray<NSString *> *names = [NSMutableArray array];
  for (UIViewController *c = root; c && names.count < 6; c = c.presentedViewController) [names addObject:NSStringFromClass(c.class)];
  return [names componentsJoinedByString:@">"];
}

- (void)checkGameView {
  UIViewController *vc = self.engineViewController;
  if (!vc || self.viewStopAsked) return;
  // What is on screen of the game: the view controller itself, or the engine's own screen over it (saves, settings: a full-screen
  // presentation takes the presenter's view out of the window), so the window is read from the top of its chain
  UIViewController *shown = vc;
  while (shown.presentedViewController) shown = shown.presentedViewController;
  if (vc.isBeingPresented || vc.isBeingDismissed || shown.isBeingPresented || shown.isBeingDismissed) return;   // look again at the next check
  UIWindow *window = shown.view.window ?: vc.view.window;
  if (vc.presentingViewController && window && !window.isHidden) {
    self.viewLostTicks = 0;
    [self.sessionMenu applyOverlay];
    return;
  }
  // Only the foreground can show it again (in the background the view stays where it is until the app comes back)
  if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
  UIViewController *presenter = vc.presentingViewController ? nil : S2ArmTopViewController();
  if (self.viewLostTicks == 0) {
    s2arm_journal("gameView", "lost", "\"presenting\":%d,\"window\":%d,\"windowHidden\":%d,\"top\":\"%s\",\"restores\":%lu",
                  vc.presentingViewController != nil, window != nil, window ? (int)window.isHidden : -1,
                  S2ArmChainNames(presenter.view.window.rootViewController).UTF8String, (unsigned long)self.viewRestores);
  }
  if (vc.presentingViewController) {
    // Still presented, but on a window that is hidden now (or in no window): take it back from there once, then present it again on the
    // visible window at a next check. Never more than that for a view that is still presented: the game is not stopped for it.
    if (window.isHidden && self.viewLostTicks == 0) [vc.presentingViewController dismissViewControllerAnimated:NO completion:nil];
    self.viewLostTicks = 1;
    return;
  }
  if (presenter.isBeingPresented || presenter.isBeingDismissed) return;   // its transition ends first: next check
  if (presenter && presenter != vc) {
    self.viewRestores++;
    self.viewLostTicks = 0;
    NSUInteger restores = self.viewRestores;
    NSString *on = NSStringFromClass(presenter.class);
    vc.modalPresentationStyle = UIModalPresentationFullScreen;
    [presenter presentViewController:vc animated:NO completion:^{
      s2arm_journal("gameView", "restored", "\"on\":\"%s\",\"restores\":%lu", on.UTF8String, (unsigned long)restores);
    }];
    return;
  }
  // Not presented and nowhere to present it for 5 checks running in the foreground: stop the game properly rather than leave the player stuck
  if (++self.viewLostTicks < 5) return;
  self.viewStopAsked = YES;
  s2arm_journal("gameView", "stopping", "\"restores\":%lu", (unsigned long)self.viewRestores);
  if (self.viewStop) self.viewStop("rewindbox-view-lost");   // session_ended follows: the dialog closes, the menu is back
}

// Main thread: the session is over (Quit from either menu, or an engine stop): remove the menu and the game view.
- (void)closeSessionViewWithCompletion:(dispatch_block_t)completion {
  [self.graphicsMonitor invalidate]; self.graphicsMonitor = nil;
  [self.graphicsOverlay removeFromSuperview]; self.graphicsOverlay = nil;
  [self unwatchGameView];
  [self.sessionMenu detach];
  self.sessionMenu = nil;
  UIViewController *vc = self.engineViewController;
  self.engineViewController = nil;
  if (vc.presentingViewController) {
    [vc.presentingViewController dismissViewControllerAnimated:NO completion:completion];
  } else {
    completion();
  }
}

#pragma mark - engine callbacks

// Patch 0010: Quit parked the session. The game view closes as for an end; the same game can resume in this process.
static void s2arm_session_parked(const char *reason, void *context) {
  S2ArmEngineBridgePlugin *self = (__bridge S2ArmEngineBridgePlugin *)context;
  s2arm_journal("sessionParked", "passed", NULL);
  NSString *why = reason ? @(reason) : @"";
  dispatch_async(dispatch_get_main_queue(), ^{
    NSString *gid = self.runningGameId;
    [self closeSessionViewWithCompletion:^{
      self.parkedGameId = gid;
      self.runningGameId = nil;
      NSString *saveFolder = self.saveFolder;
      self.saveFolder = nil;
      self.menuStrings = nil;
      if (saveFolder) dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ S2ArmLogSaveImport(saveFolder); });
      S2ArmPreparationGameRunning(NO);
      S2ArmRelieveHostMemory("after_park");
      S2ArmJournalSessionMemory("gameView", "closed", gid, self.graphicsSession, YES);
      dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ S2ArmExportRunningEngineLog(gid); });
      [self.channel invokeMethod:@"sessionEnded" arguments:@{@"code" : @(S2A_RB_ENDED_NORMAL), @"reason" : why, @"parked" : @YES}];
    }];
  });
}

static void s2arm_session_ended(int code, const char *reason, void *context) {
  S2ArmEngineBridgePlugin *self = (__bridge S2ArmEngineBridgePlugin *)context;
  self.parkedGameId = nil;   // an end (or a failed resume) leaves nothing to resume
  s2arm_journal("sessionEnded", code == S2A_RB_ENDED_NORMAL ? "normal" : "failed", "\"code\":%d", code);
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ S2ArmExportEngineLogs(); });
  NSString *why = reason ? @(reason) : @"";
  dispatch_async(dispatch_get_main_queue(), ^{
    NSString *gid = self.runningGameId;
    [self closeSessionViewWithCompletion:^{
      self.runningGameId = nil;
      NSString *saveFolder = self.saveFolder;
      self.saveFolder = nil;
      self.menuStrings = nil;
      if (saveFolder) dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ S2ArmLogSaveImport(saveFolder); });
      S2ArmPreparationGameRunning(NO);
      S2ArmRelieveHostMemory("after_end");
      S2ArmJournalSessionMemory("gameView", "closed", gid, self.graphicsSession, NO);
      [self.channel invokeMethod:@"sessionEnded" arguments:@{@"code" : @(code), @"reason" : why}];
    }];
  });
}

// Whether `path` is `root` or inside it, after resolving symbolic links.
static BOOL S2ArmPathInside(NSString *path, NSString *root) {
  if (!path.isAbsolutePath || !root.length) return NO;
  NSString *resolved = path.stringByResolvingSymlinksInPath.stringByStandardizingPath;
  NSString *base = root.stringByResolvingSymlinksInPath.stringByStandardizingPath;
  return [resolved isEqualToString:base] || [resolved hasPrefix:[base stringByAppendingString:@"/"]];
}

// The engine reads the game's save from S2A_SAVE_FOLDER when the game starts and writes it back there when the game ends
// (S2Arm services SaveFolder.cs; an explicit environment value wins over its default, <docs>/SaveData, which is private
// here). RewindBox gives it Documents/S2Arm/Saves/<game>, visible in the Files app. A save the engine already wrote to the
// old private folder is copied once into an empty new one (the old copy stays where it was). Without a valid folder, the engine keeps its default.
static void S2ArmPrepareSaveFolder(NSString *folder, NSString *docs) {
  NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
  if (!folder.length || !S2ArmPathInside(folder, documents)) {
    const char *saveFolderEnvironment = "S2A_SAVE_FOLDER";
    unsetenv(saveFolderEnvironment);
    s2arm_journal("saveFolder", "default", NULL);
    return;
  }
  NSFileManager *files = NSFileManager.defaultManager;
  [files createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
  NSString *old = [docs stringByAppendingPathComponent:@"SaveData"];
  NSArray<NSString *> *oldEntries = [files contentsOfDirectoryAtPath:old error:nil] ?: @[];
  NSArray<NSString *> *newEntries = [files contentsOfDirectoryAtPath:folder error:nil] ?: @[];
  NSPredicate *visible = [NSPredicate predicateWithFormat:@"NOT (SELF BEGINSWITH '.')"];
  if ([oldEntries filteredArrayUsingPredicate:visible].count && ![newEntries filteredArrayUsingPredicate:visible].count) {
    BOOL moved = YES;
    for (NSString *name in [oldEntries filteredArrayUsingPredicate:visible]) {
      moved = [files copyItemAtPath:[old stringByAppendingPathComponent:name] toPath:[folder stringByAppendingPathComponent:name]
                              error:nil] && moved;
    }
    s2arm_journal("saveFolder", moved ? "migrated" : "migrationIncomplete", NULL);
  }
  int environmentStatus = setenv("S2A_SAVE_FOLDER", folder.fileSystemRepresentation, 1);
  if (environmentStatus == 0) {
    BOOL pending = [files fileExistsAtPath:[folder stringByAppendingPathComponent:@".rewindbox-import-pending"]];
    s2arm_journal("saveFolder", "documents", "\"importPending\":%s", pending ? "true" : "false");
  } else {
    s2arm_journal("saveFolder", "failed", "\"errno\":%d", errno);
  }
}

// Log only the guest's result, without storage paths, profile identifiers or file names.
static void S2ArmLogSaveImport(NSString *folder) {
  if (!folder.length) return;
  NSString *path = [folder stringByAppendingPathComponent:@".rewindbox-import-result"];
  NSFileManager *files = NSFileManager.defaultManager;
  BOOL pending = [files fileExistsAtPath:[folder stringByAppendingPathComponent:@".rewindbox-import-pending"]];
  NSDictionary *attributes = [files attributesOfItemAtPath:path error:nil];
  NSString *reported = nil;
  if ([attributes.fileType isEqual:NSFileTypeRegular] && attributes.fileSize <= 64) {
    reported = [[NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil]
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  }
  if ([reported isEqualToString:@"applied"] && !pending) {
    s2arm_journal("saveImport", "applied", NULL);
  } else if (pending) {
    NSArray *reasons = @[@"unrecognized", @"ambiguousProfile", @"profileUnavailable", @"mountFailed", @"writeFailed"];
    BOOL failed = reported && [reasons containsObject:reported];
    s2arm_journal("saveImport", failed ? "failed" : "pending", "\"reason\":\"%s\"", failed ? reported.UTF8String : "unconfirmed");
  }
}

// The view controller the game is presented on: the top of the visible, normal-level window of the foreground application scene (the key
// window first). A transparent window above it (RewindBox's achievement text host, NeoPlay's overlay) or a hidden one never hosts the game:
// the game would leave the screen with that window. With no such window, the key window as before.
static UIViewController *S2ArmTopViewControllerForState(UISceneActivationState state, BOOL allowFallbackKeyWindow) {
  NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
  for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
    if (scene.activationState != state || ![scene isKindOfClass:UIWindowScene.class]) continue;
    if (![scene.session.role isEqualToString:UIWindowSceneSessionRoleApplication]) continue;
    for (UIWindow *window in ((UIWindowScene *)scene).windows) {
      if (window.isHidden || window.alpha <= 0 || window.windowLevel != UIWindowLevelNormal || !window.rootViewController) continue;
      if (window.isKeyWindow) [windows insertObject:window atIndex:0];
      else [windows addObject:window];
    }
  }
  UIViewController *top = windows.firstObject.rootViewController;
  if (!top && allowFallbackKeyWindow) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
      if (scene.activationState != state || ![scene isKindOfClass:UIWindowScene.class]) continue;
      for (UIWindow *window in ((UIWindowScene *)scene).windows) {
        if (window.isKeyWindow) top = window.rootViewController;
      }
    }
  }
  while (top.presentedViewController) top = top.presentedViewController;
  return top;
}

static UIViewController *S2ArmTopViewController(void) {
  // Prefer ForegroundActive; fall back to a visible normal-level ForegroundInactive app window during the brief JIT-helper return transition.
  return S2ArmTopViewControllerForState(UISceneActivationStateForegroundActive, YES)
      ?: S2ArmTopViewControllerForState(UISceneActivationStateForegroundInactive, NO);
}

// Main thread: wait briefly for a settled (not presenting/dismissing) foreground presenter before calling presentViewController:
// so UIKit never drops the completion block and deadlocks the launch/resume semaphore during scene/modal transitions.
- (void)waitForPresenterWithAttemptsLeft:(int)attempts ready:(void (^)(UIViewController *_Nullable presenter))ready {
  UIViewController *presenter = S2ArmTopViewController();
  if (presenter && !presenter.isBeingPresented && !presenter.isBeingDismissed) {
    ready(presenter);
    return;
  }
  if (attempts <= 0) {
    ready(nil);
    return;
  }
  __weak S2ArmEngineBridgePlugin *weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(150 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
    S2ArmEngineBridgePlugin *strongSelf = weakSelf;
    if (!strongSelf) { ready(nil); return; }
    [strongSelf waitForPresenterWithAttemptsLeft:attempts - 1 ready:ready];
  });
}

@end
