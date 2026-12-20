#import <UIKit/UIKit.h>
#import <XCTest/XCTest.h>
#import "../ios/Classes/Public/RewindTranslation.h"

@interface RBPerformanceHudViewTests : XCTestCase
@end

@implementation RBPerformanceHudViewTests

- (void)testDefaultsAndResetDoNotInventMetrics {
    RBPerformanceHudView *hud = [[RBPerformanceHudView alloc] initWithFrame:CGRectMake(0, 0, 246, 102)];
    hud.localeIdentifier = @"fr";
    hud.engineName = @"TestCore";
    [hud layoutIfNeeded];
    XCTAssertEqual(hud.sampleCount, (NSUInteger)0);
    XCTAssertFalse(hud.userInteractionEnabled);
    XCTAssertTrue([hud.accessibilityValue containsString:@"TestCore · démarrage…"]);
    XCTAssertTrue([hud.accessibilityValue containsString:@"GPU — ms · p99 — ms"]);
    XCTAssertGreaterThan([RBPerformanceHudView processFootprintMB], 0.0);
    XCTAssertGreaterThanOrEqual([RBPerformanceHudView processCpuSeconds], 0.0);

    hud.localeIdentifier = @"en_US";
    XCTAssertTrue([hud.accessibilityValue containsString:@"TestCore · starting…"]);
}

- (void)testUpdatesLabelsRecordsCurveAndRenders {
    RBPerformanceHudView *hud = [[RBPerformanceHudView alloc] initWithFrame:CGRectMake(0, 0, 246, 102)];
    RBPerformanceHudSnapshot *snap = [[RBPerformanceHudSnapshot alloc] init];
    snap.fps = 59.8;
    snap.speedPercent = 100.0;
    snap.resolutionText = @"4×";
    snap.cpuModeText = @"JIT";
    snap.graphicsApiText = @"M4";
    snap.gpuMs = 1.8;
    snap.p99Ms = 16.9;
    snap.ramMb = 1536.0;
    snap.thermalState = 1;
    snap.localeIdentifier = @"fr";
    [hud updateWithSnapshot:snap];
    XCTAssertEqual(hud.sampleCount, (NSUInteger)1);
    XCTAssertTrue([hud.accessibilityValue containsString:@"59.8 FPS · 100% · 4× · JIT · M4"]);
    XCTAssertTrue([hud.accessibilityValue containsString:@"GPU 1.8 ms · p99 16.9 ms"]);
    XCTAssertTrue([hud.accessibilityValue containsString:@"RAM 1.50 Go"]);
    XCTAssertTrue([hud.accessibilityValue containsString:@"Therm: Modéré"]);

    RBPerformanceHudSnapshot *enSnap = [[RBPerformanceHudSnapshot alloc] init];
    enSnap.fps = 30.0;
    enSnap.presentedFps = 60.0;
    enSnap.cpuPercent = 42.0;
    enSnap.frameMs = 16.4;
    enSnap.ramMb = 2048.0;
    enSnap.secondarySystemText = @"Swap 0.50 GB";
    enSnap.highlightSecondarySystem = YES;
    enSnap.thermalState = 1;
    enSnap.localeIdentifier = @"en";
    [hud updateWithSnapshot:enSnap];
    XCTAssertTrue([hud.accessibilityValue containsString:@"30.0→60 FPS"]);
    XCTAssertTrue([hud.accessibilityValue containsString:@"CPU 42%"]);
    XCTAssertTrue([hud.accessibilityValue containsString:@"RAM 2.00 GB · Swap 0.50 GB · Therm: Fair"]);

    for (NSUInteger i = 0; i < 80; ++i) {
        [hud recordFrameTimeMs:(i == 79 ? 32.0 : 16.6)];
        snap.fps = 58.0 + (i % 3);
        [hud updateWithSnapshot:snap];
    }
    XCTAssertEqual(hud.sampleCount, (NSUInteger)60);
    XCTAssertEqualWithAccuracy([hud computedP99Ms], 32.0, 0.01);

    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:hud.bounds.size];
    UIImage *img = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [hud.layer renderInContext:ctx.CGContext];
    }];
    XCTAssertNotNil(img.CGImage);

    [hud reset];
    XCTAssertEqual(hud.sampleCount, (NSUInteger)0);
    XCTAssertLessThan([hud computedP99Ms], 0.0);
}

- (void)testSpeedPercentColorKeepsPal50AndNative30GreenAtFullSpeed {
    UIColor *green = [RBPerformanceHudView fpsColorForValue:60.0];
    UIColor *yellow = [RBPerformanceHudView fpsColorForValue:50.0];
    UIColor *red = [RBPerformanceHudView fpsColorForValue:30.0];

    // Native 50 Hz PAL, 30 FPS and 25 FPS running at 100% speed must be green.
    XCTAssertEqualObjects([RBPerformanceHudView fpsColorForValue:50.0 speedPercent:100.0], green);
    XCTAssertEqualObjects([RBPerformanceHudView fpsColorForValue:49.8 speedPercent:99.6], green);
    XCTAssertEqualObjects([RBPerformanceHudView fpsColorForValue:30.0 speedPercent:100.0], green);
    XCTAssertEqualObjects([RBPerformanceHudView fpsColorForValue:25.0 speedPercent:100.0], green);
    XCTAssertEqualObjects([RBPerformanceHudView fpsColorForValue:47.5 speedPercent:95.0], green);

    // Slowdown on 60 Hz NTSC (50 FPS = 83.3%) or PAL (42 FPS = 84%) stays yellow; <75% turns red.
    XCTAssertEqualObjects([RBPerformanceHudView fpsColorForValue:50.0 speedPercent:83.3], yellow);
    XCTAssertEqualObjects([RBPerformanceHudView fpsColorForValue:42.0 speedPercent:84.0], yellow);
    XCTAssertEqualObjects([RBPerformanceHudView fpsColorForValue:35.0 speedPercent:70.0], red);
    XCTAssertEqualObjects([RBPerformanceHudView fpsColorForValue:30.0 speedPercent:60.0], red);

    // Rounding boundary must match displayed integer percentage ("95%" green, "75%" yellow).
    XCTAssertEqualObjects([RBPerformanceHudView fpsColorForValue:47.3 speedPercent:94.6], green);
    XCTAssertEqualObjects([RBPerformanceHudView fpsColorForValue:47.2 speedPercent:94.4], yellow);
    XCTAssertEqualObjects([RBPerformanceHudView fpsColorForValue:37.3 speedPercent:74.6], yellow);
    XCTAssertEqualObjects([RBPerformanceHudView fpsColorForValue:37.2 speedPercent:74.4], red);

    // Missing or zero speedPercent falls back to raw FPS thresholds.
    XCTAssertEqualObjects([RBPerformanceHudView fpsColorForValue:60.0 speedPercent:-1.0], green);
    XCTAssertEqualObjects([RBPerformanceHudView fpsColorForValue:50.0 speedPercent:-1.0], yellow);
    XCTAssertEqualObjects([RBPerformanceHudView fpsColorForValue:30.0 speedPercent:0.0], red);

    // PAL 50 Hz snapshot with explicit targetFps renders cleanly.
    RBPerformanceHudView *palHud = [[RBPerformanceHudView alloc] initWithFrame:CGRectMake(0, 0, 246, 102)];
    RBPerformanceHudSnapshot *palSnap = [[RBPerformanceHudSnapshot alloc] init];
    palSnap.engineName = @"Beetle Metal";
    palSnap.fps = 49.8;
    palSnap.targetFps = 49.76;
    palSnap.speedPercent = 100.0;
    [palHud updateWithSnapshot:palSnap];
    [palHud updateWithSnapshot:palSnap];
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:palHud.bounds.size];
    UIImage *img = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [palHud.layer renderInContext:ctx.CGContext];
    }];
    XCTAssertNotNil(img.CGImage);
}

@end
