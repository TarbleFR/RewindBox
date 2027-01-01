#!/usr/bin/env python3
"""Execute the actual ARMSX2 Graphics menu on UIKit (iOS Simulator), without a VM.

The host application links the production menu, the shared RA restriction labels,
the native localization, the unified cheat catalogue classes the menu
imports since Build 474 and the HD textures page (Build 485, fake host). No
emulator core, GPU, JIT or device is involved: this proves navigation,
labels, the levels offered and the commands sent.
"""
from pathlib import Path
import json
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'test'))
from libretro_ios_syntax_test import stage_dependency_headers  # noqa: E402
from touch_layout_support import stage_touch_layout, CLASSES as TOUCH_CLASSES  # noqa: E402
TOUCH_STRINGS = TOUCH_CLASSES / 'NeoTouchLayoutStrings.m'

CLASSES = ROOT / 'packages/armsx2_internal_bridge/ios/Classes'
CATALOGUE = ROOT / 'packages/neo_cheat_catalog/ios/Classes'
RA_STRINGS = ROOT / 'packages/retro_achievements_session/ios/Classes/RBRALocalization.m'

APP = r'''
#import <UIKit/UIKit.h>
#import <rewind_translation/RewindTranslation.h>
NSString* RBTranslationMenuTitle(NSString* _Nullable locale) {
  return [locale hasPrefix:@"fr"] ? @"Traduction" : @"Translation";
}
NSString* RBRecordingMenuTitle(NSString* _Nullable locale) {
  return [locale hasPrefix:@"fr"] ? @"Enregistrement vidéo" : @"Video recording";
}
NSString* RBRecordingMenuSummary(NSString* _Nullable locale) {
  return [locale hasPrefix:@"fr"] ? @"60 i/s" : @"60 fps";
}
@implementation RBRecordingMenuViewController
+ (instancetype)controllerForEngine:(NSString*)engineFolder
                             locale:(nullable NSString*)locale
                   onCloseAndResume:(nullable dispatch_block_t)onCloseAndResume {
  (void)engineFolder; (void)locale; (void)onCloseAndResume;
  return [[RBRecordingMenuViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
}
@end
@interface ARMSX2GraphicsTestDelegate : UIResponder <UIApplicationDelegate>
@property(nonatomic, strong) UIWindow* window;
@end
@implementation ARMSX2GraphicsTestDelegate
- (BOOL)application:(UIApplication*)application didFinishLaunchingWithOptions:(NSDictionary*)options {
  self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
  self.window.rootViewController = [UIViewController new];
  [self.window makeKeyAndVisible];
  return YES;
}
@end
int main(int argc, char** argv) {
  @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(ARMSX2GraphicsTestDelegate.class)); }
}
'''

TESTS = r'''
#import <XCTest/XCTest.h>
#import <UIKit/UIKit.h>
#import "Armsx2SessionMenu.h"
#import "ARMSX2TexturePage.h"
@interface Armsx2SessionMenu (GraphicsTesting)
- (void)resumePressed;
- (void)updateSearchResultsForSearchController:(UISearchController*)search;
@end
// Build 485: the HD textures page's own steps, driven without Files or alerts.
@interface ARMSX2TexturePage (GraphicsTesting)
@property(nonatomic, copy) NSString* message;
- (void)inspected:(NSDictionary*)inspection;
- (NSString*)confirmationMessage:(NSDictionary*)inspection;
- (void)install:(NSString*)token allow:(BOOL)allow;
- (void)switchChanged:(UISwitch*)toggle;
- (void)performRemove;
- (void)cancelImport;
@end
// The bridge as the page sees it: answers set by each test, every call recorded.
@interface ARMSX2FakeTextureHost : NSObject <ARMSX2TextureHost>
@property(nonatomic, strong) NSMutableDictionary* state;
@property(nonatomic, strong) NSMutableArray<NSString*>* calls;
@property(nonatomic, assign) BOOL live;
@property(nonatomic, copy) NSDictionary* installResult;
@property(nonatomic, copy) NSDictionary* enableResult;
@end
@implementation ARMSX2FakeTextureHost
- (instancetype)init {
 if ((self=[super init])) {
  _calls=[NSMutableArray array];_live=YES;
  _state=[@{@"formats":@{@"bcTextures":@NO,@"astcTextures":@YES},
   @"game":@{@"serial":@"SLUS-21137",@"source":@"session",@"region":@"NTSC-U",@"version":@"1.01",@"crc":@"ABCD1234",@"title":@"Ratchet"},
   @"pack":@{@"installed":@YES,@"external":@NO,@"files":@4,@"bytes":@(3*1024*1024),@"named":@3,@"mips":@1,
             @"formats":@{@"png":@2,@"ddsBc1":@1},@"source":@"Ratchet-HD.zip",@"packSerial":@"SLUS-21137",
             @"folder":@"ARMSX2/textures/SLUS-21137/replacements",@"enabled":@YES,@"iniEnabled":@YES,@"globalEnabled":@NO},
   @"engine":@{@"available":@YES,@"effective":@YES,@"hardware":@YES,@"indexed":@120,@"loaded":@8,
               @"cacheBytes":@(64*1024*1024),@"budgetBytes":@(512*1024*1024),@"budgetReached":@NO,
               @"async":@YES,@"precache":@NO,@"bcTextures":@NO,@"astcTextures":@YES}} mutableCopy];
 }
 return self;
}
- (void)textureReadState:(void (^)(NSDictionary*))completion { [self.calls addObject:@"read"]; completion([self.state copy]); }
- (void)textureInspectURL:(NSURL*)url progress:(ARMSX2TextureProgress)progress completion:(void (^)(NSDictionary*))completion {
 [self.calls addObject:@"inspect"]; completion(@{@"success":@NO,@"error":@"format"});
}
- (void)textureInstall:(NSString*)token allowMismatch:(BOOL)allow progress:(ARMSX2TextureProgress)progress completion:(void (^)(NSDictionary*))completion {
 [self.calls addObject:[NSString stringWithFormat:@"install %@ %d",token,(int)allow]];
 progress(0.5,@"installing");completion(self.installResult);
}
- (void)textureCancel:(NSString*)token { [self.calls addObject:[@"cancel " stringByAppendingString:token]]; }
- (void)textureDiscard:(NSString*)token { [self.calls addObject:[@"discard " stringByAppendingString:token]]; }
- (void)textureCancelInspection { [self.calls addObject:@"cancelInspection"]; }
- (void)textureSetEnabled:(BOOL)enabled completion:(void (^)(NSDictionary*))completion {
 [self.calls addObject:[NSString stringWithFormat:@"enable %d",(int)enabled]];
 completion(self.enableResult ?: @{@"success":@YES,@"message":enabled?@"enabledLive":@"disabledLive"});
}
- (void)textureRemove:(void (^)(NSDictionary*))completion { [self.calls addObject:@"remove"]; completion(@{@"success":@YES}); }
- (BOOL)textureLive { return self.live; }
@end
@interface ARMSX2GraphicsTests : XCTestCase
@property(nonatomic, strong) NSMutableDictionary* snapshot;
@property(nonatomic, assign) NSUInteger snapshotReads;
@end
@implementation ARMSX2GraphicsTests
- (void)setUp {
 [super setUp];
 self.snapshotReads=0;
 self.snapshot=[@{@"upscale":@1,@"aspect":@0,
  @"graphicsAssets":@{@"supported":@YES,@"overlay":@0,@"selected":@"",@"presets":@[@{@"id":@"bundle:presets/crt.slangp",@"name":@"CRT"}],@"packInstalled":@NO,@"shaderError":@""},
  @"blending":@{@"available":@YES,@"global":@1,@"game":@(-1),@"effective":@1,@"gamedbMinimum":@(-1),@"gamedbMaximum":@(-1),@"gamedbRecommended":@(-1),@"levels":@[@0,@1,@3,@4,@5]}} mutableCopy];
}
- (void)setBlending:(NSDictionary*)values {
 NSMutableDictionary* blending=[self.snapshot[@"blending"] mutableCopy];
 [blending addEntriesFromDictionary:values];
 self.snapshot[@"blending"]=blending;
}
- (Armsx2SessionMenu*)menu:(__strong UINavigationController**)navigation {
 return [self menu:navigation textures:nil];
}
- (Armsx2SessionMenu*)menu:(__strong UINavigationController**)navigation textures:(id<ARMSX2TextureHost>)textures {
 Armsx2SessionMenu* menu=[Armsx2SessionMenu new];menu.localeIdentifier=@"fr";menu.textureHost=textures;
 __weak ARMSX2GraphicsTests* weakSelf=self;
 menu.readSnapshot=^(void (^done)(NSDictionary<NSString*, id>* _Nullable)){
  ARMSX2GraphicsTests* tests=weakSelf; if (tests) tests.snapshotReads++; done([tests.snapshot copy]);};
 *navigation=[[UINavigationController alloc] initWithRootViewController:menu];
 [*navigation loadViewIfNeeded];[menu loadViewIfNeeded];[menu viewWillAppear:NO];
 // Exercise production root navigation; no private enum constants are assumed.
 [menu tableView:menu.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:0]];
 Armsx2SessionMenu* graphics=(id)(*navigation).topViewController;[graphics loadViewIfNeeded];
 return graphics;
}
- (UITableViewCell*)cell:(UITableViewController*)page row:(NSInteger)row section:(NSInteger)section {
 return [page tableView:page.tableView cellForRowAtIndexPath:[NSIndexPath indexPathForRow:row inSection:section]];
}
- (NSString*)title:(UITableViewController*)page row:(NSInteger)row section:(NSInteger)section {
 return [self cell:page row:row section:section].textLabel.text;
}
- (Armsx2SessionMenu*)blendingPage:(UINavigationController*)nav from:(Armsx2SessionMenu*)graphics {
 [graphics tableView:graphics.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:2 inSection:0]];
 Armsx2SessionMenu* page=(id)nav.topViewController;[page loadViewIfNeeded];[page viewWillAppear:NO];
 XCTAssertNotEqual(page,graphics);
 return page;
}
- (void)testRootMenuRemovesRASettingsAndRetainsGameActions {
 UINavigationController* nav=nil;[self menu:&nav];
 Armsx2SessionMenu* root=(id)nav.viewControllers.firstObject;
 XCTAssertEqual([root tableView:root.tableView numberOfRowsInSection:0],9);
 for(NSInteger row=0;row<9;row++)
  XCTAssertNotEqualObjects([self title:root row:row section:0],@"RetroAchievements");
 XCTAssertEqualObjects([self title:root row:4 section:0],@"Enregistrement vidéo");
 XCTAssertEqualObjects([self title:root row:5 section:0],@"Sauvegarder un état");
 XCTAssertEqualObjects([self title:root row:6 section:0],@"Charger un état");
 XCTAssertEqualObjects([self title:root row:7 section:0],@"Reprendre le jeu");
 XCTAssertEqualObjects([self title:root row:8 section:0],@"Quitter le jeu");
}
- (void)testRequestedHardcoreBlocksLoadingButKeepsSavingBeforeClientActivation {
 self.snapshot[@"hardcoreActive"]=@NO;
 self.snapshot[@"hardcoreGuardActive"]=@YES;
 self.snapshot[@"saveStateMask"]=@1;
 UINavigationController* nav=nil;[self menu:&nav];
 Armsx2SessionMenu* root=(id)nav.viewControllers.firstObject;
 [nav popToRootViewControllerAnimated:NO];
 UITableViewCell* load=[self cell:root row:6 section:0];
 XCTAssertFalse(load.userInteractionEnabled);
 XCTAssertEqualObjects(load.detailTextLabel.text,@"Indisponible en mode Hardcore");
 XCTAssertTrue([self cell:root row:5 section:0].userInteractionEnabled);
 [root tableView:root.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:6 inSection:0]];
 XCTAssertEqual(nav.topViewController,root);
 __block NSString* command=nil;
 root.performCommand=^(NSString* name,id value,void (^done)(BOOL,NSString*)) {
  command=name;done(YES,@"");
 };
 [root tableView:root.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:5 inSection:0]];
 Armsx2SessionMenu* save=(id)nav.topViewController;[save loadViewIfNeeded];[save viewWillAppear:NO];
 XCTAssertNotEqual(save,root);
 XCTAssertTrue([self cell:save row:1 section:0].userInteractionEnabled);
 [save tableView:save.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:1 inSection:0]];
 XCTAssertEqualObjects(command,@"saveState");
}
- (void)testGraphicsRowsPlaceBlendingAfterScreenFormat {
 UINavigationController* nav=nil;Armsx2SessionMenu* graphics=[self menu:&nav];
 XCTAssertEqual([graphics numberOfSectionsInTableView:graphics.tableView],1);
 XCTAssertEqual([graphics tableView:graphics.tableView numberOfRowsInSection:0],9);
 XCTAssertEqualObjects([self title:graphics row:0 section:0],@"Résolution interne");
 XCTAssertEqualObjects([self title:graphics row:1 section:0],@"Format d’écran");
 XCTAssertEqualObjects([self title:graphics row:2 section:0],@"Précision du blending");
 XCTAssertEqualObjects([self cell:graphics row:2 section:0].detailTextLabel.text,@"Basique · Valeur par défaut de tous les jeux PS2");
 XCTAssertEqualObjects([self title:graphics row:3 section:0],@"Shaders");
 XCTAssertEqualObjects([self title:graphics row:4 section:0],@"Overlays de performances");
 XCTAssertEqualObjects([self title:graphics row:5 section:0],@"Hacks graphiques");
 XCTAssertTrue([self title:graphics row:6 section:0].length>0);
 XCTAssertEqualObjects([self title:graphics row:7 section:0],@"Textures HD");
 XCTAssertEqualObjects([self cell:graphics row:7 section:0].detailTextLabel.text,@"Remplacer les textures du jeu par un pack importé");
 // Without a disc session (no host) the row is inert.
 XCTAssertFalse([self cell:graphics row:7 section:0].userInteractionEnabled);
 [graphics tableView:graphics.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:7 inSection:0]];
 XCTAssertEqual(nav.topViewController,graphics);
 XCTAssertEqualObjects([self title:graphics row:8 section:0],@"Paramètres Metal & Vulkan");
 XCTAssertFalse([self cell:graphics row:8 section:0].userInteractionEnabled);
}
- (void)testMetalVulkanPageExposesAllSectionsAndSendsScopedSettings {
 UINavigationController* nav=nil;Armsx2SessionMenu* graphics=[self menu:&nav];
 NSMutableDictionary* state=[@{
  @"available":@YES, @"gameAvailable":@YES,
  @"activeRenderer":@17, @"configuredRenderer":@17,
  @"moltenVKAvailable":@YES, @"metalFXAvailable":@YES,
  @"effective":[@{
    @"Renderer":@17, @"Upscaler":@1, @"fxaa":@NO,
    @"PrecompilePipelines":@NO, @"CoalesceRenderPasses":@NO,
  } mutableCopy],
 } mutableCopy];
 NSMutableArray* writes=[NSMutableArray array];
 graphics.readGraphicsSettings=^(void (^done)(NSDictionary<NSString*, id>* _Nullable)){ done([state copy]); };
 graphics.performGraphicsSetting=^(NSString* key,NSString* _Nullable value,NSUInteger scope,void (^done)(BOOL,NSString*)){
  [writes addObject:@[key,value ?: @"",@(scope)]];
  if ([key isEqualToString:@"fxaa"]) state[@"effective"][@"fxaa"]=@([value isEqualToString:@"1"]);
  if ([key isEqualToString:@"PrecompilePipelines"]) state[@"effective"][@"PrecompilePipelines"]=@([value isEqualToString:@"1"]);
  done(YES,@"OK");
 };
 XCTAssertTrue([self cell:graphics row:8 section:0].userInteractionEnabled);
 [graphics tableView:graphics.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:8 inSection:0]];
 Armsx2SessionMenu* metal=(id)nav.topViewController;
 XCTAssertNotEqual(metal,graphics);
 [metal loadViewIfNeeded];
 XCTAssertEqualObjects(metal.title,@"Paramètres Metal & Vulkan");
 XCTAssertEqual([metal numberOfSectionsInTableView:metal.tableView],7);
 XCTAssertEqualObjects([self title:metal row:0 section:0],@"Moteur graphique");
 XCTAssertEqualObjects([self detail:metal row:0 section:0],@"Metal (Défaut)");
 XCTAssertEqualObjects([self title:metal row:2 section:1],@"Upscaler (MetalFX / FSR / SGSR)");
 XCTAssertEqualObjects([self detail:metal row:2 section:1],@"MetalFX Spatial (Metal)");
 // Toggle live boolean setting (FXAA -> section 2, row 4 -> GAME scope = 0).
 [metal tableView:metal.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:4 inSection:2]];
 // Toggle boot-only Metal pipeline flag (PrecompilePipelines -> section 3, row 9 -> GLOBAL scope = 1).
 [metal tableView:metal.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:9 inSection:3]];
 XCTAssertEqualObjects(writes,(@[@[@"fxaa",@"1",@0],@[@"PrecompilePipelines",@"1",@1]]));
}
- (ARMSX2TexturePage*)texturePage:(ARMSX2FakeTextureHost*)host navigation:(__strong UINavigationController**)nav {
 Armsx2SessionMenu* graphics=[self menu:nav textures:host];
 XCTAssertTrue([self cell:graphics row:7 section:0].userInteractionEnabled);
 [graphics tableView:graphics.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:7 inSection:0]];
 ARMSX2TexturePage* page=(id)(*nav).topViewController;
 XCTAssertTrue([page isKindOfClass:ARMSX2TexturePage.class]);
 [page loadViewIfNeeded];
 return page;
}
- (NSString*)detail:(UITableViewController*)page row:(NSInteger)row section:(NSInteger)section {
 return [self cell:page row:row section:section].detailTextLabel.text;
}
- (void)testTexturePageKeepsPackSwitchAndEngineApart {
 ARMSX2FakeTextureHost* host=[ARMSX2FakeTextureHost new];
 UINavigationController* nav=nil;ARMSX2TexturePage* page=[self texturePage:host navigation:&nav];
 XCTAssertEqualObjects(page.title,@"Textures HD");
 XCTAssertEqualObjects(host.calls,(@[@"read"]));
 XCTAssertEqual([page numberOfSectionsInTableView:page.tableView],4);
 XCTAssertEqualObjects([self title:page row:0 section:0],@"SLUS-21137");
 XCTAssertTrue([[self detail:page row:0 section:0] containsString:@"Ratchet · NTSC-U"]);
 XCTAssertTrue([[self detail:page row:0 section:0] containsString:@"Numéro de série lu par ARMSX2 au lancement du jeu"]);
 // Pack on disk, then what the engine itself reports.
 XCTAssertEqual([page tableView:page.tableView numberOfRowsInSection:1],2);
 XCTAssertEqualObjects([self title:page row:0 section:1],@"Pack installé");
 XCTAssertTrue([[self detail:page row:0 section:1] containsString:@"3 textures de remplacement"]);
 XCTAssertTrue([[self detail:page row:0 section:1] containsString:@"ARMSX2/textures/SLUS-21137/replacements"]);
 XCTAssertEqualObjects([self title:page row:1 section:1],@"Moteur");
 NSString* engine=[self detail:page row:1 section:1];
 XCTAssertTrue([engine containsString:@"120 textures reconnues · 8 chargées"]);
 XCTAssertTrue([engine containsString:@"Mémoire des textures : "]);
 XCTAssertTrue([engine containsString:@"Chargées en arrière-plan, sans préchargement de tout le pack."]);
 XCTAssertTrue([[page tableView:page.tableView titleForFooterInSection:1] containsString:@"décodés par le processeur"]);
 UISwitch* toggle=(UISwitch*)[self cell:page row:0 section:2].accessoryView;
 XCTAssertTrue([toggle isKindOfClass:UISwitch.class]);XCTAssertTrue(toggle.on);XCTAssertTrue(toggle.enabled);
 XCTAssertEqualObjects([self title:page row:0 section:2],@"Utiliser les textures HD pour ce jeu");
 XCTAssertEqualObjects([self detail:page row:0 section:2],@"S’applique immédiatement au jeu en cours");
 NSArray* actions=@[@"Importer un dossier",@"Importer une archive (ZIP, TAR, TAR.ZST)",@"Supprimer le pack",@"Comment préparer un pack"];
 XCTAssertEqual([page tableView:page.tableView numberOfRowsInSection:3],4);
 for (NSInteger row=0;row<4;row++) XCTAssertEqualObjects([self title:page row:row section:3],actions[row]);
 XCTAssertTrue([[page tableView:page.tableView titleForFooterInSection:3] containsString:@"Un import vérifie seulement les fichiers."]);
}
- (void)testTextureSwitchRemovalAndEngineOffReachTheHost {
 ARMSX2FakeTextureHost* host=[ARMSX2FakeTextureHost new];
 UINavigationController* nav=nil;ARMSX2TexturePage* page=[self texturePage:host navigation:&nav];
 UISwitch* off=[UISwitch new];off.on=NO;
 NSMutableDictionary* engine=[host.state[@"engine"] mutableCopy];engine[@"effective"]=@NO;host.state[@"engine"]=engine;
 [page switchChanged:off];
 XCTAssertEqualObjects(host.calls,(@[@"read",@"enable 0",@"read"]));
 XCTAssertTrue([[page tableView:page.tableView titleForFooterInSection:3] hasPrefix:@"Textures HD désactivées : appliqué au jeu en cours."]);
 XCTAssertEqualObjects([self detail:page row:1 section:1],@"Inutilisé : les textures HD sont désactivées pour ce jeu.");
 XCTAssertFalse(((UISwitch*)[self cell:page row:0 section:2].accessoryView).on);
 host.enableResult=@{@"success":@NO,@"error":@"sessionActive"};
 [page switchChanged:off];
 XCTAssertTrue([[page tableView:page.tableView titleForFooterInSection:3] hasPrefix:@"Fermez d’abord le jeu PS2 en cours."]);
 NSMutableDictionary* pack=[host.state[@"pack"] mutableCopy];pack[@"installed"]=@NO;host.state[@"pack"]=pack;
 [page performRemove];
 XCTAssertEqualObjects(host.calls.lastObject,@"read");
 XCTAssertTrue([host.calls containsObject:@"remove"]);
 XCTAssertTrue([[page tableView:page.tableView titleForFooterInSection:3] hasPrefix:@"Pack supprimé. Les jeux et les sauvegardes n’ont pas été modifiés."]);
 XCTAssertEqualObjects([self title:page row:0 section:1],@"Aucun pack installé");
 XCTAssertEqual([page tableView:page.tableView numberOfRowsInSection:3],3);
}
- (void)testTextureInspectionIsExplainedBeforeInstalling {
 ARMSX2FakeTextureHost* host=[ARMSX2FakeTextureHost new];
 UINavigationController* nav=nil;ARMSX2TexturePage* page=[self texturePage:host navigation:&nav];
 [page cancelImport];
 XCTAssertEqualObjects(host.calls.lastObject,@"cancelInspection");
 [page inspected:@{@"success":@NO,@"token":@"T1",@"error":@"method",@"detail":@"9"}];
 XCTAssertTrue([host.calls containsObject:@"discard T1"]);
 XCTAssertFalse([[host.calls componentsJoinedByString:@","] containsString:@"install"]);
 XCTAssertTrue([[page tableView:page.tableView titleForFooterInSection:3] containsString:@"méthode de compression non prise en charge (9)"]);
 NSString* question=[page confirmationMessage:@{@"match":@"otherSerial",@"packSerial":@"SLES-54164",@"packRegion":@"PAL",
  @"gameSerial":@"SLUS-21137",@"gameRegion":@"NTSC-U",@"regionConflict":@YES,@"regions":@[@"PAL"],@"needsConfirmation":@YES}];
 XCTAssertTrue([question containsString:@"Ce pack est prévu pour SLES-54164 (PAL). Ce jeu est SLUS-21137 (NTSC-U)."]);
 XCTAssertTrue([question containsString:@"Les noms du pack mentionnent PAL ; ce jeu est NTSC-U."]);
 XCTAssertTrue([question containsString:@"reconnues par leur contenu"]);
 host.installResult=@{@"success":@YES,@"serial":@"SLUS-21137",@"named":@3,@"bytes":@(3*1024*1024),@"enabled":@YES,@"live":@YES,
  @"unsupported":@1,@"unsupportedSamples":@[@"bad-0000beef.dds"]};
 [page install:@"T2" allow:YES];
 NSUInteger install=[host.calls indexOfObject:@"install T2 1"];
 XCTAssertNotEqual(install,NSNotFound);
 XCTAssertEqualObjects(host.calls[install+1],@"discard T2");
 NSString* footer=[page tableView:page.tableView titleForFooterInSection:3];
 XCTAssertTrue([footer containsString:@"Pack installé pour SLUS-21137 : 3 textures"]);
 XCTAssertTrue([footer containsString:@"bad-0000beef.dds"]);
 XCTAssertTrue([footer containsString:@"Le jeu en cours utilise maintenant les nouveaux fichiers."]);
 XCTAssertNil(page.navigationItem.rightBarButtonItem);
}
- (void)testTextureHelpAndUnknownSerial {
 ARMSX2FakeTextureHost* host=[ARMSX2FakeTextureHost new];
 host.state[@"game"]=@{@"serial":@"",@"source":@"none"};
 host.state[@"pack"]=@{@"installed":@NO};
 [host.state removeObjectForKey:@"engine"];host.live=NO;
 UINavigationController* nav=nil;ARMSX2TexturePage* page=[self texturePage:host navigation:&nav];
 XCTAssertEqualObjects([self title:page row:0 section:0],@"Numéro de série inconnu");
 XCTAssertEqual([page tableView:page.tableView numberOfRowsInSection:1],1);
 XCTAssertFalse(((UISwitch*)[self cell:page row:0 section:2].accessoryView).enabled);
 XCTAssertTrue([[self detail:page row:0 section:2] hasPrefix:@"S’applique au démarrage du jeu"]);
 XCTAssertEqualObjects([self title:page row:1 section:3],@"Importer une archive (ZIP, TAR)");
 XCTAssertFalse([self cell:page row:0 section:3].userInteractionEnabled);
 XCTAssertFalse([self cell:page row:1 section:3].userInteractionEnabled);
 XCTAssertTrue([self cell:page row:2 section:3].userInteractionEnabled);
 [page tableView:page.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:2 inSection:3]];
 UIViewController* help=nav.topViewController;
 XCTAssertEqualObjects(help.title,@"Comment préparer un pack");
 UITextView* text=(UITextView*)help.view;
 XCTAssertTrue([text isKindOfClass:UITextView.class]);
 XCTAssertTrue([text.text containsString:@"ARMSX2/textures/SLUS-21137/replacements"]);
 XCTAssertTrue([text.text containsString:@"Ce ne sont ni des shaders"]);
 XCTAssertTrue([text.text containsString:@"patchs PNACH"]);
 XCTAssertEqualObjects(ARMSX2TextureErrorText(@{@"error":@"zstdNeedsGame"},@"en"),
  @"TAR.ZST archives are decompressed by the ARMSX2 engine: import them from the game's pause menu (Graphics › HD textures).");
}
- (void)testBlendingPageOffersOnlyEngineLevelsAndSendsScopedCommands {
 UINavigationController* nav=nil;Armsx2SessionMenu* graphics=[self menu:&nav];
 Armsx2SessionMenu* page=[self blendingPage:nav from:graphics];
 XCTAssertEqualObjects(page.title,@"Précision du blending");
 XCTAssertEqual([page numberOfSectionsInTableView:page.tableView],2);
 XCTAssertEqual([page tableView:page.tableView numberOfRowsInSection:0],6);
 XCTAssertEqual([page tableView:page.tableView numberOfRowsInSection:1],5);
 XCTAssertEqualObjects([page tableView:page.tableView titleForHeaderInSection:0],@"Ce jeu");
 XCTAssertEqualObjects([page tableView:page.tableView titleForHeaderInSection:1],@"Valeur par défaut de tous les jeux PS2");
 NSArray* game=@[@"Automatique",@"Minimum",@"Basique",@"Élevée",@"Complet",@"Maximum"];
 NSArray* all=@[@"Minimum",@"Basique",@"Élevée",@"Complet",@"Maximum"];
 for (NSInteger row=0;row<6;row++) XCTAssertEqualObjects([self title:page row:row section:0],game[row]);
 for (NSInteger row=0;row<5;row++) XCTAssertEqualObjects([self title:page row:row section:1],all[row]);
 // Medium renders like Basic on iPhone: the engine does not list it, the menu never adds it.
 for (NSInteger section=0;section<2;section++)
  for (NSInteger row=0;row<[page tableView:page.tableView numberOfRowsInSection:section];row++)
   XCTAssertFalse([[self title:page row:row section:section] isEqualToString:@"Moyenne"]);
 XCTAssertEqual([self cell:page row:0 section:0].accessoryType,UITableViewCellAccessoryCheckmark);
 XCTAssertEqual([self cell:page row:2 section:0].accessoryType,UITableViewCellAccessoryNone);
 XCTAssertEqual([self cell:page row:1 section:1].accessoryType,UITableViewCellAccessoryCheckmark);
 XCTAssertEqualObjects([page tableView:page.tableView titleForFooterInSection:0],@"Appliquée actuellement : Basique · Valeur par défaut de tous les jeux PS2");
 XCTAssertTrue([[page tableView:page.tableView titleForFooterInSection:1] containsString:@"charge du GPU"]);
 __block NSMutableArray* commands=[NSMutableArray array];
 page.performCommand=^(NSString* c,id v,void (^done)(BOOL,NSString*)){[commands addObject:@[c,v]];done(YES,@"");};
 const NSUInteger reads=self.snapshotReads;
 [page tableView:page.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:3 inSection:0]];
 [page tableView:page.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:4 inSection:1]];
 [page tableView:page.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:0]];
 XCTAssertEqualObjects(commands,(@[@[@"blending",@3],@[@"blendingDefault",@5],@[@"blending",@(-1)]]));
 XCTAssertEqual(self.snapshotReads,reads+3);
 XCTAssertEqual(nav.topViewController,page);
}
- (void)testBlendingPageShowsPerGameChoiceAndGameDbAdvice {
 [self setBlending:@{@"game":@3,@"effective":@3,@"gamedbRecommended":@4}];
 UINavigationController* nav=nil;Armsx2SessionMenu* graphics=[self menu:&nav];
 XCTAssertEqualObjects([self cell:graphics row:2 section:0].detailTextLabel.text,@"Élevée · Réglée pour ce jeu");
 Armsx2SessionMenu* page=[self blendingPage:nav from:graphics];
 XCTAssertEqual([self cell:page row:0 section:0].accessoryType,UITableViewCellAccessoryNone);
 XCTAssertEqual([self cell:page row:3 section:0].accessoryType,UITableViewCellAccessoryCheckmark);
 NSString* footer=[page tableView:page.tableView titleForFooterInSection:0];
 XCTAssertTrue([footer containsString:@"Appliquée actuellement : Élevée · Réglée pour ce jeu"]);
 XCTAssertTrue([footer containsString:@"GameDB recommande Complet pour ce jeu"]);
 [self setBlending:@{@"game":@(-1),@"global":@4,@"effective":@1,@"gamedbMaximum":@1,@"gamedbRecommended":@(-1)}];
 UINavigationController* nav2=nil;Armsx2SessionMenu* graphics2=[self menu:&nav2];
 XCTAssertEqualObjects([self cell:graphics2 row:2 section:0].detailTextLabel.text,@"Basique · Ajustée par le profil ARMSX2/GameDB pour ce jeu");
 Armsx2SessionMenu* page2=[self blendingPage:nav2 from:graphics2];
 XCTAssertEqual([self cell:page2 row:0 section:0].accessoryType,UITableViewCellAccessoryCheckmark);
 XCTAssertEqual([self cell:page2 row:3 section:1].accessoryType,UITableViewCellAccessoryCheckmark);
 XCTAssertEqualObjects([page2 tableView:page2.tableView titleForFooterInSection:0],@"Appliquée actuellement : Basique · Ajustée par le profil ARMSX2/GameDB pour ce jeu");
}
- (void)testBlendingUnavailableWithoutEngineData {
 [self.snapshot removeObjectForKey:@"blending"];
 UINavigationController* nav=nil;Armsx2SessionMenu* graphics=[self menu:&nav];
 XCTAssertEqualObjects([self cell:graphics row:2 section:0].detailTextLabel.text,@"Indisponible");
 Armsx2SessionMenu* page=[self blendingPage:nav from:graphics];
 XCTAssertEqual([page tableView:page.tableView numberOfRowsInSection:0],0);
 XCTAssertEqual([page tableView:page.tableView numberOfRowsInSection:1],0);
 XCTAssertEqualObjects([page tableView:page.tableView titleForFooterInSection:0],@"La précision du blending n’est pas disponible pour cette session.");
}
- (void)testGraphicsGroupsBothFeaturesAndShaderSelectionUsesStableToken {
 UINavigationController* nav=nil;Armsx2SessionMenu* graphics=[self menu:&nav];
 __block NSString* command=nil;__block id value=nil;
 graphics.performCommand=^(NSString* c,id v,void (^done)(BOOL,NSString*)){command=c;value=v;done(YES,@"");};
 [graphics tableView:graphics.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:3 inSection:0]];
 Armsx2SessionMenu* shaders=(id)nav.topViewController;[shaders loadViewIfNeeded];
 XCTAssertEqual([shaders tableView:shaders.tableView numberOfRowsInSection:0],3);
 [shaders tableView:shaders.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:2 inSection:0]];
 XCTAssertEqualObjects(command,@"shader");XCTAssertEqualObjects(value,@"bundle:presets/crt.slangp");
 [shaders tableView:shaders.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:0]];
 XCTAssertEqualObjects(value,@"");
 [shaders tableView:shaders.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:1 inSection:0]];
 XCTAssertEqualObjects(command,@"downloadShaders");
}
- (void)testSearchFiltersByNameWithoutChangingTheStableSelection {
 UINavigationController* nav=nil;Armsx2SessionMenu* graphics=[self menu:&nav];
 __block id selected=nil;graphics.performCommand=^(NSString* c,id value,void (^done)(BOOL,NSString*)){selected=value;done(YES,@"");};
 [graphics tableView:graphics.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:3 inSection:0]];
 Armsx2SessionMenu* shaders=(id)nav.topViewController;[shaders loadViewIfNeeded];
 UISearchController* search=shaders.navigationItem.searchController;
 XCTAssertNotNil(search);XCTAssertEqualObjects(search.searchBar.placeholder,@"Rechercher un shader");
 search.searchBar.text=@"unknown";[shaders updateSearchResultsForSearchController:search];
 XCTAssertEqual([shaders tableView:shaders.tableView numberOfRowsInSection:0],2);
 search.searchBar.text=@"crt";[shaders updateSearchResultsForSearchController:search];
 XCTAssertEqual([shaders tableView:shaders.tableView numberOfRowsInSection:0],3);
 [shaders tableView:shaders.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:2 inSection:0]];
 XCTAssertEqualObjects(selected,@"bundle:presets/crt.slangp");
}
- (void)testDownloadDoesNotBlockResumeAndFailuresRemainVisible {
 UINavigationController* nav=nil;Armsx2SessionMenu* graphics=[self menu:&nav];
 __block NSUInteger resumed=0;graphics.resumeGame=^{++resumed;};
 __block void (^pending)(BOOL,NSString*)=nil;
 graphics.performCommand=^(NSString* command,id value,void (^done)(BOOL,NSString*)){pending=[done copy];};
 [graphics tableView:graphics.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:3 inSection:0]];
 Armsx2SessionMenu* shaders=(id)nav.topViewController;[shaders loadViewIfNeeded];
 [shaders tableView:shaders.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:1 inSection:0]];
 XCTAssertNotNil(pending);XCTAssertTrue(nav.view.userInteractionEnabled);
 XCTAssertFalse([shaders tableView:shaders.tableView cellForRowAtIndexPath:[NSIndexPath indexPathForRow:1 inSection:0]].userInteractionEnabled);
 [shaders resumePressed];XCTAssertEqual(resumed,1U);
 pending(NO,@"HTTP 503");
 NSString* footer=[shaders tableView:shaders.tableView titleForFooterInSection:0];
 XCTAssertTrue([footer containsString:@"HTTP 503"]);
 XCTAssertTrue([footer containsString:@"ARMSX2"]);
 XCTAssertTrue([shaders tableView:shaders.tableView cellForRowAtIndexPath:[NSIndexPath indexPathForRow:1 inSection:0]].userInteractionEnabled);
}
- (void)testOverlayChoicesReachNativeCommandAndPreserveResolution {
 UINavigationController* nav=nil;Armsx2SessionMenu* graphics=[self menu:&nav];
 __block NSString* command=nil;__block id value=nil;
 graphics.performCommand=^(NSString* c,id v,void (^done)(BOOL,NSString*)){command=c;value=v;done(YES,@"");};
 [graphics tableView:graphics.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:4 inSection:0]];
 UITableViewController* overlay=(id)nav.topViewController;[overlay loadViewIfNeeded];
 XCTAssertEqual([overlay tableView:overlay.tableView numberOfRowsInSection:0],4);
 [overlay tableView:overlay.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:3 inSection:0]];
 XCTAssertEqualObjects(command,@"overlay");XCTAssertEqualObjects(value,@3);
 XCTAssertEqualObjects([graphics valueForKey:@"snapshot"][@"upscale"],@1);
}
@end
'''


def native():
    # Do not select the newest installed OS: newer Xcode runtimes coexist on
    # hosted runners and can fail to connect to the older XCTest manager.
    sdk = subprocess.check_output(['xcrun', '--sdk', 'iphonesimulator', '--show-sdk-version'], text=True).strip()
    runtime_key = 'com.apple.CoreSimulator.SimRuntime.iOS-' + sdk.replace('.', '-')
    devices = json.loads(subprocess.check_output(['xcrun', 'simctl', 'list', 'devices', 'available', '-j']))['devices']
    candidates = [device for runtime, items in devices.items() if runtime == runtime_key
                  for device in items if device['name'].startswith('iPhone') and device.get('isAvailable')]
    if not candidates:
        raise RuntimeError(f'A simulator matching the selected Xcode SDK {sdk} is required; installed: {sorted(devices)}')
    device = candidates[0]
    print(f"Testing on {device['name']} / iOS {sdk} / {device['udid']}", flush=True)
    if device.get('state') != 'Booted':
        subprocess.run(['xcrun', 'simctl', 'boot', device['udid']], check=True, timeout=60)
    subprocess.run(['xcrun', 'simctl', 'bootstatus', device['udid'], '-b'], check=True, timeout=180)
    catalogue = sorted(path for path in CATALOGUE.glob('*.m') if path.name != 'NeoCheatCatalogPlugin.m')
    with tempfile.TemporaryDirectory(prefix='armsx2-graphics-tests-') as folder:
        directory = Path(folder)
        (directory / 'main.m').write_text(APP)
        (directory / 'ARMSX2GraphicsTests.mm').write_text(TESTS)
        # <neo_cheat_catalog/...> and <external_display/...> as the pods publish them.
        include = stage_dependency_headers(directory)
        # Build 484: the menu's Touch controls page reads NeoTouchLayoutStrings.
        stage_touch_layout(include)
        sdk_dependencies = [{'sdk': 'UIKit.framework'}, {'sdk': 'QuartzCore.framework'}, {'sdk': 'Foundation.framework'},
                            {'sdk': 'Security.framework'}, {'sdk': 'MetalKit.framework'}, {'sdk': 'Metal.framework'},
                            {'sdk': 'libz.tbd'}, {'sdk': 'UniformTypeIdentifiers.framework'}]
        search_paths = ' '.join(str(p) for p in (CLASSES, include, CATALOGUE, CATALOGUE / 'Public'))
        project = {
            'name': 'ARMSX2Graphics26',
            'options': {'deploymentTarget': {'iOS': '18.0'}},
            'settings': {'base': {'CLANG_ENABLE_OBJC_ARC': 'YES', 'CLANG_ENABLE_MODULES': 'YES',
                                  'CLANG_CXX_LANGUAGE_STANDARD': 'c++20',
                                  'CODE_SIGNING_ALLOWED': 'YES', 'CODE_SIGN_IDENTITY': '-',
                                  'GENERATE_INFOPLIST_FILE': 'YES',
                                  'HEADER_SEARCH_PATHS': search_paths}},
            'targets': {
                'ARMSX2GraphicsHost': {'type': 'application', 'platform': 'iOS',
                    'sources': [str(directory / 'main.m'), str(CLASSES / 'Armsx2SessionMenu.mm'),
                                str(RA_STRINGS), str(CLASSES / 'ARMSX2InGameLocalization.mm'),
                                # Build 485: the Graphics menu's HD textures page.
                                str(CLASSES / 'ARMSX2TexturePage.mm'), str(CLASSES / 'ARMSX2TextureStrings.m'),
                                str(CLASSES / 'ARMSX2TexturePackStore.mm'),
                                # Skins orientation (705e90c7): the session menu reads the session mask (ARMSX2Orientation).
                                str(CLASSES / 'ARMSX2Orientation.mm')]
                               + [str(source) for source in catalogue]
                               + [str(TOUCH_STRINGS)],
                    'dependencies': sdk_dependencies,
                    'settings': {'base': {'PRODUCT_BUNDLE_IDENTIFIER': 'org.neostation.armsx2graphics.host',
                        'INFOPLIST_KEY_UILaunchScreen_Generation': 'YES'}}},
                'ARMSX2GraphicsTests': {'type': 'bundle.unit-test', 'platform': 'iOS',
                    'sources': [str(directory / 'ARMSX2GraphicsTests.mm')],
                    'dependencies': [{'target': 'ARMSX2GraphicsHost'}] + sdk_dependencies,
                    'settings': {'base': {'PRODUCT_BUNDLE_IDENTIFIER': 'org.neostation.armsx2graphics.tests',
                        'TEST_HOST': '$(BUILT_PRODUCTS_DIR)/ARMSX2GraphicsHost.app/ARMSX2GraphicsHost',
                        'BUNDLE_LOADER': '$(TEST_HOST)'}}},
            },
            'schemes': {'ARMSX2Graphics26': {'build': {'targets': {'ARMSX2GraphicsHost': 'all', 'ARMSX2GraphicsTests': 'test'}},
                                             'test': {'targets': ['ARMSX2GraphicsTests']}}},
        }
        spec = directory / 'project.json'
        spec.write_text(json.dumps(project))
        subprocess.run(['xcodegen', 'generate', '--spec', str(spec), '--project', str(directory)], check=True)
        result = ROOT / 'build/armsx2-validation/ARMSX2Graphics26.xcresult'
        result.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(['xcodebuild', 'test', '-project', str(directory / 'ARMSX2Graphics26.xcodeproj'),
            '-scheme', 'ARMSX2Graphics26', '-destination', 'platform=iOS Simulator,id=' + device['udid'],
            '-destination-timeout', '60', '-parallel-testing-enabled', 'NO',
            '-test-timeouts-enabled', 'YES', '-default-test-execution-time-allowance', '60',
            '-maximum-test-execution-time-allowance', '120', '-resultBundlePath', str(result),
            'CODE_SIGNING_ALLOWED=YES', 'CODE_SIGN_IDENTITY=-', 'DEVELOPMENT_TEAM='], check=True, timeout=900)
    print(f'PASS: {len(catalogue)} catalogue classes linked; Graphics rows, blending page, shaders, search, download, overlays and the HD textures page executed on UIKit', flush=True)


if __name__ == '__main__':
    native()
