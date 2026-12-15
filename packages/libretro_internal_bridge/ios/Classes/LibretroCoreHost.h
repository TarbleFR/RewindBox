#import <Foundation/Foundation.h>

#include "libretro.h"

@class LibretroCoreOptions;

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSErrorDomain const LibretroHostErrorDomain;

/// Stable codes Dart maps to translated messages; the technical detail
/// stays in NSLocalizedDescriptionKey.
typedef NS_ERROR_ENUM(LibretroHostErrorDomain, LibretroHostError) {
  LibretroHostErrorCoreMissing = 1,
  LibretroHostErrorCoreUnloadable = 2,
  LibretroHostErrorCoreIncompatible = 3,
  LibretroHostErrorContentMissing = 4,
  LibretroHostErrorContentUnsupported = 5,
  LibretroHostErrorContentRejected = 6,
  LibretroHostErrorStateUnavailable = 7,
  LibretroHostErrorStateRejected = 8,
  LibretroHostErrorSaveFailed = 9,
  LibretroHostErrorHardwareRenderUnavailable = 10,
  LibretroHostErrorBiosMissing = 11,
};

#define LIBRETRO_MAX_PORTS 4

/// Input state filled by the platform layer once per input poll and read
/// by the core through retro_input_state_t without leaving C.
typedef struct {
  uint16_t buttons[LIBRETRO_MAX_PORTS];
  int16_t analog[LIBRETRO_MAX_PORTS][2][2];
  int16_t pointerX;
  int16_t pointerY;
  bool pointerPressed;
} LibretroInputSnapshot;

@class LibretroCoreHost;

@protocol LibretroCoreHostDelegate <NSObject>
/// `data` is NULL for a duplicated frame and RETRO_HW_FRAME_BUFFER_VALID
/// for a frame rendered through the hardware context.
- (void)coreHost:(LibretroCoreHost *)host
    videoFrame:(const void *_Nullable)data
         width:(unsigned)width
        height:(unsigned)height
         pitch:(size_t)pitch;
- (void)coreHost:(LibretroCoreHost *)host audioFrames:(const int16_t *)frames count:(size_t)count;
- (void)coreHost:(LibretroCoreHost *)host fillInput:(LibretroInputSnapshot *)snapshot;
@optional
/// Called for SET_HW_RENDER. Returns NO for an unsupported context type;
/// on YES the receiver has filled get_current_framebuffer and
/// get_proc_address in `callback`.
- (BOOL)coreHost:(LibretroCoreHost *)host prepareHardwareRender:(struct retro_hw_render_callback *)callback;
- (unsigned)preferredHardwareContextForCoreHost:(LibretroCoreHost *)host;
/// Private RewindBox Azahar composition-scale query v1. Zero preserves full output.
- (unsigned)azaharCompositionScaleForCoreHost:(LibretroCoreHost *)host;
- (const struct retro_hw_render_interface *_Nullable)hardwareRenderInterfaceForCoreHost:(LibretroCoreHost *)host;
- (BOOL)coreHost:(LibretroCoreHost *)host
    setNegotiationInterface:(const struct retro_hw_render_context_negotiation_interface *)negotiation;
- (unsigned)coreHost:(LibretroCoreHost *)host
    negotiationVersionForType:(enum retro_hw_render_context_negotiation_interface_type)type;
- (void)coreHost:(LibretroCoreHost *)host geometryChanged:(struct retro_game_geometry)geometry;
- (void)coreHost:(LibretroCoreHost *)host timingChanged:(struct retro_system_av_info)avInfo;
- (void)coreHost:(LibretroCoreHost *)host rotationChanged:(unsigned)rotation;
- (void)coreHost:(LibretroCoreHost *)host
    rumblePort:(unsigned)port
        effect:(enum retro_rumble_effect)effect
      strength:(uint16_t)strength;
- (void)coreHost:(LibretroCoreHost *)host message:(NSString *)message durationMilliseconds:(unsigned)duration;
- (void)coreHostRequestedShutdown:(LibretroCoreHost *)host;
- (unsigned)audioBufferOccupancyForCoreHost:(LibretroCoreHost *)host;
/// A line of the core's log that diagnoses the session ([rb-perf] timings, [rb-jit] state), as the core
/// writes it, on the thread that logs (usually the emulation thread); at most 400 a session.
- (void)coreHost:(LibretroCoreHost *)host diagnosticLine:(NSString *)line;
/// GET_CURRENT_SOFTWARE_FRAMEBUFFER, emulation thread: memory the core may
/// draw its next software frame of width x height into, in `format` (the
/// core's pixel format), then hand to video_refresh as it is. NULL when the
/// receiver gives none; `pitch` receives its stride in bytes.
- (nullable void *)coreHost:(LibretroCoreHost *)host
    softwareFramebufferWithWidth:(unsigned)width
                          height:(unsigned)height
                          format:(enum retro_pixel_format)format
                           pitch:(size_t *)pitch;
@end

/// Portable libretro frontend core: loads one core library, answers its
/// environment calls, feeds it content and input, and owns save RAM and
/// save states. Platform presentation (Metal, audio output, controllers,
/// hardware contexts) lives in the delegate. Only one host may have a core
/// loaded at a time because libretro callbacks carry no context pointer.
@interface LibretroCoreHost : NSObject

- (instancetype)initWithCorePath:(NSString *)corePath
                 systemDirectory:(NSString *)systemDirectory
                   saveDirectory:(NSString *)saveDirectory
                  stateDirectory:(NSString *)stateDirectory
                optionsDirectory:(NSString *)optionsDirectory
                  cacheDirectory:(NSString *)cacheDirectory
                        language:(unsigned)language
                      jitCapable:(BOOL)jitCapable NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

@property(nonatomic, weak, nullable) id<LibretroCoreHostDelegate> delegate;

/// Option values given to the option store by `loadCore:` right after it is
/// created, BEFORE retro_set_environment and retro_init: some cores
/// (DeSmuME) read their options only in retro_init. Set them before
/// `loadCore:`.
/// - `initialOptionDefaults`: NeoStation defaults (used while the user has
///   stored no value);
/// - `initialSessionOverrides`: session values that win over stored ones
///   (no-JIT interpreters);
/// - `lockedSessionOverrides`: session values the user cannot change during
///   this session (screen layout and pointer type NeoStation needs to crop
///   the DS / 3DS screens); `setValue:forKey:persist:` refuses those keys.
@property(nonatomic, copy, nullable) NSDictionary<NSString *, NSString *> *initialOptionDefaults;
@property(nonatomic, copy, nullable) NSDictionary<NSString *, NSString *> *initialSessionOverrides;
@property(nonatomic, copy, nullable) NSDictionary<NSString *, NSString *> *lockedSessionOverrides;
/// The running game ("<system>/<rom file name>"): the option store reads
/// and writes its values in `<options>/Games/<core>.json` (values kept for
/// this game only). Nil: no per-game layer. Set it before `loadCore:`.
@property(nonatomic, copy, nullable) NSString *optionsGameKey;
/// Called by `loadCore:` once retro_set_environment has returned (the core
/// declared its options) and before retro_init, on the loading thread:
/// defaults given then with `applyDefaultsBeforeInit:` reach a core that
/// reads its options only in retro_init.
@property(nonatomic, copy, nullable) void (^optionsDeclared)(LibretroCoreOptions *options);
/// Called by `loadCore:` right after dlopen, the symbols and the API version
/// check, before the option store, retro_set_environment and retro_init, on
/// the loading thread, with the core's dlopen handle and the JIT answer given
/// at init. Returns what RETRO_ENVIRONMENT_GET_JIT_CAPABLE reports for this
/// open (a core that accepted RewindBox's JIT interface may generate code);
/// it may also set `initialSessionOverrides`. Nil keeps the init value.
@property(nonatomic, copy, nullable) BOOL (^libraryOpened)(void *library, BOOL jitCapable);
/// What RETRO_ENVIRONMENT_GET_JIT_CAPABLE reports: the init value, or the
/// answer `libraryOpened` gave for this open.
@property(nonatomic, readonly) BOOL jitCapable;

/// dlopen, symbol resolution, API version check, callbacks, retro_init.
- (BOOL)loadCore:(NSError *_Nullable *_Nullable)error;

@property(nonatomic, copy, readonly) NSString *libraryName;
@property(nonatomic, copy, readonly) NSString *libraryVersion;
@property(nonatomic, copy, readonly) NSSet<NSString *> *validExtensions;
@property(nonatomic, readonly) BOOL needFullpath;
@property(nonatomic, readonly) BOOL blockExtract;
@property(nonatomic, readonly, nullable) LibretroCoreOptions *options;

/// Extracts archives when needed, loads the content, then save RAM.
- (BOOL)loadContentAtPath:(NSString *)path error:(NSError *_Nullable *_Nullable)error;

@property(nonatomic, readonly) struct retro_system_av_info avInfo;
@property(nonatomic, readonly) enum retro_pixel_format pixelFormat;
@property(nonatomic, readonly) unsigned rotation;
@property(nonatomic, readonly) BOOL usesHardwareRendering;
@property(nonatomic, readonly) struct retro_hw_render_callback hardwareRender;
@property(nonatomic, copy, readonly, nullable) NSString *contentName;
/// Path handed to the core: the extracted file when the content was zipped.
@property(nonatomic, copy, readonly, nullable) NSString *loadedContentPath;
@property(nonatomic, copy, readonly, nullable) NSString *saveRAMPath;
@property(nonatomic, assign) BOOL fastForwarding;
@property(nonatomic, readonly) BOOL shutdownRequested;
@property(nonatomic, readonly) BOOL supportsAchievements;
/// Armed before core/content loading for a central Hardcore launch, including
/// the asynchronous login interval. Never inferred from a global preference.
@property(nonatomic, assign) BOOL hardcoreRestrictionsEnabled;
@property(nonatomic, assign) unsigned achievementsConsoleId;
@property(nonatomic, copy, nullable) BOOL (^hardcoreOptionAllowed)(NSString *library, unsigned consoleId,
                                                                 NSString *key, NSString *value);
/// Applies the pinned rcheevos library/system option policy to actual declared
/// options. Incompatible persisted values are reported, never rewritten.
- (BOOL)validateHardcoreOptions:(NSError *_Nullable *_Nullable)error;

/// Calls the core's context_reset / context_destroy for its hardware context.
- (void)hardwareContextReset;
- (void)hardwareContextDestroy;

/// Runs one emulated frame (retro_run). The input snapshot is refreshed
/// when the core polls, and also at its first input read of a frame in
/// which it has not polled (RetroArch's default "late" polling): a core
/// reading input without calling input_poll never sees a stale state.
- (void)runFrame;
- (void)resetContent;

/// Emulated frames started by runFrame since the core was loaded (1 during
/// the first retro_run). Given to fillInput so input latching counts
/// frames, never reads.
@property(nonatomic, readonly) uint64_t frameSerial;

- (NSString *)statePathForSlot:(NSInteger)slot;
- (BOOL)saveStateToSlot:(NSInteger)slot error:(NSError *_Nullable *_Nullable)error;
- (BOOL)loadStateFromSlot:(NSInteger)slot error:(NSError *_Nullable *_Nullable)error;
- (nullable NSData *)serializeState:(NSError *_Nullable *_Nullable)error;
- (BOOL)unserializeState:(NSData *)state error:(NSError *_Nullable *_Nullable)error;

- (BOOL)flushSaveRAM:(NSError *_Nullable *_Nullable)error;

/// Unloads the core in RetroArch's order. Save RAM is written, then
/// `destroyContext` runs: the delegate stops presenting and calls
/// -hardwareContextDestroy while its context is still usable. Then
/// retro_unload_game and retro_deinit run while the hardware context and
/// every interface given to the core still exist: Azahar destroys its
/// Vulkan renderer in retro_unload_game through the frontend's VkDevice,
/// PPSSPP deletes its OpenGL objects there. `releaseContext` (the delegate
/// destroys its GL context or Vulkan device) and dlclose come last.
- (void)unloadWithContextDestroy:(void (^_Nullable)(void))destroyContext
                  contextRelease:(void (^_Nullable)(void))releaseContext;

/// Teardown milestones for the session journal: called before (`finished`
/// NO) and after (`finished` YES) retro_unload_game, retro_deinit and
/// dlclose, on the unloading thread.
@property(nonatomic, copy, nullable) void (^teardownObserver)(NSString *step, BOOL finished);

/// Adds a frontend line ("[HOST] ...") to recentLog, next to the core's.
- (void)appendLog:(NSString *)line;
/// HD texture replacement as the core itself reports it in its log (Beetle
/// PSX HW, rhi/rhi_tt.c): textures listed in its replacement folder when its
/// renderer started ("num hd textures: N"; -1 until reported) and textures
/// bound so far (sum of the "[hdcache] last 300f: ... N attaches" lines).
/// The first counts the folder of the texture root the core had then: before
/// its first frame applies the "save" root NeoStation locks, that is the
/// content folder, so it is not the replacement count of a NeoStation pack
/// (see textureReplacementFilesInSaveFolder:).
@property(nonatomic, readonly) NSInteger hdTexturesRecognized;
@property(nonatomic, readonly) NSInteger hdTexturesApplied;
/// The CPU engine the core itself reports in its log, never inferred from
/// the arena or the options: nil until it reported. DeSmuME's "[rb-jit]
/// desmume ..." line ("jit", "jit_exact", "jit_fast", "cached" or
/// "interpreter"; "jit" or "interpreter" from its jit= field before engine=
/// existed), Mupen64Plus-Next's "[rb-jit] mupen64plus ..." line ("dynarec",
/// "cached_interpreter" or "pure_interpreter"), PPSSPP's "[rb-jit] ppsspp ..."
/// line ("jit", "ir_interpreter" or "interpreter"), Azahar's "[rb-jit]
/// installed=... cpu=..." line ("dynarmic" or "interpreter"), Beetle PSX's
/// Lightrec lines ("lightrec" when its code buffer is in the RewindBox arena,
/// "interpreter" once Lightrec stopped).
@property(nonatomic, copy, readonly, nullable) NSString *jitReportedEngine;
/// YES when that engine runs generated code.
@property(nonatomic, readonly) BOOL jitReportedActive;
/// Replacement files Beetle PSX HW lists in `folder` of the core's save
/// directory, by its own rule (rhi_tt.c read_texture_directory: a flat folder
/// of "<hex>-<hex>.<ext>", ext png, dds, webp, jpg, jpeg, bmp or tga in any
/// case, one per hash and palette). Its first frame re-reads that folder once
/// the "save" root applies, and logs the count only in a verbose build.
/// 0 when the folder does not exist.
- (NSInteger)textureReplacementFilesInSaveFolder:(NSString *)folder;

/// The last `limit` error lines of recentLog ("[ERROR]" lines of the core),
/// oldest first: what a core logged before stopping by itself.
- (NSArray<NSString *> *)recentErrors:(NSUInteger)limit;

@property(nonatomic, readonly) BOOL supportsDiskControl;
@property(nonatomic, readonly) unsigned diskCount;
@property(nonatomic, readonly) unsigned diskIndex;
- (BOOL)selectDisk:(unsigned)index;
- (nullable NSString *)labelForDisk:(unsigned)index;

- (void)applyCheats:(NSArray<NSString *> *)codes;
/// Emulator-queue only. FBNeo native INI installation and declared core options.
- (nullable NSDictionary *)performFBNeoCheatCommand:(NSDictionary *)request error:(NSError **)error;

- (void *_Nullable)memoryDataForIdentifier:(unsigned)identifier size:(size_t *)size;
- (const struct retro_memory_descriptor *_Nullable)memoryDescriptors:(unsigned *)count;

@property(nonatomic, copy, readonly) NSArray<NSString *> *recentLog;

/// LiveDebug v2 telemetry snapshot of core `retro_perf_interface` counters (when provided by the core)
/// and host/bridge fallback counters (`retro_run`, video, audio, input), resetting interval deltas.
- (NSDictionary<NSString *, id> *)snapshotTelemetryAndResetDeltas;

@end

NS_ASSUME_NONNULL_END
