#import <XCTest/XCTest.h>

#import "RewindTranslation.h"

@interface RBFoldableDisplayMetricsTests : XCTestCase
@end

@implementation RBFoldableDisplayMetricsTests

- (void)testStandardIPhoneAndFoldedOuterScreenAreNotLargeUnfoldedCanvas {
    // iPhone 16 Pro Max portrait (440x956 pt)
    RBFoldableDisplayLayout proMax = RBFoldableLayoutCompute(
        CGSizeMake(440.0, 956.0),
        UIEdgeInsetsMake(62.0, 0.0, 34.0, 0.0),
        CGRectZero,
        CGRectZero,
        3.0,
        120,
        YES);
    XCTAssertFalse(proMax.isUnfoldedLargePhoneCanvas);
    XCTAssertEqual(proMax.divisionAxis, RBFoldableDivisionAxisNone);
    XCTAssertEqual(proMax.maxRefreshRateHz, 120);
    XCTAssertEqualWithAccuracy(proMax.displayScale, 3.0, 0.001);

    // iPhone Duo 5.4" outer folded screen (466x678 pt @3x)
    RBFoldableDisplayLayout duoFolded = RBFoldableLayoutCompute(
        CGSizeMake(466.0, 678.0),
        UIEdgeInsetsMake(54.0, 0.0, 34.0, 0.0),
        CGRectZero,
        CGRectZero,
        3.0,
        120,
        YES);
    XCTAssertFalse(duoFolded.isUnfoldedLargePhoneCanvas);
    XCTAssertEqual(duoFolded.divisionAxis, RBFoldableDivisionAxisNone);
}

- (void)testUnfoldedIPhoneDuoFlatInnerCanvasIsDetected {
    // iPhone Duo 7.6" inner unfolded screen portrait (626x890 pt @3x)
    RBFoldableDisplayLayout duoPortrait = RBFoldableLayoutCompute(
        CGSizeMake(626.0, 890.0),
        UIEdgeInsetsMake(24.0, 0.0, 20.0, 0.0),
        CGRectZero,
        CGRectZero,
        3.0,
        120,
        YES);
    XCTAssertTrue(duoPortrait.isUnfoldedLargePhoneCanvas);
    XCTAssertEqual(duoPortrait.divisionAxis, RBFoldableDivisionAxisNone);

    // iPhone Duo 7.6" inner unfolded screen landscape (890x626 pt @3x)
    RBFoldableDisplayLayout duoLandscape = RBFoldableLayoutCompute(
        CGSizeMake(890.0, 626.0),
        UIEdgeInsetsMake(20.0, 0.0, 20.0, 0.0),
        CGRectZero,
        CGRectZero,
        3.0,
        120,
        YES);
    XCTAssertTrue(duoLandscape.isUnfoldedLargePhoneCanvas);
    XCTAssertEqual(duoLandscape.divisionAxis, RBFoldableDivisionAxisNone);

    // iPad mini (744x1133 pt) is not phone idiom
    RBFoldableDisplayLayout ipadMini = RBFoldableLayoutCompute(
        CGSizeMake(744.0, 1133.0),
        UIEdgeInsetsMake(24.0, 0.0, 20.0, 0.0),
        CGRectZero,
        CGRectZero,
        2.0,
        60,
        NO);
    XCTAssertFalse(ipadMini.isUnfoldedLargePhoneCanvas);
}

- (void)testHorizontalHingeSplitsDSAnd3DSScreensCleanlyAcrossCrease {
    // Clamshell / tabletop fold on 7.6" inner screen (626x890 pt) with 18pt horizontal hinge crease
    const CGRect hinge = CGRectMake(0.0, 436.0, 626.0, 18.0);
    RBFoldableDisplayLayout layout = RBFoldableLayoutCompute(
        CGSizeMake(626.0, 890.0),
        UIEdgeInsetsMake(24.0, 0.0, 20.0, 0.0),
        hinge,
        CGRectZero,
        3.0,
        120,
        YES);
    XCTAssertEqual(layout.divisionAxis, RBFoldableDivisionAxisHorizontal);
    XCTAssertTrue(layout.isUnfoldedLargePhoneCanvas);
    XCTAssertLessThanOrEqual(CGRectGetMaxY(layout.primarySegmentRect), CGRectGetMinY(hinge) + 0.01);
    XCTAssertGreaterThanOrEqual(CGRectGetMinY(layout.secondarySegmentRect), CGRectGetMaxY(hinge) - 0.01);

    // Place 3DS top (400x240) and bottom (320x240) screens around the hinge.
    RBFoldableDualScreenPlacement placement =
        RBFoldableDualScreenPlace(layout, CGSizeMake(400.0, 240.0), CGSizeMake(320.0, 240.0), 4.0);
    XCTAssertTrue(placement.splitAcrossHinge);
    XCTAssertEqual(placement.divisionAxis, RBFoldableDivisionAxisHorizontal);
    XCTAssertFalse(CGRectIntersectsRect(placement.topScreenRect, hinge));
    XCTAssertFalse(CGRectIntersectsRect(placement.bottomScreenRect, hinge));
    XCTAssertFalse(CGRectIntersectsRect(placement.topScreenRect, placement.bottomScreenRect));
    XCTAssertLessThan(CGRectGetMaxY(placement.topScreenRect), CGRectGetMinY(hinge));
    XCTAssertGreaterThan(CGRectGetMinY(placement.bottomScreenRect), CGRectGetMaxY(hinge));
    // Verify aspect ratios preserved (400:240 = 5:3, 320:240 = 4:3)
    XCTAssertEqualWithAccuracy(placement.topScreenRect.size.width / placement.topScreenRect.size.height,
                               400.0 / 240.0, 0.02);
    XCTAssertEqualWithAccuracy(placement.bottomScreenRect.size.width / placement.bottomScreenRect.size.height,
                               320.0 / 240.0, 0.02);
}

- (void)testVerticalHingeSplitsScreensSideBySideAndCentersSymmetricFrame {
    // Book fold in landscape (890x626 pt) with 20pt vertical crease in the middle
    const CGRect hinge = CGRectMake(435.0, 0.0, 20.0, 626.0);
    RBFoldableDisplayLayout layout = RBFoldableLayoutCompute(
        CGSizeMake(890.0, 626.0),
        UIEdgeInsetsMake(20.0, 0.0, 20.0, 0.0),
        hinge,
        CGRectZero,
        3.0,
        120,
        YES);
    XCTAssertEqual(layout.divisionAxis, RBFoldableDivisionAxisVertical);

    RBFoldableDualScreenPlacement placement =
        RBFoldableDualScreenPlace(layout, CGSizeMake(256.0, 192.0), CGSizeMake(256.0, 192.0), 4.0);
    XCTAssertTrue(placement.splitAcrossHinge);
    XCTAssertEqual(placement.divisionAxis, RBFoldableDivisionAxisVertical);
    XCTAssertFalse(CGRectIntersectsRect(placement.topScreenRect, hinge));
    XCTAssertFalse(CGRectIntersectsRect(placement.bottomScreenRect, hinge));
    XCTAssertLessThan(CGRectGetMaxX(placement.topScreenRect), CGRectGetMinX(hinge));
    XCTAssertGreaterThan(CGRectGetMinX(placement.bottomScreenRect), CGRectGetMaxX(hinge));

    const CGRect centered = RBFoldableHingeCenteredFrame(layout, 0.0, CGRectMake(0, 0, 890, 626));
    XCTAssertEqualWithAccuracy(CGRectGetMidX(centered), CGRectGetMidX(hinge), 0.5);
}

- (void)testAvoidRectMovesOverlayClearOfHingeAndOcclusion {
    const CGRect safe = CGRectMake(0.0, 24.0, 626.0, 846.0);
    const CGRect hinge = CGRectMake(0.0, 436.0, 626.0, 18.0);
    const CGRect overlappingToast = CGRectMake(163.0, 428.0, 300.0, 34.0);

    const CGRect shifted = RBFoldableAvoidRect(overlappingToast, hinge, safe);
    XCTAssertFalse(CGRectIntersectsRect(shifted, hinge));
    XCTAssertTrue(CGRectContainsRect(safe, shifted));
}

- (void)testProMotion120HzHardwareDetectionAndLocalizedLabel {
    XCTAssertFalse(RBFoldableMachineSupportsProMotion120Hz(@"iPhone13,4")); // 12 Pro Max (60 Hz)
    XCTAssertFalse(RBFoldableMachineSupportsProMotion120Hz(@"iPhone14,5")); // 13 (60 Hz)
    XCTAssertFalse(RBFoldableMachineSupportsProMotion120Hz(@"iPhone14,7")); // 14 (60 Hz)
    XCTAssertFalse(RBFoldableMachineSupportsProMotion120Hz(@"iPhone15,4")); // 15 (60 Hz)
    XCTAssertFalse(RBFoldableMachineSupportsProMotion120Hz(@"iPhone17,3")); // 16 (60 Hz)
    XCTAssertFalse(RBFoldableMachineSupportsProMotion120Hz(@"iPhone17,4")); // 16 Plus (60 Hz)
    XCTAssertFalse(RBFoldableMachineSupportsProMotion120Hz(@"iPhone17,5")); // 16e (60 Hz)

    XCTAssertTrue(RBFoldableMachineSupportsProMotion120Hz(@"iPhone14,2"));  // 13 Pro
    XCTAssertTrue(RBFoldableMachineSupportsProMotion120Hz(@"iPhone14,3"));  // 13 Pro Max
    XCTAssertTrue(RBFoldableMachineSupportsProMotion120Hz(@"iPhone15,2"));  // 14 Pro
    XCTAssertTrue(RBFoldableMachineSupportsProMotion120Hz(@"iPhone15,3"));  // 14 Pro Max
    XCTAssertTrue(RBFoldableMachineSupportsProMotion120Hz(@"iPhone16,1"));  // 15 Pro
    XCTAssertTrue(RBFoldableMachineSupportsProMotion120Hz(@"iPhone16,2"));  // 15 Pro Max
    XCTAssertTrue(RBFoldableMachineSupportsProMotion120Hz(@"iPhone17,1"));  // 16 Pro
    XCTAssertTrue(RBFoldableMachineSupportsProMotion120Hz(@"iPhone17,2"));  // 16 Pro Max
    XCTAssertTrue(RBFoldableMachineSupportsProMotion120Hz(@"iPhone18,3"));  // 17
    XCTAssertTrue(RBFoldableMachineSupportsProMotion120Hz(@"iPhone18,4"));  // Air

    XCTAssertEqualObjects(RBFoldableIncompatibleIPhoneLabel(@"fr_FR"), @"iPhone non compatible");
    XCTAssertEqualObjects(RBFoldableIncompatibleIPhoneLabel(@"en_US"), @"Incompatible iPhone");
}

@end
