// SPDX-License-Identifier: GPL-2.0-or-later
#import "HinokiSessionMenu.h"
#import <rewind_translation/RewindTranslation.h>

static NSString* RBHinokiText(NSDictionary<NSString*, NSString*>* texts,
                              NSString* key,
                              NSString* fallback) {
  id value = texts[key];
  return ([value isKindOfClass:NSString.class] && [value length] > 0) ? value : fallback;
}

static BOOL RBHinokiParseBool(NSString* value, BOOL fallback) {
  if (!value.length) return fallback;
  NSString* lower = value.lowercaseString;
  if ([lower isEqualToString:@"true"] || [lower isEqualToString:@"1"] ||
      [lower isEqualToString:@"yes"] || [lower isEqualToString:@"on"]) {
    return YES;
  }
  if ([lower isEqualToString:@"false"] || [lower isEqualToString:@"0"] ||
      [lower isEqualToString:@"no"] || [lower isEqualToString:@"off"]) {
    return NO;
  }
  return fallback;
}

static NSArray<NSString*>* RBHinokiOverlayValues(void) {
  return @[ @"off", @"simple", @"detailed" ];
}

// ------------------------------------------------------------------ Choice sub-menu

@interface RBHinokiChoiceMenu : UITableViewController
@property(nonatomic, copy) NSArray<NSString*>* values;
@property(nonatomic, copy) NSArray<NSString*>* titles;
@property(nonatomic, copy) NSString* selected;
@property(nonatomic, copy, nullable) NSString* footer;
@property(nonatomic, copy) void (^chosen)(NSString* value);
@end

@implementation RBHinokiChoiceMenu

- (instancetype)init {
  return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
  self.navigationController.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
  self.tableView.cellLayoutMarginsFollowReadableWidth = YES;
}

- (NSInteger)tableView:(UITableView*)tableView numberOfRowsInSection:(NSInteger)section {
  return (NSInteger)self.values.count;
}

- (UITableViewCell*)tableView:(UITableView*)tableView cellForRowAtIndexPath:(NSIndexPath*)indexPath {
  UITableViewCell* cell = [tableView dequeueReusableCellWithIdentifier:@"choice"];
  if (!cell) {
    cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"choice"];
  }
  const NSUInteger row = (NSUInteger)indexPath.row;
  cell.textLabel.text = self.titles[row];
  cell.accessoryType = [self.values[row] isEqualToString:self.selected]
      ? UITableViewCellAccessoryCheckmark
      : UITableViewCellAccessoryNone;
  return cell;
}

- (NSString*)tableView:(UITableView*)tableView titleForFooterInSection:(NSInteger)section {
  return self.footer;
}

- (void)tableView:(UITableView*)tableView didSelectRowAtIndexPath:(NSIndexPath*)indexPath {
  [tableView deselectRowAtIndexPath:indexPath animated:YES];
  if (indexPath.row < 0 || (NSUInteger)indexPath.row >= self.values.count) return;
  NSString* value = self.values[(NSUInteger)indexPath.row];
  const BOOL changed = ![value isEqualToString:self.selected];
  self.selected = value;
  [tableView reloadData];
  if (changed && self.chosen) self.chosen(value);
  [self.navigationController popViewControllerAnimated:YES];
}

@end

// ------------------------------------------------------------------ Save state slot sub-menu

@interface RBHinokiStateSlotMenu : UITableViewController
@property(nonatomic, copy) NSString* titleId;
@property(nonatomic, copy) NSString* storageRoot;
@property(nonatomic, copy) NSDictionary<NSString*, NSString*>* texts;
@property(nonatomic, assign) BOOL saving;
@property(nonatomic, copy) void (^onPickSlot)(NSInteger slot);
@end

@implementation RBHinokiStateSlotMenu

static const NSInteger kRBHinokiSlotCount = 5;

- (instancetype)init {
  return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
  self.navigationController.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
  self.tableView.cellLayoutMarginsFollowReadableWidth = YES;
}

- (NSString*)slotPath:(NSInteger)slot {
  NSString* root = self.storageRoot ?: @"";
  NSString* tid = self.titleId ?: @"";
  if (!root.length || !tid.length) return @"";
  return [[root stringByAppendingPathComponent:@"savestates"]
      stringByAppendingPathComponent:[tid stringByAppendingPathComponent:
          [NSString stringWithFormat:@"slot-%ld.vss", (long)slot]]];
}

- (NSDate*)slotDate:(NSInteger)slot {
  NSString* path = [self slotPath:slot];
  if (!path.length) return nil;
  NSDictionary* attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
  return attrs ? attrs[NSFileModificationDate] : nil;
}

- (NSInteger)tableView:(UITableView*)tableView numberOfRowsInSection:(NSInteger)section {
  return kRBHinokiSlotCount;
}

- (UITableViewCell*)tableView:(UITableView*)tableView cellForRowAtIndexPath:(NSIndexPath*)indexPath {
  UITableViewCell* cell = [tableView dequeueReusableCellWithIdentifier:@"slot"];
  if (!cell) {
    cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:@"slot"];
  }
  const NSInteger slot = indexPath.row;
  NSString* tpl = RBHinokiText(self.texts, @"slotLabel", @"Slot {n}");
  cell.textLabel.text = [tpl stringByReplacingOccurrencesOfString:@"{n}"
                                                       withString:@(slot + 1).stringValue];
  NSDate* date = [self slotDate:slot];
  if (date) {
    NSDateFormatter* fmt = [[NSDateFormatter alloc] init];
    fmt.dateStyle = NSDateFormatterShortStyle;
    fmt.timeStyle = NSDateFormatterShortStyle;
    cell.detailTextLabel.text = [fmt stringFromDate:date];
    cell.textLabel.textColor = UIColor.labelColor;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.accessoryType = self.saving ? UITableViewCellAccessoryNone : UITableViewCellAccessoryDisclosureIndicator;
  } else {
    cell.detailTextLabel.text = RBHinokiText(self.texts, @"slotEmpty", @"Empty");
    cell.textLabel.textColor = self.saving ? UIColor.labelColor : UIColor.tertiaryLabelColor;
    cell.selectionStyle = self.saving ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
    cell.accessoryType = UITableViewCellAccessoryNone;
  }
  return cell;
}

- (void)tableView:(UITableView*)tableView didSelectRowAtIndexPath:(NSIndexPath*)indexPath {
  [tableView deselectRowAtIndexPath:indexPath animated:YES];
  const NSInteger slot = indexPath.row;
  if (!self.saving && ![self slotDate:slot]) return;
  if (self.onPickSlot) self.onPickSlot(slot);
}

@end

// ------------------------------------------------------------------ Root session menu

typedef NS_ENUM(NSInteger, RBHinokiMenuSection) {
  RBHinokiMenuSectionResume = 0,
  RBHinokiMenuSectionStates,
  RBHinokiMenuSectionDisplay,
  RBHinokiMenuSectionGame,
  RBHinokiMenuSectionQuit,
  RBHinokiMenuSectionCount,
};

typedef NS_ENUM(NSInteger, RBHinokiDisplayRow) {
  RBHinokiDisplayRowOverlay = 0,
  RBHinokiDisplayRowRearTouch,
  RBHinokiDisplayRowShowTouchControls,
  RBHinokiDisplayRowRecording,
  RBHinokiDisplayRowCount,
};

typedef NS_ENUM(NSInteger, RBHinokiGameRow) {
  RBHinokiGameRowRenderer = 0,
  RBHinokiGameRowCpuBackend,
  RBHinokiGameRowResolution,
  RBHinokiGameRowScreenFilter,
  RBHinokiGameRowAnisotropic,
  RBHinokiGameRowVolume,
  RBHinokiGameRowVsync,
  RBHinokiGameRowHighAccuracy,
  RBHinokiGameRowTextureCache,
  RBHinokiGameRowStretch,
  RBHinokiGameRowNgs,
  RBHinokiGameRowPstv,
  RBHinokiGameRowAsyncShaders,
  RBHinokiGameRowCpuOpt,
  RBHinokiGameRowFpsHack,
  RBHinokiGameRowCount,
};

static const NSInteger kRBHinokiRearTouchSwitchTag = 1000;
static const NSInteger kRBHinokiShowTouchSwitchTag = 1001;

@interface RBHinokiSessionMenuController ()
@property(nonatomic, weak) id<RBHinokiSessionMenuHost> host;
@property(nonatomic, copy) NSString* titleId;
@property(nonatomic, copy) NSString* storageRoot;
@property(nonatomic, copy) NSString* locale;
@property(nonatomic, copy) NSDictionary<NSString*, NSString*>* texts;
@property(nonatomic, strong) NSMutableDictionary<NSString*, NSString*>* settings;
@property(nonatomic, copy) NSString* overlayLevel;
@property(nonatomic, assign) BOOL rearTouch;
@property(nonatomic, assign) BOOL showTouchControls;
@property(nonatomic, assign) BOOL closing;
@end

@implementation RBHinokiSessionMenuController

- (instancetype)initWithTitle:(NSString*)title
                      titleId:(NSString*)titleId
                  storageRoot:(NSString*)storageRoot
                       locale:(NSString*)locale
                        texts:(NSDictionary<NSString*, NSString*>*)texts
              currentSettings:(NSDictionary<NSString*, NSString*>*)settings
               currentOverlay:(NSString*)overlay
                    rearTouch:(BOOL)rearTouch
            showTouchControls:(BOOL)showTouchControls
                         host:(id<RBHinokiSessionMenuHost>)host {
  self = [super initWithStyle:UITableViewStyleInsetGrouped];
  if (self) {
    self.title = title.length > 0 ? title : (titleId.length > 0 ? titleId : @"PS Vita");
    _titleId = [titleId copy] ?: @"";
    _storageRoot = [storageRoot copy] ?: @"";
    _locale = [locale copy] ?: @"en";
    _texts = [texts copy] ?: @{};
    _settings = [NSMutableDictionary dictionaryWithDictionary:settings ?: @{}];
    _overlayLevel = [RBHinokiOverlayValues() containsObject:overlay] ? [overlay copy] : @"off";
    _rearTouch = rearTouch;
    _showTouchControls = showTouchControls;
    _host = host;
  }
  return self;
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
  self.navigationController.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
  self.tableView.cellLayoutMarginsFollowReadableWidth = YES;
  self.navigationItem.backButtonTitle = [self t:@"back" fallback:@"Back"];
}

- (NSString*)t:(NSString*)key fallback:(NSString*)fallback {
  return RBHinokiText(self.texts, key, fallback);
}

- (NSString*)setting:(NSString*)key fallback:(NSString*)fallback {
  NSString* v = self.settings[key];
  return v.length > 0 ? v : fallback;
}

- (NSArray<NSString*>*)overlayTitles {
  return @[
    [self t:@"off" fallback:@"Off"],
    [self t:@"simple" fallback:@"Simple"],
    [self t:@"detailed" fallback:@"Detailed"],
  ];
}

- (NSString*)titleOfValue:(NSString*)value
                   values:(NSArray<NSString*>*)values
                   titles:(NSArray<NSString*>*)titles {
  const NSUInteger idx = [values indexOfObject:value];
  return idx == NSNotFound ? value : titles[idx];
}

- (void)closeThen:(void (^)(id<RBHinokiSessionMenuHost> host))action {
  if (self.closing) return;
  self.closing = YES;
  id<RBHinokiSessionMenuHost> host = self.host;
  UIViewController* toDismiss = self.navigationController ?: self;
  [toDismiss dismissViewControllerAnimated:YES completion:^{
    if (host && action) action(host);
  }];
}

- (void)pushChoiceTitled:(NSString*)title
                  values:(NSArray<NSString*>*)values
                  titles:(NSArray<NSString*>*)titles
                selected:(NSString*)selected
                  footer:(NSString*)footer
                  chosen:(void (^)(NSString* value))chosen {
  RBHinokiChoiceMenu* choice = [[RBHinokiChoiceMenu alloc] init];
  choice.title = title;
  choice.values = values;
  choice.titles = titles;
  choice.selected = selected;
  choice.footer = footer;
  choice.chosen = chosen;
  [self.navigationController pushViewController:choice animated:YES];
}

- (void)gameChoiceRow:(RBHinokiGameRow)row
                  key:(NSString**)key
                title:(NSString**)title
               values:(NSArray<NSString*>**)values
               titles:(NSArray<NSString*>**)titles
             fallback:(NSString**)fallback {
  switch (row) {
    case RBHinokiGameRowRenderer:
      *key = @"backend-renderer";
      *title = [self t:@"renderer" fallback:@"Renderer"];
      *values = @[ @"Metal", @"Vulkan" ];
      *titles = @[
        [self t:@"rendererMetalNative" fallback:@"Metal (native)"],
        [self t:@"rendererVulkanMoltenVk" fallback:@"Vulkan (MoltenVK)"],
      ];
      *fallback = @"Metal";
      break;
    case RBHinokiGameRowCpuBackend:
      *key = @"cpu-backend";
      *title = [self t:@"cpuBackend" fallback:@"CPU mode"];
      *values = @[ @"auto", @"jit", @"interpreter" ];
      *titles = @[
        [self t:@"cpuBackendAuto" fallback:@"Auto (JIT / Interpreter fallback)"],
        [self t:@"cpuBackendJit" fallback:@"JIT (LocalDevVPN)"],
        [self t:@"cpuBackendInterpreter" fallback:@"Interpreter (No VPN)"],
      ];
      *fallback = @"auto";
      break;
    case RBHinokiGameRowResolution:
      *key = @"resolution-multiplier";
      *title = [self t:@"resolution" fallback:@"Resolution scale"];
      *values = @[ @"0.5", @"0.75", @"1.0", @"1.5", @"2.0" ];
      *titles = @[ @"0.5×", @"0.75×", @"1×", @"1.5×", @"2×" ];
      *fallback = @"1.0";
      break;
    case RBHinokiGameRowScreenFilter:
      *key = @"screen-filter";
      *title = [self t:@"screenFilter" fallback:@"Screen filter"];
      *values = @[ @"Bilinear", @"Nearest", @"Bicubic", @"FXAA", @"FSR" ];
      *titles = @[ @"Bilinear", @"Nearest", @"Bicubic", @"FXAA", @"FSR" ];
      *fallback = @"Bilinear";
      break;
    case RBHinokiGameRowAnisotropic:
      *key = @"anisotropic-filtering";
      *title = [self t:@"anisotropic" fallback:@"Anisotropic filtering"];
      *values = @[ @"1", @"2", @"4", @"8", @"16" ];
      *titles = @[ @"1×", @"2×", @"4×", @"8×", @"16×" ];
      *fallback = @"1";
      break;
    case RBHinokiGameRowVolume:
      *key = @"audio-volume";
      *title = [self t:@"volume" fallback:@"Audio volume"];
      *values = @[ @"0", @"25", @"50", @"75", @"100" ];
      *titles = @[ @"0%", @"25%", @"50%", @"75%", @"100%" ];
      *fallback = @"100";
      break;
    default:
      *key = nil;
      *title = nil;
      *values = nil;
      *titles = nil;
      *fallback = nil;
      break;
  }
}

- (void)gameBoolRow:(RBHinokiGameRow)row
                key:(NSString**)key
              title:(NSString**)title
        defaultBool:(BOOL*)defaultBool {
  switch (row) {
    case RBHinokiGameRowVsync:
      *key = @"v-sync";
      *title = [self t:@"vsync" fallback:@"V-Sync"];
      *defaultBool = YES;
      break;
    case RBHinokiGameRowHighAccuracy:
      *key = @"high-accuracy";
      *title = [self t:@"highAccuracy" fallback:@"High accuracy"];
      *defaultBool = NO;
      break;
    case RBHinokiGameRowTextureCache:
      *key = @"texture-cache";
      *title = [self t:@"textureCache" fallback:@"Texture cache"];
      *defaultBool = YES;
      break;
    case RBHinokiGameRowStretch:
      *key = @"stretch-display";
      *title = [self t:@"stretch" fallback:@"Stretch display"];
      *defaultBool = NO;
      break;
    case RBHinokiGameRowNgs:
      *key = @"ngs-enable";
      *title = [self t:@"ngs" fallback:@"NGS audio"];
      *defaultBool = YES;
      break;
    case RBHinokiGameRowPstv:
      *key = @"pstv-mode";
      *title = [self t:@"pstv" fallback:@"PS TV mode"];
      *defaultBool = NO;
      break;
    case RBHinokiGameRowAsyncShaders:
      *key = @"async-pipeline-compilation";
      *title = [self t:@"asyncShaders" fallback:@"Async shader compilation"];
      *defaultBool = YES;
      break;
    case RBHinokiGameRowCpuOpt:
      *key = @"cpu-opt";
      *title = [self t:@"cpuOpt" fallback:@"CPU optimisations"];
      *defaultBool = YES;
      break;
    case RBHinokiGameRowFpsHack:
      *key = @"fps-hack";
      *title = [self t:@"fpsHack" fallback:@"FPS hack"];
      *defaultBool = NO;
      break;
    default:
      *key = nil;
      *title = nil;
      *defaultBool = NO;
      break;
  }
}

- (void)switchChanged:(UISwitch*)sender {
  if (sender.tag == kRBHinokiRearTouchSwitchTag) {
    self.rearTouch = sender.isOn;
    [self.host hinokiMenuSetRearTouch:self.rearTouch];
    return;
  }
  if (sender.tag == kRBHinokiShowTouchSwitchTag) {
    self.showTouchControls = sender.isOn;
    [self.host hinokiMenuSetShowTouchControls:self.showTouchControls];
    return;
  }
  NSString* key = nil;
  NSString* title = nil;
  BOOL defaultBool = NO;
  [self gameBoolRow:(RBHinokiGameRow)sender.tag key:&key title:&title defaultBool:&defaultBool];
  if (!key) return;
  NSString* val = sender.isOn ? @"true" : @"false";
  self.settings[key] = val;
  [self.host hinokiMenuSetGameSetting:key value:val];
}

// ------------------------------------------------------------------ Table view data source

- (NSInteger)numberOfSectionsInTableView:(UITableView*)tableView {
  return RBHinokiMenuSectionCount;
}

- (NSInteger)tableView:(UITableView*)tableView numberOfRowsInSection:(NSInteger)section {
  switch (section) {
    case RBHinokiMenuSectionResume: return 1;
    case RBHinokiMenuSectionStates: return 2;
    case RBHinokiMenuSectionDisplay: return RBHinokiDisplayRowCount;
    case RBHinokiMenuSectionGame: return RBHinokiGameRowCount;
    case RBHinokiMenuSectionQuit: return 1;
    default: return 0;
  }
}

- (NSString*)tableView:(UITableView*)tableView titleForHeaderInSection:(NSInteger)section {
  switch (section) {
    case RBHinokiMenuSectionStates: return [self t:@"saveStates" fallback:@"Save States"];
    case RBHinokiMenuSectionDisplay: return [self t:@"displaySection" fallback:@"Display & Tools"];
    case RBHinokiMenuSectionGame: return [self t:@"gameScope" fallback:@"This game"];
    default: return nil;
  }
}

- (NSString*)tableView:(UITableView*)tableView titleForFooterInSection:(NSInteger)section {
  switch (section) {
    case RBHinokiMenuSectionDisplay:
      return [self t:@"appliesNow" fallback:@"Applies immediately."];
    case RBHinokiMenuSectionGame:
      return [self t:@"appliesNextLaunch" fallback:@"Changes apply the next time a game starts."];
    default:
      return nil;
  }
}

- (UITableViewCell*)tableView:(UITableView*)tableView cellForRowAtIndexPath:(NSIndexPath*)indexPath {
  UITableViewCell* cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
  cell.accessoryType = UITableViewCellAccessoryNone;
  cell.accessoryView = nil;
  cell.selectionStyle = UITableViewCellSelectionStyleDefault;

  switch (indexPath.section) {
    case RBHinokiMenuSectionResume: {
      cell.textLabel.text = [self t:@"resume" fallback:@"Resume"];
      cell.textLabel.textColor = self.view.tintColor;
      cell.textLabel.font = [UIFont boldSystemFontOfSize:UIFont.labelFontSize];
      break;
    }
    case RBHinokiMenuSectionStates: {
      if (indexPath.row == 0) {
        cell.textLabel.text = [self t:@"saveStateMenu" fallback:@"Save State"];
      } else {
        cell.textLabel.text = [self t:@"loadStateMenu" fallback:@"Load State"];
      }
      cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
      break;
    }
    case RBHinokiMenuSectionDisplay: {
      if (indexPath.row == RBHinokiDisplayRowOverlay) {
        cell.textLabel.text = [self t:@"overlay" fallback:@"Performance overlay"];
        cell.detailTextLabel.text = [self titleOfValue:self.overlayLevel
                                                values:RBHinokiOverlayValues()
                                                titles:[self overlayTitles]];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
      } else if (indexPath.row == RBHinokiDisplayRowRearTouch) {
        cell.textLabel.text = [self t:@"rearTouch" fallback:@"Rear Touchpad"];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        UISwitch* toggle = [[UISwitch alloc] init];
        toggle.tag = kRBHinokiRearTouchSwitchTag;
        toggle.on = self.rearTouch;
        [toggle addTarget:self action:@selector(switchChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
      } else if (indexPath.row == RBHinokiDisplayRowShowTouchControls) {
        cell.textLabel.text = [self t:@"showTouchControls" fallback:@"Show touch controls"];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        UISwitch* toggle = [[UISwitch alloc] init];
        toggle.tag = kRBHinokiShowTouchSwitchTag;
        toggle.on = self.showTouchControls;
        [toggle addTarget:self action:@selector(switchChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
      } else {
        cell.textLabel.text = RBRecordingMenuTitle(self.locale);
        cell.detailTextLabel.text = RBRecordingMenuSummary(self.locale);
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.accessibilityIdentifier = @"hinoki.menu.recording";
      }
      break;
    }
    case RBHinokiMenuSectionGame: {
      const RBHinokiGameRow row = (RBHinokiGameRow)indexPath.row;
      NSString* key = nil;
      NSString* title = nil;
      NSArray<NSString*>* values = nil;
      NSArray<NSString*>* titles = nil;
      NSString* fallback = nil;
      [self gameChoiceRow:row key:&key title:&title values:&values titles:&titles fallback:&fallback];
      if (key) {
        cell.textLabel.text = title;
        cell.detailTextLabel.text = [self titleOfValue:[self setting:key fallback:fallback]
                                                values:values
                                                titles:titles];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
      } else {
        BOOL defaultBool = NO;
        [self gameBoolRow:row key:&key title:&title defaultBool:&defaultBool];
        cell.textLabel.text = title;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        UISwitch* toggle = [[UISwitch alloc] init];
        toggle.tag = indexPath.row;
        toggle.on = RBHinokiParseBool(self.settings[key], defaultBool);
        [toggle addTarget:self action:@selector(switchChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
      }
      break;
    }
    case RBHinokiMenuSectionQuit: {
      cell.textLabel.text = [self t:@"quit" fallback:@"Quit game"];
      cell.textLabel.textColor = UIColor.systemRedColor;
      cell.textLabel.font = [UIFont boldSystemFontOfSize:UIFont.labelFontSize];
      break;
    }
    default:
      break;
  }
  return cell;
}

// ------------------------------------------------------------------ Table view delegate

- (void)tableView:(UITableView*)tableView didSelectRowAtIndexPath:(NSIndexPath*)indexPath {
  [tableView deselectRowAtIndexPath:indexPath animated:YES];
  switch (indexPath.section) {
    case RBHinokiMenuSectionResume: {
      [self closeThen:^(id<RBHinokiSessionMenuHost> host) { [host hinokiMenuResume]; }];
      break;
    }
    case RBHinokiMenuSectionStates: {
      const BOOL saving = (indexPath.row == 0);
      RBHinokiStateSlotMenu* slots = [[RBHinokiStateSlotMenu alloc] init];
      slots.title = saving
          ? [self t:@"saveStateMenu" fallback:@"Save State"]
          : [self t:@"loadStateMenu" fallback:@"Load State"];
      slots.titleId = self.titleId;
      slots.storageRoot = self.storageRoot;
      slots.texts = self.texts;
      slots.saving = saving;
      __weak RBHinokiSessionMenuController* weakSelf = self;
      slots.onPickSlot = ^(NSInteger slot) {
        [weakSelf closeThen:^(id<RBHinokiSessionMenuHost> host) {
          if (saving) [host hinokiMenuSaveStateSlot:slot];
          else [host hinokiMenuLoadStateSlot:slot];
        }];
      };
      [self.navigationController pushViewController:slots animated:YES];
      break;
    }
    case RBHinokiMenuSectionDisplay: {
      if (indexPath.row == RBHinokiDisplayRowOverlay) {
        __weak RBHinokiSessionMenuController* weakSelf = self;
        [self pushChoiceTitled:[self t:@"overlay" fallback:@"Performance overlay"]
                        values:RBHinokiOverlayValues()
                        titles:[self overlayTitles]
                      selected:self.overlayLevel
                        footer:[self t:@"appliesNow" fallback:@"Applies immediately."]
                        chosen:^(NSString* value) {
          RBHinokiSessionMenuController* strongSelf = weakSelf;
          if (!strongSelf) return;
          strongSelf.overlayLevel = value;
          [strongSelf.tableView reloadData];
          [strongSelf.host hinokiMenuSetOverlayLevel:value];
        }];
      } else if (indexPath.row == RBHinokiDisplayRowRecording) {
        __weak RBHinokiSessionMenuController* weakSelf = self;
        UIViewController* vc = [RBRecordingMenuViewController
            controllerForEngine:@"PSVita"
                         locale:self.locale
               onCloseAndResume:^{
                 [weakSelf closeThen:^(id<RBHinokiSessionMenuHost> host) {
                   [host hinokiMenuResume];
                 }];
               }];
        [self.navigationController pushViewController:vc animated:YES];
      }
      break;
    }
    case RBHinokiMenuSectionGame: {
      const RBHinokiGameRow row = (RBHinokiGameRow)indexPath.row;
      NSString* key = nil;
      NSString* title = nil;
      NSArray<NSString*>* values = nil;
      NSArray<NSString*>* titles = nil;
      NSString* fallback = nil;
      [self gameChoiceRow:row key:&key title:&title values:&values titles:&titles fallback:&fallback];
      if (!key) break;
      __weak RBHinokiSessionMenuController* weakSelf = self;
      [self pushChoiceTitled:title
                      values:values
                      titles:titles
                    selected:[self setting:key fallback:fallback]
                      footer:[self t:@"appliesNextLaunch" fallback:@"Changes apply the next time a game starts."]
                      chosen:^(NSString* value) {
        RBHinokiSessionMenuController* strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.settings[key] = value;
        [strongSelf.tableView reloadData];
        [strongSelf.host hinokiMenuSetGameSetting:key value:value];
      }];
      break;
    }
    case RBHinokiMenuSectionQuit: {
      [self closeThen:^(id<RBHinokiSessionMenuHost> host) { [host hinokiMenuQuit]; }];
      break;
    }
    default:
      break;
  }
}

// Swipe-down dismissal resumes emulation cleanly just like tapping Resume.
- (void)presentationControllerDidDismiss:(UIPresentationController*)presentationController {
  if (self.closing) return;
  self.closing = YES;
  [self.host hinokiMenuResume];
}

@end
