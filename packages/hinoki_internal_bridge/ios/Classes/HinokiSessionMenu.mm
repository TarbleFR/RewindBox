// SPDX-License-Identifier: GPL-2.0-or-later
#import "HinokiSessionMenu.h"

@interface RBHinokiSessionMenuController ()
@property(nonatomic, copy) NSDictionary<NSString*, NSString*>* texts;
@property(nonatomic, strong) NSMutableDictionary<NSString*, NSString*>* settings;
@property(nonatomic, copy) NSString* overlay;
@property(nonatomic, assign) BOOL rearTouch;
@property(nonatomic, copy) dispatch_block_t onResume;
@property(nonatomic, copy) dispatch_block_t onQuit;
@property(nonatomic, copy) void (^onSaveState)(NSInteger);
@property(nonatomic, copy) void (^onLoadState)(NSInteger);
@property(nonatomic, copy) void (^onSettingChanged)(NSString*, NSString*);
@property(nonatomic, copy) void (^onOverlayChanged)(NSString*);
@property(nonatomic, copy) void (^onRearTouch)(BOOL);
@property(nonatomic, copy) dispatch_block_t onEditControls;
@end

@implementation RBHinokiSessionMenuController

- (instancetype)initWithTexts:(NSDictionary<NSString*, NSString*>*)texts
              currentSettings:(NSDictionary<NSString*, NSString*>*)settings
               currentOverlay:(NSString*)overlay
                    rearTouch:(BOOL)rearTouch
                     onResume:(dispatch_block_t)onResume
                       onQuit:(dispatch_block_t)onQuit
                  onSaveState:(void (^)(NSInteger slot))onSaveState
                  onLoadState:(void (^)(NSInteger slot))onLoadState
             onSettingChanged:(void (^)(NSString* key, NSString* value))onSettingChanged
             onOverlayChanged:(void (^)(NSString* level))onOverlayChanged
                 onRearTouch:(void (^)(BOOL enabled))onRearTouch
               onEditControls:(dispatch_block_t)onEditControls {
  self = [super init];
  if (self) {
    _texts = [texts copy] ?: @{};
    _settings = [NSMutableDictionary dictionaryWithDictionary:settings ?: @{}];
    _overlay = [overlay copy] ?: @"off";
    _rearTouch = rearTouch;
    _onResume = [onResume copy];
    _onQuit = [onQuit copy];
    _onSaveState = [onSaveState copy];
    _onLoadState = [onLoadState copy];
    _onSettingChanged = [onSettingChanged copy];
    _onOverlayChanged = [onOverlayChanged copy];
    _onRearTouch = [onRearTouch copy];
    _onEditControls = [onEditControls copy];
    self.modalPresentationStyle = UIModalPresentationPageSheet;
  }
  return self;
}

- (NSString*)t:(NSString*)key fallback:(NSString*)fallback {
  NSString* v = self.texts[key];
  return (v.length > 0) ? v : fallback;
}

- (UIButton*)makeRow:(NSString*)title color:(UIColor*)color action:(SEL)action {
  UIButton* btn = [UIButton buttonWithType:UIButtonTypeSystem];
  btn.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeading;
  btn.contentEdgeInsets = UIEdgeInsetsMake(12, 16, 12, 16);
  btn.layer.cornerRadius = 12;
  btn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
  [btn setTitle:title forState:UIControlStateNormal];
  [btn setTitleColor:color forState:UIControlStateNormal];
  btn.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
  [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
  return btn;
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.view.backgroundColor = [UIColor colorWithRed:0.09 green:0.10 blue:0.13 alpha:0.98];

  UIScrollView* scroll = [[UIScrollView alloc] init];
  scroll.translatesAutoresizingMaskIntoConstraints = NO;
  scroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentAlways;
  [self.view addSubview:scroll];

  UIStackView* stack = [[UIStackView alloc] init];
  stack.axis = UILayoutConstraintAxisVertical;
  stack.spacing = 10;
  stack.translatesAutoresizingMaskIntoConstraints = NO;
  [scroll addSubview:stack];

  UILayoutGuide* safe = self.view.safeAreaLayoutGuide;
  [NSLayoutConstraint activateConstraints:@[
    [scroll.topAnchor constraintEqualToAnchor:self.view.topAnchor],
    [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
    [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:24],
    [stack.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:20],
    [stack.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-20],
    [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-28],
  ]];

  UILabel* title = [[UILabel alloc] init];
  title.text = @"PS Vita • Hinoki";
  title.textColor = UIColor.whiteColor;
  title.font = [UIFont systemFontOfSize:22 weight:UIFontWeightBold];
  [stack addArrangedSubview:title];

  [stack addArrangedSubview:[self makeRow:[self t:@"resume" fallback:@"Resume"]
                                      color:[UIColor colorWithRed:0.35 green:0.85 blue:0.55 alpha:1.0]
                                     action:@selector(resumeTapped)]];
  [stack addArrangedSubview:[self makeRow:[self t:@"saveState" fallback:@"Save State (Slot 1)"]
                                      color:UIColor.whiteColor
                                     action:@selector(saveTapped)]];
  [stack addArrangedSubview:[self makeRow:[self t:@"loadState" fallback:@"Load State (Slot 1)"]
                                      color:UIColor.whiteColor
                                     action:@selector(loadTapped)]];

  NSString* rearLabel = [NSString stringWithFormat:@"%@: %@",
      [self t:@"rearTouch" fallback:@"Rear Touchpad"],
      self.rearTouch ? [self t:@"on" fallback:@"On"] : [self t:@"off" fallback:@"Off"]];
  [stack addArrangedSubview:[self makeRow:rearLabel color:UIColor.whiteColor action:@selector(rearTapped)]];

  NSString* overlayKey = self.overlay.length > 0 ? self.overlay : @"off";
  NSString* ovLabel = [NSString stringWithFormat:@"%@: %@",
      [self t:@"overlay" fallback:@"Performance Overlay"],
      [self t:overlayKey fallback:overlayKey.capitalizedString]];
  [stack addArrangedSubview:[self makeRow:ovLabel color:UIColor.whiteColor action:@selector(overlayTapped)]];

  NSString* backend = self.settings[@"backend-renderer"] ?: @"Metal";
  NSString* rendLabel = [NSString stringWithFormat:@"%@: %@",
      [self t:@"renderer" fallback:@"Renderer"], backend];
  [stack addArrangedSubview:[self makeRow:rendLabel color:UIColor.whiteColor action:@selector(rendererTapped)]];

  [stack addArrangedSubview:[self makeRow:[self t:@"quit" fallback:@"Quit Game"]
                                      color:[UIColor colorWithRed:1.0 green:0.38 blue:0.38 alpha:1.0]
                                     action:@selector(quitTapped)]];
}

- (void)resumeTapped {
  [self dismissViewControllerAnimated:YES completion:self.onResume];
}

- (void)quitTapped {
  [self dismissViewControllerAnimated:YES completion:self.onQuit];
}

- (void)saveTapped {
  [self dismissViewControllerAnimated:YES completion:^{
    if (self.onSaveState) self.onSaveState(0);
  }];
}

- (void)loadTapped {
  [self dismissViewControllerAnimated:YES completion:^{
    if (self.onLoadState) self.onLoadState(0);
  }];
}

- (void)rearTapped {
  self.rearTouch = !self.rearTouch;
  if (self.onRearTouch) self.onRearTouch(self.rearTouch);
  [self dismissViewControllerAnimated:YES completion:self.onResume];
}

- (void)overlayTapped {
  NSString* next = @"simple";
  if ([self.overlay isEqualToString:@"simple"]) next = @"detailed";
  else if ([self.overlay isEqualToString:@"detailed"]) next = @"off";
  self.overlay = next;
  if (self.onOverlayChanged) self.onOverlayChanged(next);
  [self dismissViewControllerAnimated:YES completion:self.onResume];
}

- (void)rendererTapped {
  NSString* cur = self.settings[@"backend-renderer"] ?: @"Metal";
  NSString* next = [cur isEqualToString:@"Vulkan"] ? @"Metal" : @"Vulkan";
  self.settings[@"backend-renderer"] = next;
  if (self.onSettingChanged) self.onSettingChanged(@"backend-renderer", next);
  [self dismissViewControllerAnimated:YES completion:self.onResume];
}

@end
