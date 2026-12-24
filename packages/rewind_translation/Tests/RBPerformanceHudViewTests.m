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

- (void)testSeparatesInterpolatedFpsFromDisplayRefreshHzAndRenders120FpsGraph {
    RBPerformanceHudView *hud = [[RBPerformanceHudView alloc] initWithFrame:CGRectMake(0, 0, 258, 102)];
    [hud layoutIfNeeded];

    // 60 -> 120 FPS interpolated on a 120 Hz ProMotion display.
    RBPerformanceHudSnapshot *snap = [[RBPerformanceHudSnapshot alloc] init];
    snap.engineName = @"mGBA";
    snap.fps = 59.7;
    snap.presentedFps = 119.6;
    snap.targetFps = 59.73;
    snap.displayRefreshHz = 120.0;
    snap.speedPercent = 100.0;
    snap.resolutionText = @"240×160 MFX FI";
    snap.cpuModeText = @"INT";
    snap.graphicsApiText = @"SW·M4";
    snap.gpuMs = 1.9;
    snap.p99Ms = 16.8;
    snap.ramMb = 420.0;
    snap.thermalState = 0;
    snap.localeIdentifier = @"fr";
    [hud updateWithSnapshot:snap];
    [hud updateWithSnapshot:snap];
    XCTAssertTrue([hud.accessibilityValue containsString:@"59.7→120 FPS · 100% · 240×160 MFX FI · INT · SW·M4"]);
    XCTAssertTrue([hud.accessibilityValue containsString:@"GPU 1.9 ms · p99 16.8 ms · 120 Hz"]);

    // Render 120 FPS graph with both native (green) and presented (cyan) curves.
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:hud.bounds.size];
    UIImage *img120 = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [hud.layer renderInContext:ctx.CGContext];
    }];
    XCTAssertNotNil(img120.CGImage);

    // Intermittent FI drop + PAL 50 -> 100 FPS at 120 Hz renders cleanly without crashing.
    RBPerformanceHudSnapshot *palNoFi = [[RBPerformanceHudSnapshot alloc] init];
    palNoFi.fps = 50.0;
    palNoFi.targetFps = 50.0;
    palNoFi.displayRefreshHz = 60.0;
    palNoFi.speedPercent = 100.0;
    palNoFi.gpuMs = 2.0;
    palNoFi.p99Ms = 20.0;
    [hud updateWithSnapshot:palNoFi];
    XCTAssertTrue([hud.accessibilityValue containsString:@"50.0 FPS · 100%"]);
    XCTAssertTrue([hud.accessibilityValue containsString:@"GPU 2.0 ms · p99 20.0 ms · 60 Hz"]);

    RBPerformanceHudSnapshot *palFi = [[RBPerformanceHudSnapshot alloc] init];
    palFi.fps = 50.0;
    palFi.presentedFps = 100.0;
    palFi.targetFps = 50.0;
    palFi.displayRefreshHz = 120.0;
    palFi.speedPercent = 100.0;
    [hud updateWithSnapshot:palFi];
    [hud updateWithSnapshot:palFi];
    XCTAssertTrue([hud.accessibilityValue containsString:@"50.0→100 FPS · 100%"]);
    UIImage *imgPal = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [hud.layer renderInContext:ctx.CGContext];
    }];
    XCTAssertNotNil(imgPal.CGImage);
}

static UILabel *RBTestFindLabelWithIdentifier(UIView *root, NSString *identifier) {
    for (UIView *subview in root.subviews) {
        if ([subview isKindOfClass:[UILabel class]] &&
            [subview.accessibilityIdentifier isEqualToString:identifier]) {
            return (UILabel *)subview;
        }
        UILabel *nested = RBTestFindLabelWithIdentifier(subview, identifier);
        if (nested) return nested;
    }
    return nil;
}

- (void)testTargetFpsColorsNative30WithoutInventingSpeedPercent {
    UIColor *green = [RBPerformanceHudView fpsColorForValue:60.0];
    UIColor *yellow = [RBPerformanceHudView fpsColorForValue:50.0];
    UIColor *red = [RBPerformanceHudView fpsColorForValue:30.0];

    RBPerformanceHudView *hud = [[RBPerformanceHudView alloc] initWithFrame:CGRectMake(0, 0, 258, 102)];
    UILabel *primary = RBTestFindLabelWithIdentifier(hud, hud.primaryAccessibilityIdentifier);
    XCTAssertNotNil(primary);

    RBPerformanceHudSnapshot *snap = [[RBPerformanceHudSnapshot alloc] init];
    snap.engineName = @"RPCS3";
    snap.cpuModeText = @"JIT";
    snap.graphicsApiText = @"M4";
    snap.fps = 30.0;
    snap.targetFps = 30.0;
    [hud updateWithSnapshot:snap];
    XCTAssertFalse([hud.accessibilityValue containsString:@"%"]);
    XCTAssertEqualObjects(primary.textColor, green);

    snap.fps = 24.0;
    [hud updateWithSnapshot:snap];
    XCTAssertFalse([hud.accessibilityValue containsString:@"%"]);
    XCTAssertEqualObjects(primary.textColor, yellow);

    snap.fps = 18.0;
    [hud updateWithSnapshot:snap];
    XCTAssertFalse([hud.accessibilityValue containsString:@"%"]);
    XCTAssertEqualObjects(primary.textColor, red);

    snap.targetFps = 60.0;
    snap.fps = 59.0;
    [hud updateWithSnapshot:snap];
    XCTAssertEqualObjects(primary.textColor, green);

    snap.fps = 30.0;
    [hud updateWithSnapshot:snap];
    XCTAssertEqualObjects(primary.textColor, red);

    // Engines supplying neither speedPercent nor targetFps keep the raw FPS fallback.
    RBPerformanceHudView *rawHud = [[RBPerformanceHudView alloc] initWithFrame:CGRectMake(0, 0, 258, 102)];
    UILabel *rawPrimary = RBTestFindLabelWithIdentifier(rawHud, rawHud.primaryAccessibilityIdentifier);
    XCTAssertNotNil(rawPrimary);
    RBPerformanceHudSnapshot *rawSnap = [[RBPerformanceHudSnapshot alloc] init];
    rawSnap.fps = 30.0;
    [rawHud updateWithSnapshot:rawSnap];
    XCTAssertEqualObjects(rawPrimary.textColor, red);
}

@end
