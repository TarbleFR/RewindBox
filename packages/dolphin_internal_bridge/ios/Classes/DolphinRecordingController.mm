// SPDX-License-Identifier: GPL-2.0-or-later
#import "DolphinRecordingController.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <ReplayKit/ReplayKit.h>
#import <rewind_translation/RewindTranslation.h>

// Keep ReplayKit, AVFoundation, and CoreImage linked directly in
// dolphin_internal_bridge (verified by verify_ipa.py) even though recording
// executes inside the shared zero-copy RBVideoRecordingController.
__attribute__((cold, used)) static void DolphinRecordingRetainFrameworks(void) {
  (void)[RPScreenRecorder class];
  (void)[AVAssetWriter class];
  (void)[CIContext class];
}

@interface DolphinRecordingSourceAdapter : NSObject <RBVideoRecordingCaptureSource>
@property(nonatomic, strong) id<DolphinRecordingCaptureSource> source;
@end

@implementation DolphinRecordingSourceAdapter
- (BOOL)isAvailable { return self.source.isAvailable; }
- (BOOL)isRecording { return self.source.isRecording; }
- (BOOL)isMicrophoneEnabled { return self.source.isMicrophoneEnabled; }
- (void)setMicrophoneEnabled:(BOOL)microphoneEnabled { self.source.microphoneEnabled = microphoneEnabled; }
- (void)startCaptureWithHandler:(RBVideoRecordingSampleHandler)handler
             completionHandler:(void (^)(NSError* _Nullable))completion {
  [self.source startCaptureWithHandler:handler completionHandler:completion];
}
- (void)stopCaptureWithHandler:(void (^)(NSError* _Nullable))completion {
  [self.source stopCaptureWithHandler:completion];
}
@end

static DolphinRecordingState DOLStateFromRBState(RBVideoRecordingState state) {
  switch (state) {
    case RBVideoRecordingStateStarting: return DolphinRecordingStateStarting;
    case RBVideoRecordingStateRecording: return DolphinRecordingStateRecording;
    case RBVideoRecordingStateStopping: return DolphinRecordingStateStopping;
    default: return DolphinRecordingStateIdle;
  }
}

@interface DolphinRecordingController ()
@property(nonatomic, strong) RBVideoRecordingController* sharedRecorder;
@property(nonatomic, strong) DolphinRecordingSourceAdapter* sourceAdapter;
@end

@implementation DolphinRecordingController

- (instancetype)init {
  self = [super init];
  if (!self) return nil;
  _sharedRecorder = RBVideoRecordingController.sharedController;
  __weak DolphinRecordingController* weakSelf = self;
  [NSNotificationCenter.defaultCenter addObserverForName:RBVideoRecordingStateDidChangeNotification
                                                  object:_sharedRecorder
                                                   queue:NSOperationQueue.mainQueue
                                              usingBlock:^(NSNotification* note) {
    DolphinRecordingController* s = weakSelf;
    if (!s || !s.statusHandler) return;
    RBVideoRecordingState st = (RBVideoRecordingState)[note.userInfo[@"state"] integerValue];
    s.statusHandler(DOLStateFromRBState(st), note.userInfo[@"error"]);
  }];
  return self;
}

- (instancetype)initWithCaptureSource:(id<DolphinRecordingCaptureSource>)source {
  self = [super init];
  if (!self) return nil;
  DolphinRecordingSourceAdapter* adapter = [DolphinRecordingSourceAdapter new];
  adapter.source = source;
  _sourceAdapter = adapter;
  _sharedRecorder = [[RBVideoRecordingController alloc] initWithCaptureSource:adapter];
  __weak DolphinRecordingController* weakSelf = self;
  _sharedRecorder.statusHandler = ^(RBVideoRecordingState state, NSError* error) {
    DolphinRecordingController* s = weakSelf;
    if (s && s.statusHandler) s.statusHandler(DOLStateFromRBState(state), error);
  };
  return self;
}

- (void)dealloc {
  [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (DolphinRecordingState)state {
  return DOLStateFromRBState(self.sharedRecorder.state);
}

- (BOOL)isActive {
  return self.sharedRecorder.isActive;
}

- (NSURL*)lastRecordingURL {
  return [self.sharedRecorder lastRecordingURLForEngine:@"Dolphin"] ?: self.sharedRecorder.lastRecordingURL;
}

- (NSDictionary<NSString*, NSNumber*>*)statistics {
  return self.sharedRecorder.statistics;
}

- (void)startWithCompletion:(void (^)(NSError* _Nullable))completion {
  (void)&DolphinRecordingRetainFrameworks;
  [self.sharedRecorder startForEngine:@"Dolphin" completion:completion];
}

- (void)stopWithCompletion:(void (^)(NSURL* _Nullable, NSError* _Nullable))completion {
  [self.sharedRecorder stopWithCompletion:completion];
}

@end
