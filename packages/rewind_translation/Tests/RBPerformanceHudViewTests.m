#import <UIKit/UIKit.h>
#import <XCTest/XCTest.h>
#include <math.h>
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

- (void)testGpuEffectiveMaxClockFormattingGuardrailsAndCompactLayout {
    RBPerformanceHudView *hud = [[RBPerformanceHudView alloc] initWithFrame:CGRectMake(0, 0, 246, 102)];
    [hud layoutIfNeeded];
    UILabel *timing = RBTestFindLabelWithIdentifier(hud, hud.timingAccessibilityIdentifier);
    XCTAssertNotNil(timing);
    XCTAssertTrue(timing.adjustsFontSizeToFitWidth);

    // 1. Default / unavailable (-1.0) preserves the exact legacy timing format.
    RBPerformanceHudSnapshot *snap = [[RBPerformanceHudSnapshot alloc] init];
    XCTAssertLessThan(snap.gpuEffectiveMaxClockMs, 0.0);
    snap.fps = 60.0;
    snap.speedPercent = 100.0;
    snap.gpuMs = 14.8;
    snap.p99Ms = 20.2;
    snap.displayRefreshHz = 120.0;
    [hud updateWithSnapshot:snap];
    XCTAssertEqualObjects(timing.text, @"GPU 14.8 ms · p99 20.2 ms · 120 Hz");
    XCTAssertTrue([hud.accessibilityValue containsString:@"GPU 14.8 ms · p99 20.2 ms · 120 Hz"]);

    // 2. Non-finite, zero, negative, and > gpuMs values never fabricate an @max suffix.
    const double invalidEffectiveValues[] = {0.0, -3.5, NAN, -INFINITY, INFINITY, 18.0};
    for (NSUInteger i = 0; i < sizeof(invalidEffectiveValues) / sizeof(invalidEffectiveValues[0]); ++i) {
        snap.gpuEffectiveMaxClockMs = invalidEffectiveValues[i];
        [hud updateWithSnapshot:snap];
        XCTAssertEqualObjects(timing.text, @"GPU 14.8 ms · p99 20.2 ms · 120 Hz");
        XCTAssertFalse([hud.accessibilityValue containsString:@"@max"]);
    }

    // 3. Near full GPU clock (< 1.15x DVFS ratio) keeps the clean raw format.
    snap.gpuMs = 14.8;
    snap.gpuEffectiveMaxClockMs = 13.5; // 1.096x < 1.15x
    [hud updateWithSnapshot:snap];
    XCTAssertEqualObjects(timing.text, @"GPU 14.8 ms · p99 20.2 ms · 120 Hz");
    XCTAssertFalse([hud.accessibilityValue containsString:@"@max"]);

    snap.gpuMs = 11.4;
    snap.gpuEffectiveMaxClockMs = 10.0; // 1.14x < 1.15x
    [hud updateWithSnapshot:snap];
    XCTAssertEqualObjects(timing.text, @"GPU 11.4 ms · p99 20.2 ms · 120 Hz");

    // 4. Exact 1.15x boundary and strong DVFS downclock show compact "(~X.X @max)".
    snap.gpuMs = 11.5;
    snap.gpuEffectiveMaxClockMs = 10.0;
    [hud updateWithSnapshot:snap];
    XCTAssertEqualObjects(timing.text, @"GPU 11.5 ms (~10.0 @max) · p99 20.2 ms · 120 Hz");

    snap.gpuMs = 14.8;
    snap.gpuEffectiveMaxClockMs = 1.6;
    [hud updateWithSnapshot:snap];
    XCTAssertEqualObjects(timing.text, @"GPU 14.8 ms (~1.6 @max) · p99 20.2 ms · 120 Hz");
    XCTAssertTrue([hud.accessibilityValue containsString:@"GPU 14.8 ms (~1.6 @max) · p99 20.2 ms · 120 Hz"]);

    // 5. Verify no horizontal truncation on narrow portrait (246 pt) and standard (258 pt) cards.
    const CGFloat widths[] = {246.0, 258.0, 268.0};
    for (NSUInteger wIdx = 0; wIdx < sizeof(widths) / sizeof(widths[0]); ++wIdx) {
        hud.frame = CGRectMake(0, 0, widths[wIdx], 102);
        [hud layoutIfNeeded];
        const CGSize naturalSize = [timing.text sizeWithAttributes:@{NSFontAttributeName : timing.font}];
        const CGFloat minScaledWidth = naturalSize.width * timing.minimumScaleFactor;
        XCTAssertLessThanOrEqual(minScaledWidth, timing.bounds.size.width + 0.5);

        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:hud.bounds.size];
        UIImage *img = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            [hud.layer renderInContext:ctx.CGContext];
        }];
        XCTAssertNotNil(img.CGImage);
    }
}

- (void)testGpuDvfsEstimatorCalibrationGlitchRejectionClampAndConfigReset {
    RBGpuDvfsEstimator *est = [[RBGpuDvfsEstimator alloc] init];
    XCTAssertFalse(est.isCalibrated);
    XCTAssertEqual(est.sampleCount, (NSUInteger)0);
    XCTAssertEqualWithAccuracy(est.dvfsScale, 1.0, 1e-6);
    XCTAssertLessThan([est effectiveGpuMsForRawGpuMs:15.2], 0.0);

    // Invalid / out-of-range reference durations must be ignored.
    const uint64_t cfgA = 0x1001u;
    const double invalidRefs[] = {0.0, -0.5, 0.01, 0.029, 55.0, NAN, INFINITY, -INFINITY};
    for (NSUInteger i = 0; i < sizeof(invalidRefs) / sizeof(invalidRefs[0]); ++i) {
        [est recordReferencePassMs:invalidRefs[i] configKey:cfgA];
    }
    XCTAssertEqual(est.sampleCount, (NSUInteger)0);
    XCTAssertFalse(est.isCalibrated);

    // Warm-up requires 3 valid samples before producing an estimate.
    [est recordReferencePassMs:0.25 configKey:cfgA];
    [est recordReferencePassMs:0.25 configKey:cfgA];
    XCTAssertEqual(est.sampleCount, (NSUInteger)2);
    XCTAssertFalse(est.isCalibrated);
    XCTAssertLessThan([est effectiveGpuMsForRawGpuMs:15.2], 0.0);

    [est recordReferencePassMs:0.25 configKey:cfgA];
    XCTAssertTrue(est.isCalibrated);
    XCTAssertEqualWithAccuracy(est.referenceFloorMs, 0.25, 1e-6);
    XCTAssertEqualWithAccuracy(est.dvfsScale, 1.0, 1e-6);
    XCTAssertEqualWithAccuracy([est effectiveGpuMsForRawGpuMs:15.2], 15.2, 1e-3);

    // A single anomalous low-duration glitch must not poison referenceFloorMs.
    [est recordReferencePassMs:0.04 configKey:cfgA];
    [est recordReferencePassMs:0.25 configKey:cfgA];
    XCTAssertEqualWithAccuracy(est.referenceFloorMs, 0.25, 1e-6);
    XCTAssertEqualWithAccuracy(est.dvfsScale, 1.0, 1e-6);

    // Sustained ~8x DVFS downclock (0.25 ms -> 2.00 ms) converges to ~8x scale (~1.9 ms @max).
    for (NSUInteger i = 0; i < 20; ++i) {
        [est recordReferencePassMs:2.00 configKey:cfgA];
    }
    XCTAssertEqualWithAccuracy(est.referenceFloorMs, 0.25, 1e-6);
    XCTAssertGreaterThan(est.dvfsScale, 7.5);
    XCTAssertLessThanOrEqual(est.dvfsScale, 8.05);
    const double eff8x = [est effectiveGpuMsForRawGpuMs:15.2];
    XCTAssertGreaterThan(eff8x, 1.8);
    XCTAssertLessThan(eff8x, 2.1);

    // Invalid raw GPU values always return < 0 even when calibrated.
    XCTAssertLessThan([est effectiveGpuMsForRawGpuMs:0.0], 0.0);
    XCTAssertLessThan([est effectiveGpuMsForRawGpuMs:-2.0], 0.0);
    XCTAssertLessThan([est effectiveGpuMsForRawGpuMs:NAN], 0.0);

    // Extreme slowdown (> 10x) clamps strictly to 10.0x.
    for (NSUInteger i = 0; i < 25; ++i) {
        [est recordReferencePassMs:3.75 configKey:cfgA];
    }
    XCTAssertEqualWithAccuracy(est.dvfsScale, 10.0, 1e-6);
    XCTAssertEqualWithAccuracy([est effectiveGpuMsForRawGpuMs:15.0], 1.5, 1e-3);

    // Resolution / FI / pipeline mode change (different configKey) resets calibration immediately.
    const uint64_t cfgB = 0x2002u;
    [est recordReferencePassMs:0.50 configKey:cfgB];
    XCTAssertEqual(est.sampleCount, (NSUInteger)1);
    XCTAssertFalse(est.isCalibrated);
    XCTAssertLessThan([est effectiveGpuMsForRawGpuMs:15.0], 0.0);

    [est recordReferencePassMs:0.50 configKey:cfgB];
    [est recordReferencePassMs:0.50 configKey:cfgB];
    XCTAssertTrue(est.isCalibrated);
    XCTAssertEqualWithAccuracy(est.referenceFloorMs, 0.50, 1e-6);
    XCTAssertEqualWithAccuracy(est.dvfsScale, 1.0, 1e-6);

    // Phase-locked reference variant computes exact matched-window scale without EMA lag.
    [est recordReferencePassMs:0.25 configKey:cfgB];
    [est recordReferencePassMs:0.25 configKey:cfgB];
    [est recordReferencePassMs:0.25 configKey:cfgB];
    XCTAssertEqualWithAccuracy([est effectiveGpuMsForRawGpuMs:12.0 referenceMs:1.50], 2.0, 1e-3);
    XCTAssertEqualWithAccuracy([est effectiveGpuMsForRawGpuMs:12.0 referenceMs:0.25], 12.0, 1e-3);
    XCTAssertEqualWithAccuracy([est effectiveGpuMsForRawGpuMs:12.0 referenceMs:5.00], 1.2, 1e-3); // clamped 10x

    // Explicit reset clears calibration cleanly.
    [est reset];
    XCTAssertFalse(est.isCalibrated);
    XCTAssertEqual(est.sampleCount, (NSUInteger)0);
    XCTAssertEqualWithAccuracy(est.referenceFloorMs, 0.0, 1e-6);
    XCTAssertLessThan([est effectiveGpuMsForRawGpuMs:10.0], 0.0);
}

@end
