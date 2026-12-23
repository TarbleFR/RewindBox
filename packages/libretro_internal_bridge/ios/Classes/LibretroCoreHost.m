#import <neo_cheat_catalog/NeoUnifiedCheatCatalog.h>
#import "LibretroCoreHost.h"

#import "LibretroCoreOptions.h"
#import "LibretroCheats.h"
#import "LibretroStateCodec.h"
#import "LibretroZipReader.h"

#include <dlfcn.h>
#include <mach/mach_time.h>
#include <math.h>
#include <os/lock.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define LIBRETRO_MAX_PERF_COUNTERS 64
#define LIBRETRO_RUN_SAMPLE_CAP 128

typedef struct {
  struct retro_perf_counter *counter;
  retro_perf_tick_t lastTotal;
  uint64_t lastCallCount;
} LibretroPerfEntry;

// Never keep references to a core's strings or counters beyond the lock.
typedef struct {
  char ident[128];
  uint64_t totalTicks;
  uint64_t callCnt;
  uint64_t deltaTicks;
  uint64_t deltaCalls;
} LibretroPerfReading;

static void CopyPerfReading(const struct retro_perf_counter *counter, LibretroPerfReading *reading) {
  const char *ident = counter->ident != NULL ? counter->ident : "counter";
  const size_t length = strnlen(ident, sizeof(reading->ident) - 1);
  memcpy(reading->ident, ident, length);
  reading->ident[length] = '\0';
  reading->totalTicks = __atomic_load_n(&counter->total, __ATOMIC_RELAXED);
  reading->callCnt = __atomic_load_n(&counter->call_cnt, __ATOMIC_RELAXED);
}

NSErrorDomain const LibretroHostErrorDomain = @"org.neostation.libretro.host";

/// Experimental environment numbers have been promoted over time, so the
/// experimental bit is ignored when matching a call.
#define ENV_BASE(command) ((command) & ~RETRO_ENVIRONMENT_EXPERIMENTAL)

static const NSUInteger kRecentLogLimit = 200;
// Lines of the core's diagnostics ([rb-perf] timings, [rb-jit] state) also sent to the session journal as
// they come, at most this many a session.
static const NSUInteger kDiagnosticLineLimit = 400;

static BOOL LibretroIsDiagnosticLine(NSString *line) {
  return [line rangeOfString:@"[rb-perf]"].location != NSNotFound || [line rangeOfString:@"[rb-jit]"].location != NSNotFound;
}

typedef struct {
  void (*retro_init)(void);
  void (*retro_deinit)(void);
  unsigned (*retro_api_version)(void);
  void (*retro_get_system_info)(struct retro_system_info *);
  void (*retro_get_system_av_info)(struct retro_system_av_info *);
  void (*retro_set_environment)(retro_environment_t);
  void (*retro_set_video_refresh)(retro_video_refresh_t);
  void (*retro_set_audio_sample)(retro_audio_sample_t);
  void (*retro_set_audio_sample_batch)(retro_audio_sample_batch_t);
  void (*retro_set_input_poll)(retro_input_poll_t);
  void (*retro_set_input_state)(retro_input_state_t);
  void (*retro_reset)(void);
  void (*retro_run)(void);
  size_t (*retro_serialize_size)(void);
  bool (*retro_serialize)(void *, size_t);
  bool (*retro_unserialize)(const void *, size_t);
  void (*retro_cheat_reset)(void);
  void (*retro_cheat_set)(unsigned, bool, const char *);
  bool (*retro_load_game)(const struct retro_game_info *);
  void (*retro_unload_game)(void);
  void *(*retro_get_memory_data)(unsigned);
  size_t (*retro_get_memory_size)(unsigned);
} LibretroSymbols;

static NSError *HostError(LibretroHostError code, NSString *detail) {
  return [NSError errorWithDomain:LibretroHostErrorDomain
                             code:code
                         userInfo:@{NSLocalizedDescriptionKey : detail ?: @""}];
}

static NSString *SafeFolderName(NSString *name) {
  NSCharacterSet *forbidden = [NSCharacterSet characterSetWithCharactersInString:@"/\\:"];
  NSString *safe = [[name componentsSeparatedByCharactersInSet:forbidden] componentsJoinedByString:@"_"];
  return safe.length > 0 ? safe : @"core";
}

static uint64_t MonotonicMicroseconds(void) {
  static mach_timebase_info_data_t timebase;
  if (timebase.denom == 0) mach_timebase_info(&timebase);
  return mach_absolute_time() * timebase.numer / timebase.denom / 1000ull;
}

/// The single host whose core is loaded; libretro callbacks have no
/// context argument. Owned elsewhere for the whole session.
static __unsafe_unretained LibretroCoreHost *gActiveHost = nil;

@interface LibretroCoreHost (ManagedFBNeoCheats)
- (void)manageFBNeoDeclaredOptions;
- (void)enforceManagedFBNeoCheatPath;
- (void)stageManagedFBNeoCheatsForCurrentDriver;
- (void)setFBNeoCheatsMasterEnabled:(BOOL)enabled;
@end

static bool ManagedOptionsDeclared(LibretroCoreHost *host, BOOL declared) {
  if (declared) [host manageFBNeoDeclaredOptions];
  return declared;
}

@implementation LibretroCoreHost {
  NSString *_corePath;
  NSString *_systemDirectory;
  NSString *_saveRoot;
  NSString *_stateRoot;
  NSString *_optionsDirectory;
  NSString *_cacheDirectory;
  NSString *_saveDirectory;
  NSString *_stateDirectory;
  NSMutableSet<NSString *> *_managedFBNeoOptions;
  BOOL _fbneoCheatsNeedRestart;
  NSString *_fbneoImportedPath;
  NSString *_fbneoPrivateCheatDirectory;
  NSString *_fbneoStagedDriver;
  char *_fbneoCheatPathExport;
  bool *_fbneoCheatMaster;
  int (*_fbneoCheatUpdate)(void);
  BOOL _fbneoLoadingContent;
  BOOL _fbneoManagedDriverReady;
  BOOL _fbneoExplicitCheatsEnabled;
  unsigned _language;
  BOOL _jitCapable;

  void *_library;
  LibretroSymbols _symbols;
  BOOL _coreInitialized;
  BOOL _contentLoaded;

  char *_corePathC;
  char *_systemDirectoryC;
  char *_saveDirectoryC;

  struct retro_system_av_info _avInfo;
  enum retro_pixel_format _pixelFormat;
  unsigned _rotation;
  struct retro_hw_render_callback _hwRender;
  BOOL _usesHardwareRendering;

  struct retro_frame_time_callback _frameTime;
  BOOL _hasFrameTime;
  uint64_t _lastFrameMicroseconds;
  retro_audio_buffer_status_callback_t _audioStatus;

  struct retro_disk_control_ext_callback _disk;
  BOOL _hasDisk;

  struct retro_memory_descriptor *_memoryDescriptors;
  unsigned _memoryDescriptorCount;

  struct retro_system_content_info_override *_contentOverrides;
  unsigned _contentOverrideCount;

  LibretroInputSnapshot _input;
  uint64_t _frameSerial;
  // Set when the input snapshot was refreshed during the current frame.
  BOOL _polledThisFrame;

  int16_t *_audioBuffer;
  size_t _audioCount;
  size_t _audioCapacity;

  NSData *_contentData;
  struct retro_game_info_ext _gameInfoExt;
  BOOL _gameInfoExtReady;
  char *_gameInfoStrings[5];

  NSMutableArray<NSString *> *_log;
  NSInteger _hdTexturesRecognized;  // guarded by _log
  NSInteger _hdTexturesApplied;
  NSString *_jitReportedEngine;      // guarded by _log
  BOOL _jitReportedActive;
  NSUInteger _diagnosticLinesForwarded; // guarded by _log
  BOOL _supportsAchievements;
  BOOL _shutdownRequested;
  uint64_t _serializationQuirks;
  _Atomic bool _hardcoreRestrictionsEnabled;
  BOOL _hardcoreOptionsChecked;
  uint64_t _hardcoreOptionsRevision;
  NSString *_hardcoreOptionsError;

  // LiveDebug performance counter registry and bridge-level fallback timings.
  _Atomic bool _liveTelemetryActive;
  os_unfair_lock _telemetryLock;
  LibretroPerfEntry _perfCounters[LIBRETRO_MAX_PERF_COUNTERS];
  NSUInteger _perfCounterCount;
  NSUInteger _perfCounterRejected;
  double _retroRunMsSamples[LIBRETRO_RUN_SAMPLE_CAP];
  NSUInteger _retroRunSampleCount;
  double _retroRunTotalMs;
  double _retroRunMaxMs;
  uint64_t _retroRunCalls;
  uint64_t _videoNewFrames;
  uint64_t _videoDupFrames;
  uint64_t _videoHwFrames;
  uint64_t _audioProducedFrames;
  uint64_t _audioBatches;
  uint64_t _inputPollCalls;
}

- (BOOL)hardcoreRestrictionsEnabled { return atomic_load(&_hardcoreRestrictionsEnabled); }
- (void)setHardcoreRestrictionsEnabled:(BOOL)enabled {
  atomic_store(&_hardcoreRestrictionsEnabled, enabled);
}

- (BOOL)hardcoreAllowsOption:(NSString *)key value:(NSString *)value {
  BOOL (^policy)(NSString *, unsigned, NSString *, NSString *) = self.hardcoreOptionAllowed;
  return value == nil || (policy != nil && policy(_libraryName, self.achievementsConsoleId, key, value));
}

- (BOOL)validateHardcoreOptions:(NSError **)error {
  const uint64_t revision = _options.effectiveRevision;
  if (!_hardcoreOptionsChecked || revision != _hardcoreOptionsRevision) {
    _hardcoreOptionsError = nil;
    for (LibretroCoreOption *option in _options.options) {
      NSString *value = [_options currentValueForKey:option.key];
      if (![self hardcoreAllowsOption:option.key value:value]) {
        _hardcoreOptionsError = [NSString stringWithFormat:@"Hardcore rejects core option %@=%@", option.key, value];
        break;
      }
    }
    _hardcoreOptionsRevision = revision;
    _hardcoreOptionsChecked = YES;
  }
  if (_hardcoreOptionsError != nil && error != NULL)
    *error = HostError(LibretroHostErrorContentRejected, _hardcoreOptionsError);
  return _hardcoreOptionsError == nil;
}

- (instancetype)initWithCorePath:(NSString *)corePath
                 systemDirectory:(NSString *)systemDirectory
                   saveDirectory:(NSString *)saveDirectory
                  stateDirectory:(NSString *)stateDirectory
                optionsDirectory:(NSString *)optionsDirectory
                  cacheDirectory:(NSString *)cacheDirectory
                        language:(unsigned)language
                      jitCapable:(BOOL)jitCapable {
  self = [super init];
  if (self) {
    _corePath = [corePath copy];
    _systemDirectory = [systemDirectory copy];
    _saveRoot = [saveDirectory copy];
    _stateRoot = [stateDirectory copy];
    _optionsDirectory = [optionsDirectory copy];
    _cacheDirectory = [cacheDirectory copy];
    _language = language;
    _jitCapable = jitCapable;
    _pixelFormat = RETRO_PIXEL_FORMAT_0RGB1555;
    _log = [NSMutableArray array];
    _hdTexturesRecognized = -1;
    _libraryName = @"";
    _libraryVersion = @"";
    _validExtensions = [NSSet set];
  }
  return self;
}

- (void)dealloc {
  if (gActiveHost == self) gActiveHost = nil;
  if (_library != NULL) dlclose(_library);
  free(_corePathC);
  free(_systemDirectoryC);
  free(_saveDirectoryC);
  free(_audioBuffer);
  [self freeMemoryDescriptors];
  [self freeContentOverrides];
  [self freeGameInfoStrings];
}

#pragma mark - Logging

- (void)appendLog:(NSString *)line {
  BOOL forward = NO;
  BOOL lastForwarded = NO;
  @synchronized(_log) {
    [_log addObject:line];
    if (_log.count > kRecentLogLimit) [_log removeObjectsInRange:NSMakeRange(0, _log.count - kRecentLogLimit)];
    [self noteTextureReplacementLine:line];
    [self noteJitLine:line];
    if (_diagnosticLinesForwarded < kDiagnosticLineLimit && LibretroIsDiagnosticLine(line)) {
      forward = YES;
      lastForwarded = ++_diagnosticLinesForwarded == kDiagnosticLineLimit;
    }
  }
  if (!forward) return;
  // Outside the lock: the session journal writes the line at once, so it survives a process the system ends
  // (the core log itself reaches session.log only when the session stops).
  id<LibretroCoreHostDelegate> delegate = self.delegate;
  if (![delegate respondsToSelector:@selector(coreHost:diagnosticLine:)]) return;
  [delegate coreHost:self diagnosticLine:line];
  if (lastForwarded) {
    [delegate coreHost:self
        diagnosticLine:[NSString stringWithFormat:@"[HOST] %lu diagnostic lines forwarded, the next ones stay in the core log",
                                                  (unsigned long)kDiagnosticLineLimit]];
  }
}

// Value of `key` ("cpu=") in a log line, up to the next space; nil without it.
static NSString *LibretroLogField(NSString *line, NSString *key) {
  NSRange start = [line rangeOfString:key];
  if (start.location == NSNotFound) return nil;
  NSUInteger from = NSMaxRange(start);
  NSRange space = [line rangeOfString:@" " options:0 range:NSMakeRange(from, line.length - from)];
  NSUInteger to = space.location == NSNotFound ? line.length : space.location;
  return [[line substringWithRange:NSMakeRange(from, to - from)]
      stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

// The CPU engine the core reports (see jitReportedEngine). Called under _log.
- (void)noteJitLine:(NSString *)line {
  if ([line rangeOfString:@"[rb-jit] desmume installed="].location != NSNotFound) {
    NSString *engine = LibretroLogField(line, @"engine=");
    if (engine.length == 0) engine = [LibretroLogField(line, @"jit=") isEqualToString:@"1"] ? @"jit" : @"interpreter";
    _jitReportedEngine = [engine copy];
    _jitReportedActive = [engine hasPrefix:@"jit"];
  } else if ([line rangeOfString:@"[rb-jit] mupen64plus installed="].location != NSNotFound) {
    NSString *engine = LibretroLogField(line, @"engine=");
    if (engine.length == 0) return;
    _jitReportedEngine = [engine copy];
    _jitReportedActive = [engine isEqualToString:@"dynarec"];
  } else if ([line rangeOfString:@"[rb-jit] ppsspp installed="].location != NSNotFound) {
    NSString *engine = LibretroLogField(line, @"engine=");
    if (engine.length == 0) {
      NSString *cpu = LibretroLogField(line, @"cpu=");
      if ([cpu isEqualToString:@"1"] || [cpu isEqualToString:@"3"]) engine = @"jit";
      else if ([cpu isEqualToString:@"2"]) engine = @"ir_interpreter";
      else if ([cpu isEqualToString:@"0"]) engine = @"interpreter";
    }
    if (engine.length == 0) return;
    _jitReportedEngine = [engine copy];
    _jitReportedActive = [engine isEqualToString:@"jit"];
  } else if ([line rangeOfString:@"[rb-jit] installed="].location != NSNotFound) {
    NSString *cpu = LibretroLogField(line, @"cpu=");
    if (cpu.length == 0) return;
    _jitReportedEngine = [cpu copy];
    _jitReportedActive = [cpu isEqualToString:@"dynarmic"];
  } else if ([line rangeOfString:@"Lightrec codebuffer runs at"].location != NSNotFound &&
             [line rangeOfString:@"(RewindBox JIT arena)"].location != NSNotFound) {
    _jitReportedEngine = @"lightrec";
    _jitReportedActive = YES;
  } else if ([line rangeOfString:@"Lightrec stopped"].location != NSNotFound) {
    _jitReportedEngine = @"interpreter";
    _jitReportedActive = NO;
  }
}

- (NSString *)jitReportedEngine {
  @synchronized(_log) { return _jitReportedEngine; }
}

- (BOOL)jitReportedActive {
  @synchronized(_log) { return _jitReportedActive; }
}

// Beetle PSX HW's texture tracker (rhi_tt.c): "num hd textures: %d" when its
// renderer starts, then every 300 frames "[hdcache] last 300f: %llu decodes,
// %llu gpu-uploads (peak %llu/frame), %llu attaches". Called under _log.
- (void)noteTextureReplacementLine:(NSString *)line {
  static NSString *const recognized = @"[INFO] num hd textures: ";
  static NSString *const window = @"[INFO] [hdcache] last 300f: ";
  if ([line hasPrefix:recognized]) {
    _hdTexturesRecognized = [line substringFromIndex:recognized.length].integerValue;
  } else if ([line hasPrefix:window]) {
    NSRange end = [line rangeOfString:@" attaches" options:NSBackwardsSearch];
    NSRange comma = end.location == NSNotFound ? end : [line rangeOfString:@", " options:NSBackwardsSearch range:NSMakeRange(0, end.location)];
    if (comma.location != NSNotFound) {
      NSString *count = [line substringWithRange:NSMakeRange(NSMaxRange(comma), end.location - NSMaxRange(comma))];
      _hdTexturesApplied += MAX(0, count.integerValue);
    }
  }
}

- (NSInteger)hdTexturesRecognized {
  @synchronized(_log) { return _hdTexturesRecognized; }
}

- (NSInteger)hdTexturesApplied {
  @synchronized(_log) { return _hdTexturesApplied; }
}

- (NSInteger)textureReplacementFilesInSaveFolder:(NSString *)folder {
  if (folder.length == 0 || _saveDirectory.length == 0) return 0;
  NSArray<NSString *> *names =
      [NSFileManager.defaultManager contentsOfDirectoryAtPath:[_saveDirectory stringByAppendingPathComponent:folder] error:nil];
  static NSSet<NSString *> *extensions;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    extensions = [NSSet setWithArray:@[ @"png", @"dds", @"webp", @"jpg", @"jpeg", @"bmp", @"tga" ]];
  });
  NSMutableSet<NSString *> *keys = [NSMutableSet set];
  for (NSString *name in names) {
    const char *text = name.UTF8String;
    unsigned hash = 0, palette = 0;
    int read = 0;
    // The core's own test: sscanf(name, "%x-%x.%n", ...) == 2 and the rest a supported extension.
    if (text == NULL || sscanf(text, "%x-%x.%n", &hash, &palette, &read) != 2 || read <= 0 || text[read - 1] != '.') continue;
    if (![extensions containsObject:[@(text + read) lowercaseString]]) continue;
    [keys addObject:[NSString stringWithFormat:@"%x-%x", hash, palette]];
  }
  return (NSInteger)keys.count;
}

- (NSArray<NSString *> *)recentLog {
  @synchronized(_log) {
    return [_log copy];
  }
}

- (NSArray<NSString *> *)recentErrors:(NSUInteger)limit {
  NSMutableArray<NSString *> *errors = [NSMutableArray array];
  for (NSString *line in self.recentLog.reverseObjectEnumerator) {
    if (errors.count >= limit) break;
    if ([line hasPrefix:@"[ERROR]"]) [errors insertObject:line atIndex:0];
  }
  return errors;
}

static void HostLog(enum retro_log_level level, const char *format, ...) {
  LibretroCoreHost *host = gActiveHost;
  if (host == nil || format == NULL) return;
  char buffer[1024];
  va_list arguments;
  va_start(arguments, format);
  vsnprintf(buffer, sizeof(buffer), format, arguments);
  va_end(arguments);
  size_t length = strlen(buffer);
  while (length > 0 && (buffer[length - 1] == '\n' || buffer[length - 1] == '\r')) buffer[--length] = '\0';
  static const char *const names[] = {"DEBUG", "INFO", "WARN", "ERROR"};
  const char *name = (unsigned)level < 4 ? names[level] : "LOG";
  NSString *line = [NSString stringWithFormat:@"[%s] %s", name, buffer];
  if (line == nil) return;
  [host appendLog:line];
  if (level >= RETRO_LOG_WARN) NSLog(@"[Libretro %@] %@", host.libraryName, line);
}

#pragma mark - Performance interface

static uint64_t LibretroMachTicksToNs(uint64_t ticks) {
  static mach_timebase_info_data_t info;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    mach_timebase_info(&info);
    if (info.denom == 0) {
      info.numer = 1;
      info.denom = 1;
    }
  });
  if (info.numer == info.denom) return ticks;
  return (uint64_t)(((__uint128_t)ticks * (__uint128_t)info.numer) / (__uint128_t)info.denom);
}

static retro_time_t PerfTimeMicroseconds(void) { return (retro_time_t)MonotonicMicroseconds(); }

static uint64_t PerfCpuFeatures(void) { return RETRO_SIMD_NEON | RETRO_SIMD_ASIMD; }

static retro_perf_tick_t PerfCounter(void) { return mach_absolute_time(); }

static void PerfRegister(struct retro_perf_counter *counter) {
  if (counter == NULL) return;
  counter->registered = true;
  LibretroCoreHost *host = gActiveHost;
  if (host == nil) return;
  os_unfair_lock_lock(&host->_telemetryLock);
  for (NSUInteger i = 0; i < host->_perfCounterCount; i++) {
    if (host->_perfCounters[i].counter == counter) {
      os_unfair_lock_unlock(&host->_telemetryLock);
      return;
    }
  }
  if (host->_perfCounterCount < LIBRETRO_MAX_PERF_COUNTERS) {
    host->_perfCounters[host->_perfCounterCount++] = (LibretroPerfEntry){
        .counter = counter,
        .lastTotal = __atomic_load_n(&counter->total, __ATOMIC_RELAXED),
        .lastCallCount = __atomic_load_n(&counter->call_cnt, __ATOMIC_RELAXED),
    };
  } else {
    host->_perfCounterRejected++;
  }
  os_unfair_lock_unlock(&host->_telemetryLock);
}

static void PerfStart(struct retro_perf_counter *counter) {
  if (counter != NULL) __atomic_store_n(&counter->start, mach_absolute_time(), __ATOMIC_RELAXED);
}

static void PerfStop(struct retro_perf_counter *counter) {
  if (counter == NULL) return;
  const retro_perf_tick_t start = __atomic_load_n(&counter->start, __ATOMIC_RELAXED);
  const retro_perf_tick_t elapsed = mach_absolute_time() - start;
  // Libretro owns these plain integers. Keep them live between captures, and
  // serialize the pair with the window reader only while sampling.
  LibretroCoreHost *host = gActiveHost;
  const bool sampling = host != nil && atomic_load_explicit(&host->_liveTelemetryActive, memory_order_relaxed);
  if (sampling) os_unfair_lock_lock(&host->_telemetryLock);
  __atomic_fetch_add(&counter->total, elapsed, __ATOMIC_RELAXED);
  __atomic_fetch_add(&counter->call_cnt, 1, __ATOMIC_RELAXED);
  if (sampling) os_unfair_lock_unlock(&host->_telemetryLock);
}

static void PerfLog(void) {
  LibretroCoreHost *host = gActiveHost;
  if (host == nil) return;
  LibretroPerfReading readings[12];
  NSUInteger count = 0;
  os_unfair_lock_lock(&host->_telemetryLock);
  for (NSUInteger i = 0; i < host->_perfCounterCount; i++) {
    struct retro_perf_counter *c = host->_perfCounters[i].counter;
    if (c == NULL || c->ident == NULL) continue;
    CopyPerfReading(c, &readings[count++]);
    if (count == sizeof(readings) / sizeof(readings[0])) break;
  }
  os_unfair_lock_unlock(&host->_telemetryLock);
  NSMutableArray<NSString *> *items = [NSMutableArray arrayWithCapacity:count];
  for (NSUInteger i = 0; i < count; i++) {
    const double totalMs = (double)LibretroMachTicksToNs(readings[i].totalTicks) / 1e6;
    [items addObject:[NSString stringWithFormat:@"%s:%llu/%.2fms", readings[i].ident,
                     (unsigned long long)readings[i].callCnt, totalMs]];
  }
  if (items.count > 0) {
    NSString *line = [NSString stringWithFormat:@"[rb-perf] core_perf=%@", [items componentsJoinedByString:@", "]];
    [host appendLog:line];
  }
}

#pragma mark - Core callbacks

static void HostVideoRefresh(const void *data, unsigned width, unsigned height, size_t pitch) {
  LibretroCoreHost *host = gActiveHost;
  if (host == nil) return;
  if (atomic_load_explicit(&host->_liveTelemetryActive, memory_order_relaxed)) {
    os_unfair_lock_lock(&host->_telemetryLock);
    if (data == NULL) {
      host->_videoDupFrames++;
    } else {
      if (data == RETRO_HW_FRAME_BUFFER_VALID) host->_videoHwFrames++;
      host->_videoNewFrames++;
    }
    os_unfair_lock_unlock(&host->_telemetryLock);
  }
  [host->_delegate coreHost:host videoFrame:data width:width height:height pitch:pitch];
}

static void AppendAudio(LibretroCoreHost *host, const int16_t *data, size_t frames) {
  if (frames == 0 || data == NULL) return;
  size_t needed = host->_audioCount + frames;
  if (needed > host->_audioCapacity) {
    size_t capacity = host->_audioCapacity > 0 ? host->_audioCapacity * 2 : 8192;
    while (capacity < needed) capacity *= 2;
    int16_t *grown = realloc(host->_audioBuffer, capacity * 2 * sizeof(int16_t));
    if (grown == NULL) return;
    host->_audioBuffer = grown;
    host->_audioCapacity = capacity;
  }
  memcpy(host->_audioBuffer + host->_audioCount * 2, data, frames * 2 * sizeof(int16_t));
  host->_audioCount += frames;
}

static inline void CountAudioBatch(LibretroCoreHost *host, size_t frames) {
  if (!atomic_load_explicit(&host->_liveTelemetryActive, memory_order_relaxed)) return;
  os_unfair_lock_lock(&host->_telemetryLock);
  host->_audioProducedFrames += frames;
  host->_audioBatches += 1;
  os_unfair_lock_unlock(&host->_telemetryLock);
}

static void HostAudioSample(int16_t left, int16_t right) {
  LibretroCoreHost *host = gActiveHost;
  if (host == nil) return;
  CountAudioBatch(host, 1);
  int16_t frame[2] = {left, right};
  AppendAudio(host, frame, 1);
}

static size_t HostAudioSampleBatch(const int16_t *data, size_t frames) {
  LibretroCoreHost *host = gActiveHost;
  if (host != nil) {
    CountAudioBatch(host, frames);
    AppendAudio(host, data, frames);
  }
  return frames;
}

static void HostInputPoll(void) {
  LibretroCoreHost *host = gActiveHost;
  if (host == nil) return;
  if (atomic_load_explicit(&host->_liveTelemetryActive, memory_order_relaxed)) {
    os_unfair_lock_lock(&host->_telemetryLock);
    host->_inputPollCalls++;
    os_unfair_lock_unlock(&host->_telemetryLock);
  }
  host->_polledThisFrame = YES;
  [host->_delegate coreHost:host fillInput:&host->_input];
}

static int16_t HostInputState(unsigned port, unsigned device, unsigned index, unsigned identifier) {
  LibretroCoreHost *host = gActiveHost;
  if (host == nil || port >= LIBRETRO_MAX_PORTS) return 0;
  // Late polling: a core reading input before (or without) input_poll in
  // this frame gets the current state, as in RetroArch.
  if (!host->_polledThisFrame) HostInputPoll();
  const LibretroInputSnapshot *input = &host->_input;
  switch (device & RETRO_DEVICE_MASK) {
    case RETRO_DEVICE_JOYPAD:
      if (identifier == RETRO_DEVICE_ID_JOYPAD_MASK) return (int16_t)input->buttons[port];
      return identifier < 16 ? (int16_t)((input->buttons[port] >> identifier) & 1u) : 0;
    case RETRO_DEVICE_ANALOG:
      if (index == RETRO_DEVICE_INDEX_ANALOG_BUTTON) {
        return (identifier < 16 && ((input->buttons[port] >> identifier) & 1u)) ? 0x7fff : 0;
      }
      if (index < 2 && identifier < 2) return input->analog[port][index][identifier];
      return 0;
    case RETRO_DEVICE_POINTER:
      if (port != 0 || index != 0) return 0;
      switch (identifier) {
        case RETRO_DEVICE_ID_POINTER_X:
          return input->pointerX;
        case RETRO_DEVICE_ID_POINTER_Y:
          return input->pointerY;
        case RETRO_DEVICE_ID_POINTER_PRESSED:
          return input->pointerPressed ? 1 : 0;
        case RETRO_DEVICE_ID_POINTER_COUNT:
          return input->pointerPressed ? 1 : 0;
        default:
          return 0;
      }
    default:
      return 0;
  }
}

static bool HostRumble(unsigned port, enum retro_rumble_effect effect, uint16_t strength) {
  LibretroCoreHost *host = gActiveHost;
  if (host == nil) return false;
  id<LibretroCoreHostDelegate> delegate = host->_delegate;
  if ([delegate respondsToSelector:@selector(coreHost:rumblePort:effect:strength:)]) {
    [delegate coreHost:host rumblePort:port effect:effect strength:strength];
  }
  return true;
}

static void SetOutputString(void *data, const char *value) {
  if (data != NULL) *(const char **)data = value;
}

static bool HostEnvironment(unsigned command, void *data) {
  LibretroCoreHost *host = gActiveHost;
  if (host == nil) return false;
  id<LibretroCoreHostDelegate> delegate = host->_delegate;
  // Versioned RewindBox private request: one unsigned output, zero = full resolution.
  // Never expose arbitrary private commands to the shared frontend.
  if (command == (RETRO_ENVIRONMENT_PRIVATE | 0x5241u)) {
    if (data == NULL || ![delegate respondsToSelector:@selector(azaharCompositionScaleForCoreHost:)]) return false;
    *(unsigned *)data = [delegate azaharCompositionScaleForCoreHost:host];
    return true;
  }
  if ((command & RETRO_ENVIRONMENT_PRIVATE) != 0) return false;
  [host enforceManagedFBNeoCheatPath];
  switch (ENV_BASE(command)) {
    case RETRO_ENVIRONMENT_SET_ROTATION:
      if (data == NULL) return false;
      host->_rotation = *(const unsigned *)data % 4;
      if ([delegate respondsToSelector:@selector(coreHost:rotationChanged:)]) {
        [delegate coreHost:host rotationChanged:host->_rotation];
      }
      return true;
    case RETRO_ENVIRONMENT_GET_OVERSCAN:
      if (data != NULL) *(bool *)data = false;
      return true;
    case RETRO_ENVIRONMENT_GET_CAN_DUPE:
      if (data != NULL) *(bool *)data = true;
      return true;
    case RETRO_ENVIRONMENT_SET_MESSAGE: {
      const struct retro_message *message = data;
      if (message != NULL && message->msg != NULL) {
        NSString *text = [NSString stringWithUTF8String:message->msg] ?: @"";
        [host appendLog:[@"[MSG] " stringByAppendingString:text]];
        if ([delegate respondsToSelector:@selector(coreHost:message:durationMilliseconds:)]) {
          [delegate coreHost:host message:text durationMilliseconds:message->frames * 1000u / 60u];
        }
      }
      return true;
    }
    case RETRO_ENVIRONMENT_SHUTDOWN:
      host->_shutdownRequested = YES;
      if ([delegate respondsToSelector:@selector(coreHostRequestedShutdown:)]) {
        [delegate coreHostRequestedShutdown:host];
      }
      return true;
    case RETRO_ENVIRONMENT_SET_PERFORMANCE_LEVEL:
      return true;
    case RETRO_ENVIRONMENT_GET_SYSTEM_DIRECTORY:
    case RETRO_ENVIRONMENT_GET_CORE_ASSETS_DIRECTORY:
      SetOutputString(data, host->_systemDirectoryC);
      return host->_systemDirectoryC != NULL;
    case RETRO_ENVIRONMENT_SET_PIXEL_FORMAT: {
      if (data == NULL) return false;
      enum retro_pixel_format format = *(const enum retro_pixel_format *)data;
      if (format != RETRO_PIXEL_FORMAT_0RGB1555 && format != RETRO_PIXEL_FORMAT_XRGB8888 &&
          format != RETRO_PIXEL_FORMAT_RGB565) {
        return false;
      }
      host->_pixelFormat = format;
      return true;
    }
    case RETRO_ENVIRONMENT_SET_INPUT_DESCRIPTORS:
    case RETRO_ENVIRONMENT_SET_KEYBOARD_CALLBACK:
    case RETRO_ENVIRONMENT_SET_SUPPORT_NO_GAME:
    case RETRO_ENVIRONMENT_SET_PROC_ADDRESS_CALLBACK:
    case RETRO_ENVIRONMENT_SET_SUBSYSTEM_INFO:
    case ENV_BASE(RETRO_ENVIRONMENT_SET_HW_SHARED_CONTEXT):
    case RETRO_ENVIRONMENT_SET_MINIMUM_AUDIO_LATENCY:
      return true;
    case RETRO_ENVIRONMENT_SET_CONTROLLER_INFO:
      [host stageManagedFBNeoCheatsForCurrentDriver];
      return true;
    case RETRO_ENVIRONMENT_SET_DISK_CONTROL_INTERFACE: {
      const struct retro_disk_control_callback *callback = data;
      if (callback == NULL) return false;
      memset(&host->_disk, 0, sizeof(host->_disk));
      host->_disk.set_eject_state = callback->set_eject_state;
      host->_disk.get_eject_state = callback->get_eject_state;
      host->_disk.get_image_index = callback->get_image_index;
      host->_disk.set_image_index = callback->set_image_index;
      host->_disk.get_num_images = callback->get_num_images;
      host->_disk.replace_image_index = callback->replace_image_index;
      host->_disk.add_image_index = callback->add_image_index;
      host->_hasDisk = YES;
      return true;
    }
    case RETRO_ENVIRONMENT_SET_DISK_CONTROL_EXT_INTERFACE: {
      const struct retro_disk_control_ext_callback *callback = data;
      if (callback == NULL) return false;
      host->_disk = *callback;
      host->_hasDisk = YES;
      return true;
    }
    case RETRO_ENVIRONMENT_GET_DISK_CONTROL_INTERFACE_VERSION:
      if (data != NULL) *(unsigned *)data = 1;
      return true;
    case RETRO_ENVIRONMENT_SET_HW_RENDER: {
      struct retro_hw_render_callback *callback = data;
      if (callback == NULL || ![delegate respondsToSelector:@selector(coreHost:prepareHardwareRender:)]) return false;
      if (![delegate coreHost:host prepareHardwareRender:callback]) {
        [host appendLog:[NSString stringWithFormat:@"[HOST] hardware context %u refused", callback->context_type]];
        return false;
      }
      host->_hwRender = *callback;
      host->_usesHardwareRendering = YES;
      return true;
    }
    case RETRO_ENVIRONMENT_GET_PREFERRED_HW_RENDER:
      if (data == NULL || ![delegate respondsToSelector:@selector(preferredHardwareContextForCoreHost:)]) return false;
      *(unsigned *)data = [delegate preferredHardwareContextForCoreHost:host];
      return true;
    case ENV_BASE(RETRO_ENVIRONMENT_GET_HW_RENDER_INTERFACE): {
      if (data == NULL || ![delegate respondsToSelector:@selector(hardwareRenderInterfaceForCoreHost:)]) return false;
      const struct retro_hw_render_interface *interface = [delegate hardwareRenderInterfaceForCoreHost:host];
      *(const struct retro_hw_render_interface **)data = interface;
      return interface != NULL;
    }
    case ENV_BASE(RETRO_ENVIRONMENT_SET_HW_RENDER_CONTEXT_NEGOTIATION_INTERFACE):
      if (data == NULL || ![delegate respondsToSelector:@selector(coreHost:setNegotiationInterface:)]) return false;
      return [delegate coreHost:host setNegotiationInterface:data];
    case ENV_BASE(RETRO_ENVIRONMENT_GET_HW_RENDER_CONTEXT_NEGOTIATION_INTERFACE_SUPPORT): {
      struct retro_hw_render_context_negotiation_interface *query = data;
      if (query == NULL) return false;
      unsigned version = 0;
      if ([delegate respondsToSelector:@selector(coreHost:negotiationVersionForType:)]) {
        version = [delegate coreHost:host negotiationVersionForType:query->interface_type];
      }
      query->interface_version = version;
      return true;
    }
    case RETRO_ENVIRONMENT_GET_VARIABLE: {
      struct retro_variable *variable = data;
      if (variable == NULL || variable->key == NULL) return false;
      variable->value = [host->_options valueForKey:variable->key];
      return variable->value != NULL;
    }
    case RETRO_ENVIRONMENT_SET_VARIABLES:
      return ManagedOptionsDeclared(host,[host->_options declareVariables:data]);
    case RETRO_ENVIRONMENT_GET_VARIABLE_UPDATE:
      if (data != NULL) *(bool *)data = [host->_options consumeUpdate];
      return true;
    case RETRO_ENVIRONMENT_SET_VARIABLE: {
      const struct retro_variable *variable = data;
      if (variable == NULL || variable->key == NULL) return true;
      if (variable->value == NULL) return false;
      NSString *key = [NSString stringWithUTF8String:variable->key];
      NSString *value = [NSString stringWithUTF8String:variable->value];
      if (key == nil || value == nil) return false;
      return [host->_options setValue:value forKey:key persist:NO];
    }
    case RETRO_ENVIRONMENT_GET_CORE_OPTIONS_VERSION:
      if (data != NULL) *(unsigned *)data = 2;
      return true;
    case RETRO_ENVIRONMENT_SET_CORE_OPTIONS:
      return ManagedOptionsDeclared(host,[host->_options declareDefinitions:data local:NULL]);
    case RETRO_ENVIRONMENT_SET_CORE_OPTIONS_INTL: {
      const struct retro_core_options_intl *intl = data;
      if (intl == NULL) return false;
      return ManagedOptionsDeclared(host,[host->_options declareDefinitions:intl->us local:intl->local]);
    }
    case RETRO_ENVIRONMENT_SET_CORE_OPTIONS_V2:
      return ManagedOptionsDeclared(host,[host->_options declareV2:data local:NULL]);
    case RETRO_ENVIRONMENT_SET_CORE_OPTIONS_V2_INTL: {
      const struct retro_core_options_v2_intl *intl = data;
      if (intl == NULL) return false;
      return ManagedOptionsDeclared(host,[host->_options declareV2:intl->us local:intl->local]);
    }
    case RETRO_ENVIRONMENT_SET_CORE_OPTIONS_DISPLAY:
      [host->_options setDisplay:data];
      return true;
    case RETRO_ENVIRONMENT_SET_CORE_OPTIONS_UPDATE_DISPLAY_CALLBACK: {
      const struct retro_core_options_update_display_callback *callback = data;
      host->_options.updateDisplayCallback = callback != NULL ? callback->callback : NULL;
      return true;
    }
    case RETRO_ENVIRONMENT_GET_LIBRETRO_PATH:
      SetOutputString(data, host->_corePathC);
      return host->_corePathC != NULL;
    case RETRO_ENVIRONMENT_SET_FRAME_TIME_CALLBACK: {
      const struct retro_frame_time_callback *callback = data;
      if (callback == NULL) return false;
      host->_frameTime = *callback;
      host->_hasFrameTime = callback->callback != NULL;
      host->_lastFrameMicroseconds = 0;
      return true;
    }
    case RETRO_ENVIRONMENT_GET_RUMBLE_INTERFACE: {
      struct retro_rumble_interface *rumble = data;
      if (rumble == NULL) return false;
      rumble->set_rumble_state = HostRumble;
      return true;
    }
    case RETRO_ENVIRONMENT_GET_INPUT_DEVICE_CAPABILITIES:
      if (data != NULL) {
        *(uint64_t *)data = (1ull << RETRO_DEVICE_JOYPAD) | (1ull << RETRO_DEVICE_ANALOG) | (1ull << RETRO_DEVICE_POINTER);
      }
      return true;
    case RETRO_ENVIRONMENT_GET_LOG_INTERFACE: {
      struct retro_log_callback *log = data;
      if (log == NULL) return false;
      log->log = HostLog;
      return true;
    }
    case RETRO_ENVIRONMENT_GET_PERF_INTERFACE: {
      struct retro_perf_callback *perf = data;
      if (perf == NULL) return false;
      perf->get_time_usec = PerfTimeMicroseconds;
      perf->get_cpu_features = PerfCpuFeatures;
      perf->get_perf_counter = PerfCounter;
      perf->perf_register = PerfRegister;
      perf->perf_start = PerfStart;
      perf->perf_stop = PerfStop;
      perf->perf_log = PerfLog;
      return true;
    }
    case RETRO_ENVIRONMENT_GET_SAVE_DIRECTORY:
      SetOutputString(data, host->_saveDirectoryC);
      return host->_saveDirectoryC != NULL;
    case RETRO_ENVIRONMENT_SET_SYSTEM_AV_INFO: {
      const struct retro_system_av_info *info = data;
      if (info == NULL) return false;
      host->_avInfo = *info;
      if ([delegate respondsToSelector:@selector(coreHost:timingChanged:)]) {
        [delegate coreHost:host timingChanged:host->_avInfo];
      }
      return true;
    }
    case ENV_BASE(RETRO_ENVIRONMENT_SET_MEMORY_MAPS):
      [host storeMemoryMap:data];
      return true;
    case RETRO_ENVIRONMENT_SET_GEOMETRY: {
      const struct retro_game_geometry *geometry = data;
      if (geometry == NULL) return false;
      host->_avInfo.geometry.base_width = geometry->base_width;
      host->_avInfo.geometry.base_height = geometry->base_height;
      host->_avInfo.geometry.aspect_ratio = geometry->aspect_ratio;
      if ([delegate respondsToSelector:@selector(coreHost:geometryChanged:)]) {
        [delegate coreHost:host geometryChanged:host->_avInfo.geometry];
      }
      return true;
    }
    case RETRO_ENVIRONMENT_GET_USERNAME:
      SetOutputString(data, "RewindBox");
      return true;
    case RETRO_ENVIRONMENT_GET_LANGUAGE:
      if (data != NULL) *(unsigned *)data = host->_language;
      return true;
    case ENV_BASE(RETRO_ENVIRONMENT_SET_SUPPORT_ACHIEVEMENTS):
      host->_supportsAchievements = data != NULL && *(const bool *)data;
      return true;
    case ENV_BASE(RETRO_ENVIRONMENT_GET_AUDIO_VIDEO_ENABLE):
      if (data != NULL) *(int *)data = 3;
      return true;
    case ENV_BASE(RETRO_ENVIRONMENT_GET_FASTFORWARDING):
      if (data != NULL) *(bool *)data = host->_fastForwarding;
      return true;
    case ENV_BASE(RETRO_ENVIRONMENT_GET_TARGET_REFRESH_RATE):
      if (data != NULL) *(float *)data = 60.0f;
      return true;
    case ENV_BASE(RETRO_ENVIRONMENT_GET_INPUT_BITMASKS):
      return true;
    case RETRO_ENVIRONMENT_GET_MESSAGE_INTERFACE_VERSION:
      if (data != NULL) *(unsigned *)data = 1;
      return true;
    case RETRO_ENVIRONMENT_SET_MESSAGE_EXT: {
      const struct retro_message_ext *message = data;
      if (message == NULL || message->msg == NULL) return false;
      NSString *text = [NSString stringWithUTF8String:message->msg] ?: @"";
      [host appendLog:[@"[MSG] " stringByAppendingString:text]];
      if (message->target != RETRO_MESSAGE_TARGET_LOG &&
          [delegate respondsToSelector:@selector(coreHost:message:durationMilliseconds:)]) {
        [delegate coreHost:host message:text durationMilliseconds:message->duration];
      }
      return true;
    }
    case RETRO_ENVIRONMENT_GET_INPUT_MAX_USERS:
      if (data != NULL) *(unsigned *)data = LIBRETRO_MAX_PORTS;
      return true;
    case RETRO_ENVIRONMENT_SET_AUDIO_BUFFER_STATUS_CALLBACK: {
      const struct retro_audio_buffer_status_callback *callback = data;
      host->_audioStatus = callback != NULL ? callback->callback : NULL;
      return true;
    }
    case RETRO_ENVIRONMENT_SET_CONTENT_INFO_OVERRIDE:
      if (data == NULL) return true;
      [host storeContentOverrides:data];
      return true;
    case RETRO_ENVIRONMENT_GET_GAME_INFO_EXT:
      if (data == NULL || !host->_gameInfoExtReady) return false;
      *(const struct retro_game_info_ext **)data = &host->_gameInfoExt;
      return true;
    case ENV_BASE(RETRO_ENVIRONMENT_GET_THROTTLE_STATE): {
      struct retro_throttle_state *throttle = data;
      if (throttle == NULL) return false;
      throttle->mode = host->_fastForwarding ? RETRO_THROTTLE_FAST_FORWARD : RETRO_THROTTLE_VSYNC;
      throttle->rate = (float)(host->_avInfo.timing.fps * (host->_fastForwarding ? 3.0 : 1.0));
      return true;
    }
    case ENV_BASE(RETRO_ENVIRONMENT_GET_SAVESTATE_CONTEXT):
      if (data != NULL) *(enum retro_savestate_context *)data = RETRO_SAVESTATE_CONTEXT_NORMAL;
      return true;
    case ENV_BASE(RETRO_ENVIRONMENT_GET_CURRENT_SOFTWARE_FRAMEBUFFER): {
      // Zero copy: the frame drawn straight into memory the presenter hands to the GPU as it is.
      struct retro_framebuffer *framebuffer = data;
      if (framebuffer == NULL ||
          ![delegate respondsToSelector:@selector(coreHost:softwareFramebufferWithWidth:height:format:pitch:)]) {
        return false;
      }
      size_t pitch = 0;
      void *memory = [delegate coreHost:host
            softwareFramebufferWithWidth:framebuffer->width
                                  height:framebuffer->height
                                  format:host->_pixelFormat
                                   pitch:&pitch];
      if (memory == NULL) return false;
      framebuffer->data = memory;
      framebuffer->pitch = pitch;
      framebuffer->format = host->_pixelFormat;
      framebuffer->memory_flags = RETRO_MEMORY_TYPE_CACHED;
      return true;
    }
    case RETRO_ENVIRONMENT_GET_JIT_CAPABLE:
      if (data != NULL) *(bool *)data = host->_jitCapable;
      return true;
    case RETRO_ENVIRONMENT_SET_SERIALIZATION_QUIRKS:
      if (data != NULL) host->_serializationQuirks = *(const uint64_t *)data;
      return true;
    default:
      return false;
  }
}

#pragma mark - Core loading

- (BOOL)jitCapable {
  return _jitCapable;
}

- (BOOL)loadCore:(NSError **)error {
  [self resetTelemetryCounters];
  if (gActiveHost != nil && gActiveHost != self) {
    if (error) *error = HostError(LibretroHostErrorCoreIncompatible, @"another libretro core is still loaded");
    return NO;
  }
  if (![[NSFileManager defaultManager] fileExistsAtPath:_corePath]) {
    if (error) *error = HostError(LibretroHostErrorCoreMissing, _corePath);
    return NO;
  }
  _library = dlopen(_corePath.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
  if (_library == NULL) {
    const char *reason = dlerror();
    if (error) *error = HostError(LibretroHostErrorCoreUnloadable, reason ? @(reason) : _corePath);
    return NO;
  }
#define LOAD_SYMBOL(name)                                                                          \
  do {                                                                                             \
    *(void **)(&_symbols.name) = dlsym(_library, #name);                                           \
    if (_symbols.name == NULL) {                                                                   \
      if (error) *error = HostError(LibretroHostErrorCoreIncompatible, @"missing symbol " @ #name); \
      dlclose(_library);                                                                           \
      _library = NULL;                                                                             \
      return NO;                                                                                   \
    }                                                                                              \
  } while (0)
  LOAD_SYMBOL(retro_init);
  LOAD_SYMBOL(retro_deinit);
  LOAD_SYMBOL(retro_api_version);
  LOAD_SYMBOL(retro_get_system_info);
  LOAD_SYMBOL(retro_get_system_av_info);
  LOAD_SYMBOL(retro_set_environment);
  LOAD_SYMBOL(retro_set_video_refresh);
  LOAD_SYMBOL(retro_set_audio_sample);
  LOAD_SYMBOL(retro_set_audio_sample_batch);
  LOAD_SYMBOL(retro_set_input_poll);
  LOAD_SYMBOL(retro_set_input_state);
  LOAD_SYMBOL(retro_reset);
  LOAD_SYMBOL(retro_run);
  LOAD_SYMBOL(retro_serialize_size);
  LOAD_SYMBOL(retro_serialize);
  LOAD_SYMBOL(retro_unserialize);
  LOAD_SYMBOL(retro_cheat_reset);
  LOAD_SYMBOL(retro_cheat_set);
  LOAD_SYMBOL(retro_load_game);
  LOAD_SYMBOL(retro_unload_game);
  LOAD_SYMBOL(retro_get_memory_data);
  LOAD_SYMBOL(retro_get_memory_size);
#undef LOAD_SYMBOL
  unsigned version = _symbols.retro_api_version();
  if (version != RETRO_API_VERSION) {
    if (error) {
      *error = HostError(LibretroHostErrorCoreIncompatible,
                         [NSString stringWithFormat:@"libretro API %u, expected %u", version, RETRO_API_VERSION]);
    }
    dlclose(_library);
    _library = NULL;
    return NO;
  }
  // The JIT answer for this open (RewindBox's code arena handed to a core
  // that exports its install function), before any core option is read.
  BOOL (^libraryOpened)(void *, BOOL) = self.libraryOpened;
  if (libraryOpened != nil) _jitCapable = libraryOpened(_library, _jitCapable);
  struct retro_system_info info;
  memset(&info, 0, sizeof(info));
  _symbols.retro_get_system_info(&info);
  _libraryName = info.library_name ? ([NSString stringWithUTF8String:info.library_name] ?: @"") : @"";
  if (_libraryName.length == 0) _libraryName = _corePath.lastPathComponent.stringByDeletingPathExtension;
  _libraryVersion = info.library_version ? ([NSString stringWithUTF8String:info.library_version] ?: @"") : @"";
  NSMutableSet<NSString *> *extensions = [NSMutableSet set];
  if (info.valid_extensions != NULL) {
    NSString *list = [NSString stringWithUTF8String:info.valid_extensions] ?: @"";
    for (NSString *extension in [list componentsSeparatedByString:@"|"]) {
      if (extension.length > 0) [extensions addObject:extension.lowercaseString];
    }
  }
  _validExtensions = [extensions copy];
  _needFullpath = info.need_fullpath;
  _blockExtract = info.block_extract;

  NSString *folder = SafeFolderName(_libraryName);
  _saveDirectory = [_saveRoot stringByAppendingPathComponent:folder];
  _stateDirectory = [_stateRoot stringByAppendingPathComponent:folder];
  NSFileManager *files = [NSFileManager defaultManager];
  for (NSString *directory in @[ _systemDirectory, _saveDirectory, _stateDirectory, _optionsDirectory, _cacheDirectory ]) {
    [files createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];
  }
  _corePathC = strdup(_corePath.fileSystemRepresentation);
  _systemDirectoryC = strdup(_systemDirectory.fileSystemRepresentation);
  _saveDirectoryC = strdup(_saveDirectory.fileSystemRepresentation);
  NSString *optionsPath = [_optionsDirectory stringByAppendingPathComponent:[folder stringByAppendingPathExtension:@"json"]];
  NSString *gameOptionsPath = [[_optionsDirectory stringByAppendingPathComponent:@"Games"]
      stringByAppendingPathComponent:[folder stringByAppendingPathExtension:@"json"]];
  _options = [[LibretroCoreOptions alloc] initWithStorePath:optionsPath
                                              gameStorePath:gameOptionsPath
                                                    gameKey:self.optionsGameKey];
  __weak LibretroCoreHost *weakHost = self;
  _options.valueAllowed = ^BOOL(NSString *key, NSString *value) {
    LibretroCoreHost *host = weakHost;
    return host != nil && (!host.hardcoreRestrictionsEnabled || [host hardcoreAllowsOption:key value:value]);
  };
  _hardcoreOptionsChecked = NO;
  _managedFBNeoOptions = nil;
  _fbneoCheatsNeedRestart = NO;
  _fbneoImportedPath = nil;
  _fbneoStagedDriver = nil;
  _fbneoManagedDriverReady = NO;
  _fbneoExplicitCheatsEnabled = NO;
  if ([self isFBNeoCore]) {
    // These C exports and the 260-byte path capacity were checked against
    // the delivered FBNeo binary. The core overwrites the path during load;
    // the environment guard below restores it before its first cheat parse.
    _fbneoCheatPathExport = (char *)dlsym(_library,"szAppCheatsPath");
    _fbneoCheatMaster = (bool *)dlsym(_library,"bCheatsAllowed");
    _fbneoCheatUpdate = (int (*)(void))dlsym(_library,"CheatUpdate");
    _fbneoPrivateCheatDirectory = [NSTemporaryDirectory() stringByAppendingPathComponent:
      [@"NFC-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    if (!_fbneoCheatPathExport || !_fbneoCheatMaster || !_fbneoCheatUpdate ||
        [_fbneoPrivateCheatDirectory lengthOfBytesUsingEncoding:NSUTF8StringEncoding] + 1 + 64 + 5 >= 260 ||
        ![NSFileManager.defaultManager createDirectoryAtPath:_fbneoPrivateCheatDirectory withIntermediateDirectories:YES attributes:nil error:error]) {
      if (error && !*error) *error = HostError(LibretroHostErrorCoreIncompatible,@"FBNeo native cheat isolation is unavailable");
      return NO;
    }
    [self enforceManagedFBNeoCheatPath];
  }
  // Before retro_set_environment and retro_init: DeSmuME reads its options
  // only in retro_init. Locked values come last so they win.
  NSDictionary<NSString *, NSString *> *initialDefaults = self.initialOptionDefaults;
  NSDictionary<NSString *, NSString *> *initialOverrides = self.initialSessionOverrides;
  NSDictionary<NSString *, NSString *> *lockedOverrides = self.lockedSessionOverrides;
  if (initialDefaults.count > 0) [_options applyDefaults:initialDefaults];
  if (initialOverrides.count > 0) [_options applySessionOverrides:initialOverrides];
  if (lockedOverrides.count > 0) [_options lockSessionOverrides:lockedOverrides];
  NSString *loadedCoreID = _corePath.lastPathComponent.stringByDeletingPathExtension;
  BOOL managesPSPCheats = [loadedCoreID isEqual:@"ppsspp"] || [loadedCoreID isEqual:@"ppsspp_libretro"];
  if (managesPSPCheats) {
    // A previous PPSSPP .ini and a stored core/game option may both say
    // enabled. Every session starts off before the core can read either one.
    // Only the explicit validated-code path below may change this override.
    [_options lockSessionOverrides:@{@"ppsspp_cheats":@"disabled"}];
  }

  gActiveHost = self;
  _symbols.retro_set_environment(HostEnvironment);
  void (^optionsDeclared)(LibretroCoreOptions *) = self.optionsDeclared;
  if (optionsDeclared != nil) optionsDeclared(_options);
  if (managesPSPCheats) [_options applySessionOverrides:@{@"ppsspp_cheats":@"disabled"}];
  if ([self isFBNeoCore]) {
    for (LibretroCoreOption *option in _options.options)
      if ([_managedFBNeoOptions containsObject:option.key])
        [_options applySessionOverrides:@{option.key:option.values.firstObject}];
  }
  _symbols.retro_init();
  // The video, audio and input callbacks after retro_init, as RetroArch sets them
  // (runloop.c, core_init_libretro_cbs): Mesen dereferences its console, created in
  // retro_init, in retro_set_video_refresh and the audio and input setters.
  _symbols.retro_set_video_refresh(HostVideoRefresh);
  _symbols.retro_set_audio_sample(HostAudioSample);
  _symbols.retro_set_audio_sample_batch(HostAudioSampleBatch);
  _symbols.retro_set_input_poll(HostInputPoll);
  _symbols.retro_set_input_state(HostInputState);
  _coreInitialized = YES;
  [self appendLog:[NSString stringWithFormat:@"[HOST] loaded %@ %@", _libraryName, _libraryVersion]];
  return YES;
}

#pragma mark - Content

- (BOOL)contentNeedsFullpathForExtension:(NSString *)extension {
  for (unsigned index = 0; index < _contentOverrideCount; index++) {
    const char *list = _contentOverrides[index].extensions;
    if (list == NULL) continue;
    NSString *extensions = [NSString stringWithUTF8String:list] ?: @"";
    for (NSString *candidate in [extensions componentsSeparatedByString:@"|"]) {
      if ([candidate.lowercaseString isEqualToString:extension]) return _contentOverrides[index].need_fullpath;
    }
  }
  return _needFullpath;
}

- (BOOL)loadContentAtPath:(NSString *)path error:(NSError **)error {
  if (!_coreInitialized) {
    if (error) *error = HostError(LibretroHostErrorCoreUnloadable, @"core not loaded");
    return NO;
  }
  NSFileManager *files = [NSFileManager defaultManager];
  if (![files fileExistsAtPath:path]) {
    if (error) *error = HostError(LibretroHostErrorContentMissing, path);
    return NO;
  }
  _contentName = path.lastPathComponent.stringByDeletingPathExtension;
  NSString *contentPath = path;
  NSString *extension = path.pathExtension.lowercaseString;
  BOOL archive = [extension isEqualToString:@"zip"] || [extension isEqualToString:@"7z"];
  if (archive && !_blockExtract && ![_validExtensions containsObject:extension]) {
    if (![extension isEqualToString:@"zip"]) {
      if (error) *error = HostError(LibretroHostErrorContentUnsupported, extension);
      return NO;
    }
    NSString *directory = [[_cacheDirectory stringByAppendingPathComponent:@"Content"]
        stringByAppendingPathComponent:SafeFolderName(_contentName)];
    [files removeItemAtPath:directory error:nil];
    NSMutableSet<NSString *> *wanted = [_validExtensions mutableCopy];
    [wanted removeObject:@"zip"];
    [wanted removeObject:@"7z"];
    NSError *zipError = nil;
    NSString *extracted = [LibretroZipReader extractContentFromArchive:path
                                                            extensions:wanted
                                                           toDirectory:directory
                                                                 error:&zipError];
    if (extracted == nil) {
      if (error) *error = HostError(LibretroHostErrorContentUnsupported, zipError.localizedDescription);
      return NO;
    }
    contentPath = extracted;
    extension = extracted.pathExtension.lowercaseString;
  }
  BOOL fullpath = [self contentNeedsFullpathForExtension:extension];
  _contentData = nil;
  if (!fullpath) {
    NSError *readError = nil;
    _contentData = [NSData dataWithContentsOfFile:contentPath options:NSDataReadingMappedIfSafe error:&readError];
    if (_contentData == nil) {
      if (error) *error = HostError(LibretroHostErrorContentMissing, readError.localizedDescription ?: contentPath);
      return NO;
    }
  }
  [self prepareGameInfoExtForPath:contentPath extension:extension];
  struct retro_game_info game;
  memset(&game, 0, sizeof(game));
  game.path = contentPath.fileSystemRepresentation;
  game.data = _contentData.bytes;
  game.size = _contentData.length;
  game.meta = NULL;
  if ([self isFBNeoCore]) {
    _fbneoStagedDriver = nil;
    _fbneoManagedDriverReady = NO;
    _fbneoExplicitCheatsEnabled = NO;
    _fbneoCheatsNeedRestart = NO;
    for (NSString *entry in [files contentsOfDirectoryAtPath:_fbneoPrivateCheatDirectory error:nil])
      [files removeItemAtPath:[_fbneoPrivateCheatDirectory stringByAppendingPathComponent:entry] error:nil];
    [self enforceManagedFBNeoCheatPath];
  }
  _fbneoLoadingContent = [self isFBNeoCore];
  BOOL accepted = _symbols.retro_load_game(&game);
  _fbneoLoadingContent = NO;
  [self enforceManagedFBNeoCheatPath];
  [self setFBNeoCheatsMasterEnabled:NO];
  if (!accepted) {
    _gameInfoExtReady = NO;
    if (error) *error = HostError(LibretroHostErrorContentRejected, contentPath.lastPathComponent);
    return NO;
  }
  _contentLoaded = YES;
  _loadedContentPath = [contentPath copy];
  memset(&_avInfo, 0, sizeof(_avInfo));
  _symbols.retro_get_system_av_info(&_avInfo);
  if (_avInfo.timing.fps <= 0) _avInfo.timing.fps = 60.0;
  if (_avInfo.timing.sample_rate <= 0) _avInfo.timing.sample_rate = 44100.0;
  _saveRAMPath = [_saveDirectory stringByAppendingPathComponent:[_contentName stringByAppendingPathExtension:@"srm"]];
  [self loadMemory:RETRO_MEMORY_SAVE_RAM fromPath:_saveRAMPath];
  [self loadMemory:RETRO_MEMORY_RTC
          fromPath:[_saveDirectory stringByAppendingPathComponent:[_contentName stringByAppendingPathExtension:@"rtc"]]];
  [self appendLog:[NSString stringWithFormat:@"[HOST] content %@ %ux%u %.3f fps %.0f Hz", contentPath.lastPathComponent,
                                             _avInfo.geometry.base_width, _avInfo.geometry.base_height,
                                             _avInfo.timing.fps, _avInfo.timing.sample_rate]];
  return YES;
}

- (void)prepareGameInfoExtForPath:(NSString *)path extension:(NSString *)extension {
  [self freeGameInfoStrings];
  _gameInfoStrings[0] = strdup(path.fileSystemRepresentation);
  _gameInfoStrings[1] = strdup(path.stringByDeletingLastPathComponent.fileSystemRepresentation);
  _gameInfoStrings[2] = strdup((path.lastPathComponent.stringByDeletingPathExtension ?: @"").UTF8String);
  _gameInfoStrings[3] = strdup((extension ?: @"").UTF8String);
  memset(&_gameInfoExt, 0, sizeof(_gameInfoExt));
  _gameInfoExt.full_path = _gameInfoStrings[0];
  _gameInfoExt.dir = _gameInfoStrings[1];
  _gameInfoExt.name = _gameInfoStrings[2];
  _gameInfoExt.ext = _gameInfoStrings[3];
  _gameInfoExt.data = _contentData.bytes;
  _gameInfoExt.size = _contentData.length;
  _gameInfoExt.file_in_archive = false;
  _gameInfoExt.persistent_data = _contentData != nil;
  _gameInfoExtReady = YES;
}

- (void)freeGameInfoStrings {
  for (unsigned index = 0; index < 5; index++) {
    free(_gameInfoStrings[index]);
    _gameInfoStrings[index] = NULL;
  }
  _gameInfoExtReady = NO;
}

- (void)storeContentOverrides:(const struct retro_system_content_info_override *)overrides {
  [self freeContentOverrides];
  unsigned count = 0;
  while (overrides[count].extensions != NULL) count++;
  if (count == 0) return;
  _contentOverrides = calloc(count, sizeof(*_contentOverrides));
  if (_contentOverrides == NULL) return;
  for (unsigned index = 0; index < count; index++) {
    _contentOverrides[index] = overrides[index];
    _contentOverrides[index].extensions = strdup(overrides[index].extensions);
  }
  _contentOverrideCount = count;
}

- (void)freeContentOverrides {
  for (unsigned index = 0; index < _contentOverrideCount; index++) free((void *)_contentOverrides[index].extensions);
  free(_contentOverrides);
  _contentOverrides = NULL;
  _contentOverrideCount = 0;
}

- (void)storeMemoryMap:(const struct retro_memory_map *)map {
  [self freeMemoryDescriptors];
  if (map == NULL || map->descriptors == NULL || map->num_descriptors == 0) return;
  _memoryDescriptors = calloc(map->num_descriptors, sizeof(struct retro_memory_descriptor));
  if (_memoryDescriptors == NULL) return;
  for (unsigned index = 0; index < map->num_descriptors; index++) {
    _memoryDescriptors[index] = map->descriptors[index];
    if (map->descriptors[index].addrspace != NULL) {
      _memoryDescriptors[index].addrspace = strdup(map->descriptors[index].addrspace);
    }
  }
  _memoryDescriptorCount = map->num_descriptors;
}

- (void)freeMemoryDescriptors {
  for (unsigned index = 0; index < _memoryDescriptorCount; index++) free((void *)_memoryDescriptors[index].addrspace);
  free(_memoryDescriptors);
  _memoryDescriptors = NULL;
  _memoryDescriptorCount = 0;
}

- (const struct retro_memory_descriptor *)memoryDescriptors:(unsigned *)count {
  if (count != NULL) *count = _memoryDescriptorCount;
  return _memoryDescriptors;
}

- (void *)memoryDataForIdentifier:(unsigned)identifier size:(size_t *)size {
  if (!_contentLoaded) {
    if (size != NULL) *size = 0;
    return NULL;
  }
  if (size != NULL) *size = _symbols.retro_get_memory_size(identifier);
  return _symbols.retro_get_memory_data(identifier);
}

#pragma mark - Save RAM

- (void)loadMemory:(unsigned)identifier fromPath:(NSString *)path {
  size_t size = _symbols.retro_get_memory_size(identifier);
  void *memory = _symbols.retro_get_memory_data(identifier);
  if (size == 0 || memory == NULL) return;
  NSData *file = [NSData dataWithContentsOfFile:path];
  if (file == nil) return;
  NSData *payload = [LibretroStateCodec decompressRzipIfNeeded:file error:nil];
  if (payload == nil) return;
  memcpy(memory, payload.bytes, MIN(size, payload.length));
  [self appendLog:[NSString stringWithFormat:@"[HOST] restored %@", path.lastPathComponent]];
}

- (BOOL)writeMemory:(unsigned)identifier toPath:(NSString *)path error:(NSError **)error {
  size_t size = _symbols.retro_get_memory_size(identifier);
  void *memory = _symbols.retro_get_memory_data(identifier);
  if (size == 0 || memory == NULL) return YES;
  NSData *payload = [NSData dataWithBytes:memory length:size];
  NSError *writeError = nil;
  if (![payload writeToFile:path options:NSDataWritingAtomic error:&writeError]) {
    if (error) *error = HostError(LibretroHostErrorSaveFailed, writeError.localizedDescription ?: path);
    return NO;
  }
  return YES;
}

- (BOOL)flushSaveRAM:(NSError **)error {
  if (!_contentLoaded || _saveRAMPath == nil) return YES;
  if (![self writeMemory:RETRO_MEMORY_SAVE_RAM toPath:_saveRAMPath error:error]) return NO;
  NSString *rtc = [_saveDirectory stringByAppendingPathComponent:[_contentName stringByAppendingPathExtension:@"rtc"]];
  return [self writeMemory:RETRO_MEMORY_RTC toPath:rtc error:error];
}

#pragma mark - Running

- (void)hardwareContextReset {
  if (_usesHardwareRendering && _hwRender.context_reset != NULL) _hwRender.context_reset();
}

- (void)hardwareContextDestroy {
  if (_usesHardwareRendering && _hwRender.context_destroy != NULL) _hwRender.context_destroy();
}

- (void)rb_setLiveTelemetryActive:(BOOL)active {
  atomic_store_explicit(&_liveTelemetryActive, active, memory_order_relaxed);
}

- (void)resetTelemetryCounters {
  [self rb_setLiveTelemetryActive:NO];
  os_unfair_lock_lock(&_telemetryLock);
  memset(_perfCounters, 0, sizeof(_perfCounters));
  _perfCounterCount = 0;
  _perfCounterRejected = 0;
  memset(_retroRunMsSamples, 0, sizeof(_retroRunMsSamples));
  _retroRunSampleCount = 0;
  _retroRunTotalMs = 0.0;
  _retroRunMaxMs = 0.0;
  _retroRunCalls = 0;
  _videoNewFrames = 0;
  _videoDupFrames = 0;
  _videoHwFrames = 0;
  _audioProducedFrames = 0;
  _audioBatches = 0;
  _inputPollCalls = 0;
  os_unfair_lock_unlock(&_telemetryLock);
}

- (NSDictionary<NSString *, id> *)snapshotTelemetryAndResetDeltas {
  LibretroPerfReading readings[LIBRETRO_MAX_PERF_COUNTERS];
  NSUInteger readingCount = 0;
  double samples[LIBRETRO_RUN_SAMPLE_CAP];
  NSUInteger sampleCount = 0;

  os_unfair_lock_lock(&_telemetryLock);
  const NSUInteger perfCount = _perfCounterCount;
  const NSUInteger perfRejected = _perfCounterRejected;
  for (NSUInteger i = 0; i < perfCount; i++) {
    LibretroPerfEntry *entry = &_perfCounters[i];
    struct retro_perf_counter *c = entry->counter;
    if (c == NULL) continue;
    LibretroPerfReading *reading = &readings[readingCount++];
    CopyPerfReading(c, reading);
    reading->deltaTicks = reading->totalTicks >= entry->lastTotal
        ? reading->totalTicks - entry->lastTotal : reading->totalTicks;
    reading->deltaCalls = reading->callCnt >= entry->lastCallCount
        ? reading->callCnt - entry->lastCallCount : reading->callCnt;
    entry->lastTotal = reading->totalTicks;
    entry->lastCallCount = reading->callCnt;
  }

  sampleCount = _retroRunSampleCount;
  if (sampleCount > 0) {
    memcpy(samples, _retroRunMsSamples, sampleCount * sizeof(double));
  }
  const uint64_t runCalls = _retroRunCalls;
  const double runTotalMs = _retroRunTotalMs;
  const double runMaxMs = _retroRunMaxMs;
  const uint64_t vidNew = _videoNewFrames;
  const uint64_t vidDup = _videoDupFrames;
  const uint64_t vidHw = _videoHwFrames;
  const uint64_t audFrames = _audioProducedFrames;
  const uint64_t audBatches = _audioBatches;
  const uint64_t inPolls = _inputPollCalls;

  _retroRunSampleCount = 0;
  _retroRunTotalMs = 0.0;
  _retroRunMaxMs = 0.0;
  _retroRunCalls = 0;
  _videoNewFrames = 0;
  _videoDupFrames = 0;
  _videoHwFrames = 0;
  _audioProducedFrames = 0;
  _audioBatches = 0;
  _inputPollCalls = 0;
  os_unfair_lock_unlock(&_telemetryLock);

  NSMutableArray<NSDictionary<NSString *, id> *> *perfItems = [NSMutableArray arrayWithCapacity:readingCount];
  for (NSUInteger i = 0; i < readingCount; i++) {
    const LibretroPerfReading *reading = &readings[i];
    NSString *ident = [NSString stringWithUTF8String:reading->ident] ?: @"counter";
    [perfItems addObject:@{
      @"name": ident,
      @"calls_delta": @(reading->deltaCalls),
      @"calls_total": @(reading->callCnt),
      @"delta_ms": @(round((double)LibretroMachTicksToNs(reading->deltaTicks) / 1e3) / 1e3),
      @"total_ms": @(round((double)LibretroMachTicksToNs(reading->totalTicks) / 1e3) / 1e3),
    }];
  }

  double p50 = 0.0, p95 = 0.0, p99 = 0.0;
  if (sampleCount > 0) {
    for (NSUInteger i = 1; i < sampleCount; i++) {
      double key = samples[i];
      NSInteger j = (NSInteger)i - 1;
      while (j >= 0 && samples[j] > key) {
        samples[j + 1] = samples[j];
        j--;
      }
      samples[j + 1] = key;
    }
    p50 = samples[(sampleCount - 1) * 50 / 100];
    p95 = samples[(sampleCount - 1) * 95 / 100];
    p99 = samples[(sampleCount - 1) * 99 / 100];
  }
  double meanMs = runCalls > 0 ? (runTotalMs / (double)runCalls) : 0.0;
  BOOL perfAvailable = perfItems.count > 0;
  NSString *metricSource = perfAvailable ? @"libretro_perf" : @"libretro_bridge";

  return @{
    @"metric_source": metricSource,
    @"perf_available": @(perfAvailable),
    @"perf_counters_registered": @(perfItems.count),
    @"perf_counters_rejected": @(perfRejected),
    @"perf_counters": perfItems,
    @"bridge": @{
      @"retro_run_calls": @(runCalls),
      @"retro_run_mean_ms": @(round(meanMs * 1000.0) / 1000.0),
      @"retro_run_p50_ms": @(round(p50 * 1000.0) / 1000.0),
      @"retro_run_p95_ms": @(round(p95 * 1000.0) / 1000.0),
      @"retro_run_p99_ms": @(round(p99 * 1000.0) / 1000.0),
      @"retro_run_max_ms": @(round(runMaxMs * 1000.0) / 1000.0),
      @"video_new_frames": @(vidNew),
      @"video_dup_frames": @(vidDup),
      @"video_hw_frames": @(vidHw),
      @"audio_frames": @(audFrames),
      @"audio_batches": @(audBatches),
      @"input_polls": @(inPolls),
    },
  };
}

- (void)runFrame {
  if (!_contentLoaded) return;
  if (_hasFrameTime) {
    uint64_t now = MonotonicMicroseconds();
    retro_usec_t reference = _frameTime.reference > 0 ? _frameTime.reference
                                                       : (retro_usec_t)(1000000.0 / _avInfo.timing.fps);
    retro_usec_t delta = _lastFrameMicroseconds == 0 ? reference : (retro_usec_t)(now - _lastFrameMicroseconds);
    if (delta < reference / 4 || delta > reference * 4) delta = reference;
    _lastFrameMicroseconds = now;
    _frameTime.callback(delta);
  }
  if (_audioStatus != NULL) {
    unsigned occupancy = 50;
    id<LibretroCoreHostDelegate> delegate = _delegate;
    if ([delegate respondsToSelector:@selector(audioBufferOccupancyForCoreHost:)]) {
      occupancy = MIN(100u, [delegate audioBufferOccupancyForCoreHost:self]);
    }
    _audioStatus(true, occupancy, occupancy < 25);
  }
  _audioCount = 0;
  _frameSerial++;
  _polledThisFrame = NO;
  [self enforceManagedFBNeoCheatPath];
  [self setFBNeoCheatsMasterEnabled:_fbneoExplicitCheatsEnabled];
  const bool sampling = atomic_load_explicit(&_liveTelemetryActive, memory_order_relaxed);
  const uint64_t runStart = sampling ? mach_absolute_time() : 0;
  _symbols.retro_run();
  if (sampling && atomic_load_explicit(&_liveTelemetryActive, memory_order_relaxed)) {
    const double runMs = (double)LibretroMachTicksToNs(mach_absolute_time() - runStart) / 1e6;
    os_unfair_lock_lock(&_telemetryLock);
    _retroRunCalls++;
    _retroRunTotalMs += runMs;
    if (runMs > _retroRunMaxMs) _retroRunMaxMs = runMs;
    if (_retroRunSampleCount < LIBRETRO_RUN_SAMPLE_CAP) {
      _retroRunMsSamples[_retroRunSampleCount++] = runMs;
    }
    os_unfair_lock_unlock(&_telemetryLock);
  }
  [self setFBNeoCheatsMasterEnabled:_fbneoExplicitCheatsEnabled];
  if (_audioCount > 0) [_delegate coreHost:self audioFrames:_audioBuffer count:_audioCount];
}

- (void)resetContent {
  if (_contentLoaded) _symbols.retro_reset();
}

#pragma mark - Save states

- (NSString *)statePathForSlot:(NSInteger)slot {
  NSString *name = _contentName ?: @"content";
  NSString *extension = slot <= 0 ? @"state" : [NSString stringWithFormat:@"state%ld", (long)slot];
  return [_stateDirectory stringByAppendingPathComponent:[name stringByAppendingPathExtension:extension]];
}

- (NSData *)serializeState:(NSError **)error {
  if (!_contentLoaded) {
    if (error) *error = HostError(LibretroHostErrorStateUnavailable, @"no content");
    return nil;
  }
  size_t size = _symbols.retro_serialize_size();
  if (size == 0) {
    if (error) *error = HostError(LibretroHostErrorStateUnavailable, @"core does not serialize");
    return nil;
  }
  NSMutableData *state = [NSMutableData dataWithLength:size];
  if (!_symbols.retro_serialize(state.mutableBytes, size)) {
    if (error) *error = HostError(LibretroHostErrorStateUnavailable, @"retro_serialize failed");
    return nil;
  }
  return state;
}

- (BOOL)unserializeState:(NSData *)state error:(NSError **)error {
  if (self.hardcoreRestrictionsEnabled) {
    if (error) *error = HostError(LibretroHostErrorStateRejected, @"Hardcore blocks state restoration");
    return NO;
  }
  if (!_contentLoaded || state.length == 0) {
    if (error) *error = HostError(LibretroHostErrorStateRejected, @"no content or empty state");
    return NO;
  }
  if (!_symbols.retro_unserialize(state.bytes, state.length)) {
    if (error) *error = HostError(LibretroHostErrorStateRejected, @"retro_unserialize failed");
    return NO;
  }
  return YES;
}

- (BOOL)saveStateToSlot:(NSInteger)slot error:(NSError **)error {
  NSData *state = [self serializeState:error];
  if (state == nil) return NO;
  NSData *container = [LibretroStateCodec containerForCoreState:state];
  NSError *writeError = nil;
  if (![container writeToFile:[self statePathForSlot:slot] options:NSDataWritingAtomic error:&writeError]) {
    if (error) *error = HostError(LibretroHostErrorSaveFailed, writeError.localizedDescription);
    return NO;
  }
  return YES;
}

- (BOOL)loadStateFromSlot:(NSInteger)slot error:(NSError **)error {
  if (self.hardcoreRestrictionsEnabled) {
    if (error) *error = HostError(LibretroHostErrorStateRejected, @"Hardcore blocks state restoration");
    return NO;
  }
  NSData *file = [NSData dataWithContentsOfFile:[self statePathForSlot:slot]];
  if (file == nil) {
    if (error) *error = HostError(LibretroHostErrorStateUnavailable, @"no state in slot");
    return NO;
  }
  NSError *decodeError = nil;
  NSData *state = [LibretroStateCodec coreStateFromFileData:file error:&decodeError];
  if (state == nil) {
    if (error) *error = HostError(LibretroHostErrorStateRejected, decodeError.localizedDescription);
    return NO;
  }
  return [self unserializeState:state error:error];
}

#pragma mark - Disk control and cheats

- (BOOL)supportsDiskControl {
  return _hasDisk && _disk.get_num_images != NULL && _disk.set_image_index != NULL;
}

- (unsigned)diskCount {
  return self.supportsDiskControl ? _disk.get_num_images() : 0;
}

- (unsigned)diskIndex {
  return self.supportsDiskControl && _disk.get_image_index != NULL ? _disk.get_image_index() : 0;
}

- (BOOL)selectDisk:(unsigned)index {
  if (!self.supportsDiskControl || index >= self.diskCount) return NO;
  if (_disk.set_eject_state != NULL) _disk.set_eject_state(true);
  bool selected = _disk.set_image_index(index);
  if (_disk.set_eject_state != NULL) _disk.set_eject_state(false);
  return selected;
}

- (NSString *)labelForDisk:(unsigned)index {
  if (_disk.get_image_label == NULL) return nil;
  char label[256] = {0};
  if (!_disk.get_image_label(index, label, sizeof(label)) || label[0] == '\0') return nil;
  return [NSString stringWithUTF8String:label];
}

- (BOOL)isFBNeoCore {
  NSString *identifier = _corePath.lastPathComponent.stringByDeletingPathExtension;
  return [identifier isEqual:@"fbneo"] || [identifier isEqual:@"fbneo_libretro"];
}
- (void)enforceManagedFBNeoCheatPath {
  if (!_fbneoCheatPathExport || !_fbneoPrivateCheatDirectory) return;
  NSString *path = [_fbneoPrivateCheatDirectory stringByAppendingString:@"/"];
  const char *bytes = path.fileSystemRepresentation;
  size_t length = strlen(bytes);
  if (length + 64 + 5 >= 260) return;
  memcpy(_fbneoCheatPathExport,bytes,length + 1);
  if (!_fbneoExplicitCheatsEnabled) [self setFBNeoCheatsMasterEnabled:NO];
}
- (void)setFBNeoCheatsMasterEnabled:(BOOL)enabled {
  if (!_fbneoCheatMaster) return;
  if (self.hardcoreRestrictionsEnabled) enabled = NO;
  *_fbneoCheatMaster = enabled;
  // CheatApply reads a cached bCheatsEnabled flag. Updating the exported
  // master alone does not stop a previously active write on the next frame.
  if (!enabled && _fbneoCheatUpdate) _fbneoCheatUpdate();
}
- (void)stageManagedFBNeoCheatsForCurrentDriver {
  if (!_fbneoCheatPathExport || (!_fbneoLoadingContent && !_contentLoaded)) return;
  uint32_t *active = (uint32_t *)dlsym(_library,"nBurnDrvActive");
  uint32_t *count = (uint32_t *)dlsym(_library,"nBurnDrvCount");
  char *(*driverText)(uint32_t) = (char *(*)(uint32_t))dlsym(_library,"BurnDrvGetTextA");
  if (!active || !count || *active >= *count || !driverText) return;
  const char *name = driverText(0);
  if (!name || !strnlen(name,65) || strnlen(name,65) > 64) return;
  NSString *driver = [NSString stringWithUTF8String:name];
  if ([driver isEqual:_fbneoStagedDriver]) return;
  _fbneoStagedDriver = driver;
  _fbneoManagedDriverReady = NO;
  NSFileManager *files = NSFileManager.defaultManager;
  // No parent INI, DAT, VCT or unresolved include can enter this session.
  for (NSString *entry in [files contentsOfDirectoryAtPath:_fbneoPrivateCheatDirectory error:nil])
    [files removeItemAtPath:[_fbneoPrivateCheatDirectory stringByAppendingPathComponent:entry] error:nil];
  uint32_t (*hardwareCode)(void) = (uint32_t (*)(void))dlsym(_library,"BurnDrvGetHardwareCode");
  if (!hardwareCode) return;
  uint32_t family = hardwareCode() & 0x7FFF0000;
  // These families delegate Game Genie read overrides to their console
  // implementation. Numeric CPU tuples are not that native format.
  if (family == 0x1E000000 || family == 0x1F000000 || family == 0x22000000) return;
  NSDictionary *identity=@{@"system":@"arcade",@"identities":@[@{@"type":@"romset",@"scheme":@"fbneo-driver-name",@"value":driver}]};
  NSUInteger installed=0;
  for (NSDictionary *selection in [NeoUnifiedCheatCatalog.sharedCatalog installedProgramsForIdentity:identity]) {
    for (NSDictionary *program in selection[@"programs"]) {
      if (installed>=4096) break;
      if ([LibretroCheats canInstallFBNeoPrograms:@[program] game:selection[@"game"]]) {
        if ([LibretroCheats installFBNeoPrograms:@[program] game:selection[@"game"] systemDirectory:_systemDirectory error:nil]) installed++;
      }
    }
  }
  _fbneoManagedDriverReady = [LibretroCheats stageManagedFBNeoDriver:driver systemDirectory:_systemDirectory
    destination:_fbneoPrivateCheatDirectory error:nil] != nil;
  [self enforceManagedFBNeoCheatPath];
}
- (void)manageFBNeoDeclaredOptions {
  if (![self isFBNeoCore]) return;
  if (!_managedFBNeoOptions) _managedFBNeoOptions = [NSMutableSet set];
  // FBNeo redeclares its per-driver cheat options inside retro_load_game.
  // Override before returning to the core, including a stored enabled value
  // or an INI whose source default was active. Index zero is the native Off.
  for (LibretroCoreOption *option in _options.options) {
    if (![option.key hasPrefix:@"fbneo-cheat-"] || [_managedFBNeoOptions containsObject:option.key]) continue;
    NSString *off = option.values.firstObject;
    if (![off hasPrefix:@"0 - "]) continue;
    [_options lockSessionOverrides:@{option.key:off}]; [_managedFBNeoOptions addObject:option.key];
  }
}
- (NSString *)fbneoDriver {
  if (![self isFBNeoCore] || !_contentLoaded || !_library) return nil;
  // Public C FBNeo API, exported by the delivered core; no C++ object layout
  // or guessed ROM filename is used to identify the actual selected driver.
  char *(*driverText)(uint32_t) = (char *(*)(uint32_t))dlsym(_library,"BurnDrvGetTextA");
  const char *name = driverText ? driverText(0 /* DRV_NAME */) : NULL;
  if (!name || strnlen(name,65) > 64) return nil;
  NSString *driver = [NSString stringWithUTF8String:name];
  return [driver rangeOfString:@"^[a-zA-Z0-9_+-]{1,64}$" options:NSRegularExpressionSearch].location == NSNotFound ? nil : driver;
}
- (NSDictionary *)fbneoCheatSnapshot {
  NSString *driver = [self fbneoDriver] ?: @"";
  NSString *pattern = [NSString stringWithFormat:@"^fbneo-cheat-[0-9]+-%@-",[NSRegularExpression escapedPatternForString:driver]];
  NSMutableArray *options = [NSMutableArray array]; NSUInteger active = 0;
  for (LibretroCoreOption *option in _options.options) {
    if (![_managedFBNeoOptions containsObject:option.key] || !driver.length ||
        [option.key rangeOfString:pattern options:NSRegularExpressionSearch].location == NSNotFound) continue;
    NSString *off = option.values.firstObject ?: @"", *value = [_options currentValueForKey:option.key] ?: off;
    if (![value isEqual:off]) active++;
    BOOL available = _fbneoManagedDriverReady && [option.defaultValue hasPrefix:@"0 - "];
    [options addObject:@{@"key":option.key,@"name":option.coreDescription ?: option.key,@"value":value,
      @"values":option.values,@"labels":option.valueLabels,@"off_value":off,@"available":@(available),
      @"reason_code":available ? @"" : [option.defaultValue hasPrefix:@"0 - "] ? @"unmanaged_native_file" : @"nonzero_native_default"}];
  }
  return @{@"driver":driver,@"options":options,@"restart_required":@(_fbneoCheatsNeedRestart),
    @"imported_path":_fbneoImportedPath ?: @"",@"enabled_count":@(active),
    @"identities": driver.length ? @[@{@"type":@"romset",@"value":driver,@"scheme":@"fbneo-driver-name"}] : @[]};
}
- (NSDictionary *)performFBNeoCheatCommand:(NSDictionary *)request error:(NSError **)error {
  if (error) *error = nil;
  if (![self isFBNeoCore] || !_contentLoaded || ![request isKindOfClass:NSDictionary.class]) {
    if (error) *error = HostError(LibretroHostErrorCoreIncompatible,@"FBNeo native cheats require a running FBNeo driver"); return nil;
  }
  NSString *action = [request[@"action"] isKindOfClass:NSString.class] ? request[@"action"] : @"";
  if ([action isEqual:@"snapshot"]) return [self fbneoCheatSnapshot];
  if ([action isEqual:@"disableAll"] || [action isEqual:@"import"]) {
    _fbneoExplicitCheatsEnabled = NO;
    [self setFBNeoCheatsMasterEnabled:NO];
    for (NSDictionary *option in [self fbneoCheatSnapshot][@"options"]) [_options applySessionOverrides:@{option[@"key"]:option[@"off_value"]}];
    if ([action isEqual:@"disableAll"]) return [self fbneoCheatSnapshot];
    NSDictionary *game = [request[@"game"] isKindOfClass:NSDictionary.class] ? request[@"game"] : @{};
    NSArray *programs = [request[@"programs"] isKindOfClass:NSArray.class] ? request[@"programs"] : @[];
    NSString *driver = [self fbneoDriver]; BOOL sameDriver = NO;
    for (NSDictionary *identity in [game[@"identities"] isKindOfClass:NSArray.class] ? game[@"identities"] : @[]) {
      if ([identity isKindOfClass:NSDictionary.class] && [identity[@"type"] isEqual:@"romset"] &&
          [identity[@"scheme"] isEqual:@"fbneo-driver-name"] && [identity[@"value"] isKindOfClass:NSString.class] &&
          [identity[@"value"] caseInsensitiveCompare:driver ?: @""] == NSOrderedSame) sameDriver = YES;
    }
    if (!sameDriver || ![LibretroCheats canInstallFBNeoPrograms:programs game:game]) {
      if (error) *error = HostError(LibretroHostErrorContentRejected,@"FBNeo requires a complete native program for the actual running driver"); return nil;
    }
    // The actual core driver determines the case-sensitive native filename.
    NSMutableDictionary *nativeGame = [game mutableCopy];
    nativeGame[@"identities"] = @[@{@"type":@"romset",@"value":driver,@"scheme":@"fbneo-driver-name"}];
    NSDictionary *installed = [LibretroCheats installFBNeoPrograms:programs game:nativeGame systemDirectory:_systemDirectory error:error];
    if (!installed) return nil;
    _fbneoImportedPath = installed[@"imported_path"];
    _fbneoCheatsNeedRestart = _fbneoCheatsNeedRestart || [installed[@"changed"] boolValue];
    NSMutableDictionary *snapshot = [[self fbneoCheatSnapshot] mutableCopy]; snapshot[@"imported"] = installed[@"imported"];
    return snapshot;
  }
  if ([action isEqual:@"set"]) {
    if (_fbneoCheatsNeedRestart) { if (error) *error = HostError(LibretroHostErrorContentRejected,@"Relaunch the FBNeo game to declare the imported native cheat options"); return nil; }
    NSString *key = [request[@"key"] isKindOfClass:NSString.class] ? request[@"key"] : @"";
    NSString *value = [request[@"value"] isKindOfClass:NSString.class] ? request[@"value"] : @"";
    for (NSDictionary *option in [self fbneoCheatSnapshot][@"options"]) {
      if (![option[@"key"] isEqual:key] || ![option[@"values"] containsObject:value]) continue;
      if (![option[@"available"] boolValue] && ![value isEqual:option[@"off_value"]]) continue;
      if (self.hardcoreRestrictionsEnabled && ![value isEqual:option[@"off_value"]]) {
        if (error) *error = HostError(LibretroHostErrorContentRejected, @"Hardcore blocks FBNeo cheat activation");
        return nil;
      }
      [_options applySessionOverrides:@{key:value}];
      _fbneoExplicitCheatsEnabled = [[self fbneoCheatSnapshot][@"enabled_count"] unsignedIntegerValue] > 0;
      [self setFBNeoCheatsMasterEnabled:_fbneoExplicitCheatsEnabled];
      return [self fbneoCheatSnapshot];
    }
    if (error) *error = HostError(LibretroHostErrorContentRejected,@"FBNeo cheat choice is not declared by the running core"); return nil;
  }
  if (error) *error = HostError(LibretroHostErrorContentRejected,@"Unknown FBNeo native cheat operation"); return nil;
}

- (void)applyCheats:(NSArray<NSString *> *)codes {
  if (!_contentLoaded) return;
  if (self.hardcoreRestrictionsEnabled && codes.count > 0) {
    [self appendLog:@"[HOST] Hardcore blocks cheat activation"];
    return;
  }
  _symbols.retro_cheat_reset();
  unsigned index = 0;
  NSString *core = [_corePath.lastPathComponent stringByDeletingPathExtension];
  NSUInteger maximumBytes = [LibretroCheats maximumCodeBytesForCore:core];
  BOOL valid = [codes isKindOfClass:NSArray.class] && codes.count <= 99;
  NSString *base = [core hasSuffix:@"_libretro"] ? [core substringToIndex:core.length-9] : core;
  BOOL audited = [[LibretroCheats supportedCoreIDs] containsObject:base];
  for (id raw in valid && audited ? codes : @[]) {
    if (![raw isKindOfClass:NSString.class]) { valid = NO; break; }
    NSData *ascii = [raw dataUsingEncoding:NSASCIIStringEncoding allowLossyConversion:NO];
    if (!ascii.length || ascii.length > maximumBytes || memchr(ascii.bytes,0,ascii.length)) { valid = NO; break; }
  }
  // An invalid tail or exhausted quota must not activate only a prefix of a
  // selected programme. The menu prevalidates the same aggregate limits.
  if (!valid) { [self appendLog:@"[HOST] rejected incomplete or oversized cheat selection"]; codes = @[]; }
  for (id raw in codes) {
    if (![raw isKindOfClass:NSString.class] || index >= 99) continue;
    NSString *code = raw;
    NSData *ascii = [code dataUsingEncoding:NSASCIIStringEncoding allowLossyConversion:NO];
    // Nestopia/Snes9x use strcpy into 256-byte stack buffers. The shared
    // adapter splits independent lines before this final ABI boundary.
    if (ascii.length == 0 || ascii.length > maximumBytes ||
        [code rangeOfString:[NSString stringWithFormat:@"%C", (unichar)0]].location != NSNotFound) continue;
    _symbols.retro_cheat_set(index++, true, code.UTF8String);
  }
  if ([core isEqual:@"ppsspp"] || [core isEqual:@"ppsspp_libretro"]) {
    // The delivered PPSSPP queues cheat changes and drains them on EmuFrame.
    // Its interpreter also requires this session option. Never persist it or
    // enable it merely because a catalogue was downloaded or imported.
    // setValue:persist:NO still changes the in-memory persistent layer, which
    // a later unrelated save would write. Keep activation in the session layer.
    [_options applySessionOverrides:@{@"ppsspp_cheats": index ? @"enabled" : @"disabled"}];
  }
}

#pragma mark - Unloading

- (void)unloadWithContextDestroy:(void (^)(void))destroyContext contextRelease:(void (^)(void))releaseContext {
  void (^observer)(NSString *, BOOL) = self.teardownObserver;
  if (_contentLoaded) [self flushSaveRAM:nil];
  if (destroyContext != nil) destroyContext();
  // The core still reaches its hardware context and this host's callbacks
  // (gActiveHost) until retro_deinit has returned.
  if (_contentLoaded) {
    if (observer != nil) observer(@"retro_unload_game", NO);
    _symbols.retro_unload_game();
    _contentLoaded = NO;
    if (observer != nil) observer(@"retro_unload_game", YES);
  }
  if (_coreInitialized) {
    if (observer != nil) observer(@"retro_deinit", NO);
    _symbols.retro_deinit();
    _coreInitialized = NO;
    if (observer != nil) observer(@"retro_deinit", YES);
  }
  if (releaseContext != nil) releaseContext();
  [self resetTelemetryCounters];
  [_options save];
  if (gActiveHost == self) gActiveHost = nil;
  if (_library != NULL) {
    if (observer != nil) observer(@"dlclose", NO);
    dlclose(_library);
    _library = NULL;
    if (observer != nil) observer(@"dlclose", YES);
  }
  memset(&_symbols, 0, sizeof(_symbols));
  _fbneoCheatPathExport = NULL;
  _fbneoCheatMaster = NULL;
  _fbneoCheatUpdate = NULL;
  if (_fbneoPrivateCheatDirectory) [NSFileManager.defaultManager removeItemAtPath:_fbneoPrivateCheatDirectory error:nil];
  _fbneoPrivateCheatDirectory = nil;
  _contentData = nil;
  _usesHardwareRendering = NO;
  _hasDisk = NO;
  _hasFrameTime = NO;
  _audioStatus = NULL;
  [self freeGameInfoStrings];
  [self freeMemoryDescriptors];
  [self freeContentOverrides];
  [self appendLog:@"[HOST] unloaded"];
}

@end
