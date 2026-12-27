#import <neo_cheat_catalog/NeoUnifiedCheatList.h>
#import "Rpcs3SessionMenu.h"
#import <rewind_translation/RewindTranslation.h>
#import "RPCS3InGameLocalization.h"
#import "RPCS3UnifiedCheatLabels.h"
#import "RPCS3UnifiedCheats.h"
#import <neo_cheat_catalog/NeoUnifiedCheatBrowser.h>
#import <neo_touch_layout/NeoTouchLayoutStrings.h>
#import <retro_achievements_session/RBRASession.h>

typedef NS_ENUM(NSInteger, RPCS3MenuPage) {
  RPCS3MenuRoot,
  RPCS3MenuGraphics,
  RPCS3MenuSystem,
  RPCS3MenuControls,
  RPCS3MenuCheats,
  RPCS3MenuChoices,
  RPCS3MenuSaveStates,
  RPCS3MenuLoadStates,
  // Build 484: editor and "hide with a controller" (texts: NeoTouchLayoutStrings).
  RPCS3MenuTouchControls,
  // REWINDBOX_GRAPHICS_TESTS_612: per-game accuracy tests, one restart per choice.
  RPCS3MenuAccuracy,
};

// REWINDBOX_GRAPHICS_TESTS_612: the levers of the accuracy test page. Values are
// the Core's spellings; the bridge accepts only these (RPCS3TestSettingValues).
static NSArray<NSDictionary*>* RPCS3AccuracyLevers(void) {
  static NSArray<NSDictionary*>* levers;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    NSArray* onOff = @[@"false", @"true"];
    // Yes/No, not Enabled/Disabled: a "Disable …" row would otherwise read as a double negative.
    NSArray* onOffLabels = @[@"testNo", @"testYes"];
    levers = @[
      @{@"key": @"gpu.zcull_accuracy", @"title": @"testZcull",
        @"values": @[@"Precise", @"Approximate", @"Relaxed"],
        @"labels": @[@"zcullPrecise", @"zcullApproximate", @"zcullRelaxed"]},
      @{@"key": @"debug.disable_occlusion", @"title": @"testOcclusionOff", @"field": @"zcull_queries_off",
        @"values": onOff, @"labels": onOffLabels},
      @{@"key": @"debug.emulate_depth_compare", @"title": @"testDepthCompare", @"field": @"depth_compare",
        @"values": onOff, @"labels": onOffLabels},
      @{@"key": @"advanced.disable_msl_fast_math", @"title": @"testFastMathOff", @"field": @"msl_fast_math_off",
        @"values": onOff, @"labels": onOffLabels},
      @{@"key": @"debug.disable_vertex_cache", @"title": @"testVertexCacheOff", @"field": @"vertex_cache_off",
        @"values": onOff, @"labels": onOffLabels},
      @{@"key": @"gpu.shader_precision", @"title": @"testShaderPrecision",
        @"values": @[@"Low", @"High", @"Ultra"],
        @"labels": @[@"precisionLow", @"precisionHigh", @"precisionUltra"]},
      @{@"key": @"experimental.position_invariance", @"title": @"testInvariance", @"field": @"invariance",
        @"values": @[@"Enabled", @"Disabled"], @"labels": @[@"enabled", @"disabled"]},
      @{@"key": @"experimental.moltenvk_async_submits", @"title": @"testMvkAsync", @"field": @"mvk_async",
        @"values": @[@"Enabled", @"Disabled"], @"labels": @[@"enabled", @"disabled"]},
      // REWINDBOX_GPU_TIMING_621: Disabled measures the cost of the GPU timestamp probe.
      @{@"key": @"experimental.gpu_timing", @"title": @"testGpuTiming", @"field": @"gpu_timing",
        @"values": @[@"Enabled", @"Disabled"], @"labels": @[@"enabled", @"disabled"]},
      // REWINDBOX_ZCULL_DEMAND_BO2_621: occlusion reports written when the game reads them
      // (Automatic: Assassin's Creed and Black Ops II) against the upstream GPU waits.
      @{@"key": @"experimental.zcull_on_demand", @"title": @"testZcullOnDemand", @"field": @"zcull_demand",
        @"values": @[@"Enabled", @"Disabled"], @"labels": @[@"enabled", @"disabled"]},
      // Core 627: per-game A/B tests of the optimizations. CONFIG_LAYERS part=rsx levers627= holds
      // their resolved state, one digit per lever, in this order (the journal: Resolved title policy 627).
      @{@"key": @"experimental.zcull_wait_guard", @"title": @"testZcullWaitGuard", @"field": @"levers627", @"bit": @0,
        @"values": @[@"Enabled", @"Disabled"], @"labels": @[@"enabled", @"disabled"]},
      @{@"key": @"experimental.zcull_cond_no_wait", @"title": @"testZcullCondNoWait", @"field": @"levers627", @"bit": @1,
        @"values": @[@"Enabled", @"Disabled"], @"labels": @[@"enabled", @"disabled"]},
      @{@"key": @"experimental.zcull_conservative_reports", @"title": @"testZcullConservative", @"field": @"levers627", @"bit": @2,
        @"values": @[@"Enabled", @"Disabled"], @"labels": @[@"enabled", @"disabled"]},
      @{@"key": @"experimental.spu_noop_spin_wait", @"title": @"testSpuNoopSpinWait", @"field": @"levers627", @"bit": @3,
        @"values": @[@"Enabled", @"Disabled"], @"labels": @[@"enabled", @"disabled"]},
      @{@"key": @"experimental.spu_qos_below_rsx", @"title": @"testSpuQos", @"field": @"levers627", @"bit": @4,
        @"values": @[@"Enabled", @"Disabled"], @"labels": @[@"enabled", @"disabled"]},
      @{@"key": @"experimental.fifo_nop_fast_path", @"title": @"testFifoNopFast", @"field": @"levers627", @"bit": @5,
        @"values": @[@"Enabled", @"Disabled"], @"labels": @[@"enabled", @"disabled"]},
      @{@"key": @"experimental.light_measurement", @"title": @"testLightMeasurement", @"field": @"levers627", @"bit": @6,
        @"values": @[@"Enabled", @"Disabled"], @"labels": @[@"enabled", @"disabled"]},
      // Core 630: the eighth digit of levers627=.
      @{@"key": @"experimental.zcull_async_reads", @"title": @"testZcullAsyncReads", @"field": @"levers627", @"bit": @7,
        @"values": @[@"Enabled", @"Disabled"], @"labels": @[@"enabled", @"disabled"]},
      // Core 634: digits 9 to 13 of levers627=.
      @{@"key": @"experimental.fast_jit_load", @"title": @"testFastJitLoad", @"field": @"levers627", @"bit": @8,
        @"values": @[@"Enabled", @"Disabled"], @"labels": @[@"enabled", @"disabled"]},
      @{@"key": @"experimental.jit_object_release", @"title": @"testJitObjectRelease", @"field": @"levers627", @"bit": @9,
        @"values": @[@"Enabled", @"Disabled"], @"labels": @[@"enabled", @"disabled"]},
      @{@"key": @"experimental.spirv_disk_cache", @"title": @"testSpirvDiskCache", @"field": @"levers627", @"bit": @10,
        @"values": @[@"Enabled", @"Disabled"], @"labels": @[@"enabled", @"disabled"]},
      @{@"key": @"experimental.hardware_crypto", @"title": @"testHardwareCrypto", @"field": @"levers627", @"bit": @11,
        @"values": @[@"Enabled", @"Disabled"], @"labels": @[@"enabled", @"disabled"]},
      @{@"key": @"experimental.spu_object_prefetch", @"title": @"testSpuObjectPrefetch", @"field": @"levers627", @"bit": @12,
        @"values": @[@"Enabled", @"Disabled"], @"labels": @[@"enabled", @"disabled"]},
      // Core 660: digits 14 to 16 of levers627=.
      @{@"key": @"experimental.spu_direct_object_hits", @"title": @"testSpuDirectObjectHits", @"field": @"levers627", @"bit": @13,
        @"values": @[@"Enabled", @"Disabled"], @"labels": @[@"enabled", @"disabled"]},
      @{@"key": @"experimental.texture_lookup_memo", @"title": @"testTextureLookupMemo", @"field": @"levers627", @"bit": @14,
        @"values": @[@"Enabled", @"Disabled"], @"labels": @[@"enabled", @"disabled"]},
      @{@"key": @"experimental.zcull_depth_guard", @"title": @"testZcullDepthGuard", @"field": @"levers627", @"bit": @15,
        @"values": @[@"Enabled", @"Disabled"], @"labels": @[@"enabled", @"disabled"]},
      // Core 664: digit 17 of levers627=.
      @{@"key": @"experimental.ppu_grace", @"title": @"testPpuGrace", @"field": @"levers627", @"bit": @16,
        @"values": @[@"Enabled", @"Disabled"], @"labels": @[@"enabled", @"disabled"]},
      // Core 912: digits 19 to 21 of levers627=. A/B of the PUT horizon (Automatic: God of War III) and two bounded
      // captures that start when the in-game menu is closed (off unless enabled).
      @{@"key": @"experimental.put_epoch_horizon", @"title": @"testPutEpochHorizon", @"field": @"levers627", @"bit": @18,
        @"values": @[@"Enabled", @"Disabled"], @"labels": @[@"enabled", @"disabled"]},
      @{@"key": @"experimental.heavy_putllc_trace", @"title": @"testHeavyPutllcTrace", @"field": @"levers627", @"bit": @19,
        @"values": @[@"Enabled", @"Disabled"], @"labels": @[@"enabled", @"disabled"]},
      @{@"key": @"experimental.ppu_region_profile", @"title": @"testPpuRegionProfile", @"field": @"levers627", @"bit": @20,
        @"values": @[@"Enabled", @"Disabled"], @"labels": @[@"enabled", @"disabled"]},
    ];
  });
  return levers;
}

static void RPCS3MenuOnMain(dispatch_block_t block) {
  if (NSThread.isMainThread) block();
  else dispatch_async(dispatch_get_main_queue(), block);
}

@interface Rpcs3SessionMenu ()
@property(nonatomic, assign) RPCS3MenuPage page;
@property(nonatomic, copy) NSArray<NSDictionary*>* choices;
@property(nonatomic, copy) NSString* choiceCommand;
@property(nonatomic, copy) NSDictionary<NSString*, id>* stateSnapshot;
@property(nonatomic, copy) NSDictionary* cheatSnapshot;
@property(nonatomic, assign) BOOL loading;
@property(nonatomic, assign) BOOL suppressNextStateReload;
@property(nonatomic, weak) Rpcs3SessionMenu* returnPage;
@property(nonatomic, copy) NSString* statusMessage;
@property(nonatomic, copy) NSDictionary<NSString*, NSString*>* accuracyState;
@end

@implementation Rpcs3SessionMenu

- (instancetype)init {
  return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (NSString*)text:(NSString*)key {
  return RPCS3UnifiedCheatText(key,self.localeIdentifier) ?: RPCS3LocalizedString(key, self.localeIdentifier ?: @"en");
}

- (UINavigationBarAppearance*)modernNavigationAppearance {
  UINavigationBarAppearance* appearance = [UINavigationBarAppearance new];
  [appearance configureWithTransparentBackground];
  appearance.backgroundEffect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterial];
  appearance.shadowColor = [UIColor.separatorColor colorWithAlphaComponent:0.25];
  appearance.titleTextAttributes = @{
    NSForegroundColorAttributeName: UIColor.labelColor,
    NSFontAttributeName: [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold],
  };
  return appearance;
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
  self.tableView.backgroundColor = UIColor.clearColor;
  self.tableView.separatorStyle = UITableViewCellSeparatorStyleSingleLine;
  self.tableView.separatorColor = [UIColor.separatorColor colorWithAlphaComponent:0.35];
  self.tableView.sectionHeaderTopPadding = 12;
  self.tableView.rowHeight = UITableViewAutomaticDimension;
  self.tableView.estimatedRowHeight = 56;
  self.navigationController.navigationBar.prefersLargeTitles = NO;
  self.navigationController.navigationBar.tintColor = UIColor.systemIndigoColor;
  self.navigationController.navigationBar.standardAppearance = [self modernNavigationAppearance];
  self.navigationController.navigationBar.scrollEdgeAppearance =
      self.navigationController.navigationBar.standardAppearance;
  self.navigationItem.backButtonTitle = [self text:@"back"];
  if (self.page == RPCS3MenuRoot)
    self.title = self.gameTitle.length ? self.gameTitle : @"RPCS3";
  self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
      initWithTitle:[self text:@"resumeGame"]
              style:UIBarButtonItemStyleDone
             target:self
             action:@selector(resumePressed)];
}

- (void)viewDidDisappear:(BOOL)animated {
  [super viewDidDisappear:animated];
  // REWINDBOX_INCIDENT_REPORT_621: the whole menu went away, from whichever page
  // was visible (a pushed or popped page alone does not count). Idempotent.
  if (self.menuDismissed && (self.isBeingDismissed || self.navigationController.isBeingDismissed)) {
    self.menuDismissed();
  }
}

- (void)viewWillAppear:(BOOL)animated {
  [super viewWillAppear:animated];
  if (self.page == RPCS3MenuCheats) [self reloadCheats];
  if (self.page == RPCS3MenuAccuracy || self.page == RPCS3MenuGraphics || self.page == RPCS3MenuChoices) {
    // REWINDBOX_MENU_RESOLUTION_729: the graphics page and the resolution list show the last boot's value.
    self.accuracyState = self.readAccuracy ? self.readAccuracy() : nil;
    [self.tableView reloadData];
  }
  if (self.page == RPCS3MenuSaveStates || self.page == RPCS3MenuLoadStates) {
    // UIAlertController dismissal can make this page appear again before its
    // action handler runs. A refresh would set `loading` and make the confirmed
    // overwrite silently return from operateState(). Suppress exactly that
    // modal-dismiss refresh; operateState reloads the slots after completion.
    if (self.suppressNextStateReload) {
      self.suppressNextStateReload = NO;
    } else {
      [self reloadStates];
    }
  }
}

- (NSArray<NSString*>*)rootKeys {
  NSMutableArray<NSString*>* keys = [NSMutableArray arrayWithArray:@[
    @"graphicsMenu", @"systemMenu", @"controlsMenu", @"touchControls", @"cheatsMenu",
  ]];
  if (self.makeTranslationSettings) [keys addObject:@"translationMenu"];
  [keys addObject:@"recordingMenu"];
  if (self.makeAchievementsList) [keys addObject:@"achievementsMenu"];
  [keys addObjectsFromArray:@[@"createState", @"loadState"]];
  // REWINDBOX_INCIDENT_REPORT_621: "Report a problem" before resume and quit.
  if (self.shareReport) [keys addObject:@"reportProblem"];
  [keys addObjectsFromArray:@[@"resumeGame", @"quitGame"]];
  return keys;
}

- (NSString*)touchText:(NSString*)key {
  return NeoTouchLayoutText(key, self.localeIdentifier);
}

- (Rpcs3SessionMenu*)child:(RPCS3MenuPage)page title:(NSString*)title {
  Rpcs3SessionMenu* child = [Rpcs3SessionMenu new];
  child.page = page;
  child.title = title;
  child.localeIdentifier = self.localeIdentifier;
  child.gameTitle = self.gameTitle;
  child.performanceVisible = self.performanceVisible;
  child.touchControlsVisible = self.touchControlsVisible;
  child.touchHideWithController = self.touchHideWithController;
  child.languageChoices = self.languageChoices;
  child.performCommand = self.performCommand;
  child.readStates = self.readStates;
  child.readCheats = self.readCheats;
  child.importCheats = self.importCheats;
  child.setCheat = self.setCheat;
  child.performStateOperation = self.performStateOperation;
  child.resumeGame = self.resumeGame;
  child.quitGame = self.quitGame;
  child.readAccuracy = self.readAccuracy;
  child.shareReport = self.shareReport;
  child.menuDismissed = self.menuDismissed;
  child.makeTranslationSettings = self.makeTranslationSettings;
  child.readTranslationSummary = self.readTranslationSummary;
  child.achievementsTitle = self.achievementsTitle;
  child.makeAchievementsList = self.makeAchievementsList;
  child.readAchievementsSummary = self.readAchievementsSummary;
  child.returnPage = self;
  return child;
}

- (void)resumePressed {
  if (self.loading || !self.resumeGame) return;
  self.resumeGame();
}

- (void)showMessage:(NSString*)message {
  if (!message.length) return;
  self.statusMessage = message;
  self.navigationItem.prompt = message;
  UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, message);
}

- (void)reloadStates {
  if (self.loading || !self.readStates) return;
  self.loading = YES;
  __weak Rpcs3SessionMenu* weakSelf = self;
  self.readStates(^(NSDictionary<NSString*, id>* state) {
    RPCS3MenuOnMain(^{
      Rpcs3SessionMenu* menu = weakSelf;
      if (!menu) return;
      menu.loading = NO;
      menu.stateSnapshot = state ?: @{};
      [menu.tableView reloadData];
      if (!state) [menu showMessage:[menu text:@"stateFailed"]];
    });
  });
}

- (void)reloadCheats {
  if (self.loading || !self.readCheats) return;
  self.loading=YES;
  __weak Rpcs3SessionMenu* weakSelf=self;
  self.readCheats(^(NSDictionary* snapshot) { RPCS3MenuOnMain(^{
    Rpcs3SessionMenu* menu=weakSelf; if (!menu) return;
    menu.loading=NO; menu.cheatSnapshot=snapshot ?: @{}; [menu.tableView reloadData];
  }); });
}
- (NSDictionary*)directCheatState:(NSDictionary*)raw {
  NSMutableArray* items=[NSMutableArray array];
  for(NSDictionary* entry in raw[@"items"]){NSMutableDictionary* item=[entry mutableCopy];item[@"key"]=entry[@"id"];[items addObject:item];}
  NSString* serial=raw[@"serial"] ?: @"",*version=raw[@"revision"] ?: @"";
  NSMutableArray* identities=[NSMutableArray arrayWithObject:@{@"type":@"serial",@"value":serial,@"scheme":@"ps3-title-id"}];
  NSString* ppu=raw[@"ppuHash"];if([ppu hasPrefix:@"PPU-"] && ppu.length==44)[identities addObject:@{@"type":@"ppu_hash",@"value":[ppu substringFromIndex:4],@"scheme":@"rpcs3-ppu-hash"}];
  return @{@"identity":@{@"system":@"ps3",@"title":self.gameTitle ?: @"",@"revision":version,@"regions":@[],@"languages":@[],
      @"identities":identities},@"items":items,
      @"available":@([raw[@"available"] boolValue] && ![raw[@"conflict"] boolValue]),
      // NEOSTATION_RPCS3_RETROACHIEVEMENTS_V1: the shared list keeps toggles off.
      @"hardcore":@([raw[@"hardcore"] boolValue]),
      @"help":[raw[@"hardcore"] boolValue] ? RBRALocalizedText(@"hardcoreBlocked", self.localeIdentifier ?: @"en")
          : [self text:[raw[@"conflict"] boolValue] ? @"cheatConflict" : (![raw[@"available"] boolValue] ? @"cheatFailed" : @"cheatNextBoot")]};
}
- (UIViewController*)directCheats {
  NeoUnifiedCheatList* list=[NeoUnifiedCheatList new];list.locale=self.localeIdentifier;list.engine=@"rpcs3";
  NSString* locale=list.locale;
  __weak Rpcs3SessionMenu* weakSelf=self;
  list.readState=^(void (^done)(NSDictionary*)){weakSelf.readCheats(^(NSDictionary* state){done([weakSelf directCheatState:state]);});};
  list.accepts=^BOOL(NSDictionary* program){return [RPCS3UnifiedCheats acceptsProgram:program];};
  list.install=^(NSDictionary* game,NSArray* programs,void (^done)(NSDictionary*,NSError*)) {
    Rpcs3SessionMenu* menu=weakSelf;if(!menu){done(nil,[NSError errorWithDomain:@"NeoStation.Cheats" code:1 userInfo:nil]);return;}
    menu.importCheats(game,programs,^(BOOL ok){
      if(!ok){done(nil,[NSError errorWithDomain:@"NeoStation.Cheats" code:1 userInfo:nil]);return;}
      menu.readCheats(^(NSDictionary* after){
        NSDictionary* found=nil;
        for(NSDictionary* item in [menu directCheatState:after][@"items"])
          for(NSDictionary* source in item[@"sources"])if([source[@"id"] isEqual:programs.lastObject[@"id"]]){found=item;break;}
        done(found,found?nil:[NSError errorWithDomain:@"NeoStation.Cheats" code:1 userInfo:nil]);
      });
    });
  };
  list.setEnabled=^(NSDictionary* item,BOOL enabled,void (^done)(BOOL)){weakSelf.setCheat(item[@"key"],enabled,done);};
  __weak NeoUnifiedCheatList* weakList=list;
  list.importAction=^(UIViewController* presenter){[weakList openRPCS3Import];};
  return list;
}

- (void)openUnifiedCheats {
  NSString* serial=self.cheatSnapshot[@"serial"] ?: @"",*version=self.cheatSnapshot[@"revision"] ?: @"";
  if ([self.cheatSnapshot[@"conflict"] boolValue]) { [self showMessage:[self text:@"cheatConflict"]]; return; }
  if (![self.cheatSnapshot[@"available"] boolValue] || !serial.length || !version.length || !self.importCheats) {
    [self showMessage:[self text:@"cheatFailed"]]; return;
  }
  NSDictionary* identity=@{@"system":@"ps3",@"title":self.gameTitle ?: @"",@"revision":version,
      @"regions":@[],@"languages":@[],@"identities":@[@{@"type":@"serial",@"value":serial,@"scheme":@"ps3-title-id"}]};
  __weak Rpcs3SessionMenu* weakSelf=self;
  NSString* locale=self.localeIdentifier ?: @"en";
  [NeoUnifiedCheatBrowser presentFrom:self identity:identity engine:@"rpcs3" locale:locale
      accepts:^BOOL(NSDictionary* program) { return [RPCS3UnifiedCheats acceptsProgram:program]; }
      importHandler:^(NSDictionary* game,NSArray* programs,void (^finished)(NSError*)) {
    Rpcs3SessionMenu* menu=weakSelf;
    if (!menu || !menu.importCheats) {
      finished([NSError errorWithDomain:@"NeoStation.UnifiedCheats.RPCS3" code:1 userInfo:@{NSLocalizedDescriptionKey:RPCS3UnifiedCheatText(@"cheatFailed",locale)}]); return;
    }
    menu.importCheats(game,programs,^(BOOL success) {
      finished(success ? nil : [NSError errorWithDomain:@"NeoStation.UnifiedCheats.RPCS3" code:1 userInfo:@{NSLocalizedDescriptionKey:RPCS3UnifiedCheatText(@"cheatFailed",locale)}]);
      RPCS3MenuOnMain(^{ [weakSelf reloadCheats]; });
    });
  }];
}

// REWINDBOX_MENU_RESOLUTION_729: the resolution scale (percent, digits only) of
// the title's last boot, from its CONFIG_LAYERS line; nil when unknown.
- (BOOL)metalRendererEnabled {
  NSString* digits = self.accuracyState[@"levers627"];
  if (![digits isKindOfClass:NSString.class] || digits.length <= 17) return NO;
  const NSInteger digit = [digits characterAtIndex:17] - '0';
  return digit >= 0 && digit <= 9 && (digit & 1) != 0;
}

- (nullable NSString*)appliedResolution {
  NSString* value = self.accuracyState[@"rsx_res"];
  if (![value isKindOfClass:NSString.class] || !value.length || value.length > 3) return nil;
  NSCharacterSet* digits = NSCharacterSet.decimalDigitCharacterSet;
  return [value rangeOfCharacterFromSet:digits.invertedSet].location == NSNotFound ? value : nil;
}

- (void)pushChoiceWithTitle:(NSString*)title
                    command:(NSString*)command
                     values:(NSArray*)values
                     titles:(NSArray<NSString*>*)titles {
  Rpcs3SessionMenu* child = [self child:RPCS3MenuChoices title:title];
  child.choiceCommand = command;
  NSMutableArray* items = [NSMutableArray arrayWithCapacity:MIN(values.count, titles.count)];
  for (NSUInteger i = 0; i < values.count && i < titles.count; ++i)
    [items addObject:@{@"value": values[i], @"title": titles[i]}];
  child.choices = items;
  [self.navigationController pushViewController:child animated:YES];
}

- (NSInteger)tableView:(UITableView*)tableView numberOfRowsInSection:(NSInteger)section {
  switch (self.page) {
    case RPCS3MenuRoot: return self.rootKeys.count;
    case RPCS3MenuGraphics: return 5;
    case RPCS3MenuAccuracy: return RPCS3AccuracyLevers().count + 1;
    case RPCS3MenuSystem: return 1;
    case RPCS3MenuControls: return 1;
    case RPCS3MenuTouchControls: return 2;
    case RPCS3MenuCheats: return 1 + [self.cheatSnapshot[@"items"] count];
    case RPCS3MenuChoices: return self.choices.count;
    case RPCS3MenuSaveStates:
    case RPCS3MenuLoadStates:
      return [self.stateSnapshot[@"slots"] isKindOfClass:NSArray.class]
          ? [self.stateSnapshot[@"slots"] count] : 0;
  }
}

- (NSString*)tableView:(UITableView*)tableView titleForFooterInSection:(NSInteger)section {
  if (self.page == RPCS3MenuGraphics) return [self text:@"graphicsHelp"];
  if (self.page == RPCS3MenuAccuracy) return [self text:[self accuracyLegacy] ? @"accuracyLegacyHelp" : @"accuracyHelp"];
  if (self.page == RPCS3MenuSystem) return [self text:@"systemHelp"];
  if (self.page == RPCS3MenuControls) return [self text:@"controlsHelp"];
  if (self.page == RPCS3MenuTouchControls) return [self touchText:@"hideWithControllerHelp"];
  if (self.page == RPCS3MenuCheats)
    return [self text:[self.cheatSnapshot[@"conflict"] boolValue] ? @"cheatConflict" :
        [self.cheatSnapshot[@"preparationFailed"] boolValue] ? @"cheatFailed" : @"cheatNextBoot"];
  if (self.page == RPCS3MenuSaveStates || self.page == RPCS3MenuLoadStates)
    return self.statusMessage;
  return nil;
}

// REWINDBOX_GRAPHICS_TESTS_612: "<effective value> · <profile|test>" from the
// last boot's CONFIG_LAYERS part=rsx line.
- (NSString*)accuracyDetail:(NSDictionary*)lever {
  NSDictionary<NSString*, NSString*>* state = self.accuracyState;
  // REWINDBOX_MENU_RESOLUTION_729: the snapshot also carries the settings line; the levers read the RSX line only.
  if (!state.count || ![state[@"part"] isEqual:@"rsx"]) return [self text:@"testUnknown"];
  NSString* key = lever[@"key"];
  NSString* label = nil;
  BOOL explicitValue = NO;
  if ([key isEqual:@"gpu.zcull_accuracy"]) {
    label = [state[@"relaxed_zcull"] isEqual:@"true"] ? @"zcullRelaxed"
        : ([state[@"precise_zpass"] isEqual:@"true"] ? @"zcullPrecise" : @"zcullApproximate");
  } else if ([key isEqual:@"gpu.shader_precision"]) {
    NSString* precision = state[@"shader_precision"];
    label = @{@"Low": @"precisionLow", @"High": @"precisionHigh", @"Ultra": @"precisionUltra"}[precision ?: @""];
    if (!label) return precision.length ? precision : [self text:@"testUnknown"];
  } else if (lever[@"bit"]) {
    // Core 627: one digit of levers627= per lever: 1 when it is on, plus 2 for an explicit value.
    NSString* digits = state[lever[@"field"]];
    const NSUInteger bit = [lever[@"bit"] unsignedIntegerValue];
    if (digits.length <= bit) return [self text:@"testUnknown"];
    const NSInteger digit = [digits characterAtIndex:bit] - '0';
    label = (digit & 1) ? @"enabled" : @"disabled";
    explicitValue = (digit & 2) != 0;
  } else {
    NSString* value = state[lever[@"field"]];
    if (!value.length) return [self text:@"testUnknown"];
    // The detail uses the labels of the choice page: Yes/No for the "true"/"false" levers,
    // Enabled/Disabled for the resolved policies reported as "1"/"0".
    const NSUInteger index = [lever[@"values"] indexOfObject:value];
    label = index != NSNotFound ? lever[@"labels"][index]
        : (([value isEqual:@"true"] || [value isEqual:@"1"]) ? @"enabled" : @"disabled");
  }
  NSString* overrideKeys = state[@"overrides"] ?: @"";
  NSArray<NSString*>* overrides = [overrideKeys componentsSeparatedByString:@","];
  NSString* source = [self accuracyLegacy] ? @"testSourceCustom"
      : ((explicitValue || [overrides containsObject:key]) ? @"testSourceTest" : @"testSourceProfile");
  return [NSString stringWithFormat:@"%@ · %@", [self text:label], [self text:source]];
}

// The last boot applied a full custom configuration: tests would change it for good.
- (BOOL)accuracyLegacy {
  return [self.accuracyState[@"legacy_custom"] isEqualToString:@"1"];
}

- (UITableViewCell*)baseCell {
  UITableViewCell* cell = [[UITableViewCell alloc]
      initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
  cell.backgroundColor = [UIColor.secondarySystemGroupedBackgroundColor colorWithAlphaComponent:0.82];
  cell.tintColor = UIColor.systemIndigoColor;
  cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
  cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
  cell.textLabel.numberOfLines = 0;
  cell.detailTextLabel.numberOfLines = 0;
  cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
  return cell;
}

- (UITableViewCell*)tableView:(UITableView*)tableView cellForRowAtIndexPath:(NSIndexPath*)indexPath {
  UITableViewCell* cell = [self baseCell];
  NSInteger row = indexPath.row;

  if (self.page == RPCS3MenuRoot) {
    NSString* key = self.rootKeys[row];
    if ([key isEqual:@"touchControls"]) {
      cell.textLabel.text = [self touchText:key];
      cell.detailTextLabel.text = [self touchText:@"touchControlsDetail"];
      cell.accessibilityIdentifier = @"rpcs3.menu.touchControls";
    } else if ([key isEqual:@"translationMenu"]) {
      cell.textLabel.text = RBTranslationMenuTitle(self.localeIdentifier);
      cell.detailTextLabel.text = self.readTranslationSummary ? self.readTranslationSummary() : nil;
      cell.accessibilityIdentifier = @"rpcs3.menu.autoTranslation";
    } else if ([key isEqual:@"recordingMenu"]) {
      cell.textLabel.text = RBRecordingMenuTitle(self.localeIdentifier);
      cell.detailTextLabel.text = RBRecordingMenuSummary(self.localeIdentifier);
      cell.accessibilityIdentifier = @"rpcs3.menu.recording";
    } else if ([key isEqual:@"achievementsMenu"]) {
      cell.textLabel.text = self.achievementsTitle.length ? self.achievementsTitle : @"Achievements";
      cell.detailTextLabel.text = self.readAchievementsSummary ? self.readAchievementsSummary() : nil;
      cell.accessibilityIdentifier = @"rpcs3.menu.achievements";
    } else {
      cell.textLabel.text = [self text:key];
    }
    if ([key isEqual:@"reportProblem"]) {
      cell.detailTextLabel.text = [self text:@"reportProblemDetail"];
      cell.accessibilityIdentifier = @"rpcs3.menu.reportProblem";
    }
    NSDictionary* symbols = @{
      @"graphicsMenu": @"display",
      @"systemMenu": @"gearshape.2",
      @"controlsMenu": @"gamecontroller",
      @"touchControls": @"hand.tap",
      @"cheatsMenu": @"bolt.shield",
      @"translationMenu": @"translate",
      @"recordingMenu": @"record.circle",
      @"achievementsMenu": @"trophy",
      @"createState": @"square.and.arrow.down",
      @"loadState": @"square.and.arrow.up",
      @"reportProblem": @"exclamationmark.bubble",
      @"resumeGame": @"play.fill",
      @"quitGame": @"xmark.circle",
    };
    cell.imageView.image = [UIImage systemImageNamed:symbols[key] ?: @"circle"];
    if ([key isEqual:@"resumeGame"]) cell.accessoryType = UITableViewCellAccessoryNone;
    if ([key isEqual:@"quitGame"]) {
      cell.accessoryType = UITableViewCellAccessoryNone;
      cell.textLabel.textColor = UIColor.systemRedColor;
      cell.imageView.tintColor = UIColor.systemRedColor;
    }
    return cell;
  }

  if (self.page == RPCS3MenuGraphics) {
    if (row == 0) {
      cell.textLabel.text = [self text:@"upscaleTitle"];
      // REWINDBOX_MENU_RESOLUTION_729: the scale the last boot applied, before the per-game note.
      NSString* applied = [self appliedResolution];
      cell.detailTextLabel.text = applied.length
          ? [NSString stringWithFormat:@"%@%% · %@", applied, [self text:@"perGameRestart"]]
          : [self text:@"perGameRestart"];
    } else if (row == 1) {
      cell.textLabel.text = [self text:@"stretchTitle"];
      cell.detailTextLabel.text = [self text:@"perGameRestart"];
    } else if (row == 2) {
      cell.textLabel.text = [self text:@"performanceOverlay"];
      cell.detailTextLabel.text = [self text:(self.performanceVisible ? @"enabled" : @"disabled")];
      cell.accessoryType = UITableViewCellAccessoryNone;
    } else if (row == 3) {
      const BOOL metalOn = [self metalRendererEnabled];
      cell.textLabel.text = [self text:@"metalRendererTitle"];
      cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@",
          [self text:(metalOn ? @"enabled" : @"disabled")], [self text:@"perGameRestart"]];
      cell.accessoryType = UITableViewCellAccessoryNone;
      cell.accessibilityIdentifier = @"rpcs3.menu.metalRenderer";
    } else {
      cell.textLabel.text = [self text:@"accuracyMenu"];
      cell.detailTextLabel.text = [self text:@"accuracyMenuDetail"];
      cell.accessibilityIdentifier = @"rpcs3.menu.accuracyTests";
    }
    return cell;
  }

  if (self.page == RPCS3MenuAccuracy) {
    NSArray<NSDictionary*>* levers = RPCS3AccuracyLevers();
    if (row < (NSInteger)levers.count) {
      cell.textLabel.text = [self text:levers[row][@"title"]];
      cell.detailTextLabel.text = [self accuracyDetail:levers[row]];
    } else {
      cell.textLabel.text = [self text:@"testReset"];
      cell.detailTextLabel.text = [self text:@"testResetDetail"];
      cell.textLabel.textColor = UIColor.systemOrangeColor;
      cell.accessoryType = UITableViewCellAccessoryNone;
    }
    return cell;
  }

  if (self.page == RPCS3MenuCheats) {
    if (row==0) {
      cell.textLabel.text=[self text:@"cheatCatalogue"];
      cell.detailTextLabel.text=@"RewindBox · RPCS3 YAML";
      cell.accessibilityIdentifier=@"unifiedCheatCatalogue";
    } else {
      NSDictionary* item=self.cheatSnapshot[@"items"][row-1];
      cell.textLabel.text=item[@"name"] ?: @"";
      cell.detailTextLabel.text=[self text:[item[@"enabled"] boolValue] ? @"enabled" : @"disabled"];
      cell.accessoryType=[item[@"enabled"] boolValue] ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    }
    return cell;
  }

  if (self.page == RPCS3MenuSystem) {
    cell.textLabel.text = [self text:@"languageTitle"];
    cell.detailTextLabel.text = [self text:@"languageRestart"];
    return cell;
  }

  if (self.page == RPCS3MenuControls) {
    cell.textLabel.text = [self text:@"touchControls"];
    cell.detailTextLabel.text = [self text:(self.touchControlsVisible ? @"enabled" : @"disabled")];
    cell.accessoryType = UITableViewCellAccessoryNone;
    return cell;
  }

  if (self.page == RPCS3MenuTouchControls) {
    if (row == 0) {
      cell.textLabel.text = [self touchText:@"editTouchControls"];
      cell.detailTextLabel.text = [self touchText:@"editTouchControlsDetail"];
      cell.imageView.image = [UIImage systemImageNamed:@"slider.horizontal.3"];
      cell.accessibilityIdentifier = @"rpcs3.menu.editTouchControls";
    } else {
      cell.textLabel.text = [self touchText:@"hideWithController"];
      cell.detailTextLabel.text = [self touchText:self.touchHideWithController ? @"on" : @"off"];
      cell.accessoryType = UITableViewCellAccessoryNone;
      cell.accessibilityIdentifier = @"rpcs3.menu.hideTouchWithController";
    }
    return cell;
  }

  if (self.page == RPCS3MenuChoices) {
    NSDictionary* choice = self.choices[row];
    cell.textLabel.text = choice[@"title"];
    // REWINDBOX_MENU_RESOLUTION_729: the scale the last boot applied is checked.
    NSString* applied = [self.choiceCommand isEqual:@"resolution"] ? [self appliedResolution] : nil;
    const BOOL active = applied.length && [choice[@"value"] isKindOfClass:NSString.class] && [choice[@"value"] isEqual:applied];
    cell.accessoryType = active ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
  }

  NSArray* slots = [self.stateSnapshot[@"slots"] isKindOfClass:NSArray.class]
      ? self.stateSnapshot[@"slots"] : @[];
  if (row < (NSInteger)slots.count) {
    NSDictionary* slot = slots[row];
    NSInteger number = [slot[@"slot"] integerValue];
    cell.textLabel.text = [NSString stringWithFormat:@"%@ %ld", [self text:@"slot"], (long)number];
    if ([slot[@"exists"] boolValue]) {
      int64_t modified = [slot[@"modified"] longLongValue];
      NSDate* date = modified > 0 ? [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)modified] : nil;
      cell.detailTextLabel.text = date
          ? [NSDateFormatter localizedStringFromDate:date
                                           dateStyle:NSDateFormatterShortStyle
                                           timeStyle:NSDateFormatterShortStyle]
          : [self text:@"unknownDate"];
    } else {
      cell.detailTextLabel.text = [self text:@"emptySlot"];
    }
    cell.accessoryType = UITableViewCellAccessoryNone;
    if (self.page == RPCS3MenuLoadStates &&
        (![slot[@"exists"] boolValue] || ![slot[@"compatible"] boolValue])) {
      cell.selectionStyle = UITableViewCellSelectionStyleNone;
      cell.textLabel.textColor = UIColor.secondaryLabelColor;
      if ([slot[@"exists"] boolValue] && ![slot[@"compatible"] boolValue])
        cell.detailTextLabel.text = [self text:@"incompatible"];
    }
  }
  return cell;
}

- (void)performCommand:(NSString*)command value:(id)value {
  if (self.loading || !self.performCommand) return;
  self.loading = YES;
  self.navigationController.view.userInteractionEnabled = NO;
  __weak Rpcs3SessionMenu* weakSelf = self;
  self.performCommand(command, value, ^(BOOL success, NSString* message) {
    RPCS3MenuOnMain(^{
      Rpcs3SessionMenu* menu = weakSelf;
      if (!menu) return;
      menu.loading = NO;
      menu.navigationController.view.userInteractionEnabled = YES;
      if (success) {
        if ([command isEqual:@"performance"]) {
          menu.performanceVisible = [value boolValue];
          menu.returnPage.performanceVisible = menu.performanceVisible;
        } else if ([command isEqual:@"touchControls"]) {
          menu.touchControlsVisible = [value boolValue];
          menu.returnPage.touchControlsVisible = menu.touchControlsVisible;
        } else if ([command isEqual:@"touchHideWithController"]) {
          menu.touchHideWithController = [value boolValue];
          menu.returnPage.touchHideWithController = menu.touchHideWithController;
        } else if ([command isEqual:@"testReset"] || [command isEqual:@"metalRenderer"]) {
          menu.accuracyState = menu.readAccuracy ? menu.readAccuracy() : nil;
        }
        [menu.tableView reloadData];
        if (menu.page == RPCS3MenuChoices) [menu.navigationController popViewControllerAnimated:YES];
      } else {
        [menu showMessage:message.length ? message : [menu text:@"settingsFailed"]];
      }
    });
  });
}

- (void)confirmQuit {
  UIAlertController* alert = [UIAlertController
      alertControllerWithTitle:[self text:@"quitGame"]
                       message:[self text:@"quitConfirm"]
                preferredStyle:UIAlertControllerStyleAlert];
  __weak Rpcs3SessionMenu* weakSelf = self;
  [alert addAction:[UIAlertAction actionWithTitle:[self text:@"cancel"]
                                           style:UIAlertActionStyleCancel handler:nil]];
  [alert addAction:[UIAlertAction actionWithTitle:[self text:@"quitGame"]
                                           style:UIAlertActionStyleDestructive
                                         handler:^(__unused UIAlertAction* action) {
    if (weakSelf.quitGame) weakSelf.quitGame();
  }]];
  [self presentViewController:alert animated:YES completion:nil];
}

- (void)operateState:(NSDictionary*)slot load:(BOOL)load {
  if (self.loading || !self.performStateOperation) return;
  NSInteger number = [slot[@"slot"] integerValue];
  NSString* identifier = [slot[@"id"] isKindOfClass:NSString.class] ? slot[@"id"] : nil;
  if (number < 1 || number > 10 || (load && !identifier.length)) return;
  self.loading = YES;
  self.navigationController.view.userInteractionEnabled = NO;
  __weak Rpcs3SessionMenu* weakSelf = self;
  self.performStateOperation(number, load, identifier, ^(BOOL success, NSString* message) {
    RPCS3MenuOnMain(^{
      Rpcs3SessionMenu* menu = weakSelf;
      if (!menu) return;
      menu.loading = NO;
      menu.navigationController.view.userInteractionEnabled = YES;
      [menu showMessage:success ? [menu text:(load ? @"stateLoaded" : @"stateDone")]
                                : (message.length ? message : [menu text:@"stateFailed"])];
      [menu reloadStates];
    });
  });
}

- (void)tableView:(UITableView*)tableView didSelectRowAtIndexPath:(NSIndexPath*)indexPath {
  [tableView deselectRowAtIndexPath:indexPath animated:YES];
  if (self.loading) return;
  NSInteger row = indexPath.row;

  if (self.page == RPCS3MenuRoot) {
    NSString* key = self.rootKeys[row];
    if ([key isEqual:@"graphicsMenu"]) {
      [self.navigationController pushViewController:[self child:RPCS3MenuGraphics title:[self text:key]] animated:YES];
    } else if ([key isEqual:@"systemMenu"]) {
      [self.navigationController pushViewController:[self child:RPCS3MenuSystem title:[self text:key]] animated:YES];
    } else if ([key isEqual:@"controlsMenu"]) {
      [self.navigationController pushViewController:[self child:RPCS3MenuControls title:[self text:key]] animated:YES];
    } else if ([key isEqual:@"touchControls"]) {
      [self.navigationController pushViewController:[self child:RPCS3MenuTouchControls title:[self touchText:key]]
                                           animated:YES];
    } else if ([key isEqual:@"cheatsMenu"]) {
      [self.navigationController pushViewController:[self directCheats] animated:YES];
    } else if ([key isEqual:@"translationMenu"]) {
      UIViewController* vc = self.makeTranslationSettings ? self.makeTranslationSettings() : nil;
      if (vc) [self.navigationController pushViewController:vc animated:YES];
    } else if ([key isEqual:@"recordingMenu"]) {
      __weak Rpcs3SessionMenu* weakRecMenu = self;
      UIViewController* vc = [RBRecordingMenuViewController
          controllerForEngine:@"RPCS3"
                       locale:self.localeIdentifier
             onCloseAndResume:^{
               Rpcs3SessionMenu* m = weakRecMenu;
               if (!m) return;
               if (m.navigationController.presentingViewController) {
                 [m.navigationController dismissViewControllerAnimated:YES completion:^{
                   if (m.menuDismissed) m.menuDismissed();
                 }];
               } else if (m.menuDismissed) {
                 m.menuDismissed();
               }
             }];
      [self.navigationController pushViewController:vc animated:YES];
    } else if ([key isEqual:@"achievementsMenu"]) {
      UIViewController* vc = self.makeAchievementsList ? self.makeAchievementsList() : nil;
      if (vc) [self.navigationController pushViewController:vc animated:YES];
    } else if ([key isEqual:@"createState"]) {
      Rpcs3SessionMenu* child = [self child:RPCS3MenuSaveStates title:[self text:key]];
      [self.navigationController pushViewController:child animated:YES];
    } else if ([key isEqual:@"loadState"]) {
      Rpcs3SessionMenu* child = [self child:RPCS3MenuLoadStates title:[self text:key]];
      [self.navigationController pushViewController:child animated:YES];
    } else if ([key isEqual:@"reportProblem"]) {
      if (self.shareReport) self.shareReport(self);
    } else if ([key isEqual:@"resumeGame"]) {
      [self resumePressed];
    } else if ([key isEqual:@"quitGame"]) {
      [self confirmQuit];
    }
    return;
  }

  if (self.page == RPCS3MenuCheats) {
    if (row==0) { [self openUnifiedCheats]; return; }
    NSArray* items=self.cheatSnapshot[@"items"] ?: @[];
    if (row<1 || row>(NSInteger)items.count || !self.setCheat) return;
    NSDictionary* item=items[row-1]; self.loading=YES;
    __weak Rpcs3SessionMenu* weakSelf=self;
    self.setCheat(item[@"id"],![item[@"enabled"] boolValue],^(BOOL success) { RPCS3MenuOnMain(^{
      Rpcs3SessionMenu* menu=weakSelf; if (!menu) return; menu.loading=NO;
      if (success) [menu reloadCheats]; else [menu showMessage:[menu text:@"cheatFailed"]];
    }); });
    return;
  }

  if (self.page == RPCS3MenuGraphics) {
    if (row == 0) {
      [self pushChoiceWithTitle:[self text:@"upscaleTitle"]
                        command:@"resolution"
                         values:@[@"50", @"75", @"100", @"125", @"150", @"200"]
                         titles:@[@"50%", @"75%", @"100%", @"125%", @"150%", @"200%"]];
    } else if (row == 1) {
      [self pushChoiceWithTitle:[self text:@"stretchTitle"]
                        command:@"stretch"
                         values:@[@NO, @YES]
                         titles:@[[self text:@"normal"], [self text:@"stretched"]]];
    } else if (row == 2) {
      [self performCommand:@"performance" value:@(!self.performanceVisible)];
    } else if (row == 3) {
      [self performCommand:@"metalRenderer" value:@(![self metalRendererEnabled])];
    } else {
      [self.navigationController pushViewController:[self child:RPCS3MenuAccuracy title:[self text:@"accuracyMenu"]]
                                           animated:YES];
    }
    return;
  }

  if (self.page == RPCS3MenuAccuracy) {
    NSArray<NSDictionary*>* levers = RPCS3AccuracyLevers();
    if ([self accuracyLegacy]) {
      [self showMessage:[self text:@"accuracyLegacyBlocked"]];
      return;
    }
    if (row >= (NSInteger)levers.count) {
      [self performCommand:@"testReset" value:nil];
      return;
    }
    NSDictionary* lever = levers[row];
    NSMutableArray* values = [NSMutableArray arrayWithObject:@{@"key": lever[@"key"], @"value": @"@inherit"}];
    NSMutableArray<NSString*>* titles = [NSMutableArray arrayWithObject:[self text:@"testProfileDefault"]];
    NSArray<NSString*>* choices = lever[@"values"];
    NSArray<NSString*>* labels = lever[@"labels"];
    for (NSUInteger i = 0; i < choices.count && i < labels.count; ++i) {
      [values addObject:@{@"key": lever[@"key"], @"value": choices[i]}];
      [titles addObject:[self text:labels[i]]];
    }
    [self pushChoiceWithTitle:[self text:lever[@"title"]] command:@"testSetting" values:values titles:titles];
    return;
  }

  if (self.page == RPCS3MenuSystem) {
    NSMutableArray* values = [NSMutableArray array];
    NSMutableArray* titles = [NSMutableArray array];
    for (NSDictionary* item in self.languageChoices ?: @[]) {
      if (item[@"value"] && item[@"label"]) {
        [values addObject:item[@"value"]];
        [titles addObject:item[@"label"]];
      }
    }
    [self pushChoiceWithTitle:[self text:@"languageTitle"]
                      command:@"language" values:values titles:titles];
    return;
  }

  if (self.page == RPCS3MenuControls) {
    [self performCommand:@"touchControls" value:@(!self.touchControlsVisible)];
    return;
  }

  if (self.page == RPCS3MenuTouchControls) {
    if (row == 0) [self performCommand:@"editTouchLayout" value:nil];
    else [self performCommand:@"touchHideWithController" value:@(!self.touchHideWithController)];
    return;
  }

  if (self.page == RPCS3MenuChoices) {
    if (row < (NSInteger)self.choices.count) {
      NSDictionary* choice = self.choices[row];
      [self performCommand:self.choiceCommand value:choice[@"value"]];
    }
    return;
  }

  NSArray* slots = [self.stateSnapshot[@"slots"] isKindOfClass:NSArray.class]
      ? self.stateSnapshot[@"slots"] : @[];
  if (row >= (NSInteger)slots.count) return;
  NSDictionary* slot = slots[row];

  if (self.page == RPCS3MenuLoadStates) {
    if (![slot[@"exists"] boolValue] || ![slot[@"compatible"] boolValue]) return;
    [self operateState:slot load:YES];
    return;
  }

  if (![slot[@"exists"] boolValue]) {
    [self operateState:slot load:NO];
    return;
  }

  // Prevent the confirmation alert's dismissal from racing a state refresh
  // against the destructive action handler (NEOSTATION_RPC3_OVERWRITE_V2).
  self.suppressNextStateReload = YES;
  UIAlertController* alert = [UIAlertController
      alertControllerWithTitle:[self text:@"overwriteTitle"]
                       message:[NSString stringWithFormat:[self text:@"overwriteMessage"],
                                                     (long)[slot[@"slot"] integerValue]]
                preferredStyle:UIAlertControllerStyleAlert];
  __weak Rpcs3SessionMenu* weakSelf = self;
  [alert addAction:[UIAlertAction actionWithTitle:[self text:@"cancel"]
                                           style:UIAlertActionStyleCancel
                                         handler:^(__unused UIAlertAction* action) {
    weakSelf.suppressNextStateReload = NO;
  }]];
  [alert addAction:[UIAlertAction actionWithTitle:[self text:@"overwrite"]
                                           style:UIAlertActionStyleDestructive
                                         handler:^(__unused UIAlertAction* action) {
    Rpcs3SessionMenu* menu = weakSelf;
    if (!menu) return;
    [menu operateState:slot load:NO];
    // If UIKit did not re-enter viewWillAppear during alert dismissal, do not
    // leave the one-shot suppression armed for a later navigation.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
      menu.suppressNextStateReload = NO;
    });
  }]];
  [self presentViewController:alert animated:YES completion:nil];
}

@end
