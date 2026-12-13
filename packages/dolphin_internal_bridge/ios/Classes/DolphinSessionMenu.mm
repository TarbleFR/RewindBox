#import <GameController/GameController.h>
#import <neo_cheat_catalog/NeoUnifiedCheatList.h>
#import "DolphinSessionMenu.h"
#import <rewind_translation/RewindTranslation.h>
#import "DOLOrientation.h"
#import "DolphinRetroAchievementsAccount.h"
#include "DOLManualCheatEditor.h"
#include "NeoUnifiedNativeImport.h"
#import <neo_cheat_catalog/NeoUnifiedCheatBrowser.h>
#import "DolphinFramePacing.h"
#include "DolphinPhoneShakeLabels.h"
#include "TouchController/TCManagerInterface.h"
#include "TouchController/DolphinShakeAssignment.h"
#include "TouchController/DolphinControllerProfiles.h"
#include "DOLTextureLabels.h"
#include "DOLShaderLabels.h"
#include "DolphinPhoneShakePreferences.h"
#import "DOLNetPlayIcon.h"
#include "DOLMetalFXCapabilities.h"

typedef NS_ENUM(NSInteger, DOLMenuPage) {
  DOLMenuRoot, DOLMenuGraphics, DOLMenuHacks, DOLMenuCheats, DOLMenuControls = 5, DOLMenuChoices, DOLMenuDevices, DOLMenuInputs, DOLMenuConsole, DOLMenuSaveStates, DOLMenuLoadStates, DOLMenuRecording,
  DOLMenuTouchControls, DOLMenuNetPlay
};

static void DOLMenuOnMain(dispatch_block_t block) {
  if (NSThread.isMainThread) block();
  else dispatch_async(dispatch_get_main_queue(), block);
}

@interface DolphinSessionMenu ()
@property(nonatomic, assign) DOLMenuPage page;
@property(nonatomic, copy) NSDictionary* snapshot;
@property(nonatomic, copy) NSArray<NSDictionary*>* choices;
@property(nonatomic, copy) NSDictionary* binding;
@property(nonatomic, weak) DolphinSessionMenu* returnPage;
@property(nonatomic, assign) BOOL loading;
@property(nonatomic, copy) NSString* stateMessage;
@property(nonatomic, copy) NSDictionary* recordingSnapshot;
@property(nonatomic, copy) NSDictionary* cheatsSnapshot;
// Wii game session, taken from the root page; GameCube sessions never show
// the composite Shake row, whichever controller page is browsed.
@property(nonatomic, assign) BOOL shakeSession;
- (UINavigationBarAppearance*)modernNavigationAppearance;
- (void)reloadCheats;
@end

@implementation DolphinSessionMenu

- (instancetype)init {
  self = [super initWithStyle:UITableViewStyleInsetGrouped];
  if (self) self.stateActionsAvailable = YES;
  return self;
}

- (NSArray<NSString*>*)rootKeys {
  NSMutableArray* keys = [NSMutableArray arrayWithArray:@[@"graphics", @"hacks", @"cheats", @"controls", @"console"]];
  // Build 484: the touch controls page follows Controls when the session offers the editor.
  if (self.openTouchEditor) [keys insertObject:@"touchControls" atIndex:[keys indexOfObject:@"controls"] + 1];
  if (self.openNetPlay) [keys insertObject:@"netplay" atIndex:[keys indexOfObject:@"console"] + 1];
  if (self.makeTranslationSettings) [keys insertObject:@"translation" atIndex:[keys indexOfObject:@"console"] + 1];
  if (self.stateActionsAvailable) [keys addObjectsFromArray:@[@"saveState", @"loadState"]];
  if (self.readRecording) [keys addObject:@"recording"];
  [keys addObjectsFromArray:@[@"resume", @"quit"]];
  return keys;
}

- (NSString*)text:(NSString*)key {
  if ([key isEqual:@"downloadGecko"]) return NeoCheatText(@"downloadCatalogs",self.labels[@"__locale"]);
  // Build 484 texts come from TouchLayoutLocale (Dart), prefixed "touch.".
  if ([key isEqual:@"touchControls"]) return self.labels[@"touch.touchControls"] ?: @"Touch controls";
  if ([key isEqual:@"netplay"]) return self.labels[@"netplay.title"] ?: @"Netplay";
  if ([key isEqual:@"translation"]) return RBTranslationMenuTitle(self.labels[@"__locale"]);
  return self.labels[key] ?: key;
}

- (NSDictionary*)directCheatState:(NSDictionary*)raw {
  NSMutableArray* items=[NSMutableArray array];
  for(NSString* type in @[@"gecko",@"actionReplay"])for(NSDictionary* entry in raw[type]) {
    NSMutableDictionary* item=[entry mutableCopy];item[@"type"]=type;
    item[@"key"]=[NSString stringWithFormat:@"%@|%@",type,entry[@"name"] ?: @""];
    item[@"enabled"]=@([entry[@"enabled"] boolValue] && [raw[@"masterEnabled"] boolValue]); [items addObject:item];
  }
  NSMutableDictionary* identity=[raw mutableCopy] ?: [NSMutableDictionary dictionary];identity[@"wii"]=@(self.wii);
  return @{@"identity":NeoUnifiedEngineIdentity(identity,NO),@"items":items,
      @"available":raw[@"available"] ?: @NO,@"hardcore":raw[@"hardcore"] ?: @NO};
}
- (void)clearDormantCheats:(NSArray*)items index:(NSUInteger)index completion:(void (^)(BOOL))done {
  if(index>=items.count){done(YES);return;}
  NSDictionary* item=items[index];__weak DolphinSessionMenu* weakSelf=self;
  self.performCheatCommand(@{@"kind":@"toggle",@"type":item[@"type"],@"index":item[@"index"],@"enabled":@NO},^(BOOL ok,NSDictionary* result){
    if(!ok){done(NO);return;}[weakSelf clearDormantCheats:items index:index+1 completion:done];
  });
}
- (UIViewController*)directCheats {
  NeoUnifiedCheatList* list=[NeoUnifiedCheatList new];list.locale=self.labels[@"__locale"];list.engine=@"dolphin";
  NSString* locale=list.locale;
  __weak DolphinSessionMenu* weakSelf=self;
  list.readState=^(void (^done)(NSDictionary*)){weakSelf.readCheats(^(NSDictionary* state){done([weakSelf directCheatState:state]);});};
  list.accepts=^BOOL(NSDictionary* program){return bool(NeoUnifiedNativeProgram(program,NO));};
  list.install=^(NSDictionary* game,NSArray* programs,void (^done)(NSDictionary*,NSError*)) {
    DolphinSessionMenu* menu=weakSelf;if(!menu){done(nil,NeoUnifiedNativeError(nil,locale));return;}
    menu.readCheats(^(NSDictionary* current){
      NSDictionary* request=NeoUnifiedNativeRequest(game,programs,current,NO);
      if(![request[@"success"] boolValue]){done(nil,NeoUnifiedNativeError(request,locale));return;}
      auto parsed=NeoUnifiedNativeProgram(programs.lastObject,NO);
      NSString* type=parsed && !parsed.entries.empty()?NeoString(parsed.entries.front().type):@"";
      menu.performCheatCommand(request,^(BOOL ok,NSDictionary* result){
        if(!ok){done(nil,NeoUnifiedNativeError(result,locale));return;}
        menu.readCheats(^(NSDictionary* after){
          NSDictionary* found=nil;NSString* name=NeoField(result,@"unifiedDisplayName");
          if(NeoIdentityMatches(current,after,NO))for(NSDictionary* item in [menu directCheatState:after][@"items"])
            if([item[@"type"] isEqual:type] && ([item[@"name"] isEqual:name] || [item[@"name"] hasPrefix:[name stringByAppendingString:@" ["]])){found=item;break;}
          done(found,found?nil:NeoUnifiedNativeError(nil,locale));
        });
      });
    });
  };
  list.setEnabled=^(NSDictionary* item,BOOL enabled,void (^done)(BOOL)) {
    DolphinSessionMenu* menu=weakSelf;if(!menu){done(NO);return;}
    // Indexes can change after an import. Resolve the stable type/name again.
    menu.readCheats(^(NSDictionary* current){
      NSDictionary* found=nil;for(NSDictionary* candidate in [menu directCheatState:current][@"items"])
        if([candidate[@"key"] isEqual:item[@"key"]]){found=candidate;break;}
      if(!found){done(NO);return;}
      NSDictionary* request=@{@"kind":@"toggle",@"type":found[@"type"],@"index":found[@"index"],@"enabled":@(enabled)};
      void (^change)(void)=^{menu.performCheatCommand(request,^(BOOL ok,NSDictionary* result){done(ok);});};
      if(enabled){
        NSMutableArray* dormant=[NSMutableArray array];
        if(![current[@"masterEnabled"] boolValue])for(NSString* type in @[@"gecko",@"actionReplay"])for(NSDictionary* entry in current[type])
          if([entry[@"enabled"] boolValue]){NSMutableDictionary* off=[entry mutableCopy];off[@"type"]=type;[dormant addObject:off];}
        [menu clearDormantCheats:dormant index:0 completion:^(BOOL cleared){
          if(!cleared){done(NO);return;}
          menu.performCheatCommand(@{@"kind":@"master",@"enabled":@YES},^(BOOL ok,NSDictionary* result){if(ok)change();else done(NO);});
        }];
      }else change();
    });
  };
  list.importAction=^(UIViewController* presenter){
    DolphinSessionMenu* menu=weakSelf;menu.readCheats(^(NSDictionary* state){DOLMenuOnMain(^{
      if(![state[@"available"] boolValue] || [state[@"hardcore"] boolValue])return;
      DOLManualCheatEditor* editor=[DOLManualCheatEditor new];editor.ps2=NO;editor.localeIdentifier=menu.labels[@"__locale"];
      editor.identity=state;editor.openDocumentOnAppear=YES;editor.importMode=YES;
      editor.saveCheat=^(NSDictionary* request,void (^done)(NSDictionary*)){menu.performCheatCommand(request,^(BOOL ok,NSDictionary* result){done(result ?: NeoCheatFailure(@"writeFailed"));});};
      [presenter.navigationController pushViewController:editor animated:YES];
    });});
  };
  return list;
}

- (void)openUnifiedCheatCatalogue {
  if (self.loading || !self.readCheats || !self.performCheatCommand) return;
  self.loading = YES;
  __weak DolphinSessionMenu* weakSelf = self;
  self.readCheats(^(NSDictionary* state) { DOLMenuOnMain(^{
    DolphinSessionMenu* menu = weakSelf;
    if (!menu) return;
    menu.loading = NO;
    NSString* locale = menu.labels[@"__locale"] ?: @"en";
    if (![state[@"available"] boolValue] || [state[@"hardcore"] boolValue]) {
      menu.navigationItem.prompt = NeoCheatText([state[@"hardcore"] boolValue] ? @"hardcore" : @"sessionChanged",locale);
      return;
    }
    NSMutableDictionary* snapshot = [state mutableCopy]; snapshot[@"wii"] = @(menu.wii);
    [NeoUnifiedCheatBrowser presentFrom:menu identity:NeoUnifiedEngineIdentity(snapshot,NO)
        engine:@"dolphin" locale:locale
        accepts:^BOOL(NSDictionary* program) { return bool(NeoUnifiedNativeProgram(program,NO)); }
        importHandler:^(NSDictionary* game, NSArray* programs, void (^finished)(NSError*)) {
      DolphinSessionMenu* owner = weakSelf;
      if (!owner || !owner.readCheats || !owner.performCheatCommand) {
        finished(NeoUnifiedNativeError(NeoCheatFailure(@"sessionChanged"),locale)); return;
      }
      owner.readCheats(^(NSDictionary* current) {
        if (!NeoIdentityMatches(state,current,NO)) {
          finished(NeoUnifiedNativeError(NeoCheatFailure(@"sessionChanged"),locale)); return;
        }
        NSDictionary* request = NeoUnifiedNativeRequest(game,programs,current,NO);
        if (![request[@"success"] boolValue]) { finished(NeoUnifiedNativeError(request,locale)); return; }
        owner.performCheatCommand(request,^(BOOL success, NSDictionary* result) {
          finished(NeoUnifiedNativeError(result ?: NeoCheatFailure(@"writeFailed"),locale));
          DOLMenuOnMain(^{ [weakSelf reloadCheats]; });
        });
      });
    }];
  }); });
}

// Controls page of a Wii game: section 1 is the composite Shake row, so the
// per-control bindings move to section 2. Section 0 is unchanged.
- (BOOL)showsShakeAssignment {
  return self.page == DOLMenuControls && self.wii && self.shakeSession;
}

- (NSInteger)bindingsSection {
  return [self showsShakeAssignment] ? 2 : 1;
}

- (BOOL)isShakeAssignmentSection:(NSInteger)section {
  return [self showsShakeAssignment] && section == 1;
}

- (NSString*)shakeAssignmentDetail {
  NSArray* controls = [self.snapshot[@"controls"] isKindOfClass:NSArray.class] ? self.snapshot[@"controls"] : @[];
  std::string expressions[3];
  int found = 0;
  for (int axis = 0; axis < 3; ++axis) {
    NSString* identifier = @(DolphinShakeAssignment::ControlId(axis));
    for (id control in controls) {
      if (![control isKindOfClass:NSDictionary.class] || ![control[@"id"] isEqual:identifier]) continue;
      id expression = control[@"expression"];
      if ([expression isKindOfClass:NSString.class] && [expression UTF8String]) {
        expressions[axis] = [expression UTF8String];
        ++found;
      }
      break;
    }
  }
  if (found != 3) return nil;
  const DolphinShakeAssignment::Summary summary = DolphinShakeAssignment::Summarize(
      expressions[0], expressions[1], expressions[2], (int)self.slot);
  if (summary.mixed) return [self text:@"shakeMixed"];
  if (summary.input.empty()) return [self text:@"unassigned"];
  return [NSString stringWithUTF8String:summary.input.c_str()];
}

- (NSString*)controlLabel:(NSString*)value {
  NSMutableArray* translated = [NSMutableArray array];
  for (NSString* component in [value componentsSeparatedByString:@"/"])
    if (component.length) [translated addObject:[self text:component]];
  return [translated componentsJoinedByString:@" / "];
}

- (void)importCheatFilePressed {[self openManualCheatEditor:YES];}
- (void)openManualCheatEditor:(BOOL)importFile {
  if(self.loading || !self.performCheatCommand || !self.cheatsSnapshot || self.navigationController.topViewController!=self)return;
      if([self.cheatsSnapshot[@"hardcore"] boolValue]) {
        self.navigationItem.prompt=NeoCheatText(@"hardcore",self.labels[@"__locale"]);return;
      }
      DOLManualCheatEditor* editor=[DOLManualCheatEditor new];
      editor.localeIdentifier=self.labels[@"__locale"]?:@"en";
      editor.identity=self.cheatsSnapshot;editor.ps2=NO;editor.openDocumentOnAppear=importFile;editor.importMode=importFile;
      __weak DolphinSessionMenu* weakMenu=self;
      editor.saveCheat=^(NSDictionary* value,void (^completion)(NSDictionary*)) {
        DolphinSessionMenu* menu=weakMenu;
        if(!menu){completion(NeoCheatFailure(@"sessionChanged"));return;}
        NSMutableDictionary* request=[value mutableCopy];request[@"kind"]=@"import";
        menu.performCheatCommand(request,^(BOOL success,NSDictionary* result){completion(result?:NeoCheatFailure(@"writeFailed"));});
      };
      editor.savedResult=^(NSDictionary* result){
        weakMenu.stateMessage=NeoCheatBatchResult(result,weakMenu.labels[@"__locale"]);
        weakMenu.navigationItem.prompt=weakMenu.stateMessage;
        [weakMenu reloadCheats];
      };
      [self.navigationController pushViewController:editor animated:YES];return;
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
  self.navigationController.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
  self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
  self.tableView.backgroundColor = UIColor.systemGroupedBackgroundColor;
  self.tableView.opaque = YES;
  self.tableView.sectionFooterHeight = UITableViewAutomaticDimension;
  self.tableView.estimatedSectionFooterHeight = 100;
  self.tableView.separatorStyle = UITableViewCellSeparatorStyleSingleLine;
  self.tableView.separatorColor = [UIColor.separatorColor colorWithAlphaComponent:0.35];
  self.tableView.sectionHeaderTopPadding = 12;
  self.navigationController.navigationBar.prefersLargeTitles = NO;
  self.navigationController.navigationBar.tintColor = UIColor.systemIndigoColor;
  self.navigationController.navigationBar.standardAppearance = [self modernNavigationAppearance];
  self.navigationController.navigationBar.scrollEdgeAppearance = self.navigationController.navigationBar.standardAppearance;
  self.navigationItem.backButtonTitle = [self text:@"back"];
  self.tableView.rowHeight = UITableViewAutomaticDimension;
  self.tableView.estimatedRowHeight = 56;
  if (self.page == DOLMenuRoot) self.title = self.gameTitle.length ? self.gameTitle : @"Dolphin";
  self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
      initWithTitle:[self text:@"resume"] style:UIBarButtonItemStyleDone
      target:self action:@selector(resumePressed)];
  if(self.page==DOLMenuCheats) {
    UIBarButtonItem* file=[[UIBarButtonItem alloc] initWithTitle:NeoCheatText(@"importFile",self.labels[@"__locale"])
        style:UIBarButtonItemStylePlain target:self action:@selector(importCheatFilePressed)];
    file.accessibilityIdentifier=@"cheatImportFromMenu";
    self.navigationItem.rightBarButtonItems=@[self.navigationItem.rightBarButtonItem,file];
  }
  if (self.page == DOLMenuControls) {
    for (NSNotificationName name in @[GCControllerDidConnectNotification, GCControllerDidDisconnectNotification]) {
      [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(controllerConnectionChanged) name:name object:nil];
    }
  }
}

- (void)dealloc {
  [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)controllerConnectionChanged {
  DOLMenuOnMain(^{
    if (self.page == DOLMenuControls) [self reloadSettings];
  });
}

- (void)viewWillAppear:(BOOL)animated {
  [super viewWillAppear:animated];
  if (self.page == DOLMenuConsole || self.page == DOLMenuGraphics || self.page == DOLMenuHacks || self.page == DOLMenuControls)
    [self reloadSettings];
  if (self.page == DOLMenuCheats) [self reloadCheats];
  if (self.page == DOLMenuSaveStates || self.page == DOLMenuLoadStates) [self reloadStates];
  if (self.page == DOLMenuRecording) [self reloadRecording];
}

- (UINavigationBarAppearance*)modernNavigationAppearance {
  UINavigationBarAppearance* appearance = [UINavigationBarAppearance new];
  [appearance configureWithOpaqueBackground];
  appearance.backgroundColor = UIColor.systemGroupedBackgroundColor;
  appearance.shadowColor = [UIColor.separatorColor colorWithAlphaComponent:0.25];
  appearance.titleTextAttributes = @{
    NSForegroundColorAttributeName: UIColor.labelColor,
    NSFontAttributeName: [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold],
  };
  return appearance;
}

- (void)refreshRecordingStatus {
  if (self.page == DOLMenuRecording) [self reloadRecording];
}

- (void)reloadRecording {
  if (self.loading || !self.readRecording) return;
  self.loading = YES;
  self.navigationItem.rightBarButtonItem.enabled = NO;
  [self.tableView reloadData];
  __weak DolphinSessionMenu* weakSelf = self;
  self.readRecording(^(NSDictionary* data) {
    DOLMenuOnMain(^{
      DolphinSessionMenu* menu = weakSelf;
      if (!menu) return;
      menu.loading = NO;
      menu.recordingSnapshot = data;
      menu.navigationItem.rightBarButtonItem.enabled = ![data[@"busy"] boolValue];
      [menu.tableView reloadData];
      if (!data || [data[@"failed"] boolValue]) [menu showStateMessage:@"recordingFailed"];
    });
  });
}

- (void)finishRecordingOperation:(NSDictionary*)data success:(BOOL)success wasActive:(BOOL)wasActive {
  self.loading = NO;
  self.navigationController.view.userInteractionEnabled = YES;
  self.navigationItem.titleView = nil;
  if (data) self.recordingSnapshot = data;
  self.navigationItem.rightBarButtonItem.enabled = ![self.recordingSnapshot[@"busy"] boolValue];
  [self.tableView reloadData];
  if (!success) {
    [self showStateMessage:@"recordingFailed"];
    return;
  }
  // Starting returns straight to the game once native capture is confirmed.
  // Stopping stays on this page so the finished video can be shared.
  if (!wasActive && self.navigationController.topViewController == self)
    [self resumePressed];
}

- (void)operateRecording {
  if (self.loading || !self.recordingSnapshot || !self.toggleRecording ||
      !self.readRecording || [self.recordingSnapshot[@"busy"] boolValue]) return;
  BOOL wasActive = [self.recordingSnapshot[@"active"] boolValue];
  self.loading = YES;
  self.stateMessage = nil;
  self.navigationItem.prompt = nil;
  self.navigationController.view.userInteractionEnabled = NO;
  self.navigationItem.rightBarButtonItem.enabled = NO;
  UIActivityIndicatorView* activity = [[UIActivityIndicatorView alloc]
      initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
  activity.accessibilityLabel = [self text:@"recordingBusy"];
  [activity startAnimating];
  self.navigationItem.titleView = activity;
  [self.tableView reloadData];
  __weak DolphinSessionMenu* weakSelf = self;
  self.toggleRecording(^(BOOL success) {
    DOLMenuOnMain(^{
      DolphinSessionMenu* menu = weakSelf;
      if (!menu) return;
      // Keep Back, Resume and repeated taps blocked through the confirmation
      // read, not just until ReplayKit's start/stop callback arrives. Refresh
      // on failure too: an interrupted stop can still end native capture.
      menu.readRecording(^(NSDictionary* data) {
        DOLMenuOnMain(^{
          DolphinSessionMenu* current = weakSelf;
          if (!current) return;
          BOOL confirmed = success && data && ![data[@"busy"] boolValue] &&
              [data[@"active"] boolValue] != wasActive;
          [current finishRecordingOperation:data success:confirmed wasActive:wasActive];
        });
      });
    });
  });
}

- (void)reloadCheats {
  if (self.loading || !self.readCheats) return;
  self.loading = YES;
  self.navigationItem.rightBarButtonItem.enabled = NO;
  __weak DolphinSessionMenu* weakSelf = self;
  self.readCheats(^(NSDictionary* data) {
    DOLMenuOnMain(^{
      DolphinSessionMenu* menu = weakSelf;
      if (!menu) return;
      menu.loading = NO;
      menu.cheatsSnapshot = [data isKindOfClass:NSDictionary.class] ? data : @{};
      menu.navigationItem.rightBarButtonItem.enabled = YES;
      [menu.tableView reloadData];
      if (!data) [menu showStateMessage:@"settingsFailed"];
    });
  });
}

- (void)reloadStates {
  if (self.loading || !self.readStates) return;
  self.loading = YES;
  __weak DolphinSessionMenu* weakSelf = self;
  self.readStates(^(NSDictionary* data) {
    DolphinSessionMenu* menu = weakSelf;
    if (!menu) return;
    menu.loading = NO;
    menu.snapshot = data;
    [menu.tableView reloadData];
    if (!data) [menu showStateMessage:@"stateFailed"];
  });
}

- (void)showStateMessage:(NSString*)key {
  // A result belongs to this page. Avoid presenting a second alert while the
  // save/load confirmation is still dismissing or the user is navigating back.
  self.stateMessage = key;
  self.navigationItem.prompt = [self text:key];
  [self.tableView reloadData];
  if (self.view.window && self.navigationController.topViewController == self)
    UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, [self text:key]);
}

- (void)operateState:(NSDictionary*)slot load:(BOOL)load {
  NSInteger number = [slot[@"slot"] integerValue];
  if (self.loading || !self.performStateOperation || number < 1 || number > 10 ||
      (load && ![slot[@"loadable"] boolValue])) return;
  self.loading = YES;
  // Disable the whole navigation stack, including Back and Resume, until the
  // native disk/CPU operation completes. Lifecycle operations use the same queue.
  self.navigationController.view.userInteractionEnabled = NO;
  self.navigationItem.rightBarButtonItem.enabled = NO;
  self.stateMessage = nil;
  self.navigationItem.prompt = nil;
  UIActivityIndicatorView* activity = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
  activity.accessibilityLabel = self.title;
  [activity startAnimating];
  self.navigationItem.titleView = activity;
  __weak DolphinSessionMenu* weakSelf = self;
  self.performStateOperation([slot[@"slot"] integerValue], load, ^(BOOL success) {
    DolphinSessionMenu* menu = weakSelf;
    if (!menu) return;
    menu.loading = NO;
    menu.navigationController.view.userInteractionEnabled = YES;
    menu.navigationItem.rightBarButtonItem.enabled = YES;
    menu.navigationItem.titleView = nil;
    [menu reloadStates];
    [menu showStateMessage:success ? (load ? @"stateLoaded" : @"stateSaved") : @"stateFailed"];
  });
}

- (void)confirmState:(NSDictionary*)slot load:(BOOL)load {
  if (self.loading || self.presentedViewController || (load && ![slot[@"loadable"] boolValue])) return;
  if (!load && ![slot[@"exists"] boolValue]) { [self operateState:slot load:NO]; return; }
  UIAlertController* alert = [UIAlertController alertControllerWithTitle:[self text:load ? @"loadState" : @"saveState"]
      message:[self text:load ? @"loadStateHelp" : @"overwriteState"] preferredStyle:UIAlertControllerStyleAlert];
  [alert addAction:[UIAlertAction actionWithTitle:[self text:@"cancel"] style:UIAlertActionStyleCancel handler:nil]];
  __weak DolphinSessionMenu* weakSelf = self;
  [alert addAction:[UIAlertAction actionWithTitle:[self text:load ? @"loadState" : @"saveState"]
      style:UIAlertActionStyleDestructive handler:^(UIAlertAction* action) { [weakSelf operateState:slot load:load]; }]];
  [self presentViewController:alert animated:YES completion:nil];
}

- (void)reloadSettings {
  if (self.loading || !self.readSettings) return;
  self.loading = YES;
  __weak DolphinSessionMenu* weakSelf = self;
  self.readSettings(self.wii, self.page == DOLMenuControls ? self.slot : -1, ^(NSDictionary* data) {
    DolphinSessionMenu* strongSelf = weakSelf;
    if (!strongSelf) return;
    strongSelf.loading = NO;
    strongSelf.snapshot = data;
    [strongSelf.tableView reloadData];
    if (!data && strongSelf.view.window) [strongSelf showFailure];
  });
}

- (void)resumePressed {
  if (self.page == DOLMenuRecording && [self.recordingSnapshot[@"busy"] boolValue]) return;
  if (!self.loading && self.resumeGame) self.resumeGame();
}

- (void)showFailure {
  UIAlertController* alert = [UIAlertController alertControllerWithTitle:[self text:@"settingsFailed"]
      message:nil preferredStyle:UIAlertControllerStyleAlert];
  [alert addAction:[UIAlertAction actionWithTitle:[self text:@"close"] style:UIAlertActionStyleCancel handler:nil]];
  [self presentViewController:alert animated:YES completion:nil];
}

- (DolphinSessionMenu*)child:(DOLMenuPage)page title:(NSString*)title {
  DolphinSessionMenu* child = [[self.class alloc] init];
  child.labels = self.labels;
  child.page = page;
  child.title = title;
  child.wii = self.wii;
  child.shakeSession = self.page == DOLMenuRoot ? self.wii : self.shakeSession;
  child.gameTitle = self.gameTitle;
  child.gameId = self.gameId;
  child.stateActionsAvailable = self.stateActionsAvailable;
  child.slot = self.slot;
  child.snapshot = self.snapshot;
  child.readSettings = self.readSettings;
  child.applySettings = self.applySettings;
  child.openDisplaySettings = self.openDisplaySettings;
  child.openShaderSettings = self.openShaderSettings;
  child.openTextureSettings = self.openTextureSettings;
  child.openTouchEditor = self.openTouchEditor;
  child.readTouchHideWithController = self.readTouchHideWithController;
  child.setTouchHideWithController = self.setTouchHideWithController;
  child.openNetPlay = self.openNetPlay;
  child.readNetPlayButtonHidden = self.readNetPlayButtonHidden;
  child.setNetPlayButtonHidden = self.setNetPlayButtonHidden;
  child.makeTranslationSettings = self.makeTranslationSettings;
  child.readTranslationSummary = self.readTranslationSummary;
  child.metalFXSpatialAvailable = self.metalFXSpatialAvailable;
  child.metalFXFrameGenAvailable = self.metalFXFrameGenAvailable;
  child.proMotion120HzAvailable = self.proMotion120HzAvailable;
  child.readStates = self.readStates;
  child.performStateOperation = self.performStateOperation;
  child.readCheats = self.readCheats;
  child.performCheatCommand = self.performCheatCommand;
  child.cheatsSnapshot = self.cheatsSnapshot;
  child.readRecording = self.readRecording;
  child.toggleRecording = self.toggleRecording;
  child.shareRecording = self.shareRecording;
  child.resumeGame = self.resumeGame;
  child.quitGame = self.quitGame;
  child.restartGame = self.restartGame;
  child.binding = self.binding;
  child.returnPage = self.returnPage;
  return child;
}

- (BOOL)isMetalFXSpatialAvailable {
  return self.metalFXSpatialAvailable ? self.metalFXSpatialAvailable.boolValue : DOLMetalFXSpatialSupported();
}

- (BOOL)isMetalFXFrameGenAvailable {
  return self.metalFXFrameGenAvailable ? self.metalFXFrameGenAvailable.boolValue : DOLMetalFXFrameGenSupported();
}

- (BOOL)isProMotion120HzAvailable {
  return self.proMotion120HzAvailable ? self.proMotion120HzAvailable.boolValue : DOLDisplaySupportsProMotion120Hz(self.view);
}

- (NSInteger)numberOfSectionsInTableView:(UITableView*)tableView {
  if (self.page == DOLMenuGraphics) return self.snapshot ? 2 : 1;
  if (self.page != DOLMenuControls) return 1;
  return [self bindingsSection] + 1;
}

- (NSInteger)tableView:(UITableView*)tableView numberOfRowsInSection:(NSInteger)section {
  switch (self.page) {
    case DOLMenuRoot: return self.rootKeys.count;
    case DOLMenuRecording: return 2;
    case DOLMenuTouchControls: return 2;
    case DOLMenuNetPlay: return 2;
    case DOLMenuSaveStates:
    case DOLMenuLoadStates: return [self.snapshot[@"slots"] count];
    case DOLMenuConsole: return self.snapshot ? 2 : 0;
    case DOLMenuGraphics:
      if (!self.snapshot) return 0;
      if (section == 1) return 2;
      return 4 + (self.openDisplaySettings?1:0) + (self.openShaderSettings?1:0) + (self.openTextureSettings?1:0);
    case DOLMenuHacks: return self.snapshot ? 8 : 0;
    case DOLMenuCheats:
      return self.cheatsSnapshot ? 5 +
          [self.cheatsSnapshot[@"gecko"] count] +
          [self.cheatsSnapshot[@"actionReplay"] count] : 0;
    case DOLMenuControls:
      // Wii: controller type, player, physical controller, extension, phone
      // shake on/off, phone shake sensitivity (Build 442), controller profile.
      if (section == 0) return self.wii ? 7 : 3;
      if ([self isShakeAssignmentSection:section]) return 1;
      return [self.snapshot[@"controls"] count];
    case DOLMenuDevices: return [self.snapshot[@"devices"] count] + 1;
    default: return self.choices.count;
  }
}

- (NSString*)tableView:(UITableView*)tableView titleForHeaderInSection:(NSInteger)section {
  if (self.page == DOLMenuGraphics && section == 1) return DOLMetalFXText(@"section", self.labels[@"__locale"]);
  if (self.page == DOLMenuControls && section == [self bindingsSection]) return [self text:@"bindings"];
  return nil;
}

- (NSString*)tableView:(UITableView*)tableView titleForFooterInSection:(NSInteger)section {
  if (self.page == DOLMenuGraphics) {
    return section == 1 ? DOLMetalFXText(@"help", self.labels[@"__locale"]) : [self text:@"graphicsHelp"];
  }
  if (self.page == DOLMenuHacks) return [self text:@"hacksHelp"];
  if (self.page == DOLMenuCheats) {
    NSString* help=[NSString stringWithFormat:@"%@\n%@",NeoCheatText(@"helpExact",self.labels[@"__locale"]),NeoCheatText(@"helpDelete",self.labels[@"__locale"])];
    if(self.stateMessage.length) help=[NSString stringWithFormat:@"%@\n\n%@",self.stateMessage,help];
    if (self.cheatsSnapshot && ![self.cheatsSnapshot[@"gecko"] count] &&
        ![self.cheatsSnapshot[@"actionReplay"] count]) {
      return [NSString stringWithFormat:@"%@\n%@ · r%@\n\n%@",
          [self text:@"noCheatsAvailable"], self.cheatsSnapshot[@"gameId"] ?: @"",
          self.cheatsSnapshot[@"revision"] ?: @0, help];
    }
    return help;
  }
  if (self.page == DOLMenuRecording) {
    NSString* help = [self text:@"recordingHelp"];
    return self.stateMessage ? [NSString stringWithFormat:@"%@\n\n%@",
        [self text:self.stateMessage], help] : help;
  }
  if (self.page == DOLMenuSaveStates || self.page == DOLMenuLoadStates) {
    NSString* help = [self text:@"savestatesHelp"];
    return self.stateMessage ? [NSString stringWithFormat:@"%@\n\n%@", [self text:self.stateMessage], help] : help;
  }
  if (self.page == DOLMenuConsole) return [self text:@"languageHelp"];
  if (self.page == DOLMenuTouchControls)
    return [NSString stringWithFormat:@"%@\n\n%@", self.labels[@"touch.hideWithControllerHelp"] ?: @"",
        self.labels[@"touch.dolphinPlayerOneNote"] ?: @""];
  if (self.page == DOLMenuNetPlay)
    return self.labels[@"netplay.menuHelp"] ?: @"Browse live public Netplay parties, create a room, or hide the floating multiplayer button while keeping Netplay accessible here.";
  if (self.page == DOLMenuControls && section == 0 && self.wii)
    return [NSString stringWithFormat:@"%@\n\n%@", DOLPhoneShakeText(@"help",self.labels[@"__locale"]),
            [self text:@"shakeSensitivityHelp"]];
  if (self.page == DOLMenuControls && [self isShakeAssignmentSection:section])
    return [self text:@"shakeAssignHelp"];
  if (self.page == DOLMenuControls && section == [self bindingsSection]) return [self text:@"bindingsHelp"];
  return nil;
}

- (void)tableView:(UITableView*)tableView willDisplayFooterView:(UIView*)view forSection:(NSInteger)section {
  if([view isKindOfClass:UITableViewHeaderFooterView.class]) {
    UITableViewHeaderFooterView* footer=(UITableViewHeaderFooterView*)view;
    footer.contentView.backgroundColor=UIColor.systemGroupedBackgroundColor;
    footer.textLabel.textColor=UIColor.labelColor;
    footer.textLabel.font=[UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    footer.textLabel.adjustsFontForContentSizeCategory=YES;
    footer.textLabel.numberOfLines=0;
  }
}

- (NSString*)graphicsValue:(NSString*)key {
  NSNumber* raw = self.snapshot[@"graphics"][key];
  NSInteger value = raw.integerValue;
  if ([key isEqual:@"resolution"]) return value == 0 ? [self text:@"auto"] : [NSString stringWithFormat:@"%ld×", (long)value];
  if ([key isEqual:@"vsync"]) return [self text:value ? @"on" : @"off"];
  if ([key isEqual:@"anisotropy"]) return value < 0 ? [self text:@"auto"] : [NSString stringWithFormat:@"%ld×", 1L << MIN(value, 4)];
  NSArray* aspects = @[[self text:@"auto"], @"16:9", @"4:3", [self text:@"stretch"]];
  return value >= 0 && value < aspects.count ? aspects[value] : [self text:@"custom"];
}

- (UITableViewCell*)tableView:(UITableView*)tableView cellForRowAtIndexPath:(NSIndexPath*)indexPath {
  UITableViewCell* cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
  cell.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
  cell.tintColor = UIColor.systemIndigoColor;
  cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
  cell.textLabel.textColor = UIColor.labelColor;
  cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
  cell.textLabel.numberOfLines = 0;
  cell.detailTextLabel.numberOfLines = 0;
  cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
  NSInteger row = indexPath.row;
  if (self.page == DOLMenuRoot) {
    NSString* key = self.rootKeys[row];
    cell.textLabel.text = [self text:key];
    NSDictionary<NSString*, NSString*>* symbols = @{
      @"graphics": @"display",
      @"hacks": @"wrench.and.screwdriver",
      @"cheats": @"bolt.shield",
      @"controls": @"gamecontroller",
      @"touchControls": @"hand.tap",
      @"console": @"gearshape.2",
      @"translation": @"translate",
      @"saveState": @"square.and.arrow.down",
      @"loadState": @"square.and.arrow.up",
      @"recording": @"record.circle",
      @"resume": @"play.fill",
      @"quit": @"xmark.circle",
    };
    cell.imageView.image = [key isEqual:@"netplay"]
        ? DOLNetPlayIconImage(CGSizeMake(24, 24))
        : [UIImage systemImageNamed:symbols[key] ?: @"circle"];
    cell.imageView.tintColor = [key isEqual:@"quit"] ? UIColor.systemRedColor
        : ([key isEqual:@"netplay"] ? UIColor.systemTealColor : UIColor.systemIndigoColor);
    if ([key isEqual:@"quit"]) cell.textLabel.textColor = UIColor.systemRedColor;
    if ([key isEqual:@"netplay"] && self.readNetPlayButtonHidden && self.readNetPlayButtonHidden()) {
      cell.detailTextLabel.text = self.labels[@"netplay.hudButtonHiddenShort"] ?: @"Button hidden";
    }
    if ([key isEqual:@"touchControls"]) {
      cell.detailTextLabel.text = self.labels[@"touch.touchControlsDetail"];
      cell.accessibilityIdentifier = @"dolphin.menu.touchControls";
    }
    if ([key isEqual:@"translation"]) {
      cell.detailTextLabel.text = self.readTranslationSummary ? self.readTranslationSummary() : nil;
      cell.accessibilityIdentifier = @"dolphin.menu.autoTranslation";
    }
  } else if (self.page == DOLMenuNetPlay) {
    if (row == 0) {
      cell.textLabel.text = self.labels[@"netplay.openSheet"] ?: @"Open Netplay";
      cell.detailTextLabel.text = self.labels[@"netplay.openSheetDetail"] ?: @"Live parties, join or host a room";
      cell.imageView.image = DOLNetPlayIconImage(CGSizeMake(24, 24));
      cell.imageView.tintColor = UIColor.systemTealColor;
      cell.accessibilityIdentifier = @"dolphin.menu.openNetPlay";
    } else {
      const BOOL hidden = self.readNetPlayButtonHidden ? self.readNetPlayButtonHidden() : NO;
      cell.textLabel.text = self.labels[@"netplay.hudButtonToggle"] ?: @"In-game Netplay button";
      cell.detailTextLabel.text = hidden
          ? (self.labels[@"netplay.hudButtonHiddenShort"] ?: @"Hidden")
          : (self.labels[@"netplay.hudButtonShownShort"] ?: @"Visible");
      cell.accessoryType = UITableViewCellAccessoryNone;
      cell.accessibilityIdentifier = @"dolphin.menu.toggleNetPlayButton";
    }
  } else if (self.page == DOLMenuTouchControls) {
    if (row == 0) {
      cell.textLabel.text = self.labels[@"touch.editTouchControls"] ?: @"Edit touch controls";
      cell.detailTextLabel.text = self.labels[@"touch.editTouchControlsDetail"];
      cell.imageView.image = [UIImage systemImageNamed:@"slider.horizontal.3"];
      cell.accessibilityIdentifier = @"dolphin.menu.editTouchControls";
    } else {
      const BOOL hide = self.readTouchHideWithController ? self.readTouchHideWithController() : YES;
      cell.textLabel.text = self.labels[@"touch.hideWithController"] ?: @"Hide touch controls when a controller is connected";
      cell.detailTextLabel.text = [self text:hide ? @"on" : @"off"];
      cell.accessoryType = UITableViewCellAccessoryNone;
      cell.accessibilityIdentifier = @"dolphin.menu.hideTouchWithController";
    }
  } else if (self.page == DOLMenuCheats) {
    NSArray* gecko = [self.cheatsSnapshot[@"gecko"] isKindOfClass:NSArray.class]
        ? self.cheatsSnapshot[@"gecko"] : @[];
    NSArray* actionReplay = [self.cheatsSnapshot[@"actionReplay"] isKindOfClass:NSArray.class]
        ? self.cheatsSnapshot[@"actionReplay"] : @[];
    if (row == 0) {
      cell.textLabel.text = [self text:@"enableCheats"];
      cell.detailTextLabel.text = [self text:
          [self.cheatsSnapshot[@"masterEnabled"] boolValue] ? @"on" : @"off"];
    } else if (row == 1) {
      cell.textLabel.text = [self text:@"downloadGecko"];
      cell.detailTextLabel.text = @"RewindBox · Gecko · Action Replay";
      cell.accessibilityIdentifier = @"unifiedCheatCatalogue";
    } else if (row == 2) {
      cell.textLabel.text = NeoCheatText(@"addCheat",self.labels[@"__locale"]);
      cell.detailTextLabel.text = @"Gecko · Action Replay · INI";
    } else if (row == 3) {
      cell.textLabel.text = NeoCheatText(@"searchOther",self.labels[@"__locale"]);
      cell.detailTextLabel.text = [NSString stringWithFormat:@"Dolphin Wiki · %@ · r%@",self.cheatsSnapshot[@"gameId"]?:@"",self.cheatsSnapshot[@"revision"]?:@0];
    } else if (row == 4) {
      cell.textLabel.text=NeoCheatText(@"importFile",self.labels[@"__locale"]);
      cell.detailTextLabel.text=@"TXT · INI · GCT";
      cell.accessibilityIdentifier=@"cheatImportRow";
    } else {
      NSInteger offset = row - 5;
      NSDictionary* item = nil;
      NSString* typeLabel = nil;
      if (offset < (NSInteger)gecko.count) {
        item = gecko[offset];
        typeLabel = [self text:@"geckoCodes"];
      } else {
        offset -= gecko.count;
        if (offset < (NSInteger)actionReplay.count) {
          item = actionReplay[offset];
          typeLabel = [self text:@"actionReplayCodes"];
        }
      }
      cell.textLabel.text = NeoCheatDisplayName(NeoField(item,@"name"));
      NSString* creator = [item[@"creator"] isKindOfClass:NSString.class] ? item[@"creator"] : @"";
      const BOOL blocked = [self.cheatsSnapshot[@"hardcore"] boolValue] &&
          ![item[@"approved"] boolValue] && ![item[@"enabled"] boolValue];
      NSString* detail = creator.length
          ? [NSString stringWithFormat:@"%@ · %@", typeLabel ?: @"", creator]
          : typeLabel;
      cell.detailTextLabel.text = blocked
          ? [NSString stringWithFormat:@"%@ · %@", detail ?: @"", [self text:@"hardcoreCheatBlocked"]]
          : detail;
      cell.accessoryType = [item[@"enabled"] boolValue]
          ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
      if (blocked) {
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.userInteractionEnabled = NO;
        cell.accessibilityTraits |= UIAccessibilityTraitNotEnabled;
      }
    }
  } else if (self.page == DOLMenuRecording) {
    BOOL busy = self.loading || [self.recordingSnapshot[@"busy"] boolValue];
    BOOL hasVideo = [self.recordingSnapshot[@"hasVideo"] boolValue];
    BOOL enabled = !busy && self.recordingSnapshot &&
        (row == 0 ? self.toggleRecording != nil : hasVideo && self.shareRecording != nil &&
            ![self.recordingSnapshot[@"active"] boolValue]);
    cell.textLabel.text = [self text:row == 0
        ? ([self.recordingSnapshot[@"active"] boolValue] ? @"stopRecording" : @"startRecording")
        : @"shareRecording"];
    cell.accessoryType = UITableViewCellAccessoryNone;
    if (busy) cell.detailTextLabel.text = [self text:@"recordingBusy"];
    else if (row == 1 && !hasVideo) cell.detailTextLabel.text = [self text:@"recordingNoVideo"];
    if (!enabled) {
      cell.textLabel.textColor = UIColor.secondaryLabelColor;
      cell.selectionStyle = UITableViewCellSelectionStyleNone;
      cell.accessibilityTraits |= UIAccessibilityTraitNotEnabled;
    }
  } else if (self.page == DOLMenuSaveStates || self.page == DOLMenuLoadStates) {
    NSDictionary* slot = self.snapshot[@"slots"][row];
    NSString* number = [[self text:@"stateSlot"] stringByReplacingOccurrencesOfString:@"{slot}" withString:[slot[@"slot"] stringValue]];
    cell.textLabel.text = self.gameTitle.length ? [NSString stringWithFormat:@"%@ — %@", self.gameTitle, number] : number;
    if ([slot[@"exists"] boolValue]) {
      NSDate* date = [NSDate dateWithTimeIntervalSince1970:[slot[@"modified"] doubleValue]];
      cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@", slot[@"filename"],
          [NSDateFormatter localizedStringFromDate:date dateStyle:NSDateFormatterShortStyle timeStyle:NSDateFormatterShortStyle]];
    } else cell.detailTextLabel.text = [self text:@"stateEmpty"];
    cell.accessoryType = UITableViewCellAccessoryNone;
    if (self.page == DOLMenuLoadStates && ![slot[@"loadable"] boolValue]) {
      cell.textLabel.textColor = UIColor.secondaryLabelColor;
      cell.selectionStyle = UITableViewCellSelectionStyleNone;
      cell.accessibilityTraits |= UIAccessibilityTraitNotEnabled;
      if ([slot[@"exists"] boolValue])
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@", slot[@"filename"], [self text:@"stateFailed"]];
    }
  } else if (self.page == DOLMenuConsole) {
    cell.textLabel.text = [self text:row == 0 ? @"consoleLanguage" : @"restart"];
    if (row == 0) {
      for (NSDictionary* language in self.snapshot[@"console"][@"languages"])
        if ([language[@"selected"] boolValue]) cell.detailTextLabel.text = language[@"name"];
    } else if ([self.snapshot[@"console"][@"restartNeeded"] boolValue]) {
      cell.detailTextLabel.text = [self text:@"restartRequired"];
    }
  } else if (self.page == DOLMenuGraphics) {
    if (indexPath.section == 1) {
      NSString* locale = self.labels[@"__locale"] ?: @"en";
      const BOOL isFrameGen = (row == 1);
      NSString* key = isFrameGen ? @"metalFxFrameGen" : @"metalFxUpscaling";
      const BOOL supported = isFrameGen ? [self isMetalFXFrameGenAvailable] : [self isMetalFXSpatialAvailable];
      NSDictionary* gfx = [self.snapshot[@"graphics"] isKindOfClass:NSDictionary.class] ? self.snapshot[@"graphics"] : nil;
      const BOOL enabled = supported && [gfx[key] boolValue];
      cell.textLabel.text = DOLMetalFXText(isFrameGen ? @"frameGenTitle" : @"spatialTitle", locale);
      cell.accessibilityIdentifier = isFrameGen ? @"dolphin.graphics.metalFxFrameGen" : @"dolphin.graphics.metalFxSpatial";
      if (supported) {
        NSString* onLabel = self.labels[@"on"] ?: DOLPacingText(@"on", locale);
        NSString* offLabel = self.labels[@"off"] ?: DOLPacingText(@"off", locale);
        NSString* stateText = (isFrameGen && enabled && [self isProMotion120HzAvailable])
            ? DOLMetalFXText(@"frameGenOn120Hz", locale)
            : (enabled ? onLabel : offLabel);
        NSString* descText = DOLMetalFXText(isFrameGen ? @"frameGenDetail" : @"spatialDetail", locale);
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@", stateText, descText];
      } else {
        NSString* reasonKey = (isFrameGen && self.metalFXFrameGenAvailable == nil && DOLMetalFXFrameGenRequiresNewerOS())
            ? @"requiresIOS26" : @"unavailable";
        cell.detailTextLabel.text = DOLMetalFXText(reasonKey, locale);
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.accessibilityTraits |= UIAccessibilityTraitNotEnabled;
      }
      return cell;
    }
    if(row==4+(self.openDisplaySettings?1:0)+(self.openShaderSettings?1:0) && self.openTextureSettings){
      cell.textLabel.text=DOLTextureText(@"title",self.labels[@"__locale"]?:@"en");
      cell.detailTextLabel.text=@"PNG · DDS";cell.accessibilityIdentifier=@"dolphinHDTexturesFromMenu";return cell;
    }
    if(row==4 && self.openDisplaySettings){
      cell.textLabel.text=DOLPacingText(@"title",self.labels[@"__locale"]?:@"en");
      cell.detailTextLabel.text=@"60 / 120 Hz · Metal";
      return cell;
    }
    if(row==4+(self.openDisplaySettings?1:0) && self.openShaderSettings){
      NSString* locale=self.labels[@"__locale"]?:@"en";
      cell.textLabel.text=DOLShaderText(@"title",locale);
      cell.detailTextLabel.text=DOLShaderText(@"nextLaunch",locale);
      cell.accessibilityIdentifier=@"dolphinPostProcessingFromMenu";
      return cell;
    }
    NSString* key = @[@"resolution", @"aspect", @"anisotropy", @"vsync"][row];
    cell.textLabel.text = [self text:key];
    cell.detailTextLabel.text = [self graphicsValue:key];
  } else if (self.page == DOLMenuHacks) {
    NSString* key = @[@"viSkip", @"skipEfbAccess", @"ignoreFormatChanges",
        @"efbCopyToTexture", @"deferEfbCopies", @"fastDepth",
        @"disableBoundingBox", @"vertexRounding"][row];
    cell.textLabel.text = [self text:key];
    cell.detailTextLabel.text = [self text:[self.snapshot[@"hacks"][key] boolValue] ? @"on" : @"off"];
  } else if (self.page == DOLMenuControls) {
    if (indexPath.section == 0 && self.wii && row == 4) {
      cell.textLabel.text=DOLPhoneShakeText(@"title",self.labels[@"__locale"]);
      const NSInteger status = [TCManagerInterface phoneShakeRoutingStatus];
      const BOOL enabled = DOLPhoneShakeEnabled();
      const BOOL failed = enabled && (status == 2 || status == 3);
      cell.detailTextLabel.text = failed ? DOLPhoneShakeText(status == 2 ? @"routeFailed" : @"sensorUnavailable", self.labels[@"__locale"])
          : DOLPacingText(enabled ? @"on" : @"off", self.labels[@"__locale"]);
      cell.accessoryType = enabled && !failed ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
      return cell;
    }
    if (indexPath.section == 0 && self.wii && row == 5) {
      // Phone shake sensitivity (Build 442): a local preference read by the
      // Swift detector, never a core request. Tapping cycles the three levels.
      cell.textLabel.text = [self text:@"shakeSensitivity"];
      cell.detailTextLabel.text = [self text:DOLPhoneShakeSensitivityLabelKey(DOLPhoneShakeSensitivity())];
      cell.accessibilityIdentifier = @"dolphinPhoneShakeSensitivity";
      cell.accessoryType = UITableViewCellAccessoryNone;
      return cell;
    }
    if (indexPath.section == 0 && self.wii && row == 6) {
      NSString* locale = self.labels[@"__locale"];
      const auto active = DOLDetectControllerProfileFromSnapshot(self.snapshot, self.slot);
      NSString* detailKey = active == DolphinControllerProfiles::ProfileId::MarioKartWii
          ? @"mkwiiTitle"
          : (active == DolphinControllerProfiles::ProfileId::StandardPhysical ? @"standardTitle" : @"custom");
      cell.textLabel.text = DOLControllerProfileText(@"row", locale);
      cell.detailTextLabel.text = DOLControllerProfileText(detailKey, locale);
      cell.imageView.image = [UIImage systemImageNamed:@"gamecontroller.fill"];
      cell.imageView.tintColor = UIColor.systemIndigoColor;
      cell.accessibilityIdentifier = @"dolphinControllerProfile";
      return cell;
    }
    if ([self isShakeAssignmentSection:indexPath.section]) {
      // One controller button for Shake X, Y and Z (player 1 keeps touch/phone).
      cell.textLabel.text = [self text:@"shakeAssign"];
      cell.detailTextLabel.text = [self shakeAssignmentDetail];
      cell.imageView.image = [UIImage systemImageNamed:@"hand.wave"];
      cell.imageView.tintColor = UIColor.systemIndigoColor;
      cell.accessibilityIdentifier = @"dolphinShakeAssignment";
      return cell;
    }
    if (indexPath.section == 0) {
      cell.textLabel.text = [self text:(self.wii ? @[@"controllerType", @"player", @"physicalController", @"extension"] : @[@"controllerType", @"player", @"physicalController"])[row]];
      if (row == 0) cell.detailTextLabel.text = self.wii ? [self text:@"wiimote"] : @"GameCube";
      if (row == 1) cell.detailTextLabel.text = [NSString stringWithFormat:@"%ld", (long)self.slot + 1];
      if (row == 2) cell.detailTextLabel.text = self.snapshot[@"device"];
      if (row == 3) {
        for (NSDictionary* item in self.snapshot[@"extensions"])
          if ([item[@"selected"] boolValue]) cell.detailTextLabel.text = [self controlLabel:item[@"name"]];
      }
    } else {
      NSDictionary* binding = self.snapshot[@"controls"][row];
      cell.textLabel.text = [NSString stringWithFormat:@"%@ — %@", [self controlLabel:binding[@"group"]], [self controlLabel:binding[@"name"]]];
      NSString* expression = binding[@"expression"];
      cell.detailTextLabel.text = expression.length ? expression : [self text:@"unassigned"];
    }
  } else if (self.page == DOLMenuDevices) {
    cell.textLabel.text = row == 0 ? [self text:@"clearBinding"] : self.snapshot[@"devices"][row - 1][@"name"];
  } else {
    NSDictionary* choice = self.choices[row];
    cell.textLabel.text = choice[@"title"] ?: choice[@"name"];
    if ([choice[@"subtitle"] isKindOfClass:NSString.class])
      cell.detailTextLabel.text = choice[@"subtitle"];
    if ([choice[@"selected"] boolValue]) cell.accessoryType = UITableViewCellAccessoryCheckmark;
    if ([choice[@"disabled"] boolValue]) {
      cell.textLabel.textColor = UIColor.secondaryLabelColor;
      cell.selectionStyle = UITableViewCellSelectionStyleNone;
      cell.accessoryType = UITableViewCellAccessoryNone;
      cell.accessibilityTraits |= UIAccessibilityTraitNotEnabled;
    }
  }
  return cell;
}

- (void)apply:(NSDictionary*)request thenReturn:(BOOL)returnToBindings {
  if (self.loading || !self.applySettings) return;
  if (!DOLSerializeMenuRequest(request)) { [self showFailure]; return; }
  self.loading = YES;
  self.view.userInteractionEnabled = NO;
  self.navigationItem.rightBarButtonItem.enabled = NO;
  __weak DolphinSessionMenu* weakSelf = self;
  self.applySettings(request, ^(BOOL success) {
    DolphinSessionMenu* strongSelf = weakSelf;
    if (!strongSelf) return;
    strongSelf.loading = NO;
    strongSelf.view.userInteractionEnabled = YES;
    strongSelf.navigationItem.rightBarButtonItem.enabled = YES;
    if (!success) { [strongSelf showFailure]; return; }
    if (returnToBindings && strongSelf.returnPage)
      [strongSelf.navigationController popToViewController:strongSelf.returnPage animated:YES];
    else
      [strongSelf.navigationController popViewControllerAnimated:YES];
  });
}

- (NSDictionary*)bindingRequest:(NSString*)expression {
  if ([self.binding[@"id"] isEqual:DOLShakeAssignmentControlId()]) {
    // The bridge writes the three axes itself; this id never reaches the donor.
    if (![expression isKindOfClass:NSString.class]) return nil;
    return @{@"kind": DOLShakeAssignmentKind(), @"expression": expression,
             @"wii": @(self.wii), @"slot": @(self.slot)};
  }
  return @{@"kind": @"binding", @"id": self.binding[@"id"], @"expression": expression,
           @"wii": @(self.wii), @"slot": @(self.slot)};
}

- (void)tableView:(UITableView*)tableView didSelectRowAtIndexPath:(NSIndexPath*)indexPath {
  [tableView deselectRowAtIndexPath:indexPath animated:YES];
  if (self.loading) return;
  NSInteger row = indexPath.row;
  if (indexPath.section < 0 || indexPath.section >= [self numberOfSectionsInTableView:tableView] ||
      row < 0 || row >= [self tableView:tableView numberOfRowsInSection:indexPath.section]) return;
  if (self.page == DOLMenuRoot) {
    NSString* key = self.rootKeys[row];
    if ([key isEqual:@"resume"]) { [self resumePressed]; return; }
    if ([key isEqual:@"quit"]) {
      UIAlertController* alert = [UIAlertController alertControllerWithTitle:[self text:@"quit"]
          message:[self text:@"quitHelp"] preferredStyle:UIAlertControllerStyleAlert];
      [alert addAction:[UIAlertAction actionWithTitle:[self text:@"cancel"] style:UIAlertActionStyleCancel handler:nil]];
      __weak DolphinSessionMenu* weakSelf = self;
      [alert addAction:[UIAlertAction actionWithTitle:[self text:@"quit"] style:UIAlertActionStyleDestructive handler:^(UIAlertAction* action) {
        if (weakSelf.quitGame) weakSelf.quitGame();
      }]];
      [self presentViewController:alert animated:YES completion:nil];
      return;
    }
    if([key isEqual:@"cheats"]){[self.navigationController pushViewController:[self directCheats] animated:YES];return;}
    if ([key isEqual:@"touchControls"]) {
      [self.navigationController pushViewController:[self child:DOLMenuTouchControls title:[self text:key]] animated:YES];
      return;
    }
    if ([key isEqual:@"netplay"]) {
      [self.navigationController pushViewController:[self child:DOLMenuNetPlay title:[self text:key]] animated:YES];
      return;
    }
    if ([key isEqual:@"translation"]) {
      UIViewController* vc = self.makeTranslationSettings ? self.makeTranslationSettings() : nil;
      if (vc) [self.navigationController pushViewController:vc animated:YES];
      return;
    }
    DOLMenuPage page = [key isEqual:@"graphics"] ? DOLMenuGraphics :
        [key isEqual:@"hacks"] ? DOLMenuHacks :
        [key isEqual:@"cheats"] ? DOLMenuCheats :
        [key isEqual:@"controls"] ? DOLMenuControls :
        [key isEqual:@"console"] ? DOLMenuConsole :
        [key isEqual:@"saveState"] ? DOLMenuSaveStates :
        [key isEqual:@"loadState"] ? DOLMenuLoadStates : DOLMenuRecording;
    [self.navigationController pushViewController:[self child:page
        title:[self text:key]] animated:YES];
  } else if (self.page == DOLMenuNetPlay) {
    if (row == 0) {
      if (self.openNetPlay) self.openNetPlay();
    } else if (self.setNetPlayButtonHidden) {
      const BOOL hidden = self.readNetPlayButtonHidden ? self.readNetPlayButtonHidden() : NO;
      self.setNetPlayButtonHidden(!hidden);
      [tableView reloadData];
    }
  } else if (self.page == DOLMenuTouchControls) {
    if (row == 0) {
      if (self.openTouchEditor) self.openTouchEditor();
    } else if (self.setTouchHideWithController) {
      const BOOL hide = self.readTouchHideWithController ? self.readTouchHideWithController() : YES;
      self.setTouchHideWithController(!hide);
      [tableView reloadData];
    }
  } else if (self.page == DOLMenuCheats) {
    if (!self.performCheatCommand || !self.cheatsSnapshot) return;
    if (row == 1) {[self openUnifiedCheatCatalogue];return;}
    if (row == 2) {[self openManualCheatEditor:NO];return;}
    if (row == 4) {[self openManualCheatEditor:YES];return;}
    if (row == 3) {
      NSString* id=NeoField(self.cheatsSnapshot,@"gameId");
      NSString* query=[id stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLQueryAllowedCharacterSet];
      NSURL* url=[NSURL URLWithString:[@"https://wiki.dolphin-emu.org/index.php?title=Special%3ASearch&search=" stringByAppendingString:query?:@""]];
      [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];return;
    }
    NSArray* gecko = [self.cheatsSnapshot[@"gecko"] isKindOfClass:NSArray.class]
        ? self.cheatsSnapshot[@"gecko"] : @[];
    NSArray* actionReplay = [self.cheatsSnapshot[@"actionReplay"] isKindOfClass:NSArray.class]
        ? self.cheatsSnapshot[@"actionReplay"] : @[];
    NSMutableDictionary* request = [NSMutableDictionary dictionary];
    if (row == 0) {
      request[@"kind"] = @"master";
      request[@"enabled"] = @(![self.cheatsSnapshot[@"masterEnabled"] boolValue]);
    } else if (row == 1) {
      NSString* gameTdbId = [self.cheatsSnapshot[@"gameTdbId"] isKindOfClass:NSString.class]
          ? self.cheatsSnapshot[@"gameTdbId"] : @"";
      if (!gameTdbId.length) return;
      request[@"kind"] = @"download";
    } else {
      NSInteger offset = row - 5;
      NSDictionary* item = nil;
      if (offset < (NSInteger)gecko.count) item = gecko[offset];
      else {
        offset -= gecko.count;
        if (offset < (NSInteger)actionReplay.count) item = actionReplay[offset];
      }
      if (!item) return;
      request[@"kind"] = @"toggle";
      request[@"type"] = item[@"type"] ?: @"";
      request[@"index"] = item[@"index"] ?: @(-1);
      request[@"enabled"] = @(![item[@"enabled"] boolValue]);
    }
    self.loading = YES;
    self.navigationController.view.userInteractionEnabled = NO;
    self.navigationItem.rightBarButtonItem.enabled = NO;
    __weak DolphinSessionMenu* weakSelf = self;
    self.performCheatCommand(request, ^(BOOL success, NSDictionary* result) {
      DOLMenuOnMain(^{
        DolphinSessionMenu* menu = weakSelf;
        if (!menu) return;
        menu.loading = NO;
        menu.navigationController.view.userInteractionEnabled = YES;
        menu.navigationItem.rightBarButtonItem.enabled = YES;
        if ([request[@"kind"] isEqual:@"download"]) {
          if (success && [result[@"downloaded"] integerValue] == 0) {
            menu.stateMessage = [menu text:@"noCheatsAvailable"];
          } else if (success) {
            NSInteger added = [result[@"added"] integerValue];
            menu.stateMessage = [[menu text:@"downloadedCodes"]
                stringByReplacingOccurrencesOfString:@"{count}"
                withString:[NSString stringWithFormat:@"%ld",(long)added]];
            if([result[@"sources"] containsObject:@"https://www.gc-forever.com/forums/viewtopic.php?t=2145"]) menu.stateMessage=[menu.stateMessage stringByAppendingFormat:@"\nRalf · gc-forever. %@",NeoCheatText(@"catalogueScope",menu.labels[@"__locale"])];
          } else menu.stateMessage = NeoCheatText(NeoField(result,@"errorKey").length?result[@"errorKey"]:@"networkError",menu.labels[@"__locale"]);
        } else menu.stateMessage = success ? [menu text:@"cheatUpdated"] : [menu text:@"settingsFailed"];
        menu.navigationItem.prompt = menu.stateMessage;
        [menu reloadCheats];
      });
    });
  } else if (self.page == DOLMenuRecording) {
    if ([self.recordingSnapshot[@"busy"] boolValue]) return;
    if (row == 0) [self operateRecording];
    else if (row == 1 && ![self.recordingSnapshot[@"active"] boolValue] &&
             [self.recordingSnapshot[@"hasVideo"] boolValue] && self.shareRecording)
      self.shareRecording();
  } else if (self.page == DOLMenuSaveStates || self.page == DOLMenuLoadStates) {
    NSDictionary* slot = self.snapshot[@"slots"][row];
    BOOL load = self.page == DOLMenuLoadStates;
    if (load && ![slot[@"loadable"] boolValue]) return;
    [self confirmState:slot load:load];
  } else if (self.page == DOLMenuConsole) {
    if (row == 1) { [self confirmRestart]; return; }
    DolphinSessionMenu* child = [self child:DOLMenuChoices title:[self text:@"consoleLanguage"]];
    NSMutableArray* choices = [NSMutableArray array];
    for (NSDictionary* language in self.snapshot[@"console"][@"languages"])
      [choices addObject:@{@"title": language[@"name"], @"selected": language[@"selected"],
        @"request": @{@"kind": @"language", @"wii": @(self.wii), @"value": language[@"value"]}}];
    child.choices = choices;
    [self.navigationController pushViewController:child animated:YES];
  } else if (self.page == DOLMenuGraphics) {
    if (indexPath.section == 1) {
      NSString* locale = self.labels[@"__locale"] ?: @"en";
      const BOOL isFrameGen = (row == 1);
      const BOOL supported = isFrameGen ? [self isMetalFXFrameGenAvailable] : [self isMetalFXSpatialAvailable];
      if (!supported) return;
      NSString* key = isFrameGen ? @"metalFxFrameGen" : @"metalFxUpscaling";
      NSDictionary* gfx = [self.snapshot[@"graphics"] isKindOfClass:NSDictionary.class] ? self.snapshot[@"graphics"] : nil;
      const BOOL enabled = [gfx[key] boolValue];
      NSString* onLabel = (isFrameGen && [self isProMotion120HzAvailable])
          ? DOLMetalFXText(@"frameGenOn120Hz", locale)
          : (self.labels[@"on"] ?: DOLPacingText(@"on", locale));
      NSString* offLabel = self.labels[@"off"] ?: DOLPacingText(@"off", locale);
      DolphinSessionMenu* child = [self child:DOLMenuChoices title:DOLMetalFXText(isFrameGen ? @"frameGenTitle" : @"spatialTitle", locale)];
      child.choices = @[
        @{@"title": offLabel, @"selected": @(!enabled),
          @"request": @{@"kind": @"graphics", @"key": key, @"value": @0}},
        @{@"title": onLabel, @"selected": @(enabled),
          @"request": @{@"kind": @"graphics", @"key": key, @"value": @1}},
      ];
      [self.navigationController pushViewController:child animated:YES];
      return;
    }
    if(row==4+(self.openDisplaySettings?1:0)+(self.openShaderSettings?1:0) && self.openTextureSettings){self.openTextureSettings();return;}
    if(row==4 && self.openDisplaySettings){self.openDisplaySettings();return;}
    if(row==4+(self.openDisplaySettings?1:0) && self.openShaderSettings){self.openShaderSettings();return;}
    NSString* key = @[@"resolution", @"aspect", @"anisotropy", @"vsync"][row];
    NSArray* values;
    NSArray* titles;
    if (row == 0) { values = @[@1, @2, @3, @4]; titles = @[@"1×", @"2×", @"3×", @"4×"]; }
    else if (row == 1) { values = @[@0, @1, @2, @3]; titles = @[[self text:@"auto"], @"16:9", @"4:3", [self text:@"stretch"]]; }
    else if (row == 2) { values = @[@(-1), @0, @1, @2, @3, @4]; titles = @[[self text:@"auto"], @"1×", @"2×", @"4×", @"8×", @"16×"]; }
    else { values = @[@0, @1]; titles = @[[self text:@"off"], [self text:@"on"]]; }
    NSMutableArray* choices = [NSMutableArray array];
    for (NSUInteger index = 0; index < values.count; index++)
      [choices addObject:@{@"title": titles[index], @"selected": @([self.snapshot[@"graphics"][key] isEqual:values[index]]),
        @"request": @{@"kind": @"graphics", @"key": key, @"value": values[index]}}];
    DolphinSessionMenu* child = [self child:DOLMenuChoices title:[self text:key]];
    child.choices = choices;
    [self.navigationController pushViewController:child animated:YES];
  } else if (self.page == DOLMenuHacks) {
    NSString* key = @[@"viSkip", @"skipEfbAccess", @"ignoreFormatChanges",
        @"efbCopyToTexture", @"deferEfbCopies", @"fastDepth",
        @"disableBoundingBox", @"vertexRounding"][row];
    const BOOL enabled = [self.snapshot[@"hacks"][key] boolValue];
    DolphinSessionMenu* child = [self child:DOLMenuChoices title:[self text:key]];
    child.choices = @[
      @{@"title": [self text:@"off"], @"selected": @(!enabled),
        @"request": @{@"kind": @"hack", @"key": key, @"value": @NO}},
      @{@"title": [self text:@"on"], @"selected": @(enabled),
        @"request": @{@"kind": @"hack", @"key": key, @"value": @YES}},
    ];
    [self.navigationController pushViewController:child animated:YES];
  } else if (self.page == DOLMenuControls) {
  if (self.wii && indexPath.section == 0 && row == 4) {
    [NSUserDefaults.standardUserDefaults setBool:!DOLPhoneShakeEnabled() forKey:DOLPhoneShakeKey];
    [NSNotificationCenter.defaultCenter postNotificationName:@"NeoStation.Dolphin.PhoneShakeChanged" object:nil];
    [tableView reloadData];
    return;
  }
  if (self.wii && indexPath.section == 0 && row == 5) {
    // low → medium → high → low. The overlay re-reads the level on the same
    // notification as the on/off switch; no core setting is written.
    DOLPhoneShakeApplySettings(nil, DOLPhoneShakeNextSensitivity(DOLPhoneShakeSensitivity()));
    [tableView reloadData];
    return;
  }
  if (self.wii && indexPath.section == 0 && row == 6) {
    if (!self.snapshot) return;
    NSString* locale = self.labels[@"__locale"];
    const BOOL hasPhysical = DOLHasPhysicalControllerInSnapshot(self.snapshot);
    const auto active = DOLDetectControllerProfileFromSnapshot(self.snapshot, self.slot);
    const std::string idStr = self.gameId.UTF8String ? std::string(self.gameId.UTF8String) : std::string();
    const std::string titleStr = self.gameTitle.UTF8String ? std::string(self.gameTitle.UTF8String) : std::string();
    const BOOL mkwiiPreloaded =
        DolphinControllerProfiles::RecommendedProfileForGame(idStr, titleStr) ==
            DolphinControllerProfiles::ProfileId::MarioKartWii;
    NSString* mkwiiSubtitle = DOLControllerProfileText(@"mkwiiSubtitle", locale);
    if (mkwiiPreloaded) {
      mkwiiSubtitle = [NSString stringWithFormat:@"%@ · %@",
          DOLControllerProfileText(@"preloadedPrefix", locale), mkwiiSubtitle];
    }
    DolphinSessionMenu* child = [self child:DOLMenuChoices title:DOLControllerProfileText(@"row", locale)];
    child.choices = @[
      @{
        @"title": DOLControllerProfileText(@"mkwiiTitle", locale),
        @"subtitle": hasPhysical
            ? mkwiiSubtitle
            : DOLControllerProfileText(@"connectController", locale),
        @"selected": @(active == DolphinControllerProfiles::ProfileId::MarioKartWii),
        @"disabled": @(!hasPhysical),
        @"request": @{@"kind": DOLControllerProfileKind(), @"profile": @"mkwii",
                      @"wii": @YES, @"slot": @(self.slot)},
      },
      @{
        @"title": DOLControllerProfileText(@"standardTitle", locale),
        @"subtitle": hasPhysical
            ? DOLControllerProfileText(@"standardSubtitle", locale)
            : DOLControllerProfileText(@"connectController", locale),
        @"selected": @(active == DolphinControllerProfiles::ProfileId::StandardPhysical),
        @"disabled": @(!hasPhysical),
        @"request": @{@"kind": DOLControllerProfileKind(), @"profile": @"standard_physical",
                      @"wii": @YES, @"slot": @(self.slot)},
      },
    ];
    child.returnPage = self;
    [self.navigationController pushViewController:child animated:YES];
    return;
  }
    if ([self isShakeAssignmentSection:indexPath.section]) {
      if (!self.snapshot) return;
      DolphinSessionMenu* child = [self child:DOLMenuDevices title:[self text:@"chooseInput"]];
      child.binding = @{@"id": DOLShakeAssignmentControlId(), @"group": @"Shake", @"name": @"X/Y/Z"};
      child.returnPage = self;
      [self.navigationController pushViewController:child animated:YES];
      return;
    }
    if (indexPath.section == [self bindingsSection]) {
      DolphinSessionMenu* child = [self child:DOLMenuDevices title:[self text:@"chooseInput"]];
      child.binding = self.snapshot[@"controls"][row];
      child.returnPage = self;
      [self.navigationController pushViewController:child animated:YES];
      return;
    }
    DolphinSessionMenu* child = [self child:DOLMenuChoices title:[self text:(self.wii ? @[@"controllerType", @"player", @"physicalController", @"extension"] : @[@"controllerType", @"player", @"physicalController"])[row]]];
    NSMutableArray* choices = [NSMutableArray array];
    if (row == 0) {
      [choices addObject:@{@"title": @"GameCube", @"wii": @NO}];
      [choices addObject:@{@"title": [self text:@"wiimote"], @"wii": @YES}];
    } else if (row == 1) {
      for (NSInteger index = 0; index < 4; index++)
        [choices addObject:@{@"title": [NSString stringWithFormat:@"%ld", (long)index + 1], @"slot": @(index)}];
    } else if (row == 2) {
      for (NSDictionary* device in self.snapshot[@"devices"]) {
        NSString* name = device[@"name"];
        if (![name hasPrefix:@"MFi/"] && ![name isEqual:self.wii ? @"iOS/4/Touchscreen" : @"iOS/0/Touchscreen"]) continue;
        [choices addObject:@{@"title": name, @"selected": @([name isEqual:self.snapshot[@"device"]]),
          @"request": @{@"kind": @"device", @"device": name, @"wii": @(self.wii), @"slot": @(self.slot)}}];
      }
    } else {
      for (NSDictionary* extension in self.snapshot[@"extensions"])
        [choices addObject:@{@"title": [self controlLabel:extension[@"name"]], @"selected": extension[@"selected"],
          @"request": @{@"kind": @"extension", @"group": extension[@"group"], @"index": extension[@"index"],
            @"wii": @(self.wii), @"slot": @(self.slot)}}];
    }
    child.choices = choices;
    child.returnPage = self;
    [self.navigationController pushViewController:child animated:YES];
  } else if (self.page == DOLMenuDevices) {
    if (row == 0) { [self apply:[self bindingRequest:@""] thenReturn:YES]; return; }
    DolphinSessionMenu* child = [self child:DOLMenuInputs title:[self text:@"chooseInput"]];
    child.choices = self.snapshot[@"devices"][row - 1][@"inputs"];
    [self.navigationController pushViewController:child animated:YES];
  } else if (self.page == DOLMenuInputs) {
    [self apply:[self bindingRequest:self.choices[row][@"expression"]] thenReturn:YES];
  } else if (self.page == DOLMenuChoices) {
    if (row < 0 || row >= self.choices.count) return;
    NSDictionary* choice = self.choices[row];
    if (![choice isKindOfClass:NSDictionary.class]) { [self showFailure]; return; }
    if ([choice[@"disabled"] boolValue]) return;
    if (choice[@"wii"] || choice[@"slot"]) {
      if (choice[@"wii"]) self.returnPage.wii = [choice[@"wii"] boolValue];
      if (choice[@"slot"]) self.returnPage.slot = [choice[@"slot"] integerValue];
      [self.navigationController popViewControllerAnimated:YES];
    } else {
      [self apply:choice[@"request"] thenReturn:NO];
    }
  }
}

- (void)confirmRestart {
  UIAlertController* alert = [UIAlertController alertControllerWithTitle:[self text:@"restart"]
      message:[self text:@"restartHelp"] preferredStyle:UIAlertControllerStyleAlert];
  [alert addAction:[UIAlertAction actionWithTitle:[self text:@"cancel"] style:UIAlertActionStyleCancel handler:nil]];
  __weak DolphinSessionMenu* weakSelf = self;
  [alert addAction:[UIAlertAction actionWithTitle:[self text:@"restart"] style:UIAlertActionStyleDestructive handler:^(UIAlertAction* action) {
    if (weakSelf.restartGame) weakSelf.restartGame();
  }]];
  [self presentViewController:alert animated:YES completion:nil];
}

// Follows the session: a portrait-only skin gives the application a portrait
// mask (DOLOrientation), where a landscape-only menu would have no
// orientation in common with it. Landscape when no skin changed the mask.
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
  const UIInterfaceOrientationMask session = DOLOrientationGameMask();
  return session != 0 ? session : UIInterfaceOrientationMaskLandscape;
}
- (NSDictionary*)removableCheatAt:(NSIndexPath*)path {
  if(self.loading)return nil;
  if(self.page!=DOLMenuCheats || path.row<5)return nil;
  NSArray* items=[(self.cheatsSnapshot[@"gecko"]?:@[]) arrayByAddingObjectsFromArray:self.cheatsSnapshot[@"actionReplay"]?:@[]];
  NSInteger index=path.row-5;NSDictionary* item=index<(NSInteger)items.count?items[index]:nil;
  return [item[@"userDefined"] boolValue] ? item:nil;
}
- (void)confirmDeleteCheatAt:(NSIndexPath*)path {
  NSDictionary* item=[self removableCheatAt:path];if(!item)return;
  NSString* locale=self.labels[@"__locale"];
  NSString* message=[NeoCheatText(@"deleteConfirm",locale) stringByReplacingOccurrencesOfString:@"{name}" withString:NeoCheatDisplayName(NeoField(item,@"name"))];
  UIAlertController* alert=[UIAlertController alertControllerWithTitle:NeoCheatText(@"deleteCheat",locale) message:message preferredStyle:UIAlertControllerStyleAlert];
  [alert addAction:[UIAlertAction actionWithTitle:NeoCheatText(@"cancel",locale) style:UIAlertActionStyleCancel handler:nil]];
  NSMutableDictionary* request=[self.cheatsSnapshot mutableCopy];
  [request addEntriesFromDictionary:item];request[@"kind"]=@"delete";
  __weak DolphinSessionMenu* weakSelf=self;
  [alert addAction:[UIAlertAction actionWithTitle:NeoCheatText(@"deleteCheat",locale) style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction* action){
    DolphinSessionMenu* menu=weakSelf;if(!menu || menu.loading)return;
    menu.loading=YES;menu.navigationItem.rightBarButtonItem.enabled=NO;
    void (^finished)(NSDictionary*)=^(NSDictionary* result){dispatch_async(dispatch_get_main_queue(),^{
      DolphinSessionMenu* screen=weakSelf;if(!screen)return;
      screen.loading=NO;screen.navigationItem.rightBarButtonItem.enabled=YES;
      NSString* message=NeoCheatText([result[@"success"] boolValue]?@"deleted":NeoField(result,@"errorKey"),locale);
      screen.stateMessage=message;screen.navigationItem.prompt=message;
      [screen reloadCheats];
    });};
    menu.performCheatCommand(request,^(BOOL success,NSDictionary* result){finished(result?:NeoCheatFailure(@"writeFailed"));});
  }]];
  [self presentViewController:alert animated:YES completion:nil];
}
- (UISwipeActionsConfiguration*)tableView:(UITableView*)tableView trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath*)path {
  if(![self removableCheatAt:path])return nil;
  __weak DolphinSessionMenu* weakSelf=self;
  UIContextualAction* action=[UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive title:NeoCheatText(@"deleteCheat",self.labels[@"__locale"]) handler:^(__unused UIContextualAction* action,__unused UIView* view,void (^completion)(BOOL)){
    completion(NO);[weakSelf confirmDeleteCheatAt:path];
  }];
  UISwipeActionsConfiguration* config=[UISwipeActionsConfiguration configurationWithActions:@[action]];config.performsFirstActionWithFullSwipe=NO;return config;
}
- (UIContextMenuConfiguration*)tableView:(UITableView*)tableView contextMenuConfigurationForRowAtIndexPath:(NSIndexPath*)path point:(CGPoint)point {
  if(![self removableCheatAt:path])return nil;
  __weak DolphinSessionMenu* weakSelf=self;
  return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil actionProvider:^UIMenu*(NSArray<UIMenuElement*>* suggested){
    UIAction* action=[UIAction actionWithTitle:NeoCheatText(@"deleteCheat",self.labels[@"__locale"]) image:[UIImage systemImageNamed:@"trash"] identifier:nil handler:^(__unused UIAction* selected){[weakSelf confirmDeleteCheatAt:path];}];
    action.attributes=UIMenuElementAttributesDestructive;return [UIMenu menuWithTitle:@"" children:@[action]];
  }];
}

@end
