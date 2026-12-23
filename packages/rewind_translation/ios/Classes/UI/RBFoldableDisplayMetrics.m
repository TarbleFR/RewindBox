#import "../Public/RewindTranslation.h"

#import <math.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <sys/sysctl.h>

// =============================================================================
// RewindBox Shared Foldable / iPhone Duo Display Metrics
//
// Zero compile-time iOS 27 SDK symbols: compiles cleanly on Xcode 26.3 / iOS 26
// SDK while dynamically introspecting iOS 27.1+ `UIView.reservedRegions`
// (`.division` hinge crease and `.occlusion` camera/island cutout) at runtime.
// =============================================================================

static const CGFloat kRBFoldableMinSegmentExtent = 80.0;
static const CGFloat kRBFoldableUnfoldedMinShortSide = 560.0;
static const CGFloat kRBFoldableUnfoldedMinLongSide = 760.0;

static BOOL RBRectIsUsable(CGRect r) {
    return !CGRectIsNull(r) && !CGRectIsInfinite(r) && !CGRectIsEmpty(r) &&
           isfinite(r.origin.x) && isfinite(r.origin.y) &&
           isfinite(r.size.width) && isfinite(r.size.height) &&
           r.size.width > 0.5 && r.size.height > 0.5;
}

static CGFloat RBSanitizeInset(CGFloat value) {
    return (isfinite(value) && value > 0.0) ? value : 0.0;
}

static UIScreen * _Nullable RBActiveForegroundWindowSceneScreen(void) {
    if (!NSThread.isMainThread) return nil;
    UIApplication *app = UIApplication.sharedApplication;
    if (app == nil) return nil;
    UIScreen *fallbackSceneScreen = nil;
    for (UIScene *scene in app.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        UIScreen *screen = windowScene.screen;
        if (screen == nil) continue;
        const BOOL isAppRole = [scene.session.role isEqualToString:UIWindowSceneSessionRoleApplication];
        if (scene.activationState == UISceneActivationStateForegroundActive && isAppRole) {
            return screen;
        }
        if (fallbackSceneScreen == nil && isAppRole) {
            fallbackSceneScreen = screen;
        }
    }
    return fallbackSceneScreen;
}

UIScreen * _Nullable RBFoldableScreenForView(UIView * _Nullable view) {
    if (view != nil) {
        UIWindow *window = view.window;
        if (window != nil) {
            if (window.windowScene.screen != nil) {
                return window.windowScene.screen;
            }
            if (window.screen != nil) {
                return window.screen;
            }
        }
    }
    UIScreen *sceneScreen = RBActiveForegroundWindowSceneScreen();
    if (sceneScreen != nil) return sceneScreen;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return UIScreen.mainScreen;
#pragma clang diagnostic pop
}

CGFloat RBFoldableNativeScaleForView(UIView * _Nullable view) {
    UIScreen *screen = RBFoldableScreenForView(view);
    CGFloat scale = screen != nil ? screen.nativeScale : 0.0;
    if (!isfinite(scale) || scale <= 0.0) {
        scale = screen != nil ? screen.scale : 0.0;
    }
    if (!isfinite(scale) || scale <= 0.0) {
        scale = view != nil ? view.contentScaleFactor : 0.0;
    }
    return (isfinite(scale) && scale > 0.0) ? scale : 2.0;
}

NSInteger RBFoldableMaxRefreshRateForView(UIView * _Nullable view) {
    UIScreen *screen = RBFoldableScreenForView(view);
    const NSInteger hz = screen != nil ? screen.maximumFramesPerSecond : 60;
    if (hz >= 60 && hz <= 240) {
        return hz;
    }
    return 60;
}

CGRect RBFoldableInitialBoundsForView(UIView * _Nullable view) {
    if (view != nil && RBRectIsUsable(view.window.bounds)) {
        return view.window.bounds;
    }
    if (NSThread.isMainThread) {
        UIApplication *app = UIApplication.sharedApplication;
        for (UIScene *scene in app.connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            if (![scene.session.role isEqualToString:UIWindowSceneSessionRoleApplication]) continue;
            UIWindowScene *ws = (UIWindowScene *)scene;
            for (UIWindow *win in ws.windows) {
                if (win.isKeyWindow && RBRectIsUsable(win.bounds)) {
                    return win.bounds;
                }
            }
            if (ws.windows.firstObject != nil && RBRectIsUsable(ws.windows.firstObject.bounds)) {
                return ws.windows.firstObject.bounds;
            }
            if (ws.screen != nil && RBRectIsUsable(ws.screen.bounds)) {
                return ws.screen.bounds;
            }
        }
    }
    UIScreen *screen = RBFoldableScreenForView(view);
    if (screen != nil && RBRectIsUsable(screen.bounds)) {
        return screen.bounds;
    }
    return CGRectMake(0.0, 0.0, 390.0, 844.0);
}

// =============================================================================
// Runtime Dynamic Introspection of iOS 27.1+ UIView.reservedRegions
// =============================================================================

static CGRect RBExtractRectFromRegionObject(id region) {
    if (region == nil) return CGRectZero;
    if ([region isKindOfClass:[NSValue class]]) {
        const char *objCType = [(NSValue *)region objCType];
        if (objCType != NULL && strstr(objCType, "CGRect") != NULL) {
            return [(NSValue *)region CGRectValue];
        }
        return CGRectZero;
    }
    if ([region isKindOfClass:[UILayoutGuide class]]) {
        return ((UILayoutGuide *)region).layoutFrame;
    }
    static NSArray<NSString *> *kRectKeys = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        kRectKeys = @[ @"rect", @"frame", @"layoutFrame", @"bounds" ];
    });
    for (NSString *key in kRectKeys) {
        SEL sel = NSSelectorFromString(key);
        if (![region respondsToSelector:sel]) continue;
        @try {
            id val = [region valueForKey:key];
            if ([val isKindOfClass:[NSValue class]]) {
                CGRect r = [(NSValue *)val CGRectValue];
                if (RBRectIsUsable(r)) return r;
            }
        } @catch (NSException * __unused ex) {
        }
    }
    return CGRectZero;
}

typedef NS_ENUM(NSInteger, RBReservedRegionClassification) {
    RBReservedRegionClassificationUnknown = 0,
    RBReservedRegionClassificationDivision = 1,
    RBReservedRegionClassificationOcclusion = 2,
};

static RBReservedRegionClassification RBClassifyRegionObject(id region, CGRect rect, CGRect viewBounds) {
    if (region == nil || !RBRectIsUsable(rect)) {
        return RBReservedRegionClassificationUnknown;
    }
    // 1. Inspect textual kind/type/class/description tokens if present.
    static NSArray<NSString *> *kKindKeys = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        kKindKeys = @[ @"kind", @"regionKind", @"type", @"role" ];
    });
    NSMutableString *tokens = [NSMutableString string];
    NSString *clsName = NSStringFromClass([region class]);
    if (clsName != nil) {
        [tokens appendString:clsName.lowercaseString];
        [tokens appendString:@" "];
    }
    for (NSString *key in kKindKeys) {
        SEL sel = NSSelectorFromString(key);
        if (![region respondsToSelector:sel]) continue;
        @try {
            id val = [region valueForKey:key];
            if ([val isKindOfClass:[NSString class]]) {
                [tokens appendString:((NSString *)val).lowercaseString];
                [tokens appendString:@" "];
            } else if (val != nil && ![val isKindOfClass:[NSNumber class]]) {
                NSString *desc = [val description];
                if (desc != nil) {
                    [tokens appendString:desc.lowercaseString];
                    [tokens appendString:@" "];
                }
            }
        } @catch (NSException * __unused ex) {
        }
    }
    @try {
        NSString *desc = [region description];
        if (desc != nil && desc.length < 256) {
            [tokens appendString:desc.lowercaseString];
        }
    } @catch (NSException * __unused ex) {
    }

    if ([tokens containsString:@"division"] || [tokens containsString:@"hinge"] ||
        [tokens containsString:@"fold"] || [tokens containsString:@"crease"] ||
        [tokens containsString:@"split"]) {
        return RBReservedRegionClassificationDivision;
    }
    if ([tokens containsString:@"occlusion"] || [tokens containsString:@"camera"] ||
        [tokens containsString:@"island"] || [tokens containsString:@"cutout"] ||
        [tokens containsString:@"notch"]) {
        return RBReservedRegionClassificationOcclusion;
    }

    // 2. Geometry fallback for opaque enum-backed region objects:
    // A physical fold division spans most of one axis across the middle of the view,
    // while camera/Dynamic Island occlusions sit near an edge and stay localized.
    const CGFloat vw = viewBounds.size.width;
    const CGFloat vh = viewBounds.size.height;
    if (vw > 1.0 && vh > 1.0) {
        const BOOL spansHorizontalBand =
            rect.size.width >= vw * 0.70 && rect.size.height <= vh * 0.25 &&
            CGRectGetMinY(rect) >= vh * 0.20 && CGRectGetMaxY(rect) <= vh * 0.80;
        const BOOL spansVerticalBand =
            rect.size.height >= vh * 0.70 && rect.size.width <= vw * 0.25 &&
            CGRectGetMinX(rect) >= vw * 0.20 && CGRectGetMaxX(rect) <= vw * 0.80;
        if (spansHorizontalBand || spansVerticalBand) {
            return RBReservedRegionClassificationDivision;
        }
    }
    return RBReservedRegionClassificationOcclusion;
}

static void RBInspectReservedRegionsForView(UIView * _Nullable view,
                                            CGRect *outDivision,
                                            CGRect *outOcclusion) {
    if (outDivision != NULL) *outDivision = CGRectZero;
    if (outOcclusion != NULL) *outOcclusion = CGRectZero;
    if (view == nil || !RBRectIsUsable(view.bounds)) return;

    const CGRect bounds = view.bounds;
    CGRect division = CGRectNull;
    CGRect occlusion = CGRectNull;

    SEL reservedRegionsSel = NSSelectorFromString(@"reservedRegions");
    if ([view respondsToSelector:reservedRegionsSel]) {
        @try {
            id regions = ((id (*)(id, SEL))objc_msgSend)(view, reservedRegionsSel);
            if ([regions conformsToProtocol:@protocol(NSFastEnumeration)]) {
                for (id item in (id<NSFastEnumeration>)regions) {
                    CGRect rect = RBExtractRectFromRegionObject(item);
                    if (!RBRectIsUsable(rect)) continue;
                    rect = CGRectIntersection(rect, bounds);
                    if (!RBRectIsUsable(rect)) continue;
                    const RBReservedRegionClassification kind = RBClassifyRegionObject(item, rect, bounds);
                    if (kind == RBReservedRegionClassificationDivision) {
                        division = CGRectIsNull(division) ? rect : CGRectUnion(division, rect);
                    } else if (kind == RBReservedRegionClassificationOcclusion) {
                        occlusion = CGRectIsNull(occlusion) ? rect : CGRectUnion(occlusion, rect);
                    }
                }
            } else if (regions != nil) {
                // Handle single-guide / container object exposing `.division` / `.occlusion` properties.
                SEL divSel = NSSelectorFromString(@"division");
                if ([regions respondsToSelector:divSel]) {
                    id divObj = ((id (*)(id, SEL))objc_msgSend)(regions, divSel);
                    CGRect r = CGRectIntersection(RBExtractRectFromRegionObject(divObj), bounds);
                    if (RBRectIsUsable(r)) division = r;
                }
                SEL occSel = NSSelectorFromString(@"occlusion");
                if ([regions respondsToSelector:occSel]) {
                    id occObj = ((id (*)(id, SEL))objc_msgSend)(regions, occSel);
                    CGRect r = CGRectIntersection(RBExtractRectFromRegionObject(occObj), bounds);
                    if (RBRectIsUsable(r)) occlusion = r;
                }
            }
        } @catch (NSException * __unused ex) {
        }
    }

    if (outDivision != NULL && !CGRectIsNull(division)) {
        *outDivision = division;
    }
    if (outOcclusion != NULL && !CGRectIsNull(occlusion)) {
        *outOcclusion = occlusion;
    }
}

// =============================================================================
// Pure Deterministic Geometry
// =============================================================================

RBFoldableDisplayLayout RBFoldableLayoutCompute(CGSize viewSize,
                                                UIEdgeInsets safeInsets,
                                                CGRect divisionRect,
                                                CGRect occlusionRect,
                                                CGFloat displayScale,
                                                NSInteger maxRefreshRateHz,
                                                BOOL isPhoneIdiom) {
    RBFoldableDisplayLayout layout;
    memset(&layout, 0, sizeof(layout));

    const CGFloat w = (isfinite(viewSize.width) && viewSize.width > 1.0) ? viewSize.width : 1.0;
    const CGFloat h = (isfinite(viewSize.height) && viewSize.height > 1.0) ? viewSize.height : 1.0;
    CGFloat sTop = RBSanitizeInset(safeInsets.top);
    CGFloat sLeft = RBSanitizeInset(safeInsets.left);
    CGFloat sBottom = RBSanitizeInset(safeInsets.bottom);
    CGFloat sRight = RBSanitizeInset(safeInsets.right);
    if (sLeft + sRight >= w * 0.5) {
        sLeft = 0.0;
        sRight = 0.0;
    }
    if (sTop + sBottom >= h * 0.5) {
        sTop = 0.0;
        sBottom = 0.0;
    }

    const CGRect viewBounds = CGRectMake(0.0, 0.0, w, h);
    const CGRect safeRect = CGRectMake(sLeft, sTop, MAX(1.0, w - sLeft - sRight), MAX(1.0, h - sTop - sBottom));

    layout.viewSize = CGSizeMake(w, h);
    layout.safeInsets = UIEdgeInsetsMake(sTop, sLeft, sBottom, sRight);
    layout.displayScale = (isfinite(displayScale) && displayScale > 0.0) ? displayScale : 2.0;
    layout.maxRefreshRateHz = (maxRefreshRateHz >= 60 && maxRefreshRateHz <= 240) ? maxRefreshRateHz : 60;
    layout.primarySegmentRect = safeRect;
    layout.secondarySegmentRect = CGRectZero;
    layout.divisionAxis = RBFoldableDivisionAxisNone;

    if (RBRectIsUsable(occlusionRect)) {
        CGRect clippedOcc = CGRectIntersection(occlusionRect, viewBounds);
        if (RBRectIsUsable(clippedOcc)) {
            layout.occlusionRect = clippedOcc;
        }
    }

    if (RBRectIsUsable(divisionRect)) {
        CGRect div = CGRectIntersection(divisionRect, viewBounds);
        if (RBRectIsUsable(div)) {
            const BOOL horizontalCrease = (div.size.width >= div.size.height);
            if (horizontalCrease) {
                const CGFloat topH = CGRectGetMinY(div) - CGRectGetMinY(safeRect);
                const CGFloat bottomY = CGRectGetMaxY(div);
                const CGFloat bottomH = CGRectGetMaxY(safeRect) - bottomY;
                if (topH >= kRBFoldableMinSegmentExtent && bottomH >= kRBFoldableMinSegmentExtent) {
                    layout.divisionRect = div;
                    layout.divisionAxis = RBFoldableDivisionAxisHorizontal;
                    layout.primarySegmentRect =
                        CGRectMake(CGRectGetMinX(safeRect), CGRectGetMinY(safeRect), safeRect.size.width, topH);
                    layout.secondarySegmentRect =
                        CGRectMake(CGRectGetMinX(safeRect), bottomY, safeRect.size.width, bottomH);
                }
            } else {
                const CGFloat leftW = CGRectGetMinX(div) - CGRectGetMinX(safeRect);
                const CGFloat rightX = CGRectGetMaxX(div);
                const CGFloat rightW = CGRectGetMaxX(safeRect) - rightX;
                if (leftW >= kRBFoldableMinSegmentExtent && rightW >= kRBFoldableMinSegmentExtent) {
                    layout.divisionRect = div;
                    layout.divisionAxis = RBFoldableDivisionAxisVertical;
                    layout.primarySegmentRect =
                        CGRectMake(CGRectGetMinX(safeRect), CGRectGetMinY(safeRect), leftW, safeRect.size.height);
                    layout.secondarySegmentRect =
                        CGRectMake(rightX, CGRectGetMinY(safeRect), rightW, safeRect.size.height);
                }
            }
        }
    }

    const CGFloat shortSide = MIN(w, h);
    const CGFloat longSide = MAX(w, h);
    layout.isUnfoldedLargePhoneCanvas =
        isPhoneIdiom &&
        (layout.divisionAxis != RBFoldableDivisionAxisNone ||
         (shortSide >= kRBFoldableUnfoldedMinShortSide && longSide >= kRBFoldableUnfoldedMinLongSide));

    return layout;
}

RBFoldableDisplayLayout RBFoldableLayoutForView(UIView * _Nullable view) {
    const CGSize viewSize = (view != nil && RBRectIsUsable(view.bounds))
                                ? view.bounds.size
                                : RBFoldableInitialBoundsForView(view).size;
    const UIEdgeInsets safeInsets = (view != nil) ? view.safeAreaInsets : UIEdgeInsetsZero;
    CGRect divisionRect = CGRectZero;
    CGRect occlusionRect = CGRectZero;
    RBInspectReservedRegionsForView(view, &divisionRect, &occlusionRect);

    const CGFloat scale = RBFoldableNativeScaleForView(view);
    const NSInteger maxHz = RBFoldableMaxRefreshRateForView(view);
    const BOOL isPhoneIdiom = (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone);
    return RBFoldableLayoutCompute(viewSize, safeInsets, divisionRect, occlusionRect, scale, maxHz, isPhoneIdiom);
}

static CGRect RBAspectFitInRect(CGRect container, CGSize aspectSize, CGFloat alignX, CGFloat alignY) {
    if (!RBRectIsUsable(container)) return CGRectZero;
    const CGFloat aw = (isfinite(aspectSize.width) && aspectSize.width > 0.0) ? aspectSize.width : 4.0;
    const CGFloat ah = (isfinite(aspectSize.height) && aspectSize.height > 0.0) ? aspectSize.height : 3.0;
    const CGFloat scale = MIN(container.size.width / aw, container.size.height / ah);
    const CGFloat fw = MAX(1.0, aw * scale);
    const CGFloat fh = MAX(1.0, ah * scale);
    const CGFloat fx = CGRectGetMinX(container) + (container.size.width - fw) * alignX;
    const CGFloat fy = CGRectGetMinY(container) + (container.size.height - fh) * alignY;
    return CGRectMake(fx, fy, fw, fh);
}

RBFoldableDualScreenPlacement RBFoldableDualScreenPlace(RBFoldableDisplayLayout layout,
                                                        CGSize topAspectSize,
                                                        CGSize bottomAspectSize,
                                                        CGFloat hingeMargin) {
    RBFoldableDualScreenPlacement result;
    memset(&result, 0, sizeof(result));
    result.divisionAxis = layout.divisionAxis;

    if (layout.divisionAxis == RBFoldableDivisionAxisNone ||
        !RBRectIsUsable(layout.primarySegmentRect) ||
        !RBRectIsUsable(layout.secondarySegmentRect)) {
        result.splitAcrossHinge = NO;
        return result;
    }

    const CGFloat margin = (isfinite(hingeMargin) && hingeMargin > 0.0) ? hingeMargin : 0.0;

    if (layout.divisionAxis == RBFoldableDivisionAxisHorizontal) {
        // Clamshell / tabletop fold: top screen hugs the top side of the hinge,
        // bottom screen hugs the bottom side of the hinge — just like a real DS / 3DS.
        CGRect topPane = layout.primarySegmentRect;
        CGRect bottomPane = layout.secondarySegmentRect;
        if (topPane.size.height > margin + 20.0) {
            topPane.size.height -= margin;
        }
        if (bottomPane.size.height > margin + 20.0) {
            bottomPane.origin.y += margin;
            bottomPane.size.height -= margin;
        }
        result.topScreenRect = RBAspectFitInRect(topPane, topAspectSize, 0.5, 1.0);
        result.bottomScreenRect = RBAspectFitInRect(bottomPane, bottomAspectSize, 0.5, 0.0);
    } else {
        // Book / vertical fold: primary screen hugs the left side of the hinge,
        // secondary screen hugs the right side of the hinge.
        CGRect leftPane = layout.primarySegmentRect;
        CGRect rightPane = layout.secondarySegmentRect;
        if (leftPane.size.width > margin + 20.0) {
            leftPane.size.width -= margin;
        }
        if (rightPane.size.width > margin + 20.0) {
            rightPane.origin.x += margin;
            rightPane.size.width -= margin;
        }
        result.topScreenRect = RBAspectFitInRect(leftPane, topAspectSize, 1.0, 0.5);
        result.bottomScreenRect = RBAspectFitInRect(rightPane, bottomAspectSize, 0.0, 0.5);
    }

    result.unionRect = CGRectUnion(result.topScreenRect, result.bottomScreenRect);
    result.splitAcrossHinge = RBRectIsUsable(result.topScreenRect) && RBRectIsUsable(result.bottomScreenRect);
    return result;
}

CGRect RBFoldableHingeCenteredFrame(RBFoldableDisplayLayout layout,
                                    CGFloat topChromeInset,
                                    CGRect fallbackFrame) {
    if (layout.divisionAxis == RBFoldableDivisionAxisNone || !RBRectIsUsable(layout.divisionRect)) {
        return fallbackFrame;
    }
    const CGFloat safeLeft = layout.safeInsets.left;
    const CGFloat safeRight = layout.safeInsets.right;
    const CGFloat safeTop = layout.safeInsets.top + MAX(0.0, topChromeInset);
    const CGFloat safeBottom = layout.safeInsets.bottom;
    const CGFloat availW = MAX(1.0, layout.viewSize.width - safeLeft - safeRight);
    const CGFloat availH = MAX(1.0, layout.viewSize.height - safeTop - safeBottom);

    if (layout.divisionAxis == RBFoldableDivisionAxisHorizontal) {
        const CGFloat midY = CGRectGetMidY(layout.divisionRect);
        const CGFloat halfTop = midY - safeTop;
        const CGFloat halfBottom = (layout.viewSize.height - safeBottom) - midY;
        const CGFloat halfH = MIN(halfTop, halfBottom);
        if (halfH < kRBFoldableMinSegmentExtent) {
            return fallbackFrame;
        }
        return CGRectMake(safeLeft, midY - halfH, availW, halfH * 2.0);
    }

    // Vertical division: center horizontally around the vertical hinge midpoint.
    const CGFloat midX = CGRectGetMidX(layout.divisionRect);
    const CGFloat halfLeft = midX - safeLeft;
    const CGFloat halfRight = (layout.viewSize.width - safeRight) - midX;
    const CGFloat halfW = MIN(halfLeft, halfRight);
    if (halfW < kRBFoldableMinSegmentExtent) {
        return fallbackFrame;
    }
    return CGRectMake(midX - halfW, safeTop, halfW * 2.0, availH);
}

CGRect RBFoldableAvoidRect(CGRect candidate,
                           CGRect forbidden,
                           CGRect containerSafeRect) {
    if (!RBRectIsUsable(candidate) || !RBRectIsUsable(forbidden) || !RBRectIsUsable(containerSafeRect)) {
        return candidate;
    }
    if (!CGRectIntersectsRect(candidate, forbidden)) {
        return candidate;
    }

    const CGFloat pad = 6.0;
    const CGFloat cw = candidate.size.width;
    const CGFloat ch = candidate.size.height;

    // Candidate shift positions: above, below, left, right of `forbidden`.
    const CGPoint options[4] = {
        CGPointMake(candidate.origin.x, CGRectGetMinY(forbidden) - ch - pad),
        CGPointMake(candidate.origin.x, CGRectGetMaxY(forbidden) + pad),
        CGPointMake(CGRectGetMinX(forbidden) - cw - pad, candidate.origin.y),
        CGPointMake(CGRectGetMaxX(forbidden) + pad, candidate.origin.y),
    };

    CGFloat bestDist = CGFLOAT_MAX;
    CGRect best = candidate;
    BOOL found = NO;
    for (int i = 0; i < 4; ++i) {
        CGRect shifted = CGRectMake(options[i].x, options[i].y, cw, ch);
        // Clamp within container safe rect.
        if (CGRectGetMinX(shifted) < CGRectGetMinX(containerSafeRect)) {
            shifted.origin.x = CGRectGetMinX(containerSafeRect);
        }
        if (CGRectGetMaxX(shifted) > CGRectGetMaxX(containerSafeRect)) {
            shifted.origin.x = CGRectGetMaxX(containerSafeRect) - cw;
        }
        if (CGRectGetMinY(shifted) < CGRectGetMinY(containerSafeRect)) {
            shifted.origin.y = CGRectGetMinY(containerSafeRect);
        }
        if (CGRectGetMaxY(shifted) > CGRectGetMaxY(containerSafeRect)) {
            shifted.origin.y = CGRectGetMaxY(containerSafeRect) - ch;
        }
        if (CGRectIntersectsRect(shifted, forbidden)) {
            continue;
        }
        const CGFloat dx = shifted.origin.x - candidate.origin.x;
        const CGFloat dy = shifted.origin.y - candidate.origin.y;
        const CGFloat dist = hypot(dx, dy);
        if (dist < bestDist) {
            bestDist = dist;
            best = shifted;
            found = YES;
        }
    }
    return found ? best : candidate;
}

// =============================================================================
// ProMotion 120 Hz Hardware Compatibility & Localized Label
// =============================================================================

static NSString *RBFoldableCurrentMachineIdentifier(void) {
    char buf[128] = {0};
    size_t len = sizeof(buf) - 1;
    if (sysctlbyname("hw.machine", buf, &len, NULL, 0) != 0 || len == 0) {
        return @"";
    }
    buf[sizeof(buf) - 1] = '\0';
    return [NSString stringWithUTF8String:buf] ?: @"";
}

BOOL RBFoldableMachineSupportsProMotion120Hz(NSString * _Nullable machine) {
    if (machine.length == 0 || ![machine hasPrefix:@"iPhone"]) {
        return NO;
    }
    const char *s = machine.UTF8String;
    if (s == NULL) return NO;
    int major = 0, minor = 0;
    if (sscanf(s, "iPhone%d,%d", &major, &minor) != 2) {
        return NO;
    }
    // iPhone 17 lineup (iPhone18,x) and newer all ship with ProMotion 120 Hz.
    if (major >= 18) return YES;
    // iPhone 16 Pro (17,1) & 16 Pro Max (17,2) have ProMotion; 16 / 16 Plus / 16e (17,3..5) are 60 Hz.
    if (major == 17) return (minor == 1 || minor == 2);
    // iPhone 15 Pro (16,1) & 15 Pro Max (16,2) have ProMotion.
    if (major == 16) return (minor == 1 || minor == 2);
    // iPhone 14 Pro (15,2) & 14 Pro Max (15,3) have ProMotion; 15 / 15 Plus (15,4..5) are 60 Hz.
    if (major == 15) return (minor == 2 || minor == 3);
    // iPhone 13 Pro (14,2) & 13 Pro Max (14,3) introduced ProMotion; 13 / mini / SE3 / 14 / 14 Plus are 60 Hz.
    if (major == 14) return (minor == 2 || minor == 3);
    return NO;
}

BOOL RBFoldableSupportsProMotion120Hz(UIView * _Nullable view) {
    if (RBFoldableMaxRefreshRateForView(view) >= 100) {
        return YES;
    }
    // Low Power Mode temporarily caps UIScreen.maximumFramesPerSecond to 60 Hz
    // even on ProMotion iPhones; verify the hardware model before marking it incompatible.
    if (NSProcessInfo.processInfo.lowPowerModeEnabled) {
        return RBFoldableMachineSupportsProMotion120Hz(RBFoldableCurrentMachineIdentifier());
    }
    return NO;
}

NSString *RBFoldableIncompatibleIPhoneLabel(NSString * _Nullable locale) {
    NSString *tag = locale.length > 0 ? locale : (NSLocale.preferredLanguages.firstObject ?: @"en");
    NSString *lower = [tag.lowercaseString stringByReplacingOccurrencesOfString:@"_" withString:@"-"];
    if ([lower hasPrefix:@"fr"]) return @"iPhone non compatible";
    if ([lower hasPrefix:@"es"]) return @"iPhone no compatible";
    if ([lower hasPrefix:@"de"]) return @"Nicht kompatibles iPhone";
    if ([lower hasPrefix:@"it"]) return @"iPhone non compatibile";
    if ([lower hasPrefix:@"pt"]) return @"iPhone incompatível";
    if ([lower hasPrefix:@"ru"]) return @"Несовместимый iPhone";
    if ([lower hasPrefix:@"id"]) return @"iPhone tidak kompatibel";
    if ([lower hasPrefix:@"ja"]) return @"非対応の iPhone";
    if ([lower hasPrefix:@"ko"]) return @"호환되지 않는 iPhone";
    if ([lower hasPrefix:@"zh"]) {
        if ([lower containsString:@"hant"] || [lower containsString:@"-tw"] ||
            [lower containsString:@"-hk"] || [lower containsString:@"-mo"]) {
            return @"不相容的 iPhone";
        }
        return @"不兼容的 iPhone";
    }
    return @"Incompatible iPhone";
}
