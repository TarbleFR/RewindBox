// SPDX-License-Identifier: BSD-3-Clause
#import "XeniaSessionMenu.h"
#import <rewind_translation/RewindTranslation.h>

#include <mach/mach.h>

NSArray<NSString*>* RBXeniaOverlayLevels(void) {
  return @[ @"off", @"simple", @"detailed" ];
}

const NSInteger RBXeniaResolutionCount = 17;

// XeniOS src/xenia/gpu/graphics_system.cc internal_display_resolution (0...16).
NSString* RBXeniaResolutionLabel(NSInteger index) {
  static NSArray<NSString*>* labels;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    labels = @[
      @"640×480", @"640×576", @"720×480", @"720×576", @"800×600", @"848×480", @"1024×768",
      @"1152×864", @"1280×720", @"1280×768", @"1280×960", @"1280×1024", @"1360×768",
      @"1440×900", @"1680×1050", @"1920×540", @"1920×1080"
    ];
  });
  return index >= 0 && index < (NSInteger)labels.count ? labels[(NSUInteger)index] : labels[8];
}

static NSString* RBXeniaText(NSDictionary<NSString*, NSString*>* texts, NSString* key, NSString* fallback) {
  id value = texts[key];
  return [value isKindOfClass:NSString.class] && [value length] ? value : fallback;
}

// ------------------------------------------------------------------ choices

@interface RBXeniaChoiceMenu : UITableViewController
@property(nonatomic, copy) NSArray<NSString*>* values;
@property(nonatomic, copy) NSArray<NSString*>* titles;
@property(nonatomic, copy) NSString* selected;
@property(nonatomic, copy, nullable) NSString* footer;
@property(nonatomic, copy) void (^chosen)(NSString* value);
@end

@implementation RBXeniaChoiceMenu

- (instancetype)init {
  return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (NSInteger)tableView:(UITableView*)tableView numberOfRowsInSection:(NSInteger)section {
  return (NSInteger)self.values.count;
}

- (UITableViewCell*)tableView:(UITableView*)tableView cellForRowAtIndexPath:(NSIndexPath*)indexPath {
  UITableViewCell* cell = [tableView dequeueReusableCellWithIdentifier:@"choice"];
  if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"choice"];
  const NSUInteger row = (NSUInteger)indexPath.row;
  cell.textLabel.text = self.titles[row];
  cell.accessoryType = [self.values[row] isEqualToString:self.selected] ? UITableViewCellAccessoryCheckmark
                                                                        : UITableViewCellAccessoryNone;
  return cell;
}

- (NSString*)tableView:(UITableView*)tableView titleForFooterInSection:(NSInteger)section {
  return self.footer;
}

- (void)tableView:(UITableView*)tableView didSelectRowAtIndexPath:(NSIndexPath*)indexPath {
  [tableView deselectRowAtIndexPath:indexPath animated:YES];
  NSString* value = self.values[(NSUInteger)indexPath.row];
  const BOOL changed = ![value isEqualToString:self.selected];
  self.selected = value;
  [tableView reloadData];
  if (changed && self.chosen) self.chosen(value);
  [self.navigationController popViewControllerAnimated:YES];
}

@end

// --------------------------------------------------------------------- menu

typedef NS_ENUM(NSInteger, RBXeniaMenuSection) {
  RBXeniaMenuSectionResume,
  RBXeniaMenuSectionDisplay,
  RBXeniaMenuSectionGame,
  RBXeniaMenuSectionSession,
  RBXeniaMenuSectionCount,
};

typedef NS_ENUM(NSInteger, RBXeniaGameRow) {
  RBXeniaGameRowAspect,
  RBXeniaGameRowResolution,
  RBXeniaGameRowLetterbox,
  RBXeniaGameRowCount,
};

@interface RBXeniaSessionMenu ()
@property(nonatomic, weak) id<RBXeniaSessionMenuHost> host;
@property(nonatomic, copy) NSDictionary<NSString*, NSString*>* texts;
@property(nonatomic, copy) NSString* locale;
@property(nonatomic, strong) NSMutableDictionary<NSString*, NSString*>* settings;
@property(nonatomic, copy) NSString* overlayLevel;
/// Set once an action closes the menu, so a swipe-dismiss does not also resume.
@property(nonatomic, assign) BOOL closing;
@end

@implementation RBXeniaSessionMenu

- (instancetype)initWithTitle:(NSString*)title
                        texts:(NSDictionary<NSString*, NSString*>*)texts
                       locale:(NSString*)locale
                     settings:(NSDictionary<NSString*, NSString*>*)settings
                 overlayLevel:(NSString*)overlayLevel
                         host:(id<RBXeniaSessionMenuHost>)host {
  if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
    self.title = title;
    _texts = [texts copy];
    _locale = [locale copy];
    _settings = [settings mutableCopy];
    _overlayLevel = [RBXeniaOverlayLevels() containsObject:overlayLevel] ? [overlayLevel copy] : @"off";
    _host = host;
  }
  return self;
}

- (NSString*)text:(NSString*)key fallback:(NSString*)fallback {
  return RBXeniaText(self.texts, key, fallback);
}

- (NSString*)setting:(NSString*)key fallback:(NSString*)fallback {
  NSString* value = self.settings[key];
  return value.length ? value : fallback;
}

- (NSArray<NSString*>*)overlayTitles {
  return @[ [self text:@"overlayOff" fallback:@"Off"], [self text:@"overlaySimple" fallback:@"Simple"],
            [self text:@"overlayDetailed" fallback:@"Detailed"] ];
}

- (NSArray<NSString*>*)resolutionValues {
  NSMutableArray<NSString*>* values = [NSMutableArray array];
  for (NSInteger index = 0; index < RBXeniaResolutionCount; index++) [values addObject:@(index).stringValue];
  return values;
}

- (NSArray<NSString*>*)resolutionTitles {
  NSMutableArray<NSString*>* titles = [NSMutableArray array];
  NSString* fallback = [self text:@"default" fallback:@"default"];
  for (NSInteger index = 0; index < RBXeniaResolutionCount; index++) {
    NSString* label = RBXeniaResolutionLabel(index);
    [titles addObject:index == 8 ? [NSString stringWithFormat:@"%@ (%@)", label, fallback] : label];
  }
  return titles;
}

- (NSString*)titleOf:(NSString*)value values:(NSArray<NSString*>*)values titles:(NSArray<NSString*>*)titles {
  const NSUInteger index = [values indexOfObject:value];
  return index == NSNotFound ? value : titles[index];
}

// key, values, titles of a row of the This game section.
- (void)gameRow:(NSInteger)row key:(NSString**)key values:(NSArray<NSString*>**)values
         titles:(NSArray<NSString*>**)titles title:(NSString**)title fallback:(NSString**)fallback {
  switch (row) {
    case RBXeniaGameRowAspect:
      *key = @"widescreen";
      *values = @[ @"true", @"false" ];
      *titles = @[ [self text:@"aspectWide" fallback:@"16:9 (widescreen)"], [self text:@"aspectStandard" fallback:@"4:3"] ];
      *title = [self text:@"aspect" fallback:@"Aspect ratio"];
      *fallback = @"true";
      break;
    case RBXeniaGameRowResolution:
      *key = @"internal_display_resolution";
      *values = [self resolutionValues];
      *titles = [self resolutionTitles];
      *title = [self text:@"resolution" fallback:@"Resolution reported to the game"];
      *fallback = @"8";
      break;
    default:
      *key = @"present_letterbox";
      *values = @[ @"true", @"false" ];
      *titles = @[ [self text:@"on" fallback:@"On"], [self text:@"off" fallback:@"Off"] ];
      *title = [self text:@"letterbox" fallback:@"Letterbox"];
      *fallback = @"true";
      break;
  }
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.tableView.cellLayoutMarginsFollowReadableWidth = YES;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView*)tableView {
  return RBXeniaMenuSectionCount;
}

- (NSInteger)tableView:(UITableView*)tableView numberOfRowsInSection:(NSInteger)section {
  switch (section) {
    case RBXeniaMenuSectionResume:
      return 1;
    case RBXeniaMenuSectionDisplay:
      return [self.host respondsToSelector:@selector(sessionMenuMakeTranslationSettings)] ? 3 : 2;
    case RBXeniaMenuSectionGame:
      return RBXeniaGameRowCount;
    default:
      return 2;
  }
}

- (NSString*)tableView:(UITableView*)tableView titleForHeaderInSection:(NSInteger)section {
  if (section == RBXeniaMenuSectionDisplay) return [self text:@"display" fallback:@"Display"];
  if (section == RBXeniaMenuSectionGame) return [self text:@"thisGame" fallback:@"This game"];
  return nil;
}

- (NSString*)tableView:(UITableView*)tableView titleForFooterInSection:(NSInteger)section {
  if (section == RBXeniaMenuSectionDisplay)
    return [self text:@"appliesNow" fallback:@"Applies now, to all Xbox 360 games."];
  if (section == RBXeniaMenuSectionGame)
    return [self text:@"nextLaunch"
             fallback:@"Aspect ratio, resolution and letterbox apply the next time this game starts. "
                      @"They are saved for this game."];
  return nil;
}

- (UITableViewCell*)tableView:(UITableView*)tableView cellForRowAtIndexPath:(NSIndexPath*)indexPath {
  UITableViewCell* cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
  cell.accessoryType = UITableViewCellAccessoryNone;
  switch (indexPath.section) {
    case RBXeniaMenuSectionResume:
      cell.textLabel.text = [self text:@"resume" fallback:@"Resume"];
      cell.textLabel.textColor = self.view.tintColor;
      cell.textLabel.font = [UIFont boldSystemFontOfSize:UIFont.labelFontSize];
      break;
    case RBXeniaMenuSectionDisplay:
      if (indexPath.row == 0) {
        cell.textLabel.text = [self text:@"overlay" fallback:@"Performance overlay"];
        cell.detailTextLabel.text = [self titleOf:self.overlayLevel values:RBXeniaOverlayLevels()
                                           titles:[self overlayTitles]];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
      } else if (indexPath.row == 1 &&
                 [self.host respondsToSelector:@selector(sessionMenuMakeTranslationSettings)]) {
        cell.textLabel.text = RBTranslationMenuTitle(self.locale);
        cell.detailTextLabel.text = [self.host respondsToSelector:@selector(sessionMenuTranslationSummary)]
            ? [self.host sessionMenuTranslationSummary]
            : nil;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.accessibilityIdentifier = @"xenia.menu.autoTranslation";
      } else {
        cell.textLabel.text = RBRecordingMenuTitle(self.locale);
        cell.detailTextLabel.text = RBRecordingMenuSummary(self.locale);
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.accessibilityIdentifier = @"xenia.menu.recording";
      }
      break;
    case RBXeniaMenuSectionGame: {
      NSString* key = nil;
      NSString* title = nil;
      NSString* fallback = nil;
      NSArray<NSString*>* values = nil;
      NSArray<NSString*>* titles = nil;
      [self gameRow:indexPath.row key:&key values:&values titles:&titles title:&title fallback:&fallback];
      cell.textLabel.text = title;
      cell.detailTextLabel.text = [self titleOf:[self setting:key fallback:fallback] values:values titles:titles];
      cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
      break;
    }
    default:
      if (indexPath.row == 0) {
        cell.textLabel.text = [self text:@"touchControls" fallback:@"Edit touch controls"];
      } else {
        cell.textLabel.text = [self text:@"quit" fallback:@"Quit game"];
        cell.textLabel.textColor = UIColor.systemRedColor;
      }
      break;
  }
  return cell;
}

- (void)pushChoiceTitled:(NSString*)title
                  values:(NSArray<NSString*>*)values
                  titles:(NSArray<NSString*>*)titles
                selected:(NSString*)selected
                  footer:(NSString*)footer
                  chosen:(void (^)(NSString* value))chosen {
  RBXeniaChoiceMenu* choice = [[RBXeniaChoiceMenu alloc] init];
  choice.title = title;
  choice.values = values;
  choice.titles = titles;
  choice.selected = selected;
  choice.footer = footer;
  choice.chosen = chosen;
  [self.navigationController pushViewController:choice animated:YES];
}

- (void)closeThen:(void (^)(id<RBXeniaSessionMenuHost> host))action {
  if (self.closing) return;
  self.closing = YES;
  id<RBXeniaSessionMenuHost> host = self.host;
  [self.navigationController dismissViewControllerAnimated:YES completion:^{
    if (host) action(host);
  }];
}

- (void)tableView:(UITableView*)tableView didSelectRowAtIndexPath:(NSIndexPath*)indexPath {
  [tableView deselectRowAtIndexPath:indexPath animated:YES];
  // Each case is its own scope: a block literal may not be jumped over (ARC).
  switch (indexPath.section) {
    case RBXeniaMenuSectionResume: {
      [self closeThen:^(id<RBXeniaSessionMenuHost> host) { [host sessionMenuResume]; }];
      break;
    }
    case RBXeniaMenuSectionDisplay: {
      BOOL hasTr = [self.host respondsToSelector:@selector(sessionMenuMakeTranslationSettings)];
      if (hasTr && indexPath.row == 1) {
        UIViewController* vc = [self.host sessionMenuMakeTranslationSettings];
        if (vc) [self.navigationController pushViewController:vc animated:YES];
        break;
      }
      if ((hasTr && indexPath.row == 2) || (!hasTr && indexPath.row == 1)) {
        __weak RBXeniaSessionMenu* weakRecSelf = self;
        UIViewController* vc = [RBRecordingMenuViewController
            controllerForEngine:@"Xenia"
                         locale:self.locale
               onCloseAndResume:^{
                 [weakRecSelf closeThen:^(id<RBXeniaSessionMenuHost> host) { [host sessionMenuResume]; }];
               }];
        [self.navigationController pushViewController:vc animated:YES];
        break;
      }
      __weak RBXeniaSessionMenu* weakSelf = self;
      [self pushChoiceTitled:[self text:@"overlay" fallback:@"Performance overlay"]
                      values:RBXeniaOverlayLevels()
                      titles:[self overlayTitles]
                    selected:self.overlayLevel
                      footer:[self text:@"appliesNow" fallback:@"Applies now, to all Xbox 360 games."]
                      chosen:^(NSString* value) {
        RBXeniaSessionMenu* strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.overlayLevel = value;
        [strongSelf.tableView reloadData];
        [strongSelf.host sessionMenuSetOverlayLevel:value];
      }];
      break;
    }
    case RBXeniaMenuSectionGame: {
      __weak RBXeniaSessionMenu* weakSelf = self;
      NSString* key = nil;
      NSString* title = nil;
      NSString* fallback = nil;
      NSArray<NSString*>* values = nil;
      NSArray<NSString*>* titles = nil;
      [self gameRow:indexPath.row key:&key values:&values titles:&titles title:&title fallback:&fallback];
      [self pushChoiceTitled:title
                      values:values
                      titles:titles
                    selected:[self setting:key fallback:fallback]
                      footer:[self tableView:tableView titleForFooterInSection:RBXeniaMenuSectionGame]
                      chosen:^(NSString* value) {
        RBXeniaSessionMenu* strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.settings[key] = value;
        [strongSelf.tableView reloadData];
        [strongSelf.host sessionMenuSetGameSetting:key value:value];
      }];
      break;
    }
    default: {
      if (indexPath.row == 0) {
        [self closeThen:^(id<RBXeniaSessionMenuHost> host) { [host sessionMenuEditTouchControls]; }];
      } else {
        [self closeThen:^(id<RBXeniaSessionMenuHost> host) { [host sessionMenuQuit]; }];
      }
      break;
    }
  }
}

// A swipe down closes the menu as Resume does.
- (void)presentationControllerDidDismiss:(UIPresentationController*)presentationController {
  if (self.closing) return;
  self.closing = YES;
  [self.host sessionMenuResume];
}

@end

// ------------------------------------------------------------------ overlay

@implementation RBXeniaPerformanceOverlay {
  NSDictionary<NSString*, NSString*>* _texts;
  NSString* _locale;
  BOOL _hasSample;
  uint64_t _lastFrames;
  uint64_t _lastNanoseconds;
  BOOL _hasCpuSample;
  double _lastCpuSeconds;
  BOOL _hasRate;
  double _fps;
  double _frameMilliseconds;
  double _cpuPercent;
  id _thermalObserver;
}

- (instancetype)initWithTexts:(NSDictionary<NSString*, NSString*>*)texts locale:(NSString*)locale {
  if ((self = [super initWithFrame:CGRectZero])) {
    _texts = [texts copy];
    _locale = [locale copy];
    _level = @"off";
    _cpuPercent = -1.0;
    self.engineName = @"XeniOS";
    self.localeIdentifier = _locale;
    self.accessibilityIdentifier = @"xenia.performance.overlay";
    self.hidden = YES;
    self.accessibilityElementsHidden = YES;
    __weak RBXeniaPerformanceOverlay* weakSelf = self;
    _thermalObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:NSProcessInfoThermalStateDidChangeNotification
                    object:nil
                     queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification* note) {
                  RBXeniaPerformanceOverlay* strongSelf = weakSelf;
                  if (strongSelf && !strongSelf.hidden) [strongSelf render];
                }];
    [self reset];
  }
  return self;
}

- (CGSize)intrinsicContentSize {
  return CGSizeMake(256.0, 102.0);
}

- (void)dealloc {
  if (_thermalObserver) [NSNotificationCenter.defaultCenter removeObserver:_thermalObserver];
}

- (void)setLevel:(NSString*)level {
  _level = [RBXeniaOverlayLevels() containsObject:level] ? [level copy] : @"off";
  self.hidden = [_level isEqualToString:@"off"];
  if (self.hidden) {
    _hasSample = NO;
    _hasCpuSample = NO;
    _hasRate = NO;
    _cpuPercent = -1.0;
    [self reset];
    return;
  }
  [self render];
}

- (void)resetSamples {
  _hasSample = NO;
  _hasCpuSample = NO;
}

- (void)sampleGuestFrames:(uint64_t)frames atNanoseconds:(uint64_t)nanoseconds {
  const double cpuSec = [RBPerformanceHudView processCpuSeconds];
  if (_hasSample && frames >= _lastFrames && nanoseconds > _lastNanoseconds) {
    const double seconds = (double)(nanoseconds - _lastNanoseconds) / 1e9;
    const uint64_t presented = frames - _lastFrames;
    _fps = (double)presented / seconds;
    _frameMilliseconds = presented ? seconds * 1000.0 / (double)presented : 0.0;
    if (_frameMilliseconds > 0.0) {
      [self recordFrameTimeMs:_frameMilliseconds];
    }
    if (_hasCpuSample && cpuSec >= _lastCpuSeconds && seconds > 0.0) {
      const NSUInteger cores = MAX((NSUInteger)1, NSProcessInfo.processInfo.activeProcessorCount);
      const double pct = ((cpuSec - _lastCpuSeconds) / (seconds * (double)cores)) * 100.0;
      _cpuPercent = isfinite(pct) && pct >= 0.0 ? MIN(pct, 100.0) : -1.0;
    }
    _hasRate = YES;
  }
  _lastFrames = frames;
  _lastNanoseconds = nanoseconds;
  _lastCpuSeconds = cpuSec;
  _hasCpuSample = YES;
  _hasSample = YES;
  [self render];
}

- (void)render {
  if (self.hidden) return;
  RBPerformanceHudSnapshot* snap = [[RBPerformanceHudSnapshot alloc] init];
  snap.engineName = @"XeniOS";
  snap.localeIdentifier = _locale;
  if (_hasRate && isfinite(_fps) && _fps >= 0.0) {
    snap.fps = _fps;
  }
  snap.resolutionText = self.resolutionBadge;
  snap.cpuModeText = self.cpuModeBadge.length > 0 ? self.cpuModeBadge : @"JIT";
  snap.graphicsApiText = @"MTL";
  if (_hasRate && _frameMilliseconds > 0.0) {
    snap.frameMs = _frameMilliseconds;
  }
  if (_cpuPercent >= 0.0) {
    snap.cpuPercent = _cpuPercent;
  }
  snap.thermalState = (NSInteger)NSProcessInfo.processInfo.thermalState;
  [self updateWithSnapshot:snap];
}

@end
