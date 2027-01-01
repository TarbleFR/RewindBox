#import <neo_cheat_catalog/NeoUnifiedCheatList.h>
#import "Armsx2SessionMenu.h"
#import <rewind_translation/RewindTranslation.h>
#import "ARMSX2Orientation.h"
#include "ARMSX2ManualCheatEditor.h"
#include "NeoUnifiedNativeImport.h"
#import <neo_cheat_catalog/NeoUnifiedCheatBrowser.h>
#import <retro_achievements_session/RBRASession.h>
#import "ARMSX2InGameLocalization.h"
#import <neo_touch_layout/NeoTouchLayoutStrings.h>
#import "ARMSX2TexturePage.h"
#import "ARMSX2TextureStrings.h"
#include "ARMSX2CoreABI.h"
#include "ARMSX2MetalSettings.h"
#include <cmath>
#import <objc/message.h>

typedef NS_ENUM(NSInteger, ARMSX2MenuPage) {
  ARMSX2MenuRoot,
  ARMSX2MenuGraphics,
  ARMSX2MenuGraphicsHacks,
  ARMSX2MenuBlending,
  ARMSX2MenuShaders,
  ARMSX2MenuMetalVulkan,
  ARMSX2MenuCheats,
  ARMSX2MenuPatches,
  ARMSX2MenuControls,
  ARMSX2MenuSaveStates,
  ARMSX2MenuLoadStates,
  // Build 484: editor and "hide with a controller" (texts: NeoTouchLayoutStrings).
  ARMSX2MenuTouchControls,
};

#define ARMSX2MenuText(english, french) \
  ARMSX2LocalizedText((english), (french), self.localeIdentifier)

static void ARMSX2MenuOnMain(dispatch_block_t block) {
  if (NSThread.isMainThread) block();
  else dispatch_async(dispatch_get_main_queue(), block);
}

// A snapshot field that is absent or not a number must not read as 0.
static NSInteger ARMSX2MenuInteger(id value, NSInteger fallback) {
  return [value isKindOfClass:NSNumber.class] ? [value integerValue] : fallback;
}

static UINavigationBarAppearance* ARMSX2MenuNavigationAppearance(void) {
  UINavigationBarAppearance* appearance = [UINavigationBarAppearance new];
  [appearance configureWithOpaqueBackground];
  appearance.backgroundColor = UIColor.systemGroupedBackgroundColor;
  appearance.shadowColor = [UIColor.separatorColor colorWithAlphaComponent:0.25];
  appearance.titleTextAttributes = @{
    NSForegroundColorAttributeName: UIColor.whiteColor,
    NSFontAttributeName: [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold],
  };
  return appearance;
}

@class Armsx2SessionMenu;

@interface Armsx2SessionChoiceMenu : UITableViewController
@property(nonatomic, copy) NSString* command;
@property(nonatomic, copy) NSArray<NSDictionary*>* choices;
@property(nonatomic, copy) Armsx2SessionCommand performCommand;
@property(nonatomic, copy) NSString* localeIdentifier;
@property(nonatomic, weak) Armsx2SessionMenu* owner;
@property(nonatomic, assign) BOOL applying;
@end

@interface Armsx2SessionMenu () <UISearchResultsUpdating>
@property(nonatomic, assign) ARMSX2MenuPage page;
@property(nonatomic, copy) NSDictionary<NSString*, id>* snapshot;
@property(nonatomic, assign) BOOL loading;
@property(nonatomic, copy) NSString* stateMessage;
@property(nonatomic, assign) BOOL stateFailed;
@property(nonatomic, assign) BOOL shaderDownloadBusy;
@property(nonatomic, copy) NSArray<NSDictionary*>* visibleShaderPresets;
@property(nonatomic, copy) NSDictionary<NSString*, id>* graphicsHacks;
@property(nonatomic, assign) BOOL graphicsHacksLoading;
@property(nonatomic, copy) NSDictionary<NSString*, id>* graphicsSettings;
@property(nonatomic, assign) BOOL graphicsSettingsLoading;
@property(nonatomic, copy) NSDictionary<NSString*, id>* patches;
@property(nonatomic, assign) BOOL patchesLoading;
- (void)reloadSnapshot;
- (void)updateShaderFilter;
- (void)reloadGraphicsHacks;
- (void)reloadGraphicsSettings;
- (void)reloadPatches;
@end

@implementation Armsx2SessionChoiceMenu

- (instancetype)init {
  return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.overrideUserInterfaceStyle=UIUserInterfaceStyleDark;
  self.navigationController.overrideUserInterfaceStyle=UIUserInterfaceStyleDark;
  self.view.backgroundColor=UIColor.systemGroupedBackgroundColor;
  self.tableView.backgroundColor=UIColor.systemGroupedBackgroundColor;
  self.tableView.separatorColor = [UIColor.separatorColor colorWithAlphaComponent:0.35];
  self.navigationController.navigationBar.tintColor = UIColor.systemIndigoColor;
  self.navigationController.navigationBar.standardAppearance = ARMSX2MenuNavigationAppearance();
  self.navigationController.navigationBar.scrollEdgeAppearance =
      self.navigationController.navigationBar.standardAppearance;
  self.navigationItem.backButtonTitle = ARMSX2MenuText(@"Back", @"Retour");
}

- (NSInteger)tableView:(UITableView*)tableView numberOfRowsInSection:(NSInteger)section {
  return self.choices.count;
}

- (UITableViewCell*)tableView:(UITableView*)tableView cellForRowAtIndexPath:(NSIndexPath*)indexPath {
  UITableViewCell* cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
  NSDictionary* choice = self.choices[indexPath.row];
  cell.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
  cell.tintColor = UIColor.systemIndigoColor;
  cell.textLabel.textColor = UIColor.labelColor;
  cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
  cell.textLabel.text = choice[@"title"];
  cell.accessoryType = [choice[@"selected"] boolValue]
      ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
  if (self.applying) {
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.userInteractionEnabled = NO;
  }
  return cell;
}

- (void)tableView:(UITableView*)tableView didSelectRowAtIndexPath:(NSIndexPath*)indexPath {
  [tableView deselectRowAtIndexPath:indexPath animated:YES];
  if (self.applying || !self.performCommand || indexPath.row >= self.choices.count) return;
  NSDictionary* choice = self.choices[indexPath.row];
  if ([choice[@"selected"] boolValue]) {
    [self.navigationController popViewControllerAnimated:YES];
    return;
  }

  self.applying = YES;
  self.navigationController.view.userInteractionEnabled = NO;
  __weak Armsx2SessionChoiceMenu* weakSelf = self;
  self.performCommand(self.command, choice[@"value"], ^(BOOL success, NSString* message) {
    ARMSX2MenuOnMain(^{
      Armsx2SessionChoiceMenu* screen = weakSelf;
      if (!screen) return;
      screen.applying = NO;
      screen.navigationController.view.userInteractionEnabled = YES;
      if (success) {
        [screen.navigationController popViewControllerAnimated:YES];
        [screen.owner reloadSnapshot];
        return;
      }
      UIAlertController* alert = [UIAlertController alertControllerWithTitle:
          ARMSX2MenuText(@"ARMSX2 setting failed", @"Échec du réglage ARMSX2")
          message:message preferredStyle:UIAlertControllerStyleAlert];
      [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
      [screen presentViewController:alert animated:YES completion:nil];
    });
  });
}

@end

@implementation Armsx2SessionMenu

- (instancetype)init {
  self = [super initWithStyle:UITableViewStyleInsetGrouped];
  if (self) _page = ARMSX2MenuRoot;
  return self;
}

- (NSArray<NSString*>*)rootKeys {
  NSMutableArray<NSString*>* keys = [NSMutableArray arrayWithArray:@[
    @"graphics", @"cheats", @"controls", @"touchControls",
  ]];
  if (self.makeTranslationSettings) [keys addObject:@"translation"];
  [keys addObject:@"recording"];
  if (self.makeAchievementsList) [keys addObject:@"achievements"];
  [keys addObjectsFromArray:@[@"save", @"load", @"resume", @"quit"]];
  return keys;
}

- (NSString*)touchText:(NSString*)key {
  return NeoTouchLayoutText(key, self.localeIdentifier);
}

- (void)importCheatFilePressed {[self openManualCheatEditor:YES];}
- (NSDictionary*)directCheatState:(NSDictionary*)raw {
  NSMutableArray* items=[NSMutableArray array];
  for (NSDictionary* entry in raw[@"items"]) if ([entry[@"cheat"] boolValue]) {
    NSMutableDictionary* item=[entry mutableCopy]; item[@"key"]=entry[@"id"] ?: entry[@"name"];
    item[@"name"]=NeoCheatDisplayName(NeoField(entry,@"name")); item[@"enabled"]=@([entry[@"value"] integerValue]==1);
    item[@"detail"]=NeoField(entry,@"description"); [items addObject:item];
  }
  return @{@"identity":NeoUnifiedEngineIdentity(raw,YES),@"items":items,
      @"available":raw[@"available"] ?: @NO,@"hardcore":raw[@"hardcore"] ?: @NO};
}
- (void)clearDormantCheats:(NSArray*)items index:(NSUInteger)index completion:(void (^)(BOOL))done {
  if(index>=items.count){done(YES);return;}
  NSDictionary* item=items[index];__weak Armsx2SessionMenu* weakSelf=self;
  self.performPatchCommand(item[@"id"] ?: item[@"name"],0,^(BOOL ok,NSString* message){
    if(!ok){done(NO);return;}[weakSelf clearDormantCheats:items index:index+1 completion:done];
  });
}
- (UIViewController*)directCheats {
  NeoUnifiedCheatList* list=[NeoUnifiedCheatList new]; list.locale=self.localeIdentifier; list.engine=@"armsx2";
  NSString* locale=list.locale;
  __weak Armsx2SessionMenu* weakSelf=self;
  list.readState=^(void (^done)(NSDictionary*)) { weakSelf.readSnapshot(^(NSDictionary* settings){
    weakSelf.readPatches(^(NSDictionary* state){
      NSMutableDictionary* visible=[[weakSelf directCheatState:state] mutableCopy];NSMutableArray* items=[NSMutableArray array];
      for(NSDictionary* entry in visible[@"items"]){NSMutableDictionary* item=[entry mutableCopy];item[@"enabled"]=@([entry[@"enabled"] boolValue] && [settings[@"cheats"] boolValue]);[items addObject:item];}
      visible[@"items"]=items;done(visible);
    });
  }); };
  list.accepts=^BOOL(NSDictionary* program){return ![program[@"kind"] isEqual:@"graphics"] && bool(NeoUnifiedNativeProgram(program,YES));};
  list.install=^(NSDictionary* game,NSArray* programs,void (^done)(NSDictionary*,NSError*)) {
    Armsx2SessionMenu* menu=weakSelf; if(!menu){done(nil,NeoUnifiedNativeError(nil,locale));return;}
    menu.readPatches(^(NSDictionary* current){
      NSDictionary* request=NeoUnifiedNativeRequest(game,programs,current,YES);
      if(![request[@"success"] boolValue]){done(nil,NeoUnifiedNativeError(request,locale));return;}
      menu.importCheats(request,^(NSDictionary* result){
        if(![result[@"success"] boolValue]){done(nil,NeoUnifiedNativeError(result,locale));return;}
        menu.readPatches(^(NSDictionary* after){
          NSDictionary* found=nil;
          if(NeoIdentityMatches(current,after,YES)) for(NSDictionary* item in [menu directCheatState:after][@"items"])
            if([item[@"name"] isEqual:result[@"unifiedDisplayName"]]){found=item;break;}
          done(found,found?nil:NeoUnifiedNativeError(nil,locale));
        });
      });
    });
  };
  list.setEnabled=^(NSDictionary* item,BOOL enabled,void (^done)(BOOL)) {
    Armsx2SessionMenu* menu=weakSelf;if(!menu){done(NO);return;}
    void (^change)(void)=^{menu.performPatchCommand(item[@"key"],enabled?1:0,^(BOOL ok,NSString* message){done(ok);});};
    if(enabled)menu.readSnapshot(^(NSDictionary* settings){
      menu.readPatches(^(NSDictionary* current){
        NSMutableArray* dormant=[NSMutableArray array];
        if(![settings[@"cheats"] boolValue])for(NSDictionary* entry in current[@"items"])
          if([entry[@"cheat"] boolValue] && [entry[@"value"] integerValue]==1)[dormant addObject:entry];
        [menu clearDormantCheats:dormant index:0 completion:^(BOOL cleared){
          if(!cleared){done(NO);return;}
          menu.performCommand(@"cheats",@YES,^(BOOL ok,NSString* message){if(ok)change();else done(NO);});
        }];
      });
    });else change();
  };
  list.importAction=^(UIViewController* presenter){
    Armsx2SessionMenu* menu=weakSelf; menu.readPatches(^(NSDictionary* state){ARMSX2MenuOnMain(^{
      if(![state[@"available"] boolValue] || [state[@"hardcore"] boolValue])return;
      ARMSX2ManualCheatEditor* editor=[ARMSX2ManualCheatEditor new];editor.ps2=YES;editor.localeIdentifier=menu.localeIdentifier;
      editor.identity=state;editor.openDocumentOnAppear=YES;editor.importMode=YES;editor.saveCheat=menu.importCheats;
      [presenter.navigationController pushViewController:editor animated:YES];
    });});
  };
  return list;
}

- (void)openUnifiedCheatCatalogue {
  if (self.loading || !self.readPatches || !self.importCheats) return;
  self.loading = YES;
  __weak Armsx2SessionMenu* weakSelf = self;
  self.readPatches(^(NSDictionary* state) { ARMSX2MenuOnMain(^{
    Armsx2SessionMenu* menu = weakSelf;
    if (!menu) return;
    menu.loading = NO;
    if (![state[@"available"] boolValue] || [state[@"hardcore"] boolValue]) {
      menu.navigationItem.prompt = NeoCheatText([state[@"hardcore"] boolValue] ? @"hardcore" : @"sessionChanged", menu.localeIdentifier);
      return;
    }
    NSString* locale = menu.localeIdentifier ?: @"en";
    [NeoUnifiedCheatBrowser presentFrom:menu identity:NeoUnifiedEngineIdentity(state,YES)
        engine:@"armsx2" locale:locale
        accepts:^BOOL(NSDictionary* program) { return ![program[@"kind"] isEqual:@"graphics"] && bool(NeoUnifiedNativeProgram(program,YES)); }
        importHandler:^(NSDictionary* game, NSArray* programs, void (^finished)(NSError*)) {
      Armsx2SessionMenu* owner = weakSelf;
      if (!owner || !owner.readPatches || !owner.importCheats) {
        finished(NeoUnifiedNativeError(NeoCheatFailure(@"sessionChanged"),locale)); return;
      }
      // Re-read the live executable CRC after browsing/downloading. A menu
      // from a closed or replaced session cannot target a different game.
      owner.readPatches(^(NSDictionary* current) {
        if (!NeoIdentityMatches(state,current,YES)) {
          finished(NeoUnifiedNativeError(NeoCheatFailure(@"sessionChanged"),owner.localeIdentifier)); return;
        }
        NSDictionary* request = NeoUnifiedNativeRequest(game,programs,current,YES);
        if (![request[@"success"] boolValue]) { finished(NeoUnifiedNativeError(request,owner.localeIdentifier)); return; }
        owner.importCheats(request,^(NSDictionary* result) {
          finished(NeoUnifiedNativeError(result,owner.localeIdentifier));
          ARMSX2MenuOnMain(^{ [weakSelf reloadPatches]; });
        });
      });
    }];
  }); });
}
- (void)openManualCheatEditor:(BOOL)importFile {
  if(self.navigationController.topViewController!=self)return;
      if(!self.readPatches || !self.importCheats || self.loading)return;
      self.loading=YES;
      __weak Armsx2SessionMenu* weakSelf=self;
      self.readPatches(^(NSDictionary* identity){ARMSX2MenuOnMain(^{
        Armsx2SessionMenu* menu=weakSelf;if(!menu)return;menu.loading=NO;
        if(![identity[@"available"] boolValue] || [identity[@"hardcore"] boolValue]) {
          menu.navigationItem.prompt=NeoCheatText([identity[@"hardcore"] boolValue]?@"hardcore":@"sessionChanged",menu.localeIdentifier);return;
        }
        ARMSX2ManualCheatEditor* editor=[ARMSX2ManualCheatEditor new];
        editor.ps2=YES;editor.localeIdentifier=menu.localeIdentifier;editor.identity=identity;
        editor.openDocumentOnAppear=importFile;editor.importMode=importFile;
        editor.saveCheat=menu.importCheats;
        editor.savedResult=^(NSDictionary* result){
          weakSelf.navigationItem.prompt=NeoCheatBatchResult(result,weakSelf.localeIdentifier);
          [weakSelf reloadPatches];
        };
        if(menu.navigationController.topViewController==menu)[menu.navigationController pushViewController:editor animated:YES];
      });});return;
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.overrideUserInterfaceStyle=UIUserInterfaceStyleDark;
  self.navigationController.overrideUserInterfaceStyle=UIUserInterfaceStyleDark;
  self.view.backgroundColor=UIColor.systemGroupedBackgroundColor;
  self.tableView.backgroundColor=UIColor.systemGroupedBackgroundColor;
  self.tableView.separatorStyle = UITableViewCellSeparatorStyleSingleLine;
  self.tableView.separatorColor = [UIColor.separatorColor colorWithAlphaComponent:0.35];
  self.tableView.sectionHeaderTopPadding = 12;
  self.tableView.rowHeight = UITableViewAutomaticDimension;
  self.tableView.estimatedRowHeight = 56;
  self.navigationController.navigationBar.prefersLargeTitles = NO;
  self.navigationController.navigationBar.tintColor = UIColor.systemIndigoColor;
  self.navigationController.navigationBar.standardAppearance = ARMSX2MenuNavigationAppearance();
  self.navigationController.navigationBar.scrollEdgeAppearance =
      self.navigationController.navigationBar.standardAppearance;
  self.navigationItem.backButtonTitle = ARMSX2MenuText(@"Back", @"Retour");
  if (self.page == ARMSX2MenuRoot)
    self.title = self.gameTitle.length ? self.gameTitle : @"ARMSX2";
  self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
      initWithTitle:ARMSX2MenuText(@"Resume Game", @"Reprendre le jeu")
      style:UIBarButtonItemStyleDone target:self action:@selector(resumePressed)];
  if (self.page==ARMSX2MenuShaders) {
    UISearchController* search=[[UISearchController alloc] initWithSearchResultsController:nil];
    search.obscuresBackgroundDuringPresentation=NO;
    search.hidesNavigationBarDuringPresentation=NO;
    search.automaticallyShowsCancelButton=NO;
    search.searchResultsUpdater=self;
    search.searchBar.placeholder=ARMSX2MenuText(@"Search shaders",@"Rechercher un shader");
    self.navigationItem.searchController=search;
    self.navigationItem.hidesSearchBarWhenScrolling=NO;
    self.definesPresentationContext=YES;
    [self updateShaderFilter];
  }
  if(self.page==ARMSX2MenuCheats) {
    UIBarButtonItem* file=[[UIBarButtonItem alloc] initWithTitle:NeoCheatText(@"importFile",self.localeIdentifier)
        style:UIBarButtonItemStylePlain target:self action:@selector(importCheatFilePressed)];
    file.accessibilityIdentifier=@"cheatImportFromMenu";
    self.navigationItem.rightBarButtonItems=self.navigationItem.rightBarButtonItem?@[self.navigationItem.rightBarButtonItem,file]:@[file];
  }
}

- (void)viewWillAppear:(BOOL)animated {
  [super viewWillAppear:animated];
  [self reloadSnapshot];
}

- (void)reloadSnapshot {
  if (self.loading || !self.readSnapshot) return;
  self.loading = YES;
  self.navigationItem.rightBarButtonItem.enabled = NO;
  __weak Armsx2SessionMenu* weakSelf = self;
  self.readSnapshot(^(NSDictionary<NSString*, id>* snapshot) {
    ARMSX2MenuOnMain(^{
      Armsx2SessionMenu* menu = weakSelf;
      if (!menu) return;
      menu.loading = NO;
      menu.snapshot = [snapshot isKindOfClass:NSDictionary.class] ? snapshot : @{};
      [menu updateShaderFilter];
      menu.navigationItem.rightBarButtonItem.enabled = YES;
      [menu.tableView reloadData];
    });
  });
}

- (void)updateShaderFilter {
  if (self.page!=ARMSX2MenuShaders) return;
  NSArray* presets=self.snapshot[@"graphicsAssets"][@"presets"];
  if (![presets isKindOfClass:NSArray.class]) presets=@[];
  NSString* query=[self.navigationItem.searchController.searchBar.text ?: @""
      stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  self.visibleShaderPresets=query.length ?
      [presets filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"name CONTAINS[cd] %@",query]] : presets;
}

- (void)updateSearchResultsForSearchController:(UISearchController*)search {
  [self updateShaderFilter];
  [self.tableView reloadData];
}

- (void)reloadGraphicsHacks {
  if (self.graphicsHacksLoading || !self.readGraphicsHacks) return;
  self.graphicsHacksLoading=YES;
  __weak Armsx2SessionMenu* weakSelf=self;
  self.readGraphicsHacks(^(NSDictionary<NSString*, id>* state){
    ARMSX2MenuOnMain(^{
      Armsx2SessionMenu* menu=weakSelf;
      if (!menu) return;
      menu.graphicsHacksLoading=NO;
      menu.graphicsHacks=[state isKindOfClass:NSDictionary.class] ? state : @{};
      [menu.tableView reloadData];
    });
  });
}

- (void)reloadGraphicsSettings {
  if (self.graphicsSettingsLoading || !self.readGraphicsSettings) return;
  self.graphicsSettingsLoading = YES;
  __weak Armsx2SessionMenu* weakSelf = self;
  self.readGraphicsSettings(^(NSDictionary<NSString*, id>* state) {
    ARMSX2MenuOnMain(^{
      Armsx2SessionMenu* menu = weakSelf;
      if (!menu) return;
      menu.graphicsSettingsLoading = NO;
      menu.graphicsSettings = [state isKindOfClass:NSDictionary.class] ? state : @{};
      [menu.tableView reloadData];
    });
  });
}

- (void)reloadPatches {
  if (self.patchesLoading || !self.readPatches) return;
  self.patchesLoading=YES;
  __weak Armsx2SessionMenu* weakSelf=self;
  self.readPatches(^(NSDictionary<NSString*, id>* state){
    ARMSX2MenuOnMain(^{
      Armsx2SessionMenu* menu=weakSelf;
      if (!menu) return;
      menu.patchesLoading=NO;
      NSMutableDictionary* patches=[state isKindOfClass:NSDictionary.class] ? [state mutableCopy] : [NSMutableDictionary dictionary];
      NSMutableArray* graphics=[NSMutableArray array];for(NSDictionary* item in state[@"items"])if(![item[@"cheat"] boolValue])[graphics addObject:item];
      patches[@"items"]=graphics;menu.patches=patches;
      [menu.tableView reloadData];
    });
  });
}

- (Armsx2SessionMenu*)child:(ARMSX2MenuPage)page title:(NSString*)title {
  Armsx2SessionMenu* child = [Armsx2SessionMenu new];
  child.page = page;
  child.title = title;
  child.gameTitle = self.gameTitle;
  child.localeIdentifier = self.localeIdentifier;
  child.snapshot = self.snapshot;
  child.readSnapshot = self.readSnapshot;
  child.performCommand = self.performCommand;
  child.readGraphicsHacks = self.readGraphicsHacks;
  child.performGraphicsHack = self.performGraphicsHack;
  child.graphicsHacks = self.graphicsHacks;
  child.readGraphicsSettings = self.readGraphicsSettings;
  child.performGraphicsSetting = self.performGraphicsSetting;
  child.graphicsSettings = self.graphicsSettings;
  child.readPatches = self.readPatches;
  child.importCheats = self.importCheats;
  child.performPatchCommand = self.performPatchCommand;
  child.patches = self.patches;
  child.textureHost = self.textureHost;
  child.makeTranslationSettings = self.makeTranslationSettings;
  child.readTranslationSummary = self.readTranslationSummary;
  child.achievementsTitle = self.achievementsTitle;
  child.makeAchievementsList = self.makeAchievementsList;
  child.readAchievementsSummary = self.readAchievementsSummary;
  child.resumeGame = self.resumeGame;
  child.quitGame = self.quitGame;
  return child;
}

// Blending accuracy (Build 482): the engine reports the layers and the only
// levels it distinguishes on iPhone; the menu never adds a level of its own.
- (NSDictionary*)blending {
  NSDictionary* blending = self.snapshot[@"blending"];
  return [blending isKindOfClass:NSDictionary.class] ? blending : @{};
}

- (NSArray<NSNumber*>*)blendingLevels {
  NSArray* levels = [self blending][@"levels"];
  if (![levels isKindOfClass:NSArray.class]) return @[];
  NSMutableArray<NSNumber*>* numbers = [NSMutableArray array];
  for (id level in levels)
    if ([level isKindOfClass:NSNumber.class]) [numbers addObject:level];
  return numbers;
}

- (NSString*)blendingLevelName:(NSInteger)level {
  // AccBlendLevel names of the pinned engine. Medium is reported when an INI
  // already holds it, never offered: it renders like Basic on iPhone.
  switch (level) {
    case 0: return ARMSX2MenuText(@"Minimum", @"Minimum");
    case 1: return ARMSX2MenuText(@"Basic", @"Basique");
    case 2: return ARMSX2MenuText(@"Medium", @"Moyenne");
    case 3: return ARMSX2MenuText(@"High", @"Élevée");
    case 4: return ARMSX2MenuText(@"Full", @"Complet");
    case 5: return ARMSX2MenuText(@"Maximum", @"Maximum");
    default: return ARMSX2MenuText(@"Automatic", @"Automatique");
  }
}

- (NSString*)blendingOriginText {
  NSDictionary* blending = [self blending];
  if (ARMSX2MenuInteger(blending[@"game"], -1) >= 0)
    return ARMSX2MenuText(@"Set for this game", @"Réglée pour ce jeu");
  if (ARMSX2MenuInteger(blending[@"effective"], 1) != ARMSX2MenuInteger(blending[@"global"], 1))
    return ARMSX2MenuText(@"Adjusted by the ARMSX2/GameDB profile for this game",
                          @"Ajustée par le profil ARMSX2/GameDB pour ce jeu");
  return ARMSX2MenuText(@"Default for all PS2 games", @"Valeur par défaut de tous les jeux PS2");
}

- (NSArray<NSDictionary*>*)metalVulkanSections {
  return @[
    @{
      @"en": @"Graphics Renderer & Frame Pacing",
      @"fr": @"Moteur graphique & Synchronisation",
      @"keys": @[
        @"Renderer", @"GSSplitChoice", @"SynchronousMTGS", @"VsyncEnable",
        @"DisableMailboxPresentation", @"VsyncQueueSize", @"SkipDuplicateFrames",
        @"SyncToHostRefreshRate",
      ],
    },
    @{
      @"en": @"Resolution & Metal Upscaling",
      @"fr": @"Résolution & Upscaling Metal",
      @"keys": @[
        @"upscale_multiplier", @"ExtendedUpscalingMultipliers", @"Upscaler",
        @"MetalFXQuality", @"TextureUpscale", @"IntegerScaling", @"TrimUpscaledEdges",
      ],
    },
    @{
      @"en": @"Texture Filtering & Post-Processing",
      @"fr": @"Filtrage & Post-traitement",
      @"keys": @[
        @"filter", @"TriFilter", @"MaxAnisotropy", @"hw_mipmap", @"fxaa",
        @"CASMode", @"CASSharpness", @"FSRSharpness", @"SGSRSharpness", @"TVShader",
      ],
    },
    @{
      @"en": @"Metal / Vulkan Pipeline & Accuracy",
      @"fr": @"Pipeline Metal / Vulkan & Précision",
      @"keys": @[
        @"accurate_blending_unit", @"dithering_ps2", @"HWAccurateAlphaTest", @"HWAA1",
        @"HWDownloadMode", @"texture_preloading", @"HWSpinGPUForReadbacks",
        @"HWSpinCPUForReadbacks", @"DisableShaderCache", @"PrecompilePipelines",
        @"DisableFramebufferFetch", @"CoalesceRenderPasses", @"DisableVertexShaderExpand",
        @"HWROV", @"HWROVBarriersVK", @"OverrideTextureBarriers", @"DepthFeedbackMode",
      ],
    },
    @{
      @"en": @"Display & PCRTC",
      @"fr": @"Affichage & PCRTC",
      @"keys": @[
        @"AspectRatio", @"FMVAspectRatioSwitch", @"DisplayRotation", @"deinterlace_mode",
        @"linear_present_mode", @"pcrtc_offsets", @"pcrtc_overscan", @"pcrtc_antiblur",
        @"disable_interlace_offset", @"movie_comb_deinterlace",
      ],
    },
    @{
      @"en": @"Shade Boost",
      @"fr": @"Shade Boost",
      @"keys": @[
        @"ShadeBoost", @"ShadeBoost_Brightness", @"ShadeBoost_Contrast",
        @"ShadeBoost_Saturation", @"ShadeBoost_Gamma",
      ],
    },
    @{
      @"en": @"Advanced Upscaling & Software Fixes",
      @"fr": @"Corrections avancées & Logiciel",
      @"keys": @[
        @"UserHacks_HalfPixelOffset", @"UserHacks_round_sprite_offset",
        @"UserHacks_TextureInsideRt", @"UserHacks_Limit24BitDepth",
        @"UserHacks_native_scaling", @"UserHacks_CPUCLUTRender",
        @"UserHacks_GPUTargetCLUTMode", @"UserHacks_BilinearHack",
        @"UserHacks_CPUSpriteRenderBW", @"UserHacks_CPUSpriteRenderLevel",
        @"UserHacks_TCOffsetX", @"UserHacks_TCOffsetY",
        @"UserHacks_SkipDraw_Start", @"UserHacks_SkipDraw_End",
        @"UserHacks_AutoFlushLevel", @"extrathreads", @"autoflush_sw", @"mipmap",
      ],
    },
  ];
}

- (NSString*)metalSettingTitle:(NSString*)key {
  NSDictionary<NSString*, NSArray<NSString*>*>* labels = @{
    @"Renderer": @[@"Graphics Renderer", @"Moteur graphique"],
    @"GSSplitChoice": @[@"GS Split Thread", @"Thread GS séparé"],
    @"SynchronousMTGS": @[@"Synchronous MTGS", @"MTGS synchrone"],
    @"VsyncEnable": @[@"VSync", @"VSync"],
    @"DisableMailboxPresentation": @[@"Disable Mailbox Presentation", @"Désactiver présentation Mailbox"],
    @"VsyncQueueSize": @[@"VSync Queue Size", @"Taille de file VSync"],
    @"SkipDuplicateFrames": @[@"Skip Duplicate Frames", @"Ignorer les images dupliquées"],
    @"SyncToHostRefreshRate": @[@"Sync to Host Refresh Rate", @"Synchroniser la fréquence écran"],
    @"upscale_multiplier": @[@"Internal Resolution", @"Résolution interne"],
    @"ExtendedUpscalingMultipliers": @[@"Extended Multipliers", @"Multiplicateurs étendus"],
    @"Upscaler": @[@"Upscaler (MetalFX / FSR / SGSR)", @"Upscaler (MetalFX / FSR / SGSR)"],
    @"MetalFXQuality": @[@"MetalFX Quality", @"Qualité MetalFX"],
    @"TextureUpscale": @[@"RAISR Texture Upscaling", @"Upscaling textures RAISR"],
    @"IntegerScaling": @[@"Integer Scaling", @"Mise à l’échelle entière"],
    @"TrimUpscaledEdges": @[@"Trim Upscaled Edges", @"Rogner les bords upscalés"],
    @"filter": @[@"Bilinear Filtering", @"Filtrage bilinéaire"],
    @"TriFilter": @[@"Trilinear Filtering", @"Filtrage trilinéaire"],
    @"MaxAnisotropy": @[@"Anisotropic Filtering", @"Filtrage anisotrope"],
    @"hw_mipmap": @[@"Hardware Mipmapping", @"Mipmapping matériel"],
    @"fxaa": @[@"FXAA Anti-Aliasing", @"Anti-aliasing FXAA"],
    @"CASMode": @[@"CAS Sharpening Mode", @"Mode netteté CAS"],
    @"CASSharpness": @[@"CAS Sharpness", @"Netteté CAS"],
    @"FSRSharpness": @[@"FSR 1 Sharpness", @"Netteté FSR 1"],
    @"SGSRSharpness": @[@"SGSR Sharpness", @"Netteté SGSR"],
    @"TVShader": @[@"TV Shader", @"Shader TV"],
    @"accurate_blending_unit": @[@"Blending Accuracy", @"Précision du blending"],
    @"dithering_ps2": @[@"PS2 Dithering", @"Tramage PS2"],
    @"HWAccurateAlphaTest": @[@"Accurate Alpha Test", @"Test alpha précis"],
    @"HWAA1": @[@"Hardware AA1 Anti-Aliasing", @"Anti-aliasing AA1 matériel"],
    @"HWDownloadMode": @[@"Hardware Download Mode", @"Mode de téléchargement GPU"],
    @"texture_preloading": @[@"Texture Preloading", @"Préchargement des textures"],
    @"HWSpinGPUForReadbacks": @[@"Spin GPU During Readbacks", @"Spin GPU pour les readbacks"],
    @"HWSpinCPUForReadbacks": @[@"Spin CPU During Readbacks", @"Spin CPU pour les readbacks"],
    @"DisableShaderCache": @[@"Disable Shader Cache", @"Désactiver le cache de shaders"],
    @"PrecompilePipelines": @[@"Precompile Metal/Vulkan Pipelines", @"Précompiler les pipelines"],
    @"DisableFramebufferFetch": @[@"Disable Framebuffer Fetch", @"Désactiver Framebuffer Fetch"],
    @"CoalesceRenderPasses": @[@"Coalesce Render Passes", @"Fusionner les passes de rendu"],
    @"DisableVertexShaderExpand": @[@"Disable Vertex Shader Expand", @"Désactiver Vertex Shader Expand"],
    @"HWROV": @[@"Rasterizer Order Views (ROV)", @"Rasterizer Order Views (ROV)"],
    @"HWROVBarriersVK": @[@"Vulkan ROV Barriers", @"Barrières ROV Vulkan"],
    @"OverrideTextureBarriers": @[@"Override Texture Barriers", @"Forcer les barrières de textures"],
    @"DepthFeedbackMode": @[@"Depth Feedback Mode", @"Mode retour de profondeur"],
    @"AspectRatio": @[@"Aspect Ratio", @"Format d’écran"],
    @"FMVAspectRatioSwitch": @[@"FMV Aspect Ratio Switch", @"Format des cinématiques FMV"],
    @"DisplayRotation": @[@"Display Rotation", @"Rotation de l’écran"],
    @"deinterlace_mode": @[@"Deinterlacing", @"Désentrelacement"],
    @"linear_present_mode": @[@"Bilinear Present", @"Présentation bilinéaire"],
    @"pcrtc_offsets": @[@"PCRTC Offsets", @"Décalages PCRTC"],
    @"pcrtc_overscan": @[@"PCRTC Overscan", @"Surbalayage PCRTC"],
    @"pcrtc_antiblur": @[@"PCRTC Anti-Blur", @"Anti-flou PCRTC"],
    @"disable_interlace_offset": @[@"Disable Interlace Offset", @"Désactiver le décalage entrelacé"],
    @"movie_comb_deinterlace": @[@"Movie Comb Deinterlace", @"Désentrelacement peigne vidéo"],
    @"ShadeBoost": @[@"Enable Shade Boost", @"Activer Shade Boost"],
    @"ShadeBoost_Brightness": @[@"Brightness", @"Luminosité"],
    @"ShadeBoost_Contrast": @[@"Contrast", @"Contraste"],
    @"ShadeBoost_Saturation": @[@"Saturation", @"Saturation"],
    @"ShadeBoost_Gamma": @[@"Gamma", @"Gamma"],
    @"UserHacks_HalfPixelOffset": @[@"Half-Pixel Offset", @"Décalage demi-pixel"],
    @"UserHacks_round_sprite_offset": @[@"Round Sprite", @"Arrondi des sprites"],
    @"UserHacks_TextureInsideRt": @[@"Texture Inside RT", @"Texture dans Render Target"],
    @"UserHacks_Limit24BitDepth": @[@"Limit 24-Bit Depth", @"Limiter profondeur 24 bits"],
    @"UserHacks_native_scaling": @[@"Native Scaling", @"Mise à l’échelle native"],
    @"UserHacks_CPUCLUTRender": @[@"CPU CLUT Render", @"Rendu CLUT CPU"],
    @"UserHacks_GPUTargetCLUTMode": @[@"GPU Target CLUT Mode", @"Mode CLUT cible GPU"],
    @"UserHacks_BilinearHack": @[@"Bilinear Upscale Hack", @"Correctif bilinéaire"],
    @"UserHacks_CPUSpriteRenderBW": @[@"CPU Sprite Render Size", @"Taille rendu sprites CPU"],
    @"UserHacks_CPUSpriteRenderLevel": @[@"CPU Sprite Render Level", @"Niveau rendu sprites CPU"],
    @"UserHacks_TCOffsetX": @[@"TC Offset X", @"Décalage TC X"],
    @"UserHacks_TCOffsetY": @[@"TC Offset Y", @"Décalage TC Y"],
    @"UserHacks_SkipDraw_Start": @[@"SkipDraw Start", @"SkipDraw début"],
    @"UserHacks_SkipDraw_End": @[@"SkipDraw End", @"SkipDraw fin"],
    @"UserHacks_AutoFlushLevel": @[@"Auto Flush Level", @"Niveau Auto Flush"],
    @"extrathreads": @[@"Software Rendering Threads", @"Threads rendu logiciel"],
    @"autoflush_sw": @[@"Software Auto Flush", @"Auto Flush logiciel"],
    @"mipmap": @[@"Software Mipmapping", @"Mipmapping logiciel"],
  };
  NSArray<NSString*>* pair = labels[key];
  return pair ? ARMSX2MenuText(pair[0], pair[1]) : key;
}

- (NSArray<NSDictionary*>*)metalSettingChoices:(NSString*)key {
  const BOOL moltenVK = [self.graphicsSettings[@"moltenVKAvailable"] boolValue];
  const BOOL metalFX = [self.graphicsSettings[@"metalFXAvailable"] boolValue];
  if ([key isEqualToString:@"Renderer"]) {
    NSMutableArray* list = [NSMutableArray arrayWithObject:
        @{@"value": @"17", @"title": ARMSX2MenuText(@"Metal (Default)", @"Metal (Défaut)")}];
    if (moltenVK) {
      [list addObject:@{@"value": @"14", @"title": @"Vulkan (MoltenVK)"}];
    }
    [list addObject:@{@"value": @"13", @"title": ARMSX2MenuText(@"Software", @"Logiciel")}];
    return list;
  }
  if ([key isEqualToString:@"GSSplitChoice"]) {
    return @[
      @{@"value": @"0", @"title": ARMSX2MenuText(@"Auto", @"Automatique")},
      @{@"value": @"1", @"title": ARMSX2MenuText(@"On (Split Thread)", @"Activé (Thread séparé)")},
      @{@"value": @"2", @"title": ARMSX2MenuText(@"Off", @"Désactivé")},
    ];
  }
  if ([key isEqualToString:@"VsyncQueueSize"]) {
    return @[
      @{@"value": @"0", @"title": @"0"}, @{@"value": @"1", @"title": @"1"},
      @{@"value": @"2", @"title": @"2 (Défaut / Default)"}, @{@"value": @"3", @"title": @"3"},
      @{@"value": @"4", @"title": @"4"}, @{@"value": @"8", @"title": @"8"},
      @{@"value": @"16", @"title": @"16"},
    ];
  }
  if ([key isEqualToString:@"upscale_multiplier"]) {
    return @[
      @{@"value": @"0.5", @"title": @"0.5×"}, @{@"value": @"0.75", @"title": @"0.75×"},
      @{@"value": @"1", @"title": @"1× (Native)"}, @{@"value": @"1.5", @"title": @"1.5×"},
      @{@"value": @"2", @"title": @"2× (720p)"}, @{@"value": @"2.5", @"title": @"2.5×"},
      @{@"value": @"3", @"title": @"3× (1080p)"}, @{@"value": @"4", @"title": @"4× (1440p)"},
      @{@"value": @"5", @"title": @"5×"}, @{@"value": @"6", @"title": @"6× (4K)"},
      @{@"value": @"8", @"title": @"8×"},
    ];
  }
  if ([key isEqualToString:@"Upscaler"]) {
    NSString* mfxLabel = metalFX
        ? @"MetalFX Spatial (Metal)"
        : ARMSX2MenuText(@"MetalFX Spatial (Unsupported)", @"MetalFX Spatial (Non supporté)");
    return @[
      @{@"value": @"0", @"title": ARMSX2MenuText(@"Off (Bilinear)", @"Désactivé (Bilinéaire)")},
      @{@"value": @"1", @"title": mfxLabel},
      @{@"value": @"2", @"title": @"AMD FSR 1 (Vulkan)"},
      @{@"value": @"3", @"title": @"Snapdragon SGSR (Vulkan)"},
      @{@"value": @"4", @"title": @"Snapdragon SGSR Edge (Vulkan)"},
    ];
  }
  if ([key isEqualToString:@"MetalFXQuality"]) {
    return @[
      @{@"value": @"0", @"title": ARMSX2MenuText(@"Sharpest (100%)", @"Maximal (100 %)")},
      @{@"value": @"1", @"title": ARMSX2MenuText(@"Balanced (85%, Default)", @"Équilibré (85 %, Défaut)")},
      @{@"value": @"2", @"title": ARMSX2MenuText(@"Coolest (70%)", @"Économie (70 %)")},
    ];
  }
  if ([key isEqualToString:@"TextureUpscale"]) {
    return @[
      @{@"value": @"0", @"title": ARMSX2MenuText(@"Off", @"Désactivé")},
      @{@"value": @"1", @"title": @"RAISR 2×"},
      @{@"value": @"2", @"title": @"RAISR 4×"},
    ];
  }
  if ([key isEqualToString:@"filter"]) {
    return @[
      @{@"value": @"0", @"title": ARMSX2MenuText(@"Nearest", @"Plus proche")},
      @{@"value": @"1", @"title": ARMSX2MenuText(@"Bilinear (Forced)", @"Bilinéaire (Forcé)")},
      @{@"value": @"2", @"title": ARMSX2MenuText(@"Bilinear (PS2)", @"Bilinéaire (PS2)")},
      @{@"value": @"3", @"title": ARMSX2MenuText(@"Bilinear (Excl. Sprite)", @"Bilinéaire (Hors sprites)")},
    ];
  }
  if ([key isEqualToString:@"TriFilter"]) {
    return @[
      @{@"value": @"-1", @"title": ARMSX2MenuText(@"Automatic", @"Automatique")},
      @{@"value": @"0", @"title": ARMSX2MenuText(@"Off", @"Désactivé")},
      @{@"value": @"1", @"title": @"PS2"},
      @{@"value": @"2", @"title": ARMSX2MenuText(@"Forced", @"Forcé")},
    ];
  }
  if ([key isEqualToString:@"MaxAnisotropy"]) {
    return @[
      @{@"value": @"0", @"title": ARMSX2MenuText(@"Off", @"Désactivé")},
      @{@"value": @"2", @"title": @"2×"}, @{@"value": @"4", @"title": @"4×"},
      @{@"value": @"8", @"title": @"8×"}, @{@"value": @"16", @"title": @"16×"},
    ];
  }
  if ([key isEqualToString:@"CASMode"]) {
    return @[
      @{@"value": @"0", @"title": ARMSX2MenuText(@"Off", @"Désactivé")},
      @{@"value": @"1", @"title": ARMSX2MenuText(@"Sharpen Only", @"Netteté uniquement")},
      @{@"value": @"2", @"title": ARMSX2MenuText(@"Sharpen & Resize", @"Netteté et redimensionnement")},
    ];
  }
  if ([key isEqualToString:@"CASSharpness"] || [key isEqualToString:@"FSRSharpness"] ||
      [key isEqualToString:@"SGSRSharpness"]) {
    return @[
      @{@"value": @"0", @"title": @"0%"}, @{@"value": @"25", @"title": @"25%"},
      @{@"value": @"50", @"title": @"50%"}, @{@"value": @"75", @"title": @"75%"},
      @{@"value": @"100", @"title": @"100%"},
    ];
  }
  if ([key isEqualToString:@"TVShader"]) {
    return @[
      @{@"value": @"0", @"title": ARMSX2MenuText(@"Off", @"Désactivé")},
      @{@"value": @"1", @"title": @"Scanline"}, @{@"value": @"2", @"title": @"Diagonal"},
      @{@"value": @"3", @"title": @"Triangular"}, @{@"value": @"4", @"title": @"Wave"},
      @{@"value": @"5", @"title": @"Lottes CRT"}, @{@"value": @"6", @"title": @"4×RGSS"},
      @{@"value": @"7", @"title": @"N×AGSS"},
    ];
  }
  if ([key isEqualToString:@"accurate_blending_unit"]) {
    return @[
      @{@"value": @"0", @"title": [self blendingLevelName:0]},
      @{@"value": @"1", @"title": [self blendingLevelName:1]},
      @{@"value": @"2", @"title": [self blendingLevelName:2]},
      @{@"value": @"3", @"title": [self blendingLevelName:3]},
      @{@"value": @"4", @"title": [self blendingLevelName:4]},
      @{@"value": @"5", @"title": [self blendingLevelName:5]},
    ];
  }
  if ([key isEqualToString:@"dithering_ps2"]) {
    return @[
      @{@"value": @"0", @"title": ARMSX2MenuText(@"Off", @"Désactivé")},
      @{@"value": @"1", @"title": ARMSX2MenuText(@"Unscaled", @"Non mis à l’échelle")},
      @{@"value": @"2", @"title": ARMSX2MenuText(@"Scaled (Default)", @"Mis à l’échelle (Défaut)")},
    ];
  }
  if ([key isEqualToString:@"HWDownloadMode"]) {
    return @[
      @{@"value": @"0", @"title": ARMSX2MenuText(@"Accurate (Default)", @"Précis (Défaut)")},
      @{@"value": @"1", @"title": ARMSX2MenuText(@"Force Full", @"Complet forcé")},
      @{@"value": @"2", @"title": ARMSX2MenuText(@"No Readbacks", @"Sans readbacks")},
      @{@"value": @"3", @"title": ARMSX2MenuText(@"Unsynchronized", @"Non synchronisé")},
      @{@"value": @"4", @"title": ARMSX2MenuText(@"Disabled", @"Désactivé")},
      @{@"value": @"5", @"title": ARMSX2MenuText(@"Asynchronous", @"Asynchrone")},
    ];
  }
  if ([key isEqualToString:@"texture_preloading"]) {
    return @[
      @{@"value": @"0", @"title": ARMSX2MenuText(@"None", @"Aucun")},
      @{@"value": @"1", @"title": ARMSX2MenuText(@"Partial", @"Partiel")},
      @{@"value": @"2", @"title": ARMSX2MenuText(@"Full (Hash Cache)", @"Complet (Cache de hash)")},
    ];
  }
  if ([key isEqualToString:@"OverrideTextureBarriers"]) {
    return @[
      @{@"value": @"-1", @"title": ARMSX2MenuText(@"Automatic", @"Automatique")},
      @{@"value": @"0", @"title": ARMSX2MenuText(@"Off", @"Désactivé")},
      @{@"value": @"1", @"title": ARMSX2MenuText(@"On", @"Activé")},
    ];
  }
  if ([key isEqualToString:@"DepthFeedbackMode"]) {
    return @[
      @{@"value": @"0", @"title": ARMSX2MenuText(@"None", @"Aucun")},
      @{@"value": @"1", @"title": ARMSX2MenuText(@"Automatic", @"Automatique")},
      @{@"value": @"2", @"title": @"Depth"},
      @{@"value": @"3", @"title": @"Depth as Render Target"},
    ];
  }
  if ([key isEqualToString:@"AspectRatio"]) {
    return @[
      @{@"value": @"Auto 4:3/3:2", @"title": ARMSX2MenuText(@"Auto 4:3/3:2", @"Auto 4:3/3:2")},
      @{@"value": @"4:3", @"title": @"4:3"}, @{@"value": @"16:9", @"title": @"16:9"},
      @{@"value": @"10:7", @"title": @"10:7"}, @{@"value": @"21:9", @"title": @"21:9"},
      @{@"value": @"20:9", @"title": @"20:9"}, @{@"value": @"19.5:9", @"title": @"19.5:9"},
      @{@"value": @"Stretch", @"title": ARMSX2MenuText(@"Stretch", @"Étendre")},
    ];
  }
  if ([key isEqualToString:@"FMVAspectRatioSwitch"]) {
    return @[
      @{@"value": @"Off", @"title": ARMSX2MenuText(@"Off", @"Désactivé")},
      @{@"value": @"Auto 4:3/3:2", @"title": @"Auto 4:3/3:2"},
      @{@"value": @"4:3", @"title": @"4:3"}, @{@"value": @"16:9", @"title": @"16:9"},
      @{@"value": @"10:7", @"title": @"10:7"}, @{@"value": @"21:9", @"title": @"21:9"},
    ];
  }
  if ([key isEqualToString:@"DisplayRotation"]) {
    return @[
      @{@"value": @"0", @"title": @"0°"}, @{@"value": @"90", @"title": @"90°"},
      @{@"value": @"180", @"title": @"180°"}, @{@"value": @"270", @"title": @"270°"},
    ];
  }
  if ([key isEqualToString:@"deinterlace_mode"]) {
    return @[
      @{@"value": @"0", @"title": ARMSX2MenuText(@"Automatic", @"Automatique")},
      @{@"value": @"1", @"title": ARMSX2MenuText(@"Off", @"Désactivé")},
      @{@"value": @"2", @"title": @"Weave (TFF)"}, @{@"value": @"3", @"title": @"Weave (BFF)"},
      @{@"value": @"4", @"title": @"Bob (TFF)"}, @{@"value": @"5", @"title": @"Bob (BFF)"},
      @{@"value": @"6", @"title": @"Blend (TFF)"}, @{@"value": @"7", @"title": @"Blend (BFF)"},
      @{@"value": @"8", @"title": @"Adaptive (TFF)"}, @{@"value": @"9", @"title": @"Adaptive (BFF)"},
    ];
  }
  if ([key isEqualToString:@"linear_present_mode"]) {
    return @[
      @{@"value": @"0", @"title": ARMSX2MenuText(@"Nearest", @"Plus proche")},
      @{@"value": @"1", @"title": ARMSX2MenuText(@"Bilinear Smooth", @"Bilinéaire lisse")},
      @{@"value": @"2", @"title": ARMSX2MenuText(@"Bilinear Sharp", @"Bilinéaire net")},
    ];
  }
  if ([key hasPrefix:@"ShadeBoost_"]) {
    return @[
      @{@"value": @"25", @"title": @"25"}, @{@"value": @"40", @"title": @"40"},
      @{@"value": @"50", @"title": @"50 (Défaut / Default)"},
      @{@"value": @"60", @"title": @"60"}, @{@"value": @"75", @"title": @"75"},
      @{@"value": @"90", @"title": @"90"},
    ];
  }
  if ([key isEqualToString:@"UserHacks_HalfPixelOffset"]) {
    return @[
      @{@"value": @"0", @"title": ARMSX2MenuText(@"Off", @"Désactivé")},
      @{@"value": @"1", @"title": @"Normal (Vertex)"}, @{@"value": @"2", @"title": @"Special (Texture)"},
      @{@"value": @"3", @"title": @"Special (Texture Agg.)"}, @{@"value": @"4", @"title": @"Align to Native"},
      @{@"value": @"5", @"title": @"Align to Native (Vertex)"},
    ];
  }
  if ([key isEqualToString:@"UserHacks_round_sprite_offset"] ||
      [key isEqualToString:@"UserHacks_TextureInsideRt"] ||
      [key isEqualToString:@"UserHacks_Limit24BitDepth"] ||
      [key isEqualToString:@"UserHacks_CPUCLUTRender"] ||
      [key isEqualToString:@"UserHacks_GPUTargetCLUTMode"] ||
      [key isEqualToString:@"UserHacks_BilinearHack"] ||
      [key isEqualToString:@"UserHacks_CPUSpriteRenderLevel"] ||
      [key isEqualToString:@"UserHacks_AutoFlushLevel"]) {
    return @[
      @{@"value": @"0", @"title": @"0"}, @{@"value": @"1", @"title": @"1"},
      @{@"value": @"2", @"title": @"2"},
    ];
  }
  if ([key isEqualToString:@"UserHacks_native_scaling"]) {
    return @[
      @{@"value": @"0", @"title": ARMSX2MenuText(@"Off", @"Désactivé")},
      @{@"value": @"1", @"title": @"Normal"}, @{@"value": @"2", @"title": @"Aggressive"},
      @{@"value": @"3", @"title": @"Normal + Upscale"}, @{@"value": @"4", @"title": @"Aggressive + Upscale"},
    ];
  }
  if ([key isEqualToString:@"UserHacks_CPUSpriteRenderBW"]) {
    return @[
      @{@"value": @"0", @"title": @"0"}, @{@"value": @"1", @"title": @"1"},
      @{@"value": @"2", @"title": @"2"}, @{@"value": @"4", @"title": @"4"},
      @{@"value": @"8", @"title": @"8"}, @{@"value": @"10", @"title": @"10"},
    ];
  }
  if ([key isEqualToString:@"UserHacks_TCOffsetX"] || [key isEqualToString:@"UserHacks_TCOffsetY"]) {
    return @[
      @{@"value": @"-500", @"title": @"-500"}, @{@"value": @"-250", @"title": @"-250"},
      @{@"value": @"0", @"title": @"0"}, @{@"value": @"250", @"title": @"250"},
      @{@"value": @"500", @"title": @"500"},
    ];
  }
  if ([key isEqualToString:@"UserHacks_SkipDraw_Start"] || [key isEqualToString:@"UserHacks_SkipDraw_End"]) {
    return @[
      @{@"value": @"0", @"title": @"0"}, @{@"value": @"1", @"title": @"1"},
      @{@"value": @"2", @"title": @"2"}, @{@"value": @"3", @"title": @"3"},
      @{@"value": @"5", @"title": @"5"}, @{@"value": @"10", @"title": @"10"},
    ];
  }
  if ([key isEqualToString:@"extrathreads"]) {
    return @[
      @{@"value": @"0", @"title": @"0"}, @{@"value": @"2", @"title": @"2"},
      @{@"value": @"4", @"title": @"4"}, @{@"value": @"6", @"title": @"6"},
      @{@"value": @"8", @"title": @"8"},
    ];
  }
  return @[];
}

- (NSString*)metalSettingDisplayValue:(NSString*)key {
  const NeoARMSX2MetalSettingSpec* spec = NeoARMSX2FindMetalSetting(key.UTF8String);
  NSDictionary* effective = [self.graphicsSettings[@"effective"] isKindOfClass:NSDictionary.class]
      ? self.graphicsSettings[@"effective"] : @{};
  id raw = effective[key];
  if (!spec) return @"";
  if (spec->type == NeoARMSX2SettingType::Bool) {
    const BOOL on = [raw isKindOfClass:NSNumber.class] ? [raw boolValue] : (spec->default_int != 0);
    return on ? ARMSX2MenuText(@"On", @"Activé") : ARMSX2MenuText(@"Off", @"Désactivé");
  }
  NSString* rawStr = nil;
  if ([raw isKindOfClass:NSString.class]) rawStr = raw;
  else if ([raw isKindOfClass:NSNumber.class]) {
    rawStr = spec->type == NeoARMSX2SettingType::Float
        ? [NSString stringWithFormat:@"%g", [raw floatValue]]
        : [NSString stringWithFormat:@"%d", [raw intValue]];
  } else if (spec->type == NeoARMSX2SettingType::Float) {
    rawStr = [NSString stringWithFormat:@"%g", spec->default_float];
  } else if (spec->type == NeoARMSX2SettingType::String) {
    rawStr = spec->default_str ? [NSString stringWithUTF8String:spec->default_str] : @"";
  } else {
    rawStr = [NSString stringWithFormat:@"%d", spec->default_int];
  }
  for (NSDictionary* choice in [self metalSettingChoices:key]) {
    if ([choice[@"value"] isEqualToString:rawStr]) {
      NSString* label = choice[@"title"];
      if ([key isEqualToString:@"Renderer"]) {
        const NSInteger active = ARMSX2MenuInteger(self.graphicsSettings[@"activeRenderer"], NEO_ARMSX2_RENDERER_METAL);
        const NSInteger configured = ARMSX2MenuInteger(self.graphicsSettings[@"configuredRenderer"], NEO_ARMSX2_RENDERER_METAL);
        if (active != configured) {
          return [NSString stringWithFormat:@"%@ · %@", label,
              ARMSX2MenuText(@"Next launch", @"Au prochain lancement")];
        }
      }
      return label;
    }
  }
  return rawStr;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView*)tableView {
  if (self.page == ARMSX2MenuBlending) return 2;
  if (self.page == ARMSX2MenuMetalVulkan) return [self metalVulkanSections].count;
  return 1;
}

- (NSString*)tableView:(UITableView*)tableView titleForHeaderInSection:(NSInteger)section {
  if (self.page == ARMSX2MenuMetalVulkan) {
    NSArray<NSDictionary*>* sections = [self metalVulkanSections];
    if (section >= 0 && section < (NSInteger)sections.count) {
      return ARMSX2MenuText(sections[section][@"en"], sections[section][@"fr"]);
    }
    return nil;
  }
  if (self.page != ARMSX2MenuBlending) return nil;
  return section == 0 ? ARMSX2MenuText(@"This game", @"Ce jeu")
                      : ARMSX2MenuText(@"Default for all PS2 games", @"Valeur par défaut de tous les jeux PS2");
}

- (void)resumePressed {
  if (!self.loading && self.resumeGame) self.resumeGame();
}

- (NSInteger)tableView:(UITableView*)tableView numberOfRowsInSection:(NSInteger)section {
  switch (self.page) {
    case ARMSX2MenuRoot: return self.rootKeys.count;
    case ARMSX2MenuGraphics: return self.snapshot.count ? 9 : 0;
    case ARMSX2MenuBlending: {
      const NSInteger levels = (NSInteger)[self blendingLevels].count;
      return levels ? (section == 0 ? levels + 1 : levels) : 0;
    }
    case ARMSX2MenuShaders: return [self.snapshot[@"graphicsAssets"][@"supported"] boolValue]
        ? 2 + self.visibleShaderPresets.count : 0;
    case ARMSX2MenuMetalVulkan: {
      NSArray<NSDictionary*>* sections = [self metalVulkanSections];
      if (!self.graphicsSettings.count || section < 0 || section >= (NSInteger)sections.count) return 0;
      NSArray* keys = sections[section][@"keys"];
      return [keys isKindOfClass:NSArray.class] ? keys.count : 0;
    }
    case ARMSX2MenuGraphicsHacks:
      return [self.graphicsHacks[@"items"] isKindOfClass:NSArray.class]
          ? [self.graphicsHacks[@"items"] count] : 0;
    case ARMSX2MenuCheats: return self.snapshot.count ? 5 : 0;
    case ARMSX2MenuPatches:
      return [self.patches[@"items"] isKindOfClass:NSArray.class]
          ? [self.patches[@"items"] count] : 0;
    case ARMSX2MenuControls: return self.snapshot.count ? 1 : 0;
    case ARMSX2MenuTouchControls: return self.snapshot.count ? 2 : 0;
    case ARMSX2MenuSaveStates:
    case ARMSX2MenuLoadStates: return self.snapshot.count ? 5 : 0;
  }
}

- (NSString*)tableView:(UITableView*)tableView titleForFooterInSection:(NSInteger)section {
  if (self.page == ARMSX2MenuBlending) {
    NSDictionary* blending = [self blending];
    if (![self blendingLevels].count)
      return ARMSX2MenuText(@"Blending accuracy is unavailable for this session.",
                            @"La précision du blending n’est pas disponible pour cette session.");
    if (section == 0) {
      NSString* status = [NSString stringWithFormat:ARMSX2MenuText(@"Effective now: %@", @"Appliquée actuellement : %@"),
          [self blendingLevelName:ARMSX2MenuInteger(blending[@"effective"], 1)]];
      status = [status stringByAppendingFormat:@" · %@", [self blendingOriginText]];
      const NSInteger recommended = ARMSX2MenuInteger(blending[@"gamedbRecommended"], -1);
      if (recommended >= 0)
        status = [status stringByAppendingFormat:@"\n%@", [NSString stringWithFormat:
            ARMSX2MenuText(@"GameDB recommends %@ for this game", @"GameDB recommande %@ pour ce jeu"),
            [self blendingLevelName:recommended]]];
      if (self.stateMessage.length) status = [status stringByAppendingFormat:@"\n%@", self.stateMessage];
      return status;
    }
    return ARMSX2MenuText(@"Higher blending accuracy can fix some effects (transparency, shadows, glows) but increases the GPU load and lowers performance. Changes apply immediately to the running game. Automatic follows the default for all PS2 games; the ARMSX2/GameDB profile may raise or lower it for a known game.",
                          @"Une précision du blending plus élevée peut corriger certains effets (transparences, ombres, halos) mais augmente la charge du GPU et réduit les performances. Les changements s’appliquent immédiatement au jeu en cours. Automatique suit la valeur par défaut de tous les jeux PS2 ; le profil ARMSX2/GameDB peut la relever ou l’abaisser pour un jeu connu.");
  }
  if (self.page == ARMSX2MenuGraphics)
    return ARMSX2MenuText(@"Per-game graphics settings are applied live. Advanced hacks keep ARMSX2/GameDB automatic behavior unless explicitly overridden.",
                          @"Les réglages graphiques par jeu sont appliqués en direct. Les hacks avancés conservent le comportement automatique ARMSX2/GameDB sauf remplacement explicite.");
  if (self.page == ARMSX2MenuShaders) {
    NSString* help=ARMSX2MenuText(@"Choose a bundled shader or download the RetroArch pack (about 54 MB). Selection is saved per game. Resume to see the effect; reopen this menu for renderer errors.",
        @"Choisissez un shader intégré ou téléchargez le pack RetroArch (environ 54 Mo). Le choix est enregistré par jeu. Reprenez pour voir l’effet ; rouvrez ce menu pour les erreurs de rendu.");
    NSString* failure=self.snapshot[@"graphicsAssets"][@"shaderError"];
    if (self.stateMessage.length) {
      NSString* prefix=self.stateFailed ? ARMSX2MenuText(@"ARMSX2 setting failed",@"Réglage ARMSX2 impossible") : @"";
      help=[help stringByAppendingFormat:@"\n%@%@%@",prefix,prefix.length ? @"\n" : @"",self.stateMessage];
    }
    if (failure.length) help=[help stringByAppendingFormat:@"\n%@\n%@",
        ARMSX2MenuText(@"ARMSX2 setting failed",@"Réglage ARMSX2 impossible"),failure];
    return help;
  }
  if (self.page == ARMSX2MenuGraphicsHacks)
    return ARMSX2MenuText(@"Automatic removes this game's override and returns control to ARMSX2/GameDB.",
                          @"Automatique supprime le réglage propre à ce jeu et rend le contrôle à ARMSX2/GameDB.");
  if (self.page == ARMSX2MenuMetalVulkan) {
    if (section == 0) {
      NSString* note = ARMSX2MenuText(
          @"Metal is the default renderer. Switching between Metal, Vulkan (MoltenVK) and Software or changing pipeline flags applies on the next launch. Live options apply immediately.",
          @"Metal est le moteur par défaut. Basculer entre Metal, Vulkan (MoltenVK) et Logiciel ou modifier les drapeaux de pipeline s’applique au prochain lancement. Les autres options s’appliquent en direct.");
      if (self.stateMessage.length) note = [note stringByAppendingFormat:@"\n%@", self.stateMessage];
      return note;
    }
    return nil;
  }
  if (self.page == ARMSX2MenuCheats)
    return ARMSX2MenuText(@"ARMSX2 already ships the PCSX2 patch catalogue. Available patches are matched to the current game's serial and CRC; no guessed patch is applied. Hardcore RetroAchievements can disable cheats and save-state features.",
                          @"ARMSX2 embarque déjà le catalogue de patches PCSX2. Les patches disponibles sont associés au numéro de série et au CRC du jeu courant ; aucun patch n’est deviné. Le mode Hardcore de RetroAchievements peut désactiver les cheats et certaines fonctions de save state.");
  if (self.page == ARMSX2MenuPatches) {
    if (self.patchesLoading) return ARMSX2MenuText(@"Loading…", @"Chargement…");
    if (![self.patches[@"available"] boolValue])
      return ARMSX2MenuText(@"The patch catalogue could not be read. Reopen this menu to retry.",
                           @"Impossible de lire les patches. Rouvrez ce menu pour réessayer.");
    NSString* summary=[NSString stringWithFormat:ARMSX2MenuText(
        @"%@ · CRC %@\nActive: %@ patches, %@ cheats.",
        @"%@ · CRC %@\nActifs : %@ patches, %@ cheats."),
        self.patches[@"serial"] ?: @"", self.patches[@"crc"] ?: @"",
        self.patches[@"activePatches"] ?: @0, self.patches[@"activeCheats"] ?: @0];
    NSString* help=ARMSX2MenuText(
        @"Named entries can be selected individually. Unlabelled PNACH commands are handled automatically by ARMSX2. Startup-only codes require restarting the game. Hardcore may block activation.",
        @"Les entrées nommées se sélectionnent individuellement. ARMSX2 gère automatiquement les commandes PNACH sans nom. Les codes appliqués uniquement au démarrage nécessitent de relancer le jeu. Le mode Hardcore peut bloquer leur activation.");
    return [NSString stringWithFormat:@"%@\n\n%@",summary,help];
  }
  if (self.page == ARMSX2MenuControls)
    return ARMSX2MenuText(@"Choose whether RewindBox's PS2 touch overlay is visible.",
                          @"Choisissez si les commandes tactiles PS2 de RewindBox sont visibles.");
  if (self.page == ARMSX2MenuTouchControls) return [self touchText:@"hideWithControllerHelp"];
  if ((self.page == ARMSX2MenuSaveStates || self.page == ARMSX2MenuLoadStates) &&
      self.stateMessage.length)
    return self.stateMessage;
  return nil;
}

- (NSString*)aspectTitle:(NSInteger)value {
  NSArray* names = @[ARMSX2MenuText(@"Auto", @"Auto"), @"4:3", @"16:9", @"10:7",
                     ARMSX2MenuText(@"Stretch", @"Étendre")];
  return value >= 0 && value < (NSInteger)names.count ? names[value] : ARMSX2MenuText(@"Auto", @"Auto");
}

- (UITableViewCell*)tableView:(UITableView*)tableView cellForRowAtIndexPath:(NSIndexPath*)indexPath {
  UITableViewCell* cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
  cell.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
  cell.tintColor = UIColor.systemIndigoColor;
  cell.textLabel.textColor = UIColor.labelColor;
  cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
  cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
  cell.textLabel.numberOfLines = 0;
  cell.detailTextLabel.numberOfLines = 0;
  cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
  const NSInteger row = indexPath.row;

  if (self.page == ARMSX2MenuRoot) {
    NSString* key = self.rootKeys[row];
    NSDictionary* labels = @{
      @"graphics": ARMSX2MenuText(@"Graphics", @"Graphismes"),
      @"cheats": ARMSX2MenuText(@"Compatibility / Cheats", @"Hacks / Cheats"),
      @"controls": ARMSX2MenuText(@"Controls", @"Commandes"),
      @"touchControls": [self touchText:@"touchControls"],
      @"translation": RBTranslationMenuTitle(self.localeIdentifier),
      @"recording": RBRecordingMenuTitle(self.localeIdentifier),
      @"achievements": self.achievementsTitle.length ? self.achievementsTitle : ARMSX2MenuText(@"Achievements", @"Succès"),
      @"save": ARMSX2MenuText(@"Save State", @"Sauvegarder un état"),
      @"load": ARMSX2MenuText(@"Load State", @"Charger un état"),
      @"resume": ARMSX2MenuText(@"Resume Game", @"Reprendre le jeu"),
      @"quit": ARMSX2MenuText(@"Quit Game", @"Quitter le jeu"),
    };
    NSDictionary* symbols = @{
      @"graphics": @"display",
      @"cheats": @"wrench.and.screwdriver",
      @"controls": @"gamecontroller",
      @"touchControls": @"hand.tap",
      @"translation": @"translate",
      @"recording": @"record.circle",
      @"achievements": @"trophy",
      @"save": @"square.and.arrow.down",
      @"load": @"square.and.arrow.up",
      @"resume": @"play.fill",
      @"quit": @"xmark.circle",
    };
    cell.textLabel.text = labels[key];
    cell.imageView.image = [UIImage systemImageNamed:symbols[key] ?: @"circle"];
    cell.imageView.tintColor = [key isEqual:@"quit"] ? UIColor.systemRedColor : UIColor.systemIndigoColor;
    if ([key isEqual:@"quit"]) cell.textLabel.textColor = UIColor.systemRedColor;
    if ([key isEqual:@"touchControls"]) {
      cell.detailTextLabel.text = [self touchText:@"touchControlsDetail"];
      cell.accessibilityIdentifier = @"armsx2.menu.touchControls";
    }
    if ([key isEqual:@"translation"]) {
      cell.detailTextLabel.text = self.readTranslationSummary ? self.readTranslationSummary() : nil;
      cell.accessibilityIdentifier = @"armsx2.menu.autoTranslation";
    }
    if ([key isEqual:@"recording"]) {
      cell.detailTextLabel.text = RBRecordingMenuSummary(self.localeIdentifier);
      cell.accessibilityIdentifier = @"armsx2.menu.recording";
    }
    if ([key isEqual:@"achievements"]) {
      cell.detailTextLabel.text = self.readAchievementsSummary ? self.readAchievementsSummary() : nil;
      cell.accessibilityIdentifier = @"armsx2.menu.achievements";
    }
  } else if (self.page == ARMSX2MenuTouchControls) {
    if (row == 0) {
      cell.textLabel.text = [self touchText:@"editTouchControls"];
      cell.detailTextLabel.text = [self touchText:@"editTouchControlsDetail"];
      cell.imageView.image = [UIImage systemImageNamed:@"slider.horizontal.3"];
      cell.imageView.tintColor = UIColor.systemIndigoColor;
      cell.accessibilityIdentifier = @"armsx2.menu.editTouchControls";
    } else {
      const BOOL hide = ![self.snapshot[@"touchHideWithController"] isKindOfClass:NSNumber.class] ||
          [self.snapshot[@"touchHideWithController"] boolValue];
      cell.textLabel.text = [self touchText:@"hideWithController"];
      cell.detailTextLabel.text = [self touchText:hide ? @"on" : @"off"];
      cell.accessoryType = UITableViewCellAccessoryNone;
      cell.accessibilityIdentifier = @"armsx2.menu.hideTouchWithController";
    }
  } else if (self.page == ARMSX2MenuGraphics) {
    if (row == 0) {
      cell.textLabel.text = ARMSX2MenuText(@"Internal Resolution", @"Résolution interne");
      cell.detailTextLabel.text = [NSString stringWithFormat:@"%.0f×", [self.snapshot[@"upscale"] floatValue]];
    } else if (row == 1) {
      cell.textLabel.text = ARMSX2MenuText(@"Screen Format", @"Format d’écran");
      cell.detailTextLabel.text = [self aspectTitle:[self.snapshot[@"aspect"] integerValue]];
    } else if (row == 2) {
      cell.textLabel.text = ARMSX2MenuText(@"Blending Accuracy", @"Précision du blending");
      cell.detailTextLabel.text = [self blendingLevels].count
          ? [NSString stringWithFormat:@"%@ · %@",
              [self blendingLevelName:ARMSX2MenuInteger([self blending][@"effective"], 1)], [self blendingOriginText]]
          : ARMSX2MenuText(@"Unavailable", @"Indisponible");
    } else if (row == 3) {
      cell.textLabel.text = ARMSX2MenuText(@"Shaders", @"Shaders");
      cell.detailTextLabel.text = [self.snapshot[@"graphicsAssets"][@"supported"] boolValue]
          ? ARMSX2MenuText(@"Bundled presets and downloads", @"Presets intégrés et téléchargements")
          : ARMSX2MenuText(@"Unavailable", @"Indisponible");
      cell.userInteractionEnabled = [self.snapshot[@"graphicsAssets"][@"supported"] boolValue];
    } else if (row == 4) {
      cell.textLabel.text = ARMSX2MenuText(@"Performance Overlays", @"Overlays de performances");
      cell.detailTextLabel.text = ARMSX2MenuText(@"FPS, frametime and diagnostics", @"FPS, frametime et diagnostics");
    } else if (row == 6) {
      cell.textLabel.text = [NeoUnifiedCheatBrowser localizedText:@"directPatches" locale:self.localeIdentifier];
    } else if (row == 7) {
      // Build 485: HD replacement textures (not shaders, resolution or PNACH patches).
      cell.textLabel.text = ARMSX2TextureText(@"title", self.localeIdentifier);
      cell.detailTextLabel.text = ARMSX2TextureText(@"graphicsRowDetail", self.localeIdentifier);
      cell.accessibilityIdentifier = @"armsx2.menu.hdTextures";
      cell.userInteractionEnabled = self.textureHost != nil;
    } else if (row == 8) {
      cell.textLabel.text = ARMSX2MenuText(@"Metal & Vulkan Settings", @"Paramètres Metal & Vulkan");
      cell.detailTextLabel.text = ARMSX2MenuText(
          @"Renderer (Metal / Vulkan), MetalFX, pipeline & all Metal options",
          @"Moteur (Metal / Vulkan), MetalFX, pipeline et tous les réglages Metal");
      cell.accessibilityIdentifier = @"armsx2.menu.metalVulkan";
      cell.userInteractionEnabled = self.readGraphicsSettings != nil;
    } else {
      cell.textLabel.text = ARMSX2MenuText(@"Graphics Hacks", @"Hacks graphiques");
      cell.detailTextLabel.text = ARMSX2MenuText(@"Per-game advanced GS options", @"Options GS avancées par jeu");
    }
  } else if (self.page == ARMSX2MenuMetalVulkan) {
    NSArray<NSDictionary*>* sections = [self metalVulkanSections];
    NSArray<NSString*>* keys = sections[indexPath.section][@"keys"];
    NSString* key = keys[row];
    const NeoARMSX2MetalSettingSpec* spec = NeoARMSX2FindMetalSetting(key.UTF8String);
    cell.textLabel.text = [self metalSettingTitle:key];
    NSString* valueLabel = [self metalSettingDisplayValue:key];
    if (spec && spec->boot_only && ![key isEqualToString:@"Renderer"]) {
      cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@", valueLabel,
          ARMSX2MenuText(@"Next launch", @"Au prochain lancement")];
    } else {
      cell.detailTextLabel.text = valueLabel;
    }
    cell.accessoryType = (spec && spec->type == NeoARMSX2SettingType::Bool)
        ? UITableViewCellAccessoryNone : UITableViewCellAccessoryDisclosureIndicator;
    cell.accessibilityIdentifier = [@"armsx2.metal." stringByAppendingString:key];
  } else if (self.page == ARMSX2MenuBlending) {
    NSDictionary* blending = [self blending];
    NSArray<NSNumber*>* levels = [self blendingLevels];
    cell.accessoryType = UITableViewCellAccessoryNone;
    if (indexPath.section == 0) {
      const NSInteger game = ARMSX2MenuInteger(blending[@"game"], -1);
      if (row == 0) {
        cell.textLabel.text = ARMSX2MenuText(@"Automatic", @"Automatique");
        cell.detailTextLabel.text = ARMSX2MenuText(@"Default for all PS2 games, adjusted by the ARMSX2/GameDB profile",
                                                   @"Valeur par défaut de tous les jeux PS2, ajustée par le profil ARMSX2/GameDB");
        if (game < 0) cell.accessoryType = UITableViewCellAccessoryCheckmark;
      } else if (row - 1 < (NSInteger)levels.count) {
        const NSInteger level = levels[row - 1].integerValue;
        cell.textLabel.text = [self blendingLevelName:level];
        if (game == level) cell.accessoryType = UITableViewCellAccessoryCheckmark;
      }
    } else if (row < (NSInteger)levels.count) {
      const NSInteger level = levels[row].integerValue;
      cell.textLabel.text = [self blendingLevelName:level];
      if (ARMSX2MenuInteger(blending[@"global"], 1) == level) cell.accessoryType = UITableViewCellAccessoryCheckmark;
    }
  } else if (self.page == ARMSX2MenuShaders) {
    NSDictionary* assets=self.snapshot[@"graphicsAssets"];
    NSString* selected=assets[@"selected"] ?: @"";
    if (row==0) {
      cell.textLabel.text=ARMSX2MenuText(@"Off",@"Désactivé");
      cell.accessoryType=selected.length ? UITableViewCellAccessoryNone : UITableViewCellAccessoryCheckmark;
    } else if (row==1) {
      BOOL installed=[assets[@"packInstalled"] boolValue];
      cell.textLabel.text=installed ? ARMSX2MenuText(@"Shader pack installed.",@"Pack de shaders installé.") :
          ARMSX2MenuText(@"Download RetroArch shader pack",@"Télécharger le pack de shaders RetroArch");
      if (self.shaderDownloadBusy) cell.textLabel.text=ARMSX2MenuText(@"Loading…",@"Chargement…");
      cell.userInteractionEnabled=!installed && !self.shaderDownloadBusy;
    } else {
      NSDictionary* preset=self.visibleShaderPresets[row-2];
      cell.textLabel.text=preset[@"name"];
      cell.accessoryType=[selected isEqual:preset[@"id"]] ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    }
  } else if (self.page == ARMSX2MenuGraphicsHacks) {
    NSArray* items = [self.graphicsHacks[@"items"] isKindOfClass:NSArray.class] ? self.graphicsHacks[@"items"] : @[];
    if (row < (NSInteger)items.count) {
      NSDictionary* item = items[row];
      NSString* english = [item[@"english"] isKindOfClass:NSString.class] ? item[@"english"] : @"";
      NSString* french = [item[@"french"] isKindOfClass:NSString.class] ? item[@"french"] : english;
      cell.textLabel.text = ARMSX2LocalizedText(english, french, self.localeIdentifier);
      const NSInteger value = [item[@"value"] integerValue];
      cell.detailTextLabel.text = value < 0
          ? ARMSX2MenuText(@"Automatic (ARMSX2/GameDB)", @"Automatique (ARMSX2/GameDB)")
          : (value ? ARMSX2MenuText(@"On", @"Activé") : ARMSX2MenuText(@"Off", @"Désactivé"));
    }
  } else if (self.page == ARMSX2MenuCheats) {
    if (row == 0) {
      cell.textLabel.text = ARMSX2MenuText(@"Enable Cheats", @"Activer les cheats");
      cell.detailTextLabel.text = ARMSX2MenuText([self.snapshot[@"cheats"] boolValue] ? @"On" : @"Off",
                                                [self.snapshot[@"cheats"] boolValue] ? @"Activés" : @"Désactivés");
    } else if (row == 1) {
      cell.textLabel.text = ARMSX2MenuText(@"Available Patches", @"Patches disponibles");
      NSArray* items=[self.patches[@"items"] isKindOfClass:NSArray.class] ? self.patches[@"items"] : nil;
      cell.detailTextLabel.text = items
          ? [NSString stringWithFormat:@"%lu %@", (unsigned long)items.count,
              ARMSX2MenuText(@"for this game revision", @"pour cette révision du jeu")]
          : ARMSX2MenuText(@"Open to scan patches and imported cheats", @"Ouvrir pour lire les patches et cheats importés");
    } else if (row == 4) {
      cell.textLabel.text = NeoCheatText(@"downloadCatalogs",self.localeIdentifier);
      cell.detailTextLabel.text = @"RewindBox · PNACH · CRC";
      cell.accessibilityIdentifier = @"unifiedCheatCatalogue";
    } else if (row == 3) {
      cell.textLabel.text=NeoCheatText(@"addCheat",self.localeIdentifier);
      cell.detailTextLabel.text=@"PNACH · CRC";
    } else {
      cell.textLabel.text = ARMSX2MenuText(@"Reload Cheats / Patches", @"Recharger cheats / patches");
      cell.accessoryType = UITableViewCellAccessoryNone;
    }
  } else if (self.page == ARMSX2MenuPatches) {
    NSArray* items=[self.patches[@"items"] isKindOfClass:NSArray.class] ? self.patches[@"items"] : @[];
    if (row < (NSInteger)items.count) {
      NSDictionary* item=items[row];
      cell.textLabel.text=NeoCheatDisplayName(NeoField(item,@"name"));
      NSString* description=[item[@"description"] isKindOfClass:NSString.class] ? item[@"description"] : @"";
      NSString* author=[item[@"author"] isKindOfClass:NSString.class] ? item[@"author"] : @"";
      cell.detailTextLabel.text=description.length && author.length
          ? [NSString stringWithFormat:@"%@ — %@",description,author]
          : (description.length ? description : author);
      if ([item[@"readOnly"] boolValue]) {
        cell.textLabel.text=[NSString stringWithFormat:ARMSX2MenuText(
            @"%@ unlabelled commands", @"%@ commandes sans nom"), item[@"unlabelled"] ?: @0];
        cell.detailTextLabel.text=[item[@"cheat"] boolValue] ? @"ARMSX2/cheats" : @"ARMSX2/patches";
        cell.accessoryType=UITableViewCellAccessoryNone;
        cell.selectionStyle=UITableViewCellSelectionStyleNone;
      } else {
        NSInteger value=[item[@"value"] integerValue];
        NSString* state=ARMSX2MenuText(value==1 ? @"On" : value==-1 ? @"Automatic" : @"Off",
                                      value==1 ? @"Activé" : value==-1 ? @"Automatique" : @"Désactivé");
        cell.detailTextLabel.text=[NSString stringWithFormat:@"%@ · %@%@%@",
            [item[@"cheat"] boolValue] ? @"Cheat" : @"Patch", state,
            cell.detailTextLabel.text.length ? @" — " : @"", cell.detailTextLabel.text ?: @""];
        cell.accessoryType=value==1 ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryDisclosureIndicator;
      }
    }
  } else if (self.page == ARMSX2MenuControls) {
    cell.textLabel.text = ARMSX2MenuText(@"Touch Controls", @"Commandes tactiles");
    cell.detailTextLabel.text = ARMSX2MenuText([self.snapshot[@"touch"] boolValue] ? @"On" : @"Off",
                                              [self.snapshot[@"touch"] boolValue] ? @"Activées" : @"Désactivées");
  } else if (self.page == ARMSX2MenuSaveStates || self.page == ARMSX2MenuLoadStates) {
    const NSUInteger slot = row + 1;
    const NSUInteger mask = [self.snapshot[@"saveStateMask"] unsignedIntegerValue];
    const BOOL occupied = (mask & (1u << row)) != 0;
    cell.textLabel.text = [NSString stringWithFormat:@"%@ %lu",
        ARMSX2MenuText(@"Slot", @"Slot"), (unsigned long)slot];
    cell.detailTextLabel.text = occupied
        ? ARMSX2MenuText(@"Saved state available", @"État sauvegardé disponible")
        : ARMSX2MenuText(@"Empty", @"Vide");
    cell.accessoryType = UITableViewCellAccessoryNone;
    if (self.page == ARMSX2MenuLoadStates && (!occupied || [self.snapshot[@"hardcoreGuardActive"] boolValue])) {
      if ([self.snapshot[@"hardcoreGuardActive"] boolValue])
        cell.detailTextLabel.text = RBRALocalizedText(@"hardcoreBlocked", self.localeIdentifier);
      cell.textLabel.textColor = UIColor.secondaryLabelColor;
      cell.selectionStyle = UITableViewCellSelectionStyleNone;
      cell.userInteractionEnabled = NO;
    }
  }

  const BOOL hardcoreBlocked = [self.snapshot[@"hardcoreGuardActive"] boolValue] &&
      ((self.page == ARMSX2MenuRoot && [self.rootKeys[indexPath.row] isEqual:@"load"]) ||
       (self.page == ARMSX2MenuCheats && indexPath.row == 0));
  if (hardcoreBlocked) {
    cell.detailTextLabel.text = RBRALocalizedText(@"hardcoreBlocked", self.localeIdentifier);
    cell.textLabel.textColor = UIColor.secondaryLabelColor;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.userInteractionEnabled = NO;
  }
  if (self.loading) {
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.userInteractionEnabled = NO;
  }
  return cell;
}

- (void)pushChoice:(NSString*)title
           command:(NSString*)command
            values:(NSArray*)values
            titles:(NSArray<NSString*>*)titles
     selectedIndex:(NSInteger)selected {
  Armsx2SessionChoiceMenu* child = [Armsx2SessionChoiceMenu new];
  child.title = title;
  child.command = command;
  child.performCommand = self.performCommand;
  child.localeIdentifier = self.localeIdentifier;
  child.owner = self;
  NSMutableArray* choices = [NSMutableArray arrayWithCapacity:values.count];
  for (NSUInteger i = 0; i < values.count; i++) {
    [choices addObject:@{
      @"title": titles[i],
      @"value": values[i],
      @"selected": @(i == (NSUInteger)selected),
    }];
  }
  child.choices = choices;
  [self.navigationController pushViewController:child animated:YES];
}

- (void)perform:(NSString*)command value:(id)value successText:(NSString*)successText {
  if (self.loading || !self.performCommand) return;
  self.loading = YES;
  self.navigationController.view.userInteractionEnabled = NO;
  __weak Armsx2SessionMenu* weakSelf = self;
  self.performCommand(command, value, ^(BOOL success, NSString* message) {
    ARMSX2MenuOnMain(^{
      Armsx2SessionMenu* menu = weakSelf;
      if (!menu) return;
      menu.loading = NO;
      menu.navigationController.view.userInteractionEnabled = YES;
      menu.stateMessage = success ? successText : message;
      menu.stateFailed = !success;
      [menu reloadSnapshot];
    });
  });
}

- (void)confirmQuit {
  if (self.loading || !self.quitGame) return;
  UIAlertController* alert = [UIAlertController alertControllerWithTitle:
      ARMSX2MenuText(@"Quit Game", @"Quitter le jeu")
      message:ARMSX2MenuText(@"Return to RewindBox?", @"Revenir à RewindBox ?")
      preferredStyle:UIAlertControllerStyleAlert];
  [alert addAction:[UIAlertAction actionWithTitle:ARMSX2MenuText(@"Cancel", @"Annuler")
      style:UIAlertActionStyleCancel handler:nil]];
  __weak Armsx2SessionMenu* weakSelf = self;
  [alert addAction:[UIAlertAction actionWithTitle:ARMSX2MenuText(@"Quit", @"Quitter")
      style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction* action) {
        weakSelf.navigationController.view.userInteractionEnabled = NO;
        if (weakSelf.quitGame) weakSelf.quitGame();
      }]];
  [self presentViewController:alert animated:YES completion:nil];
}

- (void)tableView:(UITableView*)tableView didSelectRowAtIndexPath:(NSIndexPath*)indexPath {
  [tableView deselectRowAtIndexPath:indexPath animated:YES];
  if (self.loading) return;
  const NSInteger row = indexPath.row;

  if (self.page == ARMSX2MenuRoot) {
    NSString* key = self.rootKeys[row];
    if ([key isEqual:@"load"] && [self.snapshot[@"hardcoreGuardActive"] boolValue]) return;
    if ([key isEqual:@"graphics"]) {
      [self.navigationController pushViewController:[self child:ARMSX2MenuGraphics
          title:ARMSX2MenuText(@"Graphics", @"Graphismes")] animated:YES];
    } else if ([key isEqual:@"cheats"]) {
      [self.navigationController pushViewController:[self directCheats] animated:YES];
    } else if ([key isEqual:@"controls"]) {
      [self.navigationController pushViewController:[self child:ARMSX2MenuControls
          title:ARMSX2MenuText(@"Controls", @"Commandes")] animated:YES];
    } else if ([key isEqual:@"touchControls"]) {
      [self.navigationController pushViewController:[self child:ARMSX2MenuTouchControls
          title:[self touchText:@"touchControls"]] animated:YES];
    } else if ([key isEqual:@"translation"]) {
      UIViewController* vc = self.makeTranslationSettings ? self.makeTranslationSettings() : nil;
      if (vc) [self.navigationController pushViewController:vc animated:YES];
    } else if ([key isEqual:@"recording"]) {
      __weak Armsx2SessionMenu* weakRecMenu = self;
      UIViewController* vc = [RBRecordingMenuViewController
          controllerForEngine:@"ARMSX2"
                       locale:self.localeIdentifier
             onCloseAndResume:^{ [weakRecMenu resumePressed]; }];
      [self.navigationController pushViewController:vc animated:YES];
    } else if ([key isEqual:@"achievements"]) {
      UIViewController* vc = self.makeAchievementsList ? self.makeAchievementsList() : nil;
      if (vc) [self.navigationController pushViewController:vc animated:YES];
    } else if ([key isEqual:@"save"]) {
      [self.navigationController pushViewController:[self child:ARMSX2MenuSaveStates
          title:ARMSX2MenuText(@"Save State", @"Sauvegarder un état")] animated:YES];
    } else if ([key isEqual:@"load"]) {
      [self.navigationController pushViewController:[self child:ARMSX2MenuLoadStates
          title:ARMSX2MenuText(@"Load State", @"Charger un état")] animated:YES];
    } else if ([key isEqual:@"resume"]) {
      [self resumePressed];
    } else if ([key isEqual:@"quit"]) {
      [self confirmQuit];
    }
    return;
  }

  if (self.page == ARMSX2MenuGraphics) {
    if (row == 0) {
      NSArray* values = @[@1.0f, @2.0f, @3.0f, @4.0f, @6.0f, @8.0f];
      NSInteger selected = 0;
      const float current = [self.snapshot[@"upscale"] floatValue];
      for (NSUInteger i = 0; i < values.count; i++)
        if (fabsf([values[i] floatValue] - current) < 0.05f) selected = (NSInteger)i;
      [self pushChoice:ARMSX2MenuText(@"Internal Resolution", @"Résolution interne")
                command:@"upscale" values:values
                 titles:@[@"1×", @"2×", @"3×", @"4×", @"6×", @"8×"]
          selectedIndex:selected];
    } else if (row == 1) {
      NSInteger selected = [self.snapshot[@"aspect"] integerValue];
      [self pushChoice:ARMSX2MenuText(@"Screen Format", @"Format d’écran")
                command:@"aspect" values:@[@0, @1, @2, @3, @4]
                 titles:@[ARMSX2MenuText(@"Auto", @"Auto"), @"4:3", @"16:9", @"10:7",
                          ARMSX2MenuText(@"Stretch", @"Étendre")]
          selectedIndex:selected];
    } else if (row == 2) {
      [self.navigationController pushViewController:[self child:ARMSX2MenuBlending
          title:ARMSX2MenuText(@"Blending Accuracy", @"Précision du blending")] animated:YES];
    } else if (row == 3) {
      [self.navigationController pushViewController:[self child:ARMSX2MenuShaders
          title:ARMSX2MenuText(@"Shaders",@"Shaders")] animated:YES];
    } else if (row == 4) {
      [self pushChoice:ARMSX2MenuText(@"Performance Overlays",@"Overlays de performances")
          command:@"overlay" values:@[@0,@1,@2,@3]
          titles:@[ARMSX2MenuText(@"Off",@"Désactivé"),ARMSX2MenuText(@"Simple",@"Simple"),
                   ARMSX2MenuText(@"Detailed",@"Détaillé"),ARMSX2MenuText(@"Full",@"Complet")]
          selectedIndex:[self.snapshot[@"graphicsAssets"][@"overlay"] integerValue]];
    } else if (row == 6) {
      Armsx2SessionMenu* patches=[self child:ARMSX2MenuPatches title:[NeoUnifiedCheatBrowser localizedText:@"directPatches" locale:self.localeIdentifier]];
      [self.navigationController pushViewController:patches animated:YES]; [patches reloadPatches];
    } else if (row == 7) {
      if (!self.textureHost) return;
      // Build 486: the HD textures page shared by every embedded engine
      // (neo_texture_catalog, created by name so this pod does not link it).
      // It installs, switches and removes packs through this game's
      // textureHost and the Build 485 store, and opens ARMSX2TexturePage as
      // the engine's details; that page stays the fallback.
      UIViewController* textures = nil;
      Class unified = NSClassFromString(@"NeoTextureHDPage");
      SEL make = NSSelectorFromString(@"textureViewControllerWithOptions:");
      NSObject* host = (NSObject*)self.textureHost;
      NSString* dataPath = [host respondsToSelector:NSSelectorFromString(@"dataPath")] ? [host valueForKey:@"dataPath"] : nil;
      NSString* gamePath = [host respondsToSelector:NSSelectorFromString(@"gamePath")] ? [host valueForKey:@"gamePath"] : nil;
      if (unified && [unified respondsToSelector:make] && [dataPath isKindOfClass:NSString.class] && [gamePath isKindOfClass:NSString.class])
        textures = ((UIViewController* (*)(id, SEL, NSDictionary*))objc_msgSend)(unified, make, @{
            @"system": @"ps2", @"engine": @"armsx2", @"armsx2Data": dataPath, @"armsx2Host": self.textureHost, @"gamePath": gamePath,
            @"title": self.gameTitle ?: @"", @"inGame": @YES, @"locale": self.localeIdentifier ?: @"en"});
      if (!textures) {
        ARMSX2TexturePage* page = [ARMSX2TexturePage new];
        page.localeIdentifier = self.localeIdentifier;
        page.host = self.textureHost;
        textures = page;
      }
      [self.navigationController pushViewController:textures animated:YES];
    } else if (row == 8) {
      if (!self.readGraphicsSettings) return;
      Armsx2SessionMenu* metal = [self child:ARMSX2MenuMetalVulkan
          title:ARMSX2MenuText(@"Metal & Vulkan Settings", @"Paramètres Metal & Vulkan")];
      [self.navigationController pushViewController:metal animated:YES];
      [metal reloadGraphicsSettings];
    } else {
      Armsx2SessionMenu* hacks=[self child:ARMSX2MenuGraphicsHacks
          title:ARMSX2MenuText(@"Graphics Hacks", @"Hacks graphiques")];
      [self.navigationController pushViewController:hacks animated:YES];
      [hacks reloadGraphicsHacks];
    }
  } else if (self.page == ARMSX2MenuMetalVulkan) {
    if (!self.performGraphicsSetting || self.graphicsSettingsLoading) return;
    NSArray<NSDictionary*>* sections = [self metalVulkanSections];
    NSArray<NSString*>* keys = sections[indexPath.section][@"keys"];
    if (row >= (NSInteger)keys.count) return;
    NSString* key = keys[row];
    const NeoARMSX2MetalSettingSpec* spec = NeoARMSX2FindMetalSetting(key.UTF8String);
    if (!spec) return;
    const NSUInteger scope = spec->boot_only ? NEO_ARMSX2_SETTING_SCOPE_GLOBAL : NEO_ARMSX2_SETTING_SCOPE_GAME;
    __weak Armsx2SessionMenu* weakSelf = self;
    void (^applyValue)(NSString*) = ^(NSString* rawValue) {
      Armsx2SessionMenu* menu = weakSelf;
      if (!menu || !menu.performGraphicsSetting) return;
      menu.graphicsSettingsLoading = YES;
      menu.navigationController.view.userInteractionEnabled = NO;
      menu.performGraphicsSetting(key, rawValue, scope, ^(BOOL success, NSString* message) {
        ARMSX2MenuOnMain(^{
          Armsx2SessionMenu* active = weakSelf;
          if (!active) return;
          active.graphicsSettingsLoading = NO;
          active.navigationController.view.userInteractionEnabled = YES;
          active.stateFailed = !success;
          active.stateMessage = success && spec->boot_only
              ? ARMSX2LocalizedText(@"Saved. Will apply on next launch.",
                                    @"Enregistré. S’appliquera au prochain lancement.",
                                    active.localeIdentifier)
              : message;
          if (success) [active reloadGraphicsSettings];
          else [active.tableView reloadData];
        });
      });
    };
    if (spec->type == NeoARMSX2SettingType::Bool) {
      NSDictionary* effective = [self.graphicsSettings[@"effective"] isKindOfClass:NSDictionary.class]
          ? self.graphicsSettings[@"effective"] : @{};
      id current = effective[key];
      const BOOL currentOn = [current isKindOfClass:NSNumber.class] ? [current boolValue] : (spec->default_int != 0);
      applyValue(currentOn ? @"0" : @"1");
      return;
    }
    NSArray<NSDictionary*>* choices = [self metalSettingChoices:key];
    UIAlertController* sheet = [UIAlertController alertControllerWithTitle:[self metalSettingTitle:key]
        message:spec->boot_only
            ? ARMSX2MenuText(@"Applies on next game launch.", @"S’applique au prochain lancement du jeu.")
            : nil
        preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSDictionary* choice in choices) {
      NSString* choiceVal = choice[@"value"];
      [sheet addAction:[UIAlertAction actionWithTitle:choice[@"title"]
          style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction* a) {
            applyValue(choiceVal);
          }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:ARMSX2MenuText(@"Cancel", @"Annuler")
        style:UIAlertActionStyleCancel handler:nil]];
    if (sheet.popoverPresentationController) {
      sheet.popoverPresentationController.sourceView = self.view;
      sheet.popoverPresentationController.sourceRect = [tableView rectForRowAtIndexPath:indexPath];
    }
    [self presentViewController:sheet animated:YES completion:nil];
  } else if (self.page == ARMSX2MenuBlending) {
    NSArray<NSNumber*>* levels = [self blendingLevels];
    if (indexPath.section == 0) {
      if (row == 0) {
        [self perform:@"blending" value:@(-1)
          successText:ARMSX2MenuText(@"Blending accuracy follows the default for all PS2 games again.",
                                     @"La précision du blending suit de nouveau la valeur par défaut des jeux PS2.")];
      } else if (row - 1 < (NSInteger)levels.count) {
        [self perform:@"blending" value:levels[row - 1]
          successText:ARMSX2MenuText(@"Blending accuracy updated for this game.",
                                     @"Précision du blending mise à jour pour ce jeu.")];
      }
    } else if (row < (NSInteger)levels.count) {
      [self perform:@"blendingDefault" value:levels[row]
        successText:ARMSX2MenuText(@"Default blending accuracy updated for all PS2 games.",
                                   @"Précision du blending par défaut mise à jour pour tous les jeux PS2.")];
    }
  } else if (self.page == ARMSX2MenuShaders) {
    if (row==1) {
      if (self.shaderDownloadBusy || !self.performCommand) return;
      self.shaderDownloadBusy=YES;
      [self.tableView reloadData];
      __weak Armsx2SessionMenu* weakSelf=self;
      self.performCommand(@"downloadShaders",@0,^(BOOL success,NSString* message) {
        ARMSX2MenuOnMain(^{
          Armsx2SessionMenu* menu=weakSelf;
          if (!menu) return;
          menu.shaderDownloadBusy=NO;
          menu.stateFailed=!success;
          menu.stateMessage=success ? ARMSX2LocalizedText(@"Shader pack installed.",@"Pack de shaders installé.",menu.localeIdentifier) : message;
          [menu reloadSnapshot];
        });
      });
    } else {
      NSString* token=row==0 ? @"" : self.visibleShaderPresets[row-2][@"id"];
      [self perform:@"shader" value:token successText:ARMSX2MenuText(@"Shader selection saved for this game.",@"Shader enregistré pour ce jeu.")];
    }
  } else if (self.page == ARMSX2MenuGraphicsHacks) {
    NSArray* items = [self.graphicsHacks[@"items"] isKindOfClass:NSArray.class] ? self.graphicsHacks[@"items"] : @[];
    if (row >= (NSInteger)items.count || !self.performGraphicsHack) return;
    NSDictionary* item=items[row];
    NSString* key=[item[@"key"] isKindOfClass:NSString.class] ? item[@"key"] : @"";
    if (!key.length) return;
    NSString* english=[item[@"english"] isKindOfClass:NSString.class] ? item[@"english"] : @"";
    NSString* french=[item[@"french"] isKindOfClass:NSString.class] ? item[@"french"] : english;
    UIAlertController* sheet=[UIAlertController alertControllerWithTitle:
        ARMSX2LocalizedText(english, french, self.localeIdentifier)
        message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    __weak Armsx2SessionMenu* weakSelf=self;
    void (^apply)(NSInteger)=^(NSInteger value) {
      weakSelf.graphicsHacksLoading=YES;
      weakSelf.navigationController.view.userInteractionEnabled=NO;
      weakSelf.performGraphicsHack(key,value,^(BOOL success,NSString* message){
        ARMSX2MenuOnMain(^{
          weakSelf.graphicsHacksLoading=NO;
          weakSelf.navigationController.view.userInteractionEnabled=YES;
          weakSelf.stateMessage=message;
          if (success) [weakSelf reloadGraphicsHacks];
        });
      });
    };
    [sheet addAction:[UIAlertAction actionWithTitle:ARMSX2MenuText(@"Automatic", @"Automatique") style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction* a){apply(-1);}]];
    [sheet addAction:[UIAlertAction actionWithTitle:ARMSX2MenuText(@"Off", @"Désactivé") style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction* a){apply(0);}]];
    [sheet addAction:[UIAlertAction actionWithTitle:ARMSX2MenuText(@"On", @"Activé") style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction* a){apply(1);}]];
    [sheet addAction:[UIAlertAction actionWithTitle:ARMSX2MenuText(@"Cancel", @"Annuler") style:UIAlertActionStyleCancel handler:nil]];
    if (sheet.popoverPresentationController) {
      sheet.popoverPresentationController.sourceView=self.view;
      sheet.popoverPresentationController.sourceRect=[tableView rectForRowAtIndexPath:indexPath];
    }
    [self presentViewController:sheet animated:YES completion:nil];
  } else if (self.page == ARMSX2MenuCheats) {
    if (row == 4) {[self openUnifiedCheatCatalogue];return;}
    if (row == 3) {[self openManualCheatEditor:NO];return;}
    if (row == 0) {
      if ([self.snapshot[@"hardcoreGuardActive"] boolValue]) return;
      const BOOL enabled = [self.snapshot[@"cheats"] boolValue];
      [self pushChoice:ARMSX2MenuText(@"Enable Cheats", @"Activer les cheats")
                command:@"cheats" values:@[@NO, @YES]
                 titles:@[ARMSX2MenuText(@"Off", @"Désactivé"), ARMSX2MenuText(@"On", @"Activé")]
          selectedIndex:enabled ? 1 : 0];
    } else if (row == 1) {
      Armsx2SessionMenu* patches=[self child:ARMSX2MenuPatches
          title:ARMSX2MenuText(@"Available Patches", @"Patches disponibles")];
      [self.navigationController pushViewController:patches animated:YES];
      [patches reloadPatches];
    } else {
      [self perform:@"reloadCheats" value:@0
        successText:ARMSX2MenuText(@"Cheats and patches reloaded.",
                                   @"Cheats et patches rechargés.")];
    }
  } else if (self.page == ARMSX2MenuPatches) {
    NSArray* items=[self.patches[@"items"] isKindOfClass:NSArray.class] ? self.patches[@"items"] : @[];
    if (row >= (NSInteger)items.count || !self.performPatchCommand) return;
    NSDictionary* item=items[row];
    if ([item[@"readOnly"] boolValue]) return;
    NSString* identifier=[item[@"id"] isKindOfClass:NSString.class] ? item[@"id"] : item[@"name"];
    NSString* name=NeoCheatDisplayName(NeoField(item,@"name"));
    if (!name.length) return;
    const BOOL automatic=[item[@"automatic"] boolValue];
    UIAlertController* sheet=[UIAlertController alertControllerWithTitle:name
        message:[item[@"description"] isKindOfClass:NSString.class] ? item[@"description"] : nil
        preferredStyle:UIAlertControllerStyleActionSheet];
    __weak Armsx2SessionMenu* weakSelf=self;
    void (^apply)(NSInteger)=^(NSInteger value) {
      weakSelf.patchesLoading=YES;
      weakSelf.navigationController.view.userInteractionEnabled=NO;
      weakSelf.performPatchCommand(identifier,value,^(BOOL success,NSString* message){
        ARMSX2MenuOnMain(^{
          weakSelf.patchesLoading=NO;
          weakSelf.navigationController.view.userInteractionEnabled=YES;
          weakSelf.stateMessage=message;
          if (success) [weakSelf reloadPatches];
        });
      });
    };
    if (automatic)
      [sheet addAction:[UIAlertAction actionWithTitle:ARMSX2MenuText(@"Automatic", @"Automatique")
          style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction* a){apply(-1);}]];
    [sheet addAction:[UIAlertAction actionWithTitle:ARMSX2MenuText(@"Off", @"Désactivé")
        style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction* a){apply(0);}]];
    [sheet addAction:[UIAlertAction actionWithTitle:ARMSX2MenuText(@"On", @"Activé")
        style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction* a){apply(1);}]];
    [sheet addAction:[UIAlertAction actionWithTitle:ARMSX2MenuText(@"Cancel", @"Annuler")
        style:UIAlertActionStyleCancel handler:nil]];
    if (sheet.popoverPresentationController) {
      sheet.popoverPresentationController.sourceView=self.view;
      sheet.popoverPresentationController.sourceRect=[tableView rectForRowAtIndexPath:indexPath];
    }
    [self presentViewController:sheet animated:YES completion:nil];
  } else if (self.page == ARMSX2MenuTouchControls) {
    if (!self.performCommand) return;
    if (row == 0) {
      // The bridge closes the menu and shows the editor; the game stays paused.
      self.performCommand(@"editTouchLayout", nil, ^(__unused BOOL success, __unused NSString* message) {});
    } else {
      const BOOL hide = ![self.snapshot[@"touchHideWithController"] isKindOfClass:NSNumber.class] ||
          [self.snapshot[@"touchHideWithController"] boolValue];
      [self perform:@"touchHideWithController" value:@(!hide) successText:@""];
    }
  } else if (self.page == ARMSX2MenuControls) {
    const BOOL enabled = [self.snapshot[@"touch"] boolValue];
    [self pushChoice:ARMSX2MenuText(@"Touch Controls", @"Commandes tactiles")
              command:@"touch" values:@[@NO, @YES]
               titles:@[ARMSX2MenuText(@"Off", @"Désactivées"), ARMSX2MenuText(@"On", @"Activées")]
        selectedIndex:enabled ? 1 : 0];
  } else if (self.page == ARMSX2MenuSaveStates || self.page == ARMSX2MenuLoadStates) {
    if (self.page == ARMSX2MenuLoadStates && [self.snapshot[@"hardcoreGuardActive"] boolValue]) return;
    const NSUInteger slot = row + 1;
    [self perform:self.page == ARMSX2MenuLoadStates ? @"loadState" : @"saveState"
            value:@(slot)
      successText:self.page == ARMSX2MenuLoadStates
          ? ARMSX2MenuText(@"State loaded.", @"État chargé.")
          : ARMSX2MenuText(@"State saved.", @"État sauvegardé.")];
  }
}

// Follows the session: a skin that locks the game to portrait gives the
// application a portrait mask (ARMSX2Orientation), where a landscape-only menu
// would have no orientation in common with it. Landscape when no skin set one.
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
  const UIInterfaceOrientationMask session = ARMSX2OrientationGameMask();
  return session != 0 ? session : UIInterfaceOrientationMaskLandscape;
}

- (NSDictionary*)removableCheatAt:(NSIndexPath*)path {
  if(self.loading)return nil;
  if(self.page!=ARMSX2MenuPatches || path.row<0)return nil;
  NSArray* items=self.patches[@"items"]?:@[];NSDictionary* item=path.row<(NSInteger)items.count?items[path.row]:nil;
  return [item[@"cheat"] boolValue] && [NeoField(item,@"name") hasPrefix:@"NeoStation/"] ? item:nil;
}
- (void)confirmDeleteCheatAt:(NSIndexPath*)path {
  NSDictionary* item=[self removableCheatAt:path];if(!item)return;
  NSString* locale=self.localeIdentifier;
  NSString* message=[NeoCheatText(@"deleteConfirm",locale) stringByReplacingOccurrencesOfString:@"{name}" withString:NeoCheatDisplayName(NeoField(item,@"name"))];
  UIAlertController* alert=[UIAlertController alertControllerWithTitle:NeoCheatText(@"deleteCheat",locale) message:message preferredStyle:UIAlertControllerStyleAlert];
  [alert addAction:[UIAlertAction actionWithTitle:NeoCheatText(@"cancel",locale) style:UIAlertActionStyleCancel handler:nil]];
  NSMutableDictionary* request=[self.patches mutableCopy];
  [request addEntriesFromDictionary:item];request[@"kind"]=@"delete";
  __weak Armsx2SessionMenu* weakSelf=self;
  [alert addAction:[UIAlertAction actionWithTitle:NeoCheatText(@"deleteCheat",locale) style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction* action){
    Armsx2SessionMenu* menu=weakSelf;if(!menu || menu.loading)return;
    menu.loading=YES;menu.navigationItem.rightBarButtonItem.enabled=NO;
    void (^finished)(NSDictionary*)=^(NSDictionary* result){dispatch_async(dispatch_get_main_queue(),^{
      Armsx2SessionMenu* screen=weakSelf;if(!screen)return;
      screen.loading=NO;screen.navigationItem.rightBarButtonItem.enabled=YES;
      NSString* message=NeoCheatText([result[@"success"] boolValue]?@"deleted":NeoField(result,@"errorKey"),locale);
      screen.stateMessage=message;screen.navigationItem.prompt=message;
      [screen reloadPatches];
    });};
    menu.importCheats(request,finished);
  }]];
  [self presentViewController:alert animated:YES completion:nil];
}
- (UISwipeActionsConfiguration*)tableView:(UITableView*)tableView trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath*)path {
  if(![self removableCheatAt:path])return nil;
  __weak Armsx2SessionMenu* weakSelf=self;
  UIContextualAction* action=[UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive title:NeoCheatText(@"deleteCheat",self.localeIdentifier) handler:^(__unused UIContextualAction* action,__unused UIView* view,void (^completion)(BOOL)){
    completion(NO);[weakSelf confirmDeleteCheatAt:path];
  }];
  UISwipeActionsConfiguration* config=[UISwipeActionsConfiguration configurationWithActions:@[action]];config.performsFirstActionWithFullSwipe=NO;return config;
}
- (UIContextMenuConfiguration*)tableView:(UITableView*)tableView contextMenuConfigurationForRowAtIndexPath:(NSIndexPath*)path point:(CGPoint)point {
  if(![self removableCheatAt:path])return nil;
  __weak Armsx2SessionMenu* weakSelf=self;
  return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil actionProvider:^UIMenu*(NSArray<UIMenuElement*>* suggested){
    UIAction* action=[UIAction actionWithTitle:NeoCheatText(@"deleteCheat",self.localeIdentifier) image:[UIImage systemImageNamed:@"trash"] identifier:nil handler:^(__unused UIAction* selected){[weakSelf confirmDeleteCheatAt:path];}];
    action.attributes=UIMenuElementAttributesDestructive;return [UIMenu menuWithTitle:@"" children:@[action]];
  }];
}

@end
