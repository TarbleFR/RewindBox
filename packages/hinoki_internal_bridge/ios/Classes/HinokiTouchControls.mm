// SPDX-License-Identifier: GPL-2.0-or-later
#import "HinokiTouchControls.h"
#import "HinokiCoreABI.h"

#import <neo_touch_layout/NeoTouchLayout.h>
#include <cmath>

@interface RBHinokiButton : UIButton
@property(nonatomic, assign) uint32_t vitaBit;
@end
@implementation RBHinokiButton
@end

@interface RBHinokiTouchControlsView ()
@property(nonatomic, copy) RBHinokiButtonHandler onButtons;
@property(nonatomic, copy) RBHinokiAxesHandler onAxes;
@property(nonatomic, copy) dispatch_block_t onMenu;
@property(nonatomic, copy) void (^onRearTouch)(BOOL);
@property(nonatomic, copy) NSString* gameKey;
@property(nonatomic, strong) NSMutableArray<UIView*>* padViews;
@property(nonatomic, strong) UIButton* menuButton;
@property(nonatomic, strong) RBHinokiButton* psButton;
@property(nonatomic, strong) UIButton* rearButton;
@property(nonatomic, strong) UIView* leftStickView;
@property(nonatomic, strong) UIView* rightStickView;
@property(nonatomic, strong) UIView* leftThumbView;
@property(nonatomic, strong) UIView* rightThumbView;
@property(nonatomic, assign) uint32_t touchButtonsMask;
@property(nonatomic, assign) float lx, ly, rx, ry;
@property(nonatomic, assign) BOOL controllerHidden;
@end

@implementation RBHinokiTouchControlsView

- (instancetype)initWithFrame:(CGRect)frame
                  gameKeyHint:(NSString*)gameKey
                   onButtons:(RBHinokiButtonHandler)onButtons
                      onAxes:(RBHinokiAxesHandler)onAxes
                      onMenu:(dispatch_block_t)onMenu
                 onRearTouch:(void (^)(BOOL enabled))onRearTouch {
  self = [super initWithFrame:frame];
  if (self) {
    _gameKey = [gameKey copy] ?: @"vita";
    _onButtons = [onButtons copy];
    _onAxes = [onAxes copy];
    _onMenu = [onMenu copy];
    _onRearTouch = [onRearTouch copy];
    _padViews = [NSMutableArray array];
    self.backgroundColor = UIColor.clearColor;
    self.multipleTouchEnabled = YES;
    [self buildControls];
  }
  return self;
}

- (UIView*)hitTest:(CGPoint)point withEvent:(UIEvent*)event {
  UIView* hit = [super hitTest:point withEvent:event];
  // Pass empty areas through so direct front/rear PS Vita touch works naturally.
  return (hit == self) ? nil : hit;
}

- (RBHinokiButton*)makeButton:(NSString*)title bit:(uint32_t)bit size:(CGFloat)size {
  RBHinokiButton* btn = [RBHinokiButton buttonWithType:UIButtonTypeCustom];
  btn.vitaBit = bit;
  btn.frame = CGRectMake(0, 0, size, size);
  btn.layer.cornerRadius = size * 0.5;
  btn.layer.borderWidth = 1.25;
  btn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.42].CGColor;
  btn.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.42];
  [btn setTitle:title forState:UIControlStateNormal];
  [btn setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.9] forState:UIControlStateNormal];
  btn.titleLabel.font = [UIFont systemFontOfSize:MAX(12, size * 0.34) weight:UIFontWeightSemibold];
  [btn addTarget:self action:@selector(buttonDown:) forControlEvents:UIControlEventTouchDown | UIControlEventTouchDragEnter];
  [btn addTarget:self action:@selector(buttonUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel | UIControlEventTouchDragExit];
  [self addSubview:btn];
  [self.padViews addObject:btn];
  return btn;
}

- (UIView*)makeStickThumb:(UIView**)thumbOut tag:(NSInteger)tag {
  CGFloat diameter = 96.0;
  UIView* base = [[UIView alloc] initWithFrame:CGRectMake(0, 0, diameter, diameter)];
  base.tag = tag;
  base.layer.cornerRadius = diameter * 0.5;
  base.layer.borderWidth = 1.25;
  base.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
  base.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.32];
  UIView* thumb = [[UIView alloc] initWithFrame:CGRectMake((diameter - 40) * 0.5, (diameter - 40) * 0.5, 40, 40)];
  thumb.layer.cornerRadius = 20.0;
  thumb.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.5];
  thumb.userInteractionEnabled = NO;
  [base addSubview:thumb];
  UIPanGestureRecognizer* pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleStickPan:)];
  pan.maximumNumberOfTouches = 1;
  [base addGestureRecognizer:pan];
  [self addSubview:base];
  [self.padViews addObject:base];
  if (thumbOut) *thumbOut = thumb;
  return base;
}

- (void)buildControls {
  // Face buttons
  [self makeButton:@"△" bit:NEO_HINOKI_BTN_TRIANGLE size:48].accessibilityIdentifier = @"tri";
  [self makeButton:@"○" bit:NEO_HINOKI_BTN_CIRCLE size:48].accessibilityIdentifier = @"cir";
  [self makeButton:@"✕" bit:NEO_HINOKI_BTN_CROSS size:48].accessibilityIdentifier = @"crs";
  [self makeButton:@"□" bit:NEO_HINOKI_BTN_SQUARE size:48].accessibilityIdentifier = @"sqr";
  // D-Pad
  [self makeButton:@"▲" bit:NEO_HINOKI_BTN_UP size:44].accessibilityIdentifier = @"up";
  [self makeButton:@"▼" bit:NEO_HINOKI_BTN_DOWN size:44].accessibilityIdentifier = @"dn";
  [self makeButton:@"◀" bit:NEO_HINOKI_BTN_LEFT size:44].accessibilityIdentifier = @"lt";
  [self makeButton:@"▶" bit:NEO_HINOKI_BTN_RIGHT size:44].accessibilityIdentifier = @"rt";
  // Shoulders
  [self makeButton:@"L" bit:NEO_HINOKI_BTN_L1 size:54].accessibilityIdentifier = @"l1";
  [self makeButton:@"R" bit:NEO_HINOKI_BTN_R1 size:54].accessibilityIdentifier = @"r1";
  // System
  RBHinokiButton* selBtn = [self makeButton:@"SELECT" bit:NEO_HINOKI_BTN_SELECT size:44];
  selBtn.accessibilityIdentifier = @"sel";
  selBtn.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
  selBtn.titleLabel.adjustsFontSizeToFitWidth = YES;
  selBtn.titleLabel.minimumScaleFactor = 0.7;

  RBHinokiButton* strBtn = [self makeButton:@"START" bit:NEO_HINOKI_BTN_START size:44];
  strBtn.accessibilityIdentifier = @"str";
  strBtn.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
  strBtn.titleLabel.adjustsFontSizeToFitWidth = YES;
  strBtn.titleLabel.minimumScaleFactor = 0.7;

  UIView* lThumb = nil;
  UIView* rThumb = nil;
  self.leftStickView = [self makeStickThumb:&lThumb tag:1];
  self.leftThumbView = lThumb;
  self.rightStickView = [self makeStickThumb:&rThumb tag:2];
  self.rightThumbView = rThumb;

  UIButton* menu = [UIButton buttonWithType:UIButtonTypeSystem];
  menu.layer.cornerRadius = 18;
  menu.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.55];
  menu.layer.borderWidth = 1.0;
  menu.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.4].CGColor;
  [menu setTitle:@"☰" forState:UIControlStateNormal];
  [menu setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
  [menu addTarget:self action:@selector(menuTapped) forControlEvents:UIControlEventTouchUpInside];
  [self addSubview:menu];
  self.menuButton = menu;

  RBHinokiButton* ps = [RBHinokiButton buttonWithType:UIButtonTypeCustom];
  ps.vitaBit = NEO_HINOKI_BTN_PS;
  ps.accessibilityIdentifier = @"ps";
  ps.accessibilityLabel = @"PS";
  ps.layer.cornerRadius = 18;
  ps.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.55];
  ps.layer.borderWidth = 1.0;
  ps.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.4].CGColor;
  [ps setTitle:@"PS" forState:UIControlStateNormal];
  [ps setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
  ps.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
  [ps addTarget:self action:@selector(buttonDown:) forControlEvents:UIControlEventTouchDown | UIControlEventTouchDragEnter];
  [ps addTarget:self action:@selector(buttonUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel | UIControlEventTouchDragExit];
  [self addSubview:ps];
  self.psButton = ps;

  UIButton* rear = [UIButton buttonWithType:UIButtonTypeSystem];
  rear.layer.cornerRadius = 16;
  rear.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.48];
  rear.layer.borderWidth = 1.0;
  rear.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
  [rear setTitle:@"F" forState:UIControlStateNormal];
  [rear setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
  rear.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
  [rear addTarget:self action:@selector(rearTapped) forControlEvents:UIControlEventTouchUpInside];
  [self addSubview:rear];
  self.rearButton = rear;
  [self.padViews addObject:rear];
}

- (void)layoutSubviews {
  [super layoutSubviews];
  CGRect safe = self.bounds;
  if (@available(iOS 11.0, *)) {
    safe = UIEdgeInsetsInsetRect(self.bounds, self.safeAreaInsets);
  }
  CGFloat w = CGRectGetWidth(safe);
  CGFloat h = CGRectGetHeight(safe);
  CGFloat x0 = CGRectGetMinX(safe);
  CGFloat y0 = CGRectGetMinY(safe);

  self.menuButton.frame = CGRectMake(x0 + w * 0.5 - 48, y0 + 10, 44, 36);
  self.psButton.frame = CGRectMake(x0 + w * 0.5 + 4, y0 + 10, 44, 36);
  self.rearButton.frame = CGRectMake(x0 + w - 54, y0 + 10, 40, 32);

  for (UIView* v in self.padViews) {
    NSString* idKey = v.accessibilityIdentifier;
    if ([idKey isEqualToString:@"l1"]) v.center = CGPointMake(x0 + 48, y0 + 48);
    else if ([idKey isEqualToString:@"r1"]) v.center = CGPointMake(x0 + w - 48, y0 + 48);
    else if ([idKey isEqualToString:@"up"]) v.center = CGPointMake(x0 + 78, y0 + h - 180);
    else if ([idKey isEqualToString:@"dn"]) v.center = CGPointMake(x0 + 78, y0 + h - 98);
    else if ([idKey isEqualToString:@"lt"]) v.center = CGPointMake(x0 + 38, y0 + h - 139);
    else if ([idKey isEqualToString:@"rt"]) v.center = CGPointMake(x0 + 118, y0 + h - 139);
    else if ([idKey isEqualToString:@"tri"]) v.center = CGPointMake(x0 + w - 78, y0 + h - 180);
    else if ([idKey isEqualToString:@"crs"]) v.center = CGPointMake(x0 + w - 78, y0 + h - 98);
    else if ([idKey isEqualToString:@"sqr"]) v.center = CGPointMake(x0 + w - 118, y0 + h - 139);
    else if ([idKey isEqualToString:@"cir"]) v.center = CGPointMake(x0 + w - 38, y0 + h - 139);
    else if ([idKey isEqualToString:@"sel"]) {
      v.bounds = CGRectMake(0, 0, 74, 32);
      v.layer.cornerRadius = 16;
      v.center = CGPointMake(x0 + w * 0.5 - 52, y0 + h - 26);
    } else if ([idKey isEqualToString:@"str"]) {
      v.bounds = CGRectMake(0, 0, 74, 32);
      v.layer.cornerRadius = 16;
      v.center = CGPointMake(x0 + w * 0.5 + 52, y0 + h - 26);
    }
  }
  self.leftStickView.center = CGPointMake(x0 + 150, y0 + h - 58);
  self.rightStickView.center = CGPointMake(x0 + w - 150, y0 + h - 58);
}

- (void)buttonDown:(RBHinokiButton*)sender {
  self.touchButtonsMask |= sender.vitaBit;
  sender.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.32];
  if (self.onButtons) self.onButtons(self.touchButtonsMask);
}

- (void)buttonUp:(RBHinokiButton*)sender {
  self.touchButtonsMask &= ~sender.vitaBit;
  sender.backgroundColor = [UIColor colorWithWhite:0.08 alpha:(sender == self.psButton ? 0.55 : 0.42)];
  if (self.onButtons) self.onButtons(self.touchButtonsMask);
}

- (void)handleStickPan:(UIPanGestureRecognizer*)gesture {
  UIView* base = gesture.view;
  BOOL isLeft = (base.tag == 1);
  UIView* thumb = isLeft ? self.leftThumbView : self.rightThumbView;
  CGFloat maxR = 28.0;
  if (gesture.state == UIGestureRecognizerStateEnded ||
      gesture.state == UIGestureRecognizerStateCancelled) {
    thumb.center = CGPointMake(base.bounds.size.width * 0.5, base.bounds.size.height * 0.5);
    if (isLeft) { self.lx = 0; self.ly = 0; }
    else { self.rx = 0; self.ry = 0; }
  } else {
    CGPoint t = [gesture translationInView:base];
    CGFloat dist = hypot(t.x, t.y);
    if (dist > maxR) {
      t.x = t.x / dist * maxR;
      t.y = t.y / dist * maxR;
    }
    thumb.center = CGPointMake(base.bounds.size.width * 0.5 + t.x, base.bounds.size.height * 0.5 + t.y);
    float nx = (float)(t.x / maxR);
    float ny = (float)(t.y / maxR);
    if (isLeft) { self.lx = nx; self.ly = ny; }
    else { self.rx = nx; self.ry = ny; }
  }
  if (self.onAxes) self.onAxes(self.lx, self.ly, self.rx, self.ry);
}

- (void)menuTapped {
  if (self.onMenu) self.onMenu();
}

- (void)rearTapped {
  self.rearTouchActive = !self.rearTouchActive;
  [self.rearButton setTitle:(self.rearTouchActive ? @"R" : @"F") forState:UIControlStateNormal];
  self.rearButton.backgroundColor = self.rearTouchActive
      ? [UIColor colorWithRed:0.0 green:0.48 blue:1.0 alpha:0.65]
      : [UIColor colorWithWhite:0.08 alpha:0.48];
  if (self.onRearTouch) self.onRearTouch(self.rearTouchActive);
}

- (void)updatePadVisibility {
  const BOOL hide = self.controllerHidden && !self.forceShowControls;
  for (UIView* v in self.padViews) {
    v.hidden = hide;
  }
}

- (void)setPhysicalControllerConnected:(BOOL)connected {
  self.controllerHidden = connected;
  [self updatePadVisibility];
}

- (void)setForceShowControls:(BOOL)forceShowControls {
  _forceShowControls = forceShowControls;
  [self updatePadVisibility];
}

- (void)openLayoutEditorFrom:(UIViewController*)presenter {
  if (!presenter) return;
  UIAlertController* info = [UIAlertController alertControllerWithTitle:@"PS Vita"
                                                                message:@"Touch overlay layout editor coming in a future build."
                                                         preferredStyle:UIAlertControllerStyleAlert];
  [info addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
  [presenter presentViewController:info animated:YES completion:nil];
}

- (void)resetState {
  self.touchButtonsMask = 0;
  self.lx = self.ly = self.rx = self.ry = 0;
  self.psButton.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.55];
  for (UIView* v in self.padViews) {
    if ([v isKindOfClass:RBHinokiButton.class]) {
      v.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.42];
    }
  }
  if (self.onButtons) self.onButtons(0);
  if (self.onAxes) self.onAxes(0, 0, 0, 0);
}

@end
