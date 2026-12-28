#import "LibretroInternalBridgePlugin.h"
#import <retro_achievements_session/RBRASession.h>

#import "LibretroAddressSpace.h"
#import "LibretroDefaultSkins.h"
#import "LibretroFrontendStore.h"
#import "LibretroGeometry.h"
#import "LibretroJit.h"
#import "LibretroJitArena.h"
#import "LibretroJitBridge.h"
#import "LibretroMetal4Runtime.h"
#import "LibretroNetplayEngine.h"
#import "LibretroOrientation.h"
#import "LibretroSession.h"
#import "LibretroSkin.h"
#import "LibretroSkinCompatibility.h"
#import "LibretroSkinRenderer.h"
#import "LibretroVTFrameInterpolator.h"

#include <dlfcn.h>
#include <math.h>
#include <string.h>

#include "RBDiscHashReader.h"
#include "libretro.h"

static NSString *const kLibretroChannel = @"neostation/libretro_internal";

/// Labels the native session needs; Dart sends them translated. A missing
/// label refuses the launch rather than showing untranslated text.
static NSArray<NSString *> *LibretroRequiredUIText(void) {
  return @[
    @"menu", @"resume", @"reset", @"resetConfirm", @"saveState", @"loadState", @"slot", @"emptySlot",
    @"stateSaved", @"stateLoaded", @"stateFailed", @"changeDisc", @"disc", @"discChanged", @"display",
    @"touchControls", @"smoothing", @"fastForward", @"coreSettings", @"settingsRestartHint",
    @"cheatFind", @"cheatNoSources", @"cheatNoVariant", @"cheatNone", @"cheatRetry", @"cheatDisableAll", @"cheatCoreUnsupported", @"cheatEffectsHelp", @"cheatResultsLimited",
    @"cheatCatalog", @"cheatSources", @"cheatSearch", @"cheatSearchGames", @"cheatImport", @"cheatRemember", @"cheatRestore", @"cheatPreferencesHelp", @"cheatSaveWarning", @"cheatActivate", @"cheatFailed", @"cheatBusy", @"cheatManual", @"cheatMatches", @"cheatHashMatch", @"cheatHashMismatch", @"cheatVersionUncertain", @"cheatMemoryUnsupported", @"cheatCodeUnsupported", @"cheatCatalogHelp", @"cheatSourceHelp", @"cheatInstall", @"cheatUpdate", @"cheatCheckUpdates", @"cheatUpdateAvailable", @"cheatRemoveData", @"cheatDownload",
    @"cheatDetails", @"cheatVersionBadge", @"cheatFormatBadge", @"cheatMemoryBadge", @"cheatDetailsHint", @"biosDetails",
    @"cheats",
    @"addCheat", @"cheatName", @"cheatCode", @"cheatsHelp", @"quit", @"quitConfirm", @"cancel", @"add",
    @"skins", @"screenFormat", @"shaders", @"controls", @"scopeSection", @"scopeConsole", @"scopeGame",
    @"valueFromGame", @"valueFromConsole", @"valueDefault", @"resetSettings", @"resetSettingsConfirm", @"scopeFooter",
    @"skinDefaultName", @"orientationPortrait", @"orientationLandscape", @"skinBothOrientations", @"skinPortraitOnly",
    @"skinLandscapeOnly", @"skinAuthor", @"skinFallbackFooter", @"skinLoadFailed", @"skinManageFooter",
    @"formatOriginal", @"formatStretch", @"formatCoreRatio", @"formatFooter", @"formatDualFooter", @"swapScreens",
    @"arrangementSkinFooter", @"arrangementFooter", @"shadersEnabled", @"shaderPreset", @"shaderParameters",
    @"shaderResetParameters", @"shaderGpuTime", @"shaderFooter", @"shaderFailed", @"shaderUnavailable",
    @"shaderSharpBilinear", @"shaderCrtLottesFast", @"shaderCrtHyllianFast", @"shaderZfastCrt", @"shaderScanlines",
    @"shaderLcd3x", @"shaderSameBoyLcd", @"shaderDotMatrix", @"shaderZfastLcd", @"paramPrescale", @"paramAutoPrescale",
    @"paramMaskType", @"paramMaskIntensity", @"paramScanlineThinness", @"paramHorizontalBlur", @"paramCurvature",
    @"paramCornerSize", @"paramGamma", @"paramInputGamma", @"paramOutputGamma", @"paramBrightness",
    @"paramScanlineStrength", @"paramSharper", @"paramScanlineDark", @"paramScanlineBright", @"paramMaskDarkness",
    @"paramMaskFade", @"paramAmplitude", @"paramPhase", @"paramLinesBlack", @"paramLinesWhite",
    @"paramScanlineBrightness", @"paramLcdBrightness", @"paramColorLow", @"paramColorHigh", @"paramScanlineDepth",
    @"paramShine", @"paramBlend", @"paramSoftness", @"paramBorderSize", @"paramGbaGamma", @"controlsGamepad",
    @"controlsTouchRemap", @"controlsEditLayout", @"controlsEditHint", @"controlsEditDone", @"controlsOpacity",
    @"pressureIntensity", @"pressureLight", @"pressureNormal", @"pressurePronounced", @"pressureVeryPronounced",
    @"controlsReset", @"controlsNotMovable", @"controlsGamepadFooter", @"controlsTouchFooter", @"controlsUnassigned",
    @"controlsNoController", @"inputUp", @"inputDown", @"inputLeft", @"inputRight", @"inputLeftStick",
    @"inputRightStick", @"inputTouchScreen", @"inputMenu", @"inputQuickSave", @"inputQuickLoad", @"inputFastForward",
    @"inputToggleFastForward", @"inputRotateScreen", @"padDpadUp", @"padDpadDown", @"padDpadLeft", @"padDpadRight", @"padOptionsButton",
    @"padMenuButton", @"quickSaved", @"quickLoaded", @"quickMissing", @"fastForwardOn", @"fastForwardOff",
    @"buttonCircle", @"buttonCross", @"buttonTriangle", @"buttonSquare", @"inputDpad", @"padButtonNamed",
    @"padLeftShoulder", @"padRightShoulder", @"padLeftTrigger", @"padRightTrigger", @"padLeftStickButton",
    @"padRightStickButton", @"controlsCoreDefault", @"shaderCredits", @"shaderMeasuring", @"settingScreenLayout",
    @"layoutTopBottom", @"layoutLeftRight", @"layoutHybridTop", @"layoutTopOnly", @"layoutBottomOnly",
    @"controlsOpacityNotApplicable", @"controlsGameLayoutApplies", @"skinNotPlayable", @"touchDiagnostics",
    @"touchDiagnosticsFooter", @"shaderNotInstalled", @"shaderTooHeavy", @"shaderCompiling",
    @"shaderInvalid", @"shaderIncompatible", @"shaderCompileFailed", @"shaderGpuFailed", @"shaderInterrupted", @"shaderProtectionFailed",
    @"shaderParametersPending", @"shaderProgramDetails", @"shaderInstalledSection", @"shaderInstalledNone",
    @"shaderInstalledFooter", @"shaderCatalog", @"shaderProfiles", @"shaderCatalogUnavailable", @"shaderSearch",
    @"shaderSearchPlaceholder", @"shaderSearchResults", @"shaderFavorites", @"shaderCategories",
    @"shaderCatalogFooter", @"shaderNoResults", @"shaderEntryInstalled", @"shaderEntryPasses", @"shaderPreview",
    @"shaderPreviewFooter", @"shaderEntryFolder", @"shaderEntryTextures", @"shaderEntryHistory",
    @"shaderEntryFeedback", @"shaderEntryCost", @"shaderEntrySize", @"shaderEntryRendered", @"shaderEntryTranslated",
    @"shaderEntryAuthors", @"shaderEntryLicense", @"shaderEntryNoLicense", @"shaderEntryFooter", @"shaderDownloading",
    @"shaderDownloadCancel", @"shaderApply", @"shaderRemove", @"shaderRemoveConfirm", @"shaderDownload",
    @"shaderFavorite", @"shaderDownloaded", @"shaderDownloadFailed", @"shaderErrorGeneric", @"shaderErrorNetwork",
    @"shaderErrorVerification", @"shaderErrorSpace", @"shaderProfileSave", @"shaderProfileName",
    @"shaderProfileFooter", @"shaderProfileEmpty", @"shaderProfileSaved", @"shaderProfileLimit",
    @"shaderProfileNameInvalid", @"shaderProfileMissing", @"shaderCategoryCrt", @"shaderCategoryScanlines",
    @"shaderCategoryLcd", @"shaderCategoryPixelArt", @"shaderCategoryUpscaling", @"shaderCategorySharpen",
    @"shaderCategoryAntiAliasing", @"shaderCategoryNtscPal", @"shaderCategoryColor", @"shaderCategoryRetro",
    @"shaderCategoryVhs", @"shaderCategoryOther", @"shaderCostPerformance", @"shaderCostBalanced",
    @"shaderCostQuality", @"shaderCostUnknown",
    // "Resolution and picture" page of Emulation settings (Build 455).
    @"resolutionPage", @"settingResolution", @"resolutionNative", @"resolutionScopeCore",
    @"resolutionScopeFooter", @"resolutionFromCore", @"resolutionDefaultNative", @"resolutionGameKeepsOwn",
    @"resolutionAppliesNow", @"resolutionAppliesRelaunch", @"resolutionLoadWarning", @"resolutionCurrentImage",
    @"resolutionNextLaunch", @"resolutionUseCore", @"resolutionRestoreNative", @"resolutionUnsupported",
    @"resolutionUnsupportedFooter", @"resolutionInapplicableFooter", @"resolutionEnlargement",
    @"resolutionEnlargementFooter", @"resolutionUpscalingShaders", @"resolutionFiltering",
    @"resolutionFilteringFooter", @"metalFXUpscaling", @"metalFXFooter", @"metalFXUnavailable",
    @"metalFXShaderActive", @"metalFXPaused", @"jitInterpreterNotice", @"jitStatusActive", @"jitStatusInactive",
    @"jitStatusGranted", @"jitStatusNone", @"performanceOverlay", @"performanceOverlayFooter",
    @"netplay", @"netplayButton", @"netplayButtonFooter", @"netplayHostRoom", @"netplayActiveRooms",
    @"netplayJoinCodeOrIp", @"netplayNickname", @"netplayPublicRoom", @"netplayUseRelay", @"netplayRelayRegion",
    @"netplayRelayMadrid", @"netplayRelayNyc", @"netplayRelaySaoPaulo", @"netplayRelaySingapore",
    @"netplayRelayCustom", @"netplayPassword", @"netplayMaxPlayers", @"netplayInputLatency", @"netplayStartRoom",
    @"netplayStatusHosting", @"netplayStatusConnected", @"netplayStatusConnecting", @"netplayStatusDisconnected",
    @"netplayCopyInvite", @"netplayShareInvite", @"netplayInviteCopied", @"netplayPlayers", @"netplayPlayerRole",
    @"netplaySpectatorRole", @"netplaySwitchToSpectate", @"netplaySwitchToPlay", @"netplayKickPlayer", @"netplayChat",
    @"netplaySendMessage", @"netplayMessagePlaceholder", @"netplayLeaveRoom", @"netplayCloseRoom", @"netplayRefresh",
    @"netplayNoRooms", @"netplayCompatibleRooms", @"netplayLanRooms", @"netplayOtherRooms", @"netplayJoinAsPlayer",
    @"netplayJoinAsSpectator", @"netplayAddressPlaceholder", @"netplayJoinedNotice", @"netplayLeftNotice",
    @"netplayConnectedNotice", @"netplayDisconnectedNotice", @"netplaySpectatorOnlyNotice",
    @"netplayRelayFallbackNotice", @"netplayErrorInvalidTarget",
    // Physical controller profiles and remappable right-stick directions (PSP).
    @"controlsGamepadProfile", @"controlsGamepadProfileFooter", @"controlsGamepadProfilePickerFooter",
    @"controlsGamepadProfileRecommended", @"controlsGamepadProfileCustom", @"controlsGamepadProfileSourceAuto",
    @"padRightStickUp", @"padRightStickDown", @"padRightStickLeft", @"padRightStickRight",
    @"pspProfileStandard", @"pspProfileStandardSummary", @"pspProfileShooter", @"pspProfileShooterSummary",
    @"pspProfileFaceCamera", @"pspProfileFaceCameraSummary", @"pspProfileDpadCamera", @"pspProfileDpadCameraSummary",
    @"pspProfileShoulderCamera", @"pspProfileShoulderCameraSummary",
    // Metal 4, OLED HDR/EDR, GBA color profile, 2D smoothing and Frame Interpolation.
    @"videoMetalPage", @"videoMetalSummary", @"videoMetalSummaryGeneral", @"videoMetalBackend", @"videoMetal4Active", @"videoMetal3Fallback",
    @"videoHdrSection", @"videoHdrToggle", @"videoHdrFooter", @"videoHdrPaperWhite", @"videoHdrPeakNits",
    @"videoColorSection", @"videoColorProfileOff", @"videoColorProfileGbaLcd", @"videoColorProfileGbaOled",
    @"videoColorProfileHandheldWarm", @"videoColorFooter", @"videoContrast", @"videoSaturation", @"videoGamma",
    @"videoUpscaleSection", @"videoUpscaleStandard", @"videoUpscaleSharp2d", @"videoUpscaleHd2d", @"videoUpscaleMetalFx",
    @"videoUpscaleFooter", @"videoMetalFxFooter", @"videoFrameInterpSection", @"videoFrameInterpOff", @"videoFrameInterpAuto",
    @"videoFrameInterpMetalFx", @"videoFrameInterpVideoToolbox", @"videoFrameInterpTargetHz", @"videoFrameInterp120Hz",
    @"videoFrameInterp60Hz", @"videoFrameInterpFlickerGuard", @"videoFrameInterpFooter", @"videoFrameInterpUnavailable",
    @"resolutionScreenNative", @"resolutionGbaRenderFooter",
  ];
}

static UIViewController *LibretroRootViewController(void) {
  UIWindow *keyWindow = nil;
  for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
    if (![scene isKindOfClass:UIWindowScene.class] || scene.activationState != UISceneActivationStateForegroundActive) {
      continue;
    }
    for (UIWindow *window in ((UIWindowScene *)scene).windows) {
      if (window.isKeyWindow) {
        keyWindow = window;
        break;
      }
    }
    if (keyWindow != nil) break;
  }
  UIViewController *controller = keyWindow.rootViewController;
  while (controller.presentedViewController != nil) controller = controller.presentedViewController;
  return controller;
}

static NSString *StringArgument(NSDictionary *arguments, NSString *key) {
  id value = arguments[key];
  return [value isKindOfClass:NSString.class] ? value : @"";
}

/// A Dart null arrives as NSNull: absent, like an empty string.
static NSString *OptionalStringArgument(NSDictionary *arguments, NSString *key) {
  NSString *value = StringArgument(arguments, key);
  return value.length > 0 ? value : nil;
}

/// Any JSON value; NSNull (Dart null) becomes nil.
static id OptionalValueArgument(NSDictionary *arguments, NSString *key) {
  id value = arguments[key];
  return value == NSNull.null ? nil : value;
}

static double NumberArgument(NSDictionary *arguments, NSString *key) {
  id value = arguments[key];
  return [value isKindOfClass:NSNumber.class] ? [value doubleValue] : NAN;
}

/// {String: String} entries only (option maps).
static NSDictionary<NSString *, NSString *> *StringDictionaryArgument(NSDictionary *arguments, NSString *key) {
  id value = arguments[key];
  NSMutableDictionary<NSString *, NSString *> *result = [NSMutableDictionary dictionary];
  if (![value isKindOfClass:NSDictionary.class]) return result;
  NSDictionary *source = value;
  for (id entry in source) {
    id text = source[entry];
    if ([entry isKindOfClass:NSString.class] && [text isKindOfClass:NSString.class]) result[entry] = text;
  }
  return result;
}

/// Console geometry of the core catalog: {console: {"size": [w, h], "regions": {...}}}.
static NSDictionary<NSString *, NSDictionary *> *GeometryArgument(NSDictionary *arguments, NSString *key) {
  id value = arguments[key];
  NSMutableDictionary<NSString *, NSDictionary *> *result = [NSMutableDictionary dictionary];
  if (![value isKindOfClass:NSDictionary.class]) return result;
  NSDictionary *source = value;
  for (id console in source) {
    id entry = source[console];
    if ([console isKindOfClass:NSString.class] && [entry isKindOfClass:NSDictionary.class]) result[console] = entry;
  }
  return result;
}

static BOOL IsAbsolutePath(NSString *path) {
  return [path hasPrefix:@"/"];
}

static BOOL ValidCoreIdentifier(NSString *identifier) {
  NSCharacterSet *invalid =
      [[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz0123456789_"] invertedSet];
  return identifier.length > 0 && [identifier rangeOfCharacterFromSet:invalid].location == NSNotFound;
}

/// Refused channel arguments: the code is the launch error Dart already
/// translates; the message names the argument (technical detail).
static FlutterError *InvalidArgument(NSString *name) {
  return [FlutterError errorWithCode:@"LIBRETRO_INVALID_REQUEST" message:name details:nil];
}

/// Skin parsing, PNG encoding and settings clean-up run here, off the main
/// thread; results return to the main thread.
static dispatch_queue_t LibretroChannelQueue(void) {
  static dispatch_queue_t queue;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    dispatch_queue_attr_t attributes =
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
    queue = dispatch_queue_create("neostation.libretro.channel", attributes);
  });
  return queue;
}

/// Typical safe areas for previews drawn outside a game (Flutter screens).
static LibretroInsets PreviewSafeInsets(LibretroSkinOrientation orientation, BOOL iPad) {
  if (iPad) return (LibretroInsets){24, 0, 20, 0};
  if (orientation == LibretroSkinOrientationPortrait) return (LibretroInsets){47, 0, 34, 0};
  return (LibretroInsets){0, 47, 21, 47};
}

static NSDictionary<NSString *, id> *Failure(NSString *code, NSString *message) {
  return @{@"success" : @NO, @"code" : code, @"message" : message ?: @"", @"log" : @[]};
}

@interface LibretroInternalBridgePlugin ()
@property(nonatomic, strong) FlutterMethodChannel *channel;
@property(nonatomic, strong) LibretroSession *session;
@property(nonatomic, copy) NSArray<NSString *> *lastLog;
@property(nonatomic, assign) BOOL launching;
@end

@implementation LibretroInternalBridgePlugin

+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar {
  // Portrait for embedded games (normally already installed from +load).
  LibretroOrientationInstall();
  FlutterMethodChannel *channel = [FlutterMethodChannel methodChannelWithName:kLibretroChannel
                                                              binaryMessenger:registrar.messenger];
  LibretroInternalBridgePlugin *instance = [LibretroInternalBridgePlugin new];
  instance.channel = channel;
  instance.lastLog = @[];
  [registrar addMethodCallDelegate:instance channel:channel];
  // PPSSPP's memory window, reserved while it is still free: the 4-6 GiB
  // window is crowded by the time a PSP game starts. Queued after the
  // registration of every plugin, so the early reservations made while they
  // register (RPCS3's JIT escrow) are already in place.
  dispatch_async(dispatch_get_main_queue(), ^{
    LibretroPPSSPPReserveWindow();
  });
}

+ (NSString *)frameworksDirectory {
  return NSBundle.mainBundle.privateFrameworksPath ?: @"";
}

+ (NSArray<NSString *> *)availableCores {
  NSMutableArray<NSString *> *cores = [NSMutableArray array];
  NSArray<NSString *> *entries = [NSFileManager.defaultManager contentsOfDirectoryAtPath:[self frameworksDirectory]
                                                                                    error:nil];
  for (NSString *entry in entries) {
    if (![entry hasSuffix:@"_libretro.framework"]) continue;
    [cores addObject:[entry substringToIndex:entry.length - @"_libretro.framework".length]];
  }
  [cores sortUsingSelector:@selector(compare:)];
  return cores;
}

/// Copies core system files shipped in Runner.app/LibretroSystem (for
/// instance PPSSPP's fonts and atlas) into the user's System folder, once.
/// Existing user files are never replaced.
+ (void)installBundledSystemFilesInto:(NSString *)systemDirectory {
  NSString *bundled = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"LibretroSystem"];
  NSFileManager *files = NSFileManager.defaultManager;
  NSArray<NSString *> *entries = [files contentsOfDirectoryAtPath:bundled error:nil];
  if (entries.count == 0 || systemDirectory.length == 0) return;
  [files createDirectoryAtPath:systemDirectory withIntermediateDirectories:YES attributes:nil error:nil];
  for (NSString *entry in entries) {
    NSString *target = [systemDirectory stringByAppendingPathComponent:entry];
    if ([files fileExistsAtPath:target]) continue;
    NSError *error = nil;
    if (![files copyItemAtPath:[bundled stringByAppendingPathComponent:entry] toPath:target error:&error]) {
      NSLog(@"[Libretro] could not install %@: %@", entry, error);
    }
  }
}

+ (NSString *)corePathForIdentifier:(NSString *)identifier {
  NSString *name = [identifier stringByAppendingString:@"_libretro"];
  NSString *relative = [NSString stringWithFormat:@"%@.framework/%@", name, name];
  return [[self frameworksDirectory] stringByAppendingPathComponent:relative];
}

/// The libretro ABI permits this static query before retro_init. Copy the
/// strings while the signed framework is mapped; retain no handle or session.
+ (NSDictionary *)buildInfoForCore:(NSString *)identifier inspectBinary:(BOOL)inspectBinary {
  if (!ValidCoreIdentifier(identifier)) return nil;
  NSString *path = [self corePathForIdentifier:identifier];
  if (![NSFileManager.defaultManager isReadableFileAtPath:path]) return nil;
  NSMutableDictionary *details = [NSMutableDictionary dictionary];
  if (!inspectBinary) return details;  // The collection already identifies the release.
  void *library = dlopen(path.fileSystemRepresentation, RTLD_LAZY | RTLD_LOCAL | RTLD_FIRST);
  if (!library) return details;  // Installed: the collection identity can supply a fallback.
  void (*getInfo)(struct retro_system_info *) = dlsym(library, "retro_get_system_info");
  if (getInfo) {
    struct retro_system_info info = {0};
    getInfo(&info);
    if (info.library_name) {
      details[@"name"] = [[NSString alloc] initWithBytes:info.library_name length:strlen(info.library_name)
                                                encoding:NSUTF8StringEncoding];
    }
    if (info.library_version) {
      details[@"version"] = [[NSString alloc] initWithBytes:info.library_version length:strlen(info.library_version)
                                                   encoding:NSUTF8StringEncoding];
    }
  }
  dlclose(library);
  return details;
}

/// NEOSTATION_RA_DISC_READER_V1: the library hashes a game file with
/// rcheevos and the same .chd/.cso reader as the in-game client, so it shows
/// what the emulator will recognize. One file at a time, off the main thread;
/// the path is never logged. Answers the hash, or NSNull when rcheevos cannot
/// hash this file for the console.
+ (void)retroAchievementsHashWithArguments:(id)arguments result:(FlutterResult)result {
  NSDictionary *values = [arguments isKindOfClass:NSDictionary.class] ? arguments : @{};
  NSString *path = [values[@"path"] isKindOfClass:NSString.class] ? values[@"path"] : nil;
  NSNumber *console = [values[@"consoleId"] isKindOfClass:NSNumber.class] ? values[@"consoleId"] : nil;
  if (path.length == 0 || console == nil || console.integerValue <= 0 || console.integerValue > 255) {
    result([FlutterError errorWithCode:@"RA_HASH_INPUT" message:nil details:nil]);
    return;
  }
  static dispatch_queue_t queue;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    queue = dispatch_queue_create("neostation.retroachievements.hash",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
  });
  const uint32_t consoleId = console.unsignedIntValue;
  NSString *file = [path copy];
  dispatch_async(queue, ^{
    char hash[33] = {0};
    int hashed = 0;
    @autoreleasepool {
      @try {
        hashed = rb_hash_generate_for_file(hash, consoleId, file.fileSystemRepresentation);
      } @catch (NSException *exception) {
        hashed = 0;  // a path without a file-system representation
      }
    }
    NSString *value = hashed ? [NSString stringWithUTF8String:hash] : nil;
    dispatch_async(dispatch_get_main_queue(), ^{
      result(value.length == 32 ? value : NSNull.null);
    });
  });
}

- (void)handleMethodCall:(FlutterMethodCall *)call result:(FlutterResult)result {
  if ([call.method isEqualToString:@"retroAchievementsHash"]) {
    [LibretroInternalBridgePlugin retroAchievementsHashWithArguments:call.arguments result:result];
    return;
  }
  if ([call.method isEqualToString:@"isSessionActive"]) {
    // @YES or @NO, the only NSNumbers Flutter's codec sends as a bool. In
    // this Objective-C file `a || b` is a C int: @(a || b) boxed it with
    // numberWithInt:, sent as an int32, and Dart received 0 or 1 (Build 454,
    // test/libretro_channel_codec_test.py).
    result((self.session.active || self.launching) ? @YES : @NO);
    return;
  }
  if ([call.method isEqualToString:@"availableCores"]) {
    result([LibretroInternalBridgePlugin availableCores]);
    return;
  }
  if ([call.method isEqualToString:@"coreBuildInfo"]) {
    NSDictionary *arguments = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
    NSString *identifier = StringArgument(arguments, @"coreId");
    BOOL inspectBinary = [arguments[@"inspectBinary"] isEqual:@YES];
    dispatch_async(LibretroChannelQueue(), ^{
      NSDictionary *details = [LibretroInternalBridgePlugin buildInfoForCore:identifier inspectBinary:inspectBinary];
      dispatch_async(dispatch_get_main_queue(), ^{ result(details); });
    });
    return;
  }
  if ([call.method isEqualToString:@"diagnostics"]) {
    NSString *molten = [[LibretroInternalBridgePlugin frameworksDirectory]
        stringByAppendingPathComponent:@"MoltenVK.framework/MoltenVK"];
    id<MTLDevice> metalDev = MTLCreateSystemDefaultDevice();
    UIScreen *mainScreen = UIScreen.mainScreen;
    NSInteger maxRefresh = mainScreen != nil ? MAX((NSInteger)60, mainScreen.maximumFramesPerSecond) : 60;
    BOOL hdrCapable = NO;
    if (@available(iOS 16.0, *)) {
      hdrCapable = mainScreen != nil && mainScreen.potentialEDRHeadroom > 1.05;
    }
    const BOOL m4Sup = [LibretroMetal4Runtime supportsMetal4OnDevice:metalDev];
    const BOOL mfxSup = [LibretroMetal4Runtime supportsMetalFXSpatialOnDevice:metalDev];
    const BOOL mfxFiSup = [LibretroMetal4Runtime supportsMetalFXFrameInterpolationOnDevice:metalDev];
    const BOOL vtFiSup = [LibretroVTFrameInterpolator isAvailable];
    result(@{
      @"availableCores" : [LibretroInternalBridgePlugin availableCores],
      @"moltenVK" : @([NSFileManager.defaultManager isReadableFileAtPath:molten]),
      @"sessionActive" : @(self.session.active),
      @"debugged" : @(LibretroHostIsDebugged()),
      @"jitCapable" : @(LibretroJitUsableByCores()),
      @"jitArena" : LibretroJitArenaReport(),
      @"metal4Supported" : @(m4Sup),
      @"metalFXSupported" : @(mfxSup),
      @"metalFXFrameInterpSupported" : @(mfxFiSup),
      @"videoToolboxFrameInterpSupported" : @(vtFiSup),
      @"hdrSupported" : @(hdrCapable),
      @"maxRefreshRate" : @(maxRefresh),
      @"metalDevice" : metalDev.name ?: @"",
      @"log" : self.session != nil ? self.session.recentLog : (self.lastLog ?: @[]),
    });
    return;
  }
  if ([call.method isEqualToString:@"prepareJit"]) {
    // Before a launch whose core RewindBox built with its JIT interface: the
    // libretro helper transaction prepares the session's code arena. Its
    // facts are returned separately; a failure keeps the interpreter.
    if (self.session.active || self.launching) {
      result(@{@"success" : @NO, @"code" : @"RB_JIT_SESSION_ACTIVE",
               @"message" : @"A libretro game is running."});
      return;
    }
    NSDictionary *arguments = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
    NSString *pairing = [arguments[@"pairingFilePath"] isKindOfClass:NSString.class] ? arguments[@"pairingFilePath"] : @"";
    NSNumber *bytes = [arguments[@"bytes"] isKindOfClass:NSNumber.class] ? arguments[@"bytes"] : nil;
    [[LibretroJitBridge shared] prepareWithPairingFile:pairing
                                                 bytes:bytes != nil ? bytes.unsignedLongLongValue : 0
                                            completion:^(NSDictionary<NSString *, id> *facts) {
                                              result(facts);
                                            }];
    return;
  }
  if ([call.method isEqualToString:@"releaseJit"]) {
    // A prepared arena the launch did not use (launch cancelled or refused).
    if (!self.session.active && !self.launching && ![LibretroJitBridge shared].busy) libretro_jit_arena_release();
    result(@{@"success" : @YES, @"arena" : LibretroJitArenaReport()});
    return;
  }
  if ([call.method isEqualToString:@"stop"]) {
    LibretroSession *session = self.session;
    if (session == nil) {
      result(@{@"success" : @YES});
      return;
    }
    [session stopWithCompletion:^{
      result(@{@"success" : @YES});
    }];
    return;
  }
  if ([call.method isEqualToString:@"setReaderOrientation"]) {
    // Portrait for the Library readers (Flutter routes), through the same
    // app-level mask as the games. Refused while an embedded game owns it.
    if (self.session.active || self.launching) {
      result(@NO);
      return;
    }
    NSDictionary *orientationArguments =
        [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
    id allowValue = orientationArguments[@"allowPortrait"];
    BOOL allowPortrait = [allowValue isKindOfClass:NSNumber.class] && [allowValue boolValue];
    if (allowPortrait) {
      LibretroOrientationSetGameMask(UIInterfaceOrientationMaskAllButUpsideDown);
    } else {
      // Queued after Flutter's own orientation update (back to landscape),
      // so the app mask never loses every orientation Flutter still allows.
      dispatch_async(dispatch_get_main_queue(), ^{
        LibretroOrientationSetGameMask(0);
      });
    }
    result(@YES);
    return;
  }
  NSDictionary *arguments = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments : @{};
  if ([call.method isEqualToString:@"frontendSettings"]) {
    [self frontendSettingsWithArguments:arguments result:result];
    return;
  }
  if ([call.method isEqualToString:@"setFrontendSetting"]) {
    [self setFrontendSettingWithArguments:arguments result:result];
    return;
  }
  if ([call.method isEqualToString:@"inspectSkin"]) {
    [self inspectSkinWithArguments:arguments result:result];
    return;
  }
  if ([call.method isEqualToString:@"skinPreview"]) {
    [self skinPreviewWithArguments:arguments result:result];
    return;
  }
  if ([call.method isEqualToString:@"forgetSkin"]) {
    [self forgetSkinWithArguments:arguments result:result];
    return;
  }
  if ([call.method isEqualToString:@"netplayDiscoverLan"]) {
    double timeout = NumberArgument(arguments, @"timeoutSeconds");
    if (!isfinite(timeout) || timeout <= 0) timeout = 1.0;
    [LibretroNetplayEngine discoverLanRoomsWithTimeout:timeout
                                            completion:^(NSArray<LibretroNetplayRoom *> *rooms) {
                                              NSMutableArray<NSDictionary *> *out =
                                                  [NSMutableArray arrayWithCapacity:rooms.count];
                                              for (LibretroNetplayRoom *room in rooms) {
                                                [out addObject:[room toDictionary]];
                                              }
                                              result(out);
                                            }];
    return;
  }
  if ([call.method isEqualToString:@"netplayGetButtonHidden"]) {
    BOOL hidden = [NSUserDefaults.standardUserDefaults boolForKey:@"libretro.netplayButtonHidden"];
    result(hidden ? @YES : @NO);
    return;
  }
  if ([call.method isEqualToString:@"netplaySetButtonHidden"]) {
    id value = arguments[@"hidden"];
    BOOL hidden = [value isKindOfClass:NSNumber.class] && [value boolValue];
    [NSUserDefaults.standardUserDefaults setBool:hidden forKey:@"libretro.netplayButtonHidden"];
    result(@YES);
    return;
  }
  if (![call.method isEqualToString:@"launch"]) {
    result(FlutterMethodNotImplemented);
    return;
  }
  [self launchWithArguments:arguments result:result];
}

#pragma mark - Frontend settings and skins (Flutter screens)

/// {directory, console} -> {"console": {...}, "games": {...}} as stored.
- (void)frontendSettingsWithArguments:(NSDictionary *)arguments result:(FlutterResult)result {
  NSString *directory = StringArgument(arguments, @"directory");
  NSString *console = StringArgument(arguments, @"console");
  if (!IsAbsolutePath(directory)) {
    result(InvalidArgument(@"directory"));
    return;
  }
  if (console.length == 0) {
    result(InvalidArgument(@"console"));
    return;
  }
  result([[LibretroFrontendStore storeWithDirectory:directory] snapshotForConsole:console]);
}

/// {directory, console, game|null, key, value|null} -> stored (a null value
/// removes the key at that scope). The native store is the only writer.
- (void)setFrontendSettingWithArguments:(NSDictionary *)arguments result:(FlutterResult)result {
  NSString *directory = StringArgument(arguments, @"directory");
  NSString *console = StringArgument(arguments, @"console");
  NSString *key = StringArgument(arguments, @"key");
  if (!IsAbsolutePath(directory)) {
    result(InvalidArgument(@"directory"));
    return;
  }
  if (console.length == 0 || key.length == 0) {
    result(InvalidArgument(console.length == 0 ? @"console" : @"key"));
    return;
  }
  LibretroFrontendStore *store = [LibretroFrontendStore storeWithDirectory:directory];
  BOOL stored = [store setValue:OptionalValueArgument(arguments, @"value")
                         forKey:key
                        console:console
                           game:OptionalStringArgument(arguments, @"game")];
  result(@(stored));
}

/// {directory, consoleGeometry} -> {ok: true, summary, device} or {ok:
/// false, error: SKIN_..., device} ("iphone" | "ipad"). Parsed off the main
/// thread. The summary carries the
/// iPhone verdict of LibretroSkinCompatibility for each of the skin's
/// consoles ({compatibility: {console: report}}), and its iPhone
/// orientations include iPad layouts adapted to the iPhone.
- (void)inspectSkinWithArguments:(NSDictionary *)arguments result:(FlutterResult)result {
  NSString *directory = StringArgument(arguments, @"directory");
  if (!IsAbsolutePath(directory)) {
    result(InvalidArgument(@"directory"));
    return;
  }
  NSDictionary<NSString *, NSDictionary *> *geometry = GeometryArgument(arguments, @"consoleGeometry");
  // The iPhone filter refuses nothing on an iPad (Dart decides).
  NSString *device = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad ? @"ipad" : @"iphone";
  dispatch_async(LibretroChannelQueue(), ^{
    NSString *code = nil;
    LibretroSkin *skin = [LibretroSkin skinWithDirectory:directory consoleGeometry:geometry errorCode:&code];
    NSDictionary<NSString *, id> *reply = nil;
    if (skin != nil) {
      NSMutableDictionary<NSString *, id> *reports = [NSMutableDictionary dictionary];
      BOOL tablet = NO;
      for (NSString *console in skin.consoles) {
        LibretroSkinCompatibilityReport *report = [LibretroSkinCompatibility evaluateSkin:skin console:console];
        reports[console] = report.dictionary;
        tablet = tablet || report.tabletLayout;
      }
      skin.phoneUsesTabletLayouts = tablet;
      NSMutableDictionary<NSString *, id> *summary = [[skin summary] mutableCopy];
      summary[@"compatibility"] = reports;
      reply = @{@"ok" : @YES, @"summary" : summary, @"device" : device};
    } else {
      reply = @{@"ok" : @NO, @"error" : code ?: LibretroSkinErrorInfoInvalid, @"device" : device};
    }
    if (skin != nil && [arguments[@"validateResources"] boolValue]) {
      [LibretroSkinRenderer validateResourcesForSkin:skin completion:^(BOOL valid) {
        result(valid ? reply : @{@"ok": @NO, @"error": LibretroSkinErrorInfoInvalid, @"device": device});
      }];
    } else {
      dispatch_async(dispatch_get_main_queue(), ^{ result(reply); });
    }
  });
}

/// {skinDirectory|null, console, orientation, width, height,
/// consoleGeometry, cacheDirectory, scale?} -> PNG bytes, or null when the
/// skin cannot be drawn in that orientation. A null skinDirectory is
/// NeoStation's default skin of the console, generated for width x height
/// points with typical safe areas.
- (void)skinPreviewWithArguments:(NSDictionary *)arguments result:(FlutterResult)result {
  NSString *skinDirectory = OptionalStringArgument(arguments, @"skinDirectory");
  NSString *console = StringArgument(arguments, @"console");
  NSString *orientationName = StringArgument(arguments, @"orientation");
  NSString *cacheDirectory = StringArgument(arguments, @"cacheDirectory");
  double width = NumberArgument(arguments, @"width");
  double height = NumberArgument(arguments, @"height");
  if (skinDirectory != nil && !IsAbsolutePath(skinDirectory)) {
    result(InvalidArgument(@"skinDirectory"));
    return;
  }
  if (console.length == 0) {
    result(InvalidArgument(@"console"));
    return;
  }
  if (![orientationName isEqualToString:@"portrait"] && ![orientationName isEqualToString:@"landscape"]) {
    result(InvalidArgument(@"orientation"));
    return;
  }
  if (!isfinite(width) || !isfinite(height) || width < 1 || height < 1 || width > 8192 || height > 8192) {
    result(InvalidArgument(@"size"));
    return;
  }
  if (!IsAbsolutePath(cacheDirectory)) {
    result(InvalidArgument(@"cacheDirectory"));
    return;
  }
  NSDictionary<NSString *, NSDictionary *> *geometry = GeometryArgument(arguments, @"consoleGeometry");
  double requestedScale = NumberArgument(arguments, @"scale");
  CGFloat scale = 0;
  if (isfinite(requestedScale) && requestedScale > 0 && requestedScale <= 4) {
    scale = requestedScale;
  } else {
    scale = LibretroRootViewController().view.window.screen.scale;
    if (scale <= 0) scale = 2;
  }
  LibretroSkinOrientation orientation = [orientationName isEqualToString:@"portrait"]
                                            ? LibretroSkinOrientationPortrait
                                            : LibretroSkinOrientationLandscape;
  BOOL iPad = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad;
  LibretroInsets insets = PreviewSafeInsets(orientation, iPad);
  CGSize size = CGSizeMake(width, height);
  UIEdgeInsets safeInsets = UIEdgeInsetsMake(insets.top, insets.left, insets.bottom, insets.right);

  void (^render)(LibretroSkinRepresentation *) = ^(LibretroSkinRepresentation *representation) {
    if (representation == nil) {
      result(nil);
      return;
    }
    [LibretroSkinRenderer renderPreviewForRepresentation:representation
                                                    size:size
                                                   scale:scale
                                              safeInsets:safeInsets
                                          cacheDirectory:cacheDirectory
                                              completion:^(UIImage *image) {
                                                if (image == nil) {
                                                  result(nil);
                                                  return;
                                                }
                                                dispatch_async(LibretroChannelQueue(), ^{
                                                  NSData *png = UIImagePNGRepresentation(image);
                                                  dispatch_async(dispatch_get_main_queue(), ^{
                                                    result(png.length > 0 ? [FlutterStandardTypedData typedDataWithBytes:png]
                                                                          : nil);
                                                  });
                                                });
                                              }];
  };

  if (skinDirectory == nil) {
    NSDictionary *entry = geometry[console];
    NSDictionary *regions = [entry[@"regions"] isKindOfClass:NSDictionary.class] ? entry[@"regions"] : nil;
    render([LibretroDefaultSkins representationForConsole:console
                                              orientation:orientation
                                                 viewSize:(LibretroSize){width, height}
                                               safeInsets:insets
                                                     iPad:iPad
                                              arrangement:nil
                                                  swapped:NO
                                                  regions:regions]);
    return;
  }
  dispatch_async(LibretroChannelQueue(), ^{
    NSString *code = nil;
    LibretroSkin *skin = [LibretroSkin skinWithDirectory:skinDirectory consoleGeometry:geometry errorCode:&code];
    if (skin == nil) NSLog(@"[Libretro] skin preview unavailable for %@: %@", skinDirectory, code);
    // The preview shows what the session will use (iPad layout adapted to
    // the iPhone included).
    if (skin != nil) [LibretroSkinCompatibility prepareSkin:skin console:console];
    LibretroSkinRepresentation *representation = [skin representationForOrientation:orientation
                                                                               iPad:iPad
                                                                         edgeToEdge:insets.bottom > 0];
    dispatch_async(dispatch_get_main_queue(), ^{
      render(representation);
    });
  });
}

/// {directory, skinId, skinDirectory, cacheDirectory} -> true once the
/// skin's selections, remaps and layouts are removed from every console
/// file and its cached images are purged (before Dart deletes the skin).
- (void)forgetSkinWithArguments:(NSDictionary *)arguments result:(FlutterResult)result {
  NSString *directory = StringArgument(arguments, @"directory");
  NSString *skinId = StringArgument(arguments, @"skinId");
  NSString *skinDirectory = StringArgument(arguments, @"skinDirectory");
  NSString *cacheDirectory = StringArgument(arguments, @"cacheDirectory");
  if (!IsAbsolutePath(directory)) {
    result(InvalidArgument(@"directory"));
    return;
  }
  if (!LibretroSkinIdentifierIsValid(skinId)) {
    result(InvalidArgument(@"skinId"));
    return;
  }
  if (!IsAbsolutePath(skinDirectory) || !IsAbsolutePath(cacheDirectory)) {
    result(InvalidArgument(IsAbsolutePath(skinDirectory) ? @"cacheDirectory" : @"skinDirectory"));
    return;
  }
  dispatch_async(LibretroChannelQueue(), ^{
    [[LibretroFrontendStore storeWithDirectory:directory] forgetSkin:skinId];
    dispatch_async(dispatch_get_main_queue(), ^{
      [LibretroSkinRenderer purgeCacheForSkinDirectory:skinDirectory cacheDirectory:cacheDirectory];
      result(@YES);
    });
  });
}

#pragma mark - Launch

- (void)launchWithArguments:(NSDictionary *)arguments result:(FlutterResult)result {
  if (self.session != nil || self.launching) {
    result(Failure(@"LIBRETRO_SESSION_ACTIVE", @"A libretro session is already active."));
    return;
  }
  NSString *coreId = StringArgument(arguments, @"coreId");
  if (!ValidCoreIdentifier(coreId)) {
    result(Failure(@"LIBRETRO_CORE_MISSING", coreId));
    return;
  }
  NSString *corePath = [LibretroInternalBridgePlugin corePathForIdentifier:coreId];
  if (![NSFileManager.defaultManager isReadableFileAtPath:corePath]) {
    result(Failure(@"LIBRETRO_CORE_MISSING", corePath));
    return;
  }
  NSString *contentPath = StringArgument(arguments, @"contentPath");
  if (![contentPath hasPrefix:@"/"] || ![NSFileManager.defaultManager isReadableFileAtPath:contentPath]) {
    result(Failure(@"LIBRETRO_GAME_UNREADABLE", contentPath));
    return;
  }
  NSArray<NSString *> *directoryKeys = @[
    @"systemDirectory", @"saveDirectory", @"stateDirectory", @"optionsDirectory", @"cheatsDirectory",
    @"cacheDirectory", @"skinsDirectory", @"frontendDirectory"
  ];
  for (NSString *key in directoryKeys) {
    if (![StringArgument(arguments, key) hasPrefix:@"/"]) {
      result(Failure(@"LIBRETRO_INVALID_REQUEST", key));
      return;
    }
  }
  // Optional: where the session journal goes (Documents/Libretro/Logs).
  NSString *logsDirectory = StringArgument(arguments, @"logsDirectory");
  if (logsDirectory.length > 0 && !IsAbsolutePath(logsDirectory)) {
    result(Failure(@"LIBRETRO_INVALID_REQUEST", @"logsDirectory"));
    return;
  }
  // NeoStation console: key of the frontend settings file and of the skins.
  NSString *console = StringArgument(arguments, @"console");
  if (!ValidCoreIdentifier(console)) {
    result(Failure(@"LIBRETRO_INVALID_REQUEST", @"console"));
    return;
  }
  NSDictionary *uiText = [arguments[@"uiText"] isKindOfClass:NSDictionary.class] ? arguments[@"uiText"] : @{};
  for (NSString *key in LibretroRequiredUIText()) {
    id value = uiText[key];
    if (![value isKindOfClass:NSString.class] || [value length] == 0) {
      result(Failure(@"LIBRETRO_UI_TEXT_MISSING", key));
      return;
    }
  }
  UIViewController *root = LibretroRootViewController();
  if (root == nil || root.view.window == nil) {
    result(Failure(@"LIBRETRO_HOST_VIEW_MISSING", @"No foreground window."));
    return;
  }
  [LibretroInternalBridgePlugin installBundledSystemFilesInto:StringArgument(arguments, @"systemDirectory")];

  LibretroSessionConfiguration *configuration = [LibretroSessionConfiguration new];
  configuration.corePath = corePath;
  configuration.contentPath = contentPath;
  configuration.gameTitle = StringArgument(arguments, @"gameTitle");
  configuration.console = console;
  configuration.consoleName = StringArgument(arguments, @"consoleName");
  configuration.gameKey = StringArgument(arguments, @"gameKey");
  configuration.skinsDirectory = StringArgument(arguments, @"skinsDirectory");
  configuration.frontendDirectory = StringArgument(arguments, @"frontendDirectory");
  configuration.consoleGeometry = GeometryArgument(arguments, @"consoleGeometry");
  configuration.lockedOptions = StringDictionaryArgument(arguments, @"lockedOptions");
  configuration.logsDirectory = logsDirectory;
  configuration.systemDirectory = StringArgument(arguments, @"systemDirectory");
  configuration.saveDirectory = StringArgument(arguments, @"saveDirectory");
  configuration.stateDirectory = StringArgument(arguments, @"stateDirectory");
  configuration.optionsDirectory = StringArgument(arguments, @"optionsDirectory");
  configuration.cheatsDirectory = StringArgument(arguments, @"cheatsDirectory");
  configuration.cacheDirectory = StringArgument(arguments, @"cacheDirectory");
  configuration.uiLocale = StringArgument(arguments, @"uiLocale");
  configuration.retroLanguage = [arguments[@"retroLanguage"] isKindOfClass:NSNumber.class]
                                    ? [arguments[@"retroLanguage"] unsignedIntValue]
                                    : 0;
  configuration.uiText = uiText;
  configuration.optionDefaults =
      [arguments[@"optionDefaults"] isKindOfClass:NSDictionary.class] ? arguments[@"optionDefaults"] : @{};
  configuration.noJitOverrides =
      [arguments[@"noJitOverrides"] isKindOfClass:NSDictionary.class] ? arguments[@"noJitOverrides"] : @{};
  configuration.jitOverrides =
      [arguments[@"jitOverrides"] isKindOfClass:NSDictionary.class] ? arguments[@"jitOverrides"] : @{};
  configuration.jitExpected = [arguments[@"jitExpected"] boolValue];
  configuration.jitPreparation =
      [arguments[@"jitPreparation"] isKindOfClass:NSString.class] ? arguments[@"jitPreparation"] : @"";
  configuration.coreSettings =
      [arguments[@"coreSettings"] isKindOfClass:NSArray.class] ? arguments[@"coreSettings"] : @[];
  configuration.achievementsAllowed = [arguments[@"achievementsAllowed"] boolValue];
  configuration.achievementsConsoleId = [arguments[@"achievementsConsoleId"] isKindOfClass:NSNumber.class]
                                            ? [arguments[@"achievementsConsoleId"] unsignedIntValue]
                                            : 0;
  configuration.achievementSession = RBRATakeLaunchConfiguration(arguments, @"libretro");
  configuration.preferredHardwareContext = [arguments[@"preferredHardwareContext"] isKindOfClass:NSNumber.class]
                                               ? [arguments[@"preferredHardwareContext"] unsignedIntValue]
                                               : 0;
  configuration.coreId = coreId;
  configuration.resolutionRules =
      [arguments[@"resolution"] isKindOfClass:NSDictionary.class] ? arguments[@"resolution"] : @{};
  configuration.netplayConfig =
      [arguments[@"netplay"] isKindOfClass:NSDictionary.class] ? arguments[@"netplay"] : nil;
  if ([arguments[@"netplayButtonHidden"] isKindOfClass:NSNumber.class]) {
    configuration.hasNetplayButtonHiddenPreference = YES;
    configuration.netplayButtonHidden = [arguments[@"netplayButtonHidden"] boolValue];
  }

  LibretroSession *session = [[LibretroSession alloc] initWithConfiguration:configuration];
  __weak LibretroInternalBridgePlugin *weakSelf = self;
  __weak LibretroSession *weakSession = session;
  session.endedHandler = ^{
    LibretroInternalBridgePlugin *plugin = weakSelf;
    if (plugin == nil) return;
    plugin.lastLog = weakSession.recentLog ?: @[];
    if (plugin.session == weakSession) plugin.session = nil;
    [plugin.channel invokeMethod:@"sessionEnded" arguments:@{@"reason" : @"user_exit", @"success" : @YES}];
  };
  self.session = session;
  self.launching = YES;
  [session startFromViewController:root
                        completion:^(NSDictionary<NSString *, id> *launch) {
                          LibretroInternalBridgePlugin *plugin = weakSelf;
                          plugin.launching = NO;
                          if (![launch[@"success"] boolValue]) {
                            plugin.lastLog = launch[@"log"] ?: @[];
                            if (plugin.session == session) plugin.session = nil;
                          }
                          result(launch);
                        }];
}

@end
