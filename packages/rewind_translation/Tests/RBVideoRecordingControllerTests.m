// SPDX-License-Identifier: GPL-2.0-or-later
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <UIKit/UIKit.h>
#import <XCTest/XCTest.h>
#include <math.h>
#import "../ios/Classes/Public/RewindTranslation.h"

@interface RBTestCaptureSource : NSObject <RBVideoRecordingCaptureSource>
@property(nonatomic, getter=isAvailable) BOOL available;
@property(nonatomic, getter=isRecording) BOOL recording;
@property(nonatomic, getter=isMicrophoneEnabled) BOOL microphoneEnabled;
@property(nonatomic) NSUInteger starts;
@property(nonatomic) NSUInteger stops;
@property(nonatomic, copy) RBVideoRecordingSampleHandler handler;
@end

@implementation RBTestCaptureSource
- (instancetype)init {
    self = [super init];
    if (self) { _available = YES; _microphoneEnabled = YES; }
    return self;
}
- (void)startCaptureWithHandler:(RBVideoRecordingSampleHandler)handler
             completionHandler:(void (^)(NSError * _Nullable))completion {
    ++self.starts;
    self.handler = handler;
    self.recording = YES;
    if (completion) completion(nil);
}
- (void)stopCaptureWithHandler:(void (^)(NSError * _Nullable))completion {
    ++self.stops;
    self.recording = NO;
    if (completion) completion(nil);
}
@end

static CMSampleBufferRef RBMakeVideoSample(int index, int rate, int orientation) CF_RETURNS_RETAINED {
    CVPixelBufferRef pixel = NULL;
    NSDictionary *attrs = @{
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
    };
    if (CVPixelBufferCreate(kCFAllocatorDefault, 360, 640, kCVPixelFormatType_32BGRA,
                            (__bridge CFDictionaryRef)attrs, &pixel) != kCVReturnSuccess) return NULL;
    CVPixelBufferLockBaseAddress(pixel, 0);
    uint8_t *bytes = (uint8_t *)CVPixelBufferGetBaseAddress(pixel);
    size_t stride = CVPixelBufferGetBytesPerRow(pixel);
    for (size_t r = 0; r < 640; ++r) {
        for (size_t c = 0; c < 360; ++c) {
            uint8_t *px = bytes + r * stride + c * 4;
            px[0] = (uint8_t)((index * 4) % 256);
            px[1] = (uint8_t)(c % 256);
            px[2] = (uint8_t)(r % 256);
            px[3] = 255;
        }
    }
    CVPixelBufferUnlockBaseAddress(pixel, 0);
    CMVideoFormatDescriptionRef fmt = NULL;
    CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, pixel, &fmt);
    CMSampleTimingInfo timing = {CMTimeMake(1, rate), CMTimeMake(100 * rate + index, rate), kCMTimeInvalid};
    CMSampleBufferRef sample = NULL;
    CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, pixel, fmt, &timing, &sample);
    if (sample) {
        CMSetAttachment(sample, (__bridge CFStringRef)RPVideoSampleOrientationKey,
                        (__bridge CFTypeRef)@(orientation), kCMAttachmentMode_ShouldPropagate);
    }
    if (fmt) CFRelease(fmt);
    CVPixelBufferRelease(pixel);
    return sample;
}

static CMSampleBufferRef RBMakeAudioSample(int index, int offsetSamples) CF_RETURNS_RETAINED {
    AudioStreamBasicDescription desc = {};
    desc.mSampleRate = 48000;
    desc.mFormatID = kAudioFormatLinearPCM;
    desc.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
    desc.mBytesPerPacket = desc.mBytesPerFrame = 4;
    desc.mFramesPerPacket = 1;
    desc.mChannelsPerFrame = 2;
    desc.mBitsPerChannel = 16;
    CMAudioFormatDescriptionRef fmt = NULL;
    CMAudioFormatDescriptionCreate(kCFAllocatorDefault, &desc, 0, NULL, 0, NULL, NULL, &fmt);
    CMBlockBufferRef block = NULL;
    CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, 960 * 4,
                                       kCFAllocatorDefault, NULL, 0, 960 * 4, 0, &block);
    CMBlockBufferFillDataBytes(0, block, 0, 960 * 4);
    CMSampleBufferRef sample = NULL;
    CMAudioSampleBufferCreateReadyWithPacketDescriptions(
        kCFAllocatorDefault, block, fmt, 960,
        CMTimeMake(4800000 + index * 960 + offsetSamples, 48000), NULL, &sample);
    if (fmt) CFRelease(fmt);
    if (block) CFRelease(block);
    return sample;
}

static double RBCenterBlue(CVPixelBufferRef pixel) {
    if (!pixel || CVPixelBufferLockBaseAddress(pixel, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return NAN;
    const uint8_t *bytes = (const uint8_t *)CVPixelBufferGetBaseAddress(pixel);
    size_t stride = CVPixelBufferGetBytesPerRow(pixel);
    size_t left = CVPixelBufferGetWidth(pixel) / 2 - 8;
    size_t top = CVPixelBufferGetHeight(pixel) / 2 - 8;
    double sum = 0.0;
    for (size_t r = top; r < top + 16; ++r) {
        for (size_t c = left; c < left + 16; ++c) {
            sum += bytes[r * stride + c * 4];
        }
    }
    CVPixelBufferUnlockBaseAddress(pixel, kCVPixelBufferLock_ReadOnly);
    return sum / 256.0;
}

@interface RBVideoRecordingControllerTests : XCTestCase
@end

@implementation RBVideoRecordingControllerTests

- (void)testRefusesOverlapAndDisablesMicrophone {
    RBTestCaptureSource *src = [[RBTestCaptureSource alloc] init];
    src.recording = YES;
    RBVideoRecordingController *rec = [[RBVideoRecordingController alloc] initWithCaptureSource:src];
    XCTestExpectation *exp = [self expectationWithDescription:@"refused"];
    [rec startForEngine:@"Test" completion:^(NSError *error) {
        XCTAssertTrue(NSThread.isMainThread);
        XCTAssertNotNil(error);
        [exp fulfill];
    }];
    [self waitForExpectations:@[exp] timeout:2];
    XCTAssertEqual(src.starts, (NSUInteger)0);
    XCTAssertEqual(rec.state, RBVideoRecordingStateIdle);
}

- (void)testBackgroundStopsButResignActiveDoesNot {
    RBTestCaptureSource *src = [[RBTestCaptureSource alloc] init];
    RBVideoRecordingController *rec = [[RBVideoRecordingController alloc] initWithCaptureSource:src];
    XCTestExpectation *started = [self expectationWithDescription:@"started"];
    XCTestExpectation *stopped = [self expectationWithDescription:@"stopped"];
    rec.statusHandler = ^(RBVideoRecordingState state, NSError * _Nullable error) {
        (void)error;
        if (state == RBVideoRecordingStateIdle) [stopped fulfill];
    };
    [rec startForEngine:@"Test" completion:^(NSError *error) {
        XCTAssertNil(error);
        XCTAssertFalse(src.isMicrophoneEnabled);
        [started fulfill];
    }];
    [self waitForExpectations:@[started] timeout:2];
    @try {
        [NSNotificationCenter.defaultCenter postNotificationName:UIApplicationWillResignActiveNotification object:nil];
        XCTAssertTrue(rec.isActive);
        XCTAssertEqual(src.stops, (NSUInteger)0);
        [NSNotificationCenter.defaultCenter postNotificationName:UIApplicationDidEnterBackgroundNotification object:nil];
        [self waitForExpectations:@[stopped] timeout:3];
        XCTAssertEqual(src.stops, (NSUInteger)1);
    } @finally {
        [NSNotificationCenter.defaultCenter postNotificationName:UIApplicationWillEnterForegroundNotification object:nil];
        [NSNotificationCenter.defaultCenter postNotificationName:UIApplicationDidBecomeActiveNotification object:nil];
    }
}

- (void)testZeroCopy60FpsMP4WithAudioAndNoFallback {
    RBTestCaptureSource *src = [[RBTestCaptureSource alloc] init];
    RBVideoRecordingController *rec = [[RBVideoRecordingController alloc] initWithCaptureSource:src];
    XCTestExpectation *start = [self expectationWithDescription:@"start"];
    [rec startForEngine:@"UnitZeroCopy" completion:^(NSError *error) {
        XCTAssertNil(error);
        [start fulfill];
    }];
    [self waitForExpectations:@[start] timeout:2];

    for (int i = 0; i < 60; ++i) {
        CMSampleBufferRef v = RBMakeVideoSample(i, 60, 6);
        XCTAssertNotEqual(v, NULL);
        if (v) { src.handler(v, RPSampleBufferTypeVideo, nil); CFRelease(v); }
        if (i < 50) {
            CMSampleBufferRef a = RBMakeAudioSample(i, i == 0 ? -480 : 0);
            if (a) { src.handler(a, RPSampleBufferTypeAudioApp, nil); CFRelease(a); }
        }
        [NSThread sleepForTimeInterval:0.008];
    }

    XCTestExpectation *done = [self expectationWithDescription:@"done"];
    __block NSURL *outURL = nil;
    [rec stopWithCompletion:^(NSURL *url, NSError *error) {
        XCTAssertNil(error);
        XCTAssertNotNil(url);
        outURL = url;
        [done fulfill];
    }];
    [self waitForExpectations:@[done] timeout:10];

    NSDictionary<NSString *, NSNumber *> *stats = rec.statistics;
    XCTAssertGreaterThan(stats[@"zeroCopyFrames"].unsignedLongLongValue, (unsigned long long)30);
    XCTAssertEqual(stats[@"fallbackFrames"].unsignedLongLongValue, (unsigned long long)0);
    XCTAssertEqual(stats[@"fps"].integerValue, 60);
    XCTAssertTrue([outURL.path containsString:@"/Documents/Recordings/UnitZeroCopy/"]);

    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:outURL options:nil];
    NSArray<AVAssetTrack *> *videoTracks = [asset tracksWithMediaType:AVMediaTypeVideo];
    NSArray<AVAssetTrack *> *audioTracks = [asset tracksWithMediaType:AVMediaTypeAudio];
    XCTAssertEqual(videoTracks.count, (NSUInteger)1);
    XCTAssertEqual(audioTracks.count, (NSUInteger)1);

    NSError *err = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&err];
    XCTAssertNil(err);
    AVAssetReaderTrackOutput *out = [[AVAssetReaderTrackOutput alloc]
        initWithTrack:videoTracks.firstObject
        outputSettings:@{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)}];
    [reader addOutput:out];
    XCTAssertTrue([reader startReading]);

    double prevPts = -1.0, firstBlue = NAN, lastBlue = NAN;
    NSUInteger count = 0;
    CMSampleBufferRef s = NULL;
    while ((s = [out copyNextSampleBuffer])) {
        CVPixelBufferRef px = CMSampleBufferGetImageBuffer(s);
        if (px) {
            double pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(s));
            XCTAssertGreaterThan(pts, prevPts);
            prevPts = pts;
            double b = RBCenterBlue(px);
            if (count == 0) firstBlue = b;
            lastBlue = b;
            ++count;
        }
        CFRelease(s);
    }
    XCTAssertGreaterThan(count, (NSUInteger)30);
    XCTAssertGreaterThan(lastBlue, firstBlue + 40.0);
    [NSFileManager.defaultManager removeItemAtURL:outURL error:nil];
}

- (void)testOrientationFlipTriggersLazyFallbackAnd120HzIsCapped {
    RBTestCaptureSource *src = [[RBTestCaptureSource alloc] init];
    RBVideoRecordingController *rec = [[RBVideoRecordingController alloc] initWithCaptureSource:src];
    XCTestExpectation *start = [self expectationWithDescription:@"start"];
    [rec startForEngine:@"UnitFlip" completion:^(NSError *error) {
        XCTAssertNil(error);
        [start fulfill];
    }];
    [self waitForExpectations:@[start] timeout:2];

    for (int i = 0; i < 120; ++i) {
        int orientation = (i >= 90 && i < 100) ? 8 : 6;
        CMSampleBufferRef v = RBMakeVideoSample(i, 120, orientation);
        if (v) { src.handler(v, RPSampleBufferTypeVideo, nil); CFRelease(v); }
        [NSThread sleepForTimeInterval:0.008];
    }

    XCTestExpectation *done = [self expectationWithDescription:@"done"];
    __block NSURL *outURL = nil;
    [rec stopWithCompletion:^(NSURL *url, NSError *error) {
        XCTAssertNil(error);
        outURL = url;
        [done fulfill];
    }];
    [self waitForExpectations:@[done] timeout:10];

    NSDictionary<NSString *, NSNumber *> *stats = rec.statistics;
    XCTAssertLessThanOrEqual(stats[@"encoded"].unsignedLongLongValue, (unsigned long long)65);
    XCTAssertGreaterThan(stats[@"fallbackFrames"].unsignedLongLongValue, (unsigned long long)0);
    if (outURL) [NSFileManager.defaultManager removeItemAtURL:outURL error:nil];
}

@end
