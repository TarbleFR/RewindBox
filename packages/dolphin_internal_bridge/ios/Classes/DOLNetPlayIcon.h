// Vector renderer matching the RewindBox multiplayer (Netplay) icon:
// two linked rounded controllers with D-pad, diagonal buttons, connecting bar and central node.
#pragma once
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

static inline void DOLAppendGamepadPath(UIBezierPath* path, CGFloat ox, CGFloat oy, CGFloat s) {
  // Normalized unit space: pad occupies x in [0..35], y in [0..22]
  // Outer silhouette: two circular side lobes with flat top and gentle bottom indent.
  const CGFloat r = 10.6 * s;
  const CGFloat lx = ox + r;
  const CGFloat rx = ox + 35.0 * s - r;
  const CGFloat cy = oy + 11.0 * s;
  const CGFloat topY = cy - r;
  const CGFloat midX = (lx + rx) * 0.5;
  const CGFloat notchY = cy + 6.8 * s;

  UIBezierPath* body = [UIBezierPath bezierPath];
  [body moveToPoint:CGPointMake(lx, topY)];
  [body addLineToPoint:CGPointMake(rx, topY)];
  [body addArcWithCenter:CGPointMake(rx, cy) radius:r startAngle:-M_PI_2 endAngle:M_PI_2 + 0.35 clockwise:YES];
  [body addQuadCurveToPoint:CGPointMake(lx + r * sin(0.35), cy + r * cos(0.35))
               controlPoint:CGPointMake(midX, notchY)];
  [body addArcWithCenter:CGPointMake(lx, cy) radius:r startAngle:M_PI_2 - 0.35 endAngle:-M_PI_2 clockwise:YES];
  [body closePath];
  [path appendPath:body];

  // D-pad cutout (rounded plus, even-odd fill)
  const CGFloat dcx = ox + 10.2 * s;
  const CGFloat dcy = cy + 0.2 * s;
  const CGFloat armLen = 10.6 * s;
  const CGFloat armThick = 3.2 * s;
  const CGFloat armRad = armThick * 0.45;
  UIBezierPath* hBar = [UIBezierPath bezierPathWithRoundedRect:
      CGRectMake(dcx - armLen * 0.5, dcy - armThick * 0.5, armLen, armThick) cornerRadius:armRad];
  UIBezierPath* vBar = [UIBezierPath bezierPathWithRoundedRect:
      CGRectMake(dcx - armThick * 0.5, dcy - armLen * 0.5, armThick, armLen) cornerRadius:armRad];
  // Use union-like even-odd safe single cross polygon with rounded corners
  UIBezierPath* cross = [UIBezierPath bezierPath];
  const CGFloat hl = armLen * 0.5;
  const CGFloat ht = armThick * 0.5;
  const CGFloat cr = MIN(armRad, ht * 0.8);
  // Build clean 12-vertex cross without self-overlap so even-odd fill punches out cleanly!
  const CGPoint pts[12] = {
    CGPointMake(dcx - ht, dcy - hl),
    CGPointMake(dcx + ht, dcy - hl),
    CGPointMake(dcx + ht, dcy - ht),
    CGPointMake(dcx + hl, dcy - ht),
    CGPointMake(dcx + hl, dcy + ht),
    CGPointMake(dcx + ht, dcy + ht),
    CGPointMake(dcx + ht, dcy + hl),
    CGPointMake(dcx - ht, dcy + hl),
    CGPointMake(dcx - ht, dcy + ht),
    CGPointMake(dcx - hl, dcy + ht),
    CGPointMake(dcx - hl, dcy - ht),
    CGPointMake(dcx - ht, dcy - ht),
  };
  (void)hBar;
  (void)vBar;
  for (int i = 0; i < 12; ++i) {
    const CGPoint prev = pts[(i + 11) % 12];
    const CGPoint curr = pts[i];
    const CGPoint next = pts[(i + 1) % 12];
    const BOOL outerCorner = (i == 0 || i == 1 || i == 3 || i == 4 || i == 6 || i == 7 || i == 9 || i == 10);
    if (!outerCorner) {
      if (i == 0) [cross moveToPoint:curr];
      else [cross addLineToPoint:curr];
      continue;
    }
    const CGFloat dx1 = curr.x - prev.x, dy1 = curr.y - prev.y;
    const CGFloat l1 = hypot(dx1, dy1);
    const CGFloat dx2 = next.x - curr.x, dy2 = next.y - curr.y;
    const CGFloat l2 = hypot(dx2, dy2);
    const CGPoint p1 = CGPointMake(curr.x - (dx1 / l1) * cr, curr.y - (dy1 / l1) * cr);
    const CGPoint p2 = CGPointMake(curr.x + (dx2 / l2) * cr, curr.y + (dy2 / l2) * cr);
    if (i == 0) [cross moveToPoint:p1];
    else [cross addLineToPoint:p1];
    [cross addQuadCurveToPoint:p2 controlPoint:curr];
  }
  [cross closePath];
  [path appendPath:cross];

  // Two diagonal face buttons (cutouts via even-odd rule)
  const CGFloat b1r = 2.35 * s;
  const CGFloat b2r = 2.75 * s;
  [path appendPath:[UIBezierPath bezierPathWithOvalInRect:
      CGRectMake(ox + 22.0 * s - b1r, cy + 2.4 * s - b1r, b1r * 2.0, b1r * 2.0)]];
  [path appendPath:[UIBezierPath bezierPathWithOvalInRect:
      CGRectMake(ox + 28.0 * s - b2r, cy - 0.8 * s - b2r, b2r * 2.0, b2r * 2.0)]];
}

static inline UIImage* DOLNetPlayIconImage(CGSize size) {
  UIGraphicsImageRendererFormat* fmt = [UIGraphicsImageRendererFormat defaultFormat];
  fmt.opaque = NO;
  UIGraphicsImageRenderer* renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:fmt];
  UIImage* rendered = [renderer imageWithActions:^(UIGraphicsImageRendererContext* ctx) {
    // Design canvas: width 84 units, height 24 units (centered inside requested size).
    const CGFloat canvasW = 84.0;
    const CGFloat canvasH = 24.0;
    const CGFloat s = MIN(size.width / canvasW, size.height / canvasH);
    const CGFloat ox = (size.width - canvasW * s) * 0.5;
    const CGFloat oy = (size.height - canvasH * s) * 0.5;

    // 1. Connecting link bar + central circle (solid, no even-odd overlap with pads)
    [UIColor.whiteColor setFill];
    const CGFloat cy = oy + 12.0 * s;
    const CGFloat barH = 3.4 * s;
    UIBezierPath* link = [UIBezierPath bezierPathWithRect:
        CGRectMake(ox + 33.5 * s, cy - barH * 0.5, 17.0 * s, barH)];
    [link fill];
    const CGFloat nodeR = 4.4 * s;
    UIBezierPath* node = [UIBezierPath bezierPathWithOvalInRect:
        CGRectMake(ox + 42.0 * s - nodeR, cy - nodeR, nodeR * 2.0, nodeR * 2.0)];
    [node fill];

    // 2. Left and right controllers (even-odd fill punches D-pad and buttons cleanly)
    UIBezierPath* pads = [UIBezierPath bezierPath];
    pads.usesEvenOddFillRule = YES;
    DOLAppendGamepadPath(pads, ox + 0.0, oy + 1.0 * s, s);
    DOLAppendGamepadPath(pads, ox + 49.0 * s, oy + 1.0 * s, s);
    [pads fill];
  }];
  return [rendered imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

NS_ASSUME_NONNULL_END
