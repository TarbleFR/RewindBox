// SPDX-License-Identifier: GPL-2.0-or-later
#import "../Public/RewindTranslation.h"

#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreImage/CoreImage.h>
#import <CoreVideo/CoreVideo.h>
#import <ImageIO/ImageIO.h>
#import <UIKit/UIKit.h>
#include <math.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>

NSNotificationName const RBVideoRecordingStateDidChangeNotification =
    @"RBVideoRecordingStateDidChangeNotification";

static NSString *const kRBRecErrorDomain = @"org.rewindbox.videorecording";
static const unsigned kRBRecAudioCapacity = 96;
static const long kRBRecVideoGateCapacity = 2;     // absorbs 1-frame E-core jitter with bounded IOSurfaces
static const int32_t kRBRecTimescale = 600;       // exact for 60 fps (10 ticks) & 50 fps (12 ticks)
static const int64_t kRBRecMinFrameDeltaTicks = 9; // 15.0 ms -> caps 120 Hz bursts to <= ~60 fps
static const int64_t kRBRecOneFrameTicks = 10;     // 1/60 s at timescale 600
static const int64_t kRBRecCloseGapTicks = 30;     // 50 ms tail hold gap on stop
static const int64_t kRBRecNanoseconds = 1000000000LL;

static NSError *RBRecError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:kRBRecErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

static NSString *RBRecSanitizeFolder(NSString *raw) {
    if (raw.length == 0) return @"RewindBox";
    NSMutableString *clean = [NSMutableString stringWithCapacity:raw.length];
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-"];
    for (NSUInteger i = 0; i < raw.length; ++i) {
        unichar ch = [raw characterAtIndex:i];
        if ([allowed characterIsMember:ch]) {
            [clean appendFormat:@"%C", ch];
        }
    }
    return clean.length > 0 ? clean : @"RewindBox";
}

static CMTime RBRecHostTime(void) {
    return CMClockGetTime(CMClockGetHostTimeClock());
}

static void RBRecDispatchStop(dispatch_queue_t queue, dispatch_block_t block) {
    dispatch_block_t boosted = dispatch_block_create_with_qos_class(
        DISPATCH_BLOCK_ENFORCE_QOS_CLASS, QOS_CLASS_USER_INITIATED, 0, block);
    dispatch_async(queue, boosted);
}

static int64_t RBRecTimeNs(CMTime t) {
    if (!CMTIME_IS_NUMERIC(t)) return -1;
    return CMTimeConvertScale(t, (int32_t)kRBRecNanoseconds,
                              kCMTimeRoundingMethod_RoundHalfAwayFromZero).value;
}

static CMTime RBRecTo600(CMTime t) {
    return CMTimeConvertScale(t, kRBRecTimescale, kCMTimeRoundingMethod_RoundHalfAwayFromZero);
}

static CGImagePropertyOrientation RBRecOrientation(CMSampleBufferRef sample) {
    CFTypeRef value = CMGetAttachment(sample, (__bridge CFStringRef)RPVideoSampleOrientationKey, NULL);
    if (value && CFGetTypeID(value) == CFNumberGetTypeID()) {
        int o = 1;
        CFNumberGetValue((CFNumberRef)value, kCFNumberIntType, &o);
        if (o >= 1 && o <= 8) return (CGImagePropertyOrientation)o;
    }
    return kCGImagePropertyOrientationUp;
}

static CGImagePropertyOrientation RBRecInverseOrientation(CGImagePropertyOrientation o) {
    if (o == kCGImagePropertyOrientationRight) return kCGImagePropertyOrientationLeft;
    if (o == kCGImagePropertyOrientationLeft) return kCGImagePropertyOrientationRight;
    return o;
}

static CGAffineTransform RBRecTrackTransform(CGImagePropertyOrientation o, CGFloat width, CGFloat height) {
    switch (o) {
        case kCGImagePropertyOrientationUpMirrored: return CGAffineTransformMake(-1, 0, 0, 1, width, 0);
        case kCGImagePropertyOrientationDown: return CGAffineTransformMake(-1, 0, 0, -1, width, height);
        case kCGImagePropertyOrientationDownMirrored: return CGAffineTransformMake(1, 0, 0, -1, 0, height);
        case kCGImagePropertyOrientationLeftMirrored: return CGAffineTransformMake(0, 1, 1, 0, 0, 0);
        case kCGImagePropertyOrientationRight: return CGAffineTransformMake(0, 1, -1, 0, height, 0);
        case kCGImagePropertyOrientationRightMirrored: return CGAffineTransformMake(0, -1, -1, 0, height, width);
        case kCGImagePropertyOrientationLeft: return CGAffineTransformMake(0, -1, 1, 0, 0, width);
        default: return CGAffineTransformIdentity;
    }
}

static NSInteger RBRecBitrateForSize(size_t w, size_t h) {
    // 12 Mbps at 1080p, proportional to pixel area, clamped to [6, 12] Mbps.
    double ratio = ((double)w * (double)h) / (1920.0 * 1080.0);
    double bps = 12000000.0 * ratio;
    if (bps < 6000000.0) bps = 6000000.0;
    if (bps > 12000000.0) bps = 12000000.0;
    return (NSInteger)llround(bps);
}

static NSInteger RBRecHevcBitrateForSize(size_t w, size_t h) {
    // 8 Mbps at 1080p, proportional to pixel area, clamped to [4, 8] Mbps.
    double ratio = ((double)w * (double)h) / (1920.0 * 1080.0);
    double bps = 8000000.0 * ratio;
    if (bps < 4000000.0) bps = 4000000.0;
    if (bps > 8000000.0) bps = 8000000.0;
    return (NSInteger)llround(bps);
}

@interface RBReplayKitCaptureSource : NSObject <RBVideoRecordingCaptureSource>
@end

@implementation RBReplayKitCaptureSource

- (BOOL)isAvailable {
    UIScreen *screen = RBFoldableScreenForView(nil);
    BOOL captured = screen ? screen.isCaptured : NO;
    return RPScreenRecorder.sharedRecorder.isAvailable && !captured;
}

- (BOOL)isRecording {
    return RPScreenRecorder.sharedRecorder.isRecording;
}

- (BOOL)isMicrophoneEnabled {
    return RPScreenRecorder.sharedRecorder.isMicrophoneEnabled;
}

- (void)setMicrophoneEnabled:(BOOL)microphoneEnabled {
    RPScreenRecorder.sharedRecorder.microphoneEnabled = microphoneEnabled;
}

- (void)startCaptureWithHandler:(RBVideoRecordingSampleHandler)handler
             completionHandler:(void (^)(NSError * _Nullable))completion {
    [RPScreenRecorder.sharedRecorder startCaptureWithHandler:handler completionHandler:completion];
}

- (void)stopCaptureWithHandler:(void (^)(NSError * _Nullable))completion {
    [RPScreenRecorder.sharedRecorder stopCaptureWithHandler:completion];
}

@end

@interface RBVideoRecordingController () {
    id<RBVideoRecordingCaptureSource> _source;
    dispatch_queue_t _queue;
    dispatch_source_t _watchdog;
    dispatch_semaphore_t _videoGate;
    dispatch_semaphore_t _audioGate;

    _Atomic bool _accepting;
    _Atomic bool _failureRequested;
    _Atomic uint64_t _generation;
    _Atomic uint64_t _captured;
    _Atomic uint64_t _encoded;
    _Atomic uint64_t _duplicated;
    _Atomic uint64_t _dropped;
    _Atomic uint64_t _zeroCopyFrames;
    _Atomic uint64_t _fallbackFrames;

    // Main-thread lifecycle fields.
    BOOL _startInFlight;
    BOOL _sourceStopIssued;
    BOOL _deliveringFinish;
    void (^_startCompletion)(NSError * _Nullable);
    NSMutableArray<void (^)(NSURL * _Nullable, NSError * _Nullable)> *_stopCompletions;
    NSError *_lastError;
    NSURL *_lastResultURL;
    NSString *_pendingEngineFolder;
    NSMutableDictionary<NSString *, NSURL *> *_lastURLsByEngine;
    id _backgroundObserver;
    id _interruptionObserver;
    UIBackgroundTaskIdentifier _backgroundTask;

    // E-core queue-owned writer fields.
    AVAssetWriter *_writer;
    AVAssetWriterInput *_videoInput;
    AVAssetWriterInput *_audioInput;
    AVAssetWriterInputPixelBufferAdaptor *_adaptor;
    CIContext *_imageContext;              // lazily created ONLY if orientation changes mid-clip
    CGColorSpaceRef _colorSpace;           // lazily created with _imageContext
    CVPixelBufferPoolRef _fallbackPool;    // lazily created ONLY on orientation-change fallback
    CVPixelBufferRef _lastPixelBuffer;     // retained 1-frame hold for clean stop tail
    NSURL *_outputURL;
    NSString *_writerEngineFolder;
    NSError *_terminalError;

    CMTime _epoch;
    CMTime _hostAnchor;
    CMTime _stopHost;
    CMTime _lastVideoPts;
    BOOL _hasLastVideoPts;
    int64_t _lastAudioEndNs;
    int64_t _lastSampleMonoNs;
    CGImagePropertyOrientation _fixedOrientation;
    size_t _width;
    size_t _height;

    // Bounded pure-C ring buffer for app audio PCM packets.
    CMSampleBufferRef _audioRing[kRBRecAudioCapacity];
    unsigned _audioHead;
    unsigned _audioCount;

    BOOL _sourceStopped;
    BOOL _finalizing;
    BOOL _finishDelivered;
}

@property(atomic, readwrite) RBVideoRecordingState state;
@property(atomic, strong, readwrite, nullable) NSURL *lastRecordingURL;
@property(atomic, copy, readwrite, nullable) NSString *activeEngineFolder;
@property(atomic, copy, readwrite, nullable) NSString *lastEngineFolder;

@end

@implementation RBVideoRecordingController

+ (instancetype)sharedController {
    static RBVideoRecordingController *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[RBVideoRecordingController alloc] init];
    });
    return instance;
}

- (instancetype)init {
    return [self initWithCaptureSource:[[RBReplayKitCaptureSource alloc] init]];
}

- (instancetype)initWithCaptureSource:(id<RBVideoRecordingCaptureSource>)source {
    self = [super init];
    if (!self) return nil;
    _source = source;
    // Run background sample handling and writer feeding on E-cores (QOS_CLASS_UTILITY) so
    // emulation threads keep P-core headroom; RBRecDispatchStop elevates stop/finalization
    // to QOS_CLASS_USER_INITIATED so closing a clip is never deferred.
    dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
        DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
    _queue = dispatch_queue_create("com.rewindbox.video.recording", attr);
    _stopCompletions = [NSMutableArray array];
    _lastURLsByEngine = [NSMutableDictionary dictionary];
    _state = RBVideoRecordingStateIdle;
    _backgroundTask = UIBackgroundTaskInvalid;
    _epoch = kCMTimeInvalid;
    _hostAnchor = kCMTimeInvalid;
    _stopHost = kCMTimeInvalid;
    _lastVideoPts = kCMTimeInvalid;

    __weak typeof(self) weakSelf = self;
    _backgroundObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:UIApplicationDidEnterBackgroundNotification
                    object:nil
                     queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *note) {
                    // ReplayKit's consent prompt only resigns active; stop only on real backgrounding.
                    typeof(self) s = weakSelf;
                    if (s && s.isActive) {
                        [s stopWithCompletion:^(__unused NSURL *u, __unused NSError *e) {}];
                    }
                }];
    _interruptionObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:AVAudioSessionInterruptionNotification
                    object:nil
                     queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *note) {
                    NSUInteger kind = [note.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
                    typeof(self) s = weakSelf;
                    if (kind == AVAudioSessionInterruptionTypeBegan && s && s.isActive) {
                        [s requestStop:RBRecError(3, @"Recording stopped by an audio interruption.")];
                    }
                }];
    return self;
}

- (BOOL)isActive {
    return self.state != RBVideoRecordingStateIdle;
}

- (NSDictionary<NSString *, NSNumber *> *)statistics {
    return @{
        @"captured": @(atomic_load(&_captured)),
        @"encoded": @(atomic_load(&_encoded)),
        @"duplicated": @(atomic_load(&_duplicated)),
        @"dropped": @(atomic_load(&_dropped)),
        @"fps": @60,
        @"zeroCopyFrames": @(atomic_load(&_zeroCopyFrames)),
        @"fallbackFrames": @(atomic_load(&_fallbackFrames)),
    };
}

- (nullable NSURL *)lastRecordingURLForEngine:(nullable NSString *)engineFolder {
    if (engineFolder.length == 0) return self.lastRecordingURL;
    NSString *key = RBRecSanitizeFolder(engineFolder);
    @synchronized (_lastURLsByEngine) {
        return _lastURLsByEngine[key];
    }
}

- (void)publishState:(RBVideoRecordingState)state error:(nullable NSError *)error {
    NSAssert(NSThread.isMainThread, @"Recording lifecycle must run on main thread");
    self.state = state;
    if (self.statusHandler) {
        self.statusHandler(state, error);
    }
    NSMutableDictionary *info = [NSMutableDictionary dictionaryWithObject:@(state) forKey:@"state"];
    if (error) info[@"error"] = error;
    [NSNotificationCenter.defaultCenter postNotificationName:RBVideoRecordingStateDidChangeNotification
                                                      object:self
                                                    userInfo:info];
}

- (void)completeStart:(nullable NSError *)error {
    void (^completion)(NSError * _Nullable) = _startCompletion;
    _startCompletion = nil;
    if (completion) completion(error);
}

- (void)startForEngine:(NSString *)engineFolder
            completion:(void (^)(NSError * _Nullable))completion {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self startForEngine:engineFolder completion:completion];
        });
        return;
    }
    if (_deliveringFinish) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self startForEngine:engineFolder completion:completion];
        });
        return;
    }
    if (self.isActive || _startInFlight || _source.isRecording) {
        if (completion) {
            completion(RBRecError(1, @"Another screen recording is already active or starting."));
        }
        return;
    }
    if (!_source.isAvailable) {
        if (completion) {
            completion(RBRecError(2, @"Screen recording is unavailable."));
        }
        return;
    }

    NSString *folder = RBRecSanitizeFolder(engineFolder);
    const uint64_t generation = atomic_fetch_add(&_generation, 1) + 1;
    _startInFlight = YES;
    _sourceStopIssued = NO;
    _startCompletion = [completion copy];
    _lastError = nil;
    _pendingEngineFolder = folder;
    self.activeEngineFolder = folder;
    atomic_store(&_failureRequested, false);
    atomic_store(&_captured, 0);
    atomic_store(&_encoded, 0);
    atomic_store(&_duplicated, 0);
    atomic_store(&_dropped, 0);
    atomic_store(&_zeroCopyFrames, 0);
    atomic_store(&_fallbackFrames, 0);

    _videoGate = dispatch_semaphore_create(kRBRecVideoGateCapacity);
    _audioGate = dispatch_semaphore_create(kRBRecAudioCapacity);
    dispatch_semaphore_t videoGate = _videoGate;
    dispatch_semaphore_t audioGate = _audioGate;

    [self publishState:RBVideoRecordingStateStarting error:nil];
    dispatch_async(_queue, ^{
        [self resetWriterForEngine:folder];
    });

    atomic_store(&_accepting, true);
    _source.microphoneEnabled = NO;

    __weak typeof(self) weakSelf = self;
    [_source startCaptureWithHandler:^(CMSampleBufferRef sample, RPSampleBufferType type, NSError *error) {
        typeof(self) s = weakSelf;
        if (!s || generation != atomic_load(&s->_generation)) return;
        if (error) {
            [s signalFailure:error generation:generation];
            return;
        }
        if (!atomic_load(&s->_accepting) || !sample || !CMSampleBufferDataIsReady(sample)) return;

        if (type == RPSampleBufferTypeVideo) {
            atomic_fetch_add(&s->_captured, 1);
            if (dispatch_semaphore_wait(videoGate, DISPATCH_TIME_NOW) != 0) {
                atomic_fetch_add(&s->_dropped, 1);
                return;
            }
            CFRetain(sample);
            dispatch_async(s->_queue, ^{
                if (generation != atomic_load(&s->_generation) || s->_finalizing) {
                    CFRelease(sample);
                    dispatch_semaphore_signal(videoGate);
                    return;
                }
                [s receiveVideoSample:sample gate:videoGate];
            });
        } else if (type == RPSampleBufferTypeAudioApp) {
            if (dispatch_semaphore_wait(audioGate, DISPATCH_TIME_NOW) != 0) {
                // Drop oldest audio is avoided; report bounded pressure cleanly.
                atomic_fetch_add(&s->_dropped, 1);
                return;
            }
            CFRetain(sample);
            dispatch_async(s->_queue, ^{
                if (generation != atomic_load(&s->_generation) || s->_finalizing) {
                    CFRelease(sample);
                    dispatch_semaphore_signal(audioGate);
                    return;
                }
                [s enqueueAudioSample:sample];
                [s drainAudio];
            });
        }
        // Microphone audio is never accepted.
    } completionHandler:^(NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) s = weakSelf;
            if (!s) return;
            s->_startInFlight = NO;
            if (generation != atomic_load(&s->_generation) || s.state == RBVideoRecordingStateIdle) {
                if (!error && s->_source.isRecording) {
                    [s->_source stopCaptureWithHandler:^(__unused NSError *e) {}];
                }
                return;
            }
            if (error) {
                [s completeStart:error];
                [s requestStop:error];
                [s stopSource:generation];
            } else if (s.state == RBVideoRecordingStateStopping) {
                [s stopSource:generation];
            } else {
                [s publishState:RBVideoRecordingStateRecording error:nil];
                [s completeStart:nil];
            }
        });
    }];
}

- (void)stopWithCompletion:(void (^)(NSURL * _Nullable, NSError * _Nullable))completion {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self stopWithCompletion:completion];
        });
        return;
    }
    if (self.state == RBVideoRecordingStateIdle) {
        if (completion) completion(_lastResultURL, _lastError);
        return;
    }
    if (completion) {
        [_stopCompletions addObject:[completion copy]];
    }
    [self requestStop:nil];
}

- (void)stopIfActiveForEngine:(nullable NSString *)engineFolder {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self stopIfActiveForEngine:engineFolder];
        });
        return;
    }
    if (!self.isActive) return;
    if (engineFolder.length > 0) {
        NSString *sanitized = RBRecSanitizeFolder(engineFolder);
        if (self.activeEngineFolder && ![self.activeEngineFolder isEqualToString:sanitized]) {
            return;
        }
    }
    [self stopWithCompletion:^(__unused NSURL *u, __unused NSError *e) {}];
}

- (void)signalFailure:(NSError *)error generation:(uint64_t)generation {
    if (generation != atomic_load(&_generation)) return;
    if (atomic_exchange(&_failureRequested, true)) return;
    atomic_store(&_accepting, false);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (generation == atomic_load(&self->_generation)) {
            [self requestStop:error ?: RBRecError(17, @"Screen recording failed.")];
        }
    });
}

- (void)requestStop:(nullable NSError *)error {
    NSAssert(NSThread.isMainThread, @"Stop runs on main thread");
    if (self.state == RBVideoRecordingStateIdle) return;
    if (error && !_lastError) _lastError = error;
    if (error) {
        RBRecDispatchStop(_queue, ^{
            if (!self->_terminalError) self->_terminalError = error;
        });
    }
    if (self.state == RBVideoRecordingStateStopping) return;

    atomic_store(&_accepting, false);
    const uint64_t generation = atomic_load(&_generation);
    if (_backgroundTask == UIBackgroundTaskInvalid) {
        __weak typeof(self) weakSelf = self;
        _backgroundTask = [UIApplication.sharedApplication
            beginBackgroundTaskWithName:@"RBVideoRecordingFinalize"
                      expirationHandler:^{
                          typeof(self) s = weakSelf;
                          if (!s || generation != atomic_load(&s->_generation)) return;
                          UIBackgroundTaskIdentifier task = s->_backgroundTask;
                          s->_backgroundTask = UIBackgroundTaskInvalid;
                          if (task != UIBackgroundTaskInvalid) {
                              [UIApplication.sharedApplication endBackgroundTask:task];
                          }
                          RBRecDispatchStop(s->_queue, ^{
                              if (generation != atomic_load(&s->_generation) || s->_finishDelivered) return;
                              s->_terminalError = s->_terminalError ?:
                                  RBRecError(18, @"iOS ended recording finalization time.");
                              s->_finalizing = YES;
                              [s cancelWatchdog];
                              const BOOL completed = (s->_writer.status == AVAssetWriterStatusCompleted);
                              if (!completed) [s->_writer cancelWriting];
                              [s deliverFinished:completed];
                          });
                      }];
    }

    CMTime stopHost = RBRecHostTime();
    RBRecDispatchStop(_queue, ^{
        self->_stopHost = stopHost;
    });

    [self publishState:RBVideoRecordingStateStopping error:error];
    [self completeStart:error ?: RBRecError(5, @"Recording start was cancelled.")];
    if (!_startInFlight) {
        [self stopSource:generation];
    }

    // Never let a stalled ReplayKit callback wedge the UI or emulation thread.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), _queue, ^{
        if (generation != atomic_load(&self->_generation) || self->_finishDelivered) return;
        if (!self->_terminalError) {
            self->_terminalError = RBRecError(6, @"Recording finalization timed out.");
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation == atomic_load(&self->_generation) && self->_source.isRecording) {
                [self stopSource:generation];
            }
        });
        [self finishWriting];
    });
}

- (void)stopSource:(uint64_t)generation {
    if (_sourceStopIssued) return;
    _sourceStopIssued = YES;
    __weak typeof(self) weakSelf = self;
    void (^completed)(NSError *) = ^(NSError *error) {
        typeof(self) s = weakSelf;
        if (!s) return;
        RBRecDispatchStop(s->_queue, ^{
            if (generation != atomic_load(&s->_generation) || s->_finalizing) return;
            if (error && !s->_terminalError) s->_terminalError = error;
            s->_sourceStopped = YES;
            [s drainAudio];
            [s appendClosingFrameIfNeeded];
            [s finishWriting];
        });
    };
    if (_source.isRecording) {
        [_source stopCaptureWithHandler:completed];
    } else {
        completed(nil);
    }
}

- (void)cancelWatchdog {
    if (_watchdog) {
        dispatch_source_cancel(_watchdog);
        _watchdog = nil;
    }
}

- (void)resetWriterForEngine:(NSString *)engineFolder {
    [self cancelWatchdog];
    [self releaseBuffers];
    _writer = nil;
    _videoInput = nil;
    _audioInput = nil;
    _adaptor = nil;
    _outputURL = nil;
    _writerEngineFolder = [engineFolder copy];
    _terminalError = nil;
    _epoch = kCMTimeInvalid;
    _hostAnchor = kCMTimeInvalid;
    _stopHost = kCMTimeInvalid;
    _lastVideoPts = kCMTimeInvalid;
    _hasLastVideoPts = NO;
    _lastAudioEndNs = 0;
    _lastSampleMonoNs = 0;
    _width = 0;
    _height = 0;
    _fixedOrientation = kCGImagePropertyOrientationUp;
    _sourceStopped = NO;
    _finalizing = NO;
    _finishDelivered = NO;
}

- (void)enqueueAudioSample:(CMSampleBufferRef)sample {
    if (_audioCount >= kRBRecAudioCapacity) {
        CFRelease(sample);
        dispatch_semaphore_signal(_audioGate);
        atomic_fetch_add(&_dropped, 1);
        return;
    }
    unsigned tail = (_audioHead + _audioCount) % kRBRecAudioCapacity;
    _audioRing[tail] = sample;
    ++_audioCount;
}

- (CMSampleBufferRef)peekAudioSample {
    if (_audioCount == 0) return NULL;
    return _audioRing[_audioHead];
}

- (void)popAudioSample {
    if (_audioCount == 0) return;
    CMSampleBufferRef sample = _audioRing[_audioHead];
    _audioRing[_audioHead] = NULL;
    _audioHead = (_audioHead + 1) % kRBRecAudioCapacity;
    --_audioCount;
    if (sample) CFRelease(sample);
    if (_audioGate) dispatch_semaphore_signal(_audioGate);
}

- (void)updateAudioEnd:(CMSampleBufferRef)sample {
    if (!CMTIME_IS_NUMERIC(_epoch)) return;
    int64_t duration = RBRecTimeNs(CMSampleBufferGetDuration(sample));
    if (duration <= 0) {
        const AudioStreamBasicDescription *fmt = CMAudioFormatDescriptionGetStreamBasicDescription(
            CMSampleBufferGetFormatDescription(sample));
        if (fmt && fmt->mSampleRate > 0) {
            duration = (int64_t)llround(CMSampleBufferGetNumSamples(sample) *
                                        (double)kRBRecNanoseconds / fmt->mSampleRate);
        }
    }
    int64_t start = RBRecTimeNs(CMTimeSubtract(CMSampleBufferGetPresentationTimeStamp(sample), _epoch));
    if (start >= 0 && duration > 0) {
        int64_t end = start + duration;
        if (end > _lastAudioEndNs) _lastAudioEndNs = end;
    }
}

- (BOOL)prepareWriterWithSample:(CMSampleBufferRef)sample {
    CVPixelBufferRef image = CMSampleBufferGetImageBuffer(sample);
    if (!image) {
        [self signalFailure:RBRecError(7, @"ReplayKit supplied an invalid video frame.")
                 generation:atomic_load(&_generation)];
        return NO;
    }
    const size_t srcW = CVPixelBufferGetWidth(image);
    const size_t srcH = CVPixelBufferGetHeight(image);
    if (srcW < 2 || srcH < 2 || srcW > 16384 || srcH > 16384) {
        [self signalFailure:RBRecError(7, @"ReplayKit supplied invalid video dimensions.")
                 generation:atomic_load(&_generation)];
        return NO;
    }

    _epoch = CMSampleBufferGetPresentationTimeStamp(sample);
    if (!CMTIME_IS_NUMERIC(_epoch)) {
        [self signalFailure:RBRecError(7, @"ReplayKit supplied an invalid video timestamp.")
                 generation:atomic_load(&_generation)];
        return NO;
    }
    CMSampleBufferRef firstAudio = [self peekAudioSample];
    if (firstAudio) {
        CMTime audioTime = CMSampleBufferGetPresentationTimeStamp(firstAudio);
        if (CMTIME_IS_NUMERIC(audioTime) && CMTimeCompare(audioTime, _epoch) < 0) {
            _epoch = audioTime;
        }
    }

    _hostAnchor = RBRecHostTime();
    _lastSampleMonoNs = RBRecTimeNs(_hostAnchor);
    _fixedOrientation = RBRecOrientation(sample);

    // Keep native resolution 1:1 when <= 1920x1080; otherwise scale proportionally inside 1920x1080.
    const BOOL rotated = (_fixedOrientation >= kCGImagePropertyOrientationLeftMirrored);
    const double maxW = rotated ? 1080.0 : 1920.0;
    const double maxH = rotated ? 1920.0 : 1080.0;
    double scale = 1.0;
    if ((double)srcW > maxW) scale = fmin(scale, maxW / (double)srcW);
    if ((double)srcH > maxH) scale = fmin(scale, maxH / (double)srcH);
    size_t outW = ((size_t)floor((double)srcW * scale)) & ~(size_t)1;
    size_t outH = ((size_t)floor((double)srcH * scale)) & ~(size_t)1;
    _width = outW >= 2 ? outW : 2;
    _height = outH >= 2 ? outH : 2;

    NSError *error = nil;
    NSURL *docs = [NSFileManager.defaultManager URLForDirectory:NSDocumentDirectory
                                                       inDomain:NSUserDomainMask
                                              appropriateForURL:nil
                                                         create:YES
                                                          error:&error];
    NSString *engine = _writerEngineFolder.length > 0 ? _writerEngineFolder : @"RewindBox";
    NSString *relDir = [NSString stringWithFormat:@"Recordings/%@", engine];
    NSURL *dir = [docs URLByAppendingPathComponent:relDir isDirectory:YES];
    if (!dir || ![NSFileManager.defaultManager createDirectoryAtURL:dir
                                        withIntermediateDirectories:YES
                                                         attributes:nil
                                                              error:&error]) {
        [self signalFailure:error ?: RBRecError(8, @"Cannot create the recording folder.")
                 generation:atomic_load(&_generation)];
        return NO;
    }

    _outputURL = [dir URLByAppendingPathComponent:
        [NSString stringWithFormat:@"%@-%@.mp4", engine, NSUUID.UUID.UUIDString]];
    _writer = [[AVAssetWriter alloc] initWithURL:_outputURL fileType:AVFileTypeMPEG4 error:&error];
    if (!_writer) {
        [self signalFailure:error ?: RBRecError(8, @"Cannot create MP4 writer.")
                 generation:atomic_load(&_generation)];
        return NO;
    }

    NSInteger hevcBitrate = RBRecHevcBitrateForSize(_width, _height);
    NSDictionary *hevcSettings = @{
        AVVideoCodecKey: AVVideoCodecTypeHEVC,
        AVVideoWidthKey: @(_width),
        AVVideoHeightKey: @(_height),
        AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
        AVVideoCompressionPropertiesKey: @{
            AVVideoAverageBitRateKey: @(hevcBitrate),
            AVVideoAllowFrameReorderingKey: @NO,
            AVVideoMaxKeyFrameIntervalKey: @120,
            AVVideoExpectedSourceFrameRateKey: @60,
        },
    };
    NSInteger bitrate = RBRecBitrateForSize(_width, _height);
    NSDictionary *h264Settings = @{
        AVVideoCodecKey: AVVideoCodecTypeH264,
        AVVideoWidthKey: @(_width),
        AVVideoHeightKey: @(_height),
        AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
        AVVideoCompressionPropertiesKey: @{
            AVVideoAverageBitRateKey: @(bitrate),
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            AVVideoAllowFrameReorderingKey: @NO,
            AVVideoMaxKeyFrameIntervalKey: @120,
            AVVideoExpectedSourceFrameRateKey: @60,
        },
    };
    NSDictionary *videoSettings =
        [_writer canApplyOutputSettings:hevcSettings forMediaType:AVMediaTypeVideo]
            ? hevcSettings
            : h264Settings;
    NSDictionary *audioSettings = @{
        AVFormatIDKey: @(kAudioFormatMPEG4AAC),
        AVSampleRateKey: @48000,
        AVNumberOfChannelsKey: @2,
        AVEncoderBitRateKey: @128000,
    };
    if (![_writer canApplyOutputSettings:videoSettings forMediaType:AVMediaTypeVideo] ||
        ![_writer canApplyOutputSettings:audioSettings forMediaType:AVMediaTypeAudio]) {
        [self signalFailure:RBRecError(9, @"The device cannot encode this recording format.")
                 generation:atomic_load(&_generation)];
        return NO;
    }

    _videoInput = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                     outputSettings:videoSettings];
    _audioInput = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio
                                                     outputSettings:audioSettings];
    _videoInput.expectsMediaDataInRealTime = YES;
    _audioInput.expectsMediaDataInRealTime = YES;
    _videoInput.transform = RBRecTrackTransform(_fixedOrientation, (CGFloat)_width, (CGFloat)_height);
    if (![_writer canAddInput:_videoInput] || ![_writer canAddInput:_audioInput]) {
        [self signalFailure:RBRecError(10, @"Cannot configure recording tracks.")
                 generation:atomic_load(&_generation)];
        return NO;
    }
    [_writer addInput:_videoInput];
    [_writer addInput:_audioInput];

    // nil sourcePixelBufferAttributes avoids allocating a BGRA CVPixelBufferPool so
    // ReplayKit's IOSurface pixel buffers flow zero-copy into the hardware H.264 encoder.
    _adaptor = [[AVAssetWriterInputPixelBufferAdaptor alloc] initWithAssetWriterInput:_videoInput
                                                          sourcePixelBufferAttributes:nil];
    if (![_writer startWriting]) {
        [self signalFailure:_writer.error ?: RBRecError(10, @"Cannot start MP4 writer.")
                 generation:atomic_load(&_generation)];
        return NO;
    }
    [_writer startSessionAtSourceTime:kCMTimeZero];

    // Drain any buffered audio packets that arrived before the first video frame.
    for (unsigned i = 0; i < _audioCount; ++i) {
        CMSampleBufferRef pkt = _audioRing[(_audioHead + i) % kRBRecAudioCapacity];
        if (pkt) [self updateAudioEnd:pkt];
    }

    // Lightweight stall watchdog on E-cores (1.5 s period, 0.5 s leeway — no 100 Hz polling).
    _watchdog = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
    dispatch_source_set_timer(_watchdog,
                              dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC),
                              1500 * NSEC_PER_MSEC,
                              500 * NSEC_PER_MSEC);
    __weak typeof(self) weakSelf = self;
    const uint64_t generation = atomic_load(&_generation);
    dispatch_source_set_event_handler(_watchdog, ^{
        typeof(self) s = weakSelf;
        if (!s || s->_finalizing || s->_sourceStopped) return;
        if (s->_writer.status == AVAssetWriterStatusFailed) {
            [s signalFailure:s->_writer.error ?: RBRecError(13, @"Video encoder failed.")
                  generation:generation];
            return;
        }
        int64_t nowNs = RBRecTimeNs(RBRecHostTime());
        if (s->_lastSampleMonoNs > 0 && nowNs - s->_lastSampleMonoNs > 10 * kRBRecNanoseconds) {
            [s signalFailure:RBRecError(14, @"Recording stopped because no video frames were received.")
                  generation:generation];
        }
    });
    dispatch_resume(_watchdog);
    return YES;
}

- (nullable CVPixelBufferRef)copyRotatedPixelBufferForSample:(CMSampleBufferRef)sample
                                                 orientation:(CGImagePropertyOrientation)orientation
    CF_RETURNS_RETAINED {
    CVPixelBufferRef source = CMSampleBufferGetImageBuffer(sample);
    if (!source) return NULL;
    if (!_imageContext) {
        _imageContext = [CIContext contextWithOptions:@{
            kCIContextCacheIntermediates: @NO,
            kCIContextPriorityRequestLow: @YES,
        }];
    }
    if (!_colorSpace) {
        _colorSpace = CGColorSpaceCreateDeviceRGB();
    }
    if (!_fallbackPool) {
        NSDictionary *poolAttrs = @{
            (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
            (id)kCVPixelBufferWidthKey: @(_width),
            (id)kCVPixelBufferHeightKey: @(_height),
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (id)kCVPixelBufferMetalCompatibilityKey: @YES,
        };
        CVReturn rc = CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL,
                                              (__bridge CFDictionaryRef)poolAttrs,
                                              &_fallbackPool);
        if (rc != kCVReturnSuccess || !_fallbackPool) return NULL;
    }
    CVPixelBufferRef pixel = NULL;
    NSDictionary *auxAttrs = @{(id)kCVPixelBufferPoolAllocationThresholdKey: @3};
    CVReturn rc = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
        kCFAllocatorDefault, _fallbackPool, (__bridge CFDictionaryRef)auxAttrs, &pixel);
    if (rc != kCVReturnSuccess || !pixel) {
        if (pixel) CVPixelBufferRelease(pixel);
        return NULL;
    }
    @try {
        @autoreleasepool {
            CIImage *img = [CIImage imageWithCVPixelBuffer:source];
            img = [img imageByApplyingOrientation:orientation];
            img = [img imageByApplyingOrientation:RBRecInverseOrientation(_fixedOrientation)];
            CGRect extent = img.extent;
            if (extent.size.width <= 0 || extent.size.height <= 0) {
                CVPixelBufferRelease(pixel);
                return NULL;
            }
            CGFloat sx = (CGFloat)_width / extent.size.width;
            CGFloat sy = (CGFloat)_height / extent.size.height;
            CGFloat s = fmin(sx, sy);
            img = [img imageByApplyingTransform:CGAffineTransformMakeTranslation(-extent.origin.x, -extent.origin.y)];
            img = [img imageByApplyingTransform:CGAffineTransformMakeScale(s, s)];
            img = [img imageByApplyingTransform:CGAffineTransformMakeTranslation(
                ((CGFloat)_width - extent.size.width * s) * 0.5,
                ((CGFloat)_height - extent.size.height * s) * 0.5)];
            CGRect bounds = CGRectMake(0, 0, (CGFloat)_width, (CGFloat)_height);
            CIImage *bg = [[CIImage imageWithColor:[CIColor colorWithRed:0 green:0 blue:0 alpha:1]]
                imageByCroppingToRect:bounds];
            img = [img imageByCompositingOverImage:bg];
            [_imageContext render:img toCVPixelBuffer:pixel bounds:bounds colorSpace:_colorSpace];
        }
    } @catch (NSException *ex) {
        CVPixelBufferRelease(pixel);
        [self signalFailure:RBRecError(11, ex.reason ?: @"Cannot rotate recording frame.")
                 generation:atomic_load(&_generation)];
        return NULL;
    }
    atomic_fetch_add(&_fallbackFrames, 1);
    return pixel;
}

- (void)receiveVideoSample:(CMSampleBufferRef)sample gate:(dispatch_semaphore_t)gate {
    @autoreleasepool {
        CVPixelBufferRef image = CMSampleBufferGetImageBuffer(sample);
        if (!image) {
            CFRelease(sample);
            dispatch_semaphore_signal(gate);
            [self signalFailure:RBRecError(7, @"ReplayKit supplied an invalid video frame.")
                     generation:atomic_load(&_generation)];
            return;
        }
        if ((!_writer && ![self prepareWriterWithSample:sample]) ||
            _writer.status != AVAssetWriterStatusWriting) {
            CFRelease(sample);
            dispatch_semaphore_signal(gate);
            return;
        }

        _lastSampleMonoNs = RBRecTimeNs(RBRecHostTime());
        [self drainAudio];

        CMTime rawRel = CMTimeSubtract(CMSampleBufferGetPresentationTimeStamp(sample), _epoch);
        CMTime relPts = RBRecTo600(rawRel);
        if (!CMTIME_IS_NUMERIC(relPts) || relPts.value < 0) {
            atomic_fetch_add(&_dropped, 1);
            CFRelease(sample);
            dispatch_semaphore_signal(gate);
            return;
        }
        // Cap >60 Hz ProMotion bursts and guarantee strictly monotonic PTS for AVAssetWriter.
        if (_hasLastVideoPts && (relPts.value - _lastVideoPts.value) < kRBRecMinFrameDeltaTicks) {
            atomic_fetch_add(&_dropped, 1);
            CFRelease(sample);
            dispatch_semaphore_signal(gate);
            return;
        }
        if (!_videoInput.readyForMoreMediaData) {
            atomic_fetch_add(&_dropped, 1);
            CFRelease(sample);
            dispatch_semaphore_signal(gate);
            return;
        }

        CGImagePropertyOrientation orientation = RBRecOrientation(sample);
        CVPixelBufferRef pixelToAppend = NULL;
        BOOL usedZeroCopy = NO;
        BOOL ownedPixel = NO;
        if (orientation == _fixedOrientation) {
            // Fast path: pass ReplayKit's IOSurface CVPixelBuffer directly to the hardware encoder.
            pixelToAppend = image;
            usedZeroCopy = YES;
        } else {
            // Rare fallback: mid-clip orientation flip only.
            pixelToAppend = [self copyRotatedPixelBufferForSample:sample orientation:orientation];
            ownedPixel = (pixelToAppend != NULL);
        }

        if (!pixelToAppend) {
            atomic_fetch_add(&_dropped, 1);
            CFRelease(sample);
            dispatch_semaphore_signal(gate);
            return;
        }

        if ([_adaptor appendPixelBuffer:pixelToAppend withPresentationTime:relPts]) {
            _lastVideoPts = relPts;
            _hasLastVideoPts = YES;
            atomic_fetch_add(&_encoded, 1);
            if (usedZeroCopy) {
                atomic_fetch_add(&_zeroCopyFrames, 1);
            }
            if (_lastPixelBuffer != pixelToAppend) {
                if (_lastPixelBuffer) CVPixelBufferRelease(_lastPixelBuffer);
                _lastPixelBuffer = CVPixelBufferRetain(pixelToAppend);
            }
        } else {
            if (_writer.status != AVAssetWriterStatusWriting || _writer.error) {
                [self signalFailure:_writer.error ?: RBRecError(13, @"Cannot encode video frame.")
                         generation:atomic_load(&_generation)];
            } else {
                atomic_fetch_add(&_dropped, 1);
            }
        }

        if (ownedPixel) CVPixelBufferRelease(pixelToAppend);
        CFRelease(sample);
        dispatch_semaphore_signal(gate);
    }
}

- (void)drainAudio {
    if (!_writer || _writer.status != AVAssetWriterStatusWriting) return;
    while (_audioCount > 0 && _audioInput.readyForMoreMediaData) {
        CMSampleBufferRef sample = [self peekAudioSample];
        if (!sample) break;
        CMTime presentation = CMSampleBufferGetPresentationTimeStamp(sample);
        BOOL ownedTrimmed = NO;
        if (CMTIME_IS_NUMERIC(presentation) && CMTimeCompare(presentation, _epoch) < 0) {
            const AudioStreamBasicDescription *fmt = CMAudioFormatDescriptionGetStreamBasicDescription(
                CMSampleBufferGetFormatDescription(sample));
            if (!fmt || fmt->mFormatID != kAudioFormatLinearPCM ||
                fmt->mSampleRate <= 0 || fmt->mSampleRate > 384000) {
                [self popAudioSample];
                continue;
            }
            CMItemCount skipped = CMTimeConvertScale(
                CMTimeSubtract(_epoch, presentation),
                (int32_t)llround(fmt->mSampleRate),
                kCMTimeRoundingMethod_RoundAwayFromZero).value;
            CMItemCount total = CMSampleBufferGetNumSamples(sample);
            if (skipped >= total) {
                [self popAudioSample];
                continue;
            }
            CMSampleBufferRef trimmed = NULL;
            OSStatus st = CMSampleBufferCopySampleBufferForRange(
                kCFAllocatorDefault, sample, CFRangeMake((CFIndex)skipped, (CFIndex)(total - skipped)), &trimmed);
            if (st != noErr || !trimmed) {
                if (trimmed) CFRelease(trimmed);
                [self popAudioSample];
                continue;
            }
            sample = trimmed;
            ownedTrimmed = YES;
        }

        CMItemCount count = 0;
        OSStatus status = CMSampleBufferGetSampleTimingInfoArray(sample, 0, NULL, &count);
        CMSampleTimingInfo stackTiming[4];
        CMSampleTimingInfo *timing = stackTiming;
        BOOL heapTiming = NO;
        if (count > 4) {
            timing = (CMSampleTimingInfo *)malloc(sizeof(CMSampleTimingInfo) * (size_t)count);
            heapTiming = YES;
        }
        if (status == noErr && count > 0) {
            status = CMSampleBufferGetSampleTimingInfoArray(sample, count, timing, &count);
            for (CMItemCount i = 0; status == noErr && i < count; ++i) {
                timing[i].presentationTimeStamp = CMTimeSubtract(timing[i].presentationTimeStamp, _epoch);
                if (CMTIME_IS_NUMERIC(timing[i].decodeTimeStamp)) {
                    timing[i].decodeTimeStamp = CMTimeSubtract(timing[i].decodeTimeStamp, _epoch);
                }
            }
        }

        CMSampleBufferRef retimed = NULL;
        if (status == noErr && count > 0 && CMTimeCompare(timing[0].presentationTimeStamp, kCMTimeZero) >= 0) {
            status = CMSampleBufferCreateCopyWithNewTiming(kCFAllocatorDefault, sample, count, timing, &retimed);
        }
        if (heapTiming) free(timing);

        BOOL validTiming = (retimed != NULL);
        BOOL appended = retimed && [_audioInput appendSampleBuffer:retimed];
        if (retimed) CFRelease(retimed);
        if (!appended && validTiming && _writer.status == AVAssetWriterStatusWriting && !_writer.error) {
            if (ownedTrimmed) CFRelease(sample);
            return;
        }
        if (appended) {
            [self updateAudioEnd:sample];
        }
        if (ownedTrimmed) CFRelease(sample);
        [self popAudioSample];
        if (!appended && (_writer.status != AVAssetWriterStatusWriting || _writer.error)) {
            [self signalFailure:_writer.error ?: RBRecError(12, @"Cannot encode game audio.")
                     generation:atomic_load(&_generation)];
            return;
        }
    }
}

- (void)appendClosingFrameIfNeeded {
    if (!_writer || _writer.status != AVAssetWriterStatusWriting ||
        !_hasLastVideoPts || !_lastPixelBuffer || !CMTIME_IS_NUMERIC(_hostAnchor) ||
        !CMTIME_IS_NUMERIC(_stopHost)) {
        return;
    }
    CMTime stopPts = RBRecTo600(CMTimeSubtract(_stopHost, _hostAnchor));
    if (CMTIME_IS_NUMERIC(stopPts) && stopPts.value - _lastVideoPts.value >= kRBRecCloseGapTicks &&
        _videoInput.readyForMoreMediaData) {
        if ([_adaptor appendPixelBuffer:_lastPixelBuffer withPresentationTime:stopPts]) {
            _lastVideoPts = stopPts;
            atomic_fetch_add(&_encoded, 1);
            atomic_fetch_add(&_duplicated, 1);
        }
    }
}

- (void)finishWriting {
    if (_finalizing || _finishDelivered) return;
    _finalizing = YES;
    atomic_store(&_accepting, false);
    [self cancelWatchdog];

    if (!_writer || _writer.status != AVAssetWriterStatusWriting || !_hasLastVideoPts) {
        if (!_terminalError) {
            _terminalError = _writer.error ?: RBRecError(15, @"No video frame was recorded.");
        }
        [_writer cancelWriting];
        [self deliverFinished:NO];
        return;
    }

    [_videoInput markAsFinished];
    [_audioInput markAsFinished];
    CMTime videoEnd = CMTimeAdd(_lastVideoPts, CMTimeMake(kRBRecOneFrameTicks, kRBRecTimescale));
    CMTime end = videoEnd;
    if (_lastAudioEndNs > 0) {
        CMTime audioEnd = RBRecTo600(CMTimeMake(_lastAudioEndNs, (int32_t)kRBRecNanoseconds));
        if (CMTIME_IS_NUMERIC(audioEnd) && CMTimeCompare(audioEnd, end) > 0) {
            end = audioEnd;
        }
    }
    [_writer endSessionAtSourceTime:end];

    const uint64_t generation = atomic_load(&_generation);
    __weak typeof(self) weakSelf = self;
    [_writer finishWritingWithCompletionHandler:^{
        typeof(self) s = weakSelf;
        if (!s) return;
        RBRecDispatchStop(s->_queue, ^{
            if (generation != atomic_load(&s->_generation) || s->_finishDelivered) return;
            BOOL ok = (s->_writer.status == AVAssetWriterStatusCompleted);
            if (!ok && !s->_terminalError) s->_terminalError = s->_writer.error;
            [s deliverFinished:ok];
        });
    }];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), _queue, ^{
        if (generation != atomic_load(&self->_generation) || self->_finishDelivered) return;
        if (!self->_terminalError) {
            self->_terminalError = RBRecError(16, @"The recording encoder did not finish.");
        }
        [self->_writer cancelWriting];
        [self deliverFinished:NO];
    });
}

- (void)releaseBuffers {
    if (_lastPixelBuffer) {
        CVPixelBufferRelease(_lastPixelBuffer);
        _lastPixelBuffer = NULL;
    }
    if (_fallbackPool) {
        CVPixelBufferPoolRelease(_fallbackPool);
        _fallbackPool = NULL;
    }
    while (_audioCount > 0) {
        [self popAudioSample];
    }
    if (_colorSpace) {
        CGColorSpaceRelease(_colorSpace);
        _colorSpace = NULL;
    }
    _imageContext = nil;
}

- (void)deliverFinished:(BOOL)completed {
    if (_finishDelivered) return;
    _finishDelivered = YES;
    [self releaseBuffers];
    NSURL *url = completed ? _outputURL : nil;
    NSError *error = _terminalError;
    NSString *engine = _writerEngineFolder;
    if (!completed && _outputURL) {
        [NSFileManager.defaultManager removeItemAtURL:_outputURL error:nil];
    }
    _adaptor = nil;
    _videoInput = nil;
    _audioInput = nil;
    _writer = nil;

    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_backgroundTask != UIBackgroundTaskInvalid) {
            UIBackgroundTaskIdentifier task = self->_backgroundTask;
            self->_backgroundTask = UIBackgroundTaskInvalid;
            [UIApplication.sharedApplication endBackgroundTask:task];
        }
        if (url) {
            self.lastRecordingURL = url;
            self.lastEngineFolder = engine;
            if (engine.length > 0) {
                @synchronized (self->_lastURLsByEngine) {
                    self->_lastURLsByEngine[engine] = url;
                }
            }
        }
        self.activeEngineFolder = nil;
        self->_lastResultURL = url;
        self->_lastError = error;
        NSArray<void (^)(NSURL * _Nullable, NSError * _Nullable)> *callbacks = [self->_stopCompletions copy];
        [self->_stopCompletions removeAllObjects];
        self->_deliveringFinish = YES;
        [self publishState:RBVideoRecordingStateIdle error:error];
        for (void (^cb)(NSURL * _Nullable, NSError * _Nullable) in callbacks) {
            cb(url, error);
        }
        self->_deliveringFinish = NO;
    });
}

- (void)dealloc {
    atomic_store(&_accepting, false);
    if (_backgroundObserver) [NSNotificationCenter.defaultCenter removeObserver:_backgroundObserver];
    if (_interruptionObserver) [NSNotificationCenter.defaultCenter removeObserver:_interruptionObserver];
    [self cancelWatchdog];
    if (_backgroundTask != UIBackgroundTaskInvalid) {
        UIBackgroundTaskIdentifier task = _backgroundTask;
        if (NSThread.isMainThread) {
            [UIApplication.sharedApplication endBackgroundTask:task];
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{
                [UIApplication.sharedApplication endBackgroundTask:task];
            });
        }
    }
    if (_source.isRecording && self.state != RBVideoRecordingStateIdle) {
        [_source stopCaptureWithHandler:^(__unused NSError *e) {}];
    }
    if (_writer.status == AVAssetWriterStatusWriting || _writer.status == AVAssetWriterStatusUnknown) {
        [_writer cancelWriting];
    }
    [self releaseBuffers];
}

@end
