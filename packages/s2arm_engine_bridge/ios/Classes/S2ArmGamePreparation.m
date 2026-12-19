// See S2ArmGamePreparation.h. Runs native/s2arm/prepare's chain (S2ArmPrepareABI.h) into Library/S2Arm/<gid>.
#import "S2ArmGamePreparation.h"
#import "S2ArmGraphicsGeneration.h"
#import "S2ArmGuestABI.h"
#import "S2ArmPrepareABI.h"
#import "S2ArmLaunchJournal.h"
#import "S2ArmCodePages.h"   // s2arm_code_now_ns

#import <CommonCrypto/CommonDigest.h>
#import <fts.h>
#import <mach/mach.h>
#import <os/proc.h>
#import <pthread.h>
#import <stdatomic.h>
#import <stdio.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

NSString *const S2ArmErrorNotExportFolder = @"notExportFolder";
NSString *const S2ArmErrorExportInvalid = @"exportInvalid";
NSString *const S2ArmErrorGameUnsupported = @"gameUnsupported";
NSString *const S2ArmErrorRewriterFailed = @"rewriterFailed";
NSString *const S2ArmErrorIo = @"storageError";
NSString *const S2ArmErrorCancelled = @"cancelled";
NSString *const S2ArmErrorInsufficientSpace = @"insufficientSpace";
NSString *const S2ArmErrorSystemDataMissing = @"systemDataMissing";
NSString *const S2ArmErrorEngineChainMissing = @"engineChainMissing";
NSString *const S2ArmErrorPrepareFailed = @"prepareFailed";
NSString *const S2ArmErrorGameIdMismatch = @"gameIdMismatch";
NSString *const S2ArmErrorInvalidArguments = @"invalidArguments";

static NSString *S2ArmAppSupport(void) {
  // Library/Application Support is excluded from iCloud/iTunes backup differently from Documents; Library itself is private.
  NSArray *paths = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES);
  return paths.firstObject ?: NSTemporaryDirectory();
}

NSString *S2ArmLibraryRoot(void) {
  NSString *root = [S2ArmAppSupport() stringByAppendingPathComponent:@"S2Arm"];
  NSFileManager *files = NSFileManager.defaultManager;
  if (![files fileExistsAtPath:root]) {
    [files createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:nil];
    NSURL *url = [NSURL fileURLWithPath:root];
    [url setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
  }
  return root;
}

NSString *S2ArmGameDirectory(NSString *gid) {
  return [S2ArmLibraryRoot() stringByAppendingPathComponent:gid];
}

NSString *_Nullable S2ArmShippedDirectChain(void) {
  // Written beside the framework by the engine producer (guest.mk): the chain version the direct skeleton must carry.
  NSString *dir = NSBundle.mainBundle.privateFrameworksPath;
  if (dir.length == 0) return nil;
  NSString *path = [dir stringByAppendingPathComponent:@"S2ArmEngine.framework/S2ArmDirectChain.txt"];
  NSString *text = [[NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil]
      stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  return (text.length >= 1 && text.length <= 12) ? text : nil;
}

NSString *_Nullable S2ArmShippedSystemData(void) {
  // The delivery ships the whole system data tree as <app>/S2ArmSystemData (systemdata/, licenses/, SOURCES.tsv,
  // SHA256SUMS: docs/s2arm-engine-bridge.md). The engine reads a resource pack's systemdata/ folder (fonts/,
  // 010000000000080E/, <id>/), so that subfolder is the one linked into each game's pack.
  NSString *path = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"S2ArmSystemData/systemdata"];
  BOOL directory = NO;
  return [NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&directory] && directory ? path : nil;
}

NSDictionary *S2ArmDetectExport(NSString *folder) {
  if (folder.length == 0 || !folder.isAbsolutePath) {
    return @{@"success" : @NO, @"code" : S2ArmErrorInvalidArguments};
  }
  char dump[4096] = "";
  uint64_t programId = 0;
  char error[512] = "";
  int rc = rb_s2arm_ns2_detect(folder.fileSystemRepresentation, dump, sizeof dump, &programId, error, sizeof error);
  if (rc != RB_S2ARM_NS2_OK) {
    return @{@"success" : @NO, @"code" : S2ArmErrorNotExportFolder, @"diagnostic" : @(error)};
  }
  return @{
    @"success" : @YES,
    @"exportDir" : [NSString stringWithUTF8String:dump],
    @"programId" : [NSString stringWithFormat:@"%016llx", (unsigned long long)programId],
    @"gid" : [NSString stringWithFormat:@"%016llX", (unsigned long long)programId],
  };
}

// NACP (0x4000 bytes): ApplicationTitle[16] of 0x300 (name[0x200] + publisher[0x100]); DisplayVersion UTF-8 at 0x3060 (0x10).
static NSString *_Nullable nacpString(const uint8_t *nacp, int entry, int offset, int length) {
  const uint8_t *field = nacp + (size_t)entry * 0x300 + offset;
  int end = 0;
  while (end < length && field[end]) end++;
  if (end == 0) return nil;
  return [[NSString alloc] initWithBytes:field length:end encoding:NSUTF8StringEncoding];
}

static int localeLanguageIndex(NSString *localePref) {
  NSString *code = [[localePref ?: @"" componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"-_"]] firstObject].lowercaseString;
  NSString *region = @"";
  NSArray *parts = [localePref componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"-_"]];
  if (parts.count > 1) region = [parts.lastObject uppercaseString];
  NSDictionary *map = @{@"en" : @0, @"ja" : @2, @"fr" : @3, @"de" : @4, @"es" : @6, @"it" : @7, @"nl" : @8, @"pt" : @10, @"ru" : @11, @"ko" : @12};
  if ([code isEqualToString:@"zh"]) return ([region isEqualToString:@"TW"] || [region isEqualToString:@"HK"] || [region isEqualToString:@"MO"]) ? 13 : 14;
  NSNumber *index = map[code ?: @""];
  return index ? index.intValue : -1;
}

static NSString *_Nullable findControlNacp(NSString *root, NSString **iconOut, int depth) {
  if (depth > 3) return nil;
  NSFileManager *files = NSFileManager.defaultManager;
  NSString *control = [root stringByAppendingPathComponent:@"control.nacp"];
  if ([files fileExistsAtPath:control]) {
    NSString *icon = [root stringByAppendingPathComponent:@"icon.jpg"];
    if (iconOut && [files fileExistsAtPath:icon]) *iconOut = icon;
    return control;
  }
  for (NSString *name in [[files contentsOfDirectoryAtPath:root error:nil] sortedArrayUsingSelector:@selector(compare:)]) {
    if ([name isEqualToString:@"exefs"] || [name isEqualToString:@"romfs"]) continue;
    NSString *child = [root stringByAppendingPathComponent:name];
    BOOL directory = NO;
    if ([files fileExistsAtPath:child isDirectory:&directory] && directory) {
      NSString *found = findControlNacp(child, iconOut, depth + 1);
      if (found) return found;
    }
  }
  return nil;
}

NSDictionary *S2ArmGameInfo(NSString *folder, NSString *localePref) {
  NSDictionary *detected = S2ArmDetectExport(folder);
  if (![detected[@"success"] boolValue]) return detected;
  NSString *exportDir = detected[@"exportDir"];
  NSMutableDictionary *info = [@{
    @"success" : @YES,
    @"titleId" : detected[@"programId"],
    @"gid" : detected[@"gid"],
  } mutableCopy];
  NSString *icon = nil;
  NSString *control = findControlNacp(exportDir, &icon, 0);
  NSData *nacp = control ? [NSData dataWithContentsOfFile:control] : nil;
  if (nacp.length >= 0x4000) {
    const uint8_t *bytes = nacp.bytes;
    int preferred = localeLanguageIndex(localePref);
    NSString *title = preferred >= 0 ? nacpString(bytes, preferred, 0, 0x200) : nil;
    NSString *publisher = preferred >= 0 ? nacpString(bytes, preferred, 0x200, 0x100) : nil;
    for (int entry = 0; entry < 16 && title.length == 0; entry++) {
      title = nacpString(bytes, entry, 0, 0x200);
      publisher = nacpString(bytes, entry, 0x200, 0x100);
    }
    const uint8_t *dv = bytes + 0x3060;
    int dvLen = 0;
    while (dvLen < 0x10 && dv[dvLen]) dvLen++;
    if (title.length) info[@"title"] = title;
    if (publisher.length) info[@"publisher"] = publisher;
    if (dvLen) info[@"displayVersion"] = [[NSString alloc] initWithBytes:dv length:dvLen encoding:NSUTF8StringEncoding] ?: @"";
  }
  if (icon.length) info[@"iconPath"] = icon;
  return info;
}

// The steps of a preparation, as reported to Dart: unpack, code, caps, direct, module, pack, then done.
static const NSInteger kPrepareSteps = 6;

// Memory, in MB: the process footprint (what iOS counts to end an app for memory) and what iOS still allows it. The
// rewriter was written for a computer; on the phone an app over its limit is ended with no message, so the journal
// (fsynced per line) records the climb before it.
static unsigned long long prep_footprint_mb(void) {
  task_vm_info_data_t info;
  mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
  if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return 0;
  return info.phys_footprint >> 20;
}

static unsigned long long prep_available_mb(void) {
  return (unsigned long long)os_proc_available_memory() >> 20;
}

// The code stage runs on its own thread with a 16 MB stack. The rewriter was validated as a command-line tool, on a main
// thread (8 MB); a GCD worker has 512 KB, and its spin-region walk recurses up to 129 nodes deep with a frame of over
// 4.2 KB (a 256-entry Delta array), over 540 KB.
enum { kCodeStackBytes = 16u << 20, kMemoryStepMB = 256 };

typedef struct {
  const rb_s2arm_code_request *request;
  char *error;
  size_t errorSize;
  int result;
} prep_code_call;

static void *prep_code_thread(void *argument) {
  prep_code_call *call = argument;
  pthread_setname_np("RewindBox S2Arm code stage");
  call->result = rb_s2arm_prepare_code(call->request, call->error, call->errorSize);
  return NULL;
}

static int prep_code_with_stack(const rb_s2arm_code_request *request, char *error, size_t errorSize) {
  prep_code_call call = {request, error, errorSize, RB_S2ARM_PREPARE_IO};
  pthread_attr_t attributes;
  pthread_t thread;
  int created = pthread_attr_init(&attributes);
  if (!created) {
    created = pthread_attr_setstacksize(&attributes, kCodeStackBytes);
    if (!created) created = pthread_create(&thread, &attributes, prep_code_thread, &call);
    pthread_attr_destroy(&attributes);
  }
  if (created) {   // no thread: the same call on this one, as before
    s2arm_journal("prepare", "codeThread", "\"created\":false,\"errno\":%d", created);
    return rb_s2arm_prepare_code(request, error, errorSize);
  }
  pthread_join(thread, NULL);
  return call.result;
}

@implementation S2ArmGamePreparation {
  _Atomic int _cancelled;
  // The last footprint journaled during the code stage (MB): a memory line each time it grows by kMemoryStepMB.
  unsigned long long _memoryNotedMB;
  // Progress throttle (the work queue only): the last step, part and fraction sent, and when.
  NSString *_lastStep;
  NSString *_lastDetail;
  double _lastFraction;
  uint64_t _lastEmitNs;
  // The code stage's phases, journaled with their durations so that the bar's shares can follow measured costs.
  NSString *_phasePart;
  NSString *_phaseName;
  uint64_t _phaseStartNs;
  unsigned long long _phaseDone, _phaseTotal;
  // The resource pack stage: its start, when its first progress came (the walk and the links done) and the last total.
  uint64_t _packStartNs, _packFirstNs;
  unsigned long long _packTotal;
  // The unpack stage's start, for the timing of ns2_dump's information lines.
  uint64_t _unpackStartNs;
  // The previous preparation's root, moved aside by this one, and the game folder whose .discarded-* entries are deleted in
  // the background once it has ended.
  NSString *_discarded;
  NSString *_cleanupDir;
}

- (void)cancel {
  atomic_store(&_cancelled, 1);
}

static int prep_cancelled(void *context) {
  S2ArmGamePreparation *self = (__bridge S2ArmGamePreparation *)context;
  return atomic_load(&self->_cancelled) ? 1 : 0;
}

- (void)emit:(NSString *)step index:(NSInteger)index count:(NSInteger)count fraction:(double)fraction {
  [self emit:step index:index count:count fraction:fraction detail:nil work:nil];
}

- (void)emit:(NSString *)step index:(NSInteger)index count:(NSInteger)count fraction:(double)fraction detail:(NSString *_Nullable)detail {
  [self emit:step index:index count:count fraction:fraction detail:detail work:nil];
}

// Sends progress when the step or its part changes, at the end of a step, or after 1 % or 250 ms: the pack stage reports
// bytes far more often than the method channel needs.
- (void)emit:(NSString *)step
       index:(NSInteger)index
       count:(NSInteger)count
    fraction:(double)fraction
      detail:(NSString *_Nullable)detail
        work:(NSDictionary *_Nullable)work {
  if (!self.progress) return;
  uint64_t now = s2arm_code_now_ns();
  BOOL sameStep = [_lastStep isEqualToString:step] && ((_lastDetail == nil && detail == nil) || [_lastDetail isEqualToString:detail]);
  if (sameStep && fraction < 1 && fraction - _lastFraction < 0.01 && now - _lastEmitNs < 250000000ull) return;
  _lastStep = step;
  _lastDetail = detail;
  _lastFraction = fraction;
  _lastEmitNs = now;
  self.progress(step, index, count, fraction, detail, work);
}

// The code stage's steps (addr_need, nro, each module, tables). The bar itself comes from prep_code_work: this one
// only marks the step in the journal, so that two fractions of different meaning never alternate on screen.
static void prep_code_progress(void *context, const char *step, int index, int count) {
  (void)context;
  s2arm_journal("prepare", "codeStep", "\"step\":\"%s\",\"index\":%d,\"count\":%d", step ? step : "", index, count);
}

// Journals the duration of each phase of each part when the next one begins (rewriter passes included).
- (void)notePhase:(NSString *)phase part:(NSString *)part done:(unsigned long long)done total:(unsigned long long)total {
  uint64_t now = s2arm_code_now_ns();
  if ([_phasePart isEqualToString:part] && [_phaseName isEqualToString:phase]) {
    _phaseDone = done;
    _phaseTotal = total;
    return;
  }
  if (_phaseName.length && ![_phaseName isEqualToString:@"start"])
    s2arm_journal("prepare", "codePhase",
                  "\"part\":\"%s\",\"phase\":\"%s\",\"ms\":%llu,\"done\":%llu,\"total\":%llu,\"footprintMB\":%llu,\"availableMB\":%llu",
                  _phasePart.UTF8String, _phaseName.UTF8String, (unsigned long long)((now - _phaseStartNs) / 1000000ull),
                  _phaseDone, _phaseTotal, prep_footprint_mb(), prep_available_mb());
  // The phase that begins, with the memory at its start: if iOS ends the app inside it, this is the journal's last line.
  s2arm_journal("prepare", "codePhaseBegin", "\"part\":\"%s\",\"phase\":\"%s\",\"footprintMB\":%llu,\"availableMB\":%llu",
                part.UTF8String, phase.UTF8String, prep_footprint_mb(), prep_available_mb());
  _phasePart = part;
  _phaseName = phase;
  _phaseStartNs = now;
  _phaseDone = done;
  _phaseTotal = total;
}

// The code stage's progress bar (rb_s2arm_code_request.work): IPA 728 showed "code · 0%" for minutes on Mario Kart World,
// since nothing reported inside the code stage. Now every pass of the rewriter moves the bar, with its own counts.
static void prep_code_work(void *context, const char *part, const char *phase, int attempt, unsigned long long done,
                           unsigned long long total, double fraction) {
  S2ArmGamePreparation *self = (__bridge S2ArmGamePreparation *)context;
  NSString *partName = part ? @(part) : @"";
  NSString *phaseName = phase ? @(phase) : @"";
  [self notePhase:phaseName part:partName done:done total:total];
  unsigned long long footprint = prep_footprint_mb();   // called at most every 100 ms (the library's throttle)
  if (footprint >= self->_memoryNotedMB + kMemoryStepMB) {
    self->_memoryNotedMB = footprint;
    s2arm_journal("prepare", "codeMemory", "\"part\":\"%s\",\"phase\":\"%s\",\"done\":%llu,\"total\":%llu,\"footprintMB\":%llu,\"availableMB\":%llu",
                  partName.UTF8String, phaseName.UTF8String, done, total, footprint, prep_available_mb());
  }
  [self emit:@"code"
         index:1
         count:kPrepareSteps
      fraction:fraction
        detail:partName
          work:@{@"phase" : phaseName, @"attempt" : @(attempt), @"done" : @(done), @"total" : @(total)}];
}

// The resource pack stage, by bytes. Its first call marks the end of the walk and the links (journaled with the bytes
// still to read); the stage's end is journaled by run with the hashing time.
static void prep_pack_progress(void *context, uint64_t done, uint64_t total) {
  S2ArmGamePreparation *self = (__bridge S2ArmGamePreparation *)context;
  if (!self->_packFirstNs) {
    self->_packFirstNs = s2arm_code_now_ns();
    s2arm_journal("prepare", "packWalk", "\"ms\":%llu,\"totalBytes\":%llu",
                  (unsigned long long)((self->_packFirstNs - self->_packStartNs) / 1000000ull), (unsigned long long)total);
  }
  self->_packTotal = total;
  [self emit:@"pack" index:5 count:kPrepareSteps fraction:(total ? (double)done / (double)total : 0) detail:nil];
}

// ns2_dump's information lines, reduced to counts and fixed words for the journal (which never holds a path or a title): how
// the RomFS is laid out (a delta update is one link per file) and how many files it has, with the time since the unpack
// began. The lines are the library's own wording (native/s2arm/prepare/s2arm_ns2_dump.c).
static void prep_unpack_note(void *context, const char *line) {
  S2ArmGamePreparation *self = (__bridge S2ArmGamePreparation *)context;
  if (!line) return;
  unsigned long long ms = (s2arm_code_now_ns() - self->_unpackStartNs) / 1000000ull;
  size_t base = 0, update = 0, files = 0, updates = 0;
  if (sscanf(line, "romfs: base %zu + update %zu overlaid", &base, &update) == 2) {
    s2arm_journal("prepare", "unpackLayout", "\"layout\":\"overlay\",\"base\":%zu,\"update\":%zu,\"ms\":%llu", base, update, ms);
    return;
  }
  if (sscanf(line, "%zu updates, using the newest", &updates) == 1) {
    s2arm_journal("prepare", "unpackUpdates", "\"updates\":%zu,\"ms\":%llu", updates, ms);
    return;
  }
  const char *romfs = strstr(line, "; romfs ");
  if (!strncmp(line, "Switch 2 export -> ", 19) && romfs && sscanf(romfs, "; romfs %zu files (", &files) == 1) {
    const char *open = strchr(romfs, '(');
    const char *source = open && !strncmp(open, "(update only)", 13) ? "update" : open && !strncmp(open, "(base + update)", 15) ? "overlay" : "base";
    s2arm_journal("prepare", "unpackDone", "\"files\":%zu,\"source\":\"%s\",\"ms\":%llu", files, source, ms);
  }
}

// Removes what earlier preparations of this game moved aside (.discarded-*), at utility QoS. Called once a preparation has
// ended, never while one writes.
// It also waits while a game runs. In the IPA 765 test (Mario Kart World) the moved-aside root was still being deleted 90 s
// after the launch, in the first race: 0.34 core of kernel time in removefile, beside the engine's reads of the game's
// file-backed memory on the same volume. A launch or a resume pauses it (S2ArmPreparationGameRunning), at the next entry:
// each tree goes entry by entry; the session's end, its park or the next start of the app resumes it. The folders still
// to clean are kept on the serial cleanup queue, which alone touches them. A preparation running pauses it the same way.
// It ran at background QoS until IPA 778. With its disk work throttled, a root took 60 to 267 s, but the launch follows the
// preparation at once and the app was mostly reopened straight into a game: from 17 Nov 12:44 to 22:49 ten runs removed
// 116 315 entries, about half of one root, while four preparations moved four roots aside (205 660 RomFS links and about
// 150 MB of modules each). About three of them stayed on disk, and the next launch found 7901 MB free, under the 12288 MB
// the engine then wanted for the guest memory files (S2ArmSettings.m). With a game or a preparation pausing it anyway, the
// throttling only kept it from finishing in the moments it gets.
static atomic_int g_prepGameRunning, g_prepRunning;

static BOOL prep_cleanup_waits(void) { return atomic_load(&g_prepGameRunning) || atomic_load(&g_prepRunning); }

static dispatch_queue_t prep_cleanup_queue(void) {
  static dispatch_queue_t queue;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    queue = dispatch_queue_create("rewindbox.s2arm.discarded",
                                  dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
  });
  return queue;
}

// The game folders whose .discarded-* entries are still to delete. Only on prep_cleanup_queue.
static NSMutableSet<NSString *> *prep_pending_cleanup(void) {
  static NSMutableSet<NSString *> *pending;
  if (!pending) pending = [NSMutableSet set];
  return pending;
}

// Deletes one moved-aside tree without following links, children first. NO when a game or a preparation started meanwhile (the tree is
// left partly deleted; the next run finishes it) or when something in it could not be deleted.
static BOOL prep_remove_tree(const char *path, unsigned long *entries) {
  char *paths[] = {(char *)path, NULL};
  FTS *walk = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, NULL);
  if (!walk) return NO;
  BOOL whole = YES;
  for (FTSENT *entry; (entry = fts_read(walk));) {
    // Looked at on every entry (two atomic loads): checked every 256 entries, the IPA 771 test's deletion went on for 2.2 s into the
    // game's start, the 256 entries at background QoS taking that long beside the engine's boot reads (journal discardedPaused)
    ++*entries;
    if (prep_cleanup_waits()) {
      whole = NO;
      break;
    }
    if (entry->fts_info == FTS_D) continue;   // a directory goes after its entries (FTS_DP)
    if (entry->fts_info == FTS_DP || entry->fts_info == FTS_DNR) rmdir(entry->fts_accpath);
    else unlink(entry->fts_accpath);
  }
  fts_close(walk);
  return whole && access(path, F_OK) != 0;
}

// On prep_cleanup_queue: deletes the .discarded-* entries of the pending folders, unless a game or a preparation runs.
static void prep_cleanup_run(void) {
  if (prep_cleanup_waits()) return;
  NSFileManager *files = NSFileManager.defaultManager;
  for (NSString *gameDir in prep_pending_cleanup().allObjects) {
    uint64_t start = s2arm_code_now_ns();
    unsigned long removed = 0, entries = 0;
    BOOL paused = NO;
    for (NSString *name in [files contentsOfDirectoryAtPath:gameDir error:nil] ?: @[]) {
      if (![name hasPrefix:@".discarded-"]) continue;
      if (prep_remove_tree([gameDir stringByAppendingPathComponent:name].fileSystemRepresentation, &entries)) removed++;
      if (prep_cleanup_waits()) {
        paused = YES;
        break;
      }
    }
    if (removed || paused)
      s2arm_journal("prepare", paused ? "discardedPaused" : "discardedRemoved", "\"folders\":%lu,\"entries\":%lu,\"ms\":%llu", removed,
                    entries, (unsigned long long)((s2arm_code_now_ns() - start) / 1000000ull));
    if (paused) return;   // the rest waits for the session's end
    [prep_pending_cleanup() removeObject:gameDir];
  }
}

static void prep_remove_discarded(NSString *gameDir) {
  NSString *dir = [gameDir copy];
  dispatch_async(prep_cleanup_queue(), ^{
    [prep_pending_cleanup() addObject:dir];
    prep_cleanup_run();
  });
}

void S2ArmPreparationGameRunning(BOOL running) {
  atomic_store(&g_prepGameRunning, running ? 1 : 0);
  if (!running) dispatch_async(prep_cleanup_queue(), ^{ prep_cleanup_run(); });
}

static NSString *_Nullable S2ArmDocumentsRoot(void) {
  NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
  return documents.length ? [documents stringByAppendingPathComponent:@"S2Arm"] : nil;
}

static BOOL prep_path_inside(NSString *path, NSString *root) {
  if (!path.isAbsolutePath || !root.length) return NO;
  NSString *resolved = path.stringByResolvingSymlinksInPath.stringByStandardizingPath;
  NSString *base = root.stringByResolvingSymlinksInPath.stringByStandardizingPath;
  return [resolved isEqualToString:base] || [resolved hasPrefix:[base stringByAppendingString:@"/"]];
}

void S2ArmPreparationCleanupAtStart(void) {
  dispatch_async(prep_cleanup_queue(), ^{
    NSString *root = S2ArmLibraryRoot();
    [prep_pending_cleanup() addObject:root];
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:root error:nil] ?: @[]) {
      BOOL dir = NO;
      NSString *gameDir = [root stringByAppendingPathComponent:name];
      if ([NSFileManager.defaultManager fileExistsAtPath:gameDir isDirectory:&dir] && dir) [prep_pending_cleanup() addObject:gameDir];
    }
    NSString *docs = S2ArmDocumentsRoot();
    BOOL docsDir = NO;
    if (docs.length && [NSFileManager.defaultManager fileExistsAtPath:docs isDirectory:&docsDir] && docsDir) {
      [prep_pending_cleanup() addObject:docs];
    }
    prep_cleanup_run();
  });
}

void S2ArmPreparationPurgeDiscarded(NSArray<NSString *> *directories) {
  if (![directories isKindOfClass:NSArray.class] || directories.count == 0) return;
  NSString *libraryRoot = S2ArmLibraryRoot();
  NSString *docsRoot = S2ArmDocumentsRoot();
  NSMutableArray<NSString *> *accepted = [NSMutableArray array];
  for (id item in directories) {
    if (![item isKindOfClass:NSString.class]) continue;
    NSString *dir = item;
    if (prep_path_inside(dir, libraryRoot) || (docsRoot.length && prep_path_inside(dir, docsRoot))) {
      [accepted addObject:[dir copy]];
    }
  }
  if (accepted.count == 0) return;
  dispatch_async(prep_cleanup_queue(), ^{
    for (NSString *dir in accepted) [prep_pending_cleanup() addObject:dir];
    prep_cleanup_run();
  });
}

static NSString *sha256Hex(NSData *data) {
  unsigned char digest[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
  NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
  for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
  return hex;
}

// A content fingerprint stable across preparations of the same export: SHA-256 of unpack.tsv (name, version, update, DLC).
// It is this host's own hash (the game has no NSP/XCI for S2Arm to hash), so it only has to bind saves to this content.
static NSString *_Nullable contentIdentity(NSString *root) {
  NSData *data = [NSData dataWithContentsOfFile:[root stringByAppendingPathComponent:@"unpack.tsv"]];
  if (data.length == 0) return nil;
  return sha256Hex(data);
}

// What this file's steps leave on disk for a given export, as a number: part of every preparation's fingerprint. Raise it
// with any change here that makes a game prepared before the change unfit to be reused (another layout of root, module,
// images or pack, other arguments to the preparation library): games are then prepared again once. A change that leaves
// finished preparations valid keeps it. test/s2arm_prepare_identity_test.py holds the digest of runSteps and fails when
// runSteps changes without that digest being recorded again, so the question is asked each time.
static NSString *const kPreparedSteps = @"1";
// Explicit format version of S2ArmPrepare's on-disk CPU outputs (read from S2Arm-native-identity.json
// as `prepareFormatVersion`, falling back to this constant). Replaces hashing the binary ZIP SHA-256
// of S2ArmPrepare.xcframework.zip so CI artifact renewals never discard valid prepared games.
static NSString *const kPreparedFormatVersion = @"1";

static BOOL isLowerHex(id value, NSUInteger length) {
  if (![value isKindOfClass:NSString.class]) return NO;
  NSString *text = value;
  NSCharacterSet *other = [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"].invertedSet;
  return text.length == length && [text rangeOfCharacterFromSet:other].location == NSNotFound;
}

static BOOL isPositiveIntegerNumber(id value) {
  if (![value isKindOfClass:NSNumber.class]) return NO;
  if (CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) return NO;
  return ((NSNumber *)value).longLongValue > 0;
}

// The pinned pieces a preparation depends on, read from <app>/S2Arm-native-identity.json. The delivery writes that record
// once it has proved the embedded pieces are the pinned bytes (standard_delivery.py engine_identity; check_app.py reads it
// too): binaries confirms the pinned preparation archive was delivered, prepareFormatVersion versions the CPU output
// format independently of artifact renewals, and sourceIdentity gives the S2Arm commit the engine is built from.
// Without the record, or with one that lacks either value (a build outside the delivery), the build number is used, as
// before. *kind says which, for the journal; *engineRun is the engine's CI run (0: unknown), for the journal too.
static BOOL readPinnedPreparationRecord(NSString *_Nullable *_Nonnull libraryOut,
                                        NSString *_Nullable *_Nonnull commitOut,
                                        NSString *_Nullable *_Nonnull formatVersionOut,
                                        long long *engineRun) {
  NSData *data = [NSData dataWithContentsOfFile:[NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"S2Arm-native-identity.json"]];
  id record = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
  id binaries = [record isKindOfClass:NSDictionary.class] ? record[@"binaries"] : nil;
  id source = [record isKindOfClass:NSDictionary.class] ? record[@"sourceIdentity"] : nil;
  id library = [binaries isKindOfClass:NSDictionary.class] ? binaries[@"prepare/S2ArmPrepare.xcframework.zip"] : nil;
  id commit = [source isKindOfClass:NSDictionary.class] ? source[@"s2arm_commit"] : nil;
  id run = [source isKindOfClass:NSDictionary.class] ? source[@"run"] : nil;
  id format = [record isKindOfClass:NSDictionary.class] ? record[@"prepareFormatVersion"] : nil;
  if (engineRun) *engineRun = [run isKindOfClass:NSNumber.class] ? ((NSNumber *)run).longLongValue : 0;
  if (!isLowerHex(library, 64) || !isLowerHex(commit, 40)) return NO;
  if (libraryOut) *libraryOut = library;
  if (commitOut) *commitOut = commit;
  if (formatVersionOut) {
    *formatVersionOut = isPositiveIntegerNumber(format)
        ? [NSString stringWithFormat:@"%lld", ((NSNumber *)format).longLongValue]
        : kPreparedFormatVersion;
  }
  return YES;
}

static NSString *preparationCodeIdentity(const char **kind, long long *engineRun) {
  NSString *library = nil, *commit = nil, *formatVersion = nil;
  if (readPinnedPreparationRecord(&library, &commit, &formatVersion, engineRun)) {
    *kind = "pin";
    return [NSString stringWithFormat:@"prepare-format %@ steps %@ s2arm %@", formatVersion, kPreparedSteps, commit];
  }
  *kind = "build";
  return [NSString stringWithFormat:@"build %@", NSBundle.mainBundle.infoDictionary[@"CFBundleVersion"] ?: @"-"];
}

// What a finished preparation depends on, kept in <game>/prepared.json:
// - the pinned preparation library, this file's steps and the engine's S2Arm commit (preparationCodeIdentity);
// - the direct library chain and the system data list (the pack holds a copy of the system data);
// - the export as found: its folder, each top-level part (base, update, DLC) with its date, every ExeFS file by size and
//   date, and each RomFS root.
// An export under Documents travels with Library/S2Arm when iOS moves the app container. The pack's links to that
// export are relative. External exports keep their absolute identity.
static NSString *_Nullable managedExportPath(NSString *exportDir) {
  NSString *home = NSHomeDirectory().stringByResolvingSymlinksInPath;
  NSString *resolved = exportDir.stringByResolvingSymlinksInPath;
  NSString *prefix = [home stringByAppendingString:@"/Documents/S2Arm/Games/"];
  if (![resolved hasPrefix:prefix] || resolved.length == prefix.length) return nil;
  return [resolved substringFromIndex:home.length + 1];
}

static NSString *preparationExportSuffix(NSString *exportDir, NSString *systemData) {
  NSFileManager *files = NSFileManager.defaultManager;
  NSMutableString *text = [NSMutableString string];
  NSArray<NSString *> *parts = [[files contentsOfDirectoryAtPath:exportDir error:nil] sortedArrayUsingSelector:@selector(compare:)] ?: @[];
  BOOL wrappedBase = [files fileExistsAtPath:[exportDir stringByAppendingPathComponent:@"base/exefs/main.npdm"]];
  if (!wrappedBase) parts = [@[@"."] arrayByAddingObjectsFromArray:parts];
  for (NSString *part in parts) {
    BOOL flatBase = [part isEqualToString:@"."];
    if (!flatBase && [part hasPrefix:@"."]) continue;
    NSString *partPath = flatBase ? exportDir : [exportDir stringByAppendingPathComponent:part];
    [text appendFormat:@"part %@ %.0f\n", part, [[files attributesOfItemAtPath:partPath error:nil].fileModificationDate timeIntervalSince1970]];
    NSString *exefs = [partPath stringByAppendingPathComponent:@"exefs"];
    for (NSString *name in [[files contentsOfDirectoryAtPath:exefs error:nil] sortedArrayUsingSelector:@selector(compare:)]) {
      NSDictionary *file = [files attributesOfItemAtPath:[exefs stringByAppendingPathComponent:name] error:nil];
      [text appendFormat:@"exefs %@/%@ %llu %.0f\n", part, name, file.fileSize, [file.fileModificationDate timeIntervalSince1970]];
    }
    NSString *romfs = [partPath stringByAppendingPathComponent:@"romfs"];
    NSDictionary *romfsAttributes = [files attributesOfItemAtPath:romfs error:nil];
    if (romfsAttributes) {
      [text appendFormat:@"romfs %@ %.0f %lu\n", part, [romfsAttributes.fileModificationDate timeIntervalSince1970],
                         (unsigned long)[files contentsOfDirectoryAtPath:romfs error:nil].count];
    }
  }
  // The list of the system data tree. The shipped tree has it beside the systemdata/ folder the pack takes
  // (<app>/S2ArmSystemData/SHA256SUMS); a folder given by the caller may hold its own. It was looked for in the folder
  // only, where the shipped tree has none: the line was always "systemdata -", which the build number hid until 13 Nov.
  NSData *sums = [NSData dataWithContentsOfFile:[systemData stringByAppendingPathComponent:@"SHA256SUMS"]];
  if (sums.length == 0) {
    sums = [NSData dataWithContentsOfFile:[systemData.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"SHA256SUMS"]];
  }
  [text appendFormat:@"systemdata %@\n", sums.length ? sha256Hex(sums) : @"-"];
  return text;
}

static NSString *preparationFingerprintFor(NSString *codeIdentity, NSString *exportKey, NSString *chain, NSString *exportSuffix) {
  NSMutableString *text = [NSMutableString stringWithString:@"s2arm-prepared 1\n"];
  [text appendFormat:@"%@\nchain %@\nexport %@\n%@", codeIdentity, chain, exportKey, exportSuffix];
  return sha256Hex([text dataUsingEncoding:NSUTF8StringEncoding]);
}

static NSString *preparationFingerprint(NSString *exportDir, NSString *exportKey, NSString *chain, NSString *systemData,
                                        const char **identityKind, long long *engineRun) {
  NSString *exportSuffix = preparationExportSuffix(exportDir, systemData);
  return preparationFingerprintFor(preparationCodeIdentity(identityKind, engineRun), exportKey, chain, exportSuffix);
}

// The result of a finished preparation of the same inputs, still on disk, or nil. Before, every launch prepared the game
// again from scratch: minutes for a large game.
static NSDictionary *_Nullable reusablePreparation(
    NSString *stampPath, NSString *fingerprint, NSString *gid, NSDictionary<NSString *, NSString *> *paths,
    NSString *exportDir, NSString *_Nullable managedPath, NSString *chain, NSString *systemData) {
  NSData *data = [NSData dataWithContentsOfFile:stampPath];
  id stamp = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
  if (![stamp isKindOfClass:NSDictionary.class]) return nil;
  NSDictionary *result = stamp[@"result"];
  if (![result isKindOfClass:NSDictionary.class] || ![result[@"gid"] isEqual:gid] || ![result[@"success"] isEqual:@YES]) return nil;
  BOOL migrate = ![stamp[@"fingerprint"] isEqual:fingerprint];
  if (migrate) {
    // Seamlessly migrate valid stamps from either (a) pre-format-version ZIP-SHA stamps (format 1,
    // same s2arm_commit / steps / chain / export / systemdata) or (b) pre-container-relative full export paths.
    NSString *exportSuffix = preparationExportSuffix(exportDir, systemData);
    NSMutableArray<NSString *> *exportKeys = [NSMutableArray array];
    NSString *currentExportKey = managedPath ? [@"container:" stringByAppendingString:managedPath] : exportDir;
    [exportKeys addObject:currentExportKey];
    if (managedPath) {
      NSString *oldGameDir = [result[@"gameDir"] isKindOfClass:NSString.class] ? result[@"gameDir"] : nil;
      NSString *suffix = [@"/Library/S2Arm/" stringByAppendingString:gid];
      if ([oldGameDir hasSuffix:suffix]) {
        NSString *oldHome = [oldGameDir substringToIndex:oldGameDir.length - suffix.length];
        if (oldHome.isAbsolutePath) {
          NSString *legacyExport = [oldHome stringByAppendingPathComponent:managedPath];
          [exportKeys addObject:legacyExport];
          if ([legacyExport hasPrefix:@"/private/var/"]) [exportKeys addObject:[legacyExport substringFromIndex:8]];
          else if ([legacyExport hasPrefix:@"/var/"]) [exportKeys addObject:[@"/private" stringByAppendingString:legacyExport]];
        }
      }
    }
    const char *identityKind = "build";
    long long engineRun = 0;
    NSMutableArray<NSString *> *identities = [NSMutableArray arrayWithObject:preparationCodeIdentity(&identityKind, &engineRun)];
    NSString *library = nil, *commit = nil, *formatVersion = nil;
    if (readPinnedPreparationRecord(&library, &commit, &formatVersion, NULL) && [formatVersion isEqualToString:@"1"]) {
      // Compatible format-1 legacy ZIP hashes (current pinned prepare ZIP, IPA 951 renewal, and 794/795 canonical hash).
      for (NSString *legacyLib in @[
             library,
             @"5dabe74b8951efb0970ca89e341810752a84a7957049d07d70f5992be6799008",
             @"1c0969b69e5502a27b72d8946f3698cca850089237d7a04282dc94d99191cde5",
           ]) {
        NSString *legacyId = [NSString stringWithFormat:@"prepare %@ steps %@ s2arm %@", legacyLib, kPreparedSteps, commit];
        if (![identities containsObject:legacyId]) [identities addObject:legacyId];
      }
    }
    BOOL matched = NO;
    for (NSString *candId in identities) {
      for (NSString *candExport in exportKeys) {
        NSString *legacyKey = preparationFingerprintFor(candId, candExport, chain, exportSuffix);
        if ([stamp[@"fingerprint"] isEqual:legacyKey]) { matched = YES; break; }
      }
      if (matched) break;
    }
    if (!matched) return nil;
  }
  NSFileManager *files = NSFileManager.defaultManager;
  for (NSString *key in @[ @"root", @"moduleDir", @"gameData", @"docs" ]) {
    BOOL directory = NO;
    if (![files fileExistsAtPath:paths[key] isDirectory:&directory] || !directory) return nil;
  }
  NSDictionary *image = [files attributesOfItemAtPath:paths[@"imagesPath"] error:nil];
  id sizes = result[@"sizes"];
  if (![image.fileType isEqual:NSFileTypeRegular] || image.fileSize == 0 ||
      ![sizes isKindOfClass:NSDictionary.class] || ![sizes[@"imagePack"] isEqual:@(image.fileSize)]) return nil;
  NSString *pack = paths[@"gameData"];
  BOOL romfsDirectory = NO;
  if (![files fileExistsAtPath:[pack stringByAppendingPathComponent:@"romfs"] isDirectory:&romfsDirectory] ||
      !romfsDirectory) return nil;
  for (NSString *entry in @[ @"exefs/main.npdm", @"index.tsv", @"index.applied.tsv", @"manifest.json" ]) {
    NSDictionary *attributes = [files attributesOfItemAtPath:[pack stringByAppendingPathComponent:entry] error:nil];
    if (![attributes.fileType isEqual:NSFileTypeRegular] || attributes.fileSize == 0) return nil;
  }
  NSString *applied = [pack stringByAppendingPathComponent:@".applied"];
  if ([files attributesOfItemAtPath:applied error:nil].fileSize != 64) return nil;
  NSMutableDictionary *reused = [result mutableCopy];
  [reused addEntriesFromDictionary:paths];
  if (migrate || ![result[@"gameDir"] isEqual:paths[@"gameDir"]]) {
    NSData *updated = [NSJSONSerialization dataWithJSONObject:@{@"fingerprint": fingerprint, @"result": reused} options:0 error:nil];
    if (updated && ![updated writeToFile:stampPath atomically:YES]) s2arm_journal("prepare", "stamp", "\"written\":false");
  }
  reused[@"reused"] = @YES;
  return reused;
}

static NSString *_Nullable unpackField(NSString *root, NSString *key) {
  NSString *text = [NSString stringWithContentsOfFile:[root stringByAppendingPathComponent:@"unpack.tsv"] encoding:NSUTF8StringEncoding error:nil];
  for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
    NSRange tab = [line rangeOfString:@"\t"];
    if (tab.location != NSNotFound && [[line substringToIndex:tab.location] isEqualToString:key]) {
      return [line substringFromIndex:tab.location + 1];
    }
  }
  return nil;
}

- (NSDictionary *)fail:(NSString *)code stage:(NSString *)stage detail:(const char *)detail {
  s2arm_journal("prepare", "failed", "\"stage\":\"%s\",\"code\":\"%s\"", stage.UTF8String, code.UTF8String);
  return @{@"success" : @NO, @"code" : code, @"stage" : stage, @"diagnostic" : detail ? @(detail) : @""};
}

static NSString *mapPrepareCode(int rc) {
  switch (rc) {
    case RB_S2ARM_PREPARE_GAPS:
    case RB_S2ARM_PREPARE_UNSUPPORTED:
      return S2ArmErrorGameUnsupported;
    case RB_S2ARM_PREPARE_INVALID:
      return S2ArmErrorExportInvalid;
    case RB_S2ARM_PREPARE_CANCELLED:
      return S2ArmErrorCancelled;
    case RB_S2ARM_PREPARE_IO:
      return S2ArmErrorIo;
    default:
      return S2ArmErrorRewriterFailed;
  }
}

- (NSDictionary *)run {
  atomic_fetch_add(&g_prepRunning, 1);
  NSDictionary *result = [self runSteps];
  if ([result[@"success"] boolValue]) {
    NSError *error = nil;
    _graphicsGeneration = [S2ArmGraphicsGeneration planForGame:result[@"gid"] directory:result[@"gameDir"]
        root:result[@"root"] chain:self.directChain ?: S2ArmShippedDirectChain() reused:[result[@"reused"] boolValue] error:&error];
    _graphicsReady = _graphicsGeneration && _graphicsGeneration.active;
    if (_graphicsGeneration && !_graphicsReady) {
      [self emit:@"graphics" index:kPrepareSteps count:kPrepareSteps + 1 fraction:0 detail:@"copy"];
      if (![_graphicsGeneration stage:^BOOL { return prep_cancelled((__bridge void *)self); }
                           progress:^(NSUInteger files) {
        [self emit:@"graphics" index:kPrepareSteps count:kPrepareSteps + 1 fraction:0 detail:@"copy"
              work:@{@"phase":@"copy", @"done":@(files), @"total":@0}];
      } error:&error]) {
        result = [self fail:(prep_cancelled((__bridge void *)self) ? S2ArmErrorCancelled : S2ArmErrorIo)
                       stage:@"graphics" detail:error.localizedDescription.UTF8String];
      }
    } else if (error) {
      result = [self fail:S2ArmErrorPrepareFailed stage:@"graphics" detail:error.localizedDescription.UTF8String];
    }
    if ([result[@"success"] boolValue]) {
      NSMutableDictionary *out = [result mutableCopy];
      out[@"graphicsStatus"] = !_graphicsGeneration ? @"notApplicable" : _graphicsReady ? @"verified" : @"pending";
      result = out;
      if (!_graphicsGeneration || _graphicsReady)
        [self emit:@"done" index:kPrepareSteps count:kPrepareSteps fraction:1 detail:[result[@"reused"] boolValue] ? @"reused" : nil];
    }
  }
  atomic_fetch_sub(&g_prepRunning, 1);
  // The previous root moved aside at the start (and any left by a preparation the app did not finish) goes now, in the
  // background: on success, on failure and on cancel alike.
  if (_cleanupDir) prep_remove_discarded(_cleanupDir);
  return result;
}

- (NSDictionary *)runSteps {
  NSFileManager *files = NSFileManager.defaultManager;
  NSString *chain = self.directChain ?: S2ArmShippedDirectChain();
  if (chain.length < 1 || chain.length > 12) return [self fail:S2ArmErrorEngineChainMissing stage:@"setup" detail:"no direct library chain version"];
  NSString *systemData = self.systemDataFolder ?: S2ArmShippedSystemData();
  if (systemData.length == 0) return [self fail:S2ArmErrorSystemDataMissing stage:@"setup" detail:"no system data tree"];

  NSDictionary *detected = S2ArmDetectExport(self.exportFolder);
  if (![detected[@"success"] boolValue]) {
    return [self fail:detected[@"code"] stage:@"detect" detail:[detected[@"diagnostic"] UTF8String]];
  }
  NSString *gid = detected[@"gid"];
  NSString *exportDir = detected[@"exportDir"];
  NSString *gameDir = S2ArmGameDirectory(gid);
  _cleanupDir = gameDir;
  NSString *root = [gameDir stringByAppendingPathComponent:@"root"];
  NSString *moduleDir = [gameDir stringByAppendingPathComponent:@"module"];
  // The image pack lives outside moduleDir. rb_s2arm_module_dir builds <module_dir>.tmp and swaps it in for the whole module
  // directory at its end, so a pack written inside it was deleted: Mario Kart World on device (12 Nov) prepared with
  // imagePack 0 bytes, then failed to launch with errno 2. S2Arm's own layout keeps it apart too (Frameworks/ vs Games/<gid>).
  NSString *imagesDir = [gameDir stringByAppendingPathComponent:@"images"];
  NSString *imagesPath = [imagesDir stringByAppendingPathComponent:[NSString stringWithFormat:@"S2AImages-%@.dylib", gid]];
  NSString *packDir = [gameDir stringByAppendingPathComponent:@"pack"];
  NSString *docsDir = [gameDir stringByAppendingPathComponent:@"docs"];   // kept across preparations (saves)
  NSString *stampPath = [gameDir stringByAppendingPathComponent:@"prepared.json"];
  const char *identityKind = "build";
  long long engineRun = 0;
  NSString *managedPath = managedExportPath(exportDir);
  NSString *exportKey = managedPath ? [@"container:" stringByAppendingString:managedPath] : exportDir;
  NSString *fingerprint = preparationFingerprint(exportDir, exportKey, chain, systemData, &identityKind, &engineRun);
  NSDictionary *paths = @{@"gameDir": gameDir, @"root": root, @"moduleDir": moduleDir, @"imagesPath": imagesPath,
                          @"gameData": packDir, @"docs": docsDir};
  NSDictionary *reused = reusablePreparation(stampPath, fingerprint, gid, paths, exportDir, managedPath, chain, systemData);
  if (reused) {
    s2arm_journal("prepare", "reused", "\"gid\":\"%s\",\"identity\":\"%s\",\"engineRun\":%lld", gid.UTF8String, identityKind, engineRun);
    return reused;
  }
  s2arm_journal("prepare", "begin", "\"gid\":\"%s\",\"identity\":\"%s\",\"engineRun\":%lld", gid.UTF8String, identityKind, engineRun);

  // The root, module, image pack and pack are rebuilt from scratch; docs is preserved. The stamp goes first, so an
  // interrupted preparation is never reused. The previous root is moved aside (one rename) and deleted in the background
  // once this preparation has ended: deleting it here took about 14 s for Mario Kart World on the phone (IPA 731), since the
  // RomFS view of a delta update holds one link per file. It holds about 150 MB besides (the modules and their rewrites)
  // until then. The other three are small and go at once, as before.
  uint64_t clearStart = s2arm_code_now_ns();
  [files removeItemAtPath:stampPath error:nil];
  for (NSString *tree in @[ root, [root stringByAppendingString:@".tmp"] ]) {   // root.tmp: an unpack the app did not finish
    struct stat treeStat;
    if (lstat(tree.fileSystemRepresentation, &treeStat) != 0) continue;
    NSString *aside = [gameDir stringByAppendingPathComponent:[@".discarded-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    if (rename(tree.fileSystemRepresentation, aside.fileSystemRepresentation) == 0) _discarded = aside;
    else [files removeItemAtPath:tree error:nil];
  }
  for (NSString *path in @[ moduleDir, imagesDir, packDir ]) [files removeItemAtPath:path error:nil];
  for (NSString *path in @[ gameDir, docsDir, moduleDir ]) [files createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil];
  s2arm_journal("prepare", "cleared", "\"ms\":%llu,\"rootMovedAside\":%d",
                (unsigned long long)((s2arm_code_now_ns() - clearStart) / 1000000ull), _discarded ? 1 : 0);

  NSMutableDictionary *sizes = [NSMutableDictionary dictionary];
  NSMutableDictionary *durations = [NSMutableDictionary dictionary];
  char error[1024] = "";
  const NSInteger steps = kPrepareSteps;

  // 1. ns2-dump --reference: RomFS and DLC read in place through relative links.
  [self emit:@"unpack" index:0 count:steps fraction:0];
  uint64_t t0 = s2arm_code_now_ns();
  _unpackStartNs = t0;
  rb_s2arm_ns2_dump_request dump = {exportDir.fileSystemRepresentation, root.fileSystemRepresentation, NULL, 1, prep_unpack_note, prep_cancelled,
                                    (__bridge void *)self, 0};
  int rc = rb_s2arm_ns2_dump(&dump, error, sizeof error);
  if (rc != RB_S2ARM_NS2_OK) {
    NSString *code = rc == RB_S2ARM_NS2_CANCELLED ? S2ArmErrorCancelled : rc == RB_S2ARM_NS2_IO ? S2ArmErrorIo : S2ArmErrorExportInvalid;
    return [self fail:code stage:@"unpack" detail:error];
  }
  durations[@"unpack"] = @((s2arm_code_now_ns() - t0) / 1000000ull);

  // 2. code stage (exefs, romfs -> root).
  [self emit:@"code" index:1 count:steps fraction:0];
  t0 = s2arm_code_now_ns();
  NSString *romfs = [root stringByAppendingPathComponent:@"romfs"];
  rb_s2arm_code_request code = {
      [root stringByAppendingPathComponent:@"exefs"].fileSystemRepresentation,
      [files fileExistsAtPath:romfs] ? romfs.fileSystemRepresentation : NULL,
      root.fileSystemRepresentation,
      prep_code_progress, prep_cancelled, (__bridge void *)self, prep_code_work};
  _memoryNotedMB = 0;
  s2arm_journal("prepare", "codeMemory", "\"part\":\"\",\"phase\":\"begin\",\"footprintMB\":%llu,\"availableMB\":%llu",
                prep_footprint_mb(), prep_available_mb());
  rc = prep_code_with_stack(&code, error, sizeof error);
  if (rc != RB_S2ARM_PREPARE_OK) return [self fail:mapPrepareCode(rc) stage:@"code" detail:error];
  durations[@"code"] = @((s2arm_code_now_ns() - t0) / 1000000ull);

  // 3. caps.
  [self emit:@"caps" index:2 count:steps fraction:0];
  t0 = s2arm_code_now_ns();
  rc = rb_s2arm_caps(root.fileSystemRepresentation, [root stringByAppendingPathComponent:@"s2a_caps.tsv"].fileSystemRepresentation,
                     [root stringByAppendingPathComponent:@"s2a_caps.all.tsv"].fileSystemRepresentation, NULL, error, sizeof error);
  if (rc != RB_S2ARM_CAPS_OK) return [self fail:(rc == RB_S2ARM_CAPS_IO ? S2ArmErrorIo : S2ArmErrorExportInvalid) stage:@"caps" detail:error];
  durations[@"caps"] = @((s2arm_code_now_ns() - t0) / 1000000ull);

  // 4. Bootstrap the engine shader-map layout. Graphics migration runs for both fresh and reused games.
  [self emit:@"direct" index:3 count:steps fraction:0];
  t0 = s2arm_code_now_ns();
  rc = rb_s2arm_direct_skeleton(root.fileSystemRepresentation, chain.UTF8String, "rewindbox-phone", "RewindBox: shaders compiled on device", error, sizeof error);
  if (rc != RB_S2ARM_PACK_OK) return [self fail:(rc == RB_S2ARM_PACK_IO ? S2ArmErrorIo : S2ArmErrorExportInvalid) stage:@"direct" detail:error];
  durations[@"direct"] = @((s2arm_code_now_ns() - t0) / 1000000ull);

  // 5. module directory with the image pack.
  [self emit:@"module" index:4 count:steps fraction:0];
  t0 = s2arm_code_now_ns();
  NSString *name = unpackField(root, @"name");
  NSString *contentId = contentIdentity(root);
  rb_s2arm_save_identity identity = {gid.UTF8String, name.length ? name.UTF8String : "RewindBox", 0, contentId.length == 64 ? contentId.UTF8String : NULL};
  rb_s2arm_module_request module = {root.fileSystemRepresentation, moduleDir.fileSystemRepresentation, imagesPath.fileSystemRepresentation,
                                    (name.length && contentId.length == 64) ? &identity : NULL, 0, NULL, NULL, NULL, NULL};
  rc = rb_s2arm_module_dir(&module, error, sizeof error);
  if (rc != RB_S2ARM_PACK_OK) return [self fail:(rc == RB_S2ARM_PACK_IO ? S2ArmErrorIo : S2ArmErrorExportInvalid) stage:@"module" detail:error];
  durations[@"module"] = @((s2arm_code_now_ns() - t0) / 1000000ull);
  unsigned long long imagePackBytes = [[files attributesOfItemAtPath:imagesPath error:nil][NSFileSize] unsignedLongLongValue];
  sizes[@"imagePack"] = @(imagePackBytes);
  // A preparation without its image pack is a failed one: never "passed" with 0 bytes, then a launch that cannot open it.
  if (imagePackBytes == 0) return [self fail:S2ArmErrorIo stage:@"module" detail:"the image pack is missing or empty after the module step"];

  // 6. resource pack (RomFS and DLC linked into the product root; system data copied; .applied).
  // The system data is copied (systemdata_link 0, ~20 MB per game), not linked: it lives in the app bundle, whose path
  // (/var/containers/Bundle/Application/<UUID>/...) changes with every app update, so a link from this data container
  // would dangle after an update. RomFS and DLC links stay inside the data container and survive updates.
  [self emit:@"pack" index:5 count:steps fraction:0];
  t0 = s2arm_code_now_ns();
  _packStartNs = t0;
  _packFirstNs = 0;
  _packTotal = 0;
  rb_s2arm_resource_request resource = {root.fileSystemRepresentation, packDir.fileSystemRepresentation, systemData.fileSystemRepresentation, 0, 1,
                                        prep_pack_progress, prep_cancelled, (__bridge void *)self};
  rc = rb_s2arm_resource_pack(&resource, error, sizeof error);
  if (rc != RB_S2ARM_PACK_OK) {
    NSString *mapped = rc == RB_S2ARM_PACK_CANCELLED ? S2ArmErrorCancelled : rc == RB_S2ARM_PACK_IO ? S2ArmErrorIo : S2ArmErrorExportInvalid;
    return [self fail:mapped stage:@"pack" detail:error];
  }
  durations[@"pack"] = @((s2arm_code_now_ns() - t0) / 1000000ull);
  s2arm_journal("prepare", "packDone", "\"ms\":%llu,\"hashMs\":%llu,\"totalBytes\":%llu",
                (unsigned long long)((s2arm_code_now_ns() - t0) / 1000000ull),
                (unsigned long long)(_packFirstNs ? (s2arm_code_now_ns() - _packFirstNs) / 1000000ull : 0), _packTotal);

  s2arm_journal("prepare", "passed", "\"gid\":\"%s\",\"imagePackBytes\":%llu", gid.UTF8String, [sizes[@"imagePack"] unsignedLongLongValue]);
  NSDictionary *result = @{
    @"success" : @YES,
    @"gid" : gid,
    @"programId" : detected[@"programId"],
    @"gameDir" : gameDir,
    @"root" : root,
    @"moduleDir" : moduleDir,
    @"imagesPath" : imagesPath,
    @"gameData" : packDir,
    @"docs" : docsDir,
    @"sizes" : sizes,
    @"durationsMs" : durations,
  };
  // The next launch of the same inputs reuses this preparation.
  NSData *stamp = [NSJSONSerialization dataWithJSONObject:@{@"fingerprint" : fingerprint, @"result" : result} options:0 error:nil];
  if (stamp && ![stamp writeToFile:stampPath atomically:YES]) s2arm_journal("prepare", "stamp", "\"written\":false");
  NSMutableDictionary *fresh = [result mutableCopy];
  fresh[@"reused"] = @NO;
  return fresh;
}

@end
