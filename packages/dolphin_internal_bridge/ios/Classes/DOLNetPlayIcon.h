// Vector renderer for the RewindBox Network (Netplay) icon:
// clean 1:1 square monochrome rounded-outline network globe matching RewindBox's
// in-game HUD and menu iconography (`line.3.horizontal`, `chart.xyaxis.line`, `monitor-outline`).
#pragma once
#import <UIKit/UIKit.h>
#import <math.h>

NS_ASSUME_NONNULL_BEGIN

static inline UIImage* DOLNetPlayIconImage(CGSize size) {
  UIGraphicsImageRendererFormat* fmt = [UIGraphicsImageRendererFormat defaultFormat];
  fmt.opaque = NO;
  UIGraphicsImageRenderer* renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:fmt];
  UIImage* rendered = [renderer imageWithActions:^(UIGraphicsImageRendererContext* ctx) {
    (void)ctx;
    // 24x24 canonical design canvas centered inside requested size.
    const CGFloat s = MIN(size.width, size.height) / 24.0;
    const CGFloat ox = (size.width - 24.0 * s) * 0.5;
    const CGFloat oy = (size.height - 24.0 * s) * 0.5;
    const CGFloat cx = ox + 12.0 * s;
    const CGFloat cy = oy + 12.0 * s;
    const CGFloat r = 9.1 * s;
    const CGFloat rx = 4.5 * s;
    const CGFloat latDy = 3.5 * s;
    const CGFloat latDx = sqrt(r * r - latDy * latDy);

    [UIColor.whiteColor setStroke];

    // Outer globe ring.
    UIBezierPath* outer = [UIBezierPath bezierPathWithOvalInRect:
        CGRectMake(cx - r, cy - r, r * 2.0, r * 2.0)];
    outer.lineWidth = 1.65 * s;
    outer.lineCapStyle = kCGLineCapRound;
    outer.lineJoinStyle = kCGLineJoinRound;
    [outer stroke];

    // Inner meridian ellipse + upper/lower latitude chords clipped to outer ring.
    UIBezierPath* inner = [UIBezierPath bezierPathWithOvalInRect:
        CGRectMake(cx - rx, cy - r, rx * 2.0, r * 2.0)];
    [inner moveToPoint:CGPointMake(cx - latDx, cy - latDy)];
    [inner addLineToPoint:CGPointMake(cx + latDx, cy - latDy)];
    [inner moveToPoint:CGPointMake(cx - latDx, cy + latDy)];
    [inner addLineToPoint:CGPointMake(cx + latDx, cy + latDy)];
    inner.lineWidth = 1.45 * s;
    inner.lineCapStyle = kCGLineCapRound;
    inner.lineJoinStyle = kCGLineJoinRound;
    [inner stroke];
  }];
  return [rendered imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

NS_ASSUME_NONNULL_END
