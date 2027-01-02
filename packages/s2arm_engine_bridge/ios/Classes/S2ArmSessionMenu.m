// RewindBox's in-game menu for the Switch 2 engine. See S2ArmSessionMenu.h.
#import "S2ArmSessionMenu.h"
#import "S2ArmSettings.h"
#import "S2ArmGuestABI.h"
#if __has_include(<rewind_translation/RewindTranslation.h>)
#import <QuartzCore/QuartzCore.h>
#import <rewind_translation/RewindTranslation.h>
#import "S2ArmLiveTelemetry.h"
#define RB_S2ARM_HAS_TRANSLATION 1
#else
#define RB_S2ARM_HAS_TRANSLATION 0
#endif

#import <GameController/GameController.h>
#import <dlfcn.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

static NSString *const kMenuButtonIdentifier = @"rewindbox.s2arm.menu";
// The engine's brief overlay (S2Arm hud.m s2a_hud_brief_show): a UILabel added to the game view with this identifier.
static NSString *const kEngineOverlayIdentifier = @"hud.brief";
static NSTimeInterval const kTick = 1.0 / 30.0;

static NSDictionary<NSString *, NSString *> *EnglishStrings(void) {
  return @{
    @"menu.title" : @"Switch 2",
    @"menu.resume" : @"Resume",
    @"menu.performanceOn" : @"Show performance overlay",
    @"menu.performanceOff" : @"Hide performance overlay",
    @"menu.settings" : @"Settings",
    @"menu.gameSettings" : @"Settings of this game",
    @"menu.gameScope" : @"This game has its own settings: changes apply to it only, and the global settings no longer change it.",
    @"menu.globalScope" : @"These settings apply to every Switch 2 game that has no settings of its own.",
    @"menu.gameCreate" : @"Customize for this game",
    @"menu.benchmark" : @"Benchmark",
    @"menu.benchmarkInstructions" : @"180 seconds on the same route, from the same starting point. Use a cool, unplugged phone with Low Power Mode off and a route already played once. Keep settings and brightness unchanged. The measurement starts when this dialog closes; do not reopen the menu until it ends.",
    @"menu.benchmarkScenario" : @"Route and starting point",
    @"menu.benchmarkStart" : @"Confirm conditions and start",
    @"menu.benchmarkFailed" : @"Could not start. Enter a scenario, cool and unplug the phone, then turn off Low Power Mode and screen recording and try again.",
    @"menu.benchmarkInterrupted" : @"Opening the menu interrupted the comparison. Let this measurement finish before starting another one.",
    @"menu.benchmarkSaved" : @"The last measurement is complete. Results are in the game diagnostics.",
    @"menu.benchmarkInvalid" : @"The last measurement is incomplete or its conditions changed. It cannot establish a performance improvement; details are in the game diagnostics.",
    @"menu.resolution" : @"Resolution",
    @"menu.antiAliasing" : @"Anti-aliasing",
    @"menu.scalingFilter" : @"Scaling filter",
    @"menu.frameRateLimit" : @"Frame rate limit",
    @"menu.frameGeneration" : @"Frame Generation",
    @"menu.displayRate" : @"Display rate",
    @"menu.shadowQuality" : @"Shadow quality",
    @"menu.pipelineMode" : @"Pipeline compilation",
    @"menu.performanceProfile" : @"Performance profile",
    @"menu.mode" : @"Console mode",
    @"menu.imageFormat" : @"Image format",
    @"menu.gameLanguage" : @"Game language",
    @"menu.nextLaunch" : @"Applies the next time a Switch 2 game starts, after RewindBox is restarted.",
    @"menu.liveNow" : @"Applies at once to this game.",
    @"menu.frameGenerationUnavailable" : @"Frame Generation is not available on this device.",
    @"menu.fgStatusActive" : @"Status: Active",
    @"menu.fgStatusWarmup" : @"Status: Preparing MetalFX…",
    @"menu.fgStatusWaiting" : @"Status: Waiting for steady game pace",
    @"menu.fgStatusSuspended" : @"Status: Paused",
    @"menu.fgStatus60HzCap" : @"Display rate is 60 Hz: switch to Automatic or 120 Hz to double frame rates above 30 FPS.",
    @"menu.quit" : @"Quit game",
    @"menu.quitTitle" : @"Quit the game?",
    @"menu.quitMessage" : @"The game saves are written before it closes.",
    @"menu.cancel" : @"Cancel",
    @"menu.back" : @"Back",
    @"menu.res050" : @"0.5× (faster)",
    @"menu.res075" : @"0.75×",
    @"menu.res100" : @"1× (native)",
    @"menu.aaNone" : @"None",
    @"menu.aaSmaaMedium" : @"SMAA medium",
    @"menu.aaSmaaHigh" : @"SMAA high",
    @"menu.filterBilinear" : @"Smooth (bilinear)",
    @"menu.filterNearest" : @"Sharp (nearest)",
    @"menu.fps60" : @"60 FPS",
    @"menu.fps120" : @"120 FPS",
    @"menu.fpsUnlimited" : @"No limit",
    @"menu.frameGenerationOff" : @"Off",
    @"menu.frameGenerationOn" : @"On",
    @"menu.displayRateAuto" : @"Automatic",
    @"menu.displayRate60" : @"60 Hz",
    @"menu.displayRate120" : @"120 Hz",
    @"menu.shadow100" : @"Native (100%)",
    @"menu.shadow075" : @"Medium (75%)",
    @"menu.shadow050" : @"Low (50%, faster)",
    @"menu.pipelineFluid" : @"Fluid (no freeze)",
    @"menu.pipelineStrict" : @"Strict (wait)",
    @"menu.profileBalanced" : @"Balanced",
    @"menu.profilePerformance" : @"Performance",
    @"menu.profileThermalDrs" : @"Thermal / DRS",
    @"menu.modeHandheld" : @"Handheld",
    @"menu.modeDocked" : @"Docked",
    @"menu.formatWide" : @"Widescreen (fills the screen)",
    @"menu.format169" : @"16:9 with black bars",
    @"menu.languageAuto" : @"Automatic (iPhone language)",
  };
}

// The settings the menu offers: the snapshot key, the title key and the value labels.
static NSArray<NSString *> *SettingKeys(void) {
  return @[
    @"resolutionScale", @"shadowQuality", @"antiAliasing", @"scalingFilter", @"frameRateLimit",
    @"frameGeneration", @"displayRate", @"pipelineMode", @"performanceProfile",
    @"docked", @"widescreen", @"gameLanguage"
  ];
}

static NSString *TitleKey(NSString *setting) {
  NSDictionary *titles = @{
    @"resolutionScale" : @"menu.resolution",
    @"shadowQuality" : @"menu.shadowQuality",
    @"antiAliasing" : @"menu.antiAliasing",
    @"scalingFilter" : @"menu.scalingFilter",
    @"frameRateLimit" : @"menu.frameRateLimit",
    @"frameGeneration" : @"menu.frameGeneration",
    @"displayRate" : @"menu.displayRate",
    @"pipelineMode" : @"menu.pipelineMode",
    @"performanceProfile" : @"menu.performanceProfile",
    @"docked" : @"menu.mode",
    @"widescreen" : @"menu.imageFormat",
    @"gameLanguage" : @"menu.gameLanguage",
  };
  return titles[setting] ?: setting;
}

static NSArray *Choices(NSString *setting) {
  if ([setting isEqualToString:@"docked"]) return @[ @NO, @YES ];
  if ([setting isEqualToString:@"widescreen"]) return @[ @YES, @NO ];
  if ([setting isEqualToString:@"frameGeneration"]) return @[ @YES, @NO ];
  return S2ArmSettingsValues(setting);
}

#if !RB_S2ARM_HAS_TRANSLATION
static NSString *S2ArmThermalText(NSProcessInfoThermalState state) {
  NSString *preferred = NSLocale.preferredLanguages.firstObject.lowercaseString ?: @"en";
  NSString *raw = [preferred stringByReplacingOccurrencesOfString:@"-" withString:@"_"];
  NSString *lang = [raw hasPrefix:@"zh"]
      ? (([raw containsString:@"hant"] || [raw hasSuffix:@"_tw"] || [raw hasSuffix:@"_hk"] || [raw hasSuffix:@"_mo"])
             ? @"zh_Hant"
             : @"zh")
      : ([raw componentsSeparatedByString:@"_"].firstObject ?: @"en");
  NSDictionary<NSString *, NSArray<NSString *> *> *table = @{
    @"en" : @[ @"Nominal", @"Fair", @"Hot", @"Critical" ],
    @"fr" : @[ @"Normal", @"Modéré", @"Chaud", @"Critique" ],
    @"de" : @[ @"Normal", @"Warm", @"Heiß", @"Kritisch" ],
    @"es" : @[ @"Normal", @"Templado", @"Caliente", @"Crítico" ],
    @"it" : @[ @"Normale", @"Tiepido", @"Caldo", @"Critico" ],
    @"pt" : @[ @"Normal", @"Morno", @"Quente", @"Crítico" ],
    @"id" : @[ @"Normal", @"Hangat", @"Panas", @"Kritis" ],
    @"ru" : @[ @"Норма", @"Тёплый", @"Горячий", @"Критич." ],
    @"ja" : @[ @"通常", @"やや高い", @"高温", @"危険" ],
    @"ko" : @[ @"정상", @"약간 높음", @"높음", @"위험" ],
    @"zh" : @[ @"正常", @"温热", @"过热", @"严重" ],
    @"zh_Hant" : @[ @"正常", @"溫熱", @"過熱", @"嚴重" ],
  };
  NSArray<NSString *> *labels = table[lang] ?: table[@"en"];
  NSUInteger index = (NSUInteger)MAX(0, MIN(3, (NSInteger)state));
  return [NSString stringWithFormat:@"  Therm: %@  ", labels[index]];
}

static UIColor *S2ArmThermalColor(NSProcessInfoThermalState state) {
  switch (state) {
    case NSProcessInfoThermalStateNominal: return [UIColor colorWithRed:0.35 green:0.92 blue:0.50 alpha:1.0];
    case NSProcessInfoThermalStateFair: return [UIColor colorWithRed:1.00 green:0.84 blue:0.28 alpha:1.0];
    case NSProcessInfoThermalStateSerious: return [UIColor colorWithRed:1.00 green:0.56 blue:0.22 alpha:1.0];
    case NSProcessInfoThermalStateCritical: return [UIColor colorWithRed:1.00 green:0.30 blue:0.30 alpha:1.0];
  }
  return UIColor.whiteColor;
}
#endif

static BOOL S2ArmIsGamepadSynthesizedPress(UIPress *press) {
  if (!press) return NO;
  if (@available(iOS 13.4, *)) {
    if (press.key != nil) return NO;
  }
  switch (press.type) {
    case UIPressTypeMenu:
    case UIPressTypeSelect:
    case UIPressTypeUpArrow:
    case UIPressTypeDownArrow:
    case UIPressTypeLeftArrow:
    case UIPressTypeRightArrow:
    case UIPressTypePlayPause:
      return YES;
    default:
      return NO;
  }
}

static NSSet<UIPress *> *S2ArmFilterGamepadPresses(NSSet<UIPress *> *presses) {
  if (!presses.count) return presses;
  NSMutableSet<UIPress *> *kept = nil;
  for (UIPress *press in presses) {
    if (S2ArmIsGamepadSynthesizedPress(press)) {
      if (!kept) kept = [presses mutableCopy];
      [kept removeObject:press];
    }
  }
  return kept ?: presses;
}

@interface S2ArmMenuItem : NSObject
@property(nonatomic, copy) NSString *title;
@property(nonatomic, copy, nullable) NSString *detail;
@property(nonatomic, copy, nullable) NSString *symbolName;
@property(nonatomic, assign) BOOL destructive;
@property(nonatomic, copy) void (^handler)(void);
@end

@implementation S2ArmMenuItem
@end

@interface S2ArmMenuNavigationController : UINavigationController <UIAdaptivePresentationControllerDelegate>
@property(nonatomic, copy, nullable) dispatch_block_t onDismissed;
@end

@implementation S2ArmMenuNavigationController

- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(nullable UIPressesEvent *)event {
  NSSet<UIPress *> *filtered = S2ArmFilterGamepadPresses(presses);
  if (!filtered.count) return;
  [super pressesBegan:filtered withEvent:event];
}

- (void)pressesChanged:(NSSet<UIPress *> *)presses withEvent:(nullable UIPressesEvent *)event {
  NSSet<UIPress *> *filtered = S2ArmFilterGamepadPresses(presses);
  if (!filtered.count) return;
  [super pressesChanged:filtered withEvent:event];
}

- (void)pressesEnded:(NSSet<UIPress *> *)presses withEvent:(nullable UIPressesEvent *)event {
  NSSet<UIPress *> *filtered = S2ArmFilterGamepadPresses(presses);
  if (!filtered.count) return;
  [super pressesEnded:filtered withEvent:event];
}

- (void)pressesCancelled:(NSSet<UIPress *> *)presses withEvent:(nullable UIPressesEvent *)event {
  NSSet<UIPress *> *filtered = S2ArmFilterGamepadPresses(presses);
  if (!filtered.count) return;
  [super pressesCancelled:filtered withEvent:event];
}

- (void)presentationControllerDidDismiss:(UIPresentationController *)presentationController {
  (void)presentationController;
  if (self.onDismissed) self.onDismissed();
}

@end

@interface S2ArmMenuTableViewController : UITableViewController
@property(nonatomic, copy) NSArray<NSArray<S2ArmMenuItem *> *> *sections;
@property(nonatomic, copy, nullable) dispatch_block_t onResume;
- (instancetype)initWithTitle:(NSString *)title
                  resumeTitle:(NSString *)resumeTitle
                     sections:(NSArray<NSArray<S2ArmMenuItem *> *> *)sections
                     onResume:(dispatch_block_t)onResume;
@end

@implementation S2ArmMenuTableViewController

- (instancetype)initWithTitle:(NSString *)title
                  resumeTitle:(NSString *)resumeTitle
                     sections:(NSArray<NSArray<S2ArmMenuItem *> *> *)sections
                     onResume:(dispatch_block_t)onResume {
  if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
    self.title = title;
    _sections = [sections copy];
    _onResume = [onResume copy];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:resumeTitle
                                         style:UIBarButtonItemStyleDone
                                        target:self
                                        action:@selector(resumeTapped)];
  }
  return self;
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
  self.tableView.backgroundColor = [UIColor colorWithRed:0.08 green:0.08 blue:0.10 alpha:1.0];
  self.tableView.separatorColor = [UIColor colorWithWhite:1.0 alpha:0.10];
  self.tableView.rowHeight = UITableViewAutomaticDimension;
  self.tableView.estimatedRowHeight = 52.0;
}

- (void)resumeTapped {
  if (self.onResume) self.onResume();
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
  (void)tableView;
  return (NSInteger)self.sections.count;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
  (void)tableView;
  if (section < 0 || section >= (NSInteger)self.sections.count) return 0;
  return (NSInteger)self.sections[(NSUInteger)section].count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
  static NSString *const kCellId = @"S2ArmMenuCell";
  UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kCellId];
  if (!cell) {
    cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:kCellId];
  }
  S2ArmMenuItem *item = self.sections[(NSUInteger)indexPath.section][(NSUInteger)indexPath.row];
  cell.backgroundColor = [UIColor colorWithRed:0.14 green:0.14 blue:0.18 alpha:1.0];
  cell.textLabel.text = item.title;
  cell.textLabel.numberOfLines = 0;
  cell.textLabel.textColor = item.destructive ? UIColor.systemRedColor : UIColor.whiteColor;
  cell.detailTextLabel.text = item.detail;
  cell.detailTextLabel.textColor = [UIColor colorWithWhite:0.72 alpha:1.0];
  cell.imageView.image = item.symbolName.length ? [UIImage systemImageNamed:item.symbolName] : nil;
  cell.imageView.tintColor = item.destructive
      ? UIColor.systemRedColor
      : [UIColor colorWithRed:0.62 green:0.52 blue:1.0 alpha:1.0];
  cell.accessoryType = item.destructive ? UITableViewCellAccessoryNone : UITableViewCellAccessoryDisclosureIndicator;
  return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
  [tableView deselectRowAtIndexPath:indexPath animated:YES];
  if (indexPath.section < 0 || indexPath.section >= (NSInteger)self.sections.count) return;
  NSArray<S2ArmMenuItem *> *rows = self.sections[(NSUInteger)indexPath.section];
  if (indexPath.row < 0 || indexPath.row >= (NSInteger)rows.count) return;
  S2ArmMenuItem *item = rows[(NSUInteger)indexPath.row];
  if (item.handler) item.handler();
}

@end

@interface S2ArmSessionMenu ()
@property(nonatomic, weak) UIViewController *viewController;
@property(nonatomic, copy) NSDictionary<NSString *, NSString *> *strings;
@property(nonatomic, copy) void (^stop)(void);
@property(nonatomic, strong, nullable) UIButton *button;
@property(nonatomic, strong, nullable) UILabel *thermalBadge;
@property(nonatomic, strong, nullable) NSTimer *timer;
@property(nonatomic, strong, nullable) id controllerConnected;
@property(nonatomic, strong, nullable) id thermalObserver;
@property(nonatomic, weak, nullable) UIView *overlay;
@property(nonatomic, weak, nullable) UIViewController *presented;
@property(nonatomic, assign) BOOL comboHeld;
@property(nonatomic, assign) BOOL stopping;
@property(nonatomic, assign) BOOL gamePaused;
@property(nonatomic, assign) s2a_rb_guest_set_paused_fn setPausedFn;
@property(nonatomic, assign) BOOL setPausedLookedUp;
@property(nonatomic, strong, nullable) NSMapTable<GCController *, id> *savedGamepadHandlers;
#if RB_S2ARM_HAS_TRANSLATION
@property(nonatomic, strong, nullable) RBTranslationSessionHandle *translationSession;
@property(nonatomic, strong, nullable) S2ArmLiveTelemetry *liveTelemetry;
@property(nonatomic, strong, nullable) RBPerformanceHudView *perfHudView;
@property(nonatomic, strong, nullable) RBGpuDvfsEstimator *gpuDvfsEstimator;
@property(nonatomic, strong, nullable) NSTimer *perfTimer;
@property(nonatomic, assign) double lastCpuSeconds;
@property(nonatomic, assign) NSTimeInterval lastCpuWallTime;
@property(nonatomic, assign) s2a_rb_guest_perf_stats_fn perfStatsFn;
@property(nonatomic, assign) BOOL perfStatsLookedUp;
#else
- (void)refreshThermalBadge;
#endif
@end

@implementation S2ArmSessionMenu

- (instancetype)initWithViewController:(UIViewController *)viewController
                               strings:(NSDictionary<NSString *, NSString *> *)strings
                                  stop:(void (^)(void))stop {
  if ((self = [super init])) {
    _viewController = viewController;
    _strings = [strings isKindOfClass:NSDictionary.class] ? [strings copy] : @{};
    _stop = [stop copy];
  }
  return self;
}

- (NSString *)text:(NSString *)key {
  id value = self.strings[key];
  if ([value isKindOfClass:NSString.class] && [value length]) return value;
  return EnglishStrings()[key] ?: key;
}

#pragma mark - attach

#if RB_S2ARM_HAS_TRANSLATION
static UIView *_Nullable S2ArmFindMetalSubview(UIView *view) {
  for (UIView *child in view.subviews) {
    if ([child.layer isKindOfClass:CAMetalLayer.class]) return child;
    UIView *nested = S2ArmFindMetalSubview(child);
    if (nested) return nested;
  }
  return nil;
}
#endif

- (void)attach {
  UIView *root = self.viewController.view;
  if (!root || self.button) return;
  UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
  button.translatesAutoresizingMaskIntoConstraints = NO;
  button.accessibilityIdentifier = kMenuButtonIdentifier;
  button.accessibilityLabel = [self text:@"menu.title"];
  [button setImage:[UIImage systemImageNamed:@"line.3.horizontal"] forState:UIControlStateNormal];
  button.tintColor = UIColor.whiteColor;
  button.backgroundColor = [UIColor colorWithWhite:0 alpha:0.45];
  button.layer.cornerRadius = 18;
  button.layer.zPosition = 10001;   // above the engine's overlays (z 10000)
  button.alpha = 0.6;
  [button addTarget:self action:@selector(showMenu) forControlEvents:UIControlEventTouchUpInside];
  [root addSubview:button];
  // Top right, below the engine's brief overlay pill (safe area top + 6, 20 high).
  [NSLayoutConstraint activateConstraints:@[
    [button.widthAnchor constraintEqualToConstant:36],
    [button.heightAnchor constraintEqualToConstant:36],
    [button.topAnchor constraintEqualToAnchor:root.safeAreaLayoutGuide.topAnchor constant:32],
    [button.trailingAnchor constraintEqualToAnchor:root.safeAreaLayoutGuide.trailingAnchor constant:-8],
  ]];
  self.button = button;
  UILabel *thermalBadge = [UILabel new];
  thermalBadge.translatesAutoresizingMaskIntoConstraints = NO;
  thermalBadge.accessibilityIdentifier = @"rewindbox.s2arm.thermal";
  thermalBadge.accessibilityElementsHidden = YES;
  thermalBadge.userInteractionEnabled = NO;
  thermalBadge.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightSemibold];
  thermalBadge.textAlignment = NSTextAlignmentCenter;
  thermalBadge.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
  thermalBadge.layer.cornerRadius = 6;
  thermalBadge.clipsToBounds = YES;
  thermalBadge.layer.zPosition = 10000;
  thermalBadge.hidden = YES;
  [root addSubview:thermalBadge];
  [NSLayoutConstraint activateConstraints:@[
    [thermalBadge.topAnchor constraintEqualToAnchor:root.safeAreaLayoutGuide.topAnchor constant:6],
    [thermalBadge.leadingAnchor constraintEqualToAnchor:root.safeAreaLayoutGuide.leadingAnchor constant:8],
    [thermalBadge.heightAnchor constraintEqualToConstant:20],
  ]];
  self.thermalBadge = thermalBadge;
#if RB_S2ARM_HAS_TRANSLATION
  RBPerformanceHudView *perfHud = [[RBPerformanceHudView alloc] initWithFrame:CGRectZero];
  perfHud.translatesAutoresizingMaskIntoConstraints = NO;
  perfHud.engineName = @"S2Arm";
  perfHud.systemAccessibilityIdentifier = @"rewindbox.s2arm.thermal";
  perfHud.layer.zPosition = 10000;
  perfHud.hidden = YES;
  [root addSubview:perfHud];
  [NSLayoutConstraint activateConstraints:@[
    [perfHud.topAnchor constraintEqualToAnchor:root.safeAreaLayoutGuide.topAnchor constant:6],
    [perfHud.trailingAnchor constraintEqualToAnchor:button.leadingAnchor constant:-8],
    [perfHud.widthAnchor constraintEqualToConstant:246],
    [perfHud.heightAnchor constraintEqualToConstant:102],
  ]];
  self.perfHudView = perfHud;
  self.gpuDvfsEstimator = [[RBGpuDvfsEstimator alloc] init];
#endif
  __weak S2ArmSessionMenu *weakSelf = self;
  self.controllerConnected = [NSNotificationCenter.defaultCenter addObserverForName:GCControllerDidConnectNotification
      object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) { [weakSelf watchControllerCombo]; }];
  self.thermalObserver = [NSNotificationCenter.defaultCenter addObserverForName:NSProcessInfoThermalStateDidChangeNotification
      object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
#if RB_S2ARM_HAS_TRANSLATION
        [weakSelf refreshPerformanceHud];
#else
        [weakSelf refreshThermalBadge];
#endif
      }];
  [self watchControllerCombo];
  [self applyOverlay];
#if RB_S2ARM_HAS_TRANSLATION
  if (!self.translationSession) {
    __weak UIView *weakRoot = root;
    self.translationSession = [RBTranslationSessionHandle
        attachWithEngineId:@"s2arm"
                    gameId:self.gameId.length ? self.gameId : @"s2arm"
                 gameTitle:self.benchmarkContext[@"game_title"]
                    locale:nil
          overlayContainer:root
        renderViewProvider:^UIView * {
          UIView *container = weakRoot;
          if (!container) return nil;
          UIView *metalChild = S2ArmFindMetalSubview(container);
          return metalChild ?: container;
        }
        screenDescriptorsProvider:nil];
  }
  if (!self.liveTelemetry) {
    NSString *titleName = [self.benchmarkContext[@"game_title"] isKindOfClass:NSString.class]
        ? self.benchmarkContext[@"game_title"] : nil;
    NSDictionary *benchSettings = [self.benchmarkContext[@"settings"] isKindOfClass:NSDictionary.class]
        ? self.benchmarkContext[@"settings"] : nil;
    NSString *scaleVal = [benchSettings[@"resolution"] isKindOfClass:NSString.class]
        ? benchSettings[@"resolution"] : nil;
    BOOL fgVal = [benchSettings[@"frameGeneration"] boolValue];
    self.liveTelemetry = [[S2ArmLiveTelemetry alloc] initWithGameId:self.gameId
                                                          gameTitle:titleName
                                                       initialScale:scaleVal
                                                         frameGenOn:fgVal];
    [self.liveTelemetry start];
  }
#endif
}

- (void)dealloc {
#if RB_S2ARM_HAS_TRANSLATION
  [_perfTimer invalidate];
#endif
  [_timer invalidate];
}

- (void)detach {
#if RB_S2ARM_HAS_TRANSLATION
  [RBVideoRecordingController.sharedController stopIfActiveForEngine:@"S2Arm"];
  [self.perfTimer invalidate];
  self.perfTimer = nil;
  [self.perfHudView reset];
  [self.perfHudView removeFromSuperview];
  self.perfHudView = nil;
  [self.gpuDvfsEstimator reset];
  self.gpuDvfsEstimator = nil;
  self.lastCpuWallTime = 0;
  [self.liveTelemetry stop];
  self.liveTelemetry = nil;
  [self.translationSession invalidate];
  self.translationSession = nil;
#endif
  if (self.controllerConnected) [NSNotificationCenter.defaultCenter removeObserver:self.controllerConnected];
  self.controllerConnected = nil;
  if (self.thermalObserver) [NSNotificationCenter.defaultCenter removeObserver:self.thermalObserver];
  self.thermalObserver = nil;
  [self.timer invalidate];
  self.timer = nil;
  self.comboHeld = NO;
  self.overlay = nil;
  [self.thermalBadge removeFromSuperview];
  self.thermalBadge = nil;
  [self.button removeFromSuperview];
  self.button = nil;
#if RB_S2ARM_HAS_TRANSLATION
  [RBMenuGamepadNavigator detachFromMenuRoot:self.presented];
#endif
  if (self.presented && self.presented.presentingViewController) [self.presented dismissViewControllerAnimated:NO completion:nil];
  self.presented = nil;
  [self setGamePaused:NO];
}

- (void)setGamePaused:(BOOL)paused {
  if (_gamePaused == paused) return;
  _gamePaused = paused;
  if (!self.setPausedLookedUp) {
    self.setPausedLookedUp = YES;
    self.setPausedFn = (s2a_rb_guest_set_paused_fn)dlsym(RTLD_DEFAULT, S2A_RB_GUEST_SET_PAUSED);
  }
  if (self.setPausedFn) {
    (void)self.setPausedFn(paused ? 1 : 0);
  } else if (paused) {
    // Older pinned S2ArmEngine.framework without patch 0494: detach GCController valueChangedHandler
    // so menu navigation never leaks button presses into the running game.
    NSMapTable<GCController *, id> *saved = [NSMapTable weakToStrongObjectsMapTable];
    for (GCController *controller in GCController.controllers) {
      GCExtendedGamepad *pad = controller.extendedGamepad;
      if (!pad || !pad.valueChangedHandler) continue;
      [saved setObject:[pad.valueChangedHandler copy] forKey:controller];
      pad.valueChangedHandler = nil;
    }
    self.savedGamepadHandlers = saved;
  } else if (self.savedGamepadHandlers) {
    for (GCController *controller in self.savedGamepadHandlers) {
      GCExtendedGamepadValueChangedHandler handler = [self.savedGamepadHandlers objectForKey:controller];
      if (controller.extendedGamepad && !controller.extendedGamepad.valueChangedHandler && handler) {
        controller.extendedGamepad.valueChangedHandler = handler;
      }
    }
    self.savedGamepadHandlers = nil;
  }
#if RB_S2ARM_HAS_TRANSLATION
  [self.translationSession setPaused:paused];
#endif
}

- (void)resumeEngineForStop {
  // Release guest thread freeze / GPU hold before s2a_rb_guest_stop parks or shuts down,
  // while keeping saved controller handlers detached during teardown.
  self.savedGamepadHandlers = nil;
  if (!_gamePaused) return;
  _gamePaused = NO;
  if (!self.setPausedLookedUp) {
    self.setPausedLookedUp = YES;
    self.setPausedFn = (s2a_rb_guest_set_paused_fn)dlsym(RTLD_DEFAULT, S2A_RB_GUEST_SET_PAUSED);
  }
  if (self.setPausedFn) {
    (void)self.setPausedFn(0);
  }
}

- (void)handleMenuDismissed {
  UIViewController *root = self.presented;
  self.presented = nil;
#if RB_S2ARM_HAS_TRANSLATION
  [RBMenuGamepadNavigator detachFromMenuRoot:root];
#else
  (void)root;
#endif
  if (!self.stopping) {
    [self setGamePaused:NO];
  }
}

- (void)closeMenuAndResume {
  UIViewController *host = self.viewController;
  UIViewController *presented = self.presented;
  if (!presented) {
    [self handleMenuDismissed];
    return;
  }
  __weak S2ArmSessionMenu *weakSelf = self;
  if (host && host.presentedViewController == presented && !presented.isBeingDismissed) {
    [host dismissViewControllerAnimated:YES completion:^{
      [weakSelf handleMenuDismissed];
    }];
  } else {
    [self handleMenuDismissed];
  }
}

- (void)watchControllerCombo {
  if (!self.button || self.timer) return;
  for (GCController *controller in GCController.controllers) {
    if (!controller.extendedGamepad) continue;
    __weak S2ArmSessionMenu *weakSelf = self;
    self.timer = [NSTimer timerWithTimeInterval:kTick repeats:YES block:^(NSTimer *timer) { [weakSelf tick]; }];
    [NSRunLoop.mainRunLoop addTimer:self.timer forMode:NSRunLoopCommonModes];
    break;
  }
}

- (void)tick {
  // Home or − and + together on any controller opens the menu (read-only polling: the engine's own input handlers are untouched).
  BOOL held = NO, canOpenMenu = NO;
  for (GCController *controller in GCController.controllers) {
    GCExtendedGamepad *pad = controller.extendedGamepad;
    if (!pad) continue;
    canOpenMenu = YES;
#if RB_S2ARM_HAS_TRANSLATION
    if (RBMenuGamepadShortcutMatchesPad(pad)) held = YES;
#else
    if (pad.buttonHome.isPressed || (pad.buttonOptions.isPressed && pad.buttonMenu.isPressed)) held = YES;
#endif
  }
  if (!canOpenMenu) {
    [self.timer invalidate];
    self.timer = nil;
  }
  if (self.presented && self.viewController.presentedViewController == nil && !self.presented.isBeingPresented) {
    [self handleMenuDismissed];
  }
  if (held && !self.comboHeld && !self.stopping && self.presented == nil && self.viewController.presentedViewController == nil) {
    [self showMenu];
  }
  self.comboHeld = held;
}

#pragma mark - performance overlay

static UIView *FindView(UIView *view, NSString *identifier) {
  if ([view.accessibilityIdentifier isEqualToString:identifier]) return view;
  for (UIView *child in view.subviews) {
    UIView *found = FindView(child, identifier);
    if (found) return found;
  }
  return nil;
}

- (nullable UIView *)engineOverlay {
  UIView *root = self.viewController.view;
  UIView *scope = root.window ?: root;
  UIView *overlay = self.overlay;
  if (scope && (!overlay || ![overlay isDescendantOfView:scope])) {
    self.overlay = overlay = FindView(scope, kEngineOverlayIdentifier);
  }
  return scope ? overlay : nil;
}

#if RB_S2ARM_HAS_TRANSLATION
static double S2ArmJsonDouble(NSDictionary<NSString *, id> *dict, NSString *key, double fallback) {
  id val = dict[key];
  if (![val isKindOfClass:NSNumber.class]) return fallback;
  const double d = [val doubleValue];
  return isfinite(d) ? d : fallback;
}

static BOOL S2ArmJsonBool(NSDictionary<NSString *, id> *dict, NSString *key, BOOL fallback) {
  id val = dict[key];
  if (![val isKindOfClass:NSNumber.class]) return fallback;
  return [val boolValue];
}

- (void)refreshPerformanceHud {
  if (!self.perfHudView || self.perfHudView.hidden || self.stopping) return;
  if (!self.perfStatsLookedUp) {
    self.perfStatsLookedUp = YES;
    self.perfStatsFn = (s2a_rb_guest_perf_stats_fn)dlsym(RTLD_DEFAULT, S2A_RB_GUEST_PERF_STATS);
  }
  NSDictionary<NSString *, id> *stats = nil;
  if (self.perfStatsFn) {
    char buf[1024] = {0};
    if (self.perfStatsFn(buf, sizeof buf) == 0 && buf[0] != '\0') {
      NSData *data = [NSData dataWithBytes:buf length:strnlen(buf, sizeof buf)];
      id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
      if ([parsed isKindOfClass:NSDictionary.class]) stats = parsed;
    }
  }
  RBPerformanceHudSnapshot *snap = [RBPerformanceHudSnapshot new];
  snap.engineName = @"S2Arm";
  snap.thermalState = NSProcessInfo.processInfo.thermalState;
  snap.ramMb = [RBPerformanceHudView processFootprintMB];
  const double nowCpu = [RBPerformanceHudView processCpuSeconds];
  const NSTimeInterval nowWall = NSProcessInfo.processInfo.systemUptime;
  if (self.lastCpuWallTime > 0 && nowWall > self.lastCpuWallTime && nowCpu >= self.lastCpuSeconds) {
    const NSUInteger cores = MAX((NSUInteger)1, NSProcessInfo.processInfo.activeProcessorCount);
    const double pct = ((nowCpu - self.lastCpuSeconds) / ((nowWall - self.lastCpuWallTime) * (double)cores)) * 100.0;
    if (isfinite(pct) && pct >= 0.0) {
      snap.cpuPercent = MIN(pct, 100.0);
    }
  }
  self.lastCpuSeconds = nowCpu;
  self.lastCpuWallTime = nowWall;

  if (stats) {
    const double nativeFps = S2ArmJsonDouble(stats, @"native_fps", -1.0);
    const double targetFps = S2ArmJsonDouble(stats, @"target_fps", 60.0);
    const BOOL fgActive = S2ArmJsonBool(stats, @"fg_active", NO);
    const double scale = S2ArmJsonDouble(stats, @"scale", 1.0);
    snap.fps = nativeFps;
    snap.targetFps = (targetFps > 0.0) ? targetFps : -1.0;
    snap.presentedFps = fgActive ? S2ArmJsonDouble(stats, @"presented_fps", 0.0) : 0.0;
    snap.speedPercent = (targetFps > 0.0 && nativeFps >= 0.0) ? (nativeFps / targetFps) * 100.0 : -1.0;
    NSString *scaleText = scale > 0.0 ? [NSString stringWithFormat:@"%g×", round(scale * 100.0) / 100.0] : nil;
    if (fgActive) {
      snap.resolutionText = scaleText.length > 0 ? [scaleText stringByAppendingString:@" FI"] : @"FI";
    } else {
      snap.resolutionText = scaleText;
    }
    NSDictionary<NSString *, id> *fgSt = self.frameGenerationStatus ? self.frameGenerationStatus() : nil;
    if ([fgSt isKindOfClass:NSDictionary.class]) {
      const double gridHz = S2ArmJsonDouble(fgSt, @"grid_hz", 0.0);
      const double screenHz = S2ArmJsonDouble(fgSt, @"screen_hz", 0.0);
      const double activeHz = (gridHz > 1.0) ? gridHz : screenHz;
      if (activeHz > 1.0) {
        snap.displayRefreshHz = activeHz;
      }
    }
    id cpuMode = stats[@"cpu_mode"];
    snap.cpuModeText = [cpuMode isKindOfClass:NSString.class] && [cpuMode length] ? cpuMode : @"JIT";
    snap.graphicsApiText = S2ArmJsonBool(stats, @"metal4", YES) ? @"M4" : @"M3";
    snap.gpuMs = S2ArmJsonDouble(stats, @"gpu_ms", -1.0);
    if (snap.gpuMs > 0.0) {
      double refPassMs = S2ArmJsonDouble(stats, @"present_ms", -1.0);
      uint64_t refSource = 0u;
      if (refPassMs > 0.0) {
        refSource = 1u;
      } else {
        refPassMs = S2ArmJsonDouble(stats, @"gpu_present_ms", -1.0);
        if (refPassMs > 0.0) {
          refSource = 2u;
        } else {
          refPassMs = S2ArmJsonDouble(stats, @"post_ms", -1.0);
          if (refPassMs > 0.0) {
            refSource = 3u;
          } else {
            refPassMs = S2ArmJsonDouble(stats, @"gpu_fi_ms", -1.0);
            if (refPassMs > 0.0) {
              refSource = 4u;
            }
          }
        }
      }
      if (refSource != 0u && nativeFps >= 5.0) {
        if (!self.gpuDvfsEstimator) self.gpuDvfsEstimator = [[RBGpuDvfsEstimator alloc] init];
        UIView *hostView = self.viewController.view;
        const CGSize viewSz = hostView ? hostView.bounds.size : CGSizeZero;
        CGFloat dispScale = hostView.window.windowScene.screen.scale;
        if (!(dispScale > 0.0)) dispScale = hostView ? hostView.contentScaleFactor : 1.0;
        if (!(dispScale > 0.0)) dispScale = 1.0;
        const uint64_t vw = (uint64_t)llround(fmax(0.0, (double)(viewSz.width * dispScale)));
        const uint64_t vh = (uint64_t)llround(fmax(0.0, (double)(viewSz.height * dispScale)));
        const uint64_t scaleX100 = (uint64_t)llround(fmax(0.0, scale) * 100.0);
        const uint64_t modeBits =
            (refSource & 0x7u) |
            (fgActive ? (1ull << 3) : 0ull) |
            (S2ArmJsonBool(stats, @"metal4", YES) ? (1ull << 4) : 0ull);
        uint64_t cfgKey = modeBits;
        cfgKey = cfgKey * 1315423911ull ^ scaleX100;
        cfgKey = cfgKey * 1315423911ull ^ (vw << 16) ^ vh;
        [self.gpuDvfsEstimator recordReferencePassMs:refPassMs configKey:cfgKey];
        snap.gpuEffectiveMaxClockMs = [self.gpuDvfsEstimator effectiveGpuMsForRawGpuMs:snap.gpuMs referenceMs:refPassMs];
      }
    }
    snap.frameMs = S2ArmJsonDouble(stats, @"frame_ms", -1.0);
    snap.p99Ms = S2ArmJsonDouble(stats, @"p99_ms", -1.0);
  } else {
    snap.fps = -1.0;
    snap.cpuModeText = @"JIT";
    snap.graphicsApiText = @"MTL";
    const char *scaleEnv = getenv("S2A_RES_SCALE");
    double scale = scaleEnv ? strtod(scaleEnv, NULL) : 0.0;
    if (scale <= 0.0) {
      id storedScale = S2ArmSettingsForGame(self.gameId)[@"resolutionScale"];
      scale = [storedScale isKindOfClass:NSString.class] ? [storedScale doubleValue] : 1.0;
    }
    if (scale <= 0.0) scale = 1.0;
    snap.resolutionText = [NSString stringWithFormat:@"%g×", round(scale * 100.0) / 100.0];
  }
  [self.perfHudView updateWithSnapshot:snap];
}
#else
- (void)refreshThermalBadge {
  if (!self.thermalBadge || self.thermalBadge.hidden) return;
  const NSProcessInfoThermalState state = NSProcessInfo.processInfo.thermalState;
  self.thermalBadge.text = S2ArmThermalText(state);
  self.thermalBadge.textColor = S2ArmThermalColor(state);
}
#endif

- (void)applyOverlay {
  UIView *overlay = [self engineOverlay];
  BOOL hidden = !S2ArmSettingsPerformanceOverlay(self.gameId);   // the game's profile when it has one
  if (overlay && overlay.hidden != hidden) overlay.hidden = hidden;
#if RB_S2ARM_HAS_TRANSLATION
  if (overlay && overlay.alpha != 0.0) overlay.alpha = 0.0;
  if (self.thermalBadge) self.thermalBadge.hidden = YES;
  if (self.perfHudView) {
    self.perfHudView.hidden = hidden;
    if (!hidden) {
      if (!self.perfTimer) {
        self.lastCpuSeconds = [RBPerformanceHudView processCpuSeconds];
        self.lastCpuWallTime = NSProcessInfo.processInfo.systemUptime;
        __weak S2ArmSessionMenu *weakSelf = self;
        self.perfTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer) {
          S2ArmSessionMenu *strongSelf = weakSelf;
          if (!strongSelf || strongSelf.stopping || !strongSelf.perfHudView || strongSelf.perfHudView.hidden) {
            [timer invalidate];
            if (strongSelf.perfTimer == timer) strongSelf.perfTimer = nil;
            return;
          }
          [strongSelf refreshPerformanceHud];
        }];
      }
      [self refreshPerformanceHud];
    } else {
      [self.perfTimer invalidate];
      self.perfTimer = nil;
      [self.perfHudView reset];
      [self.gpuDvfsEstimator reset];
      self.lastCpuWallTime = 0;
    }
  }
#else
  if (self.thermalBadge) {
    self.thermalBadge.hidden = hidden;
    if (!hidden) [self refreshThermalBadge];
  }
#endif
}

#pragma mark - menus

- (void)presentAlert:(UIViewController *)alert onPresenter:(UIViewController *)presenter {
  UIPopoverPresentationController *popover = alert.popoverPresentationController;
  if (popover) {
    popover.sourceView = presenter.view;
    popover.sourceRect = CGRectMake(CGRectGetMidX(presenter.view.bounds), CGRectGetMidY(presenter.view.bounds), 1, 1);
  }
  [presenter presentViewController:alert animated:YES completion:nil];
}

- (void)finishPresenting:(UIViewController *)controller onHost:(UIViewController *)host {
  if (!host || self.stopping) return;
  [self setGamePaused:YES];
  UIPopoverPresentationController *popover = controller.popoverPresentationController;
  if (popover) {   // iPad: anchor the action sheet on the button
    popover.sourceView = self.button ?: host.view;
    popover.sourceRect = self.button ? self.button.bounds : CGRectMake(CGRectGetMidX(host.view.bounds), 0, 1, 1);
  }
  self.presented = controller;
  [host presentViewController:controller animated:YES completion:nil];
#if RB_S2ARM_HAS_TRANSLATION
  __weak S2ArmSessionMenu *weakSelf = self;
  [RBMenuGamepadNavigator attachToMenuRoot:controller onRequestClose:^{
    [weakSelf closeMenuAndResume];
  }];
#endif
}

- (BOOL)present:(UIViewController *)controller {
  UIViewController *host = self.viewController;
  if (!host || self.stopping) return NO;
  if (host.presentedViewController) {
    // One of ours is up: replace it or stack an alert on top. Something of the engine is up (its own settings, saves): leave it alone.
    if (host.presentedViewController != self.presented) return NO;
    if ([controller isKindOfClass:UIAlertController.class] &&
        [self.presented isKindOfClass:S2ArmMenuNavigationController.class]) {
      UIViewController *topPresenter = self.presented;
      while (topPresenter.presentedViewController && !topPresenter.presentedViewController.isBeingDismissed) {
        topPresenter = topPresenter.presentedViewController;
      }
      if ([topPresenter isKindOfClass:UIAlertController.class]) {
        UIViewController *alertParent = topPresenter.presentingViewController ?: self.presented;
        __weak S2ArmSessionMenu *weakSelf = self;
        [alertParent dismissViewControllerAnimated:NO completion:^{
          S2ArmSessionMenu *menu = weakSelf;
          if (!menu || menu.stopping) return;
          [menu presentAlert:controller onPresenter:alertParent];
        }];
        return YES;
      }
      [self presentAlert:controller onPresenter:topPresenter];
      return YES;
    }
    __weak S2ArmSessionMenu *weakSelf = self;
    [host dismissViewControllerAnimated:NO completion:^{
      S2ArmSessionMenu *menu = weakSelf;
      if (!menu || menu.stopping) return;
      [menu finishPresenting:controller onHost:host];
    }];
    return YES;
  }
  [self finishPresenting:controller onHost:host];
  return YES;
}

- (void)showMenu {
  // An overlay changes the measured scenario. Retain the partial evidence,
  // but never silently compare this window with a clean one.
  s2a_rb_guest_benchmark_fn benchmark = (s2a_rb_guest_benchmark_fn)dlsym(RTLD_DEFAULT, S2A_RB_GUEST_BENCHMARK);
  if (benchmark) (void)benchmark(3, NULL, NULL, 0);
  __weak S2ArmSessionMenu *weakSelf = self;
  NSString *gid = self.gameId;
  BOOL overlayOn = S2ArmSettingsPerformanceOverlay(gid);

  NSMutableArray<S2ArmMenuItem *> *mainItems = [NSMutableArray array];

  S2ArmMenuItem *overlayItem = [S2ArmMenuItem new];
  overlayItem.title = [self text:overlayOn ? @"menu.performanceOff" : @"menu.performanceOn"];
  overlayItem.symbolName = @"speedometer";
  overlayItem.handler = ^{
    S2ArmSettingsSetPerformanceOverlay(gid, !overlayOn);   // the game's profile, else global
    [weakSelf applyOverlay];
    [weakSelf closeMenuAndResume];
  };
  [mainItems addObject:overlayItem];

  // Graphics settings are hidden in this in-game menu (S2Arm already exposes game graphics settings);
  // keep the menu focused on returning to RewindBox, overlay, translation, and benchmark.
#if RB_S2ARM_HAS_TRANSLATION
  if (self.translationSession) {
    S2ArmMenuItem *trItem = [S2ArmMenuItem new];
    trItem.title = RBTranslationMenuTitle(nil);
    trItem.detail = RBTranslationMenuSummary(self.gameId, nil);
    trItem.symbolName = @"globe";
    trItem.handler = ^{ [weakSelf showTranslationSettings]; };
    [mainItems addObject:trItem];
  }
  {
    S2ArmMenuItem *recItem = [S2ArmMenuItem new];
    recItem.title = RBRecordingMenuTitle(nil);
    recItem.detail = RBRecordingMenuSummary(nil);
    recItem.symbolName = @"record.circle";
    recItem.handler = ^{ [weakSelf showRecordingMenu]; };
    [mainItems addObject:recItem];
  }
#endif
  if (benchmark && [[self benchmarkStatus][@"available"] boolValue]) {
    S2ArmMenuItem *benchItem = [S2ArmMenuItem new];
    benchItem.title = [self text:@"menu.benchmark"];
    benchItem.symbolName = @"gauge.with.dots.needle.67percent";
    benchItem.handler = ^{ [weakSelf showBenchmark]; };
    [mainItems addObject:benchItem];
  }

  S2ArmMenuItem *quitItem = [S2ArmMenuItem new];
  quitItem.title = [self text:@"menu.quit"];
  quitItem.symbolName = @"rectangle.portrait.and.arrow.right";
  quitItem.destructive = YES;
  quitItem.handler = ^{ [weakSelf confirmQuit]; };

  S2ArmMenuTableViewController *tableVC =
      [[S2ArmMenuTableViewController alloc] initWithTitle:[self text:@"menu.title"]
                                              resumeTitle:[self text:@"menu.resume"]
                                                 sections:@[ mainItems, @[ quitItem ] ]
                                                 onResume:^{ [weakSelf closeMenuAndResume]; }];
  S2ArmMenuNavigationController *nav = [[S2ArmMenuNavigationController alloc] initWithRootViewController:tableVC];
  nav.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
  nav.modalPresentationStyle = UIModalPresentationPageSheet;
  nav.presentationController.delegate = nav;
  nav.onDismissed = ^{ [weakSelf handleMenuDismissed]; };
  [self present:nav];
}

#if RB_S2ARM_HAS_TRANSLATION
- (void)showRecordingMenu {
  __weak S2ArmSessionMenu *weakSelf = self;
  UINavigationController *existingNav =
      [self.presented isKindOfClass:S2ArmMenuNavigationController.class]
          ? (UINavigationController *)self.presented
          : nil;
  UIViewController *recVC = [RBRecordingMenuViewController
      controllerForEngine:@"S2Arm"
                   locale:nil
         onCloseAndResume:^{ [weakSelf closeMenuAndResume]; }];
  if (existingNav != nil) {
    [existingNav pushViewController:recVC animated:YES];
  }
}

- (void)showTranslationSettings {
  if (!self.translationSession) return;
  [self.translationSession setPaused:YES];
  __weak S2ArmSessionMenu *weakSelf = self;
  UINavigationController *existingNav =
      [self.presented isKindOfClass:S2ArmMenuNavigationController.class]
          ? (UINavigationController *)self.presented
          : nil;
  __block __weak UINavigationController *weakNav = existingNav;
  UIViewController *settingsVC = [self.translationSession
      makeSettingsViewControllerWithOnDismiss:^{
        S2ArmSessionMenu *menu = weakSelf;
        if (menu && !menu.gamePaused) {
          [menu.translationSession setPaused:NO];
        }
      }
      onCloseAndResume:^{
        S2ArmSessionMenu *menu = weakSelf;
        if (menu && menu.presented != nil) {
          [menu closeMenuAndResume];
          return;
        }
        UINavigationController *navToDismiss = weakNav;
        if (navToDismiss != nil) {
          [navToDismiss dismissViewControllerAnimated:YES completion:^{
            [weakSelf.translationSession setPaused:NO];
          }];
        } else {
          [weakSelf.translationSession setPaused:NO];
        }
      }];
  if (existingNav != nil) {
    [existingNav pushViewController:settingsVC animated:YES];
    return;
  }
  UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:settingsVC];
  weakNav = nav;
  nav.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
  nav.modalPresentationStyle = UIModalPresentationPageSheet;
  [self present:nav];
}
#endif

#pragma mark - reproducible benchmark (optional engine entry point)

- (NSDictionary *)benchmarkStatus {
  s2a_rb_guest_benchmark_fn benchmark = (s2a_rb_guest_benchmark_fn)dlsym(RTLD_DEFAULT, S2A_RB_GUEST_BENCHMARK);
  if (!benchmark) return @{};
  char output[32768] = {0};
  if (benchmark(0, NULL, output, sizeof output) != 0) return @{};
  NSData *data = [NSData dataWithBytes:output length:strnlen(output, sizeof output)];
  id result = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
  return [result isKindOfClass:NSDictionary.class] ? result : @{};
}

- (void)benchmarkMessage:(NSString *)message {
  UIAlertController *alert = [UIAlertController alertControllerWithTitle:[self text:@"menu.benchmark"]
                                                                 message:message preferredStyle:UIAlertControllerStyleAlert];
  [alert addAction:[UIAlertAction actionWithTitle:[self text:@"menu.back"] style:UIAlertActionStyleCancel handler:nil]];
  [self present:alert];
}

- (void)showBenchmark {
  NSDictionary *status = [self benchmarkStatus];
  if ([status[@"active"] boolValue]) {
    [self benchmarkMessage:[self text:@"menu.benchmarkInterrupted"]];
    return;
  }
  NSString *message = [self text:@"menu.benchmarkInstructions"];
  NSDictionary *last = [status[@"lastsummary"] isKindOfClass:NSDictionary.class] ? status[@"lastsummary"] : nil;
  if (last) {
    NSString *result = [self text:[last[@"comparable"] boolValue] ? @"menu.benchmarkSaved" : @"menu.benchmarkInvalid"];
    message = [NSString stringWithFormat:@"%@\n\n%@", result, message];
  }
  UIAlertController *alert = [UIAlertController alertControllerWithTitle:[self text:@"menu.benchmark"]
                                                                 message:message preferredStyle:UIAlertControllerStyleAlert];
  NSString *scenarioKey = [@"rewindbox.s2arm.benchmark.scenario." stringByAppendingString:self.benchmarkContext[@"game_id"] ?: @"unknown"];
  [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
    field.placeholder = [self text:@"menu.benchmarkScenario"];
    field.text = [NSUserDefaults.standardUserDefaults stringForKey:scenarioKey];
    field.autocorrectionType = UITextAutocorrectionTypeNo;
    field.returnKeyType = UIReturnKeyDone;
  }];
  __weak S2ArmSessionMenu *weakSelf = self;
  __weak UIAlertController *weakAlert = alert;
  [alert addAction:[UIAlertAction actionWithTitle:[self text:@"menu.cancel"] style:UIAlertActionStyleCancel handler:nil]];
  [alert addAction:[UIAlertAction actionWithTitle:[self text:@"menu.benchmarkStart"] style:UIAlertActionStyleDefault
                                          handler:^(UIAlertAction *action) {
    S2ArmSessionMenu *menu = weakSelf;
    UIAlertController *dialog = weakAlert;
    NSString *scenario = [dialog.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!menu || menu.stopping) return;
    NSMutableDictionary *metadata = [menu.benchmarkContext mutableCopy] ?: [NSMutableDictionary dictionary];
    metadata[@"protocol_id"] = @"rb-switch2-bench-v1";
    metadata[@"duration_seconds"] = @180;
    metadata[@"scenario"] = scenario ?: @"";
    metadata[@"cold_confirmed"] = @YES;
    metadata[@"cache_protocol"] = @"warm-route-v1";
    // The overlay is a live host setting, unlike the graphics preferences.
    NSMutableDictionary *settings = [metadata[@"settings"] mutableCopy] ?: [NSMutableDictionary dictionary];
    settings[@"performanceOverlay"] = @(S2ArmSettingsPerformanceOverlay(menu.gameId));
    metadata[@"settings"] = settings;
    NSData *data = [NSJSONSerialization dataWithJSONObject:metadata options:0 error:NULL];
    NSString *json = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
    void (^start)(void) = ^{
      S2ArmSessionMenu *current = weakSelf;
      if (!current || current.stopping || !current.viewController.view.window) return;
      s2a_rb_guest_benchmark_fn benchmark = (s2a_rb_guest_benchmark_fn)dlsym(RTLD_DEFAULT, S2A_RB_GUEST_BENCHMARK);
      if (!json || !benchmark || benchmark(1, json.UTF8String, NULL, 0) != 0) {
        [current benchmarkMessage:[current text:@"menu.benchmarkFailed"]];
      } else {
        [NSUserDefaults.standardUserDefaults setObject:scenario forKey:scenarioKey];
      }
    };
    UIViewController *host = menu.viewController;
    if (host && host.presentedViewController != nil) {
      [host dismissViewControllerAnimated:YES completion:^{
        [weakSelf handleMenuDismissed];
        start();
      }];
    } else {
      UIViewController *presenter = dialog.presentingViewController;
      if (presenter) {
        [presenter dismissViewControllerAnimated:YES completion:^{
          [weakSelf handleMenuDismissed];
          start();
        }];
      } else {
        dispatch_async(dispatch_get_main_queue(), ^{
          // A missing presenter is not proof that the dismissal animation ended.
          // Refuse this attempt if its dialog still covers the game.
          if (!dialog.viewIfLoaded.window) {
            [weakSelf handleMenuDismissed];
            start();
          } else {
            [weakSelf benchmarkMessage:[weakSelf text:@"menu.benchmarkFailed"]];
          }
        });
      }
    }
  }]];
  [self present:alert];
}

- (NSString *)label:(NSString *)setting value:(id)value {
  if ([setting isEqualToString:@"docked"]) return [self text:[value boolValue] ? @"menu.modeDocked" : @"menu.modeHandheld"];
  if ([setting isEqualToString:@"widescreen"]) return [self text:[value boolValue] ? @"menu.formatWide" : @"menu.format169"];
  if ([setting isEqualToString:@"frameGeneration"])
    return [self text:[value boolValue] ? @"menu.frameGenerationOn" : @"menu.frameGenerationOff"];
  NSDictionary *keys = @{
    @"resolutionScale" : @{@"0.5" : @"menu.res050", @"0.75" : @"menu.res075", @"1" : @"menu.res100"},
    @"shadowQuality" : @{@"1" : @"menu.shadow100", @"0.75" : @"menu.shadow075", @"0.5" : @"menu.shadow050"},
    @"antiAliasing" : @{@"None" : @"menu.aaNone", @"SmaaMedium" : @"menu.aaSmaaMedium", @"SmaaHigh" : @"menu.aaSmaaHigh"},
    @"scalingFilter" : @{@"Bilinear" : @"menu.filterBilinear", @"Nearest" : @"menu.filterNearest"},
    @"frameRateLimit" : @{@"60" : @"menu.fps60", @"120" : @"menu.fps120", @"0" : @"menu.fpsUnlimited"},   // no 30 (engine patch 0319)
    @"displayRate" : @{@"auto" : @"menu.displayRateAuto", @"60" : @"menu.displayRate60", @"120" : @"menu.displayRate120"},
    @"pipelineMode" : @{@"fluid" : @"menu.pipelineFluid", @"strict" : @"menu.pipelineStrict"},
    @"performanceProfile" : @{@"balanced" : @"menu.profileBalanced", @"performance" : @"menu.profilePerformance", @"thermalDrs" : @"menu.profileThermalDrs"},
  };
  if ([setting isEqualToString:@"gameLanguage"]) {
    if ([value isEqual:@"auto"]) return [self text:@"menu.languageAuto"];
    NSString *name = self.strings[[@"lang." stringByAppendingString:value]];
    return name.length ? name : value;
  }
  NSString *key = keys[setting][value];
  return key ? [self text:key] : [value description];
}

// The running game's profile when it has one (its title and message say so; every change stays with this game), else the global
// settings, with an item that gives the game a profile made from the values of the moment (nothing changes until a value does).
- (void)showSettings {
  NSString *gid = self.gameId;
  BOOL profile = S2ArmSettingsGameHasProfile(gid);
  NSDictionary *settings = S2ArmSettingsForGame(gid);
  NSString *message = [NSString stringWithFormat:@"%@\n%@", [self text:profile ? @"menu.gameScope" : @"menu.globalScope"],
                                                 [self text:@"menu.nextLaunch"]];
  UIAlertController *sheet = [UIAlertController alertControllerWithTitle:[self text:profile ? @"menu.gameSettings" : @"menu.settings"]
                                                                 message:message
                                                          preferredStyle:UIAlertControllerStyleActionSheet];
  __weak S2ArmSessionMenu *weakSelf = self;
  for (NSString *setting in SettingKeys()) {
    NSString *title = [NSString stringWithFormat:@"%@ : %@", [self text:TitleKey(setting)], [self label:setting value:settings[setting]]];
    [sheet addAction:[UIAlertAction actionWithTitle:title
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) { [weakSelf showChoices:setting]; }]];
  }
  if (!profile && S2ArmSettingsGameKey(gid)) {
    [sheet addAction:[UIAlertAction actionWithTitle:[self text:@"menu.gameCreate"]
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
                                              (void)S2ArmSettingsGameCreateProfile(gid);
                                              [weakSelf showSettings];
                                            }]];
  }
  [sheet addAction:[UIAlertAction actionWithTitle:[self text:@"menu.back"]
                                            style:UIAlertActionStyleCancel
                                          handler:^(UIAlertAction *action) { [weakSelf showMenu]; }]];
  [self present:sheet];
}

static BOOL S2ArmJSONBool(id value) {
  return [value isKindOfClass:NSNumber.class] && [(NSNumber *)value boolValue];
}

static int S2ArmJSONInt(id value) {
  return [value isKindOfClass:NSNumber.class] ? [(NSNumber *)value intValue] : 0;
}

static unsigned int S2ArmJSONUInt(id value) {
  return [value isKindOfClass:NSNumber.class] ? [(NSNumber *)value unsignedIntValue] : 0u;
}

static double S2ArmJSONDouble(id value) {
  return [value isKindOfClass:NSNumber.class] ? [(NSNumber *)value doubleValue] : 0.0;
}

- (nullable NSString *)frameGenerationStatusNoteForStatus:(nullable NSDictionary<NSString *, id> *)st {
  if (![st isKindOfClass:NSDictionary.class] || !st.count) return nil;
  if (!S2ArmJSONBool(st[@"supported"])) return [self text:@"menu.frameGenerationUnavailable"];
  NSString *state = [st[@"state"] isKindOfClass:NSString.class] ? st[@"state"] : @"";
  NSString *why = [st[@"why"] isKindOfClass:NSString.class] ? st[@"why"] : @"";
  int rateMode = S2ArmJSONInt(st[@"rate_mode"]);
  int gridHz = S2ArmJSONInt(st[@"grid_hz"]);
  int screenHz = S2ArmJSONInt(st[@"screen_hz"]);
  unsigned int workW = S2ArmJSONUInt(st[@"work_w"]);
  unsigned int workH = S2ArmJSONUInt(st[@"work_h"]);
  double nativeFps = S2ArmJSONDouble(st[@"native_fps"]);
  double holdLeft = S2ArmJSONDouble(st[@"hold_left_s"]);
  if ([state isEqualToString:@"off"] || [state isEqualToString:@"legacy"]) return nil;
  if ([state isEqualToString:@"active"]) {
    if (workW > 0 && workH > 0) {
      return [NSString stringWithFormat:@"%@ (%d Hz · %u×%u)", [self text:@"menu.fgStatusActive"], gridHz, workW, workH];
    }
    return [NSString stringWithFormat:@"%@ (%d Hz)", [self text:@"menu.fgStatusActive"], gridHz];
  }
  if ([state isEqualToString:@"waiting"] && rateMode == 1 && screenHz >= 120 &&
      ([why isEqualToString:@"native-rate-above-half-the-display"] || nativeFps > 30.5)) {
    return [self text:@"menu.fgStatus60HzCap"];
  }
  if ([state isEqualToString:@"waiting"] && ([why isEqualToString:@"warming-up"] || [why isEqualToString:@"interpolator-not-ready"])) {
    return [self text:@"menu.fgStatusWarmup"];
  }
  if ([state isEqualToString:@"waiting"]) {
    if (why.length && ![why isEqualToString:@"none"]) {
      return [NSString stringWithFormat:@"%@ (%@)", [self text:@"menu.fgStatusWaiting"], why];
    }
    return [self text:@"menu.fgStatusWaiting"];
  }
  if ([state isEqualToString:@"suspended"]) {
    if (holdLeft >= 1.0 && why.length && ![why isEqualToString:@"none"]) {
      return [NSString stringWithFormat:@"%@ (%@, %.0fs)", [self text:@"menu.fgStatusSuspended"], why, holdLeft];
    }
    if (why.length && ![why isEqualToString:@"none"]) {
      return [NSString stringWithFormat:@"%@ (%@)", [self text:@"menu.fgStatusSuspended"], why];
    }
    return [self text:@"menu.fgStatusSuspended"];
  }
  return nil;
}

- (void)showChoices:(NSString *)setting {
  NSString *gid = self.gameId;
  BOOL profile = S2ArmSettingsGameHasProfile(gid);
  id current = S2ArmSettingsForGame(gid)[setting];
  // Patch 0078 / 0419: the frame-rate limit and pipeline compilation mode apply at once when the engine supports them
  BOOL live = self.applyNow != nil && ([setting isEqualToString:@"frameRateLimit"] || [setting isEqualToString:@"pipelineMode"]);
  // Frame generation and its display rate at once in a session started with frame generation on (or engine 0856+ live-armable); the next start otherwise; never where the
  // engine cannot (the engine answers the display rate itself: an engine without s2a_rb_guest_set_display_rate takes it at the next start, and one that
  // refuses it now, on Metal 3 or before the session's first frame, is not said to take it at once)
  BOOL frameInterpolation = [setting isEqualToString:@"frameGeneration"] || [setting isEqualToString:@"displayRate"];
  NSDictionary<NSString *, id> *fgSnapshot = (frameInterpolation && self.frameGenerationStatus) ? self.frameGenerationStatus() : nil;
  if ([fgSnapshot isKindOfClass:NSDictionary.class] && fgSnapshot.count && !S2ArmJSONBool(fgSnapshot[@"supported"])) {
    self.frameInterpolationUnavailable = YES;
  }
  if (frameInterpolation) live = self.applyNow != nil && self.frameInterpolationLive &&
                                 ([setting isEqualToString:@"frameGeneration"] || (self.displayRateLive && self.displayRateNow && self.displayRateNow()));
  NSString *message = frameInterpolation && self.frameInterpolationUnavailable ? @"menu.frameGenerationUnavailable"
                      : live ? @"menu.liveNow" : @"menu.nextLaunch";
  NSString *note = [self text:message];
  if (profile) note = [NSString stringWithFormat:@"%@\n%@", [self text:@"menu.gameSettings"], note];   // the choice is this game's
  if (frameInterpolation && !self.frameInterpolationUnavailable) {
    NSString *fgStatus = [self frameGenerationStatusNoteForStatus:fgSnapshot];
    if (fgStatus.length) note = [NSString stringWithFormat:@"%@\n%@", note, fgStatus];
  }
  UIAlertController *sheet = [UIAlertController alertControllerWithTitle:[self text:TitleKey(setting)]
                                                                 message:note
                                                          preferredStyle:UIAlertControllerStyleActionSheet];
  __weak S2ArmSessionMenu *weakSelf = self;
#if RB_S2ARM_HAS_TRANSLATION
  const BOOL supports120 = RBFoldableSupportsProMotion120Hz(nil);
  NSString *incompatibleLabel = RBFoldableIncompatibleIPhoneLabel(nil);
#else
  const BOOL supports120 = YES;
  NSString *incompatibleLabel = @"iPhone non compatible";
#endif
  for (id value in Choices(setting)) {
    const BOOL disable120 = [setting isEqualToString:@"displayRate"] && [value isEqual:@"120"] && !supports120;
    NSString *label = [self label:setting value:value];
    if (disable120) {
      label = [NSString stringWithFormat:@"%@ — %@", label, incompatibleLabel];
    } else if ([value isEqual:current]) {
      label = [@"✓ " stringByAppendingString:label];
    }
    UIAlertAction *act = [UIAlertAction actionWithTitle:label
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
                                                  if (disable120) return;
                                                  S2ArmSettingsApplyForGame(gid, @{setting : value});   // the game's profile, else global
                                                  S2ArmSessionMenu *menu = weakSelf;
                                                  if (menu.applyNow) (void)menu.applyNow(setting, value);   // stored above for the next start too
                                                  // Patch 0345: the engine cannot interpolate here; the choice stays stored, the player is told
                                                  if (frameInterpolation && menu.frameInterpolationUnavailable) [menu showFrameInterpolationUnavailable];
                                                  else [menu showSettings];
                                                }];
    if (disable120) act.enabled = NO;
    [sheet addAction:act];
  }
  [sheet addAction:[UIAlertAction actionWithTitle:[self text:@"menu.back"]
                                            style:UIAlertActionStyleCancel
                                          handler:^(UIAlertAction *action) { [weakSelf showSettings]; }]];
  [self present:sheet];
}

// Patch 0345: the engine answered -2 (this device or its graphics backend cannot interpolate frames). Back returns to the settings.
- (void)showFrameInterpolationUnavailable {
  UIAlertController *alert = [UIAlertController alertControllerWithTitle:[self text:@"menu.frameGeneration"]
                                                                 message:[self text:@"menu.frameGenerationUnavailable"]
                                                          preferredStyle:UIAlertControllerStyleAlert];
  __weak S2ArmSessionMenu *weakSelf = self;
  [alert addAction:[UIAlertAction actionWithTitle:[self text:@"menu.back"]
                                            style:UIAlertActionStyleCancel
                                          handler:^(UIAlertAction *action) { [weakSelf showSettings]; }]];
  [self present:alert];
}

- (void)confirmQuit {
  UIAlertController *alert = [UIAlertController alertControllerWithTitle:[self text:@"menu.quitTitle"]
                                                                 message:[self text:@"menu.quitMessage"]
                                                          preferredStyle:UIAlertControllerStyleAlert];
  __weak S2ArmSessionMenu *weakSelf = self;
  [alert addAction:[UIAlertAction actionWithTitle:[self text:@"menu.cancel"] style:UIAlertActionStyleCancel handler:nil]];
  [alert addAction:[UIAlertAction actionWithTitle:[self text:@"menu.quit"]
                                            style:UIAlertActionStyleDestructive
                                          handler:^(UIAlertAction *action) {
                                            S2ArmSessionMenu *menu = weakSelf;
                                            if (!menu || menu.stopping) return;
                                            menu.stopping = YES;   // no further menu: the session ends, then the host dismisses
                                            [menu resumeEngineForStop];
                                            if (menu.stop) menu.stop();
                                          }]];
  [self present:alert];
}

@end
